//! The legend: a sample and a name per series, arranged in rows and columns.
const std = @import("std");
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const spec = @import("spec.zig");
const text = @import("text.zig");
const Type = @import("layout_text.zig").Type;
const Look = @import("layout_series.zig").Look;
const Allocator = std.mem.Allocator;

const Entry = struct {
    /// Null for the line that counts the entries left out.
    look: ?Look,
    name: text.Layout,
};

/// Entries beyond this are not measured. They could not fit anyway.
const max_entries = 400;
const max_columns = 64;

pub const Placement = struct {
    /// Space there is for the legend.
    max_width: f32,
    max_height: f32,
    /// Fill rows first and use as many columns as fit, for legends above the plot.
    wide: bool,
    /// Draw a background and a border, for legends inside the plot.
    boxed: bool,
};

pub const Legend = struct {
    entries: []const Entry,
    place: Placement,
    sample: f32,
    grid: Grid,
    /// Outer size, with the padding of a boxed legend.
    width: f32,
    height: f32,

    pub fn draw(l: *const Legend, t: *const Type, out: *scene.Scene, x0: f32, y0: f32, hairline: f32, border: geom.Color) Allocator.Error!void {
        if (l.place.boxed) {
            const r: geom.Rect = .{ .x0 = @round(x0), .y0 = @round(y0), .x1 = @round(x0 + l.width), .y1 = @round(y0 + l.height) };
            try out.commands.append(t.gpa, .{ .fill_rect = .{ .rect = r, .color = .white } });
            try outline(t.gpa, out, r, hairline, border);
        }
        const pad = padding(t, l.place);
        for (l.entries, 0..) |e, i| {
            const cell = l.grid.cell(i);
            const x = x0 + pad + l.grid.x[cell.column];
            const baseline = y0 + pad + l.grid.y[cell.row] + t.cap;
            if (e.look) |look| try drawSample(t, out, look, x, baseline - t.cap / 2, l.sample, hairline);
            const offset = if (e.look != null) l.sample + sampleGap(t) else 0;
            try out.commands.append(t.gpa, .{ .text = .{ .x = x + offset, .y = baseline, .runs = e.name.runs } });
        }
    }
};

/// Null when no series has a name to show.
pub fn prepare(t: *const Type, plot: *const spec.Plot, series: []const spec.Series, looks: []const Look, place: Placement) Allocator.Error!?Legend {
    var sample: f32 = 0;
    var total: usize = 0;
    for (series, looks) |s, look| {
        if (blank(s.name)) continue;
        total += 1;
        sample = @max(sample, sampleWidth(t, look));
    }
    if (total == 0) return null;

    const pad = padding(t, place);
    const room_x = place.max_width - 2 * pad;
    const room_y = place.max_height - 2 * pad;
    const text_room = @max(4 * t.em, room_x - sample - sampleGap(t));
    var entries: std.ArrayList(Entry) = .empty;
    for (series, looks) |s, look| {
        if (blank(s.name)) continue;
        if (entries.items.len == max_entries) break;
        try entries.append(t.gpa, .{ .look = look, .name = try t.wrapped(s.name, .left, true, text_room, 4) });
    }

    const all = entries.items.len;
    var columns = columnCount(plot, all, place.wide);
    var grid: Grid = try .init(t, entries.items, columns, sample, place.wide);
    while (grid.width > room_x and columns > 1) {
        columns -= 1;
        grid = try .init(t, entries.items, columns, sample, place.wide);
    }
    while (grid.height > room_y and columns < @min(all, max_columns)) {
        const more: Grid = try .init(t, entries.items, columns + 1, sample, place.wide);
        if (more.width > room_x) break;
        columns += 1;
        grid = more;
    }
    // Show what fits and say how many are missing.
    var shown = all;
    while (shown > 1 and (grid.height > room_y or (shown == all and all < total))) {
        const share: f32 = @as(f32, @floatFromInt(shown)) * @min(1, @max(0, room_y / grid.height));
        shown = @max(1, @min(shown - 1, std.math.lossyCast(usize, share)));
        entries.items.len = shown;
        const note = try std.fmt.allocPrint(t.gpa, "and {d} more", .{total - shown});
        try entries.append(t.gpa, .{ .look = null, .name = try t.line(note, .left, false) });
        grid = try .init(t, entries.items, columns, sample, place.wide);
    }
    return .{
        .entries = entries.items,
        .place = place,
        .sample = sample,
        .grid = grid,
        .width = grid.width + 2 * pad,
        .height = grid.height + 2 * pad,
    };
}

fn blank(name: []const u8) bool {
    return std.mem.trim(u8, name, " \t\r\n").len == 0;
}

fn padding(t: *const Type, place: Placement) f32 {
    return if (place.boxed) t.em * 0.55 else 0;
}

fn sampleGap(t: *const Type) f32 {
    return t.em * 0.55;
}

fn columnCount(plot: *const spec.Plot, n: usize, wide: bool) usize {
    const wanted: usize = if (plot.legend_cols) |c|
        (if (c == 0) 1 else c)
    else if (plot.legend_rows) |r|
        (if (r == 0) 1 else (n + r - 1) / r)
    else if (wide) n else 1;
    return std.math.clamp(wanted, 1, @min(n, max_columns));
}

