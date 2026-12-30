//! Reverb panel (D61: close visual match to the Pro-R 2 layout and feel).
//!
//! - Top strip: the main knobs, **Space** big in the centre with its decay time in yellow,
//!   Mix at the far right; Style (Modern / Vintage / Plate) at the left; Freeze, Auto Gate and
//!   Wet Only as buttons.
//! - The display fills the rest: frequency grid, the **blue decay-rate EQ** curve with its blue
//!   percent scale on the left (and the effective decay — room + Brightness — as a thin blue
//!   line), the **yellow post-EQ** curve with its dB scale on the right, the **white live
//!   spectrum** of the wet output and **soft yellow decay trails** that fall at each
//!   frequency's decay rate. Blue handles move the decay bands (wheel on the mid band = Q);
//!   yellow handles move the post-EQ cuts and shelves.
//! - Bottom bar: decay readout, wet / duck / gate meters, Gate Hold, Decay Mid Q, Output.
//!
//! Every edit is a `set_fx_param` (coalesced per drag). Knobs drag vertically (Shift = fine),
//! wheel nudges, double-click resets. D36: nothing animates — the spectrum and trails are live
//! data (the trails age with the audio clock, so a stopped transport freezes them). D57: knobs
//! and handles light up on hover and press, cursors from `states_ui`. MCP tree ids:
//! `device_panel.device.<id>.knob.<param>`, `.display`, `.handle.<name>`, `.style.<n>`,
//! `.freeze`, `.gate`, `.wet_only`, `.predelay_sync`.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const T = @import("types.zig");
const pui = @import("params_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const LK = vw.LK;
const Rect = draw.Rect;
const Id = core.Id;
const F = core.fx;
const R = core.fx.reverb;

const skin = @import("skin.zig");

/// Theme-adaptive Pro-R-style palette: preserves the signature Pro-R 2 slate/blue/gold look on
/// dark themes while adapting cleanly to light themes (Studio Light, Win 3.11, Warm Paper,
/// Swiss Grid) with ≥ 4.5:1 contrast on every label, curve, and readout.
const Palette = struct {
    panel: tk.Rgba,
    display: tk.Rgba,
    border: tk.Rgba,
    grid: tk.Rgba,
    grid_strong: tk.Rgba,
    decay: tk.Rgba,
    decay_dim: tk.Rgba,
    post: tk.Rgba,
    trail: tk.Rgba,
    spectrum: tk.Rgba,
    knob_face: tk.Rgba,
    knob_face_hot: tk.Rgba,
    knob_track: tk.Rgba,
    knob_ring_bg: tk.Rgba,
    label: tk.Rgba,
    value: tk.Rgba,
    time: tk.Rgba,
    freeze: tk.Rgba,
    tooltip_bg: tk.Rgba,
    tooltip_fg: tk.Rgba,
};

pub fn paletteOf(t: *const tk.Tokens) Palette {
    if (t.look.light) {
        const panel = t.surface_panel;
        const display = t.surface_inset;
        const decay = skin.legibleAt(t, tk.rgba(22, 102, 210, 255), display, 4.5);
        const post = skin.legibleAt(t, tk.rgba(168, 96, 0, 255), display, 4.5);
        const time = skin.legibleAt(t, tk.rgba(155, 86, 0, 255), panel, 4.5);
        const freeze = skin.legibleAt(t, tk.rgba(12, 118, 168, 255), panel, 4.5);
        return .{
            .panel = panel,
            .display = display,
            .border = t.line_grid,
            .grid = tk.withAlpha(t.text_primary, 24),
            .grid_strong = tk.withAlpha(t.text_primary, 58),
            .decay = decay,
            .decay_dim = tk.withAlpha(decay, 145),
            .post = post,
            .trail = tk.withAlpha(post, 54),
            .spectrum = tk.withAlpha(t.text_primary, 215),
            .knob_face = t.surface_raised,
            .knob_face_hot = t.surface_hover,
            .knob_track = tk.withAlpha(t.text_primary, 42),
            .knob_ring_bg = tk.withAlpha(t.text_primary, 36),
            .label = skin.legibleAt(t, t.text_secondary, panel, 4.5),
            .value = skin.legibleAt(t, t.text_primary, panel, 4.5),
            .time = time,
            .freeze = freeze,
            .tooltip_bg = tk.withAlpha(t.surface_raised, 242),
            .tooltip_fg = skin.legibleAt(t, t.text_primary, t.surface_raised, 4.5),
        };
    }
    // Dark themes: Pro-R 2 slate/blue/gold look, softly harmonized with the active dark surface
    const panel = tk.mix(tk.rgba(24, 32, 45, 255), t.surface_panel, 0.25);
    const display = tk.mix(tk.rgba(14, 20, 31, 255), t.surface_inset, 0.25);
    const decay = skin.legibleAt(t, tk.rgba(70, 160, 255, 255), display, 4.5);
    const post = skin.legibleAt(t, tk.rgba(255, 210, 70, 255), display, 4.5);
    return .{
        .panel = panel,
        .display = display,
        .border = tk.rgba(255, 255, 255, 24),
        .grid = tk.rgba(255, 255, 255, 18),
        .grid_strong = tk.rgba(255, 255, 255, 42),
        .decay = decay,
        .decay_dim = tk.withAlpha(decay, 120),
        .post = post,
        .trail = tk.rgba(255, 205, 90, 52),
        .spectrum = tk.rgba(236, 241, 250, 215),
        .knob_face = tk.rgba(44, 56, 74, 255),
        .knob_face_hot = tk.rgba(56, 71, 94, 255),
        .knob_track = tk.rgba(255, 255, 255, 38),
        .knob_ring_bg = tk.rgba(0, 0, 0, 90),
        .label = skin.legibleAt(t, tk.rgba(170, 184, 204, 255), panel, 4.5),
        .value = tk.rgba(226, 232, 242, 255),
        .time = skin.legibleAt(t, tk.rgba(255, 210, 70, 255), panel, 4.5),
        .freeze = skin.legibleAt(t, tk.rgba(110, 200, 255, 255), panel, 4.5),
        .tooltip_bg = tk.rgba(10, 14, 22, 225),
        .tooltip_fg = tk.rgba(236, 241, 250, 255),
    };
}

pub const knob_row_h: f32 = 96;
/// A short device panel (the default rack height) gets a compact strip so the display keeps
/// most of the height; drag the panel taller for full Pro-R proportions.
pub const knob_row_compact_h: f32 = 60;
pub const compact_below: f32 = 320;
pub const bottom_h: f32 = 18;

/// Decay-rate scale: 12.5 % … 400 % (log), 100 % at 3/5 of the height from the bottom.
const rate_lo = 0.125;
const rate_hi = 4.0;
/// Post-EQ scale ±18 dB; spectrum −90 … 0 dBFS.
const post_range: f32 = 18;
const spec_lo: f32 = -90;

pub const Handle = enum(u8) { decay_low, decay_mid, decay_high, post_lc, post_hc, post_low, post_high };
const handle_names = [_][]const u8{ "decay_low", "decay_mid", "decay_high", "post_low_cut", "post_high_cut", "post_low_shelf", "post_high_shelf" };

fn rateY(g: Rect, r: f32) f32 {
    const u = @log(std.math.clamp(r, rate_lo, rate_hi) / rate_lo) / @log(rate_hi / rate_lo);
    return g.y + g.h * (1 - u);
}
fn yRate(g: Rect, y: f32) f32 {
    const u = std.math.clamp(1 - (y - g.y) / g.h, 0, 1);
    return rate_lo * std.math.pow(f32, rate_hi / rate_lo, u);
}
fn postY(g: Rect, db: f32) f32 {
    return g.y + g.h * (0.5 - std.math.clamp(db, -post_range * 1.4, post_range * 1.4) / (2 * post_range));
}
fn yPost(g: Rect, y: f32) f32 {
    return std.math.clamp((0.5 - (y - g.y) / g.h) * 2 * post_range, -post_range, post_range);
}
fn specY(g: Rect, db: f32) f32 {
    const u = std.math.clamp((db - spec_lo) / -spec_lo, 0, 1);
    return g.y + g.h * (1 - u);
}
fn fx01(f: f64) f32 {
    return @floatCast(@log(@max(f, 1) / 20.0) / @log(1000.0));
}

fn viewOf(v: *const View, dev: Id) ?*const T.ReverbView {
    for (v.status.reverb) |*r| if (r.dev == dev) return r;
    return null;
}

fn grOf(v: *const View, dev: Id) [3]f32 {
    for (v.status.fx_gr) |g| if (g.dev == dev) return g.gr;
    return .{ -120, 0, 0 };
}

// ------------------------------------------------------------------ knobs

const KnobCtx = struct {
    t: ?*const tk.Tokens = null,
    u: f32,
    bipolar: bool,
    big: bool,
    hot: bool,
    pressed: bool,
    bypass: bool,
    /// Space: the decay time label drawn inside.
    time: []const u8 = "",
    sub: []const u8 = "",
    /// Compact strip: the value is drawn on the knob while hovered or pressed.
    value: []const u8 = "",
};

/// Pro-R-style rotary: round face, a 270° track of dots with the value arc lit, a pointer.
/// Honours all StyleOverride knob styles (.dial, .wedge, .disc, .field, .slider) when set.
fn drawKnob(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const KnobCtx = @ptrCast(@alignCast(ctx));
    const t = c.t orelse &tk.defaults();
    if (t.look.control.knob != .ring) return drawDial(t, c, e, r, clip);
    const pal = paletteOf(t);
    const d = @min(r.w, r.h);
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const face = Rect{ .x = cx - d * 0.36, .y = cy - d * 0.36, .w = d * 0.72, .h = d * 0.72 };
    e.rect(face.inset(-2), pal.knob_ring_bg, d * 0.38, clip);
    e.rect(face, if (c.hot or c.pressed) pal.knob_face_hot else pal.knob_face, d * 0.36, clip);
    const arc = if (c.bypass) tk.withAlpha(pal.decay, 90) else if (c.pressed) pal.value else pal.decay;
    const n: usize = if (c.big) 44 else 28;
    const rad = d * 0.45;
    const dot: f32 = if (c.big) 3.2 else 2.6;
    const ub: f32 = if (c.bipolar) 0.5 else 0;
    const lo = @min(ub, c.u);
    const hi = @max(ub, c.u);
    for (0..n) |i| {
        const ui: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
        const a = (-0.75 + 1.5 * ui) * std.math.pi;
        const x = cx + @sin(a) * rad;
        const y = cy - @cos(a) * rad;
        const lit = ui >= lo - 0.5 / @as(f32, @floatFromInt(n)) and ui <= hi + 0.5 / @as(f32, @floatFromInt(n));
        e.rect(.{ .x = x - dot / 2, .y = y - dot / 2, .w = dot, .h = dot }, if (lit) arc else pal.knob_track, dot / 2, clip);
    }
    // pointer
    const a = (-0.75 + 1.5 * std.math.clamp(c.u, 0, 1)) * std.math.pi;
    var k: f32 = 0.12;
    while (k <= 0.32) : (k += 0.04) {
        const x = cx + @sin(a) * d * k;
        const y = cy - @cos(a) * d * k;
        e.rect(.{ .x = x - 1.5, .y = y - 1.5, .w = 3, .h = 3 }, pal.value, 1.5, clip);
    }
    if (c.value.len > 0 and (c.hot or c.pressed)) {
        const w = e.measure(.micro, c.value);
        e.rect(.{ .x = cx - w / 2 - 3, .y = cy - 6, .w = w + 6, .h = 12 }, pal.tooltip_bg, 2, clip);
        e.text(.micro, c.value, cx - w / 2, cy + 3.5, pal.tooltip_fg, clip);
    }
    if (c.time.len > 0) {
        const w = e.measure(.xs_medium, c.time);
        e.text(.xs_medium, c.time, cx - w / 2, cy + d * 0.2, pal.time, clip);
        if (c.sub.len > 0) {
            const w2 = e.measure(.micro, c.sub);
            e.text(.micro, c.sub, cx - w2 / 2, cy + d * 0.2 + 11, pal.label, clip);
        }
    }
}

/// D76 Console / StyleOverride knob: delegates to `skin.dial` (handles .dial, .field, .slider, .wedge, .disc).
fn drawDial(t: *const tk.Tokens, c: *const KnobCtx, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const pal = paletteOf(t);
    const d = @min(r.w, r.h);
    const neon = if (t.look.skinned()) t.look.neon(.reverb) else pal.decay;
    skin.dial(e, t, r, c.u, neon, .{ .bipolar = c.bipolar, .hot = c.hot, .pressed = c.pressed, .disabled = c.bypass }, clip);
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    if (c.value.len > 0 and (c.hot or c.pressed)) {
        const w = e.measure(.micro, c.value);
        e.rect(.{ .x = cx - w / 2 - 3, .y = cy - 6, .w = w + 6, .h = 12 }, pal.tooltip_bg, 2, clip);
        e.text(.micro, c.value, cx - w / 2, cy + 3.5, pal.tooltip_fg, clip);
    }
    if (c.time.len > 0) {
        const h = @max(8, d * 0.13);
        const w = skin.readoutWidth(t, e, h, c.time);
        _ = skin.readout(e, t, cx - w / 2, cy + d * 0.08, h, c.time, if (t.look.skinned()) neon else pal.time, clip);
        if (c.sub.len > 0) {
            const w2 = e.measure(.micro, c.sub);
            e.text(.micro, c.sub, cx - w2 / 2, cy + d * 0.08 + h + 10, pal.label, clip);
        }
    }
}

fn knob(v: *View, dev: *const core.Device, did: []const u8, param: u32, label: []const u8, size_full: f32, extra: struct { time: []const u8 = "", sub: []const u8 = "" }) void {
    const size = if (v.rv_compact) @round(size_full * 0.66) else size_full;
    const pal = paletteOf(&v.tok);
    const k = &v.lk;
    const s = F.specs(.reverb)[param];
    const x = dev.fx[param];
    const addr: core.ParamAddr = .{ .owner = dev.id, .param = param };
    const u = if (pui.live(v, addr)) |lv| lv.value else F.toNorm(s, x);
    var buf: [32]u8 = undefined;
    const disp = F.format(.reverb, param, x, &buf);
    const target: vw.Target = .{ .rv_knob = .{ .dev = dev.id, .param = param } };
    const hot = std.meta.eql(v.hover, target);
    const pressed = std.meta.eql(v.pressed, target);
    const big = size_full > 60;
    k.box(.{ .w = .fixed, .wv = @max(size + 8, 52), .h = .grow, .dir = .column, .cross = .center, .gap = 1 });
    defer k.end();
    k.text(label, .{ .face = .micro, .color = if (hot) pal.value else pal.label });
    k.leaf(.{
        .id = k.fmt("{s}.knob.{s}", .{ did, knobId(param) }),
        .tag = target,
        .role = "knob",
        .name = s.name,
        .value = k.fmt("{{\"current\":{d:.4},\"real\":{d:.4},\"min\":{d},\"max\":{d},\"unit\":\"{s}\",\"display\":\"{s}\"}}", .{ u, x, s.min, s.max, s.unit, disp }),
        .actions = "[\"drag\",\"scroll\",\"double_click\"]",
        .w = .fixed,
        .wv = size,
        .h = .fixed,
        .hv = size,
        .custom = drawKnob,
        .custom_ctx = k.keep(KnobCtx, .{ .t = &v.tok, .u = u, .bipolar = s.min < 0, .big = big, .hot = hot, .pressed = pressed, .bypass = dev.bypass, .time = extra.time, .sub = if (v.rv_compact) "" else extra.sub, .value = if (v.rv_compact and !big) k.fmt("{s}", .{disp}) else "" }),
    });
    if (!big and !v.rv_compact) k.textOpts(k.fmt("{s}", .{disp}), .{ .face = .micro, .color = if (hot or pressed) pal.value else pal.label }, .{ .value_of = target });
}

fn knobId(param: u32) []const u8 {
    return switch (param) {
        R.space => "space",
        R.decay_rate => "decay_rate",
        R.predelay => "predelay",
        R.predelay_offset => "predelay_offset",
        R.character => "character",
        R.thickness => "thickness",
        R.distance => "distance",
        R.brightness => "brightness",
        R.width => "width",
        R.ducking => "ducking",
        R.mix => "mix",
        R.output => "output",
        R.gate_hold => "gate_hold",
        R.eq_mid_q => "decay_mid_q",
        else => "param",
    };
}

fn chipBtn(v: *View, did: []const u8, id: []const u8, name: []const u8, target: vw.Target, label: []const u8, on: bool, color: tk.Rgba, w: f32) void {
    const t = &v.tok;
    const k = &v.lk;
    wg.button(k, t, LK.Opts{
        .id = k.fmt("{s}.{s}", .{ did, id }),
        .tag = target,
        .role = "toggle",
        .name = name,
        .states = k.fmt(",\"checked\":{}", .{on}),
        .actions = "[\"click\"]",
        .w = .fixed,
        .wv = w,
        .h = .fixed,
        .hv = 16,
    }, label, on, if (t.look.skinned()) t.look.neon(.reverb) else color);
}

// ------------------------------------------------------------------ display

const DispCtx = struct { v: *View, dev: *const core.Device, rv: ?*const T.ReverbView, fs: f64 };

fn line(e: *draw.Emitter, g: Rect, xs: []const f32, ys: []const f32, c: tk.Rgba, w: f32) void {
    // linear interpolation between the points in ~1.5 px steps, each step a short box (the
    // renderer draws boxes): smooth at any width
    var i: usize = 1;
    while (i < xs.len) : (i += 1) {
        const x0 = xs[i - 1];
        const x1 = xs[i];
        const n: usize = @max(1, @as(usize, @intFromFloat(@ceil((x1 - x0) / 1.5))));
        var py = ys[i - 1];
        for (1..n + 1) |k| {
            const u = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
            const px = x0 + (x1 - x0) * (u - 1 / @as(f32, @floatFromInt(n)));
            const ny = ys[i - 1] + (ys[i] - ys[i - 1]) * u;
            e.rect(.{ .x = px - w / 2, .y = @min(py, ny) - w / 2, .w = (x1 - x0) / @as(f32, @floatFromInt(n)) + w, .h = @abs(ny - py) + w }, c, w / 2, g);
            py = ny;
        }
    }
}

/// Filled area between a curve and a level, in ~2 px columns.
fn fill(e: *draw.Emitter, g: Rect, xs: []const f32, ys: []const f32, level: f32, c: tk.Rgba) void {
    var i: usize = 1;
    while (i < xs.len) : (i += 1) {
        const x0 = xs[i - 1];
        const x1 = xs[i];
        const n: usize = @max(1, @as(usize, @intFromFloat(@ceil((x1 - x0) / 2))));
        for (0..n) |k| {
            const u = (@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(n));
            const y = ys[i - 1] + (ys[i] - ys[i - 1]) * u;
            const cw = (x1 - x0) / @as(f32, @floatFromInt(n));
            e.rect(.{ .x = x0 + cw * @as(f32, @floatFromInt(k)), .y = @min(y, level), .w = cw + 0.3, .h = @abs(y - level) }, c, 0, g);
        }
    }
}

fn drawDisplay(ctx: ?*const anyopaque, e: *draw.Emitter, g: Rect, clip: Rect) void {
    const c: *const DispCtx = @ptrCast(@alignCast(ctx));
    const v = c.v;
    if (v.tok.look.skinned()) return drawDisplayConsole(c, e, g, clip);
    const pal = paletteOf(&v.tok);
    const sc = 1 / v.scale;
    e.rect(g, pal.display, 3, clip);
    // Crisp 1 px frame around the display well (essential on light themes)
    if (g.w > 2 and g.h > 2) {
        e.rect(.{ .x = g.x, .y = g.y, .w = g.w, .h = sc }, pal.border, 0, clip);
        e.rect(.{ .x = g.x, .y = g.y + g.h - sc, .w = g.w, .h = sc }, pal.border, 0, clip);
        e.rect(.{ .x = g.x, .y = g.y, .w = sc, .h = g.h }, pal.border, 0, clip);
        e.rect(.{ .x = g.x + g.w - sc, .y = g.y, .w = sc, .h = g.h }, pal.border, 0, clip);
    }
    var buf: [16]u8 = undefined;
    // frequency grid
    const freqs = [_]f64{ 50, 100, 200, 500, 1000, 2000, 5000, 10000 };
    const labels = [_][]const u8{ "50", "100", "200", "500", "1k", "2k", "5k", "10k" };
    const grid_lab = skin.legibleAt(&v.tok, pal.label, pal.display, 4.5);
    for (freqs, labels) |f, lab| {
        const x = vw.graphX(g, f);
        e.rect(.{ .x = x, .y = g.y, .w = sc, .h = g.h }, pal.grid, 0, g);
        e.text(.micro, lab, x + 3, g.y + g.h - 4, grid_lab, g);
    }
    // left: decay-rate scale (blue %), right: post-EQ scale (gold/amber dB)
    const rates = [_]f32{ 0.125, 0.25, 0.5, 1, 2, 4 };
    const roomy = g.h > 120; // a short display labels only every other line
    for (rates, 0..) |r, ri| {
        const y = rateY(g, r);
        e.rect(.{ .x = g.x, .y = y, .w = g.w, .h = sc }, if (r == 1) pal.grid_strong else pal.grid, 0, g);
        if (!roomy and ri % 2 == 0) continue;
        const lab = if (r < 0.2) "12.5%" else std.fmt.bufPrint(&buf, "{d:.0}%", .{r * 100}) catch "";
        e.text(.micro, lab, g.x + 3, y + (if (ri == rates.len - 1) @as(f32, 10) else -2), pal.decay, clip);
    }
    var db: f32 = -post_range;
    while (db <= post_range) : (db += if (roomy) 6 else 12) {
        const y = postY(g, db);
        const s = std.fmt.bufPrint(&buf, "{d:.0}", .{db}) catch "";
        e.text(.micro, s, g.x + g.w - e.measure(.micro, s) - 3, y + 3, pal.post, clip);
    }
    const rv = c.rv orelse return;
    const n = T.reverb_bins;
    var xs: [n]f32 = undefined;
    for (&xs, 0..) |*x, i| x.* = g.x + g.w * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
    var ys: [n]f32 = undefined;
    // decay trails (warm shaded area + crisp crest) and the live spectrum
    if (rv.live) {
        for (&ys, 0..) |*y, i| y.* = specY(g, rv.trail_db[i]);
        fill(e, g, &xs, &ys, g.y + g.h, pal.trail);
        line(e, g, &xs, &ys, tk.withAlpha(pal.post, if (v.tok.look.light) 115 else 90), 1.0);
        for (&ys, 0..) |*y, i| y.* = specY(g, rv.spec_db[i]);
        line(e, g, &xs, &ys, pal.spectrum, 1.3);
    }
    const dim = c.dev.bypass;
    // effective decay (room + Brightness + EQ), thin
    for (&ys, 0..) |*y, i| y.* = rateY(g, rv.decay_eff[i]);
    line(e, g, &xs, &ys, pal.decay_dim, 1.3);
    // post-EQ (gold / rich amber)
    for (&ys, 0..) |*y, i| y.* = postY(g, rv.post_db[i]);
    line(e, g, &xs, &ys, if (dim) tk.withAlpha(pal.post, 90) else pal.post, 2.0);
    // decay-rate EQ (blue) with a fill to 100 %
    const y100 = rateY(g, 1);
    for (&ys, 0..) |*y, i| y.* = rateY(g, rv.decay_eq[i]);
    fill(e, g, &xs, &ys, y100, tk.withAlpha(pal.decay, if (v.tok.look.light) 42 else 38));
    line(e, g, &xs, &ys, if (dim) tk.withAlpha(pal.decay, 90) else pal.decay, 2.2);
}

/// D76 Console: the same display as an instrument well — the live spectrum as LED cells, the
/// decay trails as faint terrain, the decay-rate EQ as Reverb's glowing dotted curve over a cell
/// fill to 100 %, the post-EQ as a thin white line.
fn drawDisplayConsole(c: *const DispCtx, e: *draw.Emitter, g: Rect, clip: Rect) void {
    const prim = @import("prim.zig");
    const v = c.v;
    const t = &v.tok;
    const l = &t.look;
    const W = skin.well(t, l.neon(.reverb));
    // on a neon field (Field) the data is ink and the "neon" lines are the white curve colour
    const neon = if (W.field) W.data else l.neon(.reverb);
    const sc = 1 / v.scale;
    skin.wellRect(e, t, g, W, clip);
    var buf: [16]u8 = undefined;
    const freqs = [_]f64{ 50, 100, 200, 500, 1000, 2000, 5000, 10000 };
    const labels = [_][]const u8{ "50", "100", "200", "500", "1K", "2K", "5K", "10K" };
    for (freqs, labels) |f, lab| {
        const x = vw.graphX(g, f);
        e.rect(.{ .x = x, .y = g.y, .w = sc, .h = g.h }, tk.withAlpha(W.grid, 140), 0, g);
        e.text(.micro, lab, x + 3, g.y + g.h - 4, W.label, g);
    }
    const rates = [_]f32{ 0.125, 0.25, 0.5, 1, 2, 4 };
    const roomy = g.h > 120;
    for (rates, 0..) |r, ri| {
        const y = rateY(g, r);
        e.rect(.{ .x = g.x, .y = y, .w = g.w, .h = sc }, if (r == 1) tk.withAlpha(neon, 70) else tk.withAlpha(W.grid, 140), 0, g);
        if (!roomy and ri % 2 == 0) continue;
        const lab = if (r < 0.2) "12.5%" else std.fmt.bufPrint(&buf, "{d:.0}%", .{r * 100}) catch "";
        e.text(.micro, lab, g.x + 3, y + (if (ri == rates.len - 1) @as(f32, 10) else -2), tk.withAlpha(neon, 200), clip);
    }
    var db: f32 = -post_range;
    while (db <= post_range) : (db += if (roomy) 6 else 12) {
        const s = std.fmt.bufPrint(&buf, "{d:.0}", .{db}) catch "";
        e.text(.micro, s, g.x + g.w - e.measure(.micro, s) - 3, postY(g, db) + 3, W.label, clip);
    }
    const rv = c.rv orelse return;
    const n = T.reverb_bins;
    var ys: [n]f32 = undefined;
    const N = struct {
        fn f(gg: Rect, y: f32) f32 {
            return (y - gg.y) / gg.h;
        }
    }.f;
    if (rv.live) {
        for (&ys, 0..) |*y, i| y.* = N(g, specY(g, rv.trail_db[i]));
        prim.plot(e, g, &ys, tk.withAlpha(neon, 60), .{ .mode = .fill, .fill = 0.5, .no_line = true }, clip);
        for (&ys, 0..) |*y, i| y.* = N(g, specY(g, rv.spec_db[i]));
        skin.data(e, t, g, &ys, if (W.field) tk.withAlpha(W.data, 200) else tk.withAlpha(W.curve, 200), l.viz.spectrum, l.viz.cell, clip);
    }
    const dim = c.dev.bypass;
    for (&ys, 0..) |*y, i| y.* = N(g, rateY(g, rv.decay_eff[i]));
    prim.plot(e, g, &ys, tk.withAlpha(neon, 110), .{ .width = 1 }, clip);
    for (&ys, 0..) |*y, i| y.* = N(g, postY(g, rv.post_db[i]));
    prim.plot(e, g, &ys, if (dim) W.label else W.curve, .{ .width = 1.5 }, clip);
    for (&ys, 0..) |*y, i| y.* = N(g, rateY(g, rv.decay_eq[i]));
    skin.curve(e, t, g, &ys, if (dim) tk.withAlpha(neon, 110) else neon, l.viz.curve, clip);
}

fn handlePos(dev: *const core.Device, h: Handle) [2]f32 {
    const x = &dev.fx;
    const ry = struct {
        fn f(r: f32) f32 {
            return 1 - @log(std.math.clamp(r, rate_lo, rate_hi) / rate_lo) / @log(rate_hi / rate_lo);
        }
    }.f;
    const py = struct {
        fn f(db: f32) f32 {
            return 0.5 - db / (2 * post_range);
        }
    }.f;
    return switch (h) {
        .decay_low => .{ fx01(x[R.eq_low_hz]), ry(x[R.eq_low]) },
        .decay_mid => .{ fx01(x[R.eq_mid_hz]), ry(x[R.eq_mid]) },
        .decay_high => .{ fx01(x[R.eq_high_hz]), ry(x[R.eq_high]) },
        .post_lc => .{ fx01(@max(x[R.post_lc], 20)), py(if (x[R.post_lc] > 20.5) -6 else 0) },
        .post_hc => .{ fx01(@min(x[R.post_hc], 20000)), py(if (x[R.post_hc] < 19999) -6 else 0) },
        .post_low => .{ fx01(250), py(x[R.post_low]) },
        .post_high => .{ fx01(4000), py(x[R.post_high]) },
    };
}

const HCtx = struct { color: tk.Rgba, bg: tk.Rgba, fg: tk.Rgba, hot: bool, pressed: bool, label: []const u8 };

fn drawHandle(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const HCtx = @ptrCast(@alignCast(ctx));
    const s: f32 = if (c.hot or c.pressed) 13 else 11;
    const hr = Rect{ .x = r.x + (r.w - s) / 2, .y = r.y + (r.h - s) / 2, .w = s, .h = s };
    if (c.hot or c.pressed) e.rect(hr.inset(-3), tk.withAlpha(c.color, 70), s / 2 + 3, clip);
    e.rect(hr, c.color, s / 2, clip);
    e.rect(hr.inset(2.5), tk.withAlpha(c.bg, if (c.pressed) 80 else 180), s / 2 - 2.5, clip);
    if (c.hot or c.pressed) {
        const lw = e.measure(.micro, c.label);
        e.rect(.{ .x = hr.x + s + 2, .y = hr.y + s / 2 - 6.5, .w = lw + 6, .h = 13 }, c.bg, 2, clip);
        e.text(.micro, c.label, hr.x + s + 5, hr.y + s / 2 + 3.5, c.fg, clip);
    }
}

// ------------------------------------------------------------------ body

pub fn body(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, did: []const u8) void {
    _ = tr;
    const t = &v.tok;
    const pal = paletteOf(t);
    const k = &v.lk;
    const x = &dev.fx;
    const rv = viewOf(v, dev.id);
    const gr = grOf(v, dev.id);
    v.rv_compact = L.panel.h < compact_below;
    const row_h = if (v.rv_compact) knob_row_compact_h else knob_row_h;
    // ---- top strip: style · knobs (Space big, centre) · mix · buttons
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 2, .cross = .center, .bg = if (t.look.skinned()) t.look.display_well else pal.panel, .radius = 3, .pad = .{ .l = 6, .r = 6 } });
        defer k.end();
        {
            k.box(.{ .w = .fixed, .wv = 62, .h = .grow, .dir = .column, .gap = 2, .main = .center });
            defer k.end();
            if (!v.rv_compact) k.text("Style", .{ .face = .micro, .color = pal.label });
            const style: usize = @intFromFloat(@round(x[R.style]));
            for (F.reverb_styles, 0..) |name, i| chipBtn(v, did, k.fmt("style.{d}", .{i}), name, .{ .rv_set = .{ .dev = dev.id, .param = R.style, .value = @floatFromInt(i) } }, name, style == i, pal.decay, 58);
        }
        knob(v, dev, did, R.decay_rate, "Decay Rate", 40, .{});
        knob(v, dev, did, R.character, "Character", 40, .{});
        knob(v, dev, did, R.thickness, "Thickness", 40, .{});
        knob(v, dev, did, R.distance, "Distance", 40, .{});
        {
            const t60 = x[R.space] * x[R.decay_rate];
            var b1: [24]u8 = undefined;
            const time = if (t60 < 1) std.fmt.bufPrint(&b1, "{d:.0} ms", .{t60 * 1000}) catch "" else std.fmt.bufPrint(&b1, "{d:.2} s", .{t60}) catch "";
            const sub = if (@abs(x[R.decay_rate] - 1) > 0.005) k.fmt("{d:.2} s × {d:.0}%", .{ x[R.space], x[R.decay_rate] * 100 }) else "";
            knob(v, dev, did, R.space, "Space", 74, .{ .time = k.fmt("{s}", .{time}), .sub = sub });
        }
        knob(v, dev, did, R.brightness, "Brightness", 40, .{});
        knob(v, dev, did, R.width, "Stereo Width", 40, .{});
        knob(v, dev, did, R.ducking, "Ducking", 40, .{});
        {
            const sync: usize = @intFromFloat(@round(x[R.predelay_sync]));
            k.box(.{ .w = .fixed, .wv = 56, .h = .grow, .dir = .column, .cross = .center });
            defer k.end();
            if (sync == 0) knob(v, dev, did, R.predelay, "Predelay", 36, .{}) else knob(v, dev, did, R.predelay_offset, "Offset", 36, .{});
            wg.button(k, t, LK.Opts{
                .id = k.fmt("{s}.predelay_sync", .{did}),
                .tag = .{ .fx_param = .{ .dev = dev.id, .param = R.predelay_sync } },
                .role = "button",
                .name = "Predelay Sync",
                .value = k.fmt("{{\"current\":\"{s}\"}}", .{F.predelay_syncs[sync]}),
                .actions = "[\"click\"]",
                .w = .fixed,
                .wv = 44,
                .h = .fixed,
                .hv = 13,
            }, if (sync == 0) "Sync" else F.predelay_syncs[sync], sync != 0, pal.decay);
        }
        knob(v, dev, did, R.mix, "Mix", 44, .{});
        {
            k.box(.{ .w = .fixed, .wv = 66, .h = .grow, .dir = .column, .gap = 2, .main = .center });
            defer k.end();
            const fz = x[R.freeze] >= 0.5;
            chipBtn(v, did, "freeze", "Freeze", .{ .rv_set = .{ .dev = dev.id, .param = R.freeze, .value = if (fz) 0 else 1 } }, "Freeze", fz, pal.freeze, 62);
            const gt = x[R.gate] >= 0.5;
            chipBtn(v, did, "gate", "Auto Gate", .{ .rv_set = .{ .dev = dev.id, .param = R.gate, .value = if (gt) 0 else 1 } }, "Auto Gate", gt, pal.post, 62);
            const wo = x[R.wet_only] >= 0.5;
            chipBtn(v, did, "wet_only", "Wet Only", .{ .rv_set = .{ .dev = dev.id, .param = R.wet_only, .value = if (wo) 0 else 1 } }, "Wet Only", wo, pal.decay, 62);
        }
    }
    // ---- display
    // the device column: 8 pad on top, 12 between the three rows
    const disp_h = @max(40, L.panel.h - Layout.panel_title_h - row_h - bottom_h - 8 - 2 * 12 - 4);
    {
        k.box(.{
            .id = k.fmt("{s}.display", .{did}),
            .tag = .{ .rv_display = dev.id },
            .role = "graph",
            .name = "Decay rate EQ / post EQ / spectrum",
            .value = if (rv) |r| k.fmt("{{\"t60_1k\":{d:.3},\"live\":{},\"spectrum_peak_db\":{d:.1}}}", .{ r.t60_1k, r.live, peakOf(&r.spec_db) }) else "{}",
            .w = .grow,
            .h = .fixed,
            .hv = disp_h,
            .custom = drawDisplay,
            .custom_ctx = k.keep(DispCtx, .{ .v = v, .dev = dev, .rv = rv, .fs = p.sample_rate }),
        });
        defer k.end();
        inline for (std.meta.fields(Handle)) |f| {
            const h: Handle = @enumFromInt(f.value);
            const pos = handlePos(dev, h);
            const is_decay = f.value < 3;
            const target: vw.Target = .{ .rv_handle = .{ .dev = dev.id, .which = f.value } };
            const hot = std.meta.eql(v.hover, target);
            const pressed = std.meta.eql(v.pressed, target) or switch (v.drag) {
                .rv_handle => |d| d.dev == dev.id and d.which == f.value,
                else => false,
            };
            var hb: [48]u8 = undefined;
            const lab = handleLabel(dev, h, &hb);
            k.leaf(.{
                .id = k.fmt("{s}.handle.{s}", .{ did, handle_names[f.value] }),
                .tag = target,
                .role = "handle",
                .name = handle_names[f.value],
                .value = k.fmt("{{\"x\":{d:.4},\"y\":{d:.4},\"display\":\"{s}\"}}", .{ pos[0], pos[1], lab }),
                .actions = "[\"drag\",\"scroll\",\"double_click\"]",
                .w = .fixed,
                .wv = 18,
                .h = .fixed,
                .hv = 18,
                .floating = .{ .parent_anchor = .{ std.math.clamp(pos[0], 0, 1), std.math.clamp(pos[1], 0.02, 0.98) }, .self_anchor = .{ 0.5, 0.5 }, .z = 2 },
                .custom = drawHandle,
                .custom_ctx = k.keep(HCtx, .{ .color = if (is_decay) pal.decay else pal.post, .bg = pal.tooltip_bg, .fg = pal.tooltip_fg, .hot = hot, .pressed = pressed, .label = k.fmt("{s}", .{lab}) }),
            });
        }
    }
    // ---- bottom bar: readouts and the secondary params
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = bottom_h, .gap = 10, .cross = .center, .pad = .{ .l = 4 } });
        defer k.end();
        if (rv) |r| k.text(k.fmt("T60 @1 kHz {d:.2} s", .{r.t60_1k}), .{ .face = .micro, .color = pal.time });
        k.leaf(.{ .id = k.fmt("{s}.wet_meter", .{did}), .role = "meter", .name = "Wet level", .value = k.fmt("{{\"db\":{d:.1},\"duck_db\":{d:.1},\"gate_db\":{d:.1}}}", .{ gr[0], gr[1], gr[2] }), .w = .fixed, .wv = 0 });
        const ran = gr[0] != 0 or gr[1] != 0; // the box has processed audio
        k.text(if (ran and gr[0] > -99) k.fmt("Wet {d:.0} dB", .{gr[0]}) else "Wet -inf", .{ .face = .micro, .color = pal.label });
        if (x[R.ducking] > 0) k.text(k.fmt("Duck {d:.1} dB", .{gr[1]}), .{ .face = .micro, .color = pal.label });
        if (x[R.gate] >= 0.5) k.text(if (gr[2] > -1) "Gate open" else "Gate closed", .{ .face = .micro, .color = pal.label });
        k.leaf(.{ .w = .grow });
        smallParam(v, dev, did, R.gate_hold, "Hold");
        smallParam(v, dev, did, R.eq_mid_q, "Mid Q");
        smallParam(v, dev, did, R.output, "Out");
    }
}

