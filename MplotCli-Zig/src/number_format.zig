//! Text for numbers on an axis: printf formats, and plain text when the script gives no format.
//!
//! Conversions are %d %i %u, %x %X %o, %f %F, %e %E and %g %G, with the flags - + space 0 # and ' (commas between
//! thousands), a width and a precision. Integer conversions round to the nearest integer. %% is a percent sign.
//! Anything else is copied. A number that comes out as zero has no minus sign.
const std = @import("std");
const Writer = std.Io.Writer;

/// Limit for widths and precisions in a format.
const max_size = 300;

/// `step` is the distance between tics, which decides the number of decimals when `format` is null.
pub fn formatNumber(w: *Writer, format: ?[]const u8, value: f64, step: f64) Writer.Error!void {
    // Tic positions near zero can be a rounding error away from it.
    const v = if (@abs(value) < @abs(step) * 1e-9) 0 else value;
    const text = format orelse return writePlain(w, v, step);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '%') {
            try w.writeByte(text[i]);
            i += 1;
        } else if (Conversion.parse(text[i..])) |c| {
            try c.write(w, v);
            i += c.len;
        } else {
            try w.writeByte('%');
            // Two percent signs are one.
            i += if (i + 1 < text.len and text[i + 1] == '%') 2 else 1;
        }
    }
}

/// The first percent sign with a letter that is not for numbers, such as the "%Y" of a date.
pub fn unknownConversion(format: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, format, i, '%')) |at| {
        const rest = format[at..];
        i = at + if (Conversion.parse(rest)) |c| c.len else @min(rest.len, 2);
        if (i == at + 2 and std.ascii.isAlphabetic(rest[1]) and Conversion.parse(rest) == null) return rest[0..2];
    }
    return null;
}

