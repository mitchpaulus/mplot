//! The command line: options, where the script comes from and where the plots go.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const data = @import("data.zig");
const diag = @import("diag.zig");
const font = @import("font.zig");
const help = @import("cli_help.zig");
const kernels = @import("kernels.zig");
const keywords = @import("keywords.zig");
const lsp = @import("lsp.zig");
const output = @import("cli_output.zig");
const parser = @import("parser.zig");
const parser_text = @import("parser_text.zig");
const png = @import("png.zig");
const render = @import("main_render.zig");
const resolve = @import("resolve.zig");
const spec = @import("spec.zig");

pub const version = "0.3.0";

/// Runs the command and returns the exit code.
pub fn run(gpa: Allocator, io: Io, init: std.process.Init.Minimal) u8 {
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buffer);
    defer stderr.interface.flush() catch {};
    if (kernels.has_levels) kernels.select(init.environ.getAlloc(gpa, "MPLOT_CPU") catch null);
    var s: Session = .{ .gpa = gpa, .io = io, .environ = init.environ, .err = &stderr.interface };
    return s.runArguments(init.args) catch |err| {
        s.printWarnings();
        const message = switch (err) {
            error.Reported => diag.message(),
            error.OutOfMemory => "Out of memory.",
        };
        s.err.print("{s}\n", .{message}) catch {};
        return 1;
    };
}

const Action = enum { draw, dependencies, headers, show_help, show_version, serve, list_keywords };

const Options = struct {
    action: Action = .draw,
    /// Null or "-" is standard input.
    script: ?[]const u8 = null,
    string_args: std.ArrayList([]const u8) = .empty,
    font_name: ?[]const u8 = null,
    font_size: ?u32 = null,
    dpi: ?u32 = null,
    output_type: ?spec.OutputType = null,

    fn parse(gpa: Allocator, args: []const []const u8) diag.Error!Options {
        var o: Options = .{};
        if (args.len > 0) {
            if (std.mem.eql(u8, args[0], "lsp")) return .{ .action = .serve };
            if (std.mem.eql(u8, args[0], "keywords")) return .{ .action = .list_keywords };
        }
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (isOption(arg, "-h", "--help")) return .{ .action = .show_help };
            if (isOption(arg, "-V", "--version")) return .{ .action = .show_version };
            if (std.mem.eql(u8, arg, "-c")) continue;
            if (std.mem.eql(u8, arg, "-g")) {
                return diag.fail(gpa, "The option -g was removed, because mplot draws plots itself. Without it, mplot writes the image.", .{});
            }
            if (std.mem.eql(u8, arg, "-d")) {
                o.action = .dependencies;
            } else if (std.mem.eql(u8, arg, "--headers")) {
                // With both, the dependencies are listed.
                if (o.action == .draw) o.action = .headers;
            } else if (std.mem.eql(u8, arg, "-s")) {
                try o.string_args.append(gpa, try value(gpa, args, &i));
            } else if (std.mem.eql(u8, arg, "--font-name")) {
                o.font_name = try value(gpa, args, &i);
            } else if (std.mem.eql(u8, arg, "--font-size")) {
                o.font_size = try positive(gpa, args, &i);
            } else if (std.mem.eql(u8, arg, "--dpi")) {
                o.dpi = try positive(gpa, args, &i);
            } else if (std.mem.eql(u8, arg, "--output-type")) {
                o.output_type = try outputType(gpa, try value(gpa, args, &i));
            } else if (o.script == null) {
                o.script = arg;
            } else {
                try diag.warn(gpa, "only '{s}' is used, and '{s}' is ignored.", .{ o.script.?, arg });
            }
        }
        return o;
    }

    fn isOption(arg: []const u8, short: []const u8, long: []const u8) bool {
        return std.mem.eql(u8, arg, short) or std.mem.eql(u8, arg, long);
    }

    fn value(gpa: Allocator, args: []const []const u8, i: *usize) diag.Error![]const u8 {
        if (i.* + 1 == args.len) return diag.fail(gpa, "No value provided after {s}", .{args[i.*]});
        i.* += 1;
        return args[i.*];
    }

    fn positive(gpa: Allocator, args: []const []const u8, i: *usize) diag.Error!u32 {
        const option = args[i.*];
        const text = try value(gpa, args, i);
        var n: u32 = 0;
        for (text) |c| {
            const digit = std.fmt.charToDigit(c, 10) catch break;
            n = std.math.mul(u32, n, 10) catch break;
            n = std.math.add(u32, n, digit) catch break;
        } else if (n > 0 and n <= std.math.maxInt(i32)) return n;
        return diag.fail(gpa, "{s} expects a whole number greater than zero, but got '{s}'.", .{ option, text });
    }

    fn outputType(gpa: Allocator, text: []const u8) diag.Error!spec.OutputType {
        for (std.enums.values(spec.OutputType)) |t| if (std.ascii.eqlIgnoreCase(text, @tagName(t))) return t;
        return diag.fail(gpa, "Unknown output type '{s}'. Expected png, svg, or eps.", .{text});
    }
};

