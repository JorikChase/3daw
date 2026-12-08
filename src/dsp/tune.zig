//! Hard-tune pitch correction (M5, D16/D18, docs/m5/pitch.md): detect → correct → shift.
//!
//!  - Detection: `pyin.Detector` on the mid signal, one frame every hop (5.3 ms at 48 kHz).
//!  - Correction (`Corrector`, once per frame): detected pitch → nearest note allowed by key +
//!    scale (or chromatic, or a forced MIDI note), with hysteresis so a pitch sitting between two
//!    notes does not flip. The correction (target − detected, in semitones) is smoothed with
//!    `speed_ms` (0 = instant: the classic hard-tune sound). `humanize` slows the correction on
//!    sustained notes only, so short notes stay hard-tuned. A new phrase snaps to its note at once.
//!  - Shifting (`Tune`): time-domain PSOLA. Grains of two periods, Hann windowed, are read around
//!    pitch-synchronous analysis marks and overlap-added at the corrected period. Read at speed 1
//!    a grain keeps its spectral envelope (formants preserved); `formant` < 1 reads grains faster
//!    or slower by ratio^(1 − formant), which moves the formants with the pitch (0 = like
//!    resampling). Overlap-add is normalised by the summed window, so ratio 1 reconstructs.
//!  - Unvoiced input bypasses the shifter: a 5 ms linear crossfade to the dry signal, delayed by
//!    the same latency. Settled on "unvoiced" the output is the input, bit for bit.
//!
//! Latency is fixed per sample rate: `latency()` = ceil(2.3 · fs / fmin) + 2 samples (1580 at
//! 48 kHz, 32.9 ms): one grain half-length at the lowest ratio plus one period of lookahead.
//! Hosts compensate it (PDC). Per-sample processing with frame triggers by sample count: the
//! output does not depend on block size, so offline == realtime bit-exact.
//! RT-safe after `init`: no allocation, no locks, no syscalls.
const std = @import("std");
const fastm = @import("fastm.zig");
const pyin = @import("pyin.zig");
const core = @import("core");

pub const Scale = enum(u8) {
    chromatic,
    major,
    minor,
    harmonic_minor,
    dorian,
    mixolydian,
    major_pentatonic,
    minor_pentatonic,
    blues,

    /// Pitch classes relative to the key (bit i = i semitones above the key).
    pub fn mask(s: Scale) u12 {
        return switch (s) {
            .chromatic => 0xfff,
            .major => bits(&.{ 0, 2, 4, 5, 7, 9, 11 }),
            .minor => bits(&.{ 0, 2, 3, 5, 7, 8, 10 }),
            .harmonic_minor => bits(&.{ 0, 2, 3, 5, 7, 8, 11 }),
            .dorian => bits(&.{ 0, 2, 3, 5, 7, 9, 10 }),
            .mixolydian => bits(&.{ 0, 2, 4, 5, 7, 9, 10 }),
            .major_pentatonic => bits(&.{ 0, 2, 4, 7, 9 }),
            .minor_pentatonic => bits(&.{ 0, 3, 5, 7, 10 }),
            .blues => bits(&.{ 0, 3, 5, 6, 7, 10 }),
        };
    }

    fn bits(comptime xs: []const u4) u12 {
        var m: u12 = 0;
        for (xs) |x| m |= @as(u12, 1) << x;
        return m;
    }
};

/// Device settings from the project model: a tune device's `Device.fx` values (real units,
/// indices `core.fx.tune`).
pub fn paramsOf(p: *const [core.fx.max_params]f32) Params {
    const T = core.fx.tune;
    return .{
        .key = @intFromFloat(std.math.clamp(@round(p[T.key]), 0, 11)),
        .scale = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[T.scale]), 0, @as(f32, @floatFromInt(core.fx.scale_names.len - 1)))))),
        .speed_ms = std.math.clamp(p[T.speed], 0, 400),
        .humanize = std.math.clamp(p[T.humanize], 0, 1),
        .mix = std.math.clamp(p[T.mix], 0, 1),
        .formant = std.math.clamp(p[T.formant], 0, 1),
    };
}

comptime {
    // the device's Scale choices are these, in this order
    const a = @typeInfo(Scale).@"enum".fields;
    std.debug.assert(a.len == core.fx.scale_names.len);
}

