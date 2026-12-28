//! D194/D195 the Synth Station's panel: sections (oscillators, filters, envelopes, LFOs, voice, effects,
//! modulation, macros, output) over the device's parameters, in 3DAW's own kit and the app's theme.
//!
//! - One drawing for two places: the Synth Station area (full panel) and the device rack (`rackLeaf`).
//!   Given room, every section shows at once; a low panel shows as many as fit, the rest one tab away.
//!   Any section can take the whole panel (its "expand" chip) and then shows every parameter it has.
//! - Value controls are the app's ordinary `.fx_param` targets: drag, wheel, double-click = default,
//!   Cmd-click = automation lane, 3DAW modulators, MCP tree. The panel adds what the generic control
//!   cannot know: choices that depend on a type, the engine's own cables, displays.
//! - Cables: drag a source chip onto a control, or click the chip (armed) and drag the dot of any
//!   control it can move. The ring around a knob is the depth, the bright dot the value right now.
//! - Three designs over the same parameters (D195, `station_layout.zig`): this page, the patch view
//!   (`station_patch.zig`) and the playing view (`station_play.zig`). Switching changes no parameter.
//! - Edits are `set_fx_param` commands; everything one gesture does shares a key (one undo step).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
pub const hud = @import("station_hud.zig");
const vw = @import("view.zig");
const values = @import("values_ui.zig");
const states = @import("states_ui.zig");
pub const lay = @import("station_layout.zig");
const curve_ui = @import("station_curve.zig");
pub const patch = @import("station_patch.zig");
const playing = @import("station_play.zig");

const View = vw.View;
const Rect = draw.Rect;
const Id = core.Id;
const S = core.station;
const s_ = S.s;
const F = core.fx;
pub const Params = [F.max_params]f32;

pub const Section = enum(u8) { osc, filter, env, lfo, voice, effects, mod, macro, out };
const section_names = [_][]const u8{ "Oscillators", "Filters", "Envelopes", "LFOs", "Voice", "Effects", "Modulation", "Macros", "Output" };
const n_sections = section_names.len;

/// What a click or drag on `.station` means: kind << 16 | index.
pub const Hit = enum(u16) { pick, choose, toggle, sect, big, scene, osc, flt, env, lfo, slot, src, dot, cable, cable_del, preset, preset_prev, preset_next, preset_cat, preset_row, key, close, flt_xy, env_pt, design, arrs, arr_row, arr_save, arr_ren, arr_del, arr_reset, divide, grab, canvas, body, mod, mod_del, wire, jack, unroute, add, add_row, add_to, pad, pad_axis, curve, curve_pt, curve_tool, curve_shape };
pub fn code(h: Hit, i: usize) u32 {
    return (@as(u32, @intFromEnum(h)) << 16) | @as(u32, @intCast(i));
}
pub fn hitOf(c: u32) Hit {
    return @enumFromInt(c >> 16);
}

pub fn kindOf(c: u32) states.Kind {
    return switch (hitOf(c)) {
        // a picture, the backdrop of a list, the keys: nothing lights up under the pointer
        .close, .flt_xy, .key, .canvas, .body, .pad, .curve => .none,
        .divide => if (c & 0xffff == 6 or c & 0xffff == 7) .resize_ns else .resize_ew,
        .grab, .curve_pt => .grab,
        else => .button,
    };
}

const Rec = struct { param: bool, code: u32, r: Rect, canvas: bool = false };
const Pop = union(enum) { none, choice: u16, presets, arrs, add, shapes: u8 };
pub const Drag = union(enum) {
    none,
    /// A cable being pulled from source `src` (moved = it left the chip).
    wire: struct { src: u8, x0: f32, y0: f32, moved: bool = false },
    /// Depth of cable `slot`.
    depth: struct { slot: u8, x0: f32, y0: f32, v0: f32 },
    flt_xy: Rect,
    env_pt: struct { which: u8, x0: f32, y0: f32, v0: f32, w0: f32 },
    note,
    /// A divider of the page or the patch view.
    divide: struct { i: u8, x0: f32, y0: f32, moved: bool = false },
    /// A section's title, carried onto another section.
    section: struct { sec: u8, x0: f32, y0: f32, moved: bool = false },
    /// The patch view's background.
    pan: struct { x0: f32, y0: f32, p0: [2]f32 },
    /// A module's title: an effect can be carried along the chain.
    module: struct { m: u8, x0: f32, y0: f32, moved: bool = false },
    /// A sound cable being pulled from oscillator output `o`.
    route: struct { o: u8, x0: f32, y0: f32, moved: bool = false },
    pad: Rect,
    /// Steps of LFO `lfo` being drawn: the last one and its value.
    steps: struct { lfo: u8, area: Rect, shape: core.project.Shape, last: u8, y: f32 },
    /// Point `i` of LFO `lfo`'s curve, or the bend of the line that ends there.
    curve: struct { lfo: u8, area: Rect, shape: core.project.Shape, i: u8, bend: bool, x0: f32, y0: f32 },
};

pub const State = struct {
    scene: u8 = 0,
    osc: u8 = 0,
    flt: u8 = 0,
    env: u8 = 0,
    lfo: u8 = 0,
    /// Index into `S.fx_order`.
    slot: u8 = 0,
    /// First section of a low panel.
    first: u8 = 0,
    big: ?Section = null,
    /// Armed source (index into `S.sources`), 0 = none.
    src: u8 = 0,
    pop: Pop = .none,
    /// Where the open list hangs, and in which place (0 = area, 1 = rack).
    pop_at: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    pop_host: u8 = 0,
    cat: u8 = 0,
    dev: Id = core.project.none,
    drag: Drag = .none,
    key: u64 = 0,
    serial: u32 = 0,
    /// One undo step for a round of preset browsing.
    browse_key: u64 = 0,
    held: ?struct { track: Id, key: u8 } = null,
    rec: [2][700]Rec = undefined,
    n_rec: [2]u16 = .{ 0, 0 },
    rec_dev: [2]Id = .{ core.project.none, core.project.none },
    scope: [T.StationLive.scope_len]f32 = @splat(0),
    srcs: [2][T.StationLive.n_src]f32 = @splat(@splat(0)),
    live: bool = false,
    arr: lay.Arr = .{},
    /// The device rack's design (the area's is `arr.design`).
    rack_design: lay.Design = .page,
    saved: [lay.max_saved]lay.Saved = @splat(.{}),
    n_saved: u8 = 0,
    ren: ?struct { i: u8, buf: [lay.max_name]u8 = undefined, len: u8 = 0 } = null,
    /// Where the page's rows are (dividers read it) and the whole panel, per place.
    rows_at: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    full_at: [2]Rect = @splat(.{ .x = 0, .y = 0, .w = 0, .h = 0 }),
    pv: [2]patch.View = @splat(.{}),
    /// What the patch view's editor shows, and where "Add" puts an effect (0 insert, 1 send, 2 global).
    insp: Section = .osc,
    add_to: u8 = 2,
    /// LFOs shown in the patch view although nothing is cabled to them yet (bit per LFO).
    shown: u16 = 0,
    hud: hud.State = .{},
    /// The picked point of the drawn LFO.
    curve_pt: ?u8 = null,

    pub fn designIn(s: *const State, host: u8) lay.Design {
        return if (host == 0) s.arr.designOf() else s.rack_design;
    }
};

// ------------------------------------------------------------------ finding the device

const Found = struct { dev: *const core.Device, track: Id };
fn deviceAt(p: *const core.Project, id: Id) ?Found {
    const loc = p.findDevice(id) orelse return null;
    const d = &p.tracks.items[loc.track].devices.items[loc.device];
    return if (d.kind == .station) .{ .dev = d, .track = p.tracks.items[loc.track].id } else null;
}
/// The station the area edits: the selected device, else the first on the selected track, else the
/// first in the project.
pub fn stationOf(v: *const View, p: *const core.Project) ?Found {
    if (v.sel_device) |d| if (deviceAt(p, d)) |f| return f;
    if (v.sel_track) |tid| if (p.trackIndex(tid)) |ti| {
        for (p.tracks.items[ti].devices.items) |*d| if (d.kind == .station) return .{ .dev = d, .track = tid };
    };
    for (p.tracks.items) |*tr| for (tr.devices.items) |*d| if (d.kind == .station) return .{ .dev = d, .track = tr.id };
    return null;
}

// ------------------------------------------------------------------ drawing: the context

pub const Ctx = struct {
    v: *View,
    e: *draw.Emitter,
    t: *const tk.Tokens,
    p: *const Params,
    dev: Id,
    track: Id,
    host: u8,
    /// The whole panel.
    full: Rect,
    clip: Rect,
    ink: tk.Rgba,
    dim: tk.Rgba,
    acc: tk.Rgba,
    mod: tk.Rgba,
    /// Drawing the patch canvas: where each control's cables end.
    spots: ?*patch.Spots = null,
    /// The largest a knob grows, points.
    knob_max: f32 = 44,

    pub fn st(c: *const Ctx) *State {
        return &c.v.station;
    }
    /// A filled surface in the look's shape.
    pub fn box(c: *const Ctx, r: Rect, col: tk.Rgba, radius: f32, what: hud.Surface) void {
        hud.box(c.e, c.t, r, col, radius, what, c.clip);
    }
    pub fn hit(c: *const Ctx, h: Hit, i: usize, r: Rect) void {
        const k = code(h, i);
        c.v.node(.{ .station = .{ .dev = c.dev, .code = k } }, r, c.clip);
        c.rec(false, k, r);
    }
    pub fn param(c: *const Ctx, i: usize, r: Rect) void {
        c.v.node(.{ .fx_param = .{ .dev = c.dev, .param = @intCast(i) } }, r, c.clip);
        c.rec(true, @intCast(i), r);
    }
    pub fn rec(c: *const Ctx, is_param: bool, k: u32, r: Rect) void {
        const s = c.st();
        const q = r.intersect(c.clip);
        if (q.w < 2 or q.h < 2) return;
        if (s.n_rec[c.host] < s.rec[0].len) {
            s.rec[c.host][s.n_rec[c.host]] = .{ .param = is_param, .code = k, .r = q, .canvas = c.spots != null };
            s.n_rec[c.host] += 1;
        }
    }
    pub fn label(c: *const Ctx, s: []const u8, x: f32, base: f32, w: f32, col: tk.Rgba) void {
        vw.textFit(c.e, .micro, s, x, base, col, w, c.clip);
    }
    pub fn centered(c: *const Ctx, s: []const u8, r: Rect, base: f32, col: tk.Rgba) void {
        const w = @min(r.w, c.e.measure(.micro, s));
        vw.textFit(c.e, .micro, s, r.x + (r.w - w) / 2, base, col, r.w + 0.5, c.clip);
    }
    /// A button; `on` fills it with the accent.
    pub fn chip(c: *const Ctx, r: Rect, s: []const u8, on: bool, h: Hit, i: usize) void {
        const bg = if (on) c.acc else c.t.surface_raised;
        c.box(r, bg, c.t.radius_sm, .chip);
        c.centered(s, r.inset(2), r.y + r.h / 2 + 3.5, if (on) onColor(c.t, c.acc) else c.ink);
        c.hit(h, i, r);
    }
};

/// A small filled arrow: down (a list), left or right.
pub fn arrow(c: *const Ctx, cx: f32, cy: f32, dir: enum { down, left, right }, col: tk.Rgba) void {
    for (0..4) |k| {
        const u: f32 = @floatFromInt(k);
        const len = 7 - 2 * u;
        c.e.rect(switch (dir) {
            .down => .{ .x = cx - len / 2, .y = cy - 2 + u, .w = len, .h = 1 },
            .right => .{ .x = cx - 2 + u, .y = cy - len / 2, .w = 1, .h = len },
            .left => .{ .x = cx + 1 - u, .y = cy - len / 2, .w = 1, .h = len },
        }, col, 0, c.clip);
    }
}

/// Text on a filled `bg`: the look's own colour when it can be read there, else black or white
/// (one of those two always reaches 4.5:1).
pub fn onColor(t: *const tk.Tokens, bg: tk.Rgba) tk.Rgba {
    const th = @import("theme.zig");
    if (t.text_on_accent != 0 and th.contrast(t.text_on_accent, bg) >= 4.5) return t.text_on_accent;
    const k = tk.rgba(0, 0, 0, 255);
    const w = tk.rgba(255, 255, 255, 255);
    return if (th.contrast(k, bg) >= th.contrast(w, bg)) k else w;
}

/// Current value 0..1 of parameter `i`.
pub fn normOf(p: *const Params, i: usize) f32 {
    return std.math.clamp(F.toNorm(S.specs[i], p[i]), 0, 1);
}

/// Sum of the engine's cables into `i`: depth, and how far they push right now.
fn cablesInto(c: *const Ctx, i: usize) struct { n: usize, depth: f32, now: f32, armed: ?usize, first: usize } {
    var n: usize = 0;
    var depth: f32 = 0;
    var now: f32 = 0;
    var armed: ?usize = null;
    var first: usize = 0;
    const s = c.st();
    for (0..S.n_routes) |k| {
        const r = S.routeOf(c.p, k) orelse continue;
        if (r.dst != i) continue;
        if (n == 0) first = k;
        n += 1;
        if (s.src != 0 and r.src_i == s.src) armed = k;
        depth += r.depth;
        const sc: usize = if (r.src.scene == 1) 1 else if (S.rows[i].scene == 2) 1 else 0;
        now += r.depth * s.srcs[sc][r.src.id];
    }
    return .{ .n = n, .depth = depth, .now = now, .armed = armed, .first = first };
}

// ------------------------------------------------------------------ controls

const cell_w: f32 = 52;
const cell_h: f32 = 50;

/// The control that suits parameter `i`: a list, a switch or a knob.
pub fn control(c: *const Ctx, r: Rect, i: usize) void {
    if (S.choicesOf(c.p, i).len > 0) return pick(c, .{ .x = r.x + 1, .y = r.y + 14, .w = r.w - 2, .h = 18 }, i, short(c.p, i));
    if (isSwitch(c.p, i)) return toggle(c, .{ .x = r.x + 2, .y = r.y + 14, .w = r.w - 4, .h = 18 }, i, short(c.p, i));
    knob(c, r, i, short(c.p, i));
}
fn isSwitch(p: *const Params, i: usize) bool {
    if (i >= S.n_engine) return S.specs[i].scale == .toggle;
    if (S.dynOf(p, i)) |d| return d.kind == .sw;
    return S.rows[i].kind == .sw or (S.rows[i].kind == .int and S.rows[i].max - S.rows[i].min == 1);
}

