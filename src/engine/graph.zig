//! Immutable compiled graph. Built from `core.Project` + `io.MediaStore` on the control (UI)
//! thread, published to the audio thread through `core.rt.Slot`, never mutated afterwards.
//! Everything the audio thread needs is copied in (gains, positions, EQ bands); clip samples are
//! slices into MediaStore buffers, which are immutable and outlive the engine (io/media.zig).
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const src = @import("src.zig");

pub const max_tracks = 256;
/// EQ devices per track that get processed (more are compiled out and counted in `dropped_devices`).
pub const max_devices = 4;
pub const max_block = 4096;
/// Gain changes (fader, pan, mute, solo) ramp over this many samples after a graph swap.
pub const gain_ramp = 256;

pub const Clip = struct {
    /// Timeline position in engine samples: [start, end).
    start: i64,
    end: i64,
    /// Source frame at `start` (core.Clip.offset).
    offset: u64,
    /// L/R source channels (mono media: both point at channel 0).
    ch: [2][]const f32,
    mono: bool,
    /// media_rate / engine_rate. 1 → direct copy (bit-exact), else windowed-sinc SRC.
    ratio: f64,
    cutoff: f64,
    gain: f32,
    /// Fade lengths in engine samples, measured from `start` / back from `end` (sum ≤ end-start).
    fade_in: i64 = 0,
    fade_out: i64 = 0,
    fade_shape: core.project.FadeShape = .equal_power,

    /// Fade gain at timeline sample `t` (start ≤ t < end). Fade-in: 0 at the first sample;
    /// fade-out mirrors it, 0 at the last sample. Pure function of `t`, so realtime and offline
    /// (any block size) agree bit for bit.
    pub inline fn fadeGain(c: *const Clip, t: i64) f32 {
        const p = t - c.start;
        if (p < c.fade_in) return fadeCurve(c.fade_shape, @as(f32, @floatFromInt(p)) / @as(f32, @floatFromInt(c.fade_in)));
        const q = c.end - 1 - t;
        if (q < c.fade_out) return fadeCurve(c.fade_shape, @as(f32, @floatFromInt(q)) / @as(f32, @floatFromInt(c.fade_out)));
        return 1;
    }
};

/// Fade curves (0 → 1 for x in 0..1). Equal power keeps loudness constant across a crossfade of
/// uncorrelated material; the S-curve (raised cosine) sums to 1 with its mirror, like linear.
/// The curve maths is WS-S's `dsp.fade.curve`; positions are engine samples on the timeline.
pub fn fadeCurve(shape: core.project.FadeShape, x: f32) f32 {
    return @floatCast(dsp.fade.curve(shape, x));
}

pub const Eq = struct {
    id: core.Id,
    bypass: bool,
    bands: [core.project.eq_bands]core.EqBand,
};

pub const Track = struct {
    id: core.Id,
    /// Index into the renderer's persistent state pool (stable per track id).
    slot: u16,
    /// Linear L/R gain = fader × pan law × audible (mute/solo resolved).
    gain: [2]f32,
    clips: []const Clip,
    eqs: []const Eq,
    armed: bool,
    input: u8,
};

pub const Graph = struct {
    arena: std.heap.ArenaAllocator,
    sample_rate: f64,
    bpm: f64,
    /// core.Project.revision this graph was compiled from.
    revision: u64,
    /// Publish sequence number (set by `Engine.publish`; 0 for graphs built elsewhere).
    seq: u64 = 0,
    tracks: []const Track,
    dropped_devices: u32 = 0,
    missing_media: u32 = 0,

    pub fn destroy(g: *Graph, gpa: std.mem.Allocator) void {
        g.arena.deinit();
        gpa.destroy(g);
    }

    pub fn anyArmed(g: *const Graph) bool {
        for (g.tracks) |t| if (t.armed) return true;
        return false;
    }

    pub fn tickToSample(g: *const Graph, t: core.Tick) i64 {
        return @intFromFloat(@round(core.time.tickToSample(t, g.bpm, g.sample_rate)));
    }

    pub fn sampleToTick(g: *const Graph, s: i64) core.Tick {
        return core.time.sampleToTick(@floatFromInt(s), g.bpm, g.sample_rate);
    }
};

/// Control-thread map from track id to a stable state slot. A slot whose track disappeared is
/// reused later; the renderer sees the owner change and resets that slot's state.
pub const SlotMap = struct {
    ids: [max_tracks]core.Id = @splat(0),

    fn assign(m: *SlotMap, id: core.Id, used: *std.StaticBitSet(max_tracks)) ?u16 {
        for (m.ids, 0..) |x, i| if (x == id and !used.isSet(i)) {
            used.set(i);
            return @intCast(i);
        };
        return null;
    }
};

pub const CompileError = error{ TooManyTracks, OutOfMemory };

