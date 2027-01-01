//! Date and time formats, for reading times from data and for writing tic labels.
//!
//! A format with a '%' uses strftime specifiers. Any other format uses letters, in either case:
//!
//!   yy yyyy        2 or 4 digit year
//!   m mm mmm mmmm  month: 1, 01, Jan, January
//!   d dd ddd dddd  day: 5, 05, Mon, Monday
//!   h hh           24 hour: 9, 09
//!   c cc           12 hour (clock): 9, 09
//!   n nn           minute, always 2 digits
//!   s ss           second, always 2 digits
//!   ampm am/pm     am or pm, always written in lowercase
//!
//! Of the strftime specifiers, %Z and the ones that depend on a locale are missing, and so are widths. Times have no time
//! zone: reading %z moves a time to UTC, and writing it gives +0000.
//!
//! Other characters in a format with letters stand for themselves. A backslash does that for the next character, and single quotes for the
//! text between them.
const std = @import("std");
const diag = @import("diag.zig");
const kernel = @import("kernels/data.zig");
const Allocator = std.mem.Allocator;

pub const default_data_format = "%Y-%m-%d %H:%M";

const Field = enum {
    year,
    year_of_century,
    month,
    month_short,
    month_long,
    day,
    weekday_short,
    weekday_long,
    day_of_year,
    hour,
    hour12,
    minute,
    second,
    am_pm,
    /// Distance from UTC.
    zone,
    /// Seconds since 1970.
    epoch,
    century,
    /// 0 is Sunday.
    weekday_from_0,
    /// 7 is Sunday.
    weekday_to_7,
    /// Weeks that start on Sunday or Monday. Days before the first one are in week 0.
    week_from_sunday,
    week_from_monday,
    /// ISO 8601: week 1 has the year's first Thursday.
    iso_week,
    iso_year,
    iso_year_of_century,

    /// A field that only says when during the day.
    fn inDay(f: Field) bool {
        return switch (f) {
            .hour, .hour12, .minute, .second, .am_pm, .zone => true,
            else => false,
        };
    }

    fn isNumber(f: Field) bool {
        return switch (f) {
            .month_short, .month_long, .weekday_short, .weekday_long, .am_pm, .zone => false,
            else => true,
        };
    }
};

const Padding = enum { none, zero, space };

const Part = union(enum) {
    literal: []const u8,
    field: struct { kind: Field, padding: Padding = .zero },
};

pub const Format = struct {
    /// As written in the script.
    text: []const u8,
    parts: []const Part,
    /// Set when every field of a padded time has a fixed place.
    template: ?kernel.TimeTemplate,
};

pub fn compile(gpa: Allocator, text: []const u8, warnings: *std.ArrayList([]const u8)) diag.Error!Format {
    var builder: Builder = .{ .gpa = gpa };
    if (std.mem.indexOfScalar(u8, text, '%') != null) {
        try compileSpecifiers(&builder, text);
    } else {
        try compileLetters(&builder, text);
    }
    try builder.endLiteral();
    const parts = builder.parts.items;
    if (std.mem.indexOfScalar(u8, text, '%') == null and monthAfterHour(parts)) {
        try warnings.append(gpa, try std.fmt.allocPrint(
            gpa,
            "Warning: in time format \"{s}\", 'm' after an hour and ':' is month. Use 'n' or 'nn' for minutes.",
            .{text},
        ));
    }
    return .{ .text = text, .parts = parts, .template = makeTemplate(parts) };
}

/// What times in a format say about their date.
pub const Dates = struct { year: bool = true, day: bool = true };

pub fn datesOf(f: *const Format) Dates {
    var dates: Dates = .{ .year = false, .day = false };
    for (f.parts) |part| if (part == .field) switch (part.field.kind) {
        .epoch => return .{},
        .year, .year_of_century, .iso_year => dates = .{},
        .month, .month_short, .month_long, .day, .day_of_year => dates.day = true,
        else => {},
    };
    return dates;
}

const Builder = struct {
    gpa: Allocator,
    parts: std.ArrayList(Part) = .empty,
    literal: std.ArrayList(u8) = .empty,

    fn addLiteral(b: *Builder, text: []const u8) Allocator.Error!void {
        try b.literal.appendSlice(b.gpa, text);
    }
    fn endLiteral(b: *Builder) Allocator.Error!void {
        if (b.literal.items.len == 0) return;
        try b.parts.append(b.gpa, .{ .literal = b.literal.items });
        b.literal = .empty;
    }
    fn addField(b: *Builder, kind: Field, padding: Padding) Allocator.Error!void {
        try b.endLiteral();
        try b.parts.append(b.gpa, .{ .field = .{ .kind = kind, .padding = padding } });
    }
};

