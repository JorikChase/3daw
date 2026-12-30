//! Live-style Clip View for audio clips (docs/clip-view.md), clean-room from Live's manual
//! ("Clip View", "Audio Clips, Tempo, and Warping"). It shares the detail area's Clip slot with
//! the piano roll (`View.bottom == .piano`): an audio clip shows here, a MIDI clip in the piano
//! roll. Double-click an audio clip's title strip (or an unwarped body), or "Clip" in the clip
//! bar, to open it; once open, it follows the selected audio clip.
//!
//! Left: Live's clip property boxes, laid out like the device panels (D55 kit, same header,
//! "name · bar · value" rows, hairlines between boxes), each collapsible from its header:
//!   Clip (name, colour, signature, groove, Loop / Start / Loop start / Loop end),
//!   Sample (file, Warp + mode, Seg. BPM, Transpose, Detune, Gain, Rev., Fade, HiQ, Edit),
//!   Envelopes (clip gain envelope drawn over the waveform; transpose shown as its static value),
//!   Launch (session clips only: mode, quantisation, legato, loop).
//! Right: the sample editor with its own zoom and scroll: waveform or spectrogram (a header
//! toggle, remembered per clip), the start / end markers and loop brace, a beat (warped) or
//! seconds (unwarped) ruler holding the warp markers, a transient strip, the clip gain envelope.
//!   * Warp markers: double-click the waveform or ruler (warp on) adds one under the pointer;
//!     drag moves it in musical time (grid snap, ⌘ = free); double-click or Delete removes it.
//!   * Transients ("edit peaks", Live's transient markers): detected ones in grey, inserted ones
//!     in the accent colour. Double-click the strip inserts one (⇧⌘I at the pointer, too), drag
//!     moves one, Delete deletes the selected one, double-click a transient puts a warp marker on
//!     it. The edits are project commands (`add_transient` …) and re-slice Beats mode.
//!   * Clip gain envelope (Envelopes ▸ Clip Gain): click adds a point, drag moves, double-click
//!     removes (the A54 `gain_points`, the same as the arrangement's gain line).
//!   * Right-click: Warp From Here / Warp From Here (Straight) / Insert Warp Marker / Insert or
//!     Delete Transient / Set 1.1.1 Here / Clear Warp Markers.
//! Every edit is the model's command, so it is undoable and syncs like the arrangement's.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const skin = @import("skin.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const P = core.project;
const LK = vw.LK;
const tpq = core.time.ticks_per_quarter;

// ------------------------------------------------------------------ state

pub const Part = enum(u8) {
    open, // clip bar: show this clip in the Clip View
    box, // a box header: collapse / expand (id = box index)
    name,
    color,
    seg_bpm,
    transpose,
    detune,
    tenv, // Beats: Transient Envelope
    reverse,
    fade,
    hiq,
    edit,
    env, // envelope chooser (id = Env)
    env_clear,
    launch, // id: 0 mode, 1 quantisation, 2 legato, 3 loop
    view, // 0 waveform, 1 spectrogram
    zoom, // 0 out, 1 in, 2 fit
    body,
    ruler,
    strip,
    loopbar,
    marker, // warp marker (id)
    trans_user, // inserted transient (mark id)
    trans_det, // detected transient (id = source frame)
    gain_pt, // gain envelope point (id)
    start_m,
    end_m,
    loop_l,
    loop_r,
    loop_body,
};

/// Hit target of the clip view (`Target.cv`).
pub const Hit = struct { part: Part, id: u64 = 0 };

pub const Env = enum(u8) { off, gain, transpose };

/// An editor gesture (`Drag.cv`).
pub const Drag = struct {
    part: Part,
    id: u64 = 0,
    x0: f32,
    y0: f32,
    /// Editor unit (tick or frame) under the press, the dragged value at the press.
    u0: f64 = 0,
    v0: f64 = 0,
    lo: f64 = 0,
    hi: f64 = 0,
    /// Pan: the view's left edge at the press. Transients: the mark's frame now.
    s0: f64 = 0,
    last: i64 = std.math.minInt(i64),
    key: u64 = 0,
    moved: bool = false,
};

pub const Box = enum(u8) { clip, sample, envelopes, launch };
pub const n_boxes = 4;
const box_names = [n_boxes][]const u8{ "Clip", "Sample", "Envelopes", "Launch" };
const box_ids = [n_boxes][]const u8{ "clip", "sample", "envelopes", "launch" };
const box_w = [n_boxes]f32{ 184, 212, 172, 176 };
pub const box_collapsed_w: f32 = 22;

pub const max_remembered = 64;

pub const State = struct {
    /// The audio clip shown (null: the Clip slot shows the piano roll).
    clip: ?Id = null,
    last_sel: ?Id = null,
    last_midi: ?Id = null,
    /// The editor's own view: unit at the left edge, units per point; units are content ticks
    /// while the clip is warped, source frames otherwise. Refit when the clip or mode changes.
    u0: f64 = 0,
    upp: f64 = 1,
    fit_for: ?Id = null,
    fit_warped: bool = false,
    collapsed: [n_boxes]bool = @splat(false),
    env: Env = .off,
    /// Selected transient: an inserted mark (id) or a detected one (frame).
    sel_user: ?Id = null,
    sel_det: ?i64 = null,
    sel_gain: ?Id = null,
    /// Per-clip editor view (waveform / spectrogram), remembered while the app runs.
    spectral: [max_remembered]Id = @splat(0),
    n_spectral: u8 = 0,
    /// The right-click menu's source frame and what was under it.
    menu_frame: i64 = 0,
    menu_hit: Hit = .{ .part = .body },
};

pub fn isSpectral(s: *const State, clip: Id) bool {
    for (s.spectral[0..s.n_spectral]) |x| if (x == clip) return true;
    return false;
}

pub fn setSpectral(s: *State, clip: Id, on: bool) void {
    var i: usize = 0;
    while (i < s.n_spectral) : (i += 1) if (s.spectral[i] == clip) break;
    if (i < s.n_spectral) {
        if (on) return;
        // remove, keep order
        std.mem.copyForwards(Id, s.spectral[i .. s.n_spectral - 1], s.spectral[i + 1 .. s.n_spectral]);
        s.n_spectral -= 1;
        return;
    }
    if (!on) return;
    if (s.n_spectral == max_remembered) { // forget the oldest
        std.mem.copyForwards(Id, s.spectral[0 .. max_remembered - 1], s.spectral[1..max_remembered]);
        s.n_spectral -= 1;
    }
    s.spectral[s.n_spectral] = clip;
    s.n_spectral += 1;
}

// ------------------------------------------------------------------ which clip

/// Follow the selection (start of every frame the detail area draws, and before input): a newly
/// selected audio clip becomes the shown one; a newly selected MIDI clip hands the Clip slot to
/// the piano roll; a clip that went away is dropped.
pub fn sync(v: *View, p: *const core.Project) void {
    const s = &v.cv;
    if (!std.meta.eql(v.sel_clip, s.last_sel)) {
        s.last_sel = v.sel_clip;
        if (v.sel_clip) |id| if (p.findClip(id) != null) show(v, id);
    }
    if (!std.meta.eql(v.pr.sel_clip, s.last_midi)) {
        s.last_midi = v.pr.sel_clip;
        if (v.pr.sel_clip) |id| if (s.clip != null and v.bottom == .piano) {
            s.clip = null;
            vw.piano.open(v, p, id);
        };
    }
    if (s.clip) |id| if (p.findClip(id) == null) {
        s.clip = null;
    };
}

fn show(v: *View, id: Id) void {
    v.cv.clip = id;
    if (v.bottom == .piano) {
        v.pr.clip = null; // one clip in the Clip slot at a time (Live)
        v.pr.sel.clearRetainingCapacity();
    }
}

/// Open audio clip `id` in the Clip View (double-click, the clip bar's "Clip").
pub fn open(v: *View, p: *const core.Project, id: Id) void {
    if (p.findClip(id) == null) return;
    v.sel_clip = id;
    v.cv.last_sel = id;
    v.bottom = .piano;
    show(v, id);
    if (p.findClip(id)) |l| v.sel_track = p.tracks.items[l.track].id;
    if (v.bottom_collapsed) v.toggleBottom();
    const t = @import("areas_view.zig").tree(v);
    if (v.ws.detail != @import("area_tree.zig").nil) t.focus = v.ws.detail;
}

/// The Clip slot shows the audio clip view (not the piano roll).
pub fn shown(v: *const View) bool {
    return v.bottom == .piano and v.cv.clip != null;
}

const ClipRef = struct { ti: usize, tr: *const core.Track, c: *const core.Clip };

fn clipRef(p: *const core.Project, id: Id) ?ClipRef {
    const l = p.findClip(id) orelse return null;
    const tr = &p.tracks.items[l.track];
    return .{ .ti = l.track, .tr = tr, .c = &tr.clips.items[l.clip] };
}

// ------------------------------------------------------------------ geometry

pub const Parts = struct {
    title: Rect,
    boxes: Rect,
    editor: Rect,
    head: Rect,
    loopbar: Rect,
    ruler: Rect,
    strip: Rect,
    body: Rect,
    /// The drawable time span (body without its side gutters).
    track: Rect,
};

pub const head_h: f32 = 22;
pub const loopbar_h: f32 = 12;
pub const ruler_h: f32 = 16;
pub const strip_h: f32 = 12;
const gutter: f32 = 8;

fn showLaunch(p: *const core.Project, c: *const core.Clip) bool {
    return c.lane != P.none and P.session.isScene(p, c.lane);
}

/// The editor keeps at least this much width: a narrow detail area folds boxes (last first).
pub const editor_min_w: f32 = 380;

/// Which boxes are folded: the user's choice, plus (narrow detail area) the rightmost open
/// boxes until the editor has `editor_min_w`.
pub fn folded(v: *const View, panel_w: f32, launch: bool) [n_boxes]bool {
    var m = v.cv.collapsed;
    if (!launch) m[@intFromEnum(Box.launch)] = true;
    var b: usize = n_boxes;
    while (panel_w - boxesW(m, launch) < editor_min_w and b > 0) {
        b -= 1;
        m[b] = true;
    }
    return m;
}

fn boxW(m: [n_boxes]bool, b: usize) f32 {
    return if (m[b]) box_collapsed_w else box_w[b];
}

fn boxesW(m: [n_boxes]bool, launch: bool) f32 {
    var w: f32 = 0;
    for (0..n_boxes) |b| {
        if (b == @intFromEnum(Box.launch) and !launch) continue;
        w += boxW(m, b) + 1;
    }
    return w;
}

pub fn parts(v: *const View, L: Layout, p: *const core.Project) Parts {
    const pn = L.panel;
    const launch = if (v.cv.clip) |id| if (clipRef(p, id)) |r| showLaunch(p, r.c) else false else false;
    const top = pn.y + Layout.panel_title_h;
    const h = @max(0, pn.y + pn.h - top);
    const bw = @min(boxesW(folded(v, pn.w, launch), launch), pn.w);
    const ex = pn.x + bw;
    const ed = Rect{ .x = ex, .y = top, .w = @max(0, pn.x + pn.w - ex), .h = h };
    const head = Rect{ .x = ed.x, .y = ed.y, .w = ed.w, .h = @min(head_h, ed.h) };
    const lb = Rect{ .x = ed.x, .y = head.y + head.h, .w = ed.w, .h = @min(loopbar_h, @max(0, ed.h - head.h)) };
    const ru = Rect{ .x = ed.x, .y = lb.y + lb.h, .w = ed.w, .h = @min(ruler_h, @max(0, ed.y + ed.h - lb.y - lb.h)) };
    const st = Rect{ .x = ed.x, .y = ru.y + ru.h, .w = ed.w, .h = @min(strip_h, @max(0, ed.y + ed.h - ru.y - ru.h)) };
    const by = st.y + st.h;
    const body = Rect{ .x = ed.x, .y = by, .w = ed.w, .h = @max(0, ed.y + ed.h - by - 4) };
    return .{
        .title = .{ .x = pn.x, .y = pn.y, .w = pn.w, .h = Layout.panel_title_h },
        .boxes = .{ .x = pn.x, .y = top, .w = bw, .h = h },
        .editor = ed,
        .head = head,
        .loopbar = lb,
        .ruler = ru,
        .strip = st,
        .body = body,
        .track = .{ .x = ed.x + gutter, .y = by, .w = @max(1, ed.w - 2 * gutter), .h = body.h },
    };
}

