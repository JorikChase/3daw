//! M3 UI (D51, D52): automation lanes for any parameter and the per-track modulator strip.
//!
//! - Every track header has an "A" toggle ("show automated params"). Open, the track grows a
//!   modulator strip and one lane per automated parameter under its main row (hand-laid like
//!   the arrangement, D55). Lane header: parameter name + value text (`ParamInfo`), on/off, ×.
//!   Lane body: click adds a point (snapped), drag moves, Alt-drag bends the segment ending at
//!   the point, double-click deletes — the shaper lanes' gestures.
//! - Cmd-click any parameter control (gain/pan, EQ handle/toggle, shaper depth/phase, plugin grid
//!   row, ZON widget) adds its lane (`add_auto_lane`) and opens the track.
//! - Strip: "+LFO +Rnd +Env +Mac"; cards: name, on, ×, a route handle (drag it onto any control →
//!   `add_route`), and per kind: LFO/random cycle editor + rate chip (the shaper editor), envelope
//!   source picker, macro knob. A live bar shows `Status.mod_values`.
//! - Rings: every control with routes shows the modulation range and the live value from
//!   `Status.param_values` (D36: drawn as-is each frame). Alt-drag on a ringed control sets the
//!   route depth (the selected modulator's route, else the first).
//! Everything edits through core.Commands.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const shaper = @import("shaper_ui.zig");
const prm = @import("params_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const M = core.project;

pub const strip_h: f32 = 66;
pub const lane_h: f32 = 40;
pub const card_w: f32 = 188;

// ------------------------------------------------------------------ rows

pub fn isOpen(v: *const View, track: Id) bool {
    return v.auto_open.contains(track);
}

/// Height under a track's main row (0 when closed).
pub fn extraHeight(v: *const View, tr: *const core.Track) f32 {
    if (!isOpen(v, tr.id)) return 0;
    return strip_h + lane_h * @as(f32, @floatFromInt(tr.auto_lanes.items.len));
}

/// Row tops (content coordinates) for variable-height tracks; `row_top[n]` = content end.
pub fn computeRows(v: *View, p: *const core.Project) void {
    v.row_top.clearRetainingCapacity();
    v.row_h.clearRetainingCapacity();
    const takes = @import("takes_ui.zig"); // D69 take lanes add height too
    const live = @import("live_hdr_ui.zig");
    const docking = live.on(v); // Live layout: Returns + Main docked at the bottom
    if (!docking) {
        v.lh.docking = false;
        v.lh.dock_off.clearRetainingCapacity();
    }
    const tools = vw.rows.computeHeights(v, p); // D192
    if (!docking and !tools and v.auto_open.count() == 0 and v.folded.count() == 0 and v.track_hs.count() == 0 and !takes.anyShown(p)) return; // uniform rows: trackRow's fast path
    var y: f32 = 0;
    v.row_top.ensureTotalCapacity(v.gpa, p.tracks.items.len + 1) catch return;
    v.row_h.ensureTotalCapacity(v.gpa, p.tracks.items.len) catch {
        v.row_top.clearRetainingCapacity();
        return;
    };
    var full: [512]f32 = undefined; // block heights for the dock (tracks past 512 never dock)
    for (p.tracks.items, 0..) |*tr, i| {
        v.row_top.appendAssumeCapacity(y);
        const h = v.trackH(tr.id); // M5: per-track height (drag the bottom edge)
        v.row_h.appendAssumeCapacity(h);
        const block = if (@import("mixer_ui.zig").hidden(v, p, i)) 0 else h + vw.rows.extraHeight(v, i) + extraHeight(v, tr) + takes.extraHeight(tr); // M4: inside a folded group
        if (i < full.len) full[i] = block;
        if (docking and live.isDockRole(tr.role) and i < full.len) continue; // drawn in the dock
        y += block;
    }
    v.row_top.appendAssumeCapacity(y);
    if (docking) live.layoutDock(v, p, full[0..@min(full.len, p.tracks.items.len)]);
}

pub fn toggle(v: *View, p: *const core.Project, track: Id) void {
    if (v.auto_open.remove(track)) {
        computeRows(v, p);
        return;
    }
    v.auto_open.put(v.gpa, track, {}) catch {};
    computeRows(v, p);
}

fn open(v: *View, p: *const core.Project, track: Id) void {
    if (!isOpen(v, track)) toggle(v, p, track);
}

fn stripRect(v: *const View, L: Layout, i: usize) Rect {
    const row = v.trackRow(L, i);
    return .{ .x = L.arr.x, .y = row.y + row.h + vw.rows.extraHeight(v, i), .w = L.arr.w, .h = strip_h };
}

fn laneRow(v: *const View, L: Layout, i: usize, k: usize) Rect {
    const s = stripRect(v, L, i);
    return .{ .x = L.arr.x, .y = s.y + s.h + lane_h * @as(f32, @floatFromInt(k)), .w = L.arr.w, .h = lane_h };
}

fn laneBody(L: Layout, row: Rect) Rect {
    return .{ .x = L.lanes.x, .y = row.y + 4, .w = L.lanes.w, .h = row.h - 8 };
}

pub fn cardRect(v: *const View, L: Layout, i: usize, k: usize) Rect {
    const s = stripRect(v, L, i);
    return .{ .x = L.lanes.x + 6 + @as(f32, @floatFromInt(k)) * (card_w + 6), .y = s.y + 4, .w = card_w, .h = strip_h - 8 };
}

const CardParts = struct { on: Rect, name: Rect, handle: Rect, remove: Rect, graph: Rect, chip: Rect, knob: Rect, meter: Rect };

fn cardParts(c: Rect) CardParts {
    return .{
        .on = .{ .x = c.x + 5, .y = c.y + 5, .w = 12, .h = 12 },
        .name = .{ .x = c.x + 22, .y = c.y + 3, .w = c.w - 70, .h = 16 },
        .handle = .{ .x = c.x + c.w - 42, .y = c.y + 3, .w = 18, .h = 16 },
        .remove = .{ .x = c.x + c.w - 20, .y = c.y + 3, .w = 16, .h = 16 },
        .graph = .{ .x = c.x + 6, .y = c.y + 22, .w = 112, .h = c.h - 28 },
        .chip = .{ .x = c.x + 124, .y = c.y + 24, .w = c.w - 130, .h = 14 },
        .knob = .{ .x = c.x + 124, .y = c.y + 22, .w = 28, .h = 28 },
        .meter = .{ .x = c.x + 1, .y = c.y + c.h - 3, .w = c.w - 2, .h = 2 },
    };
}

/// The cycle editor rect of an LFO / random modulator card (shaper_ui.origin).
pub fn modGraph(v: *const View, L: Layout, p: *const core.Project, id: Id) ?Rect {
    const loc = p.findModulator(id) orelse return null;
    if (!isOpen(v, p.tracks.items[loc.track].id)) return null;
    return cardParts(cardRect(v, L, loc.track, loc.index)).graph;
}

// ------------------------------------------------------------------ labels

pub fn kindLabel(k: M.ModulatorKind) []const u8 {
    return switch (k) {
        .lfo => "LFO",
        .random => "Random",
        .envelope_follower => "Env follow",
        .macro => "Macro",
    };
}

fn modName(m: *const M.Modulator, idx: usize, buf: []u8) []const u8 {
    if (m.name.len > 0) return m.name.slice();
    return std.fmt.bufPrint(buf, "{s} {d}", .{ kindLabel(m.kind), idx + 1 }) catch kindLabel(m.kind);
}

fn modValue(v: *const View, id: Id) ?f32 {
    for (v.status.mod_values) |mv| if (mv.modulator == id) return mv.value;
    return null;
}

// ------------------------------------------------------------------ automation curve

pub const max_pts = 512;

/// The lane's points sorted by tick (pending moves this frame applied).
pub fn lanePoints(v: *const View, tr: *const core.Track, lane: Id, out: *[max_pts]M.AutoPoint) []M.AutoPoint {
    var n: usize = 0;
    for (tr.auto_points.items) |pt| if (pt.lane == lane and n < max_pts) {
        out[n] = pendingPoint(v, pt);
        n += 1;
    };
    const s = out[0..n];
    std.sort.insertion(M.AutoPoint, s, {}, struct {
        fn lt(_: void, a: M.AutoPoint, b: M.AutoPoint) bool {
            return a.tick < b.tick;
        }
    }.lt);
    return s;
}

fn pendingPoint(v: *const View, pt: M.AutoPoint) M.AutoPoint {
    var out = pt;
    for (v.requests.items) |r| if (r == .edit) switch (r.edit.cmd) {
        .move_auto_point => |m| if (m.point == pt.id) {
            out.tick = m.tick;
            out.value = m.value;
        },
        .set_auto_bend => |b| if (b.point == pt.id) {
            out.bend = b.bend;
        },
        else => {},
    };
    return out;
}

/// The engine's segment maths (core.project.auto_takes.segment: bend curve, S, step, hold), so
/// the lane draws what plays.
fn segmentAt(a: M.AutoPoint, b: M.AutoPoint, u: f32) f32 {
    return M.auto_takes.segment(a.value, b.value, u, b.bend, b.shape);
}

/// Automation value at `tick` (before the first / after the last point: that point's value).
pub fn evalLane(pts: []const M.AutoPoint, tick: f64) f32 {
    var hint: usize = 1;
    return evalLaneFrom(pts, tick, &hint);
}

/// Same, scanning from `hint` (monotonic ticks across a lane: O(points + pixels)).
pub fn evalLaneFrom(pts: []const M.AutoPoint, tick: f64, hint: *usize) f32 {
    if (pts.len == 0) return 0;
    if (tick <= @as(f64, @floatFromInt(pts[0].tick))) return pts[0].value;
    const start = std.math.clamp(hint.*, 1, pts.len);
    for (pts[start..], start..) |b, i| {
        const bt: f64 = @floatFromInt(b.tick);
        if (tick <= bt) {
            hint.* = i;
            const a = pts[i - 1];
            const at: f64 = @floatFromInt(a.tick);
            if (bt - at < 1) return b.value;
            const u: f32 = @floatCast((tick - at) / (bt - at));
            return segmentAt(a, b, u);
        }
    }
    return pts[pts.len - 1].value;
}

fn tickAt(v: *const View, L: Layout, x: f32) f64 {
    return @as(f64, x - L.lanes.x + v.scroll_x) / v.ppq * @as(f64, @floatFromInt(core.time.ticks_per_quarter));
}

fn pointRect(v: *const View, L: Layout, body: Rect, pt: M.AutoPoint) Rect {
    const x = v.tickToX(L, pt.tick);
    const y = body.y + (1 - pt.value) * body.h;
    return .{ .x = x - 5, .y = y - 5, .w = 10, .h = 10 };
}

// ------------------------------------------------------------------ drawing

/// Header "A" toggle (every track) and, when open, the strip and the lanes.
pub fn emitTrack(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, i: usize, row: Rect) void {
    const t = &v.tok;
    const H = vw.headerPartsFor(v, L, row, tr.role);
    const is_open = isOpen(v, tr.id);
    const a = autoToggleRect(H);
    const has = tr.auto_lanes.items.len > 0 or tr.modulators.items.len > 0;
    v.button(e, a, "A", is_open, t.modulation, L.headers);
    if (has and !is_open) e.rect(.{ .x = a.x + a.w - 4, .y = a.y + 1, .w = 3, .h = 3 }, t.modulation, 1.5, L.headers);
    v.node(.{ .auto_toggle = tr.id }, a, L.headers);
    if (!is_open) return;
    emitStrip(v, e, L, p, tr, i);
    for (tr.auto_lanes.items, 0..) |*lane, k| {
        const lr = laneRow(v, L, i, k);
        if (lr.y > L.arr.y + L.arr.h or lr.y + lr.h < L.arr.y) continue;
        emitLane(v, e, L, p, tr, lane, lr);
    }
}

pub fn autoToggleRect(H: vw.HeaderParts) Rect {
    if (H.right) return .{ .x = H.strip_end - 18, .y = H.row.y + 4, .w = 15, .h = 14 }; // D117 name strip, right
    return .{ .x = H.mute.x - 36, .y = H.mute.y, .w = 16, .h = 15 };
}

fn emitStrip(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, i: usize) void {
    const t = &v.tok;
    const s = stripRect(v, L, i);
    if (s.y > L.arr.y + L.arr.h or s.y + s.h < L.arr.y) return;
    const hdr = Rect{ .x = L.headers.x, .y = s.y, .w = L.headers.w - 1, .h = s.h };
    e.rect(hdr, tk.mix(t.surface_raised, t.surface_panel, 0.5), 0, L.headers);
    e.rect(.{ .x = L.headers.x, .y = s.y, .w = 4, .h = s.h }, tk.withAlpha(tk.fromRgb24(tr.color), 120), 0, L.headers);
    e.text(.micro, "MODULATORS", L.headers.x + 12, s.y + 14, t.text_dim, L.headers);
    const kinds = [_]M.ModulatorKind{ .lfo, .random, .envelope_follower, .macro };
    const labels = [_][]const u8{ "+LFO", "+Rnd", "+Env", "+Mac" };
    for (kinds, labels, 0..) |kd, lab, k| {
        const r = addModRect(s, k);
        v.button(e, r, lab, false, t.modulation, L.headers);
        v.node(.{ .add_mod = .{ .track = tr.id, .kind = kd } }, r, L.headers);
    }
    { // D31: + Lane (any parameter), Draw tool, follow clips, clip gain lines (autoedit_ui)
        const ae = @import("autoedit_ui.zig");
        ae.emitStripRow(v, e, L, tr, s);
    }
    const body = Rect{ .x = L.lanes.x, .y = s.y, .w = L.lanes.w, .h = s.h };
    e.rect(body, tk.mix(t.surface_inset, t.surface_panel, 0.5), 0, L.lanes);
    e.rect(.{ .x = L.arr.x, .y = s.y + s.h - 1 / v.scale, .w = L.arr.w, .h = 1 / v.scale }, t.line_divider, 0, L.arr);
    var nb: [48]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (tr.modulators.items, 0..) |*m, k| {
        const c = cardRect(v, L, i, k);
        if (c.x > L.lanes.x + L.lanes.w) break;
        const C = cardParts(c);
        const sel = v.sel_mod != null and v.sel_mod.? == m.id;
        if (t.look.skinned()) { // instrument looks: a framed module in the modulation colour
            const sk = @import("skin.zig");
            sk.frame(e, t, c, .chip, .{ .color = if (sel) t.modulation else tk.withAlpha(t.modulation, 120) }, L.lanes);
        } else e.rect(c, if (sel) t.surface_hover else t.surface_raised, t.radius_md, L.lanes);
        if (sel) e.rect(.{ .x = c.x, .y = c.y, .w = 2, .h = c.h }, t.modulation, 1, L.lanes);
        v.node(.{ .mod_card = m.id }, c, L.lanes);
        e.rect(C.on, t.surface_inset, 6, L.lanes);
        e.rect(C.on.inset(3), if (m.on) t.modulation else t.text_dim, 3, L.lanes);
        v.node(.{ .mod_on = m.id }, C.on, L.lanes);
        e.text(.xs_medium, modName(m, k, &nb), C.name.x, C.name.y + 12, if (m.on) t.text_primary else t.text_dim, C.name.intersect(L.lanes));
        // route handle: drag onto a control
        const dragging = v.drag == .mod_route and v.drag.mod_route.modulator == m.id;
        e.rect(C.handle, if (dragging) t.modulation else tk.withAlpha(t.modulation, 60), t.radius_sm, L.lanes);
        e.rect(.{ .x = C.handle.x + 6, .y = C.handle.y + 5, .w = 6, .h = 6 }, if (dragging) tk.rgba(0, 0, 0, 255) else t.modulation, 3, L.lanes);
        v.node(.{ .mod_handle = m.id }, C.handle, L.lanes);
        v.button(e, C.remove, "x", false, t.accent, L.lanes);
        v.node(.{ .mod_remove = m.id }, C.remove, L.lanes);
        const color = if (m.on) t.modulation else t.text_dim;
        switch (m.kind) {
            .lfo, .random => {
                e.rect(C.graph, t.surface_inset, t.radius_sm, L.lanes);
                shaper.emitModCurve(v, e, L, p, m.id, C.graph, L.lanes, color);
                const sh = shaper.pendingShape(v, m.id, m.shape);
                v.button(e, C.chip, shaper.rate_label[@intFromEnum(sh.rate)], false, t.modulation, L.lanes);
                v.node(.{ .shape_chip_rate = m.id }, C.chip, L.lanes);
                if (m.kind == .random) e.text(.micro, std.fmt.bufPrint(&vb, "smooth {d:.0} ms", .{m.smooth_ms}) catch "", C.chip.x, C.chip.y + 26, t.text_dim, c);
            },
            .envelope_follower => {
                e.text(.micro, "Source", C.graph.x, C.graph.y + 10, t.text_dim, c);
                const src = if (m.source == M.none) "This track" else if (p.trackIndex(m.source)) |si| p.tracks.items[si].name.slice() else "?";
                const sr = Rect{ .x = C.graph.x, .y = C.graph.y + 16, .w = c.w - 12, .h = 16 };
                v.button(e, sr, src, false, t.modulation, L.lanes);
                v.node(.{ .mod_source = m.id }, sr, L.lanes);
            },
            .macro => {
                const val = pendingMacro(v, m.id, m.value);
                const bar = Rect{ .x = C.graph.x, .y = C.graph.y + 8, .w = c.w - 12, .h = 14 };
                e.rect(bar, t.surface_inset, t.radius_sm, L.lanes);
                e.rect(.{ .x = bar.x, .y = bar.y, .w = bar.w * val, .h = bar.h }, tk.withAlpha(t.modulation, 150), t.radius_sm, L.lanes);
                e.text(.micro, std.fmt.bufPrint(&vb, "{d:.0}%", .{val * 100}) catch "", bar.x + 4, bar.y + 10.5, t.text_primary, bar);
                v.node(.{ .mod_macro = m.id }, bar, L.lanes);
            },
        }
        if (modValue(v, m.id)) |mv| e.rect(.{ .x = C.meter.x, .y = C.meter.y, .w = C.meter.w * std.math.clamp(mv, 0, 1), .h = C.meter.h }, color, 1, L.lanes);
    }
}

fn addModRect(s: Rect, k: usize) Rect {
    return .{ .x = s.x + 12 + @as(f32, @floatFromInt(k)) * 48, .y = s.y + 24, .w = 44, .h = 18 };
}

fn pendingMacro(v: *const View, id: Id, model: f32) f32 {
    var out = model;
    for (v.requests.items) |r| if (r == .edit and r.edit.cmd == .set_macro_value and r.edit.cmd.set_macro_value.modulator == id) {
        out = r.edit.cmd.set_macro_value.value;
    };
    return out;
}

fn laneHeaderParts(lr: Rect, hw: f32) struct { name: Rect, on: Rect, remove: Rect, value: Rect } {
    return .{
        .on = .{ .x = lr.x + 12, .y = lr.y + 6, .w = 12, .h = 12 },
        .name = .{ .x = lr.x + 30, .y = lr.y + 4, .w = hw - 88, .h = 16 },
        .remove = .{ .x = lr.x + hw - 34, .y = lr.y + 4, .w = 16, .h = 16 },
        .value = .{ .x = lr.x + 30, .y = lr.y + 21, .w = hw - 70, .h = 14 },
    };
}

fn emitLane(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, lane: *const M.AutoLane, lr: Rect) void {
    const t = &v.tok;
    const hp = laneHeaderParts(lr, L.headers.w);
    var nb: [64]u8 = undefined;
    var vb: [32]u8 = undefined;
    const sel = v.sel_lane != null and v.sel_lane.? == lane.id;
    e.rect(.{ .x = L.headers.x, .y = lr.y, .w = L.headers.w - 1, .h = lr.h - 1 / v.scale }, if (sel) t.surface_hover else t.surface_raised, 0, L.headers);
    e.rect(.{ .x = L.headers.x, .y = lr.y, .w = 4, .h = lr.h }, tk.withAlpha(tk.fromRgb24(tr.color), 80), 0, L.headers);
    e.rect(hp.on, t.surface_inset, 6, L.headers);
    e.rect(hp.on.inset(3), if (lane.on) t.accent else t.text_dim, 3, L.headers);
    v.node(.{ .auto_lane_on = lane.id }, hp.on, L.headers);
    e.text(.xs_medium, prm.name(v, p, lane.addr, &nb), hp.name.x, hp.name.y + 12, if (lane.on) t.text_primary else t.text_dim, hp.name.intersect(L.headers));
    const cur = if (prm.live(v, lane.addr)) |lv| lv.value else prm.current(v, p, lane.addr) orelse 0;
    e.text(.micro, prm.format(v, p, lane.addr, cur, &vb), hp.value.x, hp.value.y + 10, t.text_secondary, hp.value.intersect(L.headers));
    v.button(e, hp.remove, "x", false, t.accent, L.headers);
    v.node(.{ .auto_lane_remove = lane.id }, hp.remove, L.headers);
    @import("autoedit_ui.zig").emitShapeChip(v, e, L, p, tr, lane, lr);
    // body
    const lane_bg = Rect{ .x = L.lanes.x, .y = lr.y, .w = L.lanes.w, .h = lr.h };
    e.rect(lane_bg, tk.mix(t.surface_inset, t.bg_app, 0.5), 0, L.lanes);
    e.rect(.{ .x = L.arr.x, .y = lr.y + lr.h - 1 / v.scale, .w = L.arr.w, .h = 1 / v.scale }, t.line_divider, 0, L.arr);
    const body = laneBody(L, lr);
    const clip = body.intersect(L.lanes);
    v.node(.{ .auto_lane = lane.id }, clip, L.lanes);
    // D192: where a block of the parameter's row plays instead of the points
    for (tr.blocks.items) |*b| if (b.lane == lane.id and b.on) {
        const bx = v.tickToX(L, b.start);
        e.rect(.{ .x = bx, .y = lr.y + 1, .w = @max(1, v.tickToX(L, b.end()) - bx), .h = lr.h - 3 }, tk.withAlpha(t.modulation, 45), t.radius_sm, L.lanes);
    };
    var buf: [max_pts]M.AutoPoint = undefined;
    const pts = lanePoints(v, tr, lane.id, &buf);
    const color = if (lane.on) t.accent else t.text_dim;
    if (pts.len == 0) { // no points: the parameter's current value, dim
        const base = prm.current(v, p, lane.addr) orelse 0.5;
        e.rect(.{ .x = clip.x, .y = body.y + (1 - base) * body.h - 0.75, .w = clip.w, .h = 1.5 }, tk.withAlpha(color, 110), 0, clip);
        return;
    }
    if (clip.w <= 0 or clip.h <= 0) return;
    var x = clip.x;
    var prev: f32 = -1;
    const bottom = body.y + body.h;
    var hint: usize = 1;
    while (x < clip.x + clip.w) : (x += 1) {
        const val = evalLaneFrom(pts, tickAt(v, L, x), &hint);
        const y = body.y + (1 - std.math.clamp(val, 0, 1)) * body.h;
        e.rect(.{ .x = x, .y = y, .w = 1, .h = bottom - y }, tk.withAlpha(color, 30), 0, clip);
        const py = if (prev < 0) y else prev;
        e.rect(.{ .x = x - 0.5, .y = @min(py, y) - 0.75, .w = 1.5, .h = @abs(py - y) + 1.5 }, color, 0, clip);
        prev = y;
    }
    for (pts) |pt| {
        const hr = pointRect(v, L, body, pt);
        if (hr.x > clip.x + clip.w or hr.x + hr.w < clip.x) continue;
        const psel = (v.sel_auto_point != null and v.sel_auto_point.? == pt.id) or v.ae.sel.contains(pt.id);
        if (psel) e.rect(hr.inset(-2), t.focus_ring, 7, L.lanes);
        e.rect(hr.inset(1), color, 4, L.lanes);
        v.node(.{ .auto_point = pt.id }, hr, L.lanes);
    }
    @import("autoedit_ui.zig").emitSelection(v, e, L, tr, lane, body);
}

/// Modulation rings on every visible control with routes (after the panels, before overlays),
/// plus the route-drag ghost.
pub fn emitRings(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    var rbuf: [16]M.Route = undefined;
    const n_nodes = v.nodes.items.len;
    for (v.nodes.items[0..n_nodes]) |nd| {
        const addr = prm.ofTarget(v, p, nd.target) orelse continue;
        const routes = prm.routesTo(p, addr, &rbuf);
        const lv = prm.live(v, addr);
        if (routes.len == 0 and lv == null) continue;
        const r = nd.rect;
        const base = if (lv) |x| x.base else prm.current(v, p, addr) orelse 0.5;
        var lo: f32 = 0;
        var hi: f32 = 0;
        for (routes) |rt| {
            const a = if (rt.bipolar) -@abs(rt.depth) else @min(0, rt.depth);
            const b = if (rt.bipolar) @abs(rt.depth) else @max(0, rt.depth);
            lo += a;
            hi += b;
        }
        const bar = Rect{ .x = r.x, .y = r.y + r.h - 3, .w = r.w, .h = 3 };
        const ua = std.math.clamp(base + lo, 0, 1);
        const ub = std.math.clamp(base + hi, 0, 1);
        e.rect(.{ .x = bar.x + bar.w * ua, .y = bar.y, .w = @max(1, bar.w * (ub - ua)), .h = bar.h }, tk.withAlpha(t.modulation, 90), 1, nd.clip);
        const val = if (lv) |x| x.value else base;
        e.rect(.{ .x = bar.x + bar.w * std.math.clamp(val, 0, 1) - 1, .y = bar.y - 1, .w = 2, .h = bar.h + 2 }, t.modulation, 1, nd.clip);
    }
    switch (v.drag) {
        .mod_route => |d| {
            const ht = v.hitTest(v.pointer[0], v.pointer[1]);
            if (prm.ofTarget(v, p, ht) != null) if (v.findNode(ht)) |nd| {
                const r = nd.rect.inset(-2);
                e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1.5 }, t.modulation, 0, full);
                e.rect(.{ .x = r.x, .y = r.y + r.h - 1.5, .w = r.w, .h = 1.5 }, t.modulation, 0, full);
                e.rect(.{ .x = r.x, .y = r.y, .w = 1.5, .h = r.h }, t.modulation, 0, full);
                e.rect(.{ .x = r.x + r.w - 1.5, .y = r.y, .w = 1.5, .h = r.h }, t.modulation, 0, full);
            };
            // ghost: a dot at the pointer and a straight dotted trail from the handle
            const a = d.from;
            const b = v.pointer;
            const steps: usize = @intFromFloat(@min(200, @max(2, @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1])) / 6)));
            for (0..steps) |k| {
                const u = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(steps));
                e.rect(.{ .x = a[0] + (b[0] - a[0]) * u - 1, .y = a[1] + (b[1] - a[1]) * u - 1, .w = 2, .h = 2 }, t.modulation, 1, full);
            }
            e.rect(.{ .x = b[0] - 5, .y = b[1] - 5, .w = 10, .h = 10 }, t.modulation, 5, full);
        },
        else => {},
    }
}

