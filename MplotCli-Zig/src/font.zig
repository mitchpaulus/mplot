//! Fonts: finding one by family name, glyph metrics, kerning and outlines.
//!
//! `font_sfnt.zig`, `font_cff.zig` and `font_kern.zig` read font files, `font_lookup.zig` finds them, and
//! `font_builtin.zig` has the glyphs that are drawn when there is no font file.
//! `find`, `resolve` and `kerning` fill caches and belong to one thread. `outline` and `familyName` only read, so
//! several threads may call them.
const std = @import("std");
const builtin = @import("builtin");
const geom = @import("geom.zig");
const diag = @import("diag.zig");
const sfnt = @import("font_sfnt.zig");
const kern = @import("font_kern.zig");
const lookup = @import("font_lookup.zig");
const drawn = @import("font_builtin.zig");
const Allocator = std.mem.Allocator;

/// `.{}` is the built-in font. Lengths are in em unless a name says otherwise.
pub const Font = struct {
    units_per_em: u16 = drawn.units_per_em,
    /// Family without the style, empty for the built-in font.
    family: []const u8 = "",
    /// 100 to 900, 400 is regular.
    weight: u16 = 400,
    italic: bool = false,
    /// Height of capitals and digits.
    cap_height: f32 = drawn.cap_height,
    /// Depth of letters such as p. Positive.
    descent: f32 = drawn.descent,
    /// Distance between baselines.
    line_height: f32 = drawn.line_height,
    /// File the font is from, empty for the built-in font.
    path: []const u8 = "",
    /// Null for the built-in font.
    face: ?*const sfnt.Face = null,
    cache: ?*Cache = null,

    /// Above the baseline. Chosen so that capitals and digits are centered between ascent and descent, which leaves
    /// about a fifth of an em for accents.
    pub fn ascent(f: *const Font) f32 {
        return f.cap_height + f.descent;
    }
};

pub const Glyph = struct { id: u32, x: f32 };

/// Shaped text in one font at one size.
pub const Run = struct {
    font: *const Font,
    /// Em size in pixels.
    size: f32,
    /// Offset of the run's baseline start from the text origin, in pixels, y down.
    dx: f32,
    dy: f32,
    /// UTF-8, markup removed.
    text: []const u8,
    /// `x` is relative to the run start, in pixels.
    glyphs: []const Glyph,
    /// Advance width in pixels.
    width: f32,
};

/// Glyph for a character, and the font that has it.
pub const Resolved = struct {
    font: *const Font,
    glyph: u32,
    advance: f32,
    /// Reach above and below the baseline, y up. Measured for characters from 128 on, zero below.
    top: f32 = 0,
    bottom: f32 = 0,
};

/// What is remembered about a font while text is laid out.
const Cache = struct {
    /// For everything below, which lives as long as the font.
    gpa: Allocator,
    /// Finds fonts for missing characters. Null for fonts that are themselves such a fallback.
    fallbacks: ?*Fallbacks,
    /// For characters below 128. A glyph of `unknown` has not been looked up yet.
    ascii: [128]Resolved = @splat(.{ .font = &built_in, .glyph = unknown, .advance = 0 }),
    others: std.AutoHashMapUnmanaged(u21, Resolved) = .empty,
    kerning: ?kern.Kerning = null,
    /// Direct mapped.
    pairs: [512]Pair = @splat(.{}),

    /// Starts over with the characters.
    fn forget(c: *Cache) void {
        if (c.fallbacks) |fallbacks| fallbacks.* = .{ .system = fallbacks.system };
        c.ascii = @splat(.{ .font = &built_in, .glyph = unknown, .advance = 0 });
        c.others.clearRetainingCapacity();
    }

    const unknown = std.math.maxInt(u32);
    const Pair = struct { key: u32 = unknown, value: f32 = 0 };
};

const built_in: Font = .{};

/// The font for a family name, or the default font. Falls back to the built-in font, so a missing font is not an error.
/// The name may end with a style ("Arial Bold"), and may be a comma separated list in order of preference.
pub fn find(gpa: Allocator, io: std.Io, environ: *const std.process.Environ.Map, family: ?[]const u8) diag.Error!*const Font {
    const system = try gpa.create(lookup.System);
    system.* = try .init(gpa, io, environ);
    return findIn(system, family);
}

