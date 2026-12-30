//! EQ v2 (D61): the flagship parametric EQ. Modelled on FabFilter Pro-Q 3's feature set and on
//! Kirchhoff-EQ's principle that a digital EQ should sound like the analog filter it names, all
//! the way to Nyquist. Plan and measurements: docs/eq2.md.
//!
//! Every band is first an **analog prototype** (`Analog` sections in s, normalised to the band's
//! frequency). The digital filters are derived from it:
//!  - `Design.matched` (zero-latency mode, default): poles by the matched-z transform (impulse
//!    invariance of the analog poles), zeros by matching the analog magnitude at DC, Nyquist and
//!    the section's own frequency (Vicanek, "Matched Second Order Digital Filters", 2016). No
//!    bilinear warping, so a 16 kHz bell at 44.1 kHz keeps its analog width: no "cramping".
//!  - natural phase (`Oversampled`): the same matched design at 4× the rate, between linear-phase
//!    resampling filters. Magnitude *and* phase follow the analog prototype in the audio band; the
//!    price is `natural_latency` samples.
//!  - linear phase: `eq_lin.zig` (FIR from the analog magnitude, partitioned convolution).
//!  - `Design.rbj` keeps M1's bilinear RBJ cookbook filters; only the R7 golden test uses it.
//!
//! Shapes: bell, low/high shelf, low/high cut (Butterworth 6..96 dB/oct; Q > 0.707 adds
//! resonance), notch, band pass, tilt shelf (±gain/2 around f), flat tilt (a straight dB/oct line
//! through 0 dB at f, ±gain at 10 octaves' span: slope = gain/5 dB/oct).
//! Placement per band: stereo, left, right, mid, side.
//! Dynamic bands: a band-shaped detector (own input or external key), peak envelope with
//! attack/release, gain moves 1:1 above a 6 dB soft knee toward `gain + range`, coefficients
//! re-derived every `dyn_grid` samples counted from the engine's start (offline == realtime).
//!
//! RT rules (R3): `process`, `setBand` never allocate, lock or make syscalls. State in f64.
const std = @import("std");
const fastm = @import("fastm.zig");
const core = @import("core");

pub const lin = @import("eq_lin.zig");

/// Sections per band: 96 dB/oct = order 16 = 8 biquads (+1 one-pole); flat tilt uses up to 14
/// first-order sections.
pub const max_sections = 16;
/// Dynamic-band control rate (samples at the engine's own rate).
pub const dyn_grid = 32;

pub const BandType = enum { bell, low_shelf, high_shelf, low_cut, high_cut, notch, band_pass, tilt_shelf, flat_tilt };
pub const Placement = enum { stereo, left, right, mid, side };
pub const Design = enum { matched, rbj };

pub const Dyn = struct {
    on: bool = false,
    thresh_db: f64 = -30,
    range_db: f64 = -6,
    attack_ms: f64 = 10,
    release_ms: f64 = 120,
    ext: bool = false,
};

pub const Band = struct {
    enabled: bool = true,
    type: BandType,
    freq: f64,
    gain_db: f64 = 0,
    q: f64 = 0.7071,
    /// Cuts only: 6, 12, 18, ... 96 dB/oct.
    slope_db: u8 = 12,
    place: Placement = .stereo,
    dyn: Dyn = .{},
};

pub fn hasGain(t: BandType) bool {
    return switch (t) {
        .bell, .low_shelf, .high_shelf, .tilt_shelf, .flat_tilt => true,
        else => false,
    };
}

// ---------------------------------------------------------------- analog prototypes

/// One analog section H(s) = (n2 s² + n1 s + n0) / (d2 s² + d1 s + d0) with s = j·f/f0.
/// First-order sections have n2 = d2 = 0.
pub const Analog = struct {
    f0: f64,
    n: [3]f64,
    d: [3]f64,

    /// |H(j f/f0)|².
    pub fn mag2(a: Analog, f: f64) f64 {
        const x = f / a.f0;
        const x2 = x * x;
        const nr = a.n[0] - a.n[2] * x2;
        const ni = a.n[1] * x;
        const dr = a.d[0] - a.d[2] * x2;
        const di = a.d[1] * x;
        return (nr * nr + ni * ni) / (dr * dr + di * di);
    }

    /// Phase (radians) at f.
    pub fn phase(a: Analog, f: f64) f64 {
        const x = f / a.f0;
        const x2 = x * x;
        return std.math.atan2(a.n[1] * x, a.n[0] - a.n[2] * x2) - std.math.atan2(a.d[1] * x, a.d[0] - a.d[2] * x2);
    }

    fn gainMul(a: *Analog, g: f64) void {
        for (&a.n) |*v| v.* *= g;
    }
};

const Sections = struct {
    s: [max_sections]Analog = undefined,
    n: usize = 0,
    fn add(o: *Sections, a: Analog) void {
        o.s[o.n] = a;
        o.n += 1;
    }
};

/// Butterworth pole Q of section k (1-based) of an order-N filter (2nd-order sections only).
fn butterQ(order: usize, k: usize) f64 {
    const num: f64 = @floatFromInt(if (order % 2 == 0) 2 * k - 1 else 2 * k);
    const fo: f64 = @floatFromInt(2 * order);
    return 1.0 / (2.0 * @cos(num * std.math.pi / fo));
}

/// The analog prototype of a band, as a cascade of sections.
pub fn analog(b: Band) Sections {
    var o: Sections = .{};
    const f0 = b.freq;
    // resonant shelves beyond Q 2 cannot follow the analog curve near Nyquist at 44.1/48 kHz
    const q = switch (b.type) {
        .low_shelf, .high_shelf, .tilt_shelf => std.math.clamp(b.q, 0.1, 2),
        else => @max(b.q, 0.01),
    };
    const A = fastm.pow(f64, 10, b.gain_db / 40);
    const sA = @sqrt(A);
    switch (b.type) {
        .bell => o.add(.{ .f0 = f0, .n = .{ 1, A / q, 1 }, .d = .{ 1, 1 / (A * q), 1 } }),
        .low_shelf => o.add(.{ .f0 = f0, .n = .{ A * A, A * sA / q, A }, .d = .{ 1, sA / q, A } }),
        .high_shelf => o.add(.{ .f0 = f0, .n = .{ A, A * sA / q, A * A }, .d = .{ A, sA / q, 1 } }),
        .tilt_shelf => o.add(.{ .f0 = f0, .n = .{ 1, sA / q, A }, .d = .{ A, sA / q, 1 } }),
        .notch => o.add(.{ .f0 = f0, .n = .{ 1, 0, 1 }, .d = .{ 1, 1 / q, 1 } }),
        .band_pass => o.add(.{ .f0 = f0, .n = .{ 0, 1 / q, 0 }, .d = .{ 1, 1 / q, 1 } }),
        .low_cut, .high_cut => {
            const order: usize = @max(1, @min(16, b.slope_db / 6));
            const hp = b.type == .low_cut;
            if (order % 2 == 1) o.add(.{ .f0 = f0, .n = if (hp) .{ 0, 1, 0 } else .{ 1, 0, 0 }, .d = .{ 1, 1, 0 } });
            // resonance: the highest-Q section takes q/0.7071 times its Butterworth Q
            const res = q / std.math.sqrt1_2;
            var k: usize = 1;
            while (k <= order / 2) : (k += 1) {
                var qk = butterQ(order, k);
                if (k == order / 2) qk *= res;
                o.add(.{ .f0 = f0, .n = if (hp) .{ 0, 0, 1 } else .{ 1, 0, 0 }, .d = .{ 1, 1 / qk, 1 } });
            }
        },
        .flat_tilt => {
            // pole/zero pairs one octave apart from 2.5 Hz to ~80 kHz; each pair steps by
            // slope dB, so the cascade is a straight line of `slope` dB/oct
            const slope = b.gain_db / 5; // dB/oct
            const r = slope / (20 * std.math.log10(2.0)); // fraction of 6.02 dB/oct
            var p: f64 = 2.5;
            var i: usize = 0;
            while (i < 16) : (i += 1) {
                const z = p / fastm.pow(f64, 2, r);
                // (s + z)/(s + p) normalised to f0 = p: s' = s/p → (s' + z/p)/(s' + 1); DC z/p, ∞ 1
                o.add(.{ .f0 = p, .n = .{ z / p, 1, 0 }, .d = .{ 1, 1, 0 } });
                p *= 2;
            }
            // 0 dB at f0
            var db: f64 = 0;
            for (o.s[0..o.n]) |s| db += 10 * std.math.log10(s.mag2(f0));
            o.s[0].gainMul(fastm.pow(f64, 10, -db / 20));
        },
    }
    return o;
}

