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

/// What a vial does to a passing ball (D110 step 2). MIDI transforms change the ball's notes
/// (`expand`); `filter` and `reverb` are real devices on the output track the ball reaches.
pub const VialKind = enum(u8) {
    /// value = high-cut Hz: an EQ band on the output track
    filter,
    /// value = semitones
    pitch,
    /// value = dB applied to the note velocity (velocity / gain)
    velocity,
    /// echo balls: value = interval (beats, default 1/2), p2 = repeats (default 3), each 0.6x
    delay,
    /// splits a ball into a chord: value = `chords` index (major, minor, power, maj7, min7, sus4)
    chord,
    /// arpeggiator: value = rate (notes per beat, default 4), p2 = steps (default 4); plays the
    /// ball's notes (its chord, or root + octave) upward
    arp,
    /// value = send level dB (default -6) to the 3MAGIC Reverb return
    reverb,
};

pub const chords = [_][]const i8{ &.{ 0, 4, 7 }, &.{ 0, 3, 7 }, &.{ 0, 7, 12 }, &.{ 0, 4, 7, 11 }, &.{ 0, 3, 7, 10 }, &.{ 0, 5, 7 } };
pub const chord_names = [_][]const u8{ "major", "minor", "power", "maj7", "min7", "sus4" };

pub const Vial = struct {
    x: i32,
    y: i32,
    kind: VialKind,
    value: f32,
    /// Second parameter (delay repeats, arp steps); 0 = the default.
    p2: f32 = 0,
};

pub const max_vials = 8;

