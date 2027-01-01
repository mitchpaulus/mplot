//! Draws a scene and writes it as PNG.
//!
//! The image is drawn, filtered and compressed one band of rows at a time. Rows that are all background never
//! exist as pixels: they are a number of zero bytes for the compressor. Scenes with up to 256 colors become
//! palette images, with fewer bits per pixel when the palette is small; others are written as 8 bit RGB.
//!
//! Small scenes are drawn in order and compressed as one piece. Large scenes are drawn and compressed on threads,
//! every band a piece of its own, after long series of markers are grouped by place. The calling thread merges the colors of the bands into the palette, always in
//! the same order. As soon as they do not fit, all bands become RGB, from the pixels that are there already.
const std = @import("std");
const builtin = @import("builtin");
const scene = @import("scene.zig");
const raster = @import("raster.zig");
const deflate = @import("deflate.zig");
const filters = @import("kernels/deflate.zig");
const crew = @import("crew.zig");
const hot = @import("kernels.zig");
const palettes = @import("png_palette.zig");
const RowEncoder = @import("png_rows.zig").RowEncoder;
const Allocator = std.mem.Allocator;

pub const Error = raster.Error || std.Io.Writer.Error;

/// Most threads to use besides the calling one. Tests and benchmarks may lower it.
pub var thread_limit: usize = max_helpers;
const max_helpers = 15;

/// Writes the complete file. Width and height must be 1 to `raster.max_dimension`.
pub fn write(gpa: Allocator, io: std.Io, s: *const scene.Scene, w: *std.Io.Writer) Error!void {
    const renderer: raster.Renderer = try .init(gpa, s);
    var work: Work = try .init(gpa, &renderer);
    try writeFile(gpa, s, &try work.run(io), w);
}

const Image = struct {
    /// Bits per pixel: 1, 2, 4 or 8 for a palette, 24 for RGB.
    bits: u32,
    palette: palettes.Palette,
    parts: []const Part,
};

/// A piece of the compressed image, with the checksum that its chunk needs.
const Part = struct {
    stream: deflate.Part,
    crc: u32,

    fn init(stream: deflate.Part) Part {
        return .{ .stream = stream, .crc = hot.get().crc32(data_crc, stream.data.ptr, stream.data.len) };
    }
};

const data_crc = filters.crc32(0, "IDAT", 4);

fn paletteBits(n: usize) u32 {
    return if (n <= 2) 1 else if (n <= 4) 2 else if (n <= 16) 4 else 8;
}

/// Memory of each helper. It stays for the next image, because giving memory back while other threads run takes long: about
/// 0.6 ms for all of them, which the end of the process does for less.
var arenas: [max_helpers]std.heap.ArenaAllocator = @splat(.init(std.heap.page_allocator));

