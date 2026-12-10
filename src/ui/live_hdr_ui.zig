//! Live-style arrangement track headers (the Arrange + Session layout; docs/tests/live-layout).
//!
//! Clean-room, after the Live 12 manual (Arrangement View §6.1/6.9/6.15, Mixing §18.1–18.4) and
//! our own measurements (R18: lanes in 17 pt steps). Headers stay on the LEFT (3DAW, D10) and
//! behave as Live's:
//!
//! - **Main at the bottom.** Return tracks and the Main track are docked at the bottom of the
//!   arrangement (Live: "the bottom end of the Arrangement View"); the other tracks scroll above
//!   them and "+ Track" sits after the last of those (Live's drop area), not under Main.
//! - **View switches** under Main (Live: bottom-right of the Arrangement): I/O, Sends, Returns,
//!   Mixer — also ⌘⌥I / ⌘⌥S / ⌘⌥R / ⌘⌥M. Returns hides/shows the return tracks; the others show
//!   the header sections (I/O routing row, send row, volume + pan row).
//! - **Header controls**: fold triangle, name, colour, track activator (the track number, lit
//!   while the track plays), solo, arm. Returns have no arm; Main has no activator, solo or arm.
//! - **Fold**: every track folds to its title row (U, or the triangle); unfolding restores its
//!   height. Groups fold their members as before.
//! - **Height**: dragging the lower edge steps in 17 pt (Live's measured quantum), ⌥-drag sizes
//!   every track; double-click resets.
//! - **Selection**: click a header selects that track, ⇧-click a range, ⌘-click adds/removes;
//!   activator / solo / arm on a selected track switch every selected track (Live §18.2), as do
//!   0 / S / C / U.
//! - **Clip gain** (clip bar): a slider (drag, ⇧ fine, double-click 0 dB) and a typed value
//!   (click without dragging, type, Return; Esc cancels), as Live's Gain control.
//!
//! Elsewhere (3DAW Default and the other layouts) nothing changes.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const av = @import("areas_view.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const M = core.project;
const none = M.none;

/// The view-switch strip under the Main track (Live keeps its Optimize toggles there too).
pub const bar_h: f32 = 20;
/// Live's lane-height quantum (R18 §2.3: 17 / 51 / 68 / 85 in 330 saved sets).
pub const quantum: f32 = 17;
/// The dock never takes more than this share of the arrangement (small windows keep lanes).
pub const dock_max_share: f32 = 0.6;
pub const max_sel = 64;

pub const Switch = enum(u8) { io, sends, returns, mixer };
pub const switch_labels = [_][]const u8{ "I/O", "S", "R", "M" };
pub const switch_names = [_][]const u8{ "In/Out", "Sends", "Returns", "Mixer" };

pub const State = struct {
    /// null = on in the Arrange + Session layout, off elsewhere (tests force it).
    on: ?bool = null,
    show: [4]bool = .{ false, true, true, true }, // io, sends, returns, mixer (Live's defaults)
    /// Per track index: offset in the dock (NaN = scrolls with the others). computeRows fills it.
    dock_off: std.ArrayList(f32) = .empty,
    dock_h: f32 = 0,
    docking: bool = false,
    /// Header selection (Live: ⇧ / ⌘ click on track titles). Valid while it holds `sel_track`.
    sel: [max_sel]Id = undefined,
    sel_n: u8 = 0,
    anchor: Id = none,
    /// Heights before a fold (unfold restores them).
    unfold: std.AutoHashMapUnmanaged(Id, ?f32) = .empty,
    /// Clip gain typed entry (clip bar).
    gain_edit: ?struct { clip: Id, buf: [16]u8 = undefined, len: u8 = 0 } = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.dock_off.deinit(gpa);
        s.unfold.deinit(gpa);
    }
};

pub fn on(v: *const View) bool {
    if (v.lh.on) |o| return o;
    if (v.ws.list.items.len == 0) return false;
    return av.cur(v).id.eql("arrange_session");
}

