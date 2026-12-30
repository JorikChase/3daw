//! Immutable compiled graph. Built from `core.Project` + `io.MediaStore` on the control (UI)
//! thread, published to the audio thread through `core.rt.Slot`, never mutated afterwards.
//! Everything the audio thread needs is copied in (gains, positions, EQ bands); clip samples are
//! slices into MediaStore buffers, which are immutable and outlive the engine (io/media.zig).
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
pub const plugins = @import("plugins");
const src = @import("src.zig");
pub const automation = @import("automation.zig");
pub const sched = @import("sched.zig");
pub const midi = @import("midi.zig");
/// M5 FX devices (compressor, delay, saturator, limiter, multiband).
pub const fx = @import("fx.zig");
/// EQ v2 (D61): pooled EQ state, phase modes, analyzer rings.
pub const eq2 = @import("eq2.zig");

pub const max_tracks = 256;
/// EQ devices per track that get processed (more are compiled out and counted in `dropped_devices`).
pub const max_devices = 32;
pub const max_block = 4096;
/// M4 mixer: group + return buses with their own input buffer (more act as plain tracks).
pub const max_buses = 64;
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
    /// Engine samples from the exact (fractional) clip start to `start` (0 ≤ phase < 1): the SRC
    /// path reads the source that much further in, so resampled media keeps sub-sample timing.
    phase: f64 = 0,
    cutoff: f64,
    gain: f32,
    /// Fade lengths in engine samples, measured from `fade_start` / back from `fade_end`.
    fade_in: i64 = 0,
    fade_out: i64 = 0,
    /// The edges the fades count from: the whole clip's, also on one pass of a looped clip.
    fade_start: i64 = 0,
    fade_end: i64 = 0,
    fade_shape: core.project.FadeShape = .equal_power,
    /// D100: Live's clip-edge declick (edges no other clip abuts), `dk_len` samples long
    /// (`liveDeclick`), from the core clip's outer first sample `dk_start` / back from its outer
    /// end `dk_end` (a looped clip's passes share them).
    dk_in: bool = false,
    dk_out: bool = false,
    dk_len: i64 = 0,
    dk_start: i64 = 0,
    dk_end: i64 = 0,
    /// Clip-pinned shaper lanes (on), applied to this clip's audio only while it plays, on a
    /// clock that starts at the clip's first sample.
    lanes: []const ShaperRef = &.{},
    /// M4 stretch: set for a warped clip (then offset/ratio/cutoff are unused). `warp_key`
    /// identifies clip + settings so a phase-vocoder voice survives graph swaps that change
    /// nothing about this clip.
    warp: ?*const dsp.stretch.Source = null,
    warp_key: u64 = 0,
    /// A54 clip gain envelope: breakpoints in timeline samples (sorted), linear in dB between
    /// them, flat outside; empty = static gain only.
    env: []const EnvPt = &.{},

    /// Envelope gain (linear) at timeline sample `t`. Pure function of `t` like `fadeGain`.
    pub fn envGain(c: *const Clip, t: i64) f32 {
        const e = c.env;
        if (e.len == 0) return 1;
        const x: f64 = @floatFromInt(t);
        if (x <= e[0].s) return dsp.dbToLin(e[0].db);
        if (x >= e[e.len - 1].s) return dsp.dbToLin(e[e.len - 1].db);
        var lo: usize = 0;
        var hi: usize = e.len - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (e[mid].s <= x) lo = mid else hi = mid;
        }
        const span = e[hi].s - e[lo].s;
        const k: f32 = if (span > 0) @floatCast((x - e[lo].s) / span) else 1;
        return dsp.dbToLin(e[lo].db + (e[hi].db - e[lo].db) * k);
    }

    /// Static gain × fades × envelope at timeline sample `t`.
    pub inline fn gainAt(c: *const Clip, t: i64) f32 {
        return c.gain * c.fadeGain(t) * c.envGain(t) * c.declickGain(t);
    }

    /// Whether the gain varies over the clip (fades, envelope, declick): else `gain` is constant.
    pub inline fn varies(c: *const Clip) bool {
        return c.fade_in > 0 or c.fade_out > 0 or c.env.len > 0 or c.dk_in or c.dk_out;
    }

    /// Live's declick at timeline sample `t`: 0 on the clip's first (last) sample, 1 from
    /// `dk_len` samples in. Pure function of `t`.
    pub inline fn declickGain(c: *const Clip, t: i64) f32 {
        var g: f32 = 1;
        const p = t - c.dk_start;
        if (c.dk_in and p < c.dk_len) g = liveDeclick(p, c.dk_len);
        const q = c.dk_end - 1 - t;
        if (c.dk_out and q < c.dk_len) g *= liveDeclick(q, c.dk_len);
        return g;
    }

    /// Fade gain at timeline sample `t` (start ≤ t < end). Fade-in: 0 at the first sample;
    /// fade-out mirrors it, 0 at the last sample. Pure function of `t`, so realtime and offline
    /// (any block size) agree bit for bit.
    pub inline fn fadeGain(c: *const Clip, t: i64) f32 {
        const p = t - c.fade_start;
        if (p < c.fade_in) return fadeCurve(c.fade_shape, @as(f32, @floatFromInt(p)) / @as(f32, @floatFromInt(c.fade_in)));
        const q = c.fade_end - 1 - t;
        if (q < c.fade_out) return fadeCurve(c.fade_shape, @as(f32, @floatFromInt(q)) / @as(f32, @floatFromInt(c.fade_out)));
        return 1;
    }
};

pub const EnvPt = struct { s: f64, db: f32 };

/// D100 render parity: Live's clip-edge declick, measured on Live 12.2.7 at 48 kHz (P2's clips,
/// report §3g): a smoothstep 3u² − 2u³ over 192 samples (4 ms), evaluated every 32 samples and
/// linear in between, counted from the clip's first sample (or back from its last). `p` = samples
/// from the edge, `n` = ramp length (192 at 48 kHz; other rates scale it, unmeasured).
pub fn liveDeclick(p: i64, n: i64) f32 {
    if (p >= n) return 1;
    if (p <= 0) return 0;
    const x = 6 * @as(f64, @floatFromInt(p)) / @as(f64, @floatFromInt(n));
    const k = @floor(x);
    const ss = struct {
        fn f(u: f64) f64 {
            return u * u * (3 - 2 * u);
        }
    }.f;
    const g0 = ss(k / 6);
    const g1 = ss(@min(1, (k + 1) / 6));
    return @floatCast(g0 + (g1 - g0) * (x - k));
}

/// Live's declick length in engine samples (4 ms: 192 at 48 kHz).
pub fn liveDeclickLen(sample_rate: f64) i64 {
    return @intFromFloat(@round(0.004 * sample_rate));
}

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
    // ---- EQ v2
    box: *eq2.EqBox,
    set: eq2.Settings,
    /// Track id of the external key (dynamic bands set to external), resolved like `FxRef`.
    key_track: core.Id = core.project.none,
    key: ?u16 = null,
    key_pdc: u32 = 0,
    key_delay: ?*DelayBox = null,
    latency: u32 = 0,
};

/// A shaper (device or lane) in a graph: the persistent DSP state (`box`, owned by the
/// `ShaperPool`, touched only by the audio thread while published) + this graph's settings.
pub const ShaperRef = struct {
    box: *ShaperBox,
    shape: core.project.Shape,
    bypass: bool = false,
    /// Song sample of this shaper's clock origin (clip-pinned lanes: the clip start).
    origin: f64 = 0,
    /// D63: where the curve comes from when `shape.input` is set (resolved once per compile).
    input: CurveInput = .none,
    /// D192: the lane plays placed blocks (null: its curve loops over the whole song).
    placed: ?*const dsp.shaper.placed.Lane = null,
    /// Song sample the blocks' positions count from (clip lanes: the clip's first sample).
    placed_origin: i64 = 0,
};

/// D63 curve input of a shaper: another shape on its own clock (a lane / module / LFO), or an
/// automation lane's points (engine samples).
pub const CurveInput = union(enum) {
    none,
    shape: struct { shape: core.project.Shape, origin: f64 },
    points: struct { pts: []const automation.Point, placed: ?*const dsp.shaper.placed.Lane },
    /// D192: a lane with blocks; between them it reads the tool's rest value.
    placed: struct { lane: *const dsp.shaper.placed.Lane, origin: f64, phase: f32, rest: f32 },

    /// The input's value 0..1 at song sample `x`.
    pub fn at(ci: *const CurveInput, x: f64, bpm: f64, sr: f64, bpb: u8) f32 {
        return switch (ci.*) {
            .none => 0,
            .placed => |pl| pl.lane.valueAt(x - pl.origin, pl.phase, pl.rest),
            .shape => |sh| blk: {
                const cyc = dsp.shaper.cycleLengthSig(&sh.shape, bpm, sr, bpb);
                break :blk @floatCast(dsp.shaper.evalShape64(&sh.shape, if (cyc > 0) (x - sh.origin) / cyc else 0));
            },
            .points => |pts| blk: {
                const t: automation.Target = .{ .addr = .{ .owner = 0, .param = 0 }, .kind = .track_gain, .base = 0, .points = pts.pts, .placed = pts.placed };
                break :blk t.auto(@intFromFloat(@floor(x)));
            },
        };
    }
};

fn resolveInput(a: std.mem.Allocator, p: *const core.Project, id: core.Id, bpm: f64, sr: f64) !CurveInput {
    if (id == core.project.none) return .none;
    if (p.findLane(id)) |loc| {
        const l = &p.tracks.items[loc.track].lanes.items[loc.lane];
        var origin: f64 = 0;
        if (l.clip != core.project.none) if (p.findClip(l.clip)) |cl| {
            origin = @round(core.time.tickToSample(p.tracks.items[cl.track].clips.items[cl.clip].start, bpm, sr));
        };
        if (try compileBlocks(a, p, id, bpm, sr)) |pl| return .{ .placed = .{ .lane = pl.lane, .origin = @floatFromInt(pl.origin), .phase = l.shape.phase, .rest = core.project.restY(l.shape.target) } };
        return .{ .shape = .{ .shape = l.shape, .origin = origin } };
    }
    if (p.findModulator(id)) |loc| {
        const m = &p.tracks.items[loc.track].modulators.items[loc.index];
        if (m.kind == .lfo) return .{ .shape = .{ .shape = m.shape, .origin = 0 } };
        return .none;
    }
    if (p.findAutoLane(id)) |loc| {
        const pts = try automation.compilePoints(a, p.tracks.items[loc.track].auto_points.items, id, bpm, sr);
        const pl = try compileBlocks(a, p, id, bpm, sr);
        return if (pts.len == 0 and pl == null) .none else .{ .points = .{ .pts = pts, .placed = if (pl) |x| x.lane else null } };
    }
    return .none; // a removed source: the shape's own curve
}

const Placed = struct { lane: *const dsp.shaper.placed.Lane, origin: i64, longest: f64 };

/// D192: the blocks of lane (or shaper device) `id` in samples, sorted; where two overlap (only
/// after concurrent edits) the later start wins, then the newer block. null = it has none.
fn compileBlocks(a: std.mem.Allocator, p: *const core.Project, id: core.Id, bpm: f64, sr: f64) !?Placed {
    const o = core.blocks.ownerOf(p, id) orelse return null;
    const t = &p.tracks.items[o.track];
    if (!core.blocks.hasAny(t, id)) return null;
    const params: [core.project.module_params]f32 = if (p.findLane(id)) |l| t.lanes.items[l.lane].shape.p else if (p.findDevice(id)) |l| t.devices.items[l.device].shape.p else @splat(0);
    const list = try core.blocks.of(a, t, id);
    var base: core.Tick = 0;
    if (o.clip != core.project.none) if (p.findClip(o.clip)) |l| {
        base = p.tracks.items[l.track].clips.items[l.clip].start;
    };
    const tick_s = core.time.tickToSample(1, bpm, sr);
    const origin = clipEdge(core.time.tickToSample(base, bpm, sr), tick_s);
    const Seg = dsp.shaper.placed.Seg;
    const Item = struct { seg: Seg, on: bool };
    var out: std.ArrayList(Item) = .empty;
    var rest: std.ArrayList(Item) = .empty;
    var longest: f64 = 0;
    for (list) |*b| {
        const s = clipEdge(core.time.tickToSample(base + b.start, bpm, sr), tick_s) - origin;
        const e = clipEdge(core.time.tickToSample(base + b.end(), bpm, sr), tick_s) - origin;
        if (e <= s) continue;
        const w = @max(1, core.time.tickToSample(b.loop, bpm, sr));
        longest = @max(longest, w);
        rest.clearRetainingCapacity();
        while (out.items.len > 0 and out.items[out.items.len - 1].seg.b > s) {
            const top = out.pop().?;
            if (top.seg.b > e) {
                var right = top;
                right.seg.a = @max(e, top.seg.a);
                try rest.append(a, right);
            }
            if (top.seg.a < s) {
                var left = top;
                left.seg.b = s;
                try out.append(a, left);
                break;
            }
        }
        try out.append(a, .{ .on = b.on, .seg = .{ .a = s, .b = e, .org = @floatFromInt(clipEdge(core.time.tickToSample(base + b.start - b.offset, bpm, sr), tick_s) - origin), .w = w, .own = b.own, .shape = b.shape } });
        while (rest.pop()) |x| try out.append(a, x);
    }
    var segs: std.ArrayList(Seg) = .empty;
    for (out.items) |x| if (x.on) try segs.append(a, x.seg);
    dsp.shaper.placed.joinUp(segs.items, &params);
    const lane = try a.create(dsp.shaper.placed.Lane);
    lane.* = .{ .segs = segs.items, .hash = dsp.shaper.placed.hashOf(segs.items) };
    return .{ .lane = lane, .origin = origin, .longest = longest / sr };
}

