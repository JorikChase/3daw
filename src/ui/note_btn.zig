//! D93: notes, step cells and drum pads as buttons (docs/ux/playful-notes.md).
//!
//! One painter for all three: a slightly rounded, raised body (top light, bottom shade), coloured
//! by pitch class, velocity or track (the user's choice), with velocity shown twice — as the
//! filled share of the body and as brightness. Feedback: hover lifts by 1 pt with a soft shadow,
//! a press squashes the body (~8 %), a note you just placed pops (115 % → 100 % in ~120 ms).
//! Motion runs only when the animation clock allows it (Motion off / macOS Reduce motion / headless
//! = instant, R9); colour and fill always carry the state. Cost: 3–5 rounded rects per note.
//! Skinned looks (Console, 3die, Alien Studio …) keep their own corner shape and materials.
const std = @import("std");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");

const Rect = draw.Rect;
const Rgba = tk.Rgba;

pub const ColorMode = enum {
    pitch,
    velocity,
    track,
    pub fn label(m: ColorMode) []const u8 {
        return switch (m) {
            .pitch => "Colour: pitch",
            .velocity => "Colour: velocity",
            .track => "Colour: track",
        };
    }
    pub fn next(m: ColorMode) ColorMode {
        return switch (m) {
            .pitch => .velocity,
            .velocity => .track,
            .track => .pitch,
        };
    }
};

/// Twelve pitch-class hues round the wheel (C = red … B = magenta), bright and even in lightness.
const pc_hues = [12][]const u8{ "#ff5a5f", "#ff8a3d", "#ffb52e", "#ffd93d", "#b8e64a", "#5fd35f", "#2fd6b4", "#2fc7f0", "#4a9bff", "#7a7bff", "#b46bff", "#f05cd6" };
/// Velocity: cool (soft) → hot (hard).
const vel_ramp = [_][]const u8{ "#4a7bff", "#2fc7f0", "#5fd35f", "#ffd93d", "#ff8a3d", "#ff4f5a" };

pub fn colorOf(mode: ColorMode, key: u8, velocity: f32, track: Rgba) Rgba {
    return switch (mode) {
        .pitch => tk.parseHex(pc_hues[key % 12]),
        .velocity => blk: {
            const u = std.math.clamp(velocity, 0, 1) * @as(f32, @floatFromInt(vel_ramp.len - 1));
            const i: usize = @intFromFloat(@floor(u));
            const j = @min(i + 1, vel_ramp.len - 1);
            break :blk tk.mix(tk.parseHex(vel_ramp[i]), tk.parseHex(vel_ramp[j]), u - @floor(u));
        },
        .track => track,
    };
}

pub const Opts = struct {
    color: Rgba,
    /// 0..1: fill share and brightness.
    velocity: f32 = 0.8,
    selected: bool = false,
    hover: bool = false,
    pressed: bool = false,
    muted: bool = false,
    /// Landing pop 0..1 (1 = just landed, 0 = settled).
    pop: f32 = 0,
    /// Playback light 0..1 (step cells / pads hit by the playhead).
    lit: f32 = 0,
    /// Off: an empty step cell / pad (outline well, no fill).
    on: bool = true,
    focus: Rgba = 0xffffffff,
    /// The look's shape for clips (corner kind + size) when the look is skinned, else rounded.
    shape: ?prim.ShapeStyle = null,
    /// Draw the velocity fill (wide enough bodies only).
    fill: bool = true,
};

fn scaled(r: Rect, sx: f32, sy: f32, dy: f32) Rect {
    const w = r.w * sx;
    const h = r.h * sy;
    return .{ .x = r.x + (r.w - w) / 2, .y = r.y + (r.h - h) / 2 + dy, .w = w, .h = h };
}

/// The rect actually drawn (hover lift, press squash, landing pop).
pub fn visualRect(r: Rect, o: Opts) Rect {
    if (o.pressed) return scaled(r, 0.98, 0.84, 1);
    if (o.pop > 0) return scaled(r, 1 + 0.15 * o.pop * o.pop, 1 + 0.15 * o.pop * o.pop, 0);
    if (o.hover) return .{ .x = r.x, .y = r.y - 1, .w = r.w, .h = r.h };
    return r;
}

