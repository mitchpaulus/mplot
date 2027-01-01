//! Writes a scene as an SVG 1.1 file. Text stays text, so it can be searched and edited.
//! Each group of commands that look the same becomes one element or one group of elements.
const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const font = @import("font.zig");
const common = @import("svg_common.zig");
const Out = common.Out;
const Grid = common.Grid;

const Error = Allocator.Error || std.Io.Writer.Error;

pub fn write(gpa: Allocator, s: *const scene.Scene, w: *std.Io.Writer) Error!void {
    const grid: Grid = .init(s);
    var writer: Writer = .{ .gpa = gpa, .out = try .init(gpa, w), .grid = grid, .root = commonStyle(s) };
    try writer.header(s);
    try writer.glyphOutlines(s);
    switch (grid.places) {
        inline 0...3 => |places| try writer.commands(s, places),
        else => unreachable,
    }
    try writer.out.text("</svg>\n");
    try writer.out.flush();
}

/// Markers written as one path. Long paths make viewers slow where markers overlap.
const markers_per_path = 100;

const Writer = struct {
    gpa: Allocator,
    out: Out,
    grid: Grid,
    /// Font attributes on the root element. Other text inherits them.
    root: ?TextStyle,
    glyphs: common.Glyphs = .{},
    clips: std.ArrayList(geom.Rect) = .empty,

    fn header(self: *Writer, s: *const scene.Scene) !void {
        const o = &self.out;
        const dpi = common.pixelsPerInch(s);
        try o.text("<svg xmlns=\"http://www.w3.org/2000/svg\"");
        if (usesBuiltInFont(s)) try o.text(" xmlns:xlink=\"http://www.w3.org/1999/xlink\"");
        try o.print(" version=\"1.1\" width=\"{d}in\" height=\"{d}in\" viewBox=\"0 0 {d} {d}\"", .{
            roundTo(@as(f64, @floatFromInt(s.width)) / dpi, 1e5),
            roundTo(@as(f64, @floatFromInt(s.height)) / dpi, 1e5),
            s.width,
            s.height,
        });
        if (self.root) |style| try self.fontAttributes(style, null);
        try o.text(">\n<rect width=\"100%\" height=\"100%\"");
        try self.paint("fill", s.background);
        try o.text("/>\n");
    }

    fn commands(self: *Writer, s: *const scene.Scene, comptime places: u8) !void {
        const list = s.commands.items;
        var i: usize = 0;
        while (i < list.len) {
            const start = i;
            i += 1;
            switch (list[start]) {
                .fill_rect => |first| {
                    while (i < list.len and list[i] == .fill_rect and list[i].fill_rect.color.eql(first.color)) i += 1;
                    try self.rects(list[start..i], places);
                },
                .polyline => |*first| {
                    while (i < list.len and list[i] == .polyline and common.sameStroke(first, &list[i].polyline)) i += 1;
                    try self.polylines(list[start..i], places);
                },
                .markers => |*m| try self.markers(m, places),
                .polygon => |*p| try self.polygon(p, places),
                .text => |*t| try self.text(t),
            }
        }
    }

    fn rects(self: *Writer, list: []const scene.Command, comptime places: u8) !void {
        const o = &self.out;
        var path: PathData(places) = .{ .out = o };
        var open = false;
        for (list) |*command| {
            const r = common.visibleRect(command.fill_rect.rect, command.fill_rect.clip, self.grid) orelse continue;
            if (!open) {
                try o.text("<path");
                try self.paint("fill", command.fill_rect.color);
                try o.text(" d=\"");
                open = true;
            }
            try o.reserve();
            path.move(r[0], r[1]);
            path.step('h', r[2]);
            path.step('v', r[3]);
            path.step('h', -r[2]);
            path.close();
        }
        if (open) try o.text("\"/>\n");
    }

    fn polylines(self: *Writer, list: []const scene.Command, comptime places: u8) !void {
        const o = &self.out;
        const first = &list[0].polyline;
        if (!common.usableWidth(first.width)) return;
        const reach = common.strokeReach(first);
        const area = if (first.clip) |c| common.intersect(c, self.grid.canvas) orelse return else self.grid.canvas;

        var clipped = false;
        var visible = false;
        var points: usize = 0;
        for (list) |*command| {
            const box = common.grow(common.bounds(command.polyline.xs, command.polyline.ys), reach);
            if (!common.overlaps(box, area)) continue;
            visible = true;
            points += command.polyline.xs.len;
            if (first.clip) |c| clipped = clipped or !common.contains(c, box);
        }
        if (!visible) return;

        const clip_id: ?usize = if (clipped) try self.clipId(first.clip.?) else null;
        const dash = common.usableDash(first.dash);
        // With many points there may be several paths, which then share their attributes.
        const grouped = points > 200;
        var sink: StrokeSink(places) = .{
            .path = .{ .out = o },
            .splitter = .init(self.grid),
            .grouped = grouped,
            .scale = self.grid.scale,
            .period = if (dash.len > 0) common.dashPeriod(dash) else 0,
        };
        try o.text(if (grouped) "<g" else "<path");
        if (clip_id) |id| try o.print(" clip-path=\"url(#c{d})\"", .{id});
        try o.text(" fill=\"none\"");
        try self.paint("stroke", first.color);
        try self.attribute("stroke-width", first.width);
        if (first.join == .round) try o.text(" stroke-linejoin=\"round\"");
        if (dash.len > 0) {
            try o.text(" stroke-dasharray=\"");
            for (dash, 0..) |length, i| {
                if (i > 0) o.byte(' ');
                try o.number(length);
            }
            try o.text("\"");
        }
        try o.text(if (grouped) ">\n<path d=\"" else " d=\"");
        for (list) |*command| {
            const line = &command.polyline;
            const box = common.bounds(line.xs, line.ys);
            if (!common.overlaps(common.grow(box, reach), area)) continue;
            try common.trace(&sink, line, box, self.grid);
        }
        try o.text(if (grouped) "\"/>\n</g>\n" else "\"/>\n");
    }

    fn clipId(self: *Writer, rect: geom.Rect) !usize {
        for (self.clips.items, 0..) |known, i| if (common.sameClip(known, rect)) return i;
        try self.clips.append(self.gpa, rect);
        const id = self.clips.items.len - 1;
        const o = &self.out;
        const r = common.intersect(rect, self.grid.canvas) orelse self.grid.canvas;
        try o.print("<clipPath id=\"c{d}\"><rect", .{id});
        try self.attribute("x", r.x0);
        try self.attribute("y", r.y0);
        try self.attribute("width", r.x1 - r.x0);
        try self.attribute("height", r.y1 - r.y0);
        try o.text("/></clipPath>\n");
        return id;
    }

    fn markers(self: *Writer, m: *const scene.Markers, comptime places: u8) !void {
        if (!common.usableWidth(m.size)) return;
        const o = &self.out;
        const filled = m.shape == .filled_circle or m.shape == .filled_square;
        const stroke = if (std.math.isFinite(m.stroke_width)) std.math.clamp(m.stroke_width, 0, m.size) else 0;
        if (!filled and stroke == 0) return;
        const shape: Shape = .init(m, stroke, self.grid, places);
        const area = common.grow(self.grid.canvas, m.size / 2);
        const len = @min(m.xs.len, m.ys.len);
        var open = false;
        var i: usize = 0;
        while (true) {
            var block: [markers_per_path][2]i64 = undefined;
            var count: usize = 0;
            while (i < len and count < block.len) : (i += 1) {
                const x = m.xs[i];
                const y = m.ys[i];
                // False for NaN.
                if (!(x > area.x0 and x < area.x1 and y > area.y0 and y < area.y1)) continue;
                block[count] = .{ self.grid.at(x), self.grid.at(y) };
                count += 1;
            }
            if (count == 0) break;
            if (!open) {
                // A filled circle is the round cap of a line without length, a filled square is a
                // line as long as it is wide. Both are short to write and fast to draw.
                try o.text("<g fill=\"none\"");
                try self.paint("stroke", m.color);
                try self.attribute("stroke-width", if (filled) m.size else stroke);
                if (m.shape == .filled_circle) try o.text(" stroke-linecap=\"round\"");
                try o.text(">\n");
                open = true;
            }
            try o.text("<path d=\"");
            try o.reserveAtLeast(count * Shape.room);
            o.n += shape.drawAll(places, block[0..count], o.buf[o.n..]);
            try o.text("\"/>\n");
        }
        if (open) try o.text("</g>\n");
    }

    fn polygon(self: *Writer, p: *const scene.Polygon, comptime places: u8) !void {
        const area = if (p.clip) |c| common.intersect(c, self.grid.canvas) orelse return else self.grid.canvas;
        const points = try common.clipPolygon(self.gpa, p.points, area);
        if (points.len < 3) return;
        const o = &self.out;
        try o.text("<path");
        try self.paint("fill", p.color);
        try o.text(" d=\"");
        var path: PathData(places) = .{ .out = o };
        try o.reserve();
        path.move(self.grid.at(points[0][0]), self.grid.at(points[0][1]));
        for (points[1..]) |q| {
            try o.reserve();
            path.line(self.grid.at(q[0]), self.grid.at(q[1]));
        }
        try o.text("z\"/>\n");
    }

    fn text(self: *Writer, t: *const scene.Text) !void {
        const o = &self.out;
        // Neighboring runs of real text share one element, so they are selected together.
        var open = false;
        for (t.runs) |*run| {
            if (!common.usableRun(t, run)) continue;
            if (run.font.face == null) {
                if (open) try o.text("</text>\n");
                open = false;
                try self.drawnRun(t, run);
                continue;
            }
            if (run.text.len == 0) continue;
            try o.text(if (open) "<tspan" else "<text");
            try self.attribute("x", t.x + run.dx);
            try self.attribute("y", t.y + run.dy);
            try self.fontAttributes(.of(run), self.root);
            if (!open) {
                if (!t.color.eql(.black)) try self.paint("fill", t.color);
                if (rotationOf(t) != 0) {
                    try o.text(" transform=\"rotate(");
                    try o.number(-rotationOf(t));
                    o.byte(' ');
                    try o.number(t.x);
                    o.byte(' ');
                    try o.number(t.y);
                    try o.text(")\"");
                }
            }
            if (needsPreserve(run.text)) try o.text(" xml:space=\"preserve\"");
            try o.text(">");
            try escape(o, run.text);
            if (open) try o.text("</tspan>");
            open = true;
        }
        if (open) try o.text("</text>\n");
    }

    /// A run in the built-in font, which no viewer has.
    fn drawnRun(self: *Writer, t: *const scene.Text, run: *const font.Run) !void {
        const o = &self.out;
        try o.text("<g");
        if (!t.color.eql(.black)) try self.paint("fill", t.color);
        try o.text(" transform=\"translate(");
        try o.number(t.x);
        o.byte(' ');
        try o.number(t.y);
        try o.text(")");
        if (rotationOf(t) != 0) {
            try o.text("rotate(");
            try o.number(-rotationOf(t));
            try o.text(")");
        }
        if (run.dx != 0 or run.dy != 0) {
            try o.text("translate(");
            try o.number(run.dx);
            o.byte(' ');
            try o.number(run.dy);
            try o.text(")");
        }
        try o.print("scale({d})\">", .{roundTo(@as(f64, run.size) / common.em, 1e7)});
        for (run.glyphs) |g| {
            const index = self.glyphs.get(.{ .font = run.font, .id = g.id }) orelse continue;
            try o.print("<use xlink:href=\"#g{d}\"", .{index});
            const x = std.math.clamp(common.finiteOr(g.x, 0), -1e6, 1e6) / run.size * common.em;
            if (x != 0) try self.attribute("x", @round(x));
            try o.text("/>");
        }
        try o.text("</g>\n");
    }

    /// Defines every glyph of the built-in font that the scene uses, in 1/1000 em with y down.
    fn glyphOutlines(self: *Writer, s: *const scene.Scene) !void {
        var path: geom.Path = .{};
        var sink: GlyphSink = .{ .out = &self.out };
        for (s.commands.items) |*command| {
            if (command.* != .text) continue;
            for (command.text.runs) |*run| {
                if (run.font.face != null or !common.usableRun(&command.text, run)) continue;
                for (run.glyphs) |g| try self.glyphs.add(self.gpa, .{ .font = run.font, .id = g.id }, &path, &sink);
            }
        }
        if (self.glyphs.count > 0) try self.out.text("</defs>\n");
    }

    fn fontAttributes(self: *Writer, style: TextStyle, inherited: ?TextStyle) !void {
        const o = &self.out;
        if (inherited == null or !style.sameFont(inherited.?)) {
            try o.text(" font-family=\"");
            try family(o, font.familyName(style.font));
            try o.text("\"");
        }
        const weight = if (inherited) |i| i.font.weight else 400;
        if (style.font.weight != weight) try self.attribute("font-weight", @floatFromInt(style.font.weight));
        const italic = if (inherited) |i| i.font.italic else false;
        if (style.font.italic != italic) try o.text(if (style.font.italic) " font-style=\"italic\"" else " font-style=\"normal\"");
        if (inherited == null or style.size != inherited.?.size) try self.attribute("font-size", style.size);
    }

    fn attribute(self: *Writer, comptime name: []const u8, value: f64) !void {
        try self.out.text(" " ++ name ++ "=\"");
        try self.out.number(value);
        self.out.byte('"');
    }

    fn paint(self: *Writer, comptime name: []const u8, c: geom.Color) !void {
        const o = &self.out;
        try o.text(" " ++ name ++ "=\"#");
        const hex = std.fmt.bytesToHex([3]u8{ c.r, c.g, c.b }, .lower);
        if (hex[0] == hex[1] and hex[2] == hex[3] and hex[4] == hex[5]) {
            try o.text(&.{ hex[0], hex[2], hex[4], '"' });
        } else {
            try o.text(&hex);
            try o.text("\"");
        }
    }
};

