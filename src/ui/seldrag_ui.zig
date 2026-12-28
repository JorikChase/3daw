//! Dragging selected material in the arrangement, with ⌥ = copy. Clean-room from Live 12's
//! manual (§6.7 "Moving clips": drag a clip by its title bar; §6.9 a time selection's material
//! can be dragged; "hold down the Alt (Win) / Option (Mac) modifier while dragging to copy";
//! §6.10 Cmd bypasses the grid) and black-box use:
//!   ⌥-drag a clip            a copy lands where you release, the original stays
//!   drag a selected clip     every selected clip moves (⌥: they are copied), across tracks
//!   drag inside a time       its material (clip parts inside it) moves / is copied; a click
//!   selection (clip body)    without a drag still sets the insert marker there
//! ⌥ can be pressed or released during the drag to switch between move and copy (macOS sends
//! a modifier change as a pointer move, objc.zig `flagsChanged:`). While dragging, outlines
//! show where the material lands; a copy shows the copy cursor and a "+" badge. Snapping is the
//! normal move's (⌘ bypasses it). The release is one `arrange` request (`.move` / `.copy`) =
//! one undo step; a copy's step is named "duplicate clips" (R27 History).
//! A plain single-clip drag stays view.zig's live `clip_move` / piano_ui's `midi_move`; ⌥
//! pressed during one hands it over here (`fromLive`): the clip goes back to where it was within
//! the same undo step and the copy folds into that step.
const std = @import("std");
const core = @import("core");
const vw = @import("view.zig");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const arrsel = @import("arrsel_ui.zig");
const edit_ui = @import("edit_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Id = core.Id;
const Tick = core.Tick;
const A = core.arrange;

pub const max_items = 64;

pub const Click = enum { none, select_clip, mark };

pub const State = struct {
    kind: enum { clips, range } = .clips,
    /// Dragged clips (`.clips`) and the source tracks: of the clips, or the selection's rows.
    ids: [max_items]Id = undefined,
    /// Each clip's span and track at the press (a live drag handed over may not be back yet).
    spans: [max_items]struct { track: Id, start: Tick, end: Tick } = undefined,
    n: usize = 0,
    src: [max_items]Id = undefined,
    n_src: usize = 0,
    /// Destination per source track (valid when `rows != 0`).
    to: [max_items]Id = undefined,
    rows: i32 = 0,
    range: A.Range = .{ .start = 0, .end = 0 },
    /// Earliest start of the material (the snapped reference) and the move so far.
    lo: Tick = 0,
    delta: Tick = 0,
    x0: f32 = 0,
    y0: f32 = 0,
    /// The shown-track row pressed on.
    row0: usize = 0,
    /// Track whose edit mode decides snapping (R20 slip inverts ⌘).
    snap_track: Id = core.project.none,
    copy: bool = false,
    moved: bool = false,
    /// Over the empty space below the last track: the material goes onto new tracks (B.16).
    below: bool = false,
    /// Non-zero: the undo-step key of a live drag handed over here (`fromLive`).
    group: u64 = 0,
    /// What a press without a drag does on release.
    click: Click = .none,
    click_id: Id = core.project.none,
};

fn shownRow(v: *const View, p: *const core.Project, tid: Id) ?usize {
    var shown: std.ArrayList(Id) = .empty;
    defer shown.deinit(v.gpa);
    arrsel.allTracks(v, p, &shown, v.gpa) catch return null;
    return std.mem.indexOfScalar(Id, shown.items, tid);
}

fn rowAt(v: *const View, L: Layout, p: *const core.Project, y: f32) ?usize {
    const ti = v.trackAtY(L, p, y) orelse return null;
    return shownRow(v, p, p.tracks.items[ti].id);
}

fn begin(v: *View, p: *const core.Project, x: f32, y: f32, tid: Id, copy: bool) *State {
    const s = &v.sd;
    s.* = .{ .x0 = x, .y0 = y, .copy = copy, .snap_track = tid, .row0 = shownRow(v, p, tid) orelse 0 };
    v.drag = .sel_drag;
    return s;
}

/// Drag `clips` (pressed on clip `on`, track `tid`); `copy` = ⌥ held at the press.
pub fn beginClips(v: *View, p: *const core.Project, clips: []const Id, tid: Id, x: f32, y: f32, copy: bool, on_click: Click, on: Id) void {
    const s = begin(v, p, x, y, tid, copy);
    s.kind = .clips;
    s.click = on_click;
    s.click_id = on;
    s.lo = std.math.maxInt(Tick);
    for (clips) |id| {
        if (s.n == max_items) break;
        const sp = arrsel.clipSpan(p, id) orelse continue;
        s.ids[s.n] = id;
        s.spans[s.n] = .{ .track = sp.track, .start = sp.start, .end = sp.end };
        s.n += 1;
        s.lo = @min(s.lo, sp.start);
        if (std.mem.indexOfScalar(Id, s.src[0..s.n_src], sp.track) == null and s.n_src < max_items) {
            s.src[s.n_src] = sp.track;
            s.n_src += 1;
        }
    }
    if (s.n == 0) v.drag = .none;
}

/// Drag the time selection `r` over `trs` (pressed on track `tid`).
pub fn beginRange(v: *View, p: *const core.Project, trs: []const Id, r: A.Range, tid: Id, x: f32, y: f32, copy: bool) void {
    const s = begin(v, p, x, y, tid, copy);
    s.kind = .range;
    s.click = .mark;
    s.click_id = tid;
    s.range = r;
    s.lo = r.start;
    s.n_src = @min(trs.len, max_items);
    @memcpy(s.src[0..s.n_src], trs[0..s.n_src]);
}

/// ⌥ pressed during a live single-clip drag (`clip_move` / `midi_move`): put the clip back
/// where it started — in the same undo step (`key`) when it had moved — and carry on as a copy.
pub fn fromLive(v: *View, L: Layout, p: *const core.Project, clip: Id, midi: bool, x0: f32, start0: Tick, track0: Id, last_start: Tick, last_track: Id, key: u64, x: f32, y: f32, mods: T.Mods) void {
    var group: u64 = 0;
    if (last_start != start0 or last_track != track0) {
        group = key;
        v.edit(if (midi) .{ .move_midi_clip = .{ .clip = clip, .track = track0, .start = start0 } } else .{ .move_clip = .{ .clip = clip, .track = track0, .start = start0 } }, key);
    }
    const s = begin(v, p, x0, 0, track0, true);
    s.kind = .clips;
    s.ids[0] = clip;
    const sp = arrsel.clipSpan(p, clip) orelse return;
    s.spans[0] = .{ .track = track0, .start = start0, .end = start0 + (sp.end - sp.start) };
    s.n = 1;
    s.src[0] = track0;
    s.n_src = 1;
    s.lo = start0;
    s.group = group;
    s.moved = true;
    // the row pressed on: the clip's own (the live drag kept no press y)
    if (p.trackIndex(track0)) |ti| {
        const r = v.trackRow(L, ti);
        s.y0 = r.y + r.h / 2;
    }
    drag(v, L, p, x, y, mods);
}

pub fn drag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    const s = &v.sd;
    s.copy = mods.alt;
    if (!s.moved and @abs(x - s.x0) + @abs(y - s.y0) < 3) return;
    s.moved = true;
    const start = @max(0, edit_ui.snapOn(v, s.snap_track, s.lo + v.dxToTicks(x - s.x0), mods));
    s.delta = start - s.lo;
    s.below = v.belowTracks(L, p, y);
    const row = rowAt(v, L, p, y) orelse return; // off the lanes: the tracks stay as they were
    const rows: i32 = @as(i32, @intCast(row)) - @as(i32, @intCast(s.row0));
    if (rows == 0) {
        s.rows = 0;
        return;
    }
    const ba = v.batch.allocator();
    const to = arrsel.shiftRows(v, p, s.src[0..s.n_src], rows, ba) orelse return; // at an edge: keep the last fit
    @memcpy(s.to[0..s.n_src], to);
    s.rows = rows;
}

