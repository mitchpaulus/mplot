//! Splits an mplot script into tokens. At each position the longest match wins.
const std = @import("std");
const Allocator = std.mem.Allocator;
const keywords = @import("keywords.zig");

pub const Tag = keywords.Tag;

/// `source[start..end]` is the text of the token.
pub const Token = struct { tag: Tag, start: u32, end: u32 };

/// A problem at `source[start..end]`.
pub const Problem = struct { start: u32, end: u32, message: []const u8 };

pub const Result = struct {
    /// Ends with one `eof` token.
    tokens: []const Token,
    problems: []const Problem,
};

/// Reading stops after this many problems, so a file that is not a script does not produce endless output.
pub const max_problems = 50;

/// `source` must be shorter than 4 GiB.
pub fn tokenize(gpa: Allocator, source: []const u8) Allocator.Error!Result {
    std.debug.assert(source.len < std.math.maxInt(u32));
    var lexer: Lexer = .{ .gpa = gpa, .source = source };
    try lexer.tokens.ensureTotalCapacity(gpa, @min(source.len / 4 + 8, 4096));
    while (lexer.pos < source.len and lexer.problems.items.len < max_problems) try lexer.next();
    const end: u32 = @intCast(source.len);
    try lexer.tokens.append(gpa, .{ .tag = .eof, .start = end, .end = end });
    return .{ .tokens = lexer.tokens.items, .problems = lexer.problems.items };
}

