//! A server for the Language Server Protocol over stdin and stdout: diagnostics, hover and completion.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Stringify = std.json.Stringify;
const Value = std.json.Value;
const analysis = @import("lsp_analysis.zig");
const docs = @import("docs.zig");

const Document = analysis.Document;

const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    internal_error = -32603,
    server_not_initialized = -32002,
};

/// Serves one client and returns the exit code: 0 if the client asked for a shutdown before it left, otherwise 1.
pub fn run(io: Io, version: []const u8) u8 {
    var in_buffer: [64 * 1024]u8 = undefined;
    var out_buffer: [4 * 1024]u8 = undefined;
    var log_buffer: [256]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &in_buffer);
    var out = Io.File.stdout().writerStreaming(io, &out_buffer);
    var log = Io.File.stderr().writerStreaming(io, &log_buffer);
    // The process runs for as long as the editor is open, so memory has to be freed.
    return serve(std.heap.smp_allocator, io, &in.interface, &out.interface, &log.interface, version);
}

/// Like `run`, with other streams. `gpa` must be able to free memory.
pub fn serve(gpa: Allocator, io: Io, in: *Io.Reader, out: *Io.Writer, log: *Io.Writer, version: []const u8) u8 {
    var server: Server = .{ .gpa = gpa, .io = io, .out = out, .log = log, .version = version, .scratch = .init(gpa) };
    defer server.deinit();
    while (true) {
        _ = server.scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
        const body = readMessage(server.scratch.allocator(), in) catch |err| {
            switch (err) {
                error.EndOfStream => return server.exitCode(),
                // Without a length there is no telling where the next message starts.
                error.InvalidHeader => server.logError("a message has an invalid Content-Length", err),
                else => server.logError("cannot read from the client", err),
            }
            return 1;
        };
        const keep_going = server.handle(body) catch |err| {
            server.logError("cannot answer the client", err);
            return 1;
        };
        if (!keep_going) return server.exitCode();
    }
}

// Messages are JSON after a header with their length.

const ReadError = Allocator.Error || Io.Reader.Error || error{InvalidHeader};

fn readMessage(gpa: Allocator, in: *Io.Reader) ReadError![]const u8 {
    var length: ?usize = null;
    while (true) {
        var line_buffer: [256]u8 = undefined;
        const line = try readHeaderLine(in, &line_buffer);
        if (line.len == 0) {
            if (length) |n| return readBody(gpa, in, n);
            continue;
        }
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "Content-Length")) continue;
        length = std.fmt.parseInt(u31, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch return error.InvalidHeader;
    }
}

/// Without the line ending. What does not fit in `buffer` is left out.
fn readHeaderLine(in: *Io.Reader, buffer: []u8) Io.Reader.Error![]const u8 {
    var len: usize = 0;
    while (true) {
        const c = try in.takeByte();
        if (c == '\n') return std.mem.trimEnd(u8, buffer[0..len], "\r");
        if (len == buffer.len) continue;
        buffer[len] = c;
        len += 1;
    }
}

/// Takes memory as the message arrives, and not for what its header claims.
fn readBody(gpa: Allocator, in: *Io.Reader, length: usize) ReadError![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    while (body.items.len < length) {
        const count = @min(length - body.items.len, @max(body.items.len, 1024 * 1024));
        try body.ensureTotalCapacityPrecise(gpa, body.items.len + count);
        try in.readSliceAll(body.addManyAsSliceAssumeCapacity(count));
    }
    return body.items;
}

/// `InvalidParams`: something is missing in the parameters of a message, or has the wrong type.
const HandleError = error{ InvalidParams, Reported } || Allocator.Error;

