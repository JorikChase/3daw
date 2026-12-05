//! Test material for bench-ui: one looping audio asset per track type (R4/D49 synthesiser):
//! kick sweep, filtered-noise snare/hats, low saw bass, chord pad, lead, formant "vox", FX riser,
//! perc, keys, strings, bus. Not shipped in the app.
const std = @import("std");

pub const BPM: f32 = 120;
pub const SYNTH_BEATS: u32 = 32; // 8 bars → 16 s loops (clips up to 8 bars never run past the end)
pub const KINDS = [_][]const u8{ "Kick", "Snare", "Hats", "Bass", "Pad", "Lead", "Vox", "FX", "Perc", "Keys", "Strings", "Bus" };

const Rng = struct {
    s: u64,
    fn next(r: *Rng) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s;
    }
    fn noise(r: *Rng) f32 {
        return @as(f32, @floatFromInt(r.next() >> 40)) / @as(f32, @floatFromInt(1 << 23)) - 1.0;
    }
};

/// TPT state-variable filter (Zavalishin).
const Svf = struct {
    ic1: f32 = 0,
    ic2: f32 = 0,
    fn run(s: *Svf, x: f32, fc: f32, q: f32, sr: f32) struct { lp: f32, bp: f32, hp: f32 } {
        const g = @tan(std.math.pi * @min(fc, sr * 0.45) / sr);
        const k = 1.0 / q;
        const a1 = 1.0 / (1.0 + g * (g + k));
        const a2 = g * a1;
        const a3 = g * a2;
        const v3 = x - s.ic2;
        const v1 = a1 * s.ic1 + a2 * v3;
        const v2 = s.ic2 + a2 * s.ic1 + a3 * v3;
        s.ic1 = 2 * v1 - s.ic1;
        s.ic2 = 2 * v2 - s.ic2;
        return .{ .lp = v2, .bp = v1, .hp = x - k * v1 - v2 };
    }
};

fn midiHz(n: f32) f32 {
    return 440.0 * std.math.pow(f32, 2.0, (n - 69.0) / 12.0);
}
fn saw(ph: f32) f32 {
    return 2.0 * (ph - @floor(ph)) - 1.0;
}
fn sine(ph: f32) f32 {
    return @sin(2.0 * std.math.pi * ph);
}

