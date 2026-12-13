//! Live-style MIDI Clip View (docs/clip-view.md), clean-room from Live's manual ("Clip View",
//! "Editing MIDI"). A MIDI clip opened in the detail area's Clip slot shows Live's clip boxes on
//! the left, laid out like the audio Clip View and the device panels (D55 kit: same header,
//! "name · control · value" rows, hairlines between boxes, each folds from its header), and the
//! piano roll embedded on the right as the note editor (D93's button-like notes kept):
//!   Clip (name, colour, signature, groove, scale + fold, start / loop / length),
//!   Notes (transpose, fit to scale, invert, reverse, legato, ÷2 / ×2, duplicate loop; the
//!     expanded view: velocity, velocity range, chance, release of the selected notes, MPE),
//!   Envelopes (device + control choosers: note expression incl. pitch bend, MIDI CC, mixer,
//!     the track's devices; the lane under the notes edits the chosen one),
//!   Launch (session clips only: mode, quantisation, legato, loop).
//! The note editor gets a loop bar over its ruler like the audio sample editor: start marker S,
//! end marker E (loop off), loop brace; drag them (grid snap, ⌘ = free).
//! The Boxes chip in the title row hides the boxes (the plain piano roll, as before).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const skin = @import("skin.zig");
const piano = @import("piano_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const LK = vw.LK;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const P = core.project;
const tpq = core.time.ticks_per_quarter;

// ------------------------------------------------------------------ state

pub const Part = enum(u8) {
    box, // a box header: fold / unfold (id = box)
    hide, // show / hide the clip boxes
    expand, // the Notes box's expanded view
    name,
    color,
    scale_root,
    scale_mode,
    fold,
    transpose, // id: semitones + 64 (scale steps while a scale is set)
    fit_scale,
    invert,
    reverse,
    legato,
    halve,
    double,
    dup_loop,
    vel, // selected notes' values (drag; double-click resets)
    vel_range,
    chance,
    release,
    mpe,
    env_dev, // envelope device chooser (next; ⇧ = previous)
    env_ctl, // control chooser
    cc_step, // id 0: CC − 1, 1: CC + 1
    env_clear,
    launch, // id: 0 mode, 1 quantisation, 2 legato, 3 loop
    loopbar,
    start_m,
    end_m,
    loop_l,
    loop_r,
    loop_body,
};

/// Hit target of the MIDI Clip View (`Target.cvm`).
pub const Hit = struct { part: Part, id: u64 = 0 };

/// A value or marker drag (`Drag.cvm`).
pub const Drag = struct {
    part: Part,
    id: u64 = 0,
    x0: f32,
    y0: f32,
    v0: f64 = 0,
    /// Content tick under the press (markers), the clip's offset / loop at the press.
    u0: Tick = 0,
    last: i64 = std.math.minInt(i64),
    key: u64 = 0,
};

pub const Box = enum(u8) { clip, notes, envelopes, launch };
pub const n_boxes = 4;
const box_names = [n_boxes][]const u8{ "Clip", "Notes", "Envelopes", "Launch" };
const box_ids = [n_boxes][]const u8{ "clip", "notes", "envelopes", "launch" };
const box_w = [n_boxes]f32{ 176, 180, 168, 176 };
/// The Notes box's expanded view adds a column for the selected notes' values.
pub const expand_w: f32 = 172;
pub const box_collapsed_w: f32 = 22;
/// The note editor keeps at least this much width: a narrow detail area folds boxes (last first).
pub const editor_min_w: f32 = 380;

pub const State = struct {
    /// The plain piano roll (boxes hidden), as before the MIDI Clip View.
    hidden: bool = false,
    collapsed: [n_boxes]bool = @splat(false),
    expanded: bool = false,
};

// ------------------------------------------------------------------ which clip, geometry

/// The Clip slot shows a MIDI clip with its boxes (not hidden, no audio clip shown).
pub fn embedded(v: *const View) bool {
    if (v.bottom != .piano or v.cv.clip != null or v.cvm.hidden) return false;
    const id = v.pr.clip orelse return false;
    const p = v.project orelse return true;
    return piano.clipOf(p, id) != null;
}

fn clipNow(v: *const View) ?piano.ClipLoc {
    const p = v.project orelse return null;
    return piano.clipOf(p, v.pr.clip orelse return null);
}

fn showLaunch(p: *const core.Project, c: *const P.MidiClip) bool {
    return c.lane != P.none and P.session.isScene(p, c.lane);
}

fn launchNow(v: *const View) bool {
    const cl = clipNow(v) orelse return false;
    return showLaunch(v.project.?, cl.clip);
}

fn openW(v: *const View, b: usize) f32 {
    return box_w[b] + if (b == @intFromEnum(Box.notes) and v.cvm.expanded) expand_w else 0;
}

fn boxW(v: *const View, m: [n_boxes]bool, b: usize) f32 {
    return if (m[b]) box_collapsed_w else openW(v, b);
}

fn boxesW(v: *const View, m: [n_boxes]bool, launch: bool) f32 {
    var w: f32 = 0;
    for (0..n_boxes) |b| {
        if (b == @intFromEnum(Box.launch) and !launch) continue;
        w += boxW(v, m, b) + 1;
    }
    return w;
}

/// Which boxes are folded: the user's choice, plus (narrow detail area) the rightmost open boxes
/// until the note editor has `editor_min_w`.
pub fn folded(v: *const View, panel_w: f32, launch: bool) [n_boxes]bool {
    var m = v.cvm.collapsed;
    if (!launch) m[@intFromEnum(Box.launch)] = true;
    var b: usize = n_boxes;
    while (panel_w - boxesW(v, m, launch) < editor_min_w and b > 0) {
        b -= 1;
        m[b] = true;
    }
    return m;
}

/// Width the boxes take at the detail area's left edge (`Layout.pr_inset`).
pub fn boxesWidth(v: *const View, panel_w: f32) f32 {
    const launch = launchNow(v);
    return @min(boxesW(v, folded(v, panel_w, launch), launch), panel_w);
}

fn hit(part: Part, id: u64) vw.Target {
    return .{ .cvm = .{ .part = part, .id = id } };
}

// ------------------------------------------------------------------ emit

pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    const k = &v.lk;
    const cl = piano.clipOf(p, v.pr.clip orelse return) orelse return;
    const c = cl.clip;
    e.rect(.{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 }, t.line_divider, 0, .{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 });
    e.rect(L.panel, t.surface_panel, 0, L.panel);
    v.node(.piano_area, L.panel, L.panel);
    const top = L.panel.y + Layout.panel_title_h;
    const bh = @max(0, L.panel.y + L.panel.h - top);
    const pa = piano.area(L);
    _ = k.begin(L.panel, L.panel);
    {
        k.box(.{ .id = "clip_view", .role = "panel", .name = "Clip View", .value = k.fmt("{{\"clip\":\"arrangement.midi_clip.{d}\",\"kind\":\"midi\",\"expanded\":{},\"boxes_w\":{d:.1}}}", .{ c.id, v.cvm.expanded, L.pr_inset }), .dir = .column, .w = .fixed, .wv = L.panel.w, .h = .grow, .clip = true });
        defer k.end();
        titleRow(v, cl, @max(pa.w, L.panel.w - 260)); // the tools share the full-width title row
        if (!v.bottom_collapsed) {
            k.box(.{ .w = .grow, .h = .grow, .clip = true });
            defer k.end();
            boxesRow(v, p, cl, L.panel.w, bh);
            k.leaf(.{ .w = .grow });
        }
    }
    k.finish();
    k.emit(e, v.kitSink());
    if (v.bottom_collapsed) return;
    // hairlines between the boxes and before the editor (like the device rack)
    var x = L.panel.x;
    const launch = showLaunch(p, c);
    const fm = folded(v, L.panel.w, launch);
    for (0..n_boxes) |b| {
        if (b == @intFromEnum(Box.launch) and !launch) continue;
        x += boxW(v, fm, b);
        e.rect(.{ .x = x, .y = top, .w = 1, .h = bh }, t.line_divider, 0, L.panel);
        x += 1;
    }
    piano.emit(v, e, L, p);
    if (skin.framed(t)) skin.frame(e, t, .{ .x = pa.x, .y = top, .w = pa.w, .h = bh }, .device, .{ .color = t.accent, .fill = false }, L.panel);
}

