//! The font for machines without font files: printable ASCII and a few symbols for units and math.
//!
//! Glyphs are drawn as strokes of even width with round ends, and expanded to outlines on demand. The strokes are in
//! thousandths of an em, y up, along the middle of the line. They are written as
//!     M x y            start of a stroke
//!     L x y            straight line
//!     H x y            quarter of an ellipse that leaves horizontally and arrives vertically
//!     V x y            quarter of an ellipse that leaves vertically and arrives horizontally
//!     C x y x y x y    cubic curve
//!     Z                line back to the start, making a closed stroke
//!     O x y rx ry      closed ellipse around x, y
//!     D x y            dot
const std = @import("std");
const geom = @import("geom.zig");
const Allocator = std.mem.Allocator;
const Point = geom.Point;

pub const units_per_em = 1000;
pub const cap_height = 0.7;
pub const descent = 0.2;
pub const line_height = 1.2;

const line_width = 84;
const dot_radius = 56;

const Drawing = struct { u32, []const u8 };

/// Shown for characters that no font has. Glyph 0.
const box: Drawing = .{ 600, "M 80 42 L 520 42 L 520 658 L 80 658 Z" };

/// Advance width and strokes for the characters from space to tilde. Glyphs 1 to 95.
const ascii = [95]Drawing{
    .{ 280, "" }, // space
    .{ 280, "M 140 658 L 140 240 D 140 54" }, // !
    .{ 360, "M 115 658 L 115 500 M 245 658 L 245 500" }, // "
    .{ 640, "M 260 658 L 180 42 M 470 658 L 390 42 M 86 460 L 590 460 M 56 240 L 560 240" }, // #
    .{ 560, "M 280 750 L 280 -50 M 462 524 C 426 590 360 622 280 622 H 104 492 C 104 390 190 378 284 350 C 385 320 472 300 472 202 V 280 78 C 190 78 120 112 86 190" }, // $
    .{ 820, "O 200 500 118 158 O 620 200 118 158 M 600 658 L 220 42" }, // %
    .{ 690, "M 636 42 L 222 476 C 150 556 200 658 306 658 C 414 658 450 546 366 474 C 280 404 88 360 88 200 C 88 100 170 42 268 42 C 420 42 552 150 576 330" }, // &
    .{ 220, "M 110 658 L 110 500" }, // '
    .{ 330, "M 256 750 C 156 640 96 500 96 330 C 96 160 156 20 256 -90" }, // (
    .{ 330, "M 74 750 C 174 640 234 500 234 330 C 234 160 174 20 74 -90" }, // )
    .{ 440, "M 220 658 L 220 378 M 99 588 L 341 448 M 341 588 L 99 448" }, // *
    .{ 600, "M 300 560 L 300 120 M 80 340 L 520 340" }, // +
    .{ 260, "M 144 46 L 94 -96" }, // ,
    .{ 380, "M 84 290 L 296 290" }, // -
    .{ 260, "D 130 54" }, // .
    .{ 420, "M 366 750 L 54 -60" }, // /
    .{ 560, "M 280 658 H 468 460 L 468 240 V 280 42 H 92 240 L 92 460 V 280 658 Z" }, // 0
    .{ 560, "M 146 540 L 310 658 L 310 42" }, // 1
    .{ 560, "M 104 486 V 276 658 H 452 490 C 452 370 330 276 96 42 L 470 42" }, // 2
    .{ 560, "M 112 530 V 272 658 H 444 510 V 262 362 L 200 362 M 262 362 H 466 202 V 274 42 H 92 176" }, // 3
    .{ 560, "M 372 42 L 372 658 L 78 196 L 488 196" }, // 4
    .{ 560, "M 436 658 L 148 658 L 122 364 C 164 408 214 430 270 430 H 466 236 V 270 42 H 92 168" }, // 5
    .{ 560, "M 446 550 V 294 658 H 92 420 L 92 234 M 280 426 H 468 234 V 280 42 H 92 234 V 280 426 Z" }, // 6
    .{ 560, "M 88 658 L 472 658 L 210 42" }, // 7
    .{ 560, "O 280 508 164 150 O 280 200 190 158" }, // 8
    .{ 560, "M 114 150 V 266 42 H 468 280 L 468 466 M 280 658 H 468 466 V 280 274 H 92 466 V 280 658 Z" }, // 9
    .{ 260, "D 130 54 D 130 404" }, // :
    .{ 260, "M 144 46 L 94 -96 D 130 404" }, // ;
    .{ 600, "M 510 560 L 90 340 L 510 120" }, // <
    .{ 600, "M 80 430 L 520 430 M 80 250 L 520 250" }, // =
    .{ 600, "M 90 560 L 510 340 L 90 120" }, // >
    .{ 500, "M 76 520 V 250 658 H 422 500 C 422 390 244 372 244 226 D 244 54" }, // ?
    .{ 900, "O 448 322 144 168 M 592 490 L 592 260 C 592 190 630 154 684 154 C 766 154 816 236 816 344 V 452 658 H 86 300 V 456 -70 C 546 -70 616 -48 676 -6" }, // @
    .{ 640, "M 60 42 L 320 658 L 580 42 M 148 240 L 492 240" }, // A
    .{ 630, "M 98 42 L 98 658 L 330 658 H 494 510 V 330 362 L 98 362 M 330 362 H 540 202 V 330 42 L 98 42" }, // B
    .{ 660, "M 594 506 C 548 604 466 658 360 658 H 86 400 L 86 300 V 360 42 C 466 42 548 96 594 194" }, // C
    .{ 690, "M 98 42 L 98 658 L 326 658 H 602 400 L 602 300 V 326 42 Z" }, // D
    .{ 570, "M 500 658 L 98 658 L 98 42 L 510 42 M 98 358 L 458 358" }, // E
    .{ 540, "M 492 658 L 98 658 L 98 42 M 98 342 L 450 342" }, // F
    .{ 710, "M 602 522 C 556 608 470 658 364 658 H 86 400 L 86 300 V 364 42 C 470 42 562 76 618 138 L 618 326 L 400 326" }, // G
    .{ 700, "M 98 658 L 98 42 M 602 658 L 602 42 M 98 358 L 602 358" }, // H
    .{ 260, "M 130 658 L 130 42" }, // I
    .{ 500, "M 402 658 L 402 212 V 234 42 H 66 184" }, // J
    .{ 620, "M 98 658 L 98 42 M 540 658 L 98 262 M 246 395 L 566 42" }, // K
    .{ 530, "M 98 658 L 98 42 L 492 42" }, // L
    .{ 820, "M 98 42 L 98 658 L 410 180 L 722 658 L 722 42" }, // M
    .{ 700, "M 98 42 L 98 658 L 602 42 L 602 658" }, // N
    .{ 750, "O 375 350 289 308" }, // O
    .{ 600, "M 98 42 L 98 658 L 336 658 H 526 484 V 336 310 L 98 310" }, // P
    .{ 750, "O 375 350 289 308 M 454 196 L 664 -6" }, // Q
    .{ 630, "M 98 42 L 98 658 L 336 658 H 526 484 V 336 310 L 98 310 M 336 310 L 556 42" }, // R
    .{ 600, "M 498 532 C 460 614 390 658 298 658 H 102 506 C 102 392 200 380 306 354 C 420 326 514 300 514 200 V 298 42 C 194 42 122 88 82 176" }, // S
    .{ 600, "M 50 658 L 550 658 M 300 658 L 300 42" }, // T
    .{ 690, "M 94 658 L 94 270 V 345 42 H 596 270 L 596 658" }, // U
    .{ 630, "M 55 658 L 315 42 L 575 658" }, // V
    .{ 940, "M 55 658 L 260 42 L 470 658 L 680 42 L 885 658" }, // W
    .{ 620, "M 70 658 L 550 42 M 550 658 L 70 42" }, // X
    .{ 610, "M 55 658 L 305 326 L 555 658 M 305 326 L 305 42" }, // Y
    .{ 600, "M 84 658 L 516 658 L 76 42 L 526 42" }, // Z
    .{ 330, "M 262 750 L 110 750 L 110 -90 L 262 -90" }, // [
    .{ 420, "M 54 750 L 366 -60" }, // \
    .{ 330, "M 68 750 L 220 750 L 220 -90 L 68 -90" }, // ]
    .{ 500, "M 90 430 L 250 658 L 410 430" }, // ^
    .{ 500, "M 42 -100 L 458 -100" }, // _
    .{ 300, "M 90 700 L 200 580" }, // `
    .{ 520, "M 104 376 C 134 430 186 458 256 458 H 424 306 L 424 42 M 424 268 L 238 268 H 82 156 V 220 42 C 314 42 390 84 424 164" }, // a
    .{ 570, "M 94 658 L 94 42 O 288 250 194 208" }, // b
    .{ 500, "M 446 362 C 410 424 352 458 280 458 H 82 250 V 280 42 C 352 42 410 76 446 138" }, // c
    .{ 570, "M 476 658 L 476 42 O 282 250 194 208" }, // d
    .{ 550, "M 82 254 L 468 254 V 276 458 H 82 250 V 282 42 C 354 42 414 72 450 126" }, // e
    .{ 340, "M 322 658 L 278 658 H 152 540 L 152 42 M 48 458 L 304 458" }, // f
    .{ 570, "O 282 250 194 208 M 476 458 L 476 10 V 290 -158 C 210 -158 152 -134 110 -84" }, // g
    .{ 560, "M 94 658 L 94 42 M 94 270 V 290 458 H 466 280 L 466 42" }, // h
    .{ 240, "M 120 458 L 120 42 D 120 634" }, // i
    .{ 250, "M 132 458 L 132 -40 V 20 -158 L -6 -158 D 132 634" }, // j
    .{ 520, "M 94 658 L 94 42 M 432 458 L 94 176 M 214 276 L 456 42" }, // k
    .{ 270, "M 110 658 L 110 146 V 206 42 L 222 42" }, // l
    .{ 850, "M 94 458 L 94 42 M 94 280 V 266 458 H 425 290 L 425 42 M 425 280 V 597 458 H 756 290 L 756 42" }, // m
    .{ 560, "M 94 458 L 94 42 M 94 270 V 290 458 H 466 280 L 466 42" }, // n
    .{ 560, "O 280 250 198 208" }, // o
    .{ 570, "M 94 458 L 94 -158 O 288 250 194 208" }, // p
    .{ 570, "M 476 458 L 476 -158 O 282 250 194 208" }, // q
    .{ 370, "M 94 458 L 94 42 M 94 250 V 296 458 L 334 458" }, // r
    .{ 480, "M 394 368 C 364 428 306 458 240 458 H 88 350 C 88 276 166 268 242 250 C 322 231 406 220 406 148 V 244 42 C 166 42 106 72 74 134" }, // s
    .{ 350, "M 156 600 L 156 156 V 264 42 L 308 42 M 48 458 L 304 458" }, // t
    .{ 560, "M 94 458 L 94 220 V 270 42 H 466 230 M 466 458 L 466 42" }, // u
    .{ 500, "M 55 458 L 250 42 L 445 458" }, // v
    .{ 740, "M 50 458 L 206 42 L 370 458 L 534 42 L 690 458" }, // w
    .{ 500, "M 66 458 L 434 42 M 434 458 L 66 42" }, // x
    .{ 500, "M 55 458 L 255 42 M 445 458 L 164 -158" }, // y
    .{ 480, "M 72 458 L 406 458 L 70 42 L 414 42" }, // z
    .{ 370, "M 300 750 H 190 640 L 190 430 V 80 330 M 80 330 H 190 230 L 190 20 V 300 -90" }, // {
    .{ 260, "M 130 750 L 130 -100" }, // |
    .{ 370, "M 70 750 H 180 640 L 180 430 V 290 330 M 290 330 H 180 230 L 180 20 V 70 -90" }, // }
    .{ 600, "M 80 290 C 120 390 200 396 300 340 C 400 284 480 290 520 390" }, // ~
};