/// Path data with relative coordinates. Inputs are multiples of 1 / 10^places.
fn PathData(comptime places: u8) type {
    return struct {
        const Self = @This();

        out: *Out,
        x: i64 = 0,
        y: i64 = 0,
        start_x: i64 = 0,
        start_y: i64 = 0,
        started: bool = false,
        /// Last command letter. A command can be left out when it repeats.
        command: u8 = 0,
        /// The output ends with a number.
        after_number: bool = false,
        /// That number has a decimal point, so that another one starts a new number.
        after_point: bool = false,

        const unit = std.math.pow(u64, 10, places);

        inline fn letter(p: *Self, c: u8) void {
            if (p.command == c) return;
            p.out.byte(c);
            p.command = c;
            p.after_number = false;
        }

        inline fn number(p: *Self, value: i64) void {
            const o = p.out;
            const size = @abs(value);
            const negative = value < 0;
            // A number that starts with its decimal point needs no space after one that has a point.
            const starts_with_point = size < unit and size != 0;
            const space = p.after_number and !(p.after_point and starts_with_point);
            o.buf[o.n] = if (negative) '-' else ' ';
            o.n += @intFromBool(negative or space);
            p.after_point = o.decimal(size, places);
            p.after_number = true;
        }

        /// The first one in a path is absolute.
        inline fn move(p: *Self, x: i64, y: i64) void {
            p.command = 0;
            p.letter(if (p.started) 'm' else 'M');
            p.started = true;
            p.number(x - p.x);
            p.number(y - p.y);
            p.x = x;
            p.y = y;
            p.start_x = x;
            p.start_y = y;
        }

        inline fn line(p: *Self, x: i64, y: i64) void {
            const dx = x - p.x;
            const dy = y - p.y;
            if (dy == 0) return p.step('h', dx);
            if (dx == 0) return p.step('v', dy);
            p.letter('l');
            p.number(dx);
            p.number(dy);
            p.x = x;
            p.y = y;
        }

        /// A horizontal ('h') or vertical ('v') line.
        inline fn step(p: *Self, c: u8, length: i64) void {
            p.letter(c);
            p.number(length);
            if (c == 'h') p.x += length else p.y += length;
        }

        inline fn close(p: *Self) void {
            p.letter('z');
            p.x = p.start_x;
            p.y = p.start_y;
        }

        /// A circle with radius `r` that starts at its leftmost point.
        inline fn circle(p: *Self, r: i64) void {
            p.letter('a');
            p.number(r);
            p.number(r);
            // One arc that ends a unit before the start. Closing the path fills the rest.
            p.out.buf[p.out.n..][0..6].* = " 0 1 1".*;
            p.out.n += 6;
            p.after_point = false;
            p.number(0);
            p.number(1);
            p.close();
        }
    };
}