// ------------------------------------------------------------------ the clip's time map

/// The editor's mapping for one clip: units are content ticks through the warp markers (warp on,
/// ≥ 2 markers) or source frames.
pub const Map = struct {
    warped: bool,
    ms: []const P.WarpMarker,
    frames: f64,
    sr: f64,

    pub fn uOf(m: Map, frame: f64) f64 {
        return if (m.warped) P.warpTickAt(m.ms, frame) else frame;
    }
    pub fn frameOf(m: Map, u: f64) f64 {
        return if (m.warped) P.warpFrameAt(m.ms, u) else u;
    }
};

var marker_buf: [P.max_warp_markers]P.WarpMarker = undefined;

/// The clip's sorted markers (first 4096, content of its link group) into a static buffer.
fn markersOf(p: *const core.Project, c: *const core.Clip) []const P.WarpMarker {
    const key = P.contentKey(c.link, c.id);
    const hi = P.homeTrack(p, key) orelse return marker_buf[0..0];
    var n: usize = 0;
    for (p.tracks.items[hi].warp_markers.items) |m| {
        if (m.clip != key or n == marker_buf.len) continue;
        var i = n;
        while (i > 0 and marker_buf[i - 1].tick > m.tick) : (i -= 1) marker_buf[i] = marker_buf[i - 1];
        marker_buf[i] = m;
        n += 1;
    }
    return marker_buf[0..n];
}

pub fn mapOf(p: *const core.Project, c: *const core.Clip) Map {
    const ms = markersOf(p, c);
    const m = p.findMedia(c.media);
    return .{
        .warped = c.warp.on and ms.len >= 2,
        .ms = ms,
        .frames = if (m) |mm| @floatFromInt(mm.frames) else 0,
        .sr = if (m) |mm| mm.sample_rate else p.sample_rate,
    };
}

fn xOf(v: *const View, tr: Rect, u: f64) f32 {
    return tr.x + @as(f32, @floatCast((u - v.cv.u0) / v.cv.upp));
}
fn uAt(v: *const View, tr: Rect, x: f32) f64 {
    return v.cv.u0 + @as(f64, x - tr.x) * v.cv.upp;
}

/// Fit the whole sample into the editor (first show of a clip, mode change, "Fit").
fn fit(v: *View, m: Map, tr: Rect) void {
    const a = m.uOf(0);
    const b = m.uOf(@max(1, m.frames));
    const span = @max(1e-6, b - a);
    v.cv.upp = span * 1.02 / @max(1, tr.w);
    v.cv.u0 = a - span * 0.01;
}

fn clampView(v: *View, m: Map, tr: Rect) void {
    const a = m.uOf(0);
    const b = m.uOf(@max(1, m.frames));
    const span = @max(1e-6, b - a);
    v.cv.upp = std.math.clamp(v.cv.upp, span / (@max(1, tr.w) * 4000), span * 4 / @max(1, tr.w));
    const w = v.cv.upp * tr.w;
    v.cv.u0 = std.math.clamp(v.cv.u0, a - w * 0.9, b - w * 0.1);
}

/// Zoom around editor unit `at` by `k` (< 1 = in).
fn zoomAround(v: *View, m: Map, tr: Rect, at: f64, k: f64) void {
    const x = (at - v.cv.u0) / v.cv.upp;
    v.cv.upp *= k;
    v.cv.u0 = at - x * v.cv.upp;
    clampView(v, m, tr);
}

// ------------------------------------------------------------------ transients

pub const Trans = struct { frame: f64, user: ?Id };
var trans_buf: [2048]Trans = undefined;
var det_buf: [2048]f64 = undefined;

/// Detected transients (provider; none known in tests / the web build) minus the deleted ones,
/// plus the inserted ones, sorted by frame. Inserted marks keep their ids (drag, delete).
pub fn transients(v: *const View, p: *const core.Project, c: *const core.Clip) []const Trans {
    var det: []const f64 = &.{};
    if (v.onsets) |op| if (op.get(op.ctx, c.media)) |d| {
        det = d;
    };
    const key = P.contentKey(c.link, c.id);
    var n: usize = 0;
    const hi = P.homeTrack(p, key);
    const marks: []const P.Transient = if (hi) |h| p.tracks.items[h].transients.items else &.{};
    for (det, 0..) |f, i| {
        if (i == 0 and f == 0) continue; // the sample's first frame is not a transient to edit
        if (n == trans_buf.len) break;
        var hidden = false;
        for (marks) |mk| if (mk.clip == key and !mk.on and @abs(@as(f64, @floatFromInt(mk.frame)) - f) <= P.transient_snap) {
            hidden = true;
            break;
        };
        if (!hidden) {
            trans_buf[n] = .{ .frame = f, .user = null };
            n += 1;
        }
    }
    for (marks) |mk| {
        if (mk.clip != key or !mk.on or n == trans_buf.len) continue;
        const f: f64 = @floatFromInt(mk.frame);
        var i = n;
        while (i > 0 and trans_buf[i - 1].frame > f) : (i -= 1) trans_buf[i] = trans_buf[i - 1];
        trans_buf[i] = .{ .frame = f, .user = mk.id };
        n += 1;
    }
    std.mem.sort(Trans, trans_buf[0..n], {}, struct {
        fn lt(_: void, a: Trans, b: Trans) bool {
            return a.frame < b.frame;
        }
    }.lt);
    return trans_buf[0..n];
}

// ------------------------------------------------------------------ helpers

/// D193: the shown clip's segment tempo (null: Warp is off).
pub fn segmentBpm(v: *const View, p: *const core.Project) ?f64 {
    const X = ctxOf(@constCast(v), p) orelse return null;
    return segBpm(p, X.m);
}

/// Live: the segment's tempo; the markers' beat positions scale around the first.
pub fn setSegmentBpm(v: *View, p: *const core.Project, bpm: f64, key: u64) void {
    const X = ctxOf(v, p) orelse return;
    const m = X.m;
    const old = segBpm(p, m) orelse return;
    const a = m.ms[0];
    for (m.ms[1..]) |mk| {
        const nt: Tick = a.tick + @as(Tick, @intFromFloat(@round(@as(f64, @floatFromInt(mk.tick - a.tick)) * bpm / old)));
        v.edit(.{ .move_warp_marker = .{ .marker = mk.id, .frame = mk.frame, .tick = @max(a.tick + 1, nt) } }, key);
    }
}

fn segBpm(p: *const core.Project, m: Map) ?f64 {
    if (!m.warped) return null;
    const a = m.ms[0];
    const b = m.ms[m.ms.len - 1];
    const df: f64 = @floatFromInt(b.frame - a.frame);
    const dt: f64 = @floatFromInt(b.tick - a.tick);
    if (df <= 0 or dt <= 0) return null;
    // the sample's own tempo: beats it spans per minute of its own time
    _ = p;
    return dt / @as(f64, @floatFromInt(tpq)) / (df / m.sr) * 60;
}

fn fileName(p: *const core.Project, c: *const core.Clip) []const u8 {
    const m = p.findMedia(c.media) orelse return "(missing)";
    return std.fs.path.basename(m.path.slice());
}

fn reversed(p: *const core.Project, c: *const core.Clip) bool {
    const m = p.findMedia(c.media) orelse return false;
    return std.mem.endsWith(u8, std.fs.path.stem(m.path.slice()), "-R");
}

fn hit(part: Part, id: u64) vw.Target {
    return .{ .cv = .{ .part = part, .id = id } };
}

/// Clip span in source frames from the start marker (through the warp map when warped).
fn spanFrames(p: *const core.Project, c: *const core.Clip, m: Map) f64 {
    const off: f64 = @floatFromInt(c.offset);
    if (m.warped) return m.frameOf(m.uOf(off) + @as(f64, @floatFromInt(c.length))) - off;
    return core.time.tickToSample(c.length, p.tempo_bpm, m.sr);
}

// ------------------------------------------------------------------ emit

pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    const k = &v.lk;
    const id = v.cv.clip orelse return;
    const cr = clipRef(p, id) orelse return;
    const c = cr.c;
    const G = parts(v, L, p);
    e.rect(.{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 }, t.line_divider, 0, .{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 });
    e.rect(L.panel, t.surface_panel, 0, L.panel);
    v.node(.piano_area, L.panel, L.panel);
    const m = mapOf(p, c);
    if (v.cv.fit_for == null or v.cv.fit_for.? != id or v.cv.fit_warped != m.warped) {
        fit(v, m, G.track);
        v.cv.fit_for = id;
        v.cv.fit_warped = m.warped;
    }
    clampView(v, m, G.track);

    _ = k.begin(L.panel, L.panel);
    {
        k.box(.{ .id = "clip_view", .role = "panel", .name = "Clip View", .value = k.fmt("{{\"clip\":\"arrangement.clip.{d}\",\"warped\":{},\"spectral\":{},\"envelope\":\"{s}\"}}", .{ id, m.warped, isSpectral(&v.cv, id), @tagName(v.cv.env) }), .dir = .column, .w = .fixed, .wv = L.panel.w, .h = .grow, .clip = true });
        defer k.end();
        titleRow(v, cr);
        if (!v.bottom_collapsed) {
            k.box(.{ .w = .grow, .h = .grow, .clip = true });
            defer k.end();
            boxesRow(v, p, cr, m, G);
            editorHead(v, c, m, G);
        }
    }
    k.finish();
    k.emit(e, v.kitSink());
    if (v.bottom_collapsed) return;
    // hairlines between the boxes and before the editor (like the device rack)
    var x = G.boxes.x;
    const fm = folded(v, L.panel.w, showLaunch(p, c));
    for (0..n_boxes) |b| {
        if (b == @intFromEnum(Box.launch) and !showLaunch(p, c)) continue;
        x += boxW(fm, b);
        e.rect(.{ .x = x, .y = G.boxes.y, .w = 1, .h = G.boxes.h }, t.line_divider, 0, L.panel);
        x += 1;
    }
    if (skin.framed(t)) skin.frame(e, t, G.editor.inset(1), .device, .{ .color = t.accent, .fill = false }, L.panel);
    if (G.body.h >= 8 and G.track.w > 8) editorBody(v, e, p, cr, m, G);
}

fn titleRow(v: *View, cr: ClipRef) void {
    const t = &v.tok;
    const k = &v.lk;
    const c = cr.c;
    k.box(.{ .id = "clip_view.title", .role = "toolbar", .name = "Clip View", .w = .grow, .h = .fixed, .hv = Layout.panel_title_h, .bg = t.area_header, .pad = .{ .l = 8, .r = 12 }, .gap = 4, .cross = .center, .clip = true });
    defer k.end();
    chip(v, "area.editor.devices", .{ .area_editor = .devices }, "Devices", "Devices", false, 54);
    chip(v, "area.editor.clip", hit(.open, c.id), "Clip", "Clip", true, 40);
    k.leaf(.{ .w = .fixed, .wv = 10 });
    k.leaf(.{ .w = .fixed, .wv = 10, .h = .fixed, .hv = 10, .bg = skin.trackColor(t, c.color), .radius = 2 });
    k.text(if (c.name.len > 0) c.name.slice() else "Audio clip", .{ .face = .xs_medium, .color = t.text_primary });
    k.leaf(.{ .w = .fixed, .wv = 6 });
    k.text(cr.tr.name.slice(), .{ .face = .sm, .color = t.text_dim });
    k.leaf(.{ .w = .grow });
}

fn chip(v: *View, id: []const u8, tag: vw.Target, name: []const u8, label: []const u8, on: bool, w: f32) void {
    const t = &v.tok;
    const k = &v.lk;
    wg.button(k, t, LK.Opts{ .id = id, .tag = tag, .role = "tab", .name = name, .states = k.fmt(",\"selected\":{}", .{on}), .actions = "[\"click\"]", .w = .fixed, .wv = w, .h = .fixed, .hv = 16 }, label, on, t.accent);
}

// ---- the property boxes