/// An exact decimal: 0.d1d2d3... times 10 to the power of `point`. The first digit is not zero. Zero has no digits.
const Decimal = struct {
    // 2^1024 has 309 digits. 2^-1074 ends 1074 places after the point. No number has both in full.
    buffer: [1200]u8,
    len: usize,
    point: i32,

    fn init(magnitude: f64) Decimal {
        var d: Decimal = .{ .buffer = undefined, .len = 0, .point = 0 };
        const bits: u64 = @bitCast(magnitude);
        const biased: i32 = @intCast(bits >> 52 & 0x7FF);
        const mantissa = (bits & ((1 << 52) - 1)) | (if (biased == 0) 0 else @as(u64, 1) << 52);
        if (mantissa == 0) return d;
        const exponent = @as(i32, @max(biased, 1)) - 1075;
        d.addInteger(mantissa, exponent);
        d.point = @intCast(d.len);
        if (exponent < 0) d.addFraction(mantissa, @intCast(-exponent));
        d.strip();
        return d;
    }

    fn addInteger(d: *Decimal, mantissa: u64, exponent: i32) void {
        const base = 1_000_000_000;
        var limbs: [36]u32 = undefined; // Lowest first, nine digits each.
        var count: usize = 0;
        var rest = if (exponent >= 0) mantissa else if (exponent <= -64) 0 else mantissa >> @intCast(-exponent);
        while (rest > 0) : (rest /= base) {
            limbs[count] = @intCast(rest % base);
            count += 1;
        }
        var left: u32 = @intCast(@max(exponent, 0));
        while (left > 0) {
            const shift: u5 = @intCast(@min(left, 29));
            left -= shift;
            var carry: u64 = 0;
            for (limbs[0..count]) |*limb| {
                carry += @as(u64, limb.*) << shift;
                limb.* = @intCast(carry % base);
                carry /= base;
            }
            if (carry > 0) {
                limbs[count] = @intCast(carry);
                count += 1;
            }
        }
        while (count > 0) {
            count -= 1;
            d.addNine(limbs[count]);
        }
    }

    /// Adds the digits of the part of `mantissa` / 2^`shift` after the point.
    fn addFraction(d: *Decimal, mantissa: u64, shift: u32) void {
        // The fraction as a binary number: word 0 is right after the point.
        var words: [36]u32 = @splat(0);
        const count = (shift + 31) / 32;
        const padded = count * 32 - shift; // Zero bits after the last one.
        var m = @as(u128, mantissa) << @intCast(padded);
        var i = count;
        while (i > 0 and m != 0) {
            i -= 1;
            words[i] = @truncate(m);
            m >>= 32;
        }
        var last = count;
        while (true) {
            while (last > 0 and words[last - 1] == 0) last -= 1;
            if (last == 0) return;
            var carry: u64 = 0;
            var k = last;
            while (k > 0) {
                k -= 1;
                carry += @as(u64, words[k]) * 1_000_000_000;
                words[k] = @truncate(carry);
                carry >>= 32;
            }
            d.addNine(@intCast(carry));
        }
    }

    /// Adds nine digits. Zeros before the first other digit only move the point.
    fn addNine(d: *Decimal, value: u32) void {
        var divisor: u32 = 100_000_000;
        while (divisor > 0) : (divisor /= 10) {
            const digit: u8 = @intCast(value / divisor % 10);
            if (d.len == 0 and digit == 0) {
                d.point -= 1;
                continue;
            }
            if (d.len == d.buffer.len) return;
            d.buffer[d.len] = digit;
            d.len += 1;
        }
    }

    fn strip(d: *Decimal) void {
        while (d.len > 0 and d.buffer[d.len - 1] == 0) d.len -= 1;
        if (d.len == 0) d.point = 0;
    }

    /// Keeps `count` digits, rounding to nearest and ties to even.
    fn round(d: *Decimal, count: i64) void {
        if (d.len == 0 or count >= d.len) return;
        if (count < 0) {
            d.len = 0;
            d.point = 0;
            return;
        }
        const keep: usize = @intCast(count);
        const next = d.buffer[keep];
        const tie = next == 5 and keep + 1 == d.len;
        const odd = keep > 0 and d.buffer[keep - 1] % 2 == 1;
        const up = if (tie) odd else next >= 5;
        d.len = keep;
        if (up) {
            while (d.len > 0 and d.buffer[d.len - 1] == 9) d.len -= 1;
            if (d.len > 0) {
                d.buffer[d.len - 1] += 1;
            } else {
                d.buffer[0] = 1;
                d.len = 1;
                d.point += 1;
            }
        }
        d.strip();
    }

    fn roundToDecimals(d: *Decimal, count: i64) void {
        d.round(d.point + count);
    }

    /// Digits after the point.
    fn decimals(d: *const Decimal) usize {
        return @intCast(@max(0, @as(i64, @intCast(d.len)) - d.point));
    }

    /// The digit `place` places after the first one of the integer part's units: 0 is the units, 1 the first decimal.
    fn digitAt(d: *const Decimal, place: i64) u8 {
        const i = d.point - 1 + place;
        return if (i < 0 or i >= d.len) '0' else '0' + d.buffer[@intCast(i)];
    }

    fn writeFixed(d: *const Decimal, w: *Writer, count: usize, keep_point: bool, commas: bool) Writer.Error!void {
        var place: i64 = -@as(i64, @max(0, d.point - 1));
        while (place <= 0) : (place += 1) {
            try w.writeByte(d.digitAt(place));
            if (commas and place < 0 and @rem(place, 3) == 0) try w.writeByte(',');
        }
        if (count > 0 or keep_point) try w.writeByte('.');
        for (0..count) |i| try w.writeByte(d.digitAt(@intCast(i + 1)));
    }

    /// Power of ten of the first digit.
    fn exponent10(d: *const Decimal) i32 {
        return if (d.len == 0) 0 else d.point - 1;
    }

    fn writeMantissa(d: *const Decimal, w: *Writer, count: usize, keep_point: bool) Writer.Error!void {
        for (0..count + 1) |i| {
            if (i == 1) try w.writeByte('.');
            try w.writeByte(if (i < d.len) '0' + d.buffer[i] else '0');
        }
        if (count == 0 and keep_point) try w.writeByte('.');
    }
};