fn titleRow(v: *View, cl: piano.ClipLoc, editor_w: f32) void {
    const t = &v.tok;
    const k = &v.lk;
    const c = cl.clip;
    k.box(.{ .id = "clip_view.title", .role = "toolbar", .name = "Clip View", .w = .grow, .h = .fixed, .hv = Layout.panel_title_h, .bg = t.area_header, .pad = .{ .l = 8, .r = 12 }, .gap = 4, .cross = .center, .clip = true });
    defer k.end();
    chip(v, "area.editor.devices", .{ .area_editor = .devices }, "Devices", "Devices", false, 54);
    chip(v, "area.editor.piano", .{ .area_editor = .piano }, "Clip", "Clip", true, 40);
    boxesChip(v, true);
    k.leaf(.{ .w = .fixed, .wv = 8 });
    k.leaf(.{ .w = .fixed, .wv = 10, .h = .fixed, .hv = 10, .bg = skin.trackColor(t, c.color), .radius = 2 });
    k.text(if (c.name.len > 0) c.name.slice() else "MIDI clip", .{ .face = .xs_medium, .color = t.text_primary });
    k.leaf(.{ .w = .fixed, .wv = 6 });
    k.text(cl.tr.name.slice(), .{ .face = .sm, .color = t.text_dim });
    k.leaf(.{ .w = .fixed, .wv = 12 });
    piano.toolbarItems(v, editor_w, cl, true);
}

/// The Boxes chip: show / hide the clip boxes (also in the plain piano roll's toolbar).
pub fn boxesChip(v: *View, on: bool) void {
    const t = &v.tok;
    const k = &v.lk;
    wg.button(k, t, LK.Opts{ .id = "clip_view.boxes", .tag = hit(.hide, 0), .role = "toggle", .name = "Clip boxes (show / hide)", .states = k.fmt(",\"checked\":{}", .{on}), .actions = "[\"click\"]", .w = .fixed, .wv = 44, .h = .fixed, .hv = 16 }, "Boxes", on, t.accent);
}

fn chip(v: *View, id: []const u8, tag: vw.Target, name: []const u8, label: []const u8, on: bool, w: f32) void {
    const t = &v.tok;
    const k = &v.lk;
    wg.button(k, t, LK.Opts{ .id = id, .tag = tag, .role = "tab", .name = name, .states = k.fmt(",\"selected\":{}", .{on}), .actions = "[\"click\"]", .w = .fixed, .wv = w, .h = .fixed, .hv = 16 }, label, on, t.accent);
}

// ---- the boxes (the audio Clip View's rows)

const name_w: f32 = 62;
const bar_w: f32 = 58;
const row_h: f32 = 18;

var rows_left: i32 = 0;

fn take() bool {
    if (rows_left <= 0) return false;
    rows_left -= 1;
    return true;
}

fn rowsFor(h: f32) i32 {
    return @intFromFloat(@floor(@max(0, h - 8 - 18 - 4) / (row_h + 6)));
}

fn boxesRow(v: *View, p: *const core.Project, cl: piano.ClipLoc, panel_w: f32, h: f32) void {
    const k = &v.lk;
    const launch = showLaunch(p, cl.clip);
    const fm = folded(v, panel_w, launch);
    for (0..n_boxes) |b| {
        if (b == @intFromEnum(Box.launch) and !launch) continue;
        const w = boxW(v, fm, b);
        const bid = k.fmt("clip_view.box.{s}", .{box_ids[b]});
        const col = fm[b];
        const two = b == @intFromEnum(Box.notes) and v.cvm.expanded and !col;
        var o: LK.Opts = .{ .id = bid, .role = "group", .name = box_names[b], .states = k.fmt(",\"collapsed\":{},\"expanded\":{}", .{ col, two }), .dir = .column, .w = .fixed, .wv = w, .h = .fixed, .hv = h, .clip = true, .pad = .{ .l = if (col) 4 else 12, .r = if (col) 4 else 10, .t = 8 }, .gap = 6 };
        if (skin.framed(&v.tok)) {
            o.bg = v.tok.look.device_body;
            const ds = v.tok.look.shapeOf(.device);
            if (ds.corner[0] == .round) o.radius = ds.size[0];
        }
        k.box(o);
        defer k.end();
        boxHeader(v, b, bid, col);
        if (col) continue;
        rows_left = rowsFor(h);
        switch (@as(Box, @enumFromInt(b))) {
            .clip => clipBox(v, p, cl, bid),
            .notes => if (two) {
                k.box(.{ .w = .grow, .h = .grow, .gap = 12 });
                defer k.end();
                {
                    k.box(.{ .w = .fixed, .wv = box_w[b] - 22, .h = .grow, .dir = .column, .gap = 6, .clip = true });
                    defer k.end();
                    notesBox(v, p, cl, bid);
                }
                rows_left = rowsFor(h);
                k.box(.{ .w = .grow, .h = .grow, .dir = .column, .gap = 6, .clip = true });
                defer k.end();
                notesValues(v, p, cl, bid);
            } else notesBox(v, p, cl, bid),
            .envelopes => envBox(v, p, cl, bid),
            .launch => launchBox(v, cl, bid),
        }
    }
    k.leaf(.{ .w = .fixed, .wv = 1 });
}