/// The bands of an image on their way through drawing and compressing.
const Work = struct {
    gpa: Allocator,
    r: *const raster.Renderer,
    /// The background and the colors of the commands.
    first_palette: palettes.Palette,
    palette: palettes.Palette,
    /// Bits per pixel of a palette image.
    bits: u32,
    /// Bands are drawn on any thread, each with its own list of colors.
    large: bool,
    /// The colors fit in a palette, unless they turn out not to.
    few_colors: bool,
    bands: []State,
    /// The bands in the order of drawing and merging. In a large scene the busiest ones come first, to find out
    /// early whether the colors fit in a palette, and so that no thread is left alone with one at the end.
    order: []u32,
    /// Parts of long series of markers that threads have begun to sort, and that are done.
    sorting: std.atomic.Value(usize) = .init(0),
    sorted: std.atomic.Value(usize) = .init(0),
    /// Position in `order` of the next band to draw.
    next: std.atomic.Value(usize) = .init(0),
    /// Bands to compress, in the order of `taken`. Each is there at most once per format.
    jobs: []Job,
    published: std.atomic.Value(usize) = .init(0),
    taken: std.atomic.Value(usize) = .init(0),
    /// The palette is full, or never was an option.
    rgb: std.atomic.Value(bool),
    finished: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    /// Threads besides the calling one.
    helpers: usize,

    const Job = struct { band: u32, rgb: bool };

    const State = struct {
        /// The fields below are set.
        drawn: std.atomic.Value(bool) = .init(false),
        pixels: union(enum) {
            /// Already compressed as RGB, or has too many colors for a palette.
            none,
            /// Positions in `colors`.
            drawn: *Surface,
            /// The same, with more colors than fit in a byte.
            listed: palettes.Indexed,
        } = .none,
        colors: []const u32 = &.{},
        /// Palette index of each of `colors`, or null if they do not fit.
        indexes: ?[]const u8 = null,
        /// Set by whoever compresses the band in the format of the image.
        part: Part = undefined,
        rgb_part: Part = undefined,
        rgb_done: bool = false,
    };

    /// One byte per pixel of a band.
    const Surface = struct {
        bytes: []u8,
        /// Chunks that may not be zero.
        used: [raster.band_rows]u64 = @splat(0),
        /// The band in it is compressed.
        free: std.atomic.Value(bool) = .init(true),
    };

    /// Estimated drawing time in nanoseconds from which threads pay, and how much of it pays for one more. Both are
    /// low because compressing such an image takes many times as long, which the estimate leaves out.
    const worth_threads = 1e5;
    const worth_thread = 1.5e4;

    fn init(gpa: Allocator, r: *const raster.Renderer) Allocator.Error!Work {
        const count = r.bandCount();
        const palette = palettes.Palette.init(r.background, r.colors.items);
        const time = r.totalWork();
        const large = time >= worth_threads;
        const threads = if (builtin.single_threaded or !large) 0 else blk: {
            const cores = std.Thread.getCpuCount() catch 1;
            break :blk @min(@as(usize, @trunc(@min(time / worth_thread, 64))), cores -| 1, count - 1, thread_limit, max_helpers);
        };
        const order = try gpa.alloc(u32, count);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        if (large) {
            const busy = try gpa.alloc(f32, count);
            for (busy, 0..) |*b, i| b.* = r.bandWork(i);
            std.mem.sort(u32, order, busy, busierThan);
        }
        const w: Work = .{
            .gpa = gpa,
            .r = r,
            .first_palette = palette orelse .{},
            .palette = palette orelse .{},
            .bits = if (r.unmixed()) paletteBits(if (palette) |p| p.count else 256) else 8,
            .large = large,
            .few_colors = !r.mixesColors(),
            .bands = try gpa.alloc(State, count),
            .order = order,
            .jobs = try gpa.alloc(Job, 2 * @as(usize, count)),
            .rgb = .init(palette == null),
            .helpers = threads,
        };
        @memset(w.bands, .{});
        return w;
    }

    fn busierThan(busy: []const f32, a: u32, b: u32) bool {
        return busy[a] > busy[b];
    }

    fn run(w: *Work, io: std.Io) Allocator.Error!Image {
        crew.start(io, w.helpers, w, help);
        defer {
            w.finished.store(true, .release);
            crew.finish();
        }
        var worker: Worker = .init(w.gpa, w);
        const whole = if (w.large) null else try w.drawSmall(&worker);
        if (whole == null) {
            try w.collect(&worker);
            while (try worker.step()) {}
        }
        w.finished.store(true, .release);
        crew.finish();
        if (w.failed.load(.acquire)) return error.OutOfMemory;

        const rgb = w.rgb.load(.monotonic);
        const parts = try w.gpa.alloc(Part, if (whole == null) w.bands.len else 1);
        if (whole) |part| parts[0] = part else for (parts, w.bands) |*p, *b| p.* = if (rgb) b.rgb_part else b.part;
        return .{ .bits = if (rgb) 24 else w.bits, .palette = w.palette, .parts = parts };
    }

    /// Draws and compresses band after band with one palette. Returns null if the image needs RGB.
    fn drawSmall(w: *Work, worker: *Worker) Allocator.Error!?Part {
        if (w.rgb.load(.monotonic)) return null;
        while (try worker.sort()) {}
        const painter = try worker.ownPainter();
        try painter.startPalette(&w.palette);
        const rows = try worker.encoder(w.bits);
        for (0..w.bands.len) |i| {
            const surface = try worker.freeSurface();
            const band = painter.indexedBand(@intCast(i), surface.bytes) catch |e| switch (e) {
                error.PaletteFull => {
                    w.rgb.store(true, .monotonic);
                    return null;
                },
                else => |other| return other,
            };
            surface.used = band.touched.*;
            try rows.add(&band, surface.bytes);
        }
        w.palette = painter.palette;
        return .init(try rows.compressor.finish(true));
    }

    /// Takes the bands as they are drawn, merges their colors, and has them compressed.
    fn collect(w: *Work, worker: *Worker) Allocator.Error!void {
        for (w.order, 0..) |i, done| {
            const b = &w.bands[i];
            var pause: crew.Pause = .{};
            while (!b.drawn.load(.acquire)) {
                if (w.failed.load(.acquire)) return error.OutOfMemory;
                if (!try worker.step()) pause.wait();
            }
            if (!w.rgb.load(.monotonic)) {
                b.indexes = if (b.pixels == .none) null else try w.palette.merge(w.gpa, b.colors);
                if (b.indexes != null or try w.mergeAgain(w.order[0 .. done + 1])) {
                    if (w.few_colors) w.publish(.{ .band = i, .rgb = false });
                    continue;
                }
                w.rgb.store(true, .release);
                for (w.order[0..done]) |k| w.publish(.{ .band = k, .rgb = true });
            }
            if (!b.rgb_done) w.publish(.{ .band = i, .rgb = true });
        }
        // With many colors it pays to wait for the last one before compressing anything.
        if (!w.few_colors and !w.rgb.load(.monotonic)) for (w.order) |i| w.publish(.{ .band = i, .rgb = false });
    }

    /// Starts the palette again with looser tolerances until the colors of the given bands fit. Returns false if
    /// they do not, or if bands have been compressed with the palette as it was.
    fn mergeAgain(w: *Work, bands: []const u32) Allocator.Error!bool {
        if (w.few_colors) return false;
        next: for (palettes.looser_tolerances) |tolerance| {
            if (tolerance <= w.palette.start_tolerance) continue;
            w.palette = w.first_palette;
            w.palette.start_tolerance = tolerance;
            for (bands) |i| {
                const b = &w.bands[i];
                if (b.pixels == .none) return false;
                b.indexes = try w.palette.merge(w.gpa, b.colors) orelse continue :next;
            }
            return true;
        }
        return false;
    }

    fn publish(w: *Work, job: Job) void {
        const at = w.published.load(.monotonic);
        w.jobs[at] = job;
        w.published.store(at + 1, .release);
    }

    fn take(w: *Work) ?Job {
        var at = w.taken.load(.monotonic);
        while (at < w.published.load(.acquire)) {
            at = w.taken.cmpxchgWeak(at, at + 1, .monotonic, .monotonic) orelse return w.jobs[at];
        }
        return null;
    }

    fn help(w: *Work, place: usize) void {
        const arena = &arenas[place];
        const gpa = arena.allocator();
        _ = arena.reset(.retain_capacity);
        // Bands of many colors need much more memory than others.
        if (!w.few_colors and arena.queryCapacity() == 0) reserve(gpa) catch {};
        var worker: Worker = .init(gpa, w);
        var pause: crew.Pause = .{};
        while (!w.finished.load(.acquire)) {
            const busy = worker.step() catch {
                w.failed.store(true, .release);
                return;
            };
            if (busy) pause = .{} else pause.wait();
        }
    }
};

