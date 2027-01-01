//! Deflate for plot images: long runs, and few distinct bytes in between.
//!
//! Data arrives as rows inside a buffer the caller keeps, which are searched for runs and, where it pays, for
//! earlier occurrences, and as counts of zero bytes, which cost the same whatever the count. Tokens are collected
//! into large blocks with Huffman codes of their own.
//!
//! The output is a part of a zlib stream that starts and ends on a byte. Parts can be made on different threads
//! and joined: `header`, the parts in order, `trailer` of their joined checksums.
const std = @import("std");
const kernel = @import("kernels/deflate.zig");
const hot = @import("kernels.zig");
const Allocator = std.mem.Allocator;

/// Tokens per block. Enough to make the code lengths cheap, and small enough to stay in the cache.
const block_tokens = 1 << 15;
/// Bytes handed to the match finder at a time, which is also the largest number of tokens it adds.
const step = kernel.step;
const token_room = block_tokens + step + 16;

const literal_codes = 286;
const distance_codes = 30;
const end_of_block = 256;

pub const Compressor = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    bits: u64 = 0,
    bit_count: u6 = 0,
    adler: kernel.Adler = .{},
    /// Bytes of input so far, without pending zeros.
    length: u64 = 0,
    tokens: []u32,
    count: usize = 0,
    /// Tokens in the blocks written so far. Together with `count` a measure of the work done.
    total_tokens: usize = 0,
    finder: *kernel.Finder,
    /// Zero bytes not yet turned into tokens.
    pending: u64 = 0,
    /// Whether the last byte before the pending zeros was a zero, so a match at distance 1 can follow.
    after_zero: bool = false,
    /// Value of position 0 of the current buffer in the finder's table. Smaller entries are from older buffers.
    base: u32 = 1,
    buffer_length: u32 = 0,

    pub fn init(gpa: Allocator) Allocator.Error!Compressor {
        const c: Compressor = .{
            .gpa = gpa,
            .tokens = try gpa.alloc(u32, token_room),
            .finder = try gpa.create(kernel.Finder),
        };
        c.finder.clear();
        return c;
    }

    /// Starts another part. The output of the one before stays valid.
    pub fn restart(c: *Compressor) void {
        c.out = .empty;
        c.adler = .{};
        c.length = 0;
        c.total_tokens = 0;
        c.after_zero = false;
        c.finder.restart();
    }

    pub fn zeros(c: *Compressor, n: u64) void {
        c.pending += n;
    }

    /// Forgets the buffer used so far. Call before the contents of the buffer change.
    pub fn newBuffer(c: *Compressor, length: usize) void {
        c.base += c.buffer_length;
        c.buffer_length = @intCast(length);
        if (c.base >= 1 << 31) {
            c.base = 1;
            c.finder.clear();
        }
    }

    /// Adds `buffer[from..to]`. Gaps between parts of the buffer must be zero bytes that were added with `zeros`,
    /// so that distances in the buffer are distances in the stream. A pixel starts at `from` and has `pixel` bytes,
    /// 1 or 3. The buffer is at most 1 GiB.
    pub fn bytes(c: *Compressor, buffer: []const u8, from: usize, to: usize, pixel: usize) Allocator.Error!void {
        // Zeros at both ends join the runs around this part.
        var start = from + hot.get().leadingZeros(buffer.ptr + from, to - from);
        c.pending += start - from;
        if (start == to) return;
        const end = to - hot.get().trailingZeros(buffer.ptr + start, to - start);
        try c.flushZeros();
        hot.get().updateAdler(&c.adler, buffer.ptr + start, end - start);
        c.length += end - start;
        c.pending = to - end;
        c.after_zero = false;
        while (start < end) {
            if (c.count >= block_tokens) try c.block(false);
            const stop = @min(start + step, end);
            c.count = hot.get().tokenize(buffer.ptr, from, start, stop, pixel, c.finder, c.base, c.tokens.ptr, c.count);
            start = stop;
        }
    }

    /// Adds one byte that is not in a buffer, such as the filter type of a row.
    pub fn byte(c: *Compressor, v: u8) Allocator.Error!void {
        if (v == 0) return c.zeros(1);
        try c.flushZeros();
        try c.literal(v);
        c.adler.add(v);
        c.length += 1;
        c.after_zero = false;
    }

    fn flushZeros(c: *Compressor) Allocator.Error!void {
        var n = c.pending;
        if (n == 0) return;
        c.pending = 0;
        c.adler.zeros(n);
        c.length += n;
        if (!c.after_zero) {
            try c.literal(0);
            n -= 1;
            c.after_zero = true;
        }
        while (n > 0) {
            if (n < 3) {
                try c.literal(0);
                n -= 1;
                continue;
            }
            const length = @min(n, 258 << 28);
            // Leave nothing behind that is too short to be a match.
            const now = if (n - length != 0 and n - length < 3) length - 3 else length;
            if (c.count >= block_tokens) try c.block(false);
            c.count = kernel.addMatch(c.tokens.ptr, c.count, now, 1);
            n -= now;
        }
    }

    fn literal(c: *Compressor, v: u8) Allocator.Error!void {
        if (c.count >= block_tokens) try c.block(false);
        c.tokens[c.count] = v;
        c.count += 1;
    }

    /// Ends the part on a byte boundary. The last part of a stream also ends the stream.
    pub fn finish(c: *Compressor, last: bool) Allocator.Error!Part {
        try c.flushZeros();
        if (last or c.count > 0) try c.block(last);
        try c.out.ensureUnusedCapacity(c.gpa, 16);
        if (!last) {
            // An empty stored block: its header, then the next byte boundary, then its length.
            var w: BitWriter = .{ .p = c.out.items.ptr + c.out.items.len, .bits = c.bits, .count = c.bit_count };
            w.put(0, 3);
            c.out.items.len = w.p - c.out.items.ptr;
            c.bits = w.bits;
            c.bit_count = w.count;
        }
        if (c.bit_count > 0) c.out.appendAssumeCapacity(@truncate(c.bits));
        c.bits = 0;
        c.bit_count = 0;
        if (!last) c.out.appendSliceAssumeCapacity(&.{ 0, 0, 0xff, 0xff });
        return .{ .data = c.out.items, .adler = c.adler, .length = c.length };
    }

    /// Writes the collected tokens as one block.
    fn block(c: *Compressor, last: bool) Allocator.Error!void {
        const tokens = c.tokens[0..c.count];
        c.total_tokens += c.count;
        c.count = 0;
        var literal_counts: [literal_codes]u32 = @splat(0);
        var distance_counts: [distance_codes]u32 = @splat(0);
        literal_counts[end_of_block] = 1;
        // Literals and matches at the usual distances are counted as tokens, without a branch for each kind.
        var small: [kernel.near_end]u32 = @splat(0);
        for (tokens) |t| {
            if (t < kernel.near_end) {
                small[t] += 1;
            } else if (t & kernel.match_flag != 0) {
                literal_counts[length_code[(t >> 16) & 0xff]] += 1;
                distance_counts[distanceCode(t & 0x7fff)] += 1;
            } else {
                literal_counts[285] += t & (kernel.run_flag - 1);
                distance_counts[0] += t & (kernel.run_flag - 1);
            }
        }
        for (literal_counts[0..256], small[0..256]) |*to, k| to.* = k;
        for (small[kernel.near1..][0..256], small[kernel.near3..][0..256], length_code) |k1, k3, code| {
            literal_counts[code] += k1 + k3;
            distance_counts[0] += k1;
            distance_counts[2] += k3;
        }

        var literals: Code(literal_codes) = .{};
        var distances: Code(distance_codes) = .{};
        literals.build(&literal_counts, 15);
        distances.build(&distance_counts, 15);
        var lengths: Header = .{};
        lengths.build(&literals.lengths, &distances.lengths);
        const extra = extraBits(&literal_counts, &distance_counts);
        const dynamic = lengths.bits + literals.cost(&literal_counts) + distances.cost(&distance_counts);
        const fixed = fixedCost(&literal_counts, &distance_counts);
        try c.out.ensureUnusedCapacity(c.gpa, @intCast((@min(dynamic, fixed) + extra) / 8 + 64));
        var w: BitWriter = .{ .p = c.out.items.ptr + c.out.items.len, .bits = c.bits, .count = c.bit_count };
        w.put(@intFromBool(last), 1);
        if (fixed <= dynamic) {
            w.put(1, 2);
            literals.setFixed();
            distances.setFixed();
        } else {
            w.put(2, 2);
            lengths.write(&w);
        }
        writeTokens(&w, tokens, &literals, &distances);
        w.put(literals.codes[end_of_block], literals.lengths[end_of_block]);
        c.out.items.len = w.p - c.out.items.ptr;
        c.bits = w.bits;
        c.bit_count = w.count;
    }
};