const Server = struct {
    gpa: Allocator,
    io: Io,
    out: *Io.Writer,
    log: *Io.Writer,
    version: []const u8,
    /// Cleared for every message.
    scratch: std.heap.ArenaAllocator,
    documents: std.StringHashMapUnmanaged(*OpenDocument) = .empty,
    /// The completions for all keywords as JSON, without the brackets around them.
    keyword_items: ?[]const u8 = null,
    initialized: bool = false,
    shutdown_requested: bool = false,

    const OpenDocument = struct {
        /// Has the document and this struct.
        arena: std.heap.ArenaAllocator,
        uri: []const u8,
        document: Document,
    };

    fn deinit(s: *Server) void {
        var iterator = s.documents.valueIterator();
        while (iterator.next()) |open| free(open.*);
        s.documents.deinit(s.gpa);
        if (s.keyword_items) |items| s.gpa.free(items);
        s.scratch.deinit();
    }

    fn free(open: *OpenDocument) void {
        // The arena is in the memory that it frees.
        const arena = open.arena;
        arena.deinit();
    }

    fn exitCode(s: *const Server) u8 {
        return if (s.shutdown_requested) 0 else 1;
    }

    /// stdout carries the protocol, so this goes to stderr. An editor may have closed that.
    fn logError(s: *Server, what: []const u8, err: anyerror) void {
        s.log.print("[mplot lsp] {s}: {t}\n", .{ what, err }) catch {};
        s.log.flush() catch {};
    }

    /// Returns false when the client says goodbye. Fails only if an answer cannot be sent.
    fn handle(s: *Server, body: []const u8) Io.Writer.Error!bool {
        const arena = s.scratch.allocator();
        const message = parseMessage(arena, body) catch |err| {
            switch (err) {
                error.OutOfMemory => try s.sendError(.null, .internal_error, "Out of memory"),
                else => try s.sendError(.null, .parse_error, "Invalid JSON"),
            }
            return true;
        };
        if (message != .object) {
            try s.sendError(.null, .invalid_request, "Expected a JSON object");
            return true;
        }
        const id = message.object.get("id") orelse .null;
        if (id != .null and id != .string and id != .number_string) {
            try s.sendError(.null, .invalid_request, "The id must be a string or a number");
            return true;
        }
        const method = switch (message.object.get("method") orelse .null) {
            .string => |name| name,
            // An answer to a request of the server. It does not make any.
            .null => return true,
            else => {
                try s.sendError(id, .invalid_request, "The method must be a string");
                return true;
            },
        };
        if (std.mem.eql(u8, method, "exit")) return false;

        const params = message.object.get("params") orelse .null;
        if (id == .null) {
            s.notification(method, params) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                else => s.logError("a notification was ignored", err),
            };
        } else {
            s.request(id, method, params) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                error.InvalidParams => try s.sendError(id, .internal_error, "Invalid params"),
                error.OutOfMemory => try s.sendError(id, .internal_error, "Out of memory"),
                error.Reported => try s.sendError(id, .internal_error, "The document is too large"),
            };
        }
        return true;
    }

    fn notification(s: *Server, method: []const u8, params: Value) (HandleError || Io.Writer.Error)!void {
        const arena = s.scratch.allocator();
        const Method = enum { @"textDocument/didOpen", @"textDocument/didChange", @"textDocument/didClose" };
        // Others, like `initialized`, need no action.
        switch (std.meta.stringToEnum(Method, method) orelse return) {
            .@"textDocument/didOpen" => {
                const document = try member(params, "textDocument");
                try s.setDocument(try string(document, "uri"), try string(document, "text"));
            },
            .@"textDocument/didChange" => {
                const uri = try string(try member(params, "textDocument"), "uri");
                var text: []const u8 = if (s.documents.get(uri)) |open| open.document.text else "";
                const changes = try member(params, "contentChanges");
                if (changes != .array) return error.InvalidParams;
                for (changes.array.items) |change| {
                    const new = try string(change, "text");
                    // The server asks for whole documents, but some clients send the changed part anyway.
                    text = if (change.object.get("range") orelse .null != .null)
                        try analysis.replaceRange(arena, text, try rangeMember(change, "range"), new)
                    else
                        new;
                }
                try s.setDocument(uri, text);
            },
            .@"textDocument/didClose" => {
                const uri = try string(try member(params, "textDocument"), "uri");
                if (s.documents.fetchRemove(uri)) |entry| free(entry.value);
                try s.publishDiagnostics(uri, &.{});
            },
        }
    }

    fn setDocument(s: *Server, uri: []const u8, text: []const u8) (HandleError || Io.Writer.Error)!void {
        const open = try s.openDocument(uri, text);
        {
            errdefer free(open);
            const entry = try s.documents.getOrPut(s.gpa, open.uri);
            if (entry.found_existing) free(entry.value_ptr.*);
            // The key is part of the document, so it is replaced with it.
            entry.key_ptr.* = open.uri;
            entry.value_ptr.* = open;
        }
        try s.publishDiagnostics(open.uri, try open.document.diagnose(s.scratch.allocator()));
    }

    fn openDocument(s: *Server, uri: []const u8, text: []const u8) HandleError!*OpenDocument {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        errdefer arena.deinit();
        const gpa = arena.allocator();
        const open = try gpa.create(OpenDocument);
        open.uri = try gpa.dupe(u8, uri);
        const path = try pathOf(gpa, uri);
        open.document = try .init(gpa, try gpa.dupe(u8, text), if (path) |p| std.fs.path.dirname(p) else null);
        open.arena = arena;
        return open;
    }

    fn request(s: *Server, id: Value, method: []const u8, params: Value) (HandleError || Io.Writer.Error)!void {
        const Method = enum { initialize, shutdown, @"textDocument/completion", @"textDocument/hover" };
        const known = std.meta.stringToEnum(Method, method);
        if (!s.initialized and known != .initialize) {
            return s.sendError(id, .server_not_initialized, "Server not initialized");
        }
        switch (known orelse {
            const text = try std.fmt.allocPrint(s.scratch.allocator(), "Method not found: {s}", .{method});
            return s.sendError(id, .method_not_found, text);
        }) {
            .initialize => {
                s.initialized = true;
                try s.sendResult(id, .{
                    .capabilities = .{
                        .positionEncoding = "utf-16",
                        // 1: whole documents.
                        .textDocumentSync = .{ .openClose = true, .change = 1 },
                        // Typing the quote in `y "` shows the column names.
                        .completionProvider = .{ .triggerCharacters = [_][]const u8{"\""} },
                        .hoverProvider = true,
                    },
                    .serverInfo = .{ .name = "mplot", .version = s.version },
                });
            },
            .shutdown => {
                s.shutdown_requested = true;
                try s.sendResult(id, null);
            },
            .@"textDocument/completion" => try s.completion(id, params),
            .@"textDocument/hover" => {
                const uri = try string(try member(params, "textDocument"), "uri");
                const open = s.documents.get(uri) orelse return s.sendResult(id, null);
                const hover = open.document.hover(try positionMember(params, "position")) orelse return s.sendResult(id, null);
                try s.sendResult(id, .{
                    .contents = .{ .kind = "markdown", .value = hover.markdown },
                    .range = hover.range,
                });
            },
        }
    }

    // Answers

    fn completion(s: *Server, id: Value, params: Value) (HandleError || Io.Writer.Error)!void {
        const arena = s.scratch.allocator();
        const uri = try string(try member(params, "textDocument"), "uri");
        const position = try positionMember(params, "position");
        const result: analysis.Completion = if (s.documents.get(uri)) |open|
            try open.document.complete(arena, s.io, position)
        else
            .{ .string_contents = null, .columns = &.{} };

        var body: Io.Writer.Allocating = .init(arena);
        var json: Stringify = .{ .writer = &body.writer };
        s.writeCompletion(&json, id, result) catch return error.OutOfMemory;
        try s.send(body.written());
    }

    fn writeCompletion(s: *Server, json: *Stringify, id: Value, result: analysis.Completion) !void {
        try beginMessage(json, id);
        try json.objectField("result");
        try json.beginArray();
        for (result.columns, 0..) |column, i| try writeColumnItem(json, column, i, result.string_contents);
        if (result.string_contents == null) {
            try json.beginWriteRaw();
            try json.writer.writeAll(try s.keywordItems());
            json.endWriteRaw();
        }
        try json.endArray();
        try json.endObject();
    }

    fn keywordItems(s: *Server) ![]const u8 {
        if (s.keyword_items) |items| return items;
        var out: Io.Writer.Allocating = .init(s.gpa);
        errdefer out.deinit();
        for (docs.all) |doc| {
            if (doc.kind == .hidden) continue;
            for (doc.words) |word| {
                if (out.written().len > 0) try out.writer.writeByte(',');
                try Stringify.value(.{
                    .label = word,
                    .kind = @backingInt(doc.kind),
                    .detail = doc.signature,
                    .documentation = .{ .kind = "markdown", .value = doc.markdown },
                }, .{}, &out.writer);
            }
        }
        s.keyword_items = try out.toOwnedSlice();
        return s.keyword_items.?;
    }

    fn publishDiagnostics(s: *Server, uri: []const u8, diagnostics: []const analysis.Diagnostic) (Allocator.Error || Io.Writer.Error)!void {
        const Item = struct { range: analysis.Range, severity: u8, source: []const u8 = "mplot", message: []const u8 };
        const items = try s.scratch.allocator().alloc(Item, diagnostics.len);
        for (items, diagnostics) |*item, d| {
            item.* = .{ .range = d.range, .severity = @backingInt(d.severity), .message = std.mem.trimEnd(u8, d.message, " \r\n") };
        }
        const body = try Stringify.valueAlloc(s.scratch.allocator(), .{
            .jsonrpc = "2.0",
            .method = "textDocument/publishDiagnostics",
            .params = .{ .uri = uri, .diagnostics = items },
        }, .{});
        try s.send(body);
    }

    fn sendResult(s: *Server, id: Value, result: anytype) (Allocator.Error || Io.Writer.Error)!void {
        try s.send(try Stringify.valueAlloc(s.scratch.allocator(), .{ .jsonrpc = "2.0", .id = id, .result = result }, .{}));
    }

    fn sendError(s: *Server, id: Value, code: ErrorCode, message: []const u8) Io.Writer.Error!void {
        const body = Stringify.valueAlloc(s.scratch.allocator(), .{
            .jsonrpc = "2.0",
            .id = id,
            .@"error" = .{ .code = @backingInt(code), .message = message },
        }, .{}) catch return error.WriteFailed;
        try s.send(body);
    }

    fn send(s: *Server, body: []const u8) Io.Writer.Error!void {
        try s.out.print("Content-Length: {d}\r\n\r\n", .{body.len});
        try s.out.writeAll(body);
        try s.out.flush();
    }
};

