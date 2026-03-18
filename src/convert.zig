const std = @import("std");
const Allocator = std.mem.Allocator;

/// In Zig 0.15, std.ArrayList(T) is the unmanaged type; use std.array_list.Managed for
/// the allocator-storing managed variant.
const ByteList = std.array_list.Managed(u8);

/// Append `delim + content + delim` to `buf` in one call.
fn appendWrapped(buf: *ByteList, delim: []const u8, content: []const u8) !void {
    try buf.appendSlice(delim);
    try buf.appendSlice(content);
    try buf.appendSlice(delim);
}

/// Convert a LaTeX string to Quarto/Pandoc markdown.
/// Caller owns the returned slice.
pub fn convert(allocator: Allocator, input: []const u8) ![]u8 {
    var out = ByteList.init(allocator);
    errdefer out.deinit();

    var i: usize = 0;
    while (i < input.len) {
        // Fig.~\ref{id}, Figure~\ref{id} → @fig-id
        // Sec.~\ref{id}, Section~\ref{id} → @sec-id
        const ref_matched = blk: {
            const RefRule = struct { tex: []const u8, qmd: []const u8, strip: []const u8 };
            const rules = &[_]RefRule{
                .{ .tex = "Figure~\\ref{",  .qmd = "@fig-", .strip = "fig" },
                .{ .tex = "Fig.~\\ref{",    .qmd = "@fig-", .strip = "fig" },
                .{ .tex = "Section~\\ref{", .qmd = "@sec-", .strip = "sec" },
                .{ .tex = "Sec.~\\ref{",    .qmd = "@sec-", .strip = "sec" },
                .{ .tex = "Sec. \\ref{",    .qmd = "@sec-", .strip = "sec" },
            };
            for (rules) |rule| {
                if (std.mem.startsWith(u8, input[i..], rule.tex)) {
                    const brace_start = i + rule.tex.len - 1; // points at '{'
                    if (parseBraces(input, brace_start) catch null) |br| {
                        var id = std.mem.trim(u8, br.content, " \t\n\r");
                        // strip leading "fig:", "fig-", "sec:", "sec-"
                        const strip = rule.strip;
                        if (std.mem.startsWith(u8, id, strip) and id.len > strip.len and
                            (id[strip.len] == ':' or id[strip.len] == '-'))
                        {
                            id = id[strip.len + 1 ..];
                        }
                        const id_san = try allocator.dupe(u8, id);
                        defer allocator.free(id_san);
                        std.mem.replaceScalar(u8, id_san, ':', '-');
                        try out.appendSlice(rule.qmd);
                        try out.appendSlice(id_san);
                        i = br.end;
                        break :blk true;
                    }
                }
            }
            break :blk false;
        };
        if (ref_matched) continue;

        // \begin{figure} ... \end{figure}
        if (std.mem.startsWith(u8, input[i..], "\\begin{figure}")) {
            if (try parseFigure(allocator, input, i)) |fig| {
                try out.appendSlice(fig.text);
                allocator.free(fig.text);
                i = fig.end;
                continue;
            }
        }

        // Inline math: \( ... \)
        if (std.mem.startsWith(u8, input[i..], "\\(")) {
            i += 2;
            const end = std.mem.indexOf(u8, input[i..], "\\)") orelse {
                try out.appendSlice("\\(");
                continue;
            };
            try appendWrapped(&out, "$", input[i .. i + end]);
            i += end + 2;
            continue;
        }

        // \command{...} style commands
        if (input[i] == '\\') {
            var j = i + 1;
            while (j < input.len and std.ascii.isAlphabetic(input[j])) : (j += 1) {}
            const cmd = input[i + 1 .. j];

            // \textit{} or \emph{} → *...*
            if (std.mem.eql(u8, cmd, "textit") or std.mem.eql(u8, cmd, "emph")) {
                if (j < input.len and input[j] == '{') {
                    const inner = try parseBraces(input, j);
                    const converted = try convert(allocator, inner.content);
                    defer allocator.free(converted);
                    try appendWrapped(&out, "*", converted);
                    i = inner.end;
                    continue;
                }
            }

            // \textbf{} → **...**
            if (std.mem.eql(u8, cmd, "textbf")) {
                if (j < input.len and input[j] == '{') {
                    const inner = try parseBraces(input, j);
                    const converted = try convert(allocator, inner.content);
                    defer allocator.free(converted);
                    try appendWrapped(&out, "**", converted);
                    i = inner.end;
                    continue;
                }
            }

            // \texttt{} → `...`
            if (std.mem.eql(u8, cmd, "texttt")) {
                if (j < input.len and input[j] == '{') {
                    const inner = try parseBraces(input, j);
                    try appendWrapped(&out, "`", inner.content);
                    i = inner.end;
                    continue;
                }
            }

            // \section{} → ## ...  \subsection{} → ### ...  \subsubsection{} → #### ...
            if (std.mem.eql(u8, cmd, "section") or
                std.mem.eql(u8, cmd, "subsection") or
                std.mem.eql(u8, cmd, "subsubsection"))
            {
                if (j < input.len and input[j] == '{') {
                    const inner = try parseBraces(input, j);
                    const converted = try convert(allocator, inner.content);
                    defer allocator.free(converted);
                    const hashes: []const u8 = if (std.mem.eql(u8, cmd, "section"))
                        "## "
                    else if (std.mem.eql(u8, cmd, "subsection"))
                        "### "
                    else
                        "#### ";
                    try out.appendSlice(hashes);
                    try out.appendSlice(converted);
                    i = inner.end;
                    continue;
                }
            }

            // \citeA{key} → @key
            if (std.mem.eql(u8, cmd, "citeA")) {
                if (j < input.len and input[j] == '{') {
                    const inner = try parseBraces(input, j);
                    const key = std.mem.trim(u8, inner.content, " \t");
                    try out.append('@');
                    try out.appendSlice(key);
                    i = inner.end;
                    continue;
                }
            }

            // \cite{} / \citep{} with optional prefix/suffix modifiers
            if (std.mem.eql(u8, cmd, "cite") or std.mem.eql(u8, cmd, "citep")) {
                const cite_result = try parseCite(allocator, input, j);
                if (cite_result) |cr| {
                    try out.appendSlice(cr.text);
                    allocator.free(cr.text);
                    i = cr.end;
                    continue;
                }
            }

            // Unknown command — emit as-is
            try out.appendSlice(input[i..j]);
            i = j;
            continue;
        }

        try out.append(input[i]);
        i += 1;
    }

    return out.toOwnedSlice();
}

