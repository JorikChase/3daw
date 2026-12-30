//! EQ v2 editor (D61, D16, D175, D176): flagship parametric & dynamic EQ on the D55 kit.
//!
//!  - theme-adaptive luminous display (all 42 themes, light & dark, ≥ 4.5:1 contrast): log
//!    frequency 10 Hz – 30 kHz, EQ dB scale (±3/6/12/30) at the right, optional D16 scrolling
//!    spectrogram backdrop (`Spec`), piano strip and frequency labels on the bottom axis;
//!  - live spectrum behind the curve (post + pre + collision + D175 hover stillness peak-hold
//!    with smooth decay + D176 narrow resonance & 150–450 Hz low-mid mud coloring with 1-click
//!    hot-peak cut pins);
//!  - rich luminous per-band translucent fills, direct Dynamic EQ manipulation (outer dynamic ring
//!    & live GR arc on nodes, draggable dynamic-range handle on the graph, Shift+Alt+drag, live
//!    modulated curves + glowing GR/expansion ribbon between static and live curves, 1-click Auto
//!    threshold & live GR readout in the floating band panel);
//!  - round band nodes in per-band colours; floating band panel next to the selected node;
//!    right-click (or ctrl-click) opens the band menu; output meter at the right; bottom bar with
//!    phase mode, analyzer, Spec toggle, collision track, display range, gain scale, auto gain,
//!    output gain/pan, expand.
//! Interaction (view.zig dispatches here): drag a node = freq/gain, Shift+Alt+drag or drag the
//! dynamic handle = dynamic range (±30 dB), wheel = Q (cuts: slope), shift = fine, alt+wheel =
//! dynamic range, alt-hold = solo, double-click empty = add (low cut / high cut at the edges,
//! shelves near them, bell elsewhere), double-click a node = remove.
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
pub const panel_w_dyn: f32 = 384;
pub const panel_w_compact: f32 = 236;
pub const panel_h: f32 = 76;
pub const menu_w: f32 = 132;
pub const menu_row: f32 = 15;

/// D175: frames of pointer stillness inside the EQ display before hover max-hold engages (~0.33 s @ 60 fps).
pub const hover_still_threshold: u16 = 20;
/// D175: pointer movement (points) tolerated while counting stillness.
pub const hover_move_eps: f32 = 2.0;
/// D175: per-frame decay (dB) of the max-hold contour once pointer moves or leaves (~45 dB/s @ 60 fps).
pub const hold_decay_per_frame: f32 = 0.75;
/// D176: maximum clickable hot resonance / low-mid mud peak pins tracked simultaneously.
pub const max_hot_peaks: usize = 4;
/// D16: scrolling spectrogram backdrop resolution (rows = time slices, cols = log-frequency bins).
pub const spec_rows: usize = 36;
pub const spec_cols: usize = 64;

// ---------------------------------------------------------------- per-device view state

pub const Ctl = enum(u8) {
    freq,
    gain,
    q,
    thresh,
    range,
    attack,
    release,
    shape,
    slope,
    place,
    dyn,
    bypass,
    solo,
    remove,
    ext,
    /// Direct draggable dynamic-range handle on the EQ graph (±30 dB).
    dyn_handle,
    /// 1-click Auto-threshold in the floating band panel.
    dyn_auto,
};

pub const Cfg = enum(u8) {
    phase,
    quality,
    pre,
    post,
    range,
    speed,
    tilt,
    freeze,
    collide,
    display,
    scale,
    auto_gain,
    out_gain,
    out_pan,
    expand,
    /// D16: toggle live scrolling spectrogram backdrop behind the EQ curve.
    spec,
    /// D176: clickable hot-peak cut pins (0..max_hot_peaks-1).
    hot_peak_0,
    hot_peak_1,
    hot_peak_2,
    hot_peak_3,
};

/// Band menu items: shapes 0..8, slopes 16..31 (6..96 dB/oct), placements 32..36, then actions.
pub const menu_slope0 = 16;
pub const menu_place0 = 32;
pub const menu_dyn = 40;
pub const menu_bypass = 41;
pub const menu_delete = 42;
/// D157: the band menu ends with Report an issue… too.
pub const menu_report = 43;

pub const HotPeak = struct {
    col: u16 = 0,
    freq_hz: f32 = 0,
    db: f32 = -150,
    score: f32 = 0,
    mud: bool = false,
    suggested_q: f32 = 6.5,
    suggested_gain_db: f32 = -4.5,
};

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

    // ---- D175: hover stillness max-hold peak accumulation
    hover_last_ptr: [2]f32 = .{ -1, -1 },
    hover_still_frames: u16 = 0,
    hold_active: bool = false,
    hold_db: [T.eq_max_cols]f32 = @splat(-150),

    // ---- D176: resonance & low-mid mud prominence + hot peaks
    res_score: [T.eq_max_cols]f32 = @splat(0),
    res_persist: [T.eq_max_cols]f32 = @splat(0),
    hot_peaks: [max_hot_peaks]HotPeak = @splat(.{}),
    n_hot_peaks: usize = 0,

    // ---- D16: scrolling spectrogram backdrop
    spec_on: bool = false,
    spec_buf: [spec_rows][spec_cols]u8 = @splat(@splat(0)),
    spec_head: u16 = 0,
    spec_filled: u16 = 0,
    spec_div: u8 = 0,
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

// ---------------------------------------------------------------- look (theme-adaptive, all 42 themes)

const Palette = struct {
    light: bool,
    bg_top: tk.Rgba,
    bg_bot: tk.Rgba,
    grid: tk.Rgba,
    grid_hi: tk.Rgba,
    zero_line: tk.Rgba,
    label: tk.Rgba,
    db_label: tk.Rgba,
    post_fill: tk.Rgba,
    post_line: tk.Rgba,
    pre_fill: tk.Rgba,
    hold_line: tk.Rgba,
    other: tk.Rgba,
    collide: tk.Rgba,
    curve: tk.Rgba,
    curve_glow: tk.Rgba,
    curve_off: tk.Rgba,
    dyn_cut: tk.Rgba,
    dyn_boost: tk.Rgba,
    panel: tk.Rgba,
    panel_line: tk.Rgba,
    text: tk.Rgba,
    text_dim: tk.Rgba,
    badge_bg: tk.Rgba,
    badge_border: tk.Rgba,
    badge_text: tk.Rgba,
    key_white: tk.Rgba,
    key_black: tk.Rgba,
    piano_bg: tk.Rgba,
    meter: tk.Rgba,
    meter_hot: tk.Rgba,
    res_mid: tk.Rgba,
    res_hot: tk.Rgba,
};

fn paletteFor(t: *const tk.Tokens) Palette {
    const light = draw.lumOf(t.bg_app) > 0.5;
    if (light) {
        return .{
            .light = true,
            .bg_top = tk.mix(tk.rgba(246, 248, 252, 255), t.surface_inset, 0.40),
            .bg_bot = tk.mix(tk.rgba(232, 236, 244, 255), t.waveform_body, 0.40),
            .grid = tk.rgba(18, 24, 36, 22),
            .grid_hi = tk.rgba(18, 24, 36, 46),
            .zero_line = tk.rgba(18, 24, 36, 78),
            .label = tk.rgba(52, 60, 74, 255),
            .db_label = tk.rgba(120, 78, 10, 255),
            .post_fill = tk.rgba(56, 106, 170, 128),
            .post_line = tk.rgba(30, 76, 140, 224),
            .pre_fill = tk.rgba(104, 114, 132, 84),
            .hold_line = tk.rgba(26, 62, 136, 232),
            .other = tk.rgba(196, 102, 14, 220),
            .collide = tk.rgba(218, 34, 34, 255),
            .curve = tk.rgba(20, 26, 40, 255),
            .curve_glow = tk.withAlpha(t.accent, 88),
            .curve_off = tk.rgba(120, 126, 138, 200),
            .dyn_cut = tk.rgba(218, 68, 28, 255),
            .dyn_boost = tk.rgba(14, 146, 124, 255),
            .panel = tk.withAlpha(t.surface_panel, 248),
            .panel_line = tk.rgba(18, 24, 36, 52),
            .text = t.text_primary,
            .text_dim = t.text_secondary,
            .badge_bg = tk.rgba(252, 253, 255, 242),
            .badge_border = tk.rgba(18, 24, 36, 64),
            .badge_text = tk.rgba(20, 26, 38, 255),
            .key_white = tk.rgba(255, 255, 255, 210),
            .key_black = tk.rgba(38, 44, 54, 210),
            .piano_bg = tk.rgba(18, 24, 36, 36),
            .meter = tk.rgba(34, 152, 74, 255),
            .meter_hot = tk.rgba(214, 42, 34, 255),
            .res_mid = tk.rgba(216, 136, 0, 255),
            .res_hot = tk.rgba(216, 38, 24, 255),
        };
    }
    return .{
        .light = false,
        .bg_top = tk.mix(tk.rgba(30, 34, 42, 255), t.surface_panel, 0.30),
        .bg_bot = tk.mix(tk.rgba(15, 17, 22, 255), t.surface_inset, 0.42),
        .grid = tk.rgba(255, 255, 255, 16),
        .grid_hi = tk.rgba(255, 255, 255, 34),
        .zero_line = tk.rgba(255, 255, 255, 58),
        .label = tk.rgba(174, 184, 198, 255),
        .db_label = tk.rgba(232, 212, 132, 255),
        .post_fill = tk.rgba(86, 132, 178, 150),
        .post_line = tk.rgba(176, 214, 246, 224),
        .pre_fill = tk.rgba(72, 80, 98, 108),
        .hold_line = tk.rgba(238, 246, 255, 234),
        .other = tk.rgba(255, 170, 62, 212),
        .collide = tk.rgba(255, 54, 54, 255),
        .curve = tk.rgba(255, 240, 178, 255),
        .curve_glow = tk.rgba(255, 222, 124, 58),
        .curve_off = tk.rgba(150, 154, 162, 200),
        .dyn_cut = tk.rgba(255, 112, 62, 255),
        .dyn_boost = tk.rgba(68, 232, 198, 255),
        .panel = tk.withAlpha(t.surface_panel, 244),
        .panel_line = tk.rgba(255, 255, 255, 34),
        .text = t.text_primary,
        .text_dim = t.text_secondary,
        .badge_bg = tk.rgba(22, 26, 34, 232),
        .badge_border = tk.rgba(255, 255, 255, 52),
        .badge_text = tk.rgba(244, 248, 255, 255),
        .key_white = tk.rgba(196, 202, 210, 66),
        .key_black = tk.rgba(18, 20, 26, 210),
        .piano_bg = tk.rgba(0, 0, 0, 96),
        .meter = tk.rgba(116, 224, 142, 255),
        .meter_hot = tk.rgba(255, 72, 60, 255),
        .res_mid = tk.rgba(255, 210, 60, 255),
        .res_hot = tk.rgba(255, 72, 40, 255),
    };
}

const band_hues = [_][3]u8{
    .{ 255, 92, 96 },
    .{ 255, 166, 62 },
    .{ 246, 220, 68 },
    .{ 112, 226, 98 },
    .{ 62, 218, 206 },
    .{ 84, 158, 255 },
    .{ 162, 114, 255 },
    .{ 238, 102, 214 },
};

pub fn bandColor(i: usize, a: u8) tk.Rgba {
    const h = band_hues[i % band_hues.len];
    return tk.rgba(h[0], h[1], h[2], a);
}

fn bandColorFor(i: usize, a: u8, light: bool) tk.Rgba {
    const base = bandColor(i, a);
    if (!light) return base;
    return tk.withAlpha(tk.mix(base, tk.rgba(22, 26, 36, 255), 0.28), a);
}

/// D176: smoothly blend a spectrum colour from its base colour → amber-yellow → vibrant orange-red
/// wherever `score` (0..1) indicates narrow resonance or low-mid mud build-up.
pub fn resonanceColor(base: tk.Rgba, score: f32, pal: *const Palette) tk.Rgba {
    const a: u8 = @truncate(base >> 24);
    if (score <= 0.14) return base;
    if (score < 0.56) {
        const u = (score - 0.14) / 0.42;
        return tk.withAlpha(tk.mix(base, pal.res_mid, u), a);
    }
    const u = std.math.clamp((score - 0.56) / 0.44, 0, 1);
    return tk.withAlpha(tk.mix(pal.res_mid, pal.res_hot, u), a);
}