const name_w: f32 = 62;
const bar_w: f32 = 58;
const row_h: f32 = 18;

fn boxesRow(v: *View, p: *const core.Project, cr: ClipRef, m: Map, G: Parts) void {
    const k = &v.lk;
    const fm = folded(v, v.layout().panel.w, showLaunch(p, cr.c));
    for (0..n_boxes) |b| {
        if (b == @intFromEnum(Box.launch) and !showLaunch(p, cr.c)) continue;
        const w = boxW(fm, b);
        const bid = k.fmt("clip_view.box.{s}", .{box_ids[b]});
        const col = fm[b];
        var o: LK.Opts = .{ .id = bid, .role = "group", .name = box_names[b], .states = k.fmt(",\"collapsed\":{}", .{col}), .dir = .column, .w = .fixed, .wv = w, .h = .fixed, .hv = G.boxes.h, .clip = true, .pad = .{ .l = if (col) 4 else 12, .r = if (col) 4 else 10, .t = 8 }, .gap = 6 };
        if (skin.framed(&v.tok)) {
            o.bg = v.tok.look.device_body;
            const ds = v.tok.look.shapeOf(.device);
            if (ds.corner[0] == .round) o.radius = ds.size[0];
        }
        k.box(o);
        defer k.end();
        boxHeader(v, b, bid, col);
        if (col) continue;
        rows_left = @intFromFloat(@floor((G.boxes.h - 8 - 18 - 4) / (row_h + 6)));
        switch (@as(Box, @enumFromInt(b))) {
            .clip => clipBox(v, p, cr, bid),
            .sample => sampleBox(v, p, cr, m, bid),
            .envelopes => envBox(v, p, cr, bid),
            .launch => launchBox(v, cr, bid),
        }
    }
    // the gutter the boxes leave before the editor (the boxes row is a flex row)
    k.leaf(.{ .w = .fixed, .wv = 1 });
}

fn boxHeader(v: *View, b: usize, bid: []const u8, col: bool) void {
    const t = &v.tok;
    const k = &v.lk;
    k.box(.{ .id = k.fmt("{s}.header", .{bid}), .tag = hit(.box, b), .role = "button", .name = k.fmt("{s} (show / hide)", .{box_names[b]}), .states = k.fmt(",\"expanded\":{}", .{!col}), .actions = "[\"click\"]", .w = .grow, .h = .fixed, .hv = 18, .gap = 4, .cross = .center, .clip = true });
    defer k.end();
    k.text(if (col) "▸" else "▾", .{ .face = .micro, .color = t.text_dim });
    // Console: the module tab look comes from the theme frame; the text stays (layout unchanged)
    k.text(if (col) box_names[b][0..1] else box_names[b], .{ .face = .sm, .color = t.text_primary });
}

/// Rows the current box still has room for (a short detail area drops the last rows rather
/// than spill them out of the window).
var rows_left: i32 = 0;

fn take() bool {
    if (rows_left <= 0) return false;
    rows_left -= 1;
    return true;
}

/// One "name · control · value" row (the FX device grid's row).
fn rowBegin(v: *View, label: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 4, .cross = .center });
    k.box(.{ .w = .fixed, .wv = name_w, .h = .fixed, .hv = row_h - 3, .clip = true, .cross = .center });
    k.text(label, .{ .face = .micro, .color = t.text_secondary });
    k.end();
}
fn rowEnd(v: *View) void {
    v.lk.end();
}

fn valueBar(v: *View, id: []const u8, tag: vw.Target, name: []const u8, u: f32, cur: f64, lo: f64, hi: f64, unit: []const u8, disp: []const u8, enabled: bool) void {
    const t = &v.tok;
    const k = &v.lk;
    k.leaf(.{
        .id = id,
        .tag = if (enabled) tag else null,
        .role = "slider",
        .name = name,
        .states = if (enabled) "" else ",\"enabled\":false",
        .value = k.fmt("{{\"current\":{d:.3},\"min\":{d},\"max\":{d},\"unit\":\"{s}\",\"display\":\"{s}\"}}", .{ cur, lo, hi, unit, disp }),
        .actions = "[\"drag\",\"double_click\"]",
        .w = .fixed,
        .wv = bar_w,
        .h = .fixed,
        .hv = row_h - 6,
        .custom = wg.drawBar,
        .custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = std.math.clamp(u, 0, 1), .color = if (enabled) null else t.text_dim }),
    });
    k.textOpts(disp, .{ .face = .micro, .color = if (enabled) t.text_dim else tk.withAlpha(t.text_dim, 120) }, .{ .value_of = tag });
}

fn button(v: *View, id: []const u8, tag: ?vw.Target, name: []const u8, label: []const u8, on: bool, w: f32, role: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    wg.button(k, t, LK.Opts{ .id = id, .tag = tag, .role = role, .name = name, .states = k.fmt(",\"checked\":{},\"enabled\":{}", .{ on, tag != null }), .actions = if (tag != null) "[\"click\"]" else "[]", .w = .fixed, .wv = w, .h = .fixed, .hv = 16 }, label, on, t.accent);
}

fn clipBox(v: *View, p: *const core.Project, cr: ClipRef, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const c = cr.c;
    { // name: click renames (Enter commits, Esc cancels)
        if (!take()) return;
        rowBegin(v, "Name");
        defer rowEnd(v);
        const renaming = if (v.arr.rename) |r| r.what == .clip and r.id == c.id else false;
        const shown_name = if (renaming) k.fmt("{s}|", .{v.arr.rename.?.buf[0..v.arr.rename.?.len]}) else if (c.name.len > 0) c.name.slice() else "Audio clip";
        k.box(.{ .id = k.fmt("{s}.name", .{bid}), .tag = hit(.name, c.id), .role = "textfield", .name = "Clip name", .value = k.fmt("{{\"current\":\"{s}\",\"editing\":{}}}", .{ c.name.slice(), renaming }), .actions = "[\"click\",\"type\"]", .w = .grow, .h = .fixed, .hv = row_h - 4, .bg = if (renaming) tk.withAlpha(t.accent, 60) else t.surface_inset, .radius = t.radius_sm, .pad = .{ .l = 4 }, .cross = .center, .clip = true });
        k.text(shown_name, .{ .face = .micro, .color = t.text_primary });
        k.end();
    }
    { // colour swatch: the clip colour menu
        if (!take()) return;
        rowBegin(v, "Colour");
        defer rowEnd(v);
        k.leaf(.{ .id = k.fmt("{s}.color", .{bid}), .tag = hit(.color, c.id), .role = "button", .name = "Clip colour", .value = k.fmt("\"#{x:0>6}\"", .{c.color & 0xffffff}), .actions = "[\"click\"]", .w = .fixed, .wv = bar_w, .h = .fixed, .hv = row_h - 6, .bg = skin.trackColor(t, c.color), .radius = t.radius_sm });
    }
    { // signature and groove: the project's (no per-clip signature or groove yet)
        if (!take()) return;
        rowBegin(v, "Signature");
        k.text(k.fmt("{d} / 4", .{p.beats_per_bar}), .{ .face = .micro, .color = t.text_dim });
        rowEnd(v);
        if (!take()) return;
        rowBegin(v, "Groove");
        k.text("None", .{ .face = .micro, .color = t.text_dim });
        rowEnd(v);
    }
    // Live's Loop switch, Start (position), Loop start / end: the clip bar's controls
    const lv = loopInfo(p, c);
    {
        if (!take()) return;
        rowBegin(v, "Loop");
        defer rowEnd(v);
        button(v, "clip_view.loop", .{ .clip_loop = c.id }, "Loop", "LOOP", c.loop.on, 40, "toggle");
    }
    const names = [_][]const u8{ "Start", "Loop start", "Loop end" };
    const vals = [_]i64{ @intCast(c.offset), c.loop.start, c.loop.end };
    const ids = [_][]const u8{ "position", "loop_start", "loop_end" };
    for (names, vals, ids, 0..) |nm, val, idn, w| {
        if (w > 0 and !c.loop.on) break;
        if (!take()) return;
        rowBegin(v, nm);
        defer rowEnd(v);
        button(v, k.fmt("clip_view.{s}_down", .{idn}), .{ .clip_loop_step = .{ .clip = c.id, .what = @intCast(w), .delta = -1 } }, k.fmt("{s} earlier", .{nm}), "-", false, 14, "button");
        k.box(.{ .w = .fixed, .wv = 40, .main = .center, .cross = .center });
        k.textOpts(k.fmt("{d:.2}", .{@as(f64, @floatFromInt(val)) / @as(f64, @floatFromInt(lv.beat)) + 1}), .{ .face = .xs_medium, .color = t.text_primary }, .{ .value_of = .{ .clip_loop_step = .{ .clip = c.id, .what = @intCast(w), .delta = 0 } } });
        k.end();
        button(v, k.fmt("clip_view.{s}_up", .{idn}), .{ .clip_loop_step = .{ .clip = c.id, .what = @intCast(w), .delta = 1 } }, k.fmt("{s} later", .{nm}), "+", false, 14, "button");
    }
    {
        if (!take()) return;
        rowBegin(v, "Length");
        defer rowEnd(v);
        const beats = @as(f64, @floatFromInt(c.length)) / @as(f64, @floatFromInt(tpq));
        k.text(k.fmt("{d:.2} beats", .{beats}), .{ .face = .micro, .color = t.text_dim });
    }
}

const LoopInfo = struct { beat: i64 };

fn loopInfo(p: *const core.Project, c: *const core.Clip) LoopInfo {
    const sr = if (p.findMedia(c.media)) |m| m.sample_rate else p.sample_rate;
    return .{ .beat = @max(1, @as(i64, @intFromFloat(@round(sr * 60 / p.tempo_bpm)))) };
}

const mode_labels = [_][]const u8{ "Beats", "Tones", "Texture", "Re-Pitch", "Complex", "Complex Pro", "Complex Pro HQ" };

