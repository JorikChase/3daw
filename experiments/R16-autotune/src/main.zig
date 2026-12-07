//! R16 autotune experiment (docs/research/R16-tune-shaper.md §A5).
//!
//! Compares the M5 Tune device's building blocks with alternatives, offline:
//!   detection  : our realtime pYIN (forward HMM)  vs  offline pYIN (Viterbi over the same
//!                candidates, = the graphical-editor path)  vs  plain YIN (no HMM)  vs  a
//!                low-latency YIN (fmin 100 Hz, short window)
//!   correction : Tune (A minor, speed 0 / 40 ms) on a synthetic singer, output pitch vs the
//!                intended notes
//!   shifting   : Tune TD-PSOLA (formant 1 / 0)  vs  phase vocoder + resample (identity phase
//!                locking, Laroche & Dolson 1999) with no / cepstral / true-envelope
//!                (Röbel & Rodet 2005) formant correction; harmonic amplitudes are compared
//!                with the synthetic voice's exact spectral envelope
//!   real-ish   : macOS TTS voices (fixtures/, see gen_fixtures.sh), no ground truth:
//!                detector agreement, octave glitches, how "on the grid" hard-tune output is
//! All code here is written for this experiment from the cited papers; nothing is copied.
const std = @import("std");
const dsp = @import("dsp");
const wav = @import("wav");
const opts = @import("opts");
const pyin = dsp.pyin;
const tune = dsp.tune;
const fft = dsp.fft;
const stretch = dsp.stretch;
const Io = std.Io;
const testing = std.testing;

const FS: f64 = 48_000;
const gpa = std.heap.smp_allocator;
const PI = std.math.pi;

// ---------------------------------------------------------------- output

var out: std.ArrayList(u8) = .empty;
fn say(comptime f: []const u8, a: anytype) void {
    const s = std.fmt.allocPrint(gpa, f, a) catch return;
    defer gpa.free(s);
    out.appendSlice(gpa, s) catch {};
    std.debug.print("{s}", .{s});
}

fn now() Io.Timestamp {
    return Io.Clock.awake.now(testing.io);
}
fn msSince(t0: Io.Timestamp) f64 {
    const ns: i96 = t0.durationTo(now()).nanoseconds;
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn midiHz(m: f64) f64 {
    return 440 * std.math.pow(f64, 2, (m - 69) / 12);
}
fn cents(a: f64, b: f64) f64 {
    return 1200 * @log2(a / b);
}

fn writeWav(name: []const u8, x: []const f32) void {
    const dir = std.fmt.allocPrint(gpa, "{s}/zig-out/listen", .{opts.root}) catch return;
    Io.Dir.cwd().createDirPath(testing.io, dir) catch return;
    const path = std.fmt.allocPrint(gpa, "{s}/{s}.wav", .{ dir, name }) catch return;
    const bytes = wav.write(gpa, &.{x}, 48000, .pcm24) catch return;
    Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes }) catch return;
}

// ---------------------------------------------------------------- synthetic singer

/// Vowel formants (Hz, adult male, Peterson & Barney-like), bandwidths and relative gains.
const vowels = [_][4]f64{
    .{ 730, 1090, 2440, 3400 }, // a
    .{ 270, 2290, 3010, 3700 }, // i
    .{ 300, 870, 2240, 3300 }, // u
    .{ 530, 1840, 2480, 3500 }, // e
    .{ 570, 840, 2410, 3300 }, // o
};
const bws = [4]f64{ 70, 90, 130, 170 };
const fgain = [4]f64{ 1.0, 0.5, 0.25, 0.15 };

/// The voice's exact spectral envelope: source tilt × parallel formant resonances (peak 1 each).
fn envH(f: f64, F: *const [4]f64) f64 {
    var e: f64 = 0.004;
    for (0..4) |i| {
        const a = F[i] * F[i] - f * f;
        e += fgain[i] * bws[i] * F[i] / @sqrt(a * a + (bws[i] * f) * (bws[i] * f));
    }
    return e / (1.0 + f / 300.0);
}

const Gap = enum { none, silence, fricative, breath };
const Ev = struct {
    midi: f64,
    dur: f64,
    detune: f64 = 0, // cents, how far the singer is off
    vib: f64 = 0, // vibrato depth, cents
    vowel: u8 = 0,
    legato: bool = false, // glide from the previous note, no re-attack
    gap: Gap = .none,
    gap_s: f64 = 0,
};

const Song = struct {
    x: []f32,
    f0: []f32, // truth, Hz; 0 = unvoiced
    note: []f32, // intended MIDI note; 0 = none
    since: []f32, // s since the note began
    until: []f32, // s until the note ends
    formants: [4]f64 = vowels[0], // for single-vowel material
};

const Style = struct { clean: bool = false, fscale: f64 = 1, transpose: f64 = 0, seed: u64 = 1, snr_db: ?f64 = null };

fn onePole(fc: f64) f64 {
    return @exp(-2 * PI * fc / FS);
}