// ------------------------------------------------------------------ input

/// Before the normal handlers: Cmd-click on a parameter control adds its lane; Alt-drag on a
/// routed control sets the route depth. True when consumed.
pub fn intercept(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods) bool {
    _ = .{ L, x };
    if (!mods.cmd and !mods.alt) return false;
    const addr = prm.ofTarget(v, p, target) orelse return false;
    if (mods.cmd) {
        const track = prm.trackOf(p, addr) orelse return false;
        if (mods.alt) { // D192: a tool row for it
            vw.rows.autos.addRow(v, p, addr);
            return true;
        }
        if (prm.laneFor(p, addr) == null) v.edit(.{ .add_auto_lane = .{ .track = track, .addr = addr } }, 0);
        open(v, p, track);
        return true;
    }
    var rbuf: [16]M.Route = undefined;
    const routes = prm.routesTo(p, addr, &rbuf);
    if (routes.len == 0) return false;
    var r = routes[0];
    if (v.sel_mod) |sm| for (routes) |rt| if (rt.modulator == sm) {
        r = rt;
    };
    v.drag = .{ .route_depth = .{ .route = r.id, .y0 = y, .d0 = r.depth, .bipolar = r.bipolar } };
    return true;
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) void {
    switch (target) {
        .auto_toggle => |id| toggle(v, p, id),
        .auto_record => v.req(.{ .automation_record = .{ .on = !v.status.auto_record } }),
        .add_mod => |a| v.edit(.{ .add_modulator = .{ .track = a.track, .kind = a.kind } }, 0),
        .mod_card => |id| v.sel_mod = id,
        .mod_on => |id| if (p.findModulator(id)) |loc| {
            v.edit(.{ .set_modulator_on = .{ .modulator = id, .on = !p.tracks.items[loc.track].modulators.items[loc.index].on } }, 0);
        },
        .mod_remove => |id| {
            v.edit(.{ .remove_modulator = .{ .modulator = id } }, 0);
            if (v.sel_mod != null and v.sel_mod.? == id) v.sel_mod = null;
        },
        .mod_handle => |id| {
            v.sel_mod = id;
            v.drag = .{ .mod_route = .{ .modulator = id, .from = .{ x, y } } };
        },
        .mod_source => |id| if (p.findModulator(id)) |loc| { // cycle: this track → every other track
            const m = p.tracks.items[loc.track].modulators.items[loc.index];
            const own = p.tracks.items[loc.track].id;
            var next: Id = M.none;
            var take = m.source == M.none;
            for (p.tracks.items) |tr| {
                if (tr.id == own) continue;
                if (take) {
                    next = tr.id;
                    break;
                }
                if (tr.id == m.source) take = true;
            }
            v.edit(.{ .set_modulator_source = .{ .modulator = id, .source = next, .smooth_ms = m.smooth_ms } }, 0);
        },
        .mod_macro => |id| if (p.findModulator(id)) |loc| {
            const r = (v.findNode(target) orelse return).rect;
            const val = p.tracks.items[loc.track].modulators.items[loc.index].value; // D193: a press never changes a value
            v.drag = .{ .macro = .{ .modulator = id, .x0 = x, .v0 = val, .w = r.w } };
        },
        .auto_lane_on => |id| if (p.findAutoLane(id)) |loc| {
            v.edit(.{ .set_auto_lane_on = .{ .lane = id, .on = !p.tracks.items[loc.track].auto_lanes.items[loc.index].on } }, 0);
        },
        .auto_lane_remove => |id| {
            v.edit(.{ .remove_auto_lane = .{ .lane = id } }, 0);
            if (v.sel_lane != null and v.sel_lane.? == id) v.sel_lane = null;
        },
        .auto_lane => |id| {
            v.sel_lane = id;
            const body = (v.findNode(target) orelse return).rect;
            const ln = laneRect(v, L, p, id) orelse body;
            const tick = @max(0, v.snap(v.xToTick(L, x), mods));
            const val = std.math.clamp(1 - (y - ln.y) / ln.h, 0, 1);
            v.edit(.{ .add_auto_point = .{ .lane = id, .tick = tick, .value = val } }, 0);
        },
        .auto_point => |id| if (p.findAutoPoint(id)) |loc| {
            const pt = pendingPoint(v, p.tracks.items[loc.track].auto_points.items[loc.index]);
            v.sel_lane = pt.lane;
            v.sel_auto_point = id;
            if (clicks >= 2) {
                v.edit(.{ .remove_auto_point = .{ .point = id } }, 0);
                v.sel_auto_point = null;
                return;
            }
            const body = laneRect(v, L, p, pt.lane) orelse return;
            v.drag = .{ .auto_point = .{ .point = id, .body = body, .tick0 = pt.tick, .v0 = pt.value, .b0 = pt.bend, .x0 = x, .y0 = y, .bend = mods.alt } };
        },
        else => {},
    }
}

