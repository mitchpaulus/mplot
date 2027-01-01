//! sfnt font files: TrueType and OpenType tables and glyf outlines.
//! The bytes are untrusted. Every read is checked and a read outside a table gives zero, so damage shows up as
//! a missing or odd glyph. Loops are bounded by table sizes, and composite glyphs by a depth and a count limit.
const std = @import("std");
const geom = @import("geom.zig");
const cff = @import("font_cff.zig");
const Allocator = std.mem.Allocator;

/// A byte range with big endian reads that give zero outside of it.
pub const Bytes = struct {
    d: []const u8 = &.{},

    pub inline fn byte(b: Bytes, at: usize) u8 {
        return if (at < b.d.len) b.d[at] else 0;
    }
    pub inline fn u(b: Bytes, at: usize) u16 {
        return if (at < b.d.len and b.d.len - at >= 2) std.mem.readInt(u16, b.d[at..][0..2], .big) else 0;
    }
    pub inline fn i(b: Bytes, at: usize) i16 {
        return @bitCast(b.u(at));
    }
    pub inline fn long(b: Bytes, at: usize) u32 {
        return if (at < b.d.len and b.d.len - at >= 4) std.mem.readInt(u32, b.d[at..][0..4], .big) else 0;
    }
    /// The part from `at`, at most `len` bytes, clamped to the range.
    pub fn sub(b: Bytes, at: usize, len: usize) Bytes {
        if (at >= b.d.len) return .{};
        return .{ .d = b.d[at..][0..@min(len, b.d.len - at)] };
    }
    pub fn from(b: Bytes, at: usize) Bytes {
        return b.sub(at, std.math.maxInt(usize));
    }
};

pub const OpenError = error{BadFont};

pub const Names = struct {
    /// Family shared by all weights if the font has one (name 16), otherwise name 1.
    family: []const u8 = "",
    /// Name 1, where a weight such as "Light" can be part of the family.
    legacy_family: []const u8 = "",
    full: []const u8 = "",
    postscript: []const u8 = "",
};

/// Weight from 100 (thin) to 900 (black), width from 1 (narrowest) to 9 with 5 as normal.
pub const Style = struct {
    weight: u16 = 400,
    width: u16 = 5,
    italic: bool = false,

    /// How different two styles are, zero if they are the same. Italics weigh most, then width, then weight.
    pub fn distance(a: Style, b: Style) u32 {
        const weight: u32 = @abs(@as(i32, a.weight) - b.weight);
        const width: u32 = @abs(@as(i32, a.width) - b.width);
        return weight + 300 * width + @as(u32, if (a.italic != b.italic) 4000 else 0);
    }
};

/// Number of fonts in the file: 1, or more for a collection.
pub fn faceCount(data: []const u8) u32 {
    const b: Bytes = .{ .d = data };
    if (b.long(0) != tag("ttcf")) return 1;
    return @intCast(@min(b.long(8), (data.len -| 12) / 4, 256));
}

