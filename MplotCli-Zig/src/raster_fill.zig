//! Outlines to coverage: flattens paths into edges and fills them with the nonzero rule.
const std = @import("std");
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const pixels = @import("raster_pixels.zig");
const kernel = @import("kernels/raster.zig");
const hot = @import("kernels.zig");
const Allocator = std.mem.Allocator;
const Box = pixels.Box;
const floor = pixels.floor;
const ceil = pixels.ceil;

/// One straight piece of an outline, pointing down. `dir` is the winding it adds.
pub const Edge = struct {
    y0: f64,
    y1: f64,
    x0: f64,
    slope: f64,
    dir: i32,

    fn at(e: Edge, y: f64) f64 {
        return e.x0 + (y - e.y0) * e.slope;
    }
    fn before(_: void, a: Edge, b: Edge) bool {
        return a.y0 < b.y0;
    }
};

/// x' = xx * x + xy * y + dx, y' = yx * x + yy * y + dy
pub const Transform = struct {
    xx: f64,
    xy: f64 = 0,
    yx: f64 = 0,
    yy: f64,
    dx: f64 = 0,
    dy: f64 = 0,

    fn apply(t: Transform, p: geom.Point) [2]f64 {
        return .{ t.xx * p.x + t.xy * p.y + t.dx, t.yx * p.x + t.yy * p.y + t.dy };
    }
};

/// Adds the line from `a` to `b`. There must be room for it.
fn addEdge(edges: *std.ArrayList(Edge), a: [2]f64, b: [2]f64) void {
    for (a ++ b) |v| if (!(@abs(v) < 1e40)) return;
    if (a[1] == b[1]) return;
    const down = a[1] < b[1];
    const top = if (down) a else b;
    const bottom = if (down) b else a;
    edges.appendAssumeCapacity(.{
        .y0 = top[1],
        .y1 = bottom[1],
        .x0 = top[0],
        .slope = (bottom[0] - top[0]) / (bottom[1] - top[1]),
        .dir = if (down) 1 else -1,
    });
}

/// A convex polygon, always with the same winding.
pub fn addConvex(edges: *std.ArrayList(Edge), gpa: Allocator, points: []const [2]f64) Allocator.Error!void {
    var area: f64 = 0;
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        area += p[0] * q[1] - p[1] * q[0];
    }
    try edges.ensureUnusedCapacity(gpa, points.len);
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        if (area >= 0) addEdge(edges, p, q) else addEdge(edges, q, p);
    }
}

pub fn addPolygon(edges: *std.ArrayList(Edge), gpa: Allocator, points: []const geom.Point) Allocator.Error!void {
    for (points) |p| if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return;
    try edges.ensureUnusedCapacity(gpa, points.len);
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        addEdge(edges, .{ p.x, p.y }, .{ q.x, q.y });
    }
}

/// Sorts the edges by the pixel row they start in and returns the pixels they touch, or null if there are none.
/// `spare` is scratch space, and trades places with `edges`.
pub fn finishEdges(gpa: Allocator, edges: *std.ArrayList(Edge), spare: *std.ArrayList(Edge)) Allocator.Error!?Box {
    const all = edges.items;
    if (all.len == 0) return null;
    var x0 = std.math.inf(f64);
    var x1 = -std.math.inf(f64);
    var y0 = std.math.inf(f64);
    var y1 = -std.math.inf(f64);
    var last = -std.math.inf(f64);
    for (all) |e| {
        const end = e.at(e.y1);
        x0 = @min(x0, e.x0, end);
        x1 = @max(x1, e.x0, end);
        y0 = @min(y0, e.y0);
        y1 = @max(y1, e.y1);
        last = @max(last, e.y0);
    }
    const first = @floor(y0);
    const most_rows = 1024;
    if (last - first < most_rows) {
        // Where the edges of each row go, moved up by one while counting.
        var next: [most_rows + 1]u32 = undefined;
        const rows = @as(usize, @trunc(last - first)) + 1;
        @memset(next[0 .. rows + 1], 0);
        for (all) |e| next[@as(usize, @trunc(e.y0 - first)) + 1] += 1;
        for (1..rows) |k| next[k] += next[k - 1];
        try spare.resize(gpa, all.len);
        for (all) |e| {
            const to = &next[@trunc(e.y0 - first)];
            spare.items[to.*] = e;
            to.* += 1;
        }
        std.mem.swap(std.ArrayList(Edge), edges, spare);
    } else std.sort.pdq(Edge, all, {}, Edge.before);
    return .{ .x0 = floor(x0), .y0 = floor(y0), .x1 = ceil(x1), .y1 = ceil(y1) };
}

