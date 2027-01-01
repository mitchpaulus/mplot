//! Loads the data of every series.
//!
//! Each source is read once. Series that read the same source with the same separator and skip share one table, which
//! parses only the columns that are used, each once. Text is handled in chunks that fit in the L2 cache: a kernel
//! finds the fields and rows of a chunk, then each column is converted in its own loop. Large tables are split at
//! line boundaries and parsed by several threads straight into their final place.
const std = @import("std");
const builtin = @import("builtin");
const spec = @import("spec.zig");
const diag = @import("diag.zig");
const expr = @import("expr.zig");
const time_format = @import("time_format.zig");
const kernel = @import("kernels/data.zig");
const hot = @import("kernels.zig");
const crew = @import("crew.zig");
const Allocator = std.mem.Allocator;

/// Plot coordinates of one series. Time axes are in seconds since 1970. A NaN in `ys` is a gap, where the value in
/// `xs` means nothing. The first and last points are not gaps.
///
/// Series may share memory with each other.
pub const SeriesData = struct { xs: []const f64, ys: []const f64 };

/// A series without points is not an error, but gives a warning in `diag`.
pub fn load(gpa: Allocator, io: std.Io, plot: *const spec.Plot, series: []const spec.Series) diag.Error![]SeriesData {
    return loadWithThreads(gpa, io, plot, series, null);
}

/// `max_threads` is for tests and benchmarks. Null uses what suits the amount of data.
pub fn loadWithThreads(
    gpa: Allocator,
    io: std.Io,
    plot: *const spec.Plot,
    series: []const spec.Series,
    max_threads: ?usize,
) diag.Error![]SeriesData {
    unmapSources(io);
    var loader: Loader = .{ .gpa = gpa, .io = io, .base_dir = plot.base_dir };
    if (plot.time_axis) {
        const text = plot.time_format orelse time_format.default_data_format;
        // The parser has already shown warnings about the format.
        var known_warnings: std.ArrayList([]const u8) = .empty;
        loader.time = try time_format.compile(gpa, text, &known_warnings);
    }

    const plans = try gpa.alloc(Plan, series.len);
    for (series, plans) |*s, *plan| plan.* = try loader.makePlan(s);
    try loader.parseTables(max_threads);

    const out = try gpa.alloc(SeriesData, series.len);
    for (series, plans, out, 1..) |*s, *plan, *data, number| {
        data.* = try loader.evaluate(plan);
        if (data.xs.len == 0) try loader.warnEmpty(s, plan, number);
    }
    return out;
}

/// Names in the header line of a source, for `--headers` and the language server. Commands are not run and have none.
/// Only the start of a file is read.
pub fn headerNames(
    gpa: Allocator,
    io: std.Io,
    source: spec.DataSource,
    base_dir: ?[]const u8,
    separator: spec.Separator,
    skip: u32,
) diag.Error![]const []const u8 {
    const max_header = 64 * 1024;
    const text = switch (source) {
        .command => return &.{},
        .inline_data => |d| d.text,
        .file => |path| text: {
            const buffer = try gpa.alloc(u8, max_header);
            const full_path = try resolvePath(gpa, base_dir, path);
            const file = std.Io.Dir.cwd().openFile(io, full_path, .{}) catch |err| return failRead(gpa, path, err);
            defer file.close(io);
            var reader = file.readerStreaming(io, &.{});
            const len = reader.interface.readSliceShort(buffer) catch return failRead(gpa, path, reader.err.?);
            break :text buffer[0..len];
        },
    };
    const line = firstLine(skipLines(withoutBom(text), skip)).text;
    if (std.mem.indexOfScalar(u8, line, 0) != null) return &.{};
    var names: std.ArrayList([]const u8) = .empty;
    for (try splitLine(gpa, line, try resolveSeparator(gpa, separator, source, withoutBom(text)))) |name| {
        if (name.len > 0) try names.append(gpa, name);
    }
    return names.items;
}

// Sources

const Source = struct {
    from: spec.DataSource,
    /// Everything in the source, without a byte order mark.
    text: []const u8,
    /// The last table made from it. `Table.sibling` leads to the others.
    table: ?usize = null,
};

/// Files mapped for the last call of `load`, and no longer used. Unmapping them while other threads run takes about
/// 0.1 ms, which the end of the process does for less.
var maps: std.ArrayList(std.Io.File.MemoryMap) = .empty;

fn unmapSources(io: std.Io) void {
    for (maps.items) |*map| map.destroy(io);
    maps.clearRetainingCapacity();
}

/// Smaller files are read, which costs less than a mapping.
const min_mapped_size = 64 * 1024;

fn resolvePath(gpa: Allocator, base_dir: ?[]const u8, path: []const u8) Allocator.Error![]const u8 {
    const base = base_dir orelse return path;
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(gpa, &.{ base, path });
}

fn failRead(gpa: Allocator, path: []const u8, err: anyerror) diag.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return diag.fail(gpa, "Cannot read data file \"{s}\": {s}.", .{ path, diag.reason(err) });
}

fn withoutBom(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
}

/// What to call a source in messages.
fn describe(gpa: Allocator, source: spec.DataSource) Allocator.Error![]const u8 {
    return switch (source) {
        .file => |path| std.fmt.allocPrint(gpa, "\"{s}\"", .{path}),
        .inline_data => "the inline data",
        .command => |c| std.fmt.allocPrint(gpa, "the output of command \"{s}\"", .{if (c.argv.len > 0) c.argv[0] else ""}),
    };
}

/// Tells whether sources are the same, for a hash map.
const SourceContext = struct {
    pub fn hash(_: SourceContext, source: spec.DataSource) u32 {
        return @truncate(switch (source) {
            .file => |path| std.hash.Wyhash.hash(0, path),
            .inline_data => |d| std.hash.int(@intFromPtr(d.text.ptr)),
            .command => |c| std.hash.int(c.id),
        });
    }
    pub fn eql(_: SourceContext, a: spec.DataSource, b: spec.DataSource, _: usize) bool {
        return switch (a) {
            .file => |path| b == .file and std.mem.eql(u8, path, b.file),
            .inline_data => |d| b == .inline_data and d.text.ptr == b.inline_data.text.ptr and d.text.len == b.inline_data.text.len,
            .command => |c| b == .command and c.id == b.command.id and sameArguments(c.argv, b.command.argv),
        };
    }
};

fn sameArguments(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn openSource(gpa: Allocator, io: std.Io, base_dir: ?[]const u8, from: spec.DataSource) diag.Error!Source {
    var source: Source = .{ .from = from, .text = "" };
    switch (from) {
        .inline_data => |d| source.text = d.text,
        .command => |c| source.text = try runCommand(gpa, io, c.argv),
        .file => |path| openFile(gpa, io, try resolvePath(gpa, base_dir, path), &source) catch |err|
            return failRead(gpa, path, err),
    }
    const head = source.text[0..@min(source.text.len, 1024)];
    const utf16 = std.mem.startsWith(u8, head, "\xFF\xFE") or std.mem.startsWith(u8, head, "\xFE\xFF");
    if (utf16 or std.mem.indexOfScalar(u8, head, 0) != null) {
        const what = if (utf16) "UTF-16 text. Save it as UTF-8" else "not text";
        return diag.fail(gpa, "Cannot read {s}: it is {s}.", .{ try describe(gpa, from), what });
    }
    source.text = withoutBom(source.text);
    return source;
}

fn openFile(gpa: Allocator, io: std.Io, path: []const u8, source: *Source) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind == .directory) return error.IsDir;
    if (stat.kind == .file and stat.size >= min_mapped_size) map: {
        const size = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
        try maps.ensureUnusedCapacity(std.heap.page_allocator, 1);
        explainBusErrors();
        // Not populated, because the threads that parse the text map its pages at the same time.
        const map = file.createMemoryMap(io, .{ .len = size, .protection = .{ .read = true }, .populate = false }) catch break :map;
        maps.appendAssumeCapacity(map);
        source.text = map.memory[0..size];
        return;
    }
    // Pipes and files in /proc do not know their size.
    var reader = file.readerStreaming(io, &.{});
    source.text = reader.interface.allocRemaining(gpa, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
}

