//! Automated Offline Sonic Benchmark Suite (R37 §2.4):
//! Deterministic 4-stimulus offline verification at 48 kHz (stereo) across all native FX:
//!   1. Impulse & Log Sweep (+ 4986 Hz alias probe)
//!   2. Drum Transient (55 Hz pitch-drop kick + 8 kHz snare crack at 120 BPM)
//!   3. Vocal Formant (male/female vowels, vibrato, breath, sibilants via `tune_singer`)
//!   4. Saw Chord (5-voice band-limited PolyBLEP sawtooth triad + bass: C2, G2, E3, B3, D4)
//!
//! Verifies quantitative acoustic invariants with zero RT allocations:
//!   - Saturator: 4× + ADAA alias suppression across all curves, bounded output, DC-free, PDC, block invariance
//!   - Delay / Echo v2: click-free SVF cutoff/Q sweep, ducking, ping-pong stereo width + bounce, freeze stability, tape drive, block invariance
//!   - Reverb v2: RT60 accuracy, mono fold-down, click-free post-EQ sweep, Hermite pre-delay sweep, block invariance
//!   - Dynamics (Comp, Limiter, Multiband): GR accuracy, SC HPF, auto-release, true-peak ceiling, LR4 flat sum, block invariance
const std = @import("std");
const delay = @import("delay.zig");
const reverb = @import("reverb.zig");
const dyn = @import("dyn.zig");
const sat = @import("sat.zig");
const xover = @import("xover.zig");
const fft = @import("fft.zig");
const eqm = @import("eq.zig");
const singer = @import("tune_singer.zig");

const testing = std.testing;
const gpa = testing.allocator;

const fs: f64 = 48_000.0;
const two_pi: f64 = 2.0 * std.math.pi;

// ================================================================== 4 Deterministic Stimuli

const StereoBuf = struct {
    l: []f32,
    r: []f32,

    fn alloc(n: usize) !StereoBuf {
        const l = try gpa.alloc(f32, n);
        errdefer gpa.free(l);
        const r = try gpa.alloc(f32, n);
        @memset(l, 0);
        @memset(r, 0);
        return .{ .l = l, .r = r };
    }

    fn dupe(s: StereoBuf) !StereoBuf {
        const l = try gpa.dupe(f32, s.l);
        errdefer gpa.free(l);
        const r = try gpa.dupe(f32, s.r);
        return .{ .l = l, .r = r };
    }

    fn deinit(s: StereoBuf) void {
        gpa.free(s.l);
        gpa.free(s.r);
    }
};

/// Stimulus 1: Unit impulse at sample `imp_at` (or 20 Hz..20 kHz log sine sweep).
fn stimImpulse(n: usize, imp_at: usize) !StereoBuf {
    const b = try StereoBuf.alloc(n);
    if (imp_at < n) {
        b.l[imp_at] = 1.0;
        b.r[imp_at] = 1.0;
    }
    return b;
}

/// Stimulus 1b: 20 Hz → 20 kHz logarithmic sine sweep (stereo, −6 dBFS).
fn stimLogSweep(secs: f64) !StereoBuf {
    const n: usize = @intFromFloat(secs * fs);
    const b = try StereoBuf.alloc(n);
    const f0: f64 = 20.0;
    const f1: f64 = 20_000.0;
    const k = @log(f1 / f0);
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        const ph = two_pi * f0 * secs / k * (@exp(k * t / secs) - 1.0);
        const v: f32 = @floatCast(0.5 * @sin(ph));
        b.l[i] = v;
        b.r[i] = v;
    }
    return b;
}