/// Receives the lines of one group of polylines.
fn StrokeSink(comptime places: u8) type {
    return struct {
        const Self = @This();

        path: PathData(places),
        splitter: common.Splitter,
        /// Several paths may be written.
        grouped: bool,
        scale: f64,
        /// Length of the dash pattern in pixels, zero for a solid line.
        period: f64,
        /// Drawn since the line's start, in pixels. Only kept for dashed lines.
        length: f64 = 0,
        /// Segments since the line's start. Negative once the line is spread over two paths.
        segments: i32 = 0,

        pub inline fn move(s: *Self, x: i64, y: i64) !void {
            s.finish();
            try s.path.out.reserve();
            s.path.move(x, y);
            s.length = 0;
        }

        /// Ends a line. One that returns to its start is closed, so its first corner is drawn like the others.
        pub inline fn finish(s: *Self) void {
            if (s.segments > 2 and s.path.x == s.path.start_x and s.path.y == s.path.start_y) s.path.close();
            s.segments = 0;
        }

        pub inline fn line(s: *Self, x: i64, y: i64) !void {
            try s.path.out.reserve();
            const from_x = s.path.x;
            const from_y = s.path.y;
            s.path.line(x, y);
            if (s.segments >= 0) s.segments +|= 1;
            if (s.splitter.add(y - from_y) and s.grouped) {
                @branchHint(.unlikely);
                try s.split(from_x, from_y, x, y);
            }
            if (s.period > 0) s.length += std.math.hypot(@as(f64, @floatFromInt(x - from_x)), @as(f64, @floatFromInt(y - from_y))) / s.scale;
        }

        /// Starts a new path with the segment that was written last.
        fn split(s: *Self, from_x: i64, from_y: i64, x: i64, y: i64) !void {
            const o = s.path.out;
            try o.text("\"/>\n<path");
            if (s.period > 0) {
                try o.text(" stroke-dashoffset=\"");
                try o.number(@mod(s.length, s.period));
                try o.text("\"");
            }
            try o.text(" d=\"");
            try o.reserve();
            s.path = .{ .out = o };
            s.path.move(from_x, from_y);
            s.path.line(x, y);
            s.segments = -1;
        }
    };
}