fn compileLetters(b: *Builder, text: []const u8) diag.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\\') {
            if (i + 1 < text.len) try b.addLiteral(text[i + 1 ..][0..1]);
            i += 2;
            continue;
        }
        if (text[i] == '\'') {
            const end = std.mem.indexOfScalarPos(u8, text, i + 1, '\'') orelse
                return diag.fail(b.gpa, "Unterminated single quote in time format \"{s}\".", .{text});
            try b.addLiteral(text[i + 1 .. end]);
            i = end + 1;
            continue;
        }
        const am_pm_len: usize = if (std.ascii.startsWithIgnoreCase(text[i..], "am/pm"))
            5
        else if (std.ascii.startsWithIgnoreCase(text[i..], "ampm"))
            4
        else
            0;
        if (am_pm_len > 0) {
            try b.addField(.am_pm, .zero);
            i += am_pm_len;
            continue;
        }
        const letter = std.ascii.toLower(text[i]);
        if (std.mem.indexOfScalar(u8, "ymdhcns", letter) == null) {
            try b.addLiteral(text[i..][0..1]);
            i += 1;
            continue;
        }
        var count: usize = 1;
        while (i + count < text.len and std.ascii.toLower(text[i + count]) == letter) count += 1;
        const kind, const padding = letterField(letter, count) orelse {
            const help = switch (letter) {
                'y' => "use yy or yyyy",
                'm' => "use m, mm, mmm, or mmmm",
                'd' => "use d, dd, ddd, or dddd",
                'h' => "use h or hh",
                'c' => "use c or cc",
                'n' => "use n or nn",
                else => "use s or ss",
            };
            const run = try b.gpa.alloc(u8, count);
            @memset(run, letter);
            return diag.fail(
                b.gpa,
                "'{s}' is not valid in time format \"{s}\"; {s}. Use a backslash or single quotes for literal text.",
                .{ run, text, help },
            );
        };
        try b.addField(kind, padding);
        i += count;
    }
}

fn letterField(letter: u8, count: usize) ?struct { Field, Padding } {
    const short: Padding = if (count == 1) .none else .zero;
    return switch (letter) {
        'y' => switch (count) {
            2 => .{ .year_of_century, .zero },
            4 => .{ .year, .zero },
            else => null,
        },
        'm' => switch (count) {
            1, 2 => .{ .month, short },
            3 => .{ .month_short, .zero },
            4 => .{ .month_long, .zero },
            else => null,
        },
        'd' => switch (count) {
            1, 2 => .{ .day, short },
            3 => .{ .weekday_short, .zero },
            4 => .{ .weekday_long, .zero },
            else => null,
        },
        'h' => if (count <= 2) .{ .hour, short } else null,
        'c' => if (count <= 2) .{ .hour12, short } else null,
        'n' => if (count <= 2) .{ .minute, .zero } else null,
        's' => if (count <= 2) .{ .second, .zero } else null,
        else => null,
    };
}

/// In some other languages 'mm' is minutes, so a month after "hh:" is probably a mistake.
fn monthAfterHour(parts: []const Part) bool {
    if (parts.len < 3) return false;
    for (parts[0 .. parts.len - 2], parts[1 .. parts.len - 1], parts[2..]) |hour, colon, month| {
        if (hour != .field or colon != .literal or month != .field) continue;
        if (hour.field.kind != .hour and hour.field.kind != .hour12) continue;
        if (month.field.kind == .month and std.mem.eql(u8, colon.literal, ":")) return true;
    }
    return false;
}

