//! Every word of the mplot language: which token it is, and how editors should show it.
//! The lexer matches these words, and `mplot keywords` and the language server list them.
const std = @import("std");

pub const Tag = enum(u8) {
    // Values and symbols.
    string,
    int,
    float,
    day,
    time,
    hex_color,
    /// `sarg1`, a string from the command line.
    string_arg,
    inline_data,
    /// `$2`
    column,
    /// `$x`
    column_x,
    /// `$y`
    column_y,
    /// `\name`
    identifier,
    lparen,
    rparen,
    comma,
    colon,
    asterisk,
    slash,
    plus,
    minus,
    pound,
    less,
    greater,
    less_equal,
    greater_equal,
    equal,
    not_equal,
    plot_separator,
    /// Text that is no token. The lexer has reported it.
    invalid,
    eof,

    // Data sources and series.
    file,
    command,
    separator,
    comma_word,
    tab,
    whitespace,
    series,
    skip,
    xcol,
    ycol,
    xexp,
    yexp,
    color_data,
    // Labels.
    title,
    xlabel,
    x2label,
    ylabel,
    y2label,
    labels,
    // Figure.
    width,
    height,
    output,
    font,
    font_size,
    dpi,
    svg,
    postscript,
    eps,
    // Axes.
    time_axis,
    time_format,
    iso_date,
    xformat,
    yformat,
    xrange,
    yrange,
    x2range,
    y2range,
    xmin,
    xmax,
    ymin,
    ymax,
    y1_side,
    y2_side,
    xstep,
    // Tics.
    xtics,
    ytics,
    x2tics,
    y2tics,
    xtic_add,
    ytic_add,
    x2tic_add,
    y2tic_add,
    xtic_labels,
    ytic_labels,
    x2tic_labels,
    y2tic_labels,
    tics_out,
    // Legend.
    legend,
    no_legend,
    legend_top,
    legend_right,
    legend_upper_right,
    legend_upper_left,
    legend_bottom_right,
    legend_bottom_left,
    legend_above_right,
    legend_cols,
    legend_rows,
    // Style.
    point,
    line,
    hist,
    fstep,
    line_width,
    dashed,
    solid,
    dash_type,
    marker,
    circle,
    plus_marker,
    square,
    filled_circle,
    filled_square,
    no_marker,
    red,
    green,
    blue,
    black,
    orange,
    ccllc_blue,
    ccllc_gray,
    ccllc_maroon,
    ccllc_green,
    ccllc_yellow,
    rgb,
    grid,
    bin_size,
    // Margins and annotations.
    lmargin,
    rmargin,
    text,
    /// Anchor words that are nothing else. `s`, `w` and `l` are also commands and have those tags.
    anchor,
    arrow,
    xhighlight,
    yhighlight,
    // Other.
    ignore,
    gnuplot,
    cycle,
    auto,
    to,
    @"and",
    @"or",
};

pub const Kind = enum { command, option, color };

pub const Group = struct { tag: Tag, kind: Kind, words: []const []const u8 };

