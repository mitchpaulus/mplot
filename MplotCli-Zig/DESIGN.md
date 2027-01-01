# mplot in Zig: design

A port of the mplot CLI that draws its own PNG, SVG and EPS. It uses only the Zig
standard library, runs no other program to draw, and optimizes for raw speed.
The mplot language is defined by `../MplotLib/antlr/Mplot.g4` and `../docs/doc.md`.

```
script -> lexer -> parser -> spec.Plot -> resolve -> [spec.Series]
                                                          |
                         data files -> data -> [SeriesData]
                                                          v
                        font, text ------------------> layout -> scene.Scene
                                                                     |
                                                raster + png  |  svg  |  eps
```

Shared types are in `geom.zig`, `scene.zig`, `spec.zig` and `rational.zig`. Read them first.
Everything between two modules goes through those types or the functions listed here.

## Rules

- Zig std only. No C, no libc requirement, no `build.zig.zon` dependencies, no embedded third party files.
- Arenas instead of single frees: one for the whole process run, one that starts over with every plot, and one per drawing thread. Modules take
  `gpa: Allocator` and do not free piecemeal. Large scratch buffers that can be reused should be reused. What has to outlive a plot, such as fonts
  and what is remembered about them, must not be allocated with the plot's `gpa`.
- Errors meant for the user go through `diag.zig`: `diag.fail(gpa, "...", .{...})` stores the message and
  returns `error.Reported`. `cli.zig` prints it to stderr and exits with 1. No stack traces for bad input.
  `diag.warn` stores a warning, which is printed once the plot is drawn. Both are for the main thread only.
- The language server runs for long, so it uses a general allocator and an arena per request instead.
- No panics or undefined behavior on any input: scripts, data files and font files are untrusted.
  Use checked reads in the font parser. Guard float to int casts against NaN, infinity and overflow.
- Comments and messages say what the code does. Keep files focused and functions short enough to read.
- Must cross-compile for x86_64-linux, x86_64-windows, x86_64-macos and aarch64-macos.
- Write to the user's disk only what was asked for, and the font index. The index may create its directory and the one above it.
- `zig fmt` clean.

## Public functions

