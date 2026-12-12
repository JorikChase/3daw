//! Automation recording (D51, M3): with recording armed and the transport playing, a knob/fader
//! gesture (a UI drag = edits with one coalesce key; a plugin editor `ParamTouch` = begin/change/
//! end) writes points into the parameter's automation lane at the playhead: the lane is created
//! on the first point, points are thinned to ≤ 1 per 10 ms per lane (the last value of a gesture is
//! always written), and everything a gesture writes shares the gesture's coalesce key, so it is one
//! undo step. touch = write only while touching; latch = after the gesture, keep writing the last
//! value (thinned) until the transport stops.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");

const P = core.project;
const A = engine.automation;

pub const Mode = enum { touch, latch };

pub const Touch = struct { addr: P.ParamAddr, value: f32 };

/// The parameters a command changes, with their new normalised values (empty for other commands).
pub fn touches(p: *const P.Project, cmd: P.Command, out: *[8]Touch) []const Touch {
    var n: usize = 0;
    switch (cmd) {
        .set_track_gain => |a| {
            out[0] = .{ .addr = .{ .owner = a.track, .param = P.params.track_gain }, .value = A.fromReal(.gain_db, a.db) };
            n = 1;
        },
        .set_track_pan => |a| {
            out[0] = .{ .addr = .{ .owner = a.track, .param = P.params.track_pan }, .value = A.fromReal(.pan, a.pan) };
            n = 1;
        },
        .set_track_width => |a| {
            out[0] = .{ .addr = .{ .owner = a.track, .param = P.params.track_width }, .value = A.fromReal(.width, a.width) };
            n = 1;
        },
        .set_eq_band => |a| {
            const loc = p.findDevice(a.device) orelse return out[0..0];
            const old = p.tracks.items[loc.track].devices.items[loc.device].eq[a.band];
            const v = a.value;
            const fields = [_]struct { bool, u32, A.Field, f32 }{
                .{ old.on != v.on, P.params.eq_on, .eq_on, if (v.on) 1 else 0 },
                .{ old.freq_hz != v.freq_hz, P.params.eq_freq, .eq_freq, v.freq_hz },
                .{ old.gain_db != v.gain_db, P.params.eq_gain, .eq_gain, v.gain_db },
                .{ old.q != v.q, P.params.eq_q, .eq_q, v.q },
            };
            for (fields) |f| if (f[0]) {
                out[n] = .{ .addr = .{ .owner = a.device, .param = P.params.eq(a.band, f[1]) }, .value = A.fromReal(f[2], f[3]) };
                n += 1;
            };
        },
        .set_shape => |a| {
            const loc = p.findDevice(a.target) orelse return out[0..0];
            const d = &p.tracks.items[loc.track].devices.items[loc.device];
            if (d.kind != .shaper) return out[0..0];
            if (d.shape.depth != a.shape.depth) {
                out[n] = .{ .addr = .{ .owner = a.target, .param = P.params.shaper_depth }, .value = a.shape.depth };
                n += 1;
            }
            if (d.shape.phase != a.shape.phase) {
                out[n] = .{ .addr = .{ .owner = a.target, .param = P.params.shaper_phase }, .value = a.shape.phase };
                n += 1;
            }
        },
        else => {},
    }
    return out[0..n];
}

/// Owning track of a parameter (where its lane lives).
pub fn ownerTrack(p: *const P.Project, addr: P.ParamAddr) ?core.Id {
    if (p.trackIndex(addr.owner) != null) return addr.owner;
    const loc = p.findDevice(addr.owner) orelse return null;
    return p.tracks.items[loc.track].id;
}

pub fn laneOf(p: *const P.Project, addr: P.ParamAddr) ?core.Id {
    for (p.tracks.items) |t| for (t.auto_lanes.items) |l| if (l.addr.eql(addr)) return l.id;
    return null;
}

pub const max_live = 16;

pub const Recorder = struct {
    armed: bool = false,
    mode: Mode = .touch,
    /// The gesture in progress (coalesce key), its last activity and its touched params.
    key: u64 = 0,
    last_ns: i96 = 0,
    live: [max_live]Live = undefined,
    n_live: usize = 0,
    /// Latched params after a gesture ended (mode latch).
    latched: bool = false,

    pub const Live = struct {
        addr: P.ParamAddr,
        value: f32,
        /// Song sample of the last point written for it (thinning).
        last_x: i64 = std.math.minInt(i64),
        /// Value written at last_x (to know whether the final value still needs a point).
        written: f32 = -1,
    };

    pub fn find(r: *Recorder, addr: P.ParamAddr) ?*Live {
        for (r.live[0..r.n_live]) |*l| if (l.addr.eql(addr)) return l;
        return null;
    }

    pub fn track(r: *Recorder, addr: P.ParamAddr, value: f32) ?*Live {
        if (r.find(addr)) |l| {
            l.value = value;
            return l;
        }
        if (r.n_live == max_live) return null;
        r.live[r.n_live] = .{ .addr = addr, .value = value };
        r.n_live += 1;
        return &r.live[r.n_live - 1];
    }

    pub fn reset(r: *Recorder) void {
        r.n_live = 0;
        r.key = 0;
        r.latched = false;
    }
};

test "touches: which params a command changes" {
    const gpa = std.testing.allocator;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const eq = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .eq } })).created;
    var buf: [8]Touch = undefined;
    const g = touches(&p, .{ .set_track_gain = .{ .track = t, .db = 0 } }, &buf);
    try std.testing.expectEqual(@as(usize, 1), g.len);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0 / 11.0), g[0].value, 1e-5);
    var band = p.tracks.items[0].devices.items[0].eq[2];
    band.gain_db = 6;
    band.freq_hz = 2000;
    const e = touches(&p, .{ .set_eq_band = .{ .device = eq, .band = 2, .value = band } }, &buf);
    try std.testing.expectEqual(@as(usize, 2), e.len);
    try std.testing.expectEqual(P.params.eq(2, P.params.eq_freq), e[0].addr.param);
    try std.testing.expectEqual(t, ownerTrack(&p, e[0].addr).?);
}
