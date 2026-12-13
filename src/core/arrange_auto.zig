//! D151: track automation of a moved / copied time range, as in Live with Lock Envelopes off.
//! Clean-room: behaviour from D151's wording and the Live 12 manual (§6.9 a time selection's
//! material moves; §21 automation envelopes are breakpoint lines), our own code.
//!
//! Every envelope touched is cut exactly at the edges of the moved range and of where it lands:
//! breakpoints are inserted there with the envelope's own values (and the curve of a cut segment
//! is re-tensioned so both halves keep their exact shape), so the automation outside the range
//! stays as it was to the sample, the part inside moves with the material, and where it lands it
//! replaces the envelope only over the moved span. The span the material left reads as a straight
//! line between the values at its edges (the envelope must have a value there; Live has no
//! "empty" automation either).
//!
//! An envelope is evaluated like the engine (`engine/automation.zig`): points sorted by tick, two
//! points on one tick are a step (list order), the shape of a segment is the shape of the point
//! that ends it, before the first / after the last point the value holds.
//!
//! All writes are ordinary Commands (`remove_auto_points`, `add_auto_points`, `set_auto_bend`,
//! `add_auto_lane`), so the caller's undo grouping and the collab schema stay as they are.
const std = @import("std");
const P = @import("project.zig");
const time = @import("time.zig");
const AT = P.auto_takes;

const Id = P.Id;
const Tick = time.Tick;
const Project = P.Project;
const none = P.none;

pub const Pt = struct { id: Id = none, tick: Tick, value: f32, bend: f32 = 0, shape: AT.AutoShape = .curve };

/// One lane's envelope by value (sorted by tick; equal ticks keep list order = a step).
pub const Env = struct {
    pts: []Pt = &.{},
    /// The parameter's value when the lane has no points.
    base: f32 = 0,

    pub fn of(gpa: std.mem.Allocator, p: *const Project, lane: Id, base: f32) !Env {
        var out: std.ArrayList(Pt) = .empty;
        errdefer out.deinit(gpa);
        if (p.findAutoLane(lane)) |l| for (p.tracks.items[l.track].auto_points.items) |q| if (q.lane == lane)
            try out.append(gpa, .{ .id = q.id, .tick = q.tick, .value = q.value, .bend = q.bend, .shape = q.shape });
        std.mem.sort(Pt, out.items, {}, struct {
            fn lt(_: void, x: Pt, y: Pt) bool {
                return x.tick < y.tick;
            }
        }.lt);
        return .{ .pts = try out.toOwnedSlice(gpa), .base = base };
    }

    pub fn deinit(e: *Env, gpa: std.mem.Allocator) void {
        gpa.free(e.pts);
    }

    fn seg(a: Pt, b: Pt, t: Tick) f32 {
        const w = b.tick - a.tick;
        if (w <= 0) return b.value;
        const u: f64 = @as(f64, @floatFromInt(t - a.tick)) / @as(f64, @floatFromInt(w));
        return AT.segment(a.value, b.value, @floatCast(u), b.bend, b.shape);
    }

    /// The value from `t` on (at a step: the value after it).
    pub fn right(e: Env, t: Tick) f32 {
        if (e.pts.len == 0) return e.base;
        var k: ?usize = null;
        for (e.pts, 0..) |q, i| {
            if (q.tick > t) break;
            k = i;
        }
        const i = k orelse return e.pts[0].value;
        if (e.pts[i].tick == t or i + 1 == e.pts.len) return e.pts[i].value;
        return seg(e.pts[i], e.pts[i + 1], t);
    }

    /// The value just before `t` (at a step: the value before it).
    pub fn left(e: Env, t: Tick) f32 {
        if (e.pts.len == 0) return e.base;
        for (e.pts, 0..) |q, i| if (q.tick >= t) {
            if (q.tick == t or i == 0) return q.value;
            return seg(e.pts[i - 1], q, t);
        };
        return e.pts[e.pts.len - 1].value;
    }

    const Curve = struct { bend: f32 = 0, shape: AT.AutoShape = .curve };

    /// Tension and shape of the part `s0 .. s1` of the one segment that contains it (no point
    /// strictly inside). An exponential curve cut to a sub-span is the same curve with its
    /// tension scaled by the span's fraction, so the cut part is exact; S-curve and step
    /// segments keep their shape (exact at the breakpoints, approximated in between).
    fn sub(e: Env, s0: Tick, s1: Tick) Curve {
        if (s1 <= s0) return .{};
        for (e.pts, 0..) |q, i| if (q.tick >= s1) {
            if (i == 0) return .{};
            const w = q.tick - e.pts[i - 1].tick;
            if (w <= 0) return .{};
            const f: f64 = @as(f64, @floatFromInt(s1 - s0)) / @as(f64, @floatFromInt(w));
            return .{ .bend = @floatCast(std.math.clamp(@as(f64, q.bend) * f, -1, 1)), .shape = q.shape };
        };
        return .{};
    }

    fn lastBefore(e: Env, t: Tick) ?Tick {
        var out: ?Tick = null;
        for (e.pts) |q| {
            if (q.tick >= t) break;
            out = q.tick;
        }
        return out;
    }
};

