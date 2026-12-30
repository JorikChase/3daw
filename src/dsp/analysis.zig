//! D79 analysis tap: the audio-thread side of the analysis devices (vectorscope, correlation,
//! spectrum, loudness, width). Audio passes through untouched; the tap keeps the latest stereo
//! samples in a lock-free ring (single writer, any number of readers) and, for the loudness
//! device, runs the BS.1770 meter on the audio thread so integrated loudness and LRA never miss
//! a sample when the UI is slow or hidden. Readers copy the latest window on the UI thread.
const std = @import("std");
const loudness = @import("loudness.zig");
const stereo = @import("stereo.zig");
const fft = @import("fft.zig");

pub const ring_len = 8192; // ≈ 170 ms at 48 kHz, ≥ 2 UI frames even at 15 fps
const A = std.atomic.Value(u32);

pub const Tap = struct {
    l: [ring_len]A = @splat(.init(0)),
    r: [ring_len]A = @splat(.init(0)),
    /// Samples written so far (release after the samples).
    pos: @import("core").rt.Atomic(u64) = .init(0),
    /// Loudness (audio thread only).
    meter: loudness.Meter = .{},
    meter_on: bool = false,
    /// Last seen value of the reset param: any change resets the meter.
    reset_seen: f32 = 0,
    /// Published loudness readout: M, S, I, LRA, TP L, TP R, max M, max S (f32 bits).
    out: [8]A = @splat(.init(@bitCast(-std.math.inf(f32)))),

    pub fn init(t: *Tap, fs: f64, with_meter: bool) void {
        t.* = .{};
        t.meter_on = with_meter;
        if (with_meter) t.meter = loudness.Meter.init(@floatCast(fs), 2);
    }

    /// Audio thread: record one chunk (and meter it). `reset` = the device's reset param.
    pub fn put(t: *Tap, l: []const f32, r: []const f32, reset: f32) void {
        const n = @min(l.len, r.len);
        var p = t.pos.load(.monotonic);
        for (l[0..n], r[0..n]) |a, b| {
            const i: usize = @intCast(p % ring_len);
            t.l[i].store(@bitCast(a), .monotonic);
            t.r[i].store(@bitCast(b), .monotonic);
            p += 1;
        }
        t.pos.store(p, .release);
        if (!t.meter_on) return;
        if (reset != t.reset_seen) {
            t.reset_seen = reset;
            t.meter.reset();
        }
        t.meter.process(&.{ l[0..n], r[0..n] });
        const o = t.meter.out;
        const v = [8]f32{ o.momentary, o.short_term, o.integrated, o.range, o.true_peak[0], o.true_peak[1], o.max_momentary, o.max_short_term };
        for (&t.out, v) |*d, x| d.store(@bitCast(x), .monotonic);
    }

    /// Any thread: copy the latest `dl.len` samples (oldest first). Returns how many were valid
    /// (fewer at the start of playback); the rest are zero.
    pub fn latest(t: *const Tap, dl: []f32, dr: []f32) usize {
        const want = @min(@min(dl.len, dr.len), ring_len);
        const end = t.pos.load(.acquire);
        const have: usize = @intCast(@min(end, want));
        const start = end - have;
        @memset(dl[0 .. want - have], 0);
        @memset(dr[0 .. want - have], 0);
        for (0..have) |k| {
            const i: usize = @intCast((start + k) % ring_len);
            dl[want - have + k] = @bitCast(t.l[i].load(.monotonic));
            dr[want - have + k] = @bitCast(t.r[i].load(.monotonic));
        }
        return have;
    }

    pub fn written(t: *const Tap) u64 {
        return t.pos.load(.acquire);
    }

    /// Any thread: the loudness readout as published after the last chunk.
    pub fn readout(t: *const Tap) loudness.Readout {
        var v: [8]f32 = undefined;
        for (&v, &t.out) |*x, *a| x.* = @bitCast(a.load(.monotonic));
        return .{ .momentary = v[0], .short_term = v[1], .integrated = v[2], .range = v[3], .true_peak = .{ v[4], v[5] }, .max_momentary = v[6], .max_short_term = v[7] };
    }
};


// ================================================================== UI-thread analysis

