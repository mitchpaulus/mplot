//! Inner loops of the PNG encoder: checksums, row filters and match finding. Whole loops over buffers,
//! no allocation and no errors. Results do not depend on the vector width.
const std = @import("std");

const lanes = std.simd.suggestVectorLength(u8) orelse 1;
const Bytes = @Vector(lanes, u8);
const Mask = @Int(.unsigned, lanes);

inline fn load(p: [*]const u8) Bytes {
    return p[0..lanes].*;
}

inline fn word(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}

// ---- Tokens ----

/// A token is a literal byte, `near1` or `near3` plus length - 3 for a match at distance 1 or 3, any other match,
/// or a repeated match of 258 bytes at distance 1.
pub const match_flag: u32 = 1 << 31;
pub const run_flag: u32 = 1 << 30;
pub const near1 = 256;
pub const near3 = 512;
pub const near_end = 768;
pub const max_match = 258;
pub const max_distance = 32768;
/// Most bytes that `tokenize` takes at a time.
pub const step = 1 << 14;

/// Appends a match of any length, as pieces of at most 258 bytes. Returns the new token count.
pub inline fn addMatch(tokens: [*]u32, count: usize, length: usize, distance: usize) usize {
    var n = count;
    var rest = length;
    if (distance == 1 and rest >= max_match) {
        // A tail of 1 or 2 bytes cannot be a match of its own.
        var times = rest / max_match;
        const tail = rest % max_match;
        if (tail != 0 and tail < 3) times -= 1;
        if (times > 0) {
            tokens[n] = run_flag | @as(u32, @intCast(times));
            n += 1;
        }
        rest -= times * max_match;
    }
    while (rest > 0) {
        const piece = if (rest <= max_match) rest else if (rest < max_match + 3) rest - 3 else max_match;
        tokens[n] = near(distance) + @as(u32, @intCast(piece));
        n += 1;
        rest -= piece;
    }
    return n;
}

/// The token for a match at distance 1 or 3, without its length.
inline fn near(distance: usize) u32 {
    return if (distance == 1) near1 - 3 else near3 - 3;
}

const hash_bits = 12;

/// Searches for earlier occurrences, less often where they are rare or save little. In noisy images with few
/// colors, runs and a good code for the literals are nearly as small alone.
pub const Finder = extern struct {
    /// The last two positions of every hash, newest first. Values below the base are from older buffers.
    table: [2 << hash_bits]u32,
    /// Goes up with every search in vain and down with every bit that a match saves.
    misses: u32,

    const most_misses = 1 << 12;
    /// For this many misses, one more position is left out after a search in vain.
    const patience = 32;

    pub fn clear(f: *Finder) void {
        @memset(&f.table, 0);
        f.restart();
    }

    /// Makes the tokens of what follows independent of the data before.
    pub fn restart(f: *Finder) void {
        f.misses = 0;
    }
};

/// Splits `src[start..to]`, at most `step` bytes, into tokens. Matches may start anywhere in `src[0..to]`.
/// Pixels have `pixel` bytes, 1 or 3, and one of them starts at `origin`, which is not after `start`.
/// Positions in the finder's table are `base` more than in `src`. Writes at most one token per byte and returns
/// the new token count.
pub fn tokenize(src: [*]const u8, origin: usize, start: usize, to: usize, pixel: usize, finder: *Finder, base: u32, tokens: [*]u32, token_count: usize) usize {
    var n = token_count;
    var from = start;
    // Less than four bytes cannot be a run, and are too few for a match.
    const plain = if (to - start < 4) to else pixel;
    while (from < to and from < plain) : (from += 1) {
        tokens[n] = src[from];
        n += 1;
    }
    if (from == to) return n;
    var starts: [step / 64]u64 = undefined;
    const words = markStarts(&starts, src + from, to - from, pixel);
    return switch (pixel) {
        1 => search(1, src, origin, from, to, starts[0..words], finder, base, tokens, n),
        else => search(3, src, origin, from, to, starts[0..words], finder, base, tokens, n),
    };
}

