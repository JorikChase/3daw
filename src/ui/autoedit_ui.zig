//! Automation editing on top of the M3 lanes (automation_ui.zig), D31: lanes for any parameter
//! from a picker, Edit and Draw tools, point selection (Shift-click, rubber band), move a
//! selection, stretch it by its edge handles, copy/paste, delete, segment shapes, and "follow
//! clips" (a clip moved on its track takes its automation along; Live's unlocked envelopes).
//!
//! Strip row 2 (under the modulator buttons): `+ Lane` (picker: Gain, Pan, every device's
//! parameters, plugin parameters), `Draw` (B), `Follow` (follow clips), `Gain` (clip gain lines,
//! A54 clip envelopes). Lane header: the shape chip cycles the shape of the selected points (or
//! the lane's last point): curve → S → step → hold (S key too).
//! Edit tool: click empty lane = point; drag empty lane = select points in the box; drag a
//! selected point = move the selection; Alt-drag = bend (tension). Draw tool: drag = pencil
//! (points every 8 pt, replacing the range). ⌘C / ⌘V copy and paste at the playhead on the
//! selected lane. Everything is a core command (batch, one undo step).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const auto = @import("automation_ui.zig");
const prm = @import("params_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const M = core.project;
const AT = M.auto_takes;

pub const Tool = enum { edit, draw };

pub const ClipPt = struct { dt: Tick, value: f32, bend: f32, shape: AT.AutoShape };

pub const State = struct {
    tool: Tool = .edit,
    sel: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// Copied points, relative to the first one's tick.
    clip: std.ArrayList(ClipPt) = .empty,
    /// Live's envelopes are unlocked by default: they move with their clips.
    follow: bool = true,
    /// Parameter picker open for this track.
    picker: ?Id = null,
    picker_x: f32 = 0,
    picker_y: f32 = 0,
    picker_scroll: f32 = 0,
    /// What the choice gets: a lane in the "A" view, D192 a tool row, or the handle on the audio.
    picker_for: PickFor = .lane,
    /// Draw stroke / group move scratch (per drag).
    stroke: std.ArrayList(AT.NewAutoPoint) = .empty,
    group: std.ArrayList(AT.AutoEdit) = .empty,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.sel.deinit(gpa);
        s.clip.deinit(gpa);
        s.stroke.deinit(gpa);
        s.group.deinit(gpa);
    }
};

// ------------------------------------------------------------------ parameter picker

pub const PickFor = enum { lane, row, grip };

pub fn openFor(v: *View, what: PickFor, track: Id, x: f32, y: f32) void {
    v.ae.picker = track;
    v.ae.picker_for = what;
    v.ae.picker_scroll = 0;
    v.ae.picker_x = x;
    v.ae.picker_y = y;
}

pub const Pick = struct { addr: M.ParamAddr, label: [48]u8 = undefined, len: u8 = 0, header: bool = false };

pub fn put(out: []Pick, n: *usize, addr: M.ParamAddr, label: []const u8, header: bool) void {
    if (n.* == out.len) return;
    var p = Pick{ .addr = addr, .header = header };
    p.len = @intCast(@min(label.len, p.label.len));
    @memcpy(p.label[0..p.len], label[0..p.len]);
    out[n.*] = p;
    n.* += 1;
}

