//! D194 / D198: the drawn curves of a Synth Station's LFOs.
//!
//! An LFO of type "Drawn" or "Steps" plays a `Shape`. It is stored as a `Lane` hosted by the
//! station device with `Lane.slot` = which LFO (1 = scene A, LFO 1; 13 = scene B, LFO 1), so undo,
//! shared sessions, saving, `set_shape` and `edit_curve` work on it like on any other curve.
//! Only the points of the shape count: rate, phase, amount and deform are the LFO's own controls.
//! An LFO without a lane plays the default curve.
//!
//! `playing` is the curve an LFO really plays, for the sound and for the drawing.
const std = @import("std");
const P = @import("project.zig");
const S = @import("station.zig");
const curves = @import("curves.zig");
const Id = P.Id;
const Shape = P.Shape;
const Point = P.ShapePoint;

pub const n_slots = 2 * S.n_lfos;
/// LFO types (the engine's own order).
pub const type_steps = 7;
pub const type_drawn = 8;
/// A shape has 32 points, the last one closes the cycle.
pub const max_steps = P.max_shape_points - 1;
pub const min_steps = 2;

pub const cmd = struct {
    pub const SetStationCurve = struct {
        device: Id,
        scene: u8 = 0,
        lfo: u8,
        shape: Shape,
        pub const docs = .{
            .device = "Synth Station device id.",
            .scene = "0 = scene A, 1 = scene B.",
            .lfo = "0..5 = LFO 1..6 (one per voice), 6..11 = scene LFO 1..6.",
            .shape = "The curve over one cycle: its points (value 0..1; 0.5 = no change unless the LFO is unipolar). Set the LFO's type to Drawn (8) or Steps (7) to hear it. The curve becomes a lane: edit it further with curve_edit / shape_set, remove it with lane_remove.",
        };
    };
};

pub fn slotOf(scene: usize, lfo: usize) u8 {
    return @intCast(scene * S.n_lfos + lfo + 1);
}

/// The lane with the curve of LFO `slot` of station `device` (made twice at once in a shared
/// session: the first one plays).
pub fn laneOf(t: *const P.Track, device: Id, slot: u8) ?*const P.Lane {
    for (t.lanes.items) |*l| if (l.host == device and l.slot == slot) return l;
    return null;
}

pub fn apply(p: *P.Project, gpa: std.mem.Allocator, a: cmd.SetStationCurve) P.ApplyError!P.Applied {
    const loc = p.findDevice(a.device) orelse return error.NotFound;
    const t = &p.tracks.items[loc.track];
    if (t.devices.items[loc.device].kind != .station or a.scene > 1 or a.lfo >= S.n_lfos) return error.BadValue;
    var sh = a.shape;
    sh.target = .volume;
    sh.p = P.moduleDefaults(.volume);
    sh.input = P.none;
    if (!sh.valid()) return error.BadValue;
    curves.settle(&sh);
    const slot = slotOf(a.scene, a.lfo);
    for (t.lanes.items) |*l| if (l.host == a.device and l.slot == slot) {
        l.shape = sh;
        return .{};
    };
    try t.lanes.append(gpa, .{ .id = p.next_id, .host = a.device, .slot = slot, .shape = sh });
    p.next_id += 1;
    return .{ .created = p.next_id - 1 };
}

// ------------------------------------------------------------------ steps

/// `v.len` equal steps; with `glide` the value runs smoothly from step to step.
pub fn fromSteps(v: []const f32, glide: bool) Shape {
    var s: Shape = .{};
    const n = std.math.clamp(v.len, min_steps, max_steps);
    s.n = @intCast(n + 1);
    for (0..n + 1) |i| s.points[i] = .{
        .x = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)),
        .y = std.math.clamp(v[if (i == n) 0 else @min(i, v.len - 1)], 0, 1),
        .seg = if (glide) .smooth else .hold,
    };
    return s;
}

pub fn isGlide(s: *const Shape) bool {
    return s.points[1].seg == .smooth;
}

/// Number of steps when the shape is a row of equal steps, else null.
pub fn stepCount(s: *const Shape) ?usize {
    if (s.n < min_steps + 1 or s.n > P.max_shape_points) return null;
    const n: usize = s.n - 1;
    const seg = s.points[1].seg;
    if (seg != .hold and seg != .smooth) return null;
    for (s.points[0 .. n + 1], 0..) |q, i| {
        if (@abs(q.x - @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n))) > 1e-4) return null;
        if (i > 0 and q.seg != seg) return null;
        if (seg == .smooth and q.tan <= 1) return null;
    }
    if (s.points[n].y != s.points[0].y) return null;
    return n;
}

/// Any curve as `n` steps: its value at the start of each.
pub fn toSteps(s: *const Shape, n_: usize) Shape {
    const n = std.math.clamp(n_, min_steps, max_steps);
    var v: [max_steps]f32 = undefined;
    const was = stepCount(s);
    // a little inside the step: rounding must not read the step before
    for (v[0..n], 0..) |*o, i| {
        const x = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        // more or fewer steps: the pattern goes on, steps keep their values
        o.* = if (was) |w| s.points[i % w].y else @floatCast(curves.eval(s, @min(x + 1e-6, 0.999999)));
    }
    return fromSteps(v[0..n], was != null and isGlide(s));
}

// ------------------------------------------------------------------ what plays

pub const default_steps = 8;

