//! D49 clip view modes, data side: real audio → per-slice analysis computed once at load.
//!
//! Clips reference audio *assets* (like files in a DAW) plus a start offset. Assets are either
//! synthesised here per track type (kick sweep, filtered-noise snare/hats, low saw bass, chord pad,
//! lead, formant "vox", FX riser, …) or loaded from WAVs (`--audio DIR`).
//!
//! Analysis per slice (HOP = 256 samples, 2048-point Hann FFT centred on the slice):
//!   peak, RMS, spectral centroid (log-Hz position), low/mid/high band amplitudes
//!   (<250 Hz, 250–4k, >4k; they partition the peak by energy share), and a 64-bin log-frequency
//!   magnitude column (30 Hz–16 kHz, −80..0 dBFS → 0..255) for the spectrogram.
//! Multi-resolution: level k merges 2^k level-0 slices (max peak, power-mean RMS/bands,
//! energy-weighted centroid, mean spectrum), so any zoom reads ≈ one slice per pixel.
//! Packed for the GPU: summary = 2 u32/slice, spectrum = 16 u32/slice (two storage buffers).
const std = @import("std");
const cz = @import("c.zig");
const c = cz.c;

pub const HOP = 256;
pub const NFFT = 2048;
pub const BINS = 64;
pub const F_LO: f32 = 30;
pub const F_HI: f32 = 16000;
pub const MAX_LEVELS = 16;
pub const BPM: f32 = 120;
pub const SYNTH_SR: u32 = 48000;
pub const SYNTH_BEATS: u32 = 16; // 4 bars → 8 s loops
pub const VARIANTS: u32 = 3;
pub const KINDS = [_][]const u8{ "Kick", "Snare", "Hats", "Bass", "Pad", "Lead", "Vox", "FX", "Perc", "Keys", "Strings", "Bus" };

pub const Asset = struct {
    name: [48]u8 = undefined,
    name_len: usize = 0,
    sr: u32,
    frames: u32,
    levels: u32 = 0,
    level_base: [MAX_LEVELS]u32 = .{0} ** MAX_LEVELS, // slice index into Library.summary/spectrum
    level_len: [MAX_LEVELS]u32 = .{0} ** MAX_LEVELS,
    /// level-0 slices per beat at BPM (depends on the asset's sample rate)
    pub fn slicesPerBeat(a: *const Asset) f32 {
        return @as(f32, @floatFromInt(a.sr)) * 60.0 / BPM / HOP;
    }
};

pub const Library = struct {
    assets: []Asset,
    summary: []u32, // 2 per slice
    spectrum: []u32, // 16 per slice
    total_slices: u32,
    audio_seconds: f64,
    synth_ms: f64,
    analysis_ms: f64,
    threads: u32,
    from_wav: bool,

    pub fn gpuBytes(l: *const Library) usize {
        return l.summary.len * 4 + l.spectrum.len * 4;
    }
};

/// Position of a frequency on the log axis F_LO..F_HI, 0..1.
pub fn logPos(f: f32) f32 {
    return std.math.clamp((@log(f) - @log(F_LO)) / (@log(F_HI) - @log(F_LO)), 0, 1);
}

// --------------------------------------------------------------------------- synthesis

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

fn synth(kind: usize, variant: u32, out: []f32, sr_u: u32) void {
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

// --------------------------------------------------------------------------- WAV loading

fn rd16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
fn rd32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}

