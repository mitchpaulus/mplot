//! Turns label text into positioned glyphs: markup, line breaks, kerning, measuring and alignment.
//!
//! Markup: `_` lowers and `^` raises the next character or `{group}`. Groups nest. An index and an exponent at the
//! same place (`x_i^2`) are set above each other. A backslash makes the next character literal. Everything that is
//! not complete markup is shown as it is: braces elsewhere, braces without a partner on the same line, and `_` or `^`
//! in front of a space, another `_` or `^`, or the end of the line.
const std = @import("std");
const font = @import("font.zig");
const Allocator = std.mem.Allocator;

pub const Align = enum { left, center, right };

pub const Layout = struct {
    /// The first line's baseline is at dy = 0. With `left`, lines start at dx = 0; with `center` they are
    /// centered on dx = 0; with `right` they end at dx = 0.
    runs: []const font.Run,
    /// Widest line.
    width: f32,
    /// Of the first line, above its baseline. Positive.
    ascent: f32,
    /// Below the last line's baseline. Positive.
    descent: f32,
    line_height: f32,
    lines: u32,
    /// Of the base font and size. Without raised or lowered text, `ascent - descent` equals it, so text centered by
    /// its box has centered digits.
    cap_height: f32,

    /// From the top of the first line to the bottom of the last.
    pub fn height(l: Layout) f32 {
        return l.ascent + l.descent + l.line_height * @as(f32, @floatFromInt(l.lines - 1));
    }
};

/// Size of raised and lowered text relative to the text around it.
const script_scale = 0.7;
/// Nested markup stops shrinking here, relative to the base size.
const smallest_scale = 0.3;
/// Shifts in em of the surrounding text. An index and an exponent above each other do not touch.
const raise = 0.4;
const lower = 0.2;
/// Advance of a tab in em.
const tab_width = 2;

pub fn layout(gpa: Allocator, f: *const font.Font, text: []const u8, size_px: f32, alignment: Align, markup: bool) Allocator.Error!Layout {
    const size: f32 = if (size_px > 0 and size_px < 1e6) size_px else 0;
    var s: Shaper = .{ .gpa = gpa, .base = f, .size = size };
    // Every byte gives at most one glyph, and an invalid byte becomes a replacement character of three bytes. Runs
    // point into these lists, so they must not grow.
    try s.glyphs.ensureTotalCapacityPrecise(gpa, text.len);
    try s.text.ensureTotalCapacityPrecise(gpa, text.len + 2 * invalidBytes(text));

    const marked = markup and std.mem.findAny(u8, text, "_^\\") != null;
    const base: Level = .{ .size = size, .dy = 0 };
    var partners: []usize = &.{};
    if (marked) partners = try gpa.alloc(usize, text.len);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        s.beginLine();
        if (marked) {
            matchBraces(line, partners[0..line.len]);
            try s.marked(line, partners[0..line.len], base);
        } else {
            var at: usize = 0;
            while (at < line.len) at += try s.put(line[at..], base);
        }
        try s.endLine();
    }
    return s.finish(alignment);
}

fn invalidBytes(text: []const u8) usize {
    if (isAscii(text)) return 0;
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const d = decode(text[at..]);
        if (d.code == replacement and d.len == 1) n += 1;
        at += d.len;
    }
    return n;
}

fn isAscii(text: []const u8) bool {
    const n = std.simd.suggestVectorLength(u8) orelse 16;
    var at: usize = 0;
    while (text.len - at >= n) : (at += n) {
        const v: @Vector(n, u8) = text[at..][0..n].*;
        if (@reduce(.Or, v) >= 0x80) return false;
    }
    for (text[at..]) |c| if (c >= 0x80) return false;
    return true;
}

const replacement = 0xfffd;
const Decoded = struct { code: u21, len: usize };