```zig
// diag.zig
pub const Error = error{Reported} || Allocator.Error;
pub fn fail(gpa: Allocator, comptime fmt: []const u8, args: anytype) Error;   // stores message
pub fn message() []const u8;
pub fn warn(gpa: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!void;
pub fn takeWarnings() []const []const u8;

// lexer.zig, parser.zig
pub const SyntaxError = struct { line: u32, column: u32, end_column: u32, message: []const u8, kind }; // 1-based line, 0-based column
// kind says whether the text breaks the grammar or a setting has a bad value
pub const ParseResult = union(enum) { plots: []spec.Plot, syntax_errors: []SyntaxError };
pub fn parse(gpa, source: []const u8, base_dir: ?[]const u8, string_args: []const []const u8) diag.Error!ParseResult;

// resolve.zig: array length rules, one Series per index, tic label checks
pub fn resolveSeries(gpa, plot: *const spec.Plot) diag.Error![]spec.Series;

// time_format.zig: letter formats ("yyyy-mm-dd hh:nn") and strftime formats ("%Y-%m-%d")
pub const Format = struct { ... };
pub fn checkReadable(gpa, f: *const Format) diag.Error!void;       // some specifiers are only for writing
pub fn datesOf(f: *const Format) Dates;                            // whether times in it have a year and a day
pub fn compile(gpa, text: []const u8, warnings: *std.ArrayList([]const u8)) diag.Error!Format;
pub fn parseTime(f: *const Format, text: []const u8) ?f64;         // seconds since 1970, null if no match
pub fn formatTime(f: *const Format, seconds: f64, w: *std.Io.Writer) !void;
// number_format.zig: printf style formats for `yf` and `xf`: %g %f %e %d %x %s-free text, flags, width, %%
pub fn formatNumber(w: *std.Io.Writer, format: ?[]const u8, value: f64, step: f64) !void;

// data.zig
pub const SeriesData = struct { xs: []const f64, ys: []const f64 };  // NaN y marks a gap
pub fn load(gpa, io: std.Io, plot: *const spec.Plot, series: []const spec.Series) diag.Error![]SeriesData;
pub fn headerNames(gpa, io, source, base_dir, separator, skip) ...;   // used by --headers and lsp

// font.zig: sfnt parser (glyf and CFF outlines), font lookup, built-in stroke font
pub const Font = struct { ... };
pub fn find(gpa, io, environ: *const std.process.Environ.Map, family: ?[]const u8) diag.Error!*const Font; // never fails for a missing font
pub const Finder = struct { ... };                                     // fonts shared by the plots of a script
pub fn outline(f: *const Font, gpa, glyph: u32, out: *geom.Path) Allocator.Error!void; // appended in em units, y up
pub fn familyName(f: *const Font) []const u8;                          // for svg font-family
// text.zig: markup, line breaks, kerning, shaping, measuring
pub const Layout = struct { runs: []const font.Run, width: f32, ascent: f32, descent: f32, line_height: f32, lines: u32, cap_height: f32 }; // y of first baseline is 0
pub const Align = enum { left, center, right };
pub fn layout(gpa, f: *const Font, text: []const u8, size_px: f32, alignment: Align, markup: bool) Allocator.Error!Layout;

// layout.zig
pub fn build(gpa, io: std.Io, plot: *const spec.Plot, series: []const spec.Series, data: []const data.SeriesData, f: *const Font) diag.Error!scene.Scene;

// main_render.zig: all of the steps above, gives the bytes of the image file
// cli.zig: options, destinations, messages; cli_output.zig: writing files; cli_help.zig: help text

// backends, each writes the complete file
pub fn write(gpa, s: *const scene.Scene, w: *std.Io.Writer) !void;     // svg.zig, eps.zig
pub fn write(gpa, io: std.Io, s: *const scene.Scene, w: *std.Io.Writer) !void; // png.zig (uses raster.zig, deflate.zig)

// crew.zig: threads that stay until the process ends, for data, layout and png. One job at a time, from the main thread
pub fn start(io, count: usize, shared: anytype, comptime function: fn (@TypeOf(shared), place: usize) void) void; // helpers may come late
pub fn finish() void;                                                  // waits for those that came
pub fn each(io, helpers: usize, count: usize, shared: anytype, comptime function: fn (@TypeOf(shared), i: usize) void) void; // parallel loop
```

`font.Run` is `{ font, size (px), dx, dy (offset from the text origin, y down), text (utf-8), glyphs: []{id, x}, width }`.
Glyph `x` is relative to the run start, in pixels. `width` is the run's advance.

## CLI

```
mplot [-c] [-s STRING]* [OVERRIDES] FILE
mplot -d FILE | --headers FILE | keywords | lsp | -h | --help | -V | --version
```

- Renders by default. `-c` is accepted and means the same thing. `-g` is an error that says it was removed.
- Destination, in order: the script's `out`; stdout if it is not a terminal; otherwise the script's name with
  `.mplot` replaced by (or without `.mplot`, followed by) the extension of the output type. A script from stdin
  with stdout on a terminal and no `out` is an error. Output is binary safe.
- A relative `out` is relative to the working directory, as it is today.
- Write a file only after the image is complete, so a failure never leaves a partial or truncated file. The new file replaces the
  old one and keeps its permissions. Links, devices and files in a directory that is not writable are written in place.
- A plot that replaces the file of an earlier plot in the same script gives a warning, and so do several plots on stdout.
- `--dpi`, `--font-name`, `--font-size`, `--output-type`, `-s`, `-`, stdin input, `-d`, messages and
  exit codes follow `../MplotCli/Program.cs`.
- `--headers` lists the names that can be used for columns, by the rules for loading data: after the lines to skip, blank lines
  and comments, split by the script's separator, trimmed, without empty ones, for files of any name. A file that cannot be read is an error.
- `keywords` and `lsp` match the C# version.

## Language

Same language as the grammar, with these differences:

- `gnuplot "..."` is not supported. It is a clear error at its position, since ignoring it could draw a wrong plot.
  The keyword is not listed by `keywords`, completion or hover.