/// Every automatable parameter of track `track`: Gain, Pan, then each device's parameters.
pub fn params(v: *const View, p: *const core.Project, track: Id, out: []Pick) []Pick {
    var n: usize = 0;
    const ti = p.trackIndex(track) orelse return out[0..0];
    const tr = &p.tracks.items[ti];
    put(out, &n, .{ .owner = track, .param = 0 }, "Mixer", true);
    put(out, &n, .{ .owner = track, .param = M.params.track_gain }, "Volume", false);
    put(out, &n, .{ .owner = track, .param = M.params.track_pan }, "Pan", false);
    put(out, &n, .{ .owner = track, .param = M.params.track_width }, "Width", false); // D155
    for (tr.devices.items) |*d| {
        var nb: [48]u8 = undefined;
        put(out, &n, .{ .owner = d.id, .param = 0 }, @import("devices_ui.zig").deviceName(d), true);
        switch (d.kind) {
            .eq => for (0..M.eq_bands) |b| {
                if (!d.eq[b].on) continue;
                for ([_]u32{ M.params.eq_freq, M.params.eq_gain, M.params.eq_q }) |f| {
                    const addr: M.ParamAddr = .{ .owner = d.id, .param = M.params.eq(@intCast(b), f) };
                    var eb: [96]u8 = undefined;
                    put(out, &n, addr, vw.rows.autos.name(v, p, addr, &eb), false); // with its band number
                }
            },
            .shaper => for ([_]u32{ M.params.shaper_depth, M.params.shaper_phase }) |f| {
                const addr: M.ParamAddr = .{ .owner = d.id, .param = f };
                put(out, &n, addr, prm.name(v, p, addr, &nb), false);
            },
            .plugin => if (v.plugin_params) |pp| {
                const cnt = @min(pp.count(pp.ctx, d.id), 64);
                var k: u32 = 0;
                while (k < cnt) : (k += 1) if (pp.get(pp.ctx, d.id, k)) |q| {
                    put(out, &n, .{ .owner = d.id, .param = q.id }, q.name, false);
                };
            },
            else => if (M.fxKind(d.kind)) |fk| {
                var sb: [96]u8 = undefined;
                // the station has hundreds: the ones its sound uses now (any other: ⌘-click its knob)
                if (fk == .station) {
                    for (core.station.specs, 0..) |sp, k| {
                        if (sp.automatable and core.station.inUse(&d.fx, k)) put(out, &n, .{ .owner = d.id, .param = @intCast(k) }, core.station.label(&d.fx, k, &sb), false);
                    }
                } else for (core.fx.specs(fk), 0..) |sp, k| if (!sp.hidden) put(out, &n, .{ .owner = d.id, .param = @intCast(k) }, sp.name, false);
            },
        }
    }
    // a device with nothing to offer needs no heading
    var m: usize = 0;
    for (0..n) |i| if (!out[i].header or (i + 1 < n and !out[i + 1].header)) {
        out[m] = out[i];
        m += 1;
    };
    return out[0..m];
}

pub const row_h: f32 = 18;
pub const picker_w: f32 = 220;

fn pickList(v: *const View, p: *const core.Project, track: Id, out: []Pick) []Pick {
    return switch (v.ae.picker_for) {
        .lane => params(v, p, track, out),
        .row => vw.rows.autos.picks(v, p, track, out),
        .grip => vw.rows.grips.picks(v, p, track, out),
    };
}

/// The wheel over the open picker.
pub fn scrollPicker(v: *View, p: *const core.Project, dy: f32) void {
    var buf: [256]Pick = undefined;
    const n = pickList(v, p, v.ae.picker orelse return, &buf).len;
    const all = @as(f32, @floatFromInt(n)) * row_h + 8;
    v.ae.picker_scroll = std.math.clamp(v.ae.picker_scroll - dy, 0, @max(0, all - pickerRect(v, n).h));
}

fn pickerRect(v: *const View, n: usize) Rect {
    const h = @min(@as(f32, @floatFromInt(n)) * row_h + 8, v.h - 40);
    return .{ .x = @round(@min(v.ae.picker_x, v.w - picker_w - 4)), .y = @round(@max(4, @min(v.ae.picker_y, v.h - h - 4))), .w = picker_w, .h = h };
}