const Conversion = struct {
    len: usize,
    kind: u8,
    minus: bool = false,
    plus: bool = false,
    space: bool = false,
    zero: bool = false,
    alternate: bool = false,
    commas: bool = false,
    width: usize = 0,
    precision: ?usize = null,

    /// `text` starts with a percent sign. Null if that does not start a conversion.
    fn parse(text: []const u8) ?Conversion {
        var c: Conversion = .{ .len = 0, .kind = 0 };
        var i: usize = 1;
        while (i < text.len) : (i += 1) switch (text[i]) {
            '-' => c.minus = true,
            '+' => c.plus = true,
            ' ' => c.space = true,
            '0' => c.zero = true,
            '#' => c.alternate = true,
            '\'' => c.commas = true,
            else => break,
        };
        c.width = parseSize(text, &i);
        if (i < text.len and text[i] == '.') {
            i += 1;
            c.precision = parseSize(text, &i);
        }
        while (i < text.len and std.mem.indexOfScalar(u8, "hlL", text[i]) != null) i += 1;
        if (i >= text.len or std.mem.indexOfScalar(u8, "diuxXofFeEgG", text[i]) == null) return null;
        c.kind = text[i];
        c.len = i + 1;
        return c;
    }

    fn parseSize(text: []const u8, i: *usize) usize {
        var size: usize = 0;
        while (i.* < text.len and std.ascii.isDigit(text[i.*])) : (i.* += 1) {
            size = @min(size * 10 + (text[i.*] - '0'), max_size);
        }
        return size;
    }

    fn write(c: Conversion, w: *Writer, value: f64) Writer.Error!void {
        // 309 digits with commas and 300 decimals, or 300 digits of precision for an integer.
        var buffer: [1024]u8 = undefined;
        var body: Writer = .fixed(&buffer);
        const finite = std.math.isFinite(value);
        var nonzero = true;
        if (std.math.isNan(value)) {
            try body.writeAll("nan");
        } else if (!finite) {
            try body.writeAll("inf");
        } else nonzero = try c.writeMagnitude(&body, @abs(value));

        const negative = value < 0 and nonzero;
        const sign: []const u8 = if (negative) "-" else if (c.plus) "+" else if (c.space) " " else "";
        const digits = body.buffered();
        const fill = c.width -| (sign.len + digits.len);
        const is_integer = std.mem.indexOfScalar(u8, "diuxXo", c.kind) != null;
        const zeros = c.zero and !c.minus and finite and !(is_integer and c.precision != null);
        if (!c.minus and !zeros) try w.splatByteAll(' ', fill);
        try w.writeAll(sign);
        if (zeros) try w.splatByteAll('0', fill);
        try w.writeAll(digits);
        if (c.minus) try w.splatByteAll(' ', fill);
    }

    /// Returns false if every digit is zero.
    fn writeMagnitude(c: Conversion, w: *Writer, magnitude: f64) Writer.Error!bool {
        var d: Decimal = .init(magnitude);
        const precision = c.precision orelse 6;
        switch (c.kind) {
            'f', 'F' => {
                d.roundToDecimals(@intCast(precision));
                try d.writeFixed(w, precision, c.alternate, c.commas);
            },
            'e', 'E' => {
                d.round(@intCast(precision + 1));
                try d.writeMantissa(w, precision, c.alternate);
                try c.writeExponent(w, d.exponent10());
            },
            'g', 'G' => {
                const significant: i32 = @intCast(@max(precision, 1));
                d.round(significant);
                const exponent = d.exponent10();
                if (exponent < -4 or exponent >= significant) {
                    const count: usize = if (c.alternate) @intCast(significant - 1) else d.len - 1;
                    try d.writeMantissa(w, count, c.alternate);
                    try c.writeExponent(w, exponent);
                } else {
                    const count: usize = if (c.alternate) @intCast(significant - 1 - exponent) else d.decimals();
                    try d.writeFixed(w, count, c.alternate, c.commas);
                }
            },
            'd', 'i', 'u' => {
                d.roundToDecimals(0);
                const digits: usize = @intCast(@max(d.point, 1));
                if (c.precision) |p| try w.splatByteAll('0', p -| digits);
                try d.writeFixed(w, 0, false, c.commas);
            },
            else => {
                const integer: u64 = if (magnitude >= 0x1p64) std.math.maxInt(u64) else @intFromFloat(@round(magnitude));
                var buffer: [64]u8 = undefined;
                const base: u8 = if (c.kind == 'o') 8 else 16;
                const len = std.fmt.printInt(&buffer, integer, base, if (c.kind == 'X') .upper else .lower, .{});
                if (c.alternate and integer != 0) try w.writeAll(switch (c.kind) {
                    'x' => "0x",
                    'X' => "0X",
                    else => "0",
                });
                if (c.precision) |p| try w.splatByteAll('0', p -| len);
                try w.writeAll(buffer[0..len]);
                return integer != 0;
            },
        }
        return d.len > 0;
    }

    fn writeExponent(c: Conversion, w: *Writer, exponent: i32) Writer.Error!void {
        try w.writeByte(if (std.ascii.isUpper(c.kind)) 'E' else 'e');
        try w.writeByte(if (exponent < 0) '-' else '+');
        if (@abs(exponent) < 10) try w.writeByte('0');
        try w.print("{d}", .{@abs(exponent)});
    }
};