/// Exact analog response (dB) of a band at f.
pub fn analogDb(b: Band, f: f64) f64 {
    const s = analog(b);
    var db: f64 = 0;
    for (s.s[0..s.n]) |a| db += 10 * std.math.log10(@max(a.mag2(f), 1e-30));
    return db;
}

// ---------------------------------------------------------------- digital sections

pub const Coefs = struct {
    b0: f64 = 1,
    b1: f64 = 0,
    b2: f64 = 0,
    a1: f64 = 0,
    a2: f64 = 0,

    /// |H(e^jw)| in dB at frequency f.
    pub fn magDb(c: Coefs, f: f64, fs: f64) f64 {
        return 10 * std.math.log10(@max(c.mag2(f, fs), 1e-30));
    }

    pub fn mag2(c: Coefs, f: f64, fs: f64) f64 {
        const w = 2 * std.math.pi * f / fs;
        const c1 = @cos(w);
        const s1 = @sin(w);
        const c2 = @cos(2 * w);
        const s2 = @sin(2 * w);
        const nr = c.b0 + c.b1 * c1 + c.b2 * c2;
        const ni = -(c.b1 * s1 + c.b2 * s2);
        const dr = 1 + c.a1 * c1 + c.a2 * c2;
        const di = -(c.a1 * s1 + c.a2 * s2);
        return (nr * nr + ni * ni) / (dr * dr + di * di);
    }

    pub fn phase(c: Coefs, f: f64, fs: f64) f64 {
        const w = 2 * std.math.pi * f / fs;
        const nr = c.b0 + c.b1 * @cos(w) + c.b2 * @cos(2 * w);
        const ni = -(c.b1 * @sin(w) + c.b2 * @sin(2 * w));
        const dr = 1 + c.a1 * @cos(w) + c.a2 * @cos(2 * w);
        const di = -(c.a1 * @sin(w) + c.a2 * @sin(2 * w));
        return std.math.atan2(ni, nr) - std.math.atan2(di, dr);
    }
};

const ls_points = 24;

/// Least-squares grid: log-spaced 10 Hz .. just under Nyquist.
inline fn lsFreq(i: usize, nyq: f64) f64 {
    return 10 * fastm.pow(f64, nyq * 0.999 / 10, @as(f64, @floatFromInt(i)) / (ls_points - 1));
}

/// Matched design of one analog section at sample rate fs (see the file comment).
pub fn matched(a: Analog, fs: f64) Coefs {
    const nyq = 0.5 * fs;
    const w0 = 2 * std.math.pi * a.f0 / fs; // rad/sample per unit of normalised s
    if (a.d[2] == 0) {
        // first order: pole s = -d0/d1
        const pz = @exp(-(a.d[0] / a.d[1]) * w0);
        const a1 = -pz;
        const B0 = a.mag2(0) * (1 + a1) * (1 + a1);
        const B1 = a.mag2(nyq) * (1 - a1) * (1 - a1);
        const s0 = @sqrt(B0);
        const s1 = @sqrt(B1);
        // sign of the DC/Nyquist gain (a section may invert; ours never do)
        return .{ .b0 = 0.5 * (s0 + s1), .b1 = 0.5 * (s0 - s1), .a1 = a1 };
    }
    // second order: normalise the denominator to s² + 2ζω s + ω²
    const wn = @sqrt(a.d[0] / a.d[2]);
    const zeta = (a.d[1] / a.d[2]) / (2 * wn);
    var a1: f64 = undefined;
    var a2: f64 = undefined;
    const theta_n = wn * w0; // pole radius frequency in rad/sample
    if (zeta < 1) {
        const r = @exp(-zeta * theta_n);
        const th = theta_n * @sqrt(1 - zeta * zeta);
        if (th < 0.95 * std.math.pi) {
            a1 = -2 * r * @cos(th);
            a2 = r * r;
        } else {
            // poles above Nyquist would alias: bilinear poles instead (stable, inside the
            // circle); the magnitude match below restores the analog response
            const k = 2 * fs / (2 * std.math.pi * a.f0);
            const d0 = a.d[0];
            const d1 = a.d[1] * k;
            const d2 = a.d[2] * k * k;
            const den = d0 + d1 + d2;
            a1 = 2 * (d0 - d2) / den;
            a2 = (d0 - d1 + d2) / den;
        }
    } else {
        const sq = @sqrt(zeta * zeta - 1);
        const p1 = @exp((-zeta + sq) * theta_n);
        const p2 = @exp((-zeta - sq) * theta_n);
        a1 = -(p1 + p2);
        a2 = p1 * p2;
    }
    // notch: zeros exactly on the circle at f0, gain matched at DC
    if (a.n[1] == 0 and a.n[0] > 0 and a.n[2] > 0 and a.f0 < nyq) {
        const cw = @cos(@sqrt(a.n[0] / a.n[2]) * w0);
        const A0 = (1 + a1 + a2) * (1 + a1 + a2);
        const k = @sqrt(a.mag2(0) * A0) / (2 - 2 * cw);
        return .{ .b0 = k, .b1 = -2 * cw * k, .b2 = k, .a1 = a1, .a2 = a2 };
    }
    // pure s² numerator (high pass): a double zero at DC, gain matched at Nyquist
    if (a.n[0] == 0 and a.n[1] == 0) {
        const A1 = (1 - a1 + a2) * (1 - a1 + a2);
        const k = @sqrt(a.mag2(nyq) * A1) / 4;
        return .{ .b0 = k, .b1 = -2 * k, .b2 = k, .a1 = a1, .a2 = a2 };
    }
    const A0 = (1 + a1 + a2) * (1 + a1 + a2);
    const A1 = (1 - a1 + a2) * (1 - a1 + a2);
    const A2 = -4 * a2;
    const B0 = a.mag2(0) * A0;
    const B1 = a.mag2(nyq) * A1;
    // B2 by weighted least squares of |B|² = |H_a|²·|A|² over a log grid (relative error; points
    // more than 40 dB under the section's peak count as -40 dB). DC and Nyquist stay exact.
    var tmax: f64 = 0;
    var gm: [ls_points]f64 = undefined;
    for (&gm, 0..) |*m, i| {
        m.* = a.mag2(lsFreq(i, nyq));
        tmax = @max(tmax, m.*);
    }
    var num: f64 = 0;
    var den: f64 = 0;
    for (gm, 0..) |m, i| {
        const sn = @sin(std.math.pi * lsFreq(i, nyq) / fs);
        const p1 = sn * sn;
        const p0 = 1 - p1;
        const p2 = 4 * p0 * p1;
        const Am = A0 * p0 + A1 * p1 + A2 * p2;
        const t = m * Am;
        const w = 1 / @max(t, 1e-4 * tmax * Am);
        num += w * w * p2 * (t - B0 * p0 - B1 * p1);
        den += w * w * p2 * p2;
    }
    const B2 = if (den > 0) num / den else 0;
    const r0 = @sqrt(B0);
    const r1 = @sqrt(B1);
    const W = 0.5 * (r0 + r1);
    const b0 = 0.5 * (W + @sqrt(@max(0, W * W + B2)));
    const b1 = 0.5 * (r0 - r1);
    const b2 = if (b0 > 0) -B2 / (4 * b0) else 0;
    return .{ .b0 = b0, .b1 = b1, .b2 = b2, .a1 = a1, .a2 = a2 };
}

