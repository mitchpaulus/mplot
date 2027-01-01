//! Writes a scene as an Encapsulated PostScript file (EPSF-3.0, language level 2).
//! Text is drawn as outlines, so the file needs no fonts. The same scene always gives the same bytes.
//!
//! Coordinates are whole numbers: one unit is the smallest step of the output grid, with y down as in the scene.
const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const font = @import("font.zig");
const common = @import("svg_common.zig");
const Out = common.Out;
const Grid = common.Grid;

const Error = Allocator.Error || std.Io.Writer.Error;

/// Document conventions allow 255 characters per line.
const wrap_column = 200;

/// Markers stroked at once. Long paths are slow to draw where markers overlap.
const markers_per_path = 100;

const prolog =
    \\/mplotdict 64 dict def
    \\mplotdict begin
    \\/m /moveto load def
    \\/r /rmoveto load def
    \\/l /rlineto load def
    \\/c /rcurveto load def
    \\/h /closepath load def
    \\/s /stroke load def
    \\/f /fill load def
    \\/b /rectfill load def
    \\/w /setlinewidth load def
    \\/d /setdash load def
    \\/q /gsave load def
    \\/Q /grestore load def
    \\/g /setgray load def
    \\/k /setrgbcolor load def
    \\/t /translate load def
    \\
;

pub fn write(gpa: Allocator, s: *const scene.Scene, w: *std.Io.Writer) Error!void {
    var writer: Writer = .{ .gpa = gpa, .out = try .init(gpa, w), .grid = .init(s) };
    try writer.header(s);
    try writer.commands(s);
    try writer.out.text("Q\nshowpage\n%%Trailer\nend\n%%EOF\n");
    try writer.out.flush();
}

