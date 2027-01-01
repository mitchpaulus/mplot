//! Axes: the range an axis covers, where its tics fall and how they are labeled.
//! The tic step is the finest one whose measured labels fit the length of the axis.
const std = @import("std");
const spec = @import("spec.zig");
const diag = @import("diag.zig");
const text = @import("text.zig");
const number_format = @import("number_format.zig");
const time_format = @import("time_format.zig");
const Rational = @import("rational.zig").Rational;
const Type = @import("layout_text.zig").Type;
const Allocator = std.mem.Allocator;

pub const Side = enum {
    bottom,
    left,
    top,
    right,

    pub fn horizontal(s: Side) bool {
        return s == .bottom or s == .top;
    }
};

/// Smallest and largest data value, both finite.
pub const Span = struct { lo: f64, hi: f64 };

pub const Input = struct {
    side: Side,
    time: bool,
    /// What the script says about this axis.
    axis: *const spec.Axis,
    /// Bounds the script fixes. `lo` is at the left or bottom end, so a larger `lo` reverses the axis.
    fixed_lo: ?f64 = null,
    fixed_hi: ?f64 = null,
    data: ?Span = null,
    /// Extend automatic bounds to the next tic.
    extend: bool = true,
    /// Place tics when the script does not say where. Otherwise only the script's own tics are made.
    auto_tics: bool = true,
    format: ?[]const u8 = null,
    time_format: ?*const time_format.Format = null,
    /// What the format of the times in the data says about the date. What it leaves out is not shown.
    dates: time_format.Dates = .{},
    /// For messages: "x", "y2".
    name: []const u8,
};

pub const Tic = struct {
    value: f64,
    label: ?text.Layout = null,
    /// Second label line: the date a time belongs to, where that changes.
    context: ?text.Layout = null,
};

pub const Axis = struct {
    lo: f64,
    hi: f64,
    tics: []Tic = &.{},
    /// Labels read upwards.
    rotated: bool = false,
    /// What the labels of a time axis show, unless the script sets it. Decides on the second label line.
    detail: ?Detail = null,

    /// Position along the axis, 0 at `lo` and 1 at `hi`.
    pub fn fraction(a: Axis, v: f64) f64 {
        return (v - a.lo) / (a.hi - a.lo);
    }

    pub fn contains(a: Axis, v: f64) bool {
        const slack = @abs(a.hi - a.lo) * 1e-9;
        return v >= @min(a.lo, a.hi) - slack and v <= @max(a.lo, a.hi) + slack;
    }
};

/// Data beyond this is off every axis, which keeps differences and steps finite.
const huge = 1e300;
/// Ranges narrower than this cannot be scaled.
const tiny = 1e-280;
/// A range this narrow relative to its position has no distinct tics.
const narrow = 1e-12;
const max_explicit_tics = 5000;

const Bounds = struct {
    lo: f64,
    hi: f64,
    auto_lo: bool,
    auto_hi: bool,
    reversed: bool,

    fn result(b: Bounds) Axis {
        return if (b.reversed) .{ .lo = b.hi, .hi = b.lo } else .{ .lo = b.lo, .hi = b.hi };
    }
};

/// Range and tics for an axis of `length` pixels.
pub fn solve(t: *const Type, in: Input, length: f32) diag.Error!Axis {
    const b = bounds(in);
    const step_given = if (in.axis.tic_step) |s| s.num != 0 else false;
    var axis = if (step_given)
        try explicitTics(t, in, b, length)
    else if (!in.auto_tics or (in.time and in.data == null and b.auto_lo and b.auto_hi))
        b.result()
    else if (in.time)
        try timeTics(t, in, b, length)
    else
        try numberTics(t, in, b, length);
    try addExtraTics(t, in, &axis, length);
    return axis;
}

fn bounds(in: Input) Bounds {
    const limit: f64 = if (in.time) max_time else huge;
    var lo = clampTo(in.fixed_lo orelse if (in.data) |d| d.lo else 0, limit);
    var hi = clampTo(in.fixed_hi orelse if (in.data) |d| d.hi else if (in.time) 86400 else 1, limit);
    const auto_lo = in.fixed_lo == null;
    const auto_hi = in.fixed_hi == null;
    const reversed = !auto_lo and !auto_hi and lo > hi;
    if (reversed) std.mem.swap(f64, &lo, &hi);

    const size = @max(@abs(lo), @abs(hi));
    if (!(hi - lo > @max(tiny, size * narrow))) {
        // One value, or data entirely beyond the one fixed end.
        const pad: f64 = if (in.time) 43200 else if (size > tiny) size * 0.1 else 1;
        if (auto_lo and !auto_hi) {
            lo = hi - pad;
        } else if (auto_hi and !auto_lo) {
            hi = lo + pad;
        } else {
            lo -= pad;
            hi += pad;
        }
    }
    return .{ .lo = lo, .hi = hi, .auto_lo = auto_lo, .auto_hi = auto_hi, .reversed = reversed };
}

fn clampTo(v: f64, limit: f64) f64 {
    return @min(limit, @max(-limit, v)) + 0.0;
}

/// Nearest whole number at or below `q`, treating a value within rounding error of a whole number as equal to it.
fn floorNear(q: f64) f64 {
    const r = @round(q);
    return if (@abs(q - r) <= nearness(q)) r else @floor(q);
}

fn ceilNear(q: f64) f64 {
    const r = @round(q);
    return if (@abs(q - r) <= nearness(q)) r else @ceil(q);
}

fn nearness(q: f64) f64 {
    return @max(1e-9, @abs(q) * 1e-15);
}

// Spacing and fit

