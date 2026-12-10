//! R22 Liquid Glass components for 3DAW's UI (docs/research/R22-liquid-glass.md): a generic glass
//! shape, a toggle (switch) and a slider whose knob becomes a glass bubble while held — modelled on
//! macOS 26's own controls from frame captures. Pure: they append `draw.Instance`s (Kind.glass for
//! the glass, rects for tracks); the renderer refracts whatever was drawn before the first glass.
//! Geometry is in points; `scale` converts to the physical px of the draw list.
const std = @import("std");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
pub const lut = @import("glass_lut.zig");

/// Critically damped spring (ζ = 1), the motion R22 measured on every control transition:
/// x'' = −2ω·x' − ω²·(x − target). Closed-form step, stable for any dt.
pub const Spring = struct {
    x: f32,
    v: f32 = 0,
    omega: f32,

    pub fn init(x: f32, omega: f32) Spring {
        return .{ .x = x, .omega = omega };
    }
    pub fn step(s: *Spring, target: f32, dt: f32) void {
        const w = s.omega;
        const y0 = s.x - target;
        const e = @exp(-w * dt);
        const c2 = s.v + w * y0;
        s.x = target + (y0 + c2 * dt) * e;
        s.v = (c2 - w * (y0 + c2 * dt)) * e;
    }
    pub fn settled(s: Spring, target: f32) bool {
        return @abs(s.x - target) < 1e-3 and @abs(s.v) < 1e-2;
    }
};

/// Measured spring rates (rad/s), R22 §Animation: 50 % / 90 % times of the captured transitions.
pub const rates = struct {
    pub const press_grow: f32 = 44; // knob 20 → 25 pt: 50 % at 38 ms, 90 % at 88 ms
    pub const to_glass: f32 = 100; // white → clear glass: ~50 ms
    pub const release_shrink: f32 = 26; // 25 → 20 pt: 50 % at ~65 ms
    pub const to_white: f32 = 19; // glass → white: 50 % at ~90 ms
    pub const toggle_slide: f32 = 19.5; // thumb travel: 90 % in ~200 ms
    pub const toggle_track: f32 = 30; // track grey → accent: ~120 ms
};

pub const Shape = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    radius: f32,
    profile: lut.Profile = .clear,
    /// 0 = an opaque white knob, 1 = full glass (the controls morph between them)
    morph: f32 = 1,
    tint: u32 = 0, // RGBA, alpha = how much
    shadow: bool = false,
    clip: [4]f32 = .{ 0, 0, 1e9, 1e9 },
    /// The knob at morph 0 is white letting n/255 of the backdrop through (0 = opaque white;
    /// the dark-appearance "off" knob: 34, 221 over black, white over white).
    knob_grey: u8 = 0,
    /// How far the opaque knob leans to the tint's colour (0…255; dark "on" knob: ~38 = 15 %).
    knob_tint: u8 = 0,
    /// D109 switch knobs: a lit rim (upper edge bright, lower edge shaded) and a colour fringe at
    /// the edge, 0…255 (kind bits 8–15 / 16–23). 0 = the measured model only.
    rim: u8 = 0,
    fringe: u8 = 0,
};

/// One glass shape (Kind.glass). The quad is padded for the shadow.
pub fn shape(list: *std.ArrayList(draw.Instance), gpa: std.mem.Allocator, s: Shape, scale: f32) !void {
    try list.append(gpa, shapeInstance(s, scale));
}

/// `extra` packs profile (bits 0–3), shadow (4), knob grey (8–15) and knob tint (16–23).
pub fn shapeInstance(s: Shape, scale: f32) draw.Instance {
    const m: f32 = if (s.shadow) 16 else 1;
    const bits: u32 = @intFromEnum(s.profile) | (@as(u32, @intFromBool(s.shadow)) << 4) | (@as(u32, s.knob_grey) << 8) | (@as(u32, s.knob_tint) << 16);
    return .{
        .rect = .{ (s.x - m) * scale, (s.y - m) * scale, (s.w + 2 * m) * scale, (s.h + 2 * m) * scale },
        .uv = .{ s.w / 2 * scale, s.h / 2 * scale, scale, s.morph },
        .clip = s.clip,
        .color = s.tint,
        .kind = @intFromEnum(draw.Kind.glass) | (@as(u32, s.rim) << 8) | (@as(u32, s.fringe) << 16),
        .radius = @min(s.radius, @min(s.w, s.h) / 2) * scale,
        .extra = @floatFromInt(bits),
    };
}