fn compileSpecifiers(b: *Builder, text: []const u8) diag.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '%') {
            try b.addLiteral(text[i..][0..1]);
            continue;
        }
        const start = i;
        i += 1;
        // %1d and %-d write a number without padding.
        const bare = i < text.len and (text[i] == '1' or text[i] == '-');
        if (bare) i += 1;
        if (i >= text.len) {
            return diag.fail(b.gpa, "Time format \"{s}\" ends in the middle of a '%' specifier.", .{text});
        }
        const padding: Padding = if (bare) .none else .zero;
        switch (text[i]) {
            '%' => try b.addLiteral("%"),
            'Y' => try b.addField(.year, .zero),
            'y' => try b.addField(.year_of_century, .zero),
            'm' => try b.addField(.month, padding),
            'd' => try b.addField(.day, padding),
            'e' => try b.addField(.day, if (bare) .none else .space),
            'H' => try b.addField(.hour, padding),
            'k' => try b.addField(.hour, if (bare) .none else .space),
            'I' => try b.addField(.hour12, padding),
            'l' => try b.addField(.hour12, if (bare) .none else .space),
            'M' => try b.addField(.minute, padding),
            'S' => try b.addField(.second, padding),
            'p', 'P' => try b.addField(.am_pm, .zero),
            'b', 'h' => try b.addField(.month_short, .zero),
            'B' => try b.addField(.month_long, .zero),
            'a' => try b.addField(.weekday_short, .zero),
            'A' => try b.addField(.weekday_long, .zero),
            'j' => try b.addField(.day_of_year, padding),
            'n' => try b.addLiteral("\n"),
            't' => try b.addLiteral("\t"),
            'z' => try b.addField(.zone, .zero),
            'C' => try b.addField(.century, .zero),
            'w' => try b.addField(.weekday_from_0, .none),
            'u' => try b.addField(.weekday_to_7, .none),
            'U' => try b.addField(.week_from_sunday, padding),
            'W' => try b.addField(.week_from_monday, padding),
            'V' => try b.addField(.iso_week, padding),
            'G' => try b.addField(.iso_year, .zero),
            'g' => try b.addField(.iso_year_of_century, .zero),
            's' => try b.addField(.epoch, .zero),
            'F' => {
                try b.addField(.year, .zero);
                try b.addLiteral("-");
                try b.addField(.month, .zero);
                try b.addLiteral("-");
                try b.addField(.day, .zero);
            },
            'D' => {
                try b.addField(.month, .zero);
                try b.addLiteral("/");
                try b.addField(.day, .zero);
                try b.addLiteral("/");
                try b.addField(.year_of_century, .zero);
            },
            'T', 'R', 'r' => |c| {
                try b.addField(if (c == 'r') .hour12 else .hour, .zero);
                try b.addLiteral(":");
                try b.addField(.minute, .zero);
                if (c != 'R') {
                    try b.addLiteral(":");
                    try b.addField(.second, .zero);
                }
                if (c == 'r') {
                    try b.addLiteral(" ");
                    try b.addField(.am_pm, .zero);
                }
            },
            else => {
                const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
                return diag.fail(
                    b.gpa,
                    "'{s}' is not supported in time format \"{s}\".",
                    .{ text[start..@min(text.len, i + len)], text },
                );
            },
        }
    }
}

/// Checks a format for reading times. Weeks and centuries are only for writing.
pub fn checkReadable(gpa: Allocator, f: *const Format) diag.Error!void {
    for (f.parts) |part| if (part == .field) {
        const code = switch (part.field.kind) {
            .century => "%C",
            .week_from_sunday => "%U",
            .week_from_monday => "%W",
            .iso_week => "%V",
            .iso_year => "%G",
            .iso_year_of_century => "%g",
            else => continue,
        };
        return diag.fail(gpa, "'{s}' is only for tic labels, and cannot be read from data with time format \"{s}\".", .{ code, f.text });
    };
}

fn makeTemplate(parts: []const Part) ?kernel.TimeTemplate {
    const size = kernel.template_len;
    var len: usize = 0;
    for (parts) |part| len += switch (part) {
        .literal => |text| text.len,
        .field => |f| if (f.kind == .year) 4 else 2,
    };
    if (len > size) return null;

    var template: kernel.TimeTemplate = .{
        .len = @intCast(len),
        .year = size,
        .four_digit_year = false,
        .month = size,
        .day = size,
    };
    var at = size - len;
    for (parts) |part| switch (part) {
        .literal => |text| {
            @memset(template.literal[at..][0..text.len], 0xFF);
            @memcpy(template.expected[at..][0..text.len], text);
            at += text.len;
        },
        .field => |f| {
            const place = switch (f.kind) {
                .year, .year_of_century => &template.year,
                .month => &template.month,
                .day => &template.day,
                .hour => &template.hour,
                .minute => &template.minute,
                .second => &template.second,
                else => return null,
            };
            if (place.* != size) return null;
            place.* = @intCast(at);
            if (f.kind == .year) template.four_digit_year = true;
            const digits: usize = if (f.kind == .year) 4 else 2;
            @memset(template.digit[at..][0..digits], 0xFF);
            at += digits;
        },
    };
    if (template.year == size or template.month == size or template.day == size) return null;
    return template;
}

const month_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};
const weekday_names = [_][]const u8{
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
};