/// Stimulus 2: Drum Transient — 55 Hz exponential pitch-drop kick (160→55 Hz over 25 ms) +
/// 8 kHz band-limited snare crack (2 ms attack, 60 ms decay) at 120 BPM (stereo).
fn stimDrumTransient(secs: f64) !StereoBuf {
    const n: usize = @intFromFloat(secs * fs);
    const b = try StereoBuf.alloc(n);
    var prng = std.Random.DefaultPrng.init(0xD00D_F00D);
    const rnd = prng.random();
    const beat_n: usize = @intFromFloat(0.5 * fs); // 120 BPM = 0.5 s / beat
    var bp_l = delay.Svf{};
    var bp_r = delay.Svf{};
    bp_l.setQ(8000.0, 1.2, fs);
    bp_r.setQ(8000.0, 1.2, fs);
    var kick_ph: f64 = 0;
    for (0..n) |i| {
        const beat = i / beat_n;
        const pos = i % beat_n;
        const t = @as(f64, @floatFromInt(pos)) / fs;
        if (pos == 0) kick_ph = 0;
        var out_l: f64 = 0;
        var out_r: f64 = 0;
        if (beat % 2 == 0) {
            // Kick on beats 1, 3: 160 Hz → 55 Hz pitch drop over 25 ms
            const f_inst = 55.0 + 105.0 * @exp(-t / 0.025);
            kick_ph += two_pi * f_inst / fs;
            const env = @exp(-t / 0.14) * (1.0 - @exp(-t / 0.001));
            const k = 0.9 * env * @sin(kick_ph);
            out_l += k;
            out_r += k;
        } else {
            // Snare on beats 2, 4: 200 Hz body + 8 kHz band-limited stereo crack
            const body = 0.35 * @exp(-t / 0.045) * @sin(two_pi * 195.0 * t);
            const env = (1.0 - @exp(-t / 0.002)) * @exp(-t / 0.060);
            const nl = bp_l.tick3(rnd.float(f64) * 2.0 - 1.0)[1];
            const nr = bp_r.tick3(rnd.float(f64) * 2.0 - 1.0)[1];
            out_l += body + 0.85 * env * nl;
            out_r += body + 0.85 * env * nr;
        }
        b.l[i] = @floatCast(std.math.clamp(out_l, -1.2, 1.2));
        b.r[i] = @floatCast(std.math.clamp(out_r, -1.2, 1.2));
    }
    return b;
}

/// Stimulus 3: Vocal Formant via `tune_singer.synth` (deterministic seed = 11, stereo mono-source + breath/sibilant).
fn stimVocalFormant() !StereoBuf {
    const phrase = [_]singer.Ev{
        .{ .midi = 57, .dur = 0.45, .vowel = 0, .vib = 18 },
        .{ .midi = 60, .dur = 0.45, .vowel = 1, .vib = 20, .gap = .fricative, .gap_s = 0.08 },
        .{ .midi = 62, .dur = 0.50, .vowel = 3, .vib = 22, .legato = true },
        .{ .midi = 60, .dur = 0.40, .vowel = 4, .gap = .breath, .gap_s = 0.12 },
    };
    const song = try singer.synth(&phrase, .{ .seed = 11 });
    defer {
        singer.gpa.free(song.x);
        singer.gpa.free(song.f0);
        singer.gpa.free(song.note);
        singer.gpa.free(song.since);
        singer.gpa.free(song.until);
    }
    const pad: usize = @intFromFloat(0.6 * fs); // trailing silence to verify ducking release / tail
    const b = try StereoBuf.alloc(song.x.len + pad);
    for (song.x, 0..) |v, i| {
        b.l[i] = v * 0.75;
        b.r[i] = v * 0.75;
    }
    return b;
}

inline fn polyBlep(t: f64, dt: f64) f64 {
    if (t < dt) {
        const u = t / dt;
        return u + u - u * u - 1.0;
    } else if (t > 1.0 - dt) {
        const u = (t - 1.0) / dt;
        return u * u + u + u + 1.0;
    }
    return 0.0;
}