/// What the envelope of one lane reads over a span after the edit.
pub const Src = union(enum) {
    /// Unchanged.
    own,
    /// A straight line between the values at its edges (the span moved material left).
    gap,
    /// Another envelope, `shift` later (`F(t) = env(t − shift)`).
    env: struct { e: *const Env, shift: Tick },
};

const Piece = struct { a: Tick, b: Tick, src: Src };

/// One lane's edit: spans painted over its own envelope, in order (later wins).
pub const Plan = struct {
    lane: Id,
    own: Env,
    pieces: std.ArrayList(Piece) = .empty,

    pub fn deinit(pl: *Plan, gpa: std.mem.Allocator) void {
        pl.own.deinit(gpa);
        pl.pieces.deinit(gpa);
    }

    pub fn paint(pl: *Plan, gpa: std.mem.Allocator, a: Tick, b: Tick, src: Src) !void {
        if (b <= a) return;
        var out: std.ArrayList(Piece) = .empty;
        errdefer out.deinit(gpa);
        var placed = false;
        for (pl.pieces.items) |x| {
            if (!placed and x.a >= a) {
                try out.append(gpa, .{ .a = a, .b = b, .src = src });
                placed = true;
            }
            if (x.b <= a or x.a >= b) {
                if (!placed and x.a >= b) {
                    try out.append(gpa, .{ .a = a, .b = b, .src = src });
                    placed = true;
                }
                try out.append(gpa, x);
                continue;
            }
            if (x.a < a) try out.append(gpa, .{ .a = x.a, .b = a, .src = x.src });
            if (!placed) {
                try out.append(gpa, .{ .a = a, .b = b, .src = src });
                placed = true;
            }
            if (x.b > b) try out.append(gpa, .{ .a = b, .b = x.b, .src = x.src });
        }
        if (!placed) try out.append(gpa, .{ .a = a, .b = b, .src = src });
        pl.pieces.deinit(gpa);
        pl.pieces = out;
    }

    /// Write the plan: the lane's points in [lo, hi] (the painted window) are replaced by the
    /// new envelope there, cut exactly at lo and hi; the first point after hi is re-tensioned
    /// when its segment was cut. Nothing is written when the result reads the same.
    pub fn apply(pl: *const Plan, a: anytype, gpa: std.mem.Allocator) !void {
        if (pl.pieces.items.len == 0) return;
        const lo = pl.pieces.items[0].a;
        const hi = pl.pieces.items[pl.pieces.items.len - 1].b;
        const own = pl.own;
        var out: std.ArrayList(AT.NewAutoPoint) = .empty;
        defer out.deinit(gpa);
        const emit = struct {
            fn f(o: *std.ArrayList(AT.NewAutoPoint), g: std.mem.Allocator, t: Tick, v: f32, c: Env.Curve) !void {
                if (o.items.len > 0) {
                    const l = o.items[o.items.len - 1];
                    if (l.tick == t and l.value == v) return; // a zero-width repeat
                }
                try o.append(g, .{ .tick = t, .value = std.math.clamp(v, 0, 1), .bend = c.bend, .shape = c.shape });
            }
        }.f;
        // arrival: the envelope before lo ends at lo with its own value (its last segment cut)
        try emit(&out, gpa, lo, own.left(lo), own.sub(own.lastBefore(lo) orelse lo, lo));
        // the spans between painted pieces read as before
        var all: std.ArrayList(Piece) = .empty;
        defer all.deinit(gpa);
        for (pl.pieces.items) |x| {
            const cur = if (all.items.len > 0) all.items[all.items.len - 1].b else lo;
            if (x.a > cur) try all.append(gpa, .{ .a = cur, .b = x.a, .src = .own });
            try all.append(gpa, x);
        }
        for (all.items) |x| {
            const e: *const Env, const shift: Tick = switch (x.src) {
                .gap => continue, // the next point closes it with a straight line
                .own => .{ &own, 0 },
                .env => |s| .{ s.e, s.shift },
            };
            const sa = x.a - shift;
            const sb = x.b - shift;
            try emit(&out, gpa, x.a, e.right(sa), .{});
            var prev = sa;
            for (e.pts) |q| if (q.tick > sa and q.tick < sb) {
                try emit(&out, gpa, q.tick + shift, q.value, if (q.tick > prev) e.sub(prev, q.tick) else .{});
                prev = q.tick;
            };
            try emit(&out, gpa, x.b, e.left(sb), e.sub(prev, sb));
        }
        // departure: the envelope after hi starts at hi with its own value
        try emit(&out, gpa, hi, own.right(hi), .{});
        // the lane's points in the window go; the first one after it starts its segment at hi now
        var gone: std.ArrayList(Id) = .empty;
        defer gone.deinit(gpa);
        var next: ?Pt = null;
        for (own.pts) |q| {
            if (q.tick >= lo and q.tick <= hi) try gone.append(gpa, q.id);
            if (q.tick > hi and next == null) next = q;
        }
        if (gone.items.len == 0) {
            var flat = true;
            for (out.items) |q| flat = flat and q.value == out.items[0].value;
            if (flat) return; // reads the same as before
        }
        if (gone.items.len > 0) _ = try a.apply(.{ .remove_auto_points = .{ .points = gone.items } });
        _ = try a.apply(.{ .add_auto_points = .{ .lane = pl.lane, .points = out.items } });
        if (next) |n| if (own.lastBefore(n.tick)) |pt| if (pt < hi and pt != n.tick) {
            const f: f64 = @as(f64, @floatFromInt(n.tick - hi)) / @as(f64, @floatFromInt(n.tick - pt));
            const nb: f32 = @floatCast(@as(f64, n.bend) * f);
            if (nb != n.bend) _ = try a.apply(.{ .set_auto_bend = .{ .point = n.id, .bend = nb } });
        };
    }
};