/// Largest distance in pixels between a curve and the lines that stand for it.
const flatness = 0.04;

fn curveSteps(distance: f64, factor: f64) usize {
    const n = @ceil(@sqrt(distance * factor / flatness));
    return if (n >= 1 and n < 256) @trunc(n) else if (n >= 256) 256 else 1;
}

/// Turns a path into edges. Open contours are closed. Verbs without enough points end the path.
pub fn flatten(edges: *std.ArrayList(Edge), gpa: Allocator, path: *const geom.Path, t: Transform) Allocator.Error!void {
    const points = path.points.items;
    var start: [2]f64 = .{ 0, 0 };
    var at = start;
    var i: usize = 0;
    for (path.verbs.items) |verb| {
        const need: usize = switch (verb) {
            .move, .line => 1,
            .quad => 2,
            .cubic => 3,
            .close => 0,
        };
        if (i + need > points.len) break;
        const p = points[i..][0..need];
        i += need;
        // One for this verb, and one to close the last contour.
        try edges.ensureUnusedCapacity(gpa, 2);
        switch (verb) {
            .move => {
                addEdge(edges, at, start);
                start = t.apply(p[0]);
                at = start;
            },
            .line => {
                const end = t.apply(p[0]);
                addEdge(edges, at, end);
                at = end;
            },
            .quad => {
                const c = t.apply(p[0]);
                const end = t.apply(p[1]);
                const n = curveSteps(std.math.hypot(at[0] - 2 * c[0] + end[0], at[1] - 2 * c[1] + end[1]), 0.25);
                try edges.ensureUnusedCapacity(gpa, n + 1);
                const from = at;
                for (1..n + 1) |k| {
                    const s = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
                    const r = 1 - s;
                    var q: [2]f64 = undefined;
                    for (&q, from, c, end) |*o, a, b, d| o.* = r * r * a + 2 * r * s * b + s * s * d;
                    if (k == n) q = end;
                    addEdge(edges, at, q);
                    at = q;
                }
            },
            .cubic => {
                const c1 = t.apply(p[0]);
                const c2 = t.apply(p[1]);
                const end = t.apply(p[2]);
                const bend = @max(
                    std.math.hypot(at[0] - 2 * c1[0] + c2[0], at[1] - 2 * c1[1] + c2[1]),
                    std.math.hypot(c1[0] - 2 * c2[0] + end[0], c1[1] - 2 * c2[1] + end[1]),
                );
                const n = curveSteps(bend, 0.75);
                try edges.ensureUnusedCapacity(gpa, n + 1);
                const from = at;
                for (1..n + 1) |k| {
                    const s = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
                    const r = 1 - s;
                    var q: [2]f64 = undefined;
                    for (&q, from, c1, c2, end) |*o, a, b, c, d| o.* = r * r * r * a + 3 * r * r * s * b + 3 * r * s * s * c + s * s * s * d;
                    if (k == n) q = end;
                    addEdge(edges, at, q);
                    at = q;
                }
            },
            .close => {
                addEdge(edges, at, start);
                at = start;
            },
        }
    }
    try edges.ensureUnusedCapacity(gpa, 1);
    addEdge(edges, at, start);
}