const Reader = struct {
    text: []const u8,
    pos: usize = 0,

    fn skipSpace(r: *Reader) void {
        while (r.pos < r.text.len and isSpace(r.text[r.pos])) r.pos += 1;
    }
    fn atDigit(r: *const Reader) bool {
        return r.pos < r.text.len and std.ascii.isDigit(r.text[r.pos]);
    }
    /// One up to `max` digits.
    fn number(r: *Reader, max: usize) ?u32 {
        r.skipSpace();
        const start = r.pos;
        var value: u32 = 0;
        while (r.atDigit() and r.pos - start < max) : (r.pos += 1) value = value * 10 + (r.text[r.pos] - '0');
        return if (r.pos == start) null else value;
    }
    /// Digits after a point, as a fraction. Zero if there is no point with a digit after it.
    fn fraction(r: *Reader) f64 {
        if (r.pos + 1 >= r.text.len or r.text[r.pos] != '.' or !std.ascii.isDigit(r.text[r.pos + 1])) return 0;
        r.pos += 1;
        var value: f64 = 0;
        var scale: f64 = 1;
        while (r.atDigit()) : (r.pos += 1) {
            if (scale >= 1e15) continue;
            value = value * 10 + @as(f64, @floatFromInt(r.text[r.pos] - '0'));
            scale *= 10;
        }
        return value / scale;
    }
    /// A name or its first three letters. Returns its index.
    fn name(r: *Reader, names: []const []const u8) ?u32 {
        r.skipSpace();
        const rest = r.text[r.pos..];
        for (names, 0..) |n, i| {
            if (!std.ascii.startsWithIgnoreCase(rest, n[0..3])) continue;
            r.pos += if (std.ascii.startsWithIgnoreCase(rest, n)) n.len else 3;
            return @intCast(i);
        }
        return null;
    }
    /// Space in a format matches any amount of space.
    fn literal(r: *Reader, text: []const u8) bool {
        for (text) |c| {
            if (isSpace(c)) {
                r.skipSpace();
            } else {
                if (r.pos >= r.text.len or r.text[r.pos] != c) return false;
                r.pos += 1;
            }
        }
        return true;
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

/// Seconds since 1970, or null if the text does not match.
///
/// Zero padding is optional. Text after the time is ignored, unless it shows that the format is a wrong guess: more
/// digits, or an am or pm that the format does not have. A time of day may be cut short, so a date alone is its
/// midnight. A format without a date gives a time on 1970-01-01.
pub fn parseTime(f: *const Format, text: []const u8) ?f64 {
    var r: Reader = .{ .text = std.mem.trim(u8, text, " \t\r\n") };
    if (r.text.len == 0) return null;

    var year: u32 = 1970;
    var month: u32 = 1;
    var day: u32 = 1;
    var day_of_year: ?u32 = null;
    var hour: u32 = 0;
    var minute: u32 = 0;
    var second: u32 = 0;
    var fraction: f64 = 0;
    var pm: ?bool = null;
    var zone: i64 = 0;
    var has_date = false;

    for (f.parts, 0..) |part, index| {
        if (r.pos >= r.text.len and has_date) {
            if (onlyTimeOfDay(f.parts[index..])) break;
            return null;
        }
        switch (part) {
            .literal => |literal| if (!r.literal(literal)) return null,
            .field => |field| {
                switch (field.kind) {
                    .year => {
                        r.skipSpace();
                        const start = r.pos;
                        year = r.number(4) orelse return null;
                        if (r.pos - start != 4) return null;
                    },
                    .year_of_century => {
                        year = r.number(2) orelse return null;
                        year += if (year < 69) 2000 else 1900;
                    },
                    .month => month = r.number(2) orelse return null,
                    .month_short, .month_long => month = 1 + (r.name(&month_names) orelse return null),
                    .day => day = r.number(2) orelse return null,
                    .weekday_short, .weekday_long => _ = r.name(&weekday_names) orelse return null,
                    .day_of_year => day_of_year = r.number(3) orelse return null,
                    .hour, .hour12 => hour = r.number(2) orelse return null,
                    .minute => minute = r.number(2) orelse return null,
                    .second => {
                        second = r.number(2) orelse return null;
                        const next = index + 1;
                        const point_is_literal = next < f.parts.len and f.parts[next] == .literal and
                            f.parts[next].literal[0] == '.';
                        if (!point_is_literal) fraction = r.fraction();
                    },
                    .am_pm => pm = readAmPm(&r) orelse return null,
                    .zone => zone = readZone(&r) orelse return null,
                    .weekday_from_0, .weekday_to_7 => if ((r.number(1) orelse return null) > 7) return null,
                    .epoch => return readEpoch(&r),
                    .century, .week_from_sunday, .week_from_monday, .iso_week, .iso_year, .iso_year_of_century => return null,
                }
                if (!field.kind.inDay()) has_date = true;
            },
        }
    }

    const ends_in_number = f.parts.len > 0 and f.parts[f.parts.len - 1] == .field and
        f.parts[f.parts.len - 1].field.kind.isNumber();
    if (ends_in_number and r.atDigit()) return null;
    if (pm) |is_pm| {
        if (hour > 12 and !is_pm) return null;
        if (is_pm and hour < 12) hour += 12;
        if (!is_pm and hour == 12) hour = 0;
    } else {
        r.skipSpace();
        if (readAmPm(&r) != null) return null;
    }
    // 24:00 is the end of the day.
    if (hour > 24 or minute > 59 or second > 60) return null;
    if (hour == 24 and (minute > 0 or second > 0)) return null;

    var days: i64 = kernel.daysFromDate(year, month, day) orelse return null;
    if (day_of_year) |n| {
        const length: u32 = 337 + kernel.daysInMonth(year, 2);
        if (n < 1 or n > length) return null;
        days = (kernel.daysFromDate(year, 1, 1) orelse return null) + @as(i64, n) - 1;
    }
    const whole = days * 86400 + @as(i64, hour) * 3600 + minute * 60 + second - zone;
    return @as(f64, @floatFromInt(whole)) + fraction;
}

fn onlyTimeOfDay(parts: []const Part) bool {
    for (parts) |part| if (part == .field and !part.field.kind.inDay()) return false;
    return true;
}

fn readAmPm(r: *Reader) ?bool {
    r.skipSpace();
    const rest = r.text[r.pos..];
    if (rest.len < 2 or std.ascii.toLower(rest[1]) != 'm') return null;
    if (rest.len > 2 and std.ascii.isAlphanumeric(rest[2])) return null;
    const pm = switch (std.ascii.toLower(rest[0])) {
        'a' => false,
        'p' => true,
        else => return null,
    };
    r.pos += 2;
    return pm;
}

/// "+0130", "-05:00", "+02" or "Z", in seconds.
fn readZone(r: *Reader) ?i64 {
    r.skipSpace();
    if (r.pos >= r.text.len) return null;
    const sign: i64 = switch (r.text[r.pos]) {
        'Z', 'z' => 0,
        '+' => 1,
        '-' => -1,
        else => return null,
    };
    r.pos += 1;
    if (sign == 0) return 0;
    const hours = r.number(2) orelse return null;
    if (r.pos + 1 < r.text.len and r.text[r.pos] == ':' and std.ascii.isDigit(r.text[r.pos + 1])) r.pos += 1;
    const minutes = if (r.atDigit()) r.number(2).? else 0;
    if (hours > 24 or minutes > 59) return null;
    return sign * (@as(i64, hours) * 3600 + minutes * 60);
}

fn readEpoch(r: *Reader) ?f64 {
    r.skipSpace();
    const negative = r.pos < r.text.len and r.text[r.pos] == '-';
    if (negative) r.pos += 1;
    const start = r.pos;
    var value: f64 = 0;
    while (r.atDigit()) : (r.pos += 1) {
        // 15 digits are exact in a float and far beyond any date.
        if (r.pos - start >= 15) return null;
        value = value * 10 + @as(f64, @floatFromInt(r.text[r.pos] - '0'));
    }
    if (r.pos == start) return null;
    value += r.fraction();
    return if (negative) -value else value;
}

pub const Civil = struct {
    year: i64,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    /// 0 is Sunday.
    weekday: u8,
    /// 1 is January 1.
    day_of_year: u16,
};

const IsoWeek = struct {
    year: i64,
    week: u32,

    /// A week belongs to the year that its Thursday is in.
    fn of(t: Civil) IsoWeek {
        const from_monday: i64 = (t.weekday + 6) % 7;
        const thursday = @as(i64, t.day_of_year) + 3 - from_monday;
        const length = daysInYear(t.year);
        if (thursday < 1) return .{ .year = t.year - 1, .week = weekOf(thursday + daysInYear(t.year - 1)) };
        if (thursday > length) return .{ .year = t.year + 1, .week = weekOf(thursday - length) };
        return .{ .year = t.year, .week = weekOf(thursday) };
    }
    fn weekOf(day_of_year: i64) u32 {
        return @intCast(@divFloor(day_of_year + 6, 7));
    }
    fn daysInYear(year: i64) i64 {
        return if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 366 else 365;
    }
};

/// Calendar date and time of day, rounded down to whole seconds. Null beyond the years -9999 to 9999.
pub fn civil(seconds: f64) ?Civil {
    // Arithmetic on tic positions can end up just below a whole second.
    const nearest = @round(seconds);
    const whole = if (@abs(seconds - nearest) < 1e-3) nearest else @floor(seconds);
    if (!(whole >= -377705116800 and whole < 253402300800)) return null;
    const total: i64 = @intFromFloat(whole);
    const days = @divFloor(total, 86400);
    const in_day: u32 = @intCast(@mod(total, 86400));

    // Days since 0000-03-01, in eras of 400 years.
    const shifted = days + 719468;
    const era = @divFloor(shifted, 146097);
    const day_of_era: u32 = @intCast(@mod(shifted, 146097));
    const year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36524 - day_of_era / 146096) / 365;
    const from_march = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    const m = (5 * from_march + 2) / 153;
    const month: u32 = if (m < 10) m + 3 else m - 9;
    const year = @as(i64, year_of_era) + era * 400 + @intFromBool(month <= 2);
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const before_march: u32 = 59 + @as(u32, @intFromBool(leap));
    return .{
        .year = year,
        .month = @intCast(month),
        .day = @intCast(from_march - (153 * m + 2) / 5 + 1),
        .hour = @intCast(in_day / 3600),
        .minute = @intCast(in_day / 60 % 60),
        .second = @intCast(in_day % 60),
        .weekday = @intCast(@mod(days + 4, 7)),
        .day_of_year = @intCast(1 + if (month <= 2) from_march - 306 else from_march + before_march),
    };
}

/// Writes nothing if the time is not a number or beyond the years -9999 to 9999.
pub fn formatTime(f: *const Format, seconds: f64, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const t = civil(seconds) orelse return;
    for (f.parts) |part| switch (part) {
        .literal => |text| try w.writeAll(text),
        .field => |field| switch (field.kind) {
            .year => try writeYear(w, t.year),
            .year_of_century => try writeNumber(w, @intCast(@mod(t.year, 100)), 2, .zero),
            .month => try writeNumber(w, t.month, 2, field.padding),
            .month_short => try w.writeAll(month_names[t.month - 1][0..3]),
            .month_long => try w.writeAll(month_names[t.month - 1]),
            .day => try writeNumber(w, t.day, 2, field.padding),
            .weekday_short => try w.writeAll(weekday_names[t.weekday][0..3]),
            .weekday_long => try w.writeAll(weekday_names[t.weekday]),
            .day_of_year => try writeNumber(w, t.day_of_year, 3, field.padding),
            .hour => try writeNumber(w, t.hour, 2, field.padding),
            .hour12 => try writeNumber(w, (t.hour + 11) % 12 + 1, 2, field.padding),
            .minute => try writeNumber(w, t.minute, 2, field.padding),
            .second => try writeNumber(w, t.second, 2, field.padding),
            .am_pm => try w.writeAll(if (t.hour < 12) "am" else "pm"),
            .zone => try w.writeAll("+0000"),
            .century => try writeNumber(w, @intCast(@divFloor(@abs(t.year), 100)), 2, .zero),
            .weekday_from_0 => try writeNumber(w, t.weekday, 1, .none),
            .weekday_to_7 => try writeNumber(w, if (t.weekday == 0) 7 else t.weekday, 1, .none),
            .week_from_sunday => try writeNumber(w, (t.day_of_year + 6 - t.weekday) / 7, 2, field.padding),
            .week_from_monday => try writeNumber(w, (t.day_of_year + 6 - (t.weekday + 6) % 7) / 7, 2, field.padding),
            .iso_week => try writeNumber(w, IsoWeek.of(t).week, 2, field.padding),
            .iso_year => try writeYear(w, IsoWeek.of(t).year),
            .iso_year_of_century => try writeNumber(w, @intCast(@mod(IsoWeek.of(t).year, 100)), 2, .zero),
            .epoch => try w.print("{d}", .{@as(i64, @intFromFloat(@floor(seconds)))}),
        },
    };
}

fn writeYear(w: *std.Io.Writer, year: i64) std.Io.Writer.Error!void {
    if (year < 0) try w.writeByte('-');
    try writeNumber(w, @intCast(@abs(year)), 4, .zero);
}

fn writeNumber(w: *std.Io.Writer, value: u32, width: usize, padding: Padding) std.Io.Writer.Error!void {
    var buffer: [10]u8 = undefined;
    const digits = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch return;
    if (padding != .none and digits.len < width) {
        try w.splatByteAll(if (padding == .zero) '0' else ' ', width - digits.len);
    }
    try w.writeAll(digits);
}

const testing = std.testing;

fn testFormat(arena: *std.heap.ArenaAllocator, text: []const u8) !Format {
    var warnings: std.ArrayList([]const u8) = .empty;
    return compile(arena.allocator(), text, &warnings);
}

fn expectTime(format: []const u8, text: []const u8, expected: ?f64) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try testFormat(&arena, format);
    testing.expectEqual(expected, parseTime(&f, text)) catch |err| {
        std.debug.print("format \"{s}\", text \"{s}\"\n", .{ format, text });
        return err;
    };
}

