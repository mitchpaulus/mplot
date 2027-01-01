//! Tests of whole layouts.
const std = @import("std");
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const spec = @import("spec.zig");
const data = @import("data.zig");
const draw_series = @import("layout_series.zig");
const layout = @import("layout.zig");
const testFont = @import("layout_text.zig").testFont;
const Rational = @import("rational.zig").Rational;
const testing = std.testing;
const nan = std.math.nan(f64);

const base: spec.Series = .{
    .x = .{ .index = 1 },
    .y = .{ .index = 2 },
    .name = "Series",
    .source = .{ .file = "" },
    .marker = .none,
    .skip = 0,
    .color = .black,
    .line_width = 4,
    .style = .line,
    .separator = .auto,
    .ignore = null,
    .dash = .solid,
    .y_side = .left,
    .bin_size = null,
};

/// Every coordinate a backend gets is finite (or a break) and small enough to work with.
fn expectSound(s: scene.Scene) !void {
    const limit = 6 * @as(f32, @floatFromInt(@max(s.width, s.height))) + 4000;
    const near = struct {
        fn f(v: f32, l: f32) !void {
            try testing.expect(std.math.isFinite(v) and @abs(v) <= l);
        }
    }.f;
    for (s.commands.items) |c| switch (c) {
        .fill_rect => |r| {
            try testing.expect(r.rect.x1 >= r.rect.x0 and r.rect.y1 >= r.rect.y0);
            for ([_]f32{ r.rect.x0, r.rect.x1, r.rect.y0, r.rect.y1 }) |v| try near(v, limit);
        },
        .polyline => |p| {
            try testing.expectEqual(p.xs.len, p.ys.len);
            try testing.expect(p.width > 0 and p.width <= limit);
            for (p.dash) |d| try testing.expect(d > 0);
            for (p.xs, p.ys) |x, y| if (!std.math.isNan(y)) {
                try near(x, limit);
                try near(y, limit);
            };
        },
        .markers => |m| {
            try testing.expectEqual(m.xs.len, m.ys.len);
            for (m.xs, m.ys) |x, y| if (!std.math.isNan(y)) {
                try near(x, limit);
                try near(y, limit);
            };
        },
        .polygon => |p| for (p.points) |q| {
            try near(q.x, limit);
            try near(q.y, limit);
        },
        // Long labels in a huge font start far to the left.
        .text => |t| {
            try near(t.x, 1e7);
            try near(t.y, 1e7);
        },
    };
}

test "a plot without series or data still has a frame" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try testFont(gpa);
    var plot: spec.Plot = .{};
    try expectSound(try layout.build(gpa, testing.io, &plot, &.{}, &.{}, f));
    plot.time_axis = true;
    const s = try layout.build(gpa, testing.io, &plot, &.{base}, &.{.{ .xs = &.{}, .ys = &.{} }}, f);
    try expectSound(s);
    try testing.expectEqual(2304, s.width);
    try testing.expectEqual(1536, s.height);
}

test "dpi changes nothing but the scale" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try testFont(gpa);
    var plot: spec.Plot = .{ .title = "Title", .grid = true };
    plot.x.label = "x";
    const d: data.SeriesData = .{ .xs = &.{ 0, 3, 9.5 }, .ys = &.{ 1, 7, 88 } };
    const a = try layout.build(gpa, testing.io, &plot, &.{base}, &.{d}, f);
    plot.dpi *= 2;
    const b = try layout.build(gpa, testing.io, &plot, &.{base}, &.{d}, f);
    try testing.expectEqual(a.commands.items.len, b.commands.items.len);
    for (a.commands.items, b.commands.items) |p, q| switch (p) {
        .polyline => |l| for (l.xs, q.polyline.xs) |x, y| try testing.expectApproxEqAbs(2 * x, y, 2.5),
        .text => |t| try testing.expectApproxEqAbs(2 * t.x, q.text.x, 2.5),
        else => {},
    };
}

