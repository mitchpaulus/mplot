//! Finds font files by family name.
//!
//! In order of cost:
//! 1. Well-known families are tried at the places where operating systems and distributions put them.
//! 2. The index, a list of all installed fonts with hashed names and character coverage. It is kept in the user's
//!    cache directory and is valid while the font directories have the modification times it was made from.
//! 3. Without a valid index the font directories are listed, and a file whose name spells the family is opened.
//! 4. Every font file is opened to make the index.
//! An index that is missing, damaged or cannot be written only costs time.
const std = @import("std");
const builtin = @import("builtin");
const sfnt = @import("font_sfnt.zig");
const Io = std.Io;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// A font file and the font in it.
pub const Found = struct { path: []const u8, index: u32, face: sfnt.Face };

const max_dirs = 2048;
const max_dir_depth = 8;
const max_files = 50_000;
const max_path = std.fs.max_path_bytes;

pub const System = struct {
    gpa: Allocator,
    io: Io,
    /// Font directories, searched with everything below them. The user's own come first.
    roots: []const []const u8,
    /// Path of the index file. Null if there is no place for it.
    cache_path: ?[]const u8,
    /// Whether to try the usual places of well-known families.
    known_places: bool = true,
    index: ?Index = null,
    /// The index comes from a scan by this process, so there is nothing newer.
    scanned: bool = false,

    pub fn init(gpa: Allocator, io: Io, environ: *const Environ.Map) Allocator.Error!System {
        return .{
            .gpa = gpa,
            .io = io,
            .roots = try fontDirectories(gpa, environ),
            .cache_path = try cachePath(gpa, environ),
        };
    }

    /// A font of this family, in the style that the name ends with if any.
    pub fn exact(s: *System, name: []const u8) Allocator.Error!?Found {
        const request: Request = .parse(name);
        if (request.count == 0) return null;
        if (s.known(&request)) |f| return f;
        try s.loadIndex();
        if (s.index == null) {
            const listing: Listing = try .make(s);
            if (try s.byFileName(&listing, &request)) |f| return f;
            try s.scan(&listing);
        }
        while (true) {
            const entry = s.index.?.match(&request) orelse return null;
            if (try s.openEntry(entry)) |f| {
                if (request.matches(&f.face)) return f;
            }
            // The file is not what the index says. Look at all files again, once.
            if (s.scanned) return null;
            const listing: Listing = try .make(s);
            try s.scan(&listing);
        }
    }

    /// A family from the table of well-known ones, without looking further.
    pub fn knownFamily(s: *System, name: []const u8) ?Found {
        const request: Request = .parse(name);
        return s.known(&request);
    }

    fn known(s: *System, request: *const Request) ?Found {
        if (!s.known_places) return null;
        for (request.variants()) |v| for (known_families) |family| {
            if (!std.mem.eql(u8, family.key, request.family(v))) continue;
            const slot = v.standardSlot() orelse return null;
            var buffer: [512]u8 = undefined;
            for (known_roots) |root| for (family.places) |place| for (family.files) |names| {
                if (names[slot].len == 0) continue;
                var w: Io.Writer = .fixed(&buffer);
                w.print("{s}{s}{s}{s}", .{ root, place, if (place.len > 0) std.fs.path.sep_str else "", names[slot] }) catch continue;
                const path = w.buffered();
                const face = s.openFace(path, 0) orelse continue;
                if (!request.matches(&face) or face.style().distance(v.style) >= 150) continue;
                return .{ .path = s.gpa.dupe(u8, path) catch return null, .index = 0, .face = face };
            };
            return null;
        };
        return null;
    }

    /// Opens a file whose name is the family and a style, such as `LiberationSans-Bold.ttf`. Of several, the first
    /// by name in the first directory.
    fn byFileName(s: *System, listing: *const Listing, request: *const Request) Allocator.Error!?Found {
        for (request.variants()) |v| {
            var best: ?Listing.File = null;
            for (listing.files.items) |file| {
                if (best) |b| if (b.dir != file.dir) break;
                var buffer: [128]u8 = undefined;
                const stem = normalize(std.fs.path.stem(file.name), &buffer);
                if (!std.mem.startsWith(u8, stem, request.family(v))) continue;
                var style: Style = .{};
                var rest = stem[v.len..];
                while (stripStyleWord(rest, &style)) |shorter| rest = shorter;
                if (rest.len > 0 or style.distance(v.style) != 0) continue;
                if (best == null or Listing.File.lessThan({}, file, best.?)) best = file;
            }
            const file = best orelse continue;
            const path = try listing.path(s.gpa, file);
            const face = s.openFace(path, 0) orelse continue;
            if (request.matches(&face) and face.style().distance(v.style) == 0) return .{ .path = path, .index = 0, .face = face };
        }
        return null;
    }

    /// Installed fonts that may have a character, upright ones of normal weight first. At most `out.len`.
    pub fn candidates(s: *System, code: u21, out: []Entry) Allocator.Error![]Entry {
        try s.loadIndex();
        if (s.index == null) {
            const listing: Listing = try .make(s);
            try s.scan(&listing);
        }
        var n: usize = 0;
        var worst: u32 = 0;
        for (s.index.?.entries) |*e| {
            if (!e.coverage().has(code)) continue;
            const d = e.style().distance(.{});
            if (n == out.len and d >= worst) continue;
            // Insertion into a short sorted list.
            var at = if (n == out.len) n - 1 else n;
            n = @min(n + 1, out.len);
            while (at > 0 and out[at - 1].style().distance(.{}) > d) : (at -= 1) out[at] = out[at - 1];
            out[at] = e.*;
            worst = out[n - 1].style().distance(.{});
        }
        return out[0..n];
    }

    pub fn openEntry(s: *System, e: Entry) Allocator.Error!?Found {
        const path = try s.index.?.path(s.gpa, e) orelse return null;
        const face = s.openFace(path, e.face) orelse return null;
        return .{ .path = path, .index = e.face, .face = face };
    }

    fn openFace(s: *System, path: []const u8, index: u32) ?sfnt.Face {
        const data = mapFile(s.io, .cwd(), path) orelse return null;
        return sfnt.Face.open(data, index) catch null;
    }

    fn loadIndex(s: *System) Allocator.Error!void {
        if (s.index != null) return;
        const path = s.cache_path orelse return;
        const bytes = Dir.cwd().readFileAllocOptions(s.io, path, s.gpa, .limited(64 << 20), .@"8", null) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const index = Index.parse(bytes) orelse return;
        if (s.isCurrent(&index)) s.index = index;
    }

    /// Whether the index was made from the same roots, and no directory has changed since.
    fn isCurrent(s: *System, index: *const Index) bool {
        var roots: usize = 0;
        for (index.dirs) |d| {
            const path = index.string(d.path) orelse return false;
            if (d.is_root != 0) {
                if (roots == s.roots.len or !std.mem.eql(u8, s.roots[roots], path)) return false;
                roots += 1;
            }
            if (modified(s.io, path) != d.modified) return false;
        }
        return roots == s.roots.len;
    }

    /// Opens every listed file, makes the index and tries to save it.
    fn scan(s: *System, listing: *const Listing) Allocator.Error!void {
        var b: Index.Builder = .{ .gpa = s.gpa };
        for (listing.dirs.items) |d| {
            try b.dirs.append(s.gpa, .{ .path = try b.addString(d.path), .modified = d.modified, .is_root = @intFromBool(d.is_root) });
        }
        var at: usize = 0;
        for (listing.dirs.items, 0..) |d, k| {
            const files = listing.files.items;
            const start = at;
            while (at < files.len and files[at].dir == k) at += 1;
            if (at == start) continue;
            // The index does not depend on the order in which the file system lists names.
            std.mem.sort(Listing.File, files[start..at], {}, Listing.File.lessThan);
            var dir = Dir.cwd().openDir(s.io, d.path, .{}) catch continue;
            defer dir.close(s.io);
            for (files[start..at]) |file| try b.addFile(s.io, dir, @intCast(k), file.name);
        }
        const bytes = try b.finish();
        s.index = Index.parse(bytes) orelse unreachable;
        s.scanned = true;
        if (s.cache_path) |path| save(s.io, path, bytes) catch {};
    }

    /// Creates at most the directory of the file and its parent.
    fn save(io: Io, path: []const u8, bytes: []const u8) !void {
        const dir = std.fs.path.dirname(path) orelse return;
        if (std.fs.path.dirname(dir)) |parent| try createDir(io, parent);
        try createDir(io, dir);
        var file = try Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, bytes);
        try file.replace(io);
    }
};