pub const Face = struct {
    units_per_em: u16,
    num_glyphs: u32,
    num_h_metrics: u32,
    long_loca: bool,
    /// Ascent, descent (negative) and gap of a line, in font units.
    line_ascent: i16,
    line_descent: i16,
    line_gap: i16,
    hmtx: Bytes,
    loca: Bytes,
    glyf: Bytes,
    name: Bytes,
    os2: Bytes,
    head: Bytes,
    kern: Bytes,
    gpos: Bytes,
    cmap: Cmap,
    cff: ?cff.Cff,

    pub fn open(data: []const u8, index: u32) OpenError!Face {
        const file: Bytes = .{ .d = data };
        var base: usize = 0;
        if (file.long(0) == tag("ttcf")) {
            if (index >= faceCount(data)) return error.BadFont;
            base = file.long(12 + 4 * @as(usize, index));
        } else if (index != 0) return error.BadFont;
        const version = file.long(base);
        if (version != 0x00010000 and version != tag("true") and version != tag("OTTO")) return error.BadFont;

        var t: Tables = .{};
        for (0..file.u(base + 4)) |k| {
            const record = base + 12 + 16 * k;
            if (record >= data.len) break;
            const range = file.sub(file.long(record + 8), file.long(record + 12));
            switch (file.long(record)) {
                tag("head") => t.head = range,
                tag("maxp") => t.maxp = range,
                tag("hhea") => t.hhea = range,
                tag("hmtx") => t.hmtx = range,
                tag("cmap") => t.cmap = range,
                tag("loca") => t.loca = range,
                tag("glyf") => t.glyf = range,
                tag("CFF ") => t.cff = range,
                tag("name") => t.name = range,
                tag("OS/2") => t.os2 = range,
                tag("kern") => t.kern = range,
                tag("GPOS") => t.gpos = range,
                else => {},
            }
        }
        if (t.head.d.len < 52 or t.maxp.d.len < 6 or t.hhea.d.len < 36 or t.hmtx.d.len < 4) return error.BadFont;
        const outlines = if (t.cff.d.len > 0) cff.Cff.open(t.cff) else null;
        if (outlines == null and (t.glyf.d.len == 0 or t.loca.d.len == 0)) return error.BadFont;
        const units = t.head.u(18);

        var face: Face = .{
            .units_per_em = if (units >= 16 and units <= 16384) units else return error.BadFont,
            .num_glyphs = t.maxp.u(4),
            .num_h_metrics = @min(t.hhea.u(34), t.hmtx.d.len / 4),
            .long_loca = t.head.u(50) != 0,
            .line_ascent = t.hhea.i(4),
            .line_descent = t.hhea.i(6),
            .line_gap = t.hhea.i(8),
            .hmtx = t.hmtx,
            .loca = t.loca,
            .glyf = t.glyf,
            .name = t.name,
            .os2 = t.os2,
            .head = t.head,
            .kern = t.kern,
            .gpos = t.gpos,
            .cmap = .open(t.cmap),
            .cff = outlines,
        };
        if (face.num_h_metrics == 0 or face.num_glyphs == 0) return error.BadFont;
        // Bit 7 of fsSelection asks for the typographic metrics.
        if (t.os2.d.len >= 74 and (t.os2.u(62) & 0x80 != 0 or face.line_ascent == 0)) {
            face.line_ascent = t.os2.i(68);
            face.line_descent = t.os2.i(70);
            face.line_gap = t.os2.i(72);
        }
        return face;
    }

    /// Glyph for a code point, 0 if the font has none.
    pub fn glyph(f: *const Face, code: u21) u32 {
        const g = f.cmap.lookup(code);
        return if (g < f.num_glyphs) g else 0;
    }

    /// Advance width in font units.
    pub fn advance(f: *const Face, g: u32) u16 {
        return f.hmtx.u(4 * @as(usize, @min(g, f.num_h_metrics - 1)));
    }

    fn leftBearing(f: *const Face, g: u32) i16 {
        if (g < f.num_h_metrics) return f.hmtx.i(4 * @as(usize, g) + 2);
        return f.hmtx.i(4 * @as(usize, f.num_h_metrics) + 2 * @as(usize, g - f.num_h_metrics));
    }

    fn glyphData(f: *const Face, g: u32) Bytes {
        if (g >= f.num_glyphs) return .{};
        const size: usize = if (f.long_loca) 4 else 2;
        if ((@as(usize, g) + 2) * size > f.loca.d.len) return .{};
        const start: usize, const end: usize = if (f.long_loca)
            .{ f.loca.long(4 * @as(usize, g)), f.loca.long(4 * @as(usize, g) + 4) }
        else
            .{ 2 * @as(usize, f.loca.u(2 * @as(usize, g))), 2 * @as(usize, f.loca.u(2 * @as(usize, g) + 2)) };
        if (end <= start) return .{};
        return f.glyf.sub(start, end - start);
    }

    /// Appends the outline, scaled to one em, y up.
    pub fn outline(f: *const Face, gpa: Allocator, g: u32, out: *geom.Path) Allocator.Error!void {
        const scale = 1 / @as(f32, @floatFromInt(f.units_per_em));
        if (f.cff) |*c| return c.outline(gpa, g, scale, out);
        const data = f.glyphData(g);
        if (data.d.len < 10) return;

        var buffer: [6144]u8 align(8) = undefined;
        var scratch: std.heap.BufferFirstAllocator = .init(&buffer, gpa);
        const a = scratch.allocator();
        var b: Builder = .{ .gpa = a };
        defer b.points.deinit(a);
        defer b.ends.deinit(a);
        try b.add(f, data, 0);
        // The left side bearing places the outline, and matches the stored coordinates in nearly every font.
        const shift: f32 = @floatFromInt(@as(i32, f.leftBearing(g)) - data.i(2));
        try b.emit(gpa, scale, shift, out);
    }

    /// Lowest and highest y of a glyph in font units, from the glyph header. Null for CFF fonts and empty glyphs.
    pub fn headerExtent(f: *const Face, g: u32) ?[2]i16 {
        if (f.cff != null) return null;
        const data = f.glyphData(g);
        return if (data.d.len < 10) null else .{ data.i(4), data.i(8) };
    }

    pub fn style(f: *const Face) Style {
        const mac = f.head.u(44);
        if (f.os2.d.len < 64) return .{ .weight = if (mac & 1 != 0) 700 else 400, .italic = mac & 2 != 0 };
        var s: Style = .{ .weight = f.os2.u(4), .width = f.os2.u(6) };
        // Some old fonts store weights as 1 to 9.
        if (s.weight < 10) s.weight *= 100;
        if (s.weight == 0 or s.weight > 1000) s.weight = 400;
        if (s.width < 1 or s.width > 9) s.width = 5;
        s.italic = f.os2.u(62) & 0x201 != 0 or mac & 2 != 0;
        return s;
    }

    /// Names as UTF-8, in English if the font has them in English. They live in `buffer`.
    pub fn names(f: *const Face, buffer: *[1024]u8) Names {
        const t = f.name;
        const strings = t.u(4);
        // Names 1, 4, 6 and 16. Lower rank is better.
        const ids = [4]u16{ 1, 4, 6, 16 };
        var best: [4]usize = @splat(0);
        var rank: [4]u8 = @splat(255);
        for (0..@min(t.u(2), (t.d.len -| 6) / 12)) |k| {
            const record = 6 + 12 * k;
            const slot = std.mem.findScalar(u16, &ids, t.u(record + 6)) orelse continue;
            const platform = t.u(record);
            const language = t.u(record + 4);
            const r: u8 = switch (platform) {
                3 => if (language == 0x409) 0 else if (language & 0xff == 9) 1 else 4,
                0 => 2,
                1 => if (language == 0) 3 else 5,
                else => continue,
            };
            if (r < rank[slot]) {
                rank[slot] = r;
                best[slot] = record;
            }
        }
        var found: [4][]const u8 = @splat("");
        var used: usize = 0;
        for (&found, best, rank) |*s, record, r| {
            if (r == 255) continue;
            const text = t.sub(@as(usize, strings) + t.u(record + 10), t.u(record + 8));
            const room = buffer[used..][0 .. buffer.len / 4];
            s.* = if (t.u(record) == 1) decodeMac(text, room) else decodeUtf16(text, room);
            used += buffer.len / 4;
        }
        return .{
            .legacy_family = found[0],
            .full = found[1],
            .postscript = found[2],
            .family = if (found[3].len > 0) found[3] else found[0],
        };
    }
};