// ------------------------------------------------------------------ lanes between tracks

/// The parameter on track `dst` that plays the role `addr` plays on track `src` (D151 ↑/↓):
/// the track's own volume / pan / MIDI CC, or the same parameter of the device at the same
/// chain position when it is the same device (kind; a plug-in: the same plug-in). null = the
/// target track has no such parameter.
pub fn mapAddr(p: *const Project, addr: P.ParamAddr, src: Id, dst: Id) ?P.ParamAddr {
    if (src == dst) return addr;
    if (addr.owner == src) {
        const out: P.ParamAddr = .{ .owner = dst, .param = addr.param };
        return if (p.paramExists(out)) out else null;
    }
    const loc = p.findDevice(addr.owner) orelse return null;
    if (p.tracks.items[loc.track].id != src) return null;
    const dt = &p.tracks.items[p.trackIndex(dst) orelse return null];
    if (loc.device >= dt.devices.items.len) return null;
    const sd = p.tracks.items[loc.track].devices.items[loc.device];
    const dd = dt.devices.items[loc.device];
    if (sd.kind != dd.kind) return null;
    if (sd.kind == .plugin and (sd.plugin.format != dd.plugin.format or !std.mem.eql(u8, sd.plugin.uid.slice(), dd.plugin.uid.slice()))) return null;
    const out: P.ParamAddr = .{ .owner = dd.id, .param = addr.param };
    return if (p.paramExists(out)) out else null;
}