pub fn draw_(e: *draw.Emitter, r0: Rect, o: Opts, clip: Rect) void {
    if (r0.w <= 0.5 or r0.h <= 0.5) return;
    const r = visualRect(r0, o);
    const rad = @min(4, @min(r.h, r.w) / 3);
    const st: prim.ShapeStyle = o.shape orelse prim.ShapeStyle.all(.round, rad);
    var body = o.color;
    if (o.muted) body = tk.mix(body, 0xff808080, 0.7);
    if (!o.on) {
        // an empty cell: a quiet well with an outline
        prim.shape(e, r, tk.withAlpha(tk.mix(body, 0xff000000, 0.75), 90), st, clip);
        var ol = st;
        ol.stroke = 1;
        prim.shape(e, r, tk.withAlpha(body, if (o.hover) 160 else 70), ol, clip);
        return;
    }
    const v = std.math.clamp(o.velocity, 0, 1);
    const bright = 0.55 + 0.45 * v + 0.4 * o.lit;
    // hover: a soft shadow under the lifted body
    if (o.hover and !o.pressed) prim.shape(e, .{ .x = r.x + 1, .y = r.y + 2, .w = r.w, .h = r.h }, tk.withAlpha(0xff000000, 70), st, clip);
    const base = tk.mix(tk.mix(body, 0xff000000, 0.45), body, std.math.clamp(bright - 0.4, 0, 1));
    prim.shape(e, r, base, st, clip);
    // velocity fill: the filled share of the body, brighter
    if (o.fill and r.w > 8) {
        const fr = Rect{ .x = r.x, .y = r.y, .w = @max(2, r.w * v), .h = r.h };
        var fst = st;
        if (fr.w < r.w - rad) {
            fst.size[1] = 0; // square on the open side
            fst.size[2] = 0;
        }
        prim.shape(e, fr, tk.mix(body, 0xffffffff, 0.12 + 0.2 * o.lit), fst, clip);
    } else prim.shape(e, r, tk.mix(body, 0xffffffff, 0.12 * v + 0.2 * o.lit), st, clip);
    // raised: top light, bottom shade (not on tiny bodies)
    if (r.h >= 6) {
        e.rect(.{ .x = r.x + rad * 0.6, .y = r.y + 0.5, .w = @max(0, r.w - rad * 1.2), .h = 1 }, tk.withAlpha(0xffffffff, if (o.pressed) 40 else 110), 0, clip);
        e.rect(.{ .x = r.x + rad * 0.6, .y = r.y + r.h - 1.5, .w = @max(0, r.w - rad * 1.2), .h = 1 }, tk.withAlpha(0xff000000, 90), 0, clip);
    }
    // playback light: a glow round the body
    if (o.lit > 0.05) {
        var gs = st;
        gs.stroke = 1.5;
        gs.glow = 4 * o.lit;
        prim.shape(e, r, tk.withAlpha(tk.mix(body, 0xffffffff, 0.5), @intFromFloat(255 * o.lit)), gs, clip);
    }
    // selection: an outline in the focus colour
    if (o.selected) {
        var ss = st;
        ss.stroke = 1.5;
        prim.shape(e, .{ .x = r.x - 0.5, .y = r.y - 0.5, .w = r.w + 1, .h = r.h + 1 }, o.focus, ss, clip);
    }
}

/// Landing pop for a note placed `age` seconds ago (0 after ~120 ms; 0 without motion).
pub fn popOf(age: f32, motion: bool) f32 {
    if (!motion or age < 0 or age >= 0.12) return 0;
    return 1 - age / 0.12;
}

test "note buttons: colour modes, press squash / hover lift / pop geometry, popOf" {
    try std.testing.expect(colorOf(.pitch, 60, 0.5, 0) == colorOf(.pitch, 72, 0.1, 0)); // pitch class
    try std.testing.expect(colorOf(.velocity, 60, 0, 0) != colorOf(.velocity, 60, 1, 0));
    try std.testing.expectEqual(@as(Rgba, 0xff112233), colorOf(.track, 60, 1, 0xff112233));
    const r = Rect{ .x = 10, .y = 10, .w = 40, .h = 10 };
    try std.testing.expect(visualRect(r, .{ .color = 0, .pressed = true }).h < r.h);
    try std.testing.expect(visualRect(r, .{ .color = 0, .hover = true }).y < r.y);
    try std.testing.expect(visualRect(r, .{ .color = 0, .pop = 1 }).w > r.w);
    try std.testing.expectEqual(@as(f32, 0), popOf(0.01, false));
    try std.testing.expect(popOf(0.01, true) > 0.8 and popOf(0.2, true) == 0);
}
