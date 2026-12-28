//! Live-style arrangement editing (docs/live-workflow.md), clean-room from Live 12's manual:
//!   selection   drag on empty lane space = time selection across tracks (Shift extends it in
//!               time and over tracks), a click = the insert marker (also locates while
//!               stopped, like Live's start marker); a clip click selects it and its time span,
//!               Cmd-click adds/removes clips, Shift-click extends the selection to the clip.
//!   edits       ⌘E split · ⌘J consolidate (D173: MIDI joins, audio renders) · ⌘⇧J crop · ⌘D duplicate · ⌘C/⌘X/⌘V copy,
//!               cut, paste · ⌫ delete · ⌘I insert silence · ⌘⇧⌫ delete time · ⌘⇧X/C/V/D
//!               cut/copy/paste/duplicate time · ←/→/↑/↓ move the selected material or clips
//!               (D118; ⌘ off the grid, ⌥ marker to clip edges) · R reverse · ⇧-drag at a clip
//!               edge stretches (stretch_ui) · ⌘⌥F / ⌘⌥⌫ fades · ⌘A select all · drag selected
//!               clips or inside a time selection to move them, ⌥-drag copies (seldrag_ui)
//!   loop        ⌘L loop the selection (toggle without one) · ⌘⇧L select the loop
//!   grid        ⌘1 narrow · ⌘2 widen · ⌘3 triplet · ⌘4 snap on/off · ⌘5 fixed / zoom-adaptive
//!   tracks      S solo · C arm · 0 activator (mute) · U fold · F1–F8 activators · ⌘R rename (D115) · ⌘⇧T MIDI
//!               track · ⌘⌥T return
//!   transport   F9 record · ⌥⇧F follow · Space after a click plays from the insert marker
//! Every edit is one `Request.arrange` (core.arrange, one undo step). Keys are workspace
//! actions (`arr.*`, `grid.*`, `track.*`, `transport.*`): a preset's `toggles` can bind an action
//! to another chord (that replaces the default) or bind a default chord to something else.
//! Selection, clipboard and grid are per-user view state (never in the project or the CRDT).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const wsp = @import("workspace.zig");
const zoom = @import("zoom_ui.zig");
const mixer = @import("mixer_ui.zig");
const seldrag = @import("seldrag_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const A = core.arrange;
const none = core.project.none;
const tpq = core.time.ticks_per_quarter;

pub const DupAt = struct { track: Id, start: Tick };

pub const State = struct {
    /// Time selection / insert marker (`t0 == t1`). `tr_anchor`/`tr_end`: the track rows it spans.
    on: bool = false,
    t0: Tick = 0,
    t1: Tick = 0,
    tr_anchor: Id = none,
    tr_end: Id = none,
    /// The range is a clicked clip's span (title-bar click), not a time selection: ⌫, ⌘D, ⌘C
    /// then act on the clip.
    from_clip: bool = false,
    /// Live's clip grammar: drag a clip by its title bar to move it, drag in its body to select
    /// time, click in its body = insert marker. null = on in the Live layout (Arrange + Session),
    /// off elsewhere (the whole clip moves, as before).
    body_selects: ?bool = null,
    /// Selected clips (audio and MIDI) beyond the classic single `View.sel_clip`.
    clips: std.ArrayList(Id) = .empty,
    /// ⌘D on clips: where the copies will land. Once they exist they become the selection
    /// (Live), so ⌘D again continues the row instead of rewriting the same copy.
    dup_follow: [16]DupAt = undefined,
    dup_n: u8 = 0,
    dup_wait: u8 = 0,
    /// The clips that ⌘D copied (pending, then of the copies now selected): when ⌘Z takes the
    /// copies away, these are selected again, so the next ⌘D works on them (Live).
    dup_pend: [16]Id = undefined,
    dup_pend_n: u8 = 0,
    dup_src: [16]Id = undefined,
    dup_src_n: u8 = 0,
    /// ⌘C / ⌘X: clips by value (core.arrange.ClipData) and the time length they cover.
    board: []A.ClipData = &.{},
    board_span: Tick = 0,
    /// Grid (Live ⌘1–⌘5): steps narrower (<0) / wider (>0) than the zoom grid, triplet, snap
    /// on, fixed grid (`fixed_ticks` frozen when switched on).
    grid_step: i8 = 0,
    triplet: bool = false,
    snap_off: bool = false,
    fixed_ticks: ?Tick = null,
    follow: bool = true,
    /// A manual horizontal scroll while playing pauses Follow until the transport stops.
    follow_hold: bool = false,
    /// The loop brace is selected (clicked): arrows edit the loop instead of clips (Live).
    loop_sel: bool = false,
    /// Live's start marker (Space plays from it; a click in the arrangement sets it, ⌘F9 too)
    /// and end marker (⌘F12). Per user, view state.
    start_marker: ?Tick = null,
    end_marker: ?Tick = null,
    /// `X`: the view before the last `Z` (zoom back).
    zoom_back: ?struct { ppq: f32, sx: f32, sy: f32 } = null,
    /// F2 / double-click a track name: inline rename of a track or clip (Enter commits, Esc
    /// cancels, Tab = next track). ⌘⇧R is the render dialog (D115).
    rename: ?Rename = null,
    /// Drag in progress started on a lane.
    drag_x0: f32 = 0,
    drag_y0: f32 = 0,
    moved: bool = false,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.clips.deinit(gpa);
        A.freeClips(gpa, s.board);
        s.board = &.{};
    }
};

pub const Rename = struct {
    what: enum { track, clip, midi_clip },
    id: Id,
    buf: [48]u8 = undefined,
    len: usize = 0,
};

pub fn range(v: *const View) A.Range {
    const s = &v.arr;
    return .{ .start = @min(s.t0, s.t1), .end = @max(s.t0, s.t1) };
}

/// Track ids the selection spans, top to bottom (the main track is never part of an edit).
pub fn tracks(v: *const View, p: *const core.Project, out: *std.ArrayList(Id), gpa: std.mem.Allocator) !void {
    const s = &v.arr;
    const a = p.trackIndex(s.tr_anchor) orelse (if (v.sel_track) |t| p.trackIndex(t) else null) orelse return;
    const b = p.trackIndex(s.tr_end) orelse a;
    for (@min(a, b)..@max(a, b) + 1) |i| {
        const t = &p.tracks.items[i];
        if (t.role == .main or isHidden(v, p, i)) continue;
        try out.append(gpa, t.id);
    }
}

fn isHidden(v: *const View, p: *const core.Project, i: usize) bool {
    return mixer.hidden(v, p, i);
}

pub fn allTracks(v: *const View, p: *const core.Project, out: *std.ArrayList(Id), gpa: std.mem.Allocator) !void {
    for (p.tracks.items, 0..) |t, i| if (t.role != .main and !isHidden(v, p, i)) try out.append(gpa, t.id);
}

/// Every selected arrangement clip (the multi-selection plus the classic single selections).
pub fn selectedClips(v: *const View, p: *const core.Project, out: *std.ArrayList(Id), gpa: std.mem.Allocator) !void {
    for (v.arr.clips.items) |id| if (core.project.findAnyClip(p, id) != null) try out.append(gpa, id);
    if (v.sel_clip) |id| if (p.findClip(id) != null and std.mem.indexOfScalar(Id, out.items, id) == null) try out.append(gpa, id);
    if (v.pr.sel_clip) |id| if (core.project.findMidiClip(p, id)) |l| {
        if (p.tracks.items[l.track].midi_clips.items[l.index].lane == none and std.mem.indexOfScalar(Id, out.items, id) == null) try out.append(gpa, id);
    };
}

/// Select one clip (and its span) as a title-bar click does.
pub fn selectClip(v: *View, p: *const core.Project, id: Id) void {
    const any = core.project.findAnyClip(p, id) orelse return;
    v.arr.dup_src_n = 0; // a new selection: an undo no longer goes back to a ⌘D's originals
    switch (any) {
        .audio => |l| {
            const c = p.tracks.items[l.track].clips.items[l.clip];
            v.sel_clip = id;
            v.pr.sel_clip = null;
            v.sel_track = p.tracks.items[l.track].id;
            setRange(v, .{ .start = c.start, .end = c.start + c.length });
        },
        .midi => |l| {
            const c = p.tracks.items[l.track].midi_clips.items[l.index];
            v.pr.sel_clip = id;
            v.sel_clip = null;
            v.sel_track = p.tracks.items[l.track].id;
            setRange(v, .{ .start = c.start, .end = c.start + c.length });
        },
    }
    v.arr.from_clip = true;
    v.arr.tr_anchor = v.sel_track.?;
    v.arr.tr_end = v.sel_track.?;
    v.arr.clips.clearRetainingCapacity();
}

pub fn clearSel(v: *View) void {
    if (v.arr.on) v.arr.start_marker = range(v).start; // Live: the marker stays where the selection began
    v.arr.on = false;
    v.arr.clips.clearRetainingCapacity();
}

pub fn setRange(v: *View, r: A.Range) void {
    v.arr.on = true;
    v.arr.from_clip = false;
    v.arr.t0 = r.start;
    v.arr.t1 = r.end;
}

// ------------------------------------------------------------------ grid (⌘1–⌘5)

/// The arrangement grid in ticks after ⌘1/⌘2/⌘3/⌘5.
pub fn gridTicks(v: *const View, bpb: u32) Tick {
    const s = &v.arr;
    var g: Tick = s.fixed_ticks orelse zoom.gridTicks(v.ppq, bpb);
    if (s.fixed_ticks == null) {
        var k = s.grid_step;
        while (k < 0 and g > @divTrunc(tpq, 32)) : (k += 1) g = @divTrunc(g, 2);
        while (k > 0 and g < core.time.bars(16, @intCast(@min(bpb, 255)))) : (k -= 1) g *= 2;
    }
    if (s.triplet) g = @divTrunc(g * 2, 3);
    return @max(1, g);
}

pub fn snapOff(v: *const View) bool {
    return v.arr.snap_off;
}