const Script = struct {
    text: []const u8,
    /// Null for standard input.
    path: ?[]const u8,

    fn dir(s: *const Script) ?[]const u8 {
        return std.fs.path.dirname(s.path orelse return null) orelse ".";
    }
};

/// Memory for one plot at a time.
const PlotArena = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    /// Ends the life of everything that the plot before has allocated.
    fn start(p: *PlotArena, output_type: spec.OutputType) Allocator.Error!Allocator {
        const gpa = p.arena.allocator();
        if (p.arena.queryCapacity() > 0) _ = p.arena.reset(.retain_capacity) else if (output_type == .png) try png.reserve(gpa);
        return gpa;
    }
};

const Session = struct {
    gpa: Allocator,
    io: Io,
    environ: std.process.Environ,
    err: *Io.Writer,

    fn runArguments(s: *Session, all: std.process.Args) diag.Error!u8 {
        const args = all.toSlice(s.gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return diag.fail(s.gpa, "Cannot read the command line: {t}.", .{err}),
        };
        const words = try s.gpa.alloc([]const u8, args.len -| 1);
        for (words, args[args.len - words.len ..]) |*to, from| to.* = from;
        const options: Options = try .parse(s.gpa, words);
        switch (options.action) {
            .serve => return lsp.run(s.io, version),
            .show_help => try s.print(help.text),
            .show_version => try s.print(version ++ "\n"),
            .list_keywords => {
                var w: Io.Writer.Allocating = .init(s.gpa);
                keywords.write(&w.writer) catch return error.OutOfMemory;
                try s.print(w.written());
            },
            .draw, .dependencies, .headers => {
                const script = try s.readScript(options.script);
                const plots = try s.parseScript(&script, options.string_args.items) orelse return 1;
                for (plots) |*plot| try applyOverrides(s.gpa, plot, &options);
                switch (options.action) {
                    .dependencies => try s.listDependencies(plots),
                    .headers => try s.listHeaders(plots),
                    else => try s.draw(&script, plots),
                }
            },
        }
        s.printWarnings();
        return 0;
    }

    fn print(s: *Session, bytes: []const u8) diag.Error!void {
        try output.toStdout(s.gpa, s.io, bytes);
    }

    fn printWarnings(s: *Session) void {
        for (diag.takeWarnings()) |line| s.err.print("{s}\n", .{line}) catch {};
    }

    fn isTerminal(s: *Session, file: Io.File) bool {
        return file.isTty(s.io) catch false;
    }

    // Input

    fn readScript(s: *Session, name: ?[]const u8) diag.Error!Script {
        if (name == null and s.isTerminal(.stdin())) return diag.fail(s.gpa, "No files found.", .{});
        const path = if (name) |n| (if (std.mem.eql(u8, n, "-")) null else n) else null;
        const bytes = if (path) |p| try s.readFile(p) else bytes: {
            var reader = Io.File.stdin().readerStreaming(s.io, &.{});
            break :bytes reader.interface.allocRemaining(s.gpa, .unlimited) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return diag.fail(s.gpa, "Cannot read the script from standard input: {s}.", .{diag.reason(reader.err orelse err)}),
            };
        };
        const text = parser_text.decode(s.gpa, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidText => return diag.fail(s.gpa, "{s} is not valid UTF-8 text.", .{
                if (path) |p| try std.fmt.allocPrint(s.gpa, "The file '{s}'", .{p}) else "The script from standard input",
            }),
        };
        return .{ .text = text, .path = path };
    }

    fn readFile(s: *Session, path: []const u8) diag.Error![]const u8 {
        return Io.Dir.cwd().readFileAlloc(s.io, path, s.gpa, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => diag.fail(s.gpa, "The file '{s}' was not found.", .{path}),
            else => diag.fail(s.gpa, "An error occurred while reading the file '{s}': {s}.", .{ path, diag.reason(err) }),
        };
    }

    /// Null after printing the mistakes in the script.
    fn parseScript(s: *Session, script: *const Script, string_args: []const []const u8) diag.Error!?[]spec.Plot {
        switch (try parser.parse(s.gpa, script.text, script.dir(), string_args)) {
            .plots => |plots| return plots,
            .syntax_errors => |errors| {
                s.printWarnings();
                for (errors) |e| s.err.print("{d}:{d}: {s}\n", .{ e.line, e.column, e.message }) catch {};
                return null;
            },
        }
    }

    // Lists

    /// Files that the plots read, without the ones that commands read.
    fn listDependencies(s: *Session, plots: []const spec.Plot) diag.Error!void {
        var paths: std.ArrayList([]const u8) = .empty;
        for (plots) |*plot| {
            try resolve.checkTics(s.gpa, plot);
            for (sources(plot)) |source| {
                if (source == .file) try paths.append(s.gpa, try s.fullPath(plot.base_dir, source.file));
            }
        }
        std.mem.sort([]const u8, paths.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        var out: std.ArrayList(u8) = .empty;
        for (paths.items, 0..) |path, i| {
            if (i > 0 and std.mem.eql(u8, path, paths.items[i - 1])) continue;
            try out.print(s.gpa, "{s}\n", .{path});
        }
        try s.print(out.items);
    }

    /// The files the script lists, or the default one. Every one of them, even if there are fewer series.
    fn sources(plot: *const spec.Plot) []const spec.DataSource {
        return if (plot.sources.use_default) (&plot.sources.default)[0..1] else plot.sources.items.items;
    }

    /// Absolute, unless the script came from standard input.
    fn fullPath(s: *Session, base_dir: ?[]const u8, path: []const u8) diag.Error![]const u8 {
        const base = base_dir orelse return path;
        const cwd = std.process.currentPathAlloc(s.io, s.gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return diag.fail(s.gpa, "Cannot find the working directory: {s}.", .{diag.reason(err)}),
        };
        return std.fs.path.resolve(s.gpa, &.{ cwd, base, path });
    }

    fn listHeaders(s: *Session, plots: []const spec.Plot) diag.Error!void {
        var out: std.ArrayList(u8) = .empty;
        for (plots) |*plot| {
            try resolve.checkTics(s.gpa, plot);
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var names: std.ArrayList([]const u8) = .empty;
            for (sources(plot), 0..) |source, i| {
                if (source != .file) continue;
                const separator = plot.separators.at(i) catch .auto;
                const skip = plot.skips.at(i) catch 0;
                for (try data.headerNames(s.gpa, s.io, source, plot.base_dir, separator, skip)) |name| {
                    if (!(try seen.getOrPut(s.gpa, name)).found_existing) try names.append(s.gpa, name);
                }
            }
            std.mem.sort([]const u8, names.items, {}, naturalLess);
            for (names.items) |name| try out.print(s.gpa, "{s}\n", .{name});
        }
        try s.print(out.items);
    }

    // Drawing

    fn draw(s: *Session, script: *const Script, plots: []const spec.Plot) diag.Error!void {
        const environ = try s.gpa.create(std.process.Environ.Map);
        environ.* = s.environ.createMap(s.gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return diag.fail(s.gpa, "Cannot read the environment: {t}.", .{err}),
        };
        const to_terminal = s.isTerminal(.stdout());
        // The first plot that went to each file.
        var written: std.StringHashMapUnmanaged(usize) = .empty;
        var memory: PlotArena = .{};
        var fonts: font.Finder = .{ .gpa = s.gpa, .io = s.io, .environ = environ };
        for (plots, 1..) |*plot, number| {
            for (plot.warnings.items) |line| try diag.addWarning(s.gpa, line);
            const path = try destination(s.gpa, script.path, plot, to_terminal);
            const bytes = try render.render(try memory.start(plot.output_type), s.io, &fonts, plot);
            s.printWarnings();
            const name = path orelse "";
            const earlier = try written.getOrPut(s.gpa, name);
            if (!earlier.found_existing) {
                earlier.value_ptr.* = number;
            } else if (path == null) {
                if (number == 2) try diag.warn(s.gpa, "the plots follow each other on standard output. Set `out` in each plot to get separate files.", .{});
            } else try diag.warn(s.gpa, "plot {d} replaces plot {d} in '{s}'. Set `out` in each plot to keep both.", .{ number, earlier.value_ptr.*, name });
            if (path) |p| try output.toFile(s.gpa, s.io, p, bytes) else try s.print(bytes);
        }
    }
};