/// PCM 16/24/32-bit int or 32-bit float, any channel count (mixed to mono).
fn decodeWav(alloc: std.mem.Allocator, b: []const u8) !struct { samples: []f32, sr: u32 } {
    if (b.len < 44 or !std.mem.eql(u8, b[0..4], "RIFF") or !std.mem.eql(u8, b[8..12], "WAVE")) return error.NotWav;
    var o: usize = 12;
    var fmt_tag: u16 = 0;
    var ch: u16 = 0;
    var sr: u32 = 0;
    var bits: u16 = 0;
    while (o + 8 <= b.len) {
        const id = b[o..][0..4];
        const sz = rd32(b, o + 4);
        const body = o + 8;
        if (std.mem.eql(u8, id, "fmt ")) {
            fmt_tag = rd16(b, body);
            ch = rd16(b, body + 2);
            sr = rd32(b, body + 4);
            bits = rd16(b, body + 14);
            if (fmt_tag == 0xFFFE and sz >= 26) fmt_tag = rd16(b, body + 24); // WAVE_FORMAT_EXTENSIBLE subformat
        } else if (std.mem.eql(u8, id, "data")) {
            const end = @min(b.len, body + sz);
            const bps: usize = bits / 8;
            if (ch == 0 or bps == 0) return error.BadFormat;
            const frames = (end - body) / (bps * ch);
            const out = try alloc.alloc(f32, frames);
            for (0..frames) |f| {
                var acc: f32 = 0;
                for (0..ch) |k| {
                    const p = body + (f * ch + k) * bps;
                    acc += switch (bits) {
                        16 => @as(f32, @floatFromInt(@as(i16, @bitCast(rd16(b, p))))) / 32768.0,
                        24 => @as(f32, @floatFromInt(@as(i32, @bitCast(@as(u32, b[p]) << 8 | @as(u32, b[p + 1]) << 16 | @as(u32, b[p + 2]) << 24)) >> 8)) / 8388608.0,
                        32 => if (fmt_tag == 3) @as(f32, @bitCast(rd32(b, p))) else @as(f32, @floatFromInt(@as(i32, @bitCast(rd32(b, p))))) / 2147483648.0,
                        else => 0,
                    };
                }
                out[f] = acc / @as(f32, @floatFromInt(ch));
            }
            return .{ .samples = out, .sr = sr };
        }
        o = body + sz + (sz & 1);
    }
    return error.NoData;
}

// --------------------------------------------------------------------------- FFT + analysis

const Fft = struct {
    cos_t: [NFFT / 2]f32,
    sin_t: [NFFT / 2]f32,
    rev: [NFFT]u16,
    win: [NFFT]f32,
    fn init() Fft {
        var f: Fft = undefined;
        for (0..NFFT / 2) |i| {
            const a = -2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / NFFT;
            f.cos_t[i] = @cos(a);
            f.sin_t[i] = @sin(a);
        }
        const bits = std.math.log2_int(usize, NFFT);
        for (0..NFFT) |i| f.rev[i] = @intCast(@bitReverse(@as(u16, @intCast(i))) >> @intCast(16 - bits));
        for (0..NFFT) |i| f.win[i] = 0.5 - 0.5 * @cos(2 * std.math.pi * @as(f32, @floatFromInt(i)) / NFFT);
        return f;
    }
    /// In-place iterative radix-2 complex FFT.
    fn run(f: *const Fft, re: *[NFFT]f32, im: *[NFFT]f32) void {
        for (0..NFFT) |i| {
            const j = f.rev[i];
            if (j > i) {
                std.mem.swap(f32, &re[i], &re[j]);
                std.mem.swap(f32, &im[i], &im[j]);
            }
        }
        var size: usize = 2;
        while (size <= NFFT) : (size *= 2) {
            const half = size / 2;
            const step = NFFT / size;
            var start: usize = 0;
            while (start < NFFT) : (start += size) {
                for (0..half) |k| {
                    const wr = f.cos_t[k * step];
                    const wi = f.sin_t[k * step];
                    const a = start + k;
                    const b = a + half;
                    const tr = re[b] * wr - im[b] * wi;
                    const ti = re[b] * wi + im[b] * wr;
                    re[b] = re[a] - tr;
                    im[b] = im[a] - ti;
                    re[a] += tr;
                    im[a] += ti;
                }
            }
        }
    }
};

const Slice = struct { peak: u8, rms: u8, cent: u8, lo: u8, mid: u8, hi: u8, spec: [BINS]u8 };

fn q8(x: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(x * 255.0), 0, 255));
}