/// Device chain order: EQs (index into `Track.eqs`), shaper devices (`Track.shapers`) and
/// plugin instances (`Track.plugins`).
pub const Link = union(enum) { eq: u8, shaper: u16, plugin: u16, fx: u16 };

/// A plugin device in a graph: the live instance (owned by the `PluginPool`).
pub const PluginRef = struct { box: *PluginBox, bypass: bool };

/// Loads plugin instances for the graph compiler (the app owns the plugin host). Main thread.
/// Returning null leaves that device as a pass-through (missing plugin, load error).
pub const PluginLoader = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (ctx: ?*anyopaque, device: core.Id, ref: *const core.project.PluginRef, sample_rate: f64, max_block: u32) ?*plugins.Instance,
};

pub const PluginBox = struct {
    id: core.Id,
    inst: *plugins.Instance,
    format: core.project.PluginFormat,
    uid: core.Name,
    sandbox: bool,
    refs: u32 = 0,
    in_pool: bool = true,
    used: u64 = 0,

    fn free(b: *PluginBox, gpa: std.mem.Allocator) void {
        b.inst.deinit();
        gpa.destroy(b);
    }

    fn unref(b: *PluginBox, gpa: std.mem.Allocator) void {
        b.refs -= 1;
        if (b.refs == 0 and !b.in_pool) b.free(gpa);
    }

    fn matches(b: *const PluginBox, r: *const core.project.PluginRef) bool {
        return b.format == r.format and b.sandbox == r.sandbox and std.mem.eql(u8, b.uid.slice(), r.uid.slice());
    }
};

