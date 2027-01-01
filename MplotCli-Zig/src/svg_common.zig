//! What the svg and eps writers share: buffered number output, rounding to the output grid,
//! walking a polyline with clipping to a safe range, and a table of the glyphs in use.
const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const font = @import("font.zig");
const kernel = @import("kernels/svg.zig");
const hot = @import("kernels.zig");

/// Own buffer in front of the writer, so the number code can write without checking every byte.
pub const Out = struct {
    w: *std.Io.Writer,
    buf: []u8,
    n: usize = 0,
    /// Bytes since the last newline that are no longer in `buf`.
    line_carry: usize = 0,
    line_start: usize = 0,

    pub const room = 256;
    /// What is left at least after `text`.
    pub const slack = 64;

    pub fn init(gpa: Allocator, w: *std.Io.Writer) Allocator.Error!Out {
        return .{ .w = w, .buf = try gpa.alloc(u8, 64 * 1024) };
    }
    /// Makes sure that `room` bytes can be written.
    pub inline fn reserve(o: *Out) std.Io.Writer.Error!void {
        try o.reserveAtLeast(room + slack);
    }
    /// `count` may be up to the size of the buffer.
    pub inline fn reserveAtLeast(o: *Out, count: usize) std.Io.Writer.Error!void {
        if (o.buf.len - o.n < count) try o.flush();
    }
    pub fn flush(o: *Out) std.Io.Writer.Error!void {
        try o.w.writeAll(o.buf[0..o.n]);
        o.line_carry += o.n - o.line_start;
        o.line_start = 0;
        o.n = 0;
    }
    pub inline fn byte(o: *Out, c: u8) void {
        o.buf[o.n] = c;
        o.n += 1;
    }
    pub fn text(o: *Out, s: []const u8) std.Io.Writer.Error!void {
        const last_newline = std.mem.findScalarLast(u8, s, '\n');
        if (s.len > room) {
            try o.flush();
            o.line_carry = if (last_newline) |at| s.len - at - 1 else o.line_carry + s.len;
            return o.w.writeAll(s);
        }
        try o.reserve();
        @memcpy(o.buf[o.n..][0..s.len], s);
        if (last_newline) |at| {
            o.line_start = o.n + at + 1;
            o.line_carry = 0;
        }
        o.n += s.len;
    }
    pub fn print(o: *Out, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
        var tmp: [room]u8 = undefined;
        // Only numbers and short constants are printed this way.
        const s = std.fmt.bufPrint(&tmp, fmt, args) catch return error.WriteFailed;
        try o.text(s);
    }
    pub fn newline(o: *Out) std.Io.Writer.Error!void {
        try o.reserve();
        o.byte('\n');
        o.line_start = o.n;
        o.line_carry = 0;
    }
    pub inline fn column(o: *const Out) usize {
        return o.line_carry + o.n - o.line_start;
    }
    /// Digits of a whole number.
    pub inline fn digits(o: *Out, value: u64) void {
        _ = o.decimal(value, 0);
    }
    pub inline fn integer(o: *Out, value: i64) void {
        if (value < 0) o.byte('-');
        o.digits(@abs(value));
    }
    /// A number in general places, such as a width, with up to three decimals.
    pub fn number(o: *Out, value: f64) std.Io.Writer.Error!void {
        try o.reserve();
        const q = quantize(std.math.clamp(finiteOr(value, 0), -1e9, 1e9), 1000);
        if (q < 0) o.byte('-');
        _ = o.decimal(@abs(q), 3);
    }
    /// value / 10^places without needless zeros. Returns whether it has a decimal point.
    pub inline fn decimal(o: *Out, value: u64, comptime places: u8) bool {
        if (value >= 1_000_000) {
            @branchHint(.cold);
            o.n += longNumber(o.buf[o.n..].ptr, value / 1000);
            return o.packed4(short_numbers[places][1000 + @as(usize, @intCast(value % 1000))]);
        }
        // No branch on the number of digits, which is hard to predict in real data.
        const small: u32 = @intCast(value);
        const high = small / 1000;
        _ = o.packed4(leading_digits[high]);
        const start: usize = if (high != 0) 1000 else 0;
        return o.packed4(short_numbers[places][start + small % 1000]);
    }
    pub inline fn packed4(o: *Out, text4: u32) bool {
        std.mem.writeInt(u32, o.buf[o.n..][0..4], text4 & 0x7f7f7f7f, .little);
        o.n += 4 - @clz(text4) / 8;
        return text4 & point_flag != 0;
    }
};

