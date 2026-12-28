//! Native instruments (docs/instruments.md): the DSP of the sampler, the drum rack and the
//! specimen synth. No allocation, no locks: the engine owns one `Sampler` / `Drums` / `Specimen`
//! per device (heap, control thread) and calls `process` per chunk on the audio thread.
//!
//! Determinism: every voice decision depends only on the events and the song position, so the
//! same notes give the same audio for any block size (offline == realtime):
//!   * per-note randomness (D125: Specimen's noise and unison phases, the Sampler's random round
//!     robin) hashes (note start tick, key, device seed), never a running RNG or a note id, so
//!     live, offline, freeze and bounce give the same bits, and so do the same notes with new ids;
//!   * the specimen LFO is a function of the song sample, not of a free-running phase;
//!   * envelopes and filters advance per sample; coefficient updates happen on a fixed 16-sample
//!     grid of the song clock (`sub`), never on block boundaries.
const std = @import("std");
const core = @import("core");

const F = core.fx;
/// D100 live-devices: the FM synth (Live Operator imports).
pub const fm = @import("fm.zig");
const tau: f32 = 2 * std.math.pi;

/// Coefficients (filter cutoff, glide, curve values) refresh every `sub` song samples.
pub const sub = 16;
pub const max_voices = 32;
pub const max_zones = 256;
pub const max_pads = core.project.max_pads;

// ------------------------------------------------------------------ events

/// bend (-1..1 of the instrument's own range) and pressure are whole-channel (D194).
pub const EvKind = enum(u8) { on, off, expr, cc, bend, pressure };
pub const Expr = enum(u8) { tuning, pressure, brightness, pan, other };
pub const Ev = struct {
    offset: u32,
    /// on: the note's song position in ticks (`core.time`), the seed of its randomness (D125);
    /// `no_tick` when the host has no musical time (then the song sample stands in).
    tick: i64 = no_tick,
    kind: EvKind,
    key: u8 = 0,
    note_id: i32 = -1,
    /// on/off: velocity 0..1; expr: tuning in semitones, pan/pressure/brightness 0..1; cc: 0..1.
    value: f32 = 0,
    expr: Expr = .other,
    /// cc: controller number.
    cc: u8 = 0,
    /// MIDI channel (MPE).
    ch: u4 = 0,
};

// ------------------------------------------------------------------ helpers

pub const no_tick = std.math.minInt(i64);
/// Seeds use the note's position on a 1/960-quarter grid: a note's tick read back from its
/// sample lands on the same grid point at 44.1k, 48k or 96k.
const seed_grid: i64 = @divExact(core.time.ticks_per_quarter, 960);

/// D125: the seed of one note's randomness — its start tick, its key and the device (`dev`, so
/// two instances playing the same notes differ). Never a running RNG, never the note id.
pub fn noteSeed(dev: u64, e: Ev, x: i64) u64 {
    const pos: i64 = if (e.tick != no_tick) @divFloor(e.tick + @divFloor(seed_grid, 2), seed_grid) else x;
    return hash(hash(dev ^ 0x5EED_0D3C_A11E_D125) ^ hash(@bitCast(pos)) ^ (@as(u64, e.key) *% 0x9FB2_1C65_1E98_DF25));
}

/// Does event `e` address the voice playing (`note_id`, `key`)? By note id when both carry one,
/// else by key. (Ids of −1 must never match each other: MIDI input and VST3/AU hosts send no ids,
/// and a note-off then released every held voice.)
fn sameNote(note_id: i32, key: u8, e: Ev) bool {
    if (note_id >= 0 and e.note_id >= 0) return note_id == e.note_id;
    return key == e.key;
}

fn dbLin(db: f32) f32 {
    return std.math.pow(f32, 10, db / 20);
}
fn semis(st: f32) f32 {
    return std.math.exp2(st / 12);
}
fn hash(x: u64) u64 {
    var z = x +% 0x9E3779B97F4A7C15;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}
fn unit(h: u64) f32 {
    return @as(f32, @floatFromInt(h >> 40)) / @as(f32, @floatFromInt(@as(u64, 1) << 24));
}
/// Soft clip (rational tanh), unity slope at 0.
fn softClip(x: f32) f32 {
    const c = std.math.clamp(x, -3, 3);
    return c * (27 + c * c) / (27 + 9 * c * c);
}
fn panGains(pan: f32) [2]f32 {
    const p = std.math.clamp(pan, -1, 1);
    const a = (p + 1) * std.math.pi / 4;
    return .{ @cos(a) * std.math.sqrt2, @sin(a) * std.math.sqrt2 };
}

/// Linear attack, exponential decay / release (time constants reach −60 dB in the given time).
/// D100 live-devices: `coefLive` gives Live's envelope instead: each segment runs from where it
/// starts to its target in exactly its time, bent by its slope (0 = straight line).
pub const Adsr = struct {
    stage: Stage = .idle,
    v: f32 = 0,
    /// Live mode: progress through the stage (0..1) and the level it started from.
    x: f32 = 0,
    v0: f32 = 0,
    pub const Stage = enum { idle, att, dec, sus, rel };
    pub const Coef = struct {
        att: f32,
        dec: f32,
        sus: f32,
        rel: f32,
        live: bool = false,
        slope: [3]f32 = .{ 0, 0, 0 },
    };

    pub fn coef(a_ms: f32, d_ms: f32, s: f32, r_ms: f32, fs: f32) Coef {
        return .{
            .att = 1 / @max(1, a_ms * 0.001 * fs),
            .dec = @exp(-6.9 / @max(1, d_ms * 0.001 * fs)),
            .sus = std.math.clamp(s, 0, 1),
            .rel = @exp(-6.9 / @max(1, r_ms * 0.001 * fs)),
        };
    }
    /// Live's envelope: per-sample progress of each stage and the slopes (attack, decay, release).
    pub fn coefLive(a_ms: f32, d_ms: f32, s: f32, r_ms: f32, slopes: [3]f32, fs: f32) Coef {
        return .{
            .att = 1 / @max(1, a_ms * 0.001 * fs),
            .dec = 1 / @max(1, d_ms * 0.001 * fs),
            .sus = std.math.clamp(s, 0, 1),
            .rel = 1 / @max(1, r_ms * 0.001 * fs),
            .live = true,
            .slope = slopes,
        };
    }
    /// Live's segment shape at progress x (0..1) for slope s (−1..1) over a segment that moves
    /// the level by `d0` (linear, > 0): 0 = straight; s > 0 moves fast first, s < 0 slow first.
    /// Slope 1 is Live's measured law: geometric from `d0` to the fixed floor `live_floor` over
    /// the segment (`liveBendK`).
    /// Between, Live mixes: (1 − |s|)·straight + |s|·the full curve of the same sign (D100 round
    /// 6, R5lab S03/S05: slopes ±0.5 are the average of slope 0 and ±1 within 0.02 at every point
    /// of attack, decay and release).
    pub fn bend(x: f32, s: f32, d0: f32) f32 {
        const a = @min(@abs(s), 1);
        if (a < 1e-3) return x;
        const k = std.math.sign(s) * liveBendK(d0);
        if (@abs(k) < 1e-3) return x;
        const full = (1 - @exp(-k * x)) / (1 - @exp(-k));
        return (1 - a) * x + a * full;
    }
    pub fn on(e: *Adsr) void {
        e.stage = .att;
        e.x = 0;
        e.v0 = e.v;
    }
    pub fn off(e: *Adsr) void {
        if (e.stage != .idle) {
            e.stage = .rel;
            e.x = 0;
            e.v0 = e.v;
        }
    }
    pub fn next(e: *Adsr, c: *const Coef) f32 {
        if (c.live) return e.nextLive(c);
        switch (e.stage) {
            .idle => e.v = 0,
            .att => {
                e.v += c.att;
                if (e.v >= 1) {
                    e.v = 1;
                    e.stage = .dec;
                }
            },
            .dec => {
                e.v = c.sus + (e.v - c.sus) * c.dec;
                if (e.v - c.sus < 1e-4) e.stage = .sus;
            },
            .sus => e.v = c.sus,
            .rel => {
                e.v *= c.rel;
                if (e.v < 1e-5) {
                    e.v = 0;
                    e.stage = .idle;
                }
            },
        }
        return e.v;
    }
    fn nextLive(e: *Adsr, c: *const Coef) f32 {
        switch (e.stage) {
            .idle => e.v = 0,
            .att => {
                e.x += c.att;
                if (e.x >= 1) {
                    e.v = 1;
                    e.x = 0;
                    e.v0 = 1;
                    e.stage = if (c.sus >= 1) .sus else .dec;
                } else e.v = e.v0 + (1 - e.v0) * bend(e.x, c.slope[0], 1 - e.v0);
            },
            .dec => {
                e.x += c.dec;
                if (e.x >= 1) {
                    e.v = c.sus;
                    e.stage = .sus;
                } else e.v = 1 + (c.sus - 1) * bend(e.x, c.slope[1], 1 - c.sus);
            },
            .sus => e.v = c.sus,
            .rel => {
                e.x += c.rel;
                if (e.x >= 1) {
                    e.v = 0;
                    e.stage = .idle;
                } else e.v = e.v0 * (1 - bend(e.x, c.slope[2], e.v0));
            },
        }
        return e.v;
    }
};

/// D100 render parity: Live's envelope floor. A slope-1 segment moves the distance to its target
/// geometrically from where it starts (`d0`) down to this fixed level at the segment's end, so
/// its dB rate depends on the start: a release from full level falls 84 dB over the knob time,
/// one from sustain 0.1 (−20 dB) falls 64 dB. Measured on Live 12.2.7 (R5lab S06, a 250 Hz sine
/// in Simpler: release 0.2134 dB/ms from −20 dB with a 300 ms knob; decay 1 → 0.1 within 0.1 dB;
/// report §3g); it also reproduces round 5's Grand Piano releases (§3f) with Time < Key
/// referred to key 70. Slope 0 is a straight line in amplitude (exact). Slopes between are
/// not fitted yet: Live's ±0.5 curves differ from this family by up to 10 dB (S03, S05).
pub const live_floor: f32 = 6.30957e-5; // −84 dB

/// How much a slope of 1 bends a Live segment that moves the level by `d0`: ln(d0 / floor).
pub fn liveBendK(d0: f32) f32 {
    return @log(@max(d0, live_floor * 1.01) / live_floor);
}

/// D100 render parity: Live Simpler's Time < Key (`pct` as stored, −100 … 100): every envelope
/// time is multiplied by 2^(−live_tk_oct · pct/100 · (key − live_tk_ref) / 12). Measured on
/// Live 12.2.7 (R5lab S07–S09: release rates at keys 36–84 for −50, 30, 100 %): linear in the
/// amount (−0.567 octave of time per octave of key at 100 %), times unchanged at key 70 for
/// every amount.
pub fn liveTimeKey(key: u8, pct: f32) f32 {
    if (pct == 0) return 1;
    return std.math.exp2(-live_tk_oct * pct / 100 * (@as(f32, @floatFromInt(key)) - live_tk_ref) / 12);
}
pub const live_tk_oct: f32 = 0.5687;
pub const live_tk_ref: f32 = 70;

/// Zavalishin TPT state-variable filter (12 dB/oct), one channel.
pub const Svf = struct {
    ic1: f32 = 0,
    ic2: f32 = 0,
    pub const Mode = enum { lp, hp, bp };
    pub const Coef = struct { a1: f32, a2: f32, a3: f32, k: f32 };
    pub fn coef(fc: f32, res: f32, fs: f32) Coef {
        return coefK(fc, 2 - 1.96 * std.math.clamp(res, 0, 1), fs);
    }
    /// With the damping k = 1/Q given directly.
    pub fn coefK(fc: f32, k: f32, fs: f32) Coef {
        const g = @tan(std.math.pi * std.math.clamp(fc, 10, fs * 0.45) / fs);
        const a1 = 1 / (1 + g * (g + k));
        return .{ .a1 = a1, .a2 = g * a1, .a3 = g * g * a1, .k = k };
    }
    pub fn tick(f: *Svf, c: *const Coef, mode: Mode, x: f32) f32 {
        const v3 = x - f.ic2;
        const v1 = c.a1 * f.ic1 + c.a2 * v3;
        const v2 = f.ic2 + c.a2 * f.ic1 + c.a3 * v3;
        f.ic1 = 2 * v1 - f.ic1;
        f.ic2 = 2 * v2 - f.ic2;
        return switch (mode) {
            .lp => v2,
            .bp => v1,
            .hp => x - c.k * v1 - v2,
        };
    }
};