const Writer = struct {
    gpa: Allocator,
    out: Out,
    grid: Grid,
    glyphs: common.Glyphs = .{},
    color: ?geom.Color = null,
    line_width: f32 = 0,
    dashed: bool = false,
    /// Line join of the current graphics state. Zero is a miter join.
    join: scene.Join = .miter,

    fn header(self: *Writer, s: *const scene.Scene) !void {
        const o = &self.out;
        const points = 72 / common.pixelsPerInch(s);
        const width = @as(f64, @floatFromInt(s.width)) * points;
        const height = @as(f64, @floatFromInt(s.height)) * points;
        try o.text("%!PS-Adobe-3.0 EPSF-3.0\n");
        try o.print("%%BoundingBox: 0 0 {d} {d}\n", .{ roundUp(width), roundUp(height) });
        try o.print("%%HiResBoundingBox: 0 0 {d:.4} {d:.4}\n", .{ width, height });
        try o.text("%%Creator: mplot\n%%LanguageLevel: 2\n%%Pages: 1\n%%EndComments\n%%BeginProlog\n");
        try o.text(prolog);
        try self.glyphProcedures(s);
        try o.text("end\n%%EndProlog\n%%Page: 1 1\nmplotdict begin\nq\n");
        const unit = points / self.grid.scale;
        try o.print("0 {d:.4} t {d:.9} {d:.9} scale\n", .{ height, unit, -unit });
        // Nothing may be drawn outside the bounding box.
        try self.integers(.{ 0, 0, self.grid.at(self.grid.canvas.x1), self.grid.at(self.grid.canvas.y1) });
        try o.print("rectclip {d} setmiterlimit\n", .{common.miter_limit});
        try self.setColor(s.background);
        try self.integers(.{ 0, 0, self.grid.at(self.grid.canvas.x1), self.grid.at(self.grid.canvas.y1) });
        try o.text("b\n");
    }

    fn commands(self: *Writer, s: *const scene.Scene) !void {
        const list = s.commands.items;
        var i: usize = 0;
        while (i < list.len) {
            const start = i;
            i += 1;
            switch (list[start]) {
                .fill_rect => |*r| {
                    const v = common.visibleRect(r.rect, r.clip, self.grid) orelse continue;
                    try self.setColor(r.color);
                    try self.integers(v);
                    try self.out.text("b\n");
                },
                .polyline => |*first| {
                    while (i < list.len and list[i] == .polyline and common.sameStroke(first, &list[i].polyline)) i += 1;
                    try self.polylines(list[start..i]);
                },
                .markers => |*m| try self.markers(m),
                .polygon => |*p| try self.polygon(p),
                .text => |*t| try self.text(t),
            }
        }
    }

    fn polylines(self: *Writer, list: []const scene.Command) !void {
        const o = &self.out;
        const first = &list[0].polyline;
        if (!common.usableWidth(first.width)) return;
        const reach = common.strokeReach(first);
        const area = if (first.clip) |c| common.intersect(c, self.grid.canvas) orelse return else self.grid.canvas;
        const dash = common.usableDash(first.dash);

        var clipped = false;
        var visible = false;
        for (list) |*command| {
            const box = common.grow(common.bounds(command.polyline.xs, command.polyline.ys), reach);
            if (!common.overlaps(box, area)) continue;
            visible = true;
            if (first.clip) |c| clipped = clipped or !common.contains(c, box);
        }
        if (!visible) return;

        try self.setColor(first.color);
        try self.setLineWidth(first.width);
        if (first.join != self.join) try o.text(if (first.join == .round) "1 setlinejoin\n" else "0 setlinejoin\n");
        self.join = first.join;
        if (clipped) {
            const r = common.visibleRect(area, null, self.grid) orelse return;
            try o.text("q ");
            try self.integers(r);
            try o.text("rectclip\n");
        }
        var sink: StrokeSink = .{
            .out = o,
            .splitter = .init(self.grid),
            .dash = dash,
            .scale = self.grid.scale,
            .period = if (dash.len > 0) common.dashPeriod(dash) else 0,
        };
        if (dash.len > 0) try sink.setDash(0);
        for (list) |*command| {
            const line = &command.polyline;
            const box = common.bounds(line.xs, line.ys);
            if (!common.overlaps(common.grow(box, reach), area)) continue;
            try common.trace(&sink, line, box, self.grid);
        }
        try o.text("s\n");
        if (clipped) try o.text("Q\n") else if (dash.len > 0) try o.text("[] 0 d\n");
    }

    fn markers(self: *Writer, m: *const scene.Markers) !void {
        if (!common.usableWidth(m.size)) return;
        const o = &self.out;
        const filled = m.shape == .filled_circle or m.shape == .filled_square;
        const stroke = if (std.math.isFinite(m.stroke_width)) std.math.clamp(m.stroke_width, 0, m.size) else 0;
        if (!filled and stroke == 0) return;
        const area = common.grow(self.grid.canvas, m.size / 2);
        const len = @min(m.xs.len, m.ys.len);
        var previous: ?[2]i64 = null;
        var count: usize = 0;
        for (m.xs[0..len], m.ys[0..len]) |x, y| {
            // False for NaN.
            if (!(x > area.x0 and x < area.x1 and y > area.y0 and y < area.y1)) continue;
            const at = [2]i64{ self.grid.at(x), self.grid.at(y) };
            if (previous) |p| {
                if (p[0] == at[0] and p[1] == at[1]) continue;
            } else {
                try self.setColor(m.color);
                try self.setLineWidth(if (filled) m.size else stroke);
                if (m.shape == .filled_circle) try o.text("1 setlinecap\n");
                try self.markerProcedure(m, stroke);
            }
            if (count == markers_per_path) {
                try o.text("s\n");
                count = 0;
            }
            try separate(o);
            if (count == 0) {
                o.integer(at[0]);
                o.byte(' ');
                o.integer(at[1]);
                o.buf[o.n..][0..10].* = " m 0 0 p ".* ++ " ".*;
                o.n += 9;
            } else {
                o.integer(at[0] - previous.?[0]);
                o.byte(' ');
                o.integer(at[1] - previous.?[1]);
                o.buf[o.n..][0..3].* = " p ".*;
                o.n += 3;
            }
            count += 1;
            previous = at;
        }
        if (count > 0) try o.text("s\n");
        if (previous != null and m.shape == .filled_circle) try o.text("0 setlinecap\n");
    }

    /// Defines `p`, which takes the distance from the last marker's center and adds a marker to the path.
    /// It leaves the current point at the center.
    fn markerProcedure(self: *Writer, m: *const scene.Markers, stroke: f32) !void {
        const size = switch (m.shape) {
            .circle, .square => m.size - stroke,
            .filled_circle, .filled_square, .plus => m.size,
        };
        const a: i64 = @max(1, self.grid.at(size / 2));
        const o = &self.out;
        switch (m.shape) {
            // A round cap on a line without length is a filled circle.
            .filled_circle => try o.text("/p {r 0 0 l}"),
            // A line as long as it is wide is a filled square.
            .filled_square => try o.print("/p {{r {d} 0 r {d} 0 l {d} 0 r}}", .{ -a, 2 * a, -a }),
            .square => try o.print("/p {{r {d} {d} r {d} 0 l 0 {d} l {d} 0 l h {d} {d} r}}", .{ -a, -a, 2 * a, 2 * a, -2 * a, a, a }),
            .plus => try o.print("/p {{r {d} 0 r {d} 0 l {d} {d} r 0 {d} l 0 {d} r}}", .{ -a, 2 * a, -a, -a, 2 * a, -a }),
            .circle => try o.print("/p {{r currentpoint {d} 0 r 2 copy {d} 0 360 arc h m}}", .{ a, a }),
        }
        try o.text(" bind def\n");
    }

    fn polygon(self: *Writer, p: *const scene.Polygon) !void {
        const area = if (p.clip) |c| common.intersect(c, self.grid.canvas) orelse return else self.grid.canvas;
        const points = try common.clipPolygon(self.gpa, p.points, area);
        if (points.len < 3) return;
        try self.setColor(p.color);
        var last = [2]i64{ self.grid.at(points[0][0]), self.grid.at(points[0][1]) };
        try self.integers(last);
        try self.out.text("m ");
        for (points[1..]) |q| {
            const at = [2]i64{ self.grid.at(q[0]), self.grid.at(q[1]) };
            try pair(&self.out, at[0] - last[0], at[1] - last[1], 'l');
            last = at;
        }
        try self.out.text("h f\n");
    }

    fn text(self: *Writer, t: *const scene.Text) !void {
        const o = &self.out;
        for (t.runs) |*run| {
            if (!common.usableRun(t, run)) continue;
            var open = false;
            var at: i64 = 0;
            for (run.glyphs) |g| {
                const index = self.glyphs.get(.{ .font = run.font, .id = g.id }) orelse continue;
                if (!open) {
                    try self.setColor(t.color);
                    try o.text("q ");
                    try self.integers(.{ self.grid.at(t.x), self.grid.at(t.y) });
                    try o.text("t ");
                    const angle = common.finiteOr(t.rotation, 0);
                    if (angle != 0) {
                        try o.number(-angle);
                        try o.text(" rotate ");
                    }
                    if (run.dx != 0 or run.dy != 0) {
                        try self.integers(.{ self.grid.at(run.dx), self.grid.at(run.dy) });
                        try o.text("t ");
                    }
                    const scale = @as(f64, run.size) * self.grid.scale / common.em;
                    try o.print("{d:.6} {d:.6} scale\n", .{ scale, -scale });
                    open = true;
                }
                const x = common.quantize(std.math.clamp(common.finiteOr(g.x, 0), -1e6, 1e6) / run.size, common.em);
                try separate(o);
                if (x != at) {
                    o.integer(x - at);
                    try o.text(" 0 t ");
                    at = x;
                }
                try o.print("G{d} ", .{index});
            }
            if (open) try o.text("Q\n");
        }
    }

    /// Defines one procedure for each glyph that the scene uses. It fills the outline at the origin.
    fn glyphProcedures(self: *Writer, s: *const scene.Scene) !void {
        var path: geom.Path = .{};
        var sink: GlyphSink = .{ .out = &self.out };
        for (s.commands.items) |*command| {
            if (command.* != .text) continue;
            for (command.text.runs) |*run| {
                if (!common.usableRun(&command.text, run)) continue;
                for (run.glyphs) |g| try self.glyphs.add(self.gpa, .{ .font = run.font, .id = g.id }, &path, &sink);
            }
        }
    }

    fn setColor(self: *Writer, c: geom.Color) !void {
        if (self.color) |now| if (now.eql(c)) return;
        self.color = c;
        const o = &self.out;
        if (c.r == c.g and c.g == c.b) {
            try o.number(@as(f64, c.r) / 255);
            return o.text(" g\n");
        }
        for ([_]u8{ c.r, c.g, c.b }) |v| {
            try o.number(@as(f64, v) / 255);
            o.byte(' ');
        }
        try o.text("k\n");
    }

    fn setLineWidth(self: *Writer, width: f32) !void {
        if (self.line_width == width) return;
        self.line_width = width;
        try self.out.number(width * self.grid.scale);
        try self.out.text(" w\n");
    }

    fn integers(self: *Writer, values: anytype) !void {
        try separate(&self.out);
        inline for (values) |v| {
            self.out.integer(v);
            self.out.byte(' ');
        }
    }
};