/// Crisp contrast-safe text colour on top of `bg`.
fn inkOn(bg: tk.Rgba) tk.Rgba {
    return if (draw.lumOf(bg) > 0.52) tk.rgba(16, 20, 28, 240) else tk.rgba(248, 250, 255, 245);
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

/// Position of a band's direct draggable dynamic-range handle on the EQ display.
pub fn dynHandlePos(g: Rect, b: P.EqBand, range: f32) [2]f32 {
    const x = xOf(g, b.freq_hz);
    const base_y = yOf(g, nodeDb(b, range), range);
    const min_sep: f32 = 15;
    const y_lo = g.y + 8;
    const y_hi = g.y + g.h - 18;
    if (b.dyn) {
        const tgt_db = std.math.clamp(b.gain_db + b.dyn_range_db, -range, range);
        var hy = std.math.clamp(yOf(g, tgt_db, range), y_lo, y_hi);
        if (@abs(hy - base_y) < min_sep) {
            const pref = if (b.dyn_range_db <= 0) base_y + min_sep else base_y - min_sep;
            const alt = if (b.dyn_range_db <= 0) base_y - min_sep else base_y + min_sep;
            hy = if (pref >= y_lo and pref <= y_hi) pref else std.math.clamp(alt, y_lo, y_hi);
        }
        return .{ x, hy };
    }
    // Selected non-dynamic band: subtle pull tab just below (or above if near the floor).
    const hy = if (base_y + min_sep <= y_hi) base_y + min_sep else base_y - min_sep;
    return .{ x, std.math.clamp(hy, y_lo, y_hi) };
}

/// Centre frequency (Hz) of analyzer column `c` of `cols`.
fn colCenterFreq(c: usize, cols: usize) f32 {
    const cf: f32 = @floatFromInt(c);
    const fa = @as(f32, @floatCast(f_lo)) * std.math.pow(f32, @floatCast(f_hi / f_lo), cf / @as(f32, @floatFromInt(cols)));
    const fb = @as(f32, @floatCast(f_lo)) * std.math.pow(f32, @floatCast(f_hi / f_lo), (cf + 1) / @as(f32, @floatFromInt(cols)));
    return @sqrt(fa * fb);
}

fn liveSpectrumSlice(fr: *const T.EqFrame) ?[]const f32 {
    const n: usize = @min(@as(usize, fr.cols), T.eq_max_cols);
    if (n < 2) return null;
    if (fr.has_post) return fr.post[0..n];
    if (fr.has_pre) return fr.pre[0..n];
    return null;
}

/// Smart Auto-threshold (dBFS) for a dynamic band at `freq_hz` estimated from the live spectrum
/// (de-tilted so it matches the band detector's true dBFS level).
pub fn autoThresholdDb(s: *const State, cfg: *const P.EqConfig, freq_hz: f32) f32 {
    if (!s.have_frame) return -24;
    const spec = liveSpectrumSlice(&s.frame) orelse return -24;
    const n = spec.len;
    const lo_f = freq_hz * 0.80;
    const hi_f = freq_hz * 1.25;
    var wsum: f32 = 0;
    var sum: f32 = 0;
    for (0..n) |c| {
        const fc = colCenterFreq(c, n);
        if (fc >= lo_f and fc <= hi_f) {
            const raw_db = spec[c] - cfg.ana_tilt * std.math.log2(@max(fc, 1) / 1000.0);
            const oct = std.math.log2(@max(fc, 1) / @max(freq_hz, 1));
            const w = @exp(-oct * oct * 32.0);
            sum += raw_db * w;
            wsum += w;
        }
    }
    if (wsum <= 1e-6) return -24;
    const lvl = sum / wsum;
    if (lvl < -75) return -24;
    return std.math.clamp(@round((lvl - 3.0) * 2.0) / 2.0, -60, -6);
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

// ---------------------------------------------------------------- D175 / D176 / D16 per-frame analysis

/// D175: track pointer stillness over the EQ display; accumulate live max-hold when still for
/// `hover_still_threshold` frames, and smoothly decay back to the live spectrum on leave/move.
pub fn updateHoverHold(v: *const View, s: *State, g: Rect) void {
    const px = v.pointer[0];
    const py = v.pointer[1];
    const inside = g.contains(px, py) and v.drag == .none and s.menu == null;
    if (inside) {
        const dx = px - s.hover_last_ptr[0];
        const dy = py - s.hover_last_ptr[1];
        const dist = @sqrt(dx * dx + dy * dy);
        if (s.hover_last_ptr[0] >= 0 and dist <= hover_move_eps) {
            s.hover_still_frames = @min(s.hover_still_frames +| 1, 600);
        } else {
            s.hover_still_frames = 0;
            s.hover_last_ptr = .{ px, py };
        }
    } else {
        s.hover_still_frames = 0;
        s.hover_last_ptr = .{ -1, -1 };
    }
    const spec = liveSpectrumSlice(&s.frame) orelse {
        s.hold_active = false;
        return;
    };
    const n = spec.len;
    const want_hold = inside and s.hover_still_frames >= hover_still_threshold;
    if (want_hold) {
        if (!s.hold_active) {
            @memcpy(s.hold_db[0..n], spec);
            s.hold_active = true;
        } else {
            for (s.hold_db[0..n], spec) |*h, d| h.* = @max(h.*, d);
        }
    } else {
        s.hold_active = false;
        for (s.hold_db[0..n], spec) |*h, d| h.* = @max(d, h.* - hold_decay_per_frame);
    }
}

fn holdVisible(s: *const State) bool {
    if (s.hold_active) return true;
    const spec = liveSpectrumSlice(&s.frame) orelse return false;
    for (s.hold_db[0..spec.len], spec) |h, d| if (h > d + 0.5) return true;
    return false;
}

/// D176: compute per-bin resonance & low-mid mud prominence scores + top clickable hot peaks
/// from the live spectrum (mirrors `dsp.analyzer.computeResonance` / `detectHotPeaks`).
pub fn updateResonance(s: *State) void {
    const spec = liveSpectrumSlice(&s.frame) orelse {
        s.n_hot_peaks = 0;
        return;
    };
    const n = spec.len;
    if (n < 8) {
        @memset(s.res_score[0..n], 0);
        s.n_hot_peaks = 0;
        return;
    }
    // ~60 fps temporal persistence (rise tau 0.14 s, fall tau 0.35 s)
    const rise_a: f32 = 0.112;
    const fall_a: f32 = 0.047;
    var top_db: f32 = -150;
    for (spec) |v| top_db = @max(top_db, v);
    if (top_db < -90) {
        for (s.res_persist[0..n], s.res_score[0..n]) |*p, *o| {
            p.* *= (1 - fall_a);
            if (p.* < 1e-4) p.* = 0;
            o.* = p.*;
        }
        s.n_hot_peaks = 0;
        return;
    }
    const clamp_floor = top_db - 60;
    var psum: [T.eq_max_cols + 1]f32 = undefined;
    psum[0] = 0;
    var anchor_sum: f32 = 0;
    var anchor_cnt: usize = 0;
    for (0..n) |c| {
        const vv = @max(spec[c], clamp_floor);
        psum[c + 1] = psum[c] + vv;
        const fc = colCenterFreq(c, n);
        if ((fc >= 60 and fc <= 135) or (fc >= 500 and fc <= 4000)) {
            anchor_sum += vv;
            anchor_cnt += 1;
        }
    }
    const anchor_db: f32 = if (anchor_cnt > 0) anchor_sum / @as(f32, @floatFromInt(anchor_cnt)) else top_db - 24;
    const w_out: usize = std.math.clamp(n / 16, 4, 24);
    const w_in: usize = @min(w_out - 2, std.math.clamp(n / 90, 1, 4));
    for (0..n) |c| {
        const lo_o = c -| w_out;
        const hi_o = @min(n, c + w_out + 1);
        const lo_i = c -| w_in;
        const hi_i = @min(n, c + w_in + 1);
        const cnt_o = hi_o - lo_o;
        const cnt_i = hi_i - lo_i;
        const local_env: f32 = if (cnt_o > cnt_i)
            ((psum[hi_o] - psum[lo_o]) - (psum[hi_i] - psum[lo_i])) / @as(f32, @floatFromInt(cnt_o - cnt_i))
        else
            @max(spec[c], clamp_floor);
        const prom_db = spec[c] - local_env;
        const level_gate = std.math.clamp((spec[c] - (top_db - 42)) / 18, 0, 1);
        const inst_narrow = std.math.clamp((prom_db - 5.5) / 10.0, 0, 1) * level_gate;

        const fc = colCenterFreq(c, n);
        const mud_w: f32 = if (fc >= 150 and fc <= 450)
            1
        else if (fc > 120 and fc < 150)
            (fc - 120) / 30
        else if (fc > 450 and fc < 520)
            (520 - fc) / 70
        else
            0;
        const inst_mud: f32 = if (mud_w > 0)
            std.math.clamp((spec[c] - anchor_db - 4.5) / 9.0, 0, 1) * level_gate * mud_w * 0.92
        else
            0;
        const inst = @max(inst_narrow, inst_mud);
        const a = if (inst > s.res_persist[c]) rise_a else fall_a;
        s.res_persist[c] = std.math.clamp(s.res_persist[c] + a * (inst - s.res_persist[c]), 0, 1);
        if (s.res_persist[c] < 1e-4) s.res_persist[c] = 0;
        s.res_score[c] = s.res_persist[c];
    }

    // Extract top non-overlapping hot peaks
    const min_score: f32 = 0.32;
    const min_sep: usize = @max(3, n / 32);
    var used: [T.eq_max_cols]bool = @splat(false);
    var count: usize = 0;
    while (count < max_hot_peaks) {
        var best_c: ?usize = null;
        var best_s: f32 = min_score;
        for (1..n - 1) |c| {
            if (used[c]) continue;
            const sc = s.res_score[c];
            if (sc < best_s) continue;
            if (sc < s.res_score[c - 1] or sc < s.res_score[c + 1]) continue;
            const fc = colCenterFreq(c, n);
            if (fc < 25 or fc > 18_000) continue;
            best_s = sc;
            best_c = c;
        }
        const c = best_c orelse break;
        const fc = colCenterFreq(c, n);
        const lo = c -| 4;
        const hi = @min(n, c + 5);
        var wide_bins: usize = 0;
        for (lo..hi) |j| if (spec[j] >= spec[c] - 3.0) {
            wide_bins += 1;
        };
        const is_mud = fc >= 145 and fc <= 460 and wide_bins >= 5;
        s.hot_peaks[count] = .{
            .col = @intCast(c),
            .freq_hz = fc,
            .db = spec[c],
            .score = best_s,
            .mud = is_mud,
            .suggested_q = if (is_mud) 1.6 else 6.5,
            .suggested_gain_db = if (is_mud) -3.5 else -@round((3.0 + 3.0 * best_s) * 2.0) / 2.0,
        };
        count += 1;
        const u_lo = c -| min_sep;
        const u_hi = @min(n, c + min_sep + 1);
        for (u_lo..u_hi) |j| used[j] = true;
    }
    s.n_hot_peaks = count;
}

/// D16: push the current analyzer column into the scrolling spectrogram waterfall buffer
/// (UI thread only — zero extra audio-thread work).
fn pushSpectrogram(s: *State, cfg: *const P.EqConfig) void {
    if (!s.spec_on or !s.have_frame or s.freeze) return;
    const spec = liveSpectrumSlice(&s.frame) orelse return;
    // Push every frame until buffer warms up, then every 2nd frame (~30 Hz scroll) for smooth history.
    if (s.spec_filled >= 4) {
        s.spec_div +%= 1;
        if ((s.spec_div & 1) != 0) return;
    }
    const n = spec.len;
    const top: f32 = 6;
    const bot: f32 = top - @as(f32, @floatFromInt(cfg.ana_range_db));
    const inv_span: f32 = 1.0 / @max(top - bot, 1.0);
    const row = &s.spec_buf[s.spec_head];
    for (0..spec_cols) |sc| {
        const c0 = (sc * n) / spec_cols;
        const c1 = @max(c0 + 1, ((sc + 1) * n) / spec_cols);
        var mx: f32 = -150;
        for (c0..@min(c1, n)) |c| mx = @max(mx, spec[c]);
        const u = std.math.clamp((mx - bot) * inv_span, 0, 1);
        row[sc] = @intFromFloat(@round(u * 255.0));
    }
    s.spec_head = @intCast((@as(usize, s.spec_head) + 1) % spec_rows);
    if (s.spec_filled < spec_rows) s.spec_filled += 1;
}

/// True if an active band already sits within ±12 % of `freq_hz` (no need to nag with a cut pin).
fn bandNearFreq(dev: *const core.Device, freq_hz: f32) bool {
    for (dev.eq) |b| {
        if (!b.on or b.bypass) continue;
        const ratio = b.freq_hz / @max(freq_hz, 1);
        if (ratio >= 0.88 and ratio <= 1.12) return true;
    }
    return false;
}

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

fn drawSpectrogram(e: *draw.Emitter, g: Rect, s: *const State, t: *const tk.Tokens, pal: *const Palette) void {
    if (!s.spec_on or s.spec_filled == 0) return;
    const piano_h: f32 = 9;
    const area_h = @max(12, g.h - piano_h);
    const cell_w = g.w / @as(f32, spec_cols);
    const cell_h = area_h / @as(f32, spec_rows);
    const ramp = &t.ramps[@intFromEnum(tk.RampId.heat)];
    const rows_n: usize = s.spec_filled;
    for (0..rows_n) |age| {
        // age 0 = newest at the top, scrolling downward into history
        const idx = (s.spec_head + spec_rows - 1 - age) % spec_rows;
        const row = &s.spec_buf[idx];
        const y = g.y + @as(f32, @floatFromInt(age)) * cell_h;
        const age_fade: f32 = 1.0 - 0.55 * (@as(f32, @floatFromInt(age)) / @as(f32, spec_rows));
        for (0..spec_cols) |sc| {
            const v = row[sc];
            if (v < 20) continue;
            const u: f32 = @as(f32, @floatFromInt(v)) / 255.0;
            const base_c = if (pal.light)
                tk.mix(tk.rgba(52, 118, 198, 255), tk.rgba(218, 72, 24, 255), u)
            else
                ramp[v];
            const alpha_f = (0.08 + u * u * 0.44) * age_fade;
            const a: u8 = @intFromFloat(std.math.clamp(alpha_f * 255.0, 4, 150));
            e.rect(.{
                .x = g.x + @as(f32, @floatFromInt(sc)) * cell_w,
                .y = y,
                .w = cell_w + 0.6,
                .h = cell_h + 0.6,
            }, tk.withAlpha(base_c, a), 0, g);
        }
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
    const pal = paletteFor(&v.tok);
    ensureCurves(v, s, dev, c.fs, g);
    if (s.n < 2) return;
    const hot_band: ?usize = switch (v.hover) {
        .eq_band => |b| if (b.dev == dev.id) b.band else null,
        .eq_ctl => |b| if (b.dev == dev.id and b.ctl == @intFromEnum(Ctl.dyn_handle)) b.band else null,
        else => null,
    };
    if (v.tok.look.skinned()) { // D76 Console: same display, instrument drawing + D16/D175/D176/Dyn overlays
        @import("console_eq.zig").display(&v.tok, e, g, dev, s, hot_band, v.scale);
        drawSpectrogram(e, g, s, &v.tok, &pal);
        drawDynOverlays(e, g, dev, s, range, &pal);
        if (s.have_frame) drawHoldAndHotPeaks(e, g, s, cfg, &pal);
        return drawReadout(v, e, g, dev, s, hot_band, range, &pal);
    }
    // background (theme-adaptive: deep slate on dark themes, clean studio surface on light themes)
    e.rect(g, pal.bg_bot, 3, g);
    e.vfade(g, pal.bg_top, 0, g);
    // D16: scrolling spectrogram backdrop (behind grid & curves)
    drawSpectrogram(e, g, s, &v.tok, &pal);
    // frequency grid + labels
    var buf: [32]u8 = undefined;
    const grid_f = [_]f64{ 20, 30, 40, 50, 60, 70, 80, 90, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000, 20000 };
    for (grid_f) |f| {
        const major = f == 100 or f == 1000 or f == 10000;
        e.rect(.{ .x = xOf(g, f), .y = g.y, .w = 1 / v.scale, .h = g.h }, if (major) pal.grid_hi else pal.grid, 0, g);
    }
    const lab_f = [_]f64{ 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000 };
    const lab_t = [_][]const u8{ "20", "50", "100", "200", "500", "1k", "2k", "5k", "10k", "20k" };
    const piano_h: f32 = 9;
    const lab_y = g.y + g.h - piano_h - 3;
    for (lab_f, lab_t) |f, l| e.text(.micro, l, xOf(g, f) + 2, lab_y, pal.label, g);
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
        e.rect(.{ .x = g.x, .y = y, .w = g.w, .h = 1 / v.scale }, if (db == 0) pal.zero_line else pal.grid, 0, g);
        if (db > -range and db < range) {
            const t = std.fmt.bufPrint(&buf, "{s}{d:.0}", .{ if (db > 0) "+" else "", db }) catch "";
            e.text(.micro, t, g.x + g.w - 4 - e.measure(.micro, t), y + 3, pal.db_label, g);
        }
    }
    // analyzer (spectrum behind the curve, with D175 hover max-hold + D176 resonance coloring)
    if (s.have_frame) drawSpectrum(e, g, s, cfg, &pal);
    // band curves (luminous per-band translucent fills + dynamic range envelopes + live GR ribbons)
    const n = s.n;
    var ys: [max_pts]f32 = undefined;
    var live_ys: [max_pts]f32 = undefined;
    var rng_ys: [max_pts]f32 = undefined;
    const y0 = yOf(g, 0, range);
    const cw = g.w / @as(f32, @floatFromInt(n - 1));
    for (dev.eq, 0..) |b, bi| {
        if (!b.on) continue;
        const sel = s.sel != null and s.sel.? == bi;
        const hot = sel or (hot_band != null and hot_band.? == bi);
        const bc = if (b.bypass) pal.curve_off else bandColorFor(bi, 255, pal.light);
        for (0..n) |i| ys[i] = yOf(g, @floatCast(std.math.clamp(s.band[bi][i], -range * 2, range * 2)), range);
        // Luminous per-band translucent wash (rich gradient when hovered/selected, subtle layered colour always)
        if (!b.bypass) {
            const fill_a: u8 = if (hot) (if (pal.light) 64 else 72) else (if (pal.light) 24 else 22);
            for (0..n) |i| {
                const h_bar = @abs(ys[i] - y0);
                if (h_bar < 0.5) continue;
                const x = xOf(g, s.freqs[i]);
                if (hot) {
                    e.vfade(.{ .x = x - cw / 2, .y = @min(ys[i], y0), .w = cw + 0.6, .h = h_bar }, tk.withAlpha(bc, fill_a), 0.28, g);
                } else {
                    e.rect(.{ .x = x - cw / 2, .y = @min(ys[i], y0), .w = cw + 0.6, .h = h_bar }, tk.withAlpha(bc, fill_a), 0, g);
                }
            }
        }
        // Dynamic band: range envelope + vibrant live GR/expansion ribbon + static/live dual curve
        if (b.dyn and P.eqHasGain(b.kind) and !b.bypass) {
            const live = s.frame.dyn_db[bi];
            const scale = if (b.gain_db != 0) (b.gain_db + b.dyn_range_db) / b.gain_db else 0;
            const live_active = @abs(live) > 0.05;
            const ribbon_col = if (live < 0) tk.mix(bc, pal.dyn_cut, 0.35) else tk.mix(bc, pal.dyn_boost, 0.35);
            const live_strength = std.math.clamp(@abs(live) / @max(@abs(b.dyn_range_db), 3.0), 0, 1);
            const ribbon_a: u8 = @intFromFloat(85 + live_strength * 85);
            for (0..n) |i| {
                const base = s.band[bi][i];
                const to: f64 = if (b.gain_db != 0) base * scale else base + b.dyn_range_db * bump(s.freqs[i], b);
                rng_ys[i] = yOf(g, @floatCast(std.math.clamp(to, -range * 2, range * 2)), range);
                const lv = if (b.gain_db != 0) base * (b.gain_db + live) / b.gain_db else base + live * bump(s.freqs[i], b);
                live_ys[i] = yOf(g, @floatCast(std.math.clamp(lv, -range * 2, range * 2)), range);
                const x = xOf(g, s.freqs[i]);
                // Subtle target dynamic range envelope
                const rh = @abs(rng_ys[i] - ys[i]);
                if (rh >= 0.5) e.rect(.{ .x = x - cw / 2, .y = @min(ys[i], rng_ys[i]), .w = cw + 0.5, .h = rh }, tk.withAlpha(bc, if (hot) 44 else 24), 0, g);
                // Glowing live dynamic GR/expansion ribbon between static and live curve
                if (live_active) {
                    const lh = @abs(live_ys[i] - ys[i]);
                    if (lh >= 0.5) e.rect(.{ .x = x - cw / 2, .y = @min(ys[i], live_ys[i]), .w = cw + 0.6, .h = lh }, tk.withAlpha(ribbon_col, ribbon_a), 0, g);
                }
            }
            // Faint range target contour + static target curve + bright live dynamic curve on top
            polyline(e, g, s, rng_ys[0..n], 0.85, tk.withAlpha(bc, if (hot) 120 else 65));
            polyline(e, g, s, ys[0..n], 1.0, tk.withAlpha(bc, if (hot) 140 else 80));
            polyline(e, g, s, live_ys[0..n], if (hot or live_active) 2.0 else 1.3, tk.withAlpha(if (live_active) ribbon_col else bc, 245));
            // Vertical stem connecting node to dynamic-range handle + live GR indicator tick
            const nx = xOf(g, b.freq_hz);
            const ny = yOf(g, nodeDb(b, range), range);
            const hp = dynHandlePos(g, b, range);
            e.segment(nx, ny, hp[0], hp[1], 1.3, tk.withAlpha(bc, 165), g);
            if (live_active) {
                const ly = yOf(g, std.math.clamp(b.gain_db + live, -range, range), range);
                e.segment(nx, ny, nx, ly, 3.0, tk.withAlpha(ribbon_col, 235), g);
            }
        } else {
            polyline(e, g, s, ys[0..n], if (hot) 1.9 else 1.15, tk.withAlpha(bc, if (hot) 240 else 135));
            // Subtle pull-stem when selected band can become dynamic
            if (sel and P.eqHasGain(b.kind) and !b.bypass) {
                const nx = xOf(g, b.freq_hz);
                const ny = yOf(g, nodeDb(b, range), range);
                const hp = dynHandlePos(g, b, range);
                e.segment(nx, ny, hp[0], hp[1], 1.0, tk.withAlpha(bc, 90), g);
            }
        }
    }
    // Summed curve: static target subtly underneath + glowing live dynamic ribbon + luminous summed curve on top
    var has_live_dyn = false;
    var sum_live_max: f64 = 0;
    for (0..n) |i| {
        const dl = dynLive(dev, s, i);
        if (@abs(dl) > 0.05) {
            has_live_dyn = true;
            sum_live_max = @max(sum_live_max, @abs(dl));
        }
        ys[i] = yOf(g, @floatCast(std.math.clamp(s.total[i], -range * 2, range * 2)), range);
        live_ys[i] = yOf(g, @floatCast(std.math.clamp(s.total[i] + dl, -range * 2, range * 2)), range);
    }
    if (has_live_dyn and !dev.bypass) {
        for (0..n) |i| {
            const dl = dynLive(dev, s, i);
            const h_rib = @abs(live_ys[i] - ys[i]);
            if (h_rib < 0.5) continue;
            const x = xOf(g, s.freqs[i]);
            const rc = if (dl < 0) pal.dyn_cut else pal.dyn_boost;
            e.rect(.{ .x = x - cw / 2, .y = @min(ys[i], live_ys[i]), .w = cw + 0.6, .h = h_rib }, tk.withAlpha(rc, if (pal.light) 110 else 132), 0, g);
        }
        polyline(e, g, s, ys[0..n], 1.15, tk.withAlpha(pal.curve, 105));
    }
    if (!dev.bypass) polyline(e, g, s, live_ys[0..n], 4.2, pal.curve_glow);
    polyline(e, g, s, live_ys[0..n], 2.1, if (dev.bypass) pal.curve_off else pal.curve);
    // piano strip at the bottom (A0 .. C8)
    const py = g.y + g.h - piano_h;
    e.rect(.{ .x = g.x, .y = py, .w = g.w, .h = piano_h }, pal.piano_bg, 0, g);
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
        const kc = if (m == focus_m) (if (pal.light) v.tok.accent else pal.curve) else if (black) pal.key_black else pal.key_white;
        e.rect(.{ .x = xa + 0.25, .y = py + 1, .w = @max(0.5, xb - xa - 0.5), .h = if (black) piano_h * 0.6 else piano_h - 1 }, kc, 0, g);
    }
    drawReadout(v, e, g, dev, s, hot_band, range, &pal);
}

/// Overlay live dynamic EQ curves & glowing GR ribbon on skinned Console/Field displays too.
fn drawDynOverlays(e: *draw.Emitter, g: Rect, dev: *const core.Device, s: *const State, range: f32, pal: *const Palette) void {
    const n = s.n;
    if (n < 2 or dev.bypass) return;
    const cw = g.w / @as(f32, @floatFromInt(n - 1));
    var live_ys: [max_pts]f32 = undefined;
    var any_live = false;
    for (0..n) |i| {
        const dl = dynLive(dev, s, i);
        const y_stat = yOf(g, @floatCast(std.math.clamp(s.total[i], -range * 2, range * 2)), range);
        const y_live = yOf(g, @floatCast(std.math.clamp(s.total[i] + dl, -range * 2, range * 2)), range);
        live_ys[i] = y_live;
        if (@abs(dl) > 0.05) {
            any_live = true;
            const rc = if (dl < 0) pal.dyn_cut else pal.dyn_boost;
            e.rect(.{ .x = xOf(g, s.freqs[i]) - cw / 2, .y = @min(y_stat, y_live), .w = cw + 0.6, .h = @abs(y_live - y_stat) }, tk.withAlpha(rc, 118), 0, g);
        }
    }
    if (any_live) polyline(e, g, s, live_ys[0..n], 2.0, pal.curve);
    for (dev.eq, 0..) |b, bi| {
        if (!b.on or b.bypass or !b.dyn or !P.eqHasGain(b.kind)) continue;
        const bc = bandColorFor(bi, 255, pal.light);
        const nx = xOf(g, b.freq_hz);
        const ny = yOf(g, nodeDb(b, range), range);
        const hp = dynHandlePos(g, b, range);
        e.segment(nx, ny, hp[0], hp[1], 1.2, tk.withAlpha(bc, 175), g);
    }
}

/// Values next to the hovered / dragged / selected node (+ "FROZEN" / "MAX HOLD").
fn drawReadout(v: *View, e: *draw.Emitter, g: Rect, dev: *const core.Device, s: *const State, hot_band: ?usize, range: f32, pal: *const Palette) void {
    var buf: [48]u8 = undefined;
    const framed = v.tok.look.skinned();
    const txt_c = if (framed) v.tok.text_primary else pal.text;
    const dim_c = if (framed) v.tok.text_dim else pal.text_dim;
    // readout next to the hovered / dragged / selected node
    const ri: ?usize = hot_band orelse (if (s.sel) |x| @as(usize, x) else null);
    if (ri) |bi| {
        const b = dev.eq[bi];
        if (b.on) {
            var fb: [24]u8 = undefined;
            var nbuf: [16]u8 = undefined;
            const live = s.frame.dyn_db[bi];
            const txt = if (P.eqHasGain(b.kind) and b.dyn and @abs(live) > 0.05)
                std.fmt.bufPrint(&buf, "{s}  {s}{d:.1} ({s}{d:.1}) dB", .{ fmtFreq(&fb, b.freq_hz), if (b.gain_db > 0) "+" else "", b.gain_db, if (live > 0) "+" else "", live }) catch ""
            else if (P.eqHasGain(b.kind))
                std.fmt.bufPrint(&buf, "{s}  {s}{d:.1} dB", .{ fmtFreq(&fb, b.freq_hz), if (b.gain_db > 0) "+" else "", b.gain_db }) catch ""
            else
                std.fmt.bufPrint(&buf, "{s}  Q {d:.2}", .{ fmtFreq(&fb, b.freq_hz), b.q }) catch "";
            const r = nodeRect(g, b, range);
            const tx = std.math.clamp(r.x + node_d + 4, g.x + 2, g.x + g.w - 132);
            const ty = if (r.y > g.y + 20) r.y - 3 else r.y + node_d + 12;
            e.text(.micro, txt, tx, ty, txt_c, g);
            e.text(.micro, noteName(&nbuf, b.freq_hz), tx, ty + 11, dim_c, g);
        }
    }
    var badge_x = g.x + 6;
    if (s.freeze) {
        const lbl = "FROZEN";
        const bw = e.measure(.micro, lbl) + 10;
        e.rect(.{ .x = badge_x, .y = g.y + 4, .w = bw, .h = 14 }, pal.badge_bg, 3, g);
        e.text(.micro, lbl, badge_x + 5, g.y + 14, pal.other, g);
        badge_x += bw + 4;
    }
    if (s.hold_active) {
        const lbl = "MAX HOLD";
        const bw = e.measure(.micro, lbl) + 10;
        const rx = g.x + g.w - bw - 26;
        e.rect(.{ .x = rx, .y = g.y + 4, .w = bw, .h = 14 }, pal.badge_bg, 3, g);
        e.rect(.{ .x = rx, .y = g.y + 4, .w = bw, .h = 1 }, pal.res_mid, 0, g);
        e.text(.micro, lbl, rx + 5, g.y + 14, pal.badge_text, g);
    }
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

fn anaY(g: Rect, db: f32, top: f32, bot: f32) f32 {
    return g.y + g.h * std.math.clamp((top - db) / (top - bot), 0, 1);
}

fn drawSpectrum(e: *draw.Emitter, g: Rect, s: *const State, cfg: *const P.EqConfig, pal: *const Palette) void {
    const fr = &s.frame;
    const cols: usize = fr.cols;
    if (cols < 2) return;
    const top: f32 = 6; // analyzer scale: +6 dB at the top, -range at the bottom
    const bot: f32 = top - @as(f32, @floatFromInt(cfg.ana_range_db));
    const cw = g.w / @as(f32, @floatFromInt(cols));
    const bottom = g.y + g.h;
    if (cfg.ana_pre and fr.has_pre) for (0..cols) |c| {
        const y = anaY(g, fr.pre[c], top, bot);
        e.vfade(.{ .x = g.x + @as(f32, @floatFromInt(c)) * cw, .y = y, .w = cw + 0.6, .h = bottom - y }, pal.pre_fill, 0.15, g);
    };
    if (cfg.ana_post and fr.has_post) {
        for (0..cols) |c| {
            const y = anaY(g, fr.post[c], top, bot);
            const x = g.x + @as(f32, @floatFromInt(c)) * cw;
            // D176: smoothly tint resonant peaks & low-mid mud from base → amber → orange-red
            const fill_c = resonanceColor(pal.post_fill, s.res_score[c], pal);
            e.vfade(.{ .x = x, .y = y, .w = cw + 0.6, .h = bottom - y }, fill_c, 0.05, g);
            // collisions: red over the overlap
            if (fr.has_other and fr.collide[c] > 0.02) {
                const a: u8 = @intFromFloat(@min(200, fr.collide[c] * 200));
                e.vfade(.{ .x = x, .y = y, .w = cw + 0.6, .h = bottom - y }, tk.withAlpha(pal.collide, a), 0.2, g);
            }
        }
        var px: f32 = g.x;
        var py: f32 = anaY(g, fr.post[0], top, bot);
        for (1..cols) |c| {
            const x = g.x + (@as(f32, @floatFromInt(c)) + 0.5) * cw;
            const y = anaY(g, fr.post[c], top, bot);
            const seg_c = resonanceColor(pal.post_line, @max(s.res_score[c - 1], s.res_score[c]), pal);
            e.segment(px, py, x, y, 1.15, seg_c, g);
            px = x;
            py = y;
        }
        // persistent background peak line (faint)
        px = g.x;
        py = anaY(g, fr.peak[0], top, bot);
        for (1..cols) |c| {
            const x = g.x + (@as(f32, @floatFromInt(c)) + 0.5) * cw;
            const y = anaY(g, fr.peak[c], top, bot);
            e.segment(px, py, x, y, 0.75, tk.withAlpha(pal.post_line, 56), g);
            px = x;
            py = y;
        }
    }
    if (fr.has_other) {
        var px: f32 = g.x;
        var py: f32 = anaY(g, fr.other[0], top, bot);
        for (1..cols) |c| {
            const x = g.x + (@as(f32, @floatFromInt(c)) + 0.5) * cw;
            const y = anaY(g, fr.other[c], top, bot);
            e.segment(px, py, x, y, 1, pal.other, g);
            px = x;
            py = y;
        }
    }
    drawHoldAndHotPeaks(e, g, s, cfg, pal);
}

/// D175 crisp hover max-hold contour + D176 glowing hot-peak crest markers.
fn drawHoldAndHotPeaks(e: *draw.Emitter, g: Rect, s: *const State, cfg: *const P.EqConfig, pal: *const Palette) void {
    const spec = liveSpectrumSlice(&s.frame) orelse return;
    const cols = spec.len;
    const top: f32 = 6;
    const bot: f32 = top - @as(f32, @floatFromInt(cfg.ana_range_db));
    const cw = g.w / @as(f32, @floatFromInt(cols));
    if (holdVisible(s)) {
        // Subtle veil between max-hold and live spectrum
        for (0..cols) |c| {
            const yh = anaY(g, s.hold_db[c], top, bot);
            const yl = anaY(g, spec[c], top, bot);
            if (yl > yh + 0.5) {
                const vc = resonanceColor(tk.withAlpha(pal.hold_line, 34), s.res_score[c], pal);
                e.rect(.{ .x = g.x + @as(f32, @floatFromInt(c)) * cw, .y = yh, .w = cw + 0.5, .h = yl - yh }, vc, 0, g);
            }
        }
        var px: f32 = g.x;
        var py: f32 = anaY(g, s.hold_db[0], top, bot);
        for (1..cols) |c| {
            const x = g.x + (@as(f32, @floatFromInt(c)) + 0.5) * cw;
            const y = anaY(g, s.hold_db[c], top, bot);
            const sc = @max(s.res_score[c - 1], s.res_score[c]);
            const hc = resonanceColor(pal.hold_line, sc, pal);
            e.segment(px, py, x, y, if (s.hold_active) 1.65 else 1.25, hc, g);
            px = x;
            py = y;
        }
    }
    // D176: subtle glowing dots at detected hot peak crests
    for (s.hot_peaks[0..s.n_hot_peaks]) |pk| {
        const x = xOf(g, pk.freq_hz);
        const crest_db = if (s.hold_active) @max(pk.db, s.hold_db[pk.col]) else pk.db;
        const y = anaY(g, crest_db, top, bot);
        const pc = resonanceColor(pal.res_mid, pk.score, pal);
        e.rect(.{ .x = x - 4.5, .y = y - 4.5, .w = 9, .h = 9 }, tk.withAlpha(pc, 72), 4.5, g);
        e.rect(.{ .x = x - 2.5, .y = y - 2.5, .w = 5, .h = 5 }, pc, 2.5, g);
    }
}

const MeterCtx = struct { s: *const State, t: ?*const tk.Tokens = null };

fn drawMeter(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    if (c.t) |t| if (t.look.control.meter == .led) return @import("skin.zig").meterLed(e, t, r, c.s.meter, 2, clip);
    const pal = if (c.t) |t| paletteFor(t) else paletteFor(&tk.defaults());
    e.rect(r, pal.bg_bot, 2, clip);
    const w = (r.w - 3) / 2;
    for (0..2) |ch| {
        const db = c.s.meter[ch];
        const u = std.math.clamp((db + 60) / 66, 0, 1);
        const h = r.h * u;
        const x = r.x + 1 + @as(f32, @floatFromInt(ch)) * (w + 1);
        e.vfade(.{ .x = x, .y = r.y + r.h - h, .w = w, .h = h }, if (db > 0) pal.meter_hot else pal.meter, 0.55, clip);
    }
    // 0 dB tick
    const y0 = r.y + r.h * (1 - 60.0 / 66.0);
    e.rect(.{ .x = r.x, .y = y0, .w = r.w, .h = 1 }, pal.db_label, 0, clip);
}

/// Draw a circular arc around (cx, cy) with radius `rad` from `a0` to `a1` (radians, 0 = 12 o'clock, CW).
fn drawRingArc(e: *draw.Emitter, cx: f32, cy: f32, rad: f32, a0: f32, a1: f32, width: f32, color: tk.Rgba, clip: Rect) void {
    const span = a1 - a0;
    if (@abs(span) < 0.01) return;
    const segs: usize = @max(4, @as(usize, @intFromFloat(@ceil(@abs(span) / 0.28))));
    var px = cx + @sin(a0) * rad;
    var py = cy - @cos(a0) * rad;
    for (1..segs + 1) |i| {
        const a = a0 + span * (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs)));
        const x = cx + @sin(a) * rad;
        const y = cy - @cos(a) * rad;
        e.segment(px, py, x, y, width, color, clip);
        px = x;
        py = y;
    }
}

