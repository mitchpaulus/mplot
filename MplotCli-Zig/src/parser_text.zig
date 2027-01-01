//! Text handling for scripts: decoding files, string escapes and Unicode whitespace.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Converts the bytes of a script to UTF-8 without a byte order mark. UTF-16 is recognized by its byte order mark.
pub fn decode(gpa: Allocator, bytes: []const u8) (Allocator.Error || error{InvalidText})![]const u8 {
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE")) return decodeUtf16(gpa, bytes[2..], .little);
    if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) return decodeUtf16(gpa, bytes[2..], .big);
    const text = std.mem.cutPrefix(u8, bytes, "\xEF\xBB\xBF") orelse bytes;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidText;
    return text;
}

fn decodeUtf16(gpa: Allocator, bytes: []const u8, endian: std.builtin.Endian) (Allocator.Error || error{InvalidText})![]const u8 {
    if (bytes.len % 2 != 0) return error.InvalidText;
    const units = try gpa.alloc(u16, bytes.len / 2);
    defer gpa.free(units);
    for (units, 0..) |*unit, i| {
        unit.* = std.mem.nativeToLittle(u16, std.mem.readInt(u16, bytes[i * 2 ..][0..2], endian));
    }
    return std.unicode.utf16LeToUtf8Alloc(gpa, units) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidText,
    };
}

/// The contents of a quoted string token. `\"` and `\\` stand for the second character, and any other
/// backslash is kept. Returns a part of `quoted` if there is nothing to replace.
pub fn unescape(gpa: Allocator, quoted: []const u8) Allocator.Error![]const u8 {
    const text = quoted[1 .. quoted.len - 1];
    const first = std.mem.findScalar(u8, text, '\\') orelse return text;
    const out = try gpa.alloc(u8, text.len);
    @memcpy(out[0..first], text[0..first]);
    var n = first;
    var i = first;
    while (i < text.len) : (i += 1) {
        out[n] = text[i];
        n += 1;
        if (text[i] != '\\' or i + 1 == text.len) continue;
        i += 1;
        if (text[i] == '\\' or text[i] == '"') n -= 1;
        out[n] = text[i];
        n += 1;
    }
    return out[0..n];
}

/// Removes quotes that are part of the contents of a string, as in `"\"flow\""`.
pub fn removeQuotes(text: []const u8) []const u8 {
    if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return text;
    return text[1 .. text.len - 1];
}

/// Removes Unicode whitespace from both ends.
pub fn trim(text: []const u8) []const u8 {
    var start: usize = 0;
    while (spaceAtStart(text[start..])) |len| start += len;
    var end = text.len;
    while (spaceAtEnd(text[start..end])) |len| end -= len;
    return text[start..end];
}

/// Null if there is nothing but whitespace.
pub fn nonBlank(text: []const u8) ?[]const u8 {
    return if (trim(text).len == 0) null else text;
}

fn spaceAtStart(text: []const u8) ?usize {
    if (text.len == 0) return null;
    if (text[0] < 0x80) return if (isAsciiSpace(text[0])) 1 else null;
    if (text.len >= 2 and isWideSpace(text[0..2])) return 2;
    if (text.len >= 3 and isWideSpace(text[0..3])) return 3;
    return null;
}

fn spaceAtEnd(text: []const u8) ?usize {
    if (text.len == 0) return null;
    const last = text[text.len - 1];
    if (last < 0x80) return if (isAsciiSpace(last)) 1 else null;
    if (text.len >= 2 and isWideSpace(text[text.len - 2 ..])) return 2;
    if (text.len >= 3 and isWideSpace(text[text.len - 3 ..])) return 3;
    return null;
}

fn isAsciiSpace(c: u8) bool {
    return c == ' ' or (c >= 9 and c <= 13);
}

fn isWideSpace(text: []const u8) bool {
    if (text.len == 2) return text[0] == 0xC2 and (text[1] == 0x85 or text[1] == 0xA0);
    if (text[0] & 0xF0 != 0xE0) return false;
    const point = std.unicode.utf8Decode3(text[0..3].*) catch return false;
    return switch (point) {
        0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

test decode {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try std.testing.expectEqualStrings("x", try decode(gpa, "\xEF\xBB\xBFx"));
    try std.testing.expectEqualStrings("x\u{e9}\u{1F600}", try decode(gpa, "\xFF\xFEx\x00\xE9\x00\x3D\xD8\x00\xDE"));
    try std.testing.expectEqualStrings("x\u{e9}", try decode(gpa, "\xFE\xFF\x00x\x00\xE9"));
    try std.testing.expectError(error.InvalidText, decode(gpa, "a\xFFb"));
    try std.testing.expectError(error.InvalidText, decode(gpa, "\xFF\xFEx"));
    try std.testing.expectError(error.InvalidText, decode(gpa, "\xFF\xFE\x3D\xD8"));
    try std.testing.expectEqualStrings("", try decode(gpa, ""));
}

test unescape {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try std.testing.expectEqualStrings("plain", try unescape(gpa, "\"plain\""));
    try std.testing.expectEqualStrings("a\"b\\c\\td\\", try unescape(gpa, "\"a\\\"b\\\\c\\td\\\""));
    try std.testing.expectEqualStrings("", try unescape(gpa, "\"\""));
}

test trim {
    try std.testing.expectEqualStrings("a b", trim(" \t\na b\x0b\r\n"));
    try std.testing.expectEqualStrings("a", trim("\u{a0}\u{3000}a\u{2003}\u{85}"));
    try std.testing.expectEqualStrings("\u{200b}", trim(" \u{200b} "));
    try std.testing.expectEqual(null, nonBlank(" \u{a0}"));
    try std.testing.expectEqualStrings(" a", nonBlank(" a").?);
    for ([_][]const u8{ "\xa0", "ab\u{e9}", "\u{1F600}", "\u{20ac}", "\x80\x80\x80" }) |text| {
        try std.testing.expectEqualStrings(text, trim(text));
    }
}