/// The normalised value of an unautomated parameter, where core knows it (track volume and pan,
/// the built-in M5 effects; the engine's `automation.fromReal` / `fx.toNorm`). null = only the
/// engine or the plug-in knows it.
pub fn baseOf(p: *const Project, addr: P.ParamAddr) ?f32 {
    if (p.trackIndex(addr.owner)) |ti| {
        const t = &p.tracks.items[ti];
        if (addr.param == P.params.track_gain) return if (t.gain_db <= -60) 0 else std.math.clamp((t.gain_db + 60) / 66, 0, 1);
        if (addr.param == P.params.track_pan) return std.math.clamp((t.pan + 1) / 2, 0, 1);
        return null;
    }
    const loc = p.findDevice(addr.owner) orelse return null;
    const d = p.tracks.items[loc.track].devices.items[loc.device];
    const k = P.fxKind(d.kind) orelse return null;
    const specs = P.fx.specs(k);
    if (addr.param >= specs.len) return null;
    return P.fx.toNorm(specs[addr.param], d.fx[addr.param]);
}

pub fn laneOf(p: *const Project, addr: P.ParamAddr) ?Id {
    for (p.tracks.items) |t| for (t.auto_lanes.items) |l| if (l.addr.eql(addr)) return l.id;
    return null;
}

fn hasPoints(p: *const Project, ti: usize, lane: Id) bool {
    for (p.tracks.items[ti].auto_points.items) |q| if (q.lane == lane) return true;
    return false;
}

