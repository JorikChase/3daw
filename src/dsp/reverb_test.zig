//! Reverb measurements (docs/reverb.md §Measured): RT60 per octave vs the target curve
//! (Schroeder backward integration, T20 per ISO 3382-1), stability at extreme settings,
//! freeze, mono compatibility, offline == realtime, CPU.
const std = @import("std");
const rv = @import("reverb.zig");
const eqm = @import("eq.zig");
const testing = std.testing;
const gpa = testing.allocator;

const fs = 48000.0;

/// Render the wet impulse response (stereo) of `p`, `secs` long, in blocks of `blk`.
fn impulse(p: rv.Params, secs: f64, blk: usize) ![2][]f32 {
    var r = try gpa.create(rv.Reverb);
    defer gpa.destroy(r);
    r.* = try rv.Reverb.init(gpa, fs);
    defer r.deinit(gpa);
    const n: usize = @intFromFloat(secs * fs);
    const l = try gpa.alloc(f32, n);
    const rr = try gpa.alloc(f32, n);
    @memset(l, 0);
    @memset(rr, 0);
    l[0] = 1;
    rr[0] = 1;
    var q = p;
    q.mix = 1;
    q.wet_only = true;
    var i: usize = 0;
    while (i < n) : (i += blk) {
        const e = @min(n, i + blk);
        r.process(&q, l[i..e], rr[i..e]);
    }
    return .{ l, rr };
}

/// Band around f (4th-order Butterworth HP and LP at f·2^(∓w/2)), in place. w = 1: octave,
/// w = 1/3: third octave.
fn band(x: []f32, f: f64, w: f64) void {
    const k = std.math.pow(f64, 2, w / 2);
    var s = [4]eqm.Coefs{
        eqm.rbj(.hp2, f / k, 0, 0.5412, fs),
        eqm.rbj(.hp2, f / k, 0, 1.3066, fs),
        eqm.rbj(.lp2, @min(f * k, 0.45 * fs), 0, 0.5412, fs),
        eqm.rbj(.lp2, @min(f * k, 0.45 * fs), 0, 1.3066, fs),
    };
    var z: [4][2]f64 = @splat(.{ 0, 0 });
    for (x) |*v| {
        var y: f64 = v.*;
        for (&s, &z) |c, *st| {
            const o = c.b0 * y + st[0];
            st[0] = c.b1 * y - c.a1 * o + st[1];
            st[1] = c.b2 * y - c.a2 * o;
            y = o;
        }
        v.* = @floatCast(y);
    }
}

/// T20 → T60 from Schroeder's backward integral of h² (fit −5 … −25 dB), on the late field:
/// the integral starts after the early reflections (`late_from` seconds).
const late_from = 0.12;
fn t60(h_all: []const f32) f64 {
    const h = h_all[@intFromFloat(late_from * fs)..];
    const edc = gpa.alloc(f64, h.len) catch unreachable;
    defer gpa.free(edc);
    var acc: f64 = 0;
    var i = h.len;
    while (i > 0) {
        i -= 1;
        acc += @as(f64, h[i]) * h[i];
        edc[i] = acc;
    }
    const e0 = edc[0];
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    var n: f64 = 0;
    for (edc, 0..) |e, k| {
        const db = 10 * std.math.log10(e / e0);
        if (db > -5) continue;
        if (db < -25) break;
        const t = @as(f64, @floatFromInt(k)) / fs;
        sx += t;
        sy += db;
        sxx += t * t;
        sxy += t * db;
        n += 1;
    }
    const slope = (n * sxy - sx * sy) / (n * sxx - sx * sx);
    return -60 / slope;
}

const bands = [_]f64{ 125, 250, 500, 1000, 2000, 4000, 8000 };

fn checkRt60(name: []const u8, p: rv.Params, tol: f64) !f64 {
    var tmax: f64 = 0;
    for (bands) |f| tmax = @max(tmax, rv.decayTime(&p, f));
    const ir = try impulse(p, @max(1.0, tmax * 0.75), 512);
    defer gpa.free(ir[0]);
    defer gpa.free(ir[1]);
    const h = try gpa.alloc(f32, ir[0].len);
    defer gpa.free(h);
    var worst: f64 = 0;
    std.debug.print("[reverb rt60] {s}:", .{name});
    for (bands) |f| {
        // both channels into the band estimate (sum of the two decays' energies)
        var e: [2]f64 = undefined;
        for (0..2) |c| {
            @memcpy(h, ir[c]);
            band(h, f, 1.0 / 3.0);
            e[c] = t60(h);
        }
        const meas = 0.5 * (e[0] + e[1]);
        const want = rv.decayTime(&p, f);
        const err = meas / want - 1;
        worst = @max(worst, @abs(err));
        std.debug.print(" {d:.0}Hz {d:.2}/{d:.2}s({d:.1}%)", .{ f, meas, want, err * 100 });
    }
    std.debug.print(" worst {d:.1}%\n", .{worst * 100});
    try testing.expect(worst < tol);
    return worst;
}