/// The fonts of several plots. Each is looked up and opened once. Fallbacks for missing characters are chosen anew for
/// every plot, because the choice depends on the characters before, and a plot must not depend on other plots.
pub const Finder = struct {
    /// For the fonts. It must outlive them.
    gpa: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    found: std.StringHashMapUnmanaged(*const Font) = .empty,

    /// Like `find`, once per plot. The name is copied.
    pub fn get(f: *Finder, family: ?[]const u8) diag.Error!*const Font {
        // Without a name the default font is taken, and an empty name gives the same.
        const name = family orelse "";
        if (f.found.get(name)) |font| {
            if (font.cache) |cache| cache.forget();
            return font;
        }
        const font = try find(f.gpa, f.io, f.environ, name);
        try f.found.put(f.gpa, try f.gpa.dupe(u8, name), font);
        return font;
    }
};

fn findIn(system: *lookup.System, family: ?[]const u8) Allocator.Error!*const Font {
    const fallbacks = try system.gpa.create(Fallbacks);
    fallbacks.* = .{ .system = system };
    const found = try search(system, family orelse "") orelse {
        const f = try system.gpa.create(Font);
        const cache = try system.gpa.create(Cache);
        cache.* = .{ .gpa = system.gpa, .fallbacks = fallbacks };
        f.* = .{ .cache = cache };
        return f;
    };
    return open(system.gpa, found, fallbacks);
}

fn search(system: *lookup.System, families: []const u8) Allocator.Error!?lookup.Found {
    var names = std.mem.tokenizeScalar(u8, families, ',');
    while (names.next()) |part| {
        const name = std.mem.trim(u8, part, " \t\"'");
        if (name.len == 0) continue;
        if (try system.exact(name)) |f| return f;
        const style = lookup.splitStyle(name);
        for (substitutes) |s| {
            if (!s.replaces(name, style)) continue;
            var buffer: [160]u8 = undefined;
            for (s.with) |other| {
                const styled = std.fmt.bufPrint(&buffer, "{s} {s}", .{ other, style.words }) catch other;
                if (try system.exact(styled)) |f| return f;
            }
        }
    }
    for (default_families) |name| if (system.knownFamily(name)) |f| return f;
    for (default_families) |name| if (try system.exact(name)) |f| return f;
    // Any font with Latin letters is better than the built-in one.
    var entries: [8]lookup.Entry = undefined;
    for (try system.candidates('e', &entries)) |e| {
        const f = try system.openEntry(e) orelse continue;
        if (f.face.glyph('e') != 0 and f.face.glyph('0') != 0) return f;
    }
    return null;
}

const default_families: []const []const u8 = switch (builtin.os.tag) {
    .windows => &.{ "Segoe UI", "Arial", "Noto Sans", "DejaVu Sans", "Liberation Sans" },
    .macos => &.{ "Helvetica", "Arial", "Noto Sans", "DejaVu Sans", "Liberation Sans" },
    else => &.{ "Noto Sans", "DejaVu Sans", "Liberation Sans", "Arial", "Nimbus Sans", "Cantarell", "Roboto" },
};

/// Fonts of the same or nearly the same widths, for names that are often asked for and not installed.
const Substitute = struct {
    /// Normalized names.
    names: []const []const u8,
    with: []const []const u8,

    fn replaces(s: Substitute, name: []const u8, style: lookup.SplitName) bool {
        for (s.names) |n| {
            if (lookup.sameName(name, n) or lookup.sameName(style.family, n)) return true;
        }
        return false;
    }
};

const substitutes = [_]Substitute{
    .{
        .names = &.{ "helvetica", "helvetica neue", "arial", "arial mt", "swiss" },
        .with = &.{ "Arial", "Liberation Sans", "Nimbus Sans", "Helvetica", "Arimo", "TeX Gyre Heros", "FreeSans" },
    },
    .{
        .names = &.{ "times", "times new roman", "times roman", "times new roman ps", "serif" },
        .with = &.{ "Times New Roman", "Liberation Serif", "Nimbus Roman", "Times", "Tinos", "TeX Gyre Termes", "FreeSerif", "Noto Serif", "DejaVu Serif" },
    },
    .{
        .names = &.{ "courier", "courier new", "courier new ps" },
        .with = &.{ "Courier New", "Liberation Mono", "Nimbus Mono PS", "Courier", "Cousine", "TeX Gyre Cursor", "FreeMono" },
    },
    .{
        .names = &.{ "monospace", "mono", "menlo", "consolas", "monaco" },
        .with = &.{ "DejaVu Sans Mono", "Liberation Mono", "Noto Sans Mono", "Menlo", "Consolas", "Courier New" },
    },
    .{ .names = &.{"calibri"}, .with = &.{"Carlito"} },
    .{ .names = &.{"cambria"}, .with = &.{"Caladea"} },
    .{ .names = &.{"georgia"}, .with = &.{"Gelasio"} },
    .{ .names = &.{"verdana"}, .with = &.{"DejaVu Sans"} },
};

