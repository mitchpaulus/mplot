//! Tests of what the renderer draws, on small scenes with known pixels.
const std = @import("std");
const font = @import("font.zig");
const raster = @import("raster.zig");
const scene = @import("scene.zig");
const Allocator = std.mem.Allocator;
const expectEqual = std.testing.expectEqual;

const size = 48;

/// Black shapes on white, read back as darkness: 0 is background, 255 fully covered.
const Drawing = struct {
    dark: [size * size]u8,

    fn at(d: *const Drawing, x: usize, y: usize) u8 {
        return d.dark[y * size + x];
    }
};

fn draw(gpa: Allocator, commands: []const scene.Command) !Drawing {
    var s: scene.Scene = .{ .width = size, .height = size, .dpi = 96 };
    try s.commands.appendSlice(gpa, commands);
    const r: raster.Renderer = try .init(gpa, &s);
    var painter: raster.Painter = try .init(gpa, &r);
    const band = try painter.band(0);
    var d: Drawing = undefined;
    for (0..size) |y| for (0..size) |x| {
        const drawn = band.touched[y] >> @intCast(x >> band.chunk_shift) & 1 != 0;
        d.dark[y * size + x] = if (drawn) @truncate(255 - (band.pixels[y * band.stride + x] & 255)) else 0;
    };
    return d;
}

fn polyline(xs: []const f32, ys: []const f32, width: f32) scene.Polyline {
    return .{ .xs = xs, .ys = ys, .width = width, .color = .black };
}

test "a line over itself is drawn once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const once = try draw(gpa, &.{.{ .polyline = polyline(&.{ 5, 41 }, &.{ 7, 30 }, 1.3) }});
    const nan = std.math.nan(f32);
    const thrice = try draw(gpa, &.{.{ .polyline = polyline(&.{ 5, 41, 0, 41, 5, 0, 5, 41 }, &.{ 7, 30, nan, 30, 7, nan, 7, 30 }, 1.3) }});
    for (once.dark, thrice.dark) |a, b| try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(a)), @as(f32, @floatFromInt(b)), 9);
}

test "line ends are square and sit at the end points" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    for ([_]scene.Join{ .round, .miter }) |join| {
        var p = polyline(&.{ 10, 20 }, &.{ 10, 10 }, 4);
        p.join = join;
        const d = try draw(gpa, &.{.{ .polyline = p }});
        for (0..size) |y| for (0..size) |x| {
            const inside = x >= 10 and x < 20 and y >= 8 and y < 12;
            try expectEqual(@as(u8, if (inside) 255 else 0), d.at(x, y));
        };
    }
}

test "snapped lines and dashes cover whole pixels" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var p = polyline(&.{ 4, 40 }, &.{ 10.37, 10.37 }, 1.2);
    p.snap = true;
    for ([_][]const f32{ &.{}, &.{ 3, 2 } }) |dash| {
        p.dash = dash;
        const d = try draw(gpa, &.{.{ .polyline = p }});
        var covered: usize = 0;
        for (0..size) |y| for (0..size) |x| {
            const v = d.at(x, y);
            try std.testing.expect(v == 0 or (v == 255 and y == 10));
            covered += v / 255;
        };
        if (dash.len == 0) try std.testing.expect(covered >= 36 and covered <= 37) else try std.testing.expect(covered >= 20 and covered <= 24);
    }
}

test "dashes continue around corners" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // The first dash ends 4 after the corner at (20, 10), the second starts 6 later.
    var p = polyline(&.{ 10, 20, 20 }, &.{ 10, 10, 40 }, 2);
    p.dash = &.{ 14, 6 };
    const d = try draw(gpa, &.{.{ .polyline = p }});
    try expectEqual(255, d.at(15, 10));
    try expectEqual(255, d.at(20, 13));
    try expectEqual(0, d.at(20, 14));
    try expectEqual(0, d.at(20, 19));
    try expectEqual(255, d.at(20, 20));
    try expectEqual(255, d.at(20, 33));
    try expectEqual(0, d.at(20, 34));
}

test "NaN ends a line and a clip cuts it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var p = polyline(&.{ 2, 12, 20, 30, 46 }, &.{ 10, 10, std.math.nan(f32), 10, 10 }, 2);
    p.clip = .{ .x0 = 6, .y0 = 10, .x1 = 40, .y1 = 48 };
    const d = try draw(gpa, &.{.{ .polyline = p }});
    for (0..size) |x| {
        const inside = (x >= 6 and x < 12) or (x >= 30 and x < 40);
        try expectEqual(0, d.at(x, 9));
        try expectEqual(@as(u8, if (inside) 255 else 0), d.at(x, 10));
    }
}

test "thin lines fade with their width" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    for ([_]f32{ 0.25, 0.5, 0.75 }) |width| {
        const d = try draw(gpa, &.{.{ .polyline = polyline(&.{ 4, 40 }, &.{ 10.5, 10.5 }, width) }});
        try std.testing.expectApproxEqAbs(width * 255, @as(f32, @floatFromInt(d.at(20, 10))), 9);
        try expectEqual(0, d.at(20, 9) + d.at(20, 11));
    }
}

test "repeated markers do not darken" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const many: [300]f32 = @splat(20.3);
    for (std.enums.values(scene.MarkerShape)) |shape| {
        var m: scene.Markers = .{ .xs = many[0..1], .ys = many[0..1], .shape = shape, .size = 9, .stroke_width = 1, .color = .black };
        const one = try draw(gpa, &.{.{ .markers = m }});
        m.xs = &many;
        m.ys = &many;
        const all = try draw(gpa, &.{.{ .markers = m }});
        try std.testing.expectEqualSlices(u8, &one.dark, &all.dark);
        try std.testing.expect(std.mem.max(u8, &one.dark) > 150);
    }
}