pub fn emitPicker(v: *View, e: *draw.Emitter, p: *const core.Project) void {
    const track = v.ae.picker orelse return;
    const t = &v.tok;
    var buf: [256]Pick = undefined;
    const list = pickList(v, p, track, &buf);
    const full = Rect{ .w = v.w, .h = v.h };
    v.node(.ae_backdrop, full, full);
    const r = pickerRect(v, list.len);
    e.rect(.{ .x = r.x + 2, .y = r.y + 3, .w = r.w, .h = r.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 110), t.radius_sm, full);
    e.rect(r, t.surface_raised, t.radius_sm, full);
    for (list, 0..) |*it, k| {
        const y = r.y + 4 + @as(f32, @floatFromInt(k)) * row_h - @round(v.ae.picker_scroll);
        if (y < r.y) continue;
        if (y + row_h > r.y + r.h) break;
        const ir = Rect{ .x = r.x + 2, .y = y, .w = r.w - 4, .h = row_h };
        if (it.header) {
            e.text(.micro, it.label[0..it.len], ir.x + 6, ir.y + 12.5, t.text_dim, ir);
            continue;
        }
        const has = v.ae.picker_for != .grip and prm.laneFor(p, it.addr) != null;
        if (has) e.rect(.{ .x = ir.x + 6, .y = ir.y + 6, .w = 6, .h = 6 }, t.accent, 3, ir);
        e.text(.xs_medium, it.label[0..it.len], ir.x + 18, ir.y + 13, t.text_primary, ir);
        v.node(.{ .ae_pick = @intCast(k) }, ir, r);
    }
}

// ------------------------------------------------------------------ strip row 2

pub fn buttonsRect(s: Rect, k: usize) Rect {
    return .{ .x = s.x + 12 + @as(f32, @floatFromInt(k)) * 48, .y = s.y + 46, .w = 44, .h = 16 };
}

pub fn emitStripRow(v: *View, e: *draw.Emitter, L: Layout, tr: *const core.Track, s: Rect) void {
    const t = &v.tok;
    const labels = [_][]const u8{ "+Lane", "Draw", "Follow", "Gain" };
    const on = [_]bool{ v.ae.picker != null and v.ae.picker.? == tr.id, v.ae.tool == .draw, v.ae.follow, @import("edit_ui.zig").gainLineOn(v) };
    for (labels, 0..) |lab, k| {
        const r = buttonsRect(s, k);
        v.button(e, r, lab, on[k], t.accent, L.headers);
        v.node(.{ .ae_button = @as(u32, @intCast(k)) << 24 | @as(u32, @truncate(tr.id & 0xffffff)) }, r, L.headers);
    }
}

fn trackOfButton(p: *const core.Project, id: u32) ?Id {
    const low: Id = id & 0xffffff;
    for (p.tracks.items) |tr| if ((tr.id & 0xffffff) == low) return tr.id;
    return null;
}

// ------------------------------------------------------------------ shapes

const shape_labels = [_][]const u8{ "~", "S", "▤", "⌐" };

pub fn shapeChipRect(lr: Rect, hw: f32) Rect {
    return .{ .x = lr.x + hw - 54, .y = lr.y + 4, .w = 16, .h = 16 };
}

/// Lane header chip: the shape of the selection (or the lane's last point).
pub fn emitShapeChip(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, lane: *const M.AutoLane, lr: Rect) void {
    _ = p;
    const t = &v.tok;
    const r = shapeChipRect(lr, L.headers.w);
    var shape: AT.AutoShape = .curve;
    for (tr.auto_points.items) |pt| if (pt.lane == lane.id and (v.ae.sel.count() == 0 or v.ae.sel.contains(pt.id))) {
        shape = pt.shape;
    };
    v.button(e, r, shape_labels[@intFromEnum(shape)], shape != .curve, t.modulation, L.headers);
    v.node(.{ .ae_shape = lane.id }, r, L.headers);
}