/// A marker as path data. All markers of a group differ only in where they start.
const Shape = struct {
    /// From the marker's center to the start of its path.
    start: [2]i64,
    /// From the start of the path to its end.
    end: [2]i64,
    buf: [tail_len]u8 = undefined,
    len: usize,

    const tail_len = 128;

    fn init(m: *const scene.Markers, stroke: f32, g: Grid, comptime places: u8) Shape {
        // Of the center line of an outline.
        const size = switch (m.shape) {
            .circle, .square => m.size - stroke,
            .filled_circle, .filled_square, .plus => m.size,
        };
        const half: i64 = @max(1, g.at(size / 2));
        const full = 2 * half;
        const start: [2]i64 = switch (m.shape) {
            .filled_circle => .{ 0, 0 },
            .square => .{ -half, -half },
            .circle, .filled_square, .plus => .{ -half, 0 },
        };
        var buf: [tail_len]u8 = undefined;
        var out: Out = .{ .w = undefined, .buf = &buf };
        var path: PathData(places) = .{ .out = &out };
        switch (m.shape) {
            .circle => path.circle(half),
            .filled_circle => path.step('h', 0),
            .filled_square => path.step('h', full),
            .square => {
                path.step('h', full);
                path.step('v', full);
                path.step('h', -full);
                path.close();
            },
            .plus => {
                path.step('h', full);
                path.started = true;
                path.move(half, -half);
                path.step('v', full);
            },
        }
        return .{ .start = start, .end = .{ path.x, path.y }, .buf = buf, .len = out.n };
    }

    /// Bytes one marker needs at most: a tail and a move.
    const room = tail_len + 64;

    /// Writes the path data of some markers. Returns its length.
    fn drawAll(s: *const Shape, comptime places: u8, centers: []const [2]i64, buf: []u8) usize {
        // These stay in registers, because nothing else gets their address.
        var out: Out = .{ .w = undefined, .buf = buf };
        var path: PathData(places) = .{ .out = &out };
        for (centers, 0..) |c, i| {
            if (i > 0 and c[0] == centers[i - 1][0] and c[1] == centers[i - 1][1]) continue;
            path.move(c[0] + s.start[0], c[1] + s.start[1]);
            // Fixed size copies, since nearly all tails are short.
            var at: usize = 0;
            while (at < s.len) : (at += 16) out.buf[out.n + at ..][0..16].* = s.buf[at..][0..16].*;
            out.n += s.len;
            path.x += s.end[0];
            path.y += s.end[1];
        }
        return out.n;
    }
};

