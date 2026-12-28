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
    /// io, sends, returns, mixer. D117: I/O starts shown, as in Jorik's screenshots (Live's own
    /// default hides it).
    show: [4]bool = .{ true, true, true, true },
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
    var x = L.headers.x + L.headers.w - 8 - (if (L.hdr_right) @as(f32, 40) else 0); // D117: H W at the right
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
        if (y >= r.y and y < r.y + r.h + @import("rows_ui.zig").extraHeight(v, i) + @import("automation_ui.zig").extraHeight(v, &p.tracks.items[i])) return i;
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

pub fn selectHeader(v: *View, p: *const core.Project, id: Id, mods: T.Mods) void {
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

// ------------------------------------------------------------------ D117: headers on the right

/// Column widths (pt) of the right-hand header: name strip (the user drags it), I/O, mixer, meter.
pub const io_w: f32 = 64;
pub const mix_w: f32 = 80;
pub const meter_w: f32 = 10;
pub const name_min: f32 = 70;

/// The name strip's width: `View.header_w` less 90 (the 220 default gives Live's ~130 pt).
pub fn nameW(v: *const View) f32 {
    return @max(name_min, v.header_w - 90);
}

/// The whole header column: name strip, I/O column (while I/O is shown), mixer, meter.
pub fn headerWidth(v: *const View) f32 {
    return nameW(v) + (if (v.lh.show[@intFromEnum(Switch.io)]) io_w else 0) + mix_w + meter_w;
}

pub const Cols = struct { strip: Rect, io: Rect, mix: Rect, meter: Rect };

pub fn cols(v: *const View, row: Rect, hw: f32) Cols {
    const mx = row.x + hw - meter_w - mix_w;
    const io_on = v.lh.show[@intFromEnum(Switch.io)];
    const ix = if (io_on) mx - io_w else mx;
    const h = row.h - 1 / v.scale;
    return .{
        .strip = .{ .x = row.x + 1, .y = row.y, .w = @max(0, ix - row.x - 2), .h = h },
        .io = .{ .x = ix, .y = row.y, .w = if (io_on) io_w - 1 else 0, .h = h },
        .mix = .{ .x = mx, .y = row.y, .w = mix_w, .h = h },
        .meter = .{ .x = mx + mix_w, .y = row.y, .w = meter_w, .h = h },
    };
}

/// Live's mixer column: activator (track number) · S · arm on the first line, volume and pan on
/// the second, one send per return on the third. Main: volume, then pan.
pub fn parts(v: *const View, row: Rect, hw: f32, role: M.TrackRole) vw.HeaderParts {
    const c = cols(v, row, hw);
    const m = c.mix;
    const main = role == .main;
    return .{
        .row = row,
        .name = .{ .x = c.strip.x + 20, .y = row.y + 3, .w = @max(0, c.strip.w - 24 - (if (role == .normal) @as(f32, 34) else 18)), .h = 16 },
        .right = true,
        .strip_end = c.strip.x + c.strip.w,
        .mute = .{ .x = m.x + 3, .y = row.y + 4, .w = 36, .h = 14 },
        .solo = .{ .x = m.x + 41, .y = row.y + 4, .w = 17, .h = 14 },
        .arm = .{ .x = m.x + 60, .y = row.y + 4, .w = 17, .h = 14 },
        .gain = if (main) .{ .x = m.x + 3, .y = row.y + 4, .w = 36, .h = 14 } else .{ .x = m.x + 3, .y = row.y + 21, .w = 36, .h = 14 },
        // D174: Main stacks volume, pan and width on the left: its wide meter takes the right
        .pan = if (main) .{ .x = m.x + 3, .y = row.y + 21, .w = 36, .h = 14 } else .{ .x = m.x + 41, .y = row.y + 21, .w = 36, .h = 14 },
        // D155: Width in the empty slot right under Pan (third line, right column)
        .width = if (main) .{ .x = m.x + 3, .y = row.y + 38, .w = 36, .h = 14 } else .{ .x = m.x + 41, .y = row.y + 38, .w = 36, .h = 14 },
        .meter = .{ .x = c.meter.x + 3, .y = row.y + 3, .w = 4, .h = @max(4, row.h - 6) },
    };
}

/// Send `k` of `n` returns. D155: the third line's right column is Width (under Pan), so the
/// sends sit under the volume field; with two or more returns and room for a fourth line they
/// get that whole line instead.
pub fn sendRect(v: *const View, row: Rect, hw: f32, k: usize, n: usize) Rect {
    const m = cols(v, row, hw).mix;
    const nn: f32 = @floatFromInt(@max(n, 1));
    const line4 = n > 1 and row.h >= 71;
    const span: f32 = if (line4) m.w - 6 else 36;
    const w = @min(36, (span - (nn - 1) * 2) / nn);
    return .{ .x = m.x + 3 + @as(f32, @floatFromInt(k)) * (w + 2), .y = row.y + if (line4) @as(f32, 55) else 38, .w = w, .h = 14 };
}

fn dbText(buf: []u8, db: f32, floor: f32) []const u8 {
    if (db <= floor + 0.05) return "-\u{221e}";
    return std.fmt.bufPrint(buf, "{d:.1}", .{db}) catch "";
}

/// One header on the right (replaces View.emitHeader in the Live layout).
pub fn emitHeaderRight(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const M.Track, i: usize, row: Rect, sel: bool) void {
    const t = &v.tok;
    const clip = L.headers;
    const hw = L.headers.w;
    const c = cols(v, row, hw);
    const H = parts(v, row, hw, tr.role);
    const col = @import("skin.zig").trackColor(t, tr.color);
    // background (columns) and the hit area for selection / rename
    e.rect(.{ .x = row.x, .y = row.y, .w = hw, .h = c.strip.h }, t.surface_panel, 0, clip);
    v.node(.{ .track_header = tr.id }, c.strip, clip);
    // name strip in the track colour (Live: the whole strip; selected = lighter)
    const strip_col = if (sel) tk.mix(col, tk.rgba(255, 255, 255, 255), 0.25) else col;
    e.rect(c.strip, strip_col, 0, clip);
    const ink = vw.inkOn(t, strip_col);
    if (tr.role != .main) {
        const fr = foldRect(row);
        const folded = if (tr.role == .group) v.folded.contains(tr.id) else isFolded(v, tr.id);
        // a circled triangle, as Live's fold button
        e.rect(.{ .x = fr.x, .y = fr.y + 1, .w = 12, .h = 12 }, tk.withAlpha(ink, 60), 6, clip);
        if (folded) e.triangle(.{ .x = fr.x + 4.5, .y = fr.y + 4, .w = 4.5, .h = 6 }, ink, clip) else {
            var k: f32 = 0;
            while (k < 3) : (k += 1) e.rect(.{ .x = fr.x + 3 + k, .y = fr.y + 5.5 + k, .w = 6 - 2 * k, .h = 1 }, ink, 0, clip);
        }
        v.node(if (tr.role == .group) .{ .fold = tr.id } else .{ .lane_fold = tr.id }, fr, clip);
    } else {
        const fr = foldRect(row);
        e.rect(.{ .x = fr.x, .y = fr.y + 1, .w = 12, .h = 12 }, tk.withAlpha(ink, 60), 6, clip);
        var k: f32 = 0;
        while (k < 3) : (k += 1) e.rect(.{ .x = fr.x + 3 + k, .y = fr.y + 5.5 + k, .w = 6 - 2 * k, .h = 1 }, ink, 0, clip);
    }
    vw.textFit(e, .sm, tr.name.slice(), H.name.x, H.name.y + 12, ink, H.name.w, H.name.intersect(clip));
    // nesting bars (groups) at the strip's left edge
    {
        var up = tr.parent;
        var level = p.trackDepth(tr.id);
        var hops: usize = 0;
        while (up != M.none and level > 0 and hops <= p.tracks.items.len) : (hops += 1) {
            const k = p.trackIndex(up) orelse break;
            const g = &p.tracks.items[k];
            e.rect(.{ .x = c.strip.x + 1 + 3 * @as(f32, @floatFromInt(level - 1)), .y = row.y, .w = 2, .h = c.strip.h }, tk.fromRgb24(g.color), 0, clip);
            level -= 1;
            up = g.parent;
        }
    }
    // Live's track menu handle (three lines) at the strip's bottom-left
    if (row.h >= 36) for (0..3) |k| e.rect(.{ .x = c.strip.x + 6, .y = row.y + row.h - 12 + @as(f32, @floatFromInt(k)) * 3, .w = 8, .h = 1 }, tk.withAlpha(ink, 170), 0, clip);
    // I/O column
    if (c.io.w > 0) @import("live_ui.zig").emitIo(v, e, p, tr, row, c.io, clip);
    // mixer column
    e.rect(.{ .x = c.mix.x, .y = row.y, .w = 1, .h = c.strip.h }, t.line_divider, 0, clip);
    var buf: [24]u8 = undefined;
    switch (tr.role) {
        .normal, .group, .ret => {
            var ab: [8]u8 = undefined;
            v.button(e, H.mute, activatorLabel(p, tr, &ab), !tr.mute, t.accent, clip);
            v.node(.{ .mute = tr.id }, H.mute, clip);
            v.button(e, H.solo, "S", tr.solo, t.modulation, clip);
            @import("trackorg_ui.zig").emitSoloHalf(v, e, p, tr, H.solo, clip); // D121
            v.node(.{ .solo = tr.id }, H.solo, clip);
            if (tr.role == .normal) {
                v.button(e, H.arm, "", tr.arm, t.state_record, clip);
                e.rect(.{ .x = H.arm.x + H.arm.w / 2 - 3.5, .y = H.arm.y + H.arm.h / 2 - 3.5, .w = 7, .h = 7 }, if (tr.arm) vw.inkOn(t, t.state_record) else t.text_secondary, 3.5, clip);
                v.node(.{ .arm = tr.id }, H.arm, clip);
            } else if (tr.role == .ret) { // Live: Post / Pre where Arm sits
                const pre = @import("live_ui.zig").retPre(p, tr.id);
                const r = Rect{ .x = H.arm.x - 4, .y = H.arm.y, .w = H.arm.w + 6, .h = H.arm.h };
                v.button(e, r, if (pre) "Pre" else "Post", true, t.accent, clip);
                v.node(.{ .live = .{ .kind = .ret_prepost, .id = tr.id } }, r, clip);
            }
        },
        .main => {},
    }
    if (row.h >= (if (tr.role == .main) @as(f32, 20) else 37) and shown(v, .mixer)) {
        // volume and pan fields (Live: numbers you drag)
        var nb: [24]u8 = undefined;
        const typing = v.num_edit != null;
        if (vw.wg.collapsed(H.gain) and !typing) { // D167: too narrow for the number: a glyph
            vw.wg.drawGlyph(e, t, H.gain, std.math.clamp((tr.gain_db - vw.gain_min) / (vw.gain_max - vw.gain_min), 0, 1), "V", tk.withAlpha(t.modulation, 160), clip);
        } else {
            e.rect(H.gain, tk.withAlpha(t.modulation, 120), t.radius_sm, clip);
            const gs = vw.num_edit.label(v, tr.id, .gain, &nb) orelse dbText(&buf, tr.gain_db, vw.gain_min); // D154 H.52 typing
            const gw = e.measure(.micro, gs);
            e.text(.micro, gs, H.gain.x + (H.gain.w - gw) / 2, H.gain.y + 10.5, t.text_primary, H.gain.intersect(clip));
        }
        v.node(.{ .gain = tr.id }, H.gain, clip);
        if (vw.wg.collapsed(H.pan) and !typing) {
            vw.wg.drawGlyph(e, t, H.pan, (tr.pan + 1) / 2, "P", tk.withAlpha(t.accent, 170), clip);
        } else {
            e.rect(H.pan, t.surface_inset, t.radius_sm, clip);
            const ps = vw.num_edit.label(v, tr.id, .pan, &nb) orelse if (@abs(tr.pan) < 0.005) "C" else std.fmt.bufPrint(&buf, "{d:.0}{s}", .{ @abs(tr.pan) * 50, if (tr.pan < 0) "L" else "R" }) catch "";
            const pw = e.measure(.micro, ps);
            e.text(.micro, ps, H.pan.x + (H.pan.w - pw) / 2, H.pan.y + 10.5, t.text_primary, H.pan.intersect(clip));
        }
        v.node(.{ .pan = tr.id }, H.pan, clip);
    }
    // D155: Width right under Pan (a number field like Pan)
    if (row.h >= 54 and shown(v, .mixer)) vw.emitWidthBox(v, e, H.width, tr.id, tr.width, t.surface_inset, null, t.text_primary, true, clip);
    // sends (one per return), Live's third line
    if (tr.role != .ret and tr.role != .main and row.h >= 54 and shown(v, .sends)) {
        var n: usize = 0;
        for (p.tracks.items) |*rt| n += @intFromBool(rt.role == .ret);
        var k: usize = 0;
        for (p.tracks.items) |*rt| {
            if (rt.role != .ret) continue;
            defer k += 1;
            const r = sendRect(v, row, hw, k, n);
            if (r.w < 8) break;
            var sd_db: ?f32 = null;
            for (tr.sends) |sd| if (sd.target == rt.id) {
                sd_db = sd.gain_db;
            };
            e.rect(r, t.surface_inset, t.radius_sm, clip);
            const st = if (sd_db) |d| dbText(&buf, d, -60) else "-\u{221e}";
            const sw = e.measure(.micro, st);
            e.text(.micro, st, r.x + (r.w - sw) / 2, r.y + 10.5, if (sd_db != null) t.text_primary else t.text_dim, r.intersect(clip));
            v.node(.{ .send = .{ .track = tr.id, .ret = rt.id } }, r, clip);
        }
    }
    // D174: Main's wide meter in the meter column, widened on its row (peak / RMS, hold, over,
    // the gain reduction of its dynamics); every other row keeps the slim strip
    if (tr.role == .main) vw.main_meter.update(v, p);
    if (tr.role == .main) if (vw.main_meter.rect(c.meter, row)) |mr| {
        e.rect(.{ .x = mr.x - 3, .y = row.y, .w = 1, .h = c.strip.h }, t.line_divider, 0, clip);
        vw.main_meter.emit(v, e, mr, tr.id, clip);
        return;
    };
    // meter, far right
    const m: T.Meter = if (i < v.status.meters.len) v.status.meters[i] else .{};
    e.rect(.{ .x = c.meter.x, .y = row.y, .w = 1, .h = c.strip.h }, t.line_divider, 0, clip);
    vw.View.meterPub(e, t, H.meter, m, clip);
    v.node(.{ .track_meter = tr.id }, H.meter, clip);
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
    const db = std.math.clamp(d.db0 + v.valueDelta(d.x0, d.y0, x, y) * 0.5 * k, gain_min, gain_max);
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
