//! Scan over point arrays for the svg and eps writers.
const std = @import("std");

const lanes = std.simd.suggestVectorLength(f32) orelse 1;
const V = @Vector(lanes, f32);
const largest = std.math.floatMax(f32);

/// Smallest and largest coordinates of the points whose x and y are both finite.
/// Without such a point x0 > x1.
pub const Bounds = extern struct { x0: f32, y0: f32, x1: f32, y1: f32 };

pub fn bounds(noalias xs: [*]const f32, noalias ys: [*]const f32, len: usize) Bounds {
    var b: Bounds = .{ .x0 = largest, .y0 = largest, .x1 = -largest, .y1 = -largest };
    var i: usize = 0;
    if (lanes > 1 and len >= lanes) {
        const high: V = @splat(largest);
        const low = -high;
        var x0 = high;
        var y0 = high;
        var x1 = low;
        var y1 = low;
        while (len - i >= lanes) : (i += lanes) {
            const x: V = xs[i..][0..lanes].*;
            const y: V = ys[i..][0..lanes].*;
            // Zero where both are finite, NaN elsewhere. A comparison with NaN keeps the old value.
            const gate = (x - x) + (y - y);
            const gx = x + gate;
            const gy = y + gate;
            x0 = @select(f32, gx < x0, gx, x0);
            y0 = @select(f32, gy < y0, gy, y0);
            x1 = @select(f32, gx > x1, gx, x1);
            y1 = @select(f32, gy > y1, gy, y1);
        }
        b = .{ .x0 = @reduce(.Min, x0), .y0 = @reduce(.Min, y0), .x1 = @reduce(.Max, x1), .y1 = @reduce(.Max, y1) };
    }
    while (i < len) : (i += 1) {
        const x = xs[i];
        const y = ys[i];
        if (!(@abs(x) <= largest and @abs(y) <= largest)) continue;
        b.x0 = @min(b.x0, x);
        b.y0 = @min(b.y0, y);
        b.x1 = @max(b.x1, x);
        b.y1 = @max(b.y1, y);
    }
    return b;
}

test bounds {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const xs = [_]f32{ 1, 2, -900, 4, 5, 900, 7, 8, -3, 10, 11 };
    const ys = [_]f32{ 1, 2, nan, 4, -5, inf, 7, 8, 3, 50, -inf };
    try std.testing.expectEqual(Bounds{ .x0 = -3, .y0 = -5, .x1 = 10, .y1 = 50 }, bounds(&xs, &ys, xs.len));
    try std.testing.expectEqual(Bounds{ .x0 = 1, .y0 = 1, .x1 = 2, .y1 = 2 }, bounds(&xs, &ys, 3));
    const none = bounds(&xs, &ys, 0);
    try std.testing.expect(none.x0 > none.x1);
}
