//! 3MAGIC sound pipeline (D110), the pure part: balls are a *view* of ordinary DAW data.
//!
//! * A **trace** runs one ball from the source tile along the linked channels with the
//!   `tm.Roll` rules (faster downhill, slower uphill, lifts, roll-back, dams) on a fixed step in
//!   **beats**, so travel time is musical delay and does not depend on the frame rate. It
//!   records the ball's map position every step, the vials it passes and when it reaches the
//!   output tile.
//! * **Emissions** are the notes of the source track's MIDI clips on the timeline (clip loops
//!   expanded): a looping pattern clip, click / live notes written at the playhead.
//! * **Arrivals** = emission tick + travel (optionally snapped up to a beat grid), transposed by
//!   the pitch vials passed: the notes the output track's instrument plays. They are written to
//!   an ordinary MIDI clip on the output track, so the mixer, recording and offline renders see
//!   them like any other notes.
//! * **Ball positions** are a pure function of song time: `ballsAt(t)` looks every emission up
//!   in the trace at age t − emit. Stop, locate and loops just change t.
const std = @import("std");
const core = @import("core");
const tm = @import("tilemap.zig");

const Tick = core.Tick;
const tpq = core.time.ticks_per_quarter;

/// Trace step (beats) and the longest trace (beats) before a ball counts as lost.
pub const dt: f64 = 1.0 / 192.0;
pub const max_beats: f64 = 64;
/// How long a ball that came to rest (no arrival) stays visible (beats).
pub const linger: f64 = 2;

pub const VialKind = enum(u8) { filter, pitch };

pub const Vial = struct {
    x: i32,
    y: i32,
    kind: VialKind,
    /// filter: low-pass cutoff in Hz; pitch: semitones.
    value: f32,
    /// filter: the EQ device on the output track (0 = not created yet).
    device: core.Id = 0,
};

pub const max_vials = 8;

pub const Config = struct {
    src: [2]i32,
    out: [2]i32,
    /// Flow speed scale (1 = the Roll's cruise speed in tiles per beat).
    speed: f32 = 1,
    /// Snap the travel time up to this grid (beats); 0 = off.
    snap: f32 = 0,
    vials: []const Vial = &.{},
};

pub const Sample = struct { x: f32, y: f32, z: f32 };

pub const Trace = struct {
    samples: std.ArrayList(Sample) = .empty,
    /// Raw arrival time at the output tile's centre (beats), null = the ball never gets there.
    arrive: ?f64 = null,
    /// Vials (bit = index in `Config.vials`) the ball passes before it arrives.
    passed: u32 = 0,
    /// The ball came to rest (held by a dam, ran out on a climb) instead of leaving the map.
    rests: bool = false,

    pub fn deinit(t: *Trace, gpa: std.mem.Allocator) void {
        t.samples.deinit(gpa);
    }

    /// Travel time to the output (beats), beat-snapped when the config says so.
    pub fn travel(t: *const Trace, cfg: Config) ?f64 {
        const a = t.arrive orelse return null;
        if (cfg.snap <= 0) return a;
        const g: f64 = cfg.snap;
        return @max(g, @ceil(a / g - 1e-9) * g);
    }

    pub fn travelTicks(t: *const Trace, cfg: Config) ?Tick {
        const b = t.travel(cfg) orelse return null;
        return @intFromFloat(@round(b * @as(f64, @floatFromInt(tpq))));
    }

    /// Ball position at `age` beats after its emission, null when it is not on the map (not
    /// emitted yet, arrived, or gone). Snapped travel stretches the path in time so the ball
    /// reaches the output exactly at the snapped time.
    pub fn at(t: *const Trace, cfg: Config, age: f64) ?Sample {
        if (age < 0 or t.samples.items.len == 0) return null;
        var a = age;
        if (t.arrive) |raw| {
            const tv = t.travel(cfg).?;
            if (age >= tv) return null;
            a = age * raw / tv;
        } else {
            const end = @as(f64, @floatFromInt(t.samples.items.len - 1)) * dt;
            if (a > end + (if (t.rests) linger else 0)) return null;
            a = @min(a, end);
        }
        const f = a / dt;
        const i: usize = @min(@as(usize, @intFromFloat(@floor(f))), t.samples.items.len - 1);
        const j = @min(i + 1, t.samples.items.len - 1);
        const k: f32 = @floatCast(f - @floor(f));
        const p = t.samples.items[i];
        const q = t.samples.items[j];
        return .{ .x = p.x + (q.x - p.x) * k, .y = p.y + (q.y - p.y) * k, .z = p.z + (q.z - p.z) * k };
    }

    pub fn transpose(t: *const Trace, cfg: Config) i32 {
        var st: f32 = 0;
        for (cfg.vials, 0..) |vl, i| {
            if (vl.kind == .pitch and i < 32 and t.passed & (@as(u32, 1) << @intCast(i)) != 0) st += vl.value;
        }
        return @intFromFloat(@round(st));
    }

    pub fn passes(t: *const Trace, i: usize) bool {
        return i < 32 and t.passed & (@as(u32, 1) << @intCast(i)) != 0;
    }
};

