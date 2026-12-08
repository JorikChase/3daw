//! D79 3die look (R17): the drawing that only the `die` skin adds on top of the shared instrument
//! drawing (skin.zig): the 3DAW Dot face (an original 5×7 dot-matrix face, R17 §4.2), specimen
//! tags (`> NAME +n`), the status line of live counters, the outlined dot watermark, scale bars,
//! the tri-chevron mark and the orb launcher geometry. Everything is built from `prim.shape`
//! instances on the one-pipeline renderer; no font files, no textures.
const std = @import("std");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
const prim = @import("prim.zig");

const Rect = draw.Rect;
const Emitter = draw.Emitter;
const Rgba = tk.Rgba;
const Tokens = tk.Tokens;

// ------------------------------------------------------------------ 3DAW Dot (5×7)

/// One row per entry, bit 4 = leftmost column. Original bitmaps drawn for 3DAW (R17).
pub fn glyph(ch: u8) ?[7]u5 {
    const c = std.ascii.toUpper(ch);
    return switch (c) {
        'A' => .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'B' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10001, 0b10001, 0b11110 },
        'C' => .{ 0b01111, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b01111 },
        'D' => .{ 0b11110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b11110 },
        'E' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 },
        'F' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 },
        'G' => .{ 0b01111, 0b10000, 0b10000, 0b10011, 0b10001, 0b10001, 0b01111 },
        'H' => .{ 0b10001, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'I' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b11111 },
        'J' => .{ 0b00111, 0b00010, 0b00010, 0b00010, 0b00010, 0b10010, 0b01100 },
        'K' => .{ 0b10001, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010, 0b10001 },
        'L' => .{ 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111 },
        'M' => .{ 0b10001, 0b11011, 0b10101, 0b10101, 0b10001, 0b10001, 0b10001 },
        'N' => .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 },
        'O' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'P' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000 },
        'Q' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10101, 0b10010, 0b01101 },
        'R' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001 },
        'S' => .{ 0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110 },
        'T' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 },
        'U' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'V' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 },
        'W' => .{ 0b10001, 0b10001, 0b10001, 0b10101, 0b10101, 0b10101, 0b01010 },
        'X' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001, 0b10001 },
        'Y' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b00100, 0b00100, 0b00100 },
        'Z' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b10000, 0b11111 },
        '0' => .{ 0b01110, 0b10011, 0b10101, 0b10101, 0b10101, 0b11001, 0b01110 },
        '1' => .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        '2' => .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111 },
        '3' => .{ 0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110 },
        '4' => .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 },
        '5' => .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 },
        '6' => .{ 0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110 },
        '7' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 },
        '8' => .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 },
        '9' => .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 },
        '-' => .{ 0, 0, 0, 0b11111, 0, 0, 0 },
        '+' => .{ 0, 0b00100, 0b00100, 0b11111, 0b00100, 0b00100, 0 },
        '.' => .{ 0, 0, 0, 0, 0, 0b01100, 0b01100 },
        ',' => .{ 0, 0, 0, 0, 0b01100, 0b00100, 0b01000 },
        ':' => .{ 0, 0b01100, 0b01100, 0, 0b01100, 0b01100, 0 },
        '/' => .{ 0b00001, 0b00010, 0b00010, 0b00100, 0b01000, 0b01000, 0b10000 },
        '%' => .{ 0b11001, 0b11010, 0b00010, 0b00100, 0b01000, 0b01011, 0b10011 },
        '>' => .{ 0b01000, 0b00100, 0b00010, 0b00001, 0b00010, 0b00100, 0b01000 },
        '<' => .{ 0b00010, 0b00100, 0b01000, 0b10000, 0b01000, 0b00100, 0b00010 },
        '#' => .{ 0b01010, 0b01010, 0b11111, 0b01010, 0b11111, 0b01010, 0b01010 },
        '=' => .{ 0, 0, 0b11111, 0, 0b11111, 0, 0 },
        '*' => .{ 0, 0b10101, 0b01110, 0b11111, 0b01110, 0b10101, 0 },
        '_' => .{ 0, 0, 0, 0, 0, 0, 0b11111 },
        '\'' => .{ 0b00100, 0b00100, 0b01000, 0, 0, 0, 0 },
        '(' => .{ 0b00010, 0b00100, 0b01000, 0b01000, 0b01000, 0b00100, 0b00010 },
        ')' => .{ 0b01000, 0b00100, 0b00010, 0b00010, 0b00010, 0b00100, 0b01000 },
        ' ' => .{ 0, 0, 0, 0, 0, 0, 0 },
        else => null,
    };
}

/// Characters the dot face draws (others fall back to the font).
pub fn dotable(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (glyph(ch) == null) return false;
    return true;
}

