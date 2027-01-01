//! What one plot in an .mplot file says, after parsing and before any data is read.
const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const Rational = @import("rational.zig").Rational;

pub const Mode = enum { normal, cycle, repeat };

/// An mplot array: a per-series setting indexed by series number. See docs/doc.md.
pub fn SeriesArray(comptime T: type) type {
    return struct {
        const Self = @This();

        name: []const u8,
        /// Used, in repeat mode, until the script sets something.
        default: T,
        items: std.ArrayList(T) = .empty,
        set_mode: Mode = .normal,
        use_default: bool = true,

        pub fn init(name: []const u8, default: T) Self {
            return .{ .name = name, .default = default };
        }
        pub fn add(self: *Self, gpa: Allocator, item: T) Allocator.Error!void {
            self.use_default = false;
            try self.items.append(gpa, item);
        }
        pub fn mode(self: *const Self) Mode {
            return if (self.use_default) .repeat else self.set_mode;
        }
        /// Number of items the script set. Zero when the default is in use.
        pub fn len(self: *const Self) usize {
            return self.items.items.len;
        }
        pub fn at(self: *const Self, index: usize) error{EmptyArray}!T {
            if (self.use_default) return self.default;
            const items = self.items.items;
            if (items.len == 0) return error.EmptyArray;
            return switch (self.set_mode) {
                .cycle => items[index % items.len],
                .repeat => items[@min(index, items.len - 1)],
                .normal => if (index < items.len) items[index] else error.EmptyArray,
            };
        }
    };
}

pub const OutputType = enum {
    png,
    svg,
    eps,

    pub fn extension(t: OutputType) []const u8 {
        return switch (t) {
            .png => ".png",
            .svg => ".svg",
            .eps => ".eps",
        };
    }
};

pub const ExprOp = enum { add, sub, mul, div, lt, gt, le, ge, eq, ne, @"and", @"or" };

/// One item of an RPN expression.
pub const ExprToken = union(enum) {
    number: f64,
    /// 1-based column, `$2`.
    column: u32,
    /// Column by header name, `"flow"`.
    named_column: []const u8,
    /// `$x` and `$y`: the series' own x and y column.
    x,
    y,
    op: ExprOp,
};

pub const ColumnSelector = union(enum) {
    /// 1-based.
    index: u32,
    name: []const u8,
    expr: []const ExprToken,
};

pub const DataSource = union(enum) {
    /// Path exactly as written. Resolved against the directory of the .mplot file when read.
    file: []const u8,
    inline_data: Inline,
    /// Program and arguments. Run directly, without a shell.
    command: Command,

    pub const Inline = struct { text: []const u8, id: u32 };
    pub const Command = struct { argv: []const []const u8, id: u32 };
};

pub const Separator = union(enum) { auto, comma, tab, whitespace, characters: []const u8 };

pub const Marker = enum { none, circle, filled_circle, square, filled_square, plus };
pub const Style = enum { scatter, line, boxes, fstep };
pub const Dash = union(enum) { solid, dashed, pattern: []const u8 };
pub const YAxis = enum { left, right };

/// Seconds since 1970-01-01T00:00:00, without a time zone.
pub const Seconds = i64;

pub const Coordinate = union(enum) {
    number: Rational,
    time: Seconds,

    pub fn toFloat(c: Coordinate) f64 {
        return switch (c) {
            .number => |r| r.toFloat(),
            .time => |t| @floatFromInt(t),
        };
    }
};

/// Null bounds are automatic.
pub const Range = struct { min: ?Coordinate = null, max: ?Coordinate = null };

pub const ExtraTic = struct { at: Rational, label: ?[]const u8 };

pub const Axis = struct {
    label: ?[]const u8 = null,
    range: Range = .{},
    tic_min: ?Rational = null,
    tic_step: ?Rational = null,
    tic_max: ?Rational = null,
    tic_labels: SeriesArray([]const u8),
    extra_tics: std.ArrayList(ExtraTic) = .empty,
    /// As written. x may be a letter date format or a strftime format, y a printf format.
    format: ?[]const u8 = null,
};