pub fn synth(kind: usize, variant: u32, out: []f32, sr_u: u32) void {
    const sr: f32 = @floatFromInt(sr_u);
    const spb: f32 = sr * 60.0 / BPM; // samples per beat
    var rng = Rng{ .s = 0x1234567 + @as(u64, kind) * 7919 + @as(u64, variant) * 104729 };
    const v: f32 = @floatFromInt(variant);
    var f1 = Svf{};
    var f2 = Svf{};
    var f3 = Svf{};
    var ph: [8]f32 = .{0} ** 8;
    const chords = [4][3]f32{ .{ 57, 60, 64 }, .{ 53, 57, 60 }, .{ 48, 52, 55 }, .{ 55, 59, 62 } }; // Am F C G
    const bassline = [8]f32{ 33, 33, 45, 33, 29, 29, 36, 31 };
    const melody = [16]f32{ 69, 72, 76, 74, 72, 69, 67, 69, 72, 74, 76, 79, 76, 74, 72, 71 };
    const formants = [5][3]f32{ .{ 800, 1150, 2900 }, .{ 400, 1600, 2700 }, .{ 270, 2300, 3000 }, .{ 450, 800, 2830 }, .{ 325, 700, 2530 } };
    for (out, 0..) |*o, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / sr;
        const beat_f = @as(f32, @floatFromInt(i)) / spb;
        const beat: u32 = @intFromFloat(@floor(beat_f));
        const tb = (beat_f - @floor(beat_f)) * spb / sr; // seconds since beat
        const eighth_f = beat_f * 2;
        const te = (eighth_f - @floor(eighth_f)) * spb / 2 / sr;
        const sixteenth: u32 = @intFromFloat(@floor(beat_f * 4));
        const ts = (beat_f * 4 - @floor(beat_f * 4)) * spb / 4 / sr;
        var y: f32 = 0;
        switch (kind) {
            0 => { // kick: pitched sine sweep 150+→45 Hz
                const f = 45.0 + (150.0 + 25.0 * v) * @exp(-tb * 30.0);
                ph[0] += f / sr;
                y = sine(ph[0]) * @exp(-tb * (6.0 + v)) + rng.noise() * @exp(-tb * 400.0) * 0.3;
            },
            1 => { // snare on 2 & 4: band-passed noise + body tone
                if (beat % 2 == 1) {
                    const n = f1.run(rng.noise(), 1800.0 + 300 * v, 0.8, sr).bp;
                    ph[0] += 185.0 / sr;
                    y = n * 2.2 * @exp(-tb * 16.0) + sine(ph[0]) * 0.5 * @exp(-tb * 28.0);
                } else if (variant == 2 and (sixteenth % 4) == 3) {
                    y = f1.run(rng.noise(), 2000, 0.8, sr).bp * 0.6 * @exp(-ts * 40);
                } else _ = f1.run(0, 1800, 0.8, sr);
            },
            2 => { // hats: high-passed noise, closed 8ths + open offbeats
                const hp = f1.run(rng.noise(), 7000.0 + 1500 * v, 0.7, sr).hp;
                const open = (@as(u32, @intFromFloat(@floor(eighth_f))) % 2) == 1 and variant != 1;
                y = hp * (if (open) @exp(-te * 9.0) else @exp(-te * 70.0));
            },
            3 => { // bass: low saw through a swept low-pass, 8th notes
                const note = bassline[(beat / 2 + variant) % 8] + (if (variant == 1) @as(f32, 12) else 0);
                ph[0] += midiHz(note) / sr;
                const env = @exp(-te * 5.0);
                y = f1.run(saw(ph[0]), 250.0 + 1400.0 * @exp(-te * 10.0), 1.2, sr).lp * (0.3 + 0.7 * env) * 1.4;
            },
            4 => { // pad: Am F C G, detuned saws, slow attack, low-pass
                const ch = chords[(beat / 4 + variant) % 4];
                var s: f32 = 0;
                for (0..3) |k| {
                    const hz = midiHz(ch[k] + 12 * v * 0);
                    ph[k] += hz / sr;
                    ph[k + 3] += hz * 1.006 / sr;
                    s += saw(ph[k]) + saw(ph[k + 3]);
                }
                const bar_t = @mod(beat_f, 4) * spb / sr;
                y = f1.run(s * 0.12, 900.0 + 700.0 * (1 + @sin(t * 0.7 + v)), 0.9, sr).lp * @min(1.0, bar_t * 1.5);
            },
            5 => { // lead: 16th arpeggio, square-ish with vibrato
                const note = melody[(sixteenth + variant * 5) % 16] + (if (variant == 2) @as(f32, -12) else 0);
                ph[0] += midiHz(note) * (1 + 0.006 * @sin(t * 2 * std.math.pi * 5.5)) / sr;
                const sq: f32 = if (@mod(ph[0], 1.0) < 0.5) 1 else -1;
                y = f1.run(sq * 0.6 + saw(ph[0]) * 0.4, 2500.0 + 3000 * @exp(-ts * 20), 1.5, sr).lp * @exp(-ts * 6) * 0.7;
            },
            6 => { // vox-like: glottal saw through three formant band-passes, syllables
                const syl = beat_f * 2;
                const vowel = formants[(@as(u32, @intFromFloat(@floor(syl))) + variant) % 5];
                const ts_syl = (syl - @floor(syl)) * spb / 2 / sr;
                const gate: f32 = if (ts_syl < 0.2) @min(1.0, ts_syl * 40) else @max(0.0, 1.0 - (ts_syl - 0.2) * 20);
                ph[0] += (150.0 + 40 * v + 8 * @sin(t * 2 * std.math.pi * 5)) / sr;
                const src = saw(ph[0]) + rng.noise() * 0.05;
                y = (f1.run(src, vowel[0], 8, sr).bp + 0.7 * f2.run(src, vowel[1], 10, sr).bp + 0.4 * f3.run(src, vowel[2], 12, sr).bp) * gate * 0.9;
            },
            7 => { // FX: noise riser sweeping 200 Hz → 12 kHz across the loop (+ variant: downlifter)
                const p = @mod(beat_f, @as(f32, @floatFromInt(SYNTH_BEATS))) / @as(f32, @floatFromInt(SYNTH_BEATS));
                const pp = if (variant == 1) 1 - p else p;
                const fc = 200.0 * std.math.pow(f32, 60.0, pp);
                y = f1.run(rng.noise(), fc, 5.0, sr).bp * (0.3 + 0.7 * pp) * 1.6;
            },
            8 => { // perc: congas + shaker
                const tone = [4]f32{ 220, 330, 260, 390 };
                const hit = (sixteenth * 7 + variant * 3) % 5 < 2;
                ph[0] += tone[sixteenth % 4] / sr;
                y = (if (hit) sine(ph[0]) * @exp(-ts * 25) else 0) + f1.run(rng.noise(), 9000, 0.7, sr).hp * 0.25 * @exp(-ts * 30);
            },
            9 => { // keys: EP-like partials on each beat, chord tones
                const ch = chords[(beat / 4 + variant + 1) % 4];
                var s: f32 = 0;
                for (0..3) |k| {
                    const hz = midiHz(ch[k] + 12);
                    ph[k] += hz / sr;
                    s += sine(ph[k]) * @exp(-tb * 3) + 0.4 * sine(ph[k] * 2) * @exp(-tb * 8) + 0.15 * sine(ph[k] * 3) * @exp(-tb * 14);
                }
                y = s * 0.3;
            },
            10 => { // strings: legato detuned saws, melody per beat, slow attack, tremolo
                const note = melody[(beat + variant * 3) % 16] - 12;
                var s: f32 = 0;
                for (0..4) |k| {
                    ph[k] += midiHz(note) * (1 + (@as(f32, @floatFromInt(k)) - 1.5) * 0.004) / sr;
                    s += saw(ph[k]);
                }
                y = f1.run(s * 0.2, 2200, 0.7, sr).lp * @min(1.0, tb * 4 + 0.3) * (0.85 + 0.15 * @sin(t * 2 * std.math.pi * 6));
            },
            else => { // bus: kick + bass + hats sub-mix
                const f = 45.0 + 150.0 * @exp(-tb * 30.0);
                ph[0] += f / sr;
                ph[1] += midiHz(bassline[(beat / 2) % 8]) / sr;
                y = sine(ph[0]) * @exp(-tb * 7) * 0.8 +
                    f1.run(saw(ph[1]), 500, 1, sr).lp * 0.5 * @exp(-te * 4) +
                    f2.run(rng.noise(), 8000, 0.7, sr).hp * 0.3 * @exp(-te * 60);
            },
        }
        o.* = y;
    }
    var peak: f32 = 1e-9;
    for (out) |x| peak = @max(peak, @abs(x));
    const g = 0.9 / peak;
    for (out) |*x| x.* *= g;
}