/// Words with the same meaning, in the order they are listed for editors.
pub const groups = [_]Group{
    .{ .tag = .file, .kind = .command, .words = &.{ "f", "file" } },
    // The lexer matches a whole data block, not these words.
    .{ .tag = .inline_data, .kind = .command, .words = &.{ "start", "DATA" } },
    .{ .tag = .command, .kind = .command, .words = &.{ "cmd", "command" } },
    .{ .tag = .separator, .kind = .command, .words = &.{ "sep", "separator" } },
    .{ .tag = .comma_word, .kind = .option, .words = &.{ "comma", "csv", "CSV" } },
    .{ .tag = .tab, .kind = .option, .words = &.{"tab"} },
    .{ .tag = .whitespace, .kind = .option, .words = &.{ "ws", "whitespace" } },
    .{ .tag = .series, .kind = .command, .words = &.{ "s", "series" } },
    .{ .tag = .skip, .kind = .command, .words = &.{"skip"} },
    .{ .tag = .xcol, .kind = .command, .words = &.{ "x", "xcol" } },
    .{ .tag = .ycol, .kind = .command, .words = &.{ "y", "ycol" } },
    .{ .tag = .xexp, .kind = .command, .words = &.{"xexp"} },
    .{ .tag = .yexp, .kind = .command, .words = &.{"yexp"} },
    .{ .tag = .color_data, .kind = .command, .words = &.{"colordata"} },

    .{ .tag = .title, .kind = .command, .words = &.{ "ct", "charttitle", "title", "t" } },
    .{ .tag = .xlabel, .kind = .command, .words = &.{ "xl", "xlabel", "xt", "xtitle" } },
    .{ .tag = .x2label, .kind = .command, .words = &.{ "xl2", "x2l", "xlabel2", "x2label" } },
    .{ .tag = .ylabel, .kind = .command, .words = &.{ "yl", "ylabel", "yt", "ytitle" } },
    .{ .tag = .y2label, .kind = .command, .words = &.{ "yl2", "y2l", "ylabel2", "y2label" } },
    .{ .tag = .labels, .kind = .command, .words = &.{ "l", "labels" } },

    .{ .tag = .width, .kind = .command, .words = &.{ "w", "width" } },
    .{ .tag = .height, .kind = .command, .words = &.{ "h", "height" } },
    .{ .tag = .output, .kind = .command, .words = &.{ "out", "output" } },
    .{ .tag = .font, .kind = .command, .words = &.{ "font", "fo" } },
    .{ .tag = .font_size, .kind = .command, .words = &.{ "fs", "fontSize" } },
    .{ .tag = .dpi, .kind = .command, .words = &.{ "dpi", "d" } },
    .{ .tag = .svg, .kind = .command, .words = &.{"svg"} },
    .{ .tag = .postscript, .kind = .command, .words = &.{ "postscript", "ps" } },

    .{ .tag = .time_axis, .kind = .command, .words = &.{"time"} },
    .{ .tag = .time_format, .kind = .command, .words = &.{ "tf", "timeformat" } },
    .{ .tag = .iso_date, .kind = .command, .words = &.{"isodate"} },
    .{ .tag = .xformat, .kind = .command, .words = &.{ "xf", "xticformat", "xformat" } },
    .{ .tag = .yformat, .kind = .command, .words = &.{ "yf", "yticformat", "yformat" } },
    .{ .tag = .xrange, .kind = .command, .words = &.{ "xr", "xrange", "xlim", "xlimit" } },
    .{ .tag = .yrange, .kind = .command, .words = &.{ "yr", "yrange", "ylim", "ylimit" } },
    .{ .tag = .x2range, .kind = .command, .words = &.{ "xr2", "xrange2", "xlim2", "xlimit2", "x2r", "x2range", "x2lim", "x2limit" } },
    .{ .tag = .y2range, .kind = .command, .words = &.{ "yr2", "yrange2", "ylim2", "ylimit2", "y2r", "y2range", "y2lim", "y2limit" } },
    .{ .tag = .xmin, .kind = .command, .words = &.{ "xmin", "xlow" } },
    .{ .tag = .xmax, .kind = .command, .words = &.{ "xmax", "xhigh" } },
    .{ .tag = .ymin, .kind = .command, .words = &.{ "ymin", "ylow" } },
    .{ .tag = .ymax, .kind = .command, .words = &.{ "ymax", "yhigh" } },
    .{ .tag = .y1_side, .kind = .option, .words = &.{"y1"} },
    .{ .tag = .y2_side, .kind = .option, .words = &.{"y2"} },
    .{ .tag = .xstep, .kind = .command, .words = &.{ "xstep", "xstepwidth" } },

    .{ .tag = .xtics, .kind = .command, .words = &.{"xtics"} },
    .{ .tag = .ytics, .kind = .command, .words = &.{"ytics"} },
    .{ .tag = .x2tics, .kind = .command, .words = &.{ "x2tics", "xtics2" } },
    .{ .tag = .y2tics, .kind = .command, .words = &.{ "y2tics", "ytics2" } },
    .{ .tag = .xtic_add, .kind = .command, .words = &.{ "xticadd", "xtickadd", "addxtic", "addxtick" } },
    .{ .tag = .ytic_add, .kind = .command, .words = &.{ "yticadd", "ytickadd", "addytic", "addytick" } },
    .{ .tag = .x2tic_add, .kind = .command, .words = &.{ "xticadd2", "xtickadd2", "addxtic2", "addxtick2" } },
    .{ .tag = .y2tic_add, .kind = .command, .words = &.{ "yticadd2", "ytickadd2", "addytic2", "addytick2" } },
    .{ .tag = .xtic_labels, .kind = .command, .words = &.{"xticlabels"} },
    .{ .tag = .ytic_labels, .kind = .command, .words = &.{"yticlabels"} },
    .{ .tag = .x2tic_labels, .kind = .command, .words = &.{"x2ticlabels"} },
    .{ .tag = .y2tic_labels, .kind = .command, .words = &.{"y2ticlabels"} },
    .{ .tag = .tics_out, .kind = .command, .words = &.{ "ticsout", "outtics", "ticksout", "outticks" } },

    .{ .tag = .legend, .kind = .command, .words = &.{ "key", "legend" } },
    .{ .tag = .no_legend, .kind = .command, .words = &.{ "nokey", "nolegend" } },
    .{ .tag = .legend_top, .kind = .option, .words = &.{ "top", "above" } },
    .{ .tag = .legend_right, .kind = .option, .words = &.{"right"} },
    .{ .tag = .legend_upper_right, .kind = .option, .words = &.{ "ur", "upperright" } },
    .{ .tag = .legend_upper_left, .kind = .option, .words = &.{ "ul", "upperleft" } },
    .{ .tag = .legend_bottom_right, .kind = .option, .words = &.{ "br", "bottomright" } },
    .{ .tag = .legend_bottom_left, .kind = .option, .words = &.{ "bl", "bottomleft" } },
    .{ .tag = .legend_above_right, .kind = .option, .words = &.{"aboveright"} },
    .{ .tag = .legend_cols, .kind = .command, .words = &.{ "legendcols", "keycols", "cols", "numcols", "maxcols" } },
    .{ .tag = .legend_rows, .kind = .command, .words = &.{ "legendrows", "keyrows", "rows", "numrows", "maxrows" } },

    .{ .tag = .point, .kind = .option, .words = &.{ "point", "scatter", "xy" } },
    .{ .tag = .line, .kind = .option, .words = &.{ "line", "lines" } },
    .{ .tag = .hist, .kind = .option, .words = &.{ "hist", "histogram" } },
    .{ .tag = .fstep, .kind = .option, .words = &.{"fstep"} },
    .{ .tag = .line_width, .kind = .command, .words = &.{ "lw", "linewidth", "lt", "linethickness" } },
    .{ .tag = .dashed, .kind = .option, .words = &.{ "dashed", "dash" } },
    .{ .tag = .solid, .kind = .option, .words = &.{ "nodash", "solid" } },
    .{ .tag = .dash_type, .kind = .command, .words = &.{ "dashtype", "dt" } },
    .{ .tag = .marker, .kind = .option, .words = &.{ "marker", "m" } },
    .{ .tag = .circle, .kind = .option, .words = &.{ "o", "circle" } },
    .{ .tag = .plus_marker, .kind = .option, .words = &.{"plus"} },
    .{ .tag = .square, .kind = .option, .words = &.{"square"} },
    .{ .tag = .filled_circle, .kind = .option, .words = &.{ "filledcircle", "fcircle", "fillcircle", "filled" } },
    .{ .tag = .filled_square, .kind = .option, .words = &.{ "filledsquare", "fsquare", "fillsquare" } },
    .{ .tag = .no_marker, .kind = .option, .words = &.{ "nomarker", "nomark" } },
    .{ .tag = .red, .kind = .color, .words = &.{"red"} },
    .{ .tag = .green, .kind = .color, .words = &.{"green"} },
    .{ .tag = .blue, .kind = .color, .words = &.{"blue"} },
    .{ .tag = .black, .kind = .color, .words = &.{"black"} },
    .{ .tag = .orange, .kind = .color, .words = &.{"orange"} },
    .{ .tag = .ccllc_blue, .kind = .color, .words = &.{ "ccblue", "ccllcblue" } },
    .{ .tag = .ccllc_gray, .kind = .color, .words = &.{ "ccgray", "ccllcgray" } },
    .{ .tag = .ccllc_maroon, .kind = .color, .words = &.{ "ccmaroon", "ccllcmaroon" } },
    .{ .tag = .ccllc_green, .kind = .color, .words = &.{ "ccgreen", "ccllcgreen" } },
    .{ .tag = .ccllc_yellow, .kind = .color, .words = &.{ "ccyellow", "ccllcyellow" } },
    .{ .tag = .rgb, .kind = .command, .words = &.{ "rgb", "RGB" } },
    .{ .tag = .grid, .kind = .command, .words = &.{ "grid", "g" } },
    .{ .tag = .bin_size, .kind = .command, .words = &.{ "binsize", "bs", "binwidth", "barwidth", "boxwidth" } },

    .{ .tag = .lmargin, .kind = .command, .words = &.{ "lmargin", "lm" } },
    .{ .tag = .rmargin, .kind = .command, .words = &.{ "rmargin", "rm" } },
    .{ .tag = .text, .kind = .command, .words = &.{ "text", "note", "annotation" } },
    .{ .tag = .anchor, .kind = .option, .words = &.{ "c", "n", "e", "ne", "nw", "se", "sw", "r" } },
    .{ .tag = .arrow, .kind = .command, .words = &.{"arrow"} },
    .{ .tag = .xhighlight, .kind = .command, .words = &.{ "xhighlight", "highlightx", "xrect", "rectx" } },
    .{ .tag = .yhighlight, .kind = .command, .words = &.{ "yhighlight", "highlighty", "yrect", "recty" } },

    .{ .tag = .ignore, .kind = .command, .words = &.{"ignore"} },
    .{ .tag = .cycle, .kind = .option, .words = &.{"cycle"} },
    .{ .tag = .eps, .kind = .option, .words = &.{"eps"} },
    .{ .tag = .auto, .kind = .option, .words = &.{"auto"} },
    .{ .tag = .to, .kind = .option, .words = &.{"to"} },
    .{ .tag = .@"and", .kind = .option, .words = &.{"and"} },
    .{ .tag = .@"or", .kind = .option, .words = &.{"or"} },
};

