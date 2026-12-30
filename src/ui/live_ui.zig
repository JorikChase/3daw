//! D117: the Arrange + Session workspace as in Jorik's Live screenshots (docs/live-layout-target.md).
//!
//! Clean-room, after the Live 12 manual (Control Bar §2/§16, Arrangement View §6: overview,
//! locators, time ruler, zoom; Mixing §18: the track's In/Out section). This module owns the
//! parts of that layout that other workspaces do not have:
//!
//! - **Control row** under the title row, Live's order: Link · Tap · tempo · nudge ∓ · signature ·
//!   metronome + its menu · global quantisation │ key and scale │ Follow · position · Play · Stop ·
//!   Arrangement Record · MIDI Overdub · Automation Arm · Back to Arrangement · Capture MIDI ·
//!   Session Record │ loop start · Punch-In · Loop · Punch-Out · loop length. The project name sits
//!   centred in the title row above it.
//! - **Locators** (row under the bar ruler): triangles with names; click jumps, drag moves,
//!   double-click renames, Delete removes the selected one; **Set** adds one at the playhead (or
//!   removes the one there), ← → jump to the previous / next locator.
//! - **Bottom strip**: the time ruler in minutes:seconds under the lanes, the grid readout over the
//!   lanes' bottom-right corner, and under the headers the zoom readout, the I/O · S · R · M view
//!   switches (live_hdr_ui) and **H** / **W** (fit height / fit width).
//! - **I/O column** of each track header: input type, input channel, Monitor In / Auto / Off and
//!   the output (Live's "Audio To"); Main shows the cue and main outputs. Return tracks get the
//!   Post / Pre switch in the mixer column.
//!
//! Every control here is one `Target.live` (kind + id + index), drawn with `v.node` and listed in
//! the MCP tree under `transport.*` (control row), `locators.*`, `arrangement.time_ruler` / `.fit_*` / `.grid` and `arrangement.track.<id>.header.*`.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const skin = @import("skin.zig");
const vw = @import("view.zig");
const av = @import("areas_view.zig");
const lh = @import("live_hdr_ui.zig");
const piano = @import("piano_ui.zig");
const ctx = @import("ctx_menu.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const M = core.project;
const tpq = core.time.ticks_per_quarter;

pub const Kind = enum(u8) {
    link,
    nudge_down,
    nudge_up,
    signature,
    metronome,
    metro_menu,
    quant,
    key_badge,
    key,
    scale,
    follow,
    overdub,
    back_to_arr,
    session_rec,
    loop_start,
    loop_len,
    // Live's view buttons at the right end of the control bar
    view_arr,
    view_sess,
    // locators
    locator,
    loc_set,
    loc_prev,
    loc_next,
    loc_row,
    // bottom strip
    time_ruler,
    fit_h,
    fit_w,
    grid,
    // track header I/O column
    in_type,
    in_ch,
    monitor,
    out,
    cue_out,
    ret_prepost,
    // browser menus (live_browser_ui): the "…" column menu, collections (Add…), a Place's menu
    br_cols,
    br_tags,
    br_place,
    /// D156: how the Plug-Ins category groups (By format / By maker / By type).
    br_group,
};

pub const Hit = struct { kind: Kind, id: Id = 0, k: u16 = 0 };

pub const State = struct {
    /// Live's Link switch where the build has no Link (the web build: a browser cannot join a
    /// Link session, no UDP multicast): the switch says so and the tempo stays local. Desktop
    /// builds with the Link SDK (D139) show `Status.link` instead (`linkOn`).
    link: bool = false,
    /// Arrange + Session view mode for clips without their own (track / clip) override:
    /// Live draws waveforms in the clip colour, so this workspace starts there (V cycles it,
    /// the project-wide mode of the other workspaces is left alone).
    view_mode: core.ViewMode = .clip_colour,
    /// The locator selected by a click (Delete removes it).
    loc_sel: Id = 0,
    /// Typed locator name (double-click).
    loc_edit: ?struct { id: Id, buf: [32]u8 = undefined, len: u8 = 0 } = null,
    /// The menu opened from a choice control (ctx_menu Panel.choice).
    menu_kind: Kind = .quant,
    menu_id: Id = 0,
};

pub const DragS = struct { kind: Kind, id: Id = 0, x0: f32, y0: f32, t0: Tick = 0, t1: Tick = 0, moved: bool = false };

pub fn on(v: *const View, L: Layout) bool {
    return L.hdr_right and lh.on(v);
}

// ------------------------------------------------------------------ control row geometry

pub const BarRects = struct {
    link: Rect,
    tap: Rect,
    tempo: Rect,
    nudge_down: Rect,
    nudge_up: Rect,
    signature: Rect,
    metronome: Rect,
    metro_menu: Rect,
    quant: Rect,
    key_badge: Rect,
    key: Rect,
    scale: Rect,
    follow: Rect,
    position: Rect,
    play: Rect,
    stop: Rect,
    record: Rect,
    overdub: Rect,
    auto: Rect,
    back: Rect,
    capture: Rect,
    session_rec: Rect,
    loop_start: Rect,
    punch_in: Rect,
    loop: Rect,
    punch_out: Rect,
    loop_len: Rect,
    view_arr: Rect,
    view_sess: Rect,
};

/// Left to right as in Live. Each control has a priority; on a narrow window the lowest go first
/// (w = 0, not drawn): loop fields, then key and scale, then Link / nudge / signature / Follow …,
/// so Play, Stop, Record, the position and the tempo always stay.
const Spec = struct { f: []const u8, w: f32, gap: f32, prio: u8, group: u8 };
const specs = [_]Spec{
    .{ .f = "link", .w = 34, .gap = 2, .prio = 3, .group = 0 },
    .{ .f = "tap", .w = 30, .gap = 2, .prio = 2, .group = 0 },
    .{ .f = "tempo", .w = 50, .gap = 2, .prio = 1, .group = 0 },
    .{ .f = "nudge_down", .w = 18, .gap = 1, .prio = 3, .group = 0 },
    .{ .f = "nudge_up", .w = 18, .gap = 2, .prio = 3, .group = 0 },
    .{ .f = "signature", .w = 40, .gap = 2, .prio = 2, .group = 0 },
    .{ .f = "metronome", .w = 26, .gap = 0, .prio = 2, .group = 0 },
    .{ .f = "metro_menu", .w = 12, .gap = 2, .prio = 3, .group = 0 },
    .{ .f = "quant", .w = 50, .gap = 0, .prio = 2, .group = 0 },
    .{ .f = "key_badge", .w = 20, .gap = 2, .prio = 4, .group = 1 },
    .{ .f = "key", .w = 52, .gap = 2, .prio = 4, .group = 1 },
    .{ .f = "scale", .w = 76, .gap = 0, .prio = 4, .group = 1 },
    .{ .f = "follow", .w = 22, .gap = 2, .prio = 3, .group = 2 },
    .{ .f = "position", .w = 70, .gap = 6, .prio = 1, .group = 2 },
    .{ .f = "play", .w = 24, .gap = 2, .prio = 1, .group = 2 },
    .{ .f = "stop", .w = 24, .gap = 2, .prio = 1, .group = 2 },
    .{ .f = "record", .w = 24, .gap = 6, .prio = 1, .group = 2 },
    .{ .f = "overdub", .w = 22, .gap = 2, .prio = 3, .group = 2 },
    .{ .f = "auto", .w = 22, .gap = 2, .prio = 2, .group = 2 },
    .{ .f = "back", .w = 22, .gap = 2, .prio = 3, .group = 2 },
    .{ .f = "capture", .w = 22, .gap = 2, .prio = 2, .group = 2 },
    .{ .f = "session_rec", .w = 22, .gap = 0, .prio = 3, .group = 2 },
    .{ .f = "loop_start", .w = 62, .gap = 2, .prio = 5, .group = 3 },
    .{ .f = "punch_in", .w = 18, .gap = 2, .prio = 2, .group = 3 },
    .{ .f = "loop", .w = 22, .gap = 2, .prio = 1, .group = 3 },
    .{ .f = "punch_out", .w = 18, .gap = 2, .prio = 2, .group = 3 },
    .{ .f = "loop_len", .w = 62, .gap = 10, .prio = 5, .group = 3 },
    // Live: the Arrangement / Session view buttons at the right end (they always stay)
    .{ .f = "view_arr", .w = 22, .gap = 1, .prio = 1, .group = 3 },
    .{ .f = "view_sess", .w = 22, .gap = 0, .prio = 1, .group = 3 },
};
const group_gap: f32 = 14;

pub fn barRects(L: Layout) BarRects {
    const b = L.live_bar;
    const h: f32 = 20;
    const y = b.y + @round((b.h - h) / 2);
    const avail = b.w - 16;
    // the highest priority that still fits
    var keep: u8 = 5;
    while (keep > 1) : (keep -= 1) {
        var tot: f32 = 3 * group_gap;
        for (specs) |sp| if (sp.prio <= keep) {
            tot += sp.w + sp.gap;
        };
        if (tot <= avail) break;
    }
    var gw: [4]f32 = @splat(0);
    for (specs) |sp| if (sp.prio <= keep) {
        gw[sp.group] += sp.w + sp.gap;
    };
    // group starts: tempo from the left, loop from the right, key after tempo, transport centred
    // in what is left (Live's layout)
    var gx: [4]f32 = undefined;
    gx[0] = b.x + 8;
    gx[3] = b.x + b.w - 8 - gw[3];
    gx[1] = gx[0] + gw[0] + (if (gw[1] > 0) group_gap else 0);
    const t_lo = gx[1] + gw[1] + group_gap;
    const t_hi = gx[3] - group_gap - gw[2];
    gx[2] = if (t_hi > t_lo) @max(t_lo, @min(t_hi, b.x + (b.w - gw[2]) / 2)) else t_lo;
    var r: BarRects = undefined;
    var xs = gx;
    inline for (specs) |sp| {
        if (sp.prio <= keep) {
            @field(r, sp.f) = .{ .x = xs[sp.group], .y = y, .w = sp.w, .h = h };
            xs[sp.group] += sp.w + sp.gap;
        } else @field(r, sp.f) = .{ .x = xs[sp.group], .y = y, .w = 0, .h = 0 };
    }
    return r;
}

/// The project name, centred in the title row (Live shows the Set's name there).
/// Centred on the window like Live's (D122: no workspace tabs share the row any more).
pub fn titleRect(e: *const draw.Emitter, L: Layout, name: []const u8) Rect {
    const w = @min(e.measure(.xs_medium, name) + 8, @max(0, L.top.w * 0.3));
    var x = L.top.x + (L.top.w - w) / 2;
    const right = L.top.x + L.top.w;
    if (x + w > right) x = @max(L.top.x + L.lead + 8, (L.top.x + L.lead + right - w) / 2);
    return .{ .x = x, .y = L.top.y, .w = w, .h = L.top.h };
}

// ------------------------------------------------------------------ labels

pub const key_names = [12][]const u8{ "C", "C#/Db", "D", "D#/Eb", "E", "F", "F#/Gb", "G", "G#/Ab", "A", "A#/Bb", "B" };

pub fn scaleName(m: piano.ScaleMode) []const u8 {
    return switch (m) {
        .off => "Chromatic",
        .major => "Major",
        .minor => "Minor",
        .dorian => "Dorian",
        .mixolydian => "Mixolydian",
        .harmonic_minor => "Harmonic Minor",
        .pentatonic_major => "Major Pentatonic",
        .pentatonic_minor => "Minor Pentatonic",
        .blues => "Blues",
    };
}

pub const quants = [_]struct { q: M.session.Quant, label: []const u8 }{
    .{ .q = .none, .label = "None" },
    .{ .q = .bars_8, .label = "8 Bars" },
    .{ .q = .bars_4, .label = "4 Bars" },
    .{ .q = .bars_2, .label = "2 Bars" },
    .{ .q = .bar_1, .label = "1 Bar" },
    .{ .q = .half, .label = "1/2" },
    .{ .q = .quarter, .label = "1/4" },
    .{ .q = .eighth, .label = "1/8" },
    .{ .q = .sixteenth, .label = "1/16" },
    .{ .q = .thirtysecond, .label = "1/32" },
};

pub fn quantLabel(q: M.session.Quant) []const u8 {
    for (quants) |x| if (x.q == q) return x.label;
    return "1 Bar";
}

/// "3. 1. 1" (a position) or "4. 0. 0" (a length: bars.beats.sixteenths from 0).
pub fn bbsText(buf: []u8, t: Tick, bpb: u8, length: bool) []const u8 {
    if (length) {
        const six = @divTrunc(tpq, 4);
        const bar = tpq * @as(Tick, bpb);
        const tt = @max(t, 0);
        return std.fmt.bufPrint(buf, "{d}. {d}. {d}", .{ @divTrunc(tt, bar), @divTrunc(@mod(tt, bar), tpq), @divTrunc(@mod(tt, tpq), six) }) catch "";
    }
    const b = core.time.toBbs(t, bpb);
    return std.fmt.bufPrint(buf, "{d}. {d}. {d}", .{ b.bar, b.beat, b.six }) catch "";
}

/// Seconds of song time at tick `t` (one tempo per project).
pub fn seconds(p: *const core.Project, t: Tick) f64 {
    return @as(f64, @floatFromInt(t)) / @as(f64, @floatFromInt(tpq)) * 60.0 / p.tempo_bpm;
}

pub fn tickAtSeconds(p: *const core.Project, s: f64) Tick {
    return core.time.quarters(s * p.tempo_bpm / 60.0);
}

pub fn mmss(buf: []u8, s: f64) []const u8 {
    const si: u64 = @intFromFloat(@floor(@max(0, s) + 1e-6));
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ si / 60, si % 60 }) catch "";
}