fn gridLabel(v: *const View, bpb: u32, buf: []u8) []const u8 {
    const g = gridTicks(v, bpb);
    const bar = core.time.bars(1, @intCast(@min(bpb, 255)));
    if (@mod(g, bar) == 0) return std.fmt.bufPrint(buf, "{d} bar{s}", .{ @divTrunc(g, bar), if (g == bar) "" else "s" }) catch "";
    // fraction of a whole note
    const whole = 4 * tpq;
    const den = @divTrunc(whole, g);
    return std.fmt.bufPrint(buf, "1/{d}{s}", .{ den, if (v.arr.triplet) "T" else "" }) catch "";
}

// ------------------------------------------------------------------ pointer

pub fn bodySelects(v: *const View) bool {
    return v.arr.body_selects orelse av.liveStyle(v);
}

/// Clip title strip height (view.zig draws a 13 pt strip on every arrangement clip).
const strip_h: f32 = 13;

fn startTimeSel(v: *View, L: Layout, tid: Id, x: f32, y: f32, mods: T.Mods) void {
    const t = @max(0, v.snap(v.xToTick(L, @max(x, L.lanes.x)), mods));
    if (mods.shift and v.arr.on) {
        v.arr.t1 = t;
        v.arr.tr_end = tid;
    } else {
        v.arr.on = true;
        v.arr.t0 = t;
        v.arr.t1 = t;
        v.arr.tr_anchor = tid;
        v.arr.tr_end = tid;
        v.arr.clips.clearRetainingCapacity();
    }
    v.arr.from_clip = false;
    v.sel_track = tid;
    v.sel_clip = null;
    v.pr.sel_clip = null;
    v.arr.drag_x0 = x;
    v.arr.drag_y0 = y;
    v.arr.moved = false;
    v.drag = .{ .tsel = .{} };
}

/// Before the generic arrangement handling: lane drags make time selections; Cmd/Shift clicks
/// on clips build a multi-selection. True if consumed.
pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    v.arr.loop_sel = switch (target) {
        .loop_body, .loop_l, .loop_r => true, // the loop brace: arrows edit it now
        else => false,
    };
    if (clicks >= 2) return false; // double-clicks keep their meaning (open clip; on an empty MIDI lane nothing, D177 J8)
    switch (target) {
        .lane => |tid| {
            if (x < L.lanes.x or x >= L.lanes.x + L.lanes.w) return false; // D117: headers may be on the right
            startTimeSel(v, L, tid, x, y, mods);
            return true;
        },
        .arrangement => {
            clearSel(v);
            return false;
        },
        .clip, .midi_clip => |id| {
            const any = core.project.findAnyClip(p, id) orelse return false;
            const ti, const c0, const c1 = switch (any) {
                .audio => |l| .{ l.track, p.tracks.items[l.track].clips.items[l.clip].start, p.tracks.items[l.track].clips.items[l.clip].start + p.tracks.items[l.track].clips.items[l.clip].length },
                .midi => |l| .{ l.track, p.tracks.items[l.track].midi_clips.items[l.index].start, p.tracks.items[l.track].midi_clips.items[l.index].start + p.tracks.items[l.track].midi_clips.items[l.index].length },
            };
            const tid = p.tracks.items[ti].id;
            const lane = switch (any) {
                .audio => |l| p.tracks.items[l.track].clips.items[l.clip].lane,
                .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].lane,
            };
            if (!mods.cmd and bodySelects(v) and y > v.trackRow(L, ti).y + 1 + strip_h) { // in the body
                // Live: a drag inside the time selection moves its material (⌥: copies it); a
                // click there still sets the insert marker (seldrag_ui)
                if (!mods.shift and lane == none and !v.arr.from_clip and inSelection(v, p, tid, x)) {
                    var trs: std.ArrayList(Id) = .empty;
                    tracks(v, p, &trs, v.batch.allocator()) catch {};
                    seldrag.beginRange(v, p, trs.items, range(v), tid, x, y, mods.alt);
                    return true;
                }
                startTimeSel(v, L, tid, x, y, mods);
                return true;
            }
            if (mods.cmd) { // add / remove from the selection, no drag
                var cur: std.ArrayList(Id) = .empty;
                defer cur.deinit(v.gpa);
                selectedClips(v, p, &cur, v.gpa) catch {};
                v.arr.clips.clearRetainingCapacity();
                var removed = false;
                for (cur.items) |cid| {
                    if (cid == id) removed = true else v.arr.clips.append(v.gpa, cid) catch {};
                }
                if (!removed) v.arr.clips.append(v.gpa, id) catch {};
                v.sel_clip = null;
                v.pr.sel_clip = null;
                v.arr.on = false;
                return true;
            }
            if (mods.shift and v.arr.on) { // extend the time selection to cover the clip
                const r = range(v);
                v.arr.t0 = @min(r.start, c0);
                v.arr.t1 = @max(r.end, c1);
                v.arr.tr_end = tid;
                return true;
            }
            // a clip of the multi-selection: they all move (⌥: are copied); a click without a
            // drag selects just this one (seldrag_ui)
            if (lane == none and !mods.shift and std.mem.indexOfScalar(Id, v.arr.clips.items, id) != null and v.arr.clips.items.len > 1) {
                var cur: std.ArrayList(Id) = .empty;
                defer cur.deinit(v.gpa);
                selectedClips(v, p, &cur, v.gpa) catch {};
                seldrag.beginClips(v, p, cur.items, tid, x, y, mods.alt, .select_clip, id);
                return true;
            }
            // ⌥-drag on a clip: a copy lands where it is released (Live). On a take lane ⌥-drag
            // moves the clip instead (takes_ui: a plain drag there swipes a comp).
            if (mods.alt and lane == none) {
                selectClip(v, p, id);
                seldrag.beginClips(v, p, &.{id}, tid, x, y, true, .none, id);
                return true;
            }
            // plain click: this clip and its span; the normal move drag follows
            v.arr.clips.clearRetainingCapacity();
            v.arr.on = true;
            v.arr.t0 = c0;
            v.arr.t1 = c1;
            v.arr.tr_anchor = tid;
            v.arr.tr_end = tid;
            v.arr.from_clip = true;
            return false;
        },
        else => return false,
    }
}

/// (track `tid`, x) lies inside the time selection (its time range and its tracks).
pub fn inSelection(v: *View, p: *const core.Project, tid: Id, x: f32) bool {
    if (!v.arr.on) return false;
    const r = range(v);
    const t = v.xToTick(v.layout(), x);
    if (r.end <= r.start or t < r.start or t > r.end) return false;
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(v.gpa);
    tracks(v, p, &ids, v.gpa) catch return false;
    return std.mem.indexOfScalar(Id, ids.items, tid) != null;
}

/// The insert marker on track `tid` at x (snapped), as a plain click sets it.
pub fn markAt(v: *View, L: Layout, tid: Id, x: f32) void {
    const t = @max(0, v.snap(v.xToTick(L, @max(x, L.lanes.x)), .{}));
    setRange(v, .{ .start = t, .end = t });
    v.arr.tr_anchor = tid;
    v.arr.tr_end = tid;
    v.arr.clips.clearRetainingCapacity();
    v.sel_track = tid;
    v.sel_clip = null;
    v.pr.sel_clip = null;
}

pub fn drag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    if (!v.arr.moved and @abs(x - v.arr.drag_x0) + @abs(y - v.arr.drag_y0) < 3) return;
    v.arr.moved = true;
    v.arr.t1 = @max(0, v.snap(v.xToTick(L, @max(x, L.lanes.x)), mods));
    if (v.trackAtY(L, p, y)) |i| v.arr.tr_end = p.tracks.items[i].id;
}

/// Live's start marker: it follows the selection. A time selection, a click (insert marker)
/// or a selected clip puts it at the selection's start; with ⌘-clicked clips, the earliest.
/// Without a selection it stays where the last one began (or ⌘F9 put it).
pub fn startMarker(v: *const View, p: *const core.Project) ?Tick {
    if (v.arr.on) return range(v).start;
    var best: ?Tick = null;
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(v.gpa);
    selectedClips(v, p, &ids, v.gpa) catch {};
    for (ids.items) |id| {
        const t: Tick = switch (core.project.findAnyClip(p, id) orelse continue) {
            .audio => |l| p.tracks.items[l.track].clips.items[l.clip].start,
            .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].start,
        };
        best = if (best) |b| @min(b, t) else t;
    }
    return best orelse v.arr.start_marker;
}

/// Release: a click without a drag set the insert marker; while stopped it also locates.
pub fn up(v: *View) void {
    if (!v.arr.moved) v.arr.start_marker = v.arr.t0; // Live: a click sets the start marker
    if (!v.arr.moved and !v.status.playing) v.req(.{ .transport = .{ .locate = v.arr.t0 } });
}

/// Start / end markers in the ruler: a small triangle each (start: text colour, end: dim).
pub fn emitMarkers(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    for ([_]?Tick{ startMarker(v, p), v.arr.end_marker }, 0..) |m, k| if (m) |tick| {
        const x = v.tickToX(L, tick);
        if (x < L.ruler.x or x > L.ruler.x + L.ruler.w) continue;
        e.triangle(.{ .x = x - @as(f32, if (k == 0) 0 else 7), .y = L.ruler.y + L.ruler.h - 8, .w = 7, .h = 8 }, if (k == 0) t.text_primary else t.text_dim, L.ruler);
    };
}

/// Follow (⌥⇧F): while playing, page the arrangement when the playhead leaves the view.
pub fn followPlayhead(v: *View) void {
    if (!v.status.playing) {
        v.arr.follow_hold = false;
        return;
    }
    if (!v.arr.follow or v.arr.follow_hold or v.follow != null) return;
    const L = v.layout();
    if (L.lanes.w <= 0) return;
    const x = v.tickToX(L, v.status.playhead);
    if (x > L.lanes.x + L.lanes.w - 8 or x < L.lanes.x) v.scroll_x = @max(0, v.scroll_x + (x - L.lanes.x) - L.lanes.w * 0.1);
}

// ------------------------------------------------------------------ drawing + tree

pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    if (v.arr.on) {
        const r = range(v);
        var ids: std.ArrayList(Id) = .empty;
        defer ids.deinit(v.gpa);
        tracks(v, p, &ids, v.gpa) catch {};
        for (ids.items) |tid| {
            const i = p.trackIndex(tid) orelse continue;
            const row = v.trackRow(L, i);
            if (r.end > r.start) {
                const x0 = v.tickToX(L, r.start);
                const x1 = v.tickToX(L, r.end);
                e.rect(.{ .x = x0, .y = row.y, .w = x1 - x0, .h = row.h }, tk.withAlpha(t.accent, 48), 0, L.lanes);
            } else {
                const x = v.tickToX(L, r.start);
                e.rect(.{ .x = x - 0.5, .y = row.y, .w = 1, .h = row.h }, t.text_primary, 0, L.lanes);
            }
        }
    }
    // extra selected clips: an accent outline
    for (v.arr.clips.items) |id| if (p.findClip(id)) |loc| {
        const r = v.clipRect(L, loc.track, &p.tracks.items[loc.track].clips.items[loc.clip]);
        outline(e, r, t.accent, L.lanes);
    } else if (core.project.findMidiClip(p, id)) |l| {
        const c = p.tracks.items[l.track].midi_clips.items[l.index];
        const row = v.trackRow(L, l.track);
        const x0 = v.tickToX(L, c.start);
        outline(e, .{ .x = x0, .y = row.y + 1, .w = v.tickToX(L, c.start + c.length) - x0, .h = row.h - 2 }, t.accent, L.lanes);
    };
}

fn outline(e: *draw.Emitter, r: Rect, c: tk.Rgba, clip: Rect) void {
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1.5 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1.5, .w = r.w, .h = 1.5 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1.5, .h = r.h }, c, 0, clip);
    e.rect(.{ .x = r.x + r.w - 1.5, .y = r.y, .w = 1.5, .h = r.h }, c, 0, clip);
}

/// `arrangement.selection` node: the time selection, its tracks, the selected clips, the grid.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout) !void {
    const p = v.project orelse return;
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(v.gpa);
    tracks(v, p, &ids, v.gpa) catch {};
    var cl: std.ArrayList(Id) = .empty;
    defer cl.deinit(v.gpa);
    selectedClips(v, p, &cl, v.gpa) catch {};
    var aw: std.Io.Writer.Allocating = .init(v.gpa);
    defer aw.deinit();
    const r = range(v);
    var gb: [24]u8 = undefined;
    try aw.writer.print("{{\"on\":{},\"start\":{d},\"end\":{d},\"tracks\":[", .{ v.arr.on, r.start, r.end });
    for (ids.items, 0..) |id, k| try aw.writer.print("{s}{d}", .{ if (k == 0) "" else ",", id });
    try aw.writer.writeAll("],\"clips\":[");
    for (cl.items, 0..) |id, k| try aw.writer.print("{s}{d}", .{ if (k == 0) "" else ",", id });
    try aw.writer.print("],\"clipboard\":{d},\"grid\":\"{s}\",\"grid_ticks\":{d},\"snap\":{},\"triplet\":{},\"fixed\":{},\"follow\":{}}}", .{ v.arr.board.len, gridLabel(v, p.beats_per_bar, &gb), gridTicks(v, p.beats_per_bar), !v.arr.snap_off, v.arr.triplet, v.arr.fixed_ticks != null, v.arr.follow });
    try View.put(w, first, filter, .{ .id = "arrangement.selection", .parent = "arrangement", .role = "status", .name = "Selection", .rect = L.lanes, .visible = v.arr.on or cl.items.len > 0, .value = aw.written() });
}

// ------------------------------------------------------------------ keys

const Default = struct { action: []const u8, chord: []const u8 };

/// Live 12's functional bindings (manual §42) for the actions above. A preset rebinds an action
/// by naming it in its `toggles`, or takes a chord by binding it to another action.
pub const defaults = [_]Default{
    .{ .action = "arr.split", .chord = "Cmd+E" },
    .{ .action = "arr.consolidate", .chord = "Cmd+J" },
    .{ .action = "arr.crop", .chord = "Cmd+Shift+J" },
    .{ .action = "arr.duplicate", .chord = "Cmd+D" },
    .{ .action = "arr.copy", .chord = "Cmd+C" },
    .{ .action = "arr.cut", .chord = "Cmd+X" },
    .{ .action = "arr.paste", .chord = "Cmd+V" },
    .{ .action = "arr.delete", .chord = "Delete" },
    .{ .action = "arr.delete", .chord = "Backspace" },
    .{ .action = "arr.select_all", .chord = "Cmd+A" },
    .{ .action = "arr.insert_silence", .chord = "Cmd+I" },
    .{ .action = "arr.delete_time", .chord = "Cmd+Shift+Delete" },
    .{ .action = "arr.delete_time", .chord = "Cmd+Shift+Backspace" },
    .{ .action = "arr.cut_time", .chord = "Cmd+Shift+X" },
    .{ .action = "arr.copy_time", .chord = "Cmd+Shift+C" },
    .{ .action = "arr.paste_time", .chord = "Cmd+Shift+V" },
    .{ .action = "arr.duplicate_time", .chord = "Cmd+Shift+D" },
    .{ .action = "arr.loop_selection", .chord = "Cmd+L" },
    .{ .action = "arr.select_loop", .chord = "Cmd+Shift+L" },
    .{ .action = "arr.fades", .chord = "Cmd+Opt+F" },
    .{ .action = "arr.delete_fades", .chord = "Cmd+Opt+Delete" },
    .{ .action = "arr.delete_fades", .chord = "Cmd+Opt+Backspace" },
    .{ .action = "arr.nudge_left", .chord = "Left" },
    .{ .action = "arr.nudge_right", .chord = "Right" },
    .{ .action = "arr.reverse", .chord = "R" },
    .{ .action = "grid.narrow", .chord = "Cmd+1" },
    .{ .action = "grid.widen", .chord = "Cmd+2" },
    .{ .action = "grid.triplet", .chord = "Cmd+3" },
    .{ .action = "grid.snap", .chord = "Cmd+4" },
    .{ .action = "grid.fixed", .chord = "Cmd+5" },
    .{ .action = "track.solo", .chord = "S" },
    .{ .action = "track.arm", .chord = "C" },
    .{ .action = "track.activate", .chord = "0" },
    .{ .action = "track.fold", .chord = "U" },
    .{ .action = "track.add_midi", .chord = "Cmd+Shift+T" },
    .{ .action = "track.add_return", .chord = "Cmd+Opt+T" },
    .{ .action = "track.activate.1", .chord = "F1" },
    .{ .action = "track.activate.2", .chord = "F2" }, // D115: as in Live
    .{ .action = "track.activate.3", .chord = "F3" },
    .{ .action = "track.activate.4", .chord = "F4" },
    .{ .action = "track.activate.5", .chord = "F5" },
    .{ .action = "track.activate.6", .chord = "F6" },
    .{ .action = "track.activate.7", .chord = "F7" },
    .{ .action = "track.activate.8", .chord = "F8" },
    .{ .action = "transport.record", .chord = "F9" },
    .{ .action = "transport.follow", .chord = "Opt+Shift+F" },
    .{ .action = "transport.metronome", .chord = "O" },
    .{ .action = "transport.tap_tempo", .chord = "T" },
    .{ .action = "arr.rename", .chord = "Cmd+R" }, // D115: Live's rename
    .{ .action = "file.render", .chord = "Cmd+Shift+R" }, // D115: Live's Export Audio/Video
    .{ .action = "transport.play_from_start", .chord = "Space" },
    .{ .action = "arr.zoom_back", .chord = "X" },
    .{ .action = "arr.fit_height", .chord = "H" },
    .{ .action = "arr.fit_width", .chord = "W" },
    .{ .action = "transport.start_marker", .chord = "Cmd+F9" },
    .{ .action = "transport.end_marker", .chord = "Cmd+F12" },
    .{ .action = "arr.loop_start_here", .chord = "Cmd+F10" },
    .{ .action = "arr.loop_end_here", .chord = "Cmd+F11" },
    .{ .action = "arr.loop_up", .chord = "Up" },
    .{ .action = "arr.loop_down", .chord = "Down" },
    .{ .action = "arr.select_up", .chord = "Up" },
    .{ .action = "arr.select_down", .chord = "Down" },
    .{ .action = "arr.extend_left", .chord = "Shift+Left" },
    .{ .action = "arr.extend_right", .chord = "Shift+Right" },
    .{ .action = "arr.extend_up", .chord = "Shift+Up" },
    .{ .action = "arr.extend_down", .chord = "Shift+Down" },
    .{ .action = "arr.deactivate", .chord = "Cmd+0" },
    .{ .action = "arr.insert_midi_clip", .chord = "Cmd+Shift+M" },
    .{ .action = "arr.loop_double", .chord = "Cmd+Up" },
    .{ .action = "arr.loop_halve", .chord = "Cmd+Down" },
    .{ .action = "arr.loop_shorten", .chord = "Cmd+Left" },
    .{ .action = "arr.loop_lengthen", .chord = "Cmd+Right" },
    // D118: after the loop brace's own ⌘←/⌘→ (only while it is selected)
    .{ .action = "arr.nudge_fine_left", .chord = "Cmd+Left" },
    .{ .action = "arr.nudge_fine_right", .chord = "Cmd+Right" },
    .{ .action = "arr.nudge_edge_left", .chord = "Opt+Left" },
    .{ .action = "arr.nudge_edge_right", .chord = "Opt+Right" },
    .{ .action = "arr.automation", .chord = "A" },
};

// ------------------------------------------------------------------ F2 rename (inline)

/// Double-click on a track name: rename that track.
pub fn renameTrack(v: *View, p: *const core.Project, id: Id) bool {
    v.sel_track = id;
    v.sel_clip = null;
    v.pr.sel_clip = null;
    v.arr.clips.clearRetainingCapacity();
    return startRename(v, p);
}

