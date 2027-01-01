//! The hot loops, called through a table.
//!
//! A build for a known CPU calls them directly. A build for the baseline x86-64 CPU, which has to run on any
//! machine, holds them once more per CPU level (see build.zig and kernels_level.zig), and `select` picks the
//! best level the machine has. A call costs a jump per buffer, not per element.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("kernels/data.zig");
const deflate = @import("kernels/deflate.zig");
const layout = @import("kernels/layout.zig");
const raster = @import("kernels/raster.zig");
const simplify = @import("kernels/simplify.zig");
const svg = @import("kernels/svg.zig");

pub const Table = struct {
    countLines: *const @TypeOf(data.countLines) = data.countLines,
    indexBytes: *const @TypeOf(data.indexBytes) = data.indexBytes,
    indexCsv: *const @TypeOf(data.indexCsv) = data.indexCsv,
    indexWords: *const @TypeOf(data.indexWords) = data.indexWords,
    parseNumbers: *const @TypeOf(data.parseNumbers) = data.parseNumbers,
    parseTimes: *const @TypeOf(data.parseTimes) = data.parseTimes,
    apply: *const @TypeOf(data.apply) = data.apply,
    maskGaps: *const @TypeOf(data.maskGaps) = data.maskGaps,

    leadingZeros: *const @TypeOf(deflate.leadingZeros) = deflate.leadingZeros,
    trailingZeros: *const @TypeOf(deflate.trailingZeros) = deflate.trailingZeros,
    tokenize: *const @TypeOf(deflate.tokenize) = deflate.tokenize,
    differenceRow: *const @TypeOf(deflate.differenceRow) = deflate.differenceRow,
    packRgb: *const @TypeOf(deflate.packRgb) = deflate.packRgb,
    updateAdler: *const @TypeOf(deflate.Adler.update) = deflate.Adler.update,
    crc32: *const @TypeOf(deflate.crc32) = deflate.crc32,

    extent: *const @TypeOf(layout.extent) = layout.extent,
    transform: *const @TypeOf(layout.transform) = layout.transform,
    transformInside: *const @TypeOf(layout.transformInside) = layout.transformInside,
    smallestGap: *const @TypeOf(layout.smallestGap) = layout.smallestGap,

    strokeSegments: *const @TypeOf(raster.strokeSegments) = raster.strokeSegments,
    strokeEnds: *const @TypeOf(raster.strokeEnds) = raster.strokeEnds,
    quantizeCenters: *const @TypeOf(raster.quantizeCenters) = raster.quantizeCenters,
    addSprite: *const @TypeOf(raster.addSprite) = raster.addSprite,
    addMarkers: *const @TypeOf(raster.addMarkers) = raster.addMarkers,
    sumExtent: *const @TypeOf(raster.sumExtent) = raster.sumExtent,
    accumulate: *const @TypeOf(raster.accumulate) = raster.accumulate,
    blendIndexed: *const @TypeOf(raster.blendIndexed) = raster.blendIndexed,
    nearestColor: *const @TypeOf(raster.nearestColor) = raster.nearestColor,
    blendRgb: *const @TypeOf(raster.blendRgb) = raster.blendRgb,

    reduce: *const @TypeOf(simplify.reduce) = simplify.reduce,
    bounds: *const @TypeOf(svg.bounds) = svg.bounds,
};

/// The functions as compiled with the code that reads this.
pub const own: Table = .{};

/// Whether build.zig links the other levels. It uses the same condition.
pub const has_levels = builtin.cpu.arch == .x86_64 and builtin.cpu.model == std.Target.Cpu.Model.baseline(.x86_64, builtin.os);

pub const Level = enum(u8) { v1, v2, v3, v4 };

var active: *const Table = &own;

pub inline fn get() *const Table {
    return if (has_levels) active else &own;
}

extern fn mplot_kernels_v2() callconv(.c) *const anyopaque;
extern fn mplot_kernels_v3() callconv(.c) *const anyopaque;
extern fn mplot_kernels_v4() callconv(.c) *const anyopaque;

fn table(level: Level) *const Table {
    return switch (level) {
        .v1 => &own,
        // The same compiler builds every level, so the tables have the same layout.
        .v2 => @ptrCast(@alignCast(mplot_kernels_v2())),
        .v3 => @ptrCast(@alignCast(mplot_kernels_v3())),
        .v4 => @ptrCast(@alignCast(mplot_kernels_v4())),
    };
}