const Symbol = struct { code: u21, drawing: Drawing };

/// Glyphs from 96 on.
const symbols = [_]Symbol{
    .{ .code = 0x00b0, .drawing = .{ 340, "O 170 548 110 110" } }, // degree
    .{ .code = 0x00b1, .drawing = .{ 600, "M 300 620 L 300 240 M 80 430 L 520 430 M 80 60 L 520 60" } }, // plus-minus
    .{ .code = 0x00b2, .drawing = .{ 370, "M 66 570 V 178 666 H 292 570 C 292 498 210 446 62 326 L 308 326" } }, // superscript 2
    .{ .code = 0x00b3, .drawing = .{ 370, "M 70 590 V 176 666 H 284 590 V 170 508 L 138 508 M 170 508 H 300 416 V 178 326 H 60 400" } }, // superscript 3
    .{ .code = 0x00b5, .drawing = micro },
    .{ .code = 0x03bc, .drawing = micro },
    .{ .code = 0x00b7, .drawing = .{ 260, "D 130 340" } }, // middle dot
    .{ .code = 0x00d7, .drawing = .{ 600, "M 140 500 L 460 180 M 460 500 L 140 180" } }, // multiplication
    .{ .code = 0x2013, .drawing = .{ 500, "M 42 290 L 458 290" } }, // en dash
    .{ .code = 0x2014, .drawing = .{ 900, "M 42 290 L 858 290" } }, // em dash
    .{ .code = 0x2212, .drawing = .{ 600, "M 80 340 L 520 340" } }, // minus
};