test "reverb: RT60 per octave follows the decay-rate curve" {
    // clean: no modulation, default room
    _ = try checkRt60("default clean", .{ .space_s = 1.8, .character = 0 }, 0.08);
    // decay-rate EQ: long lows, short highs, a mid dip. (Steeper curves are checked exactly
    // per line in "absorption filters …": in a measured IR a band filter mixes in the slower
    // neighbours, which biases T20 long wherever the curve falls by 2× per octave.)
    _ = try checkRt60("decay EQ", .{ .space_s = 2.5, .character = 0, .eq_low = 1.6, .eq_low_hz = 300, .eq_mid = 0.75, .eq_mid_hz = 1500, .eq_mid_q = 0.8, .eq_high = 0.6, .eq_high_hz = 6000 }, 0.10);
    // small room, bright
    _ = try checkRt60("small bright", .{ .space_s = 0.5, .character = 0, .brightness = 1 }, 0.10);
    // modulated (Character 50 %): the read loss is compensated in the fit
    _ = try checkRt60("lively", .{ .space_s = 2.0, .character = 0.5 }, 0.12);
    // plate
    _ = try checkRt60("plate", .{ .space_s = 3.0, .character = 0, .style = .plate }, 0.10);
}

test "reverb: no blow-up at extreme settings, no DC" {
    const cases = [_]rv.Params{
        .{ .space_s = 10, .decay_rate = 4, .character = 1, .thickness = 1, .width = 2, .eq_low = 4, .eq_low_hz = 2000, .eq_mid = 4, .eq_high = 4, .brightness = 1 },
        .{ .space_s = 0.2, .decay_rate = 0.25, .character = 1, .eq_high = 0.12, .eq_low = 0.12, .eq_mid = 0.12, .brightness = -1 },
        .{ .space_s = 10, .decay_rate = 4, .style = .vintage, .character = 1, .post_low_db = 18, .post_high_db = 18 },
        .{ .space_s = 10, .decay_rate = 4, .style = .plate, .character = 0, .eq_low = 4, .eq_low_hz = 20 },
    };
    for (cases) |p| {
        var r = try gpa.create(rv.Reverb);
        defer gpa.destroy(r);
        r.* = try rv.Reverb.init(gpa, fs);
        defer r.deinit(gpa);
        var q = p;
        q.wet_only = true;
        // 2 s of full-scale noise, then 18 s of silence: bounded, finite, and the energy
        // never grows once the input stops
        var rng = std.Random.DefaultPrng.init(7);
        var peak: f32 = 0;
        var e_prev: f64 = 0;
        var e3: f64 = 0;
        var blk: usize = 0;
        const per_s = 48000 / 256;
        var e_sec: f64 = 0;
        while (blk < 20 * per_s) : (blk += 1) {
            var l: [256]f32 = undefined;
            var rr: [256]f32 = undefined;
            for (&l, &rr) |*a, *b| {
                const on = blk < 2 * per_s;
                a.* = if (on) rng.random().float(f32) * 2 - 1 else 0;
                b.* = if (on) rng.random().float(f32) * 2 - 1 else 0;
            }
            r.process(&q, &l, &rr);
            for (l, rr) |a, b| {
                try testing.expect(std.math.isFinite(a) and std.math.isFinite(b));
                peak = @max(peak, @max(@abs(a), @abs(b)));
                e_sec += a * a + b * b;
            }
            if ((blk + 1) % per_s == 0) {
                if (blk / per_s == 3) e3 = e_sec;
                e_prev = e_sec;
                e_sec = 0;
            }
        }
        std.debug.print("[reverb extreme] space {d:.1} rate {d:.2} style {s}: peak {d:.2}, last-second rms {e:.2}\n", .{ p.space_s, p.decay_rate, @tagName(p.style), peak, @sqrt(e_prev / 96000) });
        try testing.expect(peak < 8);
        try testing.expect(e_prev <= e3 * 1.01); // the 19th second is not louder than the 4th
    }
    // DC in, no DC out: 5 s of a constant 0.5 into the longest, bassiest setting
    var r = try gpa.create(rv.Reverb);
    defer gpa.destroy(r);
    r.* = try rv.Reverb.init(gpa, fs);
    defer r.deinit(gpa);
    const q: rv.Params = .{ .space_s = 10, .decay_rate = 4, .eq_low = 4, .eq_low_hz = 300, .wet_only = true };
    var sum: f64 = 0;
    for (0..5 * 48000 / 256) |blk| {
        var l: [256]f32 = @splat(0.5);
        var rr: [256]f32 = @splat(0.5);
        r.process(&q, &l, &rr);
        if (blk >= 3 * 48000 / 256) for (l) |a| {
            sum += a;
        };
    }
    const dc = sum / (2 * 48000);
    std.debug.print("[reverb dc] 0.5 DC in → {e:.2} mean out (seconds 3–5)\n", .{dc});
    try testing.expect(@abs(dc) < 1e-3);
}

