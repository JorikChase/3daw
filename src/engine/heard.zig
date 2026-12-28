//! D192 step 3: a track's audio **as it sounds after its shaper tools**, for drawing.
//!
//! The song is cut into pieces of `piece` samples. A piece is a real offline render of the track
//! (`export.Render`, the engine's own code) with everything but the clips, the lanes and the
//! Shaper devices left out, summarised in the format the clip waveforms use (`io.summary`). So the
//! picture is the sound, whatever the tool does: time, pitch, noise, several at once.
//!
//! `keyOf` hashes everything a piece's audio depends on: an edit renders only the pieces it can
//! change, and a piece no tool touches has no key (its clips are drawn as they are).
//!
//! What it leaves out: EQ, compressors, plug-ins, and the fader. A curve driven by an envelope
//! follower on another track is drawn at rest.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const X = @import("export.zig");

const P = core.project;
const Id = core.Id;
const Tick = core.Tick;
const Track = P.Track;
const Project = core.Project;
const none = P.none;

/// Samples per piece (10.9 s at 48 kHz): 2048 slices, so its levels fit `slot_slices`.
pub const piece: i64 = 1 << 19;
pub const slot_slices = 4096;

pub const Key = struct {
    /// Everything the piece's sound depends on.
    all: u64,
    /// The clips alone: while this is unchanged, an older picture is still in the right place.
    clips: u64,
};

fn tickOf(p: *const Project, sample: i64) Tick {
    return core.time.sampleToTick(@floatFromInt(sample), p.tempo_bpm, p.sample_rate);
}

/// Song ticks [a, b) of piece `k`.
pub fn span(p: *const Project, k: u32) [2]Tick {
    return .{ tickOf(p, @as(i64, k) * piece), tickOf(p, (@as(i64, k) + 1) * piece) };
}

/// Where song tick `t` lies, in pieces (2.5 = half way through piece 2).
pub fn posOf(p: *const Project, t: Tick) f64 {
    return core.time.tickToSample(t, p.tempo_bpm, p.sample_rate) / @as(f64, @floatFromInt(piece));
}

fn hits(a0: Tick, a1: Tick, b0: Tick, b1: Tick) bool {
    return a0 <= b1 and b0 <= a1; // touching counts: neighbours join up
}

fn acts(tr: *const Track, lane: Id, origin: Tick, w: [2]Tick) bool {
    if (!core.blocks.hasAny(tr, lane)) return true; // loops over the whole song
    for (tr.blocks.items) |*b| if (b.lane == lane and b.on and hits(origin + b.start, origin + b.end(), w[0], w[1])) return true;
    return false;
}

fn plays(c: *const P.Clip, w: [2]Tick) bool {
    return c.lane == none and c.start < w[1] and c.start + c.length > w[0];
}

/// A tool changes what is heard of this track's clips between two ticks.
pub fn affected(tr: *const Track, w: [2]Tick) bool {
    if (tr.freeze.media != 0) return false; // the rendered audio already has the tools in it
    var any = false;
    for (tr.clips.items) |*c| any = any or plays(c, w);
    if (!any) return false;
    for (tr.devices.items) |*d| if (d.kind == .shaper and !d.bypass and d.shape_on and acts(tr, d.id, 0, w)) return true;
    for (tr.lanes.items) |*l| {
        if (!l.on or l.slot != 0) continue; // D194: a synth's LFO curve is no tool
        if (l.clip != none) {
            for (tr.clips.items) |*c| if (c.id == l.clip and plays(c, w) and acts(tr, l.id, c.start, w)) return true;
        } else if (l.host != none) {
            for (tr.devices.items) |*d| if (d.id == l.host and !d.bypass and acts(tr, l.id, 0, w)) return true;
        } else if (acts(tr, l.id, 0, w)) return true;
    }
    return false;
}

/// How far before a piece the render starts: filters and pitch settle, the time tool looks back.
fn lead(p: *const Project, tr: *const Track) Tick {
    var s: f64 = 0.5;
    const quarter = 60.0 / p.tempo_bpm;
    const look = struct {
        fn f(pp: *const Project, t: *const Track, id: Id, sh: *const P.Shape, q: f64) f64 {
            if (sh.target != .time) return 0;
            if (!core.blocks.hasAny(t, id)) return @min(64, if (sh.rate == .free) 1 / @max(0.01, sh.free_hz) else 8 * q * @as(f64, @floatFromInt(pp.beats_per_bar)));
            var m: Tick = 0;
            for (t.blocks.items) |*b| if (b.lane == id) {
                m = @max(m, b.loop);
            };
            return @min(64, @as(f64, @floatFromInt(m)) / @as(f64, @floatFromInt(core.time.ticks_per_quarter)) * q);
        }
    }.f;
    for (tr.devices.items) |*d| if (d.kind == .shaper) {
        s += look(p, tr, d.id, &d.shape, quarter);
    };
    for (tr.lanes.items) |*l| s += look(p, tr, l.id, &l.shape, quarter);
    return @intFromFloat(@min(s, 64) / quarter * @as(f64, @floatFromInt(core.time.ticks_per_quarter)));
}