// ------------------------------------------------------------------ drawing helpers

fn field(v: *View, e: *draw.Emitter, r: Rect, label: []const u8, lit: bool, clip: Rect) void {
    const t = &v.tok;
    e.rect(r, if (lit) t.accent else t.surface_inset, t.radius_sm, clip);
    const tw = e.measure(.micro, label);
    vw.textFit(e, .micro, label, r.x + @max(3, (r.w - tw) / 2), r.y + r.h / 2 + 3.5, if (lit) vw.inkOn(t, t.accent) else t.text_primary, r.w - 4, r.intersect(clip));
}

/// A dropdown field: text left, a small ▾ right.
fn drop(v: *View, e: *draw.Emitter, r: Rect, label: []const u8, clip: Rect) void {
    const t = &v.tok;
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    vw.textFit(e, .micro, label, r.x + 3, r.y + r.h / 2 + 3.5, t.text_primary, r.w - 13, r.intersect(clip));
    caret(e, r, t.text_secondary, clip);
}

fn caret(e: *draw.Emitter, r: Rect, col: tk.Rgba, clip: Rect) void {
    const cx = r.x + r.w - 7;
    const cy = r.y + r.h / 2 - 1;
    e.rect(.{ .x = cx - 3, .y = cy, .w = 6, .h = 1 }, col, 0, clip);
    e.rect(.{ .x = cx - 2, .y = cy + 1, .w = 4, .h = 1 }, col, 0, clip);
    e.rect(.{ .x = cx - 1, .y = cy + 2, .w = 2, .h = 1 }, col, 0, clip);
}

fn nodeIf(v: *View, target: vw.Target, r: Rect, clip: Rect) void {
    if (r.w > 0 and r.h > 0) v.node(target, r, clip);
}

fn hit(v: *View, kind: Kind, id: Id, k: u16, r: Rect, clip: Rect) void {
    if (r.w <= 0 or r.h <= 0) return;
    v.node(.{ .live = .{ .kind = kind, .id = id, .k = k } }, r, clip);
}

fn glyphTriangleDown(e: *draw.Emitter, cx: f32, top: f32, w: f32, col: tk.Rgba, clip: Rect) void {
    var k: f32 = 0;
    while (k < w / 2) : (k += 1) e.rect(.{ .x = cx - w / 2 + k, .y = top + k, .w = w - 2 * k, .h = 1 }, col, 0, clip);
}

// ------------------------------------------------------------------ control row