fn cycleShape(v: *View, p: *const core.Project, lane: ?Id) void {
    var targets: [256]Id = undefined;
    var n: usize = 0;
    var cur: AT.AutoShape = .curve;
    for (p.tracks.items) |*tr| for (tr.auto_points.items) |pt| {
        const in_sel = v.ae.sel.contains(pt.id);
        const ok = if (v.ae.sel.count() > 0) in_sel else (lane != null and pt.lane == lane.?);
        if (!ok or n == targets.len) continue;
        targets[n] = pt.id;
        n += 1;
        cur = pt.shape;
    };
    if (n == 0) return;
    if (v.ae.sel.count() == 0) { // no selection: the lane's last point only
        targets[0] = targets[n - 1];
        n = 1;
    }
    const next: AT.AutoShape = @enumFromInt((@intFromEnum(cur) + 1) % 4);
    for (targets[0..n]) |id| v.edit(.{ .set_auto_shape = .{ .point = id, .shape = next } }, 0);
}

// ------------------------------------------------------------------ selection, stretch

/// Bracket over the selected points of `lane` with a stretch handle at each end.
pub fn emitSelection(v: *View, e: *draw.Emitter, L: Layout, tr: *const core.Track, lane: *const M.AutoLane, body: Rect) void {
    if (v.ae.sel.count() < 2) return;
    const r = selRange(v, tr, lane.id) orelse return;
    const t = &v.tok;
    const x0 = v.tickToX(L, r[0]);
    const x1 = v.tickToX(L, r[1]);
    const clip = body.intersect(L.lanes);
    e.rect(.{ .x = x0, .y = body.y - 3, .w = @max(1, x1 - x0), .h = 2 }, tk.withAlpha(t.focus_ring, 200), 0, clip);
    for ([_]bool{ false, true }) |right| {
        const hx = if (right) x1 else x0;
        // a grip on the bracket (points under it stay clickable)
        const hr = Rect{ .x = hx - 4, .y = body.y - 4, .w = 8, .h = 9 };
        e.rect(.{ .x = hx - 1, .y = body.y - 4, .w = 2, .h = body.h + 6 }, tk.withAlpha(t.focus_ring, 110), 0, clip);
        e.rect(.{ .x = hx - 3, .y = body.y - 4, .w = 6, .h = 7 }, t.focus_ring, 1, clip);
        v.node(.{ .ae_stretch = .{ .lane = lane.id, .right = right } }, hr, clip);
    }
}

fn selRange(v: *const View, tr: *const core.Track, lane: Id) ?[2]Tick {
    var lo: Tick = std.math.maxInt(Tick);
    var hi: Tick = std.math.minInt(Tick);
    var n: usize = 0;
    for (tr.auto_points.items) |pt| if (pt.lane == lane and v.ae.sel.contains(pt.id)) {
        lo = @min(lo, pt.tick);
        hi = @max(hi, pt.tick);
        n += 1;
    };
    if (n < 2 or hi <= lo) return null;
    return .{ lo, hi };
}

fn trackOfLane(p: *const core.Project, lane: Id) ?*const core.Track {
    const l = p.findAutoLane(lane) orelse return null;
    return &p.tracks.items[l.track];
}

/// Snapshot of the selection (for group move / stretch drags).
fn snapshot(v: *View, p: *const core.Project, lane: ?Id) void {
    v.ae.group.clearRetainingCapacity();
    for (p.tracks.items) |*tr| for (tr.auto_points.items) |pt| {
        if (!v.ae.sel.contains(pt.id)) continue;
        if (lane != null and pt.lane != lane.?) continue;
        v.ae.group.append(v.gpa, .{ .point = pt.id, .tick = pt.tick, .value = pt.value }) catch {};
    };
}

// ------------------------------------------------------------------ input