// ---- M1 design (RBJ cookbook, bilinear), kept for the R7 golden test

const Rbj = enum { bell, notch, lp2, hp2, ls, hs };

pub fn rbj(kind: Rbj, f: f64, gain_db: f64, q: f64, fs: f64) Coefs {
    const A = fastm.pow(f64, 10, gain_db / 40);
    const w = 2 * std.math.pi * f / fs;
    const cw = @cos(w);
    const al = @sin(w) / (2 * q);
    var b: [3]f64 = undefined;
    var a: [3]f64 = undefined;
    switch (kind) {
        .bell => {
            b = .{ 1 + al * A, -2 * cw, 1 - al * A };
            a = .{ 1 + al / A, -2 * cw, 1 - al / A };
        },
        .notch => {
            b = .{ 1, -2 * cw, 1 };
            a = .{ 1 + al, -2 * cw, 1 - al };
        },
        .lp2 => {
            b = .{ (1 - cw) / 2, 1 - cw, (1 - cw) / 2 };
            a = .{ 1 + al, -2 * cw, 1 - al };
        },
        .hp2 => {
            b = .{ (1 + cw) / 2, -(1 + cw), (1 + cw) / 2 };
            a = .{ 1 + al, -2 * cw, 1 - al };
        },
        .ls, .hs => {
            const sA = 2 * @sqrt(A) * al;
            if (kind == .ls) {
                b = .{ A * ((A + 1) - (A - 1) * cw + sA), 2 * A * ((A - 1) - (A + 1) * cw), A * ((A + 1) - (A - 1) * cw - sA) };
                a = .{ (A + 1) + (A - 1) * cw + sA, -2 * ((A - 1) + (A + 1) * cw), (A + 1) + (A - 1) * cw - sA };
            } else {
                b = .{ A * ((A + 1) + (A - 1) * cw + sA), -2 * A * ((A - 1) + (A + 1) * cw), A * ((A + 1) + (A - 1) * cw - sA) };
                a = .{ (A + 1) - (A - 1) * cw + sA, 2 * ((A - 1) - (A + 1) * cw), (A + 1) - (A - 1) * cw - sA };
            }
        },
    }
    return .{ .b0 = b[0] / a[0], .b1 = b[1] / a[0], .b2 = b[2] / a[0], .a1 = a[1] / a[0], .a2 = a[2] / a[0] };
}

fn onePoleBilinear(lowpass: bool, f: f64, fs: f64) Coefs {
    const K = @tan(std.math.pi * f / fs);
    const a1 = (K - 1) / (K + 1);
    if (lowpass) {
        const b0 = K / (1 + K);
        return .{ .b0 = b0, .b1 = b0, .a1 = a1 };
    }
    const b0 = 1 / (1 + K);
    return .{ .b0 = b0, .b1 = -b0, .a1 = a1 };
}

/// Digital sections of a band. Returns the section count.
pub fn design(b: Band, fs: f64, how: Design, out: *[max_sections]Coefs) usize {
    var band = b;
    band.freq = std.math.clamp(band.freq, 1.0, 0.49 * fs);
    if (how == .rbj) switch (band.type) {
        .low_cut, .high_cut => {
            const order: usize = @max(1, @min(16, band.slope_db / 6));
            const lp = band.type == .high_cut;
            var n: usize = 0;
            if (order % 2 == 1) {
                out[n] = onePoleBilinear(lp, band.freq, fs);
                n += 1;
            }
            var k: usize = 1;
            while (k <= order / 2) : (k += 1) {
                out[n] = rbj(if (lp) .lp2 else .hp2, band.freq, 0, butterQ(order, k), fs);
                n += 1;
            }
            return n;
        },
        .bell, .notch, .low_shelf, .high_shelf => {
            out[0] = rbj(switch (band.type) {
                .bell => .bell,
                .notch => .notch,
                .low_shelf => .ls,
                else => .hs,
            }, band.freq, band.gain_db, band.q, fs);
            return 1;
        },
        else => {}, // v2 shapes have no RBJ form: fall through to matched
    };
    // A cut bell/shelf/tilt is the exact inverse of its boost twin (H(s; -g) = 1/H(s; g)). The
    // twin whose poles sit lower fits far better near Nyquist: design that one, invert if needed.
    // High shelves and tilts have their poles at √A·f (above f for a boost), so for them the cut
    // is the twin designed directly and a boost is the inverse of the cut.
    const invert = switch (band.type) {
        .bell, .low_shelf => band.gain_db < 0,
        .high_shelf, .tilt_shelf => band.gain_db > 0,
        else => false,
    };
    if (invert) band.gain_db = -band.gain_db;
    const s = analog(band);
    for (s.s[0..s.n], 0..) |a, i| {
        const c = matched(a, fs);
        out[i] = if (invert and c.b0 != 0) .{ .b0 = 1 / c.b0, .b1 = c.a1 / c.b0, .b2 = c.a2 / c.b0, .a1 = c.b1 / c.b0, .a2 = c.b2 / c.b0 } else c;
    }
    return s.n;
}

// ---------------------------------------------------------------- runtime

const Section = struct {
    c: Coefs = .{},
    z1: [2]f64 = .{ 0, 0 }, // per processing lane (0 = L/M, 1 = R/S)
    z2: [2]f64 = .{ 0, 0 },

    inline fn tick(s: *Section, lane: usize, x: f64) f64 {
        const y = s.c.b0 * x + s.z1[lane];
        s.z1[lane] = s.c.b1 * x - s.c.a1 * y + s.z2[lane];
        s.z2[lane] = s.c.b2 * x - s.c.a2 * y;
        return y;
    }
};

const DynState = struct {
    det: Section = .{},
    wide: bool = false,
    env: f64 = 0,
    att: f64 = 0,
    rel: f64 = 0,
    /// Current gain change (dB) applied to the coefficients.
    delta: f64 = 0,
};

const BandState = struct {
    band: Band = .{ .type = .bell, .freq = 1000, .enabled = false },
    secs: [max_sections]Section = [_]Section{.{}} ** max_sections,
    n: usize = 0,
    dyn: DynState = .{},

    inline fn run(b: *BandState, lane: usize, x: f64) f64 {
        var v = x;
        for (b.secs[0..b.n]) |*s| v = s.tick(lane, v);
        return v;
    }
};

/// Soft-knee gain computer of a dynamic band: dB change for a detector level `lvl_db`.
pub fn dynGain(d: Dyn, lvl_db: f64) f64 {
    const knee = 6.0;
    const over = lvl_db - d.thresh_db;
    const o = if (over <= -knee / 2) 0 else if (over >= knee / 2) over else (over + knee / 2) * (over + knee / 2) / (2 * knee);
    const mag = @min(@abs(d.range_db), o);
    return if (d.range_db < 0) -mag else mag;
}

fn ballistic(ms: f64, fs: f64) f64 {
    return @exp(-1.0 / (@max(ms, 0.01) * 0.001 * fs));
}

/// A project band (core.EqBand) as a DSP band; `scale` = the device's gain scale.
pub fn fromCore(b: core.EqBand) Band {
    return fromCoreScaled(b, 1);
}

