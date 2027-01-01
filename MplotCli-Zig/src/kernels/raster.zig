//! Inner loops of the rasterizer: whole loops over buffers, no allocation and no errors.
//! Results do not depend on the vector width, so every CPU level draws the same pixels.
//!
//! Coverage is one byte per pixel, 0 to 255. Shapes of one command are combined with `max`, so overlaps
//! neither darken nor cancel. Coverage rows have `pad` writable bytes on both sides because vector
//! stores are not trimmed at the clip edges; the blend step reads only the pixels inside the clip.
const std = @import("std");

/// Writable bytes needed before and after each coverage row, and after each sprite row.
pub const pad = 64;

/// Coordinates at or beyond this go through a clipping path in double precision.
pub const coordinate_limit: f32 = 65536;

/// Coverage steps used for blending. 32 steps of 3% cannot be told from 255 by eye, keep the number of
/// distinct colors small enough for a palette, and compress better.
pub const levels = 32;

/// Blending step of a coverage byte, 0 to `levels`.
pub inline fn level(coverage: u8) u32 {
    return (@as(u32, coverage) + 4) >> 3;
}

/// Half width from which rows are checked for being fully covered.
const wide = 16;

/// The coverage of a band of rows, and the clip in whole pixels. The clip rows lie inside the band.
pub const Window = extern struct {
    /// Pixel (0, band_y).
    coverage: [*]u8,
    stride: usize,
    band_y: i32,
    clip_x0: i32,
    clip_y0: i32,
    clip_x1: i32,
    clip_y1: i32,
    /// Written chunks per band row, one bit per `1 << chunk_shift` pixels.
    touched: [*]u64,
    chunk_shift: u32,
    /// For the line width being drawn. Only used by the stroke functions.
    profiles: *Profiles,
    /// A bit per row that is fully covered across the clip, kept for wide lines only. A band has at most 64 rows.
    full: *u64,

    inline fn row(w: *const Window, y: i32) usize {
        return @intCast(y - w.band_y);
    }

    inline fn touch(w: *const Window, r: usize, x0: i32, x1: i32) void {
        w.touched[r] |= chunks(x0, x1, w.chunk_shift);
    }
};

inline fn orMask(p: [*]u64, n: usize, mask: u64) void {
    const V = @Vector(2, u64);
    var i: usize = 0;
    while (i + 2 <= n) : (i += 2) p[i..][0..2].* = @as(V, p[i..][0..2].*) | @as(V, @splat(mask));
    if (i < n) p[i] |= mask;
}

/// The chunks that hold pixels x0 to x1 - 1, for 0 <= x0 < x1.
pub inline fn chunks(x0: i32, x1: i32, shift: u32) u64 {
    const first: u6 = @intCast(x0 >> @intCast(shift));
    const last: u6 = @intCast((x1 - 1) >> @intCast(shift));
    return (@as(u64, 2) << last) -% (@as(u64, 1) << first);
}

/// Half plane `nx * x + ny * y + c >= 0` that cuts the end of a line off square.
pub const Plane = extern struct {
    nx: f32,
    ny: f32,
    c: f32,

    pub const everything: Plane = .{ .nx = 0, .ny = 0, .c = 1e6 };
};

/// A segment near the end of a line.
pub const EndSegment = extern struct { x0: f32, y0: f32, x1: f32, y1: f32, start: Plane, end: Plane };

/// A line of usual width needs one or two vectors per row at this length.
const float_lanes = 8;
const Floats = @Vector(float_lanes, f32);
const Ints = @Vector(float_lanes, i32);
const iota: Floats = blk: {
    var v: [float_lanes]f32 = undefined;
    for (&v, 0..) |*e, i| e.* = @as(f32, @floatFromInt(i)) + 0.5;
    break :blk v;
};

inline fn splat(x: f32) Floats {
    return @splat(x);
}

/// Area of the unit pixel on one side of a straight edge, minus one half, as a function of the signed
/// distance from the pixel center to the edge. Exact for the edge direction it is made for.
const Edge = struct {
    inner: f32,
    outer: f32,
    slope: f32,
    bend: f32,

    inline fn init(ux: f32, uy: f32) Edge {
        const a = @max(@abs(ux), @abs(uy));
        const b = @min(@abs(ux), @abs(uy));
        return .{
            .inner = (a - b) * 0.5,
            .outer = (a + b) * 0.5,
            .slope = 1 / a,
            .bend = if (b > 1e-4) 1 / (2 * a * b) else 0,
        };
    }

    inline fn area(e: Edge, s: Floats) Floats {
        const u = @abs(s);
        const rest = @max(splat(e.outer) - u, splat(0));
        const v = @select(f32, u <= splat(e.inner), u * splat(e.slope), splat(0.5) - rest * rest * splat(e.bend));
        return @select(f32, s < splat(0), -v, v);
    }

    /// Coverage of a band of half width `hw` around the center line, at distance `d` from it.
    inline fn stroke(e: Edge, d: Floats, hw: f32, comptime thin: bool) Floats {
        if (thin) return e.area(d + splat(hw)) - e.area(d - splat(hw));
        return splat(0.5) + e.area(splat(hw) - d);
    }
};

