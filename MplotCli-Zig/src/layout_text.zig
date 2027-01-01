//! Text measuring and wrapping for layout: one font at one size, with the metrics that spacing is based on.
const std = @import("std");
const font = @import("font.zig");
const geom = @import("geom.zig");
const text = @import("text.zig");
const Allocator = std.mem.Allocator;

pub const Type = struct {
    gpa: Allocator,
    font: *const font.Font,
    /// Em size in pixels.
    em: f32,
    /// Height of digits above the baseline, which labels are centered on.
    cap: f32,
    /// Of an ordinary line.
    ascent: f32,
    descent: f32,
    line_height: f32,
    /// Width of a digit, the unit of `lmargin` and `rmargin`.
    char_width: f32,

    pub fn init(gpa: Allocator, f: *const font.Font, em: f32) Allocator.Error!Type {
        const zero = try text.layout(gpa, f, "0", em, .left, false);
        var t: Type = .{
            .gpa = gpa,
            .font = f,
            .em = em,
            .cap = em * 0.72,
            .ascent = zero.ascent,
            .descent = zero.descent,
            .line_height = zero.line_height,
            .char_width = if (zero.width > 0) zero.width else em * 0.55,
        };
        if (zero.runs.len == 1 and zero.runs[0].glyphs.len == 1) {
            const run = zero.runs[0];
            var path: geom.Path = .{};
            try font.outline(run.font, gpa, run.glyphs[0].id, &path);
            var top: f32 = 0;
            for (path.points.items) |p| top = @max(top, p.y);
            if (top > 0.3 and top < 1.5) t.cap = top * run.size;
        }
        return t;
    }

    pub fn line(t: *const Type, s: []const u8, alignment: text.Align, markup: bool) Allocator.Error!text.Layout {
        return text.layout(t.gpa, t.font, s, t.em, alignment, markup);
    }

    /// Space the text needs above its first baseline. Accents reach into the padding around the text,
    /// but raised markup gets room of its own.
    pub fn above(t: *const Type, l: text.Layout) f32 {
        return t.cap + @max(0, l.ascent - t.ascent);
    }

    /// Distance from the first baseline to the bottom of the last line.
    pub fn below(t: *const Type, l: text.Layout) f32 {
        _ = t;
        return l.line_height * @as(f32, @floatFromInt(@max(l.lines, 1) - 1)) + l.descent;
    }

    pub fn height(t: *const Type, l: text.Layout) f32 {
        return t.above(l) + t.below(l);
    }

    /// Baseline of the first line that centers the text, judged by digit height, on `y`.
    pub fn centered(t: *const Type, l: text.Layout, y: f32) f32 {
        return y + (t.cap - l.line_height * @as(f32, @floatFromInt(@max(l.lines, 1) - 1))) / 2;
    }

    /// Lays out the text, breaking lines wider than `max_width`, at spaces where possible. Text beyond
    /// `max_lines` is replaced by dots.
    pub fn wrapped(t: *const Type, s: []const u8, alignment: text.Align, markup: bool, max_width: f32, max_lines: u32) Allocator.Error!text.Layout {
        const whole = try t.line(s, alignment, markup);
        if (whole.width <= max_width and whole.lines <= max_lines) return whole;
        return t.line(try t.wrap(s, markup, max_width, @max(1, max_lines)), alignment, markup);
    }

    fn wrap(t: *const Type, s: []const u8, markup: bool, max_width: f32, max_lines: u32) Allocator.Error![]const u8 {
        const space = (try t.line(" ", .left, false)).width;
        var out: std.ArrayList(u8) = .empty;
        var used: f32 = 0;
        var lines: u32 = 1;
        var i: usize = 0;
        // True at the start of a line, where no space is needed before the next word.
        var fresh = true;
        while (i < s.len) {
            if (s[i] == '\n' or s[i] == ' ') {
                if (s[i] == '\n') {
                    if (lines == max_lines) return dots(t.gpa, &out);
                    try out.append(t.gpa, '\n');
                    lines += 1;
                    used = 0;
                    fresh = true;
                }
                i += 1;
                continue;
            }
            var end = i;
            var units: usize = 0;
            while (end < s.len and s[end] != ' ' and s[end] != '\n') : (units += 1) end = unitEnd(s, end, markup);
            const width = (try t.line(s[i..end], .left, markup)).width;
            const gap: f32 = if (fresh) 0 else space;
            if (used + gap + width > max_width and !fresh) {
                if (lines == max_lines) return dots(t.gpa, &out);
                try out.append(t.gpa, '\n');
                lines += 1;
                used = 0;
                fresh = true;
                continue;
            }
            if (width > max_width) {
                // A word wider than the line: cut it into pieces of as many characters as fit on average.
                const share = max_width / width * 0.92 * @as(f32, @floatFromInt(units));
                const keep: usize = @max(1, std.math.lossyCast(usize, share));
                if (keep < units) {
                    end = i;
                    for (0..keep) |_| end = unitEnd(s, end, markup);
                    try out.appendSlice(t.gpa, s[i..end]);
                    i = end;
                    if (lines == max_lines) return dots(t.gpa, &out);
                    try out.append(t.gpa, '\n');
                    lines += 1;
                    used = 0;
                    fresh = true;
                    continue;
                }
            }
            if (!fresh) try out.append(t.gpa, ' ');
            try out.appendSlice(t.gpa, s[i..end]);
            used += gap + width;
            fresh = false;
            i = end;
        }
        return out.items;
    }
};

