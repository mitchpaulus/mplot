//! Answers an editor's questions about an mplot script: diagnostics, hover and completion.
const std = @import("std");
const Allocator = std.mem.Allocator;
const data = @import("data.zig");
const diag = @import("diag.zig");
const docs = @import("docs.zig");
const keywords = @import("keywords.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const parser_match = @import("parser_match.zig");
const parser_text = @import("parser_text.zig");
const resolve = @import("resolve.zig");
const spec = @import("spec.zig");

const Tag = keywords.Tag;
const Token = lexer.Token;

/// 0-based line, and column in UTF-16 code units.
pub const Position = struct {
    line: u32,
    character: u32,

    fn of(text: []const u8, offset: usize) Position {
        const p: lexer.Position = .of(text, offset);
        return .{ .line = p.line - 1, .character = p.column };
    }
};

pub const Range = struct { start: Position, end: Position };

/// The values are those of the Language Server Protocol.
pub const Severity = enum(u8) { @"error" = 1, warning = 2 };

pub const Diagnostic = struct { range: Range, severity: Severity, message: []const u8 };

pub const Hover = struct { markdown: []const u8, range: Range };

pub const Column = struct {
    name: []const u8,
    /// The file it is in, for display.
    source: []const u8,
};

pub const Completion = struct {
    /// When the position is in a string: the range of its contents, up to the closing quote.
    string_contents: ?Range,
    /// Column names of the plot's data, when the position is where a column goes.
    columns: []const Column,
};

/// An open script. Does not change after `init`.
pub const Document = struct {
    /// Valid UTF-8.
    text: []const u8,
    /// Directory that data files are relative to.
    base_dir: ?[]const u8,
    parsed: parser.Analysis,

    pub fn init(gpa: Allocator, text: []const u8, base_dir: ?[]const u8) diag.Error!Document {
        return .{ .text = text, .base_dir = base_dir, .parsed = try parser.analyze(gpa, text, base_dir, &.{}) };
    }

    /// Never reads data files or runs commands.
    pub fn diagnose(d: *const Document, gpa: Allocator) Allocator.Error![]const Diagnostic {
        var out: std.ArrayList(Diagnostic) = .empty;
        var syntax_ok = true;
        var settings_ok = true;
        for (d.parsed.errors) |e| {
            switch (e.kind) {
                .syntax => syntax_ok = false,
                .setting => settings_ok = false,
                // The values come from the command line, so they are unknown while editing.
                .missing_argument => continue,
            }
            try out.append(gpa, .{
                .range = .{
                    .start = .{ .line = e.line - 1, .character = e.column },
                    .end = .{ .line = e.line - 1, .character = e.end_column },
                },
                .severity = .@"error",
                .message = e.message,
            });
        }
        // The plots lack the settings that could not be read, so more messages about them would mislead.
        if (!syntax_ok) return out.items;

        var cursor: Cursor = .{ .text = d.text };
        var next_element: usize = 0;
        for (d.parsed.plots, 0..) |*plot, i| {
            const elements = d.parsed.elements;
            while (next_element < elements.len and elements[next_element].plot < i) next_element += 1;
            if (next_element == elements.len) break;
            const failed = settings_ok and checkFails(gpa, plot) catch return error.OutOfMemory;
            if (plot.warnings.items.len == 0 and !failed) continue;

            const first = d.parsed.tokens[elements[next_element].first];
            const range: Range = .{ .start = cursor.advance(first.start), .end = cursor.advance(first.end) };
            for (plot.warnings.items) |message| {
                try out.append(gpa, .{ .range = range, .severity = .warning, .message = message });
            }
            if (failed) try out.append(gpa, .{ .range = range, .severity = .@"error", .message = diag.message() });
        }
        return out.items;
    }

    pub fn hover(d: *const Document, position: Position) ?Hover {
        const index = tokenAt(d.parsed.tokens, place(d.text, position).offset) orelse return null;
        const doc = d.docFor(index) orelse return null;
        return .{ .markdown = doc.markdown, .range = d.tokenRange(index) };
    }

    fn docFor(d: *const Document, index: u32) ?*const docs.Doc {
        const tokens = d.parsed.tokens;
        const tag = tokens[index].tag;
        if (tag == .string_arg) return docs.forTag(.string_arg);
        // Symbols mean nothing outside of an element.
        const by_word = if (tag == .pound or tag == .asterisk) null else docs.forTag(tag);

        const element = elementAt(d.parsed.elements, index) orelse return by_word;
        const first = tokens[element.first].tag;
        switch (tag) {
            .asterisk, .cycle => if (!d.isValue(element, index)) return docs.forTag(tag),
            .pound => return docs.forTag(.pound),
            .int => if (index > element.first + 1 and tokens[index - 1].tag == .pound) return docs.forTag(.pound),
            else => {},
        }
        switch (first) {
            .text => if (index > element.first and parser_match.isAnchor(tokens[index])) return docs.forTag(.anchor),
            .xhighlight, .yhighlight => if (parser_match.isNamedColor(tag)) return by_word,
            // These can come before the marker they belong to.
            .asterisk, .cycle => return docs.forTag(.marker),
            else => {},
        }
        return docs.forTag(first) orelse by_word;
    }

    /// Whether `*` or `cycle` stands for a value, and not for how an array continues.
    fn isValue(d: *const Document, element: parser.Element, index: u32) bool {
        const tokens = d.parsed.tokens;
        const only_item = index + 1 >= element.end;
        return switch (tokens[element.first].tag) {
            .xrange, .yrange, .x2range, .y2range, .xmin, .xmax, .ymin, .ymax => tokens[index].tag == .asterisk,
            .ignore => index > element.first + 1 or only_item,
            .xexp, .yexp => index > element.first + 1 or only_item or tokens[index].tag == .cycle,
            else => false,
        };
    }

    /// Reads the first lines of data files for the column names.
    pub fn complete(d: *const Document, gpa: Allocator, io: std.Io, position: Position) Allocator.Error!Completion {
        const tokens = d.parsed.tokens;
        const at = place(d.text, position);
        var string_contents: ?Range = null;
        var in_string: ?u32 = null;
        // Where the thing to complete starts.
        var anchor = at.offset;

        if (tokenAt(tokens, at.offset)) |i| {
            if (tokens[i].tag == .string and at.offset > tokens[i].start) in_string = i;
        }
        if (in_string) |i| {
            const range = d.tokenRange(i);
            string_contents = .{
                .start = .{ .line = range.start.line, .character = range.start.character + 1 },
                // A string with several lines usually lacks its closing quote and has swallowed what follows,
                // so only the part before the position is replaced.
                .end = if (range.start.line == range.end.line)
                    .{ .line = range.end.line, .character = range.end.character - 1 }
                else
                    position,
            };
            anchor = tokens[i].start;
        } else if (d.openQuoteBefore(at)) |quote| {
            const start: Position = .of(d.text, quote + 1);
            string_contents = .{ .start = start, .end = position };
            anchor = quote;
        }

        const previous = lastTokenBefore(tokens, anchor);
        const wants_column = (in_string != null and d.inColumnElement(in_string.?)) or
            (previous != null and (isColumnTag(tokens[previous.?].tag) or d.inColumnElement(previous.?)));
        return .{
            .string_contents = string_contents,
            .columns = if (wants_column) try d.plotColumns(gpa, io, previous orelse 0) else &.{},
        };
    }

    fn inColumnElement(d: *const Document, index: u32) bool {
        const element = elementAt(d.parsed.elements, index) orelse return false;
        return isColumnTag(d.parsed.tokens[element.first].tag);
    }

    /// The start of a string on this line that has no closing quote anywhere, so there is no token for it.
    fn openQuoteBefore(d: *const Document, at: Place) ?usize {
        var quote: ?usize = null;
        var open = false;
        var i = at.line_start;
        while (i < at.offset) : (i += 1) switch (d.text[i]) {
            '\\' => i += 1,
            '"' => {
                open = !open;
                quote = i;
            },
            else => {},
        };
        if (!open) return null;
        const token = tokenAt(d.parsed.tokens, quote.?) orelse return quote;
        return if (d.parsed.tokens[token].tag == .string) null else quote;
    }

    /// The column names in the data of the plot that contains token `near`. Goes through the tokens and not through
    /// `parsed.plots`, because a plot is often incomplete while it is being written.
    fn plotColumns(d: *const Document, gpa: Allocator, io: std.Io, near: u32) Allocator.Error![]const Column {
        const tokens = d.parsed.tokens;
        var start: usize = near;
        while (start > 0 and tokens[start - 1].tag != .plot_separator) start -= 1;
        var end: usize = near;
        while (tokens[end].tag != .plot_separator and tokens[end].tag != .eof) end += 1;

        var files: std.StringArrayHashMapUnmanaged(void) = .empty;
        var blocks: std.ArrayList([]const u8) = .empty;
        var separators: Separators = .none;
        var skips: std.ArrayList(u32) = .empty;
        for (tokens[start..end], start..) |token, i| switch (token.tag) {
            .inline_data => {
                const block = d.text[token.start..token.end];
                try blocks.append(gpa, block[std.mem.findScalar(u8, block, '\n').? + 1 ..]);
            },
            .tab => separators.add(.tab),
            .whitespace => separators.add(.whitespace),
            .comma_word => separators.add(.comma),
            .skip => for (tokens[i + 1 .. end]) |t| switch (t.tag) {
                .int => try skips.append(gpa, std.fmt.parseInt(u32, d.text[t.start..t.end], 10) catch 0),
                .asterisk, .cycle => {},
                else => break,
            },
            .file, .separator => for (tokens[i + 1 .. end]) |t| switch (t.tag) {
                .string => {
                    const value = try parser_text.unescape(gpa, d.text[t.start..t.end]);
                    if (token.tag == .file) try files.put(gpa, value, {}) else separators.add(.{ .characters = value });
                },
                // A default in `(sarg1 "default")` is used. The value of a bare `sarg1` is unknown.
                .pound, .int, .asterisk, .cycle, .lparen, .rparen, .string_arg, .invalid => {},
                else => break,
            },
            else => {},
        };

        // Sources can have different separators. The one that is set is only right for all if there is just one.
        const separator: spec.Separator = if (separators == .one) separators.one else .auto;
        // The last one counts for the sources that follow.
        if (skips.items.len == 0) try skips.append(gpa, 0);
        var columns: Columns = .{ .gpa = gpa };
        for (files.keys(), 0..) |path, i| {
            if (!isRegularFile(gpa, io, d.base_dir, path)) continue;
            const names = data.headerNames(gpa, io, .{ .file = path }, d.base_dir, separator, skips.items[@min(i, skips.items.len - 1)]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Reported => continue,
            };
            try columns.add(names, std.fs.path.basename(path));
        }
        for (blocks.items, files.count()..) |block, i| {
            const source: spec.DataSource = .{ .inline_data = .{ .text = block, .id = 0 } };
            const names = data.headerNames(gpa, io, source, null, separator, skips.items[@min(i, skips.items.len - 1)]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Reported => continue,
            };
            try columns.add(names, "inline data");
        }
        return columns.items.items;
    }

    fn tokenRange(d: *const Document, index: u32) Range {
        const token = d.parsed.tokens[index];
        var cursor: Cursor = .{ .text = d.text };
        return .{ .start = cursor.advance(token.start), .end = cursor.advance(token.end) };
    }
};

fn checkFails(gpa: Allocator, plot: *const spec.Plot) Allocator.Error!bool {
    resolve.checkTics(gpa, plot) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Reported => return true,
    };
    return false;
}