/// Most intervals worth having. Long axes get more, with room around every label.
fn maxIntervals(t: *const Type, in: Input, length: f32) f64 {
    const per: f32 = if (in.side.horizontal()) 4.6 else 3.7;
    return @min(40, @max(8, length / (per * t.em)));
}

/// Distance from a label's center to its edge along the axis.
fn halfExtent(l: text.Layout, side: Side, rotated: bool) f32 {
    if (side.horizontal() and !rotated) return l.width / 2;
    return l.line_height * @as(f32, @floatFromInt(@max(l.lines, 1))) / 2;
}

/// Free space wanted between neighboring labels.
fn labelGap(t: *const Type, side: Side, rotated: bool, airy: bool) f32 {
    if (side.horizontal() and !rotated) return t.em * @as(f32, if (airy) 1.1 else 0.45);
    return t.em * @as(f32, if (airy) 0.55 else -0.1);
}

const Row = enum { label, context };

fn labelsFit(t: *const Type, axis: *const Axis, side: Side, length: f32, row: Row, first: usize, every: usize, airy: bool) bool {
    const gap = labelGap(t, side, axis.rotated, airy);
    var previous: ?f32 = null;
    var i = first;
    while (i < axis.tics.len) : (i += every) {
        const tic = axis.tics[i];
        const l = (if (row == .label) tic.label else tic.context) orelse continue;
        const half = halfExtent(l, side, axis.rotated);
        if (half == 0) continue;
        // Tics run in increasing value, so on a reversed axis positions are mirrored.
        const f = axis.fraction(tic.value);
        const at = @as(f32, @floatCast(if (axis.lo > axis.hi) 1 - f else f)) * length;
        if (previous) |p| if (at - half < p + gap) return false;
        previous = at + half;
    }
    return true;
}

/// Keeps every nth label so that the remaining ones do not touch. With a `step`, n is 1, 2, 5, 10 and so on,
/// and the labels kept are whole multiples of n steps.
fn thinLabels(t: *const Type, axis: *Axis, side: Side, length: f32, step: ?f64) void {
    const count = axis.tics.len;
    var every: usize = 1;
    var first: usize = 0;
    while (every < count) {
        first = if (step) |s| firstMultiple(axis.tics[0].value / s, every) else 0;
        if (labelsFit(t, axis, side, length, .label, first, every, false)) break;
        every = if (step == null) every + 1 else if (leadingDigit(every) == 2) every / 2 * 5 else every * 2;
    }
    if (every == 1) return;
    for (axis.tics, 0..) |*tic, i| if (i < first or (i - first) % every != 0) {
        tic.label = null;
    };
}

/// As `thinLabels` for times. Prefers round distances, and leaves out more labels if their dates need the room.
fn thinTimes(t: *const Type, in: Input, axis: *Axis, length: f32, step: f64) diag.Error!void {
    const count = axis.tics.len;
    if (count == 0) return;
    const labels = try t.gpa.alloc(?text.Layout, count);
    for (labels, axis.tics) |*l, tic| l.* = tic.label;
    for ([_]bool{ true, false }) |round| for (1..count) |every| {
        const distance = step * @as(f64, @floatFromInt(every));
        if (round and every > 1 and !isRoundTime(distance)) continue;
        const first = if (round and distance <= day) firstMultiple(axis.tics[0].value / step, every) else 0;
        for (axis.tics, labels, 0..) |*tic, l, i| tic.label = if (i >= first and (i - first) % every == 0) l else null;
        if (!labelsFit(t, axis, in.side, length, .label, 0, 1, false)) continue;
        if (try addContexts(t, in, axis, length)) return;
    };
    for (axis.tics[1..]) |*tic| tic.label = null;
    axis.tics[0].label = labels[0];
    _ = try addContexts(t, in, axis, length);
}

/// Whether this is a part of a minute, of an hour in whole minutes or of a day in whole hours, or whole days.
fn isRoundTime(seconds: f64) bool {
    const units = [_]f64{ 60, 3600, day };
    for (units, [_]f64{ 0, 60, 3600 }) |unit, smaller| {
        if (seconds <= unit * (1 + 1e-9)) return isWhole(unit / seconds) and (smaller == 0 or isWhole(seconds / smaller));
    }
    return isWhole(seconds / day);
}

fn isWhole(q: f64) bool {
    return @abs(q - @round(q)) <= nearness(q);
}

fn leadingDigit(n: usize) usize {
    var d = n;
    while (d >= 10) d /= 10;
    return d;
}

/// How many steps after `k` the next multiple of `every` comes. Zero if `k` is not a whole number.
fn firstMultiple(k: f64, every: usize) usize {
    if (@abs(k) > 1e15 or @abs(k - @round(k)) > 1e-6) return 0;
    return std.math.lossyCast(usize, @mod(-@round(k), @as(f64, @floatFromInt(every))));
}

fn alignment(side: Side) text.Align {
    return switch (side) {
        .bottom, .top => .center,
        .left => .right,
        .right => .left,
    };
}

// Numbers

const Step = struct {
    /// 1, 2 or 5.
    mantissa: f64,
    exponent: i32,

    /// The value of `k` steps, rounded once.
    fn at(s: Step, k: f64) f64 {
        const m = k * s.mantissa;
        return (if (s.exponent < 0) m / pow10(-s.exponent) else m * pow10(s.exponent)) + 0.0;
    }
    fn next(s: Step) Step {
        if (s.mantissa == 1) return .{ .mantissa = 2, .exponent = s.exponent };
        if (s.mantissa == 2) return .{ .mantissa = 5, .exponent = s.exponent };
        return .{ .mantissa = 1, .exponent = s.exponent + 1 };
    }
};