/// D151: the automation of `tracks` inside `r` follows its material `delta` later and onto `to`
/// (one destination per track; empty = the same tracks). `copy`: the source stays (⌥-drag).
/// Lanes whose parameter the target track lacks stay where they are, untouched (and so do those
/// whose unautomated value on the target only the engine knows: a plug-in's, an EQ band's, a MIDI
/// CC's; see docs/tests/arr-moves/report.md). Returns how many lanes went along.
pub fn moveRange(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, to: []const Id, r: struct { start: Tick, end: Tick }, delta: Tick, copy: bool) !usize {
    const across = to.len == tracks.len and !std.mem.eql(Id, to, tracks);
    if (delta == 0 and !across) return 0;
    const Move = struct { src_lane: Id, dst_lane: Id, dst_track: Id, addr: P.ParamAddr, new: bool };
    var moves: std.ArrayList(Move) = .empty;
    defer moves.deinit(gpa);
    const p0 = a.project();
    for (tracks, 0..) |tid, k| {
        const ti = p0.trackIndex(tid) orelse continue;
        const dt = if (across) to[k] else tid;
        for (p0.tracks.items[ti].auto_lanes.items) |l| {
            if (!hasPoints(p0, ti, l.id)) continue; // nothing to carry
            const addr = mapAddr(p0, l.addr, tid, dt) orelse continue;
            if (laneOf(p0, addr)) |dl| {
                const dli = p0.findAutoLane(dl).?.track;
                if (dl == l.id or hasPoints(p0, dli, dl) or baseOf(p0, addr) != null)
                    try moves.append(gpa, .{ .src_lane = l.id, .dst_lane = dl, .dst_track = dt, .addr = addr, .new = false });
            } else if (baseOf(p0, addr) != null) try moves.append(gpa, .{ .src_lane = l.id, .dst_lane = none, .dst_track = dt, .addr = addr, .new = true });
        }
    }
    if (moves.items.len == 0) return 0;
    // every envelope is read before anything is written (a track can be both source and target)
    const srcs = try gpa.alloc(Env, moves.items.len);
    var n_src: usize = 0;
    defer {
        for (srcs[0..n_src]) |*e| e.deinit(gpa);
        gpa.free(srcs);
    }
    for (moves.items, 0..) |m, k| {
        srcs[k] = try Env.of(gpa, p0, m.src_lane, 0);
        n_src += 1;
    }
    var plans: std.ArrayList(Plan) = .empty;
    defer {
        for (plans.items) |*pl| pl.deinit(gpa);
        plans.deinit(gpa);
    }
    const planFor = struct {
        fn f(ps: *std.ArrayList(Plan), g: std.mem.Allocator, p: *const Project, lane: Id, base: f32) !*Plan {
            for (ps.items) |*pl| if (pl.lane == lane) return pl;
            var own = try Env.of(g, p, lane, base);
            errdefer own.deinit(g);
            try ps.append(g, .{ .lane = lane, .own = own });
            return &ps.items[ps.items.len - 1];
        }
    }.f;
    // new lanes first (their ids are needed), then: what left goes flat, what lands replaces
    for (moves.items) |*m| if (m.new) {
        m.dst_lane = (try a.apply(.{ .add_auto_lane = .{ .track = m.dst_track, .addr = m.addr } })).created;
    };
    const p = a.project();
    if (!copy) for (moves.items) |m| {
        const pl = try planFor(&plans, gpa, p, m.src_lane, 0);
        try pl.paint(gpa, r.start, r.end, .gap);
    };
    for (moves.items, 0..) |m, k| {
        const pl = try planFor(&plans, gpa, p, m.dst_lane, baseOf(p, m.addr) orelse 0);
        try pl.paint(gpa, r.start + delta, r.end + delta, .{ .env = .{ .e = &srcs[k], .shift = delta } });
    }
    for (plans.items) |*pl| try pl.apply(a, gpa);
    return moves.items.len;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const Q = time.ticks_per_quarter;

const TA = struct {
    gpa: std.mem.Allocator,
    p: *Project,
    h: *P.History,
    pub fn apply(s: TA, cmd: P.Command) !P.Applied {
        return s.h.do(s.gpa, s.p, cmd, 7);
    }
    pub fn project(s: TA) *const Project {
        return s.p;
    }
};

pub fn valueAt(p: *const Project, lane: Id, t: Tick) f32 {
    var e = Env.of(testing.allocator, p, lane, -1) catch unreachable;
    defer e.deinit(testing.allocator);
    return e.right(t);
}

fn near(x: f32, y: f32) bool {
    return @abs(x - y) < 1e-4;
}

test "D151 cut at the range edges: outside stays to the tick, inside moves exactly, the gap is a line; one undo step" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = t, .param = P.params.track_gain } } })).created;
    // a ramp 0 → 1 over 0..8 Q with a curved segment 8..12 Q down to 0.2, a step at 12 Q
    _ = try p.apply(gpa, .{ .add_auto_points = .{ .lane = lane, .points = &.{
        .{ .tick = 0, .value = 0 },     .{ .tick = 8 * Q, .value = 1 },  .{ .tick = 12 * Q, .value = 0.2, .bend = 0.6 },
        .{ .tick = 12 * Q, .value = 0.7 }, .{ .tick = 16 * Q, .value = 0.7 },
    } } });
    var before: [21]f32 = undefined;
    for (&before, 0..) |*v, k| v.* = valueAt(&p, lane, @as(Tick, @intCast(k)) * Q);
    const fine = struct {
        fn f(pp: *const Project, l: Id, t0: Tick) f32 {
            return valueAt(pp, l, t0);
        }
    }.f;
    var src_fine: [64]f32 = undefined; // 2..6 Q at 1/16 Q
    for (&src_fine, 0..) |*v, k| v.* = fine(&p, lane, 2 * Q + @as(Tick, @intCast(k)) * @divTrunc(Q, 16));
    var src_curve: [64]f32 = undefined; // 9..13 Q (cuts the curved segment and the step)
    for (&src_curve, 0..) |*v, k| v.* = fine(&p, lane, 9 * Q + @as(Tick, @intCast(k)) * @divTrunc(Q, 16));
    const mid_curve = valueAt(&p, lane, 8 * Q + Q / 2);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    // 1) 2..6 Q moves 1 Q later (overlapping its own source)
    try testing.expectEqual(@as(usize, 1), try moveRange(a, gpa, &.{t}, &.{}, .{ .start = 2 * Q, .end = 6 * Q }, Q, false));
    for (0..2) |k| try testing.expect(near(valueAt(&p, lane, @as(Tick, @intCast(k)) * Q), before[k])); // outside left
    for (7..21) |k| try testing.expect(near(valueAt(&p, lane, @as(Tick, @intCast(k)) * Q), before[k])); // outside right
    for (src_fine, 0..) |v, k| try testing.expect(near(valueAt(&p, lane, 3 * Q + @as(Tick, @intCast(k)) * @divTrunc(Q, 16)), v)); // moved, exact
    try testing.expect(near(valueAt(&p, lane, 2 * Q + Q / 2), before[2])); // the vacated 2..3 Q holds the edge value (a line between equal values)
    try testing.expect(near(valueAt(&p, lane, 7 * Q + Q / 2), (7.5 / 8.0))); // 7..8 Q still the original ramp (cut at 7 Q)
    try testing.expect(try h.undo(gpa, &p)); // one step
    for (&before, 0..) |v, k| try testing.expect(near(valueAt(&p, lane, @as(Tick, @intCast(k)) * Q), v));
    // 2) 9..13 Q (half a curve, the step) moves 6 Q later, far from itself: the curve stays exact
    _ = try moveRange(a, gpa, &.{t}, &.{}, .{ .start = 9 * Q, .end = 13 * Q }, 6 * Q, false);
    for (src_curve, 0..) |v, k| try testing.expect(near(valueAt(&p, lane, 15 * Q + @as(Tick, @intCast(k)) * @divTrunc(Q, 16)), v));
    for (0..9) |k| try testing.expect(near(valueAt(&p, lane, @as(Tick, @intCast(k)) * Q), before[k]));
    try testing.expect(near(valueAt(&p, lane, 8 * Q + Q / 2), mid_curve)); // 8..9 Q: the left of the cut curve, exact
    try testing.expect(near(valueAt(&p, lane, 13 * Q + Q / 2), 0.7)); // 13..15 Q: untouched (after the step)
}