fn peakOf(a: *const [T.reverb_bins]f32) f32 {
    var m: f32 = -140;
    for (a) |x| m = @max(m, x);
    return m;
}

/// Compact "name · bar · value" (the generic FX bar target).
fn smallParam(v: *View, dev: *const core.Device, did: []const u8, param: u32, label: []const u8) void {
    const t = &v.tok;
    const pal = paletteOf(t);
    const k = &v.lk;
    const s = F.specs(.reverb)[param];
    const x = dev.fx[param];
    const u = if (pui.live(v, .{ .owner = dev.id, .param = param })) |lv| lv.value else F.toNorm(s, x);
    var buf: [32]u8 = undefined;
    const disp = F.format(.reverb, param, x, &buf);
    k.text(label, .{ .face = .micro, .color = pal.label });
    k.leaf(.{
        .id = k.fmt("{s}.param.{d}", .{ did, param }),
        .tag = .{ .fx_param = .{ .dev = dev.id, .param = param } },
        .role = "slider",
        .name = s.name,
        .value = k.fmt("{{\"current\":{d:.4},\"real\":{d:.4},\"min\":{d},\"max\":{d},\"unit\":\"{s}\",\"display\":\"{s}\"}}", .{ u, x, s.min, s.max, s.unit, disp }),
        .actions = "[\"click\",\"drag\",\"scroll\",\"double_click\"]",
        .w = .fixed,
        .wv = 50,
        .h = .fixed,
        .hv = 12, // the generic FX bar's 12 pt target (was 10; polish-3)
        .custom = wg.drawBar,
        .custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = u }),
    });
    k.textOpts(k.fmt("{s}", .{disp}), .{ .face = .micro, .color = pal.value }, .{ .value_of = .{ .fx_param = .{ .dev = dev.id, .param = param } } });
}

