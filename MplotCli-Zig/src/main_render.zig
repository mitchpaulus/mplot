//! Draws one plot: the chain from settings to the bytes of a finished image.
const std = @import("std");
const Allocator = std.mem.Allocator;
const data = @import("data.zig");
const diag = @import("diag.zig");
const eps = @import("eps.zig");
const font = @import("font.zig");
const layout = @import("layout.zig");
const png = @import("png.zig");
const resolve = @import("resolve.zig");
const spec = @import("spec.zig");
const svg = @import("svg.zig");

/// The result is complete, so a failure never leaves part of an image behind.
/// Warnings go to `diag`. Everything but the font is allocated with `gpa`.
pub fn render(
    gpa: Allocator,
    io: std.Io,
    fonts: *font.Finder,
    plot: *const spec.Plot,
) diag.Error![]const u8 {
    const series = try resolve.resolveSeries(gpa, plot);
    const loaded = try data.load(gpa, io, plot, series);
    const f = try fonts.get(plot.font_name);
    const scene = try layout.build(gpa, io, plot, series, loaded, f);

    var out: std.Io.Writer.Allocating = .init(gpa);
    const result = switch (plot.output_type) {
        .png => png.write(gpa, io, &scene, &out.writer),
        .svg => svg.write(gpa, &scene, &out.writer),
        .eps => eps.write(gpa, &scene, &out.writer),
    };
    // The writer only fails when it cannot grow.
    result catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        else => return diag.fail(gpa, "Cannot draw the plot: {t}.", .{err}),
    };
    return out.written();
}

test render {
    const parser = @import("parser.zig");
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const environ: std.process.Environ.Map = .init(gpa);
    var fonts: font.Finder = .{ .gpa = gpa, .io = std.testing.io, .environ = &environ };
    const source = "w 2 h 1 dpi 96 t \"A\" line o start\n1 2\n2 4\n3 3\nend\n";
    const signatures = [_]struct { spec.OutputType, []const u8 }{
        .{ .png, "\x89PNG\r\n\x1a\n" },
        .{ .svg, "<" },
        .{ .eps, "%!PS-Adobe" },
    };
    for (signatures) |case| {
        const plot = &(try parser.parse(gpa, source, null, &.{})).plots[0];
        plot.output_type = case[0];
        const bytes = try render(gpa, std.testing.io, &fonts, plot);
        try std.testing.expect(std.mem.startsWith(u8, bytes, case[1]));
    }
}

test "fonts outlive the memory of a plot" {
    const parser = @import("parser.zig");
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const environ: std.process.Environ.Map = .init(gpa);
    var fonts: font.Finder = .{ .gpa = gpa, .io = std.testing.io, .environ = &environ };
    const plot = &(try parser.parse(gpa, "w 2 h 1 dpi 96 t \"AV To \u{e9}\u{3b1}\u{2265}\" start\n1 2\n2 4\nend\n", null, &.{})).plots[0];
    var first: []const u8 = "";
    for (0..4) |round| {
        var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer memory.deinit();
        const bytes = try render(memory.allocator(), std.testing.io, &fonts, plot);
        if (round == 0) first = try gpa.dupe(u8, bytes);
        try std.testing.expectEqualSlices(u8, first, bytes);
    }
    try std.testing.expectEqual(1, fonts.found.count());
}