/// Log-spaced display bins 20 Hz … 20 kHz.
pub const bins = 128;
/// Scope points per frame (the latest samples, decimated).
pub const scope_pts = 512;
/// Spectrogram history rows (newest at `head`).
pub const spectro_rows = 160;
/// Correlation / short-term loudness history length (frames).
pub const hist_len = 480;
pub const fft_n = 4096;

pub const Kind = enum { scope, correlation, spectrum, loudness, width };

pub const Params = struct {
    /// scope
    gain_db: f32 = 0,
    auto_gain: bool = true,
    persistence_ms: f32 = 250,
    /// correlation / width window (ms)
    window_ms: f32 = 300,
    /// spectrum: 0 mid, 1 side, 2 left, 3 right
    channel: u8 = 0,
    slope: f32 = 4.5,
    range_db: f32 = 90,
    /// 0 slow, 1 normal, 2 fast
    speed: u8 = 1,
};

/// Everything a panel draws for one analysis device (UI thread).
pub const Frame = struct {
    live: bool = false,
    n_pts: u16 = 0,
    /// gain-applied L/R samples, oldest first (the panel maps them per style)
    pts_l: [scope_pts]f32 = @splat(0),
    pts_r: [scope_pts]f32 = @splat(0),
    scope_gain: f32 = 1,
    stats: stereo.Stats = .{},
    /// smoothed correlation (the needle) and width
    corr: f32 = 0,
    width: f32 = 0,
    balance: f32 = 0,
    /// width per band: lows (< 250 Hz), mids, highs (> 4 kHz)
    band_width: [3]f32 = @splat(0),
    spec_db: [bins]f32 = @splat(-140),
    peak_db: [bins]f32 = @splat(-140),
    loud: loudness.Readout = .{},
};

pub const State = struct {
    spec_db: [bins]f32 = @splat(-140),
    peak_db: [bins]f32 = @splat(-140),
    corr: f32 = 0,
    width: f32 = 0,
    balance: f32 = 0,
    band_width: [3]f32 = @splat(0),
    last_pos: u64 = 0,
    spectro: [spectro_rows * bins]u8 = @splat(0),
    spectro_head: usize = 0,
    corr_hist: [hist_len]f32 = @splat(0),
    short_hist: [hist_len]f32 = @splat(-70),
    hist_head: usize = 0,
    /// persistent scope phosphor history (oldest first, scaled by persistence_ms)
    scope_l: [scope_pts]f32 = @splat(0),
    scope_r: [scope_pts]f32 = @splat(0),
    scope_n: u16 = 0,
    scope_primed: bool = false,
    /// scratch
    l: [fft_n]f32 = undefined,
    r: [fft_n]f32 = undefined,
};

/// Bin edges: centre frequency of display bin `i` (log 20 Hz … 20 kHz).
pub fn binHz(i: usize) f32 {
    return 20 * std.math.pow(f32, 1000, (@as(f32, @floatFromInt(i)) + 0.5) / bins);
}

/// Magnitude spectrum (dBFS, a full-scale sine reads 0 dB) of `x` mapped to the display bins
/// (max of the FFT bins inside each display bin, interpolated where a display bin is narrower
/// than one FFT bin), tilted by `slope` dB/oct around 1 kHz.
pub fn spectrum(x: []const f32, fs: f32, slope: f32, out: *[bins]f32) void {
    fft.ensure();
    const n = x.len;
    var w: [fft_n]f32 = undefined;
    var xr: [fft_n / 2 + 1]f32 = undefined;
    var xi: [fft_n / 2 + 1]f32 = undefined;
    var zr: [fft_n / 2]f32 = undefined;
    var zi: [fft_n / 2]f32 = undefined;
    var wsum: f32 = 0;
    for (0..n) |i| {
        const hann = 0.5 - 0.5 * @cos(2 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)));
        w[i] = x[i] * hann;
        wsum += hann;
    }
    fft.forward(w[0..n], &xr, &xi, &zr, &zi);
    const scale = 2.0 / wsum;
    const hz_per_bin = fs / @as(f32, @floatFromInt(n));
    for (out, 0..) |*o, i| {
        const lo_hz = 20 * std.math.pow(f32, 1000, @as(f32, @floatFromInt(i)) / bins);
        const hi_hz = 20 * std.math.pow(f32, 1000, @as(f32, @floatFromInt(i + 1)) / bins);
        const k0: usize = @intFromFloat(@floor(lo_hz / hz_per_bin));
        const k1: usize = @min(n / 2, @as(usize, @intFromFloat(@ceil(hi_hz / hz_per_bin))));
        var m: f32 = 0;
        var k = k0;
        while (k <= k1) : (k += 1) m = @max(m, @sqrt(xr[k] * xr[k] + xi[k] * xi[k]));
        const fc = binHz(i);
        o.* = (if (m * scale > 1e-7) 20 * std.math.log10(m * scale) else -140) + slope * std.math.log2(fc / 1000);
    }
}

