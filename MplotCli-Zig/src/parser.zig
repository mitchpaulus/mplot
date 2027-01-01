//! Parses an mplot script into plots. The language is described in `../MplotLib/antlr/Mplot.g4`.
//!
//! A script is a list of elements, and what comes after an element decides where it ends, so each element is parsed
//! on its own and its settings are applied right away. See `parser_match.zig` for the elements that need more than one
//! token of lookahead.
const std = @import("std");
const Allocator = std.mem.Allocator;
const diag = @import("diag.zig");
const geom = @import("geom.zig");
const keywords = @import("keywords.zig");
const lexer = @import("lexer.zig");
const matching = @import("parser_match.zig");
const spec = @import("spec.zig");
const text_util = @import("parser_text.zig");
const number_format = @import("number_format.zig");
const time_format = @import("time_format.zig");
const Rational = @import("rational.zig").Rational;

pub const Token = lexer.Token;
pub const Tag = keywords.Tag;
const Item = matching.Item;
const Span = matching.Span;

pub const SyntaxError = struct {
    /// 1-based.
    line: u32,
    /// 0-based, in UTF-16 code units.
    column: u32,
    /// On the same line.
    end_column: u32,
    message: []const u8,
    kind: ErrorKind = .syntax,
};

pub const ErrorKind = enum {
    syntax,
    /// The script can be parsed, but a value is not allowed.
    setting,
    /// A `sargN` without a default has no value. Expected while editing, when there is no command line.
    missing_argument,
};

pub const ParseResult = union(enum) { plots: []spec.Plot, syntax_errors: []SyntaxError };

/// Strings in the result point into `source` and `string_args`.
/// `base_dir` is the directory of the script, or null if it came from stdin.
pub fn parse(gpa: Allocator, source: []const u8, base_dir: ?[]const u8, string_args: []const []const u8) diag.Error!ParseResult {
    const result = try analyze(gpa, source, base_dir, string_args);
    return if (result.errors.len > 0) .{ .syntax_errors = result.errors } else .{ .plots = result.plots };
}

/// Tokens `first..end`, starting with the keyword of the element.
pub const Element = struct { first: u32, end: u32, plot: u32 };

pub const Analysis = struct {
    tokens: []const Token,
    elements: []const Element,
    /// One per plot, without the settings that `errors` is about.
    plots: []spec.Plot,
    /// In the order of the script.
    errors: []SyntaxError,
};

/// Everything there is to know about a script, even if it has errors. Used by the language server.
pub fn analyze(gpa: Allocator, source: []const u8, base_dir: ?[]const u8, string_args: []const []const u8) diag.Error!Analysis {
    if (source.len >= std.math.maxInt(u32)) return diag.fail(gpa, "The script is larger than 4 GB.", .{});
    const lexed = try lexer.tokenize(gpa, source);
    var p: Parser = .{
        .gpa = gpa,
        .source = source,
        .tokens = lexed.tokens,
        .string_args = string_args,
        .problems = try .initCapacity(gpa, lexed.problems.len),
    };
    for (lexed.problems) |problem| {
        p.problems.appendAssumeCapacity(.{ .start = problem.start, .end = problem.end, .message = problem.message, .kind = .syntax });
    }
    while (true) {
        p.plot = .{ .base_dir = base_dir };
        p.legend_word = null;
        p.next_source_id = 1;
        try p.parsePlot();
        try p.warnAboutDates();
        try p.plots.append(gpa, p.plot);
        if (p.peek() != .plot_separator or p.full()) break;
        if (p.plots.items.len == max_plots) {
            try p.addProblem(.syntax, p.pos, p.pos, "a script can have at most {d} plots", .{max_plots});
            break;
        }
        p.pos += 1;
    }
    return .{
        .tokens = p.tokens,
        .elements = p.elements.items,
        .plots = p.plots.items,
        .errors = try locate(gpa, source, p.problems.items),
    };
}

/// Limits that no real script reaches, so a short hostile script cannot use up all memory.
const max_plots = 10_000;
const max_array_length = 100_000;
const max_errors = 100;

const Problem = struct { start: u32, end: u32, message: []const u8, kind: ErrorKind };

/// Converts offsets to lines and columns.
fn locate(gpa: Allocator, source: []const u8, problems: []Problem) Allocator.Error![]SyntaxError {
    std.mem.sort(Problem, problems, {}, struct {
        fn lessThan(_: void, a: Problem, b: Problem) bool {
            return a.start < b.start;
        }
    }.lessThan);
    const out = try gpa.alloc(SyntaxError, problems.len);
    for (out, problems) |*e, problem| {
        const start: lexer.Position = .of(source, problem.start);
        const line_end = std.mem.findAnyPos(u8, source, problem.start, "\r\n") orelse source.len;
        const end: lexer.Position = .of(source, @max(problem.start, @min(problem.end, line_end)));
        e.* = .{
            .line = start.line,
            .column = start.column,
            .end_column = end.column,
            .message = problem.message,
            .kind = problem.kind,
        };
    }
    return out;
}

/// `Rejected`: the problem is stored, and parsing continues with the next element.
const Error = error{Rejected} || Allocator.Error;

