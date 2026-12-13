//! EQ v2 editor (D61): a close visual match to FabFilter Pro-Q 3's look and feel, on the D55 kit.
//!
//!  - a large dark display: log frequency 10 Hz – 30 kHz, the EQ dB scale (±3/6/12/30) at the right;
//!  - the spectrum behind the curve (post filled and fading down, pre as a darker fill, another
//!    track as a contour, collisions tinted red), live data from the audio thread (D36 allows it);
//!  - each band's own curve tinted in its colour (filled while hovered or selected), dynamic
//!    bands' range drawn as a band between static and static + range, the summed curve on top;
//!  - round band nodes in per-band colours; the selected band gets the floating band panel next to
//!    its node (shape, slope, stereo, dynamic, bypass, solo, remove; freq/gain/Q and dynamics as
//!    drag values); right-click (or ctrl-click) opens the band menu;
//!  - a piano strip and frequency labels on the bottom axis, an output meter at the right, the
//!    bottom bar (phase mode, analyzer, collision track, display range, gain scale, auto gain,
//!    output gain/pan, expand).
//! Interaction (view.zig dispatches here): drag a node = freq/gain, wheel = Q (cuts: slope),
//! shift = fine, alt+wheel = dynamic range, alt-hold = solo, double-click empty = add (low cut /
//! high cut at the edges, shelves near them, bell elsewhere), double-click a node = remove.
//! Every node and control has an MCP id `device_panel.device.<dev>.<part>`.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");

const View = vw.View;
const Layout = vw.Layout;
const LK = vw.LK;
const Rect = draw.Rect;
const Id = core.Id;
const P = core.project;
const nb = P.eq_bands;

pub const f_lo: f64 = 10;
pub const f_hi: f64 = 30_000;
pub const max_pts = 480;
pub const bar_h: f32 = 22;
pub const meter_w: f32 = 12;
pub const panel_w: f32 = 318;
pub const panel_h: f32 = 74;
pub const menu_w: f32 = 132;
pub const menu_row: f32 = 15;

// ---------------------------------------------------------------- per-device view state

pub const Ctl = enum(u8) { freq, gain, q, thresh, range, attack, release, shape, slope, place, dyn, bypass, solo, remove, ext };
pub const Cfg = enum(u8) { phase, quality, pre, post, range, speed, tilt, freeze, collide, display, scale, auto_gain, out_gain, out_pan, expand };

/// Band menu items: shapes 0..8, slopes 16..31 (6..96 dB/oct), placements 32..36, then actions.
pub const menu_slope0 = 16;
pub const menu_place0 = 32;
pub const menu_dyn = 40;
pub const menu_bypass = 41;
pub const menu_delete = 42;
/// D157: the band menu ends with Report an issue… too.
pub const menu_report = 43;

pub const State = struct {
    frame: T.EqFrame = .{},
    have_frame: bool = false,
    curve_key: u64 = 0,
    n: usize = 0,
    freqs: [max_pts]f64 = undefined,
    total: [max_pts]f64 = undefined,
    band: [nb][max_pts]f64 = undefined,
    /// Meter (dB), decaying per frame.
    meter: [2]f32 = .{ -120, -120 },
    sel: ?u8 = null,
    menu: ?u8 = null,
    freeze: bool = false,
    /// Alt-held solo in progress.
    soloing: bool = false,
};

pub fn state(v: *View, dev: Id) ?*State {
    if (v.eq_states.get(dev)) |s| return s;
    const s = v.gpa.create(State) catch return null;
    s.* = .{};
    v.eq_states.put(v.gpa, dev, s) catch {
        v.gpa.destroy(s);
        return null;
    };
    return s;
}

pub fn deinitStates(v: *View) void {
    var it = v.eq_states.valueIterator();
    while (it.next()) |s| v.gpa.destroy(s.*);
    v.eq_states.deinit(v.gpa);
}

// ---------------------------------------------------------------- look (D61: Pro-Q 3 match)

const col = struct {
    const bg_top = tk.rgba(30, 34, 41, 255);
    const bg_bot = tk.rgba(17, 19, 23, 255);
    const grid = tk.rgba(255, 255, 255, 14);
    const grid_hi = tk.rgba(255, 255, 255, 30);
    const label = tk.rgba(150, 158, 170, 255);
    const db_label = tk.rgba(214, 196, 120, 255);
    const post_fill = tk.rgba(92, 120, 150, 150);
    const post_line = tk.rgba(170, 200, 228, 210);
    const pre_fill = tk.rgba(70, 76, 92, 110);
    const other = tk.rgba(255, 166, 60, 200);
    const collide = tk.rgba(255, 52, 52, 255);
    const curve = tk.rgba(255, 236, 170, 255);
    const curve_off = tk.rgba(150, 150, 150, 200);
    const panel = tk.rgba(40, 44, 52, 240);
    const panel_line = tk.rgba(255, 255, 255, 28);
    const text = tk.rgba(228, 232, 238, 255);
    const text_dim = tk.rgba(140, 148, 160, 255);
    const key_white = tk.rgba(190, 194, 200, 60);
    const key_black = tk.rgba(20, 22, 26, 200);
    const meter = tk.rgba(120, 220, 140, 255);
    const meter_hot = tk.rgba(255, 70, 60, 255);
};

const band_hues = [_][3]u8{ .{ 255, 92, 92 }, .{ 255, 164, 64 }, .{ 244, 222, 74 }, .{ 124, 222, 92 }, .{ 72, 214, 200 }, .{ 84, 152, 255 }, .{ 156, 112, 255 }, .{ 232, 104, 212 } };

pub fn bandColor(i: usize, a: u8) tk.Rgba {
    const h = band_hues[i % band_hues.len];
    return tk.rgba(h[0], h[1], h[2], a);
}

// ---------------------------------------------------------------- geometry

pub const Parts = struct { display: Rect, meter: Rect, bar: Rect };

pub fn parts(L: Layout) Parts {
    const p = L.panel;
    const body_y = p.y + Layout.panel_title_h;
    const body_h = p.h - Layout.panel_title_h;
    const dh = @max(40, body_h - bar_h - 12);
    const display: Rect = .{ .x = p.x + 6, .y = body_y + 4, .w = @max(80, p.w - 12 - meter_w - 4), .h = dh };
    return .{
        .display = display,
        .meter = .{ .x = display.x + display.w + 4, .y = display.y, .w = meter_w, .h = display.h },
        .bar = .{ .x = p.x + 6, .y = display.y + display.h + 4, .w = p.w - 12, .h = bar_h },
    };
}

pub fn xOf(g: Rect, f: f64) f32 {
    return g.x + g.w * @as(f32, @floatCast(@log(@max(f, 1) / f_lo) / @log(f_hi / f_lo)));
}
pub fn freqAt(g: Rect, x: f32) f64 {
    return f_lo * std.math.pow(f64, f_hi / f_lo, @as(f64, (x - g.x) / g.w));
}
pub fn yOf(g: Rect, db: f32, range: f32) f32 {
    return g.y + g.h * (0.5 - db / (2 * range));
}
pub fn dbAt(g: Rect, y: f32, range: f32) f32 {
    return (0.5 - (y - g.y) / g.h) * 2 * range;
}

pub fn displayRange(cfg: *const P.EqConfig) f32 {
    return @floatFromInt(cfg.display_db);
}

/// Where a band's node sits: (freq, gain clamped to the display; 0 dB for shapes without gain).
pub fn nodeDb(b: P.EqBand, range: f32) f32 {
    return if (P.eqHasGain(b.kind)) std.math.clamp(b.gain_db, -range, range) else 0;
}

pub const node_d: f32 = 13;

pub fn nodeRect(g: Rect, b: P.EqBand, range: f32) Rect {
    const x = xOf(g, b.freq_hz);
    const y = yOf(g, nodeDb(b, range), range);
    return .{ .x = x - node_d / 2, .y = y - node_d / 2, .w = node_d, .h = node_d };
}

// ---------------------------------------------------------------- notes

const note_names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