const Separators = union(enum) {
    none,
    one: spec.Separator,
    several,

    fn add(s: *Separators, new: spec.Separator) void {
        const separator: spec.Separator = if (new != .characters)
            new
        else if (std.mem.eql(u8, new.characters, ","))
            .comma
        else if (std.mem.eql(u8, new.characters, "\t"))
            .tab
        else
            new;
        switch (s.*) {
            .none => s.* = .{ .one = separator },
            .one => |old| if (std.meta.activeTag(old) != std.meta.activeTag(separator) or
                (old == .characters and !std.mem.eql(u8, old.characters, separator.characters)))
            {
                s.* = .several;
            },
            .several => {},
        }
    }
};

/// Column names without repeats. Upper and lower case letters are the same in column names.
const Columns = struct {
    gpa: Allocator,
    items: std.ArrayList(Column) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn add(c: *Columns, names: []const []const u8, source: []const u8) Allocator.Error!void {
        for (names) |raw| {
            // Data files can have any bytes, and an answer to the editor cannot.
            const name = if (std.unicode.utf8ValidateSlice(raw))
                raw
            else
                try std.fmt.allocPrint(c.gpa, "{f}", .{std.unicode.fmtUtf8(raw)});
            const entry = try c.seen.getOrPut(c.gpa, try std.ascii.allocLowerString(c.gpa, name));
            if (!entry.found_existing) try c.items.append(c.gpa, .{ .name = name, .source = source });
        }
    }
};