fn longNumber(to: [*]u8, value: u64) usize {
    return (std.fmt.bufPrint(to[0..20], "{d}", .{value}) catch unreachable).len;
}

/// Set in a table entry whose number has a decimal point.
pub const point_flag = 0x80;

/// The text of every number below 1000, read as having as many decimals as the first index says. It is packed
/// into 32 bits with the first character lowest and zeros after the last. The second thousand keeps leading
/// zeros, for the end of a longer number.
pub const short_numbers: [4][2000]u32 = blk: {
    @setEvalBranchQuota(400_000);
    var all: [4][2000]u32 = undefined;
    for (&all, 0..) |*table, places| {
        for (0..1000) |value| {
            table[value] = shortNumber(value, places, false);
            table[1000 + value] = shortNumber(value, places, true);
        }
    }
    break :blk all;
};

/// Like the first thousand for whole numbers, with nothing for zero.
const leading_digits: [1000]u32 = blk: {
    var table: [1000]u32 = short_numbers[0][0..1000].*;
    table[0] = 0;
    break :blk table;
};

fn shortNumber(value: u32, places: usize, keep_zeros: bool) u32 {
    const all_digits = [3]u32{ '0' + value / 100, '0' + value / 10 % 10, '0' + value % 10 };
    const whole = 3 - places;
    var end: usize = 3;
    while (end > whole and all_digits[end - 1] == '0') end -= 1;
    var result: u32 = 0;
    var shift: u6 = 0;
    for (all_digits[0..end], 0..) |digit, i| {
        if (i == whole) {
            result |= '.' << @intCast(shift);
            shift += 8;
        }
        if (i < whole and shift == 0 and digit == '0' and !keep_zeros) continue;
        result |= digit << @intCast(shift);
        shift += 8;
    }
    if (result == 0 and !keep_zeros) result = '0';
    return if (end > whole) result | point_flag else result;
}

pub fn finiteOr(value: f64, other: f64) f64 {
    return if (std.math.isFinite(value)) value else other;
}

/// Rounds to the nearest multiple of 1 / scale and returns the multiple. |value * scale| has to be below 2^43.
pub inline fn quantize(value: f64, scale: f64) i64 {
    // The offset makes the sum positive, where cutting off the fraction rounds down.
    const offset = 1 << 44;
    return @as(i64, @intFromFloat(value * scale + (offset + 0.5))) - offset;
}

/// How coordinates are rounded for one image.
pub const Grid = struct {
    /// Decimals of a pixel.
    places: u8,
    /// 10^places
    scale: f64,
    canvas: geom.Rect,

    /// Keeps the rounding error below 1/5000 inch.
    pub fn init(s: *const scene.Scene) Grid {
        const dpi = pixelsPerInch(s);
        const places: u8 = if (dpi >= 2500) 0 else if (dpi >= 250) 1 else if (dpi >= 25) 2 else 3;
        return .{
            .places = places,
            .scale = std.math.pow(f64, 10, @floatFromInt(places)),
            .canvas = .{ .x0 = 0, .y0 = 0, .x1 = @floatFromInt(s.width), .y1 = @floatFromInt(s.height) },
        };
    }
    pub inline fn at(g: Grid, value: f64) i64 {
        return quantize(value, g.scale);
    }
    /// Lines are cut to this area before they are written. It reaches far enough that a cut is never
    /// visible, and keeps numbers in a range that every viewer handles.
    pub fn guard(g: Grid, line_width: f32) geom.Rect {
        const margin = 1000 + @max(g.canvas.x1, g.canvas.y1) + 8 * @min(line_width, 1e6);
        return .{ .x0 = -margin, .y0 = -margin, .x1 = g.canvas.x1 + margin, .y1 = g.canvas.y1 + margin };
    }
};