inline fn store(p: [*]u8, coverage: Floats) void {
    const scaled: Ints = @trunc(coverage * splat(255) + splat(0.5));
    const bytes: @Vector(float_lanes, u8) = @intCast(@min(@max(scaled, @as(Ints, @splat(0))), @as(Ints, @splat(255))));
    const old: @Vector(float_lanes, u8) = p[0..float_lanes].*;
    p[0..float_lanes].* = @max(old, bytes);
}

/// Adds one segment with round ends. Coordinates are below `coordinate_limit`.
/// With `joined`, another segment starts at the second end and draws the round end there.
fn capsule(w: *const Window, x0: f32, y0: f32, x1: f32, y1: f32, hw: f32, planes: ?*const [2]Plane, joined: bool) void {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const length = @sqrt(dx * dx + dy * dy);
    if (!(length > 1e-6)) return;
    if (hw >= 0.7072)
        capsuleRows(w, x0, y0, x1, y1, dx / length, dy / length, length, hw, planes, joined, false)
    else
        capsuleRows(w, x0, y0, x1, y1, dx / length, dy / length, length, hw, planes, joined, true);
}

/// Whether the planes, if any, are at a right angle to the line, so that they only matter at its ends.
inline fn square(planes: ?*const [2]Plane, ux: f32, uy: f32) bool {
    const both = planes orelse return true;
    return @abs(both[0].nx * uy - both[0].ny * ux) < 1e-3 and @abs(both[1].nx * uy - both[1].ny * ux) < 1e-3;
}

inline fn capsuleRows(w: *const Window, x0: f32, y0: f32, x1: f32, y1: f32, ux: f32, uy: f32, length: f32, hw: f32, planes: ?*const [2]Plane, joined: bool, comptime thin: bool) void {
    const reach = hw + 0.7072;
    // Room around the second end: the whole round end, or just the corners of a square one.
    const end_x = if (joined) hw * @abs(uy) + 1 else reach;
    const end_y = if (joined) hw * @abs(ux) + 1 else reach;
    const top: f32 = @max(@min(y0 - reach, y1 - end_y), @as(f32, @floatFromInt(w.clip_y0)));
    const bottom: f32 = @min(@max(y0 + reach, y1 + end_y), @as(f32, @floatFromInt(w.clip_y1)));
    const left = @max(@min(x0 - reach, x1 - end_x), @as(f32, @floatFromInt(w.clip_x0)));
    const right = @min(@max(x0 + reach, x1 + end_x), @as(f32, @floatFromInt(w.clip_x1)));
    if (!(top < bottom and left < right)) return;

    const steep = @abs(uy) > 1e-3;
    const c: Capsule = .{
        .x0 = x0,
        .y0 = y0,
        .ux = ux,
        .uy = uy,
        .length = length,
        .hw = hw,
        .left = left,
        .right = right,
        .half_run = if (steep) reach / @abs(uy) else 0,
        .run = if (steep) ux / uy else 0,
        .planes = planes,
    };
    // Pixels with their center this far from the line are not covered at all, which leaves out most of the rows
    // next to an end.
    const clear = hw + 0.5 * (@abs(ux) + @abs(uy)) + 0.001;
    const y: i32 = @trunc(@max(@floor(top), @ceil(@min(y0, y1) - clear - 0.5)));
    const y_end: i32 = @trunc(@min(@ceil(bottom), @floor(@max(y0, y1) + clear - 0.5) + 1));
    if (y >= y_end) return;

    // Rows that cross the line away from both of its ends need no end handling.
    if (steep and @abs(c.run) <= 1 and Profiles.fits(c.half_run) and square(planes, ux, uy)) {
        // A plane that cuts an end reaches less than a pixel into the line.
        const cut: f32 = if (planes == null) 0 else 1;
        const margin = ((c.half_run + 1.5) * @abs(ux) + cut) * @abs(uy);
        const low = @max(@min(y0, y1) + margin - 0.5, @as(f32, @floatFromInt(y)));
        const high = @min(@max(y0, y1) - margin - 0.5, @as(f32, @floatFromInt(y_end - 1)));
        if (high - low >= 2) {
            const from: i32 = @trunc(@ceil(low));
            const to = @as(i32, @trunc(@floor(high))) + 1;
            if (y < from) c.draw(w, y, from, thin);
            w.profiles.draw(w, from, to, x0 + (@as(f32, @floatFromInt(from)) + 0.5 - y0) * c.run, c.run);
            if (to < y_end) c.draw(w, to, y_end, thin);
            return;
        }
    }
    c.draw(w, y, y_end, thin);
}

