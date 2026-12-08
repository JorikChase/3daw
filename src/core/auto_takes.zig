//! Take lanes from loop recording and automation editing in batches (D31, D69, D75 groundwork),
//! as `core.Command`s like everything else (one undo step each, MCP tools generated from them,
//! synced by the collab layer through the project diff).
//!
//! Takes
//! - `add_loop_takes`: a loop-recorded file becomes one clip per pass. Every pass but the last
//!   goes on its own new take lane ("Take n"); the last pass is the main playlist's clip (what
//!   plays, Live 12 / Pro Tools loop recording). Passes are cut at the loop end and start again
//!   at the loop start; a take that never reached the loop end stays one clip.
//! - `flatten_takes`: keep the comped main playlist, remove every take lane of the track (Pro
//!   Tools "delete unused playlists" after comping; Live's "flatten" of a comp).
//!
//! Automation
//! - `AutoShape` per point = the shape of the segment that ends there (D31): curve (exponential
//!   bend, the tension), S-curve (the bend mirrored round the middle), step (four even stairs)
//!   and hold (flat, jumps at the point).
//! - Batches: `add_auto_points` (pencil/draw, paste), `edit_auto_points` (move/stretch a
//!   selection, lock-to-clips follow), `remove_auto_points`; all checked before anything changes.
const std = @import("std");
const P = @import("project.zig");
const time = @import("time.zig");

const Id = P.Id;
const Tick = time.Tick;
const Project = P.Project;
const none = P.none;

pub const AutoShape = enum(u8) { curve, s_curve, step, hold };

pub const max_batch = 1 << 16;

/// Segment value between `a` and `b` (normalised) at `u` ∈ [0, 1], shaped by the point that
/// ends the segment. Shared by the engine (playback) and the UI (drawing).
pub fn segment(a: f32, b: f32, u: f32, bend: f32, shape: AutoShape) f32 {
    const k: f32 = switch (shape) {
        .curve => bendCurve(u, bend),
        .s_curve => if (u < 0.5) 0.5 * bendCurve(u * 2, bend) else 1 - 0.5 * bendCurve((1 - u) * 2, bend),
        .step => @min(1, @floor(u * 4) / 3),
        .hold => if (u >= 1) 1 else 0,
    };
    return a + (b - a) * k;
}

/// The bend curve of shapes and automation (exponential; 0 = linear), the same maths as
/// `dsp.shaper.bendCurve`.
pub fn bendCurve(t: f32, bend: f32) f32 {
    if (@abs(bend) < 1e-6) return t;
    const k: f64 = @as(f64, bend) * 6.0;
    return @floatCast((@exp(k * t) - 1.0) / (@exp(k) - 1.0));
}

pub const NewAutoPoint = struct { tick: Tick, value: f32, bend: f32 = 0, shape: AutoShape = .curve };
pub const AutoEdit = struct { point: Id, tick: Tick, value: f32 };

pub const cmd = struct {
    /// New points on `lane` (pencil, paste); ids are consecutive, `created` = the first.
    pub const AddAutoPoints = struct {
        lane: Id,
        points: []const NewAutoPoint,
        /// Remove the lane's points in [from, to) first (drawing over a range replaces it).
        replace_from: Tick = 0,
        replace_to: Tick = 0,
        pub const docs = .{ .lane = "Automation lane id.", .points = "{tick, value 0..1, bend -1..1, shape curve|s_curve|step|hold}.", .replace_from = "With replace_to > replace_from: the lane's points in [from, to) are removed first (pencil over a range).", .replace_to = "End of the replaced range (ticks)." };
    };
    /// Absolute tick/value per point (move, stretch, nudge a selection), checked first.
    pub const EditAutoPoints = struct {
        edits: []const AutoEdit,
        pub const docs = .{ .edits = "{point, tick ≥ 0, value 0..1} per point." };
    };
    pub const RemoveAutoPoints = struct { points: []const Id };
    pub const SetAutoShape = struct {
        point: Id,
        shape: AutoShape,
        pub const docs = .{ .shape = "Shape of the segment ending at the point: curve (bend = tension), s_curve, step, hold." };
    };
    pub const AddLoopTakes = struct {
        track: Id,
        media: P.MediaId,
        /// Where the take started (ticks) and how long the whole file is (ticks).
        start: Tick,
        length: Tick,
        loop_start: Tick,
        loop_end: Tick,
        name: P.Name = .{},
        pub const docs = .{ .track = "Track the take was recorded on.", .media = "The recorded file (media id).", .start = "Timeline tick where recording started.", .length = "Length of the whole file in ticks.", .loop_start = "Loop start (ticks).", .loop_end = "Loop end (ticks, > loop_start)." };
    };
    pub const FlattenTakes = struct {
        track: Id,
        pub const docs = .{ .track = "Track: keeps the main playlist (the comp), removes its take lanes and their clips." };
    };
};

