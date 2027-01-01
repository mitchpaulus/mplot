//! Reduction of dense polylines. A line with many points per pixel column looks the same when each
//! column keeps only the points that decide which pixels it covers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const kernel = @import("kernels/simplify.zig");
const hot = @import("kernels.zig");

pub const Line = struct { xs: []const f32, ys: []const f32 };

/// Lines shorter than this cost next to nothing to draw as they are.
const min_len = 256;

/// For every run of neighboring points in the same column, keeps the first, lowest, highest and last
/// in their original order. Segments between columns are untouched, so x may go back and forth.
/// A stretch of points that are not finite becomes one NaN break, or nothing at the start.
/// Returns the input itself, without copying, when it is short or would not shrink to half its size.
pub fn polyline(gpa: Allocator, xs: []const f32, ys: []const f32, column_width: f32) Allocator.Error!Line {
    const len = @min(xs.len, ys.len);
    const same: Line = .{ .xs = xs[0..len], .ys = ys[0..len] };
    if (len < min_len or !std.math.isNormal(column_width) or column_width < 0) return same;

    const capacity = len / 2;
    const out_xs = try gpa.alloc(f32, capacity);
    const out_ys = gpa.alloc(f32, capacity) catch |err| {
        gpa.free(out_xs);
        return err;
    };
    const n = hot.get().reduce(xs.ptr, ys.ptr, len, column_width, out_xs.ptr, out_ys.ptr, capacity);
    if (n == kernel.overflow) {
        gpa.free(out_ys);
        gpa.free(out_xs);
        return same;
    }
    return .{ .xs = out_xs[0..n], .ys = out_ys[0..n] };
}

/// Like `polyline`, but writes the points to `out_xs` and `out_ys`, which have room for all of them. Returns how many
/// there are.
pub fn into(out_xs: []f32, out_ys: []f32, xs: []const f32, ys: []const f32, column_width: f32) usize {
    if (xs.len >= min_len) {
        const n = hot.get().reduce(xs.ptr, ys.ptr, xs.len, column_width, out_xs.ptr, out_ys.ptr, xs.len / 2);
        if (n != kernel.overflow) return n;
    }
    @memcpy(out_xs[0..xs.len], xs);
    @memcpy(out_ys[0..ys.len], ys);
    return xs.len;
}

const testing = std.testing;

/// Straightforward version of the same rule, to compare with.
fn reference(gpa: Allocator, xs: []const f32, ys: []const f32, width: f32) !Line {
    var out_x: std.ArrayList(f32) = .empty;
    var out_y: std.ArrayList(f32) = .empty;
    var i: usize = 0;
    while (i < xs.len) {
        if (!std.math.isFinite(xs[i]) or !std.math.isFinite(ys[i])) {
            while (i < xs.len and !(std.math.isFinite(xs[i]) and std.math.isFinite(ys[i]))) i += 1;
            if (out_x.items.len == 0) continue;
            try out_x.append(gpa, out_x.items[out_x.items.len - 1]);
            try out_y.append(gpa, std.math.nan(f32));
            continue;
        }
        const column = @floor(xs[i] / width);
        var end = i + 1;
        var lo = i;
        var hi = i;
        while (end < xs.len and xs[end] >= column * width and xs[end] < (column + 1) * width and std.math.isFinite(ys[end])) : (end += 1) {
            if (ys[end] < ys[lo]) lo = end;
            if (ys[end] > ys[hi]) hi = end;
        }
        for (i..end) |k| {
            if (k == i or k == lo or k == hi or k == end - 1) {
                try out_x.append(gpa, xs[k]);
                try out_y.append(gpa, ys[k]);
            }
        }
        i = end;
    }
    return .{ .xs = out_x.items, .ys = out_y.items };
}