/// Per-band M/S energy → width per band (sqrt(S/M) of energies; 0 mono, 1 uncorrelated).
fn bandWidths(l: []const f32, r: []const f32, fs: f32, out: *[3]f32) void {
    var m: [fft_n]f32 = undefined;
    var sd: [fft_n]f32 = undefined;
    const n = l.len;
    for (0..n) |i| {
        m[i] = (l[i] + r[i]) * 0.5;
        sd[i] = (l[i] - r[i]) * 0.5;
    }
    var mr: [fft_n / 2 + 1]f32 = undefined;
    var mi: [fft_n / 2 + 1]f32 = undefined;
    var sr: [fft_n / 2 + 1]f32 = undefined;
    var si: [fft_n / 2 + 1]f32 = undefined;
    var zr: [fft_n / 2]f32 = undefined;
    var zi: [fft_n / 2]f32 = undefined;
    fft.forward(m[0..n], &mr, &mi, &zr, &zi);
    fft.forward(sd[0..n], &sr, &si, &zr, &zi);
    var em: [3]f64 = @splat(0);
    var es: [3]f64 = @splat(0);
    const hz_per_bin = fs / @as(f32, @floatFromInt(n));
    for (1..n / 2) |k| {
        const hz = @as(f32, @floatFromInt(k)) * hz_per_bin;
        const b: usize = if (hz < 250) 0 else if (hz < 4000) 1 else 2;
        em[b] += mr[k] * mr[k] + mi[k] * mi[k];
        es[b] += sr[k] * sr[k] + si[k] * si[k];
    }
    for (out, em, es) |*o, a, b| o.* = if (a > 1e-12) @floatCast(@sqrt(b / a)) else if (b > 1e-12) 2 else 0;
}