fn boxHeader(v: *View, b: usize, bid: []const u8, col: bool) void {
    const t = &v.tok;
    const k = &v.lk;
    k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .gap = 4, .cross = .center });
    defer k.end();
    {
        k.box(.{ .id = k.fmt("{s}.header", .{bid}), .tag = hit(.box, b), .role = "button", .name = k.fmt("{s} (show / hide)", .{box_names[b]}), .states = k.fmt(",\"expanded\":{}", .{!col}), .actions = "[\"click\"]", .w = .grow, .h = .fixed, .hv = 18, .gap = 4, .cross = .center, .clip = true });
        defer k.end();
        k.text(if (col) "▸" else "▾", .{ .face = .micro, .color = t.text_dim });
        k.text(if (col) box_names[b][0..1] else box_names[b], .{ .face = .sm, .color = t.text_primary });
    }
    // Live: the Notes box's expanded view (per-note values)
    if (b == @intFromEnum(Box.notes) and !col) wg.button(k, t, LK.Opts{ .id = k.fmt("{s}.expand", .{bid}), .tag = hit(.expand, 0), .role = "toggle", .name = "Expanded view (velocity, chance …)", .states = k.fmt(",\"checked\":{}", .{v.cvm.expanded}), .actions = "[\"click\"]", .w = .fixed, .wv = 22, .h = .fixed, .hv = 14 }, if (v.cvm.expanded) "«" else "»", v.cvm.expanded, t.accent);
}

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

fn button(v: *View, id: []const u8, tag: ?vw.Target, name: []const u8, label: []const u8, on: bool, w: ?f32, role: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    wg.button(k, t, LK.Opts{ .id = id, .tag = tag, .role = role, .name = name, .states = k.fmt(",\"checked\":{},\"enabled\":{}", .{ on, tag != null }), .actions = if (tag != null) "[\"click\"]" else "[]", .w = if (w == null) .grow else .fixed, .wv = w orelse 0, .h = .fixed, .hv = 16 }, label, on, t.accent);
}

