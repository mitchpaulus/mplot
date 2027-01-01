# Performance experiments

What was tried, what it gave, and what was kept. Times are ms on an AMD FX-8350 (AVX, no AVX2), native release build, quiet machine.
Measured with `bench/run.zig` (whole process) and `zig build profile --release=fast` (stages, CPU counters, and with
`--sample STAGE | bench/hot.py BINARY` the hottest functions and lines).

## Round 0: first complete version

Whole process, median of 20, output to a file. Starting an empty program takes about 1 ms of this.

| script | wall ms | cpu ms | peak MB |
| --- | ---: | ---: | ---: |
| small | 3.2 | 3.0 | 2.5 |
| line200k | 13.8 | 36.6 | 14.8 |
| scatter200k | 30.0 | 130.7 | 21.8 |
| year8 | 40.6 | 225.9 | 26.4 |

Stages in one process, median of 60:

| script | parse | data | font | layout | png | png bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 0.016 | 0.010 | 0.033 | 0.044 | 2.04 | 17,922 |
| line200k | 0.033 | 3.54 | 0.055 | 1.34 | 7.41 | 52,484 |
| scatter200k | 0.034 | 3.52 | 0.058 | 1.40 | 21.9 | 956,604 |
| year8 | 0.054 | 3.10 | 0.055 | 2.75 | 32.0 | 831,602 |

Without threads the png stage takes 73 ms for scatter200k and 98 ms for year8.

## Round 1: dense lines, palette or RGB

Numbers are the png stage: wall ms with 8 threads, or Mcycles of user code with one thread (`1T`). Pixels of the four
scripts are identical to round 0 after every kept change. `yearN` is year8 with its first N columns.

| experiment | before | after | result |
| --- | --- | --- | --- |
| `blendRgb` with vectors, 8 pixels at a time | year8 1T 396 Mc, 31.7 ms | 342 Mc, 30.2 ms | kept |
| Rows between the ends of a steep segment in a loop of their own, vector setup only for rows at an end | year8 1T 341 Mc, line200k 1T 38.6 | 307, 34.8 | kept |
| Force RGB for year8, to see what the discarded indexed attempt costs | 29.4 ms, 451 Mc | 15.2 ms, 283 Mc | a measurement: half of the time is wasted |
| Foresee RGB by drawing 512 x 64 pixels of the busiest band with a palette | year8 29.3 ms | 30.3 ms | rejected: one band fits, it is all bands together that do not |
| Draw every band as RGB on any thread, list its colors, merge the lists in order | year8 29.2, small 2.04, scatter200k 21.9 | 21.1, 3.25, 25.2 | rejected in this form: listing costs too much when there are few colors |
| The same, but bands are drawn as indexes with an own palette if all large shapes have one color | line200k 7.5, year8 29.2, small 2.04 | 6.5, 21.4, 2.13 | kept |
| Draw and merge the busiest bands first, compress only once all colors fit | year8 21.4, year4 19.5 | 19.1, 12.9 | kept |
| List colors without branches and with a sparser hash table | year8 19.0 ms, 344 Mc | 19.4 ms, 355 Mc | rejected |
| Leave out rows at segment ends whose pixel centers are too far away to be covered | year8 1T 250 Mc, line200k 1T 38.6 | 244, 36.8 | kept |
| In large scenes every band is a compressed part of its own, instead of 40,000 tokens in order first | line200k 6.5 ms, 52,480 bytes | 4.35 ms, 52,917 bytes | kept |
| Small scenes go on with one palette instead of merging one per band | small 2.12 | 2.07 | kept |
| Threads start each other as a tree (a start takes 0.2 ms) | line200k 4.34, year8 18.8 | 4.36, 19.1 | rejected |
| Store a row of a segment only if it changes something | year8 1T 246 Mc, line200k 1T 37.7 | 253, 40.6 | rejected |
| 3 or 5 helping threads instead of 7 | year8 18.8, scatter200k 21.7, line200k 4.31 | 3: 20.9, 26.8, 4.43. 5: 19.6, 22.9, 4.33 | rejected |
| Only the lowest and highest point per pixel column | year8 18.9, line200k 1T 37.7 Mc | 17.4, about 26 Mc | rejected: errors up to 255, 3.6% of the pixels of year8 differ |

Trade-offs, not decided:

| choice | active | other |
| --- | --- | --- |
| Looser color matching when a scene does not fit in a palette, `looser_tolerances` in `png_palette.zig` | none: year8 is RGB, exact, 831,612 bytes, 18.5 ms | `{ 16, 24 }`: 231 colors, 262,657 bytes, about 16.8 ms. Largest error 16 of 255, mean 1.4, 26% of the pixels differ |
| The same with 24 from the first color on | | 113 colors, 205,399 bytes, 13.9 ms. Largest error 24, mean 2.1, 27% differ |
| `band_rows` | 64 | 32: year8 16.9 ms and scatter200k 20.2 ms, but year8 868,011 and line200k 54,180 bytes. 0.02% of the pixels of year8 differ by up to 8 |