/// Body rect of a lane (by id) in the current layout (autoedit_ui).
pub fn laneBodyOf(v: *const View, L: Layout, p: *const core.Project, lane: Id) ?Rect {
    return laneRect(v, L, p, lane);
}

/// Body rect of a lane (by id) in the current layout.
fn laneRect(v: *const View, L: Layout, p: *const core.Project, lane: Id) ?Rect {
    const loc = p.findAutoLane(lane) orelse return null;
    return laneBody(L, laneRow(v, L, loc.track, loc.index));
}

pub fn pointerDrag(v: *View, L: Layout, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag) {
        .auto_point => |d| {
            if (d.bend) {
                const b = std.math.clamp(d.b0 + (d.y0 - y) / 60, -1, 1);
                v.edit(.{ .set_auto_bend = .{ .point = d.point, .bend = b } }, v.dragKey(22, d.point));
                return;
            }
            const dt = v.dxToTicks(x - d.x0);
            const tick = @max(0, v.snap(d.tick0 + dt, mods));
            const val = std.math.clamp(if (mods.shift) d.v0 + (d.y0 - y) / d.body.h * 0.1 else d.v0 + (d.y0 - y) / d.body.h, 0, 1);
            v.edit(.{ .move_auto_point = .{ .point = d.point, .tick = tick, .value = val } }, v.dragKey(23, d.point));
        },
        .route_depth => |d| {
            const k: f32 = if (mods.shift) 0.1 else 1;
            const depth = std.math.clamp(d.d0 + (d.y0 - y) / 120 * k, -1, 1);
            v.edit(.{ .set_route = .{ .route = d.route, .depth = depth, .bipolar = d.bipolar } }, v.dragKey(24, d.route));
        },
        .macro => |d| {
            const k: f32 = if (mods.shift) 0.1 else 1;
            const val = std.math.clamp(d.v0 + (x - d.x0) / d.w * k, 0, 1);
            v.edit(.{ .set_macro_value = .{ .modulator = d.modulator, .value = val } }, v.dragKey(21, d.modulator));
        },
        else => {},
    }
    _ = L;
}