/// Zero-delay-feedback 4-pole ladder (24 dB/oct), soft-clipped feedback, one channel.
pub const Ladder = struct {
    s: [4]f32 = @splat(0),
    pub const Coef = struct { G: f32, k: f32 };
    pub fn coef(fc: f32, res: f32, fs: f32) Coef {
        const g = @tan(std.math.pi * std.math.clamp(fc, 10, fs * 0.45) / fs);
        return .{ .G = g / (1 + g), .k = 3.9 * std.math.clamp(res, 0, 1) };
    }
    pub fn tick(f: *Ladder, c: *const Coef, x: f32) f32 {
        const G = c.G;
        const b = 1 - G;
        const S = b * (G * G * G * f.s[0] + G * G * f.s[1] + G * f.s[2] + f.s[3]);
        const G4 = G * G * G * G;
        const y4 = (G4 * x + S) / (1 + c.k * G4);
        var u = softClip(x - c.k * y4);
        for (&f.s) |*s| {
            const v = (u - s.*) * G;
            const y = v + s.*;
            s.* = y + v;
            u = y;
        }
        return u * (1 + 0.5 * c.k); // keep the passband level as resonance rises
    }
};

/// D100 round 6: Live Simpler's resonance → the SVF damping k = 1/Q of one 12 dB stage, measured
/// on Live 12.2.7 (R5lab S13–S24, noise through every type at 250 Hz–4 kHz; docs/tests/
/// render-parity §3h): Q 0.5 / 1.357 / ≈18 at Res 0 / 0.3 / 0.9, k = 2 − 2.03·Res^0.393. The
/// 24 dB modes are two identical stages, each damped less: k = 2 − 1.605·Res^0.393 (Q 1.0 at 0.3).
/// Both fit Live's response within 0.3 dB rms at Res 0.3.
pub fn liveSvfK(res: f32, steep: bool) f32 {
    const r = std.math.clamp(res, 0, 1.25);
    const c: f32 = if (steep) 1.605 else 2.03;
    return std.math.clamp(2 - c * std.math.pow(f32, r, 0.393), 0.02, 2);
}

/// The filter a sampler voice runs (choice index of `fx.filter_types`).
const VoiceFilter = struct {
    svf: [2]Svf = @splat(.{}),
    svf2: [2]Svf = @splat(.{}),
    lad: [2]Ladder = @splat(.{}),
    sc: Svf.Coef = undefined,
    lc: Ladder.Coef = undefined,

    /// `live`: Live Simpler's resonance law (`liveSvfK`).
    fn set(f: *VoiceFilter, kind: u8, fc: f32, res: f32, fs: f32, live: bool) void {
        if (kind == 2) {
            f.lc = Ladder.coef(fc, res, fs);
            return;
        }
        f.sc = Svf.coef(fc, res, fs);
        if (live) f.sc = Svf.coefK(fc, liveSvfK(res, kind >= 5), fs);
    }
    fn run(f: *VoiceFilter, kind: u8, ch: usize, x: f32) f32 {
        return switch (kind) {
            1 => f.svf[ch].tick(&f.sc, .lp, x),
            2 => f.lad[ch].tick(&f.lc, x),
            3 => f.svf[ch].tick(&f.sc, .hp, x),
            4 => f.svf[ch].tick(&f.sc, .bp, x),
            5 => f.svf2[ch].tick(&f.sc, .lp, f.svf[ch].tick(&f.sc, .lp, x)),
            6 => f.svf2[ch].tick(&f.sc, .hp, f.svf[ch].tick(&f.sc, .hp, x)),
            7 => f.svf2[ch].tick(&f.sc, .bp, f.svf[ch].tick(&f.sc, .bp, x)),
            else => x,
        };
    }
};

// ------------------------------------------------------------------ samples and zones

/// One sample zone as the engine compiled it (slices into the immutable media store).
pub const Zone = struct {
    ch: [2][]const f32,
    /// media rate (frames per second of `ch`).
    rate: f64,
    root: u8 = 60,
    lo_key: u8 = 0,
    hi_key: u8 = 127,
    lo_vel: u8 = 1,
    hi_vel: u8 = 127,
    rr: u8 = 0,
    gain: f32 = 1,
    /// cents
    tune: f32 = 0,
    start: usize = 0,
    end: usize = 0,
    loop: bool = false,
    ls: usize = 0,
    le: usize = 0,
    xf: usize = 0,
    /// drum pad index, or `core.project.no_pad`.
    pad: u8 = core.project.no_pad,
    /// D100: the zone's own Live envelope (`on` false = the device's).
    env: core.project.ZoneEnv = .{},

    fn matches(z: *const Zone, key: u8, vel7: u8) bool {
        return key >= z.lo_key and key <= z.hi_key and vel7 >= z.lo_vel and vel7 <= z.hi_vel;
    }
    fn frames(z: *const Zone) usize {
        return @min(z.ch[0].len, z.ch[1].len);
    }
    /// 4-point Hermite read of channel `c` at fractional frame `pos` (clamped inside [0, n)).
    fn at(z: *const Zone, c: usize, pos: f64) f32 {
        const d = z.ch[c];
        const n = z.frames();
        if (n == 0) return 0;
        const ip: i64 = @intFromFloat(@floor(pos));
        const t: f32 = @floatCast(pos - @floor(pos));
        const S = struct {
            fn g(dd: []const f32, nn: usize, i: i64) f32 {
                if (i < 0 or i >= @as(i64, @intCast(nn))) return 0;
                return dd[@intCast(i)];
            }
        };
        const xm = S.g(d, n, ip - 1);
        const x0 = S.g(d, n, ip);
        const x1 = S.g(d, n, ip + 1);
        const x2 = S.g(d, n, ip + 2);
        const c0 = x0;
        const c1 = 0.5 * (x1 - xm);
        const c2 = xm - 2.5 * x0 + 2 * x1 - 0.5 * x2;
        const c3 = 0.5 * (x2 - xm) + 1.5 * (x0 - x1);
        return ((c3 * t + c2) * t + c1) * t + c0;
    }
    /// Read with the loop crossfade applied (equal power over the `xf` frames before `le`).
    fn read(z: *const Zone, c: usize, pos: f64) f32 {
        if (!z.loop or z.xf == 0) return z.at(c, pos);
        const xs: f64 = @floatFromInt(z.le - z.xf);
        if (pos < xs) return z.at(c, pos);
        const u: f32 = @floatCast(std.math.clamp((pos - xs) / @as(f64, @floatFromInt(z.xf)), 0, 1));
        const back = pos - @as(f64, @floatFromInt(z.le - z.ls));
        return z.at(c, pos) * @cos(u * std.math.pi / 2) + z.at(c, back) * @sin(u * std.math.pi / 2);
    }
};

/// Pick the zones a note plays: every matching zone with rr == 0, plus the round-robin turn
/// among matching zones with rr > 0. `turn` = 1-based round-robin position wanted.
fn pickZones(zones: []const Zone, pad: u8, key: u8, vel7: u8, rr_mode: u8, counter: *u32, seed: u64, out: []u16) usize {
    var n: usize = 0;
    var rr_max: u8 = 0;
    for (zones) |*z| if (z.pad == pad and z.matches(key, vel7)) {
        rr_max = @max(rr_max, z.rr);
    };
    var turn: u8 = 0;
    if (rr_max > 0) {
        turn = switch (rr_mode) {
            0 => 1, // off: always the first
            2 => @intCast(1 + (hash(seed) % rr_max)),
            else => blk: {
                const t: u8 = @intCast(1 + (counter.* % rr_max));
                counter.* +%= 1;
                break :blk t;
            },
        };
    }
    for (zones, 0..) |*z, i| if (z.pad == pad and z.matches(key, vel7) and (z.rr == 0 or z.rr == turn)) {
        if (n == out.len) break;
        out[n] = @intCast(i);
        n += 1;
    };
    return n;
}

// ------------------------------------------------------------------ sample voice (sampler + drums)

const SVoice = struct {
    on: bool = false,
    zone: u16 = 0,
    key: u8 = 0,
    note_id: i32 = -1,
    vel: f32 = 0,
    pos: f64 = 0,
    rev: bool = false,
    /// glide: current and target pitch (semitones relative to the zone root, before transpose).
    pitch: f32 = 0,
    target: f32 = 0,
    amp: Adsr = .{},
    flt: Adsr = .{},
    penv: f32 = 0,
    filt: VoiceFilter = .{},
    /// Per grid cell (`sub`): computed at the cell start (or at note-on), reused for a cell
    /// split by block or event boundaries, so the output does not depend on the split.
    fresh: bool = true,
    step: f64 = 0,
    // MPE (per note): semitones, 0..1, 0..1, -1..1
    bend: f32 = 0,
    press: f32 = 0,
    slide: f32 = 0.5,
    pan: f32 = 0,
    gate: bool = false,
    age: u64 = 0,
    // drums
    pad: u8 = core.project.no_pad,
    choke: u8 = 0,
    /// fast release after a choke (pad release time).
    choked: bool = false,
};

fn freeVoice(vs: []SVoice, limit: usize, clock: u64) *SVoice {
    var active: usize = 0;
    for (vs) |*v| active += @intFromBool(v.on);
    if (active < limit) for (vs) |*v| if (!v.on) return v;
    // steal: the oldest released voice, else the oldest
    var best: ?*SVoice = null;
    for (vs) |*v| if (v.on and !v.gate and (best == null or v.age < best.?.age)) {
        best = v;
    };
    if (best) |b| return b;
    for (vs) |*v| if (v.on and (best == null or v.age < best.?.age)) {
        best = v;
    };
    _ = clock;
    return best orelse &vs[0];
}

fn applyExpr(vs: []SVoice, e: Ev) void {
    for (vs) |*v| if (v.on and v.gate and sameNote(v.note_id, v.key, e)) switch (e.expr) {
        .tuning => v.bend = e.value,
        .pressure => v.press = e.value,
        .brightness => v.slide = e.value,
        .pan => v.pan = e.value * 2 - 1,
        .other => {},
    };
}

// ------------------------------------------------------------------ sampler