fn createDir(io: Io, path: []const u8) !void {
    Dir.cwd().createDir(io, path, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
}

/// Maps a file for reading. Only pages that are read cost anything. The mapping stays for the life of the process.
fn mapFile(io: Io, dir: Dir, path: []const u8) ?[]const u8 {
    return (mapping(io, dir, path) orelse return null).memory;
}

fn mapping(io: Io, dir: Dir, path: []const u8) ?Io.File.MemoryMap {
    const file = dir.openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file or stat.size < 12 or stat.size > 1 << 30) return null;
    return file.createMemoryMap(io, .{
        .len = @intCast(stat.size),
        .protection = .{ .read = true },
        .populate = false,
    }) catch null;
}

/// Modification time in nanoseconds, or -1 if the directory is not there.
fn modified(io: Io, path: []const u8) i64 {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return -1;
    return nanoseconds(stat);
}

fn nanoseconds(stat: Io.File.Stat) i64 {
    return std.math.lossyCast(i64, stat.mtime.nanoseconds);
}

// Names

/// Lower case letters, digits and non-ASCII bytes. "Noto Sans", "noto-sans" and "NotoSans" are the same name.
fn normalize(name: []const u8, buffer: *[128]u8) []const u8 {
    var n: usize = 0;
    for (name) |c| {
        if (n == buffer.len) break;
        if (!std.ascii.isAlphanumeric(c) and c < 0x80) continue;
        buffer[n] = std.ascii.toLower(c);
        n += 1;
    }
    return buffer[0..n];
}

