//! The display list: what layout produces and every backend (png, svg, eps) draws.
//! Units are output pixels, origin top left, y down. Commands are drawn in order.
const std = @import("std");
const geom = @import("geom.zig");
const font = @import("font.zig");

pub const Scene = struct {
    /// Pixel size of the image.
    width: u32,
    height: u32,
    /// Pixels per inch, for physical size metadata and the eps point size.
    dpi: f32,
    background: geom.Color = .white,
    commands: std.ArrayList(Command) = .empty,
};

pub const Command = union(enum) {
    fill_rect: FillRect,
    polyline: Polyline,
    markers: Markers,
    /// Filled polygon, for arrow heads.
    polygon: Polygon,
    text: Text,
};

pub const FillRect = struct { rect: geom.Rect, color: geom.Color, clip: ?geom.Rect = null };

pub const Join = enum { miter, round };

/// Structure of arrays so large series stay compact and can be scanned with SIMD.
/// A point with a coordinate that is not finite ends the current line; the next finite point starts a new one.
/// Lines end square at their end points. A line whose last point equals its first is closed and has a join there.
/// `xs.len == ys.len`.
pub const Polyline = struct {
    xs: []const f32,
    ys: []const f32,
    width: f32,
    color: geom.Color,
    /// Alternating on/off lengths in pixels. Empty is solid.
    dash: []const f32 = &.{},
    join: Join = .round,
    /// Snap horizontal and vertical segments to whole pixels so axes, tics and grid stay crisp.
    /// Raster backend only.
    snap: bool = false,
    clip: ?geom.Rect = null,
};

pub const MarkerShape = enum { circle, filled_circle, square, filled_square, plus };

/// Points with a coordinate that is not finite are not drawn.
pub const Markers = struct {
    xs: []const f32,
    ys: []const f32,
    shape: MarkerShape,
    /// Full width of the marker, with its stroke.
    size: f32,
    stroke_width: f32,
    color: geom.Color,
};

pub const Polygon = struct { points: []const geom.Point, color: geom.Color, clip: ?geom.Rect = null };

/// One or more shaped runs sharing an origin. The layout has already applied the alignment.
pub const Text = struct {
    /// Baseline start of the text.
    x: f32,
    y: f32,
    /// Degrees counter-clockwise around (x, y). Only 0 and 90 are used.
    rotation: f32 = 0,
    color: geom.Color = .black,
    runs: []const font.Run,
};
