//! M5 layout: Ableton-style time zoom (docs/m5/layout.md, D27 per-area zoom, D36 instant).
//!
//! Arrangement (`View.ppq` / `scroll_x`) and piano roll (`View.pr.ppq` / `pr.scroll_x`) zoom the
//! same ways, each on its own state:
//! - ruler drag: press, then drag down = zoom in, up = zoom out, around the pressed time; the
//!   pressed time stays under the pointer, so a horizontal drag scrolls. A press without a drag
//!   on the arrangement ruler locates the playhead (on release).
//! - double-click the ruler: fit the song (arrangement) or the open clip (piano roll).
//! - trackpad pinch (NSEvent magnify) and Cmd/Alt+wheel: around the pointer.
//! - `+`/`=` and `-`: around the selection centre, else the playhead (kept where it is on
//!   screen, centred when off-screen). `Z`: fit the selected clip(s), else the loop.
//! Keys go to the piano roll while the pointer is over it.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const vw = @import("view.zig");
const piano = @import("piano_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Tick = core.Tick;
const tpq = core.time.ticks_per_quarter;

/// Points per quarter note, arrangement: a bar of 4/4 is 1 pt … 6400 pt.
pub const ppq_min: f32 = 0.25;
pub const ppq_max: f32 = 1600;
/// Piano roll (content of one clip: finer).
pub const pr_ppq_min: f32 = 2;
pub const pr_ppq_max: f32 = 3200;
/// Ruler drag: zoom factor per point of vertical travel (exp; 100 pt ≈ ×2.7).
pub const drag_k: f32 = 0.01;
/// `+` / `-` step.
pub const key_step: f32 = 1.5;
/// Pixels of drag before a ruler press counts as a zoom/scroll instead of a click.
pub const click_slop: f32 = 3;

fn q(t: Tick) f64 {
    return @as(f64, @floatFromInt(t)) / @as(f64, @floatFromInt(tpq));
}

// ------------------------------------------------------------------ arrangement

/// Quarter under window x.
pub fn quarterAt(v: *const View, L: Layout, x: f32) f64 {
    return @as(f64, x - L.lanes.x + v.scroll_x) / v.ppq;
}

/// Zoom to `ppq` keeping quarter `at` under window x `x` (as far as scroll ≥ 0 allows).
pub fn setAt(v: *View, L: Layout, at: f64, x: f32, ppq: f32) void {
    v.ppq = std.math.clamp(ppq, ppq_min, ppq_max);
    v.scroll_x = @max(0, @as(f32, @floatCast(at * v.ppq)) - (x - L.lanes.x));
}

/// Multiply the zoom around window x.
pub fn zoomAt(v: *View, L: Layout, x: f32, factor: f32) void {
    setAt(v, L, quarterAt(v, L, x), x, v.ppq * factor);
}

/// Fit [t0, t1) into the lanes with a small margin.
pub fn fit(v: *View, L: Layout, t0: Tick, t1: Tick) void {
    if (t1 <= t0 or L.lanes.w <= 8) return;
    const margin = @min(24, L.lanes.w * 0.04);
    const span = q(t1 - t0);
    var ppq: f64 = (L.lanes.w - 2 * margin) / span;
    if (q(t0) * ppq < margin) ppq = (L.lanes.w - margin) / q(t1); // starts at 0: no left margin
    v.ppq = std.math.clamp(@as(f32, @floatCast(ppq)), ppq_min, ppq_max);
    v.scroll_x = @max(0, @as(f32, @floatCast(q(t0) * v.ppq)) - margin);
}

/// End of the last clip (audio or MIDI), at least 8 bars.
pub fn songEnd(p: *const core.Project) Tick {
    var end: Tick = tpq * @as(Tick, p.beats_per_bar) * 8;
    for (p.tracks.items) |*tr| {
        for (tr.clips.items) |c| end = @max(end, c.start + c.length);
        for (tr.midi_clips.items) |c| end = @max(end, c.start + c.length);
    }
    return end;
}

pub fn fitSong(v: *View, L: Layout, p: *const core.Project) void {
    fit(v, L, 0, songEnd(p));
}

/// Selected clip(s) as a time range: the audio clip, else the selected MIDI clip.
fn selection(v: *const View, p: *const core.Project) ?[2]Tick {
    if (v.sel_clip) |id| if (p.findClip(id)) |loc| {
        const c = p.tracks.items[loc.track].clips.items[loc.clip];
        return .{ c.start, c.start + c.length };
    };
    if (v.pr.sel_clip) |id| if (piano.clipOf(p, id)) |cl| return .{ cl.clip.start, cl.clip.start + cl.clip.length };
    return null;
}

/// `Z`: the time selection (Live), else the selected clip, else the loop region; false =
/// nothing to zoom to. The view before it is kept for `X` (zoom back).
pub fn toSelection(v: *View, L: Layout, p: *const core.Project) bool {
    v.arr.zoom_back = .{ .ppq = v.ppq, .sx = v.scroll_x, .sy = v.scroll_y };
    const ts = @import("arrsel_ui.zig").range(v);
    if (v.arr.on and !v.arr.from_clip and ts.end > ts.start) {
        fit(v, L, ts.start, ts.end);
        return true;
    }
    if (selection(v, p)) |r| {
        fit(v, L, r[0], r[1]);
        return true;
    }
    if (v.status.loop_end > v.status.loop_start) {
        fit(v, L, v.status.loop_start, v.status.loop_end);
        return true;
    }
    return false;
}

/// `+` / `-`: around the selection centre, else the playhead.
pub fn step(v: *View, L: Layout, p: *const core.Project, factor: f32) void {
    const anchor: f64 = if (selection(v, p)) |r| (q(r[0]) + q(r[1])) / 2 else q(v.status.playhead);
    var x = L.lanes.x + @as(f32, @floatCast(anchor * v.ppq)) - v.scroll_x;
    if (x < L.lanes.x or x > L.lanes.x + L.lanes.w) x = L.lanes.x + L.lanes.w / 2; // off-screen: centre it
    setAt(v, L, anchor, x, v.ppq * factor);
}

// ------------------------------------------------------------------ piano roll

pub fn prQuarterAt(v: *const View, P: piano.Parts, x: f32) f64 {
    return @as(f64, x - P.grid.x + v.pr.scroll_x) / v.pr.ppq;
}

pub fn prSetAt(v: *View, P: piano.Parts, at: f64, x: f32, ppq: f32) void {
    v.pr.ppq = std.math.clamp(ppq, pr_ppq_min, pr_ppq_max);
    v.pr.scroll_x = @max(0, @as(f32, @floatCast(at * v.pr.ppq)) - (x - P.grid.x));
}

pub fn prZoomAt(v: *View, P: piano.Parts, x: f32, factor: f32) void {
    prSetAt(v, P, prQuarterAt(v, P, x), x, v.pr.ppq * factor);
}

pub fn prFit(v: *View, P: piano.Parts, t0: Tick, t1: Tick) void {
    if (t1 <= t0 or P.grid.w <= 8) return;
    const margin = @min(16, P.grid.w * 0.04);
    var ppq: f64 = (P.grid.w - 2 * margin) / q(t1 - t0);
    if (q(t0) * ppq < margin) ppq = (P.grid.w - margin) / q(t1);
    v.pr.ppq = std.math.clamp(@as(f32, @floatCast(ppq)), pr_ppq_min, pr_ppq_max);
    v.pr.scroll_x = @max(0, @as(f32, @floatCast(q(t0) * v.pr.ppq)) - margin);
}

/// The open clip's content window (content ticks).
fn prClipRange(v: *const View, p: *const core.Project) ?[2]Tick {
    const cl = piano.clipOf(p, v.pr.clip orelse return null) orelse return null;
    return .{ cl.clip.offset, cl.clip.offset + cl.clip.length };
}

/// Selected notes' span (content ticks).
fn prSelRange(v: *const View, p: *const core.Project) ?[2]Tick {
    if (v.pr.sel.count() == 0) return null;
    const cl = piano.clipOf(p, v.pr.clip orelse return null) orelse return null;
    var lo: Tick = std.math.maxInt(Tick);
    var hi: Tick = 0;
    for (cl.nt.notes.items) |n| if (v.pr.sel.contains(n.id)) {
        lo = @min(lo, n.tick);
        hi = @max(hi, n.tick + n.length);
    };
    return if (hi > lo) .{ lo, hi } else null;
}

pub fn prFitClip(v: *View, P: piano.Parts, p: *const core.Project) void {
    if (prClipRange(v, p)) |r| prFit(v, P, r[0], r[1]);
}

pub fn prToSelection(v: *View, P: piano.Parts, p: *const core.Project) void {
    if (prSelRange(v, p)) |r| return prFit(v, P, r[0], r[1]);
    prFitClip(v, P, p);
}

pub fn prStep(v: *View, P: piano.Parts, p: *const core.Project, factor: f32) void {
    var anchor: f64 = prQuarterAt(v, P, P.grid.x + P.grid.w / 2);
    if (prSelRange(v, p)) |r| {
        anchor = (q(r[0]) + q(r[1])) / 2;
    } else if (piano.clipOf(p, v.pr.clip orelse 0)) |cl| {
        const ph = v.status.playhead;
        if (ph >= cl.clip.start and ph < cl.clip.start + cl.clip.length) anchor = q(ph - cl.clip.start + cl.clip.offset);
    }
    var x = P.grid.x + @as(f32, @floatCast(anchor * v.pr.ppq)) - v.pr.scroll_x;
    if (x < P.grid.x or x > P.grid.x + P.grid.w) x = P.grid.x + P.grid.w / 2;
    prSetAt(v, P, anchor, x, v.pr.ppq * factor);
}

// ------------------------------------------------------------------ input

fn overPiano(v: *const View, L: Layout) bool {
    return v.bottom == .piano and !v.bottom_collapsed and piano.area(L).contains(v.pointer[0], v.pointer[1]);
}

/// `+`/`=`, `-`, `Z` (true = handled). Cmd+Z stays undo.
pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    if (mods.cmd or mods.ctrl) return false;
    const L = v.layout();
    const pr = overPiano(v, L);
    const P = piano.parts(L);
    switch (key) {
        .equal, .minus => {
            const f = if (key == .equal) key_step else 1 / key_step;
            if (pr) prStep(v, P, p, f) else step(v, L, p, f);
            return true;
        },
        .z => {
            if (pr) prToSelection(v, P, p) else _ = toSelection(v, L, p);
            return true;
        },
        else => return false,
    }
}