const GlyphSink = struct {
    out: *Out,

    pub fn glyph(s: *GlyphSink, index: u32, path: *const geom.Path) !void {
        const o = s.out;
        if (index == 0) try o.text("<defs>\n");
        try o.print("<path id=\"g{d}\" d=\"", .{index});
        var data: PathData(0) = .{ .out = o };
        var rest: []const geom.Point = path.points.items;
        for (path.verbs.items) |verb| {
            const count: usize = switch (verb) {
                .move, .line => 1,
                .quad => 2,
                .cubic => 3,
                .close => 0,
            };
            if (rest.len < count) break;
            try o.reserve();
            var q: [3][2]i64 = undefined;
            for (rest[0..count], q[0..count]) |p, *to| to.* = .{ common.emUnits(p.x), -common.emUnits(p.y) };
            switch (verb) {
                .move => data.move(q[0][0], q[0][1]),
                .line => data.line(q[0][0], q[0][1]),
                .close => data.close(),
                .quad, .cubic => {
                    data.letter(if (verb == .quad) 'q' else 'c');
                    const from = [2]i64{ data.x, data.y };
                    for (q[0..count]) |p| {
                        data.number(p[0] - from[0]);
                        data.number(p[1] - from[1]);
                    }
                    data.x = q[count - 1][0];
                    data.y = q[count - 1][1];
                },
            }
            rest = rest[count..];
        }
        try o.text("\"/>\n");
    }
};