/// "A4 +12" for a frequency (equal temperament, A4 = 440 Hz).
pub fn noteName(buf: []u8, f: f64) []const u8 {
    const m = 69 + 12 * std.math.log2(@max(f, 1) / 440);
    const r = @round(m);
    const cents: i32 = @intFromFloat(@round((m - r) * 100));
    const mi: i32 = @intFromFloat(r);
    const name = note_names[@intCast(@mod(mi, 12))];
    const oct = @divFloor(mi, 12) - 1;
    return if (cents == 0) std.fmt.bufPrint(buf, "{s}{d}", .{ name, oct }) catch "" else std.fmt.bufPrint(buf, "{s}{d} {s}{d}", .{ name, oct, if (cents > 0) "+" else "", cents }) catch "";
}

pub fn fmtFreq(buf: []u8, f: f64) []const u8 {
    return if (f >= 10_000) std.fmt.bufPrint(buf, "{d:.1} kHz", .{f / 1000}) catch "" else if (f >= 1000) std.fmt.bufPrint(buf, "{d:.2} kHz", .{f / 1000}) catch "" else std.fmt.bufPrint(buf, "{d:.0} Hz", .{f}) catch "";
}

pub const shape_label = [_][]const u8{ "Bell", "Low Shelf", "High Shelf", "Low Cut", "High Cut", "Notch", "Band Pass", "Tilt Shelf", "Flat Tilt" };
pub const place_label = [_][]const u8{ "Stereo", "Left", "Right", "Mid", "Side" };
const place_short = [_][]const u8{ "St", "L", "R", "M", "S" };
const phase_label = [_][]const u8{ "Zero Latency", "Natural Phase", "Linear Phase" };
const quality_label = [_][]const u8{ "Low", "Medium", "High" };
const speed_label = [_][]const u8{ "Very Slow", "Slow", "Medium", "Fast", "Very Fast" };

// ---------------------------------------------------------------- drawing the display

const DispCtx = struct { v: *View, dev: *const core.Device, s: *State, fs: f64, track_name: []const u8 };

fn ensureCurves(v: *View, s: *State, dev: *const core.Device, fs: f64, g: Rect) void {
    const n: usize = std.math.clamp(@as(usize, @intFromFloat(g.w / 2)), 32, max_pts);
    var h = std.hash.Wyhash.init(n);
    h.update(std.mem.asBytes(&dev.eq));
    h.update(std.mem.asBytes(&dev.eq_cfg.gain_scale));
    h.update(std.mem.asBytes(&fs));
    const key = h.final();
    if (key == s.curve_key and s.n == n) return;
    s.curve_key = key;
    s.n = n;
    for (s.freqs[0..n], 0..) |*f, i| f.* = f_lo * std.math.pow(f64, f_hi / f_lo, @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1)));
    if (v.eq_provider) |pr| {
        var flat: [nb * max_pts]f64 = undefined;
        pr.curve(pr.ctx, &dev.eq, dev.eq_cfg.gain_scale, fs, s.freqs[0..n], s.total[0..n], flat[0 .. nb * n]);
        for (0..nb) |b| @memcpy(s.band[b][0..n], flat[b * n ..][0..n]);
    } else if (v.response) |r| {
        r.call(r.ctx, &dev.eq, fs, s.freqs[0..n], s.total[0..n]);
        for (0..nb) |b| @memset(s.band[b][0..n], 0);
    } else {
        @memset(s.total[0..n], 0);
        for (0..nb) |b| @memset(s.band[b][0..n], 0);
    }
    // legacy mirror (tests and callers of View.curve_db)
    v.curveMirror(s.total[0..n]);
}

/// Polyline through (x_i, y_i).
fn polyline(e: *draw.Emitter, g: Rect, s: *const State, ys: []const f32, width: f32, c: tk.Rgba) void {
    const n = s.n;
    var px = xOf(g, s.freqs[0]);
    var py = ys[0];
    for (1..n) |i| {
        const x = xOf(g, s.freqs[i]);
        const y = ys[i];
        e.segment(px, py, x, y, width, c, g);
        px = x;
        py = y;
    }
}

fn drawDisplay(ctx: ?*const anyopaque, e: *draw.Emitter, g: Rect, clip: Rect) void {
    // everything below clips to `g`; the area's clip bounds it too (at 1024 pt in Alien Studio the
    // display ran 125 pt into the next area; polish-3)
    const prev_bound = e.bound;
    const cb = e.px(clip);
    e.bound = if (prev_bound) |b| .{ @max(b[0], cb[0]), @max(b[1], cb[1]), @min(b[2], cb[2]), @min(b[3], cb[3]) } else cb;
    defer e.bound = prev_bound;
    const c: *const DispCtx = @ptrCast(@alignCast(ctx));
    const v = c.v;
    const s = c.s;
    const dev = c.dev;
    const cfg = &dev.eq_cfg;
    const range = displayRange(cfg);
    ensureCurves(v, s, dev, c.fs, g);
    if (s.n < 2) return;
    if (v.tok.look.skinned()) { // D76 Console: same display, instrument drawing
        const hb: ?usize = switch (v.hover) {
            .eq_band => |b| if (b.dev == dev.id) b.band else null,
            else => null,
        };
        @import("console_eq.zig").display(&v.tok, e, g, dev, s, hb, v.scale);
        return drawReadout(v, e, g, dev, s, hb, range);
    }
    // background (Pro-Q: dark slate, darker toward the bottom)
    e.rect(g, col.bg_bot, 3, g);
    e.vfade(g, col.bg_top, 0, g);
    // frequency grid + labels
    var buf: [32]u8 = undefined;
    const grid_f = [_]f64{ 20, 30, 40, 50, 60, 70, 80, 90, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000, 20000 };
    for (grid_f) |f| {
        const major = f == 100 or f == 1000 or f == 10000;
        e.rect(.{ .x = xOf(g, f), .y = g.y, .w = 1 / v.scale, .h = g.h }, if (major) col.grid_hi else col.grid, 0, g);
    }
    const lab_f = [_]f64{ 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000 };
    const lab_t = [_][]const u8{ "20", "50", "100", "200", "500", "1k", "2k", "5k", "10k", "20k" };
    const piano_h: f32 = 9;
    const lab_y = g.y + g.h - piano_h - 3;
    for (lab_f, lab_t) |f, l| e.text(.micro, l, xOf(g, f) + 2, lab_y, col.label, g);
    // dB grid: EQ scale at the right
    const step: f32 = switch (cfg.display_db) {
        3 => 1,
        6 => 2,
        12 => 3,
        else => 6,
    };
    var db: f32 = -range;
    while (db <= range + 0.01) : (db += step) {
        const y = yOf(g, db, range);
        e.rect(.{ .x = g.x, .y = y, .w = g.w, .h = 1 / v.scale }, if (db == 0) col.grid_hi else col.grid, 0, g);
        if (db > -range and db < range) {
            const t = std.fmt.bufPrint(&buf, "{s}{d:.0}", .{ if (db > 0) "+" else "", db }) catch "";
            e.text(.micro, t, g.x + g.w - 4 - e.measure(.micro, t), y + 3, col.db_label, g);
        }
    }
    // analyzer (spectrum behind the curve)
    if (s.have_frame) drawSpectrum(e, g, s, cfg);
    // band curves (tinted) and dynamic ranges
    const n = s.n;
    var ys: [max_pts]f32 = undefined;
    const y0 = yOf(g, 0, range);
    const hot_band: ?usize = switch (v.hover) {
        .eq_band => |b| if (b.dev == dev.id) b.band else null,
        else => null,
    };
    for (dev.eq, 0..) |b, bi| {
        if (!b.on) continue;
        const sel = s.sel != null and s.sel.? == bi;
        const hot = sel or (hot_band != null and hot_band.? == bi);
        const bc = if (b.bypass) col.curve_off else bandColor(bi, 255);
        for (0..n) |i| ys[i] = yOf(g, @floatCast(std.math.clamp(s.band[bi][i], -range * 2, range * 2)), range);
        if (hot) {
            const cw = g.w / @as(f32, @floatFromInt(n - 1));
            for (0..n) |i| {
                const x = xOf(g, s.freqs[i]);
                e.rect(.{ .x = x - cw / 2, .y = @min(ys[i], y0), .w = cw + 0.5, .h = @abs(ys[i] - y0) }, tk.withAlpha(bc, 46), 0, g);
            }
        }
        // dynamic band: the range as a translucent band (static ↔ static + range), live gain line
        if (b.dyn and P.eqHasGain(b.kind) and !b.bypass) {
            const live = s.frame.dyn_db[bi];
            const scale = if (b.gain_db != 0) (b.gain_db + b.dyn_range_db) / b.gain_db else 0;
            for (0..n) |i| {
                const base = s.band[bi][i];
                // the range curve approximated by scaling the band's dB curve (exact for bells
                // at their centre, close elsewhere); zero-gain bands use a unit-shaped bump
                const to: f64 = if (b.gain_db != 0) base * scale else base + b.dyn_range_db * bump(s.freqs[i], b);
                const ya = yOf(g, @floatCast(std.math.clamp(base, -range * 2, range * 2)), range);
                const yb = yOf(g, @floatCast(std.math.clamp(to, -range * 2, range * 2)), range);
                const x = xOf(g, s.freqs[i]);
                e.rect(.{ .x = x - 1, .y = @min(ya, yb), .w = 2, .h = @abs(yb - ya) }, tk.withAlpha(bc, 30), 0, g);
                const lv = if (b.gain_db != 0) base * (b.gain_db + live) / b.gain_db else base + live * bump(s.freqs[i], b);
                ys[i] = yOf(g, @floatCast(std.math.clamp(lv, -range * 2, range * 2)), range);
            }
        }
        polyline(e, g, s, ys[0..n], if (hot) 1.6 else 1.0, tk.withAlpha(bc, if (hot) 230 else 110));
    }
    // summed curve on top
    for (0..n) |i| ys[i] = yOf(g, @floatCast(std.math.clamp(s.total[i] + dynLive(dev, s, i), -range * 2, range * 2)), range);
    polyline(e, g, s, ys[0..n], 2.0, if (dev.bypass) col.curve_off else col.curve);
    // piano strip at the bottom (A0 .. C8)
    const py = g.y + g.h - piano_h;
    e.rect(.{ .x = g.x, .y = py, .w = g.w, .h = piano_h }, tk.rgba(0, 0, 0, 90), 0, g);
    var focus_f: ?f64 = null;
    if (s.sel) |si| focus_f = dev.eq[si].freq_hz;
    if (hot_band) |hb| focus_f = dev.eq[hb].freq_hz;
    const focus_m: i32 = if (focus_f) |f| @intFromFloat(@round(69 + 12 * std.math.log2(f / 440))) else -1;
    var m: i32 = 21;
    while (m <= 108) : (m += 1) {
        const fa = 440 * std.math.pow(f64, 2, (@as(f64, @floatFromInt(m)) - 69.5) / 12);
        const fb = 440 * std.math.pow(f64, 2, (@as(f64, @floatFromInt(m)) - 68.5) / 12);
        const xa = xOf(g, fa);
        const xb = xOf(g, fb);
        const k = @mod(m, 12);
        const black = k == 1 or k == 3 or k == 6 or k == 8 or k == 10;
        const kc = if (m == focus_m) col.curve else if (black) col.key_black else col.key_white;
        e.rect(.{ .x = xa + 0.25, .y = py + 1, .w = @max(0.5, xb - xa - 0.5), .h = if (black) piano_h * 0.6 else piano_h - 1 }, kc, 0, g);
    }
    drawReadout(v, e, g, dev, s, hot_band, range);
}

