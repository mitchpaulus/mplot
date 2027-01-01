//! Turns the data of one series into line, marker and box commands.
const std = @import("std");
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const spec = @import("spec.zig");
const data = @import("data.zig");
const kernels = @import("kernels/layout.zig");
const hot = @import("kernels.zig");
const crew = @import("crew.zig");
const simplify = @import("simplify.zig");
const Axis = @import("axis.zig").Axis;
const Allocator = std.mem.Allocator;

/// How a series is drawn, in pixels. Shared with its legend sample.
pub const Look = struct {
    color: geom.Color,
    line: bool,
    boxes: bool,
    marker: ?scene.MarkerShape,
    width: f32,
    dash: []const f32,
    marker_size: f32,

    /// `unit` is 1/384 inch. Nothing is wider than `limit`, and nothing much thinner than `pixel`.
    pub fn of(gpa: Allocator, s: *const spec.Series, unit: f32, pixel: f32, limit: f32) Allocator.Error!Look {
        const width = std.math.clamp(@as(f32, @floatFromInt(s.line_width)) * unit, 0.7 * pixel, @max(0.7 * pixel, limit));
        const marker: ?scene.MarkerShape = if (s.style == .scatter or s.style == .line) switch (s.marker) {
            .none => null,
            .circle => .circle,
            .filled_circle => .filled_circle,
            .square => .square,
            .filled_square => .filled_square,
            .plus => .plus,
        } else null;
        // Squares are a little smaller, so that all shapes look the same size.
        const size: f32 = switch (marker orelse .circle) {
            .square, .filled_square => 21,
            .circle, .filled_circle, .plus => 24,
        };
        return .{
            .color = s.color,
            .line = s.style == .line or s.style == .fstep,
            .boxes = s.style == .boxes,
            .marker = marker,
            .width = width,
            .dash = try dashes(gpa, s.dash, width, unit),
            .marker_size = @max(@max(size * unit, 3 * pixel), width * 3),
        };
    }
};

/// On and off lengths for a dash setting. They grow with the line width, so wide lines keep their rhythm.
pub fn dashes(gpa: Allocator, dash: spec.Dash, width: f32, unit: f32) Allocator.Error![]const f32 {
    const d = @max(width, 3 * unit);
    const pattern = switch (dash) {
        .solid => return &.{},
        .dashed => "-",
        .pattern => |p| p,
    };
    var out: std.ArrayList(f32) = .empty;
    // A space before the first mark belongs at the end, since a pattern starts with a mark.
    var lead: f32 = 0;
    for (pattern) |c| {
        const on: f32 = switch (c) {
            '.' => 1,
            '-' => 5,
            '_' => 10,
            ' ' => {
                if (out.items.len == 0) lead += 3 * d else out.items[out.items.len - 1] += 3 * d;
                continue;
            },
            else => continue,
        };
        try out.appendSlice(gpa, &.{ on * d, 3 * d });
    }
    if (out.items.len > 0) out.items[out.items.len - 1] += lead;
    return out.items;
}

/// The plot area and the two axes a series is drawn on.
pub const Area = struct {
    rect: geom.Rect,
    x: Axis,
    y: Axis,
    /// Half the width of the frame.
    half_frame: f32,
    /// Width of thin borders.
    hairline: f32,

    pub fn px(a: Area, v: f64) f64 {
        return a.rect.x0 + a.x.fraction(v) * (@as(f64, a.rect.x1) - a.rect.x0);
    }
    pub fn py(a: Area, v: f64) f64 {
        return a.rect.y1 - a.y.fraction(v) * (@as(f64, a.rect.y1) - a.rect.y0);
    }

    fn mapX(a: Area, lo: f64, hi: f64) kernels.Map {
        return .{
            .v0 = a.x.lo,
            .scale = (@as(f64, a.rect.x1) - a.rect.x0) / (a.x.hi - a.x.lo),
            .p0 = a.rect.x0,
            .lo = lo,
            .hi = hi,
        };
    }
    fn mapY(a: Area, lo: f64, hi: f64) kernels.Map {
        return .{
            .v0 = a.y.lo,
            .scale = (@as(f64, a.rect.y0) - a.rect.y1) / (a.y.hi - a.y.lo),
            .p0 = a.rect.y1,
            .lo = lo,
            .hi = hi,
        };
    }
};

/// Adds the places where a line passes `x` to the extent.
pub fn extentAt(xs: []const f64, ys: []const f64, stepped: bool, x: f64, extent: *kernels.Extent) void {
    if (xs.len < 2) return;
    for (xs[0 .. xs.len - 1], xs[1..], 0..) |x0, x1, i| {
        if ((x0 < x) == (x1 < x)) continue;
        const y0 = ys[i];
        const y1 = ys[i + 1];
        // A step goes to its new height first.
        const y = if (stepped) y1 else y0 + (y1 - y0) * ((x - x0) / (x1 - x0));
        if (!std.math.isFinite(x1 - x0) or !std.math.isFinite(y0) or !std.math.isFinite(y)) continue;
        extent.* = extent.merge(.{ .x_min = x, .x_max = x, .y_min = y, .y_max = y });
    }
}

