install: build
    cp zig-out/bin/latex2qmd ~/.local/bin/latex2qmd

build:
    zig build -Doptimize=ReleaseSafe

test:
    zig test src/convert.zig -Doptimize=ReleaseSafe
    # zig build test

run *ARGS:
    zig build run -- {{ ARGS }}
