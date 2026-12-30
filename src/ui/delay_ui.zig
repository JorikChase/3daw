//! Bespoke Echo / Delay v2 visualization panel (R37 §2.1):
//! Dual-lane stereo echo timeline (L / R taps with Ping-Pong cross-bounce connectors, decay
//! envelope curve, Freeze hold glow, live wet L/R RMS activity) + 2-pole SVF loop filter
//! passband curve (HP + LP + resonant Q) + Mode / Tape Drive / Mod / Ducking status badges.
//!
//! Display-only leaf (no hit ids/tags) drawn inside `fx_ui.body` beside the parameter columns,
//! so layout, hit targets, and MCP tree stay 100% identical across Studio and every instrument
//! theme (`theme_test.zig`). Adapts cleanly to all 42 themes (light & dark, contrast ≥ 4.5:1).
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const skin = @import("skin.zig");

const Rect = draw.Rect;
const Emitter = draw.Emitter;
const Rgba = tk.Rgba;
const F = core.fx;
const D = core.fx.delay;

pub const Ctx = struct {
    t: *const tk.Tokens,
    fx: [24]f32,
    n_fx: usize,
    /// Telemetry from engine/fx.zig: [wet_rms_l, wet_rms_r, duck_gr_db].
    gr: [3]f32,
    bpm: f64,
    bpb: u8,
    color: Rgba,
    bypass: bool,
};

fn val(c: *const Ctx, idx: usize, def: f32) f32 {
    return if (idx < c.n_fx) c.fx[idx] else def;
}

/// 2-pole SVF bandpass magnitude (matches dsp/delay.zig `filterMag`).
fn svfBandMag(hz: f64, hp_hz: f64, lp_hz: f64, q: f64) f64 {
    const k = 1.0 / std.math.clamp(q, 0.5, 4.0);
    const rh = hz / @max(hp_hz, 5.0);
    const rh2 = rh * rh;
    const mh = rh2 / @sqrt((1.0 - rh2) * (1.0 - rh2) + (k * rh) * (k * rh));
    const rl = hz / @max(lp_hz, 50.0);
    const rl2 = rl * rl;
    const ml = 1.0 / @sqrt((1.0 - rl2) * (1.0 - rl2) + (k * rl) * (k * rl));
    return mh * ml;
}

fn wellOf(t: *const tk.Tokens, accent: Rgba) skin.Well {
    if (skin.framed(t)) return skin.well(t, accent);
    const bg = t.surface_inset;
    const data = skin.legibleAt(t, accent, bg, 3.0);
    const curve = skin.legibleAt(t, t.text_primary, bg, 4.5);
    const label = skin.legibleAt(t, t.text_secondary, bg, 4.5);
    return .{
        .bg = bg,
        .data = data,
        .curve = curve,
        .handle = data,
        .grid = if (t.look.light) tk.withAlpha(t.text_primary, 28) else tk.withAlpha(t.text_primary, 24),
        .label = label,
        .ghost = tk.withAlpha(t.text_secondary, 70),
        .field = false,
    };
}

fn drawWell(e: *Emitter, t: *const tk.Tokens, r: Rect, W: skin.Well, clip: Rect) void {
    if (skin.framed(t)) {
        skin.wellRect(e, t, r, W, clip);
    } else {
        e.rect(r, W.bg, t.radius_sm, clip);
        if (r.w > 2 and r.h > 2) {
            const b = t.line_grid;
            e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, b, 0, clip);
            e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, b, 0, clip);
            e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, b, 0, clip);
            e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, b, 0, clip);
        }
    }
}