fn startRename(v: *View, p: *const core.Project) bool {
    // a selected clip first, else the selected track
    var cl: std.ArrayList(Id) = .empty;
    defer cl.deinit(v.gpa);
    selectedClips(v, p, &cl, v.gpa) catch {};
    var r: Rename = undefined;
    if (cl.items.len == 1) {
        const id = cl.items[0];
        switch (core.project.findAnyClip(p, id) orelse return false) {
            .audio => r = .{ .what = .clip, .id = id },
            .midi => r = .{ .what = .midi_clip, .id = id },
        }
        const name = switch (core.project.findAnyClip(p, id).?) {
            .audio => |l| p.tracks.items[l.track].clips.items[l.clip].name.slice(),
            .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].name.slice(),
        };
        @memcpy(r.buf[0..name.len], name);
        r.len = name.len;
    } else {
        const tid = v.sel_track orelse return false;
        const i = p.trackIndex(tid) orelse return false;
        r = .{ .what = .track, .id = tid };
        const name = p.tracks.items[i].name.slice();
        @memcpy(r.buf[0..name.len], name);
        r.len = name.len;
    }
    v.arr.rename = r;
    return true;
}

fn commitRename(v: *View) void {
    const r = v.arr.rename orelse return;
    v.arr.rename = null;
    const name = core.Name.from(r.buf[0..r.len]);
    switch (r.what) {
        .track => v.edit(.{ .rename_track = .{ .track = r.id, .name = name } }, 0),
        .clip => v.edit(.{ .rename_clip = .{ .clip = r.id, .name = name } }, 0),
        .midi_clip => v.edit(.{ .rename_midi_clip = .{ .clip = r.id, .name = name } }, 0),
    }
}

/// Keys while renaming. Always consumes them.
pub fn renameKey(v: *View, key: T.Key, mods: T.Mods) void {
    const r = &(v.arr.rename orelse return);
    _ = r;
    switch (key) {
        .escape => v.arr.rename = null,
        .enter => commitRename(v),
        .backspace, .delete => {
            const rr = &v.arr.rename.?;
            if (mods.cmd or mods.alt) rr.len = 0 else rr.len -|= 1;
        },
        .tab => { // Live: Tab renames the next track
            const was = v.arr.rename.?;
            commitRename(v);
            if (was.what != .track) return;
            const p = v.project orelse return;
            const i = p.trackIndex(was.id) orelse return;
            var k = i + 1;
            while (k < p.tracks.items.len and p.tracks.items[k].role == .main) k += 1;
            if (k >= p.tracks.items.len) return;
            v.sel_track = p.tracks.items[k].id;
            _ = startRename(v, p);
        },
        else => {},
    }
}

pub fn renameText(v: *View, s: []const u8) void {
    const r = &(v.arr.rename orelse return);
    _ = r;
    const rr = &v.arr.rename.?;
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f) continue;
        if (rr.len >= rr.buf.len) break;
        rr.buf[rr.len] = ch;
        rr.len += 1;
    }
}

/// The rename field over the track name or the clip's title strip.
pub fn emitRename(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const r = v.arr.rename orelse return;
    const t = &v.tok;
    const box: Rect = switch (r.what) {
        .track => blk: {
            const i = p.trackIndex(r.id) orelse return;
            break :blk vw.headerPartsFor(v, L, v.trackRow(L, i), p.tracks.items[i].role).name;
        },
        .clip => blk: {
            const loc = p.findClip(r.id) orelse return;
            const cr = v.clipRect(L, loc.track, &p.tracks.items[loc.track].clips.items[loc.clip]);
            break :blk .{ .x = cr.x, .y = cr.y, .w = @max(cr.w, 120), .h = 15 };
        },
        .midi_clip => blk: {
            const l = core.project.findMidiClip(p, r.id) orelse return;
            const c = p.tracks.items[l.track].midi_clips.items[l.index];
            const row = v.trackRow(L, l.track);
            const x0 = v.tickToX(L, c.start);
            break :blk .{ .x = x0, .y = row.y + 1, .w = @max(v.tickToX(L, c.start + c.length) - x0, 120), .h = 15 };
        },
    };
    const full = Rect{ .w = L.w, .h = L.h };
    e.rect(box, t.surface_inset, 2, full);
    outline(e, box, t.accent, full);
    e.text(.sm, r.buf[0..r.len], box.x + 4, box.y + 12, t.text_primary, box);
    const cx = box.x + 4 + e.measure(.sm, r.buf[0..r.len]);
    e.rect(.{ .x = cx + 1, .y = box.y + 2, .w = 1, .h = box.h - 4 }, t.text_primary, 0, box); // static caret (D36)
    v.node(.arrangement, box, full);
}

/// Default bindings, after the preset's own keys and the focused editors (Session, automation
/// selection, piano roll) had their turn. True if used.
pub fn keyDown(v: *View, key: T.Key, mods: T.Mods) bool {
    const w = av.cur(v);
    for (defaults) |d| {
        const c = wsp.parseChord(d.chord) orelse continue;
        if (c.key != key or !wsp.modsEql(c.mods, mods)) continue;
        // the preset rebinds this action, or uses this chord for something else
        var taken = false;
        for (w.keys) |b| {
            if (b.action.eql(d.action) or (b.key == key and wsp.modsEql(b.mods, mods))) taken = true;
        }
        if (taken) continue;
        if (run(v, d.action)) return true;
    }
    return false;
}

/// Which panel the keys go to (Live: one panel has the focus, shown by its outline). A click in
/// an area focuses it without changing its selection; with no focused area yet, the area under
/// the pointer decides (the legacy bottom panel counts as the detail view).
pub const Panel = enum { arrangement, session, detail, browser, other };

pub fn keyPanel(v: *const View) Panel {
    const t = av.tree(v);
    const L = v.layout();
    const focused = t.focus != at.nil and t.focus < t.n_nodes and t.nodes[t.focus].live;
    if (!focused and L.panel.w > 0 and L.panel.h > 0 and L.panel.contains(v.pointer[0], v.pointer[1])) return .detail;
    // nothing focused yet and the pointer off the lanes: an open piano roll keeps its keys
    if (!focused and v.bottom == .piano and v.pr.clip != null and !L.arr.contains(v.pointer[0], v.pointer[1])) return .detail;
    const i = if (focused) t.focus else (av.areaUnderPointer(v) orelse return .arrangement);
    if (i == v.ws.detail) return .detail;
    return switch (t.nodes[i].editor) {
        .arrangement => .arrangement,
        .session => .session,
        .browser => .browser,
        .clip, .device_chain => .detail,
        .tool, .step_seq, .patterns, .mixer, .organism, .specimen_lab, .synth_station, .orbs => .other,
        else => .arrangement,
    };
}

/// A click focuses the area under it (kind `.area`; bars such as the control bar keep the
/// focus where it was). The Session grid's own key focus follows.
pub fn focusAt(v: *View, x: f32, y: f32) void {
    _ = .{ x, y };
    const i = av.areaUnderPointer(v) orelse return;
    const t = av.tree(v);
    if (t.nodes[i].kind != .area) return;
    t.focus = i;
    if (t.nodes[i].editor != .session) v.sess.focus = false;
}

/// The keyboard focus is in the arrangement, not in an editor with its own keys.
fn inArrangement(v: *View) bool {
    if (v.sess.focus) return false;
    const L = v.layout();
    if (L.arr.w <= 0 or L.ruler.h <= 0) return false;
    return keyPanel(v) == .arrangement;
}

// ------------------------------------------------------------------ browser keys (focused)

/// ↑/↓ move the browser highlight over the visible rows, → opens and ← closes a folder.
pub fn browserKey(v: *View, key: T.Key, mods: T.Mods) bool {
    if (mods.cmd or mods.alt or mods.ctrl or keyPanel(v) != .browser) return false;
    if (@import("live_browser_ui.zig").on(v)) return @import("live_browser_ui.zig").focusKey(v, key); // D117
    const b = &v.ws.browser;
    const Row = struct { folder: usize, item: ?usize };
    var rows: [1024]Row = undefined;
    var n: usize = 0;
    for (0..b.open.len) |f| {
        if (n == rows.len) break;
        rows[n] = .{ .folder = f, .item = null };
        n += 1;
        if (!b.open[f]) continue;
        for (b.items.items, 0..) |it, k| if (it.folder == f and it.key < T.place_key and n < rows.len) {
            rows[n] = .{ .folder = f, .item = k };
            n += 1;
        };
    }
    var cur: ?usize = null;
    for (rows[0..n], 0..) |r, k| if (r.item != null and b.sel != null and r.item.? == b.sel.?) {
        cur = k;
    };
    switch (key) {
        .up, .down => {
            var k: isize = if (cur) |c| @intCast(c) else -1;
            while (true) {
                k += if (key == .down) 1 else -1;
                if (k < 0 or k >= n) return true;
                if (rows[@intCast(k)].item) |it| {
                    b.sel = @intCast(it);
                    return true;
                }
            }
        },
        .left, .right => {
            const c = cur orelse return true;
            b.open[rows[c].folder] = key == .right;
            if (key == .left) b.sel = null;
            return true;
        },
        else => return false,
    }
}

