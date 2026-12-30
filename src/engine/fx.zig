//! M5 FX in the engine (D16): persistent device state, per-chunk processing, sidechain order and
//! latency. Hooked into `graph.compile` and `Renderer.runChain` with a few lines each.
//!
//! - `FxBox` (one per device id, pooled like `ShaperBox`): DSP state and buffers, allocated on
//!   the control thread; the audio thread only processes. `ovr` holds the params of the current
//!   32-sample chunk when the device is automated / modulated (written by `refreshOverrides`).
//! - Sidechain: a compressor keyed by track K reads K's post-chain (pre-fader) signal from a
//!   per-renderer tap buffer. Compile orders K before the consumer (stable topological sort over
//!   the mixer's own constraints) and drops a key that would close a cycle (`Graph.sc_dropped`).
//! - Latency: lookahead / oversampling latency counts like plugin latency in PDC. A key that
//!   arrives earlier than the compressor's position is delayed (`FxRef.key_pdc`); one that
//!   arrives later delays the consumer's chain input instead (`Track.pre`), so alignment holds.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const graph = @import("graph.zig");
pub const station = @import("station.zig");

const P = core.project;
const F = core.fx;
const max_block = graph.max_block;

/// Key tap buffers per renderer (distinct key tracks per graph).
pub const max_taps = 16;

pub const State = union(enum) {
    comp: dsp.dyn.Comp,
    delay: dsp.delay.Delay,
    sat: dsp.sat.Saturator,
    lim: dsp.dyn.Limiter,
    mb: dsp.xover.Multiband,
    /// M5 pitch: large (rings + detector), so it lives on the heap.
    tune: *dsp.tune.Tune,
    // ---- Reverb: large (16 lines + scope), heap
    reverb: *dsp.reverb.Reverb,
    // ---- Wave 3 SOTA Native FX (R37 §3): heap-allocated to keep State compact
    util: *dsp.utility.Utility,
    mod: *dsp.modfx.ModFx,
    af: *dsp.autofilter.AutoFilter,
    ds: *dsp.deesser.DeEsser,
    gt: *dsp.gate_trans.GateTrans,
    lf: *dsp.lofi.LoFi,
    // ---- Wave 3 Native MIDI FX: audio pass-through (processed on MIDI stream in engine/midi.zig)
    midi_pass: void,
    // ---- D79 analysis devices: a pass-through tap (stereo ring + loudness meter), heap
    tap: *dsp.analysis.Tap,
    // ---- Native instruments (docs/instruments.md): voice state, heap
    smp: *dsp.inst.Sampler,
    drm: *dsp.inst.Drums,
    spc: *dsp.inst.Specimen,
    /// D100 live-devices: FM synth (Live Operator imports)
    fmz: *dsp.inst.Fm,
    /// D194 Synth Station
    stn: *station.Station,
};

/// A native instrument's compiled data: zones (slices into the media store) and pads.
pub const Inst = struct {
    zones: []const dsp.inst.Zone = &.{},
    pads: []const dsp.inst.Pad = &.{},
    /// Pad sends that reach a return (compile resolved them to `Track.sends`).
    sends: bool = false,
};

