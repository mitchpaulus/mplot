//! Benchmark runner. Starts a program repeatedly and reports wall time, CPU time and peak memory.
//!
//!   run MPLOT DIR [RUNS]      times `MPLOT -c SCRIPT` for every script gen.sh wrote to DIR
//!   run -- RUNS PROGRAM ARG*  times any command in the working directory
//!
//! Standard output of the program goes to a file, as it would with `mplot -c x.mplot > x.png`.
const std = @import("std");
const Io = std.Io;

const scripts = [_][]const u8{ "small", "typical", "line500", "line200k", "scatter200k", "year8" };

const Sample = struct { wall_ms: f64, cpu_ms: f64, peak_mb: f64 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    const w = &stdout.interface;

    if (args.len < 3) {
        std.debug.print("usage: run MPLOT DIR [RUNS] | run -- RUNS PROGRAM ARG*\n", .{});
        std.process.exit(1);
    }
    try w.print("{s:<14} {s:>10} {s:>10} {s:>10} {s:>10}\n", .{ "script", "median_ms", "min_ms", "cpu_ms", "peak_MB" });
    if (std.mem.eql(u8, args[1], "--")) {
        const argv = try gpa.alloc([]const u8, args.len - 3);
        for (argv, args[3..]) |*to, from| to.* = from;
        try report(gpa, io, w, "command", argv, .cwd(), try std.fmt.parseInt(usize, args[2], 10));
    } else {
        const dir = try Io.Dir.cwd().openDir(io, args[2], .{});
        const runs = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 10;
        for (scripts) |name| {
            const script = try std.fmt.allocPrint(gpa, "{s}.mplot", .{name});
            try report(gpa, io, w, name, &.{ args[1], "-c", script }, dir, runs);
        }
    }
}

fn report(gpa: std.mem.Allocator, io: Io, w: *Io.Writer, name: []const u8, argv: []const []const u8, dir: Io.Dir, runs: usize) !void {
    const samples = try gpa.alloc(Sample, @max(1, runs));
    _ = try once(io, argv, dir); // Fills the file cache.
    for (samples) |*s| s.* = try once(io, argv, dir);
    std.mem.sort(Sample, samples, {}, struct {
        fn less(_: void, a: Sample, b: Sample) bool {
            return a.wall_ms < b.wall_ms;
        }
    }.less);
    const median = samples[samples.len / 2];
    try w.print("{s:<14} {d:>10.2} {d:>10.2} {d:>10.2} {d:>10.1}\n", .{ name, median.wall_ms, samples[0].wall_ms, median.cpu_ms, median.peak_mb });
    try w.flush();
}

fn once(io: Io, argv: []const []const u8, dir: Io.Dir) !Sample {
    const out = try dir.createFile(io, "bench.out", .{});
    defer out.close(io);
    const start = Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdin = .ignore,
        .stdout = .{ .file = out },
        .request_resource_usage_statistics = true,
    });
    const term = try child.wait(io);
    const wall = start.durationTo(Io.Timestamp.now(io, .awake));
    if (!term.success()) {
        std.debug.print("{s} failed: {any}\n", .{ argv[0], term });
        std.process.exit(1);
    }
    const usage = child.resource_usage_statistics;
    var cpu_ms: f64 = 0;
    if (@import("builtin").os.tag != .windows) if (usage.rusage) |ru| {
        cpu_ms = ms(ru.utime) + ms(ru.stime);
    };
    return .{
        .wall_ms = @as(f64, @floatFromInt(wall.nanoseconds)) / 1e6,
        .cpu_ms = cpu_ms,
        .peak_mb = @as(f64, @floatFromInt(usage.getMaxRss() orelse 0)) / (1024 * 1024),
    };
}

fn ms(t: std.posix.timeval) f64 {
    return @as(f64, @floatFromInt(t.sec)) * 1e3 + @as(f64, @floatFromInt(t.usec)) / 1e3;
}