pub fn shown(v: *const View, s: Switch) bool {
    return !on(v) or v.lh.show[@intFromEnum(s)];
}

pub fn isDockRole(r: M.TrackRole) bool {
    return r == .ret or r == .main;
}

/// Hidden by the Returns view switch.
pub fn hiddenByReturns(v: *const View, p: *const core.Project, i: usize) bool {
    return on(v) and !v.lh.show[@intFromEnum(Switch.returns)] and p.tracks.items[i].role == .ret;
}

// ------------------------------------------------------------------ geometry

/// Offset of track `i` inside the dock, null when it scrolls with the others.
pub fn dockOff(v: *const View, i: usize) ?f32 {
    if (!v.lh.docking or i >= v.lh.dock_off.items.len) return null;
    const o = v.lh.dock_off.items[i];
    return if (std.math.isNan(o)) null else o;
}

/// Dock height as drawn (capped so small windows keep some lanes).
pub fn dockH(v: *const View, L: Layout) f32 {
    if (!v.lh.docking) return 0;
    return @min(v.lh.dock_h, @max(0, (L.arr.h - bar_h) * dock_max_share));
}

/// Space at the bottom of the arrangement that does not scroll (dock + switch strip).
pub fn reserve(v: *const View, L: Layout) f32 {
    if (!v.lh.docking) return 0;
    return @min(L.arr.h, dockH(v, L) + bar_h);
}

pub fn dockTop(v: *const View, L: Layout) f32 {
    return L.arr.y + L.arr.h - reserve(v, L);
}

/// The scrolling part: same layout, header / lane clip rects end above the dock.
pub fn scrollL(v: *const View, L: Layout) Layout {
    var s = L;
    const h = @max(0, dockTop(v, L) - L.arr.y);
    s.headers.h = @min(s.headers.h, h);
    s.lanes.h = @min(s.lanes.h, h);
    return s;
}

/// The dock: header / lane clip rects cover only it.
pub fn dockL(v: *const View, L: Layout) Layout {
    var d = L;
    const y = dockTop(v, L);
    d.headers.y = y;
    d.headers.h = dockH(v, L);
    d.lanes.y = y;
    d.lanes.h = d.headers.h;
    return d;
}

/// Clip rect for track `i`'s header (the dock or the scrolling part).
pub fn headerClip(v: *const View, L: Layout, i: usize) Rect {
    return if (dockOff(v, i) != null) dockL(v, L).headers else scrollL(v, L).headers;
}

/// `r` lies wholly inside `clip` (a control half under the dock is not offered over MCP).
pub fn fullVis(r: Rect, clip: Rect) bool {
    const i = r.intersect(clip);
    return r.w > 0 and r.h > 0 and i.w >= r.w - 0.5 and i.h >= r.h - 0.5;
}

pub fn laneClip(v: *const View, L: Layout, i: usize) Rect {
    return if (dockOff(v, i) != null) dockL(v, L).lanes else scrollL(v, L).lanes;
}

/// The view switches under the dock, in the header column.
pub fn switchRect(v: *const View, L: Layout, s: Switch) Rect {
    const y = L.arr.y + L.arr.h - bar_h + 3;
    const w: f32 = if (s == .io) 30 else 18;
    // right-aligned in the header column, Live's order I/O · S · R · M
    var x = L.headers.x + L.headers.w - 8;
    var k: usize = switch_labels.len;
    while (k > @intFromEnum(s)) {
        k -= 1;
        x -= (if (k == 0) @as(f32, 30) else 18) + 3;
    }
    _ = v;
    return .{ .x = x, .y = y, .w = w, .h = bar_h - 6 };
}