pub const Config = struct {
    src: [2]i32,
    /// The output tile (one output), or none: `outs` lists every output tile on the map and the
    /// ball plays at the first one it reaches.
    out: [2]i32 = .{ -1, -1 },
    outs: []const [2]i32 = &.{},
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
    /// Which of `Config.outs` it reached (0 when `Config.out` is used).
    out_idx: u8 = 0,
    /// Raw beats at which the ball first enters each vial's tile, and the vials in pass order.
    pass_t: [max_vials]f64 = @splat(0),
    order: [max_vials]u8 = undefined,
    n_order: u8 = 0,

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

    /// Raw trace time (beats) to ball age (beats): snapped travel stretches the path.
    pub fn ageOf(t: *const Trace, cfg: Config, raw: f64) f64 {
        const a = t.arrive orelse return raw;
        return raw * t.travel(cfg).? / a;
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
        for (cfg.vials, 0..) |vl, i| if (i < max_vials and vl.x == b.x and vl.y == b.y and !t.passes(i)) {
            t.passed |= @as(u32, 1) << @intCast(i);
            t.pass_t[i] = @as(f64, @floatFromInt(k)) * dt;
            t.order[t.n_order] = @intCast(i);
            t.n_order += 1;
        };
        if (k > 0 and b.t >= 0.5 and !b.back) {
            const hit: ?usize = if (b.x == cfg.out[0] and b.y == cfg.out[1]) 0 else for (cfg.outs, 0..) |o, oi| {
                if (o[0] == b.x and o[1] == b.y) break oi;
            } else null;
            if (hit) |oi| {
                // a vial on the output tile itself counts only once the ball is there
                t.arrive = @as(f64, @floatFromInt(k)) * dt;
                t.out_idx = @intCast(oi);
                return t;
            }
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

/// One note a ball turns into after the vials (a chord tone, an arp step, an echo).
pub const Part = struct {
    key: u8,
    vel: f32,
    /// Time offset from the original ball (beats): echoes and arp steps leave their vial later.
    dt: f64 = 0,
    /// Note length (beats); null = the source note's length.
    len: ?f64 = null,
    /// Ball age (beats) at which this part splits off its parent (0 = it is the original ball).
    born: f64 = 0,
    /// Chord tone index (drawn side by side).
    idx: u8 = 0,
};

pub const max_parts = 48;

/// The notes one ball becomes: the vials it passes applied in pass order (MIDI transforms).
pub fn expand(tr: *const Trace, cfg: Config, e: Emission, out: []Part) usize {
    if (out.len == 0) return 0;
    out[0] = .{ .key = e.key, .vel = e.velocity };
    var n: usize = 1;
    for (tr.order[0..tr.n_order]) |vi| {
        if (vi >= cfg.vials.len) continue;
        const vl = cfg.vials[vi];
        const born = tr.ageOf(cfg, tr.pass_t[vi]);
        switch (vl.kind) {
            .filter, .reverb => {},
            .pitch => for (out[0..n]) |*p| {
                p.key = @intCast(std.math.clamp(@as(i32, p.key) + @as(i32, @intFromFloat(@round(vl.value))), 0, 127));
            },
            .velocity => {
                const g = std.math.pow(f32, 10, std.math.clamp(vl.value, -48, 24) / 20);
                for (out[0..n]) |*p| p.vel = std.math.clamp(p.vel * g, 0.01, 1);
            },
            .chord => {
                const iv = chords[@min(@as(usize, @intFromFloat(@max(0, @round(vl.value)))), chords.len - 1)];
                const n0 = n;
                for (0..n0) |k| for (iv[1..], 1..) |st, j| {
                    if (n == out.len) break;
                    var p = out[k];
                    p.key = @intCast(std.math.clamp(@as(i32, p.key) + st, 0, 127));
                    p.born = @max(p.born, born);
                    p.idx = @intCast(j);
                    out[n] = p;
                    n += 1;
                };
            },
            .arp => {
                const rate: f64 = if (vl.value > 0) @min(vl.value, 16) else 4;
                const steps: usize = if (vl.p2 > 0) @min(@as(usize, @intFromFloat(vl.p2)), 16) else 4;
                var src: [max_parts]Part = undefined;
                const ns = n;
                @memcpy(src[0..ns], out[0..ns]);
                n = 0;
                // one arp per group of parts that sound together (same dt)
                var done: u64 = 0;
                for (0..ns) |a| {
                    if (done & (@as(u64, 1) << @intCast(a)) != 0) continue;
                    var grp: [16]Part = undefined;
                    var ng: usize = 0;
                    for (a..ns) |b| if (done & (@as(u64, 1) << @intCast(b)) == 0 and src[b].dt == src[a].dt and ng < grp.len) {
                        grp[ng] = src[b];
                        ng += 1;
                        done |= @as(u64, 1) << @intCast(b);
                    };
                    std.mem.sort(Part, grp[0..ng], {}, struct {
                        fn lt(_: void, x: Part, y: Part) bool {
                            return x.key < y.key;
                        }
                    }.lt);
                    if (ng == 1) {
                        grp[1] = grp[0];
                        grp[1].key = @min(127, grp[0].key + 12);
                        ng = 2;
                    }
                    for (0..steps) |k| {
                        if (n == out.len) break;
                        var p = grp[k % ng];
                        p.dt = src[a].dt + @as(f64, @floatFromInt(k)) / rate;
                        p.len = 0.9 / rate;
                        p.idx = 0;
                        p.born = if (k == 0) src[a].born else @max(src[a].born, born);
                        out[n] = p;
                        n += 1;
                    }
                }
            },
            .delay => {
                const gap: f64 = if (vl.value > 0) vl.value else 0.5;
                const reps: usize = if (vl.p2 > 0) @min(@as(usize, @intFromFloat(vl.p2)), 8) else 3;
                const n0 = n;
                for (0..n0) |k| for (1..reps + 1) |r| {
                    if (n == out.len) break;
                    var p = out[k];
                    p.dt += @as(f64, @floatFromInt(r)) * gap;
                    p.vel = @max(0.01, p.vel * std.math.pow(f32, 0.6, @floatFromInt(r)));
                    p.born = @max(p.born, born);
                    out[n] = p;
                    n += 1;
                };
            },
        }
    }
    return n;
}

fn ticksOf(b: f64) Tick {
    return @intFromFloat(@round(b * @as(f64, @floatFromInt(tpq))));
}

/// The output notes: each emission delayed by the travel time and run through the vials it
/// passes (`expand`). Empty when the balls never reach an output. Sorted by tick.
pub fn arrivals(gpa: std.mem.Allocator, em: []const Emission, tr: *const Trace, cfg: Config, out: *std.ArrayList(core.project.NewNote)) !void {
    out.clearRetainingCapacity();
    try appendArrivals(gpa, em, tr, cfg, out);
    sortNotes(out.items);
}

/// `arrivals` without clearing or sorting (several sources into one output).
pub fn appendArrivals(gpa: std.mem.Allocator, em: []const Emission, tr: *const Trace, cfg: Config, out: *std.ArrayList(core.project.NewNote)) !void {
    const d = tr.travelTicks(cfg) orelse return;
    var parts: [max_parts]Part = undefined;
    for (em) |e| {
        const n = expand(tr, cfg, e, &parts);
        for (parts[0..n]) |p| try out.append(gpa, .{
            .tick = e.tick + d + ticksOf(p.dt),
            .length = if (p.len) |l| @max(1, ticksOf(l)) else e.length,
            .key = p.key,
            .velocity = p.vel,
        });
    }
}

pub fn sortNotes(notes: []core.project.NewNote) void {
    std.mem.sort(core.project.NewNote, notes, {}, struct {
        fn lt(_: void, a: core.project.NewNote, b: core.project.NewNote) bool {
            return if (a.tick != b.tick) a.tick < b.tick else a.key < b.key;
        }
    }.lt);
}

pub const Ball = struct { x: f32, y: f32, z: f32, key: u8, emit: Tick, vel: f32 = 0.8, idx: u8 = 0, src: u8 = 0 };

/// Every ball on the map at song time `t` (ticks): a pure function of `t`. Balls split by
/// chord / arp / delay vials appear at their vial when they split off.
pub fn ballsAt(em: []const Emission, tr: *const Trace, cfg: Config, t: Tick, out: []Ball) usize {
    var n: usize = 0;
    const q: f64 = @floatFromInt(tpq);
    var parts: [max_parts]Part = undefined;
    for (em) |e| {
        if (e.tick > t) break; // sorted
        const age = @as(f64, @floatFromInt(t - e.tick)) / q;
        const np = expand(tr, cfg, e, &parts);
        for (parts[0..np]) |pt| {
            const a = age - pt.dt;
            if (a < pt.born) continue; // not split off yet: it rides in its parent
            const p = tr.at(cfg, a) orelse continue;
            if (n == out.len) return n;
            out[n] = .{ .x = p.x, .y = p.y, .z = p.z, .key = pt.key, .emit = e.tick, .vel = pt.vel, .idx = pt.idx };
            n += 1;
        }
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
    var vel: [64]u8 = @splat(0);
    const k = stepsFromText(steps, &vel);
    return stepNotes(vel[0..k], key, out);
}

/// Step text to velocities (0 = off): 'x' 0.8 (102), 'X' accent 1.0 (127), '1'..'9' = 0.1..0.9.
pub fn stepsFromText(steps: []const u8, out: []u8) usize {
    const k = @min(steps.len, out.len);
    for (steps[0..k], out[0..k]) |ch, *v| v.* = switch (ch) {
        'x' => 102,
        'X' => 127,
        '1'...'9' => @intCast(@as(u32, ch - '0') * 127 / 10),
        else => 0,
    };
    return k;
}

/// Step velocities (sixteenths, 0 = off, 1..127) to notes in a clip.
pub fn stepNotes(vel: []const u8, key: u8, out: []core.project.NewNote) usize {
    const six = @divExact(tpq, 4);
    var n: usize = 0;
    for (vel, 0..) |v, i| {
        if (v == 0) continue;
        if (n == out.len) break;
        out[n] = .{ .tick = @as(Tick, @intCast(i)) * six, .length = six, .key = key, .velocity = @as(f32, @floatFromInt(@min(v, 127))) / 127 };
        n += 1;
    }
    return n;
}

/// The step grid (sixteenths of the first `out.len` steps) a clip's notes on `key` fill:
/// velocity 1..127 per step, 0 = empty (the step editor reads the pattern clip with this).
pub fn clipSteps(notes: []const core.project.Note, clip_key: core.Id, offset: Tick, out: []u8) void {
    @memset(out, 0);
    const six = @divExact(tpq, 4);
    for (notes) |nt| {
        if (nt.clip != clip_key or nt.mute) continue;
        const rel = nt.tick - offset;
        if (rel < 0 or @mod(rel, six) != 0) continue;
        const i: usize = @intCast(@divTrunc(rel, six));
        if (i < out.len) out[i] = @max(1, @as(u8, @intFromFloat(@round(std.math.clamp(nt.velocity, 0, 1) * 127))));
    }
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

test "flow: step 2 vials (velocity, chord, arp, delay echo balls) in pass order" {
    var m = try testMap(testing.allocator);
    defer m.deinit();
    const em = [_]Emission{.{ .tick = 0, .length = qb(0.25), .key = 60, .velocity = 0.8 }};
    var out: std.ArrayList(core.project.NewNote) = .empty;
    defer out.deinit(testing.allocator);
    // velocity -6 dB
    {
        const vials = [_]Vial{.{ .x = 5, .y = 5, .kind = .velocity, .value = -6 }};
        const cfg = Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .vials = &vials };
        var tr = try trace(testing.allocator, &m, cfg);
        defer tr.deinit(testing.allocator);
        try arrivals(testing.allocator, &em, &tr, cfg, &out);
        try testing.expectEqual(@as(usize, 1), out.items.len);
        try testing.expect(@abs(out.items[0].velocity - 0.8 * 0.5012) < 0.002);
    }
    // chord (minor) then +12: three notes, all an octave up, at the same tick
    {
        const vials = [_]Vial{ .{ .x = 5, .y = 5, .kind = .chord, .value = 1 }, .{ .x = 8, .y = 5, .kind = .pitch, .value = 12 } };
        const cfg = Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .vials = &vials };
        var tr = try trace(testing.allocator, &m, cfg);
        defer tr.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 2), tr.n_order);
        try arrivals(testing.allocator, &em, &tr, cfg, &out);
        try testing.expectEqual(@as(usize, 3), out.items.len);
        try testing.expectEqual(@as(u8, 72), out.items[0].key);
        try testing.expectEqual(@as(u8, 75), out.items[1].key);
        try testing.expectEqual(@as(u8, 79), out.items[2].key);
        try testing.expectEqual(out.items[0].tick, out.items[2].tick);
        // the chord tones split off at the chord vial: before it one ball, after it three
        var b: [16]Ball = undefined;
        const before = qb(tr.ageOf(cfg, tr.pass_t[0]) - 0.1);
        const after = qb(tr.ageOf(cfg, tr.pass_t[0]) + 0.3);
        try testing.expectEqual(@as(usize, 1), ballsAt(&em, &tr, cfg, before, &b));
        try testing.expectEqual(@as(usize, 3), ballsAt(&em, &tr, cfg, after, &b));
    }
    // chord (major) then arp at 4 per beat, 4 steps: C E G C', one each sixteenth
    {
        const vials = [_]Vial{ .{ .x = 5, .y = 5, .kind = .chord, .value = 0 }, .{ .x = 8, .y = 5, .kind = .arp, .value = 4, .p2 = 4 } };
        const cfg = Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .vials = &vials };
        var tr = try trace(testing.allocator, &m, cfg);
        defer tr.deinit(testing.allocator);
        try arrivals(testing.allocator, &em, &tr, cfg, &out);
        try testing.expectEqual(@as(usize, 4), out.items.len);
        const k = [_]u8{ 60, 64, 67, 60 };
        for (out.items, 0..) |nt, i| {
            try testing.expectEqual(k[i], nt.key);
            try testing.expectEqual(out.items[0].tick + @as(Tick, @intCast(i)) * qb(0.25), nt.tick);
        }
        // a single note arpeggiates root + octave
        const v1 = [_]Vial{.{ .x = 8, .y = 5, .kind = .arp, .value = 2, .p2 = 3 }};
        const c1 = Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .vials = &v1 };
        var t1 = try trace(testing.allocator, &m, c1);
        defer t1.deinit(testing.allocator);
        try arrivals(testing.allocator, &em, &t1, c1, &out);
        try testing.expectEqual(@as(usize, 3), out.items.len);
        try testing.expectEqual(@as(u8, 72), out.items[1].key);
        try testing.expectEqual(qb(0.5), out.items[1].tick - out.items[0].tick);
    }
    // delay: 3 echoes half a beat apart, 0.6x each; the echo balls leave the vial later
    {
        const vials = [_]Vial{.{ .x = 6, .y = 5, .kind = .delay, .value = 0.5, .p2 = 3 }};
        const cfg = Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .vials = &vials };
        var tr = try trace(testing.allocator, &m, cfg);
        defer tr.deinit(testing.allocator);
        try arrivals(testing.allocator, &em, &tr, cfg, &out);
        try testing.expectEqual(@as(usize, 4), out.items.len);
        try testing.expectEqual(qb(1.5), out.items[3].tick - out.items[0].tick);
        try testing.expect(@abs(out.items[2].velocity - 0.8 * 0.36) < 1e-4);
        var b: [16]Ball = undefined;
        const pv = tr.ageOf(cfg, tr.pass_t[0]);
        // just after the vial: only the original (the echoes are still "in" the vial)
        try testing.expectEqual(@as(usize, 1), ballsAt(&em, &tr, cfg, qb(pv + 0.2), &b));
        // 1.2 beats later: original + 2 echoes on the channel, the second behind the first
        try testing.expectEqual(@as(usize, 3), ballsAt(&em, &tr, cfg, qb(pv + 1.2), &b));
        try testing.expect(b[0].x > b[1].x and b[1].x > b[2].x);
        // deterministic
        var c: [16]Ball = undefined;
        _ = ballsAt(&em, &tr, cfg, qb(pv + 1.2), &c);
        try testing.expectEqual(b[2].x, c[2].x);
    }
}

test "flow: several outputs, a ball plays at the first one it reaches" {
    var m = try testMap(testing.allocator);
    defer m.deinit();
    const outs = [_][2]i32{ .{ 12, 5 }, .{ 8, 5 } };
    const cfg = Config{ .src = .{ 2, 5 }, .outs = &outs };
    var tr = try trace(testing.allocator, &m, cfg);
    defer tr.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), tr.out_idx);
    const one = [_][2]i32{.{ 12, 5 }};
    var t2 = try trace(testing.allocator, &m, .{ .src = .{ 2, 5 }, .outs = &one });
    defer t2.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), t2.out_idx);
    try testing.expect(t2.arrive.? > tr.arrive.?);
    // step text and the clip step grid
    var vel: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 16), stepsFromText("X.x.5...........", &vel));
    try testing.expectEqual(@as(u8, 127), vel[0]);
    try testing.expectEqual(@as(u8, 102), vel[2]);
    try testing.expectEqual(@as(u8, 63), vel[4]);
}