fn valueBar(v: *View, id: []const u8, tag: ?vw.Target, name: []const u8, u: f32, cur: f64, lo: f64, hi: f64, unit: []const u8, disp: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const enabled = tag != null;
    k.leaf(.{
        .id = id,
        .tag = tag,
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
    k.text(disp, .{ .face = .micro, .color = if (enabled) t.text_dim else tk.withAlpha(t.text_dim, 120) });
}

fn clipBox(v: *View, p: *const core.Project, cl: piano.ClipLoc, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const c = cl.clip;
    const s = &v.pr;
    { // name: click renames (Enter commits, Esc cancels)
        if (!take()) return;
        rowBegin(v, "Name");
        defer rowEnd(v);
        const renaming = if (v.arr.rename) |r| r.what == .midi_clip and r.id == c.id else false;
        const shown_name = if (renaming) k.fmt("{s}|", .{v.arr.rename.?.buf[0..v.arr.rename.?.len]}) else if (c.name.len > 0) c.name.slice() else "MIDI clip";
        k.box(.{ .id = k.fmt("{s}.name", .{bid}), .tag = hit(.name, c.id), .role = "textfield", .name = "Clip name", .value = k.fmt("{{\"current\":\"{s}\",\"editing\":{}}}", .{ c.name.slice(), renaming }), .actions = "[\"click\",\"type\"]", .w = .grow, .h = .fixed, .hv = row_h - 4, .bg = if (renaming) tk.withAlpha(t.accent, 60) else t.surface_inset, .radius = t.radius_sm, .pad = .{ .l = 4 }, .cross = .center, .clip = true });
        k.text(shown_name, .{ .face = .micro, .color = t.text_primary });
        k.end();
    }
    {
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
    { // Live 12: the clip's scale (root + mode; the control bar's key / scale, shared)
        if (!take()) return;
        rowBegin(v, "Scale");
        defer rowEnd(v);
        button(v, k.fmt("{s}.scale_root", .{bid}), hit(.scale_root, 0), "Scale root", piano.note_names[s.root % 12], s.mode != .off, 26, "button");
        button(v, k.fmt("{s}.scale_mode", .{bid}), hit(.scale_mode, 0), "Scale", piano.modeLabel(s.mode), s.mode != .off, null, "button");
    }
    { // Live: Fold shows only the rows in the scale (or with notes)
        if (!take()) return;
        rowBegin(v, "Fold");
        defer rowEnd(v);
        button(v, k.fmt("{s}.fold", .{bid}), hit(.fold, 0), "Fold", "Fold", s.fold, 40, "toggle");
        k.text(if (s.fold) k.fmt("{d} rows", .{s.n_rows}) else "", .{ .face = .micro, .color = t.text_dim });
    }
    {
        if (!take()) return;
        rowBegin(v, "Loop");
        defer rowEnd(v);
        wg.button(k, t, LK.Opts{ .id = "clip_view.loop", .tag = .{ .clip_loop = c.id }, .role = "toggle", .name = "Loop", .states = k.fmt(",\"checked\":{}", .{c.loop.on}), .actions = "[\"click\"]", .w = .fixed, .wv = 40, .h = .fixed, .hv = 16 }, "LOOP", c.loop.on, t.accent);
    }
    const names = [_][]const u8{ "Start", "Loop start", "Loop end" };
    const vals = [_]i64{ c.offset, c.loop.start, c.loop.end };
    const ids = [_][]const u8{ "position", "loop_start", "loop_end" };
    for (names, vals, ids, 0..) |nm, val, idn, w| {
        if (w > 0 and !c.loop.on) break;
        if (!take()) return;
        rowBegin(v, nm);
        defer rowEnd(v);
        wg.button(k, t, LK.Opts{ .id = k.fmt("clip_view.{s}_down", .{idn}), .tag = .{ .clip_loop_step = .{ .clip = c.id, .what = @intCast(w), .delta = -1 } }, .role = "button", .name = k.fmt("{s} earlier", .{nm}), .actions = "[\"click\"]", .w = .fixed, .wv = 14, .h = .fixed, .hv = 16 }, "-", false, t.accent);
        k.box(.{ .w = .fixed, .wv = 40, .main = .center, .cross = .center });
        k.text(bbs(k, p, val), .{ .face = .xs_medium, .color = t.text_primary });
        k.end();
        wg.button(k, t, LK.Opts{ .id = k.fmt("clip_view.{s}_up", .{idn}), .tag = .{ .clip_loop_step = .{ .clip = c.id, .what = @intCast(w), .delta = 1 } }, .role = "button", .name = k.fmt("{s} later", .{nm}), .actions = "[\"click\"]", .w = .fixed, .wv = 14, .h = .fixed, .hv = 16 }, "+", false, t.accent);
    }
    {
        if (!take()) return;
        rowBegin(v, "Length");
        defer rowEnd(v);
        const len = if (c.loop.on) c.loop.end - c.loop.start else c.length;
        k.text(k.fmt("{d:.2} beats", .{@as(f64, @floatFromInt(len)) / @as(f64, @floatFromInt(tpq))}), .{ .face = .micro, .color = t.text_dim });
    }
}

/// Content tick → "bar.beat.sixteenth" (Live's clip positions, 1-based).
fn bbs(k: *LK, p: *const core.Project, tick: Tick) []const u8 {
    const bpb: Tick = @max(1, p.beats_per_bar);
    const s16 = @divFloor(tick, @divTrunc(tpq, 4));
    return k.fmt("{d}.{d}.{d}", .{ @divFloor(s16, 4 * bpb) + 1, @mod(@divFloor(s16, 4), bpb) + 1, @mod(s16, 4) + 1 });
}

fn notesBox(v: *View, p: *const core.Project, cl: piano.ClipLoc, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const s = &v.pr;
    _ = p;
    var n_all: usize = 0;
    for (cl.nt.notes.items) |n| n_all += @intFromBool(n.clip == cl.key);
    const n_sel = s.sel.count();
    {
        if (!take()) return;
        rowBegin(v, "Notes");
        defer rowEnd(v);
        k.text(if (n_sel > 0) k.fmt("{d} of {d} selected", .{ n_sel, n_all }) else k.fmt("all {d}", .{n_all}), .{ .face = .micro, .color = t.text_dim });
    }
    { // Live: Transpose (semitones; scale degrees while a scale is set), octave on the outer steps
        if (!take()) return;
        k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 3, .cross = .center });
        defer k.end();
        k.box(.{ .w = .fixed, .wv = 40, .h = .fixed, .hv = row_h - 3, .clip = true, .cross = .center });
        k.text("Transp.", .{ .face = .micro, .color = t.text_secondary });
        k.end();
        const steps = [_]struct { d: i8, l: []const u8, n: []const u8 }{
            .{ .d = -12, .l = "-8", .n = "Transpose an octave down" },
            .{ .d = -1, .l = "-1", .n = "Transpose down" },
            .{ .d = 1, .l = "+1", .n = "Transpose up" },
            .{ .d = 12, .l = "+8", .n = "Transpose an octave up" },
        };
        for (steps) |st| button(v, k.fmt("{s}.transpose_{s}", .{ bid, switch (st.d) {
            -12 => "oct_down",
            -1 => "down",
            1 => "up",
            else => "oct_up",
        } }), hit(.transpose, @intCast(@as(i32, st.d) + 64)), st.n, if (st.d == -12) "-8va" else if (st.d == 12) "+8va" else st.l, false, null, "button");
    }
    { // Live 12: Fit to Scale
        if (!take()) return;
        k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center });
        defer k.end();
        button(v, k.fmt("{s}.fit_scale", .{bid}), if (s.mode != .off) hit(.fit_scale, 0) else null, "Fit to Scale", if (s.mode != .off) k.fmt("Fit to {s} {s}", .{ piano.note_names[s.root % 12], piano.modeLabel(s.mode) }) else "Fit to Scale (no scale)", false, null, "button");
    }
    {
        if (!take()) return;
        k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 4, .cross = .center });
        defer k.end();
        button(v, k.fmt("{s}.invert", .{bid}), hit(.invert, 0), "Invert", "Invert", false, null, "button");
        button(v, k.fmt("{s}.reverse", .{bid}), hit(.reverse, 0), "Reverse", "Rev.", false, null, "button");
        button(v, k.fmt("{s}.legato", .{bid}), hit(.legato, 0), "Legato", "Legato", false, null, "button");
    }
    {
        if (!take()) return;
        k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 4, .cross = .center });
        defer k.end();
        button(v, k.fmt("{s}.halve", .{bid}), hit(.halve, 0), "Halve (÷2: twice as fast)", "÷2", false, 30, "button");
        button(v, k.fmt("{s}.double", .{bid}), hit(.double, 0), "Double (×2: half as fast)", "×2", false, 30, "button");
        button(v, k.fmt("{s}.dup_loop", .{bid}), hit(.dup_loop, 0), "Duplicate Loop", "Dupl. Loop", false, null, "button");
    }
    if (!v.cvm.expanded) {
        if (take()) k.text(if (n_sel > 0) "» for velocity, chance …" else "Select notes, then »", .{ .face = .micro, .color = t.text_dim });
    }
}

/// Live's expanded Notes box: the selected notes' velocity, velocity range, chance and release,
/// and the track's MPE.
fn notesValues(v: *View, p: *const core.Project, cl: piano.ClipLoc, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const s = &v.pr;
    const sv = selValues(p, s);
    const on = sv.n > 0;
    const rows = [_]struct { part: Part, label: []const u8, name: []const u8, val: f32, lo: f32, hi: f32 }{
        .{ .part = .vel, .label = "Velocity", .name = "Velocity", .val = sv.vel, .lo = 1.0 / 127.0, .hi = 1 },
        .{ .part = .vel_range, .label = "Vel. range", .name = "Velocity range", .val = sv.range, .lo = -1, .hi = 1 },
        .{ .part = .chance, .label = "Chance", .name = "Chance", .val = sv.chance, .lo = 0, .hi = 1 },
        .{ .part = .release, .label = "Release", .name = "Release velocity", .val = sv.release, .lo = 0, .hi = 1 },
    };
    for (rows) |r| {
        if (!take()) return;
        rowBegin(v, r.label);
        defer rowEnd(v);
        const disp = if (!on) "—" else switch (r.part) {
            .chance => k.fmt("{d:.0} %", .{r.val * 100}),
            .vel_range => k.fmt("{s}{d:.0}", .{ if (r.val > 0) "+" else "", r.val * 127 }),
            else => k.fmt("{d:.0}{s}", .{ r.val * 127, if (sv.mixed[@intFromEnum(r.part) - @intFromEnum(Part.vel)]) " *" else "" }),
        };
        valueBar(v, k.fmt("{s}.{s}", .{ bid, @tagName(r.part) }), if (on) hit(r.part, 0) else null, r.name, (r.val - r.lo) / (r.hi - r.lo), r.val, r.lo, r.hi, if (r.part == .chance) "fraction" else "velocity", disp);
    }
    { // MPE: per-note expression goes out as MPE on this track
        if (!take()) return;
        rowBegin(v, "MPE");
        defer rowEnd(v);
        button(v, k.fmt("{s}.mpe", .{bid}), hit(.mpe, 0), "MPE (per-note expression)", if (cl.tr.mpe) "On" else "Off", cl.tr.mpe, 32, "toggle");
        var ne: usize = 0;
        for (cl.nt.notes.items) |*n| ne += @intFromBool(n.clip == cl.key and n.hasExpression());
        k.text(k.fmt("{d} expr.", .{ne}), .{ .face = .micro, .color = t.text_dim });
    }
    if (take()) k.text(if (on) "Drag a value; double-click resets" else "Select notes to edit them", .{ .face = .micro, .color = t.text_dim });
}