/// One UI frame: read the tap, update smoothed meters and histories in `st`, fill `out`.
/// `dt` = seconds since the last call. Cheap: one or two 4096-point FFTs for spectrum / width.
pub fn analyze(tap: *const Tap, kind: Kind, fs: f32, p: Params, dt: f32, st: *State, out: *Frame) void {
    fft.ensure();
    const pos = tap.written();
    const fresh = pos != st.last_pos;
    st.last_pos = pos;
    out.live = pos > 0;
    out.loud = tap.readout();
    const win_n: usize = @intCast(std.math.clamp(@as(usize, @intFromFloat(p.window_ms * 0.001 * fs)), 256, ring_len));
    const need: usize = switch (kind) {
        .spectrum, .width => fft_n,
        .scope => @max(scope_pts * 2, 2048),
        else => @min(win_n, fft_n),
    };
    _ = tap.latest(st.l[0..need], st.r[0..need]);
    const l = st.l[0..need];
    const r = st.r[0..need];
    // stereo statistics over the window (latest win_n samples of what was read)
    const wn = @min(win_n, need);
    const s = stereo.stats(l[need - wn ..], r[need - wn ..]);
    out.stats = s;
    const tau: f32 = 0.08;
    st.corr = stereo.smooth(st.corr, s.correlation, dt, tau);
    st.width = stereo.smooth(st.width, s.width, dt, tau);
    st.balance = stereo.smooth(st.balance, s.balance, dt, tau);
    out.corr = st.corr;
    out.width = st.width;
    out.balance = st.balance;
    // scope points: for the vectorscope, Persistence (20..2000 ms) controls how long the
    // phosphor trace retains older points across frames and how fast stale energy decays.
    {
        const take = @min(need, scope_pts * 2);
        const src_l = l[need - take ..];
        const src_r = r[need - take ..];
        var g = std.math.pow(f32, 10, p.gain_db / 20);
        if (p.auto_gain) g *= stereo.scopeGain(src_l, src_r);
        out.scope_gain = g;
        if (kind == .scope) {
            const pers_s = std.math.clamp(p.persistence_ms, 20, 2000) * 0.001;
            const n_avail: usize = take / 2;
            if (!st.scope_primed or pers_s <= 0.025) {
                for (0..n_avail) |i| {
                    st.scope_l[i] = src_l[i * 2] * g;
                    st.scope_r[i] = src_r[i * 2] * g;
                }
                st.scope_n = @intCast(n_avail);
                st.scope_primed = true;
            } else {
                // How many slots of the 512-point trail correspond to this frame's dt vs persistence_ms
                const dt_c = std.math.clamp(dt, 1.0 / 240.0, 0.25);
                const push_n: usize = @intCast(std.math.clamp(@as(usize, @intFromFloat(@round(@as(f32, scope_pts) * dt_c / pers_s))), 8, scope_pts));
                const decay = @exp(-dt_c / pers_s);
                if (push_n < scope_pts) {
                    const keep = scope_pts - push_n;
                    std.mem.copyForwards(f32, st.scope_l[0..keep], st.scope_l[push_n..scope_pts]);
                    std.mem.copyForwards(f32, st.scope_r[0..keep], st.scope_r[push_n..scope_pts]);
                    for (0..keep) |i| {
                        st.scope_l[i] *= decay;
                        st.scope_r[i] *= decay;
                    }
                }
                const dst0 = scope_pts - push_n;
                for (0..push_n) |i| {
                    const si = if (n_avail > 1) (i * (n_avail - 1)) / @max(1, push_n - 1) else 0;
                    const idx = @min(si * 2, src_l.len - 1);
                    st.scope_l[dst0 + i] = src_l[idx] * g;
                    st.scope_r[dst0 + i] = src_r[idx] * g;
                }
                st.scope_n = scope_pts;
            }
            out.n_pts = st.scope_n;
            out.pts_l = st.scope_l;
            out.pts_r = st.scope_r;
        } else {
            out.n_pts = @intCast(take / 2);
            for (0..out.n_pts) |i| {
                out.pts_l[i] = src_l[i * 2] * g;
                out.pts_r[i] = src_r[i * 2] * g;
            }
        }
    }
    if (kind == .spectrum or kind == .width) {
        var x: [fft_n]f32 = undefined;
        for (0..fft_n) |i| x[i] = switch (p.channel) {
            1 => (l[i] - r[i]) * 0.5,
            2 => l[i],
            3 => r[i],
            else => (l[i] + r[i]) * 0.5,
        };
        var now: [bins]f32 = undefined;
        spectrum(&x, fs, p.slope, &now);
        const rel: f32 = switch (p.speed) {
            0 => 0.9,
            2 => 0.12,
            else => 0.35,
        };
        for (&st.spec_db, &st.peak_db, now) |*a, *pk, v| {
            a.* = if (v > a.*) v else stereo.smooth(a.*, v, dt, rel); // instant attack, smooth release
            pk.* = if (v > pk.*) v else pk.* - 12 * dt; // peak hold falls 12 dB/s
        }
        out.spec_db = st.spec_db;
        out.peak_db = st.peak_db;
        if (fresh) {
            const row = st.spectro[st.spectro_head * bins ..][0..bins];
            for (row, now) |*c, v| c.* = @intFromFloat(std.math.clamp((v + p.range_db) / p.range_db, 0, 1) * 255);
            st.spectro_head = (st.spectro_head + 1) % spectro_rows;
        }
        var bw: [3]f32 = undefined;
        bandWidths(l, r, fs, &bw);
        for (&st.band_width, bw) |*a, v| a.* = stereo.smooth(a.*, v, dt, 0.15);
        out.band_width = st.band_width;
    }
    if (fresh) {
        st.corr_hist[st.hist_head] = st.corr;
        st.short_hist[st.hist_head] = if (std.math.isFinite(out.loud.short_term)) out.loud.short_term else -70;
        st.hist_head = (st.hist_head + 1) % hist_len;
    }
}