fn handleLabel(dev: *const core.Device, h: Handle, buf: []u8) []const u8 {
    const x = &dev.fx;
    const hz = struct {
        fn f(b: []u8, v: f32) []const u8 {
            return if (v >= 1000) std.fmt.bufPrint(b, "{d:.2} kHz", .{v / 1000}) catch "" else std.fmt.bufPrint(b, "{d:.0} Hz", .{v}) catch "";
        }
    }.f;
    var fb: [16]u8 = undefined;
    return switch (h) {
        .decay_low => std.fmt.bufPrint(buf, "Low {s} {d:.0}%", .{ hz(&fb, x[R.eq_low_hz]), x[R.eq_low] * 100 }) catch "",
        .decay_mid => std.fmt.bufPrint(buf, "Mid {s} {d:.0}% Q {d:.2}", .{ hz(&fb, x[R.eq_mid_hz]), x[R.eq_mid] * 100, x[R.eq_mid_q] }) catch "",
        .decay_high => std.fmt.bufPrint(buf, "High {s} {d:.0}%", .{ hz(&fb, x[R.eq_high_hz]), x[R.eq_high] * 100 }) catch "",
        .post_lc => if (x[R.post_lc] <= 20.5) "Low cut off" else std.fmt.bufPrint(buf, "Low cut {s}", .{hz(&fb, x[R.post_lc])}) catch "",
        .post_hc => if (x[R.post_hc] >= 19999) "High cut off" else std.fmt.bufPrint(buf, "High cut {s}", .{hz(&fb, x[R.post_hc])}) catch "",
        .post_low => std.fmt.bufPrint(buf, "Low shelf {d:.1} dB", .{x[R.post_low]}) catch "",
        .post_high => std.fmt.bufPrint(buf, "High shelf {d:.1} dB", .{x[R.post_high]}) catch "",
    };
}