/// Curves or clip content that live on other tracks are needed too.
fn needsOthers(tr: *const Track) bool {
    for (tr.devices.items) |*d| if (d.kind == .shaper and d.shape.input != none) return true;
    for (tr.lanes.items) |*l| if (l.shape.input != none) return true;
    for (tr.clips.items) |*c| if (c.link != none) return true;
    return false;
}

fn needsParams(tr: *const Track) bool {
    for (tr.devices.items) |*d| if (d.kind == .shaper) return true;
    return needsOthers(tr);
}

fn linkedHere(tr: *const Track, c: *const P.Clip) bool {
    if (c.link == none) return false;
    for (tr.clips.items) |*x| if (x.link == c.link) return true;
    return false;
}

// ------------------------------------------------------------------ keys

/// Hash of a plain value by its fields (floats by bits, never padding).
fn mix(h: *std.hash.Wyhash, v: anytype) void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .int, .bool, .float => h.update(std.mem.asBytes(&v)),
        .@"enum" => mix(h, @intFromEnum(v)),
        .array => for (v) |x| mix(h, x),
        .optional => if (v) |x| {
            mix(h, true);
            mix(h, x);
        } else mix(h, false),
        .@"struct" => |s| if (T == P.Shape) {
            inline for (s.fields) |f| if (comptime !std.mem.eql(u8, f.name, "points")) mix(h, @field(v, f.name));
            for (v.points[0..v.n]) |x| mix(h, x);
        } else inline for (s.fields) |f| mix(h, @field(v, f.name)),
        else => @compileError("heard.mix: " ++ @typeName(T)),
    }
}

fn mixClip(h: *std.hash.Wyhash, c: *const P.Clip) void {
    inline for (.{ "id", "media", "start", "length", "offset", "gain_db", "fade_in", "fade_out", "fade_shape", "declick", "warp", "link", "loop" }) |f| mix(h, @field(c, f));
}

fn mixParams(h: *std.hash.Wyhash, tr: *const Track) void {
    for (tr.auto_lanes.items) |x| mix(h, x);
    for (tr.auto_points.items) |x| mix(h, x);
    for (tr.modulators.items) |*m| {
        mix(h, m.id);
        mix(h, m.kind);
        mix(h, m.on);
        mix(h, m.shape);
        mix(h, m.value);
        mix(h, m.smooth_ms);
    }
    for (tr.routes.items) |x| mix(h, x);
}

/// The part of a key all pieces of a track share.
pub fn trackSeed(p: *const Project, tr: *const Track) u64 {
    var h = std.hash.Wyhash.init(0x192);
    mix(&h, p.tempo_bpm);
    mix(&h, p.sample_rate);
    mix(&h, p.beats_per_bar);
    if (needsParams(tr)) mixParams(&h, tr);
    if (needsOthers(tr)) for (p.tracks.items) |*o| if (o.id != tr.id) {
        mixParams(&h, o);
        for (o.lanes.items) |x| mix(&h, x);
        for (o.blocks.items) |x| mix(&h, x);
        for (o.devices.items) |*d| if (d.kind == .shaper) mix(&h, d.shape);
        for (o.clips.items) |*c| if (linkedHere(tr, c)) mixClip(&h, c);
        for (o.warp_markers.items) |x| mix(&h, x);
        for (o.gain_points.items) |x| mix(&h, x);
    };
    return h.final();
}

/// null = no tool acts in piece `k`. `seed` = `trackSeed`.
pub fn keyOf(p: *const Project, tr: *const Track, seed: u64, k: u32) ?Key {
    const w = span(p, k);
    if (!affected(tr, w)) return null;
    const v = [2]Tick{ w[0] - lead(p, tr), w[1] };
    var h = std.hash.Wyhash.init(seed);
    mix(&h, k);
    for (tr.clips.items) |*c| if (plays(c, v)) {
        mixClip(&h, c);
        const ck = P.contentKey(c.link, c.id);
        for (tr.warp_markers.items) |m| if (m.clip == ck) mix(&h, m);
        for (tr.gain_points.items) |m| if (m.clip == ck) mix(&h, m);
    };
    const clips = h.final();
    for (tr.devices.items) |*d| if (d.kind == .shaper) {
        mix(&h, d.id);
        mix(&h, d.bypass);
        mix(&h, d.shape_on);
        mix(&h, d.shape);
    };
    for (tr.lanes.items) |x| mix(&h, x);
    for (tr.blocks.items) |*b| {
        var o: Tick = 0;
        if (p.findLane(b.lane)) |l| {
            const cid = p.tracks.items[l.track].lanes.items[l.lane].clip;
            if (cid != none) if (p.findClip(cid)) |c| {
                o = p.tracks.items[c.track].clips.items[c.clip].start;
            };
        }
        if (hits(o + b.start, o + b.end(), v[0], v[1])) mix(&h, b.*);
    }
    return .{ .all = h.final(), .clips = clips };
}

