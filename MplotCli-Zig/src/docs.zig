//! Hover and completion texts for the words of the mplot language.
//!
//! The words themselves come from `keywords.zig`. A keyword without a text here is a compile error.
const std = @import("std");
const keywords = @import("keywords.zig");
const Tag = keywords.Tag;

/// The values are those of CompletionItemKind in the Language Server Protocol.
pub const Kind = enum(u8) {
    /// Shown on hover, but not offered as a completion.
    hidden = 0,
    command = 14,
    color = 16,
    option = 20,
};

pub const Doc = struct {
    words: []const []const u8,
    kind: Kind,
    signature: []const u8,
    /// Signature, description and aliases.
    markdown: []const u8,
};

const Entry = struct {
    /// The tokens this is about.
    tags: []const Tag,
    signature: []const u8,
    description: []const u8,
    /// Null stands for the words of `tags`.
    words: ?[]const []const u8 = null,
};

const array_note = " Accepts `#N` counts, `*` (repeat last), and `cycle`.";
const per_series = " [#N | * | cycle]";

/// In the order completions are listed.
const entries = [_]Entry{
    // Data sources and series.
    .{ .tags = &.{.file}, .signature = "f <file> ...", .description = "Data file(s) to read, one per series. Paths are relative to the .mplot file." ++ array_note },
    .{ .tags = &.{.inline_data}, .signature = "start\n...\nend", .description = "Inline data block embedded in the plot file. Starts with `start`/`DATA` and ends with `end`, each on its own line." },
    .{ .tags = &.{.command}, .signature = "cmd [*] \"<program>\" \"<arg>\" ...", .description = "Run a command and read its standard output as the data source." },
    .{ .tags = &.{.separator}, .signature = "sep \"<separator>\" ...", .description = "Custom field separator(s), one per data source." ++ array_note },
    .{ .tags = &.{ .comma, .comma_word }, .words = &.{ ",", "comma", "csv", "CSV" }, .signature = "comma [*]", .description = "Data is comma separated. Add `*` to apply to all remaining sources." },
    .{ .tags = &.{.tab}, .signature = "tab [*]", .description = "Data is tab separated. Add `*` to apply to all remaining sources." },
    .{ .tags = &.{.whitespace}, .signature = "ws [*]", .description = "Data is whitespace separated. Add `*` to apply to all remaining sources." },
    .{ .tags = &.{.series}, .signature = "s \"<name>\" ...", .description = "Series names, shown in the legend." ++ array_note },
    .{ .tags = &.{.skip}, .signature = "skip <lines> ...", .description = "Number of lines to skip at the top of each data source." },
    .{ .tags = &.{.xcol}, .signature = "x <column> ...", .description = "X column(s), by 1-based index or header name." ++ array_note },
    .{ .tags = &.{.ycol}, .signature = "y <column> ...", .description = "Y column(s), by 1-based index or header name." ++ array_note },
    .{ .tags = &.{.xexp}, .signature = "xexp [*] <expression>", .description = "Compute the x value with an RPN expression, e.g. `xexp $1 60 /`. Columns are `$1`, `$2`, ..., or header names in quotes." },
    .{ .tags = &.{.yexp}, .signature = "yexp [*] <expression>", .description = "Compute the y value with an RPN expression, e.g. `yexp $2 $3 +`. Columns are `$1`, `$2`, ..., or header names in quotes." },
    .{ .tags = &.{.color_data}, .signature = "colordata", .description = "Accepted, but has no effect." },

    // Labels and titles.
    .{ .tags = &.{.title}, .signature = "ct \"<title>\"", .description = "Chart title." },
    .{ .tags = &.{.xlabel}, .signature = "xl \"<label>\"", .description = "X axis label." },
    .{ .tags = &.{.x2label}, .signature = "xl2 \"<label>\"", .description = "Secondary (top) x axis label." },
    .{ .tags = &.{.ylabel}, .signature = "yl \"<label>\"", .description = "Y axis label." },
    .{ .tags = &.{.y2label}, .signature = "yl2 \"<label>\"", .description = "Secondary (right) y axis label." },
    .{ .tags = &.{.labels}, .signature = "l \"<x label>\" \"<y label>\"", .description = "Set the x and y axis labels together." },

    // Figure size, output and font.
    .{ .tags = &.{.width}, .signature = "w <inches>", .description = "Figure width in inches. Accepts fractions, e.g. `6-1/2`. Default 6." },
    .{ .tags = &.{.height}, .signature = "h <inches>", .description = "Figure height in inches. Accepts fractions, e.g. `3-1/2`. Default 4." },
    .{ .tags = &.{.output}, .signature = "out \"<file>\"", .description = "Output file name." },
    .{ .tags = &.{.font}, .signature = "font \"<name>\"", .description = "Font family." },
    .{ .tags = &.{.font_size}, .signature = "fs <points>", .description = "Font size in points. Default 10." },
    .{ .tags = &.{.dpi}, .signature = "dpi <dpi>", .description = "Resolution in dots per inch. Default 384. Changes the number of pixels, not the proportions of the plot. No effect on eps." },
    .{ .tags = &.{.svg}, .signature = "svg", .description = "Write an SVG file instead of a PNG file." },
    .{ .tags = &.{.postscript}, .signature = "postscript eps", .description = "Write an Encapsulated PostScript (EPS) file instead of a PNG file." },

    // Axes: time, ranges and formats.
    .{ .tags = &.{.time_axis}, .signature = "time", .description = "Treat the x axis as time." },
    .{ .tags = &.{.time_format}, .signature = "tf \"<format>\"", .description = "Format of the times in the data, e.g. `tf \"yyyy-mm-dd hh:nn\"`. A format containing `%` uses strftime codes, e.g. `%Y-%m-%d`. Implies `time`." },
    .{ .tags = &.{.iso_date}, .signature = "isodate", .description = "Shorthand for `tf \"%Y-%m-%d\"`. Implies `time`." },
    .{ .tags = &.{.xformat}, .signature = "xf \"<format>\"", .description = "Format of the x tic labels. A time format (no `%`) implies `time`." },
    .{ .tags = &.{.yformat}, .signature = "yf \"<format>\"", .description = "Format of the y tic labels." },
    .{ .tags = &.{.xrange}, .signature = "xr <low> <high>", .description = "X axis range. Separate with `:` or `to`. Each bound is a number, date/time, `*`, or `auto`." },
    .{ .tags = &.{.yrange}, .signature = "yr <low> <high>", .description = "Y axis range. Separate with `:` or `to`. Each bound is a number, date/time, `*`, or `auto`." },
    .{ .tags = &.{.x2range}, .signature = "xr2 <low> <high>", .description = "Secondary (top) x axis range." },
    .{ .tags = &.{.y2range}, .signature = "yr2 <low> <high>", .description = "Secondary (right) y axis range." },
    .{ .tags = &.{.xmin}, .signature = "xmin <value>", .description = "X axis lower bound only." },
    .{ .tags = &.{.xmax}, .signature = "xmax <value>", .description = "X axis upper bound only." },
    .{ .tags = &.{.ymin}, .signature = "ymin <value>", .description = "Y axis lower bound only." },
    .{ .tags = &.{.ymax}, .signature = "ymax <value>", .description = "Y axis upper bound only." },
    .{ .tags = &.{ .y1_side, .y2_side }, .signature = "y2" ++ per_series, .description = "Plot the series against the left (`y1`) or right (`y2`) y axis." },
    .{ .tags = &.{.xstep}, .signature = "xstep <step>", .description = "Spacing between x tics." },

    // Tics.
    .{ .tags = &.{.xtics}, .signature = "xtics <min> <step> <max>", .description = "X tic positions. Values may be separated by `,` or `:`." },
    .{ .tags = &.{.ytics}, .signature = "ytics <min> <step> <max>", .description = "Y tic positions. Values may be separated by `,` or `:`." },
    .{ .tags = &.{.x2tics}, .signature = "x2tics <min> <step> <max>", .description = "Secondary (top) x tic positions." },
    .{ .tags = &.{.y2tics}, .signature = "y2tics <min> <step> <max>", .description = "Secondary (right) y tic positions." },
    .{ .tags = &.{.xtic_add}, .signature = "xticadd <value> [\"<label>\"]", .description = "Add a single x tic, optionally labeled. Label may come first." },
    .{ .tags = &.{.ytic_add}, .signature = "yticadd <value> [\"<label>\"]", .description = "Add a single y tic, optionally labeled. Label may come first." },
    .{ .tags = &.{.x2tic_add}, .signature = "xticadd2 <value> [\"<label>\"]", .description = "Add a single tic to the secondary x axis." },
    .{ .tags = &.{.y2tic_add}, .signature = "yticadd2 <value> [\"<label>\"]", .description = "Add a single tic to the secondary y axis." },
    .{ .tags = &.{.xtic_labels}, .signature = "xticlabels \"<label>\" ...", .description = "Labels for the tics defined by `xtics`." },
    .{ .tags = &.{.ytic_labels}, .signature = "yticlabels \"<label>\" ...", .description = "Labels for the tics defined by `ytics`." },
    .{ .tags = &.{.x2tic_labels}, .signature = "x2ticlabels \"<label>\" ...", .description = "Labels for the tics defined by `x2tics`. Not supported: a plot that uses it is an error." },
    .{ .tags = &.{.y2tic_labels}, .signature = "y2ticlabels \"<label>\" ...", .description = "Labels for the tics defined by `y2tics`." },
    .{ .tags = &.{.tics_out}, .signature = "ticsout", .description = "Draw tic marks pointing outward." },

    // Legend.
    .{ .tags = &.{.legend}, .signature = "key", .description = "Force the legend to be shown." },
    .{ .tags = &.{.no_legend}, .signature = "nokey", .description = "Hide the legend." },
    .{ .tags = &.{.legend_top}, .signature = "top", .description = "Place the legend above the plot." },
    .{ .tags = &.{.legend_right}, .signature = "right", .description = "Place the legend to the right of the plot." },
    .{ .tags = &.{.legend_upper_right}, .signature = "ur", .description = "Place the legend in the upper right corner." },
    .{ .tags = &.{.legend_upper_left}, .signature = "ul", .description = "Place the legend in the upper left corner." },
    .{ .tags = &.{.legend_bottom_right}, .signature = "br", .description = "Place the legend in the bottom right corner." },
    .{ .tags = &.{.legend_bottom_left}, .signature = "bl", .description = "Place the legend in the bottom left corner." },
    .{ .tags = &.{.legend_above_right}, .signature = "aboveright", .description = "Place the legend above the plot, aligned right." },
    .{ .tags = &.{.legend_cols}, .signature = "legendcols <n>", .description = "Maximum number of legend columns." },
    .{ .tags = &.{.legend_rows}, .signature = "legendrows <n>", .description = "Maximum number of legend rows." },

    // Style, lines, markers and colors.
    .{ .tags = &.{.point}, .signature = "point" ++ per_series, .description = "Draw the series as points only." },
    .{ .tags = &.{.line}, .signature = "line" ++ per_series, .description = "Draw the series as lines." },
    .{ .tags = &.{.hist}, .signature = "hist" ++ per_series, .description = "Draw the series as a histogram. See `binsize`." },
    .{ .tags = &.{.fstep}, .signature = "fstep" ++ per_series, .description = "Draw the series as a forward step plot." },
    .{ .tags = &.{.line_width}, .signature = "lw <width> ...", .description = "Line width(s), one per series." ++ array_note },
    .{ .tags = &.{ .dashed, .solid }, .signature = "dashed" ++ per_series, .description = "Named dash type for the next series: `dashed`/`dash` or `solid`/`nodash`." },
    .{ .tags = &.{.dash_type}, .signature = "dt \"<pattern>\" ...", .description = "Custom dash pattern(s), e.g. `dt \".-\" \"--\"`." ++ array_note },
    .{
        .tags = &.{ .marker, .circle, .plus_marker, .square, .filled_circle, .filled_square, .no_marker },
        .signature = "[marker] <type>" ++ per_series,
        .description = "Point marker for the next series. Types: `o`/`circle`, `plus`, `square`, `filledcircle`, `filledsquare`, `nomarker`.",
    },
    .{
        .tags = &.{ .red, .green, .blue, .black, .orange, .ccllc_blue, .ccllc_gray, .ccllc_maroon, .ccllc_green, .ccllc_yellow },
        .signature = "red [* | cycle]",
        .description = "Named line color for the next series.",
    },
    .{ .tags = &.{.hex_color}, .signature = "#RRGGBB [* | cycle]", .description = "Hex line color for the next series." },
    .{ .tags = &.{.rgb}, .signature = "rgb <r> <g> <b> [* | cycle]", .description = "RGB line color for the next series. Components are 0-255." },
    .{ .tags = &.{.grid}, .signature = "grid", .description = "Show grid lines." },
    .{ .tags = &.{.bin_size}, .signature = "binsize [*] <width>", .description = "Histogram bin width. Without it, bins are as wide as the smallest gap between x values." },

    // Margins and annotations.
    .{ .tags = &.{.lmargin}, .signature = "lmargin <size>", .description = "Left margin, in character widths." },
    .{ .tags = &.{.rmargin}, .signature = "rmargin <size>", .description = "Right margin, in character widths." },
    .{
        .tags = &.{.text},
        .signature = "text \"<label>\" <x> <y> [anchor]",
        .description = "Place a text annotation at `<x> <y>`. The string may come before or after the coordinates. Coordinates may be dates/times on a time axis. Optional anchor: `c n s e w ne nw se sw` (`l`/`r` = `w`/`e`).",
    },
    .{
        .tags = &.{.anchor},
        // `s`, `w` and `l` are also commands, so they have other tokens.
        .words = &.{ "c", "n", "s", "e", "w", "ne", "nw", "se", "sw", "l", "r" },
        .signature = "c | n | s | e | w | ne | nw | se | sw | l | r",
        .description = "Which point of the text sits on the coordinate. `l`/`r` are aliases for `w`/`e`. At most one per `text`.",
    },
    .{ .tags = &.{.arrow}, .signature = "arrow <x1> <y1> <x2> <y2>", .description = "Draw an arrow from `(x1, y1)` to `(x2, y2)`." },
    .{ .tags = &.{.xhighlight}, .signature = "xhighlight <x1> <x2> [color]", .description = "Shade a full-height background band between `x1` and `x2`. Bounds may be dates/times. Color defaults to light gray." },
    .{ .tags = &.{.yhighlight}, .signature = "yhighlight <y1> <y2> [color]", .description = "Shade a full-width background band between `y1` and `y2`. Color defaults to light gray." },

    // Other.
    .{ .tags = &.{.ignore}, .signature = "ignore [* | cycle] <expression>", .description = "Skip points where the RPN expression is true, e.g. `ignore $2 0 <`. Columns are `$1`, `$2`, ..., header names in quotes, or the series' own `$x` and `$y`. Operators: `+ - * / < > <= >= = != and or`." },
    .{ .tags = &.{.pound}, .signature = "<value>#N", .description = "Repeat the preceding value N times." },
    .{ .tags = &.{.string_arg}, .signature = "sargN | (sargN \"<default>\")", .description = "String argument N from the command line (`mplot -s <value>`). In parentheses, gives a default used when the argument is missing." },
    .{ .tags = &.{.asterisk}, .signature = "<values> *", .description = "Array modifier: repeat the last value for all remaining series. Exempts the array from the equal-length check." },
    .{ .tags = &.{.cycle}, .signature = "<values> cycle", .description = "Array modifier: wrap around, so series i uses value `i % length`. Exempts the array from the equal-length check." },
    .{ .tags = &.{.eps}, .signature = "postscript eps", .description = "The PostScript output type. Comes after `postscript` or `ps`." },
    .{ .tags = &.{.auto}, .signature = "auto", .description = "Automatic bound of a range, like `*`, e.g. `xr 0 auto`." },
    .{ .tags = &.{.to}, .signature = "<low> to <high>", .description = "Separates the bounds of a range, e.g. `yr 0 to 10`." },
    .{ .tags = &.{.@"and"}, .signature = "<a> <b> and", .description = "True if both values of an expression are true." },
    .{ .tags = &.{.@"or"}, .signature = "<a> <b> or", .description = "True if at least one of two values of an expression is true." },
};

