//! Places everything on the page: turns a plot, its series and their data into a display list.
//! All distances follow the font size, and the font size follows dpi, so dpi changes only the pixel count. In png, lines
//! and markers have a least size in pixels, below which they would be hard to see.
const std = @import("std");
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const spec = @import("spec.zig");
const diag = @import("diag.zig");
const font = @import("font.zig");
const text = @import("text.zig");
const data = @import("data.zig");
const time_format = @import("time_format.zig");
const axes = @import("axis.zig");
const crew = @import("crew.zig");
const legends = @import("legend.zig");
const draw_series = @import("layout_series.zig");
const kernels = @import("kernels/layout.zig");
const hot = @import("kernels.zig");
const Type = @import("layout_text.zig").Type;
const Rational = @import("rational.zig").Rational;
const Allocator = std.mem.Allocator;
const Axis = axes.Axis;

/// Largest side of an image, in pixels, and area of a png.
const max_side = 65000;
const max_area = 1 << 28;
/// Line widths are in this part of an inch.
const units_per_inch = 384;
/// Dots per inch of eps, which has no pixels. They only set the scale of the coordinates, and large pages have fewer.
const eps_dpi = .{ .most = units_per_inch, .least = 72 };

const grid_color: geom.Color = .{ .r = 0xB4, .g = 0xB4, .b = 0xB4 };
const legend_border: geom.Color = .{ .r = 0xB4, .g = 0xB4, .b = 0xB4 };

// Distances in units of the font size.
const edge_pad = 0.6;
const tic_length = 0.5;
const label_gap = 0.45;
/// Above and below the plot. Enough to clear the y label at the corner.
const label_gap_x = 0.65;
const title_gap = 0.6;
const axis_title_gap = 0.55;

pub fn build(gpa: Allocator, io: std.Io, plot: *const spec.Plot, series: []const spec.Series, all_data: []const data.SeriesData, f: *const font.Font) diag.Error!scene.Scene {
    var b = try Builder.init(gpa, io, plot, series[0..@min(series.len, all_data.len)], all_data, f);
    try b.readData();
    try b.prepareText();
    try b.arrange();
    try b.emit();
    return b.out;
}

/// One of the four axes, as far as it is known.
const Slot = struct {
    input: axes.Input,
    /// Has a range of its own, from its series or its settings. Otherwise it follows the opposite axis.
    independent: bool,
    /// Has tics of its own, rather than repeating those of the opposite axis.
    own_tics: bool,
    axis: Axis = .{ .lo = 0, .hi = 1 },
};

/// Some of the points of a series.
const Part = struct { series: u32, number: u32 };

/// Finds the extent of every part.
const Extents = struct {
    b: *const Builder,
    /// Limits of the second extent.
    x_from: f64,
    x_to: f64,
    /// Of all points, and of what shows within the limits.
    found: [][2]kernels.Extent,

    fn find(e: *const Extents, i: usize) void {
        const part = e.b.parts[i];
        const d = e.b.data[part.series];
        const from = @as(usize, part.number) * draw_series.part_len;
        const n = @min(draw_series.part_len, @min(d.xs.len, d.ys.len) - from);
        const all = &e.found[i][0];
        const visible = &e.found[i][1];
        hot.get().extent(d.xs.ptr + from, d.ys.ptr + from, n, -std.math.inf(f64), std.math.inf(f64), all);
        visible.* = all.*;
        if (!all.empty() and (all.x_min < e.x_from or all.x_max > e.x_to)) {
            hot.get().extent(d.xs.ptr + from, d.ys.ptr + from, n, e.x_from, e.x_to, visible);
        }
        const style = e.b.series[part.series].style;
        if (style == .line or style == .fstep) {
            for ([_]f64{ e.x_from, e.x_to }) |x| if (std.math.isFinite(x)) {
                // The segment that leads here from the part before, and then the others, unless they are all on one side.
                if (from > 0) draw_series.extentAt(d.xs[from - 1 ..][0..2], d.ys[from - 1 ..][0..2], style == .fstep, x, visible);
                if (all.x_min < x and all.x_max >= x) draw_series.extentAt(d.xs[from..][0..n], d.ys[from..][0..n], style == .fstep, x, visible);
            };
        }
    }
};

const Margins = struct { left: f32, right: f32, top: f32, bottom: f32 };

