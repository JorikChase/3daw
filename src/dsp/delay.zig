//! M5 delay (D16, R7 §7.1): stereo or ping-pong, feedback 0–110 % with a soft clip in the loop,
//! high-pass + low-pass (TPT state-variable filters, Zavalishin / Simper) in the loop, mix.
//!
//! The read taps are fractional (4-point Hermite), so any time in samples is exact. A time change
//! never jumps or zippers: the new time gets its own read tap and the output crossfades from the
//! old tap to the new one over `xfade_ms` (equal-gain raised cosine). A change arriving during a
//! crossfade waits for it to end; the newest target then starts the next one. No pitch change.
//! The buffer (max `max_seconds`) is allocated in `init`.
const std = @import("std");

pub const max_seconds: f64 = 5;
pub const xfade_ms: f64 = 40;
const smooth_ms: f64 = 5;

pub const Params = struct {
    /// Delay time in samples (the caller resolves tempo sync / ms).
    time: f64 = 24000,
    feedback: f32 = 0.35,
    pingpong: bool = false,
    hp_hz: f32 = 40,
    lp_hz: f32 = 12000,
    mix: f32 = 0.3,
};

/// 2-pole TPT state-variable filter (one channel).
pub const Svf = struct {
    ic1: f64 = 0,
    ic2: f64 = 0,
    a1: f64 = 1,
    a2: f64 = 0,
    a3: f64 = 0,
    k: f64 = std.math.sqrt2,

    pub fn set(f: *Svf, hz: f64, fs: f64) void {
        const g = @tan(std.math.pi * std.math.clamp(hz, 5, 0.49 * fs) / fs);
        f.a1 = 1 / (1 + g * (g + f.k));
        f.a2 = g * f.a1;
        f.a3 = g * f.a2;
    }

    /// Returns .{ low, band, high } (band normalised so that low + k·band + high = input).
    pub inline fn tick3(f: *Svf, v0: f64) [3]f64 {
        const v3 = v0 - f.ic2;
        const v1 = f.a1 * f.ic1 + f.a2 * v3;
        const v2 = f.ic2 + f.a2 * f.ic1 + f.a3 * v3;
        f.ic1 = 2 * v1 - f.ic1;
        f.ic2 = 2 * v2 - f.ic2;
        return .{ v2, v1, v0 - f.k * v1 - v2 };
    }

    /// Returns .{ low, high }.
    pub inline fn tick(f: *Svf, v0: f64) [2]f64 {
        const v3 = v0 - f.ic2;
        const v1 = f.a1 * f.ic1 + f.a2 * v3;
        const v2 = f.ic2 + f.a2 * f.ic1 + f.a3 * v3;
        f.ic1 = 2 * v1 - f.ic1;
        f.ic2 = 2 * v2 - f.ic2;
        return .{ v2, v0 - f.k * v1 - v2 };
    }
};

/// Linear below 1, then 1 + tanh(|x| − 1): continuous slope, bounded by 2.
pub inline fn softClip(x: f64) f64 {
    const a = @abs(x);
    if (a <= 1) return x;
    return std.math.sign(x) * (1 + std.math.tanh(a - 1));
}

