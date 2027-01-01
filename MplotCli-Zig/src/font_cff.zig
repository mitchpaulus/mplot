//! CFF outlines: the `CFF ` table of OpenType fonts and its Type 2 charstrings.
//! The bytes are untrusted. Reads are checked, and the work per glyph is bounded by an operator count.
const std = @import("std");
const geom = @import("geom.zig");
const sfnt = @import("font_sfnt.zig");
const Bytes = sfnt.Bytes;
const Allocator = std.mem.Allocator;

/// An INDEX: a counted list of byte strings.
const Index = struct {
    table: Bytes = .{},
    count: u32 = 0,
    offset_size: u8 = 1,
    /// Position in `table` of the offset array, and of the byte before the strings.
    offsets: usize = 0,
    strings: usize = 0,
    /// Position after the INDEX.
    end: usize = 0,

    fn open(table: Bytes, at: usize) Index {
        const count = table.u(at);
        if (count == 0) return .{ .table = table, .end = at + 2 };
        const size = table.byte(at + 2);
        if (size < 1 or size > 4) return .{ .table = table, .end = table.d.len };
        var r: Index = .{ .table = table, .count = count, .offset_size = size, .offsets = at + 3 };
        r.strings = r.offsets + (@as(usize, count) + 1) * size - 1;
        r.end = r.strings + r.offset(count);
        return r;
    }

    fn offset(x: Index, k: usize) usize {
        const at = x.offsets + k * x.offset_size;
        var v: usize = 0;
        for (0..x.offset_size) |j| v = v << 8 | x.table.byte(at + j);
        return v;
    }

    fn get(x: Index, k: usize) Bytes {
        if (k >= x.count) return .{};
        const start = x.offset(k);
        const end = x.offset(k + 1);
        if (start == 0 or end <= start) return .{};
        return x.table.sub(x.strings + start, end - start);
    }

    /// Subroutine numbers in charstrings are offset by a bias that depends on the count.
    fn subroutine(x: Index, number: i32) Bytes {
        const bias: i32 = if (x.count < 1240) 107 else if (x.count < 33900) 1131 else 32768;
        const k = number + bias;
        return if (k < 0) .{} else x.get(@intCast(k));
    }
};

/// The operators of a DICT that matter for outlines. `12 x` operators are numbered 0x0c00 + x.
const Dict = struct {
    charset: usize = 0,
    charstrings: usize = 0,
    private_size: usize = 0,
    private_offset: usize = 0,
    subrs: usize = 0,
    fd_array: usize = 0,
    fd_select: usize = 0,

    fn parse(d: Bytes) Dict {
        var r: Dict = .{};
        var operands: [2]i32 = @splat(0);
        var at: usize = 0;
        while (at < d.d.len) {
            const b = d.byte(at);
            at += 1;
            var value: i32 = 0;
            switch (b) {
                0...21 => {
                    const op: u16 = if (b == 12) 0x0c00 | @as(u16, d.byte(at)) else b;
                    if (b == 12) at += 1;
                    const last: usize = @intCast(@max(operands[1], 0));
                    switch (op) {
                        15 => r.charset = last,
                        17 => r.charstrings = last,
                        18 => {
                            r.private_size = @intCast(@max(operands[0], 0));
                            r.private_offset = last;
                        },
                        19 => r.subrs = last,
                        0x0c24 => r.fd_array = last,
                        0x0c25 => r.fd_select = last,
                        else => {},
                    }
                    operands = @splat(0);
                    continue;
                },
                28 => {
                    value = d.i(at);
                    at += 2;
                },
                29 => {
                    value = @bitCast(d.long(at));
                    at += 4;
                },
                // A decimal number, which none of the operators above take.
                30 => while (at < d.d.len) {
                    const pair = d.byte(at);
                    at += 1;
                    if (pair & 15 == 15 or pair >> 4 == 15) break;
                },
                32...246 => value = @as(i32, b) - 139,
                247...250 => {
                    value = (@as(i32, b) - 247) * 256 + d.byte(at) + 108;
                    at += 1;
                },
                251...254 => {
                    value = -(@as(i32, b) - 251) * 256 - d.byte(at) - 108;
                    at += 1;
                },
                else => {},
            }
            operands = .{ operands[1], value };
        }
        return r;
    }
};