const Builder = struct {
    gpa: Allocator,
    io: std.Io,
    plot: *const spec.Plot,
    series: []const spec.Series,
    data: []const data.SeriesData,
    t: Type,
    out: scene.Scene,
    width: f32,
    height: f32,
    /// 1/384 inch in pixels.
    unit: f32,
    /// Width of the frame, tics and thin borders. At least a pixel in png.
    hairline: f32,
    /// What counts as a pixel for least sizes. In svg and eps, sizes do not depend on dpi, so it is `unit`.
    pixel: f32,
    looks: []draw_series.Look = &.{},
    /// The points of all series in parts, for threads.
    parts: []const Part = &.{},
    /// Threads that help with long series.
    helpers: usize = 0,
    /// Of all points, per series.
    extents: []kernels.Extent = &.{},
    box_widths: []f64 = &.{},
    x: Slot = undefined,
    x2: Slot = undefined,
    y: Slot = undefined,
    y2: Slot = undefined,
    rect: geom.Rect = undefined,

    title: ?text.Layout = null,
    x_title: ?text.Layout = null,
    x2_title: ?text.Layout = null,
    y_title: ?text.Layout = null,
    y2_title: ?text.Layout = null,
    /// Legend beside or above the plot.
    outer_legend: ?legends.Legend = null,

    fn init(gpa: Allocator, io: std.Io, plot: *const spec.Plot, series: []const spec.Series, all_data: []const data.SeriesData, f: *const font.Font) diag.Error!Builder {
        const size = try imageSize(gpa, plot);
        const w: f32 = @floatFromInt(size.width);
        const h: f32 = @floatFromInt(size.height);
        const dpi: f32 = @floatFromInt(size.dpi);
        const unit = dpi / units_per_inch;
        const pixel = if (plot.output_type == .png) 1 else unit;
        const em = std.math.clamp(@as(f32, @floatFromInt(plot.font_size)) * dpi / 72, pixel, @max(pixel, @min(w, h)));
        return .{
            .gpa = gpa,
            .io = io,
            .plot = plot,
            .series = series,
            .data = all_data,
            .t = try .init(gpa, f, em),
            .out = .{ .width = size.width, .height = size.height, .dpi = dpi },
            .width = w,
            .height = h,
            .unit = unit,
            .hairline = @max(pixel, 2 * unit),
            .pixel = pixel,
        };
    }

    // Data and axes

    fn readData(b: *Builder) diag.Error!void {
        const plot = b.plot;
        b.looks = try b.gpa.alloc(draw_series.Look, b.series.len);
        b.extents = try b.gpa.alloc(kernels.Extent, b.series.len);
        b.box_widths = try b.gpa.alloc(f64, b.series.len);

        const x_bounds = [2]?f64{ bound(plot.x.range.min), bound(plot.x.range.max) };
        // With a fixed x range, automatic y ranges suit the part of the series it shows.
        var x_from = x_bounds[0] orelse -std.math.inf(f64);
        var x_to = x_bounds[1] orelse std.math.inf(f64);
        if (x_from > x_to) std.mem.swap(f64, &x_from, &x_to);

        var parts: std.ArrayList(Part) = .empty;
        var total: usize = 0;
        for (b.data[0..b.series.len], 0..) |d, i| {
            const n = @min(d.xs.len, d.ys.len);
            total += n;
            for (0..draw_series.partCount(n)) |number| {
                try parts.append(b.gpa, .{ .series = @intCast(i), .number = @intCast(number) });
            }
        }
        b.parts = parts.items;
        if (total > 2 * draw_series.part_len) b.helpers = crew.awake();
        const extents: Extents = .{ .b = b, .x_from = x_from, .x_to = x_to, .found = try b.gpa.alloc([2]kernels.Extent, b.parts.len) };
        crew.each(b.io, b.helpers, b.parts.len, &extents, Extents.find);
        const visible_extents = try b.gpa.alloc(kernels.Extent, b.series.len);
        @memset(b.extents, .{});
        @memset(visible_extents, .{});
        for (b.parts, extents.found) |part, found| {
            b.extents[part.series] = b.extents[part.series].merge(found[0]);
            visible_extents[part.series] = visible_extents[part.series].merge(found[1]);
        }

        var left: kernels.Extent = .{};
        var right: kernels.Extent = .{};
        // Span of the x values of boxes, with a little room beside the outer ones.
        var boxes: axes.Span = .{ .lo = std.math.inf(f64), .hi = -std.math.inf(f64) };
        var has_left = false;
        var has_right = false;
        for (b.series, 0..) |*s, i| {
            const d = b.data[i];
            b.looks[i] = try .of(b.gpa, s, b.unit, b.pixel, @max(b.width, b.height));
            b.box_widths[i] = 0;
            var visible = visible_extents[i];
            if (s.style == .boxes) {
                const w = try draw_series.boxWidth(b.gpa, s, d, b.extents[i], plot.time_axis);
                b.box_widths[i] = w;
                if (b.extents[i].x_min < x_from or b.extents[i].x_max > x_to) {
                    // Boxes that only touch the range do not show.
                    const half = w / 2 * (1 - 1e-9);
                    hot.get().extent(d.xs.ptr, d.ys.ptr, @min(d.xs.len, d.ys.len), x_from - half, x_to + half, &visible);
                }
                if (!visible.empty()) {
                    visible.x_min -= w;
                    visible.x_max += w;
                    boxes = .{ .lo = @min(boxes.lo, visible.x_min), .hi = @max(boxes.hi, visible.x_max) };
                    visible.y_min = @min(visible.y_min, 0);
                    visible.y_max = @max(visible.y_max, 0);
                }
            }
            if (s.y_side == .right) {
                has_right = true;
                right = right.merge(visible);
            } else {
                has_left = true;
                left = left.merge(visible);
            }
        }

        const x_data = spanX(left.merge(right));
        b.x = try b.slot(.bottom, &plot.x, "x", x_data, true, true);
        // Boxes already have room around them, so the axis does not go on to the next tic.
        if (x_data) |d| if (boxes.lo <= d.lo and boxes.hi >= d.hi) {
            b.x.input.extend = false;
        };
        b.x2 = try b.slot(.top, &plot.x2, "x2", x_data, false, false);
        const left_rules = has_left or !has_right;
        b.y = try b.slot(.left, &plot.y, "y", spanY(if (left_rules) left else right), has_left, !has_right);
        b.y2 = try b.slot(.right, &plot.y2, "y2", spanY(if (has_right) right else left), has_right, false);
        // An axis that repeats the other one's numbers formats them the same way.
        if (!b.x2.independent and b.x2.input.format == null) b.x2.input.format = b.x.input.format;
        if (!b.y2.independent and b.y2.input.format == null) b.y2.input.format = b.y.input.format;
        if (b.x2.input.time and b.x2.input.time_format == null) b.x2.input.time_format = b.x.input.time_format;
    }

    fn slot(b: *Builder, side: axes.Side, a: *const spec.Axis, name: []const u8, d: ?axes.Span, has_series: bool, rules: bool) diag.Error!Slot {
        const ranged = a.range.min != null or a.range.max != null;
        const independent = has_series or ranged or rules;
        const stepped = if (a.tic_step) |s| s.num != 0 else false;
        const numbers = (if (a.range.min) |c| c == .number else false) or (if (a.range.max) |c| c == .number else false);
        const time = b.plot.time_axis and (side == .bottom or (side == .top and !numbers));
        var input: axes.Input = .{
            .side = side,
            .time = time,
            .axis = a,
            .fixed_lo = bound(a.range.min),
            .fixed_hi = bound(a.range.max),
            .data = d,
            .extend = !time,
            .auto_tics = independent,
            .name = name,
        };
        const format = if (a.format) |s| (if (s.len == 0) null else s) else null;
        if (format) |s| {
            if (time) {
                var ignored: std.ArrayList([]const u8) = .empty;
                const compiled = try b.gpa.create(time_format.Format);
                compiled.* = try time_format.compile(b.gpa, s, &ignored);
                input.time_format = compiled;
            } else input.format = s;
        }
        if (time) if (b.plot.time_format) |s| {
            var ignored: std.ArrayList([]const u8) = .empty;
            input.dates = time_format.datesOf(&try time_format.compile(b.gpa, s, &ignored));
        };
        return .{ .input = input, .independent = independent, .own_tics = independent or stepped };
    }

    /// Ranges and tics for a plot area of this size.
    fn solveAxes(b: *Builder) diag.Error!void {
        try b.solvePair(&b.x, &b.x2, b.rect.width());
        try b.solvePair(&b.y, &b.y2, b.rect.height());
    }

    fn solvePair(b: *Builder, first: *Slot, second: *Slot, length: f32) diag.Error!void {
        const leads = first.independent;
        const leader = if (leads) first else second;
        const other = if (leads) second else first;
        leader.axis = try axes.solve(&b.t, leader.input, length);
        if (!other.independent) {
            other.input.fixed_lo = leader.axis.lo;
            other.input.fixed_hi = leader.axis.hi;
        }
        other.axis = try axes.solve(&b.t, other.input, length);
    }

    // Text around the plot

    fn prepareText(b: *Builder) diag.Error!void {
        const plot = b.plot;
        const pad = edge_pad * b.t.em;
        const across = b.width - 2 * pad;
        const up = b.height - 2 * pad;
        b.title = try b.heading(plot.title, true, across);
        b.x_title = try b.heading(plot.x.label, true, across);
        b.x2_title = try b.heading(plot.x2.label, true, across);
        b.y_title = try b.heading(plot.y.label, true, up);
        b.y2_title = try b.heading(plot.y2.label, true, up);
        if (b.y_title == null and b.series.len == 1) {
            const s = &b.series[0];
            const title = if (!plot.names.use_default)
                try b.heading(s.name, true, up)
            else if (s.y == .name)
                try b.heading(s.y.name, false, up)
            else
                null;
            if (s.y_side == .left) b.y_title = title else if (b.y2_title == null) b.y2_title = title;
        }

        const place: legends.Placement = switch (plot.legend_position) {
            .top, .above_right => .{ .max_width = across, .max_height = up * 0.4, .wide = true, .boxed = false },
            .right => .{ .max_width = across * 0.45, .max_height = up, .wide = false, .boxed = false },
            else => return,
        };
        b.outer_legend = try b.legend(place);
    }

    fn heading(b: *Builder, s: ?[]const u8, markup: bool, room: f32) diag.Error!?text.Layout {
        const t = s orelse return null;
        if (std.mem.trim(u8, t, " \t\r\n").len == 0) return null;
        return try b.t.wrapped(t, .center, markup, room, 8);
    }

    fn legend(b: *Builder, place: legends.Placement) diag.Error!?legends.Legend {
        if (!(b.plot.legend orelse (b.series.len > 1))) return null;
        return legends.prepare(&b.t, b.plot, b.series, b.looks, place);
    }

    // Margins

    /// Margins depend on the tic labels, which depend on the tic steps, which depend on the margins.
    /// Repeats until nothing moves.
    fn arrange(b: *Builder) diag.Error!void {
        const em = b.t.em;
        var m: Margins = .{ .left = 5 * em, .right = 2 * em, .top = 2 * em, .bottom = 3 * em };
        b.setRect(m);
        try b.solveAxes();
        m = b.measure();
        for (0..6) |round| {
            b.setRect(m);
            try b.solveAxes();
            const need = b.measure();
            const settled = @abs(need.left - m.left) + @abs(need.right - m.right) < 1 and
                @abs(need.top - m.top) + @abs(need.bottom - m.bottom) < 1;
            if (settled) return;
            // Later rounds only grow, so that two arrangements cannot take turns forever.
            m = if (round < 2) need else .{
                .left = @max(need.left, m.left),
                .right = @max(need.right, m.right),
                .top = @max(need.top, m.top),
                .bottom = @max(need.bottom, m.bottom),
            };
        }
        b.setRect(m);
        try b.solveAxes();
    }

    fn setRect(b: *Builder, m: Margins) void {
        const x = fit(m.left, m.right, b.width);
        const y = fit(m.top, m.bottom, b.height);
        b.rect = .{ .x0 = x[0], .x1 = x[1], .y0 = y[0], .y1 = y[1] };
    }

    /// Whole pixel edges, leaving at least a tenth of the image between them.
    fn fit(before: f32, after: f32, size: f32) [2]f32 {
        const most = size * 0.9;
        const scale = if (before + after > most) most / (before + after) else 1;
        const low = @round(before * scale);
        return .{ low, @max(low + 1, @round(size - after * scale)) };
    }

    fn gapToLabels(b: *const Builder, side: axes.Side) f32 {
        const gap: f32 = if (side.horizontal()) label_gap_x else label_gap;
        return b.t.em * (gap + @as(f32, if (b.plot.tics_out) tic_length else 0));
    }

    /// Distance from the frame to the far edge of an axis' tic labels.
    fn depth(b: *const Builder, s: *const Slot) f32 {
        const a = &s.axis;
        const t = &b.t;
        var size: f32 = 0;
        for (a.tics) |tic| {
            const l = tic.label orelse continue;
            if (l.width == 0) continue;
            const second: f32 = if (tic.context != null) l.line_height else 0;
            size = @max(size, if (!s.input.side.horizontal() or a.rotated) l.width else t.height(l) + second);
        }
        const out: f32 = if (b.plot.tics_out and a.tics.len > 0) tic_length * t.em else 0;
        return if (size > 0) size + b.gapToLabels(s.input.side) else out;
    }

    /// How far labels of a horizontal axis reach past the ends of the plot area.
    fn overhang(b: *const Builder, s: *const Slot) [2]f32 {
        var past: [2]f32 = .{ 0, 0 };
        if (s.axis.rotated) return past;
        const length = b.rect.width();
        for (s.axis.tics) |tic| for ([_]?text.Layout{ tic.label, tic.context }) |maybe| {
            const l = maybe orelse continue;
            const at: f32 = @floatCast(s.axis.fraction(tic.value) * length);
            past[0] = @max(past[0], l.width / 2 - at);
            past[1] = @max(past[1], at + l.width / 2 - length);
        };
        return past;
    }

    /// Top of a legend beside the plot, at the middle of the plot if it fits there.
    fn sideLegendTop(b: *const Builder, l: *const legends.Legend) f32 {
        const pad = edge_pad * b.t.em;
        return @max(pad, @min((b.rect.y0 + b.rect.y1) / 2 - l.height / 2, b.height - pad - l.height));
    }

    /// Distance from the plot to a legend beside it.
    fn sideLegendGap(b: *const Builder, l: *const legends.Legend) f32 {
        var gap = b.depth(&b.y2) + titleRoom(&b.t, b.y2_title, axis_title_gap);
        // A tall legend also passes the tic labels above and below the plot.
        const top = b.sideLegendTop(l);
        if (top + l.height > b.rect.y1) gap = @max(gap, b.overhang(&b.x)[1]);
        if (top < b.rect.y0) gap = @max(gap, b.overhang(&b.x2)[1]);
        return gap + b.t.em;
    }

    fn measure(b: *const Builder) Margins {
        const t = &b.t;
        const em = t.em;
        const pad = edge_pad * em;
        var m: Margins = .{
            .left = pad + b.depth(&b.y) + titleRoom(t, b.y_title, axis_title_gap),
            .right = pad + b.depth(&b.y2) + titleRoom(t, b.y2_title, axis_title_gap),
            .top = pad + b.depth(&b.x2) + titleRoom(t, b.x2_title, axis_title_gap) + titleRoom(t, b.title, title_gap),
            .bottom = pad + b.depth(&b.x) + titleRoom(t, b.x_title, axis_title_gap),
        };
        if (b.outer_legend) |*l| switch (b.plot.legend_position) {
            .right => m.right = pad + b.sideLegendGap(l) + l.width,
            else => m.top += l.height + 0.8 * em,
        };
        for ([_]*const Slot{ &b.x, &b.x2 }) |s| {
            const past = b.overhang(s);
            m.left = @max(m.left, past[0] + pad);
            m.right = @max(m.right, past[1] + pad);
        }
        // The highest y label is centered on the top edge.
        m.top = @max(m.top, pad + t.cap / 2);
        m.bottom = @max(m.bottom, pad + t.cap / 2);
        if (b.plot.lmargin) |r| m.left = b.characters(r);
        if (b.plot.rmargin) |r| m.right = b.characters(r);
        return m;
    }

    fn characters(b: *const Builder, r: Rational) f32 {
        return @floatCast(std.math.clamp(r.toFloat() * b.t.char_width, 0, b.width));
    }

    fn titleRoom(t: *const Type, l: ?text.Layout, gap: f32) f32 {
        return if (l) |title| t.height(title) + gap * t.em else 0;
    }

    // Drawing

    fn emit(b: *Builder) diag.Error!void {
        try b.emitHighlights();
        if (b.plot.grid) try b.emitGrid();
        for (b.series, 0..) |*s, i| if (s.style == .boxes) {
            try draw_series.drawBoxes(b.gpa, &b.out, b.looks[i], b.data[i], b.box_widths[i], b.area(s.y_side));
        };
        try b.emitTics();
        try legends.outline(b.gpa, &b.out, b.rect, b.hairline, .black);
        try b.emitSeries();
        try b.emitLegend();
        for (b.plot.arrows.items) |a| try b.emitArrow(a);
        for (b.plot.text_labels.items) |l| try b.emitTextLabel(l);
        try b.emitTicLabels();
        try b.emitTitles();
    }

    /// Lines and markers.
    fn emitSeries(b: *Builder) diag.Error!void {
        const drawings = try b.gpa.alloc(?draw_series.Drawing, b.series.len);
        for (b.series, drawings, 0..) |*s, *drawing, i| {
            drawing.* = if (s.style == .boxes) null else try .init(b.gpa, b.looks[i], s.style, b.data[i], b.extents[i], b.area(s.y_side));
        }
        const Mapping = struct {
            parts: []const Part,
            drawings: []const ?draw_series.Drawing,

            fn map(m: *const @This(), i: usize) void {
                const part = m.parts[i];
                const drawing = if (m.drawings[part.series]) |*d| d else return;
                if (part.number < drawing.parts()) drawing.map(part.number);
            }
        };
        const mapping: Mapping = .{ .parts = b.parts, .drawings = drawings };
        crew.each(b.io, b.helpers, b.parts.len, &mapping, Mapping.map);
        for (drawings) |*maybe| if (maybe.*) |*drawing| try drawing.emit(b.gpa, &b.out);
    }

    fn area(b: *const Builder, side: spec.YAxis) draw_series.Area {
        return .{
            .rect = b.rect,
            .x = b.x.axis,
            .y = if (side == .left) b.y.axis else b.y2.axis,
            .half_frame = b.hairline / 2,
            .hairline = b.hairline,
        };
    }

    fn emitHighlights(b: *Builder) diag.Error!void {
        const a = b.area(.left);
        for (b.plot.highlights.items) |h| {
            const low = h.low.toFloat();
            const high = h.high.toFloat();
            var r = b.rect;
            switch (h.axis) {
                .x => setBand(&r.x0, &r.x1, a.px(low), a.px(high)),
                .y => setBand(&r.y0, &r.y1, a.py(low), a.py(high)),
            }
            if (r.x1 > r.x0 and r.y1 > r.y0) {
                try b.out.commands.append(b.gpa, .{ .fill_rect = .{ .rect = r, .color = h.color } });
            }
        }
    }

    fn setBand(from: *f32, to: *f32, p: f64, q: f64) void {
        const low = from.*;
        const high = to.*;
        from.* = @floatCast(std.math.clamp(@min(p, q), low, high));
        to.* = @floatCast(std.math.clamp(@max(p, q), low, high));
    }

    /// The axis whose tics show at the bottom or left, which the grid follows.
    fn mainSlot(first: *const Slot, second: *const Slot) *const Slot {
        return if (first.own_tics or first.axis.tics.len > 0) first else second;
    }

    fn emitGrid(b: *Builder) diag.Error!void {
        const r = b.rect;
        // Whole pixels, so that every dot looks the same.
        const dot = b.pixel * @max(1, @round(2 * b.unit / b.pixel));
        const dash = try b.gpa.dupe(f32, &.{ dot, b.pixel * @max(2, @round(5 * b.unit / b.pixel)) });
        for ([_]*const Slot{ mainSlot(&b.x, &b.x2), mainSlot(&b.y, &b.y2) }) |s| {
            var lines: Segments = .{ .gpa = b.gpa };
            for (s.axis.tics) |tic| {
                const at = b.position(s, tic.value);
                if (s.input.side.horizontal()) {
                    if (at > r.x0 + 1 and at < r.x1 - 1) try lines.add(at, r.y1, at, r.y0);
                } else {
                    if (at > r.y0 + 1 and at < r.y1 - 1) try lines.add(r.x0, at, r.x1, at);
                }
            }
            try lines.emit(&b.out, .{ .xs = &.{}, .ys = &.{}, .width = dot, .color = grid_color, .dash = dash, .snap = true });
        }
    }

    /// Pixel position of a value along an axis.
    fn position(b: *const Builder, s: *const Slot, v: f64) f32 {
        const f = s.axis.fraction(v);
        const r = b.rect;
        return @floatCast(if (s.input.side.horizontal()) r.x0 + f * r.width() else r.y1 - f * r.height());
    }

    fn emitTics(b: *Builder) diag.Error!void {
        var lines: Segments = .{ .gpa = b.gpa };
        for ([_][2]*const Slot{ .{ &b.x, &b.x2 }, .{ &b.y, &b.y2 } }) |pair| for (pair, 0..) |s, i| {
            const other = pair[1 - i];
            for (s.axis.tics) |tic| {
                try b.addTic(&lines, s, tic.value, s.input.side);
                if (!b.plot.tics_out and !other.own_tics) try b.addTic(&lines, s, tic.value, other.input.side);
            }
        };
        try lines.emit(&b.out, .{ .xs = &.{}, .ys = &.{}, .width = b.hairline, .color = .black, .snap = true });
    }

    fn addTic(b: *const Builder, lines: *Segments, s: *const Slot, value: f64, side: axes.Side) diag.Error!void {
        const r = b.rect;
        const at = b.position(s, value);
        const size = @min(tic_length * b.t.em, @min(r.width(), r.height()) / 4) * @as(f32, if (b.plot.tics_out) -1 else 1);
        // On the corners an inward tic would only thicken the frame.
        if (size > 0) {
            const low = if (side.horizontal()) r.x0 else r.y0;
            const high = if (side.horizontal()) r.x1 else r.y1;
            if (at < low + 1 or at > high - 1) return;
        }
        switch (side) {
            .bottom => try lines.add(at, r.y1, at, r.y1 - size),
            .top => try lines.add(at, r.y0, at, r.y0 + size),
            .left => try lines.add(r.x0, at, r.x0 + size, at),
            .right => try lines.add(r.x1, at, r.x1 - size, at),
        }
    }

    fn emitTicLabels(b: *Builder) diag.Error!void {
        const t = &b.t;
        const r = b.rect;
        for ([_]*const Slot{ &b.x, &b.x2, &b.y, &b.y2 }) |s| for (s.axis.tics) |tic| {
            const l = tic.label orelse continue;
            const gap = b.gapToLabels(s.input.side);
            const at = b.position(s, tic.value);
            switch (s.input.side) {
                .left => try b.write(l, r.x0 - gap, t.centered(l, at), 0),
                .right => try b.write(l, r.x1 + gap, t.centered(l, at), 0),
                .bottom => if (s.axis.rotated) {
                    try b.write(l, at + t.centered(l, 0), r.y1 + gap, 90);
                } else {
                    const y = r.y1 + gap + t.above(l);
                    try b.write(l, at, y, 0);
                    if (tic.context) |c| try b.write(c, at, y + l.line_height, 0);
                },
                .top => if (s.axis.rotated) {
                    try b.write(l, at + t.centered(l, 0), r.y0 - gap, 90);
                } else {
                    // The second line goes above, so that the first ones stay in a row.
                    const y = r.y0 - gap - t.below(l);
                    try b.write(l, at, y, 0);
                    if (tic.context) |c| try b.write(c, at, y - l.line_height, 0);
                },
            }
        };
    }

    fn write(b: *Builder, l: text.Layout, x: f32, y: f32, rotation: f32) diag.Error!void {
        if (l.runs.len == 0) return;
        try b.out.commands.append(b.gpa, .{ .text = .{ .x = x, .y = y, .rotation = rotation, .runs = l.runs } });
    }

    fn emitTitles(b: *Builder) diag.Error!void {
        const t = &b.t;
        const r = b.rect;
        const em = t.em;
        const pad = edge_pad * em;
        const mid_x = (r.x0 + r.x1) / 2;
        const mid_y = (r.y0 + r.y1) / 2;
        if (b.x_title) |l| {
            const y = r.y1 + b.depth(&b.x) + axis_title_gap * em + t.above(l);
            try b.write(l, centerWithin(mid_x, l.width, pad, b.width), @min(y, b.height - t.below(l)), 0);
        }
        // Upwards from the top of the plot.
        var y = r.y0 - b.depth(&b.x2);
        if (b.x2_title) |l| {
            y -= axis_title_gap * em;
            try b.write(l, centerWithin(mid_x, l.width, pad, b.width), y - t.below(l), 0);
            y -= t.height(l);
        }
        if (b.outer_legend) |*l| if (b.plot.legend_position != .right) {
            y -= 0.8 * em + l.height;
            const x = if (b.plot.legend_position == .above_right) r.x1 - l.width else mid_x - l.width / 2;
            try l.draw(t, &b.out, @max(pad, @min(x, b.width - pad - l.width)), @max(0, y), b.hairline, legend_border);
        };
        if (b.title) |l| {
            y -= title_gap * em;
            try b.write(l, centerWithin(mid_x, l.width, pad, b.width), @max(y - t.below(l), t.above(l)), 0);
        }
        if (b.y_title) |l| {
            const x = r.x0 - b.depth(&b.y) - axis_title_gap * em - t.below(l);
            try b.write(l, @max(x, t.above(l)), centerWithin(mid_y, l.width, pad, b.height), 90);
        }
        var x = r.x1 + b.depth(&b.y2);
        if (b.y2_title) |l| {
            x += axis_title_gap * em;
            try b.write(l, @min(x + t.above(l), b.width - t.below(l)), centerWithin(mid_y, l.width, pad, b.height), 90);
        }
        if (b.outer_legend) |*l| if (b.plot.legend_position == .right) {
            try l.draw(t, &b.out, @min(r.x1 + b.sideLegendGap(l), b.width - l.width), b.sideLegendTop(l), b.hairline, legend_border);
        };
    }

    /// Center for text of this width, as near to `wanted` as keeps it within the image.
    fn centerWithin(wanted: f32, width: f32, pad: f32, size: f32) f32 {
        const half = width / 2;
        if (width + 2 * pad > size) return size / 2;
        return std.math.clamp(wanted, half + pad, size - half - pad);
    }

    fn emitLegend(b: *Builder) diag.Error!void {
        const r = b.rect;
        // Clear of the tics.
        const inset = (tic_length + 0.35) * b.t.em;
        const position_name = b.plot.legend_position;
        if (position_name == .top or position_name == .right or position_name == .above_right) return;
        const l = try b.legend(.{
            .max_width = @min(r.width() - 2 * inset, @max(r.width() * 0.6, 12 * b.t.em)),
            .max_height = r.height() - 2 * inset,
            .wide = false,
            .boxed = true,
        }) orelse return;
        const corners: []const spec.LegendPosition = switch (position_name) {
            .default => &.{ .upper_right, .upper_left, .bottom_right, .bottom_left },
            else => (&position_name)[0..1],
        };
        // Without a position in the script, the first corner that hides nothing.
        var place = b.legendRect(&l, corners[0], inset);
        if (corners.len > 1) for (corners) |corner| {
            const rect = b.legendRect(&l, corner, inset);
            if (b.hides(rect)) continue;
            place = rect;
            break;
        };
        try l.draw(&b.t, &b.out, place.x0, place.y0, b.hairline, legend_border);
    }

    fn legendRect(b: *const Builder, l: *const legends.Legend, corner: spec.LegendPosition, inset: f32) geom.Rect {
        const r = b.rect;
        const at_left = corner == .upper_left or corner == .bottom_left;
        const at_bottom = corner == .bottom_left or corner == .bottom_right;
        const x = if (at_left) r.x0 + inset else r.x1 - inset - l.width;
        const y = if (at_bottom) r.y1 - inset - l.height else r.y0 + inset;
        return .{ .x0 = x, .y0 = y, .x1 = x + l.width, .y1 = y + l.height };
    }

    /// Whether a series, a text or an arrow would be behind a legend at this place.
    fn hides(b: *const Builder, rect: geom.Rect) bool {
        for (b.series, 0..) |*s, i| {
            if (draw_series.covers(b.looks[i], b.data[i], b.box_widths[i], b.area(s.y_side), rect)) return true;
        }
        const a = b.area(.left);
        const box = [4]f64{ rect.x0, rect.y0, rect.x1, rect.y1 };
        for (b.plot.text_labels.items) |l| {
            const at = [2]f64{ a.px(l.x.toFloat()), a.py(l.y.toFloat()) };
            if (draw_series.crosses(at, at, box)) return true;
        }
        for (b.plot.arrows.items) |w| {
            const from = [2]f64{ a.px(w.x1.toFloat()), a.py(w.y1.toFloat()) };
            if (draw_series.crosses(from, .{ a.px(w.x2.toFloat()), a.py(w.y2.toFloat()) }, box)) return true;
        }
        return false;
    }

    fn emitTextLabel(b: *Builder, label: spec.TextLabel) diag.Error!void {
        const t = &b.t;
        const a = b.area(.left);
        const px = a.px(label.x.toFloat());
        const py = a.py(label.y.toFloat());
        if (!(px >= 0 and px <= b.width and py >= 0 and py <= b.height)) return;
        const anchor = label.anchor orelse .w;
        const across: text.Align = switch (anchor) {
            .w, .nw, .sw => .left,
            .c, .n, .s => .center,
            .e, .ne, .se => .right,
        };
        const l = try t.line(label.text, across, true);
        const gap = 0.2 * t.em;
        const extra = l.line_height * @as(f32, @floatFromInt(@max(l.lines, 1) - 1));
        const y0: f32 = @floatCast(py);
        const y = switch (anchor) {
            .n, .ne, .nw => y0 + gap + t.above(l),
            .s, .se, .sw => y0 - gap - extra,
            .c, .e, .w => t.centered(l, y0),
        };
        // Kept whole at the edges of the image.
        const before = switch (across) {
            .left => 0,
            .center => l.width / 2,
            .right => l.width,
        };
        const x = @max(before, @min(@as(f32, @floatCast(px)), b.width - l.width + before));
        try b.write(l, x, @max(t.above(l), @min(y, b.height - t.below(l))), 0);
    }

    fn emitArrow(b: *Builder, arrow: spec.Arrow) diag.Error!void {
        const a = b.area(.left);
        const from = [2]f64{ a.px(arrow.x1.toFloat()), a.py(arrow.y1.toFloat()) };
        const to = [2]f64{ a.px(arrow.x2.toFloat()), a.py(arrow.y2.toFloat()) };
        const dx = to[0] - from[0];
        const dy = to[1] - from[1];
        const length = std.math.hypot(dx, dy);
        if (!std.math.isFinite(length) or length < 1e-3) return;
        const ux = dx / length;
        const uy = dy / length;
        const head = @min(0.8 * @as(f64, b.t.em), length);
        const half = head * 0.3;
        const neck = [2]f64{ to[0] - ux * head, to[1] - uy * head };

        // Only the part of the shaft near the image, so that its coordinates stay small.
        const margin: f64 = b.t.em;
        if (clipToBox(from, neck, .{ -margin, -margin, b.width + margin, b.height + margin })) |s| {
            try b.out.commands.append(b.gpa, .{ .polyline = .{
                .xs = try b.gpa.dupe(f32, &.{ @floatCast(s[0]), @floatCast(s[2]) }),
                .ys = try b.gpa.dupe(f32, &.{ @floatCast(s[1]), @floatCast(s[3]) }),
                .width = b.hairline,
                .color = .black,
            } });
        }
        if (to[0] < -margin or to[1] < -margin or to[0] > b.width + margin or to[1] > b.height + margin) return;
        const points = [3][2]f64{
            to,
            .{ neck[0] - uy * half, neck[1] + ux * half },
            .{ neck[0] + uy * half, neck[1] - ux * half },
        };
        const polygon = try b.gpa.alloc(geom.Point, 3);
        for (polygon, points) |*p, q| p.* = .{ .x = @floatCast(q[0]), .y = @floatCast(q[1]) };
        try b.out.commands.append(b.gpa, .{ .polygon = .{ .points = polygon, .color = .black } });
    }
};