pub const Sampler = struct {
    fs: f32,
    /// Per-device seed (the engine sets the device id): random round robin differs per instance.
    dev: u64 = 0,
    voices: [max_voices]SVoice = @splat(.{}),
    rr: u32 = 0,
    clock: u64 = 0,
    last_pitch: ?f32 = null,
    held: [16]u8 = undefined,
    n_held: u8 = 0,
    /// mod wheel (CC 1) adds vibrato depth, sustain pedal (CC 64) holds note-offs.
    sustain: bool = false,
    sus_keys: [128]bool = @splat(false),

    pub fn init(fs: f64) Sampler {
        return .{ .fs = @floatCast(fs) };
    }
    pub fn reset(s: *Sampler) void {
        s.* = .{ .fs = s.fs, .dev = s.dev };
    }

    fn noteOn(s: *Sampler, p: *const [F.max_params]f32, zones: []const Zone, e: Ev, x: i64) void {
        const mode: u8 = @intFromFloat(p[F.sampler.mode]);
        // Live picks a velocity zone by the whole part of the (float) velocity (§3e)
        const v127 = e.value * 127;
        const vel7: u8 = @intFromFloat(std.math.clamp(if (p[F.sampler.live] >= 0.5) @floor(v127 + 1e-3) else @round(v127), 1, 127));
        const glide = p[F.sampler.glide] > 0;
        if (s.n_held < s.held.len) {
            s.held[s.n_held] = e.key;
            s.n_held += 1;
        }
        // mono / legato: one voice; legato keeps the envelopes running and glides
        if (mode != 0) {
            for (&s.voices) |*v| if (v.on and v.gate) {
                if (mode == 2) {
                    v.target = @as(f32, @floatFromInt(e.key)) - @as(f32, @floatFromInt(zones[v.zone].root));
                    if (!glide) v.pitch = v.target;
                    v.key = e.key;
                    v.note_id = e.note_id;
                    s.last_pitch = @floatFromInt(e.key);
                    return;
                }
                v.gate = false;
                v.amp.off();
                v.flt.off();
            };
        }
        var idx: [8]u16 = undefined;
        const n = pickZones(zones, core.project.no_pad, e.key, vel7, @intFromFloat(p[F.sampler.rr]), &s.rr, noteSeed(s.dev, e, x), &idx);
        const limit: usize = if (mode != 0) 1 else @intFromFloat(std.math.clamp(@round(p[F.sampler.voices]), 1, max_voices));
        for (idx[0..n]) |zi| {
            const z = &zones[zi];
            const v = freeVoice(&s.voices, if (mode != 0) @max(limit, n) else limit, s.clock);
            s.clock += 1;
            const rel: f32 = @as(f32, @floatFromInt(e.key)) - @as(f32, @floatFromInt(z.root));
            const from: f32 = if (glide) (if (s.last_pitch) |lp| lp - @as(f32, @floatFromInt(z.root)) else rel) else rel;
            v.* = .{ .on = true, .zone = zi, .key = e.key, .note_id = e.note_id, .vel = e.value, .pos = @floatFromInt(z.start), .pitch = from, .target = rel, .penv = 1, .gate = true, .age = s.clock };
            v.amp.on();
            v.flt.on();
        }
        s.last_pitch = @floatFromInt(e.key);
    }

    fn noteOff(s: *Sampler, p: *const [F.max_params]f32, zones: []const Zone, e: Ev) void {
        var k: usize = 0;
        while (k < s.n_held) : (k += 1) if (s.held[k] == e.key) {
            std.mem.copyForwards(u8, s.held[k .. s.n_held - 1], s.held[k + 1 .. s.n_held]);
            s.n_held -= 1;
            break;
        };
        const mode: u8 = @intFromFloat(p[F.sampler.mode]);
        // legato / mono: fall back to the previous held key
        if (mode != 0 and s.n_held > 0) {
            const back = s.held[s.n_held - 1];
            for (&s.voices) |*v| if (v.on and v.gate and v.key == e.key) {
                v.target = @as(f32, @floatFromInt(back)) - @as(f32, @floatFromInt(zones[v.zone].root));
                if (p[F.sampler.glide] <= 0) v.pitch = v.target;
                v.key = back;
                s.last_pitch = @floatFromInt(back);
            };
            return;
        }
        if (s.sustain) {
            s.sus_keys[e.key & 127] = true;
            return;
        }
        for (&s.voices) |*v| if (v.on and v.gate and sameNote(v.note_id, v.key, e)) {
            v.gate = false;
            v.amp.off();
            v.flt.off();
        };
    }

    /// Render one chunk (adds into out). `x0` = song sample of out[0].
    pub fn process(s: *Sampler, p: *const [F.max_params]f32, zones: []const Zone, evs: []const Ev, x0: i64, out_l: []f32, out_r: []f32) void {
        const n = out_l.len;
        var ei: usize = 0;
        var i: usize = 0;
        while (i < n) {
            // events at i
            while (ei < evs.len and evs[ei].offset <= i) : (ei += 1) s.event(p, zones, evs[ei], x0 + @as(i64, @intCast(i)));
            // run to the next event or the next coefficient grid point
            const xg = x0 + @as(i64, @intCast(i));
            const to_grid: usize = @intCast(sub - @mod(xg, sub));
            var m = @min(n - i, to_grid);
            if (ei < evs.len) m = @min(m, evs[ei].offset - i);
            if (m == 0) m = 1;
            s.run(p, zones, xg, out_l[i..][0..m], out_r[i..][0..m]);
            i += m;
        }
        while (ei < evs.len) : (ei += 1) s.event(p, zones, evs[ei], x0 + @as(i64, @intCast(n)));
    }

    fn event(s: *Sampler, p: *const [F.max_params]f32, zones: []const Zone, e: Ev, x: i64) void {
        switch (e.kind) {
            .on => if (e.value > 0) s.noteOn(p, zones, e, x) else s.noteOff(p, zones, e),
            .off => s.noteOff(p, zones, e),
            .expr => applyExpr(&s.voices, e),
            .bend, .pressure => {}, // the station's (D194)
            .cc => if (e.cc == 64) {
                const was = s.sustain;
                s.sustain = e.value >= 0.5;
                if (was and !s.sustain) for (&s.voices) |*v| if (v.on and v.gate and s.sus_keys[v.key & 127]) {
                    v.gate = false;
                    v.amp.off();
                    v.flt.off();
                };
                if (!s.sustain) s.sus_keys = @splat(false);
            } else if (e.cc == 123) for (&s.voices) |*v| {
                v.gate = false;
                v.amp.off();
                v.flt.off();
            },
        }
    }

    /// Up to the next grid point, with the cell's coefficients (`x` = song sample of ol[0]).
    fn run(s: *Sampler, p: *const [F.max_params]f32, zones: []const Zone, x: i64, ol: []f32, or_: []f32) void {
        const fs = s.fs;
        const live = p[F.sampler.live] >= 0.5;
        const ac0 = if (live) Adsr.coefLive(p[F.sampler.amp_a], p[F.sampler.amp_d], p[F.sampler.amp_s], p[F.sampler.amp_r], .{ p[F.sampler.a_slope], p[F.sampler.d_slope], p[F.sampler.r_slope] }, fs) else Adsr.coef(p[F.sampler.amp_a], p[F.sampler.amp_d], p[F.sampler.amp_s], p[F.sampler.amp_r], fs);
        const fc = Adsr.coef(p[F.sampler.flt_a], p[F.sampler.flt_d], p[F.sampler.flt_s], p[F.sampler.flt_r], fs);
        const ftype: u8 = @intFromFloat(p[F.sampler.filter]);
        const vol = dbLin(p[F.sampler.volume]);
        const grid = @mod(x, sub) == 0;
        const glide_k: f32 = if (p[F.sampler.glide] > 0) 1 - @exp(-@as(f32, sub) / (p[F.sampler.glide] * 0.001 * fs)) else 1;
        const pd = @exp(-6.9 * @as(f32, sub) / @max(1, p[F.sampler.penv_decay] * 0.001 * fs));
        const tr = p[F.sampler.transpose] + p[F.sampler.fine] / 100;
        for (&s.voices) |*v| {
            if (!v.on) continue;
            if (v.zone >= zones.len) {
                v.on = false;
                continue;
            }
            const z = &zones[v.zone];
            // Live: the zone's own envelope (a rack of Simplers that differ), times scaled by
            // Time < Key
            var ac = ac0;
            if (live) {
                const e: core.project.ZoneEnv = if (z.env.on) z.env else .{ .a_ms = p[F.sampler.amp_a], .d_ms = p[F.sampler.amp_d], .sus = p[F.sampler.amp_s], .r_ms = p[F.sampler.amp_r], .a_slope = p[F.sampler.a_slope], .d_slope = p[F.sampler.d_slope], .r_slope = p[F.sampler.r_slope], .time_key = p[F.sampler.time_key] };
                if (z.env.on or e.time_key != 0) {
                    const tf = liveTimeKey(v.key, e.time_key);
                    ac = Adsr.coefLive(e.a_ms * tf, e.d_ms * tf, e.sus, e.r_ms * tf, .{ e.a_slope, e.d_slope, e.r_slope }, fs);
                }
            }
            if (grid or v.fresh) {
                if (!v.fresh) {
                    v.pitch += (v.target - v.pitch) * glide_k;
                    v.penv *= pd;
                }
                v.fresh = false;
                const st = v.pitch + tr + z.tune / 100 + v.bend + p[F.sampler.penv] * v.penv;
                v.step = @as(f64, semis(st)) * z.rate / fs;
                // filter: cutoff from base, key tracking, velocity, envelope (cell start), slide
                if (ftype != 0) {
                    const kt = p[F.sampler.keytrack] * (@as(f32, @floatFromInt(v.key)) - 60) / 12;
                    const vo = if (live) liveVelOct(v.vel, p[F.sampler.vel_flt]) else p[F.sampler.vel_flt] * v.vel;
                    const oct = kt + vo + p[F.sampler.fenv] * v.flt.v + p[F.sampler.slide_flt] * (v.slide - 0.5) * 2;
                    v.filt.set(ftype, p[F.sampler.cutoff] * std.math.exp2(oct), p[F.sampler.reso], fs, live);
                }
            }
            const step = v.step;
            const velg = if (live) liveVelGain(v.vel, p[F.sampler.vel_amp]) * liveKeyGain(v.key) else 1 - p[F.sampler.vel_amp] + p[F.sampler.vel_amp] * v.vel;
            const pg = 1 + p[F.sampler.press_amp] * (v.press - 0.5);
            const pan = panGains(p[F.sampler.pan] + v.pan);
            const g = vol * z.gain * velg * pg;
            const end: f64 = @floatFromInt(if (z.end == 0) z.frames() else @min(z.end, z.frames()));
            for (ol, or_) |*l, *r| {
                const a = v.amp.next(&ac);
                _ = v.flt.next(&fc);
                if (v.amp.stage == .idle) {
                    v.on = false;
                    break;
                }
                var sl = z.read(0, v.pos);
                var sr = z.read(1, v.pos);
                if (ftype != 0) {
                    sl = v.filt.run(ftype, 0, sl);
                    sr = v.filt.run(ftype, 1, sr);
                }
                l.* += sl * a * g * pan[0];
                r.* += sr * a * g * pan[1];
                v.pos += step;
                if (z.loop and v.pos >= @as(f64, @floatFromInt(z.le))) {
                    v.pos -= @floatFromInt(z.le - z.ls);
                } else if (v.pos >= end) {
                    v.on = false;
                    break;
                }
            }
        }
    }
};

/// D100 live-devices: Live Simpler's velocity → volume (`amt` = Vol < Vel, 0..1): straight in dB
/// over velocity, 0 dB at velocity 70, 50.8 dB per unit of `amt` across the range. Measured on
/// Live 12.2.7 renders of the Grand Piano rack at Vol < Vel 0.8 (13 notes, residual ≤ 0.02 dB,
/// §3e); proportional in `amt` is assumed (only 0 and 0.8 were measured).
/// D100 render parity: Live Simpler's level falls linearly (in amplitude) with the played key,
/// whatever the sample, root or settings: 1 at key 58.24, −0.5776 % per semitone (+1.57 dB at
/// key 24, −2.94 dB at 108). Measured on Live 12.2.7 (R5lab S01: a 250 Hz sine at keys
/// 24–108, residual 0.003 dB; the Grand Piano rack's key slope in §3e is the same law).
pub fn liveKeyGain(key: u8) f32 {
    return 1 - live_key_slope * (@as(f32, @floatFromInt(key)) - live_key_ref);
}
pub const live_key_slope: f32 = 0.005776;
pub const live_key_ref: f32 = 58.24;

pub fn liveVelGain(vel: f32, amt: f32) f32 {
    return std.math.pow(f32, 10, amt * live_vel_db * (vel - live_vel_zero) / 20);
}
pub const live_vel_db: f32 = 50.8;
pub const live_vel_zero: f32 = 70.0 / 127.0;
/// Live Simpler's velocity → filter cutoff, in octaves (`amt` = Freq < Vel, 0..1).
pub fn liveVelOct(vel: f32, amt: f32) f32 {
    return amt * vel;
}

// ------------------------------------------------------------------ drum rack

/// One pad as the engine compiled it.
pub const Pad = struct {
    index: u8,
    note: u8,
    choke: u8 = 0,
    mute: bool = false,
    solo: bool = false,
    p: [F.max_pad_params]f32 = F.padDefaults(),
};

const PadState = struct {
    svf: [max_voices][2]Svf = @splat(@splat(.{})),
};