fn pow10(e: i32) f64 {
    const exact = [_]f64{
        1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
        1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
    };
    if (e >= 0 and e < exact.len) return exact[@intCast(e)];
    var buffer: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buffer, "1e{d}", .{e}) catch return 1;
    return std.fmt.parseFloat(f64, s) catch 1;
}

fn numberTics(t: *const Type, in: Input, b: Bounds, length: f32) diag.Error!Axis {
    const most = maxIntervals(t, in, length);
    const span = b.hi - b.lo;
    const exponent = @floor(@log10(span / most));
    var step: Step = .{ .mantissa = 1, .exponent = std.math.lossyCast(i32, std.math.clamp(exponent, -300, 300)) };
    var best: ?Axis = null;
    // Every third step is ten times coarser, so this covers all useful steps.
    for (0..9) |_| {
        defer step = step.next();
        const size = step.at(1);
        var axis: Axis = .{ .lo = b.lo, .hi = b.hi };
        var k0 = ceilNear(b.lo / size);
        var k1 = floorNear(b.hi / size);
        if (in.extend and b.auto_lo) {
            k0 = floorNear(b.lo / size);
            axis.lo = @min(step.at(k0), b.lo);
        }
        if (in.extend and b.auto_hi) {
            k1 = ceilNear(b.hi / size);
            axis.hi = @max(step.at(k1), b.hi);
        }
        if ((axis.hi - axis.lo) / size > most * (1 + 1e-9)) continue;
        const count = std.math.lossyCast(usize, k1 - k0 + 1);
        // Coarser steps only have fewer tics. One finer step with two or more beats them.
        if (best != null and (count < 2 or size > span)) break;
        if (b.reversed) std.mem.swap(f64, &axis.lo, &axis.hi);
        axis.tics = try t.gpa.alloc(Tic, count);
        for (axis.tics, 0..) |*tic, i| {
            const value = step.at(k0 + @as(f64, @floatFromInt(i)));
            tic.* = .{ .value = value, .label = try numberLabel(t, in, value, size) };
        }
        if (labelsFit(t, &axis, in.side, length, .label, 0, 1, true)) return axis;
        if (best == null or count >= 2) best = axis;
    }
    var axis = best orelse return b.result();
    thinLabels(t, &axis, in.side, length, null);
    return axis;
}

fn numberLabel(t: *const Type, in: Input, value: f64, step: f64) diag.Error!text.Layout {
    var out: std.Io.Writer.Allocating = .init(t.gpa);
    number_format.formatNumber(&out.writer, in.format, value, step) catch return error.OutOfMemory;
    return t.line(out.written(), alignment(in.side), in.format != null);
}

// Tics the script places

fn wide(r: Rational) f128 {
    return @as(f128, @floatFromInt(r.num)) / @as(f128, @floatFromInt(r.den));
}

fn explicitTics(t: *const Type, in: Input, b: Bounds, length: f32) diag.Error!Axis {
    const given = in.axis;
    // Worked out at higher precision, so that decimal steps give the same numbers the script would write.
    const step = @abs(wide(given.tic_step.?));
    const size: f64 = @floatCast(step);
    var first: ?Rational = given.tic_min;
    var last: ?Rational = given.tic_max;
    if (first != null and last != null and wide(first.?) > wide(last.?)) std.mem.swap(?Rational, &first, &last);
    const origin: f128 = if (first orelse last) |r| wide(r) else 0;

    const Grid = struct {
        origin: f128,
        step: f128,
        fn at(g: @This(), k: f64) f64 {
            return @as(f64, @floatCast(g.origin + g.step * @as(f128, k))) + 0.0;
        }
        fn steps(g: @This(), v: f64) f64 {
            return @floatCast((@as(f128, v) - g.origin) / g.step);
        }
    };
    const grid: Grid = .{ .origin = origin, .step = step };
    var lo = b.lo;
    var hi = b.hi;
    if (in.extend) {
        // Not finite when there are more steps than a number can count.
        const below = grid.at(floorNear(grid.steps(lo)));
        const above = grid.at(ceilNear(grid.steps(hi)));
        if (b.auto_lo and std.math.isFinite(below)) lo = @min(lo, below);
        if (b.auto_hi and std.math.isFinite(above)) hi = @max(hi, above);
    }
    var axis: Axis = if (b.reversed) .{ .lo = hi, .hi = lo } else .{ .lo = lo, .hi = hi };

    var k0 = ceilNear(grid.steps(lo));
    var k1 = floorNear(grid.steps(hi));
    if (first) |r| k0 = @max(k0, ceilNear(grid.steps(r.toFloat())));
    if (last) |r| k1 = @min(k1, floorNear(grid.steps(r.toFloat())));
    if (!(k1 >= k0)) return axis;
    if (k1 - k0 + 1 > max_explicit_tics) {
        return diag.fail(t.gpa, "The {s} tics have a step of {d}, which makes {d} tics between {d} and {d}. At most {d} are drawn.", .{
            in.name, size, k1 - k0 + 1, lo, hi, max_explicit_tics,
        });
    }
    var tics: std.ArrayList(Tic) = .empty;
    // Counts the tics before the first one that is visible.
    var hidden = std.math.lossyCast(usize, k0);
    for (0..std.math.lossyCast(usize, k1 - k0 + 1)) |i| {
        // With steps far longer or shorter than the axis, rounding can put the first or last tic outside.
        const value = grid.at(k0 + @as(f64, @floatFromInt(i)));
        if (axis.contains(value)) try tics.append(t.gpa, .{ .value = value }) else if (tics.items.len == 0) hidden +|= 1;
    }
    axis.tics = tics.items;

    // Listed labels belong to the tics counted from the first one the script asks for, visible or not.
    const listed = !given.tic_labels.use_default and given.tic_min != null and given.tic_max != null;
    for (axis.tics, 0..) |*tic, i| {
        if (listed) {
            const label = given.tic_labels.at(hidden +| i) catch continue;
            tic.label = try t.line(label, alignment(in.side), true);
        } else if (!in.time) {
            tic.label = try numberLabel(t, in, tic.value, size);
        }
    }
    if (in.time and !listed) {
        try addTimeLabels(t, in, &axis, detailOf(size), size);
        try thinTimes(t, in, &axis, length, size);
        return axis;
    }
    if (listed and in.side.horizontal() and !labelsFit(t, &axis, in.side, length, .label, 0, 1, false)) {
        // Names say more upright than left out.
        axis.rotated = true;
        for (axis.tics, 0..) |*tic, i| {
            if (tic.label == null) continue;
            const label = given.tic_labels.at(hidden +| i) catch continue;
            tic.label = try t.line(label, if (in.side == .bottom) .right else .left, true);
        }
    }
    thinLabels(t, &axis, in.side, length, if (listed) null else size);
    return axis;
}

