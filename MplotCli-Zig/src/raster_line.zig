//! Prepares polylines for drawing: pieces between gaps, dashes, pixel snapping, square ends and sharp corners.
const std = @import("std");
const pixels = @import("raster_pixels.zig");
const outline = @import("raster_fill.zig");
const kernel = @import("kernels/raster.zig");
const Allocator = std.mem.Allocator;
const Box = pixels.Box;
const Edge = outline.Edge;
const round = pixels.round;
const floor = pixels.floor;
const ceil = pixels.ceil;

/// Consecutive points of a polyline whose segments need no special ends.
pub const Range = struct { first: u32, segments: u32 };

pub const Piece = struct {
    first: usize,
    last: usize,

    /// Whether the line returns to its first point, so that the corner there is joined too.
    pub fn closed(p: Piece, xs: []const f32, ys: []const f32) bool {
        return p.last - p.first >= 3 and xs[p.first] == xs[p.last] and ys[p.first] == ys[p.last];
    }
};

fn finite(x: f32, y: f32) bool {
    return std.math.isFinite(x) and std.math.isFinite(y);
}

/// The next run of two or more points without a gap, searching from `at.*`.
pub fn nextPiece(xs: []const f32, ys: []const f32, at: *usize) ?Piece {
    var i = at.*;
    while (i < xs.len) {
        while (i < xs.len and !finite(xs[i], ys[i])) i += 1;
        const first = i;
        i = firstGap(xs, ys, i);
        if (i >= first + 2) {
            at.* = i;
            return .{ .first = first, .last = i - 1 };
        }
    }
    at.* = i;
    return null;
}

/// Index of the first NaN or infinite point at or after `from`, or the length.
fn firstGap(xs: []const f32, ys: []const f32, from: usize) usize {
    const n = 8;
    const V = @Vector(n, f32);
    const zero: V = @splat(0);
    var i = from;
    while (i + n <= xs.len) : (i += n) {
        // v * 0 is 0 exactly when v is finite.
        const a = @as(V, xs[i..][0..n].*) * zero + @as(V, ys[i..][0..n].*) * zero;
        if (@reduce(.Or, a != zero)) break;
    }
    while (i < xs.len and finite(xs[i], ys[i])) i += 1;
    return i;
}

pub const Extent = struct {
    /// Pixels touched by the finite points, with room for the line width and sharp corners.
    box: Box,
    /// Total vertical distance, without jumps from or to a gap.
    travel: f32,
};

pub fn bounds(xs: []const f32, ys: []const f32, width: f32) ?Extent {
    const n = 8;
    const V = @Vector(n, f32);
    const inf = std.math.inf(f32);
    var low: [2]V = @splat(@splat(inf));
    var high: [2]V = @splat(@splat(-inf));
    var travel: V = @splat(0);
    var i: usize = 0;
    while (i + n < xs.len) : (i += n) {
        inline for (.{ xs, ys }, 0..) |values, k| {
            const v: V = values[i..][0..n].*;
            low[k] = @select(f32, v < low[k], v, low[k]);
            high[k] = @select(f32, v > high[k], v, high[k]);
        }
        const step = @abs(@as(V, ys[i + 1 ..][0..n].*) - @as(V, ys[i..][0..n].*));
        travel += @select(f32, step < @as(V, @splat(pixels.max_dimension)), step, @as(V, @splat(0)));
    }
    var l: [2]f32 = .{ @reduce(.Min, low[0]), @reduce(.Min, low[1]) };
    var h: [2]f32 = .{ @reduce(.Max, high[0]), @reduce(.Max, high[1]) };
    while (i < xs.len) : (i += 1) {
        inline for (.{ xs[i], ys[i] }, 0..) |v, k| {
            if (v < l[k]) l[k] = v;
            if (v > h[k]) h[k] = v;
        }
    }
    if (!(l[0] <= h[0] and l[1] <= h[1])) return null;
    const room = width * miter_limit / 2 + 2;
    return .{
        .box = .{ .x0 = floor(l[0] - room), .y0 = floor(l[1] - room), .x1 = ceil(h[0] + room), .y1 = ceil(h[1] + room) },
        .travel = @reduce(.Add, travel),
    };
}

pub fn axisAligned(xs: []const f32, ys: []const f32) bool {
    for (1..xs.len) |i| {
        if (!finite(xs[i], ys[i]) or !finite(xs[i - 1], ys[i - 1])) continue;
        if (xs[i] != xs[i - 1] and ys[i] != ys[i - 1]) return false;
    }
    return true;
}

/// First pixel row or column of a line `thick` pixels wide centered near `c`.
pub fn snapEdge(c: f32, thick: i32) i32 {
    return round(@as(f64, c) - @as(f64, @floatFromInt(thick)) / 2);
}