pub const SelValues = struct { n: usize = 0, vel: f32 = 0, range: f32 = 0, chance: f32 = 1, release: f32 = 0.5, mixed: [4]bool = @splat(false) };

/// The selected notes' values: the first note's, `mixed` when the others differ (Live shows *).
pub fn selValues(p: *const core.Project, s: *const piano.State) SelValues {
    var r: SelValues = .{};
    for (s.sel.keys()) |id| {
        const n = piano.noteOf(p, id) orelse continue;
        const vals = [4]f32{ n.velocity, n.vel_range, n.chance, n.release };
        if (r.n == 0) {
            r.vel = vals[0];
            r.range = vals[1];
            r.chance = vals[2];
            r.release = vals[3];
        } else {
            const cur = [4]f32{ r.vel, r.range, r.chance, r.release };
            for (0..4) |i| if (@abs(cur[i] - vals[i]) > 1e-4) {
                r.mixed[i] = true;
            };
        }
        r.n += 1;
    }
    return r;
}

// ---- Envelopes: device + control choosers, the lane under the notes edits the choice

const Dev = union(enum) { notes, midi, mixer, device: usize };

fn curDev(s: *const piano.State, tr: *const core.Track) Dev {
    return switch (s.lane) {
        .velocity, .release, .pitch, .pressure, .slide => .notes,
        .cc => .midi,
        .param => if (s.param.owner == tr.id) .mixer else blk: {
            for (tr.devices.items, 0..) |d, i| if (d.id == s.param.owner) break :blk .{ .device = i };
            break :blk .notes;
        },
    };
}

fn devLabel(d: Dev, tr: *const core.Track) []const u8 {
    return switch (d) {
        .notes => "Note Expression",
        .midi => "MIDI Ctrl",
        .mixer => "Mixer",
        .device => |i| @tagName(tr.devices.items[i].kind),
    };
}

/// Parameter numbers of a device in order (`after` = the one after it; null = first).
fn nextParam(v: *const View, d: *const P.Device, after: ?u32) ?u32 {
    switch (d.kind) {
        .eq => {
            const a = after orelse return 0;
            const b = a / 8;
            const f = a % 8;
            if (f < P.params.eq_q) return a + 1;
            return if (b + 1 < P.eq_bands) (b + 1) * 8 else null;
        },
        .shaper => {
            const a = after orelse return P.params.shaper_depth;
            return if (a == P.params.shaper_depth) P.params.shaper_phase else null;
        },
        .plugin => {
            const prov = v.plugin_params orelse return null;
            const n = prov.count(prov.ctx, d.id);
            var i: u32 = 0;
            var take_next = after == null;
            while (i < n) : (i += 1) if (prov.get(prov.ctx, d.id, i)) |pp| {
                if (take_next) return pp.id;
                if (pp.id == after.?) take_next = true;
            };
            return null;
        },
        else => {
            const fk = P.fxKind(d.kind) orelse return null;
            const n: u32 = @intCast(core.fx.specs(fk).len);
            const a = if (after) |x| x + 1 else 0;
            return if (a < n) a else null;
        },
    }
}

const note_lanes = [_]piano.LaneKind{ .velocity, .release, .pitch, .pressure, .slide };
const cc_common = [_]u7{ 1, 2, 7, 10, 11, 64, 74 };

fn ctlLabel(v: *View, p: *const core.Project, s: *const piano.State) []const u8 {
    const k = &v.lk;
    return switch (s.lane) {
        .velocity => "Velocity",
        .release => "Release Vel.",
        .pitch => "Pitch Bend",
        .pressure => "Pressure",
        .slide => "Slide (CC74)",
        .cc => k.fmt("CC {d}", .{s.cc}),
        .param => blk: {
            var nb: [64]u8 = undefined;
            break :blk k.fmt("{s}", .{@import("params_ui.zig").name(v, p, s.param, &nb)});
        },
    };
}

/// Pick envelope device `d` (its first control).
fn setDev(v: *View, tr: *const core.Track, d: Dev) void {
    const s = &v.pr;
    switch (d) {
        .notes => s.lane = .velocity,
        .midi => s.lane = .cc,
        .mixer => {
            s.lane = .param;
            s.param = .{ .owner = tr.id, .param = P.params.track_gain };
        },
        .device => |i| {
            const dv = &tr.devices.items[i];
            s.lane = .param;
            s.param = .{ .owner = dv.id, .param = nextParam(v, dv, null) orelse 0 };
        },
    }
}

fn devIndex(d: Dev) usize {
    return switch (d) {
        .notes => 0,
        .midi => 1,
        .mixer => 2,
        .device => |i| 3 + i,
    };
}

fn devAt(i: usize) Dev {
    return switch (i) {
        0 => .notes,
        1 => .midi,
        2 => .mixer,
        else => .{ .device = i - 3 },
    };
}

fn nextCtl(v: *View, tr: *const core.Track, back: bool) void {
    const s = &v.pr;
    switch (curDev(s, tr)) {
        .notes => {
            var i: usize = 0;
            for (note_lanes, 0..) |l, j| if (l == s.lane) {
                i = j;
            };
            s.lane = note_lanes[if (back) (i + note_lanes.len - 1) % note_lanes.len else (i + 1) % note_lanes.len];
        },
        .midi => {
            var i: usize = cc_common.len - 1;
            for (cc_common, 0..) |c, j| if (c == s.cc) {
                i = j;
            };
            s.cc = cc_common[if (back) (i + cc_common.len - 1) % cc_common.len else (i + 1) % cc_common.len];
        },
        .mixer => s.param.param = if (s.param.param == P.params.track_gain) P.params.track_pan else if (s.param.param == P.params.track_pan) P.params.track_width else P.params.track_gain,
        .device => |i| {
            const dv = &tr.devices.items[i];
            s.param.param = nextParam(v, dv, s.param.param) orelse nextParam(v, dv, null) orelse 0;
        },
    }
}

