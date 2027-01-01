//! Loops over whole buffers for data loading: finding fields and rows, and turning fields into numbers.
//! No function here allocates or fails. Callers size the output buffers.
const std = @import("std");

const block_len = 64;
const Block = @Vector(block_len, u8);

inline fn equal(v: Block, c: u8) u64 {
    return @bitCast(v == @as(Block, @splat(c)));
}

/// Mask of the lowest set bit of `bits` and everything below it.
inline fn throughLowest(bits: u64) u64 {
    return bits ^ (bits -% 1);
}

pub const Counts = struct {
    /// Lines, including a last line without a newline.
    lines: usize = 0,
    /// Lines that start with '#'.
    comments: usize = 0,
};

/// Counts the lines and comment lines of text that starts at the beginning of a line.
pub fn countLines(text: [*]const u8, len: usize) Counts {
    var c: Counts = .{};
    var at_start: u64 = 1;
    var i: usize = 0;
    while (i + block_len <= len) : (i += block_len) {
        const v: Block = text[i..][0..block_len].*;
        const nl = equal(v, '\n');
        c.lines += @popCount(nl);
        c.comments += @popCount(equal(v, '#') & (nl << 1 | at_start));
        at_start = nl >> 63;
    }
    while (i < len) : (i += 1) {
        const nl = text[i] == '\n';
        c.lines += @intFromBool(nl);
        c.comments += @intFromBool(text[i] == '#' and at_start != 0);
        at_start = @intFromBool(nl);
    }
    if (len > 0 and text[len - 1] != '\n') c.lines += 1;
    return c;
}

/// Where the fields and rows of a piece of text are. Offsets are from the start of the piece.
pub const Index = struct {
    /// Fields found.
    fields: usize = 0,
    /// Lines found.
    rows: usize = 0,
    /// A '#' is somewhere in the text, so some lines may be comments.
    has_hash: bool = false,
    /// The text has quotes that this kernel cannot resolve. The index is not usable.
    unresolved: bool = false,
};

/// Writes positions in `bits` to `out` and returns how many there were.
inline fn writePositions(out: [*]u32, base: u32, bits_in: u64) usize {
    var bits = bits_in;
    const count = @popCount(bits);
    var n: usize = 0;
    // Writing a fixed number of entries avoids a mispredicted branch per block. Entries past `count` are overwritten
    // by the next block.
    while (n < count) : (n += 4) {
        inline for (0..4) |k| {
            out[n + k] = base +% @ctz(bits);
            bits &= bits -% 1;
        }
    }
    return count;
}

/// Slots that `ends`, `starts` and `row_ends` need beyond one per byte of text.
pub const index_slack = 8;

pub const Quotes = enum { literal, csv };

/// `indexDelimited` for text without quoted fields.
pub fn indexBytes(text: [*]const u8, len: usize, sep: u8, ends: [*]u32, row_ends: [*]u32) Index {
    return indexDelimited(.literal, text, len, sep, ends, row_ends);
}

/// `indexDelimited` for text with quoted fields.
pub fn indexCsv(text: [*]const u8, len: usize, sep: u8, ends: [*]u32, row_ends: [*]u32) Index {
    return indexDelimited(.csv, text, len, sep, ends, row_ends);
}

/// Finds the fields of text whose fields are separated by the byte `sep`. `ends[i]` is where field `i` ends: at a
/// separator, a newline, or the end of the text. `row_ends[r]` is the number of fields up to the end of line `r`.
/// With `.csv`, separators inside quotes do not count.
pub fn indexDelimited(
    comptime quotes: Quotes,
    text: [*]const u8,
    len: usize,
    sep: u8,
    ends: [*]u32,
    row_ends: [*]u32,
) Index {
    var index: Index = .{};
    var hash: u64 = 0;
    var inside: u64 = 0; // All ones when a quoted field continues from the block before.
    var can_open: u64 = 1; // A quote at the next byte opens a field.
    var bad: u64 = 0;
    var i: usize = 0;
    var tail: [block_len]u8 = undefined;
    while (i <= len) : (i += block_len) {
        var valid: u64 = std.math.maxInt(u64);
        var v: Block = undefined;
        if (len - i >= block_len) {
            v = text[i..][0..block_len].*;
        } else {
            // The last block. A line without a newline gets one.
            const rest = len - i;
            @memset(&tail, 0);
            @memcpy(tail[0..rest], text[i..][0..rest]);
            const open_line = len > 0 and text[len - 1] != '\n';
            if (open_line) tail[rest] = '\n';
            valid = (@as(u64, 1) << @intCast(rest)) - 1;
            if (open_line) valid = valid << 1 | 1;
            v = tail;
        }
        const nl = equal(v, '\n') & valid;
        var delimiters = (equal(v, sep) & valid) | nl;
        hash |= equal(v, '#') & valid;
        if (quotes == .csv) {
            const quote = equal(v, '"') & valid;
            if (quote | inside != 0) {
                const within = prefixXor(quote) ^ inside; // Set from an opening quote up to before the closing one.
                inside = @bitCast(@as(i64, @bitCast(within)) >> 63);
                // Quotes in the middle of a field and quoted newlines are left to the caller.
                bad |= (quote & within & ~((delimiters | quote) << 1 | can_open)) | (nl & within);
                can_open = (delimiters | quote) >> 63;
                delimiters &= ~within;
            } else can_open = delimiters >> 63;
        }
        var rows = nl;
        while (rows != 0) : (rows &= rows - 1) {
            row_ends[index.rows] = @intCast(index.fields + @popCount(delimiters & throughLowest(rows)));
            index.rows += 1;
        }
        index.fields += writePositions(ends + index.fields, @truncate(i), delimiters);
    }
    index.has_hash = hash != 0;
    index.unresolved = bad != 0;
    return index;
}