const Parser = struct {
    gpa: Allocator,
    source: []const u8,
    tokens: []const Token,
    string_args: []const []const u8,
    /// Index into `tokens`. Never moves past the final `eof`.
    pos: u32 = 0,
    problems: std.ArrayList(Problem),
    plots: std.ArrayList(spec.Plot) = .empty,
    elements: std.ArrayList(Element) = .empty,

    plot: spec.Plot = .{},
    next_source_id: u32 = 1,
    legend_word: ?[]const u8 = null,

    fn parsePlot(p: *Parser) Allocator.Error!void {
        while (!p.full()) {
            const tag = p.peek();
            if (tag == .eof or tag == .plot_separator) return;
            const first = p.pos;
            p.element() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Rejected => p.skipToElement(),
            };
            try p.elements.append(p.gpa, .{ .first = first, .end = p.pos, .plot = @intCast(p.plots.items.len) });
        }
    }

    /// Dates on an x axis of numbers are seconds since 1970, far away from anything else.
    fn warnAboutDates(p: *Parser) Allocator.Error!void {
        const plot = &p.plot;
        if (plot.time_axis) return;
        var used: ?[]const u8 = null;
        for ([_]?spec.Coordinate{ plot.x.range.min, plot.x.range.max, plot.x2.range.min, plot.x2.range.max }) |bound_| {
            if (bound_) |c| if (c == .time) {
                used = "the x range";
            };
        }
        for (plot.text_labels.items) |label| if (label.x == .time) {
            used = "a text";
        };
        for (plot.highlights.items) |h| if (h.axis == .x and (h.low == .time or h.high == .time)) {
            used = "a highlight";
        };
        if (used) |what| try plot.warnings.append(p.gpa, try std.fmt.allocPrint(
            p.gpa,
            "Warning: {s} has a date, but x is not a time axis. Add `time`.",
            .{what},
        ));
        const format = plot.x.format orelse return;
        if (number_format.unknownConversion(format)) |code| try plot.warnings.append(p.gpa, try std.fmt.allocPrint(
            p.gpa,
            "Warning: '{s}' in tic format \"{s}\" is not for numbers. Add `time` if x is a time axis.",
            .{ code, format },
        ));
    }

    fn full(p: *const Parser) bool {
        return p.problems.items.len >= max_errors;
    }

    /// After a problem. An element has taken at least its keyword by then.
    fn skipToElement(p: *Parser) void {
        while (true) : (p.pos += 1) {
            const tag = p.peek();
            if (tag == .eof or tag == .plot_separator or keywords.startsElement(tag)) return;
        }
    }

    fn element(p: *Parser) Error!void {
        const plot = &p.plot;
        const first = p.pos;
        const tag = p.peek();
        // `*` and `cycle` can come before a marker, which checks for them itself.
        if (tag == .asterisk or tag == .cycle or tag == .marker or keywords.isMarkerType(tag)) return p.markerElement();
        p.pos += 1;
        switch (tag) {
            .file => {
                _ = try p.stringArray(&plot.sources, fileSource);
                // The last file is used for all further series, with or without `*`.
                plot.sources.set_mode = .repeat;
            },
            .inline_data => try p.inlineData(first),
            .command => try p.commandSource(),
            .separator => {
                if (try p.stringArray(&plot.separators, characterSeparator) == 0) {
                    return p.report(.setting, first, p.pos, "'{s}' needs at least one separator, like \",\"", .{p.textAt(first)});
                }
            },
            .comma, .comma_word => try p.namedSeparator(.comma),
            .tab => try p.namedSeparator(.tab),
            .whitespace => try p.namedSeparator(.whitespace),
            .series => _ = try p.stringArray(&plot.names, text_util.trim),
            .skip => try p.intArray(&plot.skips),
            .xcol => try p.columns(&plot.xcols),
            .ycol => try p.columns(&plot.ycols),
            .xexp => try p.columnExpression(&plot.xcols),
            .yexp => try p.columnExpression(&plot.ycols),
            .ignore => {
                const mode = p.leadingMode(true);
                try plot.ignores.add(p.gpa, try p.expression(true));
                if (mode) |m| plot.ignores.set_mode = m;
            },
            .color_data => {},

            .title => plot.title = text_util.nonBlank(try p.argString()),
            .xlabel => plot.x.label = text_util.nonBlank(text_util.trim(try p.argString())),
            .ylabel => plot.y.label = text_util.nonBlank(text_util.trim(try p.argString())),
            .x2label => plot.x2.label = text_util.nonBlank(text_util.trim(try p.argString())),
            .y2label => plot.y2.label = text_util.nonBlank(text_util.trim(try p.argString())),
            .labels => {
                const x = try p.literal();
                const y = try p.literal();
                plot.x.label = text_util.nonBlank(x);
                plot.y.label = text_util.nonBlank(y);
            },

            .width => plot.width = try p.size(),
            .height => plot.height = try p.size(),
            .output => plot.output_file = text_util.nonBlank(try p.argString()),
            .font => plot.font_name = text_util.nonBlank(try p.literal()),
            .font_size => plot.font_size = try p.int(),
            .dpi => {
                const dpi = try p.int();
                if (dpi == 0) return p.report(.setting, first, p.pos, "the dpi must be greater than zero", .{});
                plot.dpi = dpi;
            },
            .svg => plot.output_type = .svg,
            .postscript => {
                _ = try p.expect(.eps, "'eps'");
                plot.output_type = .eps;
            },

            .time_axis => plot.time_axis = true,
            .iso_date => {
                plot.time_format = "%Y-%m-%d";
                plot.time_axis = true;
            },
            .time_format => {
                const format = try p.literal();
                try p.checkTimeFormat(format, .reading);
                plot.time_format = format;
                plot.time_axis = true;
            },
            .xformat => {
                plot.x.format = text_util.nonBlank(try p.literal());
                const format = plot.x.format orelse return;
                if (std.mem.findScalar(u8, format, '%') != null) return;
                // Without a '%' it is a date format, which only makes sense on a time axis.
                try p.checkTimeFormat(format, .writing);
                plot.time_axis = true;
            },
            .yformat => plot.y.format = text_util.nonBlank(try p.literal()),
            .xrange => plot.x.range = try p.range(),
            .yrange => plot.y.range = try p.range(),
            .x2range => plot.x2.range = try p.range(),
            .y2range => plot.y2.range = try p.range(),
            .xmin => plot.x.range.min = try p.bound(),
            .xmax => plot.x.range.max = try p.bound(),
            .ymin => plot.y.range.min = try p.bound(),
            .ymax => plot.y.range.max = try p.bound(),
            .y1_side => try p.repeatable(&plot.y_sides, .left),
            .y2_side => try p.repeatable(&plot.y_sides, .right),
            .xstep => plot.x.tic_step = try p.rational(),

            .xtics => try p.tics(&plot.x),
            .ytics => try p.tics(&plot.y),
            .x2tics => try p.tics(&plot.x2),
            .y2tics => try p.tics(&plot.y2),
            .xtic_add => try p.extraTic(&plot.x),
            .ytic_add => try p.extraTic(&plot.y),
            .x2tic_add => try p.extraTic(&plot.x2),
            .y2tic_add => try p.extraTic(&plot.y2),
            .xtic_labels => _ = try p.stringArray(&plot.x.tic_labels, text_util.trim),
            .ytic_labels => _ = try p.stringArray(&plot.y.tic_labels, text_util.trim),
            // The grammar has this element, but no plot can contain it.
            .x2tic_labels => return p.report(.syntax, first, first + 1, "'x2ticlabels' is not supported", .{}),
            .y2tic_labels => _ = try p.stringArray(&plot.y2.tic_labels, text_util.trim),
            .tics_out => plot.tics_out = true,

            .legend => plot.legend = true,
            .no_legend => plot.legend = false,
            .legend_top => try p.legendPosition(.top),
            .legend_right => try p.legendPosition(.right),
            .legend_upper_right => try p.legendPosition(.upper_right),
            .legend_upper_left => try p.legendPosition(.upper_left),
            .legend_bottom_right => try p.legendPosition(.bottom_right),
            .legend_bottom_left => try p.legendPosition(.bottom_left),
            .legend_above_right => try p.legendPosition(.above_right),
            .legend_cols => plot.legend_cols = positive(try p.int()),
            .legend_rows => plot.legend_rows = positive(try p.int()),

            .point => try p.repeatable(&plot.styles, .scatter),
            .hist => try p.repeatable(&plot.styles, .boxes),
            .fstep => try p.repeatable(&plot.styles, .fstep),
            .line => {
                const before = plot.styles.len();
                try p.repeatable(&plot.styles, .line);
                // Lines have no markers unless the script has set some before this.
                if (plot.styles.len() > before and plot.markers.use_default) {
                    plot.markers = .init(plot.markers.name, .none);
                }
            },
            .line_width => try p.intArray(&plot.line_widths),
            .dashed => try p.repeatable(&plot.dashes, .dashed),
            .solid => try p.repeatable(&plot.dashes, .solid),
            .dash_type => try p.customDash(),
            .hex_color => try p.lineColor(hexColor(p.textAt(first))),
            .rgb => try p.lineColor(try p.rgbValues(p.pos)),
            .red, .green, .blue, .black, .orange => try p.lineColor(namedColor(tag)),
            .ccllc_blue, .ccllc_gray, .ccllc_maroon, .ccllc_green, .ccllc_yellow => try p.lineColor(namedColor(tag)),
            .grid => plot.grid = true,
            .bin_size => {
                const before = p.accept(.asterisk);
                const value = try p.rational();
                try plot.bin_sizes.add(p.gpa, value);
                const after = p.accept(.asterisk);
                if (before or after) plot.bin_sizes.set_mode = .repeat;
            },

            .lmargin => plot.lmargin = try p.rational(),
            .rmargin => plot.rmargin = try p.rational(),
            .text => try p.textLabel(),
            .arrow => {
                const s = try p.match(&.{ .rational, .rational, .rational, .rational, .end });
                try plot.arrows.append(p.gpa, .{
                    .x1 = try p.rationalValue(s[0]),
                    .y1 = try p.rationalValue(s[1]),
                    .x2 = try p.rationalValue(s[2]),
                    .y2 = try p.rationalValue(s[3]),
                });
            },
            .xhighlight, .yhighlight => {
                const s = try p.match(&.{ .coordinate, .coordinate, .optional_color, .end });
                var highlight: spec.Highlight = .{
                    .axis = if (tag == .xhighlight) .x else .y,
                    .low = try p.coordinateValue(s[0]),
                    .high = try p.coordinateValue(s[1]),
                };
                if (s[2].end > s[2].first) highlight.color = try p.colorValue(s[2].first);
                try plot.highlights.append(p.gpa, highlight);
            },

            .gnuplot => {
                while (p.peek() == .string) p.pos += 1;
                return p.report(.syntax, first, first + 1, "raw gnuplot commands are not supported, because mplot draws the plot itself", .{});
            },
            .invalid => return error.Rejected,
            else => return p.unexpected(first, ""),
        }
    }

    // Tokens.

    fn peek(p: *const Parser) Tag {
        return p.tokens[p.pos].tag;
    }

    fn textAt(p: *const Parser, index: u32) []const u8 {
        const token = p.tokens[index];
        return p.source[token.start..token.end];
    }

    fn accept(p: *Parser, tag: Tag) bool {
        if (p.peek() != tag) return false;
        p.pos += 1;
        return true;
    }

    /// Returns the index of the token.
    fn expect(p: *Parser, tag: Tag, name: []const u8) Error!u32 {
        if (p.peek() != tag) return p.unexpected(p.pos, name);
        p.pos += 1;
        return p.pos - 1;
    }

    /// Matches a list of items from the current position.
    fn match(p: *Parser, comptime items: []const Item) Error![items.len]Span {
        var spans: [items.len]Span = undefined;
        var m: matching.Matcher = .{ .tokens = p.tokens };
        p.pos = m.match(items, &spans, p.pos) orelse return p.unexpected(m.furthest, m.expected);
        return spans;
    }

    // Problems.

    /// Stores a problem about tokens `first..end`, or only the first one if `end` is not after it.
    fn addProblem(p: *Parser, kind: ErrorKind, first: u32, end: u32, comptime format: []const u8, args: anytype) Allocator.Error!void {
        try p.problems.append(p.gpa, .{
            .start = p.tokens[first].start,
            .end = p.tokens[@max(first + 1, end) - 1].end,
            .message = try std.fmt.allocPrint(p.gpa, format, args),
            .kind = kind,
        });
    }

    /// Stores a problem and gives up on the element.
    fn report(p: *Parser, kind: ErrorKind, first: u32, end: u32, comptime format: []const u8, args: anytype) Error {
        try p.addProblem(kind, first, end, format, args);
        return error.Rejected;
    }

    /// The token at `index` cannot be there. `expected` is empty if anything that starts an element could follow.
    fn unexpected(p: *Parser, index: u32, expected: []const u8) Error {
        const found = p.textAt(index);
        const shown = found[0..@min(found.len, 40)];
        const tag = p.tokens[index].tag;
        switch (tag) {
            .invalid => return error.Rejected,
            .eof => return p.report(.syntax, index, index, "expected {s}, but the script ends here", .{expected}),
            .slash => if (std.mem.startsWith(u8, p.source[p.tokens[index].start..], "//")) {
                return p.report(.syntax, index, index + 2, "a '//' comment on the last line needs a line break after it", .{});
            },
            .time => if (std.mem.startsWith(u8, expected, "a number")) {
                return p.report(.syntax, index, index, "expected {s}, but '{s}' is a time of day. To separate two numbers, use 'to' or put spaces around the ':'", .{ expected, shown });
            },
            .float => if (std.mem.startsWith(u8, expected, "a number")) {
                return p.report(.syntax, index, index, "expected {s}, but found '{s}'. Write decimals as fractions, like 3-1/2 or 7/2", .{ expected, shown });
            },
            .string, .inline_data => {
                const name: []const u8 = if (tag == .string) "a string" else "inline data";
                if (expected.len == 0) return p.report(.syntax, index, index, "did not expect {s} here", .{name});
                return p.report(.syntax, index, index, "expected {s}, but found {s}", .{ expected, name });
            },
            else => {},
        }
        if (expected.len == 0) return p.report(.syntax, index, index, "did not expect '{s}' here", .{shown});
        return p.report(.syntax, index, index, "expected {s}, but found '{s}'", .{ expected, shown });
    }

    // Values.

    fn int(p: *Parser) Error!u32 {
        return p.intValue(try p.expect(.int, "a whole number"));
    }

    fn intValue(p: *Parser, index: u32) Error!u32 {
        return std.fmt.parseInt(u31, p.textAt(index), 10) catch
            p.report(.setting, index, index, "the number is too large", .{});
    }

    fn rationalInt(p: *Parser, index: u32) Error!i64 {
        return std.fmt.parseInt(i64, p.textAt(index), 10) catch
            p.report(.setting, index, index, "the number is too large", .{});
    }

    fn rational(p: *Parser) Error!Rational {
        const s = try p.match(&.{.rational});
        return p.rationalValue(s[0]);
    }

    fn rationalValue(p: *Parser, span: Span) Error!Rational {
        const negative = p.tokens[span.first].tag == .minus;
        const first = if (negative) span.first + 1 else span.first;
        const a = try p.rationalInt(first);
        const value: error{ Overflow, DivisionByZero }!Rational = switch (span.end - first) {
            1 => .fromInt(a),
            3 => Rational.init(a, try p.rationalInt(first + 2)),
            else => mixed(a, try p.rationalInt(first + 2), try p.rationalInt(first + 4)),
        };
        var result = value catch |err| return switch (err) {
            error.Overflow => p.report(.setting, span.first, span.end, "the number is too large", .{}),
            error.DivisionByZero => p.report(.setting, span.first, span.end, "the denominator of a fraction cannot be zero", .{}),
        };
        if (negative) result.num = -result.num;
        return result;
    }

    /// Width and height. A minus sign is ignored.
    fn size(p: *Parser) Error!Rational {
        var value = try p.rational();
        if (value.num < 0) value.num = -value.num;
        return value;
    }

    fn coordinateValue(p: *Parser, span: Span) Error!spec.Coordinate {
        if (p.tokens[span.first].tag != .day) return .{ .number = try p.rationalValue(span) };
        const time = if (span.end > span.first + 1) p.textAt(span.first + 1) else "";
        const seconds = dateSeconds(p.textAt(span.first), time) orelse
            return p.report(.setting, span.first, span.first + 1, "'{s}' is not a date that exists", .{p.textAt(span.first)});
        return .{ .time = seconds };
    }

    fn boundValue(p: *Parser, span: Span) Error!?spec.Coordinate {
        const tag = p.tokens[span.first].tag;
        return if (tag == .asterisk or tag == .auto) null else try p.coordinateValue(span);
    }

    fn bound(p: *Parser) Error!?spec.Coordinate {
        const s = try p.match(&.{ .bound, .end });
        return p.boundValue(s[0]);
    }

    fn range(p: *Parser) Error!spec.Range {
        const s = try p.match(&.{ .bound, .optional_range_separator, .bound, .end });
        return .{ .min = try p.boundValue(s[0]), .max = try p.boundValue(s[2]) };
    }

    /// A quoted string, without support for `sarg`.
    fn literal(p: *Parser) Error![]const u8 {
        return text_util.unescape(p.gpa, p.textAt(try p.expect(.string, "a string")));
    }

    fn argString(p: *Parser) Error![]const u8 {
        const s = try p.match(&.{.string});
        return p.stringValue(s[0]);
    }

    fn stringValue(p: *Parser, span: Span) Error![]const u8 {
        const in_parens = p.tokens[span.first].tag == .lparen;
        const first = if (in_parens) span.first + 1 else span.first;
        if (p.tokens[first].tag == .string) return text_util.unescape(p.gpa, p.textAt(first));

        const number = std.fmt.parseInt(u31, p.textAt(first)["sarg".len..], 10) catch
            return p.report(.setting, first, first, "the number is too large", .{});
        if (number == 0) return p.report(.setting, first, first, "string arguments are numbered from sarg1", .{});
        if (number <= p.string_args.len) return p.string_args[number - 1];
        if (in_parens and p.tokens[first + 1].tag == .string) return text_util.unescape(p.gpa, p.textAt(first + 1));
        // The rest of the element is fine, so carry on with it.
        try p.addProblem(.missing_argument, span.first, span.end, "no value was given for {s}. Add one with -s, or a default: (sarg{d} \"default\")", .{ p.textAt(first), number });
        return "";
    }

    /// Optional `#N`.
    fn count(p: *Parser) Error!usize {
        if (!p.accept(.pound)) return 1;
        return try p.int();
    }

    // Series arrays.

    fn addTimes(p: *Parser, array: anytype, item: anytype, times: usize) Error!void {
        if (times == 0) return;
        if (times > 1 and array.len() + times > max_array_length) {
            return p.report(.setting, p.pos - 1, p.pos, "there can be at most {d} of these", .{max_array_length});
        }
        array.use_default = false;
        try array.items.appendNTimes(p.gpa, item, times);
    }

    fn acceptMode(p: *Parser) ?spec.Mode {
        if (p.accept(.asterisk)) return .repeat;
        if (p.accept(.cycle)) return .cycle;
        return null;
    }

    /// One item, followed by at most one of `#N`, `*` and `cycle`.
    fn repeatable(p: *Parser, array: anytype, item: anytype) Error!void {
        if (p.peek() == .pound) return p.addTimes(array, item, try p.count());
        try p.addTimes(array, item, 1);
        if (p.acceptMode()) |mode| array.set_mode = mode;
    }

    /// Strings with counts, `*` and `cycle`. `*` wins over `cycle`. Returns the number of items.
    fn stringArray(p: *Parser, array: anytype, comptime convert: anytype) Error!usize {
        const before = array.len();
        var cycle = false;
        var repeat = false;
        var any = false;
        while (true) : (any = true) {
            switch (p.peek()) {
                .asterisk => {
                    repeat = true;
                    p.pos += 1;
                },
                .cycle => {
                    cycle = true;
                    p.pos += 1;
                },
                .string, .string_arg, .lparen => {
                    const value = convert(try p.argString());
                    try p.addTimes(array, value, try p.count());
                },
                else => break,
            }
        }
        if (!any) return p.unexpected(p.pos, "a string");
        array.use_default = false;
        if (cycle) array.set_mode = .cycle;
        if (repeat) array.set_mode = .repeat;
        return array.len() - before;
    }

    fn intArray(p: *Parser, array: *spec.SeriesArray(u32)) Error!void {
        var cycle = false;
        var repeat = false;
        var any = false;
        while (true) : (any = true) {
            switch (p.peek()) {
                .asterisk => {
                    repeat = true;
                    p.pos += 1;
                },
                .cycle => {
                    cycle = true;
                    p.pos += 1;
                },
                .int => try array.add(p.gpa, try p.int()),
                else => break,
            }
        }
        if (!any) return p.unexpected(p.pos, "a whole number");
        array.use_default = false;
        if (cycle) array.set_mode = .cycle;
        if (repeat) array.set_mode = .repeat;
    }

    /// Column numbers and names. The last of `*` and `cycle` wins.
    fn columns(p: *Parser, array: *spec.SeriesArray(spec.ColumnSelector)) Error!void {
        const first = p.pos;
        while (true) {
            if (p.acceptMode()) |mode| {
                array.set_mode = mode;
                continue;
            }
            const column: spec.ColumnSelector = switch (p.peek()) {
                .int => .{ .index = try p.int() },
                .string, .string_arg, .lparen => .{ .name = try p.argString() },
                else => break,
            };
            try p.addTimes(array, column, try p.count());
        }
        if (p.pos == first) return p.unexpected(p.pos, "a column number or name");
    }

    fn markerElement(p: *Parser) Error!void {
        const markers = &p.plot.markers;
        _ = p.accept(.marker);
        const before = p.acceptMode();
        const marker: spec.Marker = switch (p.peek()) {
            .circle => .circle,
            .plus_marker => .plus,
            .square => .square,
            .filled_circle => .filled_circle,
            .filled_square => .filled_square,
            .no_marker => .none,
            else => return p.unexpected(p.pos, "a marker type"),
        };
        p.pos += 1;
        try p.addTimes(markers, marker, try p.count());
        const after = p.acceptMode();
        if (before == .repeat or after == .repeat) {
            markers.set_mode = .repeat;
        } else if (before != null or after != null) {
            markers.set_mode = .cycle;
        }
    }

    fn lineColor(p: *Parser, color: geom.Color) Error!void {
        try p.plot.colors.add(p.gpa, color);
        if (p.acceptMode()) |mode| p.plot.colors.set_mode = mode;
    }

    fn colorValue(p: *Parser, index: u32) Error!geom.Color {
        return switch (p.tokens[index].tag) {
            .hex_color => hexColor(p.textAt(index)),
            .rgb => p.rgbAt(index + 1),
            else => |tag| namedColor(tag),
        };
    }

    /// Three numbers from the current position.
    fn rgbValues(p: *Parser, first: u32) Error!geom.Color {
        for (0..3) |_| _ = try p.expect(.int, "a whole number from 0 to 255");
        return p.rgbAt(first);
    }

    fn rgbAt(p: *Parser, first: u32) Error!geom.Color {
        var values: [3]u8 = undefined;
        for (&values, 0..) |*value, i| {
            const index = first + @as(u32, @intCast(i));
            value.* = std.fmt.parseInt(u8, p.textAt(index), 10) catch
                return p.report(.setting, index, index, "color values go from 0 to 255", .{});
        }
        return .{ .r = values[0], .g = values[1], .b = values[2] };
    }

    fn customDash(p: *Parser) Error!void {
        const dashes = &p.plot.dashes;
        const first = p.pos;
        var cycle = false;
        var repeat = false;
        while (true) {
            if (p.acceptMode()) |mode| {
                if (mode == .cycle) cycle = true else repeat = true;
                continue;
            }
            switch (p.peek()) {
                .string, .string_arg, .lparen => {
                    const start = p.pos;
                    const known_problems = p.problems.items.len;
                    const pattern = try p.argString();
                    if (p.problems.items.len > known_problems) continue;
                    if (pattern.len == 0) return p.report(.setting, start, p.pos, "a dash pattern cannot be empty", .{});
                    if (std.mem.findNone(u8, pattern, ".-_ ") != null) {
                        return p.report(.setting, start, p.pos, "a dash pattern can only have '.', '-', '_' and spaces", .{});
                    }
                    try dashes.add(p.gpa, .{ .pattern = pattern });
                },
                else => break,
            }
        }
        if (p.pos == first) return p.unexpected(p.pos, "a dash pattern, like \".-\"");
        if (repeat) dashes.set_mode = .repeat else if (cycle) dashes.set_mode = .cycle;
    }

    // Data sources.

    fn namedSeparator(p: *Parser, separator: spec.Separator) Error!void {
        try p.plot.separators.add(p.gpa, separator);
        if (p.accept(.asterisk)) p.plot.separators.set_mode = .repeat;
    }

    fn takeSourceId(p: *Parser) u32 {
        defer p.next_source_id += 1;
        return p.next_source_id;
    }

    fn inlineData(p: *Parser, index: u32) Error!void {
        const block = p.textAt(index);
        const first_line_end = std.mem.findScalar(u8, block, '\n').?;
        // The last line is `end`, its line break, and any `*` and spaces in between.
        const before_break = std.mem.trimEnd(u8, block, " \t*\r\n");
        const last_line = block[before_break.len..];
        const body = block[first_line_end + 1 .. before_break.len - "end".len];
        if (body.len == 0) return p.report(.setting, index, index, "this inline data is empty", .{});
        const sources = &p.plot.sources;
        try sources.add(p.gpa, .{ .inline_data = .{
            .text = withoutLastBreak(body, std.mem.endsWith(u8, last_line, "\r\n")),
            .id = p.takeSourceId(),
        } });
        if (std.mem.findScalar(u8, block[0..first_line_end], '*') != null or std.mem.findScalar(u8, last_line, '*') != null) {
            sources.set_mode = .repeat;
        }
    }

    fn commandSource(p: *Parser) Error!void {
        const repeat = p.accept(.asterisk);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(p.gpa, try p.literal());
        while (p.peek() == .string) try argv.append(p.gpa, try p.literal());
        try p.plot.sources.add(p.gpa, .{ .command = .{ .argv = argv.items, .id = p.takeSourceId() } });
        if (repeat) p.plot.sources.set_mode = .repeat;
    }

    // Expressions.

    /// `*` or `cycle` in front of an expression. It belongs to the expression if nothing else does.
    fn leadingMode(p: *Parser, allow_cycle: bool) ?spec.Mode {
        const tag = p.peek();
        if (tag != .asterisk and !(tag == .cycle and allow_cycle)) return null;
        if (!startsExpression(p.tokens, p.pos + 1)) return null;
        return p.acceptMode();
    }

    fn columnExpression(p: *Parser, array: *spec.SeriesArray(spec.ColumnSelector)) Error!void {
        const mode = p.leadingMode(false);
        try array.add(p.gpa, .{ .expr = try p.expression(false) });
        if (mode) |m| array.set_mode = m;
    }

    /// An expression in reverse Polish notation. Only the tokens that the result depends on are kept,
    /// so evaluating it always leaves exactly one value.
    fn expression(p: *Parser, in_ignore: bool) Error![]const spec.ExprToken {
        var out: std.ArrayList(spec.ExprToken) = .empty;
        // For each value on the stack, where its tokens start in `out`.
        var values: std.ArrayList(usize) = .empty;
        const first = p.pos;
        while (startsExpression(p.tokens, p.pos)) {
            const start = p.pos;
            const token = try p.expressionToken(in_ignore);
            if (token == .op) {
                if (values.items.len < 2) {
                    const end = p.pos;
                    p.skipExpression();
                    return p.report(.setting, start, end, "'{s}' needs two values before it", .{p.textAt(start)});
                }
                _ = values.pop();
            } else {
                try values.append(p.gpa, out.items.len);
            }
            try out.append(p.gpa, token);
        }
        if (p.pos == first) return p.unexpected(p.pos, "an expression");
        return out.items[values.getLast()..];
    }

    fn skipExpression(p: *Parser) void {
        while (startsExpression(p.tokens, p.pos)) p.pos += 1;
    }

    fn expressionToken(p: *Parser, in_ignore: bool) Error!spec.ExprToken {
        const index = p.pos;
        const tag = p.peek();
        if (tag == .string or tag == .string_arg or tag == .lparen) {
            return .{ .named_column = text_util.removeQuotes(try p.argString()) };
        }
        p.pos += 1;
        const text = p.textAt(index);
        errdefer p.skipExpression();
        switch (tag) {
            .int, .float => {
                const value = std.fmt.parseFloat(f64, text) catch std.math.inf(f64);
                if (!std.math.isFinite(value)) return p.report(.setting, index, index, "the number is too large", .{});
                return .{ .number = value };
            },
            .column => {
                const column = std.fmt.parseInt(u31, text[1..], 10) catch
                    return p.report(.setting, index, index, "the number is too large", .{});
                return .{ .column = column };
            },
            .column_x, .column_y => {
                if (!in_ignore) return p.report(.setting, index, index, "'{s}' can only be used with 'ignore'", .{text});
                return if (tag == .column_x) .x else .y;
            },
            .plus => return .{ .op = .add },
            .minus => return .{ .op = .sub },
            .asterisk => return .{ .op = .mul },
            .slash => return .{ .op = .div },
            .less => return .{ .op = .lt },
            .greater => return .{ .op = .gt },
            .less_equal => return .{ .op = .le },
            .greater_equal => return .{ .op = .ge },
            .equal => return .{ .op = .eq },
            .not_equal => return .{ .op = .ne },
            .@"and" => return .{ .op = .@"and" },
            .@"or" => return .{ .op = .@"or" },
            .cycle => return p.report(.setting, index, index, "'cycle' is not part of an expression", .{}),
            else => return p.report(.setting, index, index, "'{s}' is not something an expression can use", .{text[0..@min(text.len, 40)]}),
        }
    }

    // Axes and annotations.

    fn tics(p: *Parser, axis: *spec.Axis) Error!void {
        const s = try p.match(&.{ .rational, .optional_tic_separator, .rational, .optional_tic_separator, .rational, .end });
        const min = try p.rationalValue(s[0]);
        const step = try p.rationalValue(s[2]);
        const max = try p.rationalValue(s[4]);
        axis.tic_min = min;
        axis.tic_step = step;
        axis.tic_max = max;
    }

    fn extraTic(p: *Parser, axis: *spec.Axis) Error!void {
        var tic: spec.ExtraTic = undefined;
        if (p.peek() == .string) {
            tic.label = try p.literal();
            tic.at = try p.rational();
        } else {
            tic.at = try p.rational();
            tic.label = if (p.peek() == .string) try p.literal() else null;
        }
        if (tic.label) |label| tic.label = text_util.trim(label);
        try axis.extra_tics.append(p.gpa, tic);
    }

    /// Reports mistakes in a date format, and stores its warnings.
    fn checkTimeFormat(p: *Parser, format: []const u8, purpose: enum { reading, writing }) Error!void {
        const compiled = time_format.compile(p.gpa, format, &p.plot.warnings);
        const checked = if (compiled) |f| (if (purpose == .reading) time_format.checkReadable(p.gpa, &f)) else |err| err;
        checked catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Reported => return p.report(.setting, p.pos - 1, p.pos, "{s}", .{diag.message()}),
        };
    }

    fn legendPosition(p: *Parser, position: spec.LegendPosition) Error!void {
        const word = p.textAt(p.pos - 1);
        if (p.legend_word) |earlier| {
            try p.plot.warnings.append(p.gpa, try std.fmt.allocPrint(
                p.gpa,
                "Warning: legend position '{s}' overrides earlier '{s}'; only the last one is used.",
                .{ word, earlier },
            ));
        }
        p.plot.legend_position = position;
        p.legend_word = word;
    }

    /// The anchor can be before, between or after the text and the coordinates, and the text can come last.
    fn textLabel(p: *Parser) Error!void {
        const text_first = [_]Item{ .optional_anchor, .string, .optional_anchor, .coordinate, .coordinate, .optional_anchor, .end };
        const text_last = [_]Item{ .optional_anchor, .coordinate, .coordinate, .optional_anchor, .string, .optional_anchor, .end };
        const keyword = p.pos - 1;
        var spans: [7]Span = undefined;
        var m: matching.Matcher = .{ .tokens = p.tokens };
        const string_first = m.match(&text_first, &spans, p.pos);
        p.pos = string_first orelse m.match(&text_last, &spans, p.pos) orelse
            return p.unexpected(m.furthest, if (m.furthest == p.pos) "a string and two coordinates" else m.expected);
        const string, const x, const y, const between = if (string_first != null)
            .{ spans[1], spans[3], spans[4], spans[2] }
        else
            .{ spans[4], spans[1], spans[2], spans[3] };

        var anchor: ?spec.Anchor = null;
        for ([_]Span{ spans[0], between, spans[5] }) |span| {
            if (span.end == span.first) continue;
            if (anchor != null) return p.report(.setting, keyword, p.pos, "a text label can have only one anchor", .{});
            anchor = anchorValue(p.textAt(span.first));
        }
        try p.plot.text_labels.append(p.gpa, .{
            .text = try p.stringValue(string),
            .x = try p.coordinateValue(x),
            .y = try p.coordinateValue(y),
            .anchor = anchor,
        });
    }
};

