//! Matches the parts of an mplot element whose extent depends on what comes after them.
//!
//! `arrow 1 -1/2 3 4` could start with the mixed fraction 1-1/2, and the `s` in `text "a" 1 2 s "name"` could be
//! an anchor or the next command. Each item tries its choices in the order of the grammar, and the first choice that
//! lets the whole element match is used. An element matches if the token after it can start the next element, so a
//! choice never needs to look further than that, and the work per element has a fixed bound.
const std = @import("std");
const keywords = @import("keywords.zig");
const Token = @import("lexer.zig").Token;
const Tag = keywords.Tag;

pub const Item = enum {
    /// `3`, `1/2`, `1-1/2`, each with an optional `-` in front.
    rational,
    /// A rational, or a date with an optional time.
    coordinate,
    /// A coordinate, `*` or `auto`.
    bound,
    /// `"text"`, `sarg1` or `(sarg1 "default")`
    string,
    /// Only a literal string.
    optional_literal,
    optional_anchor,
    optional_color,
    /// `,` or `:`
    optional_tic_separator,
    /// `:` or `to`
    optional_range_separator,
    /// Checks that the next element, plot or the end of the file follows.
    end,
};

/// Tokens `first..end`. Empty when an optional item is absent.
pub const Span = struct { first: u32, end: u32 };

pub const Matcher = struct {
    tokens: []const Token,
    /// The position furthest into the file where no choice fit, and what was missing there.
    furthest: u32 = 0,
    /// Empty if something complete was followed by a token that does not belong there.
    expected: []const u8 = "",

    /// Returns the position after the match.
    pub fn match(m: *Matcher, items: []const Item, spans: []Span, pos: u32) ?u32 {
        if (items.len == 0) return pos;
        switch (items[0]) {
            .rational => return m.rational(items, spans, pos, "a number"),
            .coordinate => return m.coordinate(items, spans, pos, "a number or date"),
            .bound => {
                const tag = m.at(pos);
                if (tag == .asterisk or tag == .auto) return m.rest(items, spans, pos, pos + 1);
                return m.coordinate(items, spans, pos, "a number, date, '*' or 'auto'");
            },
            .string => {
                const end = stringEnd(m.tokens, pos) orelse return m.miss(pos, "a string");
                return m.rest(items, spans, pos, end);
            },
            .optional_literal => return m.optional(items, spans, pos, if (m.at(pos) == .string) pos + 1 else pos),
            .optional_anchor => return m.optional(items, spans, pos, if (isAnchor(m.tokens[pos])) pos + 1 else pos),
            .optional_color => return m.optional(items, spans, pos, colorEnd(m.tokens, pos) orelse pos),
            .optional_tic_separator => {
                const tag = m.at(pos);
                return m.optional(items, spans, pos, if (tag == .comma or tag == .colon) pos + 1 else pos);
            },
            .optional_range_separator => {
                const tag = m.at(pos);
                return m.optional(items, spans, pos, if (tag == .to or tag == .colon) pos + 1 else pos);
            },
            .end => {
                if (!elementCanEnd(m.tokens, pos)) return m.miss(pos, "");
                return m.rest(items, spans, pos, pos);
            },
        }
    }

    fn rest(m: *Matcher, items: []const Item, spans: []Span, first: u32, end: u32) ?u32 {
        const result = m.match(items[1..], spans[1..], end) orelse return null;
        spans[0] = .{ .first = first, .end = end };
        return result;
    }

    /// Tries with the item, which ends at `end`, and then without it.
    fn optional(m: *Matcher, items: []const Item, spans: []Span, pos: u32, end: u32) ?u32 {
        if (end > pos) if (m.rest(items, spans, pos, end)) |result| return result;
        return m.rest(items, spans, pos, pos);
    }

    fn coordinate(m: *Matcher, items: []const Item, spans: []Span, pos: u32, expected: []const u8) ?u32 {
        if (m.at(pos) != .day) return m.rational(items, spans, pos, expected);
        return m.rest(items, spans, pos, if (m.at(pos + 1) == .time) pos + 2 else pos + 1);
    }

    fn rational(m: *Matcher, items: []const Item, spans: []Span, pos: u32, expected: []const u8) ?u32 {
        const number = if (m.at(pos) == .minus) pos + 1 else pos;
        if (m.at(number) != .int) return m.miss(number, expected);
        if (m.at(number + 1) == .slash) {
            if (m.at(number + 2) != .int) return m.miss(number + 2, "a denominator");
            return m.rest(items, spans, pos, number + 3);
        }
        const mixed = m.at(number + 1) == .minus and m.at(number + 2) == .int and
            m.at(number + 3) == .slash and m.at(number + 4) == .int;
        if (mixed) if (m.rest(items, spans, pos, number + 5)) |result| return result;
        return m.rest(items, spans, pos, number + 1);
    }

    fn miss(m: *Matcher, pos: u32, expected: []const u8) ?u32 {
        if (pos > m.furthest or (pos == m.furthest and m.expected.len == 0)) {
            m.furthest = pos;
            m.expected = expected;
        }
        return null;
    }

    fn at(m: *const Matcher, pos: u32) Tag {
        return tagAt(m.tokens, pos);
    }
};

/// The token at `pos`, or `eof` past the end.
pub fn tagAt(tokens: []const Token, pos: u32) Tag {
    return if (pos < tokens.len) tokens[pos].tag else .eof;
}

/// The end of a string argument starting at `pos`.
pub fn stringEnd(tokens: []const Token, pos: u32) ?u32 {
    switch (tagAt(tokens, pos)) {
        .string, .string_arg => return pos + 1,
        .lparen => {
            if (tagAt(tokens, pos + 1) != .string_arg) return null;
            const close = if (tagAt(tokens, pos + 2) == .string) pos + 3 else pos + 2;
            return if (tagAt(tokens, close) == .rparen) close + 1 else null;
        },
        else => return null,
    }
}

fn colorEnd(tokens: []const Token, pos: u32) ?u32 {
    switch (tagAt(tokens, pos)) {
        .hex_color => return pos + 1,
        .rgb => {
            for (1..4) |i| if (tagAt(tokens, pos + @as(u32, @intCast(i))) != .int) return null;
            return pos + 4;
        },
        else => |tag| return if (isNamedColor(tag)) pos + 1 else null,
    }
}

pub fn isNamedColor(tag: Tag) bool {
    return switch (tag) {
        .red, .green, .blue, .black, .orange => true,
        .ccllc_blue, .ccllc_gray, .ccllc_maroon, .ccllc_green, .ccllc_yellow => true,
        else => false,
    };
}

/// `s`, `w` and `l` are anchors too, but not their longer forms.
pub fn isAnchor(token: Token) bool {
    return switch (token.tag) {
        .anchor => true,
        .series, .width, .labels => token.end - token.start == 1,
        else => false,
    };
}

/// True if an element can end before the token at `pos`.
pub fn elementCanEnd(tokens: []const Token, pos: u32) bool {
    return switch (tagAt(tokens, pos)) {
        .eof, .plot_separator => true,
        // Already reported, so do not add a second message about it.
        .invalid => true,
        .asterisk, .cycle => keywords.isMarkerType(tagAt(tokens, pos + 1)),
        else => |tag| keywords.startsElement(tag),
    };
}
