//! M4 mixer in the arrangement (hand-laid like the rest of the arrangement; D36: no animation).
//!
//! - Group tracks get a fold toggle (`>` folded, `v` open) on their header; folding hides every
//!   track inside the group (any depth): rows of hidden tracks take no height. Folding is view
//!   state, not in the project (each person folds their own view).
//! - Tracks inside groups show one thin bar per nesting level, in the group's colour.
//! - Return tracks live at the bottom: "+ Track" inserts above them, "+ Return" adds one there.
//! - Every non-return track has one send bar per return track (third header row, letter A, B, …):
//!   drag sets the level (−60…+6 dB; Shift = fine), double-click toggles 0 dB / off.
//! - ⌘G puts the selected track into a new group; ⇧⌘G takes it out of its group.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const M = core.project;

pub const send_min: f32 = -60;
pub const send_max: f32 = 6;

/// True if a group above track `i` is folded.
pub fn hidden(v: *const View, p: *const core.Project, i: usize) bool {
    if (@import("live_hdr_ui.zig").hiddenByReturns(v, p, i)) return true; // Live: the Returns switch
    if (v.folded.count() == 0) return false;
    var up = p.tracks.items[i].parent;
    var hops: usize = 0;
    while (up != M.none and hops <= p.tracks.items.len) : (hops += 1) {
        if (v.folded.contains(up)) return true;
        const k = p.trackIndex(up) orelse return false;
        up = p.tracks.items[k].parent;
    }
    return false;
}

/// Where a new plain track goes: above the first return track.
pub fn newTrackIndex(p: *const core.Project) u32 {
    for (p.tracks.items, 0..) |t, i| if (t.role == .ret or t.role == .main) return @intCast(i);
    return @intCast(p.tracks.items.len);
}

pub fn toggleFold(v: *View, group: Id) void {
    if (!v.folded.remove(group)) v.folded.put(v.gpa, group, {}) catch {};
}

fn foldRect(row: Rect, hw: f32) Rect {
    // left of the automation "A" toggle (mute.x − 36) and the view-mode chip
    const H = vw.headerParts(row, hw);
    return .{ .x = H.mute.x - 56, .y = H.mute.y, .w = 18, .h = 15 };
}

/// Right edge for the track name: left of the first chip in the title row (fold / RET / MAIN,
/// else the automation "A" toggle), with a 4 pt gap (UX audit F1: long names ran under them).
pub fn nameRight(role: M.TrackRole, row: Rect, hw: f32) f32 {
    const H = vw.headerParts(row, hw);
    const f = foldRect(row, hw);
    const left = switch (role) {
        .group, .ret, .fx_layer => f.x,
        .main => f.x - 8,
        .normal => H.mute.x - 36, // automation_ui.autoToggleRect
    };
    return left - 4;
}

/// Send `k`'s rect in a header (D117: the right-hand header's mixer column).
pub fn sendRectL(v: *const View, L: Layout, p: *const core.Project, row: Rect, k: usize) Rect {
    if (!L.hdr_right) return sendRect(p, row, k, L.headers.w);
    var n: usize = 0;
    for (p.tracks.items) |t| n += @intFromBool(t.role == .ret);
    return @import("live_hdr_ui.zig").sendRect(v, row, L.headers.w, k, n);
}

pub fn sendRect(p: *const core.Project, row: Rect, k: usize, hw: f32) Rect {
    var n: usize = 0;
    for (p.tracks.items) |t| n += @intFromBool(t.role == .ret);
    // D155: the sends share the line with Width (under Pan): they take the gain column
    const avail = @round(@max(0, hw - 40) * 116 / 180) + 3;
    const w = @min(44, avail / @as(f32, @floatFromInt(@max(n, 1))) - 3);
    return .{ .x = row.x + 12 + @as(f32, @floatFromInt(k)) * (w + 3), .y = row.y + 43, .w = w, .h = 10 };
}

fn sendOf(tr: *const M.Track, ret: Id) ?M.Send {
    for (tr.sends) |sd| if (sd.target == ret) return sd;
    return null;
}