/// Finds words separated by runs of spaces, tabs and carriage returns. Like `indexDelimited`, and `starts[i]` is where
/// field `i` starts. A blank line has no fields.
pub fn indexWords(text: [*]const u8, len: usize, starts: [*]u32, ends: [*]u32, row_ends: [*]u32) Index {
    var index: Index = .{};
    var start_count: usize = 0;
    var hash: u64 = 0;
    var in_word: u64 = 0;
    var i: usize = 0;
    var tail: [block_len]u8 = undefined;
    while (i <= len) : (i += block_len) {
        var v: Block = undefined;
        if (len - i >= block_len) {
            v = text[i..][0..block_len].*;
        } else {
            const rest = len - i;
            @memset(&tail, ' ');
            @memcpy(tail[0..rest], text[i..][0..rest]);
            if (len > 0 and text[len - 1] != '\n') tail[rest] = '\n';
            v = tail;
        }
        const nl = equal(v, '\n');
        const word = ~(equal(v, ' ') | equal(v, '\t') | equal(v, '\r') | nl);
        const before = word << 1 | in_word;
        in_word = word >> 63;
        hash |= equal(v, '#');
        const end_bits = ~word & before;
        var rows = nl;
        while (rows != 0) : (rows &= rows - 1) {
            row_ends[index.rows] = @intCast(index.fields + @popCount(end_bits & throughLowest(rows)));
            index.rows += 1;
        }
        start_count += writePositions(starts + start_count, @truncate(i), word & ~before);
        index.fields += writePositions(ends + index.fields, @truncate(i), end_bits);
    }
    index.has_hash = hash != 0;
    return index;
}

/// Bit `i` of the result is the parity of bits 0 through `i`.
inline fn prefixXor(bits: u64) u64 {
    var x = bits;
    inline for (.{ 1, 2, 4, 8, 16, 32 }) |s| x ^= x << s;
    return x;
}

/// The fields of some rows.
pub const Fields = struct {
    /// Field positions are offsets from here. At least `lead` bytes before it can be read.
    text: [*]const u8,
    lead: usize,
    /// Field `i` is `starts[i] + start_offset` up to `ends[i]`.
    starts: [*]const u32,
    start_offset: u32,
    ends: [*]const u32,
    /// Fields of row `r` are `row_begins[r]` up to `row_ends[r]`.
    row_begins: [*]const u32,
    row_ends: [*]const u32,
    rows: usize,
    /// Fields may end with a carriage return that is not part of them.
    trim_cr: bool,

    pub const Span = struct { start: u32, end: u32 };

    /// Column `column` (0 based) of row `r`, or null if it is missing or empty.
    pub inline fn get(f: *const Fields, r: usize, column: u32) ?Span {
        if (column >= f.row_ends[r] - f.row_begins[r]) return null;
        const i = f.row_begins[r] + column;
        const start = f.starts[i] +% f.start_offset;
        var end = f.ends[i];
        if (start >= end) return null;
        if (f.trim_cr) {
            end -= @intFromBool(f.text[end - 1] == '\r');
            if (start == end) return null;
        }
        return .{ .start = start, .end = end };
    }
};

const powers = blk: {
    var p: [16]f64 = undefined;
    var power: comptime_int = 1;
    for (&p) |*x| {
        x.* = power;
        power *= 10;
    }
    break :blk p;
};

pub const Parsed = struct {
    /// Rows with a field that could not be read.
    failures: usize = 0,
    /// Rows without the field, or where it is empty.
    missing: usize = 0,
};

/// Reads column `column` (0 based) of every row as a plain decimal number. Missing and empty fields become NaN.
/// Rows whose field is anything else are written to `failed`. Values have the same bits as a correctly rounded
/// conversion.
pub fn parseNumbers(f: *const Fields, column: u32, out: [*]f64, failed: [*]u32) Parsed {
    return if (has_shuffle) parsePairs(f, column, out, failed) else parseEach(f, column, out, failed);
}

