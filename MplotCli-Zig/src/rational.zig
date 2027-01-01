//! Exact fractions, as written in the script: 3, 1/2, -1-1/2.
const std = @import("std");

pub const Rational = struct {
    num: i64,
    /// Always positive.
    den: i64,

    pub fn fromInt(n: i64) Rational {
        return .{ .num = n, .den = 1 };
    }

    /// Reduced to lowest terms.
    pub fn init(num: i64, den: i64) error{DivisionByZero}!Rational {
        if (den == 0) return error.DivisionByZero;
        const g: i64 = @intCast(@max(1, std.math.gcd(@abs(num), @abs(den))));
        const sign: i64 = if (den < 0) -1 else 1;
        return .{ .num = sign * @divExact(num, g), .den = sign * @divExact(den, g) };
    }

    pub fn toFloat(r: Rational) f64 {
        return @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den));
    }
};

test Rational {
    const r = try Rational.init(6, -4);
    try std.testing.expectEqual(Rational{ .num = -3, .den = 2 }, r);
    try std.testing.expectEqual(-1.5, r.toFloat());
    try std.testing.expectError(error.DivisionByZero, Rational.init(1, 0));
}