fn roundUp(value: f64) f64 {
    // A size that is whole apart from rounding stays as it is.
    return @ceil(value - 1e-6);
}

/// Makes room for a few numbers and starts a new line when this one is long. Call it between two tokens.
inline fn separate(o: *Out) !void {
    try o.reserve();
    if (o.column() > wrap_column) try o.newline();
}

inline fn pair(o: *Out, x: i64, y: i64, operator: u8) !void {
    try separate(o);
    o.integer(x);
    o.byte(' ');
    o.integer(y);
    o.buf[o.n..][0..3].* = .{ ' ', operator, ' ' };
    o.n += 3;
}

/// Receives the lines of one group of polylines.
const StrokeSink = struct {
    out: *Out,
    splitter: common.Splitter,
    dash: []const f32,
    scale: f64,
    /// Length of the dash pattern in pixels, zero for a solid line.
    period: f64,
    /// Drawn since the line's start, in pixels. Only kept for dashed lines.
    length: f64 = 0,
    /// The dash pattern starts somewhere else than at its beginning.
    shifted: bool = false,
    x: i64 = 0,
    y: i64 = 0,
    start: [2]i64 = .{ 0, 0 },
    /// Segments since the line's start. Negative once the line is spread over two paths.
    segments: i32 = 0,

    pub fn move(s: *StrokeSink, x: i64, y: i64) !void {
        s.finish();
        if (s.shifted) {
            try s.out.text("s\n");
            try s.setDash(0);
        }
        try pair(s.out, x, y, 'm');
        s.x = x;
        s.y = y;
        s.start = .{ x, y };
        s.length = 0;
    }

    pub inline fn line(s: *StrokeSink, x: i64, y: i64) !void {
        const dx = x - s.x;
        const dy = y - s.y;
        try pair(s.out, dx, dy, 'l');
        if (s.segments >= 0) s.segments +|= 1;
        if (s.splitter.add(dy)) {
            @branchHint(.unlikely);
            try s.out.text("s\n");
            if (s.period > 0) try s.setDash(@mod(s.length, s.period));
            try pair(s.out, s.x, s.y, 'm');
            try pair(s.out, dx, dy, 'l');
            s.segments = -1;
        }
        if (s.period > 0) s.length += std.math.hypot(@as(f64, @floatFromInt(dx)), @as(f64, @floatFromInt(dy))) / s.scale;
        s.x = x;
        s.y = y;
    }

    /// Ends a line. One that returns to its start is closed, so its first corner is drawn like the others.
    pub fn finish(s: *StrokeSink) void {
        if (s.segments > 2 and s.x == s.start[0] and s.y == s.start[1]) {
            s.out.buf[s.out.n..][0..2].* = "h ".*;
            s.out.n += 2;
        }
        s.segments = 0;
    }

    fn setDash(s: *StrokeSink, offset: f64) !void {
        try separate(s.out);
        s.out.byte('[');
        for (s.dash) |length| {
            try separate(s.out);
            try s.out.number(length * s.scale);
            s.out.byte(' ');
        }
        try s.out.text("] ");
        try s.out.number(offset * s.scale);
        try s.out.text(" d\n");
        s.shifted = offset != 0;
    }
};