fn expectSame(a: Line, b: Line) !void {
    try testing.expectEqualSlices(u32, @ptrCast(a.xs), @ptrCast(b.xs));
    try testing.expectEqual(a.ys.len, b.ys.len);
    for (a.ys, b.ys) |p, q| try testing.expect(p == q or (std.math.isNan(p) and std.math.isNan(q)));
}

test "matches the plain version of the rule on many kinds of input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    const specials = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 3e38, -3e38, 0, -0.0, 1e-40 };
    for (0..300) |round| {
        const len = random.intRangeAtMost(usize, min_len, 3000);
        const xs = try gpa.alloc(f32, len);
        const ys = try gpa.alloc(f32, len);
        const step = @as(f32, 0.002) * @as(f32, @floatFromInt(1 + round % 40));
        var x: f32 = -5;
        for (xs, ys) |*px, *py| {
            x += if (round % 3 == 0) step * (random.float(f32) * 3 - 1) else step;
            px.* = x;
            py.* = @round(random.float(f32) * 20);
            if (round % 5 == 0 and random.uintLessThan(u32, 30) == 0) py.* = specials[random.uintLessThan(usize, specials.len)];
            if (round % 7 == 0 and random.uintLessThan(u32, 30) == 0) px.* = specials[random.uintLessThan(usize, specials.len)];
        }
        const width: f32 = if (round % 2 == 0) 1 else 0.3;
        const got = try polyline(gpa, xs, ys, width);
        const want = try reference(gpa, xs, ys, width);
        if (got.xs.ptr == xs.ptr) {
            try testing.expect(want.xs.len + 4 > len / 2);
        } else try expectSame(want, got);
    }
}

test "returns short, sparse and odd input as it is" {
    const gpa = testing.allocator;
    var xs: [1000]f32 = undefined;
    var ys: [1000]f32 = undefined;
    for (&xs, &ys, 0..) |*x, *y, i| {
        x.* = @floatFromInt(i);
        y.* = @floatFromInt(i % 7);
    }
    for ([_]Line{
        try polyline(gpa, &.{}, &.{}, 1),
        try polyline(gpa, xs[0..1], ys[0..1], 1),
        try polyline(gpa, xs[0..255], ys[0..255], 100),
        try polyline(gpa, &xs, &ys, 1),
        try polyline(gpa, &xs, &ys, 0),
        try polyline(gpa, &xs, &ys, -1),
        try polyline(gpa, &xs, &ys, std.math.nan(f32)),
        try polyline(gpa, &xs, &ys, std.math.inf(f32)),
    }, [_]usize{ 0, 1, 255, 1000, 1000, 1000, 1000, 1000 }) |line, len| {
        try testing.expectEqual(len, line.xs.len);
        if (len > 0) try testing.expectEqual(&xs[0], &line.xs[0]);
    }
}

test "a dense column keeps four points and breaks stay" {
    const gpa = testing.allocator;
    var xs: [600]f32 = @splat(10.5);
    var ys: [600]f32 = @splat(3);
    ys[100] = 9;
    ys[200] = -4;
    ys[599] = 5;
    const a = try polyline(gpa, &xs, &ys, 1);
    defer gpa.free(@constCast(a.xs).ptr[0..300]);
    defer gpa.free(@constCast(a.ys).ptr[0..300]);
    try testing.expectEqualSlices(f32, &.{ 3, 9, -4, 5 }, a.ys);

    ys[300] = std.math.nan(f32);
    ys[301] = std.math.nan(f32);
    const b = try polyline(gpa, &xs, &ys, 1);
    defer gpa.free(@constCast(b.xs).ptr[0..300]);
    defer gpa.free(@constCast(b.ys).ptr[0..300]);
    try testing.expectEqual(7, b.ys.len);
    try testing.expect(std.math.isNan(b.ys[4]));
    try testing.expectEqualSlices(f32, &.{ 3, 9, -4, 3 }, b.ys[0..4]);
    try testing.expectEqualSlices(f32, &.{ 3, 5 }, b.ys[5..]);
}