/// Makes an empty arena start with 2 MB that are aligned, so that Linux can back them with one huge page. That holds
/// nearly everything a small plot or a thread needs, and takes less time than to fault in small pages one by one.
pub fn reserve(arena: Allocator) Allocator.Error!void {
    const size = 2 << 20;
    arena.free(try arena.alignedAlloc(u8, .fromByteUnits(size), size));
}

/// What one thread needs to draw and compress bands. Everything is made on first use.
const Worker = struct {
    gpa: Allocator,
    w: *Work,
    painter: ?raster.Painter = null,
    indexer: palettes.Indexer,
    /// What `State.pixels` points to. Used again once they are free.
    surfaces: std.ArrayList(*Work.Surface) = .empty,
    /// For palette images and for RGB.
    encoders: [2]?RowEncoder = .{ null, null },

    fn init(gpa: Allocator, w: *Work) Worker {
        return .{ .gpa = gpa, .w = w, .indexer = .{ .gpa = gpa } };
    }

    /// Does one piece of work. Returns false if there is none at the moment.
    fn step(t: *Worker) Allocator.Error!bool {
        const w = t.w;
        if (try t.sort()) return true;
        if (w.sorted.load(.acquire) < w.r.unsorted.items.len) return false;
        if (w.take()) |job| {
            if (job.rgb) {
                w.bands[job.band].rgb_part = try t.compressRgb(job.band, &try t.exactPixels(job.band));
            } else if (!w.rgb.load(.monotonic)) {
                const rows = try t.encoder(w.bits);
                rows.restart();
                try t.addIndexed(rows, job.band);
                w.bands[job.band].part = .init(try rows.compressor.finish(job.band + 1 == w.bands.len));
            }
            return true;
        }
        if (w.next.load(.monotonic) >= w.bands.len) return false;
        const at = w.next.fetchAdd(1, .monotonic);
        if (at >= w.bands.len) return false;
        try t.draw(w.order[at]);
        return true;
    }

    /// Sorts a part of the markers. Returns false if none is left to begin with.
    fn sort(t: *Worker) Allocator.Error!bool {
        const count = t.w.r.unsorted.items.len;
        if (t.w.sorting.load(.monotonic) >= count) return false;
        const at = t.w.sorting.fetchAdd(1, .monotonic);
        if (at >= count) return false;
        try t.w.r.sortMarkers(t.gpa, at);
        _ = t.w.sorted.fetchAdd(1, .release);
        return true;
    }

    fn draw(t: *Worker, i: u32) Allocator.Error!void {
        const w = t.w;
        const b = &w.bands[i];
        if (w.rgb.load(.monotonic)) {
            b.rgb_part = try t.compressRgb(i, &try (try t.ownPainter()).band(i));
            b.rgb_done = true;
        } else if (!w.few_colors or !try t.drawIndexes(i, b)) try t.drawColors(i, b);
        b.drawn.store(true, .release);
    }

    /// Draws a band with a palette of its own. Returns false if that is too small.
    fn drawIndexes(t: *Worker, index: u32, b: *Work.State) Allocator.Error!bool {
        const painter = try t.ownPainter();
        var palette = t.w.first_palette;
        palette.exact = true;
        try painter.startPalette(&palette);
        const surface = try t.freeSurface();
        const band = painter.indexedBand(index, surface.bytes) catch |e| switch (e) {
            error.PaletteFull => {
                surface.used = painter.touched;
                return false;
            },
            else => |other| return other,
        };
        surface.used = band.touched.*;
        surface.free.store(false, .monotonic);
        b.pixels = .{ .drawn = surface };
        b.colors = try t.gpa.dupe(u32, painter.palette.colors[0..painter.palette.count]);
        return true;
    }

    /// Draws a band as colors and lists them.
    fn drawColors(t: *Worker, index: u32, b: *Work.State) Allocator.Error!void {
        const band = try (try t.ownPainter()).band(index);
        const ids = try t.gpa.alloc(u16, band.pixels.len);
        if (try t.indexer.index(&band, t.w.r.background, ids)) |indexed| {
            b.pixels = .{ .listed = indexed };
            b.colors = indexed.colors;
        }
    }

    /// A surface that is all zero.
    fn freeSurface(t: *Worker) Allocator.Error!*Work.Surface {
        for (t.surfaces.items) |surface| if (surface.free.load(.acquire)) {
            const stride = t.w.r.stride;
            for (&surface.used, 0..) |*used, row| {
                var runs: raster.Runs = .{ .mask = used.* };
                while (runs.next()) |run| @memset(surface.bytes[row * stride ..][0..stride][run.first << t.w.r.chunk_shift .. @min(run.end << t.w.r.chunk_shift, stride)], 0);
                used.* = 0;
            }
            return surface;
        };
        const surface = try t.gpa.create(Work.Surface);
        surface.* = .{ .bytes = try t.gpa.alloc(u8, t.w.r.stride * raster.band_rows) };
        @memset(surface.bytes, 0);
        try t.surfaces.append(t.gpa, surface);
        return surface;
    }

    fn ownPainter(t: *Worker) Allocator.Error!*raster.Painter {
        if (t.painter == null) t.painter = try .init(t.gpa, t.w.r);
        return &t.painter.?;
    }

    fn encoder(t: *Worker, bits: u32) Allocator.Error!*RowEncoder {
        const e = &t.encoders[@intFromBool(bits == 24)];
        if (e.* == null) e.* = try .init(t.gpa, @intCast(t.w.r.width), bits, t.w.r.background);
        return &e.*.?;
    }

    fn compressRgb(t: *Worker, index: usize, band: *const raster.Band) Allocator.Error!Part {
        const rows = try t.encoder(24);
        rows.restart();
        try rows.add(band, &.{});
        return .init(try rows.compressor.finish(index + 1 == t.w.bands.len));
    }

    /// The colors of a band that has been drawn before.
    fn exactPixels(t: *Worker, index: u32) Allocator.Error!raster.Band {
        const painter = try t.ownPainter();
        const indexed = switch (t.w.bands[index].pixels) {
            .listed => |*indexed| indexed,
            else => return painter.band(index),
        };
        var band = t.w.r.bandOf(index, &indexed.touched);
        const pixels = try painter.ownPixels();
        band.pixels = pixels;
        for (0..band.rows) |row| {
            var runs: raster.Runs = .{ .mask = indexed.touched[row] };
            while (runs.next()) |run| {
                const from = row * band.stride + (run.first << band.chunk_shift);
                const to = row * band.stride + @min(run.end << band.chunk_shift, band.stride);
                for (pixels[from..to], indexed.ids[from..to]) |*p, id| p.* = indexed.colors[id];
            }
        }
        return band;
    }

    /// Filters and compresses a band as palette indexes.
    fn addIndexed(t: *Worker, rows: *RowEncoder, index: u32) Allocator.Error!void {
        const b = &t.w.bands[index];
        const indexes = b.indexes.?;
        const surface = switch (b.pixels) {
            .drawn => |surface| blk: {
                for (indexes, 0..) |to, from| if (to != from) {
                    t.replace(u8, surface.bytes, surface.bytes, &surface.used, indexes);
                    break;
                };
                break :blk surface;
            },
            .listed => |*indexed| blk: {
                const surface = try t.freeSurface();
                surface.used = indexed.touched;
                t.replace(u16, surface.bytes, indexed.ids, &surface.used, indexes);
                break :blk surface;
            },
            .none => unreachable,
        };
        try rows.add(&t.w.r.bandOf(index, &surface.used), surface.bytes);
        surface.free.store(true, .release);
    }

    fn replace(t: *const Worker, comptime Id: type, out: []u8, ids: []const Id, touched: *const [raster.band_rows]u64, indexes: []const u8) void {
        const stride = t.w.r.stride;
        for (touched, 0..) |mask, row| {
            var runs: raster.Runs = .{ .mask = mask };
            while (runs.next()) |run| {
                const from = row * stride + (run.first << t.w.r.chunk_shift);
                const to = row * stride + @min(run.end << t.w.r.chunk_shift, stride);
                for (out[from..to], ids[from..to]) |*o, id| o.* = indexes[id];
            }
        }
    }
};