/// Our targets, and the tool-dependent lane/point gestures. True if handled.
pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    switch (target) {
        .ae_backdrop => v.ae.picker = null,
        .ae_pick => |k| {
            const track = v.ae.picker orelse return true;
            var buf: [256]Pick = undefined;
            const list = pickList(v, p, track, &buf);
            if (v.ae.picker_for != .lane) {
                if (k < list.len and !list[k].header) if (v.ae.picker_for == .row) vw.rows.autos.addRow(v, p, list[k].addr) else vw.rows.grips.choose(v, list[k].addr);
            } else if (k < list.len and !list[k].header and prm.laneFor(p, list[k].addr) == null)
                v.edit(.{ .add_auto_lane = .{ .track = track, .addr = list[k].addr } }, 0);
            v.ae.picker = null;
        },
        .ae_button => |id| {
            const k = id >> 24;
            const track = trackOfButton(p, id) orelse return true;
            switch (k) {
                0 => {
                    v.ae.picker = if (v.ae.picker != null and v.ae.picker.? == track) null else track;
                    v.ae.picker_for = .lane;
                    v.ae.picker_scroll = 0;
                    v.ae.picker_x = x;
                    v.ae.picker_y = y + 12;
                },
                1 => v.ae.tool = if (v.ae.tool == .draw) .edit else .draw,
                2 => v.ae.follow = !v.ae.follow,
                else => v.clip_gain_line = !@import("edit_ui.zig").gainLineOn(v),
            }
        },
        .ae_shape => |lane| cycleShape(v, p, lane),
        .ae_stretch => |s| {
            snapshot(v, p, s.lane);
            const tr = trackOfLane(p, s.lane) orelse return true;
            const r = selRange(v, tr, s.lane) orelse return true;
            v.drag = .{ .ae_stretch = .{ .lane = s.lane, .right = s.right, .lo = r[0], .hi = r[1] } };
        },
        .auto_lane => |lane| {
            v.sel_lane = lane;
            if (v.ae.tool == .draw) {
                v.ae.stroke.clearRetainingCapacity();
                v.drag = .{ .ae_draw = .{ .lane = lane, .last_x = -1e9 } };
                drawAt(v, L, p, lane, x, y, mods);
                return true;
            }
            if (!mods.shift) v.ae.sel.clearRetainingCapacity();
            v.drag = .{ .ae_box = .{ .lane = lane, .x0 = x, .y0 = y, .x1 = x, .y1 = y } };
        },
        .auto_point => |id| {
            if (clicks >= 2) return false; // double-click deletes (automation_ui)
            if (mods.shift and !mods.alt) {
                if (!v.ae.sel.remove(id)) v.ae.sel.put(v.gpa, id, {}) catch {};
                return true;
            }
            if (mods.alt or !v.ae.sel.contains(id) or v.ae.sel.count() < 2) {
                if (!v.ae.sel.contains(id)) v.ae.sel.clearRetainingCapacity();
                return false; // single point: automation_ui's move / bend
            }
            snapshot(v, p, null);
            v.drag = .{ .ae_group = .{ .x0 = x, .y0 = y } };
        },
        else => return false,
    }
    return true;
}