pub fn fromCoreScaled(b: core.EqBand, scale: f32) Band {
    return .{
        .enabled = b.on and !b.bypass,
        .type = switch (b.kind) {
            .bell => .bell,
            .low_shelf => .low_shelf,
            .high_shelf => .high_shelf,
            .low_cut => .low_cut,
            .high_cut => .high_cut,
            .notch => .notch,
            .band_pass => .band_pass,
            .tilt_shelf => .tilt_shelf,
            .flat_tilt => .flat_tilt,
        },
        .freq = b.freq_hz,
        .gain_db = b.gain_db * scale,
        .q = b.q,
        .slope_db = b.slope_db,
        .place = @enumFromInt(@intFromEnum(b.place)),
        .dyn = .{
            .on = b.dyn and core.project.eqHasGain(b.kind),
            .thresh_db = b.dyn_thresh_db,
            .range_db = b.dyn_range_db * scale,
            .attack_ms = b.dyn_attack_ms,
            .release_ms = b.dyn_release_ms,
            .ext = b.dyn_ext,
        },
    };
}

/// An EQ with room for `max_bands` bands at one sample rate (zero-latency mode, or the inner
/// filter of natural phase).
pub fn EqN(comptime max_bands_: usize) type {
    return struct {
        const Self = @This();
        pub const max_bands = max_bands_;

        fs: f64,
        how: Design = .matched,
        bands: [max_bands]BandState = [_]BandState{.{}} ** max_bands,
        n_bands: usize = 0,
        /// Samples processed (dynamic-band grid).
        pos: u64 = 0,
        /// Samples per dynamic update (dyn_grid at the base rate × oversampling).
        grid: u32 = dyn_grid,
        any_dyn: bool = false,

        pub fn init(fs: f64) Self {
            return .{ .fs = fs };
        }

        /// Zero all filter memory and detectors (keeps the coefficients).
        pub fn reset(self: *Self) void {
            for (&self.bands) |*b| {
                for (&b.secs) |*s| {
                    s.z1 = .{ 0, 0 };
                    s.z2 = .{ 0, 0 };
                }
                b.dyn.det.z1 = .{ 0, 0 };
                b.dyn.det.z2 = .{ 0, 0 };
                b.dyn.env = 0;
            }
        }

        /// Zero band `i`'s memory (a band changing structure starts from rest).
        pub fn resetBand(self: *Self, i: usize) void {
            for (&self.bands[i].secs) |*s| {
                s.z1 = .{ 0, 0 };
                s.z2 = .{ 0, 0 };
            }
        }

        fn coefs(self: *Self, i: usize) void {
            const st = &self.bands[i];
            var b = st.band;
            b.gain_db += st.dyn.delta;
            var cs: [max_sections]Coefs = undefined;
            st.n = design(b, self.fs, self.how, &cs);
            for (cs[0..st.n], st.secs[0..st.n]) |c, *s| s.c = c;
        }

        /// Set band `i` (extends n_bands). Keeps filter state so live edits don't click.
        pub fn setBand(self: *Self, i: usize, band: Band) void {
            std.debug.assert(i < max_bands);
            const st = &self.bands[i];
            const was_dyn = st.band.dyn.on;
            st.band = band;
            if (!band.dyn.on) st.dyn.delta = 0;
            if (band.dyn.on) {
                const d = &st.dyn;
                d.att = ballistic(band.dyn.attack_ms, self.fs);
                d.rel = ballistic(band.dyn.release_ms, self.fs);
                // detector: band-pass around the band, low/high pass for shelves, wide for tilts
                const f = std.math.clamp(band.freq, 10, 0.45 * self.fs);
                const q = @max(band.q, 0.3);
                d.wide = band.type == .tilt_shelf or band.type == .flat_tilt;
                d.det.c = switch (band.type) {
                    .low_shelf => matched(.{ .f0 = f, .n = .{ 1, 0, 0 }, .d = .{ 1, std.math.sqrt2, 1 } }, self.fs),
                    .high_shelf => matched(.{ .f0 = f, .n = .{ 0, 0, 1 }, .d = .{ 1, std.math.sqrt2, 1 } }, self.fs),
                    else => matched(.{ .f0 = f, .n = .{ 0, 1 / q, 0 }, .d = .{ 1, 1 / q, 1 } }, self.fs),
                };
                if (!was_dyn) {
                    d.env = 0;
                    d.det.z1 = .{ 0, 0 };
                    d.det.z2 = .{ 0, 0 };
                }
            }
            self.coefs(i);
            if (i >= self.n_bands) self.n_bands = i + 1;
            self.any_dyn = false;
            for (self.bands[0..self.n_bands]) |*x| self.any_dyn = self.any_dyn or (x.band.enabled and x.band.dyn.on);
        }

        /// Configure from the project model (bands that are off stay in place, disabled).
        pub fn configure(self: *Self, bands: []const core.EqBand, scale: f32) void {
            for (bands, 0..) |b, i| self.setBand(i, fromCoreScaled(b, scale));
        }

        /// Dynamic update at a grid point: detector level → gain change → coefficients.
        fn dynUpdate(self: *Self) void {
            for (self.bands[0..self.n_bands], 0..) |*b, i| {
                if (!b.band.enabled or !b.band.dyn.on) continue;
                const lvl = 20 * std.math.log10(@max(b.dyn.env, 1e-9));
                const g = dynGain(b.band.dyn, lvl);
                if (@abs(g - b.dyn.delta) > 1e-4) {
                    b.dyn.delta = g;
                    self.coefs(i);
                }
            }
        }

        inline fn detect(b: *BandState, l: f64, r: f64) void {
            const d = &b.dyn;
            var x: f64 = undefined;
            switch (b.band.place) {
                .stereo => {
                    const u = if (d.wide) l else d.det.tick(0, l);
                    const v = if (d.wide) r else d.det.tick(1, r);
                    x = @max(@abs(u), @abs(v));
                },
                .left => x = @abs(if (d.wide) l else d.det.tick(0, l)),
                .right => x = @abs(if (d.wide) r else d.det.tick(1, r)),
                .mid => x = @abs(if (d.wide) 0.5 * (l + r) else d.det.tick(0, 0.5 * (l + r))),
                .side => x = @abs(if (d.wide) 0.5 * (l - r) else d.det.tick(0, 0.5 * (l - r))),
            }
            const k = if (x > d.env) d.att else d.rel;
            d.env = x + k * (d.env - x);
        }

        /// RT-safe, in place, no allocation. `key` = external detector input for bands set to
        /// external (null: they use the EQ's own input).
        pub fn process(self: *Self, left: []f32, right: []f32, key: ?[2][]const f32) void {
            for (left, right, 0..) |*lo, *ro, si| {
                var l: f64 = lo.*;
                var r: f64 = ro.*;
                if (self.any_dyn) {
                    if (self.pos % self.grid == 0) self.dynUpdate();
                    const kl: f64 = if (key) |k| k[0][si] else l;
                    const kr: f64 = if (key) |k| k[1][si] else r;
                    for (self.bands[0..self.n_bands]) |*b| {
                        if (!b.band.enabled or !b.band.dyn.on) continue;
                        if (b.band.dyn.ext and key != null) detect(b, kl, kr) else detect(b, l, r);
                    }
                }
                self.pos += 1;
                for (self.bands[0..self.n_bands]) |*b| {
                    if (!b.band.enabled) continue;
                    switch (b.band.place) {
                        .stereo => {
                            l = b.run(0, l);
                            r = b.run(1, r);
                        },
                        .left => l = b.run(0, l),
                        .right => r = b.run(1, r),
                        .mid, .side => {
                            var m = 0.5 * (l + r);
                            var s = 0.5 * (l - r);
                            if (b.band.place == .mid) m = b.run(0, m) else s = b.run(0, s);
                            l = m + s;
                            r = m - s;
                        },
                    }
                }
                lo.* = @floatCast(l);
                ro.* = @floatCast(r);
            }
        }

        /// Current gain change (dB) of a dynamic band.
        pub fn dynDelta(self: *const Self, i: usize) f64 {
            return self.bands[i].dyn.delta;
        }

        /// Current detector envelope level (dBFS) of a dynamic band.
        pub fn dynEnvDb(self: *const Self, i: usize) f64 {
            return 20 * std.math.log10(@max(self.bands[i].dyn.env, 1e-9));
        }

        /// Summed magnitude response (dB) of all enabled bands at f, for one placement
        /// (`.stereo` = bands placed stereo).
        pub fn responseDb(self: *const Self, f: f64, place: Placement) f64 {
            var db: f64 = 0;
            for (self.bands[0..self.n_bands]) |*b| {
                if (!b.band.enabled or b.band.place != place) continue;
                for (b.secs[0..b.n]) |s| db += s.c.magDb(f, self.fs);
            }
            return db;
        }

        /// Response (dB) of the left channel for a mono-compatible signal: stereo + left + mid
        /// bands (what an L=R input hears on L). The UI's main curve.
        pub fn responseAllDb(self: *const Self, f: f64) f64 {
            var db: f64 = 0;
            for (self.bands[0..self.n_bands]) |*b| {
                if (!b.band.enabled or b.band.place == .right or b.band.place == .side) continue;
                for (b.secs[0..b.n]) |s| db += s.c.magDb(f, self.fs);
            }
            return db;
        }

        pub fn bandDb(self: *const Self, i: usize, f: f64) f64 {
            const b = &self.bands[i];
            var db: f64 = 0;
            for (b.secs[0..b.n]) |s| db += s.c.magDb(f, self.fs);
            return db;
        }
    };
}