/// Marker outline around (0, 0). Holes wind the other way.
pub fn markerPath(path: *geom.Path, gpa: Allocator, shape: scene.MarkerShape, size: f32, stroke: f32) Allocator.Error!void {
    const r = size / 2;
    const inner = r - stroke;
    switch (shape) {
        .filled_circle => try addCircle(path, gpa, r, false),
        .circle => if (stroke > 0) {
            try addCircle(path, gpa, r, false);
            if (inner > 0) try addCircle(path, gpa, inner, true);
        },
        .filled_square => try addBox(path, gpa, r, r, false),
        .square => if (stroke > 0) {
            try addBox(path, gpa, r, r, false);
            if (inner > 0) try addBox(path, gpa, inner, inner, true);
        },
        .plus => if (stroke > 0) {
            try addBox(path, gpa, r, stroke / 2, false);
            try addBox(path, gpa, stroke / 2, r, false);
        },
    }
}

fn addBox(path: *geom.Path, gpa: Allocator, rx: f32, ry: f32, reverse: bool) Allocator.Error!void {
    const s: f32 = if (reverse) -1 else 1;
    try path.moveTo(gpa, .{ .x = -rx * s, .y = -ry });
    try path.lineTo(gpa, .{ .x = rx * s, .y = -ry });
    try path.lineTo(gpa, .{ .x = rx * s, .y = ry });
    try path.lineTo(gpa, .{ .x = -rx * s, .y = ry });
    try path.close(gpa);
}

/// Four cubic arcs, within 0.03% of the radius.
fn addCircle(path: *geom.Path, gpa: Allocator, r: f32, reverse: bool) Allocator.Error!void {
    const k = r * 0.5522848;
    const s: f32 = if (reverse) -1 else 1;
    try path.moveTo(gpa, .{ .x = r * s, .y = 0 });
    try path.cubicTo(gpa, .{ .x = r * s, .y = k }, .{ .x = k * s, .y = r }, .{ .x = 0, .y = r });
    try path.cubicTo(gpa, .{ .x = -k * s, .y = r }, .{ .x = -r * s, .y = k }, .{ .x = -r * s, .y = 0 });
    try path.cubicTo(gpa, .{ .x = -r * s, .y = -k }, .{ .x = -k * s, .y = -r }, .{ .x = 0, .y = -r });
    try path.cubicTo(gpa, .{ .x = k * s, .y = -r }, .{ .x = r * s, .y = -k }, .{ .x = r * s, .y = 0 });
    try path.close(gpa);
}