fn parseEach(f: *const Fields, column: u32, out: [*]f64, failed: [*]u32) Parsed {
    const fields = f.*;
    var result: Parsed = .{};
    // Dividing in a second loop keeps the chain of dependent instructions per number short, so the CPU overlaps more
    // numbers, and divides several at once.
    var divisors: [256]f64 = undefined;
    var start: usize = 0;
    while (start < fields.rows) : (start += divisors.len) {
        const count = @min(divisors.len, fields.rows - start);
        for (out[start..][0..count], divisors[0..count], start..) |*value, *divisor, r| {
            value.* = std.math.nan(f64);
            divisor.* = 1;
            const field = fields.get(r, column) orelse {
                result.missing += 1;
                continue;
            };
            if (field.end + fields.lead >= 16) {
                if (parseShort(fields.text + field.end, field.end - field.start)) |quotient| {
                    value.* = quotient.dividend;
                    divisor.* = quotient.divisor;
                    continue;
                }
            }
            failed[result.failures] = @intCast(r);
            result.failures += 1;
        }
        divide(out + start, &divisors, count);
    }
    return result;
}

/// Two numbers at a time. Nearly all numbers of a column have their point at the same distance from the end, which is
/// faster to check than to find out.
fn parsePairs(f: *const Fields, column: u32, out: [*]f64, failed: [*]u32) Parsed {
    const fields = f.*;
    var result: Parsed = .{};
    // Where the last number had its point, and how many pairs before had it there.
    var point: usize = no_point;
    var agreed: usize = 0;
    var r: usize = 0;
    while (true) {
        if (agreed >= 8) r = parseRegular(f, column, point, out, r);
        if (r >= fields.rows) return result;
        if (r + 1 < fields.rows) pair: {
            const a = Digits.of(&fields, r, column) orelse break :pair;
            const b = Digits.of(&fields, r + 1, column) orelse break :pair;
            const point_a = a.findPoint();
            const point_b = b.findPoint();
            agreed = if (point_a == point and point_b == point) agreed + 1 else 0;
            point = point_b;
            out[r..][0..2].* = joinPair(a, b, .at(point_a, point_b)) orelse break :pair;
            r += 2;
            continue;
        }
        defer r += 1;
        agreed = 0;
        out[r] = std.math.nan(f64);
        const field = fields.get(r, column) orelse {
            result.missing += 1;
            continue;
        };
        if (field.end + fields.lead >= 16) {
            if (parseShort(fields.text + field.end, field.end - field.start)) |q| {
                out[r] = q.dividend / q.divisor;
                continue;
            }
        }
        failed[result.failures] = @intCast(r);
        result.failures += 1;
    }
}

/// Reads numbers from row `start` on as long as they have their point at `point`. Returns the row after them.
noinline fn parseRegular(f: *const Fields, column: u32, point: usize, out: [*]f64, start: usize) usize {
    const fields = f.*;
    const points: Points = .at(point, point);
    var r = start;
    while (r + 1 < fields.rows) : (r += 2) {
        const a = Digits.of(&fields, r, column) orelse break;
        const b = Digits.of(&fields, r + 1, column) orelse break;
        out[r..][0..2].* = joinPair(a, b, points) orelse break;
    }
    return r;
}

inline fn divide(values: [*]f64, divisors: [*]const f64, len: usize) void {
    var i: usize = 0;
    while (i + lanes <= len) : (i += lanes) {
        values[i..][0..lanes].* = @as(@Vector(lanes, f64), values[i..][0..lanes].*) / @as(@Vector(lanes, f64), divisors[i..][0..lanes].*);
    }
    while (i < len) : (i += 1) values[i] /= divisors[i];
}

/// Both parts are exact, so the quotient is correctly rounded. The divisor has the sign.
pub const Quotient = struct { dividend: f64, divisor: f64 };

/// Converts the `len` bytes before `end` if they are an optional minus, digits and at most one point, up to 16 bytes
/// after the sign. 16 bytes before `end` must be readable.
pub inline fn parseShort(end: [*]const u8, len: usize) ?Quotient {
    const negative = (end - len)[0] == '-';
    const n = len - @intFromBool(negative);
    if (has_shuffle) return if (n -% 1 < 16) parseShuffled(end, n, negative) else null;
    if (n -% 1 < 8) return parseWord(end, n, negative);
    if (n -% 1 < 16) return parseTwoWords(end, n, negative);
    return null;
}

const builtin = @import("builtin");
const has_shuffle = builtin.cpu.arch == .x86_64 and builtin.cpu.has(.x86, .ssse3);
const has_avx = has_shuffle and builtin.cpu.has(.x86, .avx);