pub const FxBox = struct {
    id: core.Id,
    kind: P.DeviceKind,
    fs: f64,
    st: State,
    /// This chunk's params (real units) when automated or modulated.
    ovr: [F.max_params]f32 = @splat(0),
    /// Gain-reduction meter (dB as f32 bits; up to 3 bands), written by the audio thread.
    /// A tune device writes its readout here instead: detected Hz, corrected Hz, target MIDI
    /// note (0 Hz = unvoiced, note −1 = none); see `tuneReadout`.
    gr: [3]std.atomic.Value(u32) = @splat(.init(0)),
    refs: u32 = 0,
    in_pool: bool = true,
    used: u64 = 0,
    /// Drum rack: per-pad params of the current chunk when pad params are automated (heap,
    /// `max_pads`), else empty.
    pads_ovr: []dsp.inst.Pad = &.{},
    /// D125/D128: the seed of per-note randomness; null = the device id. (The instrument
    /// plug-ins set their own per-instance seed.)
    seed: ?u64 = null,

    fn create(gpa: std.mem.Allocator, id: core.Id, kind: P.DeviceKind, fs: f64) !*FxBox {
        const b = try gpa.create(FxBox);
        errdefer gpa.destroy(b);
        b.* = .{ .id = id, .kind = kind, .fs = fs, .st = switch (kind) {
            .compressor => .{ .comp = try dsp.dyn.Comp.init(gpa, fs, true) },
            .delay => .{ .delay = try dsp.delay.Delay.init(gpa, fs) },
            .saturator => .{ .sat = dsp.sat.Saturator.init(fs) },
            .limiter => .{ .lim = try dsp.dyn.Limiter.init(gpa, fs) },
            .multiband => .{ .mb = dsp.xover.Multiband.init(fs) },
            .tune => blk: {
                dsp.swiftf0.ensure();
                const z = try gpa.create(dsp.tune.Tune);
                z.* = .{};
                z.init(fs);
                break :blk .{ .tune = z };
            },
            .reverb => blk: {
                const z = try gpa.create(dsp.reverb.Reverb);
                errdefer gpa.destroy(z);
                z.* = try dsp.reverb.Reverb.init(gpa, fs);
                break :blk .{ .reverb = z };
            },
            .utility => blk: {
                const z = try gpa.create(dsp.utility.Utility);
                z.* = dsp.utility.Utility.init(fs);
                break :blk .{ .util = z };
            },
            .modfx => blk: {
                const z = try gpa.create(dsp.modfx.ModFx);
                z.* = dsp.modfx.ModFx.init(fs);
                break :blk .{ .mod = z };
            },
            .autofilter => blk: {
                const z = try gpa.create(dsp.autofilter.AutoFilter);
                z.* = dsp.autofilter.AutoFilter.init(fs);
                break :blk .{ .af = z };
            },
            .deesser => blk: {
                const z = try gpa.create(dsp.deesser.DeEsser);
                z.* = dsp.deesser.DeEsser.init(fs);
                break :blk .{ .ds = z };
            },
            .gate_trans => blk: {
                const z = try gpa.create(dsp.gate_trans.GateTrans);
                z.* = dsp.gate_trans.GateTrans.init(fs);
                break :blk .{ .gt = z };
            },
            .lofi => blk: {
                const z = try gpa.create(dsp.lofi.LoFi);
                z.* = dsp.lofi.LoFi.init(fs);
                break :blk .{ .lf = z };
            },
            .arpeggiator, .chord, .scale_lock => .{ .midi_pass = {} },
            .sampler => blk: {
                const z = try gpa.create(dsp.inst.Sampler);
                z.* = dsp.inst.Sampler.init(fs);
                break :blk .{ .smp = z };
            },
            .drums => blk: {
                const z = try gpa.create(dsp.inst.Drums);
                z.* = dsp.inst.Drums.init(fs);
                break :blk .{ .drm = z };
            },
            .specimen => blk: {
                const z = try gpa.create(dsp.inst.Specimen);
                z.* = dsp.inst.Specimen.init(fs);
                break :blk .{ .spc = z };
            },
            .fm => blk: {
                const z = try gpa.create(dsp.inst.Fm);
                z.* = dsp.inst.Fm.init(fs);
                break :blk .{ .fmz = z };
            },
            .station => blk: {
                const z = try gpa.create(station.Station);
                z.* = station.Station.init(fs);
                break :blk .{ .stn = z };
            },
            .scope, .correlation, .spectrum, .loudness, .width => blk: {
                const z = try gpa.create(dsp.analysis.Tap);
                z.init(fs, kind == .loudness);
                break :blk .{ .tap = z };
            },
            else => unreachable,
        } };
        if (kind == .drums) {
            b.pads_ovr = gpa.alloc(dsp.inst.Pad, dsp.inst.max_pads) catch |e| {
                gpa.destroy(b.st.drm);
                gpa.destroy(b);
                return e;
            };
        }
        return b;
    }

    fn free(b: *FxBox, gpa: std.mem.Allocator) void {
        switch (b.st) {
            .comp => |*c| c.deinit(gpa),
            .delay => |*d| d.deinit(gpa),
            .lim => |*m| m.deinit(gpa),
            .sat, .mb => {},
            .tune => |z| gpa.destroy(z),
            .tap => |z| gpa.destroy(z),
            .smp => |z| gpa.destroy(z),
            .drm => |z| gpa.destroy(z),
            .spc => |z| gpa.destroy(z),
            .fmz => |z| gpa.destroy(z),
            .stn => |z| {
                z.deinit(gpa);
                gpa.destroy(z);
            },
            .reverb => |z| {
                z.deinit(gpa);
                gpa.destroy(z);
            },
            .util => |z| gpa.destroy(z),
            .mod => |z| gpa.destroy(z),
            .af => |z| gpa.destroy(z),
            .ds => |z| gpa.destroy(z),
            .gt => |z| gpa.destroy(z),
            .lf => |z| gpa.destroy(z),
            .midi_pass => {},
        }
        gpa.free(b.pads_ovr);
        gpa.destroy(b);
    }

    pub fn unref(b: *FxBox, gpa: std.mem.Allocator) void {
        b.refs -= 1;
        if (b.refs == 0 and !b.in_pool) b.free(gpa);
    }

    pub const TuneReadout = struct { detected_hz: f32, corrected_hz: f32, note: i32 };

    /// M5 pitch: the tune device's last analysed frame (any thread).
    pub fn tuneReadout(b: *const FxBox) TuneReadout {
        const g = b.grDb();
        return .{ .detected_hz = g[0], .corrected_hz = g[1], .note = @intFromFloat(g[2]) };
    }

    /// Gain reduction (dB) per band for the UI meter (any thread).
    pub fn grDb(b: *const FxBox) [3]f32 {
        var o: [3]f32 = undefined;
        for (&o, &b.gr) |*x, *a| x.* = @bitCast(a.load(.monotonic));
        return o;
    }
};

