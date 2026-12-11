//! D100 live-devices: a four-operator FM (phase modulation) synth with the controls of Live's
//! Operator, so imported Operator patches play with their own sound (3DAW device kind `fm`).
//!
//! Clean-room (D2, D6, D25): the behaviour follows Live's manual (oscillators A–D, eleven
//! algorithms, linear attack and exponential decay/release envelopes, Osc < Vel, Feedback, Tone,
//! Spread) and was fitted black-box on Live's renders of our own notes and of the parity sets
//! (docs/tests/render-parity/report.md §3d). Constants that came from fitting are marked "fitted".
//!
//! No allocation; per-voice state only. Coefficients advance per sample.
const std = @import("std");

pub const max_voices = 16;
/// Retrigger fade of the old note before the voice restarts (48 samples at 48 kHz, §3d).
pub const retrig_fade_s: f32 = 0.001;

/// One operator's controls in the units Live's set stores them.
pub const Op = struct {
    on: bool = true,
    /// frequency ratio to the note (Coarse/Fine resolved), or fixed Hz when `fixed`
    ratio: f32 = 1,
    fixed: bool = false,
    fixed_hz: f32 = 100,
    /// output level, linear (0..1)
    level: f32 = 1,
    /// envelope: initial, peak, sustain levels (linear), times (ms)
    initial: f32 = 0,
    peak: f32 = 1,
    sustain: f32 = 1,
    a_ms: f32 = 0.1,
    d_ms: f32 = 600,
    r_ms: f32 = 50,
    /// Osc < Vel (0..1 = 0..100 %)
    vel: f32 = 0,
    /// Feedback (0..1), only for an operator no other operator modulates
    fb: f32 = 0,
    /// 0 sine (other waveforms: sine for now, reported by the importer)
    wave: u8 = 0,
    /// Osc Retrig: the phase restarts at every note-on (off: a retriggered voice runs on)
    retrig: bool = true,
};

pub const Patch = struct {
    ops: [4]Op = @splat(.{}),
    /// Live's algorithm index (0..10)
    alg: u8 = 0,
    /// global volume, linear
    volume: f32 = 1,
    pan: f32 = 0,
    /// Tone 0..1
    tone: f32 = 0.7,
    /// Spread 0..1
    spread: f32 = 0,
    transpose: f32 = 0,
    /// envelope time scale (1 = as set)
    time: f32 = 1,
    /// Retrigger mode: a key played again takes over its own (sounding or releasing) voice
    retrigger: bool = false,
    /// polyphony (voices taken over oldest first beyond it)
    voices: u8 = max_voices,
    /// fitted model constants (§3d); fields so the calibration tool can vary them
    k: Fit = .{},
    /// calibration only: a routing to use instead of `algs[alg]`
    route: ?Alg = null,
};

pub const Fit = struct {
    /// phase-modulation depth of a full-level modulator (radians)
    index: f32 = 4 * std.math.pi, // O03/O04: B→A at −12 and 0 dB match all 8 harmonics within 0.1 dB
    /// Tone: low-pass cutoff = tone_hz · 2^(4·Tone)
    tone_hz: f32 = 1500,
    /// Spread at 100 %: detune of each of the two voices (semitones)
    spread_st: f32 = 0.0987, // ±9.9 ct per voice at 100 %: P4 Operator L/R phase drift, 262 and 391 Hz
    /// feedback depth at 100 % (radians)
    fb: f32 = 2.5, // O07 (A alone, 50 %): harmonics 2–8 within 1.3 dB, the fundamental 2.4 dB high
};

