//! Profiler for Linux. Runs the stages of drawing a plot many times in one process.
//!
//!   profile SCRIPT [RUNS] [--threads N]            time and CPU counters of every stage
//!   profile SCRIPT [RUNS] [--threads N] --sample STAGE
//!       samples where one stage spends its cycles and prints "ADDRESS COUNT" lines for bench/hot.py
//!
//! Every run starts with a fresh arena, so the page faults of a real run are included. Counters cover user code of all
//! threads. Medians of the runs are shown.
const std = @import("std");
const mplot = @import("mplot");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

/// The same as in src/main.zig, so that threads cost the same.
pub const std_options: std.Options = .{ .signal_stack_size = null };

const Stage = enum { parse, data, font, layout, png };
const stage_count = std.enums.values(Stage).len;
const Counter = enum { cycles, instructions, cache_misses, branch_misses };
const counter_count = std.enums.values(Counter).len;

const Sample = struct { ns: u64 = 0, counters: [counter_count]u64 = @splat(0), allocated: u64 = 0, faults: u64 = 0 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    var script: ?[]const u8 = null;
    var runs: usize = 50;
    var sampled: ?Stage = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--threads")) {
            i += 1;
            mplot.png.thread_limit = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--sample")) {
            i += 1;
            sampled = std.meta.stringToEnum(Stage, args[i]) orelse return error.UnknownStage;
        } else if (script == null) script = args[i] else runs = try std.fmt.parseInt(usize, args[i], 10);
    }
    const path = script orelse return error.NoScript;
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    const base = std.fs.path.dirname(path) orelse ".";

    var sampler: ?Sampler = if (sampled != null) try .init(gpa) else null;
    const counters: ?Counters = if (sampled == null) Counters.init() catch null else null;
    const samples = try gpa.alloc([stage_count]Sample, runs);
    var bytes: usize = 0;
    for (samples, 0..) |*run, n| {
        var counting: Counting = .{ .child = std.heap.page_allocator };
        var arena: std.heap.ArenaAllocator = .init(counting.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        var clock: Clock = .{ .io = io, .counters = counters, .counting = &counting, .sampler = if (sampler) |*s| s else null, .sampled = sampled, .first = n == 0 };

        clock.start(.parse);
        const plot = switch (try mplot.parser.parse(a, source, base, &.{})) {
            .plots => |p| &p[0],
            .syntax_errors => return error.SyntaxError,
        };
        const series = try mplot.resolve.resolveSeries(a, plot);
        clock.stop(.parse, run);
        clock.start(.data);
        const loaded = try mplot.data.load(a, io, plot, series);
        clock.stop(.data, run);
        clock.start(.font);
        const f = try mplot.font.find(a, io, init.environ_map, plot.font_name);
        clock.stop(.font, run);
        clock.start(.layout);
        const scene = try mplot.layout.build(a, io, plot, series, loaded, f);
        clock.stop(.layout, run);
        clock.start(.png);
        var out: std.Io.Writer.Allocating = .init(a);
        try mplot.png.write(a, io, &scene, &out.writer);
        clock.stop(.png, run);
        bytes = out.written().len;
    }

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const w = &stdout.interface;
    defer w.flush() catch {};
    if (sampler) |*s| return s.print(w);
    try w.print("{s:<8}{s:>9}{s:>9}{s:>10}{s:>10}{s:>6}{s:>11}{s:>11}{s:>9}{s:>8}\n", .{ "stage", "ms", "min_ms", "Mcycles", "Minstr", "ipc", "cachemiss", "brmiss", "alloc_KB", "faults" });
    var total: f64 = 0;
    for (std.enums.values(Stage)) |stage| {
        const s = @backingInt(stage);
        const ns = median(gpa, samples, s, "ns", 0);
        const cycles = median(gpa, samples, s, "counters", 0);
        const instructions = median(gpa, samples, s, "counters", 1);
        var min: u64 = std.math.maxInt(u64);
        for (samples) |run| min = @min(min, run[s].ns);
        total += ns / 1e6;
        try w.print("{t:<8}{d:>9.3}{d:>9.3}{d:>10.3}{d:>10.3}{d:>6.2}{d:>11.0}{d:>11.0}{d:>9.0}{d:>8.0}\n", .{
            stage,                                         ns / 1e6,                             @as(f64, @floatFromInt(min)) / 1e6,     cycles / 1e6,
            instructions / 1e6,                            instructions / @max(cycles, 1),       median(gpa, samples, s, "counters", 2), median(gpa, samples, s, "counters", 3),
            median(gpa, samples, s, "allocated", 0) / 1e3, median(gpa, samples, s, "faults", 0),
        });
    }
    try w.print("total   {d:>9.3}   png {d} bytes\n", .{ total, bytes });
}

fn median(gpa: Allocator, samples: []const [stage_count]Sample, stage: usize, comptime field: []const u8, index: usize) f64 {
    const values = gpa.alloc(u64, samples.len) catch return 0;
    for (values, samples) |*v, s| v.* = if (comptime std.mem.eql(u8, field, "counters")) s[stage].counters[index] else @field(s[stage], field);
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return @floatFromInt(values[values.len / 2]);
}

