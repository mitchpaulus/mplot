//! Whole pixel geometry shared by the files of the rasterizer.
const std = @import("std");

/// Largest width and height of an image.
pub const max_dimension = 65536;

/// Rectangle in whole pixels.
pub const Box = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub fn isEmpty(b: Box) bool {
        return b.x0 >= b.x1 or b.y0 >= b.y1;
    }
    pub fn intersect(a: Box, b: Box) Box {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }
};

/// Float to int for pixel positions. Out of range values saturate, NaN gives 0.
fn toInt(x: f64) i32 {
    const limit = 1 << 28;
    if (std.math.isNan(x)) return 0;
    return @trunc(std.math.clamp(x, -limit, limit));
}
pub fn round(x: f64) i32 {
    return toInt(@floor(x + 0.5));
}
pub fn floor(x: f64) i32 {
    return toInt(@floor(x));
}
pub fn ceil(x: f64) i32 {
    return toInt(@ceil(x));
}
pub fn toByte(x: f32) u8 {
    return @trunc(std.math.clamp(x, 0, 1) * 255 + 0.5);
}
/// Length of the pixel `i..i + 1` inside `a..b`.
pub fn overlap(i: i32, a: f32, b: f32) f32 {
    const p: f32 = @floatFromInt(i);
    return @max(0, @min(b, p + 1) - @max(a, p));
}

/// Walks the runs of set bits in a mask of chunks.
pub const Runs = struct {
    mask: u64,

    pub const Run = struct { first: usize, end: usize };

    pub fn next(r: *Runs) ?Run {
        if (r.mask == 0) return null;
        const first = @ctz(r.mask);
        const count = @ctz(~(r.mask >> @intCast(first)));
        const end: usize = @as(usize, first) + count;
        r.mask = if (end >= 64) 0 else r.mask & (@as(u64, std.math.maxInt(u64)) << @intCast(end));
        return .{ .first = first, .end = end };
    }
};

test Runs {
    var r: Runs = .{ .mask = 0xF000000000000105 };
    try std.testing.expectEqual(Runs.Run{ .first = 0, .end = 1 }, r.next());
    try std.testing.expectEqual(Runs.Run{ .first = 2, .end = 3 }, r.next());
    try std.testing.expectEqual(Runs.Run{ .first = 8, .end = 9 }, r.next());
    try std.testing.expectEqual(Runs.Run{ .first = 60, .end = 64 }, r.next());
    try std.testing.expectEqual(null, r.next());
    r.mask = std.math.maxInt(u64);
    try std.testing.expectEqual(Runs.Run{ .first = 0, .end = 64 }, r.next());
}