// Writing

fn beginMessage(json: *Stringify, id: Value) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("id");
    try json.write(id);
}

fn writeColumnItem(json: *Stringify, column: analysis.Column, index: usize, string_contents: ?analysis.Range) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("label");
    try json.write(column.name);
    try json.objectField("kind");
    // Field
    try json.write(5);
    try json.objectField("detail");
    try json.write(column.source);
    // The space puts columns before keywords, in the order of the header.
    try json.objectField("sortText");
    try json.print("\" {d:0>4}\"", .{index});
    if (string_contents) |range| {
        try json.objectField("textEdit");
        try json.beginObject();
        try json.objectField("range");
        try json.write(range);
        try json.objectField("newText");
        try writeEscapedName(json, column.name, false);
        try json.endObject();
    } else {
        try json.objectField("insertText");
        try writeEscapedName(json, column.name, true);
        try json.objectField("filterText");
        try json.write(column.name);
    }
    try json.endObject();
}

/// The name as it is written in a script, with backslashes before quotes and backslashes.
fn writeEscapedName(json: *Stringify, name: []const u8, quoted: bool) Stringify.Error!void {
    try json.beginWriteRaw();
    const w = json.writer;
    try w.writeAll(if (quoted) "\"\\\"" else "\"");
    var start: usize = 0;
    while (std.mem.findAnyPos(u8, name, start, "\"\\")) |i| {
        try Stringify.encodeJsonStringChars(name[start..i], .{}, w);
        try w.writeAll(if (name[i] == '"') "\\\\\\\"" else "\\\\\\\\");
        start = i + 1;
    }
    try Stringify.encodeJsonStringChars(name[start..], .{}, w);
    try w.writeAll(if (quoted) "\\\"\"" else "\"");
    json.endWriteRaw();
}

