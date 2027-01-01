const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = if (optimize == .debug) null else true,
    });
    addKernelLevels(b, mod, target, optimize);
    const exe = b.addExecutable(.{ .name = "mplot", .root_module = mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run mplot").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run the unit tests and check the scripts in tests/cases");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const stages = b.createModule(.{ .root_source_file = b.path("src/stages.zig"), .target = target, .optimize = optimize, .strip = false });
    addKernelLevels(b, stages, target, optimize);
    const profile = b.addExecutable(.{ .name = "profile", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/profile.zig"),
        .target = target,
        .optimize = optimize,
        .strip = false,
        .imports = &.{.{ .name = "mplot", .module = stages }},
    }) });
    b.step("profile", "Build the profiler in zig-out/bin (Linux)").dependOn(&b.addInstallArtifact(profile, .{}).step);

    const script = b.createModule(.{ .root_source_file = b.path("src/script.zig"), .target = target, .optimize = optimize });
    const dump = b.addExecutable(.{ .name = "dump", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/dump.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "script", .module = script }},
    }) });
    const check = b.addRunArtifact(dump);
    check.addArg("--check");
    check.addDirectoryArg(b.path("tests/cases"));
    // The files in the directory can change without the build noticing.
    check.has_side_effects = true;
    test_step.dependOn(&check.step);
}

/// A build for the baseline x86-64 CPU gets the kernels for newer ones too. src/kernels.zig picks one at run time.
fn addKernelLevels(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const x86 = std.Target.x86.cpu;
    const baseline: *const std.Target.Cpu.Model = .baseline(.x86_64, target.result.os);
    if (target.result.cpu.arch != .x86_64 or target.result.cpu.model != baseline) return;
    for ([_]*const std.Target.Cpu.Model{ &x86.x86_64_v2, &x86.x86_64_v3, &x86.x86_64_v4 }) |model| {
        var query = target.query;
        query.cpu_arch = .x86_64;
        query.cpu_model = .{ .explicit = model };
        mod.addObject(b.addObject(.{
            .name = b.fmt("kernels_{s}", .{model.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/kernels_level.zig"),
                .target = b.resolveTargetQuery(query),
                .optimize = optimize,
                .strip = mod.strip,
            }),
        }));
    }
}
