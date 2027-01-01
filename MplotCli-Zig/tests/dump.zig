//! Writes what a script means as text: every setting that is not the default, then every series with its arrays
//! already indexed.
//!
//!     dump FILE...           one dump per script
//!     dump --corpus FILE     scripts packed in one file, each as its length in bytes, a line feed, the script, a line feed
//!     dump --check DIR       compares the dumps of the scripts in DIR with the .dump files next to them
//!     dump --update DIR      writes those .dump files
//!
//! A script in DIR is either a .mplot file or a line of a .cases file, where \n, \r, \t, \\ and \xNN stand for bytes.
//! The string arguments sarg1 and sarg2 are always "arg one" and " padded ".
const std = @import("std");
const script = @import("script");
const spec = script.spec;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const string_args = [_][]const u8{ "arg one", " padded " };

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    var buffer: [1 << 16]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    const w = &stdout.interface;
    defer w.flush() catch {};
    const cwd = std.Io.Dir.cwd();

    if (args.len == 3 and std.mem.eql(u8, args[1], "--corpus")) {
        var rest: []const u8 = try cwd.readFileAlloc(io, args[2], gpa, .unlimited);
        var local: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        var index: usize = 0;
        while (std.mem.cutScalar(u8, rest, '\n')) |parts| : (index += 1) {
            const len = try std.fmt.parseInt(usize, parts[0], 10);
            try w.print("== {d}\n", .{index});
            try dump(local.allocator(), parts[1][0..len], w);
            rest = parts[1][len + 1 ..];
            _ = local.reset(.retain_capacity);
        }
        return 0;
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "--check")) return checkAll(gpa, io, args[2], false, w);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--update")) return checkAll(gpa, io, args[2], true, w);
    for (args[1..]) |path| {
        try w.print("== {s}\n", .{path});
        try dump(gpa, try cwd.readFileAlloc(io, path, gpa, .unlimited), w);
    }
    return 0;
}

fn checkAll(gpa: Allocator, io: std.Io, path: []const u8, update: bool, w: *Writer) !u8 {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    var it = dir.iterate();
    var passed: usize = 0;
    var failed: usize = 0;
    while (try it.next(io)) |entry| {
        const many = std.mem.endsWith(u8, entry.name, ".cases");
        const stem = std.mem.cutSuffix(u8, entry.name, if (many) ".cases" else ".mplot") orelse continue;
        const source = try dir.readFileAlloc(io, entry.name, gpa, .unlimited);
        var actual: Writer.Allocating = .init(gpa);
        if (many) {
            var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, source, "\n"), '\n');
            while (lines.next()) |line| {
                try actual.writer.print("== {s}\n", .{line});
                try dump(gpa, try unescape(gpa, line), &actual.writer);
            }
        } else try dump(gpa, source, &actual.writer);
        const expected_name = try std.fmt.allocPrint(gpa, "{s}.dump", .{stem});
        if (update) {
            try dir.writeFile(io, .{ .sub_path = expected_name, .data = actual.written() });
            passed += 1;
            continue;
        }
        const expected = dir.readFileAlloc(io, expected_name, gpa, .unlimited) catch "";
        if (std.mem.eql(u8, expected, actual.written())) {
            passed += 1;
            continue;
        }
        failed += 1;
        try w.print("FAILED {s}/{s}\n", .{ path, entry.name });
        try firstDifference(expected, actual.written(), w);
    }
    try w.print("{d} {s}, {d} failed\n", .{ passed, if (update) "written" else "passed", failed });
    return if (failed == 0 and passed > 0) 0 else 1;
}

fn unescape(gpa: Allocator, line: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '\\') {
            try out.append(gpa, line[i]);
            continue;
        }
        i += 1;
        try out.append(gpa, switch (line[i]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\' => '\\',
            'x' => x: {
                i += 2;
                break :x try std.fmt.parseInt(u8, line[i - 1 ..][0..2], 16);
            },
            else => return error.UnknownEscape,
        });
    }
    return out.items;
}

/// Shows the last script header before the first difference, and the difference.
fn firstDifference(expected: []const u8, actual: []const u8, w: *Writer) !void {
    var a = std.mem.splitScalar(u8, expected, '\n');
    var b = std.mem.splitScalar(u8, actual, '\n');
    var header: []const u8 = "";
    while (true) {
        const x = a.next();
        const y = b.next();
        if (x == null and y == null) return;
        if (x != null and y != null and std.mem.eql(u8, x.?, y.?)) {
            if (std.mem.startsWith(u8, x.?, "== ")) header = x.?;
            continue;
        }
        if (header.len > 0) try w.print("  {s}\n", .{header});
        return w.print("  expected {s}\n  actual   {s}\n", .{ x orelse "the end", y orelse "the end" });
    }
}

