//! D100 render-parity comparator (tools/render-parity/README.md): null-tests one render against
//! a reference — alignment by cross-correlation, residual level, correlation, gain-matched
//! residual, BS.1770 integrated loudness of both, and the worst 1-second window.
//! Prints one JSON object per call. Standard library + io/wav.zig only.
//!
//!   parity cmp <ref.wav> <test.wav> [test_skip_samples] [max_lag] [clip] [lp|hp <Hz>]
//!
//! `test_skip_samples` drops that many samples from the start of the test file first (a render
//! that started earlier than the reference); `max_lag` bounds the alignment search (default 4800).
const std = @import("std");
const wav = @import("wav");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cwd = std.Io.Dir.cwd();
    if (args.len >= 4 and std.mem.eql(u8, args[1], "sum")) {
        // parity sum <out.wav> <in.wav>...: sample-wise sum (f32), e.g. stems → a mix to check
        // a set of recordings against its own master (dropouts, missing stems)
        var acc: [2][]f32 = .{ &.{}, &.{} };
        var rate: u32 = 48_000;
        for (args[3..]) |path| {
            var x = try wav.readFile(gpa, io, cwd, path);
            defer x.deinit(gpa);
            rate = x.sample_rate;
            const n = x.channels[0].len;
            if (acc[0].len < n) for (0..2) |c| {
                const old = acc[c];
                acc[c] = try gpa.alloc(f32, n);
                @memset(acc[c], 0);
                @memcpy(acc[c][0..old.len], old);
                if (old.len > 0) gpa.free(old);
            };
            for (0..2) |c| for (ch(&x, c), 0..) |v, i| {
                acc[c][i] += v;
            };
        }
        try wav.writeFile(gpa, io, cwd, args[2], &.{ acc[0], acc[1] }, rate, .f32);
        return;
    }
    if (args.len >= 4 and std.mem.eql(u8, args[1], "lagmap")) {
        // parity lagmap <ref.wav> <test.wav> [window_s]: per window, the test's best lag
        // (samples, ±2400, on 8× decimated mono) and its correlation there — where timing drifts
        var a = try wav.readFile(gpa, io, cwd, args[2]);
        defer a.deinit(gpa);
        var b = try wav.readFile(gpa, io, cwd, args[3]);
        defer b.deinit(gpa);
        const win_s: f64 = if (args.len > 4) try std.fmt.parseFloat(f64, args[4]) else 1;
        const da = try decim(gpa, &a);
        defer gpa.free(da);
        const db_ = try decim(gpa, &b);
        defer gpa.free(db_);
        const w: usize = @intFromFloat(win_s * @as(f64, @floatFromInt(a.sample_rate)) / 8);
        const ml: i64 = 300;
        var buf: [256]u8 = undefined;
        var wr = std.Io.File.stdout().writer(io, &buf);
        var s: usize = 0;
        while (s + w <= @min(da.len, db_.len)) : (s += w) {
            var best: f64 = -2;
            var bl: i64 = 0;
            var e: f64 = 0;
            for (s..s + w) |i| e += da[i] * da[i];
            var lag: i64 = -ml;
            while (lag <= ml) : (lag += 1) {
                var c: f64 = 0;
                var eb: f64 = 0;
                for (s..s + w) |i| {
                    const j = @as(i64, @intCast(i)) + lag;
                    if (j < 0 or j >= @as(i64, @intCast(db_.len))) continue;
                    const y = db_[@intCast(j)];
                    c += da[i] * y;
                    eb += y * y;
                }
                const r = if (e > 0 and eb > 0) c / @sqrt(e * eb) else 0;
                if (r > best) {
                    best = r;
                    bl = lag;
                }
            }
            try wr.interface.print("{d:.1} s  lag {d}  corr {d:.3}  rms {d:.1}\n", .{ @as(f64, @floatFromInt(s * 8)) / @as(f64, @floatFromInt(a.sample_rate)), bl * 8, best, db(@sqrt(e / @as(f64, @floatFromInt(w)))) });
        }
        try wr.interface.flush();
        return;
    }
    if (args.len < 4 or !std.mem.eql(u8, args[1], "cmp")) {
        std.debug.print("usage: parity cmp <ref.wav> <test.wav> [test_skip_samples] [max_lag]\n", .{});
        return;
    }
    var a = try wav.readFile(gpa, io, cwd, args[2]);
    defer a.deinit(gpa);
    var b = try wav.readFile(gpa, io, cwd, args[3]);
    defer b.deinit(gpa);
    const skip: usize = if (args.len > 4) try std.fmt.parseInt(usize, args[4], 10) else 0;
    const max_lag: usize = if (args.len > 5) try std.fmt.parseInt(usize, args[5], 10) else 4800;
    // optional band split: lp <Hz> or hp <Hz> (4th-order Butterworth on both files)
    // `clip`: clamp the test file to the 24-bit range first (Live records 24-bit integer, so a
    // render that goes over 0 dBFS is clipped in its file but not in a float render).
    var k: usize = 6;
    while (k < args.len) : (k += 1) {
        if (std.mem.eql(u8, args[k], "clip")) {
            for (b.channels) |c| for (c) |*v| {
                v.* = std.math.clamp(v.*, -1.0, 8388607.0 / 8388608.0);
            };
        } else if (k + 1 < args.len) {
            const hz = try std.fmt.parseFloat(f64, args[k + 1]);
            const hp = std.mem.eql(u8, args[k], "hp");
            for (a.channels) |c| butter4(c, @floatFromInt(a.sample_rate), hz, hp);
            for (b.channels) |c| butter4(c, @floatFromInt(b.sample_rate), hz, hp);
            k += 1;
        }
    }

    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    const out = &w.interface;
    const r = compare(gpa, &a, &b, skip, max_lag) catch |e| {
        try out.print("{{\"error\":\"{t}\"}}\n", .{e});
        try out.flush();
        return;
    };
    try out.print(
        "{{\"frac_lag\":{d:.4},\"rate_ref\":{d},\"rate_test\":{d},\"len_ref\":{d},\"len_test\":{d},\"n\":{d},\"lag\":{d},\"rms_ref\":{d:.2},\"rms_test\":{d:.2},\"peak_ref\":{d:.2},\"peak_test\":{d:.2},\"res_rms\":{d:.2},\"res_peak\":{d:.2},\"null_db\":{d:.2},\"corr\":{d:.6},\"gain_db\":{d:.3},\"res_gm_rms\":{d:.2},\"null_gm_db\":{d:.2},\"lufs_ref\":{d:.2},\"lufs_test\":{d:.2},\"worst_s\":{d:.1},\"worst_null_db\":{d:.2},\"bitexact\":{}}}\n",
        .{ frac_lag, a.sample_rate, b.sample_rate, a.channels[0].len, b.channels[0].len, r.n, r.lag, r.rms_a, r.rms_b, r.peak_a, r.peak_b, r.res_rms, r.res_peak, r.null_db, r.corr, r.gain_db, r.res_gm, r.null_gm, r.lufs_a, r.lufs_b, r.worst_s, r.worst_null, r.bitexact },
    );
    try out.flush();
}