pub fn up(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    const s = &v.sd;
    if (!s.moved) return click(v, L, p, x);
    drag(v, L, p, x, y, mods);
    const ba = v.batch.allocator();
    const src = ba.dupe(Id, s.src[0..s.n_src]) catch return;
    const to: []const Id = if (s.rows != 0 and !s.below) (ba.dupe(Id, s.to[0..s.n_src]) catch return) else &.{};
    if (s.delta == 0 and s.rows == 0 and !s.below) {
        return; // dropped where it was: nothing to do (a copy onto itself neither)
    }
    const op: A.Op = if (s.copy) .copy else .move;
    switch (s.kind) {
        .range => {
            v.req(.{ .arrange = .{ .op = op, .tracks = src, .to = to, .range = s.range, .delta = s.delta, .group = s.group, .new_tracks = s.below } });
            const dd = @max(s.delta, -s.range.start);
            arrsel.setRange(v, .{ .start = s.range.start + dd, .end = s.range.end + dd });
            if (to.len > 0) {
                if (std.mem.indexOfScalar(Id, src, v.arr.tr_anchor)) |k| v.arr.tr_anchor = to[k];
                if (std.mem.indexOfScalar(Id, src, v.arr.tr_end)) |k| v.arr.tr_end = to[k];
                if (v.sel_track) |st| if (std.mem.indexOfScalar(Id, src, st)) |k| {
                    v.sel_track = to[k];
                };
            }
        },
        .clips => {
            const ids = ba.dupe(Id, s.ids[0..s.n]) catch return;
            v.req(.{ .arrange = .{ .op = op, .clips = ids, .tracks = src, .to = to, .delta = s.delta, .group = s.group, .new_tracks = s.below } });
            const dd = @max(s.delta, -s.lo);
            if (s.copy) {
                // Live: the copies become the selection
                var at: [max_items]arrsel.DupAt = undefined;
                for (s.spans[0..s.n], 0..) |sp, k| at[k] = .{ .track = dest(s, sp.track, to), .start = sp.start + dd };
                arrsel.expectAt(v, ids, at[0..ids.len]);
            } else {
                const r = arrsel.range(v);
                if (v.arr.on) {
                    const fc = v.arr.from_clip;
                    arrsel.setRange(v, .{ .start = r.start + dd, .end = r.end + dd });
                    v.arr.from_clip = fc;
                }
                if (to.len > 0) {
                    if (std.mem.indexOfScalar(Id, src, v.arr.tr_anchor)) |k| v.arr.tr_anchor = to[k];
                    if (std.mem.indexOfScalar(Id, src, v.arr.tr_end)) |k| v.arr.tr_end = to[k];
                    if (v.sel_track) |st| if (std.mem.indexOfScalar(Id, src, st)) |k| {
                        v.sel_track = to[k];
                    };
                }
            }
        },
    }
}