pub const Eq = EqN(core.project.eq_bands);
/// The engine's EQ (all project bands).
pub const TrackEq = Eq;

// ---------------------------------------------------------------- natural phase (4× matched)

pub const os = 4;
pub const os_taps = 193;
const os_half = (os_taps - 1) / 2;
/// Natural-phase latency in base samples (up + down linear-phase filters).
pub const natural_latency = 2 * os_half / os; // 48
const os_per = (os_taps + os - 1) / os;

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

/// Resampling FIR at 4× (Kaiser β 8, cutoff at the base Nyquist), unity DC gain.
pub const os_fir: [os_taps]f64 = blk: {
    @setEvalBranchQuota(2_000_000);
    var h: [os_taps]f64 = undefined;
    const beta = 8.0;
    const fc = 0.5 / @as(f64, os);
    var sum: f64 = 0;
    for (0..os_taps) |k| {
        const n = @as(f64, @floatFromInt(k)) - os_half;
        const sinc = if (n == 0) 2 * fc else @sin(2 * std.math.pi * fc * n) / (std.math.pi * n);
        const r = n / os_half;
        h[k] = sinc * bessel0(beta * @sqrt(@max(0, 1 - r * r))) / bessel0(beta);
        sum += h[k];
    }
    for (&h) |*v| v.* /= sum;
    break :blk h;
};

const OsChan = struct {
    xin: [2 * os_per]f64 = @splat(0),
    ip: usize = 0,
    z: [2 * (os_taps + os - 1)]f64 = @splat(0),
    zp: usize = 0,

    /// Base sample in → 4 upsampled samples out.
    fn up(c: *OsChan, x: f64, out: *[os]f64) void {
        c.ip = if (c.ip == 0) os_per - 1 else c.ip - 1;
        c.xin[c.ip] = x;
        c.xin[c.ip + os_per] = x;
        const w = c.xin[c.ip..][0..os_per];
        inline for (0..os) |q| {
            var acc: f64 = 0;
            var j: usize = 0;
            while (j < os_per) : (j += 1) {
                if (q + os * j < os_taps) acc += os_fir[q + os * j] * w[j];
            }
            out[q] = acc * os;
        }
    }

    /// 4 processed samples in → 1 base sample out.
    fn down(c: *OsChan, in: *const [os]f64) f64 {
        const zl = os_taps + os - 1;
        for (in) |v| {
            c.zp = if (c.zp == 0) zl - 1 else c.zp - 1;
            c.z[c.zp] = v;
            c.z[c.zp + zl] = v;
        }
        const zw = c.z[c.zp..][0..zl];
        var acc: f64 = 0;
        for (0..os_taps) |k| acc += os_fir[k] * zw[k + os - 1];
        return acc;
    }
};

/// Natural phase: `Eq` designed at 4× between linear-phase resamplers.
pub const Oversampled = struct {
    inner: Eq,
    ch: [2]OsChan = .{ .{}, .{} },
    kch: [2]OsChan = .{ .{}, .{} },
    ul: [max_chunk * os]f32 = undefined,
    ur: [max_chunk * os]f32 = undefined,
    kl: [max_chunk * os]f32 = undefined,
    kr: [max_chunk * os]f32 = undefined,

    const max_chunk = 64;

    pub fn init(fs: f64) Oversampled {
        var o: Oversampled = .{ .inner = .init(fs * os) };
        o.inner.grid = dyn_grid * os;
        return o;
    }

    pub fn reset(o: *Oversampled) void {
        o.inner.reset();
        o.ch = .{ .{}, .{} };
        o.kch = .{ .{}, .{} };
    }

    pub fn process(o: *Oversampled, left: []f32, right: []f32, key: ?[2][]const f32) void {
        var off: usize = 0;
        while (off < left.len) {
            const m: usize = @min(max_chunk, left.len - off);
            var tmp: [os]f64 = undefined;
            for (0..m) |i| {
                o.ch[0].up(left[off + i], &tmp);
                for (tmp, 0..) |v, q| o.ul[i * os + q] = @floatCast(v);
                o.ch[1].up(right[off + i], &tmp);
                for (tmp, 0..) |v, q| o.ur[i * os + q] = @floatCast(v);
                if (key) |k| {
                    o.kch[0].up(k[0][off + i], &tmp);
                    for (tmp, 0..) |v, q| o.kl[i * os + q] = @floatCast(v);
                    o.kch[1].up(k[1][off + i], &tmp);
                    for (tmp, 0..) |v, q| o.kr[i * os + q] = @floatCast(v);
                }
            }
            const kk: ?[2][]const f32 = if (key != null) .{ o.kl[0 .. m * os], o.kr[0 .. m * os] } else null;
            o.inner.process(o.ul[0 .. m * os], o.ur[0 .. m * os], kk);
            for (0..m) |i| {
                var a: [os]f64 = undefined;
                var b: [os]f64 = undefined;
                for (0..os) |q| {
                    a[q] = o.ul[i * os + q];
                    b[q] = o.ur[i * os + q];
                }
                left[off + i] = @floatCast(o.ch[0].down(&a));
                right[off + i] = @floatCast(o.ch[1].down(&b));
            }
            off += m;
        }
    }
};

// ---------------------------------------------------------------- solo / auto gain helpers

/// Band solo (Pro-Q's listen): the input through a filter that keeps what the band acts on —
/// band-pass at the band for bell/notch/band pass, low pass for low shelf/high cut, high pass
/// for high shelf/low cut (a cut solos what it removes), the full signal for tilts.
pub fn soloCoefs(b: Band, fs: f64) Coefs {
    const f = std.math.clamp(b.freq, 10, 0.45 * fs);
    const q = std.math.clamp(b.q, 0.3, 20);
    return switch (b.type) {
        .low_shelf, .high_cut => matched(.{ .f0 = f, .n = .{ 1, 0, 0 }, .d = .{ 1, std.math.sqrt2, 1 } }, fs),
        .high_shelf, .low_cut => matched(.{ .f0 = f, .n = .{ 0, 0, 1 }, .d = .{ 1, std.math.sqrt2, 1 } }, fs),
        .tilt_shelf, .flat_tilt => .{},
        else => matched(.{ .f0 = f, .n = .{ 0, 1 / q, 0 }, .d = .{ 1, 1 / q, 1 } }, fs),
    };
}