const Result = struct {
    n: usize,
    lag: i64,
    rms_a: f64,
    rms_b: f64,
    peak_a: f64,
    peak_b: f64,
    res_rms: f64,
    res_peak: f64,
    null_db: f64,
    corr: f64,
    gain_db: f64,
    res_gm: f64,
    null_gm: f64,
    lufs_a: f64,
    lufs_b: f64,
    worst_s: f64,
    worst_null: f64,
    bitexact: bool,
};

fn db(x: f64) f64 {
    return if (x <= 1e-30) -300 else 20 * std.math.log10(x);
}

fn ch(au: *const wav.Audio, c: usize) []const f32 {
    return au.channels[@min(c, au.channels.len - 1)];
}

/// Lag of `b` against `a` (b[i + lag] ≈ a[i]) by cross-correlation of the mono sums over the
/// loudest 3 s of `a`.
var frac_lag: f64 = 0;

fn findLag(a: *const wav.Audio, b: *const wav.Audio, skip: usize, max_lag: usize) i64 {
    // only where both files have audio (a reference recorded past the test's end would
    // otherwise pick its loudest window where the test has nothing)
    const la = @min(a.channels[0].len, b.channels[0].len -| skip);
    const win: usize = @min(la, a.sample_rate * 3);
    if (win == 0) return 0;
    // loudest window of a (1 s hop)
    const hop = a.sample_rate;
    var best_e: f64 = -1;
    var best_s: usize = 0;
    var s: usize = 0;
    while (s + win <= la) : (s += hop) {
        var e: f64 = 0;
        var i: usize = s;
        while (i < s + win) : (i += 8) {
            const m = @as(f64, ch(a, 0)[i]) + ch(a, 1)[i];
            e += m * m;
        }
        if (e > best_e) {
            best_e = e;
            best_s = s;
        }
    }
    if (best_e <= 0) return 0;
    const lb = b.channels[0].len;
    var best_lag: i64 = 0;
    var best_c: f64 = -std.math.inf(f64);
    const cs = std.heap.page_allocator.alloc(f64, 2 * max_lag + 1) catch return 0;
    defer std.heap.page_allocator.free(cs);
    var lag: i64 = -@as(i64, @intCast(max_lag));
    while (lag <= @as(i64, @intCast(max_lag))) : (lag += 1) {
        var c: f64 = 0;
        var i: usize = best_s;
        while (i < best_s + win) : (i += 1) {
            const j = @as(i64, @intCast(i + skip)) + lag;
            if (j < 0 or j >= @as(i64, @intCast(lb))) continue;
            const ju: usize = @intCast(j);
            const ma = @as(f64, ch(a, 0)[i]) + ch(a, 1)[i];
            const mb = @as(f64, ch(b, 0)[ju]) + ch(b, 1)[ju];
            c += ma * mb;
        }
        cs[@intCast(lag + @as(i64, @intCast(max_lag)))] = c;
        if (c > best_c) {
            best_c = c;
            best_lag = lag;
        }
    }
    // sub-sample peak: parabola through the three correlations around the best lag
    const k: usize = @intCast(best_lag + @as(i64, @intCast(max_lag)));
    frac_lag = @floatFromInt(best_lag);
    if (k > 0 and k + 1 < cs.len) {
        const den = cs[k - 1] - 2 * cs[k] + cs[k + 1];
        if (den != 0) frac_lag += 0.5 * (cs[k - 1] - cs[k + 1]) / den;
    }
    return best_lag;
}