/// A segment with everything that its rows have in common.
const Capsule = struct {
    x0: f32,
    y0: f32,
    /// Direction.
    ux: f32,
    uy: f32,
    length: f32,
    hw: f32,
    /// Columns the line can reach, inside the clip.
    left: f32,
    right: f32,
    /// Columns on both sides of the center line that a row can reach, and how far the center line moves per row.
    /// Both are 0 for a nearly horizontal line.
    half_run: f32,
    run: f32,
    planes: ?*const [2]Plane,

    /// Draws rows `from..to` by the distance of every pixel from the segment.
    noinline fn draw(c: *const Capsule, w: *const Window, from: i32, to: i32, comptime thin: bool) void {
        const hw = c.hw;
        const edge: Edge = .init(c.ux, c.uy);
        var y = from;
        while (y < to) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5 - c.y0;
            var x_from = c.left;
            var x_to = c.right;
            if (c.half_run > 0) {
                const middle = c.x0 + py * c.run;
                x_from = @max(x_from, middle - c.half_run - 0.5);
                x_to = @min(x_to, middle + c.half_run + 0.5);
                if (!(x_from < x_to)) continue;
            }
            const first: i32 = @trunc(@floor(x_from));
            const last: i32 = @min(@as(i32, @trunc(@ceil(x_to))), w.clip_x1);
            if (first >= last) continue;
            const r = w.row(y);
            if (hw >= wide and w.full.* >> @intCast(r) & 1 != 0) continue;
            w.touch(r, first, last + float_lanes);
            const line = w.coverage + r * w.stride;

            // Distance from the center line is `across`, position along it is `along`. Both are linear in x.
            const across0 = c.ux * py;
            const along0 = c.uy * py;
            var x = first;
            while (x < last) : (x += float_lanes) {
                const cx = splat(@floatFromInt(x)) + iota;
                const px = cx - splat(c.x0);
                const d = splat(across0) - px * splat(c.uy);
                const t = splat(along0) + px * splat(c.ux);
                const beyond = @max(@max(-t, t - splat(c.length)), splat(0));
                var coverage = edge.stroke(@sqrt(d * d + beyond * beyond), hw, thin);
                if (c.planes) |both| for (both) |p| {
                    const s = cx * splat(p.nx) + splat(p.ny * (@as(f32, @floatFromInt(y)) + 0.5) + p.c);
                    coverage *= splat(0.5) + edge.area(s);
                };
                store(line + @as(usize, @intCast(x)), coverage);
            }
            if (hw >= wide and first == w.clip_x0 and last == w.clip_x1) {
                if (allCovered(line + @as(usize, @intCast(first)), @intCast(last - first))) w.full.* |= @as(u64, 1) << @intCast(r);
            }
        }
    }
};

fn allCovered(p: [*]const u8, n: usize) bool {
    for (p[0..n]) |v| if (v != 255) return false;
    return true;
}

/// Coverage of one pixel row across a steep line, by slope and by where the center line crosses the row.
/// Away from the ends of a segment that is all a row depends on, so drawing it is one table lookup.
/// Made for one line width, each slope on first use.
pub const Profiles = extern struct {
    /// A bit per slope that has been filled in.
    ready: [2]u64,
    half_width: f32,
    rows: [slopes + 1][phases][length]u8,

    /// Slopes go from vertical to one pixel sideways per row.
    const slopes = 64;
    const phases = 64;
    const length = 16;

    pub fn init(p: *Profiles, half_width: f32) void {
        p.ready = .{ 0, 0 };
        p.half_width = half_width;
    }

    /// Whether all covered pixels of a row fit, wherever the line crosses it.
    inline fn fits(half_run: f32) bool {
        return half_run <= (length - 2) / 2;
    }

    /// Pixels from the first one of a profile to the one the center line crosses.
    const before = length / 2 - 1;

    inline fn slope(p: *Profiles, run: f32) *const [phases][length]u8 {
        const index: u32 = @trunc(@abs(run) * slopes + 0.5);
        if (p.ready[index / 64] >> @truncate(index) & 1 == 0) p.fill(index);
        return &p.rows[index];
    }

    noinline fn fill(p: *Profiles, index: u32) void {
        @branchHint(.cold);
        p.ready[index / 64] |= @as(u64, 1) << @truncate(index);
        const r = @as(f32, @floatFromInt(index)) / slopes;
        const uy = 1 / @sqrt(1 + r * r);
        const edge: Edge = .init(r * uy, uy);
        const thin = p.half_width < 0.7072;
        for (&p.rows[index], 0..) |*row, phase| {
            const crossing = before + (@as(f32, @floatFromInt(phase)) + 0.5) / phases;
            for (0..length / float_lanes) |half| {
                const x = iota + splat(@floatFromInt(half * float_lanes));
                const d = @abs(x - splat(crossing)) * splat(uy);
                const c = if (thin) edge.stroke(d, p.half_width, true) else edge.stroke(d, p.half_width, false);
                const scaled: Ints = @trunc(@min(@max(c, splat(0)), splat(1)) * splat(255) + splat(0.5));
                row[half * float_lanes ..][0..float_lanes].* = @as(@Vector(float_lanes, u8), @intCast(scaled));
            }
        }
    }

    /// Draws rows `from..to`. `middle` is where the center line crosses the middle of the first one.
    fn draw(p: *Profiles, w: *const Window, from: i32, to: i32, middle: f32, run: f32) void {
        const one = 1 << 32;
        const rows = p.slope(run);
        var m: i64 = @trunc(@as(f64, middle) * one);
        const change: i64 = @trunc(@as(f64, run) * one);
        var n: usize = @intCast(to - from);
        // First pixel of the rows that reach furthest to the left and to the right.
        const end = (m + change * @as(i64, @intCast(n - 1)) >> 32) - before;
        const low = @min((m >> 32) - before, end);
        const high = @max((m >> 32) - before, end);
        if (high + length <= w.clip_x0 or low >= w.clip_x1) return;
        const r = w.row(from);
        const mask = chunks(@intCast(@max(low, 0)), @intCast(@min(high, w.clip_x1) + length), w.chunk_shift);
        orMask(w.touched + r, n, mask);
        const stride = w.stride;
        var line = w.coverage + r * stride;
        // Rows have room for a whole profile on both sides, also where the clip is the image edge.
        const inside = low > w.clip_x0 - length and high < w.clip_x1;
        while (n > 0) : (n -= 1) {
            const first = (m >> 32) - before;
            if (inside or (first > w.clip_x0 - length and first < w.clip_x1)) {
                const at = line + @as(usize, @intCast(first + length)) - length;
                const old: @Vector(length, u8) = at[0..length].*;
                const new: @Vector(length, u8) = rows[@as(u6, @truncate(@as(u64, @bitCast(m)) >> 26))];
                at[0..length].* = @max(old, new);
            }
            m += change;
            line += stride;
        }
    }
};