// Reading

fn parseMessage(arena: Allocator, body: []const u8) !Value {
    const text = if (std.unicode.utf8ValidateSlice(body))
        body
    else
        try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(body)});
    // Numbers stay text, so an id is sent back exactly as it came.
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
}

fn member(value: Value, name: []const u8) error{InvalidParams}!Value {
    if (value != .object) return error.InvalidParams;
    return value.object.get(name) orelse error.InvalidParams;
}

fn string(value: Value, name: []const u8) error{InvalidParams}![]const u8 {
    return switch (try member(value, name)) {
        .string => |text| text,
        else => error.InvalidParams,
    };
}

fn integer(value: Value, name: []const u8) error{InvalidParams}!u32 {
    return switch (try member(value, name)) {
        .number_string => |text| std.fmt.parseInt(u31, text, 10) catch error.InvalidParams,
        else => error.InvalidParams,
    };
}

fn positionMember(value: Value, name: []const u8) error{InvalidParams}!analysis.Position {
    const position = try member(value, name);
    return .{ .line = try integer(position, "line"), .character = try integer(position, "character") };
}

fn rangeMember(value: Value, name: []const u8) error{InvalidParams}!analysis.Range {
    const range = try member(value, name);
    return .{ .start = try positionMember(range, "start"), .end = try positionMember(range, "end") };
}