fn sampleBox(v: *View, p: *const core.Project, cr: ClipRef, m: Map, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const c = cr.c;
    const w = c.warp;
    {
        if (!take()) return;
        rowBegin(v, "File");
        defer rowEnd(v);
        k.box(.{ .id = k.fmt("{s}.file", .{bid}), .role = "label", .name = "Sample file", .value = k.fmt("\"{s}\"", .{fileName(p, c)}), .w = .grow, .h = .fixed, .hv = row_h - 3, .clip = true, .cross = .center });
        k.text(fileName(p, c), .{ .face = .micro, .color = t.text_primary });
        k.end();
    }
    {
        if (!take()) return;
        rowBegin(v, "Rate");
        defer rowEnd(v);
        k.text(k.fmt("{d:.1} kHz · {d:.2} s", .{ m.sr / 1000, m.frames / @max(1, m.sr) }), .{ .face = .micro, .color = t.text_dim });
    }
    { // Warp switch + mode (the clip bar's ids, so MCP scripts work in either view)
        if (!take()) return;
        rowBegin(v, "Warp");
        defer rowEnd(v);
        const clip_v = k.fmt("{{\"clip\":\"arrangement.clip.{d}\"}}", .{c.id});
        wg.button(k, t, LK.Opts{ .id = "clip_bar.warp", .tag = .{ .clip_warp = c.id }, .role = "toggle", .name = "Warp", .value = clip_v, .states = k.fmt(",\"checked\":{}", .{w.on}), .actions = "[\"click\"]", .w = .fixed, .wv = 40, .h = .fixed, .hv = 16 }, "WARP", w.on, t.accent);
        wg.button(k, t, LK.Opts{ .id = "clip_bar.mode", .tag = .{ .clip_warp_mode = c.id }, .role = "button", .name = "Warp mode", .value = k.fmt("\"{s}\"", .{@tagName(w.mode)}), .actions = "[\"click\"]", .w = .grow, .h = .fixed, .hv = 16 }, mode_labels[@intFromEnum(w.mode)], false, t.accent);
    }
    if (w.mode == .beats) { // Live's Beats controls (the clip bar's ids)
        const dv = @import("devices_ui.zig");
        if (!take()) return;
        rowBegin(v, "Preserve");
        wg.button(k, t, LK.Opts{ .id = "clip_bar.preserve", .tag = .{ .clip_beats = .{ .clip = c.id, .what = 0 } }, .role = "button", .name = "Preserve", .value = k.fmt("\"{s}\"", .{@tagName(w.preserve)}), .actions = "[\"click\"]", .w = .grow, .h = .fixed, .hv = 16 }, dv.preserve_labels[@intFromEnum(w.preserve)], false, t.accent);
        rowEnd(v);
        if (!take()) return;
        rowBegin(v, "Trans. loop");
        wg.button(k, t, LK.Opts{ .id = "clip_bar.tloop", .tag = .{ .clip_beats = .{ .clip = c.id, .what = 1 } }, .role = "button", .name = "Transient Loop Mode", .value = k.fmt("\"{s}\"", .{@tagName(w.transient_loop)}), .actions = "[\"click\"]", .w = .grow, .h = .fixed, .hv = 16 }, dv.tloop_labels[@intFromEnum(w.transient_loop)], false, t.accent);
        rowEnd(v);
        if (!take()) return;
        rowBegin(v, "Trans. env");
        valueBar(v, k.fmt("{s}.tenv", .{bid}), hit(.tenv, c.id), "Transient Envelope", w.transient_env / 100, w.transient_env, 0, 100, "", k.fmt("{d:.0}", .{w.transient_env}), true);
        rowEnd(v);
    }
    {
        if (!take()) return;
        rowBegin(v, "Seg. BPM");
        defer rowEnd(v);
        if (segBpm(p, m)) |bpm| {
            valueBar(v, k.fmt("{s}.seg_bpm", .{bid}), hit(.seg_bpm, c.id), "Segment BPM", @floatCast((bpm - 20) / 980), bpm, 20, 999, "bpm", k.fmt("{d:.2}", .{bpm}), true);
        } else valueBar(v, k.fmt("{s}.seg_bpm", .{bid}), hit(.seg_bpm, c.id), "Segment BPM (warp off)", 0, 0, 20, 999, "bpm", "—", false);
    }
    {
        if (!take()) return;
        rowBegin(v, "Transpose");
        defer rowEnd(v);
        valueBar(v, k.fmt("{s}.transpose", .{bid}), hit(.transpose, c.id), "Transpose", (@as(f32, @floatFromInt(w.transpose)) + 48) / 96, @floatFromInt(w.transpose), -48, 48, "st", k.fmt("{d} st", .{w.transpose}), true);
    }
    {
        if (!take()) return;
        rowBegin(v, "Detune");
        defer rowEnd(v);
        valueBar(v, k.fmt("{s}.detune", .{bid}), hit(.detune, c.id), "Detune", (w.detune + 50) / 100, w.detune, -50, 50, "ct", k.fmt("{d:.0} ct", .{w.detune}), true);
    }
    { // clip gain: the clip bar's slider and steps (same ids and gestures)
        if (!take()) return;
        rowBegin(v, "Gain");
        defer rowEnd(v);
        const live = @import("live_hdr_ui.zig");
        var lb: [32]u8 = undefined;
        const label = k.fmt("{s}", .{live.gainLabel(c.gain_db, &lb)});
        const u = (c.gain_db - live.gain_min) / (live.gain_max - live.gain_min);
        const typing = vw.values.isEditing(v, .{ .clip_gain_bar = c.id });
        wg.button(k, t, LK.Opts{ .id = "clip_bar.gain_down", .tag = .{ .clip_gain_step = .{ .clip = c.id, .delta = -1 } }, .role = "button", .name = "Clip gain down", .actions = "[\"click\"]", .w = .fixed, .wv = 14, .h = .fixed, .hv = 16 }, "-", false, t.accent);
        wg.sliderLeaf(k, LK.Opts{ .id = "clip_bar.gain", .tag = .{ .clip_gain_bar = c.id }, .role = "slider", .name = "Clip gain", .value = k.fmt("{{\"current\":{d:.2},\"min\":{d},\"max\":{d},\"unit\":\"dB\",\"editing\":{}}}", .{ c.gain_db, live.gain_min, live.gain_max, typing }), .actions = "[\"drag\",\"click\",\"double_click\",\"type\"]", .w = .grow, .h = .fixed, .hv = 16 }, t, u, label, if (typing) tk.withAlpha(t.accent, 70) else tk.withAlpha(t.text_dim, 200));
        wg.button(k, t, LK.Opts{ .id = "clip_bar.gain_up", .tag = .{ .clip_gain_step = .{ .clip = c.id, .delta = 1 } }, .role = "button", .name = "Clip gain up", .value = k.fmt("{{\"gain_db\":{d:.2}}}", .{c.gain_db}), .actions = "[\"click\"]", .w = .fixed, .wv = 14, .h = .fixed, .hv = 16 }, "+", false, t.accent);
    }
    { // Rev. / Fade / HiQ / Edit, two per row like Live's switches
        if (!take()) return;
        k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 4, .cross = .center });
        button(v, k.fmt("{s}.reverse", .{bid}), hit(.reverse, c.id), "Reverse", "Rev.", reversed(p, c), 42, "toggle");
        button(v, k.fmt("{s}.fade", .{bid}), hit(.fade, c.id), "Fade (declick)", "Fade", c.fade_in > 0 or c.fade_out > 0, 42, "toggle");
        // high-quality interpolation is always on in our engine: shown, not switchable
        button(v, k.fmt("{s}.hiq", .{bid}), null, "HiQ (always on)", "HiQ", true, 36, "toggle");
        // no external sample editor is configured yet (Live: Preferences ▸ Edit button)
        button(v, k.fmt("{s}.edit", .{bid}), null, "Edit in an external editor (not set)", "Edit", false, 36, "button");
        k.end();
    }
}

fn envBox(v: *View, p: *const core.Project, cr: ClipRef, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const c = cr.c;
    const key = P.contentKey(c.link, c.id);
    var npts: usize = 0;
    if (P.homeTrack(p, key)) |h| for (p.tracks.items[h].gain_points.items) |g| {
        npts += @intFromBool(g.clip == key);
    };
    const opts = [_]struct { e: Env, label: []const u8, name: []const u8 }{
        .{ .e = .off, .label = "None", .name = "No envelope" },
        .{ .e = .gain, .label = "Clip Gain", .name = "Clip gain envelope" },
        .{ .e = .transpose, .label = "Transpose", .name = "Transpose (static)" },
    };
    for (opts) |o| {
        if (!take()) return;
        k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center });
        defer k.end();
        wg.button(k, t, LK.Opts{ .id = k.fmt("{s}.{s}", .{ bid, @tagName(o.e) }), .tag = hit(.env, @intFromEnum(o.e)), .role = "radio", .name = o.name, .states = k.fmt(",\"checked\":{}", .{v.cv.env == o.e}), .actions = "[\"click\"]", .w = .grow, .h = .fixed, .hv = 16 }, o.label, v.cv.env == o.e, t.accent);
    }
    switch (v.cv.env) {
        .gain => {
            if (!take()) return;
            rowBegin(v, "Points");
            k.text(k.fmt("{d}", .{npts}), .{ .face = .micro, .color = t.text_primary });
            k.leaf(.{ .w = .grow });
            button(v, k.fmt("{s}.clear", .{bid}), if (npts > 0) hit(.env_clear, c.id) else null, "Clear the gain envelope", "Clear", false, 40, "button");
            rowEnd(v);
            if (!take()) return;
            k.text("Click the waveform: a point", .{ .face = .micro, .color = t.text_dim });
            if (!take()) return;
            k.text("Double-click a point: remove", .{ .face = .micro, .color = t.text_dim });
        },
        .transpose => {
            if (!take()) return;
            rowBegin(v, "Static");
            k.text(k.fmt("{d} st {d:.0} ct", .{ c.warp.transpose, c.warp.detune }), .{ .face = .micro, .color = t.text_primary });
            rowEnd(v);
            if (!take()) return;
            k.text("Set it in Sample ▸ Transpose", .{ .face = .micro, .color = t.text_dim });
        },
        .off => if (take()) k.text("Pick an envelope to draw", .{ .face = .micro, .color = t.text_dim }),
    }
}

const launch_modes = [_][]const u8{ "Trigger", "Gate", "Toggle", "Repeat" };
const quant_labels = [_][]const u8{ "Global", "None", "8 Bars", "4 Bars", "2 Bars", "1 Bar", "1/2", "1/4", "1/8", "1/16", "1/32" };

fn launchBox(v: *View, cr: ClipRef, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const c = cr.c;
    const l = c.launch;
    const rows = [_]struct { label: []const u8, val: []const u8, on: bool }{
        .{ .label = "Mode", .val = launch_modes[@intFromEnum(l.mode)], .on = false },
        .{ .label = "Quantize", .val = quant_labels[@intFromEnum(l.quant)], .on = false },
        .{ .label = "Legato", .val = if (l.legato) "On" else "Off", .on = l.legato },
        .{ .label = "Loop", .val = if (l.loop) "On" else "Off", .on = l.loop },
    };
    for (rows, 0..) |r, i| {
        if (!take()) return;
        rowBegin(v, r.label);
        defer rowEnd(v);
        wg.button(k, t, LK.Opts{ .id = k.fmt("{s}.{d}", .{ bid, i }), .tag = hit(.launch, i), .role = "button", .name = r.label, .value = k.fmt("\"{s}\"", .{r.val}), .actions = "[\"click\"]", .w = .grow, .h = .fixed, .hv = 16 }, r.val, r.on, t.accent);
    }
}

// ---- the sample editor

fn editorHead(v: *View, c: *const core.Clip, m: Map, G: Parts) void {
    const t = &v.tok;
    const k = &v.lk;
    k.box(.{ .id = "clip_view.editor", .role = "editor", .name = "Sample editor", .value = k.fmt("{{\"u0\":{d:.3},\"units_per_pt\":{d:.5},\"units\":\"{s}\"}}", .{ v.cv.u0, v.cv.upp, if (m.warped) "ticks" else "frames" }), .actions = "[\"double_click\",\"drag\",\"scroll\",\"right_click\"]", .dir = .column, .w = .fixed, .wv = G.editor.w, .h = .grow, .clip = true });
    defer k.end();
    k.box(.{ .id = "clip_view.head", .role = "toolbar", .name = "Sample editor", .w = .grow, .h = .fixed, .hv = head_h, .pad = .{ .l = 8, .r = 8 }, .gap = 4, .cross = .center, .clip = true });
    defer k.end();
    const spec = isSpectral(&v.cv, c.id);
    wg.button(k, t, LK.Opts{ .id = "clip_view.view.wave", .tag = hit(.view, 0), .role = "radio", .name = "Waveform", .states = k.fmt(",\"checked\":{}", .{!spec}), .actions = "[\"click\"]", .w = .fixed, .wv = 64, .h = .fixed, .hv = 16 }, "Waveform", !spec, t.accent);
    wg.button(k, t, LK.Opts{ .id = "clip_view.view.spectral", .tag = hit(.view, 1), .role = "radio", .name = "Spectrogram", .states = k.fmt(",\"checked\":{}", .{spec}), .actions = "[\"click\"]", .w = .fixed, .wv = 72, .h = .fixed, .hv = 16 }, "Spectrogram", spec, t.accent);
    k.leaf(.{ .w = .fixed, .wv = 10 });
    wg.button(k, t, LK.Opts{ .id = "clip_view.zoom_out", .tag = hit(.zoom, 0), .role = "button", .name = "Zoom out", .actions = "[\"click\"]", .w = .fixed, .wv = 18, .h = .fixed, .hv = 16 }, "-", false, t.accent);
    wg.button(k, t, LK.Opts{ .id = "clip_view.zoom_in", .tag = hit(.zoom, 1), .role = "button", .name = "Zoom in", .actions = "[\"click\"]", .w = .fixed, .wv = 18, .h = .fixed, .hv = 16 }, "+", false, t.accent);
    wg.button(k, t, LK.Opts{ .id = "clip_view.zoom_fit", .tag = hit(.zoom, 2), .role = "button", .name = "Zoom to fit", .actions = "[\"click\"]", .w = .fixed, .wv = 28, .h = .fixed, .hv = 16 }, "Fit", false, t.accent);
    k.leaf(.{ .w = .grow });
    if (G.editor.w > 420) {
        var nt: usize = 0;
        if (v.project) |p| nt = transients(v, p, c).len;
        k.text(k.fmt("{d} warp markers · {d} transients{s}", .{ if (m.warped) m.ms.len else 0, nt, if (m.warped) "" else " · warp off" }), .{ .face = .micro, .color = t.text_dim });
    }
}