/// Shortens a segment with very large coordinates to the part near the clip and draws it.
fn farCapsule(w: *const Window, x0: f32, y0: f32, x1: f32, y1: f32, hw: f32, planes: ?*const [2]Plane) void {
    @branchHint(.cold);
    const margin: f64 = @as(f64, hw) + 4;
    const s = clipSegment(.{ x0, y0, x1, y1 }, .{
        @as(f64, @floatFromInt(w.clip_x0)) - margin,
        @as(f64, @floatFromInt(w.clip_y0)) - margin,
        @as(f64, @floatFromInt(w.clip_x1)) + margin,
        @as(f64, @floatFromInt(w.clip_y1)) + margin,
    }) orelse return;
    capsule(w, @floatCast(s[0]), @floatCast(s[1]), @floatCast(s[2]), @floatCast(s[3]), hw, planes, false);
}

/// The part of the segment `{x0, y0, x1, y1}` inside the box `{x0, y0, x1, y1}`, or null.
pub fn clipSegment(s: [4]f64, box: [4]f64) ?[4]f64 {
    for (s) |v| if (!std.math.isFinite(v)) return null;
    const d: [2]f64 = .{ s[2] - s[0], s[3] - s[1] };
    var t0: f64 = 0;
    var t1: f64 = 1;
    for (0..2) |axis| {
        const low = box[axis] - s[axis];
        const high = box[axis + 2] - s[axis];
        if (d[axis] == 0) {
            if (low > 0 or high < 0) return null;
            continue;
        }
        const a = low / d[axis];
        const b = high / d[axis];
        t0 = @max(t0, @min(a, b));
        t1 = @min(t1, @max(a, b));
    }
    if (!(t0 < t1)) return null;
    // Rounding in `t` can leave a point far outside when the segment is very long.
    const px = .{ s[0] + d[0] * t0, s[0] + d[0] * t1 };
    const py = .{ s[1] + d[1] * t0, s[1] + d[1] * t1 };
    return .{
        std.math.clamp(px[0], box[0], box[2]),
        std.math.clamp(py[0], box[1], box[3]),
        std.math.clamp(px[1], box[0], box[2]),
        std.math.clamp(py[1], box[1], box[3]),
    };
}

inline fn near(x: f32) bool {
    return @abs(x) < coordinate_limit;
}

/// Adds the segments between the consecutive points `xs[0..segments + 1]`, all with round joints. The line must
/// go on after the last one, since no round end is drawn there.
/// Segments with a NaN or infinite end are skipped. `hw` is half the line width.
pub fn strokeSegments(w: *const Window, xs: [*]const f32, ys: [*]const f32, segments: usize, hw: f32) void {
    const n = 8;
    const V = @Vector(n, f32);
    const B = @Vector(n, bool);
    const reach = hw + 1;
    const top: V = @splat(@as(f32, @floatFromInt(w.clip_y0)) - reach);
    const bottom: V = @splat(@as(f32, @floatFromInt(w.clip_y1)) + reach);
    const left: V = @splat(@as(f32, @floatFromInt(w.clip_x0)) - reach);
    const right: V = @splat(@as(f32, @floatFromInt(w.clip_x1)) + reach);
    var i: usize = 0;
    while (i + n <= segments) : (i += n) {
        const x0: V = xs[i..][0..n].*;
        const x1: V = xs[i + 1 ..][0..n].*;
        const y0: V = ys[i..][0..n].*;
        const y1: V = ys[i + 1 ..][0..n].*;
        // A segment is out when both ends are beyond the same side. Comparisons with NaN are false.
        const ordered: B = (x0 - x0 == x1 - x1) & (y0 - y0 == y1 - y1);
        const in_y: B = ((y0 < bottom) | (y1 < bottom)) & ((y0 > top) | (y1 > top));
        const in_x: B = ((x0 < right) | (x1 < right)) & ((x0 > left) | (x1 > left));
        var mask: u8 = @bitCast(ordered & in_y & in_x);
        while (mask != 0) : (mask &= mask - 1) {
            const k = i + @ctz(mask);
            segment(w, xs[k], ys[k], xs[k + 1], ys[k + 1], hw);
        }
    }
    while (i < segments) : (i += 1) segment(w, xs[i], ys[i], xs[i + 1], ys[i + 1], hw);
}