/// Draws the title row's name and the whole control row (called from View.emitTransport).
pub fn emitBar(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    const s = v.status;
    const b = L.live_bar;
    e.rect(b, t.surface_panel, 0, full);
    e.rect(.{ .x = b.x, .y = b.y + b.h - 1, .w = b.w, .h = 1 }, t.line_divider, 0, full);
    // the project name centred above the control row (yields cleanly when narrow, D202)
    const tr = vw.topbar_nav.safeTitleRect(v, e, L, p.name.slice());
    if (tr.w > 16) vw.textFit(e, .xs_medium, p.name.slice(), tr.x + 4, tr.y + tr.h / 2 + 4, t.text_primary, tr.w - 8, full);
    const R = barRects(L);
    var buf: [48]u8 = undefined;
    // tempo cluster
    var lb: [16]u8 = undefined;
    v.button(e, R.link, linkLabel(v, &lb), linkOn(v), t.accent, R.link);
    hit(v, .link, 0, 0, R.link, R.link);
    v.button(e, R.tap, "Tap", v.pressed == .tap_tempo, t.accent, R.tap);
    nodeIf(v, .tap_tempo, R.tap, R.tap);
    field(v, e, R.tempo, std.fmt.bufPrint(&buf, "{d:.2}", .{p.tempo_bpm}) catch "", false, R.tempo);
    nodeIf(v, .tempo, R.tempo, R.tempo);
    v.button(e, R.nudge_down, "", s.nudge < 0, t.accent, R.nudge_down);
    nudgeGlyph(e, R.nudge_down, false, if (s.nudge < 0) vw.inkOn(t, t.accent) else t.text_secondary, R.nudge_down);
    hit(v, .nudge_down, 0, 0, R.nudge_down, R.nudge_down);
    v.button(e, R.nudge_up, "", s.nudge > 0, t.accent, R.nudge_up);
    nudgeGlyph(e, R.nudge_up, true, if (s.nudge > 0) vw.inkOn(t, t.accent) else t.text_secondary, R.nudge_up);
    hit(v, .nudge_up, 0, 0, R.nudge_up, R.nudge_up);
    field(v, e, R.signature, std.fmt.bufPrint(&buf, "{d} / 4", .{p.beats_per_bar}) catch "", false, R.signature);
    hit(v, .signature, 0, 0, R.signature, R.signature);
    v.button(e, R.metronome, "", s.metronome, t.accent, R.metronome);
    { // two dots, Live's metronome glyph
        const c = if (s.metronome) vw.inkOn(t, t.accent) else t.text_secondary;
        const cy = R.metronome.y + R.metronome.h / 2 - 3;
        e.rect(.{ .x = R.metronome.x + 5, .y = cy, .w = 6, .h = 6 }, c, 3, R.metronome);
        e.rect(.{ .x = R.metronome.x + 14, .y = cy, .w = 6, .h = 6 }, c, 3, R.metronome);
    }
    nodeIf(v, .{ .live = .{ .kind = .metronome } }, R.metronome, R.metronome);
    v.button(e, R.metro_menu, "", false, t.accent, R.metro_menu);
    caret(e, .{ .x = R.metro_menu.x + 1, .y = R.metro_menu.y, .w = R.metro_menu.w, .h = R.metro_menu.h }, t.text_secondary, R.metro_menu);
    hit(v, .metro_menu, 0, 0, R.metro_menu, R.metro_menu);
    drop(v, e, R.quant, quantLabel(p.launch_quant), R.quant);
    hit(v, .quant, 0, 0, R.quant, R.quant);
    // key and scale (the piano roll's scale; the badge lights while scale awareness is on)
    const aware = v.pr.mode != .off;
    e.rect(R.key_badge, if (aware) t.presence[3] else t.surface_hover, t.radius_sm, R.key_badge);
    e.text(.micro, "b#", R.key_badge.x + 4, R.key_badge.y + 13.5, if (aware) vw.inkOn(t, t.presence[3]) else t.text_secondary, R.key_badge);
    hit(v, .key_badge, 0, 0, R.key_badge, R.key_badge);
    drop(v, e, R.key, key_names[v.pr.root % 12], R.key);
    hit(v, .key, 0, 0, R.key, R.key);
    drop(v, e, R.scale, scaleName(v.pr.mode), R.scale);
    hit(v, .scale, 0, 0, R.scale, R.scale);
    // transport
    const follow = v.arr.follow;
    v.button(e, R.follow, "", follow, t.accent, R.follow);
    followGlyph(e, R.follow, if (follow) vw.inkOn(t, t.accent) else t.text_secondary, R.follow);
    hit(v, .follow, 0, 0, R.follow, R.follow);
    field(v, e, R.position, bbsText(&buf, s.playhead, p.beats_per_bar, false), false, R.position);
    nodeIf(v, .position, R.position, R.position);
    e.rect(R.play, if (s.playing) t.state_play else t.surface_hover, t.radius_sm, R.play);
    e.triangle(.{ .x = R.play.x + 8, .y = R.play.y + 4, .w = 9, .h = 12 }, if (s.playing) vw.inkOn(t, t.state_play) else t.state_play, R.play);
    nodeIf(v, .play, R.play, R.play);
    e.rect(R.stop, t.surface_hover, t.radius_sm, R.stop);
    e.rect(.{ .x = R.stop.x + 7, .y = R.stop.y + 5, .w = 10, .h = 10 }, t.text_primary, 1, R.stop);
    nodeIf(v, .stop, R.stop, R.stop);
    e.rect(R.record, if (s.recording) t.state_record else t.surface_hover, t.radius_sm, R.record);
    e.rect(.{ .x = R.record.x + 6, .y = R.record.y + 4, .w = 12, .h = 12 }, if (s.recording) vw.inkOn(t, t.state_record) else t.text_secondary, 6, R.record);
    nodeIf(v, .record, R.record, R.record);
    v.button(e, R.overdub, "+", s.overdub, t.accent, R.overdub);
    hit(v, .overdub, 0, 0, R.overdub, R.overdub);
    v.button(e, R.auto, "", s.auto_record, t.accent, R.auto);
    autoGlyph(e, R.auto, if (s.auto_record) vw.inkOn(t, t.accent) else t.text_secondary, R.auto);
    nodeIf(v, .auto_record, R.auto, R.auto);
    // Live lights Back to Arrangement while a track plays the session instead of its arrangement
    const overridden = for (s.meters) |m| {
        if (m.sess.on) break true;
    } else false;
    v.button(e, R.back, "", overridden, t.state_play, R.back);
    backGlyph(e, R.back, if (overridden) vw.inkOn(t, t.state_play) else t.text_secondary, R.back);
    hit(v, .back_to_arr, 0, 0, R.back, R.back);
    v.button(e, R.capture, "", false, t.accent, R.capture);
    vw.captureIcon(e, R.capture, t.text_secondary, R.capture);
    nodeIf(v, .capture_midi, R.capture, R.capture);
    v.button(e, R.session_rec, "", s.slot_rec_track != 0, t.state_record, R.session_rec);
    {
        const c = if (s.slot_rec_track != 0) vw.inkOn(t, t.state_record) else t.text_secondary;
        const r = R.session_rec;
        const d: f32 = 10;
        e.rect(.{ .x = r.x + (r.w - d) / 2, .y = r.y + (r.h - d) / 2, .w = d, .h = d }, c, d / 2, R.session_rec);
        e.rect(.{ .x = r.x + (r.w - d) / 2 + 1.5, .y = r.y + (r.h - d) / 2 + 1.5, .w = d - 3, .h = d - 3 }, if (s.slot_rec_track != 0) t.state_record else t.surface_hover, (d - 3) / 2, R.session_rec);
    }
    hit(v, .session_rec, 0, 0, R.session_rec, R.session_rec);
    // loop / punch
    field(v, e, R.loop_start, bbsText(&buf, s.loop_start, p.beats_per_bar, false), false, R.loop_start);
    hit(v, .loop_start, 0, 0, R.loop_start, R.loop_start);
    v.button(e, R.punch_in, "", s.punch_in, t.state_record, R.punch_in);
    vw.punchIcon(e, R.punch_in, true, if (s.punch_in) vw.inkOn(t, t.state_record) else t.text_secondary, R.punch_in);
    nodeIf(v, .punch_in_toggle, R.punch_in, R.punch_in);
    v.button(e, R.loop, "", s.loop_on, t.accent, R.loop);
    loopGlyph(e, R.loop, if (s.loop_on) vw.inkOn(t, t.accent) else t.text_secondary, R.loop);
    nodeIf(v, .loop_toggle, R.loop, R.loop);
    v.button(e, R.punch_out, "", s.punch_out, t.state_record, R.punch_out);
    vw.punchIcon(e, R.punch_out, false, if (s.punch_out) vw.inkOn(t, t.state_record) else t.text_secondary, R.punch_out);
    nodeIf(v, .punch_out_toggle, R.punch_out, R.punch_out);
    field(v, e, R.loop_len, bbsText(&buf, s.loop_end - s.loop_start, p.beats_per_bar, true), false, R.loop_len);
    hit(v, .loop_len, 0, 0, R.loop_len, R.loop_len);
    // view buttons: the lit one is the view the main area shows
    if (av.mainView(v)) |mv| {
        const arr_on = mv == .arrangement;
        v.button(e, R.view_arr, "", arr_on, t.accent, R.view_arr);
        viewGlyph(e, R.view_arr, false, if (arr_on) vw.inkOn(t, t.accent) else t.text_secondary, R.view_arr);
        hit(v, .view_arr, 0, 0, R.view_arr, R.view_arr);
        v.button(e, R.view_sess, "", !arr_on, t.accent, R.view_sess);
        viewGlyph(e, R.view_sess, true, if (!arr_on) vw.inkOn(t, t.accent) else t.text_secondary, R.view_sess);
        hit(v, .view_sess, 0, 0, R.view_sess, R.view_sess);
    }
}

