//! EQ v2 linear phase (D61). The kernel is designed from the **analog** magnitude of the static
//! bands (frequency sampling, zero phase, Kaiser window), so linear phase has no cramping either.
//! It runs as a uniform-partitioned overlap-save convolution (partition `part` samples, FFT 2·part).
//!
//! Latency = taps/2 + part (the kernel's centre plus one partition of buffering), a constant per
//! quality and sample rate, reported for PDC. Bands placed L/R/stereo go in an L/R stage; bands
//! placed M/S go in a second (M/S) stage. With both, latency doubles (as in Pro-Q).
//!
//! Kernels are designed on the control thread (`Kernel.design`, allocates); the audio thread only
//! copies a new kernel into its own buffers at a partition boundary and crossfades old → new over
//! one partition (`Conv.process`, RT-safe).
const std = @import("std");
const eq = @import("eq.zig");

pub const part = 256;

pub fn taps(q: Quality, fs: f64) usize {
    const base: usize = switch (q) {
        .low => 4096,
        .medium => 8192,
        .high => 16384,
    };
    // keep the kernel's time span (frequency resolution) across sample rates
    var n: usize = base;
    if (fs > 70_000) n *= 2;
    if (fs > 140_000) n *= 2;
    return n;
}

pub const Quality = enum { low, medium, high };

/// Latency of one stage in samples.
pub fn stageLatency(n: usize) usize {
    return n / 2 + part;
}

// ---------------------------------------------------------------- FFT

