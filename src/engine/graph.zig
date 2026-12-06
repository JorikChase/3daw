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
    /// Clip-pinned shaper lanes (on), applied to this clip's audio only while it plays, on a
    /// clock that starts at the clip's first sample.
    lanes: []const ShaperRef = &.{},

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

/// A shaper (device or lane) in a graph: the persistent DSP state (`box`, owned by the
/// `ShaperPool`, touched only by the audio thread while published) + this graph's settings.
pub const ShaperRef = struct {
    box: *ShaperBox,
    shape: core.project.Shape,
    bypass: bool = false,
};

/// Device chain order: EQs (index into `Track.eqs`) and shaper devices (into `Track.shapers`).
pub const Link = union(enum) { eq: u8, shaper: u16 };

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
    /// Track shaper lanes (on), on the song clock, applied to the clip sum before the chain.
    lanes: []const ShaperRef = &.{},
    /// Shaper devices (on the song clock), processed where `chain` puts them.
    shapers: []const ShaperRef = &.{},
    chain: []const Link = &.{},
};

/// Persistent state of one shaper device or lane (keyed by its core id). Allocated and freed on
/// the control thread; graphs count references so a box lives while any graph points at it.
pub const ShaperBox = struct {
    id: core.Id,
    shaper: dsp.shaper.Shaper,
    /// Time-remap window the ring was sized for (0 = no ring).
    ring_s: f64,
    refs: u32 = 0,
    in_pool: bool = true,
    /// Last compile that used it (pool sweep).
    used: u64 = 0,

    fn free(b: *ShaperBox, gpa: std.mem.Allocator) void {
        b.shaper.deinit(gpa);
        gpa.destroy(b);
    }

    fn unref(b: *ShaperBox, gpa: std.mem.Allocator) void {
        b.refs -= 1;
        if (b.refs == 0 and !b.in_pool) b.free(gpa);
    }
};