fn expectText(format: []const u8, seconds: f64, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try testFormat(&arena, format);
    var buffer: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try formatTime(&f, seconds, &w);
    try testing.expectEqualStrings(expected, w.buffered());
}

const sample = 1772784245; // 2026-03-06T08:04:05, a Friday

test "read times" {
    try expectTime("yyyy-mm-dd hh:nn:ss", "2026-03-06 08:04:05", sample);
    try expectTime("YYYY-MM-DDThh:nn:ss", "2026-03-06T08:04:05", sample);
    try expectTime("%Y-%m-%d %H:%M:%S", "2026-3-6 8:4:5", sample);
    try expectTime("%F %T", "  2026-03-06   08:04:05\r", sample);
    try expectTime("m/d/yyyy h:nn:ss", "03/06/2026 08:04:05", sample);
    try expectTime("m/d/yy c:nn:ss ampm", "3/6/26 8:04:05 AM", sample);
    try expectTime("m/d/yy c:nn:ss ampm", "3/6/26 8:04:05 pm", sample + 12 * 3600);
    try expectTime("h:nn ampm", "12:00 am", 0);
    try expectTime("h:nn ampm", "12:00 pm", 43200);
    try expectTime("dddd, mmmm d yyyy hh:nn:ss", "Friday, March 6 2026 08:04:05", sample);
    try expectTime("%a %b %e %Y %H:%M:%S", "fri MAR  6 2026 08:04:05", sample);
    try expectTime("%Y%m%d%H%M%S", "20260306080405", sample);
    try expectTime("%Y-%j", "2026-065", sample - 8 * 3600 - 245);
    try expectTime("%Y-%m-%dT%H:%M:%S%z", "2026-03-06T10:04:05+0200", sample);
    try expectTime("%Y-%m-%dT%H:%M:%S%z", "2026-03-06T03:34:05-04:30", sample);
    try expectTime("%Y-%m-%d %T %z", "2026-03-06 08:04:05 Z", sample);
    try expectTime("%z %F %T", "-01 2026-03-06 07:04:05", sample);
    try expectTime("%F %r", "2026-03-06 08:04:05 AM", sample);
    try expectTime("%u %F%n%T", "5 2026-03-06 08:04:05", sample);
    try expectTime("%s", "1772784245", sample);
    try expectTime("%s", "-1.5", -1.5);
    try expectTime("%H:%M:%S", "00:00:01.25", 1.25);
    try expectTime("yyyy-mm-dd", "1970-01-02", 86400);
    try expectTime("yyyy-mm-dd", "1969-12-31", -86400);
    try expectTime("yy-mm-dd", "70-01-02", 86400);
    try expectTime("yyyy-mm-dd hh:nn", "1970-01-01 24:00", 86400);
}

