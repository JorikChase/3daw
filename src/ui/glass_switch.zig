//! D109: the R22 Liquid Glass switch (`glass.Toggle`) in the **Aero** look (Alien Studio themes)
//! and the **3die** look, where it is yellow (3die's own yellow; the held glass leans 8 % to it).
//! Every other look keeps its key/chip toggle.
//!
//! The box keeps its id, role, name, states, size and hit rect, so the MCP tree and layout are
//! those of `wg.button`. Input differs in these looks only: a press commits nothing, the knob
//! follows the pointer as glass (`Drag`), and release decides (click flips, drag ends at the nearer
//! end, a flick goes its way); elsewhere the toggle still acts on press. Held, the knob rises past
//! the track with a lit rim and an edge fringe so the glass reads on flat colour (report §1b).
//! Springs run on the D65 clock: headless views (t = 0) and Motion Off draw the switch at rest.
const std = @import("std");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
const skin = @import("skin.zig");
const glass = @import("glass.zig");
const wg = @import("layout/widgets.zig");

const Rect = draw.Rect;

/// The look draws on/off toggles as glass switches (D109).
pub fn enabled(t: *const tk.Tokens) bool {
    return t.look.aeroOn() or t.look.isDie();
}

/// A dark look (the switch's dark-appearance colours): the panel colour's luma < 0.5.
pub fn dark(t: *const tk.Tokens) bool {
    const c = t.surface_panel;
    const r: f32 = @floatFromInt(c & 255);
    const g: f32 = @floatFromInt((c >> 8) & 255);
    const b: f32 = @floatFromInt((c >> 16) & 255);
    return 0.2126 * r + 0.7152 * g + 0.0722 * b < 128;
}

/// D109: the 3die switch is yellow in every 3die variant (3die's own yellow; the Paper and Mono
/// variants' accents are black or grey).
pub const die_yellow = tk.rgba(0xf2, 0xee, 0x3a, 255);

pub fn style(t: *const tk.Tokens, size: f32) glass.ToggleStyle {
    const die = t.look.isDie();
    const accent = if (die) die_yellow else t.accent | 0xff000000;
    return .{
        .accent = accent,
        .dark = dark(t),
        // 3die: the held glass leans a little yellow (8 %); Aero: clear glass
        .tint = if (die) (accent & 0x00ffffff) | (@as(u32, 20) << 24) else 0,
        .size = size,
        // held / dragged, the knob rises past the 16-pt track, so the track's edges run through the
        // lens and bend; a lit rim and an edge fringe make the glass read on flat colour
        .grow = 0.6,
        .rim = 230,
        .fringe = 150,
    };
}

/// One animated switch per control id (a handful are on screen at once).
pub const Cache = struct {
    pub const n = 16;
    keys: [n]u64 = @splat(0),
    stamp: [n]u32 = @splat(0),
    tg: [n]glass.Toggle = @splat(.{}),
    frame: u32 = 0,

    /// The switch for `id`; a new one starts at rest at `on` (no slide on first sight).
    pub fn get(c: *Cache, id: []const u8, on: bool) *glass.Toggle {
        const key = std.hash.Wyhash.hash(0x109, id) | 1;
        var oldest: usize = 0;
        for (c.keys, 0..) |k, i| {
            if (k == key) {
                c.stamp[i] = c.frame;
                return &c.tg[i];
            }
            // an empty slot first, else the one drawn longest ago
            const better = if (c.keys[oldest] == 0) false else (k == 0 or c.stamp[i] < c.stamp[oldest]);
            if (better) oldest = i;
        }
        c.keys[oldest] = key;
        c.stamp[oldest] = c.frame;
        c.tg[oldest] = .{};
        c.tg[oldest].follow(on, false, 0, false);
        return &c.tg[oldest];
    }
    /// Any switch still moving (the host keeps drawing frames).
    pub fn busy(c: *const Cache) bool {
        for (c.keys, c.tg) |k, *tg| if (k != 0 and tg.busy()) return true;
        return false;
    }
};

