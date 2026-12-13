//! D174: Main's wide meter in its track header (the Live-style right-hand header), so the master
//! can be judged there: stereo L/R bars with peak (light) and RMS (solid), a peak-hold readout in
//! dB (click it, or the bars, to reset; it turns red and stays red after an over, > 0 dBFS), and
//! when a Compressor, Limiter or Multiband sits on Main its gain reduction as a bar growing down
//! from the top, with its dB. Other tracks keep the slim meter.
//!
//! It sits at the right end of Main's name strip (Main's row has no clip lane controls there), so
//! the header columns keep their widths. Values come from `Status.master` (peak and RMS, the
//! engine's lock-free meter message) and `Status.fx_gr`; the hold, over latch and RMS ballistics
//! live here on the UI thread.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");

const View = vw.View;
const Rect = draw.Rect;
const Id = core.Id;

pub const State = struct {
    /// Highest peak since the last reset (linear).
    hold: f32 = 0,
    /// An over (> 0 dBFS) since the last reset.
    over: bool = false,
    /// Displayed RMS (smoothed) and gain reduction (dB ≤ 0, released slowly).
    rms: [2]f32 = .{ 0, 0 },
    gr: f32 = 0,
    /// A dynamics device sits on Main (the GR bar is shown).
    has_gr: bool = false,
    /// The peak shown when the hold was reset: not latched again until the level moves (the
    /// engine keeps reporting its last peak while no audio runs).
    stale: f32 = 0,
};

/// Widest the block gets, narrowest it is drawn at (below: Main keeps the slim meter).
pub const block_w: f32 = 60;
pub const min_w: f32 = 34;
/// Room the name keeps in the strip.
const name_keep: f32 = 70;

/// The block's width in a name strip `strip_w` wide (0 = no room: the slim meter).
pub fn width(strip_w: f32) f32 {
    const w = @min(block_w, strip_w - name_keep);
    return if (w >= min_w) w else 0;
}

/// The T / A toggles take the strip's top right corner (automation_ui, takes_ui): a tall row puts
/// the block under them, a short one to their left (the name gives way, `nameCut`).
const toggles_w: f32 = 38;
const tall_h: f32 = 50;

pub fn rect(strip: Rect, row: Rect) ?Rect {
    const w = width(strip.w - (if (row.h >= tall_h) 0 else toggles_w));
    if (w == 0 or row.h < 18) return null;
    if (row.h >= tall_h) return .{ .x = strip.x + strip.w - w - 3, .y = row.y + 21, .w = w, .h = row.h - 24 };
    return .{ .x = strip.x + strip.w - toggles_w - w - 2, .y = row.y + 3, .w = w, .h = @max(12, row.h - 6) };
}

/// How much of the name's width the block takes (0 in a tall row: it sits under the toggles).
pub fn nameCut(strip: Rect, row: Rect) f32 {
    if (row.h >= tall_h) return 0;
    const r = rect(strip, row) orelse return 0;
    return r.w + 2;
}

fn db(lin: f32) f32 {
    return if (lin <= 1e-6) -120 else 20 * std.math.log10(lin);
}

/// Once per frame (UI thread): hold, over latch, RMS and GR ballistics.
pub fn update(v: *View, p: *const core.Project) void {
    const s = &v.main_meter;
    const m = v.status.master;
    const pk = @max(m.peak[0], m.peak[1]);
    if (s.stale > 0 and pk != s.stale) s.stale = 0;
    if (s.stale == 0) {
        s.hold = @max(s.hold, pk);
        if (pk > 1) s.over = true;
    }
    for (0..2) |ch| { // ~300 ms of RMS integration at 60 frames/s
        const a: f32 = 0.06;
        s.rms[ch] = @sqrt(a * m.rms[ch] * m.rms[ch] + (1 - a) * s.rms[ch] * s.rms[ch]);
    }
    // gain reduction of the dynamics on Main: the deepest, released at ~20 dB/s
    var gr: f32 = 0;
    s.has_gr = false;
    for (p.tracks.items) |t| if (t.role == .main) for (t.devices.items) |d| switch (d.kind) {
        .compressor, .limiter, .multiband => if (!d.bypass) {
            s.has_gr = true;
            for (v.status.fx_gr) |g| if (g.dev == d.id) {
                for (g.gr) |x| gr = @min(gr, x);
            };
        },
        else => {},
    };
    s.gr = if (gr <= s.gr) gr else @min(gr, s.gr + 0.33); // attack at once, release toward it
}

pub fn reset(v: *View) void {
    v.main_meter.hold = 0;
    v.main_meter.over = false;
    v.main_meter.stale = @max(v.status.master.peak[0], v.status.master.peak[1]);
}

fn meterColor(t: *const tk.Tokens, d: f32) tk.Rgba {
    return if (d > -0.1) t.state_record else if (d > -6) t.state_warn else t.accent;
}

