//! R14 §6 renderer primitives on the one-pipeline instanced renderer (draw.zig + ui.wgsl):
//!
//!   * `shape`  rect SDF v2: per-corner square / round / chamfer with its own size, stroke-only
//!              mode, procedural materials (gradient, scanlines, dots, grid) and outer glow.
//!   * `plot`   one quad per curve; samples go to a per-frame storage buffer. Modes: AA line,
//!              fill to the floor (terrain), fill from the top (gain reduction), LED cells (from the
//!              floor or hanging from the top), dotted line. Optional glow.
//!   * `arc`    ring segment with butt/round caps, or a tick ring (dials), optional glow.
//!   * helpers: 7-segment readouts (`seg7`), LED bars (`ledBar`), notched header tabs (`tab`),
//!              screws, corner brackets.
//!
//! Glow is written with alpha 0, which the premultiplied One/OneMinusSrcAlpha blend turns into
//! a pure add: no blur pass, no extra pipeline. Instance packing (`Instance.kind` high bits):
//!   shape: 8-15 corner kinds (2 bits per corner TL TR BR BL), 16-23 glow px, 24-27 material
//!   plot:  8-11 mode, 12 no-line, 16-23 glow px
//!   arc:   8 round caps, 16-23 glow px
//!   orb:   8-9 style (aero, alien, flat), 10 strata, 11 waveform, 16-23 glow px; aux floats in the
//!          plot buffer (see `orb`)
//!   audio bodies: 8 dot columns (pitch in `radius`)
const std = @import("std");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");

const Rect = draw.Rect;
const Emitter = draw.Emitter;

pub const Corner = enum(u2) { square = 0, round = 1, chamfer = 2 };
pub const Material = enum(u4) {
    flat = 0,
    gradient = 1,
    scan = 2,
    dots = 3,
    grid = 4,
    /// D78 Aero glass: translucent, bright top, sheen band, white rim light.
    glass = 5,
    /// D78 gel capsule: glossy gradient, highlight capsule, bottom inner light.
    gel = 6,
    /// D78 bubble: sphere shading (specular spot, bright rim, clear centre).
    bubble = 7,
    /// D78 soft drop shadow over the glow radius (no fill rim).
    shadow = 8,
    /// D164 watercolour wash: blooms, wobbly edge, pigment pooling at the rim (mat = wetness).
    watercolour = 9,
    /// D164 cold-press paper: fibres, tooth, a warm vignette (mat = tooth).
    paper = 10,
};

pub const ShapeStyle = struct {
    /// TL, TR, BR, BL.
    corner: [4]Corner = @splat(.square),
    /// Corner size per corner (points).
    size: [4]f32 = @splat(0),
    /// Stroke width in points; 0 = filled.
    stroke: f32 = 0,
    /// Outer glow radius in points (0 = none).
    glow: f32 = 0,
    material: Material = .flat,
    /// Material strength 0..1.
    mat: f32 = 0,

    pub fn all(c: Corner, size: f32) ShapeStyle {
        return .{ .corner = @splat(c), .size = @splat(size) };
    }
};

fn glowPx(e: *const Emitter, g: f32) u32 {
    return @intFromFloat(std.math.clamp(@round(g * e.s), 0, 255));
}

pub fn shape(e: *Emitter, r: Rect, color: tk.Rgba, st: ShapeStyle, clip: Rect) void {
    if (r.w <= 0 or r.h <= 0) return;
    const g = glowPx(e, st.glow);
    const gp = @as(f32, @floatFromInt(g)) / e.s;
    var kinds: u32 = 0;
    for (st.corner, 0..) |c, i| kinds |= @as(u32, @intFromEnum(c)) << @intCast(i * 2);
    const kind = @intFromEnum(draw.Kind.shape) | (kinds << 8) | (g << 16) | (@as(u32, @intFromEnum(st.material)) << 24);
    e.push(.{
        .rect = .{ (r.x - gp) * e.s, (r.y - gp) * e.s, (r.w + 2 * gp) * e.s, (r.h + 2 * gp) * e.s },
        .uv = .{ st.size[0] * e.s, st.size[1] * e.s, st.size[2] * e.s, st.size[3] * e.s },
        .clip = e.px(clip),
        .color = color,
        .kind = kind,
        .radius = st.stroke * e.s,
        .extra = st.mat,
    });
}