/// Run one action. False = not applicable here (the key falls through to other handlers).
pub fn run(v: *View, action_in: []const u8) bool {
    const p = v.project orelse return false;
    const eq = std.mem.eql;
    // the Live preset names some of these actions after Live's menu (R18): same behaviour
    const aliases = [_][2][]const u8{
        .{ "track.height.optimize", "arr.fit_height" },
        .{ "track.width.optimize", "arr.fit_width" },
        .{ "zoom.back", "arr.zoom_back" },
        .{ "mode.automation", "arr.automation" },
    };
    var action = action_in;
    for (aliases) |a| if (eq(u8, action_in, a[0])) {
        action = a[1];
    };
    // transport / grid / track actions work anywhere the arrangement is shown
    if (eq(u8, action, "transport.record")) {
        v.req(.{ .transport = .record });
        return true;
    }
    if (eq(u8, action, "transport.follow")) {
        v.arr.follow = !v.arr.follow;
        av.say(v, "Follow {s}", .{if (v.arr.follow) "on" else "off"});
        return true;
    }
    if (eq(u8, action, "transport.play_from_start")) { // Live: Space plays from the start marker
        // Live: Space plays from the start of the selection (the start marker follows it)
        if (!v.status.playing) if (startMarker(v, p)) |s| {
            v.arr.start_marker = s;
            v.req(.{ .transport = .{ .locate = s } });
        };
        v.req(.{ .transport = .toggle_play });
        return true;
    }
    if (eq(u8, action, "transport.start_marker") or eq(u8, action, "transport.end_marker")) {
        const at_t = if (v.arr.on) range(v).start else v.status.playhead;
        if (eq(u8, action, "transport.start_marker")) v.arr.start_marker = at_t else v.arr.end_marker = at_t;
        return true;
    }
    if (eq(u8, action, "file.render")) { // D111/D115: ⌘⇧R, anywhere
        @import("render_ui.zig").open(v, p);
        return true;
    }
    if (eq(u8, action, "transport.metronome")) {
        v.req(.{ .transport = .{ .metronome = null } });
        return true;
    }
    if (eq(u8, action, "transport.tap_tempo")) { // Live's Tap Tempo (Live leaves it unbound; T here)
        v.req(.{ .transport = .tap_tempo });
        return true;
    }
    if (std.mem.startsWith(u8, action, "grid.")) return gridAction(v, p, action["grid.".len..]);
    if (std.mem.startsWith(u8, action, "track.")) return trackAction(v, p, action["track.".len..]);
    if (!std.mem.startsWith(u8, action, "arr.")) return false;
    if (!inArrangement(v)) return false;
    const op = action["arr.".len..];
    // the automation editor keeps ⌘C/⌘V/⌫ while it has a point selection (D31)
    if (v.ae.sel.count() > 0 and (eq(u8, op, "copy") or eq(u8, op, "paste") or eq(u8, op, "delete") or eq(u8, op, "cut"))) return false;
    return arrAction(v, p, op);
}

fn reqTracks(v: *View, p: *const core.Project) []const Id {
    var l: std.ArrayList(Id) = .empty;
    tracks(v, p, &l, v.batch.allocator()) catch {};
    return l.items;
}

fn reqClips(v: *View, p: *const core.Project) []const Id {
    var l: std.ArrayList(Id) = .empty;
    selectedClips(v, p, &l, v.batch.allocator()) catch {};
    return l.items;
}

fn send(v: *View, r: A.Request) void {
    v.req(.{ .arrange = r });
}

/// Where `core.arrange.duplicateClips` puts the copies of `cls`: each one the clips' joint span
/// later, on its own track.
fn expectCopies(v: *View, p: *const core.Project, cls: []const Id) void {
    var lo: Tick = std.math.maxInt(Tick);
    var hi: Tick = std.math.minInt(Tick);
    for (cls) |id| if (clipSpan(p, id)) |sp| {
        lo = @min(lo, sp.start);
        hi = @max(hi, sp.end);
    };
    v.arr.dup_n = 0;
    v.arr.dup_wait = 0;
    v.arr.dup_pend_n = @intCast(@min(cls.len, v.arr.dup_pend.len));
    @memcpy(v.arr.dup_pend[0..v.arr.dup_pend_n], cls[0..v.arr.dup_pend_n]);
    if (hi <= lo) return;
    for (cls) |id| if (clipSpan(p, id)) |sp| {
        if (v.arr.dup_n == v.arr.dup_follow.len) break;
        v.arr.dup_follow[v.arr.dup_n] = .{ .track = sp.track, .start = sp.start + (hi - lo) };
        v.arr.dup_n += 1;
    };
}

pub fn clipSpan(p: *const core.Project, id: Id) ?struct { track: Id, start: Tick, end: Tick } {
    const any = core.project.findAnyClip(p, id) orelse return null;
    return switch (any) {
        .audio => |l| blk: {
            const c = p.tracks.items[l.track].clips.items[l.clip];
            break :blk .{ .track = p.tracks.items[l.track].id, .start = c.start, .end = c.start + c.length };
        },
        .midi => |l| blk: {
            const c = p.tracks.items[l.track].midi_clips.items[l.index];
            break :blk .{ .track = p.tracks.items[l.track].id, .start = c.start, .end = c.start + c.length };
        },
    };
}

/// ⌥-drag: copies of `srcs` will appear at `at` (same order): select them once they exist (as
/// after ⌘D), and an undo selects the originals again.
pub fn expectAt(v: *View, srcs: []const Id, where: []const DupAt) void {
    const n = @min(srcs.len, where.len, v.arr.dup_follow.len);
    v.arr.dup_wait = 0;
    v.arr.dup_n = @intCast(n);
    @memcpy(v.arr.dup_follow[0..n], where[0..n]);
    v.arr.dup_pend_n = @intCast(n);
    @memcpy(v.arr.dup_pend[0..n], srcs[0..n]);
}

/// The copies a clip ⌘D asked for, once the project has them: select them (one: as a title-bar
/// click does; several: the multi-selection). Gives up after a few frames (the edit failed).
pub fn followCopies(v: *View, p: *const core.Project) void {
    if (v.arr.dup_n == 0) return;
    var ids: [16]Id = undefined;
    for (v.arr.dup_follow[0..v.arr.dup_n], 0..) |d, k| {
        const ti = p.trackIndex(d.track) orelse return giveUp(v);
        const t = &p.tracks.items[ti];
        var found: ?Id = null;
        for (t.clips.items) |c| if (c.start == d.start and c.lane == none) {
            found = c.id;
        };
        if (found == null) for (t.midi_clips.items) |c| if (c.start == d.start and c.lane == none) {
            found = c.id;
        };
        ids[k] = found orelse return giveUp(v);
    }
    const n = v.arr.dup_n;
    v.arr.dup_n = 0;
    selectClips(v, p, ids[0..n]);
    v.arr.dup_src_n = v.arr.dup_pend_n;
    @memcpy(v.arr.dup_src[0..v.arr.dup_src_n], v.arr.dup_pend[0..v.arr.dup_pend_n]);
}

/// Select `ids` (one: as a title-bar click does; several: the multi-selection over their span).
fn selectClips(v: *View, p: *const core.Project, ids: []const Id) void {
    if (ids.len == 0) return;
    selectClip(v, p, ids[0]);
    if (ids.len == 1) return;
    v.sel_clip = null;
    v.pr.sel_clip = null;
    var lo: Tick = std.math.maxInt(Tick);
    var hi: Tick = std.math.minInt(Tick);
    for (ids) |id| if (clipSpan(p, id)) |sp| {
        lo = @min(lo, sp.start);
        hi = @max(hi, sp.end);
        v.arr.clips.append(v.gpa, id) catch {};
        if (p.trackIndex(sp.track)) |i| {
            if (i < (p.trackIndex(v.arr.tr_anchor) orelse i)) v.arr.tr_anchor = sp.track;
            if (i > (p.trackIndex(v.arr.tr_end) orelse i)) v.arr.tr_end = sp.track;
        }
    };
    v.arr.t0 = lo;
    v.arr.t1 = hi;
}

/// The selected clips are gone (undo, MCP). If they were the copies of a ⌘D, select what was
/// copied again, as Live's undo restores the selection. True when it did.
pub fn copiesGone(v: *View, p: *const core.Project) bool {
    const n = v.arr.dup_src_n;
    if (n == 0) return false;
    v.arr.dup_src_n = 0;
    var ids: [16]Id = undefined;
    @memcpy(ids[0..n], v.arr.dup_src[0..n]);
    for (ids[0..n]) |id| if (core.project.findAnyClip(p, id) == null) return false;
    selectClips(v, p, ids[0..n]);
    return true;
}

fn giveUp(v: *View) void {
    v.arr.dup_wait +|= 1;
    if (v.arr.dup_wait > 30) v.arr.dup_n = 0;
}