pub const FxPool = struct {
    boxes: std.ArrayList(*FxBox) = .empty,

    pub fn get(pool: *FxPool, gpa: std.mem.Allocator, compiles: u64, id: core.Id, kind: P.DeviceKind, fs: f64) !*FxBox {
        for (pool.boxes.items, 0..) |b, i| if (b.id == id) {
            if (b.kind == kind and b.fs == fs) {
                b.used = compiles;
                return b;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
            break;
        };
        try pool.boxes.ensureUnusedCapacity(gpa, 1);
        const b = try FxBox.create(gpa, id, kind, fs);
        b.used = compiles;
        pool.boxes.appendAssumeCapacity(b);
        return b;
    }

    pub fn find(pool: *const FxPool, id: core.Id) ?*FxBox {
        for (pool.boxes.items) |b| if (b.id == id) return b;
        return null;
    }

    pub fn sweep(pool: *FxPool, gpa: std.mem.Allocator, compiles: u64) void {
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

    pub fn deinit(pool: *FxPool, gpa: std.mem.Allocator) void {
        for (pool.boxes.items) |b| {
            std.debug.assert(b.refs == 0);
            b.free(gpa);
        }
        pool.boxes.deinit(gpa);
    }
};

/// An FX device in a graph.
pub const FxRef = struct {
    box: *FxBox,
    kind: F.Kind,
    bypass: bool,
    params: [F.max_params]f32,
    /// Project track id of the key (none = own input), resolved to a tap at compile.
    key_track: core.Id = P.none,
    key: ?u16 = null,
    key_pdc: u32 = 0,
    key_delay: ?*graph.DelayBox = null,
    latency: u32 = 0,
    /// Native instruments: zones / pads (empty for FX).
    inst: Inst = .{},
    /// The drawn LFO curves of a Synth Station.
    curves: station.Curves = .{},
    /// Some pad params of this drum rack are automated (use `box.pads_ovr` while automated).
    pad_targets: bool = false,
    /// Synth Station: the engine built for this graph's structure (null: not in this build).
    eng: ?*station.Eng = null,
    /// Tune (D84): the track is armed, so Mode = Auto resolves to Live.
    armed: bool = false,
    /// Tune graph edits (D82 graph path) on this device, song samples, sorted (compile-owned).
    edits: []const dsp.tune.NoteEdit = &.{},
};

/// Native instrument readouts for the UI (`FxBox.gr`, `Status.fx_gr`):
///   sampler  = level (RMS), sounding voices, last key;
///   drums    = level, last pad hit (index), its song sample's low bits / 2^24 (a change = a hit);
///   specimen = level, spectral centroid (Hz), LFO (−1..1) — the orbs' live values.
pub const max_inst_events = 256;

/// One chunk of a native instrument: `evs` = the chunk's note events (engine format),
/// `x0` = song sample of l[0]; the instrument's output replaces l/r. `send` = drum pad sends.
/// `bpm` (> 0) turns note-on positions into ticks, the seeds of per-note randomness (D125).
pub fn processInst(ref: *const FxRef, params: *const [F.max_params]f32, evs: []const graph.midi.NoteEvent, x0: i64, bpm: f64, l: []f32, r: []f32, send: ?*const [2][2][]f32, automated: bool) void {
    const b = ref.box;
    var ev: [max_inst_events]dsp.inst.Ev = undefined;
    var n: usize = 0;
    for (evs) |e| {
        if (n == ev.len) break;
        var o = toEv(e) orelse continue;
        if (o.kind == .on and bpm > 0) o.tick = core.time.sampleToTick(@floatFromInt(x0 + @as(i64, o.offset)), bpm, b.fs);
        ev[n] = o;
        n += 1;
    }
    @memset(l, 0);
    @memset(r, 0);
    var gr: [3]f32 = .{ 0, 0, 0 };
    switch (b.st) {
        .smp => |z| {
            z.dev = b.seed orelse b.id;
            z.process(params, ref.inst.zones, ev[0..n], x0, l, r);
            var on: f32 = 0;
            var last: f32 = -1;
            var age: u64 = 0;
            for (z.voices) |v| if (v.on) {
                on += 1;
                if (v.age >= age) {
                    age = v.age;
                    last = @floatFromInt(v.key);
                }
            };
            gr = .{ rmsOf(l, r), on, last };
        },
        .drm => |z| {
            const pads = if (automated and ref.pad_targets) b.pads_ovr[0..ref.inst.pads.len] else ref.inst.pads;
            z.process(params, pads, ref.inst.zones, ev[0..n], x0, l, r, if (ref.inst.sends) send else null);
            var best: i64 = std.math.minInt(i64);
            var pi: f32 = -1;
            for (ref.inst.pads) |pd| {
                const h = z.hit[pd.index % dsp.inst.max_pads];
                if (h > best) {
                    best = h;
                    pi = @floatFromInt(pd.index);
                }
            }
            gr = .{ rmsOf(l, r), pi, if (best == std.math.minInt(i64)) 0 else @floatFromInt(@mod(best, 1 << 24)) };
        },
        .spc => |z| {
            z.dev = b.seed orelse b.id;
            z.process(params, ev[0..n], x0, l, r);
            gr = .{ z.readout.level, z.readout.centroid, z.readout.lfo };
        },
        .fmz => |z| {
            z.process(params, ev[0..n], l, r);
            var on: f32 = 0;
            for (z.s.voices) |v| on += @floatFromInt(@intFromBool(v.on));
            gr = .{ z.level, on, 0 };
        },
        else => return,
    }
    for (&b.gr, gr) |*a, v| a.store(@bitCast(v), .monotonic);
}

/// `processInst` for a Synth Station: it also needs to know whether the song runs (tempo sync).
pub fn processStation(ref: *const FxRef, params: *const [F.max_params]f32, evs: []const graph.midi.NoteEvent, x0: i64, bpm: f64, playing: bool, l: []f32, r: []f32) void {
    const b = ref.box;
    var ev: [max_inst_events]dsp.inst.Ev = undefined;
    var n: usize = 0;
    for (evs) |e| {
        if (n == ev.len) break;
        var o = toEv(e) orelse continue;
        if (o.kind == .on and bpm > 0) o.tick = core.time.sampleToTick(@floatFromInt(x0 + @as(i64, o.offset)), bpm, b.fs);
        ev[n] = o;
        n += 1;
    }
    @memset(l, 0);
    @memset(r, 0);
    const z = b.st.stn;
    z.dev = b.seed orelse b.id;
    z.process(ref.eng, params, &ref.curves, ev[0..n], x0, bpm, playing, l, r);
    for (&b.gr, [3]f32{ z.level, z.voices, z.last_key }) |*a, v| a.store(@bitCast(v), .monotonic);
}

fn rmsOf(l: []const f32, r: []const f32) f32 {
    var s: f64 = 0;
    for (l, r) |a, c| s += 0.5 * (a * a + c * c);
    return @floatCast(@sqrt(s / @as(f64, @floatFromInt(@max(1, l.len)))));
}

/// Engine note event → instrument event (raw MIDI note on/off and CC from live input too).
fn toEv(e: graph.midi.NoteEvent) ?dsp.inst.Ev {
    return switch (e.kind) {
        .on => .{ .offset = e.offset, .kind = .on, .key = e.key, .note_id = e.note_id, .value = e.value },
        .off => .{ .offset = e.offset, .kind = .off, .key = e.key, .note_id = e.note_id, .value = e.value },
        .expr => .{ .offset = e.offset, .kind = .expr, .key = e.key, .note_id = e.note_id, .value = e.value, .expr = switch (@as(graph.midi.NoteExpr, @enumFromInt(e.expr))) {
            .tuning => .tuning,
            .pressure => .pressure,
            .brightness => .brightness,
            .pan => .pan,
            else => .other,
        } },
        .midi => switch (e.channel & 0xF0) {
            0x90 => .{ .offset = e.offset, .kind = if (e.expr > 0) .on else .off, .key = e.key & 127, .ch = @truncate(e.channel), .value = @as(f32, @floatFromInt(e.expr & 127)) / 127 },
            0x80 => .{ .offset = e.offset, .kind = .off, .key = e.key & 127, .ch = @truncate(e.channel) },
            0xB0 => .{ .offset = e.offset, .kind = .cc, .cc = e.key & 127, .ch = @truncate(e.channel), .value = @as(f32, @floatFromInt(e.expr & 127)) / 127 },
            0xD0 => .{ .offset = e.offset, .kind = .pressure, .ch = @truncate(e.channel), .value = @as(f32, @floatFromInt(e.key & 127)) / 127 },
            0xE0 => .{ .offset = e.offset, .kind = .bend, .ch = @truncate(e.channel), .value = (@as(f32, @floatFromInt(@as(u32, e.expr & 127) << 7 | (e.key & 127))) - 8192) / 8192 },
            else => null,
        },
    };
}


/// Latency of a device with these params (0 when bypassed), on an unarmed track.
pub fn latencyOf(kind: F.Kind, p: *const [F.max_params]f32, fs: f64) u32 {
    return latencyOfArmed(kind, p, fs, false);
}

/// Latency of a device on a track that is (not) armed: Tune's Auto mode is Live when armed.
pub fn latencyOfArmed(kind: F.Kind, p: *const [F.max_params]f32, fs: f64, armed: bool) u32 {
    return switch (kind) {
        .compressor => @intFromFloat(@round(std.math.clamp(p[F.comp.lookahead], 0, dsp.dyn.max_lookahead_ms) * 0.001 * fs)),
        .saturator => dsp.sat.latency,
        .limiter => @intCast(dsp.dyn.Limiter.latency(fs, &limParams(p))),
        .delay, .multiband => 0,
        .tune => @intCast(dsp.tune.Tune.latencyFor(fs, dsp.tune.modeOf(p, armed))),
        .reverb => dsp.reverb.Reverb.latency,
        .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock => 0,
        .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm => 0,
        .station => if (station.available) station.latency else 0,
    };
}

fn dbOf(g: f64) f32 {
    return @floatCast(if (g > 1e-6) 20 * std.math.log10(g) else -120);
}

/// ---- D79: the analysis tap of an analysis device (any thread).
pub fn analysisTap(b: *const FxBox) ?*const dsp.analysis.Tap {
    return switch (b.st) {
        .tap => |z| z,
        else => null,
    };
}

/// ---- Reverb: the live scope (input / wet) of a reverb box, for the UI spectrum (any thread).
pub fn reverbScope(b: *const FxBox) ?*const dsp.reverb.Scope {
    return switch (b.st) {
        .reverb => |z| &z.scope,
        else => null,
    };
}

pub fn compParams(p: *const [F.max_params]f32) dsp.dyn.CompParams {
    const C = F.comp;
    return .{
        .threshold_db = p[C.threshold],
        .ratio = p[C.ratio],
        .knee_db = p[C.knee],
        .attack_ms = p[C.attack],
        .release_ms = p[C.release],
        .detector = if (p[C.detector] >= 0.5) .rms else .peak,
        .lookahead_ms = p[C.lookahead],
        .makeup_db = p[C.makeup],
        .mix = p[C.mix],
        .sc_hpf_hz = if (p[C.sc_hpf] >= 20) p[C.sc_hpf] else 20,
        .auto_release = p[C.auto_release] >= 0.5,
    };
}

pub fn limParams(p: *const [F.max_params]f32) dsp.dyn.LimParams {
    const L = F.lim;
    return .{
        .input_db = p[L.input],
        .ceiling_db = p[L.ceiling],
        .release_ms = p[L.release],
        .lookahead_ms = p[L.lookahead],
        .true_peak = p[L.true_peak] < 0.5,
    };
}

pub fn satParams(p: *const [F.max_params]f32) dsp.sat.Params {
    const S = F.sat;
    return .{
        .drive_db = p[S.drive],
        .curve = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(p[S.curve], 0, 3)))),
        .output_db = p[S.output],
        .mix = p[S.mix],
        .bias = p[S.bias],
        .auto_gain = p[S.auto_gain] >= 0.5,
    };
}