pub const Anchor = enum { c, n, s, e, w, ne, nw, se, sw };
pub const TextLabel = struct { text: []const u8, x: Coordinate, y: Coordinate, anchor: ?Anchor };
pub const Arrow = struct { x1: Rational, y1: Rational, x2: Rational, y2: Rational };
pub const Highlight = struct {
    axis: enum { x, y },
    low: Coordinate,
    high: Coordinate,
    color: geom.Color = .{ .r = 0xD3, .g = 0xD3, .b = 0xD3 },
};

pub const LegendPosition = enum { default, top, right, upper_right, upper_left, bottom_right, bottom_left, above_right };

pub const Plot = struct {
    /// Directory of the .mplot file. Null when the script came from stdin.
    base_dir: ?[]const u8 = null,

    xcols: SeriesArray(ColumnSelector) = .init("X col specifier", .{ .index = 1 }),
    ycols: SeriesArray(ColumnSelector) = .init("Y col specifier", .{ .index = 2 }),
    names: SeriesArray([]const u8) = .init("Series name", "Series"),
    sources: SeriesArray(DataSource) = .init("File path", .{ .file = "data.tsv" }),
    markers: SeriesArray(Marker) = .init("Marker", .circle),
    skips: SeriesArray(u32) = .init("Skip", 0),
    colors: SeriesArray(geom.Color) = .init("Line color", .black),
    line_widths: SeriesArray(u32) = .init("Line width", 4),
    styles: SeriesArray(Style) = .init("Series style", .scatter),
    separators: SeriesArray(Separator) = .init("Separator", .auto),
    /// Points where the expression is true are left out.
    ignores: SeriesArray(?[]const ExprToken) = .init("Ignore expression", null),
    dashes: SeriesArray(Dash) = .init("Dash type", .solid),
    y_sides: SeriesArray(YAxis) = .init("Y axis side (left/right)", .left),
    bin_sizes: SeriesArray(Rational) = .init("Bin size", .fromInt(1)),

    title: ?[]const u8 = null,
    x: Axis = .{ .tic_labels = .init("X Tic Labels", "") },
    y: Axis = .{ .tic_labels = .init("Y Tic Labels", "") },
    x2: Axis = .{ .tic_labels = .init("X2 Tic Labels", "") },
    y2: Axis = .{ .tic_labels = .init("Y2 Tic Labels", "") },
    tics_out: bool = false,
    grid: bool = false,

    /// The x axis is a time axis.
    time_axis: bool = false,
    /// Format of times in the data, as written. Null is "%Y-%m-%d %H:%M".
    time_format: ?[]const u8 = null,

    /// Inches.
    width: Rational = .fromInt(6),
    height: Rational = .fromInt(4),
    dpi: u32 = 384,
    font_name: ?[]const u8 = null,
    /// Points.
    font_size: u32 = 10,
    output_type: OutputType = .png,
    output_file: ?[]const u8 = null,

    /// Null shows the legend only when there is more than one series.
    legend: ?bool = null,
    legend_position: LegendPosition = .default,
    legend_cols: ?u32 = null,
    legend_rows: ?u32 = null,

    /// In character widths.
    lmargin: ?Rational = null,
    rmargin: ?Rational = null,

    text_labels: std.ArrayList(TextLabel) = .empty,
    arrows: std.ArrayList(Arrow) = .empty,
    highlights: std.ArrayList(Highlight) = .empty,

    /// Complete lines for stderr, "Warning: ...".
    warnings: std.ArrayList([]const u8) = .empty,
};

/// One series with every array already indexed. Made by `resolveSeries` in resolve.zig.
pub const Series = struct {
    x: ColumnSelector,
    y: ColumnSelector,
    name: []const u8,
    source: DataSource,
    marker: Marker,
    skip: u32,
    color: geom.Color,
    /// In 1/384 inch.
    line_width: u32,
    style: Style,
    separator: Separator,
    ignore: ?[]const ExprToken,
    dash: Dash,
    y_side: YAxis,
    /// Width of histogram boxes in x units. Null when the script does not set it.
    bin_size: ?Rational,
};