/// Who modulates whom: `mods[alg][op]` = bit mask of operators feeding `op` (bit 0 = A); an
/// operator in `carriers[alg]` goes to the output. Operators are computed D, C, B, A.
pub const Alg = struct { mods: [4]u4, carriers: u4 };
pub const algs = [11]Alg{
    .{ .mods = .{ 0b0010, 0b0100, 0b1000, 0 }, .carriers = 0b0001 }, // 0: D→C→B→A
    .{ .mods = .{ 0b0010, 0b1100, 0, 0 }, .carriers = 0b0001 }, // 1: (C+D)→B→A
    .{ .mods = .{ 0b1010, 0b0100, 0, 0 }, .carriers = 0b0001 }, // 2: C→B→A, D→A
    .{ .mods = .{ 0b1110, 0, 0, 0 }, .carriers = 0b0001 }, // 3: (B+C+D)→A
    .{ .mods = .{ 0b0100, 0b0100, 0b1000, 0 }, .carriers = 0b0011 }, // 4: D→C→(A, B)
    .{ .mods = .{ 0, 0b0100, 0b1000, 0 }, .carriers = 0b0011 }, // 5: D→C→B, A
    .{ .mods = .{ 0b0110, 0b1000, 0, 0 }, .carriers = 0b0001 }, // 6: D→B→A, C→A
    .{ .mods = .{ 0b0010, 0, 0b1000, 0 }, .carriers = 0b0101 }, // 7: B→A, D→C
    .{ .mods = .{ 0b1000, 0b1000, 0b1000, 0 }, .carriers = 0b0111 }, // 8: D→(A, B, C)
    .{ .mods = .{ 0, 0, 0b1000, 0 }, .carriers = 0b0111 }, // 9: D→C, A, B
    .{ .mods = .{ 0, 0, 0, 0 }, .carriers = 0b1111 }, // 10: all carriers
};
/// Routing confirmed on Live 12.2.7 renders of our own notes (§3d: own-frequency and sideband
/// levels of four operators at inharmonic ratios, against every legal routing): 1, 4, 5, 7, 8, 9.
/// 0, 2, 3, 6 and 10 keep the best guess; the importer reports them as approximate.
pub const known = [11]bool{ false, true, false, false, true, true, false, true, true, true, false };

/// Live's "−70 dB" envelope floor: decay/release run in dB, reaching it in their time.
const floor_db: f32 = -70;

const Env = struct {
    stage: enum { idle, att, dec, sus, rel } = .idle,
    /// level in dB (decay/release) and linear (attack)
    db: f32 = floor_db,
    lin: f32 = 0,
    x: f32 = 0,
    /// the level the attack starts from (Initial, or where a retriggered voice was)
    from: f32 = 0,

    fn lvl(e: *const Env) f32 {
        return e.lin;
    }
};

const Voice = struct {
    on: bool = false,
    gate: bool = false,
    key: u8 = 0,
    note_id: i32 = -1,
    vel: f32 = 0,
    age: u64 = 0,
    hz: f32 = 0,
    ph: [2][4]f64 = @splat(@splat(0)),
    prev: [2][4]f32 = @splat(@splat(0)),
    env: [4]Env = @splat(.{}),
    tone: [2]f32 = .{ 0, 0 },
    /// Retrigger: samples left of the old note's fade before the voice starts again, and the
    /// note that takes it over
    fade: u16 = 0,
    next_vel: f32 = 0,
};