/// A name without the part its section says already.
pub fn short(p: *const Params, i: usize) []const u8 {
    var nm = S.nameOf(p, i);
    if (i < S.n_engine and S.rows[i].scene > 0 and S.dynOf(p, i) == null) nm = nm[2..];
    const cut = [_][]const u8{ "Osc 1 ", "Osc 2 ", "Osc 3 ", "Filter 1 ", "Filter 2 ", "Amp Env ", "Filter Env ", "Scene LFO ", "LFO " };
    for (cut) |x| if (std.mem.startsWith(u8, nm, x)) {
        nm = nm[x.len..];
        if (std.mem.endsWith(u8, x, "LFO ") and nm.len > 2) nm = nm[2..];
        break;
    };
    const swap = [_][2][]const u8{ .{ "Resonance", "Reso" }, .{ "Env Amount", "Env" }, .{ "Filter Configuration", "Routing" }, .{ "Keytrack", "Key" }, .{ "Unison Detune", "Detune" }, .{ "Unison Voices", "Unison" }, .{ "Portamento", "Glide" }, .{ "Amplitude", "Amount" }, .{ "Send FX 1 Level", "Send 1" }, .{ "Send FX 2 Level", "Send 2" }, .{ "Send FX 3 Level", "Send 3" }, .{ "Send FX 4 Level", "Send 4" }, .{ "Pre-Filter Gain", "Pre Gain" }, .{ "Velocity Sense", "Velocity" }, .{ "Pitch Bend Up Range", "Bend Up" }, .{ "Pitch Bend Down Range", "Bend Dn" }, .{ "Waveshaper Drive", "Drive" }, .{ "Filter Balance", "Balance" }, .{ "Noise Volume", "Noise" }, .{ "Noise Mute", "Noise On" }, .{ "Ring 1x2 Mute", "Ring 1x2 On" }, .{ "Ring 2x3 Mute", "Ring 2x3 On" }, .{ "Noise Color", "Color" }, .{ "Polyphony Limit", "Voices" }, .{ "Ring 1x2 Volume", "Ring 1x2" }, .{ "Ring 2x3 Volume", "Ring 2x3" }, .{ "Keytrack Root Key", "Root Key" } };
    for (swap) |x| if (std.mem.eql(u8, nm, x[0])) return x[1];
    return nm;
}

pub fn knob(c: *const Ctx, r: Rect, i: usize, name: []const u8) void {
    const e = c.e;
    const m = cablesInto(c, i);
    const d: f32 = std.math.clamp(@min(r.w - 12, r.h - 23), 16, c.knob_max);
    const th: f32 = @max(3, d * 0.07);
    const cx = r.x + r.w / 2;
    const cy = r.y + 12 + d / 2;
    const u = normOf(c.p, i);
    const a0 = prim.dial_a0;
    const span = prim.dial_a1 - prim.dial_a0;
    const lo = S.specs[i].min;
    const zero: f32 = if (lo < 0 and S.specs[i].max > 0 and S.specs[i].scale != .log) F.toNorm(S.specs[i], 0) else if (bipolarUnit(c.p, i)) 0.5 else 0;
    c.centered(name, r, r.y + 9, c.dim);
    // a HUD look: the scale in 20 steps, the value solid over it
    const scale: prim.ArcStyle = if (hud.on(c.t)) .{ .thickness = th, .tick_step = span / 20, .tick_w = 1.5 } else .{ .thickness = th };
    const track = if (hud.on(c.t)) c.t.text_dim else if (c.t.control_well != 0) c.t.control_well else c.t.surface_inset;
    prim.arc(e, cx, cy, d / 2, a0, a0 + span, track, scale, c.clip);
    prim.arc(e, cx, cy, d / 2, a0 + span * @min(u, zero), a0 + span * @max(u, zero), c.acc, .{ .thickness = th }, c.clip);
    const fr = d / 2 - th - 2;
    e.rect(.{ .x = cx - fr, .y = cy - fr, .w = 2 * fr, .h = 2 * fr }, c.t.surface_hover, fr, c.clip);
    const a = a0 + span * u;
    e.segment(cx + @sin(a) * fr * 0.35, cy - @cos(a) * fr * 0.35, cx + @sin(a) * (fr - 1), cy - @cos(a) * (fr - 1), 1.8, c.ink, c.clip);
    if (m.n > 0) {
        const b = std.math.clamp(u + m.depth, 0, 1);
        prim.arc(e, cx, cy, d / 2 + 3.5, a0 + span * @min(u, b), a0 + span * @max(u, b), c.mod, .{ .thickness = 2 }, c.clip);
        if (c.st().live) {
            const n = a0 + span * std.math.clamp(u + m.now, 0, 1);
            e.rect(.{ .x = cx + @sin(n) * (d / 2 + 2.5) - 2, .y = cy - @cos(n) * (d / 2 + 2.5) - 2, .w = 4, .h = 4 }, c.ink, 2, c.clip);
        }
    }
    var b: [48]u8 = undefined;
    c.centered(S.text(c.p, i, c.p[i], &b), r, r.y + 12 + d + 9, c.ink);
    c.param(i, .{ .x = r.x + 1, .y = r.y, .w = r.w - 2, .h = @min(r.h, d + 23) });
    if (c.spots) |sp| sp.add(i, cx + d / 2 + 4.5, r.y + 15.5);
    modDot(c, .{ .x = cx + d / 2 - 1, .y = r.y + 10, .w = 11, .h = 11 }, i, m.n > 0, m.armed != null);
}
fn bipolarUnit(p: *const Params, i: usize) bool {
    const d = S.dynOf(p, i) orelse return false;
    return d.min < 0 and d.max == -d.min and d.class != .freq;
}
/// The handle of a control's cable depth: there when it has cables, or when the armed source fits.
fn modDot(c: *const Ctx, r: Rect, i: usize, has: bool, armed: bool) void {
    const s = c.st();
    const src: usize = switch (s.drag) {
        .wire => |w| w.src,
        else => s.src,
    };
    const fits = src != 0 and i < S.n_engine and S.canRoute(c.p, src, i);
    if (!has and !fits) return;
    const q = r.inset(2);
    if (has and (armed or s.src == 0)) {
        c.e.rect(q, c.mod, q.w / 2, c.clip);
    } else {
        c.e.rect(q, c.mod, q.w / 2, c.clip);
        c.e.rect(q.inset(1.5), c.t.surface_panel, q.w / 2 - 1.5, c.clip);
    }
    c.hit(.dot, i, r);
}

pub fn pick(c: *const Ctx, r: Rect, i: usize, name: []const u8) void {
    var b: [48]u8 = undefined;
    const open = c.st().pop == .choice and c.st().pop.choice == i;
    c.box(r, if (open) c.t.surface_hover else c.t.surface_raised, c.t.radius_sm, .chip);
    const s = S.text(c.p, i, c.p[i], &b);
    const lw = if (name.len > 0 and r.w > 118) c.e.measure(.micro, name) + 6 else 0;
    if (lw > 0) c.label(name, r.x + 6, r.y + r.h / 2 + 3.5, lw, c.dim);
    c.label(s, r.x + 6 + lw, r.y + r.h / 2 + 3.5, r.w - 20 - lw, c.ink);
    arrow(c, r.x + r.w - 9, r.y + r.h / 2, .down, c.dim);
    if (lw == 0 and name.len > 0 and r.y - 13 >= c.full.y and r.h <= 18) c.label(name, r.x + 1, r.y - 4, r.w, c.dim);
    c.hit(.pick, i, r);
}

pub fn toggle(c: *const Ctx, r: Rect, i: usize, name: []const u8) void {
    // a mute reads as its opposite: lit = heard
    c.chip(r, name, (c.p[i] >= 0.5) != isMute(i), .toggle, i);
}
pub fn isMute(i: usize) bool {
    if (i < S.at(0, 0) or i >= S.character) return false;
    const off = (i - S.at(0, 0)) % S.scene_len;
    return off >= s_.mix and off < s_.pre_gain and (off - s_.mix) % 4 == 1;
}

/// How many controls sit in `r` without crowding.
fn roomy(r: Rect) usize {
    const cols: usize = @intFromFloat(@max(1, r.w / 70));
    const rows: usize = @intFromFloat(@max(1, (r.h + 2) / 74));
    return cols * rows;
}
/// Fill `r` with controls in reading order; what does not fit is left to the expanded section. Rows
/// and knobs grow with the room.
pub fn grid(c: *const Ctx, r: Rect, list: []const u16) void {
    if (list.len == 0 or r.w < 30) return;
    const max_cols: usize = @max(1, @as(usize, @intFromFloat(r.w / cell_w)));
    const max_rows: usize = @intFromFloat(@max(0, (r.h + 4) / 43));
    if (max_rows == 0) return;
    // as wide as is comfortable (70 pt each), narrower only when the rows run out
    const easy: usize = std.math.clamp(@as(usize, @intFromFloat(r.w / 70)), 1, max_cols);
    const need = (list.len + max_rows - 1) / max_rows;
    var cols = @min(list.len, @min(max_cols, @max(easy, need)));
    // even rows: five controls and four places are 3 + 2, not 4 + 1
    const nr = (list.len + cols - 1) / cols;
    cols = @max((list.len + nr - 1) / nr, @min(cols, need));
    const rows = @min(max_rows, (list.len + cols - 1) / cols);
    // rows close up a little before one is dropped, and open up when there is room
    const rh = @min(88, (r.h + 4) / @as(f32, @floatFromInt(rows)));
    const w = @min(r.w / @as(f32, @floatFromInt(cols)), 200);
    for (list[0..@min(list.len, rows * cols)], 0..) |i, k| {
        const x = r.x + w * @as(f32, @floatFromInt(k % cols));
        const y = r.y + rh * @as(f32, @floatFromInt(k / cols));
        control(c, .{ .x = x, .y = y, .w = w, .h = rh - 1 }, i);
    }
}

pub const List = struct {
    b: [64]u16 = undefined,
    n: usize = 0,
    pub fn add(l: *List, i: usize) void {
        if (l.n < l.b.len) {
            l.b[l.n] = @intCast(i);
            l.n += 1;
        }
    }
    pub fn addAll(l: *List, base: usize, offs: []const u8) void {
        for (offs) |o| l.add(base + o);
    }
    /// The lesser controls: all of them in an expanded section, else as many as there is room for.
    pub fn addRoom(l: *List, all: bool, r: Rect, base: usize, offs: []const u16) void {
        const room = roomy(r);
        for (offs) |o| if (all or l.n < room) l.add(base + o);
    }
    pub fn s(l: *const List) []const u16 {
        return l.b[0..l.n];
    }
};

// ------------------------------------------------------------------ sections

/// Background, title and expand chip; returns the inside.
fn frame(c: *const Ctx, r: Rect, sec: Section) Rect {
    c.box(r, c.t.surface_panel, 5, .panel);
    hud.edge(c.e, c.t, r, c.clip);
    hud.rule(c.e, c.t, r, r.y + 19, doing(c, sec), if (sec == .out) c.acc else c.mod, c.clip);
    hud.focus(c.v, c.e, c.t, c.host, 1 + @as(u32, @intFromEnum(sec)), r, c.clip);
    const big = c.st().big == sec;
    const name = section_names[@intFromEnum(sec)];
    c.e.text(.xs_medium, name, r.x + 8, r.y + 14, c.ink, c.clip.intersect(r));
    if (c.host == 0 and !big and sec != .macro and c.st().arr.designOf() == .page and c.full.w >= 710) c.hit(.grab, @intFromEnum(sec), .{ .x = r.x + 2, .y = r.y + 1, .w = c.e.measure(.xs_medium, name) + 10, .h = 18 });
    const b: Rect = .{ .x = r.x + r.w - 20, .y = r.y + 3, .w = 16, .h = 15 };
    c.box(b, c.t.surface_raised, c.t.radius_sm, .chip);
    // corners out = take the panel, a bar = back
    if (big) c.e.rect(.{ .x = b.x + 4, .y = b.y + 7, .w = 8, .h = 1.5 }, c.ink, 0, c.clip) else prim.brackets(c.e, b.inset(4), 3, 1.2, c.ink, c.clip);
    c.hit(.big, @intFromEnum(sec), b);
    return .{ .x = r.x + 8, .y = r.y + 21, .w = r.w - 16, .h = r.h - 26 };
}
/// How far the section is moving right now, 0..1, where that can be measured.
fn doing(c: *const Ctx, sec: Section) ?f32 {
    const s = c.st();
    if (!s.live) return null;
    const x = &s.srcs[s.scene];
    return switch (sec) {
        .env => @abs(x[if (s.env == 0) S.src_amp else S.src_filter]),
        .lfo => @abs(x[S.src_lfo1 + @as(usize, s.lfo)]),
        .out => blk: {
            var m: f32 = 0;
            for (s.scope) |y| m = @max(m, @abs(y));
            break :blk m;
        },
        else => null,
    };
}
fn titleW(c: *const Ctx, sec: Section) f32 {
    return c.e.measure(.xs_medium, section_names[@intFromEnum(sec)]) + 16;
}
/// Tabs in a section's title row.
fn tabs(c: *const Ctx, r: Rect, sec: Section, names: []const []const u8, sel: usize, h: Hit) void {
    var x = r.x + titleW(c, sec);
    const room = r.x + r.w - 24 - x;
    const w = @min(room / @as(f32, @floatFromInt(names.len)), 54);
    if (w < 12) return;
    for (names, 0..) |n, i| {
        c.chip(.{ .x = x, .y = r.y + 3, .w = w - 2, .h = 15 }, n, i == sel, h, i);
        x += w;
    }
}
/// The display above the controls, or left of them in a low, wide section. The controls (`n`, under
/// `extra` points of lists) take the height they need; the display has the rest.
fn split(r: Rect, big: bool, n: usize, extra: f32) [2]Rect {
    if (r.w > r.h * 1.5 and !big) {
        const w = std.math.clamp(r.w * 0.36, 70, 260);
        return .{ .{ .x = r.x, .y = r.y, .w = w, .h = r.h }, .{ .x = r.x + w + 8, .y = r.y, .w = r.w - w - 8, .h = r.h } };
    }
    const cols: usize = @intFromFloat(@max(1, r.w / 70));
    const rows: f32 = @floatFromInt((n + cols - 1) / cols);
    const h = std.math.clamp(r.h - rows * 64 - extra - 6, @min(34, r.h * 0.42), @max(r.h * 0.42, @min(r.h * 0.6, 340)));
    return .{ .{ .x = r.x, .y = r.y, .w = r.w, .h = h }, .{ .x = r.x, .y = r.y + h + 6, .w = r.w, .h = r.h - h - 6 } };
}
pub fn well(c: *const Ctx, r: Rect) void {
    c.box(r, c.t.surface_inset, 4, .well);
    if (hud.on(c.t)) prim.brackets(c.e, r, 6, 1, c.t.look.device_rim, c.clip);
}
fn picks(c: *const Ctx, r: *Rect, list: []const u16) void {
    if (list.len == 0) return;
    const w = @min(r.w / @as(f32, @floatFromInt(list.len)), 170);
    for (list, 0..) |i, k| pick(c, .{ .x = r.x + w * @as(f32, @floatFromInt(k)), .y = r.y, .w = w - 4, .h = 18 }, i, "");
    r.y += 23;
    r.h -= 23;
}