/// Reading a mapped file that another program has cut short raises a signal, which would end this one without a word.
fn explainBusErrors() void {
    if (builtin.os.tag == .windows) return;
    const handler = struct {
        var busy: std.atomic.Value(bool) = .init(false);

        fn stop(_: std.posix.SIG) callconv(.c) noreturn {
            // Several threads can get here. The first one ends them all.
            while (busy.swap(true, .monotonic)) std.atomic.spinLoopHint();
            const text = "Another program cut a file short while it was being read.\n";
            _ = std.posix.system.write(2, text, text.len);
            if (builtin.link_libc) std.c._exit(1) else std.process.exit(1);
        }
    };
    std.posix.sigaction(.BUS, &.{
        .handler = .{ .handler = &handler.stop },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null);
}

/// Standard input and standard error of the command are those of this process.
fn runCommand(gpa: Allocator, io: std.Io, argv: []const []const u8) diag.Error![]const u8 {
    if (argv.len == 0 or argv[0].len == 0) return diag.fail(gpa, "A data command has no program to run.", .{});
    const program = argv[0];
    var child = std.process.spawn(io, .{ .argv = argv, .stdout = .pipe, .create_no_window = true }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return diag.fail(gpa, "Cannot run command \"{s}\": {s}.", .{ program, diag.reason(err) });
    };
    defer child.kill(io);
    var reader = child.stdout.?.readerStreaming(io, &.{});
    const output = reader.interface.allocRemaining(gpa, .unlimited) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return diag.fail(gpa, "Cannot read the output of command \"{s}\": {s}.", .{ program, diag.reason(err) });
    };
    const term = child.wait(io) catch |err|
        return diag.fail(gpa, "Cannot wait for command \"{s}\": {s}.", .{ program, diag.reason(err) });
    if (!term.success()) return diag.fail(gpa, "Command \"{s}\" {f}.", .{ program, term });
    return output;
}

// Lines and fields

const Separator = union(enum) {
    /// Commas, with quotes.
    csv,
    byte: u8,
    /// Runs of spaces and tabs.
    words,
    /// Any one of several bytes.
    set: []const u8,

    fn eql(a: Separator, b: Separator) bool {
        return switch (a) {
            .csv, .words => std.meta.activeTag(a) == std.meta.activeTag(b),
            .byte => |c| b == .byte and c == b.byte,
            .set => |s| b == .set and std.mem.eql(u8, s, b.set),
        };
    }
};

fn resolveSeparator(gpa: Allocator, separator: spec.Separator, source: spec.DataSource, text: []const u8) diag.Error!Separator {
    return switch (separator) {
        .comma => .csv,
        .tab => .{ .byte = '\t' },
        .whitespace => .words,
        .characters => |c| switch (c.len) {
            0 => diag.fail(gpa, "The separator is empty.", .{}),
            1 => if (c[0] == ',') .csv else .{ .byte = c[0] },
            else => .{ .set = c },
        },
        .auto => detectSeparator(source, text),
    };
}

/// By extension, then tabs in the first line, then as many commas in the second line as in the first.
fn detectSeparator(source: spec.DataSource, text: []const u8) Separator {
    if (source == .file) {
        if (std.ascii.endsWithIgnoreCase(source.file, ".csv")) return .csv;
        if (std.ascii.endsWithIgnoreCase(source.file, ".tsv")) return .{ .byte = '\t' };
    }
    if (text.len == 0) return .{ .byte = '\t' };
    const first_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const first = text[0..first_end];
    if (std.mem.indexOfScalar(u8, first, '\t') != null) return .{ .byte = '\t' };
    if (first_end + 1 >= text.len) return .words;
    const rest = text[first_end + 1 ..];
    const second = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
    const commas = std.mem.countScalar(u8, first, ',');
    return if (commas > 0 and commas == std.mem.countScalar(u8, second, ',')) .csv else .words;
}

fn skipLines(text: []const u8, count: u32) []const u8 {
    var rest = text;
    for (0..count) |_| {
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return "";
        rest = rest[end + 1 ..];
    }
    return rest;
}

const Line = struct {
    /// Without the line ending.
    text: []const u8,
    start: usize,
    /// Start of the next line.
    next: usize,
};

/// The first line that is neither blank nor a comment. Empty and at the end of the text if there is none.
fn firstLine(text: []const u8) Line {
    var start: usize = 0;
    while (start < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const line = text[start..end];
        const next = @min(end + 1, text.len);
        if (line.len > 0 and line[0] != '#' and trim(line).len > 0) {
            return .{ .text = std.mem.trimEnd(u8, line, "\r"), .start = start, .next = next };
        }
        start = next;
    }
    return .{ .text = "", .start = text.len, .next = text.len };
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r");
}

/// Trimmed and unquoted fields of one line.
fn splitLine(gpa: Allocator, line: []const u8, separator: Separator) Allocator.Error![]const []const u8 {
    var fields: std.ArrayList([]const u8) = .empty;
    if (line.len == 0) return fields.items;
    if (separator == .words) {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        while (words.next()) |word| try fields.append(gpa, word);
        return fields.items;
    }
    var start: usize = 0;
    while (true) {
        const end = switch (separator) {
            .csv => csvFieldEnd(line, start),
            .byte => |c| std.mem.indexOfScalarPos(u8, line, start, c) orelse line.len,
            .set => |s| std.mem.indexOfAnyPos(u8, line, start, s) orelse line.len,
            .words => unreachable,
        };
        const field = cleanField(line[start..end], separator);
        const escaped = separator == .csv and std.mem.indexOf(u8, field, "\"\"") != null;
        try fields.append(gpa, if (escaped) try std.mem.replaceOwned(u8, gpa, field, "\"\"", "\"") else field);
        if (end == line.len) return fields.items;
        start = end + 1;
    }
}

/// Where the field at `start` of a line of comma separated text ends. A quote that is never closed is just a quote.
fn csvFieldEnd(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i < line.len and line[i] == '"') {
        i += 1;
        while (std.mem.indexOfScalarPos(u8, line, i, '"')) |quote| {
            i = quote + 1;
            if (i >= line.len or line[i] != '"') return std.mem.indexOfScalarPos(u8, line, i, ',') orelse line.len;
            i += 1;
        }
    }
    return std.mem.indexOfScalarPos(u8, line, start, ',') orelse line.len;
}

fn cleanField(field: []const u8, separator: Separator) []const u8 {
    const text = trim(field);
    if (separator != .csv or text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return text;
    return trim(text[1 .. text.len - 1]);
}

/// Reads a decimal number. Names of special values, hexadecimal numbers and numbers too large for a float are not
/// numbers here.
fn parseNumber(text: []const u8) ?f64 {
    if (text.len == 0) return null;
    if (text.len <= 17) {
        var padded: [33]u8 = @splat(0);
        @memcpy(padded[16..][0..text.len], text);
        if (kernel.parseShort(padded[16..].ptr + text.len, text.len)) |q| return q.dividend / q.divisor;
    }
    for (text) |c| switch (c) {
        '0'...'9', '.', '-', '+', 'e', 'E' => {},
        else => return null,
    };
    const value = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(value)) value else null;
}

// Tables

const Kind = enum { number, time };

const ColumnKey = struct { index: u32, kind: Kind };

const Column = struct {
    /// 0 based.
    index: u32,
    kind: Kind,
    /// One per row. NaN where there is no value.
    values: []f64 = &.{},
    gaps: std.atomic.Value(usize) = .init(0),

    /// Whether every row has a value, apart from a header in the first row.
    fn isComplete(c: *const Column) bool {
        const gaps = c.gaps.raw;
        return gaps == 0 or (gaps == 1 and std.math.isNan(c.values[0]));
    }
};