fn applyOverrides(gpa: Allocator, plot: *spec.Plot, o: *const Options) diag.Error!void {
    if (o.font_name) |name| plot.font_name = name;
    if (o.font_size) |size| plot.font_size = size;
    if (o.dpi) |dpi| plot.dpi = dpi;
    const t = o.output_type orelse return;
    plot.output_type = t;
    const out = parser_text.nonBlank(plot.output_file orelse "") orelse return;
    if (std.ascii.endsWithIgnoreCase(parser_text.trim(out), t.extension())) return;
    try plot.warnings.append(gpa, try std.fmt.allocPrint(
        gpa,
        "Warning: --output-type {t} is writing to '{s}', which does not have a {s} extension.",
        .{ t, out, t.extension() },
    ));
}

/// The file to write, or null for standard output.
fn destination(gpa: Allocator, script: ?[]const u8, plot: *const spec.Plot, to_terminal: bool) diag.Error!?[]const u8 {
    if (plot.output_file) |out| if (parser_text.nonBlank(out)) |path| return path;
    if (!to_terminal) return null;
    const path = script orelse
        return diag.fail(gpa, "Not going to dump plot contents to TTY. Please redirect to desired file.", .{});
    const ending = ".mplot";
    const stem = if (std.ascii.endsWithIgnoreCase(path, ending)) path[0 .. path.len - ending.len] else path;
    return try std.mem.concat(gpa, u8, &.{ stem, plot.output_type.extension() });
}

