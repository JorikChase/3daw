//! D121: reorder tracks and work with group tracks as in Live, in every layout (clean-room, after
//! the Live 12 manual §6.1 item 11, §18.2 "Arranging Tracks", §18.3 "Group Tracks", §42.19).
//!
//! - **Drag a track title** (arrangement header in any layout, D117's right-hand headers too; a
//!   mixer strip's or Session column's title) up / down (left / right for strips). The selection
//!   moves as one block (§18.2: non-adjacent tracks close up). A drop line shows where it lands,
//!   indented to the group it lands in; dropping on the middle of a group track's title puts the
//!   tracks into that group (the group is outlined). Near the top / bottom edge the arrangement
//!   scrolls. Returns move only among returns, Main never moves, tracks never go below the returns.
//!   One drag = one undo step (core.tracks.move behind one coalesce key).
//! - Pressing an already selected title keeps the multi-selection (so it can be dragged); a press
//!   without a drag then selects just that track, as a click does.
//! - **⌘G** groups the selected tracks (core.tracks.group via the app: the group track's id is only
//!   known there); **⇧⌘G** ungroups the selected group tracks (members stay, one level up). On a
//!   selected member outside a selected group, ⇧⌘G takes it out of its group (3DAW; the manual
//!   only describes ungrouping).
//! - **Group lane**: the members' clips in summary, one thin band per member (§18.3: "an overview
//!   of the clips in the contained tracks"), folded or open.
//! - **Group solo**: a group holding a soloed track shows its Solo button half lit (§18.3).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const lh = @import("live_hdr_ui.zig");
const mixer = @import("mixer_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const M = core.project;
const TR = core.tracks;
const none = M.none;

pub const Src = enum { arr, mixer, session };

pub const max_strips = 256;
pub const Strip = struct { id: Id, r: Rect, src: Src };

pub const State = struct {
    lead: Id = none,
    src: Src = .arr,
    x0: f32 = 0,
    y0: f32 = 0,
    moved: bool = false,
    /// pressed on an already (multi-)selected title: single-select on release if not dragged
    keep_sel: bool = false,
    drop: ?TR.Drop = null,
    /// group the drop goes into (outlined), else none
    into: Id = none,
    /// the drop line (window points), w or h 0 = none
    line: Rect = .{},
    /// mixer / Session titles drawn this frame (for horizontal drops)
    strips: [max_strips]Strip = undefined,
    n_strips: u16 = 0,
    /// clip bars drawn in group lanes this frame (tests, usertest)
    overview_bars: u32 = 0,
};

/// Called before the areas are drawn: the strip list is rebuilt each frame.
pub fn beginFrame(v: *View) void {
    v.tm.n_strips = 0;
    v.tm.overview_bars = 0;
}

pub fn addStrip(v: *View, id: Id, r: Rect, src: Src) void {
    if (v.tm.n_strips == max_strips) return;
    v.tm.strips[v.tm.n_strips] = .{ .id = id, .r = r, .src = src };
    v.tm.n_strips += 1;
}

/// The applier the core functions emit through: each command becomes a queued edit under one
/// coalesce key (one undo step).
const UiA = struct {
    v: *View,
    p: *const core.Project,
    key: u64,
    pub fn apply(s: UiA, c: core.Command) !M.Applied {
        s.v.edit(c, s.key);
        return .{};
    }
    pub fn project(s: UiA) *const core.Project {
        return s.p;
    }
};

fn selection(v: *View) std.ArrayList(Id) {
    var l: std.ArrayList(Id) = .empty;
    lh.selected(v, &l, v.batch.allocator()) catch {};
    return l;
}

// ------------------------------------------------------------------ pointer

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    const id, const src = switch (target) {
        .track_header => |id| .{ id, Src.arr },
        .strip_title => |id| .{ id, strip_src(v, id) },
        else => return false,
    };
    if (clicks >= 2 and src == .arr) return false; // rename (D111)
    const i = p.trackIndex(id) orelse return true;
    const s = &v.tm;
    s.keep_sel = false;
    s.moved = false;
    s.drop = null;
    s.into = none;
    s.line = .{};
    if (!mods.cmd and !mods.shift and lh.selValid(v) and v.lh.sel_n > 1 and lh.isSelected(v, id)) {
        s.keep_sel = true;
        v.sel_track = id;
    } else lh.selectHeader(v, p, id, mods);
    if (!mods.cmd and !mods.shift) {
        // the track is what is selected now: S, C, Delete no longer reach a clip or time range elsewhere
        @import("arrsel_ui.zig").clearSel(v);
        v.pr.sel_clip = null;
        if (src == .mixer) v.scrollToTrack(i); // the timeline shows the strip's track
    }
    v.sel_clip = null;
    if (p.tracks.items[i].role == .main or !lh.isSelected(v, id)) return true;
    s.lead = id;
    s.src = src;
    s.x0 = x;
    s.y0 = y;
    v.drag = .track_move;
    return true;
}