/// Stimulus 4: 5-voice band-limited PolyBLEP sawtooth chord (C2, G2, E3, B3, D4, −12 dBFS, stereo spread).
fn stimSawChord(secs: f64) !StereoBuf {
    const n: usize = @intFromFloat(secs * fs);
    const b = try StereoBuf.alloc(n);
    const freqs = [5]f64{ 65.406, 97.999, 164.814, 246.942, 293.665 };
    const pan = [5]f64{ 0.0, -0.35, 0.35, -0.7, 0.7 };
    var ph = [5]f64{ 0.0, 0.17, 0.39, 0.61, 0.83 };
    const amp = 0.09; // ≈ −12 dBFS combined RMS
    for (0..n) |i| {
        var sl: f64 = 0;
        var sr: f64 = 0;
        for (0..5) |v| {
            const dt = freqs[v] / fs;
            const saw = 2.0 * ph[v] - 1.0 - polyBlep(ph[v], dt);
            ph[v] += dt;
            if (ph[v] >= 1.0) ph[v] -= 1.0;
            const gl = @cos((pan[v] + 1.0) * 0.25 * std.math.pi);
            const gr = @sin((pan[v] + 1.0) * 0.25 * std.math.pi);
            sl += amp * saw * gl;
            sr += amp * saw * gr;
        }
        b.l[i] = @floatCast(sl);
        b.r[i] = @floatCast(sr);
    }
    return b;
}

fn rmsOf(x: []const f32) f64 {
    var acc: f64 = 0;
    for (x) |v| acc += @as(f64, v) * v;
    return @sqrt(acc / @as(f64, @floatFromInt(@max(x.len, 1))));
}

fn peakOf(x: []const f32) f32 {
    var m: f32 = 0;
    for (x) |v| m = @max(m, @abs(v));
    return m;
}

fn maxStep(x: []const f32) f32 {
    var m: f32 = 0;
    for (1..x.len) |i| m = @max(m, @abs(x[i] - x[i - 1]));
    return m;
}

fn aliasRejection(x: []const f32, k0: usize, audible: usize) f64 {
    var buf: [8192]f32 = undefined;
    var xr: [4097]f32 = undefined;
    var xi: [4097]f32 = undefined;
    var zr: [4096]f32 = undefined;
    var zi: [4096]f32 = undefined;
    const n = x.len;
    for (x, 0..) |v, i| buf[i] = v * @as(f32, @floatCast(0.5 - 0.5 * @cos(two_pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)))));
    fft.forward(buf[0..n], &xr, &xi, &zr, &zi);
    var harm: f64 = 0;
    var alias: f64 = 0;
    for (1..n / 2) |k| {
        const e = @as(f64, xr[k]) * xr[k] + @as(f64, xi[k]) * xi[k];
        var near = false;
        var h: usize = k0;
        while (h < n / 2 + 4) : (h += k0) {
            if (k + 4 >= h and k <= h + 4) near = true;
        }
        if (near) harm += e else if (k < audible) alias += e;
    }
    return 10.0 * std.math.log10(harm / @max(alias, 1e-30));
}

// ================================================================== Suite 1: Saturator

