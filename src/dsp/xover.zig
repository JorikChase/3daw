//! M5 multiband (D16, R7 §7.3): a 3-band Linkwitz-Riley 4th-order split and the multiband
//! compressor built on it (the goodizer's core, D19).
//!
//! LR4 = two cascaded 2-pole Butterworth sections (TPT SVF, k = √2). LP4 + HP4 at one crossover
//! is the 2-pole all-pass at that frequency (exactly, also after the bilinear map). The split:
//!   low  = AP(f2)·LP4(f1)·x,  mid = LP4(f2)·HP4(f1)·x,  high = HP4(f2)·HP4(f1)·x
//! so low + mid + high = AP(f2)·AP(f1)·x: flat magnitude, zero latency.
const std = @import("std");
const fastm = @import("fastm.zig");
const Svf = @import("delay.zig").Svf;
const dyn = @import("dyn.zig");

pub const Split3 = struct {
    lp1: [2]Svf = .{ .{}, .{} },
    hp1: [2]Svf = .{ .{}, .{} },
    ap2: Svf = .{},
    lp2: [2]Svf = .{ .{}, .{} },
    hp2: [2]Svf = .{ .{}, .{} },

    pub fn set(s: *Split3, f1: f64, f2: f64, fs: f64) void {
        for (&s.lp1) |*f| f.set(f1, fs);
        for (&s.hp1) |*f| f.set(f1, fs);
        s.ap2.set(f2, fs);
        for (&s.lp2) |*f| f.set(f2, fs);
        for (&s.hp2) |*f| f.set(f2, fs);
    }

    pub inline fn tick(s: *Split3, x: f64) [3]f64 {
        const lo1 = s.lp1[1].tick(s.lp1[0].tick(x)[0])[0];
        const hi1 = s.hp1[1].tick(s.hp1[0].tick(x)[1])[1];
        const a = s.ap2.tick3(lo1);
        const low = lo1 - 2 * s.ap2.k * a[1];
        const mid = s.lp2[1].tick(s.lp2[0].tick(hi1)[0])[0];
        const high = s.hp2[1].tick(s.hp2[0].tick(hi1)[1])[1];
        return .{ low, mid, high };
    }
};

pub const Params = struct {
    xlo: f32 = 120,
    xhi: f32 = 2500,
    bands: [3]dyn.CompParams = @splat(.{ .threshold_db = 0, .ratio = 3, .knee_db = 6, .attack_ms = 10, .release_ms = 150 }),
    output_db: f32 = 0,
    mix: f32 = 1,
};