inline fn segment(w: *const Window, x0: f32, y0: f32, x1: f32, y1: f32, hw: f32) void {
    if (near(x0) and near(y0) and near(x1) and near(y1))
        capsule(w, x0, y0, x1, y1, hw, null, true)
    else
        farCapsule(w, x0, y0, x1, y1, hw, null);
}

/// Adds segments that are cut by the planes of a line's square ends.
pub fn strokeEnds(w: *const Window, list: [*]const EndSegment, count: usize, hw: f32) void {
    for (list[0..count]) |*s| {
        const planes: *const [2]Plane = &.{ s.start, s.end };
        if (near(s.x0) and near(s.y0) and near(s.x1) and near(s.y1))
            capsule(w, s.x0, s.y0, s.x1, s.y1, hw, planes, false)
        else
            farCapsule(w, s.x0, s.y0, s.x1, s.y1, hw, planes);
    }
}

const byte_lanes = std.simd.suggestVectorLength(u8) orelse 1;
const Bytes = @Vector(byte_lanes, u8);

/// A marker center outside the image.
pub const outside: u32 = std.math.maxInt(u32);

/// Moves marker centers by `reach` pixels and rounds them to 1/4 pixel. Both results are `outside` for a
/// marker that cannot be seen, which includes NaN.
pub fn quantizeCenters(xs: [*]const f32, ys: [*]const f32, n: usize, width: f32, height: f32, reach: f32, out_x: [*]u32, out_y: [*]u32) void {
    var i: usize = 0;
    while (i + float_lanes <= n) : (i += float_lanes) {
        const q = quantize(float_lanes, xs[i..][0..float_lanes].*, ys[i..][0..float_lanes].*, width, height, reach);
        out_x[i..][0..float_lanes].* = q[0];
        out_y[i..][0..float_lanes].* = q[1];
    }
    while (i < n) : (i += 1) {
        const q = quantize(1, .{xs[i]}, .{ys[i]}, width, height, reach);
        out_x[i] = q[0][0];
        out_y[i] = q[1][0];
    }
}

inline fn quantize(comptime n: usize, x: @Vector(n, f32), y: @Vector(n, f32), width: f32, height: f32, reach: f32) [2]@Vector(n, u32) {
    const V = @Vector(n, f32);
    const zero: V = @splat(0);
    const px = x + @as(V, @splat(reach));
    const py = y + @as(V, @splat(reach));
    const seen = (px > zero) & (px < @as(V, @splat(width + 2 * reach))) & (py > zero) & (py < @as(V, @splat(height + 2 * reach)));
    const four: V = @splat(4);
    const half: V = @splat(0.5);
    const I = @Vector(n, i32);
    const qx: I = @trunc(@select(f32, seen, px, zero) * four + half);
    const qy: I = @trunc(@select(f32, seen, py, zero) * four + half);
    const none: I = @splat(-1);
    return .{ @bitCast(@select(i32, seen, qx, none)), @bitCast(@select(i32, seen, qy, none)) };
}

const positions: Bytes = std.simd.iota(u8, byte_lanes);

/// Combines a coverage sprite with its top left pixel at (x, y) into the window.
/// Rows are `stride` bytes apart. There are `pad` readable bytes after the last row.
pub fn addSprite(w: *const Window, sprite: [*]const u8, stride: usize, width: i32, height: i32, x: i32, y: i32) void {
    const x0 = @max(x, w.clip_x0);
    const x1 = @min(x + width, w.clip_x1);
    const y0 = @max(y, w.clip_y0);
    const y1 = @min(y + height, w.clip_y1);
    if (x0 >= x1 or y0 >= y1) return;
    const n: usize = @intCast(x1 - x0);
    var r = w.row(y0);
    const place: SpriteRows = .{
        .dst = w.coverage + r * w.stride + @as(usize, @intCast(x0)),
        .dst_stride = w.stride,
        .src = sprite + @as(usize, @intCast(y0 - y)) * stride + @as(usize, @intCast(x0 - x)),
        .src_stride = stride,
        .rows = @intCast(y1 - y0),
        .whole = (n - 1) / byte_lanes,
        .tail = n - 1,
    };
    const mask = chunks(x0, x1, w.chunk_shift);
    for (0..place.rows) |_| {
        w.touched[r] |= mask;
        r += 1;
    }
    addRows(place);
}