/// Route drag released over a parameter control → `add_route` (once per modulator + param).
pub fn pointerUp(v: *View, p: *const core.Project, x: f32, y: f32) void {
    switch (v.drag) {
        .mod_route => |d| {
            const addr = prm.ofTarget(v, p, v.hitTest(x, y)) orelse return;
            var rbuf: [16]M.Route = undefined;
            for (prm.routesTo(p, addr, &rbuf)) |r| if (r.modulator == d.modulator) return;
            v.edit(.{ .add_route = .{ .modulator = d.modulator, .addr = addr } }, 0);
        },
        else => {},
    }
}

/// Delete key: selected automation point.
pub fn deleteSelected(v: *View, p: *const core.Project) bool {
    const id = v.sel_auto_point orelse return false;
    if (p.findAutoPoint(id) == null) return false;
    v.edit(.{ .remove_auto_point = .{ .point = id } }, 0);
    v.sel_auto_point = null;
    return true;
}

// ------------------------------------------------------------------ tree

pub fn writeTrackTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project, tr: *const core.Track, ti: usize, tid: []const u8) !void {
    var idb: [160]u8 = undefined;
    var pidb: [160]u8 = undefined;
    var b1: [256]u8 = undefined;
    var nb: [64]u8 = undefined;
    const F = std.fmt.bufPrint;
    const put = View.put;
    const is_open = isOpen(v, tr.id);
    const row = v.trackRow(L, ti);
    const rv = View.vis(row, @import("live_hdr_ui.zig").headerClip(v, L, ti));
    try put(w, first, filter, .{ .id = try F(&idb, "{s}.header.automation", .{tid}), .parent = try F(&pidb, "{s}.header", .{tid}), .role = "toggle", .name = "Show automation", .rect = autoToggleRect(vw.headerPartsFor(v, L, row, p.tracks.items[ti].role)), .visible = rv and @import("live_hdr_ui.zig").fullVis(autoToggleRect(vw.headerPartsFor(v, L, row, p.tracks.items[ti].role)), @import("live_hdr_ui.zig").headerClip(v, L, ti)), .extra = try F(&b1, ",\"checked\":{}", .{is_open}), .actions = "[\"click\"]" });
    // "+LFO / +Rnd / +Env / +Mac" (UX audit F8: Tab reached them, MCP could not)
    {
        const kinds = [_]M.ModulatorKind{ .lfo, .random, .envelope_follower, .macro };
        const names = [_][]const u8{ "Add LFO", "Add random", "Add envelope follower", "Add macro" };
        const s = if (is_open) stripRect(v, L, ti) else Rect{};
        for (kinds, names, 0..) |kd, nm, k| {
            const r = if (is_open) addModRect(s, k) else Rect{};
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.add_mod.{s}", .{ tid, @tagName(kd) }), .parent = tid, .role = "button", .name = nm, .rect = r, .visible = is_open and View.vis(r, L.headers), .actions = "[\"click\"]" });
        }
    }
    // modulators (always listed; bounds only when the strip is open)
    for (tr.modulators.items, 0..) |*m, k| {
        const c = if (is_open) cardRect(v, L, ti, k) else Rect{};
        const mid = try F(&pidb, "{s}.mod.{d}", .{ tid, m.id });
        var vw2: std.Io.Writer = .fixed(&b1);
        try vw2.print("{{\"kind\":\"{s}\",\"value\":{d:.4},\"rate\":\"{s}\",\"smooth_ms\":{d:.1},\"source\":", .{ @tagName(m.kind), m.value, @tagName(m.shape.rate), m.smooth_ms });
        if (m.source == M.none) try vw2.writeAll("null") else try vw2.print("\"arrangement.track.{d}\"", .{m.source});
        if (modValue(v, m.id)) |mv| try vw2.print(",\"live\":{d:.4}", .{mv});
        try vw2.writeAll("}");
        try put(w, first, filter, .{ .id = mid, .parent = tid, .role = "modulator", .name = modName(m, k, &nb), .rect = c, .visible = is_open and View.vis(c, L.lanes), .extra = if (m.on) ",\"checked\":true" else ",\"checked\":false", .value = vw2.buffered(), .actions = "[\"click\"]" });
        const C = cardParts(c);
        try put(w, first, filter, .{ .id = try F(&idb, "{s}.handle", .{mid}), .parent = mid, .role = "handle", .name = "Route", .rect = C.handle, .visible = is_open and View.vis(C.handle, L.lanes), .actions = "[\"drag\"]" });
        try put(w, first, filter, .{ .id = try F(&idb, "{s}.on", .{mid}), .parent = mid, .role = "toggle", .name = "On", .rect = C.on, .visible = is_open and View.vis(C.on, L.lanes), .extra = if (m.on) ",\"checked\":true" else ",\"checked\":false", .actions = "[\"click\"]" });
        try put(w, first, filter, .{ .id = try F(&idb, "{s}.remove", .{mid}), .parent = mid, .role = "button", .name = "Remove modulator", .rect = C.remove, .visible = is_open and View.vis(C.remove, L.lanes), .actions = "[\"click\"]" });
        if (m.kind == .lfo or m.kind == .random) try put(w, first, filter, .{ .id = try F(&idb, "{s}.rate", .{mid}), .parent = mid, .role = "button", .name = "Rate", .rect = C.chip, .visible = is_open and View.vis(C.chip, L.lanes), .value = try F(&b1, "{{\"current\":\"{s}\"}}", .{@tagName(m.shape.rate)}), .actions = "[\"click\",\"shift_click\"]" });
        if (m.kind == .envelope_follower) {
            const sr = Rect{ .x = C.graph.x, .y = C.graph.y + 16, .w = c.w - 12, .h = 16 };
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.source", .{mid}), .parent = mid, .role = "button", .name = "Source", .rect = sr, .visible = is_open and View.vis(sr, L.lanes), .actions = "[\"click\"]" });
        }
        if (m.kind == .macro) try put(w, first, filter, .{ .id = try F(&idb, "{s}.value", .{mid}), .parent = mid, .role = "slider", .name = "Macro", .rect = .{ .x = C.graph.x, .y = C.graph.y + 8, .w = c.w - 12, .h = 14 }, .visible = is_open, .value = try F(&b1, "{{\"current\":{d:.4},\"min\":0,\"max\":1}}", .{m.value}), .actions = "[\"click\",\"drag\"]" });
        // routes of this modulator (bounds: the control they modulate, when drawn)
        for (tr.routes.items) |r| if (r.modulator == m.id) {
            var rb: [64]u8 = undefined;
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.route.{d}", .{ mid, r.id }), .parent = mid, .role = "route", .name = prm.name(v, p, r.addr, &rb), .rect = .{}, .visible = false, .value = try F(&nb, "{{\"owner\":{d},\"param\":{d},\"depth\":{d:.3},\"bipolar\":{}}}", .{ r.addr.owner, r.addr.param, r.depth, r.bipolar }), .actions = "[\"drag\"]" });
        };
    }
    for (tr.auto_lanes.items, 0..) |*lane, k| {
        const lr = if (is_open) laneRow(v, L, ti, k) else Rect{};
        const body = if (is_open) laneBody(L, lr) else Rect{};
        const lid = try F(&pidb, "{s}.auto.{d}", .{ tid, lane.id });
        var buf: [max_pts]M.AutoPoint = undefined;
        const pts = lanePoints(v, tr, lane.id, &buf);
        var pw: std.Io.Writer.Allocating = .init(v.gpa);
        defer pw.deinit();
        try pw.writer.print("{{\"owner\":{d},\"param\":{d},\"points\":[", .{ lane.addr.owner, lane.addr.param });
        for (pts, 0..) |pt, i| try pw.writer.print("{s}[{d},{d:.4},{d:.2}]", .{ if (i == 0) "" else ",", pt.tick, pt.value, pt.bend });
        try pw.writer.writeAll("]}");
        try put(w, first, filter, .{ .id = lid, .parent = tid, .role = "lane", .name = prm.name(v, p, lane.addr, &nb), .rect = body, .visible = is_open and View.vis(body, L.lanes), .extra = try F(&b1, ",\"checked\":{},\"automation\":true", .{lane.on}), .value = pw.written(), .actions = "[\"click\",\"double_click\"]" });
        {
            const hp = laneHeaderParts(lr, L.headers.w);
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.on", .{lid}), .parent = lid, .role = "toggle", .name = "Lane on", .rect = if (is_open) hp.on else Rect{}, .visible = is_open and View.vis(hp.on, L.headers), .extra = try F(&b1, ",\"checked\":{}", .{lane.on}), .actions = "[\"click\"]" });
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.remove", .{lid}), .parent = lid, .role = "button", .name = "Remove lane", .rect = if (is_open) hp.remove else Rect{}, .visible = is_open and View.vis(hp.remove, L.headers), .actions = "[\"click\"]" });
        }
        for (pts) |pt| {
            const hr = if (is_open) pointRect(v, L, body, pt) else Rect{};
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.point.{d}", .{ lid, pt.id }), .parent = lid, .role = "handle", .name = "Point", .rect = hr, .visible = is_open and View.vis(hr, L.lanes), .value = try F(&b1, "{{\"tick\":{d},\"value\":{d:.4},\"bend\":{d:.2}}}", .{ pt.tick, pt.value, pt.bend }), .actions = "[\"drag\",\"double_click\"]" });
        }
    }
}