pub fn delayParams(p: *const [F.max_params]f32, bpm: f64, bpb: u8, fs: f64) dsp.delay.Params {
    const D = F.delay;
    const sync = p[D.sync] >= 0.5;
    const secs: f64 = if (sync)
        F.divisionQuarters(@intFromFloat(@max(0, p[D.division])), bpb) * 60.0 / bpm
    else
        p[D.time] * 0.001;
    // Legacy projects saved before Echo v2 have 0 for indices 8..20 (filter_q min is 0.5).
    const v2 = p[D.filter_q] >= 0.1;
    const r_secs: f64 = if (sync)
        F.divisionQuarters(@intFromFloat(@max(0, p[D.r_division])), bpb) * 60.0 / bpm
    else
        @max(1.0, p[D.r_time]) * 0.001;
    const mode: dsp.delay.Mode = if (v2)
        @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[D.mode]), 0, 3))))
    else
        .stereo;
    const time_mode: dsp.delay.TimeMode = if (v2)
        @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[D.time_mode]), 0, 2))))
    else
        .fade;
    const mix_law: dsp.delay.MixLaw = if (v2)
        (if (p[D.mix_law] >= 0.5) .linear else .equal_power)
    else
        .linear;
    return .{
        .time = secs * fs,
        .feedback = p[D.feedback],
        .pingpong = p[D.pingpong] >= 0.5,
        .hp_hz = p[D.hp],
        .lp_hz = p[D.lp],
        .mix = p[D.mix],
        .mode = mode,
        .time_r = if (mode == .dual_lr) r_secs * fs else null,
        .offset_frac = if (v2) p[D.offset] else 0,
        .time_mode = time_mode,
        .drive = if (v2) p[D.drive] else 0,
        .mod_rate_hz = if (v2) @max(0.05, p[D.mod_rate]) else 0.6,
        .mod_depth = if (v2) p[D.mod_depth] else 0,
        .duck_db = if (v2) p[D.ducking] else 0,
        .freeze = v2 and p[D.freeze] >= 0.5,
        .width = if (v2) p[D.width] else 1,
        .filter_q = if (v2) p[D.filter_q] else 0.7071,
        .mix_law = mix_law,
    };
}