fn rectInstance(x: f32, y: f32, w: f32, h: f32, r: f32, color: u32, scale: f32, clip: [4]f32) draw.Instance {
    return .{ .rect = .{ x * scale, y * scale, w * scale, h * scale }, .uv = .{ 0, 0, 0, 0 }, .clip = clip, .color = color, .kind = 0, .radius = r * scale };
}

fn rect(list: *std.ArrayList(draw.Instance), gpa: std.mem.Allocator, x: f32, y: f32, w: f32, h: f32, r: f32, color: u32, scale: f32) !void {
    try list.append(gpa, rectInstance(x, y, w, h, r, color, scale, .{ 0, 0, 1e9, 1e9 }));
}

fn mixRgba(a: u32, b: u32, t: f32) u32 {
    var o: u32 = 0;
    for (0..4) |k| {
        const sh: u5 = @intCast(k * 8);
        const ca: f32 = @floatFromInt((a >> sh) & 255);
        const cb: f32 = @floatFromInt((b >> sh) & 255);
        o |= @as(u32, @intFromFloat(@round(ca + (cb - ca) * std.math.clamp(t, 0, 1)))) << sh;
    }
    return o;
}

/// macOS 26 switch: a white knob on a grey track; pressed, the knob grows and turns to glass,
/// slides, the track fades to the accent, and the knob turns white again (R22 §Toggle).
pub const Toggle = struct {
    on: bool = false,
    pressed: bool = false,
    pos: Spring = Spring.init(0, rates.toggle_slide),
    track: Spring = Spring.init(0, rates.toggle_track),
    grow: Spring = Spring.init(0, rates.press_grow),
    glass: Spring = Spring.init(0, rates.to_glass),

    pub const w: f32 = 64;
    pub const h: f32 = 28;
    pub const knob_w: f32 = 38;
    pub const knob_h: f32 = 24;

    pub fn press(t: *Toggle) void {
        t.pressed = true;
    }
    /// Release flips the switch (a click); the knob keeps its glass until it has slid.
    pub fn release(t: *Toggle) void {
        t.pressed = false;
        t.on = !t.on;
    }
    pub fn update(t: *Toggle, dt: f32) void {
        const target: f32 = if (t.on) 1 else 0;
        t.pos.step(target, dt);
        t.track.step(target, dt);
        const moving = @abs(t.pos.x - target) > 0.04;
        t.grow.omega = if (t.pressed or moving) rates.press_grow else rates.release_shrink;
        t.grow.step(if (t.pressed or moving) 1 else 0, dt);
        t.glass.omega = if (t.pressed or moving) rates.to_glass else rates.to_white;
        t.glass.step(if (t.pressed or moving) 1 else 0, dt);
    }
    /// The switch as two instances: the track (rect) and the knob (glass), top-left at x, y (pt).
    /// The switch's instances: the track, then the knob. At rest (no glass) the knob is plain
    /// instances (a soft shadow and a pill), so resting switches cost no glass pass (D123 bench).
    pub const Parts = struct {
        items: [4]draw.Instance = undefined,
        n: usize = 0,
        pub fn slice(p: *const Parts) []const draw.Instance {
            return p.items[0..p.n];
        }
        fn add(p: *Parts, in: draw.Instance) void {
            p.items[p.n] = in;
            p.n += 1;
        }
    };
    pub fn instances(t: *const Toggle, x: f32, y: f32, st: ToggleStyle, scale: f32) Parts {
        const z = st.size;
        const tw = w * z;
        const th = h * z;
        const off_track = if (st.dark) tk.rgba(255, 255, 255, 26) else tk.rgba(0, 0, 0, 26);
        const track = rectInstance(x, y, tw, th, th / 2, mixRgba(off_track, st.accent | 0xff000000, t.track.x), scale, st.clip);
        const g = 1 + 0.2 * t.grow.x; // the knob grows ~20 % while held / moving (macOS)
        const gh = 1 + st.grow * t.grow.x; // the app's switches grow taller: past the track
        const kw = knob_w * z * g;
        const kh = knob_h * z * gh;
        const travel = tw - knob_w * z - 4 * z;
        const cx = x + 2 * z + knob_w * z / 2 + travel * t.pos.x;
        // knob tint: the tint's colour (accent unless set), alpha = the pressed glass's tint
        const tint = if (st.tint != 0) st.tint else st.accent & 0x00ffffff;
        var out: Parts = .{};
        out.add(track);
        if (t.glass.x < 0.002) {
            // at rest: the opaque knob the glass morphs from (white; dark: 87 % white off, white
            // leaning 15 % to the accent on), with the soft shadow under it
            const kx = cx - kw / 2;
            const ky = y + th / 2 - kh / 2;
            const kc: u32 = if (!st.dark) tk.rgba(255, 255, 255, 255) else if (t.track.x > 0.5) mixRgba(tk.rgba(255, 255, 255, 255), st.accent | 0xff000000, 0.15 * t.track.x) else tk.rgba(255, 255, 255, @intFromFloat(@round(255 - 34 * (1 - t.track.x))));
            out.add(rectInstance(kx - 1, ky - 0.5, kw + 2, kh + 2.5, kh / 2 + 1, tk.rgba(0, 0, 0, 22), scale, st.clip));
            out.add(rectInstance(kx, ky, kw, kh, kh / 2, kc, scale, st.clip));
            return out;
        }
        const knob = shapeInstance(.{
            .x = cx - kw / 2,
            .y = y + th / 2 - kh / 2,
            .w = kw,
            .h = kh,
            .radius = kh / 2,
            .profile = .knob,
            .morph = t.glass.x,
            .shadow = true,
            .tint = tint,
            .clip = st.clip,
            .knob_grey = if (st.dark) @intFromFloat(@round(34 * (1 - t.track.x))) else 0,
            .knob_tint = if (st.dark) @intFromFloat(@round(38 * t.track.x)) else 0,
            .rim = @intFromFloat(@round(@as(f32, @floatFromInt(st.rim)) * std.math.clamp(t.glass.x, 0, 1))),
            .fringe = @intFromFloat(@round(@as(f32, @floatFromInt(st.fringe)) * std.math.clamp(t.glass.x, 0, 1))),
        }, scale);
        out.add(knob);
        return out;
    }
    pub fn emit(t: *const Toggle, list: *std.ArrayList(draw.Instance), gpa: std.mem.Allocator, x: f32, y: f32, st: ToggleStyle, scale: f32) !void {
        const parts = t.instances(x, y, st, scale);
        for (parts.slice()) |in| try list.append(gpa, in);
    }
    /// Follow a model value instead of press/release (the app's switches: the model flips on
    /// press, so the knob slides while held). `animate` false (headless, motion off) = rest.
    pub fn follow(t: *Toggle, on: bool, pressed: bool, dt: f32, animate: bool) void {
        t.on = on;
        t.pressed = pressed;
        if (!animate) {
            const v: f32 = if (on) 1 else 0;
            const p: f32 = if (pressed) 1 else 0;
            t.pos = Spring.init(v, rates.toggle_slide);
            t.track = Spring.init(v, rates.toggle_track);
            t.grow = Spring.init(p, rates.press_grow);
            t.glass = Spring.init(p, rates.to_glass);
            return;
        }
        t.update(dt);
    }
    /// Being dragged: the knob sits at `pos` (0 off … 1 on) under the pointer, as glass; the track
    /// colour follows the side it is on. Release with `follow` (the springs carry on from here).
    pub fn hold(t: *Toggle, pos: f32, dt: f32, animate: bool) void {
        const p = std.math.clamp(pos, 0, 1);
        t.on = p > 0.5;
        t.pressed = true;
        if (animate) t.update(dt) else {
            const v: f32 = if (t.on) 1 else 0;
            t.track = Spring.init(v, rates.toggle_track);
            t.grow = Spring.init(1, rates.press_grow);
            t.glass = Spring.init(1, rates.to_glass);
        }
        t.pos = Spring.init(p, rates.toggle_slide);
    }
    /// Knob travel (points) of a switch `size` × the macOS one.
    pub fn travelOf(size: f32) f32 {
        return (w - knob_w - 4) * size;
    }
    pub fn busy(t: *const Toggle) bool {
        const v: f32 = if (t.on) 1 else 0;
        return !t.pos.settled(v) or !t.track.settled(v) or t.grow.x > 1e-3 or t.glass.x > 1e-3;
    }
};