pub const PlotMode = enum(u4) { line = 0, fill = 1, fill_top = 2, cells = 3, dots = 4, cells_top = 5 };

pub const PlotStyle = struct {
    mode: PlotMode = .line,
    /// Line width (points); dot radius × 2 for `.dots`.
    width: f32 = 1.5,
    /// Fill alpha (fill modes) or unlit-cell alpha (cell modes).
    fill: f32 = 0,
    /// Cell pitch (cells) or dot pitch in x (dots), points.
    cell: [2]f32 = .{ 4, 4 },
    glow: f32 = 0,
    /// Fill modes only: draw the fill without the line.
    no_line: bool = false,
};

/// A curve over `r`: `ys` evenly spaced from the left to the right edge, 0 = top … 1 = bottom.
pub fn plot(e: *Emitter, r: Rect, ys: []const f32, color: tk.Rgba, st: PlotStyle, clip: Rect) void {
    if (r.w <= 0 or r.h <= 0 or ys.len < 2) return;
    const h = plotBegin(e, ys.len) orelse return;
    @memcpy(h.s, ys);
    plotDraw(e, r, h, color, st, clip);
}

/// Samples reserved in this frame's plot buffer (4 header floats precede them).
pub const Plot = struct { off: usize, s: []f32 };

/// Reserves `n` samples for the caller to fill in place; draw them (any number of times, in any
/// style) with `plotDraw`. Null when there is no plot buffer or the frame's budget is spent.
pub fn plotBegin(e: *Emitter, n: usize) ?Plot {
    if (n < 2) return null;
    const pd = e.plot_data orelse return null;
    const a = pd.alloc(n + 4) orelse return null;
    return .{ .off = a.off + 4, .s = a.s[4..] };
}

/// Segments per quad when a line or dotted curve is split into tight chunks.
const chunk = 24;

pub fn plotDraw(e: *Emitter, r: Rect, h: Plot, color: tk.Rgba, st: PlotStyle, clip: Rect) void {
    if (r.w <= 0 or r.h <= 0) return;
    const pd = e.plot_data orelse return;
    // header: plot area in px (pixel centres are compared against it in the shader)
    pd.buf[h.off - 4] = r.x * e.s;
    pd.buf[h.off - 3] = r.y * e.s;
    pd.buf[h.off - 2] = r.w * e.s;
    pd.buf[h.off - 1] = r.h * e.s;
    for (h.s) |*y| if (!std.math.isFinite(y.*)) {
        y.* = 1;
    };
    const g = glowPx(e, st.glow);
    const hw = @max(0.5, st.width * 0.5 * e.s);
    const pad = (@as(f32, @floatFromInt(g)) + hw + 1) / e.s;
    const n = h.s.len;
    const filled = switch (st.mode) {
        .fill, .fill_top, .cells, .cells_top => true,
        .line, .dots => false,
    };
    if (filled) {
        const cells = st.mode == .cells or st.mode == .cells_top;
        const p = if (cells) 0 else pad;
        e.push(plotInst(e, .{ .x = r.x - p, .y = r.y - p, .w = r.w + 2 * p, .h = r.h + 2 * p }, h, n, color, st.mode, true, g, hw, st, clip));
        if (cells or st.no_line) return;
    }
    // line or dots: tight quads per chunk of segments
    const mode: PlotMode = if (st.mode == .dots) .dots else .line;
    const stepx = r.w / @as(f32, @floatFromInt(n - 1));
    const reach: usize = @intFromFloat(@ceil(pad / @max(stepx, 1e-3)) + 1);
    var c0: usize = 0;
    while (c0 < n - 1) : (c0 += chunk) {
        const c1 = @min(n - 1, c0 + chunk);
        const lo = c0 -| reach;
        const hi = @min(n - 1, c1 + reach);
        var ymin: f32 = h.s[lo];
        var ymax: f32 = h.s[lo];
        for (h.s[lo .. hi + 1]) |y| {
            ymin = @min(ymin, y);
            ymax = @max(ymax, y);
        }
        const x0 = r.x + @as(f32, @floatFromInt(c0)) * stepx - (if (c0 == 0) pad else 0);
        const x1 = r.x + @as(f32, @floatFromInt(c1)) * stepx + (if (c1 == n - 1) pad else 0);
        const q = Rect{ .x = x0, .y = r.y + ymin * r.h - pad, .w = x1 - x0, .h = (ymax - ymin) * r.h + 2 * pad };
        e.push(plotInst(e, q, h, n, color, mode, false, g, hw, st, clip));
    }
}