test "text around a time" {
    try expectTime("yyyy-mm-dd hh:nn", "1970-01-02 00:01:59", 86460);
    try expectTime("yyyy-mm-dd hh:nn", "1970-01-02", 86400);
    try expectTime("yyyy-mm-dd hh:nn", "1970-01-02 01", 90000);
    try expectTime("m/d/yy", "1/2/1970", null);
    try expectTime("h:nn", "5:00 PM", null);
    try expectTime("hh:nn yyyy-mm-dd", "00:00", null);
}

test "text that is not a time" {
    for ([_][]const u8{
        "",                 "time",             "2026",             "2026-13-01 00:00", "2026-02-29 00:00",
        "2026-01-01 25:00", "2026-01-01 00:60", "2026/01/01 00:00", "99999999999",      "-",
        "2026-01-01 24:01", "26-01-01 00:00",
    }) |text| try expectTime(default_data_format, text, null);
    try expectTime("%j", "366", null);
    try expectTime("%s", "99999999999999999999", null);
}

test datesOf {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, Dates }{
        .{ "%Y-%m-%d %H:%M", .{} },
        .{ "%s", .{} },
        .{ "m/d hh:nn", .{ .year = false } },
        .{ "%H:%M:%S", .{ .year = false, .day = false } },
    }) |case| try testing.expectEqual(case[1], datesOf(&try testFormat(&arena, case[0])));
}