const GlyphSink = struct {
    out: *Out,

    pub fn glyph(s: *GlyphSink, index: u32, path: *const geom.Path) !void {
        const o = s.out;
        try o.print("/G{d} {{", .{index});
        // Relative to the last point, and for the first one to the origin.
        try o.text("0 0 m ");
        var at = [2]i64{ 0, 0 };
        var start = at;
        // Quadratic curves are raised to cubic ones from the exact points.
        var exact: geom.Point = .{ .x = 0, .y = 0 };
        var exact_start = exact;
        var rest: []const geom.Point = path.points.items;
        for (path.verbs.items) |verb| {
            const count: usize = switch (verb) {
                .move, .line => 1,
                .quad => 2,
                .cubic => 3,
                .close => 0,
            };
            if (rest.len < count) break;
            switch (verb) {
                .move, .line => {
                    const p = [2]i64{ common.emUnits(rest[0].x), common.emUnits(rest[0].y) };
                    try pair(o, p[0] - at[0], p[1] - at[1], if (verb == .move) 'r' else 'l');
                    at = p;
                    if (verb == .move) start = p;
                },
                .quad, .cubic => {
                    const end = rest[count - 1];
                    const controls: [2]geom.Point = if (verb == .cubic) rest[0..2].* else .{
                        thirds(exact, rest[0]), thirds(end, rest[0]),
                    };
                    try separate(o);
                    for ([_]geom.Point{ controls[0], controls[1], end }) |p| {
                        o.integer(common.emUnits(p.x) - at[0]);
                        o.byte(' ');
                        o.integer(common.emUnits(p.y) - at[1]);
                        o.byte(' ');
                    }
                    try o.text("c ");
                    at = .{ common.emUnits(end.x), common.emUnits(end.y) };
                },
                .close => {
                    try o.text("h ");
                    at = start;
                    exact = exact_start;
                },
            }
            if (count > 0) exact = rest[count - 1];
            if (verb == .move) exact_start = exact;
            rest = rest[count..];
        }
        try o.text("f} bind def\n");
    }

    /// Two thirds of the way from an end of a quadratic curve to its control point.
    fn thirds(end: geom.Point, control: geom.Point) geom.Point {
        return .{ .x = end.x + (control.x - end.x) * 2 / 3, .y = end.y + (control.y - end.y) * 2 / 3 };
    }
};