/// The line of this color, which is cut off at the frame, goes from the bottom of the frame to its top.
fn expectFullHeight(scene_: scene.Scene, color: geom.Color) !void {
    var frame: [2]f32 = undefined;
    var found = false;
    for (scene_.commands.items) |c| if (c == .polyline) {
        const p = c.polyline;
        const extent = [2]f32{ std.mem.min(f32, p.ys), std.mem.max(f32, p.ys) };
        if (std.meta.eql(p.color, color)) {
            found = true;
            for (frame, extent) |edge, end| try testing.expectApproxEqAbs(edge, end, 20);
        } else if (p.join == .miter) frame = extent;
    };
    try testing.expect(found);
}

test "eps does not depend on dpi, and svg keeps its proportions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try testFont(gpa);
    const d: data.SeriesData = .{ .xs = &.{ 0, 3, 9.5 }, .ys = &.{ 1, 7, 88 } };
    var s = base;
    s.line_width = 1;
    s.marker = .circle;
    var plot: spec.Plot = .{ .grid = true, .output_type = .eps };
    const a = try layout.build(gpa, testing.io, &plot, &.{s}, &.{d}, f);
    for ([_]u32{ 24, 96, 1200, 12000 }) |dpi| {
        plot.dpi = dpi;
        const b = try layout.build(gpa, testing.io, &plot, &.{s}, &.{d}, f);
        try testing.expectEqual(a.width, b.width);
        for (a.commands.items, b.commands.items) |p, q| if (p == .polyline) {
            try testing.expectEqualSlices(f32, p.polyline.xs, q.polyline.xs);
            try testing.expectEqual(p.polyline.width, q.polyline.width);
        };
    }
    plot.output_type = .svg;
    for ([_]u32{ 24, 96, 1200 }) |dpi| {
        plot.dpi = dpi;
        const scale = @as(f32, @floatFromInt(dpi)) / 384;
        const b = try layout.build(gpa, testing.io, &plot, &.{s}, &.{d}, f);
        for (a.commands.items, b.commands.items) |p, q| switch (p) {
            .polyline => |l| try testing.expectApproxEqRel(l.width * scale, q.polyline.width, 1e-5),
            .markers => |m| try testing.expectApproxEqRel(m.size * scale, q.markers.size, 1e-5),
            .text => |t| try testing.expectApproxEqRel(t.runs[0].size * scale, q.text.runs[0].size, 1e-5),
            else => {},
        };
    }
    // Pages that are large, but have no pixels to keep in memory.
    plot.width = .fromInt(200);
    plot.height = .fromInt(100);
    plot.dpi = 384;
    plot.output_type = .eps;
    try expectSound(try layout.build(gpa, testing.io, &plot, &.{s}, &.{d}, f));
    plot.width = .fromInt(1000);
    try testing.expectError(error.Reported, layout.build(gpa, testing.io, &plot, &.{s}, &.{d}, f));
}

test "the automatic y range suits what the x range shows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try testFont(gpa);
    var s = base;
    s.color = .{ .r = 200, .g = 0, .b = 0 };
    var plot: spec.Plot = .{ .tics_out = true };
    plot.x.range = .{ .min = .{ .number = .fromInt(4) }, .max = .{ .number = .fromInt(6) } };
    // From 140 to 160, without a point in the range.
    const d: data.SeriesData = .{ .xs = &.{ 0, 10 }, .ys = &.{ 100, 200 } };
    try expectFullHeight(try layout.build(gpa, testing.io, &plot, &.{s}, &.{d}, f), s.color);
    // The same with the range turned around, and with one point in it.
    plot.x.range = .{ .min = .{ .number = .fromInt(6) }, .max = .{ .number = .fromInt(4) } };
    const e: data.SeriesData = .{ .xs = &.{ 0, 4.5, 10 }, .ys = &.{ 100, 145, 200 } };
    try expectFullHeight(try layout.build(gpa, testing.io, &plot, &.{s}, &.{e}, f), s.color);
    // The line gets there between two parts that threads look at on their own.
    const long = try gpa.alloc(f64, draw_series.part_len + 1);
    const high = try gpa.alloc(f64, long.len);
    @memset(long, 0);
    @memset(high, 100);
    long[long.len - 1] = 10;
    high[long.len - 1] = 200;
    try expectFullHeight(try layout.build(gpa, testing.io, &plot, &.{s}, &.{.{ .xs = long, .ys = high }}, f), s.color);
    // A gap on one side.
    const gap: data.SeriesData = .{ .xs = &.{ 0, 5, 5.1, 10 }, .ys = &.{ nan, 5, 5.5, 5.5 } };
    _ = try layout.build(gpa, testing.io, &plot, &.{s}, &.{gap}, f);

    // The box at 3 is 7 high and ends at 3.5. Its center is not in the range.
    s.style = .boxes;
    plot.x.range = .{ .min = .{ .number = try .init(31, 10) }, .max = .{ .number = try .init(34, 10) } };
    const boxes: data.SeriesData = .{ .xs = &.{ 1, 2, 3, 4, 5 }, .ys = &.{ 1, 50, 7, 60, 2 } };
    const scene_ = try layout.build(gpa, testing.io, &plot, &.{s}, &.{boxes}, f);
    var seen = false;
    for (scene_.commands.items) |c| if (c == .text) for (c.text.runs) |run| {
        try testing.expect(!std.mem.eql(u8, run.text, "60"));
        seen = seen or std.mem.eql(u8, run.text, "7") or std.mem.eql(u8, run.text, "8");
    };
    try testing.expect(seen);
}