const BodyCtx = struct { v: *View };

fn editorBody(v: *View, e: *draw.Emitter, p: *const core.Project, cr: ClipRef, m: Map, G: Parts) void {
    const t = &v.tok;
    const c = cr.c;
    const tr = G.track;
    const full = G.editor;
    const col = skin.trackColor(t, c.color);
    const spec = isSpectral(&v.cv, c.id);
    const mode = v.clipMode(p, cr.tr, c);
    const eff_spec = spec or mode == .spectrogram;
    // strips
    e.rect(G.loopbar, t.surface_raised, 0, full);
    e.rect(G.ruler, t.area_header, 0, full);
    e.rect(G.strip, t.surface_inset, 0, full);
    e.rect(G.body, if (eff_spec) t.waveform_body else tk.mix(col, t.waveform_body, 0.8), 0, full);
    v.node(hit(.body, c.id), G.body, full);
    v.node(hit(.ruler, c.id), G.ruler, full);
    v.node(hit(.strip, c.id), G.strip, full);
    v.node(hit(.loopbar, c.id), G.loopbar, full);
    // outside the sample: darker
    const ua = m.uOf(0);
    const ub = m.uOf(@max(1, m.frames));
    const xa = xOf(v, tr, ua);
    const xb = xOf(v, tr, ub);
    const shade = tk.withAlpha(0xff000000, 90);
    if (xa > G.body.x) e.rect(.{ .x = G.body.x, .y = G.body.y, .w = xa - G.body.x, .h = G.body.h }, shade, 0, G.body);
    if (xb < G.body.x + G.body.w) e.rect(.{ .x = xb, .y = G.body.y, .w = G.body.x + G.body.w - xb, .h = G.body.h }, shade, 0, G.body);
    rulerLines(v, e, p, m, G);
    // the audio, piecewise between warp markers (the map is linear between them)
    waveform(v, e, c, m, G, col, spec, mode);
    // centre line
    if (!eff_spec) e.rect(.{ .x = @max(G.body.x, xa), .y = G.body.y + G.body.h / 2, .w = @max(0, @min(xb, G.body.x + G.body.w) - @max(G.body.x, xa)), .h = 1 / v.scale }, tk.withAlpha(col, 80), 0, G.body);
    loopBar(v, e, p, c, m, G);
    transientStrip(v, e, p, c, m, G);
    if (m.warped) markers(v, e, c, m, G);
    if (v.cv.env == .gain) gainEnv(v, e, p, c, m, G);
    // playhead (the clip playing straight through, not looped)
    const ph = v.status.playhead;
    if (!c.loop.active() and ph >= c.start and ph < c.start + c.length) {
        const off: f64 = @floatFromInt(c.offset);
        const u = if (m.warped) m.uOf(off) + @as(f64, @floatFromInt(ph - c.start)) else off + core.time.tickToSample(ph - c.start, p.tempo_bpm, m.sr);
        const x = xOf(v, tr, u);
        if (x >= G.body.x and x <= G.body.x + G.body.w) e.rect(.{ .x = x - 0.5, .y = G.ruler.y, .w = 1, .h = G.body.y + G.body.h - G.ruler.y }, t.text_primary, 0, full);
    }
}

fn waveform(v: *View, e: *draw.Emitter, c: *const core.Clip, m: Map, G: Parts, col: tk.Rgba, spec: bool, mode: core.ViewMode) void {
    const t = &v.tok;
    const ml = v.media orelse return;
    const mg = ml.get(ml.ctx, c.media) orelse return;
    const hop: f64 = @floatFromInt(mg.hop);
    // breakpoints (u, frame): the sample's ends and the markers between them
    var bu: [P.max_warp_markers + 2]f64 = undefined;
    var bf: [P.max_warp_markers + 2]f64 = undefined;
    var n: usize = 0;
    bu[0] = m.uOf(0);
    bf[0] = 0;
    n = 1;
    if (m.warped) for (m.ms) |mk| {
        const f: f64 = @floatFromInt(mk.frame);
        if (f <= bf[n - 1] or f >= m.frames) continue;
        bu[n] = @floatFromInt(mk.tick);
        bf[n] = f;
        n += 1;
    };
    bu[n] = m.uOf(@max(1, m.frames));
    bf[n] = @max(1, m.frames);
    n += 1;
    const g = std.math.pow(f32, 10, c.gain_db / 20);
    const kind: draw.Kind = if (spec) .audio_spectrogram else switch (mode) {
        .clip_colour => .audio_clip,
        .rainbow => .audio_rainbow,
        .three_band => .audio_band3,
        .spectrogram => .audio_spectrogram,
    };
    const is_spec = kind == .audio_spectrogram;
    for (0..n - 1) |i| {
        const x0 = xOf(v, G.track, bu[i]);
        const x1 = xOf(v, G.track, bu[i + 1]);
        if (x1 < G.body.x or x0 > G.body.x + G.body.w or x1 - x0 < 0.05) continue;
        const frames = bf[i + 1] - bf[i];
        const fpp = frames / @max(0.05, @as(f64, (x1 - x0) * e.s));
        var k: u32 = 0;
        var span = hop;
        while (k + 1 < mg.levels and span * 2 <= fpp) : (k += 1) span *= 2;
        const prm = [4]f32{ @floatCast(bf[i] / span), @floatCast(bf[i + 1] / span), @floatFromInt(mg.base[k]), @floatFromInt(mg.len[k]) };
        const r = Rect{ .x = x0, .y = G.body.y + 2, .w = x1 - x0, .h = G.body.h - 4 };
        const before = e.n;
        e.audio(r, prm, G.body, col, kind, t.waveform_alpha);
        if (!is_spec and g != 1) { // clip gain scales the drawn amplitude (as on the arrangement)
            const units: u32 = @intFromFloat(std.math.clamp(g * 4096, 0, 65535));
            for (e.out[before..e.n]) |*inst| inst.kind |= (1 << 9) | (units << 16);
        }
    }
}

fn rulerLines(v: *View, e: *draw.Emitter, p: *const core.Project, m: Map, G: Parts) void {
    const t = &v.tok;
    const tr = G.track;
    var buf: [24]u8 = undefined;
    const u_lo = uAt(v, tr, G.ruler.x);
    const u_hi = uAt(v, tr, G.ruler.x + G.ruler.w);
    if (m.warped) {
        // beats: 16ths / beats / bars / 4 bars, at least 40 pt apart for labels
        const q: f64 = @floatFromInt(tpq);
        const bar = q * @as(f64, @floatFromInt(@max(1, p.beats_per_bar)));
        const steps = [_]f64{ q / 4, q, bar, bar * 4, bar * 16 };
        var step = steps[steps.len - 1];
        for (steps) |s| if (s / v.cv.upp >= 40) {
            step = s;
            break;
        };
        const sub = if (step > q / 4) step / 4 else step;
        var u = @floor(u_lo / sub) * sub;
        var guard: usize = 0;
        while (u <= u_hi and guard < 2000) : ({
            u += sub;
            guard += 1;
        }) {
            const x = xOf(v, tr, u);
            const major = @abs(@mod(u, step)) < 1e-6 or @abs(@mod(u, step) - step) < 1e-6;
            e.rect(.{ .x = x, .y = G.body.y, .w = 1 / v.scale, .h = G.body.h }, if (major) t.line_grid_bar else t.line_grid, 0, G.body);
            e.rect(.{ .x = x, .y = G.ruler.y + (if (major) @as(f32, 6) else 11), .w = 1 / v.scale, .h = if (major) 10 else 5 }, t.text_dim, 0, G.ruler);
            if (major) {
                const ticks: Tick = @intFromFloat(@round(u));
                const bb = core.time.toBbs(ticks, p.beats_per_bar);
                const lbl = if (step >= bar) std.fmt.bufPrint(&buf, "{d}", .{bb.bar}) catch "" else std.fmt.bufPrint(&buf, "{d}.{d}", .{ bb.bar, bb.beat }) catch "";
                e.text(.micro, lbl, x + 2, G.ruler.y + 8, t.text_secondary, G.ruler);
            }
        }
    } else {
        // seconds
        const steps = [_]f64{ 0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30, 60 };
        var step: f64 = 60;
        for (steps) |s| if (s * m.sr / v.cv.upp >= 50) {
            step = s;
            break;
        };
        const fs = step * m.sr;
        var u = @floor(u_lo / fs) * fs;
        var guard: usize = 0;
        while (u <= u_hi and guard < 2000) : ({
            u += fs;
            guard += 1;
        }) {
            const x = xOf(v, tr, u);
            e.rect(.{ .x = x, .y = G.body.y, .w = 1 / v.scale, .h = G.body.h }, t.line_grid, 0, G.body);
            e.rect(.{ .x = x, .y = G.ruler.y + 6, .w = 1 / v.scale, .h = 10 }, t.text_dim, 0, G.ruler);
            const sec = u / m.sr;
            const lbl = if (step < 1) std.fmt.bufPrint(&buf, "{d:.2}s", .{sec}) catch "" else std.fmt.bufPrint(&buf, "{d:.0}s", .{sec}) catch "";
            e.text(.micro, lbl, x + 2, G.ruler.y + 8, t.text_secondary, G.ruler);
        }
    }
}

fn loopBar(v: *View, e: *draw.Emitter, p: *const core.Project, c: *const core.Clip, m: Map, G: Parts) void {
    const t = &v.tok;
    const tr = G.track;
    const lb = G.loopbar;
    const off: f64 = @floatFromInt(c.offset);
    if (c.loop.on and c.loop.end > c.loop.start) {
        const x0 = xOf(v, tr, m.uOf(@floatFromInt(c.loop.start)));
        const x1 = xOf(v, tr, m.uOf(@floatFromInt(c.loop.end)));
        const r = Rect{ .x = x0, .y = lb.y + 1, .w = @max(1, x1 - x0), .h = lb.h - 2 };
        e.rect(r, tk.withAlpha(t.accent, 150), 2, lb);
        // the looped region, faintly over the waveform
        e.rect(.{ .x = x0, .y = G.body.y, .w = @max(1, x1 - x0), .h = G.body.h }, tk.withAlpha(t.accent, 18), 0, G.body);
        v.node(hit(.loop_body, c.id), .{ .x = x0 + 4, .y = lb.y, .w = @max(1, x1 - x0 - 8), .h = lb.h }, lb);
        v.node(hit(.loop_l, c.id), .{ .x = x0 - 4, .y = lb.y, .w = 8, .h = lb.h }, lb);
        v.node(hit(.loop_r, c.id), .{ .x = x1 - 4, .y = lb.y, .w = 8, .h = lb.h }, lb);
    }
    // start / end markers: a flag and a line down to the waveform
    const xs = xOf(v, tr, m.uOf(off));
    const xe = xOf(v, tr, m.uOf(off + spanFrames(p, c, m)));
    for ([_]struct { x: f32, part: Part, label: []const u8 }{ .{ .x = xs, .part = .start_m, .label = "S" }, .{ .x = xe, .part = .end_m, .label = "E" } }) |f| {
        if (f.x < lb.x - 10 or f.x > lb.x + lb.w + 10) continue;
        const fl = Rect{ .x = if (f.part == .start_m) f.x else f.x - 11, .y = lb.y, .w = 11, .h = lb.h };
        e.rect(fl, t.text_primary, 1, G.editor);
        e.text(.micro, f.label, fl.x + 3, fl.y + 9, t.bg_app, G.editor);
        e.rect(.{ .x = f.x - 0.5, .y = lb.y, .w = 1, .h = G.body.y + G.body.h - lb.y }, tk.withAlpha(t.text_primary, 150), 0, G.editor);
        v.node(hit(f.part, c.id), fl.inset(-2), G.editor);
    }
}