fn startsExpression(tokens: []const Token, pos: u32) bool {
    return switch (matching.tagAt(tokens, pos)) {
        .int, .float, .string, .string_arg, .lparen, .column, .column_x, .column_y, .identifier => true,
        .plus, .minus, .asterisk, .slash, .less, .greater, .less_equal, .greater_equal, .equal, .not_equal => true,
        .@"and", .@"or", .cycle => true,
        else => false,
    };
}

fn fileSource(path: []const u8) spec.DataSource {
    return .{ .file = path };
}

fn characterSeparator(text: []const u8) spec.Separator {
    return .{ .characters = text };
}

/// Removes the line break in front of the `end` of inline data.
/// Without one, as in `1 2end`, the last character is removed if the block uses plain line feeds.
fn withoutLastBreak(body: []const u8, crlf: bool) []const u8 {
    if (std.mem.cutSuffix(u8, body, "\n")) |text| return std.mem.cutSuffix(u8, text, "\r") orelse text;
    if (crlf) return body;
    var end = body.len - 1;
    while (end > 0 and body[end] & 0xC0 == 0x80) end -= 1;
    return body[0..end];
}

fn positive(n: u32) ?u32 {
    return if (n == 0) null else n;
}

/// `whole-num/den`
fn mixed(whole: i64, num: i64, den: i64) error{ Overflow, DivisionByZero }!Rational {
    return Rational.init(try std.math.add(i64, try std.math.mul(i64, whole, den), num), den);
}