fn open(gpa: Allocator, found: lookup.Found, fallbacks: ?*Fallbacks) Allocator.Error!*const Font {
    const face = try gpa.create(sfnt.Face);
    face.* = found.face;
    const cache = try gpa.create(Cache);
    cache.* = .{ .gpa = gpa, .fallbacks = fallbacks };
    var buffer: [1024]u8 = undefined;
    const names = face.names(&buffer);
    const style = face.style();
    const em: f32 = @floatFromInt(face.units_per_em);
    const line = @as(f32, @floatFromInt(@as(i32, face.line_ascent) - face.line_descent + @max(face.line_gap, 0))) / em;
    const f = try gpa.create(Font);
    f.* = .{
        .units_per_em = face.units_per_em,
        .family = try gpa.dupe(u8, names.family),
        .weight = style.weight,
        .italic = style.italic,
        .line_height = std.math.clamp(line, 1.1, 1.4),
        .path = found.path,
        .face = face,
        .cache = cache,
    };
    if (own(f, 'H')) |g| if (try reach(gpa, f, g.glyph)) |e| {
        f.cap_height = std.math.clamp(e[1], 0.4, 1);
    };
    if (own(f, 'p')) |g| if (try reach(gpa, f, g.glyph)) |e| {
        f.descent = std.math.clamp(-e[0], 0.1, 0.4);
    };
    return f;
}

/// Lowest and highest y of a glyph in em. Control points count, which for intact fonts makes no difference.
/// Null if the glyph has no outline.
fn reach(gpa: Allocator, f: *const Font, glyph: u32) Allocator.Error!?[2]f32 {
    if (f.face) |face| if (face.headerExtent(glyph)) |e| {
        const em: f32 = @floatFromInt(f.units_per_em);
        return .{ @as(f32, @floatFromInt(e[0])) / em, @as(f32, @floatFromInt(e[1])) / em };
    };
    var buffer: [4096]u8 align(8) = undefined;
    var scratch: std.heap.BufferFirstAllocator = .init(&buffer, gpa);
    const a = scratch.allocator();
    var path: geom.Path = .{};
    defer path.verbs.deinit(a);
    defer path.points.deinit(a);
    try outline(f, a, glyph, &path);
    if (path.points.items.len == 0) return null;
    var low = path.points.items[0].y;
    var high = low;
    for (path.points.items) |p| {
        low = @min(low, p.y);
        high = @max(high, p.y);
    }
    return .{ low, high };
}

/// Glyph, advance and font for a character. Looks in other installed fonts and then in the built-in one if `f` does
/// not have it. A character that none of them have is shown as a box.
pub fn resolve(f: *const Font, gpa: Allocator, code: u21) Allocator.Error!Resolved {
    const cache = f.cache orelse return own(f, code) orelse missing(code);
    if (code < cache.ascii.len) {
        const known = &cache.ascii[code];
        if (known.glyph == Cache.unknown) known.* = try resolveUncached(f, cache, code);
        return known.*;
    }
    const entry = try cache.others.getOrPut(cache.gpa, code);
    if (!entry.found_existing) {
        errdefer _ = cache.others.remove(code);
        entry.value_ptr.* = try measured(gpa, try resolveUncached(f, cache, code));
    }
    return entry.value_ptr.*;
}

fn resolveUncached(f: *const Font, cache: *Cache, code: u21) Allocator.Error!Resolved {
    if (own(f, code)) |r| return r;
    if (plainForm(code)) |plain| if (own(f, plain)) |r| return r;
    if (cache.fallbacks) |fallbacks| if (try fallbacks.find(code)) |r| return r;
    return missing(code);
}

/// Sets the vertical reach of a glyph.
fn measured(gpa: Allocator, r: Resolved) Allocator.Error!Resolved {
    var m = r;
    if (try reach(gpa, r.font, r.glyph)) |e| {
        m.bottom = std.math.clamp(e[0], -2, 2);
        m.top = std.math.clamp(e[1], -2, 2);
    }
    return m;
}