/// Coverage bitmap of a marker, and the position of its top left pixel relative to the marker's center.
/// Rows are `stride` bytes apart, which is `width`, or `marker_block` with zeros at the end if that is more.
pub const MarkerSprite = extern struct { data: [*]const u8, stride: usize, width: i32, height: i32, left: i32, top: i32 };
/// Bytes that are combined at a time when a marker is drawn.
pub const marker_block = 16;

/// Marker center in quarter pixels from the corner of a tile.
pub const MarkerSpot = packed struct(u32) { x: u16, y: u16 };

/// Quarter pixels from side to side of a tile. Spots have smaller x.
pub const tile_columns = 512;

/// Adds the markers of one tile, whose corner is at pixel (x0, y0). `sprites` has one per subpixel position,
/// x first.
pub fn addMarkers(w: *const Window, sprites: *const [16]MarkerSprite, spots: [*]const MarkerSpot, count: usize, x0: i32, y0: i32) void {
    const group = 1024;
    var order: [group]MarkerSpot = undefined;
    // The y of the last marker drawn in every column. One at the same position is left out.
    var drawn: [tile_columns]u16 = @splat(std.math.maxInt(u16));
    // Rows and columns of markers that are not cut off on the left or right, for the touched chunks.
    var rows: u64 = 0;
    var low: i32 = std.math.maxInt(i32);
    var high: i32 = 0;
    var at: usize = 0;
    while (at < count) : (at += group) {
        const some = spots[at..@min(count, at + group)];
        // Going down the tile keeps the rows being drawn in the first level cache.
        sortRows(some, &order);
        for (order[0..some.len]) |spot| {
            if (drawn[spot.x] == spot.y) continue;
            drawn[spot.x] = spot.y;
            const s = &sprites[spot.x % 4 + spot.y % 4 * 4];
            const x = x0 + spot.x / 4 + s.left;
            const y = y0 + spot.y / 4 + s.top;
            if (x < w.clip_x0 or x + s.width > w.clip_x1) {
                addSprite(w, s.data, s.stride, s.width, s.height, x, y);
                continue;
            }
            const first = @max(y, w.clip_y0);
            const end = @min(y + s.height, w.clip_y1);
            if (first >= end) continue;
            const r: u6 = @intCast(first - w.band_y);
            rows |= ((@as(u64, 2) << @intCast(end - first - 1)) -% 1) << r;
            low = @min(low, x);
            high = @max(high, x + s.width);
            const dst = w.coverage + r * w.stride + @as(usize, @intCast(x));
            const src = s.data + @as(usize, @intCast(first - y)) * s.stride;
            const n: usize = @intCast(end - first);
            switch ((s.stride - 1) / marker_block) {
                inline 0, 1, 2, 3 => |whole| addMarkerRows(whole, dst, w.stride, src, s.stride, n),
                else => |whole| addMarkerRows(whole, dst, w.stride, src, s.stride, n),
            }
        }
    }
    while (rows != 0) : (rows &= rows - 1) w.touch(@ctz(rows), low, high);
}

/// Sorts up to 1024 spots by groups of two pixel rows.
fn sortRows(spots: []const MarkerSpot, order: [*]MarkerSpot) void {
    // Spots of markers with a large reach can be further down. They share the last bin.
    const bins = 64;
    var next: [bins + 1]u32 = @splat(0);
    for (spots) |spot| next[@as(usize, @min(spot.y >> 3, bins - 1)) + 1] += 1;
    for (1..bins) |k| next[k] += next[k - 1];
    for (spots) |spot| {
        const k: usize = @min(spot.y >> 3, bins - 1);
        order[next[k]] = spot;
        next[k] += 1;
    }
}

/// The last vector of a row ends with the row, and may overlap the one before.
inline fn addMarkerRows(whole: usize, dst: [*]u8, dst_stride: usize, src: [*]const u8, src_stride: usize, rows: usize) void {
    const V = @Vector(marker_block, u8);
    const last = src_stride - marker_block;
    var to = dst;
    var from = src;
    for (0..rows) |_| {
        // Read before the other vectors are written, since a load cannot take parts from a store that is under way.
        const end = @max(@as(V, to[last..][0..marker_block].*), @as(V, from[last..][0..marker_block].*));
        for (0..whole) |k| {
            const at = k * marker_block;
            to[at..][0..marker_block].* = @max(@as(V, to[at..][0..marker_block].*), @as(V, from[at..][0..marker_block].*));
        }
        to[last..][0..marker_block].* = end;
        to += dst_stride;
        from += src_stride;
    }
}

inline fn addRows(rows: SpriteRows) void {
    // Most markers and letters are one or two vectors wide.
    switch (rows.whole) {
        inline 0, 1, 2, 3 => |whole| rows.add(whole),
        else => |whole| rows.add(whole),
    }
}