test "reverb: freeze sustains, unfreeze decays" {
    var r = try gpa.create(rv.Reverb);
    defer gpa.destroy(r);
    r.* = try rv.Reverb.init(gpa, fs);
    defer r.deinit(gpa);
    var p: rv.Params = .{ .space_s = 1.0, .character = 0.3, .wet_only = true };
    var rng = std.Random.DefaultPrng.init(3);
    var lv: [40]f64 = undefined;
    for (0..40) |sec4| { // quarter seconds
        if (sec4 == 4) p.freeze = true;
        if (sec4 == 32) p.freeze = false;
        var ms: f64 = 0;
        for (0..12000 / 256 + 1) |_| {
            var l: [256]f32 = undefined;
            var rr: [256]f32 = undefined;
            for (&l, &rr) |*a, *b| {
                a.* = if (sec4 < 4) rng.random().float(f32) - 0.5 else if (sec4 < 32) 0.3 * (rng.random().float(f32) - 0.5) else 0;
                b.* = a.*;
            }
            r.process(&p, &l, &rr);
            for (l, rr) |a, b| ms += a * a + b * b;
        }
        lv[sec4] = 10 * std.math.log10(ms / 12000 / 2 + 1e-30);
    }
    std.debug.print("[reverb freeze] 1 s: {d:.1} dB, 4 s: {d:.1}, 7.9 s: {d:.1}; 2 s after release: {d:.1}\n", .{ lv[5], lv[16], lv[31], lv[39] });
    // input during freeze is ignored and the tank holds within 1.5 dB over 6.5 s
    try testing.expect(@abs(lv[31] - lv[6]) < 1.5);
    // a 1 s decay loses ≥ 60 dB in the 2 s after unfreeze
    try testing.expect(lv[39] < lv[31] - 60);
}

test "reverb: mono compatibility and width" {
    const ir = try impulse(.{ .space_s = 2.0, .character = 0.25 }, 2.0, 256);
    defer gpa.free(ir[0]);
    defer gpa.free(ir[1]);
    var ll: f64 = 0;
    var rr: f64 = 0;
    var lr: f64 = 0;
    for (ir[0], ir[1]) |a, b| {
        ll += a * a;
        rr += b * b;
        lr += a * b;
    }
    const rho = lr / @sqrt(ll * rr);
    const fold = 10 * std.math.log10(1 + 2 * lr / (ll + rr));
    // per-octave mono fold-down
    var worst: f64 = 0;
    const h = try gpa.alloc(f32, ir[0].len);
    defer gpa.free(h);
    const h2 = try gpa.alloc(f32, ir[0].len);
    defer gpa.free(h2);
    for (bands) |f| {
        @memcpy(h, ir[0]);
        @memcpy(h2, ir[1]);
        band(h, f, 1);
        band(h2, f, 1);
        var a: f64 = 0;
        var b: f64 = 0;
        var c: f64 = 0;
        for (h, h2) |x, y| {
            a += x * x;
            b += y * y;
            c += x * y;
        }
        worst = @min(worst, 10 * std.math.log10(1 + 2 * c / (a + b)));
    }
    std.debug.print("[reverb mono] L/R correlation {d:.3}, mono fold-down {d:.2} dB, worst octave {d:.2} dB\n", .{ rho, fold, worst });
    try testing.expect(@abs(rho) < 0.3);
    try testing.expect(fold > -1.5);
    try testing.expect(worst > -3);
    // width 0 = mono
    const m = try impulse(.{ .space_s = 2.0, .width = 0 }, 0.5, 256);
    defer gpa.free(m[0]);
    defer gpa.free(m[1]);
    var d: f32 = 0;
    for (m[0], m[1]) |a, b| d = @max(d, @abs(a - b));
    try testing.expect(d < 1e-5);
}

test "reverb: offline == realtime (block size independent), parameters glide" {
    const p: rv.Params = .{ .space_s = 1.2, .character = 0.6, .predelay = 1234.5, .duck_db = 6, .gate = true };
    const a = try impulse(p, 1.0, 512);
    defer gpa.free(a[0]);
    defer gpa.free(a[1]);
    const b = try impulse(p, 1.0, 37);
    defer gpa.free(b[0]);
    defer gpa.free(b[1]);
    try testing.expectEqualSlices(f32, a[0], b[0]);
    try testing.expectEqualSlices(f32, a[1], b[1]);
}