// ------------------------------------------------------------------ input

fn devOf(p: *const core.Project, id: Id) ?*const core.Device {
    const loc = p.findDevice(id) orelse return null;
    return &p.tracks.items[loc.track].devices.items[loc.device];
}

fn setReal(v: *View, dev: Id, param: u32, real: f32, key: u64) void {
    v.edit(.{ .set_fx_param = .{ .device = dev, .param = param, .value = F.clampReal(F.specs(.reverb)[param], real) } }, key);
}

fn setNorm(v: *View, dev: Id, param: u32, u: f32, key: u64) void {
    setReal(v, dev, param, F.fromNorm(F.specs(.reverb)[param], std.math.clamp(u, 0, 1)), key);
}

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32, y: f32, clicks: u32) void {
    switch (target) {
        .rv_knob => |kn| {
            const d = devOf(p, kn.dev) orelse return;
            const s = F.specs(.reverb)[kn.param];
            const key = v.dragKey(31, kn.dev ^ (@as(u64, kn.param) << 48));
            v.drag = .{ .rv_knob = .{ .dev = kn.dev, .param = kn.param, .y0 = y, .v0 = F.toNorm(s, d.fx[kn.param]), .key = key } };
        },
        .rv_set => |st| setReal(v, st.dev, st.param, st.value, 0),
        .rv_handle => |h| {
            const d = devOf(p, h.dev) orelse return;
            const which: Handle = @enumFromInt(h.which);
            if (clicks >= 2) { // reset the band
                const pr = handleParams(which);
                if (pr[0]) |px| setReal(v, h.dev, px, F.specs(.reverb)[px].def, 0);
                if (pr[1]) |py| setReal(v, h.dev, py, F.specs(.reverb)[py].def, 0);
                return;
            }
            const g = (v.findNode(.{ .rv_display = h.dev }) orelse return).rect;
            v.drag = .{ .rv_handle = .{ .dev = h.dev, .which = h.which, .rect = g, .key = v.dragKey(32, h.dev ^ (@as(u64, h.which) << 48)) } };
            _ = d;
            _ = x;
        },
        else => {},
    }
}