fn transientStrip(v: *View, e: *draw.Emitter, p: *const core.Project, c: *const core.Clip, m: Map, G: Parts) void {
    const t = &v.tok;
    const st = G.strip;
    for (transients(v, p, c)) |tt| {
        const x = xOf(v, G.track, m.uOf(tt.frame));
        if (x < st.x - 4 or x > st.x + st.w + 4) continue;
        const sel = if (tt.user) |uid| (v.cv.sel_user != null and v.cv.sel_user.? == uid) else (v.cv.sel_det != null and v.cv.sel_det.? == @as(i64, @intFromFloat(tt.frame)));
        const col = if (sel) t.accent else if (tt.user != null) tk.mix(t.accent, t.text_primary, 0.35) else t.text_dim;
        // a small downward triangle (three stacked bars) and a faint line through the waveform
        e.rect(.{ .x = x - 3.5, .y = st.y + 2, .w = 7, .h = 2 }, col, 0, st);
        e.rect(.{ .x = x - 2, .y = st.y + 4, .w = 4, .h = 2 }, col, 0, st);
        e.rect(.{ .x = x - 0.5, .y = st.y + 6, .w = 1, .h = st.h - 6 }, col, 0, st);
        e.rect(.{ .x = x - 0.5, .y = G.body.y, .w = 1 / v.scale, .h = G.body.h }, tk.withAlpha(col, if (sel) 200 else 70), 0, G.body);
        const hr = Rect{ .x = x - 4, .y = st.y, .w = 8, .h = st.h };
        if (tt.user) |uid| v.node(hit(.trans_user, uid), hr, st) else v.node(hit(.trans_det, @bitCast(@as(i64, @intFromFloat(tt.frame)))), hr, st);
    }
}

fn markers(v: *View, e: *draw.Emitter, c: *const core.Clip, m: Map, G: Parts) void {
    const t = &v.tok;
    _ = c;
    for (m.ms) |mk| {
        const x = xOf(v, G.track, @floatFromInt(mk.tick));
        if (x < G.ruler.x - 6 or x > G.ruler.x + G.ruler.w + 6) continue;
        const sel = v.warp_sel != null and v.warp_sel.? == mk.id;
        const hot = sel or (v.hover == .cv and v.hover.cv.part == .marker and v.hover.cv.id == mk.id);
        const col = if (sel) t.accent else t.state_warn;
        e.rect(.{ .x = x - 0.5, .y = G.ruler.y, .w = 1, .h = G.body.y + G.body.h - G.ruler.y }, tk.withAlpha(col, if (hot) 230 else 170), 0, G.editor);
        const hr = Rect{ .x = x - 5, .y = G.ruler.y + 1, .w = 10, .h = G.ruler.h - 2 };
        e.rect(if (hot) hr else hr.inset(1), col, 2, G.editor);
        v.node(hit(.marker, mk.id), hr.inset(-1), G.editor);
    }
}

fn gainY(b: Rect, db: f32) f32 {
    return @import("edit_ui.zig").dbY(b, db);
}

fn gainEnv(v: *View, e: *draw.Emitter, p: *const core.Project, c: *const core.Clip, m: Map, G: Parts) void {
    const t = &v.tok;
    const b = G.body;
    const pts = P.contentGainPoints(v.batch.allocator(), p, c) catch return;
    const col = tk.withAlpha(t.text_primary, 220);
    var px = b.x;
    var py = gainY(b, c.gain_db + (if (pts.len > 0) pts[0].db else 0));
    for (pts) |g| {
        const gx = xOf(v, G.track, m.uOf(@floatFromInt(g.frame)));
        const gy = gainY(b, c.gain_db + g.db);
        e.segment(px, py, gx, gy, 1.5, col, b);
        px = gx;
        py = gy;
    }
    e.segment(px, py, b.x + b.w, py, 1.5, col, b);
    for (pts) |g| {
        const gx = xOf(v, G.track, m.uOf(@floatFromInt(g.frame)));
        const gy = gainY(b, c.gain_db + g.db);
        const hr = Rect{ .x = gx - 6, .y = gy - 6, .w = 12, .h = 12 };
        const sel = v.cv.sel_gain != null and v.cv.sel_gain.? == g.id;
        e.rect(hr.inset(3), if (sel) t.focus_ring else t.accent, 0, b);
        v.node(hit(.gain_pt, g.id), hr, b);
    }
}

// ------------------------------------------------------------------ input

fn ctxOf(v: *View, p: *const core.Project) ?struct { cr: ClipRef, m: Map, G: Parts } {
    const id = v.cv.clip orelse return null;
    const cr = clipRef(p, id) orelse return null;
    return .{ .cr = cr, .m = mapOf(p, cr.c), .G = parts(v, v.layout(), p) };
}

/// Source frame under window x (clamped to the sample).
fn frameAtX(v: *const View, m: Map, G: Parts, x: f32) f64 {
    return std.math.clamp(m.frameOf(uAt(v, G.track, x)), 0, @max(0, m.frames - 1));
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    _ = L;
    const h = switch (target) {
        .cv => |h| h,
        else => return false,
    };
    if (h.part == .open) {
        open(v, p, h.id);
        return true;
    }
    const X = ctxOf(v, p) orelse return true;
    const c = X.cr.c;
    const m = X.m;
    const G = X.G;
    switch (h.part) {
        .open => unreachable,
        .box => if (h.id < n_boxes) {
            const b: usize = @intCast(h.id);
            const launch = showLaunch(p, c);
            const fm = folded(v, v.layout().panel.w, launch);
            if (fm[b] and !v.cv.collapsed[b]) {
                // folded for room: open it and fold the other open boxes instead
                for (0..n_boxes) |o| if (o != b and !fm[o]) {
                    v.cv.collapsed[o] = true;
                };
            } else v.cv.collapsed[b] = !fm[b];
        },
        .name => {
            var r: vw.arrsel.Rename = .{ .what = .clip, .id = c.id };
            const nm = c.name.slice();
            @memcpy(r.buf[0..nm.len], nm);
            r.len = nm.len;
            v.arr.rename = r;
        },
        .color => @import("ctx_menu.zig").openClip(v, c.id, x, y),
        .seg_bpm => if (segBpm(p, m)) |bpm| {
            if (clicks >= 2) return true;
            v.drag = .{ .cv = .{ .part = .seg_bpm, .id = c.id, .x0 = x, .y0 = y, .v0 = bpm, .key = v.dragKey(0xC5, c.id) } };
        },
        .transpose => {
            v.drag = .{ .cv = .{ .part = .transpose, .id = c.id, .x0 = x, .y0 = y, .v0 = @floatFromInt(c.warp.transpose), .key = v.dragKey(0xC6, c.id) } };
        },
        .tenv => {
            v.drag = .{ .cv = .{ .part = .tenv, .id = c.id, .x0 = x, .y0 = y, .v0 = c.warp.transient_env, .key = v.dragKey(0xCD, c.id) } };
        },
        .detune => {
            v.drag = .{ .cv = .{ .part = .detune, .id = c.id, .x0 = x, .y0 = y, .v0 = c.warp.detune, .key = v.dragKey(0xC7, c.id) } };
        },
        .reverse => {
            _ = vw.arrsel.reverse(v, p, &.{c.id});
        },
        .fade => {
            const on = c.fade_in > 0 or c.fade_out > 0;
            // Live's Fade switch: short declick fades at both ends (4 ms)
            const f: Tick = if (on) 0 else @max(1, core.time.sampleToTick(0.004 * m.sr, p.tempo_bpm, m.sr));
            v.edit(.{ .set_clip_fades = .{ .clip = c.id, .fade_in = @min(f, @divFloor(c.length, 2)), .fade_out = @min(f, @divFloor(c.length, 2)), .shape = c.fade_shape } }, 0);
        },
        .hiq, .edit => {},
        .env => v.cv.env = @enumFromInt(@min(h.id, 2)),
        .env_clear => v.edit(.{ .clear_gain_points = .{ .clip = c.id } }, 0),
        .launch => {
            var l = c.launch;
            switch (h.id) {
                0 => l.mode = @enumFromInt((@intFromEnum(l.mode) + 1) % 4),
                1 => l.quant = @enumFromInt((@intFromEnum(l.quant) + 1) % @typeInfo(P.session.Quant).@"enum".fields.len),
                2 => l.legato = !l.legato,
                else => l.loop = !l.loop,
            }
            v.edit(.{ .set_clip_launch = .{ .clip = c.id, .launch = l } }, 0);
        },
        .view => setSpectral(&v.cv, c.id, h.id == 1),
        .zoom => switch (h.id) {
            0 => zoomAround(v, m, G.track, uAt(v, G.track, G.track.x + G.track.w / 2), 2),
            1 => zoomAround(v, m, G.track, uAt(v, G.track, G.track.x + G.track.w / 2), 0.5),
            else => fit(v, m, G.track),
        },
        .marker => {
            if (clicks >= 2) {
                removeMarker(v, p, h.id);
                return true;
            }
            v.warp_sel = h.id;
            v.cv.sel_user = null;
            v.cv.sel_det = null;
            var lo: f64 = -1e12;
            var hi_: f64 = 1e12;
            var tick0: f64 = 0;
            var frame: i64 = 0;
            for (m.ms) |mk| {
                if (mk.id == h.id) {
                    tick0 = @floatFromInt(mk.tick);
                    frame = mk.frame;
                }
            }
            for (m.ms) |mk| if (mk.id != h.id) {
                const tk_: f64 = @floatFromInt(mk.tick);
                if (tk_ < tick0) lo = @max(lo, tk_ + 1) else hi_ = @min(hi_, tk_ - 1);
            };
            v.drag = .{ .cv = .{ .part = .marker, .id = h.id, .x0 = x, .y0 = y, .u0 = tick0, .v0 = @floatFromInt(frame), .lo = lo, .hi = hi_, .key = v.dragKey(0xC8, h.id) } };
        },
        .trans_user, .trans_det => {
            const f: f64 = if (h.part == .trans_user) blk: {
                const l = P.findTransient(p, h.id) orelse return true;
                break :blk @floatFromInt(p.tracks.items[l.track].transients.items[l.index].frame);
            } else @floatFromInt(@as(i64, @bitCast(h.id)));
            if (clicks >= 2) { // Live: double-click a transient = a warp marker on it
                addMarkerAt(v, p, c, m, f);
                return true;
            }
            v.warp_sel = null;
            v.cv.sel_user = if (h.part == .trans_user) h.id else null;
            v.cv.sel_det = if (h.part == .trans_det) @intFromFloat(f) else null;
            v.drag = .{ .cv = .{ .part = h.part, .id = h.id, .x0 = x, .y0 = y, .u0 = m.uOf(f), .s0 = f, .v0 = f, .key = v.dragKey(0xC9, h.id) } };
        },
        .gain_pt => {
            if (clicks >= 2) {
                v.edit(.{ .remove_gain_point = .{ .point = h.id } }, 0);
                v.cv.sel_gain = null;
                return true;
            }
            v.cv.sel_gain = h.id;
            v.drag = .{ .cv = .{ .part = .gain_pt, .id = h.id, .x0 = x, .y0 = y, .key = v.dragKey(0xCA, h.id) } };
        },
        .start_m, .end_m, .loop_l, .loop_r, .loop_body => {
            v.drag = .{ .cv = .{ .part = h.part, .id = c.id, .x0 = x, .y0 = y, .u0 = uAt(v, G.track, x), .key = v.dragKey(0xCB, c.id) } };
        },
        .strip => {
            v.cv.sel_user = null;
            v.cv.sel_det = null;
            if (clicks >= 2) { // insert a transient
                v.edit(.{ .add_transient = .{ .clip = c.id, .frame = @intFromFloat(@round(frameAtX(v, m, G, x))) } }, 0);
                return true;
            }
            v.drag = .{ .cv = .{ .part = .body, .id = c.id, .x0 = x, .y0 = y, .s0 = v.cv.u0 } };
        },
        .ruler, .body, .loopbar => {
            v.warp_sel = null;
            v.cv.sel_user = null;
            v.cv.sel_det = null;
            v.cv.sel_gain = null;
            if (h.part == .body and v.cv.env == .gain and !mods.alt) { // a gain point here
                const db = std.math.clamp(yDb(G.body, y) - c.gain_db, P.gain_point_min_db, P.gain_point_max_db);
                v.edit(.{ .add_gain_point = .{ .clip = c.id, .frame = @intFromFloat(@round(frameAtX(v, m, G, x))), .db = @round(db * 10) / 10 } }, 0);
                return true;
            }
            if (clicks >= 2 and h.part != .loopbar) {
                if (m.warped) addMarkerAt(v, p, c, m, m.frameOf(uAt(v, G.track, x))) else @import("areas_view.zig").say(v, "Switch Warp on to add warp markers", .{});
                return true;
            }
            // drag: pan (the ruler: vertical = zoom, as Live's ruler)
            v.drag = .{ .cv = .{ .part = if (h.part == .ruler) .ruler else .body, .id = c.id, .x0 = x, .y0 = y, .s0 = v.cv.u0, .u0 = uAt(v, G.track, x), .v0 = v.cv.upp } };
        },
    }
    return true;
}