test "write times" {
    try expectText("yyyy-mm-dd hh:nn:ss", sample, "2026-03-06 08:04:05");
    try expectText("yy m d h n s", sample, "26 3 6 8 04 05");
    try expectText("mmm mmmm ddd dddd", sample, "Mar March Fri Friday");
    try expectText("c:nn am/pm", sample + 12 * 3600, "8:04 pm");
    try expectText("cc ampm", 0, "12 am");
    try expectText("hh\\h 'day' d", sample, "08h day 6");
    try expectText("%y %j %e %1m/%1d %1H %1I%% %p", sample, "26 065  6 3/6 8 8% am");
    try expectText("%F %T %b %B %a %A %s", 0, "1970-01-01 00:00:00 Jan January Thu Thursday 0");
    try expectText("%r %P %z%t%C %u %w", sample, "08:04:05 am am +0000\t20 5 5");
    try expectText("%U %W %V %G %g", sample, "09 09 10 2026 26");
    const new_year = [_]struct { f64, []const u8 }{
        .{ 1609459200, "53 2020 0 0 5" }, // 2021-01-01, a Friday
        .{ 1735516800, "1 2025 52 53 1" }, // 2024-12-30, a Monday
        .{ 1672531200, "52 2022 1 0 7" }, // 2023-01-01, a Sunday
        .{ 1704067200, "1 2024 0 1 1" }, // 2024-01-01, a Monday
    };
    for (new_year) |case| try expectText("%-V %G %-U %-W %u", case[0], case[1]);
    try expectText("%Y-%m-%d", -62135596800, "0001-01-01");
    try expectText("%T", 59.9999999, "00:01:00");
    try expectText("%F", std.math.nan(f64), "");
    try expectText("%F", 1e300, "");
}