/// Live's view buttons: Session = three columns, Arrangement = three rows.
fn viewGlyph(e: *draw.Emitter, r: Rect, session: bool, col: tk.Rgba, clip: Rect) void {
    for (0..3) |k| {
        const f: f32 = @floatFromInt(k);
        if (session) {
            e.rect(.{ .x = r.x + 6 + f * 4, .y = r.y + 5, .w = 2, .h = r.h - 10 }, col, 0, clip);
        } else e.rect(.{ .x = r.x + 5, .y = r.y + 6 + f * 3.5, .w = r.w - 10, .h = 2 }, col, 0, clip);
    }
}

fn nudgeGlyph(e: *draw.Emitter, r: Rect, up: bool, col: tk.Rgba, clip: Rect) void {
    // Live's nudge buttons: three bars, closer together towards the direction
    const gaps = if (up) [_]f32{ 0, 4, 7 } else [_]f32{ 0, 3, 7 };
    for (gaps) |g| e.rect(.{ .x = r.x + 5 + g, .y = r.y + 5, .w = 1.5, .h = r.h - 10 }, col, 0, clip);
}

fn followGlyph(e: *draw.Emitter, r: Rect, col: tk.Rgba, clip: Rect) void {
    const cy = r.y + r.h / 2;
    e.rect(.{ .x = r.x + 4, .y = cy - 0.5, .w = 9, .h = 1.5 }, col, 0, clip);
    e.triangle(.{ .x = r.x + 12, .y = cy - 4, .w = 5, .h = 8 }, col, clip);
    e.rect(.{ .x = r.x + r.w - 4, .y = cy - 0.5, .w = 1.5, .h = 1.5 }, col, 0, clip);
}

fn autoGlyph(e: *draw.Emitter, r: Rect, col: tk.Rgba, clip: Rect) void {
    // an envelope with two breakpoints
    const y0 = r.y + r.h - 6;
    const y1 = r.y + 6;
    e.segment(r.x + 4, y0, r.x + 9, y1, 1.4, col, clip);
    e.segment(r.x + 9, y1, r.x + 14, y0, 1.4, col, clip);
    e.segment(r.x + 14, y0, r.x + r.w - 4, y1, 1.4, col, clip);
    e.rect(.{ .x = r.x + 8, .y = y1 - 1.5, .w = 3, .h = 3 }, col, 1.5, clip);
    e.rect(.{ .x = r.x + 13, .y = y0 - 1.5, .w = 3, .h = 3 }, col, 1.5, clip);
}

fn backGlyph(e: *draw.Emitter, r: Rect, col: tk.Rgba, clip: Rect) void {
    const cy = r.y + r.h / 2;
    e.rect(.{ .x = r.x + 8, .y = cy - 0.75, .w = r.w - 13, .h = 1.5 }, col, 0, clip);
    e.segment(r.x + 5, cy, r.x + 9, cy - 4, 1.5, col, clip);
    e.segment(r.x + 5, cy, r.x + 9, cy + 4, 1.5, col, clip);
}

fn loopGlyph(e: *draw.Emitter, r: Rect, col: tk.Rgba, clip: Rect) void {
    const x0 = r.x + 5;
    const x1 = r.x + r.w - 5;
    const y0 = r.y + 5;
    const y1 = r.y + r.h - 6;
    e.rect(.{ .x = x0, .y = y0, .w = x1 - x0, .h = 1.5 }, col, 0, clip);
    e.rect(.{ .x = x0, .y = y0, .w = 1.5, .h = y1 - y0 }, col, 0, clip);
    e.rect(.{ .x = x1 - 1.5, .y = y0, .w = 1.5, .h = y1 - y0 - 3 }, col, 0, clip);
    e.rect(.{ .x = x0 + 4, .y = y1, .w = x1 - x0 - 4, .h = 1.5 }, col, 0, clip);
    e.segment(x0 + 2, y1 + 0.75, x0 + 5, y1 - 2.5, 1.4, col, clip);
    e.segment(x0 + 2, y1 + 0.75, x0 + 5, y1 + 3.5, 1.4, col, clip);
}

// ------------------------------------------------------------------ locators

/// The "Set · ← →" cluster above the header column, right of the bar ruler.
pub fn cornerRects(L: Layout) struct { set: Rect, prev: Rect, next: Rect } {
    const x = L.headers.x + 6;
    const y = L.ruler.y + 3;
    return .{
        .set = .{ .x = x, .y = y, .w = 34, .h = 16 },
        .prev = .{ .x = x, .y = L.locators.y + 1, .w = 16, .h = 15 },
        .next = .{ .x = x + 18, .y = L.locators.y + 1, .w = 16, .h = 15 },
    };
}

pub fn locatorRect(v: *const View, L: Layout, e: *const draw.Emitter, l: M.Locator, next_x: f32) Rect {
    const x = v.tickToX(L, l.tick);
    const want = 12 + e.measure(.micro, l.name.slice()) + 4;
    return .{ .x = x, .y = L.locators.y + 2, .w = @max(10, @min(want, next_x - x - 2)), .h = L.locators.h - 4 };
}

/// The locator under the playhead (Set removes it), within half a sixteenth.
pub fn locatorAt(p: *const core.Project, t: Tick) ?usize {
    for (p.locators.items, 0..) |l, k| if (@abs(l.tick - t) <= @divTrunc(tpq, 8)) return k;
    return null;
}

pub fn emitLocators(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    if (L.locators.h <= 0) return;
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    const row = L.locators;
    e.rect(.{ .x = L.arr.x, .y = row.y, .w = L.arr.w, .h = row.h }, t.surface_panel, 0, full);
    e.rect(.{ .x = L.arr.x, .y = row.y + row.h - 1, .w = L.arr.w, .h = 1 }, t.line_divider, 0, full);
    hit(v, .loc_row, 0, 0, row, row);
    const n = p.locators.items.len;
    for (p.locators.items, 0..) |l, k| {
        const nx = if (k + 1 < n) v.tickToX(L, p.locators.items[k + 1].tick) else row.x + row.w + 400;
        const r = locatorRect(v, L, e, l, nx);
        if (r.x > row.x + row.w or r.x + r.w < row.x - 200) continue;
        const sel = v.lv.loc_sel == l.id;
        const col = if (sel) t.accent else t.text_secondary;
        // Live's locator: a right-pointing triangle at its position, the name after it
        e.triangle(.{ .x = r.x, .y = r.y + 1, .w = 8, .h = r.h - 2 }, col, row);
        var name: []const u8 = l.name.slice();
        var eb: [40]u8 = undefined;
        if (v.lv.loc_edit) |ed| if (ed.id == l.id) {
            name = std.fmt.bufPrint(&eb, "{s}\u{2502}", .{ed.buf[0..ed.len]}) catch name;
        };
        vw.textFit(e, .micro, name, r.x + 11, r.y + r.h / 2 + 3.5, if (sel) t.text_primary else t.text_secondary, r.w - 12, r.intersect(row));
        hit(v, .locator, l.id, @intCast(k), r, row);
        // its line through the lanes (Live draws locators as lines in the arrangement)
        e.rect(.{ .x = r.x, .y = L.lanes.y, .w = 1 / v.scale, .h = L.lanes.h - lh.reserve(v, L) }, tk.withAlpha(t.text_dim, 110), 0, L.lanes);
    }
    // Set, ← → above the header column
    const cr = cornerRects(L);
    const corner = Rect{ .x = L.headers.x, .y = L.ruler.y, .w = L.headers.w, .h = L.ruler.h + L.locators.h };
    e.rect(corner, t.surface_panel, 0, full);
    e.rect(.{ .x = corner.x, .y = corner.y, .w = 1, .h = corner.h }, t.line_divider, 0, full);
    const at_loc = locatorAt(p, v.status.playhead) != null;
    v.button(e, cr.set, if (at_loc) "Del" else "Set", false, t.accent, corner);
    hit(v, .loc_set, 0, 0, cr.set, corner);
    v.button(e, cr.prev, "", false, t.accent, corner);
    chevron(e, cr.prev, false, t.text_secondary, corner);
    hit(v, .loc_prev, 0, 0, cr.prev, corner);
    v.button(e, cr.next, "", false, t.accent, corner);
    chevron(e, cr.next, true, t.text_secondary, corner);
    hit(v, .loc_next, 0, 0, cr.next, corner);
}

fn chevron(e: *draw.Emitter, r: Rect, right: bool, col: tk.Rgba, clip: Rect) void {
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const d: f32 = if (right) 2 else -2;
    e.segment(cx - d, cy - 3.5, cx + d, cy, 1.5, col, clip);
    e.segment(cx + d, cy, cx - d, cy + 3.5, 1.5, col, clip);
}

fn jumpLocator(v: *View, p: *const core.Project, dir: i8) void {
    const ph = v.status.playhead;
    var best: ?M.Locator = null;
    for (p.locators.items) |l| {
        if (dir > 0 and l.tick > ph + 1 and (best == null or l.tick < best.?.tick)) best = l;
        if (dir < 0 and l.tick < ph - 1 and (best == null or l.tick > best.?.tick)) best = l;
    }
    if (best) |l| {
        v.req(.{ .transport = .{ .locate = l.tick } });
        v.lv.loc_sel = l.id;
        av.say(v, "Locator {s}", .{l.name.slice()});
    } else av.say(v, "No {s} locator", .{if (dir > 0) "next" else "previous"});
}