/// One pass of a loop recording: where it sits on the timeline and where it starts in the file.
pub const Pass = struct { start: Tick, length: Tick, file_offset: Tick };

/// Cut a loop-recorded take into passes (pure; at most `out.len`).
pub fn passes(start: Tick, length: Tick, loop_start: Tick, loop_end: Tick, out: []Pass) []Pass {
    if (length <= 0) return out[0..0];
    if (loop_end <= loop_start or start >= loop_end or start + length <= loop_end) {
        out[0] = .{ .start = start, .length = length, .file_offset = 0 };
        return out[0..1];
    }
    var n: usize = 0;
    var off: Tick = 0;
    var t0 = start;
    while (off < length and n < out.len) {
        const end = if (t0 < loop_end) loop_end else t0 + (length - off);
        const len = @min(end - t0, length - off);
        out[n] = .{ .start = t0, .length = len, .file_offset = off };
        n += 1;
        off += len;
        t0 = loop_start;
    }
    // a last pass shorter than a 16th is a stop mid-flick: fold it away
    if (n > 1 and out[n - 1].length < @divTrunc(time.ticks_per_quarter, 4)) n -= 1;
    return out[0..n];
}

fn lanePoints(p: *Project, lane: Id) ?*std.ArrayList(P.AutoPoint) {
    const loc = p.findAutoLane(lane) orelse return null;
    return &p.tracks.items[loc.track].auto_points;
}

fn unit(v: f32) bool {
    return v >= 0 and v <= 1;
}