pub const DotStyle = struct {
    /// Round dots (readouts) or square cells (labels).
    round: bool = true,
    /// Unlit dots (LED look); alpha 0 = not drawn.
    off: Rgba = 0,
    glow: f32 = 0,
};

/// Advance of one character at character height `h` (5 dots + 1 gap, cell = h/7).
pub fn dotAdvance(h: f32) f32 {
    return h / 7 * 6;
}
pub fn dotWidth(s: []const u8, h: f32) f32 {
    if (s.len == 0) return 0;
    return @as(f32, @floatFromInt(s.len)) * dotAdvance(h) - h / 7;
}

/// Draws `s` in 3DAW Dot at (x, y) top-left, character height `h`. Returns the width.
pub fn dots(e: *Emitter, x: f32, y: f32, h: f32, s: []const u8, on: Rgba, st: DotStyle, clip: Rect) f32 {
    const cell = h / 7;
    const k: f32 = if (st.round) 0.84 else 0.9;
    const d = @max(0.8, cell * k);
    const pad = (cell - d) / 2;
    const corner: prim.Corner = if (st.round) .round else .square;
    var cx = x;
    for (s) |ch| {
        const g = glyph(ch) orelse glyph(' ').?;
        for (g, 0..) |row, ry| {
            for (0..5) |rx| {
                const lit = (row >> @intCast(4 - rx)) & 1 == 1;
                if (!lit and (st.off >> 24) == 0) continue;
                const r: Rect = .{ .x = cx + @as(f32, @floatFromInt(rx)) * cell + pad, .y = y + @as(f32, @floatFromInt(ry)) * cell + pad, .w = d, .h = d };
                prim.shape(e, r, if (lit) on else st.off, .{ .corner = @splat(corner), .size = @splat(d / 2), .glow = if (lit) st.glow else 0 }, clip);
            }
        }
        cx += dotAdvance(h);
    }
    return dotWidth(s, h);
}

/// Giant outlined dot letters (backdrop watermark, R17 §4.2): each lit dot as a hairline square.
pub fn dotsOutline(e: *Emitter, x: f32, y: f32, h: f32, s: []const u8, color: Rgba, clip: Rect) void {
    const cell = h / 7;
    var cx = x;
    for (s) |ch| {
        const g = glyph(ch) orelse glyph(' ').?;
        for (g, 0..) |row, ry| for (0..5) |rx| {
            if ((row >> @intCast(4 - rx)) & 1 == 0) continue;
            const r: Rect = .{ .x = cx + @as(f32, @floatFromInt(rx)) * cell + 1, .y = y + @as(f32, @floatFromInt(ry)) * cell + 1, .w = cell - 2, .h = cell - 2 };
            prim.shape(e, r, color, .{ .stroke = 1 }, clip);
        };
        cx += dotAdvance(h);
    }
}

// ------------------------------------------------------------------ specimen tags

/// `> NAME +n` outlined tag with a 2 pt colour spine (iori.me specimen-map language).
/// Returns the tag width. `count` 0 = no count.
pub fn tag(e: *Emitter, t: *const Tokens, x: f32, y: f32, h: f32, name: []const u8, count: u32, color: Rgba, selected: bool, clip: Rect) f32 {
    var nb: [72]u8 = undefined;
    var n: usize = 0;
    nb[0] = '>';
    nb[1] = ' ';
    n = 2;
    for (name) |ch| if (n < nb.len - 12) {
        nb[n] = std.ascii.toUpper(ch);
        n += 1;
    };
    if (count > 0) {
        const s = std.fmt.bufPrint(nb[n..], "  +{d}", .{count}) catch "";
        n += s.len;
    }
    const label = nb[0..n];
    const w = e.measure(.micro, label) + 12;
    const r: Rect = .{ .x = x, .y = y, .w = w, .h = h };
    e.rect(r, tk.withAlpha(color, if (selected) 56 else 22), 0, clip);
    prim.shape(e, r, color, .{ .stroke = 1 }, clip);
    e.rect(.{ .x = x, .y = y, .w = 2, .h = h }, color, 0, clip);
    e.text(.micro, label, x + 7, y + h / 2 + 3.2, if (selected) t.text_primary else @import("skin.zig").legible(t, color, t.surface_panel), clip);
    return w;
}

// ------------------------------------------------------------------ status line, scale bar

pub const Stat = struct { key: []const u8, val: []const u8 };

