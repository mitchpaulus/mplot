const std = @import("std");
const parser = @import("parser.zig");
const spec = @import("spec.zig");
const geom = @import("geom.zig");
const Rational = @import("rational.zig").Rational;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn parseOne(source: []const u8) !spec.Plot {
    return parseArgs(source, &.{});
}

fn parseArgs(source: []const u8, args: []const []const u8) !spec.Plot {
    const result = try parser.parse(arena.allocator(), source, null, args);
    switch (result) {
        .plots => |plots| {
            try expectEqual(1, plots.len);
            return plots[0];
        },
        .syntax_errors => |errors| {
            std.debug.print("{s}\n  {d}:{d}: {s}\n", .{ source, errors[0].line, errors[0].column, errors[0].message });
            return error.TestUnexpectedResult;
        },
    }
}

fn expectError(source: []const u8, line: u32, column: u32, needle: []const u8) !void {
    const result = try parser.parse(arena.allocator(), source, null, &.{});
    if (result == .plots) return error.TestUnexpectedResult;
    const e = result.syntax_errors[0];
    errdefer std.debug.print("{s}\n  {d}:{d}: {s}\n", .{ source, e.line, e.column, e.message });
    try expectEqual(line, e.line);
    try expectEqual(column, e.column);
    try expect(std.mem.find(u8, e.message, needle) != null);
}

fn fraction(num: i64, den: i64) Rational {
    return .{ .num = num, .den = den };
}

test "the element after decides what a token belongs to" {
    const a = try parseOne("text \"a\" 1 2 s \"name\"");
    try expectEqual(null, a.text_labels.items[0].anchor);
    try expectEqualStrings("name", a.names.items.items[0]);

    const b = try parseOne("text \"a\" 1 2 w 6");
    try expectEqual(null, b.text_labels.items[0].anchor);
    try expectEqual(fraction(6, 1), b.width);

    const c = try parseOne("text \"a\" 1 2 s w 5 text w 1 2 \"b\" text 1 -1/2 l \"c\" l \"x\" \"y\"");
    try expectEqual(.s, c.text_labels.items[0].anchor.?);
    try expectEqual(.w, c.text_labels.items[1].anchor.?);
    try expectEqual(.w, c.text_labels.items[2].anchor.?);
    try expectEqual(fraction(-1, 2), c.text_labels.items[2].y.number);
    try expectEqualStrings("x", c.x.label.?);

    const d = try parseOne("xhighlight 1 2 red * xhighlight 1 2 red yhighlight 3 4 blue * o");
    try expectEqual(0xD3, d.highlights.items[0].color.g);
    try expectEqual(.repeat, d.colors.set_mode);
    try expectEqual(1, d.colors.len());
    try expectEqual(0, d.highlights.items[1].color.g);
    try expectEqual(255, d.highlights.items[2].color.b);
    try expectEqual(.repeat, d.markers.set_mode);
}

test "fractions" {
    const a = try parseOne("arrow 1 -1/2 3 4 arrow 1-1/2 3 -4 -2-3/4");
    try expectEqual(spec.Arrow{ .x1 = fraction(1, 1), .y1 = fraction(-1, 2), .x2 = fraction(3, 1), .y2 = fraction(4, 1) }, a.arrows.items[0]);
    try expectEqual(spec.Arrow{ .x1 = fraction(3, 2), .y1 = fraction(3, 1), .x2 = fraction(-4, 1), .y2 = fraction(-11, 4) }, a.arrows.items[1]);
    const b = try parseOne("w -6-1/2 xr 1-1/2 xtics 0, 2/4, 10 h 9000000000/2");
    try expectEqual(fraction(13, 2), b.width);
    try expectEqual(fraction(-1, 2), b.x.range.max.?.number);
    try expectEqual(fraction(1, 2), b.x.tic_step.?);
    try expectEqual(fraction(4_500_000_000, 1), b.height);
    try expectError("w 1/0", 1, 2, "denominator");
    try expectError("w 99999999999999999999", 1, 2, "too large");
    try expectError("w 9223372036854775807-1/2", 1, 2, "too large");
    try expectError("w 1.5", 1, 2, "fractions");
    try expectError("arrow 1 2 3", 1, 11, "a number, but the script ends");
    try expectError("arrow 1 2 3 4 5", 1, 14, "did not expect '5'");
}

test "ranges" {
    const a = try parseOne("xr 0:100 yr * to 5 xr2 auto 2024-02-29T01:02:03 ymin -5 ymax auto");
    try expectEqual(100, a.x.range.max.?.number.num);
    try expectEqual(-5, a.y.range.min.?.number.num);
    try expectEqual(null, a.y.range.max);
    try expectEqual(1709168523, a.x2.range.max.?.time);
    const b = try parseOne("xmin 1970-01-01 xmax 0001-01-01");
    try expectEqual(0, b.x.range.min.?.time);
    try expectEqual(-62135596800, b.x.range.max.?.time);
    try expectError("xr 2023-02-29 *", 1, 3, "not a date");
    try expectError("xmin 2023-00-01", 1, 5, "not a date");
    try expectError("xmin 0000-01-01", 1, 5, "not a date");
    try expectError("xr 10:20", 1, 3, "time of day");
}

