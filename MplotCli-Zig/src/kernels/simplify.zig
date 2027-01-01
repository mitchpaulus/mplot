//! Inner loop of simplify.zig.
const std = @import("std");

const lanes = std.simd.suggestVectorLength(f32) orelse 1;
const V = @Vector(lanes, f32);
const Mask = @Int(.unsigned, lanes);
const largest = std.math.floatMax(f32);

/// Returned when the result does not fit in `capacity` points.
pub const overflow = std.math.maxInt(usize);

/// Keeps the first, lowest, highest and last point, in their original order, of every run of
/// neighboring points that lie in the same column. Column k covers k * width <= x < (k + 1) * width.
/// A stretch of points that are not finite becomes one point with a NaN y and the x before it,
/// or nothing at the start.
/// The outputs must not overlap the inputs. Returns the number of points written, or `overflow`.
pub fn reduce(
    noalias xs: [*]const f32,
    noalias ys: [*]const f32,
    len: usize,
    width: f32,
    noalias out_xs: [*]f32,
    noalias out_ys: [*]f32,
    capacity: usize,
) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < len) {
        // The most a run can add is four points.
        if (capacity - n < 4) return overflow;
        if (!finite(xs[i], ys[i])) {
            i += 1;
            while (i < len and !finite(xs[i], ys[i])) i += 1;
            if (n == 0) continue;
            out_xs[n] = out_xs[n - 1];
            out_ys[n] = std.math.nan(f32);
            n += 1;
            continue;
        }
        const column = @floor(xs[i] / width);
        const run = scanRun(xs, ys, i, len, column * width, (column + 1) * width);
        const a = @min(run.lowest, run.highest);
        const b = @max(run.lowest, run.highest);
        const last = run.end - 1;
        out_xs[n] = xs[i];
        out_ys[n] = ys[i];
        n += 1;
        if (a != i and a != last) {
            out_xs[n] = xs[a];
            out_ys[n] = ys[a];
            n += 1;
        }
        if (b != a and b != i and b != last) {
            out_xs[n] = xs[b];
            out_ys[n] = ys[b];
            n += 1;
        }
        if (last != i) {
            out_xs[n] = xs[last];
            out_ys[n] = ys[last];
            n += 1;
        }
        i = run.end;
    }
    return n;
}

inline fn finite(x: f32, y: f32) bool {
    return @abs(x) <= largest and @abs(y) <= largest;
}

const Run = struct { end: usize, lowest: usize, highest: usize };

/// Finds where the run that starts at `start` ends, and its first lowest and first highest point.
/// The run always holds at least the point at `start`, whatever rounding did to the bounds.
inline fn scanRun(noalias xs: [*]const f32, noalias ys: [*]const f32, start: usize, len: usize, low: f32, high: f32) Run {
    var i = start + 1;
    var lowest = ys[start];
    var highest = ys[start];
    if (lanes > 1) {
        const low_v: V = @splat(low);
        const high_v: V = @splat(high);
        const largest_v: V = @splat(largest);
        var min_v: V = @splat(lowest);
        var max_v: V = @splat(highest);
        while (len - i >= lanes) {
            const x: V = xs[i..][0..lanes].*;
            const y: V = ys[i..][0..lanes].*;
            const outside = mask(x < low_v) | mask(x >= high_v) | mask(x != x) | ~mask(@abs(y) <= largest_v);
            if (outside != 0) break;
            min_v = @select(f32, y < min_v, y, min_v);
            max_v = @select(f32, y > max_v, y, max_v);
            i += lanes;
        }
        lowest = @reduce(.Min, min_v);
        highest = @reduce(.Max, max_v);
    }
    while (i < len and xs[i] >= low and xs[i] < high and @abs(ys[i]) <= largest) : (i += 1) {
        lowest = @min(lowest, ys[i]);
        highest = @max(highest, ys[i]);
    }
    return .{
        .end = i,
        .lowest = indexOf(ys, start, i, lowest),
        .highest = indexOf(ys, start, i, highest),
    };
}

inline fn mask(v: @Vector(lanes, bool)) Mask {
    return @bitCast(v);
}

/// First index in [start, end) that holds `value`, which is there.
inline fn indexOf(noalias ys: [*]const f32, start: usize, end: usize, value: f32) usize {
    var i = start;
    if (lanes > 1) {
        const value_v: V = @splat(value);
        while (end - i >= lanes) : (i += lanes) {
            const hits = mask(@as(V, ys[i..][0..lanes].*) == value_v);
            if (hits != 0) return i + @ctz(hits);
        }
    }
    while (i + 1 < end and ys[i] != value) i += 1;
    return i;
}