fn envBox(v: *View, p: *const core.Project, cl: piano.ClipLoc, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const s = &v.pr;
    const d = curDev(s, cl.tr);
    {
        if (!take()) return;
        rowBegin(v, "Device");
        defer rowEnd(v);
        button(v, k.fmt("{s}.device", .{bid}), hit(.env_dev, 0), "Envelope device", devLabel(d, cl.tr), d != .notes or s.lane != .velocity, null, "button");
    }
    {
        if (!take()) return;
        rowBegin(v, "Control");
        defer rowEnd(v);
        if (d == .midi) {
            button(v, k.fmt("{s}.cc_down", .{bid}), hit(.cc_step, 0), "CC number down", "-", false, 14, "button");
            button(v, k.fmt("{s}.control", .{bid}), hit(.env_ctl, 0), "Envelope control", ctlLabel(v, p, s), true, null, "button");
            button(v, k.fmt("{s}.cc_up", .{bid}), hit(.cc_step, 1), "CC number up", "+", false, 14, "button");
        } else button(v, k.fmt("{s}.control", .{bid}), hit(.env_ctl, 0), "Envelope control", ctlLabel(v, p, s), s.lane != .velocity, null, "button");
    }
    switch (s.lane) {
        .velocity, .release => if (take()) k.text("Drag the stems under the notes", .{ .face = .micro, .color = t.text_dim }),
        .pitch, .pressure, .slide => {
            if (take()) k.text("Per note (MPE): click under", .{ .face = .micro, .color = t.text_dim });
            if (take()) k.text("a note adds a point", .{ .face = .micro, .color = t.text_dim });
        },
        .cc, .param => {
            const addr = piano.laneAddr(s, cl.tr.id).?;
            var npts: usize = 0;
            if (piano.laneOf(p, addr)) |al| for (p.tracks.items) |*tr| for (tr.auto_points.items) |pt| {
                const ct = pt.tick - cl.clip.start + cl.clip.offset;
                npts += @intFromBool(pt.lane == al.id and ct >= cl.clip.offset and ct < cl.clip.offset + cl.clip.length);
            };
            if (take()) {
                rowBegin(v, "Points");
                k.text(k.fmt("{d}", .{npts}), .{ .face = .micro, .color = t.text_primary });
                k.leaf(.{ .w = .grow });
                button(v, k.fmt("{s}.clear", .{bid}), if (npts > 0) hit(.env_clear, 0) else null, "Clear the envelope in the clip", "Clear", false, 40, "button");
                rowEnd(v);
            }
            if (take()) k.text("Click the lane under the notes", .{ .face = .micro, .color = t.text_dim });
        },
    }
}

const launch_modes = [_][]const u8{ "Trigger", "Gate", "Toggle", "Repeat" };
const quant_labels = [_][]const u8{ "Global", "None", "8 Bars", "4 Bars", "2 Bars", "1 Bar", "1/2", "1/4", "1/8", "1/16", "1/32" };