/// Fills outlines with the nonzero rule and exact area coverage.
///
/// Where outlines do not overlap, the coverage is the sum of the signed areas beside the edges. Outlines that
/// overlap, and rows where the sum leaves 0 to 1, are cut into slabs at the ends and crossings of edges. Inside
/// a slab the edges keep their order, so walking them from left to right gives the exact boundary of the filled
/// area, and only boundary edges contribute. Areas are collected as differences of coverage between neighboring
/// pixels.
pub const Filler = struct {
    edges: std.ArrayList(Edge) = .empty,
    spare: std.ArrayList(Edge) = .empty,
    active: std.ArrayList(Edge) = .empty,
    spans: std.ArrayList(Span) = .empty,
    /// Coverage differences of one row.
    acc: []f32,
    low: usize = 0,
    high: usize = 0,

    const Span = struct {
        /// x at the top and bottom of the slab.
        a: f64,
        b: f64,
        dir: i32,

        fn before(_: void, p: Span, q: Span) bool {
            return if (p.a == q.a) p.b < q.b else p.a < q.a;
        }
        fn beforeMiddle(_: void, p: Span, q: Span) bool {
            return p.a + p.b < q.a + q.b;
        }
    };

    pub const Target = struct {
        coverage: [*]u8,
        stride: usize,
        first_row: i32,
        box: Box,
        /// Receives the written chunks of each row. Null for a sprite, whose box is zero and not drawn into yet.
        touched: ?[*]u64 = null,
        chunk_shift: u5 = 0,
    };

    /// Rows with more edges than this are cut at fixed heights, so the work stays proportional to the edges.
    const many = 64;

    pub fn init(gpa: Allocator, width: usize) Allocator.Error!Filler {
        var f: Filler = .{ .acc = &.{} };
        try f.reserve(gpa, width);
        return f;
    }

    pub fn reserve(f: *Filler, gpa: Allocator, width: usize) Allocator.Error!void {
        if (f.acc.len >= width + 4) return;
        f.acc = try gpa.alloc(f32, width + 4);
        @memset(f.acc, 0);
    }

    /// Adds the outline, moved by (dx, dy), to the pixels of `target.box`. `edges` are sorted by `finishEdges`.
    pub fn fill(f: *Filler, gpa: Allocator, edges: []const Edge, dx: i32, dy: i32, target: Target) Allocator.Error!void {
        const box = target.box;
        if (box.isEmpty()) return;
        const columns: usize = @intCast(box.x1 - box.x0);
        const shift = @as(f64, @floatFromInt(dx)) - @as(f64, @floatFromInt(box.x0));
        // A sprite is checked while it is drawn, and drawn again if there is an overlap after all.
        const sprite = target.touched == null and edges.len > 2;
        var overlapping = !sprite and try f.anyOverlap(gpa, edges, dy, box);
        f.active.clearRetainingCapacity();
        var next: usize = 0;
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            const top = @as(f64, @floatFromInt(y)) - @as(f64, @floatFromInt(dy));
            next = try f.activate(gpa, edges, next, top);
            if (f.active.items.len == 0) continue;
            if (sprite and !overlapping and (f.active.items.len > many or f.overlaps(top + 0.5))) {
                overlapping = true;
                for (@intCast(box.y0 - target.first_row)..@intCast(y - target.first_row)) |row| {
                    @memset((target.coverage + row * target.stride)[@intCast(box.x0)..@intCast(box.x1)], 0);
                }
                f.active.clearRetainingCapacity();
                next = 0;
                y = box.y0 - 1;
                continue;
            }
            f.low = columns;
            f.high = 0;
            var sign: f32 = 1;
            const few = f.active.items.len <= many;
            if ((few and overlapping) or !f.simpleRow(top, shift, columns, &sign)) {
                if (few) f.exactRow(top, shift, columns) else f.denseRow(top, shift, columns);
            }
            if (f.low >= columns) {
                @memset(f.acc[columns..][0..4], 0);
                continue;
            }
            const row: usize = @intCast(y - target.first_row);
            const line = target.coverage + row * target.stride + @as(usize, @intCast(box.x0));
            const high = @min(f.high, columns);
            hot.get().accumulate(line + f.low, f.acc.ptr + f.low, high - f.low, sign);
            if (target.touched) |touched| {
                const x0 = box.x0 + @as(i32, @intCast(f.low));
                touched[row] |= kernel.chunks(x0, box.x0 + @as(i32, @intCast(high)), target.chunk_shift);
            }
            @memset(f.acc[columns..][0..4], 0);
        }
    }

    /// Makes `active` the edges of the row at `top`, given those of the row above, and returns the next edge.
    fn activate(f: *Filler, gpa: Allocator, edges: []const Edge, first: usize, top: f64) Allocator.Error!usize {
        var kept: usize = 0;
        for (f.active.items) |e| if (e.y1 > top) {
            f.active.items[kept] = e;
            kept += 1;
        };
        f.active.shrinkRetainingCapacity(kept);
        var next = first;
        while (next < edges.len and edges[next].y0 < top + 1) : (next += 1) {
            if (edges[next].y1 > top) try f.active.append(gpa, edges[next]);
        }
        try f.spans.ensureTotalCapacity(gpa, f.active.items.len);
        return next;
    }

    /// Whether the outline overlaps itself at half height of any row. One hit counts for all rows, because an
    /// overlap is often thinner than a pixel, and may miss the middle, in the rows next to it.
    fn anyOverlap(f: *Filler, gpa: Allocator, edges: []const Edge, dy: i32, box: Box) Allocator.Error!bool {
        // Two edges have nothing between them but one area.
        if (edges.len <= 2) return false;
        f.active.clearRetainingCapacity();
        var next: usize = 0;
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            const top = @as(f64, @floatFromInt(y)) - @as(f64, @floatFromInt(dy));
            next = try f.activate(gpa, edges, next, top);
            if (f.active.items.len > many) return true;
            if (f.overlaps(top + 0.5)) return true;
        }
        return false;
    }

    /// Whether the winding number is something else than 0 and 1, or 0 and -1, somewhere at this height.
    fn overlaps(f: *Filler, y: f64) bool {
        if (f.active.items.len <= 2) return false;
        f.spans.clearRetainingCapacity();
        for (f.active.items) |e| if (e.y0 <= y and e.y1 > y) {
            const x = e.at(y);
            f.spans.appendAssumeCapacity(.{ .a = x, .b = x, .dir = e.dir });
        };
        const spans = f.spans.items;
        std.sort.insertion(Span, spans, {}, Span.before);
        var winding: i32 = 0;
        for (spans, 0..) |s, i| {
            winding += s.dir;
            if (winding != (if (i % 2 == 0) spans[0].dir else 0)) return true;
        }
        return false;
    }

    /// Adds the signed area of every edge, without looking at their order. That is the right coverage as long as
    /// the winding number is 0 or 1 everywhere, or 0 or -1. Returns false, with `acc` cleared, if it is not.
    fn simpleRow(f: *Filler, top: f64, shift: f64, columns: usize, sign: *f32) bool {
        for (f.active.items) |e| {
            const ya = @max(e.y0, top);
            const yb = @min(e.y1, top + 1);
            const h = yb - ya;
            if (h > 0) f.boundary(e.at(ya) + shift, e.at(yb) + shift, if (e.dir > 0) h else -h, columns);
        }
        if (f.low >= columns) return true;
        const slack = 1e-3;
        const sums = hot.get().sumExtent(f.acc.ptr + f.low, @min(f.high, columns) - f.low);
        if (sums.low >= -slack and sums.high <= 1 + slack) return true;
        if (sums.high <= slack and sums.low >= -1 - slack) {
            sign.* = -1;
            return true;
        }
        @memset(f.acc[f.low..@min(f.high + 1, f.acc.len)], 0);
        f.low = columns;
        f.high = 0;
        return false;
    }

    fn exactRow(f: *Filler, top: f64, shift: f64, columns: usize) void {
        const bottom = top + 1;
        var ya = top;
        while (ya < bottom) {
            var yb = bottom;
            for (f.active.items) |e| {
                if (e.y0 > ya) yb = @min(yb, e.y0);
                if (e.y1 > ya) yb = @min(yb, e.y1);
            }
            f.spans.clearRetainingCapacity();
            for (f.active.items) |e| if (e.y0 <= ya and e.y1 >= yb) {
                f.spans.appendAssumeCapacity(.{ .a = e.at(ya) + shift, .b = e.at(yb) + shift, .dir = e.dir });
            };
            f.slab(yb - ya, columns);
            ya = yb;
        }
    }

    /// Emits a slab without edge ends inside, cutting it where edges cross.
    fn slab(f: *Filler, height: f64, columns: usize) void {
        const spans = f.spans.items;
        if (spans.len < 2) return;
        var rest = height;
        while (true) {
            std.sort.insertion(Span, spans, {}, Span.before);
            // The first crossing is always between neighbors.
            var cut: f64 = 1;
            for (spans[0 .. spans.len - 1], spans[1..]) |p, q| {
                if (p.b > q.b + 1e-3) cut = @min(cut, (q.a - p.a) / ((q.a - p.a) + (p.b - q.b)));
            }
            if (cut == 1) return f.emit(spans, rest, columns);
            // Always move on, so the number of cuts is limited.
            const t = @max(cut, 1.0 / 64.0 / rest);
            if (t >= 1) return f.emit(spans, rest, columns);
            var upper: [many]Span = undefined;
            for (spans, upper[0..spans.len]) |*s, *u| {
                const x = s.a + (s.b - s.a) * t;
                u.* = .{ .a = s.a, .b = x, .dir = s.dir };
                s.a = x;
            }
            f.emit(upper[0..spans.len], rest * t, columns);
            rest -= rest * t;
        }
    }

    fn denseRow(f: *Filler, top: f64, shift: f64, columns: usize) void {
        const cuts = 16;
        for (0..cuts) |i| {
            const ya = top + @as(f64, @floatFromInt(i)) / cuts;
            const yb = ya + 1.0 / @as(f64, cuts);
            const middle = (ya + yb) / 2;
            f.spans.clearRetainingCapacity();
            for (f.active.items) |e| if (e.y0 <= middle and e.y1 > middle) {
                f.spans.appendAssumeCapacity(.{ .a = e.at(@max(ya, e.y0)) + shift, .b = e.at(@min(yb, e.y1)) + shift, .dir = e.dir });
            };
            std.sort.pdq(Span, f.spans.items, {}, Span.beforeMiddle);
            f.emit(f.spans.items, 1.0 / @as(f64, cuts), columns);
        }
    }

    /// Adds the boundary of the nonzero area.
    fn emit(f: *Filler, spans: []const Span, height: f64, columns: usize) void {
        var winding: i32 = 0;
        for (spans) |s| {
            const was = winding != 0;
            winding += s.dir;
            const is = winding != 0;
            if (was == is) continue;
            f.boundary(s.a, s.b, if (is) height else -height, columns);
        }
    }

    /// Adds `h` times the area right of the line from x = a at the top to x = b at the bottom.
    fn boundary(f: *Filler, a: f64, b: f64, h: f64, columns: usize) void {
        const width: f64 = @floatFromInt(columns);
        const l = @min(a, b);
        const r = @max(a, b);
        // The area left of an edge beyond the last column reaches the end of the row.
        if (r >= width) f.high = columns;
        if (l >= width) return;
        if (r <= 0) return f.put(0, h);
        if (l < 0 or r > width) {
            // Only the part inside has a slope to draw; left of the box counts in full, right of it not at all.
            const run = r - l;
            const left = @max(0, -l) / run;
            const inside = (@min(r, width) - @max(l, 0)) / run;
            f.put(0, h * left);
            return f.boundary(@max(l, 0), @min(r, width), h * inside, columns);
        }
        const first: usize = @trunc(l);
        const last: usize = @trunc(r);
        if (first == last) {
            const m = (l + r) / 2 - @as(f64, @floatFromInt(first));
            f.put(first, h * (1 - m));
            f.put(first + 1, h * m);
            return;
        }
        const density = h / (r - l);
        var before: f64 = 0;
        for (first..last + 1) |i| {
            const x: f64 = @floatFromInt(i);
            const p = @max(l, x);
            const q = @min(r, x + 1);
            const v = density * ((p - l) + (q - p) * (x + 1 - (p + q) / 2));
            f.put(i, v - before);
            before = v;
        }
        f.put(last + 1, h - before);
    }

    fn put(f: *Filler, i: usize, v: f64) void {
        f.acc[i] += @floatCast(v);
        f.low = @min(f.low, i);
        f.high = @max(f.high, i + 1);
    }
};