pub fn pixelsPerInch(s: *const scene.Scene) f64 {
    return if (std.math.isFinite(s.dpi) and s.dpi >= 1) @min(s.dpi, 1e6) else 96;
}

pub fn bounds(xs: []const f32, ys: []const f32) geom.Rect {
    const b = hot.get().bounds(xs.ptr, ys.ptr, @min(xs.len, ys.len));
    return .{ .x0 = b.x0, .y0 = b.y0, .x1 = b.x1, .y1 = b.y1 };
}

pub fn contains(outer: geom.Rect, inner: geom.Rect) bool {
    return inner.x0 >= outer.x0 and inner.y0 >= outer.y0 and inner.x1 <= outer.x1 and inner.y1 <= outer.y1;
}

pub fn overlaps(a: geom.Rect, b: geom.Rect) bool {
    return a.x0 < b.x1 and b.x0 < a.x1 and a.y0 < b.y1 and b.y0 < a.y1;
}

/// The common area, or null when there is none.
pub fn intersect(a: geom.Rect, b: geom.Rect) ?geom.Rect {
    const r: geom.Rect = .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    return if (r.x0 < r.x1 and r.y0 < r.y1) r else null;
}

pub fn grow(r: geom.Rect, by: f32) geom.Rect {
    return .{ .x0 = r.x0 - by, .y0 = r.y0 - by, .x1 = r.x1 + by, .y1 = r.y1 + by };
}

/// The visible part of a filled rectangle on the grid, or null. Corners may be given in any order.
pub fn visibleRect(r: geom.Rect, clip: ?geom.Rect, g: Grid) ?[4]i64 {
    for ([_]f32{ r.x0, r.y0, r.x1, r.y1 }) |v| if (std.math.isNan(v)) return null;
    const ordered: geom.Rect = .{ .x0 = @min(r.x0, r.x1), .y0 = @min(r.y0, r.y1), .x1 = @max(r.x0, r.x1), .y1 = @max(r.y0, r.y1) };
    const area = if (clip) |c| intersect(c, g.canvas) orelse return null else g.canvas;
    const v = intersect(ordered, area) orelse return null;
    const x0 = g.at(v.x0);
    const y0 = g.at(v.y0);
    // A thin rectangle stays visible.
    return .{ x0, y0, @max(1, g.at(v.x1) - x0), @max(1, g.at(v.y1) - y0) };
}