pub const Drums = struct {
    fs: f32,
    voices: [max_voices]SVoice = @splat(.{}),
    filt: [max_voices][2]Svf = @splat(@splat(.{})),
    rr: [max_pads]u32 = @splat(0),
    clock: u64 = 0,
    /// Last trigger per pad (song sample), for the UI's pad lights.
    hit: [max_pads]i64 = @splat(std.math.minInt(i64)),
    /// Multi-out (plugin builds only, src/fxplug; the engine leaves it null): extra stereo outputs
    /// for the whole block given to `process`. A pad whose `out_of` is n ≥ 1 (and n ≤ outs.len)
    /// plays on outs[n − 1] instead of the main output; sends are unaffected.
    outs: ?[]const [2][]f32 = null,
    out_of: [max_pads]u8 = @splat(0),
    outs_off: usize = 0,

    pub fn init(fs: f64) Drums {
        return .{ .fs = @floatCast(fs) };
    }
    pub fn reset(d: *Drums) void {
        d.* = .{ .fs = d.fs, .outs = d.outs, .out_of = d.out_of };
    }

    fn trigger(d: *Drums, p: *const [F.max_params]f32, pads: []const Pad, zones: []const Zone, e: Ev, x: i64) void {
        var any_solo = false;
        for (pads) |pd| any_solo = any_solo or pd.solo;
        const vel7: u8 = @intFromFloat(std.math.clamp(@round(e.value * 127), 1, 127));
        const shift: i32 = @intFromFloat(@round(p[F.drums.transpose]));
        for (pads) |*pd| {
            if (@as(i32, pd.note) + shift != e.key) continue;
            if (pd.mute or (any_solo and !pd.solo)) continue;
            // choke: every voice of the same group (this pad included) fades out
            if (pd.choke != 0) for (&d.voices) |*v| if (v.on and v.choke == pd.choke) {
                v.choked = true;
                v.amp.off();
            };
            d.hit[pd.index % max_pads] = x;
            var idx: [8]u16 = undefined;
            const n = pickZones(zones, pd.index, 60, vel7, 1, &d.rr[pd.index % max_pads], 0, &idx);
            for (idx[0..n]) |zi| {
                const z = &zones[zi];
                const v = freeVoice(&d.voices, max_voices, d.clock);
                d.clock += 1;
                const rev = pd.p[F.pad.reverse] >= 0.5;
                const end = padEnd(z, pd);
                const span: f64 = @floatFromInt(zoneEnd(z) - z.start);
                const st: f64 = @min(@as(f64, @floatFromInt(z.start)) + span * pd.p[F.pad.start], @as(f64, @floatFromInt(end)) - 1);
                const vi = (@intFromPtr(v) - @intFromPtr(&d.voices[0])) / @sizeOf(SVoice);
                d.filt[vi] = @splat(.{});
                v.* = .{ .on = true, .zone = zi, .key = e.key, .note_id = e.note_id, .vel = e.value, .pos = if (rev) @as(f64, @floatFromInt(end)) - 1 - (st - @as(f64, @floatFromInt(z.start))) else st, .rev = rev, .gate = true, .age = d.clock, .pad = pd.index, .choke = pd.choke };
                v.amp.on();
            }
        }
    }

    /// Render one chunk: the pads' mix into out, their sends into `send[0]` (A) and `send[1]` (B).
    pub fn process(d: *Drums, p: *const [F.max_params]f32, pads: []const Pad, zones: []const Zone, evs: []const Ev, x0: i64, out_l: []f32, out_r: []f32, send: ?*const [2][2][]f32) void {
        const n = out_l.len;
        var ei: usize = 0;
        var i: usize = 0;
        while (i < n) {
            while (ei < evs.len and evs[ei].offset <= i) : (ei += 1) d.event(p, pads, zones, evs[ei], x0 + @as(i64, @intCast(i)));
            const xg = x0 + @as(i64, @intCast(i));
            const to_grid: usize = @intCast(sub - @mod(xg, sub));
            var m = @min(n - i, to_grid);
            if (ei < evs.len) m = @min(m, evs[ei].offset - i);
            if (m == 0) m = 1;
            const sv: ?[2][2][]f32 = if (send) |sd| .{ .{ sd[0][0][i..][0..m], sd[0][1][i..][0..m] }, .{ sd[1][0][i..][0..m], sd[1][1][i..][0..m] } } else null;
            d.outs_off = i;
            d.run(p, pads, zones, out_l[i..][0..m], out_r[i..][0..m], sv);
            i += m;
        }
        while (ei < evs.len) : (ei += 1) d.event(p, pads, zones, evs[ei], x0 + @as(i64, @intCast(n)));
    }

    fn event(d: *Drums, p: *const [F.max_params]f32, pads: []const Pad, zones: []const Zone, e: Ev, x: i64) void {
        switch (e.kind) {
            .on => if (e.value > 0) d.trigger(p, pads, zones, e, x) else d.release(pads, e),
            .off => d.release(pads, e),
            .expr => applyExpr(&d.voices, e),
            .bend, .pressure => {},
            .cc => if (e.cc == 123) for (&d.voices) |*v| if (v.on) {
                v.gate = false;
                v.amp.off();
            },
        }
    }

    /// Note-off: gate-mode pads release (one-shot pads ignore it; a choke or the decay ends them).
    fn release(d: *Drums, pads: []const Pad, e: Ev) void {
        for (&d.voices) |*v| {
            if (!v.on or !v.gate or !sameNote(v.note_id, v.key, e)) continue;
            const pd = padOf(pads, v.pad) orelse continue;
            if (pd.p[F.pad.mode] < 0.5) continue;
            v.gate = false;
            v.amp.off();
        }
    }

    fn zoneEnd(z: *const Zone) usize {
        return if (z.end == 0) z.frames() else @min(z.end, z.frames());
    }
    /// The pad's End param cuts the zone (always at least one frame after its start).
    fn padEnd(z: *const Zone, pd: *const Pad) usize {
        const e = zoneEnd(z);
        const span: f64 = @floatFromInt(e - @min(z.start, e));
        const cut: usize = z.start + @as(usize, @intFromFloat(@round(span * std.math.clamp(pd.p[F.pad.end], 0, 1))));
        return @min(e, @max(cut, z.start + 1));
    }

    fn padOf(pads: []const Pad, index: u8) ?*const Pad {
        for (pads) |*pd| if (pd.index == index) return pd;
        return null;
    }

    fn run(d: *Drums, p: *const [F.max_params]f32, pads: []const Pad, zones: []const Zone, ol: []f32, or_: []f32, send: ?[2][2][]f32) void {
        const fs = d.fs;
        const vol = dbLin(p[F.drums.volume]);
        for (&d.voices, 0..) |*v, vi| {
            if (!v.on) continue;
            if (v.zone >= zones.len) {
                v.on = false;
                continue;
            }
            const pd = padOf(pads, v.pad) orelse {
                v.on = false;
                continue;
            };
            const pp = &pd.p;
            const z = &zones[v.zone];
            // decay at its maximum holds the sample (sustain 1); a gate pad holds while the key is down
            const hold = pp[F.pad.decay] >= F.pad_specs[F.pad.decay].max or pp[F.pad.mode] >= 0.5;
            const ac = Adsr.coef(pp[F.pad.attack], pp[F.pad.decay], if (hold) 1 else 0, pp[F.pad.release], fs);
            const step: f64 = @as(f64, semis(pp[F.pad.tune] + pp[F.pad.fine] / 100 + v.bend + z.tune / 100)) * z.rate / fs;
            const ftype: u8 = @intFromFloat(pp[F.pad.filter]);
            const mode: Svf.Mode = switch (ftype) {
                2 => .hp,
                3 => .bp,
                else => .lp,
            };
            const sc = Svf.coef(pp[F.pad.cutoff], pp[F.pad.reso], fs);
            const drive = pp[F.pad.drive];
            const dg = 1 + drive * 24;
            const dnorm = 1 / softClip(dg * 0.5) * 0.5;
            const bits = pp[F.pad.crush];
            const q = std.math.exp2(bits - 1);
            const velg = (1 - pp[F.pad.vel_amp] + pp[F.pad.vel_amp] * v.vel) * (1 - p[F.drums.vel_amp] + p[F.drums.vel_amp] * v.vel);
            const g = vol * dbLin(pp[F.pad.gain]) * z.gain * velg;
            const pan = panGains(pp[F.pad.pan] + v.pan);
            const end: f64 = @floatFromInt(padEnd(z, pd));
            const lo: f64 = @floatFromInt(z.start);
            // multi-out: this pad's own output (plugin builds), else the main output
            var dl = ol;
            var dr = or_;
            if (d.outs) |os| {
                const o = d.out_of[v.pad % max_pads];
                if (o >= 1 and o <= os.len) {
                    dl = os[o - 1][0][d.outs_off..][0..ol.len];
                    dr = os[o - 1][1][d.outs_off..][0..ol.len];
                }
            }
            for (dl, dr, 0..) |*l, *r, k| {
                const a = v.amp.next(&ac);
                if (v.amp.stage == .idle) {
                    v.on = false;
                    break;
                }
                var sl = z.at(0, v.pos);
                var sr = z.at(1, v.pos);
                if (ftype != 0) {
                    sl = d.filt[vi][0].tick(&sc, mode, sl);
                    sr = d.filt[vi][1].tick(&sc, mode, sr);
                }
                if (drive > 0) {
                    sl = softClip(sl * dg) * dnorm * 2;
                    sr = softClip(sr * dg) * dnorm * 2;
                }
                if (bits < 16) {
                    sl = @round(sl * q) / q;
                    sr = @round(sr * q) / q;
                }
                const yl = sl * a * g * pan[0];
                const yr = sr * a * g * pan[1];
                l.* += yl;
                r.* += yr;
                if (send) |sd| {
                    sd[0][0][k] += yl * pp[F.pad.send_a];
                    sd[0][1][k] += yr * pp[F.pad.send_a];
                    sd[1][0][k] += yl * pp[F.pad.send_b];
                    sd[1][1][k] += yr * pp[F.pad.send_b];
                }
                if (v.rev) {
                    v.pos -= step;
                    if (v.pos < lo) {
                        v.on = false;
                        break;
                    }
                } else {
                    v.pos += step;
                    if (v.pos >= end) {
                        v.on = false;
                        break;
                    }
                }
            }
        }
    }
};

// ------------------------------------------------------------------ specimen synth

pub const n_harm = 16;
pub const n_unison = 7;

pub const Genome = core.genome.Genome;
pub const genomeOf = core.genome.genomeOf;

const SynVoice = struct {
    on: bool = false,
    gate: bool = false,
    key: u8 = 0,
    note_id: i32 = -1,
    vel: f32 = 0,
    pitch: f32 = 0,
    target: f32 = 0,
    ph: [n_unison]f64 = @splat(0),
    mph: [n_unison]f64 = @splat(0),
    amp: Adsr = .{},
    svf: [2]Svf = @splat(.{}),
    /// samples since note-on (growth clock)
    t: u64 = 0,
    noise: u64 = 1,
    nlp: f32 = 0,
    bend: f32 = 0,
    press: f32 = 0,
    slide: f32 = 0.5,
    pan: f32 = 0,
    age: u64 = 0,
    // per grid cell (see SVoice.fresh)
    fresh: bool = true,
    amps: [n_harm]f32 = @splat(0),
    f0: f32 = 0,
    index: f32 = 0,
    sc: Svf.Coef = undefined,
    gr: f32 = 0,
    // ---- D142: a voice with a sound of its own (a branch, Atonality or a star reaching it)
    /// Branch the note grew on (null = the seed).
    branch: ?u8 = null,
    /// The voice's own genome and envelope this cell (valid when `own`).
    own: bool = false,
    g: Genome = undefined,
    ac: Adsr.Coef = undefined,
    /// Atonality: the note's detune (cents) and its swoop (semitones, decaying to 0).
    det: f32 = 0,
    swoop: f32 = 0,
    /// Layered branches share the note's level.
    gain: f32 = 1,
    /// D164 routes: the note's own seeded dice (0..1).
    dice: f32 = 0,
};

/// Live values the orbs read (the engine copies them into the device box after each chunk).
pub const Readout = struct { level: f32 = 0, centroid: f32 = 0, lfo: f32 = 0, growth: f32 = 0 };