fn arrAction(v: *View, p: *const core.Project, op: []const u8) bool {
    const eq = std.mem.eql;
    followCopies(v, p); // a ⌘D before the next frame still continues from the copies
    const r = range(v);
    const has_range = v.arr.on and r.end > r.start and !v.arr.from_clip;
    const trs = reqTracks(v, p);
    const cls = reqClips(v, p);
    if (eq(u8, op, "split")) {
        if (!v.arr.on and cls.len == 0) return false;
        // a clip selection without a time range: split at the insert marker / playhead
        const rr: A.Range = if (v.arr.on and !v.arr.from_clip) r else .{ .start = v.status.playhead, .end = v.status.playhead };
        send(v, .{ .op = .split, .tracks = trs, .range = rr });
        return true;
    }
    if (eq(u8, op, "crop")) {
        if (!has_range) return false;
        send(v, .{ .op = .crop, .tracks = trs, .range = r });
        return true;
    }
    if (eq(u8, op, "consolidate")) { // D173 Live's Consolidate: a time range, else the selected clips
        if (has_range) {
            send(v, .{ .op = .consolidate, .tracks = trs, .range = r });
            return true;
        }
        if (cls.len == 0) return false;
        send(v, .{ .op = .consolidate, .clips = cls });
        return true;
    }
    if (eq(u8, op, "duplicate")) {
        if (has_range) {
            send(v, .{ .op = .duplicate, .tracks = trs, .range = r });
            setRange(v, .{ .start = r.end, .end = r.end + r.len() }); // the selection moves onto the copy
            return true;
        }
        if (cls.len == 0) return false;
        expectCopies(v, p, cls);
        send(v, .{ .op = .duplicate, .clips = cls });
        return true;
    }
    if (eq(u8, op, "copy") or eq(u8, op, "copy_time") or eq(u8, op, "cut") or eq(u8, op, "cut_time")) {
        const cut = std.mem.startsWith(u8, op, "cut");
        if (!has_range and cls.len == 0) return false;
        const data = A.capture(v.gpa, p, trs, if (has_range) r else .{ .start = 0, .end = 0 }, if (has_range) &.{} else cls) catch return true;
        A.freeClips(v.gpa, v.arr.board);
        v.arr.board = data;
        v.arr.board_span = if (has_range) r.len() else A.extent(data);
        if (cut) {
            if (eq(u8, op, "cut_time") and has_range) {
                send(v, .{ .op = .delete_time, .tracks = trs, .range = r });
                setRange(v, .{ .start = r.start, .end = r.start });
            } else send(v, .{ .op = .clear, .tracks = if (has_range) trs else &.{}, .range = if (has_range) r else .{ .start = 0, .end = 0 }, .clips = if (has_range) &.{} else cls });
            v.sel_clip = null;
            v.pr.sel_clip = null;
            v.arr.clips.clearRetainingCapacity();
        }
        av.say(v, "{s} {d} clip(s)", .{ if (cut) "Cut" else "Copied", data.len });
        return true;
    }
    if (eq(u8, op, "paste") or eq(u8, op, "paste_time")) {
        if (v.arr.board.len == 0) return false;
        const dst = if (trs.len > 0) trs[0] else v.sel_track orelse return false;
        const at_t = if (v.arr.on) r.start else v.status.playhead;
        if (eq(u8, op, "paste_time")) { // open a gap first: the material after it moves right
            var all: std.ArrayList(Id) = .empty;
            allTracks(v, p, &all, v.batch.allocator()) catch {};
            send(v, .{ .op = .insert_silence, .tracks = all.items, .range = .{ .start = at_t, .end = at_t + v.arr.board_span } });
        }
        send(v, .{ .op = .paste, .track = dst, .at = at_t, .span = v.arr.board_span, .data = v.arr.board });
        setRange(v, .{ .start = at_t, .end = at_t + v.arr.board_span });
        return true;
    }
    if (eq(u8, op, "delete")) {
        if (has_range) {
            send(v, .{ .op = .clear, .tracks = trs, .range = r });
            return true;
        }
        if (v.arr.clips.items.len < 2) return false; // one clip: the classic ⌫ path (Shuffle aware)
        send(v, .{ .op = .clear, .clips = cls });
        v.arr.clips.clearRetainingCapacity();
        return true;
    }
    if (eq(u8, op, "select_all")) {
        var hi: Tick = 0;
        for (p.tracks.items) |t| {
            for (t.clips.items) |c| if (c.lane == none) {
                hi = @max(hi, c.start + c.length);
            };
            for (t.midi_clips.items) |c| if (c.lane == none) {
                hi = @max(hi, c.start + c.length);
            };
        }
        var first: Id = none;
        var last: Id = none;
        for (p.tracks.items) |t| if (t.role != .main) {
            if (first == none) first = t.id;
            last = t.id;
        };
        if (first == none) return false;
        v.arr.on = true;
        v.arr.t0 = 0;
        v.arr.t1 = hi;
        v.arr.tr_anchor = first;
        v.arr.tr_end = last;
        return true;
    }
    if (eq(u8, op, "insert_silence") or eq(u8, op, "delete_time") or eq(u8, op, "duplicate_time")) {
        if (!has_range) return false;
        const o: A.Op = if (eq(u8, op, "insert_silence")) .insert_silence else if (eq(u8, op, "delete_time")) .delete_time else .duplicate_time;
        send(v, .{ .op = o, .tracks = trs, .range = r });
        if (o == .duplicate_time) setRange(v, .{ .start = r.end, .end = r.end + r.len() });
        if (o == .delete_time) setRange(v, .{ .start = r.start, .end = r.start });
        return true;
    }
    if (eq(u8, op, "loop_selection")) {
        // D162 (Live): the brace on exactly the time range, or on the selected clips' joint span,
        // and the loop on: one request, one undo step. Nothing selected: the switch toggles.
        var span: ?A.Range = if (has_range) r else null;
        if (span == null) for (cls) |id| if (clipSpan(p, id)) |sp| {
            span = if (span) |x| A.Range{ .start = @min(x.start, sp.start), .end = @max(x.end, sp.end) } else .{ .start = sp.start, .end = sp.end };
        };
        if (span) |x| {
            v.req(.{ .transport = .{ .set_loop = .{ .start = x.start, .end = x.end, .on = true } } });
        } else v.req(.{ .transport = .toggle_loop });
        return true;
    }
    if (eq(u8, op, "select_loop")) {
        if (v.status.loop_end <= v.status.loop_start) return false;
        if (v.arr.tr_anchor == none) {
            var all: std.ArrayList(Id) = .empty;
            allTracks(v, p, &all, v.batch.allocator()) catch {};
            if (all.items.len == 0) return false;
            v.arr.tr_anchor = all.items[0];
            v.arr.tr_end = all.items[all.items.len - 1];
        }
        setRange(v, .{ .start = v.status.loop_start, .end = v.status.loop_end });
        return true;
    }
    if (eq(u8, op, "fades") or eq(u8, op, "delete_fades")) {
        if (!has_range and cls.len == 0) return false;
        send(v, .{ .op = if (eq(u8, op, "fades")) .fades else .delete_fades, .tracks = trs, .range = if (has_range) r else .{ .start = 0, .end = 0 }, .clips = if (has_range) &.{} else cls });
        return true;
    }
    if (std.mem.startsWith(u8, op, "loop_")) return loopAction(v, p, op["loop_".len..]);
    if (eq(u8, op, "deactivate") or eq(u8, op, "insert_midi_clip")) {
        if (eq(u8, op, "insert_midi_clip")) {
            if (has_range) {
                send(v, .{ .op = .insert_midi_clip, .tracks = trs, .range = r });
            } else if (barForNewClip(v, p)) |b| {
                const one = v.batch.allocator().dupe(Id, &b.track) catch return true;
                send(v, .{ .op = .insert_midi_clip, .tracks = one, .range = b.range });
            } else {
                av.say(v, "Select a MIDI track (or a time range on one) for a new MIDI clip", .{});
                return true;
            }
            // D166 UX review: the new clip opens in the Clip View, as in Live
            var top: core.Id = 0;
            for (p.tracks.items) |*tr| for (tr.midi_clips.items) |c| {
                top = @max(top, c.id);
            };
            v.new_midi_after = top;
            return true;
        }
        if (!has_range and cls.len == 0) return false;
        send(v, .{ .op = .deactivate, .tracks = trs, .range = if (has_range) r else .{ .start = 0, .end = 0 }, .clips = if (has_range) &.{} else cls });
        var audio = false;
        for (cls) |id| audio = audio or p.findClip(id) != null;
        if (audio or (has_range and !anyMidi(p, trs))) av.say(v, "Deactivate: MIDI clips switch off; audio clips have no activator yet", .{});
        return true;
    }
    if (v.arr.loop_sel and (eq(u8, op, "nudge_left") or eq(u8, op, "nudge_right"))) return loopAction(v, p, if (eq(u8, op, "nudge_left")) "left" else "right");
    if (std.mem.startsWith(u8, op, "nudge_")) {
        // D118 ←/→ by the grid; ⌘←/⌘→ irrespective of the grid (Live 12 manual §6.10: Cmd
        // bypasses grid snapping); ⌥←/⌥→ jump the insert marker to clip edges / locators (§6.9)
        const left = std.mem.endsWith(u8, op, "left");
        if (std.mem.startsWith(u8, op, "nudge_edge_")) return markerToEdge(v, p, left, has_range, cls.len > 0, trs);
        const g = if (std.mem.startsWith(u8, op, "nudge_fine_")) fineTicks(v) else gridTicks(v, p.beats_per_bar);
        return moveSel(v, p, if (left) -g else g, 0, has_range, r, trs, cls);
    }
    if ((eq(u8, op, "select_up") or eq(u8, op, "select_down")) and (has_range or cls.len > 0))
        return moveSel(v, p, 0, if (eq(u8, op, "select_up")) -1 else 1, has_range, r, trs, cls);
    if (std.mem.startsWith(u8, op, "extend_") or eq(u8, op, "select_up") or eq(u8, op, "select_down")) return extend(v, p, op);
    if (eq(u8, op, "rename")) return startRename(v, p);
    if (eq(u8, op, "zoom_back")) { // X: back to the view before Z
        const z = v.arr.zoom_back orelse return false;
        v.ppq = z.ppq;
        v.scroll_x = z.sx;
        v.scroll_y = z.sy;
        v.arr.zoom_back = null;
        return true;
    }
    if (eq(u8, op, "fit_width")) { // W: the whole song across the view
        @import("zoom_ui.zig").fitSong(v, v.layout(), p);
        return true;
    }
    if (eq(u8, op, "fit_height")) { // H: every track's lanes fit the view height
        const L = v.layout();
        var shown: f32 = 0;
        for (p.tracks.items, 0..) |_, i| if (!isHidden(v, p, i)) {
            shown += v.trackRow(L, i).h;
        };
        if (shown <= 0) return false;
        @import("areas_ui.zig").scaleTracks(v, (L.arr.h - 30) / shown);
        v.scroll_y = 0;
        return true;
    }
    if (eq(u8, op, "automation")) { // Live's Automation Mode: every track's lanes on / off
        const auto = @import("automation_ui.zig");
        var any = false;
        for (p.tracks.items) |t| any = any or v.auto_open.contains(t.id);
        for (p.tracks.items) |t| if (t.role != .main and v.auto_open.contains(t.id) == any) auto.toggle(v, p, t.id);
        av.say(v, "Automation lanes {s}", .{if (any) "hidden" else "shown"});
        return true;
    }
    if (eq(u8, op, "reverse")) return reverseSel(v, p, has_range, r, trs, cls);
    return false;
}

/// D118 R (Live 12 manual §6.9, §42.16 "Reverse Audio Clip Selection"): a time selection is cut
/// at its edges and the audio inside it reversed; else the selected audio clips. Live cannot
/// reverse a selection that contains MIDI clips (§6.9): then nothing changes and the status bar
/// says so (MIDI notes reverse in the clip's note editor, §10.5.9.8).
fn reverseSel(v: *View, p: *const core.Project, has_range: bool, r: A.Range, trs: []const Id, cls: []const Id) bool {
    const midi_msg = "A selection that contains MIDI clips can't be reversed (as in Live); reverse notes in the clip's editor";
    if (has_range) {
        var midi = false;
        const ids = A.audioInside(v.batch.allocator(), p, trs, r, &midi) catch return true;
        _ = ids;
        if (midi) {
            av.say(v, midi_msg, .{});
            return true;
        }
        v.req(.{ .reverse = .{ .clips = &.{}, .tracks = trs, .range = r } });
        return true;
    }
    if (cls.len == 0) return false;
    for (cls) |id| if (core.project.findMidiClip(p, id) != null) {
        av.say(v, midi_msg, .{});
        return true;
    };
    return reverse(v, p, cls);
}