fn dots(gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error![]const u8 {
    try out.appendSlice(gpa, "...");
    return out.items;
}

/// End of the piece of text at `start` that must stay together: a character, with markup also an escape,
/// a raised or lowered item, or a group in braces.
fn unitEnd(s: []const u8, start: usize, markup: bool) usize {
    var i = start;
    if (markup) {
        while (i < s.len and (s[i] == '_' or s[i] == '^')) i += 1;
        if (i < s.len and s[i] == '{') {
            var depth: usize = 0;
            while (i < s.len) : (i += 1) {
                switch (s[i]) {
                    '\\' => i += 1,
                    '{' => depth += 1,
                    '}' => {
                        depth -= 1;
                        if (depth == 0) return i + 1;
                    },
                    else => {},
                }
            }
            return s.len;
        }
        if (i < s.len and s[i] == '\\') i += 1;
    }
    if (i >= s.len) return s.len;
    if (i > start and (s[i] == ' ' or s[i] == '\n') and s[i - 1] != '\\') return i;
    i += 1;
    while (i < s.len and s[i] & 0xC0 == 0x80) i += 1;
    return i;
}

test unitEnd {
    const t = std.testing;
    try t.expectEqual(1, unitEnd("abc", 0, true));
    try t.expectEqual(2, unitEnd("_ab", 0, true));
    try t.expectEqual(5, unitEnd("^{ab}c", 0, true));
    try t.expectEqual(2, unitEnd("\\_a", 0, true));
    try t.expectEqual(1, unitEnd("\\_a", 0, false));
    try t.expectEqual(2, unitEnd("\u{e9}a", 0, true));
    try t.expectEqual(3, unitEnd("{{a", 0, true));
    try t.expectEqual(1, unitEnd("_ a", 0, true));
    try t.expectEqual(1, unitEnd("\\", 0, true));
}

test "wrapping always ends and keeps every word when there is room" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const f: *const font.Font = try testFont(arena.allocator());
    const t: Type = try .init(arena.allocator(), f, 10);
    const s = try t.wrap("one two three four", true, 50, 20);
    var words = std.mem.tokenizeAny(u8, s, " \n");
    for ([_][]const u8{ "one", "two", "three", "four" }) |w| try std.testing.expectEqualStrings(w, words.next().?);
    try std.testing.expect(std.mem.indexOfScalar(u8, s, '\n') != null);
    for ([_][]const u8{ "", " ", "\n\n\n", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "_{aaaaaaaaaaaaaaaaaa", "^ ^ \\ ", "}}}}" }) |bad| {
        for ([_]f32{ -5, 0, 0.001, 30 }) |w| {
            _ = try t.wrapped(bad, .left, true, w, 3);
            _ = try t.wrapped(bad, .left, false, w, 1);
        }
    }
}

/// A font for tests, found without any font files.
pub fn testFont(gpa: Allocator) !*const font.Font {
    const env = try gpa.create(std.process.Environ.Map);
    env.* = .init(gpa);
    return font.find(gpa, std.testing.io, env, null);
}