fn dest(s: *const State, tid: Id, to: []const Id) Id {
    if (to.len == 0) return tid;
    const k = std.mem.indexOfScalar(Id, s.src[0..s.n_src], tid) orelse return tid;
    return to[k];
}

/// A press that did not drag: what the press alone would have done.
fn click(v: *View, L: Layout, p: *const core.Project, x: f32) void {
    const s = &v.sd;
    switch (s.click) {
        .none => {},
        // one clip of a multi-selection clicked: just it (Live)
        .select_clip => arrsel.selectClip(v, p, s.click_id),
        // inside a time selection: the insert marker (and locate while stopped), as a click does
        .mark => {
            arrsel.markAt(v, L, s.click_id, x);
            v.arr.start_marker = v.arr.t0;
            if (!v.status.playing) v.req(.{ .transport = .{ .locate = v.arr.t0 } });
        },
    }
}

/// Where the material lands while dragging: outlines (and a "+" badge for a copy).
pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    if (v.drag != .sel_drag) return;
    const s = &v.sd;
    if (!s.moved) return;
    const t = &v.tok;
    const col = if (s.copy) t.accent else t.text_secondary;
    const to: []const Id = if (s.rows != 0) s.to[0..s.n_src] else &.{};
    const dd = @max(s.delta, -s.lo);
    var badge: ?draw.Rect = null;
    switch (s.kind) {
        .clips => for (s.spans[0..s.n]) |sp| {
            const ti = p.trackIndex(dest(s, sp.track, to)) orelse continue;
            const r = ghost(v, e, L, ti, sp.start + dd, sp.end + dd, col);
            if (badge == null or r.x < badge.?.x) badge = r;
        },
        .range => for (s.src[0..s.n_src]) |tid| {
            const ti = p.trackIndex(dest(s, tid, to)) orelse continue;
            const r = ghost(v, e, L, ti, s.range.start + dd, s.range.end + dd, col);
            if (badge == null or r.x < badge.?.x) badge = r;
        },
    }
    if (s.copy) if (badge) |r| {
        const b = draw.Rect{ .x = r.x + 3, .y = r.y + 3, .w = 13, .h = 13 };
        e.rect(b, t.accent, 3, L.lanes);
        e.rect(.{ .x = b.x + 3, .y = b.y + 6, .w = 7, .h = 1.5 }, vw.inkOn(t, t.accent), 0, L.lanes);
        e.rect(.{ .x = b.x + 5.75, .y = b.y + 3, .w = 1.5, .h = 7 }, vw.inkOn(t, t.accent), 0, L.lanes);
    };
}

fn ghost(v: *View, e: *draw.Emitter, L: Layout, ti: usize, a0: Tick, a1: Tick, col: tk.Rgba) draw.Rect {
    const row = v.trackRow(L, ti);
    const x0 = v.tickToX(L, a0);
    const r = draw.Rect{ .x = x0, .y = row.y + 1, .w = @max(2, v.tickToX(L, a1) - x0), .h = row.h - 2 };
    e.rect(r, tk.withAlpha(col, 40), 2, L.lanes);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1.5 }, col, 0, L.lanes);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1.5, .w = r.w, .h = 1.5 }, col, 0, L.lanes);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1.5, .h = r.h }, col, 0, L.lanes);
    e.rect(.{ .x = r.x + r.w - 1.5, .y = r.y, .w = 1.5, .h = r.h }, col, 0, L.lanes);
    return r;
}

/// The MCP tree: the drag in progress (mode, distance, rows) for tests and usertests.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout) !void {
    if (v.drag != .sel_drag) return;
    const s = &v.sd;
    var buf: [160]u8 = undefined;
    const val = std.fmt.bufPrint(&buf, "{{\"copy\":{},\"moved\":{},\"delta\":{d},\"rows\":{d},\"n\":{d},\"range\":{}}}", .{ s.copy, s.moved, s.delta, s.rows, if (s.kind == .range) s.n_src else s.n, s.kind == .range }) catch return;
    try View.put(w, first, filter, .{ .id = "arrangement.drag", .parent = "arrangement", .role = "status", .name = if (s.copy) "Copy" else "Move", .rect = L.lanes, .visible = s.moved, .value = val });
}