/// Recognized so it can be reported as unsupported, and not listed for editors.
const unlisted = [_]Group{
    .{ .tag = .gnuplot, .kind = .command, .words = &.{"gnuplot"} },
};

pub const Word = struct { text: []const u8, tag: Tag };

/// Words the lexer matches, grouped by first letter with longer words first.
const words = blk: {
    @setEvalBranchQuota(200_000);
    var list: [512]Word = undefined;
    var n: usize = 0;
    for (groups ++ unlisted) |group| {
        if (group.tag == .inline_data) continue;
        for (group.words) |text| {
            var i = n;
            while (i > 0 and before(text, list[i - 1].text)) : (i -= 1) list[i] = list[i - 1];
            list[i] = .{ .text = text, .tag = group.tag };
            n += 1;
        }
    }
    break :blk list[0..n].*;
};

fn before(a: []const u8, b: []const u8) bool {
    if (a[0] != b[0]) return a[0] < b[0];
    return a.len > b.len;
}

/// `words[first[c]..first[c + 1]]` start with the letter `c`.
const first = blk: {
    @setEvalBranchQuota(200_000);
    var table: [129]u16 = undefined;
    var i: u16 = 0;
    for (0..128) |c| {
        while (i < words.len and words[i].text[0] < c) i += 1;
        table[c] = i;
    }
    table[128] = words.len;
    break :blk table;
};