/// Values next to the hovered / dragged / selected node (+ "FROZEN").
fn drawReadout(v: *View, e: *draw.Emitter, g: Rect, dev: *const core.Device, s: *const State, hot_band: ?usize, range: f32) void {
    var buf: [32]u8 = undefined;
    const framed = v.tok.look.skinned();
    const txt_c = if (framed) v.tok.text_primary else col.text;
    const dim_c = if (framed) v.tok.text_dim else col.text_dim;
    // readout next to the hovered / dragged / selected node
    const ri: ?usize = hot_band orelse (if (s.sel) |x| @as(usize, x) else null);
    if (ri) |bi| {
        const b = dev.eq[bi];
        if (b.on) {
            var fb: [24]u8 = undefined;
            var nbuf: [16]u8 = undefined;
            const txt = if (P.eqHasGain(b.kind))
                std.fmt.bufPrint(&buf, "{s}  {s}{d:.1} dB", .{ fmtFreq(&fb, b.freq_hz), if (b.gain_db > 0) "+" else "", b.gain_db }) catch ""
            else
                std.fmt.bufPrint(&buf, "{s}  Q {d:.2}", .{ fmtFreq(&fb, b.freq_hz), b.q }) catch "";
            const r = nodeRect(g, b, range);
            const tx = std.math.clamp(r.x + node_d + 4, g.x + 2, g.x + g.w - 110);
            const ty = if (r.y > g.y + 20) r.y - 3 else r.y + node_d + 12;
            e.text(.micro, txt, tx, ty, txt_c, g);
            e.text(.micro, noteName(&nbuf, b.freq_hz), tx, ty + 11, dim_c, g);
        }
    }
    if (s.freeze) e.text(.micro, "FROZEN", g.x + 6, g.y + 12, col.other, g);
}

/// Live dynamic gain added to the summed curve at point i.
fn dynLive(dev: *const core.Device, s: *const State, i: usize) f64 {
    var sum: f64 = 0;
    for (dev.eq, 0..) |b, bi| {
        if (!b.on or b.bypass or !b.dyn or !P.eqHasGain(b.kind)) continue;
        const live = s.frame.dyn_db[bi];
        if (live == 0) continue;
        sum += if (b.gain_db != 0) s.band[bi][i] * live / b.gain_db else live * bump(s.freqs[i], b);
    }
    return sum;
}

/// A unit-height stand-in for a band's shape when its static gain is 0 (for drawing only).
fn bump(f: f64, b: P.EqBand) f64 {
    const o = std.math.log2(f / @as(f64, b.freq_hz));
    return switch (b.kind) {
        .low_shelf => 1 / (1 + std.math.pow(f64, 2, 4 * o)),
        .high_shelf => 1 / (1 + std.math.pow(f64, 2, -4 * o)),
        .tilt_shelf => 0.5 * std.math.tanh(2 * o),
        .flat_tilt => o / 10,
        else => @exp(-o * o * @as(f64, b.q) * @as(f64, b.q) * 1.4),
    };
}

fn drawSpectrum(e: *draw.Emitter, g: Rect, s: *const State, cfg: *const P.EqConfig) void {
    const fr = &s.frame;
    const cols: usize = fr.cols;
    if (cols < 2) return;
    const top: f32 = 6; // analyzer scale: +6 dB at the top, -range at the bottom
    const bot: f32 = top - @as(f32, @floatFromInt(cfg.ana_range_db));
    const cw = g.w / @as(f32, @floatFromInt(cols));
    const yA = struct {
        fn f(gg: Rect, d: f32, t: f32, b: f32) f32 {
            return gg.y + gg.h * std.math.clamp((t - d) / (t - b), 0, 1);
        }
    }.f;
    const bottom = g.y + g.h;
    if (cfg.ana_pre and fr.has_pre) for (0..cols) |c| {
        const y = yA(g, fr.pre[c], top, bot);
        e.vfade(.{ .x = g.x + @as(f32, @floatFromInt(c)) * cw, .y = y, .w = cw + 0.6, .h = bottom - y }, col.pre_fill, 0.15, g);
    };
    if (cfg.ana_post and fr.has_post) {
        for (0..cols) |c| {
            const y = yA(g, fr.post[c], top, bot);
            const x = g.x + @as(f32, @floatFromInt(c)) * cw;
            e.vfade(.{ .x = x, .y = y, .w = cw + 0.6, .h = bottom - y }, col.post_fill, 0.05, g);
            // collisions: red over the overlap
            if (fr.has_other and fr.collide[c] > 0.02) {
                const a: u8 = @intFromFloat(@min(200, fr.collide[c] * 200));
                e.vfade(.{ .x = x, .y = y, .w = cw + 0.6, .h = bottom - y }, tk.withAlpha(col.collide, a), 0.2, g);
            }
        }
        var px: f32 = g.x;
        var py: f32 = yA(g, fr.post[0], top, bot);
        for (1..cols) |c| {
            const x = g.x + (@as(f32, @floatFromInt(c)) + 0.5) * cw;
            const y = yA(g, fr.post[c], top, bot);
            e.segment(px, py, x, y, 1, col.post_line, g);
            px = x;
            py = y;
        }
        // peak hold as a faint line
        px = g.x;
        py = yA(g, fr.peak[0], top, bot);
        for (1..cols) |c| {
            const x = g.x + (@as(f32, @floatFromInt(c)) + 0.5) * cw;
            const y = yA(g, fr.peak[c], top, bot);
            e.segment(px, py, x, y, 0.8, tk.withAlpha(col.post_line, 70), g);
            px = x;
            py = y;
        }
    }
    if (fr.has_other) {
        var px: f32 = g.x;
        var py: f32 = yA(g, fr.other[0], top, bot);
        for (1..cols) |c| {
            const x = g.x + (@as(f32, @floatFromInt(c)) + 0.5) * cw;
            const y = yA(g, fr.other[c], top, bot);
            e.segment(px, py, x, y, 1, col.other, g);
            px = x;
            py = y;
        }
    }
}