const TextStyle = struct {
    font: *const font.Font,
    size: f32,

    fn of(run: *const font.Run) TextStyle {
        return .{ .font = run.font, .size = run.size };
    }
    fn sameFont(a: TextStyle, b: TextStyle) bool {
        return a.font == b.font or std.mem.eql(u8, a.font.family, b.font.family);
    }
};

/// The style most runs have, among the first few different ones.
fn commonStyle(s: *const scene.Scene) ?TextStyle {
    var styles: [8]TextStyle = undefined;
    var counts: [8]usize = undefined;
    var n: usize = 0;
    for (s.commands.items) |*command| {
        if (command.* != .text) continue;
        next: for (command.text.runs) |*run| {
            if (run.font.face == null or !common.usableRun(&command.text, run)) continue;
            const style: TextStyle = .of(run);
            for (styles[0..n], counts[0..n]) |known, *count| {
                if (known.font == style.font and known.size == style.size) {
                    count.* += 1;
                    continue :next;
                }
            }
            if (n == styles.len) continue;
            styles[n] = style;
            counts[n] = 1;
            n += 1;
        }
    }
    if (n == 0) return null;
    return styles[std.mem.indexOfMax(usize, counts[0..n])];
}

fn usesBuiltInFont(s: *const scene.Scene) bool {
    for (s.commands.items) |*command| {
        if (command.* != .text) continue;
        for (command.text.runs) |*run| if (run.font.face == null) return true;
    }
    return false;
}