const Tables = struct {
    head: Bytes = .{},
    maxp: Bytes = .{},
    hhea: Bytes = .{},
    hmtx: Bytes = .{},
    cmap: Bytes = .{},
    loca: Bytes = .{},
    glyf: Bytes = .{},
    cff: Bytes = .{},
    name: Bytes = .{},
    os2: Bytes = .{},
    kern: Bytes = .{},
    gpos: Bytes = .{},
};

pub fn tag(comptime s: *const [4]u8) u32 {
    return comptime std.mem.readInt(u32, s, .big);
}

fn decodeMac(text: Bytes, out: []u8) []const u8 {
    var n: usize = 0;
    for (text.d) |c| {
        if (n == out.len) break;
        out[n] = if (c >= 32 and c < 127) c else '?';
        n += 1;
    }
    return out[0..n];
}

fn decodeUtf16(text: Bytes, out: []u8) []const u8 {
    var n: usize = 0;
    var at: usize = 0;
    while (at + 2 <= text.d.len) : (at += 2) {
        var code: u21 = text.u(at);
        if (code >= 0xD800 and code < 0xDC00) {
            const low = text.u(at + 2);
            if (low >= 0xDC00 and low < 0xE000) {
                code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
                at += 2;
            }
        }
        if (code < 32) continue;
        if (out.len - n < 4) break;
        n += std.unicode.utf8Encode(code, out[n..]) catch continue;
    }
    return out[0..n];
}