const Span = struct {
    content: []const u8,
    end: usize,
};

/// Parse a balanced {...} group starting at `start` (must be '{').
fn parseBraces(input: []const u8, start: usize) !Span {
    std.debug.assert(input[start] == '{');
    var depth: usize = 0;
    var k = start;
    while (k < input.len) : (k += 1) {
        if (input[k] == '{') depth += 1;
        if (input[k] == '}') {
            depth -= 1;
            if (depth == 0) return .{ .content = input[start + 1 .. k], .end = k + 1 };
        }
    }
    return error.UnmatchedBrace;
}

/// Parse a <...> group starting at `start` (must be '<').
fn parseAngle(input: []const u8, start: usize) ?Span {
    std.debug.assert(input[start] == '<');
    const end = std.mem.indexOfScalarPos(u8, input, start + 1, '>') orelse return null;
    return .{ .content = input[start + 1 .. end], .end = end + 1 };
}

/// Parse a balanced [...] group starting at `start` (must be '[').
fn parseSquare(input: []const u8, start: usize) ?Span {
    if (input[start] != '[') return null;
    var depth: usize = 0;
    var k = start;
    while (k < input.len) : (k += 1) {
        if (input[k] == '[') depth += 1;
        if (input[k] == ']') {
            depth -= 1;
            if (depth == 0) return .{ .content = input[start + 1 .. k], .end = k + 1 };
        }
    }
    return null;
}

const CiteResult = struct { text: []u8, end: usize };