pub const Params = struct {
    /// Key root pitch class, 0 = C .. 11 = B.
    key: u4 = 0,
    scale: Scale = .chromatic,
    /// Retune speed: time constant of the correction, ms (0 = instant, ≤ 400).
    speed_ms: f32 = 0,
    /// 0..1: how much sustained notes are left alone (adds up to 300 ms to the time constant).
    humanize: f32 = 0,
    /// Wet/dry, 0..1.
    mix: f32 = 1,
    /// Formant preservation, 0..1 (1 = formants stay where they are).
    formant: f32 = 1,
    /// Forced target MIDI note (from a MIDI track later); -1 = use key/scale.
    target_note: i16 = -1,
    /// Concert pitch of A4.
    a4_hz: f32 = 440,
};

/// Largest correction, semitones (the shifter's grain overlap and the latency are sized for it).
pub const max_shift: f32 = 4;
const hysteresis: f64 = 0.15; // semitones past the midpoint before a held note lets go
const humanize_max_s: f64 = 0.3;

pub const Corrector = struct {
    note: i16 = -1,
    active: bool = false,
    held: f64 = 0,
    c_s: f64 = 0,

    pub fn reset(c: *Corrector) void {
        c.* = .{};
    }

    /// One frame: returns the frequency ratio to apply and the target note (−1 if unvoiced).
    pub fn step(c: *Corrector, p: Params, f0: f64, voiced: bool, hop_s: f64) struct { ratio: f64, note: i16 } {
        if (!voiced or !(f0 > 0)) {
            c.active = false;
            return .{ .ratio = 1, .note = -1 };
        }
        const m = 69 + 12 * @log2(f0 / p.a4_hz);
        var target: i16 = undefined;
        if (p.target_note >= 0) {
            target = p.target_note;
        } else {
            const msk = p.scale.mask();
            const near = nearest(msk, p.key, m);
            // a held note lets go only when another allowed note is closer by `hysteresis`
            const keep = c.active and c.note >= 0 and allowed(msk, p.key, c.note) and
                @abs(m - @as(f64, @floatFromInt(c.note))) < @abs(m - @as(f64, @floatFromInt(near))) + hysteresis;
            target = if (keep) c.note else near;
        }
        if (target != c.note) c.held = 0 else c.held += hop_s;
        c.note = target;
        const corr = @as(f64, @floatFromInt(target)) - m;
        if (!c.active) {
            c.c_s = corr;
        } else {
            const tau = @as(f64, @max(p.speed_ms, 0)) / 1000 +
                std.math.clamp(@as(f64, p.humanize), 0, 1) * humanize_max_s * @min(1, c.held / humanize_max_s);
            if (tau <= 0) c.c_s = corr else c.c_s += (corr - c.c_s) * (1 - @exp(-hop_s / tau));
        }
        c.active = true;
        const cs = std.math.clamp(c.c_s, -max_shift, max_shift);
        return .{ .ratio = fastm.pow(f64, 2, cs / 12), .note = target };
    }

    fn allowed(msk: u12, key: u4, note: i16) bool {
        const pc: u4 = @intCast(@mod(note - @as(i16, key), 12));
        return msk & (@as(u12, 1) << pc) != 0;
    }

    fn nearest(msk: u12, key: u4, m: f64) i16 {
        const base: i16 = @intFromFloat(@round(m));
        var best: i16 = base;
        var bd: f64 = std.math.inf(f64);
        var d: i16 = -6;
        while (d <= 6) : (d += 1) {
            const n = base + d;
            if (!allowed(msk, key, n)) continue;
            const dist = @abs(m - @as(f64, @floatFromInt(n)));
            if (dist < bd) {
                bd = dist;
                best = n;
            }
        }
        return best;
    }
};

const ring = 16384; // ≥ latency + 2 periods at 192 kHz
const mask = ring - 1;
const n_recs = 64;

const Rec = struct { center: i64, period: f64, voiced: bool, ratio: f64, f0: f32, note: i16 };