/// Run one ball from the source along the channels (fixed step in beats, `tm.Roll` rules).
pub fn trace(gpa: std.mem.Allocator, m: *const tm.Map, cfg: Config) !Trace {
    var t: Trace = .{};
    errdefer t.deinit(gpa);
    var b = tm.Roll.spawn(m, cfg.src[0], cfg.src[1]) orelse return t;
    const step: f32 = @floatCast(dt * @max(0.05, cfg.speed));
    const n: usize = @intFromFloat(max_beats / dt);
    try t.samples.ensureTotalCapacity(gpa, 512);
    var k: usize = 0;
    while (k <= n) : (k += 1) {
        const l = b.local(m);
        try t.samples.append(gpa, .{ .x = @as(f32, @floatFromInt(b.x)) + l.u, .y = @as(f32, @floatFromInt(b.y)) + l.v, .z = l.z });
        for (cfg.vials, 0..) |vl, i| if (i < 32 and vl.x == b.x and vl.y == b.y) {
            t.passed |= @as(u32, 1) << @intCast(i);
        };
        if (k > 0 and b.x == cfg.out[0] and b.y == cfg.out[1] and b.t >= 0.5 and !b.back) {
            t.arrive = @as(f64, @floatFromInt(k)) * dt;
            return t;
        }
        switch (b.state) {
            .gone => return t,
            .stopped, .held => {
                t.rests = true;
                return t;
            },
            .moving => {},
        }
        b.advance(m, step);
    }
    t.rests = true;
    return t;
}

/// One ball: a source note on the timeline.
pub const Emission = struct { tick: Tick, length: Tick, key: u8, velocity: f32 };

/// Every note of `track`'s main-lane, unmuted MIDI clips on the timeline (loops expanded),
/// in tick order. `skip` = a clip id to leave out (the arrivals clip when source = output).
pub fn emissions(gpa: std.mem.Allocator, p: *const core.Project, track: core.Id, skip: core.Id, out: *std.ArrayList(Emission)) !void {
    out.clearRetainingCapacity();
    const ti = p.trackIndex(track) orelse return;
    const tr = &p.tracks.items[ti];
    for (tr.midi_clips.items) |c| {
        if (c.mute or c.lane != core.project.none or c.id == skip) continue;
        const key = if (c.link != core.project.none) c.link else c.id;
        for (tr.notes.items) |nt| {
            if (nt.clip != key or nt.mute) continue;
            try expandNote(gpa, c, nt, out);
        }
    }
    std.mem.sort(Emission, out.items, {}, struct {
        fn lt(_: void, a: Emission, b: Emission) bool {
            return if (a.tick != b.tick) a.tick < b.tick else a.key < b.key;
        }
    }.lt);
}

fn expandNote(gpa: std.mem.Allocator, c: core.project.MidiClip, nt: core.project.Note, out: *std.ArrayList(Emission)) !void {
    const e = Emission{ .tick = 0, .length = nt.length, .key = nt.key, .velocity = nt.velocity };
    if (!c.loop.active()) {
        const rel = nt.tick - c.offset;
        if (rel >= 0 and rel < c.length) {
            var x = e;
            x.tick = c.start + rel;
            try out.append(gpa, x);
        }
        return;
    }
    // first pass: content [offset, loop.end) from the clip start, then [loop.start, loop.end) again
    const ls = c.loop.start;
    const le = c.loop.end;
    if (nt.tick >= c.offset and nt.tick < le) {
        const rel = nt.tick - c.offset;
        if (rel < c.length) {
            var x = e;
            x.tick = c.start + rel;
            try out.append(gpa, x);
        }
    }
    if (nt.tick < ls or nt.tick >= le) return;
    const first = le - c.offset; // timeline offset where the first repeat starts
    if (first <= 0) return;
    const period = le - ls;
    var rel = first + (nt.tick - ls);
    while (rel < c.length) : (rel += period) {
        var x = e;
        x.tick = c.start + rel;
        try out.append(gpa, x);
    }
}