pub fn mbParams(p: *const [F.max_params]f32) dsp.xover.Params {
    const M = F.mb;
    var o: dsp.xover.Params = .{ .xlo = p[M.xlo], .xhi = p[M.xhi], .output_db = p[M.output], .mix = p[M.mix] };
    for (0..3) |b| {
        const bi: u32 = @intCast(b);
        o.bands[b] = .{
            .threshold_db = p[M.band(bi, M.threshold)],
            .ratio = p[M.band(bi, M.ratio)],
            .knee_db = 6,
            .attack_ms = p[M.band(bi, M.attack)],
            .release_ms = p[M.band(bi, M.release)],
            .makeup_db = p[M.band(bi, M.makeup)],
        };
    }
    return o;
}

/// Process one chunk. `key` = the key signal for this chunk (already aligned), or null.
pub fn process(ref: *const FxRef, params: *const [F.max_params]f32, bpm: f64, bpb: u8, l: []f32, r: []f32, key: ?[2][]const f32) void {
    processAt(ref, params, bpm, bpb, l, r, key, null);
}

/// `song0` = song sample of l[0] at the device's input (Tune graph edits), or null.
pub fn processAt(ref: *const FxRef, params: *const [F.max_params]f32, bpm: f64, bpb: u8, l: []f32, r: []f32, key: ?[2][]const f32, song0: ?i64) void {
    const b = ref.box;
    var gr: [3]f32 = .{ 0, 0, 0 };
    switch (b.st) {
        .comp => |*c| {
            const cp = compParams(params);
            c.process(&cp, l, r, key);
            gr[0] = c.gr_db;
        },
        .delay => |*d| {
            const dp = delayParams(params, bpm, bpb, b.fs);
            d.process(&dp, l, r);
            gr = .{ d.wet_rms[0], d.wet_rms[1], d.duck_gr_db };
        },
        .sat => |*s| {
            const sp = satParams(params);
            s.process(&sp, l, r);
        },
        .lim => |*m| {
            const lp = limParams(params);
            m.process(&lp, l, r);
            gr[0] = m.gr_db;
        },
        .mb => |*m| {
            const mp = mbParams(params);
            m.process(&mp, l, r);
            gr = m.gr_db;
        },
        .tune => |z| {
            var tp = dsp.tune.paramsOfArmed(params, ref.armed);
            tp.edits = ref.edits;
            tp.song0 = song0;
            z.process(tp, l, r);
            gr = .{ z.detected_hz, z.corrected_hz, @floatFromInt(z.target_note) };
        },
        // ---- Reverb: meters = wet level (dB), ducking and gate gain (dB)
        .reverb => |z| {
            z.process(&dsp.reverb.paramsOf(params, bpm, bpb, b.fs), l, r);
            gr = .{ z.wet_level, dbOf(z.duck_gain), dbOf(z.gate_gain) };
        },
        // ---- Wave 3 SOTA Native FX (R37 §3)
        .util => |z| {
            const up = dsp.utility.paramsOf(params[0..32]);
            z.process(&up, l, r);
        },
        .mod => |z| {
            const mp = dsp.modfx.paramsOf(params[0..32], bpm, bpb);
            z.process(&mp, l, r);
            gr = .{ z.wet_rms[0], z.wet_rms[1], z.lfo_l };
        },
        .af => |z| {
            const ap = dsp.autofilter.paramsOf(params[0..32], bpm, bpb);
            z.process(&ap, l, r, if (key) |k| k[0] else null, if (key) |k| k[1] else null);
            gr = .{ z.cutoff_hz, z.env_val, z.lfo_val };
        },
        .ds => |z| {
            const dp = dsp.deesser.paramsOf(params[0..32]);
            z.process(&dp, l, r);
            gr[0] = z.gr_db;
        },
        .gt => |z| {
            const gp = dsp.gate_trans.paramsOf(params[0..32]);
            z.process(&gp, l, r);
            gr = .{ z.gr_db, z.trans_db, if (z.gate_open) 1.0 else 0.0 };
        },
        .lf => |z| {
            const lp = dsp.lofi.paramsOf(params[0..32]);
            z.process(&lp, l, r);
        },
        .midi_pass => return,
        // ---- D79 analysis: audio untouched, samples to the tap (loudness meters there)
        .tap => |z| z.put(l, r, if (b.kind == .loudness) params[F.loud.reset] else 0),
        .smp, .drm, .spc, .fmz, .stn => return, // instruments: `processInst`
    }
    for (&b.gr, gr) |*a, v| a.store(@bitCast(v), .monotonic);
}