/// In the order completions are listed.
pub const all: [entries.len]Doc = blk: {
    @setEvalBranchQuota(100_000);
    var docs: [entries.len]Doc = undefined;
    for (entries, &docs) |entry, *doc| {
        const words = entry.words orelse wordsOf(entry.tags);
        var markdown: []const u8 = "```mplot\n" ++ entry.signature ++ "\n```\n\n" ++ entry.description;
        for (words, 0..) |word, i| {
            if (words.len > 1) markdown = markdown ++ (if (i == 0) "\n\nAliases: `" else ", `") ++ word ++ "`";
        }
        doc.* = .{ .words = words, .kind = kindOf(words), .signature = entry.signature, .markdown = markdown };
    }
    break :blk docs;
};

fn wordsOf(comptime tags: []const Tag) []const []const u8 {
    var words: []const []const u8 = &.{};
    for (tags) |tag| {
        for (keywords.groups) |group| {
            if (group.tag == tag) words = words ++ group.words;
        }
    }
    return words;
}

/// The kind of the last word, since `,` is not in the keyword table. Texts without words belong to symbols.
fn kindOf(comptime words: []const []const u8) Kind {
    if (words.len == 0) return .hidden;
    const word = words[words.len - 1];
    for (keywords.groups) |group| {
        for (group.words) |candidate| {
            if (std.mem.eql(u8, candidate, word)) return switch (group.tag) {
                .anchor => .hidden,
                else => switch (group.kind) {
                    .command => .command,
                    .option => .option,
                    .color => .color,
                },
            };
        }
    }
    @compileError("docs.zig describes '" ++ word ++ "', which is not in keywords.zig");
}