fn drawAt(v: *View, L: Layout, p: *const core.Project, lane: Id, x: f32, y: f32, mods: T.Mods) void {
    const body = auto.laneBodyOf(v, L, p, lane) orelse return;
    const d = &v.drag.ae_draw;
    if (@abs(x - d.last_x) < 8) return;
    d.last_x = x;
    const tick = @max(0, v.snap(v.xToTick(L, x), mods));
    const val = std.math.clamp(1 - (y - body.y) / @max(1, body.h), 0, 1);
    // keep ticks increasing (a stroke drawn leftwards is stored in order)
    for (v.ae.stroke.items) |*q| if (q.tick == tick) {
        q.value = val;
        return;
    };
    v.ae.stroke.append(v.gpa, .{ .tick = tick, .value = val }) catch {};
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag) {
        .ae_draw => |d| drawAt(v, L, p, d.lane, x, y, mods),
        .ae_box => |*d| {
            d.x1 = x;
            d.y1 = y;
        },
        .ae_group => |d| {
            const dt = v.snap(v.dxToTicks(x - d.x0), mods);
            const n = v.ae.group.items.len;
            if (n == 0) return;
            const first = p.findAutoPoint(v.ae.group.items[0].point) orelse return;
            const body = auto.laneBodyOf(v, L, p, p.tracks.items[first.track].auto_points.items[first.index].lane) orelse return;
            const dv = (d.y0 - y) / @max(1, body.h);
            const edits = v.batch.allocator().alloc(AT.AutoEdit, n) catch return;
            for (v.ae.group.items, edits) |g, *o| o.* = .{ .point = g.point, .tick = @max(0, g.tick + dt), .value = std.math.clamp(g.value + dv, 0, 1) };
            v.edit(.{ .edit_auto_points = .{ .edits = edits } }, v.dragKey(30, 0));
        },
        .ae_stretch => |d| {
            const t = v.snap(v.xToTick(L, x), mods);
            // scale the selection's ticks round the opposite edge
            const anchor = if (d.right) d.lo else d.hi;
            const old_span = @as(f64, @floatFromInt(d.hi - d.lo));
            const new_span: f64 = if (d.right) @floatFromInt(@max(1, t - d.lo)) else @floatFromInt(@max(1, d.hi - t));
            const k = new_span / old_span;
            const n = v.ae.group.items.len;
            if (n == 0) return;
            const edits = v.batch.allocator().alloc(AT.AutoEdit, n) catch return;
            for (v.ae.group.items, edits) |g, *o| {
                const rel = @as(f64, @floatFromInt(g.tick - anchor));
                o.* = .{ .point = g.point, .tick = @max(0, anchor + @as(Tick, @intFromFloat(@round(rel * k)))), .value = g.value };
            }
            v.edit(.{ .edit_auto_points = .{ .edits = edits } }, v.dragKey(31, d.lane));
        },
        else => {},
    }
}

pub fn pointerUp(v: *View, L: Layout, p: *const core.Project, mods: T.Mods) void {
    switch (v.drag) {
        .ae_draw => |d| {
            const s = v.ae.stroke.items;
            if (s.len == 0) return;
            std.mem.sort(AT.NewAutoPoint, s, {}, struct {
                fn lt(_: void, a: AT.NewAutoPoint, b: AT.NewAutoPoint) bool {
                    return a.tick < b.tick;
                }
            }.lt);
            const pts = v.batch.allocator().dupe(AT.NewAutoPoint, s) catch return;
            const lo = pts[0].tick;
            const hi = pts[pts.len - 1].tick + 1;
            v.edit(.{ .add_auto_points = .{ .lane = d.lane, .points = pts, .replace_from = lo, .replace_to = hi } }, 0);
        },
        .ae_box => |d| {
            const moved = @abs(d.x1 - d.x0) + @abs(d.y1 - d.y0) > 4;
            if (!moved) { // a click: a point here (the M3 gesture)
                const body = auto.laneBodyOf(v, L, p, d.lane) orelse return;
                const tick = @max(0, v.snap(v.xToTick(L, d.x0), mods));
                const val = std.math.clamp(1 - (d.y0 - body.y) / @max(1, body.h), 0, 1);
                v.edit(.{ .add_auto_point = .{ .lane = d.lane, .tick = tick, .value = val } }, 0);
                return;
            }
            const box = Rect{ .x = @min(d.x0, d.x1), .y = @min(d.y0, d.y1), .w = @abs(d.x1 - d.x0), .h = @abs(d.y1 - d.y0) };
            const body = auto.laneBodyOf(v, L, p, d.lane) orelse return;
            const tr = trackOfLane(p, d.lane) orelse return;
            for (tr.auto_points.items) |pt| if (pt.lane == d.lane) {
                const px = v.tickToX(L, pt.tick);
                const py = body.y + (1 - pt.value) * body.h;
                if (box.contains(px, py)) v.ae.sel.put(v.gpa, pt.id, {}) catch {};
            };
        },
        else => {},
    }
}