fn synth(evs: []const Ev, st: Style) !Song {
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
const phrase = [_]Ev{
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

// ---------------------------------------------------------------- detectors

const Fr = struct { center: i64, avail: i64, f0: f64, voiced: bool };
const CandRec = struct { n: u8, c: [32]pyin.Candidate, count: i64 };

const PyinOut = struct { rt: []Fr, recs: []CandRec, det: *pyin.Detector, ms: f64 };

fn runPyin(x: []const f32) !PyinOut {
    const d = try gpa.create(pyin.Detector);
    d.init(FS);
    var rt: std.ArrayList(Fr) = .empty;
    var recs: std.ArrayList(CandRec) = .empty;
    const t0 = now();
    for (x) |v| {
        if (d.push(v)) {
            try rt.append(gpa, .{ .center = d.last.center, .avail = d.count, .f0 = d.last.f0, .voiced = d.last.voiced });
            var r: CandRec = .{ .n = @intCast(d.n_cands), .c = undefined, .count = d.count };
            @memcpy(r.c[0..d.n_cands], d.cands[0..d.n_cands]);
            try recs.append(gpa, r);
        }
    }
    const ms = msSince(t0);
    return .{ .rt = rt.items, .recs = recs.items, .det = d, .ms = ms };
}

/// Offline pYIN: Viterbi over the realtime detector's candidates with the same HMM
/// (5 bins/semitone, triangular ±25-bin transitions, voicing switch 0.01, yin-trust 0.5).
fn viterbi(d: *const pyin.Detector, recs: []const CandRec) ![]Fr {
    const nb = d.n_bins;
    const ns = 2 * nb;
    const tw: usize = 25;
    const ps: f32 = 0.01;
    const T = recs.len;
    const bp = try gpa.alloc(u16, T * ns);
    defer gpa.free(bp);
    var delta = try gpa.alloc(f32, ns);
    var nd = try gpa.alloc(f32, ns);
    const obs = try gpa.alloc(f32, ns);
    var ltri: [2 * 25 + 1]f32 = undefined;
    for (&ltri, 0..) |*v, i| v.* = @log(d.tri[i]);
    const lsame = @log(1 - ps);
    const lsw = @log(ps);
    const Obs = struct {
        fn fill(dd: *const pyin.Detector, r: *const CandRec, o: []f32) void {
            const n_b = dd.n_bins;
            @memset(o[0..n_b], 0);
            var mass: f32 = 0;
            for (r.c[0..r.n]) |c| {
                const x = 60 * @log2(@as(f64, c.f0) / dd.fmin);
                const b = @round(x);
                if (b < 0 or b >= @as(f64, @floatFromInt(n_b))) continue;
                o[@intFromFloat(b)] += c.p * 0.5;
                mass += c.p;
            }
            const unv = (1 - 0.5 * mass) / @as(f32, @floatFromInt(n_b));
            @memset(o[n_b .. 2 * n_b], unv);
            for (o[0 .. 2 * n_b]) |*v| v.* = @log(@max(v.*, 1e-30));
        }
    };
    Obs.fill(d, &recs[0], obs);
    for (delta, obs) |*v, o| v.* = o - @log(@as(f32, @floatFromInt(ns)));
    for (1..T) |t| {
        Obs.fill(d, &recs[t], obs);
        for (0..2) |dst| for (0..nb) |j| {
            var best: f32 = -std.math.inf(f32);
            var arg: usize = 0;
            const lo = if (j >= tw) j - tw else 0;
            const hi = @min(nb - 1, j + tw);
            for (0..2) |src| {
                const lv = if (src == dst) lsame else lsw;
                for (lo..hi + 1) |i| {
                    const v = delta[src * nb + i] + ltri[i + tw - j] + lv;
                    if (v > best) {
                        best = v;
                        arg = src * nb + i;
                    }
                }
            }
            nd[dst * nb + j] = best + obs[dst * nb + j];
            bp[t * ns + dst * nb + j] = @intCast(arg);
        };
        std.mem.swap([]f32, &delta, &nd);
    }
    var st: usize = 0;
    for (0..ns) |s| if (delta[s] > delta[st]) {
        st = s;
    };
    const frs = try gpa.alloc(Fr, T);
    var t: usize = T;
    while (t > 0) {
        t -= 1;
        const r = &recs[t];
        var fr: Fr = .{ .center = 0, .avail = std.math.maxInt(i64), .f0 = 0, .voiced = st < nb };
        if (fr.voiced) {
            const hz = d.fmin * std.math.pow(f64, 2, @as(f64, @floatFromInt(st)) / 60);
            fr.f0 = hz;
            var bd: f64 = 1;
            for (r.c[0..r.n]) |c| {
                const dist = @abs(12 * @log2(@as(f64, c.f0) / hz));
                if (dist < bd) {
                    bd = dist;
                    fr.f0 = c.f0;
                }
            }
        }
        const tau = if (fr.f0 > 0) FS / fr.f0 else @as(f64, @floatFromInt(d.tau_max));
        fr.center = r.count - @as(i64, @intFromFloat(@round(d.centerLag(tau))));
        frs[t] = fr;
        if (t > 0) st = bp[t * ns + st];
    }
    return frs;
}

/// Plain YIN (de Cheveigné & Kawahara 2002), causal, absolute threshold, no HMM: voiced when
/// d' dips below `thr`. Direct difference function (O(W·τmax)), so not timed.
fn yinRun(x: []const f32, fmin: f64, w: usize, hop: usize, thr: f64) ![]Fr {
    const tau_max: usize = @intFromFloat(@ceil(FS / fmin));
    const tau_min: usize = @intFromFloat(@floor(FS / 1600));
    const span = w + tau_max;
    var frs: std.ArrayList(Fr) = .empty;
    const dp = try gpa.alloc(f64, tau_max + 2);
    defer gpa.free(dp);
    var e: usize = span;
    while (e <= x.len) : (e += hop) {
        const s0 = e - span;
        var en: f64 = 0;
        for (x[s0 .. s0 + w]) |v| en += v * v;
        var fr: Fr = .{ .center = @intCast(s0 + span / 2), .avail = @intCast(e), .f0 = 0, .voiced = false };
        if (@sqrt(en / @as(f64, @floatFromInt(w))) > 1e-4) {
            dp[0] = 1;
            var run: f64 = 0;
            for (1..tau_max + 1) |tau| {
                var df: f64 = 0;
                for (0..w) |j| {
                    const dd = @as(f64, x[s0 + j]) - x[s0 + j + tau];
                    df += dd * dd;
                }
                run += df;
                dp[tau] = if (run > 0) df * @as(f64, @floatFromInt(tau)) / run else 1;
            }
            var tau = tau_min;
            while (tau < tau_max) : (tau += 1) {
                if (dp[tau] < thr) {
                    while (tau + 1 < tau_max and dp[tau + 1] < dp[tau]) tau += 1;
                    var tf: f64 = @floatFromInt(tau);
                    const a = dp[tau - 1];
                    const b = dp[tau];
                    const c = dp[tau + 1];
                    const den = a - 2 * b + c;
                    if (den > 1e-12) tf += std.math.clamp(0.5 * (a - c) / den, -0.5, 0.5);
                    fr.f0 = FS / tf;
                    fr.voiced = true;
                    fr.center = @intCast(s0 + (w + tau) / 2);
                    break;
                }
            }
        }
        try frs.append(gpa, fr);
    }
    return frs.items;
}

// ---------------------------------------------------------------- detection metrics

fn evalDet(name: []const u8, frs: []const Fr, s: *const Song) !void {
    const g: i64 = @intFromFloat(0.015 * FS);
    const n: i64 = @intCast(s.x.len);
    var tv: usize = 0;
    var tu: usize = 0;
    var vr: usize = 0;
    var vfa: usize = 0;
    var rpa: usize = 0;
    var rca: usize = 0;
    var errs: std.ArrayList(f64) = .empty;
    var lats: std.ArrayList(f64) = .empty;
    for (frs) |f| {
        if (f.avail != std.math.maxInt(i64)) try lats.append(gpa, @as(f64, @floatFromInt(f.avail - f.center)) / FS * 1000);
        const c = f.center;
        if (c - g < 0 or c + g >= n) continue;
        const v0 = s.f0[@intCast(c)] > 0;
        var steady = true;
        for ([_]i64{ -g, -@divTrunc(g, 2), @divTrunc(g, 2), g }) |o| {
            if ((s.f0[@intCast(c + o)] > 0) != v0) steady = false;
        }
        if (!steady) continue;
        if (v0) {
            tv += 1;
            if (f.voiced) {
                vr += 1;
                const e = cents(f.f0, s.f0[@intCast(c)]);
                if (@abs(e) < 50) {
                    rpa += 1;
                    try errs.append(gpa, @abs(e));
                }
                const fold = @abs(@mod(e + 600, 1200) - 600);
                if (fold < 50) rca += 1;
            }
        } else {
            tu += 1;
            if (f.voiced) vfa += 1;
        }
    }
    std.mem.sort(f64, errs.items, {}, std.sort.asc(f64));
    std.mem.sort(f64, lats.items, {}, std.sort.asc(f64));
    const pct = struct {
        fn p(a: []const f64, q: f64) f64 {
            if (a.len == 0) return std.math.nan(f64);
            return a[@min(a.len - 1, @as(usize, @intFromFloat(q * @as(f64, @floatFromInt(a.len)))))];
        }
    }.p;
    const fv: f64 = @floatFromInt(@max(tv, 1));
    const fu: f64 = @floatFromInt(@max(tu, 1));
    const lat_s = if (lats.items.len > 0) try std.fmt.allocPrint(gpa, "{d:.1}", .{pct(lats.items, 0.5)}) else "offline";
    say("| {s} | {s} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.2} | {d:.2} |\n", .{
        name,                    lat_s,                   100 * @as(f64, @floatFromInt(vr)) / fv,
        100 * @as(f64, @floatFromInt(vfa)) / fu, 100 * @as(f64, @floatFromInt(rpa)) / fv, 100 * @as(f64, @floatFromInt(rca)) / fv,
        pct(errs.items, 0.5),    pct(errs.items, 0.95),
    });
}

// ---------------------------------------------------------------- Tune

fn runTune(x: []const f32, p: tune.Params, ms_out: ?*f64) ![]f32 {
    const z = try gpa.create(tune.Tune);
    defer gpa.destroy(z);
    z.init(FS);
    const L = z.latency();
    const y = try gpa.alloc(f32, x.len + L);
    @memset(y, 0);
    @memcpy(y[0..x.len], x);
    const t0 = now();
    var i: usize = 0;
    while (i < y.len) : (i += 256) z.process(p, y[i..@min(y.len, i + 256)], null);
    if (ms_out) |m| m.* = msSince(t0);
    return y[L..];
}

fn correctionRow(label: []const u8, y: []const f32, s: *const Song) !void {
    const po = try runPyin(y);
    const frs = try viterbi(po.det, po.recs);
    var e_in: std.ArrayList(f64) = .empty;
    var e_out: std.ArrayList(f64) = .empty;
    for (frs) |f| {
        if (f.center < 0 or f.center >= @as(i64, @intCast(s.x.len))) continue;
        const c: usize = @intCast(f.center);
        if (s.f0[c] <= 0 or s.note[c] <= 0 or s.since[c] < 0.12 or s.until[c] < 0.05) continue;
        const target = midiHz(s.note[c]);
        try e_in.append(gpa, @abs(cents(s.f0[c], target)));
        if (f.voiced) try e_out.append(gpa, @abs(cents(f.f0, target))) else try e_out.append(gpa, 1200);
    }
    const S = struct {
        fn rms(a: []const f64) f64 {
            var acc: f64 = 0;
            var k: usize = 0;
            for (a) |v| if (v < 1200) {
                acc += v * v;
                k += 1;
            };
            return @sqrt(acc / @as(f64, @floatFromInt(@max(k, 1))));
        }
        fn within(a: []const f64, lim: f64) f64 {
            var k: usize = 0;
            for (a) |v| {
                if (v <= lim) k += 1;
            }
            return 100 * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(@max(a.len, 1)));
        }
        fn p95(a: []f64) f64 {
            std.mem.sort(f64, a, {}, std.sort.asc(f64));
            return a[@min(a.len - 1, a.len * 95 / 100)];
        }
    };
    say("| {s} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.1} |\n", .{ label, S.rms(e_in.items), S.rms(e_out.items), S.p95(e_out.items), S.within(e_in.items, 10), S.within(e_out.items, 5), S.within(e_out.items, 10) });
}

// ---------------------------------------------------------------- phase vocoder shifter

const EnvMode = enum { none, cepstrum, true_env };

const PvOut = struct { y: []f32, r: f64, ms: f64 };

fn cepSmooth(logm: []const f32, outv: []f32, cut: usize, N: usize, sc: *Scratch) void {
    const nb = N / 2 + 1;
    @memcpy(sc.cr[0..nb], logm[0..nb]);
    @memset(sc.ci[0..nb], 0);
    fft.inverse(sc.cr[0..nb], sc.ci[0..nb], sc.cep[0..N], &sc.zr, &sc.zi);
    for (cut..N - cut + 1) |q| sc.cep[q] = 0;
    fft.forward(sc.cep[0..N], &sc.cr, &sc.ci, &sc.zr, &sc.zi);
    @memcpy(outv[0..nb], sc.cr[0..nb]);
}

const Scratch = struct {
    cr: [fft.max_n / 2 + 1]f32 = undefined,
    ci: [fft.max_n / 2 + 1]f32 = undefined,
    zr: [fft.max_n / 2]f32 = undefined,
    zi: [fft.max_n / 2]f32 = undefined,
    cep: [fft.max_n]f32 = undefined,
};

/// Pitch shift by `r_target`: identity-phase-locked PV time stretch by r, then band-limited
/// resampling by 1/r. Optional formant correction multiplies each stretched frame by
/// E(k·r)/E(k), E = cepstral or true envelope (lifter at fs / (2·f0_hint)).
fn pvShift(x: []const f32, r_target: f64, mode: EnvMode, f0_hint: f64) !PvOut {
    const N: usize = 2048;
    const nb = N / 2 + 1;
    const Ha: usize = 256;
    const Hs: usize = @intFromFloat(@round(@as(f64, Ha) * r_target));
    const r = @as(f64, @floatFromInt(Hs)) / @as(f64, Ha);
    const pad = N / 2;
    const xp = try gpa.alloc(f32, x.len + 2 * N);
    defer gpa.free(xp);
    @memset(xp, 0);
    @memcpy(xp[pad .. pad + x.len], x);
    const nfr = (x.len + N) / Ha + 1;
    const slen = nfr * Hs + 2 * N;
    const acc = try gpa.alloc(f32, slen);
    defer gpa.free(acc);
    const wsum = try gpa.alloc(f32, slen);
    defer gpa.free(wsum);
    @memset(acc, 0);
    @memset(wsum, 0);
    var win: [2048]f32 = undefined;
    for (&win, 0..) |*v, i| v.* = @floatCast(0.5 - 0.5 * @cos(2 * PI * @as(f64, @floatFromInt(i)) / N));
    var buf: [2048]f32 = undefined;
    var re: [nb]f32 = undefined;
    var im: [nb]f32 = undefined;
    var mag: [nb]f32 = undefined;
    var ph: [nb]f32 = undefined;
    var prev_ph: [nb]f32 = @splat(0);
    var syn: [nb]f32 = @splat(0);
    var prev_syn: [nb]f32 = @splat(0);
    var lm: [nb]f32 = undefined;
    var env: [nb]f32 = undefined;
    var a_t: [nb]f32 = undefined;
    var owner: [nb]usize = undefined;
    var sc: Scratch = .{};
    const cut: usize = @max(8, @as(usize, @intFromFloat(FS / (2 * f0_hint))));
    const t0 = now();
    for (0..nfr) |m| {
        const a0 = m * Ha;
        if (a0 + N > xp.len) break;
        for (0..N) |i| buf[i] = xp[a0 + i] * win[i];
        fft.forward(buf[0..N], &re, &im, &sc.zr, &sc.zi);
        for (0..nb) |k| {
            mag[k] = @sqrt(re[k] * re[k] + im[k] * im[k]);
            ph[k] = std.math.atan2(im[k], re[k]);
        }
        if (m == 0) {
            syn = ph;
        } else {
            // peaks and their regions of influence (nearest peak)
            var peaks: [nb]usize = undefined;
            var np: usize = 0;
            for (2..nb - 2) |k| {
                if (mag[k] > mag[k - 1] and mag[k] >= mag[k + 1] and mag[k] > mag[k - 2] and mag[k] >= mag[k + 2]) {
                    peaks[np] = k;
                    np += 1;
                }
            }
            if (np == 0) {
                peaks[0] = 1;
                np = 1;
            }
            var pi_: usize = 0;
            for (0..nb) |k| {
                while (pi_ + 1 < np and @abs(@as(i64, @intCast(peaks[pi_ + 1])) - @as(i64, @intCast(k))) < @abs(@as(i64, @intCast(peaks[pi_])) - @as(i64, @intCast(k)))) pi_ += 1;
                owner[k] = peaks[pi_];
            }
            for (peaks[0..np]) |p| {
                const wk = 2 * PI * @as(f64, @floatFromInt(p)) / N;
                var dphi = @as(f64, ph[p]) - prev_ph[p] - wk * @as(f64, Ha);
                dphi -= 2 * PI * @round(dphi / (2 * PI));
                const w = wk + dphi / @as(f64, Ha);
                const v = @as(f64, prev_syn[p]) + w * @as(f64, @floatFromInt(Hs));
                syn[p] = @floatCast(v - 2 * PI * @round(v / (2 * PI)));
            }
            for (0..nb) |k| {
                const p = owner[k];
                if (p != k) syn[k] = syn[p] + (ph[k] - ph[p]);
            }
        }
        prev_ph = ph;
        prev_syn = syn;
        if (mode != .none) {
            for (0..nb) |k| lm[k] = @log(mag[k] + 1e-9);
            if (mode == .cepstrum) {
                cepSmooth(&lm, &env, cut, N, &sc);
            } else {
                a_t = lm;
                for (0..40) |_| {
                    cepSmooth(&a_t, &env, cut, N, &sc);
                    for (0..nb) |k| a_t[k] = @max(lm[k], env[k]);
                }
            }
            for (0..nb) |k| {
                const pos = @as(f64, @floatFromInt(k)) * r;
                var e2: f32 = env[nb - 1];
                if (pos < @as(f64, @floatFromInt(nb - 1))) {
                    const k0: usize = @intFromFloat(@floor(pos));
                    const fr: f32 = @floatCast(pos - @floor(pos));
                    e2 = env[k0] + (env[k0 + 1] - env[k0]) * fr;
                }
                mag[k] *= @exp(e2 - env[k]);
            }
        }
        for (0..nb) |k| {
            re[k] = mag[k] * @cos(syn[k]);
            im[k] = mag[k] * @sin(syn[k]);
        }
        fft.inverse(&re, &im, buf[0..N], &sc.zr, &sc.zi);
        const s0 = m * Hs;
        for (0..N) |i| {
            acc[s0 + i] += buf[i] * win[i];
            wsum[s0 + i] += win[i] * win[i];
        }
    }
    for (acc, wsum) |*a, w| a.* = if (w > 1e-3) a.* / w else 0;
    const y = try gpa.alloc(f32, x.len);
    const c = if (r > 1) 1 / r else 1;
    for (y, 0..) |*v, n| v.* = stretch.interp(acc, (@as(f64, @floatFromInt(pad + n))) * r, c);
    return .{ .y = y, .r = r, .ms = msSince(t0) };
}

// ---------------------------------------------------------------- harmonic analysis

const Harm = struct { formant_db: f64, resid_db: f64, pitch_c: f64 };

/// Complex amplitude of the sinusoid at `f` in y[a..a+L] under a Hann window.
fn amp(y: []const f32, a: usize, L: usize, f: f64, wsum: f64) [2]f64 {
    var sr: f64 = 0;
    var si: f64 = 0;
    const dw = 2 * PI * f / FS;
    // rotate with a recurrence (exact enough over 1 s in f64)
    var cr: f64 = 1;
    var ci: f64 = 0;
    const rr = @cos(dw);
    const ri = -@sin(dw);
    for (0..L) |n| {
        const w = 0.5 - 0.5 * @cos(2 * PI * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(L)));
        const v = w * y[a + n];
        sr += v * cr;
        si += v * ci;
        const t = cr * rr - ci * ri;
        ci = cr * ri + ci * rr;
        cr = t;
    }
    return .{ 2 * sr / wsum, 2 * si / wsum };
}