/// The part of a segment inside a box of `x0, y0, x1, y1`, as `x0, y0, x1, y1`.
fn clipToBox(p: [2]f64, q: [2]f64, box: [4]f64) ?[4]f64 {
    var t0: f64 = 0;
    var t1: f64 = 1;
    for (0..2) |i| {
        const d = q[i] - p[i];
        if (d == 0) {
            if (p[i] < box[i] or p[i] > box[i + 2]) return null;
            continue;
        }
        const a = (box[i] - p[i]) / d;
        const b = (box[i + 2] - p[i]) / d;
        t0 = @max(t0, @min(a, b));
        t1 = @min(t1, @max(a, b));
    }
    if (!(t0 < t1)) return null;
    return .{ p[0] + (q[0] - p[0]) * t0, p[1] + (q[1] - p[1]) * t0, p[0] + (q[0] - p[0]) * t1, p[1] + (q[1] - p[1]) * t1 };
}

/// Separate segments in one polyline command.
const Segments = struct {
    gpa: Allocator,
    xs: std.ArrayList(f32) = .empty,
    ys: std.ArrayList(f32) = .empty,

    fn add(s: *Segments, x0: f32, y0: f32, x1: f32, y1: f32) Allocator.Error!void {
        if (s.xs.items.len > 0) {
            try s.xs.append(s.gpa, 0);
            try s.ys.append(s.gpa, std.math.nan(f32));
        }
        try s.xs.appendSlice(s.gpa, &.{ x0, x1 });
        try s.ys.appendSlice(s.gpa, &.{ y0, y1 });
    }

    fn emit(s: *Segments, out: *scene.Scene, style: scene.Polyline) Allocator.Error!void {
        if (s.xs.items.len == 0) return;
        var line = style;
        line.xs = s.xs.items;
        line.ys = s.ys.items;
        try out.commands.append(s.gpa, .{ .polyline = line });
    }
};