const Chars = @Vector(16, u8);

/// `text` with byte `i` taken from byte `from[i]`, or zero if that has its high bit set.
inline fn shuffle(text: Chars, from: Chars) Chars {
    return if (has_avx) asm ("vpshufb %[from], %[text], %[out]"
        : [out] "=x" (-> Chars),
        : [text] "x" (text),
          [from] "x" (from),
    ) else asm ("pshufb %[from], %[out]"
        : [out] "=x" (-> Chars),
        : [text] "0" (text),
          [from] "x" (from),
    );
}

/// Adds neighboring pairs of products of bytes.
inline fn multiplyBytes(a: Chars, b: Chars) @Vector(8, u16) {
    return if (has_avx) asm ("vpmaddubsw %[b], %[a], %[out]"
        : [out] "=x" (-> @Vector(8, u16)),
        : [a] "x" (a),
          [b] "x" (b),
    ) else asm ("pmaddubsw %[b], %[out]"
        : [out] "=x" (-> @Vector(8, u16)),
        : [a] "0" (a),
          [b] "x" (b),
    );
}

/// Adds neighboring pairs of products of 16 bit numbers below 2^15.
inline fn multiplyPairs(a: @Vector(8, u16), b: @Vector(8, u16)) @Vector(4, u32) {
    return if (has_avx) asm ("vpmaddwd %[b], %[a], %[out]"
        : [out] "=x" (-> @Vector(4, u32)),
        : [a] "x" (a),
          [b] "x" (b),
    ) else asm ("pmaddwd %[b], %[out]"
        : [out] "=x" (-> @Vector(4, u32)),
        : [a] "0" (a),
          [b] "x" (b),
    );
}

/// For a point at byte `i`, or 16 for none: the shuffle that removes it and puts a zero in front.
const point_shuffles = blk: {
    var table: [17][16]u8 = undefined;
    for (&table, 0..) |*row, at| for (row, 0..) |*from, i| {
        from.* = if (at == 16 or i > at) i else if (i == 0) 0x80 else i - 1;
    };
    break :blk table;
};
/// The power of ten for a point at byte `i`, or 16 for none. First for positive numbers, then for negative ones.
const point_divisors = blk: {
    var table: [2][17]f64 = undefined;
    for (table[0][0..16], 0..) |*x, at| x.* = powers[15 - at];
    table[0][16] = 1;
    for (&table[1], table[0]) |*x, positive| x.* = -positive;
    break :blk table;
};
const keep_last: [32]u8 = @as([16]u8, @splat(0)) ++ @as([16]u8, @splat(0xFF));

const no_point = 16;
const tens: Chars = .{ 10, 1, 10, 1, 10, 1, 10, 1, 10, 1, 10, 1, 10, 1, 10, 1 };
const hundreds: @Vector(8, u16) = .{ 100, 1, 100, 1, 100, 1, 100, 1 };
const ten_thousands: @Vector(8, u16) = .{ 10000, 1, 10000, 1, 10000, 1, 10000, 1 };
/// The first eight digits of a number that fits in 2^53 are below this.
const high_limit = (1 << 53) / 100_000_000;

/// For a point at byte `i`, or 16 for none: what turns it into a zero, in text whose digits have become 0 to 9.
const point_marks = blk: {
    var table: [17][16]u8 = @splat(@splat(0));
    for (table[0..16], 0..) |*row, at| row[at] = '0' ^ '.';
    break :blk table;
};
/// The largest values allowed after that.
const point_limits = blk: {
    var table: [17][16]u8 = @splat(@splat(9));
    for (table[0..16], 0..) |*row, at| row[at] = 0;
    break :blk table;
};

/// 1 to 16 characters after an optional minus, at the end of a vector. Digits are 0 to 9, and so are the bytes before.
const Digits = struct {
    chars: Chars,
    len: usize,
    /// The sign bit of the number.
    sign: u64,

    inline fn of(f: *const Fields, r: usize, column: u32) ?Digits {
        const field = f.get(r, column) orelse return null;
        if (field.end + f.lead < 16) return null;
        const negative = f.text[field.start] == '-';
        const len = field.end - field.start - @intFromBool(negative);
        if (len -% 1 >= 16) return null;
        const keep: Chars = keep_last[len..][0..16].*;
        const text: Chars = (f.text + field.end - 16)[0..16].*;
        return .{ .chars = (text ^ @as(Chars, @splat('0'))) & keep, .len = len, .sign = @as(u64, @intFromBool(negative)) << 63 };
    }

    /// The byte with the point, or `no_point`.
    inline fn findPoint(d: Digits) usize {
        const points: u16 = @bitCast(d.chars == @as(Chars, @splat('0' ^ '.')));
        return @ctz(@as(u32, points) | 1 << no_point);
    }
};