pub const Specimen = struct {
    fs: f32,
    /// Per-device seed (the engine sets the device id): two Specimens with the same params and
    /// notes still get their own noise and unison phases.
    dev: u64 = 0,
    voices: [16]SynVoice = @splat(.{}),
    clock: u64 = 0,
    last_pitch: ?f32 = null,
    readout: Readout = .{},
    // centroid estimator accumulators (per chunk)
    e0: f64 = 0,
    e1: f64 = 0,
    prev: f32 = 0,
    /// Per grid cell: the genome and LFO-derived values (see SVoice.fresh).
    cell: ?Cell = null,
    /// D142: the branch directions of `dirs_seed` (Seed A), cached.
    dirs: core.genome.Dirs = undefined,
    dirs_seed: ?u32 = null,
    /// D164 routes: the mod wheel (CC 1), 0..1.
    mod: f32 = 0,

    const Cell = struct {
        g: Genome,
        wave: f32,
        fm_amt: f32,
        cut_oct: f32,
        vib: f32,
        ac: Adsr.Coef,
        // D142
        aton: f32 = 0,
        stars: bool = false,
        grow_all: f32 = 0,
        locks: u32 = 0,
        /// D164: any route set (else routing is skipped: old Specimens render as before)
        routes: bool = false,
    };

    pub fn init(fs: f64) Specimen {
        return .{ .fs = @floatCast(fs) };
    }
    pub fn reset(s: *Specimen) void {
        s.* = .{ .fs = s.fs, .dev = s.dev };
    }
    /// D142: the branch directions of Seed A (worked out once per seed).
    fn dirsFor(s: *Specimen, p: *const [F.max_params]f32) *const core.genome.Dirs {
        const sa: u32 = @intFromFloat(@round(p[F.specimen.seed_a]));
        if (s.dirs_seed != sa) {
            s.dirs = core.genome.branchDirs(sa);
            s.dirs_seed = sa;
        }
        return &s.dirs;
    }

    /// The LFO at song sample x: −1..1, sine to triangle by the genome's lfo shape.
    pub fn lfoAt(p: *const [F.max_params]f32, shape: f32, x: i64, fs: f32) f32 {
        const ph = @mod(@as(f64, @floatFromInt(x)) * p[F.specimen.lfo_rate] / fs, 1.0);
        const sn: f32 = @floatCast(@sin(ph * std.math.tau));
        const tri: f32 = @floatCast(1 - 4 * @abs(ph - 0.5));
        return sn + (tri - sn) * shape;
    }

    fn noteOn(s: *Specimen, p: *const [F.max_params]f32, e: Ev, x: i64) void {
        // D142: the note grows on one branch (or four, layered), picked by key or velocity
        const mode: core.genome.BranchMode = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[F.specimen.branch_mode]), 0, 4))));
        var bs: [4]u8 = undefined;
        const nb = core.genome.pickBranches(mode, e.key, e.value, &bs);
        if (nb == 0) return s.startVoice(p, e, x, null, 0, 1);
        const gain: f32 = if (nb > 1) 0.5 else 1;
        for (bs[0..nb], 0..) |b, j| s.startVoice(p, e, x, b, j, gain);
    }

    fn startVoice(s: *Specimen, p: *const [F.max_params]f32, e: Ev, x: i64, branch: ?u8, layer: usize, gain: f32) void {
        const limit: usize = @intFromFloat(std.math.clamp(@round(p[F.specimen.voices]), 1, 16));
        var active: usize = 0;
        for (&s.voices) |*v| active += @intFromBool(v.on);
        var slot: ?*SynVoice = null;
        if (active < limit) {
            for (&s.voices) |*v| if (!v.on) {
                slot = v;
                break;
            };
        }
        if (slot == null) for (&s.voices) |*v| if (v.on and (slot == null or (!v.gate and slot.?.gate) or (v.gate == slot.?.gate and v.age < slot.?.age))) {
            slot = v;
        };
        const v = slot.?;
        s.clock += 1;
        const k: f32 = @floatFromInt(e.key);
        const from = if (p[F.specimen.glide] > 0) (s.last_pitch orelse k) else k;
        const h = if (layer == 0) noteSeed(s.dev, e, x) else hash(noteSeed(s.dev, e, x) +% layer);
        v.* = .{ .on = true, .gate = true, .key = e.key, .note_id = e.note_id, .vel = e.value, .pitch = from, .target = k, .age = s.clock, .noise = h | 1, .branch = branch, .gain = gain, .dice = unit(hash(h ^ 0xD1CE)) };
        // Atonality: each note's own detune and swoop, seeded like everything else (D125)
        const aton = std.math.clamp(p[F.specimen.atonality], 0, 1);
        if (aton > 0) {
            v.det = core.genome.detuneCents(aton, unit(hash(h ^ 0xDE7)));
            v.swoop = core.genome.swoopSemis(aton, unit(hash(h ^ 0x5300)));
        }
        // unison voices start at spread phases (deterministic)
        for (&v.ph, &v.mph, 0..) |*a, *b, i| {
            a.* = unit(hash(h +% i));
            b.* = 0;
        }
        v.amp.on();
        s.last_pitch = k;
    }

    fn noteOff(s: *Specimen, e: Ev) void {
        for (&s.voices) |*v| if (v.on and v.gate and sameNote(v.note_id, v.key, e)) {
            v.gate = false;
            v.amp.off();
        };
    }

    pub fn process(s: *Specimen, p: *const [F.max_params]f32, evs: []const Ev, x0: i64, out_l: []f32, out_r: []f32) void {
        const n = out_l.len;
        s.e0 = 0;
        s.e1 = 0;
        var ei: usize = 0;
        var i: usize = 0;
        var growth: f32 = 0;
        while (i < n) {
            while (ei < evs.len and evs[ei].offset <= i) : (ei += 1) s.event(p, evs[ei], x0 + @as(i64, @intCast(i)));
            const xg = x0 + @as(i64, @intCast(i));
            const to_grid: usize = @intCast(sub - @mod(xg, sub));
            var m = @min(n - i, to_grid);
            if (ei < evs.len) m = @min(m, evs[ei].offset - i);
            if (m == 0) m = 1;
            growth = s.run(p, xg, out_l[i..][0..m], out_r[i..][0..m]);
            i += m;
        }
        while (ei < evs.len) : (ei += 1) s.event(p, evs[ei], x0 + @as(i64, @intCast(n)));
        // readouts: RMS level, derivative centroid estimate, LFO, growth of the newest voice
        var sq: f64 = 0;
        for (out_l, out_r) |l, r| sq += 0.5 * (l * l + r * r);
        const rms: f32 = @floatCast(@sqrt(sq / @as(f64, @floatFromInt(@max(1, n)))));
        const cen: f32 = if (s.e0 > 1e-12) @floatCast(@as(f64, s.fs) / std.math.tau * @sqrt(s.e1 / s.e0)) else 0;
        const ga = Genome.fromSeed(@intFromFloat(@round(p[F.specimen.seed_a])));
        s.readout = .{ .level = rms, .centroid = std.math.clamp(cen, 0, s.fs / 2), .lfo = lfoAt(p, ga.lfo_shape, x0 + @as(i64, @intCast(n)), s.fs), .growth = growth };
    }

    fn event(s: *Specimen, p: *const [F.max_params]f32, e: Ev, x: i64) void {
        switch (e.kind) {
            .on => if (e.value > 0) s.noteOn(p, e, x) else s.noteOff(e),
            .off => s.noteOff(e),
            .expr => for (&s.voices) |*v| if (v.on and v.gate and sameNote(v.note_id, v.key, e)) switch (e.expr) {
                .tuning => v.bend = e.value,
                .pressure => v.press = e.value,
                .brightness => v.slide = e.value,
                .pan => v.pan = e.value * 2 - 1,
                .other => {},
            },
            .bend, .pressure => {},
            .cc => if (e.cc == 123) {
                for (&s.voices) |*v| {
                    v.gate = false;
                    v.amp.off();
                }
            } else if (e.cc == 1) {
                s.mod = std.math.clamp(e.value, 0, 1);
            },
        }
    }

    /// m ≤ `sub` samples starting at song sample x; returns the newest voice's growth.
    fn run(s: *Specimen, p: *const [F.max_params]f32, x: i64, ol: []f32, or_: []f32) f32 {
        const fs = s.fs;
        const grid = @mod(x, sub) == 0;
        if (grid or s.cell == null) {
            // the cell's values come from the cell's first sample (song time), whatever the split
            const xc = x - @mod(x, sub);
            const g0 = genomeOf(p, 0);
            const lfo_v = lfoAt(p, g0.lfo_shape, xc, fs) * p[F.specimen.lfo_depth];
            const tgt: u8 = @intFromFloat(p[F.specimen.lfo_target]);
            const gg = if (tgt == 4) genomeOf(p, lfo_v * 0.5) else g0;
            // D142: the guardrail on the FM ratio (lattice ratios are left exactly as they are)
            var gr = gg;
            const aton = std.math.clamp(p[F.specimen.atonality], 0, 1);
            gr.fm_ratio = core.genome.ratioAt(gg.fm_ratio, aton);
            s.cell = .{
                .aton = aton,
                .stars = core.genome.anyStar(p),
                .grow_all = std.math.clamp(p[F.specimen.branch_grow], 0, 1),
                .locks = core.genome.locksOf(p),
                .routes = core.genome.anyRoute(p),
                .g = gr,
                .wave = std.math.clamp(p[F.specimen.wave] + (if (tgt == 0) lfo_v * 0.5 else 0), 0, 1),
                .fm_amt = std.math.clamp(p[F.specimen.fm] + (if (tgt == 1) lfo_v * 0.5 else 0), 0, 1) * 2,
                .cut_oct = if (tgt == 2) lfo_v * 3 else 0,
                .vib = if (tgt == 3) lfo_v * 1 else 0,
                .ac = Adsr.coef(p[F.specimen.amp_a] * gg.att_mul, p[F.specimen.amp_d] * gg.dec_mul, p[F.specimen.amp_s], p[F.specimen.amp_r], fs),
            };
        }
        const cell = &s.cell.?;
        const gc = &cell.g;
        const wave = cell.wave;
        const fm_amt = cell.fm_amt;
        const cut_oct = cell.cut_oct;
        const vib = cell.vib;
        const vol = dbLin(p[F.specimen.volume]);
        const grow = p[F.specimen.grow];
        const glide_k: f32 = if (p[F.specimen.glide] > 0) 1 - @exp(-@as(f32, sub) / (p[F.specimen.glide] * 0.001 * fs)) else 1;
        const uni: usize = @intFromFloat(std.math.clamp(@round(p[F.specimen.unison]), 1, n_unison));
        const det = p[F.specimen.detune] / 100;
        const width = p[F.specimen.width];
        const t_song = @as(f64, @floatFromInt(x - @mod(x, sub))) / fs;
        var newest: ?*SynVoice = null;
        for (&s.voices) |*v| {
            if (!v.on) continue;
            if (newest == null or v.age > newest.?.age) newest = v;
            if (grid or v.fresh) {
                if (!v.fresh) v.pitch += (v.target - v.pitch) * glide_k;
                v.fresh = false;
                // D142: the branch the note grew on, and the stars whose range ring reaches it
                var sm: core.genome.StarMod = .{};
                var bdist: f32 = 0;
                var at: [2]f32 = .{ 0, 0 };
                if (v.branch) |b| {
                    bdist = core.genome.branchDist(cell.grow_all, b);
                    at = core.genome.branchPos(b, bdist);
                }
                if (cell.stars) sm = core.genome.starMod(p, at, t_song);
                v.own = false;
                if (v.branch) |b| {
                    const off = core.genome.branchOffset(s.dirsFor(p), b, bdist + sm.grow, cell.locks);
                    v.g = gc.*;
                    core.genome.applyOffset(&v.g, &off);
                    v.g.fm_ratio = core.genome.ratioAt(v.g.fm_ratio, cell.aton);
                    v.ac = Adsr.coef(p[F.specimen.amp_a] * v.g.att_mul, p[F.specimen.amp_d] * v.g.dec_mul, p[F.specimen.amp_s], p[F.specimen.amp_r], fs);
                    v.own = true;
                }
                // D164 routes: this note's sources move its genes (on top of its branch)
                if (cell.routes) {
                    const ro = core.genome.routeOffset(p, .{ .vel = v.vel, .key = @as(f32, @floatFromInt(v.key)) / 127, .press = v.press, .mod = s.mod, .dice = v.dice, .branch = bdist, .t = t_song }, cell.locks);
                    if (!v.own) v.g = gc.*;
                    core.genome.applyOffset(&v.g, &ro);
                    v.g.fm_ratio = core.genome.ratioAt(v.g.fm_ratio, cell.aton);
                    v.ac = Adsr.coef(p[F.specimen.amp_a] * v.g.att_mul, p[F.specimen.amp_d] * v.g.dec_mul, p[F.specimen.amp_s], p[F.specimen.amp_r], fs);
                    v.own = true;
                }
                const g = if (v.own) &v.g else gc;
                if (v.swoop != 0) {
                    const tau_s = @max(0.025, 0.35 * p[F.specimen.amp_d] * g.dec_mul * 0.001);
                    v.swoop *= @exp(-@as(f32, sub) / (tau_s * fs));
                    if (@abs(v.swoop) < 1e-4) v.swoop = 0;
                }
                const grow_v = if (v.branch == null and sm.grow != 0) std.math.clamp(grow + sm.grow, 0, 1) else grow;
                const tsec: f32 = @floatCast(@as(f64, @floatFromInt(v.t)) / fs);
                // growth 0 → 1 over the note's life; Grow = how much the sound starts small
                v.gr = 1 - @exp(-tsec * g.grow_rate * 2);
                const life = (1 - grow_v) + grow_v * v.gr;
                const nh = 1 + (n_harm - 1) * life;
                const drift = g.drift * @sin(tsec * 0.7 + @as(f32, @floatFromInt(v.key)));
                v.f0 = 440 * semis(v.pitch - 69 + p[F.specimen.transpose] + v.bend + vib + drift + v.det / 100 + v.swoop);
                // harmonic amplitudes for this cell (band-limited, grown, normalised)
                var norm: f32 = 0;
                for (&v.amps, 0..) |*a, k| {
                    const kf: f32 = @floatFromInt(k + 1);
                    const bl: f32 = if (kf * v.f0 * (1 + fm_amt * g.fm_index * 0.15) < fs * 0.45) 1 else 0;
                    const gw = std.math.clamp(nh - kf + 1, 0, 1);
                    a.* = (g.h0[k] + (g.h1[k] - g.h0[k]) * wave) * bl * gw;
                    norm += a.*;
                }
                if (norm > 0) for (&v.amps) |*a| {
                    a.* /= norm;
                };
                v.index = g.fm_index * fm_amt * (0.3 + 0.7 * life) * (0.6 + 0.4 * v.vel + 0.5 * v.press) * sm.fm;
                const fc = p[F.specimen.cutoff] * g.cut_mul * std.math.exp2(cut_oct + sm.cut_oct + (v.slide - 0.5) * 2 + v.vel);
                v.sc = Svf.coef(fc, std.math.clamp(p[F.specimen.reso] + g.res_add, 0, 0.98), fs);
            }
            const g = if (v.own) &v.g else gc;
            const ac = if (v.own) &v.ac else &cell.ac;
            const noise_amt = g.noise * p[F.specimen.noise] * 2;
            const ncol = 0.02 + 0.95 * g.noise_color;
            const gr = v.gr;
            const f0 = v.f0;
            const amps = &v.amps;
            const index = v.index;
            const sc = v.sc;
            const pan = panGains(v.pan);
            const velg = 0.4 + 0.6 * v.vel;
            for (ol, or_) |*l, *r| {
                const a = v.amp.next(ac);
                if (v.amp.stage == .idle) {
                    v.on = false;
                    break;
                }
                var yl: f32 = 0;
                var yr: f32 = 0;
                for (0..uni) |u| {
                    const spread: f32 = if (uni == 1) 0 else @as(f32, @floatFromInt(u)) / @as(f32, @floatFromInt(uni - 1)) * 2 - 1;
                    const f = f0 * semis(spread * det);
                    const inc: f64 = f / fs;
                    v.ph[u] += inc;
                    v.ph[u] -= @floor(v.ph[u]);
                    v.mph[u] += inc * g.fm_ratio;
                    v.mph[u] -= @floor(v.mph[u]);
                    const th: f32 = @floatCast(v.ph[u] * std.math.tau);
                    const pm = index * @as(f32, @floatCast(@sin(v.mph[u] * std.math.tau)));
                    const theta = th + pm;
                    // Σ a_k sin(kθ) with the Chebyshev recursion (one sin, one cos)
                    const c2 = 2 * @cos(theta);
                    var s1 = @sin(theta);
                    var s0: f32 = 0;
                    var y: f32 = amps[0] * s1;
                    for (amps[1..]) |ak| {
                        const s2 = c2 * s1 - s0;
                        s0 = s1;
                        s1 = s2;
                        y += ak * s2;
                    }
                    const pu = panGains(spread * width);
                    yl += y * pu[0];
                    yr += y * pu[1];
                }
                const inv = 1 / @as(f32, @floatFromInt(uni));
                // noise: xorshift white through a one-pole (colour), fades as the note grows
                v.noise ^= v.noise << 13;
                v.noise ^= v.noise >> 7;
                v.noise ^= v.noise << 17;
                const wn = unit(v.noise) * 2 - 1;
                v.nlp += (wn - v.nlp) * ncol;
                const nz = v.nlp * noise_amt * (1.2 - 0.7 * gr);
                var sl = yl * inv + nz;
                var sr = yr * inv + nz;
                sl = v.svf[0].tick(&sc, .lp, sl);
                sr = v.svf[1].tick(&sc, .lp, sr);
                const gg = a * vol * velg * v.gain;
                l.* += sl * gg * pan[0];
                r.* += sr * gg * pan[1];
                v.t += 1;
            }
        }
        // centroid estimator over this sub-block
        for (ol, or_) |l, r| {
            const mo = 0.5 * (l + r);
            const d = mo - s.prev;
            s.prev = mo;
            s.e0 += mo * mo;
            s.e1 += d * d;
        }
        if (newest) |v| {
            const tsec: f32 = @floatCast(@as(f64, @floatFromInt(v.t)) / fs);
            return 1 - @exp(-tsec * gc.grow_rate * 2);
        }
        return 0;
    }
};