/// Rubber band while dragging.
pub fn emitBox(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.drag != .ae_box) return;
    const d = v.drag.ae_box;
    const r = Rect{ .x = @min(d.x0, d.x1), .y = @min(d.y0, d.y1), .w = @abs(d.x1 - d.x0), .h = @abs(d.y1 - d.y0) };
    e.rect(r, tk.withAlpha(v.tok.focus_ring, 40), 0, L.lanes);
}

/// ⌘C / ⌘V / Delete / B / S while automation is open. True if used.
pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    if (v.ae.picker != null and key == .escape) {
        v.ae.picker = null;
        return true;
    }
    if (v.auto_open.count() == 0) return false;
    switch (key) {
        .b => if (!mods.cmd and !mods.alt) {
            v.ae.tool = if (v.ae.tool == .draw) .edit else .draw;
            return true;
        },
        .s => if (!mods.cmd and !mods.alt and (v.ae.sel.count() > 0 or v.sel_lane != null)) {
            cycleShape(v, p, v.sel_lane);
            return true;
        },
        .c => if (mods.cmd and v.ae.sel.count() > 0) {
            copy(v, p);
            return true;
        },
        .v => if (mods.cmd and v.ae.clip.items.len > 0 and v.sel_lane != null) {
            paste(v, v.sel_lane.?, v.status.playhead);
            return true;
        },
        .delete, .backspace => if (v.ae.sel.count() > 0) {
            const ids = v.batch.allocator().alloc(Id, v.ae.sel.count()) catch return true;
            var it = v.ae.sel.keyIterator();
            var k: usize = 0;
            while (it.next()) |id| : (k += 1) ids[k] = id.*;
            v.edit(.{ .remove_auto_points = .{ .points = ids } }, 0);
            v.ae.sel.clearRetainingCapacity();
            return true;
        },
        else => {},
    }
    return false;
}

pub fn copy(v: *View, p: *const core.Project) void {
    v.ae.clip.clearRetainingCapacity();
    var first: ?Tick = null;
    for (p.tracks.items) |*tr| for (tr.auto_points.items) |pt| if (v.ae.sel.contains(pt.id)) {
        first = if (first) |f| @min(f, pt.tick) else pt.tick;
    };
    const f0 = first orelse return;
    for (p.tracks.items) |*tr| for (tr.auto_points.items) |pt| if (v.ae.sel.contains(pt.id)) {
        v.ae.clip.append(v.gpa, .{ .dt = pt.tick - f0, .value = pt.value, .bend = pt.bend, .shape = pt.shape }) catch {};
    };
}

pub fn paste(v: *View, lane: Id, at: Tick) void {
    const n = v.ae.clip.items.len;
    if (n == 0) return;
    const pts = v.batch.allocator().alloc(AT.NewAutoPoint, n) catch return;
    var hi: Tick = 0;
    for (v.ae.clip.items, pts) |c, *o| {
        o.* = .{ .tick = at + c.dt, .value = c.value, .bend = c.bend, .shape = c.shape };
        hi = @max(hi, c.dt);
    }
    v.edit(.{ .add_auto_points = .{ .lane = lane, .points = pts, .replace_from = at, .replace_to = at + hi + 1 } }, 0);
}

// ------------------------------------------------------------------ follow clips