fn strip_src(v: *const View, id: Id) Src {
    for (v.tm.strips[0..v.tm.n_strips]) |st| if (st.id == id and v.pointer[0] >= st.r.x and v.pointer[0] < st.r.x + st.r.w and v.pointer[1] >= st.r.y and v.pointer[1] < st.r.y + st.r.h) return st.src;
    for (v.tm.strips[0..v.tm.n_strips]) |st| if (st.id == id) return st.src;
    return .mixer;
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32) void {
    const s = &v.tm;
    if (!s.moved and @abs(x - s.x0) < 4 and @abs(y - s.y0) < 4) return;
    s.moved = true;
    if (s.src == .arr) _ = autoScroll(v, L, p, y);
    locate(v, L, p, x, y);
}

/// Each frame while dragging: keep scrolling when the pointer rests near an edge.
pub fn tick(v: *View, L: Layout, p: *const core.Project) void {
    if (v.drag != .track_move or !v.tm.moved or v.tm.src != .arr) return;
    if (autoScroll(v, L, p, v.pointer[1])) locate(v, L, p, v.pointer[0], v.pointer[1]);
}

pub const edge: f32 = 24;

fn autoScroll(v: *View, L: Layout, p: *const core.Project, y: f32) bool {
    const c = lh.scrollL(v, L).headers;
    const before = v.scroll_y;
    if (y < c.y + edge) v.scroll_y -= (c.y + edge - y) * 0.5 + 2;
    if (y > c.y + c.h - edge and y < c.y + c.h + edge) v.scroll_y += (y - (c.y + c.h - edge)) * 0.5 + 2;
    v.clampScroll(L, p);
    return v.scroll_y != before;
}

pub fn pointerUp(v: *View, p: *const core.Project) void {
    const s = &v.tm;
    defer {
        s.drop = null;
        s.into = none;
        s.line = .{};
        s.moved = false;
        s.lead = none;
    }
    if (!s.moved) {
        if (s.keep_sel) lh.selectHeader(v, p, s.lead, .{});
        return;
    }
    const d = s.drop orelse return;
    var sel = selection(v);
    const a: UiA = .{ .v = v, .p = p, .key = v.dragKey(0x121, s.lead) };
    _ = TR.move(a, v.batch.allocator(), sel.items, s.lead, d) catch {};
    sel.clearRetainingCapacity();
}

// ------------------------------------------------------------------ where the drop lands

const Slot = struct { i: usize, lo: f32, hi: f32, cross: Rect };