// ---- File ----

const signature = "\x89PNG\r\n\x1a\n";

fn writeFile(gpa: Allocator, s: *const scene.Scene, image: *const Image, w: *std.Io.Writer) Error!void {
    try w.writeAll(signature);
    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], s.width, .big);
    std.mem.writeInt(u32, header[4..8], s.height, .big);
    header[8] = if (image.bits == 24) 8 else @intCast(image.bits);
    header[9] = if (image.bits == 24) 2 else 3;
    header[10..13].* = .{ 0, 0, 0 };
    try writeChunk(w, "IHDR", &header);

    const per_meter = @as(f64, s.dpi) / 0.0254;
    if (per_meter >= 1 and per_meter < std.math.maxInt(i32)) {
        var physical: [9]u8 = undefined;
        const n: u32 = @trunc(per_meter + 0.5);
        std.mem.writeInt(u32, physical[0..4], n, .big);
        std.mem.writeInt(u32, physical[4..8], n, .big);
        physical[8] = 1;
        try writeChunk(w, "pHYs", &physical);
    }
    if (image.bits != 24) {
        var colors: [256 * 3]u8 = undefined;
        const palette = &image.palette;
        for (palette.colors[0..palette.count], 0..) |c, i| {
            colors[i * 3 ..][0..3].* = .{ @truncate(c), @truncate(c >> 8), @truncate(c >> 16) };
        }
        try writeChunk(w, "PLTE", colors[0 .. palette.count * 3]);
    }
    const sums = try gpa.alloc(deflate.Part, image.parts.len);
    for (sums, image.parts) |*sum, p| sum.* = p.stream;
    try writeChunk(w, "IDAT", &deflate.header);
    for (image.parts) |p| try writeChecked(w, "IDAT", p.stream.data, p.crc);
    try writeChunk(w, "IDAT", &deflate.trailer(sums));
    try writeChunk(w, "IEND", "");
}

