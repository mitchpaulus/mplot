//! The mplot command: plots described in the mplot language, drawn as png, svg or eps.
const std = @import("std");
const cli = @import("cli.zig");

/// Release builds have no handler for crashes, so they need no stack for one. It would take 256 KB per thread, which
/// are cleared when the thread starts.
pub const std_options: std.Options = .{ .signal_stack_size = if (std.debug.runtime_safety) 1 << 18 else null };

/// Everything lives until the process ends, so nothing is freed on the way out.
pub fn main(init: std.process.Init.Minimal) void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    std.process.exit(cli.run(arena.allocator(), threaded.io(), init));
}

test {
    _ = .{
        cli,
        @import("cli_output.zig"),
        @import("geom.zig"),
        @import("kernels.zig"),
        @import("rational.zig"),
        @import("script.zig"),
        @import("main_render.zig"),
        @import("lsp.zig"),
        @import("svg_test.zig"),
    };
}