Side effects:

- More scenes with many crossing lines fit in a palette than before. year4 and year7 were exact RGB (594 and 784 KB) and are
  palette images now (275 and 266 KB), with errors up to the limit of 24, mean 1.3 and 1.4.
- Blending is exact and only the final colors are matched, so the error stays within 24. Before, it added up: year6 had 41 and has 24.
- With one thread scatter200k takes 76.2 ms instead of 73.5, because indexes are replaced after merging.

After the round, whole process, median of 20, second of two runs of each in turn:

| script | wall ms before | after | cpu ms before | after | peak MB |
| --- | ---: | ---: | ---: | ---: | ---: |
| small | 3.23 | 3.25 | 3.0 | 3.1 | 2.6 |
| line200k | 13.8 | 10.7 | 36.4 | 30.3 | 13.8 |
| scatter200k | 30.0 | 29.3 | 128.3 | 130.2 | 20.9 |
| year8 | 41.1 | 26.5 | 230.6 | 119.9 | 29.3 |

Stages, median of 60:

| script | parse | data | font | layout | png before | png | png 1T before | png 1T | png bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 0.017 | 0.010 | 0.034 | 0.044 | 2.04 | 2.07 | | | 17,922 |
| line200k | 0.036 | 3.54 | 0.056 | 1.36 | 7.49 | 4.32 | 9.7 | 9.5 | 52,917 |
| scatter200k | 0.033 | 3.53 | 0.058 | 1.37 | 22.1 | 21.6 | 73.5 | 76.2 | 956,029 |
| year8 | 0.052 | 3.06 | 0.055 | 2.77 | 31.8 | 18.6 | 97.4 | 61.2 | 831,612 |

Where the rest of year8 is: the palette is full at the 10th band merged, when the threads have drawn and listed nearly all 24, threads take
1.6 ms to start, and returning memory takes up to 1.7 ms (4,900 page faults).

## Round 2: markers and compression

Scripts as before. "deflate" numbers are ms of one thread in a test program that only compresses the filtered rows of a finished
picture, including about 1 ms to skip background; the others are the png stage, `1T` with one thread. Pixels of the four scripts
and of all of `tests/render` are the same as before the round. Sizes are of the file, or of the stream for deflate.

| experiment | before | after | result |
| --- | --- | --- | --- |
| Only runs and literals, no earlier occurrences | scatter200k 954 KB, deflate 34.0 ms | 799 KB, 14.3 ms | a measurement: small too for line200k, but year8 967 KB instead of 831, scat8 (8 series of dots) 4.15 MB instead of 3.28 |
| Runs found as bit masks, tokens for matches at distance 1 and 3 that need one table lookup to write | see above | | kept |
| A match has to save bits compared to the runs and literals it covers (5 bits each, against 10 and log2 of the distance) | line200k 56.2 KB, text 53.7, building 92.9 | 45.9, 47.2, 85 | kept |
| Entropy of the literals instead of 5 bits | | no better | rejected |
| Hash of 8 bytes for palette images instead of 4 | line200k deflate 3.51 ms, scat2 31 ms | 3.45 ms, 26 ms, same size | kept. 5 or 6 bytes: scatter200k 951 or 878 KB instead of 808 |
| One earlier position per hash instead of two | weather_year deflate 5.6 ms | 4.7 ms, sizes up by 0.1 to 1.2% | rejected |
| Stop searching for 65,536 tokens if matches saved too little in the last 16,384 | scatter200k deflate 35 ms, 818 KB | 21.5 ms, 812 KB | replaced by the next one |
| Search less after misses: one more position left out per 32 misses, 2 misses forgiven per bit saved | scatter200k deflate 21.5 ms, year4 8.4 | 19.7, 5.2, building 84 to 88 KB | kept, and simpler |
| The same, literals written in bulk while positions are left out | scatter200k deflate 19.5 ms, weather_year 2.85 | 17.6, 3.24 | rejected |
| RGB: search only at the start of a pixel and after a run or match, and no lazy matching | year8 deflate 27.3 ms, 823.0 KB | 22.5 ms, 834.0 KB | kept, see trade-offs |
| Two tokens per write | scatter200k deflate 14.4 ms | 12.7 ms (runs only) | kept |
| Two histograms in turn | year8 deflate 17.2 ms | 17.3 to 17.6 | rejected |
| One branch for all conditions of a candidate | scat8 deflate 93.3 ms | 95.5 | rejected |
| Shortest run of 3, 5 or 6 instead of 4 | | sizes within 1 to 3% both ways | rejected |
| `tokenize` compiled for 1 and 3 bytes per pixel | year8 deflate 21.3 ms, scat8 68.5 | 20.9, 66.2 | kept |
| Repeated markers: a table of 512 entries instead of a 21 KB bitmap per tile; rows outside the band cut off without a call | scatter200k 1T 259 Mc | 234 | kept, later replaced by one y per column |
| Tiles 64 or 256 pixels wide instead of 128 | scatter200k 1T 234 Mc | 226, 253 | the first level cache is the limit; not needed with sorted markers (205 with 128, 204.6 with 64) |
| Markers of a tile sorted by subpixel position | scatter200k 1T 226 Mc | 219 | rejected, the next one is better |
| Markers of a tile sorted from top to bottom | 226 | 212 | kept |
| Sprite rows padded to 32 bytes, no mask | 212 | 215 | rejected: larger sprites |
| The last vector of a row overlaps the one before, no mask | 212 | 205, later 190.4 against 191.5 for blocks of 8 | kept |
| Write a row of a marker only if it changes something | 208 | 359 | rejected: 3.1 million more branch misses |
| Skip a marker if all its pixels are covered already | 191 | 227 | rejected: looking costs half as much as drawing, and few are covered |
| A marker is listed in the first band it reaches only | scatter200k 17.2 ms | 15.1 ms | kept: preparing is half the work, and that part had no threads |
| Look up all 16 pixels if 4 or more are partly covered | scatter200k 1T 208 Mc | 198 | kept |
| Threads group the markers, 32,768 at a time, while the other threads start | scatter200k 14.3 ms | 12.9 ms | kept, 1T 190 to 193 Mc |