const Table = struct {
    source: usize,
    /// Another table of the same source.
    sibling: ?usize = null,
    separator: Separator,
    skip: u32,
    /// From the first line that is neither blank nor a comment.
    text: []const u8,
    /// Length of that line with its ending.
    first_len: usize,
    /// Fields of the first line, once a series uses a name.
    names: ?[]const []const u8 = null,
    /// Where each name is for the first time.
    name_positions: std.StringHashMapUnmanaged(u32) = .empty,
    /// A series uses only column numbers, so the first line may be data.
    needs_first: bool = false,
    columns: std.ArrayList(Column) = .empty,
    column_positions: std.AutoHashMapUnmanaged(ColumnKey, usize) = .empty,
    /// Rows found so far, and the chunks they are from.
    rows: usize = 0,
    chunks_counted: std.atomic.Value(usize) = .init(0),
    /// Rows that the columns have room for.
    capacity: usize = 0,
    /// Chunks in the tables before this one.
    first_chunk: usize = 0,

    /// Lines to parse.
    fn body(t: *const Table) []const u8 {
        return if (t.needs_first) t.text else t.text[t.first_len..];
    }

    fn chunks(t: *const Table) usize {
        return std.math.divCeil(usize, t.body().len, chunk_len) catch unreachable;
    }

    /// `shared` if several threads will write to the columns.
    fn allocate(t: *Table, gpa: Allocator, rows: usize, shared: bool) Allocator.Error!void {
        t.capacity = rows;
        for (t.columns.items) |*c| {
            c.values = try gpa.alloc(f64, rows);
            if (shared) crew.useSmallPages(std.mem.sliceAsBytes(c.values));
        }
    }

    fn restart(t: *Table) void {
        t.rows = 0;
        t.chunks_counted.raw = 0;
        for (t.columns.items) |*c| c.gaps.raw = 0;
    }
};

/// A value of a series before it is computed.
const Operand = union(enum) { column: usize, expression: Expression };

const Input = union(enum) { column: usize, x, y };

const Expression = struct { steps: []const expr.Step, inputs: []const Input };

const Plan = struct {
    table: usize,
    x: Operand,
    y: Operand,
    ignore: ?Expression,
    uses_names: bool,
};

const Loader = struct {
    gpa: Allocator,
    io: std.Io,
    base_dir: ?[]const u8,
    /// Set when the x axis is a time axis.
    time: ?time_format.Format = null,
    sources: std.ArrayHashMapUnmanaged(spec.DataSource, Source, SourceContext, true) = .empty,
    tables: std.ArrayList(Table) = .empty,

    fn findSource(l: *Loader, from: spec.DataSource) diag.Error!usize {
        const entry = try l.sources.getOrPut(l.gpa, from);
        if (!entry.found_existing) entry.value_ptr.* = try openSource(l.gpa, l.io, l.base_dir, from);
        return entry.index;
    }

    fn findTable(l: *Loader, s: *const spec.Series) diag.Error!usize {
        const source_index = try l.findSource(s.source);
        const source = &l.sources.values()[source_index];
        const separator = try resolveSeparator(l.gpa, s.separator, s.source, source.text);
        var next = source.table;
        while (next) |i| : (next = l.tables.items[i].sibling) {
            const t = &l.tables.items[i];
            if (t.skip == s.skip and t.separator.eql(separator)) return i;
        }
        const text = skipLines(source.text, s.skip);
        const line = firstLine(text);
        try l.tables.append(l.gpa, .{
            .source = source_index,
            .separator = separator,
            .skip = s.skip,
            .text = text[line.start..],
            .first_len = line.next - line.start,
            .sibling = source.table,
        });
        source.table = l.tables.items.len - 1;
        return l.tables.items.len - 1;
    }

    fn makePlan(l: *Loader, s: *const spec.Series) diag.Error!Plan {
        var b: PlanBuilder = .{ .loader = l, .table = try l.findTable(s) };
        const x_kind: Kind = if (l.time != null) .time else .number;
        switch (s.x) {
            .index => |i| b.x_index = try b.indexOf(i),
            .name => |name| b.x_index = try b.indexOfName(name),
            .expr => {},
        }
        const x_refers_to_y = s.x == .expr and refersTo(s.x.expr, .y);
        if (x_refers_to_y and s.y == .expr and refersTo(s.y.expr, .x)) {
            return diag.fail(l.gpa, "xexp uses $y and yexp uses $x, so neither can be computed.", .{});
        }
        const plan: Plan = .{
            .table = b.table,
            .x = switch (s.x) {
                .index, .name => .{ .column = try b.column(b.x_index.?, x_kind) },
                .expr => |tokens| .{ .expression = try b.expression("xexp", tokens) },
            },
            .y = switch (s.y) {
                .index => |i| .{ .column = try b.column(try b.indexOf(i), .number) },
                .name => |name| .{ .column = try b.column(try b.indexOfName(name), .number) },
                .expr => |tokens| .{ .expression = try b.expression("yexp", tokens) },
            },
            .ignore = if (s.ignore) |tokens| try b.expression("ignore", tokens) else null,
            .uses_names = b.uses_names,
        };
        if (!plan.uses_names) l.tables.items[plan.table].needs_first = true;
        return plan;
    }

    /// Computes the points of a series from the parsed columns.
    fn evaluate(l: *Loader, plan: *const Plan) diag.Error!SeriesData {
        const table = &l.tables.items[plan.table];
        // The header takes up a row if another series reads it as data.
        const first: usize = @intFromBool(plan.uses_names and table.needs_first and table.rows > 0);
        const rows = table.rows - first;
        if (rows == 0) return .{ .xs = &.{}, .ys = &.{} };

        var xs: []const f64 = &.{};
        var ys: []const f64 = &.{};
        const x_needs_y = plan.x == .expression and usesInput(plan.x.expression, .y);
        if (x_needs_y) ys = try l.operand(table, plan.y, first, xs, ys);
        xs = try l.operand(table, plan.x, first, xs, ys);
        if (!x_needs_y) ys = try l.operand(table, plan.y, first, xs, ys);

        const as_is = plan.ignore == null and plan.y == .column and plan.x == .column and
            table.columns.items[plan.x.column].isComplete();
        if (!as_is) {
            const ignore = if (plan.ignore) |e| try l.compute(table, e, first, xs, ys) else null;
            const masked = try l.gpa.alloc(f64, rows);
            hot.get().maskGaps(xs.ptr, ys.ptr, if (ignore) |g| g.ptr else null, masked.ptr, rows);
            ys = masked;
        }

        var start: usize = 0;
        var end = rows;
        while (start < end and (std.math.isNan(ys[start]) or std.math.isNan(xs[start]))) start += 1;
        while (end > start and std.math.isNan(ys[end - 1])) end -= 1;
        return .{ .xs = xs[start..end], .ys = ys[start..end] };
    }

    fn operand(l: *Loader, table: *Table, o: Operand, first: usize, xs: []const f64, ys: []const f64) diag.Error![]const f64 {
        return switch (o) {
            .column => |c| table.columns.items[c].values[first..],
            .expression => |e| l.compute(table, e, first, xs, ys),
        };
    }

    fn compute(l: *Loader, table: *Table, e: Expression, first: usize, xs: []const f64, ys: []const f64) diag.Error![]const f64 {
        const inputs = try l.gpa.alloc([]const f64, e.inputs.len);
        for (e.inputs, inputs) |input, *values| values.* = switch (input) {
            .column => |c| table.columns.items[c].values[first..],
            .x => xs,
            .y => ys,
        };
        const out = try l.gpa.alloc(f64, table.rows - first);
        try expr.evaluate(l.gpa, e.steps, inputs, out);
        return out;
    }

    fn parseTables(l: *Loader, max_threads: ?usize) diag.Error!void {
        const time = if (l.time) |*t| t else null;
        try parseAll(l.gpa, l.io, l.tables.items, l.sources.values(), time, max_threads);
    }

    fn warnEmpty(l: *Loader, s: *const spec.Series, plan: *const Plan, number: usize) diag.Error!void {
        const gpa = l.gpa;
        const table = &l.tables.items[plan.table];
        const from = try describe(gpa, s.source);
        const why = why: {
            if (table.rows <= @intFromBool(plan.uses_names and table.needs_first)) {
                break :why try std.fmt.allocPrint(gpa, "{s} has no rows of data", .{from});
            }
            // The first row may be a header.
            const text = table.body();
            const second = firstLine(text[firstLine(text).next..]).text;
            const fields = try splitLine(gpa, if (second.len > 0) second else firstLine(text).text, table.separator);
            for ([_]Operand{ plan.x, plan.y }) |o| {
                if (o != .column) continue;
                const index = table.columns.items[o.column].index;
                if (index >= fields.len) {
                    break :why try std.fmt.allocPrint(gpa, "{s} has no column {d}, only {d}", .{ from, index + 1, fields.len });
                }
            }
            if (l.time) |*t| if (plan.x == .column and table.separator != .words) {
                const field = fields[table.columns.items[plan.x.column].index];
                if (time_format.parseTime(t, field) == null) {
                    break :why try std.fmt.allocPrint(gpa, "\"{s}\" in {s} does not match the time format \"{s}\"", .{ field, from, t.text });
                }
            };
            const kinds = if (l.time != null) "a time for x and a number for y" else "numbers for both x and y";
            const unless = if (plan.ignore != null) " that is not ignored" else "";
            break :why try std.fmt.allocPrint(gpa, "no row of {s}{s} has {s}", .{ from, unless, kinds });
        };
        try diag.warn(gpa, "series {d} (\"{s}\") has no points: {s}.", .{ number, s.name, why });
    }
};