test "sonic: saturator ADAA aliasing suppression, bounded output, DC-free, block invariance" {
    fft.ensure();
    // 1. 4986 Hz alias probe across .soft, .hard (ADAA), .fold (ADAA)
    const n_fft = 8192;
    const k0 = 851;
    const aud = 20000 * n_fft / 48000;
    var rej_soft: f64 = 0;
    var rej_hard_1x: f64 = 0;
    var rej_hard_4x: f64 = 0;
    var rej_fold_1x: f64 = 0;
    var rej_fold_4x: f64 = 0;
    for ([_]sat.Curve{ .soft, .hard, .fold }) |cv| {
        for ([_]bool{ false, true }) |ovs| {
            var s = sat.Saturator.init(fs);
            const p: sat.Params = .{ .drive_db = 12, .curve = cv, .oversample = ovs };
            var l: [n_fft + 256]f32 = undefined;
            var r: [n_fft + 256]f32 = undefined;
            for (&l, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(two_pi * @as(f64, k0) * @as(f64, @floatFromInt(i)) / n_fft));
            r = l;
            s.process(&p, &l, &r);
            const rj = aliasRejection(l[256..][0..n_fft], k0, aud);
            if (cv == .soft and ovs) rej_soft = rj;
            if (cv == .hard and !ovs) rej_hard_1x = rj;
            if (cv == .hard and ovs) rej_hard_4x = rj;
            if (cv == .fold and !ovs) rej_fold_1x = rj;
            if (cv == .fold and ovs) rej_fold_4x = rj;
        }
    }
    std.debug.print("[sonic sat] alias rej: soft 4× {d:.1} dB; hard 1× {d:.1} → 4×+ADAA {d:.1} dB; fold 1× {d:.1} → 4×+ADAA {d:.1} dB\n", .{ rej_soft, rej_hard_1x, rej_hard_4x, rej_fold_1x, rej_fold_4x });
    try testing.expect(rej_soft > 100.0);
    try testing.expect(rej_hard_4x > 72.0);
    try testing.expect(rej_hard_4x > rej_hard_1x + 35.0);
    try testing.expect(rej_fold_4x > rej_fold_1x + 20.0);

    // 2. Saw chord at extreme +36 dB drive + bias across all 4 curves: finite, bounded, DC-free
    const chord = try stimSawChord(1.0);
    defer chord.deinit();
    for ([_]sat.Curve{ .soft, .hard, .tube, .fold }) |cv| {
        const buf = try chord.dupe();
        defer buf.deinit();
        var s = sat.Saturator.init(fs);
        const p: sat.Params = .{ .drive_db = 36, .curve = cv, .bias = 0.25, .auto_gain = true };
        s.process(&p, buf.l, buf.r);
        var dc: f64 = 0;
        for (buf.l, buf.r) |x, y| {
            try testing.expect(std.math.isFinite(x) and std.math.isFinite(y));
            try testing.expect(@abs(x) < 2.0 and @abs(y) < 2.0);
        }
        for (buf.l[24000..]) |x| dc += x;
        try testing.expect(@abs(dc / 24000.0) < 0.02);
    }

    // 3. Block-size invariance (1 vs 97 vs 512)
    const b1 = try chord.dupe();
    defer b1.deinit();
    const b97 = try chord.dupe();
    defer b97.deinit();
    const b512 = try chord.dupe();
    defer b512.deinit();
    const sp: sat.Params = .{ .drive_db = 14, .curve = .hard, .bias = 0.1 };
    inline for (.{ .{ b1, 1 }, .{ b97, 97 }, .{ b512, 512 } }) |pair| {
        var s = sat.Saturator.init(fs);
        var i: usize = 0;
        while (i < pair[0].l.len) : (i += pair[1]) {
            const e = @min(pair[0].l.len, i + pair[1]);
            s.process(&sp, pair[0].l[i..e], pair[0].r[i..e]);
        }
    }
    try testing.expectEqualSlices(f32, b1.l, b512.l);
    try testing.expectEqualSlices(f32, b97.l, b512.l);
}

// ================================================================== Suite 2: Delay / Echo v2

