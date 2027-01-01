//! Tests of the svg and eps writers on small scenes and on random ones with hostile numbers and text.
const std = @import("std");
const eps = @import("eps.zig");
const font = @import("font.zig");
const geom = @import("geom.zig");
const scene = @import("scene.zig");
const svg = @import("svg.zig");
const text = @import("text.zig");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Format = enum { svg, eps };

fn render(gpa: Allocator, s: *const scene.Scene, format: Format) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    switch (format) {
        .svg => try svg.write(gpa, s, &out.writer),
        .eps => try eps.write(gpa, s, &out.writer),
    }
    return out.written();
}

/// Elements nest, attributes are quoted, and every character is allowed in XML.
fn checkXml(source: []const u8) !void {
    try testing.expect(std.unicode.utf8ValidateSlice(source));
    for (source) |c| try testing.expect(c >= 32 or c == '\n');
    try testing.expect(std.mem.find(u8, source, "\u{fffe}") == null and std.mem.find(u8, source, "\u{ffff}") == null);
    var open: [64][]const u8 = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    var roots: usize = 0;
    while (i < source.len) {
        if (source[i] != '<') {
            try testing.expect(depth > 0 or source[i] == '\n');
            if (source[i] == '&') try checkEntity(source[i..]);
            i += 1;
            continue;
        }
        const closing = source[i + 1] == '/';
        i += if (closing) 2 else 1;
        const name_end = std.mem.findAnyPos(u8, source, i, " />\n").?;
        const name = source[i..name_end];
        i = name_end;
        while (source[i] != '>' and source[i] != '/') {
            if (source[i] == ' ' or source[i] == '\n') {
                i += 1;
                continue;
            }
            const equals = std.mem.findScalarPos(u8, source, i, '=').?;
            try testing.expectEqual('"', source[equals + 1]);
            const end = std.mem.findScalarPos(u8, source, equals + 2, '"').?;
            const value = source[equals + 2 .. end];
            try testing.expect(std.mem.findScalar(u8, value, '<') == null);
            for (value, 0..) |c, at| if (c == '&') try checkEntity(value[at..]);
            i = end + 1;
        }
        const alone = source[i] == '/';
        i = std.mem.findScalarPos(u8, source, i, '>').? + 1;
        if (closing) {
            depth -= 1;
            try testing.expectEqualStrings(open[depth], name);
        } else {
            if (depth == 0) roots += 1;
            if (!alone) {
                open[depth] = name;
                depth += 1;
            }
        }
    }
    try testing.expectEqual(0, depth);
    try testing.expectEqual(1, roots);
}

fn checkEntity(source: []const u8) !void {
    for ([_][]const u8{ "&amp;", "&lt;", "&gt;", "&quot;", "&apos;", "&#" }) |known| {
        if (std.mem.startsWith(u8, source, known)) return;
    }
    return error.BadEntity;
}

/// Short lines of plain characters, and every saved graphics state is restored.
fn checkEps(source: []const u8) !void {
    try testing.expect(std.mem.startsWith(u8, source, "%!PS-Adobe-3.0 EPSF-3.0\n%%BoundingBox: 0 0 "));
    try testing.expect(std.mem.endsWith(u8, source, "%%EOF\n"));
    var lines = std.mem.splitScalar(u8, source, '\n');
    var saved: i32 = 0;
    while (lines.next()) |line| {
        try testing.expect(line.len <= 255);
        for (line) |c| try testing.expect(c >= 32 and c < 127);
        if (std.mem.startsWith(u8, line, "%") or std.mem.startsWith(u8, line, "/")) continue;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "q")) saved += 1;
            if (std.mem.eql(u8, word, "Q")) saved -= 1;
            try testing.expect(saved >= 0);
            for ([_][]const u8{ "nan", "inf", "-nan", "-inf" }) |bad| try testing.expect(!std.mem.eql(u8, word, bad));
        }
    }
    try testing.expectEqual(0, saved);
}

const sample = [_]scene.Command{
    .{ .fill_rect = .{ .rect = .{ .x0 = 10, .y0 = 20, .x1 = 30, .y1 = 40 }, .color = .{ .r = 255, .g = 0, .b = 0 } } },
    .{ .polyline = .{ .xs = &.{ 0, 50, 100 }, .ys = &.{ 0, 50, 0 }, .width = 2, .color = .black, .dash = &.{ 4, 2 } } },
    .{ .markers = .{ .xs = &.{ 20, 40 }, .ys = &.{ 20, 40 }, .shape = .circle, .size = 8, .stroke_width = 1, .color = .black } },
    .{ .polygon = .{ .points = &.{ .{ .x = 60, .y = 60 }, .{ .x = 70, .y = 60 }, .{ .x = 65, .y = 70 } }, .color = .black } },
};

fn sampleScene(gpa: Allocator) !scene.Scene {
    var s: scene.Scene = .{ .width = 192, .height = 96, .dpi = 96 };
    try s.commands.appendSlice(gpa, &sample);
    const env = try gpa.create(std.process.Environ.Map);
    env.* = .init(gpa);
    const f = try font.find(gpa, testing.io, env, null);
    const label = try text.layout(gpa, f, "a < b & \"c\" x_1", 12, .left, true);
    try s.commands.append(gpa, .{ .text = .{ .x = 10, .y = 90, .runs = label.runs } });
    return s;
}