fn refersTo(tokens: []const spec.ExprToken, what: std.meta.Tag(spec.ExprToken)) bool {
    for (tokens) |token| if (token == what) return true;
    return false;
}

fn usesInput(e: Expression, what: std.meta.Tag(Input)) bool {
    for (e.inputs) |input| if (input == what) return true;
    return false;
}

const PlanBuilder = struct {
    loader: *Loader,
    table: usize,
    uses_names: bool = false,
    /// Column of x, if x is a column.
    x_index: ?u32 = null,

    fn indexOf(b: *PlanBuilder, one_based: u32) diag.Error!u32 {
        if (one_based == 0) return diag.fail(b.loader.gpa, "There is no column 0. The first column is 1.", .{});
        return one_based - 1;
    }

    fn indexOfName(b: *PlanBuilder, name: []const u8) diag.Error!u32 {
        const gpa = b.loader.gpa;
        const table = &b.loader.tables.items[b.table];
        b.uses_names = true;
        if (table.names == null) {
            const line = std.mem.trimEnd(u8, table.text[0..table.first_len], "\r\n");
            table.names = try splitLine(gpa, line, table.separator);
            for (table.names.?, 0..) |n, i| {
                const entry = try table.name_positions.getOrPut(gpa, n);
                if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
            }
        }
        const names = table.names.?;
        const wanted = trim(name);
        if (table.name_positions.get(wanted)) |i| return i;
        for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, wanted)) return @intCast(i);

        const from = try describe(gpa, b.loader.sources.values()[table.source].from);
        if (names.len == 0) return diag.fail(gpa, "There is no column \"{s}\", because {s} is empty.", .{ name, from });
        const shown = names[0..@min(names.len, 50)];
        return diag.fail(gpa, "There is no column \"{s}\" in {s}. The columns are: \"{s}\"{s}", .{
            name,
            from,
            try std.mem.join(gpa, "\", \"", shown),
            if (shown.len < names.len) ", and more." else ".",
        });
    }

    fn column(b: *PlanBuilder, index: u32, kind: Kind) Allocator.Error!usize {
        const table = &b.loader.tables.items[b.table];
        const entry = try table.column_positions.getOrPut(b.loader.gpa, .{ .index = index, .kind = kind });
        if (!entry.found_existing) {
            entry.value_ptr.* = table.columns.items.len;
            try table.columns.append(b.loader.gpa, .{ .index = index, .kind = kind });
        }
        return entry.value_ptr.*;
    }

    fn expression(b: *PlanBuilder, comptime name: []const u8, tokens: []const spec.ExprToken) diag.Error!Expression {
        const gpa = b.loader.gpa;
        const own = if (std.mem.eql(u8, name, "xexp")) "$x" else if (std.mem.eql(u8, name, "yexp")) "$y" else "";
        const steps = try gpa.alloc(expr.Step, tokens.len);
        var inputs: std.ArrayList(Input) = .empty;
        for (tokens, steps) |token, *step| {
            const input: Input = switch (token) {
                .number => |value| {
                    step.* = .{ .constant = value };
                    continue;
                },
                .op => |op| {
                    step.* = .{ .op = op };
                    continue;
                },
                .x, .y => blk: {
                    const text = if (token == .x) "$x" else "$y";
                    if (std.mem.eql(u8, text, own)) {
                        return diag.fail(gpa, name ++ " cannot use {s}, because that is what it computes.", .{text});
                    }
                    break :blk if (token == .x) .x else .y;
                },
                .column => |i| .{ .column = try b.inputColumn(try b.indexOf(i), own) },
                .named_column => |n| .{ .column = try b.inputColumn(try b.indexOfName(n), own) },
            };
            step.* = .{ .input = @intCast(inputs.items.len) };
            try inputs.append(gpa, input);
        }
        try expr.check(gpa, name, steps);
        return .{ .steps = steps, .inputs = inputs.items };
    }

    /// On a time axis, the x column is a time in any expression, and xexp can compute with other times.
    fn inputColumn(b: *PlanBuilder, index: u32, own: []const u8) Allocator.Error!usize {
        if (b.loader.time == null) return b.column(index, .number);
        const is_time = b.x_index == index or (std.mem.eql(u8, own, "$x") and try b.holdsTimes(index));
        return b.column(index, if (is_time) .time else .number);
    }

    /// Whether a column has a time in one of the first lines.
    fn holdsTimes(b: *PlanBuilder, index: u32) Allocator.Error!bool {
        const table = &b.loader.tables.items[b.table];
        var rest = table.text;
        for (0..20) |_| {
            const line = firstLine(rest);
            const fields = try splitLine(b.loader.gpa, line.text, table.separator);
            if (index < fields.len) {
                const field = fields[index];
                // Between words, a time can go on to the end of the line.
                const offset = @intFromPtr(field.ptr) -% @intFromPtr(line.text.ptr);
                const text = if (table.separator == .words) line.text[offset..] else field;
                if (time_format.parseTime(&b.loader.time.?, text) != null) return true;
            }
            rest = rest[line.next..];
        }
        return false;
    }
};

// Parsing

/// Bytes of text handled at a time. The text and its index stay in the L2 cache.
const chunk_len = 64 * 1024;
/// Less text than this per thread is not worth starting one.
const min_thread_len = 64 * 1024;

const Shared = struct {
    tables: []Table,
    /// First byte of each source, for reads just before a field.
    sources: []const Source,
    time: ?*const time_format.Format,
    /// Number of the next chunk, counted through all tables.
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    out_of_memory: std.atomic.Value(bool) = .init(false),

    fn help(s: *Shared, _: usize) void {
        s.work();
    }

    fn work(s: *Shared) void {
        var scratch: Scratch = .{};
        defer scratch.deinit();
        var table: usize = 0;
        while (!s.failed.load(.monotonic)) {
            const chunk = s.next.fetchAdd(1, .monotonic);
            while (table < s.tables.len and chunk >= s.tables[table].first_chunk + s.tables[table].chunks()) table += 1;
            if (table == s.tables.len) return;
            const t = &s.tables[table];
            s.parseChunk(t, chunk - t.first_chunk, &scratch) catch |err| {
                if (err == error.OutOfMemory) s.out_of_memory.store(true, .monotonic);
                s.failed.store(true, .release);
            };
        }
    }

    /// Parses the lines that start in a chunk. The rows of earlier chunks come first in the columns, so this waits until
    /// they are known, which takes a small part of the time of a chunk.
    fn parseChunk(s: *Shared, table: *Table, chunk: usize, scratch: *Scratch) error{ OutOfMemory, LineTooLong }!void {
        const text = chunkText(table.body(), chunk);
        if (text.len > 1 << 31) return error.LineTooLong;
        try scratch.ensure(@max(text.len, chunk_len + chunk_len / 8));
        var fields = findRows(s, table, text, scratch);
        var pause: crew.Pause = .{};
        while (table.chunks_counted.load(.acquire) != chunk) {
            if (s.failed.load(.acquire)) return;
            pause.wait();
        }
        const first = table.rows;
        table.rows += fields.rows;
        table.chunks_counted.store(chunk + 1, .release);

        if (first >= table.capacity) return;
        fields.rows = @min(fields.rows, table.capacity - first);
        for (table.columns.items) |*column| {
            parseColumn(s, table, column, &fields, column.values[first..].ptr, scratch.buffer(5));
        }
    }
};