pub fn drawSection(c: *const Ctx, r: Rect, sec: Section) void {
    const s = c.st();
    const in = frame(c, r, sec);
    const big = s.big == sec;
    const sc: usize = s.scene;
    const A = S.at(sc, 0);
    var l: List = .{};
    var pk: List = .{};
    switch (sec) {
        .osc => {
            tabs(c, r, sec, &.{ "1", "2", "3" }, s.osc, .osc);
            const o: usize = s.osc;
            const ty = S.oscType(sc, o);
            l.add(A + s_.mix + 4 * o);
            for (0..7) |k| if (S.dynOf(c.p, S.oscParam(sc, o, k)).?.kind != .off) l.add(S.oscParam(sc, o, k));
            l.add(ty + 1);
            l.add(ty + 2);
            const z = split(in, big, l.n, 25);
            var right = z[1];
            const mute = A + s_.mix + 4 * o + 1;
            toggle(c, .{ .x = right.x, .y = right.y, .w = 32, .h = 18 }, mute, if (c.p[mute] < 0.5) "On" else "Off");
            var pr: Rect = .{ .x = right.x + 36, .y = right.y, .w = right.w - 36, .h = 18 };
            pk.add(ty);
            const t: usize = @intFromFloat(c.p[ty]);
            if (S.usesWavetable(t)) pk.add(S.wt0 + sc * 3 + o);
            picks(c, &pr, pk.s());
            right.y += 25;
            right.h -= 25;
            oscDisplay(c, z[0], sc, o, t);
            l.addRoom(big, right, A, &.{ @intCast(s_.osc + 12 * o + 10), @intCast(s_.osc + 12 * o + 11), @intCast(s_.mix + 4 * o + 2), @intCast(s_.mix + 4 * o + 3) });
            grid(c, right, l.s());
        },
        .filter => {
            tabs(c, r, sec, &.{ "1", "2", "Shaper" }, s.flt, .flt);
            const z = split(in, big, 6, 23);
            var right = z[1];
            filterDisplay(c, z[0], sc);
            if (s.flt < 2) {
                const b = A + @as(usize, if (s.flt == 0) s_.type1 else s_.type2);
                pk.add(b);
                if (S.subtypesAt(c.p, b + 1)) |n| if (n.len > 0) pk.add(b + 1);
                picks(c, &right, pk.s());
                l.addAll(A, if (s.flt == 0) &.{ s_.cutoff1, s_.res1, s_.env1, s_.key1 } else &.{ s_.cutoff2, s_.res2, s_.env2, s_.key2 });
                l.addRoom(big, right, A, &.{ s_.config, s_.balance, s_.feedback, s_.highpass, s_.pre_gain, s_.offset2, s_.link2 });
            } else {
                pk.addAll(A, &.{ s_.shaper, s_.config });
                picks(c, &right, pk.s());
                l.addAll(A, &.{ s_.drive, s_.pre_gain, s_.feedback, s_.balance, s_.highpass });
            }
            grid(c, right, l.s());
        },
        .env => {
            tabs(c, r, sec, &.{ "Amp", "Filter" }, s.env, .env);
            const z = split(in, big, 6, 0);
            const b = A + @as(usize, if (s.env == 0) s_.amp else s_.fenv);
            envDisplay(c, z[0], b, s.env);
            l.addAll(b, &.{ 0, 2, 4, 5 });
            if (s.env == 0) l.addAll(A, &.{ s_.velocity, s_.amp_gain }) else l.addAll(A, &.{ s_.env1, s_.env2 });
            l.addRoom(big, z[1], b, &.{ 1, 3, 6, 7 });
            grid(c, z[1], l.s());
        },
        .lfo => {
            tabs(c, r, sec, &.{ "1", "2", "3", "4", "5", "6", "S1", "S2", "S3", "S4", "S5", "S6" }, s.lfo, .lfo);
            const z = split(in, big, 7, 25);
            var right = z[1];
            const b = S.lfoAt(sc, s.lfo, 0);
            const sy = S.sync0 + sc * S.n_lfos + s.lfo;
            toggle(c, .{ .x = right.x, .y = right.y, .w = 38, .h = 18 }, sy, "Sync");
            var pr: Rect = .{ .x = right.x + 42, .y = right.y, .w = right.w - 42, .h = 18 };
            pk.addAll(b, &.{ 0, 5 });
            picks(c, &pr, pk.s());
            right.y += 25;
            right.h -= 25;
            lfoDisplay(c, z[0], b);
            l.addAll(b, &.{ 1, 3, 2, 4, 7, 8, 6 });
            l.addRoom(big, right, b, &.{ 9, 10, 11, 12 });
            grid(c, right, l.s());
        },
        .voice => {
            var q = in;
            pk.add(A + s_.mode);
            pk.add(S.scene_mode);
            picks(c, &q, pk.s());
            l.addAll(A, &.{ s_.octave, s_.pitch, s_.portamento, s_.drift, s_.volume, s_.pan, s_.width, s_.mix + 21, s_.mix + 20, s_.noise_color, s_.fm_depth });
            l.add(S.poly);
            {
                l.addRoom(big, q, A, &.{ s_.fm_routing, s_.mix + 17, s_.mix + 16, s_.mix + 13, s_.mix + 12, s_.send, s_.send + 1, s_.send + 2, s_.send + 3, s_.bend_up, s_.bend_down, 44 });
                l.addRoom(big, q, 0, &.{ S.split, S.character, S.mpe });
            }
            grid(c, q, l.s());
        },
        .effects => effects(c, r, in, big),
        .mod => matrix(c, in),
        .macro => {
            for (0..S.n_macros) |i| l.add(S.macro0 + i);
            grid(c, in, l.s());
        },
        .out => output(c, in),
    }
}

fn effects(c: *const Ctx, r: Rect, in: Rect, big: bool) void {
    const s = c.st();
    var q = in;
    // the chain in signal order: scene inserts, sends, global
    const group = [_][]const u8{ "A", "B", "Send", "Out" };
    const x0 = r.x + titleW(c, .effects);
    const inline_ = r.x + r.w - 24 - x0 > 16 * 20;
    const ch: Rect = if (inline_) .{ .x = x0, .y = r.y + 3, .w = r.x + r.w - 24 - x0, .h = 15 } else .{ .x = q.x, .y = q.y, .w = q.w, .h = 15 };
    if (!inline_) {
        q.y += 20;
        q.h -= 20;
    }
    const gw = @min(ch.w / 4, 190);
    for (0..S.n_fx) |k| {
        const g = k / 4;
        const lab: f32 = @min(26, gw * 0.3);
        const w = (gw - lab - 6) / 4;
        const gx = ch.x + gw * @as(f32, @floatFromInt(g));
        if (k % 4 == 0) c.label(group[g], gx, ch.y + 11, lab, c.dim);
        const cr: Rect = .{ .x = gx + lab + w * @as(f32, @floatFromInt(k % 4)), .y = ch.y, .w = w - 2, .h = 15 };
        const on = c.p[S.fxType(S.fx_order[k])] != 0;
        const sel = s.slot == k;
        c.box(cr, if (on) tk.mix(c.t.surface_raised, c.acc, 0.55) else c.t.surface_raised, c.t.radius_sm, .chip);
        if (sel) c.e.rect(.{ .x = cr.x, .y = cr.y + cr.h - 2, .w = cr.w, .h = 2 }, c.ink, 0, c.clip);
        c.hit(.slot, k, cr);
    }
    const slot = S.fx_order[s.slot];
    const ty = S.fxType(slot);
    var pr: Rect = .{ .x = q.x, .y = q.y, .w = @min(q.w, 260), .h = 18 };
    pick(c, .{ .x = pr.x, .y = pr.y, .w = @min(150, pr.w - 50), .h = 18 }, ty, "");
    var any_sync = false;
    var l: List = .{};
    for (0..12) |k| {
        const d = S.dynOf(c.p, S.fxParam(slot, k)).?;
        if (d.kind == .off) continue;
        any_sync = any_sync or d.sync;
        l.add(S.fxParam(slot, k));
    }
    pr.x += @min(150, pr.w - 50) + 4;
    if (any_sync) toggle(c, .{ .x = pr.x, .y = pr.y, .w = 38, .h = 18 }, S.fxsync0 + slot, "Sync");
    var nb: [64]u8 = undefined;
    if (q.w > 330) c.label(std.fmt.bufPrint(&nb, "Slot {s} {d}", .{ group[s.slot / 4], s.slot % 4 + 1 }) catch "", q.x + 200, q.y + 12, q.w - 200, c.dim);
    q.y += 25;
    q.h -= 25;
    if (c.p[ty] == 0) {
        c.label("Empty. Pick an effect above; a send also needs a send level (Voice, expanded).", q.x, q.y + 12, q.w, c.dim);
        return;
    }
    if (s.slot >= 8 and s.slot < 12) l.add(S.at(s.scene, s_.send + (s.slot - 8)));
    _ = big;
    grid(c, q, l.s());
}

fn matrix(c: *const Ctx, r: Rect) void {
    var n: usize = 0;
    const row: f32 = 18;
    const cols: usize = @max(1, @as(usize, @intFromFloat(r.w / 290)));
    const w = r.w / @as(f32, @floatFromInt(cols));
    const rows: usize = @intFromFloat(@max(1, r.h / row));
    var total: usize = 0;
    for (0..S.n_routes) |k| total += @intFromBool(S.routeOf(c.p, k) != null);
    for (0..S.n_routes) |k| {
        const q = S.routeOf(c.p, k) orelse continue;
        if (n >= rows * cols) break;
        const cr: Rect = .{ .x = r.x + w * @as(f32, @floatFromInt(n / rows)), .y = r.y + row * @as(f32, @floatFromInt(n % rows)), .w = w - 8, .h = row - 2 };
        n += 1;
        const sel = c.st().src == q.src_i;
        c.box(cr, if (sel) c.t.surface_hover else c.t.surface_raised, c.t.radius_sm, .chip);
        var b: [96]u8 = undefined;
        const nw = @min(78, cr.w * 0.27);
        c.label(q.src.name, cr.x + 5, cr.y + 11.5, nw - 4, c.mod);
        c.label(S.label(c.p, q.dst, &b), cr.x + nw + 4, cr.y + 11.5, cr.w - nw - 102, c.ink);
        const d: Rect = .{ .x = cr.x + cr.w - 94, .y = cr.y + 5, .w = 40, .h = 6 };
        c.e.rect(d, c.t.surface_inset, 2, c.clip);
        const mid = d.x + d.w / 2;
        const x1 = mid + d.w / 2 * q.depth;
        c.e.rect(.{ .x = @min(mid, x1), .y = d.y, .w = @max(1, @abs(x1 - mid)), .h = d.h }, c.mod, 1, c.clip);
        c.label(std.fmt.bufPrint(&b, "{d:.0} %", .{q.depth * 100}) catch "", d.x + d.w + 4, cr.y + 11.5, 36, c.ink);
        c.hit(.cable, k, .{ .x = cr.x, .y = cr.y, .w = cr.w - 14, .h = cr.h });
        const x: Rect = .{ .x = cr.x + cr.w - 14, .y = cr.y, .w = 14, .h = cr.h };
        c.label("×", x.x + 3, cr.y + 11.5, 12, c.dim);
        c.hit(.cable_del, k, x);
    }
    var b: [96]u8 = undefined;
    if (n == 0) c.label("No cables yet. Drag a source chip (LFO, envelope, velocity, macro) onto a control.", r.x, r.y + 12, r.w, c.dim) else if (n < total)
        c.label(std.fmt.bufPrint(&b, "{d} more: expand", .{total - n}) catch "", r.x + r.w - 110, r.y - 7, 86, c.dim);
}

// ------------------------------------------------------------------ displays

/// A band-limited look of one cycle for the types with a plain waveform; false = no such picture.
fn cycle(p: *const Params, sc: usize, o: usize, t: usize, out: []f32) bool {
    const n: f32 = @floatFromInt(out.len);
    const P0 = S.oscParam(sc, o, 0);
    switch (t) {
        8 => {
            const saw = p[P0] * 2 - 1;
            const pul = p[P0 + 1] * 2 - 1;
            const tri = p[P0 + 2] * 2 - 1;
            const w = std.math.clamp(p[P0 + 3], 0.02, 0.98);
            for (out, 0..) |*y, i| {
                const x = @as(f32, @floatFromInt(i)) / n;
                const tr = 1 - 4 * @abs(@mod(x + 0.25, 1) - 0.5);
                y.* = saw * (2 * x - 1) + pul * (if (x < w) @as(f32, 1) else -1) - tri * tr;
            }
        },
        2, 7 => {
            var f: [512]f32 = undefined;
            S.waves.frame(@intFromFloat(p[S.wt0 + sc * 3 + o]), p[P0], &f);
            for (out, 0..) |*y, i| y.* = f[i * f.len / out.len];
        },
        else => return false,
    }
    var pk: f32 = 0.05;
    for (out) |y| pk = @max(pk, @abs(y));
    for (out) |*y| y.* = 0.5 - 0.44 * y.* / @max(1, pk);
    return true;
}

pub fn oscDisplay(c: *const Ctx, r: Rect, sc: usize, o: usize, t: usize) void {
    well(c, r);
    if (r.h < 16) return;
    const on = c.p[S.at(sc, s_.mix + 4 * o + 1)] < 0.5;
    const col = if (on) c.acc else c.dim;
    var ys: [160]f32 = undefined;
    const q = r.inset(6);
    if (S.usesWavetable(t)) {
        // the whole table behind, the played frame in front
        const tb: usize = @intFromFloat(c.p[S.wt0 + sc * 3 + o]);
        const layers: usize = 10;
        for (0..layers) |k| {
            const u = 1 - @as(f32, @floatFromInt(k)) / @as(f32, layers - 1);
            var f: [96]f32 = undefined;
            S.waves.frame(tb, u, &f);
            for (&f) |*y| y.* = 0.5 - 0.5 * std.math.clamp(y.*, -1, 1);
            const lh = q.h * 0.42;
            prim.plot(c.e, .{ .x = q.x + q.w * 0.16 * u, .y = q.y + (q.h - lh) * (1 - u), .w = q.w * 0.84, .h = lh }, &f, tk.withAlpha(col, 60), .{ .width = 1 }, c.clip);
        }
        const u = c.p[S.oscParam(sc, o, 0)];
        if (cycle(c.p, sc, o, t, &ys)) {
            const lh = q.h * 0.42;
            prim.plot(c.e, .{ .x = q.x + q.w * 0.16 * u, .y = q.y + (q.h - lh) * (1 - u), .w = q.w * 0.84, .h = lh }, &ys, col, .{ .width = 2 }, c.clip);
        }
        return;
    }
    if (cycle(c.p, sc, o, t, &ys)) return prim.plot(c.e, q, &ys, col, .{ .width = 1.8, .mode = .fill, .fill = 0.12 }, c.clip);
    // no closed form: the sound itself
    trace(c, q, col);
    c.label("output now", q.x, q.y + 8, q.w, c.dim);
}

/// The output, starting at a rising zero crossing.
pub fn trace(c: *const Ctx, r: Rect, col: tk.Rgba) void {
    const x = &c.st().scope;
    const n = 960;
    var at: usize = 0;
    for (1..x.len - n) |i| if (x[i - 1] <= 0 and x[i] > 0) {
        at = i;
        break;
    };
    var ys: [320]f32 = undefined;
    var pk: f32 = 0.02;
    for (x[at..][0..n]) |a| pk = @max(pk, @abs(a));
    const g = 0.46 / @max(pk, 0.1);
    for (&ys, 0..) |*y, i| y.* = 0.5 - g * x[at + i * n / ys.len];
    prim.plot(c.e, r, &ys, col, .{ .width = 1.5 }, c.clip);
}