fn own(f: *const Font, code: u21) ?Resolved {
    const face = f.face orelse {
        const g = drawn.glyph(code);
        return if (g == 0) null else .{ .font = f, .glyph = g, .advance = drawn.advance(g) };
    };
    const g = face.glyph(code);
    if (g == 0) return null;
    return .{ .font = f, .glyph = g, .advance = @as(f32, @floatFromInt(face.advance(g))) / @as(f32, @floatFromInt(f.units_per_em)) };
}

fn missing(code: u21) Resolved {
    const g = drawn.glyph(code);
    return .{ .font = &built_in, .glyph = g, .advance = drawn.advance(g) };
}

/// Characters that look the same as, or stand in for, another one that more fonts have.
fn plainForm(code: u21) ?u21 {
    return switch (code) {
        0x00a0, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => ' ',
        0x2010, 0x2011, 0x2212 => '-',
        0x00b5 => 0x03bc,
        0x03bc => 0x00b5,
        0x2126 => 0x03a9,
        0x212b => 0x00c5,
        0x2018, 0x2019, 0x2032 => '\'',
        0x201c, 0x201d, 0x2033 => '"',
        else => null,
    };
}

/// Fonts for characters that the chosen font does not have, opened when they are first needed.
const Fallbacks = struct {
    system: *lookup.System,
    opened: std.ArrayList(*const Font) = .empty,
    next_known: usize = 0,
    attempts: usize = 0,

    const known = [_][]const u8{
        "Noto Sans",      "DejaVu Sans",        "Arial",             "Segoe UI",         "Segoe UI Symbol",
        "Noto Sans Math", "Noto Sans Symbols2", "Noto Sans Symbols", "Arial Unicode MS", "Apple Symbols",
    };
    /// Per character.
    const max_candidates = 24;
    /// Per font, so that a text with many unusual characters does not open files without end.
    const max_attempts = 300;

    fn find(s: *Fallbacks, code: u21) Allocator.Error!?Resolved {
        for (s.opened.items) |f| if (own(f, code)) |r| return r;
        while (s.next_known < known.len) {
            const found = s.system.knownFamily(known[s.next_known]);
            s.next_known += 1;
            if (found) |x| if (try s.take(x, code)) |r| return r;
        }
        if (drawn.glyph(code) != 0 or s.attempts >= max_attempts) return null;
        var entries: [max_candidates]lookup.Entry = undefined;
        for (try s.system.candidates(code, &entries)) |e| {
            s.attempts += 1;
            const found = try s.system.openEntry(e) orelse continue;
            if (found.face.glyph(code) == 0) continue;
            if (try s.take(found, code)) |r| return r;
        }
        return null;
    }

    fn take(s: *Fallbacks, found: lookup.Found, code: u21) Allocator.Error!?Resolved {
        const gpa = s.system.gpa;
        const f = try open(gpa, found, null);
        try s.opened.append(gpa, f);
        return own(f, code);
    }
};

/// Change of the advance between two glyphs of the font, in em.
pub fn kerning(f: *const Font, left: u32, right: u32) Allocator.Error!f32 {
    const face = f.face orelse return 0;
    const cache = f.cache orelse return 0;
    if (cache.kerning == null) cache.kerning = try .open(cache.gpa, face);
    const k = &cache.kerning.?;
    if (k.none() or left > 0xffff or right > 0xffff) return 0;
    const key = left << 16 | right;
    const slot = &cache.pairs[(key *% 0x9E3779B1) >> (32 - 9)];
    if (slot.key != key) {
        const units: f32 = @floatFromInt(k.pair(left, right));
        slot.* = .{ .key = key, .value = units / @as(f32, @floatFromInt(f.units_per_em)) };
    }
    return slot.value;
}

/// Appends the glyph's outline. 1.0 is one em, y is up, the origin is on the baseline.
/// Filled with the nonzero winding rule.
pub fn outline(f: *const Font, gpa: Allocator, glyph: u32, out: *geom.Path) Allocator.Error!void {
    if (f.face) |face| return face.outline(gpa, glyph, out);
    return drawn.outline(gpa, glyph, out);
}

/// Family name without the style, which is in `weight` and `italic`.
pub fn familyName(f: *const Font) []const u8 {
    return if (f.family.len > 0) f.family else "sans-serif";
}