/// Adds the tics that the script lists one by one. Their labels win over the labels they would touch.
fn addExtraTics(t: *const Type, in: Input, axis: *Axis, length: f32) diag.Error!void {
    const extra = in.axis.extra_tics.items;
    if (extra.len == 0) return;
    var all: std.ArrayList(Tic) = try .initCapacity(t.gpa, axis.tics.len + extra.len);
    all.appendSliceAssumeCapacity(axis.tics);
    const regular = all.items.len;
    for (extra) |e| {
        const value = e.at.toFloat();
        if (!axis.contains(value)) continue;
        var tic: Tic = .{ .value = value };
        if (e.label) |s| {
            const upright: text.Align = if (in.side == .bottom) .right else .left;
            tic.label = try t.line(std.mem.trim(u8, s, " \t\r\n"), if (axis.rotated) upright else alignment(in.side), true);
        }
        all.appendAssumeCapacity(tic);
    }
    axis.tics = all.items[0..regular];
    // A date that moves to the next label can touch an added one there. Each time there is a label less.
    while (removeTouched(t, in.side, axis, all.items[regular..], length)) try moveContexts(t, in, axis, length);
    axis.tics = all.items;
}

/// Takes the labels away that touch an added one. Returns whether one of them had a second line.
fn removeTouched(t: *const Type, side: Side, axis: *Axis, added: []const Tic, length: f32) bool {
    const gap = labelGap(t, side, axis.rotated, false);
    const slack = @abs(axis.hi - axis.lo) * 1e-9;
    var lost_context = false;
    for (added) |new| {
        const mine = new.label orelse continue;
        const at: f32 = @floatCast(axis.fraction(new.value) * length);
        for (axis.tics) |*old| {
            const theirs = old.label orelse continue;
            var half = halfExtent(theirs, side, axis.rotated);
            // The second line of a label is next to those of the others.
            if (mine.lines > 1) if (old.context) |c| {
                half = @max(half, halfExtent(c, side, axis.rotated));
            };
            const same = @abs(old.value - new.value) <= slack;
            const distance = @abs(@as(f32, @floatCast(axis.fraction(old.value) * length)) - at);
            if (!same and distance >= halfExtent(mine, side, axis.rotated) + half + gap) continue;
            old.label = null;
            lost_context = lost_context or old.context != null;
            old.context = null;
        }
    }
    return lost_context;
}

// Time

/// Years 1 to 9999 and some room, in seconds from 1970.
const max_time = 3.0e11;
const day = 86400;

const Detail = enum { year, month, day, minute, second, fraction };

const TimeStep = struct { unit: enum { seconds, months }, count: i64 };

const time_steps = blk: {
    const s = [_]i64{
        1,       2,        5,        10,       15,        30,
        60,      2 * 60,   5 * 60,   10 * 60,  15 * 60,   30 * 60,
        3600,    2 * 3600, 3 * 3600, 6 * 3600, 12 * 3600, day,
        2 * day, 7 * day,  14 * day,
    };
    const m = [_]i64{ 1, 2, 3, 6, 12, 24, 60, 120, 240, 600, 1200, 2400, 6000, 12000, 24000, 60000, 120000 };
    var all: [s.len + m.len]TimeStep = undefined;
    for (s, 0..) |n, i| all[i] = .{ .unit = .seconds, .count = n };
    for (m, 0..) |n, i| all[s.len + i] = .{ .unit = .months, .count = n };
    break :blk all;
};

fn detailOf(step: f64) Detail {
    if (@mod(step, 1) != 0) return .fraction;
    if (@mod(step, 60) != 0) return .second;
    if (@mod(step, day) != 0) return .minute;
    return .day;
}

