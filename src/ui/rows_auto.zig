//! D192 step 4: rows for everything that is not a shaper tool: track volume and pan, EQ,
//! compressor and the other built-in devices, and any hosted plug-in's parameters.
//!
//! Such a row is the parameter's automation lane with the same blocks as the tools
//! (`core.Block.lane` = the lane's id). Outside its blocks the parameter follows its breakpoints
//! (the "A" view), or keeps its own value. A lane gets a row when it has blocks, or when it was
//! chosen here (that lasts as long as the project is open); others stay in the "A" view only.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const vw = @import("view.zig");
const prm = @import("params_ui.zig");
const auto = @import("automation_ui.zig");
const ae = @import("autoedit_ui.zig");
const shaper = @import("shaper_ui.zig");

const View = vw.View;
const Id = core.Id;
const Tick = core.Tick;
const P = core.project;
const Addr = P.ParamAddr;
const tpq_f: f64 = @floatFromInt(core.time.ticks_per_quarter);

pub const Set = std.AutoHashMapUnmanaged(Id, void);

pub const max_touched = 6;
/// The parameters moved last, newest first.
pub const Touched = struct {
    list: [max_touched]Addr = undefined,
    n: u8 = 0,

    pub fn note(s: *Touched, a: Addr) void {
        var i: usize = 0;
        while (i < s.n and !s.list[i].eql(a)) i += 1;
        if (i == s.n) {
            if (s.n < max_touched) s.n += 1 else i -= 1;
        }
        while (i > 0) : (i -= 1) s.list[i] = s.list[i - 1];
        s.list[0] = a;
    }
};

/// Which lanes get a row, once per frame.
pub fn refresh(v: *View, p: *const core.Project) void {
    const s = &v.rows;
    s.autos.clearRetainingCapacity();
    for (p.tracks.items) |*tr| for (tr.auto_lanes.items) |*l| {
        if (l.id == s.open) s.pins.put(v.gpa, l.id, {}) catch {};
        if (s.pins.contains(l.id) or core.blocks.hasAny(tr, l.id)) s.autos.put(v.gpa, l.id, {}) catch {};
    };
}

pub fn addrOf(p: *const core.Project, lane: Id) ?Addr {
    const l = p.findAutoLane(lane) orelse return null;
    return p.tracks.items[l.track].auto_lanes.items[l.index].addr;
}

/// The colour of the tool that does the same, else the automation colour.
pub fn color(t: *const tk.Tokens, p: *const core.Project, a: Addr) tk.Rgba {
    return switch (prm.field(p, a) orelse return t.modulation) {
        .gain_db => shaper.moduleColor(t, .volume),
        .pan => shaper.moduleColor(t, .pan),
        .width => shaper.moduleColor(t, .width),
        .eq_freq, .eq_gain, .eq_q, .eq_on => shaper.moduleColor(t, .filter_cutoff),
        else => t.modulation,
    };
}

/// "Compressor · Threshold"; names that already say where they belong stay as they are.
pub fn name(v: *const View, p: *const core.Project, a: Addr, buf: []u8) []const u8 {
    var nb: [64]u8 = undefined;
    const n = prm.name(v, p, a, &nb);
    const F = std.fmt.bufPrint;
    if (p.trackIndex(a.owner) != null) return F(buf, "Track {s}", .{if (a.param == P.params.track_gain) "volume" else if (a.param == P.params.track_pan) "pan" else "width"}) catch "";
    const loc = p.findDevice(a.owner) orelse return F(buf, "{s}", .{n}) catch "";
    const d = &p.tracks.items[loc.track].devices.items[loc.device];
    return switch (d.kind) {
        .eq => if (std.mem.startsWith(u8, n, "EQ ")) F(buf, "{s}", .{n}) else F(buf, "EQ {d} {s}", .{ a.param / 8 + 1, n }),
        .shaper => F(buf, "{s}", .{n}),
        else => F(buf, "{s} · {s}", .{ n, @import("devices_ui.zig").deviceName(d) }),
    } catch F(buf, "Parameter", .{}) catch "";
}