const Lexer = struct {
    gpa: Allocator,
    source: []const u8,
    pos: usize = 0,
    tokens: std.ArrayList(Token) = .empty,
    problems: std.ArrayList(Problem) = .empty,
    /// One past the last line feed, found when the first `//` is met.
    last_line_end: ?usize = null,

    fn next(l: *Lexer) Allocator.Error!void {
        const rest = l.source[l.pos..];
        switch (rest[0]) {
            ' ', '\t', '\r', '\n' => l.pos += 1,
            '*' => try l.add(.asterisk, 1),
            ',' => try l.add(.comma, 1),
            ':' => try l.add(.colon, 1),
            '(' => try l.add(.lparen, 1),
            ')' => try l.add(.rparen, 1),
            '+' => try l.add(.plus, 1),
            '=' => try l.add(.equal, 1),
            '<' => if (at(rest, 1) == '=') try l.add(.less_equal, 2) else try l.add(.less, 1),
            '>' => if (at(rest, 1) == '=') try l.add(.greater_equal, 2) else try l.add(.greater, 1),
            '!' => if (at(rest, 1) == '=') try l.add(.not_equal, 2) else try l.unknown(),
            '-' => {
                const dashes = countWhile(rest, isDash);
                if (dashes >= 3) try l.add(.plot_separator, dashes) else try l.add(.minus, 1);
            },
            '/' => if (at(rest, 1) == '/') try l.lineComment() else try l.add(.slash, 1),
            '{' => try l.comment(),
            '"' => try l.string(),
            '#' => if (rest.len >= 7 and countWhile(rest[1..7], isHex) == 6) try l.add(.hex_color, 7) else try l.add(.pound, 1),
            '$' => switch (at(rest, 1)) {
                'x' => try l.add(.column_x, 2),
                'y' => try l.add(.column_y, 2),
                '0'...'9' => try l.add(.column, 1 + countWhile(rest[1..], std.ascii.isDigit)),
                else => try l.fail(1, "'$' must be followed by a column number, 'x' or 'y'"),
            },
            '\\' => {
                const letters = countWhile(rest[1..], isNameByte);
                if (letters > 0) try l.add(.identifier, 1 + letters) else try l.unknown();
            },
            '0'...'9' => try l.number(),
            'T' => {
                const len = timeLength(rest[1..]);
                if (len > 0) try l.add(.time, 1 + len) else try l.word();
            },
            else => try l.word(),
        }
    }

    fn add(l: *Lexer, tag: Tag, len: usize) Allocator.Error!void {
        const end = l.pos + len;
        try l.tokens.append(l.gpa, .{ .tag = tag, .start = @intCast(l.pos), .end = @intCast(end) });
        l.pos = end;
    }

    /// Reports the next `len` bytes and puts an `invalid` token in their place.
    fn fail(l: *Lexer, len: usize, message: []const u8) Allocator.Error!void {
        const end = @min(l.pos + len, l.source.len);
        try l.problems.append(l.gpa, .{ .start = @intCast(l.pos), .end = @intCast(end), .message = message });
        try l.add(.invalid, end - l.pos);
    }

    /// Reports everything up to the end of the file, for a string, comment or block that is not closed.
    fn failRest(l: *Lexer, shown: usize, message: []const u8) Allocator.Error!void {
        try l.fail(shown, message);
        l.pos = l.source.len;
    }

    fn unknown(l: *Lexer) Allocator.Error!void {
        const c = l.source[l.pos];
        const len = @min(std.unicode.utf8ByteSequenceLength(c) catch 1, l.source.len - l.pos);
        const text = l.source[l.pos..][0..len];
        if (c >= 0x21 and c != 0x7F and std.unicode.utf8ValidateSlice(text)) {
            return l.fail(len, try std.fmt.allocPrint(l.gpa, "unexpected character '{s}'", .{text}));
        }
        try l.fail(len, try std.fmt.allocPrint(l.gpa, "unexpected character with code 0x{X:0>2}", .{c}));
    }

    fn word(l: *Lexer) Allocator.Error!void {
        const rest = l.source[l.pos..];
        if (dataStartLength(rest)) |len| return l.inlineData(len);
        if (std.mem.startsWith(u8, rest, "sarg")) {
            const digits = countWhile(rest[4..], std.ascii.isDigit);
            if (digits > 0) return l.add(.string_arg, 4 + digits);
        }
        if (keywords.longestPrefix(rest)) |match| return l.add(match.tag, match.text.len);
        if (!isWordByte(rest[0])) return l.unknown();

        // Report the whole word, including any part at its start that is a keyword.
        var start = l.pos;
        while (start > 0 and isWordByte(l.source[start - 1])) start -= 1;
        while (l.tokens.getLastOrNull()) |last| {
            if (last.start < start) {
                start = @max(start, last.end);
                break;
            }
            _ = l.tokens.pop();
        }
        l.pos = start;
        const len = countWhile(l.source[start..], isWordByte);
        const text = l.source[start..][0..len];
        const hint = if (std.mem.eql(u8, text, "start") or std.mem.eql(u8, text, "Start") or std.mem.eql(u8, text, "START") or std.mem.eql(u8, text, "DATA"))
            " on its own. Inline data starts with this word alone on a line"
        else
            "";
        const shown = text[0..@min(len, 60)];
        try l.fail(len, try std.fmt.allocPrint(l.gpa, "'{s}' is not an mplot keyword{s}", .{ shown, hint }));
    }

    /// INT, FLOAT, DAY or TIME.
    fn number(l: *Lexer) Allocator.Error!void {
        const rest = l.source[l.pos..];
        if (isDay(rest)) return l.add(.day, 10);
        const time = timeLength(rest);
        if (time > 0) return l.add(.time, time);
        const digits = countWhile(rest, std.ascii.isDigit);
        if (at(rest, digits) == '.') {
            const decimals = countWhile(rest[digits + 1 ..], std.ascii.isDigit);
            if (decimals > 0) return l.add(.float, digits + 1 + decimals);
        }
        try l.add(.int, digits);
    }

    fn lineComment(l: *Lexer) Allocator.Error!void {
        const last_line_end = l.last_line_end orelse blk: {
            const end = if (std.mem.findScalarLast(u8, l.source, '\n')) |i| i + 1 else 0;
            l.last_line_end = end;
            break :blk end;
        };
        // A comment includes its line feed. Without one the slashes are division signs.
        if (l.pos >= last_line_end) return l.add(.slash, 1);
        l.pos = std.mem.findScalarPos(u8, l.source, l.pos, '\n').? + 1;
    }

    fn comment(l: *Lexer) Allocator.Error!void {
        const rest = l.source[l.pos..];
        if (at(rest, 1) != '-') return l.unknown();
        const end = std.mem.findPos(u8, rest, 2, "-}") orelse
            return l.failRest(2, "this comment is never closed with '-}'");
        l.pos += end + 2;
    }

    fn string(l: *Lexer) Allocator.Error!void {
        const rest = l.source[l.pos..];
        // Where the string ends if no quote without a backslash follows, as in `"C:\data\"` at the end of a file.
        var fallback: usize = 0;
        var i: usize = 1;
        while (std.mem.findAnyPos(u8, rest, i, "\"\\")) |found| {
            if (rest[found] == '"') return l.add(.string, found + 1);
            i = found + 2;
            if (at(rest, found + 1) == '"') fallback = i;
            if (i >= rest.len) break;
            // A backslash before any other character is an ordinary character.
            if (rest[found + 1] != '"' and rest[found + 1] != '\\') i = found + 1;
        }
        if (fallback > 0) return l.add(.string, fallback);
        try l.failRest(1, "this string is never closed with '\"'");
    }

    /// `start_len` is the length of the start line.
    fn inlineData(l: *Lexer, start_len: usize) Allocator.Error!void {
        const rest = l.source[l.pos..];
        var line = start_len;
        while (std.mem.findScalarPos(u8, rest, line, '\n')) |line_feed| {
            if (endsWithEnd(rest[start_len..line_feed])) return l.add(.inline_data, line_feed + 1);
            line = line_feed + 1;
        }
        const last = std.mem.trimEnd(u8, rest[line..], " \t*");
        const message = if (endsWithEnd(last))
            "the 'end' of this inline data needs a line break after it"
        else
            "this inline data is never closed with a line that says 'end'";
        try l.failRest(countWhile(rest, isWordByte), message);
    }
};

