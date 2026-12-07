//! Synthetic singer with exact ground truth, taken over from the R16 autotune experiment
//! (branch claude/r16-tune-shaper-5bd656, experiments/R16-autotune/src/main.zig, our own code):
//! source-filter voice with scoops, legato glides, vibrato, jitter/drift/shimmer, aspiration,
//! fricatives and breaths, optional white noise. Only `pub` was added.
const std = @import("std");
pub const FS: f64 = 48_000;
pub const gpa = std.heap.smp_allocator;
const PI = std.math.pi;

pub fn midiHz(m: f64) f64 {
    return 440 * std.math.pow(f64, 2, (m - 69) / 12);
}
pub fn cents(a: f64, b: f64) f64 {
    return 1200 * @log2(a / b);
}
/// Vowel formants (Hz, adult male, Peterson & Barney-like), bandwidths and relative gains.
pub const vowels = [_][4]f64{
    .{ 730, 1090, 2440, 3400 }, // a
    .{ 270, 2290, 3010, 3700 }, // i
    .{ 300, 870, 2240, 3300 }, // u
    .{ 530, 1840, 2480, 3500 }, // e
    .{ 570, 840, 2410, 3300 }, // o
};
const bws = [4]f64{ 70, 90, 130, 170 };
const fgain = [4]f64{ 1.0, 0.5, 0.25, 0.15 };

/// The voice's exact spectral envelope: source tilt × parallel formant resonances (peak 1 each).
pub fn envH(f: f64, F: *const [4]f64) f64 {
    var e: f64 = 0.004;
    for (0..4) |i| {
        const a = F[i] * F[i] - f * f;
        e += fgain[i] * bws[i] * F[i] / @sqrt(a * a + (bws[i] * f) * (bws[i] * f));
    }
    return e / (1.0 + f / 300.0);
}

pub const Gap = enum { none, silence, fricative, breath };
pub const Ev = struct {
    midi: f64,
    dur: f64,
    detune: f64 = 0, // cents, how far the singer is off
    vib: f64 = 0, // vibrato depth, cents
    vowel: u8 = 0,
    legato: bool = false, // glide from the previous note, no re-attack
    gap: Gap = .none,
    gap_s: f64 = 0,
};

pub const Song = struct {
    x: []f32,
    f0: []f32, // truth, Hz; 0 = unvoiced
    note: []f32, // intended MIDI note; 0 = none
    since: []f32, // s since the note began
    until: []f32, // s until the note ends
    formants: [4]f64 = vowels[0], // for single-vowel material
};

pub const Style = struct { clean: bool = false, fscale: f64 = 1, transpose: f64 = 0, seed: u64 = 1, snr_db: ?f64 = null };

fn onePole(fc: f64) f64 {
    return @exp(-2 * PI * fc / FS);
}