const micro: Drawing = .{ 590, "M 94 458 L 94 -158 M 94 220 V 270 42 H 466 230 M 466 458 L 466 120 V 536 42" };

pub const glyph_count = 1 + ascii.len + symbols.len;

/// Glyph for a character, 0 if there is none.
pub fn glyph(code: u21) u32 {
    if (code >= ' ' and code <= '~') return code - ' ' + 1;
    for (symbols, 1 + ascii.len..) |s, g| if (s.code == code) return @intCast(g);
    return 0;
}

fn drawing(g: u32) Drawing {
    if (g == 0 or g >= glyph_count) return box;
    return if (g <= ascii.len) ascii[g - 1] else symbols[g - 1 - ascii.len].drawing;
}

/// In em.
pub fn advance(g: u32) f32 {
    return @as(f32, @floatFromInt(drawing(g)[0])) / units_per_em;
}

/// The line width. Small raised glyphs and the box are lighter.
fn widthOf(g: u32) f32 {
    if (g == 0) return 50;
    for ([_]u21{ 0x00b0, 0x00b2, 0x00b3 }) |small| if (g == glyph(small)) return 66;
    return line_width;
}

/// Appends the outline of a glyph, 1.0 is one em.
pub fn outline(gpa: Allocator, g: u32, out: *geom.Path) Allocator.Error!void {
    var pen: Pen = .{ .gpa = gpa, .out = out, .radius = widthOf(g) / 2 };
    var words = std.mem.tokenizeScalar(u8, drawing(g)[1], ' ');
    while (words.next()) |word| {
        switch (word[0]) {
            'M' => {
                try pen.finish(false);
                pen.at = point(&words);
            },
            'L' => pen.lineTo(point(&words)),
            'H' => pen.quarterTo(point(&words), true),
            'V' => pen.quarterTo(point(&words), false),
            'C' => pen.curveTo(point(&words), point(&words), point(&words)),
            'Z' => {
                pen.lineTo(pen.segments[0].p0);
                try pen.finish(true);
            },
            'O' => {
                try pen.finish(false);
                const c = point(&words);
                const r = point(&words);
                pen.ellipse(c, r);
                try pen.finish(true);
            },
            'D' => {
                try pen.finish(false);
                try pen.dot(point(&words));
            },
            else => unreachable,
        }
    }
    try pen.finish(false);
}