pub fn draw_(ctx: ?*const anyopaque, e: *Emitter, r: Rect, clip: Rect) void {
    const c: *const Ctx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    if (r.w < 100 or r.h < 56) return;
    const cl = r.intersect(clip);
    const base_col = if (c.bypass) tk.withAlpha(c.color, 110) else c.color;
    const W = wellOf(t, base_col);
    drawWell(e, t, r, W, cl);

    const inner = r.inset(5);
    if (inner.w < 60 or inner.h < 40) return;

    // Resolve delay parameters (backward-compatible with legacy defaults)
    const sync = val(c, D.sync, 1) >= 0.5;
    const v2 = val(c, D.filter_q, 0.707) >= 0.1;
    const bpm = @max(c.bpm, 20.0);
    const div_l: usize = @intFromFloat(std.math.clamp(@round(val(c, D.division, 6)), 0, @as(f32, @floatFromInt(F.divisions.len - 1))));
    const div_r: usize = @intFromFloat(std.math.clamp(@round(val(c, D.r_division, 5)), 0, @as(f32, @floatFromInt(F.divisions.len - 1))));
    const ms_l: f64 = if (sync)
        F.divisionQuarters(div_l, c.bpb) * 60000.0 / bpm
    else
        std.math.clamp(@as(f64, val(c, D.time, 375)), 1.0, 5000.0);
    const raw_mode: usize = if (v2) @intFromFloat(std.math.clamp(@round(val(c, D.mode, 0)), 0, 3)) else 0;
    const legacy_pp = val(c, D.pingpong, 0) >= 0.5;
    const mode: usize = if (raw_mode == 0 and legacy_pp) 1 else raw_mode;
    const offset_frac: f64 = if (v2) std.math.clamp(@as(f64, val(c, D.offset, 0)), -0.5, 0.5) else 0;
    const ms_r: f64 = if (mode == 2)
        (if (sync) F.divisionQuarters(div_r, c.bpb) * 60000.0 / bpm else std.math.clamp(@as(f64, val(c, D.r_time, 250)), 1.0, 5000.0))
    else
        std.math.clamp(ms_l * (1.0 + offset_frac), 1.0, 5000.0);

    const fb = std.math.clamp(val(c, D.feedback, 0.35), 0.0, 1.1);
    const hp_hz: f64 = std.math.clamp(@as(f64, val(c, D.hp, 40)), 20.0, 2000.0);
    const lp_hz: f64 = std.math.clamp(@as(f64, val(c, D.lp, 12000)), 500.0, 20000.0);
    const flt_q: f64 = if (v2) std.math.clamp(@as(f64, val(c, D.filter_q, 0.707)), 0.5, 4.0) else 0.7071;
    const drive: f32 = if (v2) std.math.clamp(val(c, D.drive, 0), 0, 1) else 0;
    const mod_d: f32 = if (v2) std.math.clamp(val(c, D.mod_depth, 0), 0, 1) else 0;
    const freeze = v2 and val(c, D.freeze, 0) >= 0.5;
    const duck_db = if (v2) val(c, D.ducking, 0) else 0;

    // Colours adapted for both light & dark themes (contrast ≥ 4.5:1 on text)
    const col_l = if (W.field) W.data else skin.legibleAt(t, base_col, W.bg, 3.0);
    const col_r = if (W.field) W.curve else skin.legibleAt(t, t.modulation, W.bg, 3.0);
    const col_freeze = skin.legibleAt(t, tk.rgba(56, 178, 240, 255), W.bg, 4.5);
    const col_warn = skin.legibleAt(t, t.state_warn, W.bg, 4.5);
    const col_txt = skin.legibleAt(t, t.text_primary, W.bg, 4.5);
    const col_dim = skin.legibleAt(t, t.text_secondary, W.bg, 4.5);

    // ---- 1. Header status strip (14 px)
    const hdr_h: f32 = 14;
    var bx = inner.x;
    const by = inner.y;
    const mode_txt = F.delay_modes[@min(mode, F.delay_modes.len - 1)];
    {
        var mb: [24]u8 = undefined;
        const ml = skin.caps(t, &mb, mode_txt);
        const mw = e.measure(.micro, ml) + 8;
        e.rect(.{ .x = bx, .y = by, .w = mw, .h = 12 }, tk.withAlpha(col_l, if (t.look.light) 36 else 44), 2, cl);
        e.text(.micro, ml, bx + 4, by + 9, col_txt, cl);
        bx += mw + 5;
    }
    if (freeze) {
        const fl = "FREEZE";
        const fw = e.measure(.micro, fl) + 8;
        e.rect(.{ .x = bx, .y = by, .w = fw, .h = 12 }, tk.withAlpha(col_freeze, if (t.look.light) 42 else 55), 2, cl);
        e.text(.micro, fl, bx + 4, by + 9, col_freeze, cl);
        bx += fw + 5;
    }
    if (drive > 0.01 and bx + 44 < inner.x + inner.w) {
        var db: [24]u8 = undefined;
        const ds = std.fmt.bufPrint(&db, "TAPE {d:.0}%", .{drive * 100}) catch "";
        e.text(.micro, ds, bx, by + 9, col_warn, cl);
        bx += e.measure(.micro, ds) + 6;
    }
    if (mod_d > 0.01 and bx + 40 < inner.x + inner.w) {
        var mb: [24]u8 = undefined;
        const ms = std.fmt.bufPrint(&mb, "MOD {d:.0}%", .{mod_d * 100}) catch "";
        e.text(.micro, ms, bx, by + 9, col_r, cl);
        bx += e.measure(.micro, ms) + 6;
    }
    // Right-aligned live ducking or L/R timing readout
    {
        var rb: [40]u8 = undefined;
        const rs = if (duck_db > 0.1 and c.gr[2] < -0.1)
            std.fmt.bufPrint(&rb, "DUCK {d:.1} dB", .{c.gr[2]}) catch ""
        else if (@abs(ms_l - ms_r) > 0.5)
            std.fmt.bufPrint(&rb, "{d:.0} / {d:.0} ms", .{ ms_l, ms_r }) catch ""
        else
            std.fmt.bufPrint(&rb, "{d:.0} ms", .{ms_l}) catch "";
        const rw = e.measure(.micro, rs);
        if (inner.x + inner.w - rw > bx + 4) {
            e.text(.micro, rs, inner.x + inner.w - rw, by + 9, if (c.gr[2] < -0.5) col_warn else col_dim, cl);
        }
    }

    // ---- 2. Split remaining height: Echo Timeline (top) + Filter Passband (bottom)
    const body_y = inner.y + hdr_h + 3;
    const body_h = inner.h - hdr_h - 3;
    const show_flt = body_h >= 68;
    const flt_h: f32 = if (show_flt) @max(24, @min(44, body_h * 0.30)) else 0;
    const gap_h: f32 = if (show_flt) 5 else 0;
    const tl = Rect{ .x = inner.x, .y = body_y, .w = inner.w, .h = @max(24, body_h - flt_h - gap_h) };

    drawTimeline(e, t, tl, W, mode, ms_l, ms_r, fb, freeze, c.gr, col_l, col_r, col_freeze, col_dim, cl);

    if (show_flt) {
        const fr = Rect{ .x = inner.x, .y = tl.y + tl.h + gap_h, .w = inner.w, .h = flt_h };
        drawFilter(e, t, fr, W, hp_hz, lp_hz, flt_q, col_l, col_dim, cl);
    }
}