/// The byte at `i`, or 0 past the end.
fn at(text: []const u8, i: usize) u8 {
    return if (i < text.len) text[i] else 0;
}

fn countWhile(text: []const u8, comptime predicate: fn (u8) bool) usize {
    for (text, 0..) |c, i| if (!predicate(c)) return i;
    return text.len;
}

fn isDash(c: u8) bool {
    return c == '-';
}

fn isHex(c: u8) bool {
    return std.ascii.isHex(c);
}

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `yyyy-mm-dd`. Days up to 39 are tokens too, and rejected by the parser.
fn isDay(text: []const u8) bool {
    if (text.len < 10) return false;
    const pattern = "dddd-dd-dd";
    for (text[0..10], pattern) |c, p| {
        if (if (p == 'd') !std.ascii.isDigit(c) else c != p) return false;
    }
    return (text[5] == '0' or (text[5] == '1' and text[6] <= '2')) and text[8] <= '3';
}

/// Length of `hh:mm` or `hh:mm:ss`, or 0.
fn timeLength(text: []const u8) usize {
    if (text.len < 5) return 0;
    const hour = switch (text[0]) {
        '0', '1' => std.ascii.isDigit(text[1]),
        '2' => text[1] >= '0' and text[1] <= '3',
        else => false,
    };
    if (!hour or !isColonSixty(text[2..5])) return 0;
    return if (text.len >= 8 and isColonSixty(text[5..8])) 8 else 5;
}

/// `:00` to `:59`
fn isColonSixty(text: []const u8) bool {
    return text[0] == ':' and text[1] >= '0' and text[1] <= '5' and std.ascii.isDigit(text[2]);
}

/// Length of the line that starts an inline data block, including its line break.
fn dataStartLength(text: []const u8) ?usize {
    const len: usize = for ([_][]const u8{ "start", "Start", "START", "DATA" }) |keyword| {
        if (std.mem.startsWith(u8, text, keyword)) break keyword.len;
    } else return null;
    var i = len;
    while (at(text, i) == ' ' or at(text, i) == '\t' or at(text, i) == '*') i += 1;
    if (at(text, i) == '\r') i += 1;
    return if (at(text, i) == '\n') i + 1 else null;
}

/// True if an inline data block ends with this text and a line feed.
fn endsWithEnd(text: []const u8) bool {
    const line = if (text.len > 0 and text[text.len - 1] == '\r') text[0 .. text.len - 1] else text;
    var i = line.len;
    while (i > 0 and (line[i - 1] == ' ' or line[i - 1] == '\t' or line[i - 1] == '*')) i -= 1;
    if (i < 3) return false;
    const word = line[i - 3 .. i];
    return std.mem.eql(u8, word, "end") or std.mem.eql(u8, word, "End") or std.mem.eql(u8, word, "END");
}

/// 1-based line and 0-based column in UTF-16 code units, which is how editors count.
pub const Position = struct {
    line: u32,
    column: u32,

    pub fn of(source: []const u8, offset: usize) Position {
        const before = source[0..@min(offset, source.len)];
        const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
        var column: u32 = 0;
        for (before[line_start..]) |c| {
            // Every sequence has one byte that is not a continuation byte, and 4 byte sequences take two units.
            if (c & 0xC0 != 0x80) column += if (c >= 0xF0) 2 else 1;
        }
        return .{ .line = @intCast(std.mem.countScalar(u8, before, '\n') + 1), .column = column };
    }
};

fn expectTokens(source: []const u8, expected: []const Tag) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try tokenize(arena.allocator(), source);
    try std.testing.expectEqual(0, result.problems.len);
    var tags: std.ArrayList(Tag) = .empty;
    for (result.tokens[0 .. result.tokens.len - 1]) |t| try tags.append(arena.allocator(), t.tag);
    try std.testing.expectEqualSlices(Tag, expected, tags.items);
}

fn expectText(source: []const u8, index: usize, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try tokenize(arena.allocator(), source);
    const token = result.tokens[index];
    try std.testing.expectEqualStrings(expected, source[token.start..token.end]);
}