pub const Delay = struct {
    fs: f64,
    buf: [2][]f32,
    wp: usize = 0,
    cur: f64 = -1,
    next: f64 = 0,
    xf: u32 = 0,
    xf_len: u32,
    hp: [2]Svf = .{ .{}, .{} },
    lp: [2]Svf = .{ .{}, .{} },
    last_hp: f32 = -1,
    last_lp: f32 = -1,
    fb: f64 = 0,
    mx: f64 = 0,
    a_sm: f64,
    primed: bool = false,

    pub fn init(gpa: std.mem.Allocator, fs: f64) !Delay {
        const n = std.math.ceilPowerOfTwoAssert(usize, @as(usize, @intFromFloat(@ceil(max_seconds * fs))) + 8);
        const l = try gpa.alloc(f32, n);
        errdefer gpa.free(l);
        const r = try gpa.alloc(f32, n);
        @memset(l, 0);
        @memset(r, 0);
        return .{
            .fs = fs,
            .buf = .{ l, r },
            .xf_len = @intFromFloat(@round(xfade_ms * 0.001 * fs)),
            .a_sm = @exp(-1.0 / (smooth_ms * 0.001 * fs)),
        };
    }

    pub fn deinit(d: *Delay, gpa: std.mem.Allocator) void {
        gpa.free(d.buf[0]);
        gpa.free(d.buf[1]);
        d.* = undefined;
    }

    fn maxTime(d: *const Delay) f64 {
        return @floatFromInt(d.buf[0].len - 4);
    }

    inline fn tap(d: *const Delay, ch: usize, t: f64) f64 {
        const b = d.buf[ch];
        const mask = b.len - 1;
        const ti: usize = @intFromFloat(@floor(t));
        const fr = t - @floor(t);
        // x0 = sample `ti` ago (the newest written sample is 0 ago at wp − 1)
        const base = d.wp + b.len - 1;
        const xm1: f64 = b[(base - ti + 1) & mask];
        const x0: f64 = b[(base - ti) & mask];
        const x1: f64 = b[(base - ti - 1) & mask];
        const x2: f64 = b[(base - ti - 2) & mask];
        // Hermite between x0 (fr = 0) and x1 (fr = 1)
        const c1 = 0.5 * (x1 - xm1);
        const c2 = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2;
        const c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1);
        return ((c3 * fr + c2) * fr + c1) * fr + x0;
    }

    pub fn process(d: *Delay, p: *const Params, l: []f32, r: []f32) void {
        const target = std.math.clamp(p.time, 2, d.maxTime());
        if (d.cur < 0) d.cur = target;
        if (!d.primed) {
            d.fb = p.feedback;
            d.mx = p.mix;
            d.primed = true;
        }
        if (p.hp_hz != d.last_hp) {
            for (&d.hp) |*f| f.set(p.hp_hz, d.fs);
            d.last_hp = p.hp_hz;
        }
        if (p.lp_hz != d.last_lp) {
            for (&d.lp) |*f| f.set(p.lp_hz, d.fs);
            d.last_lp = p.lp_hz;
        }
        const mask = d.buf[0].len - 1;
        for (l, r) |*x, *y| {
            if (d.xf == 0 and target != d.cur) {
                d.next = target;
                d.xf = 1;
            }
            // the samples written so far are 1.. ago; reading at `t` ≥ 1 never sees this frame
            var w: [2]f64 = .{ d.tap(0, d.cur - 1), d.tap(1, d.cur - 1) };
            if (d.xf > 0) {
                const u = @as(f64, @floatFromInt(d.xf)) / @as(f64, @floatFromInt(d.xf_len + 1));
                const g = 0.5 - 0.5 * @cos(std.math.pi * u);
                for (0..2) |c| w[c] = (1 - g) * w[c] + g * d.tap(c, d.next - 1);
                d.xf += 1;
                if (d.xf > d.xf_len) {
                    d.cur = d.next;
                    d.xf = 0;
                }
            }
            d.fb = d.a_sm * d.fb + (1 - d.a_sm) * p.feedback;
            d.mx = d.a_sm * d.mx + (1 - d.a_sm) * p.mix;
            var f: [2]f64 = undefined;
            for (0..2) |c| f[c] = d.lp[c].tick(d.hp[c].tick(w[c])[1])[0];
            const il: f64 = x.*;
            const ir: f64 = y.*;
            if (p.pingpong) {
                d.buf[0][d.wp] = @floatCast(0.5 * (il + ir) + softClip(d.fb * f[1]));
                d.buf[1][d.wp] = @floatCast(softClip(d.fb * f[0]));
            } else {
                d.buf[0][d.wp] = @floatCast(il + softClip(d.fb * f[0]));
                d.buf[1][d.wp] = @floatCast(ir + softClip(d.fb * f[1]));
            }
            d.wp = (d.wp + 1) & mask;
            x.* = @floatCast(il + d.mx * (f[0] - il));
            y.* = @floatCast(ir + d.mx * (f[1] - ir));
        }
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn argmaxAbs(x: []const f32) usize {
    var bi: usize = 0;
    for (x, 0..) |v, i| if (@abs(v) > @abs(x[bi])) {
        bi = i;
    };
    return bi;
}

test "delay: echo lands at the time, feedback decays, ping-pong alternates" {
    const gpa = testing.allocator;
    var d = try Delay.init(gpa, 48000);
    defer d.deinit(gpa);
    const p: Params = .{ .time = 4800, .feedback = 0.5, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    var l: [12000]f32 = @splat(0);
    var r: [12000]f32 = @splat(0);
    l[0] = 1;
    r[0] = 1;
    var off: usize = 0;
    while (off < l.len) : (off += 512) d.process(&p, l[off..@min(l.len, off + 512)], r[off..@min(r.len, off + 512)]);
    try testing.expectEqual(@as(usize, 4800), argmaxAbs(l[0..7000]));
    try testing.expect(l[4800] > 0.9);
    try testing.expectEqual(@as(usize, 9600), 7000 + argmaxAbs(l[7000..]));
    // the loop filters smear each pass a little: compare the echoes' areas
    var e1: f32 = 0;
    var e2: f32 = 0;
    for (l[4800 - 40 .. 4800 + 40], l[9600 - 40 .. 9600 + 40]) |u, v| {
        e1 += u;
        e2 += v;
    }
    try testing.expectApproxEqAbs(@as(f32, 0.5), e2 / e1, 0.01);
    // fractional time: 4800.5 samples → energy split over 4800 and 4801
    var d2 = try Delay.init(gpa, 48000);
    defer d2.deinit(gpa);
    var a: [5000]f32 = @splat(0);
    var b: [5000]f32 = @splat(0);
    a[0] = 1;
    const p2: Params = .{ .time = 4800.5, .feedback = 0, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    d2.process(&p2, &a, &b);
    try testing.expect(a[4800] > 0.4 and a[4801] > 0.4 and @abs(a[4799]) < 0.1 and @abs(a[4802]) < 0.15);
    // ping-pong: mono input → left first, then right
    var d3 = try Delay.init(gpa, 48000);
    defer d3.deinit(gpa);
    var pl: [10000]f32 = @splat(0);
    var pr: [10000]f32 = @splat(0);
    pl[0] = 1;
    pr[0] = 1;
    const p3: Params = .{ .time = 4800, .feedback = 0.8, .pingpong = true, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    d3.process(&p3, &pl, &pr);
    try testing.expect(pl[4800] > 0.9 and @abs(pr[4800]) < 1e-3);
    try testing.expect(pr[9600] > 0.6 and @abs(pl[9600]) < 1e-3);
}

test "delay: a time change crossfades (no step, no zipper); feedback 110 % stays bounded" {
    const gpa = testing.allocator;
    const fs = 48000.0;
    var d = try Delay.init(gpa, fs);
    defer d.deinit(gpa);
    var p: Params = .{ .time = 4800, .feedback = 0, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    const n = 48000;
    var out: [n]f32 = undefined;
    var i: usize = 0;
    var steady: f32 = 0;
    var during: f32 = 0;
    var prev: f32 = 0;
    while (i < n) : (i += 64) {
        var l: [64]f32 = undefined;
        var r: [64]f32 = undefined;
        for (&l, &r, 0..) |*x, *y, k| {
            x.* = @floatCast(0.5 * @sin(2 * std.math.pi * 440.0 * @as(f64, @floatFromInt(i + k)) / fs));
            y.* = x.*;
        }
        // automation every 64 samples from 0.3 s: 100 ms → 137.7 ms in steps
        if (i >= 14400 and i < 30000) p.time = 4800 + @as(f64, @floatFromInt(i - 14400)) * 0.1167;
        d.process(&p, &l, &r);
        @memcpy(out[i..][0..64], &l);
    }
    prev = out[4999];
    for (out[5000..], 5000..) |v, k| {
        const dv = @abs(v - prev);
        prev = v;
        if (k < 14400) steady = @max(steady, dv) else during = @max(during, dv);
    }
    std.debug.print("delay xfade: max step steady {d:.5}, during time automation {d:.5}\n", .{ steady, during });
    // a 440 Hz, 0.5 sine moves at most 0.5·2π·440/fs ≈ 0.0288 per sample
    try testing.expect(steady < 0.03);
    try testing.expect(during < 0.03);
    // 110 % feedback with a soft clip: bounded
    var d2 = try Delay.init(gpa, fs);
    defer d2.deinit(gpa);
    const p2: Params = .{ .time = 480, .feedback = 1.1, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    var l: [48000]f32 = @splat(0);
    var r: [48000]f32 = @splat(0);
    l[0] = 1;
    d2.process(&p2, &l, &r);
    var mx: f32 = 0;
    for (l) |v| mx = @max(mx, @abs(v));
    std.debug.print("delay 110 %: peak {d:.4}, tail {d:.4} {d:.4}\n", .{ mx, l[47000], l[47100] });
    try testing.expect(mx <= 2.5); // soft clip at 2, plus the loop filters' overshoot
    try testing.expect(@abs(l[47000]) + @abs(l[47100]) + @abs(l[47300]) > 0); // still ringing
}