pub fn apply(p: *Project, gpa: std.mem.Allocator, c: P.Command) P.ApplyError!P.Applied {
    var out: P.Applied = .{};
    switch (c) {
        .add_auto_points => |a| {
            const pts = lanePoints(p, a.lane) orelse return error.NotFound;
            if (a.points.len == 0 or a.points.len > max_batch) return error.BadValue;
            for (a.points) |q| if (!unit(q.value) or q.tick < 0 or !(q.bend >= -1 and q.bend <= 1)) return error.BadValue;
            if (a.replace_to > a.replace_from) {
                var i: usize = 0;
                while (i < pts.items.len) {
                    const q = pts.items[i];
                    if (q.lane == a.lane and q.tick >= a.replace_from and q.tick < a.replace_to) _ = pts.orderedRemove(i) else i += 1;
                }
            }
            try pts.ensureUnusedCapacity(gpa, a.points.len);
            out.created = p.next_id;
            for (a.points) |q| {
                pts.appendAssumeCapacity(.{ .id = p.next_id, .lane = a.lane, .tick = q.tick, .value = q.value, .bend = q.bend, .shape = q.shape });
                p.next_id += 1;
            }
        },
        .edit_auto_points => |a| {
            if (a.edits.len == 0 or a.edits.len > max_batch) return error.BadValue;
            for (a.edits) |e| {
                if (!unit(e.value) or e.tick < 0) return error.BadValue;
                _ = p.findAutoPoint(e.point) orelse return error.NotFound;
            }
            for (a.edits) |e| {
                const l = p.findAutoPoint(e.point).?;
                const q = &p.tracks.items[l.track].auto_points.items[l.index];
                q.tick = e.tick;
                q.value = e.value;
            }
        },
        .remove_auto_points => |a| {
            if (a.points.len == 0 or a.points.len > max_batch) return error.BadValue;
            for (a.points) |id| _ = p.findAutoPoint(id) orelse return error.NotFound;
            for (a.points) |id| {
                const l = p.findAutoPoint(id) orelse continue; // listed twice
                _ = p.tracks.items[l.track].auto_points.orderedRemove(l.index);
            }
        },
        .set_auto_shape => |a| {
            const l = p.findAutoPoint(a.point) orelse return error.NotFound;
            p.tracks.items[l.track].auto_points.items[l.index].shape = a.shape;
        },
        .add_loop_takes => |a| {
            if (a.length <= 0) return error.BadValue;
            _ = p.findTrack(a.track) orelse return error.NotFound;
            const m = p.findMedia(a.media) orelse return error.NotFound;
            // everything is checked before anything changes (no half-made takes on error)
            if (a.start < 0) return error.BadValue;
            const need = time.tickToSample(a.length, p.tempo_bpm, m.sample_rate);
            if (need > @as(f64, @floatFromInt(m.frames)) + 1) return error.BadValue;
            var buf: [256]Pass = undefined;
            const ps = passes(a.start, a.length, a.loop_start, a.loop_end, &buf);
            if (ps.len > 1 and (p.findTrack(a.track).?.playlists.items.len + ps.len - 1) > 64) return error.BadValue;
            for (ps, 0..) |ps_, k| {
                const frames: u64 = @intFromFloat(@max(0, @round(time.tickToSample(ps_.file_offset, p.tempo_bpm, m.sample_rate))));
                var nb: [48]u8 = undefined;
                const nm = if (ps.len == 1) a.name else P.Name.from(std.fmt.bufPrint(&nb, "{s} {d}", .{ if (a.name.len > 0) a.name.slice() else "Take", k + 1 }) catch "Take");
                const clip = (try p.apply(gpa, .{ .add_clip = .{ .track = a.track, .media = a.media, .start = ps_.start, .length = ps_.length, .offset = frames, .name = nm } })).created;
                if (out.created == 0 or k + 1 == ps.len) out.created = clip;
                if (k + 1 < ps.len) { // earlier passes: one take lane each
                    var lb: [32]u8 = undefined;
                    const pl = (try p.apply(gpa, .{ .add_playlist = .{ .track = a.track, .name = P.Name.from(std.fmt.bufPrint(&lb, "Take {d}", .{k + 1}) catch "Take") } })).created;
                    _ = try p.apply(gpa, .{ .set_clip_lane = .{ .clip = clip, .lane = pl } });
                }
            }
            if (ps.len > 1) _ = try p.apply(gpa, .{ .set_track_lanes_shown = .{ .track = a.track, .on = true } });
        },
        .flatten_takes => |a| {
            const t = p.findTrack(a.track) orelse return error.NotFound;
            while (t.playlists.items.len > 0) {
                const id = t.playlists.items[t.playlists.items.len - 1].id;
                _ = try p.apply(gpa, .{ .remove_playlist = .{ .playlist = id } });
            }
            t.show_lanes = false;
        },
        else => unreachable,
    }
    return out;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const tpq = time.ticks_per_quarter;

test "loop passes: cut at the loop end, restart at the loop start, short tail folded" {
    var buf: [8]Pass = undefined;
    const bar = 4 * tpq;
    // started 1 bar before a 4-bar loop at bar 2, recorded 1 + 4 + 4 + 2 bars
    const ps = passes(bar, 15 * bar, 2 * bar, 6 * bar, &buf); // 1 bar pre-roll + 4 + 4 + 4 + 2
    try testing.expectEqual(@as(usize, 4), ps.len);
    try testing.expectEqual(Pass{ .start = bar, .length = 5 * bar, .file_offset = 0 }, ps[0]);
    try testing.expectEqual(Pass{ .start = 2 * bar, .length = 4 * bar, .file_offset = 5 * bar }, ps[1]);
    try testing.expectEqual(Pass{ .start = 2 * bar, .length = 2 * bar, .file_offset = 13 * bar }, ps[3]);
    // no loop crossing: one clip
    try testing.expectEqual(@as(usize, 1), passes(bar, 2 * bar, 2 * bar, 6 * bar, &buf).len);
    // a flick past the loop end folds away
    try testing.expectEqual(@as(usize, 1), passes(2 * bar, 4 * bar + 10, 2 * bar, 6 * bar, &buf).len);
}

test "segment shapes: curve, S, step, hold" {
    try testing.expectApproxEqAbs(@as(f32, 0.5), segment(0, 1, 0.5, 0, .curve), 1e-6);
    try testing.expect(segment(0, 1, 0.5, 0.6, .curve) < 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), segment(0, 1, 0.5, 0.6, .s_curve), 1e-6);
    try testing.expect(segment(0, 1, 0.25, 0.6, .s_curve) < 0.25);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), segment(0, 1, 0.3, 0, .step), 1e-6);
    try testing.expectEqual(@as(f32, 0.2), segment(0.2, 0.8, 0.99, 0, .hold));
}