fn plotInst(e: *const Emitter, q: Rect, h: Plot, n: usize, color: tk.Rgba, mode: PlotMode, no_line: bool, g: u32, hw: f32, st: PlotStyle, clip: Rect) draw.Instance {
    const kind = @intFromEnum(draw.Kind.plot) | (@as(u32, @intFromEnum(mode)) << 8) | (@as(u32, @intFromBool(no_line)) << 12) | (g << 16);
    return .{
        .rect = .{ q.x * e.s, q.y * e.s, q.w * e.s, q.h * e.s },
        .uv = .{ @floatFromInt(h.off), @floatFromInt(n), st.cell[0] * e.s, st.cell[1] * e.s },
        .clip = e.px(clip),
        .color = color,
        .kind = kind,
        .radius = hw,
        .extra = st.fill,
    };
}

pub const ArcStyle = struct {
    /// Ring thickness (points); for ticks, the tick length.
    thickness: f32 = 3,
    round_caps: bool = false,
    glow: f32 = 0,
    /// Tick ring: angle between ticks (radians); 0 = solid arc.
    tick_step: f32 = 0,
    /// Tick width (points).
    tick_w: f32 = 1,
};

/// Arc around (cx, cy) with outer radius `ro` from angle `a0` to `a1` (radians, 0 = 12 o'clock,
/// clockwise, a0 ≤ a1, span ≤ 2π).
pub fn arc(e: *Emitter, cx: f32, cy: f32, ro: f32, a0: f32, a1: f32, color: tk.Rgba, st: ArcStyle, clip: Rect) void {
    if (ro <= 0 or a1 < a0) return;
    const g = glowPx(e, st.glow);
    const pad = (@as(f32, @floatFromInt(g)) + 1) / e.s;
    const R = ro + pad;
    const kind = @intFromEnum(draw.Kind.arc) | (@as(u32, @intFromBool(st.round_caps)) << 8) | (g << 16);
    e.push(.{
        .rect = .{ (cx - R) * e.s, (cy - R) * e.s, 2 * R * e.s, 2 * R * e.s },
        .uv = .{ a0, a1, st.thickness * e.s, st.tick_step },
        .clip = e.px(clip),
        .color = color,
        .kind = kind,
        .radius = ro * e.s,
        .extra = st.tick_w * e.s,
    });
}

/// Dial scale: 7 o'clock to 5 o'clock (270°), as R14's Console dials.
pub const dial_a0: f32 = -0.75 * std.math.pi;
pub const dial_a1: f32 = 0.75 * std.math.pi;

/// Audio body in dot columns (Console waveforms): same as `Emitter.audio`, pitch in points.
pub fn audioDots(e: *Emitter, r: Rect, prm: [4]f32, clip: Rect, color: tk.Rgba, kind: draw.Kind, alpha: f32, pitch: f32) void {
    e.push(.{ .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s }, .uv = prm, .clip = e.px(clip), .color = color, .kind = @intFromEnum(kind) | (1 << 8), .radius = pitch * e.s, .extra = alpha });
}

// ------------------------------------------------------------------ 7-segment readouts

//  aaa
// f   b      bit 0 a, 1 b, 2 c, 3 d, 4 e, 5 f, 6 g
//  ggg
// e   c
//  ddd
pub fn seg7Bits(ch: u8) ?u7 {
    return switch (ch) {
        '0', 'O' => 0b0111111,
        '1', 'I' => 0b0000110,
        '2' => 0b1011011,
        '3' => 0b1001111,
        '4' => 0b1100110,
        '5', 'S' => 0b1101101,
        '6' => 0b1111101,
        '7' => 0b0000111,
        '8' => 0b1111111,
        '9' => 0b1101111,
        '-' => 0b1000000,
        '_' => 0b0001000,
        'A' => 0b1110111,
        'b' => 0b1111100,
        'C' => 0b0111001,
        'c' => 0b1011000,
        'd' => 0b1011110,
        'E' => 0b1111001,
        'F' => 0b1110001,
        'G' => 0b0111101,
        'H' => 0b1110110,
        'h' => 0b1110100,
        'L' => 0b0111000,
        'n' => 0b1010100,
        'o' => 0b1011100,
        'P' => 0b1110011,
        'r' => 0b1010000,
        't' => 0b1111000,
        'U' => 0b0111110,
        'u' => 0b0011100,
        'y' => 0b1101110,
        ' ' => 0,
        else => null,
    };
}