/// Character to glyph map. Reads subtable formats 4 and 12, and formats 0 and 6 as a last resort.
pub const Cmap = struct {
    table: Bytes = .{},
    format: u16 = 0xffff,
    /// A symbol font, which keeps its characters at U+F000.
    symbol: bool = false,

    fn open(cmap: Bytes) Cmap {
        var best: Cmap = .{};
        var best_rank: u8 = 0;
        for (0..@min(cmap.u(2), (cmap.d.len -| 4) / 8)) |k| {
            const record = 4 + 8 * k;
            const platform = cmap.u(record);
            const encoding = cmap.u(record + 2);
            const t = cmap.from(cmap.long(record + 4));
            const format = t.u(0);
            const rank: u8 = switch (format) {
                12 => if (platform == 3 or platform == 0) 5 else 0,
                4 => if (platform == 3 and encoding == 1) 4 else if (platform == 0) 3 else if (platform == 3 and encoding == 0) 2 else 0,
                0, 6 => if (platform == 1 and encoding == 0) 1 else 0,
                else => 0,
            };
            if (rank > best_rank and t.d.len >= 6) {
                best_rank = rank;
                best = .{ .table = t, .format = format, .symbol = platform == 3 and encoding == 0 };
            }
        }
        return best;
    }

    pub fn lookup(c: Cmap, code: u21) u32 {
        switch (c.format) {
            4 => {
                if (code > 0xffff) return 0;
                const g = c.segment(@intCast(code));
                if (g == 0 and c.symbol and code < 0x100) return c.segment(0xF000 + @as(u16, @intCast(code)));
                return g;
            },
            12 => {
                var low: usize = 0;
                var high: usize = c.groups();
                while (low < high) {
                    const middle = (low + high) / 2;
                    const at = 16 + 12 * middle;
                    if (code > c.table.long(at + 4)) {
                        low = middle + 1;
                    } else if (code < c.table.long(at)) {
                        high = middle;
                    } else return c.table.long(at + 8) +% (code - c.table.long(at));
                }
                return 0;
            },
            // Mac Roman equals ASCII up to 126.
            0 => return if (code < 127) c.table.byte(6 + @as(usize, code)) else 0,
            6 => {
                const first = c.table.u(6);
                if (code >= 127 or code < first or code - first >= c.table.u(8)) return 0;
                return c.table.u(10 + 2 * @as(usize, code - first));
            },
            else => return 0,
        }
    }

    fn groups(c: Cmap) usize {
        return @min(c.table.long(12), (c.table.d.len -| 16) / 12);
    }

    fn segment(c: Cmap, code: u16) u32 {
        const t = c.table;
        const twice: usize = t.u(6) & 0xfffe;
        var low: usize = 0;
        var high: usize = twice / 2;
        while (low < high) {
            const middle = (low + high) / 2;
            if (t.u(14 + 2 * middle) < code) low = middle + 1 else high = middle;
        }
        if (low >= twice / 2) return 0;
        const start = t.u(16 + twice + 2 * low);
        if (code < start) return 0;
        const delta = t.u(16 + 2 * twice + 2 * low);
        const range_at = 16 + 3 * twice + 2 * low;
        const range = t.u(range_at);
        if (range == 0) return code +% delta;
        if (range == 0xffff) return 0;
        const g = t.u(range_at + range + 2 * @as(usize, code - start));
        return if (g == 0) 0 else g +% delta;
    }

    /// Which blocks of 256 code points (basic plane) and of 1024 code points (plane 1) have characters.
    pub fn coverage(c: Cmap) Coverage {
        var r: Coverage = .{};
        switch (c.format) {
            4 => {
                const twice: usize = c.table.u(6) & 0xfffe;
                for (0..twice / 2) |k| {
                    const start = c.table.u(16 + twice + 2 * k);
                    const end = c.table.u(14 + 2 * k);
                    if (start == 0xffff or end < start) continue;
                    r.add(start, end);
                }
            },
            12 => for (0..c.groups()) |k| {
                const start = c.table.long(16 + 12 * k);
                const end = c.table.long(20 + 12 * k);
                if (end >= start) r.add(start, end);
            },
            0, 6 => r.add(32, 126),
            else => {},
        }
        return r;
    }
};