/// In-place iterative radix-2 complex FFT with its own twiddle table (allocated once).
pub fn Fft(comptime T: type) type {
    return struct {
        const Self = @This();
        n: usize,
        cs: []T,
        sn: []T,

        pub fn init(gpa: std.mem.Allocator, n: usize) !Self {
            std.debug.assert(std.math.isPowerOfTwo(n));
            const cs = try gpa.alloc(T, n / 2);
            errdefer gpa.free(cs);
            const sn = try gpa.alloc(T, n / 2);
            for (cs, sn, 0..) |*c, *s, k| {
                const a = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
                c.* = @floatCast(@cos(a));
                s.* = @floatCast(@sin(a));
            }
            return .{ .n = n, .cs = cs, .sn = sn };
        }

        pub fn deinit(f: *Self, gpa: std.mem.Allocator) void {
            gpa.free(f.cs);
            gpa.free(f.sn);
        }

        /// `inv` = e^{+i…}, unscaled.
        pub fn run(f: *const Self, re: []T, im: []T, inv: bool) void {
            const n = f.n;
            std.debug.assert(re.len == n and im.len == n);
            // bit reversal
            var j: usize = 0;
            for (0..n - 1) |i| {
                if (i < j) {
                    std.mem.swap(T, &re[i], &re[j]);
                    std.mem.swap(T, &im[i], &im[j]);
                }
                var m = n >> 1;
                while (m >= 1 and j & m != 0) : (m >>= 1) j ^= m;
                j |= m;
            }
            var size: usize = 2;
            while (size <= n) : (size <<= 1) {
                const half = size / 2;
                const step = n / size;
                var s: usize = 0;
                while (s < n) : (s += size) {
                    for (0..half) |k| {
                        const wr = f.cs[k * step];
                        const wi = if (inv) -f.sn[k * step] else f.sn[k * step];
                        const a = s + k;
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
}

// ---------------------------------------------------------------- kernel

/// Which static bands go into which stage/lane.
pub const Lanes = struct { lr: bool, ms: bool };

pub fn lanesOf(bands: []const eq.Band) Lanes {
    var o: Lanes = .{ .lr = false, .ms = false };
    for (bands) |b| {
        if (!b.enabled or b.dyn.on) continue;
        switch (b.place) {
            .stereo, .left, .right => o.lr = true,
            .mid, .side => o.ms = true,
        }
    }
    return o;
}

/// Designed, partitioned kernel spectra for up to 4 lanes (L, R, M, S). Immutable once built;
/// owned by the control thread (refcounted by the graphs that use it).
pub const Kernel = struct {
    n: usize,
    parts: usize,
    lanes: Lanes,
    /// spec[lane][p] = 2·part complex values (re then im), lane 0 L, 1 R, 2 M, 3 S.
    re: [4][]f32,
    im: [4][]f32,
    gen: u64,
    refs: u32 = 0,

    pub fn latency(k: *const Kernel) usize {
        var l: usize = 0;
        if (k.lanes.lr) l += stageLatency(k.n);
        if (k.lanes.ms) l += stageLatency(k.n);
        return l;
    }

    pub fn deinit(k: *Kernel, gpa: std.mem.Allocator) void {
        for (k.re) |s| gpa.free(s);
        for (k.im) |s| gpa.free(s);
        gpa.destroy(k);
    }

    /// Design for these bands (dynamic bands excluded: they run as IIR after the FIR).
    pub fn design(gpa: std.mem.Allocator, bands: []const eq.Band, fs: f64, n: usize, gen: u64) !*Kernel {
        const k = try gpa.create(Kernel);
        errdefer gpa.destroy(k);
        const parts = n / part;
        k.* = .{ .n = n, .parts = parts, .lanes = lanesOf(bands), .re = undefined, .im = undefined, .gen = gen };
        var made: usize = 0;
        errdefer for (0..made) |i| {
            gpa.free(k.re[i]);
            gpa.free(k.im[i]);
        };
        for (0..4) |i| {
            k.re[i] = try gpa.alloc(f32, parts * 2 * part);
            k.im[i] = gpa.alloc(f32, parts * 2 * part) catch |e| {
                gpa.free(k.re[i]);
                return e;
            };
            made += 1;
        }
        var big = try Fft(f64).init(gpa, n);
        defer big.deinit(gpa);
        var small = try Fft(f32).init(gpa, 2 * part);
        defer small.deinit(gpa);
        const re = try gpa.alloc(f64, n);
        defer gpa.free(re);
        const im = try gpa.alloc(f64, n);
        defer gpa.free(im);
        const h = try gpa.alloc(f64, n);
        defer gpa.free(h);
        var pr: [2 * part]f32 = undefined;
        var pi: [2 * part]f32 = undefined;
        const nf: f64 = @floatFromInt(n);
        const beta = 6.0;
        for (0..4) |lane| {
            // magnitude of this lane's bands at each bin (zero phase)
            for (0..n / 2 + 1) |b| {
                const f = @as(f64, @floatFromInt(b)) * fs / nf;
                var db: f64 = 0;
                for (bands) |band| {
                    if (!band.enabled or band.dyn.on) continue;
                    const in_lane = switch (band.place) {
                        .stereo => lane < 2,
                        .left => lane == 0,
                        .right => lane == 1,
                        .mid => lane == 2,
                        .side => lane == 3,
                    };
                    if (in_lane) db += eq.analogDb(band, @max(f, 0.01));
                }
                re[b] = std.math.pow(f64, 10, db / 20);
                im[b] = 0;
                if (b > 0 and b < n / 2) {
                    re[n - b] = re[b];
                    im[n - b] = 0;
                }
            }
            big.run(re, im, true);
            // circular shift by n/2 and window; h[0] = 0 keeps the response symmetric about n/2
            for (0..n) |i| {
                const src = (i + n / 2) % n;
                const m = (@as(f64, @floatFromInt(i)) - nf / 2) / (nf / 2);
                const w = bessel0(beta * @sqrt(@max(0, 1 - m * m))) / bessel0(beta);
                h[i] = if (i == 0) 0 else re[src] / nf * w;
            }
            for (0..parts) |p| {
                for (0..2 * part) |i| {
                    pr[i] = if (i < part) @floatCast(h[p * part + i]) else 0;
                    pi[i] = 0;
                }
                small.run(&pr, &pi, false);
                @memcpy(k.re[lane][p * 2 * part ..][0 .. 2 * part], &pr);
                @memcpy(k.im[lane][p * 2 * part ..][0 .. 2 * part], &pi);
            }
        }
        return k;
    }
};

fn bessel0(x: f64) f64 {
    var sum: f64 = 1;
    var term: f64 = 1;
    var k: f64 = 1;
    while (k < 40) : (k += 1) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
    }
    return sum;
}

// ---------------------------------------------------------------- runtime convolution

/// One lane of uniform-partitioned overlap-save convolution with crossfade between kernels.
const LaneConv = struct {
    /// Two kernel slots (current / previous) and the frequency-domain delay line.
    kre: [2][]f32,
    kim: [2][]f32,
    fre: []f32,
    fim: []f32,
    /// last 2·part input samples
    xin: [2 * part]f32 = @splat(0),
    out: [part]f32 = @splat(0),
};

pub const Conv = struct {
    n: usize,
    parts: usize,
    fft: Fft(f32),
    lane: [4]LaneConv,
    /// FDL write slot.
    head: usize = 0,
    /// input fill position within the current partition (0..part)
    fill: usize = 0,
    cur: u1 = 0,
    have: bool = false,
    gen: u64 = 0,
    lanes: Lanes = .{ .lr = false, .ms = false },
    /// partitions left in a crossfade (0 or 1)
    xf: bool = false,
    xf_lanes: Lanes = .{ .lr = false, .ms = false },
    // stage I/O FIFOs: samples are written at `fill` and read back `part` later
    inl: [4][part]f32 = @splat(@splat(0)),
    acc_re: [2 * part]f32 = undefined,
    acc_im: [2 * part]f32 = undefined,
    acc2_re: [2 * part]f32 = undefined,
    acc2_im: [2 * part]f32 = undefined,
    pub fn init(gpa: std.mem.Allocator, n: usize) !*Conv {
        const c = try gpa.create(Conv);
        errdefer gpa.destroy(c);
        const parts = n / part;
        c.* = .{ .n = n, .parts = parts, .fft = try Fft(f32).init(gpa, 2 * part), .lane = undefined };
        for (&c.lane) |*l| {
            l.* = .{ .kre = undefined, .kim = undefined, .fre = undefined, .fim = undefined };
            for (0..2) |s| {
                l.kre[s] = try gpa.alloc(f32, parts * 2 * part);
                l.kim[s] = try gpa.alloc(f32, parts * 2 * part);
                @memset(l.kre[s], 0);
                @memset(l.kim[s], 0);
            }
            l.fre = try gpa.alloc(f32, parts * 2 * part);
            l.fim = try gpa.alloc(f32, parts * 2 * part);
            @memset(l.fre, 0);
            @memset(l.fim, 0);
        }
        return c;
    }

    pub fn deinit(c: *Conv, gpa: std.mem.Allocator) void {
        for (&c.lane) |*l| {
            for (0..2) |s| {
                gpa.free(l.kre[s]);
                gpa.free(l.kim[s]);
            }
            gpa.free(l.fre);
            gpa.free(l.fim);
        }
        c.fft.deinit(gpa);
        gpa.destroy(c);
    }

    pub fn reset(c: *Conv) void {
        for (&c.lane) |*l| {
            @memset(l.fre, 0);
            @memset(l.fim, 0);
            l.xin = @splat(0);
            l.out = @splat(0);
        }
        c.inl = @splat(@splat(0));
        c.fill = 0;
        c.head = 0;
    }

    pub fn latency(c: *const Conv) usize {
        var l: usize = 0;
        if (c.lanes.lr) l += stageLatency(c.n);
        if (c.lanes.ms) l += stageLatency(c.n);
        return l;
    }

    /// Take a new kernel (at the next partition boundary the old one fades out). RT-safe copy.
    fn take(c: *Conv, k: *const Kernel) void {
        const nxt: u1 = c.cur ^ 1;
        for (0..4) |i| {
            @memcpy(c.lane[i].kre[nxt], k.re[i]);
            @memcpy(c.lane[i].kim[nxt], k.im[i]);
        }
        c.xf = c.have and std.meta.eql(c.lanes, k.lanes);
        if (!c.xf) c.reset(); // structure changed (latency changes too): restart clean
        c.xf_lanes = k.lanes;
        c.cur = nxt;
        c.lanes = k.lanes;
        c.gen = k.gen;
        c.have = true;
    }

    /// One partition for lane `li`: FDL push, multiply-accumulate with kernel slot `ks`.
    fn partition(c: *Conv, li: usize, block: *const [part]f32) void {
        const l = &c.lane[li];
        // shift input history: xin = [previous part | this part]
        @memcpy(l.xin[0..part], l.xin[part..]);
        @memcpy(l.xin[part..], block);
        var xr: [2 * part]f32 = l.xin;
        var xi: [2 * part]f32 = @splat(0);
        c.fft.run(&xr, &xi, false);
        const m = 2 * part;
        @memcpy(l.fre[c.head * m ..][0..m], &xr);
        @memcpy(l.fim[c.head * m ..][0..m], &xi);
        const a = c.mac(li, c.cur, &c.acc_re, &c.acc_im);
        if (c.xf) {
            _ = c.mac(li, c.cur ^ 1, &c.acc2_re, &c.acc2_im);
            for (0..part) |i| {
                const w = (@as(f32, @floatFromInt(i)) + 0.5) / part;
                l.out[i] = c.acc2_re[part + i] + (a[part + i] - c.acc2_re[part + i]) * w;
            }
        } else @memcpy(&l.out, a[part..]);
    }

    fn mac(c: *Conv, li: usize, ks: u1, re: *[2 * part]f32, im: *[2 * part]f32) *[2 * part]f32 {
        const l = &c.lane[li];
        const m = 2 * part;
        re.* = @splat(0);
        im.* = @splat(0);
        for (0..c.parts) |p| {
            const slot = (c.head + c.parts - p) % c.parts;
            const fr = l.fre[slot * m ..][0..m];
            const fi = l.fim[slot * m ..][0..m];
            const hr = l.kre[ks][p * m ..][0..m];
            const hi = l.kim[ks][p * m ..][0..m];
            const V = @Vector(16, f32);
            var i: usize = 0;
            while (i < m) : (i += 16) {
                const a: V = fr[i..][0..16].*;
                const b: V = fi[i..][0..16].*;
                const x: V = hr[i..][0..16].*;
                const y: V = hi[i..][0..16].*;
                re[i..][0..16].* = @as(V, re[i..][0..16].*) + a * x - b * y;
                im[i..][0..16].* = @as(V, im[i..][0..16].*) + a * y + b * x;
            }
        }
        c.fft.run(re, im, true);
        const s: f32 = 1.0 / @as(f32, @floatFromInt(m));
        for (re) |*v| v.* *= s;
        return re;
    }

    /// Process in place. `k` = the graph's current kernel (copied in when its generation is new,
    /// at a partition boundary). Latency `latency()` samples.
    pub fn process(c: *Conv, k: *const Kernel, l: []f32, r: []f32) void {
        for (l, r) |*x, *y| {
            if (c.fill == 0 and (!c.have or k.gen != c.gen)) c.take(k);
            var vl = x.*;
            var vr = y.*;
            // stage LR in, stage MS fed by stage LR's output (or the input)
            const i = c.fill;
            c.inl[0][i] = vl;
            c.inl[1][i] = vr;
            if (c.lanes.lr) {
                vl = c.lane[0].out[i];
                vr = c.lane[1].out[i];
            }
            if (c.lanes.ms) {
                c.inl[2][i] = 0.5 * (vl + vr);
                c.inl[3][i] = 0.5 * (vl - vr);
                const m = c.lane[2].out[i];
                const s = c.lane[3].out[i];
                vl = m + s;
                vr = m - s;
            }
            x.* = vl;
            y.* = vr;
            c.fill += 1;
            if (c.fill == part) {
                c.fill = 0;
                c.head = (c.head + 1) % c.parts;
                if (c.lanes.lr) {
                    c.partition(0, &c.inl[0]);
                    c.partition(1, &c.inl[1]);
                }
                if (c.lanes.ms) {
                    c.partition(2, &c.inl[2]);
                    c.partition(3, &c.inl[3]);
                }
                c.xf = false;
            }
        }
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "linear phase: impulse response symmetric, magnitude = analog, latency exact" {
    const gpa = testing.allocator;
    const fs = 48000.0;
    const n = taps(.medium, fs);
    const bands = [_]eq.Band{
        .{ .type = .bell, .freq = 1000, .gain_db = 6, .q = 1 },
        .{ .type = .high_shelf, .freq = 8000, .gain_db = -4, .q = 0.7 },
        .{ .type = .low_cut, .freq = 60, .slope_db = 24 },
    };
    const k = try Kernel.design(gpa, &bands, fs, n, 1);
    defer k.deinit(gpa);
    const c = try Conv.init(gpa, n);
    defer c.deinit(gpa);
    const lat = k.latency();
    try testing.expectEqual(n / 2 + part, lat);
    const len = lat * 2 + 64;
    const l = try gpa.alloc(f32, len);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, len);
    defer gpa.free(r);
    @memset(l, 0);
    @memset(r, 0);
    l[0] = 1;
    r[0] = 1;
    // odd chunk sizes: the FIFO makes the result independent of them
    var i: usize = 0;
    var step: usize = 7;
    while (i < len) {
        const m = @min(step, len - i);
        c.process(k, l[i..][0..m], r[i..][0..m]);
        i += m;
        step = step * 5 % 301 + 1;
    }
    // peak at the latency, symmetric around it
    var pk: usize = 0;
    for (l, 0..) |v, j| if (@abs(v) > @abs(l[pk])) {
        pk = j;
    };
    try testing.expectEqual(lat, pk);
    var asym: f32 = 0;
    for (1..n / 2 - 1) |m| asym = @max(asym, @abs(l[lat + m] - l[lat - m]));
    try testing.expect(asym < 1e-6);
    // magnitude vs analog
    var worst: f64 = 0;
    for ([_]f64{ 100, 300, 1000, 3000, 8000, 12000, 18000 }) |f| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (l, 0..) |v, j| {
            const w = 2 * std.math.pi * f * @as(f64, @floatFromInt(j)) / fs;
            re += v * @cos(w);
            im -= v * @sin(w);
        }
        var ref: f64 = 0;
        for (bands) |b| ref += eq.analogDb(b, f);
        worst = @max(worst, @abs(10 * std.math.log10(re * re + im * im) - ref));
    }
    std.debug.print("eq2 linear phase ({d} taps @48k): latency {d}, |asym| {e:.1}, max |mag err| {d:.3} dB (100 Hz–18 kHz)\n", .{ n, lat, asym, worst });
    try testing.expect(worst < 0.1);
}

test "linear phase: L/R + M/S bands → two stages, latency doubles" {
    const gpa = testing.allocator;
    const bands = [_]eq.Band{
        .{ .type = .bell, .freq = 1000, .gain_db = 6, .q = 1, .place = .left },
        .{ .type = .bell, .freq = 3000, .gain_db = -6, .q = 1, .place = .side },
    };
    const n = taps(.low, 48000);
    const k = try Kernel.design(gpa, &bands, 48000, n, 1);
    defer k.deinit(gpa);
    try testing.expectEqual(2 * (n / 2 + part), k.latency());
}