/// The analysis kind of a device kind (null for every other device).
pub fn kindOf(k: @import("core").project.DeviceKind) ?Kind {
    return switch (k) {
        .scope => .scope,
        .correlation => .correlation,
        .spectrum => .spectrum,
        .loudness => .loudness,
        .width => .width,
        else => null,
    };
}

/// Display params from a device's fx values (core.fx tables).
pub fn paramsOf(kind: Kind, fx: []const f32) Params {
    const F = @import("core").fx;
    var p: Params = .{};
    switch (kind) {
        .scope => {
            p.gain_db = fx[F.scope.gain];
            p.auto_gain = fx[F.scope.auto_gain] >= 0.5;
            p.persistence_ms = fx[F.scope.persistence];
        },
        .correlation => p.window_ms = fx[F.correlation.window],
        .width => p.window_ms = fx[F.width.window],
        .spectrum => {
            p.channel = @intFromFloat(std.math.clamp(fx[F.spectrum.channel], 0, 3));
            p.slope = fx[F.spectrum.slope];
            p.range_db = fx[F.spectrum.range];
            p.speed = @intFromFloat(std.math.clamp(fx[F.spectrum.speed], 0, 2));
        },
        .loudness => {},
    }
    return p;
}

/// Copies a frame (and the histories in `st`, by reference) into a UI view type with the
/// field names of `ui.types.AnalysisView` (generic so dsp does not depend on ui). Shared by the
/// desktop app and the web build.
pub fn fill(comptime V: type, av: *V, fr: *const Frame, st: *const State) void {
    av.live = fr.live;
    av.n_pts = fr.n_pts;
    av.pts_l = fr.pts_l;
    av.pts_r = fr.pts_r;
    av.scope_gain = fr.scope_gain;
    av.corr = fr.corr;
    av.width = fr.width;
    av.balance = fr.balance;
    av.corr_now = fr.stats.correlation;
    av.mid_rms = fr.stats.mid_rms;
    av.side_rms = fr.stats.side_rms;
    av.band_width = fr.band_width;
    av.spec_db = fr.spec_db;
    av.peak_db = fr.peak_db;
    av.spectro = &st.spectro;
    av.spectro_head = st.spectro_head;
    av.corr_hist = &st.corr_hist;
    av.short_hist = &st.short_hist;
    av.hist_head = st.hist_head;
    av.momentary = fr.loud.momentary;
    av.short_term = fr.loud.short_term;
    av.integrated = fr.loud.integrated;
    av.range = fr.loud.range;
    av.true_peak = fr.loud.true_peak;
    av.max_momentary = fr.loud.max_momentary;
    av.max_short_term = fr.loud.max_short_term;
}

test "analysis: a full-scale 1 kHz sine reads ~0 dB in its bin, silence elsewhere" {
    var x: [fft_n]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @sin(2 * std.math.pi * 1000 * @as(f32, @floatFromInt(i)) / 48000);
    var out: [bins]f32 = undefined;
    spectrum(&x, 48000, 0, &out);
    var best: usize = 0;
    for (out, 0..) |v, i| if (v > out[best]) {
        best = i;
    };
    try std.testing.expectApproxEqAbs(@as(f32, 1000), binHz(best), 60);
    try std.testing.expectApproxEqAbs(@as(f32, 0), out[best], 1.5);
    try std.testing.expect(out[bins - 4] < -60); // far above: only window leakage
}

test "analysis: analyze() on a mono tap reads +1 correlation, zero width" {
    const gpa = std.testing.allocator;
    const t = try gpa.create(Tap);
    defer gpa.destroy(t);
    t.init(48000, false);
    const st = try gpa.create(State);
    defer gpa.destroy(st);
    st.* = .{};
    var fr: Frame = .{};
    var c: [480]f32 = undefined;
    var ph: f32 = 0;
    for (0..20) |_| {
        for (&c) |*v| {
            v.* = 0.5 * @sin(ph);
            ph += 2 * std.math.pi * 440.0 / 48000.0;
        }
        t.put(&c, &c, 0);
    }
    for (0..60) |_| analyze(t, .width, 48000, .{}, 1.0 / 60.0, st, &fr);
    try std.testing.expect(fr.live);
    try std.testing.expectApproxEqAbs(@as(f32, 1), fr.corr, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), fr.width, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), fr.band_width[1], 0.01);
    try std.testing.expect(fr.n_pts == scope_pts);
}