const Shape = enum { lp, hp, bp, notch, comb_p, comb_n, other };
fn shapeOf(t: usize) struct { Shape, u8 } {
    return switch (t) {
        1, 11, 13, 16, 28 => .{ .lp, 1 },
        2, 3, 10, 12, 15 => .{ .lp, 2 },
        4, 14, 17, 20, 29 => .{ .hp, 1 },
        5 => .{ .hp, 2 },
        6, 19, 22, 31 => .{ .bp, 1 },
        23 => .{ .bp, 2 },
        7, 18, 21, 30 => .{ .notch, 1 },
        24 => .{ .notch, 2 },
        8 => .{ .comb_p, 1 },
        25 => .{ .comb_n, 1 },
        else => .{ .other, 0 },
    };
}
fn response(t: usize, hz: f32, res: f32, f: f32) f32 { // dB, the textbook shape of the type
    const sh, const order = shapeOf(t);
    const w = f / hz;
    const q = 0.6 + 12 * res * res * res;
    const den = @sqrt((1 - w * w) * (1 - w * w) + w * w / (q * q));
    var m: f32 = switch (sh) {
        .lp => 1 / den,
        .hp => w * w / den,
        .bp => (w / q) / den * @max(1, q * 0.7),
        .notch => @abs(1 - w * w) / den,
        .comb_p, .comb_n => blk: {
            const k: f32 = 0.9 * (0.4 + 0.6 * res) * @as(f32, if (sh == .comb_p) 1 else -1);
            break :blk 1 / @sqrt(1 + k * k - 2 * k * @cos(std.math.tau * w));
        },
        .other => return 0,
    };
    if (order == 2) m *= switch (sh) {
        .lp => 1 / @sqrt(1 + std.math.pow(f32, w, 4)),
        .hp => w * w / @sqrt(1 + std.math.pow(f32, w, 4)),
        else => m,
    };
    return 20 * std.math.log10(@max(1e-5, m));
}
fn freqX(f: f32) f32 {
    return @log2(f / 20) / @log2(@as(f32, 1000)); // 20 Hz .. 20 kHz
}

pub fn filterDisplay(c: *const Ctx, r: Rect, sc: usize) void {
    well(c, r);
    if (r.h < 16) return;
    const s = c.st();
    for ([_]f32{ 100, 1000, 10_000 }) |f| c.e.rect(.{ .x = r.x + r.w * freqX(f), .y = r.y, .w = 1, .h = r.h }, c.t.surface_raised, 0, c.clip);
    spectrum(c, r, tk.withAlpha(c.dim, 90));
    if (s.flt == 2) return shaperCurve(c, r, sc);
    for ([_]usize{ 1, 0 }) |swap| {
        const k: usize = if (swap == 1) 1 - @as(usize, s.flt) else s.flt;
        const b = S.at(sc, if (k == 0) s_.type1 else s_.type2);
        const t: usize = @intFromFloat(c.p[b]);
        if (t == 0) continue;
        const front = k == s.flt;
        const cut = S.at(sc, if (k == 0) s_.cutoff1 else s_.cutoff2);
        const res = c.p[S.at(sc, if (k == 0) s_.res1 else s_.res2)];
        var ys: [120]f32 = undefined;
        for (&ys, 0..) |*y, i| {
            const f = 20 * std.math.pow(f32, 1000, @as(f32, @floatFromInt(i)) / 119);
            y.* = std.math.clamp(0.36 - response(t, c.p[cut], res, f) / 60, 0, 1.05);
        }
        prim.plot(c.e, r, &ys, if (front) c.acc else tk.withAlpha(c.dim, 160), .{ .width = if (front) 2 else 1.2 }, c.clip.intersect(r));
        if (front) {
            // where the cables and the envelope take it now
            const m = cablesInto(c, cut);
            if (m.n > 0 and s.live) {
                const u = std.math.clamp(normOf(c.p, cut) + m.now, 0, 1);
                const f = F.fromNorm(S.specs[cut], u);
                c.e.rect(.{ .x = r.x + r.w * std.math.clamp(freqX(f), 0, 1), .y = r.y, .w = 1.5, .h = r.h }, c.mod, 0, c.clip);
            }
            const hx = r.x + r.w * std.math.clamp(freqX(c.p[cut]), 0.01, 0.99);
            const hy = r.y + r.h * std.math.clamp(0.8 - 0.65 * res, 0.05, 0.95);
            c.e.rect(.{ .x = hx - 4.5, .y = hy - 4.5, .w = 9, .h = 9 }, c.ink, 4.5, c.clip);
            c.e.rect(.{ .x = hx - 3, .y = hy - 3, .w = 6, .h = 6 }, c.acc, 3, c.clip);
            c.hit(.flt_xy, k, r);
        }
    }
}
fn shaperCurve(c: *const Ctx, r: Rect, sc: usize) void {
    // the input-output curve of the plain clippers; the others show the sound
    const t: usize = @intFromFloat(c.p[S.at(sc, s_.shaper)]);
    const g = std.math.pow(f32, 10, c.p[S.at(sc, s_.drive)] / 20);
    var ys: [96]f32 = undefined;
    for (&ys, 0..) |*y, i| {
        const x = (@as(f32, @floatFromInt(i)) / 95 * 2 - 1) * g;
        const o: f32 = switch (t) {
            0 => x / g,
            1, 40, 41 => std.math.tanh(x),
            2 => std.math.clamp(x, -1, 1),
            4 => @sin(x * std.math.pi / 2),
            10 => @abs(x),
            else => return trace(c, r.inset(5), c.acc),
        };
        y.* = 0.5 - 0.42 * std.math.clamp(o, -1.1, 1.1);
    }
    prim.plot(c.e, r.inset(3), &ys, c.acc, .{ .width = 2 }, c.clip);
}

/// Spectrum of the output, 20 Hz to 20 kHz, −90 to 0 dB.
pub fn spectrum(c: *const Ctx, r: Rect, col: tk.Rgba) void {
    if (!c.st().live) return;
    const n = 2048;
    var re: [n]f32 = undefined;
    var im: [n]f32 = @splat(0);
    for (&re, 0..) |*y, i| y.* = c.st().scope[i] * (0.5 - 0.5 * @cos(std.math.tau * @as(f32, @floatFromInt(i)) / n));
    fft(&re, &im);
    const fs: f32 = @floatCast(@max(8000, (c.v.project orelse return).sample_rate));
    var ys: [128]f32 = undefined;
    for (&ys, 0..) |*y, i| {
        const f0 = 20 * std.math.pow(f32, 1000, @as(f32, @floatFromInt(i)) / 127);
        const f1 = f0 * std.math.pow(f32, 1000, 1.0 / 127.0);
        const a: usize = @intFromFloat(@max(1, f0 / fs * n));
        const b: usize = @min(n / 2, @max(a + 1, @as(usize, @intFromFloat(f1 / fs * n))));
        var m: f32 = 0;
        for (@min(a, n / 2 - 1)..b) |k| m = @max(m, re[k] * re[k] + im[k] * im[k]);
        const db = 10 * std.math.log10(@max(1e-12, m)) - 20 * std.math.log10(@as(f32, n / 4));
        y.* = std.math.clamp(-db / 90, 0, 1);
    }
    prim.plot(c.e, r, &ys, col, .{ .mode = .fill, .fill = 0.35, .width = 1 }, c.clip.intersect(r));
}
fn fft(re: []f32, im: []f32) void {
    const n = re.len;
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) std.mem.swap(f32, &re[i], &re[j]);
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const a = -std.math.tau / @as(f32, @floatFromInt(len));
        const wr = @cos(a);
        const wi = @sin(a);
        var i: usize = 0;
        while (i < n) : (i += len) {
            var cr: f32 = 1;
            var ci: f32 = 0;
            for (0..len / 2) |k| {
                const u = i + k;
                const q = u + len / 2;
                const xr = re[q] * cr - im[q] * ci;
                const xi = re[q] * ci + im[q] * cr;
                re[q] = re[u] - xr;
                im[q] = im[u] - xi;
                re[u] += xr;
                im[u] += xi;
                const nr = cr * wr - ci * wi;
                ci = cr * wi + ci * wr;
                cr = nr;
            }
        }
    }
}

fn envWidths(p: *const Params, b: usize) [3]f32 {
    return .{ 0.03 + 0.27 * normOf(p, b), 0.03 + 0.27 * normOf(p, b + 2), 0.03 + 0.27 * normOf(p, b + 5) };
}
pub fn envDisplay(c: *const Ctx, r: Rect, b: usize, which: usize) void {
    well(c, r);
    if (r.h < 16) return;
    const w = envWidths(c.p, b);
    const su = c.p[b + 4];
    const q = r.inset(6);
    const hold = 1 - w[0] - w[1] - w[2];
    const xs = [_]f32{ 0, w[0], w[0] + w[1], w[0] + w[1] + hold, 1 };
    const hs = [_]f32{ 0, 1, su, su, 0 };
    var ys: [140]f32 = undefined;
    for (&ys, 0..) |*y, i| {
        const x = @as(f32, @floatFromInt(i)) / 139;
        var k: usize = 0;
        while (k < 3 and x > xs[k + 1]) k += 1;
        const u = std.math.clamp((x - xs[k]) / @max(1e-4, xs[k + 1] - xs[k]), 0, 1);
        const sh: f32 = switch (k) {
            0 => ([_]f32{ 0.5, 1, 2 })[@intFromFloat(c.p[b + 1])],
            1 => ([_]f32{ 1, 2, 3 })[@intFromFloat(c.p[b + 3])],
            3 => ([_]f32{ 1, 2, 3 })[@intFromFloat(c.p[b + 6])],
            else => 1,
        };
        const g = if (k == 0) std.math.pow(f32, u, sh) else 1 - std.math.pow(f32, 1 - u, sh);
        y.* = 1 - (hs[k] + (hs[k + 1] - hs[k]) * g);
    }
    prim.plot(c.e, q, &ys, c.acc, .{ .mode = .fill, .fill = 0.14, .width = 1.8 }, c.clip);
    const now = c.st().srcs[c.st().scene][if (which == 0) S.src_amp else S.src_filter];
    if (c.st().live and now > 0.001) c.e.rect(.{ .x = q.x, .y = q.y + q.h * (1 - std.math.clamp(now, 0, 1)), .w = q.w, .h = 1 }, c.mod, 0, c.clip);
    const pts = [_][2]f32{ .{ xs[1], 0 }, .{ xs[2], 1 - su }, .{ xs[3], 1 - su } };
    for (pts, 0..) |pt, i| {
        const px = q.x + q.w * pt[0];
        const py = q.y + q.h * pt[1];
        c.e.rect(.{ .x = px - 4, .y = py - 4, .w = 8, .h = 8 }, c.ink, 4, c.clip);
        c.hit(.env_pt, i + 4 * which, .{ .x = px - 8, .y = py - 8, .w = 16, .h = 16 });
    }
}

pub fn lfoDisplay(c: *const Ctx, r: Rect, b: usize) void {
    if (curve_ui.is(@intFromFloat(c.p[b]))) return curve_ui.emit(c, r, b);
    well(c, r);
    if (r.h < 16) return;
    const t: usize = @intFromFloat(c.p[b]);
    const amp = c.p[b + 3];
    const uni = c.p[b + 6] >= 0.5;
    var ys: [160]f32 = undefined;
    for (&ys, 0..) |*y, i| {
        const x = @as(f32, @floatFromInt(i)) / 159 * 2 + c.p[b + 2];
        const f = @mod(x, 1);
        const a: f32 = switch (t) {
            0 => @sin(std.math.tau * f),
            1 => 1 - 4 * @abs(@mod(f + 0.25, 1) - 0.5),
            2 => if (f < 0.5) 1 else -1,
            3 => 1 - 2 * f,
            4 => blk: { // smooth noise
                const k = @mod(x * 4, 1);
                const h0 = rnd(@intFromFloat(x * 4));
                const h1 = rnd(@as(u32, @intFromFloat(x * 4)) + 1);
                break :blk h0 + (h1 - h0) * k * k * (3 - 2 * k);
            },
            5 => rnd(@intFromFloat(x * 4)),
            6 => blk: { // its own envelope
                const u = @as(f32, @floatFromInt(i)) / 159;
                const at = 0.05 + 0.3 * normOf(c.p, b + 8);
                const de = 0.05 + 0.3 * normOf(c.p, b + 10);
                break :blk if (u < at) u / at else @max(c.p[b + 11], 1 - (u - at) / de * (1 - c.p[b + 11]));
            },
            else => 0,
        };
        y.* = 0.5 - 0.42 * amp * (if (uni and t != 6) 0.5 + 0.5 * a else a);
    }
    prim.plot(c.e, r.inset(5), &ys, c.acc, .{ .width = 1.8 }, c.clip);
    const l = c.st().lfo;
    const now = c.st().srcs[c.st().scene][S.src_lfo1 + l];
    if (c.st().live) c.e.rect(.{ .x = r.x + r.w - 6, .y = r.y + r.h * std.math.clamp(0.5 - 0.42 * now, 0, 1) - 2, .w = 4, .h = 4 }, c.mod, 2, c.clip);
    if (!S.sourceUsed(c.p, @intCast(S.src_lfo1 + l), c.st().scene)) c.label("not cabled", r.x + 6, r.y + 11, r.w - 8, c.dim);
}
fn rnd(k: u32) f32 {
    const x = (k +% 11) *% 0x9E3779B1;
    return @as(f32, @floatFromInt((x ^ (x >> 15)) & 0xffff)) / 32767.5 - 1;
}

pub fn output(c: *const Ctx, r: Rect) void {
    const side = r.w > r.h * 1.7;
    const a: Rect = if (side) .{ .x = r.x, .y = r.y, .w = r.w / 2 - 3, .h = r.h } else .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h / 2 - 3 };
    const b: Rect = if (side) .{ .x = r.x + r.w / 2 + 3, .y = r.y, .w = r.w / 2 - 3, .h = r.h } else .{ .x = r.x, .y = r.y + r.h / 2 + 3, .w = r.w, .h = r.h / 2 - 3 };
    well(c, a);
    c.e.rect(.{ .x = a.x, .y = a.y + a.h / 2, .w = a.w, .h = 1 }, c.t.surface_raised, 0, c.clip);
    trace(c, a.inset(4), c.acc);
    well(c, b);
    for ([_]f32{ 100, 1000, 10_000 }, [_][]const u8{ "100", "1k", "10k" }) |f, n| {
        c.e.rect(.{ .x = b.x + b.w * freqX(f), .y = b.y, .w = 1, .h = b.h }, c.t.surface_raised, 0, c.clip);
        if (b.h > 40) c.label(n, b.x + b.w * freqX(f) + 3, b.y + b.h - 4, 30, c.dim);
    }
    spectrum(c, b, c.acc);
}

// ------------------------------------------------------------------ the page