pub fn cornerEdge(c: f32, thick: i32, far: bool) i32 {
    return snapEdge(c, thick) + if (far) thick else 0;
}

pub const max_dash = 16;

/// The dash pattern if it can be drawn, null for a solid line.
pub fn dashPattern(dash: []const f32) ?[]const f32 {
    if (dash.len < 2 or dash.len > max_dash or dash.len % 2 != 0) return null;
    var sum: f32 = 0;
    for (dash) |d| {
        if (!(d >= 0) or !std.math.isFinite(d)) return null;
        sum += d;
    }
    return if (sum >= 0.5 and std.math.isFinite(sum)) dash else null;
}

/// Cuts whole pixel rectangles into dashes. The pattern continues from one to the next.
pub const IntDash = struct {
    pattern: []const i32,
    phase: i64 = 0,

    pub fn cut(d: *IntDash, gpa: Allocator, line: Box, horizontal: bool, forward: bool, clip: Box, out: *std.ArrayList(Box), all: *Box) Allocator.Error!void {
        if (d.pattern.len == 0) return add(gpa, line.intersect(clip), out, all);
        const from: i64 = if (horizontal) line.x0 else line.y0;
        const to: i64 = if (horizontal) line.x1 else line.y1;
        const near: i64 = if (horizontal) clip.x0 else clip.y0;
        const end: i64 = if (horizontal) clip.x1 else clip.y1;
        var period: i64 = 0;
        for (d.pattern) |v| period += v;
        const length = to - from;
        defer d.phase = @mod(d.phase + length, period);

        // Distance walked from the start of the line to the clip, in whole periods.
        const skip = @max(0, if (forward) near - from else to - end);
        var at = -d.phase + @divFloor(@min(skip + d.phase, length + d.phase), period) * period;
        const stop = @min(length, if (forward) end - from else to - near);
        while (at < stop) {
            for (d.pattern, 0..) |v, i| {
                const a = @max(at, 0);
                const b = @min(at + v, length);
                at += v;
                if (i % 2 == 1 or a >= b) continue;
                const p: i32 = @intCast(if (forward) from + a else to - b);
                const q: i32 = @intCast(if (forward) from + b else to - a);
                const box: Box = if (horizontal)
                    .{ .x0 = p, .x1 = q, .y0 = line.y0, .y1 = line.y1 }
                else
                    .{ .x0 = line.x0, .x1 = line.x1, .y0 = p, .y1 = q };
                try add(gpa, box.intersect(clip), out, all);
            }
        }
    }

    fn add(gpa: Allocator, b: Box, out: *std.ArrayList(Box), all: *Box) Allocator.Error!void {
        if (b.isEmpty()) return;
        try out.append(gpa, b);
        all.* = .{ .x0 = @min(all.x0, b.x0), .y0 = @min(all.y0, b.y0), .x1 = @max(all.x1, b.x1), .y1 = @max(all.y1, b.y1) };
    }
};

/// Lines with more dashes than this inside the image are drawn solid.
const max_dashes = 1 << 20;

/// Replaces a polyline by its dashes, each a piece of its own. Parts outside `box` are left out but
/// still advance the pattern.
pub fn splitDashes(gpa: Allocator, xs: *[]const f32, ys: *[]const f32, pattern: []const f32, box: [4]f64) Allocator.Error!void {
    var out_x: std.ArrayList(f32) = .empty;
    var out_y: std.ArrayList(f32) = .empty;
    var period: f64 = 0;
    for (pattern) |v| period += v;
    const nan = std.math.nan(f32);
    var dashes: usize = 0;
    var at: usize = 0;
    while (nextPiece(xs.*, ys.*, &at)) |piece| {
        var k: usize = 0;
        var left: f64 = pattern[0];
        var drawing = false;
        for (piece.first..piece.last) |i| {
            const whole: [4]f64 = .{ xs.*[i], ys.*[i], xs.*[i + 1], ys.*[i + 1] };
            const length = std.math.hypot(whole[2] - whole[0], whole[3] - whole[1]);
            if (!(length > 0)) continue;
            const ux = (whole[2] - whole[0]) / length;
            const uy = (whole[3] - whole[1]) / length;
            const inside = kernel.clipSegment(whole, box);
            // Range along the segment that is inside the box.
            const t0 = if (inside) |s| @min(length, std.math.hypot(s[0] - whole[0], s[1] - whole[1])) else length;
            const t1 = if (inside) |s| @min(length, std.math.hypot(s[2] - whole[0], s[3] - whole[1])) else length;
            var t: f64 = 0;
            if (t0 > 0) {
                advance(pattern, period, &k, &left, t0);
                t = t0;
                if (drawing) try endDash(gpa, &out_x, &out_y, nan);
                drawing = false;
            }
            while (t < t1) {
                if (k % 2 == 0 and !drawing and left > 0) {
                    try out_x.append(gpa, @floatCast(whole[0] + ux * t));
                    try out_y.append(gpa, @floatCast(whole[1] + uy * t));
                    drawing = true;
                }
                const step = @min(left, t1 - t);
                t += step;
                left -= step;
                if (drawing) {
                    try out_x.append(gpa, @floatCast(whole[0] + ux * t));
                    try out_y.append(gpa, @floatCast(whole[1] + uy * t));
                }
                // The remainder can be too small to move `t`.
                if (left <= 1e-6) {
                    if (drawing) {
                        try endDash(gpa, &out_x, &out_y, nan);
                        dashes += 1;
                        if (dashes > max_dashes) return;
                    }
                    drawing = false;
                    k = (k + 1) % pattern.len;
                    left += pattern[k];
                } else if (t + step == t) break;
            }
            if (t1 < length) {
                advance(pattern, period, &k, &left, length - t1);
                if (drawing) try endDash(gpa, &out_x, &out_y, nan);
                drawing = false;
            }
        }
        if (drawing) try endDash(gpa, &out_x, &out_y, nan);
    }
    xs.* = out_x.items;
    ys.* = out_y.items;
}