fn rotationOf(t: *const scene.Text) f64 {
    return common.finiteOr(t.rotation, 0);
}

fn roundTo(value: f64, scale: f64) f64 {
    return @round(value * scale) / scale;
}

/// A family name as a quoted CSS string, followed by the generic family that is closest to it.
fn family(o: *Out, name: []const u8) !void {
    const generic = genericFamily(name);
    if (name.len > 0 and !std.ascii.eqlIgnoreCase(name, generic)) {
        try o.text("'");
        var rest = name;
        while (std.mem.indexOfAny(u8, rest, "'\\")) |i| {
            try escape(o, rest[0..i]);
            try o.text(&.{ '\\', rest[i] });
            rest = rest[i + 1 ..];
        }
        try escape(o, rest);
        try o.text("',");
    }
    try o.text(generic);
}

fn genericFamily(name: []const u8) []const u8 {
    const has = std.ascii.findIgnoreCase;
    for ([_][]const u8{ "mono", "courier", "consol", "typewriter" }) |part| if (has(name, part) != null) return "monospace";
    if (has(name, "sans") != null) return "sans-serif";
    for ([_][]const u8{ "serif", "times", "roman", "georgia", "garamond", "palatino", "cambria" }) |part| {
        if (has(name, part) != null) return "serif";
    }
    return "sans-serif";
}

/// XML removes spaces at the ends and joins repeated ones unless told otherwise.
fn needsPreserve(text: []const u8) bool {
    if (text.len == 0) return false;
    return isSpace(text[0]) or isSpace(text[text.len - 1]) or blk: {
        for (text[0 .. text.len - 1], text[1..]) |a, b| if (isSpace(a) and isSpace(b)) break :blk true;
        break :blk false;
    };
}

fn isSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

/// Text for an XML element or attribute. Line breaks and tabs become spaces. Characters that XML does not
/// allow and bytes that are not UTF-8 become U+FFFD.
fn escape(o: *Out, text: []const u8) !void {
    const replacement = "\u{FFFD}";
    var i: usize = 0;
    var plain: usize = 0;
    while (i < text.len) {
        const c = text[i];
        var len: usize = 1;
        const with: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\t'...'\r' => " ",
            0...8, 14...31, 127 => replacement,
            0x80...0xff => blk: {
                len = std.unicode.utf8ByteSequenceLength(c) catch break :blk replacement;
                if (text.len - i < len) {
                    len = 1;
                    break :blk replacement;
                }
                const code = std.unicode.utf8Decode(text[i..][0..len]) catch {
                    len = 1;
                    break :blk replacement;
                };
                // Not characters, or C1 controls.
                if (code & 0xfffe == 0xfffe or code < 0xa0) break :blk replacement;
                i += len;
                continue;
            },
            else => {
                i += 1;
                continue;
            },
        };
        try o.text(text[plain..i]);
        try o.text(with);
        i += len;
        plain = i;
    }
    try o.text(text[plain..]);
}