pub const Seg7Style = struct {
    /// Unlit segments ("ghost 8s"); alpha 0 = not drawn.
    off: tk.Rgba = 0,
    glow: f32 = 0,
    /// Digit width as a fraction of the height.
    aspect: f32 = 0.52,
    /// Segment thickness as a fraction of the height.
    weight: f32 = 0.12,
    /// Slant (x shift per point of height, italics like hardware readouts).
    slant: f32 = 0,
};

/// Width of `s` drawn at height `h` (dots and colons are narrow).
pub fn seg7Width(s: []const u8, h: f32, st: Seg7Style) f32 {
    var w: f32 = 0;
    const dw = h * st.aspect;
    const gap = h * 0.14;
    for (s) |ch| w += if (ch == '.' or ch == ':') h * 0.18 else dw + gap;
    return w;
}

/// Hexagonal segments (chamfered ends) at (x, y) top-left, height `h`. Returns the width used.
pub fn seg7(e: *Emitter, x: f32, y: f32, h: f32, s: []const u8, on: tk.Rgba, st: Seg7Style, clip: Rect) f32 {
    const dw = h * st.aspect;
    const t = @max(1, h * st.weight);
    const gap = h * 0.14;
    const half = h / 2;
    var cx = x;
    for (s) |ch| {
        if (ch == '.' or ch == ':') {
            const d = t;
            if (ch == '.') {
                shape(e, .{ .x = cx + h * 0.02, .y = y + h - d, .w = d, .h = d }, on, .{ .glow = st.glow }, clip);
            } else {
                shape(e, .{ .x = cx + h * 0.02, .y = y + h * 0.28, .w = d, .h = d }, on, .{ .glow = st.glow }, clip);
                shape(e, .{ .x = cx + h * 0.02, .y = y + h * 0.66, .w = d, .h = d }, on, .{ .glow = st.glow }, clip);
            }
            cx += h * 0.18;
            continue;
        }
        const bits: u7 = seg7Bits(ch) orelse seg7Bits(std.ascii.toUpper(ch)) orelse 0b1000000;
        const segs = [7]Rect{
            .{ .x = cx + t * 0.5, .y = y, .w = dw - t, .h = t }, // a
            .{ .x = cx + dw - t, .y = y + t * 0.5, .w = t, .h = half - t * 0.5 }, // b
            .{ .x = cx + dw - t, .y = y + half, .w = t, .h = half - t * 0.5 }, // c
            .{ .x = cx + t * 0.5, .y = y + h - t, .w = dw - t, .h = t }, // d
            .{ .x = cx, .y = y + half, .w = t, .h = half - t * 0.5 }, // e
            .{ .x = cx, .y = y + t * 0.5, .w = t, .h = half - t * 0.5 }, // f
            .{ .x = cx + t * 0.5, .y = y + half - t * 0.5, .w = dw - t, .h = t }, // g
        };
        const inset = @max(0.4, t * 0.12); // hairline gap between segments
        for (segs, 0..) |sr0, i| {
            const lit = (bits >> @intCast(i)) & 1 == 1;
            if (!lit and (st.off >> 24) == 0) continue;
            var sr = sr0;
            if (sr.w > sr.h) {
                sr.x += inset;
                sr.w -= 2 * inset;
            } else {
                sr.y += inset;
                sr.h -= 2 * inset;
            }
            const k = @min(sr.w, sr.h) / 2;
            shape(e, sr, if (lit) on else st.off, .{ .corner = @splat(.chamfer), .size = @splat(k), .glow = if (lit) st.glow else 0 }, clip);
        }
        cx += dw + gap;
    }
    return cx - x;
}

// ------------------------------------------------------------------ LED bars, frames

pub const LedStyle = struct {
    /// Cell size along the bar and gap (points).
    cell: f32 = 3,
    gap: f32 = 1,
    /// Unlit cell colour (alpha 0 = skip).
    off: tk.Rgba = 0,
    glow: f32 = 0,
    vertical: bool = true,
};