test "array modes" {
    const a = try parseOne("s \"a\"#2 \" b \" cycle * f \"x\" cycle y 2 * 3 cycle x \"n\"#3 lw * red blue cycle");
    try expectEqual(3, a.names.len());
    try expectEqualStrings("b", try a.names.at(7));
    try expectEqual(.repeat, a.sources.mode());
    try expectEqual(.cycle, a.ycols.mode());
    try expectEqual(3, a.xcols.len());
    try expect(!a.line_widths.use_default);
    try std.testing.expectError(error.EmptyArray, a.line_widths.at(0));
    try expectEqual(.cycle, a.colors.mode());
    const b = try parseOne("s \"a\"#0 x 1#0");
    try expectEqual(.normal, b.names.mode());
    try expect(b.xcols.use_default);
    try expectError("x 1# 2000000000", 1, 5, "at most");
}

test "a line style removes the default marker only if none was set" {
    const a = try parseOne("line");
    try expectEqual(.none, try a.markers.at(0));
    try expectEqual(.repeat, a.markers.mode());
    const b = try parseOne("o line");
    try expectEqual(.circle, try b.markers.at(0));
    const c = try parseOne("line square");
    try expectEqual(.square, try c.markers.at(0));
    try expectEqual(.normal, c.markers.mode());
    const d = try parseOne("line#0");
    try expectEqual(.circle, try d.markers.at(0));
}

test "markers" {
    const a = try parseOne("m * o * * square#2 cycle plus");
    try expectEqualSlices(spec.Marker, &.{ .circle, .square, .square, .plus }, a.markers.items.items);
    try expectEqual(.repeat, a.markers.mode());
    try expectError("* red", 1, 2, "marker type");
    try expectError("m", 1, 1, "marker type");
}

const expectEqualSlices = std.testing.expectEqualSlices;

test "strings and arguments" {
    const a = try parseArgs("t sarg1 xl (sarg2 \" d \") yl (sarg1) out \"a\\\\b\\\"c\\d\" l \" x \" \" \"", &.{" one "});
    try expectEqualStrings(" one ", a.title.?);
    try expectEqualStrings(" x ", a.x.label.?);
    try expectEqual(null, a.y.label);
    try expectEqualStrings("a\\b\"c\\d", a.output_file.?);
    try expectError("t sarg1", 1, 2, "sarg1");
    try expectError("t sarg0", 1, 2, "from sarg1");
    try expectError("t (\"a\")", 1, 2, "expected a string");
    const errors = (try parser.parse(arena.allocator(), "t sarg1", null, &.{})).syntax_errors;
    try expectEqual(.missing_argument, errors[0].kind);
}

test "expressions" {
    const a = try parseOne("ignore * \"a\" 0 < $y 1.5 > and yexp 9 $2 3 + * ignore cycle $1");
    const ignore = a.ignores.items.items[0].?;
    try expectEqual(7, ignore.len);
    try expectEqualStrings("a", ignore[0].named_column);
    try expectEqual(spec.ExprToken.y, ignore[3]);
    try expectEqual(1.5, ignore[4].number);
    try expectEqual(.cycle, a.ignores.set_mode);
    try expectEqual(5, a.ycols.items.items[0].expr.len);
    // Only the last value is the result.
    const b = try parseOne("yexp 1 2 $3");
    try expectEqual(1, b.ycols.items.items[0].expr.len);
    try expectError("yexp 1 +", 1, 7, "two values");
    try expectError("yexp * o", 1, 5, "two values");
    try expectError("yexp $x", 1, 5, "ignore");
    try expectError("yexp 1 cycle", 1, 7, "cycle");
    try expectError("yexp \\pi", 1, 5, "\\pi");
    try expectError("yexp red", 1, 5, "an expression");
}

test "inline data" {
    const a = try parseOne("start\n1 2\n3 4\nend\nDATA *\r\n5\t6\r\nend\r\ncmd \"a\" \"b c\"");
    try expectEqualStrings("1 2\n3 4", a.sources.items.items[0].inline_data.text);
    try expectEqualStrings("5\t6", a.sources.items.items[1].inline_data.text);
    try expectEqual(.repeat, a.sources.mode());
    try expectEqual(2, a.sources.items.items[1].inline_data.id);
    try expectEqual(3, a.sources.items.items[2].command.id);
    try expectEqualStrings("b c", a.sources.items.items[2].command.argv[1]);
    const b = try parseOne("start\n1\nend * \n");
    try expectEqualStrings("1", b.sources.items.items[0].inline_data.text);
    try expectEqual(.repeat, b.sources.mode());
    for ([_][2][]const u8{
        .{ "start\n1 2end\n", "1 " },
        .{ "start\n\u{20ac}end\n", "" },
        .{ "start\r\n1 2end\r\n", "1 2" },
        .{ "start\n1\n\nend\n", "1\n" },
        .{ "start\r\n1\r\n\r\nend *\r\n", "1\r\n" },
    }) |case| {
        const plot = try parseOne(case[0]);
        try expectEqualStrings(case[1], plot.sources.items.items[0].inline_data.text);
    }
    try expectError("start\nend\n", 1, 0, "empty");
}