/// How a switch is coloured (D109: Aero in its accent, 3die tinted yellow).
pub const ToggleStyle = struct {
    /// The "on" track colour.
    accent: u32,
    /// Dark appearance: translucent-white off track, grey knob, accent-tinted "on" knob
    /// (measured on macOS 26's own switch, light and dark, docs/tests/liquid-glass).
    dark: bool = false,
    /// The pressed (glass) knob's tint, alpha = how much; 0 = clear glass.
    tint: u32 = 0,
    /// × the macOS large switch (64 × 28 pt).
    size: f32 = 1,
    /// Extra knob height while held (macOS: 0.2, the knob stays inside the track).
    grow: f32 = 0.2,
    /// Lit rim and edge fringe of the held knob (Shape.rim / Shape.fringe at full glass).
    rim: u8 = 0,
    fringe: u8 = 0,
    clip: [4]f32 = .{ 0, 0, 1e9, 1e9 },
};

/// macOS 26 slider: track, accent fill, a white knob that becomes a glass bubble while held
/// (the magnifier "eye"), 24×20 pt at rest, ×1.25 when pressed (R22 §Slider).
pub const Slider = struct {
    value: f32 = 0.5,
    pressed: bool = false,
    grow: Spring = Spring.init(0, rates.press_grow),
    glass: Spring = Spring.init(0, rates.to_glass),

    pub const track_h: f32 = 4;
    pub const knob_w: f32 = 24;
    pub const knob_h: f32 = 20;

    pub fn update(s: *Slider, dt: f32) void {
        s.grow.omega = if (s.pressed) rates.press_grow else rates.release_shrink;
        s.grow.step(if (s.pressed) 1 else 0, dt);
        s.glass.omega = if (s.pressed) rates.to_glass else rates.to_white;
        s.glass.step(if (s.pressed) 1 else 0, dt);
    }
    /// The knob's centre x for a track at x…x+w (points).
    pub fn knobX(s: *const Slider, x: f32, w: f32) f32 {
        return x + knob_w / 2 + (w - knob_w) * std.math.clamp(s.value, 0, 1);
    }
    pub fn emit(s: *const Slider, list: *std.ArrayList(draw.Instance), gpa: std.mem.Allocator, x: f32, y: f32, w: f32, accent: u32, scale: f32) !void {
        const cy = y;
        const kx = s.knobX(x, w);
        try rect(list, gpa, x, cy - track_h / 2, w, track_h, track_h / 2, tk.rgba(0xe3, 0xe3, 0xe3, 255), scale);
        try rect(list, gpa, x, cy - track_h / 2, kx - x, track_h, track_h / 2, accent, scale);
        const g = 1 + 0.25 * s.grow.x;
        const kw = knob_w * g;
        const kh = knob_h * g;
        try shape(list, gpa, .{ .x = kx - kw / 2, .y = cy - kh / 2, .w = kw, .h = kh, .radius = kh / 2, .profile = .bubble, .morph = s.glass.x, .shadow = true }, scale);
    }
};