fn expectProblem(source: []const u8, offset: u32, needle: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try tokenize(arena.allocator(), source);
    try std.testing.expect(result.problems.len > 0);
    try std.testing.expectEqual(offset, result.problems[0].start);
    try std.testing.expect(std.mem.find(u8, result.problems[0].message, needle) != null);
}

test "longest match" {
    try expectTokens("lw2red", &.{ .line_width, .int, .red });
    try expectTokens("x2 x2l y2 xl2", &.{ .xcol, .int, .x2label, .y2_side, .x2label });
    try expectTokens("-- --- -----", &.{ .minus, .minus, .plot_separator, .plot_separator });
    try expectTokens("<<=>>=!==", &.{ .less, .less_equal, .greater, .greater_equal, .not_equal, .equal });
    try expectTokens("#12 #1234567", &.{ .pound, .int, .hex_color, .int });
    try expectTokens("sarg12 (sarg1)", &.{ .string_arg, .lparen, .string_arg, .rparen });
    try expectTokens("$12 $x $y \\pi_2", &.{ .column, .column_x, .column_y, .identifier, .int });
}

test "numbers, dates and times" {
    try expectTokens("1 1.5 10:20 10:200 1:20 24:00", &.{ .int, .float, .time, .time, .int, .int, .colon, .int, .int, .colon, .int });
    try expectTokens("2024-01-31 2024-13-01 2024-01-41", &.{ .day, .int, .minus, .int, .minus, .int, .int, .minus, .int, .minus, .int });
    try expectTokens("2024-01-01T12:30:15 T01:02", &.{ .day, .time, .time });
    try expectTokens("12024-01-01", &.{ .int, .minus, .int, .minus, .int });
}

test "strings" {
    try expectText("\"a\\\"b\" x", 0, "\"a\\\"b\"");
    try expectText("\"a\\\\\" x", 0, "\"a\\\\\"");
    try expectText("\"a\\tb\" x", 0, "\"a\\tb\"");
    try expectText("\"a\\\\\\\"b\" x", 0, "\"a\\\\\\\"b\"");
    try expectText("\"C:\\data\\\"", 0, "\"C:\\data\\\"");
    try expectText("\"C:\\data\\\" x \"b\"", 0, "\"C:\\data\\\" x \"");
    try expectText("\"\" x", 0, "\"\"");
    try expectProblem("x \"abc", 2, "never closed");
    try expectProblem("\"", 0, "never closed");
    try expectProblem("\"\\", 0, "never closed");
}

test "comments" {
    try expectTokens("x {- a\n-} 1 // y 2\n g", &.{ .xcol, .int, .grid });
    try expectTokens("1 // 2", &.{ .int, .slash, .slash, .int });
    try expectTokens("{--}", &.{});
    try expectProblem("x {- {", 2, "comment");
    try expectProblem("{x", 0, "'{'");
}

test "inline data" {
    try expectTokens("start\n1 2\nend\ng", &.{ .inline_data, .grid });
    try expectText("DATA * \r\n1\tend\n", 0, "DATA * \r\n1\tend\n");
    try expectText("START\nEND *\t\nend\n", 0, "START\nEND *\t\n");
    try expectTokens("start\nend\n", &.{.inline_data});
    try expectProblem("g start\n1 2\nend", 2, "line break");
    try expectProblem("start\n1 2\n", 0, "never closed");
    try expectProblem("start 1 2\n", 0, "'start' is not");
}

test "unknown words are reported once and whole" {
    try expectProblem("x 1 sries \"a\"", 4, "'sries'");
    try expectProblem("  \xc3\xa9 x", 2, "'\xc3\xa9'");
    try expectProblem("\xff", 0, "0xFF");
    try expectProblem("$", 0, "column number");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try tokenize(arena.allocator(), "x 1 sries 2");
    try std.testing.expectEqual(1, result.problems.len);
    try std.testing.expectEqual(5, result.tokens.len);
}

test Position {
    try std.testing.expectEqual(Position{ .line = 1, .column = 0 }, Position.of("", 0));
    try std.testing.expectEqual(Position{ .line = 2, .column = 4 }, Position.of("a\n\xc3\xa9\xf0\x9f\x98\x80b!", 9));
}

test "any bytes" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const alphabet = "\"\\-/{}*\n\r \tstartendDATA0123:T.$#xyl<>=!\xc3\xa9";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (0..20_000) |_| {
        var buffer: [40]u8 = undefined;
        const source = buffer[0..random.uintAtMost(usize, buffer.len)];
        for (source) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const result = try tokenize(arena.allocator(), source);
        var end: u32 = 0;
        for (result.tokens) |t| {
            try std.testing.expect(t.start >= end and t.end >= t.start);
            end = t.end;
        }
        _ = arena.reset(.retain_capacity);
    }
}