fn chunkText(text: []const u8, chunk: usize) []const u8 {
    const from = chunk * chunk_len;
    const start = if (chunk == 0) 0 else 1 + (std.mem.indexOfScalarPos(u8, text, from - 1, '\n') orelse return "");
    if (start >= from + chunk_len or start >= text.len) return "";
    const end = if (text.len - from <= chunk_len) text.len else std.mem.indexOfScalarPos(u8, text, from + chunk_len - 1, '\n') orelse text.len;
    return text[start..@min(end + 1, text.len)];
}

fn parseAll(
    gpa: Allocator,
    io: std.Io,
    tables: []Table,
    sources: []const Source,
    time: ?*const time_format.Format,
    max_threads: ?usize,
) diag.Error!void {
    var total: usize = 0;
    var chunks: usize = 0;
    for (tables) |*t| {
        t.first_chunk = chunks;
        chunks += t.chunks();
        total += t.body().len;
    }
    const limit = max_threads orelse if (total < 2 * min_thread_len) 1 else std.Thread.getCpuCount() catch 1;
    const threads = @max(1, @min(limit, if (max_threads == null) total / min_thread_len else limit));
    for (tables) |*t| try t.allocate(gpa, estimateRows(t.body()), threads > 1);
    while (true) {
        var shared: Shared = .{ .tables = tables, .sources = sources, .time = time };
        crew.start(io, threads - 1, &shared, Shared.help);
        shared.work();
        crew.finish();
        if (shared.out_of_memory.raw) return error.OutOfMemory;
        if (shared.failed.raw) return diag.fail(gpa, "The data has a line of more than 2 GB.", .{});

        // Lines in a part that the estimate did not look at can be much shorter than the others.
        var all_fit = true;
        for (tables) |*t| if (t.rows > t.capacity) {
            all_fit = false;
            try t.allocate(gpa, t.rows, threads > 1);
        };
        if (all_fit) break;
        for (tables) |*t| t.restart();
    }
    for (tables) |*t| for (t.columns.items) |*c| {
        c.values = c.values[0..t.rows];
    };
}

/// Exact for short text, and otherwise more than there are, unless lines are much shorter in some places.
/// Memory for rows that do not exist is never touched.
fn estimateRows(text: []const u8) usize {
    const sample = 4096;
    const samples = 4;
    if (text.len <= 2 * chunk_len) return hot.get().countLines(text.ptr, text.len).lines;
    var most: usize = 0;
    for (0..samples) |i| {
        const at = (text.len - sample) / (samples - 1) * i;
        most = @max(most, hot.get().countLines(text[at..].ptr, sample).lines);
    }
    return (most + most / 8 + 1) * (text.len / sample + 1);
}

const Scratch = struct {
    memory: []u32 = &.{},
    /// Entries of each buffer.
    size: usize = 0,

    const buffers = 6;

    fn ensure(s: *Scratch, text_len: usize) Allocator.Error!void {
        const size = text_len + 2 + kernel.index_slack;
        if (size <= s.size) return;
        s.deinit();
        s.* = .{};
        s.memory = try std.heap.page_allocator.alloc(u32, size * buffers);
        s.size = size;
    }
    fn deinit(s: *Scratch) void {
        if (s.size > 0) std.heap.page_allocator.free(s.memory);
    }
    fn buffer(s: *const Scratch, i: usize) [*]u32 {
        return s.memory.ptr + i * s.size;
    }
};

/// Finds the fields of whole lines, leaving out comments.
fn findRows(s: *const Shared, table: *const Table, text: []const u8, scratch: *const Scratch) kernel.Fields {
    const row_ends = scratch.buffer(0);
    row_ends[0] = 0;
    const ends = scratch.buffer(1) + 1;
    (ends - 1)[0] = std.math.maxInt(u32); // One before the start of the text.
    const starts = scratch.buffer(2);
    const index = findFields(table.separator, text, starts, ends, row_ends + 1);

    const before = s.sources[table.source].text.ptr;
    const words = table.separator == .words;
    var fields: kernel.Fields = .{
        .text = text.ptr,
        .lead = if (text.len > 0) @intFromPtr(text.ptr) - @intFromPtr(before) else 0,
        .starts = if (words) starts else ends - 1,
        .start_offset = if (words) 0 else 1,
        .ends = ends,
        .row_begins = row_ends,
        .row_ends = row_ends + 1,
        .rows = index.rows,
        .trim_cr = hasCarriageReturns(text),
    };
    if (index.has_hash) dropComments(&fields, scratch.buffer(3), scratch.buffer(4));
    return fields;
}

fn hasCarriageReturns(text: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return end > 0 and text[end - 1] == '\r';
}

fn findFields(separator: Separator, text: []const u8, starts: [*]u32, ends: [*]u32, row_ends: [*]u32) kernel.Index {
    switch (separator) {
        .byte => |c| return hot.get().indexBytes(text.ptr, text.len, c, ends, row_ends),
        .words => return hot.get().indexWords(text.ptr, text.len, starts, ends, row_ends),
        .csv => {
            const index = hot.get().indexCsv(text.ptr, text.len, ',', ends, row_ends);
            if (!index.unresolved) return index;
        },
        .set => {},
    }
    // One line at a time, for stray quotes and for sets of separators.
    var index: kernel.Index = .{ .has_hash = true };
    var line_start: usize = 0;
    while (line_start < text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
        const line = text[line_start..line_end];
        var at: usize = 0;
        while (true) {
            const end = if (separator == .csv)
                csvFieldEnd(line, at)
            else
                std.mem.indexOfAnyPos(u8, line, at, separator.set) orelse line.len;
            ends[index.fields] = @intCast(line_start + end);
            index.fields += 1;
            if (end == line.len) break;
            at = end + 1;
        }
        row_ends[index.rows] = @intCast(index.fields);
        index.rows += 1;
        line_start = line_end + 1;
    }
    return index;
}

/// Removes the rows of lines that start with '#'.
fn dropComments(fields: *kernel.Fields, begins: [*]u32, ends: [*]u32) void {
    var kept: usize = 0;
    for (0..fields.rows) |r| {
        const begin = fields.row_begins[r];
        const end = fields.row_ends[r];
        if (begin < end) {
            const start = fields.starts[begin] +% fields.start_offset;
            // An empty field at the end of the text has nothing at its start.
            const has_text = start < fields.ends[begin];
            if (has_text and fields.text[start] == '#' and (start == 0 or fields.text[start - 1] == '\n')) continue;
        }
        begins[kept] = begin;
        ends[kept] = end;
        kept += 1;
    }
    fields.row_begins = begins;
    fields.row_ends = ends;
    fields.rows = kept;
}