fn hash(normalized: []const u8) u64 {
    return if (normalized.len == 0) 0 else std.hash.Wyhash.hash(0, normalized);
}

fn hashName(name: []const u8) u64 {
    var buffer: [128]u8 = undefined;
    return hash(normalize(name, &buffer));
}

const Style = sfnt.Style;

/// A requested name, and the ways to read it as a family followed by a style.
const Request = struct {
    buffer: [128]u8 = undefined,
    readings: [6]Reading = undefined,
    count: usize = 0,

    /// The first `len` bytes of the normalized name are the family.
    const Reading = struct {
        len: usize,
        style: Style,

        /// Position in regular, bold, italic, bold italic. Null for any other style.
        fn standardSlot(r: Reading) ?usize {
            if (r.style.width != 5 or (r.style.weight != 400 and r.style.weight != 700)) return null;
            return @as(usize, @intFromBool(r.style.weight == 700)) + 2 * @as(usize, @intFromBool(r.style.italic));
        }
    };

    /// "Arial Black Italic" is read as that family, as "Arial Black" in italics, and as "Arial" in black italics.
    fn parse(name: []const u8) Request {
        var r: Request = .{};
        var rest = normalize(name, &r.buffer);
        var style: Style = .{};
        while (rest.len > 0 and r.count < r.readings.len) {
            r.readings[r.count] = .{ .len = rest.len, .style = style };
            r.count += 1;
            rest = stripStyleWord(rest, &style) orelse break;
        }
        return r;
    }

    fn variants(r: *const Request) []const Reading {
        return r.readings[0..r.count];
    }

    fn family(r: *const Request, v: Reading) []const u8 {
        return r.buffer[0..v.len];
    }

    fn matches(r: *const Request, face: *const sfnt.Face) bool {
        var buffer: [1024]u8 = undefined;
        const hashes = hashNames(face.names(&buffer));
        for (r.variants(), 0..) |v, k| {
            const h = hash(r.family(v));
            if (std.mem.findScalar(u64, hashes[0..if (k == 0) 4 else 2], h) != null) return true;
        }
        return false;
    }
};

pub const SplitName = struct { family: []const u8, words: []const u8 };

/// Splits "Times New Roman Bold Italic" into the family and the style words at its end.
pub fn splitStyle(name: []const u8) SplitName {
    var end = name.len;
    var style: Style = .{};
    while (true) {
        const rest = std.mem.trimEnd(u8, name[0..end], " -_:");
        var at = rest.len;
        while (at > 0 and std.mem.findScalar(u8, " -_:", rest[at - 1]) == null) at -= 1;
        var buffer: [128]u8 = undefined;
        var word = normalize(rest[at..], &buffer);
        while (stripStyleWord(word, &style)) |shorter| word = shorter;
        if (at == 0 or word.len > 0) return .{ .family = rest, .words = name[end..] };
        end = at;
    }
}

/// Whether two names are the same apart from case, spaces and punctuation.
pub fn sameName(a: []const u8, b: []const u8) bool {
    var buffers: [2][128]u8 = undefined;
    return std.mem.eql(u8, normalize(a, &buffers[0]), normalize(b, &buffers[1]));
}

const StyleWord = struct { []const u8, enum { weight, width, italic, nothing }, u16 };