/// Parse a \begin{figure}...\end{figure} block starting at `pos`.
/// Extracts \includegraphics{path}, \caption{...}, \label{...} and emits
/// Quarto figure syntax:  ![caption](path){#fig-id}
fn parseFigure(allocator: Allocator, input: []const u8, pos: usize) (Allocator.Error || error{UnmatchedBrace})!?CiteResult {
    const begin_tag = "\\begin{figure}";
    const end_tag = "\\end{figure}";
    if (!std.mem.startsWith(u8, input[pos..], begin_tag)) return null;
    const body_start = pos + begin_tag.len;
    const end_pos = std.mem.indexOf(u8, input[body_start..], end_tag) orelse return null;
    const body = input[body_start .. body_start + end_pos];
    var after = body_start + end_pos + end_tag.len;
    // consume trailing % (e.g. \end{figure}%)
    if (after < input.len and input[after] == '%') after += 1;

    // Extract \includegraphics[opts]{path} — we only want the mandatory {path}
    var path: []const u8 = "";
    if (std.mem.indexOf(u8, body, "\\includegraphics")) |ig_off| {
        var p = ig_off + "\\includegraphics".len;
        // skip optional [...]
        if (p < body.len and body[p] == '[') {
            if (parseSquare(body, p)) |sq| p = sq.end;
        }
        if (p < body.len and body[p] == '{') {
            if (parseBraces(body, p) catch null) |br| {
                path = std.mem.trim(u8, br.content, " \t\n\r");
            }
        }
    }

    // Extract \label{...} from anywhere in body (including inside \caption)
    var label: []const u8 = "";
    if (std.mem.indexOf(u8, body, "\\label")) |lbl_off| {
        const p = lbl_off + "\\label".len;
        if (p < body.len and body[p] == '{') {
            if (parseBraces(body, p) catch null) |br| {
                label = std.mem.trim(u8, br.content, " \t\n\r");
                // strip leading "fig:" or "fig-" prefix
                if (std.mem.startsWith(u8, label, "fig:")) label = label["fig:".len..]
                else if (std.mem.startsWith(u8, label, "fig-")) label = label["fig-".len..];
            }
        }
    }

    // Extract \caption{...} — strip embedded \label{...} then convert recursively
    var caption_raw: []const u8 = "";
    if (std.mem.indexOf(u8, body, "\\caption")) |cap_off| {
        const p = cap_off + "\\caption".len;
        if (p < body.len and body[p] == '{') {
            if (parseBraces(body, p) catch null) |br| {
                caption_raw = br.content;
            }
        }
    }
    // Remove \label{...} from caption_raw if present, then convert recursively
    var caption_buf = ByteList.init(allocator);
    defer caption_buf.deinit();
    if (std.mem.indexOf(u8, caption_raw, "\\label")) |lbl_in_cap| {
        const p = lbl_in_cap + "\\label".len;
        if (p < caption_raw.len and caption_raw[p] == '{') {
            if (parseBraces(caption_raw, p) catch null) |br| {
                try caption_buf.appendSlice(caption_raw[0..lbl_in_cap]);
                try caption_buf.appendSlice(caption_raw[br.end..]);
            } else {
                try caption_buf.appendSlice(caption_raw);
            }
        } else {
            try caption_buf.appendSlice(caption_raw);
        }
    } else {
        try caption_buf.appendSlice(caption_raw);
    }
    const caption = try convert(allocator, std.mem.trim(u8, caption_buf.items, " \t\n\r"));
    defer allocator.free(caption);

    // Sanitize label: replace ':' with '-'
    const label_san = try allocator.dupe(u8, label);
    defer allocator.free(label_san);
    std.mem.replaceScalar(u8, label_san, ':', '-');

    // Build output: ![caption](path){#fig-id}
    const text = if (label_san.len > 0)
        try std.fmt.allocPrint(allocator, "![{s}]({s}){{#fig-{s}}}", .{ caption, path, label_san })
    else
        try std.fmt.allocPrint(allocator, "![{s}]({s})", .{ caption, path });

    return CiteResult{ .text = text, .end = after };
}

/// Parse citation arguments after the command name (cursor at `pos`).
/// Supported forms:
///   {keys}
///   [suffix]{keys}
///   [prefix][suffix]{keys}
///   <prefix>{keys}
///   <prefix>[suffix]{keys}
fn parseCite(allocator: Allocator, input: []const u8, pos: usize) !?CiteResult {
    var prefix: ?[]const u8 = null;
    var suffix: ?[]const u8 = null;
    var p = pos;

    if (p < input.len and input[p] == '<') {
        const ar = parseAngle(input, p) orelse return null;
        prefix = ar.content;
        p = ar.end;
    }

    if (p < input.len and input[p] == '[') {
        const sq1 = parseSquare(input, p) orelse return null;
        p = sq1.end;
        if (p < input.len and input[p] == '[') {
            const sq2 = parseSquare(input, p) orelse return null;
            prefix = sq1.content;
            suffix = sq2.content;
            p = sq2.end;
        } else {
            suffix = sq1.content;
        }
    }

    if (p >= input.len or input[p] != '{') return null;
    const keys_br = try parseBraces(input, p);
    p = keys_br.end;

    var buf = ByteList.init(allocator);
    errdefer buf.deinit();

    try buf.append('[');
    if (prefix) |pre| {
        const t = std.mem.trim(u8, pre, " \t");
        if (t.len > 0) {
            try buf.appendSlice(t);
            try buf.append(' ');
        }
    }

    var keys_iter = std.mem.splitScalar(u8, keys_br.content, ',');
    var first_key = true;
    while (keys_iter.next()) |raw_key| {
        const key = std.mem.trim(u8, raw_key, " \t\n\r");
        if (key.len == 0) continue;
        if (!first_key) try buf.appendSlice("; ");
        try buf.append('@');
        try buf.appendSlice(key);
        first_key = false;
    }

    if (suffix) |suf| {
        const t = std.mem.trim(u8, suf, " \t");
        if (t.len > 0) {
            try buf.appendSlice(", ");
            try buf.appendSlice(t);
        }
    }
    try buf.append(']');

    return CiteResult{ .text = try buf.toOwnedSlice(), .end = p };
}

// ─── Tests ────────────────────────────────────────────────────────────────────