/// Sets a bit for every byte but those that continue a run: four or more bytes that are each equal to the one
/// a pixel before. Returns the number of words. The first bit is always set.
fn markStarts(starts: [*]u64, p: [*]const u8, len: usize, pixel: usize) usize {
    const words = (len + 63) / 64;
    var now = equalMask(p, p - pixel, len);
    var four_before: u64 = 0;
    var run_before: u64 = 0;
    for (starts[0..words], 1..) |*word_starts, w| {
        const done = w * 64;
        const next = if (done < len) equalMask(p + done, p + done - pixel, len - done) else 0;
        // Where four in a row begin, and all bytes they cover.
        const four = now & (now >> 1 | next << 63) & (now >> 2 | next << 62) & (now >> 3 | next << 61);
        const run = four | (four << 1 | four_before >> 63) | (four << 2 | four_before >> 62) | (four << 3 | four_before >> 61);
        word_starts.* = ~run | ~(run << 1 | run_before >> 63);
        now = next;
        four_before = four;
        run_before = run;
    }
    if (len % 64 != 0) starts[words - 1] &= (@as(u64, 1) << @intCast(len % 64)) - 1;
    return words;
}

/// A bit for each of the first 64 bytes that is equal in `a` and `b`, and none from `len` on.
inline fn equalMask(a: [*]const u8, b: [*]const u8, len: usize) u64 {
    const V = @Vector(16, u8);
    var mask: u64 = 0;
    var i: usize = 0;
    while (i < 64 and i + 16 <= len) : (i += 16) {
        const same: u16 = @bitCast(@as(V, a[i..][0..16].*) == @as(V, b[i..][0..16].*));
        mask |= @as(u64, same) << @intCast(i);
    }
    while (i < 64 and i < len) : (i += 1) mask |= @as(u64, @intFromBool(a[i] == b[i])) << @intCast(i);
    return mask;
}

/// What a literal or a run is assumed to cost, in bits.
const token_bits = 5;

const Match = struct {
    length: usize = 0,
    distance: usize = 1,

    /// Bits saved compared to the literals and runs at `at`, which may be negative.
    inline fn gain(m: Match, starts: []const u64, at: usize) i32 {
        if (m.length == 0) return 0;
        const cost = 10 + @as(i32, std.math.log2_int(usize, m.distance));
        return @as(i32, @intCast(countStarts(starts, at, at + m.length) * token_bits)) - cost;
    }
};

/// Set bits from `from` to `to - 1`, for `from` < `to`.
inline fn countStarts(starts: []const u64, from: usize, to: usize) usize {
    const first = from / 64;
    const last = (to - 1) / 64;
    const low = @as(u64, std.math.maxInt(u64)) << @intCast(from % 64);
    const high = @as(u64, std.math.maxInt(u64)) >> @intCast(63 - (to - 1) % 64);
    if (first == last) return @popCount(starts[first] & low & high);
    var sum: usize = @popCount(starts[first] & low) + @popCount(starts[last] & high);
    for (starts[first + 1 .. last]) |w| sum += @popCount(w);
    return sum;
}

/// Bytes from `i` to the next set bit, or to the end.
inline fn untilStart(starts: []const u64, i: usize, len: usize) usize {
    var w = i / 64;
    // Two shifts, because one of 64 is not possible.
    var mask = starts[w] >> @intCast(i % 64) >> 1;
    if (mask != 0) return 1 + @ctz(mask);
    while (true) {
        w += 1;
        if (w == starts.len) return len - i;
        mask = starts[w];
        if (mask != 0) return w * 64 + @ctz(mask) - i;
    }
}

/// Literals, runs, and matches where they are cheaper.
fn search(comptime pixel: usize, src: [*]const u8, origin: usize, from: usize, to: usize, starts: []const u64, finder: *Finder, base: u32, tokens: [*]u32, token_count: usize) usize {
    var n = token_count;
    var i = from;
    // End of the last run or match.
    var fresh = from;
    var misses = finder.misses;
    defer finder.misses = misses;
    var skip: u32 = 0;
    while (i < to) {
        const length = untilStart(starts, i - from, to - from);
        if (length > 2) {
            n = addMatch(tokens, n, length, pixel);
            i += length;
            fresh = i;
            continue;
        }
        if (skip > 0) {
            skip -= 1;
        } else if (i + 8 <= to and (pixel == 1 or i == fresh or (i - origin) % 3 == 0)) {
            const m = find(src, i, to, pixel, &finder.table, base);
            const gain = m.gain(starts, i - from);
            if (gain > 0) {
                tokens[n] = match_flag | @as(u32, @intCast(m.length - 3)) << 16 | @as(u32, @intCast(m.distance - 1));
                n += 1;
                i += m.length;
                fresh = i;
                misses -|= 2 * @as(u32, @intCast(gain));
                continue;
            }
            misses = @min(misses + 1, Finder.most_misses);
            skip = misses / Finder.patience;
        }
        tokens[n] = src[i];
        n += 1;
        i += 1;
    }
    return n;
}

