//! MP3 lab (tools/mp3lab/README.md): test signals, encode with io/mp3.zig, compare a decode
//! against the source (delay, SNR, per-band SNR, pre-echo), and the Huffman-table probes
//! (`probe`, `fit`) that huffman_probe.py drives against the macOS decoder.
const std = @import("std");
const mp3 = @import("mp3");
const wav = @import("wav");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cwd = std.Io.Dir.cwd();
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "gen")) {
        const rate = try std.fmt.parseInt(u32, args[4], 10);
        const secs = try std.fmt.parseFloat(f64, args[5]);
        const n: usize = @intFromFloat(secs * @as(f64, @floatFromInt(rate)));
        const l = try gpa.alloc(f32, n);
        const r = try gpa.alloc(f32, n);
        gen(args[3], l, r, @floatFromInt(rate));
        try wav.writeFile(gpa, io, cwd, args[2], &.{ l, r }, rate, .f32);
        return;
    }
    if (std.mem.eql(u8, cmd, "enc")) {
        var a = try wav.readFile(gpa, io, cwd, args[2]);
        defer a.deinit(gpa);
        const kbps = try std.fmt.parseInt(u16, args[4], 10);
        const chs: []const []const f32 = if (a.channels.len == 1) &.{a.channels[0]} else &.{ a.channels[0], a.channels[1] };
        const t0 = std.Io.Clock.awake.now(io);
        var st: mp3.Stats = .{};
        const bytes = try mp3.encodeStats(gpa, chs, a.sample_rate, .{ .kbps = kbps, .title = "harness", .short_blocks = args.len < 6 }, &st);
        const ns: f64 = @floatFromInt(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
        const secs = @as(f64, @floatFromInt(a.frames())) / @as(f64, @floatFromInt(a.sample_rate));
        try cwd.writeFile(io, .{ .sub_path = args[3], .data = bytes });
        std.debug.print("enc {s}: {d} bytes, {d:.3}s audio in {d:.3}s = {d:.1}x realtime; frames {d} ms {d} short {d} stuff {d} over {d}/{d}\n", .{ args[3], bytes.len, secs, ns / 1e9, secs / (ns / 1e9), st.frames, st.ms_frames, st.short_granules, st.stuffing_bytes, st.over_granules, st.granules });
        return;
    }
    if (std.mem.eql(u8, cmd, "probe")) return probe(gpa, io, args[2], args[3]);
    if (std.mem.eql(u8, cmd, "fit")) return fit(gpa, io, args[2], try std.fmt.parseInt(usize, args[3], 10), args[4]);
    if (std.mem.eql(u8, cmd, "cmp")) {
        var a = try wav.readFile(gpa, io, cwd, args[2]);
        var b = try wav.readFile(gpa, io, cwd, args[3]);
        const lp: f64 = if (args.len > 4) try std.fmt.parseFloat(f64, args[4]) else 16000;
        try cmp(gpa, a.channels, b.channels, @floatFromInt(a.sample_rate), lp);
        a.deinit(gpa);
        b.deinit(gpa);
        return;
    }
}

