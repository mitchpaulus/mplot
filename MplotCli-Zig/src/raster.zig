//! Draws a scene into bands of pixels.
//!
//! `Renderer.init` turns every command into a compact list of shapes once. A `Painter` then draws the commands
//! that touch one band of rows into a surface small enough to stay in the cache. Every thread has a painter of
//! its own, and bands can be drawn in any order.
//!
//! A painter can draw colors, or positions in a list of the colors it met. Lists are the faster way while there
//! are few colors: a pixel is one byte, and blending is a table lookup.
//!
//! Coverage is the exact area of a pixel that a shape covers. Within one command, shapes are combined so that
//! overlaps count once: filled outlines by resolving the nonzero winding rule exactly, and the pieces of a
//! line by taking the largest coverage. Colors are then blended with plain source over on sRGB values, without
//! gamma: linear light makes black text and thin lines on white look washed out.
const std = @import("std");
const geom = @import("geom.zig");
const scene_mod = @import("scene.zig");
const font = @import("font.zig");
const kernel = @import("kernels/raster.zig");
const hot = @import("kernels.zig");
const pixels = @import("raster_pixels.zig");
const outline = @import("raster_fill.zig");
const line = @import("raster_line.zig");
const Allocator = std.mem.Allocator;
const Scene = scene_mod.Scene;
const Palette = @import("png_palette.zig").Palette;
const Box = pixels.Box;
const Edge = outline.Edge;
const Transform = outline.Transform;
const Filler = outline.Filler;
const round = pixels.round;
const floor = pixels.floor;
const ceil = pixels.ceil;
const toByte = pixels.toByte;
const overlap = pixels.overlap;
pub const Runs = pixels.Runs;

pub const max_dimension = pixels.max_dimension;
/// Rows per band, and no more than that: masks have a bit per row.
pub const band_rows = 64;

/// Pixels packed as 0x00BBGGRR, which is R, G, B in memory on little endian machines.
fn pack(c: geom.Color) u32 {
    return @as(u32, c.r) | @as(u32, c.g) << 8 | @as(u32, c.b) << 16;
}

/// Coverage bitmap. `data` has `kernel.pad` bytes after the last row.
const Sprite = struct {
    data: []u8 = &.{},
    stride: usize = 0,
    width: i32 = 0,
    height: i32 = 0,
    left: i32 = 0,
    top: i32 = 0,
};

/// Distance an outline is moved by, and the pixels it may touch there.
const Stamp = struct { dx: i32, dy: i32, box: Box };

const Placed = struct { sprite: u32, x: i32, y: i32 };

const Shape = union(enum) {
    /// Whole pixel rectangles, fully covered.
    boxes: []const Box,
    /// Rectangle with fractional edges.
    rect: geom.Rect,
    stroke: Stroke,
    path: []const Edge,
    /// The same outline at many places.
    stamps: struct { edges: []const Edge, places: []const Stamp },
    sprites: []const Placed,
    markers: *const MarkerBins,
};

const Stroke = struct {
    xs: []const f32,
    ys: []const f32,
    ranges: []const line.Range,
    ends: []const kernel.EndSegment,
    /// Outlines of the sharp corners that stick out of the round joints.
    corners: []const Edge = &.{},
    half_width: f32,
};

const Op = struct {
    shape: Shape,
    color: u16,
    /// Pixels the shape may touch.
    box: Box,
    /// Rough time to compute the coverage, in nanoseconds.
    work: f32 = 0,

    fn inBand(op: *const Op, r: *const Renderer, index: usize) Box {
        const y0: i32 = @intCast(index * band_rows);
        return op.box.intersect(.{ .x0 = 0, .x1 = r.width, .y0 = y0, .y1 = @min(y0 + band_rows, r.height) });
    }
};

/// Marker positions, grouped into tiles that fit in the first level cache: one band high and `tile_width` wide.
/// A marker is listed in the first band it can reach, so drawing a band also goes through the lists of those above
/// it. Long lists of markers are sorted in parts, on any thread. The order within one command does not matter,
/// because coverage is combined with `max`.
const MarkerBins = struct {
    /// One per subpixel position, `phases * phases`, x first. In a short list only those that are used are set.
    sprites: [phases * phases]kernel.MarkerSprite,
    /// Pixels a marker can reach from its center, which is also how far centers can be outside their band.
    reach: i32,
    columns: usize,
    parts: []Part,

    const Part = struct {
        xs: []const f32,
        ys: []const f32,
        /// Offsets into `items` per tile, plus the end.
        starts: []const u32 = &.{},
        items: []const Item = &.{},

        fn tile(part: *const Part, index: usize) []const Item {
            return part.items[part.starts[index]..part.starts[index + 1]];
        }
    };
    /// Points per part, unless there are so many that `most_parts` are not enough.
    const part_points = 1 << 15;
    const most_parts = 16;

    const tile_width = kernel.tile_columns / phases;

    /// Center in units of 1/phases pixel, relative to `reach` pixels left of the tile and above it.
    const Item = kernel.MarkerSpot;

    /// Points quantized at a time.
    const batch = 512;

    /// Calls `each` with the tile of every marker and its position there.
    inline fn forEach(m: *const MarkerBins, r: *const Renderer, xs: []const f32, ys: []const f32, context: anytype) void {
        const reach: u32 = @intCast(m.reach);
        const bands = r.bandCount();
        var qx: [batch]u32 = undefined;
        var qy: [batch]u32 = undefined;
        var at: usize = 0;
        while (at < xs.len) : (at += batch) {
            const n = @min(batch, xs.len - at);
            hot.get().quantizeCenters(xs.ptr + at, ys.ptr + at, n, @floatFromInt(r.width), @floatFromInt(r.height), @floatFromInt(m.reach), &qx, &qy);
            for (qx[0..n], qy[0..n]) |x, y| {
                if (x == kernel.outside) continue;
                // The center row is moved down by `reach`; the marker covers `reach` rows on both sides of it.
                const band = @min((y / phases -| 2 * reach) / band_rows, bands - 1);
                const column = x / (tile_width * phases);
                context.each(band * m.columns + column, .{ .x = @intCast(x % (tile_width * phases)), .y = @intCast(y - band * band_rows * phases) });
            }
        }
    }

    /// Two passes: count the markers of each tile, then place them.
    fn sort(m: *const MarkerBins, r: *const Renderer, gpa: Allocator, part: *Part) Allocator.Error!void {
        const starts = try gpa.alloc(u32, m.columns * r.bandCount() + 2);
        @memset(starts, 0);
        m.forEach(r, part.xs, part.ys, Counter{ .counts = starts[2..] });
        for (2..starts.len) |k| starts[k] += starts[k - 1];
        const items = try gpa.alloc(Item, starts[starts.len - 1]);
        // `starts[tile + 1]` moves from the start to the end of the tile, which is the start of the next.
        m.forEach(r, part.xs, part.ys, Placer{ .next = starts[1..], .items = items });
        part.starts = starts;
        part.items = items;
    }

    /// The subpixel positions of these markers, a bit for each of `sprites`.
    fn positions(items: []const Item) u16 {
        var used: u16 = 0;
        for (items) |spot| used |= @as(u16, 1) << @intCast(spot.x % phases + spot.y % phases * phases);
        return used;
    }

    const Counter = struct {
        counts: []u32,
        inline fn each(c: Counter, tile: usize, _: Item) void {
            c.counts[tile] += 1;
        }
    };

    const Placer = struct {
        next: []u32,
        items: []Item,
        inline fn each(p: Placer, tile: usize, item: Item) void {
            p.items[p.next[tile]] = item;
            p.next[tile] += 1;
        }
    };
};