test "add_loop_takes: earlier passes on take lanes, the last on the main playlist; flatten keeps the comp" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const bar = 4 * tpq;
    const m = try p.addMedia(gpa, "media/rec.wav", 48_000, 1, 48_000 * 60);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("Vox") } })).created;
    const last = (try p.apply(gpa, .{ .add_loop_takes = .{ .track = t, .media = m, .start = 2 * bar, .length = 12 * bar, .loop_start = 2 * bar, .loop_end = 6 * bar } })).created;
    const tr = p.findTrack(t).?;
    try testing.expectEqual(@as(usize, 2), tr.playlists.items.len);
    try testing.expectEqual(@as(usize, 3), tr.clips.items.len);
    try testing.expect(tr.show_lanes);
    var main_clip: ?P.Clip = null;
    for (tr.clips.items) |c| if (c.lane == none) {
        main_clip = c;
    };
    try testing.expectEqual(last, main_clip.?.id);
    try testing.expectEqual(@as(Tick, 2 * bar), main_clip.?.start);
    // the third pass reads 8 bars into the file (2 s per bar at 120 BPM, 48 kHz)
    try testing.expectEqual(@as(u64, 8 * 2 * 48_000), main_clip.?.offset);
    // a take longer than its file is refused without leaving lanes behind
    const lanes0 = p.findTrack(t).?.playlists.items.len;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_loop_takes = .{ .track = t, .media = m, .start = 0, .length = 40 * bar, .loop_start = 0, .loop_end = 4 * bar } }));
    try testing.expectEqual(lanes0, p.findTrack(t).?.playlists.items.len);
    // comp the first take's second bar into the main playlist, then flatten
    _ = try p.apply(gpa, .{ .comp_playlist = .{ .playlist = tr.playlists.items[0].id, .start = 3 * bar, .end = 4 * bar } });
    _ = try p.apply(gpa, .{ .flatten_takes = .{ .track = t } });
    const tr2 = p.findTrack(t).?;
    try testing.expectEqual(@as(usize, 0), tr2.playlists.items.len);
    for (tr2.clips.items) |c| try testing.expectEqual(none, c.lane);
    try testing.expect(tr2.clips.items.len >= 2); // the comp's pieces stay
}

test "automation batches: add (replacing a range), edit, remove, shape" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = t, .param = P.params.track_gain } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 100, .value = 0.5 } });
    const pts = [_]NewAutoPoint{ .{ .tick = 0, .value = 0.1 }, .{ .tick = 50, .value = 0.9, .shape = .step }, .{ .tick = 200, .value = 0.3, .bend = 0.4 } };
    const first = (try p.apply(gpa, .{ .add_auto_points = .{ .lane = lane, .points = &pts, .replace_from = 0, .replace_to = 150 } })).created;
    const tr = p.findTrack(t).?;
    try testing.expectEqual(@as(usize, 3), tr.auto_points.items.len); // the point at 100 was replaced
    try testing.expectEqual(AutoShape.step, tr.auto_points.items[1].shape);
    const edits = [_]AutoEdit{ .{ .point = first, .tick = 10, .value = 0.2 }, .{ .point = first + 1, .tick = 60, .value = 1 } };
    _ = try p.apply(gpa, .{ .edit_auto_points = .{ .edits = &edits } });
    try testing.expectEqual(@as(Tick, 60), p.findTrack(t).?.auto_points.items[1].tick);
    // a bad value changes nothing
    const bad = [_]AutoEdit{ .{ .point = first, .tick = 0, .value = 0.4 }, .{ .point = first + 1, .tick = 0, .value = 2 } };
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .edit_auto_points = .{ .edits = &bad } }));
    try testing.expectEqual(@as(Tick, 10), p.findTrack(t).?.auto_points.items[0].tick);
    _ = try p.apply(gpa, .{ .set_auto_shape = .{ .point = first + 2, .shape = .hold } });
    const ids = [_]Id{ first, first + 1 };
    _ = try p.apply(gpa, .{ .remove_auto_points = .{ .points = &ids } });
    try testing.expectEqual(@as(usize, 1), p.findTrack(t).?.auto_points.items.len);
    try testing.expectEqual(AutoShape.hold, p.findTrack(t).?.auto_points.items[0].shape);
}