fn compare(gpa: std.mem.Allocator, a: *const wav.Audio, b: *const wav.Audio, skip: usize, max_lag: usize) !Result {
    if (a.sample_rate != b.sample_rate) return error.RateMismatch;
    const lag = findLag(a, b, skip, max_lag);
    const la = a.channels[0].len;
    const lb = b.channels[0].len;
    const off: i64 = @as(i64, @intCast(skip)) + lag;
    // overlap: i in [ia, ib) with j = i + off in [0, lb)
    const ia: usize = if (off < 0) @intCast(-off) else 0;
    const ib: usize = @intCast(@max(@as(i64, @intCast(ia)), @min(@as(i64, @intCast(la)), @as(i64, @intCast(lb)) - off)));
    const n = ib - ia;
    if (n == 0) return error.NoOverlap;
    var saa: f64 = 0;
    var sbb: f64 = 0;
    var sab: f64 = 0;
    var srr: f64 = 0;
    var pa: f64 = 0;
    var pb: f64 = 0;
    var pr: f64 = 0;
    var exact = true;
    const sec = a.sample_rate;
    var worst_null: f64 = -300;
    var worst_s: f64 = 0;
    var wa: f64 = 0;
    var wr: f64 = 0;
    var i = ia;
    while (i < ib) : (i += 1) {
        const j: usize = @intCast(@as(i64, @intCast(i)) + off);
        for (0..2) |c| {
            const x: f64 = ch(a, c)[i];
            const y: f64 = ch(b, c)[j];
            const d = y - x;
            saa += x * x;
            sbb += y * y;
            sab += x * y;
            srr += d * d;
            wa += x * x;
            wr += d * d;
            pa = @max(pa, @abs(x));
            pb = @max(pb, @abs(y));
            pr = @max(pr, @abs(d));
            // a 24-bit reference against a float render: within half an LSB counts as exact
            if (@abs(d) > 0.6 / 8388608.0) exact = false;
        }
        if ((i - ia + 1) % sec == 0) {
            // windows quieter than −60 dBFS rms are not judged (silence vs noise floor)
            const rms_w = @sqrt(wa / @as(f64, @floatFromInt(2 * sec)));
            if (db(rms_w) > -60) {
                const nd = 10 * std.math.log10(@max(wr, 1e-30) / @max(wa, 1e-30));
                if (nd > worst_null) {
                    worst_null = nd;
                    worst_s = @as(f64, @floatFromInt(i - ia)) / @as(f64, @floatFromInt(sec));
                }
            }
            wa = 0;
            wr = 0;
        }
    }
    const nn: f64 = @floatFromInt(2 * n);
    const g = if (sbb > 0) sab / sbb else 1;
    // residual of g·b − a: saa − 2g·sab + g²·sbb
    const sgm = @max(saa - 2 * g * sab + g * g * sbb, 0);
    const la_lufs = try lufs(gpa, a, ia, n);
    const lb_lufs = try lufsOff(gpa, b, @intCast(@as(i64, @intCast(ia)) + off), n);
    return .{
        .n = n,
        .lag = lag,
        .rms_a = db(@sqrt(saa / nn)),
        .rms_b = db(@sqrt(sbb / nn)),
        .peak_a = db(pa),
        .peak_b = db(pb),
        .res_rms = db(@sqrt(srr / nn)),
        .res_peak = db(pr),
        .null_db = 10 * std.math.log10(@max(srr, 1e-30) / @max(saa, 1e-30)),
        .corr = if (saa > 0 and sbb > 0) sab / @sqrt(saa * sbb) else 0,
        .gain_db = -db(@abs(g)), // test is this many dB louder than the reference
        .res_gm = db(@sqrt(sgm / nn)),
        .null_gm = 10 * std.math.log10(@max(sgm, 1e-30) / @max(saa, 1e-30)),
        .lufs_a = la_lufs,
        .lufs_b = lb_lufs,
        .worst_s = worst_s,
        .worst_null = worst_null,
        .bitexact = exact and srr == srr,
    };
}