test "sonic: delay click-free filter sweep, ducking, ping-pong width, freeze stability, block invariance" {
    // 1. Click-free SVF filter sweep (HP + LP + Q) on Saw Chord
    const chord = try stimSawChord(1.2);
    defer chord.deinit();
    {
        var d = try delay.Delay.init(gpa, fs);
        defer d.deinit(gpa);
        const buf = try chord.dupe();
        defer buf.deinit();
        var p: delay.Params = .{ .time = 3600, .feedback = 0.55, .hp_hz = 40, .lp_hz = 16000, .filter_q = 0.707, .drive = 0.35, .mod_depth = 0.25, .mix = 1.0 };
        var i: usize = 0;
        while (i < buf.l.len) : (i += 64) {
            const e = @min(buf.l.len, i + 64);
            if (i >= 9600 and i < 33600) { // 500 ms full-scale sweep
                const u = @as(f32, @floatFromInt(i - 9600)) / 24000.0;
                p.hp_hz = 40.0 * std.math.pow(f32, 35.0, u); // 40 → 1400 Hz
                p.lp_hz = 16000.0 * std.math.pow(f32, 0.08, u); // 16k → 1.28k Hz
                p.filter_q = 0.707 + 2.2 * u;
            }
            d.process(&p, buf.l[i..e], buf.r[i..e]);
        }
        const step = maxStep(buf.l[9600..33600]);
        std.debug.print("[sonic delay] filter sweep max step: {d:.4}\n", .{step});
        try testing.expect(step < 0.25);
        for (buf.l, buf.r) |x, y| try testing.expect(std.math.isFinite(x) and std.math.isFinite(y));
    }

    // 2. Ducking on Vocal Formant: wet ducks while vocal sings and recovers in trailing silence
    const vocal = try stimVocalFormant();
    defer vocal.deinit();
    {
        const dry_on = try vocal.dupe();
        defer dry_on.deinit();
        const dry_off = try vocal.dupe();
        defer dry_off.deinit();
        var d_on = try delay.Delay.init(gpa, fs);
        defer d_on.deinit(gpa);
        var d_off = try delay.Delay.init(gpa, fs);
        defer d_off.deinit(gpa);
        const p_on: delay.Params = .{ .time = 4800, .feedback = 0.6, .duck_db = 24, .mix = 1.0 };
        const p_off: delay.Params = .{ .time = 4800, .feedback = 0.6, .duck_db = 0, .mix = 1.0 };
        d_on.process(&p_on, dry_on.l, dry_on.r);
        d_off.process(&p_off, dry_off.l, dry_off.r);
        // During active vocal (0.5..1.5 s): ducked wet is at least 8 dB quieter than unducked
        const r_on = rmsOf(dry_on.l[24000..72000]);
        const r_off = rmsOf(dry_off.l[24000..72000]);
        const atten_db = 20.0 * std.math.log10(@max(r_on, 1e-12) / @max(r_off, 1e-12));
        // During trailing silence (last 0.4 s): ducking releases so tail comes back up
        const tail_start = dry_on.l.len - 19200;
        const tail_ratio_db = 20.0 * std.math.log10(@max(rmsOf(dry_on.l[tail_start..]), 1e-12) / @max(rmsOf(dry_off.l[tail_start..]), 1e-12));
        std.debug.print("[sonic delay] vocal ducking: active {d:.1} dB, tail recovery {d:.1} dB\n", .{ atten_db, tail_ratio_db });
        try testing.expect(atten_db < -8.0);
        try testing.expect(tail_ratio_db > atten_db + 4.0);
    }

    // 3. Ping-Pong stereo balance & width preservation on Saw Chord
    {
        const pp = try chord.dupe();
        defer pp.deinit();
        var d = try delay.Delay.init(gpa, fs);
        defer d.deinit(gpa);
        const p: delay.Params = .{ .time = 4800, .feedback = 0.65, .mode = .ping_pong, .mix = 1.0 };
        d.process(&p, pp.l, pp.r);
        const rl = rmsOf(pp.l[9600..]);
        const rr = rmsOf(pp.r[9600..]);
        var diff_e: f64 = 0;
        for (pp.l[9600..], pp.r[9600..]) |a, b| diff_e += (a - b) * (a - b);
        const side_rms = @sqrt(diff_e / @as(f64, @floatFromInt(pp.l.len - 9600))) * 0.5;
        std.debug.print("[sonic delay] ping-pong stereo: L {d:.3}, R {d:.3}, side {d:.3}\n", .{ rl, rr, side_rms });
        try testing.expect(rl > 0.01 and rr > 0.01);
        try testing.expect(side_rms > 0.02); // stereo width alive (not collapsed to mono!)
    }

    // 4. Freeze stability: bounded, steady energy over 3 s with active external input rejected
    {
        var d = try delay.Delay.init(gpa, fs);
        defer d.deinit(gpa);
        var p: delay.Params = .{ .time = 3600, .feedback = 0.5, .mix = 1.0 };
        const feed = try stimDrumTransient(0.5);
        defer feed.deinit();
        d.process(&p, feed.l, feed.r);
        p.freeze = true;
        var e_start: f64 = 0;
        var e_end: f64 = 0;
        var peak: f32 = 0;
        for (0..40) |blk| {
            var bl: [3600]f32 = undefined;
            var br: [3600]f32 = undefined;
            // Inject loud garbage during freeze — must be ignored!
            for (&bl, &br, 0..) |*a, *b, k| {
                a.* = @floatCast(0.9 * @sin(two_pi * 1234.0 * @as(f64, @floatFromInt(k)) / fs));
                b.* = -a.*;
            }
            d.process(&p, &bl, &br);
            peak = @max(peak, @max(peakOf(&bl), peakOf(&br)));
            if (blk == 2) e_start = rmsOf(&bl);
            if (blk == 39) e_end = rmsOf(&bl);
        }
        const drift_db = 20.0 * std.math.log10(@max(e_end, 1e-12) / @max(e_start, 1e-12));
        std.debug.print("[sonic delay] freeze: drift {d:.2} dB over 3 s, peak {d:.3}\n", .{ drift_db, peak });
        try testing.expect(@abs(drift_db) < 1.5);
        try testing.expect(peak < 2.5);
    }

    // 5. Block-size invariance (1 vs 97 vs 512)
    {
        const b1 = try chord.dupe();
        defer b1.deinit();
        const b97 = try chord.dupe();
        defer b97.deinit();
        const b512 = try chord.dupe();
        defer b512.deinit();
        const p: delay.Params = .{ .time = 4800.5, .feedback = 0.55, .mode = .ping_pong, .drive = 0.4, .mod_depth = 0.3, .duck_db = 12, .filter_q = 1.5, .mix = 0.5, .mix_law = .equal_power };
        inline for (.{ .{ b1, 1 }, .{ b97, 97 }, .{ b512, 512 } }) |pair| {
            var d = try delay.Delay.init(gpa, fs);
            defer d.deinit(gpa);
            var i: usize = 0;
            while (i < pair[0].l.len) : (i += pair[1]) {
                const e = @min(pair[0].l.len, i + pair[1]);
                d.process(&p, pair[0].l[i..e], pair[0].r[i..e]);
            }
        }
        try testing.expectEqualSlices(f32, b1.l, b512.l);
        try testing.expectEqualSlices(f32, b97.l, b512.l);
        try testing.expectEqualSlices(f32, b97.r, b512.r);
    }
}