fn point(words: *std.mem.TokenIterator(u8, .scalar)) Point {
    return .{ .x = number(words), .y = number(words) };
}

fn number(words: *std.mem.TokenIterator(u8, .scalar)) f32 {
    return @floatFromInt(std.fmt.parseInt(i32, words.next().?, 10) catch unreachable);
}

/// Handle length for a quarter of an ellipse. A little more than the 0.5523 of a true ellipse, for fuller curves.
const quarter = 0.58;

const Segment = struct {
    p0: Point,
    c0: Point,
    c1: Point,
    p1: Point,
    straight: bool,

    fn reversed(s: Segment) Segment {
        return .{ .p0 = s.p1, .c0 = s.c1, .c1 = s.c0, .p1 = s.p0, .straight = s.straight };
    }
    fn startDirection(s: Segment) Point {
        return unit(sub(s.c0, s.p0));
    }
    fn endDirection(s: Segment) Point {
        return unit(sub(s.p1, s.c1));
    }
};

/// Collects the segments of one stroke and writes its outline.
const Pen = struct {
    gpa: Allocator,
    out: *geom.Path,
    /// Half the line width.
    radius: f32,
    at: Point = .{ .x = 0, .y = 0 },
    segments: [16]Segment = undefined,
    n: usize = 0,

    fn append(p: *Pen, s: Segment) void {
        p.segments[p.n] = s;
        p.n += 1;
        p.at = s.p1;
    }

    fn lineTo(p: *Pen, to: Point) void {
        const d = sub(to, p.at);
        if (d.x == 0 and d.y == 0) return;
        p.append(.{ .p0 = p.at, .c0 = add(p.at, d, 1.0 / 3.0), .c1 = add(p.at, d, 2.0 / 3.0), .p1 = to, .straight = true });
    }

    fn curveTo(p: *Pen, c0: Point, c1: Point, to: Point) void {
        p.append(.{ .p0 = p.at, .c0 = c0, .c1 = c1, .p1 = to, .straight = false });
    }

    fn quarterTo(p: *Pen, to: Point, horizontal: bool) void {
        const d = sub(to, p.at);
        const h = quarter;
        const c0: Point = if (horizontal) .{ .x = p.at.x + h * d.x, .y = p.at.y } else .{ .x = p.at.x, .y = p.at.y + h * d.y };
        const c1: Point = if (horizontal) .{ .x = to.x, .y = to.y - h * d.y } else .{ .x = to.x - h * d.x, .y = to.y };
        p.curveTo(c0, c1, to);
    }

    fn ellipse(p: *Pen, c: Point, r: Point) void {
        p.at = .{ .x = c.x, .y = c.y + r.y };
        p.quarterTo(.{ .x = c.x + r.x, .y = c.y }, true);
        p.quarterTo(.{ .x = c.x, .y = c.y - r.y }, false);
        p.quarterTo(.{ .x = c.x - r.x, .y = c.y }, true);
        p.quarterTo(.{ .x = c.x, .y = c.y + r.y }, false);
    }

    fn dot(p: *Pen, c: Point) Allocator.Error!void {
        const r = dot_radius;
        try p.out.moveTo(p.gpa, scaled(.{ .x = c.x, .y = c.y + r }));
        try p.arc(c, .{ .x = 0, .y = r }, .{ .x = 0, .y = -r }, std.math.pi);
        try p.arc(c, .{ .x = 0, .y = -r }, .{ .x = 0, .y = r }, std.math.pi);
        try p.out.close(p.gpa);
    }

    /// Writes the outline of the collected stroke: once around an open one, and both edges of a closed one.
    fn finish(p: *Pen, closed: bool) Allocator.Error!void {
        const n = p.n;
        p.n = 0;
        if (n == 0) return;
        const forward = p.segments[0..n];
        var buffer: [16]Segment = undefined;
        for (forward, 0..) |s, k| buffer[n - 1 - k] = s.reversed();
        const backward = buffer[0..n];
        if (closed) {
            for ([2][]const Segment{ forward, backward }) |edge| {
                const first = p.joint(edge[n - 1], edge[0]);
                try p.out.moveTo(p.gpa, scaled(first.start));
                try p.leftEdge(edge, true);
                try p.out.close(p.gpa);
            }
            return;
        }
        try p.out.moveTo(p.gpa, scaled(add(forward[0].p0, left(forward[0].startDirection()), p.radius)));
        for ([2][]const Segment{ forward, backward }) |edge| {
            try p.leftEdge(edge, false);
            const end = edge[n - 1];
            const normal = left(end.endDirection());
            try p.arc(end.p1, times(normal, p.radius), times(normal, -p.radius), std.math.pi);
        }
        try p.out.close(p.gpa);
    }

    /// The line at `radius` to the left of the segments. The current point is its start.
    fn leftEdge(p: *Pen, segments: []const Segment, closed: bool) Allocator.Error!void {
        for (segments, 0..) |s, k| {
            const next: ?Segment = if (k + 1 < segments.len) segments[k + 1] else if (closed) segments[0] else null;
            const j: Joint = if (next) |x| p.joint(s, x) else .{ .kind = .smooth, .start = undefined };
            if (j.kind == .crossing) {
                try p.out.lineTo(p.gpa, scaled(j.start));
                continue;
            }
            try p.offsetSegment(s);
            switch (j.kind) {
                .smooth, .crossing => {},
                .round => {
                    const a = left(s.endDirection());
                    const b = left(next.?.startDirection());
                    const angle = std.math.acos(std.math.clamp(dot2(a, b), -1, 1));
                    try p.arc(s.p1, times(a, p.radius), times(b, p.radius), angle);
                },
                .inside => {
                    try p.out.lineTo(p.gpa, scaled(s.p1));
                    try p.out.lineTo(p.gpa, scaled(j.start));
                },
            }
        }
    }

    const Joint = struct {
        kind: enum { smooth, round, crossing, inside },
        /// Where the left edge of the second segment starts.
        start: Point,
    };

    /// How the left edges of two segments meet.
    fn joint(p: *const Pen, a: Segment, b: Segment) Joint {
        const ta = a.endDirection();
        const tb = b.startDirection();
        const turn = ta.x * tb.y - ta.y * tb.x;
        const along = dot2(ta, tb);
        const start = add(b.p0, left(tb), p.radius);
        if (@abs(turn) < 0.02 and along > 0) return .{ .kind = .smooth, .start = start };
        if (turn < 0) return .{ .kind = .round, .start = start };
        // On the inside the edges of two straight lines cross, if the lines are long enough.
        const back = p.radius * @sqrt(@max(1 - along, 0) / @max(1 + along, 1e-6));
        if (a.straight and b.straight and back < @min(length(sub(a.p1, a.p0)), length(sub(b.p1, b.p0))))
            return .{ .kind = .crossing, .start = add(start, tb, back) };
        return .{ .kind = .inside, .start = start };
    }

    fn offsetSegment(p: *Pen, s: Segment) Allocator.Error!void {
        const t0 = s.startDirection();
        const t1 = s.endDirection();
        const q0 = add(s.p0, left(t0), p.radius);
        const q1 = add(s.p1, left(t1), p.radius);
        if (s.straight) return p.out.lineTo(p.gpa, scaled(q1));
        // The handles keep their directions. Their lengths scale with the extent of the curve along them, which is
        // exact for quarters of ellipses.
        const chord = sub(s.p1, s.p0);
        const moved = sub(q1, q0);
        const c0 = add(q0, sub(s.c0, s.p0), ratio(moved, chord, t0));
        const c1 = add(q1, sub(s.c1, s.p1), ratio(moved, chord, t1));
        try p.out.cubicTo(p.gpa, scaled(c0), scaled(c1), scaled(q1));
    }

    fn ratio(moved: Point, chord: Point, direction: Point) f32 {
        const before = dot2(chord, direction);
        if (@abs(before) < 0.3 * length(chord)) return length(moved) / length(chord);
        return std.math.clamp(dot2(moved, direction) / before, 0, 3);
    }

    /// Clockwise arc around `c` from `c + from` to `c + to`, in pieces of at most a quarter circle.
    fn arc(p: *Pen, c: Point, from: Point, to: Point, angle: f32) Allocator.Error!void {
        const pieces: usize = if (angle > std.math.pi * 0.51) 2 else 1;
        const step = angle / @as(f32, @floatFromInt(pieces));
        const handle = 4.0 / 3.0 * @tan(step / 4);
        var a = from;
        for (0..pieces) |k| {
            const cos = @cos(step);
            const sin = @sin(step);
            const b: Point = if (k + 1 == pieces) to else .{ .x = a.x * cos + a.y * sin, .y = a.y * cos - a.x * sin };
            const c0 = add(c, .{ .x = a.x + a.y * handle, .y = a.y - a.x * handle }, 1);
            const c1 = add(c, .{ .x = b.x - b.y * handle, .y = b.y + b.x * handle }, 1);
            try p.out.cubicTo(p.gpa, scaled(c0), scaled(c1), scaled(add(c, b, 1)));
            a = b;
        }
    }
};