/// Order that puts "a2" before "a10" and ignores the case of ASCII letters.
fn naturalLess(_: void, a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            const x = digits(a, &i);
            const y = digits(b, &j);
            if (x.len != y.len) return x.len < y.len;
            switch (std.mem.order(u8, x, y)) {
                .lt => return true,
                .gt => return false,
                .eq => continue,
            }
        }
        const x = std.ascii.toUpper(a[i]);
        const y = std.ascii.toUpper(b[j]);
        if (x != y) return x < y;
        i += 1;
        j += 1;
    }
    return i == a.len and j < b.len;
}

/// The run of digits at `at`, without leading zeros. Moves `at` past it.
fn digits(text: []const u8, at: *usize) []const u8 {
    var start = at.*;
    while (at.* < text.len and std.ascii.isDigit(text[at.*])) at.* += 1;
    while (start < at.* and text[start] == '0') start += 1;
    return text[start..at.*];
}

const testing = std.testing;
var test_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn expectFailure(args: []const []const u8, message: []const u8) !void {
    try testing.expectError(error.Reported, Options.parse(test_arena.allocator(), args));
    try testing.expectEqualStrings(message, diag.message());
}

test "options" {
    const gpa = test_arena.allocator();
    const o: Options = try .parse(gpa, &.{ "-c", "-s", "one", "a.mplot", "--dpi", "0096", "-s", "-d", "--output-type", "SVG", "--font-name", "Arial", "--font-size", "9" });
    try testing.expectEqual(.draw, o.action);
    try testing.expectEqualStrings("a.mplot", o.script.?);
    try testing.expectEqual(2, o.string_args.items.len);
    try testing.expectEqual(96, o.dpi.?);
    try testing.expectEqual(9, o.font_size.?);
    try testing.expectEqual(.svg, o.output_type.?);
    try testing.expectEqual(.dependencies, (try Options.parse(gpa, &.{ "--headers", "-d", "x" })).action);
    try testing.expectEqual(.show_help, (try Options.parse(gpa, &.{ "x", "-h", "--dpi" })).action);
    try testing.expectEqual(.show_version, (try Options.parse(gpa, &.{"-V"})).action);
    try testing.expectEqual(.serve, (try Options.parse(gpa, &.{ "lsp", "--stdio" })).action);
    try testing.expectEqualStrings("-", (try Options.parse(gpa, &.{"-"})).script.?);

    try expectFailure(&.{"--dpi"}, "No value provided after --dpi");
    try expectFailure(&.{"-s"}, "No value provided after -s");
    for ([_][]const u8{ "", "0", "-1", "1.5", "+3", "2147483648", "99999999999999999999", "1a" }) |bad| {
        try testing.expectError(error.Reported, Options.parse(gpa, &.{ "--font-size", bad }));
    }
    try expectFailure(&.{ "--dpi", "x" }, "--dpi expects a whole number greater than zero, but got 'x'.");
    try expectFailure(&.{ "--output-type", "pdf" }, "Unknown output type 'pdf'. Expected png, svg, or eps.");
    try testing.expectError(error.Reported, Options.parse(gpa, &.{ "-g", "a.mplot" }));
}