fn writeChunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) std.Io.Writer.Error!void {
    return writeChecked(w, kind, data, hot.get().crc32(hot.get().crc32(0, kind, 4), data.ptr, data.len));
}

fn writeChecked(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8, crc: u32) std.Io.Writer.Error!void {
    var head: [8]u8 = undefined;
    // A part is at most one band of rows, or 40,000 tokens, or all runs: always far below 2 GiB.
    std.mem.writeInt(u32, head[0..4], @intCast(data.len), .big);
    head[4..8].* = kind.*;
    try w.writeAll(&head);
    try w.writeAll(data);
    var tail: [4]u8 = undefined;
    std.mem.writeInt(u32, &tail, crc, .big);
    try w.writeAll(&tail);
}

// ---- Tests ----

/// Decodes a file written by `write` to packed pixels with the decompressor of the standard library.
fn decode(gpa: Allocator, file: []const u8, width: usize, height: usize) ![]u32 {
    try std.testing.expectEqualStrings(signature, file[0..8]);
    var data: std.ArrayList(u8) = .empty;
    var colors: []const u8 = "";
    var bits: usize = 0;
    var at: usize = 8;
    while (at < file.len) {
        const n = std.mem.readInt(u32, file[at..][0..4], .big);
        const kind = file[at + 4 ..][0..4];
        const body = file[at + 8 ..][0..n];
        try std.testing.expectEqual(std.hash.Crc32.hash(file[at + 4 ..][0 .. n + 4]), std.mem.readInt(u32, file[at + 8 + n ..][0..4], .big));
        if (std.mem.eql(u8, kind, "IHDR")) {
            try std.testing.expectEqual(width, std.mem.readInt(u32, body[0..4], .big));
            try std.testing.expectEqual(height, std.mem.readInt(u32, body[4..8], .big));
            bits = if (body[9] == 2) 24 else body[8];
        }
        if (std.mem.eql(u8, kind, "PLTE")) colors = body;
        if (std.mem.eql(u8, kind, "IDAT")) try data.appendSlice(gpa, body);
        at += n + 12;
    }
    const row = (width * bits + 7) / 8;
    const raw = try gpa.alloc(u8, (row + 1) * height);
    var in: std.Io.Reader = .fixed(data.items);
    var d: std.compress.flate.Decompress = .init(&in, .zlib, try gpa.alloc(u8, std.compress.flate.max_window_len));
    try d.reader.readSliceAll(raw);
    var more: [1]u8 = undefined;
    try std.testing.expectEqual(0, try d.reader.readSliceShort(&more));
    try std.testing.expectEqual(std.hash.Adler32.hash(raw), std.mem.readInt(u32, data.items[data.items.len - 4 ..][0..4], .big));

    const pixels = try gpa.alloc(u32, width * height);
    for (0..height) |y| {
        const line = raw[y * (row + 1) + 1 ..][0..row];
        switch (raw[y * (row + 1)]) {
            0 => {},
            2 => if (y > 0) for (line, raw[(y - 1) * (row + 1) + 1 ..][0..row]) |*v, a| {
                v.* +%= a;
            },
            else => return error.UnexpectedFilter,
        }
        for (pixels[y * width ..][0..width], 0..) |*p, x| {
            const rgb = if (bits == 24) line[x * 3 ..][0..3] else blk: {
                const byte = line[x * bits / 8];
                const index = (byte >> @intCast(8 - bits - x * bits % 8)) & ((@as(usize, 1) << @intCast(bits)) - 1);
                break :blk colors[index * 3 ..][0..3];
            };
            p.* = rgb[0] | @as(u32, rgb[1]) << 8 | @as(u32, rgb[2]) << 16;
        }
    }
    return pixels;
}