/// Called by automation.computeRows once `row_top` is filled: dock offsets and height.
pub fn layoutDock(v: *View, p: *const core.Project, heights: []const f32) void {
    v.lh.dock_off.clearRetainingCapacity();
    v.lh.dock_h = 0;
    v.lh.docking = on(v);
    if (!v.lh.docking) return;
    v.lh.dock_off.ensureTotalCapacity(v.gpa, p.tracks.items.len) catch {
        v.lh.docking = false;
        return;
    };
    for (p.tracks.items, 0..) |*tr, i| {
        if (!isDockRole(tr.role) or i >= heights.len) {
            v.lh.dock_off.appendAssumeCapacity(std.math.nan(f32));
            continue;
        }
        v.lh.dock_off.appendAssumeCapacity(v.lh.dock_h);
        v.lh.dock_h += heights[i];
    }
}

/// The docked track under window y (null: not in the dock).
pub fn trackAtY(v: *const View, L: Layout, p: *const core.Project, y: f32) ?usize {
    if (!v.lh.docking) return null;
    const top = dockTop(v, L);
    if (y < top or y >= top + dockH(v, L)) return null;
    for (p.tracks.items, 0..) |_, i| {
        const off = dockOff(v, i) orelse continue;
        if (@import("mixer_ui.zig").hidden(v, p, i)) continue;
        const r = v.trackRow(L, i);
        _ = off;
        if (y >= r.y and y < r.y + r.h + @import("automation_ui.zig").extraHeight(v, &p.tracks.items[i])) return i;
    }
    return null;
}

// ------------------------------------------------------------------ selection

pub fn isSelected(v: *const View, id: Id) bool {
    if (v.sel_track == null) return false;
    if (v.sel_track.? == id) return true;
    return selValid(v) and std.mem.indexOfScalar(Id, v.lh.sel[0..v.lh.sel_n], id) != null;
}

/// The header selection still holds the selected track (else something else selected).
pub fn selValid(v: *const View) bool {
    const s = v.sel_track orelse return false;
    return v.lh.sel_n > 0 and std.mem.indexOfScalar(Id, v.lh.sel[0..v.lh.sel_n], s) != null;
}

/// Selected tracks (header selection, else the selected track).
pub fn selected(v: *const View, out: *std.ArrayList(Id), gpa: std.mem.Allocator) !void {
    if (selValid(v)) return out.appendSlice(gpa, v.lh.sel[0..v.lh.sel_n]);
    if (v.sel_track) |t| try out.append(gpa, t);
}

fn selectHeader(v: *View, p: *const core.Project, id: Id, mods: T.Mods) void {
    const s = &v.lh;
    if (mods.cmd and selValid(v)) { // add / remove
        if (std.mem.indexOfScalar(Id, s.sel[0..s.sel_n], id)) |k| {
            if (s.sel_n > 1) {
                std.mem.copyForwards(Id, s.sel[k .. s.sel_n - 1], s.sel[k + 1 .. s.sel_n]);
                s.sel_n -= 1;
                if (v.sel_track != null and v.sel_track.? == id) v.sel_track = s.sel[0];
            }
            return;
        }
        if (s.sel_n < max_sel) {
            s.sel[s.sel_n] = id;
            s.sel_n += 1;
        }
        v.sel_track = id;
        return;
    }
    if (mods.shift and s.anchor != none and p.trackIndex(s.anchor) != null and selValid(v)) { // range
        const a = p.trackIndex(s.anchor).?;
        const b = p.trackIndex(id) orelse return;
        s.sel_n = 0;
        var k = @min(a, b);
        while (k <= @max(a, b) and s.sel_n < max_sel) : (k += 1) {
            if (@import("mixer_ui.zig").hidden(v, p, k)) continue;
            s.sel[s.sel_n] = p.tracks.items[k].id;
            s.sel_n += 1;
        }
        v.sel_track = id;
        return;
    }
    s.sel[0] = id;
    s.sel_n = 1;
    s.anchor = id;
    v.sel_track = id;
}

// ------------------------------------------------------------------ fold + height

pub fn isFolded(v: *const View, id: Id) bool {
    return v.lh.unfold.contains(id);
}