const Clock = struct {
    io: std.Io,
    counters: ?Counters,
    counting: *Counting,
    sampler: ?*Sampler,
    sampled: ?Stage,
    first: bool,
    began: std.Io.Timestamp = undefined,
    before: [counter_count]u64 = undefined,
    allocated: u64 = 0,
    faults: u64 = 0,

    fn start(c: *Clock, stage: Stage) void {
        if (c.sampler) |s| if (c.sampled == stage) s.enable(true);
        c.allocated = c.counting.bytes;
        c.faults = pageFaults();
        if (c.counters) |*k| c.before = k.read();
        c.began = .now(c.io, .awake);
    }

    fn stop(c: *Clock, stage: Stage, run: *[stage_count]Sample) void {
        const now: std.Io.Timestamp = .now(c.io, .awake);
        const s = &run[@backingInt(stage)];
        if (c.counters) |*k| for (&s.counters, k.read(), c.before) |*to, after, before| {
            to.* = after - before;
        };
        s.ns = @intCast(c.began.durationTo(now).nanoseconds);
        s.allocated = c.counting.bytes - c.allocated;
        s.faults = pageFaults() - c.faults;
        if (c.sampler) |p| if (c.sampled == stage) {
            p.enable(false);
            p.drain();
        };
    }
};

fn pageFaults() u64 {
    return @intCast(std.posix.getrusage(std.posix.rusage.SELF).minflt);
}

/// Bytes that arenas request from the system.
const Counting = struct {
    child: Allocator,
    bytes: u64 = 0,

    fn allocator(c: *Counting) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(p: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(p));
        c.bytes += n;
        return c.child.rawAlloc(n, al, ra);
    }
    fn resize(p: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(p));
        if (!c.child.rawResize(m, al, n, ra)) return false;
        c.bytes += n -| m.len;
        return true;
    }
    fn remap(p: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(p));
        const r = c.child.rawRemap(m, al, n, ra) orelse return null;
        c.bytes += n -| m.len;
        return r;
    }
    fn free(p: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(p));
        c.child.rawFree(m, al, ra);
    }
};

fn open(attr: *linux.perf_event_attr, cpu: i32) !linux.fd_t {
    const rc = linux.perf_event_open(attr, 0, cpu, -1, 0);
    if (linux.errno(rc) != .SUCCESS) return error.PerfEventsUnavailable;
    return @intCast(rc);
}

const Counters = struct {
    fds: [counter_count]linux.fd_t,

    fn init() !Counters {
        var c: Counters = undefined;
        const events = [_]linux.PERF.COUNT.HW{ .CPU_CYCLES, .INSTRUCTIONS, .CACHE_MISSES, .BRANCH_MISSES };
        for (&c.fds, events) |*fd, event| {
            var attr: linux.perf_event_attr = .{
                .type = .HARDWARE,
                .config = @backingInt(event),
                .flags = .{ .inherit = true, .exclude_kernel = true, .exclude_hv = true },
            };
            fd.* = try open(&attr, -1);
        }
        return c;
    }

    fn read(c: *const Counters) [counter_count]u64 {
        var values: [counter_count]u64 = @splat(0);
        for (&values, c.fds) |*v, fd| _ = linux.read(fd, std.mem.asBytes(v), 8);
        return values;
    }
};

const Sampler = struct {
    gpa: Allocator,
    rings: []Ring,
    hits: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    const pages = 128;
    const Ring = struct { fd: linux.fd_t, memory: []align(std.heap.page_size_min) u8 };

    fn init(gpa: Allocator) !Sampler {
        const rings = try gpa.alloc(Ring, try std.Thread.getCpuCount());
        for (rings, 0..) |*r, cpu| {
            var attr: linux.perf_event_attr = .{
                .type = .HARDWARE,
                .config = @backingInt(linux.PERF.COUNT.HW.CPU_CYCLES),
                .sample_period_or_freq = 100_003,
                .sample_type = linux.PERF.SAMPLE.IP,
                .flags = .{ .disabled = true, .inherit = true, .exclude_kernel = true, .exclude_hv = true },
            };
            r.fd = try open(&attr, @intCast(cpu));
            r.memory = try std.posix.mmap(null, (pages + 1) * std.heap.pageSize(), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, r.fd, 0);
        }
        return .{ .gpa = gpa, .rings = rings };
    }

    fn enable(s: *Sampler, on: bool) void {
        for (s.rings) |r| _ = linux.ioctl(r.fd, if (on) linux.PERF.EVENT_IOC.ENABLE else linux.PERF.EVENT_IOC.DISABLE, 0);
    }

    fn drain(s: *Sampler) void {
        for (s.rings) |r| {
            const meta: *linux.perf_event_mmap_page = @ptrCast(@alignCast(r.memory.ptr));
            const ring = r.memory[std.heap.pageSize()..];
            const head = @atomicLoad(u64, &meta.data_head, .acquire);
            var tail = meta.data_tail;
            while (tail < head) {
                // Records are 8 byte aligned: type u32, misc u16, size u16, then the address for samples.
                const at: usize = @intCast(tail % ring.len);
                const size = std.mem.readInt(u16, ring[at + 6 ..][0..2], .native);
                if (std.mem.readInt(u32, ring[at..][0..4], .native) == 9) {
                    const ip_at = (at + 8) % ring.len;
                    const entry = s.hits.getOrPutValue(s.gpa, std.mem.readInt(u64, ring[ip_at..][0..8], .native), 0) catch return;
                    entry.value_ptr.* += 1;
                }
                if (size == 0) break;
                tail += size;
            }
            @atomicStore(u64, &meta.data_tail, head, .release);
        }
    }

    fn print(s: *Sampler, w: *std.Io.Writer) !void {
        var it = s.hits.iterator();
        while (it.next()) |e| try w.print("{x} {d}\n", .{ e.key_ptr.*, e.value_ptr.* });
    }
};