/// A segmented level bar: `u` in 0..1 of `r` lit with `on` (or by `colorAt(u_cell)` when given).
pub fn ledBar(e: *Emitter, r: Rect, u: f32, on: tk.Rgba, st: LedStyle, clip: Rect, colorAt: ?*const fn (f32) tk.Rgba) void {
    const len = if (st.vertical) r.h else r.w;
    const pitch = st.cell + st.gap;
    if (pitch <= 0 or len <= 0) return;
    const n: usize = @intFromFloat(@floor((len + st.gap) / pitch));
    const lit_n: usize = @intFromFloat(@round(std.math.clamp(u, 0, 1) * @as(f32, @floatFromInt(n))));
    for (0..n) |i| {
        const lit = i < lit_n;
        if (!lit and (st.off >> 24) == 0) continue;
        const fi: f32 = @floatFromInt(i);
        const cr: Rect = if (st.vertical)
            .{ .x = r.x, .y = r.y + r.h - (fi + 1) * pitch + st.gap, .w = r.w, .h = st.cell }
        else
            .{ .x = r.x + fi * pitch, .y = r.y, .w = st.cell, .h = r.h };
        const col = if (!lit) st.off else if (colorAt) |f| f((fi + 0.5) / @as(f32, @floatFromInt(n))) else on;
        e.rect(cr, col, 0, clip);
    }
}

/// Header tab: a filled label plate whose right end is cut at 45° (the "01 EQ" tag).
pub fn tab(e: *Emitter, r: Rect, color: tk.Rgba, clip: Rect) void {
    shape(e, r, color, .{ .corner = .{ .square, .chamfer, .square, .square }, .size = .{ 0, r.h, 0, 0 } }, clip);
}

/// Corner brackets (frame ticks) of length `len` at each corner of `r`.
pub fn brackets(e: *Emitter, r: Rect, len: f32, w: f32, color: tk.Rgba, clip: Rect) void {
    const l = @min(len, @min(r.w, r.h) / 2);
    const xs = [2]f32{ r.x, r.x + r.w - w };
    const ys = [2]f32{ r.y, r.y + r.h - w };
    for (xs, 0..) |x, i| for (ys) |y| {
        e.rect(.{ .x = if (i == 0) x else x + w - l, .y = y, .w = l, .h = w }, color, 0, clip);
    };
    for (ys, 0..) |y, j| for (xs) |x| {
        e.rect(.{ .x = x, .y = if (j == 0) y else y + w - l, .w = w, .h = l }, color, 0, clip);
    };
}

/// A screw head: dark disc with a slot.
pub fn screw(e: *Emitter, cx: f32, cy: f32, d: f32, color: tk.Rgba, slot: tk.Rgba, clip: Rect) void {
    e.rect(.{ .x = cx - d / 2, .y = cy - d / 2, .w = d, .h = d }, color, d / 2, clip);
    e.segment(cx - d * 0.3, cy + d * 0.3, cx + d * 0.3, cy - d * 0.3, @max(0.6, d * 0.14), slot, clip);
}

// ------------------------------------------------------------------ tests (CPU packing)

fn testEmitter(out: []draw.Instance, pd: *draw.PlotData) Emitter {
    return .{ .out = out, .s = 2, .plot_data = pd };
}

test "shape packs per-corner kinds, sizes, glow and material" {
    var out: [8]draw.Instance = undefined;
    var buf: [16]f32 = undefined;
    var pd: draw.PlotData = .{ .buf = &buf };
    var e = testEmitter(&out, &pd);
    shape(&e, .{ .x = 10, .y = 10, .w = 40, .h = 20 }, 0xff00ff00, .{ .corner = .{ .chamfer, .round, .square, .chamfer }, .size = .{ 6, 3, 0, 6 }, .stroke = 1, .glow = 2, .material = .scan, .mat = 0.25 }, .{ .w = 100, .h = 100 });
    try std.testing.expectEqual(@as(usize, 1), e.n);
    const i = out[0];
    try std.testing.expectEqual(draw.Kind.shape, draw.kindOf(i.kind));
    try std.testing.expectEqual(@as(u32, 2 | (1 << 2) | (0 << 4) | (2 << 6)), (i.kind >> 8) & 0xff);
    try std.testing.expectEqual(@as(u32, 4), (i.kind >> 16) & 0xff); // 2 pt glow at 2x
    try std.testing.expectEqual(@as(u32, @intFromEnum(Material.scan)), (i.kind >> 24) & 0xf);
    // quad grown by the glow, sizes in px
    try std.testing.expectEqualSlices(f32, &.{ 16, 16, 88, 48 }, &i.rect);
    try std.testing.expectEqualSlices(f32, &.{ 12, 6, 0, 12 }, &i.uv);
    try std.testing.expectEqual(@as(f32, 2), i.radius);
}