const strip_sources = [_]u8{ 17, 18, 19, 20, 21, 22, 15, 16, 1, 2, 6, 4, 32, 7, 8, 9, 10, 11, 12, 13, 14, 23, 24, 25 };
const strip_names = [_][]const u8{ "LFO 1", "LFO 2", "LFO 3", "LFO 4", "LFO 5", "LFO 6", "Amp Env", "Filter Env", "Velocity", "Key", "Wheel", "Pressure", "Random", "M1", "M2", "M3", "M4", "M5", "M6", "M7", "M8", "S-LFO 1", "S-LFO 2", "S-LFO 3" };

pub fn sourceStrip(c: *const Ctx, r: Rect) void {
    const s = c.st();
    c.label("Drag onto a control", r.x + 2, r.y + 12, 100, c.dim);
    var x = r.x + 104;
    for (strip_sources, strip_names) |src, name| {
        const w = c.e.measure(.micro, name) + 14;
        if (x + w > r.x + r.w) break;
        const q: Rect = .{ .x = x, .y = r.y, .w = w, .h = r.h };
        const on = s.src == src;
        c.box(q, if (on) c.mod else c.t.surface_raised, r.h / 2, .chip);
        c.centered(name, q, r.y + r.h / 2 + 3.5, if (on) onColor(c.t, c.mod) else c.ink);
        // its value now, as a line under the name
        const val = s.srcs[s.scene][S.sources[src].id];
        if (s.live and !on) c.e.rect(.{ .x = q.x + 7, .y = q.y + q.h - 2.5, .w = (q.w - 14) * std.math.clamp(@abs(val), 0, 1), .h = 1.5 }, c.mod, 0, c.clip);
        c.hit(.src, src, q);
        x += w + 4;
    }
}

/// The name of the preset the parameters are at, if any.
pub fn presetNow(p: *const Params) ?usize {
    for (&S.presets.all, 0..) |*pr, i| {
        // cheap test first: its own edits
        for (pr.sets) |x| {
            if (p[x.i] != x.v) break;
        } else {
            var w: Params = undefined;
            pr.params(&w);
            if (std.mem.eql(f32, w[0..S.n], p[0..S.n])) return i;
        }
    }
    return null;
}

fn arrName(s: *const State) []const u8 {
    if (s.arr.eql(&.{ .design = s.arr.design })) return "Standard layout";
    for (s.saved[0..s.n_saved]) |*x| if (x.arr.eql(&s.arr)) return x.nameOf();
    return "Changed layout";
}

pub fn topBar(c: *const Ctx, r: Rect) void {
    const s = c.st();
    c.box(r, c.t.surface_panel, 5, .panel);
    const y = r.y + (r.h - 18) / 2;
    var x = r.x + 6;
    c.chip(.{ .x = x, .y = y, .w = 18, .h = 18 }, "", false, .preset_prev, 0);
    arrow(c, x + 9, y + 9, .left, c.ink);
    x += 20;
    const now = presetNow(c.p);
    const nr: Rect = .{ .x = x, .y = y, .w = 168, .h = 18 };
    c.box(nr, if (s.pop == .presets) c.t.surface_hover else c.t.surface_raised, c.t.radius_sm, .chip);
    const nm = if (now) |i| S.presets.all[i].name else if (std.mem.eql(f32, c.p[0..S.n], S.defaults()[0..S.n])) "Start sound" else "Edited sound";
    c.label(nm, nr.x + 7, y + 12.5, 100, c.ink);
    if (now) |i| c.label(S.presets.all[i].cat.label(), nr.x + 110, y + 12.5, 44, c.dim) else c.label("Presets", nr.x + 110, y + 12.5, 44, c.dim);
    arrow(c, nr.x + nr.w - 9, y + 9, .down, c.dim);
    c.hit(.preset, 0, nr);
    x += nr.w + 2;
    c.chip(.{ .x = x, .y = y, .w = 18, .h = 18 }, "", false, .preset_next, 0);
    arrow(c, x + 9, y + 9, .right, c.ink);
    x += 30;
    c.label("Scene", x, y + 12.5, 36, c.dim);
    x += 36;
    for ([_][]const u8{ "A", "B" }, 0..) |n, i| {
        c.chip(.{ .x = x, .y = y, .w = 22, .h = 18 }, n, s.scene == i, .scene, i);
        x += 24;
    }
    // right: volume
    const vr: Rect = .{ .x = r.x + r.w - 150, .y = y, .w = 142, .h = 18 };
    x += 12;
    if (x + 3 * 46 < vr.x - 10) {
        const d = @intFromEnum(s.designIn(c.host));
        for (lay.design_names, 0..) |n, i| {
            c.chip(.{ .x = x, .y = y, .w = 44, .h = 18 }, n, d == i, .design, i);
            x += 46;
        }
        if (c.host == 0 and x + 132 < vr.x - 10) {
            const ar: Rect = .{ .x = x + 6, .y = y, .w = 124, .h = 18 };
            c.box(ar, if (s.pop == .arrs) c.t.surface_hover else c.t.surface_raised, c.t.radius_sm, .chip);
            c.label(arrName(s), ar.x + 7, y + 12.5, ar.w - 24, c.ink);
            arrow(c, ar.x + ar.w - 9, y + 9, .down, c.dim);
            c.hit(.arrs, 0, ar);
            x += 136;
        }
    }
    if (!S.sceneOn(c.p, s.scene) and x + 60 < vr.x) c.label("Scene B is silent: choose Dual or Split in Voice", x + 6, y + 12.5, vr.x - x - 16, c.dim);
    if (vr.x > x + 20) {
        c.label("Volume", vr.x, y + 12.5, 42, c.dim);
        const b: Rect = .{ .x = vr.x + 44, .y = y + 5, .w = 54, .h = 8 };
        c.e.rect(b, c.t.surface_inset, 3, c.clip);
        c.e.rect(.{ .x = b.x, .y = b.y, .w = b.w * normOf(c.p, S.volume), .h = b.h }, c.acc, 3, c.clip);
        var bf: [24]u8 = undefined;
        c.label(S.text(c.p, S.volume, c.p[S.volume], &bf), b.x + b.w + 5, y + 12.5, 42, c.ink);
        c.param(S.volume, .{ .x = b.x, .y = y, .w = b.w, .h = 18 });
    }
}

pub fn keyboard(c: *const Ctx, r: Rect) void {
    const n: usize = @min(52, @as(usize, @intFromFloat(@max(7, r.w / 19))));
    const w = r.w / @as(f32, @floatFromInt(n));
    const lo: usize = if (n > 38) 24 else 36; // a C
    const steps = [_]u8{ 0, 2, 4, 5, 7, 9, 11 };
    const held = c.st().held;
    for (0..n) |i| {
        const k = lo + i / 7 * 12 + steps[i % 7];
        const q: Rect = .{ .x = r.x + w * @as(f32, @floatFromInt(i)), .y = r.y, .w = w - 1, .h = r.h };
        const on = held != null and held.?.key == k;
        c.e.rect(q, if (on) c.acc else tk.rgba(214, 215, 212, 255), 2, c.clip);
        var b: [8]u8 = undefined;
        if (i % 7 == 0) c.label(std.fmt.bufPrint(&b, "C{d}", .{@as(i32, @intCast(k / 12)) - 2}) catch "", q.x + 3, q.y + q.h - 4, w, tk.rgba(60, 60, 62, 255));
        c.hit(.key, k, q);
    }
    for (0..n) |i| {
        const d = steps[i % 7];
        if (d == 4 or d == 11 or i + 1 == n) continue;
        const k = lo + i / 7 * 12 + d + 1;
        const q: Rect = .{ .x = r.x + w * @as(f32, @floatFromInt(i + 1)) - w * 0.3, .y = r.y, .w = w * 0.58, .h = r.h * 0.6 };
        const on = held != null and held.?.key == k;
        c.e.rect(q, if (on) c.acc else tk.rgba(28, 28, 30, 255), 2, c.clip);
        c.hit(.key, k, q);
    }
}

fn panel(v: *View, e: *draw.Emitter, f: Found, r: Rect, clip: Rect, host: u8) void {
    const s = &v.station;
    s.n_rec[host] = 0;
    s.rec_dev[host] = f.dev.id;
    s.live = false;
    var available = true;
    if (v.station_live) |sl| {
        available = sl.available;
        s.live = sl.read(sl.ctx, f.dev.id, &s.scope, &s.srcs);
    }
    if (!s.live) {
        s.scope = @splat(0);
        s.srcs = @splat(@splat(0));
    }
    const t = &v.tok;
    const c: Ctx = .{ .v = v, .e = e, .t = t, .p = &f.dev.fx, .dev = f.dev.id, .track = f.track, .host = host, .full = r, .clip = clip, .ink = t.text_primary, .dim = t.text_secondary, .acc = t.accent, .mod = t.modulation };
    e.rect(r, t.bg_app, 0, clip);
    const g: f32 = 5;
    var q = r.inset(g);
    if (q.w < 120 or q.h < 60) return;
    const bar: f32 = if (q.h > 300) 28 else 22;
    topBar(&c, .{ .x = q.x, .y = q.y, .w = q.w, .h = bar });
    q.y += bar + g;
    q.h -= bar + g;
    if (!available) {
        c.label("This build has no synth engine, so the station is silent; its sound stays in the project.", q.x + 8, q.y + 14, q.w - 16, t.state_warn);
        c.label("To add it: run src/synth/fetch-deps.sh, then build 3DAW again.", q.x + 8, q.y + 30, q.w - 16, c.dim);
        q.y += 40;
        q.h -= 40;
    }
    s.full_at[host] = q;
    const shows = std.hash.Wyhash.hash(1, &.{ @intFromEnum(s.designIn(host)), s.scene, @truncate(presetNow(c.p) orelse 255), @intFromBool(presetNow(c.p) != null) });
    defer hud.sweep(v, e, t, host, @as(u32, @truncate(shows)) | 1, q, clip);
    const wide = q.w >= 700 and q.h >= 380;
    if (s.big == null or !wide) switch (s.designIn(host)) {
        .page => {},
        .patch => {
            patch.draw(&c, q);
            return popover(&c);
        },
        .play => {
            playing.draw(&c, q);
            return popover(&c);
        },
    };
    // a low panel: one row of sections with tabs for the rest
    if (!wide) {
        const n_fit: usize = std.math.clamp(@as(usize, @intFromFloat(q.w / 270)), 1, n_sections);
        const tw = @min(84, q.w / n_sections);
        const first: usize = if (s.big) |b| @intFromEnum(b) else @min(s.first, n_sections - n_fit);
        const shown: usize = if (s.big != null) 1 else n_fit;
        for (section_names, 0..) |n, i| c.chip(.{ .x = q.x + tw * @as(f32, @floatFromInt(i)), .y = q.y, .w = tw - 3, .h = 16 }, n, i >= first and i < first + shown, .sect, i);
        q.y += 16 + g;
        q.h -= 16 + g;
        if (q.h > 190) {
            sourceStrip(&c, .{ .x = q.x, .y = q.y, .w = q.w, .h = 17 });
            q.y += 17 + g;
            q.h -= 17 + g;
        }
        const w = (q.w + g) / @as(f32, @floatFromInt(shown));
        for (0..shown) |k| drawSection(&c, .{ .x = q.x + w * @as(f32, @floatFromInt(k)), .y = q.y, .w = w - g, .h = q.h }, @enumFromInt(first + k));
        return popover(&c);
    }
    sourceStrip(&c, .{ .x = q.x, .y = q.y, .w = q.w, .h = 18 });
    q.y += 18 + g;
    q.h -= 18 + g;
    const kh: f32 = if (q.h > 460) 52 else 0;
    if (kh > 0) keyboard(&c, .{ .x = q.x, .y = q.y + q.h - kh, .w = q.w, .h = kh });
    if (kh > 0) q.h -= kh + g;
    if (s.big) |b| {
        drawSection(&c, q, b);
        return popover(&c);
    }
    const a = &s.arr;
    const mh: f32 = if (q.h > 420) @min(a.macros, q.h * 0.4) else 0;
    const two = q.h - (if (mh > 0) mh + g else 0) - g; // both rows
    s.rows_at = .{ .x = q.x, .y = q.y, .w = q.w, .h = two };
    const h0 = @round(two * a.rows);
    for (0..2) |j| {
        const y = q.y + (h0 + g) * @as(f32, @floatFromInt(j));
        const h = if (j == 0) h0 else two - h0;
        const cols = a.cols[j * 3 ..][0..3];
        for (0..4) |k| {
            const x0 = if (k == 0) 0 else @round((q.w + g) * cols[k - 1]);
            const x1 = if (k == 3) q.w + g else @round((q.w + g) * cols[k]);
            drawSection(&c, .{ .x = q.x + x0, .y = y, .w = x1 - x0 - g, .h = h }, @enumFromInt(a.order[j * 4 + k]));
            if (k < 3) divider(&c, j * 3 + k, .{ .x = q.x + x1 - g, .y = y, .w = g, .h = h });
        }
    }
    divider(&c, 6, .{ .x = q.x, .y = q.y + h0, .w = q.w, .h = g });
    if (mh > 0) {
        const my = q.y + two + g;
        drawSection(&c, .{ .x = q.x, .y = my + g, .w = q.w, .h = mh }, .macro);
        divider(&c, 7, .{ .x = q.x, .y = my, .w = q.w, .h = g });
    }
    popover(&c);
}
/// The gap between two parts: drag resizes, double-click puts it back.
pub fn divider(c: *const Ctx, i: usize, r: Rect) void {
    const s = c.st();
    const mine = std.meta.eql(c.v.hover, vw.Target{ .station = .{ .dev = c.dev, .code = code(.divide, i) } });
    if (mine or (s.drag == .divide and s.drag.divide.i == i)) c.e.rect(if (r.w < r.h) r.inset(1) else r.inset(1), c.acc, 1.5, c.clip);
    c.hit(.divide, i, r);
}

/// The area (editor `synth_station`).
pub fn drawArea(v: *View, e: *draw.Emitter, p: *const core.Project, r: Rect) void {
    v.station.n_rec[0] = 0;
    v.station.rec_dev[0] = core.project.none;
    const f = stationOf(v, p) orelse {
        const t = &v.tok;
        e.text(.sm, "No Synth Station yet", r.x + 14, r.y + 26, t.text_primary, r);
        vw.textFit(e, .micro, "Select a MIDI track, press Cmd+K and choose \"Synth Station\", or drag it from the browser's instruments.", r.x + 14, r.y + 44, t.text_secondary, r.w - 28, r);
        return;
    };
    panel(v, e, f, r, r, 0);
}

const RackCtx = struct { v: *View, dev: Id };
/// The device rack's place for the panel.
pub fn rackBody(v: *View, dev: *const core.Device, did: []const u8) void {
    const k = &v.lk;
    k.leaf(.{ .id = k.fmt("{s}.station", .{did}), .role = "group", .name = "Synth Station", .w = .grow, .h = .grow, .custom = drawRack, .custom_ctx = k.keep(RackCtx, .{ .v = v, .dev = dev.id }) });
}
fn drawRack(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const RackCtx = @ptrCast(@alignCast(ctx));
    const f = deviceAt(c.v.project orelse return, c.dev) orelse return;
    panel(c.v, e, f, r, clip.intersect(r), 1);
}