const MeterCtx = struct { s: *const State, t: ?*const tk.Tokens = null };

fn drawMeter(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    if (c.t) |t| if (t.look.control.meter == .led) return @import("skin.zig").meterLed(e, t, r, c.s.meter, 2, clip);
    e.rect(r, col.bg_bot, 2, clip);
    const w = (r.w - 3) / 2;
    for (0..2) |ch| {
        const db = c.s.meter[ch];
        const u = std.math.clamp((db + 60) / 66, 0, 1);
        const h = r.h * u;
        const x = r.x + 1 + @as(f32, @floatFromInt(ch)) * (w + 1);
        e.vfade(.{ .x = x, .y = r.y + r.h - h, .w = w, .h = h }, if (db > 0) col.meter_hot else col.meter, 0.55, clip);
    }
    // 0 dB tick
    const y0 = r.y + r.h * (1 - 60.0 / 66.0);
    e.rect(.{ .x = r.x, .y = y0, .w = r.w, .h = 1 }, col.db_label, 0, clip);
}

const NodeCtx = struct { color: tk.Rgba, sel: bool, hot: bool, off: bool, dyn: bool, place: P.EqPlace, t: ?*const tk.Tokens = null, index: usize = 0 };

fn drawNode(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const NodeCtx = @ptrCast(@alignCast(ctx));
    if (c.t) |t| if (t.look.skinned()) return @import("console_eq.zig").node(t, e, r, t.look.neon(.eq), c.sel, c.hot, c.off, c.index, clip);
    const d: f32 = if (c.hot or c.sel) node_d + 2 else node_d;
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const rr: Rect = .{ .x = cx - d / 2, .y = cy - d / 2, .w = d, .h = d };
    if (c.sel) e.rect(rr.inset(-2), tk.rgba(255, 255, 255, 230), d, clip);
    e.rect(rr, tk.rgba(0, 0, 0, 160), d / 2, clip);
    e.rect(rr.inset(1), if (c.off) tk.rgba(110, 110, 110, 255) else c.color, d / 2, clip);
    if (c.hot and !c.sel) e.rect(rr.inset(3), tk.rgba(255, 255, 255, 90), d / 2, clip);
    if (c.dyn) e.rect(rr.inset(-3.5), tk.withAlpha(c.color, 80), d, clip); // dynamic: halo ring
    if (c.place != .stereo) e.text(.micro, place_short[@intFromEnum(c.place)], cx - 2.5, cy + 3, tk.rgba(0, 0, 0, 220), clip);
}

// ---------------------------------------------------------------- body

pub fn body(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, did: []const u8) void {
    const k = &v.lk;
    const t = &v.tok;
    const s = state(v, dev.id) orelse return;
    const pr = parts(L);
    const g = pr.display;
    const cfg = &dev.eq_cfg;
    const range = displayRange(cfg);
    poll(v, s, dev, p);
    if (s.sel) |si| if (!dev.eq[si].on) {
        s.sel = null;
    };
    if (s.menu) |mi| if (!dev.eq[mi].on) {
        s.menu = null;
    };
    var name_buf: []const u8 = "off";
    if (cfg.collide != P.none) if (p.trackIndex(cfg.collide)) |ci| {
        name_buf = p.tracks.items[ci].name.slice();
    };
    // display + meter row
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = g.h, .gap = 4 });
        defer k.end();
        {
            k.box(.{
                .id = k.fmt("{s}.curve", .{did}),
                .tag = .{ .eq_curve = dev.id },
                .role = "curve",
                .name = "EQ display",
                .value = k.fmt("{{\"phase\":\"{s}\",\"display_db\":{d},\"analyzer\":{}}}", .{ @tagName(cfg.phase), cfg.display_db, s.have_frame }),
                .actions = "[\"double_click\",\"click\"]",
                .w = .fixed,
                .wv = g.w,
                .h = .fixed,
                .hv = g.h,
                .clip = true,
                .custom = drawDisplay,
                .custom_ctx = k.keep(DispCtx, .{ .v = v, .dev = dev, .s = s, .fs = p.sample_rate, .track_name = tr.name.slice() }),
            });
            defer k.end();
            for (dev.eq, 0..) |b, i| {
                const fx: f32 = @floatCast(@log(@max(@as(f64, b.freq_hz), 1) / f_lo) / @log(f_hi / f_lo));
                const fy = 0.5 - nodeDb(b, range) / (2 * range);
                const sel = s.sel != null and s.sel.? == i;
                const hot = switch (v.hover) {
                    .eq_band => |hb| hb.dev == dev.id and hb.band == i,
                    else => false,
                };
                k.leaf(.{
                    .id = k.fmt("{s}.band.{d}", .{ did, i }),
                    .tag = .{ .eq_band = .{ .dev = dev.id, .band = @intCast(i) } },
                    .role = "handle",
                    .name = k.fmt("Band {d}", .{i + 1}),
                    .states = k.fmt(",\"checked\":{},\"selected\":{},\"bypassed\":{}", .{ b.on, sel, b.bypass }),
                    .value = k.fmt("{{\"kind\":\"{s}\",\"freq_hz\":{d:.2},\"gain_db\":{d:.2},\"q\":{d:.3},\"slope_db\":{d},\"place\":\"{s}\",\"dyn\":{},\"dyn_db\":{d:.2}}}", .{ @tagName(b.kind), b.freq_hz, b.gain_db, b.q, b.slope_db, @tagName(b.place), b.dyn, s.frame.dyn_db[i] }),
                    .actions = "[\"drag\",\"scroll\",\"double_click\",\"right_click\",\"alt_drag\"]",
                    .w = .fixed,
                    .wv = node_d,
                    .h = .fixed,
                    .hv = node_d,
                    .hidden = !b.on,
                    .floating = .{ .parent_anchor = .{ fx, fy }, .self_anchor = .{ 0.5, 0.5 }, .z = 3 },
                    .custom = drawNode,
                    .custom_ctx = k.keep(NodeCtx, .{ .color = bandColor(i, 255), .sel = sel, .hot = hot, .off = b.bypass or dev.bypass, .dyn = b.dyn and P.eqHasGain(b.kind), .place = b.place, .t = &v.tok, .index = i }),
                });
            }
            if (s.menu == null) if (s.sel) |si| bandPanel(v, did, dev, si, g, range); // the menu replaces the panel
            if (s.menu) |mi| bandMenu(v, did, dev, mi, g, range);
        }
        k.leaf(.{
            .id = k.fmt("{s}.meter", .{did}),
            .role = "meter",
            .name = "Output level",
            .value = k.fmt("{{\"l_db\":{d:.1},\"r_db\":{d:.1}}}", .{ s.meter[0], s.meter[1] }),
            .w = .fixed,
            .wv = meter_w,
            .h = .fixed,
            .hv = g.h,
            .custom = drawMeter,
            .custom_ctx = k.keep(MeterCtx, .{ .s = s, .t = &v.tok }),
        });
    }
    // bottom bar
    {
        k.box(.{ .id = k.fmt("{s}.bar", .{did}), .role = "toolbar", .name = "EQ settings", .w = .grow, .h = .fixed, .hv = bar_h, .gap = 3, .cross = .center, .pad = .{ .t = 2 } });
        defer k.end();
        const C = struct {
            fn chip(v_: *View, did_: []const u8, d: Id, c: Cfg, label: []const u8, on: bool, w: f32) void {
                const kk = &v_.lk;
                wg.button(kk, &v_.tok, LK.Opts{
                    .id = kk.fmt("{s}.bar.{s}", .{ did_, @tagName(c) }),
                    .tag = .{ .eq_cfg = .{ .dev = d, .ctl = @intFromEnum(c) } },
                    .role = "button",
                    .name = @tagName(c),
                    .value = kk.fmt("{{\"label\":\"{s}\"}}", .{label}),
                    .states = kk.fmt(",\"checked\":{}", .{on}),
                    .actions = "[\"click\",\"shift_click\",\"drag\",\"scroll\"]",
                    .w = .fixed,
                    .wv = w,
                    .h = .fixed,
                    .hv = 17,
                }, label, on, v_.tok.accent);
            }
        };
        C.chip(v, did, dev.id, .phase, phase_label[@intFromEnum(cfg.phase)], cfg.phase != .zero_latency, 84);
        if (cfg.phase == .linear) C.chip(v, did, dev.id, .quality, quality_label[@intFromEnum(cfg.lin_quality)], false, 48);
        k.leaf(.{ .w = .fixed, .wv = 6 });
        C.chip(v, did, dev.id, .pre, "Pre", cfg.ana_pre, 28);
        C.chip(v, did, dev.id, .post, "Post", cfg.ana_post, 32);
        C.chip(v, did, dev.id, .range, k.fmt("{d} dB", .{cfg.ana_range_db}), false, 44);
        C.chip(v, did, dev.id, .speed, speed_label[@intFromEnum(cfg.ana_speed)], false, 58);
        C.chip(v, did, dev.id, .tilt, k.fmt("Tilt {d:.1}", .{cfg.ana_tilt}), false, 50);
        C.chip(v, did, dev.id, .freeze, "Freeze", s.freeze, 42);
        C.chip(v, did, dev.id, .collide, k.fmt("Collide: {s}", .{name_buf}), cfg.collide != P.none, 104);
        k.leaf(.{ .w = .grow });
        C.chip(v, did, dev.id, .display, k.fmt("±{d}", .{cfg.display_db}), false, 32);
        C.chip(v, did, dev.id, .scale, k.fmt("Scale {d:.0}%", .{cfg.gain_scale * 100}), cfg.gain_scale != 1, 66);
        C.chip(v, did, dev.id, .auto_gain, "Auto Gain", cfg.auto_gain, 58);
        C.chip(v, did, dev.id, .out_gain, k.fmt("Out {s}{d:.1} dB", .{ if (cfg.out_gain_db > 0) "+" else "", cfg.out_gain_db }), cfg.out_gain_db != 0, 70);
        C.chip(v, did, dev.id, .out_pan, if (cfg.out_pan == 0) "Pan C" else k.fmt("Pan {s}{d:.0}", .{ if (cfg.out_pan < 0) "L" else "R", @abs(cfg.out_pan) * 100 }), cfg.out_pan != 0, 46);
        C.chip(v, did, dev.id, .expand, if (v.dev_w.get(dev.id) != null) "Fit" else "Full", v.dev_w.get(dev.id) != null, 28);
    }
    _ = t;
}