const NodeCtx = struct {
    color: tk.Rgba,
    sel: bool,
    hot: bool,
    off: bool,
    dyn: bool,
    dyn_range: f32 = 0,
    dyn_live: f32 = 0,
    place: P.EqPlace,
    t: ?*const tk.Tokens = null,
    index: usize = 0,
};

fn drawNode(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const NodeCtx = @ptrCast(@alignCast(ctx));
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const pal = if (c.t) |t| paletteFor(t) else paletteFor(&tk.defaults());
    if (c.dyn and !c.off) {
        const rad = node_d / 2 + 4.2;
        // Outer dynamic track ring
        drawRingArc(e, cx, cy, rad, -std.math.pi, std.math.pi, 1.1, tk.withAlpha(c.color, 64), clip);
        // Configured dynamic range arc (CCW for cut, CW for boost, up to ±135°)
        const max_ang: f32 = 0.78 * std.math.pi;
        const rng_u = std.math.clamp(c.dyn_range / 30.0, -1, 1);
        if (@abs(rng_u) > 0.01) {
            drawRingArc(e, cx, cy, rad, 0, rng_u * max_ang, 2.0, tk.withAlpha(c.color, 185), clip);
        }
        // Live animated GR / expansion arc
        if (@abs(c.dyn_live) > 0.05) {
            const lv_u = std.math.clamp(c.dyn_live / 30.0, -1, 1);
            const lc = if (c.dyn_live < 0) pal.dyn_cut else pal.dyn_boost;
            drawRingArc(e, cx, cy, rad + 0.4, 0, lv_u * max_ang, 2.6, lc, clip);
        }
    }
    if (c.t) |t| if (t.look.skinned()) return @import("console_eq.zig").node(t, e, r, t.look.neon(.eq), c.sel, c.hot, c.off, c.index, clip);
    const d: f32 = if (c.hot or c.sel) node_d + 2 else node_d;
    const rr: Rect = .{ .x = cx - d / 2, .y = cy - d / 2, .w = d, .h = d };
    if (c.sel) e.rect(rr.inset(-2), if (pal.light) tk.rgba(20, 26, 38, 220) else tk.rgba(255, 255, 255, 238), d, clip);
    e.rect(rr, tk.rgba(0, 0, 0, if (pal.light) 90 else 175), d / 2, clip);
    const fill = if (c.off) tk.rgba(118, 122, 130, 255) else c.color;
    e.rect(rr.inset(1), fill, d / 2, clip);
    if (c.hot and !c.sel) e.rect(rr.inset(2.5), tk.rgba(255, 255, 255, 96), d / 2, clip);
    var ibuf: [4]u8 = undefined;
    const lbl = if (c.place != .stereo) place_short[@intFromEnum(c.place)] else std.fmt.bufPrint(&ibuf, "{d}", .{c.index + 1}) catch "";
    e.text(.micro, lbl, cx - e.measure(.micro, lbl) / 2, cy + 3.1, inkOn(fill), clip);
}