/// The curve of an LFO that has none yet.
pub fn default(t: usize) Shape {
    if (t == type_steps) return fromSteps(&.{ 1, 0.5, 0.75, 0.25, 0.875, 0.5, 0.625, 0 }, false);
    var s: Shape = .{};
    const pts = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 0.3, .y = 1, .bend = -0.35 }, .{ .x = 0.6, .y = 0.45, .bend = -0.3 }, .{ .x = 1, .y = 0, .bend = 0.25 } };
    s.n = pts.len;
    for (pts, 0..) |q, i| s.points[i] = q;
    return s;
}

/// What an LFO of type `t` plays from its stored curve: "Steps" makes a row of 16 steps of a curve
/// that is none.
pub fn playing(t: usize, stored: ?*const Shape) Shape {
    const s = stored orelse return default(t);
    if (t == type_steps and stepCount(s) == null) return toSteps(s, 16);
    return s.*;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "D194 step curves: values, count, glide, another number of steps" {
    const v = [_]f32{ 0.1, 0.9, 0.4, 0.6, 0 };
    const s = fromSteps(&v, false);
    try testing.expect(s.valid());
    try testing.expectEqual(@as(?usize, 5), stepCount(&s));
    for (v, 0..) |y, i| {
        const x = @as(f64, @floatFromInt(i)) / 5;
        try testing.expectApproxEqAbs(@as(f64, y), curves.eval(&s, x + 0.001), 1e-6);
        try testing.expectApproxEqAbs(@as(f64, y), curves.eval(&s, x + 0.199), 1e-6);
    }
    const g = fromSteps(&v, true);
    try testing.expect(isGlide(&g));
    try testing.expectEqual(@as(?usize, 5), stepCount(&g));
    try testing.expect(curves.eval(&g, 0.1) > 0.2 and curves.eval(&g, 0.1) < 0.9);
    // 5 → 8 goes on with the pattern, back to 5 gives the same
    const m = toSteps(&s, 8);
    try testing.expectEqual(@as(?usize, 8), stepCount(&m));
    try testing.expectEqual(v[1], m.points[6].y);
    try testing.expectEqual(s, toSteps(&m, 5));
    const most = toSteps(&s, 99);
    try testing.expectEqual(@as(?usize, max_steps), stepCount(&most));
    try testing.expect(most.valid());
    // a drawn curve is not steps; played as steps it becomes 16 of them
    const d = default(type_drawn);
    try testing.expect(stepCount(&d) == null);
    try testing.expectEqual(d, playing(type_drawn, &d));
    const q = playing(type_steps, &d);
    try testing.expectEqual(@as(?usize, 16), stepCount(&q));
    try testing.expectApproxEqAbs(curves.eval(&d, 0.25), curves.eval(&q, 0.26), 1e-4);
    try testing.expectEqual(@as(?usize, 8), stepCount(&playing(type_steps, null)));
    for ([_]usize{ type_steps, type_drawn }) |t| try testing.expect(default(t).valid());
}

test "D194 station curves: a lane of the device, undo, edit_curve, gone with the device" {
    const gpa = testing.allocator;
    const History = @import("project.zig").History;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("a"), .kind = .midi } })).created;
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .station } })).created;
    const sh = default(type_drawn);
    const l = (try h.do(gpa, &p, .{ .set_station_curve = .{ .device = d, .scene = 1, .lfo = 2, .shape = sh } }, 0)).created;
    const tr = &p.tracks.items[0];
    try testing.expectEqual(l, laneOf(tr, d, slotOf(1, 2)).?.id);
    try testing.expectEqual(@as(u8, 15), laneOf(tr, d, 15).?.slot);
    try testing.expect(laneOf(tr, d, slotOf(0, 2)) == null);
    // again: the same lane
    _ = try h.do(gpa, &p, .{ .set_station_curve = .{ .device = d, .scene = 1, .lfo = 2, .shape = fromSteps(&.{ 0, 1 }, false) } }, 0);
    try testing.expectEqual(@as(usize, 1), tr.lanes.items.len);
    try testing.expectEqual(@as(?usize, 2), stepCount(&tr.lanes.items[0].shape));
    _ = try h.do(gpa, &p, .{ .edit_curve = .{ .target = l, .op = .flip } }, 0);
    try testing.expectEqual(@as(f32, 1), tr.lanes.items[0].shape.points[0].y);
    _ = try h.undo(gpa, &p); // points only: the steps stay steps
    try testing.expectEqual(fromSteps(&.{ 0, 1 }, false).points, p.tracks.items[0].lanes.items[0].shape.points);
    _ = try h.undo(gpa, &p);
    try testing.expectEqualDeep(sh.points, p.tracks.items[0].lanes.items[0].shape.points);
    _ = try h.undo(gpa, &p);
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].lanes.items.len);
    _ = try h.redo(gpa, &p);
    // no tool on the timeline: no blocks, no module order, no curve input, no parameters
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .add_block = .{ .lane = l, .start = 0, .length = 705_600 } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .move_shaper_module = .{ .lane = l, .index = 0 } }));
    try testing.expect(!p.isCurveInput(l));
    try testing.expect(!p.paramExists(.{ .owner = l, .param = P.params.shaper_depth }));
    // refused
    var bad = sh;
    bad.points[1].y = 2;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_station_curve = .{ .device = d, .lfo = 0, .shape = bad } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_station_curve = .{ .device = d, .lfo = 12, .shape = sh } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_station_curve = .{ .device = d, .scene = 2, .lfo = 0, .shape = sh } }));
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .set_station_curve = .{ .device = 999, .lfo = 0, .shape = sh } }));
    _ = try p.apply(gpa, .{ .remove_device = .{ .device = d } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].lanes.items.len);
}