fn gen(kind: []const u8, l: []f32, r: []f32, fs: f64) void {
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    const tau = 2 * std.math.pi;
    for (l, r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        var x: f64 = 0;
        var y: f64 = 0;
        if (std.mem.eql(u8, kind, "sine")) {
            x = 0.5 * @sin(tau * 1000 * t);
            y = x;
        } else if (std.mem.eql(u8, kind, "fullsine")) {
            x = @sin(tau * 1000 * t);
            y = 0;
        } else if (std.mem.eql(u8, kind, "noise")) {
            x = 0.3 * (rnd.float(f64) * 2 - 1);
            y = 0.3 * (rnd.float(f64) * 2 - 1);
        } else if (std.mem.eql(u8, kind, "sweep")) {
            const f0 = 20.0;
            const f1 = 20000.0;
            const T = @as(f64, @floatFromInt(l.len)) / fs;
            const ph = tau * f0 * T / @log(f1 / f0) * (@exp(t / T * @log(f1 / f0)) - 1);
            x = 0.5 * @sin(ph);
            y = x;
        } else { // music: chords + bass + kick + snare + hats + clicks
            const bpm = 120.0;
            const beat = t * bpm / 60;
            const pb = beat - @floor(beat);
            const bar = @floor(beat / 4);
            const roots = [4]f64{ 110, 87.31, 130.81, 98 };
            const rf = roots[@as(usize, @intFromFloat(@mod(bar, 4)))];
            // pad chord
            for ([3]f64{ 2, 2.5198, 2.9966 }, 0..) |m, k| {
                const ff = rf * m;
                x += 0.07 * @sin(tau * ff * t + @as(f64, @floatFromInt(k))) + 0.025 * @sin(tau * 2 * ff * t);
                y += 0.07 * @sin(tau * ff * 1.003 * t) + 0.02 * @sin(tau * 3 * ff * t);
            }
            // bass on eighths
            const pe = beat * 2 - @floor(beat * 2);
            const bass = 0.25 * @sin(tau * rf / 2 * t) * @exp(-pe * 3);
            x += bass;
            y += bass;
            // kick on beats
            const tk = pb * 60 / bpm;
            const kick = 0.6 * @sin(tau * (50 * tk + 400 * (1 - @exp(-tk * 30)) / 30)) * @exp(-tk * 12);
            x += kick;
            y += kick;
            // snare on 2 and 4
            const b4 = @mod(beat, 2);
            if (b4 >= 1) {
                const ts = (b4 - 1) * 60 / bpm;
                const sn = (rnd.float(f64) * 2 - 1) * 0.35 * @exp(-ts * 25) + 0.2 * @sin(tau * 190 * ts) * @exp(-ts * 20);
                x += sn;
                y += sn * 0.9;
            }
            // hats on sixteenths, panned
            const p16 = beat * 4 - @floor(beat * 4);
            const th = p16 * 15 / bpm;
            const hat = (rnd.float(f64) * 2 - 1) * 0.12 * @exp(-th * 120);
            x += hat * 0.6;
            y += hat;
            // castanet-like click every 1.5 beats after silence-ish
            const pc = @mod(beat, 1.5) * 60 / bpm;
            x += 0.3 * @sin(tau * 2500 * pc) * @exp(-pc * 300);
        }
        a.* = @floatCast(x);
        b.* = @floatCast(y);
    }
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
                const wr = @cos(ang * @as(f64, @floatFromInt(k)));
                const wi = @sin(ang * @as(f64, @floatFromInt(k)));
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

fn cmp(gpa: std.mem.Allocator, a: []const []const f32, b: []const []const f32, fs: f64, lp: f64) !void {
    // delay by cross-correlation of channel 0 over a middle segment
    const n = a[0].len;
    const seg0 = n / 4;
    const seglen = @min(n / 2, 200000);
    var best_d: usize = 0;
    var best: f64 = -1e300;
    for (0..4000) |d| {
        if (seg0 + seglen + d > b[0].len) break;
        var s: f64 = 0;
        var i: usize = seg0;
        while (i < seg0 + seglen) : (i += 1) s += a[0][i] * b[0][i + d];
        if (s > best) {
            best = s;
            best_d = d;
        }
    }
    std.debug.print("delay {d} samples, decoded frames {d} vs ref {d}\n", .{ best_d, b[0].len, n });
    const N = 2048;
    const re = try gpa.alloc(f64, N);
    const im = try gpa.alloc(f64, N);
    const re2 = try gpa.alloc(f64, N);
    const im2 = try gpa.alloc(f64, N);
    const nb = 24;
    var sb: [nb]f64 = @splat(0);
    var eb: [nb]f64 = @splat(0);
    var sig_t: f64 = 0;
    var err_t: f64 = 0;
    var seg_sum: f64 = 0;
    var seg_n: f64 = 0;
    var worst_seg: f64 = 1e9;
    for (0..@min(a.len, b.len)) |c| {
        var s: usize = 0;
        while (s + N + best_d <= @min(n, b[c].len)) : (s += N / 2) {
            var fsig: f64 = 0;
            var ferr: f64 = 0;
            for (0..N) |i| {
                const w = 0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / N);
                re[i] = a[c][s + i] * w;
                im[i] = 0;
                re2[i] = (b[c][s + i + best_d] - a[c][s + i]) * w;
                im2[i] = 0;
            }
            fft(re, im);
            fft(re2, im2);
            for (1..N / 2) |k| {
                const f = @as(f64, @floatFromInt(k)) * fs / N;
                if (f > lp) break;
                const ps = re[k] * re[k] + im[k] * im[k];
                const pe = re2[k] * re2[k] + im2[k] * im2[k];
                const band: usize = @min(nb - 1, @as(usize, @intFromFloat(@max(0, 3 * @log2(f / 50)))));
                sb[band] += ps;
                eb[band] += pe;
                fsig += ps;
                ferr += pe;
            }
            sig_t += fsig;
            err_t += ferr;
            if (fsig > 1e-6 * N) {
                const snr = 10 * std.math.log10(fsig / (ferr + 1e-30));
                seg_sum += snr;
                seg_n += 1;
                worst_seg = @min(worst_seg, snr);
            }
        }
    }
    // pre-echo: at each attack in the reference (64-sample HP energy jumps 10x over the 8
    // blocks before), the decode error in the 1024 samples before it vs the reference there
    {
        const blk = 64;
        const nb2 = n / blk;
        var pe_sum: f64 = 0;
        var pe_n: f64 = 0;
        var pe_worst: f64 = -1e9;
        var prevhp: f64 = 0;
        const en = try gpa.alloc(f64, nb2);
        @memset(en, 0);
        for (0..nb2 * blk) |i| {
            const v: f64 = a[0][i];
            en[i / blk] += (v - prevhp) * (v - prevhp);
            prevhp = v;
        }
        var j: usize = 16;
        while (j < nb2) : (j += 1) {
            var mx: f64 = 0;
            for (j - 8..j) |k| mx = @max(mx, en[k]);
            if (!(en[j] > 10 * mx and en[j] > 1e-4)) continue;
            const o = j * blk;
            if (o < 2048 or o + best_d >= b[0].len) continue;
            var es: f64 = 0;
            var ee: f64 = 0;
            for (o - 1024..o - 64) |i| {
                es += @as(f64, a[0][i]) * a[0][i];
                const d = b[0][i + best_d] - a[0][i];
                ee += d * d;
            }
            const r = 10 * std.math.log10((ee + 1e-20) / (es + 1e-12));
            pe_sum += r;
            pe_n += 1;
            pe_worst = @max(pe_worst, r);
            j += 8;
        }
        std.debug.print("pre-echo: {d} attacks, error/signal before attack mean {d:.1} dB, worst {d:.1} dB\n", .{ pe_n, pe_sum / @max(pe_n, 1), pe_worst });
    }
    std.debug.print("SNR(<{d:.0} Hz) {d:.2} dB, segmental {d:.2} dB, worst segment {d:.2} dB\nband SNR:", .{ lp, 10 * std.math.log10(sig_t / err_t), seg_sum / @max(seg_n, 1), worst_seg });
    for (0..nb) |k| if (sb[k] > 0) std.debug.print(" {d:.0}Hz:{d:.1}", .{ 50 * std.math.pow(f64, 2, @as(f64, @floatFromInt(k)) / 3), 10 * std.math.log10(sb[k] / (eb[k] + 1e-30)) });
    std.debug.print("\n", .{});
}