fn dump(gpa: Allocator, source: []const u8, w: *Writer) !void {
    const result = try script.parser.parse(gpa, source, null, &string_args);
    switch (result) {
        .syntax_errors => |errors| {
            var syntax = false;
            for (errors) |e| syntax = syntax or e.kind == .syntax;
            try w.writeAll(if (syntax) "syntax-error\n" else "setting-error\n");
            for (errors) |e| try w.print("! {d}:{d}-{d}: {s}\n", .{ e.line, e.column, e.end_column, e.message });
        },
        .plots => |plots| for (plots) |*plot| {
            try w.writeAll("plot\n");
            try changedSettings(gpa, plot, w);
            try series(gpa, plot, w);
        },
    }
}

/// Leaves out lines that are the same for an empty script.
fn changedSettings(gpa: Allocator, plot: *const spec.Plot, w: *Writer) !void {
    var all: Writer.Allocating = .init(gpa);
    var defaults: Writer.Allocating = .init(gpa);
    try settings(plot, &all.writer);
    try settings(&.{}, &defaults.writer);
    var lines = std.mem.splitScalar(u8, all.written(), '\n');
    outer: while (lines.next()) |line| {
        var default_lines = std.mem.splitScalar(u8, defaults.written(), '\n');
        while (default_lines.next()) |d| if (std.mem.eql(u8, d, line)) continue :outer;
        try w.print("{s}\n", .{line});
    }
}

fn settings(plot: *const spec.Plot, w: *Writer) !void {
    try field(w, "title", plot.title);
    inline for (.{ "x", "y", "x2", "y2" }) |name| {
        const axis = &@field(plot, name);
        try field(w, name ++ ".label", axis.label);
        try w.writeAll(name ++ ".range=");
        try coordinate(w, axis.range.min);
        try w.writeByte(' ');
        try coordinate(w, axis.range.max);
        try w.writeAll("\n" ++ name ++ ".tics=");
        try rational(w, axis.tic_min);
        try w.writeByte(' ');
        try rational(w, axis.tic_step);
        try w.writeByte(' ');
        try rational(w, axis.tic_max);
        try w.writeByte('\n');
        try array(w, name ++ ".ticlabels", &axis.tic_labels);
        try w.writeAll(name ++ ".extra=");
        for (axis.extra_tics.items) |tic| {
            try rational(w, tic.at);
            try w.writeByte(':');
            try string(w, tic.label);
            try w.writeByte(' ');
        }
        try w.writeByte('\n');
    }
    try field(w, "x.format", plot.x.format);
    try field(w, "y.format", plot.y.format);
    try w.print("ticsout={} grid={} time={}\n", .{ plot.tics_out, plot.grid, plot.time_axis });
    try field(w, "timeformat", plot.time_format);
    try w.writeAll("size=");
    try rational(w, plot.width);
    try w.writeByte(' ');
    try rational(w, plot.height);
    try w.print(" dpi={d} fontsize={d} type={t}\n", .{ plot.dpi, plot.font_size, plot.output_type });
    try field(w, "font", plot.font_name);
    try field(w, "out", plot.output_file);
    const legend = if (plot.legend) |on| (if (on) "on" else "off") else "auto";
    try w.print("legend={s} {t} cols={d} rows={d}\n", .{ legend, plot.legend_position, plot.legend_cols orelse 0, plot.legend_rows orelse 0 });
    try w.writeAll("margins=");
    try rational(w, plot.lmargin);
    try w.writeByte(' ');
    try rational(w, plot.rmargin);
    try w.writeByte('\n');
    for (plot.text_labels.items) |label| {
        try w.writeAll("text=");
        try string(w, label.text);
        try w.writeByte(' ');
        try coordinate(w, label.x);
        try w.writeByte(' ');
        try coordinate(w, label.y);
        try w.print(" {s}\n", .{if (label.anchor) |a| @tagName(a) else "~"});
    }
    for (plot.arrows.items) |arrow| {
        try w.writeAll("arrow=");
        inline for (.{ "x1", "y1", "x2", "y2" }) |name| {
            try rational(w, @field(arrow, name));
            try w.writeByte(' ');
        }
        try w.writeByte('\n');
    }
    for (plot.highlights.items) |highlight| {
        try w.print("highlight={t} ", .{highlight.axis});
        try coordinate(w, highlight.low);
        try w.writeByte(' ');
        try coordinate(w, highlight.high);
        try w.writeByte(' ');
        try value(w, highlight.color);
        try w.writeByte('\n');
    }
    for (plot.warnings.items) |warning| try field(w, "warning", warning);

    try array(w, "names", &plot.names);
    try array(w, "xcols", &plot.xcols);
    try array(w, "ycols", &plot.ycols);
    try array(w, "sources", &plot.sources);
    try array(w, "markers", &plot.markers);
    try array(w, "skips", &plot.skips);
    try array(w, "colors", &plot.colors);
    try array(w, "widths", &plot.line_widths);
    try array(w, "styles", &plot.styles);
    try array(w, "separators", &plot.separators);
    try array(w, "ignores", &plot.ignores);
    try array(w, "dashes", &plot.dashes);
    try array(w, "sides", &plot.y_sides);
    try array(w, "binsizes", &plot.bin_sizes);
}