/// Control-thread pool of shaper states, carried across compiles in `SlotMap`.
pub const ShaperPool = struct {
    boxes: std.ArrayList(*ShaperBox) = .empty,
    compiles: u64 = 0,

    /// Box for `id`, created (with `prepare`) or replaced when it needs a bigger time ring.
    fn get(pool: *ShaperPool, gpa: std.mem.Allocator, id: core.Id, ring_s: f64, sample_rate: f64) !*ShaperBox {
        for (pool.boxes.items, 0..) |b, i| if (b.id == id) {
            if (b.ring_s >= ring_s and b.shaper.fs == sample_rate) {
                b.used = pool.compiles;
                return b;
            }
            // too small a ring: a fresh state (the old one lives on while graphs hold it)
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
            break;
        };
        try pool.boxes.ensureUnusedCapacity(gpa, 1);
        const b = try gpa.create(ShaperBox);
        errdefer gpa.destroy(b);
        b.* = .{ .id = id, .shaper = try dsp.shaper.Shaper.prepare(gpa, sample_rate, ring_s), .ring_s = ring_s, .used = pool.compiles };
        pool.boxes.appendAssumeCapacity(b);
        return b;
    }

    /// Drop boxes the latest compile did not use (freed once no graph holds them).
    fn sweep(pool: *ShaperPool, gpa: std.mem.Allocator) void {
        var i: usize = 0;
        while (i < pool.boxes.items.len) {
            const b = pool.boxes.items[i];
            if (b.used == pool.compiles) {
                i += 1;
                continue;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
        }
    }

    /// Call after every graph compiled with this pool has been destroyed.
    pub fn deinit(pool: *ShaperPool, gpa: std.mem.Allocator) void {
        for (pool.boxes.items) |b| {
            std.debug.assert(b.refs == 0);
            b.free(gpa);
        }
        pool.boxes.deinit(gpa);
    }
};

/// Time-remap needs a history ring of one cycle (+ margin); other targets need none.
fn ringSeconds(shape: *const core.project.Shape, bpm: f64, bpb: u8) f64 {
    if (shape.target != .time) return 0;
    const q = dsp.shaper.rateQuarters(shape.rate, bpb) orelse return @min(64, 1.0 / shape.free_hz + 0.1);
    // round up to powers of two so small tempo/rate edits keep the same box (and its history)
    return @min(64, std.math.ceilPowerOfTwoAssert(u64, @intFromFloat(@ceil(q * 60.0 / bpm + 0.1))));
}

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
    beats_per_bar: u8 = 4,
    /// Shaper boxes this graph references (released in `destroy`).
    boxes: []const *ShaperBox = &.{},

    pub fn destroy(g: *Graph, gpa: std.mem.Allocator) void {
        for (g.boxes) |b| b.unref(gpa);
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
    shapers: ShaperPool = .{},

    /// Frees the shaper states; every graph compiled with this map must be destroyed first.
    pub fn deinit(m: *SlotMap, gpa: std.mem.Allocator) void {
        m.shapers.deinit(gpa);
    }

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
    g.* = .{ .arena = .init(gpa), .sample_rate = sample_rate, .bpm = p.tempo_bpm, .revision = p.revision, .tracks = &.{}, .beats_per_bar = p.beats_per_bar };
    errdefer g.destroy(gpa);
    const a = g.arena.allocator();
    slots.shapers.compiles += 1;
    var boxes: std.ArrayList(*ShaperBox) = .empty;
    // `g.boxes` always lists exactly the boxes referenced so far, so errdefer destroy unrefs them.
    const Ctx = struct {
        gpa: std.mem.Allocator,
        a: std.mem.Allocator,
        g: *Graph,
        boxes: *std.ArrayList(*ShaperBox),
        pool: *ShaperPool,
        sr: f64,
        bpm: f64,
        bpb: u8,
        fn ref(c: @This(), id: core.Id, shape: core.project.Shape, bypass: bool) !ShaperRef {
            try c.boxes.ensureUnusedCapacity(c.a, 1);
            const b = try c.pool.get(c.gpa, id, ringSeconds(&shape, c.bpm, c.bpb), c.sr);
            b.refs += 1;
            c.boxes.appendAssumeCapacity(b);
            c.g.boxes = c.boxes.items;
            return .{ .box = b, .shape = shape, .bypass = bypass };
        }
    };
    const sc: Ctx = .{ .gpa = gpa, .a = a, .g = g, .boxes = &boxes, .pool = &slots.shapers, .sr = sample_rate, .bpm = p.tempo_bpm, .bpb = p.beats_per_bar };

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
            var clanes: std.ArrayList(ShaperRef) = .empty;
            for (t.lanes.items) |l| if (l.on and l.clip == c.id) try clanes.append(a, try sc.ref(l.id, l.shape, false));
            try clips.append(a, .{
                .lanes = clanes.items,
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
        var shapers: std.ArrayList(ShaperRef) = .empty;
        var chain: std.ArrayList(Link) = .empty;
        for (t.devices.items) |d| switch (d.kind) {
            .eq => {
                if (eqs.items.len == max_devices) {
                    g.dropped_devices += 1;
                    continue;
                }
                try chain.append(a, .{ .eq = @intCast(eqs.items.len) });
                try eqs.append(a, .{ .id = d.id, .bypass = d.bypass, .bands = d.eq });
            },
            .shaper => {
                try chain.append(a, .{ .shaper = @intCast(shapers.items.len) });
                try shapers.append(a, try sc.ref(d.id, d.shape, d.bypass));
            },
            // Plugin instances arrive with the plugin host (phase B part 2); pass-through until then.
            .plugin => {},
        };
        var tlanes: std.ArrayList(ShaperRef) = .empty;
        for (t.lanes.items) |l| if (l.on and l.clip == core.project.none) try tlanes.append(a, try sc.ref(l.id, l.shape, false));

        gt.* = .{
            .id = t.id,
            .slot = slot_of[ti].?,
            .gain = .{ gl, gr },
            .clips = clips.items,
            .eqs = eqs.items,
            .armed = t.arm,
            .input = t.input,
            .lanes = tlanes.items,
            .shapers = shapers.items,
            .chain = chain.items,
        };
    }
    g.tracks = tracks;
    slots.shapers.sweep(gpa); // only after success: a failed compile keeps the live states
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