/// Draw the block in `r` (from `rect`) for Main `tid`.
pub fn emit(v: *View, e: *draw.Emitter, r: Rect, tid: Id, clip: Rect) void {
    const t = &v.tok;
    const s = &v.main_meter;
    const m = v.status.master;
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    // peak-hold readout (red after an over)
    var b: [16]u8 = undefined;
    const hd = db(s.hold);
    const txt = if (s.hold <= 1e-6) "-\u{221e}" else std.fmt.bufPrint(&b, "{d:.1}", .{hd}) catch "";
    const vertical = r.h >= 44;
    const text_h: f32 = 13;
    const tr_ = if (vertical) Rect{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = text_h } else Rect{ .x = r.x + 1, .y = r.y + 1, .w = @min(30, r.w * 0.45), .h = r.h - 2 };
    if (s.over) e.rect(tr_, t.state_record, t.radius_sm, clip);
    const tw = e.measure(.micro, txt);
    e.text(.micro, txt, tr_.x + (tr_.w - tw) / 2, tr_.y + tr_.h / 2 + 3.5, if (s.over) vw.inkOn(t, t.state_record) else t.text_primary, tr_.intersect(clip));
    // bars: L, R (and the GR bar when a dynamics device is on Main)
    const gr_w: f32 = if (s.has_gr) 7 else 0;
    const area = if (vertical) Rect{ .x = r.x + 2, .y = r.y + text_h + 3, .w = r.w - 4, .h = r.h - text_h - 5 } else Rect{ .x = tr_.x + tr_.w + 2, .y = r.y + 2, .w = r.w - tr_.w - 5, .h = r.h - 4 };
    const bars_w = if (vertical) area.w - (if (gr_w > 0) gr_w + 3 else 0) else area.w;
    for (0..2) |ch| {
        const pk = db(m.peak[ch]);
        const rm = db(s.rms[ch]);
        const up = std.math.clamp((pk + 60) / 66, 0, 1);
        const ur = std.math.clamp((rm + 60) / 66, 0, 1);
        const fch: f32 = @floatFromInt(ch);
        if (vertical) {
            const bw = (bars_w - 2) / 2;
            const x = area.x + fch * (bw + 2);
            e.rect(.{ .x = x, .y = area.y, .w = bw, .h = area.h }, tk.withAlpha(t.text_dim, 40), 1, clip);
            e.rect(.{ .x = x, .y = area.y + area.h * (1 - up), .w = bw, .h = area.h * up }, tk.withAlpha(meterColor(t, pk), 110), 1, clip);
            e.rect(.{ .x = x, .y = area.y + area.h * (1 - ur), .w = bw, .h = area.h * ur }, meterColor(t, pk), 1, clip);
            // 0 dBFS tick
            e.rect(.{ .x = x, .y = area.y + area.h * (1 - 60.0 / 66.0), .w = bw, .h = 1 }, t.text_dim, 0, clip);
        } else {
            const bh = (area.h - 2) / 2;
            const y = area.y + fch * (bh + 2);
            const w = if (gr_w > 0) area.w * 0.75 else area.w;
            e.rect(.{ .x = area.x, .y = y, .w = w, .h = bh }, tk.withAlpha(t.text_dim, 40), 1, clip);
            e.rect(.{ .x = area.x, .y = y, .w = w * up, .h = bh }, tk.withAlpha(meterColor(t, pk), 110), 1, clip);
            e.rect(.{ .x = area.x, .y = y, .w = w * ur, .h = bh }, meterColor(t, pk), 1, clip);
        }
    }
    if (s.has_gr) { // gain reduction over 24 dB, from the top (vertical) / from the right
        const u = std.math.clamp(-s.gr / 24, 0, 1);
        if (vertical) {
            const g = Rect{ .x = area.x + area.w - gr_w, .y = area.y, .w = gr_w, .h = area.h };
            e.rect(g, tk.withAlpha(t.text_dim, 40), 1, clip);
            e.rect(.{ .x = g.x, .y = g.y, .w = g.w, .h = g.h * u }, t.modulation, 1, clip);
        } else {
            const g = Rect{ .x = area.x + area.w * 0.78, .y = area.y, .w = area.w * 0.22, .h = area.h };
            e.rect(g, tk.withAlpha(t.text_dim, 40), 1, clip);
            e.rect(.{ .x = g.x + g.w * (1 - u), .y = g.y, .w = g.w * u, .h = g.h }, t.modulation, 1, clip);
        }
    }
    v.node(.{ .main_meter = tid }, r, clip);
}

/// The tree node's value: peak / RMS per channel, the hold, the over latch and the GR (dB).
pub fn value(v: *const View, buf: []u8) []const u8 {
    const s = v.main_meter;
    const m = v.status.master;
    var gb: [24]u8 = undefined;
    const gr = if (s.has_gr) std.fmt.bufPrint(&gb, "{d:.2}", .{s.gr}) catch "null" else "null";
    return std.fmt.bufPrint(buf, "{{\"peak_db\":[{d:.2},{d:.2}],\"rms_db\":[{d:.2},{d:.2}],\"hold_db\":{d:.2},\"over\":{},\"gr_db\":{s},\"unit\":\"dBFS\"}}", .{
        db(m.peak[0]), db(m.peak[1]), db(s.rms[0]), db(s.rms[1]), db(s.hold), s.over, gr,
    }) catch "{}";
}

test "width: the block shrinks with the strip, then gives way to the slim meter" {
    try std.testing.expectEqual(block_w, width(200));
    try std.testing.expectEqual(@as(f32, 40), width(110));
    try std.testing.expectEqual(@as(f32, 0), width(90));
}