fn launchBox(v: *View, cl: piano.ClipLoc, bid: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const l = cl.clip.launch;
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

// ------------------------------------------------------------------ the note editor's loop bar

/// Start marker S, end marker E (loop off) and the loop brace over the piano roll's ruler, with
/// faint lines and the loop region through the grid (the audio sample editor's loop bar).
pub fn emitLoopBar(v: *View, e: *draw.Emitter, Pp: piano.Parts, cl: piano.ClipLoc) void {
    const t = &v.tok;
    const lb = Pp.loopbar;
    const c = cl.clip;
    const G = Pp.grid;
    const full = Rect{ .x = lb.x - 12, .y = lb.y, .w = lb.w + 12, .h = G.y + G.h - lb.y };
    e.rect(lb, t.surface_raised, 0, lb);
    v.node(hit(.loopbar, c.id), lb, lb);
    if (c.loop.on and c.loop.end > c.loop.start) {
        const x0 = piano.tickX(v, Pp, c.loop.start);
        const x1 = piano.tickX(v, Pp, c.loop.end);
        e.rect(.{ .x = x0, .y = lb.y + 1, .w = @max(1, x1 - x0), .h = lb.h - 2 }, tk.withAlpha(t.accent, 150), 2, lb);
        e.rect(.{ .x = x0, .y = G.y, .w = @max(1, x1 - x0), .h = G.h }, tk.withAlpha(t.accent, 14), 0, G);
        v.node(hit(.loop_body, c.id), .{ .x = x0 + 4, .y = lb.y, .w = @max(1, x1 - x0 - 8), .h = lb.h }, lb);
        v.node(hit(.loop_l, c.id), .{ .x = x0 - 4, .y = lb.y, .w = 8, .h = lb.h }, lb);
        v.node(hit(.loop_r, c.id), .{ .x = x1 - 4, .y = lb.y, .w = 8, .h = lb.h }, lb);
    }
    const flags = [_]struct { tick: Tick, part: Part, label: []const u8, show: bool }{
        .{ .tick = c.offset, .part = .start_m, .label = "S", .show = true },
        .{ .tick = c.offset + c.length, .part = .end_m, .label = "E", .show = !c.loop.on },
    };
    for (flags) |f| {
        if (!f.show) continue;
        const x = piano.tickX(v, Pp, f.tick);
        if (x < lb.x - 10 or x > lb.x + lb.w + 10) continue;
        const fl = Rect{ .x = if (f.part == .start_m) x else x - 11, .y = lb.y, .w = 11, .h = lb.h };
        e.rect(fl, t.text_primary, 1, full);
        e.text(.micro, f.label, fl.x + 3, fl.y + 9, t.bg_app, full);
        e.rect(.{ .x = x - 0.5, .y = lb.y, .w = 1, .h = G.y + G.h - lb.y }, tk.withAlpha(t.text_primary, 120), 0, full);
        v.node(hit(f.part, c.id), fl.inset(-2), full);
    }
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    const h = switch (target) {
        .cvm => |h| h,
        else => return false,
    };
    if (h.part == .hide) {
        v.cvm.hidden = !v.cvm.hidden;
        return true;
    }
    const cl = piano.clipOf(p, v.pr.clip orelse return true) orelse return true;
    const c = cl.clip;
    const s = &v.pr;
    const al = v.batch.allocator();
    switch (h.part) {
        .hide => unreachable,
        .box => if (h.id < n_boxes) {
            const b: usize = @intCast(h.id);
            const fm = folded(v, L.panel.w, showLaunch(p, c));
            if (fm[b] and !v.cvm.collapsed[b]) {
                // folded for room: open it and fold the other open boxes instead
                for (0..n_boxes) |o| if (o != b and !fm[o]) {
                    v.cvm.collapsed[o] = true;
                };
            } else v.cvm.collapsed[b] = !fm[b];
        },
        .expand => v.cvm.expanded = !v.cvm.expanded,
        .name => {
            var r: vw.arrsel.Rename = .{ .what = .midi_clip, .id = c.id };
            const nm = c.name.slice();
            @memcpy(r.buf[0..nm.len], nm);
            r.len = nm.len;
            v.arr.rename = r;
        },
        .color => @import("ctx_menu.zig").openClip(v, c.id, x, y),
        .scale_root => s.root = (s.root + if (mods.shift) @as(u8, 11) else 1) % 12,
        .scale_mode => s.mode = @enumFromInt((@intFromEnum(s.mode) + 1) % @typeInfo(piano.ScaleMode).@"enum".fields.len),
        .fold => s.fold = !s.fold,
        .transpose => transpose(v, p, @as(i32, @intCast(h.id)) - 64),
        .fit_scale => fitScale(v, p),
        .invert => piano.noteAction(v, p, .invert),
        .reverse => piano.noteAction(v, p, .reverse),
        .legato => piano.noteAction(v, p, .legato),
        .halve => piano.noteAction(v, p, .halve),
        .double => piano.noteAction(v, p, .double),
        .dup_loop => dupLoop(v, p, cl),
        .vel, .vel_range, .chance, .release => {
            const sv = selValues(p, s);
            if (sv.n == 0) return true;
            if (clicks >= 2) { // reset: Live's defaults
                setSel(v, p, h.part, switch (h.part) {
                    .vel => 100.0 / 127.0,
                    .vel_range => 0,
                    .chance => 1,
                    else => 0.5,
                }, 0);
                return true;
            }
            const cur = switch (h.part) {
                .vel => sv.vel,
                .vel_range => sv.range,
                .chance => sv.chance,
                else => sv.release,
            };
            v.drag = .{ .cvm = .{ .part = h.part, .x0 = x, .y0 = y, .v0 = cur, .key = v.dragKey(0xD1, @intFromEnum(h.part)) } };
            v.drag_serial +%= 1;
        },
        .mpe => v.edit(.{ .set_track_mpe = .{ .track = cl.tr.id, .on = !cl.tr.mpe } }, 0),
        .env_dev => {
            const n = 3 + cl.tr.devices.items.len;
            const i = devIndex(curDev(s, cl.tr));
            setDev(v, cl.tr, devAt(if (mods.shift) (i + n - 1) % n else (i + 1) % n));
        },
        .env_ctl => nextCtl(v, cl.tr, mods.shift),
        .cc_step => s.cc = if (h.id == 0) s.cc -% 1 else s.cc +% 1,
        .env_clear => if (piano.laneAddr(s, cl.tr.id)) |addr| if (piano.laneOf(p, addr)) |lane| {
            const key = v.dragKey(0xD2, c.id);
            v.drag_serial +%= 1;
            for (p.tracks.items) |*tr| for (tr.auto_points.items) |pt| {
                if (pt.lane != lane.id or pt.tick < c.start or pt.tick >= c.start + c.length) continue;
                v.edit(.{ .remove_auto_point = .{ .point = pt.id } }, key);
            };
        },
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
        .loopbar => {},
        .start_m, .end_m, .loop_l, .loop_r, .loop_body => {
            const Pp = piano.parts(L);
            v.drag = .{ .cvm = .{ .part = h.part, .id = c.id, .x0 = x, .y0 = y, .u0 = piano.xTick(v, Pp, x), .key = v.dragKey(0xD3, c.id) } };
            v.drag_serial +%= 1;
        },
    }
    _ = al;
    return true;
}

/// Set one per-note value on every selected note (one command; `key` coalesces a drag).
fn setSel(v: *View, p: *const core.Project, part: Part, val: f32, key: u64) void {
    const s = &v.pr;
    const ed = piano.batch(v, P.NoteEdit, s.sel.count()) orelse return;
    var n: usize = 0;
    for (s.sel.keys()) |id| if (piano.noteOf(p, id)) |nt| {
        var e: P.NoteEdit = .{ .note = id, .tick = nt.tick, .length = nt.length, .key = nt.key, .velocity = nt.velocity };
        switch (part) {
            .vel => e.velocity = std.math.clamp(@round(val * 127) / 127, 1.0 / 127.0, 1),
            .vel_range => e.vel_range = std.math.clamp(@round(val * 127) / 127, -1, 1),
            .chance => e.chance = std.math.clamp(@round(val * 100) / 100, 0, 1),
            else => e.release = std.math.clamp(@round(val * 127) / 127, 0, 1),
        }
        ed[n] = e;
        n += 1;
    };
    if (n > 0) v.edit(.{ .edit_notes = .{ .edits = ed[0..n] } }, key);
}

/// Live's Transpose: the selection (else the clip) by `d` semitones; scale degrees while a scale
/// is set (±12 stays an octave). Everything moves or nothing does. One undo step.
pub fn transpose(v: *View, p: *const core.Project, d: i32) void {
    const s = &v.pr;
    const ids = piano.targetIds(v, p, v.batch.allocator()) orelse return;
    const ed = piano.batch(v, P.NoteEdit, ids.len) orelse return;
    var n: usize = 0;
    for (ids) |id| if (piano.noteOf(p, id)) |nt| {
        var k: i32 = nt.key;
        if (@abs(d) == 12 or s.mode == .off) k += d else {
            var left = @abs(d);
            while (left > 0) : (left -= 1) k = piano.stepScale(s, @intCast(std.math.clamp(k, 0, 127)), if (d > 0) 1 else -1);
        }
        if (k < 0 or k > 127) return;
        ed[n] = .{ .note = id, .tick = nt.tick, .length = nt.length, .key = @intCast(k), .velocity = nt.velocity };
        n += 1;
    };
    if (n > 0) v.edit(.{ .edit_notes = .{ .edits = ed[0..n] } }, 0);
}

/// Live 12's Fit to Scale: every target note onto the nearest key of the scale (ties go down).
pub fn fitScale(v: *View, p: *const core.Project) void {
    const s = &v.pr;
    if (s.mode == .off) return @import("areas_view.zig").say(v, "Pick a scale first (Clip ▸ Scale)", .{});
    const ids = piano.targetIds(v, p, v.batch.allocator()) orelse return;
    const ed = piano.batch(v, P.NoteEdit, ids.len) orelse return;
    var n: usize = 0;
    for (ids) |id| if (piano.noteOf(p, id)) |nt| {
        const k = piano.lockKey(s, nt.key);
        if (k == nt.key) continue;
        ed[n] = .{ .note = id, .tick = nt.tick, .length = nt.length, .key = k, .velocity = nt.velocity };
        n += 1;
    };
    if (n > 0) v.edit(.{ .edit_notes = .{ .edits = ed[0..n] } }, 0);
}

/// Live's Duplicate Loop: the notes in the loop are copied after it and the loop doubles (loop
/// off: the clip's span, and the clip doubles). One undo step.
pub fn dupLoop(v: *View, p: *const core.Project, cl: piano.ClipLoc) void {
    const c = cl.clip;
    const a: Tick = if (c.loop.on) c.loop.start else c.offset;
    const b: Tick = if (c.loop.on) c.loop.end else c.offset + c.length;
    const len = b - a;
    if (len <= 0) return;
    var n: usize = 0;
    for (cl.nt.notes.items) |nt| n += @intFromBool(nt.clip == cl.key and nt.tick >= a and nt.tick < b);
    const key = v.dragKey(0xD4, c.id);
    v.drag_serial +%= 1;
    if (n > 0) {
        const news = piano.batch(v, P.NewNote, n) orelse return;
        var i: usize = 0;
        for (cl.nt.notes.items) |nt| if (nt.clip == cl.key and nt.tick >= a and nt.tick < b) {
            news[i] = .{ .tick = nt.tick + len, .length = nt.length, .key = nt.key, .velocity = nt.velocity };
            i += 1;
        };
        v.edit(.{ .add_notes = .{ .clip = c.id, .notes = news } }, key);
    }
    if (c.loop.on) {
        v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = a, .end = b + len } }, key);
        // the arrangement clip keeps playing whole loops: it grows when it held exactly one
        if (c.length <= len) v.edit(.{ .trim_midi_clip = .{ .clip = c.id, .start = c.start, .length = c.length + len, .offset = c.offset } }, key);
    } else v.edit(.{ .trim_midi_clip = .{ .clip = c.id, .start = c.start, .length = c.length + len, .offset = c.offset } }, key);
    _ = p;
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    const d = &v.drag.cvm;
    const cl = piano.clipOf(p, v.pr.clip orelse return) orelse return;
    const c = cl.clip;
    const s = &v.pr;
    switch (d.part) {
        .vel, .vel_range, .chance, .release => {
            const fine: f64 = if (mods.shift) 0.1 else 1;
            const lo: f64 = if (d.part == .vel_range) -1 else 0;
            const val = std.math.clamp(d.v0 + v.valueDelta(d.x0, d.y0, x, y) / 127 * fine, lo, 1);
            const q: i64 = @intFromFloat(@round(val * 1000));
            if (q == d.last) return;
            d.last = q;
            setSel(v, p, d.part, @floatCast(val), d.key);
        },
        .start_m, .end_m, .loop_l, .loop_r, .loop_body => {
            const Pp = piano.parts(L);
            var u = piano.xTick(v, Pp, x);
            if (d.part == .loop_body) u = c.loop.start + (u - d.u0);
            if (!mods.cmd and s.snap) u = @divFloor(u + @divTrunc(s.grid, 2), s.grid) * s.grid;
            u = @max(0, u);
            if (u == d.last) return;
            d.last = u;
            const min_len: Tick = @max(1, @divTrunc(tpq, 16));
            switch (d.part) {
                .start_m => {
                    // the start marker: where the clip starts playing in its content; loop off, the
                    // clip's end stays (a trim that keeps the clip where it is)
                    if (c.loop.on) {
                        if (u >= c.loop.end) return;
                        v.edit(.{ .trim_midi_clip = .{ .clip = c.id, .start = c.start, .length = c.length, .offset = u } }, d.key);
                    } else {
                        const end = c.offset + c.length;
                        if (u > end - min_len) return;
                        v.edit(.{ .trim_midi_clip = .{ .clip = c.id, .start = c.start, .length = end - u, .offset = u } }, d.key);
                    }
                },
                .end_m => if (u >= c.offset + min_len) v.edit(.{ .trim_midi_clip = .{ .clip = c.id, .start = c.start, .length = u - c.offset, .offset = c.offset } }, d.key),
                .loop_l => if (u < c.loop.end - min_len + 1) v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = u, .end = c.loop.end } }, d.key),
                .loop_r => if (u > c.loop.start) v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = c.loop.start, .end = u } }, d.key),
                .loop_body => {
                    const len = c.loop.end - c.loop.start;
                    if (u == c.loop.start) return;
                    d.u0 += u - c.loop.start;
                    v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = u, .end = u + len } }, d.key);
                },
                else => {},
            }
        },
        else => {},
    }
}