/// Compressed data of a part of the stream, and what is needed to join the checksums.
pub const Part = struct { data: []const u8, adler: kernel.Adler, length: u64 };

/// First bytes of a zlib stream.
pub const header = [2]u8{ 0x78, 0x01 };

/// Last bytes of a zlib stream made of the given parts.
pub fn trailer(parts: []const Part) [4]u8 {
    var sum: kernel.Adler = .{};
    for (parts) |p| sum.join(p.adler, p.length);
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, sum.value(), .big);
    return out;
}

/// Bits are collected in a word and stored eight bytes at a time; the caller reserves the room.
const BitWriter = struct {
    p: [*]u8,
    bits: u64,
    /// Less than 8 between calls.
    count: u6,

    /// At most 56 bits.
    inline fn put(w: *BitWriter, v: u64, n: u32) void {
        w.bits |= v << w.count;
        const total = @as(u32, w.count) + n;
        std.mem.writeInt(u64, w.p[0..8], w.bits, .little);
        w.p += total / 8;
        w.bits = if (total >= 64) 0 else w.bits >> @intCast(total & 56);
        w.count = @intCast(total & 7);
    }
};

/// Tokens in the table have no bits from here on, all others do.
const near_bits = std.math.ceilPowerOfTwoAssert(u32, kernel.near_end);