Trade-offs, not decided:

| choice | active | other |
| --- | --- | --- |
| `levels` of coverage in `kernels/raster.zig` | 32 | 16: scatter200k 684 instead of 809 KB, year8 564 instead of 836 KB and 18.5 instead of 21.4 ms in the same run, line200k 42.1 instead of 46.9 KB, small 16.3 instead of 17.1 KB. Largest error 8 (year8: 14), mean over the picture 2.4 for scatter200k and 0.65 for year8, 30% and 18% of the pixels differ. Not visible at 400% |
| Search at every byte of RGB rows, with lazy matching | no | year8 822,821 instead of 835,904 bytes, png 1T 269 instead of 243 Mc |

Side effects:

- Files are smaller: -15% for scatter200k, -11% for line200k, -4.5% for small, -14% for year4, -5% over all of `tests/render`.
  Larger are year8 (+0.5%), three series of dots in RGB (+1.5%), and dots on a regular grid whose pattern repeats (400 x 400 values: +11%,
  where matches of 4 to 7 bytes pay).
- One thread is as fast as before for small, line200k and year8, and takes 39% fewer cycles for scatter200k.

After the round, whole process, median of 20, second of two runs of each in turn:

| script | wall ms before | after | cpu ms before | after | peak MB |
| --- | ---: | ---: | ---: | ---: | ---: |
| small | 3.36 | 3.23 | 3.1 | 3.0 | 2.6 |
| line200k | 10.7 | 10.6 | 30.2 | 30.7 | 13.3 |
| scatter200k | 29.4 | 20.0 | 128.3 | 94.1 | 21.0 |
| year8 | 26.0 | 26.0 | 117.8 | 116.3 | 29.3 |

Stages, median of 60, and of 40 for one thread:

| script | parse | data | font | layout | png before | png | png 1T before | png 1T | png bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 0.016 | 0.010 | 0.034 | 0.043 | 2.08 | 2.06 | | | 17,123 |
| line200k | 0.034 | 3.47 | 0.056 | 1.31 | 4.43 | 4.39 | 9.6 | 9.6 | 46,939 |
| scatter200k | 0.034 | 3.54 | 0.058 | 1.37 | 21.6 | 13.3 | 76.7 | 47.0 | 808,888 |
| year8 | 0.052 | 3.18 | 0.057 | 2.74 | 19.4 | 19.0 | 61.4 | 60.3 | 835,904 |

Where the rest of scatter200k is, with one thread: 38% drawing markers (about 15 cycles per row of a marker, mostly loads and stores
that cross cache lines), 38% deflate, 6% blending. With threads, starting them and the page faults of their memory come on top.

## Round 3: small plots and startup

Two scripts are new in `bench/gen.sh`: `typical` (two series of 100 points, legend, title, labels, time axis) and `line500` (one noisy line of
500 points). Numbers are ms of the whole process on one core (`taskset`), where repeated medians differ by 0.01 to 0.05, unless they say "png"
(that stage, one core) or "8 cores". On all cores the clock of this machine changes with the load, and single runs of a small plot take 2 to 9 ms.