/// Cuts a polygon to a rectangle. The result may run along the border, which does not change what is filled.
pub fn clipPolygon(gpa: Allocator, points: []const geom.Point, r: geom.Rect) Allocator.Error![]const [2]f64 {
    var from: std.ArrayList([2]f64) = .empty;
    var to: std.ArrayList([2]f64) = .empty;
    for (points) |p| {
        if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return &.{};
        try from.append(gpa, .{ p.x, p.y });
    }
    const limits = [4]f64{ r.x0, r.y0, r.x1, r.y1 };
    for (limits, 0..) |limit, side| {
        const axis = side & 1;
        const sign: f64 = if (side < 2) 1 else -1;
        to.clearRetainingCapacity();
        for (from.items, 0..) |b, i| {
            const a = from.items[if (i == 0) from.items.len - 1 else i - 1];
            const da = (a[axis] - limit) * sign;
            const db = (b[axis] - limit) * sign;
            if ((da < 0) != (db < 0)) {
                const t = da / (da - db);
                var cut = [2]f64{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
                cut[axis] = limit;
                try to.append(gpa, cut);
            }
            if (db >= 0) try to.append(gpa, b);
        }
        std.mem.swap(std.ArrayList([2]f64), &from, &to);
    }
    return from.items;
}

/// Walks a polyline and calls `sink.move(x, y)` and `sink.line(x, y)` with grid coordinates, and
/// `sink.finish()` at the end.
/// Points that are not finite break the line. Segments without length on the grid are left out.
pub fn trace(sink: anytype, line: *const scene.Polyline, box: geom.Rect, g: Grid) !void {
    const len = @min(line.xs.len, line.ys.len);
    const guard = g.guard(line.width);
    if (contains(guard, box)) {
        try traceInside(sink, line.xs[0..len], line.ys[0..len], g.scale);
    } else try traceCut(sink, line.xs[0..len], line.ys[0..len], g, guard);
    sink.finish();
}

fn traceInside(sink: anytype, xs: []const f32, ys: []const f32, scale: f64) !void {
    var px: i64 = 0;
    var py: i64 = 0;
    var state: enum { up, pending, down } = .up;
    for (xs, ys) |fx, fy| {
        // Both differences are zero for finite values and NaN otherwise.
        if ((fx - fx) + (fy - fy) != 0) {
            state = .up;
            continue;
        }
        const x = quantize(fx, scale);
        const y = quantize(fy, scale);
        if (state == .down) {
            @branchHint(.likely);
            if (x == px and y == py) continue;
            try sink.line(x, y);
        } else if (state == .up) {
            state = .pending;
        } else {
            if (x == px and y == py) continue;
            try sink.move(px, py);
            try sink.line(x, y);
            state = .down;
        }
        px = x;
        py = y;
    }
}

fn traceCut(sink: anytype, xs: []const f32, ys: []const f32, g: Grid, guard: geom.Rect) !void {
    var previous: ?[2]f64 = null;
    var pen: ?[2]i64 = null;
    for (xs, ys) |fx, fy| {
        if (!std.math.isFinite(fx) or !std.math.isFinite(fy)) {
            previous = null;
            pen = null;
            continue;
        }
        const b = [2]f64{ fx, fy };
        defer previous = b;
        const a = previous orelse continue;
        const cut = cutSegment(a, b, guard) orelse {
            pen = null;
            continue;
        };
        const start = [2]i64{ g.at(cut[0][0]), g.at(cut[0][1]) };
        const end = [2]i64{ g.at(cut[1][0]), g.at(cut[1][1]) };
        if (start[0] == end[0] and start[1] == end[1]) continue;
        if (pen == null or pen.?[0] != start[0] or pen.?[1] != start[1]) try sink.move(start[0], start[1]);
        try sink.line(end[0], end[1]);
        pen = end;
    }
}

/// The part of a segment inside a rectangle. Cuts at one side after the other, which stays exact enough
/// when an end is very far away.
fn cutSegment(a: [2]f64, b: [2]f64, r: geom.Rect) ?[2][2]f64 {
    var ends = [2][2]f64{ a, b };
    const limits = [4]f64{ r.x0, r.y0, r.x1, r.y1 };
    for (limits, 0..) |limit, side| {
        const axis = side & 1;
        const sign: f64 = if (side < 2) 1 else -1;
        const d0 = (ends[0][axis] - limit) * sign;
        const d1 = (ends[1][axis] - limit) * sign;
        if (d0 < 0 and d1 < 0) return null;
        if (d0 >= 0 and d1 >= 0) continue;
        const t = d0 / (d0 - d1);
        const other = ends[0][1 - axis] + (ends[1][1 - axis] - ends[0][1 - axis]) * t;
        const end = &ends[if (d0 < 0) 0 else 1];
        end[axis] = limit;
        end[1 - axis] = other;
    }
    return ends;
}

/// Viewers fill a stroke in time that grows with the number of its edges on a row. A path that runs up and
/// down many times is therefore written as several paths. The next one starts one segment back, so the
/// corner between them is drawn.
pub const Splitter = struct {
    /// Vertical distance a path may cover.
    limit: u64,
    travel: u64 = 0,
    points: u32 = 0,

    pub fn init(g: Grid) Splitter {
        return .{ .limit = @intFromFloat(8 * @as(f64, g.canvas.y1) * g.scale + 1) };
    }
    /// Counts a segment of height `dy`. True if the path should end after it.
    pub inline fn add(s: *Splitter, dy: i64) bool {
        s.travel += @abs(dy);
        s.points += 1;
        if ((s.travel < s.limit or s.points < 32) and s.points < 50_000) return false;
        s.travel = 0;
        s.points = 0;
        return true;
    }
};

/// Dash lengths that can be drawn, or empty for a solid line.
pub fn usableDash(dash: []const f32) []const f32 {
    var sum: f64 = 0;
    for (dash) |d| {
        if (!(d >= 0) or d > 1e6) return &.{};
        sum += d;
    }
    return if (sum >= 0.1) dash else &.{};
}

pub fn dashPeriod(dash: []const f32) f64 {
    var sum: f64 = 0;
    for (dash) |d| sum += d;
    return if (dash.len % 2 == 1) 2 * sum else sum;
}

pub fn sameStroke(a: *const scene.Polyline, b: *const scene.Polyline) bool {
    return a.width == b.width and a.color.eql(b.color) and a.join == b.join and
        sameClip(a.clip, b.clip) and std.mem.eql(u8, std.mem.sliceAsBytes(a.dash), std.mem.sliceAsBytes(b.dash));
}

pub fn sameClip(a: ?geom.Rect, b: ?geom.Rect) bool {
    const p = a orelse return b == null;
    const q = b orelse return false;
    return p.x0 == q.x0 and p.y0 == q.y0 and p.x1 == q.x1 and p.y1 == q.y1;
}

/// How far a stroke reaches from its center line.
pub fn strokeReach(line: *const scene.Polyline) f32 {
    const miter: f32 = if (line.join == .miter and line.xs.len > 2) miter_limit else 1;
    return line.width / 2 * miter;
}

pub const miter_limit = 4;

pub fn usableWidth(width: f32) bool {
    return width > 0 and width <= 1e6;
}

/// Glyphs in use, numbered in the order they are first seen.
pub const Glyphs = struct {
    pub const Key = struct { font: *const font.Font, id: u32 };
    /// Value is null for a glyph without an outline, such as a space.
    map: std.AutoArrayHashMapUnmanaged(Key, ?u32) = .empty,
    count: u32 = 0,

    /// Calls `sink.glyph(index, path)` if the glyph is new and has an outline. `path` holds scratch memory.
    pub fn add(self: *Glyphs, gpa: Allocator, key: Key, path: *geom.Path, sink: anytype) !void {
        const entry = try self.map.getOrPut(gpa, key);
        if (entry.found_existing) return;
        entry.value_ptr.* = null;
        path.clear();
        try font.outline(key.font, gpa, key.id, path);
        if (path.points.items.len < 2) return;
        entry.value_ptr.* = self.count;
        try sink.glyph(self.count, path);
        self.count += 1;
    }
    pub fn get(self: *const Glyphs, key: Key) ?u32 {
        return self.map.get(key) orelse null;
    }
};

/// Glyph outlines are written in 1/1000 em.
pub const em = 1000;

pub fn emUnits(value: f32) i64 {
    return quantize(std.math.clamp(finiteOr(value, 0), -100, 100), em);
}

/// Whether a run has a size and a place that can be written.
pub fn usableRun(t: *const scene.Text, run: *const font.Run) bool {
    for ([_]f32{ t.x, t.y, run.dx, run.dy }) |v| if (!(@abs(v) < 1e6)) return false;
    return run.size >= 0.01 and run.size < 1e6;
}

test quantize {
    for ([_]f64{ 0, 0.05, -0.05, 1.23, -1.27, 99999.94, -99999.96 }, [_]i64{ 0, 1, 0, 12, -13, 999999, -1000000 }) |v, want| {
        try std.testing.expectEqual(want, quantize(v, 10));
    }
}

test "numbers" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var o: Out = try .init(std.testing.allocator, &aw.writer);
    defer std.testing.allocator.free(o.buf);
    for ([_]f64{ 0, 1, -1, 0.5, -0.25, 10.001, 1234567.89, 100, 1e300, std.math.nan(f64), -0.0001 }) |v| {
        try o.number(v);
        o.byte(' ');
    }
    for ([_]i64{ 0, 9, 10, 99, 100, 12345, -678, std.math.maxInt(i64), std.math.minInt(i64) }) |v| {
        o.integer(v);
        o.byte(' ');
    }
    try o.flush();
    try std.testing.expectEqualStrings("0 1 -1 .5 -.25 10.001 1234567.89 100 1000000000 0 0 " ++
        "0 9 10 99 100 12345 -678 9223372036854775807 -9223372036854775808 ", aw.written());
}