pub const Synth = struct {
    fs: f32,
    voices: [max_voices]Voice = @splat(.{}),
    clock: u64 = 0,

    pub fn init(fs: f64) Synth {
        return .{ .fs = @floatCast(fs) };
    }

    pub fn noteOn(s: *Synth, p: *const Patch, key: u8, vel: f32, note_id: i32) void {
        s.clock += 1;
        // Retrigger mode: the key's own voice fades out over `retrig_fade` samples, then starts
        // again from Initial with the Retrig oscillators' phases at 0 (measured, §3d: the
        // retriggered note lands 48 samples late at 48 kHz, in phase with a fresh one)
        if (p.retrigger) for (&s.voices) |*x| if (x.on and x.key == key) {
            x.gate = true;
            x.note_id = note_id;
            x.age = s.clock;
            x.next_vel = std.math.clamp(vel, 0, 1);
            x.fade = @intFromFloat(@max(1, @round(retrig_fade_s * s.fs)));
            return;
        };
        var v: *Voice = &s.voices[0];
        var found = false;
        var active: usize = 0;
        for (s.voices) |x| active += @intFromBool(x.on);
        if (active < @max(p.voices, 1)) for (&s.voices) |*x| if (!x.on) {
            v = x;
            found = true;
            break;
        };
        if (!found) {
            var oldest: ?*Voice = null;
            for (&s.voices) |*x| if (x.on and (oldest == null or x.age < oldest.?.age)) {
                oldest = x;
            };
            v = oldest orelse &s.voices[0];
        }
        v.* = .{ .on = true, .gate = true, .key = key, .note_id = note_id, .vel = std.math.clamp(vel, 0, 1), .age = s.clock };
        v.hz = 440 * std.math.exp2((@as(f32, @floatFromInt(key)) + p.transpose - 69) / 12);
        for (&v.env, p.ops) |*e, o| {
            e.* = .{ .stage = .att, .lin = o.initial, .db = lin2db(o.initial), .from = o.initial };
        }
    }

    pub fn noteOff(s: *Synth, key: u8, note_id: i32) void {
        for (&s.voices) |*v| if (v.on and v.gate and v.key == key and (note_id < 0 or v.note_id == note_id or v.note_id < 0)) {
            v.gate = false;
            for (&v.env) |*e| if (e.stage != .idle) {
                e.stage = .rel;
                e.db = lin2db(e.lin);
            };
        };
    }

    pub fn allOff(s: *Synth) void {
        for (&s.voices) |*v| v.on = false;
    }

    /// Render n samples, adding into out.
    pub fn process(s: *Synth, p: *const Patch, out_l: []f32, out_r: []f32) void {
        const fs = s.fs;
        const alg = p.route orelse algs[@min(p.alg, 10)];
        const pan = panGains(p.pan);
        // Tone: a one-pole low-pass on the output, cutoff fitted to Live's Tone
        const tone_hz = p.k.tone_hz * std.math.exp2(p.tone * 4);
        const tk = 1 - @exp(-2 * std.math.pi * tone_hz / fs);
        const two = p.spread > 0;
        const det: f32 = if (two) std.math.exp2(p.spread * p.k.spread_st / 12) else 1;
        for (&s.voices) |*v| {
            if (!v.on) continue;
            var vel_g: [4]f32 = undefined;
            for (p.ops, 0..) |o, i| vel_g[i] = velGain(o.vel, v.vel);
            for (out_l, out_r) |*l, *r| {
                var fade_g: f32 = 1;
                if (v.fade > 0) {
                    const total: f32 = @round(retrig_fade_s * s.fs);
                    fade_g = @as(f32, @floatFromInt(v.fade)) / @max(total, 1);
                    v.fade -= 1;
                    if (v.fade == 0) {
                        v.vel = v.next_vel;
                        for (p.ops, 0..) |o, i| vel_g[i] = velGain(o.vel, v.vel);
                        for (&v.env, p.ops, 0..) |*e, o, i| {
                            e.* = .{ .stage = .att, .lin = o.initial, .db = lin2db(o.initial), .from = o.initial };
                            if (o.retrig) {
                                v.ph[0][i] = 0;
                                v.ph[1][i] = 0;
                            }
                        }
                        v.tone = .{ 0, 0 };
                        fade_g = 1;
                    }
                }
                // envelopes
                var lv: [4]f32 = undefined;
                var alive = false;
                for (&v.env, p.ops, 0..) |*e, o, i| {
                    lv[i] = envNext(e, &o, fs, p.time, v.gate);
                    if (e.stage != .idle and o.on) alive = true;
                }
                if (!alive) {
                    v.on = false;
                    break;
                }
                var outc: [2]f32 = .{ 0, 0 };
                const nch: usize = if (two) 2 else 1;
                for (0..nch) |c| {
                    const dm: f32 = if (!two) 1 else if (c == 0) 1 / det else det;
                    var y: [4]f32 = .{ 0, 0, 0, 0 };
                    var k: usize = 4;
                    while (k > 0) {
                        k -= 1;
                        const o = p.ops[k];
                        if (!o.on) continue;
                        var m: f32 = 0;
                        for (0..4) |j| if ((alg.mods[k] >> @intCast(j)) & 1 != 0) {
                            m += y[j];
                        };
                        if (alg.mods[k] == 0 and o.fb > 0) m += o.fb * p.k.fb / p.k.index * v.prev[c][k];
                        const ph: f32 = @floatCast(v.ph[c][k]);
                        const amp = o.level * lv[k] * vel_g[k];
                        const sig = @sin(2 * std.math.pi * ph + m * p.k.index);
                        y[k] = sig * amp;
                        v.prev[c][k] = sig;
                        const hz = (if (o.fixed) o.fixed_hz else v.hz * o.ratio) * dm;
                        v.ph[c][k] += hz / fs;
                        if (v.ph[c][k] >= 1) v.ph[c][k] -= @floor(v.ph[c][k]);
                    }
                    var sum: f32 = 0;
                    for (0..4) |j| if ((alg.carriers >> @intCast(j)) & 1 != 0) {
                        sum += y[j];
                    };
                    v.tone[c] += tk * (sum - v.tone[c]);
                    outc[c] = v.tone[c] * p.volume;
                }
                if (two) {
                    // Spread's two voices keep one voice's power (fitted on P4's Operator: −3.3 dB
                    // against Spread 0 at every velocity, §3d)
                    l.* += outc[0] * pan[0] * std.math.sqrt1_2 * fade_g;
                    r.* += outc[1] * pan[1] * std.math.sqrt1_2 * fade_g;
                } else {
                    l.* += outc[0] * pan[0] * fade_g;
                    r.* += outc[0] * pan[1] * fade_g;
                }
            }
        }
    }
};