const Pixels = struct { xs: []f32, ys: []f32 };

/// Points that a thread handles at a time.
pub const part_len = 8 * block;

pub fn partCount(points: usize) usize {
    return std.math.divCeil(usize, points, part_len) catch unreachable;
}

/// The line and the markers of one series. `init`, then `map` for every part on any thread, then `emit`.
pub const Drawing = struct {
    look: Look,
    stepped: bool,
    xs: []const f64,
    ys: []const f64,
    extent: kernels.Extent,
    area: Area,
    /// No point is outside the plot area.
    inside: bool,
    /// Every point in pixels, for markers.
    points: ?Pixels = null,
    /// A line in pixels, reduced. Each part has a stretch of it with room for all of its points.
    line: ?Pixels = null,
    pieces: []Piece = &.{},

    /// What one part left in its stretch of `line`.
    const Piece = struct {
        len: usize = 0,
        /// The line has a gap before these points.
        gap: bool = false,
    };

    /// `extent` covers all points of the series.
    pub fn init(gpa: Allocator, look: Look, style: spec.Style, d: data.SeriesData, extent: kernels.Extent, a: Area) Allocator.Error!Drawing {
        const n = if (extent.empty()) 0 else @min(d.xs.len, d.ys.len);
        var self: Drawing = .{
            .look = look,
            .stepped = style == .fstep,
            .xs = d.xs[0..n],
            .ys = d.ys[0..n],
            .extent = extent,
            .area = a,
            .inside = a.x.contains(extent.x_min) and a.x.contains(extent.x_max) and
                a.y.contains(extent.y_min) and a.y.contains(extent.y_max),
        };
        if (look.marker != null) {
            self.points = try alloc(gpa, n);
        } else if (look.line and self.inside) {
            self.line = try alloc(gpa, n * self.pointsPerValue());
            self.pieces = try gpa.alloc(Piece, self.parts());
        }
        return self;
    }

    /// 0 if there is nothing to map ahead.
    pub fn parts(self: *const Drawing) usize {
        return if (self.points == null and self.line == null) 0 else partCount(self.xs.len);
    }

    fn pointsPerValue(self: *const Drawing) usize {
        return if (self.stepped) 2 else 1;
    }

    pub fn map(self: *const Drawing, part: usize) void {
        const from = part * part_len;
        const n = @min(part_len, self.xs.len - from);
        const xs = self.xs.ptr + from;
        const ys = self.ys.ptr + from;
        const a = self.area;
        const e = self.extent;
        if (self.line) |line| {
            const per = self.pointsPerValue();
            const out: Pixels = .{ .xs = line.xs[from * per ..][0 .. n * per], .ys = line.ys[from * per ..][0 .. n * per] };
            self.pieces[part] = self.reduce(from, n, out);
        } else if (self.points) |p| {
            if (self.inside) {
                hot.get().transform(xs, ys, n, &a.mapX(e.x_min, e.x_max), &a.mapY(e.y_min, e.y_max), p.xs.ptr + from, p.ys.ptr + from);
            } else {
                const sx = @abs(a.x.hi - a.x.lo) * 1e-9;
                const sy = @abs(a.y.hi - a.y.lo) * 1e-9;
                const mx = a.mapX(@min(a.x.lo, a.x.hi) - sx, @max(a.x.lo, a.x.hi) + sx);
                const my = a.mapY(@min(a.y.lo, a.y.hi) - sy, @max(a.y.lo, a.y.hi) + sy);
                hot.get().transformInside(xs, ys, n, &mx, &my, p.xs.ptr + from, p.ys.ptr + from);
            }
        }
    }

    /// Maps a part of a line to pixels and reduces it block by block, so that it never exists at full size in pixels.
    fn reduce(self: *const Drawing, from: usize, n: usize, out: Pixels) Piece {
        const mx = self.area.mapX(self.extent.x_min, self.extent.x_max);
        const my = self.area.mapY(self.extent.y_min, self.extent.y_max);
        var buffer: [6][block]f32 = undefined;
        const mapped: Pixels = .{ .xs = &buffer[0], .ys = &buffer[1] };
        const corners: Pixels = if (self.stepped) .{ .xs = @ptrCast(buffer[2..4]), .ys = @ptrCast(buffer[4..6]) } else mapped;
        var previous: ?f32 = null;
        if (self.stepped and from > 0) {
            hot.get().transform(self.xs.ptr + from - 1, self.ys.ptr + from - 1, 1, &mx, &my, mapped.xs.ptr, mapped.ys.ptr);
            if (!std.math.isNan(mapped.ys[0])) previous = mapped.xs[0];
        }
        var piece: Piece = .{};
        var start = from;
        while (start < from + n) : (start += block) {
            const size = @min(block, from + n - start);
            hot.get().transform(self.xs.ptr + start, self.ys.ptr + start, size, &mx, &my, mapped.xs.ptr, mapped.ys.ptr);
            const count = if (self.stepped) steps(mapped.xs[0..size], mapped.ys[0..size], corners, &previous) else size;
            var added = simplify.into(out.xs[piece.len..], out.ys[piece.len..], corners.xs[0..count], corners.ys[0..count], 1);
            // A reduced block leaves out a gap it starts with.
            if (std.math.isNan(corners.ys[0]) and (added == 0 or !std.math.isNan(out.ys[piece.len]))) {
                if (piece.len == 0) piece.gap = true else {
                    addGap(out, piece.len, piece.len, added);
                    added += 1;
                }
            }
            piece.len += added;
        }
        return piece;
    }

    /// Moves `len` points to one place after `to`, and puts a gap there.
    fn addGap(p: Pixels, to: usize, from: usize, len: usize) void {
        move(p, to + 1, from, len);
        p.xs[to] = 0;
        p.ys[to] = std.math.nan(f32);
    }

    fn move(p: Pixels, to: usize, from: usize, len: usize) void {
        @memmove(p.xs[to..][0..len], p.xs[from..][0..len]);
        @memmove(p.ys[to..][0..len], p.ys[from..][0..len]);
    }

    /// Puts what the parts have left next to each other.
    fn join(self: *const Drawing) simplify.Line {
        const line = self.line.?;
        var len: usize = 0;
        for (self.pieces, 0..) |piece, part| {
            const from = part * part_len * self.pointsPerValue();
            if (piece.gap and len > 0) {
                addGap(line, len, from, piece.len);
                len += 1;
            } else if (len != from) move(line, len, from, piece.len);
            len += piece.len;
        }
        return .{ .xs = line.xs[0..len], .ys = line.ys[0..len] };
    }

    /// Adds the line, if the series has one, and then its markers.
    pub fn emit(self: *const Drawing, gpa: Allocator, out: *scene.Scene) Allocator.Error!void {
        if (self.xs.len == 0) return;
        const look = self.look;
        if (look.line) {
            const line: simplify.Line = if (!self.inside) blk: {
                const p = try clipped(gpa, self.xs, self.ys, self.area, self.stepped, look.width);
                break :blk try simplify.polyline(gpa, p.xs, p.ys, 1);
            } else if (self.points) |p|
                try simplify.polyline(gpa, p.xs, p.ys, 1)
            else
                self.join();
            if (line.xs.len > 0) try out.commands.append(gpa, .{ .polyline = .{
                .xs = line.xs,
                .ys = line.ys,
                .width = look.width,
                .color = look.color,
                .dash = look.dash,
                .clip = if (self.inside) null else clipRect(self.area, self.extent, look.width),
            } });
            if (look.marker == null) try drawDots(gpa, out, look, line);
        }
        if (look.marker) |shape| try out.commands.append(gpa, .{ .markers = .{
            .xs = self.points.?.xs,
            .ys = self.points.?.ys,
            .shape = shape,
            .size = look.marker_size,
            .stroke_width = look.width,
            .color = look.color,
        } });
    }
};