fn harmonics(y: []const f32, f_exp: f64, F: *const [4]f64) Harm {
    const a: usize = @intFromFloat(0.6 * FS);
    const L: usize = @intFromFloat(1.0 * FS);
    const wsum = @as(f64, @floatFromInt(L)) / 2;
    // refine the fundamental: maximise energy of the first 4 harmonics within ±25 c
    var best_f = f_exp;
    var best_e: f64 = -1;
    var c: f64 = -25;
    while (c <= 25) : (c += 0.5) {
        const f = f_exp * std.math.pow(f64, 2, c / 1200);
        var e: f64 = 0;
        for (1..5) |k| {
            const z = amp(y, a, L, f * @as(f64, @floatFromInt(k)), wsum);
            e += z[0] * z[0] + z[1] * z[1];
        }
        if (e > best_e) {
            best_e = e;
            best_f = f;
        }
    }
    // harmonic amplitudes vs the exact envelope, and the inharmonic residual
    var d: [200]f64 = undefined;
    var nd: usize = 0;
    var harm_e: f64 = 0;
    var k: usize = 1;
    while (@as(f64, @floatFromInt(k)) * best_f < 20_000) : (k += 1) {
        const f = best_f * @as(f64, @floatFromInt(k));
        const z = amp(y, a, L, f, wsum);
        const m2 = z[0] * z[0] + z[1] * z[1];
        harm_e += m2 / 2;
        if (f < 5000 and nd < d.len) {
            d[nd] = 10 * @log10(m2 + 1e-20) - 20 * @log10(envH(f, F));
            nd += 1;
        }
    }
    var mean: f64 = 0;
    for (d[0..nd]) |v| mean += v;
    mean /= @floatFromInt(nd);
    var ss: f64 = 0;
    for (d[0..nd]) |v| ss += (v - mean) * (v - mean);
    var tot: f64 = 0;
    for (0..L) |n| {
        const w = 0.5 - 0.5 * @cos(2 * PI * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(L)));
        tot += w * w * @as(f64, y[a + n]) * y[a + n];
    }
    // Σ w² ≈ 3L/8 for Hann; the harmonic power estimate is per-sample mean power
    const tot_pow = tot / (3.0 * @as(f64, @floatFromInt(L)) / 8.0);
    const res = @max(tot_pow - harm_e, 1e-20);
    return .{ .formant_db = @sqrt(ss / @as(f64, @floatFromInt(nd))), .resid_db = 10 * @log10(res / tot_pow), .pitch_c = cents(best_f, f_exp) };
}