pub const Cff = struct {
    table: Bytes,
    charstrings: Index,
    global: Index,
    local: Index,
    charset: usize,
    /// Fonts with more than one private dictionary pick it per glyph.
    fd_array: Index,
    fd_select: usize,

    pub fn open(table: Bytes) ?Cff {
        if (table.byte(0) != 1) return null;
        const names: Index = .open(table, table.byte(2));
        const tops: Index = .open(table, names.end);
        const strings: Index = .open(table, tops.end);
        const top: Dict = .parse(tops.get(0));
        if (top.charstrings == 0) return null;
        const charstrings: Index = .open(table, top.charstrings);
        if (charstrings.count == 0) return null;
        return .{
            .table = table,
            .charstrings = charstrings,
            .global = .open(table, strings.end),
            .local = localSubroutines(table, top),
            .charset = top.charset,
            .fd_array = if (top.fd_array != 0) .open(table, top.fd_array) else .{},
            .fd_select = top.fd_select,
        };
    }

    fn localSubroutines(table: Bytes, d: Dict) Index {
        if (d.private_size == 0) return .{};
        const private: Dict = .parse(table.sub(d.private_offset, d.private_size));
        return if (private.subrs == 0) .{} else .open(table, d.private_offset + private.subrs);
    }

    fn subroutinesOf(c: *const Cff, glyph: u32) Index {
        if (c.fd_array.count == 0) return c.local;
        return localSubroutines(c.table, .parse(c.fd_array.get(c.fontDict(glyph))));
    }

    fn fontDict(c: *const Cff, glyph: u32) u16 {
        const t = c.table.from(c.fd_select);
        if (c.fd_select == 0) return 0;
        switch (t.byte(0)) {
            0 => return t.byte(1 + @as(usize, glyph)),
            3 => {
                // The last range that starts at or before the glyph.
                var low: usize = 0;
                var high: usize = t.u(1);
                while (low < high) {
                    const middle = (low + high) / 2;
                    if (t.u(3 + 3 * middle) <= glyph) low = middle + 1 else high = middle;
                }
                return if (low == 0) 0 else t.byte(3 + 3 * (low - 1) + 2);
            },
            else => return 0,
        }
    }

    /// Glyph for a code of Adobe's standard encoding.
    fn standardGlyph(c: *const Cff, code: u8) ?u32 {
        const name = standardName(code);
        if (name == 0) return null;
        if (c.charset <= 2) return if (c.charset == 0) name else null;
        const t = c.table.from(c.charset);
        const format = t.byte(0);
        var at: usize = 1;
        var glyph: u32 = 1;
        while (glyph < c.charstrings.count and at < t.d.len) {
            const first = t.u(at);
            const more: u32 = switch (format) {
                0 => 0,
                1 => t.byte(at + 2),
                2 => t.u(at + 2),
                else => return null,
            };
            if (name >= first and name - first <= more) return glyph + name - first;
            glyph += more + 1;
            at += 2 + @as(usize, format);
        }
        return null;
    }

    pub fn outline(c: *const Cff, gpa: Allocator, glyph: u32, scale: f32, out: *geom.Path) Allocator.Error!void {
        var run: Interpreter = .{ .cff = c, .gpa = gpa, .out = out, .scale = scale };
        try run.glyph(glyph);
    }
};

/// Name number of a code in the standard encoding, 0 if it has none.
fn standardName(code: u8) u32 {
    return switch (code) {
        32...126 => code - 31,
        161...175 => code - 65,
        177...180 => code - 66,
        182...189 => code - 67,
        191 => 123,
        193...200 => code - 69,
        202, 203 => code - 70,
        205...208 => code - 71,
        225 => 138,
        227 => 139,
        232...235 => code - 92,
        241 => 144,
        245 => 145,
        248...251 => code - 102,
        else => 0,
    };
}

const max_stack = 64;
const max_calls = 12;
const max_operators = 100_000;