test "format mistakes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "yyy", "'yyy' is not valid in time format \"yyy\"; use yy or yyyy. Use a backslash or single quotes for literal text." },
        .{ "hh'x", "Unterminated single quote in time format \"hh'x\"." },
        .{ "%Q", "'%Q' is not supported in time format \"%Q\"." },
        .{ "%Y%", "Time format \"%Y%\" ends in the middle of a '%' specifier." },
    }) |case| {
        try testing.expectError(error.Reported, testFormat(&arena, case[0]));
        try testing.expectEqualStrings(case[1], diag.message());
    }
    try testing.expectError(error.Reported, checkReadable(arena.allocator(), &try testFormat(&arena, "%Y-%W")));
    try testing.expectEqualStrings("'%W' is only for tic labels, and cannot be read from data with time format \"%Y-%W\".", diag.message());
    try checkReadable(arena.allocator(), &try testFormat(&arena, "%F %T %z"));
    var warnings: std.ArrayList([]const u8) = .empty;
    _ = try compile(arena.allocator(), "hh:mm", &warnings);
    try testing.expectEqual(1, warnings.items.len);
    _ = try compile(arena.allocator(), "hh:nn mm", &warnings);
    try testing.expectEqual(1, warnings.items.len);
}

test "dates agree with the calendar for 10000 years" {
    var expected: i32 = -719528;
    for (0..10000) |year| for (1..13) |month| {
        const length = kernel.daysInMonth(@intCast(year), @intCast(month));
        for (1..length + 1) |day| {
            try testing.expectEqual(expected, kernel.daysFromDate(@intCast(year), @intCast(month), @intCast(day)).?);
            if (year % 50 < 9) {
                const c = civil(@as(f64, @floatFromInt(expected)) * 86400).?;
                try testing.expect(c.year == year and c.month == month and c.day == day);
            }
            expected += 1;
        }
        try testing.expectEqual(null, kernel.daysFromDate(@intCast(year), @intCast(month), length + 1));
    };
    const end_of_leap_year = civil(1735603200 + 86400).?; // 2025-01-01
    try testing.expectEqual(1, end_of_leap_year.day_of_year);
    try testing.expectEqual(366, civil(1735603200).?.day_of_year);
    try testing.expectEqual(3, civil(1735689600).?.weekday);
}

test "random input is safe" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const alphabet = "0123456789%ymdhcnsYbBaAjHIMSpeFTrPzZCwuUWVGgt1-:/ .,'\\amp\xC3\xFF";
    for (0..20000) |_| {
        var format: [12]u8 = undefined;
        var text: [20]u8 = undefined;
        for (&format) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        for (&text) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const f = testFormat(&arena, format[0..random.uintAtMost(usize, format.len)]) catch continue;
        _ = parseTime(&f, text[0..random.uintAtMost(usize, text.len)]);
        var buffer: [400]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try formatTime(&f, @bitCast(random.int(u64)), &w);
        _ = arena.reset(.retain_capacity);
    }
}
