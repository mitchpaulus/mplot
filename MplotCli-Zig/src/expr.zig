//! Evaluation of RPN expressions (`xexp`, `yexp` and `ignore`) over whole columns.
const std = @import("std");
const spec = @import("spec.zig");
const diag = @import("diag.zig");
const kernel = @import("kernels/data.zig");
const hot = @import("kernels.zig");
const Allocator = std.mem.Allocator;

pub const Step = union(enum) {
    constant: f64,
    /// Index into the inputs given to `evaluate`.
    input: u32,
    op: spec.ExprOp,
};

/// Values worked on at a time. The stack of a usual expression then fits in the L1 cache.
const block_len = 256;

/// Checks that every operator has two values and that one value is left. `name` is the keyword for messages.
pub fn check(gpa: Allocator, name: []const u8, steps: []const Step) diag.Error!void {
    var depth: usize = 0;
    for (steps) |step| {
        if (step != .op) {
            depth += 1;
            continue;
        }
        if (depth < 2) {
            return diag.fail(
                gpa,
                "The {s} expression is not valid: '{s}' needs two values before it, but there {s}.",
                .{ name, symbol(step.op), if (depth == 1) "is only one" else "are none" },
            );
        }
        depth -= 1;
    }
    if (depth == 0) return diag.fail(gpa, "The {s} expression is empty.", .{name});
    if (depth > 1) {
        return diag.fail(
            gpa,
            "The {s} expression is not valid: it leaves {d} values instead of one, so an operator is missing.",
            .{ name, depth },
        );
    }
}

fn symbol(op: spec.ExprOp) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .lt => "<",
        .gt => ">",
        .le => "<=",
        .ge => ">=",
        .eq => "=",
        .ne => "!=",
        .@"and" => "and",
        .@"or" => "or",
    };
}

fn operation(op: spec.ExprOp) kernel.Operation {
    return switch (op) {
        inline else => |o| @field(kernel.Operation, @tagName(o)),
    };
}

/// Evaluates steps that passed `check`. Every input is at least as long as `out`.
pub fn evaluate(gpa: Allocator, steps: []const Step, inputs: []const []const f64, out: []f64) Allocator.Error!void {
    const Block = [block_len]f64;
    // Results of operators go to one block per stack position. Constants are blocks that are filled once.
    const stack = try gpa.alloc([*]const f64, steps.len);
    defer gpa.free(stack);
    const results = try gpa.alloc(Block, steps.len);
    defer gpa.free(results);
    const constants = try gpa.alloc(Block, steps.len);
    defer gpa.free(constants);
    for (steps, constants) |step, *block| if (step == .constant) @memset(block, step.constant);

    var start: usize = 0;
    while (start < out.len) : (start += block_len) {
        const len = @min(block_len, out.len - start);
        var depth: usize = 0;
        for (steps, constants) |step, *constant| switch (step) {
            .constant => {
                stack[depth] = constant;
                depth += 1;
            },
            .input => |i| {
                stack[depth] = inputs[i].ptr + start;
                depth += 1;
            },
            .op => |op| {
                depth -= 1;
                // The last result needs no copy.
                const target: [*]f64 = if (depth == 1) out.ptr + start else &results[depth - 1];
                hot.get().apply(operation(op), stack[depth - 1], stack[depth], target, len);
                stack[depth - 1] = target;
            },
        };
        if (stack[0] != out.ptr + start) @memcpy(out[start..][0..len], stack[0][0..len]);
    }
}

const testing = std.testing;

fn expectValue(expected: f64, steps: []const Step) !void {
    var x: [300]f64 = undefined;
    for (&x, 0..) |*v, i| v.* = @floatFromInt(i);
    var out: [300]f64 = undefined;
    try check(testing.allocator, "yexp", steps);
    try evaluate(testing.allocator, steps, &.{&x}, &out);
    if (std.math.isNan(expected)) return testing.expect(std.math.isNan(out[299]));
    try testing.expectEqual(expected, out[299]);
}

test "operators" {
    const x: Step = .{ .input = 0 };
    const two: Step = .{ .constant = 2 };
    const zero: Step = .{ .constant = 0 };
    try expectValue(299, &.{x});
    try expectValue(2, &.{two});
    try expectValue(149.5, &.{ x, two, .{ .op = .div } });
    try expectValue(-297, &.{ two, x, .{ .op = .sub } });
    try expectValue(std.math.nan(f64), &.{ x, zero, .{ .op = .div } });
    try expectValue(std.math.nan(f64), &.{ zero, zero, .{ .op = .div } });
    // 2 (x 2 *) + 0 x < and
    try expectValue(1, &.{ two, x, two, .{ .op = .mul }, .{ .op = .add }, zero, x, .{ .op = .lt }, .{ .op = .@"and" } });
    try expectValue(1, &.{ zero, x, .{ .op = .@"or" } });
    try expectValue(0, &.{ zero, x, .{ .op = .@"and" } });
    try expectValue(1, &.{ x, two, .{ .op = .ne } });
    try expectValue(0, &.{ x, two, .{ .op = .le } });
    try expectValue(600, &.{ two, .{ .constant = 299 }, x, .{ .op = .eq }, x, .{ .op = .add }, .{ .op = .mul } });
}

test "both operands can be the same position in the result" {
    const x: Step = .{ .input = 0 };
    // (x x +) (x x +) *
    try expectValue(598 * 598, &.{ x, x, .{ .op = .add }, x, x, .{ .op = .add }, .{ .op = .mul } });
}

test "mistakes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const x: Step = .{ .input = 0 };
    try testing.expectError(error.Reported, check(arena.allocator(), "ignore", &.{ x, .{ .op = .lt } }));
    try testing.expectEqualStrings(
        "The ignore expression is not valid: '<' needs two values before it, but there is only one.",
        diag.message(),
    );
    try testing.expectError(error.Reported, check(arena.allocator(), "ignore", &.{ x, x }));
    try testing.expectError(error.Reported, check(arena.allocator(), "ignore", &.{}));
}
