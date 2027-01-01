//! Pair kerning from the GPOS table, or from a `kern` table of format 0.
//! The bytes are untrusted, reads are checked and lists are limited.
const std = @import("std");
const sfnt = @import("font_sfnt.zig");
const Bytes = sfnt.Bytes;
const tag = sfnt.tag;
const Allocator = std.mem.Allocator;

const max_subtables = 1024;

pub const Kerning = struct {
    /// GPOS pair adjustment subtables in the order they apply.
    subtables: []const Subtable = &.{},
    /// Sorted pairs of a `kern` table, 6 bytes each.
    pairs: Bytes = .{},

    const Subtable = struct { table: Bytes, lookup: u16 };

    pub fn open(gpa: Allocator, face: *const sfnt.Face) Allocator.Error!Kerning {
        const subtables = try pairSubtables(gpa, face.gpos);
        if (subtables.len > 0) return .{ .subtables = subtables };
        return .{ .pairs = kernPairs(face.kern) };
    }

    pub fn none(k: *const Kerning) bool {
        return k.subtables.len == 0 and k.pairs.d.len == 0;
    }

    /// Change of the left glyph's advance, in font units.
    pub fn pair(k: *const Kerning, left: u32, right: u32) i32 {
        if (left > 0xffff or right > 0xffff) return 0;
        if (k.subtables.len == 0) return k.tablePair(left << 16 | right);
        var sum: i32 = 0;
        var done: ?u16 = null;
        for (k.subtables) |s| {
            // Within a lookup, the first subtable that knows the pair decides.
            if (done == s.lookup) continue;
            if (pairValue(s.table, @intCast(left), @intCast(right))) |v| {
                sum += v;
                done = s.lookup;
            }
        }
        return sum;
    }

    fn tablePair(k: *const Kerning, key: u32) i32 {
        var low: usize = 0;
        var high: usize = k.pairs.d.len / 6;
        while (low < high) {
            const middle = (low + high) / 2;
            const at = k.pairs.long(6 * middle);
            if (at == key) return k.pairs.i(6 * middle + 4);
            if (at < key) low = middle + 1 else high = middle;
        }
        return 0;
    }
};

fn kernPairs(t: Bytes) Bytes {
    // The header is 4 bytes long in Microsoft's version and 8 in Apple's, which starts with 1.0 as a 32 bit number.
    const apple = t.long(0) == 0x00010000;
    const count = if (apple) t.long(4) else t.u(2);
    const header: usize = if (apple) 8 else 6;
    var at: usize = if (apple) 8 else 4;
    for (0..@min(count, 32)) |_| {
        const coverage = t.u(at + 4);
        const length: usize = if (apple) t.long(at) else t.u(at + 2);
        const horizontal = if (apple) coverage & 0xe000 == 0 else coverage & 7 == 1;
        const format = if (apple) coverage & 0xff else coverage >> 8;
        if (horizontal and format == 0) {
            const pairs: usize = t.u(at + header);
            // The length field is too small for large tables, so the pair count decides.
            return t.sub(at + header + 8, 6 * pairs);
        }
        if (length == 0) break;
        at += length;
    }
    return .{};
}

/// Subtables of the lookups that the `kern` feature of the Latin or default script uses.
fn pairSubtables(gpa: Allocator, gpos: Bytes) Allocator.Error![]const Kerning.Subtable {
    var list: std.ArrayList(Kerning.Subtable) = .empty;
    if (gpos.d.len < 10) return &.{};
    const language = languageSystem(gpos.from(gpos.u(4))) orelse return &.{};
    const features = gpos.from(gpos.u(6));
    const lookups = gpos.from(gpos.u(8));

    var wanted: [32]u16 = undefined;
    var n: usize = 0;
    for (0..language.u(4)) |k| {
        const at = 6 + 2 * k;
        if (at >= language.d.len) break;
        const record = 2 + 6 * @as(usize, language.u(at));
        if (features.long(record) != tag("kern")) continue;
        const feature = features.from(features.u(record + 4));
        for (0..feature.u(2)) |j| {
            if (n == wanted.len or 4 + 2 * j >= feature.d.len) break;
            const index = feature.u(4 + 2 * j);
            if (std.mem.findScalar(u16, wanted[0..n], index) != null) continue;
            wanted[n] = index;
            n += 1;
        }
    }
    std.mem.sort(u16, wanted[0..n], {}, std.sort.asc(u16));

    for (wanted[0..n]) |index| {
        if (index >= lookups.u(0)) continue;
        const lookup = lookups.from(lookups.u(2 + 2 * @as(usize, index)));
        const kind = lookup.u(0);
        if (kind != 2 and kind != 9) continue;
        for (0..lookup.u(4)) |k| {
            if (list.items.len == max_subtables or 6 + 2 * k >= lookup.d.len) break;
            var table = lookup.from(lookup.u(6 + 2 * k));
            if (kind == 9) {
                if (table.u(0) != 1 or table.u(2) != 2) continue;
                table = table.from(table.long(4));
            }
            if (table.d.len >= 10) try list.append(gpa, .{ .table = table, .lookup = index });
        }
    }
    return list.items;
}