fn endDash(gpa: Allocator, xs: *std.ArrayList(f32), ys: *std.ArrayList(f32), nan: f32) Allocator.Error!void {
    try xs.append(gpa, nan);
    try ys.append(gpa, nan);
}

/// Moves the dash state forward without drawing.
fn advance(pattern: []const f32, period: f64, k: *usize, left: *f64, distance: f64) void {
    var rest = @mod(distance, period);
    while (rest >= left.*) {
        rest -= left.*;
        k.* = (k.* + 1) % pattern.len;
        left.* = pattern[k.*];
        if (rest <= 0) break;
    }
    left.* -= rest;
}

/// Finds the segments near both ends of a piece. They are cut by a plane through the end so that the line
/// stops square there, while all joints are round.
pub fn splitEnds(gpa: Allocator, xs: []const f32, ys: []const f32, piece: Piece, hw: f32, ranges: *std.ArrayList(Range), ends: *std.ArrayList(kernel.EndSegment)) Allocator.Error!void {
    if (piece.closed(xs, ys)) return ranges.append(gpa, .{ .first = @intCast(piece.first), .segments = @intCast(piece.last - piece.first) });
    const start = endPlane(xs, ys, piece.first, piece.last, hw) orelse return;
    const end = endPlane(xs, ys, piece.last, piece.first, hw) orelse return;
    const reach = hw + 2;

    var near_start = piece.first;
    var distance: f32 = 0;
    while (near_start < piece.last and distance < reach) : (near_start += 1)
        distance += std.math.hypot(xs[near_start + 1] - xs[near_start], ys[near_start + 1] - ys[near_start]);
    var near_end = piece.last;
    distance = 0;
    while (near_end > piece.first and distance < reach) : (near_end -= 1)
        distance += std.math.hypot(xs[near_end - 1] - xs[near_end], ys[near_end - 1] - ys[near_end]);

    var i = piece.first;
    while (i < piece.last) {
        const at_start = i < near_start;
        const at_end = i >= near_end;
        if (!at_start and !at_end) {
            const stop = @max(near_end, i + 1);
            try ranges.append(gpa, .{ .first = @intCast(i), .segments = @intCast(stop - i) });
            i = stop;
            continue;
        }
        try ends.append(gpa, .{
            .x0 = xs[i],
            .y0 = ys[i],
            .x1 = xs[i + 1],
            .y1 = ys[i + 1],
            .start = if (at_start) cutFor(start, xs, ys, i) else .everything,
            .end = if (at_end) cutFor(end, xs, ys, i) else .everything,
        });
        i += 1;
    }
}

/// The plane for one segment. A line that turns back past its own end is not cut there.
fn cutFor(p: kernel.Plane, xs: []const f32, ys: []const f32, i: usize) kernel.Plane {
    for (i..i + 2) |k| if (!(p.nx * xs[k] + p.ny * ys[k] + p.c > -0.05)) return .everything;
    return p;
}