/// What removes the points of two numbers.
const Points = struct {
    marks: [2]Chars,
    limits: [2]Chars,
    shuffles: [2]Chars,
    divisors: @Vector(2, f64),
    /// A lone point is not a number.
    least: [2]usize,

    inline fn at(a: usize, b: usize) Points {
        return .{
            .marks = .{ point_marks[a], point_marks[b] },
            .limits = .{ point_limits[a], point_limits[b] },
            .shuffles = .{ point_shuffles[a], point_shuffles[b] },
            .divisors = .{ point_divisors[0][a], point_divisors[0][b] },
            .least = .{ if (a == 15) 2 else 1, if (b == 15) 2 else 1 },
        };
    }
};

/// Two numbers, if they have their points there and are numbers.
inline fn joinPair(a: Digits, b: Digits, points: Points) ?@Vector(2, f64) {
    if (a.len < points.least[0] or b.len < points.least[1]) return null;
    const digits_a = a.chars ^ points.marks[0];
    const digits_b = b.chars ^ points.marks[1];
    const others = (digits_a -| points.limits[0]) | (digits_b -| points.limits[1]);
    const Quads = @Vector(8, i16);
    const quads_a: Quads = @bitCast(multiplyPairs(multiplyBytes(shuffle(digits_a, points.shuffles[0]), tens), hundreds));
    const quads_b: Quads = @bitCast(multiplyPairs(multiplyBytes(shuffle(digits_b, points.shuffles[1]), tens), hundreds));
    const quads: @Vector(8, u16) = @bitCast(@shuffle(i16, quads_a, quads_b, [8]i32{ 0, 2, 4, 6, -1, -3, -5, -7 }));
    const Eights = @Vector(4, i32);
    const eights: Eights = @bitCast(multiplyPairs(quads, ten_thousands));
    const any = std.math.maxInt(i32);
    const large = @select(i32, eights > Eights{ high_limit - 1, any, high_limit - 1, any }, @as(Eights, @splat(-1)), @as(Eights, @splat(0)));
    if (@reduce(.Or, others | @as(Chars, @bitCast(large))) != 0) return null;
    // Both parts of the quotient are exact, so it is correctly rounded.
    const high: @Vector(2, f64) = @floatFromInt(@shuffle(i32, eights, undefined, [2]i32{ 0, 2 }));
    const low: @Vector(2, f64) = @floatFromInt(@shuffle(i32, eights, undefined, [2]i32{ 1, 3 }));
    const value = (high * @as(@Vector(2, f64), @splat(100_000_000)) + low) / points.divisors;
    return @bitCast(@as(@Vector(2, u64), @bitCast(value)) ^ @Vector(2, u64){ a.sign, b.sign });
}

/// 1 to 16 characters, without branches that depend on the number.
inline fn parseShuffled(end: [*]const u8, n: usize, negative: bool) ?Quotient {
    const keep: Chars = keep_last[n..][0..16].*;
    const digits = (@as(Chars, (end - 16)[0..16].*) ^ @as(Chars, @splat('0'))) & keep;
    const points: u16 = @bitCast(digits == @as(Chars, @splat('0' ^ '.')));
    const at: usize = @ctz(@as(u32, points) | 1 << 16);
    const joined = shuffle(digits, point_shuffles[at]);
    // A lone point is not a number.
    if (@reduce(.Or, joined -| @as(Chars, @splat(9))) != 0 or n + (at >> 4) == 1) return null;
    const pairs = multiplyBytes(joined, tens);
    const quads = multiplyPairs(pairs, hundreds);
    const packed_quads: @Vector(8, u16) = @shuffle(u16, @as(@Vector(8, u16), @bitCast(quads)), undefined, [8]i32{ 0, 2, 4, 6, 0, 2, 4, 6 });
    const eights = multiplyPairs(packed_quads, ten_thousands);
    // The sum is exact up to 2^53.
    if (eights[0] >= high_limit) return null;
    const halves: @Vector(2, f64) = @floatFromInt(@as(@Vector(2, i32), @bitCast(@shuffle(u32, eights, undefined, [2]i32{ 0, 1 }))));
    const scaled = halves * @Vector(2, f64){ 100_000_000, 1 };
    return .{ .dividend = scaled[0] + scaled[1], .divisor = point_divisors[@intFromBool(negative)][at] };
}

inline fn repeat(comptime byte: u8) u64 {
    return comptime @as(u64, 0x0101010101010101) * byte;
}

/// Reads eight characters, the first in the lowest byte, with digits as 0 to 9.
inline fn loadDigits(text: [*]const u8) u64 {
    return std.mem.readInt(u64, text[0..8], .little) ^ repeat('0');
}