const Interpreter = struct {
    cff: *const Cff,
    gpa: Allocator,
    out: *geom.Path,
    scale: f32,
    local: Index = .{},
    stack: [max_stack]f32 = undefined,
    n: usize = 0,
    x: f32 = 0,
    y: f32 = 0,
    hints: usize = 0,
    /// The first operator that clears the stack may be preceded by the width.
    width_seen: bool = false,
    open: bool = false,
    in_accent: bool = false,
    operators: u32 = 0,

    const Error = Allocator.Error;
    /// Whether to go on after a charstring: back to the caller, or the glyph is complete.
    const Next = enum { back, done };

    fn glyph(r: *Interpreter, g: u32) Error!void {
        r.local = r.cff.subroutinesOf(g);
        r.n = 0;
        r.hints = 0;
        r.width_seen = false;
        _ = try r.run(r.cff.charstrings.get(g), 0);
        try r.closeContour();
    }

    fn closeContour(r: *Interpreter) Error!void {
        if (r.open) try r.out.close(r.gpa);
        r.open = false;
    }

    fn here(r: *const Interpreter) geom.Point {
        const limit = sfnt.max_unit;
        return .{ .x = std.math.clamp(r.x, -limit, limit) * r.scale, .y = std.math.clamp(r.y, -limit, limit) * r.scale };
    }

    fn move(r: *Interpreter, dx: f32, dy: f32) Error!void {
        try r.closeContour();
        r.x += dx;
        r.y += dy;
        try r.out.moveTo(r.gpa, r.here());
        r.open = true;
    }

    fn begin(r: *Interpreter) Error!void {
        if (!r.open) try r.move(0, 0);
    }

    fn line(r: *Interpreter, dx: f32, dy: f32) Error!void {
        try r.begin();
        r.x += dx;
        r.y += dy;
        try r.out.lineTo(r.gpa, r.here());
    }

    fn curve(r: *Interpreter, d: [6]f32) Error!void {
        try r.begin();
        r.x += d[0];
        r.y += d[1];
        const c1 = r.here();
        r.x += d[2];
        r.y += d[3];
        const c2 = r.here();
        r.x += d[4];
        r.y += d[5];
        try r.out.cubicTo(r.gpa, c1, c2, r.here());
    }

    /// Drops the width in front of `expected` operands.
    fn skipWidth(r: *Interpreter, has_width: bool) void {
        if (!r.width_seen and has_width) {
            std.mem.copyForwards(f32, r.stack[0 .. r.n - 1], r.stack[1..r.n]);
            r.n -= 1;
        }
        r.width_seen = true;
    }

    fn arg(r: *const Interpreter, k: usize) f32 {
        return if (k < r.n) r.stack[k] else 0;
    }

    fn push(r: *Interpreter, v: f32) void {
        if (r.n == max_stack) return;
        r.stack[r.n] = v;
        r.n += 1;
    }

    fn pop(r: *Interpreter) f32 {
        if (r.n == 0) return 0;
        r.n -= 1;
        return r.stack[r.n];
    }

    fn run(r: *Interpreter, code: Bytes, depth: u32) Error!Next {
        var at: usize = 0;
        while (at < code.d.len) {
            const b = code.byte(at);
            at += 1;
            if (b >= 32 or b == 28) {
                switch (b) {
                    28 => {
                        r.push(@floatFromInt(code.i(at)));
                        at += 2;
                    },
                    32...246 => r.push(@floatFromInt(@as(i32, b) - 139)),
                    247...250 => {
                        r.push(@floatFromInt((@as(i32, b) - 247) * 256 + code.byte(at) + 108));
                        at += 1;
                    },
                    251...254 => {
                        r.push(@floatFromInt(-(@as(i32, b) - 251) * 256 - code.byte(at) - 108));
                        at += 1;
                    },
                    else => {
                        r.push(@as(f32, @floatFromInt(@as(i32, @bitCast(code.long(at))))) / 65536);
                        at += 4;
                    },
                }
                continue;
            }
            r.operators += 1;
            if (r.operators > max_operators) return .done;
            switch (b) {
                // Calls and returns leave the stack alone.
                10, 29 => {
                    const number: i32 = @intFromFloat(std.math.clamp(r.pop(), -40000, 40000));
                    if (depth == max_calls) return .done;
                    const index = if (b == 10) r.local else r.cff.global;
                    if (try r.run(index.subroutine(number), depth + 1) == .done) return .done;
                    continue;
                },
                11 => return .back,
                14 => {
                    r.skipWidth(r.n == 1 or r.n == 5);
                    if (r.n >= 4) try r.accented();
                    return .done;
                },
                12 => {
                    const op = code.byte(at);
                    at += 1;
                    if (r.arithmetic(op)) continue;
                    try r.flex(op);
                },
                // Hints are counted because the mask operators are followed by one bit for each.
                1, 3, 18, 23 => {
                    r.skipWidth(r.n & 1 != 0);
                    r.hints += r.n / 2;
                },
                19, 20 => {
                    r.skipWidth(r.n & 1 != 0);
                    r.hints += r.n / 2;
                    at += (r.hints + 7) / 8;
                },
                21 => {
                    r.skipWidth(r.n > 2);
                    try r.move(r.arg(0), r.arg(1));
                },
                22 => {
                    r.skipWidth(r.n > 1);
                    try r.move(r.arg(0), 0);
                },
                4 => {
                    r.skipWidth(r.n > 1);
                    try r.move(0, r.arg(0));
                },
                else => try r.draw(b),
            }
            r.n = 0;
        }
        return .back;
    }

    fn draw(r: *Interpreter, op: u8) Error!void {
        const s = r.stack[0..r.n];
        var k: usize = 0;
        switch (op) {
            5 => while (k + 2 <= s.len) : (k += 2) try r.line(s[k], s[k + 1]),
            6, 7 => for (s, 0..) |v, j| {
                if ((op == 6) == (j & 1 == 0)) try r.line(v, 0) else try r.line(0, v);
            },
            8, 24 => {
                while (k + 6 <= s.len) : (k += 6) try r.curve(s[k..][0..6].*);
                if (op == 24 and k + 2 <= s.len) try r.line(s[k], s[k + 1]);
            },
            25 => {
                while (k + 8 <= s.len) : (k += 2) try r.line(s[k], s[k + 1]);
                if (k + 6 <= s.len) try r.curve(s[k..][0..6].*);
            },
            26, 27 => {
                // Curves that start and end vertical (26) or horizontal (27), the first may lean.
                var lean: f32 = 0;
                if (s.len & 1 != 0) {
                    lean = s[0];
                    k = 1;
                }
                while (k + 4 <= s.len) : (k += 4) {
                    const a, const b, const c, const d = s[k..][0..4].*;
                    try r.curve(if (op == 26) .{ lean, a, b, c, 0, d } else .{ a, lean, b, c, d, 0 });
                    lean = 0;
                }
            },
            30, 31 => {
                // Curves that alternate between starting vertical and horizontal.
                var horizontal = op == 31;
                while (k + 4 <= s.len) : (k += 4) {
                    const a, const b, const c, const d = s[k..][0..4].*;
                    const last = if (s.len - k == 5) s[k + 4] else 0;
                    try r.curve(if (horizontal) .{ a, 0, b, c, last, d } else .{ 0, a, b, c, d, last });
                    horizontal = !horizontal;
                }
            },
            else => {},
        }
    }

    fn flex(r: *Interpreter, op: u8) Error!void {
        var s: [13]f32 = @splat(0);
        const n = @min(r.n, s.len);
        @memcpy(s[0..n], r.stack[0..n]);
        switch (op) {
            34 => {
                try r.curve(.{ s[0], 0, s[1], s[2], s[3], 0 });
                try r.curve(.{ s[4], 0, s[5], -s[2], s[6], 0 });
            },
            35 => {
                try r.curve(s[0..6].*);
                try r.curve(s[6..12].*);
            },
            36 => {
                try r.curve(.{ s[0], s[1], s[2], s[3], s[4], 0 });
                try r.curve(.{ s[5], 0, s[6], s[7], s[8], -(s[1] + s[3] + s[7]) });
            },
            37 => {
                const dx = s[0] + s[2] + s[4] + s[6] + s[8];
                const dy = s[1] + s[3] + s[5] + s[7] + s[9];
                try r.curve(s[0..6].*);
                const last: [2]f32 = if (@abs(dx) > @abs(dy)) .{ s[10], -dy } else .{ -dx, s[10] };
                try r.curve(.{ s[6], s[7], s[8], s[9], last[0], last[1] });
            },
            else => {},
        }
    }

    /// The arithmetic operators that fonts use in practice. They work on the stack without clearing it.
    fn arithmetic(r: *Interpreter, op: u8) bool {
        switch (op) {
            9 => r.push(@abs(r.pop())),
            10, 11, 12, 24 => {
                const b = r.pop();
                const a = r.pop();
                const v = switch (op) {
                    10 => a + b,
                    11 => a - b,
                    12 => if (b == 0) 0 else a / b,
                    else => a * b,
                };
                r.push(std.math.clamp(v, -32768, 32768));
            },
            14 => r.push(-r.pop()),
            18 => _ = r.pop(),
            27 => {
                const a = r.pop();
                r.push(a);
                r.push(a);
            },
            28 => {
                const b = r.pop();
                const a = r.pop();
                r.push(b);
                r.push(a);
            },
            else => return false,
        }
        return true;
    }

    /// `endchar` with four operands builds an accented character from two others.
    fn accented(r: *Interpreter) Error!void {
        if (r.in_accent) return;
        const s = r.stack[r.n - 4 ..][0..4].*;
        try r.closeContour();
        r.in_accent = true;
        const codes = [2]u8{ code8(s[2]), code8(s[3]) };
        const origins = [2]geom.Point{ .{ .x = 0, .y = 0 }, .{ .x = s[0], .y = s[1] } };
        for (codes, origins) |code, origin| {
            const g = r.cff.standardGlyph(code) orelse continue;
            r.x = origin.x;
            r.y = origin.y;
            try r.glyph(g);
        }
    }

    fn code8(v: f32) u8 {
        return @intFromFloat(std.math.clamp(v, 0, 255));
    }
};