fn analyse(fft: *const Fft, x: []const f32, sr_u: u32, out: []Slice) void {
    const sr: f32 = @floatFromInt(sr_u);
    var re: [NFFT]f32 = undefined;
    var im: [NFFT]f32 = undefined;
    // log-bin edges in FFT-bin units
    var edge: [BINS + 1]f32 = undefined;
    for (0..BINS + 1) |j| edge[j] = F_LO * std.math.pow(f32, F_HI / F_LO, @as(f32, @floatFromInt(j)) / BINS) * NFFT / sr;
    const norm = 4.0 / @as(f32, NFFT); // full-scale sine → magnitude 1 with a Hann window
    const len = x.len;
    for (out, 0..) |*s, i| {
        const h0 = i * HOP;
        var peak: f32 = 0;
        var e: f32 = 0;
        for (0..HOP) |k| {
            const v = x[(h0 + k) % len];
            peak = @max(peak, @abs(v));
            e += v * v;
        }
        const rms = @sqrt(e / HOP);
        const start = h0 + len * 4 + HOP / 2 - NFFT / 2; // centred, wrapped (assets loop)
        for (0..NFFT) |k| {
            re[k] = x[(start + k) % len] * fft.win[k];
            im[k] = 0;
        }
        fft.run(&re, &im);
        var p_lo: f32 = 0;
        var p_mid: f32 = 0;
        var p_hi: f32 = 0;
        var cw: f32 = 0;
        var cm: f32 = 0;
        var pw: [NFFT / 2]f32 = undefined;
        for (1..NFFT / 2) |k| {
            const p = (re[k] * re[k] + im[k] * im[k]) * norm * norm;
            pw[k] = p;
            const f = @as(f32, @floatFromInt(k)) * sr / NFFT;
            if (f < 250) p_lo += p else if (f < 4000) p_mid += p else p_hi += p;
            if (f >= F_LO and f <= F_HI) {
                const m = @sqrt(p);
                cw += m * f;
                cm += m;
            }
        }
        pw[0] = pw[1];
        const ptot = p_lo + p_mid + p_hi + 1e-20;
        s.peak = q8(peak);
        s.rms = q8(rms);
        s.cent = q8(if (cm > 1e-12) logPos(cw / cm) else 0);
        s.lo = q8(peak * @sqrt(p_lo / ptot));
        s.mid = q8(peak * @sqrt(p_mid / ptot));
        s.hi = q8(peak * @sqrt(p_hi / ptot));
        for (0..BINS) |j| {
            const a = edge[j];
            const b = edge[j + 1];
            var acc: f32 = 0;
            var n: f32 = 0;
            var k: usize = @intFromFloat(@ceil(a));
            while (@as(f32, @floatFromInt(k)) < b and k < NFFT / 2) : (k += 1) {
                acc += pw[k];
                n += 1;
            }
            if (n == 0) { // band narrower than a bin: interpolate
                const cpos = (a + b) / 2;
                const k0: usize = @min(NFFT / 2 - 2, @as(usize, @intFromFloat(@floor(cpos))));
                const fr = cpos - @as(f32, @floatFromInt(k0));
                acc = pw[@max(1, k0)] * (1 - fr) + pw[k0 + 1] * fr;
                n = 1;
            }
            const db = 10.0 * @log10(acc / n + 1e-12);
            s.spec[j] = q8((db + 80.0) / 80.0);
        }
    }
}

fn merge(a: Slice, b: ?Slice) Slice {
    const bb = b orelse return a;
    var o: Slice = undefined;
    const fa: f32 = @floatFromInt(a.rms);
    const fb: f32 = @floatFromInt(bb.rms);
    const ea = fa * fa + 1;
    const eb = fb * fb + 1;
    const pm = struct {
        fn f(x: u8, y: u8) u8 {
            const xf: f32 = @floatFromInt(x);
            const yf: f32 = @floatFromInt(y);
            return @intFromFloat(@round(@sqrt((xf * xf + yf * yf) / 2)));
        }
    };
    o.peak = @max(a.peak, bb.peak);
    o.rms = pm.f(a.rms, bb.rms);
    o.cent = @intFromFloat(@round((@as(f32, @floatFromInt(a.cent)) * ea + @as(f32, @floatFromInt(bb.cent)) * eb) / (ea + eb)));
    o.lo = @max(a.lo, bb.lo);
    o.mid = @max(a.mid, bb.mid);
    o.hi = @max(a.hi, bb.hi);
    for (0..BINS) |j| o.spec[j] = @intCast((@as(u16, a.spec[j]) + bb.spec[j] + 1) / 2);
    return o;
}