// ------------------------------------------------------------------ render

/// The project a piece renders from: this track's clips near it, its lanes and Shaper devices,
/// and from other tracks only curves and linked clip content. Fader neutral. Caller owns it.
pub fn reduce(gpa: std.mem.Allocator, p: *const Project, tr: *const Track, k: u32) !Project {
    var o: Project = .{ .tempo_bpm = p.tempo_bpm, .sample_rate = p.sample_rate, .beats_per_bar = p.beats_per_bar, .next_id = p.next_id };
    errdefer o.deinit(gpa);
    o.media = try p.media.clone(gpa);
    o.sources = try p.sources.clone(gpa);
    const w = span(p, k);
    const v = [2]Tick{ w[0] - lead(p, tr), w[1] };
    const others = needsOthers(tr);
    for (p.tracks.items) |*t| {
        const own = t.id == tr.id;
        if (!own and !others) continue;
        try o.tracks.ensureUnusedCapacity(gpa, 1);
        var n: Track = .{ .id = t.id, .kind = .audio };
        errdefer n.deinitLists(gpa);
        for (t.clips.items) |c| if (if (own) plays(&c, v) or linkedHere(tr, &c) else linkedHere(tr, &c)) {
            try n.clips.append(gpa, c);
        };
        for (t.devices.items) |d| if (d.kind == .shaper) try n.devices.append(gpa, d);
        n.lanes = try t.lanes.clone(gpa);
        n.blocks = try t.blocks.clone(gpa);
        n.warp_markers = try t.warp_markers.clone(gpa);
        n.gain_points = try t.gain_points.clone(gpa);
        if (needsParams(tr)) {
            n.auto_lanes = try t.auto_lanes.clone(gpa);
            n.auto_points = try t.auto_points.clone(gpa);
            n.modulators = try t.modulators.clone(gpa);
            n.routes = try t.routes.clone(gpa);
        }
        o.tracks.appendAssumeCapacity(n);
    }
    return o;
}

const Take = struct {
    ch: [2][]f32,
    n: usize = 0,
    fn put(ctx: *anyopaque, _: usize, l: []const f32, r: []const f32) anyerror!void {
        const t: *Take = @ptrCast(@alignCast(ctx));
        const m = @min(l.len, t.ch[0].len - t.n);
        @memcpy(t.ch[0][t.n..][0..m], l[0..m]);
        @memcpy(t.ch[1][t.n..][0..m], r[0..m]);
        t.n += m;
    }
};

/// Piece `k` of `track` as samples (worker thread; `p` from `reduce`). Caller frees both.
pub fn render(gpa: std.mem.Allocator, p: *const Project, media: *const io_mod.MediaStore, track: Id, k: u32) ![2][]f32 {
    const w = span(p, k);
    const tr = &p.tracks.items[p.trackIndex(track) orelse return error.NotFound];
    const re = try X.Render.prepare(gpa, p, media, null, .{
        .start = w[0],
        .end = w[1],
        .render_from = @max(0, w[0] - lead(p, tr)),
        .mix = false,
        .stems = &.{.{ .track = track, .point = .post_fx }},
        .workers = 0,
    });
    defer re.destroy();
    var t: Take = .{ .ch = .{ try gpa.alloc(f32, @intCast(piece)), undefined } };
    errdefer gpa.free(t.ch[0]);
    t.ch[1] = try gpa.alloc(f32, @intCast(piece));
    errdefer gpa.free(t.ch[1]);
    for (t.ch) |c| @memset(c, 0);
    try re.run(.{ .ctx = &t, .put = Take.put }, null);
    return t.ch;
}