/// Draws points between two gaps, which a line leaves out.
fn drawDots(gpa: Allocator, out: *scene.Scene, look: Look, line: simplify.Line) Allocator.Error!void {
    var xs: std.ArrayList(f32) = .empty;
    var ys: std.ArrayList(f32) = .empty;
    const n = line.ys.len;
    for (line.xs, line.ys, 0..) |x, y, i| {
        if (std.math.isNan(y)) continue;
        if (i > 0 and !std.math.isNan(line.ys[i - 1])) continue;
        if (i + 1 < n and !std.math.isNan(line.ys[i + 1])) continue;
        try xs.append(gpa, x);
        try ys.append(gpa, y);
    }
    if (xs.items.len == 0) return;
    try out.commands.append(gpa, .{ .markers = .{
        .xs = xs.items,
        .ys = ys.items,
        .shape = .filled_circle,
        .size = 2 * look.width,
        .stroke_width = look.width,
        .color = look.color,
    } });
}

/// Whether the series puts anything into a rectangle. Long series are sampled, so a thin spike can go unnoticed.
pub fn covers(look: Look, d: data.SeriesData, box_width: f64, a: Area, r: geom.Rect) bool {
    const n = @min(d.xs.len, d.ys.len);
    const stride = @max(1, n / 1024);
    const reach = if (look.marker != null) look.marker_size / 2 else look.width / 2;
    const box = [4]f64{ r.x0 - reach, r.y0 - reach, r.x1 + reach, r.y1 + reach };
    const half = @abs(a.px(box_width) - a.px(0)) / 2;
    var previous: ?[2]f64 = null;
    var i: usize = 0;
    while (i < n) : (i += stride) {
        const p = [2]f64{ a.px(d.xs[i]), a.py(d.ys[i]) };
        if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) {
            previous = null;
            continue;
        }
        if (look.boxes) {
            const base = a.py(0);
            if (p[0] + half > box[0] and p[0] - half < box[2] and @min(p[1], base) < box[3] and @max(p[1], base) > box[1]) return true;
            continue;
        }
        const from = if (look.line) previous orelse p else p;
        if (crosses(from, p, box)) return true;
        previous = p;
    }
    return false;
}

