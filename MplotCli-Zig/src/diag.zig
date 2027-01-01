//! Messages meant for the user. `fail` stores an error and `warn` collects warnings. `cli.zig` prints them.
//! Only for the main thread.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{Reported} || Allocator.Error;

var stored: []const u8 = "";

pub fn fail(gpa: Allocator, comptime fmt: []const u8, args: anytype) Error {
    stored = try std.fmt.allocPrint(gpa, fmt, args);
    return error.Reported;
}

pub fn message() []const u8 {
    return stored;
}

/// Names a file error in words.
pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "not found",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.IsDir => "it is a directory",
        error.NotDir => "a part of its path is not a directory",
        error.NoSpaceLeft => "no space left",
        error.ReadOnlyFileSystem => "the file system is read-only",
        error.BrokenPipe => "the reader closed it",
        error.NameTooLong => "the name is too long",
        else => @errorName(err),
    };
}

var collected: std.ArrayList([]const u8) = .empty;

/// Adds a complete line, "Warning: ...", unless it is already there.
pub fn addWarning(gpa: Allocator, line: []const u8) Allocator.Error!void {
    for (collected.items) |known| if (std.mem.eql(u8, known, line)) return;
    try collected.append(gpa, line);
}

pub fn warn(gpa: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    try addWarning(gpa, try std.fmt.allocPrint(gpa, "Warning: " ++ fmt, args));
}

/// The warnings since the last call.
pub fn takeWarnings() []const []const u8 {
    defer collected = .empty;
    return collected.items;
}

test takeWarnings {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    _ = takeWarnings();
    try warn(gpa, "{d} of {d}", .{ 1, 2 });
    try addWarning(gpa, "Warning: 1 of 2");
    try addWarning(gpa, "Warning: other");
    const all = takeWarnings();
    try std.testing.expectEqual(2, all.len);
    try std.testing.expectEqualStrings("Warning: 1 of 2", all[0]);
    try std.testing.expectEqual(0, takeWarnings().len);
}
