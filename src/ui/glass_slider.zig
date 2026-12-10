//! D123: the R22 "macOS bubble" slider (proposal A) in the **Aero** and **3die** looks: a 4-pt
//! track, an accent fill, and a white knob that turns into a ×1.25 glass bubble while dragged.
//! In 3die it is 3die's yellow and the bubble leans 8 % yellow, as the D109 switch does.
//! Every other look keeps its own sliders.
//!
//! Only the drawing changes: callers keep their boxes, ids, hit rects, drags, fine drag (⇧),
//! double-click resets and keyboard/MCP access. The knob at rest is plain instances (a shadow
//! and a pill), so a screen full of sliders costs no glass; only the knob being dragged, or
//! still turning back to white, is a glass instance (`draw.Emitter.glass_knob`, set by the View
//! from the pressed control and the springs in `State`).
const std = @import("std");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
const glass = @import("glass.zig");
const gsw = @import("glass_switch.zig");

const Rect = draw.Rect;

pub fn enabled(t: *const tk.Tokens) bool {
    return gsw.enabled(t);
}

pub const Opts = struct {
    vertical: bool = false,
    /// fill from the middle (pan-like)
    bipolar: bool = false,
    /// the fill colour instead of the look's (a pre-fader send, a warning)
    color: ?tk.Rgba = null,
    disabled: bool = false,
    /// a short readout, drawn on the side away from the knob when it fits
    label: []const u8 = "",
    label_color: ?tk.Rgba = null,
};

/// The knob's size at rest (points) in a box `cross` points across: macOS's 24 × 20, smaller
/// boxes scale it down.
fn knobSize(cross: f32) [2]f32 {
    const z = std.math.clamp(cross / 20, 0.4, 1);
    return .{ 24 * z, 20 * z };
}

/// The knob centre along the box for value `u` (0…1): the knob stays inside the box.
pub fn knobPos(r: Rect, u: f32, vertical: bool) f32 {
    const k = knobSize(if (vertical) r.w else r.h);
    const along = if (vertical) r.h else r.w;
    const len = k[0];
    const uu = std.math.clamp(u, 0, 1);
    if (vertical) return r.y + r.h - len / 2 - (along - len) * uu;
    return r.x + len / 2 + (along - len) * uu;
}

fn near(a: Rect, b: Rect) bool {
    return @abs(a.x - b.x) < 0.5 and @abs(a.y - b.y) < 0.5 and @abs(a.w - b.w) < 0.5 and @abs(a.h - b.h) < 0.5 and a.w > 0;
}

pub fn slider(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, u_in: f32, o: Opts, clip: Rect) void {
    if (r.w <= 0 or r.h <= 0) return;
    const st = gsw.style(t, 1);
    const u = std.math.clamp(u_in, 0, 1);
    const vert = o.vertical;
    const cross = if (vert) r.w else r.h;
    const k = knobSize(cross);
    const th = @max(2, 4 * std.math.clamp(cross / 20, 0.5, 1));
    const c = if (vert) r.x + r.w / 2 else r.y + r.h / 2;
    const kp = knobPos(r, u, vert);
    const off = if (st.dark) tk.rgba(255, 255, 255, 46) else tk.rgba(0, 0, 0, 36);
    const fill = if (o.disabled) tk.withAlpha(t.text_dim, 140) else (o.color orelse st.accent) | 0xff000000;
    // track, then the fill from the start (or the middle) to the knob
    const k_half = k[0] / 2;
    if (vert) {
        const y0 = r.y + k_half - th / 2;
        const y1 = r.y + r.h - k_half + th / 2;
        e.rect(.{ .x = c - th / 2, .y = y0, .w = th, .h = y1 - y0 }, off, th / 2, clip);
        const from = if (o.bipolar) (y0 + y1) / 2 else y1;
        e.rect(.{ .x = c - th / 2, .y = @min(from, kp), .w = th, .h = @abs(from - kp) }, fill, th / 2, clip);
    } else {
        const x0 = r.x + k_half - th / 2;
        const x1 = r.x + r.w - k_half + th / 2;
        e.rect(.{ .x = x0, .y = c - th / 2, .w = x1 - x0, .h = th }, off, th / 2, clip);
        const from = if (o.bipolar) (x0 + x1) / 2 else x0;
        e.rect(.{ .x = @min(from, kp), .y = c - th / 2, .w = @abs(kp - from), .h = th }, fill, th / 2, clip);
    }
    // the readout on the free side
    if (o.label.len > 0 and !vert) {
        const lw = e.measure(.micro, o.label);
        const left_free = kp - k_half - r.x;
        const right_free = r.x + r.w - (kp + k_half);
        const col = o.label_color orelse t.text_primary;
        if (right_free >= lw + 4) {
            e.text(.micro, o.label, kp + k_half + (right_free - lw) / 2, c - th / 2 - 0.5, col, clip);
        } else if (left_free >= lw + 4) {
            e.text(.micro, o.label, r.x + (left_free - lw) / 2, c - th / 2 - 0.5, col, clip);
        }
    }
    // the knob: glass while dragged (and while it turns back), else a white pill with a shadow
    const gk = e.glass_knob;
    const active = near(gk.rect, r) and (gk.glass > 0.005 or gk.grow > 0.005);
    const g: f32 = if (active) 1 + 0.25 * gk.grow else 1;
    const kw = (if (vert) k[1] else k[0]) * g;
    const kh = (if (vert) k[0] else k[1]) * g;
    const kx = if (vert) c - kw / 2 else kp - kw / 2;
    const ky = if (vert) kp - kh / 2 else c - kh / 2;
    const rad = @min(kw, kh) / 2;
    if (active) {
        e.push(glass.shapeInstance(.{ .x = kx, .y = ky, .w = kw, .h = kh, .radius = rad, .profile = .bubble, .morph = gk.glass, .shadow = true, .tint = st.tint, .knob_grey = if (st.dark) 34 else 0, .clip = e.px(clip) }, e.s));
    } else {
        e.rect(.{ .x = kx - 0.5, .y = ky + 0.5, .w = kw + 1, .h = kh + 1 }, tk.rgba(0, 0, 0, 46), rad + 0.5, clip);
        e.rect(.{ .x = kx, .y = ky, .w = kw, .h = kh }, if (st.dark) tk.rgba(221, 221, 221, 255) else tk.rgba(255, 255, 255, 255), rad, clip);
    }
}

