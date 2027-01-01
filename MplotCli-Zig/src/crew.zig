//! Threads that help the main thread. They stay until the process ends, because starting a thread takes the caller 30
//! to 80 us and waking one takes 2.
const std = @import("std");
const builtin = @import("builtin");

const State = packed struct(u64) {
    /// Number of the job, so that a helper that wakes up late does not take a place in another one.
    job: u32,
    /// Places that no helper has taken yet.
    places: u32,
};

var state: std.atomic.Value(u64) = .init(@bitCast(State{ .job = 0, .places = 0 }));
/// The same as `State.job`. Helpers sleep on it.
var job: std.atomic.Value(u32) = .init(0);
var finished: std.atomic.Value(u32) = .init(0);
/// Written only while no helper has a place.
var work: *const fn (context: *anyopaque, place: usize) void = undefined;
var context: *anyopaque = undefined;
var wanted: u32 = 0;
/// Threads that exist.
var size: u32 = 0;

/// Has `function(shared, place)` called by up to `count` helpers, each with a place from 0 to `count - 1`. They may come
/// late or not at all, so the caller has to do its part of the work. One job at a time, from the main thread only.
/// `finish` has to follow.
pub fn start(io: std.Io, count: usize, shared: anytype, comptime function: fn (@TypeOf(shared), usize) void) void {
    if (builtin.single_threaded or count == 0) return;
    work = struct {
        fn call(p: *anyopaque, place: usize) void {
            function(@ptrCast(@alignCast(p)), place);
        }
    }.call;
    context = @ptrCast(@constCast(shared));
    wanted = @intCast(count);
    finished.store(0, .monotonic);
    const number = job.load(.monotonic) +% 1;
    state.store(@bitCast(State{ .job = number, .places = wanted }), .release);
    job.store(number, .release);
    if (size > 0) io.futexWake(u32, &job.raw, wanted);
    while (size < wanted) : (size += 1) {
        const thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, help, .{ io, number -% 1 }) catch return;
        thread.detach();
    }
}

/// Waits for the helpers that have begun. The others do not begin any more.
pub fn finish() void {
    if (wanted == 0) return;
    const now: State = @bitCast(state.load(.monotonic));
    const left: State = @bitCast(state.swap(@bitCast(State{ .job = now.job, .places = 0 }), .acquire));
    var pause: Pause = .{};
    while (finished.load(.acquire) < wanted - left.places) pause.wait();
    wanted = 0;
}

/// Helpers that exist already, which cost next to nothing to use.
pub fn awake() usize {
    return size;
}

/// Calls `function(shared, i)` once for every `i` below `count`, on this thread and up to `helpers` others.
pub fn each(io: std.Io, helpers: usize, count: usize, shared: anytype, comptime function: fn (@TypeOf(shared), usize) void) void {
    const Loop = struct {
        next: std.atomic.Value(usize) = .init(0),
        count: usize,
        shared: @TypeOf(shared),

        fn run(l: *@This()) void {
            while (true) {
                const i = l.next.fetchAdd(1, .monotonic);
                if (i >= l.count) return;
                function(l.shared, i);
            }
        }
        fn help(l: *@This(), _: usize) void {
            l.run();
        }
    };
    var loop: Loop = .{ .count = count, .shared = shared };
    start(io, @min(helpers, count -| 1), &loop, Loop.help);
    loop.run();
    finish();
}

fn help(io: std.Io, last: u32) void {
    var seen = last;
    while (true) {
        const number = job.load(.acquire);
        if (number == seen) {
            io.futexWaitUncancelable(u32, &job.raw, seen);
            continue;
        }
        seen = number;
        const place = takePlace(number) orelse continue;
        work(context, place);
        _ = finished.fetchAdd(1, .release);
    }
}

fn takePlace(number: u32) ?usize {
    var bits = state.load(.acquire);
    while (true) {
        const s: State = @bitCast(bits);
        if (s.job != number or s.places == 0) return null;
        const next: State = .{ .job = s.job, .places = s.places - 1 };
        bits = state.cmpxchgWeak(bits, @bitCast(next), .acquire, .acquire) orelse return s.places - 1;
    }
}

/// For new memory that several threads will write to. Threads that write to one huge page for the first time at the same
/// moment would each clear all of it.
pub fn useSmallPages(memory: []u8) void {
    if (builtin.os.tag != .linux) return;
    const page = std.heap.pageSize();
    const from = std.mem.alignForward(usize, @intFromPtr(memory.ptr), page);
    const to = std.mem.alignBackward(usize, @intFromPtr(memory.ptr) + memory.len, page);
    if (to > from) std.posix.madvise(@ptrFromInt(from), to - from, std.posix.MADV.NOHUGEPAGE) catch {};
}

/// For waits that are far shorter than a trip through the scheduler, unless the machine is busy.
pub const Pause = struct {
    spins: u32 = 0,

    pub fn wait(w: *Pause) void {
        if (w.spins < 200) {
            w.spins += 1;
            std.atomic.spinLoopHint();
        } else std.Thread.yield() catch {};
    }
};

test "every job is done by helpers with places of their own" {
    const Sum = struct {
        next: std.atomic.Value(u32) = .init(0),
        total: std.atomic.Value(u32) = .init(0),
        places: [5]std.atomic.Value(u32) = @splat(.init(0)),

        fn add(s: *@This()) void {
            while (true) {
                const n = s.next.fetchAdd(1, .monotonic);
                if (n >= 100) return;
                _ = s.total.fetchAdd(n, .monotonic);
            }
        }
        fn helpAdd(s: *@This(), place: usize) void {
            _ = s.places[place].fetchAdd(1, .monotonic);
            s.add();
        }
    };
    for (0..500) |round| {
        var sum: Sum = .{};
        start(std.testing.io, round % 6, &sum, Sum.helpAdd);
        sum.add();
        finish();
        try std.testing.expectEqual(4950, sum.total.raw);
        for (sum.places) |p| try std.testing.expect(p.raw <= 1);
    }
}