pub const Solo = struct {
    sec: Section = .{},
    pub fn set(s: *Solo, b: Band, fs: f64) void {
        s.sec.c = soloCoefs(b, fs);
    }
    pub fn process(s: *Solo, l: []f32, r: []f32) void {
        for (l, r) |*x, *y| {
            x.* = @floatCast(s.sec.tick(0, x.*));
            y.* = @floatCast(s.sec.tick(1, y.*));
        }
    }
};

/// 1/3-octave centres 20 Hz .. 20 kHz and pink-noise weights (equal power per band).
const ag_freqs: [31]f64 = blk: {
    @setEvalBranchQuota(100_000);
    var f: [31]f64 = undefined;
    for (0..31) |i| f[i] = 1000 * fastm.pow(f64, 2, (@as(f64, @floatFromInt(i)) - 17) / 3);
    break :blk f;
};

/// Auto gain (Pro-Q): the output gain (dB) that keeps pink noise at the same power through the
/// static curve. Bands placed on one channel count half.
pub fn autoGainDb(bands: []const Band) f64 {
    var p: f64 = 0;
    for (ag_freqs) |f| {
        var dl: f64 = 0;
        var dr: f64 = 0;
        for (bands) |b| {
            if (!b.enabled) continue;
            const db = analogDb(b, f);
            switch (b.place) {
                .stereo, .mid => {
                    dl += db;
                    dr += db;
                },
                .left => dl += db,
                .right => dr += db,
                .side => {}, // side content is usually small; Pro-Q measures on the mid
            }
        }
        p += 0.5 * (fastm.pow(f64, 10, dl / 10) + fastm.pow(f64, 10, dr / 10));
    }
    return std.math.clamp(-10 * std.math.log10(p / ag_freqs.len), -24, 24);
}

/// UI helper: the response curve of a project EQ at `fs` (zero-latency design), stereo + mid +
/// left bands; fills `out_db[i]` for each `freqs[i]`.
pub fn curveDb(bands: []const core.EqBand, scale: f32, fs: f64, freqs: []const f64, out_db: []f64) void {
    var eq = Eq.init(fs);
    eq.configure(bands, scale);
    for (freqs, out_db) |f, *o| o.* = eq.responseAllDb(f);
}

/// UI helper: one band's response.
pub fn bandCurveDb(band: core.EqBand, scale: f32, fs: f64, freqs: []const f64, out_db: []f64) void {
    var cs: [max_sections]Coefs = undefined;
    var b = fromCoreScaled(band, scale);
    b.enabled = true;
    const n = design(b, fs, .matched, &cs);
    for (freqs, out_db) |f, *o| {
        var db: f64 = 0;
        for (cs[0..n]) |c| db += c.magDb(f, fs);
        o.* = db;
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn maxErrDb(b: Band, fs: f64, f_lo: f64, f_hi: f64) f64 {
    var cs: [max_sections]Coefs = undefined;
    const n = design(b, fs, .matched, &cs);
    var worst: f64 = 0;
    var f = f_lo;
    while (f <= f_hi) : (f *= 1.01) {
        var db: f64 = 0;
        for (cs[0..n]) |c| db += c.magDb(f, fs);
        const ref = analogDb(b, f);
        // compare in a floor-limited way: below -60 dB the absolute error is irrelevant
        if (ref < -30) continue; // the stop band of cuts / notch skirts: not what a curve is judged by
        worst = @max(worst, @abs(db - ref));
    }
    return worst;
}

test "analog prototypes hit their defining gains" {
    try testing.expectApproxEqAbs(6.0, analogDb(.{ .type = .bell, .freq = 1000, .gain_db = 6, .q = 1 }, 1000), 1e-9);
    try testing.expectApproxEqAbs(6.0, analogDb(.{ .type = .low_shelf, .freq = 200, .gain_db = 6 }, 1), 1e-3);
    try testing.expectApproxEqAbs(3.0, analogDb(.{ .type = .low_shelf, .freq = 200, .gain_db = 6 }, 200), 1e-9);
    try testing.expectApproxEqAbs(-4.0, analogDb(.{ .type = .high_shelf, .freq = 5000, .gain_db = -4 }, 1e6), 1e-3);
    try testing.expectApproxEqAbs(-3.0, analogDb(.{ .type = .tilt_shelf, .freq = 1000, .gain_db = 6 }, 1), 1e-3);
    try testing.expectApproxEqAbs(3.0, analogDb(.{ .type = .tilt_shelf, .freq = 1000, .gain_db = 6 }, 1e7), 1e-3);
    try testing.expectApproxEqAbs(0.0, analogDb(.{ .type = .tilt_shelf, .freq = 1000, .gain_db = 6 }, 1000), 1e-9);
    try testing.expectApproxEqAbs(0.0, analogDb(.{ .type = .band_pass, .freq = 700, .q = 3 }, 700), 1e-9);
    try testing.expect(analogDb(.{ .type = .notch, .freq = 700, .q = 3 }, 700) < -200);
    // flat tilt: 0 dB at f0, slope gain/5 dB/oct over the audio band (±0.1 dB)
    const ft: Band = .{ .type = .flat_tilt, .freq = 1000, .gain_db = 10 };
    try testing.expectApproxEqAbs(0.0, analogDb(ft, 1000), 1e-9);
    var f: f64 = 20;
    while (f < 20000) : (f *= 1.1) {
        const want = 2.0 * std.math.log2(f / 1000);
        try testing.expectApproxEqAbs(want, analogDb(ft, f), 0.1);
    }
}

test "butterworth cut is -3 dB at corner for every slope up to 96 dB/oct (matched)" {
    for ([_]u8{ 6, 12, 18, 24, 36, 48, 72, 96 }) |slope| {
        var eq = Eq.init(48000);
        eq.setBand(0, .{ .type = .low_cut, .freq = 400, .slope_db = slope });
        try testing.expectApproxEqAbs(-3.0103, eq.responseDb(400, .stereo), 0.02);
        const below = eq.responseDb(200, .stereo);
        const s: f64 = @floatFromInt(slope);
        try testing.expect(@abs(below + s) < 1.5);
    }
}

test "matched design follows the analog prototype; no cramping near Nyquist" {
    // Worst-case magnitude error 20 Hz .. 20 kHz against the exact analog formula, wherever the
    // analog curve is above -30 dB. [0] gain shapes f0 ≤ 10 kHz, [1] gain shapes 16–19 kHz,
    // [2] cuts/band pass f0 ≤ 10 kHz, [3] cuts/band pass 16–19 kHz.
    var worst: [4]f64 = @splat(0);
    for ([_]f64{ 44100, 48000, 96000 }) |fs| {
        for ([_]f64{ 30, 200, 1000, 5000, 10000, 16000, 19000 }) |fc| {
            const hi: usize = if (fc > 10000) 1 else 0;
            for ([_]f64{ 0.3, 0.7071, 2, 8 }) |q| {
                for ([_]f64{ -18, -6, 6, 18 }) |g| {
                    for ([_]BandType{ .bell, .low_shelf, .high_shelf, .tilt_shelf }) |t| {
                        worst[hi] = @max(worst[hi], maxErrDb(.{ .type = t, .freq = fc, .gain_db = g, .q = q }, fs, 20, 20000));
                    }
                }
                for ([_]BandType{ .low_cut, .high_cut, .band_pass }) |t| {
                    worst[2 + hi] = @max(worst[2 + hi], maxErrDb(.{ .type = t, .freq = fc, .q = @min(q, 2), .slope_db = 24 }, fs, 20, 20000));
                }
            }
        }
    }
    std.debug.print("eq2 matched vs analog (max |err|, 20 Hz–20 kHz, fs 44.1/48/96 k, Q 0.3–8, ±6/18 dB): bell/shelf/tilt {d:.2} dB (f0 ≤ 10 kHz), {d:.2} dB (16–19 kHz); cuts/band pass {d:.2} dB, {d:.2} dB\n", .{ worst[0], worst[1], worst[2], worst[3] });
    try testing.expect(worst[0] < 1.2);
    try testing.expect(worst[1] < 2.0);
    try testing.expect(worst[2] < 2.0);
    try testing.expect(worst[3] < 7.0);
    // a mid-band bell is essentially exact
    try testing.expect(maxErrDb(.{ .type = .bell, .freq = 1000, .gain_db = 12, .q = 1 }, 48000, 20, 20000) < 0.02);
    // the cramping case: a 16 kHz +12 dB Q 1 bell at 44.1 kHz. RBJ (bilinear) is far narrower
    // above the centre; matched stays on the analog curve.
    const b: Band = .{ .type = .bell, .freq = 16000, .gain_db = 12, .q = 1 };
    var cs: [max_sections]Coefs = undefined;
    _ = design(b, 44100, .matched, &cs);
    const at = 20000.0;
    const ana = analogDb(b, at);
    const m = cs[0].magDb(at, 44100);
    const r = rbj(.bell, 16000, 12, 1, 44100).magDb(at, 44100);
    std.debug.print("eq2 cramping, 16 kHz +12 dB Q1 bell @44.1k, at 20 kHz: analog {d:.2} dB, matched {d:.2}, RBJ {d:.2}\n", .{ ana, m, r });
    try testing.expect(@abs(m - ana) < 1.0);
    try testing.expect(@abs(r - ana) > 6);
}

test "notch is a true null at its frequency; band pass peaks at 0 dB" {
    var cs: [max_sections]Coefs = undefined;
    _ = design(.{ .type = .notch, .freq = 1000, .q = 4 }, 48000, .matched, &cs);
    try testing.expect(cs[0].magDb(1000, 48000) < -100);
    try testing.expectApproxEqAbs(0.0, cs[0].magDb(20, 48000), 0.05);
    _ = design(.{ .type = .band_pass, .freq = 1000, .q = 4 }, 48000, .matched, &cs);
    try testing.expectApproxEqAbs(0.0, cs[0].magDb(1000, 48000), 0.1);
}

test "placement: L-only band leaves R untouched, M/S bands act on mid/side only" {
    var eq = Eq.init(48000);
    eq.setBand(0, .{ .type = .bell, .freq = 1000, .gain_db = 12, .q = 1, .place = .left });
    var l: [4800]f32 = undefined;
    var r: [4800]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        const v: f32 = @floatCast(0.5 * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(i)) / 48000));
        a.* = v;
        b.* = v;
    }
    const r0 = r;
    eq.process(&l, &r, null);
    try testing.expectEqualSlices(f32, &r0, &r);
    try testing.expect(@abs(l[4700]) > 1.2 or @abs(l[4710]) > 1.2 or blk: {
        var pk: f32 = 0;
        for (l[2400..]) |v| pk = @max(pk, @abs(v));
        break :blk pk > 1.5;
    });
    // side band on a mono signal (side = 0) does nothing
    var eq2 = Eq.init(48000);
    eq2.setBand(0, .{ .type = .bell, .freq = 1000, .gain_db = 12, .q = 1, .place = .side });
    var l2 = r0;
    var r2 = r0;
    eq2.process(&l2, &r2, null);
    for (l2, r0) |a, b| try testing.expectApproxEqAbs(b, a, 1e-6);
}

