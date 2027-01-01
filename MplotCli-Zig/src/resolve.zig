//! Turns the settings of a plot into one `Series` per data series, and checks that they fit together.
const std = @import("std");
const Allocator = std.mem.Allocator;
const diag = @import("diag.zig");
const spec = @import("spec.zig");
const Rational = @import("rational.zig").Rational;

pub fn resolveSeries(gpa: Allocator, plot: *const spec.Plot) diag.Error![]spec.Series {
    try checkTics(gpa, plot);
    try warnUnusedLabels(gpa, &plot.x, "x");
    try warnUnusedLabels(gpa, &plot.y, "y");
    try warnUnusedLabels(gpa, &plot.y2, "y2");
    const series = try gpa.alloc(spec.Series, try seriesCount(gpa, plot));
    for (series, 0..) |*s, i| {
        const style = try item(gpa, &plot.styles, i);
        var marker = try item(gpa, &plot.markers, i);
        // `line` turns markers off for the series without one, which points cannot do without.
        if (style == .scatter and marker == .none and plot.markers.use_default) marker = .circle;
        s.* = .{
            .x = try item(gpa, &plot.xcols, i),
            .y = try item(gpa, &plot.ycols, i),
            .name = try item(gpa, &plot.names, i),
            .source = try item(gpa, &plot.sources, i),
            .marker = marker,
            .skip = try item(gpa, &plot.skips, i),
            .color = try item(gpa, &plot.colors, i),
            // Markers look best with thin lines. Boxes and steps have none.
            .line_width = if (plot.line_widths.use_default and marker != .none and (style == .scatter or style == .line)) 1 else try item(gpa, &plot.line_widths, i),
            .style = style,
            .separator = try item(gpa, &plot.separators, i),
            .ignore = try item(gpa, &plot.ignores, i),
            .dash = try item(gpa, &plot.dashes, i),
            .y_side = try item(gpa, &plot.y_sides, i),
            .bin_size = try binSize(gpa, plot, i),
        };
        // Times are always read from a column, so an expression for x means the first one.
        if (plot.time_axis and s.x == .expr) s.x = .{ .index = 1 };
    }
    return series;
}

/// Checks that need no series count, so they also apply when only the files of a plot are listed.
pub fn checkTics(gpa: Allocator, plot: *const spec.Plot) diag.Error!void {
    if (!plot.x.tic_labels.use_default and plot.x.tic_min == null) {
        return diag.fail(gpa, "Explicit x tic labels were provided, but no explicit x tic range (`xtics`) was provided.", .{});
    }
    try checkAxisTics(gpa, &plot.x, "x");
    try checkAxisTics(gpa, &plot.y, "y");
    try checkAxisTics(gpa, &plot.x2, "x2");
    try checkAxisTics(gpa, &plot.y2, "y2");
}

fn checkAxisTics(gpa: Allocator, axis: *const spec.Axis, name: []const u8) diag.Error!void {
    const step = axis.tic_step orelse return;
    if (step.num == 0) return diag.fail(gpa, "The step between {s} tics cannot be zero.", .{name});
    const min = axis.tic_min orelse return;
    const max = axis.tic_max orelse return;
    const labels = &axis.tic_labels;
    if (labels.use_default or labels.mode() != .normal) return;
    const tics = ticCount(min, step, max) catch
        return diag.fail(gpa, "The numbers that define the {s} tics are too large.", .{name});
    if (tics != labels.len()) {
        return diag.fail(gpa, "The supplied number of {s} tic labels ({d}) does not equal the number of tics ({d}).", .{ name, labels.len(), tics });
    }
}

fn warnUnusedLabels(gpa: Allocator, axis: *const spec.Axis, name: []const u8) Allocator.Error!void {
    if (axis.tic_labels.use_default or axis.tic_min != null) return;
    try diag.warn(gpa, "{s}ticlabels has no effect without {s}tics and a first tic, a step and a last tic.", .{ name, name });
}

/// Number of tics from `min` up to and including `max`. Not positive if `step` leads away from `max`.
fn ticCount(min: Rational, step: Rational, max: Rational) error{Overflow}!i128 {
    // (max - min) / step
    const difference = try std.math.sub(i128, @as(i128, max.num) * min.den, @as(i128, min.num) * max.den);
    var num = try std.math.mul(i128, difference, step.den);
    var den = try std.math.mul(i128, @as(i128, max.den) * min.den, step.num);
    if (den < 0) {
        num = try std.math.negate(num);
        den = try std.math.negate(den);
    }
    return std.math.add(i128, @divFloor(num, den), 1);
}