/// After `View.emitHeader`: fold toggle, nesting bars, return badge, send bars.
pub fn emitHeader(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const M.Track, row: Rect) void {
    const t = &v.tok;
    const clip = L.headers;
    // nesting bars (one per level, in that group's colour)
    var up = tr.parent;
    var level = p.trackDepth(tr.id);
    var hops: usize = 0;
    while (up != M.none and level > 0 and hops <= p.tracks.items.len) : (hops += 1) {
        const k = p.trackIndex(up) orelse break;
        const g = &p.tracks.items[k];
        e.rect(.{ .x = row.x + 4 + 3 * @as(f32, @floatFromInt(level - 1)), .y = row.y, .w = 2, .h = row.h - 1 / v.scale }, tk.fromRgb24(g.color), 0, clip);
        level -= 1;
        up = g.parent;
    }
    const live = @import("live_hdr_ui.zig").on(v);
    if (!live) switch (tr.role) {
        .group => {
            const r = foldRect(row, L.headers.w);
            v.button(e, r, if (v.folded.contains(tr.id)) ">" else "v", false, t.accent, clip);
            v.node(.{ .fold = tr.id }, r, clip);
        },
        .ret => {
            const r = foldRect(row, L.headers.w);
            e.rect(r, t.accent_soft, 2, clip);
            e.text(.micro, "RET", r.x + 0.5, r.y + 11, t.accent, clip);
        },
        .main => {
            const r = Rect{ .x = foldRect(row, L.headers.w).x - 8, .y = foldRect(row, L.headers.w).y, .w = 26, .h = foldRect(row, L.headers.w).h };
            e.rect(r, t.accent_soft, 2, clip);
            e.text(.micro, "MAIN", r.x + 1, r.y + 11, t.accent, clip);
        },
        .fx_layer => {
            const r = foldRect(row, L.headers.w);
            e.rect(r, t.accent_soft, 2, clip);
            e.text(.micro, "FX", r.x + 3.5, r.y + 11, t.accent, clip);
        },
        .normal => {},
    };
    if (tr.role == .ret or tr.role == .main or tr.role == .fx_layer or row.h < 54 or !@import("live_hdr_ui.zig").shown(v, .sends)) return;
    var k: usize = 0;
    var buf: [8]u8 = undefined;
    for (p.tracks.items) |*rt| {
        if (rt.role != .ret) continue;
        defer k += 1;
        const r = sendRect(p, row, k, L.headers.w);
        if (r.w < 8) break;
        const sd = sendOf(tr, rt.id);
        const label = std.fmt.bufPrint(&buf, "{c}", .{'A' + @as(u8, @intCast(@min(k, 25)))}) catch "";
        const gsl = @import("glass_slider.zig");
        if (gsl.enabled(t)) { // D123: a pre-fader send keeps its modulation colour
            const u = if (sd) |s| std.math.clamp((s.gain_db - send_min) / (send_max - send_min), 0, 1) else 0;
            gsl.slider(e, t, r, u, .{ .label = label, .label_color = if (sd != null) t.text_primary else t.text_dim, .color = if (sd != null and sd.?.pre) t.modulation else null, .disabled = sd == null }, clip);
        } else {
            e.rect(r, t.surface_inset, t.radius_sm, clip);
            if (sd) |s| {
                const u = std.math.clamp((s.gain_db - send_min) / (send_max - send_min), 0, 1);
                e.rect(.{ .x = r.x, .y = r.y, .w = r.w * u, .h = r.h }, tk.withAlpha(if (s.pre) t.modulation else t.accent, 160), t.radius_sm, clip);
            }
            e.text(.micro, label, r.x + 2, r.y + 8.5, if (sd != null) t.text_primary else t.text_dim, r.intersect(clip));
        }
        v.node(.{ .send = .{ .track = tr.id, .ret = rt.id } }, r, clip);
    }
}