test "svg of a small scene" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const s = try sampleScene(gpa);
    const out = try render(gpa, &s, .svg);
    try checkXml(out);
    try testing.expect(std.mem.find(u8, out, "width=\"2in\" height=\"1in\" viewBox=\"0 0 192 96\"") != null);
    try testing.expect(std.mem.find(u8, out, "a &lt; b &amp; ") != null);
    try testing.expect(std.mem.find(u8, out, "stroke-dasharray") != null);
}

test "eps of a small scene" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const s = try sampleScene(gpa);
    const out = try render(gpa, &s, .eps);
    try checkEps(out);
    try testing.expect(std.mem.find(u8, out, "%%BoundingBox: 0 0 144 72\n") != null);
}

test "random scenes give well-formed files, and the same ones every time" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    for (0..400) |_| {
        defer _ = arena.reset(.retain_capacity);
        const gpa = arena.allocator();
        const s = try randomScene(gpa, r);
        const a = try render(gpa, &s, .svg);
        try checkXml(a);
        const b = try render(gpa, &s, .eps);
        try checkEps(b);
        try testing.expectEqualStrings(a, try render(gpa, &s, .svg));
        try testing.expectEqualStrings(b, try render(gpa, &s, .eps));
    }
}

pub fn randomScene(gpa: Allocator, r: std.Random) !scene.Scene {
    var s: scene.Scene = .{
        .width = r.intRangeAtMost(u32, 1, 3000),
        .height = r.intRangeAtMost(u32, 1, 3000),
        .dpi = ([_]f32{ 96, 384, 1, 0, std.math.nan(f32), 1e9 })[r.uintLessThan(usize, 6)],
    };
    const env = try gpa.create(std.process.Environ.Map);
    env.* = .init(gpa);
    const f: *const font.Font = if (r.boolean()) &.{} else try font.find(gpa, testing.io, env, null);
    for (0..r.uintLessThan(usize, 8)) |_| {
        const clip: ?geom.Rect = if (r.boolean()) null else .{ .x0 = number(r), .y0 = number(r), .x1 = number(r), .y1 = number(r) };
        const color: geom.Color = .{ .r = r.int(u8), .g = r.int(u8), .b = r.int(u8) };
        try s.commands.append(gpa, switch (r.uintLessThan(u8, 5)) {
            0 => .{ .fill_rect = .{ .rect = .{ .x0 = number(r), .y0 = number(r), .x1 = number(r), .y1 = number(r) }, .color = color, .clip = clip } },
            1 => blk: {
                const n = r.uintLessThan(usize, 300);
                break :blk .{ .polyline = .{
                    .xs = try numbers(gpa, r, n),
                    .ys = try numbers(gpa, r, n),
                    .width = number(r),
                    .color = color,
                    .dash = try numbers(gpa, r, if (r.boolean()) 0 else r.uintLessThan(usize, 20)),
                    .join = r.enumValue(scene.Join),
                    .clip = clip,
                } };
            },
            2 => blk: {
                const n = r.uintLessThan(usize, 300);
                break :blk .{ .markers = .{
                    .xs = try numbers(gpa, r, n),
                    .ys = try numbers(gpa, r, n),
                    .shape = r.enumValue(scene.MarkerShape),
                    .size = number(r),
                    .stroke_width = number(r),
                    .color = color,
                } };
            },
            3 => blk: {
                const points = try gpa.alloc(geom.Point, r.uintLessThan(usize, 9));
                for (points) |*p| p.* = .{ .x = number(r), .y = number(r) };
                break :blk .{ .polygon = .{ .points = points, .color = color, .clip = clip } };
            },
            else => blk: {
                const bytes = try gpa.alloc(u8, r.uintLessThan(usize, 40));
                for (bytes) |*b| b.* = if (r.int(u3) == 0) r.int(u8) else "ab <&>\"'_^{}\\\n\t%()"[r.uintLessThan(usize, 18)];
                const size = ([_]f32{ 12, 40, 0.01, 1e5 })[r.uintLessThan(usize, 4)];
                const l = try text.layout(gpa, f, bytes, size, r.enumValue(text.Align), true);
                break :blk .{ .text = .{ .x = number(r), .y = number(r), .rotation = if (r.boolean()) 0 else 90, .color = color, .runs = l.runs } };
            },
        });
    }
    return s;
}

fn numbers(gpa: Allocator, r: std.Random, n: usize) ![]const f32 {
    const all = try gpa.alloc(f32, n);
    const calm = r.boolean();
    for (all) |*v| v.* = if (calm) r.float(f32) * 500 else number(r);
    return all;
}

/// Mostly ordinary positions, with some that are not.
fn number(r: std.Random) f32 {
    const inf = std.math.inf(f32);
    const odd = [_]f32{ std.math.nan(f32), inf, -inf, 1e38, -1e38, 0, -0.0, 1e-38, 2e9, -2e9, 1e5, 0.04 };
    return if (r.int(u4) == 0) odd[r.uintLessThan(usize, odd.len)] else r.float(f32) * 3000 - 300;
}