// ---- Tests ----

const test_size = 24;

/// Coverage of polygons drawn into a box of `test_size` pixels at (0, 0).
fn testFill(gpa: Allocator, polygons: []const []const geom.Point, out: *[test_size * test_size]u8) !void {
    var edges: std.ArrayList(Edge) = .empty;
    for (polygons) |p| try addPolygon(&edges, gpa, p);
    var spare: std.ArrayList(Edge) = .empty;
    _ = try finishEdges(gpa, &edges, &spare);
    var f: Filler = try .init(gpa, test_size);
    @memset(out, 0);
    try f.fill(gpa, edges.items, 0, 0, .{
        .coverage = out,
        .stride = test_size,
        .first_row = 0,
        .box = .{ .x0 = 0, .y0 = 0, .x1 = test_size, .y1 = test_size },
    });
}

/// Share of a 16 by 16 grid of points in the pixel that the nonzero rule puts inside.
fn sampled(polygons: []const []const geom.Point, px: usize, py: usize) f32 {
    var inside: f32 = 0;
    for (0..256) |k| {
        const x = @as(f32, @floatFromInt(px)) + (@as(f32, @floatFromInt(k % 16)) + 0.5) / 16;
        const y = @as(f32, @floatFromInt(py)) + (@as(f32, @floatFromInt(k / 16)) + 0.5) / 16;
        var winding: i32 = 0;
        for (polygons) |p| for (p, 0..) |a, i| {
            const b = p[(i + 1) % p.len];
            if ((a.y <= y) == (b.y <= y)) continue;
            if (a.x + (y - a.y) * (b.x - a.x) / (b.y - a.y) > x) winding += if (b.y > a.y) 1 else -1;
        };
        if (winding != 0) inside += 1;
    }
    return inside / 256;
}

