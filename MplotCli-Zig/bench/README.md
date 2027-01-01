# Benchmarks

```
bench/gen.sh DIR                                          # scripts and data, the same on every run
zig build-exe bench/run.zig -O ReleaseSafe                # the runner
./run MPLOT DIR [RUNS]
```

## Baseline: the C# CLI

`mplot -c`, .NET 8, 2026-12-31, AMD FX-8350 (8 threads, AVX, no AVX2), output to a file, median of 3 runs.
This is the whole wait: .NET, and the program it starts to draw the plot.

| script | what | wall ms | cpu ms | peak MB |
| --- | --- | ---: | ---: | ---: |
| small | 3 points, grid, labels | 541 | 553 | 75 |
| line200k | 1 line, 200,000 points | 5080 | 5038 | 140 |
| scatter200k | 200,000 circles | 7835 | 7854 | 87 |
| year8 | 8 lines, 35,040 points each, time axis | 4885 | 5024 | 104 |

Parts, median of 7: .NET startup alone (`--version`) 70 ms. Everything .NET does for `small` 202 ms, for `year8` 269 ms.