/// A token's codes and extra bits.
const Packed = packed struct(u64) { size: u8, bits: u56 };

fn writeTokens(writer: *BitWriter, tokens: []const u32, literals: *const Code(literal_codes), distances: *const Code(distance_codes)) void {
    var table: [kernel.near_end]Packed = undefined;
    for (table[0..256], literals.codes[0..256], literals.lengths[0..256]) |*e, code, size| e.* = .{ .bits = code, .size = size };
    for (0..256) |l| {
        const code = length_code[l];
        const extra = length_extra[code - 257];
        const size = @as(u32, literals.lengths[code]) + extra;
        const bits = literals.codes[code] | @as(u64, l - length_base[code - 257]) << @intCast(literals.lengths[code]);
        table[kernel.near1 + l] = .{ .bits = @intCast(bits | @as(u64, distances.codes[0]) << @intCast(size)), .size = @intCast(size + distances.lengths[0]) };
        table[kernel.near3 + l] = .{ .bits = @intCast(bits | @as(u64, distances.codes[2]) << @intCast(size)), .size = @intCast(size + distances.lengths[2]) };
    }
    var w = writer.*;
    defer writer.* = w;
    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        const t = tokens[i];
        // Most tokens are in the table, two in a row, and fit in one write.
        if (i + 1 < tokens.len and t | tokens[i + 1] < near_bits) {
            const a = table[t];
            const b = table[tokens[i + 1]];
            const size = @as(u32, a.size) + b.size;
            if (size <= 56) {
                w.put(a.bits | @as(u64, b.bits) << @intCast(a.size), size);
                i += 1;
                continue;
            }
        }
        if (t < kernel.near_end) {
            w.put(table[t].bits, table[t].size);
        } else if (t & kernel.match_flag != 0) {
            const l = (t >> 16) & 0xff;
            const d = t & 0x7fff;
            const lc = length_code[l];
            const dc = distanceCode(d);
            var v: u64 = literals.codes[lc];
            var n: u32 = literals.lengths[lc];
            v |= @as(u64, l - length_base[lc - 257]) << @intCast(n);
            n += length_extra[lc - 257];
            v |= @as(u64, distances.codes[dc]) << @intCast(n);
            n += distances.lengths[dc];
            v |= @as(u64, d - distance_base[dc]) << @intCast(n);
            n += distance_extra[dc];
            w.put(v, n);
        } else {
            // As many copies of the same pair of codes as fit in one write.
            const one = table[kernel.near1 + 255];
            const size: u32 = one.size;
            const per = 56 / size;
            var many: u64 = 0;
            for (0..per) |k| many |= @as(u64, one.bits) << @intCast(k * size);
            var left = t & (kernel.run_flag - 1);
            while (left >= per) : (left -= per) w.put(many, per * size);
            w.put(many & ((@as(u64, 1) << @intCast(left * size)) - 1), left * size);
        }
    }
}