test "a tall legend beside the plot clears the last tic label" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try testFont(gpa);
    var plot: spec.Plot = .{ .legend_position = .right };
    plot.names.use_default = false;
    var series: [18]spec.Series = @splat(base);
    for (&series, 0..) |*s, i| s.color = .{ .r = 200, .g = @intCast(i), .b = 0 };
    const all: [series.len]data.SeriesData = @splat(.{ .xs = &.{ 0, 100000 }, .ys = &.{ 1, 2 } });
    const scene_ = try layout.build(gpa, testing.io, &plot, &series, &all, f);
    var label_end: f32 = 0;
    var legend_start: f32 = std.math.inf(f32);
    for (scene_.commands.items) |c| switch (c) {
        .text => |t| for (t.runs) |run| {
            if (std.mem.eql(u8, run.text, "100000")) label_end = t.x + run.dx + run.width;
        },
        // The samples of the legend come after the series.
        .polyline => |p| if (std.meta.eql(p.color, series[17].color)) {
            legend_start = std.mem.min(f32, p.xs);
        },
        else => {},
    };
    try testing.expect(label_end > 0 and legend_start < 2304);
    try testing.expect(legend_start > label_end + 20);
}

test "bad sizes are errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f = try testFont(gpa);
    const sizes = [_]Rational{ .fromInt(0), .fromInt(-3), .fromInt(1000), .fromInt(std.math.maxInt(i64)) };
    for (sizes) |w| {
        const plot: spec.Plot = .{ .width = w };
        try testing.expectError(error.Reported, layout.build(gpa, testing.io, &plot, &.{}, &.{}, f));
    }
    for ([_]u32{ 0, std.math.maxInt(u32) }) |dpi| {
        const plot: spec.Plot = .{ .dpi = dpi };
        try testing.expectError(error.Reported, layout.build(gpa, testing.io, &plot, &.{}, &.{}, f));
    }
}

