//! From colors to palette indexes.
//!
//! Bands are drawn in any order, each with a list of its colors. Merging the lists of all bands in order gives the
//! palette, so the palette does not depend on which thread drew what. A painter makes the list of a band with up
//! to 256 colors while it draws; for a band drawn as colors an `Indexer` makes it afterwards.
const std = @import("std");
const raster = @import("raster.zig");
const hot = @import("kernels.zig");
const Allocator = std.mem.Allocator;

/// The pixels of a band that was drawn as colors, as positions in the list of its colors. Nothing is lost.
pub const Indexed = struct {
    /// Background is 0. Undefined outside the touched chunks.
    ids: []u16,
    touched: [raster.band_rows]u64,
    colors: []const u32,
};

/// Lists the colors of bands. Every thread has its own.
pub const Indexer = struct {
    gpa: Allocator,
    /// Hash table of the colors so far, its size a power of two.
    slots: []Slot = &.{},
    colors: std.ArrayList(u32) = .empty,

    const Slot = struct { color: u32, id: u32 };
    const empty = std.math.maxInt(u32);
    const first_size = 1024;
    /// A band with more colors than this has no use for a palette.
    const most_colors = 1 << 14;

    /// Fills `ids`, which has room for a band. Returns null if the band has too many colors.
    pub fn index(x: *Indexer, band: *const raster.Band, background: u32, ids: []u16) Allocator.Error!?Indexed {
        if (x.slots.len == 0) x.slots = try x.gpa.alloc(Slot, first_size);
        @memset(x.slots, .{ .color = 0, .id = empty });
        x.colors = .empty;
        _ = try x.find(background);
        const chunk = @as(usize, 1) << band.chunk_shift;
        for (0..band.rows) |row| {
            const line = band.pixels[row * band.stride ..][0..band.stride];
            const out = ids[row * band.stride ..][0..band.stride];
            const above = if (row == 0) 0 else band.touched[row - 1];
            var mask = band.touched[row];
            while (mask != 0) : (mask &= mask - 1) {
                const k = @ctz(mask);
                const first = @as(usize, k) << band.chunk_shift;
                const end = @min(first + chunk, band.stride);
                // Most pixels of a plot are like the ones above them.
                const ok = if (above >> @intCast(k) & 1 != 0)
                    try x.part(line[first..end], out[first..end], line.ptr + first - band.stride, out.ptr + first - band.stride)
                else
                    try x.part(line[first..end], out[first..end], null, null);
                if (!ok) return null;
            }
        }
        return .{ .ids = ids, .touched = band.touched.*, .colors = x.colors.items };
    }

    /// Without a row above, pixels are compared with the background. The length is a multiple of 8.
    fn part(x: *Indexer, line: []const u32, out: []u16, above: ?[*]const u32, above_ids: ?[*]const u16) Allocator.Error!bool {
        const n = 8;
        const V = @Vector(n, u32);
        const Ids = @Vector(n, u16);
        const background: V = @splat(x.colors.items[0]);
        var last: Slot = .{ .color = x.colors.items[0], .id = 0 };
        var i: usize = 0;
        while (i < line.len) : (i += n) {
            const now: V = line[i..][0..n].*;
            const before: V = if (above) |a| a[i..][0..n].* else background;
            var ids: [n]u16 = if (above_ids) |a| a[i..][0..n].* else @as(Ids, @splat(0));
            var changed: u8 = @bitCast(now != before);
            while (changed != 0) : (changed &= changed - 1) {
                const k = @ctz(changed);
                const color = line[i + k];
                if (color != last.color) last = .{ .color = color, .id = try x.find(color) orelse return false };
                ids[k] = @intCast(last.id);
            }
            out[i..][0..n].* = ids;
        }
        return true;
    }

    fn start(slots: []const Slot, color: u32) usize {
        return (color *% 0x9E3779B1) >> @intCast(32 - @ctz(slots.len));
    }

    fn find(x: *Indexer, color: u32) Allocator.Error!?u32 {
        var at = start(x.slots, color);
        while (x.slots[at].id != empty) : (at = (at + 1) & (x.slots.len - 1)) {
            if (x.slots[at].color == color) return x.slots[at].id;
        }
        const id: u32 = @intCast(x.colors.items.len);
        if (id == most_colors) return null;
        try x.colors.append(x.gpa, color);
        x.slots[at] = .{ .color = color, .id = id };
        if (x.colors.items.len * 2 > x.slots.len) try x.grow();
        return id;
    }

    fn grow(x: *Indexer) Allocator.Error!void {
        x.slots = try x.gpa.alloc(Slot, x.slots.len * 4);
        @memset(x.slots, .{ .color = 0, .id = empty });
        for (x.colors.items, 0..) |color, id| {
            var at = start(x.slots, color);
            while (x.slots[at].id != empty) at = (at + 1) & (x.slots.len - 1);
            x.slots[at] = .{ .color = color, .id = @intCast(id) };
        }
    }
};