fn timeTics(t: *const Type, in: Input, b: Bounds, length: f32) diag.Error!Axis {
    const most = maxIntervals(t, in, length);
    const span = b.hi - b.lo;
    var best: ?Axis = null;
    var best_step: f64 = undefined;
    if (span < most) {
        // Parts of a second.
        var step: Step = .{ .mantissa = 1, .exponent = std.math.lossyCast(i32, std.math.clamp(@floor(@log10(span / most)), -6, 0)) };
        while (step.exponent < 0) : (step = step.next()) {
            const size = step.at(1);
            if (span / size > most) continue;
            const k0 = ceilNear(b.lo / size);
            const count = std.math.lossyCast(usize, floorNear(b.hi / size) - k0 + 1);
            const values = try t.gpa.alloc(f64, count);
            for (values, 0..) |*v, i| v.* = step.at(k0 + @as(f64, @floatFromInt(i)));
            if (try timeCandidate(t, in, b, length, values, .fraction, size, &best, &best_step)) |axis| return axis;
        }
    }
    for (time_steps) |step| {
        const seconds: f64 = @floatFromInt(step.count * @as(i64, if (step.unit == .months) 30 * day else 1));
        // A year reads best with all of its months, whose names are short.
        const limit = if (step.unit == .months) @max(most, 12) else most;
        if (span / seconds > limit + 1) continue;
        const values = try timeValues(t.gpa, step, b.lo, b.hi);
        if (best != null and values.len < 2) break;
        const detail: Detail = if (step.unit == .seconds) detailOf(seconds) else if (@rem(step.count, 12) == 0) .year else .month;
        if (try timeCandidate(t, in, b, length, values, detail, seconds, &best, &best_step)) |axis| return axis;
    }
    var axis = best orelse return b.result();
    try thinTimes(t, in, &axis, length, best_step);
    return axis;
}

/// Labels tics at the given times. Null if they do not fit, in which case `best` keeps the coarsest such axis with
/// two tics or more.
fn timeCandidate(t: *const Type, in: Input, b: Bounds, length: f32, values: []const f64, detail: Detail, step: f64, best: *?Axis, best_step: *f64) diag.Error!?Axis {
    var axis = b.result();
    axis.tics = try t.gpa.alloc(Tic, values.len);
    for (axis.tics, values) |*tic, v| tic.* = .{ .value = v };
    try addTimeLabels(t, in, &axis, detail, step);
    if (labelsFit(t, &axis, in.side, length, .label, 0, 1, true) and try addContexts(t, in, &axis, length)) return axis;
    if (best.* == null or values.len >= 2) {
        best.* = axis;
        best_step.* = step;
    }
    return null;
}

/// Times in `[lo, hi]` on whole multiples of the step: weeks start on Monday, months on the first.
fn timeValues(gpa: Allocator, step: TimeStep, lo: f64, hi: f64) Allocator.Error![]f64 {
    var out: std.ArrayList(f64) = .empty;
    switch (step.unit) {
        .seconds => {
            const size: f64 = @floatFromInt(step.count);
            // 1970-01-05 was a Monday.
            const origin: f64 = if (@rem(step.count, 7 * day) == 0) 4 * day else 0;
            var v = @ceil((lo - origin) / size) * size + origin;
            while (v <= hi and out.items.len < 1000) : (v += size) try out.append(gpa, v);
        },
        .months => {
            const from = civil(@intFromFloat(@floor(lo / day)));
            var month = @divFloor(from.year * 12 + from.month - 1, step.count) * step.count;
            for (0..1000) |_| {
                const v: f64 = @floatFromInt(daysFrom(@divFloor(month, 12), @mod(month, 12) + 1, 1) * day);
                if (v > hi) break;
                if (v >= lo) try out.append(gpa, v);
                month += step.count;
            }
        },
    }
    return out.items;
}

fn timeLabel(t: *const Type, in: Input, f: *const time_format.Format, value: f64) diag.Error!text.Layout {
    var out: std.Io.Writer.Allocating = .init(t.gpa);
    time_format.formatTime(f, value, &out.writer) catch return error.OutOfMemory;
    return t.line(out.written(), alignment(in.side), true);
}

const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn addTimeLabels(t: *const Type, in: Input, axis: *Axis, detail: Detail, step: f64) diag.Error!void {
    if (in.time_format) |f| {
        for (axis.tics) |*tic| tic.label = try timeLabel(t, in, f, tic.value);
        return;
    }
    axis.detail = detail;
    for (axis.tics) |*tic| {
        var buffer: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        writeTime(&w, tic.value, detail, step) catch continue;
        tic.label = try t.line(w.buffered(), alignment(in.side), false);
    }
}

fn writeTime(w: *std.Io.Writer, value: f64, detail: Detail, step: f64) std.Io.Writer.Error!void {
    var whole: i64 = @intFromFloat(@floor(value));
    var millionths: u64 = 0;
    if (detail == .fraction) {
        millionths = std.math.lossyCast(u64, @round((value - @floor(value)) * 1e6));
        if (millionths >= 1_000_000) {
            millionths = 0;
            whole += 1;
        }
    }
    const date = civil(@divFloor(whole, day));
    const second: u64 = @intCast(@mod(whole, day));
    switch (detail) {
        .year => try w.print("{d}", .{date.year}),
        .month => try w.writeAll(month_names[@intCast(date.month - 1)]),
        .day => try w.print("{s} {d}", .{ month_names[@intCast(date.month - 1)], date.day }),
        .minute => try w.print("{d:0>2}:{d:0>2}", .{ second / 3600, second / 60 % 60 }),
        .second, .fraction => try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ second / 3600, second / 60 % 60, second % 60 }),
    }
    if (detail == .fraction) {
        var digits: [6]u8 = undefined;
        _ = std.fmt.bufPrint(&digits, "{d:0>6}", .{millionths}) catch return;
        const places = std.math.clamp(@ceil(-@log10(step) - 1e-9), 1, 6);
        try w.print(".{s}", .{digits[0..@intFromFloat(places)]});
    }
}