// ---- Codes ----

/// Base values are zero-based: length - 3 and distance - 1.
const length_base = [29]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 255 };
const length_extra = [29]u32{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const distance_base = [30]u32{ 0, 1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096, 6144, 8192, 12288, 16384, 24576 };
const distance_extra = [30]u32{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };

/// Code of a length, by length - 3.
const length_code = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u16 = undefined;
    for (&t, 0..) |*v, l| {
        var c = 28;
        while (length_base[c] > l) c -= 1;
        v.* = 257 + c;
    }
    break :blk t;
};

/// Code of a distance - 1: by value below 256, by value / 128 above.
const distance_code = blk: {
    @setEvalBranchQuota(40_000);
    var t: [512]u8 = undefined;
    for (&t, 0..) |*v, i| {
        const d = if (i < 256) i else (i - 256) << 7;
        var c = 29;
        while (distance_base[c] > d) c -= 1;
        v.* = c;
    }
    break :blk t;
};

inline fn distanceCode(d: u32) u8 {
    return distance_code[if (d < 256) d else 256 + (d >> 7)];
}

fn extraBits(literal_counts: *const [literal_codes]u32, distance_counts: *const [distance_codes]u32) u64 {
    var sum: u64 = 0;
    for (literal_counts[257..], length_extra) |n, e| sum += @as(u64, n) * e;
    for (distance_counts, distance_extra) |n, e| sum += @as(u64, n) * e;
    return sum;
}

fn fixedLength(symbol: usize) u8 {
    return if (symbol < 144) 8 else if (symbol < 256) 9 else if (symbol < 280) 7 else 8;
}

fn fixedCost(literal_counts: *const [literal_codes]u32, distance_counts: *const [distance_codes]u32) u64 {
    var sum: u64 = 0;
    for (literal_counts, 0..) |n, i| sum += @as(u64, n) * fixedLength(i);
    for (distance_counts) |n| sum += @as(u64, n) * 5;
    return sum;
}