fn scaled(a: Point) Point {
    return times(a, 1.0 / @as(f32, units_per_em));
}
fn times(a: Point, k: f32) Point {
    return .{ .x = a.x * k, .y = a.y * k };
}
fn add(a: Point, b: Point, k: f32) Point {
    return .{ .x = a.x + b.x * k, .y = a.y + b.y * k };
}
fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}
fn dot2(a: Point, b: Point) f32 {
    return a.x * b.x + a.y * b.y;
}
fn length(a: Point) f32 {
    return @sqrt(dot2(a, a));
}
fn unit(a: Point) Point {
    return times(a, 1 / @max(length(a), 1e-6));
}
fn left(a: Point) Point {
    return .{ .x = -a.y, .y = a.x };
}

test "every glyph has a closed outline inside the line box" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var path: geom.Path = .{};
    for (0..glyph_count) |g| {
        path.clear();
        try outline(arena.allocator(), @intCast(g), &path);
        if (drawing(@intCast(g))[1].len == 0) continue;
        try std.testing.expectEqual(geom.Verb.move, path.verbs.items[0]);
        try std.testing.expectEqual(geom.Verb.close, path.verbs.getLast());
        for (path.points.items) |p| {
            try std.testing.expect(p.y > -0.25 and p.y < 0.85);
            try std.testing.expect(p.x > -0.06 and p.x < advance(@intCast(g)) + 0.03);
        }
    }
}

test "glyph numbers" {
    try std.testing.expectEqual(1, glyph(' '));
    try std.testing.expectEqual(95, glyph('~'));
    try std.testing.expect(glyph(0xb5) != 0);
    try std.testing.expectEqual(0, glyph(0x4e00));
    try std.testing.expectEqual(0.56, advance(glyph('8')));
    try std.testing.expectEqual(0.6, advance(12345));
}