pub const Ctx = struct { t: *const tk.Tokens, tg: glass.Toggle, label: []const u8 };

/// Fits the switch in the box (×64:28, centred) and draws it; the label goes on the free side of
/// the track when it fits there (otherwise the dwell tooltip names it, D96).
pub fn drawSwitch(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Ctx = @ptrCast(@alignCast(ctx));
    const z = @min(r.h / glass.Toggle.h, r.w / glass.Toggle.w);
    const sw = glass.Toggle.w * z;
    const sh = glass.Toggle.h * z;
    const x = r.x + (r.w - sw) / 2;
    const y = r.y + (r.h - sh) / 2;
    var st = style(c.t, z);
    st.clip = e.px(clip);
    const parts = c.tg.instances(x, y, st, e.s);
    for (parts.slice()) |in| e.push(in);
    if (c.label.len == 0) return;
    const free = sw - (glass.Toggle.knob_w + 4) * z;
    const lw = e.measure(.micro, c.label);
    if (lw > free - 2) return;
    const on = c.tg.pos.x > 0.5;
    const lx = if (on) x + 2 * z + (free - lw) / 2 else x + sw - 2 * z - free + (free - lw) / 2;
    const col = if (on) skin.onColor(st.accent) else c.t.text_secondary;
    e.text(.micro, c.label, lx, y + sh / 2 + 3, tk.withAlpha(col, @intFromFloat(255 * @abs(c.tg.pos.x - 0.5) * 2)), clip);
}

/// A toggle button (`wg.button` with role "toggle"): a glass switch in the Aero and 3die looks
/// (D109), the look's own key or chip elsewhere. `v` is the View (cache, clock, pressed target).
pub fn button(v: anytype, k: anytype, t: *const tk.Tokens, o: anytype, label: []const u8, on: bool, on_color: tk.Rgba) void {
    if (!enabled(t) or o.id == null) return wg.button(k, t, o, label, on, on_color);
    const tg = v.gsw.get(o.id.?, on);
    const animate = v.anim.springs(true);
    const dragged: ?f32 = switch (v.drag) {
        .gswitch => |d| if (o.tag != null and std.meta.eql(d.target, o.tag.?)) d.pos else null,
        else => null,
    };
    if (dragged) |pos| tg.hold(pos, v.anim.dt, animate) else {
        const pressed = if (o.tag) |tag| std.meta.eql(v.pressed, tag) else false;
        tg.follow(on, pressed, v.anim.dt, animate);
    }
    var opts = o;
    opts.custom = drawSwitch;
    opts.custom_ctx = k.keep(Ctx, .{ .t = t, .tg = tg.*, .label = label });
    k.box(opts);
    k.end();
}

/// A press on a glass switch (D109): nothing changes until release. The knob follows the pointer
/// (`move`); `release` decides: a click (no drag) flips, a drag ends at the nearer end, a flick
/// (≥ 250 pt/s) goes the way it was thrown.
pub fn Drag(comptime Target: type) type {
    return struct {
        target: Target,
        on0: bool,
        x0: f32,
        /// knob travel, points
        travel: f32,
        pos: f32,
        moved: bool = false,
        lx: f32,
        lt: f32,
        vel: f32 = 0,

        const Self = @This();
        pub fn start(target: Target, on: bool, x: f32, box: Rect, t_now: f32) Self {
            const z = @min(box.h / glass.Toggle.h, box.w / glass.Toggle.w);
            return .{ .target = target, .on0 = on, .x0 = x, .travel = @max(1, glass.Toggle.travelOf(z)), .pos = if (on) 1 else 0, .lx = x, .lt = t_now };
        }
        pub fn move(d: *Self, x: f32, t_now: f32) void {
            if (@abs(x - d.x0) > 3) d.moved = true;
            const p0: f32 = if (d.on0) 1 else 0;
            d.pos = std.math.clamp(p0 + (x - d.x0) / d.travel, 0, 1);
            const dt = t_now - d.lt;
            if (dt > 0.004) {
                d.vel = (x - d.lx) / dt;
                d.lx = x;
                d.lt = t_now;
            }
        }
        /// The value to commit on release.
        pub fn release(d: *const Self) bool {
            if (!d.moved) return !d.on0;
            if (@abs(d.vel) >= 250) return d.vel > 0;
            return d.pos > 0.5;
        }
    };
}