/// R: reverse the selected audio clips (a reversed copy of the sample is rendered in a
/// background job, then swapped in as one undo step).
pub fn reverse(v: *View, p: *const core.Project, clips: []const Id) bool {
    var audio: std.ArrayList(Id) = .empty;
    for (clips) |id| if (p.findClip(id) != null) audio.append(v.batch.allocator(), id) catch {};
    if (audio.items.len == 0) return false;
    v.req(.{ .reverse = .{ .clips = audio.items } });
    return true;
}

/// ⌘←/⌘→: one screen point of time (grid bypassed, Live 12 manual §6.10).
fn fineTicks(v: *const View) Tick {
    return @max(1, v.dxToTicks(1));
}

/// The track ids `rows` shown rows above (< 0) / below `src`, keeping each source's kind
/// (audio onto audio, MIDI onto MIDI; Live moves clips only where they can play). Rows that do
/// not fit are skipped as one block (the selection keeps its shape). null = nowhere to go.
pub fn shiftRows(v: *const View, p: *const core.Project, src: []const Id, rows: i32, gpa: std.mem.Allocator) ?[]Id {
    var shown: std.ArrayList(Id) = .empty;
    allTracks(v, p, &shown, gpa) catch return null;
    const out = gpa.alloc(Id, src.len) catch return null;
    var step: i32 = rows;
    while (@abs(step) <= shown.items.len) : (step += std.math.sign(rows)) {
        var ok = true;
        for (src, 0..) |tid, k| {
            const i = std.mem.indexOfScalar(Id, shown.items, tid) orelse return null;
            const j = @as(i64, @intCast(i)) + step;
            if (j < 0 or j >= shown.items.len) return null; // at the edge: stays
            const dst = shown.items[@intCast(j)];
            const sk = p.tracks.items[p.trackIndex(tid).?].kind == .midi;
            const dk = p.tracks.items[p.trackIndex(dst).?].kind == .midi;
            if (sk != dk) ok = false;
            out[k] = dst;
        }
        if (ok) return out;
    }
    return null;
}

/// D118: arrows move what is selected. A time selection moves its material (every clip part
/// inside it, across its tracks; Live 12 manual §6.9, §42.26.1 "Move Clips with Arrow Keys"),
/// selected clips move as they are; `rows` moves either to the track(s) above / below. The
/// selection follows. Without either, ←/→ move the insert marker (Live §6.9). One undo step.
fn moveSel(v: *View, p: *const core.Project, d: Tick, rows: i32, has_range: bool, r: A.Range, trs: []const Id, cls: []const Id) bool {
    const ba = v.batch.allocator();
    if (has_range) {
        const dd = @max(d, -r.start);
        var to: []const Id = &.{};
        if (rows != 0) {
            to = shiftRows(v, p, trs, rows, ba) orelse {
                av.say(v, "No track of the same kind there to move the selection to", .{});
                return true;
            };
        } else if (dd == 0) return true;
        send(v, .{ .op = .move, .tracks = trs, .to = to, .range = r, .delta = dd });
        const t0 = v.arr.t0;
        const t1 = v.arr.t1;
        setRange(v, .{ .start = r.start + dd, .end = r.end + dd });
        if (t0 > t1) std.mem.swap(Tick, &v.arr.t0, &v.arr.t1); // keep the moving edge
        if (to.len > 0) {
            if (std.mem.indexOfScalar(Id, trs, v.arr.tr_anchor)) |k| v.arr.tr_anchor = to[k];
            if (std.mem.indexOfScalar(Id, trs, v.arr.tr_end)) |k| v.arr.tr_end = to[k];
            if (v.sel_track) |st| if (std.mem.indexOfScalar(Id, trs, st)) |k| {
                v.sel_track = to[k];
            };
        }
        return true;
    }
    if (cls.len > 0) {
        var src: std.ArrayList(Id) = .empty;
        var lo: Tick = std.math.maxInt(Tick);
        for (cls) |id| if (clipSpan(p, id)) |sp| {
            lo = @min(lo, sp.start);
            if (std.mem.indexOfScalar(Id, src.items, sp.track) == null) src.append(ba, sp.track) catch {};
        };
        if (lo == std.math.maxInt(Tick)) return false;
        const dd = @max(d, -lo);
        var to: []const Id = &.{};
        if (rows != 0) {
            to = shiftRows(v, p, src.items, rows, ba) orelse {
                av.say(v, "No track of the same kind there to move the clips to", .{});
                return true;
            };
        } else if (dd == 0) return true;
        // D31: a clip's automation follows it on its own track, by keys as by a drag, in the
        // same undo step (click-through test 2026-12-18: → left the automation behind)
        v.drag_serial +%= 1;
        const key = v.dragKey(5, cls[0]);
        send(v, .{ .op = .move, .clips = cls, .tracks = src.items, .to = to, .delta = dd, .group = key });
        if (rows == 0) for (cls) |id| if (clipSpan(p, id)) |sp| {
            @import("autoedit_ui.zig").followClip(v, p, sp.track, sp.start, sp.end - sp.start, dd, key);
        };
        if (v.arr.on) setRange(v, .{ .start = r.start + dd, .end = r.end + dd });
        if (v.arr.on and cls.len == 1) v.arr.from_clip = true; // still the clicked clip's span
        if (to.len > 0) {
            if (std.mem.indexOfScalar(Id, src.items, v.arr.tr_anchor)) |k| v.arr.tr_anchor = to[k];
            if (std.mem.indexOfScalar(Id, src.items, v.arr.tr_end)) |k| v.arr.tr_end = to[k];
            if (v.sel_track) |st| if (std.mem.indexOfScalar(Id, src.items, st)) |k| {
                v.sel_track = to[k];
            };
        }
        return true;
    }
    if (rows != 0 or !v.arr.on) return false;
    // the insert marker (or a collapsed range): moves by the step, locates while stopped
    const dd = @max(d, -r.start);
    setRange(v, .{ .start = r.start + dd, .end = r.end + dd });
    if (!v.status.playing and r.end == r.start) v.req(.{ .transport = .{ .locate = r.start + dd } });
    return true;
}

/// ⌥←/⌥→ with the insert marker: to the previous / next clip edge on the selected tracks or
/// locator (Live 12 manual §6.9).
fn markerToEdge(v: *View, p: *const core.Project, left: bool, has_range: bool, has_clips: bool, trs: []const Id) bool {
    if (has_range or has_clips or !v.arr.on) return false;
    const at_t = range(v).start;
    var best: ?Tick = null;
    const consider = struct {
        fn f(b: *?Tick, here: Tick, t: Tick, l: bool) void {
            if (l and t < here and (b.* == null or t > b.*.?)) b.* = t;
            if (!l and t > here and (b.* == null or t < b.*.?)) b.* = t;
        }
    }.f;
    for (p.locators.items) |l| consider(&best, at_t, l.tick, left);
    for (trs) |tid| if (p.trackIndex(tid)) |i| {
        const t = &p.tracks.items[i];
        for (t.clips.items) |c| if (c.lane == none) {
            consider(&best, at_t, c.start, left);
            consider(&best, at_t, c.start + c.length, left);
        };
        for (t.midi_clips.items) |c| if (c.lane == none) {
            consider(&best, at_t, c.start, left);
            consider(&best, at_t, c.start + c.length, left);
        };
    };
    const b = best orelse return true;
    setRange(v, .{ .start = b, .end = b });
    if (!v.status.playing) v.req(.{ .transport = .{ .locate = b } });
    return true;
}

/// Loop brace edits (Live §42.8): with the brace selected ←/→ nudge it by the grid, ↑/↓ move it
/// by its length, ⌘↑/⌘↓ double / halve it, ⌘←/⌘→ shorten / lengthen it by the grid;
/// ⌘F10 / ⌘F11 put its start / end at the insert marker (no brace selection needed).
fn loopAction(v: *View, p: *const core.Project, what: []const u8) bool {
    const eq = std.mem.eql;
    var s = v.status.loop_start;
    var e = v.status.loop_end;
    const g = gridTicks(v, p.beats_per_bar);
    const here = if (v.arr.on) range(v).start else v.status.playhead;
    if (eq(u8, what, "start_here")) {
        s = here;
        if (e <= s) e = s + core.time.bars(1, p.beats_per_bar);
    } else if (eq(u8, what, "end_here")) {
        e = here;
        if (e <= s) s = @max(0, e - core.time.bars(1, p.beats_per_bar));
    } else {
        if (!v.arr.loop_sel or e <= s) return false;
        const len = e - s;
        if (eq(u8, what, "left") or eq(u8, what, "right")) {
            const d: Tick = if (eq(u8, what, "left")) -@min(g, s) else g;
            s += d;
            e += d;
        } else if (eq(u8, what, "up") or eq(u8, what, "down")) {
            const d: Tick = if (eq(u8, what, "up")) len else -@min(len, s);
            s += d;
            e += d;
        } else if (eq(u8, what, "double")) {
            e = s + len * 2;
        } else if (eq(u8, what, "halve")) {
            e = s + @max(g, @divTrunc(len, 2));
        } else if (eq(u8, what, "shorten")) {
            e = @max(s + g, e - g);
        } else if (eq(u8, what, "lengthen")) {
            e += g;
        } else return false;
    }
    v.req(.{ .transport = .{ .set_loop = .{ .start = s, .end = e } } });
    return true;
}

fn anyMidi(p: *const core.Project, trs: []const Id) bool {
    for (trs) |tid| if (p.trackIndex(tid)) |i| if (p.tracks.items[i].kind == .midi) return true;
    return false;
}

/// The next shown, non-main track row above (`dir < 0`) or below `tid`, or `tid` at the end.
fn stepTrack(v: *const View, p: *const core.Project, tid: Id, dir: i32) Id {
    var i: isize = @intCast(p.trackIndex(tid) orelse return tid);
    while (true) {
        i += dir;
        if (i < 0 or i >= p.tracks.items.len) return tid;
        const k: usize = @intCast(i);
        if (p.tracks.items[k].role != .main and !isHidden(v, p, k)) return p.tracks.items[k].id;
    }
}