/// Whether a segment touches a box of `x0, y0, x1, y1`.
pub fn crosses(p: [2]f64, q: [2]f64, box: [4]f64) bool {
    var t0: f64 = 0;
    var t1: f64 = 1;
    for (0..2) |i| {
        const d = q[i] - p[i];
        if (d == 0) {
            if (p[i] < box[i] or p[i] > box[i + 2]) return false;
            continue;
        }
        const a = (box[i] - p[i]) / d;
        const b = (box[i + 2] - p[i]) / d;
        t0 = @max(t0, @min(a, b));
        t1 = @min(t1, @max(a, b));
    }
    return t0 <= t1;
}

fn alloc(gpa: Allocator, n: usize) Allocator.Error!Pixels {
    const p: Pixels = .{ .xs = try gpa.alloc(f32, n), .ys = try gpa.alloc(f32, n) };
    if (n > part_len and crew.awake() > 0) for ([_][]f32{ p.xs, p.ys }) |v| crew.useSmallPages(std.mem.sliceAsBytes(v));
    return p;
}

/// Cuts lines at the inner edge of the frame on sides where data goes on beyond it. On the other sides a line
/// along the edge keeps its full width.
fn clipRect(a: Area, e: kernels.Extent, width: f32) geom.Rect {
    const r = a.rect;
    const x_low = a.x.contains(e.x_min);
    const x_high = a.x.contains(e.x_max);
    const y_low = a.y.contains(e.y_min);
    const y_high = a.y.contains(e.y_max);
    const flip_x = a.x.lo > a.x.hi;
    const flip_y = a.y.lo > a.y.hi;
    const in = a.half_frame;
    return .{
        .x0 = if (if (flip_x) x_high else x_low) r.x0 - width else r.x0 + in,
        .x1 = if (if (flip_x) x_low else x_high) r.x1 + width else r.x1 - in,
        .y0 = if (if (flip_y) y_low else y_high) r.y0 - width else r.y0 + in,
        .y1 = if (if (flip_y) y_high else y_low) r.y1 + width else r.y1 - in,
    };
}

/// Points handled at a time. Small enough that the working buffers stay in the cache.
const block = 4096;

/// Adds the corner of each step: up or down first, then across. `previous` is the x of the last point, if the line
/// goes on from it. Returns the number of points written.
fn steps(xs: []const f32, ys: []const f32, out: Pixels, previous: *?f32) usize {
    var n: usize = 0;
    for (xs, ys) |x, y| {
        const gap = std.math.isNan(y);
        if (previous.*) |from| if (!gap) {
            out.xs[n] = from;
            out.ys[n] = y;
            n += 1;
        };
        out.xs[n] = x;
        out.ys[n] = y;
        n += 1;
        previous.* = if (gap) null else x;
    }
    return n;
}

/// Maps a line that leaves the plot area, keeping only the parts near it. Working at full precision here
/// keeps slopes right however far away the next point is.
fn clipped(gpa: Allocator, xs: []const f64, ys: []const f64, a: Area, stepped: bool, width: f32) Allocator.Error!Pixels {
    const margin = 4 * @as(f64, width) + 8;
    var c: Clipper = .{
        .gpa = gpa,
        .x0 = a.rect.x0 - margin,
        .y0 = a.rect.y0 - margin,
        .x1 = a.rect.x1 + margin,
        .y1 = a.rect.y1 + margin,
    };
    const everything = std.math.floatMax(f64);
    const mx = a.mapX(-everything, everything);
    const my = a.mapY(-everything, everything);
    var i: usize = 0;
    while (i < xs.len) : (i += 1) {
        if (i % skip_block == 0) {
            // Blocks entirely to one side of the area add nothing.
            while (xs.len - i > skip_block and c.skips(xs[i..][0..skip_block], ys[i..][0..skip_block], mx, my)) i += skip_block;
        }
        const x = xs[i];
        const y = ys[i];
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) {
            try c.end();
            continue;
        }
        const px = far(x, mx);
        const py = far(y, my);
        if (stepped) if (c.previous) |p| try c.to(p.x, py);
        try c.to(px, py);
    }
    try c.end();
    return .{ .xs = c.xs.items, .ys = c.ys.items };
}

/// Pixel position, far enough away that the clamp does not show and near enough for finite products.
fn far(v: f64, m: kernels.Map) f64 {
    return std.math.clamp((v - m.v0) * m.scale + m.p0, -1e15, 1e15);
}

const skip_block = 256;

