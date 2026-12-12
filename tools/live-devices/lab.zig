//! D100 live-devices: measurement helpers for black-box device calibration (Live vs 3DAW renders
//! of our own test signals). Standard library + io/wav.zig only; not part of `zig build`:
//!
//!   zig build-exe -O ReleaseFast --dep wav -Mroot=tools/live-devices/lab.zig \
//!     -Mwav=src/io/wav.zig -femit-bin=/tmp/lab
//!
//!   lab levels <wav> <start_s> <win_ms> <count> [hop_ms]   RMS (dBFS, mid) per window
//!   lab peaks  <wav> <start_s> <win_ms> <count> [hop_ms]   peak |x| (dBFS) per window
//!   lab notes  <wav> <t0_s> <t1_s> ...                     per note: RMS 20–120 ms after t
//!   lab bands  <wav> <start_s> <len_s>                     1/3-octave band levels (dB)
//!   lab tf     <in.wav> <out.wav> <start_s> <len_s>        out/in per 1/6 octave (dB), L and R
//!   lab width  <wav> <start_s> <len_s>                     mid/side RMS and L/R correlation
//!
//! Output: one JSON value per call.
const std = @import("std");
const wav = @import("wav");

fn ch(a: *const wav.Audio, c: usize) []const f32 {
    return a.channels[@min(c, a.channels.len - 1)];
}
fn db(x: f64) f64 {
    return if (x <= 1e-15) -300 else 10 * std.math.log10(x);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const ar = init.arena.allocator();
    const args = try init.minimal.args.toSlice(ar);
    const cwd = std.Io.Dir.cwd();
    var buf: [4096]u8 = undefined;
    var wr = std.Io.File.stdout().writer(io, &buf);
    const w = &wr.interface;
    defer w.flush() catch {};
    if (args.len < 3) return error.Usage;
    const cmd = args[1];
    var a = try wav.readFile(gpa, io, cwd, args[2]);
    defer a.deinit(gpa);
    const sr: f64 = @floatFromInt(a.sample_rate);
    const N = a.channels[0].len;
    const f = struct {
        fn p(s: []const u8) f64 {
            return std.fmt.parseFloat(f64, s) catch 0;
        }
    }.p;
    if (std.mem.eql(u8, cmd, "levels") or std.mem.eql(u8, cmd, "peaks")) {
        const start: usize = @intFromFloat(f(args[3]) * sr);
        const win: usize = @max(1, @as(usize, @intFromFloat(f(args[4]) * sr / 1000)));
        const count: usize = @intFromFloat(f(args[5]));
        const hop: usize = if (args.len > 6) @max(1, @as(usize, @intFromFloat(f(args[6]) * sr / 1000))) else win;
        const peak = std.mem.eql(u8, cmd, "peaks");
        try w.writeAll("[");
        for (0..count) |k| {
            const s0 = start + k * hop;
            var acc: f64 = 0;
            var pk: f64 = 0;
            var i = s0;
            while (i < @min(N, s0 + win)) : (i += 1) {
                const m: f64 = 0.5 * (@as(f64, ch(&a, 0)[i]) + ch(&a, 1)[i]);
                acc += m * m;
                pk = @max(pk, @max(@abs(ch(&a, 0)[i]), @abs(ch(&a, 1)[i])));
            }
            const v = if (peak) db(pk * pk) else db(acc / @as(f64, @floatFromInt(win)));
            try w.print("{s}{d:.2}", .{ if (k > 0) "," else "", v });
        }
        try w.writeAll("]\n");
        return;
    }
    if (std.mem.eql(u8, cmd, "notes")) {
        try w.writeAll("[");
        for (args[3..], 0..) |t, k| {
            const s0: usize = @intFromFloat((f(t) + 0.02) * sr);
            const n: usize = @intFromFloat(0.1 * sr);
            var acc: f64 = 0;
            for (s0..@min(N, s0 + n)) |i| {
                const m: f64 = 0.5 * (@as(f64, ch(&a, 0)[i]) + ch(&a, 1)[i]);
                acc += m * m;
            }
            try w.print("{s}{d:.2}", .{ if (k > 0) "," else "", db(acc / @as(f64, @floatFromInt(n))) });
        }
        try w.writeAll("]\n");
        return;
    }
    if (std.mem.eql(u8, cmd, "width")) {
        const s0: usize = @intFromFloat(f(args[3]) * sr);
        const n: usize = @intFromFloat(f(args[4]) * sr);
        var mm: f64 = 0;
        var ss: f64 = 0;
        var ll: f64 = 0;
        var rr: f64 = 0;
        var lr: f64 = 0;
        for (s0..@min(N, s0 + n)) |i| {
            const l: f64 = ch(&a, 0)[i];
            const r: f64 = ch(&a, 1)[i];
            mm += 0.25 * (l + r) * (l + r);
            ss += 0.25 * (l - r) * (l - r);
            ll += l * l;
            rr += r * r;
            lr += l * r;
        }
        const nn: f64 = @floatFromInt(n);
        try w.print("{{\"mid\":{d:.2},\"side\":{d:.2},\"l\":{d:.2},\"r\":{d:.2},\"corr\":{d:.4}}}\n", .{ db(mm / nn), db(ss / nn), db(ll / nn), db(rr / nn), lr / @sqrt(@max(ll * rr, 1e-30)) });
        return;
    }
    if (std.mem.eql(u8, cmd, "peaklist")) {
        // lab peaklist <wav> <start_s> <len_s> <f0> <floor_db>: local maxima (Hann, 2^16 bins)
        // within 60 dB of the strongest: frequency / f0 and dB re the strongest
        const s0: usize = @intFromFloat(f(args[3]) * sr);
        const n: usize = @min(@as(usize, @intFromFloat(f(args[4]) * sr)), 1 << 16);
        const f0 = f(args[5]);
        const floor = f(args[6]);
        const L = 1 << 16;
        const re = try ar.alloc(f64, L);
        const im = try ar.alloc(f64, L);
        const mag = try ar.alloc(f64, L / 2);
        @memset(re, 0);
        @memset(im, 0);
        for (0..n) |i| {
            const hw = 0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
            const j = @min(s0 + i, N - 1);
            re[i] = hw * 0.5 * (@as(f64, ch(&a, 0)[j]) + ch(&a, 1)[j]);
        }
        fft(re, im);
        var top: f64 = -400;
        for (0..L / 2) |k| {
            mag[k] = 10 * std.math.log10(re[k] * re[k] + im[k] * im[k] + 1e-30);
            top = @max(top, mag[k]);
        }
        try w.print("{{\"top_db\":{d:.1},\"peaks\":[", .{top});
        var first = true;
        for (2..L / 2 - 2) |k| {
            if (mag[k] < top + floor) continue;
            if (mag[k] < mag[k - 1] or mag[k] < mag[k + 1] or mag[k] < mag[k - 2] or mag[k] < mag[k + 2]) continue;
            const off = 0.5 * (mag[k - 1] - mag[k + 1]) / (mag[k - 1] - 2 * mag[k] + mag[k + 1]);
            const hz = (@as(f64, @floatFromInt(k)) + off) * sr / L;
            try w.print("{s}[{d:.3},{d:.1}]", .{ if (first) "" else ",", hz / f0, mag[k] - top });
            first = false;
        }
        try w.writeAll("]}\n");
        return;
    }
    if (std.mem.eql(u8, cmd, "peakf")) {
        // lab peakf <wav> <start_s> <len_s> <fmin> <fmax>: strongest partial in [fmin, fmax]
        // (Hann, zero-padded to 2^18, parabolic interpolation on dB), Hz and dB
        const s0: usize = @intFromFloat(f(args[3]) * sr);
        const n: usize = @min(@as(usize, @intFromFloat(f(args[4]) * sr)), 1 << 17);
        const L = 1 << 18;
        const re = try ar.alloc(f64, L);
        const im = try ar.alloc(f64, L);
        @memset(re, 0);
        @memset(im, 0);
        for (0..n) |i| {
            const hw = 0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
            const j = @min(s0 + i, N - 1);
            re[i] = hw * 0.5 * (@as(f64, ch(&a, 0)[j]) + ch(&a, 1)[j]);
        }
        fft(re, im);
        const k0: usize = @intFromFloat(f(args[5]) * L / sr);
        const k1: usize = @intFromFloat(f(args[6]) * L / sr);
        var best: usize = k0;
        var bv: f64 = -1;
        for (k0..k1) |k| {
            const v = re[k] * re[k] + im[k] * im[k];
            if (v > bv) {
                bv = v;
                best = k;
            }
        }
        const m = struct {
            fn d(r: []f64, i: []f64, k: usize) f64 {
                return 10 * std.math.log10(r[k] * r[k] + i[k] * i[k] + 1e-30);
            }
        };
        const a0 = m.d(re, im, best - 1);
        const a1 = m.d(re, im, best);
        const a2 = m.d(re, im, best + 1);
        const off = 0.5 * (a0 - a2) / (a0 - 2 * a1 + a2);
        try w.print("{{\"hz\":{d:.4},\"db\":{d:.2}}}\n", .{ (@as(f64, @floatFromInt(best)) + off) * sr / L, a1 });
        return;
    }
    if (std.mem.eql(u8, cmd, "bands") or std.mem.eql(u8, cmd, "tf")) {
        const tf = std.mem.eql(u8, cmd, "tf");
        var b: wav.Audio = undefined;
        if (tf) b = try wav.readFile(gpa, io, cwd, args[3]);
        defer if (tf) b.deinit(gpa);
        const o: usize = if (tf) 1 else 0;
        const s0: usize = @intFromFloat(f(args[3 + o]) * sr);
        const n: usize = @intFromFloat(f(args[4 + o]) * sr);
        const L = 8192;
        // Welch: Hann windows, 50 % overlap; per channel power (bands) or cross-spectrum (tf)
        var pin: [2][L / 2]f64 = @splat(@splat(0));
        var pout: [2][L / 2]f64 = @splat(@splat(0));
        var re: [L]f64 = undefined;
        var im: [L]f64 = undefined;
        var re2: [L]f64 = undefined;
        var im2: [L]f64 = undefined;
        var cr: [2][L / 2]f64 = @splat(@splat(0));
        var ci: [2][L / 2]f64 = @splat(@splat(0));
        var seg = s0;
        while (seg + L <= @min(N, s0 + n)) : (seg += L / 2) {
            for (0..2) |c| {
                for (0..L) |i| {
                    const hw = 0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / L);
                    re[i] = hw * ch(&a, c)[seg + i];
                    im[i] = 0;
                    if (tf) {
                        re2[i] = hw * ch(&b, c)[@min(seg + i, b.channels[0].len - 1)];
                        im2[i] = 0;
                    }
                }
                fft(&re, &im);
                if (tf) fft(&re2, &im2);
                for (0..L / 2) |k| {
                    pin[c][k] += re[k] * re[k] + im[k] * im[k];
                    if (tf) {
                        pout[c][k] += re2[k] * re2[k] + im2[k] * im2[k];
                        // H1 = Sxy / Sxx
                        cr[c][k] += re[k] * re2[k] + im[k] * im2[k];
                        ci[c][k] += re[k] * im2[k] - im[k] * re2[k];
                    }
                }
            }
        }
        const per: f64 = if (tf) 6 else 3;
        try w.writeAll("[");
        var fc: f64 = 20;
        var first = true;
        while (fc < 20000) : (fc *= std.math.pow(f64, 2, 1 / per)) {
            const lo = fc / std.math.pow(f64, 2, 0.5 / per);
            const hi = fc * std.math.pow(f64, 2, 0.5 / per);
            var vals: [2]f64 = .{ 0, 0 };
            for (0..2) |c| {
                var si: f64 = 0;
                var sr2: f64 = 0;
                var si2: f64 = 0;
                for (0..L / 2) |k| {
                    const fk = @as(f64, @floatFromInt(k)) * sr / L;
                    if (fk < lo or fk >= hi) continue;
                    si += pin[c][k];

                    sr2 += cr[c][k];
                    si2 += ci[c][k];
                }
                vals[c] = if (tf) db((sr2 * sr2 + si2 * si2) / @max(si * si, 1e-30)) else db(si);
            }
            try w.print("{s}[{d:.1},{d:.2},{d:.2}]", .{ if (first) "" else ",", fc, vals[0], vals[1] });
            first = false;
        }
        try w.writeAll("]\n");
        return;
    }
    return error.Usage;
}

fn fft(re: []f64, im: []f64) void {
    const n = re.len;
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            std.mem.swap(f64, &re[i], &re[j]);
            std.mem.swap(f64, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const ang = -2 * std.math.pi / @as(f64, @floatFromInt(len));
        var i: usize = 0;
        while (i < n) : (i += len) {
            for (0..len / 2) |k| {
                const a = ang * @as(f64, @floatFromInt(k));
                const wr = @cos(a);
                const wi = @sin(a);
                const ur = re[i + k];
                const ui = im[i + k];
                const vr = re[i + k + len / 2] * wr - im[i + k + len / 2] * wi;
                const vi = re[i + k + len / 2] * wi + im[i + k + len / 2] * wr;
                re[i + k] = ur + vr;
                im[i + k] = ui + vi;
                re[i + k + len / 2] = ur - vr;
                im[i + k + len / 2] = ui - vi;
            }
        }
    }
}