/// Trackpad pinch: `amount` is NSEvent.magnification (+ = spread = zoom in).
pub fn magnify(v: *View, L: Layout, x: f32, y: f32, amount: f32) void {
    const f = std.math.clamp(1 + amount, 0.5, 2);
    if (v.bottom == .piano and !v.bottom_collapsed and piano.area(L).contains(x, y)) return prZoomAt(v, piano.parts(L), @max(x, piano.parts(L).grid.x), f);
    if (L.arr.contains(x, y) or L.ruler.contains(x, y)) zoomAt(v, L, @max(x, L.lanes.x), f);
}

/// Ruler press (arrangement): double-click fits the song, else a zoom/scroll drag starts.
pub fn rulerDown(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, clicks: u8) void {
    if (clicks >= 2) return fitSong(v, L, p);
    v.drag = .{ .ruler_zoom = .{ .x0 = x, .y0 = y, .at = quarterAt(v, L, x), .ppq0 = v.ppq, .moved = false } };
}

pub fn rulerDrag(v: *View, L: Layout, x: f32, y: f32) void {
    const d = &v.drag.ruler_zoom;
    if (!d.moved and @abs(x - d.x0) + @abs(y - d.y0) < click_slop) return;
    d.moved = true;
    setAt(v, L, d.at, x, d.ppq0 * @exp((y - d.y0) * drag_k));
}