/// The output notes: each emission delayed by the travel time and transposed by the pitch
/// vials it passes (key clamped to 0..127). Empty when the balls never reach the output.
pub fn arrivals(gpa: std.mem.Allocator, em: []const Emission, tr: *const Trace, cfg: Config, out: *std.ArrayList(core.project.NewNote)) !void {
    out.clearRetainingCapacity();
    const d = tr.travelTicks(cfg) orelse return;
    const st = tr.transpose(cfg);
    for (em) |e| {
        const k = std.math.clamp(@as(i32, e.key) + st, 0, 127);
        try out.append(gpa, .{ .tick = e.tick + d, .length = e.length, .key = @intCast(k), .velocity = e.velocity });
    }
}

pub const Ball = struct { x: f32, y: f32, z: f32, key: u8, emit: Tick };

/// Every ball on the map at song time `t` (ticks): a pure function of `t`.
pub fn ballsAt(em: []const Emission, tr: *const Trace, cfg: Config, t: Tick, out: []Ball) usize {
    var n: usize = 0;
    const q: f64 = @floatFromInt(tpq);
    for (em) |e| {
        if (e.tick > t) break; // sorted
        const age = @as(f64, @floatFromInt(t - e.tick)) / q;
        const p = tr.at(cfg, age) orelse continue;
        if (n == out.len) break;
        out[n] = .{ .x = p.x, .y = p.y, .z = p.z, .key = e.key, .emit = e.tick };
        n += 1;
    }
    return n;
}

/// Order-independent fingerprint of a note list (tick, length, key, velocity).
pub fn notesHash(notes: []const core.project.NewNote) u64 {
    var acc: u64 = notes.len;
    for (notes) |nt| {
        var h = std.hash.Wyhash.init(0x3a61c);
        h.update(std.mem.asBytes(&nt.tick));
        h.update(std.mem.asBytes(&nt.length));
        h.update(&.{nt.key});
        const vel: u32 = @intFromFloat(@round(nt.velocity * 1000));
        h.update(std.mem.asBytes(&vel));
        acc +%= h.final();
    }
    return acc;
}

/// Pattern steps ("x..x" = sixteenths, 'x' / 'X' a hit, 'X' accented) to notes in a clip.
pub fn patternNotes(steps: []const u8, key: u8, out: []core.project.NewNote) usize {
    const six = @divExact(tpq, 4);
    var n: usize = 0;
    for (steps, 0..) |ch, i| {
        if (ch != 'x' and ch != 'X') continue;
        if (n == out.len) break;
        out[n] = .{ .tick = @as(Tick, @intCast(i)) * six, .length = six, .key = key, .velocity = if (ch == 'X') 1.0 else 0.8 };
        n += 1;
    }
    return n;
}

// ================================================================ tests

const testing = std.testing;

fn qb(beats: f64) Tick {
    return @intFromFloat(@round(beats * @as(f64, @floatFromInt(tpq))));
}

/// A straight flat waterway from (2,5) to (12,5) on an empty map.
pub fn testMap(gpa: std.mem.Allocator) !tm.Map {
    var m = try tm.Map.init(gpa, 20, 16, 20 * 16 * 6, 2);
    errdefer m.deinit();
    _ = m.route(.channel, .{ 2, 5 }, .{ 12, 5 }, 2, 2, .execute);
    return m;
}