// ------------------------------------------------------------------ tests

// ------------------------------------------------------------------ FM synth (D100 live-devices)

/// The FM synth as a native instrument: params (`core.fx.fm`) → `fm.Patch` per chunk; events at
/// their offsets.
pub const Fm = struct {
    s: fm.Synth,
    level: f32 = 0,

    pub fn init(fs: f64) Fm {
        return .{ .s = fm.Synth.init(fs) };
    }
    pub fn reset(z: *Fm) void {
        z.s = fm.Synth.init(z.s.fs);
    }
    pub fn patchOf(p: *const [F.max_params]f32) fm.Patch {
        const P = F.fm;
        var o: fm.Patch = .{
            .alg = @intFromFloat(std.math.clamp(@round(p[P.algorithm]), 0, 10)),
            .volume = dbLin(p[P.volume]),
            .pan = p[P.pan],
            .tone = p[P.tone],
            .spread = p[P.spread],
            .transpose = p[P.transpose],
            .time = p[P.time],
            .retrigger = p[P.retrigger] >= 0.5,
            .voices = @intFromFloat(std.math.clamp(@round(p[P.voices]), 1, fm.max_voices)),
        };
        const mask: u8 = @intFromFloat(std.math.clamp(@round(p[P.retrig_mask]), 0, 15));
        for (&o.ops, 0..) |*op, i| {
            const g = struct {
                fn f(pp: *const [F.max_params]f32, ii: usize, k: usize) f32 {
                    return pp[P.op(ii, k)];
                }
            }.f;
            op.* = .{
                .on = g(p, i, P.on) >= 0.5,
                .ratio = g(p, i, P.ratio),
                .fixed = g(p, i, P.fixed) >= 0.5,
                .fixed_hz = g(p, i, P.fixed_hz),
                .level = g(p, i, P.level),
                .initial = g(p, i, P.initial),
                .peak = g(p, i, P.peak),
                .sustain = g(p, i, P.sustain),
                .a_ms = g(p, i, P.attack),
                .d_ms = g(p, i, P.decay),
                .r_ms = g(p, i, P.release),
                .vel = g(p, i, P.vel),
                .fb = p[P.feedback + i],
                .retrig = (mask >> @intCast(i)) & 1 != 0,
            };
        }
        return o;
    }
    /// Render one chunk (adds into out).
    pub fn process(z: *Fm, p: *const [F.max_params]f32, evs: []const Ev, out_l: []f32, out_r: []f32) void {
        const patch = patchOf(p);
        const n = out_l.len;
        var i: usize = 0;
        var ei: usize = 0;
        while (i < n) {
            while (ei < evs.len and evs[ei].offset <= i) : (ei += 1) z.event(&patch, evs[ei]);
            var m = n - i;
            if (ei < evs.len) m = @min(m, @max(evs[ei].offset, i + 1) - i);
            z.s.process(&patch, out_l[i..][0..m], out_r[i..][0..m]);
            i += m;
        }
        while (ei < evs.len) : (ei += 1) z.event(&patch, evs[ei]);
        var acc: f64 = 0;
        for (out_l, out_r) |a, b| acc += 0.5 * (a * a + b * b);
        z.level = @floatCast(@sqrt(acc / @as(f64, @floatFromInt(@max(n, 1)))));
    }
    fn event(z: *Fm, patch: *const fm.Patch, e: Ev) void {
        switch (e.kind) {
            .on => if (e.value > 0) z.s.noteOn(patch, e.key, e.value, e.note_id) else z.s.noteOff(e.key, e.note_id),
            .off => z.s.noteOff(e.key, e.note_id),
            .cc => if (e.cc == 123) z.s.allOff(),
            .expr, .bend, .pressure => {},
        }
    }
};

test "fm instrument: params → patch, notes play and stop" {
    var p = F.defaults(.fm);
    p[F.fm.volume] = 0;
    var z = Fm.init(48000);
    var l: [2400]f32 = @splat(0);
    var r: [2400]f32 = @splat(0);
    const evs = [_]Ev{.{ .offset = 10, .kind = .on, .key = 60, .note_id = 1, .value = 1 }};
    z.process(&p, &evs, &l, &r);
    try testing.expect(z.level > 0.1);
    try testing.expectEqual(@as(f32, 0), l[5]);
}

const testing = std.testing;

fn sineSample(buf: []f32, hz: f32, fs: f32) void {
    for (buf, 0..) |*x, i| x.* = @sin(tau * hz * @as(f32, @floatFromInt(i)) / fs) * 0.5;
}

fn zeroCrossHz(x: []const f32, fs: f32) f32 {
    var n: usize = 0;
    var first: ?usize = null;
    var last: usize = 0;
    for (1..x.len) |i| if (x[i - 1] < 0 and x[i] >= 0) {
        if (first == null) first = i;
        last = i;
        n += 1;
    };
    if (n < 2) return 0;
    return @as(f32, @floatFromInt(n - 1)) * fs / @as(f32, @floatFromInt(last - first.?));
}

fn defaultsOf(k: F.Kind) [F.max_params]f32 {
    return F.defaults(k);
}

test "sampler: pitch follows the key from the root, release ends the voice, block size does not matter" {
    const fs: f32 = 48_000;
    var src: [48_000]f32 = undefined;
    sineSample(&src, 440, fs);
    const zones = [_]Zone{.{ .ch = .{ &src, &src }, .rate = fs, .root = 69 }};
    var p = defaultsOf(.sampler);
    p[F.sampler.amp_r] = 5;
    // render the same notes with two block sizes
    var outs: [2][24_064]f32 = undefined;
    for ([_]usize{ 64, 997 }, 0..) |bs, oi| {
        var s = Sampler.init(fs);
        var l: [24_064]f32 = @splat(0);
        var r: [24_064]f32 = @splat(0);
        var x: usize = 0;
        while (x < l.len) {
            const n = @min(bs, l.len - x);
            var evb: [2]Ev = undefined;
            var ne: usize = 0;
            if (x == 0) {
                evb[0] = .{ .offset = 0, .kind = .on, .key = 81, .value = 1 };
                ne = 1;
            }
            if (12_000 >= x and 12_000 < x + n) {
                evb[ne] = .{ .offset = @intCast(12_000 - x), .kind = .off, .key = 81 };
                ne += 1;
            }
            s.process(&p, &zones, evb[0..ne], @intCast(x), l[x..][0..n], r[x..][0..n]);
            x += n;
        }
        outs[oi] = l;
        try testing.expectApproxEqAbs(@as(f32, 880), zeroCrossHz(l[1000..11_000], fs), 3);
        var tail: f32 = 0;
        for (l[14_000..]) |y| tail = @max(tail, @abs(y));
        try testing.expect(tail == 0);
    }
    try testing.expectEqualSlices(f32, &outs[0], &outs[1]);
}

test "sampler: loop crossfade keeps a held note going; round robin cycles zones; velocity layers" {
    const fs: f32 = 48_000;
    var a: [4800]f32 = undefined;
    var b: [4800]f32 = undefined;
    sineSample(&a, 1000, fs);
    for (&b) |*x| x.* = 0.25;
    var zones = [_]Zone{
        .{ .ch = .{ &a, &a }, .rate = fs, .root = 60, .rr = 1, .loop = true, .ls = 480, .le = 4320, .xf = 240 },
        .{ .ch = .{ &b, &b }, .rate = fs, .root = 60, .rr = 2 },
    };
    var p = defaultsOf(.sampler);
    p[F.sampler.amp_s] = 1;
    var s = Sampler.init(fs);
    var l: [20_000]f32 = @splat(0);
    var r: [20_000]f32 = @splat(0);
    s.process(&p, &zones, &.{.{ .offset = 0, .kind = .on, .key = 60, .value = 1, .note_id = 1 }}, 0, &l, &r);
    // looped well past the sample's length
    var late: f32 = 0;
    for (l[15_000..]) |y| late = @max(late, @abs(y));
    try testing.expect(late > 0.1);
    // second note: the rr = 2 zone (DC 0.25)
    s.process(&p, &zones, &.{ .{ .offset = 0, .kind = .off, .key = 60, .note_id = 1 }, .{ .offset = 0, .kind = .on, .key = 60, .value = 1, .note_id = 2 } }, 20_000, l[0..1000], r[0..1000]);
    _ = &zones;
    var dc = false;
    for (s.voices) |v| dc = dc or (v.on and v.gate and v.zone == 1);
    try testing.expect(dc);
}

test "drums: pads trigger their zones, choke groups cut, sends carry the pad's share" {
    const fs: f32 = 48_000;
    var hit: [48_000]f32 = undefined;
    for (&hit) |*x| x.* = 0.5;
    const zones = [_]Zone{
        .{ .ch = .{ &hit, &hit }, .rate = fs, .pad = 0 },
        .{ .ch = .{ &hit, &hit }, .rate = fs, .pad = 1 },
    };
    var pads = [_]Pad{ .{ .index = 0, .note = 36, .choke = 1 }, .{ .index = 1, .note = 37, .choke = 1 } };
    pads[0].p[F.pad.send_a] = 0.5;
    pads[0].p[F.pad.release] = 1;
    pads[1].p[F.pad.release] = 1;
    var p = defaultsOf(.drums);
    p[F.drums.volume] = 0;
    p[F.drums.vel_amp] = 0;
    pads[0].p[F.pad.vel_amp] = 0;
    pads[1].p[F.pad.vel_amp] = 0;
    var d = Drums.init(fs);
    var l: [4800]f32 = @splat(0);
    var r: [4800]f32 = @splat(0);
    var sa: [2][4800]f32 = @splat(@splat(0));
    var sb: [2][4800]f32 = @splat(@splat(0));
    const send = [2][2][]f32{ .{ &sa[0], &sa[1] }, .{ &sb[0], &sb[1] } };
    d.process(&p, &pads, &zones, &.{.{ .offset = 0, .kind = .on, .key = 36, .value = 1 }}, 0, &l, &r, &send);
    try testing.expectApproxEqAbs(@as(f32, 0.5), l[2000], 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.25), sa[0][2000], 0.01);
    try testing.expectEqual(@as(f32, 0), sb[0][2000]);
    // pad 1 in the same choke group cuts pad 0
    @memset(&l, 0);
    @memset(&r, 0);
    d.process(&p, &pads, &zones, &.{.{ .offset = 0, .kind = .on, .key = 37, .value = 1 }}, 4800, &l, &r, null);
    var n_on: usize = 0;
    for (d.voices) |v| n_on += @intFromBool(v.on);
    try testing.expectEqual(@as(usize, 1), n_on);
    try testing.expectApproxEqAbs(@as(f32, 0.5), l[2000], 0.02);
}