/// The second line for a label at this time, and what it has in common with others that need it only once.
const Context = struct {
    key: i64,
    layout: text.Layout,

    /// Null if the labels say enough, or the data does not say more.
    fn of(t: *const Type, in: Input, axis: *const Axis, value: f64) diag.Error!?Context {
        const detail = axis.detail orelse return null;
        if (detail == .year) return null;
        // Times without a date are all on the first day of 1970, and dates without a year in that year.
        const from = @min(axis.lo, axis.hi);
        const to = @max(axis.lo, axis.hi);
        const day_known = in.dates.day or from < 0 or to > day;
        const year_known = in.dates.year or from < 0 or to > 365 * day;
        const yearly = detail == .month or detail == .day;
        if (!(if (yearly) year_known else day_known)) return null;
        const days: i64 = @intFromFloat(@floor(value / day));
        const date = civil(days);
        var buffer: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        (if (yearly)
            w.print("{d}", .{date.year})
        else if (year_known)
            writeDate(&w, date)
        else
            w.print("{s} {d}", .{ month_names[@intCast(date.month - 1)], date.day })) catch return null;
        return .{ .key = if (yearly) date.year else days, .layout = try t.line(w.buffered(), alignment(in.side), false) };
    }
};

/// Adds the year, or for times of day the date, under the first label and wherever it changes.
/// Returns whether all of them fit. If only the first one is in the way, it is left out.
fn addContexts(t: *const Type, in: Input, axis: *Axis, length: f32) diag.Error!bool {
    var last: ?i64 = null;
    var first: ?*Tic = null;
    for (axis.tics) |*tic| {
        tic.context = null;
        if (tic.label == null) continue;
        const context = try Context.of(t, in, axis, tic.value) orelse continue;
        if (last != null and last.? == context.key) continue;
        last = context.key;
        tic.context = context.layout;
        if (first == null) first = tic;
    }
    if (labelsFit(t, axis, in.side, length, .context, 0, 1, false)) return true;
    first.?.context = null;
    return labelsFit(t, axis, in.side, length, .context, 0, 1, false);
}

/// Adds the second lines again after labels were taken away. A label whose own does not fit is left out, since it
/// would seem to belong to the one before.
fn moveContexts(t: *const Type, in: Input, axis: *Axis, length: f32) diag.Error!void {
    if (try addContexts(t, in, axis, length)) return;
    const gap = labelGap(t, in.side, axis.rotated, false);
    var last: ?i64 = null;
    // Distance from the start of the axis where the line before ends.
    var end: f32 = -std.math.inf(f32);
    for (axis.tics) |*tic| {
        tic.context = null;
        if (tic.label == null) continue;
        const context = try Context.of(t, in, axis, tic.value) orelse continue;
        if (last != null and last.? == context.key) continue;
        const f = axis.fraction(tic.value);
        const at = @as(f32, @floatCast(if (axis.lo > axis.hi) 1 - f else f)) * length;
        const half = halfExtent(context.layout, in.side, axis.rotated);
        if (at - half < end + gap) {
            tic.label = null;
            continue;
        }
        tic.context = context.layout;
        last = context.key;
        end = at + half;
    }
}

fn writeDate(w: *std.Io.Writer, d: Date) std.Io.Writer.Error!void {
    if (d.year < 0) try w.writeByte('-');
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @abs(d.year), @abs(d.month), @abs(d.day) });
}

const Date = struct { year: i64, month: i64, day: i64 };

/// Gregorian date of a day counted from 1970-01-01. Works in years that start in March, which puts
/// the leap day last.
fn civil(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0),
        .month = month,
        .day = doy - @divTrunc(153 * mp + 2, 5) + 1,
    };
}

fn daysFrom(year: i64, month: i64, day_of_month: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = if (month > 2) month - 3 else month + 9;
    const doy = @divTrunc(153 * mp + 2, 5) + day_of_month - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

// Tests

const testing = std.testing;
const testFont = @import("layout_text.zig").testFont;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    type: Type,
    axis: spec.Axis = .{ .tic_labels = .init("labels", "") },

    fn init(f: *Fixture) !void {
        f.* = .{ .arena = .init(testing.allocator), .type = undefined };
        f.type = try .init(f.arena.allocator(), try testFont(f.arena.allocator()), 50);
    }
    fn input(f: *Fixture, side: Side, lo: f64, hi: f64) Input {
        return .{ .side = side, .time = false, .axis = &f.axis, .data = .{ .lo = lo, .hi = hi }, .name = "x" };
    }
};

fn expectSound(t: *const Type, in: Input, a: Axis, length: f32) !void {
    try testing.expect(std.math.isFinite(a.lo) and std.math.isFinite(a.hi) and a.lo != a.hi);
    try testing.expect(std.math.isFinite(a.hi - a.lo));
    for (a.tics) |tic| {
        try testing.expect(std.math.isFinite(tic.value));
        try testing.expect(a.contains(tic.value));
    }
    try testing.expect(labelsFit(t, &a, in.side, length, .label, 0, 1, false));
}

test "civil dates" {
    try testing.expectEqual(Date{ .year = 1970, .month = 1, .day = 1 }, civil(0));
    try testing.expectEqual(Date{ .year = 2024, .month = 2, .day = 29 }, civil(19782));
    var d: i64 = -4_000_000;
    while (d < 4_000_000) : (d += 997) {
        const c = civil(d);
        try testing.expectEqual(d, daysFrom(c.year, c.month, c.day));
    }
}

test "automatic ranges extend to round tics" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    const a = try solve(&f.type, f.input(.left, 1.3, 97), 1100);
    try testing.expectEqual(0, a.lo);
    try testing.expectEqual(100, a.hi);
    const c = try solve(&f.type, f.input(.left, 0.1, 0.7), 1100);
    try testing.expectEqual(0.1, c.lo);
    try testing.expectEqual(0.7, c.hi);
    try testing.expectEqual(0.3, c.tics[2].value);
    try testing.expectEqual(7, c.tics.len);
}