// ------------------------------------------------------------------ lists over the panel

fn hidden(p: *const Params, i: usize, k: usize) bool {
    if (S.choicesOf(p, i)[k].len == 0) return true;
    // formula LFOs need the engine's script language, which is not in the build
    if (S.isLfoType(i)) return k == 9 and p[i] != 9;
    return false;
}

pub fn popover(c: *const Ctx) void {
    const s = c.st();
    if (s.pop == .none or s.dev != c.dev or s.pop_host != c.host) return;
    c.hit(.close, 0, c.full);
    switch (s.pop) {
        .none => {},
        .arrs => arrList(c),
        .add => patch.addList(c),
        .shapes => curve_ui.shapeList(c),
        .choice => |i| {
            const names = S.choicesOf(c.p, i);
            var n: usize = 0;
            for (0..names.len) |k| n += @intFromBool(!hidden(c.p, i, k));
            if (n == 0) return;
            const rh: f32 = 17;
            const rows: usize = @max(1, @min(n, @min(14, @as(usize, @intFromFloat(@max(1, (c.full.h - 14) / rh))))));
            const cols = (n + rows - 1) / rows;
            var cw: f32 = 60;
            for (names) |x| cw = @max(cw, c.e.measure(.micro, x) + 18);
            cw = @min(cw, (c.full.w - 14) / @as(f32, @floatFromInt(cols)));
            const box = place(c, cw * @as(f32, @floatFromInt(cols)) + 8, rh * @as(f32, @floatFromInt(rows)) + 8);
            sheet(c, box);
            const cur: usize = curChoice(c.p, i);
            var at: usize = 0;
            for (names, 0..) |x, k| {
                if (hidden(c.p, i, k)) continue;
                const q: Rect = .{ .x = box.x + 4 + cw * @as(f32, @floatFromInt(at / rows)), .y = box.y + 4 + rh * @as(f32, @floatFromInt(at % rows)), .w = cw - 2, .h = rh - 1 };
                at += 1;
                if (k == cur) c.box(q, c.acc, 3, .chip);
                c.label(x, q.x + 7, q.y + 11.5, q.w - 9, if (k == cur) onColor(c.t, c.acc) else c.ink);
                c.hit(.choose, k, q);
            }
        },
        .presets => {
            const rh: f32 = 18;
            const w: f32 = @min(430, c.full.w - 12);
            const h: f32 = @min(10 * rh + 12, c.full.h - 34);
            const box = place(c, w, h);
            sheet(c, box);
            const cats = std.meta.tags(S.presets.Cat);
            const ch = @min(rh, (box.h - 8) / @as(f32, @floatFromInt(cats.len)));
            for (cats, 0..) |k, i| {
                const q: Rect = .{ .x = box.x + 4, .y = box.y + 4 + ch * @as(f32, @floatFromInt(i)), .w = 74, .h = ch - 1 };
                if (s.cat == i) c.box(q, c.acc, 3, .chip);
                c.label(k.label(), q.x + 7, q.y + ch / 2 + 3, q.w - 8, if (s.cat == i) onColor(c.t, c.acc) else c.ink);
                c.hit(.preset_cat, i, q);
            }
            const now = presetNow(c.p);
            const rows: usize = @max(1, @as(usize, @intFromFloat((box.h - 24) / rh)));
            var at: usize = 0;
            const cw = (box.w - 90) / 2;
            for (&S.presets.all, 0..) |*pr, i| {
                if (@intFromEnum(pr.cat) != s.cat) continue;
                const q: Rect = .{ .x = box.x + 86 + cw * @as(f32, @floatFromInt(at / rows)), .y = box.y + 4 + rh * @as(f32, @floatFromInt(at % rows)), .w = cw - 4, .h = rh - 1 };
                at += 1;
                c.box(q, if (now == i) c.acc else c.t.surface_hover, 3, .chip);
                c.label(pr.name, q.x + 7, q.y + 12, q.w - 9, if (now == i) onColor(c.t, c.acc) else c.ink);
                c.hit(.preset_row, i, q);
            }
            c.label("Press to load, hold to hear it. Undo returns to your sound.", box.x + 88, box.y + box.h - 7, box.w - 94, c.dim);
        },
    }
}
/// Saved arrangements: pick, save, rename, remove.
fn arrList(c: *const Ctx) void {
    const s = c.st();
    const rh: f32 = 19;
    const w: f32 = 232;
    const n: f32 = @floatFromInt(@as(usize, s.n_saved) + 2);
    const box = place(c, w, n * rh + 12 + 16);
    sheet(c, box);
    var y = box.y + 5;
    const std_on = std.mem.eql(u8, arrName(s), "Standard layout");
    listRow(c, .{ .x = box.x + 4, .y = y, .w = w - 8, .h = rh - 1 }, "Standard layout", std_on, .arr_reset, 0);
    y += rh;
    for (s.saved[0..s.n_saved], 0..) |*x, i| {
        const q: Rect = .{ .x = box.x + 4, .y = y, .w = w - 8 - 74, .h = rh - 1 };
        if (s.ren != null and s.ren.?.i == i) {
            const txt = s.ren.?.buf[0..s.ren.?.len];
            c.e.rect(q, c.t.surface_inset, 3, c.clip);
            c.label(txt, q.x + 7, q.y + 12.5, q.w - 12, c.ink);
            c.e.rect(.{ .x = q.x + 8 + @min(q.w - 12, c.e.measure(.micro, txt)), .y = q.y + 3, .w = 1, .h = q.h - 6 }, c.acc, 0, c.clip);
        } else listRow(c, q, x.nameOf(), x.arr.eql(&s.arr), .arr_row, i);
        c.chip(.{ .x = q.x + q.w + 3, .y = y, .w = 50, .h = rh - 1 }, "Rename", false, .arr_ren, i);
        c.chip(.{ .x = q.x + q.w + 55, .y = y, .w = 19, .h = rh - 1 }, "×", false, .arr_del, i);
        y += rh;
    }
    const full = s.n_saved == lay.max_saved;
    if (full) c.label("Eight are saved: remove one to save another", box.x + 11, y + 12.5, w - 16, c.dim) else listRow(c, .{ .x = box.x + 4, .y = y, .w = w - 8, .h = rh - 1 }, "Save this layout", false, .arr_save, 0);
    c.label("Keeps the design, sizes and places. Not the sound.", box.x + 11, box.y + box.h - 7, w - 16, c.dim);
}
pub fn listRow(c: *const Ctx, q: Rect, s: []const u8, on: bool, h: Hit, i: usize) void {
    if (on) c.box(q, c.acc, 3, .chip);
    c.label(s, q.x + 7, q.y + q.h / 2 + 3.5, q.w - 9, if (on) onColor(c.t, c.acc) else c.ink);
    c.hit(h, i, q);
}

pub fn place(c: *const Ctx, w: f32, h: f32) Rect {
    const a = c.st().pop_at;
    const f = c.full.inset(4);
    var y = a.y + a.h + 2;
    if (y + h > f.y + f.h) y = if (a.y - h - 2 >= f.y) a.y - h - 2 else f.y + @max(0, f.h - h);
    return .{ .x = std.math.clamp(a.x, f.x, @max(f.x, f.x + f.w - w)), .y = y, .w = w, .h = h };
}
pub fn sheet(c: *const Ctx, r: Rect) void {
    prim.shape(c.e, r, c.t.overlay_shadow, .{ .glow = 10, .material = .shadow }, c.clip);
    c.box(r.inset(-1), if (hud.on(c.t)) c.t.overlay_border else c.t.line_grid_bar, 6, .over);
    c.box(r, c.t.surface_raised, 5, .over);
}
fn curChoice(p: *const Params, i: usize) usize {
    if (S.dynOf(p, i)) |d| return @intFromFloat(@round(p[i] * (d.max - d.min)));
    return @intFromFloat(@max(0, p[i] - (if (i < S.n_engine) S.rows[i].min else 0)));
}

/// What is being carried, beside the pointer.
pub fn carried(v: *View, e: *draw.Emitter, full: Rect, name: []const u8, ok: bool) void {
    const t = &v.tok;
    const r: Rect = .{ .x = v.pointer[0] + 10, .y = v.pointer[1] + 6, .w = e.measure(.xs_medium, name) + 18, .h = 20 };
    e.rect(r, if (ok) t.accent else t.surface_hover, 5, full);
    e.text(.xs_medium, name, r.x + 9, r.y + 14, if (ok) onColor(t, t.accent) else t.text_primary, full);
}
/// The index of the `h` target under the pointer.
pub fn hitAt(v: *const View, h: Hit) ?usize {
    for (0..v.nodes.items.len) |k| {
        const n = v.nodes.items[v.nodes.items.len - 1 - k];
        switch (n.target) {
            .station => |x| if (x.dev == v.station.dev and hitOf(x.code) == h and n.rect.intersect(n.clip).contains(v.pointer[0], v.pointer[1])) return x.code & 0xffff,
            else => {},
        }
    }
    return null;
}

/// Over everything: the cable being pulled.
pub fn emitDrag(v: *View, e: *draw.Emitter, full: Rect) void {
    const w = switch (v.station.drag) {
        .wire => |w| w,
        .section => |w| return if (w.moved) carried(v, e, full, section_names[w.sec], if (hitAt(v, .grab)) |i| i != w.sec else false),
        .module => |w| return if (w.moved) patch.emitCarried(v, e, full, w.m),
        .route => |w| return if (w.moved) patch.emitRoute(v, e, full, w.o, .{ w.x0, w.y0 }),
        else => return,
    };
    if (v.drag != .station_drag or !w.moved) return;
    const t = &v.tok;
    const a = [2]f32{ w.x0, w.y0 };
    const b = v.pointer;
    var last = a;
    const sag = @min(60, @abs(b[0] - a[0]) * 0.25 + 12);
    for (1..25) |i| {
        const u = @as(f32, @floatFromInt(i)) / 24;
        const q = [2]f32{ a[0] + (b[0] - a[0]) * u, a[1] + (b[1] - a[1]) * u + sag * 4 * u * (1 - u) };
        e.segment(last[0], last[1], q[0], q[1], 2.5, t.modulation, full);
        last = q;
    }
    e.rect(.{ .x = b[0] - 5, .y = b[1] - 5, .w = 10, .h = 10 }, t.modulation, 5, full);
    if (dropParam(v, b[0], b[1])) |i| if (v.findNode(.{ .fx_param = .{ .dev = v.station.dev, .param = @intCast(i) } })) |nd| {
        const ok = S.canRoute(paramsOf(v) orelse return, w.src, i);
        prim.shape(e, nd.rect.inset(-1), if (ok) t.modulation else t.state_record, .{ .corner = @splat(.round), .size = @splat(4), .stroke = 1.5 }, full);
    };
}

// ------------------------------------------------------------------ input

pub fn paramsOf(v: *const View) ?*const Params {
    const f = deviceAt(v.project orelse return null, v.station.dev) orelse return null;
    return &f.dev.fx;
}
pub fn nextKey(v: *View) u64 {
    v.station.serial +%= 1;
    return (@as(u64, 0x57A7_10D5) << 32) | (@as(u64, v.station.serial) << 1) | 1;
}
pub fn set(v: *View, i: usize, x: f32, key: u64) void {
    const val = F.clampReal(S.specs[i], x);
    v.edit(.{ .set_fx_param = .{ .device = v.station.dev, .param = @intCast(i), .value = val } }, key);
}
fn release(v: *View) void {
    if (v.station.held) |h| v.req(.{ .audition = .{ .track = h.track, .key = h.key, .on = false } });
    v.station.held = null;
}
fn play(v: *View, key: u8) void {
    release(v);
    const f = deviceAt(v.project orelse return, v.station.dev) orelse return;
    v.req(.{ .audition = .{ .track = f.track, .key = key, .velocity = 0.8, .on = true } });
    v.station.held = .{ .track = f.track, .key = key };
}
/// Load factory preset `i`; browsing on is one undo step.
pub fn load(v: *View, i: usize) void {
    const cur = paramsOf(v) orelse return;
    var want: Params = undefined;
    S.presets.all[i].params(&want);
    var b: [S.n]S.Set = undefined;
    if (v.station.browse_key == 0) v.station.browse_key = nextKey(v);
    for (S.diff(cur, &want, &b)) |x| set(v, x.i, x.v, v.station.browse_key);
    v.station.cat = @intFromEnum(S.presets.all[i].cat);
    // show an effect the sound has
    if (want[S.fxType(S.fx_order[v.station.slot])] == 0) for (S.fx_order, 0..) |f, k| if (want[S.fxType(f)] != 0) {
        v.station.slot = @intCast(k);
        break;
    };
}

/// The wheel over the patch view moves it when it is larger than its place.
pub fn scrolled(v: *View, x: f32, y: f32, dx: f32, dy: f32, mods: T.Mods) bool {
    if (v.dialog != .none) return false;
    for (&v.station.pv, 0..) |*q, h| {
        if (v.station.rec_dev[h] == core.project.none or v.station.designIn(@intCast(h)) != .patch or v.station.big != null or !q.at.contains(x, y)) continue;
        switch (v.hitTest(x, y)) { // not through a list or a panel above
            .station => |c| if (hitOf(c.code) == .close or v.station.pop != .none) return false,
            .fx_param => {},
            else => return false,
        }
        if (q.size[0] <= q.at.w + 1 and q.size[1] <= q.at.h + 1) return false;
        q.pan[0] += if (mods.shift) dy + dx else dx;
        q.pan[1] += if (mods.shift) 0 else dy;
        return true;
    }
    return false;
}

/// The control under the pointer, as a cable's target.
fn dropParam(v: *const View, x: f32, y: f32) ?usize {
    return switch (v.hitTest(x, y)) {
        .fx_param => |fp| if (fp.dev == v.station.dev) fp.param else null,
        .station => |h| if (h.dev == v.station.dev) switch (hitOf(h.code)) {
            .dot => h.code & 0xffff,
            .flt_xy => S.at(v.station.scene, if (h.code & 0xffff == 0) s_.cutoff1 else s_.cutoff2),
            else => null,
        } else null,
        else => null,
    };
}
/// Connect `src` to `dst` with `depth`; the slot of the cable, new or there already.
pub fn connect(v: *View, p: *const Params, src: usize, dst: usize, depth: f32, key: u64) ?usize {
    if (!S.canRoute(p, src, dst)) return null;
    if (S.findRoute(p, src, dst)) |k| return k;
    const k = S.freeRoute(p) orelse return null;
    set(v, S.routeSrc(k), @floatFromInt(src), key);
    set(v, S.routeDst(k), @floatFromInt(dst + 1), key);
    set(v, S.routeDepth(k), depth, key);
    return k;
}

/// The node of `t` under the pointer: the patch view and its editor may both show one control.
fn nodeAt(v: *const View, t: vw.Target, x: f32, y: f32) ?vw.Node {
    var i = v.nodes.items.len;
    while (i > 0) {
        i -= 1;
        const n = v.nodes.items[i];
        if (std.meta.eql(n.target, t) and n.rect.intersect(n.clip).contains(x, y)) return n;
    }
    return v.findNode(t);
}
fn unplug(v: *View, k: usize, key: u64) void {
    set(v, S.routeSrc(k), 0, key);
    set(v, S.routeDst(k), 0, key);
    set(v, S.routeDepth(k), 0, key);
}