/// MCP tree nodes for the mixer controls in the track headers (fold, sends) and "+ Return"
/// (UX audit F3: they were drawn and clickable but missing from `ui_get_tree`).
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    const F = std.fmt.bufPrint;
    var idb: [128]u8 = undefined;
    var pidb: [128]u8 = undefined;
    var b1: [128]u8 = undefined;
    for (p.tracks.items, 0..) |*tr, i| {
        const row = v.trackRow(L, i);
        const rv = View.vis(row, @import("live_hdr_ui.zig").headerClip(v, L, i)) and !hidden(v, p, i);
        const hid = try F(&pidb, "arrangement.track.{d}.header", .{tr.id});
        if (tr.role == .group) {
            const r = if (@import("live_hdr_ui.zig").on(v)) @import("live_hdr_ui.zig").foldRect(row) else foldRect(row, L.headers.w);
            try View.put(w, first, filter, .{ .id = try F(&idb, "{s}.fold", .{hid}), .parent = hid, .role = "toggle", .name = "Fold group", .rect = r, .visible = rv and @import("live_hdr_ui.zig").fullVis(r, @import("live_hdr_ui.zig").headerClip(v, L, i)), .extra = try F(&b1, ",\"checked\":{}", .{v.folded.contains(tr.id)}), .actions = "[\"click\"]" });
        }
        if (tr.role == .ret or tr.role == .main or row.h < 54 or !@import("live_hdr_ui.zig").shown(v, .sends)) continue;
        if (L.hdr_right and row.h < 54) continue;
        var k: usize = 0;
        for (p.tracks.items) |*rt| {
            if (rt.role != .ret) continue;
            defer k += 1;
            const r = sendRectL(v, L, p, row, k);
            if (r.w < 8) break;
            const db: f32 = if (sendOf(tr, rt.id)) |sd| sd.gain_db else send_min;
            try View.put(w, first, filter, .{ .id = try F(&idb, "{s}.send.{d}", .{ hid, rt.id }), .parent = hid, .role = "slider", .name = rt.name.slice(), .rect = r, .visible = rv and @import("live_hdr_ui.zig").fullVis(r, @import("live_hdr_ui.zig").headerClip(v, L, i)), .value = try F(&b1, "{{\"current\":{d:.2},\"min\":{d},\"max\":{d},\"unit\":\"dB\",\"on\":{}}}", .{ db, send_min, send_max, sendOf(tr, rt.id) != null }), .actions = "[\"drag\",\"double_click\"]" });
        }
    }
    const r = addReturnRect(@import("piano_ui.zig").addMidiRect(v.addRow(L, p.tracks.items.len)));
    try View.put(w, first, filter, .{ .id = "arrangement.add_return", .parent = "arrangement", .role = "button", .name = "Add return track", .rect = r, .visible = View.vis(r, L.arr), .actions = "[\"click\"]" });
}

/// "+ Return", right of "+ MIDI" (`am`).
pub fn addReturnRect(am: Rect) Rect {
    return .{ .x = am.x + am.w + 6, .y = am.y, .w = am.w, .h = am.h };
}

/// "+ Return" next to "+ Track".
pub fn emitAddRow(v: *View, e: *draw.Emitter, L: Layout, add: Rect) void {
    const r = addReturnRect(add);
    v.button(e, r, "+ Return", false, v.tok.accent, L.headers);
    v.node(.add_return, r, L.headers);
}

/// Pointer down on a mixer target: true when handled.
pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, clicks: u8) bool {
    switch (target) {
        .fold => |id| toggleFold(v, id),
        .add_return => v.req(.add_return),
        .send => |s| {
            const i = p.trackIndex(s.track) orelse return true;
            v.sel_track = s.track;
            const cur = sendOf(&p.tracks.items[i], s.ret);
            if (clicks >= 2) {
                if (cur != null) v.edit(.{ .remove_send = .{ .track = s.track, .target = s.ret } }, 0) else v.edit(.{ .set_send = .{ .track = s.track, .target = s.ret, .db = 0 } }, 0);
                return true;
            }
            var k: usize = 0;
            for (p.tracks.items) |rt| if (rt.role == .ret) {
                if (rt.id == s.ret) break;
                k += 1;
            };
            const r = sendRectL(v, L, p, v.trackRow(L, i), k);
            v.drag = .{ .send = .{ .track = s.track, .ret = s.ret, .x0 = x, .y0 = y, .db0 = if (cur) |c| @max(send_min, c.gain_db) else send_min, .w = if (L.hdr_right) 120 else r.w, .pre = if (cur) |c| c.pre else false } };
        },
        else => return false,
    }
    return true;
}

/// Up or right raises the send, as the volume and pan next to it (Live drags its send knobs
/// vertically; click-through test 2026-12-18: an upward drag did nothing).
pub fn dragSend(v: *View, d: anytype, x: f32, y: f32, mods: T.Mods) void {
    const k: f32 = if (mods.shift) 0.1 else 1;
    const db = std.math.clamp(d.db0 + v.valueDelta(d.x0, d.y0, x, y) / @max(d.w, 1) * (send_max - send_min) * k, send_min, send_max);
    v.edit(.{ .set_send = .{ .track = d.track, .target = d.ret, .db = @round(db * 10) / 10, .pre = d.pre } }, v.dragKey(40, d.track ^ d.ret));
}

/// ⌘G / ⇧⌘G on the selected track.
pub fn groupKey(v: *View, p: *const core.Project, mods: T.Mods) void {
    if (!mods.cmd) return;
    const id = v.sel_track orelse return;
    const i = p.trackIndex(id) orelse return;
    if (mods.shift) {
        const tr = &p.tracks.items[i];
        if (tr.parent == M.none) return;
        const up = if (p.trackIndex(tr.parent)) |k| p.tracks.items[k].parent else M.none;
        v.edit(.{ .set_track_parent = .{ .track = id, .parent = up } }, 0);
    } else v.req(.{ .group_track = .{ .track = id } });
}