/// 0x80 in every byte of `digits` that is a decimal point.
inline fn findPoints(digits: u64) u64 {
    const x = digits ^ repeat('0' ^ '.');
    return ~(((x & repeat(0x7F)) +% repeat(0x7F)) | x | repeat(0x7F));
}

/// Zero if every byte of `digits` is 0 to 9.
inline fn findOthers(digits: u64) u64 {
    return ((digits +% repeat(0x76)) | digits) & repeat(0x80);
}

/// Clears bytes before the number, which makes them leading zeros.
inline fn clearBefore(digits: u64, count: usize) u64 {
    return digits & (@as(u64, std.math.maxInt(u64)) << @intCast(count * 8));
}

/// `digits` without the byte at bit position `at`, with a zero in front.
inline fn removeByte(digits: u64, at: u6) u64 {
    const from = @as(u64, std.math.maxInt(u64)) << at;
    return (digits & ~from) << 8 | (digits & from & ~(@as(u64, 0xFF) << at));
}

/// At most 8 characters.
inline fn parseWord(end: [*]const u8, n: usize, negative: bool) ?Quotient {
    // The last character is in the highest byte.
    var digits = clearBefore(loadDigits(end - 8), 8 - n);
    const points = findPoints(digits);
    var decimals: usize = 0;
    if (points != 0) {
        if (n == 1) return null;
        const at: u6 = @intCast(@ctz(points) & 0x38);
        decimals = 7 - (at >> 3);
        digits = removeByte(digits, at);
    }
    if (findOthers(digits) != 0) return null;
    return scale(eightDigits(digits), decimals, negative);
}

/// 9 to 16 characters.
inline fn parseTwoWords(end: [*]const u8, n: usize, negative: bool) ?Quotient {
    var high = clearBefore(loadDigits(end - 16), 16 - n);
    var low = loadDigits(end - 8);
    const high_points = findPoints(high);
    const low_points = findPoints(low);
    var decimals: usize = 0;
    if (low_points != 0) {
        const at: u6 = @intCast(@ctz(low_points) & 0x38);
        decimals = 7 - (at >> 3);
        low = removeByte(low, at) | high >> 56;
        high <<= 8;
    } else if (high_points != 0) {
        const at: u6 = @intCast(@ctz(high_points) & 0x38);
        decimals = 15 - (at >> 3);
        high = removeByte(high, at);
    }
    if (findOthers(high) | findOthers(low) != 0) return null;
    const mantissa = eightDigits(high) * 100_000_000 + eightDigits(low);
    if (mantissa > 1 << 53) return null;
    return scale(mantissa, decimals, negative);
}

/// `mantissa` is at most 2^53.
inline fn scale(mantissa: u64, decimals: usize, negative: bool) Quotient {
    return .{
        .dividend = @floatFromInt(@as(i64, @intCast(mantissa))),
        .divisor = point_divisors[@intFromBool(negative)][if (decimals == 0) 16 else 15 - decimals],
    };
}

/// Value of eight digits, one per byte, the first in the lowest byte.
inline fn eightDigits(digits: u64) u64 {
    const pairs = (digits *% 10 +% (digits >> 8)) & 0x00FF00FF00FF00FF;
    const quads = (pairs *% 100 +% (pairs >> 16)) & 0x0000FFFF0000FFFF;
    return (quads *% 10000 +% (quads >> 32)) & 0xFFFFFFFF;
}

/// Days from 1970-01-01 to a date of the Gregorian calendar, or null if there is no such date.
/// Years 0 through 9999.
pub inline fn daysFromDate(year: u32, month: u32, day: u32) ?i32 {
    if (year > 9999 or month -% 1 > 11 or day -% 1 > 30) return null;
    if (day > 28 and day > daysInMonth(year, month)) return null;
    // Counting years from March puts the leap day last.
    const shifted = month <= 2;
    const y = year + 400 - @intFromBool(shifted);
    const m = if (shifted) month + 9 else month - 3;
    const days = 365 * y + y / 4 - y / 100 + y / 400 + (153 * m + 2) / 5 + day - 1;
    return @as(i32, @intCast(days)) - (719468 + 146097);
}

pub fn daysInMonth(year: u32, month: u32) u32 {
    const lengths = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
    return @as(u32, lengths[(month -% 1) % 12]) + @intFromBool(leap and month == 2);
}

pub const template_len = 32;

/// A time format whose every field has a fixed place, such as yyyy-mm-dd hh:nn. Positions are counted so that the
/// text ends at `template_len`.
pub const TimeTemplate = struct {
    /// Length of a time in bytes, at most `template_len`.
    len: u32,
    /// 0xFF where a digit must be.
    digit: [template_len]u8 = @splat(0),
    /// 0xFF where the byte of `expected` must be.
    literal: [template_len]u8 = @splat(0),
    expected: [template_len]u8 = @splat(0),
    /// First digit of each field. Two zero digits are at `template_len`, for fields the format does not have.
    year: u8,
    four_digit_year: bool,
    month: u8,
    day: u8,
    hour: u8 = template_len,
    minute: u8 = template_len,
    second: u8 = template_len,
};