test "markers do not depend on bands, or on how many there are" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const height = 200;
    // Pairs with one marker inside the first band and the same one 40 rows further down, over the second.
    var xs: [40]f32 = undefined;
    var ys: [40]f32 = undefined;
    for (0..20) |i| {
        const k: f32 = @floatFromInt(i);
        xs[2 * i] = k * 2.75 - 2;
        ys[2 * i] = 10.25 + k * 1.5;
        xs[2 * i + 1] = xs[2 * i];
        ys[2 * i + 1] = ys[2 * i] + 40;
    }
    // Enough for two parts.
    const many_xs = try gpa.alloc(f32, 40_000);
    const many_ys = try gpa.alloc(f32, many_xs.len);
    for (many_xs, many_ys, 0..) |*x, *y, i| {
        x.* = xs[i * 7 % xs.len];
        y.* = ys[i * 7 % ys.len];
    }
    for ([_]f32{ 3, 9, 17.5, 20, 40 }) |marker| {
        var rows: [2][height][size]u32 = undefined;
        for (&rows, [_][]const f32{ &xs, many_xs }, [_][]const f32{ &ys, many_ys }) |*all, x, y| {
            var s: scene.Scene = .{ .width = size, .height = height, .dpi = 96 };
            try s.commands.append(gpa, .{ .markers = .{ .xs = x, .ys = y, .shape = .circle, .size = marker, .stroke_width = 1, .color = .black } });
            const r: raster.Renderer = try .init(gpa, &s);
            try expectEqual(@as(usize, if (x.len > xs.len) 2 else 0), r.unsorted.items.len);
            for (0..r.unsorted.items.len) |i| try r.sortMarkers(gpa, i);
            var painter: raster.Painter = try .init(gpa, &r);
            for (0..r.bandCount()) |index| {
                const band = try painter.band(@intCast(index));
                for (0..band.rows) |row| for (0..size) |column| {
                    const drawn = band.touched[row] >> @intCast(column >> band.chunk_shift) & 1 != 0;
                    all[band.first_row + row][column] = if (drawn) band.pixels[row * band.stride + column] else r.background;
                };
            }
        }
        try std.testing.expectEqualSlices([size]u32, &rows[0], &rows[1]);
        // The two groups of small markers do not touch.
        if (marker < 10) for (0..40) |row| try std.testing.expectEqualSlices(u32, &rows[0][row + 5], &rows[0][row + 45]);
    }
}

test "markers of any size are all drawn, each in its place" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const side = 700;
    // Three are at the same place, and one is outside.
    const xs = [_]f32{ 40.25, 350, 350, 350, 650.5, 220, -5000 };
    const ys = [_]f32{ 60, 300.5, 300.5, 300.5, 660.75, 500, 300 };
    // Up to 512 pixels as bitmaps, and as outlines above.
    for ([_]f32{ 20, 62, 75, 130, 400, 600 }) |marker| {
        var s: scene.Scene = .{ .width = side, .height = side, .dpi = 96 };
        try s.commands.append(gpa, .{ .markers = .{ .xs = &xs, .ys = &ys, .shape = .filled_square, .size = marker, .stroke_width = 1, .color = .black } });
        const r: raster.Renderer = try .init(gpa, &s);
        var painter: raster.Painter = try .init(gpa, &r);
        for (0..r.bandCount()) |index| {
            const band = try painter.band(@intCast(index));
            for (0..band.rows) |row| for (0..side) |column| {
                const drawn = band.touched[row] >> @intCast(column >> band.chunk_shift) & 1 != 0;
                const dark = drawn and band.pixels[row * band.stride + column] & 255 < 128;
                const x: f32 = @floatFromInt(column);
                const y: f32 = @floatFromInt(band.first_row + row);
                // How far the pixel's center is inside the nearest marker.
                var depth: f32 = -1e9;
                for (xs, ys) |cx, cy| depth = @max(depth, marker / 2 - @max(@abs(x + 0.5 - cx), @abs(y + 0.5 - cy)));
                if (@abs(depth) > 1) try expectEqual(depth > 0, dark);
            };
        }
    }
}

test "rotated text has the same pixels turned" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const f: font.Font = .{};
    const e = try font.resolve(&f, gpa, 'e');
    const p = try font.resolve(&f, gpa, 'p');
    var run: font.Run = .{
        .font = &f,
        .size = 30,
        .dx = 0,
        .dy = 0,
        .text = "ep",
        .glyphs = &.{ .{ .id = e.glyph, .x = 0 }, .{ .id = p.glyph, .x = 20 } },
        .width = 40,
    };
    const flat = try draw(gpa, &.{.{ .text = .{ .x = 4, .y = 30, .runs = (&run)[0..1] } }});
    const turned = try draw(gpa, &.{.{ .text = .{ .x = 30, .y = 44, .rotation = 90, .runs = (&run)[0..1] } }});
    var ink: usize = 0;
    for (0..size) |y| for (0..size) |x| {
        // (x, y) relative to (4, 30) turns into (y, -x) relative to (30, 44).
        const a = flat.at(x, y);
        ink += a;
        const b = turned.at(y, 47 - x);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(a)), @as(f32, @floatFromInt(b)), 9);
    };
    try std.testing.expect(ink > 255 * 60);
}