test "plot copies samples into the frame buffer; without a buffer it is skipped" {
    var out: [8]draw.Instance = undefined;
    var buf: [8]f32 = undefined;
    var pd: draw.PlotData = .{ .buf = &buf };
    var e = testEmitter(&out, &pd);
    plot(&e, .{ .w = 100, .h = 50 }, &.{ 0, 0.5, std.math.nan(f32) }, 0xffffffff, .{ .mode = .cells, .cell = .{ 4, 3 } }, .{ .w = 100, .h = 50 });
    try std.testing.expectEqual(@as(usize, 7), pd.n);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0, 200, 100, 0, 0.5, 1 }, buf[0..7]); // header (px) + samples; non-finite → floor
    try std.testing.expectEqual(draw.Kind.plot, draw.kindOf(out[0].kind));
    try std.testing.expectEqual(@as(u32, 3), (out[0].kind >> 8) & 0xf);
    try std.testing.expectEqualSlices(f32, &.{ 4, 3, 8, 6 }, &out[0].uv);
    try std.testing.expectEqual(@as(usize, 1), e.n); // cells: one quad
    plot(&e, .{ .w = 100, .h = 50 }, &.{ 0, 1 }, 0xffffffff, .{}, .{ .w = 100, .h = 50 }); // over budget (2 + 4 > 1 left)
    try std.testing.expectEqual(@as(usize, 1), e.n);
    e.plot_data = null;
    plot(&e, .{ .w = 100, .h = 50 }, &.{ 0, 1 }, 0xffffffff, .{}, .{ .w = 100, .h = 50 });
    try std.testing.expectEqual(@as(usize, 1), e.n);
}

test "seg7: digit table and lit segment counts" {
    var out: [128]draw.Instance = undefined;
    var buf: [1]f32 = undefined;
    var pd: draw.PlotData = .{ .buf = &buf };
    var e = testEmitter(&out, &pd);
    _ = seg7(&e, 0, 0, 20, "8", 0xffffffff, .{}, .{ .w = 100, .h = 100 });
    try std.testing.expectEqual(@as(usize, 7), e.n);
    e.n = 0;
    _ = seg7(&e, 0, 0, 20, "1", 0xffffffff, .{ .off = 0x20ffffff }, .{ .w = 100, .h = 100 });
    try std.testing.expectEqual(@as(usize, 7), e.n); // 2 lit + 5 ghosts
    var lit: usize = 0;
    for (out[0..7]) |i| lit += @intFromBool(i.color == 0xffffffff);
    try std.testing.expectEqual(@as(usize, 2), lit);
    e.n = 0;
    _ = seg7(&e, 0, 0, 20, "-6.2", 0xffffffff, .{}, .{ .w = 100, .h = 100 });
    try std.testing.expectEqual(@as(usize, 1 + 6 + 1 + 5), e.n);
    try std.testing.expect(seg7Width("-6.2", 20, .{}) > 3 * 20 * 0.52);
}

test "ledBar lights the right number of cells" {
    var out: [64]draw.Instance = undefined;
    var buf: [1]f32 = undefined;
    var pd: draw.PlotData = .{ .buf = &buf };
    var e = testEmitter(&out, &pd);
    ledBar(&e, .{ .w = 6, .h = 40 }, 0.5, 0xffffffff, .{ .cell = 3, .gap = 1 }, .{ .w = 100, .h = 100 }, null);
    try std.testing.expectEqual(@as(usize, 5), e.n); // 10 cells, half lit
    e.n = 0;
    ledBar(&e, .{ .w = 6, .h = 40 }, 0.5, 0xffffffff, .{ .cell = 3, .gap = 1, .off = 0x10ffffff }, .{ .w = 100, .h = 100 }, null);
    try std.testing.expectEqual(@as(usize, 10), e.n);
    // lit cells start at the bottom
    try std.testing.expect(out[0].rect[1] > out[9].rect[1]);
}