/// The parameter's value (0..1) without blocks at song tick `at`.
pub fn restAt(v: *const View, p: *const core.Project, lane: Id, at: f64) f32 {
    const l = p.findAutoLane(lane) orelse return 0;
    const tr = &p.tracks.items[l.track];
    var a: ?P.AutoPoint = null;
    var b: ?P.AutoPoint = null;
    for (tr.auto_points.items) |pt| if (pt.lane == lane) {
        const t: f64 = @floatFromInt(pt.tick);
        if (t <= at) {
            if (a == null or pt.tick >= a.?.tick) a = pt;
        } else if (b == null or pt.tick < b.?.tick) b = pt;
    };
    const x = a orelse return if (b) |y| y.value else prm.current(v, p, tr.auto_lanes.items[l.index].addr) orelse 0;
    const y = b orelse return x.value;
    const u = (at - @as(f64, @floatFromInt(x.tick))) / @as(f64, @floatFromInt(y.tick - x.tick));
    return P.auto_takes.segment(x.value, y.value, @floatCast(u), y.bend, y.shape);
}

/// What plays outside the blocks: the breakpoints, or the parameter's own value.
pub fn emitRest(v: *View, e: *draw.Emitter, L: vw.Layout, p: *const core.Project, tr: *const core.Track, lane: Id, area: draw.Rect, ink: tk.Rgba) void {
    var buf: [auto.max_pts]P.AutoPoint = undefined;
    const pts = auto.lanePoints(v, tr, lane, &buf);
    if (pts.len == 0) {
        const y = area.y + (1 - restAt(v, p, lane, 0)) * area.h;
        return e.rect(.{ .x = area.x, .y = y - 0.5, .w = area.w, .h = 1 }, ink, 0, L.lanes);
    }
    if (area.w < 2) return;
    const n: usize = @intFromFloat(std.math.clamp(@ceil(area.w / 2) + 1, 2, 4096));
    const h = prim.plotBegin(e, n) orelse return;
    var hint: usize = 1;
    for (h.s, 0..) |*y, i| {
        const x = area.w * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
        const t = @as(f64, area.x + x - L.lanes.x + v.scroll_x) / v.ppq * tpq_f;
        y.* = 1 - std.math.clamp(auto.evalLaneFrom(pts, t, &hint), 0, 1);
    }
    prim.plotDraw(e, area, h, ink, .{ .mode = .line, .width = 1 }, L.lanes);
}

// ------------------------------------------------------------------ last touched

/// A control moved in the interface: remember its parameter.
pub fn noteEdit(v: *View, cmd: core.Command) void {
    const p = v.project orelse return;
    const M = P.params;
    const s = &v.rows.touched;
    switch (cmd) {
        .set_track_gain => |a| s.note(.{ .owner = a.track, .param = M.track_gain }),
        .set_track_pan => |a| s.note(.{ .owner = a.track, .param = M.track_pan }),
        .set_track_width => |a| s.note(.{ .owner = a.track, .param = M.track_width }),
        .set_eq_band => |a| {
            const l = p.findDevice(a.device) orelse return;
            if (a.band >= P.eq_bands) return;
            const o = p.tracks.items[l.track].devices.items[l.device].eq[a.band];
            // the one meant last goes in front: gain, then frequency
            for ([_]bool{ o.q != a.value.q, o.freq_hz != a.value.freq_hz, o.gain_db != a.value.gain_db }, [_]u32{ M.eq_q, M.eq_freq, M.eq_gain }) |moved, f| if (moved) s.note(.{ .owner = a.device, .param = M.eq(a.band, f) });
        },
        .set_fx_param => |a| s.note(.{ .owner = a.device, .param = a.param }),
        else => {},
    }
}