/// Pull this frame's analyzer data and meters from the app.
fn poll(v: *View, s: *State, dev: *const core.Device, p: *const core.Project) void {
    const pr = v.eq_provider orelse return;
    var f: T.EqFrame = s.frame;
    const cols: u16 = @intCast(std.math.clamp(@as(usize, @intFromFloat(parts(devLayoutOf(v, p, dev.id)).display.w / 2)), 64, T.eq_max_cols));
    if (pr.frame(pr.ctx, dev.id, &dev.eq_cfg, cols, s.freeze, &f)) {
        s.frame = f;
        s.have_frame = true;
    }
    for (&s.meter, s.frame.out_peak) |*m, pk| {
        const db: f32 = if (pk > 0) 20 * std.math.log10(pk) else -120;
        m.* = @max(db, m.* - 1.2); // ~70 dB/s at 60 fps
    }
}

fn devLayoutOf(v: *View, p: *const core.Project, dev: Id) Layout {
    return vw.devices.devLayout(v, v.layout(), p, dev);
}

// ---------------------------------------------------------------- band panel

const ValCtx = struct { u: f32, label: []const u8, value: []const u8, color: tk.Rgba, hot: bool };

fn drawVal(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const ValCtx = @ptrCast(@alignCast(ctx));
    // a Pro-Q style knob: ring + arc of the value, label above, value below
    const d: f32 = 22;
    const kx = r.x + (r.w - d) / 2;
    const ky = r.y + 11;
    e.text(.micro, c.label, r.x + (r.w - e.measure(.micro, c.label)) / 2, r.y + 8, col.text_dim, clip);
    e.rect(.{ .x = kx, .y = ky, .w = d, .h = d }, tk.rgba(18, 20, 24, 255), d / 2, clip);
    e.rect(.{ .x = kx + 2, .y = ky + 2, .w = d - 4, .h = d - 4 }, if (c.hot) tk.rgba(70, 76, 88, 255) else tk.rgba(52, 57, 66, 255), d / 2, clip);
    const steps: usize = 24;
    const u = std.math.clamp(c.u, 0, 1);
    var i: usize = 0;
    while (i < steps) : (i += 1) {
        const a0 = (-0.75 + 1.5 * @as(f32, @floatFromInt(i)) / steps) * std.math.pi;
        const a1 = (-0.75 + 1.5 * @as(f32, @floatFromInt(i + 1)) / steps) * std.math.pi;
        if (@as(f32, @floatFromInt(i)) / steps >= u) break;
        const cx = kx + d / 2;
        const cy = ky + d / 2;
        const rr = d / 2 - 1;
        e.segment(cx + @sin(a0) * rr, cy - @cos(a0) * rr, cx + @sin(a1) * rr, cy - @cos(a1) * rr, 1.6, c.color, clip);
    }
    const a = (-0.75 + 1.5 * u) * std.math.pi;
    e.segment(kx + d / 2, ky + d / 2, kx + d / 2 + @sin(a) * (d / 2 - 4), ky + d / 2 - @cos(a) * (d / 2 - 4), 1.6, col.text, clip);
    e.text(.micro, c.value, r.x + (r.w - e.measure(.micro, c.value)) / 2, r.y + r.h - 1, col.text, clip);
}

/// Normalised 0..1 position of a band control (for drags and the knob arc).
pub fn ctlNorm(b: P.EqBand, c: Ctl) f32 {
    return switch (c) {
        .freq => @floatCast(@log(@as(f64, b.freq_hz) / 10) / @log(3000.0)),
        .gain => (b.gain_db + 30) / 60,
        .q => @floatCast(@log(@as(f64, b.q) / 0.025) / @log(1600.0)),
        .thresh => (b.dyn_thresh_db + 80) / 80,
        .range => (b.dyn_range_db + 30) / 60,
        .attack => @floatCast(@log(@as(f64, b.dyn_attack_ms) / 0.1) / @log(5000.0)),
        .release => @floatCast(@log(@as(f64, b.dyn_release_ms)) / @log(5000.0)),
        else => 0,
    };
}

pub fn ctlSet(b: *P.EqBand, c: Ctl, u_in: f32) void {
    const u = std.math.clamp(u_in, 0, 1);
    switch (c) {
        .freq => b.freq_hz = @floatCast(10 * std.math.pow(f64, 3000, u)),
        .gain => b.gain_db = @round((-30 + 60 * u) * 100) / 100,
        .q => b.q = @floatCast(std.math.clamp(0.025 * std.math.pow(f64, 1600, u), 0.025, 40)),
        .thresh => b.dyn_thresh_db = -80 + 80 * u,
        .range => b.dyn_range_db = -30 + 60 * u,
        .attack => b.dyn_attack_ms = @floatCast(0.1 * std.math.pow(f64, 5000, u)),
        .release => b.dyn_release_ms = @floatCast(std.math.clamp(std.math.pow(f64, 5000, u), 1, 5000)),
        else => {},
    }
}