/// Fold a track to its title row, or unfold it to the height it had.
pub fn toggleFold(v: *View, p: *const core.Project, id: Id) void {
    const i = p.trackIndex(id) orelse return;
    if (p.tracks.items[i].role == .group) return @import("mixer_ui.zig").toggleFold(v, id);
    if (v.lh.unfold.fetchRemove(id)) |kv| {
        if (kv.value) |h| v.track_hs.put(v.gpa, id, h) catch {} else _ = v.track_hs.remove(id);
        return;
    }
    v.lh.unfold.put(v.gpa, id, v.track_hs.get(id)) catch return;
    v.track_hs.put(v.gpa, id, v.tok.track_h_min) catch {};
}

/// A dragged height in the Live layout: 17 pt steps (never below the title row).
pub fn snapHeight(v: *const View, h: f32) f32 {
    if (!on(v)) return h;
    return @max(v.tok.track_h_min, @round(h / quantum) * quantum);
}

// ------------------------------------------------------------------ drawing

pub fn activatorLabel(p: *const core.Project, tr: *const M.Track, buf: []u8) []const u8 {
    if (tr.role == .ret) {
        var k: u8 = 0;
        for (p.tracks.items) |*t| {
            if (t.id == tr.id) break;
            if (t.role == .ret) k += 1;
        }
        return std.fmt.bufPrint(buf, "{c}", .{@as(u8, 'A') + @min(k, 25)}) catch "";
    }
    var n: usize = 0;
    for (p.tracks.items) |*t| {
        if (t.role == .normal or t.role == .group) n += 1;
        if (t.id == tr.id) break;
    }
    return std.fmt.bufPrint(buf, "{d}", .{n}) catch "";
}

pub fn foldRect(row: Rect) Rect {
    return .{ .x = row.x + 7, .y = row.y + 5, .w = 12, .h = 15 };
}

pub fn ioRect(row: Rect, hw: f32, sends_row: bool) Rect {
    return .{ .x = row.x + 12, .y = row.y + (if (sends_row) @as(f32, 56) else 43), .w = @max(0, hw - 30), .h = 11 };
}

/// Where the track's audio goes (its group, else Main) — Live's "Audio To".
pub fn outputName(p: *const core.Project, tr: *const M.Track) []const u8 {
    if (tr.role == .main) return "Ext. Out";
    if (tr.parent != none) if (p.trackIndex(tr.parent)) |gi| return p.tracks.items[gi].name.slice();
    return "Main";
}

/// The I/O row: "In <source> · Out <destination>" (readout; routing is chosen in the mixer).
pub fn emitIo(v: *View, e: *draw.Emitter, p: *const core.Project, tr: *const M.Track, row: Rect, clip: Rect, hw: f32) void {
    if (!on(v) or !v.lh.show[@intFromEnum(Switch.io)]) return;
    const sends_row = v.lh.show[@intFromEnum(Switch.sends)] and tr.role != .ret and tr.role != .main and hasReturns(p);
    const r = ioRect(row, hw, sends_row);
    if (r.y + r.h > row.y + row.h - 1) return;
    const t = &v.tok;
    var buf: [96]u8 = undefined;
    const in: []const u8 = switch (tr.role) {
        .ret, .main => "Sends",
        .group => "Group",
        .normal => if (tr.kind == .midi) (if (tr.midi_in_device.len > 0) tr.midi_in_device.slice() else "All Ins") else "Ext. In",
    };
    const s = std.fmt.bufPrint(&buf, "In {s} \u{00b7} Out {s}", .{ in, outputName(p, tr) }) catch "";
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    vw.textFit(e, .micro, s, r.x + 3, r.y + 8.5, t.text_secondary, r.w - 6, r.intersect(clip));
    v.node(.{ .track_io = tr.id }, r, clip);
}

fn hasReturns(p: *const core.Project) bool {
    for (p.tracks.items) |t| if (t.role == .ret) return true;
    return false;
}