fn lufsOff(gpa: std.mem.Allocator, au: *const wav.Audio, start: usize, n: usize) !f64 {
    return lufs(gpa, au, start, n);
}

const Biquad = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    z1: f64 = 0,
    z2: f64 = 0,
    fn run(f: *Biquad, x: f64) f64 {
        const y = f.b0 * x + f.z1;
        f.z1 = f.b1 * x - f.a1 * y + f.z2;
        f.z2 = f.b2 * x - f.a2 * y;
        return y;
    }
};

/// BS.1770-4 K-weighting for any rate (the published analogue prototype, bilinear transform).
fn kWeight(rate: f64) [2]Biquad {
    // stage 1: high shelf
    const f0 = 1681.974450955533;
    const G = 3.999843853973347;
    const Q = 0.7071752369554196;
    const K = @tan(std.math.pi * f0 / rate);
    const Vh = std.math.pow(f64, 10.0, G / 20.0);
    const Vb = std.math.pow(f64, Vh, 0.4996667741545416);
    const a0 = 1.0 + K / Q + K * K;
    const s1: Biquad = .{
        .b0 = (Vh + Vb * K / Q + K * K) / a0,
        .b1 = 2.0 * (K * K - Vh) / a0,
        .b2 = (Vh - Vb * K / Q + K * K) / a0,
        .a1 = 2.0 * (K * K - 1.0) / a0,
        .a2 = (1.0 - K / Q + K * K) / a0,
    };
    // stage 2: high pass
    const f1 = 38.13547087602444;
    const Q1 = 0.5003270373238773;
    const K1 = @tan(std.math.pi * f1 / rate);
    const a01 = 1.0 + K1 / Q1 + K1 * K1;
    const s2: Biquad = .{
        .b0 = 1.0,
        .b1 = -2.0,
        .b2 = 1.0,
        .a1 = 2.0 * (K1 * K1 - 1.0) / a01,
        .a2 = (1.0 - K1 / Q1 + K1 * K1) / a01,
    };
    return .{ s1, s2 };
}