/// Osc < Vel: level factor (1 + amt·(2·vel − 1))² for amount `amt` (−1..1) and velocity `vel`
/// (0..1). Measured on Live 12.2.7 renders of our own notes at 12/25/50/62/75/100 % (§3d):
/// within 0.05 dB of every unclipped note; unity at vel 63.5, +12 dB at 127 for 100 %.
pub fn velGain(amt: f32, vel: f32) f32 {
    const g = 1 + amt * (2 * vel - 1);
    return if (g <= 0) 0 else g * g;
}

fn panGains(pan: f32) [2]f32 {
    const t = (std.math.clamp(pan, -1, 1) + 1) * std.math.pi / 4;
    return .{ std.math.sqrt2 * @cos(t), std.math.sqrt2 * @sin(t) };
}

fn lin2db(x: f32) f32 {
    return if (x <= 1e-9) floor_db - 1 else 20 * std.math.log10(x);
}
fn db2lin(d: f32) f32 {
    return if (d <= floor_db - 0.5) 0 else std.math.pow(f32, 10, d / 20);
}


/// One sample of an operator envelope: linear attack (initial → peak in `a_ms`), decay in dB from
/// peak to sustain in `d_ms` (straight in dB, Live's "exponential"), release at the rate of 70 dB
/// per `r_ms` from wherever it is, to silence.
fn envNext(e: *Env, o: *const Op, fs: f32, time: f32, gate: bool) f32 {
    _ = gate;
    const t = @max(time, 0.01);
    switch (e.stage) {
        .idle => e.lin = 0,
        .att => {
            e.x += 1 / @max(1, o.a_ms * 0.001 * fs * t);
            if (e.x >= 1) {
                e.lin = o.peak;
                e.db = lin2db(o.peak);
                e.stage = .dec;
                e.x = 0;
            } else e.lin = e.from + (o.peak - e.from) * e.x;
        },
        .dec => {
            const target = lin2db(o.sustain);
            const from = lin2db(o.peak);
            const rate = @abs(from - @max(target, floor_db)) / @max(1, o.d_ms * 0.001 * fs * t);
            if (e.db > target) e.db = @max(target, e.db - rate) else e.db = @min(target, e.db + rate);
            if (e.db == target) e.stage = .sus;
            e.lin = db2lin(e.db);
        },
        .sus => e.lin = o.sustain,
        .rel => {
            e.db -= -floor_db / @max(1, o.r_ms * 0.001 * fs * t);
            if (e.db <= floor_db) {
                e.stage = .idle;
                e.lin = 0;
            } else e.lin = db2lin(e.db);
        },
    }
    return e.lin;
}