pub fn synth(evs: []const Ev, st: Style) !Song {
    var total: f64 = 0.3;
    for (evs) |e| total += e.gap_s + e.dur;
    const n: usize = @intFromFloat(total * FS);
    var s: Song = .{
        .x = try gpa.alloc(f32, n),
        .f0 = try gpa.alloc(f32, n),
        .note = try gpa.alloc(f32, n),
        .since = try gpa.alloc(f32, n),
        .until = try gpa.alloc(f32, n),
    };
    @memset(s.x, 0);
    @memset(s.f0, 0);
    @memset(s.note, 0);
    @memset(s.since, 0);
    @memset(s.until, 0);
    var prng = std.Random.DefaultPrng.init(st.seed);
    const rnd = prng.random();
    const a_j = onePole(25);
    const a_d = onePole(0.7);
    const a_s = onePole(20);
    var jit: f64 = 0;
    var drift: f64 = 0;
    var shim: f64 = 0;
    var phi: f64 = 0;
    var harm: [400]f64 = undefined;
    var nh: usize = 0;
    var asp_prev: f64 = 0;
    const NoiseSeg = struct { start: usize, len: usize, kind: Gap };
    var noise: std.ArrayList(NoiseSeg) = .empty;
    defer noise.deinit(gpa);

    var i: usize = @intFromFloat(0.1 * FS);
    var prev_vowel: [4]f64 = vowels[0];
    var prev_midi: f64 = 0;
    for (evs, 0..) |e, k| {
        const glen: usize = @intFromFloat(e.gap_s * FS);
        if (e.gap == .fricative or e.gap == .breath) try noise.append(gpa, .{ .start = i, .len = glen, .kind = e.gap });
        i += glen;
        const len: usize = @intFromFloat(e.dur * FS);
        const next_legato = k + 1 < evs.len and evs[k + 1].legato and evs[k + 1].gap == .none;
        const legato = e.legato and e.gap == .none and prev_midi > 0;
        var V: [4]f64 = undefined;
        for (0..4) |q| V[q] = vowels[e.vowel][q] * st.fscale;
        const midi = e.midi + st.transpose;
        const vib_ph = rnd.float(f64) * 2 * PI;
        for (0..len) |j| {
            if (i + j >= n) break;
            const ts = @as(f64, @floatFromInt(j)) / FS;
            var c = e.detune;
            if (!st.clean) {
                if (legato) c += (prev_midi - midi) * 100 * @exp(-ts / 0.035) else c += -70 * @exp(-ts / 0.05);
                jit = a_j * jit + (1 - a_j) * rnd.floatNorm(f64) * 124;
                drift = a_d * drift + (1 - a_d) * rnd.floatNorm(f64) * 1773;
                shim = a_s * shim + (1 - a_s) * rnd.floatNorm(f64) * 11;
                c += jit + drift;
            }
            const vd = e.vib * std.math.clamp((ts - 0.25) / 0.3, 0, 1);
            c += vd * @sin(2 * PI * 5.6 * ts + vib_ph);
            const f0 = midiHz(midi + c / 100);
            var ae: f64 = 1;
            if (!legato) ae = @min(ae, ts / 0.02);
            if (!next_legato) ae = @min(ae, (e.dur - ts) / 0.03);
            ae = std.math.clamp(ae, 0, 1);
            if (!st.clean) ae *= std.math.pow(f64, 10, shim / 20);
            // formants glide from the previous vowel over 80 ms on legato
            var F: [4]f64 = V;
            if (legato) {
                const g = std.math.clamp(ts / 0.08, 0, 1);
                for (0..4) |q| F[q] = prev_vowel[q] + (V[q] - prev_vowel[q]) * g;
            }
            if (j % 16 == 0) {
                nh = @min(harm.len, @as(usize, @intFromFloat(16_000 / f0)));
                for (0..nh) |h| harm[h] = envH(@as(f64, @floatFromInt(h + 1)) * f0, &F);
            }
            phi += 2 * PI * f0 / FS;
            if (phi > 2 * PI) phi -= 2 * PI;
            var y: f64 = 0;
            for (0..nh) |h| y += harm[h] * @sin(@as(f64, @floatFromInt(h + 1)) * phi);
            if (!st.clean) {
                const w = rnd.floatNorm(f64) * (0.6 + 0.4 * @cos(phi));
                y += 0.03 * (w - asp_prev);
                asp_prev = w;
            }
            s.x[i + j] = @floatCast(y * ae);
            s.f0[i + j] = if (ae > 0.25) @floatCast(f0) else 0;
            s.note[i + j] = @floatCast(midi);
            s.since[i + j] = @floatCast(ts);
            s.until[i + j] = @floatCast(e.dur - ts);
        }
        i += len;
        prev_vowel = V;
        prev_midi = midi;
        s.formants = V;
    }
    // normalise the voice to peak 0.5, then add consonants / breaths / noise
    var peak: f32 = 0;
    for (s.x) |v| peak = @max(peak, @abs(v));
    if (peak > 0) for (s.x) |*v| {
        v.* *= 0.5 / peak;
    };
    var vrms: f64 = 0;
    var vn: usize = 0;
    for (s.x, s.f0) |v, f| if (f > 0) {
        vrms += v * v;
        vn += 1;
    };
    vrms = @sqrt(vrms / @as(f64, @floatFromInt(@max(vn, 1))));
    for (noise.items) |seg| {
        // band-pass biquad (RBJ), fricative ~6.5 kHz, breath ~1.5 kHz broad
        const fc: f64 = if (seg.kind == .fricative) 6500 else 1500;
        const q: f64 = if (seg.kind == .fricative) 1.5 else 0.5;
        const lvl: f64 = if (seg.kind == .fricative) 0.35 * vrms else 0.05 * vrms;
        const w0 = 2 * PI * fc / FS;
        const al = @sin(w0) / (2 * q);
        const b0 = al / (1 + al);
        const a1 = -2 * @cos(w0) / (1 + al);
        const a2 = (1 - al) / (1 + al);
        var x1: f64 = 0;
        var x2: f64 = 0;
        var y1: f64 = 0;
        var y2: f64 = 0;
        for (0..seg.len) |j| {
            if (seg.start + j >= n) break;
            const ts = @as(f64, @floatFromInt(j)) / FS;
            const env = std.math.clamp(@min(ts, @as(f64, @floatFromInt(seg.len - j)) / FS) / 0.01, 0, 1);
            const w = rnd.floatNorm(f64);
            const y = b0 * w - b0 * x2 - a1 * y1 - a2 * y2;
            x2 = x1;
            x1 = w;
            y2 = y1;
            y1 = y;
            s.x[seg.start + j] += @floatCast(y * lvl * 3 * env);
        }
    }
    if (st.snr_db) |snr| {
        const nl = vrms * std.math.pow(f64, 10, -snr / 20);
        for (s.x) |*v| v.* += @floatCast(rnd.floatNorm(f64) * nl);
    }
    return s;
}

/// A phrase in A minor, around A2–E4: scoops, legato glides, vibrato, consonants, breaths,
/// detuned notes (−30…+25 c), and one note (F2, 87 Hz) below the low-latency detector's range.
pub const phrase = [_]Ev{
    .{ .midi = 57, .dur = 0.45, .detune = -25, .vowel = 0, .gap = .breath, .gap_s = 0.35 },
    .{ .midi = 60, .dur = 0.30, .detune = 18, .vowel = 0, .legato = true },
    .{ .midi = 59, .dur = 0.30, .detune = -12, .vowel = 3, .legato = true },
    .{ .midi = 57, .dur = 0.90, .detune = 8, .vib = 45, .vowel = 4, .legato = true },
    .{ .midi = 55, .dur = 0.40, .detune = -30, .vowel = 1, .gap = .fricative, .gap_s = 0.12 },
    .{ .midi = 52, .dur = 0.35, .detune = 20, .vowel = 2, .legato = true },
    .{ .midi = 53, .dur = 0.60, .detune = -15, .vib = 30, .vowel = 0, .gap = .silence, .gap_s = 0.25 },
    .{ .midi = 45, .dur = 0.50, .detune = 10, .vowel = 4, .gap = .fricative, .gap_s = 0.10 },
    .{ .midi = 41, .dur = 0.50, .detune = -20, .vowel = 0, .legato = true },
    .{ .midi = 48, .dur = 0.40, .detune = 25, .vowel = 3, .gap = .breath, .gap_s = 0.30 },
    .{ .midi = 50, .dur = 0.30, .detune = -10, .vowel = 1, .legato = true },
    .{ .midi = 52, .dur = 1.20, .detune = 5, .vib = 60, .vowel = 0, .legato = true },
};