/// Call once, before other threads start. `wanted` names a lower level than the best one, for tests and benchmarks.
pub fn select(wanted: ?[]const u8) void {
    if (!has_levels) return;
    const best = bestLevel();
    const level = if (wanted) |name| std.meta.stringToEnum(Level, name) orelse best else best;
    active = table(if (@backingInt(level) < @backingInt(best)) level else best);
}

/// The highest level with every feature that the CPU and the operating system support.
fn bestLevel() Level {
    const leaves = cpuid(0, 0)[0];
    const one = cpuid(1, 0);
    // SSE3, SSSE3, CMPXCHG16B, SSE4.1, SSE4.2, POPCNT
    if (!all(one[2], &.{ 0, 9, 13, 19, 20, 23 })) return .v1;
    if (cpuid(0x8000_0000, 0)[0] < 0x8000_0001) return .v1;
    const extended = cpuid(0x8000_0001, 0)[2];
    // LAHF
    if (!all(extended, &.{0})) return .v1;
    // FMA, MOVBE, XSAVE, OSXSAVE, AVX, F16C, and LZCNT
    if (leaves < 7 or !all(one[2], &.{ 12, 22, 26, 27, 28, 29 }) or !all(extended, &.{5})) return .v2;
    const seven = cpuid(7, 0)[1];
    // BMI1, AVX2, BMI2, with the SSE and AVX registers saved by the system
    const saved = savedRegisters();
    if (!all(seven, &.{ 3, 5, 8 }) or !all(saved, &.{ 1, 2 })) return .v2;
    // AVX-512 F, DQ, CD, BW, VL, with the mask and wide registers saved
    if (!all(seven, &.{ 16, 17, 28, 30, 31 }) or !all(saved, &.{ 5, 6, 7 })) return .v3;
    return .v4;
}

fn all(register: u32, bits: []const u5) bool {
    for (bits) |bit| if (register >> bit & 1 == 0) return false;
    return true;
}

/// Registers a, b, c and d.
fn cpuid(leaf: u32, part: u32) [4]u32 {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (a),
          [_] "={ebx}" (b),
          [_] "={ecx}" (c),
          [_] "={edx}" (d),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (part),
    );
    return .{ a, b, c, d };
}

fn savedRegisters() u32 {
    return asm volatile (
        \\ xor %%ecx, %%ecx
        \\ xgetbv
        : [_] "={eax}" (-> u32),
        :
        : .{ .edx = true, .ecx = true });
}

test "every level this machine has gives the same results" {
    if (!has_levels) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    const n = 1000;
    const xs = try gpa.alloc(f64, n);
    defer gpa.free(xs);
    const ys = try gpa.alloc(f64, n);
    defer gpa.free(ys);
    const bytes = try gpa.alloc(u8, n);
    defer gpa.free(bytes);
    for (1..@backingInt(bestLevel()) + 1) |number| {
        const other = table(@fromBackingInt(@intCast(number)));
        for (0..200) |_| {
            for (xs, ys, bytes) |*x, *y, *b| {
                x.* = if (r.int(u6) == 0) std.math.nan(f64) else r.floatNorm(f64) * 100;
                y.* = if (r.int(u6) == 0) std.math.inf(f64) else r.floatNorm(f64) * 1e6;
                b.* = "0123456789.,#\n\t "[r.uintLessThan(usize, 16)];
            }
            const len = r.uintAtMost(usize, n);
            try std.testing.expectEqual(own.countLines(bytes.ptr, len), other.countLines(bytes.ptr, len));
            try std.testing.expectEqual(own.crc32(0, bytes.ptr, len), other.crc32(0, bytes.ptr, len));
            var a: deflate.Adler = .{};
            var b: deflate.Adler = .{};
            own.updateAdler(&a, bytes.ptr, len);
            other.updateAdler(&b, bytes.ptr, len);
            try std.testing.expectEqual(a, b);
            var c: layout.Extent = undefined;
            var d: layout.Extent = undefined;
            own.extent(xs.ptr, ys.ptr, len, -50, 50, &c);
            other.extent(xs.ptr, ys.ptr, len, -50, 50, &d);
            try std.testing.expectEqual(c, d);
            var masked_a: [n]f64 = undefined;
            var masked_b: [n]f64 = undefined;
            own.maskGaps(xs.ptr, ys.ptr, null, &masked_a, len);
            other.maskGaps(xs.ptr, ys.ptr, null, &masked_b, len);
            try std.testing.expectEqualSlices(u64, @ptrCast(masked_a[0..len]), @ptrCast(masked_b[0..len]));
        }
    }
}