/// Longer words come before words they end with.
const style_words = [_]StyleWord{
    .{ "extralight", .weight, 200 },  .{ "ultralight", .weight, 200 },  .{ "semilight", .weight, 350 },
    .{ "light", .weight, 300 },       .{ "thin", .weight, 100 },        .{ "regular", .weight, 400 },
    .{ "normal", .weight, 400 },      .{ "book", .weight, 400 },        .{ "medium", .weight, 500 },
    .{ "semibold", .weight, 600 },    .{ "demibold", .weight, 600 },    .{ "extrabold", .weight, 800 },
    .{ "ultrabold", .weight, 800 },   .{ "bold", .weight, 700 },        .{ "black", .weight, 900 },
    .{ "heavy", .weight, 900 },       .{ "italic", .italic, 1 },        .{ "oblique", .italic, 1 },
    .{ "ultracondensed", .width, 1 }, .{ "extracondensed", .width, 2 }, .{ "semicondensed", .width, 4 },
    .{ "condensed", .width, 3 },      .{ "narrow", .width, 3 },         .{ "semiexpanded", .width, 6 },
    .{ "extraexpanded", .width, 8 },  .{ "ultraexpanded", .width, 9 },  .{ "expanded", .width, 7 },
    .{ "wght", .nothing, 0 },         .{ "wdth", .nothing, 0 },         .{ "vf", .nothing, 0 },
};

/// Removes one style word from the end of a normalized name and applies it. Null if there is none.
fn stripStyleWord(name: []const u8, style: *Style) ?[]const u8 {
    for (style_words) |w| {
        const text, const kind, const value = w;
        if (!std.mem.endsWith(u8, name, text)) continue;
        switch (kind) {
            .weight => style.weight = value,
            .width => style.width = value,
            .italic => style.italic = true,
            .nothing => {},
        }
        return name[0 .. name.len - text.len];
    }
    return null;
}

/// Family, legacy family, full name and PostScript name.
fn hashNames(names: sfnt.Names) [4]u64 {
    return .{ hashName(names.family), hashName(names.legacy_family), hashName(names.full), hashName(names.postscript) };
}

// Index

/// A string in the index's string table.
const Text = extern struct { at: u32, len: u32 };

const IndexDir = extern struct { path: Text, modified: i64, is_root: u32, reserved: u32 = 0 };

/// One installed font.
pub const Entry = extern struct {
    /// See `hashNames`. Zero for a name the font does not have.
    names: [4]u64,
    basic: [4]u64,
    plane1: u64,
    /// File name within the directory.
    name: Text,
    dir: u32,
    /// Position in a collection.
    face: u32,
    weight: u16,
    width: u16,
    italic: u32,

    fn style(e: Entry) Style {
        return .{ .weight = e.weight, .width = e.width, .italic = e.italic != 0 };
    }
    fn coverage(e: Entry) sfnt.Coverage {
        return .{ .basic = @bitCast(e.basic), .plane1 = e.plane1 };
    }
};

const Header = extern struct {
    magic: u64 = magic_number,
    /// Of everything after the header.
    checksum: u64,
    dirs: u32,
    entries: u32,
    strings: u32,
    reserved: u32 = 0,

    /// Changes with the layout of the file and the meaning of its fields.
    const magic_number: u64 = 0x6d706c6f_74666e31;
};