/// Reads column `column` of every row as a time in seconds since 1970, like `parseNumbers`.
pub fn parseTimes(f: *const Fields, column: u32, template: *const TimeTemplate, out: [*]f64, failed: [*]u32) Parsed {
    return if (template.len <= 16)
        parseTimesWidth(16, f, column, template, out, failed)
    else
        parseTimesWidth(template_len, f, column, template, out, failed);
}

fn parseTimesWidth(
    comptime width: usize,
    f: *const Fields,
    column: u32,
    template: *const TimeTemplate,
    out: [*]f64,
    failed: [*]u32,
) Parsed {
    const Text = @Vector(width, u8);
    const skipped = template_len - width;
    const digit: Text = template.digit[skipped..].*;
    const literal: Text = template.literal[skipped..].*;
    const expected: Text = template.expected[skipped..].*;
    const fields = f.*;
    var result: Parsed = .{};
    // Neighboring rows mostly share their date.
    var last_date: u32 = std.math.maxInt(u32);
    var last_days: i64 = 0;
    for (0..fields.rows) |r| {
        const field = fields.get(r, column) orelse {
            out[r] = std.math.nan(f64);
            result.missing += 1;
            continue;
        };
        const len = field.end - field.start;
        // Seconds that the format does not have are dropped.
        const fits = len == template.len or (len > template.len and fields.text[field.start + template.len] == ':');
        const end = field.start + template.len;
        if (fits and end + fields.lead >= width) {
            const text: Text = (fields.text + end - width)[0..width].*;
            const values = text -% @as(Text, @splat('0'));
            const not_digit = @select(u8, values > @as(Text, @splat(9)), digit, @as(Text, @splat(0)));
            const wrong = not_digit | ((text ^ expected) & literal);
            if (@reduce(.Or, wrong) == 0) {
                var digits: [width + 2]u8 = undefined;
                digits[0..width].* = values & digit;
                digits[width..].* = .{ 0, 0 };
                const date = @as(u32, std.mem.readInt(u16, digits[template.month - skipped ..][0..2], .big)) << 16 |
                    std.mem.readInt(u16, digits[template.day - skipped ..][0..2], .big);
                var year = twoDigits(&digits, template.year - skipped);
                if (template.four_digit_year) {
                    year = year * 100 + twoDigits(&digits, template.year - skipped + 2);
                } else year += if (year < 69) 2000 else 1900;
                // Month and day digits are at most 9, which leaves the high bits of each byte to the year.
                const key = date | (year & 0xF) << 4 | (year >> 4 & 0xF) << 12 | (year >> 8 & 0xF) << 20 | (year >> 12) << 28;
                if (key != last_date) {
                    last_date = std.math.maxInt(u32);
                    if (daysFromDate(
                        year,
                        twoDigits(&digits, template.month - skipped),
                        twoDigits(&digits, template.day - skipped),
                    )) |days| {
                        last_date = key;
                        last_days = days;
                    }
                }
                const hour = twoDigits(&digits, template.hour - skipped);
                const minute = twoDigits(&digits, template.minute - skipped);
                const second = twoDigits(&digits, template.second - skipped);
                if (key == last_date and hour < 24 and minute < 60 and second < 60) {
                    const in_day: i64 = (hour * 60 + minute) * 60 + second;
                    out[r] = @floatFromInt(last_days * 86400 + in_day);
                    continue;
                }
            }
        }
        failed[result.failures] = @intCast(r);
        result.failures += 1;
    }
    return result;
}

inline fn twoDigits(digits: [*]const u8, at: usize) u32 {
    return @as(u32, digits[at]) * 10 + digits[at + 1];
}