// ---------------------------------------------------------------- compile helpers

/// Stable topological re-sort of `g.order` with key → consumer edges added (each only if it
/// keeps the graph acyclic), then tap indices for the accepted keys.
pub fn orderSidechains(a: std.mem.Allocator, g: *graph.Graph, p: *const core.Project, tracks: []graph.Track) !void {
    const n = tracks.len;
    if (n == 0) return;
    var any = false;
    for (tracks) |*t| {
        for (t.fxs) |f| any = any or f.key_track != P.none;
        for (t.eqs) |e| any = any or e.key_track != P.none;
    }
    if (!any) return;
    // adjacency: bit matrix of "i must come before j"
    const W = std.DynamicBitSetUnmanaged;
    const before = try a.alloc(W, n);
    for (before) |*b| b.* = try W.initEmpty(a, n);
    var owner: [graph.max_buses]?usize = @splat(null);
    for (tracks, 0..) |*t, i| if (t.bus) |bi| {
        owner[bi] = i;
    };
    for (tracks, 0..) |*t, i| {
        if (t.dest) |d| if (owner[d]) |j| before[i].set(j);
        for (t.sends) |sd| if (owner[sd.bus]) |j| before[i].set(j);
    }
    const reach = struct {
        // does `from` reach `to` through `before` edges?
        fn f(al: std.mem.Allocator, bf: []const W, from: usize, to: usize) !bool {
            var seen = try W.initEmpty(al, bf.len);
            var stack: std.ArrayList(usize) = .empty;
            try stack.append(al, from);
            seen.set(from);
            while (stack.pop()) |x| {
                if (x == to) return true;
                var it = bf[x].iterator(.{});
                while (it.next()) |y| if (!seen.isSet(y)) {
                    seen.set(y);
                    try stack.append(al, y);
                };
            }
            return false;
        }
    }.f;
    var tap_of = try a.alloc(?u16, n);
    @memset(tap_of, null);
    var n_taps: u16 = 0;
    for (tracks, 0..) |*t, ci| for (@constCast(t.fxs)) |*f| {
        if (f.key_track == P.none) continue;
        const ki = p.trackIndex(f.key_track) orelse {
            f.key_track = P.none;
            continue;
        };
        if (ki == ci or try reach(a, before, ci, ki)) {
            g.sc_dropped += 1;
            f.key_track = P.none;
            continue;
        }
        if (tap_of[ki] == null) {
            if (n_taps == max_taps) {
                g.sc_dropped += 1;
                f.key_track = P.none;
                continue;
            }
            tap_of[ki] = n_taps;
            n_taps += 1;
        }
        before[ki].set(ci);
        f.key = tap_of[ki];
    };
    // EQ v2: dynamic bands keyed by another track, same rules
    for (tracks, 0..) |*t, ci| for (@constCast(t.eqs)) |*f| {
        if (f.key_track == P.none) continue;
        const ki = p.trackIndex(f.key_track) orelse {
            f.key_track = P.none;
            continue;
        };
        if (ki == ci or try reach(a, before, ci, ki)) {
            g.sc_dropped += 1;
            f.key_track = P.none;
            continue;
        }
        if (tap_of[ki] == null) {
            if (n_taps == max_taps) {
                g.sc_dropped += 1;
                f.key_track = P.none;
                continue;
            }
            tap_of[ki] = n_taps;
            n_taps += 1;
        }
        before[ki].set(ci);
        f.key = tap_of[ki];
    };
    for (tracks, 0..) |*t, i| t.sc_tap = tap_of[i];
    g.n_taps = n_taps;
    // Kahn, picking the earliest track in the old order among the ready ones
    var indeg = try a.alloc(u32, n);
    @memset(indeg, 0);
    for (before) |b| {
        var it = b.iterator(.{});
        while (it.next()) |j| indeg[j] += 1;
    }
    var pos = try a.alloc(usize, n);
    for (g.order, 0..) |oi, k| pos[oi] = k;
    const out = try a.alloc(u16, g.order.len);
    var done = try W.initEmpty(a, n);
    for (out) |*o| {
        var best: ?usize = null;
        for (g.order) |oi| if (!done.isSet(oi) and indeg[oi] == 0) {
            if (best == null or pos[oi] < pos[best.?]) best = oi;
        };
        const b = best orelse return; // cannot happen (edges were kept acyclic); keep the old order
        o.* = @intCast(b);
        done.set(b);
        var it = before[b].iterator(.{});
        while (it.next()) |j| indeg[j] -= 1;
    }
    g.order = out;
}