fn lufs(gpa: std.mem.Allocator, au: *const wav.Audio, start: usize, n: usize) !f64 {
    const rate: f64 = @floatFromInt(au.sample_rate);
    const step: usize = au.sample_rate / 10; // 100 ms; a block is 4 steps (400 ms, 75 % overlap)
    const nsteps = n / step;
    if (nsteps < 4) return -300;
    const pow = try gpa.alloc(f64, nsteps);
    defer gpa.free(pow);
    @memset(pow, 0);
    for (0..2) |c| {
        var f = kWeight(rate);
        const x = ch(au, c);
        for (0..nsteps * step) |k| {
            const v = f[1].run(f[0].run(x[start + k]));
            pow[k / step] += v * v;
        }
    }
    const nb = nsteps - 3;
    const blocks = try gpa.alloc(f64, nb);
    defer gpa.free(blocks);
    for (0..nb) |k| blocks[k] = (pow[k] + pow[k + 1] + pow[k + 2] + pow[k + 3]) / @as(f64, @floatFromInt(4 * step));
    const L = struct {
        fn of(z: f64) f64 {
            return -0.691 + 10 * std.math.log10(@max(z, 1e-30));
        }
    };
    var sum: f64 = 0;
    var cnt: f64 = 0;
    for (blocks) |z| if (L.of(z) > -70) {
        sum += z;
        cnt += 1;
    };
    if (cnt == 0) return -300;
    const rel = L.of(sum / cnt) - 10;
    sum = 0;
    cnt = 0;
    for (blocks) |z| if (L.of(z) > -70 and L.of(z) > rel) {
        sum += z;
        cnt += 1;
    };
    return if (cnt == 0) -300 else L.of(sum / cnt);
}

/// 4th-order Butterworth low- or high-pass in place (two RBJ biquads, Q 0.5412 and 1.3066).
fn butter4(x: []f32, rate: f64, hz: f64, hp: bool) void {
    for ([_]f64{ 0.5411961001461969, 1.3065629648763766 }) |q| {
        const w0 = 2 * std.math.pi * hz / rate;
        const al = @sin(w0) / (2 * q);
        const cw = @cos(w0);
        const a0 = 1 + al;
        var f: Biquad = if (hp) .{
            .b0 = (1 + cw) / 2 / a0,
            .b1 = -(1 + cw) / a0,
            .b2 = (1 + cw) / 2 / a0,
            .a1 = -2 * cw / a0,
            .a2 = (1 - al) / a0,
        } else .{
            .b0 = (1 - cw) / 2 / a0,
            .b1 = (1 - cw) / a0,
            .b2 = (1 - cw) / 2 / a0,
            .a1 = -2 * cw / a0,
            .a2 = (1 - al) / a0,
        };
        for (x) |*v| v.* = @floatCast(f.run(v.*));
    }
}

/// Mono sum, 8× decimated after a crude 8-tap box (only for the lag map).
fn decim(gpa: std.mem.Allocator, au: *const wav.Audio) ![]f64 {
    const n = au.channels[0].len / 8;
    const out = try gpa.alloc(f64, n);
    for (0..n) |k| {
        var v: f64 = 0;
        for (0..8) |m| v += @as(f64, ch(au, 0)[k * 8 + m]) + ch(au, 1)[k * 8 + m];
        out[k] = v;
    }
    return out;
}