- ANTLR looks ahead without limit, so a token that fits two rules goes to the one that lets the whole file parse.
  `text "a" 1 2 s "name"` is a label followed by a series, `text "a" 1 2 w 6` is a label followed by a width, and
  `xhighlight 1 2 red *` is a highlight followed by a line color. The parser has to backtrack for these.
- There is no column 0. It is an error that says so.
- The lexer takes the longest match at each position, and the first rule in the grammar on a tie (`lw2red` is three tokens).

## Meaning

- **Sizes.** `w` and `h` are inches, `fs` is points (1/72 inch), `lw` is 1/384 inch, `lmargin` and `rmargin` are character widths.
  Changing `dpi` changes only the pixel count, except that a png has no line under 0.7 pixels, no frame or tic under 1 and no marker
  under 3, since those would fade away. An eps has no pixels and is the same for every `dpi`. When `lw` is not set, a line or scatter series with a marker uses 1 and others use 4.
- **Series styles.** `line` sets the default marker to none if no marker was set before it. A `line` series with a marker draws both.
  `scatter` draws only markers, and keeps the circle if the marker is none only because of `line`. `hist` draws solid boxes from zero with a thin black border, as wide as `binsize` if set, otherwise the
  smallest gap between neighboring x values. `fstep` goes vertically first, then horizontally.
- **Labels.** With one series and no `ylabel`, the y label is the series name if set, otherwise the y column's name if it is used by name
  (shown literally, without markup).
- **Markup.** In titles, labels, legend entries, tic labels and annotations `_` and `^` lower or raise the next character or `{group}`.
  A backslash makes the next character literal. Newlines break lines.
- **Data.** Rows are split by the series' separator; each series uses its own. Comma separated fields may be quoted.
  Lines starting with `#` are comments. A blank line, an empty cell, a value that is not a number, or a true `ignore` makes a gap in a line.
  If any column is used by name, the first line after `skip` is the header, and a missing name is an error that lists the names there are.
  Otherwise a first line that does not parse is treated as a header and dropped. A series that ends up with no points is a warning.
  A point between two gaps is drawn as a dot, since a line needs two points.
- **Auto separator.** As `AutoSeparator` in `../MplotLib/MplotListener.cs`: by extension, then tabs, then equal comma counts, then whitespace.
- **Expressions** use floating point. Comparison and logic give 1 or 0. Division by zero gives a gap.
- **Ranges.** With a fixed x range, an automatic y range covers what shows of the series: points, the parts of lines that cross
  the range even if no point is in it, and boxes that reach into it.
- **Time axis.** x values are parsed with `tf`. Tics fall on round units (seconds to years), with a default format that suits the step.
  The year, or for times of day the date, is on a second line under the first label and wherever it changes. If
  that does not fit, there are fewer labels, so that none seems to belong to another date. A date that the data does not have is
  not shown. If `xtics` gives more tics than there is room for labels, the labels are at round times. Times have no time zone, so `%z` in `tf` converts to UTC.
- **Dates without a time axis.** A date in the x range, a text or a highlight, and a date format for the tics, give a warning.
- **Secondary axes.** `y2` series use the right axis. If an axis has no series, tics set on it use the range of its opposite axis.

## Look

Our own. Clean and close in spirit to what mplot plots look like today: white background, black frame on four sides, tics inward
and mirrored (outward and not mirrored with `ticsout`), light dotted grid, black sans-serif text.

- Tic steps are 1, 2 or 5 times a power of ten, chosen from the space available so labels never overlap or run off the image.
- Automatic ranges extend to the next tic. Time ranges stay tight to the data.
- Margins come from measured text, never from guesses. `lmargin` and `rmargin` override.
- The legend has a marker and line sample per series, and sits where the position keyword says. Outside positions make room for it.
  Without a position it takes the first of upper right, upper left, bottom right and bottom left where it hides no data, text or
  arrow, and stays in the upper right if there is none.
- Series are clipped to the plot area. Markers on the edge are drawn whole.

## Speed

Budget on this machine for a release build: 10 ms for a small plot at 2304x1536 from exec to exit, 50 ms for 200,000 points.