/// Per-track chain latency with sidechain alignment. `in_lat` = the track's bus input latency,
/// `out_lat` = every earlier track's output latency (keys are earlier by construction).
/// Sets `t.pre` and each keyed device's `key_pdc`; returns the track's output latency.
pub fn chainLatency(t: *graph.Track, in_lat: u32, out_lat: []const u32, p: *const core.Project) u32 {
    // pass 1: how much the chain input must be delayed so no key arrives late
    var l = in_lat;
    var pre: u32 = 0;
    for (t.chain) |link| switch (link) {
        .plugin => |i| if (!t.plugins[i].bypass) {
            l += t.plugins[i].box.inst.latency();
        },
        .fx => |i| {
            const f = &t.fxs[i];
            if (f.key != null) if (p.trackIndex(f.key_track)) |ki| {
                pre = @max(pre, out_lat[ki] -| l);
            };
            l += f.latency;
        },
        .eq => |i| {
            // EQ v2: in linear phase the dynamic bands sit after the FIR, so the key is needed
            // `latency` later than the device's input
            const e = &t.eqs[i];
            if (e.key != null) if (p.trackIndex(e.key_track)) |ki| {
                pre = @max(pre, out_lat[ki] -| (l + eqKeyLag(e)));
            };
            l += e.latency;
        },
        else => {},
    };
    // pass 2: key delays
    t.pre = pre;
    l = in_lat + pre;
    for (t.chain) |link| switch (link) {
        .plugin => |i| if (!t.plugins[i].bypass) {
            l += t.plugins[i].box.inst.latency();
        },
        .fx => |i| {
            const f = &@constCast(t.fxs)[i];
            if (f.key != null) if (p.trackIndex(f.key_track)) |ki| {
                f.key_pdc = l - out_lat[ki];
            };
            l += f.latency;
        },
        .eq => |i| {
            const e = &@constCast(t.eqs)[i];
            if (e.key != null) if (p.trackIndex(e.key_track)) |ki| {
                e.key_pdc = l + eqKeyLag(e) - out_lat[ki];
            };
            l += e.latency;
        },
        else => {},
    };
    return l;
}

fn eqKeyLag(e: *const graph.Eq) u32 {
    return if (e.set.cfg.phase == .linear) e.latency else 0;
}