pub const Coverage = struct {
    basic: u256 = 0,
    plane1: u64 = 0,

    fn add(c: *Coverage, start: u32, end: u32) void {
        if (start < 0x10000) c.basic |= bits(u256, start >> 8, @min(end, 0xffff) >> 8);
        if (end >= 0x10000 and start < 0x20000)
            c.plane1 |= bits(u64, (@max(start, 0x10000) - 0x10000) >> 10, (@min(end, 0x1ffff) - 0x10000) >> 10);
    }
    fn bits(comptime T: type, first: u32, last: u32) T {
        const top = @bitSizeOf(T) - 1;
        return (@as(T, std.math.maxInt(T)) >> @intCast(top - (last - first))) << @intCast(first);
    }
    pub fn has(c: Coverage, code: u21) bool {
        if (code < 0x10000) return c.basic >> @intCast(code >> 8) & 1 != 0;
        if (code < 0x20000) return c.plane1 >> @intCast((code - 0x10000) >> 10) & 1 != 0;
        return false;
    }
};

const max_depth = 6;
const max_parts = 128;
const max_points = 1 << 16;
/// Coordinates are limited to this many font units, which no intact font reaches.
pub const max_unit: f32 = 1 << 16;

/// Collects the points of a glyph and its components in font units.
const Builder = struct {
    gpa: Allocator,
    points: std.ArrayList(Point) = .empty,
    /// Index after the last point of each contour.
    ends: std.ArrayList(u32) = .empty,
    parts: u32 = 0,

    const Point = struct { x: f32, y: f32, on: bool };

    fn add(b: *Builder, f: *const Face, data: Bytes, depth: u32) Allocator.Error!void {
        const contours = data.i(0);
        if (contours >= 0) return b.addSimple(data, @intCast(contours));
        if (depth < max_depth) return b.addComposite(f, data, depth);
    }

    fn addSimple(b: *Builder, data: Bytes, contours: usize) Allocator.Error!void {
        if (contours == 0 or 10 + 2 * contours + 2 > data.d.len) return;
        const first = b.points.items.len;
        const count: usize = @as(usize, data.u(10 + 2 * (contours - 1))) + 1;
        if (first + count > max_points) return;
        var previous: usize = 0;
        for (0..contours) |k| {
            const end = @as(usize, data.u(10 + 2 * k)) + 1;
            if (end < previous or end > count) return;
            previous = end;
        }

        var at = 10 + 2 * contours;
        at += 2 + @as(usize, data.u(at));
        try b.points.ensureUnusedCapacity(b.gpa, count);
        try b.ends.ensureUnusedCapacity(b.gpa, contours);
        const points = b.points.addManyAsSliceAssumeCapacity(count);
        var flags: [256]u8 = undefined;
        // The flags come first, then all x, then all y. Flags are kept in the points' x until they are replaced.
        var k: usize = 0;
        while (k < count) {
            if (at >= data.d.len) return b.points.shrinkRetainingCapacity(first);
            const flag = data.byte(at);
            at += 1;
            var repeat: usize = 1;
            if (flag & 8 != 0) {
                repeat += data.byte(at);
                at += 1;
            }
            repeat = @min(repeat, count - k);
            for (points[k..][0..repeat]) |*p| p.* = .{ .x = @floatFromInt(flag), .y = 0, .on = flag & 1 != 0 };
            k += repeat;
        }
        k = 0;
        // Both coordinate arrays follow the flags, so the start of y is known after x has been read. The flag of a
        // point is needed twice; blocks of 256 keep a copy.
        var x: i32 = 0;
        var y: i32 = 0;
        var y_at = at;
        for (points) |p| y_at += coordinateSize(@intFromFloat(p.x), 2, 16);
        while (k < count) {
            const n = @min(flags.len, count - k);
            const block = points[k..][0..n];
            for (block, flags[0..n]) |p, *flag| flag.* = @intFromFloat(p.x);
            for (block, flags[0..n]) |*p, flag| {
                x +%= coordinate(data, &at, flag, 2, 16);
                y +%= coordinate(data, &y_at, flag, 4, 32);
                p.x = @floatFromInt(x);
                p.y = @floatFromInt(y);
            }
            k += n;
        }
        for (0..contours) |c| b.ends.appendAssumeCapacity(@intCast(first + data.u(10 + 2 * c) + 1));
    }

    fn coordinateSize(flag: u8, short: u8, same: u8) usize {
        return if (flag & short != 0) 1 else if (flag & same != 0) 0 else 2;
    }

    fn coordinate(data: Bytes, at: *usize, flag: u8, short: u8, same: u8) i32 {
        if (flag & short != 0) {
            const v: i32 = data.byte(at.*);
            at.* += 1;
            return if (flag & same != 0) v else -v;
        }
        if (flag & same != 0) return 0;
        const v = data.i(at.*);
        at.* += 2;
        return v;
    }

    fn addComposite(b: *Builder, f: *const Face, data: Bytes, depth: u32) Allocator.Error!void {
        var at: usize = 10;
        const parent = b.points.items.len;
        while (at + 4 <= data.d.len and b.parts < max_parts) {
            b.parts += 1;
            const flags = data.u(at);
            const child = data.u(at + 2);
            at += 4;
            var arg1: i32 = undefined;
            var arg2: i32 = undefined;
            const by_offset = flags & 2 != 0;
            if (flags & 1 != 0) {
                arg1 = if (by_offset) data.i(at) else data.u(at);
                arg2 = if (by_offset) data.i(at + 2) else data.u(at + 2);
                at += 4;
            } else {
                arg1 = if (by_offset) @as(i8, @bitCast(data.byte(at))) else data.byte(at);
                arg2 = if (by_offset) @as(i8, @bitCast(data.byte(at + 1))) else data.byte(at + 1);
                at += 2;
            }
            // x' = m0 x + m2 y, y' = m1 x + m3 y
            var m = [4]f32{ 1, 0, 0, 1 };
            if (flags & 0x08 != 0) {
                m[0] = f2dot14(data.i(at));
                m[3] = m[0];
                at += 2;
            } else if (flags & 0x40 != 0) {
                m[0] = f2dot14(data.i(at));
                m[3] = f2dot14(data.i(at + 2));
                at += 4;
            } else if (flags & 0x80 != 0) {
                for (&m, 0..) |*v, k| v.* = f2dot14(data.i(at + 2 * k));
                at += 8;
            }

            const first = b.points.items.len;
            try b.add(f, f.glyphData(child), depth + 1);
            const points = b.points.items[first..];
            for (points) |*p| p.* = .{ .x = m[0] * p.x + m[2] * p.y, .y = m[1] * p.x + m[3] * p.y, .on = p.on };
            var dx: f32 = 0;
            var dy: f32 = 0;
            if (by_offset) {
                dx = @floatFromInt(arg1);
                dy = @floatFromInt(arg2);
                if (flags & 0x800 != 0) {
                    dx *= @sqrt(m[0] * m[0] + m[1] * m[1]);
                    dy *= @sqrt(m[2] * m[2] + m[3] * m[3]);
                }
            } else {
                // Places point arg2 of the component on point arg1 of what is there already.
                const to = parent + @as(usize, @intCast(arg1));
                const moved = first + @as(usize, @intCast(arg2));
                if (to < first and moved < b.points.items.len) {
                    dx = b.points.items[to].x - b.points.items[moved].x;
                    dy = b.points.items[to].y - b.points.items[moved].y;
                }
            }
            if (dx != 0 or dy != 0) for (points) |*p| {
                p.x += dx;
                p.y += dy;
            };
            if (flags & 0x20 == 0) break;
        }
    }

    fn f2dot14(v: i16) f32 {
        return @as(f32, @floatFromInt(v)) / 16384;
    }

    fn emit(b: *const Builder, gpa: Allocator, scale: f32, shift: f32, out: *geom.Path) Allocator.Error!void {
        // A contour of n points gives at most n + 2 verbs and 2 n + 3 points.
        try out.verbs.ensureUnusedCapacity(gpa, b.points.items.len + 2 * b.ends.items.len);
        try out.points.ensureUnusedCapacity(gpa, 2 * b.points.items.len + 3 * b.ends.items.len);
        var start: usize = 0;
        for (b.ends.items) |end| {
            defer start = end;
            if (end < start + 2) continue;
            emitContour(b.points.items[start..end], scale, shift, out);
        }
    }

    /// Between two off-curve points there is an implied on-curve point halfway.
    fn emitContour(points: []const Point, scale: f32, shift: f32, out: *geom.Path) void {
        const S = struct {
            scale: f32,
            shift: f32,
            out: *geom.Path,
            fn place(s: @This(), p: Point) geom.Point {
                const x = std.math.clamp(p.x + s.shift, -max_unit, max_unit);
                const y = std.math.clamp(p.y, -max_unit, max_unit);
                return .{ .x = x * s.scale, .y = y * s.scale };
            }
            fn quad(s: @This(), c: Point, p: Point) void {
                s.out.verbs.appendAssumeCapacity(.quad);
                s.out.points.appendAssumeCapacity(s.place(c));
                s.out.points.appendAssumeCapacity(s.place(p));
            }
            fn middle(a: Point, c: Point) Point {
                return .{ .x = (a.x + c.x) / 2, .y = (a.y + c.y) / 2, .on = true };
            }
        };
        const s: S = .{ .scale = scale, .shift = shift, .out = out };
        const last = points[points.len - 1];
        var rest = points;
        const first: Point = if (points[0].on) p: {
            rest = points[1..];
            break :p points[0];
        } else if (last.on) p: {
            rest = points[0 .. points.len - 1];
            break :p last;
        } else S.middle(last, points[0]);

        out.verbs.appendAssumeCapacity(.move);
        out.points.appendAssumeCapacity(s.place(first));
        var control: ?Point = null;
        for (rest) |p| {
            if (control) |c| {
                if (p.on) {
                    s.quad(c, p);
                    control = null;
                } else {
                    s.quad(c, S.middle(c, p));
                    control = p;
                }
            } else if (p.on) {
                out.verbs.appendAssumeCapacity(.line);
                out.points.appendAssumeCapacity(s.place(p));
            } else control = p;
        }
        if (control) |c| s.quad(c, first);
        out.verbs.appendAssumeCapacity(.close);
    }
};