/// A clip moved on its own track by `delta`: the automation of that track inside the clip's
/// old range moves with it (unless follow is off).
/// `key`: the clip drag's undo step (the automation moves in the same step).
pub fn followClip(v: *View, p: *const core.Project, track: Id, start0: Tick, len: Tick, delta: Tick, key: u64) void {
    if (!v.ae.follow or delta == 0) return;
    const ti = p.trackIndex(track) orelse return;
    const tr = &p.tracks.items[ti];
    var n: usize = 0;
    for (tr.auto_points.items) |pt| n += @intFromBool(pt.tick >= start0 and pt.tick < start0 + len);
    if (n == 0) return;
    const edits = v.batch.allocator().alloc(AT.AutoEdit, n) catch return;
    var k: usize = 0;
    for (tr.auto_points.items) |pt| if (pt.tick >= start0 and pt.tick < start0 + len) {
        edits[k] = .{ .point = pt.id, .tick = @max(0, pt.tick + delta), .value = pt.value };
        k += 1;
    };
    v.edit(.{ .edit_auto_points = .{ .edits = edits } }, key);
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    const put_ = View.put;
    const F = std.fmt.bufPrint;
    var idb: [96]u8 = undefined;
    var xb: [96]u8 = undefined;
    const p = v.project orelse return;
    var pbuf: [256]Pick = undefined;
    const plist = if (v.ae.picker) |tr| pickList(v, p, tr, &pbuf) else pbuf[0..0];
    for (v.nodes.items) |n| switch (n.target) {
        .ae_button => |id| {
            const k = id >> 24;
            const names = [_][]const u8{ "add_lane", "draw", "follow_clips", "clip_gain" };
            const tid = trackOfButton(p, id) orelse continue;
            try put_(w, first, filter, .{ .id = try F(&idb, "arrangement.track.{d}.automation.{s}", .{ tid, names[@min(k, 3)] }), .parent = "arrangement", .role = if (k == 0) "button" else "toggle", .name = names[@min(k, 3)], .rect = n.rect, .visible = true, .extra = try F(&xb, ",\"checked\":{}", .{switch (k) {
                0 => v.ae.picker != null,
                1 => v.ae.tool == .draw,
                2 => v.ae.follow,
                else => @import("edit_ui.zig").gainLineOn(v),
            }}), .actions = "[\"click\"]" });
        },
        .ae_shape => |lane| try put_(w, first, filter, .{ .id = try F(&idb, "automation.lane.{d}.shape", .{lane}), .parent = "arrangement", .role = "button", .name = "Segment shape", .rect = n.rect, .visible = true, .actions = "[\"click\"]" }),
        .ae_stretch => |s| try put_(w, first, filter, .{ .id = try F(&idb, "automation.lane.{d}.stretch.{s}", .{ s.lane, if (s.right) "right" else "left" }), .parent = "arrangement", .role = "handle", .name = "Stretch selection", .rect = n.rect, .visible = true, .actions = "[\"drag\"]" }),
        .ae_pick => |k| try put_(w, first, filter, .{ .id = try F(&idb, "automation.picker.item.{d}", .{k}), .parent = "app", .role = "menuitem", .name = if (k < plist.len) plist[k].label[0..plist[k].len] else "", .rect = n.rect, .visible = true, .actions = "[\"click\"]" }),
        else => {},
    };
    if (v.ae.sel.count() > 0) {
        var vb: [64]u8 = undefined;
        try put_(w, first, filter, .{ .id = "automation.selection", .parent = "arrangement", .role = "group", .name = "Selected automation points", .rect = .{}, .visible = true, .value = try F(&vb, "{{\"count\":{d},\"tool\":\"{s}\"}}", .{ v.ae.sel.count(), @tagName(v.ae.tool) }) });
    }
}

/// ui_get_tree id of our targets (hover/pressed states, the UX audit).
pub fn treeId(v: *const View, t: vw.Target, buf: []u8) []const u8 {
    const F = std.fmt.bufPrint;
    const p = v.project orelse return "";
    return switch (t) {
        .ae_button => |id| blk: {
            const names = [_][]const u8{ "add_lane", "draw", "follow_clips", "clip_gain" };
            const tid = trackOfButton(p, id) orelse break :blk "";
            break :blk F(buf, "arrangement.track.{d}.automation.{s}", .{ tid, names[@min(id >> 24, 3)] }) catch "";
        },
        .ae_shape => |lane| F(buf, "automation.lane.{d}.shape", .{lane}) catch "",
        .ae_stretch => |s| F(buf, "automation.lane.{d}.stretch.{s}", .{ s.lane, if (s.right) "right" else "left" }) catch "",
        .ae_pick => |k| F(buf, "automation.picker.item.{d}", .{k}) catch "",
        else => "",
    };
}