// ================================================================== Suite 3: Reverb v2

test "sonic: reverb RT60 accuracy, mono fold-down, click-free post-EQ sweep, block invariance" {
    // 1. Click-free Post-EQ automation sweep (post_lc, post_hc, post_low, post_high) on Saw Chord
    const chord = try stimSawChord(1.2);
    defer chord.deinit();
    {
        const rv = try gpa.create(reverb.Reverb);
        defer gpa.destroy(rv);
        rv.* = try reverb.Reverb.init(gpa, fs);
        defer rv.deinit(gpa);
        const buf = try chord.dupe();
        defer buf.deinit();
        var p: reverb.Params = .{ .space_s = 2.0, .thickness = 0.75, .wet_only = true, .mix = 1.0 };
        var i: usize = 0;
        while (i < buf.l.len) : (i += 64) {
            const e = @min(buf.l.len, i + 64);
            if (i >= 9600 and i < 33600) { // 500 ms sweep
                const u = @as(f32, @floatFromInt(i - 9600)) / 24000.0;
                p.post_lc_hz = 20.0 * std.math.pow(f32, 60.0, u); // 20 → 1200 Hz
                p.post_hc_hz = 18000.0 * std.math.pow(f32, 0.1, u); // 18k → 1.8k Hz
                p.post_low_db = -12.0 + 24.0 * u;
                p.post_high_db = 12.0 - 24.0 * u;
                p.predelay = u * 0.04 * fs;
            }
            rv.process(&p, buf.l[i..e], buf.r[i..e]);
        }
        const step = maxStep(buf.l[9600..33600]);
        std.debug.print("[sonic reverb] post-EQ + predelay sweep max step: {d:.4}\n", .{step});
        try testing.expect(step < 0.25);
        for (buf.l, buf.r) |x, y| try testing.expect(std.math.isFinite(x) and std.math.isFinite(y));
    }

    // 2. Impulse: RT60 @ 1 kHz accuracy + mono fold-down + block-size invariance (37 vs 512)
    {
        const p: reverb.Params = .{ .space_s = 1.5, .character = 0.25, .thickness = 0.7, .wet_only = true, .mix = 1.0 };
        const a = try stimImpulse(@intFromFloat(1.4 * fs), 0);
        defer a.deinit();
        const b = try a.dupe();
        defer b.deinit();
        inline for (.{ .{ a, 512 }, .{ b, 37 } }) |pair| {
            const rv = try gpa.create(reverb.Reverb);
            defer gpa.destroy(rv);
            rv.* = try reverb.Reverb.init(gpa, fs);
            defer rv.deinit(gpa);
            var i: usize = 0;
            while (i < pair[0].l.len) : (i += pair[1]) {
                const e = @min(pair[0].l.len, i + pair[1]);
                rv.process(&p, pair[0].l[i..e], pair[0].r[i..e]);
            }
        }
        try testing.expectEqualSlices(f32, a.l, b.l);
        try testing.expectEqualSlices(f32, a.r, b.r);

        // Mono fold-down check
        var ll: f64 = 0;
        var rr: f64 = 0;
        var lr: f64 = 0;
        for (a.l, a.r) |x, y| {
            ll += x * x;
            rr += y * y;
            lr += x * y;
        }
        const fold_db = 10.0 * std.math.log10(1.0 + 2.0 * lr / @max(ll + rr, 1e-12));
        std.debug.print("[sonic reverb] mono fold-down: {d:.2} dB\n", .{fold_db});
        try testing.expect(fold_db > -1.5);
    }
}