/// The path of a `file:` address. Null for others, like documents that are not saved yet.
fn pathOf(arena: Allocator, uri: []const u8) Allocator.Error!?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file:")) return null;
    var rest = uri["file:".len..];
    rest = rest[0 .. std.mem.findAny(u8, rest, "?#") orelse rest.len];
    if (std.mem.startsWith(u8, rest, "//")) {
        const root = std.mem.findScalarPos(u8, rest, 2, '/') orelse return null;
        const host = rest[2..root];
        if (host.len == 0 or std.ascii.eqlIgnoreCase(host, "localhost")) {
            rest = rest[root..];
        } else if (!on_windows) {
            return null;
        }
    }
    const path = std.Uri.percentDecodeInPlace(try arena.dupe(u8, rest));
    if (path.len == 0 or path[0] != '/') return null;
    // `/C:/folder/file`
    const has_drive = on_windows and path.len >= 3 and std.ascii.isAlphabetic(path[1]) and path[2] == ':';
    return if (has_drive) path[1..] else path;
}

const on_windows = @import("builtin").os.tag == .windows;

// Tests

const Session = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    exit_code: u8 = undefined,
    answers: []const Value = &.{},

    /// Sends messages and collects all answers.
    fn init(messages: []const []const u8) !Session {
        var s: Session = .{};
        errdefer s.arena.deinit();
        const arena = s.arena.allocator();
        var in: std.ArrayList(u8) = .empty;
        for (messages) |m| try in.print(arena, "Content-Length: {d}\r\n\r\n{s}", .{ m.len, m });
        try s.exchange(in.items);
        return s;
    }

    fn exchange(s: *Session, input: []const u8) !void {
        const arena = s.arena.allocator();
        var in: Io.Reader = .fixed(input);
        var out: Io.Writer.Allocating = .init(arena);
        var log_buffer: [64]u8 = undefined;
        var log: Io.Writer.Discarding = .init(&log_buffer);
        s.exit_code = serve(std.testing.allocator, std.testing.io, &in, &out.writer, &log.writer, "1.2.3");
        var answers: std.ArrayList(Value) = .empty;
        var written: Io.Reader = .fixed(out.written());
        while (readMessage(arena, &written)) |body| {
            try answers.append(arena, try std.json.parseFromSliceLeaky(Value, arena, body, .{}));
        } else |err| if (err != error.EndOfStream) return err;
        s.answers = answers.items;
    }

    fn deinit(s: *Session) void {
        s.arena.deinit();
    }

    fn expectError(s: *const Session, index: usize, code: i64) !void {
        try std.testing.expectEqual(code, s.answers[index].object.get("error").?.object.get("code").?.integer);
    }

    fn result(s: *const Session, index: usize) Value {
        return s.answers[index].object.get("result").?;
    }
};