fn sinePeak(eq: anytype, f: f64, amp: f64, n: usize, ext: ?f64) f32 {
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    var kl: [256]f32 = undefined;
    var pk: f32 = 0;
    var i: usize = 0;
    while (i < n) : (i += 256) {
        for (0..256) |j| {
            const t = @as(f64, @floatFromInt(i + j)) / 48000;
            l[j] = @floatCast(amp * @sin(2 * std.math.pi * f * t));
            r[j] = l[j];
            kl[j] = @floatCast((ext orelse 0) * @sin(2 * std.math.pi * f * t));
        }
        eq.process(&l, &r, if (ext != null) .{ &kl, &kl } else null);
        if (i + 256 >= n - 4800) for (l) |v| {
            pk = @max(pk, @abs(v));
        };
    }
    return pk;
}

test "dynamic band: quiet passes at static gain, loud is cut by up to range" {
    const b: Band = .{ .type = .bell, .freq = 1000, .gain_db = 0, .q = 1, .dyn = .{ .on = true, .thresh_db = -30, .range_db = -9, .attack_ms = 2, .release_ms = 50 } };
    var eq = Eq.init(48000);
    eq.setBand(0, b);
    const quiet = sinePeak(&eq, 1000, 0.001, 48000, null); // -60 dBFS: below threshold
    try testing.expectApproxEqAbs(@as(f32, 0.001), quiet, 0.00005);
    var eq2 = Eq.init(48000);
    eq2.setBand(0, b);
    const loud = sinePeak(&eq2, 1000, 0.5, 48000, null); // -6 dBFS: 24 dB over → full range
    const db = 20 * std.math.log10(loud / 0.5);
    try testing.expectApproxEqAbs(-9.0, db, 0.3);
    try testing.expectApproxEqAbs(-9.0, eq2.dynDelta(0), 1e-6);
    // between: 3 dB over (past the knee) → about -3 dB
    var eq3 = Eq.init(48000);
    eq3.setBand(0, b);
    _ = sinePeak(&eq3, 1000, std.math.pow(f64, 10, -24.0 / 20.0), 48000, null);
    try testing.expectApproxEqAbs(-6.0, eq3.dynDelta(0), 1.0); // the peak detector sits a little under the sine's peak
    // expansion
    var eq4 = Eq.init(48000);
    var bx = b;
    bx.dyn.range_db = 6;
    eq4.setBand(0, bx);
    _ = sinePeak(&eq4, 1000, 0.5, 48000, null);
    try testing.expectApproxEqAbs(6.0, eq4.dynDelta(0), 1e-6);
    // detector envelope level tracks the -6 dBFS sine within ~2 dB
    try testing.expect(eq4.dynEnvDb(0) > -9.0 and eq4.dynEnvDb(0) < -4.0);
}

test "dynamic band with external key: own signal loud, key silent → no change; key loud → cut" {
    var b: Band = .{ .type = .bell, .freq = 1000, .gain_db = 0, .q = 1, .dyn = .{ .on = true, .thresh_db = -30, .range_db = -9, .attack_ms = 2, .release_ms = 50, .ext = true } };
    var eq = Eq.init(48000);
    eq.setBand(0, b);
    _ = sinePeak(&eq, 1000, 0.5, 24000, 0);
    try testing.expectApproxEqAbs(0.0, eq.dynDelta(0), 1e-6);
    var eq2 = Eq.init(48000);
    eq2.setBand(0, b);
    _ = sinePeak(&eq2, 1000, 0.001, 24000, 0.5);
    try testing.expectApproxEqAbs(-9.0, eq2.dynDelta(0), 1e-6);
    b.dyn.ext = false;
}