/// Distances to try from the first color on when the colors of a large scene do not fit otherwise, before it
/// becomes RGB. None are tried, so such scenes stay exact. With `&.{ 16, 24 }` nearly all plots of crossing lines
/// become palette images, which are a third of the size and done sooner, with a small error in many pixels.
pub const looser_tolerances: []const u32 = &.{};

/// The colors of a palette image. As it fills up, mixed colors within a small distance of an existing one reuse
/// it. The distance is at most 24 of 255 per channel, and only once 240 colors are in use. It applies to single
/// edge pixels, where it cannot be seen. The background and the colors of the commands are always exact.
pub const Palette = struct {
    colors: [256]u32 = @splat(0),
    count: usize = 0,
    /// More for scenes with many full colors, so that the first ones leave room for the others.
    start_tolerance: u32 = 0,
    /// Never reuse a color that is not the same.
    exact: bool = false,

    /// Null if there are more than a palette should start with. The background gets index 0.
    pub fn init(background: u32, full: []const u32) ?Palette {
        if (full.len > 200) return null;
        var p: Palette = .{};
        p.add(background);
        for (full) |c| if (p.index(c) == null) p.add(c);
        p.start_tolerance = if (p.count <= 4) 0 else if (p.count <= 7) 6 else if (p.count <= 12) 10 else 14;
        return p;
    }

    fn add(p: *Palette, c: u32) void {
        p.colors[p.count] = c;
        p.count += 1;
    }

    pub fn index(p: *const Palette, c: u32) ?u8 {
        const n = hot.get().nearestColor(&p.colors, p.count, c);
        return if (n.distance == 0) @intCast(n.index) else null;
    }

    /// The index of a color, or of a similar one if there are many. Null if the palette is full.
    pub fn nearest(p: *Palette, c: u32) ?u8 {
        const tolerance: u32 = if (p.count < 96) 0 else if (p.count < 160) 4 else if (p.count < 192) 8 else if (p.count < 216) 12 else if (p.count < 240) 16 else 24;
        const n = hot.get().nearestColor(&p.colors, p.count, c);
        if (n.distance == 0 or (!p.exact and n.distance <= @max(tolerance, p.start_tolerance))) return @intCast(n.index);
        if (p.count == p.colors.len) return null;
        p.add(c);
        return @intCast(p.count - 1);
    }

    /// Adds the colors of a band, and returns the index of each. Null if they do not fit.
    pub fn merge(p: *Palette, gpa: Allocator, colors: []const u32) Allocator.Error!?[]const u8 {
        const indexes = try gpa.alloc(u8, colors.len);
        for (colors, indexes) |c, *i| i.* = p.nearest(c) orelse return null;
        return indexes;
    }
};

test "indexes give the colors back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    const stride = 192;
    var x: Indexer = .{ .gpa = gpa };
    const pixels = try gpa.alloc(u32, stride * raster.band_rows);
    const ids = try gpa.alloc(u16, pixels.len);
    for ([_]u32{ 1, 3, 200, 5000, 1 << 24 }) |colors| {
        for (pixels, 0..) |*p, i| {
            p.* = if (i >= stride and random.boolean()) pixels[i - stride] else random.uintLessThan(u32, colors);
        }
        var touched: [raster.band_rows]u64 = undefined;
        for (&touched) |*t| t.* = random.uintLessThan(u64, 8);
        const band: raster.Band = .{ .first_row = 0, .rows = raster.band_rows, .touched = &touched, .chunk_shift = 6, .stride = stride, .pixels = pixels };
        // The last round leaves about 6,000 pixels, all of different colors.
        const got = (try x.index(&band, 7, ids)).?;
        try std.testing.expectEqual(7, got.colors[0]);
        for (touched, 0..) |t, row| for (0..stride) |i| {
            if (t >> @intCast(i / 64) & 1 == 0) continue;
            try std.testing.expectEqual(pixels[row * stride + i], got.colors[got.ids[row * stride + i]]);
        };
    }
}