fn locate(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32) void {
    const s = &v.tm;
    s.drop = null;
    s.into = none;
    s.line = .{};
    const gpa = v.batch.allocator();
    var slots: std.ArrayList(Slot) = .empty;
    const horiz = s.src != .arr;
    if (horiz) {
        for (v.tm.strips[0..v.tm.n_strips]) |st| if (st.src == s.src) {
            const i = p.trackIndex(st.id) orelse continue;
            slots.append(gpa, .{ .i = i, .lo = st.r.x, .hi = st.r.x + st.r.w, .cross = st.r }) catch return;
        };
    } else {
        for (p.tracks.items, 0..) |*tr, i| {
            if (mixer.hidden(v, p, i)) continue;
            const r = v.trackRow(L, i);
            const h = r.h + @import("rows_ui.zig").extraHeight(v, i) + @import("automation_ui.zig").extraHeight(v, tr);
            const clip = lh.headerClip(v, L, i);
            if (r.y + h < clip.y or r.y > clip.y + clip.h) continue;
            const x0 = @min(L.headers.x, L.lanes.x);
            const x1 = @max(L.headers.x + L.headers.w, L.lanes.x + L.lanes.w);
            slots.append(gpa, .{ .i = i, .lo = r.y, .hi = r.y + h, .cross = .{ .x = x0, .y = r.y, .w = x1 - x0, .h = h } }) catch return;
        }
    }
    if (slots.items.len == 0) return;
    var sel = selection(v);
    const rs = TR.roots(gpa, p, sel.items, s.lead) catch return;
    sel.clearRetainingCapacity();
    if (rs.len == 0) return;
    const lead_i = p.trackIndex(s.lead) orelse return;
    const la = TR.area(p.tracks.items[lead_i].role);
    const pos = if (horiz) x else y;
    const ar = TR.areaRange(p, la);
    // first / last slot of the lead's area (for drops past it)
    var first: ?Slot = null;
    var last: ?Slot = null;
    for (slots.items) |sl| if (TR.area(p.tracks.items[sl.i].role) == la) {
        if (first == null) first = sl;
        last = sl;
    };
    var d: TR.Drop = undefined;
    var at: f32 = 0; // line position along the axis
    var anchor: ?Slot = null;
    const hit: ?Slot = for (slots.items) |sl| {
        if (pos >= sl.lo and pos < sl.hi) break sl;
    } else null;
    if (hit) |sl| {
        const tr = &p.tracks.items[sl.i];
        const ta = TR.area(tr.role);
        anchor = sl;
        if (ta != la) {
            const after = @intFromEnum(ta) > @intFromEnum(la);
            d = .{ .gap = if (after) ar[1] else ar[0] };
            const edge_slot = (if (after) last else first) orelse return;
            anchor = edge_slot;
            at = if (after) edge_slot.hi else edge_slot.lo;
        } else {
            const rel = (pos - sl.lo) / @max(1, sl.hi - sl.lo);
            if (tr.role == .group and la == .tracks and rel >= 0.3 and rel <= 0.7) {
                d = .{ .gap = TR.blockEnd(p, sl.i), .parent = tr.id };
                if (TR.dropOk(p, rs, d)) {
                    s.drop = d;
                    s.into = tr.id;
                }
                return;
            } else if (rel < 0.5) {
                d = .{ .gap = sl.i, .parent = if (la == .tracks) tr.parent else none };
                at = sl.lo;
            } else {
                const open_group = tr.role == .group and !v.folded.contains(tr.id) and TR.blockEnd(p, sl.i) > sl.i + 1;
                d = if (open_group) .{ .gap = sl.i + 1, .parent = tr.id } else .{ .gap = TR.blockEnd(p, sl.i), .parent = if (la == .tracks) tr.parent else none };
                at = sl.hi;
            }
        }
    } else {
        const l = last orelse return;
        const f = first orelse return;
        if (pos >= l.hi) {
            d = .{ .gap = ar[1] };
            at = l.hi;
            anchor = l;
        } else if (pos < f.lo) {
            d = .{ .gap = ar[0] };
            at = f.lo;
            anchor = f;
        } else return;
    }
    if (!TR.dropOk(p, rs, d)) return;
    s.drop = d;
    const c = anchor.?.cross;
    const indent: f32 = if (d.parent == none) 0 else @as(f32, @floatFromInt(p.trackDepth(d.parent) + 1)) * 8;
    s.line = if (horiz)
        .{ .x = at - 1.5, .y = c.y, .w = 3, .h = c.h }
    else
        .{ .x = c.x + indent, .y = at - 1.5, .w = c.w - indent, .h = 3 };
}

/// Drop line / group outline, over everything of its source.
pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, src_arr: bool) void {
    const s = &v.tm;
    if (v.drag != .track_move or !s.moved or (s.src == .arr) != src_arr) return;
    const full = Rect{ .w = L.w, .h = L.h };
    const t = &v.tok;
    if (s.into != none) {
        const r: Rect = blk: {
            if (s.src == .arr) {
                const i = p.trackIndex(s.into) orelse return;
                const row = v.trackRow(L, i);
                const x0 = @min(L.headers.x, L.lanes.x);
                const x1 = @max(L.headers.x + L.headers.w, L.lanes.x + L.lanes.w);
                break :blk .{ .x = x0, .y = row.y, .w = x1 - x0, .h = row.h };
            }
            for (s.strips[0..s.n_strips]) |st| if (st.id == s.into and st.src == s.src) break :blk st.r;
            return;
        };
        const clip = if (s.src == .arr) L.arr else full;
        e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 2 }, t.accent, 0, clip);
        e.rect(.{ .x = r.x, .y = r.y + r.h - 2, .w = r.w, .h = 2 }, t.accent, 0, clip);
        e.rect(.{ .x = r.x, .y = r.y, .w = 2, .h = r.h }, t.accent, 0, clip);
        e.rect(.{ .x = r.x + r.w - 2, .y = r.y, .w = 2, .h = r.h }, t.accent, 0, clip);
        e.rect(r, tk.withAlpha(t.accent, 40), 0, clip);
        return;
    }
    if (s.line.w <= 0 or s.line.h <= 0) return;
    e.rect(s.line, t.accent, 1, if (s.src == .arr) L.arr else full);
}