/// The longest word that `text` starts with. Words do not need a separator between them.
pub fn longestPrefix(text: []const u8) ?Word {
    if (text.len == 0 or text[0] >= 128) return null;
    for (words[first[text[0]]..first[text[0] + 1]]) |word| {
        if (std.mem.startsWith(u8, text, word.text)) return word;
    }
    return null;
}

/// The token for a complete word.
pub fn lookup(text: []const u8) ?Tag {
    const word = longestPrefix(text) orelse return null;
    return if (word.text.len == text.len) word.tag else null;
}

/// True if an element of a plot can start with this token. `*` and `cycle` can too, but only before a marker type.
pub fn startsElement(tag: Tag) bool {
    return switch (tag) {
        .string, .int, .float, .day, .time, .string_arg, .column, .column_x, .column_y, .identifier => false,
        .lparen, .rparen, .colon, .asterisk, .slash, .plus, .minus, .pound => false,
        .less, .greater, .less_equal, .greater_equal, .equal, .not_equal => false,
        .plot_separator, .invalid, .eof => false,
        .eps, .anchor, .cycle, .auto, .to, .@"and", .@"or" => false,
        else => true,
    };
}

pub fn isMarkerType(tag: Tag) bool {
    return switch (tag) {
        .circle, .plus_marker, .square, .filled_circle, .filled_square, .no_marker => true,
        else => false,
    };
}

/// One `KIND<tab>KEYWORD` line per word, for editor syntax files.
pub fn write(w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (groups) |group| {
        for (group.words) |word| try w.print("{t}\t{s}\n", .{ group.kind, word });
    }
}

test longestPrefix {
    try std.testing.expectEqual(Tag.line_width, longestPrefix("lw2red").?.tag);
    try std.testing.expectEqualStrings("xl2", longestPrefix("xl2").?.text);
    try std.testing.expectEqualStrings("x2l", longestPrefix("x2la").?.text);
    try std.testing.expectEqualStrings("x", longestPrefix("x2").?.text);
    try std.testing.expectEqual(null, longestPrefix("qqq"));
    try std.testing.expectEqual(null, longestPrefix(""));
    try std.testing.expectEqual(null, longestPrefix("\xff"));
    try std.testing.expectEqual(Tag.ylabel, lookup("yt").?);
    try std.testing.expectEqual(null, lookup("ytx"));
}

test "every word is found and appears once" {
    for (groups, 0..) |group, g| {
        if (group.tag == .inline_data) continue;
        for (group.words) |word| {
            try std.testing.expectEqual(group.tag, lookup(word).?);
            for (groups[g + 1 ..]) |other| for (other.words) |w| {
                try std.testing.expect(!std.mem.eql(u8, w, word));
            };
        }
    }
}