/// The index file, used in place.
pub const Index = struct {
    dirs: []const IndexDir,
    entries: []const Entry,
    strings: []const u8,

    fn parse(bytes: []align(8) const u8) ?Index {
        const n = @sizeOf(Header);
        if (bytes.len < n) return null;
        const header: *const Header = @ptrCast(bytes[0..n]);
        if (header.magic != Header.magic_number) return null;
        const entries_at = n + @as(usize, header.dirs) * @sizeOf(IndexDir);
        const strings_at = entries_at + @as(usize, header.entries) * @sizeOf(Entry);
        if (strings_at + header.strings != bytes.len) return null;
        if (std.hash.Wyhash.hash(0, bytes[n..]) != header.checksum) return null;
        return .{
            .dirs = @ptrCast(@alignCast(bytes[n..entries_at])),
            .entries = @ptrCast(@alignCast(bytes[entries_at..strings_at])),
            .strings = bytes[strings_at..],
        };
    }

    fn string(x: *const Index, t: Text) ?[]const u8 {
        if (t.at > x.strings.len or t.len > x.strings.len - t.at) return null;
        return x.strings[t.at..][0..t.len];
    }

    fn path(x: *const Index, gpa: Allocator, e: Entry) Allocator.Error!?[]const u8 {
        if (e.dir >= x.dirs.len) return null;
        const dir = x.string(x.dirs[e.dir].path) orelse return null;
        const name = x.string(e.name) orelse return null;
        return try std.fs.path.join(gpa, &.{ dir, name });
    }

    /// The font whose own full name is the request, or the closest style of the family.
    fn match(x: *const Index, request: *const Request) ?Entry {
        for (request.variants(), 0..) |v, k| {
            const h = hash(request.family(v));
            var best: ?*const Entry = null;
            var best_distance: u32 = std.math.maxInt(u32);
            for (x.entries) |*e| {
                const is_family = e.names[0] == h or e.names[1] == h;
                const is_full = k == 0 and (e.names[2] == h or e.names[3] == h);
                if (!is_family and !is_full) continue;
                const d = if (is_full) 0 else e.style().distance(v.style);
                if (d < best_distance) {
                    best = e;
                    best_distance = d;
                }
            }
            if (best) |e| return e.*;
        }
        return null;
    }

    const Builder = struct {
        gpa: Allocator,
        dirs: std.ArrayList(IndexDir) = .empty,
        entries: std.ArrayList(Entry) = .empty,
        strings: std.ArrayList(u8) = .empty,

        fn addString(b: *Builder, text: []const u8) Allocator.Error!Text {
            const at = b.strings.items.len;
            try b.strings.appendSlice(b.gpa, text);
            return .{ .at = @intCast(at), .len = @intCast(text.len) };
        }

        fn addFile(b: *Builder, io: Io, dir: Dir, dir_index: u32, name: []const u8) Allocator.Error!void {
            var map = mapping(io, dir, name) orelse return;
            defer map.destroy(io);
            var stored: ?Text = null;
            for (0..sfnt.faceCount(map.memory)) |k| {
                const face = sfnt.Face.open(map.memory, @intCast(k)) catch continue;
                const coverage = face.cmap.coverage();
                if (coverage.basic == 0 and coverage.plane1 == 0) continue;
                var buffer: [1024]u8 = undefined;
                const style = face.style();
                if (stored == null) stored = try b.addString(name);
                try b.entries.append(b.gpa, .{
                    .names = hashNames(face.names(&buffer)),
                    .basic = @bitCast(coverage.basic),
                    .plane1 = coverage.plane1,
                    .name = stored.?,
                    .dir = dir_index,
                    .face = @intCast(k),
                    .weight = style.weight,
                    .width = style.width,
                    .italic = @intFromBool(style.italic),
                });
            }
        }

        fn finish(b: *Builder) Allocator.Error![]align(8) const u8 {
            const n = @sizeOf(Header);
            const dirs = std.mem.sliceAsBytes(b.dirs.items);
            const entries = std.mem.sliceAsBytes(b.entries.items);
            const bytes = try b.gpa.alignedAlloc(u8, .@"8", n + dirs.len + entries.len + b.strings.items.len);
            @memcpy(bytes[n..][0..dirs.len], dirs);
            @memcpy(bytes[n + dirs.len ..][0..entries.len], entries);
            @memcpy(bytes[n + dirs.len + entries.len ..], b.strings.items);
            const header: Header = .{
                .checksum = std.hash.Wyhash.hash(0, bytes[n..]),
                .dirs = @intCast(b.dirs.items.len),
                .entries = @intCast(b.entries.items.len),
                .strings = @intCast(b.strings.items.len),
            };
            @memcpy(bytes[0..n], std.mem.asBytes(&header));
            return bytes;
        }
    };
};