test "reversed and half fixed ranges" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    var in = f.input(.bottom, 0, 10);
    in.fixed_lo = 10;
    in.fixed_hi = 0;
    const a = try solve(&f.type, in, 2000);
    try testing.expectEqual(10, a.lo);
    try testing.expectEqual(0, a.hi);
    in.fixed_lo = 3;
    in.fixed_hi = null;
    const b = try solve(&f.type, in, 2000);
    try testing.expectEqual(3, b.lo);
    try testing.expectEqual(10, b.hi);
    in.fixed_lo = 50;
    const c = try solve(&f.type, in, 2000);
    try testing.expectEqual(50, c.lo);
    try testing.expect(c.hi > 50);
}

test "explicit steps give the decimals the script means" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    f.axis.tic_min = .fromInt(0);
    f.axis.tic_step = try .init(1, 10);
    f.axis.tic_max = .fromInt(1);
    const a = try solve(&f.type, f.input(.left, 0.02, 0.93), 2000);
    try testing.expectEqual(11, a.tics.len);
    try testing.expectEqual(0.3, a.tics[3].value);
    try testing.expectEqual(0.7, a.tics[7].value);
    f.axis.tic_step = try .init(1, 1_000_000);
    try testing.expectError(error.Reported, solve(&f.type, f.input(.left, 0, 1), 2000));
    f.axis.tic_step = .fromInt(0);
    _ = try solve(&f.type, f.input(.left, 0, 1), 2000);
}

test "labels that are left out leave round numbers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    f.axis.tic_min = .fromInt(3);
    f.axis.tic_step = .fromInt(1);
    f.axis.tic_max = .fromInt(60);
    const a = try solve(&f.type, f.input(.left, 3, 60), 900);
    try testing.expectEqual(58, a.tics.len);
    for (a.tics) |tic| try testing.expectEqual(@mod(tic.value, 5) == 0, tic.label != null);
}

test "listed labels follow the tics when the range hides some" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    f.axis.tic_min = .fromInt(1);
    f.axis.tic_step = .fromInt(1);
    f.axis.tic_max = .fromInt(4);
    for ([_][]const u8{ "A", "B", "C", "D" }) |s| try f.axis.tic_labels.add(f.arena.allocator(), s);
    var in = f.input(.bottom, 2, 3);
    in.fixed_lo = 2;
    in.fixed_hi = 3;
    const a = try solve(&f.type, in, 2000);
    try testing.expectEqual(2, a.tics.len);
    try testing.expectEqualStrings("B", a.tics[0].label.?.runs[0].text);
}

test "months and years use the calendar" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const from: f64 = @floatFromInt(daysFrom(2023, 12, 15) * day);
    const to: f64 = @floatFromInt(daysFrom(2024, 4, 1) * day);
    const v = try timeValues(arena.allocator(), .{ .unit = .months, .count = 1 }, from, to);
    try testing.expectEqual(4, v.len);
    try testing.expectEqual(Date{ .year = 2024, .month = 3, .day = 1 }, civil(@intFromFloat(v[2] / day)));
    const w = try timeValues(arena.allocator(), .{ .unit = .seconds, .count = 7 * day }, from, to);
    // 2023-12-18 was a Monday.
    try testing.expectEqual(Date{ .year = 2023, .month = 12, .day = 18 }, civil(@intFromFloat(w[0] / day)));
}

fn expectTimeLabels(a: Axis, expected: []const [2][]const u8) !void {
    errdefer for (a.tics) |tic| if (tic.label) |l| std.debug.print("{s} {s}\n", .{ textOf(l), if (tic.context) |c| textOf(c) else "-" });
    var i: usize = 0;
    for (a.tics) |tic| {
        const l = tic.label orelse continue;
        if (i == expected.len) return error.TooManyLabels;
        try testing.expectEqualStrings(expected[i][0], textOf(l));
        try testing.expectEqualStrings(expected[i][1], if (tic.context) |c| textOf(c) else "");
        i += 1;
    }
    try testing.expectEqual(expected.len, i);
}

fn textOf(l: text.Layout) []const u8 {
    return if (l.runs.len == 0) "" else l.runs[0].text;
}

test "labels of times that are left out leave round times with the right dates" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    const from = 1709164800; // 2024-02-29
    f.axis.tic_min = .fromInt(from);
    f.axis.tic_step = .fromInt(6 * 3600);
    f.axis.tic_max = .fromInt(from + 8 * day);
    var in = f.input(.bottom, from, from + 8 * day);
    in.time = true;
    in.extend = false;
    try expectTimeLabels(try solve(&f.type, in, 2400), &.{
        .{ "00:00", "2024-02-29" }, .{ "00:00", "2024-03-01" }, .{ "00:00", "2024-03-02" },
        .{ "00:00", "2024-03-03" }, .{ "00:00", "2024-03-04" }, .{ "00:00", "2024-03-05" },
        .{ "00:00", "2024-03-06" }, .{ "00:00", "2024-03-07" }, .{ "00:00", "2024-03-08" },
    });
    // No room for a date per day.
    try expectTimeLabels(try solve(&f.type, in, 1200), &.{
        .{ "00:00", "2024-02-29" }, .{ "00:00", "2024-03-02" }, .{ "00:00", "2024-03-04" }, .{ "00:00", "2024-03-06" }, .{ "00:00", "2024-03-08" },
    });
    f.axis.tic_step = .fromInt(3600);
    f.axis.tic_max = .fromInt(from + day);
    in.data = .{ .lo = from, .hi = from + day };
    try expectTimeLabels(try solve(&f.type, in, 1000), &.{
        .{ "00:00", "2024-02-29" }, .{ "04:00", "" }, .{ "08:00", "" },           .{ "12:00", "" },
        .{ "16:00", "" },           .{ "20:00", "" }, .{ "00:00", "2024-03-01" },
    });
}