pub const Multiband = struct {
    fs: f64,
    split: [2]Split3 = .{ .{}, .{} },
    comp: [3]dyn.Comp,
    last_lo: f32 = -1,
    last_hi: f32 = -1,
    mk: [3]f64 = .{ 0, 0, 0 },
    out: f64 = 1,
    mx: f64 = 1,
    a_sm: f64,
    primed: bool = false,
    gr_db: [3]f32 = .{ 0, 0, 0 },

    pub fn init(fs: f64) Multiband {
        var m: Multiband = .{ .fs = fs, .comp = undefined, .a_sm = @exp(-1.0 / (0.005 * fs)) };
        for (&m.comp) |*c| c.* = dyn.Comp.initNoLookahead(fs);
        return m;
    }

    pub fn process(m: *Multiband, p: *const Params, l: []f32, r: []f32) void {
        const xl: f32 = @floatCast(std.math.clamp(p.xlo, 20, 0.45 * m.fs));
        const xh: f32 = @floatCast(std.math.clamp(p.xhi, xl * 1.05, 0.45 * m.fs));
        if (xl != m.last_lo or xh != m.last_hi) {
            for (&m.split) |*s| s.set(xl, xh, m.fs);
            m.last_lo = xl;
            m.last_hi = xh;
        }
        const ot = fastm.pow(f64, 10, p.output_db / 20);
        if (!m.primed) {
            for (&m.mk, p.bands) |*k, b| k.* = b.makeup_db;
            m.out = ot;
            m.mx = p.mix;
            m.primed = true;
        }
        var deep: [3]f64 = .{ 0, 0, 0 };
        for (l, r) |*x, *y| {
            const sl = m.split[0].tick(@as(f64, x.*));
            const sr = m.split[1].tick(@as(f64, y.*));
            var wl: f64 = 0;
            var wr: f64 = 0;
            inline for (0..3) |b| {
                const bp = &p.bands[b];
                // gain update for the band (same smoothing as dyn.Comp)
                m.comp[b].update(bp);
                const g = m.comp[b].detect(bp, @floatCast(sl[b]), @floatCast(sr[b]));
                if (@abs(g) > @abs(deep[b])) deep[b] = g;
                m.mk[b] = m.a_sm * m.mk[b] + (1 - m.a_sm) * bp.makeup_db;
                const f = fastm.pow(f64, 10, (g + m.mk[b]) / 20);
                wl += sl[b] * f;
                wr += sr[b] * f;
            }
            m.out = m.a_sm * m.out + (1 - m.a_sm) * ot;
            m.mx = m.a_sm * m.mx + (1 - m.a_sm) * p.mix;
            // mix against the all-pass sum would comb; the dry reference is the band sum
            const dl = sl[0] + sl[1] + sl[2];
            const dr = sr[0] + sr[1] + sr[2];
            x.* = @floatCast(dl + m.mx * (wl * m.out - dl));
            y.* = @floatCast(dr + m.mx * (wr * m.out - dr));
        }
        for (&m.gr_db, deep) |*o, d| o.* = @floatCast(d);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const fft = @import("fft.zig");

test "LR4 3-band split: the band sum is flat (all-pass), bands are where they should be" {
    fft.ensure();
    const fs = 48000.0;
    const n = 8192;
    var s: Split3 = .{};
    s.set(20.0 * fs / @as(f64, n), 427.0 * fs / @as(f64, n), fs); // bin-centred: 117.2 Hz, 2502 Hz
    var sum: [n]f32 = undefined;
    var band: [3][n]f32 = undefined;
    for (0..n) |i| {
        const b = s.tick(if (i == 0) 1 else 0);
        sum[i] = @floatCast(b[0] + b[1] + b[2]);
        for (0..3) |k| band[k][i] = @floatCast(b[k]);
    }
    var xr: [n / 2 + 1]f32 = undefined;
    var xi: [n / 2 + 1]f32 = undefined;
    var zr: [n / 2]f32 = undefined;
    var zi: [n / 2]f32 = undefined;
    fft.forward(&sum, &xr, &xi, &zr, &zi);
    var worst: f64 = 0;
    for (1..n / 2) |k| {
        const mag = @sqrt(@as(f64, xr[k]) * xr[k] + @as(f64, xi[k]) * xi[k]);
        worst = @max(worst, @abs(20 * std.math.log10(mag)));
    }
    std.debug.print("LR4 3-band sum: max |deviation| {d:.6} dB (20 Hz – 24 kHz)\n", .{worst});
    try testing.expect(worst < 0.001);
    // each band is −6 dB at its crossover(s) and the low band passes DC
    const mag = struct {
        fn at(x: []f32, hz: f64) f64 {
            var r: [n / 2 + 1]f32 = undefined;
            var im: [n / 2 + 1]f32 = undefined;
            var a: [n / 2]f32 = undefined;
            var b: [n / 2]f32 = undefined;
            var c: [n]f32 = undefined;
            @memcpy(&c, x);
            fft.forward(&c, &r, &im, &a, &b);
            const k: usize = @intFromFloat(@round(hz / 48000.0 * n));
            return 20 * std.math.log10(@sqrt(@as(f64, r[k]) * r[k] + @as(f64, im[k]) * im[k]));
        }
    }.at;
    try testing.expectApproxEqAbs(@as(f64, -6.02), mag(&band[0], 20.0 * fs / @as(f64, n)), 0.05);
    try testing.expectApproxEqAbs(@as(f64, -6.02), mag(&band[2], 427.0 * fs / @as(f64, n)), 0.05);
    try testing.expect(mag(&band[1], 800) > -0.5);
    try testing.expect(mag(&band[0], 10000) < -60);
}

test "multiband: thresholds at 0 dB are transparent (all-pass), a loud low band is compressed" {
    const fs = 48000.0;
    var m = Multiband.init(fs);
    var p: Params = .{};
    var l: [4800]f32 = undefined;
    var r: [4800]f32 = undefined;
    var ref: Split3 = .{};
    ref.set(120, 2500, fs);
    for (&l, 0..) |*x, i| x.* = @floatCast(0.3 * @sin(2 * std.math.pi * 60.0 * @as(f64, @floatFromInt(i)) / fs) + 0.1 * @sin(2 * std.math.pi * 5000.0 * @as(f64, @floatFromInt(i)) / fs));
    r = l;
    var want: [4800]f32 = undefined;
    for (l, &want) |x, *w| {
        const b = ref.tick(x);
        w.* = @floatCast(b[0] + b[1] + b[2]);
    }
    m.process(&p, &l, &r);
    var dmax: f32 = 0;
    for (l, want) |a, b| dmax = @max(dmax, @abs(a - b));
    try testing.expect(dmax < 1e-6);
    // low band threshold −30 dB, ∞:1: the 60 Hz part comes down, the 5 kHz part stays
    var m2 = Multiband.init(fs);
    p.bands[0].threshold_db = -30;
    p.bands[0].ratio = dyn.ratio_inf;
    p.bands[0].knee_db = 0;
    var big: [48000]f32 = undefined;
    for (&big, 0..) |*x, i| x.* = @floatCast(0.3 * @sin(2 * std.math.pi * 60.0 * @as(f64, @floatFromInt(i)) / fs));
    var big_r = big;
    m2.process(&p, &big, &big_r);
    var pk: f32 = 0;
    for (big[40000..]) |x| pk = @max(pk, @abs(x));
    // −10.5 dB in; a peak detector with 10 ms attack on 60 Hz lets the crests through partly
    try testing.expect(20 * std.math.log10(pk) < -22);
    try testing.expect(m2.gr_db[0] < -15 and m2.gr_db[2] == 0);
}
