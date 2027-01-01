//! Root of an object with the kernels compiled for one x86-64 level. build.zig compiles it once per level.
const builtin = @import("builtin");
const std = @import("std");
const kernels = @import("kernels.zig");

fn get() callconv(.c) *const anyopaque {
    return &kernels.own;
}

comptime {
    const name = builtin.cpu.model.name;
    @export(&get, .{ .name = "mplot_kernels_" ++ name[name.len - 2 ..], .visibility = .hidden });
}