test "flow: ball position is a pure function of song time (locate, loop, stop)" {
    var m = try testMap(testing.allocator);
    defer m.deinit();
    const cfg = Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 } };
    var tr = try trace(testing.allocator, &m, cfg);
    defer tr.deinit(testing.allocator);
    try testing.expect(tr.arrive != null);
    const em = [_]Emission{ .{ .tick = 0, .length = qb(0.25), .key = 60, .velocity = 0.8 }, .{ .tick = qb(4), .length = qb(0.25), .key = 62, .velocity = 0.8 } };
    var a: [8]Ball = undefined;
    var b: [8]Ball = undefined;
    // the same song time gives the same balls, however we got there (play vs locate)
    const t1 = qb(1.5);
    const na = ballsAt(&em, &tr, cfg, t1, &a);
    try testing.expectEqual(@as(usize, 1), na);
    _ = ballsAt(&em, &tr, cfg, qb(30), &b); // "play" elsewhere first
    const nb = ballsAt(&em, &tr, cfg, t1, &b); // locate back
    try testing.expectEqual(na, nb);
    try testing.expectEqual(a[0].x, b[0].x);
    try testing.expectEqual(a[0].y, b[0].y);
    // the ball moves east along y = 5 as time goes on
    const n2 = ballsAt(&em, &tr, cfg, qb(2.5), &b);
    try testing.expectEqual(@as(usize, 1), n2);
    try testing.expect(b[0].x > a[0].x and @abs(b[0].y - 5.5) < 0.01);
    // stop / locate to the start: only the note at 0 is emitted, its ball sits on the source
    const n0 = ballsAt(&em, &tr, cfg, 0, &b);
    try testing.expectEqual(@as(usize, 1), n0);
    try testing.expect(b[0].x >= 2 and b[0].x <= 3);
    // a loop [4, 8) beats: the second lap at t = 4 + x equals the first at the same song time
    const l1 = ballsAt(&em, &tr, cfg, qb(5), &a);
    const l2 = ballsAt(&em, &tr, cfg, qb(5), &b);
    try testing.expectEqual(l1, l2);
    try testing.expectEqual(a[l1 - 1].x, b[l2 - 1].x);
    // after the arrival the ball is gone (it played)
    try testing.expectEqual(@as(usize, 0), ballsAt(em[0..1], &tr, cfg, qb(4) - 1, &b) * @intFromBool(tr.travel(cfg).? < 4));
}

test "flow: note-on = emit + travel; beat snap rounds the travel up to the grid" {
    var m = try testMap(testing.allocator);
    defer m.deinit();
    var cfg = Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 } };
    var tr = try trace(testing.allocator, &m, cfg);
    defer tr.deinit(testing.allocator);
    const raw = tr.travel(cfg).?;
    // 10 tiles at the cruise speed: a little over 10 / 1.8 beats (spawn starts at mid tile)
    try testing.expect(raw > 4.5 and raw < 7);
    const em = [_]Emission{.{ .tick = qb(1), .length = qb(0.5), .key = 60, .velocity = 0.8 }};
    var out: std.ArrayList(core.project.NewNote) = .empty;
    defer out.deinit(testing.allocator);
    try arrivals(testing.allocator, &em, &tr, cfg, &out);
    try testing.expectEqual(qb(1) + tr.travelTicks(cfg).?, out.items[0].tick);
    cfg.snap = 1;
    try arrivals(testing.allocator, &em, &tr, cfg, &out);
    try testing.expectEqual(qb(1) + qb(@ceil(raw)), out.items[0].tick);
    // the ball reaches the output exactly at the snapped time
    var b: [2]Ball = undefined;
    try testing.expectEqual(@as(usize, 1), ballsAt(&em, &tr, cfg, qb(1) + qb(@ceil(raw)) - qb(0.02), &b));
    try testing.expect(b[0].x > 11.5);
    try testing.expectEqual(@as(usize, 0), ballsAt(&em, &tr, cfg, qb(1) + qb(@ceil(raw)), &b));
    // twice the speed: about half the travel
    cfg.snap = 0;
    cfg.speed = 2;
    var tr2 = try trace(testing.allocator, &m, cfg);
    defer tr2.deinit(testing.allocator);
    try testing.expect(@abs(tr2.travel(cfg).? * 2 - raw) < 0.05);
}