fn bound(c: ?spec.Coordinate) ?f64 {
    return if (c) |v| v.toFloat() else null;
}

fn spanX(e: kernels.Extent) ?axes.Span {
    return if (e.x_min <= e.x_max) .{ .lo = e.x_min, .hi = e.x_max } else null;
}

fn spanY(e: kernels.Extent) ?axes.Span {
    return if (e.y_min <= e.y_max) .{ .lo = e.y_min, .hi = e.y_max } else null;
}

const ImageSize = struct { width: u32, height: u32, dpi: u32 };

fn imageSize(gpa: Allocator, plot: *const spec.Plot) diag.Error!ImageSize {
    var dpi = plot.dpi;
    if (plot.output_type == .eps) {
        const longest = @max(plot.width.toFloat(), plot.height.toFloat());
        const most: f64 = max_side / eps_dpi.least;
        if (longest > most) return diag.fail(gpa, "A side of {d} inches is too long for eps. The most is {d}.", .{ longest, most });
        dpi = eps_dpi.most;
        if (longest * eps_dpi.most > max_side) dpi = @trunc(max_side / longest);
    }
    const width = try pixels(gpa, "width", plot.width, dpi);
    const height = try pixels(gpa, "height", plot.height, dpi);
    if (plot.output_type == .png and @as(u64, width) * height > max_area) {
        return diag.fail(gpa, "The image would be {d} x {d} pixels, which is too large. Use a smaller size or dpi.", .{ width, height });
    }
    return .{ .width = width, .height = height, .dpi = dpi };
}

fn pixels(gpa: Allocator, name: []const u8, inches: Rational, dpi: u32) diag.Error!u32 {
    const size = inches.toFloat();
    if (!(size > 0)) return diag.fail(gpa, "The {s} of a plot must be more than zero.", .{name});
    if (dpi == 0) return diag.fail(gpa, "The dpi must be more than zero.", .{});
    const count = @round(size * @as(f64, @floatFromInt(dpi)));
    if (count > max_side) {
        return diag.fail(gpa, "A {s} of {d} inches at {d} dpi is {d} pixels. The most is {d}.", .{ name, size, dpi, count, max_side });
    }
    return @max(1, @as(u32, @intFromFloat(count)));
}

test {
    _ = @import("layout_test.zig");
}
