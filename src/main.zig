const std = @import("std");
const convert = @import("convert.zig").convert;
const clipboard = @import("clipboard");
const File = std.fs.File;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    const stdin = File.stdin();
    const stdout = File.stdout();
    const stderr = File.stderr();

    var paste = false;
    var copy  = false;
    var files = std.array_list.Managed([]const u8).init(allocator);
    defer files.deinit();

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            try stderr.writeAll(usage);
            return;
        } else if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--paste")) {
            paste = true;
        } else if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--copy")) {
            copy = true;
        } else {
            try files.append(a);
        }
    }

    const input = blk: {
        if (paste) {
            var data = try clipboard.readClipboardData(allocator);
            defer data.deinit();
            const text = try data.asText();
            break :blk try allocator.dupe(u8, text);
        } else if (files.items.len > 0) {
            var buf = std.array_list.Managed(u8).init(allocator);
            errdefer buf.deinit();
            for (files.items) |path| {
                const f = std.fs.cwd().openFile(path, .{}) catch |err| {
                    const msg = std.fmt.allocPrint(allocator, "error: cannot open '{s}': {}\n", .{ path, err }) catch "";
                    defer if (msg.len > 0) allocator.free(msg);
                    stderr.writeAll(msg) catch {};
                    std.process.exit(1);
                };
                defer f.close();
                const chunk = try f.readToEndAlloc(allocator, 256 * 1024 * 1024);
                defer allocator.free(chunk);
                try buf.appendSlice(chunk);
            }
            break :blk try buf.toOwnedSlice();
        } else {
            break :blk try stdin.readToEndAlloc(allocator, 256 * 1024 * 1024);
        }
    };
    defer allocator.free(input);

    const output = try convert(allocator, input);
    defer allocator.free(output);

    if (copy) {
        try clipboard.writeClipboardText(allocator, output);
    } else {
        try stdout.writeAll(output);
    }
}

const usage =
    \\Usage: latex2qmd [-p] [-c] [FILE...]
    \\
    \\Convert LaTeX citations and common commands to Quarto/Pandoc markdown.
    \\Reads from FILE(s) or stdin when no files are given.
    \\
    \\Options:
    \\  -p, --paste    Read input from clipboard
    \\  -c, --copy     Write output to clipboard
    \\  -h, --help     Show this help
    \\
    \\Supported conversions:
    \\  \cite{key1,key2}                    → [@key1; @key2]
    \\  \citep{key1,key2}                   → [@key1; @key2]
    \\  \cite[suffix]{key}                  → [@key, suffix]
    \\  \cite[prefix][suffix]{key}          → [prefix @key, suffix]
    \\  \cite<prefix>{key1,key2}            → [prefix @key1; @key2]
    \\  \cite<prefix>[suffix]{key1,key2}    → [prefix @key1; @key2, suffix]
    \\  \citeA{key}                         → @key
    \\  \(math\)                            → $math$
    \\  \textit{...} / \emph{...}           → *...*
    \\  \textbf{...}                        → **...**
    \\  \texttt{...}                        → `...`
    \\
;