fn bandPanel(v: *View, did: []const u8, dev: *const core.Device, bi: u8, g: Rect, range: f32) void {
    const k = &v.lk;
    const b = dev.eq[bi];
    if (!b.on) return;
    const r = nodeRect(g, b, range);
    // below the node when there is room, else above; kept inside the display
    const below = r.y + r.h + 10 + panel_h < g.y + g.h - 12;
    const px = std.math.clamp(r.x + r.w / 2 - panel_w / 2, g.x + 4, g.x + g.w - panel_w - 4);
    const py = if (below) r.y + r.h + 10 else r.y - 10 - panel_h;
    const bc = bandColor(bi, 255);
    k.box(.{
        .id = k.fmt("{s}.band_panel", .{did}),
        .role = "group",
        .name = k.fmt("Band {d}", .{bi + 1}),
        .w = .fixed,
        .wv = panel_w,
        .h = .fixed,
        .hv = panel_h,
        .dir = .column,
        .pad = .{ .l = 6, .r = 6, .t = 4, .b = 4 },
        .gap = 3,
        .bg = col.panel,
        .radius = 5,
        .border = tk.withAlpha(bc, 120),
        .floating = .{ .parent_anchor = .{ (px - g.x) / g.w, (py - g.y) / g.h }, .self_anchor = .{ 0, 0 }, .z = 6, .capture = true },
    });
    defer k.end();
    const C = struct {
        fn chip(v_: *View, did_: []const u8, d: Id, band: u8, c: Ctl, label: []const u8, on: bool, w: f32, color: tk.Rgba) void {
            const kk = &v_.lk;
            wg.button(kk, &v_.tok, LK.Opts{
                .id = kk.fmt("{s}.band_panel.{s}", .{ did_, @tagName(c) }),
                .tag = .{ .eq_ctl = .{ .dev = d, .band = band, .ctl = @intFromEnum(c) } },
                .role = "button",
                .name = @tagName(c),
                .value = kk.fmt("{{\"label\":\"{s}\"}}", .{label}),
                .states = kk.fmt(",\"checked\":{}", .{on}),
                .actions = "[\"click\"]",
                .w = .fixed,
                .wv = w,
                .h = .fixed,
                .hv = 15,
            }, label, on, color);
        }
        fn val(v_: *View, did_: []const u8, d: Id, band: u8, bb: P.EqBand, c: Ctl, label: []const u8, value: []const u8, color: tk.Rgba) void {
            const kk = &v_.lk;
            const hot = switch (v_.hover) {
                .eq_ctl => |h| h.dev == d and h.band == band and h.ctl == @intFromEnum(c),
                else => false,
            };
            kk.leaf(.{
                .id = kk.fmt("{s}.band_panel.{s}", .{ did_, @tagName(c) }),
                .tag = .{ .eq_ctl = .{ .dev = d, .band = band, .ctl = @intFromEnum(c) } },
                .role = "knob",
                .name = label,
                .value = kk.fmt("{{\"current\":{d:.4},\"text\":\"{s}\"}}", .{ ctlNorm(bb, c), value }),
                .actions = "[\"drag\",\"scroll\",\"double_click\"]",
                .w = .fixed,
                .wv = 40,
                .h = .fixed,
                .hv = 46,
                .custom = drawVal,
                .custom_ctx = kk.keep(ValCtx, .{ .u = ctlNorm(bb, c), .label = label, .value = value, .color = color, .hot = hot }),
            });
        }
    };
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 15, .gap = 3, .cross = .center });
        defer k.end();
        k.text(k.fmt("{d}", .{bi + 1}), .{ .face = .xs_medium, .color = bc });
        C.chip(v, did, dev.id, bi, .shape, shape_label[@intFromEnum(b.kind)], false, 62, bc);
        if (P.eqIsCut(b.kind)) C.chip(v, did, dev.id, bi, .slope, k.fmt("{d} dB/oct", .{b.slope_db}), false, 56, bc);
        C.chip(v, did, dev.id, bi, .place, place_label[@intFromEnum(b.place)], b.place != .stereo, 38, bc);
        if (P.eqHasGain(b.kind)) C.chip(v, did, dev.id, bi, .dyn, "Dyn", b.dyn, 24, bc);
        if (b.dyn and P.eqHasGain(b.kind)) C.chip(v, did, dev.id, bi, .ext, "Ext", b.dyn_ext, 22, bc);
        k.leaf(.{ .w = .grow });
        C.chip(v, did, dev.id, bi, .bypass, "On", !b.bypass, 20, bc);
        C.chip(v, did, dev.id, bi, .solo, "S", false, 14, bc);
        C.chip(v, did, dev.id, bi, .remove, "×", false, 14, bc);
    }
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 48, .gap = 2 });
        defer k.end();
        var fb: [24]u8 = undefined;
        C.val(v, did, dev.id, bi, b, .freq, "FREQ", k.fmt("{s}", .{fmtFreq(&fb, b.freq_hz)}), bc);
        if (P.eqHasGain(b.kind)) C.val(v, did, dev.id, bi, b, .gain, "GAIN", k.fmt("{s}{d:.2}", .{ if (b.gain_db > 0) "+" else "", b.gain_db }), bc);
        C.val(v, did, dev.id, bi, b, .q, if (P.eqIsCut(b.kind)) "RES" else "Q", k.fmt("{d:.3}", .{b.q}), bc);
        if (b.dyn and P.eqHasGain(b.kind)) {
            C.val(v, did, dev.id, bi, b, .thresh, "THRESH", k.fmt("{d:.1}", .{b.dyn_thresh_db}), bc);
            C.val(v, did, dev.id, bi, b, .range, "RANGE", k.fmt("{s}{d:.1}", .{ if (b.dyn_range_db > 0) "+" else "", b.dyn_range_db }), bc);
            C.val(v, did, dev.id, bi, b, .attack, "ATTACK", k.fmt("{d:.1} ms", .{b.dyn_attack_ms}), bc);
            C.val(v, did, dev.id, bi, b, .release, "RELEASE", k.fmt("{d:.0} ms", .{b.dyn_release_ms}), bc);
        }
    }
}

// ---------------------------------------------------------------- band menu (right-click)

fn bandMenu(v: *View, did: []const u8, dev: *const core.Device, bi: u8, g: Rect, range: f32) void {
    const k = &v.lk;
    const b = dev.eq[bi];
    const r = nodeRect(g, b, range);
    const rows: f32 = 9 + 1 + 5 + 1 + 3 + 2 + (if (P.eqIsCut(b.kind)) @as(f32, 8) else 0);
    const h = rows * menu_row + 8;
    const mx = if (r.x + r.w + 6 + menu_w < g.x + g.w) r.x + r.w + 6 else r.x - 6 - menu_w;
    const my = std.math.clamp(r.y, g.y + 2, @max(g.y + 2, g.y + g.h - h - 2));
    k.box(.{
        .id = k.fmt("{s}.menu", .{did}),
        .role = "menu",
        .name = k.fmt("Band {d} menu", .{bi + 1}),
        .w = .fixed,
        .wv = menu_w,
        .h = .fixed,
        .hv = h,
        .dir = .column,
        .pad = .{ .l = 4, .r = 4, .t = 4, .b = 4 },
        .bg = col.panel,
        .radius = 4,
        .border = col.panel_line,
        .floating = .{ .parent_anchor = .{ (mx - g.x) / g.w, (my - g.y) / g.h }, .self_anchor = .{ 0, 0 }, .z = 8, .capture = true },
    });
    defer k.end();
    const C = struct {
        fn item(v_: *View, did_: []const u8, d: Id, band: u8, it: u8, label: []const u8, on: bool) void {
            const kk = &v_.lk;
            kk.box(.{
                .id = kk.fmt("{s}.menu.{d}", .{ did_, it }),
                .tag = .{ .eq_menu = .{ .dev = d, .band = band, .item = it } },
                .role = "menuitem",
                .name = label,
                .states = kk.fmt(",\"checked\":{}", .{on}),
                .actions = "[\"click\"]",
                .w = .grow,
                .h = .fixed,
                .hv = menu_row,
                .pad = .{ .l = 4 },
                .cross = .center,
                .bg = if (on) tk.rgba(255, 255, 255, 26) else null,
                .radius = 2,
            });
            defer kk.end();
            kk.text(label, .{ .face = .micro, .color = if (on) col.curve else col.text });
        }
        fn sep(v_: *View) void {
            v_.lk.leaf(.{ .w = .grow, .h = .fixed, .hv = menu_row });
        }
    };
    for (shape_label, 0..) |l, i| C.item(v, did, dev.id, bi, @intCast(i), l, @intFromEnum(b.kind) == i);
    C.sep(v);
    if (P.eqIsCut(b.kind)) {
        for ([_]u8{ 6, 12, 18, 24, 36, 48, 72, 96 }, 0..) |sl, i| C.item(v, did, dev.id, bi, @intCast(menu_slope0 + i), k.fmt("{d} dB/oct", .{sl}), b.slope_db == sl);
    }
    for (place_label, 0..) |l, i| C.item(v, did, dev.id, bi, @intCast(menu_place0 + i), l, @intFromEnum(b.place) == i);
    C.sep(v);
    C.item(v, did, dev.id, bi, menu_dyn, "Dynamic", b.dyn);
    C.item(v, did, dev.id, bi, menu_bypass, "Bypass", b.bypass);
    C.item(v, did, dev.id, bi, menu_delete, "Delete", false);
    C.sep(v);
    C.item(v, did, dev.id, bi, menu_report, @import("ctx_menu.zig").report_label, false);
}