/// Plane through the point `from`, facing the line. Short first segments say little about the direction,
/// so it is taken over about half the line width.
fn endPlane(xs: []const f32, ys: []const f32, from: usize, to: usize, hw: f32) ?kernel.Plane {
    const wanted = @max(hw, 0.5);
    var i = from;
    while (i != to) {
        i = if (to > from) i + 1 else i - 1;
        const dx = xs[i] - xs[from];
        const dy = ys[i] - ys[from];
        const length = std.math.hypot(dx, dy);
        if (length < wanted and i != to) continue;
        if (!(length > 1e-6) or !std.math.isFinite(length)) return if (length > 1) .everything else null;
        const nx = dx / length;
        const ny = dy / length;
        return .{ .nx = nx, .ny = ny, .c = -(nx * xs[from] + ny * ys[from]) };
    }
    return null;
}

/// Horizontal and vertical segments with square corners: each reaches over the line it meets.
pub fn axisSegments(gpa: Allocator, xs: []const f32, ys: []const f32, hw: f32) Allocator.Error![]const kernel.EndSegment {
    var out: std.ArrayList(kernel.EndSegment) = .empty;
    var at: usize = 0;
    while (nextPiece(xs, ys, &at)) |piece| {
        const closed = piece.closed(xs, ys);
        for (piece.first..piece.last) |i| {
            const dx = std.math.sign(xs[i + 1] - xs[i]);
            const dy = std.math.sign(ys[i + 1] - ys[i]);
            if (dx == 0 and dy == 0) continue;
            const before = if (i > piece.first)
                cornerReach(xs, ys, i, i - 1, -dx, -dy, hw)
            else if (closed) cornerReach(xs, ys, i, piece.last - 1, -dx, -dy, hw) else 0;
            const after = if (i + 1 < piece.last)
                cornerReach(xs, ys, i + 1, i + 2, dx, dy, hw)
            else if (closed) cornerReach(xs, ys, i + 1, piece.first + 1, dx, dy, hw) else 0;
            const s: [4]f32 = .{ xs[i] - dx * before, ys[i] - dy * before, xs[i + 1] + dx * after, ys[i + 1] + dy * after };
            try out.append(gpa, .{
                .x0 = s[0],
                .y0 = s[1],
                .x1 = s[2],
                .y1 = s[3],
                .start = .{ .nx = dx, .ny = dy, .c = -(dx * s[0] + dy * s[1]) },
                .end = .{ .nx = -dx, .ny = -dy, .c = dx * s[2] + dy * s[3] },
            });
        }
    }
    return out.items;
}

/// How far a segment going in direction (dx, dy) continues past `corner` into the next segment's line.
fn cornerReach(xs: []const f32, ys: []const f32, corner: usize, next: usize, dx: f32, dy: f32, hw: f32) f32 {
    const ex = xs[next] - xs[corner];
    const ey = ys[next] - ys[corner];
    const along = ex * dx + ey * dy;
    const aside = @abs(ex * dy) + @abs(ey * dx);
    if (aside > 0) return hw;
    return std.math.clamp(along, 0, hw);
}

/// Longest corner relative to the line width. Sharper corners stay round.
const miter_limit = 4;

/// For every corner, the outline of the area between the joint and the point where the line's outer sides meet.
pub fn sharpCorners(gpa: Allocator, edges: *std.ArrayList(Edge), xs: []const f32, ys: []const f32, half_width: f32) Allocator.Error!void {
    const hw: f64 = half_width;
    var at: usize = 0;
    while (nextPiece(xs, ys, &at)) |piece| {
        var last: ?[2]f64 = null;
        // A closed line visits its first segment again for the corner.
        const again: usize = if (piece.closed(xs, ys)) 1 else 0;
        for (piece.first..piece.last + again) |k| {
            const i = if (k == piece.last) piece.first else k;
            const a: [2]f64 = .{ xs[i], ys[i] };
            const dx = xs[i + 1] - a[0];
            const dy = ys[i + 1] - a[1];
            const length = std.math.hypot(dx, dy);
            if (!(length > 1e-9)) continue;
            const u: [2]f64 = .{ dx / length, dy / length };
            defer last = u;
            const v = last orelse continue;
            const dot = v[0] * u[0] + v[1] * u[1];
            // Nearly straight joints have no visible corner.
            if (dot > 0.9999 or 2 > miter_limit * miter_limit * (1 + dot)) continue;
            // The corner is on the outside of the turn.
            const side: f64 = if (v[0] * u[1] - v[1] * u[0] > 0) -hw else hw;
            const m: [2]f64 = .{ -v[1] * side, v[0] * side };
            const n: [2]f64 = .{ -u[1] * side, u[0] * side };
            const f = 1 / (1 + dot);
            try outline.addConvex(edges, gpa, &.{
                a,
                .{ a[0] + m[0], a[1] + m[1] },
                .{ a[0] + (m[0] + n[0]) * f, a[1] + (m[1] + n[1]) * f },
                .{ a[0] + n[0], a[1] + n[1] },
            });
        }
    }
}