const DynHandleCtx = struct {
    color: tk.Rgba,
    active: bool,
    hot: bool,
    range_db: f32,
    live_db: f32,
    light: bool,
};

fn drawDynHandle(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const DynHandleCtx = @ptrCast(@alignCast(ctx));
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const bg = if (c.active)
        tk.withAlpha(c.color, if (c.hot) 245 else 210)
    else
        tk.withAlpha(c.color, if (c.hot) 185 else 96);
    const border = if (c.hot)
        (if (c.light) tk.rgba(20, 26, 38, 220) else tk.rgba(255, 255, 255, 240))
    else
        tk.withAlpha(c.color, if (c.active) 255 else 155);
    e.rect(r, border, r.h / 2, clip);
    e.rect(r.inset(1), bg, (r.h - 2) / 2, clip);
    // Crisp up/down directional chevron mark inside the handle
    const dir: f32 = if (c.range_db > 0) -1.8 else 1.8;
    const ink = inkOn(bg);
    e.segment(cx - 3.2, cy - dir * 0.6, cx, cy + dir, 1.3, ink, clip);
    e.segment(cx, cy + dir, cx + 3.2, cy - dir * 0.6, 1.3, ink, clip);
    // Subtle live pulse dot when GR is actively moving
    if (c.active and @abs(c.live_db) > 0.1) {
        e.rect(r.inset(-1.5), tk.withAlpha(c.color, 72), r.h / 2 + 1.5, clip);
    }
}