/// Subpixel positions of glyphs and markers along each axis.
const phases = 4;

/// Shapes larger than this are drawn directly instead of through a sprite.
const max_sprite = 512;

/// Measured time to fill a row of such a shape, in nanoseconds, and a pixel of it.
const stamp_row = 200;
const stamp_pixel = 0.3;

const GlyphKey = struct { font: usize, glyph: u32, size: u32, rotation: u32, phase: u32 };

/// One band of an image.
pub const Band = struct {
    first_row: u32,
    rows: u32,
    /// Drawn chunks per row, one bit per `1 << chunk_shift` pixels. All other pixels are background, whatever
    /// the surface holds there.
    touched: *const [band_rows]u64,
    chunk_shift: u5,
    stride: usize,
    /// Colors, packed as 0x00BBGGRR. Valid until the painter draws the next band in this way.
    pixels: []const u32 = &.{},
};

pub const Error = Allocator.Error || error{BadImageSize};

pub const Renderer = struct {
    gpa: Allocator,
    width: i32,
    height: i32,
    /// Packed like the pixels.
    background: u32,
    ops: std.ArrayList(Op) = .empty,
    sprites: std.ArrayList(Sprite) = .empty,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, u32) = .empty,
    filler: Filler,
    path: geom.Path = .{},
    /// Colors of the commands, packed.
    colors: std.ArrayList(u32) = .empty,
    stride: usize,
    /// Pixels per bit of the touched masks, as a shift.
    chunk_shift: u5,
    /// Work that is left for `sortMarkers`.
    unsorted: std.ArrayList(struct { bins: *const MarkerBins, part: *MarkerBins.Part }) = .empty,

    /// Before the first band is drawn, `sortMarkers` has to be done for all of `unsorted`.
    pub fn init(gpa: Allocator, s: *const Scene) Error!Renderer {
        if (s.width == 0 or s.height == 0 or s.width > max_dimension or s.height > max_dimension) return error.BadImageSize;
        const stride = std.mem.alignForward(usize, s.width + kernel.pad, 64);
        var r: Renderer = .{
            .gpa = gpa,
            .width = @intCast(s.width),
            .height = @intCast(s.height),
            .background = pack(s.background),
            .stride = stride,
            .chunk_shift = @intCast(@max(6, std.math.log2_int_ceil(usize, stride) -| 6)),
            .filler = try .init(gpa, s.width),
        };
        for (s.commands.items) |*c| try r.prepare(c);
        return r;
    }

    /// Groups a part of the markers of a long series by place. Parts can be done on different threads.
    pub fn sortMarkers(r: *const Renderer, gpa: Allocator, index: usize) Allocator.Error!void {
        const job = r.unsorted.items[index];
        try job.bins.sort(r, gpa, job.part);
    }

    /// Band `index` without its pixels.
    pub fn bandOf(r: *const Renderer, index: u32, touched: *const [band_rows]u64) Band {
        const first = index * band_rows;
        return .{
            .first_row = first,
            .rows = @min(band_rows, @as(u32, @intCast(r.height)) - first),
            .touched = touched,
            .chunk_shift = r.chunk_shift,
            .stride = r.stride,
        };
    }

    /// Whether only whole pixel shapes are drawn, so that there are no other colors than those of the commands.
    pub fn unmixed(r: *const Renderer) bool {
        for (r.ops.items) |op| if (op.shape != .boxes) return false;
        return true;
    }

    /// Rough time to compute the coverage of the large commands, in nanoseconds.
    pub fn totalWork(r: *const Renderer) f32 {
        var sum: f32 = 0;
        for (r.ops.items) |op| sum += op.work;
        return sum;
    }

    /// The part of `totalWork` for one band, if it is spread evenly.
    pub fn bandWork(r: *const Renderer, index: usize) f32 {
        var sum: f32 = 0;
        for (r.ops.items) |*op| {
            if (op.work == 0) continue;
            const box = op.inBand(r, index);
            if (!box.isEmpty()) sum += op.work * @as(f32, @floatFromInt(box.y1 - box.y0)) / @as(f32, @floatFromInt(op.box.y1 - op.box.y0));
        }
        return sum;
    }

    /// Whether the large commands have different colors, which make many more where they cross.
    pub fn mixesColors(r: *const Renderer) bool {
        var color: ?u16 = null;
        for (r.ops.items) |op| {
            if (op.work < 3e5) continue;
            if (color orelse op.color != op.color) return true;
            color = op.color;
        }
        return false;
    }

    pub fn bandCount(r: *const Renderer) u32 {
        return @intCast(@divFloor(r.height + band_rows - 1, band_rows));
    }

    // ---- Preparation: commands to shapes ----

    fn prepare(r: *Renderer, c: *const scene_mod.Command) Allocator.Error!void {
        switch (c.*) {
            .fill_rect => |*f| try r.prepareRect(f),
            .polyline => |*p| try r.preparePolyline(p),
            .markers => |*m| try r.prepareMarkers(m),
            .polygon => |*p| try r.preparePolygon(p),
            .text => |*t| try r.prepareText(t),
        }
    }

    fn colorId(r: *Renderer, c: geom.Color) Allocator.Error!u16 {
        const v = pack(c);
        const list = r.colors.items;
        var i = list.len;
        while (i > 0) {
            i -= 1;
            if (list[i] == v) return @intCast(i);
        }
        // Scenes with this many colors are drawn in rgb; the id only has to stay in range.
        if (list.len == std.math.maxInt(u16)) return std.math.maxInt(u16) - 1;
        try r.colors.append(r.gpa, v);
        return @intCast(list.len);
    }

    fn imageBox(r: *const Renderer) Box {
        return .{ .x0 = 0, .y0 = 0, .x1 = r.width, .y1 = r.height };
    }

    /// The clip in whole pixels, inside the image.
    fn clipBox(r: *const Renderer, clip: ?geom.Rect) Box {
        const c = clip orelse return r.imageBox();
        const b: Box = .{ .x0 = round(c.x0), .y0 = round(c.y0), .x1 = round(c.x1), .y1 = round(c.y1) };
        return b.intersect(r.imageBox());
    }

    fn append(r: *Renderer, shape: Shape, color: geom.Color, box: Box) Allocator.Error!void {
        try r.appendHeavy(shape, color, box, 0);
    }

    fn appendHeavy(r: *Renderer, shape: Shape, color: geom.Color, box: Box, work: f32) Allocator.Error!void {
        if (box.isEmpty()) return;
        try r.ops.append(r.gpa, .{ .shape = shape, .color = try r.colorId(color), .box = box, .work = work });
    }

    fn prepareRect(r: *Renderer, f: *const scene_mod.FillRect) Allocator.Error!void {
        var q = f.rect;
        if (std.math.isNan(q.x0 + q.x1) or std.math.isNan(q.y0 + q.y1)) {
            // Infinite edges on both sides are fine, a NaN is not.
            inline for (.{ q.x0, q.x1, q.y0, q.y1 }) |v| if (std.math.isNan(v)) return;
        }
        if (q.x0 > q.x1) std.mem.swap(f32, &q.x0, &q.x1);
        if (q.y0 > q.y1) std.mem.swap(f32, &q.y0, &q.y1);
        const limit: geom.Rect = f.clip orelse .{ .x0 = 0, .y0 = 0, .x1 = @floatFromInt(r.width), .y1 = @floatFromInt(r.height) };
        q.x0 = @max(q.x0, limit.x0, 0);
        q.y0 = @max(q.y0, limit.y0, 0);
        q.x1 = @min(q.x1, limit.x1, @as(f32, @floatFromInt(r.width)));
        q.y1 = @min(q.y1, limit.y1, @as(f32, @floatFromInt(r.height)));
        if (!(q.x0 < q.x1 and q.y0 < q.y1)) return;
        const box: Box = .{ .x0 = floor(q.x0), .y0 = floor(q.y0), .x1 = ceil(q.x1), .y1 = ceil(q.y1) };
        const whole = q.x0 == @floor(q.x0) and q.x1 == @floor(q.x1) and q.y0 == @floor(q.y0) and q.y1 == @floor(q.y1);
        if (whole) {
            try r.append(.{ .boxes = try r.gpa.dupe(Box, &.{box}) }, f.color, box);
        } else try r.append(.{ .rect = q }, f.color, box);
    }

    fn preparePolygon(r: *Renderer, p: *const scene_mod.Polygon) Allocator.Error!void {
        var edges: std.ArrayList(Edge) = .empty;
        try outline.addPolygon(&edges, r.gpa, p.points);
        try r.appendPath(&edges, p.color, r.clipBox(p.clip));
    }

    fn appendPath(r: *Renderer, edges: *std.ArrayList(Edge), color: geom.Color, clip: Box) Allocator.Error!void {
        var spare: std.ArrayList(Edge) = .empty;
        const box = try outline.finishEdges(r.gpa, edges, &spare) orelse return;
        try r.append(.{ .path = edges.items }, color, box.intersect(clip));
    }

    // ---- Lines ----

    fn preparePolyline(r: *Renderer, p: *const scene_mod.Polyline) Allocator.Error!void {
        const n = @min(p.xs.len, p.ys.len, std.math.maxInt(u32) - 1);
        if (n < 2 or !(p.width > 0)) return;
        const clip = r.clipBox(p.clip);
        if (clip.isEmpty()) return;
        var xs = p.xs[0..n];
        var ys = p.ys[0..n];
        const image: f32 = @floatFromInt(r.width + r.height);
        // A line wider than this covers the image wherever it can be seen.
        const width = @min(p.width, 4 * image);
        if (p.snap) {
            if (line.axisAligned(xs, ys)) return r.prepareSnapped(xs, ys, p, width, clip);
            try r.snapVertices(&xs, &ys, width);
        }
        if (line.dashPattern(p.dash)) |pattern| if (width < image) {
            const box: [4]f64 = .{
                @as(f64, @floatFromInt(clip.x0)) - width, @as(f64, @floatFromInt(clip.y0)) - width,
                @as(f64, @floatFromInt(clip.x1)) + width, @as(f64, @floatFromInt(clip.y1)) + width,
            };
            try line.splitDashes(r.gpa, &xs, &ys, pattern, box);
        };
        const extent = line.bounds(xs, ys, width) orelse return;
        const box = extent.box.intersect(clip);
        // Measured: a fixed cost per segment, and one per row it crosses.
        const work = @as(f32, @floatFromInt(xs.len)) * 250 + extent.travel * 6;
        const hw = width / 2;
        var corners: std.ArrayList(Edge) = .empty;
        if (p.join == .miter) {
            if (line.axisAligned(xs, ys)) {
                const ends = try line.axisSegments(r.gpa, xs, ys, hw);
                return r.appendHeavy(.{ .stroke = .{ .xs = &.{}, .ys = &.{}, .ranges = &.{}, .ends = ends, .half_width = hw } }, p.color, box, work);
            }
            try line.sharpCorners(r.gpa, &corners, xs, ys, hw);
            var spare: std.ArrayList(Edge) = .empty;
            _ = try outline.finishEdges(r.gpa, &corners, &spare);
        }
        var ranges: std.ArrayList(line.Range) = .empty;
        var ends: std.ArrayList(kernel.EndSegment) = .empty;
        var at: usize = 0;
        while (line.nextPiece(xs, ys, &at)) |piece| try line.splitEnds(r.gpa, xs, ys, piece, hw, &ranges, &ends);
        try r.appendHeavy(.{ .stroke = .{
            .xs = xs,
            .ys = ys,
            .ranges = ranges.items,
            .ends = ends.items,
            .corners = corners.items,
            .half_width = hw,
        } }, p.color, box, work);
    }

    /// Axis-aligned lines on whole pixels, as rectangles. Corners are square for both joins.
    fn prepareSnapped(r: *Renderer, xs: []const f32, ys: []const f32, p: *const scene_mod.Polyline, width: f32, clip: Box) Allocator.Error!void {
        const thick: i32 = @max(1, round(width));
        var pattern_buffer: [line.max_dash]i32 = undefined;
        const pattern: []const i32 = if (line.dashPattern(p.dash)) |d| blk: {
            for (d, 0..) |v, i| pattern_buffer[i] = @max(1, round(v));
            break :blk pattern_buffer[0..d.len];
        } else &.{};
        var boxes: std.ArrayList(Box) = .empty;
        var all: Box = .{ .x0 = std.math.maxInt(i32), .y0 = std.math.maxInt(i32), .x1 = 0, .y1 = 0 };
        var at: usize = 0;
        while (line.nextPiece(xs, ys, &at)) |piece| {
            var dash: line.IntDash = .{ .pattern = pattern };
            const closed = piece.closed(xs, ys);
            for (piece.first..piece.last) |i| {
                const horizontal = ys[i] == ys[i + 1];
                const a = if (horizontal) xs[i] else ys[i];
                const b = if (horizontal) xs[i + 1] else ys[i + 1];
                if (a == b) continue;
                const across = line.snapEdge(if (horizontal) ys[i] else xs[i], thick);
                var from = round(a);
                var to = round(b);
                const forward = from < to;
                if (pattern.len == 0) {
                    // Reach over the line on the other side of a corner.
                    if (closed or i > piece.first) from = line.cornerEdge(a, thick, !forward);
                    if (closed or i + 1 < piece.last) to = line.cornerEdge(b, thick, forward);
                }
                if (!forward) std.mem.swap(i32, &from, &to);
                const strip: Box = if (horizontal)
                    .{ .x0 = from, .x1 = to, .y0 = across, .y1 = across + thick }
                else
                    .{ .y0 = from, .y1 = to, .x0 = across, .x1 = across + thick };
                try dash.cut(r.gpa, strip, horizontal, forward, clip, &boxes, &all);
            }
        }
        if (boxes.items.len > 0) try r.append(.{ .boxes = boxes.items }, p.color, all);
    }

    /// Moves the ends of horizontal and vertical segments so that the line's sides fall between pixels.
    fn snapVertices(r: *Renderer, xs: *[]const f32, ys: *[]const f32, width: f32) Allocator.Error!void {
        const x = try r.gpa.dupe(f32, xs.*);
        const y = try r.gpa.dupe(f32, ys.*);
        const thick: i32 = @max(1, round(width));
        const half = @as(f32, @floatFromInt(thick)) / 2;
        for (0..x.len - 1) |i| {
            if (!std.math.isFinite(xs.*[i]) or !std.math.isFinite(ys.*[i])) continue;
            if (xs.*[i] == xs.*[i + 1]) {
                x[i] = @as(f32, @floatFromInt(line.snapEdge(xs.*[i], thick))) + half;
                x[i + 1] = x[i];
            }
            if (ys.*[i] == ys.*[i + 1]) {
                y[i] = @as(f32, @floatFromInt(line.snapEdge(ys.*[i], thick))) + half;
                y[i + 1] = y[i];
            }
        }
        xs.* = x;
        ys.* = y;
    }

    // ---- Markers ----

    fn prepareMarkers(r: *Renderer, m: *const scene_mod.Markers) Allocator.Error!void {
        const n = @min(m.xs.len, m.ys.len);
        if (n == 0 or !(m.size > 0)) return;
        const size = @min(m.size, 4 * max_dimension);
        const stroke = if (m.stroke_width > 0) @min(m.stroke_width, size) else 0;
        r.path.clear();
        try outline.markerPath(&r.path, r.gpa, m.shape, size, stroke);
        if (size > max_sprite) return r.prepareLargeMarkers(m, n);

        const bins = try r.gpa.create(MarkerBins);
        bins.reach = ceil(size / 2) + 1;

        bins.columns = @intCast(@divFloor(r.width + 2 * bins.reach, MarkerBins.tile_width) + 1);
        const length = @max(MarkerBins.part_points, n / MarkerBins.most_parts + 1);
        bins.parts = try r.gpa.alloc(MarkerBins.Part, (n + length - 1) / length);
        for (bins.parts, 0..) |*part, i| {
            const from = i * length;
            const to = @min(n, from + length);
            part.* = .{ .xs = m.xs[from..to], .ys = m.ys[from..to] };
            if (bins.parts.len > 1) try r.unsorted.append(r.gpa, .{ .bins = bins, .part = part }) else try bins.sort(r, r.gpa, part);
        }
        const used = if (bins.parts.len == 1) MarkerBins.positions(bins.parts[0].items) else std.math.maxInt(u16);
        for (&bins.sprites, 0..) |*sprite, i| {
            if (used >> @intCast(i) & 1 == 0) continue;
            const fx: f64 = @floatFromInt(i % phases);
            const fy: f64 = @floatFromInt(i / phases);
            const made = try r.makeSprite(.{ .xx = 1, .yy = 1, .dx = fx / phases, .dy = fy / phases }, kernel.marker_block);
            sprite.* = .{ .data = made.data.ptr, .stride = made.stride, .width = made.width, .height = made.height, .left = made.left, .top = made.top };
        }
        const work = @as(f32, @floatFromInt(n)) * (20 + @as(f32, @floatFromInt(bins.reach)) * 8);
        try r.appendHeavy(.{ .markers = bins }, m.color, r.imageBox(), work);
    }

    fn prepareLargeMarkers(r: *Renderer, m: *const scene_mod.Markers, n: usize) Allocator.Error!void {
        var edges: std.ArrayList(Edge) = .empty;
        try outline.flatten(&edges, r.gpa, &r.path, .{ .xx = 1, .yy = 1 });
        var spare: std.ArrayList(Edge) = .empty;
        const box = try outline.finishEdges(r.gpa, &edges, &spare) orelse return;
        // Each of them can take milliseconds, so none is drawn twice.
        var seen: std.AutoHashMapUnmanaged([2]i32, void) = .empty;
        var places: std.ArrayList(Stamp) = .empty;
        var all: Box = .{ .x0 = std.math.maxInt(i32), .y0 = std.math.maxInt(i32), .x1 = 0, .y1 = 0 };
        var work: f32 = 0;
        for (m.xs[0..n], m.ys[0..n]) |x, y| {
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) continue;
            const dx = round(x);
            const dy = round(y);
            const moved: Box = .{ .x0 = box.x0 +| dx, .y0 = box.y0 +| dy, .x1 = box.x1 +| dx, .y1 = box.y1 +| dy };
            const visible = moved.intersect(r.imageBox());
            if (visible.isEmpty() or (try seen.getOrPut(r.gpa, .{ dx, dy })).found_existing) continue;
            try places.append(r.gpa, .{ .dx = dx, .dy = dy, .box = visible });
            all = .{ .x0 = @min(all.x0, visible.x0), .y0 = @min(all.y0, visible.y0), .x1 = @max(all.x1, visible.x1), .y1 = @max(all.y1, visible.y1) };
            work += @as(f32, @floatFromInt(visible.y1 - visible.y0)) * (stamp_row + stamp_pixel * @as(f32, @floatFromInt(visible.x1 - visible.x0)));
        }
        if (places.items.len > 0) try r.appendHeavy(.{ .stamps = .{ .edges = edges.items, .places = places.items } }, m.color, all, work);
    }

    // ---- Text ----

    fn prepareText(r: *Renderer, t: *const scene_mod.Text) Allocator.Error!void {
        if (!std.math.isFinite(t.rotation)) return;
        const sin: f64, const cos: f64 = if (t.rotation == 0)
            .{ 0, 1 }
        else if (t.rotation == 90)
            .{ 1, 0 }
        else
            .{ @sin(std.math.degreesToRadians(@as(f64, t.rotation))), @cos(std.math.degreesToRadians(@as(f64, t.rotation))) };
        var placed: std.ArrayList(Placed) = .empty;
        var all: Box = .{ .x0 = std.math.maxInt(i32), .y0 = std.math.maxInt(i32), .x1 = 0, .y1 = 0 };
        for (t.runs) |*run| {
            if (!(run.size > 0) or !std.math.isFinite(run.size)) continue;
            for (run.glyphs) |g| {
                const along: f64 = @as(f64, run.dx) + g.x;
                const down: f64 = run.dy;
                const x = t.x + along * cos + down * sin;
                const y = t.y - along * sin + down * cos;
                // Far outside, whatever the glyph's size.
                const far = 1e7;
                if (!(@abs(x) < far and @abs(y) < far)) continue;
                try r.prepareGlyph(run, g.id, x, y, sin, cos, t, &placed, &all);
            }
        }
        if (placed.items.len > 0) try r.append(.{ .sprites = placed.items }, t.color, all.intersect(r.imageBox()));
    }

    fn prepareGlyph(r: *Renderer, run: *const font.Run, glyph: u32, x: f64, y: f64, sin: f64, cos: f64, t: *const scene_mod.Text, placed: *std.ArrayList(Placed), all: *Box) Allocator.Error!void {
        // The baseline sits on a whole pixel so that stems and bowls of one line of text look alike.
        // Large letters need no subpixel positions: half a pixel is a small part of their width.
        const steps: f64 = if (run.size < 20) phases else if (run.size < 40) phases / 2 else 1;
        const qx: i64 = @trunc(@floor(x * steps + 0.5) * (phases / steps));
        const qy: i64 = @trunc(@floor(y * steps + 0.5) * (phases / steps));
        var px: i32 = @intCast(qx >> 2);
        var py: i32 = @intCast(qy >> 2);
        var fx: u32 = @intCast(qx & 3);
        var fy: u32 = @intCast(qy & 3);
        if (sin == 0) {
            py = @trunc(@floor(y + 0.5));
            fy = 0;
        } else if (cos == 0) {
            px = @trunc(@floor(x + 0.5));
            fx = 0;
        }
        const size: f64 = run.size;
        const transform: Transform = .{
            .xx = cos * size,
            .xy = -sin * size,
            .yx = -sin * size,
            .yy = -cos * size,
            .dx = @as(f64, @floatFromInt(fx)) / phases,
            .dy = @as(f64, @floatFromInt(fy)) / phases,
        };
        if (run.size > max_sprite / 4) {
            r.path.clear();
            try font.outline(run.font, r.gpa, glyph, &r.path);
            var edges: std.ArrayList(Edge) = .empty;
            var moved = transform;
            moved.dx += @floatFromInt(px);
            moved.dy += @floatFromInt(py);
            try outline.flatten(&edges, r.gpa, &r.path, moved);
            return r.appendPath(&edges, t.color, r.imageBox());
        }
        const slot = try r.glyphs.getOrPut(r.gpa, .{
            .font = @intFromPtr(run.font),
            .glyph = glyph,
            .size = @bitCast(run.size),
            .rotation = @bitCast(t.rotation),
            .phase = fx + fy * phases,
        });
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(r.sprites.items.len);
            r.path.clear();
            try font.outline(run.font, r.gpa, glyph, &r.path);
            try r.sprites.append(r.gpa, try r.makeSprite(transform, 1));
        }
        const s = &r.sprites.items[slot.value_ptr.*];
        if (s.width == 0) return;
        const p: Placed = .{ .sprite = slot.value_ptr.*, .x = px + s.left, .y = py + s.top };
        if ((Box{ .x0 = p.x, .y0 = p.y, .x1 = p.x + s.width, .y1 = p.y + s.height }).intersect(r.imageBox()).isEmpty()) return;
        all.* = .{
            .x0 = @min(all.x0, p.x),
            .y0 = @min(all.y0, p.y),
            .x1 = @max(all.x1, p.x + s.width),
            .y1 = @max(all.y1, p.y + s.height),
        };
        try placed.append(r.gpa, p);
    }

    /// Draws `r.path` into a new sprite, with rows of at least `least_stride` bytes. An empty outline, or one
    /// that is unreasonably large, gives an empty sprite.
    fn makeSprite(r: *Renderer, transform: Transform, least_stride: usize) Allocator.Error!Sprite {
        const edges = &r.filler.edges;
        edges.clearRetainingCapacity();
        try outline.flatten(edges, r.gpa, &r.path, transform);
        const box = try outline.finishEdges(r.gpa, edges, &r.filler.spare) orelse return .{};
        const width: i64 = @as(i64, box.x1) - box.x0;
        const height: i64 = @as(i64, box.y1) - box.y0;
        if (width > 8 * max_sprite or height > 8 * max_sprite) return .{};
        const stride = @max(@as(usize, @intCast(width)), least_stride);
        const data = try r.gpa.alloc(u8, stride * @as(usize, @intCast(height)) + kernel.pad);
        @memset(data, 0);
        try r.filler.reserve(r.gpa, stride);
        // Coordinates relative to the box make the first column 0.
        try r.filler.fill(r.gpa, edges.items, -box.x0, -box.y0, .{
            .coverage = data.ptr,
            .stride = stride,
            .first_row = 0,
            .box = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(width), .y1 = @intCast(height) },
        });
        return .{ .data = data, .stride = stride, .width = @intCast(width), .height = @intCast(height), .left = box.x0, .top = box.y0 };
    }
};