/// All tics of an axis get the decimals that the step needs: 0.0 0.5 1.0. Values between those get more.
/// Steps of 1e8 and up, and values near zero with steps below 1e-5, are written like 2.5e-6.
fn writePlain(w: *Writer, value: f64, step_in: f64) Writer.Error!void {
    if (!std.math.isFinite(value)) return w.print("{d}", .{value});
    if (value == 0 and !(@abs(step_in) < 1e8)) return w.writeByte('0');
    const magnitude = @abs(value);
    const step = if (std.math.isFinite(step_in) and step_in != 0) @abs(step_in) else magnitude;

    var s: Decimal = .init(step);
    s.round(9);
    // A step such as 1/3 has no last digit. Three of them tell its tics apart.
    const endless = s.len > 6;
    if (endless) s.round(3);
    const extra: i64 = if (endless) 0 else 3;
    const last_place = @as(i64, @intCast(s.len)) - s.point; // Can be negative: -2 for a step of 500.

    var d: Decimal = .init(magnitude);
    if (step >= 1e8 or magnitude >= 1e15 or (step < 1e-5 and magnitude < 1e-3)) {
        d.roundToDecimals(last_place + extra);
        if (d.len == 0) return w.writeByte('0');
        if (value < 0) try w.writeByte('-');
        try d.writeMantissa(w, d.len - 1, false);
        return w.print("e{d}", .{d.exponent10()});
    }
    d.roundToDecimals(@max(0, last_place) + extra);
    if (value < 0 and d.len > 0) try w.writeByte('-');
    try d.writeFixed(w, @max(d.decimals(), s.decimals()), false, false);
}

const testing = std.testing;

