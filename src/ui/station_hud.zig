//! D195 the station in a HUD look (skin `.hud`, docs/ux/hud-look-study.md). Same places, same
//! targets, same parameters as in every other look; only how surfaces, knobs, cables and the pad
//! are drawn. Every extra carries information:
//!   a cut corner   = a surface you can work on
//!   brackets       = the section, module or display under the pointer
//!   the title rule = what the section is doing now
//!   square cables  = one trunk per direction, so crossings can be followed
//! Motion is two short moves (brackets closing in, one line passing when the view changes) and is
//! off with Layouts ▸ Motion, with the system's Reduce Motion, and without a clock (tests, MCP
//! screenshots).
const std = @import("std");
const tk = @import("tokens.zig");
const lk = @import("look.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const vw = @import("view.zig");
const anim = @import("anim.zig");
const Rect = draw.Rect;
const Rgba = tk.Rgba;

pub const settle_s: f32 = 0.12;
pub const sweep_s: f32 = 0.18;

pub fn on(t: *const tk.Tokens) bool {
    return t.look.skin == .hud;
}

/// Per place (0 area, 1 rack): what the brackets sit on, and when the view last changed.
pub const State = struct {
    focus: [2]u32 = @splat(0),
    since: [2]f32 = @splat(-1),
    view: [2]u32 = @splat(0),
    changed: [2]f32 = @splat(-1),
};

pub const Surface = enum { panel, chip, well, over };

/// A filled surface: plain and rounded, or the look's cut shape in a HUD look.
pub fn box(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, col: Rgba, radius: f32, what: Surface, clip: Rect) void {
    if (!on(t)) return e.rect(r, col, radius, clip);
    prim.shape(e, r, col, styleOf(t, r, what), clip);
}
/// The same shape as an outline.
pub fn line(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, col: Rgba, w: f32, what: Surface, clip: Rect) void {
    var s = styleOf(t, r, what);
    s.material = .flat;
    s.stroke = w;
    prim.shape(e, r, col, s, clip);
}
fn styleOf(t: *const tk.Tokens, r: Rect, what: Surface) prim.ShapeStyle {
    var s = t.look.shapeOf(switch (what) {
        .panel => .device,
        .chip => .chip,
        .well => .display,
        .over => .overlay,
    }).style();
    const lim = @min(r.w, r.h) * 0.4;
    for (&s.size) |*z| z.* = @min(z.*, lim);
    return s;
}

/// 0..1 of a move that began at `from` (1 = done; always 1 when nothing may move).
fn progress(v: *const vw.View, from: f32, len: f32) f32 {
    if (from < 0 or !v.anim.springs(v.tok.look.aero.motion)) return 1;
    const u = std.math.clamp((v.anim.t - from) / len, 0, 1);
    return 1 - (1 - u) * (1 - u);
}

/// Brackets around the thing under the pointer; they close in on it when it changes.
pub fn focus(v: *vw.View, e: *draw.Emitter, t: *const tk.Tokens, host: u8, id: u32, r: Rect, clip: Rect) void {
    if (!on(t) or v.drag != .none or !r.intersect(clip).contains(v.pointer[0], v.pointer[1])) return;
    const s = &v.station.hud;
    if (s.focus[host] != id) {
        s.focus[host] = id;
        s.since[host] = v.anim.t;
    }
    const u = progress(v, s.since[host], settle_s);
    prim.brackets(e, r.inset(-1 - 5 * (1 - u)), 10, 2, tk.withAlpha(t.text_primary, @intFromFloat(90 + 165 * u)), clip);
}

/// One line passing down the panel when the design, the scene or the sound changed.
pub fn sweep(v: *vw.View, e: *draw.Emitter, t: *const tk.Tokens, host: u8, view: u32, r: Rect, clip: Rect) void {
    if (!on(t)) return;
    const s = &v.station.hud;
    if (s.view[host] != view) {
        if (s.view[host] != 0) s.changed[host] = v.anim.t;
        s.view[host] = view;
    }
    const u = progress(v, s.changed[host], sweep_s);
    if (u >= 1) return;
    e.rect(.{ .x = r.x, .y = r.y + r.h * u, .w = r.w, .h = 2 }, tk.withAlpha(t.accent, @intFromFloat(200 * (1 - u))), 0, clip);
}

/// The thin edge of a section, so it stands off a ground nearly as dark.
pub fn edge(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, clip: Rect) void {
    if (on(t)) line(e, t, r, t.line_grid_bar, 1, .panel, clip);
}

/// The rule under a title; `now` 0..1 fills it (null: nothing to measure, a plain rule).
pub fn rule(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, y: f32, now: ?f32, col: Rgba, clip: Rect) void {
    if (!on(t)) return;
    e.rect(.{ .x = r.x + 8, .y = y, .w = r.w - 16, .h = 1 }, t.look.device_line, 0, clip);
    if (now) |n| e.rect(.{ .x = r.x + 8, .y = y - 0.5, .w = (r.w - 16) * std.math.clamp(n, 0, 1), .h = 2 }, col, 0, clip);
}

/// A run of straight pieces whose corners are cut at 45 degrees.
pub fn path(e: *draw.Emitter, pts: []const [2]f32, w: f32, col: Rgba, clip: Rect) void {
    var at = pts[0];
    for (1..pts.len) |i| {
        const p = pts[i];
        if (i + 1 == pts.len) return e.segment(at[0], at[1], p[0], p[1], w, col, clip);
        const n = pts[i + 1];
        const la = @abs(p[0] - pts[i - 1][0]) + @abs(p[1] - pts[i - 1][1]);
        const lb = @abs(n[0] - p[0]) + @abs(n[1] - p[1]);
        const k = @min(8, @min(la, lb) / 2);
        const a = toward(p, pts[i - 1], k);
        const b = toward(p, n, k);
        e.segment(at[0], at[1], a[0], a[1], w, col, clip);
        e.segment(a[0], a[1], b[0], b[1], w, col, clip);
        at = b;
    }
}
fn toward(p: [2]f32, q: [2]f32, k: f32) [2]f32 {
    const d = @abs(q[0] - p[0]) + @abs(q[1] - p[1]);
    if (d < 1e-3) return p;
    return .{ p[0] + (q[0] - p[0]) / d * k, p[1] + (q[1] - p[1]) / d * k };
}

/// The pad's sight: a ring with four ticks, a scale on both axes and the two numbers beside it.
pub fn sight(e: *draw.Emitter, t: *const tk.Tokens, q: Rect, x: f32, y: f32, u: [2]f32, clip: Rect) void {
    const c = clip.intersect(q);
    for (0..21) |k| {
        const n = @as(f32, @floatFromInt(k)) / 20;
        const l: f32 = if (k % 5 == 0) 7 else 4;
        e.rect(.{ .x = q.x + (q.w - 1) * n, .y = q.y + q.h - l, .w = 1, .h = l }, t.text_dim, 0, c);
        e.rect(.{ .x = q.x, .y = q.y + (q.h - 1) * n, .w = l, .h = 1 }, t.text_dim, 0, c);
    }
    const r: f32 = 13;
    prim.arc(e, x, y, r, 0, 2 * std.math.pi, t.accent, .{ .thickness = 2 }, c);
    for ([_][2]f32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |d|
        e.segment(x + d[0] * (r - 3), y + d[1] * (r - 3), x + d[0] * (r + 6), y + d[1] * (r + 6), 2, t.accent, c);
    e.rect(.{ .x = x - 2, .y = y - 2, .w = 4, .h = 4 }, t.text_primary, 0, c);
    var b: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "X {d:.0}   Y {d:.0}", .{ u[0] * 100, u[1] * 100 }) catch return;
    const w = e.measure(.xs_medium, s) + 12;
    // on the side with room, off the corner labels
    const p: Rect = .{ .x = if (x + 24 + w < q.x + q.w) x + 24 else x - 24 - w, .y = std.math.clamp(y - 9, q.y + 18, q.y + @max(18, q.h - 38)), .w = w, .h = 18 };
    box(e, t, p, t.surface_raised, 3, .chip, c);
    e.text(.xs_medium, s, p.x + 6, p.y + 12.5, t.text_primary, c);
}

test "path keeps its ends and stays inside its corners" {
    const p = toward(.{ 10, 10 }, .{ 10, 50 }, 8);
    try std.testing.expectEqual([2]f32{ 10, 18 }, p);
    try std.testing.expectEqual([2]f32{ 5, 5 }, toward(.{ 5, 5 }, .{ 5, 5 }, 8));
}