/// Live: ⇧←/⇧→ move the selection's moving edge by the grid (from an insert marker they open a
/// range), ⇧↑/⇧↓ add or drop a track; ↑/↓ move the selection (or marker) to the next track.
fn extend(v: *View, p: *const core.Project, op: []const u8) bool {
    const eq = std.mem.eql;
    if (!v.arr.on) {
        // Live: with only a track selected (a new track, a header click) ↑/↓ select the track
        // above / below. Click-through test 2026-12-18: they did nothing without a marker.
        // ⇧↑/⇧↓ add the next track to the header selection (Live)
        const ext = eq(u8, op, "extend_up") or eq(u8, op, "extend_down");
        const go_up = eq(u8, op, "select_up") or eq(u8, op, "extend_up");
        if (!ext and !go_up and !eq(u8, op, "select_down")) return false;
        const cur = v.sel_track orelse return false;
        const nt = stepTrack(v, p, cur, if (go_up) -1 else 1);
        if (nt != cur) {
            const lh = @import("live_hdr_ui.zig");
            // the track may be selected without a header selection (a click on its volume field):
            // anchor the range there first
            if (ext and lh.on(v) and (!lh.selValid(v) or v.lh.anchor == none)) lh.selectHeader(v, p, cur, .{});
            if (lh.on(v)) lh.selectHeader(v, p, nt, .{ .shift = ext }) else v.sel_track = nt;
            if (!ext) _ = v.revealTrack(p, nt);
        }
        return true;
    }
    const g = gridTicks(v, p.beats_per_bar);
    if (v.arr.tr_anchor == none) v.arr.tr_anchor = v.sel_track orelse return false;
    if (v.arr.tr_end == none) v.arr.tr_end = v.arr.tr_anchor;
    if (eq(u8, op, "extend_left")) {
        v.arr.t1 = @max(0, v.arr.t1 - g);
    } else if (eq(u8, op, "extend_right")) {
        v.arr.t1 += g;
    } else if (eq(u8, op, "extend_up") or eq(u8, op, "extend_down")) {
        v.arr.tr_end = stepTrack(v, p, v.arr.tr_end, if (eq(u8, op, "extend_up")) -1 else 1);
        // the header selection follows the tracks of the selection (⌘G groups them, Live)
        const lh = @import("live_hdr_ui.zig");
        if (lh.on(v)) {
            lh.selectHeader(v, p, v.arr.tr_anchor, .{});
            lh.selectHeader(v, p, v.arr.tr_end, .{ .shift = true });
        }
    } else {
        const d: i32 = if (eq(u8, op, "select_up")) -1 else 1;
        const a = stepTrack(v, p, v.arr.tr_anchor, d);
        const b = stepTrack(v, p, v.arr.tr_end, d);
        if (a == v.arr.tr_anchor or b == v.arr.tr_end) return true; // at the edge: stays
        v.arr.tr_anchor = a;
        v.arr.tr_end = b;
        v.sel_track = b;
    }
    v.arr.from_clip = false;
    v.sel_clip = null;
    v.pr.sel_clip = null;
    v.arr.clips.clearRetainingCapacity();
    return true;
}

fn gridAction(v: *View, p: *const core.Project, op: []const u8) bool {
    const eq = std.mem.eql;
    var buf: [24]u8 = undefined;
    if (eq(u8, op, "narrow")) {
        if (v.arr.fixed_ticks) |f| v.arr.fixed_ticks = @max(@divTrunc(tpq, 32), @divTrunc(f, 2)) else v.arr.grid_step = @max(-6, v.arr.grid_step - 1);
    } else if (eq(u8, op, "widen")) {
        if (v.arr.fixed_ticks) |f| v.arr.fixed_ticks = @min(core.time.bars(16, p.beats_per_bar), f * 2) else v.arr.grid_step = @min(6, v.arr.grid_step + 1);
    } else if (eq(u8, op, "triplet")) {
        v.arr.triplet = !v.arr.triplet;
    } else if (eq(u8, op, "snap")) {
        v.arr.snap_off = !v.arr.snap_off;
        av.say(v, "Snap to grid {s}", .{if (v.arr.snap_off) "off" else "on"});
        return true;
    } else if (eq(u8, op, "fixed")) {
        if (v.arr.fixed_ticks == null) {
            const tri = v.arr.triplet;
            v.arr.triplet = false; // freeze the straight value; triplet stays a modifier
            v.arr.fixed_ticks = gridTicks(v, p.beats_per_bar);
            v.arr.triplet = tri;
        } else v.arr.fixed_ticks = null;
    } else return false;
    av.say(v, "Grid {s}{s}", .{ gridLabel(v, p.beats_per_bar, &buf), if (v.arr.fixed_ticks != null) " (fixed)" else "" });
    return true;
}

/// Live's exclusive solo / arm (its default preferences): in the Live layout a click solos (arms)
/// only that track, ⌘-click adds to the others. Elsewhere a click toggles that track alone.
pub fn exclusive(v: *View, p: *const core.Project, what: enum { solo, arm }, id: Id, on: bool, mods: T.Mods) void {
    // Settings ▸ Record ▸ Exclusive arm / solo (on by default, as in Live)
    const pref = if (what == .solo) v.status.rec_prefs.exclusive_solo else v.status.rec_prefs.exclusive_arm;
    if (on and !mods.cmd and pref and bodySelects(v)) for (p.tracks.items) |t| {
        if (t.id == id) continue;
        switch (what) {
            .solo => if (v.pendingBool(.set_track_solo, t.id, t.solo)) v.edit(.{ .set_track_solo = .{ .track = t.id, .on = false } }, 0),
            .arm => if (v.pendingBool(.set_track_arm, t.id, t.arm)) v.edit(.{ .set_track_arm = .{ .track = t.id, .on = false } }, 0),
        }
    };
    switch (what) {
        .solo => v.edit(.{ .set_track_solo = .{ .track = id, .on = on } }, 0),
        .arm => v.edit(.{ .set_track_arm = .{ .track = id, .on = on } }, 0),
    }
}

/// Every "add MIDI track": before the returns and Main, then selected and in view.
pub fn addMidiTrack(v: *View, p: *const core.Project) void {
    av.expectTrack(v, p);
    v.edit(.{ .add_track = .{ .name = core.Name.from("MIDI"), .color = 0x9b7bff, .kind = .midi, .index = mixer.newTrackIndex(p) } }, 0);
}

/// ⇧⌘M without a time range: one bar at the insert marker of the selected MIDI track, or in the
/// first free bar after it (it never covers a clip).
fn barForNewClip(v: *View, p: *const core.Project) ?struct { track: [1]Id, range: A.Range } {
    const id = v.sel_track orelse return null;
    const tr = &p.tracks.items[p.trackIndex(id) orelse return null];
    if (tr.kind != .midi or tr.role != .normal) return null;
    const bar = core.time.bars(1, p.beats_per_bar);
    const from = if (v.arr.on) @min(v.arr.t0, v.arr.t1) else v.arr.start_marker orelse 0;
    var t0 = @divFloor(@max(0, from), bar) * bar;
    var again = true;
    while (again) {
        again = false;
        for (tr.midi_clips.items) |c| if (c.start < t0 + bar and c.start + c.length > t0) {
            t0 = @divFloor(c.start + c.length + bar - 1, bar) * bar;
            again = true;
        };
    }
    return .{ .track = .{id}, .range = .{ .start = t0, .end = t0 + bar } };
}

fn trackAction(v: *View, p: *const core.Project, op: []const u8) bool {
    const eq = std.mem.eql;
    if (eq(u8, op, "add_midi")) {
        addMidiTrack(v, p);
        return true;
    }
    if (eq(u8, op, "add_return")) {
        v.req(.add_return);
        return true;
    }
    if (std.mem.startsWith(u8, op, "activate.")) { // F1–F8: the n-th track's activator (Live)
        const n = std.fmt.parseInt(usize, op["activate.".len..], 10) catch return false;
        var k: usize = 0;
        for (p.tracks.items) |t| if (t.role != .main) {
            k += 1;
            if (k == n) {
                v.edit(.{ .set_track_mute = .{ .track = t.id, .on = !v.pendingBool(.set_track_mute, t.id, t.mute) } }, 0);
                return true;
            }
        };
        return false;
    }
    if (v.sess.focus and !inArrangement(v)) return false;
    // the selected tracks: the time selection's rows, else the selected track
    var ids: std.ArrayList(Id) = .empty;
    if (v.arr.on) tracks(v, p, &ids, v.batch.allocator()) catch {};
    if (ids.items.len == 0) @import("live_hdr_ui.zig").selected(v, &ids, v.batch.allocator()) catch {}; // Live: ⇧/⌘-clicked headers
    if (ids.items.len == 0) return false;
    for (ids.items) |tid| {
        const i = p.trackIndex(tid) orelse continue;
        const t = &p.tracks.items[i];
        if (eq(u8, op, "solo")) {
            v.edit(.{ .set_track_solo = .{ .track = tid, .on = !v.pendingBool(.set_track_solo, tid, t.solo) } }, 0);
        } else if (eq(u8, op, "arm")) {
            if (t.role != .normal) continue;
            v.edit(.{ .set_track_arm = .{ .track = tid, .on = !v.pendingBool(.set_track_arm, tid, t.arm) } }, 0);
        } else if (eq(u8, op, "activate")) {
            v.edit(.{ .set_track_mute = .{ .track = tid, .on = !v.pendingBool(.set_track_mute, tid, t.mute) } }, 0);
        } else if (eq(u8, op, "fold")) {
            const live = @import("live_hdr_ui.zig");
            if (live.on(v) and t.role != .main) live.toggleFold(v, p, tid) else if (t.role == .group) mixer.toggleFold(v, tid);
        } else return false;
    }
    return true;
}

// keep the editor enum referenced (switch above) in sync with area_tree
comptime {
    _ = at.Editor;
}