Where the time of `small` was at the start, 2.94 ms: an empty program 0.40, of which 0.12 was a stack for signal handlers; `mplot -V`
0.47 to 0.53; the stages 2.16. A new page of 4 KB costs 1.8 us, 1.15 us if many are requested at once, and a huge page of 2 MB 200 us. There were 323 page faults.
System calls were read from the source and not traced.

| experiment | before | after | result |
| --- | --- | --- | --- |
| Bitmaps of a marker only for the positions within a pixel that are used, not all 16 | small png 2.05 | 1.63 | kept |
| Profiles of steep lines computed 8 pixels at a time instead of one | typical png 6.05 | 5.59 | kept |
| Edges of outlines sorted by pixel row with counting instead of pdq, room for them reserved, dots outside the band skipped by y | small png 1.63, typical 5.59 | 1.54, 5.33 | kept |
| Buffers of a band straight from the system, where they are zero, instead of `@memset` | small 2.45, 319 faults | 2.50, 390 faults | rejected |
| Drawing starts with 2 MB in one aligned block, which becomes a huge page | small 2.45, typical 6.44 | 2.29, 6.29 | kept |
| The same with 768 KB populated by `madvise` | small 2.29 | 2.27 | rejected: same gain, only for Linux |
| The same for every command | `-V` 0.50 | 0.60 | rejected, only for png: 0.38 with the next one |
| No alternative signal stack (256 KB per thread, cleared by the startup code) | small 2.26, 123 faults, typical 5.94 | 2.12, 59 faults, 5.80 | kept |
| The same block for every thread | 8 cores: year8 26.0, 100 points 4.79, line200k 9.35 | 24.2, 5.06, 9.65 | kept only for scenes that mix colors: year8 24.4, others as before |
| Whole program in ReleaseSmall | small 2.12, typical 5.81, 1,592 KB | 3.62, 10.5, 959 KB | rejected |
| ReleaseSafe | small 2.12 | 2.83, 1,498 KB | rejected |
| ReleaseSmall for cold parts only | | | not built: the whole program in that mode has only 5 page faults fewer, about 0.01 ms |
| No unwind tables | 1,592 KB | 1,560 KB, same time | rejected |
| Map the code with one `madvise` instead of by page faults | small 2.01 | 2.05 | rejected |
| Deflate: filter bytes and spans under 4 bytes without the match finder, Adler-32 with vectors from 16 bytes on, the rest of a long run in one write | small 2.12, typical 5.82 | 2.02, 5.57 | kept |
| Compare a row with the one above before filtering it | small png 1.415, typical 5.02 | 1.383, 5.04 | rejected: 0.03 against 0.02 |
| The same only after an equal row | small png 1.415 | 1.397 to 1.428 | rejected |
| Dots of a grid written without a call to `memset` | small png 1.436 | 1.444 | rejected |
| Surface and filtered rows cleared with inline stores | small png 1.44, typical 5.09 | 1.49, 5.26 | rejected: stores that cross cache lines |
| Surface and coverage aligned to 64 bytes | small png 1.44 | 1.44 | rejected |
| Sprites checked for overlaps while they are drawn, instead of before | small png 1.44, typical 5.09 | 1.41, 5.01 | kept |
| `put` inlined for edges within one pixel | small png 1.418, typical 5.00 | 1.410, 4.98 | rejected: too little |
| Blocks of 16,384 tokens instead of 32,768 | typical png 5.00, 77,324 bytes | 5.03, 76,452 bytes | rejected |
| Small scenes: one thread draws, another compresses, same bytes | 8 cores: typical png 4.99, small 1.41 | 4.6 at best and 9 in the median, small 2.75 | rejected |
| Small scenes: bands on 7 threads | 8 cores: small png 1.42, typical 5.0 | 3.0, 4.4 | rejected for these two |
| Threads from 0.2 ms of estimated drawing instead of 4 ms | 8 cores: 100 points 7.7, line500 10.9, 3,000 markers 17.3, 10,000 markers 19.7 | 4.8, 5.3, 9.1, 11.6 | kept, see the next one |
| From 0.1 ms | 8 cores: 50 points 6.6 to 8.5, 1,000 markers 9.7 | 5.8, 7.0 | kept |
| From 0.08 ms, which includes typical | 8 cores: typical 6.5, cpu 6 | 6.9, cpu 24 | rejected |

Not changed: the output file is written next to the old one and then renamed. That costs 0.08 ms on tmpfs and about 0.15 ms on ext4 compared to
standard output, and keeps the old image if something fails.

Trade-offs, not decided:

| choice | active | other |
| --- | --- | --- |
| `flatness` in `raster_fill.zig`, the distance between a curve and its lines | 0.04 pixels | 0.1: small png 1.39 instead of 1.42, typical 4.88 instead of 5.00. 0.06 to 0.14% of the pixels differ by up to 29 of 255 (mean of those 9), in scatter200k 27% by up to 24. Files are up to 1.1% larger |
| `worth_threads` in `png.zig` | 0.1 ms | 4 ms, as before: with 8 cores such plots take up to twice as long, but less than half of the CPU time (line500: 12 instead of 23 to 26 ms) and 3 instead of 10 MB. With one core they are faster: line500 10.1 instead of 11.9 ms, 3,000 markers 13.8 instead of 17.5 |
| 2 MB blocks | png, and threads of scenes that mix colors | none: small +0.16 ms, year8 +1.6 ms, but peak memory of 2.6 instead of 3.6 MB for small and 28 instead of 40 MB for year8 |

Side effects: plots between the old limit for threads and the new one choose their palette the way large plots do. If they have more than about 96
colors, some of them change. That is so for 11 of the 31 pictures of `tests/render`. Measured against exact colors, the error is at most 24 of 255 before and
after, on average larger in some (`building` 0.031 instead of 0.010) and smaller in others (`legend_rows` 0.0015 instead of 0.0056).
`legend_columns` was exact RGB with 166 KB, and is a palette image with 75 KB and an error of up to 24 in 0.26% of the pixels. No difference to be
seen at 400% in the three pictures looked at. All benchmark pictures are identical to round 0.

After the round, whole process on 8 cores, median of 20, second of two runs of each in turn:

| script | wall ms before | after | cpu ms before | after | peak MB before | after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 3.33 | 2.35 | 3.1 | 2.2 | 2.6 | 3.7 |
| typical | 9.15 | 6.85 | 8.8 | 6.5 | 3.1 | 3.5 |
| line500 | 12.6 | 5.6 | 12.0 | 22.9 | 2.9 | 9.4 |
| line200k | 10.8 | 9.4 | 30.6 | 32.4 | 13.1 | 12.8 |
| scatter200k | 19.7 | 18.9 | 92.1 | 96.2 | 20.7 | 18.6 |
| year8 | 26.5 | 24.6 | 119.7 | 120.6 | 29.2 | 39.5 |

On one core, median of 300: small 2.97 to 2.01, typical 7.16 to 5.53, line500 11.4 to 11.9, `mplot -V` 0.48 to 0.35. The program has 1,593 KB (1,591 before).

Stages, median of 60, and of 30 for one thread:

| script | parse | data | font | layout | png before | png | png 1T before | png 1T | png bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 0.016 | 0.010 | 0.034 | 0.043 | 2.07 | 1.43 | 2.18 | 1.46 | 17,123 |
| typical | 0.022 | 0.034 | 0.037 | 0.085 | 6.05 | 5.03 | 6.13 | 5.03 | 77,324 |
| line500 | 0.030 | 0.081 | 0.047 | 0.074 | 10.3 | 4.77 | 10.4 | 12.1 | 165,081 |
| line200k | 0.035 | 3.54 | 0.058 | 1.30 | 4.42 | 3.93 | 9.8 | 9.3 | 46,939 |
| scatter200k | 0.034 | 3.33 | 0.055 | 1.39 | 13.0 | 11.8 | 47.1 | 46.9 | 808,888 |
| year8 | 0.052 | 3.06 | 0.055 | 2.80 | 19.0 | 16.3 | 60.3 | 59.8 | 835,904 |

Where the rest of `small` is, about 2.0 ms on one core: an empty program 0.28, the huge page 0.2, compressing and filtering about 0.6, outlines
about 0.25. The code runs for the first time in every process, which costs roughly 0.3 ms more than in the profiler.

## Round 4: data, layout and scaling

Times are ms unless noted. "wall" is the whole process on 8 cores, Mc are million cycles, 1T is one thread. `rows2M` is a file with 2 million rows (31 MB), `cols20` has
200,000 rows and 20 columns (33 MB) of which 2 are used. Later rows start from the kept ones before.