pub const Tune = struct {
    fs: f64 = 48_000,
    lat: usize = 0,
    hop_s: f64 = 0,
    det: pyin.Detector = .{},
    cor: Corrector = .{},

    t: i64 = 0,
    in: [2][ring]f32 = undefined,
    acc: [2][ring]f32 = undefined,
    wsum: [ring]f32 = undefined,

    recs: [n_recs]Rec = undefined,
    n_rec: i64 = 0,
    cur_g: i64 = -1,
    cur_e: i64 = -1,
    /// Next synthesis mark and the analysis grid anchor (input sample time).
    s_next: f64 = 0,
    a_ref: f64 = 0,
    prev_voiced_grain: bool = false,
    period_hold: f64 = 0,
    g: f32 = 0,
    g_step: f32 = 0,

    /// Last frame, for the device panel (written by the audio thread).
    detected_hz: f32 = 0,
    corrected_hz: f32 = 0,
    target_note: i16 = -1,
    voiced: bool = false,

    /// Set up for sample rate `fs` (control thread; `fft.ensure()` must have run). Zeroes state.
    pub fn init(z: *Tune, fs: f64) void {
        z.det.init(fs);
        z.fs = fs;
        z.lat = latencyFor(fs);
        z.hop_s = @as(f64, @floatFromInt(z.det.hop)) / fs;
        z.reset();
    }

    pub fn latencyFor(fs: f64) usize {
        return @as(usize, @intFromFloat(@ceil(2.3 * fs / pyin.fmin_default))) + 2;
    }

    /// Clear the signal history (transport jump), keep the configuration.
    pub fn reset(z: *Tune) void {
        const fs = z.fs;
        z.det.init(fs);
        z.cor.reset();
        z.t = 0;
        for (&z.in) |*c| @memset(c, 0);
        for (&z.acc) |*c| @memset(c, 0);
        @memset(&z.wsum, 0);
        z.n_rec = 0;
        z.cur_g = -1;
        z.cur_e = -1;
        z.s_next = 0;
        z.a_ref = 0;
        z.prev_voiced_grain = false;
        z.period_hold = fs / 200;
        z.g = 0;
        z.g_step = @floatCast(1 / (0.005 * fs));
        z.detected_hz = 0;
        z.corrected_hz = 0;
        z.target_note = -1;
        z.voiced = false;
    }

    pub fn latency(z: *const Tune) usize {
        return z.lat;
    }

    fn rec(z: *const Tune, i: i64) *const Rec {
        return &z.recs[@intCast(@mod(i, n_recs))];
    }

    /// Newest record at or before time `x`, moving `cur` forward (x never decreases per cursor).
    fn lookup(z: *const Tune, cur: *i64, x: f64) ?*const Rec {
        if (z.n_rec == 0) return null;
        if (cur.* < z.n_rec - n_recs) cur.* = z.n_rec - n_recs; // overwritten: skip ahead
        while (cur.* + 1 < z.n_rec and @as(f64, @floatFromInt(z.rec(cur.* + 1).center)) <= x) cur.* += 1;
        if (cur.* < 0) return null;
        return z.rec(cur.*);
    }

    fn frame(z: *Tune, p: Params) void {
        const fr = z.det.last;
        const r = z.cor.step(p, fr.f0, fr.voiced, z.hop_s);
        var c = fr.center;
        if (z.n_rec > 0) c = @max(c, z.rec(z.n_rec - 1).center + 1);
        const period = if (fr.f0 > 0) z.fs / fr.f0 else z.fs / 200;
        z.recs[@intCast(@mod(z.n_rec, n_recs))] = .{ .center = c, .period = period, .voiced = fr.voiced, .ratio = r.ratio, .f0 = fr.f0, .note = r.note };
        z.n_rec += 1;
        z.voiced = fr.voiced;
        z.detected_hz = if (fr.voiced) fr.f0 else 0;
        z.corrected_hz = if (fr.voiced) @floatCast(fr.f0 * r.ratio) else 0;
        z.target_note = r.note;
    }

    inline fn hermite(x: *const [ring]f32, pos: f64) f32 {
        const fl = @floor(pos);
        const i: i64 = @intFromFloat(fl);
        const f: f32 = @floatCast(pos - fl);
        const xm1 = x[@intCast((i - 1) & mask)];
        const x0 = x[@intCast(i & mask)];
        const x1 = x[@intCast((i + 1) & mask)];
        const x2 = x[@intCast((i + 2) & mask)];
        if (f == 0) return x0;
        const c1 = 0.5 * (x1 - xm1);
        const c2 = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2;
        const c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1);
        return ((c3 * f + c2) * f + c1) * f + x0;
    }

    /// Overlap-add the grain for synthesis mark `s` (positions before `from` are already out).
    fn grain(z: *Tune, p: Params, s: f64, from: i64, stereo: bool) f64 {
        var cur = z.cur_g;
        const r_opt = z.lookup(&cur, s);
        z.cur_g = cur;
        var voiced = false;
        var ratio: f64 = 1;
        var period = z.period_hold;
        if (r_opt) |r| if (r.voiced) {
            voiced = true;
            ratio = r.ratio;
            period = r.period;
            z.period_hold = period;
        };
        const q: f64 = if (voiced) fastm.pow(f64, ratio, 1 - std.math.clamp(@as(f64, p.formant), 0, 1)) else 1;
        const hg = period / q; // output half-length
        var a: f64 = s;
        if (voiced and z.prev_voiced_grain) {
            // nearest pitch mark on the analysis grid, with its whole grain already recorded
            a = z.a_ref + @round((s - z.a_ref) / period) * period;
            const t_last: f64 = @floatFromInt(z.t);
            while (a + period + 3 > t_last) a -= period;
        }
        z.a_ref = a;
        z.prev_voiced_grain = voiced;
        var pi: i64 = @max(from, @as(i64, @intFromFloat(@ceil(s - hg))));
        const pend: i64 = @intFromFloat(@floor(s + hg));
        while (pi <= pend) : (pi += 1) {
            const off = @as(f64, @floatFromInt(pi)) - s;
            const u = off / hg;
            if (u <= -1 or u >= 1) continue;
            const w: f32 = @floatCast(0.5 + 0.5 * @cos(std.math.pi * u));
            const pos = a + off * q;
            const k: usize = @intCast(pi & mask);
            z.acc[0][k] += w * hermite(&z.in[0], pos);
            if (stereo) z.acc[1][k] += w * hermite(&z.in[1], pos);
            z.wsum[k] += w;
        }
        // next mark: hold the period across the change, spacing = period / ratio
        return s + period / ratio;
    }

    /// Process a block in place. `r` = null for mono.
    pub fn process(z: *Tune, p: Params, l: []f32, r: ?[]f32) void {
        const stereo = r != null;
        const lat: i64 = @intCast(z.lat);
        const mix: f32 = std.math.clamp(p.mix, 0, 1);
        for (l, 0..) |*sl, i| {
            const t = z.t;
            const k_in: usize = @intCast(t & mask);
            const xl = sl.*;
            const xr = if (r) |rr| rr[i] else xl;
            z.in[0][k_in] = xl;
            if (stereo) z.in[1][k_in] = xr;
            if (z.det.push(if (stereo) 0.5 * (xl + xr) else xl)) z.frame(p);
            z.t = t + 1;

            const to = t - lat;
            if (to < 0) {
                sl.* = 0;
                if (r) |rr| rr[i] = 0;
                continue;
            }
            // grains whose span reaches this output sample
            while (true) {
                var cur = z.cur_g;
                const hg_est = blk: {
                    const rr = z.lookup(&cur, z.s_next) orelse break :blk z.period_hold;
                    break :blk if (rr.voiced) rr.period * 1.3 else z.period_hold;
                };
                if (z.s_next - hg_est > @as(f64, @floatFromInt(to))) break;
                z.s_next = z.grain(p, z.s_next, to, stereo);
            }
            const ko: usize = @intCast(to & mask);
            var ecur = z.cur_e;
            const er = z.lookup(&ecur, @floatFromInt(to));
            z.cur_e = ecur;
            const want: f32 = if (er) |e| (if (e.voiced) 1 else 0) else 0;
            if (z.g < want) z.g = @min(want, z.g + z.g_step) else if (z.g > want) z.g = @max(want, z.g - z.g_step);
            const ws = z.wsum[ko];
            inline for (0..2) |ch| {
                if (ch == 0 or stereo) {
                    const dry = z.in[ch][ko];
                    const y = if (ws > 1e-3) z.acc[ch][ko] / ws else dry;
                    const corr = dry + z.g * (y - dry);
                    const out = dry + mix * (corr - dry);
                    if (ch == 0) sl.* = out else r.?[i] = out;
                }
                z.acc[ch][ko] = 0;
            }
            z.wsum[ko] = 0;
        }
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const fft = @import("fft.zig");

fn newTune(fs: f64) !*Tune {
    fft.ensure();
    const z = try testing.allocator.create(Tune);
    z.* = .{};
    z.init(fs);
    return z;
}

fn runBlocks(z: *Tune, p: Params, x: []f32, block: usize) void {
    var i: usize = 0;
    while (i < x.len) : (i += block) z.process(p, x[i..@min(x.len, i + block)], null);
}

/// Per-period frequencies from upward zero crossings (linear interpolation), as cents re `ref`.
fn periodCents(y: []const f32, fs: f64, ref: f64, out: []f64) usize {
    var n: usize = 0;
    var last: ?f64 = null;
    for (1..y.len) |i| {
        if (y[i - 1] < 0 and y[i] >= 0) {
            const fr = @as(f64, @floatFromInt(i - 1)) + y[i - 1] / (y[i - 1] - y[i]);
            if (last) |lz| if (n < out.len) {
                out[n] = 1200 * @log2(fs / (fr - lz) / ref);
                n += 1;
            };
            last = fr;
        }
    }
    return n;
}

/// Average frequency over [a, b) from the first and last upward zero crossings.
fn meanHz(y: []const f32, fs: f64) f64 {
    var first: ?f64 = null;
    var lastz: f64 = 0;
    var count: usize = 0;
    for (1..y.len) |i| if (y[i - 1] < 0 and y[i] >= 0) {
        const fr = @as(f64, @floatFromInt(i - 1)) + y[i - 1] / (y[i - 1] - y[i]);
        if (first == null) first = fr else count += 1;
        lastz = fr;
    };
    return fs * @as(f64, @floatFromInt(count)) / (lastz - first.?);
}

test "corrector: nearest note in key, hysteresis, forced note" {
    var c: Corrector = .{};
    const hop = 256.0 / 48_000.0;
    // C major, 61.4 (C#+40c) → D? no: nearest allowed of 61.4 is C (60, dist 1.4) or D (62, 0.6) → D
    var r = c.step(.{ .scale = .major }, 440 * std.math.pow(f64, 2, (61.4 - 69) / 12.0), true, hop);
    try testing.expectEqual(@as(i16, 62), r.note);
    try testing.expectApproxEqAbs(@as(f64, 0.6), 12 * @log2(r.ratio), 1e-9);
    // hysteresis: drifting to 60.95 (past the C–D midpoint, within 0.15) keeps D; 60.8 lets go
    r = c.step(.{ .scale = .major }, 440 * std.math.pow(f64, 2, (60.95 - 69) / 12.0), true, hop);
    try testing.expectEqual(@as(i16, 62), r.note);
    r = c.step(.{ .scale = .major }, 440 * std.math.pow(f64, 2, (60.8 - 69) / 12.0), true, hop);
    try testing.expectEqual(@as(i16, 60), r.note);
    // chromatic, A minor key irrelevant
    c.reset();
    r = c.step(.{}, 440 * std.math.pow(f64, 2, 0.3 / 12.0), true, hop);
    try testing.expectEqual(@as(i16, 69), r.note);
    // forced note
    r = c.step(.{ .target_note = 72 }, 440, true, hop);
    try testing.expectEqual(@as(i16, 72), r.note);
    try testing.expectApproxEqAbs(@as(f64, 3), 12 * @log2(r.ratio), 1e-9);
    // unvoiced: ratio 1
    r = c.step(.{}, 440, false, hop);
    try testing.expectEqual(@as(f64, 1), r.ratio);
    // retune speed: a fresh note snaps, later changes glide
    c.reset();
    const p: Params = .{ .speed_ms = 50 };
    r = c.step(p, 440 * std.math.pow(f64, 2, 0.3 / 12.0), true, hop);
    try testing.expectApproxEqAbs(@as(f64, -0.3), 12 * @log2(r.ratio), 1e-9);
    r = c.step(p, 440 * std.math.pow(f64, 2, -0.3 / 12.0), true, hop);
    const got = 12 * @log2(r.ratio);
    try testing.expect(got > -0.3 and got < 0.3); // moving from −0.3 toward +0.3
}

test "golden: sine detuned +30 cents comes out on pitch at speed 0" {
    const fs = 48_000.0;
    const z = try newTune(fs);
    defer testing.allocator.destroy(z);
    const x = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(x);
    const f_in = 220 * std.math.pow(f64, 2, 30.0 / 1200.0);
    for (x, 0..) |*s, i| s.* = @floatCast(0.5 * @sin(2 * std.math.pi * f_in * @as(f64, @floatFromInt(i)) / fs));
    runBlocks(z, .{}, x, 128);
    const got = meanHz(x[12_000..], fs);
    const err = 1200 * @log2(got / 220);
    std.debug.print("\n[tune] +30 c sine → {d:.4} Hz ({d:.3} c from A3), input was +30 c\n", .{ got, err });
    try testing.expect(@abs(err) < 1);
    // and per period, nothing wobbles by more than 2 cents
    var pc: [600]f64 = undefined;
    const n = periodCents(x[12_000..], fs, 220, &pc);
    var worst: f64 = 0;
    for (pc[0..n]) |v| worst = @max(worst, @abs(v));
    std.debug.print("[tune] per-period worst {d:.3} c over {d} periods\n", .{ worst, n });
    try testing.expect(worst < 2);
}

test "golden: vibrato is flattened at speed 0" {
    const fs = 48_000.0;
    const z = try newTune(fs);
    defer testing.allocator.destroy(z);
    const x = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(x);
    const vib: Vib = .{ .fs = fs, .f = 220, .depth = 40, .rate = 5.5 };
    vib.render(x);
    var pc_in: [1000]f64 = undefined;
    const n_in = periodCents(x[12_000..], fs, 220, &pc_in);
    runBlocks(z, .{}, x, 64);
    var pc: [1000]f64 = undefined;
    const n = periodCents(x[12_000..], fs, 220, &pc);
    const a = rmsMax(pc_in[0..n_in]);
    const b = rmsMax(pc[0..n]);
    std.debug.print("[tune] vibrato ±40 c @5.5 Hz: in rms {d:.2} c max {d:.2} c → out rms {d:.2} c max {d:.2} c\n", .{ a[0], a[1], b[0], b[1] });
    try testing.expect(b[0] < a[0] / 8);
    try testing.expect(b[1] < 6);
}

fn rmsMax(v: []const f64) [2]f64 {
    var s: f64 = 0;
    var m: f64 = 0;
    for (v) |x| {
        s += x * x;
        m = @max(m, @abs(x));
    }
    return .{ @sqrt(s / @as(f64, @floatFromInt(v.len))), m };
}

const Vib = struct {
    fs: f64,
    f: f64,
    depth: f64,
    rate: f64,
    fn render(v: Vib, x: []f32) void {
        var ph: f64 = 0;
        for (x, 0..) |*s, i| {
            s.* = @floatCast(0.5 * @sin(ph));
            const f = v.f * std.math.pow(f64, 2, v.depth / 1200 * @sin(2 * std.math.pi * v.rate * @as(f64, @floatFromInt(i)) / v.fs));
            ph += 2 * std.math.pi * f / v.fs;
        }
    }
};

test "golden: unvoiced input passes unchanged (bit-exact, delayed by the latency)" {
    const fs = 48_000.0;
    const z = try newTune(fs);
    defer testing.allocator.destroy(z);
    const x = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(x);
    const y = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(y);
    const yr = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(yr);
    var prng = std.Random.DefaultPrng.init(9);
    for (x) |*s| s.* = 0.3 * (prng.random().float(f32) * 2 - 1);
    @memcpy(y, x);
    for (yr, x) |*a, b| a.* = -0.5 * b;
    var i: usize = 0;
    while (i < y.len) : (i += 100) z.process(.{ .scale = .minor, .key = 9 }, y[i..@min(y.len, i + 100)], yr[i..@min(y.len, i + 100)]);
    const lat = z.latency();
    try testing.expectEqual(@as(usize, 1580), lat);
    for (0..lat) |k| try testing.expectEqual(@as(f32, 0), y[k]);
    for (lat..y.len) |k| {
        try testing.expectEqual(x[k - lat], y[k]);
        try testing.expectEqual(-0.5 * x[k - lat], yr[k]);
    }
}

test "offline == realtime: block size does not change a single sample" {
    const fs = 44_100.0;
    var outs: [3][]f32 = undefined;
    const blocks = [_]usize{ 1, 97, 512 };
    const vib: Vib = .{ .fs = fs, .f = 180, .depth = 60, .rate = 4 };
    for (&outs, blocks) |*o, bs| {
        o.* = try testing.allocator.alloc(f32, 44_100);
        vib.render(o.*);
        const z = try newTune(fs);
        defer testing.allocator.destroy(z);
        runBlocks(z, .{ .speed_ms = 20, .humanize = 0.3, .formant = 0.5, .scale = .major, .key = 2 }, o.*, bs);
    }
    defer for (outs) |o| testing.allocator.free(o);
    try testing.expectEqualSlices(f32, outs[0], outs[1]);
    try testing.expectEqualSlices(f32, outs[0], outs[2]);
}

/// Spectral centroid in Hz of a Hann-windowed 8192-sample excerpt.
fn centroid(y: []const f32, fs: f64) f64 {
    const n = 8192;
    var buf: [n]f32 = undefined;
    for (&buf, 0..) |*b, i| b.* = y[i] * @as(f32, @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / n)));
    var xr: [n / 2 + 1]f32 = undefined;
    var xi: [n / 2 + 1]f32 = undefined;
    var zr: [n / 2]f32 = undefined;
    var zi: [n / 2]f32 = undefined;
    fft.forward(&buf, &xr, &xi, &zr, &zi);
    var num: f64 = 0;
    var den: f64 = 0;
    for (1..n / 2) |k| {
        const m = @sqrt(@as(f64, xr[k]) * xr[k] + @as(f64, xi[k]) * xi[k]);
        num += m * @as(f64, @floatFromInt(k)) * fs / n;
        den += m;
    }
    return num / den;
}