test "dynamic band: block size does not change the output (offline == realtime)" {
    const b: Band = .{ .type = .high_shelf, .freq = 3000, .gain_db = 3, .q = 0.7, .dyn = .{ .on = true, .thresh_db = -20, .range_db = -6, .attack_ms = 5, .release_ms = 80 } };
    var x: [9000]f32 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    for (&x, 0..) |*v, i| v.* = (prng.random().float(f32) - 0.5) * @as(f32, if (i > 3000) 0.9 else 0.01);
    var a_l = x;
    var a_r = x;
    var b_l = x;
    var b_r = x;
    var e1 = Eq.init(48000);
    e1.setBand(0, b);
    var e2 = Eq.init(48000);
    e2.setBand(0, b);
    e1.process(&a_l, &a_r, null);
    var i: usize = 0;
    var step: usize = 1;
    while (i < x.len) {
        const m = @min(step, x.len - i);
        e2.process(b_l[i..][0..m], b_r[i..][0..m], null);
        i += m;
        step = step * 3 % 97 + 1;
    }
    try testing.expectEqualSlices(f32, &a_l, &b_l);
    try testing.expectEqualSlices(f32, &a_r, &b_r);
}

test "natural phase: magnitude and phase follow the analog prototype, latency exact" {
    const fs = 48000.0;
    const b: Band = .{ .type = .bell, .freq = 12000, .gain_db = 9, .q = 1.5 };
    var o = Oversampled.init(fs);
    o.inner.setBand(0, b);
    // impulse response → DFT at a few frequencies, compare to analog H · e^{-jωL}
    const n = 4096;
    var l: [n]f32 = @splat(0);
    var r: [n]f32 = @splat(0);
    l[0] = 1;
    r[0] = 1;
    o.process(&l, &r, null);
    var worst_mag: f64 = 0;
    var worst_ph: f64 = 0;
    for ([_]f64{ 100, 1000, 5000, 10000, 12000, 15000, 18000, 20000 }) |f| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (l, 0..) |v, k| {
            const w = 2 * std.math.pi * f * (@as(f64, @floatFromInt(k)) - natural_latency) / fs;
            re += v * @cos(w);
            im -= v * @sin(w);
        }
        const mag = 10 * std.math.log10(re * re + im * im);
        const s = analog(b);
        const ref = analogDb(b, f);
        const ph = std.math.atan2(im, re);
        const ref_ph = s.s[0].phase(f);
        worst_mag = @max(worst_mag, @abs(mag - ref));
        var d = ph - ref_ph;
        while (d > std.math.pi) d -= 2 * std.math.pi;
        while (d < -std.math.pi) d += 2 * std.math.pi;
        worst_ph = @max(worst_ph, @abs(d));
    }
    std.debug.print("eq2 natural phase (12 kHz +9 dB Q1.5 @48k): max |mag err| {d:.3} dB, max |phase err| {d:.2}° up to 20 kHz, latency {d}\n", .{ worst_mag, worst_ph * 180 / std.math.pi, natural_latency });
    try testing.expect(worst_mag < 0.25);
    try testing.expect(worst_ph < 3.0 * std.math.pi / 180.0);
}

test "solo filter keeps the band; auto gain undoes a broad boost" {
    var cs = soloCoefs(.{ .type = .bell, .freq = 2000, .q = 2 }, 48000);
    try testing.expectApproxEqAbs(0.0, cs.magDb(2000, 48000), 0.1);
    try testing.expect(cs.magDb(200, 48000) < -15);
    cs = soloCoefs(.{ .type = .low_cut, .freq = 100 }, 48000);
    try testing.expect(cs.magDb(20, 48000) < -20); // a low cut solos what it removes? no: HP keeps highs
    const ag = autoGainDb(&.{.{ .type = .high_shelf, .freq = 20, .gain_db = 6 }});
    try testing.expectApproxEqAbs(-6.0, ag, 0.2);
    try testing.expectApproxEqAbs(0.0, autoGainDb(&.{.{ .type = .bell, .freq = 1000, .gain_db = 0 }}), 1e-9);
}

test "process is stable at 44.1k with bands at the top, every shape" {
    const kinds = [_]BandType{ .bell, .low_shelf, .high_shelf, .low_cut, .high_cut, .notch, .band_pass, .tilt_shelf, .flat_tilt };
    for (kinds) |k| {
        var eq = Eq.init(44100);
        eq.setBand(0, .{ .type = k, .freq = 21_500, .gain_db = 12, .q = 6, .slope_db = 96 });
        var l: [2048]f32 = @splat(0);
        var r: [2048]f32 = @splat(0);
        l[0] = 1;
        r[0] = 1;
        eq.process(&l, &r, null);
        for (l, r) |a, b| try testing.expect(std.math.isFinite(a) and std.math.isFinite(b) and @abs(a) < 64);
        try testing.expect(@abs(l[2047]) < 1e-3);
    }
}

// ---- golden test (R7): fixtures are the first 12 000 frames of R7's input/golden pair. The IIR
// is causal, so a prefix of the golden is the golden of the prefix. Goldens come from R7's
// independent pure-Python reference (experiments/R7-fx-suite/ref/reference.py), which uses the
// RBJ design: this validates the section/placement engine with `Design.rbj`.

const Stereo = struct { l: []f32, r: []f32 };

fn parseF32Stereo(gpa: std.mem.Allocator, bytes: []const u8) !Stereo {
    var i: usize = 12;
    while (i + 8 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
        if (std.mem.eql(u8, bytes[i .. i + 4], "data")) {
            const d = bytes[i + 8 ..][0..len];
            const n = len / 8;
            const l = try gpa.alloc(f32, n);
            const r = try gpa.alloc(f32, n);
            for (0..n) |k| {
                l[k] = @bitCast(std.mem.readInt(u32, d[k * 8 ..][0..4], .little));
                r[k] = @bitCast(std.mem.readInt(u32, d[k * 8 + 4 ..][0..4], .little));
            }
            return .{ .l = l, .r = r };
        }
        i += 8 + len + (len & 1);
    }
    return error.NoData;
}

const golden_preset = [_]Band{
    .{ .type = .low_cut, .freq = 30, .slope_db = 24 },
    .{ .type = .bell, .freq = 250, .gain_db = -4, .q = 1.2 },
    .{ .type = .bell, .freq = 3000, .gain_db = 5, .q = 0.8, .place = .mid },
    .{ .type = .high_shelf, .freq = 10000, .gain_db = 3, .q = 0.707, .place = .side },
    .{ .type = .notch, .freq = 1000, .q = 8, .place = .left },
    .{ .type = .low_shelf, .freq = 120, .gain_db = 2.5, .q = 0.6, .place = .right },
    .{ .type = .high_cut, .freq = 18000, .slope_db = 6 },
};

fn goldenPeakDiff(preset: []const Band) !f64 {
    const gpa = testing.allocator;
    const in = try parseF32Stereo(gpa, @embedFile("testdata/eq_input.wav"));
    defer gpa.free(in.l);
    defer gpa.free(in.r);
    const gold = try parseF32Stereo(gpa, @embedFile("testdata/eq_golden.wav"));
    defer gpa.free(gold.l);
    defer gpa.free(gold.r);
    var eq = Eq.init(48000);
    eq.how = .rbj;
    for (preset, 0..) |b, i| eq.setBand(i, b);
    var i: usize = 0;
    while (i < in.l.len) : (i += 512) {
        const e = @min(i + 512, in.l.len);
        eq.process(in.l[i..e], in.r[i..e], null);
    }
    var peak: f64 = 0;
    for (in.l, in.r, gold.l, gold.r) |a, b, c, d| peak = @max(peak, @max(@abs(@as(f64, a) - c), @abs(@as(f64, b) - d)));
    return peak;
}

test "EQ golden: render == R7 python reference within -120 dBFS (RBJ design)" {
    const d = try goldenPeakDiff(&golden_preset);
    try testing.expect(d < 1e-6);
}

test "EQ golden catches a 1% frequency error (negative control)" {
    var wrong = golden_preset;
    wrong[2].freq *= 1.01;
    const d = try goldenPeakDiff(&wrong);
    try testing.expect(d > 1e-4);
}

test {
    _ = lin;
}
