//! Linked clips + playlists in the arrangement (D69): take lanes under a track, comping by
//! drag-selecting a range on a lane, and the link badge on linked clips.
//!
//! A track's alternate playlists (= Live take lanes = Pro Tools playlists, `core.Track.playlists`)
//! show as lanes under the track while `Track.show_lanes` is on (toggle: the "T" button in the track
//! header, or ⌘K "Show take lanes"). Lanes sit below the automation lanes so the automation
//! layout is unchanged. Dragging across empty lane space selects a range; releasing comps it into
//! the main playlist (`comp_playlist`, one undo step). Clips on a lane draw and drag like clips in
//! the main row. A linked clip (link group ≥ 2) carries a badge "∞n"; clicking it makes the clip
//! unique (the same as ⌘K "Make clip unique").
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const automation = @import("automation_ui.zig");
const piano = @import("piano_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const M = core.project;

/// Take lane height (R18 measured Live's take lane at 51 pt; ours a little tighter).
pub const lane_h: f32 = 44;

/// Height of the take lanes under a track (0 when hidden or none).
pub fn extraHeight(tr: *const core.Track) f32 {
    if (!tr.show_lanes) return 0;
    return lane_h * @as(f32, @floatFromInt(tr.playlists.items.len));
}

/// Any track showing lanes (rows are then variable).
pub fn anyShown(p: *const core.Project) bool {
    for (p.tracks.items) |*t| if (t.show_lanes and t.playlists.items.len > 0) return true;
    return false;
}

/// Lane `k` of track index `i` (content coordinates on screen).
pub fn laneRect(v: *const View, L: Layout, p: *const core.Project, i: usize, k: usize) Rect {
    const row = v.trackRow(L, i);
    const tr = &p.tracks.items[i];
    const y = row.y + row.h + automation.extraHeight(v, tr) + lane_h * @as(f32, @floatFromInt(k));
    return .{ .x = 0, .y = y, .w = L.w, .h = lane_h };
}

fn laneIndex(tr: *const core.Track, playlist: Id) ?usize {
    for (tr.playlists.items, 0..) |pl, k| if (pl.id == playlist) return k;
    return null;
}

/// Header toggle "T": the slot right of the pan bar, left of the meter (second header row).
pub fn toggleRect(H: vw.HeaderParts) Rect {
    return .{ .x = H.pan.x + H.pan.w + 1, .y = H.pan.y, .w = 14, .h = H.pan.h };
}

pub fn emitTrack(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, i: usize, row: Rect) void {
    const t = &v.tok;
    const H = vw.headerParts(row, L.headers.w);
    if (row.h >= 40) {
        const tr_ = toggleRect(H);
        v.button(e, tr_, "T", tr.show_lanes, t.accent, L.headers);
        if (tr.playlists.items.len > 0 and !tr.show_lanes) e.rect(.{ .x = tr_.x + tr_.w - 4, .y = tr_.y + 1, .w = 3, .h = 3 }, t.accent, 1.5, L.headers);
        v.node(.{ .takes_toggle = tr.id }, tr_, L.headers);
    }
    if (!tr.show_lanes) return;
    for (tr.playlists.items, 0..) |*pl, k| {
        const lr = laneRect(v, L, p, i, k);
        if (lr.y > L.arr.y + L.arr.h or lr.y + lr.h < L.arr.y) continue;
        const body = Rect{ .x = L.lanes.x, .y = lr.y, .w = L.lanes.w, .h = lr.h };
        e.rect(body.intersect(L.lanes), tk.withAlpha(0xff000000, 40), 0, L.lanes);
        e.rect(.{ .x = body.x, .y = lr.y + lr.h - 1 / v.scale, .w = body.w, .h = 1 / v.scale }, t.line_divider, 0, L.lanes);
        v.node(.{ .take_lane = pl.id }, body, L.lanes);
        // header: name + rating
        const hr = Rect{ .x = 12, .y = lr.y, .w = L.headers.w - 13, .h = lr.h - 1 / v.scale };
        e.rect(hr, t.surface_inset, 0, L.headers);
        e.text(.xs_medium, pl.name.slice(), hr.x + 6, hr.y + 14, t.text_secondary, hr.intersect(L.headers));
        if (pl.rating > 0) {
            var buf: [8]u8 = undefined;
            const st = std.fmt.bufPrint(&buf, "{d}/5", .{pl.rating}) catch "";
            e.text(.micro, st, hr.x + 6, hr.y + 28, t.text_dim, hr.intersect(L.headers));
        }
        // clips on this lane
        for (tr.clips.items) |*c| if (c.lane == pl.id) {
            const r = clipIn(v, L, lr, c.start, c.length);
            if (r.x > L.lanes.x + L.lanes.w or r.x + r.w < L.lanes.x) continue;
            v.emitClip(e, L, p, tr, c, r);
        };
        for (tr.midi_clips.items) |*c| if (c.lane == pl.id) piano.emitArrangeClip(v, e, L, p, tr, c, clipIn(v, L, lr, c.start, c.length));
        // comp range being dragged
        if (v.drag == .comp and v.drag.comp.playlist == pl.id) {
            const d = v.drag.comp;
            const x0 = v.tickToX(L, @min(d.t0, d.t1));
            const x1 = v.tickToX(L, @max(d.t0, d.t1));
            e.rect(.{ .x = x0, .y = lr.y, .w = @max(1, x1 - x0), .h = lr.h }, tk.withAlpha(t.accent, 60), 0, L.lanes);
        }
    }
}

fn clipIn(v: *const View, L: Layout, lr: Rect, start: Tick, length: Tick) Rect {
    const x0 = v.tickToX(L, start);
    const x1 = v.tickToX(L, start + length);
    return .{ .x = x0, .y = lr.y + 1, .w = @max(1, x1 - x0), .h = lr.h - 2 };
}

/// Badge on a linked clip ("∞" + group size); click = make unique.
pub fn emitBadge(v: *View, e: *draw.Emitter, p: *const core.Project, id: Id, r: Rect, clip: Rect) void {
    const n = M.linkCount(p, id);
    if (n < 2 or r.w < 34) return;
    const t = &v.tok;
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "\u{221e}{d}", .{n}) catch return;
    const w = e.measure(.micro, s) + 6;
    const b = Rect{ .x = r.x + r.w - w - 3, .y = r.y + r.h - 13, .w = w, .h = 11 };
    e.rect(b, tk.withAlpha(0xff000000, 150), 2, clip);
    e.text(.micro, s, b.x + 3, b.y + 8.5, t.text_primary, b.intersect(clip));
    v.node(.{ .link_badge = id }, b, clip);
}