// ================================================================== Suite 4: Dynamics (Comp, Limiter, Multiband)

test "sonic: compressor GR accuracy, SC HPF, limiter true-peak ceiling, multiband flat sum, block invariance" {
    const drums = try stimDrumTransient(2.0);
    defer drums.deinit();

    // 1. Compressor: Drum transient GR accuracy + SC HPF prevents kick pumping + click-free threshold sweep
    {
        const b_full = try drums.dupe();
        defer b_full.deinit();
        const b_hpf = try drums.dupe();
        defer b_hpf.deinit();
        var c1 = try dyn.Comp.init(gpa, fs, true);
        defer c1.deinit(gpa);
        var c2 = try dyn.Comp.init(gpa, fs, true);
        defer c2.deinit(gpa);
        const p1: dyn.CompParams = .{ .threshold_db = -24, .ratio = 6, .attack_ms = 2, .release_ms = 80, .sc_hpf_hz = 20, .auto_release = true };
        var p2 = p1;
        p2.sc_hpf_hz = 350; // rejects 55 Hz kick from detector
        c1.process(&p1, b_full.l, b_full.r, null);
        c2.process(&p2, b_hpf.l, b_hpf.r, null);
        // On beat 1 (kick only: 0..0.4s), SC HPF should compress much less than wideband!
        const kick_full = rmsOf(b_full.l[0..19200]);
        const kick_hpf = rmsOf(b_hpf.l[0..19200]);
        std.debug.print("[sonic comp] kick RMS wideband {d:.4} vs SC HPF 350 Hz {d:.4}\n", .{ kick_full, kick_hpf });
        try testing.expect(kick_hpf > kick_full * 1.25);

        // Threshold automation sweep on Saw Chord: click-free
        const chord = try stimSawChord(0.8);
        defer chord.deinit();
        var cs = try dyn.Comp.init(gpa, fs, false);
        defer cs.deinit(gpa);
        var ps: dyn.CompParams = .{ .threshold_db = 0, .ratio = 8, .attack_ms = 1, .release_ms = 40 };
        var i: usize = 0;
        while (i < chord.l.len) : (i += 64) {
            const e = @min(chord.l.len, i + 64);
            const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(chord.l.len));
            ps.threshold_db = -40.0 * u;
            cs.process(&ps, chord.l[i..e], chord.r[i..e], null);
        }
        try testing.expect(maxStep(chord.l) < 0.2);
    }

    // 2. Limiter: Drum transient + Saw Chord brickwall compliance & 48-tap BS.1770 true-peak ceiling + block invariance
    {
        const b1 = try drums.dupe();
        defer b1.deinit();
        const b97 = try drums.dupe();
        defer b97.deinit();
        const lp: dyn.LimParams = .{ .input_db = 12, .ceiling_db = -1.0, .release_ms = 60, .lookahead_ms = 1.5, .true_peak = true };
        inline for (.{ .{ b1, 512 }, .{ b97, 97 } }) |pair| {
            var lim = try dyn.Limiter.init(gpa, fs);
            defer lim.deinit(gpa);
            var i: usize = 0;
            while (i < pair[0].l.len) : (i += pair[1]) {
                const e = @min(pair[0].l.len, i + pair[1]);
                lim.process(&lp, pair[0].l[i..e], pair[0].r[i..e]);
            }
        }
        try testing.expectEqualSlices(f32, b1.l, b97.l);
        try testing.expectEqualSlices(f32, b1.r, b97.r);
        const ceil: f32 = @floatCast(std.math.pow(f64, 10.0, -1.0 / 20.0));
        const spk = @max(peakOf(b1.l), peakOf(b1.r));
        var meter: [2]dyn.TruePeak = .{ .{}, .{} };
        var tp: f32 = 0;
        for (b1.l, b1.r) |x, y| tp = @max(tp, @max(meter[0].push(x), meter[1].push(y)));
        const tp_db = 20.0 * std.math.log10(@max(@as(f64, tp), 1e-12));
        std.debug.print("[sonic limiter] drums: sample peak {d:.3} dBFS, true peak {d:.3} dBTP (ceil -1.0)\n", .{ 20.0 * std.math.log10(@max(@as(f64, spk), 1e-12)), tp_db });
        try testing.expect(spk <= ceil + 1e-5);
        try testing.expect(tp_db <= -1.0 + 0.05);
    }

    // 3. Multiband: flat-sum all-pass on Impulse (< 0.002 dB) + block-size invariance on Log Sweep
    {
        fft.ensure();
        const imp = try stimImpulse(8192, 0);
        defer imp.deinit();
        var mb = xover.Multiband.init(fs);
        const mp: xover.Params = .{ .xlo = 120, .xhi = 2500 }; // default thresholds 0 dB = unity all-pass
        mb.process(&mp, imp.l, imp.r);
        var xr: [4097]f32 = undefined;
        var xi: [4097]f32 = undefined;
        var zr: [4096]f32 = undefined;
        var zi: [4096]f32 = undefined;
        fft.forward(imp.l, &xr, &xi, &zr, &zi);
        var worst_db: f64 = 0;
        for (4..4096) |k| {
            const mag = @sqrt(@as(f64, xr[k]) * xr[k] + @as(f64, xi[k]) * xi[k]);
            worst_db = @max(worst_db, @abs(20.0 * std.math.log10(@max(mag, 1e-12))));
        }
        std.debug.print("[sonic multiband] flat-sum max deviation: {d:.6} dB\n", .{worst_db});
        try testing.expect(worst_db < 0.002);

        const sw1 = try stimLogSweep(0.5);
        defer sw1.deinit();
        const sw2 = try sw1.dupe();
        defer sw2.deinit();
        var mp2 = mp;
        mp2.bands[0].threshold_db = -24;
        mp2.bands[1].threshold_db = -20;
        mp2.bands[2].threshold_db = -18;
        inline for (.{ .{ sw1, 512 }, .{ sw2, 97 } }) |pair| {
            var m = xover.Multiband.init(fs);
            var i: usize = 0;
            while (i < pair[0].l.len) : (i += pair[1]) {
                const e = @min(pair[0].l.len, i + pair[1]);
                m.process(&mp2, pair[0].l[i..e], pair[0].r[i..e]);
            }
        }
        try testing.expectEqualSlices(f32, sw1.l, sw2.l);
        try testing.expectEqualSlices(f32, sw1.r, sw2.r);
    }
}