test "spring: critically damped, measured press timing" {
    var s = Spring.init(0, rates.press_grow);
    var t: f32 = 0;
    var t50: f32 = 0;
    var t90: f32 = 0;
    while (t < 0.3) : (t += 0.001) {
        s.step(1, 0.001);
        if (t50 == 0 and s.x >= 0.5) t50 = t;
        if (t90 == 0 and s.x >= 0.9) t90 = t;
        try std.testing.expect(s.x <= 1.0001); // no overshoot
    }
    // R22: 50 % at 38 ms, 90 % at 88 ms
    try std.testing.expect(@abs(t50 - 0.038) < 0.004);
    try std.testing.expect(@abs(t90 - 0.088) < 0.006);
}

test "toggle: a click slides the knob and returns it to white" {
    var tg: Toggle = .{};
    tg.press();
    for (0..5) |_| tg.update(1.0 / 120.0);
    try std.testing.expect(tg.glass.x > 0.5); // pressed: glass
    tg.release();
    for (0..120) |_| tg.update(1.0 / 120.0);
    try std.testing.expect(tg.on and tg.pos.x > 0.99 and tg.glass.x < 0.05);
    var list: std.ArrayList(draw.Instance) = .empty;
    defer list.deinit(std.testing.allocator);
    try tg.emit(&list, std.testing.allocator, 10, 10, .{ .accent = tk.rgba(0, 122, 255, 255) }, 2);
    try std.testing.expect(draw.kindOf(list.items[list.items.len - 1].kind) != .glass); // at rest: plain
}