/// A vowel-like tone: harmonics of f weighted by a resonance at `formant` Hz.
fn vowel(x: []f32, fs: f64, f: f64, formant: f64) void {
    for (x, 0..) |*s, i| {
        const t: f64 = @floatFromInt(i);
        var v: f64 = 0;
        var k: f64 = 1;
        while (k * f < 6000) : (k += 1) {
            const fk = k * f;
            const env = 1 / (1 + std.math.pow(f64, (fk - formant) / 250, 2));
            v += env * @sin(2 * std.math.pi * fk * t / fs + k);
        }
        s.* = @floatCast(0.25 * v);
    }
}

test "formant: preserved at formant 1, moved with the pitch at formant 0" {
    const fs = 48_000.0;
    const x = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(x);
    vowel(x, fs, 150, 900);
    const c_in = centroid(x[20_000..], fs);
    var res: [2]f64 = undefined;
    for ([_]f32{ 1, 0 }, 0..) |fm, j| {
        const y = try testing.allocator.dupe(f32, x);
        defer testing.allocator.free(y);
        const z = try newTune(fs);
        defer testing.allocator.destroy(z);
        // force +3 semitones: 150 Hz ≈ D3 (50.0 → 50.04); target F3 = 53
        runBlocks(z, .{ .target_note = 53, .formant = fm }, y, 256);
        const f_out = meanHz(y[20_000..], fs);
        _ = f_out;
        res[j] = 1200 * @log2(centroid(y[20_000 + z.latency() ..], fs) / c_in);
    }
    std.debug.print("[tune] +3 st on a vowel: centroid moves {d:.0} c with formant=1, {d:.0} c with formant=0\n", .{ res[0], res[1] });
    try testing.expect(@abs(res[0]) < 80);
    try testing.expect(res[1] > 220);
}

