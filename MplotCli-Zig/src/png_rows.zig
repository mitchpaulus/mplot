//! PNG rows: packs pixels, picks a filter per row and feeds the compressor.
const std = @import("std");
const raster = @import("raster.zig");
const deflate = @import("deflate.zig");
const filters = @import("kernels/deflate.zig");
const hot = @import("kernels.zig");
const Allocator = std.mem.Allocator;

/// Turns rows of pixels into filtered bytes and hands them to the compressor one by one, while they are in the
/// first level cache.
pub const RowEncoder = struct {
    compressor: deflate.Compressor,
    width: usize,
    bits: u32,
    row_bytes: usize,
    /// Bytes per pixel, at least 1: the distance of the nearest likely repeat.
    pixel: usize,
    /// Filtered rows of the current band, each with its filter byte, at their distance in the stream.
    staged: []u8,
    /// The chunks of each staged row that may not be zero.
    used: [raster.band_rows]u64 = @splat(0),
    /// The row above as plain bytes, and room for the current one. They swap roles.
    lines: [2][]u8,
    above: usize = 0,
    /// Chunks of each line that hold something else than the background.
    line_chunks: [2]u64 = @splat(0),
    /// Nothing is known about the row above, because this row starts a part.
    first: bool = true,
    /// Chunks of the row above that may differ from the background.
    above_chunks: u64 = 0,
    background: []const u8,
    chunk_bytes: usize = 0,

    pub fn init(gpa: Allocator, width: usize, bits: u32, background: u32) Allocator.Error!RowEncoder {
        const row_bytes = (width * bits + 7) / 8;
        const size = row_bytes + 32;
        const blank = try gpa.alloc(u8, size);
        if (bits == 24) {
            for (blank, 0..) |*b, i| b.* = @truncate(background >> @intCast(i % 3 * 8));
        } else @memset(blank, 0);
        const lines = try gpa.alloc(u8, 2 * size);
        @memcpy(lines[0..size], blank);
        @memcpy(lines[size..], blank);
        const staged = try gpa.alloc(u8, raster.band_rows * (row_bytes + 1));
        @memset(staged, 0);
        return .{
            .compressor = try .init(gpa),
            .width = width,
            .bits = bits,
            .row_bytes = row_bytes,
            .pixel = @max(1, bits / 8),
            .staged = staged,
            .lines = .{ lines[0..size], lines[size..] },
            .background = blank,
        };
    }

    /// Adds a band. `indexes` replace its pixels in a palette image, and are 0 outside the touched chunks.
    pub fn add(e: *RowEncoder, band: *const raster.Band, indexes: []const u8) Allocator.Error!void {
        e.chunk_bytes = (@as(usize, 1) << band.chunk_shift) * e.bits / 8;
        for (&e.used, 0..) |*used, r| {
            e.staged[r * (e.row_bytes + 1)] = 0;
            var runs = e.byteRuns(used.*);
            while (runs.next()) |run| @memset(e.staged[r * (e.row_bytes + 1) + 1 ..][run.first..run.end], 0);
            used.* = 0;
        }
        e.compressor.newBuffer(e.staged.len);
        for (0..band.rows) |r| {
            if (e.bits == 24) try e.addRgb(band, r) else try e.addIndexes(band, indexes, r);
        }
    }

    /// Starts a part that does not depend on the rows before it.
    pub fn restart(e: *RowEncoder) void {
        e.compressor.restart();
        e.first = true;
        e.above_chunks = 0;
    }

    fn addRgb(e: *RowEncoder, band: *const raster.Band, r: usize) Allocator.Error!void {
        const was = e.above_chunks;
        const now = band.touched[r];
        if (was | now == 0 and !e.first) return e.addSame(r);
        const above = e.lines[e.above].ptr;
        e.above = 1 - e.above;
        const line = e.lines[e.above].ptr;
        var stale = e.byteRuns(e.line_chunks[e.above] & ~now);
        while (stale.next()) |run| @memcpy(line[run.first..run.end], e.background[run.first..run.end]);
        var runs = e.byteRuns(now);
        while (runs.next()) |run| {
            hot.get().packRgb(line + run.first, band.pixels.ptr + r * band.stride + run.first / 3, (run.end - run.first) / 3);
        }
        e.line_chunks[e.above] = now;
        e.above_chunks = now;
        try e.filter(r, line, above, was | now);
    }

    fn addIndexes(e: *RowEncoder, band: *const raster.Band, indexes: []const u8, r: usize) Allocator.Error!void {
        const was = e.above_chunks;
        const above = if (was == 0) e.background.ptr else e.lines[e.above].ptr;
        e.above_chunks = band.touched[r];
        // Index 0 and filter 0: nothing but zeros.
        if (e.above_chunks == 0) {
            e.first = false;
            return e.compressor.zeros(e.row_bytes + 1);
        }
        const row = indexes[r * band.stride ..][0..e.width];
        if (e.bits < 8) {
            const line = e.lines[1 - e.above];
            switch (e.bits) {
                inline 1, 2, 4 => |bits| packIndexes(bits, line, row),
                else => unreachable,
            }
            e.above = 1 - e.above;
            return e.filter(r, line.ptr, above, was | e.above_chunks);
        }
        // Rows of one byte per pixel are used where they are. Only the last one of a band has to be kept.
        const previous = if (r > 0 and was != 0) row.ptr - band.stride else above;
        try e.filter(r, row.ptr, previous, was | e.above_chunks);
        if (r + 1 == band.rows) @memcpy(e.lines[e.above][0..e.row_bytes], row);
    }

    /// A row equal to the one above.
    fn addSame(e: *RowEncoder, r: usize) Allocator.Error!void {
        try e.addFilterByte(r, 2);
        e.compressor.zeros(e.row_bytes);
    }

    fn addFilterByte(e: *RowEncoder, r: usize, filter_type: u8) Allocator.Error!void {
        e.staged[r * (e.row_bytes + 1)] = filter_type;
        try e.compressor.byte(filter_type);
    }

    /// Filters and compresses a row that is background, here and above, outside the given chunks.
    fn filter(e: *RowEncoder, r: usize, row: [*]const u8, above: [*]const u8, chunks: u64) Allocator.Error!void {
        const at = r * (e.row_bytes + 1) + 1;
        const out = e.staged[at..][0..e.row_bytes];
        var cost: filters.RowCost = .{ .plain = 0, .up = 0 };
        var runs = e.byteRuns(chunks);
        while (runs.next()) |run| {
            const c = hot.get().differenceRow(out.ptr + run.first, row + run.first, above + run.first, run.end - run.first, e.pixel);
            cost.plain += c.plain;
            cost.up += c.up;
        }
        e.used[r] = chunks;
        if (cost.up == 0 and !e.first) return e.addSame(r);
        const plain = e.first or cost.plain <= cost.up;
        e.first = false;
        // Without a filter, an RGB background is not zero.
        if (plain and e.bits == 24) e.used[r] = std.math.maxInt(u64);
        try e.addFilterByte(r, if (plain) 0 else 2);
        runs = e.byteRuns(e.used[r]);
        var end: usize = 0;
        while (runs.next()) |run| {
            if (plain) @memcpy(out[run.first..run.end], row[run.first..run.end]);
            e.compressor.zeros(run.first - end);
            try e.compressor.bytes(e.staged, at + run.first, at + run.end, e.pixel);
            end = run.end;
        }
        e.compressor.zeros(e.row_bytes - end);
    }

    const ByteRuns = struct {
        runs: raster.Runs,
        chunk_bytes: usize,
        row_bytes: usize,

        fn next(b: *ByteRuns) ?raster.Runs.Run {
            const run = b.runs.next() orelse return null;
            const first = run.first * b.chunk_bytes;
            if (first >= b.row_bytes) return null;
            return .{ .first = first, .end = @min(run.end * b.chunk_bytes, b.row_bytes) };
        }
    };

    fn byteRuns(e: *const RowEncoder, chunks: u64) ByteRuns {
        return .{ .runs = .{ .mask = chunks }, .chunk_bytes = e.chunk_bytes, .row_bytes = e.row_bytes };
    }
};

/// Packs indexes that fit in `bits`, the first pixel in the highest bits.
fn packIndexes(comptime bits: u32, out: []u8, row: []const u8) void {
    const per = 8 / bits;
    for (out[0 .. (row.len + per - 1) / per], 0..) |*o, i| {
        var v: u8 = 0;
        for (0..per) |k| {
            const at = i * per + k;
            if (at < row.len) v |= row[at] << @intCast(8 - bits * (k + 1));
        }
        o.* = v;
    }
}