| experiment | before | after | result |
| --- | --- | --- | --- |
| Count rows and parse in one pass: chunks at fixed places, each thread claims its rows in order | data 1T line200k 32.8 Mc; cols20 180 Mc | 31.0; 117 | kept with the next one: alone rows2M data 30 to 44 |
| Columns on 4 KB pages, since threads that share a fresh 2 MB page each clear all of it | wall line200k 9.40, year8 24.3, rows2M 47.4, cols20 19.1 | 8.84, 23.7, 37.8, 15.0 | kept |
| One set of threads for data and png (`crew.zig`). Starting one costs 30 to 80 us, waking one 2 | wall 9.38, scatter 18.0, year8 23.7 | 9.28, 17.6, 23.2 | kept |
| Map files without populating the pages | wall line200k 8.72, cols20 14.8 | 8.62, 14.0 | kept |
| Read files instead of mapping them | wall 20,000 rows 4.96, line200k 6.54, rows2M 28.5 | 5.21, 8.11, 53.0 | rejected |
| A thread per 256 KB instead of 512 KB | wall line200k 8.65 | 8.21 | kept, see below |
| Do not unmap sources and helper memory before the end | wall line500 5.39, line200k 8.21 | 4.70, 7.49 | kept |
| Layout (extents, mapping, reduction) in parts on the same threads | wall line200k 7.49, rows2M 37.8 | 7.69, 40.9 | kept with the next one |
| The same with 4 KB pages | wall line200k 7.76, year8 25.8, rows2M 38.6 | 6.93, 23.1, 31.1 | kept |
| Estimate the rows from 4 places instead of 16 | wall line200k 7.22, rows2M 31.6 | 7.13, 30.7 | kept |
| Numbers in pairs with the predicted point, else one by one | cycles per number: line 48, 50; scatter 52; %g 51 | 36, 41; 39; 90 to 140 | rejected: slow if the decimals vary |
| Pairs, each number looks for its point | the same | 45, 47; 46; 46 | replaced |
| Digits of both first, then convert | the same | 40 to 46; 42 to 47; 47 to 64 | rejected |
| Predict after 8 equal pairs, in one loop | the same | 41, 49; 50; 55 | rejected: too many registers |
| The same with a loop of its own for regular columns | the same, year 52 | 32, 36; 35.5; 54, year 38 | kept. wall rows2M 29.5 to 27.3 |
| No division | | about 4 of 32 cycles less | only measured: the result would not be exact |
| `#` search with vectors only | index 1.66 c/byte | 1.65 | rejected |
| Row ends written 2 or 4 at a time | index 1.51 to 1.66, year 1.38 | 1.32 to 1.53, year 1.45 to 1.56 | rejected: mixed |
| Threads from 128 KB (64 KB each) instead of 512 KB | wall 268 KB 5.23, 680 KB 10.19, 847 KB 5.59, 1.7 MB 6.03 | 4.93, 9.62, 5.20, 5.70 | kept |
| Threads from 64 KB (32 KB each) | wall 170 KB scatter 8.14, 268 KB 5.06 | 8.12, 4.86 | rejected: too little |
| Chunks of 16 KB instead of 32 KB | wall rows2M 28.1, cols20 12.4 | 29.3, 14.6 | rejected |
| Chunks of 64 KB | wall cols20 12.0, line200k 6.58 | 10.5, 6.68 | kept |
| Chunks of 128 KB | wall line200k 6.58, cols20 12.0 | 7.84, 11.0 | rejected |
| Hash maps for sources, tables, names and columns | data: 4,000 named columns 46.8, 2,000 files 29.1 | 3.4, 13.2 | kept: was quadratic |
| Edges of a rectangle blended as columns, its rows as runs, palette index of a color looked up once | png: histogram with 2,000 bins 48.7, 1,000 highlights 44.1 | 18.9, 18.7 | kept. Same pixels, the palette may have another order |
| Threads for many such rectangles | png 18.9, 17.7 KB; 18.7, 20.5 KB | 4.4, 28.3 KB; 4.4, 40.8 KB | not kept: larger files, see below |
| Memory starts over with each plot of a script | wall 500 plots 309, 1,000 plots peak 708 MB | 248, 250 MB | kept |
| Fonts opened once per script | wall 500 plots 248, 1,000 plots 250 MB | 233, 14 MB | kept. The first version crashed, because what a font remembers was in the memory of the plot |
| Fallback fonts chosen anew for each plot | | 241 | kept: otherwise a plot could look different after another one |

Not tried: columns of `f32` (too coarse for times), ranges found while parsing (the scan is 20 to 40% of the layout, which now runs on all threads), `raster.Renderer.init` on
several threads (0.3 to 0.9 ms, mostly for year8).

Trade-offs, not decided:

| choice | active | other |
| --- | --- | --- |
| Threads for images with hundreds of rectangles with fractional edges (`op.work` of `.rect` in `raster.zig`) | none: 18.9 ms, 17,739 bytes | 4.4 ms, 28,252 bytes for the histogram, and 20,480 to 40,758 bytes for the highlights |
| Number kernel | fast for columns with a fixed number of decimals: 32 to 38 cycles | every number for itself: 45 to 47, but 46 instead of 54 for `%g` |

Scaling after the round, wall, median of 40:

| file | before | after |
| --- | ---: | ---: |
| 20,000 rows | 5.96 | 4.66 |
| 200,000 rows | 9.66 | 6.27 |
| 2,000,000 rows | 48.2 | 26.4 |
| 2 of 2 columns | 9.81 | 6.42 |
| 2 of 20 columns, first and last | 19.2, 19.1 | 9.6, 9.8 |