/// Live's Set button: add a locator at the playhead, or delete the one there.
pub fn setLocator(v: *View, p: *const core.Project) void {
    const ph = v.status.playhead;
    if (locatorAt(p, ph)) |k| {
        v.edit(.{ .remove_locator = .{ .locator = p.locators.items[k].id } }, 0);
        v.lv.loc_sel = 0;
        return;
    }
    var nb: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "{d}", .{p.locators.items.len + 1}) catch "";
    v.edit(.{ .add_locator = .{ .tick = @max(0, ph), .name = core.Name.from(name) } }, 0);
}

// ------------------------------------------------------------------ bottom strip

pub fn stripRect(v: *const View, L: Layout) Rect {
    const h = lh.bar_h;
    _ = v;
    return .{ .x = L.arr.x, .y = L.arr.y + L.arr.h - h, .w = L.arr.w, .h = h };
}

pub fn fitRects(L: Layout) struct { h: Rect, w: Rect, zoom: Rect } {
    const y = L.arr.y + L.arr.h - lh.bar_h + 3;
    const r = L.headers.x + L.headers.w - 6;
    return .{
        .w = .{ .x = r - 16, .y = y, .w = 16, .h = lh.bar_h - 6 },
        .h = .{ .x = r - 34, .y = y, .w = 16, .h = lh.bar_h - 6 },
        .zoom = .{ .x = L.headers.x + 6, .y = y, .w = 40, .h = lh.bar_h - 6 },
    };
}

/// Seconds between labelled ticks so labels are at least `min_px` apart.
pub fn timeStep(pt_per_sec: f32, min_px: f32) f64 {
    const steps = [_]f64{ 1, 2, 5, 10, 15, 20, 30, 60, 120, 300, 600 };
    for (steps) |s| if (@as(f32, @floatCast(s)) * pt_per_sec >= min_px) return s;
    return 1200;
}

pub fn emitBottom(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    if (!v.lh.docking) return;
    const t = &v.tok;
    const s = stripRect(v, L);
    const lanes = Rect{ .x = L.lanes.x, .y = s.y, .w = L.lanes.w, .h = s.h };
    e.rect(lanes, t.surface_panel, 0, L.arr);
    e.rect(.{ .x = lanes.x, .y = s.y, .w = lanes.w, .h = 1 }, t.line_divider, 0, L.arr);
    hit(v, .time_ruler, 0, 0, lanes, lanes);
    // minutes:seconds under the lanes
    const pt_per_sec: f32 = v.ppq * @as(f32, @floatCast(p.tempo_bpm / 60.0));
    if (pt_per_sec > 0) {
        const step = timeStep(pt_per_sec, 56);
        const s0 = seconds(p, v.xToTick(L, lanes.x));
        var k: f64 = @floor(@max(0, s0) / step);
        var buf: [16]u8 = undefined;
        while (true) : (k += 1) {
            const x = v.tickToX(L, tickAtSeconds(p, k * step));
            if (x > lanes.x + lanes.w) break;
            e.rect(.{ .x = x, .y = s.y + 1, .w = 1, .h = 6 }, t.text_dim, 0, lanes);
            e.text(.micro, mmss(&buf, k * step), x + 3, s.y + 14, t.text_secondary, lanes);
        }
        const px = v.tickToX(L, v.status.playhead);
        e.triangle(.{ .x = px - 4, .y = s.y + 1, .w = 8, .h = 5 }, t.accent, lanes);
    }
    // grid readout over the lanes' bottom-right corner (Live: "2/1" in the arrangement)
    {
        var gb: [16]u8 = undefined;
        const g = gridLabel(&gb, v, p);
        const gw = e.measure(.sm, g);
        const gr = Rect{ .x = lanes.x + lanes.w - gw - 12, .y = s.y - 20, .w = gw + 8, .h = 18 };
        e.text(.sm, g, gr.x + 4, gr.y + 14, tk.withAlpha(t.text_secondary, 170), L.lanes);
        hit(v, .grid, 0, 0, gr, L.lanes); // a readout (Live's); a click steps the grid wider / narrower
    }
    // header column: zoom readout, view switches (live_hdr), H W
    const F = fitRects(L);
    var zb: [16]u8 = undefined;
    const z = std.fmt.bufPrint(&zb, "{d:.2}x", .{v.ppq / 20.0}) catch "";
    e.rect(F.zoom, t.surface_inset, t.radius_sm, L.arr);
    e.text(.micro, z, F.zoom.x + 4, F.zoom.y + 10.5, t.text_secondary, F.zoom);
    v.button(e, F.h, "H", false, t.accent, L.arr);
    hit(v, .fit_h, 0, 0, F.h, L.arr);
    v.button(e, F.w, "W", false, t.accent, L.arr);
    hit(v, .fit_w, 0, 0, F.w, L.arr);
}

pub fn gridLabel(buf: []u8, v: *const View, p: *const core.Project) []const u8 {
    const g = vw.arrsel.gridTicks(v, p.beats_per_bar);
    const bar = tpq * @as(Tick, p.beats_per_bar);
    if (g >= bar) return std.fmt.bufPrint(buf, "{d}/1", .{@divTrunc(g, bar)}) catch "";
    // fractions of a whole note (Live: 1/4, 1/8, 1/16 …)
    const whole = tpq * 4;
    return std.fmt.bufPrint(buf, "1/{d}", .{@divTrunc(whole, @max(1, g))}) catch "";
}

// ------------------------------------------------------------------ I/O column

pub fn inTypeLabel(p: *const core.Project, tr: *const M.Track) []const u8 {
    _ = p;
    return switch (tr.role) {
        .ret, .main, .group => "",
        .fx_layer => "FX Layer",
        .normal => if (tr.kind == .midi) (if (tr.midi_in_device.len > 0) tr.midi_in_device.slice() else "All Ins") else "Ext. In",
    };
}

pub fn emitIo(v: *View, e: *draw.Emitter, p: *const core.Project, tr: *const M.Track, row: Rect, io: Rect, clip: Rect) void {
    if (io.w <= 0) return;
    const t = &v.tok;
    const c = io.intersect(clip);
    e.rect(io, t.surface_panel, 0, clip);
    const x = io.x + 3;
    const w = io.w - 6;
    const fh: f32 = 13;
    var buf: [32]u8 = undefined;
    const rows = [_]f32{ row.y + 4, row.y + 19, row.y + 34, row.y + 49 };
    switch (tr.role) {
        .main => { // cue out, main out (Live: "1/2 ▾" twice)
            const r0 = Rect{ .x = x, .y = rows[0], .w = w, .h = fh };
            drop(v, e, r0, "Cue 1/2", c);
            hit(v, .cue_out, tr.id, 0, r0, c);
            const r1 = Rect{ .x = x, .y = rows[1], .w = w, .h = fh };
            const pair = v.status.audio.out_pair;
            drop(v, e, r1, std.fmt.bufPrint(&buf, "{d}/{d}", .{ pair * 2 + 1, pair * 2 + 2 }) catch "", c);
            hit(v, .out, tr.id, 0, r1, c);
            return;
        },
        .normal => {
            const r0 = Rect{ .x = x, .y = rows[0], .w = w, .h = fh };
            drop(v, e, r0, inTypeLabel(p, tr), c);
            hit(v, .in_type, tr.id, 0, r0, c);
            const r1 = Rect{ .x = x, .y = rows[1], .w = w, .h = fh };
            const ch: []const u8 = if (tr.kind == .midi)
                (if (tr.midi_in_channel == 0) "All Ch" else std.fmt.bufPrint(&buf, "Ch. {d}", .{tr.midi_in_channel}) catch "")
            else
                std.fmt.bufPrint(&buf, "{d}", .{@as(u32, tr.input) + 1}) catch "";
            drop(v, e, r1, ch, c);
            hit(v, .in_ch, tr.id, 0, r1, c);
            const labels = [_][]const u8{ "In", "Auto", "Off" };
            // each switch as wide as its word needs: "Auto" in a third of the column was cut
            const share = [_]f32{ 0.28, 0.42, 0.30 };
            var mx = x;
            for (labels, 0..) |lab, k| {
                const mw = (w - 2) * share[k];
                const r = Rect{ .x = mx, .y = rows[2], .w = mw, .h = fh };
                mx += mw + 1;
                const lit = @intFromEnum(tr.monitor) == k;
                const on_c = if (k == 0) t.state_warn else t.accent;
                if (skin.framed(t) and !t.look.aeroOn()) skin.keyAs(e, t, r, lab, lit, on_c, true, c) else v.button(e, r, lab, lit, on_c, c);
                hit(v, .monitor, tr.id, @intCast(k), r, c);
            }
        },
        .fx_layer => {
            const r0 = Rect{ .x = x, .y = rows[0], .w = w, .h = fh };
            var sb: [24]u8 = undefined;
            const li = p.trackIndex(tr.id) orelse 0;
            drop(v, e, r0, @import("fx_layer_ui.zig").scopeLabel(p, li, &sb), c);
            v.node(.{ .fx = .{ .scope = tr.id } }, r0, c);
            return;
        },
        else => {},
    }
    const r3 = Rect{ .x = x, .y = if (tr.role == .normal) rows[3] else rows[0], .w = w, .h = fh };
    drop(v, e, r3, lh.outputName(p, tr), c);
    hit(v, .out, tr.id, 0, r3, c);
}