const HotPinCtx = struct {
    label: []const u8,
    color: tk.Rgba,
    bg: tk.Rgba,
    text: tk.Rgba,
    hot: bool,
};

fn drawHotPin(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const HotPinCtx = @ptrCast(@alignCast(ctx));
    const fill = if (c.hot) c.color else c.bg;
    const txt = if (c.hot) inkOn(c.color) else c.text;
    e.rect(r, c.color, 4, clip);
    e.rect(r.inset(1), fill, 3, clip);
    e.text(.micro, c.label, r.x + (r.w - e.measure(.micro, c.label)) / 2, r.y + r.h - 4, txt, clip);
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
    const pal = paletteFor(t);
    poll(v, s, dev, p);
    updateHoverHold(v, s, g);
    updateResonance(s);
    pushSpectrogram(s, cfg);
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
                .value = k.fmt("{{\"phase\":\"{s}\",\"display_db\":{d},\"analyzer\":{},\"max_hold\":{},\"spec\":{},\"hot_peaks\":{d}}}", .{ @tagName(cfg.phase), cfg.display_db, s.have_frame, s.hold_active, s.spec_on, s.n_hot_peaks }),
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

            // D176: clickable hot-peak pins when hovering near a detected peak or in D175 MAX HOLD
            if (s.have_frame and s.n_hot_peaks > 0 and s.menu == null) {
                const top_db: f32 = 6;
                const bot_db: f32 = top_db - @as(f32, @floatFromInt(cfg.ana_range_db));
                const ptr_in = g.contains(v.pointer[0], v.pointer[1]);
                for (s.hot_peaks[0..s.n_hot_peaks], 0..) |pk, pi| {
                    if (bandNearFreq(dev, pk.freq_hz)) continue;
                    const px = xOf(g, pk.freq_hz);
                    const near_ptr = ptr_in and @abs(v.pointer[0] - px) <= 44;
                    if (!near_ptr and !(s.hold_active and pi < 2)) continue;
                    const crest_db = if (s.hold_active) @max(pk.db, s.hold_db[pk.col]) else pk.db;
                    const py = anaY(g, crest_db, top_db, bot_db);
                    var fb: [24]u8 = undefined;
                    const lbl = k.fmt("{s} · {s}", .{ fmtFreq(&fb, pk.freq_hz), if (pk.mud) "Mud" else "Cut" });
                    const pin_w: f32 = @max(62, @as(f32, @floatFromInt(lbl.len)) * 5.2 + 12);
                    const pin_h: f32 = 16;
                    const bx = std.math.clamp(px - pin_w / 2, g.x + 4, g.x + g.w - pin_w - 4);
                    const by = std.math.clamp(py - pin_h - 8, g.y + 18, g.y + g.h - pin_h - 14);
                    const pin_ctl = @intFromEnum(Cfg.hot_peak_0) + @as(u8, @intCast(pi));
                    const is_hot = switch (v.hover) {
                        .eq_cfg => |hc| hc.dev == dev.id and hc.ctl == pin_ctl,
                        else => false,
                    };
                    k.leaf(.{
                        .id = k.fmt("{s}.hot_peak.{d}", .{ did, pi }),
                        .tag = .{ .eq_cfg = .{ .dev = dev.id, .ctl = pin_ctl } },
                        .role = "button",
                        .name = lbl,
                        .value = k.fmt("{{\"freq_hz\":{d:.1},\"score\":{d:.2},\"mud\":{}}}", .{ pk.freq_hz, pk.score, pk.mud }),
                        .actions = "[\"click\",\"shift_click\"]",
                        .w = .fixed,
                        .wv = pin_w,
                        .h = .fixed,
                        .hv = pin_h,
                        .floating = .{ .parent_anchor = .{ (bx - g.x) / g.w, (by - g.y) / g.h }, .self_anchor = .{ 0, 0 }, .z = 2 },
                        .custom = drawHotPin,
                        .custom_ctx = k.keep(HotPinCtx, .{
                            .label = lbl,
                            .color = resonanceColor(pal.res_mid, pk.score, &pal),
                            .bg = pal.badge_bg,
                            .text = pal.badge_text,
                            .hot = is_hot,
                        }),
                    });
                }
            }

            // Band nodes + direct draggable dynamic-range handles
            for (dev.eq, 0..) |b, i| {
                const fx: f32 = @floatCast(@log(@max(@as(f64, b.freq_hz), 1) / f_lo) / @log(f_hi / f_lo));
                const fy = 0.5 - nodeDb(b, range) / (2 * range);
                const sel = s.sel != null and s.sel.? == i;
                const hot = switch (v.hover) {
                    .eq_band => |hb| hb.dev == dev.id and hb.band == i,
                    else => false,
                };
                const bc = bandColorFor(i, 255, pal.light);
                k.leaf(.{
                    .id = k.fmt("{s}.band.{d}", .{ did, i }),
                    .tag = .{ .eq_band = .{ .dev = dev.id, .band = @intCast(i) } },
                    .role = "handle",
                    .name = k.fmt("Band {d}", .{i + 1}),
                    .states = k.fmt(",\"checked\":{},\"selected\":{},\"bypassed\":{}", .{ b.on, sel, b.bypass }),
                    .value = k.fmt("{{\"kind\":\"{s}\",\"freq_hz\":{d:.2},\"gain_db\":{d:.2},\"q\":{d:.3},\"slope_db\":{d},\"place\":\"{s}\",\"dyn\":{},\"dyn_range_db\":{d:.2},\"dyn_db\":{d:.2}}}", .{ @tagName(b.kind), b.freq_hz, b.gain_db, b.q, b.slope_db, @tagName(b.place), b.dyn, b.dyn_range_db, s.frame.dyn_db[i] }),
                    .actions = "[\"drag\",\"scroll\",\"double_click\",\"right_click\",\"alt_drag\"]",
                    .w = .fixed,
                    .wv = node_d,
                    .h = .fixed,
                    .hv = node_d,
                    .hidden = !b.on,
                    .floating = .{ .parent_anchor = .{ fx, fy }, .self_anchor = .{ 0.5, 0.5 }, .z = 3 },
                    .custom = drawNode,
                    .custom_ctx = k.keep(NodeCtx, .{
                        .color = bc,
                        .sel = sel,
                        .hot = hot,
                        .off = b.bypass or dev.bypass,
                        .dyn = b.dyn and P.eqHasGain(b.kind),
                        .dyn_range = b.dyn_range_db,
                        .dyn_live = s.frame.dyn_db[i],
                        .place = b.place,
                        .t = &v.tok,
                        .index = i,
                    }),
                });
                // Direct draggable dynamic-range handle for dynamic bands and the selected gain band
                if (b.on and P.eqHasGain(b.kind) and !b.bypass and (b.dyn or sel)) {
                    const hp = dynHandlePos(g, b, range);
                    const dh_hot = switch (v.hover) {
                        .eq_ctl => |hc| hc.dev == dev.id and hc.band == i and hc.ctl == @intFromEnum(Ctl.dyn_handle),
                        else => false,
                    };
                    k.leaf(.{
                        .id = k.fmt("{s}.band.{d}.dyn_handle", .{ did, i }),
                        .tag = .{ .eq_ctl = .{ .dev = dev.id, .band = @intCast(i), .ctl = @intFromEnum(Ctl.dyn_handle) } },
                        .role = "handle",
                        .name = k.fmt("Band {d} dynamic range", .{i + 1}),
                        .states = k.fmt(",\"checked\":{}", .{b.dyn}),
                        .value = k.fmt("{{\"dyn\":{},\"range_db\":{d:.2},\"live_db\":{d:.2}}}", .{ b.dyn, b.dyn_range_db, s.frame.dyn_db[i] }),
                        .actions = "[\"drag\",\"scroll\",\"double_click\"]",
                        .w = .fixed,
                        .wv = 14,
                        .h = .fixed,
                        .hv = 9,
                        .floating = .{ .parent_anchor = .{ (hp[0] - g.x) / g.w, (hp[1] - g.y) / g.h }, .self_anchor = .{ 0.5, 0.5 }, .z = 4 },
                        .custom = drawDynHandle,
                        .custom_ctx = k.keep(DynHandleCtx, .{
                            .color = bc,
                            .active = b.dyn,
                            .hot = dh_hot,
                            .range_db = b.dyn_range_db,
                            .live_db = s.frame.dyn_db[i],
                            .light = pal.light,
                        }),
                    });
                }
            }
            if (s.menu == null) if (s.sel) |si| bandPanel(v, did, dev, s, si, g, range, &pal); // the menu replaces the panel
            if (s.menu) |mi| bandMenu(v, did, dev, mi, g, range, &pal);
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
        C.chip(v, did, dev.id, .phase, phase_label[@intFromEnum(cfg.phase)], cfg.phase != .zero_latency, 78);
        if (cfg.phase == .linear) C.chip(v, did, dev.id, .quality, quality_label[@intFromEnum(cfg.lin_quality)], false, 46);
        k.leaf(.{ .w = .fixed, .wv = 4 });
        C.chip(v, did, dev.id, .pre, "Pre", cfg.ana_pre, 26);
        C.chip(v, did, dev.id, .post, "Post", cfg.ana_post, 30);
        C.chip(v, did, dev.id, .spec, "Spec", s.spec_on, 32);
        C.chip(v, did, dev.id, .range, k.fmt("{d} dB", .{cfg.ana_range_db}), false, 42);
        C.chip(v, did, dev.id, .speed, speed_label[@intFromEnum(cfg.ana_speed)], false, 56);
        C.chip(v, did, dev.id, .tilt, k.fmt("Tilt {d:.1}", .{cfg.ana_tilt}), false, 48);
        C.chip(v, did, dev.id, .freeze, "Freeze", s.freeze, 40);
        C.chip(v, did, dev.id, .collide, k.fmt("Collide: {s}", .{name_buf}), cfg.collide != P.none, 92);
        k.leaf(.{ .w = .grow });
        C.chip(v, did, dev.id, .display, k.fmt("±{d}", .{cfg.display_db}), false, 30);
        C.chip(v, did, dev.id, .scale, k.fmt("Scale {d:.0}%", .{cfg.gain_scale * 100}), cfg.gain_scale != 1, 64);
        C.chip(v, did, dev.id, .auto_gain, "Auto Gain", cfg.auto_gain, 56);
        C.chip(v, did, dev.id, .out_gain, k.fmt("Out {s}{d:.1} dB", .{ if (cfg.out_gain_db > 0) "+" else "", cfg.out_gain_db }), cfg.out_gain_db != 0, 68);
        C.chip(v, did, dev.id, .out_pan, if (cfg.out_pan == 0) "Pan C" else k.fmt("Pan {s}{d:.0}", .{ if (cfg.out_pan < 0) "L" else "R", @abs(cfg.out_pan) * 100 }), cfg.out_pan != 0, 44);
        C.chip(v, did, dev.id, .expand, if (v.dev_w.get(dev.id) != null) "Fit" else "Full", v.dev_w.get(dev.id) != null, 28);
    }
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