const Clipper = struct {
    gpa: Allocator,
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,
    xs: std.ArrayList(f32) = .empty,
    ys: std.ArrayList(f32) = .empty,
    previous: ?Position = null,
    /// The last point added is the end of the previous segment.
    joined: bool = false,

    /// `alone` while nothing leads to the position.
    const Position = struct { x: f64, y: f64, code: u4, alone: bool };

    fn add(c: *Clipper, x: f64, y: f64) Allocator.Error!void {
        try c.xs.append(c.gpa, @floatCast(x));
        try c.ys.append(c.gpa, @floatCast(y));
    }

    fn outside(c: *const Clipper, x: f64, y: f64) u4 {
        return @as(u4, @intFromBool(x < c.x0)) | @as(u4, @intFromBool(x > c.x1)) << 1 |
            @as(u4, @intFromBool(y < c.y0)) << 2 | @as(u4, @intFromBool(y > c.y1)) << 3;
    }

    /// Passes over a block if it lies, along with the point before it, beyond one side of the area.
    fn skips(c: *Clipper, xs: *const [skip_block]f64, ys: *const [skip_block]f64, mx: kernels.Map, my: kernels.Map) bool {
        var e: kernels.Extent = undefined;
        hot.get().extent(xs, ys, skip_block, -std.math.inf(f64), std.math.inf(f64), &e);
        if (!e.empty()) {
            const before = if (c.previous) |p| p.code else 0b1111;
            const both = before & c.outside(far(e.x_min, mx), far(e.y_min, my)) & c.outside(far(e.x_max, mx), far(e.y_max, my));
            if (both == 0) return false;
        }
        const x = xs[skip_block - 1];
        const y = ys[skip_block - 1];
        c.joined = false;
        c.previous = null;
        if (std.math.isFinite(x) and std.math.isFinite(y)) {
            const px = far(x, mx);
            const py = far(y, my);
            c.previous = .{ .x = px, .y = py, .code = c.outside(px, py), .alone = false };
        }
        return true;
    }

    /// Ends the line. A line of one point leaves that point.
    fn end(c: *Clipper) Allocator.Error!void {
        const p = c.previous orelse return;
        c.previous = null;
        c.joined = false;
        if (!p.alone or p.code != 0) return;
        if (c.xs.items.len > 0) try c.add(0, std.math.nan(f64));
        try c.add(p.x, p.y);
    }

    fn to(c: *Clipper, x: f64, y: f64) Allocator.Error!void {
        const code = c.outside(x, y);
        const p = c.previous orelse {
            c.joined = false;
            c.previous = .{ .x = x, .y = y, .code = code, .alone = true };
            return;
        };
        defer c.previous = .{ .x = x, .y = y, .code = code, .alone = false };
        if (p.code & code != 0) {
            c.joined = false;
            return;
        }
        var t0: f64 = 0;
        var t1: f64 = 1;
        if (p.code | code != 0) {
            const dx = x - p.x;
            const dy = y - p.y;
            for ([_][2]f64{
                .{ -dx, p.x - c.x0 }, .{ dx, c.x1 - p.x },
                .{ -dy, p.y - c.y0 }, .{ dy, c.y1 - p.y },
            }) |side| {
                if (side[0] < 0) t0 = @max(t0, side[1] / side[0]);
                if (side[0] > 0) t1 = @min(t1, side[1] / side[0]);
            }
            if (t0 > t1) {
                c.joined = false;
                return;
            }
        }
        if (!c.joined or t0 > 0) {
            if (c.xs.items.len > 0) try c.add(0, std.math.nan(f64));
            try c.add(p.x + (x - p.x) * t0, p.y + (y - p.y) * t0);
        }
        if (t1 < 1) try c.add(p.x + (x - p.x) * t1, p.y + (y - p.y) * t1) else try c.add(x, y);
        c.joined = t1 == 1;
    }
};

/// Width of the boxes in x units: as set, otherwise the smallest gap between neighboring x values.
pub fn boxWidth(gpa: Allocator, s: *const spec.Series, d: data.SeriesData, e: kernels.Extent, time: bool) Allocator.Error!f64 {
    const single: f64 = if (time) 86400 else 1;
    if (s.bin_size) |b| {
        const w = @abs(b.toFloat());
        if (w > 0) return w;
    }
    if (e.empty() or d.xs.len < 2) return single;
    var sorted = false;
    const least = (e.x_max - e.x_min) * 1e-7;
    const gap = hot.get().smallestGap(d.xs.ptr, d.xs.len, &sorted);
    if (sorted and gap > least and std.math.isFinite(gap)) return gap;

    // Out of order, or with values that differ by rounding errors only.
    var xs: std.ArrayList(f64) = try .initCapacity(gpa, d.xs.len);
    for (d.xs) |x| if (std.math.isFinite(x)) xs.appendAssumeCapacity(x);
    if (!sorted) std.mem.sortUnstable(f64, xs.items, {}, std.sort.asc(f64));
    var smallest = std.math.inf(f64);
    if (xs.items.len > 1) for (xs.items[1..], xs.items[0 .. xs.items.len - 1]) |x, before| {
        if (x - before > least) smallest = @min(smallest, x - before);
    };
    return if (std.math.isFinite(smallest)) smallest else single;
}