fn parseColumn(
    s: *const Shared,
    table: *const Table,
    column: *Column,
    fields: *const kernel.Fields,
    out: [*]f64,
    failed: [*]u32,
) void {
    const template = if (s.time) |t| if (t.template) |*template| template else null else null;
    var parsed: kernel.Parsed = .{};
    if (column.kind == .number) {
        parsed = hot.get().parseNumbers(fields, column.index, out, failed);
    } else if (template) |t| {
        parsed = hot.get().parseTimes(fields, column.index, t, out, failed);
    } else {
        for (0..fields.rows) |r| {
            if (fields.get(r, column.index) != null) {
                failed[parsed.failures] = @intCast(r);
                parsed.failures += 1;
            } else {
                out[r] = std.math.nan(f64);
                parsed.missing += 1;
            }
        }
    }

    // Everything unusual: quotes, spaces, exponents, many digits, other time formats, and text that is no value.
    var gaps = parsed.missing;
    for (failed[0..parsed.failures]) |r| {
        const field = fields.get(r, column.index).?;
        const value = parseField(s, table.separator, column.kind, fields, r, field) orelse std.math.nan(f64);
        out[r] = value;
        gaps += @intFromBool(std.math.isNan(value));
    }
    if (gaps > 0) _ = column.gaps.fetchAdd(gaps, .monotonic);
}

fn parseField(
    s: *const Shared,
    separator: Separator,
    kind: Kind,
    fields: *const kernel.Fields,
    row: u32,
    span: kernel.Fields.Span,
) ?f64 {
    const text = cleanField(fields.text[span.start..span.end], separator);
    if (kind == .time) {
        // A time may contain spaces, so between words it can go on to the end of the line.
        const last = fields.ends[fields.row_ends[row] - 1];
        const time_text = if (separator == .words) fields.text[span.start..last] else text;
        return time_format.parseTime(s.time.?, time_text);
    }
    return parseNumber(text);
}

const testing = std.testing;
const nan = std.math.nan(f64);

/// A series with the settings that matter here. Columns 1 and 2, separator found automatically.
fn testSeries(source: spec.DataSource) spec.Series {
    return .{
        .x = .{ .index = 1 },
        .y = .{ .index = 2 },
        .name = "s",
        .source = source,
        .marker = .none,
        .skip = 0,
        .color = .black,
        .line_width = 1,
        .style = .line,
        .separator = .auto,
        .ignore = null,
        .dash = .solid,
        .y_side = .left,
        .bin_size = null,
    };
}

fn inlineSeries(text: []const u8) spec.Series {
    return testSeries(.{ .inline_data = .{ .text = text, .id = 0 } });
}

const TestArena = struct {
    arena: std.heap.ArenaAllocator,

    fn init() TestArena {
        return .{ .arena = .init(testing.allocator) };
    }

    /// A NaN in `ys` is a gap, whose x is not compared.
    fn expectPoints(t: *TestArena, plot: *const spec.Plot, series: []const spec.Series, index: usize, xs: []const f64, ys: []const f64) !void {
        const data = load(t.arena.allocator(), testing.io, plot, series) catch |err| {
            std.debug.print("{s}\n", .{diag.message()});
            return err;
        };
        const got = data[index];
        errdefer std.debug.print("got x {any}\n    y {any}\n", .{ got.xs, got.ys });
        try testing.expectEqual(xs.len, got.xs.len);
        try testing.expectEqual(ys.len, got.ys.len);
        for (xs, ys, got.xs, got.ys) |x, y, got_x, got_y| {
            if (std.math.isNan(y)) {
                try testing.expect(std.math.isNan(got_y));
            } else {
                try testing.expectEqual(x, got_x);
                try testing.expectEqual(y, got_y);
            }
        }
    }

    fn expectText(t: *TestArena, text: []const u8, xs: []const f64, ys: []const f64) !void {
        errdefer std.debug.print("text: {s}\n", .{text});
        try t.expectPoints(&.{}, &.{inlineSeries(text)}, 0, xs, ys);
    }

    fn expectFailure(t: *TestArena, plot: *const spec.Plot, series: spec.Series, message: []const u8) !void {
        try testing.expectError(error.Reported, load(t.arena.allocator(), testing.io, plot, &.{series}));
        try testing.expectEqualStrings(message, diag.message());
    }
};

test "separators, line endings and headers" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    try t.expectText("1\t2\n3\t4\n", &.{ 1, 3 }, &.{ 2, 4 });
    try t.expectText("1\t2\n3\t4", &.{ 1, 3 }, &.{ 2, 4 });
    try t.expectText("1,2\r\n3,4\r\n", &.{ 1, 3 }, &.{ 2, 4 });
    try t.expectText("1,2\r\n3,4", &.{ 1, 3 }, &.{ 2, 4 });
    try t.expectText("a b\n 1   2 \n3\t 4\r\n", &.{ 1, 3 }, &.{ 2, 4 });
    try t.expectText("\xEF\xBB\xBF1,2\n3,4\n", &.{ 1, 3 }, &.{ 2, 4 });
    try t.expectText("x,y\n1,2\n", &.{1}, &.{2});
    try t.expectText("", &.{}, &.{});
    try t.expectText("\n", &.{}, &.{});
    try t.expectText("1 2", &.{1}, &.{2});
}

test "gaps" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    try t.expectText("1\t2\n\n3\t4\n", &.{ 1, 0, 3 }, &.{ 2, nan, 4 });
    try t.expectText("1 2\n  \n3 4\n5\n7 8\n", &.{ 1, 0, 3, 0, 7 }, &.{ 2, nan, 4, nan, 8 });
    try t.expectText("1,2,3\n,5,6\n7,,9\n10,x,1\n13,14,15\n", &.{ 1, 0, 0, 0, 13 }, &.{ 2, nan, nan, nan, 14 });
    try t.expectText("1\t2\n# note\n3\t4\n#\n5\t6\n", &.{ 1, 3, 5 }, &.{ 2, 4, 6 });
    try t.expectText("1,2\n3,inf\n4,nan\n5,1e999\n6,7\n", &.{ 1, 0, 0, 0, 6 }, &.{ 2, nan, nan, nan, 7 });
    try t.expectText("# a\n\n1 2\n3 4\n\n\n", &.{ 1, 3 }, &.{ 2, 4 });
}

test "quoted fields" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    try t.expectText("\"1\",\"2\"\n\"3\", \"4.5\"\r\n", &.{ 1, 3 }, &.{ 2, 4.5 });
    var s = inlineSeries("name,\"a, \"\"b\"\"\",c\n\"x, y\",1,2\n\"6\"\" pipe, old\",3,4\n3\" pipe,5,6\n");
    s.separator = .comma;
    s.x = .{ .name = "a, \"b\"" };
    s.y = .{ .name = "C" };
    try t.expectPoints(&.{}, &.{s}, 0, &.{ 1, 3, 5 }, &.{ 2, 4, 6 });
    // A quote that is not closed ends with its line.
    try t.expectText("1,2,\"a\n3,4,b\n5,6,7\n", &.{ 1, 3, 5 }, &.{ 2, 4, 6 });
}

test "characters as separators" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    var s = inlineSeries("1;2|9\n3|4;9\n");
    s.separator = .{ .characters = ";|" };
    try t.expectPoints(&.{}, &.{s}, 0, &.{ 1, 3 }, &.{ 2, 4 });
    s = inlineSeries("1 2\n3 4\n");
    s.separator = .{ .characters = " " };
    try t.expectPoints(&.{}, &.{s}, 0, &.{ 1, 3 }, &.{ 2, 4 });
    s.separator = .{ .characters = "" };
    try t.expectFailure(&.{}, s, "The separator is empty.");
}

test "names, skip and shared tables" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const text = "made by x\nt\ta\tb\n1\t10\t100\n2\t20\t200\n";
    var named = inlineSeries(text);
    named.separator = .tab;
    named.skip = 1;
    named.x = .{ .name = "t" };
    named.y = .{ .name = "b" };
    var numbered = named;
    numbered.x = .{ .index = 1 };
    numbered.y = .{ .index = 2 };
    try t.expectPoints(&.{}, &.{ named, numbered }, 0, &.{ 1, 2 }, &.{ 100, 200 });
    try t.expectPoints(&.{}, &.{ named, numbered }, 1, &.{ 1, 2 }, &.{ 10, 20 });
    // Without a header, the first row is data for the series that uses numbers.
    named.skip = 2;
    numbered.skip = 2;
    named.x = .{ .name = "1" };
    named.y = .{ .name = "100" };
    try t.expectPoints(&.{}, &.{ named, numbered }, 0, &.{2}, &.{200});
    try t.expectPoints(&.{}, &.{ named, numbered }, 1, &.{ 1, 2 }, &.{ 10, 20 });
    named.y = .{ .name = "c" };
    try t.expectFailure(&.{}, named, "There is no column \"c\" in the inline data. The columns are: \"1\", \"10\", \"100\".");
    named.skip = 9;
    try t.expectFailure(&.{}, named, "There is no column \"1\", because the inline data is empty.");
    named.y = .{ .index = 0 };
    named.x = .{ .index = 1 };
    try t.expectFailure(&.{}, named, "There is no column 0. The first column is 1.");
}