/// Opening a pipe or a device could block the server or take its input.
fn isRegularFile(gpa: Allocator, io: std.Io, base_dir: ?[]const u8, path: []const u8) bool {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return false;
    const full_path = if (base_dir == null or std.fs.path.isAbsolute(path))
        path
    else
        std.fs.path.join(gpa, &.{ base_dir.?, path }) catch return false;
    const stat = std.Io.Dir.cwd().statFile(io, full_path, .{}) catch return false;
    return stat.kind == .file;
}

fn isColumnTag(tag: Tag) bool {
    return switch (tag) {
        .xcol, .ycol, .xexp, .yexp, .ignore => true,
        else => false,
    };
}

// Positions

const Place = struct {
    offset: usize,
    line_start: usize,
};

/// Columns past the end of a line mean its end, and lines past the last one the end of the text.
fn place(text: []const u8, position: Position) Place {
    var line_start: usize = 0;
    for (0..position.line) |_| {
        const end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse
            return .{ .offset = text.len, .line_start = text.len };
        line_start = end + 1;
    }
    var units: usize = 0;
    var i = line_start;
    while (i < text.len and text[i] != '\n') {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        units += if (len == 4) 2 else 1;
        if (units > position.character) break;
        i = @min(i + len, text.len);
    }
    return .{ .offset = i, .line_start = line_start };
}