fn Code(comptime n: usize) type {
    return struct {
        lengths: [n]u8 = @splat(0),
        /// Bit reversed, ready to write.
        codes: [n]u16 = @splat(0),

        const Self = @This();

        fn build(c: *Self, counts: *const [n]u32, comptime limit: u8) void {
            codeLengths(counts, &c.lengths, limit);
            c.assign(0);
        }

        fn setFixed(c: *Self) void {
            if (n == literal_codes) {
                for (&c.lengths, 0..) |*l, i| l.* = fixedLength(i);
                // The fixed code has two more symbols of 8 bits that are never used.
                c.assign(2);
            } else {
                c.lengths = @splat(5);
                c.assign(0);
            }
        }

        fn assign(c: *Self, unused_8: u32) void {
            var per_length: [17]u32 = @splat(0);
            for (c.lengths) |l| per_length[l] += 1;
            per_length[8] += unused_8;
            per_length[0] = 0;
            var next: [17]u32 = @splat(0);
            for (1..17) |l| next[l] = (next[l - 1] + per_length[l - 1]) << 1;
            for (&c.codes, c.lengths) |*code, l| {
                if (l == 0) continue;
                code.* = @bitReverse(@as(u16, @truncate(next[l]))) >> @intCast(16 - l);
                next[l] += 1;
            }
        }

        fn cost(c: *const Self, counts: *const [n]u32) u64 {
            var sum: u64 = 0;
            for (counts, c.lengths) |k, l| sum += @as(u64, k) * l;
            return sum;
        }
    };
}

/// Huffman code lengths of at most `limit` bits. At least two symbols get a code, as some decoders expect.
fn codeLengths(counts: []const u32, lengths: []u8, limit: u8) void {
    const Entry = struct {
        weight: u64,
        symbol: u16,
        fn before(_: void, a: @This(), b: @This()) bool {
            return if (a.weight == b.weight) a.symbol < b.symbol else a.weight < b.weight;
        }
    };
    var entries: [literal_codes]Entry = undefined;
    var n: usize = 0;
    @memset(lengths, 0);
    for (counts, 0..) |w, i| if (w > 0) {
        entries[n] = .{ .weight = w, .symbol = @intCast(i) };
        n += 1;
    };
    if (n < 2) {
        const used: usize = if (n == 1) entries[0].symbol else 0;
        lengths[used] = 1;
        lengths[if (used == 0) 1 else 0] = 1;
        return;
    }
    std.sort.pdq(Entry, entries[0..n], {}, Entry.before);

    // Two queues: unused leaves and unused inner nodes, both in order of weight.
    var weights: [literal_codes]u64 = undefined;
    var parents: [2 * literal_codes]u16 = undefined;
    var leaf: usize = 0;
    var inner: usize = 0;
    for (0..n - 1) |made| {
        var sum: u64 = 0;
        for (0..2) |_| {
            if (leaf < n and (inner == made or entries[leaf].weight <= weights[inner])) {
                sum += entries[leaf].weight;
                parents[leaf] = @intCast(made);
                leaf += 1;
            } else {
                sum += weights[inner];
                parents[n + inner] = @intCast(made);
                inner += 1;
            }
        }
        weights[made] = sum;
    }
    var depths: [literal_codes]u16 = undefined;
    depths[n - 2] = 0;
    var k = n - 2;
    while (k > 0) {
        k -= 1;
        depths[k] = depths[parents[n + k]] + 1;
    }
    var per_length: [64]u32 = @splat(0);
    for (0..n) |i| per_length[@min(depths[parents[i]] + 1, limit)] += 1;

    // Codes cut to the limit take too much room; lengthen shorter ones until everything fits.
    var room: u32 = 0;
    for (1..limit + 1) |l| room += per_length[l] << @intCast(limit - l);
    while (room > @as(u32, 1) << @intCast(limit)) {
        per_length[limit] -= 1;
        var l = limit - 1;
        while (per_length[l] == 0) l -= 1;
        per_length[l] -= 1;
        per_length[l + 1] += 2;
        room -= 1;
    }
    var i: usize = 0;
    var l: u8 = limit;
    while (l > 0) : (l -= 1) {
        for (0..per_length[l]) |_| {
            lengths[entries[i].symbol] = l;
            i += 1;
        }
    }
}