test "line plots are split into tight chunk quads" {
    var out: [16]draw.Instance = undefined;
    var buf: [128]f32 = undefined;
    var pd: draw.PlotData = .{ .buf = &buf };
    var e = testEmitter(&out, &pd);
    var ys: [97]f32 = undefined;
    for (&ys, 0..) |*y, i| y.* = if (i < 48) 0.1 else 0.9;
    plot(&e, .{ .w = 96, .h = 100 }, &ys, 0xffffffff, .{ .width = 2 }, .{ .w = 200, .h = 200 });
    try std.testing.expectEqual(@as(usize, 4), e.n); // 96 segments / 24
    // the first chunk only spans the flat top part (+ pad), not the whole height
    try std.testing.expect(out[0].rect[3] < 20 * 2);
    // fill + line = 1 fill quad + 4 line chunks
    e.n = 0;
    pd.reset();
    plot(&e, .{ .w = 96, .h = 100 }, &ys, 0xffffffff, .{ .mode = .fill, .fill = 0.3 }, .{ .w = 200, .h = 200 });
    try std.testing.expectEqual(@as(usize, 5), e.n);
    try std.testing.expectEqual(@as(u32, 1), (out[0].kind >> 12) & 1);
}

test "arc packs angles, thickness and tick step" {
    var out: [4]draw.Instance = undefined;
    var buf: [1]f32 = undefined;
    var pd: draw.PlotData = .{ .buf = &buf };
    var e = testEmitter(&out, &pd);
    arc(&e, 50, 50, 20, dial_a0, 0, 0xffffffff, .{ .thickness = 3, .round_caps = true, .tick_step = 0.1 }, .{ .w = 100, .h = 100 });
    const i = out[0];
    try std.testing.expectEqual(draw.Kind.arc, draw.kindOf(i.kind));
    try std.testing.expectEqual(@as(u32, 1), (i.kind >> 8) & 1);
    try std.testing.expectEqual(@as(f32, 40), i.radius);
    try std.testing.expectEqual(@as(f32, 6), i.uv[2]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), i.uv[3], 1e-6);
}

// ------------------------------------------------------------------ D78 orb

/// `sphere` (D165): a ray-traced glass sphere with a liquid volume, contact shadow and caustic.
pub const OrbLook = enum(u2) { aero = 0, alien = 1, flat = 2, sphere = 3 };
/// What of a `sphere` orb to draw: all, the body only, or the glass shell only (draw something
/// between body and shell to put it inside the orb).
pub const OrbPass = enum(u2) { all = 0, body = 1, shell = 2 };

pub const OrbStyle = struct {
    look: OrbLook = .aero,
    /// Fill level 0..1 (bottom → top).
    level: f32 = 0.5,
    /// Surface tilt, radians (slosh / pan).
    tilt: f32 = 0,
    /// Animation clock (seconds); constant = still (reduced motion).
    time: f32 = 0,
    /// Swirl / modulation 0..1.
    swirl: f32 = 0,
    /// Bubble density 0..1 (transients / notes).
    bubbles: f32 = 0,
    /// Idle swell amplitude (fraction of the radius).
    swell: f32 = 0.035,
    /// Core glow (pitch class); alpha = strength.
    core: ?tk.Rgba = null,
    /// Second liquid and how far it has mixed in (A ↔ B morph), 0 = none.
    col2: ?tk.Rgba = null,
    mix: f32 = 0,
    /// Live waveform on the surface, −1..1 (up to 64 samples).
    wave: []const f32 = &.{},
    /// Spectral strata bottom-up: colour + fraction of the height (up to 8).
    strata: []const Stratum = &.{},
    /// Outer glow (alien rim), points. For `sphere`: the padding for the shadow and caustic.
    glow: f32 = 0,
    pass: OrbPass = .all,
};
pub const Stratum = struct { color: tk.Rgba, frac: f32 };

fn rgbF(c: tk.Rgba) [4]f32 {
    return .{
        @as(f32, @floatFromInt(c & 0xff)) / 255,
        @as(f32, @floatFromInt((c >> 8) & 0xff)) / 255,
        @as(f32, @floatFromInt((c >> 16) & 0xff)) / 255,
        @as(f32, @floatFromInt((c >> 24) & 0xff)) / 255,
    };
}

/// Aux float count of an orb in the plot buffer.
pub fn orbAuxLen(st: OrbStyle) usize {
    const nw: usize = @min(st.wave.len, 64);
    const ns: usize = @min(st.strata.len, 8);
    return 12 + nw + 4 * ns;
}