fn anchorValue(word: []const u8) spec.Anchor {
    if (std.mem.eql(u8, word, "l")) return .w;
    if (std.mem.eql(u8, word, "r")) return .e;
    return std.meta.stringToEnum(spec.Anchor, word).?;
}

/// `#RRGGBB`
fn hexColor(text: []const u8) geom.Color {
    const value = std.fmt.parseInt(u24, text[1..7], 16) catch unreachable;
    return .{ .r = @intCast(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value) };
}

fn namedColor(tag: Tag) geom.Color {
    return switch (tag) {
        .red => .{ .r = 255, .g = 0, .b = 0 },
        .green => .{ .r = 0, .g = 128, .b = 0 },
        .blue => .{ .r = 0, .g = 0, .b = 255 },
        .orange => .{ .r = 255, .g = 165, .b = 0 },
        .ccllc_blue => .{ .r = 0, .g = 73, .b = 135 },
        .ccllc_gray => .{ .r = 84, .g = 88, .b = 90 },
        .ccllc_maroon => .{ .r = 80, .g = 0, .b = 0 },
        .ccllc_green => .{ .r = 25, .g = 145, .b = 58 },
        .ccllc_yellow => .{ .r = 253, .g = 196, .b = 0 },
        else => .black,
    };
}

/// Seconds since 1970 of a DAY token and an optional TIME token. Null if the day does not exist.
fn dateSeconds(day_text: []const u8, time_text: []const u8) ?spec.Seconds {
    const year: u32 = digits(day_text[0..4]);
    const month: u32 = digits(day_text[5..7]);
    const day: u32 = digits(day_text[8..10]);
    if (year == 0 or month == 0 or month > 12 or day == 0) return null;
    const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
    const month_days = [12]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day > month_days[month - 1]) return null;

    const past: i64 = year - 1;
    var days = past * 365 + @divTrunc(past, 4) - @divTrunc(past, 100) + @divTrunc(past, 400) - 719_162;
    for (month_days[0 .. month - 1]) |n| days += n;
    var seconds = (days + day - 1) * 86_400;

    const time = std.mem.trimStart(u8, time_text, "T");
    if (time.len >= 5) seconds += digits(time[0..2]) * 3600 + digits(time[3..5]) * 60;
    if (time.len >= 8) seconds += digits(time[6..8]);
    return seconds;
}

/// The value of at most 4 digits.
fn digits(text: []const u8) u32 {
    var n: u32 = 0;
    for (text) |c| n = n * 10 + (c - '0');
    return n;
}

test {
    _ = @import("parser_test.zig");
}