// ---------------------------------------------------------------- shifter comparison (opt-in)

extern fn clock_gettime_nsec_np(clock: c_int) u64;

// PSOLA (this file) vs the M4 phase vocoder's re-pitch (`stretch.Pv`) for this job. Run with
// `TDAW_BENCH=1 zig build test-dsp -Doptimize=ReleaseFast`; numbers go to docs/m5/pitch.md.
test "bench: PSOLA vs stretch.Pv re-pitch (opt-in, TDAW_BENCH=1)" {
    if (std.c.getenv("TDAW_BENCH") == null) return error.SkipZigTest;
    const stretch = @import("stretch.zig");
    stretch.ensure();
    const gpa = testing.allocator;
    const fs = 48_000.0;
    const len = 48_000 * 10;
    const vow = try gpa.alloc(f32, len);
    defer gpa.free(vow);
    vowel(vow, fs, 150, 900);
    const sine = try gpa.alloc(f32, len);
    defer gpa.free(sine);
    const f_in = 220 * std.math.pow(f64, 2, 30.0 / 1200.0);
    for (sine, 0..) |*s, i| s.* = @floatCast(0.5 * @sin(2 * std.math.pi * f_in * @as(f64, @floatFromInt(i)) / fs));
    const y = try gpa.alloc(f32, len);
    defer gpa.free(y);
    const yr = try gpa.alloc(f32, len);
    defer gpa.free(yr);

    // PSOLA + pYIN: CPU on a stereo vowel, accuracy on the +30 c sine, formants on +3 st
    {
        const z = try newTune(fs);
        defer gpa.destroy(z);
        @memcpy(y, vow);
        @memcpy(yr, vow);
        const t0 = clock_gettime_nsec_np(8);
        var i: usize = 0;
        while (i < len) : (i += 256) z.process(.{ .scale = .major }, y[i..][0..256], yr[i..][0..256]);
        const ns: f64 = @floatFromInt(clock_gettime_nsec_np(8) - t0);
        std.debug.print("\n[cmp] PSOLA+pYIN: latency {d} smp ({d:.1} ms), CPU {d:.2} % of one core (stereo, 10 s in {d:.1} ms)\n", .{ z.latency(), @as(f64, @floatFromInt(z.latency())) / fs * 1000, ns / 1e9 / 10 * 100, ns / 1e6 });
    }
    // PV: constant oracle ratio (it cannot change ratio per frame without a reset)
    const v = try gpa.create(stretch.Pv);
    defer gpa.destroy(v);
    for ([_]u16{ 4096, 1024 }) |n| {
        const ratio = std.math.pow(f64, 2, -30.0 / 1200.0);
        const mk = struct {
            const ident = [_]f64{ 0, 1e9 };
            fn src(x: []const f32, r: f64, nn: u16, l: usize) stretch.Source {
                _ = l;
                return .{ .ch = .{ x, x }, .mono = true, .map = .{ .t = &ident, .s = &ident }, .origin = 0, .pitch = r, .algo = .pv, .pv = .{ .n = nn, .transients = false } };
            }
        };
        v.init();
        var s = mk.src(vow, 1, n, len);
        const t0 = clock_gettime_nsec_np(8);
        var t: usize = 0;
        s.pitch = std.math.pow(f64, 2, 3.0 / 12.0);
        while (t < len) : (t += 256) v.render(&s, 1, @intCast(t), y[t..][0..256], yr[t..][0..256]);
        const ns: f64 = @floatFromInt(clock_gettime_nsec_np(8) - t0);
        const cshift = 1200 * @log2(centroid(y[20_000..], fs) / centroid(vow[20_000..], fs));
        // accuracy on the sine with the oracle ratio
        v.init();
        s = mk.src(sine, ratio, n, len);
        t = 0;
        while (t < len) : (t += 256) v.render(&s, 2, @intCast(t), y[t..][0..256], yr[t..][0..256]);
        const err = 1200 * @log2(meanHz(y[12_000..96_000], fs) / 220);
        // lookahead: cut the source at X and find the first output sample that changes
        const cut = try gpa.dupe(f32, vow[0..96_000]);
        defer gpa.free(cut);
        @memset(cut[48_000..], 0);
        const ya = try gpa.alloc(f32, 96_000);
        defer gpa.free(ya);
        const yb = try gpa.alloc(f32, 96_000);
        defer gpa.free(yb);
        for ([_][]const f32{ vow[0..96_000], cut }, [_][]f32{ ya, yb }) |sx, out| {
            v.init();
            const ss = mk.src(sx, std.math.pow(f64, 2, 1.0 / 12.0), n, 96_000);
            t = 0;
            while (t < 96_000) : (t += 256) v.render(&ss, 3, @intCast(t), out[t..][0..256], yr[t..][0..256]);
        }
        var first: usize = 96_000;
        for (ya, yb, 0..) |a, b, k| if (a != b) {
            first = k;
            break;
        };
        // the pv keeps duration (output time k plays source time k), so lookahead = cut − first
        const look = 48_000.0 - @as(f64, @floatFromInt(first));
        std.debug.print("[cmp] stretch.Pv n={d}: lookahead {d:.0} smp ({d:.1} ms), CPU {d:.2} % (mono, 10 s in {d:.1} ms), oracle-ratio sine error {d:.3} c, +3 st vowel centroid moves {d:.0} c\n", .{ n, look, look / fs * 1000, ns / 1e9 / 10 * 100, ns / 1e6, err, cshift });
    }
}