test "other settings" {
    const a = try parseOne("ps eps legendcols 2 legendcols 0 top ur nokey rgb 1 2 255 cycle dt \".-\" \"_ \" * xticadd \" a \" 5 xticadd 6 bs * 2");
    try expectEqual(.eps, a.output_type);
    try expectEqual(null, a.legend_cols);
    try expectEqual(.upper_right, a.legend_position);
    try expectEqualStrings("Warning: legend position 'ur' overrides earlier 'top'; only the last one is used.", a.warnings.items[0]);
    try expectEqual(false, a.legend.?);
    try expectEqual(geom.Color{ .r = 1, .g = 2, .b = 255 }, a.colors.items.items[0]);
    try expectEqual(.repeat, a.dashes.mode());
    try expectEqualStrings("a", a.x.extra_tics.items[0].label.?);
    try expectEqual(null, a.x.extra_tics.items[1].label);
    try expectEqual(.repeat, a.bin_sizes.mode());
    try expectError("rgb 1 2 256", 1, 8, "255");
    try expectError("dt \"x\"", 1, 3, "dash pattern");
    try expectError("dt \"\"", 1, 3, "empty");
    try expectError("dpi 0", 1, 0, "zero");
    try expectError("sep *", 1, 0, "separator");
    try expectError("text n \"a\" 1 2 c", 1, 0, "one anchor");
}

test "dates on an axis of numbers give a warning" {
    const expected = "Warning: {s} has a date, but x is not a time axis. Add `time`.";
    inline for (.{
        .{ "xr 2024-01-01 2024-01-03", "the x range" },
        .{ "xmax 2024-01-01", "the x range" },
        .{ "text \"a\" 2024-01-01 5", "a text" },
        .{ "xhighlight 1 2024-01-02", "a highlight" },
    }) |case| {
        const plot = try parseOne(case[0]);
        try expectEqual(1, plot.warnings.items.len);
        try expectEqualStrings(std.fmt.comptimePrint(expected, .{case[1]}), plot.warnings.items[0]);
        // The time axis can come later in the script.
        try expectEqual(0, (try parseOne(case[0] ++ " time")).warnings.items.len);
    }
    try expectEqualStrings(
        "Warning: '%Y' in tic format \"%Y-%m\" is not for numbers. Add `time` if x is a time axis.",
        (try parseOne("xf \"%Y-%m\"")).warnings.items[0],
    );
    try expectEqual(0, (try parseOne("xr 1 2 xf \"%.1f%%\" yr 2024-01-01 *")).warnings.items.len);
}

test "syntax errors" {
    try expectError("x 1\ny red", 2, 2, "expected a column number or name, but found 'red'");
    try expectError("x 1\n  gnuplot \"set x\" g", 2, 2, "not supported");
    try expectError("g 5", 1, 2, "did not expect '5'");
    try expectError("g // note", 1, 2, "line break");
    try expectError("stdin", 1, 0, "'stdin'");
    const result = try parser.parse(arena.allocator(), "sries \"a\" \"b\" xl red yl 5", null, &.{});
    try expectEqual(3, result.syntax_errors.len);
    try expectEqual(5, result.syntax_errors[0].end_column);
}

test "several plots" {
    const result = try parser.parse(arena.allocator(), "g --- t \"b\" ---", "dir", &.{});
    try expectEqual(3, result.plots.len);
    try expect(result.plots[0].grid and !result.plots[1].grid);
    try expectEqualStrings("dir", result.plots[2].base_dir.?);
}

test "any list of tokens" {
    const words = [_][]const u8{
        "1",            "2",   "-",  "/",       "1/2",   "\"a\"", "*",    "cycle",  "#2",         "s",          "w",     "l",       "text", "arrow",
        "red",          "rgb", "o",  "m",       "x",     "yexp",  "+",    "$x",     "$2",         "(",          ")",     "---",     ":",    ",",
        "xr",           "to",  "n",  "sarg1",   "xtics", "dt",    "line", "ignore", "xhighlight", "2024-02-30", "10:20", "#ffffff", "q",    "start\n1\nend\n",
        "999999999999", "0",   "bs", "xticadd", "tf",    "file",
    };
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var local: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer local.deinit();
    for (0..20_000) |_| {
        var source: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 14)) |_| {
            try source.appendSlice(local.allocator(), words[random.uintLessThan(usize, words.len)]);
            if (random.boolean()) try source.append(local.allocator(), ' ');
        }
        const result = try parser.parse(local.allocator(), source.items, null, &.{});
        if (result == .syntax_errors) try expect(result.syntax_errors.len > 0);
        _ = local.reset(.retain_capacity);
    }
}
