//! Parametric EQ, zero-latency (minimum-phase IIR) mode. Ported from R7
//! (experiments/R7-fx-suite/src/eq.zig, docs/research/R7-fx-suite.md).
//!
//! Coefficients: RBJ Audio-EQ-Cookbook biquads; low/high cuts are Butterworth cascades
//! (6..96 dB/oct, a one-pole section for odd orders). State in f64, I/O in f32.
//! `process`, `setBand` and `configure` never allocate, lock or make syscalls, so the engine
//! may call them on the audio thread (R3 rule). Coefficient changes keep filter memory, so a
//! live edit does not reset the state; coefficient ramping is a later SPEC item.
const std = @import("std");
const core = @import("core");

/// Max sections per band: 96 dB/oct = order 16 = 8 biquads (+1 one-pole slot for odd orders).
const max_sections = 9;

pub const BandType = enum { bell, low_shelf, high_shelf, low_cut, high_cut, notch };
pub const Placement = enum { stereo, left, right, mid, side };

pub const Band = struct {
    enabled: bool = true,
    type: BandType,
    freq: f64,
    gain_db: f64 = 0,
    q: f64 = 0.7071,
    /// Cuts only: 6, 12, 18, ... 96 dB/oct.
    slope_db: u8 = 12,
    place: Placement = .stereo,
};

