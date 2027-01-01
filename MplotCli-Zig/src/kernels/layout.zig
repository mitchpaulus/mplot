//! Loops over whole data arrays for layout: finding the extent of a series and mapping it to pixels.
//! Plain pointers and lengths, no allocation, no errors. Every vector width gives the same result.
const std = @import("std");

const lanes = std.simd.suggestVectorLength(f64) orelse 1;
const V = @Vector(lanes, f64);
const F = @Vector(lanes, f32);
const M = @Vector(lanes, bool);
const inf = std.math.inf(f64);

/// Smallest and largest values. `x_min > x_max` when there were no points.
pub const Extent = extern struct {
    x_min: f64 = inf,
    x_max: f64 = -inf,
    y_min: f64 = inf,
    y_max: f64 = -inf,

    pub fn empty(e: Extent) bool {
        return !(e.x_min <= e.x_max);
    }
    pub fn merge(a: Extent, b: Extent) Extent {
        return .{
            .x_min = @min(a.x_min, b.x_min),
            .x_max = @max(a.x_max, b.x_max),
            .y_min = @min(a.y_min, b.y_min),
            .y_max = @max(a.y_max, b.y_max),
        };
    }
};

/// Data to pixels: `px = p0 + (clamp(v, lo, hi) - v0) * scale`.
pub const Map = extern struct {
    v0: f64,
    scale: f64,
    p0: f64,
    /// Values outside are moved to the nearest bound, or dropped by `transformInside`.
    lo: f64,
    hi: f64,
};

inline fn both(a: M, b: M) M {
    return @select(bool, a, b, @as(M, @splat(false)));
}

inline fn lesser(a: V, b: V) V {
    return @select(f64, a < b, a, b);
}

inline fn greater(a: V, b: V) V {
    return @select(f64, a > b, a, b);
}

/// Extent of the points whose coordinates are both finite and whose x is in `[x_lo, x_hi]`.
pub fn extent(xs: [*]const f64, ys: [*]const f64, len: usize, x_lo: f64, x_hi: f64, out: *Extent) void {
    const top: V = @splat(inf);
    const bottom: V = @splat(-inf);
    const zero: V = @splat(0);
    // Two accumulators per bound keep the loop from waiting on the latency of one compare.
    var x_min: [2]V = .{ top, top };
    var x_max: [2]V = .{ bottom, bottom };
    var y_min: [2]V = .{ top, top };
    var y_max: [2]V = .{ bottom, bottom };

    var i: usize = 0;
    while (i + 2 * lanes <= len) : (i += 2 * lanes) {
        inline for (0..2) |u| {
            const x: V = xs[i + u * lanes ..][0..lanes].*;
            const y: V = ys[i + u * lanes ..][0..lanes].*;
            // v - v is zero for finite values and NaN for the others.
            const finite = both(x - x == zero, y - y == zero);
            const ok = both(finite, both(x >= @as(V, @splat(x_lo)), x <= @as(V, @splat(x_hi))));
            x_min[u] = lesser(@select(f64, ok, x, top), x_min[u]);
            x_max[u] = greater(@select(f64, ok, x, bottom), x_max[u]);
            y_min[u] = lesser(@select(f64, ok, y, top), y_min[u]);
            y_max[u] = greater(@select(f64, ok, y, bottom), y_max[u]);
        }
    }
    var e: Extent = .{
        .x_min = @reduce(.Min, lesser(x_min[0], x_min[1])),
        .x_max = @reduce(.Max, greater(x_max[0], x_max[1])),
        .y_min = @reduce(.Min, lesser(y_min[0], y_min[1])),
        .y_max = @reduce(.Max, greater(y_max[0], y_max[1])),
    };
    while (i < len) : (i += 1) {
        const x = xs[i];
        const y = ys[i];
        if (!(x - x == 0 and y - y == 0 and x >= x_lo and x <= x_hi)) continue;
        e = e.merge(.{ .x_min = x, .x_max = x, .y_min = y, .y_max = y });
    }
    out.* = e;
}

/// Maps points to pixels. Values beyond a map's bounds are clamped. A point with a coordinate that is not
/// finite gets a NaN y and x = 0.
pub fn transform(xs: [*]const f64, ys: [*]const f64, len: usize, mx: *const Map, my: *const Map, out_x: [*]f32, out_y: [*]f32) void {
    run(false, xs, ys, len, mx, my, out_x, out_y);
}

/// As `transform`, but a point outside either map's bounds also gets a NaN y.
pub fn transformInside(xs: [*]const f64, ys: [*]const f64, len: usize, mx: *const Map, my: *const Map, out_x: [*]f32, out_y: [*]f32) void {
    run(true, xs, ys, len, mx, my, out_x, out_y);
}