/// A liquid orb centred at (cx, cy), radius `r` points (one instance; aux data rides in the
/// plot buffer: core rgba, second liquid rgb + mix, swell, wave count, strata count, then the
/// samples and strata). Without a plot buffer the orb still draws, with one plain liquid.
pub fn orb(e: *Emitter, cx: f32, cy: f32, r: f32, color: tk.Rgba, st: OrbStyle, clip: Rect) void {
    if (r <= 0) return;
    const g = glowPx(e, st.glow);
    const nw: usize = @min(st.wave.len, 64);
    const ns: usize = @min(st.strata.len, 8);
    var off: f32 = 0;
    if (e.plot_data) |pd| if (pd.alloc(orbAuxLen(st))) |a| {
        const b = a.s;
        const core = if (st.core) |c| rgbF(c) else [4]f32{ 0, 0, 0, 0 };
        const c2 = rgbF(st.col2 orelse color);
        b[0] = core[0];
        b[1] = core[1];
        b[2] = core[2];
        b[3] = core[3];
        b[4] = c2[0];
        b[5] = c2[1];
        b[6] = c2[2];
        b[7] = if (st.col2 != null) std.math.clamp(st.mix, 0, 1) else 0;
        b[8] = st.swell;
        b[9] = @floatFromInt(nw);
        b[10] = @floatFromInt(ns);
        b[11] = 0;
        for (st.wave[0..nw], 0..) |w, i| b[12 + i] = std.math.clamp(w, -1, 1);
        for (st.strata[0..ns], 0..) |s, i| {
            const c = rgbF(s.color);
            const o = 12 + nw + 4 * i;
            b[o] = c[0];
            b[o + 1] = c[1];
            b[o + 2] = c[2];
            b[o + 3] = s.frac;
        }
        off = @floatFromInt(a.off);
    };
    const flags: u32 = @as(u32, @intFromEnum(st.look)) << 8 | @as(u32, @intFromBool(ns > 0)) << 10 | @as(u32, @intFromBool(nw > 1)) << 11 | @as(u32, @intFromEnum(st.pass)) << 12 | g << 16;
    const gp = @as(f32, @floatFromInt(g)) / e.s;
    e.push(.{
        .rect = .{ (cx - r - gp) * e.s, (cy - r - gp) * e.s, 2 * (r + gp) * e.s, 2 * (r + gp) * e.s },
        .uv = .{ std.math.clamp(st.level, 0, 1), st.tilt, st.time, std.math.clamp(st.swirl, 0, 1) },
        .clip = e.px(clip),
        .color = color,
        .kind = @intFromEnum(draw.Kind.orb) | flags,
        .radius = off,
        .extra = std.math.clamp(st.bubbles, 0, 1),
    });
}

test "orb: one instance, aux floats in the plot buffer" {
    var inst: [4]draw.Instance = undefined;
    var buf: [256]f32 = undefined;
    var pd = draw.PlotData{ .buf = &buf };
    var e = Emitter{ .out = &inst, .s = 2, .plot_data = &pd };
    const w = [_]f32{ 0, 0.5, -0.5, 1 };
    const sv = [_]Stratum{ .{ .color = tk.parseHex("#ff0000"), .frac = 0.3 }, .{ .color = tk.parseHex("#00ff00"), .frac = 0.7 } };
    orb(&e, 50, 50, 20, tk.parseHex("#2fe6d6"), .{ .level = 0.6, .wave = &w, .strata = &sv, .look = .alien }, .{ .w = 200, .h = 200 });
    try std.testing.expectEqual(@as(usize, 1), e.n);
    try std.testing.expectEqual(draw.Kind.orb, draw.kindOf(inst[0].kind));
    try std.testing.expectEqual(@as(u32, 1), (inst[0].kind >> 8) & 3);
    try std.testing.expect((inst[0].kind >> 10) & 1 == 1 and (inst[0].kind >> 11) & 1 == 1);
    try std.testing.expectEqual(@as(usize, 12 + 4 + 8), pd.n);
    try std.testing.expectEqual(@as(f32, 4), buf[9]);
    try std.testing.expectEqual(@as(f32, 0.7), buf[12 + 4 + 4 + 3]);
    try std.testing.expectEqual(@as(f32, 0.6), inst[0].uv[0]);
}