/// The (x, y) params a display handle moves (null = that axis is fixed).
fn handleParams(h: Handle) [2]?u32 {
    return switch (h) {
        .decay_low => .{ R.eq_low_hz, R.eq_low },
        .decay_mid => .{ R.eq_mid_hz, R.eq_mid },
        .decay_high => .{ R.eq_high_hz, R.eq_high },
        .post_lc => .{ R.post_lc, null },
        .post_hc => .{ R.post_hc, null },
        .post_low => .{ null, R.post_low },
        .post_high => .{ null, R.post_high },
    };
}

pub fn pointerDrag(v: *View, p: *const core.Project, x: f32, y: f32, shift: bool) void {
    switch (v.drag) {
        .rv_knob => |d| {
            _ = devOf(p, d.dev) orelse return;
            const k: f32 = if (shift) 0.1 else 1;
            setNorm(v, d.dev, d.param, d.v0 + (d.y0 - y) / 180 * k, d.key);
        },
        .rv_handle => |d| {
            _ = devOf(p, d.dev) orelse return;
            const g = d.rect;
            const pr = handleParams(@enumFromInt(d.which));
            // x and y are separate params: separate coalesce keys (one undo step each)
            if (pr[0]) |px| setReal(v, d.dev, px, @floatCast(vw.graphFreq(g, x)), d.key);
            if (pr[1]) |py| {
                const val = if (d.which < 3) yRate(g, y) else yPost(g, y);
                setReal(v, d.dev, py, val, d.key ^ 0x5a5a_0000);
            }
        },
        else => {},
    }
}

pub fn wheel(v: *View, p: *const core.Project, target: vw.Target, dy: f32, shift: bool) bool {
    switch (target) {
        .rv_knob => |kn| {
            const d = devOf(p, kn.dev) orelse return true;
            const s = F.specs(.reverb)[kn.param];
            setNorm(v, kn.dev, kn.param, F.toNorm(s, d.fx[kn.param]) - dy * (if (shift) @as(f32, 0.001) else 0.005), v.dragKey(33, kn.dev ^ (@as(u64, kn.param) << 48)));
            return true;
        },
        .rv_handle => |h| {
            // the mid band's Q (the others have none)
            if (h.which != @intFromEnum(Handle.decay_mid)) return true;
            const d = devOf(p, h.dev) orelse return true;
            const s = F.specs(.reverb)[R.eq_mid_q];
            setNorm(v, h.dev, R.eq_mid_q, F.toNorm(s, d.fx[R.eq_mid_q]) - dy * (if (shift) @as(f32, 0.002) else 0.01), v.dragKey(34, h.dev));
            return true;
        },
        else => return false,
    }
}