/// `text` with a part replaced.
pub fn replaceRange(gpa: Allocator, text: []const u8, range: Range, new: []const u8) Allocator.Error![]const u8 {
    const start = place(text, range.start).offset;
    const end = @max(start, place(text, range.end).offset);
    return std.mem.concat(gpa, u8, &.{ text[0..start], new, text[end..] });
}

/// Finds the positions of increasing offsets in one pass over the text.
const Cursor = struct {
    text: []const u8,
    offset: usize = 0,
    position: Position = .{ .line = 0, .character = 0 },

    fn advance(c: *Cursor, offset: usize) Position {
        const next: Position = .of(c.text[c.offset..], offset - c.offset);
        c.position = .{
            .line = c.position.line + next.line,
            .character = if (next.line == 0) c.position.character + next.character else next.character,
        };
        c.offset = offset;
        return c.position;
    }
};

// Tokens

fn tokenAt(tokens: []const Token, offset: usize) ?u32 {
    const after = std.sort.partitionPoint(Token, tokens, offset, struct {
        fn startsBefore(o: usize, t: Token) bool {
            return t.start <= o;
        }
    }.startsBefore);
    if (after == 0 or tokens[after - 1].end <= offset) return null;
    return @intCast(after - 1);
}

/// The last token that ends at or before `offset`.
fn lastTokenBefore(tokens: []const Token, offset: usize) ?u32 {
    var i = std.sort.partitionPoint(Token, tokens, offset, struct {
        fn endsBefore(o: usize, t: Token) bool {
            return t.end <= o;
        }
    }.endsBefore);
    while (i > 0) {
        i -= 1;
        if (tokens[i].tag != .eof and tokens[i].tag != .invalid) return @intCast(i);
    }
    return null;
}