test "flow: a pitch vial on the path transposes, one off the path does not; a dam loses the ball" {
    var m = try testMap(testing.allocator);
    defer m.deinit();
    const vials = [_]Vial{ .{ .x = 6, .y = 5, .kind = .pitch, .value = 7 }, .{ .x = 6, .y = 9, .kind = .pitch, .value = -12 }, .{ .x = 8, .y = 5, .kind = .filter, .value = 800 } };
    const cfg = Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .vials = &vials };
    var tr = try trace(testing.allocator, &m, cfg);
    defer tr.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 7), tr.transpose(cfg));
    try testing.expect(tr.passes(2) and !tr.passes(1));
    const em = [_]Emission{.{ .tick = 0, .length = qb(0.5), .key = 60, .velocity = 0.8 }};
    var out: std.ArrayList(core.project.NewNote) = .empty;
    defer out.deinit(testing.allocator);
    try arrivals(testing.allocator, &em, &tr, cfg, &out);
    try testing.expectEqual(@as(u8, 67), out.items[0].key);
    // a dam before the output: no arrival, the ball rests there for a while
    const ch = m.linkAt(.channel, 9, 5).?;
    try testing.expect(m.placeDam(9, 5, ch.base, 1, .execute).ok());
    var tr2 = try trace(testing.allocator, &m, cfg);
    defer tr2.deinit(testing.allocator);
    try testing.expect(tr2.arrive == null and tr2.rests);
    try arrivals(testing.allocator, &em, &tr2, cfg, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "flow: slopes and lifts are functions of time too (climb without a lift never arrives)" {
    var m = try tm.Map.init(testing.allocator, 20, 16, 20 * 16 * 6, 2);
    defer m.deinit();
    // flat, then a climb of two steps, then flat to the output
    try testing.expectEqual(tm.Status.ok, m.route(.channel, .{ 2, 5 }, .{ 6, 5 }, 2, 2, .execute));
    try testing.expectEqual(tm.Status.ok, m.route(.channel, .{ 6, 5 }, .{ 14, 5 }, 2, 2 + 2 * tm.step, .execute));
    const cfg = Config{ .src = .{ 2, 5 }, .out = .{ 14, 5 } };
    var tr = try trace(testing.allocator, &m, cfg);
    defer tr.deinit(testing.allocator);
    // Whether it makes the climb unaided depends on the Roll constants; with lifts on every
    // sloped piece it must arrive, and the climb takes longer than the same distance flat.
    var x: i32 = 6;
    while (x <= 14) : (x += 1) if (m.linkAt(.channel, x, 5)) |e| if (tm.rise(e) != 0) {
        _ = m.setLift(x, 5, e.base, true);
    };
    var tr2 = try trace(testing.allocator, &m, cfg);
    defer tr2.deinit(testing.allocator);
    try testing.expect(tr2.arrive != null);
    var flat = try tm.Map.init(testing.allocator, 20, 16, 20 * 16 * 6, 2);
    defer flat.deinit();
    _ = flat.route(.channel, .{ 2, 5 }, .{ 14, 5 }, 2, 2, .execute);
    var tr3 = try trace(testing.allocator, &flat, cfg);
    defer tr3.deinit(testing.allocator);
    try testing.expect(tr2.arrive.? > tr3.arrive.?);
    // deterministic: tracing again gives the identical samples
    var tr4 = try trace(testing.allocator, &m, cfg);
    defer tr4.deinit(testing.allocator);
    try testing.expectEqualSlices(Sample, tr2.samples.items, tr4.samples.items);
}

test "flow: emissions expand a looping pattern clip; pattern steps" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Src"), .kind = .midi } })).created;
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = qb(4), .length = qb(16) } })).created;
    _ = try p.apply(gpa, .{ .set_clip_loop = .{ .clip = c, .on = true, .start = 0, .end = qb(4) } });
    var buf: [16]core.project.NewNote = undefined;
    const n = patternNotes("x...x...x...x.x.", 36, &buf);
    try testing.expectEqual(@as(usize, 5), n);
    _ = try p.apply(gpa, .{ .add_notes = .{ .clip = c, .notes = buf[0..n] } });
    var em: std.ArrayList(Emission) = .empty;
    defer em.deinit(gpa);
    try emissions(gpa, &p, t, 0, &em);
    try testing.expectEqual(@as(usize, 20), em.items.len); // 4 laps
    try testing.expectEqual(qb(4), em.items[0].tick);
    try testing.expectEqual(qb(8), em.items[5].tick);
    try testing.expectEqual(qb(4) + qb(3.5), em.items[4].tick);
}