// ------------------------------------------------------------------ MCP tree

/// The loop bar's handles (`clip_view.start_m` …), like the audio editor's.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    if (v.bottom != .piano or v.cv.clip != null or v.cvm.hidden) return;
    const p = v.project orelse return;
    const cl = piano.clipOf(p, v.pr.clip orelse return) orelse return;
    const F = std.fmt.bufPrint;
    var idb: [96]u8 = undefined;
    var vb: [160]u8 = undefined;
    for (v.nodes.items) |n| {
        const h = switch (n.target) {
            .cvm => |h| h,
            else => continue,
        };
        const r = n.rect.intersect(n.clip);
        const vis = r.w > 0 and r.h > 0;
        switch (h.part) {
            .loopbar, .start_m, .end_m, .loop_l, .loop_r, .loop_body => try View.put(w, first, filter, .{ .id = try F(&idb, "clip_view.{s}", .{@tagName(h.part)}), .parent = "clip_view", .role = if (h.part == .loopbar) "region" else "handle", .name = @tagName(h.part), .rect = if (vis) r else n.rect, .visible = vis, .value = try F(&vb, "{{\"offset\":{d},\"length\":{d},\"loop\":{},\"loop_start\":{d},\"loop_end\":{d}}}", .{ cl.clip.offset, cl.clip.length, cl.clip.loop.on, cl.clip.loop.start, cl.clip.loop.end }), .actions = "[\"drag\"]" }),
            else => {},
        }
    }
}