fn elementAt(elements: []const parser.Element, token: u32) ?parser.Element {
    const after = std.sort.partitionPoint(parser.Element, elements, token, struct {
        fn startsBefore(t: u32, e: parser.Element) bool {
            return e.first <= t;
        }
    }.startsBefore);
    if (after == 0 or elements[after - 1].end <= token) return null;
    return elements[after - 1];
}

const TestDocument = struct {
    arena: std.heap.ArenaAllocator,
    document: Document,

    fn init(text: []const u8) !TestDocument {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        errdefer arena.deinit();
        const document: Document = try .init(arena.allocator(), text, null);
        return .{ .arena = arena, .document = document };
    }

    /// The signature of the text shown at a byte offset.
    fn signature(t: *const TestDocument, offset: usize) []const u8 {
        const result = t.document.hover(.of(t.document.text, offset)) orelse return "";
        const text = result.markdown["```mplot\n".len..];
        return text[0..std.mem.find(u8, text, "\n```").?];
    }

    fn expectColumns(t: *TestDocument, position: Position, contents: ?Range, names: []const []const u8) !void {
        const result = try t.document.complete(t.arena.allocator(), std.testing.io, position);
        try std.testing.expectEqual(contents, result.string_contents);
        try std.testing.expectEqual(names.len, result.columns.len);
        for (names, result.columns) |name, column| try std.testing.expectEqualStrings(name, column.name);
    }
};

test place {
    const text = "ab\r\n\u{e9}\u{1F600}x\n";
    const cases = [_]struct { u32, u32, usize }{
        .{ 0, 0, 0 },  .{ 0, 2, 2 },  .{ 1, 0, 4 },              .{ 1, 1, 6 },  .{ 1, 2, 6 },
        .{ 1, 3, 10 }, .{ 1, 4, 11 }, .{ 1, 4_000_000_000, 11 }, .{ 2, 0, 12 }, .{ 9, 0, 12 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[2], place(text, .{ .line = case[0], .character = case[1] }).offset);
    }
}

test replaceRange {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const text = "x \u{1F600}1\ny 2";
    const range: Range = .{ .start = .{ .line = 0, .character = 4 }, .end = .{ .line = 1, .character = 1 } };
    try std.testing.expectEqualStrings("x \u{1F600}new 2", try replaceRange(gpa, text, range, "new"));
    // The end is before the start.
    const reversed: Range = .{ .start = range.end, .end = range.start };
    try std.testing.expectEqualStrings("x \u{1F600}1\ny! 2", try replaceRange(gpa, text, reversed, "!"));
}

test "hover depends on the element" {
    const text = "s \"a\" * text \"b\" 1 2 s line#3 xr * 4 xexp * $1 2 * o cycle xrect 1 2 red red y sarg1 ps eps";
    var t: TestDocument = try .init(text);
    defer t.arena.deinit();
    const cases = [_]struct { usize, []const u8 }{
        .{ 0, "s \"<name>\" ..." },
        .{ 3, "s \"<name>\" ..." },
        .{ 1, "" },
        .{ 6, "<values> *" },
        .{ 21, "c | n | s | e | w | ne | nw | se | sw | l | r" },
        .{ 27, "<value>#N" },
        .{ 28, "<value>#N" },
        .{ 33, "xr <low> <high>" },
        .{ 42, "<values> *" },
        .{ 49, "xexp [*] <expression>" },
        .{ 53, "<values> cycle" },
        .{ 69, "red [* | cycle]" },
        .{ 73, "red [* | cycle]" },
        .{ 79, "sargN | (sargN \"<default>\")" },
        .{ 88, "postscript eps" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], t.signature(case[0]));
}

