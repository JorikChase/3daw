//! Parametric EQ, "zero latency" (minimum-phase IIR) mode.
//! Coefficients: RBJ Audio-EQ-Cookbook (public, W3C-hosted); cut filters are
//! Butterworth cascades. State in f64, I/O in f32. No allocation, no locks: `process`
//! is realtime-safe. `setBand` is alloc-free too, so it may run on the audio thread
//! when a parameter-change message arrives (engine rule from R3).
const std = @import("std");

pub const max_bands = 24;
const max_sections = 5; // 48 dB/oct = 4 biquads (+1 one-pole for odd orders)

pub const BandType = enum { bell, low_shelf, high_shelf, low_cut, high_cut, notch };
pub const Placement = enum { stereo, left, right, mid, side };

pub const Band = struct {
    enabled: bool = true,
    type: BandType,
    freq: f64,
    gain_db: f64 = 0,
    q: f64 = 0.7071,
    slope_db: u8 = 12, // cuts only: 6,12,18,...,48
    place: Placement = .stereo,
};

pub const Coefs = struct {
    b0: f64 = 1, b1: f64 = 0, b2: f64 = 0, a1: f64 = 0, a2: f64 = 0,

    /// |H(e^jw)| in dB at frequency f.
    pub fn magDb(c: Coefs, f: f64, fs: f64) f64 {
        const w = 2 * std.math.pi * f / fs;
        const c1 = @cos(w);
        const s1 = @sin(w);
        const c2 = @cos(2 * w);
        const s2 = @sin(2 * w);
        const nr = c.b0 + c.b1 * c1 + c.b2 * c2;
        const ni = -(c.b1 * s1 + c.b2 * s2);
        const dr = 1 + c.a1 * c1 + c.a2 * c2;
        const di = -(c.a1 * s1 + c.a2 * s2);
        return 10 * std.math.log10((nr * nr + ni * ni) / (dr * dr + di * di));
    }
};

const Rbj = enum { bell, notch, lp2, hp2, ls, hs };

pub fn rbj(kind: Rbj, f: f64, gain_db: f64, q: f64, fs: f64) Coefs {
    const A = std.math.pow(f64, 10, gain_db / 40);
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

fn onePole(lowpass: bool, f: f64, fs: f64) Coefs {
    const K = @tan(std.math.pi * f / fs);
    const a1 = (K - 1) / (K + 1);
    if (lowpass) {
        const b0 = K / (1 + K);
        return .{ .b0 = b0, .b1 = b0, .a1 = a1 };
    }
    const b0 = 1 / (1 + K);
    return .{ .b0 = b0, .b1 = -b0, .a1 = a1 };
}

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

const BandState = struct {
    band: Band = .{ .type = .bell, .freq = 1000, .enabled = false },
    secs: [max_sections]Section = [_]Section{.{}} ** max_sections,
    n: usize = 0,

    inline fn run(b: *BandState, lane: usize, x: f64) f64 {
        var v = x;
        for (b.secs[0..b.n]) |*s| v = s.tick(lane, v);
        return v;
    }
};

pub const Eq = struct {
    fs: f64,
    bands: [max_bands]BandState = [_]BandState{.{}} ** max_bands,
    n_bands: usize = 0,

    pub fn init(fs: f64) Eq {
        return .{ .fs = fs };
    }

    /// Set band `i` (extends n_bands). Keeps filter state so live edits don't click
    /// on the state side; coefficient ramping/crossfade is a SPEC item, not done here.
    pub fn setBand(self: *Eq, i: usize, band: Band) void {
        const st = &self.bands[i];
        st.band = band;
        const fs = self.fs;
        switch (band.type) {
            .low_cut, .high_cut => {
                const order: usize = @max(1, @min(8, band.slope_db / 6));
                const lp = band.type == .high_cut;
                var n: usize = 0;
                if (order % 2 == 1) {
                    st.secs[n].c = onePole(lp, band.freq, fs);
                    n += 1;
                }
                var k: usize = 1;
                while (k <= order / 2) : (k += 1) {
                    // Butterworth pole angle from the negative real axis:
                    // even N: (2k-1)pi/(2N); odd N (real pole taken above): k*pi/N
                    const num: f64 = @floatFromInt(if (order % 2 == 0) 2 * k - 1 else 2 * k);
                    const fo: f64 = @floatFromInt(2 * order);
                    const q = 1.0 / (2.0 * @cos(num * std.math.pi / fo));
                    st.secs[n].c = rbj(if (lp) .lp2 else .hp2, band.freq, 0, q, fs);
                    n += 1;
                }
                st.n = n;
            },
            else => {
                const kind: Rbj = switch (band.type) {
                    .bell => .bell,
                    .notch => .notch,
                    .low_shelf => .ls,
                    .high_shelf => .hs,
                    else => unreachable,
                };
                st.secs[0].c = rbj(kind, band.freq, band.gain_db, band.q, fs);
                st.n = 1;
            },
        }
        if (i >= self.n_bands) self.n_bands = i + 1;
    }

    pub fn process(self: *Eq, left: []f32, right: []f32) void {
        for (left, right) |*lo, *ro| {
            var l: f64 = lo.*;
            var r: f64 = ro.*;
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

    /// Summed magnitude response (dB) of all enabled bands at f, for one placement
    /// (what the UI draws as the EQ curve; `.stereo` shows bands placed stereo).
    pub fn responseDb(self: *const Eq, f: f64, place: Placement) f64 {
        var db: f64 = 0;
        for (self.bands[0..self.n_bands]) |*b| {
            if (!b.band.enabled or b.band.place != place) continue;
            for (b.secs[0..b.n]) |s| db += s.c.magDb(f, self.fs);
        }
        return db;
    }
};

test "bell hits its gain at centre frequency, unity far away" {
    var eq = Eq.init(48000);
    eq.setBand(0, .{ .type = .bell, .freq = 1000, .gain_db = 6, .q = 1 });
    try std.testing.expectApproxEqAbs(6.0, eq.responseDb(1000, .stereo), 1e-9);
    try std.testing.expectApproxEqAbs(0.0, eq.responseDb(20, .stereo), 0.01);
}

test "butterworth cut is -3 dB at corner for every slope" {
    for ([_]u8{ 6, 12, 18, 24, 36, 48 }) |slope| {
        var eq = Eq.init(48000);
        eq.setBand(0, .{ .type = .low_cut, .freq = 100, .slope_db = slope });
        try std.testing.expectApproxEqAbs(-3.0103, eq.responseDb(100, .stereo), 0.01);
        // one octave below: about -slope dB (asymptote), within 1.5 dB
        const below = eq.responseDb(50, .stereo);
        const s: f64 = @floatFromInt(slope);
        try std.testing.expect(@abs(below + s) < 1.5);
    }
}