pub const menu_slopes = [_]u8{ 6, 12, 18, 24, 36, 48, 72, 96 };

// ---------------------------------------------------------------- interaction

fn devOf(p: *const core.Project, id: Id) ?*const core.Device {
    const loc = p.findDevice(id) orelse return null;
    const d = &p.tracks.items[loc.track].devices.items[loc.device];
    return if (d.kind == .eq) d else null;
}

fn bandKey(dev: Id, band: u8) u64 {
    return (dev *% 0x51ED27) ^ (@as(u64, band) << 56) ^ 0xC0FFEE;
}

fn setBand(v: *View, dev: Id, band: u8, val: P.EqBand, coalesce: u64) void {
    v.edit(.{ .set_eq_band = .{ .device = dev, .band = band, .value = val } }, coalesce);
}

fn setCfg(v: *View, dev: Id, cfg: P.EqConfig, coalesce: u64) void {
    v.edit(.{ .set_eq_config = .{ .device = dev, .value = cfg } }, coalesce);
}

/// A new band at (x, y) of the display: shape by position (Pro-Q: cuts at the far edges,
/// shelves near them, bell elsewhere). Returns the band index used.
pub fn addAt(v: *View, p: *const core.Project, dev: Id, g: Rect, x: f32, y: f32) ?u8 {
    const d = devOf(p, dev) orelse return null;
    const range = displayRange(&d.eq_cfg);
    const fx = (x - g.x) / g.w;
    var i: u8 = 0;
    while (i < nb) : (i += 1) {
        const cur = v.pendingBand(dev, i, d.eq[i]);
        if (cur.on) continue;
        var val: P.EqBand = .{ .on = true };
        val.freq_hz = @floatCast(std.math.clamp(freqAt(g, x), 10, 30_000));
        val.kind = if (fx < 0.05) .low_cut else if (fx > 0.95) .high_cut else if (fx < 0.14) .low_shelf else if (fx > 0.86) .high_shelf else .bell;
        if (P.eqHasGain(val.kind)) val.gain_db = @round(std.math.clamp(dbAt(g, y, range), -range, range) * 10) / 10;
        val.q = if (P.eqIsCut(val.kind)) 0.707 else 1;
        setBand(v, dev, i, val, 0);
        return i;
    }
    return null;
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8, right: bool) bool {
    switch (target) {
        .eq_band => |b| {
            const d = devOf(p, b.dev) orelse return true;
            const s = state(v, b.dev) orelse return true;
            const cur = v.pendingBand(b.dev, b.band, d.eq[b.band]);
            s.sel = b.band;
            v.sel_band = b.band;
            v.sel_device = b.dev;
            if (right or mods.ctrl) {
                s.menu = if (s.menu != null and s.menu.? == b.band) null else b.band;
                return true;
            }
            s.menu = null;
            if (clicks >= 2) {
                var val = cur;
                val.on = false;
                setBand(v, b.dev, b.band, val, 0);
                s.sel = null;
                return true;
            }
            if (mods.alt) {
                s.soloing = true;
                v.req(.{ .eq_solo = .{ .device = b.dev, .band = b.band } });
            }
            v.drag = .{ .band = .{ .dev = b.dev, .band = b.band, .value0 = cur } };
            v.gestureBegin(.{ .owner = b.dev, .param = P.params.eq(b.band, P.params.eq_gain) }, vw.pui.fromReal(.eq_gain, cur.gain_db));
            return true;
        },
        .eq_curve => |dev| {
            const s = state(v, dev) orelse return true;
            s.menu = null;
            if (clicks >= 2) {
                const g = parts(vw.devices.devLayout(v, L, p, dev)).display;
                if (addAt(v, p, dev, g, x, y)) |i| s.sel = i;
            } else s.sel = null;
            return true;
        },
        .eq_ctl => |c| {
            const d = devOf(p, c.dev) orelse return true;
            const s = state(v, c.dev) orelse return true;
            var val = v.pendingBand(c.dev, c.band, d.eq[c.band]);
            const ctl: Ctl = @enumFromInt(c.ctl);
            switch (ctl) {
                .freq, .gain, .q, .thresh, .range, .attack, .release => {
                    if (clicks >= 2) {
                        // double-click: back to the default
                        const def: P.EqBand = .{};
                        switch (ctl) {
                            .gain => val.gain_db = 0,
                            .q => val.q = if (P.eqIsCut(val.kind)) 0.707 else 1,
                            .thresh => val.dyn_thresh_db = def.dyn_thresh_db,
                            .range => val.dyn_range_db = def.dyn_range_db,
                            .attack => val.dyn_attack_ms = def.dyn_attack_ms,
                            .release => val.dyn_release_ms = def.dyn_release_ms,
                            else => {},
                        }
                        setBand(v, c.dev, c.band, val, 0);
                        return true;
                    }
                    v.drag = .{ .eq_ctl = .{ .dev = c.dev, .band = c.band, .ctl = c.ctl, .y0 = y, .u0 = ctlNorm(val, ctl), .value0 = val } };
                },
                .shape => {
                    val.kind = @enumFromInt((@as(u8, @intFromEnum(val.kind)) + (if (mods.shift) @as(u8, 8) else 1)) % 9);
                    setBand(v, c.dev, c.band, val, 0);
                },
                .slope => {
                    const idx = std.mem.indexOfScalar(u8, &menu_slopes, val.slope_db) orelse 1;
                    val.slope_db = menu_slopes[(idx + (if (mods.shift) menu_slopes.len - 1 else 1)) % menu_slopes.len];
                    setBand(v, c.dev, c.band, val, 0);
                },
                .place => {
                    val.place = @enumFromInt((@as(u8, @intFromEnum(val.place)) + 1) % 5);
                    setBand(v, c.dev, c.band, val, 0);
                },
                .dyn => {
                    val.dyn = !val.dyn;
                    setBand(v, c.dev, c.band, val, 0);
                },
                .ext => {
                    val.dyn_ext = !val.dyn_ext;
                    setBand(v, c.dev, c.band, val, 0);
                },
                .bypass => {
                    val.bypass = !val.bypass;
                    setBand(v, c.dev, c.band, val, 0);
                },
                .solo => {
                    s.soloing = true;
                    v.req(.{ .eq_solo = .{ .device = c.dev, .band = c.band } });
                },
                .remove => {
                    val.on = false;
                    setBand(v, c.dev, c.band, val, 0);
                    s.sel = null;
                },
            }
            return true;
        },
        .eq_menu => |m| {
            const d = devOf(p, m.dev) orelse return true;
            const s = state(v, m.dev) orelse return true;
            if (m.item == menu_report) { // D157
                s.menu = null;
                @import("ctx_menu.zig").reportAt(v, @import("area_tree.zig").nil, .devices, "eq", x, y);
                return true;
            }
            var val = v.pendingBand(m.dev, m.band, d.eq[m.band]);
            if (m.item < 9) {
                val.kind = @enumFromInt(m.item);
            } else if (m.item >= menu_slope0 and m.item < menu_slope0 + menu_slopes.len) {
                val.slope_db = menu_slopes[m.item - menu_slope0];
            } else if (m.item >= menu_place0 and m.item < menu_place0 + 5) {
                val.place = @enumFromInt(m.item - menu_place0);
            } else switch (m.item) {
                menu_dyn => val.dyn = !val.dyn,
                menu_bypass => val.bypass = !val.bypass,
                menu_delete => {
                    val.on = false;
                    s.sel = null;
                },
                else => {},
            }
            setBand(v, m.dev, m.band, val, 0);
            s.menu = null;
            return true;
        },
        .eq_cfg => |c| {
            const d = devOf(p, c.dev) orelse return true;
            const s = state(v, c.dev) orelse return true;
            var cfg = d.eq_cfg;
            const ctl: Cfg = @enumFromInt(c.ctl);
            const back = mods.shift;
            switch (ctl) {
                .phase => cfg.phase = @enumFromInt((@as(u8, @intFromEnum(cfg.phase)) + @as(u8, if (back) 2 else 1)) % 3),
                .quality => cfg.lin_quality = @enumFromInt((@as(u8, @intFromEnum(cfg.lin_quality)) + @as(u8, if (back) 2 else 1)) % 3),
                .pre => cfg.ana_pre = !cfg.ana_pre,
                .post => cfg.ana_post = !cfg.ana_post,
                .range => cfg.ana_range_db = switch (cfg.ana_range_db) {
                    60 => 90,
                    90 => 120,
                    else => 60,
                },
                .speed => cfg.ana_speed = @enumFromInt((@as(u8, @intFromEnum(cfg.ana_speed)) + @as(u8, if (back) 4 else 1)) % 5),
                .tilt => cfg.ana_tilt = if (cfg.ana_tilt == 4.5) 0 else if (cfg.ana_tilt == 0) 3 else 4.5,
                .freeze => {
                    s.freeze = !s.freeze;
                    return true;
                },
                .collide => cfg.collide = nextTrack(p, c.dev, cfg.collide),
                .display => cfg.display_db = switch (cfg.display_db) {
                    3 => 6,
                    6 => 12,
                    12 => 30,
                    else => 3,
                },
                .scale => {
                    v.drag = .{ .eq_cfg = .{ .dev = c.dev, .ctl = c.ctl, .y0 = y, .x0 = x, .cfg0 = cfg } };
                    if (clicks >= 2) cfg.gain_scale = 1 else return true;
                },
                .auto_gain => cfg.auto_gain = !cfg.auto_gain,
                .out_gain, .out_pan => {
                    v.drag = .{ .eq_cfg = .{ .dev = c.dev, .ctl = c.ctl, .y0 = y, .x0 = x, .cfg0 = cfg } };
                    if (clicks >= 2) {
                        if (ctl == .out_gain) cfg.out_gain_db = 0 else cfg.out_pan = 0;
                    } else return true;
                },
                .expand => {
                    const tr = vw.devices.rackTrack(v, p) orelse return true;
                    _ = tr;
                    // "full-screen-ish" (D61): the rack's width and ~60 % of the window height
                    if (v.dev_w.get(c.dev) != null) {
                        _ = v.dev_w.remove(c.dev);
                        v.bottom_h[@intFromEnum(v.bottom)] = null;
                    } else {
                        const rack = vw.devices.rackRect(v, L, p);
                        v.dev_w.put(v.gpa, c.dev, rack.w) catch {};
                        v.bottom_h[@intFromEnum(v.bottom)] = @min(@round(v.h * 0.6), v.bottomMax());
                    }
                    return true;
                },
            }
            setCfg(v, c.dev, cfg, 0);
            return true;
        },
        else => return false,
    }
}