/// Dock background and its top edge (before the docked rows), after the scrolled rows.
pub fn emitDockBack(v: *View, e: *draw.Emitter, L: Layout) void {
    if (!v.lh.docking) return;
    const t = &v.tok;
    const top = dockTop(v, L);
    const r = Rect{ .x = L.arr.x, .y = top, .w = L.arr.w, .h = reserve(v, L) };
    e.rect(r, if (t.arrangement_lane != 0) t.arrangement_lane else t.surface_inset, 0, L.arr);
    e.rect(.{ .x = L.headers.x, .y = top, .w = L.headers.w, .h = r.h }, t.surface_panel, 0, L.arr);
    e.rect(.{ .x = L.arr.x, .y = top - 1, .w = L.arr.w, .h = 2 }, t.line_divider, 0, L.arr);
}

/// The view switches (after the docked rows).
pub fn emitSwitches(v: *View, e: *draw.Emitter, L: Layout) void {
    if (!v.lh.docking) return;
    const t = &v.tok;
    const clip = Rect{ .x = L.headers.x, .y = L.arr.y, .w = L.headers.w, .h = L.arr.h };
    for (0..switch_labels.len) |k| {
        const s: Switch = @enumFromInt(k);
        const r = switchRect(v, L, s);
        if (r.x < L.headers.x + 4) continue;
        v.button(e, r, switch_labels[k], v.lh.show[k], t.accent, clip);
        v.node(.{ .view_switch = @intCast(k) }, r, clip);
    }
}

// ------------------------------------------------------------------ input

/// ⌘⌥I / ⌘⌥S / ⌘⌥R / ⌘⌥M (preset toggles whose targets are header sections).
pub fn toggleAction(v: *View, action: []const u8) bool {
    if (!on(v)) return false;
    const map = [_]struct { []const u8, Switch }{ .{ "view.io", .io }, .{ "view.sends", .sends }, .{ "view.returns", .returns }, .{ "view.mixer", .mixer } };
    for (map) |m| if (std.mem.eql(u8, action, m[0])) {
        flip(v, m[1]);
        return true;
    };
    return false;
}

fn flip(v: *View, s: Switch) void {
    const k = @intFromEnum(s);
    v.lh.show[k] = !v.lh.show[k];
    av.say(v, "{s} {s}", .{ switch_names[k], if (v.lh.show[k]) "shown" else "hidden" });
}

/// Before the generic arrangement handling. True if consumed.
pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    _ = L;
    if (v.lh.gain_edit != null and target != .clip_gain_bar) commitGain(v); // a click elsewhere commits
    switch (target) {
        .view_switch => |k| {
            if (k < switch_labels.len) flip(v, @enumFromInt(k));
            return true;
        },
        .lane_fold => |id| {
            toggleFold(v, p, id);
            return true;
        },
        .track_io => |id| {
            selectHeader(v, p, id, .{});
            return true;
        },
        .clip_gain_bar => |id| return gainDown(v, p, id, x, y, clicks),
        else => {},
    }
    if (!on(v)) return false;
    switch (target) {
        .track_header => |id| {
            if (clicks >= 2) return false; // rename
            selectHeader(v, p, id, mods);
            v.sel_clip = null;
            return true;
        },
        .mute, .solo, .arm => |id| {
            if (!selValid(v) or v.lh.sel_n < 2 or !isSelected(v, id)) return false;
            const i = p.trackIndex(id) orelse return true;
            const tr = &p.tracks.items[i];
            const to = switch (target) {
                .mute => !v.pendingBool(.set_track_mute, id, tr.mute),
                .solo => !v.pendingBool(.set_track_solo, id, tr.solo),
                else => !v.pendingBool(.set_track_arm, id, tr.arm),
            };
            for (v.lh.sel[0..v.lh.sel_n]) |tid| {
                const k = p.trackIndex(tid) orelse continue;
                const role = p.tracks.items[k].role;
                switch (target) {
                    .mute => if (role != .main) v.edit(.{ .set_track_mute = .{ .track = tid, .on = to } }, 0),
                    .solo => if (role != .main) v.edit(.{ .set_track_solo = .{ .track = tid, .on = to } }, 0),
                    else => if (role == .normal) v.edit(.{ .set_track_arm = .{ .track = tid, .on = to } }, 0),
                }
            }
            return true;
        },
        else => return false,
    }
}