fn series(gpa: Allocator, plot: *const spec.Plot, w: *Writer) !void {
    script.resolve.checkTics(gpa, plot) catch |err| {
        if (err != error.Reported) return err;
        return w.print("checks=error\n! {s}\n", .{script.diag.message()});
    };
    const list = script.resolve.resolveSeries(gpa, plot) catch |err| {
        if (err != error.Reported) return err;
        try w.writeAll("series=error\n");
        var lines = std.mem.splitScalar(u8, script.diag.message(), '\n');
        while (lines.next()) |line| try w.print("! {s}\n", .{line});
        return;
    };
    try w.print("series={d}\n", .{list.len});
    for (list) |s| {
        inline for (.{ "x", "y", "name", "source", "marker", "skip", "color", "line_width", "style", "separator", "ignore", "dash", "y_side" }) |name| {
            try w.writeByte(' ');
            try value(w, @field(s, name));
        }
        try w.writeByte('\n');
    }
}

fn field(w: *Writer, name: []const u8, text: ?[]const u8) !void {
    try w.print("{s}=", .{name});
    try string(w, text);
    try w.writeByte('\n');
}

fn array(w: *Writer, name: []const u8, a: anytype) !void {
    try w.print("{s}={s} {t}", .{ name, if (a.use_default) "default" else "set", a.set_mode });
    for (a.items.items) |item| {
        try w.writeByte(' ');
        try value(w, item);
    }
    if (std.mem.eql(u8, name, "markers") and a.use_default) {
        try w.writeByte(' ');
        try value(w, a.default);
    }
    try w.writeByte('\n');
}

fn value(w: *Writer, v: anytype) Writer.Error!void {
    switch (@TypeOf(v)) {
        []const u8 => try string(w, v),
        u32 => try w.print("{d}", .{v}),
        spec.Marker, spec.Style, spec.YAxis => try w.print("{t}", .{v}),
        script.spec.Series => unreachable,
        ?[]const spec.ExprToken => if (v) |e| try expression(w, e) else try w.writeByte('~'),
        spec.ColumnSelector => switch (v) {
            .index => |i| try w.print("{d}", .{i}),
            .name => |n| try string(w, n),
            .expr => |e| try expression(w, e),
        },
        spec.DataSource => switch (v) {
            .file => |path| {
                try w.writeAll("file:");
                try string(w, path);
            },
            .inline_data => |data| {
                try w.print("inline{d}:", .{data.id});
                try string(w, data.text);
            },
            .command => |command| {
                try w.print("cmd{d}:", .{command.id});
                for (command.argv) |arg| try string(w, arg);
            },
        },
        spec.Separator => switch (v) {
            .characters => |c| try string(w, c),
            else => try w.print("{t}", .{v}),
        },
        spec.Dash => switch (v) {
            .pattern => |p| try string(w, p),
            else => try w.print("{t}", .{v}),
        },
        else => if (@hasField(@TypeOf(v), "num"))
            try rational(w, v)
        else
            try w.print("#{x:0>2}{x:0>2}{x:0>2}", .{ v.r, v.g, v.b }),
    }
}

/// Written as infix, which is unique for a given tree.
fn expression(w: *Writer, tokens: []const spec.ExprToken) Writer.Error!void {
    const last = tokens[tokens.len - 1];
    switch (last) {
        .number => |n| try w.print("{x:0>16}", .{@as(u64, @bitCast(n))}),
        .column => |c| try w.print("${d}", .{c}),
        .named_column => |n| try string(w, n),
        .x => try w.writeAll("$x"),
        .y => try w.writeAll("$y"),
        .op => |op| {
            // Walk back over the second operand.
            var start = tokens.len - 1;
            var needed: usize = 1;
            while (needed > 0) {
                start -= 1;
                if (tokens[start] == .op) needed += 1 else needed -= 1;
            }
            try w.writeByte('(');
            try expression(w, tokens[0..start]);
            try w.print(" {t} ", .{op});
            try expression(w, tokens[start .. tokens.len - 1]);
            try w.writeByte(')');
        },
    }
}

fn coordinate(w: *Writer, c: ?spec.Coordinate) !void {
    const some = c orelse return w.writeByte('*');
    switch (some) {
        .number => |r| try rational(w, r),
        .time => |t| try w.print("@{d}", .{t}),
    }
}

fn rational(w: *Writer, r: anytype) Writer.Error!void {
    const some = if (@typeInfo(@TypeOf(r)) == .optional) (r orelse return w.writeByte('~')) else r;
    try w.print("{d}/{d}", .{ some.num, some.den });
}

fn string(w: *Writer, text: ?[]const u8) Writer.Error!void {
    const some = text orelse return w.writeByte('~');
    try w.writeByte('"');
    for (some) |c| switch (c) {
        '"', '\\' => try w.print("\\{c}", .{c}),
        0...0x1F => try w.print("\\x{x:0>2}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}