/// The common length of all arrays without `*` or `cycle`.
fn seriesCount(gpa: Allocator, plot: *const spec.Plot) diag.Error!usize {
    const fields = .{
        "xcols",       "ycols",  "names",      "sources", "markers", "skips",   "colors",
        "line_widths", "styles", "separators", "ignores", "dashes",  "y_sides",
    };
    var found: std.ArrayList(u8) = .empty;
    var length: ?usize = null;
    var equal = true;
    inline for (fields) |field| {
        const array = &@field(plot, field);
        if (array.mode() == .normal) {
            if (length) |n| equal = equal and n == array.len();
            length = array.len();
            try found.print(gpa, "\n{s}\t{d}", .{ array.name, array.len() });
        }
    }
    if (!equal) return diag.fail(gpa, "All series array lengths must be equal. Found:{s}", .{found.items});
    if (length) |n| return n;

    inline for (fields) |field| {
        const array = &@field(plot, field);
        if (!array.use_default) {
            try found.print(gpa, "\n{s}\t{d}\t{s}", .{ array.name, array.len(), if (array.mode() == .cycle) "cycle" else "*" });
        }
    }
    return diag.fail(gpa, "At least one array for the series needs a length, but all that are set use '*' or 'cycle'. Say how many series there are with `s` or `y`, for example.{s}", .{found.items});
}

fn item(gpa: Allocator, array: anytype, index: usize) diag.Error!@TypeOf(array.default) {
    return array.at(index) catch diag.fail(gpa, "{s}: there is a '*' or 'cycle', but no value before it.", .{array.name});
}

/// One bin size can serve all series, so the last one is used for any further series.
fn binSize(gpa: Allocator, plot: *const spec.Plot, index: usize) diag.Error!?Rational {
    const array = &plot.bin_sizes;
    if (array.len() == 0) return null;
    const size = array.items.items[@min(index, array.len() - 1)];
    if (size.num <= 0) return diag.fail(gpa, "The bin size must be greater than zero.", .{});
    return size;
}

const parser = @import("parser.zig");
var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn resolveText(source: []const u8) ![]spec.Series {
    const result = try parser.parse(arena.allocator(), source, null, &.{});
    return resolveSeries(arena.allocator(), &result.plots[0]);
}

fn expectFailure(source: []const u8, message: []const u8) !void {
    try std.testing.expectError(error.Reported, resolveText(source));
    try std.testing.expectEqualStrings(message, diag.message());
}

test resolveSeries {
    const series = try resolveText("f \"a\" \"b\" s \"A\" \"B\" \"C\" red blue cycle line * o * line square plus nomarker bs 2");
    try std.testing.expectEqual(3, series.len);
    try std.testing.expectEqualStrings("b", series[2].source.file);
    try std.testing.expectEqual(255, series[2].color.r);
    try std.testing.expectEqual(2, series[2].bin_size.?.num);
}

test "line width depends on the marker" {
    const series = try resolveText("y 2 3 o nomarker");
    try std.testing.expectEqual(1, series[0].line_width);
    try std.testing.expectEqual(4, series[1].line_width);
    try std.testing.expectEqual(7, (try resolveText("y 2 lw 7"))[0].line_width);
    try std.testing.expectEqual(4, (try resolveText("y 2 fstep"))[0].line_width);
}

test "points keep their marker next to a line" {
    const series = try resolveText("y 2 3 xy line");
    try std.testing.expectEqual(.circle, series[0].marker);
    try std.testing.expectEqual(1, series[0].line_width);
    try std.testing.expectEqual(.none, series[1].marker);
    try std.testing.expectEqual(.none, (try resolveText("y 2 xy nomarker"))[0].marker);
}

test "array lengths" {
    try expectFailure("y 2 3 s \"a\"", "All series array lengths must be equal. Found:\nY col specifier\t2\nSeries name\t1");
    try expectFailure("g", "At least one array for the series needs a length, but all that are set use '*' or 'cycle'. Say how many series there are with `s` or `y`, for example.");
    try expectFailure("y 2 lw *", "Line width: there is a '*' or 'cycle', but no value before it.");
    try std.testing.expectEqual(0, (try resolveText("s \"a\"#0")).len);
}

test "tic labels" {
    _ = try resolveText("y 2 xtics 0 3 10 xticlabels \"a\"#4");
    _ = try resolveText("y 2 xtics 0 5 10 xticlabels \"a\"#3");
    _ = try resolveText("y 2 xtics 10 -5 0 xticlabels \"a\"#3");
    _ = try resolveText("y 2 xtics 0 5 10 xticlabels \"a\" *");
    try expectFailure("y 2 y2tics 0 1/2 2 y2ticlabels \"a\"", "The supplied number of y2 tic labels (1) does not equal the number of tics (5).");
    try expectFailure("y 2 xticlabels \"a\"", "Explicit x tic labels were provided, but no explicit x tic range (`xtics`) was provided.");
    try expectFailure("y 2 xstep 0", "The step between x tics cannot be zero.");
    const big = "9223372036854775807";
    try expectFailure("y 2 xtics " ++ big ++ "/2 1/" ++ big ++ " " ++ big ++ "/5 xticlabels \"a\"", "The numbers that define the x tics are too large.");
}

test "a time axis reads x from a column" {
    try std.testing.expectEqual(1, (try resolveText("y 2 time xexp $3 1 +"))[0].x.index);
}