/// The first character. An invalid byte gives U+FFFD with a length of 1.
fn decode(text: []const u8) Decoded {
    const c = text[0];
    if (c < 0x80) return .{ .code = c, .len = 1 };
    const invalid: Decoded = .{ .code = replacement, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(c) catch return invalid;
    if (n > text.len) return invalid;
    const code = std.unicode.utf8Decode(text[0..n]) catch return invalid;
    return .{ .code = code, .len = n };
}

/// Control characters and invisible formatting characters take no space and are left out.
fn isIgnored(code: u21) bool {
    return switch (code) {
        0...8, 10...31, 127...159, 0xad, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0xfe00...0xfe0f, 0xfeff, 0xfffe, 0xffff => true,
        else => false,
    };
}

/// Size in pixels and baseline offset, y down.
const Level = struct { size: f32, dy: f32 };

const no_partner = std.math.maxInt(usize);

/// For every opening brace the position of its closing brace, and `no_partner` if it has none. Open braces that wait
/// for a partner form a list linked through `partners`.
fn matchBraces(line: []const u8, partners: []usize) void {
    var open: usize = no_partner;
    var at: usize = 0;
    while (at < line.len) : (at += 1) switch (line[at]) {
        '\\' => at += 1,
        '{' => {
            partners[at] = open;
            open = at;
        },
        '}' => if (open != no_partner) {
            const outer = partners[open];
            partners[open] = at;
            open = outer;
        },
        else => {},
    };
    while (open != no_partner) {
        const outer = partners[open];
        partners[open] = no_partner;
        open = outer;
    }
}

const Shaper = struct {
    gpa: Allocator,
    base: *const font.Font,
    size: f32,
    runs: std.ArrayList(font.Run) = .empty,
    glyphs: std.ArrayList(font.Glyph) = .empty,
    text: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(Line) = .empty,
    groups: std.ArrayList(Group) = .empty,

    /// End of the current line so far.
    x: f32 = 0,
    line: Line = undefined,
    /// The run that characters are added to.
    run: ?OpenRun = null,
    /// The index or exponent that was just set at the current level.
    script: ?Script = null,

    const Line = struct {
        /// Runs before this number belong to this line or earlier ones.
        end_run: usize,
        width: f32,
        /// Reach above and below the baseline.
        above: f32,
        below: f32,
    };
    const OpenRun = struct {
        font: *const font.Font,
        level: Level,
        start: f32,
        first_glyph: usize,
        first_byte: usize,
        last: u32,
    };
    const Script = struct { side: u8, start: f32, end: f32 };
    const Group = struct { outer: Level, beside: ?Script, side: u8, start: f32, end: usize };

    fn beginLine(s: *Shaper) void {
        s.x = 0;
        s.script = null;
        s.line = .{ .end_run = 0, .width = 0, .above = s.base.ascent() * s.size, .below = s.base.descent * s.size };
    }

    fn endLine(s: *Shaper) Allocator.Error!void {
        try s.closeRun();
        s.line.width = s.x;
        s.line.end_run = s.runs.items.len;
        try s.lines.append(s.gpa, s.line);
    }

    fn finish(s: *Shaper, alignment: Align) Layout {
        const lines = s.lines.items;
        // All lines have the same distance, large enough for the tallest neighbors.
        var line_height = s.base.line_height * s.size;
        for (lines[1..], lines[0 .. lines.len - 1]) |line, previous| {
            line_height = @max(line_height, previous.below + line.above);
        }
        var width: f32 = 0;
        var first_run: usize = 0;
        for (lines, 0..) |line, k| {
            const shift: f32 = switch (alignment) {
                .left => 0,
                .center => -line.width / 2,
                .right => -line.width,
            };
            for (s.runs.items[first_run..line.end_run]) |*r| {
                r.dx += shift;
                r.dy += line_height * @as(f32, @floatFromInt(k));
            }
            first_run = line.end_run;
            width = @max(width, line.width);
        }
        return .{
            .runs = s.runs.items,
            .width = width,
            .ascent = lines[0].above,
            .descent = lines[lines.len - 1].below,
            .line_height = line_height,
            .lines = std.math.lossyCast(u32, lines.len),
            .cap_height = s.base.cap_height * s.size,
        };
    }

    fn marked(s: *Shaper, line: []const u8, partners: []const usize, base: Level) Allocator.Error!void {
        var level = base;
        var at: usize = 0;
        while (true) {
            if (s.groups.lastPtr()) |g| if (at == g.end) {
                level = g.outer;
                s.endScript(g.*);
                _ = s.groups.pop();
                at += 1;
                continue;
            };
            if (at >= line.len) break;
            const c = line[at];
            const rest = line[at + 1 ..];
            if (c == '\\' and rest.len > 0) {
                s.script = null;
                at += 1 + try s.put(rest, level);
                continue;
            }
            if ((c == '_' or c == '^') and rest.len > 0) {
                const is_group = rest[0] == '{' and partners[at + 1] != no_partner;
                const single: usize = switch (rest[0]) {
                    ' ', '\t', '\r', '_', '^', '{', '}' => 0,
                    '\\' => if (rest.len > 1) 2 else 0,
                    else => 1,
                };
                if (is_group or single > 0) {
                    const group = s.beginScript(c, level);
                    const inner = s.scriptLevel(c, level);
                    if (is_group) {
                        try s.groups.append(s.gpa, group);
                        s.groups.items[s.groups.items.len - 1].end = partners[at + 1];
                        level = inner;
                        at += 2;
                    } else {
                        at += single + try s.put(line[at + single ..], inner);
                        s.endScript(group);
                    }
                    continue;
                }
            }
            s.script = null;
            at += try s.put(line[at..], level);
        }
    }

    fn scriptLevel(s: *const Shaper, side: u8, outer: Level) Level {
        const shift: f32 = if (side == '^') -raise else lower;
        return .{ .size = @max(outer.size * script_scale, s.size * smallest_scale), .dy = outer.dy + shift * outer.size };
    }

    /// Sets the position for an index or exponent: at the start of the one on the other side if that was just set.
    fn beginScript(s: *Shaper, side: u8, outer: Level) Group {
        var beside = s.script;
        if (beside) |b| {
            if (b.side == side) beside = null else s.x = b.start;
        }
        s.script = null;
        return .{ .outer = outer, .beside = beside, .side = side, .start = s.x, .end = 0 };
    }

    fn endScript(s: *Shaper, g: Group) void {
        if (g.beside) |b| {
            s.x = @max(s.x, b.end);
            s.script = null;
        } else s.script = .{ .side = g.side, .start = g.start, .end = s.x };
    }

    /// Adds the first character of `text` and returns its length.
    fn put(s: *Shaper, text: []const u8, level: Level) Allocator.Error!usize {
        const d = decode(text);
        if (isIgnored(d.code)) return d.len;
        const code = if (d.code == '\t') ' ' else d.code;
        const g = try font.resolve(s.base, s.gpa, code);
        if (s.run) |*r| {
            if (r.font == g.font and r.level.size == level.size and r.level.dy == level.dy) {
                s.x += level.size * try font.kerning(g.font, r.last, g.glyph);
                r.last = g.glyph;
            } else try s.closeRun();
        }
        if (s.run == null) s.run = .{
            .font = g.font,
            .level = level,
            .start = s.x,
            .first_glyph = s.glyphs.items.len,
            .first_byte = s.text.items.len,
            .last = g.glyph,
        };
        s.glyphs.appendAssumeCapacity(.{ .id = g.glyph, .x = s.x - s.run.?.start });
        if (code == replacement) {
            s.text.appendSliceAssumeCapacity("\u{fffd}");
        } else if (code == ' ') {
            s.text.appendAssumeCapacity(' ');
        } else s.text.appendSliceAssumeCapacity(text[0..d.len]);
        s.x += level.size * if (d.code == '\t') tab_width else g.advance;
        // Only unusual characters reach out of the font's ascent and descent.
        s.line.above = @max(s.line.above, g.top * level.size - level.dy);
        s.line.below = @max(s.line.below, level.dy - g.bottom * level.size);
        return d.len;
    }

    fn closeRun(s: *Shaper) Allocator.Error!void {
        const r = s.run orelse return;
        s.run = null;
        if (r.level.dy != 0) {
            s.line.above = @max(s.line.above, s.base.ascent() * r.level.size - r.level.dy);
            s.line.below = @max(s.line.below, s.base.descent * r.level.size + r.level.dy);
        }
        try s.runs.append(s.gpa, .{
            .font = r.font,
            .size = r.level.size,
            .dx = r.start,
            .dy = r.level.dy,
            .text = s.text.items[r.first_byte..],
            .glyphs = s.glyphs.items[r.first_glyph..],
            .width = s.x - r.start,
        });
    }
};

const testing = std.testing;

/// The font with no fields set is the built-in one, which is the same everywhere.
const plain: font.Font = .{};

fn expectRuns(text: []const u8, markup: bool, expected: []const struct { []const u8, std.math.Order }) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = try layout(arena.allocator(), &plain, text, 10, .left, markup);
    try testing.expectEqual(expected.len, l.runs.len);
    for (l.runs, expected) |run, e| {
        try testing.expectEqualStrings(e[0], run.text);
        try testing.expectEqual(e[1], std.math.order(run.dy, 0));
        try testing.expectEqual(e[1] == .eq, run.size == 10);
    }
}