// ------------------------------------------------------------------ clip gain (clip bar)

pub const gain_min: f32 = -70;
pub const gain_max: f32 = 24;

fn gainDown(v: *View, p: *const core.Project, id: Id, x: f32, y: f32, clicks: u8) bool {
    const loc = p.findClip(id) orelse return true;
    const g = p.tracks.items[loc.track].clips.items[loc.clip].gain_db;
    if (clicks >= 2) {
        v.lh.gain_edit = null;
        v.edit(.{ .set_clip_gain = .{ .clip = id, .db = 0 } }, 0);
        return true;
    }
    const n = @import("states_ui.zig").topNode(v, .{ .clip_gain_bar = id });
    const w = if (n) |nn| nn.rect.w else 80;
    v.drag = .{ .clip_gain_bar = .{ .clip = id, .x0 = x, .y0 = y, .db0 = g, .w = w, .moved = false } };
    return true;
}

pub fn gainDrag(v: *View, x: f32, y: f32, mods: T.Mods) void {
    const d = &v.drag.clip_gain_bar;
    if (!d.moved and @abs(x - d.x0) + @abs(y - d.y0) < 3) return;
    d.moved = true;
    v.lh.gain_edit = null;
    const k: f32 = if (mods.shift) 0.1 else 1;
    // the bar reads both ways (UX audit F6): right / up raises; 1 dB per 2 pt at full speed
    const db = std.math.clamp(d.db0 + vw.dragDelta(d.x0, d.y0, x, y) * 0.5 * k, gain_min, gain_max);
    v.edit(.{ .set_clip_gain = .{ .clip = d.clip, .db = @round(db * 10) / 10 } }, v.dragKey(41, d.clip));
}

/// Release without moving: type a value (Live: click the control, type, Return).
pub fn gainUp(v: *View) void {
    const d = v.drag.clip_gain_bar;
    if (d.moved) return;
    v.lh.gain_edit = .{ .clip = d.clip };
}

pub fn gainEditing(v: *const View) bool {
    return v.lh.gain_edit != null;
}

/// Keys while typing a clip gain. Always consumes them.
pub fn gainKey(v: *View, key: T.Key) void {
    const g = &(v.lh.gain_edit orelse return);
    _ = g;
    const ge = &v.lh.gain_edit.?;
    switch (key) {
        .escape => v.lh.gain_edit = null,
        .enter, .tab => commitGain(v),
        .backspace, .delete => {
            if (ge.len == 0) { // Live: Delete puts a control back to its default
                const clip = ge.clip;
                v.lh.gain_edit = null;
                v.edit(.{ .set_clip_gain = .{ .clip = clip, .db = 0 } }, 0);
            } else ge.len -= 1;
        },
        else => {},
    }
}

pub fn gainText(v: *View, s: []const u8) void {
    const ge = &(v.lh.gain_edit orelse return);
    _ = ge;
    const g = &v.lh.gain_edit.?;
    for (s) |ch| {
        const ok = (ch >= '0' and ch <= '9') or ch == '.' or ch == ',' or ch == '-' or ch == '+';
        if (!ok or g.len >= g.buf.len) continue;
        g.buf[g.len] = if (ch == ',') '.' else ch;
        g.len += 1;
    }
}

/// Parses the typed text ("−6", "+3.5", "-inf" is not offered: −70 dB is the floor).
pub fn parseGain(s: []const u8) ?f32 {
    const txt = std.mem.trim(u8, s, " ");
    if (txt.len == 0) return null;
    const val = std.fmt.parseFloat(f32, if (txt[0] == '+') txt[1..] else txt) catch return null;
    if (std.math.isNan(val)) return null;
    return std.math.clamp(val, gain_min, gain_max);
}

fn commitGain(v: *View) void {
    const g = v.lh.gain_edit orelse return;
    v.lh.gain_edit = null;
    const db = parseGain(g.buf[0..g.len]) orelse return;
    v.edit(.{ .set_clip_gain = .{ .clip = g.clip, .db = @round(db * 10) / 10 } }, 0);
}