test isRoundTime {
    for ([_]f64{ 0.1, 1, 15, 60, 300, 1200, 3600, 7200, 6 * 3600, day, 3 * day }) |s| try testing.expect(isRoundTime(s));
    for ([_]f64{ 7, 45, 90, 2400, 5400, 5 * 3600, 18 * 3600, 30 * 3600, 1.5 * day }) |s| try testing.expect(!isRoundTime(s));
}

test "a short time axis shows its year" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    const from: f64 = @floatFromInt(daysFrom(2158, 7, 8) * day);
    var in = f.input(.bottom, from, from + 47 * day);
    in.time = true;
    in.extend = false;
    const a = try solve(&f.type, in, 330);
    try testing.expectEqualStrings("2158", textOf(a.tics[0].context orelse return error.NoYear));
}

test "an added tic passes the year on to the next label" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    try f.axis.extra_tics.append(f.arena.allocator(), .{ .at = .fromInt(1704067200), .label = "NY" });
    var in = f.input(.bottom, 1698796800, 1715644800); // 2023-11-01 to 2024-05-14
    in.time = true;
    in.extend = false;
    try expectTimeLabels(try solve(&f.type, in, 2000), &.{
        .{ "Nov", "2023" }, .{ "Dec", "" }, .{ "Feb", "2024" }, .{ "Mar", "" }, .{ "Apr", "" }, .{ "May", "" }, .{ "NY", "" },
    });
}

test "the second line of an added label does not touch a date" {
    const from: f64 = @floatFromInt(daysFrom(2024, 2, 29) * day);
    const length = 1000;
    var minute: i64 = 10;
    while (minute < 240) : (minute += 10) {
        var f: Fixture = undefined;
        try f.init();
        defer f.arena.deinit();
        try f.axis.extra_tics.append(f.arena.allocator(), .{ .at = .fromInt(@as(i64, @intFromFloat(from)) + minute * 60), .label = "a\nb" });
        var in = f.input(.bottom, from, from + day);
        in.time = true;
        in.extend = false;
        const a = try solve(&f.type, in, length);
        const added = a.tics[a.tics.len - 1];
        for (a.tics[0 .. a.tics.len - 1]) |tic| if (tic.context) |c| {
            const distance = @abs(a.fraction(added.value) - a.fraction(tic.value)) * length;
            try testing.expect(distance >= (added.label.?.width + c.width) / 2);
        };
    }
}

test "a date that is not in the data is not shown" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    var in = f.input(.bottom, 43200, 43202);
    in.time = true;
    in.extend = false;
    try testing.expect((try solve(&f.type, in, 2000)).tics[0].context != null);
    in.dates = .{ .year = false, .day = false };
    for ((try solve(&f.type, in, 2000)).tics) |tic| try testing.expectEqual(null, tic.context);
    in.dates = .{ .year = false, .day = true };
    try testing.expectEqualStrings("Jan 1", textOf((try solve(&f.type, in, 2000)).tics[0].context.?));
    // An expression can turn times of day into dates.
    in.dates = .{ .year = false, .day = false };
    in.data = .{ .lo = 1.7e9, .hi = 1.7e9 + 2 };
    try testing.expectEqualStrings("2023-11-14", textOf((try solve(&f.type, in, 2000)).tics[0].context.?));
}

test "any range and length gives finite axes with labels that do not touch" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    const values = [_]f64{
        0,       -0.0,   1,      -1,     5e-324,  1e-310, 1e-290,       1e-100, 0.1,           0.30000000000000004,
        3.7,     99.999, 1e5,    1e9,    1e9 + 1, 1e15,   1e15 + 1,     1e22,   1.7e9,         1.7e9 + 0.25,
        1.7e308, -1e308, -1e200, 123456, 86400,   8e7,    -62135596800, 3.1e9,  1.7976931e308, 2.5e11,
    };
    for (values) |p| for (values) |q| for ([_]f32{ 1, 40, 300, 2000, 60000 }) |length| for ([_]Side{ .bottom, .right }) |side| {
        for ([_]bool{ false, true }) |time| for (0..4) |fixed| {
            var in = f.input(side, @min(p, q), @max(p, q));
            in.time = time;
            in.extend = !time;
            if (fixed & 1 != 0) in.fixed_lo = p;
            if (fixed & 2 != 0) in.fixed_hi = q;
            const a = try solve(&f.type, in, length);
            try expectSound(&f.type, in, a, length);
        };
    };
}

test "explicit tics on any range" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena.deinit();
    const numbers = [_]i64{ std.math.minInt(i64) + 1, -3, 0, 1, 7, std.math.maxInt(i64) };
    for (numbers) |a| for (numbers) |s| for (numbers) |b| for ([_]bool{ false, true }) |time| {
        f.axis.tic_min = .{ .num = a, .den = 1 };
        f.axis.tic_step = .{ .num = s, .den = 3 };
        f.axis.tic_max = .{ .num = b, .den = 7 };
        for ([_]f64{ 1, 1e300, 1e-300 }) |scale| for ([_]bool{ false, true }) |minute| {
            f.axis.tic_step.?.den = if (minute) std.math.maxInt(i64) else 3;
            var in = f.input(.bottom, -scale, 2 * scale);
            in.time = time;
            const axis = solve(&f.type, in, 1500) catch |e| {
                try testing.expectEqual(error.Reported, e);
                continue;
            };
            try expectSound(&f.type, in, axis, 1500);
        };
    };
}