pub fn pointerDown(v: *View, target: anytype, x: f32, y: f32, clicks: u8) void {
    const s = &v.station;
    s.dev = target.dev;
    const p = paramsOf(v) orelse return;
    const i: usize = target.code & 0xffff;
    const h = hitOf(target.code);
    const key = nextKey(v);
    s.key = key;
    const nd = nodeAt(v, .{ .station = .{ .dev = target.dev, .code = target.code } }, x, y);
    const host: u8 = if (nd) |n| hostOf(s, target, n.rect) else 0;
    if (h != .curve and h != .curve_pt and h != .curve_tool) s.curve_pt = null;
    if (h != .arr_ren) endRename(s); // a click elsewhere keeps what was typed
    if (h != .preset_row and h != .preset_cat and h != .preset_prev and h != .preset_next) s.browse_key = 0;
    switch (h) {
        .pick, .preset => {
            s.pop = if (h == .pick) .{ .choice = @intCast(i) } else .presets;
            if (h == .preset) if (presetNow(p)) |k| {
                s.cat = @intFromEnum(S.presets.all[k].cat);
            };
            if (nd) |n| s.pop_at = n.rect;
            s.pop_host = host;
        },
        .choose => {
            const j = s.pop.choice;
            s.pop = .none;
            if (S.dynOf(p, j)) |d| set(v, j, @as(f32, @floatFromInt(i)) / @max(1, d.max - d.min), key) else set(v, j, @as(f32, @floatFromInt(i)) + (if (j < S.n_engine) S.rows[j].min else 0), key);
        },
        .close => s.pop = .none,
        .toggle => set(v, i, if (p[i] >= 0.5) 0 else 1, key),
        .sect => {
            s.big = null;
            s.first = @intCast(i);
        },
        .big => {
            const sec: Section = @enumFromInt(i);
            s.big = if (s.big == sec) null else sec;
        },
        .scene => s.scene = @intCast(i),
        .osc => s.osc = @intCast(i),
        .flt => s.flt = @intCast(i),
        .env => s.env = @intCast(i),
        .lfo => s.lfo = @intCast(i),
        .slot => s.slot = @intCast(i),
        .src => {
            s.drag = .{ .wire = .{ .src = @intCast(i), .x0 = x, .y0 = y } };
            v.drag = .station_drag;
        },
        .dot => {
            // the armed source's cable (made now if there is none), else the control's first
            var slot: ?usize = null;
            var v0: f32 = 0;
            if (s.src != 0) {
                slot = S.findRoute(p, s.src, i);
                if (slot == null) slot = connect(v, p, s.src, i, 0.01, key) else v0 = p[S.routeDepth(slot.?)];
            }
            if (slot == null) for (0..S.n_routes) |k| if (S.routeOf(p, k)) |r| if (r.dst == i) {
                slot = k;
                v0 = r.depth;
                break;
            };
            const k = slot orelse return;
            if (clicks >= 2) return set(v, S.routeSrc(k), 0, key);
            s.drag = .{ .depth = .{ .slot = @intCast(k), .x0 = x, .y0 = y, .v0 = v0 } };
            v.drag = .station_drag;
        },
        .wire => {
            if (clicks >= 2) return unplug(v, i, key);
            s.src = @intFromFloat(p[S.routeSrc(i)]);
            s.drag = .{ .depth = .{ .slot = @intCast(i), .x0 = x, .y0 = y, .v0 = p[S.routeDepth(i)] } };
            v.drag = .station_drag;
        },
        .cable => {
            s.src = @intFromFloat(p[S.routeSrc(i)]);
            s.drag = .{ .depth = .{ .slot = @intCast(i), .x0 = x, .y0 = y, .v0 = p[S.routeDepth(i)] } };
            v.drag = .station_drag;
        },
        .cable_del => {
            unplug(v, i, key);
        },
        .preset_cat => s.cat = @intCast(i),
        .preset_row => {
            load(v, i);
            play(v, S.presets.all[i].key);
            s.drag = .note;
            v.drag = .station_drag;
        },
        .preset_prev, .preset_next => {
            const n = S.presets.all.len;
            const now = presetNow(p);
            load(v, if (h == .preset_next) (if (now) |k| (k + 1) % n else 0) else (if (now) |k| (k + n - 1) % n else n - 1));
        },
        .key => {
            play(v, @intCast(i));
            s.drag = .note;
            v.drag = .station_drag;
        },
        .flt_xy => {
            s.flt = @intCast(i);
            s.drag = .{ .flt_xy = (nd orelse return).rect };
            v.drag = .station_drag;
        },
        .env_pt => {
            const b = S.at(s.scene, if (i < 4) s_.amp else s_.fenv);
            s.env = @intCast(i / 4);
            s.drag = .{ .env_pt = .{ .which = @intCast(i), .x0 = x, .y0 = y, .v0 = normOf(p, b + env_params[i % 4]), .w0 = p[b + 4] } };
            v.drag = .station_drag;
        },
        .design => {
            s.pop = .none;
            s.big = null;
            if (host == 0) s.arr.design = @intCast(i) else s.rack_design = @enumFromInt(i);
        },
        .arrs, .add => {
            s.pop = if (h == .arrs) .arrs else .add;
            s.ren = null;
            if (h == .add) s.add_to = @intCast(@min(i, 2));
            if (nd) |n| s.pop_at = n.rect;
            s.pop_host = host;
        },
        .arr_reset => {
            s.arr = .{ .design = s.arr.design };
            s.pop = .none;
        },
        .arr_row => {
            s.arr = s.saved[i].arr;
            s.pop = .none;
        },
        .arr_save => if (s.n_saved < lay.max_saved) {
            const k = s.n_saved;
            var b: [lay.max_name]u8 = undefined;
            var n = k + 1;
            const nm = while (true) : (n += 1) {
                const x_ = std.fmt.bufPrint(&b, "My layout {d}", .{n}) catch return;
                for (s.saved[0..k]) |*o| {
                    if (std.mem.eql(u8, o.nameOf(), x_)) break;
                } else break x_;
            };
            s.saved[k] = .{ .arr = s.arr };
            s.saved[k].setName(nm);
            s.n_saved += 1;
            beginRename(s, k);
        },
        .arr_ren => beginRename(s, i),
        .arr_del => {
            s.ren = null;
            for (i..s.n_saved - 1) |k| s.saved[k] = s.saved[k + 1];
            s.n_saved -= 1;
        },
        .divide => {
            if (clicks >= 2) {
                const d: lay.Arr = .{};
                switch (i) {
                    0...5 => {
                        const r0 = i / 3 * 3;
                        s.arr.cols[r0..][0..3].* = d.cols[r0..][0..3].*;
                    },
                    6 => s.arr.rows = d.rows,
                    7 => s.arr.macros = d.macros,
                    else => s.arr.inspector = d.inspector,
                }
                return;
            }
            s.drag = .{ .divide = .{ .i = @intCast(i), .x0 = x, .y0 = y } };
            v.drag = .station_drag;
        },
        .grab => {
            s.drag = .{ .section = .{ .sec = @intCast(i), .x0 = x, .y0 = y } };
            v.drag = .station_drag;
        },
        .canvas => {
            s.drag = .{ .pan = .{ .x0 = x, .y0 = y, .p0 = s.pv[host].pan } };
            v.drag = .station_drag;
        },
        .body, .mod => {
            patch.select(s, i);
            if (h == .mod) {
                s.drag = .{ .module = .{ .m = @intCast(i), .x0 = x, .y0 = y } };
                v.drag = .station_drag;
            }
        },
        .mod_del => patch.remove(v, p, i, key),
        .jack => {
            s.drag = .{ .route = .{ .o = @intCast(i), .x0 = x, .y0 = y } };
            v.drag = .station_drag;
        },
        .unroute => set(v, S.at(s.scene, s_.mix + 4 * (i / 2) + 3), if (i % 2 == 0) 2 else 0, key),
        .add_to => s.add_to = @intCast(i),
        .add_row => {
            s.pop = .none;
            patch.add(v, p, i, key);
        },
        .pad => {
            s.drag = .{ .pad = (nd orelse return).rect };
            v.drag = .station_drag;
            playing.dragPad(v, s.drag.pad, x, y);
        },
        .curve, .curve_pt, .curve_tool, .curve_shape => curve_ui.pointerDown(v, h, i, (nd orelse return).rect, x, y, clicks, host, key),
        .pad_axis => s.arr.xy[i] = (s.arr.xy[i] + 1) % S.n_macros,
    }
}
/// Attack, decay and sustain, release: the points of an envelope's picture.
const env_params = [_]usize{ 0, 2, 5, 5 };

fn beginRename(s: *State, i: usize) void {
    s.ren = .{ .i = @intCast(i) };
    const nm = s.saved[i].nameOf();
    @memcpy(s.ren.?.buf[0..nm.len], nm);
    s.ren.?.len = @intCast(nm.len);
}
fn endRename(s: *State) void {
    const r = s.ren orelse return;
    if (r.len > 0 and r.i < s.n_saved) s.saved[r.i].setName(r.buf[0..r.len]);
    s.ren = null;
}
pub fn renameKey(v: *View, key: T.Key, mods: T.Mods) void {
    const r = &v.station.ren.?;
    switch (key) {
        .escape => v.station.ren = null,
        .enter, .tab => endRename(&v.station),
        .backspace, .delete => if (mods.cmd or mods.alt) {
            r.len = 0;
        } else if (r.len > 0) {
            r.len -= 1;
            while (r.len > 0 and (r.buf[r.len] & 0xc0) == 0x80) r.len -= 1;
        },
        else => {},
    }
}
pub fn renameText(v: *View, x: []const u8) void {
    const r = &v.station.ren.?;
    for (x) |ch| if (ch < 0x20 or ch == 0x7f) return;
    if (r.len + x.len > r.buf.len) return;
    @memcpy(r.buf[r.len..][0..x.len], x);
    r.len += @intCast(x.len);
}
fn hostOf(s: *const State, target: anytype, r: Rect) u8 {
    for (0..2) |k| if (s.rec_dev[k] == target.dev) for (s.rec[k][0..s.n_rec[k]]) |q| {
        if (!q.param and q.code == target.code and @abs(q.r.x - r.x) < 1 and @abs(q.r.y - r.y) < 1) return @intCast(k);
    };
    return if (s.rec_dev[0] == target.dev) 0 else 1;
}

pub fn pointerDrag(v: *View, x: f32, y: f32, fine: bool) void {
    const s = &v.station;
    const p = paramsOf(v) orelse return;
    const k: f32 = if (fine) 0.1 else 1;
    switch (s.drag) {
        .none, .note => {},
        .wire => |*w| w.moved = w.moved or @abs(x - w.x0) + @abs(y - w.y0) > 4,
        .depth => |d| set(v, S.routeDepth(d.slot), std.math.clamp(d.v0 + ((x - d.x0) + (d.y0 - y)) / 120 * k, -1, 1), s.key),
        .flt_xy => |r| {
            const second = s.flt == 1;
            const f = 20 * std.math.pow(f32, 1000, std.math.clamp((x - r.x) / r.w, 0, 1));
            set(v, S.at(s.scene, if (second) s_.cutoff2 else s_.cutoff1), f, s.key);
            set(v, S.at(s.scene, if (second) s_.res2 else s_.res1), std.math.clamp((0.8 - (y - r.y) / r.h) / 0.65, 0, 1), s.key);
        },
        .env_pt => |d| {
            const b = S.at(s.scene, if (s.env == 0) s_.amp else s_.fenv);
            const i = b + env_params[d.which % 4];
            const dir: f32 = if (d.which % 4 == 2) -1 else 1; // the release point moves left for longer
            set(v, i, F.fromNorm(S.specs[i], std.math.clamp(d.v0 + dir * (x - d.x0) / 120 * k, 0, 1)), s.key);
            if (d.which % 4 > 0) set(v, b + 4, std.math.clamp(d.w0 + (d.y0 - y) / 90 * k, 0, 1), s.key);
        },
        inline .section, .module, .route => |*w| w.moved = w.moved or @abs(x - w.x0) + @abs(y - w.y0) > 4,
        .pan => |d| {
            const h: usize = if (s.full_at[0].contains(d.x0, d.y0) and s.rec_dev[0] != core.project.none) 0 else 1;
            s.pv[h].pan = .{ d.p0[0] + d.x0 - x, d.p0[1] + d.y0 - y };
        },
        .pad => |r| playing.dragPad(v, r, x, y),
        .steps, .curve => curve_ui.pointerDrag(v, x, y),
        .divide => |*w| {
            const i = w.i;
            w.moved = w.moved or @abs(x - w.x0) + @abs(y - w.y0) > 3;
            if (!w.moved) return; // a press alone, half of a double-click
            const r = s.rows_at;
            const f = s.full_at[0];
            switch (i) {
                0...5 => s.arr.moveCol(i, (x - r.x) / @max(1, r.w)),
                6 => s.arr.rows = std.math.clamp((y - r.y) / @max(1, r.h), 0.2, 0.8),
                7 => s.arr.macros = std.math.clamp(r.y + r.h + s.arr.macros + 5 - y, 60, 220),
                else => s.arr.inspector = std.math.clamp((f.x + f.w - x) / @max(1, f.w), 0.18, 0.55),
            }
        },
    }
    _ = p;
}

pub fn pointerUp(v: *View, x: f32, y: f32) void {
    const s = &v.station;
    switch (s.drag) {
        .wire => |w| if (!w.moved) {
            s.src = if (s.src == w.src) 0 else w.src;
        } else if (dropParam(v, x, y)) |i| if (paramsOf(v)) |p| {
            if (connect(v, p, w.src, i, 0.25, s.key) != null) s.src = w.src;
        },
        .note => release(v),
        .section => |w| if (w.moved) {
            if (hitAt(v, .grab)) |o| s.arr.swap(w.sec, @intCast(o));
        },
        .module => |w| if (w.moved) patch.drop(v, w.m),
        .route => |w| if (w.moved) patch.dropRoute(v, w.o),
        else => {},
    }
    s.drag = .none;
}

// ------------------------------------------------------------------ values (D193) and prefs (D195)

