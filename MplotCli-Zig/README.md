# mplot in Zig

The mplot command, drawing its own plots. It reads the same scripts as the C# CLI next to it and writes png, svg or eps.
It is one small program with no dependencies: only the Zig standard library is used, and nothing else has to be installed.

```
mplot plot.mplot                          # writes the script's `out`, or plot.png
mplot --output-type svg plot.mplot > a.svg
mplot -h
```

## Build and test

Needs Zig 0.17.1.

```
zig build --release=fast                  # zig-out/bin/mplot, for this machine's CPU
zig build --release=fast -Dtarget=x86_64-windows    # also x86_64-linux, x86_64-macos, aarch64-macos
zig build test                            # unit tests and tests/cases
tests/render/render.sh                    # draws every script in tests/render into zig-out/render
tests/levels.sh MPLOT DIR                 # compares CPU levels of a build with -Dtarget=x86_64-linux
```

A build with `-Dtarget` runs on any CPU of that kind and picks faster code at startup if the CPU has AVX2 or AVX-512.

## Benchmark

```
bench/gen.sh DIR
zig build-exe bench/run.zig -O ReleaseSafe -femit-bin=DIR/run
DIR/run $PWD/zig-out/bin/mplot DIR
```

See `bench/README.md` for the scripts and the numbers of the C# CLI.

## Differences from the C# CLI

- It draws by default. `-c` is accepted and changes nothing, and `-g` is an error.
- Without `out`, the image goes to standard output if that is not a terminal, and otherwise to a file named after the script.
- Raw commands for another plotting program are an error, because there is no such program behind it.
- Plots look similar, not the same: tic steps, margins, fonts and the legend's place are its own.
- Text markup is `_`, `^`, `{}` and a backslash in front of a character that should be shown as it is.
- A missing font gives a similar one instead of a failure. The first search for an unusual font writes a small index to the
  user's cache directory.
- `--headers` lists the names that the script can use, for files of any name: it follows `skip`, the separator and comments.
- Column 0 is an error and not the number of the row.
- In `tf` and `xf`, `%Z` and widths such as `%2d` or `%.3S` are errors. `%U`, `%V`, `%W`, `%G`, `%g` and `%C` are only for `xf`.
- A date on an x axis without `time` gives a warning.
- A failed plot leaves the old image file as it was.

`DESIGN.md` describes how it works inside.