test "random polygons match sampled coverage" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    for (0..120) |round| {
        _ = arena.reset(.retain_capacity);
        const gpa = arena.allocator();
        var polygons: [3][]const geom.Point = undefined;
        for (&polygons) |*p| {
            const points = try gpa.alloc(geom.Point, random.intRangeAtMost(usize, 3, 6));
            for (points) |*q| {
                // Partly outside on all sides, and often with edges exactly on pixel and box borders.
                q.* = .{ .x = random.float(f32) * 36 - 6, .y = random.float(f32) * 36 - 6 };
                if (round % 2 == 0) q.* = .{ .x = @round(q.x), .y = @round(q.y) };
            }
            p.* = points;
        }
        var got: [test_size * test_size]u8 = undefined;
        try testFill(gpa, &polygons, &got);
        var total: f32 = 0;
        for (got, 0..) |v, i| {
            const e = @abs(@as(f32, @floatFromInt(v)) / 255 - sampled(&polygons, i % test_size, i / test_size));
            total += e;
            // Overlaps smaller than a pixel may count twice, and sampling has an error of its own.
            if (e > 0.5) {
                std.debug.print("round {d} pixel {d},{d} got {d}\n", .{ round, i % test_size, i / test_size, v });
                return error.WrongCoverage;
            }
        }
        try std.testing.expect(total / got.len < 0.01);
    }
}