test cutSegment {
    const r: geom.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 };
    try std.testing.expectEqual([2][2]f64{ .{ 0, 5 }, .{ 10, 5 } }, cutSegment(.{ -1e38, 5 }, .{ 1e38, 5 }, r).?);
    try std.testing.expectEqual(null, cutSegment(.{ -5, 5 }, .{ 5, -6 }, r));
    try std.testing.expectEqual(null, cutSegment(.{ 20, -5 }, .{ 20, 50 }, r));
    try std.testing.expectEqual([2][2]f64{ .{ 1, 1 }, .{ 2, 3 } }, cutSegment(.{ 1, 1 }, .{ 2, 3 }, r).?);
}

test clipPolygon {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const r: geom.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 };
    const got = try clipPolygon(arena.allocator(), &.{ .{ .x = -5, .y = 2 }, .{ .x = 5, .y = 2 }, .{ .x = 5, .y = 4 }, .{ .x = -5, .y = 4 } }, r);
    try std.testing.expectEqual(4, got.len);
    for (got) |p| try std.testing.expect(p[0] >= 0 and p[0] <= 5 and p[1] >= 2 and p[1] <= 4);
    try std.testing.expectEqual(0, (try clipPolygon(arena.allocator(), &.{ .{ .x = -5, .y = 2 }, .{ .x = -6, .y = 2 }, .{ .x = -5, .y = 4 } }, r)).len);
}