// ---------------------------------------------------------------- the experiment

test "R16 autotune experiment" {
    stretch.ensure();
    fft.ensure();
    say("# R16 autotune experiment — results\n\nGenerated by `zig build run -Doptimize=ReleaseFast` in experiments/R16-autotune. 48 kHz.\n\n", .{});

    // ---- E1 detection
    say("## E1 Detection on the synthetic singer (exact ground truth)\n\n", .{});
    say("Frames within 15 ms of a voicing change are skipped. Look-ahead = median time from a frame's centre to when its result exists. VR = voiced recall, VFA = voicing false alarm, RPA/RCA = raw pitch / raw chroma accuracy (50 c), err = |cents| of RPA-correct frames.\n\n", .{});
    const cases = [_]struct { name: []const u8, st: Style }{
        .{ .name = "male, clean", .st = .{ .seed = 11 } },
        .{ .name = "male, white noise 20 dB SNR", .st = .{ .seed = 11, .snr_db = 20 } },
        .{ .name = "female (+12 st, formants ×1.17)", .st = .{ .seed = 12, .transpose = 12, .fscale = 1.17 } },
        .{ .name = "female, noise 10 dB SNR", .st = .{ .seed = 12, .transpose = 12, .fscale = 1.17, .snr_db = 10 } },
    };
    var songs: [cases.len]Song = undefined;
    for (cases, 0..) |cs, ci| {
        const s = try synth(&phrase, cs.st);
        songs[ci] = s;
        if (ci == 0) writeWav("synth_male_in", s.x);
        if (ci == 2) writeWav("synth_female_in", s.x);
        say("### {s} ({d:.1} s)\n\n| detector | look-ahead ms | VR % | VFA % | RPA % | RCA % | median err c | p95 err c |\n|---|---|---|---|---|---|---|---|\n", .{ cs.name, @as(f64, @floatFromInt(s.x.len)) / FS });
        const po = try runPyin(s.x);
        try evalDet("pYIN realtime (ours, M5)", po.rt, &s);
        try evalDet("pYIN offline Viterbi", try viterbi(po.det, po.recs), &s);
        try evalDet("YIN, thr 0.15, no HMM", try yinRun(s.x, 70, 512, 256, 0.15), &s);
        try evalDet("YIN low-latency (fmin 100, W 384)", try yinRun(s.x, 100, 384, 128, 0.15), &s);
        say("\npYIN realtime CPU: {d:.3} % of one core (mono).\n\n", .{po.ms / (@as(f64, @floatFromInt(s.x.len)) / FS * 1000) * 100});
    }

    // ---- E2 correction
    say("## E2 Correction: Tune in A minor on the synthetic singer\n\nOutput pitch measured with offline pYIN, compared with the intended note. Frames 120 ms after a note starts to 50 ms before it ends, truth-voiced. Unvoiced output frames count as misses (1200 c).\n\n| case | in rms c | out rms c | out p95 c | in ≤10 c % | out ≤5 c % | out ≤10 c % |\n|---|---|---|---|---|---|---|\n", .{});
    for ([_]usize{ 0, 2, 1 }) |ci| {
        const s = &songs[ci];
        var ms: f64 = 0;
        const hard = try runTune(s.x, .{ .key = 9, .scale = .minor, .speed_ms = 0 }, &ms);
        const soft = try runTune(s.x, .{ .key = 9, .scale = .minor, .speed_ms = 40, .humanize = 0.5 }, null);
        const l1 = try std.fmt.allocPrint(gpa, "{s}, speed 0", .{cases[ci].name});
        const l2 = try std.fmt.allocPrint(gpa, "{s}, speed 40 ms + humanize 0.5", .{cases[ci].name});
        try correctionRow(l1, hard, s);
        try correctionRow(l2, soft, s);
        if (ci == 0) {
            writeWav("synth_male_tune_hard", hard);
            writeWav("synth_male_tune_40ms", soft);
            say("| (Tune CPU, male clean: {d:.2} % of one core, mono, detection included) | | | | | | |\n", .{ms / (@as(f64, @floatFromInt(s.x.len)) / FS * 1000) * 100});
        }
    }

    // ---- E3 shifting and formants
    say("\n## E3 Shifting: formant fidelity, artefacts, pitch, CPU\n\nSustained clean vowel, constant shift. formant err = RMS dB difference between output harmonic amplitudes (< 5 kHz) and the voice's exact envelope at the new harmonic frequencies (mean removed). resid = energy not at the output's harmonics, dB re total. pitch = cents off the requested shift. 0 st row = metric floor.\n\n| input | shift st | shifter | formant err dB | resid dB | pitch c | CPU % |\n|---|---|---|---|---|---|---|\n", .{});
    const vcases = [_]struct { name: []const u8, midi: f64, vowel: u8, fscale: f64 }{
        .{ .name = "male /a/ A3", .midi = 57, .vowel = 0, .fscale = 1 },
        .{ .name = "female /i/ E4", .midi = 64, .vowel = 1, .fscale = 1.17 },
    };
    for (vcases) |vc| {
        const ev = [_]Ev{.{ .midi = vc.midi, .dur = 2.0, .vowel = vc.vowel, .gap = .silence, .gap_s = 0.1 }};
        const s = try synth(&ev, .{ .clean = true, .fscale = vc.fscale });
        const F = s.formants;
        const f_in = midiHz(vc.midi);
        const secs = @as(f64, @floatFromInt(s.x.len)) / FS;
        const h0 = harmonics(s.x, f_in, &F);
        say("| {s} | 0 | (input) | {d:.2} | {d:.1} | {d:.2} | — |\n", .{ vc.name, h0.formant_db, h0.resid_db, h0.pitch_c });
        for ([_]i16{ -4, 2, 4 }) |sh| {
            const r = std.math.pow(f64, 2, @as(f64, @floatFromInt(sh)) / 12);
            for ([_]f32{ 1, 0 }) |fm| {
                var ms: f64 = 0;
                const y = try runTune(s.x, .{ .target_note = @as(i16, @intFromFloat(vc.midi)) + sh, .formant = fm }, &ms);
                const h = harmonics(y, f_in * r, &F);
                say("| {s} | {d} | TD-PSOLA (Tune), formant {d} | {d:.2} | {d:.1} | {d:.2} | {d:.2} |\n", .{ vc.name, sh, fm, h.formant_db, h.resid_db, h.pitch_c, ms / (secs * 1000) * 100 });
                if (sh == 4 and vc.midi == 57) writeWav(if (fm == 1) "vowel_male_+4_psola_formant1" else "vowel_male_+4_psola_formant0", y);
            }
            for ([_]EnvMode{ .none, .cepstrum, .true_env }) |mode| {
                const pv = try pvShift(s.x, r, mode, f_in);
                const h = harmonics(pv.y, f_in * pv.r, &F);
                say("| {s} | {d} | PV + resample, env {s} | {d:.2} | {d:.1} | {d:.2} | {d:.2} |\n", .{ vc.name, sh, @tagName(mode), h.formant_db, h.resid_db, h.pitch_c, pv.ms / (secs * 1000) * 100 });
                if (sh == 4 and vc.midi == 57) {
                    const nm = try std.fmt.allocPrint(gpa, "vowel_male_+4_pv_{s}", .{@tagName(mode)});
                    writeWav(nm, pv.y);
                }
            }
        }
        if (vc.midi == 57) writeWav("vowel_male_in", s.x);
    }

    // ---- E4 real-ish voices
    say("\n## E4 Local TTS voices (no ground truth)\n\nReference = offline pYIN Viterbi. agree = both voiced and within 50 c, % of reference-voiced frames. Glitches = consecutive voiced frames > 700 c apart, per minute. On-grid = voiced frames within 10 c of an equal-tempered semitone (input vs hard-tuned output, chromatic, speed 0).\n\n| file | s | RT voicing agree % | RT pitch agree % | YIN pitch agree % | glitches/min RT / Viterbi / YIN | on-grid in % | on-grid out % |\n|---|---|---|---|---|---|---|---|\n", .{});
    const files = [_][]const u8{ "speech_f", "speech_m", "speech_fred", "sung_cellos", "sung_goodnews" };
    for (files) |fname| {
        const path = try std.fmt.allocPrint(gpa, "{s}/fixtures/{s}.wav", .{ opts.root, fname });
        const bytes = Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(64 << 20)) catch {
            say("| {s} | (missing: run gen_fixtures.sh) | | | | | | |\n", .{fname});
            continue;
        };
        const au = try wav.read(gpa, bytes);
        const x = au.channels[0];
        const secs = @as(f64, @floatFromInt(x.len)) / FS;
        const po = try runPyin(x);
        const vit = try viterbi(po.det, po.recs);
        const yn = try yinRun(x, 70, 512, 256, 0.15);
        const A = struct {
            fn agree(ref: []const Fr, oth: []const Fr, voicing: bool) f64 {
                var tot: usize = 0;
                var ok: usize = 0;
                const n = @min(ref.len, oth.len);
                for (ref[0..n], oth[0..n]) |a, b| {
                    if (voicing) {
                        tot += 1;
                        if (a.voiced == b.voiced) ok += 1;
                    } else if (a.voiced) {
                        tot += 1;
                        if (b.voiced and @abs(cents(a.f0, b.f0)) < 50) ok += 1;
                    }
                }
                return 100 * @as(f64, @floatFromInt(ok)) / @as(f64, @floatFromInt(@max(tot, 1)));
            }
            fn glitches(f: []const Fr, minutes: f64) f64 {
                var g: usize = 0;
                for (1..f.len) |i| {
                    if (f[i].voiced and f[i - 1].voiced and @abs(cents(f[i].f0, f[i - 1].f0)) > 700) g += 1;
                }
                return @as(f64, @floatFromInt(g)) / minutes;
            }
            fn onGrid(f: []const Fr) f64 {
                var tot: usize = 0;
                var ok: usize = 0;
                for (f) |a| if (a.voiced) {
                    tot += 1;
                    const m = 69 + 12 * @log2(a.f0 / 440);
                    if (@abs(m - @round(m)) * 100 <= 10) ok += 1;
                };
                return 100 * @as(f64, @floatFromInt(ok)) / @as(f64, @floatFromInt(@max(tot, 1)));
            }
        };
        // YIN frames are on the same hop grid (256) and start at the same span offset only for
        // W=512/fmin=70, which is what we use here.
        const y = try runTune(x, .{ .speed_ms = 0 }, null);
        const po2 = try runPyin(y);
        const vit2 = try viterbi(po2.det, po2.recs);
        const minutes = secs / 60;
        say("| {s} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.1} / {d:.1} / {d:.1} | {d:.1} | {d:.1} |\n", .{ fname, secs, A.agree(vit, po.rt, true), A.agree(vit, po.rt, false), A.agree(vit, yn, false), A.glitches(po.rt, minutes), A.glitches(vit, minutes), A.glitches(yn, minutes), A.onGrid(vit), A.onGrid(vit2) });
        const n1 = try std.fmt.allocPrint(gpa, "{s}_tune_hard", .{fname});
        writeWav(n1, y);
        const y2 = try runTune(x, .{ .speed_ms = 40, .humanize = 0.5 }, null);
        const n2 = try std.fmt.allocPrint(gpa, "{s}_tune_40ms", .{fname});
        writeWav(n2, y2);
    }

    const rp = try std.fmt.allocPrint(gpa, "{s}/results.md", .{opts.root});
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = rp, .data = out.items });
}