test parseNumbers {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    for (0..60) |round| {
        // Lines of one column: the same number of decimals, sometimes another one, and sometimes no number.
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        const decimals = random.uintLessThan(usize, 7);
        for (0..300) |_| {
            const value = (random.float(f64) - 0.4) * std.math.pow(f64, 10, @floatFromInt(random.uintLessThan(usize, 1 + round % 12)));
            const odd = round % 3 == 0 and random.uintLessThan(u32, 20) == 0;
            if (odd) {
                const others = [_][]const u8{ "", ".", "-", "-.", "1.2.3", "x", "1e5", "12345678901234567", "9007199254740993", "5.", "-.5", " 7", "--1", "1-2" };
                try text.print(gpa, "{s}\n", .{others[random.uintLessThan(usize, others.len)]});
            } else try text.print(gpa, "{d:.[1]}\n", .{ value, if (round % 4 == 0) random.uintLessThan(usize, 9) else decimals });
        }
        var ends: [310]u32 = undefined;
        var rows: [310]u32 = undefined;
        ends[0] = std.math.maxInt(u32);
        rows[0] = 0;
        const index = indexBytes(text.items.ptr, text.items.len, '\t', ends[1..], rows[1..]);
        const fields: Fields = .{
            .text = text.items.ptr,
            .lead = 0,
            .starts = &ends,
            .start_offset = 1,
            .ends = ends[1..],
            .row_begins = &rows,
            .row_ends = rows[1..],
            .rows = index.rows,
            .trim_cr = false,
        };
        var out: [310]f64 = undefined;
        var failed: [310]u32 = undefined;
        const parsed = parseNumbers(&fields, 0, &out, &failed);
        var at: usize = 0;
        var lines = std.mem.splitScalar(u8, text.items, '\n');
        for (0..index.rows) |r| {
            const line = lines.next().?;
            if (at < parsed.failures and failed[at] == r) {
                at += 1;
                // The kernel has to read every plain number that is not among the first bytes.
                const plain = line.len > 1 and line.len < 16 and std.mem.indexOfNone(u8, line, "0123456789.") == null and std.mem.count(u8, line, ".") <= 1;
                try std.testing.expect(!plain or ends[1 + r] < 16 or !has_shuffle);
            } else if (line.len == 0) {
                try std.testing.expect(std.math.isNan(out[r]));
            } else {
                errdefer std.debug.print("text: {s}\n", .{line});
                try std.testing.expectEqual(@as(u64, @bitCast(try std.fmt.parseFloat(f64, line))), @as(u64, @bitCast(out[r])));
            }
        }
        try std.testing.expectEqual(parsed.failures, at);
    }
}

pub const Operation = enum { add, sub, mul, div, lt, gt, le, ge, eq, ne, @"and", @"or" };

const lanes = std.simd.suggestVectorLength(f64) orelse 1;

/// `out[i] = a[i] op b[i]`. Comparisons and logic give 1 or 0. Division by zero gives NaN. `out` may be `a` or `b`.
pub fn apply(op: Operation, a: [*]const f64, b: [*]const f64, out: [*]f64, len: usize) void {
    switch (op) {
        inline else => |o| {
            var i: usize = 0;
            while (i + lanes <= len) : (i += lanes) out[i..][0..lanes].* = applyLanes(o, lanes, a[i..][0..lanes].*, b[i..][0..lanes].*);
            while (i < len) : (i += 1) out[i..][0..1].* = applyLanes(o, 1, a[i..][0..1].*, b[i..][0..1].*);
        },
    }
}

inline fn applyLanes(comptime op: Operation, comptime n: usize, a: @Vector(n, f64), b: @Vector(n, f64)) @Vector(n, f64) {
    const V = @Vector(n, f64);
    const zero: V = @splat(0);
    const one: V = @splat(1);
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => @select(f64, b == zero, @as(V, @splat(std.math.nan(f64))), a / b),
        .lt => @select(f64, a < b, one, zero),
        .gt => @select(f64, a > b, one, zero),
        .le => @select(f64, a <= b, one, zero),
        .ge => @select(f64, a >= b, one, zero),
        .eq => @select(f64, a == b, one, zero),
        .ne => @select(f64, a != b, one, zero),
        .@"and" => @select(f64, a != zero, @select(f64, b != zero, one, zero), zero),
        .@"or" => @select(f64, a != zero, one, @select(f64, b != zero, one, zero)),
    };
}

/// `out[i]` is `y[i]` where `x[i]` and `y[i]` are finite and `ignore[i]` is zero, otherwise NaN.
pub fn maskGaps(x: [*]const f64, y: [*]const f64, ignore: ?[*]const f64, out: [*]f64, len: usize) void {
    const V = @Vector(lanes, f64);
    const zero: V = @splat(0);
    const nan: V = @splat(std.math.nan(f64));
    var i: usize = 0;
    while (i + lanes <= len) : (i += lanes) {
        const vx: V = x[i..][0..lanes].*;
        const vy: V = y[i..][0..lanes].*;
        // Only finite values give zero when multiplied by zero.
        var value = @select(f64, vx * zero + vy * zero == zero, vy, nan);
        if (ignore) |g| value = @select(f64, @as(V, g[i..][0..lanes].*) == zero, value, nan);
        out[i..][0..lanes].* = value;
    }
    while (i < len) : (i += 1) {
        const keep = std.math.isFinite(x[i]) and std.math.isFinite(y[i]) and (ignore == null or ignore.?[i] == 0);
        out[i] = if (keep) y[i] else std.math.nan(f64);
    }
}