fn expectFormat(expected: []const u8, format: ?[]const u8, value: f64, step: f64) !void {
    var buffer: [4096]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try formatNumber(&w, format, value, step);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "plain numbers" {
    try expectFormat("0.0", null, 0, 0.5);
    try expectFormat("0.5", null, 0.5, 0.5);
    try expectFormat("1.0", null, 1, 0.5);
    try expectFormat("0.3", null, 0.1 + 0.2, 0.1);
    try expectFormat("0.0", null, -1e-17, 0.1);
    try expectFormat("-0.1", null, -0.1, 0.1);
    try expectFormat("-20", null, -20, 10);
    try expectFormat("2000000", null, 2e6, 5e5);
    try expectFormat("0.25", null, 0.25, 0.25);
    try expectFormat("0.03125", null, 1.0 / 32.0, 1.0 / 32.0);
    try expectFormat("0.5", null, 0.5, 1);
    try expectFormat("0.333", null, 1.0 / 3.0, 1);
    try expectFormat("0.667", null, 2.0 / 3.0, 1.0 / 3.0);
    try expectFormat("1.000", null, 1, 1.0 / 3.0);
    try expectFormat("1.000001", null, 1.000001, 1e-6);
    try expectFormat("0.00002", null, 2e-5, 1e-5);
    try expectFormat("2.5e-6", null, 2.5e-6, 5e-7);
    try expectFormat("0", null, 0, 5e-7);
    try expectFormat("-1.5e10", null, -1.5e10, 5e9);
    try expectFormat("2e8", null, 2e8, 1e8);
    try expectFormat("0", null, 0, 1e8);
    try expectFormat("3e15", null, 3e15, 1);
    try expectFormat("7", null, 7, 0);
    try expectFormat("nan", null, std.math.nan(f64), 1);
    try expectFormat("1e300", null, 1e300, 1e299);
}

test "printf formats" {
    try expectFormat("12.5%", "%.1f%%", 12.5, 1);
    try expectFormat("$1,234,568", "$%'.0f", 1234567.8, 1);
    try expectFormat("-1,000", "%'d", -1000, 1);
    try expectFormat("100", "%'d", 100, 1);
    try expectFormat("3", "%d", 2.9999999, 1);
    try expectFormat("ff 0XFF 377", "%x %#X %o", 255, 1);
    try expectFormat("1e+06 1e-05", "%g 1e-05", 1e6, 1);
    try expectFormat("   +5|5    |00005", "%+5g|%-5d|%05d", 5, 1);
    try expectFormat("0", "%.0f", -0.3, 1);
    try expectFormat("0.0", "%.1f", -1e-17, 0.5);
    try expectFormat("50% yes 5", "50% yes %g", 5, 1);
    try expectFormat("100%", "100%", 5, 1);
    try expectFormat("%s %", "%s %", 5, 1);
    try expectFormat("2 2.67", "%.0f 2.67", 2.5, 1);
    try expectFormat("2.67", "%.2f", 2.675, 1);
    try expectFormat("5.000000", "%lf", 5, 1);
    try expectFormat("1267650600228229401496703205376", "%.0f", 0x1p100, 1);
}

test "extremes fit" {
    var buffer: [8192]u8 = undefined;
    for ([_]f64{ 0, 5e-324, std.math.floatMin(f64), std.math.floatMax(f64), -std.math.floatMax(f64), std.math.inf(f64), 1e22, 0.1 }) |v| {
        for ([_]?[]const u8{ null, "%'#+0999999999.999999999f", "%.999g", "%.999e", "%.999d", "%#999.999x", "%f", "%.0e" }) |f| {
            for ([_]f64{ 0, 1, 5e-324, 1e308, std.math.nan(f64), std.math.inf(f64), -1, 1.0 / 3.0 }) |step| {
                var w: Writer = .fixed(&buffer);
                try formatNumber(&w, f, v, step);
            }
        }
    }
    try expectFormat("5e-324", "%.0e", 5e-324, 0);
}

test "random values and steps" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var buffer: [8192]u8 = undefined;
    for (0..20000) |_| {
        const value: f64 = @bitCast(random.int(u64));
        const step: f64 = @bitCast(random.int(u64));
        var w: Writer = .fixed(&buffer);
        try formatNumber(&w, null, value, step);
        try formatNumber(&w, "%g %f %e", value, step);
    }
}

test unknownConversion {
    for ([_][]const u8{ "%g", "%d%%", "%.2f%", "100%", "%'.0f kW", "% g", "%% Y", "%5.1lf%%" }) |f| try std.testing.expectEqual(null, unknownConversion(f));
    try std.testing.expectEqualStrings("%Y", unknownConversion("%Y-%m-%d").?);
    try std.testing.expectEqualStrings("%H", unknownConversion("%d. %H").?);
}