fn drawTimeline(
    e: *Emitter,
    t: *const tk.Tokens,
    r: Rect,
    W: skin.Well,
    mode: usize,
    ms_l: f64,
    ms_r: f64,
    fb: f32,
    freeze: bool,
    gr: [3]f32,
    col_l: Rgba,
    col_r: Rgba,
    col_freeze: Rgba,
    col_dim: Rgba,
    clip: Rect,
) void {
    const gutter: f32 = 14;
    const plot = Rect{ .x = r.x + gutter, .y = r.y, .w = @max(20, r.w - gutter), .h = r.h };
    const mid_y = plot.y + plot.h * 0.5;
    const lane_h = plot.h * 0.5 - 3;

    // Lane labels & live wet RMS pulses in gutter
    const top_lab = if (mode == 3) "M" else "L";
    const bot_lab = if (mode == 3) "S" else "R";
    e.text(.micro, top_lab, r.x + 1, plot.y + lane_h * 0.5 + 3, col_l, clip);
    e.text(.micro, bot_lab, r.x + 1, mid_y + lane_h * 0.5 + 5, col_r, clip);
    const rms_l = std.math.clamp(gr[0] * 1.6, 0, 1);
    const rms_r = std.math.clamp(gr[1] * 1.6, 0, 1);
    if (rms_l > 0.01) e.rect(.{ .x = r.x + gutter - 4, .y = mid_y - 2 - lane_h * rms_l, .w = 2, .h = lane_h * rms_l }, col_l, 1, clip);
    if (rms_r > 0.01) e.rect(.{ .x = r.x + gutter - 4, .y = mid_y + 2, .w = 2, .h = lane_h * rms_r }, col_r, 1, clip);

    // Centre divider + vertical time grid ticks (4 quarters of the display window)
    const max_tap = @max(ms_l, ms_r);
    const span_ms = std.math.clamp(max_tap * 6.0, 250.0, 6000.0);
    for (1..4) |qi| {
        const gx = plot.x + plot.w * @as(f32, @floatFromInt(qi)) / 4.0;
        e.rect(.{ .x = gx, .y = plot.y, .w = 1, .h = plot.h }, W.grid, 0, clip);
    }
    e.rect(.{ .x = plot.x, .y = mid_y, .w = plot.w, .h = 1 }, tk.withAlpha(W.label, 80), 0, clip);

    const active_fb: f32 = if (freeze) 1.0 else fb;
    const cells = skin.framed(t) and t.look.viz.gr == .cells;
    const stem_w: f32 = std.math.clamp(plot.w / 46.0, 2.5, 6.0);

    // Draw dry reference impulse at x = 0
    e.rect(.{ .x = plot.x, .y = mid_y - lane_h * 0.92, .w = 2, .h = lane_h * 0.92 }, tk.withAlpha(W.curve, 160), 1, clip);
    e.rect(.{ .x = plot.x, .y = mid_y + 1, .w = 2, .h = lane_h * 0.92 }, tk.withAlpha(W.curve, 160), 1, clip);

    if (mode == 1) {
        // Ping-Pong: taps alternate L (k = 1, 3, 5…) and R (k = 2, 4, 6…) with diagonal bounce lines
        var lvl: f32 = 0.95;
        var prev_x: f32 = plot.x;
        var prev_y: f32 = mid_y;
        const step_ms = @max(ms_l, 1.0);
        const max_k: usize = 20;
        for (1..max_k + 1) |k| {
            const tm = step_ms * @as(f64, @floatFromInt(k));
            if (tm > span_ms) break;
            const u: f32 = @floatCast(tm / span_ms);
            const x = plot.x + u * (plot.w - stem_w);
            const amp = std.math.clamp(lvl, 0, 1);
            if (amp < 0.02) break;
            const is_l = (k % 2) == 1;
            const h = @max(2, amp * lane_h * 0.92);
            const col = if (freeze) col_freeze else if (is_l) col_l else col_r;
            const tip_y = if (is_l) mid_y - 1 - h else mid_y + 2 + h;
            // Bounce connector from previous echo tip
            e.segment(prev_x, prev_y, x + stem_w * 0.5, tip_y, 1, tk.withAlpha(col, if (t.look.light) 95 else 75), clip);
            const br = Rect{ .x = x, .y = if (is_l) mid_y - 1 - h else mid_y + 2, .w = stem_w, .h = h };
            if (cells) {
                prim.ledBar(e, br, 1, col, .{ .cell = 3, .gap = 1, .off = 0, .vertical = true }, clip, null);
            } else {
                e.rect(br, col, 1, clip);
            }
            // Cap dot at tip
            e.rect(.{ .x = x + stem_w * 0.5 - 1.5, .y = tip_y - 1.5, .w = 3, .h = 3 }, W.curve, 1.5, clip);
            prev_x = x + stem_w * 0.5;
            prev_y = tip_y;
            lvl *= active_fb;
        }
    } else {
        // Stereo / Dual L/R / Mid-Side: independent L (top) and R (bottom) echo trains + envelope
        const times = [2]f64{ @max(ms_l, 1.0), @max(ms_r, 1.0) };
        const cols = [2]Rgba{ if (freeze) col_freeze else col_l, if (freeze) col_freeze else col_r };
        for (0..2) |ch| {
            var lvl: f32 = 0.95;
            var prev_x: f32 = plot.x;
            var prev_y: f32 = if (ch == 0) mid_y - 1 - lane_h * 0.92 else mid_y + 2 + lane_h * 0.92;
            const max_k: usize = 20;
            for (1..max_k + 1) |k| {
                const tm = times[ch] * @as(f64, @floatFromInt(k));
                if (tm > span_ms) break;
                const u: f32 = @floatCast(tm / span_ms);
                const x = plot.x + u * (plot.w - stem_w);
                const amp = std.math.clamp(lvl, 0, 1);
                if (amp < 0.02) break;
                const h = @max(2, amp * lane_h * 0.92);
                const tip_y = if (ch == 0) mid_y - 1 - h else mid_y + 2 + h;
                // Decay envelope segment
                e.segment(prev_x, prev_y, x + stem_w * 0.5, tip_y, 1, tk.withAlpha(cols[ch], if (t.look.light) 110 else 85), clip);
                const br = Rect{ .x = x, .y = if (ch == 0) mid_y - 1 - h else mid_y + 2, .w = stem_w, .h = h };
                if (cells) {
                    prim.ledBar(e, br, 1, cols[ch], .{ .cell = 3, .gap = 1, .off = 0, .vertical = true }, clip, null);
                } else {
                    e.rect(br, cols[ch], 1, clip);
                }
                prev_x = x + stem_w * 0.5;
                prev_y = tip_y;
                lvl *= active_fb;
            }
        }
    }
    _ = col_dim;
}