Wall time for 500, 1,000 and 2,000 of each: inline series 34, 55, 102; series with a legend 24, 37, 68; labels 18, 40, 46; arrows 21, 24, 39; files 38, 59, 122;
columns as series 30, 47, 88; plots (500 and 1,000) 242, 473. Also in proportion: up to 16,000 added tics, labels, words in a title, settings, terms in an expression and time
rows. svg and eps were tested with up to 8,000 labels, tics and series.

After the round, `benchrun`, 20 runs, second of two runs of each in turn:

| script | wall ms before | after | min before | after | cpu ms before | after | peak MB before | after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 2.42 | 2.28 | 2.14 | 2.12 | 2.1 | 2.0 | 3.5 | 3.7 |
| line200k | 9.35 | 7.15 | 9.05 | 6.14 | 32.9 | 33.6 | 12.5 | 14.5 |
| scatter200k | 18.7 | 16.1 | 17.5 | 14.0 | 93.0 | 96.0 | 17.3 | 18.5 |
| year8 | 24.6 | 23.5 | 23.2 | 19.2 | 123 | 139 | 40.0 | 36.6 |

year8 varies most. In the first run its median was 24.2 before and 26.3 after. With 120 runs in turn it was 26.4 and 21.2. The program that comes later in each turn
is up to 10% slower there, in either order. With one core (`taskset`): line200k 19.1 to 16.7, scatter200k 57.8 to 54.7, year8 70.0 to 67.3. With two: 12.6 to 10.9, 36.0 to 37.4
(first quartile 33.7 to 31.1), 41.8 to 37.4.

Stages, median of 60:

| script | data before | after | layout before | after | png before | after | sum before | after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 0.011 | 0.016 | 0.042 | 0.044 | 1.42 | 1.43 | 1.53 | 1.54 |
| typical | 0.036 | 0.039 | 0.087 | 0.087 | 5.01 | 5.05 | 5.19 | 5.24 |
| line500 | 0.084 | 0.063 | 0.074 | 0.062 | 4.77 | 2.48 | 5.00 | 2.66 |
| line200k | 3.45 | 1.74 | 1.26 | 0.65 | 4.02 | 2.23 | 8.83 | 4.71 |
| scatter200k | 3.35 | 1.81 | 1.38 | 0.77 | 11.9 | 9.76 | 16.7 | 12.4 |
| year8 | 3.03 | 1.56 | 2.77 | 0.91 | 16.4 | 13.8 | 22.3 | 16.4 |

The profiler draws the same plot many times in one process, so its threads exist already, which flatters the times after the round. `--threads 1` of the profiler allows one
helper for png. That took longer than before (line200k 5.8 to 7.5, scatter200k 26 to 37), unlike a process that has only two cores. The cause is not known: perhaps a helper that
is woken stays on the core next to its caller, which shares the FPU, while a new thread goes to a free module.

svg and eps, wall, median of 60:

| script | svg before | after | eps before | after |
| --- | ---: | ---: | ---: | ---: |
| small | 2.03 | 2.07 | 2.05 | 2.10 |
| line200k | 7.53 | 3.88 | 7.11 | 3.85 |
| scatter200k | 25.7 | 23.8 | 18.6 | 16.8 |
| year8 | 11.8 | 7.10 | 11.8 | 7.01 |

## Round 5: review

Mistakes that a review found. "Before" is the end of round 4. Pixels of the six scripts are identical to before, and for the four that round 0 has, to round 0.

| experiment | before | after | result |
| --- | --- | --- | --- |
| Markers beyond the last bin of the row sort share it (`sortRows`) | crash at 1100 dpi and more, 2 of 3 at 1000 dpi or `lw 50`, wrong place at `lw 25` | drawn | kept. Same speed |
| Outlines of large markers as one shape per series, equal places once, shared by threads | png, 200 `filledcircle`, 1 thread: `lw 1000` 2394 | 620 | kept, with the next one |
| Blocks of 16 zeros skipped when coverage is summed | 620 | 132 | kept. Same pixels |
| The same for `lw 180` | `filledcircle` 195, `o` 208, `plus` 101 | 24, 33, 15 | kept, see below |
| The zero skip only for rows of 64 pixels and more, to spare letters | small 1.433 to 1.443, typical 5.04 to 5.08 | 1.422 to 1.461, 5.02 to 5.03 | rejected: no clear gain, more code |
| Automatic y range includes where lines cross a fixed x range, every part scanned | layout of line200k with `xr` 5.04 | 5.25 | rejected, the next one does the same |
| Only parts on both sides of a limit scanned | 5.02, 5.05 | 4.95, 5.10 | kept |
| A handler says that a mapped file was cut short | 26 of 40 runs killed by a signal | message and exit code 1 | kept. The first version could print the message once per thread |
| A replaced file keeps its permissions | | | kept. Not measurable |
| eps does not depend on dpi, least sizes in pixels only for png | | | kept |
| Time labels: round times, year or date always with the right label | layout of typical 0.087 | 0.096 | kept: 9 us for right labels |
| Labels taken away by `xticadd` once | the date moved next to the added label and touched it | | rejected: repeated until nothing touches |