const Grid = struct {
    columns: usize,
    rows: usize,
    wide: bool,
    /// Left edge of every column and top of every row, from the corner of the grid.
    x: []f32,
    y: []f32,
    width: f32,
    height: f32,

    fn init(t: *const Type, entries: []const Entry, most_columns: usize, sample: f32, wide: bool) Allocator.Error!Grid {
        const rows = (entries.len + most_columns - 1) / most_columns;
        // Full columns can leave the last ones empty.
        const columns = @min(most_columns, if (wide) entries.len else (entries.len + rows - 1) / rows);
        var g: Grid = .{
            .columns = columns,
            .rows = rows,
            .wide = wide,
            .x = try t.gpa.alloc(f32, columns),
            .y = try t.gpa.alloc(f32, rows),
            .width = 0,
            .height = 0,
        };
        @memset(g.x, 0);
        @memset(g.y, 0);
        for (entries, 0..) |e, i| {
            const at = g.cell(i);
            const lead = if (e.look != null) sample + sampleGap(t) else 0;
            g.x[at.column] = @max(g.x[at.column], lead + e.name.width);
            g.y[at.row] = @max(g.y[at.row], e.name.line_height * @as(f32, @floatFromInt(@max(1, e.name.lines) - 1)));
        }
        // Widths become offsets.
        var x: f32 = 0;
        for (g.x) |*column| {
            const width = column.*;
            column.* = x;
            x += width + 1.6 * t.em;
        }
        g.width = @max(0, x - 1.6 * t.em);
        var y: f32 = 0;
        const gap = @max(0, t.line_height * 1.08 - t.cap);
        for (g.y) |*row| {
            const extra = row.*;
            row.* = y;
            y += t.cap + extra + gap;
        }
        g.height = @max(0, y - gap);
        return g;
    }

    fn cell(g: *const Grid, i: usize) struct { column: usize, row: usize } {
        if (g.wide) return .{ .column = i % g.columns, .row = i / g.columns };
        return .{ .column = i / g.rows, .row = i % g.rows };
    }
};

fn sampleWidth(t: *const Type, look: Look) f32 {
    if (look.boxes) return 1.5 * t.em;
    if (!look.line) return @min(@max(look.marker_size, 0.8 * t.em), 3 * t.em);
    var period: f32 = 0;
    for (look.dash) |d| period += d;
    // Enough of a dashed line to recognize its pattern.
    return std.math.clamp(1.7 * period, 2.5 * t.em, 5 * t.em);
}

fn drawSample(t: *const Type, out: *scene.Scene, look: Look, x: f32, y: f32, width: f32, hairline: f32) Allocator.Error!void {
    const gpa = t.gpa;
    const mid = x + width / 2;
    if (look.boxes) {
        const w = @min(width, 1.5 * t.em);
        const r: geom.Rect = .{
            .x0 = @round(mid - w / 2),
            .y0 = @round(y - t.cap / 2),
            .x1 = @round(mid + w / 2),
            .y1 = @round(y + t.cap / 2),
        };
        try out.commands.append(gpa, .{ .fill_rect = .{ .rect = r, .color = look.color } });
        try outline(gpa, out, r, hairline, .black);
    }
    if (look.line) try out.commands.append(gpa, .{ .polyline = .{
        .xs = try gpa.dupe(f32, &.{ x, x + width }),
        .ys = try gpa.dupe(f32, &.{ y, y }),
        .width = @min(look.width, t.cap),
        .color = look.color,
        .dash = look.dash,
    } });
    if (look.marker) |shape| {
        const size = @min(look.marker_size, t.line_height);
        try out.commands.append(gpa, .{ .markers = .{
            .xs = try gpa.dupe(f32, &.{mid}),
            .ys = try gpa.dupe(f32, &.{y}),
            .shape = shape,
            .size = size,
            .stroke_width = @min(look.width, size / 3),
            .color = look.color,
        } });
    }
}

/// A closed rectangle. It starts in the middle of a side, so that all four corners are joined.
pub fn outline(gpa: Allocator, out: *scene.Scene, r: geom.Rect, width: f32, color: geom.Color) Allocator.Error!void {
    const mid = @round((r.x0 + r.x1) / 2);
    try out.commands.append(gpa, .{ .polyline = .{
        .xs = try gpa.dupe(f32, &.{ mid, r.x1, r.x1, r.x0, r.x0, mid }),
        .ys = try gpa.dupe(f32, &.{ r.y0, r.y0, r.y1, r.y1, r.y0, r.y0 }),
        .width = width,
        .color = color,
        .join = .miter,
        .snap = true,
    } });
}

test "the grid fills rows or columns and skips nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const t: Type = try .init(gpa, try @import("layout_text.zig").testFont(gpa), 20);
    var entries: [7]Entry = undefined;
    for (&entries) |*e| e.* = .{ .look = null, .name = try t.line("name", .left, false) };
    for ([_]bool{ false, true }) |wide| for (1..8) |columns| {
        const g: Grid = try .init(&t, &entries, columns, 10, wide);
        var seen: [64]bool = @splat(false);
        for (0..7) |i| {
            const c = g.cell(i);
            try std.testing.expect(c.column < columns and c.row < g.rows);
            try std.testing.expect(!seen[c.row * 8 + c.column]);
            seen[c.row * 8 + c.column] = true;
        }
    };
}