fn yDb(b: Rect, y: f32) f32 {
    const ed = @import("edit_ui.zig");
    return ed.db_lo + (1 - std.math.clamp((y - b.y) / @max(1, b.h), 0, 1)) * (ed.db_hi - ed.db_lo);
}

fn setPitch(v: *View, c: *const core.Clip, st: i32, ct: f32, key: u64) bool {
    v.edit(.{ .set_clip_pitch = .{ .clip = c.id, .transpose = @intCast(std.math.clamp(st, -48, 48)), .detune = std.math.clamp(ct, -50, 50) } }, key);
    return true;
}

fn setEnv(v: *View, c: *const core.Clip, env: f32, key: u64) bool {
    const w = c.warp;
    v.edit(.{ .set_clip_beats = .{ .clip = c.id, .preserve = w.preserve, .loop = w.transient_loop, .envelope = std.math.clamp(env, 0, 100) } }, key);
    return true;
}

fn addMarkerAt(v: *View, p: *const core.Project, c: *const core.Clip, m: Map, frame: f64) void {
    if (!m.warped) {
        if (!c.warp.on) @import("areas_view.zig").say(v, "Switch Warp on to add warp markers", .{});
        return;
    }
    _ = p;
    const f: i64 = @intFromFloat(@round(frame));
    for (m.ms) |mk| if (mk.frame == f) return;
    v.edit(.{ .add_warp_marker = .{ .clip = c.id, .frame = f, .tick = @intFromFloat(@round(m.uOf(frame))) } }, 0);
}

fn removeMarker(v: *View, p: *const core.Project, id: Id) void {
    v.warp_sel = null;
    const loc = P.findWarpMarker(p, id) orelse return;
    const key = p.tracks.items[loc.track].warp_markers.items[loc.index].clip;
    var n: usize = 0;
    for (p.tracks.items) |t| for (t.warp_markers.items) |mk| {
        n += @intFromBool(mk.clip == key);
    };
    if (n <= 2) return; // a warped clip keeps two markers
    v.edit(.{ .remove_warp_marker = .{ .marker = id } }, 0);
}

pub fn pointerDrag(v: *View, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    const d = &v.drag.cv;
    const X = ctxOf(v, p) orelse return;
    const c = X.cr.c;
    const m = X.m;
    const G = X.G;
    const fine: f64 = if (mods.shift) 0.1 else 1;
    if (@abs(x - d.x0) + @abs(y - d.y0) > 2) d.moved = true;
    switch (d.part) {
        .seg_bpm => {
            const old = segBpm(p, m) orelse return;
            const bpm = std.math.clamp(d.v0 + v.valueDelta(d.x0, d.y0, x, y) * 0.1 * fine, 20, 999);
            const want: i64 = @intFromFloat(@round(bpm * 100));
            if (want == d.last) return;
            d.last = want;
            // Live: the segment's tempo; the markers' beat positions scale around the first
            const a = m.ms[0];
            const k = bpm / old;
            for (m.ms[1..]) |mk| {
                const nt: Tick = a.tick + @as(Tick, @intFromFloat(@round(@as(f64, @floatFromInt(mk.tick - a.tick)) * k)));
                v.edit(.{ .move_warp_marker = .{ .marker = mk.id, .frame = mk.frame, .tick = @max(a.tick + 1, nt) } }, d.key);
            }
        },
        .transpose => {
            const st: i64 = @intFromFloat(@round(d.v0 + v.valueDelta(d.x0, d.y0, x, y) / 4 * fine));
            if (st == d.last) return;
            d.last = st;
            _ = setPitch(v, c, @intCast(std.math.clamp(st, -48, 48)), c.warp.detune, d.key);
        },
        .tenv => {
            const e: i64 = @intFromFloat(@round(std.math.clamp(d.v0 + v.valueDelta(d.x0, d.y0, x, y) / 2 * fine, 0, 100)));
            if (e == d.last) return;
            d.last = e;
            _ = setEnv(v, c, @floatFromInt(e), d.key);
        },
        .detune => {
            const ct: i64 = @intFromFloat(@round(d.v0 + v.valueDelta(d.x0, d.y0, x, y) / 2 * fine));
            if (ct == d.last) return;
            d.last = ct;
            _ = setPitch(v, c, c.warp.transpose, @floatFromInt(std.math.clamp(ct, -50, 50)), d.key);
        },
        .marker => {
            var tick = d.u0 + @as(f64, x - d.x0) * v.cv.upp;
            if (!mods.cmd) tick = @round(tick / @as(f64, tpq / 4)) * @as(f64, tpq / 4); // 1/16 grid
            tick = std.math.clamp(tick, d.lo, d.hi);
            const ti: Tick = @intFromFloat(@round(tick));
            if (ti == d.last) return;
            d.last = ti;
            v.edit(.{ .move_warp_marker = .{ .marker = d.id, .frame = @intFromFloat(d.v0), .tick = ti } }, d.key);
        },
        .trans_user, .trans_det => {
            if (!d.moved) return;
            const f = std.math.clamp(m.frameOf(d.u0 + @as(f64, x - d.x0) * v.cv.upp), 0, @max(0, m.frames - 1));
            const fi: i64 = @intFromFloat(@round(f));
            if (fi == d.last) return;
            if (d.part == .trans_det) {
                // a detected transient moves: delete it there, insert it here (one undo step);
                // later steps move the inserted mark
                v.edit(.{ .add_transient = .{ .clip = c.id, .frame = @intFromFloat(d.v0), .on = false } }, d.key);
                v.edit(.{ .add_transient = .{ .clip = c.id, .frame = fi } }, d.key);
                d.part = .trans_user;
                d.id = 0; // the new mark's id is known once the edit applied
                d.s0 = @floatFromInt(fi);
                d.last = fi;
                v.cv.sel_det = null;
                return;
            }
            if (d.id == 0) { // find the mark inserted at the previous frame
                const key = P.contentKey(c.link, c.id);
                const hi = P.homeTrack(p, key) orelse return;
                const prev: i64 = @intFromFloat(d.s0);
                for (p.tracks.items[hi].transients.items) |mk| if (mk.clip == key and mk.on and mk.frame == prev) {
                    d.id = mk.id;
                };
                if (d.id == 0) return;
                v.cv.sel_user = d.id;
            }
            d.last = fi;
            d.s0 = f;
            v.edit(.{ .move_transient = .{ .mark = d.id, .frame = fi } }, d.key);
        },
        .gain_pt => {
            const db = std.math.clamp(yDb(G.body, y) - c.gain_db, P.gain_point_min_db, P.gain_point_max_db);
            const fr: i64 = @intFromFloat(@round(frameAtX(v, m, G, x)));
            v.edit(.{ .move_gain_point = .{ .point = d.id, .frame = fr, .db = @round(db * 10) / 10 } }, d.key);
        },
        .start_m, .end_m, .loop_l, .loop_r, .loop_body => markerDrag(v, p, c, m, G, d, x, mods),
        .ruler => {
            // horizontal: pan; vertical: zoom around the press (Live's ruler)
            const dy = y - d.y0;
            v.cv.upp = d.v0 * @exp(@as(f64, dy) * 0.01);
            clampView(v, m, G.track);
            v.cv.u0 = d.u0 - @as(f64, x - G.track.x) * v.cv.upp;
            clampView(v, m, G.track);
        },
        .body => {
            v.cv.u0 = d.s0 - @as(f64, x - d.x0) * v.cv.upp;
            clampView(v, m, G.track);
        },
        else => {},
    }
}

/// Start / end markers and the loop brace, snapped to the beat grid while warped (⌘ = free).
fn markerDrag(v: *View, p: *const core.Project, c: *const core.Clip, m: Map, G: Parts, d: *Drag, x: f32, mods: T.Mods) void {
    var u = uAt(v, G.track, x);
    if (m.warped and !mods.cmd) u = @round(u / @as(f64, tpq)) * @as(f64, tpq);
    const fr = std.math.clamp(m.frameOf(u), 0, m.frames);
    const fi: i64 = @intFromFloat(@round(fr));
    if (fi == d.last) return;
    d.last = fi;
    const off: i64 = @intCast(c.offset);
    switch (d.part) {
        .start_m => { // the start marker: a trim that keeps the clip where it is (the clip bar's Start)
            const end_f = @as(f64, @floatFromInt(off)) + spanFrames(p, c, m);
            const nf: f64 = @floatFromInt(std.math.clamp(fi, 0, @as(i64, @intFromFloat(end_f)) - 1));
            const len: Tick = if (m.warped) @intFromFloat(@round(m.uOf(end_f) - m.uOf(nf))) else core.time.sampleToTick(end_f - nf, p.tempo_bpm, m.sr);
            if (len <= 0) return;
            v.edit(.{ .trim_clip = .{ .clip = c.id, .start = c.start, .length = len, .offset = @intFromFloat(nf) } }, d.key);
            if (c.loop.on) v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = c.loop.start, .end = c.loop.end } }, d.key);
        },
        .end_m => {
            if (fi <= off) return;
            const len: Tick = if (m.warped) @intFromFloat(@round(m.uOf(@floatFromInt(fi)) - m.uOf(@floatFromInt(off)))) else core.time.sampleToTick(@floatFromInt(fi - off), p.tempo_bpm, m.sr);
            if (len <= 0) return;
            v.edit(.{ .trim_clip = .{ .clip = c.id, .start = c.start, .length = len, .offset = c.offset } }, d.key);
        },
        .loop_l => if (fi < c.loop.end) v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = fi, .end = c.loop.end } }, d.key),
        .loop_r => if (fi > c.loop.start) v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = c.loop.start, .end = fi } }, d.key),
        .loop_body => {
            // move the brace by the pointer's travel (in editor units), keeping its length
            const du = uAt(v, G.track, x) - d.u0;
            var s = m.uOf(@floatFromInt(c.loop.start)) + du;
            if (m.warped and !mods.cmd) s = @round(s / @as(f64, tpq)) * @as(f64, tpq);
            const len = c.loop.end - c.loop.start;
            const ns: i64 = @intFromFloat(@round(std.math.clamp(m.frameOf(s), 0, @max(0, m.frames - @as(f64, @floatFromInt(len))))));
            if (ns == c.loop.start) return;
            d.u0 += m.uOf(@floatFromInt(ns)) - m.uOf(@floatFromInt(c.loop.start));
            v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = ns, .end = ns + len } }, d.key);
        },
        else => {},
    }
}

/// Wheel over the editor: scroll; ⌘ / ⌥ = zoom around the pointer. True if handled.
pub fn scrolled(v: *View, p: *const core.Project, x: f32, y: f32, dx: f32, dy: f32, mods: T.Mods) bool {
    if (!shown(v)) return false;
    const X = ctxOf(v, p) orelse return false;
    const G = X.G;
    if (!G.editor.contains(x, y) or y < G.loopbar.y) return false;
    if (mods.cmd or mods.alt) {
        zoomAround(v, X.m, G.track, uAt(v, G.track, x), @exp(@as(f64, dy) * 0.01));
        return true;
    }
    const d = if (@abs(dx) > @abs(dy)) dx else dy;
    v.cv.u0 += @as(f64, d) * v.cv.upp;
    clampView(v, X.m, G.track);
    return true;
}