pub fn summarise(gpa: std.mem.Allocator, p: *const Project, media: *const io_mod.MediaStore, track: Id, k: u32) !io_mod.summary.Summary {
    const ch = try render(gpa, p, media, track, k);
    defer for (ch) |c| gpa.free(c);
    return io_mod.summary.build(gpa, &.{ ch[0], ch[1] }, p.sample_rate, .{ .cut = true });
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const graph = @import("graph.zig");
const engine = @import("engine.zig");

const Rig = struct {
    p: Project,
    store: io_mod.MediaStore,
    tr: Id,
    clip: Id,
    fn init() !Rig {
        const gpa = testing.allocator;
        var r: Rig = .{ .p = .{}, .store = .init(gpa, testing.io), .tr = 0, .clip = 0 };
        const n: usize = @intCast(piece * 2);
        const ch = try gpa.alloc([]f32, 1);
        ch[0] = try gpa.alloc(f32, n);
        for (ch[0], 0..) |*x, i| x.* = @floatCast(0.5 * @sin(@as(f64, @floatFromInt(i)) * 0.03) * (0.6 + 0.4 * @sin(@as(f64, @floatFromInt(i)) * 0.00021)));
        _ = try r.store.put(1, 48_000, ch);
        _ = try r.p.addMedia(gpa, "media/a.wav", 48_000, 1, n);
        r.tr = (try r.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A") } })).created;
        r.clip = (try r.p.apply(gpa, .{ .add_clip = .{ .track = r.tr, .media = 1, .start = 0, .length = tickOf(&r.p, piece * 2), .name = core.Name.from("a") } })).created;
        return r;
    }
    fn deinit(r: *Rig) void {
        r.p.deinit(testing.allocator);
        r.store.deinit();
    }
    fn track(r: *Rig) *const Track {
        return &r.p.tracks.items[0];
    }
    fn key(r: *Rig, k: u32) ?Key {
        return keyOf(&r.p, r.track(), trackSeed(&r.p, r.track()), k);
    }
};

test "heard: a piece is the engine's own sound of the tools, and only what an edit touches is new" {
    const gpa = testing.allocator;
    var r = try Rig.init();
    defer r.deinit();
    try testing.expect(r.key(0) == null); // no tools: the clips as they are
    const q = core.time.quarters;
    const lane = (try r.p.apply(gpa, .{ .add_shaper_lane = .{ .track = r.tr, .target = .volume } })).created;
    const tl = (try r.p.apply(gpa, .{ .add_shaper_lane = .{ .track = r.tr, .target = .time } })).created;
    var sh = P.Shape.forTarget(.volume);
    sh.points[0].y = 0;
    const b = (try r.p.apply(gpa, .{ .add_block = .{ .lane = lane, .start = q(2), .length = q(4), .shape = sh } })).created;
    var ts = P.Shape.forTarget(.time);
    ts.points[0].y = 0.4;
    const late = tickOf(&r.p, piece + 200_000);
    _ = try r.p.apply(gpa, .{ .add_block = .{ .lane = tl, .start = late, .length = q(4), .shape = ts } });
    const k0 = r.key(0).?;
    const k1 = r.key(1).?;
    try testing.expect(r.key(2) == null); // no clip there

    // the same samples as the whole song rendered in one go
    const off = try engine.Offline.prepare(gpa, &r.p, &r.store, null);
    defer off.destroy();
    const whole = try off.render(.{ .end = tickOf(&r.p, piece * 2) }, null);
    defer for (whole) |c| gpa.free(c);
    for (0..2) |k| {
        var small = try reduce(gpa, &r.p, r.track(), @intCast(k));
        defer small.deinit(gpa);
        const got = try render(gpa, &small, &r.store, r.tr, @intCast(k));
        defer for (got) |c| gpa.free(c);
        var worst: f32 = 0;
        const at = k * @as(usize, @intCast(piece));
        const g = whole[0].len;
        for (got[0][0..@min(got[0].len, g - at)], whole[0][at..][0..@min(got[0].len, g - at)]) |x, y| worst = @max(worst, @abs(x - y));
        try testing.expect(worst < 1e-5); // centre pan is unity in the engine
    }

    // editing the first block leaves the second piece alone; its clips have not moved
    sh.points[0].y = 0.3;
    _ = try r.p.apply(gpa, .{ .set_block_shape = .{ .block = b, .shape = sh } });
    try testing.expect(r.key(0).?.all != k0.all);
    try testing.expectEqual(k0.clips, r.key(0).?.clips);
    try testing.expectEqual(k1.all, r.key(1).?.all);
    // fader moves are not part of it; moving the clip is
    _ = try r.p.apply(gpa, .{ .set_track_gain = .{ .track = r.tr, .db = -6 } });
    try testing.expectEqual(k1.all, r.key(1).?.all);
    _ = try r.p.apply(gpa, .{ .move_clip = .{ .clip = r.clip, .track = r.tr, .start = q(1) } });
    try testing.expect(r.key(1).?.clips != k1.clips);

    var small = try reduce(gpa, &r.p, r.track(), 1);
    defer small.deinit(gpa);
    var s = try summarise(gpa, &small, &r.store, r.tr, 1);
    defer s.deinit(gpa);
    var slices: usize = 0;
    for (s.levels) |l| slices += l.words.len / 2;
    try testing.expect(slices <= slot_slices);
}