// ------------------------------------------------------------------ keys

/// ⌘G / ⇧⌘G (see the file comment). True when handled.
pub fn groupKey(v: *View, p: *const core.Project, mods: T.Mods) bool {
    if (!mods.cmd or mods.alt or mods.ctrl) return false;
    const sel = selection(v);
    if (sel.items.len == 0) return true;
    if (!mods.shift) {
        const ids = v.batch.allocator().dupe(Id, sel.items) catch return true;
        v.req(.{ .group_track = .{ .track = v.sel_track orelse ids[0], .tracks = ids } });
        return true;
    }
    const a: UiA = .{ .v = v, .p = p, .key = v.dragKey(0x1210, sel.items[0]) ^ @as(u64, p.revision) << 1 };
    var groups: usize = 0;
    for (sel.items) |id| if (p.trackIndex(id)) |i| {
        groups += @intFromBool(p.tracks.items[i].role == .group);
    };
    if (groups > 0) {
        _ = TR.ungroup(a, sel.items) catch {};
        return true;
    }
    // members only: out of their group, right after its block, one level up
    const id = v.sel_track orelse return true;
    const i = p.trackIndex(id) orelse return true;
    const up = p.tracks.items[i].parent;
    const gi = p.trackIndex(up) orelse return true;
    _ = TR.move(a, v.batch.allocator(), sel.items, id, .{ .gap = TR.blockEnd(p, gi), .parent = p.tracks.items[gi].parent }) catch {};
    return true;
}

// ------------------------------------------------------------------ drawing

/// A group's lane: its members' clips in summary (one band per member, in clip colours).
pub fn emitGroupLane(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, i: usize, row: Rect) void {
    const g = p.tracks.items[i].id;
    var n: usize = 0;
    for (p.tracks.items) |*tr| n += @intFromBool(TR.isInside(p, tr.id, g));
    if (n == 0) return;
    const top = row.y + 3;
    const avail = @max(2, row.h - 6);
    const band = @max(1.5, @min(8, avail / @as(f32, @floatFromInt(n))));
    const lc = lh.laneClip(v, L, i);
    var k: usize = 0;
    for (p.tracks.items) |*tr| {
        if (!TR.isInside(p, tr.id, g)) continue;
        defer k += 1;
        const y = top + @as(f32, @floatFromInt(k)) * band;
        if (y + band > top + avail + 0.5) break;
        for (tr.clips.items) |*c| {
            if (c.lane != none) continue;
            bar(v, e, L, c.start, c.length, if (c.color != 0) c.color else tr.color, y, band, lc);
        }
        for (tr.midi_clips.items) |*c| {
            if (c.lane != none) continue;
            bar(v, e, L, c.start, c.length, if (c.color != 0) c.color else tr.color, y, band, lc);
        }
    }
}

fn bar(v: *View, e: *draw.Emitter, L: Layout, start: core.Tick, len: core.Tick, color: u32, y: f32, h: f32, clip: Rect) void {
    const x0 = v.tickToX(L, start);
    const x1 = v.tickToX(L, start + len);
    if (x1 < clip.x or x0 > clip.x + clip.w) return;
    v.tm.overview_bars += 1;
    const col = @import("skin.zig").trackColor(&v.tok, color);
    e.rect(.{ .x = x0, .y = y, .w = @max(1, x1 - x0 - 1), .h = @max(1, h - 0.5) }, tk.withAlpha(col, 200), 0, clip);
}

/// The group holds a soloed track (any depth) and is not soloed itself.
pub fn soloInside(p: *const core.Project, tr: *const M.Track) bool {
    if (tr.role != .group or tr.solo) return false;
    for (p.tracks.items) |*o| if (o.solo and TR.isInside(p, o.id, tr.id)) return true;
    return false;
}

/// §18.3: the half-lit Solo button of a group holding a soloed track.
pub fn emitSoloHalf(v: *View, e: *draw.Emitter, p: *const core.Project, tr: *const M.Track, r: Rect, clip: Rect) void {
    if (!soloInside(p, tr)) return;
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w / 2, .h = r.h }, tk.withAlpha(v.tok.modulation, 170), v.tok.radius_sm, clip);
}