const Job = struct {
    fft: *const Fft,
    samples: []const f32,
    sr: u32,
    out: []Slice,
    fn run(j: *Job) void {
        analyse(j.fft, j.samples, j.sr, j.out);
    }
};

fn runJobs(jobs: []Job, nthreads: u32) u32 {
    // simple static partition over std.Thread; falls back to serial on spawn failure
    const Worker = struct {
        fn work(js: []Job, first: usize, stride: usize) void {
            var i = first;
            while (i < js.len) : (i += stride) js[i].run();
        }
    };
    var threads: [32]?std.Thread = .{null} ** 32;
    const n = @min(nthreads, 32);
    var spawned: u32 = 0;
    for (1..n) |t| {
        threads[t] = std.Thread.spawn(.{}, Worker.work, .{ jobs, t, n }) catch null;
        if (threads[t] != null) spawned += 1;
    }
    Worker.work(jobs, 0, n);
    for (1..n) |t| if (threads[t]) |th| th.join();
    // any partition whose thread failed to spawn
    for (1..n) |t| if (threads[t] == null) Worker.work(jobs, t, n);
    return spawned + 1;
}

/// Build the asset library: synthesise (or load WAVs), analyse, build the pyramid, pack for the GPU.
pub fn buildLibrary(alloc: std.mem.Allocator, wav_dir: ?[*:0]const u8) !Library {
    const t0 = cz.nowNs();
    var raw = try alloc.alloc([]f32, 512);
    var srs = try alloc.alloc(u32, 512);
    var assets = try alloc.alloc(Asset, 512);
    var n_assets: usize = 0;
    var from_wav = false;
    if (wav_dir) |dir| {
        const d = c.opendir(dir);
        if (d != null) {
            defer _ = c.closedir(d);
            var names: [512][256]u8 = undefined;
            var nn: usize = 0;
            while (c.readdir(d)) |ent| {
                const nm = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.*.d_name)), 0);
                if (nm.len < 5 or nn >= 512 or nm.len > 250) continue;
                if (!std.ascii.eqlIgnoreCase(nm[nm.len - 4 ..], ".wav")) continue;
                @memset(&names[nn], 0);
                @memcpy(names[nn][0..nm.len], nm);
                nn += 1;
            }
            std.mem.sort([256]u8, names[0..nn], {}, struct {
                fn lt(_: void, a: [256]u8, b: [256]u8) bool {
                    return std.mem.order(u8, std.mem.sliceTo(&a, 0), std.mem.sliceTo(&b, 0)) == .lt;
                }
            }.lt);
            for (names[0..nn]) |*nmb| {
                const nm = std.mem.sliceTo(nmb, 0);
                var pb: [1024]u8 = undefined;
                const path = std.fmt.bufPrintZ(&pb, "{s}/{s}", .{ std.mem.span(dir), nm }) catch continue;
                const bytes = cz.readFile(alloc, path.ptr) catch continue;
                defer alloc.free(bytes);
                const w = decodeWav(alloc, bytes) catch |err| {
                    std.debug.print("skip {s}: {s}\n", .{ nm, @errorName(err) });
                    continue;
                };
                if (w.samples.len < NFFT) continue;
                raw[n_assets] = w.samples;
                srs[n_assets] = w.sr;
                assets[n_assets] = .{ .sr = w.sr, .frames = @intCast(w.samples.len) };
                const l = @min(nm.len, 48);
                @memcpy(assets[n_assets].name[0..l], nm[0..l]);
                assets[n_assets].name_len = l;
                n_assets += 1;
            }
            from_wav = n_assets > 0;
        }
        if (!from_wav) std.debug.print("--audio: no readable WAVs in {s}, synthesising instead\n", .{dir});
    }
    if (!from_wav) {
        const frames: u32 = @intFromFloat(@as(f32, @floatFromInt(SYNTH_SR)) * 60.0 / BPM * SYNTH_BEATS);
        for (KINDS, 0..) |kname, k| {
            for (0..VARIANTS) |v| {
                const buf = try alloc.alloc(f32, frames);
                synth(k, @intCast(v), buf, SYNTH_SR);
                raw[n_assets] = buf;
                srs[n_assets] = SYNTH_SR;
                assets[n_assets] = .{ .sr = SYNTH_SR, .frames = frames };
                const nm = std.fmt.bufPrint(&assets[n_assets].name, "{s} {d}", .{ kname, v + 1 }) catch "";
                assets[n_assets].name_len = nm.len;
                n_assets += 1;
            }
        }
    }
    const t1 = cz.nowNs();

    // level-0 analysis, one job per asset, across cores
    const fft = try alloc.create(Fft);
    fft.* = Fft.init();
    var l0 = try alloc.alloc([]Slice, n_assets);
    var jobs = try alloc.alloc(Job, n_assets);
    var audio_s: f64 = 0;
    for (0..n_assets) |i| {
        const ns = (raw[i].len + HOP - 1) / HOP;
        l0[i] = try alloc.alloc(Slice, ns);
        jobs[i] = .{ .fft = fft, .samples = raw[i], .sr = srs[i], .out = l0[i] };
        audio_s += @as(f64, @floatFromInt(raw[i].len)) / @as(f64, @floatFromInt(srs[i]));
    }
    const ncpu: u32 = @intCast(@min(16, std.Thread.getCpuCount() catch 1));
    const used = runJobs(jobs, ncpu);

    // pyramid + packing
    var total: usize = 0;
    for (0..n_assets) |i| {
        var n = l0[i].len;
        var lv: u32 = 0;
        while (lv < MAX_LEVELS) : (lv += 1) {
            total += n;
            if (n == 1) break;
            n = (n + 1) / 2;
        }
    }
    const summary = try alloc.alloc(u32, total * 2);
    const spectrum = try alloc.alloc(u32, total * 16);
    var base: u32 = 0;
    for (0..n_assets) |i| {
        var cur = l0[i];
        var lv: u32 = 0;
        while (lv < MAX_LEVELS) : (lv += 1) {
            assets[i].level_base[lv] = base;
            assets[i].level_len[lv] = @intCast(cur.len);
            for (cur, 0..) |s, k| {
                const idx = base + k;
                summary[idx * 2] = @as(u32, s.peak) | (@as(u32, s.rms) << 8) | (@as(u32, s.cent) << 16);
                summary[idx * 2 + 1] = @as(u32, s.lo) | (@as(u32, s.mid) << 8) | (@as(u32, s.hi) << 16);
                for (0..16) |w| spectrum[idx * 16 + w] = std.mem.readInt(u32, s.spec[w * 4 ..][0..4], .little);
            }
            base += @intCast(cur.len);
            assets[i].levels = lv + 1;
            if (cur.len == 1) break;
            const next = try alloc.alloc(Slice, (cur.len + 1) / 2);
            for (next, 0..) |*o, k| o.* = merge(cur[k * 2], if (k * 2 + 1 < cur.len) cur[k * 2 + 1] else null);
            if (lv > 0) alloc.free(cur);
            cur = next;
        }
        if (cur.ptr != l0[i].ptr) alloc.free(cur);
        alloc.free(l0[i]);
        alloc.free(raw[i]); // the UI keeps only summaries
    }
    const t2 = cz.nowNs();
    return .{
        .assets = assets[0..n_assets],
        .summary = summary,
        .spectrum = spectrum,
        .total_slices = base,
        .audio_seconds = audio_s,
        .synth_ms = @as(f64, @floatFromInt(t1 - t0)) / 1e6,
        .analysis_ms = @as(f64, @floatFromInt(t2 - t1)) / 1e6,
        .threads = used,
        .from_wav = from_wav,
    };
}