test "random plots give sound scenes" {
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    const names = [_][]const u8{ "", "A", "a long name that goes on and on and on until it has to wrap somewhere", "x_{1}^2", "two\nlines", "\\" };
    for (0..600) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const f = try testFont(gpa);
        const pick = struct {
            fn name(q: std.Random) ?[]const u8 {
                return if (q.boolean()) null else names[q.uintLessThan(usize, names.len)];
            }
            fn rational(q: std.Random) Rational {
                return switch (q.uintLessThan(u8, 8)) {
                    0 => .{ .num = std.math.maxInt(i64), .den = 1 },
                    1 => .{ .num = -7, .den = std.math.maxInt(i64) },
                    2 => .fromInt(0),
                    else => .{ .num = q.intRangeAtMost(i64, -50, 200), .den = q.intRangeAtMost(i64, 1, 9) },
                };
            }
            fn coordinate(q: std.Random) ?spec.Coordinate {
                return switch (q.uintLessThan(u8, 6)) {
                    0 => .{ .number = rational(q) },
                    1 => .{ .time = q.int(i64) },
                    2 => .{ .time = q.intRangeAtMost(i64, 0, 2_000_000_000) },
                    else => null,
                };
            }
        };
        var plot: spec.Plot = .{
            .title = pick.name(r),
            .grid = r.boolean(),
            .tics_out = r.boolean(),
            .time_axis = r.uintLessThan(u8, 3) == 0,
            .legend_position = r.enumValue(spec.LegendPosition),
            .font_size = if (r.uintLessThan(u8, 10) == 0) r.int(u32) else 10,
            .dpi = 100,
            .output_type = r.enumValue(spec.OutputType),
        };
        if (r.boolean()) plot.legend = r.boolean();
        if (r.boolean()) plot.legend_cols = r.uintLessThan(u32, 5);
        if (r.boolean()) plot.legend_rows = r.uintLessThan(u32, 5);
        if (r.uintLessThan(u8, 5) == 0) plot.lmargin = pick.rational(r);
        if (r.uintLessThan(u8, 5) == 0) plot.rmargin = pick.rational(r);
        if (r.uintLessThan(u8, 5) == 0) {
            plot.width = .{ .num = r.intRangeAtMost(i64, 1, 200), .den = 100 };
            plot.height = .{ .num = r.intRangeAtMost(i64, 1, 200), .den = 100 };
        }
        for ([_]*spec.Axis{ &plot.x, &plot.y, &plot.x2, &plot.y2 }) |a| {
            a.label = pick.name(r);
            a.range = .{ .min = pick.coordinate(r), .max = pick.coordinate(r) };
            if (r.uintLessThan(u8, 4) == 0) {
                a.tic_step = pick.rational(r);
                if (r.boolean()) {
                    a.tic_min = pick.rational(r);
                    a.tic_max = pick.rational(r);
                    for (0..r.uintLessThan(usize, 4)) |_| try a.tic_labels.add(gpa, names[r.uintLessThan(usize, names.len)]);
                }
            }
            for (0..r.uintLessThan(usize, 3)) |_| try a.extra_tics.append(gpa, .{ .at = pick.rational(r), .label = pick.name(r) });
        }
        for (0..r.uintLessThan(usize, 3)) |_| {
            try plot.arrows.append(gpa, .{ .x1 = pick.rational(r), .y1 = pick.rational(r), .x2 = pick.rational(r), .y2 = pick.rational(r) });
            try plot.highlights.append(gpa, .{
                .axis = if (r.boolean()) .x else .y,
                .low = pick.coordinate(r) orelse .{ .time = 5 },
                .high = pick.coordinate(r) orelse .{ .time = 50 },
            });
            try plot.text_labels.append(gpa, .{
                .text = names[r.uintLessThan(usize, names.len)],
                .x = .{ .number = pick.rational(r) },
                .y = .{ .number = pick.rational(r) },
                .anchor = if (r.boolean()) r.enumValue(spec.Anchor) else null,
            });
        }
        const count = r.uintLessThan(usize, 5);
        const series = try gpa.alloc(spec.Series, count);
        const all = try gpa.alloc(data.SeriesData, count);
        for (series, all) |*s, *d| {
            s.* = base;
            s.name = names[r.uintLessThan(usize, names.len)];
            s.style = r.enumValue(spec.Style);
            s.marker = r.enumValue(spec.Marker);
            s.y_side = r.enumValue(spec.YAxis);
            s.line_width = if (r.uintLessThan(u8, 20) == 0) r.int(u32) else r.uintLessThan(u32, 8);
            if (r.boolean()) s.dash = .{ .pattern = "-. _x" };
            if (r.boolean()) s.bin_size = pick.rational(r);
            const n = r.uintLessThan(usize, 60);
            const xs = try gpa.alloc(f64, n);
            const ys = try gpa.alloc(f64, n);
            const scale = std.math.pow(f64, 10, @floatFromInt(r.intRangeAtMost(i32, -308, 308)));
            const tame = r.boolean();
            for (xs, ys) |*x, *y| {
                x.* = r.float(f64) * 100 * (if (tame) 1 else scale);
                y.* = r.floatNorm(f64) * (if (tame) 30 else scale);
                if (r.uintLessThan(u8, 15) == 0) y.* = nan;
                if (r.uintLessThan(u8, 30) == 0) x.* = -std.math.inf(f64);
            }
            d.* = .{ .xs = xs, .ys = ys };
        }
        const s = layout.build(gpa, testing.io, &plot, series, all, f) catch |e| {
            try testing.expectEqual(error.Reported, e);
            continue;
        };
        try expectSound(s);
    }
}