test "markup raises and lowers characters and groups" {
    try expectRuns("x_1y", true, &.{ .{ "x", .eq }, .{ "1", .gt }, .{ "y", .eq } });
    try expectRuns("x^{10}", true, &.{ .{ "x", .eq }, .{ "10", .lt } });
    try expectRuns("x_1y", false, &.{.{ "x_1y", .eq }});
    try expectRuns("a\\_b\\\\", true, &.{.{ "a_b\\", .eq }});
}

test "incomplete markup is shown" {
    for ([_][]const u8{ "a_", "a^ b", "a_{b", "{a}", "__", "}", "_}", "\\" }) |text| {
        try expectRuns(text, true, &.{.{ text, .eq }});
    }
}

test "an index and an exponent start at the same place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = try layout(arena.allocator(), &plain, "x_i^2y", 10, .left, true);
    try testing.expectEqual(4, l.runs.len);
    try testing.expectEqual(l.runs[1].dx, l.runs[2].dx);
    try testing.expect(l.runs[3].dx >= l.runs[1].dx + @max(l.runs[1].width, l.runs[2].width) - 0.001);
}

test "lines and alignment" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    for ([_]Align{ .left, .center, .right }, [_]f32{ 0, -0.5, -1 }) |alignment, shift| {
        const l = try layout(gpa, &plain, "wide line\n\nab", 10, alignment, true);
        try testing.expectEqual(3, l.lines);
        try testing.expectEqual(2, l.runs.len);
        try testing.expectEqual(l.width, l.runs[0].width);
        for (l.runs) |run| try testing.expectApproxEqAbs(shift * run.width, run.dx, 0.001);
        try testing.expectApproxEqAbs(2 * l.line_height, l.runs[1].dy, 0.001);
    }
    const empty = try layout(gpa, &plain, "", 10, .left, true);
    try testing.expectEqual(0, empty.width);
    try testing.expectEqual(0, empty.runs.len);
}

test "any bytes give valid text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (0..2000) |_| {
        defer _ = arena.reset(.retain_capacity);
        var bytes: [40]u8 = undefined;
        const text = bytes[0..r.uintAtMost(usize, bytes.len)];
        for (text) |*b| b.* = if (r.boolean()) r.int(u8) else "_^{}\\\n a"[r.uintLessThan(usize, 8)];
        const l = try layout(arena.allocator(), &plain, text, 12, .center, true);
        for (l.runs) |run| {
            try testing.expect(std.unicode.utf8ValidateSlice(run.text));
            try testing.expect(std.math.isFinite(run.dx) and std.math.isFinite(run.width));
        }
    }
}