/// The longer match of the last two positions with the same hash, and adds this one. Reads 8 bytes at `i`.
inline fn find(src: [*]const u8, i: usize, to: usize, pixel: usize, table: *[2 << hash_bits]u32, base: u32) Match {
    // At least 8 indexes or two RGB pixels: shorter matches rarely pay.
    const unused: u6 = if (pixel == 1) 0 else 16;
    const v = std.mem.readInt(u64, src[i..][0..8], .little) << unused;
    const slot = table[2 * ((v *% 0x9E3779B185EBCA87) >> (64 - hash_bits)) ..][0..2];
    const found = slot.*;
    slot.* = .{ base + @as(u32, @intCast(i)), found[0] };
    var best: Match = .{};
    inline for (found) |candidate| {
        if (best.length >= 16) break;
        const at = candidate -% base;
        const usable = candidate >= base and i - at <= max_distance;
        if (usable and std.mem.readInt(u64, src[at..][0..8], .little) << unused == v) {
            const length = equalBytes(src + i, src + at, @min(to - i, max_match));
            if (length > best.length) best = .{ .length = length, .distance = i - at };
        }
    }
    return best;
}

/// Number of equal bytes at the start of `a` and `b`, which may overlap.
pub inline fn equalBytes(a: [*]const u8, b: [*]const u8, len: usize) usize {
    var i: usize = 0;
    while (i + lanes <= len) : (i += lanes) {
        const same: Mask = @bitCast(load(a + i) == load(b + i));
        if (same != std.math.maxInt(Mask)) return i + @ctz(~same);
    }
    while (i < len and a[i] == b[i]) i += 1;
    return i;
}

/// Number of zero bytes at the start.
pub fn leadingZeros(p: [*]const u8, len: usize) usize {
    var i: usize = 0;
    while (i + lanes <= len) : (i += lanes) {
        const same: Mask = @bitCast(load(p + i) == @as(Bytes, @splat(0)));
        if (same != std.math.maxInt(Mask)) return i + @ctz(~same);
    }
    while (i < len and p[i] == 0) i += 1;
    return i;
}

/// Number of zero bytes at the end.
pub fn trailingZeros(p: [*]const u8, len: usize) usize {
    var i = len;
    while (i >= lanes) : (i -= lanes) {
        const same: Mask = @bitCast(load(p + i - lanes) == @as(Bytes, @splat(0)));
        if (same != std.math.maxInt(Mask)) return len - i + @clz(~same);
    }
    while (i > 0 and p[i - 1] == 0) i -= 1;
    return len - i;
}

// ---- Row filters ----

pub const RowCost = extern struct { plain: usize, up: usize };

/// Writes the difference of a row to the row above, and counts the positions where a pixel differs from the
/// one before it, in the plain row and in the difference. Runs are what compresses, so the one with fewer
/// breaks is the better filter. Pixels before the row count as zero.
pub fn differenceRow(dst: [*]u8, row: [*]const u8, above: [*]const u8, len: usize, pixel: usize) RowCost {
    return if (pixel == 1) differenceRowFor(1, dst, row, above, len) else differenceRowFor(3, dst, row, above, len);
}

fn differenceRowFor(comptime pixel: usize, dst: [*]u8, row: [*]const u8, above: [*]const u8, len: usize) RowCost {
    // Selects the vector that starts `pixel` bytes before the second of two neighbors.
    const back = comptime blk: {
        var order: [lanes]i32 = undefined;
        for (&order, 0..) |*o, i| o.* = if (i < pixel) ~@as(i32, @intCast(i)) else @intCast(i - pixel);
        break :blk order;
    };
    const turn = comptime blk: {
        var order: [lanes]i32 = undefined;
        for (&order, 0..) |*o, i| o.* = (i + lanes - pixel) % lanes;
        break :blk order;
    };
    var cost: RowCost = .{ .plain = 0, .up = 0 };
    // Last pixels of the vector before, turned to the front.
    var row_carry: Bytes = @splat(0);
    var up_carry: Bytes = @splat(0);
    var i: usize = 0;
    while (i + lanes <= len) : (i += lanes) {
        const r = load(row + i);
        const u = r -% load(above + i);
        dst[i..][0..lanes].* = u;
        cost.plain += @popCount(@as(Mask, @bitCast(r != @shuffle(u8, r, row_carry, back))));
        cost.up += @popCount(@as(Mask, @bitCast(u != @shuffle(u8, u, up_carry, back))));
        row_carry = @shuffle(u8, r, r, turn);
        up_carry = @shuffle(u8, u, u, turn);
    }
    while (i < len) : (i += 1) {
        dst[i] = row[i] -% above[i];
        cost.plain += @intFromBool(row[i] != if (i >= pixel) row[i - pixel] else 0);
        cost.up += @intFromBool(dst[i] != if (i >= pixel) dst[i - pixel] else 0);
    }
    return cost;
}