test "D151 ↑/↓: volume automation goes to the target track's volume; a missing parameter stays" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("B") } })).created;
    _ = try p.apply(gpa, .{ .set_track_gain = .{ .track = t2, .db = -6 } });
    const l1 = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t1, .addr = .{ .owner = t1, .param = P.params.track_gain } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_points = .{ .lane = l1, .points = &.{ .{ .tick = 0, .value = 0.2 }, .{ .tick = 8 * Q, .value = 1 } } } });
    // a device param on A with no matching device on B: stays on A
    const dev = (try p.apply(gpa, .{ .add_device = .{ .track = t1, .kind = .saturator } })).created;
    const ld = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t1, .addr = .{ .owner = dev, .param = 0 } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_points = .{ .lane = ld, .points = &.{ .{ .tick = 0, .value = 0.1 }, .{ .tick = 8 * Q, .value = 0.9 } } } });
    const ld_before = valueAt(&p, ld, 3 * Q);
    const b0 = baseOf(&p, .{ .owner = t2, .param = P.params.track_gain }).?;
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    try testing.expectEqual(@as(usize, 1), try moveRange(a, gpa, &.{t1}, &.{t2}, .{ .start = 2 * Q, .end = 4 * Q }, 0, false));
    const l2 = laneOf(&p, .{ .owner = t2, .param = P.params.track_gain }).?;
    try testing.expect(near(valueAt(&p, l2, 0), b0)); // B's volume outside the range: its own value
    try testing.expect(near(valueAt(&p, l2, 6 * Q), b0));
    try testing.expect(near(valueAt(&p, l2, 3 * Q), 0.2 + 0.8 * 3.0 / 8.0)); // A's ramp landed
    try testing.expect(near(valueAt(&p, l1, 3 * Q), 0.2 + 0.8 * 3.0 / 8.0)); // A: the gap is the line 2..4 Q (same ramp here)
    try testing.expect(near(valueAt(&p, l1, 6 * Q), 0.2 + 0.8 * 6.0 / 8.0));
    try testing.expect(near(valueAt(&p, ld, 3 * Q), ld_before)); // no saturator on B: stays
    try testing.expect(try h.undo(gpa, &p));
    try testing.expect(laneOf(&p, .{ .owner = t2, .param = P.params.track_gain }) == null);
}