/// A value control's entry in the shared value gestures, in the station's own words and units.
pub fn valueOf(p: *const core.Project, dev: Id, i: usize) ?values.Val {
    const f = deviceAt(p, dev) orelse return null;
    if (i >= S.n) return null;
    const pr = &f.dev.fx;
    const addr: core.project.ParamAddr = .{ .owner = dev, .param = @intCast(i) };
    if (S.dynOf(pr, i)) |d| if (d.kind == .off) return null;
    const def = if (S.dynOf(pr, i)) |d| d.def else S.specs[i].def;
    return .{ .x = normOf(pr, i), .def = std.math.clamp(F.toNorm(S.specs[i], def), 0, 1), .unit = .station, .name = S.nameOf(pr, i), .addr = addr };
}
/// The parameter behind a list, a switch or a cable handle.
fn paramOfHit(p: *const core.Project, dev: Id, c: u32) ?usize {
    const i: usize = c & 0xffff;
    const f = deviceAt(p, dev) orelse return null;
    return switch (hitOf(c)) {
        .pick, .toggle => i,
        .cable, .wire => S.routeDepth(i),
        .dot => for (0..S.n_routes) |k| {
            if (S.routeOf(&f.dev.fx, k)) |r| if (r.dst == i) break S.routeDepth(k);
        } else null,
        else => null,
    };
}
pub fn valueOfHit(p: *const core.Project, dev: Id, c: u32) ?values.Val {
    var x = valueOf(p, dev, paramOfHit(p, dev, c) orelse return null) orelse return null;
    // a switch or a list is copied and pasted by name, but is not a number to reset (as everywhere:
    // two quick clicks step twice)
    if (hitOf(c) == .pick or hitOf(c) == .toggle) x.def = null;
    return x;
}
pub fn setHit(v: *View, p: *const core.Project, dev: Id, c: u32, x: f32, key: u64) void {
    const i = paramOfHit(p, dev, c) orelse return;
    v.edit(.{ .set_fx_param = .{ .device = dev, .param = @intCast(i), .value = F.clampReal(S.specs[i], x) } }, key);
}
pub fn realOf(i: usize, u: f32) f32 {
    return F.clampReal(S.specs[i], F.fromNorm(S.specs[i], u));
}
pub fn valueText(p: *const core.Project, a: core.project.ParamAddr, u: f32, buf: []u8) []const u8 {
    const f = deviceAt(p, a.owner) orelse return "";
    return S.text(&f.dev.fx, a.param, realOf(a.param, u), buf);
}

const Amount = struct { x: f64, unit: []const u8 };
/// "1.20 kHz" -> 1200 Hz, "80 ms" -> 0.08 s; null = no number.
fn amount(str: []const u8) ?Amount {
    var b: [32]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    if (std.mem.startsWith(u8, str, "\u{2212}")) {
        b[0] = '-';
        n = 1;
        i = 3;
    }
    while (i < str.len and n < b.len) : (i += 1) {
        const ch = str[i];
        if (!(std.ascii.isDigit(ch) or ch == '.' or ch == ',' or (n == 0 and (ch == '-' or ch == '+')))) break;
        if (ch == '+') continue;
        b[n] = if (ch == ',') '.' else ch;
        n += 1;
    }
    const x = std.fmt.parseFloat(f64, b[0..n]) catch return null;
    if (!std.math.isFinite(x)) return null;
    const u = std.mem.trim(u8, str[i..], " \t");
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(u, "kHz") or eq(u, "k")) return .{ .x = x * 1000, .unit = "Hz" };
    if (eq(u, "ms")) return .{ .x = x / 1000, .unit = "s" };
    return .{ .x = x, .unit = u };
}
/// What a typed or pasted text means for parameter `a`, 0..1. A name picks a choice or a note length;
/// a bare number has the unit the value shows now.
pub fn parseValue(p: *const core.Project, a: core.project.ParamAddr, str: []const u8) values.Parsed {
    const f = deviceAt(p, a.owner) orelse return .not_a_number;
    const pr = &f.dev.fx;
    const i: usize = a.param;
    var b: [64]u8 = undefined;
    const names = S.choicesOf(pr, i);
    for (names, 0..) |nm, k| if (nm.len > 0 and std.ascii.eqlIgnoreCase(nm, str)) {
        const lo: f32 = if (S.dynOf(pr, i) != null or i >= S.n_engine) 0 else S.rows[i].min;
        const x: f32 = if (S.dynOf(pr, i)) |d| @as(f32, @floatFromInt(k)) / @max(1, d.max - d.min) else @as(f32, @floatFromInt(k)) + lo;
        return .{ .ok = F.toNorm(S.specs[i], x) };
    };
    // steps fine enough to meet every note length and whole number once
    const steps = 2000;
    const at = struct {
        fn at(q: *const Params, j: usize, u: f32, bf: []u8) []const u8 {
            return S.text(q, j, realOf(j, u), bf);
        }
    }.at;
    if (S.isSynced(pr, i) or isSwitch(pr, i)) {
        for (0..steps + 1) |k| {
            const u = @as(f32, @floatFromInt(k)) / steps;
            if (std.ascii.eqlIgnoreCase(at(pr, i, u, &b), str)) return .{ .ok = u };
        }
        return .not_a_number;
    }
    if (names.len > 0) return .not_a_number;
    var want = amount(str) orelse {
        const low = at(pr, i, 0, &b); // "−∞ dB"
        return if (std.mem.eql(u8, low, str) or (std.mem.startsWith(u8, low, "\u{2212}\u{221e}") and std.ascii.startsWithIgnoreCase(str, "-inf"))) .{ .ok = 0 } else .not_a_number;
    };
    var sb: [64]u8 = undefined; // its own: the unit is read from it below
    const shown = at(pr, i, normOf(pr, i), &sb);
    if (want.unit.len == 0) if (amount(shown)) |now| {
        want.unit = if (std.mem.endsWith(u8, shown, "ms")) "s" else now.unit;
        if (std.mem.endsWith(u8, shown, "ms")) want.x /= 1000;
        if (std.mem.endsWith(u8, shown, "kHz") and want.x < 20) want.x *= 1000;
    };
    // the shown value rises (or falls) with u: find the closest step, then halve
    var best: f32 = -1;
    var last: f32 = -1;
    var err: f64 = std.math.inf(f64);
    var fits = false;
    for (0..steps + 1) |k| {
        const u = @as(f32, @floatFromInt(k)) / steps;
        const y = amount(at(pr, i, u, &b)) orelse continue;
        if (y.unit.len > 0 and want.unit.len > 0 and !std.ascii.eqlIgnoreCase(y.unit, want.unit)) continue;
        fits = true;
        if (@abs(y.x - want.x) < err) {
            err = @abs(y.x - want.x);
            best = u;
            last = u;
        } else if (@abs(y.x - want.x) == err) last = u;
    }
    if (!fits) return .wrong_unit;
    best = (best + last) / 2; // the text is rounded: the middle of all that read the same
    var d: f32 = 0.5 / @as(f32, steps);
    while (d > 1e-6) : (d /= 2) for ([_]f32{ best - d, best + d }) |u| {
        if (u < 0 or u > 1) continue;
        const y = amount(at(pr, i, u, &b)) orelse continue;
        if (@abs(y.x - want.x) < err) {
            err = @abs(y.x - want.x);
            best = u;
        }
    };
    return .{ .ok = best };
}

pub fn hashPrefs(v: *const View, h: *std.hash.Wyhash) void {
    const s = &v.station;
    h.update(std.mem.asBytes(&s.arr));
    h.update(&.{ @intFromEnum(s.rack_design), s.n_saved });
    h.update(&at8(s));
    for (s.saved[0..s.n_saved]) |*x| {
        h.update(x.nameOf());
        h.update(std.mem.asBytes(&x.arr));
    }
}
fn at8(s: *const State) [8]u8 {
    return .{ s.scene, s.osc, s.flt, s.env, s.lfo, s.slot, s.first, if (s.big) |b| @intFromEnum(b) else 255 };
}
pub fn writePrefs(v: *const View, a: std.mem.Allocator) !lay.Prefs {
    const s = &v.station;
    const out = try a.alloc(lay.Prefs.One, s.n_saved);
    for (out, s.saved[0..s.n_saved]) |*o, *x| o.* = try lay.toOne(a, x.nameOf(), &x.arr);
    return .{ .now = try lay.toOne(a, "", &s.arr), .rack = @intFromEnum(s.rack_design), .at = at8(s), .saved = out };
}
pub fn readPrefs(v: *View, q: *const lay.Prefs) void {
    const s = &v.station;
    s.arr = lay.fromOne(&q.now);
    s.rack_design = @enumFromInt(@min(q.rack, lay.design_names.len - 1));
    s.scene = @min(q.at[0], 1);
    s.osc = @min(q.at[1], 2);
    s.flt = @min(q.at[2], 2);
    s.env = @min(q.at[3], 1);
    s.lfo = @min(q.at[4], S.n_lfos - 1);
    s.slot = @min(q.at[5], S.n_fx - 1);
    s.first = @min(q.at[6], n_sections - 1);
    s.big = if (q.at[7] < n_sections) @enumFromInt(q.at[7]) else null;
    s.n_saved = 0;
    for (q.saved[0..@min(q.saved.len, lay.max_saved)]) |*o| {
        s.saved[s.n_saved] = .{ .arr = lay.fromOne(o) };
        s.saved[s.n_saved].setName(if (o.name.len > 0) o.name else "My layout");
        s.n_saved += 1;
    }
}

// ------------------------------------------------------------------ MCP tree (D13)

/// The panel's nodes: `station.param.<index>` for value controls, `station.<kind>.<n>` for the rest.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, parent: []const u8, host: u8) !void {
    const s = &v.station;
    const p = v.project orelse return;
    const f = deviceAt(p, s.rec_dev[host]) orelse return;
    const pr = &f.dev.fx;
    const P = std.fmt.bufPrint;
    var ib: [64]u8 = undefined;
    var vb: [1600]u8 = undefined;
    var nb: [96]u8 = undefined;
    var tb: [64]u8 = undefined;
    const pre0 = if (host == 0) "station" else "station_rack";
    var cables: usize = 0;
    for (0..S.n_routes) |k| cables += @intFromBool(S.routeOf(pr, k) != null);
    for (s.rec[host][0..s.n_rec[host]]) |r| {
        const i = r.code & 0xffff;
        var pb: [32]u8 = undefined; // a control on the patch canvas may show in its editor too
        const pre = if (r.canvas) try P(&pb, "{s}.canvas", .{pre0}) else pre0;
        if (r.param) {
            const sp = S.specs[r.code];
            try View.put(w, first, filter, .{ .id = try P(&ib, "{s}.param.{d}", .{ pre, r.code }), .parent = parent, .role = "slider", .name = S.label(pr, r.code, &nb), .rect = r.r, .visible = true, .value = try P(&vb, "{{\"current\":{d:.4},\"real\":{d:.4},\"min\":{d},\"max\":{d},\"display\":\"{s}\"}}", .{ normOf(pr, r.code), pr[r.code], sp.min, sp.max, S.text(pr, r.code, pr[r.code], &tb) }), .actions = "[\"click\",\"drag\",\"scroll\",\"double_click\"]" });
            continue;
        }
        const h = hitOf(r.code);
        const name: []const u8 = switch (h) {
            .pick, .toggle => S.label(pr, i, &nb),
            .choose => if (s.pop == .choice) S.choicesOf(pr, s.pop.choice)[i] else "",
            .sect, .big => section_names[i],
            .src => S.sources[i].name,
            .dot => try P(&nb, "Cable depth of {s}", .{S.label(pr, i, &tb)}),
            .design => lay.design_names[i],
            .arrs => "Panel layouts",
            .arr_row, .arr_ren, .arr_del => s.saved[@min(i, lay.max_saved - 1)].nameOf(),
            .grab => section_names[i],
            .mod, .mod_del, .body => patch.title(pr, i),
            .add_row => patch.addName(i),
            .cable, .cable_del, .wire => S.label(pr, S.routeDepth(i), &nb),
            .preset => "Presets",
            .preset_row => S.presets.all[i].name,
            .preset_cat => std.meta.tags(S.presets.Cat)[i].label(),
            .slot => S.rows[S.fxType(S.fx_order[i])].name,
            .curve => "LFO curve",
            .curve_pt => try P(&nb, "Point {d}", .{(i & 0xff) + 1}),
            .curve_tool => curve_ui.toolName(i),
            .curve_shape => core.project.curve_presets[@min(i, core.project.curve_presets.len - 1)].name,
            else => @tagName(h),
        };
        const val: []const u8 = switch (h) {
            .pick => try P(&vb, "{{\"display\":\"{s}\"}}", .{S.text(pr, i, pr[i], &tb)}),
            .toggle => if (pr[i] >= 0.5) "{\"on\":true}" else "{\"on\":false}",
            .curve => blk: {
                var cw: std.Io.Writer = .fixed(&vb);
                try curve_ui.writeValue(v, &cw, f.dev.id, i >> 8);
                break :blk cw.buffered();
            },
            .cable, .wire => try P(&vb, "{{\"depth\":{d:.3}}}", .{pr[S.routeDepth(i)]}),
            .preset => try P(&vb, "{{\"preset\":\"{s}\",\"cables\":{d},\"device\":{d},\"live\":{},\"armed\":\"{s}\",\"design\":\"{t}\",\"layout\":\"{s}\"}}", .{ if (presetNow(pr)) |k| S.presets.all[k].name else "", cables, f.dev.id, s.live, S.sources[s.src].name, s.designIn(host), arrName(s) }),
            else => "",
        };
        try View.put(w, first, filter, .{ .id = try P(&ib, "{s}.{s}.{d}", .{ pre, @tagName(h), i }), .parent = parent, .role = "button", .name = name, .rect = r.r, .visible = true, .value = val, .actions = switch (h) {
            .src, .dot, .cable, .wire, .flt_xy, .env_pt, .divide, .grab, .mod, .jack, .canvas, .pad, .curve => "[\"click\",\"drag\"]",
            .curve_pt => "[\"drag\",\"double_click\"]",
            else => "[\"click\"]",
        } });
    }
}

// ------------------------------------------------------------------ tests

test "station panel: names are short and every section's parameters exist" {
    var p = F.defaults(.station);
    try std.testing.expectEqualStrings("Cutoff", short(&p, S.at(0, s_.cutoff1)));
    try std.testing.expectEqualStrings("Rate", short(&p, S.lfoAt(0, 0, 1)));
    try std.testing.expectEqualStrings("Rate", short(&p, S.lfoAt(1, 7, 1)));
    try std.testing.expectEqualStrings("Attack", short(&p, S.at(0, s_.amp)));
    try std.testing.expectEqualStrings("Detune", short(&p, S.oscParam(0, 0, 5)));
    try std.testing.expectEqualStrings("Send 1", short(&p, S.at(1, s_.send)));
    try std.testing.expect(presetNow(&p) == null);
    S.presets.all[3].params(&p);
    try std.testing.expectEqual(@as(?usize, 3), presetNow(&p));
}

test "station panel: the FFT puts a sine in its bin" {
    var re: [256]f32 = undefined;
    var im: [256]f32 = @splat(0);
    for (&re, 0..) |*y, i| y.* = @sin(std.math.tau * 10 * @as(f32, @floatFromInt(i)) / 256);
    fft(&re, &im);
    for (0..128) |k| {
        const m = @sqrt(re[k] * re[k] + im[k] * im[k]);
        if (k == 10) try std.testing.expectApproxEqAbs(@as(f32, 128), m, 0.1) else try std.testing.expect(m < 0.1);
    }
}

test "station panel: a filter's curve is where its type says" {
    try std.testing.expect(response(2, 1000, 0, 100) > -1 and response(2, 1000, 0, 10_000) < -40);
    try std.testing.expect(response(4, 1000, 0, 100) < -30 and response(4, 1000, 0, 10_000) > -1);
    try std.testing.expect(response(7, 1000, 0, 1000) < -60);
}