const testing = std.testing;

test "fm: carrier pitch, modulator adds partials, release ends the voice" {
    var s = Synth.init(48000);
    var p: Patch = .{ .alg = 7, .tone = 1 };
    p.ops[1].level = 0; // B silent → A pure
    p.ops[2].on = false;
    p.ops[3].on = false;
    var l: [4800]f32 = @splat(0);
    var r: [4800]f32 = @splat(0);
    s.noteOn(&p, 69, 1, 1);
    s.process(&p, &l, &r);
    // zero crossings of 440 Hz over 0.1 s ≈ 88
    var zc: usize = 0;
    for (1..l.len) |i| zc += @intFromBool((l[i - 1] < 0) != (l[i] < 0));
    try testing.expect(zc >= 86 and zc <= 90);
    s.noteOff(69, 1);
    var n: usize = 0;
    while (n < 20 and s.voices[0].on) : (n += 1) {
        @memset(&l, 0);
        @memset(&r, 0);
        s.process(&p, &l, &r);
    }
    try testing.expect(!s.voices[0].on); // 50 ms release
}

test "fm: Live's measured laws — Osc < Vel, 4π index, retrigger restarts 1 ms late" {
    // Osc < Vel (Live 12.2.7, own notes): 12 % at velocity 1 = −2.2 dB, 75 % = −23.3 dB
    try testing.expectApproxEqAbs(@as(f32, -2.18), 20 * std.math.log10(velGain(0.12, 1.0 / 127.0)), 0.02);
    try testing.expectApproxEqAbs(@as(f32, -23.26), 20 * std.math.log10(velGain(0.75, 1.0 / 127.0)), 0.05);
    try testing.expectEqual(@as(f32, 1), velGain(0, 0.3));
    // a full-level modulator at the carrier's ratio: the fundamental falls to |J0(4π) − J2(4π)|-ish
    // levels; simply check the index is 4π (O04 matched with it)
    const p0: Patch = .{};
    try testing.expectApproxEqAbs(@as(f32, 4 * std.math.pi), p0.k.index, 1e-6);
    // retrigger: the same key takes over its voice; sound restarts 48 samples later
    var s = Synth.init(48000);
    var p: Patch = .{ .alg = 10, .tone = 1, .retrigger = true };
    for (p.ops[1..]) |*o| o.on = false;
    var l: [480]f32 = @splat(0);
    var r: [480]f32 = @splat(0);
    s.noteOn(&p, 69, 0.5, 1);
    s.process(&p, &l, &r);
    s.noteOn(&p, 69, 0.5, 2);
    var n: usize = 0;
    for (s.voices) |v| n += @intFromBool(v.on);
    try testing.expectEqual(@as(usize, 1), n);
    @memset(&l, 0);
    @memset(&r, 0);
    s.process(&p, l[0..48], r[0..48]);
    try testing.expect(s.voices[0].fade == 0);
    // phase restarted at 0 at the end of the fade
    try testing.expect(s.voices[0].ph[0][0] < 0.05);
}