/// Release without a drag = a click: locate (snapped like before).
pub fn rulerUp(v: *View, L: Layout, mods: T.Mods) void {
    const d = v.drag.ruler_zoom;
    if (d.moved) return;
    v.req(.{ .transport = .{ .locate = @max(0, v.snap(v.xToTick(L, d.x0), mods)) } });
}

/// Piano-roll ruler press: double-click fits the clip, else a zoom/scroll drag.
pub fn prRulerDown(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, clicks: u8) void {
    const P = piano.parts(L);
    if (clicks >= 2) return prFitClip(v, P, p);
    v.drag = .{ .pr_ruler_zoom = .{ .x0 = x, .y0 = y, .at = prQuarterAt(v, P, x), .ppq0 = v.pr.ppq, .moved = false } };
}

pub fn prRulerDrag(v: *View, L: Layout, x: f32, y: f32) void {
    const d = &v.drag.pr_ruler_zoom;
    if (!d.moved and @abs(x - d.x0) + @abs(y - d.y0) < click_slop) return;
    d.moved = true;
    prSetAt(v, piano.parts(L), d.at, x, d.ppq0 * @exp((y - d.y0) * drag_k));
}

// ------------------------------------------------------------------ grid

/// Grid step for snapping and lines at this zoom: 1/64 note … beat while zoomed in, then whole bars
/// in powers of two (≥ 16 pt apart) while zoomed out.
pub fn gridTicks(ppq: f32, bpb: u32) Tick {
    if (ppq > 640) return @divTrunc(tpq, 16);
    if (ppq > 160) return @divTrunc(tpq, 8);
    if (ppq > 80) return @divTrunc(tpq, 4);
    if (ppq >= 6) return tpq;
    const bar_w = ppq * @as(f32, @floatFromInt(bpb));
    var m: Tick = 1;
    while (bar_w * @as(f32, @floatFromInt(m)) < 16 and m < 1024) m *= 2;
    return tpq * @as(Tick, bpb) * m;
}

/// Bars between ruler labels (≥ 40 pt apart).
pub fn labelEvery(ppq: f32, bpb: u32) i64 {
    const bar_w = ppq * @as(f32, @floatFromInt(bpb));
    var m: i64 = 1;
    while (bar_w * @as(f32, @floatFromInt(m)) < 40 and m < 4096) m *= 2;
    return m;
}