/// The next track after `cur` (skipping the EQ's own track), then off.
fn nextTrack(p: *const core.Project, dev: Id, cur: Id) Id {
    const own = if (p.findDevice(dev)) |loc| p.tracks.items[loc.track].id else P.none;
    var take = cur == P.none;
    for (p.tracks.items) |t| {
        if (t.id == own) continue;
        if (take) return t.id;
        if (t.id == cur) take = true;
    }
    return P.none;
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag) {
        .band => |d| {
            const dv = devOf(p, d.dev) orelse return;
            const range = displayRange(&dv.eq_cfg);
            const g = parts(vw.devices.devLayout(v, L, p, d.dev)).display;
            var val = d.value0;
            val.freq_hz = @floatCast(std.math.clamp(freqAt(g, x), 10, 30_000));
            if (P.eqHasGain(val.kind)) val.gain_db = @round(std.math.clamp(dbAt(g, y, range), -30, 30) * 10) / 10;
            setBand(v, d.dev, d.band, val, v.dragKey(7, d.dev *% 31 + d.band));
            v.gestureChange(vw.pui.fromReal(.eq_gain, val.gain_db));
        },
        .eq_ctl => |d| {
            var val = d.value0;
            const k: f32 = if (mods.shift) 0.1 else 1;
            ctlSet(&val, @enumFromInt(d.ctl), d.u0 + (d.y0 - y) / 200 * k);
            setBand(v, d.dev, d.band, val, v.dragKey(11, d.dev *% 131 + d.band * 16 + d.ctl));
        },
        .eq_cfg => |d| {
            var cfg = d.cfg0;
            const k: f32 = if (mods.shift) 0.1 else 1;
            const dy = (d.y0 - y) + (x - d.x0);
            switch (@as(Cfg, @enumFromInt(d.ctl))) {
                .out_gain => cfg.out_gain_db = std.math.clamp(@round((d.cfg0.out_gain_db + dy * 0.1 * k) * 10) / 10, -36, 36),
                .out_pan => cfg.out_pan = std.math.clamp(d.cfg0.out_pan + dy * 0.005 * k, -1, 1),
                .scale => cfg.gain_scale = std.math.clamp(@round((d.cfg0.gain_scale + dy * 0.005 * k) * 100) / 100, 0, 2),
                else => return,
            }
            setCfg(v, d.dev, cfg, v.dragKey(12, d.dev *% 7 + d.ctl));
        },
        else => {},
    }
}

/// Release: an alt-held solo ends.
pub fn pointerUp(v: *View) void {
    var it = v.eq_states.iterator();
    while (it.next()) |e| if (e.value_ptr.*.soloing) {
        e.value_ptr.*.soloing = false;
        v.req(.{ .eq_solo = .{ .device = e.key_ptr.*, .band = null } });
    };
}

/// Wheel: Q on a node (cuts: slope), alt = dynamic range; a value control moves by steps.
pub fn scrolled(v: *View, p: *const core.Project, target: vw.Target, dy: f32, mods: T.Mods) bool {
    switch (target) {
        .eq_band => |b| {
            const d = devOf(p, b.dev) orelse return true;
            var val = v.pendingBand(b.dev, b.band, d.eq[b.band]);
            const k: f32 = if (mods.shift) 0.2 else 1;
            if (mods.alt and val.dyn) {
                val.dyn_range_db = std.math.clamp(val.dyn_range_db - dy * 0.05 * k, -30, 30);
            } else if (P.eqIsCut(val.kind) and !mods.cmd) {
                const idx = std.mem.indexOfScalar(u8, &menu_slopes, val.slope_db) orelse 1;
                const up = dy < 0;
                const ni = if (up) @min(menu_slopes.len - 1, idx + 1) else idx -| 1;
                val.slope_db = menu_slopes[ni];
            } else {
                val.q = std.math.clamp(val.q * @exp(-dy * 0.01 * k), 0.025, 40);
            }
            setBand(v, b.dev, b.band, val, bandKey(b.dev, b.band));
            return true;
        },
        .eq_ctl => |c| {
            const d = devOf(p, c.dev) orelse return true;
            var val = v.pendingBand(c.dev, c.band, d.eq[c.band]);
            const ctl: Ctl = @enumFromInt(c.ctl);
            ctlSet(&val, ctl, ctlNorm(val, ctl) - dy * (if (mods.shift) @as(f32, 0.0005) else 0.003));
            setBand(v, c.dev, c.band, val, bandKey(c.dev, c.band) ^ c.ctl);
            return true;
        },
        else => return false,
    }
}
