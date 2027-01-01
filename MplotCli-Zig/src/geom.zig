//! Geometry shared by the font, layout and backend modules.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Point = struct { x: f32, y: f32 };

pub const Rect = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    pub fn width(r: Rect) f32 {
        return r.x1 - r.x0;
    }
    pub fn height(r: Rect) f32 {
        return r.y1 - r.y0;
    }
};

/// 8 bit sRGB. Everything mplot draws is opaque.
pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,

    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    pub const white: Color = .{ .r = 255, .g = 255, .b = 255 };

    pub fn eql(a: Color, b: Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }
};

pub const Verb = enum(u8) { move, line, quad, cubic, close };

/// Outline path. `move` and `line` use 1 point, `quad` 2, `cubic` 3, `close` 0.
pub const Path = struct {
    verbs: std.ArrayList(Verb) = .empty,
    points: std.ArrayList(Point) = .empty,

    pub fn clear(p: *Path) void {
        p.verbs.clearRetainingCapacity();
        p.points.clearRetainingCapacity();
    }
    pub fn moveTo(p: *Path, gpa: Allocator, a: Point) Allocator.Error!void {
        try p.verbs.append(gpa, .move);
        try p.points.append(gpa, a);
    }
    pub fn lineTo(p: *Path, gpa: Allocator, a: Point) Allocator.Error!void {
        try p.verbs.append(gpa, .line);
        try p.points.append(gpa, a);
    }
    pub fn quadTo(p: *Path, gpa: Allocator, c: Point, a: Point) Allocator.Error!void {
        try p.verbs.append(gpa, .quad);
        try p.points.appendSlice(gpa, &.{ c, a });
    }
    pub fn cubicTo(p: *Path, gpa: Allocator, c1: Point, c2: Point, a: Point) Allocator.Error!void {
        try p.verbs.append(gpa, .cubic);
        try p.points.appendSlice(gpa, &.{ c1, c2, a });
    }
    pub fn close(p: *Path, gpa: Allocator) Allocator.Error!void {
        try p.verbs.append(gpa, .close);
    }
};