/// Drops the unused fourth byte of every pixel.
pub fn packRgb(dst: [*]u8, src: [*]const u32, n: usize) void {
    const shuffle: @Vector(16, i32) = .{ 0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14, -1, -1, -1, -1 };
    const zero: @Vector(16, u8) = @splat(0);
    var i: usize = 0;
    // Each store writes 4 bytes more than it fills, so the last pixels go one by one.
    while (i + 6 <= n) : (i += 4) {
        const v: @Vector(16, u8) = @as(*align(4) const [16]u8, @ptrCast(src + i)).*;
        dst[i * 3 ..][0..16].* = @shuffle(u8, v, zero, shuffle);
    }
    while (i < n) : (i += 1) {
        dst[i * 3] = @truncate(src[i]);
        dst[i * 3 + 1] = @truncate(src[i] >> 8);
        dst[i * 3 + 2] = @truncate(src[i] >> 16);
    }
}

// ---- Checksums ----

pub const Adler = extern struct {
    a: u32 = 1,
    b: u32 = 0,

    const prime = 65521;

    pub fn value(s: Adler) u32 {
        return s.b << 16 | s.a;
    }

    pub fn update(s: *Adler, data: [*]const u8, len: usize) void {
        const n = 16;
        const Sums = @Vector(n, u16);
        // With 22 vectors per block the sums of sums fit in 16 bits: 255 * 22 * 23 / 2.
        const block = 22;
        const weight: @Vector(n, u32) = std.simd.iota(u32, n);
        var i: usize = 0;
        while (i + n <= len) {
            const count: usize = @min(block, (len - i) / n);
            defer i += count * n;
            var sum: Sums = @splat(0);
            var sums: Sums = @splat(0);
            for (0..count) |k| {
                sum += @as(Sums, @as(@Vector(n, u8), data[i + k * n ..][0..n].*));
                sums += sum;
            }
            const total: @Vector(n, u32) = sum;
            const totals: @Vector(n, u32) = sums;
            s.b += s.a * @as(u32, @intCast(count * n)) + @reduce(.Add, totals) * n - @reduce(.Add, total * weight);
            s.a += @reduce(.Add, total);
            s.a %= prime;
            s.b %= prime;
        }
        if (i == len) return;
        for (data[i..len]) |v| {
            s.a += v;
            s.b += s.a;
        }
        s.a %= prime;
        s.b %= prime;
    }

    pub fn add(s: *Adler, v: u8) void {
        s.a = (s.a + v) % prime;
        s.b = (s.b + s.a) % prime;
    }

    /// Appends data of `length` bytes with its own checksum `next`.
    pub fn join(s: *Adler, next: Adler, length: u64) void {
        const a: u64 = s.a;
        s.b = @intCast((s.b + next.b + (length % prime) * (a + prime - 1)) % prime);
        s.a = @intCast((a + next.a + prime - 1) % prime);
    }

    /// `n` zero bytes.
    pub fn zeros(s: *Adler, n: u64) void {
        s.b = @intCast((s.b + (n % prime) * s.a) % prime);
    }
};

const crc_tables = blk: {
    @setEvalBranchQuota(100_000);
    var t: [8][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) 0xEDB88320 ^ (c >> 1) else c >> 1;
        t[0][i] = c;
    }
    for (1..8) |k| {
        for (0..256) |i| t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 0xff];
    }
    break :blk t;
};

/// Continues a CRC-32. Start with 0.
pub fn crc32(start: u32, data: [*]const u8, len: usize) u32 {
    const t = &crc_tables;
    var c = ~start;
    var i: usize = 0;
    while (i + 8 <= len) : (i += 8) {
        const v = std.mem.readInt(u64, data[i..][0..8], .little) ^ c;
        c = t[7][v & 0xff] ^ t[6][(v >> 8) & 0xff] ^ t[5][(v >> 16) & 0xff] ^ t[4][(v >> 24) & 0xff] ^
            t[3][(v >> 32) & 0xff] ^ t[2][(v >> 40) & 0xff] ^ t[1][(v >> 48) & 0xff] ^ t[0][v >> 56];
    }
    while (i < len) : (i += 1) c = t[0][(c ^ data[i]) & 0xff] ^ (c >> 8);
    return ~c;
}