/// The code lengths of a dynamic block, themselves compressed.
const Header = struct {
    /// Symbol in the low byte, value of the extra bits above.
    items: [literal_codes + distance_codes]u16 = undefined,
    count: usize = 0,
    code: Code(19) = .{},
    literals: usize = 0,
    distances: usize = 0,
    code_count: usize = 0,
    bits: u64 = 0,

    const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

    fn build(h: *Header, literals: *const [literal_codes]u8, distances: *const [distance_codes]u8) void {
        h.literals = literal_codes;
        while (h.literals > 257 and literals[h.literals - 1] == 0) h.literals -= 1;
        h.distances = distance_codes;
        while (h.distances > 1 and distances[h.distances - 1] == 0) h.distances -= 1;
        var all: [literal_codes + distance_codes]u8 = undefined;
        @memcpy(all[0..h.literals], literals[0..h.literals]);
        @memcpy(all[h.literals..][0..h.distances], distances[0..h.distances]);
        const lengths = all[0 .. h.literals + h.distances];

        var counts: [19]u32 = @splat(0);
        var i: usize = 0;
        while (i < lengths.len) {
            const v = lengths[i];
            var run: usize = 1;
            while (i + run < lengths.len and lengths[i + run] == v) run += 1;
            i += run;
            if (v != 0) {
                h.add(&counts, v, 0);
                run -= 1;
            }
            while (run > 0) {
                if (v == 0 and run >= 11) {
                    const n = @min(run, 138);
                    h.add(&counts, 18, n - 11);
                    run -= n;
                } else if (v == 0 and run >= 3) {
                    h.add(&counts, 17, run - 3);
                    run = 0;
                } else if (v != 0 and run >= 3) {
                    const n = @min(run, 6);
                    h.add(&counts, 16, n - 3);
                    run -= n;
                } else {
                    h.add(&counts, v, 0);
                    run -= 1;
                }
            }
        }
        h.code.build(&counts, 7);
        h.code_count = 19;
        while (h.code_count > 4 and h.code.lengths[order[h.code_count - 1]] == 0) h.code_count -= 1;
        h.bits = 14 + 3 * h.code_count + h.code.cost(&counts) + counts[16] * 2 + counts[17] * 3 + counts[18] * 7;
    }

    fn add(h: *Header, counts: *[19]u32, symbol: u8, extra: usize) void {
        h.items[h.count] = symbol | @as(u16, @intCast(extra)) << 8;
        h.count += 1;
        counts[symbol] += 1;
    }

    fn write(h: *const Header, w: *BitWriter) void {
        w.put(h.literals - 257, 5);
        w.put(h.distances - 1, 5);
        w.put(h.code_count - 4, 4);
        for (order[0..h.code_count]) |s| w.put(h.code.lengths[s], 3);
        for (h.items[0..h.count]) |item| {
            const symbol: u8 = @truncate(item);
            w.put(h.code.codes[symbol], h.code.lengths[symbol]);
            switch (symbol) {
                16 => w.put(item >> 8, 2),
                17 => w.put(item >> 8, 3),
                18 => w.put(item >> 8, 7),
                else => {},
            }
        }
    }
};

// ---- Tests ----

fn expectRoundTrip(gpa: Allocator, expected: []const u8, parts: []const Part) !void {
    var all: std.ArrayList(u8) = .empty;
    try all.appendSlice(gpa, &header);
    for (parts) |p| try all.appendSlice(gpa, p.data);
    try all.appendSlice(gpa, &trailer(parts));
    const stream = all.items;
    var in: std.Io.Reader = .fixed(stream);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    var d: std.compress.flate.Decompress = .init(&in, .zlib, window);
    const got = try gpa.alloc(u8, expected.len);
    try d.reader.readSliceAll(got);
    try std.testing.expectEqualSlices(u8, expected, got);
    var more: [1]u8 = undefined;
    try std.testing.expectEqual(0, try d.reader.readSliceShort(&more));
    // The decoder above does not compare the checksum.
    try std.testing.expectEqual(std.hash.Adler32.hash(expected), std.mem.readInt(u32, stream[stream.len - 4 ..][0..4], .big));
}