/// Return tracks: Live's Post / Pre switch (where its sends are tapped, for every track).
pub fn retPre(p: *const core.Project, ret: Id) bool {
    var any = false;
    for (p.tracks.items) |*tr| for (tr.sends) |sd| if (sd.target == ret) {
        if (!sd.pre) return false;
        any = true;
    };
    return any;
}

// ------------------------------------------------------------------ menus

/// The items of the choice menu for `kind` (ctx_menu Panel.choice, always a list).
pub fn buildChoice(v: *View, s: *ctx.State) void {
    switch (v.lv.menu_kind) {
        .br_cols, .br_tags, .br_place, .br_group => return @import("live_browser_ui.zig").buildChoice(v, s, v.lv.menu_kind),
        else => {},
    }
    const p = v.project orelse return;
    const id = v.lv.menu_id;
    const top = ctx.nil;
    var buf: [40]u8 = undefined;
    switch (v.lv.menu_kind) {
        .signature => for ([_]u8{ 2, 3, 4, 5, 6, 7, 8, 9, 12 }) |n| {
            _ = ctx.add(s, top, std.fmt.bufPrint(&buf, "{d} / 4", .{n}) catch "", .{ .live = n }, p.beats_per_bar == n);
        },
        .metro_menu => {
            _ = ctx.add(s, top, "Metronome", .{ .metronome = !v.status.metronome }, v.status.metronome);
            const ci = ctx.add(s, top, "Count-in", .sub, null);
            for ([_]u8{ 0, 1, 2, 4 }, 0..) |bars, k| _ = ctx.add(s, ci, if (bars == 0) "None" else std.fmt.bufPrint(&buf, "{d} Bar{s}", .{ bars, if (bars == 1) "" else "s" }) catch "", .{ .live = @intCast(100 + k) }, v.status.rec_prefs.count_in == bars);
            const lv = ctx.add(s, top, "Level", .sub, null);
            for ([_]i8{ -18, -12, -6, 0 }) |db| _ = ctx.add(s, lv, std.fmt.bufPrint(&buf, "{d} dB", .{db}) catch "", .{ .metronome_db = db }, @round(v.status.metronome_db) == @as(f32, @floatFromInt(db)));
        },
        .quant => for (quants, 0..) |q, k| {
            _ = ctx.add(s, top, q.label, .{ .live = @intCast(k) }, p.launch_quant == q.q);
        },
        .key => for (key_names, 0..) |nm, k| {
            _ = ctx.add(s, top, nm, .{ .live = @intCast(k) }, v.pr.root % 12 == k);
        },
        .scale => for (std.enums.values(piano.ScaleMode), 0..) |m, k| {
            _ = ctx.add(s, top, scaleName(m), .{ .live = @intCast(k) }, v.pr.mode == m);
        },
        .in_type => {
            const ti = p.trackIndex(id) orelse return;
            const tr = &p.tracks.items[ti];
            if (tr.kind == .midi) {
                _ = ctx.add(s, top, "All Ins", .{ .live = 0 }, tr.midi_in_device.len == 0);
                for (v.status.midi_ports, 0..) |mp, k| if (k < 60) {
                    _ = ctx.add(s, top, mp.name, .{ .live = @intCast(k + 1) }, std.mem.eql(u8, tr.midi_in_device.slice(), mp.name));
                };
            } else {
                _ = ctx.add(s, top, "Ext. In", .{ .live = 0 }, true);
            }
        },
        .in_ch => {
            const ti = p.trackIndex(id) orelse return;
            const tr = &p.tracks.items[ti];
            if (tr.kind == .midi) {
                _ = ctx.add(s, top, "All Channels", .{ .live = 0 }, tr.midi_in_channel == 0);
                for (1..17) |c| _ = ctx.add(s, top, std.fmt.bufPrint(&buf, "Ch. {d}", .{c}) catch "", .{ .live = @intCast(c) }, tr.midi_in_channel == c);
            } else {
                const n: usize = @max(2, @min(32, v.status.audio.in_channels));
                for (0..n) |c| _ = ctx.add(s, top, std.fmt.bufPrint(&buf, "{d}", .{c + 1}) catch "", .{ .live = @intCast(c) }, tr.input == c);
            }
        },
        .out => {
            const ti = p.trackIndex(id) orelse return;
            const tr = &p.tracks.items[ti];
            if (tr.role == .main) {
                const n: usize = @max(1, @min(16, v.status.audio.out_channels / 2));
                for (0..n) |k| _ = ctx.add(s, top, std.fmt.bufPrint(&buf, "{d}/{d}", .{ k * 2 + 1, k * 2 + 2 }) catch "", .{ .live = @intCast(k) }, v.status.audio.out_pair == k);
                return;
            }
            _ = ctx.add(s, top, "Main", .{ .live = 0 }, tr.parent == M.none);
            for (p.tracks.items, 0..) |*g, k| if (g.role == .group and g.id != tr.id and k < 180) {
                _ = ctx.add(s, top, g.name.slice(), .{ .live = @intCast(k + 1) }, tr.parent == g.id);
            };
        },
        else => {},
    }
}

/// A choice menu's item was picked (`k` as built above).
pub fn choose(v: *View, k: u16) void {
    switch (v.lv.menu_kind) {
        .br_cols, .br_tags, .br_place, .br_group => return @import("live_browser_ui.zig").choose(v, v.lv.menu_kind, k),
        else => {},
    }
    const p = v.project orelse return;
    const id = v.lv.menu_id;
    switch (v.lv.menu_kind) {
        .signature => v.edit(.{ .set_signature = .{ .beats = @intCast(@min(k, 32)) } }, 0),
        .metro_menu => if (k >= 100) {
            const bars = [_]u8{ 0, 1, 2, 4 };
            v.req(.{ .settings = .{ .count_in = bars[@min(k - 100, 3)] } });
        },
        .quant => if (k < quants.len) v.edit(.{ .set_launch_quant = .{ .quant = quants[k].q } }, 0),
        .key => v.pr.root = @intCast(k % 12),
        .scale => {
            const vals = std.enums.values(piano.ScaleMode);
            if (k < vals.len) v.pr.mode = vals[k];
        },
        .in_type => {
            const ti = p.trackIndex(id) orelse return;
            const tr = &p.tracks.items[ti];
            if (tr.kind != .midi) return;
            const name: []const u8 = if (k == 0) "" else if (k - 1 < v.status.midi_ports.len) v.status.midi_ports[k - 1].name else return;
            v.edit(.{ .set_track_midi_input = .{ .track = id, .device = core.Name.from(name), .channel = tr.midi_in_channel } }, 0);
        },
        .in_ch => {
            const ti = p.trackIndex(id) orelse return;
            const tr = &p.tracks.items[ti];
            if (tr.kind == .midi) {
                v.edit(.{ .set_track_midi_input = .{ .track = id, .device = tr.midi_in_device, .channel = @intCast(@min(k, 16)) } }, 0);
            } else v.edit(.{ .set_track_input = .{ .track = id, .input = @intCast(@min(k, 255)) } }, 0);
        },
        .out => {
            const ti = p.trackIndex(id) orelse return;
            if (p.tracks.items[ti].role == .main) return v.req(.{ .settings = .{ .out_pair = @intCast(@min(k, 255)) } });
            const parent: Id = if (k == 0) M.none else if (k - 1 < p.tracks.items.len) p.tracks.items[k - 1].id else return;
            v.edit(.{ .set_track_parent = .{ .track = id, .parent = parent } }, 0);
        },
        else => {},
    }
}

pub fn openMenu(v: *View, kind: Kind, id: Id, r: Rect) void {
    v.lv.menu_kind = kind;
    v.lv.menu_id = id;
    @import("presence_ui.zig").openDrop(v, .choice, @import("area_tree.zig").nil, r);
}

/// D139: the Link switch is on (the session's state where the build has Link).
pub fn linkOn(v: *const View) bool {
    return if (v.status.link.available) v.status.link.on else v.lv.link;
}