/// Draws the scene on its own, writes the file, and compares every pixel.
fn expectExact(gpa: Allocator, s: *const scene.Scene) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    try write(gpa, std.testing.io, s, &out.writer);
    const got = try decode(gpa, out.written(), s.width, s.height);

    const r: raster.Renderer = try .init(gpa, s);
    for (0..r.unsorted.items.len) |i| try r.sortMarkers(gpa, i);
    var painter: raster.Painter = try .init(gpa, &r);
    const wanted = try gpa.alloc(u32, got.len);
    for (0..r.bandCount()) |i| {
        const band = try painter.band(@intCast(i));
        for (0..band.rows) |y| for (0..s.width) |x| {
            const drawn = band.touched[y] >> @intCast(x >> band.chunk_shift) & 1 != 0;
            wanted[(band.first_row + y) * s.width + x] = if (drawn) band.pixels[y * band.stride + x] else r.background;
        };
    }
    // A palette that fills up replaces some colors by similar ones.
    const palette = out.written()[25] == 3;
    const few = palette and paletteSize(out.written()) <= 90 and r.colors.items.len < 4;
    if (!palette or few) return std.testing.expectEqualSlices(u32, wanted, got);
    for (wanted, got) |a, b| for (std.mem.toBytes(a), std.mem.toBytes(b)) |x, y| {
        try std.testing.expect(@max(x, y) - @min(x, y) <= 24);
    };
}

fn paletteSize(file: []const u8) usize {
    const at = std.mem.indexOf(u8, file, "PLTE").?;
    return std.mem.readInt(u32, file[at - 4 ..][0..4], .big) / 3;
}