/// The font files below the roots.
const Listing = struct {
    dirs: std.ArrayList(Directory) = .empty,
    /// Grouped by directory, in the order of `dirs`.
    files: std.ArrayList(File) = .empty,

    const Directory = struct { path: []const u8, depth: u32, is_root: bool, modified: i64 = -1 };
    const File = struct {
        dir: u32,
        name: []const u8,

        fn lessThan(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };

    fn make(s: *System) Allocator.Error!Listing {
        var l: Listing = .{};
        for (s.roots) |root| try l.dirs.append(s.gpa, .{ .path = root, .depth = 0, .is_root = true });
        // The list grows while it is read.
        var k: usize = 0;
        while (k < l.dirs.items.len) : (k += 1) try l.addDirectory(s, k);
        return l;
    }

    fn addDirectory(l: *Listing, s: *System, k: usize) Allocator.Error!void {
        const io = s.io;
        const d = l.dirs.items[k];
        var dir = Dir.cwd().openDir(io, d.path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        // Taken before the names are read, so a later change always shows.
        l.dirs.items[k].modified = nanoseconds(dir.stat(io) catch return);
        var buffer: [16 << 10]u8 align(@alignOf(usize)) = undefined;
        var reader: Dir.Reader = .init(dir, &buffer);
        while (reader.next(io) catch null) |entry| {
            if (l.files.items.len >= max_files or entry.name.len == 0 or entry.name[0] == '.') continue;
            const is_font = isFontName(entry.name);
            const kind = switch (entry.kind) {
                .file, .directory => entry.kind,
                else => (dir.statFile(io, entry.name, .{}) catch continue).kind,
            };
            if (kind == .file and is_font) {
                try l.files.append(s.gpa, .{ .dir = @intCast(k), .name = try s.gpa.dupe(u8, entry.name) });
            } else if (kind == .directory and d.depth < max_dir_depth and l.dirs.items.len < max_dirs) {
                const path_ = try std.fs.path.join(s.gpa, &.{ d.path, entry.name });
                try l.dirs.append(s.gpa, .{ .path = path_, .depth = d.depth + 1, .is_root = false });
            }
        }
    }

    fn path(l: *const Listing, gpa: Allocator, file: File) Allocator.Error![]const u8 {
        return std.fs.path.join(gpa, &.{ l.dirs.items[file.dir].path, file.name });
    }

    fn isFontName(name: []const u8) bool {
        if (name.len < 5) return false;
        for ([_][]const u8{ ".ttf", ".otf", ".ttc", ".otc" }) |ending| {
            if (std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ending)) return true;
        }
        return false;
    }
};

// Places

fn fontDirectories(gpa: Allocator, environ: *const Environ.Map) Allocator.Error![]const []const u8 {
    var list: Roots = .{ .gpa = gpa };
    const home = environ.get("HOME");
    switch (builtin.os.tag) {
        .windows => {
            try list.add(environ.get("LOCALAPPDATA"), "Microsoft\\Windows\\Fonts");
            try list.add(environ.get("WINDIR") orelse "C:\\Windows", "Fonts");
        },
        .macos => {
            try list.add(home, "Library/Fonts");
            try list.add("/Library/Fonts", "");
            try list.add("/System/Library/Fonts", "");
        },
        else => {
            try list.add(environ.get("XDG_DATA_HOME"), "fonts");
            try list.add(home, ".local/share/fonts");
            try list.add(home, ".fonts");
            var dirs = std.mem.tokenizeScalar(u8, environ.get("XDG_DATA_DIRS") orelse "", ':');
            while (dirs.next()) |d| try list.add(d, "fonts");
            try list.add("/usr/local/share", "fonts");
            try list.add("/usr/share", "fonts");
            try list.add("/run/current-system/sw/share/X11", "fonts");
        },
    }
    return list.paths.items;
}

const Roots = struct {
    gpa: Allocator,
    paths: std.ArrayList([]const u8) = .empty,

    /// Relative directories and repeated ones are left out.
    fn add(r: *Roots, base: ?[]const u8, sub: []const u8) Allocator.Error!void {
        const b = base orelse return;
        if (!std.fs.path.isAbsolute(b) or b.len + sub.len >= max_path or r.paths.items.len == 64) return;
        const path = try std.fs.path.join(r.gpa, &.{ std.mem.trimEnd(u8, b, std.fs.path.sep_str), sub });
        for (r.paths.items) |p| if (std.mem.eql(u8, p, path)) return;
        try r.paths.append(r.gpa, path);
    }
};

fn cachePath(gpa: Allocator, environ: *const Environ.Map) Allocator.Error!?[]const u8 {
    const base: ?[]const u8, const sub: []const u8 = switch (builtin.os.tag) {
        .windows => .{ environ.get("LOCALAPPDATA"), "" },
        .macos => .{ environ.get("HOME"), "Library/Caches" },
        else => if (environ.get("XDG_CACHE_HOME")) |x| .{ x, "" } else .{ environ.get("HOME"), ".cache" },
    };
    const b = base orelse return null;
    if (!std.fs.path.isAbsolute(b) or b.len >= max_path) return null;
    return try std.fs.path.join(gpa, &.{ b, sub, "mplot", "fonts.index" });
}

/// Where well-known families are on common systems. `files` lists names for regular, bold, italic and bold italic.
const KnownFamily = struct {
    key: []const u8,
    /// Directories below `known_roots`.
    places: []const []const u8,
    files: []const [4][]const u8,
};

const known_roots: []const []const u8 = switch (builtin.os.tag) {
    .windows => &.{"C:\\Windows\\Fonts\\"},
    .macos => &.{ "/System/Library/Fonts/Supplemental/", "/System/Library/Fonts/", "/Library/Fonts/" },
    else => &.{"/usr/share/fonts/"},
};

const known_families: []const KnownFamily = switch (builtin.os.tag) {
    .windows => &.{
        .{ .key = "arial", .places = &.{""}, .files = &.{.{ "arial.ttf", "arialbd.ttf", "ariali.ttf", "arialbi.ttf" }} },
        .{ .key = "timesnewroman", .places = &.{""}, .files = &.{.{ "times.ttf", "timesbd.ttf", "timesi.ttf", "timesbi.ttf" }} },
        .{ .key = "couriernew", .places = &.{""}, .files = &.{.{ "cour.ttf", "courbd.ttf", "couri.ttf", "courbi.ttf" }} },
        .{ .key = "segoeui", .places = &.{""}, .files = &.{.{ "segoeui.ttf", "segoeuib.ttf", "segoeuii.ttf", "segoeuiz.ttf" }} },
        .{ .key = "calibri", .places = &.{""}, .files = &.{.{ "calibri.ttf", "calibrib.ttf", "calibrii.ttf", "calibriz.ttf" }} },
        .{ .key = "verdana", .places = &.{""}, .files = &.{.{ "verdana.ttf", "verdanab.ttf", "verdanai.ttf", "verdanaz.ttf" }} },
        .{ .key = "segoeuisymbol", .places = &.{""}, .files = &.{.{ "seguisym.ttf", "", "", "" }} },
    },
    .macos => &.{
        .{ .key = "arial", .places = &.{""}, .files = &.{.{ "Arial.ttf", "Arial Bold.ttf", "Arial Italic.ttf", "Arial Bold Italic.ttf" }} },
        .{ .key = "helvetica", .places = &.{""}, .files = &.{.{ "Helvetica.ttc", "", "", "" }} },
        .{ .key = "timesnewroman", .places = &.{""}, .files = &.{.{ "Times New Roman.ttf", "Times New Roman Bold.ttf", "Times New Roman Italic.ttf", "Times New Roman Bold Italic.ttf" }} },
        .{ .key = "couriernew", .places = &.{""}, .files = &.{.{ "Courier New.ttf", "Courier New Bold.ttf", "Courier New Italic.ttf", "Courier New Bold Italic.ttf" }} },
        .{ .key = "verdana", .places = &.{""}, .files = &.{.{ "Verdana.ttf", "Verdana Bold.ttf", "Verdana Italic.ttf", "Verdana Bold Italic.ttf" }} },
        .{ .key = "arialunicodems", .places = &.{""}, .files = &.{.{ "Arial Unicode.ttf", "", "", "" }} },
        .{ .key = "applesymbols", .places = &.{""}, .files = &.{.{ "Apple Symbols.ttf", "", "", "" }} },
    },
    else => &.{
        .{
            .key = "notosans",
            .places = &.{ "noto", "truetype/noto", "google-noto", "google-noto-vf", "truetype" },
            .files = &.{
                .{ "NotoSans-Regular.ttf", "NotoSans-Bold.ttf", "NotoSans-Italic.ttf", "NotoSans-BoldItalic.ttf" },
                .{ "NotoSans[wght].ttf", "", "NotoSans-Italic[wght].ttf", "" },
            },
        },
        .{
            .key = "dejavusans",
            .places = &.{ "TTF", "truetype/dejavu", "dejavu-sans-fonts", "dejavu", "truetype" },
            .files = &.{.{ "DejaVuSans.ttf", "DejaVuSans-Bold.ttf", "DejaVuSans-Oblique.ttf", "DejaVuSans-BoldOblique.ttf" }},
        },
        .{
            .key = "liberationsans",
            .places = &.{ "liberation", "truetype/liberation", "liberation-sans", "truetype/liberation2", "liberation-sans-fonts", "truetype" },
            .files = &.{.{ "LiberationSans-Regular.ttf", "LiberationSans-Bold.ttf", "LiberationSans-Italic.ttf", "LiberationSans-BoldItalic.ttf" }},
        },
        .{
            .key = "liberationserif",
            .places = &.{ "liberation", "truetype/liberation", "liberation-serif", "truetype/liberation2", "liberation-serif-fonts", "truetype" },
            .files = &.{.{ "LiberationSerif-Regular.ttf", "LiberationSerif-Bold.ttf", "LiberationSerif-Italic.ttf", "LiberationSerif-BoldItalic.ttf" }},
        },
        .{
            .key = "liberationmono",
            .places = &.{ "liberation", "truetype/liberation", "liberation-mono", "truetype/liberation2", "liberation-mono-fonts", "truetype" },
            .files = &.{.{ "LiberationMono-Regular.ttf", "LiberationMono-Bold.ttf", "LiberationMono-Italic.ttf", "LiberationMono-BoldItalic.ttf" }},
        },
        .{
            .key = "arial",
            .places = &.{ "TTF", "truetype/msttcorefonts", "msttcore", "truetype" },
            .files = &.{
                .{ "Arial.ttf", "Arial_Bold.ttf", "Arial_Italic.ttf", "Arial_Bold_Italic.ttf" },
                .{ "arial.ttf", "arialbd.ttf", "ariali.ttf", "arialbi.ttf" },
                .{ "Arial.TTF", "Arialbd.TTF", "Ariali.TTF", "Arialbi.TTF" },
            },
        },
        .{
            .key = "timesnewroman",
            .places = &.{ "TTF", "truetype/msttcorefonts", "msttcore", "truetype" },
            .files = &.{
                .{ "Times_New_Roman.ttf", "Times_New_Roman_Bold.ttf", "Times_New_Roman_Italic.ttf", "Times_New_Roman_Bold_Italic.ttf" },
                .{ "times.ttf", "timesbd.ttf", "timesi.ttf", "timesbi.ttf" },
                .{ "Times.TTF", "Timesbd.TTF", "Timesi.TTF", "Timesbi.TTF" },
            },
        },
        .{
            .key = "couriernew",
            .places = &.{ "TTF", "truetype/msttcorefonts", "msttcore", "truetype" },
            .files = &.{
                .{ "Courier_New.ttf", "Courier_New_Bold.ttf", "Courier_New_Italic.ttf", "Courier_New_Bold_Italic.ttf" },
                .{ "cour.ttf", "courbd.ttf", "couri.ttf", "courbi.ttf" },
            },
        },
        .{
            .key = "notosansmath",
            .places = &.{ "noto", "truetype/noto", "google-noto" },
            .files = &.{.{ "NotoSansMath-Regular.ttf", "", "", "" }},
        },
        .{
            .key = "notosanssymbols",
            .places = &.{ "noto", "truetype/noto", "google-noto" },
            .files = &.{.{ "NotoSansSymbols-Regular.ttf", "", "", "" }},
        },
        .{
            .key = "notosanssymbols2",
            .places = &.{ "noto", "truetype/noto", "google-noto" },
            .files = &.{.{ "NotoSansSymbols2-Regular.ttf", "", "", "" }},
        },
    },
};

test "an index is read back, and a damaged one is not used" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var b: Index.Builder = .{ .gpa = gpa };
    try b.dirs.append(gpa, .{ .path = try b.addString("/fonts"), .modified = 7, .is_root = 1 });
    for ([_][]const u8{ "a.ttf", "b.ttf" }, [_]u16{ 400, 700 }) |name, weight| {
        try b.entries.append(gpa, .{
            .names = .{ hashName("My Font"), 0, 0, 0 },
            .basic = @splat(1),
            .plane1 = 0,
            .name = try b.addString(name),
            .dir = 0,
            .face = 0,
            .weight = weight,
            .width = 5,
            .italic = 0,
        });
    }
    const bytes = try b.finish();
    const index = Index.parse(bytes).?;
    const bold = index.match(&.parse("my-font bold")).?;
    try std.testing.expectEqualStrings("/fonts" ++ std.fs.path.sep_str ++ "b.ttf", (try index.path(gpa, bold)).?);
    try std.testing.expectEqual(null, index.match(&.parse("Other")));

    for (0..bytes.len) |n| {
        const copy = try gpa.alignedAlloc(u8, .@"8", bytes.len);
        @memcpy(copy, bytes);
        try std.testing.expectEqual(null, Index.parse(copy[0..n]));
        copy[n] ^= 0x10;
        // The reserved field of the header is the only part that does not count.
        const reserved = @offsetOf(Header, "reserved");
        if (n < reserved or n >= reserved + 4) try std.testing.expectEqual(null, Index.parse(copy));
    }
    // An entry that points outside the strings has no path.
    var outside = bold;
    outside.name.at = std.math.maxInt(u32);
    try std.testing.expectEqual(null, try index.path(gpa, outside));
    outside.dir = 1;
    try std.testing.expectEqual(null, try index.path(gpa, outside));
}

test "saving the index makes at most two directories" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const near = try std.fs.path.join(gpa, &.{ root, "cache", "mplot", "fonts.index" });
    try System.save(io, near, "text");
    try std.testing.expectEqualStrings("text", try Dir.cwd().readFileAlloc(io, near, gpa, .unlimited));
    const far = try std.fs.path.join(gpa, &.{ root, "x", "cache", "mplot", "fonts.index" });
    try std.testing.expectError(error.FileNotFound, System.save(io, far, "text"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "x", .{}));
    if (builtin.os.tag == .linux) {
        if (System.save(io, "/proc/mplot/fonts.index", "text")) |_| return error.TestUnexpectedResult else |_| {}
    }
}