/// Draws boxes from zero, `width` wide in x units, with a thin black border.
pub fn drawBoxes(gpa: Allocator, out: *scene.Scene, look: Look, d: data.SeriesData, width: f64, a: Area) Allocator.Error!void {
    const r = a.rect;
    const n = @min(d.xs.len, d.ys.len);
    const wide: f64 = @abs(a.px(a.x.lo + width) - a.px(a.x.lo));
    const columns: usize = @intFromFloat(@max(1, r.width()) + 1);
    if (wide < 1 and n > columns) return drawDenseBoxes(gpa, out, look, d.xs[0..n], d.ys[0..n], a, columns);

    const bordered = wide > 4 * a.hairline;
    const zero = std.math.clamp(a.py(0), r.y0, r.y1);
    var xs: std.ArrayList(f32) = .empty;
    var ys: std.ArrayList(f32) = .empty;
    for (d.xs[0..n], d.ys[0..n]) |x, y| {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) continue;
        const p = a.px(x - width / 2);
        const q = a.px(x + width / 2);
        const left = @min(p, q);
        const right = @max(p, q);
        const top = a.py(y);
        if (!(right > r.x0 and left < r.x1)) continue;
        const box: geom.Rect = .{
            .x0 = @floatCast(@max(left, r.x0)),
            .x1 = @floatCast(@min(@max(right, left + 0.5), r.x1)),
            .y0 = @floatCast(std.math.clamp(@min(top, zero), r.y0, r.y1)),
            .y1 = @floatCast(std.math.clamp(@max(top, zero), r.y0, r.y1)),
        };
        if (box.y1 > box.y0) try out.commands.append(gpa, .{ .fill_rect = .{ .rect = box, .color = look.color } });
        if (!bordered) continue;
        // Starts in the middle of a side, so that all four corners are joined. Sides beyond the frame are left open
        // by pushing them out of the clip.
        const beyond = 4 * a.hairline;
        const bx0 = if (left < r.x0) r.x0 - beyond else box.x0;
        const bx1 = if (right > r.x1) r.x1 + beyond else box.x1;
        const by0 = if (@min(top, zero) < r.y0) r.y0 - beyond else box.y0;
        const by1 = if (@max(top, zero) > r.y1) r.y1 + beyond else box.y1;
        const mid = (bx0 + bx1) / 2;
        try xs.appendSlice(gpa, &.{ mid, bx1, bx1, bx0, bx0, mid, 0 });
        try ys.appendSlice(gpa, &.{ by1, by1, by0, by0, by1, by1, std.math.nan(f32) });
    }
    if (xs.items.len > 0) try out.commands.append(gpa, .{ .polyline = .{
        .xs = xs.items,
        .ys = ys.items,
        .width = a.hairline,
        .color = .black,
        .join = .miter,
        .snap = true,
        .clip = grown(r, a.half_frame),
    } });
}

fn grown(r: geom.Rect, by: f32) geom.Rect {
    return .{ .x0 = r.x0 - by, .y0 = r.y0 - by, .x1 = r.x1 + by, .y1 = r.y1 + by };
}

/// Boxes narrower than a pixel: one rectangle per pixel column, from the lowest to the highest box in it.
fn drawDenseBoxes(gpa: Allocator, out: *scene.Scene, look: Look, xs: []const f64, ys: []const f64, a: Area, columns: usize) Allocator.Error!void {
    const r = a.rect;
    const zero: f32 = @floatCast(std.math.clamp(a.py(0), r.y0, r.y1));
    const tops = try gpa.alloc(f32, columns);
    const bottoms = try gpa.alloc(f32, columns);
    @memset(tops, zero);
    @memset(bottoms, zero);
    // Values beyond the y range are drawn up to its edge.
    const mx = a.mapX(@min(a.x.lo, a.x.hi), @max(a.x.lo, a.x.hi));
    const my = a.mapY(@min(a.y.lo, a.y.hi), @max(a.y.lo, a.y.hi));
    const p = try alloc(gpa, block);
    var start: usize = 0;
    while (start < xs.len) : (start += block) {
        const n: usize = @min(block, xs.len - start);
        hot.get().transform(xs.ptr + start, ys.ptr + start, n, &mx, &my, p.xs.ptr, p.ys.ptr);
        for (p.xs[0..n], p.ys[0..n], xs[start..][0..n]) |x, y, value| {
            if (std.math.isNan(y) or value < mx.lo or value > mx.hi) continue;
            const i = @min(columns - 1, std.math.lossyCast(usize, x - r.x0));
            tops[i] = @min(tops[i], y);
            bottoms[i] = @max(bottoms[i], y);
        }
    }
    for (tops, bottoms, 0..) |top, bottom, i| {
        if (top == bottom) continue;
        const x0 = r.x0 + @as(f32, @floatFromInt(i));
        if (x0 >= r.x1) break;
        try out.commands.append(gpa, .{ .fill_rect = .{
            .rect = .{ .x0 = x0, .x1 = @min(x0 + 1, r.x1), .y0 = top, .y1 = bottom },
            .color = look.color,
        } });
    }
}