/// Mostly reasonable coordinates, and some hostile ones.
fn randomCoordinate(random: std.Random) f32 {
    const odd = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30, 3e38, 1e-40, 0, -0.0, 65536, -65535.9, 1e6, 2147483648, -3e9 };
    return switch (random.uintLessThan(u8, 24)) {
        0 => odd[random.uintLessThan(usize, odd.len)],
        1...4 => @floatFromInt(random.intRangeAtMost(i32, -20, 320)),
        else => random.float(f32) * 340 - 20,
    };
}

fn randomColor(random: std.Random) @import("geom.zig").Color {
    return if (random.uintLessThan(u8, 3) == 0) .black else .{ .r = random.int(u8), .g = random.int(u8), .b = random.int(u8) };
}

fn randomScene(gpa: Allocator, random: std.Random) !scene.Scene {
    const geom = @import("geom.zig");
    var s: scene.Scene = .{
        .width = random.intRangeAtMost(u32, 1, if (random.boolean()) 300 else 70),
        .height = random.intRangeAtMost(u32, 1, 260),
        .dpi = if (random.boolean()) 96 else randomCoordinate(random),
        .background = if (random.boolean()) .white else randomColor(random),
    };
    const sizes = [_]f32{ 0, 0.01, 0.3, 1, 1.5, 2, 4, 7.3, 15, 40, 700, 1e30, -3, std.math.nan(f32), std.math.inf(f32) };
    const plain_only = random.uintLessThan(u8, 4) == 0;
    for (0..random.uintLessThan(usize, 12)) |_| {
        const color = randomColor(random);
        const clip: ?geom.Rect = if (random.uintLessThan(u8, 3) != 0) null else .{
            .x0 = randomCoordinate(random),
            .y0 = randomCoordinate(random),
            .x1 = randomCoordinate(random),
            .y1 = randomCoordinate(random),
        };
        const size = if (random.boolean()) random.float(f32) * 12 else sizes[random.uintLessThan(usize, sizes.len)];
        const n = if (random.uintLessThan(u8, 8) == 0) random.uintLessThan(usize, 900) else random.uintLessThan(usize, 12);
        const xs = try gpa.alloc(f32, n);
        const ys = try gpa.alloc(f32, n);
        for (xs, ys) |*x, *y| {
            x.* = randomCoordinate(random);
            y.* = randomCoordinate(random);
        }
        if (random.boolean()) for (1..@max(n, 1)) |i| {
            // Right angles.
            if (i % 2 == 0) xs[i] = xs[i - 1] else ys[i] = ys[i - 1];
        };
        if (n > 3 and random.uintLessThan(u8, 3) == 0) {
            xs[n - 1] = xs[0];
            ys[n - 1] = ys[0];
        }
        const dash = try gpa.alloc(f32, random.uintLessThan(usize, 6));
        for (dash) |*d| d.* = if (random.uintLessThan(u8, 9) == 0) randomCoordinate(random) else random.float(f32) * 9;
        try s.commands.append(gpa, switch (if (plain_only) 0 else random.uintLessThan(u8, 7)) {
            0 => .{ .fill_rect = .{
                .rect = if (plain_only)
                    .{ .x0 = @floor(random.float(f32) * 90), .y0 = @floor(random.float(f32) * 90), .x1 = @floor(random.float(f32) * 200), .y1 = @floor(random.float(f32) * 200) }
                else
                    .{ .x0 = randomCoordinate(random), .y0 = randomCoordinate(random), .x1 = randomCoordinate(random), .y1 = randomCoordinate(random) },
                .color = color,
                .clip = if (plain_only) null else clip,
            } },
            1, 2, 3 => .{ .polyline = .{
                .xs = xs,
                .ys = ys,
                .width = size,
                .color = color,
                .dash = if (random.boolean()) &.{} else dash,
                .join = if (random.boolean()) .round else .miter,
                .snap = random.boolean(),
                .clip = clip,
            } },
            4 => .{ .markers = .{
                .xs = xs,
                .ys = ys,
                .shape = random.enumValue(scene.MarkerShape),
                .size = size,
                .stroke_width = sizes[random.uintLessThan(usize, sizes.len)],
                .color = color,
            } },
            5 => blk: {
                const font = @import("font.zig");
                const built_in = struct {
                    const f: font.Font = .{};
                };
                const glyphs = try gpa.alloc(font.Glyph, n % 20);
                for (glyphs, 0..) |*g, i| g.* = .{
                    .id = random.uintLessThan(u32, 130),
                    .x = if (random.uintLessThan(u8, 20) == 0) randomCoordinate(random) else @as(f32, @floatFromInt(i)) * 9.3,
                };
                const runs = try gpa.alloc(font.Run, 1);
                runs[0] = .{
                    .font = &built_in.f,
                    .size = if (random.boolean()) 5 + random.float(f32) * 50 else sizes[random.uintLessThan(usize, sizes.len)],
                    .dx = if (random.boolean()) 0 else randomCoordinate(random),
                    .dy = 0,
                    .text = "",
                    .glyphs = glyphs,
                    .width = 0,
                };
                break :blk .{ .text = .{
                    .x = randomCoordinate(random),
                    .y = randomCoordinate(random),
                    .rotation = switch (random.uintLessThan(u8, 4)) {
                        0, 1 => 0,
                        2 => 90,
                        else => randomCoordinate(random),
                    },
                    .color = color,
                    .runs = runs,
                } };
            },
            else => blk: {
                const points = try gpa.alloc(geom.Point, n);
                for (points, xs, ys) |*p, x, y| p.* = .{ .x = x, .y = y };
                break :blk .{ .polygon = .{ .points = points, .color = color, .clip = clip } };
            },
        });
    }
    return s;
}