/// Pointer down on our targets (true = handled).
pub fn intercept(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, mods: T.Mods) bool {
    switch (target) {
        .takes_toggle => |id| {
            const tr = &p.tracks.items[p.trackIndex(id) orelse return true];
            const on = !v.pendingBool(.set_track_lanes_shown, id, tr.show_lanes);
            if (on and tr.playlists.items.len == 0) v.edit(.{ .add_playlist = .{ .track = id } }, 0);
            v.edit(.{ .set_track_lanes_shown = .{ .track = id, .on = on } }, 0);
            return true;
        },
        .take_lane => |pl| {
            const loc = M.findPlaylist(p, pl) orelse return true;
            const tk0 = v.snap(v.xToTick(L, x), mods);
            v.drag = .{ .comp = .{ .playlist = pl, .track = p.tracks.items[loc.track].id, .t0 = tk0, .t1 = tk0 } };
            v.sel_track = p.tracks.items[loc.track].id;
            return true;
        },
        .link_badge => |id| {
            v.edit(.{ .make_clip_unique = .{ .clip = id } }, 0);
            return true;
        },
        else => return false,
    }
}

pub fn pointerDrag(v: *View, L: Layout, x: f32, mods: T.Mods) void {
    if (v.drag != .comp) return;
    v.drag.comp.t1 = v.snap(v.xToTick(L, x), mods);
}

pub fn pointerUp(v: *View) void {
    if (v.drag != .comp) return;
    const d = v.drag.comp;
    const a = @max(0, @min(d.t0, d.t1));
    const b = @max(d.t0, d.t1);
    if (b > a) v.edit(.{ .comp_playlist = .{ .playlist = d.playlist, .start = a, .end = b } }, 0);
}