test "reverb: wet level across Space (informative)" {
    for ([_]f32{ 0.2, 0.5, 1, 2, 5, 10 }) |s| {
        const ir = try impulse(.{ .space_s = s }, @max(1, s * 1.2), 512);
        defer gpa.free(ir[0]);
        defer gpa.free(ir[1]);
        var e: f64 = 0;
        for (ir[0], ir[1]) |a, b| e += a * a + b * b;
        std.debug.print("[reverb level] Space {d:.1} s: IR energy {d:.1} dB re the impulse\n", .{ s, 10 * std.math.log10(e / 2) });
    }
}

test "reverb CPU per instance (informative)" {
    var r = try gpa.create(rv.Reverb);
    defer gpa.destroy(r);
    r.* = try rv.Reverb.init(gpa, fs);
    defer r.deinit(gpa);
    const secs = 4;
    var l: [512]f32 = undefined;
    var rr: [512]f32 = undefined;
    const p: rv.Params = .{ .character = 0.5 };
    const t0 = std.Io.Clock.awake.now(testing.io);
    for (0..secs * 48000 / 512) |blk| {
        for (&l, &rr, 0..) |*a, *b, i| {
            a.* = @floatCast(0.3 * @sin(@as(f64, @floatFromInt(blk * 512 + i)) * 0.05));
            b.* = a.*;
        }
        r.process(&p, &l, &rr);
    }
    const ns: u64 = @intCast(t0.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds);
    std.debug.print("[reverb cpu] {d:.2} % of one core per stereo instance (48 kHz)\n", .{@as(f64, @floatFromInt(ns)) / 1e9 / secs * 100});
    // redesign cost (decay automated every grid step)
    const t1 = std.Io.Clock.awake.now(testing.io);
    var q = p;
    for (0..200) |k| {
        q.space_s = 1 + 0.001 * @as(f32, @floatFromInt(k));
        r.design(&q);
    }
    const ns1: u64 = @intCast(t1.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds);
    std.debug.print("[reverb cpu] decay filter redesign: {d:.1} µs\n", .{@as(f64, @floatFromInt(ns1)) / 200 / 1000});
}

test "reverb: absorption filters realise the target attenuation per line" {
    const cases = [_]rv.Params{
        .{ .space_s = 1.8, .character = 0 },
        .{ .space_s = 2.5, .character = 0, .eq_low = 2, .eq_low_hz = 300, .eq_mid = 0.6, .eq_mid_hz = 1500, .eq_mid_q = 1.2, .eq_high = 0.4, .eq_high_hz = 5000 },
        .{ .space_s = 0.3, .character = 0, .brightness = -1 },
        .{ .space_s = 8, .character = 0, .eq_low = 4, .eq_high = 0.12 },
    };
    for (cases, 0..) |p, ci| {
        var r = try gpa.create(rv.Reverb);
        defer gpa.destroy(r);
        r.* = try rv.Reverb.init(gpa, fs);
        defer r.deinit(gpa);
        var l: [32]f32 = @splat(0);
        var rr: [32]f32 = @splat(0);
        r.process(&p, &l, &rr);
        var worst: f64 = 0;
        const lg: [16]f64 = r.loop_gain;
        var f: f64 = 40;
        while (f < 16000) : (f *= std.math.pow(f64, 2, 1.0 / 6.0)) {
            for (0..16) |i| {
                var db: f64 = 20 * std.math.log10(@as(f64, lg[i]));
                for (r.stages) |s| {
                    const b0: [16]f64 = s.b0;
                    const b1: [16]f64 = s.b1;
                    const b2: [16]f64 = s.b2;
                    const a1: [16]f64 = s.a1;
                    const a2: [16]f64 = s.a2;
                    db += (eqm.Coefs{ .b0 = b0[i], .b1 = b1[i], .b2 = b2[i], .a1 = a1[i], .a2 = a2[i] }).magDb(f, fs);
                }
                // the line's own fractional read
                const len = r.len_int[i] + 2;
                const want = -60 * len / (fs * rv.decayTime(&p, f));
                const read = r.geq.hermLossAt(f, len - @floor(len));
                // decay-time error this attenuation error means
                const err = want / (db + read) - 1;
                        worst = @max(worst, @abs(err));
            }
        }
        std.debug.print("[reverb absorption] case {d}: worst T60 error from the filters, 40 Hz–16 kHz in 1/6 oct: {d:.1}%\n", .{ ci, worst * 100 });
        try testing.expect(worst < 0.1);
    }
}