const initialize = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}";
const shutdown = "{\"id\":\"bye\",\"method\":\"shutdown\"}";
const exit = "{\"method\":\"exit\"}";

fn didOpen(comptime text: []const u8) []const u8 {
    return "{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"untitled:a\",\"text\":\"" ++ text ++ "\"}}}";
}

fn at(comptime method: []const u8, comptime line: []const u8, comptime character: []const u8) []const u8 {
    return "{\"id\":2,\"method\":\"textDocument/" ++ method ++ "\",\"params\":{\"textDocument\":{\"uri\":\"untitled:a\"}," ++
        "\"position\":{\"line\":" ++ line ++ ",\"character\":" ++ character ++ "}}}";
}

test "lifecycle" {
    {
        var s: Session = try .init(&.{ at("hover", "0", "0"), initialize, shutdown, exit });
        defer s.deinit();
        try std.testing.expectEqual(3, s.answers.len);
        try s.expectError(0, -32002);
        const info = s.result(1).object.get("serverInfo").?.object;
        try std.testing.expectEqualStrings("1.2.3", info.get("version").?.string);
        try std.testing.expectEqual(Value.null, s.result(2));
        try std.testing.expectEqualStrings("bye", s.answers[2].object.get("id").?.string);
        try std.testing.expectEqual(0, s.exit_code);
    }
    for ([_][]const []const u8{ &.{ initialize, exit }, &.{initialize}, &.{} }) |messages| {
        var s: Session = try .init(messages);
        defer s.deinit();
        try std.testing.expectEqual(1, s.exit_code);
    }
    var s: Session = try .init(&.{ initialize, shutdown });
    defer s.deinit();
    try std.testing.expectEqual(0, s.exit_code);
}

test "bad messages" {
    var s: Session = try .init(&.{
        initialize,
        "{",
        "",
        "[]",
        "{\"id\":1.50,\"method\":\"nope\"}",
        "{\"id\":[[]],\"method\":\"shutdown\"}",
        "{\"id\":1,\"method\":7}",
        "{\"id\":1}",
        "{\"method\":\"textDocument/didOpen\"}",
        "{\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"a\"},\"contentChanges\":[1]}}",
        "{\"id\":1,\"method\":\"textDocument/hover\",\"params\":[]}",
        at("completion", "-1", "0"),
        at("completion", "1e3", "0"),
        at("completion", "99999999999", "0"),
    });
    defer s.deinit();
    const codes = [_]i64{ -32700, -32700, -32600, -32601, -32600, -32600, -32603, -32603, -32603, -32603 };
    try std.testing.expectEqual(1 + codes.len, s.answers.len);
    for (codes, 1..) |code, i| try s.expectError(i, code);
    try std.testing.expectEqual(1.5, s.answers[4].object.get("id").?.float);
}