fn languageSystem(scripts: Bytes) ?Bytes {
    const count = @min(scripts.u(0), scripts.d.len / 6);
    var script: ?Bytes = null;
    var best: u8 = 0;
    for (0..count) |k| {
        const rank: u8 = switch (scripts.long(2 + 6 * k)) {
            tag("latn") => 3,
            tag("DFLT") => 2,
            else => 1,
        };
        if (rank <= best) continue;
        best = rank;
        script = scripts.from(scripts.u(2 + 6 * k + 4));
    }
    const s = script orelse return null;
    if (s.u(0) != 0) return s.from(s.u(0));
    return if (s.u(2) > 0) s.from(s.u(8)) else null;
}

/// Kerning of a pair in one subtable, null if the subtable does not have the pair.
fn pairValue(t: Bytes, left: u16, right: u16) ?i32 {
    const covered = coverageIndex(t.from(t.u(2)), left) orelse return null;
    const first_format = t.u(4);
    const first_size = 2 * @as(usize, @popCount(first_format));
    const record_size = first_size + 2 * @as(usize, @popCount(t.u(6)));
    // The x advance comes after the x and y placement, if they are there.
    const has_advance = first_format & 4 != 0;
    const advance_at = 2 * @as(usize, @popCount(first_format & 3));
    switch (t.u(0)) {
        1 => {
            if (covered >= t.u(8)) return null;
            const set = t.from(t.u(10 + 2 * covered));
            const size = 2 + record_size;
            var low: usize = 0;
            var high: usize = set.u(0);
            while (low < high) {
                const middle = (low + high) / 2;
                const at = 2 + middle * size;
                const glyph = set.u(at);
                if (glyph == right) return if (has_advance) set.i(at + 2 + advance_at) else 0;
                if (glyph < right) low = middle + 1 else high = middle;
            }
            return null;
        },
        2 => {
            const a = classOf(t.from(t.u(8)), left);
            const b = classOf(t.from(t.u(10)), right);
            const columns: usize = t.u(14);
            if (a >= t.u(12) or b >= columns) return null;
            return if (has_advance) t.i(16 + (a * columns + b) * record_size + advance_at) else 0;
        },
        else => return null,
    }
}

fn coverageIndex(t: Bytes, glyph: u16) ?usize {
    var low: usize = 0;
    var high: usize = t.u(2);
    switch (t.u(0)) {
        1 => while (low < high) {
            const middle = (low + high) / 2;
            const g = t.u(4 + 2 * middle);
            if (g == glyph) return middle;
            if (g < glyph) low = middle + 1 else high = middle;
        },
        2 => while (low < high) {
            const middle = (low + high) / 2;
            const at = 4 + 6 * middle;
            if (glyph < t.u(at)) {
                high = middle;
            } else if (glyph > t.u(at + 2)) {
                low = middle + 1;
            } else return @as(usize, t.u(at + 4)) + glyph - t.u(at);
        },
        else => {},
    }
    return null;
}

fn classOf(t: Bytes, glyph: u16) usize {
    switch (t.u(0)) {
        1 => {
            const first = t.u(2);
            if (glyph < first or glyph - first >= t.u(4)) return 0;
            return t.u(6 + 2 * @as(usize, glyph - first));
        },
        2 => {
            var low: usize = 0;
            var high: usize = t.u(2);
            while (low < high) {
                const middle = (low + high) / 2;
                const at = 4 + 6 * middle;
                if (glyph < t.u(at)) {
                    high = middle;
                } else if (glyph > t.u(at + 2)) {
                    low = middle + 1;
                } else return t.u(at + 4);
            }
            return 0;
        },
        else => return 0,
    }
}