/// Compile `p` for an engine running at `sample_rate`.
pub fn compile(gpa: std.mem.Allocator, p: *const core.Project, store: ?*const io.MediaStore, sample_rate: f64, slots: *SlotMap) CompileError!*Graph {
    if (p.tracks.items.len > max_tracks) return error.TooManyTracks;
    src.ensureTable();
    const g = try gpa.create(Graph);
    g.* = .{ .arena = .init(gpa), .sample_rate = sample_rate, .bpm = p.tempo_bpm, .revision = p.revision, .tracks = &.{} };
    errdefer g.destroy(gpa);
    const a = g.arena.allocator();

    var any_solo = false;
    for (p.tracks.items) |t| any_solo = any_solo or t.solo;

    // Slots: keep existing assignments, then hand free slots to new tracks.
    var used: std.StaticBitSet(max_tracks) = .initEmpty();
    var slot_of = try a.alloc(?u16, p.tracks.items.len);
    for (p.tracks.items, 0..) |t, i| slot_of[i] = slots.assign(t.id, &used);
    var keep: std.StaticBitSet(max_tracks) = used;
    for (p.tracks.items, 0..) |t, i| {
        if (slot_of[i] != null) continue;
        var s: usize = 0;
        // prefer slots that are free in the map, then any unused one
        while (s < max_tracks and (keep.isSet(s) or slots.ids[s] != 0)) s += 1;
        if (s == max_tracks) {
            s = 0;
            while (keep.isSet(s)) s += 1;
        }
        keep.set(s);
        slots.ids[s] = t.id;
        slot_of[i] = @intCast(s);
    }
    for (0..max_tracks) |s| if (!keep.isSet(s)) {
        slots.ids[s] = 0;
    };

    const tracks = try a.alloc(Track, p.tracks.items.len);
    for (p.tracks.items, tracks, 0..) |*t, *gt, ti| {
        const audible = !t.mute and (!any_solo or t.solo);
        const pg = dsp.panGain(t.pan);
        const fader = dsp.dbToLin(t.gain_db);
        const gl: f32 = if (audible) fader * pg[0] else 0;
        const gr: f32 = if (audible) fader * pg[1] else 0;

        var clips: std.ArrayList(Clip) = .empty;
        for (t.clips.items) |c| {
            const buf = if (store) |s| s.get(c.media) else null;
            const b = buf orelse {
                g.missing_media += 1;
                continue;
            };
            if (b.channels.len == 0 or b.frames() == 0) continue;
            const start: i64 = @intFromFloat(@round(core.time.tickToSample(c.start, p.tempo_bpm, sample_rate)));
            const end: i64 = @intFromFloat(@round(core.time.tickToSample(c.start + c.length, p.tempo_bpm, sample_rate)));
            if (end <= start) continue;
            const ratio = b.sample_rate / sample_rate;
            const len = end - start;
            var fi: i64 = 0;
            var fo: i64 = 0;
            if (c.fade_in > 0) fi = std.math.clamp(@as(i64, @intFromFloat(@round(core.time.tickToSample(c.start + c.fade_in, p.tempo_bpm, sample_rate)))) - start, 0, len);
            if (c.fade_out > 0) fo = std.math.clamp(end - @as(i64, @intFromFloat(@round(core.time.tickToSample(c.start + c.length - c.fade_out, p.tempo_bpm, sample_rate)))), 0, len - fi);
            try clips.append(a, .{
                .fade_in = fi,
                .fade_out = fo,
                .fade_shape = c.fade_shape,
                .start = start,
                .end = end,
                .offset = c.offset,
                .ch = .{ b.channels[0], b.channels[if (b.channels.len > 1) 1 else 0] },
                .mono = b.channels.len == 1,
                .ratio = ratio,
                .cutoff = src.cutoffFor(ratio),
                .gain = dsp.dbToLin(c.gain_db),
            });
        }

        var eqs: std.ArrayList(Eq) = .empty;
        for (t.devices.items) |d| switch (d.kind) {
            .eq => {
                if (eqs.items.len == max_devices) {
                    g.dropped_devices += 1;
                    continue;
                }
                try eqs.append(a, .{ .id = d.id, .bypass = d.bypass, .bands = d.eq });
            },
            // M2: processed once the shaper (dsp) and plugin host are integrated; pass-through until then.
            .shaper, .plugin => {},
        };

        gt.* = .{
            .id = t.id,
            .slot = slot_of[ti].?,
            .gain = .{ gl, gr },
            .clips = clips.items,
            .eqs = eqs.items,
            .armed = t.arm,
            .input = t.input,
        };
    }
    g.tracks = tracks;
    return g;
}

const testing = std.testing;

test "compile: positions, solo/mute, slots stay stable and are reused" {
    const gpa = testing.allocator;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const x = [_]f32{0.5} ** 100;
    _ = try store.putCopy(1, 48000, &.{&x});
    var p: core.Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-x.wav", 48000, 1, 100);
    const a = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A") } })).created;
    const b = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("B") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = a, .media = 1, .start = core.time.quarters(1), .length = core.time.quarters(1) } });
    _ = try p.apply(gpa, .{ .set_track_solo = .{ .track = b, .on = true } });

    var slots: SlotMap = .{};
    const g1 = try compile(gpa, &p, &store, 48000, &slots);
    defer g1.destroy(gpa);
    try testing.expectEqual(@as(i64, 24000), g1.tracks[0].clips[0].start);
    try testing.expectEqual(@as(i64, 48000), g1.tracks[0].clips[0].end);
    try testing.expectEqual(@as(f32, 0), g1.tracks[0].gain[0]); // not soloed
    try testing.expect(g1.tracks[1].gain[0] > 0.7);
    const sa = g1.tracks[0].slot;
    const sb = g1.tracks[1].slot;
    try testing.expect(sa != sb);

    _ = try p.apply(gpa, .{ .remove_track = .{ .track = a } });
    const c = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("C"), .index = 0 } })).created;
    const g2 = try compile(gpa, &p, &store, 48000, &slots);
    defer g2.destroy(gpa);
    try testing.expectEqual(c, g2.tracks[0].id);
    try testing.expectEqual(sb, g2.tracks[1].slot); // B kept its slot
    try testing.expect(g2.tracks[0].slot != sb);
}