/// The View's press state: one slider at a time is dragged; its knob grows and turns to glass
/// (R22 measured springs), and turns back after release.
pub fn State(comptime Target: type) type {
    return struct {
        key: Target = .none,
        rect: Rect = .{},
        s: glass.Slider = .{},

        const Self = @This();
        /// Per frame, before drawing: `pressed` is the control under a held pointer, `rect` its
        /// box from the last frame (null: not drawn).
        pub fn step(g: *Self, pressed: Target, rect: ?Rect, dt: f32, animate: bool) draw.GlassKnob {
            if (pressed != .none and !std.meta.eql(pressed, g.key)) {
                g.key = pressed;
                g.s = .{};
            }
            if (rect) |r| g.rect = r;
            g.s.pressed = pressed != .none and std.meta.eql(pressed, g.key);
            if (animate) g.s.update(dt) else {
                const v: f32 = if (g.s.pressed) 1 else 0;
                g.s.grow = glass.Spring.init(v, glass.rates.press_grow);
                g.s.glass = glass.Spring.init(v, glass.rates.to_glass);
            }
            if (g.key == .none) return .{};
            return .{ .rect = g.rect, .grow = std.math.clamp(g.s.grow.x, 0, 1), .glass = std.math.clamp(g.s.glass.x, 0, 1) };
        }
    };
}

test "D123: the knob stays inside the box, ends at both values" {
    const r: Rect = .{ .x = 10, .y = 0, .w = 100, .h = 20 };
    try std.testing.expectApproxEqAbs(@as(f32, 22), knobPos(r, 0, false), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 98), knobPos(r, 1, false), 1e-4);
    const vr: Rect = .{ .x = 0, .y = 0, .w = 18, .h = 100 };
    try std.testing.expect(knobPos(vr, 1, true) < knobPos(vr, 0, true)); // up = more
}

test "D123: held, the knob turns to glass; released, it turns back; nothing held = no glass" {
    const T = union(enum) { none, a: u8, b: u8 };
    var s: State(T) = .{};
    const r: Rect = .{ .x = 1, .y = 2, .w = 80, .h = 16 };
    var k = s.step(.{ .a = 1 }, r, 0, false);
    try std.testing.expect(k.glass == 1 and k.grow == 1 and k.rect.w == 80);
    k = s.step(.none, null, 0, false);
    try std.testing.expect(k.glass == 0);
    // animated: grows over frames, and the release fades rather than snapping
    _ = s.step(.{ .b = 2 }, r, 0, true);
    for (0..30) |_| k = s.step(.{ .b = 2 }, null, 1.0 / 120.0, true);
    try std.testing.expect(k.glass > 0.95);
    k = s.step(.none, null, 1.0 / 120.0, true);
    try std.testing.expect(k.glass > 0.3 and k.glass < 1);
}

test "D123: a slider draws plain instances at rest and one glass instance when its rect is held" {
    var t: tk.Tokens = .{};
    t.look.skin = .die;
    var buf: [64]draw.Instance = undefined;
    var e: draw.Emitter = .{ .out = &buf, .s = 2 };
    const r: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 16 };
    const full: Rect = .{ .w = 200, .h = 200 };
    slider(&e, &t, r, 0.5, .{}, full);
    for (buf[0..e.n]) |in| try std.testing.expect(draw.kindOf(in.kind) != .glass);
    e.n = 0;
    e.glass_knob = .{ .rect = r, .grow = 1, .glass = 1 };
    slider(&e, &t, r, 0.5, .{}, full);
    var n: usize = 0;
    for (buf[0..e.n]) |in| n += @intFromBool(draw.kindOf(in.kind) == .glass);
    try std.testing.expectEqual(@as(usize, 1), n);
}