pub const Coefs = struct {
    b0: f64 = 1,
    b1: f64 = 0,
    b2: f64 = 0,
    a1: f64 = 0,
    a2: f64 = 0,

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

/// Map a project band (core.EqBand) to a DSP band. Placement is stereo: M1's model has none.
pub fn fromCore(b: core.EqBand) Band {
    return .{
        .enabled = b.on,
        .type = switch (b.kind) {
            .bell => .bell,
            .low_shelf => .low_shelf,
            .high_shelf => .high_shelf,
            .low_cut => .low_cut,
            .high_cut => .high_cut,
            .notch => .notch,
        },
        .freq = b.freq_hz,
        .gain_db = b.gain_db,
        .q = b.q,
        .slope_db = b.slope_db,
        .place = .stereo,
    };
}

/// An EQ with room for `max_bands` bands. `Eq` (24 bands) is R7's device; the engine uses
/// `TrackEq` (core.project.eq_bands = 8) to keep per-track state small.
pub fn EqN(comptime max_bands_: usize) type {
    return struct {
        const Self = @This();
        pub const max_bands = max_bands_;

        fs: f64,
        bands: [max_bands]BandState = [_]BandState{.{}} ** max_bands,
        n_bands: usize = 0,

        pub fn init(fs: f64) Self {
            return .{ .fs = fs };
        }

        /// Zero all filter memory (keeps the coefficients).
        pub fn reset(self: *Self) void {
            for (&self.bands) |*b| for (&b.secs) |*s| {
                s.z1 = .{ 0, 0 };
                s.z2 = .{ 0, 0 };
            };
        }

        /// Set band `i` (extends n_bands). Keeps filter state so live edits don't click on the
        /// state side. Frequencies are clamped below Nyquist so any sample rate is stable.
        pub fn setBand(self: *Self, i: usize, band_in: Band) void {
            std.debug.assert(i < max_bands);
            var band = band_in;
            band.freq = std.math.clamp(band.freq, 1.0, 0.49 * self.fs);
            const st = &self.bands[i];
            st.band = band;
            const fs = self.fs;
            switch (band.type) {
                .low_cut, .high_cut => {
                    const order: usize = @max(1, @min(16, band.slope_db / 6));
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

        /// Configure from the project model: band i = bands[i]; bands that are off stay in place
        /// (disabled) so their filter memory is ready when switched on.
        pub fn configure(self: *Self, bands: *const [core.project.eq_bands]core.EqBand) void {
            comptime std.debug.assert(max_bands >= core.project.eq_bands);
            for (bands, 0..) |b, i| self.setBand(i, fromCore(b));
        }

        /// RT-safe, in place, no allocation.
        pub fn process(self: *Self, left: []f32, right: []f32) void {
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
        pub fn responseDb(self: *const Self, f: f64, place: Placement) f64 {
            var db: f64 = 0;
            for (self.bands[0..self.n_bands]) |*b| {
                if (!b.band.enabled or b.band.place != place) continue;
                for (b.secs[0..b.n]) |s| db += s.c.magDb(f, self.fs);
            }
            return db;
        }
    };
}

pub const Eq = EqN(24);
pub const TrackEq = EqN(core.project.eq_bands);

/// UI helper: the response curve of a project EQ device at `fs`, without keeping an Eq around.
/// Fills `out_db[i]` for each frequency `freqs[i]`.
pub fn curveDb(bands: *const [core.project.eq_bands]core.EqBand, fs: f64, freqs: []const f64, out_db: []f64) void {
    var eq = TrackEq.init(fs);
    eq.configure(bands);
    for (freqs, out_db) |f, *o| o.* = eq.responseDb(f, .stereo);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "bell hits its gain at centre frequency, unity far away" {
    var eq = Eq.init(48000);
    eq.setBand(0, .{ .type = .bell, .freq = 1000, .gain_db = 6, .q = 1 });
    try testing.expectApproxEqAbs(6.0, eq.responseDb(1000, .stereo), 1e-9);
    try testing.expectApproxEqAbs(0.0, eq.responseDb(20, .stereo), 0.01);
}

test "butterworth cut is -3 dB at corner for every slope up to 96 dB/oct" {
    for ([_]u8{ 6, 12, 18, 24, 36, 48, 72, 96 }) |slope| {
        var eq = Eq.init(48000);
        eq.setBand(0, .{ .type = .low_cut, .freq = 400, .slope_db = slope });
        try testing.expectApproxEqAbs(-3.0103, eq.responseDb(400, .stereo), 0.01);
        // one octave below: about -slope dB (asymptote), within 1.5 dB
        const below = eq.responseDb(200, .stereo);
        const s: f64 = @floatFromInt(slope);
        try testing.expect(@abs(below + s) < 1.5);
    }
}

test "configure from core bands; shelves and off bands" {
    var bands: [core.project.eq_bands]core.EqBand = @splat(.{});
    bands[0] = .{ .on = true, .kind = .low_shelf, .freq_hz = 100, .gain_db = 6, .q = 0.707 };
    bands[3] = .{ .on = true, .kind = .high_cut, .freq_hz = 8000, .slope_db = 24 };
    bands[5] = .{ .on = false, .kind = .bell, .freq_hz = 1000, .gain_db = 12 };
    var eq = TrackEq.init(48000);
    eq.configure(&bands);
    try testing.expectApproxEqAbs(6.0, eq.responseDb(10, .stereo), 0.05);
    try testing.expectApproxEqAbs(-3.0103, eq.responseDb(8000, .stereo), 0.01);
    try testing.expectApproxEqAbs(0.0, eq.responseDb(1000, .stereo), 0.1); // band 5 is off
    var freqs = [_]f64{ 10, 8000 };
    var out: [2]f64 = undefined;
    curveDb(&bands, 48000, &freqs, &out);
    try testing.expectApproxEqAbs(eq.responseDb(10, .stereo), out[0], 1e-12);
}

test "process does not allocate and is stable at 44.1k with a band near Nyquist" {
    var eq = TrackEq.init(44100);
    var bands: [core.project.eq_bands]core.EqBand = @splat(.{});
    bands[0] = .{ .on = true, .kind = .bell, .freq_hz = 30_000, .gain_db = 6, .q = 1 };
    eq.configure(&bands);
    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    l[0] = 1;
    r[0] = 1;
    eq.process(&l, &r);
    for (l, r) |a, b| try testing.expect(std.math.isFinite(a) and std.math.isFinite(b) and @abs(a) < 4);
}

// ---- golden test (R7): fixtures are the first 12 000 frames of R7's input/golden pair. The IIR
// is causal, so a prefix of the golden is the golden of the prefix. Goldens come from R7's
// independent pure-Python reference (experiments/R7-fx-suite/ref/reference.py).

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
    for (preset, 0..) |b, i| eq.setBand(i, b);
    var i: usize = 0;
    while (i < in.l.len) : (i += 512) {
        const e = @min(i + 512, in.l.len);
        eq.process(in.l[i..e], in.r[i..e]);
    }
    var peak: f64 = 0;
    for (in.l, in.r, gold.l, gold.r) |a, b, c, d| peak = @max(peak, @max(@abs(@as(f64, a) - c), @abs(@as(f64, b) - d)));
    return peak;
}

test "EQ golden: render == R7 python reference within -120 dBFS" {
    const d = try goldenPeakDiff(&golden_preset);
    try testing.expect(d < 1e-6);
}

test "EQ golden catches a 1% frequency error (negative control)" {
    var wrong = golden_preset;
    wrong[2].freq *= 1.01;
    const d = try goldenPeakDiff(&wrong);
    try testing.expect(d > 1e-4);
}