test "expressions and ignore" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    var s = inlineSeries("a b c\n1 2 3\n4 5 0\n7 8 9\n10 11 12\n");
    s.y = .{ .expr = &.{ .{ .column = 2 }, .{ .named_column = "c" }, .{ .op = .div } } };
    try t.expectPoints(&.{}, &.{s}, 0, &.{ 1, 0, 7, 10 }, &.{ 2.0 / 3.0, nan, 8.0 / 9.0, 11.0 / 12.0 });
    s.y = .{ .index = 2 };
    s.ignore = &.{ .{ .column = 1 }, .{ .number = 5 }, .{ .op = .gt }, .y, .{ .number = 9 }, .{ .op = .lt }, .{ .op = .@"and" } };
    try t.expectPoints(&.{}, &.{s}, 0, &.{ 1, 4, 0, 10 }, &.{ 2, 5, nan, 11 });
    s.ignore = null;
    s.x = .{ .expr = &.{ .y, .{ .number = 2 }, .{ .op = .mul } } };
    try t.expectPoints(&.{}, &.{s}, 0, &.{ 4, 10, 16, 22 }, &.{ 2, 5, 8, 11 });
    s.y = .{ .expr = &.{.x} };
    try t.expectFailure(&.{}, s, "xexp uses $y and yexp uses $x, so neither can be computed.");
    s.x = .{ .expr = &.{.x} };
    try t.expectFailure(&.{}, s, "xexp cannot use $x, because that is what it computes.");
}

test "time axis" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const day = 86400.0;
    var plot: spec.Plot = .{ .time_axis = true };
    var s = inlineSeries("time,v\n1970-01-02 00:00,1\n1970-01-02 00:15:30,2\n\"1970-01-03 00:00\",3\n1970-01-04,4\n5,5\n1970-01-06 00:00,6\n");
    const xs = [_]f64{ day, day + 900, 2 * day, 3 * day, 0, 5 * day };
    try t.expectPoints(&plot, &.{s}, 0, &xs, &.{ 1, 2, 3, 4, nan, 6 });
    s.x = .{ .expr = &.{ .{ .named_column = "time" }, .{ .number = 3600 }, .{ .op = .add } } };
    s.y = .{ .index = 2 };
    s.ignore = &.{ .x, .{ .number = 3 * day }, .{ .op = .gt } };
    try t.expectPoints(&plot, &.{s}, 0, &.{ day + 3600, day + 4500, 2 * day + 3600 }, &.{ 1, 2, 3 });
    // The space in the format takes up one more word of the line.
    s = inlineSeries("1970-01-02 00:00 1\n1970-01-02 01:00 2\n");
    s.y = .{ .index = 3 };
    try t.expectPoints(&plot, &.{s}, 0, &.{ day, day + 3600 }, &.{ 1, 2 });
    plot.time_format = "m/d/yyyy h:nn ampm";
    s = inlineSeries("1/2/1970 1:00 AM,1\n1/2/1970 1:00 PM,2\n");
    try t.expectPoints(&plot, &.{s}, 0, &.{ day + 3600, day + 13 * 3600 }, &.{ 1, 2 });
}

test "warnings for series without points" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const Case = struct { text: []const u8, time: bool = false, y: u32 = 2, message: []const u8 };
    for ([_]Case{
        .{ .text = "", .message = "the inline data has no rows of data" },
        .{ .text = "a,b\n1,2\n", .y = 5, .message = "the inline data has no column 5, only 2" },
        .{ .text = "a,b\nx,2\n", .message = "no row of the inline data has numbers for both x and y" },
        .{ .text = "a,b\n1/2/2026,2\n", .time = true, .message = "\"1/2/2026\" in the inline data does not match the time format \"%Y-%m-%d %H:%M\"" },
    }) |case| {
        var s = inlineSeries(case.text);
        s.y = .{ .index = case.y };
        _ = diag.takeWarnings();
        const data = try load(t.arena.allocator(), testing.io, &.{ .time_axis = case.time }, &.{s});
        const warnings = diag.takeWarnings();
        try testing.expectEqual(0, data[0].xs.len);
        try testing.expectEqual(1, warnings.len);
        const expected = try std.fmt.allocPrint(t.arena.allocator(), "Warning: series 1 (\"s\") has no points: {s}.", .{case.message});
        try testing.expectEqualStrings(expected, warnings[0]);
    }
}

test "files" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const gpa = t.arena.allocator();
    var tmp = testing.tmpDir(.{});
    // The directory stays in the cache.
    defer tmp.parent_dir.close(testing.io);
    defer tmp.dir.close(testing.io);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];
    const plot: spec.Plot = .{ .base_dir = base };

    // Large enough to be mapped.
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(gpa, "x,y\n");
    for (0..20000) |i| try text.print(gpa, "{d},{d}.5\n", .{ i, i });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.csv", .data = text.items });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "small.txt", .data = "b\ta\n1\t2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "book.xlsx", .data = "PK\x03\x04\x00\x00" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wide.txt", .data = "\xFF\xFE1\x00" });
    const big = testSeries(.{ .file = "big.csv" });
    for ([_]usize{ 1, 4 }) |threads| {
        const data = try loadWithThreads(gpa, testing.io, &plot, &.{ big, testSeries(.{ .file = "small.txt" }) }, threads);
        try testing.expectEqual(20000, data[0].xs.len);
        for (data[0].xs, data[0].ys, 0..) |x, y, i| {
            try testing.expectEqual(@as(f64, @floatFromInt(i)), x);
            try testing.expectEqual(x + 0.5, y);
        }
        try testing.expectEqualSlices(f64, &.{2}, data[1].ys);
    }
    try t.expectFailure(&plot, testSeries(.{ .file = "none.csv" }), "Cannot read data file \"none.csv\": not found.");
    try t.expectFailure(&plot, testSeries(.{ .file = "." }), "Cannot read data file \".\": it is a directory.");
    try t.expectFailure(&plot, testSeries(.{ .file = "book.xlsx" }), "Cannot read \"book.xlsx\": it is not text.");
    try t.expectFailure(&plot, testSeries(.{ .file = "wide.txt" }), "Cannot read \"wide.txt\": it is UTF-16 text. Save it as UTF-8.");

    const names = try headerNames(gpa, testing.io, .{ .file = "small.txt" }, base, .auto, 0);
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("b", names[0]);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "report.tsv", .data = "Report of May\nhour\tflow\n1\t2\n" });
    const below = try headerNames(gpa, testing.io, .{ .file = "report.tsv" }, base, .auto, 1);
    try testing.expectEqual(2, below.len);
    try testing.expectEqualStrings("hour", below[0]);
    try testing.expectEqual(0, (try headerNames(gpa, testing.io, .{ .file = "book.xlsx" }, base, .auto, 0)).len);
    try testing.expectError(error.Reported, headerNames(gpa, testing.io, .{ .file = "none" }, base, .auto, 0));
}