test "random scenes decode to the drawn pixels" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (0..60) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        _ = arena.reset(.retain_capacity);
        var prng: std.Random.DefaultPrng = .init(seed);
        const s = try randomScene(arena.allocator(), prng.random());
        try expectExact(arena.allocator(), &s);
    }
}

test "small palettes use few bits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    for ([_]usize{ 0, 1, 2, 3, 4, 15, 16 }, [_]u8{ 1, 1, 2, 2, 4, 4, 8 }) |n, bits| {
        var s: scene.Scene = .{ .width = 77, .height = 131, .dpi = 96 };
        for (0..n) |i| {
            const at: f32 = @floatFromInt(i * 4);
            try s.commands.append(gpa, .{ .fill_rect = .{
                .rect = .{ .x0 = at, .y0 = at, .x1 = at + 9, .y1 = at + 70 },
                .color = .{ .r = @intCast(i), .g = 0, .b = 200 },
            } });
        }
        var out: std.Io.Writer.Allocating = .init(gpa);
        try write(gpa, std.testing.io, &s, &out.writer);
        try std.testing.expectEqual(bits, out.written()[24]);
        try expectExact(gpa, &s);
    }
}

test "the file does not depend on the number of threads" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    defer thread_limit = 15;
    // Enough work for threads in every stage: with few colors, and with too many for a palette.
    for ([_]usize{ 1, 12 }) |colors| {
        var prng: std.Random.DefaultPrng = .init(colors);
        const random = prng.random();
        var s: scene.Scene = .{ .width = 900, .height = 700, .dpi = 96 };
        for (0..colors) |_| {
            const xs = try gpa.alloc(f32, 40_000 / colors);
            const ys = try gpa.alloc(f32, xs.len);
            for (xs, ys) |*x, *y| {
                x.* = random.float(f32) * 900;
                y.* = random.float(f32) * 700;
            }
            const color = randomColor(random);
            const few = xs.len / 30;
            try s.commands.append(gpa, .{ .polyline = .{ .xs = xs[0..few], .ys = ys[0..few], .width = 0.7, .color = color } });
            try s.commands.append(gpa, .{ .markers = .{ .xs = xs, .ys = ys, .shape = .circle, .size = 9, .stroke_width = 1, .color = color } });
        }
        thread_limit = 0;
        try expectExact(gpa, &s);
        var alone: std.Io.Writer.Allocating = .init(gpa);
        try write(gpa, std.testing.io, &s, &alone.writer);
        try std.testing.expectEqual(@as(u8, if (colors == 1) 3 else 2), alone.written()[25]);
        for ([_]usize{ 1, 2, 15 }) |limit| {
            thread_limit = limit;
            var out: std.Io.Writer.Allocating = .init(gpa);
            try write(gpa, std.testing.io, &s, &out.writer);
            try std.testing.expectEqualSlices(u8, alone.written(), out.written());
        }
    }
}

test "smallest image" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const s: scene.Scene = .{ .width = 1, .height = 1, .dpi = 96 };
    var out: std.Io.Writer.Allocating = .init(gpa);
    try write(gpa, std.testing.io, &s, &out.writer);
    try std.testing.expectEqualStrings(signature, out.written()[0..8]);
}