const SpriteRows = struct {
    dst: [*]u8,
    dst_stride: usize,
    src: [*]const u8,
    src_stride: usize,
    rows: usize,
    /// Full vectors per row, before the last one.
    whole: usize,
    /// Position of the last pixel.
    tail: usize,

    inline fn add(s: SpriteRows, whole: usize) void {
        // The last vector of a row also holds pixels of the next row, which are masked out.
        const last: Bytes = @splat(@intCast(s.tail - whole * byte_lanes));
        const keep = @select(u8, positions <= last, @as(Bytes, @splat(255)), @as(Bytes, @splat(0)));
        var dst = s.dst;
        var src = s.src;
        for (0..s.rows) |_| {
            for (0..whole) |i| {
                const a: Bytes = dst[i * byte_lanes ..][0..byte_lanes].*;
                const b: Bytes = src[i * byte_lanes ..][0..byte_lanes].*;
                dst[i * byte_lanes ..][0..byte_lanes].* = @max(a, b);
            }
            const a: Bytes = dst[whole * byte_lanes ..][0..byte_lanes].*;
            const b: Bytes = src[whole * byte_lanes ..][0..byte_lanes].*;
            dst[whole * byte_lanes ..][0..byte_lanes].* = @max(a, b & keep);
            dst += s.dst_stride;
            src += s.src_stride;
        }
    }
};

/// Zeroes `blocks` times 64 bytes. For the short runs of touched chunks, where a call costs more than the work.
pub inline fn clearBlocks(p: [*]u8, blocks: usize) void {
    const V = @Vector(16, u8);
    const zero: V = @splat(0);
    for (0..blocks) |i| {
        inline for (0..4) |k| p[i * 64 + k * 16 ..][0..16].* = zero;
    }
}

/// Smallest and largest running sum of `acc`.
pub const Extent = extern struct { low: f32, high: f32 };

pub fn sumExtent(acc: [*]const f32, n: usize) Extent {
    var sum: f32 = 0;
    var e: Extent = .{ .low = 0, .high = 0 };
    var i: usize = 0;
    while (i < n) {
        i = skipZeros(acc, i, n);
        const end = @min(n, i + zero_block);
        for (acc[i..end]) |a| {
            sum += a;
            e.low = @min(e.low, sum);
            e.high = @max(e.high, sum);
        }
        i = end;
    }
    return e;
}

const zero_block = 16;

/// Moves `i` past blocks of zeros. Inside a large shape and beside it the running sum stays the same.
inline fn skipZeros(acc: [*]const f32, from: usize, n: usize) usize {
    const V = @Vector(zero_block, f32);
    var i = from;
    while (i + zero_block <= n and @reduce(.And, @as(V, acc[i..][0..zero_block].*) == @as(V, @splat(0)))) i += zero_block;
    return i;
}

/// Turns the running sums of `acc`, times `sign`, into coverage, combines it with `max` and clears `acc`.
pub fn accumulate(coverage: [*]u8, acc: [*]f32, n: usize, sign: f32) void {
    const B = @Vector(zero_block, u8);
    var sum: f32 = 0;
    var i: usize = 0;
    while (i < n) {
        const same = skipZeros(acc, i, n);
        const v: B = @splat(toCoverage(sum * sign));
        while (i < same) : (i += zero_block) {
            coverage[i..][0..zero_block].* = @max(@as(B, coverage[i..][0..zero_block].*), v);
        }
        const end = @min(n, i + zero_block);
        for (coverage[i..end], acc[i..end]) |*c, *a| {
            sum += a.*;
            a.* = 0;
            c.* = @max(c.*, toCoverage(sum * sign));
        }
        i = end;
    }
}

inline fn toCoverage(share: f32) u8 {
    return @trunc(@min(@max(share, 0), 1) * 255 + 0.5);
}

/// An unknown entry of a blend table.
pub const unknown: u16 = 0xffff;
/// Palette index after blending, by coverage level and the index below.
pub const BlendTable = [(levels + 1) * 256]u16;

/// Blends one color over palette indexes. Returns `n`, or the position of the first pixel whose
/// result is not in the table; call again from there once it is.
pub fn blendIndexed(dst: [*]u8, coverage: [*]const u8, n: usize, table: *const BlendTable, solid: u8) usize {
    const Mask = @Int(.unsigned, byte_lanes);
    var i: usize = 0;
    while (i + byte_lanes <= n) : (i += byte_lanes) {
        const c: Bytes = coverage[i..][0..byte_lanes].*;
        const visible = c >= @as(Bytes, @splat(4));
        var mask: Mask = @bitCast(visible);
        if (mask == 0) continue;
        const full = c >= @as(Bytes, @splat(252));
        const old: Bytes = dst[i..][0..byte_lanes].*;
        dst[i..][0..byte_lanes].* = @select(u8, full, @as(Bytes, @splat(solid)), old);
        mask &= ~@as(Mask, @bitCast(full));
        // Where many are partly covered, looking up all of them is faster than finding out which.
        if (@popCount(mask) >= byte_lanes / 4 and blendAll(dst + i, coverage + i, mask, table)) continue;
        while (mask != 0) : (mask &= mask - 1) {
            const k = i + @ctz(mask);
            const v = table[level(coverage[k]) * 256 + dst[k]];
            if (v == unknown) return k;
            dst[k] = @truncate(v);
        }
    }
    while (i < n) : (i += 1) {
        const l = level(coverage[i]);
        if (l == 0) continue;
        const v = if (l == levels) solid else table[l * 256 + dst[i]];
        if (v == unknown) return i;
        dst[i] = @truncate(v);
    }
    return n;
}