test "overlaps and repeated outlines count once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const a = [_]geom.Point{ .{ .x = 2.5, .y = 2.25 }, .{ .x = 24, .y = 2.25 }, .{ .x = 24, .y = 8 }, .{ .x = 2.5, .y = 8 } };
    const b = [_]geom.Point{ .{ .x = 4, .y = 0 }, .{ .x = 7.5, .y = 0 }, .{ .x = 7.5, .y = 24 }, .{ .x = 4, .y = 24 } };
    var once: [test_size * test_size]u8 = undefined;
    var twice: [test_size * test_size]u8 = undefined;
    try testFill(gpa, &.{&a}, &once);
    try testFill(gpa, &.{ &a, &a }, &twice);
    try std.testing.expectEqualSlices(u8, &once, &twice);
    // Up to the right border of the box, half covered on the left, three quarters in the first row.
    try std.testing.expectEqual(255, once[5 * test_size + 23]);
    try std.testing.expectEqual(128, once[5 * test_size + 2]);
    try std.testing.expectEqual(191, once[2 * test_size + 10]);
    try testFill(gpa, &.{ &a, &b }, &twice);
    try std.testing.expectEqual(255, twice[5 * test_size + 5]);
    try std.testing.expectEqual(255, twice[2 * test_size + 5]);
    try std.testing.expectEqual(128, twice[20 * test_size + 7]);
}