/// Text shown in the gain slider (the typed text while typing).
pub fn gainLabel(v: *const View, cid: Id, db: f32, buf: []u8) []const u8 {
    if (v.lh.gain_edit) |g| if (g.clip == cid) {
        return std.fmt.bufPrint(buf, "{s}\u{2502} dB", .{g.buf[0..g.len]}) catch "";
    };
    return std.fmt.bufPrint(buf, "{s}{d:.1} dB", .{ if (db > 0) "+" else "", db }) catch "";
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    const F = std.fmt.bufPrint;
    var idb: [128]u8 = undefined;
    var b1: [256]u8 = undefined;
    var b2: [512]u8 = undefined;
    // the header selection (Live ⇧ / ⌘ click)
    {
        var s: std.Io.Writer = .fixed(&b2);
        try s.writeAll("{\"tracks\":[");
        var ids: std.ArrayList(Id) = .empty;
        defer ids.deinit(v.gpa);
        selected(v, &ids, v.gpa) catch {};
        for (ids.items, 0..) |id, k| try s.print("{s}{d}", .{ if (k == 0) "" else ",", id });
        try s.print("],\"live_headers\":{},\"docked\":{},\"dock_top\":{d:.1},\"dock_h\":{d:.1}}}", .{ on(v), v.lh.docking, dockTop(v, L), dockH(v, L) });
        try View.put(w, first, filter, .{ .id = "arrangement.track_selection", .parent = "arrangement", .role = "status", .name = "Selected tracks", .rect = .{}, .visible = false, .value = s.buffered() });
    }
    if (v.lh.docking) for (0..switch_labels.len) |k| {
        const r = switchRect(v, L, @enumFromInt(k));
        try View.put(w, first, filter, .{ .id = try F(&idb, "arrangement.view_switch.{s}", .{@tagName(@as(Switch, @enumFromInt(k)))}), .parent = "arrangement", .role = "toggle", .name = switch_names[k], .rect = r, .visible = r.x >= L.headers.x + 4, .extra = try F(&b1, ",\"checked\":{}", .{v.lh.show[k]}), .actions = "[\"click\"]" });
    };
    if (!on(v)) return;
    for (p.tracks.items, 0..) |*tr, i| {
        if (tr.role == .main) continue;
        const row = v.trackRow(L, i);
        const clip = headerClip(v, L, i);
        const rv = View.vis(row, clip) and !@import("mixer_ui.zig").hidden(v, p, i);
        var pidb: [96]u8 = undefined;
        const hid = try F(&pidb, "arrangement.track.{d}.header", .{tr.id});
        if (tr.role != .group) try View.put(w, first, filter, .{ .id = try F(&idb, "{s}.fold", .{hid}), .parent = hid, .role = "toggle", .name = "Fold track", .rect = foldRect(row), .visible = rv and fullVis(foldRect(row), clip), .extra = try F(&b1, ",\"checked\":{}", .{isFolded(v, tr.id)}), .actions = "[\"click\"]" });
    }
    if (v.lh.show[@intFromEnum(Switch.io)]) for (p.tracks.items, 0..) |*tr, i| {
        const n = @import("states_ui.zig").topNode(v, .{ .track_io = tr.id }) orelse continue;
        _ = i;
        var pidb: [96]u8 = undefined;
        const hid = try F(&pidb, "arrangement.track.{d}.header", .{tr.id});
        try View.put(w, first, filter, .{ .id = try F(&idb, "{s}.io", .{hid}), .parent = hid, .role = "readout", .name = "In/Out", .rect = n.rect, .visible = fullVis(n.rect, n.clip), .value = try F(&b1, "{{\"out_track\":{d}}}", .{if (tr.role == .main) 0 else if (tr.parent != none) tr.parent else (if (M.mainIndex(p)) |mi| p.tracks.items[mi].id else 0)}) });
    };
}