// ---------------------------------------------------------------- table probing
// A probe: one mono 48 kHz 320 kbps frame whose granule 0 holds `bits` (big_values = 1 pair
// with table T, or 0 for count1-only), followed by an empty frame. 12 calibration probes first.
const BitW = struct {
    buf: std.ArrayList(u8) = .empty,
    acc: u64 = 0,
    n: u6 = 0,
    fn put(w: *BitW, gpa: std.mem.Allocator, v: u32, bits: u6) !void {
        if (bits == 0) return;
        w.acc = (w.acc << bits) | (v & ((@as(u64, 1) << bits) - 1));
        w.n += bits;
        while (w.n >= 8) {
            w.n -= 8;
            try w.buf.append(gpa, @truncate(w.acc >> w.n));
        }
        w.acc &= (@as(u64, 1) << w.n) - 1;
    }
};

const slot = 960 - 4 - 17;

fn frame(gpa: std.mem.Allocator, out: *std.ArrayList(u8), t: u32, c1: u32, bits: []const u8) !void {
    try out.appendSlice(gpa, &.{ 0xFF, 0xFB, 0xE4, 0xC4 });
    var sw: BitW = .{};
    defer sw.buf.deinit(gpa);
    try sw.put(gpa, 0, 9);
    try sw.put(gpa, 0, 5);
    try sw.put(gpa, 0, 4);
    // granule 0
    try sw.put(gpa, @intCast(bits.len), 12);
    try sw.put(gpa, if (t > 0) 1 else 0, 9);
    try sw.put(gpa, if (bits.len > 0) 182 else 0, 8);
    try sw.put(gpa, 0, 4);
    try sw.put(gpa, 0, 1);
    try sw.put(gpa, t, 5);
    try sw.put(gpa, 0, 5);
    try sw.put(gpa, 0, 5);
    try sw.put(gpa, 0, 4);
    try sw.put(gpa, 0, 3);
    try sw.put(gpa, 0, 1);
    try sw.put(gpa, 0, 1);
    try sw.put(gpa, c1, 1);
    // granule 1: empty
    try sw.put(gpa, 0, 30);
    try sw.put(gpa, 0, 29);
    std.debug.assert(sw.n == 0 and sw.buf.items.len == 17);
    try out.appendSlice(gpa, sw.buf.items);
    var md: BitW = .{};
    defer md.buf.deinit(gpa);
    for (bits) |b| try md.put(gpa, b - '0', 1);
    while (md.n != 0) try md.put(gpa, 1, 1);
    try out.appendSlice(gpa, md.buf.items);
    try out.appendNTimes(gpa, 0xFF, slot - md.buf.items.len);
}