test "sampler rack: 4 pads render offline, non-silent, at the right pitch after transpose and fine" {
    const fs: f32 = 48_000;
    var sines: [4][24_064]f32 = undefined;
    const hz = [4]f32{ 220, 330, 440, 550 };
    for (&sines, hz) |*b, h| sineSample(b, h, fs);
    var zones: [4]Zone = undefined;
    var pads: [4]Pad = undefined;
    for (0..4) |i| {
        zones[i] = .{ .ch = .{ &sines[i], &sines[i] }, .rate = fs, .pad = @intCast(i) };
        pads[i] = .{ .index = @intCast(i), .note = @intCast(36 + i) };
    }
    pads[1].p[F.pad.tune] = 12; // +1 octave: 330 → 660 Hz
    pads[2].p[F.pad.tune] = -12; // 440 → 220 Hz
    pads[3].p[F.pad.tune] = 7;
    pads[3].p[F.pad.fine] = -50; // +6.5 st: 550 → 550 · 2^(6.5/12)
    const want = [4]f32{ 220, 660, 220, 550 * std.math.pow(f32, 2, 6.5 / 12.0) };
    var p = defaultsOf(.drums);
    p[F.drums.volume] = 0;
    for (0..4) |i| {
        var d = Drums.init(fs);
        var l: [12_000]f32 = @splat(0);
        var r: [12_000]f32 = @splat(0);
        // the note maps to its pad: C1 + i
        d.process(&p, &pads, &zones, &.{.{ .offset = 0, .kind = .on, .key = @intCast(36 + i), .value = 0.9 }}, 0, &l, &r, null);
        var peak: f32 = 0;
        for (l) |x| peak = @max(peak, @abs(x));
        try testing.expect(peak > 0.1);
        try testing.expectApproxEqRel(want[i], zeroCrossHz(l[256..9000], fs), 0.01);
        try testing.expectEqual(@as(i64, 0), d.hit[i]); // the hit lands on pad i
    }
}

test "sampler rack: one-shot plays through a note-off, gate releases on it; End cuts; choke groups" {
    const fs: f32 = 48_000;
    var one: [48_000]f32 = undefined;
    for (&one) |*x| x.* = 0.5;
    const zones = [_]Zone{ .{ .ch = .{ &one, &one }, .rate = fs, .pad = 0 }, .{ .ch = .{ &one, &one }, .rate = fs, .pad = 1 }, .{ .ch = .{ &one, &one }, .rate = fs, .pad = 2 } };
    var pads = [_]Pad{ .{ .index = 0, .note = 36 }, .{ .index = 1, .note = 37 }, .{ .index = 2, .note = 38 } };
    for (&pads) |*pd| {
        pd.p[F.pad.release] = 1;
        pd.p[F.pad.vel_amp] = 0;
    }
    pads[1].p[F.pad.mode] = 1; // gate
    pads[1].p[F.pad.decay] = 50; // a gate pad still holds while the key is down
    var p = defaultsOf(.drums);
    p[F.drums.volume] = 0;
    p[F.drums.vel_amp] = 0;
    const T = struct {
        fn run(d: *Drums, pp: *const [F.max_params]f32, ps: []const Pad, zs: []const Zone, key: u8, off_at: usize) [9600]f32 {
            var l: [9600]f32 = @splat(0);
            var r: [9600]f32 = @splat(0);
            d.process(pp, ps, zs, &.{ .{ .offset = 0, .kind = .on, .key = key, .value = 1 }, .{ .offset = @intCast(off_at), .kind = .off, .key = key } }, 0, &l, &r, null);
            return l;
        }
    };
    var d = Drums.init(fs);
    const os = T.run(&d, &p, &pads, &zones, 36, 1000);
    try testing.expectApproxEqAbs(@as(f32, 0.5), os[5000], 0.02); // one-shot: on after the note-off
    d = Drums.init(fs);
    const gt = T.run(&d, &p, &pads, &zones, 37, 1000);
    try testing.expectApproxEqAbs(@as(f32, 0.5), gt[900], 0.02); // held at sustain 1 despite a short decay
    try testing.expect(@abs(gt[1500]) < 0.001); // released (1 ms) after the note-off
    // End = 25 % of a 1 s sample: silent after 12 000 frames
    pads[2].p[F.pad.end] = 0.25;
    d = Drums.init(fs);
    var l: [14_000]f32 = @splat(0);
    var r: [14_000]f32 = @splat(0);
    d.process(&p, &pads, &zones, &.{.{ .offset = 0, .kind = .on, .key = 38, .value = 1 }}, 0, &l, &r, null);
    try testing.expect(@abs(l[11_000]) > 0.4 and @abs(l[12_500]) < 0.001);
    // choke: pads 0 and 2 in group 3 cut each other; pad 1 (group 0) keeps playing
    pads[0].choke = 3;
    pads[2].choke = 3;
    pads[2].p[F.pad.end] = 1;
    d = Drums.init(fs);
    var l2: [4800]f32 = @splat(0);
    var r2: [4800]f32 = @splat(0);
    d.process(&p, &pads, &zones, &.{ .{ .offset = 0, .kind = .on, .key = 36, .value = 1 }, .{ .offset = 0, .kind = .on, .key = 37, .value = 1 }, .{ .offset = 100, .kind = .on, .key = 38, .value = 1 } }, 0, &l2, &r2, null);
    var on: [3]usize = @splat(0);
    for (d.voices) |v| if (v.on) {
        on[v.pad] += 1;
    };
    try testing.expectEqualSlices(usize, &.{ 0, 1, 1 }, &on);
}

test "specimen: seeds are stable, morph moves between specimens, grow brightens over the note, readouts are real" {
    const g1 = Genome.fromSeed(7);
    const g2 = Genome.fromSeed(7);
    try testing.expectEqualSlices(f32, g1.genesC(), g2.genesC());
    const g3 = Genome.fromSeed(8);
    try testing.expect(!std.mem.eql(f32, g1.genesC(), g3.genesC()));
    const fs: f32 = 48_000;
    var p = defaultsOf(.specimen);
    p[F.specimen.grow] = 1;
    p[F.specimen.noise] = 0;
    p[F.specimen.cutoff] = 20000;
    var s = Specimen.init(fs);
    var l: [4096]f32 = @splat(0);
    var r: [4096]f32 = @splat(0);
    s.process(&p, &.{.{ .offset = 0, .kind = .on, .key = 57, .value = 1 }}, 0, &l, &r);
    const early = s.readout;
    var t: i64 = 4096;
    for (0..40) |_| {
        @memset(&l, 0);
        @memset(&r, 0);
        s.process(&p, &.{}, t, &l, &r);
        t += 4096;
    }
    const late = s.readout;
    try testing.expect(early.level > 0.001 and late.level > 0.001);
    try testing.expect(late.growth > early.growth);
    try testing.expect(late.centroid > early.centroid * 1.2);
    try testing.expect(late.centroid > 220 and late.centroid < 20_000);
}

test "specimen: block size does not change the output" {
    const fs: f32 = 48_000;
    var p = defaultsOf(.specimen);
    p[F.specimen.unison] = 3;
    p[F.specimen.lfo_target] = 2;
    p[F.specimen.lfo_depth] = 0.6;
    var outs: [2][9000]f32 = undefined;
    for ([_]usize{ 128, 333 }, 0..) |bs, oi| {
        var s = Specimen.init(fs);
        var l: [9000]f32 = @splat(0);
        var r: [9000]f32 = @splat(0);
        var x: usize = 0;
        while (x < l.len) {
            const n = @min(bs, l.len - x);
            const ev = [_]Ev{.{ .offset = 0, .kind = .on, .key = 60, .value = 0.9, .note_id = 3 }};
            s.process(&p, if (x == 0) &ev else &.{}, @intCast(x), l[x..][0..n], r[x..][0..n]);
            x += n;
        }
        outs[oi] = l;
    }
    try testing.expectEqualSlices(f32, &outs[0], &outs[1]);
}

test "note-off without note ids releases only its own key (MIDI / VST3 / AU input)" {
    var tone: [4800]f32 = undefined;
    for (&tone, 0..) |*x, i| x.* = @sin(@as(f32, @floatFromInt(i)) * 0.05);
    const zones = [_]Zone{.{ .ch = .{ &tone, &tone }, .rate = 48_000, .root = 60, .loop = true, .ls = 100, .le = 4700 }};
    var s = Sampler.init(48_000);
    const p = F.defaults(.sampler);
    var l: [64]f32 = undefined;
    var r: [64]f32 = undefined;
    const evs = [_]Ev{ .{ .offset = 0, .kind = .on, .key = 57, .value = 0.8 }, .{ .offset = 0, .kind = .on, .key = 64, .value = 0.8 }, .{ .offset = 10, .kind = .off, .key = 64, .value = 0.5 } };
    s.process(&p, &zones, &evs, 0, &l, &r);
    var gated: [2]bool = .{ false, false };
    for (s.voices) |v| if (v.on and v.gate) {
        if (v.key == 57) gated[0] = true;
        if (v.key == 64) gated[1] = true;
    };
    try std.testing.expect(gated[0] and !gated[1]);
}

test "D125: a note's seed is (start tick, key, device): not its id, the same at 44.1k / 48k / 96k" {
    const tq = core.time.ticks_per_quarter;
    for ([_]core.time.Tick{ 0, tq / 4, tq / 3, 7 * tq + tq / 5, 1234 * tq / 16 }) |tk| {
        const at = struct {
            fn f(t: core.time.Tick, bpm: f64, sr: f64) i64 {
                // the engine's round trip: note tick → start sample → tick at the note-on
                const s: f64 = @round(core.time.tickToSample(t, bpm, sr));
                return core.time.sampleToTick(s, bpm, sr);
            }
        }.f;
        const e: Ev = .{ .offset = 0, .kind = .on, .key = 60, .note_id = 7, .tick = at(tk, 120, 48_000) };
        const ref = noteSeed(42, e, 0);
        for ([_]f64{ 44_100, 48_000, 96_000 }) |sr| for ([_]f64{ 60, 97, 120, 174 }) |bpm| {
            var o = e;
            o.tick = at(tk, bpm, sr);
            o.note_id = 9000; // a rewritten note: another id
            try std.testing.expectEqual(ref, noteSeed(42, o, 12345));
        };
        var k = e;
        k.key = 61;
        try std.testing.expect(noteSeed(42, k, 0) != ref);
        try std.testing.expect(noteSeed(43, e, 0) != ref);
    }
    // no musical time (a plug-in host stopped): the song sample stands in
    const nt: Ev = .{ .offset = 0, .kind = .on, .key = 60 };
    try std.testing.expect(noteSeed(1, nt, 100) != noteSeed(1, nt, 101));
}

test "D100 live-devices: Live Simpler velocity law (straight in dB, 0 dB at velocity 70)" {
    // measured at Vol < Vel 0.8: velocity 125.8 → +17.85 dB, 2.0 → −21.76 dB re velocity 70
    try testing.expectApproxEqAbs(@as(f32, 17.85), 20 * std.math.log10(liveVelGain(125.8 / 127.0, 0.8)), 0.05);
    try testing.expectApproxEqAbs(@as(f32, -21.76), 20 * std.math.log10(liveVelGain(2.0 / 127.0, 0.8)), 0.05);
    try testing.expectEqual(@as(f32, 1), liveVelGain(0.2, 0));
}