/// Draws bands of a prepared scene.
pub const Painter = struct {
    gpa: Allocator,
    r: *const Renderer,
    cover: Cover,
    filler: Filler,
    /// Line profiles by width.
    profiles: std.AutoHashMapUnmanaged(u32, *kernel.Profiles) = .empty,
    /// The markers of one tile.
    spots: std.ArrayList(MarkerBins.Item) = .empty,
    touched: [band_rows]u64 = @splat(0),
    surface: union(enum) { colors: []u32, indexes: []u8 } = .{ .colors = &.{} },
    /// See `ownPixels`.
    pixels: []u32 = &.{},
    /// The colors met while drawing indexes.
    palette: Palette = .{},
    /// Blend table per color, made on first use.
    tables: []?*kernel.BlendTable = &.{},
    /// Palette index of each color of the commands, while indexes are drawn.
    solids: []u8 = &.{},

    pub const IndexedError = Allocator.Error || error{PaletteFull};

    pub fn init(gpa: Allocator, r: *const Renderer) Allocator.Error!Painter {
        return .{
            .gpa = gpa,
            .r = r,
            .cover = try .init(gpa, r.stride),
            .filler = try .init(gpa, @intCast(r.width)),
        };
    }

    /// Room for a band of colors. Holds the last band that was drawn as colors.
    pub fn ownPixels(p: *Painter) Allocator.Error![]u32 {
        if (p.pixels.len == 0) p.pixels = try p.gpa.alloc(u32, p.r.stride * band_rows);
        return p.pixels;
    }

    /// Draws a band as colors.
    pub fn band(p: *Painter, index: u32) Allocator.Error!Band {
        p.surface = .{ .colors = try p.ownPixels() };
        p.drawBand(index) catch |e| switch (e) {
            error.PaletteFull => unreachable,
            else => |other| return other,
        };
        var b = p.r.bandOf(index, &p.touched);
        b.pixels = p.pixels;
        return b;
    }

    /// Forgets the colors met so far and starts with the given ones, which include those of all commands.
    pub fn startPalette(p: *Painter, palette: *const Palette) Allocator.Error!void {
        if (p.tables.len == 0) {
            p.tables = try p.gpa.alloc(?*kernel.BlendTable, p.r.colors.items.len);
            @memset(p.tables, null);
            p.solids = try p.gpa.alloc(u8, p.r.colors.items.len);
        }
        for (p.tables) |t| if (t) |table| @memset(table, kernel.unknown);
        p.palette = palette.*;
        for (p.solids, p.r.colors.items) |*solid, color| solid.* = palette.index(color).?;
    }

    /// Draws a band as positions in `palette`, one byte per pixel. Background is 0, and
    /// so is the surface before.
    pub fn indexedBand(p: *Painter, index: u32, surface: []u8) IndexedError!Band {
        p.surface = .{ .indexes = surface };
        p.drawBand(index) catch |e| {
            p.cover.clear();
            return e;
        };
        return p.r.bandOf(index, &p.touched);
    }

    fn drawBand(p: *Painter, index: u32) IndexedError!void {
        p.touched = @splat(0);
        for (p.r.ops.items) |*op| {
            const box = op.inBand(p.r, index);
            if (!box.isEmpty()) try p.draw(op, index, @intCast(index * band_rows), box);
        }
    }

    /// Call before drawing into the chunks. Those that were not drawn yet become background.
    fn touch(p: *Painter, row: usize, chunks: u64) void {
        var runs: Runs = .{ .mask = chunks & ~p.touched[row] };
        p.touched[row] |= chunks;
        // A surface for indexes is background to start with.
        const all = if (p.surface == .colors) p.surface.colors[row * p.r.stride ..][0..p.r.stride] else return;
        while (runs.next()) |run| @memset(all[run.first << p.r.chunk_shift .. @min(run.end << p.r.chunk_shift, all.len)], p.r.background);
    }

    fn draw(p: *Painter, op: *const Op, index: u32, y0: i32, box: Box) IndexedError!void {
        const r = p.r;
        switch (op.shape) {
            .boxes => |boxes| {
                const solid = p.solidIndex(op.color);
                for (boxes) |b| {
                    // Grids have thousands of dots, most of them in other bands.
                    if (b.y1 <= box.y0 or b.y0 >= box.y1) continue;
                    const q = b.intersect(box);
                    if (!q.isEmpty()) p.fillBox(q, y0, op.color, solid);
                }
                return;
            },
            .rect => |q| return p.drawRect(q, y0, box, op.color),
            .stroke => |*s| {
                try p.coverStroke(s, y0, box);
                try p.coverPath(s.corners, 0, 0, y0, box);
            },
            .path => |edges| try p.coverPath(edges, 0, 0, y0, box),
            .stamps => |*s| for (s.places) |*place| {
                const visible = place.box.intersect(box);
                if (!visible.isEmpty()) try p.coverPath(s.edges, place.dx, place.dy, y0, visible);
            },
            .sprites => |list| {
                const window = p.cover.window(r, y0, box, undefined, undefined);
                for (list) |placed| {
                    const s = &r.sprites.items[placed.sprite];
                    hot.get().addSprite(&window, s.data.ptr, s.stride, s.width, s.height, placed.x, placed.y);
                }
            },
            .markers => |m| try p.coverMarkers(m, index, y0, box),
        }
        try p.blend(op.color, box, y0);
    }

    /// The palette index of a command's color, if indexes are drawn.
    fn solidIndex(p: *const Painter, color: u16) u8 {
        return if (p.surface == .indexes) p.solids[color] else 0;
    }

    fn profilesFor(p: *Painter, half_width: f32) Allocator.Error!*kernel.Profiles {
        const slot = try p.profiles.getOrPut(p.gpa, @bitCast(half_width));
        if (!slot.found_existing) {
            slot.value_ptr.* = try p.gpa.create(kernel.Profiles);
            slot.value_ptr.*.init(half_width);
        }
        return slot.value_ptr.*;
    }

    fn coverStroke(p: *Painter, s: *const Stroke, y0: i32, box: Box) Allocator.Error!void {
        var full: u64 = 0;
        const window = p.cover.window(p.r, y0, box, try p.profilesFor(s.half_width), &full);
        for (s.ranges) |range| hot.get().strokeSegments(&window, s.xs.ptr + range.first, s.ys.ptr + range.first, range.segments, s.half_width);
        hot.get().strokeEnds(&window, s.ends.ptr, s.ends.len, s.half_width);
    }

    fn coverPath(p: *Painter, edges: []const Edge, dx: i32, dy: i32, y0: i32, box: Box) Allocator.Error!void {
        if (edges.len == 0) return;
        try p.filler.fill(p.gpa, edges, dx, dy, .{
            .coverage = p.cover.bytes.ptr,
            .stride = p.r.stride,
            .first_row = y0,
            .box = box,
            .touched = &p.cover.touched,
            .chunk_shift = p.r.chunk_shift,
        });
    }

    fn coverMarkers(p: *Painter, m: *const MarkerBins, index: usize, y0: i32, box: Box) Allocator.Error!void {
        const window = p.cover.window(p.r, y0, box, undefined, undefined);
        const above = @min(index, @as(usize, @intCast(2 * m.reach)) / band_rows + 1);
        for (0..m.columns) |column| {
            const x0 = @as(i32, @intCast(column)) * MarkerBins.tile_width - m.reach;
            for (index - above..index + 1) |from| {
                const tile = from * m.columns + column;
                var spots = m.parts[0].tile(tile);
                if (m.parts.len > 1) {
                    p.spots.clearRetainingCapacity();
                    for (m.parts) |*part| try p.spots.appendSlice(p.gpa, part.tile(tile));
                    spots = p.spots.items;
                }
                if (spots.len == 0) continue;
                hot.get().addMarkers(&window, &m.sprites, spots.ptr, spots.len, x0, @as(i32, @intCast(from * band_rows)) - m.reach);
            }
        }
    }

    fn fillBox(p: *Painter, b: Box, y0: i32, color: u16, solid: u8) void {
        const x0: usize = @intCast(b.x0);
        const x1: usize = @intCast(b.x1);
        const chunks = kernel.chunks(b.x0, b.x1, p.r.chunk_shift);
        for (@intCast(b.y0 - y0)..@intCast(b.y1 - y0)) |row| {
            p.touch(row, chunks);
            const at = row * p.r.stride;
            switch (p.surface) {
                .colors => |all| @memset(all[at + x0 .. at + x1], p.r.colors.items[color]),
                .indexes => |all| @memset(all[at + x0 .. at + x1], solid),
            }
        }
    }

    /// A rectangle with fractional edges: whole pixels inside, blended ones around them.
    fn drawRect(p: *Painter, q: geom.Rect, y0: i32, box: Box, color: u16) IndexedError!void {
        const left = toByte(overlap(box.x0, q.x0, q.x1));
        const right = toByte(overlap(box.x1 - 1, q.x0, q.x1));
        // Columns that are covered over their full width.
        const inner: Box = .{
            .x0 = box.x0 + @intFromBool(left < 255),
            .x1 = box.x1 - @intFromBool(right < 255),
            .y0 = box.y0 + @intFromBool(overlap(box.y0, q.y0, q.y1) < 1),
            .y1 = box.y1 - @intFromBool(overlap(box.y1 - 1, q.y0, q.y1) < 1),
        };
        const solid = p.solidIndex(color);
        if (!inner.isEmpty()) p.fillBox(inner, y0, color, solid);
        if (left < 255) try p.blendColumn(box.x0, inner.y0, inner.y1, y0, color, solid, left);
        if (right < 255 and box.x1 - 1 > box.x0) try p.blendColumn(box.x1 - 1, inner.y0, inner.y1, y0, color, solid, right);
        const first_end = @min(inner.y0, box.y1);
        for ([_][2]i32{ .{ box.y0, first_end }, .{ @max(inner.y1, first_end), box.y1 } }) |rows| {
            var y = rows[0];
            while (y < rows[1]) : (y += 1) {
                const row: usize = @intCast(y - y0);
                p.touch(row, kernel.chunks(box.x0, box.x1, p.r.chunk_shift));
                const tall = overlap(y, q.y0, q.y1);
                var coverage: [64]u8 = undefined;
                var x = box.x0;
                while (x < box.x1) {
                    const n: usize = @intCast(@min(coverage.len, box.x1 - x));
                    @memset(coverage[0..n], toByte(tall));
                    if (x == box.x0) coverage[0] = toByte(tall * overlap(x, q.x0, q.x1));
                    x += @intCast(n);
                    if (x == box.x1) coverage[n - 1] = toByte(tall * overlap(x - 1, q.x0, q.x1));
                    try p.blendRun(row * p.r.stride + @as(usize, @intCast(x)) - n, coverage[0..n], color, solid);
                }
            }
        }
    }

    /// Blends the color over one pixel of each of the rows, with the same coverage.
    fn blendColumn(p: *Painter, x: i32, first: i32, end: i32, y0: i32, color: u16, solid: u8, coverage: u8) IndexedError!void {
        if (first >= end) return;
        const chunks = kernel.chunks(x, x + 1, p.r.chunk_shift);
        const l = kernel.level(coverage);
        for (@intCast(first - y0)..@intCast(end - y0)) |row| {
            p.touch(row, chunks);
            const at = row * p.r.stride + @as(usize, @intCast(x));
            switch (p.surface) {
                .colors => |all| all[at] = mixColor(all[at], p.r.colors.items[color], l),
                .indexes => |all| {
                    const known = if (p.tables[color]) |t| t[l * 256 + all[at]] else kernel.unknown;
                    if (l > 0 and l < kernel.levels and known != kernel.unknown) {
                        all[at] = @truncate(known);
                    } else try p.blendIndexed(all[at..][0..1], &.{coverage}, color, solid);
                },
            }
        }
    }

    /// Blends the color over the covered pixels and clears the coverage.
    fn blend(p: *Painter, color: u16, box: Box, y0: i32) IndexedError!void {
        const r = p.r;
        const solid = p.solidIndex(color);
        const left: usize = @intCast(box.x0);
        const right: usize = @intCast(box.x1);
        for (@intCast(box.y0 - y0)..@intCast(box.y1 - y0)) |row| {
            const at = row * r.stride;
            var runs: Runs = .{ .mask = p.cover.touched[row] };
            p.touch(row, runs.mask);
            p.cover.touched[row] = 0;
            while (runs.next()) |run| {
                const first = run.first << r.chunk_shift;
                const end = @min(run.end << r.chunk_shift, r.stride);
                const x0 = @max(first, left);
                const x1 = @min(end, right);
                if (x0 < x1) try p.blendRun(at + x0, p.cover.bytes[at + x0 .. at + x1], color, solid);
                kernel.clearBlocks(p.cover.bytes.ptr + at + first, (end - first) / 64);
            }
        }
    }

    fn blendRun(p: *Painter, from: usize, coverage: []const u8, color: u16, solid: u8) IndexedError!void {
        switch (p.surface) {
            .colors => |all| hot.get().blendRgb(all.ptr + from, coverage.ptr, coverage.len, p.r.colors.items[color]),
            .indexes => |all| try p.blendIndexed(all[from..][0..coverage.len], coverage, color, solid),
        }
    }

    fn blendIndexed(p: *Painter, dst: []u8, coverage: []const u8, color: u16, solid: u8) IndexedError!void {
        const table = p.tables[color] orelse blk: {
            const t = try p.gpa.create(kernel.BlendTable);
            @memset(t, kernel.unknown);
            p.tables[color] = t;
            break :blk t;
        };
        var at: usize = 0;
        while (true) {
            at += hot.get().blendIndexed(dst.ptr + at, coverage.ptr + at, dst.len - at, table, solid);
            if (at == dst.len) return;
            const l = kernel.level(coverage[at]);
            const mixed = mixColor(p.palette.colors[dst[at]], p.r.colors.items[color], l);
            table[l * 256 + dst[at]] = p.palette.nearest(mixed) orelse return error.PaletteFull;
        }
    }
};