/// Blends a vector of pixels where `mask` has a bit. Returns false, and changes nothing, if a result is unknown.
inline fn blendAll(dst: [*]u8, coverage: [*]const u8, mask: @Int(.unsigned, byte_lanes), table: *const BlendTable) bool {
    var mixed: [byte_lanes]u16 = undefined;
    for (&mixed, coverage, dst) |*m, c, below| m.* = table[level(c) * 256 + below];
    const wanted: @Vector(byte_lanes, bool) = @bitCast(mask);
    const all: @Vector(byte_lanes, u16) = mixed;
    const old: Bytes = dst[0..byte_lanes].*;
    const new = @select(u16, wanted, all, @as(@Vector(byte_lanes, u16), old));
    if (@reduce(.Or, new) == unknown) return false;
    dst[0..byte_lanes].* = @as(Bytes, @truncate(new));
    return true;
}

pub const Nearest = extern struct { index: u32, distance: u32 };

/// The first of `count` colors that is closest to `color`, by the largest difference of a channel.
/// `colors` has a multiple of 8 readable entries.
pub fn nearestColor(colors: [*]const u32, count: usize, color: u32) Nearest {
    const n = 8;
    const V = @Vector(n, u32);
    const Channels = @Vector(4 * n, u8);
    const wanted: Channels = @bitCast(@as(V, @splat(color)));
    const positions8: V = std.simd.iota(u32, n);
    var best: Nearest = .{ .index = 0, .distance = 256 };
    var i: usize = 0;
    while (i < count) : (i += n) {
        const c: Channels = @bitCast(@as(V, colors[i..][0..n].*));
        const d: V = @bitCast(@max(c, wanted) - @min(c, wanted));
        const byte: V = @splat(0xff);
        const largest = @max(d & byte, (d >> @splat(8)) & byte, (d >> @splat(16)) & byte);
        const valid = @select(u32, positions8 < @as(V, @splat(@intCast(@min(n, count - i)))), largest, @as(V, @splat(256)));
        const least = @reduce(.Min, valid);
        if (least < best.distance) {
            const mask: u8 = @bitCast(valid == @as(V, @splat(least)));
            best = .{ .index = @intCast(i + @ctz(mask)), .distance = least };
            if (least == 0) break;
        }
    }
    return best;
}

/// Source over blending of one channel.
pub inline fn mix(below: u8, above: u8, l: u32) u8 {
    return @intCast((@as(u32, below) * (levels - l) + @as(u32, above) * l + levels / 2) / levels);
}

/// Blends a color, packed as 0x00BBGGRR, over pixels of the same form.
pub fn blendRgb(dst: [*]u32, coverage: [*]const u8, n: usize, color: u32) void {
    const block = 8;
    const V = @Vector(block, u32);
    const C = @Vector(block, u8);
    var i: usize = 0;
    while (i + block <= n) : (i += block) {
        const c: C = coverage[i..][0..block].*;
        // `level` without overflow.
        const l = (c >> @splat(3)) + ((c >> @splat(2)) & @as(C, @splat(1)));
        if (@as(u64, @bitCast(l)) == 0) continue;
        dst[i..][0..block].* = mixRgb(block, dst[i..][0..block].*, l, @as(V, @splat(color)));
    }
    while (i < n) : (i += 1) {
        const l = level(coverage[i]);
        if (l != 0) dst[i] = mixRgb(1, .{dst[i]}, .{@intCast(l)}, .{color})[0];
    }
}

/// `mix` for every channel of `n` pixels.
inline fn mixRgb(comptime n: usize, below: @Vector(n, u32), l: @Vector(n, u8), above: @Vector(n, u32)) @Vector(n, u32) {
    const Channels = @Vector(4 * n, u8);
    const Wide = @Vector(4 * n, u16);
    comptime var each: [4 * n]i32 = undefined;
    comptime for (&each, 0..) |*e, i| {
        e.* = i / 4;
    };
    const weight: Wide = @as(Channels, @shuffle(u8, l, undefined, each));
    const b: Wide = @as(Channels, @bitCast(below));
    const a: Wide = @as(Channels, @bitCast(above));
    // below * (levels - l) + above * l, where only the sum has to fit in 16 bits.
    const sum = b * @as(Wide, @splat(levels)) +% weight *% (a -% b) +% @as(Wide, @splat(levels / 2));
    return @bitCast(@as(Channels, @intCast(sum / @as(Wide, @splat(levels)))));
}