fn drawFilter(
    e: *Emitter,
    t: *const tk.Tokens,
    r: Rect,
    W: skin.Well,
    hp_hz: f64,
    lp_hz: f64,
    q: f64,
    col_accent: Rgba,
    col_dim: Rgba,
    clip: Rect,
) void {
    // Subtle separator and log-frequency markers (100 Hz, 1 kHz, 10 kHz)
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, W.grid, 0, clip);
    const fr = Rect{ .x = r.x, .y = r.y + 2, .w = r.w, .h = @max(12, r.h - 2) };
    const marks = [_]f64{ 100, 1000, 10000 };
    const mlabels = [_][]const u8{ "100", "1k", "10k" };
    for (marks, mlabels) |hz, ml| {
        const u: f32 = @floatCast(@log(hz / 20.0) / @log(1000.0));
        const gx = fr.x + u * fr.w;
        e.rect(.{ .x = gx, .y = fr.y, .w = 1, .h = fr.h }, W.grid, 0, clip);
        e.text(.micro, ml, gx + 2, fr.y + fr.h - 1, col_dim, clip);
    }

    // Evaluate 2-pole HP + LP SVF response on 48 log-spaced bins (20 Hz .. 20 kHz)
    const n_pts = 48;
    var ys: [n_pts]f32 = undefined;
    for (0..n_pts) |i| {
        const u = @as(f64, @floatFromInt(i)) / @as(f64, n_pts - 1);
        const hz = 20.0 * std.math.pow(f64, 1000.0, u);
        const mag = svfBandMag(hz, hp_hz, lp_hz, q);
        const db = 20.0 * std.math.log10(@max(mag, 1e-4));
        // Map +12 dB (resonant peak) .. −24 dB to 0..1 (0 = top, 1 = bottom)
        ys[i] = std.math.clamp((12.0 - @as(f32, @floatCast(db))) / 36.0, 0.0, 1.0);
    }

    // Fill under curve + crisp curve stroke
    prim.plot(e, fr, &ys, tk.withAlpha(col_accent, if (t.look.light) 50 else 44), .{ .mode = .fill, .fill = 1, .no_line = true }, clip);
    prim.plot(e, fr, &ys, col_accent, .{ .width = 1.6 }, clip);

    // HP & LP vertical cutoff indicators
    const u_hp: f32 = @floatCast(std.math.clamp(@log(@max(hp_hz, 20.0) / 20.0) / @log(1000.0), 0.0, 1.0));
    const u_lp: f32 = @floatCast(std.math.clamp(@log(@min(lp_hz, 20000.0) / 20.0) / @log(1000.0), 0.0, 1.0));
    e.rect(.{ .x = fr.x + u_hp * fr.w, .y = fr.y, .w = 1.5, .h = fr.h }, tk.withAlpha(W.curve, 150), 0, clip);
    e.rect(.{ .x = fr.x + u_lp * fr.w, .y = fr.y, .w = 1.5, .h = fr.h }, tk.withAlpha(W.curve, 150), 0, clip);

    // Compact cutoff label top-right
    var fb_buf: [32]u8 = undefined;
    const flab = if (lp_hz >= 1000)
        std.fmt.bufPrint(&fb_buf, "{d:.0}Hz–{d:.1}k", .{ hp_hz, lp_hz / 1000.0 }) catch ""
    else
        std.fmt.bufPrint(&fb_buf, "{d:.0}–{d:.0}Hz", .{ hp_hz, lp_hz }) catch "";
    const lw = e.measure(.micro, flab);
    e.text(.micro, flab, fr.x + fr.w - lw - 2, fr.y + 9, col_dim, clip);
}