// ------------------------------------------------------------------ choosing a parameter

/// The picker's list for rows: the track's last touched parameters, then all of them.
pub fn picks(v: *const View, p: *const core.Project, track: Id, out: []ae.Pick) []ae.Pick {
    var n: usize = 0;
    const s = &v.rows.touched;
    for (s.list[0..s.n]) |a| {
        if (prm.field(p, a) == null or (prm.trackOf(p, a) orelse continue) != track) continue;
        if (n == 0) ae.put(out, &n, .{ .owner = track, .param = 0 }, "Last touched", true);
        var nb: [96]u8 = undefined;
        ae.put(out, &n, a, name(v, p, a, &nb), false);
    }
    return out[0 .. n + ae.params(v, p, track, out[n..]).len];
}

pub fn openPicker(v: *View, track: Id, x: f32, y: f32) void {
    ae.openFor(v, .row, track, x, y);
}

/// The picker for the selected track, beside its header.
pub fn openPickerFor(v: *View, p: *const core.Project, track: Id) void {
    const i = p.trackIndex(track) orelse return;
    const L = v.layout();
    const r = v.trackRow(L, i);
    openPicker(v, track, L.headers.x + 20, std.math.clamp(r.y + r.h, L.lanes.y, L.lanes.y + L.lanes.h));
}

/// A row for `a`, open: its lane, or a new one.
pub fn addRow(v: *View, p: *const core.Project, a: Addr) void {
    if (prm.laneFor(p, a)) |l| return vw.rows.openLane(v, p, l.id);
    const track = prm.trackOf(p, a) orelse return;
    var top: Id = 0;
    for (p.tracks.items) |*t| for (t.auto_lanes.items) |*l| {
        top = @max(top, l.id);
    };
    v.rows.want_auto = top;
    v.edit(.{ .add_auto_lane = .{ .track = track, .addr = a } }, 0);
}

/// Take the row away. An empty lane goes; breakpoints stay in the "A" view; blocks keep the row.
pub fn unpin(v: *View, p: *const core.Project, lane: Id) void {
    const l = p.findAutoLane(lane) orelse return;
    const tr = &p.tracks.items[l.track];
    if (core.blocks.hasAny(tr, lane)) return;
    v.rows.open = P.none;
    _ = v.rows.pins.remove(lane);
    for (tr.auto_points.items) |*pt| if (pt.lane == lane) return;
    v.edit(.{ .remove_auto_lane = .{ .lane = lane } }, 0);
}

/// A new block starts flat at the parameter's present value, so nothing jumps until it is drawn.
pub fn newBlock(v: *View, p: *const core.Project, lane: Id, start: Tick, length: Tick, shape: ?P.Shape, key_in: u64) void {
    const l = p.findAutoLane(lane) orelse return;
    const tr = &p.tracks.items[l.track];
    const a = tr.auto_lanes.items[l.index].addr;
    const y = restAt(v, p, lane, @floatFromInt(start));
    var s: P.Shape = shape orelse blk: {
        var q: P.Shape = .{ .n = 2 };
        q.points[0] = .{ .x = 0, .y = y };
        q.points[1] = .{ .x = 1, .y = y };
        break :blk q;
    };
    s.src = if (shape == null) .drawn else s.src;
    var key = key_in;
    // a plug-in keeps the last value it was sent: give it one to come back to after the block
    if (prm.field(p, a) == .plugin) {
        const has = for (tr.auto_points.items) |*pt| {
            if (pt.lane == lane) break true;
        } else false;
        if (!has) {
            if (key == 0) key = std.hash.Wyhash.hash(0xB10C, std.mem.asBytes(&[2]u64{ lane, p.next_id })) | 1;
            v.edit(.{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = y } }, key);
        }
    }
    v.edit(.{ .add_block = .{ .lane = lane, .start = start, .length = length, .loop = length, .shape = s } }, key);
}