Pixels of large markers: identical to before except `o` at `lw 180` (13 pixels, largest error 29 of 255, mean of these 6.5) and `filledcircle` at `lw 180` (1 pixel, 29).
Where outlines of one series overlap, the larger coverage counts, as for small markers.

The program of before and the one of after in turn, one run each, 200 to 600 pairs, wall, median:

| script | before | after | |
| --- | ---: | ---: | ---: |
| small | 6.08 | 6.12 | +0.7% |
| typical | 8.75 | 8.93 | +2.0% |
| line500 | 5.12 | 5.10 | -0.4% |
| line200k | 6.88 | 6.91 | +0.3% |
| scatter200k | 17.3 | 17.6 | +1.6% |
| year8 | 23.6 | 23.9 | +1.1% |

So the fixes cost about 1%, which is not more than the noise. The clock of the CPU was low for many of the short runs here, which is why small takes 6 and not 2.4.
svg and eps, 100 pairs: -4% to +4%, line200k svg 3.45 and 3.46, eps 3.53 and 3.54.

After the round, `benchrun`, 20 runs, three series of each in turn, the middle one of three for every number:

| script | wall ms before | after | min before | after | cpu ms before | after | peak MB before | after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 2.37 | 2.54 | 2.23 | 2.22 | 2.2 | 2.2 | 3.7 | 3.7 |
| line200k | 6.81 | 6.85 | 6.13 | 6.19 | 32.1 | 31.4 | 13.6 | 14.3 |
| scatter200k | 15.8 | 15.9 | 14.0 | 14.2 | 93.6 | 90.7 | 19.2 | 20.1 |
| year8 | 23.1 | 25.2 | 19.7 | 19.2 | 139 | 145 | 38.4 | 38.8 |

year8 varies from 21.5 to 26.5 before and from 23.8 to 26.0 after. In 60 runs in turn it was 25.0 and 24.5 before, 23.3 and 23.0 after.

Stages, median of 60:

| script | data before | after | layout before | after | png before | after | sum before | after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 0.016 | 0.016 | 0.044 | 0.045 | 1.44 | 1.44 | 1.55 | 1.55 |
| typical | 0.037 | 0.037 | 0.087 | 0.096 | 5.03 | 5.03 | 5.22 | 5.22 |
| line500 | 0.065 | 0.061 | 0.064 | 0.061 | 2.70 | 2.50 | 2.90 | 2.68 |
| line200k | 1.75 | 1.75 | 0.65 | 0.65 | 2.27 | 2.28 | 4.75 | 4.78 |
| scatter200k | 1.79 | 1.83 | 0.76 | 0.76 | 9.82 | 9.94 | 12.5 | 12.6 |
| year8 | 1.60 | 1.55 | 0.92 | 0.92 | 13.9 | 13.8 | 16.5 | 16.4 |

line500 is noise: in turn it was 2.48 before and 2.51 after.

## Result

Wall ms of the whole process, output to a file. The C# CLI is the baseline of `README.md` here, a median of 3 that was not measured again. Round 0 and the final
version are fresh: `benchrun`, 20 runs, three series in turn, the middle one of three.

| script | C# | round 0 | final | C# / final | round 0 / final |
| --- | ---: | ---: | ---: | ---: | ---: |
| small | 541 | 4.63 | 2.54 | 213 | 1.8 |
| line200k | 5080 | 13.95 | 6.85 | 742 | 2.0 |
| scatter200k | 7835 | 29.9 | 15.9 | 493 | 1.9 |
| year8 | 4885 | 40.9 | 25.2 | 194 | 1.6 |

small is the least certain, since the clock of the CPU is low in some series: round 0 had 3.48, 4.63 and 8.80, the final version 2.41, 2.54 and 2.67. By the fastest run of a
series it is 3.21 and 2.22, a factor of 1.4.

| script | cpu ms C# | round 0 | final | peak MB C# | round 0 | final |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 553 | 4.2 | 2.2 | 75 | 2.5 | 3.7 |
| line200k | 5038 | 36.3 | 31.4 | 140 | 14.9 | 14.3 |
| scatter200k | 7854 | 128 | 90.7 | 87 | 21.6 | 20.1 |
| year8 | 5024 | 229 | 145 | 104 | 26.2 | 38.8 |

small and year8 need more memory than in round 0, because of the blocks of 2 MB. Without them it was 2.6 and 28 MB, see the trade-offs of round 3.