const ValCtx = struct {
    u: f32,
    label: []const u8,
    value: []const u8,
    color: tk.Rgba,
    hot: bool,
    light: bool,
    text: tk.Rgba,
    text_dim: tk.Rgba,
    /// Optional live dynamic GR bar ratio (-1..+1) rendered beneath the knob arc.
    live_bar: f32 = 0,
    live_col: tk.Rgba = 0,
};

fn drawVal(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const ValCtx = @ptrCast(@alignCast(ctx));
    // Pro-Q style knob: ring + arc of the value, label above, value below (+ optional live GR bar)
    const d: f32 = 22;
    const kx = r.x + (r.w - d) / 2;
    const ky = r.y + 11;
    e.text(.micro, c.label, r.x + (r.w - e.measure(.micro, c.label)) / 2, r.y + 8, c.text_dim, clip);
    const well = if (c.light) tk.rgba(216, 222, 232, 255) else tk.rgba(18, 20, 26, 255);
    const cap = if (c.light)
        (if (c.hot) tk.rgba(252, 253, 255, 255) else tk.rgba(238, 242, 248, 255))
    else
        (if (c.hot) tk.rgba(72, 78, 92, 255) else tk.rgba(50, 56, 66, 255));
    e.rect(.{ .x = kx, .y = ky, .w = d, .h = d }, well, d / 2, clip);
    e.rect(.{ .x = kx + 2, .y = ky + 2, .w = d - 4, .h = d - 4 }, cap, d / 2, clip);
    const steps: usize = 24;
    const u = std.math.clamp(c.u, 0, 1);
    const cx = kx + d / 2;
    const cy = ky + d / 2;
    const rr = d / 2 - 1;
    var i: usize = 0;
    while (i < steps) : (i += 1) {
        const a0 = (-0.75 + 1.5 * @as(f32, @floatFromInt(i)) / steps) * std.math.pi;
        const a1 = (-0.75 + 1.5 * @as(f32, @floatFromInt(i + 1)) / steps) * std.math.pi;
        if (@as(f32, @floatFromInt(i)) / steps >= u) break;
        e.segment(cx + @sin(a0) * rr, cy - @cos(a0) * rr, cx + @sin(a1) * rr, cy - @cos(a1) * rr, 1.7, c.color, clip);
    }
    const a = (-0.75 + 1.5 * u) * std.math.pi;
    e.segment(cx, cy, cx + @sin(a) * (d / 2 - 4), cy - @cos(a) * (d / 2 - 4), 1.6, c.text, clip);
    if (@abs(c.live_bar) > 0.01 and c.live_col != 0) {
        const bw = r.w - 8;
        const bx = r.x + 4;
        const by = ky + d + 2;
        e.rect(.{ .x = bx, .y = by, .w = bw, .h = 2.5 }, well, 1, clip);
        const mid = bx + bw / 2;
        const fw = (bw / 2) * std.math.clamp(@abs(c.live_bar), 0, 1);
        const fx = if (c.live_bar < 0) mid - fw else mid;
        e.rect(.{ .x = fx, .y = by, .w = fw, .h = 2.5 }, c.live_col, 1, clip);
    }
    e.text(.micro, c.value, r.x + (r.w - e.measure(.micro, c.value)) / 2, r.y + r.h - 1, c.text, clip);
}

/// Normalised 0..1 position of a band control (for drags and the knob arc).
pub fn ctlNorm(b: P.EqBand, c: Ctl) f32 {
    return switch (c) {
        .freq => @floatCast(@log(@as(f64, b.freq_hz) / 10) / @log(3000.0)),
        .gain => (b.gain_db + 30) / 60,
        .q => @floatCast(@log(@as(f64, b.q) / 0.025) / @log(1600.0)),
        .thresh => (b.dyn_thresh_db + 80) / 80,
        .range, .dyn_handle => (b.dyn_range_db + 30) / 60,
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
        .thresh => b.dyn_thresh_db = @round((-80 + 80 * u) * 10) / 10,
        .range, .dyn_handle => b.dyn_range_db = @round((-30 + 60 * u) * 10) / 10,
        .attack => b.dyn_attack_ms = @floatCast(0.1 * std.math.pow(f64, 5000, u)),
        .release => b.dyn_release_ms = @floatCast(std.math.clamp(std.math.pow(f64, 5000, u), 1, 5000)),
        else => {},
    }
}

