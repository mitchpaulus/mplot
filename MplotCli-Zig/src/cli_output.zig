//! Writes finished output to standard output or to a file.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const diag = @import("diag.zig");

pub fn toStdout(gpa: Allocator, io: Io, bytes: []const u8) diag.Error!void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch |err|
        return diag.fail(gpa, "Cannot write to standard output: {s}.", .{diag.reason(err)});
}

/// The file never holds part of the output: a new file is written next to it and then takes its name. What cannot be
/// replaced that way, such as links and devices, is written in place.
pub fn toFile(gpa: Allocator, io: Io, path: []const u8, bytes: []const u8) diag.Error!void {
    write(io, path, bytes) catch |err| {
        // The system reports a missing directory as a missing file.
        const why = if (err == error.FileNotFound) "its directory does not exist" else diag.reason(err);
        return diag.fail(gpa, "Cannot write '{s}': {s}.", .{ path, why });
    };
}

fn write(io: Io, path: []const u8, bytes: []const u8) !void {
    var permissions: ?Io.File.Permissions = null;
    if (Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind == .directory) return error.IsDir;
        if (stat.kind != .file or stat.nlink > 1) return overwrite(io, path, bytes);
        // Replacing a file needs no permission to write to it, so ask.
        if (builtin.os.tag != .windows) try Dir.cwd().access(io, path, .{ .write = true });
        permissions = stat.permissions;
    } else |err| if (err != error.FileNotFound) return err;

    replace(io, path, bytes, permissions) catch |err| switch (err) {
        // The directory may not allow new files, while the file itself can be written.
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return overwrite(io, path, bytes),
        else => return err,
    };
}

fn replace(io: Io, path: []const u8, bytes: []const u8, permissions: ?Io.File.Permissions) !void {
    var new = try Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = permissions orelse .default_file });
    defer new.deinit(io);
    // A new file gets less than it asks for if the umask says so. A file system without permissions refuses.
    if (permissions) |p| new.file.setPermissions(io, p) catch {};
    try new.file.writeStreamingAll(io, bytes);
    try new.replace(io);
}

fn overwrite(io: Io, path: []const u8, bytes: []const u8) !void {
    const file = try Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

test "a replaced file keeps its permissions" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/plot.png", .{&tmp.sub_path});
    for ([_]u9{ 0o666, 0o664, 0o600, 0o775 }) |mode| {
        try toFile(std.testing.allocator, io, path, "old");
        const file = try tmp.dir.openFile(io, "plot.png", .{});
        try file.setPermissions(io, .fromMode(mode));
        file.close(io);
        try toFile(std.testing.allocator, io, path, "new");
        const stat = try tmp.dir.statFile(io, "plot.png", .{});
        try std.testing.expectEqual(mode, stat.permissions.toMode() & 0o777);
        try std.testing.expectEqual(3, stat.size);
    }
}