- Memory map or read files in one call. If another program cuts a mapped file short, a signal handler says so and ends the
  process. Find separators and newlines with SIMD. Parse numbers with an exact fast path, and `std.fmt.parseFloat` for the rest.
  Read a file once even if many series use it, and only the columns they need.
- Text of 128 KB or more is parsed by several threads, in chunks of 64 KB at fixed places. A thread finds the rows of its chunk, waits its turn to
  claim their place in the columns, and then parses them. The columns are allocated before that for an estimated number of rows, so nothing is
  read twice. If the estimate was too low, the work is done again with the exact number.
- Two numbers of a column are converted at a time. While the decimal point stays at the same place, looking for it is skipped.
- Threads are started once and used for data, layout and drawing. Starting one costs 30 to 80 us, waking one 2 us. Layout uses them only if they exist.
- Memory that several threads fill for the first time has pages of 4 KB (`crew.useSmallPages`), since each of them would clear all 2 MB of a
  huge page. Unmapping while threads run is slow, so sources stay mapped until the next plot, and threads keep their memory.
- Time has to grow in proportion to rows, columns, series, labels, tics and plots. Look up names and sources in hash maps.
- Lines with many points per pixel column are reduced to first, lowest, highest and last per column before stroking.
- The raster keeps the touched span of every row. Untouched rows cost nothing to fill or to encode.
- The PNG encoder uses a palette or grayscale when the image allows it, row filters that suit plots, and a run-oriented deflate.
- Deflate looks for runs of equal pixels first. An earlier occurrence is used only if it saves bits compared to the runs and literals
  it replaces, and the search gets sparser where that is rare, as in dense scatter plots.
- Markers are grouped into tiles one band high, long series in parts on any thread, and drawn from top to bottom of a tile.
- Small scenes, up to a short line or a few markers, are drawn and compressed by one thread. In large ones every band of rows is drawn and compressed on its own, on any
  thread, with a list of its own colors. Merging the lists in a fixed order gives the palette, or shows that the image needs RGB.
- Memory that is touched for the first time costs about 2 us per 4 KB, or 200 us for a huge page of 2 MB. Drawing a png starts
  with 2 MB that are aligned, so that Linux can use one huge page. Threads have no alternative signal stack.
- Markers need a bitmap for each of 16 positions within a pixel. Short series get only those that they use. Markers over
  512 pixels are filled as outlines on any thread, once per place. Inside a large shape the coverage is the same for many pixels, which are
  set 16 at a time.
- Looking up a font must not open every font on the system on every run.
- Claims about speed need a measurement.
- Use the newest CPU features the machine has. Hot loops live in `src/kernels/`, written with `@Vector` at the width of the
  target they are compiled for, and are called through the table in `kernels.zig`. Each one is a loop over a whole buffer.
  - A build for a known CPU, such as the default build for this machine, calls them directly.
  - A build for the baseline x86-64 CPU (`-Dtarget=x86_64-linux`, `-windows`, `-macos`) has to run anywhere. `build.zig` adds the
    kernels once more for x86-64 v2, v3 (AVX2) and v4 (AVX-512), and `kernels.select` picks the best level at startup from CPUID
    and the registers that the system saves. `MPLOT_CPU=v1|v2|v3|v4` picks a lower level for tests and benchmarks.
  - arm64 uses NEON, which is always there.
  - Every level must give identical output. A unit test compares kernels, and `tests/levels.sh` compares whole files.

## Working on it

`zig build` compiles Zig's own build runner once per Zig install, which takes minutes. Afterwards it is fast.
For a single module use `zig test src/<module>.zig`, which takes about a second.

Tests are in the modules' own files, in `*_test.zig`, and in `tests/`:

- `tests/cases`: scripts with the settings and series they stand for, checked by `zig build test`. `tests/run.sh --update tests/cases`
  rewrites the expected dumps. Look at the difference before keeping it.
- `tests/render`: a script for every part of the language. `render.sh` draws them all in every format. Look at the images after a
  change to the layout or a backend.
- `tests/levels.sh`: compares CPU levels.