const testing = std.testing;

fn testArea() Area {
    return .{
        .rect = .{ .x0 = 100, .y0 = 50, .x1 = 1100, .y1 = 650 },
        .x = .{ .lo = 0, .hi = 10 },
        .y = .{ .lo = 0, .hi = 1 },
        .half_frame = 1,
        .hairline = 1,
    };
}

test "dash patterns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try testing.expectEqual(0, (try dashes(gpa, .solid, 4, 1)).len);
    try testing.expectEqualSlices(f32, &.{ 20, 12 }, try dashes(gpa, .dashed, 4, 1));
    try testing.expectEqualSlices(f32, &.{ 4, 12, 40, 24 }, try dashes(gpa, .{ .pattern = "._ " }, 4, 1));
    try testing.expectEqualSlices(f32, &.{ 20, 24 }, try dashes(gpa, .{ .pattern = " -" }, 4, 1));
    try testing.expectEqual(0, (try dashes(gpa, .{ .pattern = "  " }, 4, 1)).len);
}

test "clipping keeps the slope of a line to a far point" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = testArea();
    const p = try clipped(arena.allocator(), &.{ 0, 1, 2 }, &.{ 0, 1e9, 0 }, a, false, 4);
    // Up out of the area, a gap, and back down.
    try testing.expectEqual(5, p.xs.len);
    try testing.expectEqual(100, p.xs[0]);
    try testing.expectApproxEqAbs(100, p.xs[1], 0.01);
    try testing.expect(std.math.isNan(p.ys[2]));
    try testing.expectApproxEqAbs(300, p.xs[3], 0.01);
    try testing.expectEqual(650, p.ys[4]);
}

test "clipping stays near the area for any input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    const special = [_]f64{ std.math.nan(f64), std.math.inf(f64), -1e308, 1e308, 0, 5, 10, 0.5 };
    for (0..300) |_| {
        var xs: [40]f64 = undefined;
        var ys: [40]f64 = undefined;
        for (&xs, &ys) |*x, *y| {
            x.* = if (r.int(u3) == 0) special[r.int(u3)] else r.float(f64) * 30 - 10;
            y.* = if (r.int(u3) == 0) special[r.int(u3)] else r.float(f64) * 3 - 1;
        }
        for ([_]bool{ false, true }) |stepped| {
            const p = try clipped(arena.allocator(), &xs, &ys, testArea(), stepped, 2);
            for (p.xs, p.ys) |x, y| {
                if (std.math.isNan(y)) continue;
                try testing.expect(x >= 80 and x <= 1120 and y >= 30 and y <= 670);
            }
        }
    }
}

test "steps go vertically first" {
    const xs = [_]f32{ 0, 1, 2, 3 };
    const ys = [_]f32{ 5, 6, std.math.nan(f32), 7 };
    var out_x: [8]f32 = undefined;
    var out_y: [8]f32 = undefined;
    var previous: ?f32 = null;
    const n = steps(&xs, &ys, .{ .xs = &out_x, .ys = &out_y }, &previous);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 1, 2, 3 }, out_x[0..n]);
    try testing.expectEqual(6, out_y[1]);
    try testing.expectEqual(3, previous);
}

/// Lowest and highest y in every pixel column, and the number of breaks between points.
fn summary(gpa: Allocator, xs: []const f32, ys: []const f32) ![]f32 {
    const out = try gpa.alloc(f32, 2 * 1200 + 1);
    @memset(out, 0);
    for (0..1200) |i| out[2 * i] = 1e9;
    var broken = false;
    var any = false;
    for (xs, ys) |x, y| {
        if (std.math.isNan(y)) {
            broken = true;
            continue;
        }
        if (broken and any) out[2400] += 1;
        broken = false;
        any = true;
        const c: usize = @intFromFloat(x);
        out[2 * c] = @min(out[2 * c], y);
        out[2 * c + 1] = @max(out[2 * c + 1], y);
    }
    return out;
}

fn testLineOf(gpa: Allocator, xs: []const f64, ys: []const f64, a: Area, style: spec.Style) !simplify.Line {
    const look = try Look.of(gpa, &(try testLine(gpa)), 1, 1, 100);
    const all: kernels.Extent = .{ .x_min = 0, .x_max = 10, .y_min = 0, .y_max = 1 };
    const drawing: Drawing = try .init(gpa, look, style, .{ .xs = xs, .ys = ys }, all, a);
    for (0..drawing.parts()) |part| drawing.map(part);
    return drawing.join();
}