test "completion of column names" {
    const block = "start\nTime,\"Flow, \"\"A\"\"\",time\n1,\"2,5\",3\nend\n";
    {
        var t: TestDocument = try .init(block ++ "y \"Fl\"\n---\ny ");
        defer t.arena.deinit();
        const names = [_][]const u8{ "Time", "Flow, \"A\"" };
        const contents: Range = .{ .start = .{ .line = 4, .character = 3 }, .end = .{ .line = 4, .character = 5 } };
        try t.expectColumns(.{ .line = 4, .character = 2 }, null, &names);
        try t.expectColumns(.{ .line = 4, .character = 4 }, contents, &names);
        try t.expectColumns(.{ .line = 4, .character = 0 }, null, &.{});
        // The second plot has no data.
        try t.expectColumns(.{ .line = 6, .character = 2 }, null, &.{});
    }
    {
        var t: TestDocument = try .init(block ++ "xl \"a\" ignore \"Fl");
        defer t.arena.deinit();
        const at: Position = .{ .line = 4, .character = 17 };
        try t.expectColumns(at, .{ .start = .{ .line = 4, .character = 15 }, .end = at }, &.{ "Time", "Flow, \"A\"" });
        try t.expectColumns(.{ .line = 4, .character = 5 }, .{
            .start = .{ .line = 4, .character = 4 },
            .end = .{ .line = 4, .character = 5 },
        }, &.{});
    }
}

test "completion passes over skipped lines" {
    var t: TestDocument = try .init("start\nReport of May\nhour\tflow\n1\t2\nend\nskip 1 y ");
    defer t.arena.deinit();
    try t.expectColumns(.{ .line = 5, .character = 9 }, null, &.{ "hour", "flow" });
}

test "diagnostics" {
    var t: TestDocument = try .init("x sarg1 xl sarg2\n---\n ur ul xticlabels \"a\"");
    defer t.arena.deinit();
    const result = try t.document.diagnose(t.arena.allocator());
    try std.testing.expectEqual(2, result.len);
    try std.testing.expectEqual(Severity.warning, result[0].severity);
    try std.testing.expectEqual(Severity.@"error", result[1].severity);
    const range: Range = .{ .start = .{ .line = 2, .character = 1 }, .end = .{ .line = 2, .character = 3 } };
    for (result) |d| try std.testing.expectEqual(range, d.range);

    var broken: TestDocument = try .init("xl \"\u{1F600}\" w x 1 ur ul");
    defer broken.arena.deinit();
    const errors = try broken.document.diagnose(broken.arena.allocator());
    try std.testing.expectEqual(1, errors.len);
    try std.testing.expectEqual(Position{ .line = 0, .character = 10 }, errors[0].range.start);
}

test "any script at any position" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    const parts = [_][]const u8{
        "x ",   "y ",   "\"",    "\\", "\n",        "f ",      "* ",    "cycle ", "text ", "s ", "#3 ",    "1 ",
        "--- ", "sep ", "xexp ", "o ", "\u{1F600}", "start\n", "end\n", "a,b\n",  "xr ",   "{-", "sarg1 ", "ur ",
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (0..3000) |_| {
        _ = arena.reset(.retain_capacity);
        const gpa = arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        for (0..random.uintAtMost(usize, 12)) |_| try text.appendSlice(gpa, parts[random.uintLessThan(usize, parts.len)]);
        const document: Document = try .init(gpa, text.items, null);
        _ = try document.diagnose(gpa);
        for (0..6) |_| {
            const position: Position = .{ .line = random.uintAtMost(u32, 4), .character = random.uintAtMost(u32, 20) };
            _ = document.hover(position);
            _ = try document.complete(gpa, std.testing.io, position);
        }
    }
}