fn bandPanel(v: *View, did: []const u8, dev: *const core.Device, s: *const State, bi: u8, g: Rect, range: f32, pal: *const Palette) void {
    const k = &v.lk;
    const b = dev.eq[bi];
    if (!b.on) return;
    const dyn_open = b.dyn and P.eqHasGain(b.kind);
    const pw: f32 = @min(g.w - 8, if (dyn_open) panel_w_dyn else panel_w_compact);
    const r = nodeRect(g, b, range);
    // Below the node if it fits, else above if it fits, else to the right/left so the band node
    // itself is never obscured (even in the compact device rack height).
    const fits_below = r.y + r.h + 12 + panel_h <= g.y + g.h - 10;
    const fits_above = r.y - 12 - panel_h >= g.y + 2;
    var px: f32 = undefined;
    var py: f32 = undefined;
    if (fits_below) {
        px = std.math.clamp(r.x + r.w / 2 - pw / 2, g.x + 4, g.x + g.w - pw - 4);
        py = r.y + r.h + 12;
    } else if (fits_above) {
        px = std.math.clamp(r.x + r.w / 2 - pw / 2, g.x + 4, g.x + g.w - pw - 4);
        py = r.y - 12 - panel_h;
    } else {
        px = if (r.x + r.w + 16 + pw <= g.x + g.w - 4) r.x + r.w + 16 else std.math.clamp(r.x - 16 - pw, g.x + 4, g.x + g.w - pw - 4);
        py = std.math.clamp(r.y + r.h / 2 - panel_h / 2, g.y + 4, @max(g.y + 4, g.y + g.h - panel_h - 12));
    }
    const bc = bandColorFor(bi, 255, pal.light);
    k.box(.{
        .id = k.fmt("{s}.band_panel", .{did}),
        .role = "group",
        .name = k.fmt("Band {d}", .{bi + 1}),
        .w = .fixed,
        .wv = pw,
        .h = .fixed,
        .hv = panel_h,
        .dir = .column,
        .pad = .{ .l = 6, .r = 6, .t = 4, .b = 4 },
        .gap = 3,
        .bg = pal.panel,
        .radius = 5,
        .border = tk.withAlpha(bc, 150),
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
        fn val(v_: *View, did_: []const u8, d: Id, band: u8, bb: P.EqBand, c: Ctl, label: []const u8, value: []const u8, color: tk.Rgba, pal_: *const Palette, live_bar: f32, live_col: tk.Rgba) void {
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
                .wv = 46,
                .h = .fixed,
                .hv = 48,
                .custom = drawVal,
                .custom_ctx = kk.keep(ValCtx, .{
                    .u = ctlNorm(bb, c),
                    .label = label,
                    .value = value,
                    .color = color,
                    .hot = hot,
                    .light = pal_.light,
                    .text = pal_.text,
                    .text_dim = pal_.text_dim,
                    .live_bar = live_bar,
                    .live_col = live_col,
                }),
            });
        }
    };
    const live_gr = s.frame.dyn_db[bi];
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 15, .gap = 3, .cross = .center });
        defer k.end();
        k.text(k.fmt("{d}", .{bi + 1}), .{ .face = .xs_medium, .color = bc });
        C.chip(v, did, dev.id, bi, .shape, shape_label[@intFromEnum(b.kind)], false, 58, bc);
        if (P.eqIsCut(b.kind)) C.chip(v, did, dev.id, bi, .slope, k.fmt("{d} dB/oct", .{b.slope_db}), false, 52, bc);
        C.chip(v, did, dev.id, bi, .place, place_label[@intFromEnum(b.place)], b.place != .stereo, 36, bc);
        if (P.eqHasGain(b.kind)) C.chip(v, did, dev.id, bi, .dyn, "Dyn", b.dyn, 24, bc);
        if (dyn_open) {
            C.chip(v, did, dev.id, bi, .dyn_auto, "Auto", false, 30, bc);
            C.chip(v, did, dev.id, bi, .ext, "Ext", b.dyn_ext, 22, bc);
            const gr_col = if (live_gr < -0.1) pal.dyn_cut else if (live_gr > 0.1) pal.dyn_boost else pal.text_dim;
            k.text(k.fmt("{s}{d:.1} dB", .{ if (live_gr > 0.05) "+" else "", live_gr }), .{ .face = .micro, .color = gr_col });
        }
        k.leaf(.{ .w = .grow });
        C.chip(v, did, dev.id, bi, .bypass, "On", !b.bypass, 20, bc);
        C.chip(v, did, dev.id, bi, .solo, "S", false, 14, bc);
        C.chip(v, did, dev.id, bi, .remove, "×", false, 14, bc);
    }
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 48, .gap = 2 });
        defer k.end();
        var fb: [24]u8 = undefined;
        C.val(v, did, dev.id, bi, b, .freq, "FREQ", k.fmt("{s}", .{fmtFreq(&fb, b.freq_hz)}), bc, pal, 0, 0);
        if (P.eqHasGain(b.kind)) C.val(v, did, dev.id, bi, b, .gain, "GAIN", k.fmt("{s}{d:.2}", .{ if (b.gain_db > 0) "+" else "", b.gain_db }), bc, pal, 0, 0);
        C.val(v, did, dev.id, bi, b, .q, if (P.eqIsCut(b.kind)) "RES" else "Q", k.fmt("{d:.3}", .{b.q}), bc, pal, 0, 0);
        if (dyn_open) {
            const gr_ratio = std.math.clamp(live_gr / @max(@abs(b.dyn_range_db), 3.0), -1, 1);
            const gr_col = if (live_gr < 0) pal.dyn_cut else pal.dyn_boost;
            C.val(v, did, dev.id, bi, b, .thresh, "THRESH", k.fmt("{d:.1}", .{b.dyn_thresh_db}), bc, pal, 0, 0);
            C.val(v, did, dev.id, bi, b, .range, "RANGE", k.fmt("{s}{d:.1}", .{ if (b.dyn_range_db > 0) "+" else "", b.dyn_range_db }), bc, pal, gr_ratio, gr_col);
            C.val(v, did, dev.id, bi, b, .attack, "ATTACK", k.fmt("{d:.1} ms", .{b.dyn_attack_ms}), bc, pal, 0, 0);
            C.val(v, did, dev.id, bi, b, .release, "RELEASE", k.fmt("{d:.0} ms", .{b.dyn_release_ms}), bc, pal, 0, 0);
        }
    }
}

// ---------------------------------------------------------------- band menu (right-click)

fn bandMenu(v: *View, did: []const u8, dev: *const core.Device, bi: u8, g: Rect, range: f32, pal: *const Palette) void {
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
        .bg = pal.panel,
        .radius = 4,
        .border = pal.panel_line,
        .floating = .{ .parent_anchor = .{ (mx - g.x) / g.w, (my - g.y) / g.h }, .self_anchor = .{ 0, 0 }, .z = 8, .capture = true },
    });
    defer k.end();
    const C = struct {
        fn item(v_: *View, did_: []const u8, d: Id, band: u8, it: u8, label: []const u8, on: bool, pal_: *const Palette) void {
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
                .bg = if (on) tk.withAlpha(v_.tok.accent, if (pal_.light) 44 else 38) else null,
                .radius = 2,
            });
            defer kk.end();
            kk.text(label, .{ .face = .micro, .color = if (on) (if (pal_.light) pal_.text else pal_.curve) else pal_.text });
        }
        fn sep(v_: *View) void {
            v_.lk.leaf(.{ .w = .grow, .h = .fixed, .hv = menu_row });
        }
    };
    for (shape_label, 0..) |l, i| C.item(v, did, dev.id, bi, @intCast(i), l, @intFromEnum(b.kind) == i, pal);
    C.sep(v);
    if (P.eqIsCut(b.kind)) {
        for ([_]u8{ 6, 12, 18, 24, 36, 48, 72, 96 }, 0..) |sl, i| C.item(v, did, dev.id, bi, @intCast(menu_slope0 + i), k.fmt("{d} dB/oct", .{sl}), b.slope_db == sl, pal);
    }
    for (place_label, 0..) |l, i| C.item(v, did, dev.id, bi, @intCast(menu_place0 + i), l, @intFromEnum(b.place) == i, pal);
    C.sep(v);
    C.item(v, did, dev.id, bi, menu_dyn, "Dynamic", b.dyn, pal);
    C.item(v, did, dev.id, bi, menu_bypass, "Bypass", b.bypass, pal);
    C.item(v, did, dev.id, bi, menu_delete, "Delete", false, pal);
    C.sep(v);
    C.item(v, did, dev.id, bi, menu_report, @import("ctx_menu.zig").report_label, false, pal);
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

/// D176: 1-click surgical bell cut (or Shift+click dynamic dip) at a detected hot resonance peak.
pub fn addHotPeakCut(v: *View, p: *const core.Project, dev: Id, s: *State, pk: HotPeak, dynamic: bool) ?u8 {
    const d = devOf(p, dev) orelse return null;
    var i: u8 = 0;
    while (i < nb) : (i += 1) {
        const cur = v.pendingBand(dev, i, d.eq[i]);
        if (cur.on) continue;
        var val: P.EqBand = .{
            .on = true,
            .kind = .bell,
            .freq_hz = std.math.clamp(pk.freq_hz, 10, 30_000),
            .gain_db = if (dynamic) 0 else std.math.clamp(pk.suggested_gain_db, -30, 30),
            .q = std.math.clamp(pk.suggested_q, 0.2, 40),
        };
        if (dynamic) {
            val.dyn = true;
            val.dyn_range_db = std.math.clamp(pk.suggested_gain_db - 1.5, -30, -1);
            val.dyn_thresh_db = autoThresholdDb(s, &d.eq_cfg, val.freq_hz);
        }
        setBand(v, dev, i, val, 0);
        s.sel = i;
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
            // Shift+Alt+drag on a band node pulls Dynamic EQ range directly on the graph
            if (mods.shift and mods.alt and P.eqHasGain(cur.kind)) {
                v.drag = .{ .eq_ctl = .{ .dev = b.dev, .band = b.band, .ctl = @intFromEnum(Ctl.dyn_handle), .y0 = y, .u0 = ctlNorm(cur, .range), .value0 = cur } };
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
                .dyn_handle => {
                    s.sel = c.band;
                    s.menu = null;
                    if (clicks >= 2) {
                        val.dyn = false;
                        val.dyn_range_db = (P.EqBand{}).dyn_range_db;
                        setBand(v, c.dev, c.band, val, 0);
                        return true;
                    }
                    v.drag = .{ .eq_ctl = .{ .dev = c.dev, .band = c.band, .ctl = c.ctl, .y0 = y, .u0 = ctlNorm(val, .range), .value0 = val } };
                },
                .dyn_auto => {
                    val.dyn = true;
                    val.dyn_thresh_db = autoThresholdDb(s, &d.eq_cfg, val.freq_hz);
                    setBand(v, c.dev, c.band, val, 0);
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
                    // Smart threshold init when enabling dynamic EQ from the default floor
                    if (val.dyn and val.dyn_thresh_db == (P.EqBand{}).dyn_thresh_db and s.have_frame) {
                        val.dyn_thresh_db = autoThresholdDb(s, &d.eq_cfg, val.freq_hz);
                    }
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
                .spec => {
                    s.spec_on = !s.spec_on;
                    if (!s.spec_on) {
                        s.spec_filled = 0;
                        s.spec_head = 0;
                    }
                    return true;
                },
                .hot_peak_0, .hot_peak_1, .hot_peak_2, .hot_peak_3 => {
                    const pi: usize = @intFromEnum(ctl) - @intFromEnum(Cfg.hot_peak_0);
                    if (pi < s.n_hot_peaks) {
                        _ = addHotPeakCut(v, p, c.dev, s, s.hot_peaks[pi], mods.shift);
                    }
                    return true;
                },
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
            const ctl: Ctl = @enumFromInt(d.ctl);
            if (ctl == .dyn_handle) {
                const dv = devOf(p, d.dev) orelse return;
                const s = state(v, d.dev) orelse return;
                const range = displayRange(&dv.eq_cfg);
                const g = parts(vw.devices.devLayout(v, L, p, d.dev)).display;
                const raw_range = if (mods.shift and !mods.alt)
                    d.value0.dyn_range_db + (d.y0 - y) / @max(g.h, 1) * (2 * range) * 0.25
                else
                    dbAt(g, y, range) - d.value0.gain_db;
                val.dyn = true;
                val.dyn_range_db = std.math.clamp(@round(raw_range * 10) / 10, -30, 30);
                if (!d.value0.dyn and s.have_frame) {
                    val.dyn_thresh_db = autoThresholdDb(s, &dv.eq_cfg, val.freq_hz);
                }
                setBand(v, d.dev, d.band, val, v.dragKey(11, d.dev *% 131 + d.band * 16 + d.ctl));
                return;
            }
            const k: f32 = if (mods.shift) 0.1 else 1;
            ctlSet(&val, ctl, d.u0 + (d.y0 - y) / 200 * k);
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
            if (ctl == .dyn_handle) {
                const k: f32 = if (mods.shift) 0.2 else 1;
                val.dyn = true;
                val.dyn_range_db = std.math.clamp(@round((val.dyn_range_db - dy * 0.05 * k) * 10) / 10, -30, 30);
                setBand(v, c.dev, c.band, val, bandKey(c.dev, c.band) ^ c.ctl);
                return true;
            }
            ctlSet(&val, ctl, ctlNorm(val, ctl) - dy * (if (mods.shift) @as(f32, 0.0005) else 0.003));
            setBand(v, c.dev, c.band, val, bandKey(c.dev, c.band) ^ c.ctl);
            return true;
        },
        else => return false,
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const EqHarness = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    dev: Id,

    fn init(gpa: std.mem.Allocator, prov: T.EqProvider) !EqHarness {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        const tr = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Lead") } })).created;
        const dev = (try p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .eq } })).created;
        var v = try View.init(gpa, tk.defaults());
        errdefer v.deinit();
        v.resize(1440, 900, 2);
        v.sel_track = tr;
        v.sel_device = dev;
        v.eq_provider = prov;
        var h: EqHarness = .{ .gpa = gpa, .p = p, .v = v, .dev = dev };
        try h.tick();
        return h;
    }

    fn deinit(h: *EqHarness) void {
        h.v.deinit();
        h.p.deinit(h.gpa);
    }

    fn tick(h: *EqHarness) !void {
        const reqs = h.v.update(&h.p, .{}, .{});
        const copy = try h.gpa.dupe(T.Request, reqs);
        defer h.gpa.free(copy);
        for (copy) |r| switch (r) {
            .edit => |ed| _ = try h.p.apply(h.gpa, ed.cmd),
            else => {},
        };
    }

    fn ev(h: *EqHarness, e: T.Event) !void {
        try h.v.inject(e);
        try h.tick();
    }

    fn devPtr(h: *const EqHarness) *const core.Device {
        const loc = h.p.findDevice(h.dev).?;
        return &h.p.tracks.items[loc.track].devices.items[loc.device];
    }

    fn displayRect(h: *EqHarness) Rect {
        return parts(vw.devices.devLayout(&h.v, h.v.layout(), &h.p, h.dev)).display;
    }

    fn centre(h: *const EqHarness, t: vw.Target) [2]f32 {
        const n = h.v.findNode(t).?;
        return .{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
    }
};