test "long text with lines of very different lengths" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const gpa = t.arena.allocator();
    // The estimate of the number of rows looks at long lines only, and one line is longer than several chunks.
    var text: std.ArrayList(u8) = .empty;
    var rows: usize = 0;
    for ([_]usize{ 8000, 30_000, 8000 }, [_]usize{ 60, 0, 60 }) |count, padding| for (0..count) |_| {
        try text.print(gpa, "{d} {d}", .{ rows, rows % 7 });
        try text.appendNTimes(gpa, ' ', if (rows == 20_000) 3 * chunk_len else padding);
        try text.appendSlice(gpa, if (rows % 1000 == 5) "\n# 1 2\n" else "\n");
        rows += 1;
    };
    try testing.expect(estimateRows(text.items) < rows);
    for ([_]usize{ 1, 5 }) |threads| {
        const got = (try loadWithThreads(gpa, testing.io, &.{}, &.{inlineSeries(text.items)}, threads))[0];
        try testing.expectEqual(rows, got.xs.len);
        for (got.xs, got.ys, 0..) |x, y, i| {
            try testing.expectEqual(@as(f64, @floatFromInt(i)), x);
            try testing.expectEqual(@as(f64, @floatFromInt(i % 7)), y);
        }
    }
}

test "commands" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var t: TestArena = .init();
    defer t.arena.deinit();
    const command = struct {
        fn series(argv: []const []const u8) spec.Series {
            return testSeries(.{ .command = .{ .argv = argv, .id = 1 } });
        }
    }.series;
    const echo = command(&.{ "printf", "1 2\\n3 4\\n" });
    try t.expectPoints(&.{}, &.{ echo, echo }, 1, &.{ 1, 3 }, &.{ 2, 4 });
    try t.expectFailure(&.{}, command(&.{"false"}), "Command \"false\" exited with code 1.");
    try t.expectFailure(&.{}, command(&.{"no-such-program"}), "Cannot run command \"no-such-program\": not found.");
    try t.expectFailure(&.{}, command(&.{}), "A data command has no program to run.");
}

/// Reads text one line and one field at a time, for comparison.
fn readSlowly(gpa: Allocator, text: []const u8, separator: Separator, column: usize) ![]const f64 {
    var values: std.ArrayList(f64) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (lines.index == null and line.len == 0) break;
        if (line.len > 0 and line[0] == '#') continue;
        const fields = try splitLine(gpa, line, separator);
        const field = if (column < fields.len) fields[column] else "";
        const plain = std.mem.indexOfNone(u8, field, "0123456789.-+eE") == null;
        const value = if (plain) std.fmt.parseFloat(f64, field) catch nan else nan;
        try values.append(gpa, if (std.math.isFinite(value)) value else nan);
    }
    return values.items;
}

test "random text gives the same as reading it slowly" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    const pieces = [_][]const u8{
        ",", ",", ",", ",", "\n", "\n", " ", "\t", "\"", "#", "\r\n", "1", "23", "-4.5", "0.25", "6e3", ".", "x", "1234567.1234567",
    };
    const separators = [_]Separator{ .csv, .words, .{ .byte = '\t' }, .{ .byte = ',' }, .{ .set = ", " } };
    for (0..3000) |round| {
        const gpa = t.arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        // Few kinds of pieces in some rounds, so that the common paths are taken too.
        const kinds = random.intRangeAtMost(usize, 5, pieces.len);
        for (0..random.uintLessThan(usize, 300)) |_| try text.appendSlice(gpa, pieces[pieces.len - 1 - random.uintLessThan(usize, kinds)]);
        for (separators) |separator| {
            var columns = [_]Column{ .{ .index = 0, .kind = .number }, .{ .index = 2, .kind = .number } };
            var tables = [_]Table{.{
                .source = 0,
                .separator = separator,
                .skip = 0,
                .text = text.items,
                .first_len = 0,
                .columns = .fromOwnedSlice(&columns),
            }};
            const sources = [_]Source{.{ .from = .{ .file = "" }, .text = text.items }};
            try parseAll(gpa, testing.io, &tables, &sources, null, 1 + round % 2);
            for (columns) |column| {
                const expected = try readSlowly(gpa, text.items, separator, column.index);
                errdefer std.debug.print("{any} column {d} of: {s}\ngot {any}\nnot {any}\n", .{ separator, column.index, text.items, column.values, expected });
                try testing.expectEqual(expected.len, column.values.len);
                var gaps: usize = 0;
                for (expected, column.values) |a, b| {
                    gaps += @intFromBool(std.math.isNan(a));
                    try testing.expect(a == b or (std.math.isNan(a) and std.math.isNan(b)));
                }
                try testing.expectEqual(gaps, column.gaps.raw);
            }
        }
        _ = t.arena.reset(.retain_capacity);
    }
}

test "times read the fast way agree with the general reader" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(9);
    const random = prng.random();
    const formats = [_][]const u8{ "yyyy-mm-dd hh:nn", "yyyy-mm-dd", "mm/dd/yyyy hh:nn:ss", "yyyymmdd", "dd.mm.yy", "%Y-%m-%dT%H:%M:%S" };
    for (formats) |text| {
        var warnings: std.ArrayList([]const u8) = .empty;
        const format = try time_format.compile(gpa, text, &warnings);
        try testing.expect(format.template != null);
        var general = format;
        general.template = null;
        var read: usize = 0;
        for (0..200) |_| {
            var source: std.ArrayList(u8) = .empty;
            for (0..100) |_| {
                var buffer: [64]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buffer);
                // The years 1900 to 2100.
                try time_format.formatTime(&format, @floatFromInt(random.intRangeAtMost(i64, -2208988800, 4133894400)), &w);
                const cell = w.buffered();
                if (random.boolean()) cell[random.uintLessThan(usize, cell.len)] = "0123456789 :-/"[random.uintLessThan(usize, 14)];
                try source.appendSlice(gpa, cell);
                if (random.int(u3) == 0) try source.appendSlice(gpa, ":30");
                try source.append(gpa, '\n');
            }
            var results: [2][]const f64 = undefined;
            for (&results, [_]*const time_format.Format{ &format, &general }) |*result, f| {
                var columns = [_]Column{.{ .index = 0, .kind = .time }};
                var tables = [_]Table{.{
                    .source = 0,
                    .separator = .{ .byte = '|' },
                    .skip = 0,
                    .text = source.items,
                    .first_len = 0,
                    .columns = .fromOwnedSlice(&columns),
                }};
                const sources = [_]Source{.{ .from = .{ .file = "" }, .text = source.items }};
                try parseAll(gpa, testing.io, &tables, &sources, f, 1);
                result.* = columns[0].values;
            }
            for (results[0], results[1], 0..) |fast, slow, r| {
                read += @intFromBool(!std.math.isNan(fast));
                if (fast == slow or (std.math.isNan(fast) and std.math.isNan(slow))) continue;
                var lines = std.mem.splitScalar(u8, source.items, '\n');
                for (0..r) |_| _ = lines.next();
                std.debug.print("{s}: '{s}' gives {d}, not {d}\n", .{ text, lines.next().?, fast, slow });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expect(read > 10_000);
    }
}

test "a file that is cut short while it is read is an error" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var t: TestArena = .init();
    defer t.arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = t.arena.allocator();
    const text = try gpa.alloc(u8, 4 * min_mapped_size);
    @memset(text, '1');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "long.tsv", .data = text });

    // The test runner has a handler of its own.
    var runner_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(.BUS, null, &runner_action);
    defer std.posix.sigaction(.BUS, &runner_action, null);
    const path = try std.fs.path.join(gpa, &.{ ".zig-cache/tmp", &tmp.sub_path, "long.tsv" });
    var source: Source = .{ .from = .{ .file = path }, .text = "" };
    try openFile(gpa, testing.io, path, &source);
    defer unmapSources(testing.io);
    try testing.expectEqual(text.len, source.text.len);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "long.tsv", .data = "1\t2\n" });

    const child: linux.pid_t = @intCast(linux.fork());
    if (child == 0) {
        _ = linux.close(2);
        std.mem.doNotOptimizeAway(@as(*const volatile u8, &source.text[text.len - 1]).*);
        linux.exit_group(0);
    }
    var status: i32 = undefined;
    _ = linux.waitpid(child, &status, 0);
    try testing.expectEqual(1 << 8, status);
}