test "reducing in blocks keeps every column and every gap" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const a = testArea();
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    for ([_]usize{ 1, 300, block - 1, block, block + 1, 5 * block + 77, 3 * part_len + 5 }) |n| for ([_]bool{ false, true }) |gaps| {
        const xs = try gpa.alloc(f64, n);
        const ys = try gpa.alloc(f64, n);
        for (xs, ys, 0..) |*x, *y, i| {
            x.* = @as(f64, @floatFromInt(i)) * 10 / @as(f64, @floatFromInt(n));
            // Gaps around the ends of blocks as well as anywhere else.
            const near = @min(i % block, block - i % block) < 3;
            y.* = if (gaps and (near or r.int(u8) < 2)) std.math.nan(f64) else r.float(f64);
        }
        const p = try alloc(gpa, n);
        const mx = a.mapX(0, 10);
        const my = a.mapY(0, 1);
        hot.get().transform(xs.ptr, ys.ptr, n, &mx, &my, p.xs.ptr, p.ys.ptr);
        const got = try testLineOf(gpa, xs, ys, a, .line);
        try testing.expectEqualSlices(f32, try summary(gpa, p.xs, p.ys), try summary(gpa, got.xs, got.ys));

        // The corners of steps, worked out on the whole line at once.
        const corners = try alloc(gpa, 2 * n);
        var previous: ?f32 = null;
        const count = steps(p.xs, p.ys, corners, &previous);
        const stepped = try testLineOf(gpa, xs, ys, a, .fstep);
        try testing.expectEqualSlices(f32, try summary(gpa, corners.xs[0..count], corners.ys[0..count]), try summary(gpa, stepped.xs, stepped.ys));
    };
}

test "skipping blocks while clipping changes nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const a = testArea();
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    for (0..40) |round| {
        const n = 3000;
        const xs = try gpa.alloc(f64, n);
        const ys = try gpa.alloc(f64, n);
        for (xs, ys, 0..) |*x, *y, i| {
            x.* = @as(f64, @floatFromInt(i)) * 0.1 - 120;
            y.* = 3 * @sin(x.* / 9) + r.float(f64) * 0.2;
            if (round % 2 == 1 and r.int(u6) == 0) y.* = std.math.nan(f64);
        }
        if (round % 3 == 0) std.mem.swap([]f64, @constCast(&xs), @constCast(&ys));
        const got = try clipped(gpa, xs, ys, a, round % 4 == 0, 2);
        // One point at a time never skips.
        var c: Clipper = .{ .gpa = gpa, .x0 = 84, .y0 = 34, .x1 = 1116, .y1 = 666 };
        const mx = a.mapX(0, 1);
        const my = a.mapY(0, 1);
        for (xs, ys) |x, y| {
            if (!std.math.isFinite(y) or !std.math.isFinite(x)) {
                try c.end();
                continue;
            }
            if (round % 4 == 0) if (c.previous) |p| try c.to(p.x, far(y, my));
            try c.to(far(x, mx), far(y, my));
        }
        try c.end();
        try testing.expectEqualSlices(f32, c.xs.items, got.xs);
        try testing.expectEqualSlices(u32, @ptrCast(c.ys.items), @ptrCast(got.ys));
    }
}

test "a point between two gaps is a dot" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const nan = std.math.nan(f64);
    const look = try Look.of(gpa, &(try testLine(gpa)), 1, 1, 100);
    for ([_]f64{ 1, 900 }) |far_x| {
        // The second round has a point outside the area.
        const d: data.SeriesData = .{ .xs = &.{ 1, 2, 3, 4, 5, 6, far_x }, .ys = &.{ 1, 1, nan, 1, nan, 1, 1 } };
        var e: kernels.Extent = undefined;
        hot.get().extent(d.xs.ptr, d.ys.ptr, d.xs.len, -std.math.inf(f64), std.math.inf(f64), &e);
        var out: scene.Scene = .{ .width = 1200, .height = 700, .dpi = 96 };
        const drawing: Drawing = try .init(gpa, look, .line, d, e, testArea());
        for (0..drawing.parts()) |part| drawing.map(part);
        try drawing.emit(gpa, &out);
        try testing.expectEqual(2, out.commands.items.len);
        try testing.expectEqual(1, out.commands.items[1].markers.xs.len);
    }
}

test covers {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const look = try Look.of(arena.allocator(), &(try testLine(arena.allocator())), 1, 1, 100);
    const a = testArea();
    const d: data.SeriesData = .{ .xs = &.{ a.x.lo, a.x.hi }, .ys = &.{ a.y.lo, a.y.hi } };
    const r = a.rect;
    const mid: geom.Point = .{ .x = (r.x0 + r.x1) / 2, .y = (r.y0 + r.y1) / 2 };
    try testing.expect(covers(look, d, 0, a, .{ .x0 = mid.x - 5, .y0 = mid.y - 5, .x1 = mid.x + 5, .y1 = mid.y + 5 }));
    try testing.expect(!covers(look, d, 0, a, .{ .x0 = r.x0 + 5, .y0 = r.y0 + 5, .x1 = mid.x - 20, .y1 = mid.y - 20 }));
}

fn testLine(gpa: Allocator) !spec.Series {
    const resolve = @import("resolve.zig");
    return (try resolve.resolveSeries(gpa, &(try @import("parser.zig").parse(gpa, "line y 2", null, &.{})).plots[0]))[0];
}