test "zero runs of every small length" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var c: Compressor = try .init(gpa);
    var expected: std.ArrayList(u8) = .empty;
    for (0..800) |n| {
        c.zeros(n);
        try expected.appendNTimes(gpa, 0, n);
        const piece = [_]u8{ @truncate(n), 7, 7, 7, 7, 7, 0 };
        const cut = piece[0 .. n % 8];
        c.newBuffer(cut.len);
        try c.bytes(cut, 0, cut.len, 1);
        try expected.appendSlice(gpa, cut);
    }
    try expectRoundTrip(gpa, expected.items, &.{try c.finish(true)});
}

test "random data of many kinds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..60) |round| {
        _ = arena.reset(.retain_capacity);
        const gpa = arena.allocator();
        var c: Compressor = try .init(gpa);
        var expected: std.ArrayList(u8) = .empty;
        var parts: std.ArrayList(Part) = .empty;
        for (0..random.uintLessThan(usize, 6)) |_| {
            const data = try gpa.alloc(u8, random.uintLessThan(usize, 60_000));
            const symbols = random.intRangeAtMost(u16, 1, 256);
            var i: usize = 0;
            while (i < data.len) {
                const run = @min(data.len - i, if (round % 3 == 0) 1 else random.uintLessThan(usize, 600) + 1);
                @memset(data[i..][0..run], @truncate(random.uintLessThan(u16, symbols)));
                i += run;
            }
            c.newBuffer(data.len);
            var at: usize = 0;
            while (at < data.len) {
                // Leave out runs of zeros, as the caller may.
                const gap_end = @min(data.len, at + random.uintLessThan(usize, 5000) + 1);
                if (std.mem.allEqual(u8, data[at..gap_end], 0)) {
                    c.zeros(gap_end - at);
                } else try c.bytes(data, at, gap_end, if (round % 2 == 0) 1 else 3);
                at = gap_end;
            }
            try expected.appendSlice(gpa, data);
            const gap = random.uintLessThan(usize, 2000);
            c.zeros(gap);
            try expected.appendNTimes(gpa, 0, gap);
            if (random.boolean()) {
                try parts.append(gpa, try c.finish(false));
                c.restart();
            }
        }
        try parts.append(gpa, try c.finish(true));
        try expectRoundTrip(gpa, expected.items, parts.items);
    }
}

test "code lengths stay within the limit" {
    var counts: [literal_codes]u32 = @splat(0);
    var a: u32 = 1;
    var b: u32 = 1;
    for (counts[0..40]) |*c| {
        c.* = a;
        const next = a + b;
        a = b;
        b = next;
    }
    var lengths: [literal_codes]u8 = undefined;
    for ([_]u8{ 7, 15 }) |limit| {
        codeLengths(&counts, &lengths, limit);
        var room: u32 = 0;
        for (lengths) |l| {
            try std.testing.expect(l <= limit);
            if (l > 0) room += @as(u32, 1) << @intCast(limit - l);
        }
        try std.testing.expectEqual(@as(u32, 1) << @intCast(limit), room);
    }
}

test "checksums match std" {
    var prng: std.Random.DefaultPrng = .init(2);
    var data: [5000]u8 = undefined;
    prng.random().bytes(&data);
    @memset(data[1000..3000], 255);
    for ([_]usize{ 0, 1, 7, 15, 16, 351, 352, 353, 1000, 4999, 5000 }) |n| {
        var s: kernel.Adler = .{};
        s.update(&data, n);
        try std.testing.expectEqual(std.hash.Adler32.hash(data[0..n]), s.value());
        try std.testing.expectEqual(std.hash.Crc32.hash(data[0..n]), hot.get().crc32(0, &data, n));
    }
    @memset(&data, 0);
    var s: kernel.Adler = .{ .a = 65520, .b = 65520 };
    var t = s;
    s.update(&data, data.len);
    t.zeros(data.len);
    try std.testing.expectEqual(s, t);
}