/// A color over another, both packed as 0x00BBGGRR.
fn mixColor(below: u32, above: u32, l: u32) u32 {
    var mixed: u32 = 0;
    inline for (.{ 0, 8, 16 }) |shift| {
        mixed |= @as(u32, kernel.mix(@truncate(below >> shift), @truncate(above >> shift), l)) << shift;
    }
    return mixed;
}

/// Coverage of one band for one command. All zero between commands.
const Cover = struct {
    /// Starts `kernel.pad` bytes into the allocation, since shapes may write a little left of the first column.
    bytes: []u8,
    touched: [band_rows]u64 = @splat(0),

    fn init(gpa: Allocator, stride: usize) Allocator.Error!Cover {
        const all = try gpa.alloc(u8, stride * band_rows + 2 * kernel.pad);
        @memset(all, 0);
        return .{ .bytes = all[kernel.pad..] };
    }

    fn clear(c: *Cover) void {
        @memset(c.bytes, 0);
        c.touched = @splat(0);
    }

    fn window(c: *Cover, r: *const Renderer, y0: i32, box: Box, profiles: *kernel.Profiles, full: *u64) kernel.Window {
        return .{
            .coverage = c.bytes.ptr,
            .stride = r.stride,
            .band_y = y0,
            .clip_x0 = box.x0,
            .clip_y0 = box.y0,
            .clip_x1 = box.x1,
            .clip_y1 = box.y1,
            .touched = &c.touched,
            .chunk_shift = r.chunk_shift,
            .profiles = profiles,
            .full = full,
        };
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("raster_test.zig");
}