/// "Link", or as Live "1 Link" / "2 Links" with apps connected.
pub fn linkLabel(v: *const View, buf: []u8) []const u8 {
    const l = v.status.link;
    if (!l.available or !l.on or l.peers == 0) return "Link";
    return std.fmt.bufPrint(buf, "{d} Link{s}", .{ l.peers, if (l.peers == 1) "" else "s" }) catch "Link";
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, h: Hit, x: f32, y: f32, mods: T.Mods, clicks: u8) void {
    if (v.lv.loc_edit != null and !(h.kind == .locator and h.id == v.lv.loc_edit.?.id)) commitLoc(v);
    const r = nodeRect(v, h) orelse Rect{ .x = x, .y = y };
    switch (h.kind) {
        .link => if (v.status.link.available) {
            v.req(.{ .settings = .{ .link = !v.status.link.on } }); // D139
        } else {
            v.lv.link = !v.lv.link;
            av.say(v, "Link {s}: Ableton Link needs the desktop app (a browser cannot join a Link session), tempo stays local", .{if (v.lv.link) "on" else "off"});
        },
        .nudge_down, .nudge_up => { // Live: the tempo bends while the button is held
            v.req(.{ .transport = .{ .nudge = if (h.kind == .nudge_up) 1 else -1 } });
            v.drag = .{ .live = .{ .kind = h.kind, .x0 = x, .y0 = y } };
        },
        .metronome => v.req(.{ .transport = .{ .metronome = null } }),
        .signature, .metro_menu, .quant, .key, .scale, .in_type, .in_ch, .out => openMenu(v, h.kind, h.id, r),
        .key_badge => {
            v.pr.mode = if (v.pr.mode == .off) .major else .off;
            av.say(v, "Scale awareness {s}", .{if (v.pr.mode == .off) "off" else "on"});
        },
        .follow => {
            v.arr.follow = !v.arr.follow;
            v.arr.follow_hold = false;
        },
        .overdub => v.req(.{ .transport = .{ .overdub = null } }),
        .back_to_arr => v.req(.{ .session = .back_to_arrangement }),
        .view_arr => _ = av.showMainView(v, .arrangement),
        .view_sess => _ = av.showMainView(v, .session),
        .session_rec => sessionRecord(v, p),
        .loop_start, .loop_len => {
            v.drag = .{ .live = .{ .kind = h.kind, .x0 = x, .y0 = y, .t0 = v.status.loop_start, .t1 = v.status.loop_end } };
        },
        .locator => {
            const k = p.locatorIndex(h.id) orelse return;
            const l = p.locators.items[k];
            v.lv.loc_sel = h.id;
            if (clicks >= 2) {
                var ed: @TypeOf(v.lv.loc_edit.?) = .{ .id = h.id };
                const nm = l.name.slice();
                ed.len = @intCast(@min(nm.len, ed.buf.len));
                @memcpy(ed.buf[0..ed.len], nm[0..ed.len]);
                v.lv.loc_edit = ed;
                return;
            }
            v.req(.{ .transport = .{ .locate = l.tick } }); // Live: clicking a locator jumps there
            v.drag = .{ .live = .{ .kind = .locator, .id = h.id, .x0 = x, .y0 = y, .t0 = l.tick } };
        },
        .loc_row => {
            v.lv.loc_sel = 0;
            if (clicks >= 2) v.edit(.{ .add_locator = .{ .tick = @max(0, v.snap(v.xToTick(L, x), mods)), .name = core.Name.from(nextName(p)) } }, 0);
        },
        .loc_set => setLocator(v, p),
        .loc_prev => jumpLocator(v, p, -1),
        .loc_next => jumpLocator(v, p, 1),
        .time_ruler => v.req(.{ .transport = .{ .locate = @max(0, v.xToTick(L, x)) } }),
        .fit_h => _ = vw.arrsel.run(v, "arr.fit_height"),
        .fit_w => _ = vw.arrsel.run(v, "arr.fit_width"),
        .grid => _ = vw.arrsel.run(v, if (mods.shift) "grid.narrow" else "grid.widen"),
        .monitor => v.edit(.{ .set_track_monitor = .{ .track = h.id, .monitor = @enumFromInt(@min(h.k, 2)) } }, 0),
        .cue_out => av.say(v, "Cue output: the cue (pre-listen) bus is not in 3DAW yet; it follows Main", .{}),
        .br_cols, .br_tags, .br_place, .br_group => {},
        .ret_prepost => {
            const to = !retPre(p, h.id);
            var any = false;
            for (p.tracks.items) |*tr| for (tr.sends) |sd| if (sd.target == h.id) {
                v.edit(.{ .set_send = .{ .track = tr.id, .target = h.id, .db = sd.gain_db, .pre = to } }, 0);
                any = true;
            };
            if (!any) av.say(v, "No sends to this return yet", .{});
        },
    }
}

fn nextName(p: *const core.Project) []const u8 {
    const S = struct {
        var buf: [16]u8 = undefined;
    };
    return std.fmt.bufPrint(&S.buf, "{d}", .{p.locators.items.len + 1}) catch "";
}

fn nodeRect(v: *const View, h: Hit) ?Rect {
    const n = @import("states_ui.zig").topNode(v, .{ .live = h }) orelse return null;
    return n.rect;
}

/// Live: Session Record records into the first empty slot of the armed track's column.
/// Live's Session Record: every armed track records into the selected scene (the scene of the
/// selected slot, else the first), or the next scene down with free slots, or a new scene; a
/// second press ends the recording and the new clips play on (appcore session.sessionRecord).
fn sessionRecord(v: *View, p: *const core.Project) void {
    const sel = v.sess.sel_slot;
    const si: usize = if (sel != std.math.maxInt(u32)) sel & 0xffff else 0;
    const scene: Id = if (si < p.scenes.items.len) p.scenes.items[si].id else 0;
    v.req(.{ .session = .{ .session_record = .{ .scene = scene } } });
}

/// Pointer released on a held control (the tempo Nudge buttons).
pub fn pointerUp(v: *View) void {
    switch (v.drag.live.kind) {
        .nudge_down, .nudge_up => v.req(.{ .transport = .{ .nudge = 0 } }),
        else => {},
    }
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    const d = &v.drag.live;
    if (!d.moved and @abs(x - d.x0) + @abs(y - d.y0) < 3) return;
    d.moved = true;
    const bar = tpq * @as(Tick, p.beats_per_bar);
    switch (d.kind) {
        .locator => {
            const t = @max(0, v.snap(v.xToTick(L, x), mods));
            v.edit(.{ .move_locator = .{ .locator = d.id, .tick = t } }, v.dragKey(60, d.id));
        },
        .loop_start, .loop_len => { // Live's fields: drag up / right by bars (⇧: beats)
            const unit: Tick = if (mods.shift) tpq else bar;
            const steps: Tick = @intFromFloat(@round(v.valueDelta(d.x0, d.y0, x, y) / 6));
            if (d.kind == .loop_start) {
                const len = d.t1 - d.t0;
                const s = @max(0, d.t0 + steps * unit);
                v.req(.{ .transport = .{ .set_loop = .{ .start = s, .end = s + len, .coalesce = v.dragKey(62, 0) } } });
            } else {
                const e_ = @max(d.t0 + unit, d.t1 + steps * unit);
                v.req(.{ .transport = .{ .set_loop = .{ .start = d.t0, .end = e_, .coalesce = v.dragKey(62, 1) } } });
            }
        },
        else => {},
    }
}

// typed locator names

pub fn editing(v: *const View) bool {
    return v.lv.loc_edit != null;
}

pub fn key(v: *View, k: T.Key) void {
    const ed = &(v.lv.loc_edit orelse return);
    _ = ed;
    const g = &v.lv.loc_edit.?;
    switch (k) {
        .escape => v.lv.loc_edit = null,
        .enter, .tab => commitLoc(v),
        .backspace, .delete => {
            if (g.len > 0) g.len -= 1;
        },
        else => {},
    }
}

pub fn text(v: *View, s: []const u8) void {
    if (v.lv.loc_edit == null) return;
    const g = &v.lv.loc_edit.?;
    for (s) |ch| {
        if (ch < 0x20 or g.len >= g.buf.len) continue;
        g.buf[g.len] = ch;
        g.len += 1;
    }
}

fn commitLoc(v: *View) void {
    const g = v.lv.loc_edit orelse return;
    v.lv.loc_edit = null;
    v.edit(.{ .rename_locator = .{ .locator = g.id, .name = core.Name.from(g.buf[0..g.len]) } }, 0);
}

/// Delete / Backspace with a locator selected (and nothing typed): remove it.
pub fn deleteSelected(v: *View, p: *const core.Project) bool {
    if (v.lv.loc_sel == 0 or p.locatorIndex(v.lv.loc_sel) == null) return false;
    v.edit(.{ .remove_locator = .{ .locator = v.lv.loc_sel } }, 0);
    v.lv.loc_sel = 0;
    return true;
}