test "headers" {
    const cases = [_]struct { []const u8, usize }{
        .{ "content-length : 2 \r\nContent-Type: x\r\n\r\n[]", 1 },
        .{ "Content-Length: 2\n\n[]" ++ "Other: 1\r\n\r\nContent-Length: 2\r\n\r\n[]", 2 },
        .{ @as([1000]u8, @splat('x')) ++ "\r\nContent-Length: 2\r\n\r\n[]", 1 },
        .{ "Content-Length: two\r\n\r\n[]", 0 },
        .{ "Content-Length: -2\r\n\r\n[]", 0 },
        .{ "Content-Length: 99999999999\r\n\r\n[]", 0 },
        .{ "Content-Length: 2000000000\r\n\r\n[]", 0 },
    };
    for (cases) |case| {
        var s: Session = .{};
        defer s.deinit();
        try s.exchange(case[0]);
        try std.testing.expectEqual(case[1], s.answers.len);
        try std.testing.expectEqual(1, s.exit_code);
    }
}

test "documents" {
    const change = "{\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"untitled:a\"},\"contentChanges\":[" ++
        "{\"text\":\"y 1\"}," ++
        "{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"text\":\"xl \\\"\\ud83d\\ude00\\\" x\"}]}}";
    const close = "{\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":\"untitled:a\"}}}";
    var s: Session = try .init(&.{
        initialize,
        didOpen("x"),
        at("hover", "0", "0"),
        change,
        at("hover", "0", "8"),
        close,
        at("hover", "0", "8"),
        at("completion", "0", "8"),
    });
    defer s.deinit();
    try std.testing.expectEqual(8, s.answers.len);
    const diagnostics = struct {
        fn of(answer: Value) []const Value {
            return answer.object.get("params").?.object.get("diagnostics").?.array.items;
        }
    }.of;
    try std.testing.expectEqual(1, diagnostics(s.answers[1]).len);
    try std.testing.expect(s.result(2) == .object);
    try std.testing.expectEqual(0, diagnostics(s.answers[3]).len);
    const range = s.result(4).object.get("range").?.object;
    try std.testing.expectEqual(8, range.get("start").?.object.get("character").?.integer);
    try std.testing.expectEqual(0, diagnostics(s.answers[5]).len);
    try std.testing.expectEqual(Value.null, s.result(6));
    try std.testing.expect(s.result(7).array.items.len > 200);
}

test "column names are escaped" {
    var s: Session = try .init(&.{
        initialize,
        didOpen("start\\na\\\\\\\"b\\tc\\n1\\t2\\nend\\ny \\\"\\\" y "),
        at("completion", "4", "3"),
        at("completion", "4", "7"),
    });
    defer s.deinit();
    const in_string = s.result(2).array.items;
    try std.testing.expectEqual(2, in_string.len);
    const first = in_string[0].object;
    try std.testing.expectEqualStrings("a\\\"b", first.get("label").?.string);
    try std.testing.expectEqualStrings("a\\\\\\\"b", first.get("textEdit").?.object.get("newText").?.string);
    try std.testing.expectEqualStrings(" 0000", first.get("sortText").?.string);
    const outside = s.result(3).array.items;
    try std.testing.expect(outside.len > 200);
    try std.testing.expectEqualStrings("\"a\\\\\\\"b\"", outside[0].object.get("insertText").?.string);
}

test pathOf {
    if (on_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try std.testing.expectEqualStrings("/a b/\xc3\xa9%.mplot", (try pathOf(gpa, "file:///a%20b/%C3%A9%25.mplot")).?);
    try std.testing.expectEqualStrings("/a", (try pathOf(gpa, "FILE://localhost/a?x#y")).?);
    try std.testing.expectEqualStrings("/a", (try pathOf(gpa, "file:/a")).?);
    for ([_][]const u8{ "untitled:Untitled-1", "file://", "file:", "file://host/a", "", "/a" }) |uri| {
        try std.testing.expectEqual(null, try pathOf(gpa, uri));
    }
}