test "D100 render parity R5: Live envelope slopes and Time < Key (Grand Piano releases, Live 12.2.7)" {
    const fs: f32 = 48000;
    // release from full level over 500 ms; level (dB) a quarter and half way through
    const lvl = struct {
        fn f(slope: f32, frac: f32) f32 {
            var e: Adsr = .{};
            const c = Adsr.coefLive(0.1, 600, 1, 500, .{ 0, 0, slope }, 48000);
            e.on();
            for (0..100) |_| _ = e.next(&c);
            e.off();
            var v: f32 = 0;
            for (0..@as(usize, @intFromFloat(frac * 0.5 * 48000))) |_| v = e.next(&c);
            return 20 * std.math.log10(v);
        }
    }.f;
    _ = fs;
    // slope 1 from full level: straight in dB to the −84 dB floor at the segment's end
    try testing.expectApproxEqAbs(@as(f32, -21.0), lvl(1, 0.25), 0.1);
    try testing.expectApproxEqAbs(@as(f32, -42.0), lvl(1, 0.5), 0.2);
    // slope 0 (the Upper Simplers): straight in amplitude
    try testing.expectApproxEqAbs(@as(f32, 20 * std.math.log10(@as(f32, 0.5))), lvl(0, 0.5), 0.01);
    // R5lab S06: release from sustain 0.1 over a 300 ms knob falls 0.2134 dB/ms (Live 12.2.7)
    {
        var e: Adsr = .{};
        const c = Adsr.coefLive(0.1, 1, 0.1, 300, .{ 0, 1, 1 }, 48000);
        e.on();
        for (0..4800) |_| _ = e.next(&c);
        e.off();
        var l: [2]f32 = undefined;
        for (0..2) |k| {
            for (0..2400) |_| _ = e.next(&c);
            l[k] = 20 * std.math.log10(e.v);
        }
        try testing.expectApproxEqAbs(@as(f32, -0.2134 * 50), l[1] - l[0], 0.1);
    }
    // Time < Key: release times scale ×1.218 / ×0.889 / ×0.675 per 12 keys at −50 / 30 / 100 %
    // (R5lab S07–S09), and not at all at key 70
    try testing.expectApproxEqRel(@as(f32, 1.218), liveTimeKey(72, -50) / liveTimeKey(60, -50), 0.005);
    try testing.expectApproxEqRel(@as(f32, 0.889), liveTimeKey(72, 30) / liveTimeKey(60, 30), 0.005);
    try testing.expectApproxEqRel(@as(f32, 0.675), liveTimeKey(72, 100) / liveTimeKey(60, 100), 0.005);
    try testing.expectEqual(@as(f32, 1), liveTimeKey(70, 100));
    // round 5's Grand Piano releases to −70 dB (keys 21 / 61 / 86, 549.9 ms knob, 30 %): the
    // floor law and key 70 reproduce them (70/84 of the scaled knob time)
    try testing.expectApproxEqRel(@as(f32, 742), 549.9 * 70.0 / 84.0 * liveTimeKey(21, 30), 0.01);
    try testing.expectApproxEqRel(@as(f32, 501), 549.9 * 70.0 / 84.0 * liveTimeKey(61, 30), 0.01);
    try testing.expectApproxEqRel(@as(f32, 392), 549.9 * 70.0 / 84.0 * liveTimeKey(86, 30), 0.01);
    try testing.expectEqual(@as(f32, 1), liveTimeKey(100, 0));
    // R5lab S01: the key law (+1.57 dB at key 24, −2.94 dB at 108, 0 at 58.24)
    try testing.expectApproxEqAbs(@as(f32, 1.57), 20 * std.math.log10(liveKeyGain(24)), 0.02);
    try testing.expectApproxEqAbs(@as(f32, -2.94), 20 * std.math.log10(liveKeyGain(108)), 0.02);
}

test "D100 render parity R5: a zone's own Live envelope (Grand Piano Upper vs Lower release)" {
    const gpa = testing.allocator;
    const n = 48000;
    const one = try gpa.alloc(f32, n);
    defer gpa.free(one);
    @memset(one, 0.5);
    var p = F.defaults(.sampler);
    p[F.sampler.live] = 1;
    p[F.sampler.volume] = 0;
    p[F.sampler.vel_amp] = 0;
    p[F.sampler.amp_r] = 100;
    p[F.sampler.r_slope] = 1;
    // key 60: the device's 100 ms release; key 72: the zone's own 1424 ms linear release
    const zones = [_]Zone{
        .{ .ch = .{ one, one }, .rate = 48000, .root = 60, .lo_key = 0, .hi_key = 63 },
        .{ .ch = .{ one, one }, .rate = 48000, .root = 72, .lo_key = 64, .hi_key = 127, .env = .{ .on = true, .a_ms = 0.1, .d_ms = 8000, .sus = 1, .r_ms = 1424, .a_slope = 0, .d_slope = -1, .r_slope = 0 } },
    };
    var lvl: [2]f32 = undefined;
    for ([_]u8{ 60, 72 }, 0..) |key, i| {
        var s = Sampler.init(48000);
        var l: [4800]f32 = @splat(0);
        var r: [4800]f32 = @splat(0);
        const on = [_]Ev{ .{ .offset = 0, .kind = .on, .key = key, .value = 0.8 }, .{ .offset = 2400, .kind = .off, .key = key } };
        s.process(&p, &zones, &on, 0, &l, &r);
        lvl[i] = l[4799] / l[2000]; // 50 ms into the release
    }
    // device: straight in dB to the −84 dB floor over 100 ms → −42 dB at 50 ms; zone: 1 − 50/1424 → −0.31 dB
    try testing.expectApproxEqAbs(@as(f32, -42), 20 * std.math.log10(lvl[0]), 0.5);
    try testing.expectApproxEqAbs(@as(f32, 20 * std.math.log10(1 - 50.0 / 1424.0)), 20 * std.math.log10(lvl[1]), 0.05);
}

/// FNV-1a over the bits of a Specimen render: a fingerprint of the sound (D142 compatibility).
fn specimenPrint(p: *const [F.max_params]f32) u64 {
    const fs: f32 = 48_000;
    var s = Specimen.init(fs);
    s.dev = 42;
    var l: [24_064]f32 = @splat(0);
    var r: [24_064]f32 = @splat(0);
    const evs = [_]Ev{
        .{ .offset = 0, .kind = .on, .key = 48, .value = 0.9, .note_id = 1 },
        .{ .offset = 3000, .kind = .on, .key = 64, .value = 0.5, .note_id = 2 },
        .{ .offset = 9000, .kind = .on, .key = 71, .value = 0.2, .note_id = 3 },
        .{ .offset = 14_000, .kind = .off, .key = 48, .note_id = 1 },
        .{ .offset = 18_000, .kind = .off, .key = 64, .note_id = 2 },
    };
    var x: usize = 0;
    var ei: usize = 0;
    while (x < l.len) : (x += 512) {
        const e0 = ei;
        while (ei < evs.len and evs[ei].offset < x + 512) ei += 1;
        var local: [evs.len]Ev = undefined;
        for (evs[e0..ei], 0..) |e, i| {
            local[i] = e;
            local[i].offset = e.offset - @as(u32, @intCast(x));
        }
        s.process(p, local[0 .. ei - e0], @intCast(x), l[x..][0..512], r[x..][0..512]);
    }
    var h: u64 = 0xcbf29ce484222325;
    for (l, r) |a, b| {
        h = (h ^ @as(u32, @bitCast(a))) *% 0x100000001b3;
        h = (h ^ @as(u32, @bitCast(b))) *% 0x100000001b3;
    }
    return h;
}

test "D142: a Specimen with the new controls at their defaults sounds exactly as before" {
    // fingerprints taken from the Specimen before D142 (default patch, and a busy one)
    var p = defaultsOf(.specimen);
    try testing.expectEqual(@as(u64, 0x774f109c5da24d45), specimenPrint(&p));
    p[F.specimen.morph] = 0.4;
    p[F.specimen.mutate] = 0.6;
    p[F.specimen.unison] = 3;
    p[F.specimen.glide] = 40;
    p[F.specimen.lfo_target] = 4;
    p[F.specimen.lfo_depth] = 0.5;
    p[F.specimen.seed_a] = 77;
    try testing.expectEqual(@as(u64, 0x10dbdec2b17d4ff3), specimenPrint(&p));
    // what a project saved before D142 holds for the new params (0) sounds the same too
    for (F.specimen.atonality..F.max_params) |i| p[i] = 0;
    try testing.expectEqual(@as(u64, 0x10dbdec2b17d4ff3), specimenPrint(&p));
}

test "D142: branches, Atonality, stars and DNA change the sound, deterministically, at any block size" {
    const S = F.specimen;
    const base = defaultsOf(.specimen);
    const plain = specimenPrint(&base);
    var p = base;
    p[S.branch_mode] = 1; // Key
    p[S.branch_grow] = 0.8;
    const branched = specimenPrint(&p);
    try testing.expect(branched != plain);
    try testing.expectEqual(branched, specimenPrint(&p));
    p[S.atonality] = 0.7;
    const aton = specimenPrint(&p);
    try testing.expect(aton != branched);
    p[S.star(0, S.star_on)] = 1;
    p[S.star(0, S.star_dist)] = 0;
    p[S.star(0, S.star_range)] = 3.2;
    const starred = specimenPrint(&p);
    try testing.expect(starred != aton);
    p[S.dna0 + 10] = 0.3; // cutoff gene
    try testing.expect(specimenPrint(&p) != starred);
    // layered: four voices per note
    var q = base;
    q[S.branch_mode] = 4;
    var sp = Specimen.init(48_000);
    var l: [256]f32 = @splat(0);
    var r: [256]f32 = @splat(0);
    sp.process(&q, &.{.{ .offset = 0, .kind = .on, .key = 60, .value = 0.8 }}, 0, &l, &r);
    var on: usize = 0;
    for (sp.voices) |v| on += @intFromBool(v.on);
    try testing.expectEqual(@as(usize, 4), on);
    // block size does not matter with everything on
    var outs: [2][9000]f32 = undefined;
    for ([_]usize{ 128, 333 }, 0..) |bs, oi| {
        var s = Specimen.init(48_000);
        var bl: [9000]f32 = @splat(0);
        var br: [9000]f32 = @splat(0);
        var x: usize = 0;
        while (x < bl.len) {
            const n = @min(bs, bl.len - x);
            const ev = [_]Ev{.{ .offset = 0, .kind = .on, .key = 62, .value = 0.9, .note_id = 3 }};
            s.process(&p, if (x == 0) &ev else &.{}, @intCast(x), bl[x..][0..n], br[x..][0..n]);
            x += n;
        }
        outs[oi] = bl;
    }
    try testing.expectEqualSlices(f32, &outs[0], &outs[1]);
}

test "D164 routes: off = bit-identical; a velocity route changes the sound, deterministically, at any block size" {
    const S = F.specimen;
    var p = defaultsOf(.specimen);
    // slots with a source but no depth, or a depth but no source, do nothing
    p[S.route(0, S.route_src)] = 3;
    p[S.route(1, S.route_depth)] = 0.7;
    try testing.expectEqual(@as(u64, 0x774f109c5da24d45), specimenPrint(&p));
    p[S.route(0, S.route_gene)] = 10; // Velocity -> Cutoff
    p[S.route(0, S.route_depth)] = 0.8;
    const routed = specimenPrint(&p);
    try testing.expect(routed != 0x774f109c5da24d45);
    try testing.expectEqual(routed, specimenPrint(&p));
    // the mod wheel source follows CC 1
    var q = defaultsOf(.specimen);
    q[S.route(2, S.route_src)] = 6;
    q[S.route(2, S.route_gene)] = 7;
    q[S.route(2, S.route_depth)] = 1;
    var outs: [2][4096]f32 = undefined;
    for ([_]f32{ 0, 1 }, 0..) |mw, oi| {
        var sp = Specimen.init(48_000);
        var l: [4096]f32 = @splat(0);
        var r: [4096]f32 = @splat(0);
        const ev = [_]Ev{ .{ .offset = 0, .kind = .cc, .cc = 1, .value = mw }, .{ .offset = 0, .kind = .on, .key = 60, .value = 0.8, .note_id = 1 } };
        sp.process(&q, &ev, 0, &l, &r);
        outs[oi] = l;
    }
    try testing.expect(!std.mem.eql(f32, &outs[0], &outs[1]));
    // block size does not matter with routes on
    var blk: [2][9000]f32 = undefined;
    for ([_]usize{ 128, 333 }, 0..) |bs, oi| {
        var sp = Specimen.init(48_000);
        var bl: [9000]f32 = @splat(0);
        var br: [9000]f32 = @splat(0);
        var x: usize = 0;
        while (x < bl.len) {
            const n = @min(bs, bl.len - x);
            const ev = [_]Ev{.{ .offset = 0, .kind = .on, .key = 62, .value = 0.9, .note_id = 3 }};
            sp.process(&p, if (x == 0) &ev else &.{}, @intCast(x), bl[x..][0..n], br[x..][0..n]);
            x += n;
        }
        blk[oi] = bl;
    }
    try testing.expectEqualSlices(f32, &blk[0], &blk[1]);
}

test "D100 round 6: Live Simpler resonance law (Q at Res 0, 0.3, 0.9; 24 dB stages)" {
    try testing.expectApproxEqAbs(@as(f32, 0.5), 1 / liveSvfK(0, false), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.357), 1 / liveSvfK(0.3, false), 0.01);
    try testing.expect(1 / liveSvfK(0.9, false) > 15);
    try testing.expectApproxEqAbs(@as(f32, 1.0), 1 / liveSvfK(0.3, true), 0.01);
}