fn check(input: []const u8, expected: []const u8) !void {
    const result = try convert(std.testing.allocator, input);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings(expected, result);
}

test "cite single key"                        { try check("\\cite{smith2020}",                                    "[@smith2020]"); }
test "citep multiple keys"                    { try check("\\citep{key1,key2}",                                   "[@key1; @key2]"); }
test "cite with suffix"                       { try check("\\cite[p.~5]{jones}",                                  "[@jones, p.~5]"); }
test "cite with prefix and suffix"            { try check("\\cite[see][p.~5]{jones}",                             "[see @jones, p.~5]"); }
test "cite with angle prefix"                 { try check("\\cite<see>{key1,key2}",                               "[see @key1; @key2]"); }
test "cite with angle prefix and suffix"      { try check("\\cite<see>[p.~5]{key1,key2}",                        "[see @key1; @key2, p.~5]"); }
test "citeA inline"                           { try check("\\citeA{smith2020}",                                   "@smith2020"); }
test "inline math"                            { try check("\\(x^2 + y^2\\)",                                      "$x^2 + y^2$"); }
test "textit"                                 { try check("\\textit{hello}",                                      "*hello*"); }
test "emph"                                   { try check("\\emph{world}",                                        "*world*"); }
test "textbf"                                 { try check("\\textbf{bold}",                                       "**bold**"); }
test "texttt"                                 { try check("\\texttt{code}",                                       "`code`"); }
test "nested textbf inside textit"            { try check("\\textit{\\textbf{bold italic}}",                      "***bold italic***"); }
test "mixed content"                          { try check("See \\textit{Figure~1} and \\cite{smith2020} for \\(x=1\\).", "See *Figure~1* and [@smith2020] for $x=1$."); }
test "plain text passthrough"                 { try check("Hello, world!",                                        "Hello, world!"); }
test "section"                                { try check("\\section{Introduction}",                               "## Introduction"); }
test "subsection"                             { try check("\\subsection{Background}",                              "### Background"); }
test "subsubsection"                          { try check("\\subsubsection{Details}",                             "#### Details"); }
test "section with inline formatting"         { try check("\\section{The \\textit{key} idea}",                    "## The *key* idea"); }
test "figure basic" { try check(
    "\\begin{figure}\n  \\includegraphics{img/foo.png}\n  \\caption{A caption}\n  \\label{fig:foo}\n\\end{figure}",
    "![A caption](img/foo.png){#fig-foo}"); }
test "figure with includegraphics options" { try check(
    "\\begin{figure}\n  \\includegraphics[width=0.8\\linewidth]{img/bar.pdf}\n  \\caption{Bar}\n  \\label{fig:bar}\n\\end{figure}",
    "![Bar](img/bar.pdf){#fig-bar}"); }
test "figure caption with cite" { try check(
    "\\begin{figure}\n  \\includegraphics{plot.png}\n  \\caption{Results from \\cite{smith2020}}\n  \\label{fig:results}\n\\end{figure}",
    "![Results from [@smith2020]](plot.png){#fig-results}"); }
test "figure no label" { try check(
    "\\begin{figure}\n  \\includegraphics{img.png}\n  \\caption{No label here}\n\\end{figure}",
    "![No label here](img.png)"); }
test "figure label without fig prefix" { try check(
    "\\begin{figure}\n  \\includegraphics{img.png}\n  \\caption{Cap}\n  \\label{myfig}\n\\end{figure}",
    "![Cap](img.png){#fig-myfig}"); }
test "fig ref short"                          { try check("Fig.~\\ref{fig-test}",                                  "@fig-test"); }
test "fig ref long"                           { try check("Figure~\\ref{fig-test}",                                "@fig-test"); }
test "fig ref with fig: prefix"               { try check("Fig.~\\ref{fig:results}",                              "@fig-results"); }
test "fig ref in sentence"                    { try check("as shown in Figure~\\ref{fig-foo} above",               "as shown in @fig-foo above"); }
test "sec ref short"                          { try check("Sec.~\\ref{sec-equations}",                             "@sec-equations"); }
test "sec ref long"                           { try check("Section~\\ref{sec-equations}",                          "@sec-equations"); }
test "sec ref with sec: prefix"               { try check("Sec.~\\ref{sec:intro}",                                 "@sec-intro"); }
test "sec ref in sentence"                    { try check("as shown in Section~\\ref{sec-methods} below",          "as shown in @sec-methods below"); }
test "sec ref space separator"                { try check("Sec. \\ref{sec-equations}",                             "@sec-equations"); }
test "figure centering label-in-caption trailing percent" { try check(
    "\\begin{figure}\n\n\\centering{\n\n\\includegraphics[width=0.95\\linewidth]{test.pdf}\n\n}\n\n\\caption{\\label{fig-test}Test}\n\n\\end{figure}%",
    "![Test](test.pdf){#fig-test}"); }