test "the examples in the help are valid" {
    const gpa = test_arena.allocator();
    const start = "Example syntax:\n";
    const examples = help.text[std.mem.find(u8, help.text, start).? + start.len ..];
    var lines = std.mem.splitScalar(u8, examples, '\n');
    while (lines.next()) |line| {
        errdefer std.debug.print("{s}\n", .{line});
        try testing.expect(try parser.parse(gpa, line, null, &.{}) == .plots);
    }
    try testing.expect(try parser.parse(gpa, examples, null, &.{}) == .plots);
}

test destination {
    const gpa = test_arena.allocator();
    var plot: spec.Plot = .{ .output_type = .svg };
    try testing.expectEqual(null, try destination(gpa, "a.mplot", &plot, false));
    try testing.expectEqualStrings("d/a.svg", (try destination(gpa, "d/a.MPLOT", &plot, true)).?);
    try testing.expectEqualStrings("a.txt.svg", (try destination(gpa, "a.txt", &plot, true)).?);
    try testing.expectError(error.Reported, destination(gpa, null, &plot, true));
    plot.output_file = "  ";
    try testing.expectEqual(null, try destination(gpa, null, &plot, false));
    plot.output_file = "b.png";
    try testing.expectEqualStrings("b.png", (try destination(gpa, null, &plot, true)).?);
}

test applyOverrides {
    const gpa = test_arena.allocator();
    var plot: spec.Plot = .{ .output_file = "a.PNG" };
    try applyOverrides(gpa, &plot, &.{ .output_type = .png, .font_size = 7 });
    try testing.expectEqual(0, plot.warnings.items.len);
    try testing.expectEqual(7, plot.font_size);
    try applyOverrides(gpa, &plot, &.{ .output_type = .eps });
    try testing.expectEqualStrings("Warning: --output-type eps is writing to 'a.PNG', which does not have a .eps extension.", plot.warnings.items[0]);
}

test naturalLess {
    const sorted = [_][]const u8{ "", "a", "A1", "a02", "a10", "a10b2", "a10b10", "a11", "ab", "b" };
    for (sorted, 0..) |a, i| for (sorted, 0..) |b, j| {
        try testing.expectEqual(i < j, naturalLess({}, a, b));
    };
}