test "D109: switches only in the Aero and 3die looks; dark follows the panel" {
    var t: tk.Tokens = .{};
    try std.testing.expect(!enabled(&t));
    t.look.skin = .die;
    try std.testing.expect(enabled(&t));
    t.surface_panel = tk.rgba(10, 10, 10, 255);
    try std.testing.expect(dark(&t));
    t.accent = tk.rgba(0x11, 0x11, 0x11, 255); // 3die Paper: a black accent, the switch stays yellow
    const st = style(&t, 0.5);
    try std.testing.expect(st.accent == die_yellow and st.tint >> 24 > 0 and st.tint & 0xffffff == die_yellow & 0xffffff);
    t.surface_panel = tk.rgba(240, 240, 240, 255);
    try std.testing.expect(!dark(&t));
}

test "D109: a cached switch starts at rest and slides when the model flips" {
    var c: Cache = .{};
    const a = c.get("clip_bar.warp", true);
    try std.testing.expect(a.pos.x == 1 and !a.busy());
    a.follow(false, true, 1.0 / 120.0, true);
    try std.testing.expect(a.busy());
    for (0..240) |_| a.follow(false, false, 1.0 / 120.0, true);
    try std.testing.expect(a.pos.x < 0.01 and !a.busy());
    try std.testing.expect(c.get("clip_bar.warp", false) == a);
}

test "D109: switch drag — click flips, drag ends at the nearer end, a flick wins" {
    const D = Drag(u8);
    const box: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 16 };
    var d = D.start(1, false, 10, box, 0);
    try std.testing.expect(d.release() == true); // a click
    d.move(14, 0.1); // 4 pt right, slow
    try std.testing.expect(d.moved and d.pos > 0.2 and d.pos < 0.5);
    d.vel = 0;
    try std.testing.expect(d.release() == false); // nearer to off
    d.move(30, 0.2);
    try std.testing.expect(d.pos == 1);
    d.vel = 0;
    try std.testing.expect(d.release() == true);
    var f = D.start(1, true, 30, box, 0);
    f.move(26, 0.01); // 4 pt left in 10 ms: a flick
    try std.testing.expect(f.pos > 0.5 and f.release() == false);
}

test "D109: a held knob grows past the track and carries the rim" {
    var tg: glass.Toggle = .{};
    tg.hold(0.5, 0, false);
    const st = glass.ToggleStyle{ .accent = 0xff3aeef2, .size = 16.0 / 28.0, .grow = 0.6, .rim = 230, .fringe = 150 };
    const parts = tg.instances(0, 0, st, 2);
    const two = parts.slice();
    const knob_h = two[1].uv[1] * 2 / 2; // half height × 2, in pt (scale 2)
    try std.testing.expect(knob_h > 16); // taller than the 16-pt track
    try std.testing.expectEqual(@as(u32, 230), (two[1].kind >> 8) & 255);
    try std.testing.expectEqual(draw.Kind.glass, draw.kindOf(two[1].kind));
    // at rest the knob is plain instances: no glass pass for a resting switch
    var rest: glass.Toggle = .{};
    rest.follow(true, false, 0, false);
    const rp = rest.instances(0, 0, st, 2);
    for (rp.slice()) |in| try std.testing.expect(draw.kindOf(in.kind) != .glass);
}