test "every short number has the value it stands for" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var o: Out = try .init(std.testing.allocator, &aw.writer);
    defer std.testing.allocator.free(o.buf);
    inline for (0..4) |places| {
        const unit = std.math.pow(f64, 10, places);
        for ([_]u64{ 0, 1000, 20_000, 999_000, 1_000_000, 123_456_000 }) |base| {
            for (0..1000) |low| {
                o.n = 0;
                const point = o.decimal(base + low, places);
                const text = o.buf[0..o.n];
                const value = @as(f64, @floatFromInt(base + low)) / unit;
                try std.testing.expectEqual(value, try std.fmt.parseFloat(f64, text));
                try std.testing.expectEqual(std.mem.indexOfScalar(u8, text, '.') != null, point);
                try std.testing.expect(text.len == 1 or text[0] != '0');
                if (point) try std.testing.expect(text[text.len - 1] != '0' and text[text.len - 1] != '.');
            }
        }
    }
}

test "the column counts from the last newline" {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var o: Out = try .init(std.testing.allocator, &discard.writer);
    defer std.testing.allocator.free(o.buf);
    try o.text("abc");
    try std.testing.expectEqual(3, o.column());
    try o.text("abc\nde");
    try std.testing.expectEqual(2, o.column());
    const long: [Out.room + 1]u8 = @splat('x');
    try o.text(&long);
    try std.testing.expectEqual(2 + long.len, o.column());
    try o.text("\n" ++ long);
    try std.testing.expectEqual(long.len, o.column());
    try o.newline();
    try std.testing.expectEqual(0, o.column());
}