inline fn run(comptime drop: bool, xs: [*]const f64, ys: [*]const f64, len: usize, mx: *const Map, my: *const Map, out_x: [*]f32, out_y: [*]f32) void {
    const mxv = mx.*;
    const myv = my.*;
    const zero: V = @splat(0);
    const nan: V = @splat(std.math.nan(f64));
    var i: usize = 0;
    while (i + lanes <= len) : (i += lanes) {
        const x: V = xs[i..][0..lanes].*;
        const y: V = ys[i..][0..lanes].*;
        const cx = clampV(x, mxv);
        const cy = clampV(y, myv);
        var ok = both(x - x == zero, y - y == zero);
        if (drop) ok = both(ok, both(cx == x, cy == y));
        const px = (cx - @as(V, @splat(mxv.v0))) * @as(V, @splat(mxv.scale)) + @as(V, @splat(mxv.p0));
        const py = (cy - @as(V, @splat(myv.v0))) * @as(V, @splat(myv.scale)) + @as(V, @splat(myv.p0));
        out_x[i..][0..lanes].* = @as(F, @floatCast(@select(f64, ok, px, zero)));
        out_y[i..][0..lanes].* = @as(F, @floatCast(@select(f64, ok, py, nan)));
    }
    while (i < len) : (i += 1) {
        const x = xs[i];
        const y = ys[i];
        const cx = clamp1(x, mxv);
        const cy = clamp1(y, myv);
        var ok = x - x == 0 and y - y == 0;
        if (drop) ok = ok and cx == x and cy == y;
        out_x[i] = if (ok) @floatCast((cx - mxv.v0) * mxv.scale + mxv.p0) else 0;
        out_y[i] = if (ok) @floatCast((cy - myv.v0) * myv.scale + myv.p0) else std.math.nan(f32);
    }
}

inline fn clampV(v: V, m: Map) V {
    const lo: V = @splat(m.lo);
    const hi: V = @splat(m.hi);
    const a = @select(f64, v < lo, lo, v);
    return @select(f64, a > hi, hi, a);
}

inline fn clamp1(v: f64, m: Map) f64 {
    const a = if (v < m.lo) m.lo else v;
    return if (a > m.hi) m.hi else a;
}

/// Smallest positive difference between neighbors, or infinity. Sets `sorted` to whether the values never decrease.
pub fn smallestGap(xs: [*]const f64, len: usize, sorted: *bool) f64 {
    var gap: V = @splat(inf);
    var falls: M = @splat(false);
    const zero: V = @splat(0);
    var i: usize = 1;
    while (i + lanes <= len) : (i += lanes) {
        const d = @as(V, xs[i..][0..lanes].*) - @as(V, xs[i - 1 ..][0..lanes].*);
        gap = lesser(@select(f64, d > zero, d, @as(V, @splat(inf))), gap);
        falls = @select(bool, d < zero, @as(M, @splat(true)), falls);
    }
    var g = @reduce(.Min, gap);
    var s = !@reduce(.Or, falls);
    while (i < len) : (i += 1) {
        const d = xs[i] - xs[i - 1];
        if (d > 0) g = @min(g, d);
        if (d < 0) s = false;
    }
    sorted.* = s;
    return g;
}

test extent {
    const nan = std.math.nan(f64);
    const xs = [_]f64{ 5, 1, 2, 3, nan, 9, 4, 100, inf, 7, 8 };
    const ys = [_]f64{ 1, -7, nan, 4, 50, inf, 6, 99, 70, -2, 3 };
    for (0..xs.len + 1) |n| {
        var want: Extent = .{};
        for (xs[0..n], ys[0..n]) |x, y| {
            if (!std.math.isFinite(x) or !std.math.isFinite(y) or x < 0 or x > 50) continue;
            want = want.merge(.{ .x_min = x, .x_max = x, .y_min = y, .y_max = y });
        }
        var got: Extent = undefined;
        extent(&xs, &ys, n, 0, 50, &got);
        try std.testing.expectEqual(want, got);
    }
}

test transform {
    const nan = std.math.nan(f64);
    const xs = [_]f64{ 0, 1, nan, 3, 4, 50, 2 };
    const ys = [_]f64{ 10, 20, 30, nan, inf, 15, -5 };
    const mx: Map = .{ .v0 = 0, .scale = 10, .p0 = 100, .lo = 0, .hi = 10 };
    const my: Map = .{ .v0 = 0, .scale = -1, .p0 = 500, .lo = 0, .hi = 100 };
    var px: [7]f32 = undefined;
    var py: [7]f32 = undefined;
    transform(&xs, &ys, 7, &mx, &my, &px, &py);
    try std.testing.expectEqualSlices(f32, &.{ 100, 110, 0, 0, 0, 200, 120 }, &px);
    try std.testing.expectEqual(490, py[0]);
    try std.testing.expectEqual(480, py[1]);
    for (py[2..5]) |p| try std.testing.expect(std.math.isNan(p));
    try std.testing.expectEqual(485, py[5]);
    try std.testing.expectEqual(500, py[6]);
    transformInside(&xs, &ys, 7, &mx, &my, &px, &py);
    try std.testing.expectEqual(480, py[1]);
    for (py[2..]) |p| try std.testing.expect(std.math.isNan(p));
}

test smallestGap {
    var sorted = false;
    try std.testing.expectEqual(0.5, smallestGap(&[_]f64{ 1, 2, 4, 4.5, 9, 10 }, 6, &sorted));
    try std.testing.expect(sorted);
    try std.testing.expectEqual(1, smallestGap(&[_]f64{ 1, 2, 4, 3, 4 }, 5, &sorted));
    try std.testing.expect(!sorted);
    try std.testing.expectEqual(inf, smallestGap(&[_]f64{1}, 1, &sorted));
    try std.testing.expectEqual(inf, smallestGap(&[_]f64{}, 0, &sorted));
}