test "eq_ui: dynamic EQ handle drag, Shift+Alt+drag, Auto-threshold and live GR curve rendering" {
    const gpa = testing.allocator;
    const Mock = struct {
        var dyn_gr: f32 = 0;
        var spec_level: f32 = -18;
        fn curve(_: ?*anyopaque, bands: *const [nb]P.EqBand, _: f32, _: f64, freqs: []const f64, total: []f64, per: []f64) void {
            @memset(total, 0);
            @memset(per, 0);
            for (bands, 0..) |b, bi| {
                if (!b.on) continue;
                for (freqs, 0..) |fr, i| {
                    const o = std.math.log2(fr / @as(f64, b.freq_hz));
                    const v: f64 = b.gain_db * @exp(-o * o * 2.0);
                    per[bi * freqs.len + i] = v;
                    total[i] += v;
                }
            }
        }
        fn frame(_: ?*anyopaque, _: Id, _: *const P.EqConfig, cols: u16, _: bool, out: *T.EqFrame) bool {
            out.cols = cols;
            out.has_post = true;
            for (0..cols) |c| out.post[c] = spec_level;
            out.dyn_db = @splat(0);
            out.dyn_db[0] = dyn_gr;
            return true;
        }
    };
    Mock.dyn_gr = 0;
    Mock.spec_level = -18;

    var h = try EqHarness.init(gpa, .{ .curve = Mock.curve, .frame = Mock.frame });
    defer h.deinit();

    // Add band 0 at 1 kHz / +2 dB
    _ = try h.p.apply(gpa, .{ .set_eq_band = .{ .device = h.dev, .band = 0, .value = .{ .on = true, .kind = .bell, .freq_hz = 1000, .gain_db = 2, .q = 1 } } });
    try h.tick();

    // Select band 0 -> dynamic-range pull handle appears on the graph
    const nb0 = h.centre(.{ .eq_band = .{ .dev = h.dev, .band = 0 } });
    try h.ev(.{ .pointer_down = .{ .x = nb0[0], .y = nb0[1] } });
    try h.ev(.{ .pointer_up = .{ .x = nb0[0], .y = nb0[1] } });
    const dh_target: vw.Target = .{ .eq_ctl = .{ .dev = h.dev, .band = 0, .ctl = @intFromEnum(Ctl.dyn_handle) } };
    try testing.expect(h.v.findNode(dh_target) != null);

    // Drag the dynamic handle downward to pull a dynamic cut directly on the graph
    const g = h.displayRect();
    const dh = h.centre(dh_target);
    const pull_y = yOf(g, -6, 12); // -6 dB target -> -8 dB range from +2 dB static gain
    try h.ev(.{ .pointer_down = .{ .x = dh[0], .y = dh[1] } });
    try h.ev(.{ .pointer_move = .{ .x = dh[0], .y = pull_y } });
    try h.ev(.{ .pointer_up = .{ .x = dh[0], .y = pull_y } });
    try h.tick();

    var b = h.devPtr().eq[0];
    try testing.expect(b.dyn);
    try testing.expectApproxEqAbs(@as(f32, -8.0), b.dyn_range_db, 0.35);

    // Floating band panel exposes Auto-threshold button; clicking sets smart threshold from live spectrum
    const auto_target: vw.Target = .{ .eq_ctl = .{ .dev = h.dev, .band = 0, .ctl = @intFromEnum(Ctl.dyn_auto) } };
    try testing.expect(h.v.findNode(auto_target) != null);
    Mock.spec_level = -14;
    try h.tick();
    const ap = h.centre(auto_target);
    try h.ev(.{ .pointer_down = .{ .x = ap[0], .y = ap[1] } });
    try h.ev(.{ .pointer_up = .{ .x = ap[0], .y = ap[1] } });
    try h.tick();
    b = h.devPtr().eq[0];
    try testing.expectApproxEqAbs(@as(f32, -17.0), b.dyn_thresh_db, 1.0);

    // Live animated GR ribbon + outer node GR arc emit extra geometry when dyn_db is active
    Mock.dyn_gr = 0;
    try h.tick();
    const n_idle = h.v.n_instances;
    Mock.dyn_gr = -5.5;
    try h.tick();
    const n_live = h.v.n_instances;
    try testing.expect(n_live > n_idle + 20);

    // Shift+Alt+drag on band node also adjusts dynamic range directly
    const bn = h.centre(.{ .eq_band = .{ .dev = h.dev, .band = 0 } });
    const boost_y = yOf(g, 8, 12);
    try h.ev(.{ .pointer_down = .{ .x = bn[0], .y = bn[1], .mods = .{ .shift = true, .alt = true } } });
    try h.ev(.{ .pointer_move = .{ .x = bn[0], .y = boost_y, .mods = .{ .shift = true, .alt = true } } });
    try h.ev(.{ .pointer_up = .{ .x = bn[0], .y = boost_y } });
    try h.tick();
    try testing.expect(h.devPtr().eq[0].dyn_range_db > 4.0);

    // Double-clicking the dynamic handle turns Dynamic EQ off cleanly
    const dh2 = h.centre(dh_target);
    try h.ev(.{ .pointer_down = .{ .x = dh2[0], .y = dh2[1], .clicks = 2 } });
    try h.ev(.{ .pointer_up = .{ .x = dh2[0], .y = dh2[1] } });
    try h.tick();
    try testing.expect(!h.devPtr().eq[0].dyn);
}

test "eq_ui: D175 hover stillness peak-hold activates, holds maxima, and decays on movement" {
    const gpa = testing.allocator;
    const Mock = struct {
        var lvl: f32 = -15;
        fn curve(_: ?*anyopaque, _: *const [nb]P.EqBand, _: f32, _: f64, freqs: []const f64, total: []f64, per: []f64) void {
            _ = freqs;
            @memset(total, 0);
            @memset(per, 0);
        }
        fn frame(_: ?*anyopaque, _: Id, _: *const P.EqConfig, cols: u16, _: bool, out: *T.EqFrame) bool {
            out.cols = cols;
            out.has_post = true;
            for (0..cols) |c| out.post[c] = -42;
            out.post[cols / 2] = lvl;
            return true;
        }
    };
    Mock.lvl = -12;
    var h = try EqHarness.init(gpa, .{ .curve = Mock.curve, .frame = Mock.frame });
    defer h.deinit();

    const g = h.displayRect();
    const px = g.x + g.w * 0.5;
    const py = g.y + g.h * 0.5;
    const st = state(&h.v, h.dev).?;

    // Move pointer into EQ display and keep it still for hover_still_threshold frames
    try h.ev(.{ .pointer_move = .{ .x = px, .y = py } });
    try testing.expect(!st.hold_active);
    for (0..hover_still_threshold) |_| try h.tick();
    try testing.expect(st.hold_active);

    const mid = @as(usize, st.frame.cols) / 2;
    try testing.expectApproxEqAbs(@as(f32, -12), st.hold_db[mid], 0.2);

    // Live signal drops, but hover max-hold retains the -12 dB peak
    Mock.lvl = -36;
    try h.tick();
    try testing.expect(st.hold_active);
    try testing.expectApproxEqAbs(@as(f32, -12), st.hold_db[mid], 0.2);

    // MCP tree reports max_hold:true
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try h.v.writeTree(&aw.writer, &h.p, .{});
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"max_hold\":true") != null);

    // Resume moving pointer > hover_move_eps -> hold releases and decays smoothly
    try h.ev(.{ .pointer_move = .{ .x = px + 24, .y = py } });
    try testing.expect(!st.hold_active);
    const after_1 = st.hold_db[mid];
    try testing.expect(after_1 < -12 and after_1 > -36);
    for (0..40) |_| try h.tick();
    try testing.expectApproxEqAbs(@as(f32, -36), st.hold_db[mid], 0.2);
}

test "eq_ui: D176 hot-peak detection, 1-click surgical cut, and D16 spectrogram toggle + light theme" {
    const gpa = testing.allocator;
    const Mock = struct {
        fn curve(_: ?*anyopaque, _: *const [nb]P.EqBand, _: f32, _: f64, freqs: []const f64, total: []f64, per: []f64) void {
            _ = freqs;
            @memset(total, 0);
            @memset(per, 0);
        }
        fn frame(_: ?*anyopaque, _: Id, _: *const P.EqConfig, cols: u16, _: bool, out: *T.EqFrame) bool {
            out.cols = cols;
            out.has_post = true;
            for (0..cols) |c| {
                const fc = colCenterFreq(c, cols);
                const dist = @abs(@log(fc / 2400.0));
                out.post[c] = -38.0 + 24.0 * @exp(-dist * dist * 160.0);
            }
            return true;
        }
    };
    var h = try EqHarness.init(gpa, .{ .curve = Mock.curve, .frame = Mock.frame });
    defer h.deinit();

    const g = h.displayRect();
    const st = state(&h.v, h.dev).?;

    // Run frames so D176 temporal persistence builds up on the 2.4 kHz resonance
    const peak_x = xOf(g, 2400);
    try h.ev(.{ .pointer_move = .{ .x = peak_x, .y = g.y + g.h * 0.4 } });
    for (0..24) |_| try h.tick();

    try testing.expect(st.n_hot_peaks >= 1);
    try testing.expect(st.hot_peaks[0].freq_hz > 2100 and st.hot_peaks[0].freq_hz < 2700);
    try testing.expect(st.hot_peaks[0].score > 0.5);

    // Clickable hot-peak pin is emitted in the layout/MCP tree
    const pin_t: vw.Target = .{ .eq_cfg = .{ .dev = h.dev, .ctl = @intFromEnum(Cfg.hot_peak_0) } };
    try testing.expect(h.v.findNode(pin_t) != null);

    // 1-click on the pin adds a surgical bell cut right at ~2.4 kHz
    const pp = h.centre(pin_t);
    try h.ev(.{ .pointer_down = .{ .x = pp[0], .y = pp[1] } });
    try h.ev(.{ .pointer_up = .{ .x = pp[0], .y = pp[1] } });
    try h.tick();
    const cut_band = h.devPtr().eq[0];
    try testing.expect(cut_band.on);
    try testing.expectEqual(P.EqBandKind.bell, cut_band.kind);
    try testing.expect(cut_band.freq_hz > 2100 and cut_band.freq_hz < 2700);
    try testing.expect(cut_band.gain_db <= -3.0);
    try testing.expect(cut_band.q >= 5.0);
    // Once notched, the pin hides automatically (no clutter)
    try testing.expect(h.v.findNode(pin_t) == null);

    // D16: Spectrogram toggle in the bottom bar populates waterfall & emits backdrop cells
    const spec_t: vw.Target = .{ .eq_cfg = .{ .dev = h.dev, .ctl = @intFromEnum(Cfg.spec) } };
    try testing.expect(h.v.findNode(spec_t) != null);
    try h.tick();
    const before_spec = h.v.n_instances;
    const sp = h.centre(spec_t);
    try h.ev(.{ .pointer_down = .{ .x = sp[0], .y = sp[1] } });
    try h.ev(.{ .pointer_up = .{ .x = sp[0], .y = sp[1] } });
    for (0..4) |_| try h.tick();
    try testing.expect(st.spec_on);
    try testing.expect(st.spec_filled >= 3);
    try testing.expect(h.v.n_instances > before_spec + 20);

    // Light theme rendering produces a light palette cleanly with zero overflow
    h.v.tok.bg_app = tk.parseHex("#f4f5f7");
    h.v.tok.surface_inset = tk.parseHex("#eaedf2");
    h.v.tok.surface_panel = tk.parseHex("#ffffff");
    h.v.tok.text_primary = tk.parseHex("#141820");
    const lpal = paletteFor(&h.v.tok);
    try testing.expect(lpal.light);
    try testing.expect(draw.lumOf(lpal.bg_top) > 0.8);
    try testing.expect(draw.lumOf(lpal.curve) < 0.25);
    try h.tick();
    try testing.expect(h.v.n_instances < View.max_instances);
}