test "analysis tap: latest window, oldest first, and loudness published" {
    const gpa = std.testing.allocator;
    const t = try gpa.create(Tap);
    defer gpa.destroy(t);
    t.init(48000, true);
    var l: [100]f32 = undefined;
    var r: [100]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        a.* = @floatFromInt(i);
        b.* = -@as(f32, @floatFromInt(i));
    }
    t.put(&l, &r, 0);
    var dl: [8]f32 = undefined;
    var dr: [8]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 8), t.latest(&dl, &dr));
    try std.testing.expectEqual(@as(f32, 92), dl[0]);
    try std.testing.expectEqual(@as(f32, 99), dl[7]);
    try std.testing.expectEqual(@as(f32, -99), dr[7]);
    var big: [200]f32 = undefined;
    var big2: [200]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 100), t.latest(&big, &big2));
    try std.testing.expectEqual(@as(f32, 0), big[0]); // zero-padded before the first sample
    // 2 s of a -23 dBFS 1 kHz sine: momentary published, a reset-param change clears it
    var ph: f32 = 0;
    var c1: [480]f32 = undefined;
    for (0..200) |_| {
        for (&c1) |*x| {
            x.* = std.math.pow(f32, 10, -23.0 / 20.0) * @sin(ph);
            ph += 2 * std.math.pi * 1000.0 / 48000.0;
        }
        t.put(&c1, &c1, 0);
    }
    try std.testing.expectApproxEqAbs(@as(f32, -23), t.readout().momentary, 0.15);
    t.put(&c1, &c1, 1);
    try std.testing.expect(!std.math.isFinite(t.readout().integrated));
}

test "analysis: scope persistence parameter controls phosphor trace retention" {
    const gpa = std.testing.allocator;
    const t = try gpa.create(Tap);
    defer gpa.destroy(t);
    t.init(48000, false);
    // Feed a 20 ms loud stereo burst, then 80 ms of silence
    var burst: [960]f32 = undefined;
    for (&burst, 0..) |*v, i| v.* = 0.8 * @sin(2 * std.math.pi * 440.0 * @as(f32, @floatFromInt(i)) / 48000.0);
    const silence: [960]f32 = @splat(0);

    // Short persistence (20 ms) vs long persistence (1500 ms)
    const st_short = try gpa.create(State);
    defer gpa.destroy(st_short);
    st_short.* = .{};
    const st_long = try gpa.create(State);
    defer gpa.destroy(st_long);
    st_long.* = .{};
    var fr_short: Frame = .{};
    var fr_long: Frame = .{};

    // Verify paramsOf reads F.scope.persistence
    var fx = @import("core").fx.defaults(.scope);
    fx[@import("core").fx.scope.persistence] = 1500;
    const p_parsed = paramsOf(.scope, &fx);
    try std.testing.expectApproxEqAbs(@as(f32, 1500), p_parsed.persistence_ms, 1e-3);

    t.put(&burst, &burst, 0);
    analyze(t, .scope, 48000, .{ .auto_gain = false, .persistence_ms = 20 }, 1.0 / 60.0, st_short, &fr_short);
    analyze(t, .scope, 48000, .{ .auto_gain = false, .persistence_ms = 1500 }, 1.0 / 60.0, st_long, &fr_long);
    // Now feed 5 frames of silence (~100 ms total)
    for (0..5) |_| {
        t.put(&silence, &silence, 0);
        analyze(t, .scope, 48000, .{ .auto_gain = false, .persistence_ms = 20 }, 1.0 / 60.0, st_short, &fr_short);
        analyze(t, .scope, 48000, .{ .auto_gain = false, .persistence_ms = 1500 }, 1.0 / 60.0, st_long, &fr_long);
    }
    var e_short: f64 = 0;
    var e_long: f64 = 0;
    for (0..fr_short.n_pts) |i| e_short += fr_short.pts_l[i] * fr_short.pts_l[i];
    for (0..fr_long.n_pts) |i| e_long += fr_long.pts_l[i] * fr_long.pts_l[i];
    // Short persistence cleared out to near-zero; long persistence retains the burst's afterglow!
    try std.testing.expect(e_short < 1e-4);
    try std.testing.expect(e_long > 1.0);
}