/// Control-thread pool of plugin instances by device id (like `ShaperPool`): an instance lives as
/// long as its device does, across graph swaps; replaced when format/uid/sandbox change.
pub const PluginPool = struct {
    boxes: std.ArrayList(*PluginBox) = .empty,
    loader: ?PluginLoader = null,
    /// Failed loads by device id (not retried every compile).
    failed: std.ArrayList(core.Id) = .empty,

    fn get(pool: *PluginPool, gpa: std.mem.Allocator, compiles: u64, id: core.Id, r: *const core.project.PluginRef, sample_rate: f64) !?*PluginBox {
        for (pool.boxes.items, 0..) |b, i| if (b.id == id) {
            if (b.matches(r)) {
                b.used = compiles;
                return b;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
            break;
        };
        const ld = pool.loader orelse return null;
        for (pool.failed.items) |f| if (f == id) return null;
        try pool.boxes.ensureUnusedCapacity(gpa, 1);
        try pool.failed.ensureUnusedCapacity(gpa, 1);
        const inst = ld.load(ld.ctx, id, r, sample_rate, max_block) orelse {
            pool.failed.appendAssumeCapacity(id);
            return null;
        };
        const b = gpa.create(PluginBox) catch |e| {
            inst.deinit();
            return e;
        };
        b.* = .{ .id = id, .inst = inst, .format = r.format, .uid = r.uid, .sandbox = r.sandbox, .used = compiles };
        pool.boxes.appendAssumeCapacity(b);
        return b;
    }

    fn sweep(pool: *PluginPool, gpa: std.mem.Allocator, compiles: u64) void {
        var i: usize = 0;
        while (i < pool.boxes.items.len) {
            const b = pool.boxes.items[i];
            if (b.used == compiles) {
                i += 1;
                continue;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
        }
    }

    /// Forget failed loads (e.g. after a rescan) so the next compile tries again.
    pub fn retryFailed(pool: *PluginPool) void {
        pool.failed.clearRetainingCapacity();
    }

    /// Live instance of a device (main thread: params, state, editor, idle).
    pub fn instance(pool: *const PluginPool, device: core.Id) ?*plugins.Instance {
        for (pool.boxes.items) |b| if (b.id == device) return b.inst;
        return null;
    }

    pub fn deinit(pool: *PluginPool, gpa: std.mem.Allocator) void {
        for (pool.boxes.items) |b| {
            std.debug.assert(b.refs == 0);
            b.free(gpa);
        }
        pool.boxes.deinit(gpa);
        pool.failed.deinit(gpa);
    }
};

/// Per-track delay line for plugin delay compensation (persistent across swaps, keyed by track).
pub const DelayBox = struct {
    id: core.Id,
    ring: [2][]f32,
    pos: usize = 0,
    refs: u32 = 0,
    in_pool: bool = true,
    used: u64 = 0,

    fn free(b: *DelayBox, gpa: std.mem.Allocator) void {
        gpa.free(b.ring[0]);
        gpa.free(b.ring[1]);
        gpa.destroy(b);
    }

    fn unref(b: *DelayBox, gpa: std.mem.Allocator) void {
        b.refs -= 1;
        if (b.refs == 0 and !b.in_pool) b.free(gpa);
    }

    /// Delay `l`/`r` in place by `d` samples (d < ring length). Audio thread.
    pub fn process(b: *DelayBox, d: usize, l: []f32, r: []f32) void {
        const n = b.ring[0].len;
        const mask = n - 1;
        for (l, r) |*x, *y| {
            b.ring[0][b.pos] = x.*;
            b.ring[1][b.pos] = y.*;
            const rd = (b.pos + n - d) & mask;
            x.* = b.ring[0][rd];
            y.* = b.ring[1][rd];
            b.pos = (b.pos + 1) & mask;
        }
    }
};

pub const DelayPool = struct {
    boxes: std.ArrayList(*DelayBox) = .empty,

    fn get(pool: *DelayPool, gpa: std.mem.Allocator, compiles: u64, id: core.Id, delay: usize) !*DelayBox {
        for (pool.boxes.items, 0..) |b, i| if (b.id == id) {
            if (b.ring[0].len > delay) {
                b.used = compiles;
                return b;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
            break;
        };
        try pool.boxes.ensureUnusedCapacity(gpa, 1);
        const len = std.math.ceilPowerOfTwoAssert(usize, @max(delay + 1, 1024));
        const l = try gpa.alloc(f32, len);
        errdefer gpa.free(l);
        const r = try gpa.alloc(f32, len);
        errdefer gpa.free(r);
        @memset(l, 0);
        @memset(r, 0);
        const b = try gpa.create(DelayBox);
        b.* = .{ .id = id, .ring = .{ l, r }, .used = compiles };
        pool.boxes.appendAssumeCapacity(b);
        return b;
    }

    fn sweep(pool: *DelayPool, gpa: std.mem.Allocator, compiles: u64) void {
        var i: usize = 0;
        while (i < pool.boxes.items.len) {
            const b = pool.boxes.items[i];
            if (b.used == compiles) {
                i += 1;
                continue;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
        }
    }

    pub fn deinit(pool: *DelayPool, gpa: std.mem.Allocator) void {
        for (pool.boxes.items) |b| {
            std.debug.assert(b.refs == 0);
            b.free(gpa);
        }
        pool.boxes.deinit(gpa);
    }
};

/// D201: compiled Effect Region on an Effect Layer track (positions in song samples).
pub const FxRegion = struct {
    start_s: i64,
    end_s: i64,
    fade_in_s: i64,
    fade_out_s: i64,
    fade_shape: core.project.FadeShape,
    mix: f32,
    tail: core.fx_layer.TailMode,
};

pub const Track = struct {
    id: core.Id,
    /// Index into the renderer's persistent state pool (stable per track id).
    slot: u16,
    /// Linear L/R gain = fader × pan law × audible (mute/solo resolved).
    gain: [2]f32,
    clips: []const Clip,
    /// Latency (samples behind song time) of the signal at the chain input (`in_align`: a bus
    /// track's summed input; 0 for a normal track) and after the chain + its compensation delay
    /// (`out_align`: at the fader, = its destination's input latency). Automation is evaluated
    /// that much earlier so it lands on the audio it belongs to; export taps are shifted by it.
    in_align: u32 = 0,
    out_align: u32 = 0,
    /// Freeze: the frozen audio plays this late (the chain latency it replaces).
    frozen_delay: u32 = 0,
    /// Freeze (docs/export.md): this rendered audio plays instead of the clips, session clips,
    /// notes, lanes and device chain (devices stay compiled, so plug-ins stay loaded).
    frozen: ?Clip = null,
    /// D201 Effect Layer: compiled regions, wet-only flag, and PDC-aligned dry bypass delay.
    is_fx_layer: bool = false,
    fx_wet_only: bool = false,
    fx_has_ring_out: bool = false,
    fx_regions: []const FxRegion = &.{},
    fx_chain_lat: u32 = 0,
    fx_dry_delay: ?*DelayBox = null,
    fx_declick_s: i64 = 0,
    eqs: []const Eq,
    armed: bool,
    input: u8,
    /// Track shaper lanes (on), on the song clock, applied to the clip sum before the chain.
    lanes: []const ShaperRef = &.{},
    /// Shaper devices (on the song clock), processed where `chain` puts them.
    shapers: []const ShaperRef = &.{},
    plugins: []const PluginRef = &.{},
    chain: []const Link = &.{},
    /// Plugin delay compensation: extra delay so every track lines up with the slowest one.
    pdc: u32 = 0,
    delay: ?*DelayBox = null,
    /// M3: automated / modulated parameters of this track and its devices.
    targets: []const automation.Target = &.{},
    /// Mute/solo resolved (1 or 0) times the crossfader gain, for per-sample gain when gain/pan
    /// are automated.
    audible: f32 = 1,
    gain_db: f32 = 0,
    pan: f32 = 0,
    /// D155: stereo width at the fader (0 mono .. 1 unchanged .. 2), applied before gain/pan.
    width: f32 = 1,
    /// M4: notes of the MIDI clips (sorted) and the instrument (index into `plugins`) they go to.
    notes: []const midi.NoteC = &.{},
    instrument: ?u16 = null,
    /// Native instruments (docs/instruments.md): the instrument as an index into `fxs`.
    inst_fx: ?u16 = null,
    /// MPE output (VST3/AU member channels) and whether note expressions are sent at all.
    mpe: bool = false,
    expr: bool = false,
    /// Armed MIDI track: live input is monitored through its instrument.
    midi_armed: bool = false,
    /// D117 Live's Monitor switch: live input plays through the instrument (In: always, Auto:
    /// while armed, Off: never). Recording still follows `midi_armed`.
    midi_monitor: bool = false,
    /// M5 MIDI: input filter (source id from `midi.sourceId`, 0 = all; channel 1..16, 0 = all).
    midi_src: u16 = 0,
    midi_ch: u8 = 0,
    // M4 mixer
    /// Input bus (group: its children; return: the sends aimed at it), added before the chain.
    bus: ?u16 = null,
    /// Group/return: balance pan (unity at centre) instead of the equal-power law.
    balance: bool = false,
    /// Output bus (the parent group's); null = the master.
    dest: ?u16 = null,
    sends: []const SendC = &.{},
    // ---- M5 FX
    fxs: []const fx.FxRef = &.{},
    /// EQ v2 collision view: this track's post-chain signal also goes to these analyzer rings.
    ana_taps: []const *dsp.analyzer.Ring = &.{},
    /// This track keys a compressor: its post-chain signal goes to renderer tap `sc_tap`.
    sc_tap: ?u16 = null,
    /// Delay at the chain input so a late-arriving key lines up (sidechain PDC).
    pre: u32 = 0,
    pre_delay: ?*DelayBox = null,
    // ---- D75 Session view
    /// Session clips of this track (one per filled slot).
    session: []const SClip = &.{},
    /// Scene index → index into `session` (-1 = empty slot); length = the project's scenes.
    slots: []const i16 = &.{},
};

/// D75: one session clip, ready to loop. Audio: `audio` is compiled at timeline 0, so sample
/// `k` of the loop is the clip at timeline sample `k`. MIDI: `notes` in samples from 0.
pub const SClip = struct {
    id: core.Id,
    scene: u16,
    /// Loop length (samples, > 0).
    len: i64,
    audio: ?Clip = null,
    notes: []const midi.NoteC = &.{},
    launch: core.project.session.Launch,
    /// Launch quantisation step (ticks; null = launch at once).
    quant: ?core.Tick,
};

/// M4: one send, resolved. `gain` includes the send level, mute/solo and (post-fader) the fader.
pub const SendC = struct {
    bus: u16,
    gain: f32,
    pre: bool,
    /// Delay aligning this send with the return's other inputs (PDC).
    pdc: u32 = 0,
    delay: ?*DelayBox = null,
    /// Drum rack pad send A (0) / B (1): the source is the instrument's pad-send mix, not the
    /// post-chain signal.
    pad: ?u1 = null,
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
    /// Perf pass: content keys that have clip gain points (sorted; compile-time only). Clips
    /// without one skip `contentGainPoints`, whose home-track search scans every clip.
    env_keys: []const core.Id = &.{},
    /// Parallel render schedule (sched.zig), built at compile.
    sched: sched.Sched = .{},
    /// Shaper boxes this graph references (released in `destroy`).
    boxes: []const *ShaperBox = &.{},
    plugin_boxes: []const *PluginBox = &.{},
    delay_boxes: []const *DelayBox = &.{},
    /// Graph-wide plugin latency (samples): every track's output is delayed by this much.
    latency: u32 = 0,
    /// M3: every modulator that is on (routes index into this).
    mods: []const automation.ModC = &.{},
    /// M4 stretch: warped clips played unwarped because their markers were unusable (< 2).
    warp_fallbacks: u32 = 0,
    /// Warped clips whose markers run at the media's own speed with no pitch change: played on
    /// the plain path (bit-exact, no stretcher cost).
    warp_natural: u32 = 0,
    /// Some clip runs through a stretch voice (`Renderer.primeVoices` has something to do).
    stretched: bool = false,
    /// M4: processing order (indices into `tracks`): children before their groups, every
    /// non-return before the returns. Empty = `tracks` in order.
    order: []const u16 = &.{},
    n_buses: u16 = 0,
    // ---- M5 FX
    fx_boxes: []const *fx.FxBox = &.{},
    /// D194: the synth engines this graph refers to (before their boxes let go).
    station_engs: []const *fx.station.Eng = &.{},
    // ---- EQ v2
    eq_boxes: []const *eq2.EqBox = &.{},
    eq_kernels: []const *eq2.Kernel = &.{},
    /// Sidechain key taps in use, and keys ignored (cycle, missing track, too many taps).
    n_taps: u16 = 0,
    sc_dropped: u32 = 0,
    // ---- D75 Session view
    n_scenes: u16 = 0,
    /// Global launch quantisation step (ticks; null = none): track stop buttons, scenes.
    launch_quant: ?core.Tick = null,

    pub fn destroy(g: *Graph, gpa: std.mem.Allocator) void {
        for (g.boxes) |b| b.unref(gpa);
        for (g.plugin_boxes) |b| b.unref(gpa);
        for (g.delay_boxes) |b| b.unref(gpa);
        for (g.station_engs) |e| e.refs -= 1;
        for (g.fx_boxes) |b| b.unref(gpa);
        for (g.eq_boxes) |b| b.unref(gpa);
        for (g.eq_kernels) |k| eq2.unrefKernel(k, gpa);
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
    plugins: PluginPool = .{},
    delays: DelayPool = .{},
    onsets: OnsetCache = .{},
    fxs: fx.FxPool = .{},
    eqs: eq2.EqPool = .{},

    /// Frees the shaper/plugin/delay states; every graph compiled with this map must be destroyed first.
    pub fn deinit(m: *SlotMap, gpa: std.mem.Allocator) void {
        m.shapers.deinit(gpa);
        m.plugins.deinit(gpa);
        m.delays.deinit(gpa);
        m.onsets.deinit(gpa);
        m.fxs.deinit(gpa);
        m.eqs.deinit(gpa);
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

// ---------------------------------------------------------------- M4 stretch

/// Onset lists per media buffer for `beats` and transient anchoring (computed once per buffer on
/// the control thread; graphs copy what they use into their arena, so entries can be freed at
/// any time). Keyed by buffer address + length + a sample fingerprint.
pub const OnsetCache = struct {
    map: std.AutoHashMapUnmanaged(u64, []f64) = .empty,

    fn keyOf(b: *const io.media.Buffer) u64 {
        var h = std.hash.Wyhash.init(0x0815);
        h.update(std.mem.asBytes(&@intFromPtr(b.channels[0].ptr)));
        h.update(std.mem.asBytes(&b.channels[0].len));
        h.update(std.mem.sliceAsBytes(b.channels[0][0..@min(256, b.channels[0].len)]));
        return h.final();
    }

    pub fn get(oc: *OnsetCache, gpa: std.mem.Allocator, b: *const io.media.Buffer) ![]const f64 {
        const k = keyOf(b);
        if (oc.map.get(k)) |v| return v;
        const on = try dsp.stretch.detectOnsets(gpa, b.channels[0], b.channels[if (b.channels.len > 1) 1 else 0], b.sample_rate);
        errdefer gpa.free(on);
        try oc.map.put(gpa, k, on);
        return on;
    }

    /// Beats: Live's slice points (`dsp.stretch.detectOnsetsLive`), cached next to the plain onsets.
    pub fn getBeats(oc: *OnsetCache, gpa: std.mem.Allocator, b: *const io.media.Buffer) ![]const f64 {
        const k = keyOf(b) ^ 0x4245_4154_5300_0001; // "BEATS"
        if (oc.map.get(k)) |v| return v;
        const on = try dsp.stretch.detectOnsetsLive(gpa, b.channels[0], b.channels[if (b.channels.len > 1) 1 else 0], b.sample_rate);
        errdefer gpa.free(on);
        try oc.map.put(gpa, k, on);
        return on;
    }

    /// R26 `hq`: the onsets of `b` that carry a low-band attack (`dsp.stretch.lowOnsets`, 6 dB
    /// rise below the `hq` crossover), cached next to the plain onsets.
    pub fn getLow(oc: *OnsetCache, gpa: std.mem.Allocator, b: *const io.media.Buffer) ![]const f64 {
        const k = keyOf(b) ^ 0x4c4f_5753_4554_0001; // "LOWSET"
        if (oc.map.get(k)) |v| return v;
        const on = try oc.get(gpa, b);
        const lo = try dsp.stretch.lowOnsets(gpa, b.channels[0], b.channels[if (b.channels.len > 1) 1 else 0], b.sample_rate, on, (dsp.stretch.HqParams{}).split, 6);
        errdefer gpa.free(lo);
        try oc.map.put(gpa, k, lo);
        return lo;
    }

    pub fn deinit(oc: *OnsetCache, gpa: std.mem.Allocator) void {
        var it = oc.map.valueIterator();
        while (it.next()) |v| gpa.free(v.*);
        oc.map.deinit(gpa);
    }
};

/// Complex Pro HQ band count (`dsp.stretch.HqParams.bands`): 4 = a window per band, 2 = R26's
/// two-resolution voice. Test-only A/B switch (`TDAW_HQ_BANDS=2`, read by the desktop app before
/// the engine starts); never saved.
pub var hq_bands: u8 = 4;

/// Beats: the pre-fix renderer (gaps when slowed down, hard cuts when sped up). Test-only A/B
/// switch (`TDAW_BEATS_LEGACY=1`, read by the desktop app before the engine starts); never saved.
pub var beats_legacy: bool = false;

/// Beats slice starts for Preserve = a note value: source frames at content ticks k · `step`
/// over the media (first = 0, strictly increasing, inside [0, frames)).
fn beatGrid(a: std.mem.Allocator, mk: []const core.project.WarpMarker, step: core.Tick, frames: f64) ![]const f64 {
    var out: std.ArrayList(f64) = .empty;
    try out.append(a, 0);
    const g: f64 = @floatFromInt(step);
    const lo = core.project.warpTickAt(mk, 0);
    const hi = core.project.warpTickAt(mk, frames);
    var k = @floor(lo / g) + 1;
    while (k * g < hi and out.items.len < 1 << 16) : (k += 1) {
        const f = core.project.warpFrameAt(mk, k * g);
        if (f <= out.items[out.items.len - 1] + 1 or f >= frames) continue;
        try out.append(a, f);
    }
    return out.items;
}

/// dsp.stretch settings for each warp mode (R13 §4).
pub fn warpAlgo(mode: core.project.WarpMode) struct { algo: dsp.stretch.Algo, pv: dsp.stretch.PvParams } {
    return switch (mode) {
        .repitch => .{ .algo = .repitch, .pv = .{} },
        .beats => .{ .algo = .beats, .pv = .{} },
        .tones => .{ .algo = .pv, .pv = .{ .n = 2048, .overlap = 4, .transients = false } },
        .texture => .{ .algo = .pv, .pv = .{ .n = 4096, .overlap = 4, .transients = false } },
        .complex => .{ .algo = .pv, .pv = .{ .n = 4096, .overlap = 4, .transients = true } },
        .complex_pro => .{ .algo = .pv, .pv = .{ .n = 4096, .overlap = 8, .transients = true } },
        // R26 + window per band: 32768 / 16384 / 8192 below ~1.9 kHz, the Complex Pro voice above
        .complex_pro_hq => .{ .algo = .hq, .pv = .{ .n = 4096, .overlap = 8, .transients = true } },
    };
}

/// The render-time description of a warped clip: its markers as a timeline-sample → source-frame
/// map (markers that break strict monotonicity, e.g. after a concurrent edit, are skipped).
/// Null if fewer than 2 usable markers remain (the clip then plays unwarped).
fn compileWarp(gpa: std.mem.Allocator, a: std.mem.Allocator, p: *const core.Project, t: *const core.Track, c: *const core.Clip, b: *const io.media.Buffer, start: i64, sr: f64, onsets: *OnsetCache) !?struct { src: ?*const dsp.stretch.Source, key: u64 } {
    _ = t;
    const all = try core.project.contentMarkers(gpa, p, c); // linked clips: shared markers
    defer gpa.free(all);
    var ms: std.ArrayList(core.project.WarpMarker) = .empty;
    for (all) |m| {
        if (ms.items.len > 0) {
            const last = ms.items[ms.items.len - 1];
            if (m.tick <= last.tick or m.frame <= last.frame) continue;
        }
        try ms.append(a, m);
    }
    if (ms.items.len < 2) return null;
    const mk = ms.items;
    // content tick at the clip's left edge, then each marker's timeline position
    const tau0 = core.project.warpTickAt(mk, @floatFromInt(c.offset));
    const spt = 60.0 / (p.tempo_bpm * @as(f64, @floatFromInt(core.time.ticks_per_quarter))) * sr; // samples per tick
    const ts = try a.alloc(f64, mk.len);
    const ss = try a.alloc(f64, mk.len);
    const c0: f64 = @floatFromInt(c.start);
    for (mk, ts, ss) |m, *tt, *s0| {
        tt.* = (c0 + @as(f64, @floatFromInt(m.tick)) - tau0) * spt;
        s0.* = @floatFromInt(m.frame);
    }
    const sel = warpAlgo(c.warp.mode);
    // natural speed everywhere (and no pitch, or re-pitch): nothing to stretch. Markers are
    // whole frames and ticks, so a natural-speed warp (e.g. an imported Live set's straight
    // warp at the set tempo) comes back a few 1e-7 off; within 1e-6 (≤ 1 sample per 20 s) it
    // plays the plain path, bit-exact.
    const rate = b.sample_rate / sr;
    if (c.warp.pitchFactor() == 1 or sel.algo == .repitch) {
        var natural = true;
        for (ts[0 .. ts.len - 1], ts[1..], ss[0 .. ss.len - 1], ss[1..]) |t0, t1, s0, s1| {
            if (@abs((s1 - s0) / (t1 - t0) - rate) > 1e-6 * rate) natural = false;
        }
        if (natural) return .{ .src = null, .key = 0 };
    }
    // Beats with Preserve on a note value: slices on that grid of content ticks, not onsets
    const grid: ?core.Tick = if (sel.algo == .beats) c.warp.preserve.ticks(p.beats_per_bar) else null;
    var on: []const f64 = if (grid) |g| try beatGrid(a, mk, g, @floatFromInt(b.channels[0].len)) else if (sel.algo == .beats) try a.dupe(f64, try onsets.getBeats(gpa, b)) else if (sel.algo == .hq or sel.pv.transients) try a.dupe(f64, try onsets.get(gpa, b)) else &.{};
    if (on.len > 0 and grid == null) { // clip view: the user's inserted / deleted transients (linked: shared)
        const marks = try core.project.contentTransients(gpa, p, c);
        defer gpa.free(marks);
        if (marks.len > 0) {
            const buf = try a.alloc(f64, on.len + marks.len + 1);
            buf[0] = 0; // the first segment always starts at frame 0
            const m = core.project.mergeTransients(on, marks, buf[1..]);
            on = if (m.len > 0 and m[0] == 0) m else buf[0 .. m.len + 1];
        }
    }
    // D100 render parity (provisional, from P2's renders; docs/tests/render-parity): in Beats, a
    // sped-up clip (source faster than natural at its start) that starts inside a slice (Live:
    // loop start past the sample start) begins a slice of its own at its first source frame, as
    // Live plays it; otherwise the slice that began before the clip runs on at natural speed and
    // the clip opens on earlier material (P2: 32 ms late at 1.31×, fixed to 0). Slowed-down clips
    // matched Live better without it, so they keep the running slice. A controlled Beats click
    // test in Live should pin the rule.
    if (sel.algo == .beats and c.offset > 0 and speedAt(ts, ss, @floatFromInt(c.offset)) > rate * (1 + 1e-6)) {
        const o: f64 = @floatFromInt(c.offset);
        var k: usize = 0;
        while (k < on.len and on[k] < o) k += 1;
        const near = (k < on.len and on[k] - o < 1) or (k > 0 and o - on[k - 1] < 1);
        if (!near) {
            const buf = try a.alloc(f64, on.len + 1);
            @memcpy(buf[0..k], on[0..k]);
            buf[k] = o;
            @memcpy(buf[k + 1 ..], on[k..]);
            on = buf;
        }
    }
    const lo_on: []const f64 = if (sel.algo == .hq) try a.dupe(f64, try onsets.getLow(gpa, b)) else &.{};
    const src_ = try a.create(dsp.stretch.Source);
    src_.* = .{
        .ch = .{ b.channels[0], b.channels[if (b.channels.len > 1) 1 else 0] },
        .mono = b.channels.len == 1,
        .map = .{ .t = ts, .s = ss },
        .origin = start,
        .pitch = c.warp.pitchFactor(),
        .rate = b.sample_rate / sr,
        .algo = sel.algo,
        .pv = sel.pv,
        .onsets = on,
        .lo_onsets = lo_on,
        .hq = .{ .bands = hq_bands },
        .beat_fade = 0.004 * sr,
        .beats = .{
            .loop = @enumFromInt(@intFromEnum(c.warp.transient_loop)),
            .envelope = c.warp.transient_env,
            // D100 round 6: Live's joins (12 ms, before the slice start) and loop turns (16 ms)
            .join = 0.012 * sr,
            .fade_out = 0.004 * sr,
            .turn_xfade = 0.016 * sr,
            .turn_hi = 0.023 * sr,
            .turn_lo = 0.015 * sr,
            .min_env = 0.005 * sr,
            .legacy = beats_legacy,
        },
    };
    var h = std.hash.Wyhash.init(c.id);
    h.update(std.mem.sliceAsBytes(ts));
    h.update(std.mem.sliceAsBytes(ss));
    h.update(std.mem.asBytes(&src_.pitch));
    h.update(std.mem.asBytes(&src_.rate));
    h.update(std.mem.asBytes(&start));
    h.update(std.mem.asBytes(&c.warp.mode));
    h.update(&.{ @intFromEnum(c.warp.preserve), @intFromEnum(c.warp.transient_loop), @intFromBool(beats_legacy) });
    h.update(std.mem.asBytes(&c.warp.transient_env));
    h.update(std.mem.sliceAsBytes(on)); // edited transients re-slice
    h.update(std.mem.asBytes(&@intFromPtr(b.channels[0].ptr)));
    return .{ .src = src_, .key = h.final() | 1 };
}

/// A54: a clip's gain breakpoints (source frames) as timeline samples, through the clip's warp
/// map when warped (≥ 2 usable markers) else at the media's own speed.
fn compileEnv(gpa: std.mem.Allocator, a: std.mem.Allocator, p: *const core.Project, c: *const core.Clip, b: *const io.media.Buffer, start: i64, sr: f64, env_keys: []const core.Id) ![]const EnvPt {
    const key = core.project.contentKey(c.link, c.id);
    if (std.sort.binarySearch(core.Id, env_keys, key, struct {
        fn order(k: core.Id, x: core.Id) std.math.Order {
            return std.math.order(k, x);
        }
    }.order) == null) return &.{};
    const pts = try core.project.contentGainPoints(gpa, p, c);
    defer gpa.free(pts);
    if (pts.len == 0) return &.{};
    var ms: []core.project.WarpMarker = &.{};
    defer gpa.free(ms);
    if (c.warp.on) {
        ms = try core.project.contentMarkers(gpa, p, c);
        if (ms.len < 2) {
            gpa.free(ms);
            ms = &.{};
        }
    }
    const out = try a.alloc(EnvPt, pts.len);
    const spt = 60.0 / (p.tempo_bpm * @as(f64, @floatFromInt(core.time.ticks_per_quarter))) * sr;
    const ratio = b.sample_rate / sr;
    for (pts, out) |g, *o| {
        const f: f64 = @floatFromInt(g.frame);
        o.db = g.db;
        if (ms.len >= 2) {
            const tau0 = core.project.warpTickAt(ms, @floatFromInt(c.offset));
            o.s = (@as(f64, @floatFromInt(c.start)) + core.project.warpTickAt(ms, f) - tau0) * spt;
        } else o.s = @as(f64, @floatFromInt(start)) + (f - @as(f64, @floatFromInt(c.offset))) / ratio;
    }
    // warp maps are monotonic, so the order holds; keep it sorted anyway
    std.mem.sort(EnvPt, out, {}, struct {
        fn lt(_: void, x: EnvPt, y: EnvPt) bool {
            return x.s < y.s;
        }
    }.lt);
    return out;
}

/// Compile `p` for an engine running at `sample_rate`.
/// One audio clip, compiled at its timeline position (`c.start`; 0 for a D75 session clip, which
/// the renderer plays at its own loop position). `pinned`: run its clip-pinned shaper lanes.
/// Emit Tune graph edits for one clip `c` and note `n` across all loop passes, warping through
/// `c`'s markers when `c.warp.on` and shifting finite targets by `c.warp` transpose + detune.
fn appendTuneClipEdits(
    gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    p: *const core.Project,
    c: *const core.Clip,
    n: core.project.TuneNote,
    sample_rate: f64,
    out: *std.ArrayList(dsp.tune.NoteEdit),
) !void {
    var mrate = sample_rate;
    for (p.media.items) |m| if (m.id == c.media) {
        mrate = m.sample_rate;
    };
    var warp_ms: std.ArrayList(core.project.WarpMarker) = .empty;
    defer warp_ms.deinit(gpa);
    if (c.warp.on) {
        const all = try core.project.contentMarkers(gpa, p, c);
        defer gpa.free(all);
        for (all) |m| {
            if (warp_ms.items.len > 0) {
                const last = warp_ms.items[warp_ms.items.len - 1];
                if (m.tick <= last.tick or m.frame <= last.frame) continue;
            }
            try warp_ms.append(gpa, m);
        }
    }
    const warped = warp_ms.items.len >= 2;
    const spt = 60.0 / (p.tempo_bpm * @as(f64, @floatFromInt(core.time.ticks_per_quarter))) * sample_rate;
    const k = sample_rate / mrate;
    const warp_st: f32 = if (c.warp.on) @as(f32, @floatFromInt(c.warp.transpose)) + c.warp.detune / 100.0 else 0;
    const tgt: f32 = if (n.target < 0) std.math.nan(f32) else n.target + warp_st;

    var pass_buf: [512]core.project.LoopPass = undefined;
    const passes = core.project.audioPasses(gpa, p, c, &pass_buf);
    for (passes) |ps| {
        const p_start = core.time.tickToSample(ps.start, p.tempo_bpm, sample_rate);
        const p_end = core.time.tickToSample(ps.start + ps.length, p.tempo_bpm, sample_rate);
        var s0: f64 = undefined;
        var s1: f64 = undefined;
        if (warped) {
            const tau0 = core.project.warpTickAt(warp_ms.items, @floatFromInt(ps.offset));
            const t0 = @as(f64, @floatFromInt(ps.start)) + core.project.warpTickAt(warp_ms.items, @floatFromInt(n.start)) - tau0;
            const t1 = @as(f64, @floatFromInt(ps.start)) + core.project.warpTickAt(warp_ms.items, @floatFromInt(n.end)) - tau0;
            s0 = std.math.clamp(t0 * spt, p_start, p_end);
            s1 = std.math.clamp(t1 * spt, p_start, p_end);
        } else {
            const off: f64 = @floatFromInt(ps.offset);
            s0 = std.math.clamp(p_start + (@as(f64, @floatFromInt(n.start)) - off) * k, p_start, p_end);
            s1 = std.math.clamp(p_start + (@as(f64, @floatFromInt(n.end)) - off) * k, p_start, p_end);
        }
        if (s1 <= s0) continue;
        try out.append(a, .{
            .start = @intFromFloat(@round(s0)),
            .end = @intFromFloat(@round(s1)),
            .target = tgt,
            .amount = n.amount,
            .speed_ms = n.speed_ms,
            .keep = n.keep,
        });
    }
}

/// Tune graph notes of device `dev` (on `t`) as song-sample edits, sorted by start. Supports
/// warped clips (`warp_markers` + transpose/detune), looped clips (`audioPasses`), and linked
/// clips (notes match every clip instance sharing the clip's content key).
fn tuneEdits(gpa: std.mem.Allocator, a: std.mem.Allocator, p: *const core.Project, t: *const core.Track, dev: core.Id, sample_rate: f64) ![]const dsp.tune.NoteEdit {
    var out: std.ArrayList(dsp.tune.NoteEdit) = .empty;
    for (t.tune_notes.items) |n| {
        if (n.device != dev) continue;
        const ref_link: core.Id = if (p.findClip(n.clip)) |loc| p.tracks.items[loc.track].clips.items[loc.clip].link else core.project.none;
        var matched = false;
        for (t.clips.items) |*c| {
            if (c.lane != core.project.none) continue;
            const same = c.id == n.clip or (c.link != core.project.none and (c.link == n.clip or (ref_link != core.project.none and c.link == ref_link)));
            if (!same) continue;
            matched = true;
            try appendTuneClipEdits(gpa, a, p, c, n, sample_rate, &out);
        }
        if (!matched) {
            if (p.findClip(n.clip)) |loc| {
                const c = &p.tracks.items[loc.track].clips.items[loc.clip];
                try appendTuneClipEdits(gpa, a, p, c, n, sample_rate, &out);
            }
        }
    }
    std.mem.sort(dsp.tune.NoteEdit, out.items, {}, struct {
        fn lt(_: void, x: dsp.tune.NoteEdit, y: dsp.tune.NoteEdit) bool {
            return x.start < y.start;
        }
    }.lt);
    return out.items;
}

/// Whether another clip on `cp`'s lane of `t` ends exactly at sample `at` (`side` = .start) or
/// starts there (`.end`): Live does not declick a clip edge that another clip abuts.
fn abutted(p: *const core.Project, t: *const core.Track, cp: *const core.Clip, at: i64, sample_rate: f64, tick_s: f64, side: enum { start, end }) bool {
    for (t.clips.items) |*o| {
        if (o.id == cp.id or o.lane != cp.lane) continue;
        const tick = if (side == .start) o.start + o.length else o.start;
        if (clipEdge(core.time.tickToSample(tick, p.tempo_bpm, sample_rate), tick_s) == at) return true;
    }
    return false;
}

fn compileAudioClip(g: *Graph, gpa: std.mem.Allocator, a: std.mem.Allocator, p: *const core.Project, t: *const core.Track, cp: *const core.Clip, store: ?*const io.MediaStore, sample_rate: f64, sc: anytype, slots: *SlotMap, pinned: bool, outer: ?*const core.Clip) CompileError!?Clip {
    const c = cp.*;
    const buf = if (store) |s| s.get(c.media) else null;
    const b = buf orelse {
        g.missing_media += 1;
        return null;
    };
    if (b.channels.len == 0 or b.frames() == 0) return null;
    const start_x = core.time.tickToSample(c.start, p.tempo_bpm, sample_rate);
    const tick_s = core.time.tickToSample(1, p.tempo_bpm, sample_rate);
    const start = clipEdge(start_x, tick_s);
    const end = clipEdge(core.time.tickToSample(c.start + c.length, p.tempo_bpm, sample_rate), tick_s);
    if (end <= start) return null;
    const ratio = b.sample_rate / sample_rate;
    var fi: i64 = 0;
    var fo: i64 = 0;
    // on a pass of a looped clip the fades still run over the whole clip (a fade can be longer
    // than a pass)
    const fc: *const core.Clip = outer orelse &c;
    const fs = if (outer == null) start else clipEdge(core.time.tickToSample(fc.start, p.tempo_bpm, sample_rate), tick_s);
    const fe = if (outer == null) end else clipEdge(core.time.tickToSample(fc.start + fc.length, p.tempo_bpm, sample_rate), tick_s);
    if (fc.fade_in > 0) fi = std.math.clamp(@as(i64, @intFromFloat(@round(core.time.tickToSample(fc.start + fc.fade_in, p.tempo_bpm, sample_rate)))) - fs, 0, fe - fs);
    if (fc.fade_out > 0) fo = std.math.clamp(fe - @as(i64, @intFromFloat(@round(core.time.tickToSample(fc.start + fc.length - fc.fade_out, p.tempo_bpm, sample_rate)))), 0, fe - fs - fi);
    if (start >= fs + fi) fi = 0; // this pass is past the fade-in
    if (end <= fe - fo) fo = 0; // and this one ends before the fade-out
    // Live's declick: arrangement clips only, on each outer edge of the core clip (`outer`: the
    // clip itself, or the looped clip this is a pass of) that no other clip abuts
    var dk_in = false;
    var dk_out = false;
    var dk_start: i64 = start;
    var dk_end: i64 = end;
    if (outer) |o| if (o.declick) {
        dk_start = clipEdge(core.time.tickToSample(o.start, p.tempo_bpm, sample_rate), tick_s);
        dk_end = clipEdge(core.time.tickToSample(o.start + o.length, p.tempo_bpm, sample_rate), tick_s);
        dk_in = o.fade_in == 0 and !abutted(p, t, o, dk_start, sample_rate, tick_s, .start);
        dk_out = o.fade_out == 0 and !abutted(p, t, o, dk_end, sample_rate, tick_s, .end);
    };
    var clanes: std.ArrayList(ShaperRef) = .empty;
    if (pinned) for (t.lanes.items) |l| if (l.on and l.clip == c.id) {
        var cr = try sc.ref(l.id, l.shape, false);
        cr.origin = @floatFromInt(start);
        try clanes.append(a, cr);
    };
    var warp: ?*const dsp.stretch.Source = null;
    var warp_key: u64 = 0;
    if (c.warp.on) {
        if (try compileWarp(gpa, a, p, t, &c, b, start, sample_rate, &slots.onsets)) |w| {
            warp = w.src; // null: natural speed, no pitch → the plain (bit-exact) path
            warp_key = w.key;
            if (w.src) |x| {
                if (x.algo == .pv or x.algo == .hq) g.stretched = true;
            } else g.warp_natural += 1;
        } else g.warp_fallbacks += 1;
    }
    const env = try compileEnv(gpa, a, p, &c, b, start, sample_rate, g.env_keys);
    return .{
        .env = env,
        .warp = warp,
        .warp_key = warp_key,
        .lanes = clanes.items,
        .fade_in = fi,
        .fade_out = fo,
        .fade_start = fs,
        .fade_end = fe,
        .fade_shape = c.fade_shape,
        .dk_in = dk_in,
        .dk_out = dk_out,
        .dk_len = liveDeclickLen(sample_rate),
        .dk_start = dk_start,
        .dk_end = dk_end,
        .start = start,
        .end = end,
        .offset = c.offset,
        .ch = .{ b.channels[0], b.channels[if (b.channels.len > 1) 1 else 0] },
        .mono = b.channels.len == 1,
        .ratio = ratio,
        .phase = @as(f64, @floatFromInt(start)) - start_x,
        .cutoff = src.cutoffFor(ratio),
        .gain = dsp.dbToLin(c.gain_db),
    };
}

/// Source frames per engine sample of the warp map segment that holds source frame `f`
/// (`ts` timeline samples, `ss` source frames, both ascending; the last segment extends).
fn speedAt(ts: []const f64, ss: []const f64, f: f64) f64 {
    var i: usize = 0;
    while (i + 2 < ss.len and ss[i + 1] <= f) i += 1;
    const dt = ts[i + 1] - ts[i];
    return if (dt > 0) (ss[i + 1] - ss[i]) / dt else 0;
}

/// D100 render parity — Live's clip edges, measured on Live 12.2.7: a clip plays from the first
/// whole engine sample at or after its exact (fractional) start, up to the last one before its
/// end; media at the engine rate is copied bit-exact from there (no interpolation), resampled
/// media keeps the exact fractional start (`Clip.phase`). Positions are stored in ticks, so a
/// clip placed on a whole sample (recording, freeze, bounce) comes back up to half a tick
/// (`tick_s` = one tick in samples) off it: within that it stays on that sample.
pub fn clipEdge(x: f64, tick_s: f64) i64 {
    return @intFromFloat(@ceil(x - 0.5 * tick_s - 1e-9));
}

pub fn compile(gpa: std.mem.Allocator, p: *const core.Project, store: ?*const io.MediaStore, sample_rate: f64, slots: *SlotMap) CompileError!*Graph {
    if (p.tracks.items.len > max_tracks) return error.TooManyTracks;
    src.ensureTable();
    const g = try gpa.create(Graph);
    g.* = .{ .arena = .init(gpa), .sample_rate = sample_rate, .bpm = p.tempo_bpm, .revision = p.revision, .tracks = &.{}, .beats_per_bar = p.beats_per_bar };
    errdefer g.destroy(gpa);
    const a = g.arena.allocator();
    {
        var keys: std.ArrayList(core.Id) = .empty;
        for (p.tracks.items) |t| for (t.gain_points.items) |gp| try keys.append(a, gp.clip);
        std.mem.sort(core.Id, keys.items, {}, std.sort.asc(core.Id));
        g.env_keys = keys.items;
    }
    slots.shapers.compiles += 1;
    var boxes: std.ArrayList(*ShaperBox) = .empty;
    var pboxes: std.ArrayList(*PluginBox) = .empty;
    var fboxes: std.ArrayList(*fx.FxBox) = .empty;
    var sengs: std.ArrayList(*fx.station.Eng) = .empty;
    var qboxes: std.ArrayList(*eq2.EqBox) = .empty;
    var qkerns: std.ArrayList(*eq2.Kernel) = .empty;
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
        p: *const core.Project,
        fn ref(c: @This(), id: core.Id, shape: core.project.Shape, bypass: bool) !ShaperRef {
            try c.boxes.ensureUnusedCapacity(c.a, 1);
            const pl = try compileBlocks(c.a, c.p, id, c.bpm, c.sr);
            var secs = ringSeconds(&shape, c.bpm, c.bpb);
            if (pl) |x| if (shape.target == .time) {
                secs = @max(secs, @min(64, std.math.ceilPowerOfTwoAssert(u64, @intFromFloat(@ceil(@min(x.longest, 60) + 0.1)))));
            };
            const b = try c.pool.get(c.gpa, id, secs, c.sr);
            b.refs += 1;
            c.boxes.appendAssumeCapacity(b);
            c.g.boxes = c.boxes.items;
            return .{ .box = b, .shape = shape, .bypass = bypass, .input = try resolveInput(c.a, c.p, shape.input, c.bpm, c.sr), .placed = if (pl) |x| x.lane else null, .placed_origin = if (pl) |x| x.origin else 0 };
        }
    };
    const sc: Ctx = .{ .gpa = gpa, .a = a, .g = g, .boxes = &boxes, .pool = &slots.shapers, .sr = sample_rate, .bpm = p.tempo_bpm, .bpb = p.beats_per_bar, .p = p };

    var any_solo = false;
    for (p.tracks.items) |t| any_solo = any_solo or t.solo;
    // M4: solo passes through the group tree (a soloed child keeps its groups, a soloed group its
    // children); returns stay audible while anything is soloed (Live's solo-in-place).
    const soloed = try a.alloc(bool, p.tracks.items.len);
    @memset(soloed, false);
    for (p.tracks.items, 0..) |t, i| if (t.solo) {
        soloed[i] = true;
        var up = t.parent;
        var hops: usize = 0;
        while (up != core.project.none and hops <= p.tracks.items.len) : (hops += 1) {
            const k = p.trackIndex(up) orelse break;
            soloed[k] = true;
            up = p.tracks.items[k].parent;
        }
    };
    for (p.tracks.items, 0..) |_, i| if (!soloed[i]) {
        var up = p.tracks.items[i].parent;
        var hops: usize = 0;
        while (up != core.project.none and hops <= p.tracks.items.len) : (hops += 1) {
            const k = p.trackIndex(up) orelse break;
            if (p.tracks.items[k].solo) {
                soloed[i] = true;
                break;
            }
            up = p.tracks.items[k].parent;
        }
    };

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
        // R32: a "needs a newer 3DAW" track is silent here
        const audible = !t.mute and !p.isForeign(t.id) and (!any_solo or soloed[ti] or t.role == .ret or t.role == .main);
        const pg = panLaw(t.role != .normal, t.pan);
        // Live's crossfader: an A/B-assigned track's output to Main follows Main's crossfader
        // (post-fader, like the fader itself; sends are not affected)
        const xf: f32 = if (t.role == .main) 1 else core.project.xfadeGain(p, t.xfade);
        const fader = dsp.dbToLin(t.gain_db) * xf;
        const gl: f32 = if (audible) fader * pg[0] else 0;
        const gr: f32 = if (audible) fader * pg[1] else 0;

        var clips: std.ArrayList(Clip) = .empty;
        for (t.clips.items) |*c| {
            if (c.lane != core.project.none) continue; // D69: alternate playlists don't play
            if (p.isForeign(c.id)) continue; // R32 placeholder: silence
            if (c.loop.active()) { // Live's clip loop: one plain clip per pass
                var buf: [1024]core.project.LoopPass = undefined;
                const ps = core.project.audioPasses(gpa, p, c, &buf);
                for (ps) |ps_| {
                    var z = c.*;
                    z.start = ps_.start;
                    z.length = ps_.length;
                    z.offset = @intCast(ps_.offset);
                    z.loop = .{};
                    if (try compileAudioClip(g, gpa, a, p, t, &z, store, sample_rate, sc, slots, true, c)) |cc| try clips.append(a, cc);
                }
                continue;
            }
            if (try compileAudioClip(g, gpa, a, p, t, c, store, sample_rate, sc, slots, true, c)) |cc| try clips.append(a, cc);
        }
        // freeze: the rendered audio as one clip from `freeze.start`.
        // D200: when not explicitly frozen, an older build that has foreign/unknown devices or
        // role on this track automatically plays the newer peer's `compat_proxy` audio stem.
        var frozen: ?Clip = null;
        const use_proxy = t.freeze.media == 0 and t.compat_proxy.media != 0 and p.hasForeignTrackContent(t);
        const fz = if (t.freeze.media != 0) t.freeze else if (use_proxy) t.compat_proxy else core.project.render_cmd.Freeze{};
        if (fz.media != 0 and (t.role == .normal or use_proxy)) if (p.findMedia(fz.media)) |m| {
            const secs = @as(f64, @floatFromInt(m.frames)) / m.sample_rate;
            const len = core.time.sampleToTick(secs * sample_rate, p.tempo_bpm, sample_rate) + 1; // + 1: never short of the last frame
            var z: core.Clip = .{ .id = t.id ^ (@as(core.Id, 0xF2) << 56), .media = fz.media, .start = fz.start, .length = len };
            frozen = try compileAudioClip(g, gpa, a, p, t, &z, store, sample_rate, sc, slots, false, null);
        };
        // D75: session clips (lane = a scene), looped from their own first sample
        var sess: std.ArrayList(SClip) = .empty;
        const slot_ix = try a.alloc(i16, p.scenes.items.len);
        @memset(slot_ix, -1);
        if (t.role == .normal) {
            for (t.clips.items) |*c| {
                const si = core.project.session.sceneIndex(p, c.lane) orelse continue;
                if (slot_ix[si] >= 0 or t.kind != .audio or p.isForeign(c.id)) continue;
                var z = c.*;
                z.start = 0;
                const cc = (try compileAudioClip(g, gpa, a, p, t, &z, store, sample_rate, sc, slots, false, null)) orelse continue;
                slot_ix[si] = @intCast(sess.items.len);
                try sess.append(a, .{ .id = c.id, .scene = @intCast(si), .len = cc.end, .audio = cc, .launch = c.launch, .quant = core.project.session.quantTicks(core.project.session.resolve(c.launch.quant, p.launch_quant), p.beats_per_bar) });
            }
            for (t.midi_clips.items) |*c| {
                const si = core.project.session.sceneIndex(p, c.lane) orelse continue;
                if (slot_ix[si] >= 0 or t.kind != .midi or p.isForeign(c.id)) continue;
                const len: i64 = @intFromFloat(@round(core.time.tickToSample(c.length, p.tempo_bpm, sample_rate)));
                if (len <= 0) continue;
                slot_ix[si] = @intCast(sess.items.len);
                try sess.append(a, .{ .id = c.id, .scene = @intCast(si), .len = len, .notes = try midi.compileClipNotes(a, p, t, c, p.tempo_bpm, sample_rate), .launch = c.launch, .quant = core.project.session.quantTicks(core.project.session.resolve(c.launch.quant, p.launch_quant), p.beats_per_bar) });
            }
        }

        var eqs: std.ArrayList(Eq) = .empty;
        var shapers: std.ArrayList(ShaperRef) = .empty;
        var plugs: std.ArrayList(PluginRef) = .empty;
        var fxs: std.ArrayList(fx.FxRef) = .empty;
        var chain: std.ArrayList(Link) = .empty;
        var instrument: ?u16 = null;
        var inst_clap = false;
        var inst_fx: ?u16 = null;
        // R32: a device this build does not know is left out: audio passes through it, and a
        // track whose instrument it is stays silent
        for (t.devices.items) |d| if (!p.isForeign(d.id)) switch (d.kind) {
            .eq => {
                if (eqs.items.len == max_devices) {
                    g.dropped_devices += 1;
                    continue;
                }
                // ---- EQ v2: pooled box, linear-phase kernel, auto gain, latency, key
                const lin_n: usize = if (d.eq_cfg.phase == .linear) dsp.eq.lin.taps(@enumFromInt(@intFromEnum(d.eq_cfg.lin_quality)), sample_rate) else 0;
                try qboxes.ensureUnusedCapacity(a, 1);
                const b = try slots.eqs.get(gpa, slots.shapers.compiles, d.id, sample_rate, lin_n);
                b.refs += 1;
                qboxes.appendAssumeCapacity(b);
                g.eq_boxes = qboxes.items;
                var kern: ?*eq2.Kernel = null;
                if (lin_n > 0) {
                    try qkerns.ensureUnusedCapacity(a, 1);
                    const k = try b.kernelFor(gpa, &d.eq, &d.eq_cfg);
                    k.refs += 1;
                    qkerns.appendAssumeCapacity(k);
                    g.eq_kernels = qkerns.items;
                    kern = k;
                }
                var ag: f32 = 0;
                if (d.eq_cfg.auto_gain) {
                    var ds: [core.project.eq_bands]dsp.eq.Band = undefined;
                    for (d.eq, &ds) |x, *y| y.* = dsp.eq.fromCoreScaled(x, d.eq_cfg.gain_scale);
                    ag = @floatCast(dsp.eq.autoGainDb(&ds));
                }
                var keyed = false;
                for (d.eq) |x| keyed = keyed or (x.on and !x.bypass and x.dyn and x.dyn_ext);
                try chain.append(a, .{ .eq = @intCast(eqs.items.len) });
                try eqs.append(a, .{
                    .id = d.id,
                    .bypass = d.bypass,
                    .bands = d.eq,
                    .box = b,
                    .set = .{ .bypass = d.bypass, .cfg = d.eq_cfg, .kernel = kern, .auto_gain_db = ag },
                    .key_track = if (keyed and !d.bypass) d.sidechain else core.project.none,
                    .latency = eq2.EqBox.latencyOf(&d.eq_cfg, d.bypass, kern),
                });
            },
            .shaper => {
                try chain.append(a, .{ .shaper = @intCast(shapers.items.len) });
                try shapers.append(a, try sc.ref(d.id, d.shape, d.bypass or !d.shape_on));
                // ---- Shaper modules (D62): the device's hosted modules, in series, in lane order
                for (t.lanes.items) |l| if (l.host == d.id) {
                    try chain.append(a, .{ .shaper = @intCast(shapers.items.len) });
                    try shapers.append(a, try sc.ref(l.id, l.shape, d.bypass or !l.on));
                };
            },
            .plugin => {
                try pboxes.ensureUnusedCapacity(a, 1);
                const b = (try slots.plugins.get(gpa, slots.shapers.compiles, d.id, &d.plugin, sample_rate)) orelse continue; // not loaded: pass-through
                b.refs += 1;
                pboxes.appendAssumeCapacity(b);
                g.plugin_boxes = pboxes.items;
                if (d.instrument and instrument == null) {
                    instrument = @intCast(plugs.items.len);
                    inst_clap = d.plugin.format == .clap;
                }
                try chain.append(a, .{ .plugin = @intCast(plugs.items.len) });
                try plugs.append(a, .{ .box = b, .bypass = d.bypass });
            },
            // ---- M5 FX
            .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => {
                const k = core.project.fxKind(d.kind).?;
                try fboxes.ensureUnusedCapacity(a, 1);
                const b = try slots.fxs.get(gpa, slots.shapers.compiles, d.id, d.kind, sample_rate);
                b.refs += 1;
                fboxes.appendAssumeCapacity(b);
                g.fx_boxes = fboxes.items;
                var inst: fx.Inst = .{};
                if (core.fx.isInstrument(k)) {
                    if (d.instrument and inst_fx == null) inst_fx = @intCast(fxs.items.len);
                    inst = try compileInst(g, a, t, &d, store);
                }
                var eng: ?*fx.station.Eng = null;
                if (k == .station) {
                    try sengs.ensureUnusedCapacity(a, 1);
                    eng = b.st.stn.engineFor(gpa, &d.fx);
                    if (eng) |e| sengs.appendAssumeCapacity(e);
                    g.station_engs = sengs.items;
                }
                try chain.append(a, .{ .fx = @intCast(fxs.items.len) });
                try fxs.append(a, .{
                    .box = b,
                    .kind = k,
                    .bypass = d.bypass,
                    .params = d.fx,
                    .key_track = if (d.kind == .compressor and !d.bypass) d.sidechain else core.project.none,
                    .latency = if (d.bypass) 0 else fx.latencyOfArmed(k, &d.fx, sample_rate, t.arm and t.kind == .audio),
                    .armed = t.arm and t.kind == .audio,
                    .edits = if (d.kind == .tune) try tuneEdits(gpa, a, p, t, d.id, sample_rate) else &.{},
                    .inst = inst,
                    .eng = eng,
                    .curves = if (k == .station) try fx.station.Curves.of(a, t, &d) else .{},
                });
            },
        };
        var tlanes: std.ArrayList(ShaperRef) = .empty;
        for (t.lanes.items) |l| if (l.on and l.clip == core.project.none and l.host == core.project.none) try tlanes.append(a, try sc.ref(l.id, l.shape, false));

        var fx_regs: std.ArrayList(FxRegion) = .empty;
        var fx_has_ring_out = false;
        if (t.role == .fx_layer and !p.isForeign(t.id)) {
            const tick_s = core.time.tickToSample(1, p.tempo_bpm, sample_rate);
            for (t.fx_clips.items) |fc| {
                if (fc.mute) continue;
                const s0 = clipEdge(core.time.tickToSample(fc.start, p.tempo_bpm, sample_rate), tick_s);
                const s1 = clipEdge(core.time.tickToSample(fc.end(), p.tempo_bpm, sample_rate), tick_s);
                if (s1 <= s0) continue;
                const fi: i64 = @intFromFloat(@round(core.time.tickToSample(fc.fade_in, p.tempo_bpm, sample_rate)));
                const fo: i64 = @intFromFloat(@round(core.time.tickToSample(fc.fade_out, p.tempo_bpm, sample_rate)));
                if (fc.tail == .ring_out) fx_has_ring_out = true;
                try fx_regs.append(a, .{
                    .start_s = s0,
                    .end_s = s1,
                    .fade_in_s = @max(0, fi),
                    .fade_out_s = @max(0, fo),
                    .fade_shape = fc.fade_shape,
                    .mix = std.math.clamp(fc.mix, 0, 1),
                    .tail = fc.tail,
                });
            }
        }
        const declick_s: i64 = @max(1, @as(i64, @intFromFloat(@round(0.005 * sample_rate))));
        gt.* = .{
            .id = t.id,
            .slot = slot_of[ti].?,
            .gain = .{ gl, gr },
            .clips = clips.items,
            .frozen = frozen,
            .is_fx_layer = t.role == .fx_layer and !p.isForeign(t.id),
            .fx_wet_only = t.fx_layer.wet_only,
            .fx_has_ring_out = fx_has_ring_out,
            .fx_regions = fx_regs.items,
            .fx_declick_s = declick_s,
            .eqs = eqs.items,
            .armed = t.arm and t.kind == .audio, // M4: armed MIDI tracks record notes, not audio
            .input = t.input,
            .lanes = tlanes.items,
            .shapers = shapers.items,
            .plugins = plugs.items,
            .chain = chain.items,
            .fxs = fxs.items,
            .audible = if (audible) xf else 0,
            .gain_db = t.gain_db,
            .pan = t.pan,
            .width = t.width,
            .notes = if (t.kind == .midi) try midi.compileNotes(a, p, t, p.tempo_bpm, sample_rate) else &.{},
            .instrument = instrument,
            .inst_fx = inst_fx,
            .mpe = t.mpe,
            .expr = t.mpe or inst_clap or inst_fx != null,
            .midi_armed = t.kind == .midi and t.arm,
            .midi_monitor = t.kind == .midi and switch (t.monitor) {
                .in => true,
                .auto => t.arm,
                .off => false,
            },
            .midi_src = midi.sourceId(t.midi_in_device.slice()),
            .midi_ch = t.midi_in_channel,
            .session = sess.items,
            .slots = slot_ix,
        };
    }
    g.tracks = tracks;
    g.n_scenes = @intCast(p.scenes.items.len);
    g.launch_quant = core.project.session.quantTicks(core.project.session.resolve(.global, p.launch_quant), p.beats_per_bar);
    // EQ v2 collision view: the chosen track writes its output into the EQ's `other` ring
    for (tracks) |*gt| for (gt.eqs) |*e| {
        if (e.set.cfg.collide == core.project.none) continue;
        const ci = p.trackIndex(e.set.cfg.collide) orelse continue;
        const ct = &tracks[ci];
        const list = try a.alloc(*dsp.analyzer.Ring, ct.ana_taps.len + 1);
        @memcpy(list[0..ct.ana_taps.len], ct.ana_taps);
        list[ct.ana_taps.len] = e.box.other;
        ct.ana_taps = list;
    };
    try compileTargets(a, g, p, tracks, sample_rate);
    try compileMixer(a, g, p, tracks, soloed, any_solo);
    try fx.orderSidechains(a, g, p, tracks);

    // PDC per edge. A track's output latency O = (its bus's input latency) + its own plugin
    // latency; every input of a bus (children, sends) and of the master is delayed to the slowest
    // input of that bus. Bypassed plugins are skipped (no latency).
    const n = tracks.len;
    var out_lat = try a.alloc(u32, n);
    var in_lat: [max_buses]u32 = @splat(0);
    var master_lat: u32 = 0;
    for (g.order) |oi| {
        const gt = &tracks[oi];
        // plugins and M5 FX in chain order, with sidechain alignment (`fx.chainLatency`)
        // a frozen track keeps its chain's latency: its audio (which starts that much early,
        // export.zig `Stem.lead`) is played that much late, so sends, keys, compensation and the
        // graph latency stay exactly as unfrozen
        const l = fx.chainLatency(gt, if (gt.bus) |b| in_lat[b] else 0, out_lat, p);
        if (gt.frozen != null) gt.frozen_delay = l;
        out_lat[oi] = l;
        if (gt.dest) |d| in_lat[d] = @max(in_lat[d], l) else master_lat = @max(master_lat, l);
        for (gt.sends) |sd| in_lat[sd.bus] = @max(in_lat[sd.bus], l);
    }
    g.latency = master_lat;
    var dboxes: std.ArrayList(*DelayBox) = .empty;
    const Del = struct {
        fn box(gpa_: std.mem.Allocator, a_: std.mem.Allocator, sl: *SlotMap, list: *std.ArrayList(*DelayBox), gg: *Graph, id: core.Id, d: u32) !?*DelayBox {
            if (d == 0) return null;
            try list.ensureUnusedCapacity(a_, 1);
            const b = try sl.delays.get(gpa_, sl.shapers.compiles, id, d);
            b.refs += 1;
            list.appendAssumeCapacity(b);
            gg.delay_boxes = list.items;
            return b;
        }
    };
    for (tracks, 0..) |*gt, i| {
        const want = if (gt.dest) |d| in_lat[d] else master_lat;
        gt.pdc = want - out_lat[i];
        gt.out_align = want;
        gt.in_align = if (gt.bus) |b| in_lat[b] else 0;
        gt.delay = try Del.box(gpa, a, slots, &dboxes, g, gt.id, gt.pdc);
        // D201: Effect Layer dry bypass delay so dry<->wet fades stay phase-aligned with chain PDC
        if (gt.is_fx_layer) {
            gt.fx_chain_lat = out_lat[i] -| gt.in_align;
            gt.fx_dry_delay = try Del.box(gpa, a, slots, &dboxes, g, gt.id ^ (@as(core.Id, 0xFA) << 56), gt.fx_chain_lat);
        }
        // M5 FX: sidechain alignment delays (chain input, and each early key)
        gt.pre_delay = try Del.box(gpa, a, slots, &dboxes, g, gt.id ^ (@as(core.Id, 0xFE) << 56), gt.pre);
        for (@constCast(gt.fxs)) |*f| if (f.key != null) {
            f.key_delay = try Del.box(gpa, a, slots, &dboxes, g, f.box.id ^ (@as(core.Id, 0xFD) << 56), f.key_pdc);
        };
        for (@constCast(gt.eqs)) |*e| if (e.key != null) {
            e.key_delay = try Del.box(gpa, a, slots, &dboxes, g, e.box.id ^ (@as(core.Id, 0xFC) << 56), e.key_pdc);
        };
        for (@constCast(gt.sends), 0..) |*sd, k| {
            sd.pdc = in_lat[sd.bus] - out_lat[i];
            sd.delay = try Del.box(gpa, a, slots, &dboxes, g, gt.id ^ (@as(core.Id, k + 1) << 56), sd.pdc);
        }
    }
    g.sched = try sched.build(a, g); // parallel render schedule (before the sweeps: may fail)
    slots.shapers.sweep(gpa); // only after success: a failed compile keeps the live states
    slots.plugins.sweep(gpa, slots.shapers.compiles);
    slots.delays.sweep(gpa, slots.shapers.compiles);
    slots.fxs.sweep(gpa, slots.shapers.compiles);
    slots.eqs.sweep(gpa, slots.shapers.compiles);
    return g;
}

/// D100 render parity: every track — audio, MIDI, group and return — uses Live's law
/// (`dsp.panGain`: constant power, unity at centre, +3 dB near side at hard pan). Measured on
/// Live 12.2.7 for audio and return tracks alike; groups follow the same mixer. (M4 gave buses a
/// balance control, which matched Live only at centre.) `balance` is kept for callers.
pub fn panLaw(balance: bool, pan: f32) [2]f32 {
    _ = balance;
    return dsp.panGain(pan);
}

/// Native instruments: the device's zones (media slices; missing media are skipped) and pads.
fn compileInst(g: *Graph, a: std.mem.Allocator, t: *const core.Track, d: *const core.Device, store: ?*const io.MediaStore) !fx.Inst {
    var zs: std.ArrayList(dsp.inst.Zone) = .empty;
    for (t.zones.items) |z| {
        if (z.device != d.id) continue;
        if (zs.items.len == dsp.inst.max_zones) break;
        const buf = if (store) |st| st.get(z.media) else null;
        const bb = buf orelse {
            g.missing_media += 1;
            continue;
        };
        if (bb.channels.len == 0 or bb.frames() == 0) continue;
        const c0 = bb.channels[0];
        const c1 = if (bb.channels.len > 1) bb.channels[1] else c0;
        const nf = bb.frames();
        const end: usize = if (z.end == 0) 0 else @intCast(@min(z.end, nf));
        const st0: usize = @intCast(@min(z.start, nf - 1));
        const loop = z.loop and z.loop_end > z.loop_start and z.loop_end <= nf;
        try zs.append(a, .{
            .ch = .{ c0, c1 },
            .rate = bb.sample_rate,
            .root = z.root,
            .lo_key = z.lo_key,
            .hi_key = z.hi_key,
            .lo_vel = z.lo_vel,
            .hi_vel = z.hi_vel,
            .rr = z.rr,
            .gain = dsp.dbToLin(z.gain_db),
            .tune = z.tune,
            .start = st0,
            .end = end,
            .loop = loop,
            .ls = if (loop) @intCast(z.loop_start) else 0,
            .le = if (loop) @intCast(z.loop_end) else 0,
            .xf = if (loop) @intCast(@min(z.xfade, z.loop_end - z.loop_start, z.loop_start)) else 0,
            .pad = z.pad,
            .env = z.env,
        });
    }
    var ps: std.ArrayList(dsp.inst.Pad) = .empty;
    var sends = false;
    for (t.pads.items) |pd| if (pd.device == d.id and ps.items.len < dsp.inst.max_pads) {
        try ps.append(a, .{ .index = pd.index, .note = pd.note, .choke = pd.choke, .mute = pd.mute, .solo = pd.solo, .p = pd.p });
        sends = sends or pd.p[core.fx.pad.send_a] > 0 or pd.p[core.fx.pad.send_b] > 0;
    };
    return .{ .zones = zs.items, .pads = ps.items, .sends = sends };
}

/// Drum rack pad sends A/B go to the project's first and second return tracks.
pub fn padReturn(p: *const core.Project, which: u1) ?usize {
    var k: u1 = 0;
    for (p.tracks.items, 0..) |t, i| if (t.role == .ret) {
        if (k == which) return i;
        if (k == 1) return null;
        k += 1;
    };
    return null;
}

/// M4: buses, destinations, sends and the processing order.
fn compileMixer(a: std.mem.Allocator, g: *Graph, p: *const core.Project, tracks: []Track, soloed: []const bool, any_solo: bool) !void {
    const pt = p.tracks.items;
    const n = pt.len;
    var bus_of = try a.alloc(?u16, n);
    var nb: u16 = 0;
    // the main track's bus first, so it always has one
    const main_i = core.project.mainIndex(p);
    for (bus_of) |*b| b.* = null;
    if (main_i) |mi| {
        bus_of[mi] = 0;
        nb = 1;
    }
    for (pt, 0..) |t, i| {
        if (t.role == .main) continue;
        if (t.role != .normal and nb < max_buses) {
            bus_of[i] = nb;
            nb += 1;
        }
    }
    g.n_buses = nb;
    const depth = try a.alloc(usize, n);
    for (pt, 0..) |t, i| {
        depth[i] = p.trackDepth(t.id);
        tracks[i].bus = bus_of[i];
        tracks[i].balance = t.role != .normal;
        // only a real (acyclic) parent that is a group with a bus; returns always feed the master
        if (t.role != .ret and t.parent != core.project.none and depth[i] > 0) {
            if (p.trackIndex(t.parent)) |k| if (pt[k].role == .group) {
                tracks[i].dest = bus_of[k];
            };
        }
        // everything else that would reach the output goes through the main track
        if (t.role != .main and tracks[i].dest == null) if (main_i) |mi| {
            tracks[i].dest = bus_of[mi];
        };
        if (t.role == .ret or t.role == .main) continue;
        var sends: std.ArrayList(SendC) = .empty;
        const audible = !t.mute and (!any_solo or soloed[i]);
        const fader = dsp.dbToLin(t.gain_db);
        for (t.sends) |sd| {
            if (sd.target == core.project.none) continue;
            const k = p.trackIndex(sd.target) orelse continue;
            if (pt[k].role != .ret) continue;
            const b = bus_of[k] orelse continue;
            var gain = dsp.dbToLin(sd.gain_db) * @as(f32, if (audible) 1 else 0);
            if (!sd.pre) gain *= fader;
            try sends.append(a, .{ .bus = b, .gain = gain, .pre = sd.pre });
        }
        // native drum rack: pad sends A/B (levels per pad, inside the instrument), post-fader
        if (tracks[i].inst_fx) |fi| if (tracks[i].fxs[fi].inst.sends and !tracks[i].fxs[fi].bypass) {
            for ([_]u1{ 0, 1 }) |w| if (padReturn(p, w)) |k| if (bus_of[k]) |b| {
                try sends.append(a, .{ .bus = b, .gain = fader * @as(f32, if (audible) 1 else 0), .pre = false, .pad = w });
            };
        };
        tracks[i].sends = sends.items;
    }
    // D201: splice active Effect Layers into the bus graph (bottom-to-top so upper layers wrap
    // lower layers cleanly without cycles). Muted/foreign layers stay out of the path (dry pass).
    var bus_owner: [max_buses]?usize = @splat(null);
    for (0..n) |i| if (bus_of[i]) |b| {
        bus_owner[b] = i;
    };
    var rev = n;
    while (rev > 0) {
        rev -= 1;
        const li = rev;
        if (pt[li].role != .fx_layer or pt[li].mute or p.isForeign(pt[li].id)) continue;
        const lb = bus_of[li] orelse continue;
        for (0..n) |ti| {
            if (!core.fx_layer.targetsTrack(p, li, ti)) continue;
            // Walk up any already-spliced lower Effect Layer chain wrapping `ti`
            var head = ti;
            var hops: usize = 0;
            while (hops < n) : (hops += 1) {
                const db = tracks[head].dest orelse break;
                const ow = bus_owner[db] orelse break;
                if (ow == li or pt[ow].role != .fx_layer) break;
                head = ow;
            }
            if (head == li or tracks[head].dest == lb) continue;
            // Cycle guard: ensure `li`'s own downstream chain never reaches `head`
            var cyclic = false;
            var cur = li;
            var ch: usize = 0;
            while (ch < n) : (ch += 1) {
                const db = tracks[cur].dest orelse break;
                const ow = bus_owner[db] orelse break;
                if (ow == head) {
                    cyclic = true;
                    break;
                }
                cur = ow;
            }
            if (!cyclic) tracks[head].dest = lb;
        }
    }
    // Kahn topological sort over actual `dest` bus edges (covers nested groups + stacked/tagged
    // Effect Layers), followed by returns, with Main last.
    var order = try a.alloc(u16, n);
    var in_deg = try a.alloc(u32, n);
    var placed = try a.alloc(bool, n);
    @memset(in_deg, 0);
    @memset(placed, false);
    for (pt, 0..) |t, i| {
        if (t.role == .ret or t.role == .main) continue;
        if (tracks[i].dest) |db| if (bus_owner[db]) |ow| {
            if (pt[ow].role != .ret and pt[ow].role != .main) in_deg[ow] += 1;
        };
    }
    var k: usize = 0;
    while (true) {
        var next_i: ?usize = null;
        for (pt, 0..) |t, i| {
            if (placed[i] or t.role == .ret or t.role == .main) continue;
            if (in_deg[i] == 0) {
                next_i = i;
                break;
            }
        }
        const pick = next_i orelse break;
        placed[pick] = true;
        order[k] = @intCast(pick);
        k += 1;
        if (tracks[pick].dest) |db| if (bus_owner[db]) |ow| {
            if (pt[ow].role != .ret and pt[ow].role != .main and in_deg[ow] > 0) in_deg[ow] -= 1;
        };
    }
    // Defensive fallback if anything remained
    for (pt, 0..) |t, i| if (!placed[i] and t.role != .ret and t.role != .main) {
        order[k] = @intCast(i);
        k += 1;
    };
    for (pt, 0..) |t, i| if (t.role == .ret) {
        order[k] = @intCast(i);
        k += 1;
    };
    if (main_i) |mi| { // last: it sums everything above
        order[k] = @intCast(mi);
        k += 1;
    }
    g.order = order[0..k];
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

test "clip loop: an unwarped looped audio clip compiles to one plain copy per pass, at any pass count" {
    // the clip-loop A/B of usertest live_selection (looped clip vs ⌘D copies) at several pass counts
    const gpa = testing.allocator;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const x = [_]f32{0.25} ** 96_000; // 2 s at 48 kHz = 4 beats at 120 BPM
    _ = try store.putCopy(1, 48000, &.{&x});
    var p: core.Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-x.wav", 48000, 1, 96_000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = core.time.quarters(4) } })).created;
    _ = try p.apply(gpa, .{ .set_clip_loop = .{ .clip = c, .on = true, .start = 0, .end = 96_000 } });
    for ([_]u32{ 1, 2, 4, 5, 8 }) |passes| {
        _ = try p.apply(gpa, .{ .trim_clip = .{ .clip = c, .start = 0, .length = core.time.quarters(4 * passes), .offset = 0 } });
        var slots: SlotMap = .{};
        const g = try compile(gpa, &p, &store, 48000, &slots);
        defer g.destroy(gpa);
        const cl = g.tracks[0].clips;
        try testing.expectEqual(@as(usize, passes), cl.len);
        for (cl, 0..) |k, i| {
            try testing.expectEqual(@as(i64, @intCast(i * 96_000)), k.start);
            try testing.expectEqual(@as(i64, @intCast((i + 1) * 96_000)), k.end);
            try testing.expectEqual(@as(u64, 0), k.offset);
            try testing.expectEqual(@as(f64, 1), k.ratio);
            try testing.expect(k.warp == null);
        }
    }
}

// ---------------------------------------------------------------- M3 targets

/// Resolve every automation lane (on, with points) and route (modulator on) into per-track
/// `automation.Target`s and the graph-wide modulator list.
fn compileTargets(a: std.mem.Allocator, g: *Graph, p: *const core.Project, tracks: []Track, sample_rate: f64) !void {
    const A = automation;
    // modulators (on), graph-wide
    var mods: std.ArrayList(A.ModC) = .empty;
    var mod_ids: std.ArrayList(core.Id) = .empty;
    for (p.tracks.items, tracks) |*t, *gt| for (t.modulators.items) |m| {
        if (!m.on) continue;
        const src_ti = if (m.source != core.project.none) p.trackIndex(m.source) else null;
        try mods.append(a, .{ .id = m.id, .kind = m.kind, .shape = m.shape, .value = m.value, .smooth_ms = m.smooth_ms, .src_slot = if (src_ti) |si| tracks[si].slot else gt.slot });
        try mod_ids.append(a, m.id);
    };
    g.mods = mods.items;

    const Builder = struct { ti: usize, t: A.Target, routes: std.ArrayList(A.RouteC) };
    var bs: std.ArrayList(Builder) = .empty;
    const find = struct {
        fn f(list: *std.ArrayList(Builder), addr: core.project.ParamAddr) ?*Builder {
            for (list.items) |*b| if (b.t.addr.eql(addr)) return b;
            return null;
        }
    }.f;
    // resolve an address to (track index, kind, base value)
    const resolve = struct {
        fn res(pp: *const core.Project, gts: []const Track, addr: core.project.ParamAddr) ?struct { usize, A.Kind, f32 } {
            // ---- Shaper modules (D62): a device's first module (owner = device) or a hosted module
            // (owner = lane): depth, phase, module params; found by its box in the chain.
            const shaperTarget = struct {
                fn f(gt: *const Track, ti: usize, owner: core.Id, sh: *const core.project.Shape, param: u32) ?struct { usize, A.Kind, f32 } {
                    const idx = for (gt.shapers, 0..) |r, i| {
                        if (r.box.id == owner) break i;
                    } else return null;
                    const P = core.project;
                    if (param == P.params.shaper_depth) return .{ ti, .{ .shaper = .{ .idx = @intCast(idx), .field = .shaper_depth } }, sh.depth };
                    if (param == P.params.shaper_phase) return .{ ti, .{ .shaper = .{ .idx = @intCast(idx), .field = .shaper_phase } }, sh.phase };
                    const pi = param - P.params.shaperParam(0);
                    const ss = P.moduleSpecs(sh.target);
                    if (pi >= ss.len or !ss[pi].automatable) return null;
                    return .{ ti, .{ .shaper = .{ .idx = @intCast(idx), .field = .shaper_param, .p = @intCast(pi), .spec = ss[pi] } }, core.fx.toNorm(ss[pi], sh.p[pi]) };
                }
            }.f;
            if (pp.findLane(addr.owner)) |ll| {
                const l = &pp.tracks.items[ll.track].lanes.items[ll.lane];
                if (l.host == core.project.none or l.slot != 0) return null;
                return shaperTarget(&gts[ll.track], ll.track, l.id, &l.shape, addr.param);
            }
            if (pp.trackIndex(addr.owner)) |ti| {
                const t = &pp.tracks.items[ti];
                return switch (addr.param) {
                    core.project.params.track_gain => .{ ti, .track_gain, A.fromReal(.gain_db, t.gain_db) },
                    core.project.params.track_pan => .{ ti, .track_pan, A.fromReal(.pan, t.pan) },
                    core.project.params.track_width => .{ ti, .track_width, A.fromReal(.width, t.width) },
                    else => if (core.project.params.isMidiCc(addr.param)) |cc| .{ ti, .{ .midi_cc = cc }, 0 } else null,
                };
            }
            // native drum rack pads: params of one pad (owner = the pad id)
            if (core.project.findPad(pp, addr.owner)) |pl| {
                const t = &pp.tracks.items[pl.track];
                const pd = t.pads.items[pl.index];
                if (addr.param >= core.fx.pad_specs.len) return null;
                const sp = core.fx.pad_specs[addr.param];
                if (!sp.automatable) return null;
                var fxi: usize = 0;
                for (t.devices.items) |o| {
                    if (o.id == pd.device) break;
                    if (core.project.fxKind(o.kind) != null) fxi += 1;
                } else return null;
                const gt = &gts[pl.track];
                if (fxi >= gt.fxs.len) return null;
                const fr = &gt.fxs[fxi];
                const pi = for (fr.inst.pads, 0..) |cp, i| {
                    if (cp.index == pd.index) break i;
                } else return null;
                @constCast(fr).pad_targets = true;
                return .{ pl.track, .{ .pad = .{ .idx = @intCast(fxi), .pad = @intCast(pi), .param = @intCast(addr.param), .spec = sp } }, core.fx.toNorm(sp, pd.p[addr.param]) };
            }
            const loc = pp.findDevice(addr.owner) orelse return null;
            const t = &pp.tracks.items[loc.track];
            const d = &t.devices.items[loc.device];
            var eqi: usize = 0;
            var fxi: usize = 0;
            for (t.devices.items[0..loc.device]) |o| switch (o.kind) {
                .eq => eqi += 1,
                .shaper => {},
                .plugin => {},
                .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => fxi += 1,
            };
            switch (d.kind) {
                .eq => {
                    if (eqi >= max_devices) return null;
                    const band = addr.param / 8;
                    if (band >= core.project.eq_bands) return null;
                    const f = A.eqField(addr.param);
                    const b = d.eq[band];
                    const real: f32 = switch (f) {
                        .eq_on => if (b.on) 1 else 0,
                        .eq_freq => b.freq_hz,
                        .eq_gain => b.gain_db,
                        else => b.q,
                    };
                    return .{ loc.track, .{ .eq = .{ .eq = @intCast(eqi), .band = @intCast(band), .field = f } }, A.fromReal(f, real) };
                },
                .shaper => return shaperTarget(&gts[loc.track], loc.track, d.id, &d.shape, addr.param),
                .plugin => {
                    // only loaded instances are in the graph chain
                    for (gts[loc.track].plugins, 0..) |pr, i| if (pr.box.id == d.id) {
                        // D130: the device's on/off switch (its base: the device's bypass)
                        if (addr.param == core.project.params.device_on) return .{ loc.track, .{ .plugin_on = @intCast(i) }, if (d.bypass) 0 else 1 };
                        return .{ loc.track, .{ .plugin = .{ .idx = @intCast(i), .id = addr.param } }, 0 };
                    };
                    return null;
                },
                // ---- M5 FX
                .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => {
                    const ss = core.fx.specs(core.project.fxKind(d.kind).?);
                    if (addr.param >= ss.len or !ss[addr.param].automatable) return null;
                    return .{ loc.track, .{ .fx = .{ .idx = @intCast(fxi), .param = @intCast(addr.param), .spec = ss[addr.param] } }, core.fx.toNorm(ss[addr.param], d.fx[addr.param]) };
                },
            }
        }
    }.res;

    for (p.tracks.items) |*t| {
        for (t.auto_lanes.items) |l| {
            if (!l.on) continue;
            const pts = try A.compilePoints(a, t.auto_points.items, l.id, p.tempo_bpm, sample_rate);
            const pl = try compileBlocks(a, p, l.id, p.tempo_bpm, sample_rate);
            if (pts.len == 0 and pl == null) continue;
            const r = resolve(p, tracks, l.addr) orelse continue;
            const b = find(&bs, l.addr) orelse blk: {
                try bs.append(a, .{ .ti = r[0], .t = .{ .addr = l.addr, .kind = r[1], .base = r[2] }, .routes = .empty });
                break :blk &bs.items[bs.items.len - 1];
            };
            b.t.points = pts;
            if (pl) |x| {
                b.t.placed = x.lane;
                b.t.edge = @intFromFloat(@round(dsp.shaper.placed.edge_ms * 0.001 * sample_rate));
            }
        }
        for (t.routes.items) |rt| {
            const mi = for (mod_ids.items, 0..) |id, i| {
                if (id == rt.modulator) break i;
            } else continue; // modulator off
            const r = resolve(p, tracks, rt.addr) orelse continue;
            const b = find(&bs, rt.addr) orelse blk: {
                try bs.append(a, .{ .ti = r[0], .t = .{ .addr = rt.addr, .kind = r[1], .base = r[2] }, .routes = .empty });
                break :blk &bs.items[bs.items.len - 1];
            };
            try b.routes.append(a, .{ .mod = @intCast(mi), .depth = rt.depth, .bipolar = rt.bipolar });
        }
    }
    for (tracks, 0..) |*gt, ti| {
        var list: std.ArrayList(A.Target) = .empty;
        for (bs.items) |*b| if (b.ti == ti) {
            b.t.routes = b.routes.items;
            try list.append(a, b.t);
        };
        gt.targets = list.items;
    }
}

test "D200 compat_proxy: ignored when track is known, played automatically when a device is foreign" {
    const gpa = testing.allocator;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const x = [_]f32{0.5} ** 200;
    _ = try store.putCopy(1, 48_000, &.{&x});
    var p: core.Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    const tid = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Synth") } })).created;
    const did = (try p.apply(gpa, .{ .add_device = .{ .track = tid, .kind = .eq } })).created;
    try p.media.append(gpa, .{ .id = 1, .path = core.Name.from("media/proxy.wav"), .sample_rate = 48_000, .channels = 2, .frames = 200 });
    _ = try p.apply(gpa, .{ .set_compat_proxy = .{ .track = tid, .proxy = .{ .media = 1, .start = 0 } } });

    var slots: SlotMap = .{};
    defer slots.deinit(gpa);
    // Known build: compat_proxy is ignored so live editing works uninterrupted
    const g1 = try compile(gpa, &p, &store, 48_000, &slots);
    defer g1.destroy(gpa);
    try testing.expect(g1.tracks[0].frozen == null);

    // Older build marking `did` as foreign: compat_proxy plays automatically!
    const c = try core.project.Compat.create(gpa);
    try c.foreign.put(c.alloc(), did, "future_synth");
    p.compat = c;
    const g2 = try compile(gpa, &p, &store, 48_000, &slots);
    defer g2.destroy(gpa);
    try testing.expect(g2.tracks[0].frozen != null);
}

test "D201 fx_layer graph: below_in_group, tagged, and stacked layers splice in topological order" {
    const gpa = testing.allocator;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var p: core.Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Drums") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Synth") } })).created;
    _ = try core.project.ensureMain(&p, gpa);

    // Layer A (top, below_in_group) -> wraps Layer B (middle, tagged to Drums) -> Drums
    const l_a = (try p.apply(gpa, .{ .add_fx_layer = .{ .name = core.Name.from("MasterFX"), .index = 0 } })).created;
    const l_b = (try p.apply(gpa, .{ .add_fx_layer = .{ .name = core.Name.from("DrumFX"), .index = 1, .scope = .tagged, .initial_targets = blk: {
        var arr: [16]core.Id = @splat(core.project.none);
        arr[0] = t1;
        break :blk arr;
    }, .n_targets = 1 } })).created;

    var slots: SlotMap = .{};
    defer slots.deinit(gpa);
    const g = try compile(gpa, &p, &store, 48_000, &slots);
    defer g.destroy(gpa);

    const ia = p.trackIndex(l_a).?;
    const ib = p.trackIndex(l_b).?;
    const ti1 = p.trackIndex(t1).?;
    const ti2 = p.trackIndex(t2).?;
    // Drums -> DrumFX -> MasterFX -> Main; Synth -> MasterFX -> Main
    try testing.expectEqual(g.tracks[ib].bus, g.tracks[ti1].dest);
    try testing.expectEqual(g.tracks[ia].bus, g.tracks[ib].dest);
    try testing.expectEqual(g.tracks[ia].bus, g.tracks[ti2].dest);

    // Verify topological order: ti1 before ib, ib and ti2 before ia, ia before Main
    var pos: [8]usize = undefined;
    for (g.order, 0..) |oi, idx| pos[oi] = idx;
    try testing.expect(pos[ti1] < pos[ib]);
    try testing.expect(pos[ib] < pos[ia]);
    try testing.expect(pos[ti2] < pos[ia]);
    try testing.expect(pos[ia] < pos[core.project.mainIndex(&p).?]);
}

test "Tune (R38): warped, looped, and linked clips align graph NoteEdits accurately" {
    const gpa = testing.allocator;
    const tpq = core.time.ticks_per_quarter;
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    const tr_id = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vocal") } })).created;
    const dev_id = (try p.apply(gpa, .{ .add_device = .{ .track = tr_id, .kind = .tune } })).created;
    try p.media.append(gpa, .{ .id = 1, .path = core.Name.from("v.wav"), .sample_rate = 48_000, .frames = 96_000, .channels = 1 });

    // 1. Warped + looped clip: 120 BPM (1 quarter = 24,000 smp).
    // Warp markers map 48,000 source frames -> 1 quarter (2× speed!), loop [0, 48_000) across 2 quarters (2 passes), transpose +2 st.
    const c1 = (try p.apply(gpa, .{ .add_clip = .{ .track = tr_id, .media = 1, .start = 0, .length = 2 * tpq } })).created;
    const tr = &p.tracks.items[p.trackIndex(tr_id).?];
    tr.clips.items[0].warp = .{ .on = true, .transpose = 2, .detune = 50 };
    tr.clips.items[0].loop = .{ .on = true, .start = 0, .end = 48_000 };
    try tr.warp_markers.append(gpa, .{ .id = 901, .clip = c1, .frame = 0, .tick = 0 });
    try tr.warp_markers.append(gpa, .{ .id = 902, .clip = c1, .frame = 48_000, .tick = tpq });

    // Note covering source frames [24_000, 48_000) (second half of loop) with target 60.0 ->
    // at 2× warp speed each pass is 24,000 smp long, so the note lands at [12_000, 24_000) and [36_000, 48_000),
    // with target shifted by +2.5 st -> 62.5!
    _ = try p.apply(gpa, .{ .add_tune_note = .{ .device = dev_id, .clip = c1, .start = 24_000, .end = 48_000, .centre = 57, .target = 60 } });

    // 2. Linked unwarped clip pair sharing link id 777: note tied to clip A applies to clip B at bar 2 (start = 4*tpq = 96_000 smp) too.
    const ca = (try p.apply(gpa, .{ .add_clip = .{ .track = tr_id, .media = 1, .start = 4 * tpq, .length = 2 * tpq } })).created;
    const cb = (try p.apply(gpa, .{ .add_clip = .{ .track = tr_id, .media = 1, .start = 8 * tpq, .length = 2 * tpq } })).created;
    for (tr.clips.items) |*c| {
        if (c.id == ca or c.id == cb) c.link = 777;
    }
    _ = try p.apply(gpa, .{ .add_tune_note = .{ .device = dev_id, .clip = ca, .start = 0, .end = 24_000, .centre = 64, .target = 65 } });

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const edits = try tuneEdits(gpa, arena.allocator(), &p, tr, dev_id, 48_000);
    try testing.expectEqual(@as(usize, 4), edits.len);
    // Pass 1 & Pass 2 of warped+looped clip c1
    try testing.expectEqual(@as(i64, 12_000), edits[0].start);
    try testing.expectEqual(@as(i64, 24_000), edits[0].end);
    try testing.expectApproxEqAbs(@as(f32, 62.5), edits[0].target, 1e-4);
    try testing.expectEqual(@as(i64, 36_000), edits[1].start);
    try testing.expectEqual(@as(i64, 48_000), edits[1].end);
    try testing.expectApproxEqAbs(@as(f32, 62.5), edits[1].target, 1e-4);
    // Linked clip A & linked clip B
    try testing.expectEqual(@as(i64, 96_000), edits[2].start);
    try testing.expectEqual(@as(i64, 120_000), edits[2].end);
    try testing.expectApproxEqAbs(@as(f32, 65.0), edits[2].target, 1e-4);
    try testing.expectEqual(@as(i64, 192_000), edits[3].start);
    try testing.expectEqual(@as(i64, 216_000), edits[3].end);
    try testing.expectApproxEqAbs(@as(f32, 65.0), edits[3].target, 1e-4);
}