const by_tag = blk: {
    @setEvalBranchQuota(100_000);
    var table: std.EnumArray(Tag, ?u8) = .initFill(null);
    for (entries, 0..) |entry, i| {
        for (entry.tags) |tag| {
            if (table.get(tag) != null) @compileError("docs.zig has two texts for ." ++ @tagName(tag));
            table.set(tag, i);
        }
    }
    for (keywords.groups) |group| {
        if (table.get(group.tag) == null) @compileError("'" ++ group.words[0] ++ "' is in keywords.zig, but has no text in docs.zig");
    }
    break :blk table;
};

pub fn forTag(tag: Tag) ?*const Doc {
    return &all[by_tag.get(tag) orelse return null];
}

test "completions and the keyword table list the same words in the same order" {
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(std.testing.allocator);
    for (all) |doc| {
        if (doc.kind == .hidden) continue;
        for (doc.words) |word| {
            if (!std.mem.eql(u8, word, ",")) try words.append(std.testing.allocator, word);
        }
    }
    var i: usize = 0;
    for (keywords.groups) |group| {
        if (group.tag == .anchor) continue;
        for (group.words) |word| {
            try std.testing.expect(i < words.items.len);
            try std.testing.expectEqualStrings(word, words.items[i]);
            i += 1;
        }
    }
    try std.testing.expectEqual(words.items.len, i);
}

test forTag {
    try std.testing.expectEqualStrings(
        "```mplot\nct \"<title>\"\n```\n\nChart title.\n\nAliases: `ct`, `charttitle`, `title`, `t`",
        forTag(.title).?.markdown,
    );
    try std.testing.expectEqualStrings("```mplot\nsvg\n```\n\nWrite an SVG file instead of a PNG file.", forTag(.svg).?.markdown);
    try std.testing.expectEqual(Kind.option, forTag(.comma_word).?.kind);
    try std.testing.expectEqual(Kind.color, forTag(.ccllc_blue).?.kind);
    try std.testing.expectEqual(Kind.command, forTag(.file).?.kind);
    try std.testing.expectEqual(Kind.hidden, forTag(.anchor).?.kind);
    try std.testing.expectEqual(null, forTag(.string));
}