fn calib(l: usize, buf: []u8) []const u8 {
    var k: usize = 0;
    for (0..l / 4) |_| {
        @memcpy(buf[k..][0..4], "1111");
        k += 4;
    }
    const val: u32 = @as(u32, 8) >> @intCast(l % 4);
    const code = 15 - val;
    for (0..4) |i| {
        buf[k] = if ((code >> @intCast(3 - i)) & 1 == 1) '1' else '0';
        k += 1;
    }
    buf[k] = '0';
    k += 1;
    for (0..8) |_| {
        buf[k] = '1';
        k += 1;
    }
    return buf[0..k];
}

fn probe(gpa: std.mem.Allocator, io: std.Io, list: []const u8, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(io, list, gpa, .unlimited);
    var out: std.ArrayList(u8) = .empty;
    var cb: [128]u8 = undefined;
    // two silent frames first (decoder warm-up), then calibration lines 0..11
    try frame(gpa, &out, 0, 1, "");
    try frame(gpa, &out, 0, 1, "");
    for (0..12) |l| {
        try frame(gpa, &out, 0, 1, calib(l, &cb));
        try frame(gpa, &out, 0, 1, "");
    }
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const t = try std.fmt.parseInt(u32, f.next().?, 10);
        const c1 = try std.fmt.parseInt(u32, f.next().?, 10);
        const bits = f.next() orelse "";
        try frame(gpa, &out, t, c1, bits);
        try frame(gpa, &out, 0, 1, "");
    }
    for (0..3) |_| try frame(gpa, &out, 0, 1, "");
    try cwd.writeFile(io, .{ .sub_path = path, .data = out.items });
}

const nl = 12;
const plen = 1800;

fn fit(gpa: std.mem.Allocator, io: std.Io, dec: []const u8, nprobes: usize, outp: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const a = try wav.readFile(gpa, io, cwd, dec);
    const x = a.channels[0];
    // probe p (calibration first) starts at frame 2 + 2p; the decoder trims `off` samples
    const off: usize = 529;
    const seg = struct {
        fn f(xx: []const f32, p: usize, o: usize) []const f32 {
            const s0 = (2 + 2 * p) * 1152 - o;
            return xx[s0 .. s0 + plen];
        }
    }.f;
    var basis: [nl][]const f32 = undefined;
    for (0..nl) |l| basis[l] = seg(x, l, off);
    // Gram matrix and its inverse (Gauss-Jordan)
    var g: [nl][2 * nl]f64 = undefined;
    for (0..nl) |i| for (0..nl) |j| {
        var s: f64 = 0;
        for (0..plen) |k| s += @as(f64, basis[i][k]) * basis[j][k];
        g[i][j] = s;
        g[i][nl + j] = if (i == j) 1 else 0;
    };
    for (0..nl) |c| {
        var piv = c;
        for (c..nl) |r| if (@abs(g[r][c]) > @abs(g[piv][c])) {
            piv = r;
        };
        std.mem.swap([2 * nl]f64, &g[c], &g[piv]);
        const d = g[c][c];
        for (0..2 * nl) |j| g[c][j] /= d;
        for (0..nl) |r| if (r != c) {
            const m = g[r][c];
            for (0..2 * nl) |j| g[r][j] -= m * g[c][j];
        };
    }
    var out: std.ArrayList(u8) = .empty;
    var maxres: f64 = 0;
    for (0..nl + nprobes) |p| {
        const s = seg(x, p, off);
        var bt: [nl]f64 = undefined;
        for (0..nl) |i| {
            var acc: f64 = 0;
            for (0..plen) |k| acc += @as(f64, basis[i][k]) * s[k];
            bt[i] = acc;
        }
        var res: f64 = 0;
        var en: f64 = 0;
        var line: [nl]f64 = undefined;
        for (0..nl) |i| {
            var acc: f64 = 0;
            for (0..nl) |j| acc += g[i][nl + j] * bt[j];
            line[i] = acc;
        }
        for (0..plen) |k| {
            var y: f64 = 0;
            for (0..nl) |i| y += line[i] * basis[i][k];
            res += (s[k] - y) * (s[k] - y);
            en += s[k] * s[k];
        }
        if (p >= nl) {
            const rr = if (en > 0) res / en else 0;
            maxres = @max(maxres, rr);
            var b: [64]u8 = undefined;
            for (0..nl) |i| {
                // value = |a|^(3/4) with sign
                const v = std.math.pow(f64, @abs(line[i]), 0.75);
                const iv: i64 = @intFromFloat(@round(v));
                const sv = if (line[i] < 0) -iv else iv;
                try out.appendSlice(gpa, try std.fmt.bufPrint(&b, "{d} ", .{sv}));
            }
            try out.appendSlice(gpa, try std.fmt.bufPrint(&b, "{d:.4}\n", .{rr}));
        }
    }
    std.debug.print("fit: {d} probes, max residual {d:.5}\n", .{ nprobes, maxres });
    try cwd.writeFile(io, .{ .sub_path = outp, .data = out.items });
}