/// `KEY VAL  KEY VAL …` micro labels in dim + values in the ink, left to right. Returns the end x.
pub fn statusLine(e: *Emitter, t: *const Tokens, x: f32, baseline: f32, stats: []const Stat, ink: Rgba, clip: Rect) f32 {
    var cx = x;
    for (stats) |s| {
        // only whole items: stop before one would cross the clip's right edge
        if (cx + e.measure(.micro, s.key) + 4 + e.measure(.micro, s.val) > clip.x + clip.w) break;
        e.text(.micro, s.key, cx, baseline, t.text_dim, clip);
        cx += e.measure(.micro, s.key) + 4;
        e.text(.micro, s.val, cx, baseline, ink, clip);
        cx += e.measure(.micro, s.val) + 12;
    }
    return cx;
}

/// A microscope-style scale bar: |———| LABEL.
pub fn scaleBar(e: *Emitter, x: f32, y: f32, w: f32, label: []const u8, color: Rgba, clip: Rect) void {
    e.rect(.{ .x = x, .y = y, .w = w, .h = 1.5 }, color, 0, clip);
    e.rect(.{ .x = x, .y = y - 3, .w = 1.5, .h = 4.5 }, color, 0, clip);
    e.rect(.{ .x = x + w - 1.5, .y = y - 3, .w = 1.5, .h = 4.5 }, color, 0, clip);
    e.text(.micro, label, x + w + 5, y + 3, color, clip);
}

// ------------------------------------------------------------------ tri-chevron mark

/// The stacked tri-chevron family mark (D73: 3die may ship its own marks): three arrow caps.
pub fn chevrons(e: *Emitter, x: f32, y: f32, s: f32, cols: [3]Rgba, bg: Rgba, clip: Rect) void {
    for (cols, 0..) |c, i| {
        const yy = y + @as(f32, @floatFromInt(i)) * s * 0.34;
        const h = s * 0.5;
        // a cap = a rect with both top corners chamfered to the apex, minus the same cap shifted down
        prim.shape(e, .{ .x = x, .y = yy, .w = s, .h = h }, c, .{ .corner = .{ .chamfer, .chamfer, .square, .square }, .size = .{ s / 2, s / 2, 0, 0 } }, clip);
        if (i == cols.len - 1) continue;
        _ = bg;
    }
}

// ------------------------------------------------------------------ orb launcher geometry

/// Positions of `n` launcher dots on a ring of radius `ring` around (cx, cy), starting at 12
/// o'clock, clockwise. Shared by the drawing and the hit test so they cannot disagree.
pub fn orbDot(cx: f32, cy: f32, ring: f32, i: usize, n: usize) [2]f32 {
    const a = -std.math.pi / 2.0 + @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(@max(1, n))) * 2 * std.math.pi;
    return .{ cx + @cos(a) * ring, cy + @sin(a) * ring };
}

/// Which launcher dot a drag from the orb centre points at: the dot whose angle is nearest the
/// drag direction, once the drag is longer than `dead` points (hold the orb, drag toward a tool).
pub fn orbPick(cx: f32, cy: f32, px: f32, py: f32, n: usize, dead: f32) ?usize {
    const dx = px - cx;
    const dy = py - cy;
    if (n == 0 or dx * dx + dy * dy < dead * dead) return null;
    var a = std.math.atan2(dy, dx) + std.math.pi / 2.0; // 0 at 12 o'clock
    if (a < 0) a += 2 * std.math.pi;
    const step = 2 * std.math.pi / @as(f32, @floatFromInt(n));
    return @as(usize, @intFromFloat(@round(a / step))) % n;
}

test "die: dot face covers readouts and keeps widths" {
    try std.testing.expect(dotable("-18.0 DB"));
    try std.testing.expect(dotable("033.2.4"));
    try std.testing.expect(dotable("> VOX +3"));
    try std.testing.expect(!dotable("é"));
    try std.testing.expectApproxEqAbs(@as(f32, 6 * 7 * 3 - 7), dotWidth("ABC", 49), 1e-4);
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-+.,:/%><#=*_'() ") |ch| _ = glyph(ch).?;
}

test "die: orb pick follows the drag direction" {
    try std.testing.expectEqual(@as(?usize, null), orbPick(0, 0, 3, 3, 8, 12));
    try std.testing.expectEqual(@as(?usize, 0), orbPick(0, 0, 0, -40, 8, 12)); // up = first dot
    try std.testing.expectEqual(@as(?usize, 2), orbPick(0, 0, 40, 0, 8, 12)); // right
    try std.testing.expectEqual(@as(?usize, 4), orbPick(0, 0, 0, 40, 8, 12)); // down
    try std.testing.expectEqual(@as(?usize, 6), orbPick(0, 0, -40, 0, 8, 12)); // left
    const p = orbDot(0, 0, 10, 2, 8);
    try std.testing.expectApproxEqAbs(@as(f32, 10), p[0], 1e-4);
}