// ------------------------------------------------------------------ MCP tree

pub fn treeId(buf: []u8, h: Hit) []const u8 {
    const F = std.fmt.bufPrint;
    return switch (h.kind) {
        // the locator row sits above the lanes: its own id space (MCP clicks on `arrangement.*`
        // ids expect them over the lanes)
        .locator => F(buf, "locators.locator.{d}", .{h.id}) catch "",
        .loc_set => "locators.set",
        .loc_prev => "locators.prev",
        .loc_next => "locators.next",
        .loc_row => "locators",
        .time_ruler => "arrangement.time_ruler",
        .fit_h => "arrangement.fit_height",
        .fit_w => "arrangement.fit_width",
        .grid => "arrangement.grid",
        .in_type => F(buf, "arrangement.track.{d}.header.input_type", .{h.id}) catch "",
        .in_ch => F(buf, "arrangement.track.{d}.header.input_channel", .{h.id}) catch "",
        .monitor => F(buf, "arrangement.track.{d}.header.monitor.{s}", .{ h.id, ([_][]const u8{ "in", "auto", "off" })[@min(h.k, 2)] }) catch "",
        .out => F(buf, "arrangement.track.{d}.header.output", .{h.id}) catch "",
        .cue_out => F(buf, "arrangement.track.{d}.header.cue_output", .{h.id}) catch "",
        .ret_prepost => F(buf, "arrangement.track.{d}.header.pre_post", .{h.id}) catch "",
        else => F(buf, "transport.{s}", .{@tagName(h.kind)}) catch "",
    };
}

const names = std.EnumArray(Kind, []const u8).init(.{
    .link = "Link",
    .nudge_down = "Nudge down",
    .nudge_up = "Nudge up",
    .signature = "Time signature",
    .metronome = "Metronome",
    .metro_menu = "Metronome settings",
    .quant = "Global quantization",
    .key_badge = "Scale awareness",
    .key = "Key",
    .scale = "Scale",
    .follow = "Follow",
    .overdub = "MIDI Arrangement Overdub",
    .back_to_arr = "Back to Arrangement",
    .session_rec = "Session Record",
    .loop_start = "Loop start",
    .loop_len = "Loop length",
    .view_arr = "Arrangement View",
    .view_sess = "Session View",
    .locator = "Locator",
    .loc_set = "Set locator",
    .loc_prev = "Previous locator",
    .loc_next = "Next locator",
    .loc_row = "Locators",
    .time_ruler = "Time ruler (min:sec)",
    .fit_h = "Fit height (H)",
    .fit_w = "Fit width (W)",
    .grid = "Grid",
    .in_type = "Input type",
    .in_ch = "Input channel",
    .monitor = "Monitor",
    .out = "Output",
    .cue_out = "Cue output",
    .ret_prepost = "Post / Pre",
    .br_cols = "Columns",
    .br_tags = "Collections",
    .br_place = "Place",
    .br_group = "Group plug-ins",
});

/// Every `live` node drawn this frame, as MCP nodes.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    if (!on(v, L)) return;
    const F = std.fmt.bufPrint;
    var idb: [128]u8 = undefined;
    var pb: [128]u8 = undefined;
    var b1: [160]u8 = undefined;
    var b2: [256]u8 = undefined;
    try View.put(w, first, filter, .{ .id = "transport.live_bar", .parent = "transport", .role = "toolbar", .name = "Control bar (Live order)", .rect = L.live_bar, .visible = true });
    try View.put(w, first, filter, .{ .id = "transport.project_name", .parent = "transport", .role = "label", .name = p.name.slice(), .rect = .{ .x = L.top.x + L.top.w / 2 - 40, .y = L.top.y, .w = 80, .h = L.top.h }, .visible = true });
    for (v.nodes.items) |n| {
        const h = switch (n.target) {
            .live => |x| x,
            else => continue,
        };
        const id = treeId(&idb, h);
        if (id.len == 0) continue;
        const parent: []const u8 = switch (h.kind) {
            .locator, .loc_set, .loc_prev, .loc_next => "locators",
            .time_ruler, .fit_h, .fit_w, .grid => "arrangement",
            .loc_row => "app",
            .in_type, .in_ch, .monitor, .out, .cue_out, .ret_prepost => F(&pb, "arrangement.track.{d}.header", .{h.id}) catch "",
            else => "transport",
        };
        const toggle = switch (h.kind) {
            .link, .metronome, .follow, .overdub, .key_badge, .monitor, .ret_prepost, .nudge_down, .nudge_up, .back_to_arr, .view_arr, .view_sess => true,
            else => false,
        };
        const checked: bool = switch (h.kind) {
            .link => linkOn(v),
            .metronome => v.status.metronome,
            .follow => v.arr.follow,
            .overdub => v.status.overdub,
            .nudge_down => v.status.nudge < 0,
            .nudge_up => v.status.nudge > 0,
            .back_to_arr => for (v.status.meters) |m| {
                if (m.sess.on) break true;
            } else false,
            .key_badge => v.pr.mode != .off,
            .view_arr => av.mainView(v) == .arrangement,
            .view_sess => av.mainView(v) == .session,
            .monitor => if (p.trackIndex(h.id)) |i| @intFromEnum(p.tracks.items[i].monitor) == h.k else false,
            .ret_prepost => retPre(p, h.id),
            else => false,
        };
        var vb: std.Io.Writer = .fixed(&b2);
        switch (h.kind) {
            .signature => try vb.print("{{\"current\":\"{d}/4\",\"beats\":{d}}}", .{ p.beats_per_bar, p.beats_per_bar }),
            .quant => try vb.print("{{\"current\":\"{s}\"}}", .{@tagName(p.launch_quant)}),
            .key => try vb.print("{{\"current\":\"{s}\",\"root\":{d}}}", .{ key_names[v.pr.root % 12], v.pr.root % 12 }),
            .scale => try vb.print("{{\"current\":\"{s}\"}}", .{@tagName(v.pr.mode)}),
            .loop_start => try vb.print("{{\"current\":{d},\"unit\":\"tick\"}}", .{v.status.loop_start}),
            .loop_len => try vb.print("{{\"current\":{d},\"unit\":\"tick\"}}", .{v.status.loop_end - v.status.loop_start}),
            .locator => if (p.locatorIndex(h.id)) |k| {
                try vb.writeAll("{\"tick\":");
                try vb.print("{d},\"name\":", .{p.locators.items[k].tick});
                try View.jsonStrPub(&vb, p.locators.items[k].name.slice());
                try vb.print(",\"selected\":{}}}", .{v.lv.loc_sel == h.id});
            },
            .loc_row => try vb.print("{{\"count\":{d}}}", .{p.locators.items.len}),
            .grid => {
                var gb: [16]u8 = undefined;
                try vb.print("{{\"current\":\"{s}\"}}", .{gridLabel(&gb, v, p)});
            },
            .in_type, .in_ch, .out => if (p.trackIndex(h.id)) |i| {
                const tr = &p.tracks.items[i];
                switch (h.kind) {
                    .in_type => {
                        try vb.writeAll("{\"current\":");
                        try View.jsonStrPub(&vb, inTypeLabel(p, tr));
                        try vb.writeAll("}");
                    },
                    .in_ch => try vb.print("{{\"current\":{d}}}", .{if (tr.kind == .midi) tr.midi_in_channel else tr.input + 1}),
                    else => {
                        try vb.writeAll("{\"current\":");
                        try View.jsonStrPub(&vb, lh.outputName(p, tr));
                        try vb.print(",\"parent\":{d}}}", .{tr.parent});
                    },
                }
            },
            else => {},
        }
        const role: []const u8 = switch (h.kind) {
            .signature, .metro_menu, .quant, .key, .scale, .in_type, .in_ch, .out, .cue_out => "dropdown",
            .loop_start, .loop_len => "textfield",
            .locator => "marker",
            .loc_row, .time_ruler => "ruler",
            .grid => "readout",
            else => if (toggle) "toggle" else "button",
        };
        var nm: []const u8 = names.get(h.kind);
        if (h.kind == .monitor) nm = ([_][]const u8{ "Monitor In", "Monitor Auto", "Monitor Off" })[@min(h.k, 2)];
        try View.put(w, first, filter, .{ .id = id, .parent = parent, .role = role, .name = nm, .rect = n.rect, .visible = lh.fullVis(n.rect, n.clip), .extra = if (toggle) (F(&b1, ",\"checked\":{}", .{checked}) catch "") else "", .value = vb.buffered(), .actions = if (h.kind == .loop_start or h.kind == .loop_len or h.kind == .locator) "[\"click\",\"drag\",\"double_click\"]" else if (h.kind == .grid) "[]" else "[\"click\"]" });
    }
}