/// Delete / Backspace on a selected transient or gain point; ⌘I a warp marker, ⇧⌘I a transient at the
/// pointer (Live: Insert Warp Marker ⌘I, Insert Transient ⇧⌘I). True if handled.
pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    if (!shown(v)) return false;
    const X = ctxOf(v, p) orelse return false;
    const c = X.cr.c;
    switch (key) {
        .delete, .backspace => {
            if (v.cv.sel_user) |id| {
                v.edit(.{ .remove_transient = .{ .mark = id } }, 0);
                v.cv.sel_user = null;
                return true;
            }
            if (v.cv.sel_det) |f| {
                v.edit(.{ .add_transient = .{ .clip = c.id, .frame = f, .on = false } }, 0);
                v.cv.sel_det = null;
                return true;
            }
            if (v.cv.sel_gain) |id| {
                v.edit(.{ .remove_gain_point = .{ .point = id } }, 0);
                v.cv.sel_gain = null;
                return true;
            }
            return false;
        },
        // Live: ⌘I inserts a warp marker (at a selected transient, else under the pointer);
        // ⇧⌘I inserts a transient (click-through issue 7)
        .i => if (mods.cmd and !mods.alt) {
            const over = X.G.editor.contains(v.pointer[0], v.pointer[1]);
            if (mods.shift) {
                if (!over) return false;
                v.edit(.{ .add_transient = .{ .clip = c.id, .frame = @intFromFloat(@round(frameAtX(v, X.m, X.G, v.pointer[0]))) } }, 0);
                return true;
            }
            const frame: f64 = if (v.cv.sel_det) |fd| @floatFromInt(fd) else if (over) frameAtX(v, X.m, X.G, v.pointer[0]) else return false;
            addMarkerAt(v, p, c, X.m, frame);
            return true;
        },
        .escape => if (v.cv.sel_user != null or v.cv.sel_det != null or v.cv.sel_gain != null) {
            v.cv.sel_user = null;
            v.cv.sel_det = null;
            v.cv.sel_gain = null;
            return true;
        },
        else => {},
    }
    return false;
}

// ------------------------------------------------------------------ the right-click menu

pub const MenuAct = enum(u8) { warp_here, warp_here_straight, insert_marker, insert_transient, delete_transient, set_111, clear_markers, spectral, show_gain };

pub const menu_items = [_]struct { act: MenuAct, label: []const u8 }{
    .{ .act = .warp_here, .label = "Warp From Here" },
    .{ .act = .warp_here_straight, .label = "Warp From Here (Straight)" },
    .{ .act = .insert_marker, .label = "Insert Warp Marker  \u{2318}I" },
    .{ .act = .insert_transient, .label = "Insert Transient  \u{21e7}\u{2318}I" },
    .{ .act = .delete_transient, .label = "Delete Transient" },
    .{ .act = .set_111, .label = "Set 1.1.1 Here" },
    .{ .act = .clear_markers, .label = "Clear Warp Markers" },
    .{ .act = .spectral, .label = "Spectrogram" },
    .{ .act = .show_gain, .label = "Show Clip Gain Envelope" },
};

/// Right-click in the sample editor: remember where (source frame) and open its menu.
pub fn contextMenu(v: *View, p: *const core.Project, h: Hit, x: f32, y: f32) bool {
    switch (h.part) {
        .body, .ruler, .strip, .loopbar, .marker, .trans_user, .trans_det, .gain_pt => {},
        else => return false,
    }
    const X = ctxOf(v, p) orelse return false;
    v.cv.menu_frame = @intFromFloat(@round(frameAtX(v, X.m, X.G, x)));
    v.cv.menu_hit = h;
    @import("ctx_menu.zig").open(v, .sample, @import("area_tree.zig").nil, x, y);
    return true;
}

/// Whether a menu item applies now (warp items need warp on, Delete needs a transient).
pub fn menuEnabled(v: *const View, p: *const core.Project, a: MenuAct) bool {
    const id = v.cv.clip orelse return false;
    const cr = clipRef(p, id) orelse return false;
    const m = mapOf(p, cr.c);
    return switch (a) {
        .warp_here, .warp_here_straight, .insert_marker, .set_111, .clear_markers => m.warped,
        .delete_transient => v.cv.menu_hit.part == .trans_user or v.cv.menu_hit.part == .trans_det,
        else => true,
    };
}

pub fn menuChecked(v: *const View, a: MenuAct) ?bool {
    return switch (a) {
        .spectral => if (v.cv.clip) |id| isSpectral(&v.cv, id) else false,
        .show_gain => v.cv.env == .gain,
        else => null,
    };
}

pub fn menuAct(v: *View, p: *const core.Project, a: MenuAct) void {
    const id = v.cv.clip orelse return;
    const cr = clipRef(p, id) orelse return;
    const c = cr.c;
    const m = mapOf(p, c);
    const f: f64 = @floatFromInt(v.cv.menu_frame);
    const key = v.dragKey(0xCC, c.id);
    v.drag_serial +%= 1;
    switch (a) {
        .insert_marker => addMarkerAt(v, p, c, m, f),
        .insert_transient => v.edit(.{ .add_transient = .{ .clip = c.id, .frame = v.cv.menu_frame } }, 0),
        .delete_transient => switch (v.cv.menu_hit.part) {
            .trans_user => v.edit(.{ .remove_transient = .{ .mark = v.cv.menu_hit.id } }, 0),
            .trans_det => v.edit(.{ .add_transient = .{ .clip = c.id, .frame = @bitCast(v.cv.menu_hit.id), .on = false } }, 0),
            else => {},
        },
        .spectral => setSpectral(&v.cv, c.id, !isSpectral(&v.cv, c.id)),
        .show_gain => v.cv.env = if (v.cv.env == .gain) .off else .gain,
        .clear_markers => if (m.warped) {
            // keep the first and last marker (a warped clip keeps two)
            for (m.ms[1 .. m.ms.len - 1]) |mk| v.edit(.{ .remove_warp_marker = .{ .marker = mk.id } }, key);
        },
        .set_111 => if (m.warped) {
            // Live: the musical position under the pointer becomes 1.1.1 (every marker shifts)
            const d: Tick = @intFromFloat(@round(m.uOf(f)));
            if (d == 0) return;
            for (m.ms) |mk| v.edit(.{ .move_warp_marker = .{ .marker = mk.id, .frame = mk.frame, .tick = mk.tick - d } }, key);
            v.cv.u0 -= @floatFromInt(d);
        },
        .warp_here_straight => if (m.warped) warpFromHere(v, p, c, m, f, false, key),
        .warp_here => if (m.warped) warpFromHere(v, p, c, m, f, true, key),
    }
}

/// Warp From Here: markers after `f` go; a marker pins `f` where it plays now. Straight: one more
/// marker at the sample's end keeps the local tempo at `f` to the end. With transients: every
/// transient after `f` gets a marker on the nearest 1/16 of that tempo grid (the audio is pulled
/// onto the grid; Live auto-warps from the transients). One undo step.
pub fn warpFromHere(v: *View, p: *const core.Project, c: *const core.Clip, m: Map, f: f64, use_transients: bool, key: u64) void {
    const fi: i64 = @intFromFloat(@round(f));
    const u = m.uOf(f);
    // local rate: frames per tick of the segment under f
    const r = (m.frameOf(u + @as(f64, tpq)) - m.frameOf(u)) / @as(f64, tpq);
    if (!(r > 0)) return;
    var have_here = false;
    for (m.ms) |mk| {
        if (mk.frame > fi) v.edit(.{ .remove_warp_marker = .{ .marker = mk.id } }, key);
        if (mk.frame == fi) have_here = true;
    }
    const u_here: Tick = @intFromFloat(@round(u));
    if (!have_here) v.edit(.{ .add_warp_marker = .{ .clip = c.id, .frame = fi, .tick = u_here } }, key);
    var last_tick: f64 = @floatFromInt(u_here);
    if (use_transients) {
        const grid: f64 = @floatFromInt(tpq / 4);
        var n: usize = 0;
        for (transients(v, p, c)) |tt| {
            if (tt.frame <= f + P.transient_snap or tt.frame >= m.frames or n >= 512) continue;
            const lin = @as(f64, @floatFromInt(u_here)) + (tt.frame - f) / r;
            const q = @round(lin / grid) * grid;
            if (q <= last_tick) continue;
            v.edit(.{ .add_warp_marker = .{ .clip = c.id, .frame = @intFromFloat(@round(tt.frame)), .tick = @intFromFloat(q) } }, key);
            last_tick = q;
            n += 1;
        }
    }
    // the sample's end at the local tempo (the last marker before it carries on straight)
    const end_tick = @as(f64, @floatFromInt(u_here)) + (m.frames - f) / r;
    if (m.frames > f + 1 and end_tick > last_tick + 1)
        v.edit(.{ .add_warp_marker = .{ .clip = c.id, .frame = @intFromFloat(m.frames), .tick = @intFromFloat(@round(end_tick)) } }, key);
}

// ------------------------------------------------------------------ MCP tree

/// Hand-drawn editor nodes: `clip_view.marker.<id>`, `clip_view.transient.<id|d<frame>>`,
/// `clip_view.gain_point.<id>`, the strips and the start / end / loop handles.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    if (!shown(v)) return;
    const put = View.put;
    const F = std.fmt.bufPrint;
    var idb: [96]u8 = undefined;
    var vb: [128]u8 = undefined;
    const p = v.project orelse return;
    for (v.nodes.items) |n| {
        const h = switch (n.target) {
            .cv => |h| h,
            else => continue,
        };
        const r = n.rect.intersect(n.clip);
        const vis = r.w > 0 and r.h > 0;
        switch (h.part) {
            .marker => if (P.findWarpMarker(p, h.id)) |l| {
                const mk = p.tracks.items[l.track].warp_markers.items[l.index];
                try put(w, first, filter, .{ .id = try F(&idb, "clip_view.marker.{d}", .{h.id}), .parent = "clip_view.editor", .role = "handle", .name = "Warp marker", .rect = n.rect, .visible = vis, .value = try F(&vb, "{{\"frame\":{d},\"tick\":{d},\"selected\":{}}}", .{ mk.frame, mk.tick, v.warp_sel != null and v.warp_sel.? == h.id }), .actions = "[\"drag\",\"double_click\",\"click\"]" });
            },
            .trans_user => if (P.findTransient(p, h.id)) |l| {
                const mk = p.tracks.items[l.track].transients.items[l.index];
                try put(w, first, filter, .{ .id = try F(&idb, "clip_view.transient.{d}", .{h.id}), .parent = "clip_view.editor", .role = "handle", .name = "Transient (inserted)", .rect = n.rect, .visible = vis, .value = try F(&vb, "{{\"frame\":{d},\"inserted\":true}}", .{mk.frame}), .actions = "[\"drag\",\"double_click\",\"click\"]" });
            },
            .trans_det => try put(w, first, filter, .{ .id = try F(&idb, "clip_view.transient.d{d}", .{@as(i64, @bitCast(h.id))}), .parent = "clip_view.editor", .role = "handle", .name = "Transient", .rect = n.rect, .visible = vis, .value = try F(&vb, "{{\"frame\":{d},\"inserted\":false}}", .{@as(i64, @bitCast(h.id))}), .actions = "[\"drag\",\"double_click\",\"click\"]" }),
            .gain_pt => if (P.findGainPoint(p, h.id)) |l| {
                const g = p.tracks.items[l.track].gain_points.items[l.index];
                try put(w, first, filter, .{ .id = try F(&idb, "clip_view.gain_point.{d}", .{h.id}), .parent = "clip_view.editor", .role = "handle", .name = "Clip gain point", .rect = n.rect, .visible = vis, .value = try F(&vb, "{{\"frame\":{d},\"db\":{d:.1}}}", .{ g.frame, g.db }), .actions = "[\"drag\",\"double_click\"]" });
            },
            .body, .ruler, .strip, .loopbar, .start_m, .end_m, .loop_l, .loop_r, .loop_body => try put(w, first, filter, .{ .id = try F(&idb, "clip_view.{s}", .{@tagName(h.part)}), .parent = "clip_view.editor", .role = if (h.part == .body or h.part == .ruler or h.part == .strip or h.part == .loopbar) "region" else "handle", .name = @tagName(h.part), .rect = n.rect, .visible = vis, .actions = "[\"click\",\"double_click\",\"drag\",\"right_click\"]" }),
            else => {},
        }
    }
}
