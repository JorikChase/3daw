//! Clip time-stretch and pitch-shift (M4, docs/research/R13-stretch.md).
//!
//! A warped clip is described by a piecewise-linear `Map` from timeline samples (engine rate) to
//! source frames (media rate), built from the clip's warp markers. Three algorithms read it:
//!
//!  - `repitch`: variable-speed band-limited resampling along the map. Pitch follows speed.
//!    Stateless: every output sample is a pure function of its timeline position.
//!  - `beats` (`beats.zig`): the source is cut into slices at its onsets or on a grid; each
//!    slice plays at its own speed (× pitch) from the timeline position its start maps to,
//!    crossfaded at the joins, and loops (Transient Loop Mode) or fades (Transient Envelope)
//!    when slowed down. Attacks are never smeared. Stateless.
//!  - `pv`: phase vocoder with phase-gradient heap integration (Průša & Holighaus 2017) using the
//!    analysis phase differences for both derivatives, transient phase reset (spectral flux), a
//!    shared mid-channel phase so stereo stays coherent, and pitch shift by resampling the
//!    stretched stream (anti-aliased in the spectrum first). Stateful: one `Pv` voice per playing
//!    clip, preallocated, never allocating. Frames sit on a fixed grid anchored at the clip start,
//!    so the output does not depend on block size: offline == realtime for the same start point.
//!
//! Everything here is RT-safe after `ensure()` (tables) except `detectOnsets` (control thread).
const std = @import("std");
const core = @import("core");
const fft = @import("fft.zig");
pub const beats = @import("beats.zig");

pub const max_n = 4096;
pub const max_bins = max_n / 2 + 1;

// ---------------------------------------------------------------- interpolation kernel

/// Windowed-sinc half width (zero crossings each side) for fractional reads.
pub const k_half = 16;
const k_phases = 512;
const k_beta = 9.0;
const k_len = k_half * k_phases + 2;
var ktab: [k_len]f32 = undefined;
var kstate: std.atomic.Value(u8) = .init(0);

fn besselI0(x: f64) f64 {
    var sum: f64 = 1;
    var term: f64 = 1;
    const q = x * x / 4;
    var k: f64 = 1;
    while (k < 64) : (k += 1) {
        term *= q / (k * k);
        sum += term;
        if (term < sum * 1e-17) break;
    }
    return sum;
}

/// Build the FFT and kernel tables (idempotent). Call off the audio thread before rendering.
pub fn ensure() void {
    fft.ensure();
    if (kstate.load(.acquire) == 2) return;
    if (kstate.cmpxchgStrong(0, 1, .acq_rel, .acquire)) |_| {
        while (kstate.load(.acquire) != 2) std.atomic.spinLoopHint();
        return;
    }
    const ib = besselI0(k_beta);
    for (&ktab, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / k_phases;
        if (t >= k_half) {
            v.* = 0;
            continue;
        }
        const s = if (i == 0) 1.0 else @sin(std.math.pi * t) / (std.math.pi * t);
        const r = t / k_half;
        v.* = @floatCast(s * besselI0(k_beta * @sqrt(1 - r * r)) / ib);
    }
    kstate.store(2, .release);
}

inline fn kern(t_abs: f64) f32 {
    const x = t_abs * k_phases;
    const i: usize = @intFromFloat(x);
    if (i >= k_len - 1) return 0;
    const f: f32 = @floatCast(x - @as(f64, @floatFromInt(i)));
    return ktab[i] + (ktab[i + 1] - ktab[i]) * f;
}

/// Band-limited value of `x` at fractional position `pos` (zero outside). `c` = cutoff as a
/// fraction of Nyquist (≤ 1; lower it when reading faster than 1 sample per sample).
pub fn interp(x: []const f32, pos: f64, c: f64) f32 {
    const span = @as(f64, k_half) / c;
    const lo_f = @ceil(pos - span);
    const hi_f = @floor(pos + span);
    const len_f: f64 = @floatFromInt(x.len);
    if (hi_f < 0 or lo_f >= len_f) return 0;
    const lo: usize = @intFromFloat(@max(lo_f, 0));
    const hi: usize = @intFromFloat(@min(hi_f, len_f - 1));
    var acc: f32 = 0;
    if (c >= 1) {
        // fast path: unit cutoff, kernel phase steps by exactly 1 per tap
        var d = pos - @as(f64, @floatFromInt(lo));
        for (x[lo .. hi + 1]) |v| {
            acc += v * kern(@abs(d));
            d -= 1;
        }
        return acc;
    }
    var d = (pos - @as(f64, @floatFromInt(lo))) * c;
    for (x[lo .. hi + 1]) |v| {
        acc += v * kern(@abs(d));
        d -= c;
    }
    return acc * @as(f32, @floatCast(c));
}

// ---------------------------------------------------------------- warp map

/// Piecewise-linear map timeline sample → source frame. `t` strictly increasing, `s`
/// non-decreasing, len ≥ 2. Extrapolated with the end segments' slopes.
pub const Map = struct {
    t: []const f64,
    s: []const f64,

    /// Index i of the segment [t[i], t[i+1]) holding `x` (clamped to the end segments).
    pub fn segment(m: Map, x: f64) usize {
        const n = m.t.len;
        var lo: usize = 0;
        var hi: usize = n - 2;
        if (x >= m.t[hi]) return hi;
        while (lo < hi) {
            const mid = (lo + hi + 1) / 2;
            if (m.t[mid] <= x) lo = mid else hi = mid - 1;
        }
        return lo;
    }

    pub fn slope(m: Map, i: usize) f64 {
        return (m.s[i + 1] - m.s[i]) / (m.t[i + 1] - m.t[i]);
    }

    pub fn atSeg(m: Map, i: usize, x: f64) f64 {
        return m.s[i] + (x - m.t[i]) * m.slope(i);
    }

    pub fn at(m: Map, x: f64) f64 {
        return m.atSeg(m.segment(x), x);
    }

    /// Timeline position where the map reaches source frame `y` (first one if flat).
    pub fn inverse(m: Map, y: f64) f64 {
        const n = m.s.len;
        var i: usize = 0;
        if (y >= m.s[n - 2]) {
            i = n - 2;
        } else {
            var lo: usize = 0;
            var hi: usize = n - 2;
            while (lo < hi) {
                const mid = (lo + hi + 1) / 2;
                if (m.s[mid] <= y) lo = mid else hi = mid - 1;
            }
            i = lo;
        }
        const ds = m.s[i + 1] - m.s[i];
        if (ds <= 0) return m.t[i];
        return m.t[i] + (y - m.s[i]) * (m.t[i + 1] - m.t[i]) / ds;
    }
};

// ---------------------------------------------------------------- clip description

/// `hq` (R26, docs/research/R26-warp.md): harmonic/percussive split, harmonic part through a
/// two-resolution PV (long window below the crossover), percussive part through the anchored PV.
pub const Algo = enum { repitch, beats, pv, hq };

/// Which side of a spectral crossover a PV voice keeps (R26 multi-resolution).
pub const Band = enum { full, low, high };

pub const PvParams = struct {
    /// FFT size (power of two, 512 .. the voice's capacity).
    n: u16 = 4096,
    /// Frames per window length (synthesis hop = n / overlap).
    overlap: u8 = 4,
    /// Phase reset on detected transients.
    transients: bool = true,
    /// Keep only one side of a crossover at `split` (fraction of the source Nyquist), with a
    /// raised-cosine transition ±`split_oct` octaves. `low` + `high` of the same voice settings sum
    /// to `full` (the phases do not depend on the band).
    band: Band = .full,
    split: f32 = 0,
    split_oct: f32 = 0.25,
    /// `low` only: also drop what is below this second crossover (0 = none), making the voice a
    /// band-pass between `split_lo` and `split`. Stacked voices sharing their crossovers still sum
    /// to the full band.
    split_lo: f32 = 0,
    /// Integrate phases only over the bins the band keeps (plus a margin). Saves most of the
    /// PGHI cost of a narrow band; phases near the band edges may then differ from a `full` voice's.
    trim: bool = false,
    /// `hq` long bands: fade this voice out around every onset in `Source.onsets` but the first
    /// (`duckGain`), so a window never holds an attack it cannot place. Silent frames are skipped.
    duck: bool = false,
    /// `hq` `lo` band: take over the `sub` and `low` bands' range wherever they duck out.
    fill: bool = false,
};

/// Gain of a ducking `hq` band (window `n`) for the frame at output position `u` (source
/// position `c` before anchoring): 0 while the window can reach an onset of `s.onsets` (all but
/// the first, the clip start), rising over another half window to 1 (raised cosine). Two attacks
/// closer than a long window cannot both be placed by one frame; near them the shorter `lo`
/// window (anchored at each) plays the band instead.
fn duckGain(s: *const Source, u: f64, c: f64, n: usize) f32 {
    const on = s.onsets;
    if (on.len < 2) return 1;
    const pe = s.pitch * s.rate;
    const j = onsetIndex(on, c);
    var r: f64 = std.math.inf(f64);
    for ([_]usize{ j, @min(j + 1, on.len - 1) }) |k| {
        if (k == 0) continue;
        const d_out = @abs(u - pe * (s.map.inverse(on[k]) - @as(f64, @floatFromInt(s.origin))));
        const d_src = @abs(c - on[k]);
        r = @min(r, @min(d_out, d_src));
    }
    const half = 0.5 * @as(f64, @floatFromInt(n));
    if (r <= half) return 0;
    if (r >= 2 * half) return 1;
    return @floatCast(0.5 - 0.5 * @cos(std.math.pi * (r - half) / half));
}

/// Weight of bin `f` (fraction of Nyquist) in a voice with settings `p`.
pub fn bandWeight(p: PvParams, f: f32) f32 {
    return switch (p.band) {
        .full => 1,
        .low => lowWeight(f, p.split, p.split_oct) - (if (p.split_lo > 0) lowWeight(f, p.split_lo, p.split_oct) else 0),
        .high => 1 - lowWeight(f, p.split, p.split_oct),
    };
}

/// Weight of normalized frequency `f` (fraction of Nyquist) on the `low` side of a crossover.
pub fn lowWeight(f: f32, split: f32, oct: f32) f32 {
    if (f <= 0) return 1;
    const o = std.math.log2(f / split);
    if (o <= -oct) return 1;
    if (o >= oct) return 0;
    return 0.5 + 0.5 * @cos(std.math.pi * (o + oct) / (2 * oct));
}

/// `hq` settings (R26). Default: a window per band (docs/tests/complexpro-bands). The longer the
/// window, the lower its band, so every band resolves about the same musical interval:
///
///   - below `sub_split` (≈ 300 Hz at 48 kHz): `sub_n` 32768 (1.5 Hz bins);
///   - `sub_split` .. `low_split` (≈ 300–600 Hz): `low_n` 16384;
///   - `low_split` .. `split` (≈ 600 Hz–1.9 kHz): `long_n` 8192;
///   - above `split`: the anchored Complex Pro PV (`hi_n` 4096) keeps transients.
///
/// The long bands are anchored only at low-band attacks (`Source.lo_onsets`), so a hat over a pad
/// leaves the pad alone. Two attacks closer than a long window cannot both be placed by one
/// frame, so around each low-band attack but the clip start the `sub` and `low` bands fade out
/// over a half window and the `lo` band (8192, anchored at the attack) plays their range: a kick
/// keeps the two-band voice's sharpness, a sustained chord between kicks gets the long windows.
/// `bands = 2` is
/// the original R26 two-resolution voice (8192 below `split`). `hpss` = the harmonic/percussive
/// variant (measured worse: the soft masks split a partial between two voices whose phases
/// disagree; kept for comparison).
pub const HqParams = struct {
    /// 4: sub / low / long / hi windows. 2: R26's two-resolution voice (long / hi only).
    bands: u8 = 4,
    sub_n: u16 = 32768,
    sub_overlap: u8 = 8,
    /// Crossover sub | low, fraction of the source Nyquist (0.0125 ≈ 300 Hz at 48 kHz).
    sub_split: f32 = 0.0125,
    low_n: u16 = 16384,
    low_overlap: u8 = 8,
    /// Crossover low | long (0.025 ≈ 600 Hz at 48 kHz).
    low_split: f32 = 0.025,
    long_n: u16 = 8192,
    long_overlap: u8 = 8,
    hi_n: u16 = 4096,
    hi_overlap: u8 = 8,
    perc_n: u16 = 4096,
    perc_overlap: u8 = 4,
    /// Crossover, fraction of the source Nyquist (0.08 ≈ 1.9 kHz at 48 kHz).
    split: f32 = 0.08,
    /// Harmonic/percussive split first (needs `Source.harm`/`perc`). Off: both bands read the
    /// clip itself and the high band is the anchored Complex Pro PV.
    hpss: bool = false,
    /// Onset anchoring in the long low band too (its zone is half the long window), at
    /// `Source.lo_onsets` only: the onsets that carry a low-band attack (`lowOnsets`).
    lo_anchor: bool = true,
};

/// The onsets (first one always kept) whose energy below `split` (fraction of Nyquist) rises by at
/// least `rise_db` from the 40 ms before to the 25 ms after: the attacks the `hq` low band must
/// anchor (kicks, bass plucks), as opposed to hats and snares over a sustained pad. Control
/// thread; caller frees.
pub fn lowOnsets(gpa: std.mem.Allocator, l: []const f32, r: []const f32, rate: f64, onsets: []const f64, split: f32, rise_db: f32) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(gpa);
    if (onsets.len == 0) return out.toOwnedSlice(gpa);
    try out.append(gpa, onsets[0]);
    // two one-pole lowpasses at the crossover, evaluated around each onset only
    const a: f32 = @floatCast(@exp(-std.math.pi * @as(f64, split)));
    const pre: usize = @intFromFloat(0.04 * rate);
    const post: usize = @intFromFloat(0.025 * rate);
    const warm: usize = @intFromFloat(0.05 * rate);
    for (onsets[1..]) |on| {
        const o: usize = @intFromFloat(@max(on, 0));
        if (o < pre + warm or o + post >= l.len) continue;
        var y1: f32 = 0;
        var y2: f32 = 0;
        var e_pre: f64 = 0;
        var e_post: f64 = 0;
        for (o - pre - warm..o + post) |i| {
            y1 = (1 - a) * 0.5 * (l[i] + r[i]) + a * y1;
            y2 = (1 - a) * y1 + a * y2;
            if (i >= o) e_post += y2 * y2 else if (i >= o - pre) e_pre += y2 * y2;
        }
        const rise = 10 * std.math.log10((e_post / @as(f64, @floatFromInt(post)) + 1e-12) / (e_pre / @as(f64, @floatFromInt(pre)) + 1e-12));
        if (rise >= rise_db) try out.append(gpa, on);
    }
    return out.toOwnedSlice(gpa);
}

/// Everything a stretched clip needs at render time (immutable, built by the graph compiler).
pub const Source = struct {
    ch: [2][]const f32,
    mono: bool,
    map: Map,
    /// Timeline sample of the clip start: the pv frame grid and the pitch resampler start here.
    origin: i64,
    /// Frequency factor from transpose/detune (2^(semitones/12)). Not used by `repitch`.
    pitch: f64 = 1,
    /// media_rate / engine_rate.
    rate: f64 = 1,
    algo: Algo = .pv,
    pv: PvParams = .{},
    /// Onsets in source frames, sorted, first = 0: segment starts for `beats`, anchors for `pv`
    /// with `transients` (empty → the pv falls back to spectral-flux phase reset).
    onsets: []const f64 = &.{},
    /// `hq`: the onsets the long low band anchors on (`lowOnsets`).
    lo_onsets: []const f64 = &.{},
    /// `hq`: harmonic part of `ch` (same length) and the percussive rest (`ch` − `harm`), from
    /// `hpss` on the control thread.
    harm: [2][]const f32 = .{ &.{}, &.{} },
    perc: [2][]const f32 = .{ &.{}, &.{} },
    hq: HqParams = .{},
    /// `beats` (pre-fix renderer, A/B only): fade length in engine samples at a segment's end.
    beat_fade: f64 = 192,
    /// `beats`: Transient Loop Mode, Transient Envelope, join fades (`beats.zig`).
    beats: beats.Params = .{},

    pub fn chan(s: *const Source, c: usize) []const f32 {
        return s.ch[if (s.mono) 0 else c];
    }
};

/// Render the stateless algorithms (`repitch`, `beats`) for timeline samples [t0, t0 + l.len).
/// Overwrites l/r.
pub fn renderStateless(s: *const Source, t0: i64, l: []f32, r: []f32) void {
    switch (s.algo) {
        .repitch => renderRepitch(s, t0, l, r),
        .beats => beats.render(s, t0, l, r),
        .pv, .hq => unreachable,
    }
}

fn renderRepitch(s: *const Source, t0: i64, l: []f32, r: []f32) void {
    const m = s.map;
    var seg = m.segment(@floatFromInt(t0));
    for (l, r, 0..) |*ol, *or_, i| {
        const t: f64 = @floatFromInt(t0 + @as(i64, @intCast(i)));
        while (seg + 2 < m.t.len and t >= m.t[seg + 1]) seg += 1;
        const speed = @abs(m.slope(seg));
        const c: f64 = if (speed <= 1) 1 else 0.97 / speed;
        const pos = m.atSeg(seg, t);
        ol.* = interp(s.chan(0), pos, c);
        or_.* = if (s.mono) ol.* else interp(s.chan(1), pos, c);
    }
}

/// Segment index j with onsets[j] ≤ y (0 if y precedes every onset).
pub fn onsetIndex(on: []const f64, y: f64) usize {
    var lo: usize = 0;
    var hi: usize = on.len - 1;
    while (lo < hi) {
        const mid = (lo + hi + 1) / 2;
        if (on[mid] <= y) lo = mid else hi = mid - 1;
    }
    return lo;
}

// ---------------------------------------------------------------- onsets (control thread)

/// Onset positions (source frames, sorted, first = 0) for `beats` mode: rises of ≥ 6 dB in the
/// high-frequency (first-difference) energy over 256-frame blocks, ≥ ~50 ms apart, refined to the
/// first sample of the rise. Caller frees.
pub fn detectOnsets(gpa: std.mem.Allocator, l: []const f32, r: []const f32, rate: f64) ![]f64 {
    return detectImpl(gpa, l, r, rate, 0.0005, null);
}

/// Beats-mode onsets, calibrated on Live 12.2.7 (D100 round 6, docs/tests/render-parity §3h):
/// the same rise detector, but (a) a candidate needs its broadband level to rise by at least
/// `live_rise_db` from the 30 ms before to the 10 ms after it: Live slices no sustained tone
/// (an 808's cycles, a piano's beating decay) where the first-difference energy alone pulses
/// with every period; (b) the slice starts 1 ms before the attack (Live: 35–48 samples at
/// 48 kHz on noise bursts), or at the last silent sample when the attack rises out of digital
/// silence (Live puts such a click exactly on its warped time). Caller frees.
pub fn detectOnsetsLive(gpa: std.mem.Allocator, l: []const f32, r: []const f32, rate: f64) ![]f64 {
    return detectImpl(gpa, l, r, rate, 0.001, live_rise_db);
}

/// `detectOnsetsLive`: least broadband level rise (dB, 10 ms after vs 30 ms before) of an onset.
pub const live_rise_db: f64 = 3;

fn levelDb(l: []const f32, r: []const f32, a: usize, b: usize) f64 {
    var e: f64 = 0;
    for (a..b) |i| {
        const x = 0.5 * (l[i] + r[i]);
        e += x * x;
    }
    return 10 * std.math.log10(e / @as(f64, @floatFromInt(@max(1, b - a))) + 1e-12);
}

fn detectImpl(gpa: std.mem.Allocator, l: []const f32, r: []const f32, rate: f64, pre_s: f64, rise_db: ?f64) ![]f64 {
    const block = 256;
    const nb = l.len / block;
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, 0);
    if (nb < 8) return out.toOwnedSlice(gpa);
    const le = try gpa.alloc(f32, nb);
    defer gpa.free(le);
    for (0..nb) |b| {
        var e: f64 = 0;
        var prev: f32 = if (b == 0) 0 else 0.5 * (l[b * block - 1] + r[b * block - 1]);
        for (b * block..(b + 1) * block) |i| {
            const x = 0.5 * (l[i] + r[i]);
            const d = x - prev;
            prev = x;
            e += d * d;
        }
        le[b] = @floatCast(10 * std.math.log10(e / block + 1e-12));
    }
    const min_gap: usize = @max(1, @as(usize, @intFromFloat(0.05 * rate / block)));
    var last: usize = 0;
    for (4..nb) |b| {
        var avg: f32 = 0;
        for (b - 4..b) |k| avg += le[k];
        avg /= 4;
        if (le[b] - avg < 6 or le[b] < -60) continue;
        if (b + 1 < nb and le[b + 1] > le[b] + 3) continue; // still rising: take the next block
        if (out.items.len > 1 and b - last < min_gap) continue;
        // refine: first sample in [b-1, b] whose |difference| reaches 30 % of the block's max
        const a0 = (b - 1) * block;
        const a1 = (b + 1) * block;
        var mx: f32 = 0;
        for (a0 + 1..a1) |i| mx = @max(mx, @abs(0.5 * (l[i] + r[i] - l[i - 1] - r[i - 1])));
        var at: usize = b * block;
        for (a0 + 1..a1) |i| if (@abs(0.5 * (l[i] + r[i] - l[i - 1] - r[i - 1])) >= 0.3 * mx) {
            at = i - 1;
            break;
        };
        if (rise_db) |rd| {
            const w_pre: usize = @intFromFloat(0.03 * rate);
            const w_post: usize = @intFromFloat(0.01 * rate);
            const post_end = @min(l.len, at + w_post);
            if (post_end > at) {
                const rise = levelDb(l, r, at, post_end) - levelDb(l, r, at -| w_pre, @max(at, 1));
                if (rise < rd) continue;
            }
        }
        // a short pre-roll so the segment owns the very first sample of the attack
        const pre: usize = @intFromFloat(@round(pre_s * rate));
        var at_pre: f64 = @floatFromInt(at -| pre);
        if (rise_db != null) {
            // Live: an attack out of digital silence starts its slice at the last silent sample
            // (round 3: clicks land exactly on their warped time); otherwise 1 ms before it
            var j = at;
            while (j > 0 and at - j < pre and @abs(0.5 * (l[j] + r[j])) > 1e-7) j -= 1;
            if (@abs(0.5 * (l[j] + r[j])) <= 1e-7) at_pre = @floatFromInt(j);
        }
        if (at_pre <= out.items[out.items.len - 1]) continue;
        try out.append(gpa, at_pre);
        last = b;
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- phase vocoder voice

/// atan2 with |error| < 1e-5 rad (odd minimax polynomial on [0, 1] + octant folding).
inline fn fastAtan2(y: f32, x: f32) f32 {
    const ax = @abs(x);
    const ay = @abs(y);
    const mx = @max(ax, ay);
    if (mx == 0) return 0;
    const a = @min(ax, ay) / mx;
    const q = a * a;
    var r = ((((((-0.0040540580 * q + 0.0218612288) * q - 0.0559098861) * q + 0.0964200441) * q - 0.1390853351) * q + 0.1994653599) * q - 0.3332985605) * q * a + a;
    if (ay > ax) r = 0.5 * std.math.pi - r;
    if (x < 0) r = std.math.pi - r;
    return if (y < 0) -r else r;
}

inline fn princarg(x: f32) f32 {
    return x - 2 * std.math.pi * @round(x / (2 * std.math.pi));
}

/// One stereo phase-vocoder voice (~300 KiB at `cap` 4096). Owned by the renderer, reused
/// across clips; all buffers are fixed-size, so `render` never allocates.
pub const Pv = PvOf(max_n);

/// A phase-vocoder voice whose buffers hold FFT sizes up to `cap` (power of two ≤ fft.max_n).
/// R26 uses `PvOf(16384)` for the long-window band of the `hq` mode.
pub fn PvOf(comptime cap: usize) type {
    return struct {
        const Self = @This();
        const cap_bins = cap / 2 + 1;

        /// Identity of the clip + settings this voice is rendering (0 = free).
        key: u64 = 0,
        /// Renderer block stamp of the last use (for voice reuse).
        used: u64 = 0,
        /// Next timeline sample the voice expects; anything else is a seek → reset.
        expect: i64 = std.math.minInt(i64),

        n: usize = 0,
        hs: usize = 0,
        /// Bins [b0, b1) the band keeps (all of them unless `PvParams.trim`).
        b0: usize = 0,
        b1: usize = 0,
        k_next: i64 = 0,
        y_base: i64 = 0,
        have_prev: bool = false,
        prev_c: i64 = 0,
        prev_flux: f32 = 0,
        /// Count of frames reset by the transient detector (diagnostics / tests).
        resets: u32 = 0,
        frames: u64 = 0,

        win: [cap]f32 = undefined,
        pha_prev: [cap_bins]f32 = undefined,
        phs_prev: [cap_bins]f32 = undefined,
        if_prev: [cap_bins]f32 = undefined,
        mag_prev: [cap_bins]f32 = undefined,
        pha: [cap_bins]f32 = undefined,
        phs: [cap_bins]f32 = undefined,
        ifc: [cap_bins]f32 = undefined,
        mag: [cap_bins]f32 = undefined,
        done: [cap_bins]bool = undefined,
        ifc_tmp_c: [cap_bins]f32 = undefined,
        ifc_tmp_s: [cap_bins]f32 = undefined,
        qhead: [1024]u16 = undefined,
        qnext: [2 * cap_bins]u16 = undefined,
        qtop: u16 = 0,
        qcount: u32 = 0,
        xr: [2][cap_bins]f32 = undefined,
        xi: [2][cap_bins]f32 = undefined,
        frame: [cap]f32 = undefined,
        zr: [cap / 2]f32 = undefined,
        zi: [cap / 2]f32 = undefined,
        /// Stretched (pre-pitch) stream, u-domain, y[i] ↔ u = y_base + i.
        y: [2][y_len]f32 = undefined,

        const y_len = 4 * cap;

        /// Zero the voice (control thread; touches every page).
        pub fn init(v: *Self) void {
            @memset(std.mem.asBytes(v), 0);
            v.expect = std.math.minInt(i64);
        }

        fn setup(v: *Self, p: PvParams) void {
            const n: usize = std.math.clamp(p.n, 512, cap);
            if (v.n != n) {
                v.n = n;
                for (0..n) |i| v.win[i] = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n))));
            }
            v.hs = n / @max(@as(usize, p.overlap), 2);
            const nb = n / 2 + 1;
            v.b0 = 0;
            v.b1 = nb;
            if (p.trim and p.band != .full) {
                const margin = 4;
                var lo: usize = nb;
                var hi: usize = 0;
                for (0..nb) |b| if (bandWeight(p, @as(f32, @floatFromInt(b)) / @as(f32, @floatFromInt(nb - 1))) > 0) {
                    lo = @min(lo, b);
                    hi = b + 1;
                };
                if (hi > lo) {
                    v.b0 = if (p.fill) 0 else lo -| margin;
                    v.b1 = @min(hi + margin, nb);
                }
            }
        }

        fn pEff(s: *const Source) f64 {
            return s.pitch * s.rate;
        }

        /// Restart so that timeline sample `t` can be produced: frames from the first one that
        /// overlaps the read window, first frame phase-reset.
        fn reset(v: *Self, s: *const Source, t: i64) void {
            v.setup(s.pv);
            const ur = pEff(s) * @as(f64, @floatFromInt(t - s.origin));
            const n2: f64 = @floatFromInt(v.n / 2);
            const hs: f64 = @floatFromInt(v.hs);
            v.k_next = @as(i64, @intFromFloat(@floor((ur - k_half - 2 - n2) / hs))) + 1;
            v.y_base = v.k_next * @as(i64, @intCast(v.hs)) - @as(i64, @intCast(v.n / 2));
            @memset(&v.y[0], 0);
            if (!s.mono) @memset(&v.y[1], 0);
            v.have_prev = false;
            v.prev_flux = 0;
        }

        /// Render timeline samples [t0, t0 + l.len) of clip `s` (overwrites l/r). `key` identifies
        /// the clip and its settings; a different key or a jump in `t0` resets the voice.
        pub fn render(v: *Self, s: *const Source, key: u64, t0: i64, l: []f32, r: []f32) void {
            if (key != v.key or t0 != v.expect) {
                v.key = key;
                v.reset(s, t0);
            }
            v.expect = t0 + @as(i64, @intCast(l.len));
            const pe = pEff(s);
            const unit = pe == 1;
            const c: f64 = if (pe > 1) 1 else 0.97; // spectrum is already cut below Nyquist/pe
            for (l, r, 0..) |*ol, *or_, i| {
                const t = t0 + @as(i64, @intCast(i));
                const u = pe * @as(f64, @floatFromInt(t - s.origin));
                const need: i64 = @as(i64, @intFromFloat(@floor(u))) + k_half + 2;
                v.produce(s, need);
                if (unit) {
                    const idx: usize = @intCast(@as(i64, @intFromFloat(u)) - v.y_base);
                    ol.* = v.y[0][idx];
                    or_.* = if (s.mono) ol.* else v.y[1][idx];
                } else {
                    const rel = u - @as(f64, @floatFromInt(v.y_base));
                    ol.* = interp(&v.y[0], rel, c);
                    or_.* = if (s.mono) ol.* else interp(&v.y[1], rel, c);
                }
            }
        }

        /// Get ready to render clip `s` from timeline sample `t0`: `render` then finds the frames
        /// its first sample needs, with exactly the output it would have had. At most as many
        /// frames as `credit` allows (1 = one frame of 4096), so the work spreads over many blocks.
        /// True when nothing is left to do.
        pub fn prime(v: *Self, s: *const Source, key: u64, t0: i64, credit: *f64) bool {
            if (key != v.key or t0 != v.expect) {
                v.key = key;
                v.reset(s, t0);
                v.expect = t0;
            }
            const u = pEff(s) * @as(f64, @floatFromInt(t0 - s.origin));
            const need: i64 = @as(i64, @intFromFloat(@floor(u))) + k_half + 2;
            while (v.k_next * @as(i64, @intCast(v.hs)) - @as(i64, @intCast(v.n / 2)) <= need) {
                if (credit.* <= 0) return false;
                v.frameNext(s);
                credit.* -= @as(f64, @floatFromInt(v.n)) / 4096;
            }
            return true;
        }

        /// Synthesize frames until y is final up to u-index `need` (exclusive of later frames).
        fn produce(v: *Self, s: *const Source, need: i64) void {
            const hs: i64 = @intCast(v.hs);
            const n2: i64 = @intCast(v.n / 2);
            while (v.k_next * hs - n2 <= need) v.frameNext(s);
        }

        fn frameNext(v: *Self, s: *const Source) void {
            const hs: i64 = @intCast(v.hs);
            const n2: i64 = @intCast(v.n / 2);
            {
                // keep the frame's span inside y: drop what is behind the read window
                const end = v.k_next * hs + n2;
                if (end - v.y_base > y_len) {
                    const keep_from = v.k_next * hs - n2 - (k_half + 2) - hs;
                    const drop: usize = @intCast(@max(keep_from - v.y_base, 0));
                    for (&v.y) |*ch| {
                        std.mem.copyForwards(f32, ch[0 .. y_len - drop], ch[drop..]);
                        @memset(ch[y_len - drop ..], 0);
                    }
                    v.y_base += @intCast(drop);
                }
                v.synth(s, v.k_next);
                v.k_next += 1;
            }
        }

        fn synth(v: *Self, s: *const Source, k: i64) void {
            const n = v.n;
            const nb = n / 2 + 1;
            const hs: f32 = @floatFromInt(v.hs);
            const pe = pEff(s);
            const u_k: f64 = @floatFromInt(k * @as(i64, @intCast(v.hs)));
            const t_k = @as(f64, @floatFromInt(s.origin)) + u_k / pe;
            var c_f = s.map.at(t_k);
            const c_def0 = c_f;
            var duck_g: f32 = 1;
            if (s.pv.duck) {
                duck_g = duckGain(s, u_k, c_def0, v.n);
                if (duck_g == 0) {
                    // silent frame: skip it; the next audible one starts from the analysis phases
                    v.have_prev = false;
                    return;
                }
            }
            var g_sub: f32 = 1;
            var g_low: f32 = 1;
            if (s.pv.fill) {
                g_sub = duckGain(s, u_k, c_def0, s.hq.sub_n);
                g_low = duckGain(s, u_k, c_def0, s.hq.low_n);
            }
            // Onset anchoring: a frame near an onset analyses the source at natural speed around it,
            // with its phases reset, so every frame holding the attack places it at the same output
            // time and the attack is reproduced as recorded (no smear, no pre-echo). The stretch is
            // taken up by the frames between onsets.
            var anchored = false;
            if (s.pv.transients and s.onsets.len > 0) {
                // anchor every frame whose window holds an onset (in source or output terms); the
                // clip's own first sample counts as one, so a clip always starts crisp
                const zone = 0.5 * @as(f64, @floatFromInt(v.n));
                const c_def = c_f;
                const j = onsetIndex(s.onsets, c_def);
                var best: f64 = std.math.inf(f64);
                const start_src = s.map.at(@floatFromInt(s.origin));
                const cands = [_][2]f64{
                    .{ s.onsets[j], pe * (s.map.inverse(s.onsets[j]) - @as(f64, @floatFromInt(s.origin))) },
                    .{ s.onsets[@min(j + 1, s.onsets.len - 1)], pe * (s.map.inverse(s.onsets[@min(j + 1, s.onsets.len - 1)]) - @as(f64, @floatFromInt(s.origin))) },
                    .{ start_src, 0 },
                };
                for (cands) |cd| {
                    const d = u_k - cd[1];
                    if ((@abs(d) < zone or @abs(c_def - cd[0]) < zone) and @abs(d) < best) {
                        best = @abs(d);
                        c_f = cd[0] + d / s.pitch;
                        anchored = true;
                    }
                }
            }
            const c: i64 = @intFromFloat(@round(c_f));
            const chans: usize = if (s.mono) 1 else 2;
            v.frames += 1;

            // analysis (zero-phase: window centred on c, rotated so the centre is index 0)
            for (0..chans) |ch| {
                const x = s.chan(ch);
                const len: i64 = @intCast(x.len);
                for (0..n) |i| {
                    const idx = c - @as(i64, @intCast(n / 2)) + @as(i64, @intCast(i));
                    const val: f32 = if (idx >= 0 and idx < len) x[@intCast(idx)] else 0;
                    v.frame[(i + n / 2) % n] = val * v.win[i];
                }
                fft.forward(v.frame[0..n], &v.xr[ch], &v.xi[ch], &v.zr, &v.zi);
            }
            // mid channel magnitude / phase
            var mx: f32 = 0;
            for (0..nb) |b| {
                const re = if (chans == 2) 0.5 * (v.xr[0][b] + v.xr[1][b]) else v.xr[0][b];
                const im = if (chans == 2) 0.5 * (v.xi[0][b] + v.xi[1][b]) else v.xi[0][b];
                v.mag[b] = @sqrt(re * re + im * im);
                v.pha[b] = fastAtan2(im, re);
                mx = @max(mx, v.mag[b]);
            }
            const tol = mx * 1e-5;
            const nf: f32 = @floatFromInt(n);
            const ha: f32 = @floatFromInt(c - v.prev_c);

            // instantaneous frequency (rad per source frame) from the analysis phase advance
            if (v.have_prev and ha > 0) {
                for (0..nb) |b| {
                    const w = 2 * std.math.pi * @as(f32, @floatFromInt(b)) / nf;
                    v.ifc[b] = w + princarg(v.pha[b] - v.pha_prev[b] - w * ha) / ha;
                }
            } else if (v.have_prev) {
                @memcpy(v.ifc[0..nb], v.if_prev[0..nb]); // source did not advance: keep the last estimate
            } else {
                for (0..nb) |b| v.ifc[b] = 2 * std.math.pi * @as(f32, @floatFromInt(b)) / nf;
            }

            // transient detection: fraction of active bins rising by > 3 dB, as a rising peak
            var phase_reset = !v.have_prev or anchored;
            if (v.have_prev and s.pv.transients and s.onsets.len == 0) {
                var rise: u32 = 0;
                var act: u32 = 0;
                for (0..nb) |b| {
                    if (v.mag[b] < tol * 100) continue;
                    act += 1;
                    if (v.mag[b] > 1.4125 * v.mag_prev[b]) rise += 1;
                }
                const flux: f32 = if (act > 0) @as(f32, @floatFromInt(rise)) / @as(f32, @floatFromInt(act)) else 0;
                if (flux > 0.35 and flux > v.prev_flux * 1.2) {
                    phase_reset = true;
                    v.resets += 1;
                }
                v.prev_flux = flux;
            }

            if (phase_reset) {
                @memcpy(v.phs[0..nb], v.pha[0..nb]);
            } else {
                v.integrate(v.b0, v.b1, hs, tol);
            }

            // apply the phase rotation to every channel, cut above Nyquist / pe, back to time domain
            const cut: usize = if (pe > 1) @intFromFloat(@floor(0.97 * @as(f64, @floatFromInt(nb - 1)) / pe)) else nb;
            const scale: f32 = hs / (0.375 * nf); // Hann² overlap-add gain
            const base = k * @as(i64, @intCast(v.hs)) - @as(i64, @intCast(n / 2)) - v.y_base;
            // rotation phasor per bin, shared by the channels (mid-channel phase → stereo coherent)
            for (0..@min(cut, nb)) |b| {
                const rot = v.phs[b] - v.pha[b];
                const fb = @as(f32, @floatFromInt(b)) / @as(f32, @floatFromInt(nb - 1));
                var g: f32 = if (b < v.b0 or b >= v.b1) 0 else duck_g * bandWeight(s.pv, fb);
                if (s.pv.fill and (g_sub < 1 or g_low < 1)) {
                    const ws = lowWeight(fb, s.hq.sub_split, s.pv.split_oct);
                    const wl = lowWeight(fb, s.hq.low_split, s.pv.split_oct) - ws;
                    g += (1 - g_sub) * ws + (1 - g_low) * wl;
                }
                v.ifc_tmp_c[b] = g * @cos(rot);
                v.ifc_tmp_s[b] = g * @sin(rot);
            }
            for (0..chans) |ch| {
                for (0..nb) |b| {
                    if (b >= cut) {
                        v.xr[ch][b] = 0;
                        v.xi[ch][b] = 0;
                        continue;
                    }
                    const cr = v.ifc_tmp_c[b];
                    const sr = v.ifc_tmp_s[b];
                    const re = v.xr[ch][b];
                    const im = v.xi[ch][b];
                    v.xr[ch][b] = re * cr - im * sr;
                    v.xi[ch][b] = re * sr + im * cr;
                }
                fft.inverse(v.xr[ch][0..nb], v.xi[ch][0..nb], v.frame[0..n], &v.zr, &v.zi);
                const dst = &v.y[ch];
                for (0..n) |i| {
                    const yi = base + @as(i64, @intCast(i));
                    if (yi < 0 or yi >= y_len) continue;
                    dst[@intCast(yi)] += v.frame[(i + n / 2) % n] * v.win[i] * scale;
                }
            }

            @memcpy(v.pha_prev[0..nb], v.pha[0..nb]);
            @memcpy(v.phs_prev[0..nb], v.phs[0..nb]);
            @memcpy(v.if_prev[0..nb], v.ifc[0..nb]);
            @memcpy(v.mag_prev[0..nb], v.mag[0..nb]);
            v.prev_c = c;
            v.have_prev = true;
        }

        // ---- phase-gradient heap integration
        //
        // The "heap" is a bucket queue on the float bits of the magnitude (1024 buckets ≈ 1.5 dB
        // apart, LIFO inside a bucket): the processing order differs from an exact max-heap only
        // between bins within ~1.5 dB of each other, and every operation is O(1).

        const nil: u16 = 0xffff;

        inline fn bucketOf(m: f32) u16 {
            return @intCast(@as(u32, @bitCast(m)) >> 21);
        }

        fn qpush(v: *Self, item: u16, m: f32) void {
            const k = bucketOf(m);
            v.qnext[item] = v.qhead[k];
            v.qhead[k] = item;
            if (k > v.qtop) v.qtop = k;
            v.qcount += 1;
        }

        fn qpop(v: *Self) u16 {
            while (v.qhead[v.qtop] == nil) v.qtop -= 1;
            const it = v.qhead[v.qtop];
            v.qhead[v.qtop] = v.qnext[it];
            v.qcount -= 1;
            return it;
        }

        fn integrate(v: *Self, b0: usize, nb: usize, hs: f32, tol: f32) void {
            @memset(&v.qhead, nil);
            v.qtop = 0;
            v.qcount = 0;
            var left: usize = 0;
            for (b0..nb) |b| {
                if (v.mag[b] < tol) {
                    v.done[b] = true;
                    v.phs[b] = v.pha[b];
                } else {
                    v.done[b] = false;
                    left += 1;
                }
            }
            for (b0..nb) |b| if (v.mag_prev[b] >= tol) v.qpush(@intCast(b + cap_bins), v.mag_prev[b]);
            while (left > 0) {
                if (v.qcount == 0) {
                    // new island: strongest unassigned bin, integrated in time
                    var best: usize = 0;
                    var bm: f32 = -1;
                    for (b0..nb) |b| if (!v.done[b] and v.mag[b] > bm) {
                        bm = v.mag[b];
                        best = b;
                    };
                    v.phs[best] = v.phs_prev[best] + hs * 0.5 * (v.if_prev[best] + v.ifc[best]);
                    v.done[best] = true;
                    left -= 1;
                    v.qpush(@intCast(best), v.mag[best]);
                    continue;
                }
                const it = v.qpop();
                if (it >= cap_bins) {
                    const b: usize = it - cap_bins;
                    if (v.done[b]) continue;
                    v.phs[b] = v.phs_prev[b] + hs * 0.5 * (v.if_prev[b] + v.ifc[b]);
                    v.done[b] = true;
                    left -= 1;
                    v.qpush(@intCast(b), v.mag[b]);
                } else {
                    const b: usize = it;
                    if (b > b0 and !v.done[b - 1]) {
                        v.phs[b - 1] = v.phs[b] + princarg(v.pha[b - 1] - v.pha[b]);
                        v.done[b - 1] = true;
                        left -= 1;
                        v.qpush(@intCast(b - 1), v.mag[b - 1]);
                    }
                    if (b + 1 < nb and !v.done[b + 1]) {
                        v.phs[b + 1] = v.phs[b] + princarg(v.pha[b + 1] - v.pha[b]);
                        v.done[b + 1] = true;
                        left -= 1;
                        v.qpush(@intCast(b + 1), v.mag[b + 1]);
                    }
                }
            }
            // keep phases bounded so f32 precision holds over long clips
            for (v.phs[b0..nb]) |*p| p.* = princarg(p.*);
        }
    };
}

// ---------------------------------------------------------------- R26: hq mode

/// Harmonic/percussive split of a clip's media (control thread, once per buffer like the onset
/// cache). Median filtering of the STFT magnitude along time (harmonic) and frequency
/// (percussive), soft Wiener masks (Fitzgerald 2010; Driedger, Müller & Ewert 2014). `harm` is
/// the masked resynthesis, `perc` = input − `harm`, so the two always sum back to the input.
pub const Hpss = struct {
    harm: [2][]f32,
    perc: [2][]f32,
    mono: bool,

    pub fn deinit(h: *Hpss, gpa: std.mem.Allocator) void {
        const chans: usize = if (h.mono) 1 else 2;
        for (0..chans) |c| {
            gpa.free(h.harm[c]);
            gpa.free(h.perc[c]);
        }
    }

    pub fn source(h: *const Hpss, s: *Source) void {
        s.harm = .{ h.harm[0], h.harm[if (h.mono) 0 else 1] };
        s.perc = .{ h.perc[0], h.perc[if (h.mono) 0 else 1] };
    }
};

/// `n` = STFT size (hop n/4), `lt`/`lf` = median lengths in frames / bins (odd), `beta` =
/// separation margin: a bin counts as harmonic only where its time-median beats `beta` × its
/// frequency-median (Mh = H² / (H² + (βP)²)); β > 1 keeps noisy transients out of the harmonic part.
pub fn hpss(gpa: std.mem.Allocator, l: []const f32, r: []const f32, mono: bool, n: usize, lt: usize, lf: usize, beta: f32) !Hpss {
    fft.ensure();
    const hop = n / 4;
    const nb = n / 2 + 1;
    const len = l.len;
    const frames = (len + n) / hop + 1;
    const chans: usize = if (mono) 1 else 2;
    var out: Hpss = .{ .harm = undefined, .perc = undefined, .mono = mono };
    // complex spectra per channel, magnitude of the mid
    const re = try gpa.alloc(f32, chans * frames * nb);
    defer gpa.free(re);
    const im = try gpa.alloc(f32, chans * frames * nb);
    defer gpa.free(im);
    const mag = try gpa.alloc(f32, frames * nb);
    defer gpa.free(mag);
    const win = try gpa.alloc(f32, n);
    defer gpa.free(win);
    const buf = try gpa.alloc(f32, n);
    defer gpa.free(buf);
    const zr = try gpa.alloc(f32, n / 2);
    defer gpa.free(zr);
    const zi = try gpa.alloc(f32, n / 2);
    defer gpa.free(zi);
    for (win, 0..) |*w, i| w.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n))));
    const xs = [2][]const f32{ l, r };
    for (0..chans) |c| {
        for (0..frames) |f| {
            const start = @as(i64, @intCast(f * hop)) - @as(i64, @intCast(n));
            for (0..n) |i| {
                const idx = start + @as(i64, @intCast(i));
                buf[i] = if (idx >= 0 and idx < len) xs[c][@intCast(idx)] * win[i] else 0;
            }
            const o = (c * frames + f) * nb;
            fft.forward(buf, re[o..][0..nb], im[o..][0..nb], zr, zi);
        }
    }
    for (0..frames) |f| for (0..nb) |b| {
        var a: f32 = 0;
        for (0..chans) |c| {
            const o = (c * frames + f) * nb + b;
            a += @sqrt(re[o] * re[o] + im[o] * im[o]);
        }
        mag[f * nb + b] = a;
    };
    // masks (in place of `mag` afterwards): Mh = H² / (H² + P²)
    const mask = try gpa.alloc(f32, frames * nb);
    defer gpa.free(mask);
    var tmp: [65]f32 = undefined;
    std.debug.assert(lt <= tmp.len and lf <= tmp.len);
    for (0..frames) |f| for (0..nb) |b| {
        var k: usize = 0;
        const ht = lt / 2;
        var g: i64 = @as(i64, @intCast(f)) - @as(i64, @intCast(ht));
        while (g <= @as(i64, @intCast(f + ht))) : (g += 1) {
            tmp[k] = if (g >= 0 and g < frames) mag[@as(usize, @intCast(g)) * nb + b] else 0;
            k += 1;
        }
        std.mem.sort(f32, tmp[0..k], {}, std.sort.asc(f32));
        const hm = tmp[k / 2];
        k = 0;
        const hf = lf / 2;
        g = @as(i64, @intCast(b)) - @as(i64, @intCast(hf));
        while (g <= @as(i64, @intCast(b + hf))) : (g += 1) {
            tmp[k] = if (g >= 0 and g < nb) mag[f * nb + @as(usize, @intCast(g))] else 0;
            k += 1;
        }
        std.mem.sort(f32, tmp[0..k], {}, std.sort.asc(f32));
        const pm = beta * tmp[k / 2];
        const den = hm * hm + pm * pm;
        mask[f * nb + b] = if (den > 0) hm * hm / den else 0.5;
    };
    // resynthesis of the harmonic part (Hann² overlap-add at hop n/4 sums to 1.5)
    for (0..chans) |c| {
        const h = try gpa.alloc(f32, len);
        @memset(h, 0);
        out.harm[c] = h;
        for (0..frames) |f| {
            const o = (c * frames + f) * nb;
            for (0..nb) |b| {
                re[o + b] *= mask[f * nb + b];
                im[o + b] *= mask[f * nb + b];
            }
            fft.inverse(re[o..][0..nb], im[o..][0..nb], buf, zr, zi);
            const start = @as(i64, @intCast(f * hop)) - @as(i64, @intCast(n));
            for (0..n) |i| {
                const idx = start + @as(i64, @intCast(i));
                if (idx >= 0 and idx < len) h[@intCast(idx)] += buf[i] * win[i] / 1.5;
            }
        }
        const p = try gpa.alloc(f32, len);
        for (p, h, xs[c]) |*q, hv, xv| q.* = xv - hv;
        out.perc[c] = p;
    }
    return out;
}

/// The `hq` voice (R26 + window per band): `sub` (32768), `low` (16384), `lo` (8192) below the
/// `split` crossover and `hi` (Complex Pro) above it, plus `perc` for the `hpss` variant. Every
/// band reads the same input and the crossover masks are complementary, so they sum back to the
/// full band; only partials inside a ±¼-octave transition see two phase estimates. ~4.6 MiB;
/// RT-safe like `Pv`.
pub const Hq = struct {
    sub: PvOf(32768),
    low: PvOf(16384),
    lo: PvOf(8192),
    hi: Pv,
    perc: Pv,
    tl: [chunk]f32 = undefined,
    tr: [chunk]f32 = undefined,

    const chunk = 256;

    pub fn init(h: *Hq) void {
        h.sub.init();
        h.low.init();
        h.lo.init();
        h.hi.init();
        h.perc.init();
    }

    /// Forget the clip being rendered: every band resets on its next render.
    pub fn forget(h: *Hq) void {
        h.sub.key = 0;
        h.low.key = 0;
        h.lo.key = 0;
        h.hi.key = 0;
        h.perc.key = 0;
    }

    fn multi(q: HqParams) bool {
        return q.bands >= 4 and !q.hpss;
    }

    fn part(s: *const Source, which: enum { sub, low, lo, hi, perc }) Source {
        var o = s.*;
        o.algo = .pv;
        const q = s.hq;
        const anchor = q.lo_anchor and !q.hpss and s.lo_onsets.len > 0;
        switch (which) {
            .sub => {
                o.onsets = if (anchor) s.lo_onsets else &.{};
                o.pv = .{ .n = q.sub_n, .overlap = q.sub_overlap, .transients = anchor, .band = .low, .split = q.sub_split, .trim = true, .duck = true };
            },
            .low => {
                o.onsets = if (anchor) s.lo_onsets else &.{};
                o.pv = .{ .n = q.low_n, .overlap = q.low_overlap, .transients = anchor, .band = .low, .split = q.low_split, .split_lo = q.sub_split, .trim = true, .duck = true };
            },
            .lo => {
                if (q.hpss) o.ch = s.harm;
                o.onsets = if (anchor) s.lo_onsets else &.{};
                o.pv = .{ .n = q.long_n, .overlap = q.long_overlap, .transients = anchor, .band = .low, .split = q.split, .split_lo = if (multi(q)) q.low_split else 0, .trim = multi(q), .fill = multi(q) };
            },
            .hi => {
                if (q.hpss) {
                    o.ch = s.harm;
                    o.onsets = &.{};
                }
                o.pv = .{ .n = q.hi_n, .overlap = q.hi_overlap, .transients = !q.hpss, .band = .high, .split = q.split };
            },
            .perc => {
                o.ch = s.perc;
                o.pv = .{ .n = q.perc_n, .overlap = q.perc_overlap, .transients = true };
            },
        }
        return o;
    }

    /// `Pv.prime` for every band in use.
    pub fn prime(h: *Hq, s: *const Source, key: u64, t0: i64, credit: *f64) bool {
        if (!h.lo.prime(&part(s, .lo), key, t0, credit)) return false;
        if (!h.hi.prime(&part(s, .hi), key, t0, credit)) return false;
        if (multi(s.hq)) {
            if (!h.sub.prime(&part(s, .sub), key, t0, credit)) return false;
            if (!h.low.prime(&part(s, .low), key, t0, credit)) return false;
        }
        return !s.hq.hpss or h.perc.prime(&part(s, .perc), key, t0, credit);
    }
    /// The timeline sample it can go on from without starting over.
    pub fn expects(h: *const Hq) i64 {
        return h.lo.expect;
    }

    /// Render timeline samples [t0, t0 + l.len) of clip `s` (needs `s.harm`/`s.perc`).
    pub fn render(h: *Hq, s: *const Source, key: u64, t0: i64, l: []f32, r: []f32) void {
        const ssub = part(s, .sub);
        const slow = part(s, .low);
        const slo = part(s, .lo);
        const shi = part(s, .hi);
        const spc = part(s, .perc);
        const mb = multi(s.hq);
        var o: usize = 0;
        while (o < l.len) {
            const m = @min(chunk, l.len - o);
            const t = t0 + @as(i64, @intCast(o));
            const ol = l[o..][0..m];
            const or_ = r[o..][0..m];
            h.lo.render(&slo, key, t, ol, or_);
            h.hi.render(&shi, key, t, h.tl[0..m], h.tr[0..m]);
            for (ol, or_, h.tl[0..m], h.tr[0..m]) |*a, *b, x, y| {
                a.* += x;
                b.* += y;
            }
            if (mb) {
                h.sub.render(&ssub, key, t, h.tl[0..m], h.tr[0..m]);
                for (ol, or_, h.tl[0..m], h.tr[0..m]) |*a, *b, x, y| {
                    a.* += x;
                    b.* += y;
                }
                h.low.render(&slow, key, t, h.tl[0..m], h.tr[0..m]);
                for (ol, or_, h.tl[0..m], h.tr[0..m]) |*a, *b, x, y| {
                    a.* += x;
                    b.* += y;
                }
            }
            if (s.hq.hpss) {
                h.perc.render(&spc, key, t, h.tl[0..m], h.tr[0..m]);
                for (ol, or_, h.tl[0..m], h.tr[0..m]) |*a, *b, x, y| {
                    a.* += x;
                    b.* += y;
                }
            }
            o += m;
        }
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const verbose = false;

fn sine(gpa: std.mem.Allocator, len: usize, hz: f64, sr: f64) ![]f32 {
    const x = try gpa.alloc(f32, len);
    for (x, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr));
    return x;
}

/// Frequency by counting positive zero crossings with linear interpolation.
fn zcFreq(x: []const f32, sr: f64) f64 {
    var first: ?f64 = null;
    var last: f64 = 0;
    var count: usize = 0;
    for (1..x.len) |i| {
        if (x[i - 1] < 0 and x[i] >= 0) {
            const f = @as(f64, @floatFromInt(i - 1)) + x[i - 1] / (x[i - 1] - x[i]);
            if (first == null) first = f else count += 1;
            last = f;
        }
    }
    if (count == 0) return 0;
    return sr * @as(f64, @floatFromInt(count)) / (last - first.?);
}

fn renderAll(gpa: std.mem.Allocator, v: *Pv, s: *const Source, len: usize, block: usize) ![2][]f32 {
    const l = try gpa.alloc(f32, len);
    const r = try gpa.alloc(f32, len);
    var o: usize = 0;
    while (o < len) {
        const m = @min(block, len - o);
        v.render(s, 1, s.origin + @as(i64, @intCast(o)), l[o..][0..m], r[o..][0..m]);
        o += m;
    }
    return .{ l, r };
}

fn testVoice(gpa: std.mem.Allocator) !*Pv {
    const v = try gpa.create(Pv);
    v.init();
    return v;
}

test "fastAtan2 accuracy" {
    var max_err: f32 = 0;
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        const a = @as(f32, @floatFromInt(i)) * 0.000628 - 3.14;
        const y = @sin(a) * 1.7;
        const x = @cos(a) * 1.7;
        max_err = @max(max_err, @abs(princarg(fastAtan2(y, x) - std.math.atan2(y, x))));
    }
    try testing.expect(max_err < 2e-5);
}

test "map: lookup, extrapolation, inverse" {
    const m: Map = .{ .t = &.{ 0, 100, 300 }, .s = &.{ 0, 50, 250 } };
    try testing.expectEqual(@as(f64, 25), m.at(50));
    try testing.expectEqual(@as(f64, 150), m.at(200));
    try testing.expectEqual(@as(f64, 350), m.at(400));
    try testing.expectEqual(@as(f64, -10), m.at(-20));
    try testing.expectEqual(@as(f64, 200), m.inverse(150));
    try testing.expectEqual(@as(f64, 50), m.inverse(25));
}

test "pv: a stretched sine keeps its frequency (0.5x, 2x, 4x)" {
    ensure();
    const gpa = testing.allocator;
    const sr = 48_000.0;
    const x = try sine(gpa, 96_000, 440, sr);
    defer gpa.free(x);
    const v = try testVoice(gpa);
    defer gpa.destroy(v);
    for ([_]f64{ 0.5, 2, 4, 0.25 }) |ratio| {
        const out_len: usize = @intFromFloat(48_000 * ratio);
        const s: Source = .{ .ch = .{ x, x }, .mono = true, .map = .{ .t = &.{ 0, 48_000 * ratio }, .s = &.{ 0, 48_000 } }, .origin = 0 };
        v.key = 0;
        const o = try renderAll(gpa, v, &s, out_len, 512);
        defer gpa.free(o[0]);
        defer gpa.free(o[1]);
        const mid = o[0][out_len / 4 .. out_len * 3 / 4];
        const f = zcFreq(mid, sr);
        try testing.expectApproxEqRel(@as(f64, 440), f, 0.002);
        // steady amplitude (no phasiness dips): rms ≈ 0.5/√2 within 1 dB
        var acc: f64 = 0;
        for (mid) |q| acc += q * q;
        const rms = @sqrt(acc / @as(f64, @floatFromInt(mid.len)));
        try testing.expect(@abs(20 * std.math.log10(rms / (0.5 / std.math.sqrt2))) < 1.0);
    }
}

test "pv: pitch shift is independent of tempo" {
    ensure();
    const gpa = testing.allocator;
    const x = try sine(gpa, 96_000, 440, 48_000);
    defer gpa.free(x);
    const v = try testVoice(gpa);
    defer gpa.destroy(v);
    // +12 semitones at 1:1 time, then +7 semitones at 1.5x time, then −5 at 44.1k media rate
    const cases = [_]struct { st: f64, ratio: f64, rate: f64 }{ .{ .st = 12, .ratio = 1, .rate = 1 }, .{ .st = 7, .ratio = 1.5, .rate = 1 }, .{ .st = -5, .ratio = 1, .rate = 44_100.0 / 48_000.0 } };
    for (cases) |cs| {
        const p = std.math.pow(f64, 2, cs.st / 12);
        const len: usize = @intFromFloat(40_000 * cs.ratio);
        // source frames per timeline sample = rate / ratio
        const s: Source = .{ .ch = .{ x, x }, .mono = true, .map = .{ .t = &.{ 0, 40_000 * cs.ratio }, .s = &.{ 0, 40_000 * cs.rate } }, .origin = 0, .pitch = p, .rate = cs.rate };
        v.key = 0;
        const o = try renderAll(gpa, v, &s, len, 333);
        defer gpa.free(o[0]);
        defer gpa.free(o[1]);
        // the source sine at media rate `rate` × 48k plays at 440 × (48k·rate)/(48k·rate)… the
        // source was generated at 48k, so at media rate r it sounds at 440·r Hz; shift by p.
        const want = 440.0 * cs.rate * p;
        try testing.expectApproxEqRel(want, zcFreq(o[0][len / 4 .. len * 3 / 4], 48_000), 0.003);
    }
}

test "pv: offline == realtime (block size independent, bit exact)" {
    ensure();
    const gpa = testing.allocator;
    const x = try gpa.alloc(f32, 60_000);
    defer gpa.free(x);
    var prng = std.Random.DefaultPrng.init(3);
    for (x, 0..) |*q, i| q.* = 0.3 * @sin(@as(f32, @floatFromInt(i)) * 0.05) + 0.1 * (prng.random().float(f32) - 0.5);
    const v = try testVoice(gpa);
    defer gpa.destroy(v);
    const s: Source = .{ .ch = .{ x, x }, .mono = false, .map = .{ .t = &.{ 1000, 30_000, 80_000 }, .s = &.{ 0, 20_000, 60_000 } }, .origin = 1000, .pitch = 1.1, .rate = 0.95 };
    v.key = 0;
    const a = try renderAll(gpa, v, &s, 70_000, 4096);
    defer gpa.free(a[0]);
    defer gpa.free(a[1]);
    v.key = 0;
    const b = try renderAll(gpa, v, &s, 70_000, 37);
    defer gpa.free(b[0]);
    defer gpa.free(b[1]);
    try testing.expectEqualSlices(f32, a[0], b[0]);
    try testing.expectEqualSlices(f32, a[1], b[1]);
}

/// Clicks (short decaying noise bursts) every `period` frames.
fn clicks(gpa: std.mem.Allocator, len: usize, period: usize) ![]f32 {
    const x = try gpa.alloc(f32, len);
    @memset(x, 0);
    var prng = std.Random.DefaultPrng.init(11);
    var p: usize = period / 2;
    while (p + 480 < len) : (p += period) {
        for (0..480) |i| x[p + i] = (prng.random().float(f32) * 2 - 1) * @exp(-@as(f32, @floatFromInt(i)) / 60);
    }
    return x;
}

/// Envelope stats around an expected click at `at`: 10→90 % rise time of the 32-sample peak
/// envelope and the energy in [at − 40 ms, at − 4 ms] relative to the click (pre-echo).
fn clickStats(y: []const f32, at: usize) struct { rise: f64, pre_db: f64 } {
    var pk: f32 = 0;
    for (y[at - 2000 .. at + 2000]) |q| pk = @max(pk, @abs(q));
    var t10: usize = 0;
    var t90: usize = 0;
    var i = at - 2000;
    while (i < at + 2000) : (i += 1) {
        if (t10 == 0 and @abs(y[i]) >= 0.1 * pk) t10 = i;
        if (t10 != 0 and @abs(y[i]) >= 0.9 * pk) {
            t90 = i;
            break;
        }
    }
    var pre: f64 = 0;
    var post: f64 = 0;
    for (y[at - 1920 .. at - 192]) |q| pre += q * q;
    for (y[at .. at + 1728]) |q| post += q * q;
    return .{ .rise = @floatFromInt(t90 - t10), .pre_db = 10 * std.math.log10(pre / post + 1e-20) };
}

test "pv: transients stay sharp and land where the map puts them" {
    ensure();
    const gpa = testing.allocator;
    const period = 24_000;
    const x = try clicks(gpa, 6 * period, period);
    defer gpa.free(x);
    const v = try testVoice(gpa);
    defer gpa.destroy(v);
    const ratio = 1.5;
    const len: usize = @intFromFloat(@as(f64, @floatFromInt(x.len)) * ratio);
    const on = try detectOnsets(gpa, x, x, 48_000);
    defer gpa.free(on);
    for ([_]bool{ true, false }) |anchor| {
        const s: Source = .{ .ch = .{ x, x }, .mono = true, .onsets = if (anchor) on else &.{}, .map = .{ .t = &.{ 0, @as(f64, @floatFromInt(x.len)) * ratio }, .s = &.{ 0, @floatFromInt(x.len) } }, .origin = 0 };
        v.key = 0;
        v.resets = 0;
        const o = try renderAll(gpa, v, &s, len, 512);
        defer gpa.free(o[0]);
        defer gpa.free(o[1]);
        for (1..5) |k| {
            const src_at = period / 2 + k * period;
            // the attack plays at natural speed from where its onset maps
            const at: usize = @intFromFloat(@round(on[k + 1] * ratio + (@as(f64, @floatFromInt(src_at)) - on[k + 1])));
            const st = clickStats(o[0], at);
            if (verbose) std.debug.print("anchor {} click {d}: rise {d} pre {d:.1} dB resets {d}\n", .{ anchor, k, st.rise, st.pre_db, v.resets });
            if (!anchor) continue;
            // bounds (R13): rise ≤ 3 ms, pre-echo ≤ −40 dB
            try testing.expect(st.rise <= 144);
            try testing.expect(st.pre_db < -40);
        }
    }
}

test "beats: attacks are untouched and follow the map" {
    ensure();
    const gpa = testing.allocator;
    const period = 24_000;
    const x = try clicks(gpa, 6 * period, period);
    defer gpa.free(x);
    const on = try detectOnsets(gpa, x, x, 48_000);
    defer gpa.free(on);
    try testing.expectEqual(@as(usize, 7), on.len);
    for (on[1..], 0..) |o, i| try testing.expectApproxEqAbs(@as(f64, @floatFromInt(period / 2 + i * period)) - 24, o, 8);
    for ([_]f64{ 1.5, 0.7 }) |ratio| {
        const len: usize = @intFromFloat(@as(f64, @floatFromInt(x.len)) * ratio);
        const s: Source = .{ .ch = .{ x, x }, .mono = true, .algo = .beats, .onsets = on, .map = .{ .t = &.{ 0, @as(f64, @floatFromInt(x.len)) * ratio }, .s = &.{ 0, @floatFromInt(x.len) } }, .origin = 0 };
        const l = try gpa.alloc(f32, len);
        defer gpa.free(l);
        const r = try gpa.alloc(f32, len);
        defer gpa.free(r);
        renderStateless(&s, 0, l, r);
        for (1..5) |k| {
            const src_at = period / 2 + k * period;
            const at: usize = @intFromFloat(@round(on[k + 1] * ratio + (@as(f64, @floatFromInt(src_at)) - on[k + 1])));
            // the burst is copied sample for sample, its segment starting where its onset maps
            const frac = (@as(f64, @floatFromInt(at)) - on[k + 1] * ratio) - (@as(f64, @floatFromInt(src_at)) - on[k + 1]);
            for (0..400) |i| try testing.expectApproxEqAbs(interp(x, @as(f64, @floatFromInt(src_at + i)) + frac, 1), l[at + i], 1e-4);
            try testing.expect(clickStats(l, at).pre_db < -60);
        }
    }
}

test "repitch: speed and pitch follow the map" {
    ensure();
    const gpa = testing.allocator;
    const x = try sine(gpa, 96_000, 440, 48_000);
    defer gpa.free(x);
    const s: Source = .{ .ch = .{ x, x }, .mono = true, .algo = .repitch, .map = .{ .t = &.{ 0, 48_000 }, .s = &.{ 0, 72_000 } }, .origin = 0 };
    const l = try gpa.alloc(f32, 40_000);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, 40_000);
    defer gpa.free(r);
    renderStateless(&s, 0, l, r);
    try testing.expectApproxEqRel(@as(f64, 660), zcFreq(l[1000..39_000], 48_000), 0.001);
}

test "bench: CPU per voice (opt-in, TDAW_BENCH=1)" {
    if (std.c.getenv("TDAW_BENCH") == null) return error.SkipZigTest;
    ensure();
    const gpa = testing.allocator;
    const len = 44_100 * 20;
    const xl = try gpa.alloc(f32, len);
    defer gpa.free(xl);
    const xr = try gpa.alloc(f32, len);
    defer gpa.free(xr);
    var prng = std.Random.DefaultPrng.init(5);
    for (xl, xr, 0..) |*a, *b, i| {
        const t: f32 = @floatFromInt(i);
        a.* = 0.3 * @sin(t * 0.031) + 0.05 * (prng.random().float(f32) - 0.5);
        b.* = 0.3 * @sin(t * 0.029) + 0.05 * (prng.random().float(f32) - 0.5);
    }
    const on = try detectOnsets(gpa, xl, xr, 44_100);
    defer gpa.free(on);
    const v = try testVoice(gpa);
    defer gpa.destroy(v);
    const out_len = 48_000 * 10;
    const l = try gpa.alloc(f32, 512);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, 512);
    defer gpa.free(r);
    const Case = struct { name: []const u8, algo: Algo, pv: PvParams, pitch: f64 };
    const cases = [_]Case{
        .{ .name = "complex 4096/4 (44.1k media, 0.9x tempo)", .algo = .pv, .pv = .{}, .pitch = 1 },
        .{ .name = "complex +3 st", .algo = .pv, .pv = .{}, .pitch = std.math.pow(f64, 2, 3.0 / 12.0) },
        .{ .name = "complex pro 4096/8", .algo = .pv, .pv = .{ .overlap = 8 }, .pitch = 1 },
        .{ .name = "tones 2048/4", .algo = .pv, .pv = .{ .n = 2048, .transients = false }, .pitch = 1 },
        .{ .name = "complex, 48k media (no resampling)", .algo = .pv, .pv = .{}, .pitch = 0 },
        .{ .name = "beats", .algo = .beats, .pv = .{}, .pitch = 1 },
        .{ .name = "repitch", .algo = .repitch, .pv = .{}, .pitch = 1 },
    };
    for (cases) |cs| {
        const s: Source = .{ .ch = .{ xl, xr }, .mono = false, .algo = cs.algo, .pv = cs.pv, .pitch = if (cs.pitch == 0) 1 else cs.pitch, .rate = if (cs.pitch == 0) 1 else 44_100.0 / 48_000.0, .onsets = on, .map = .{ .t = &.{ 0, 480_000 }, .s = &.{ 0, 396_900 } }, .origin = 0 };
        v.key = 0;
        const t_start = core.rt.clockNs(8);
        var t: i64 = 0;
        while (t < out_len) : (t += 512) {
            if (cs.algo == .pv) v.render(&s, 1, t, l, r) else renderStateless(&s, t, l, r);
        }
        const ns: f64 = @floatFromInt(core.rt.clockNs(8) - t_start);
        std.debug.print("  {s}: {d:.2} % of one core per stereo voice (10 s in {d:.1} ms)\n", .{ cs.name, ns / 1e9 / 10 * 100, ns / 1e6 });
    }
}

test "bench: pieces (opt-in)" {
    if (std.c.getenv("TDAW_BENCH") == null) return error.SkipZigTest;
    ensure();
    const gpa = testing.allocator;
    const v = try testVoice(gpa);
    defer gpa.destroy(v);
    v.setup(.{});
    for (0..4096) |i| v.frame[i] = @sin(@as(f32, @floatFromInt(i)));
    var t0 = core.rt.clockNs(8);
    for (0..1000) |_| fft.forward(v.frame[0..4096], &v.xr[0], &v.xi[0], &v.zr, &v.zi);
    std.debug.print("  fft fwd 4096: {d:.1} us\n", .{@as(f64, @floatFromInt(core.rt.clockNs(8) - t0)) / 1000 / 1000});
    var prng = std.Random.DefaultPrng.init(1);
    for (0..2049) |b| {
        v.mag[b] = prng.random().float(f32);
        v.mag_prev[b] = prng.random().float(f32);
        v.pha[b] = prng.random().float(f32);
        v.ifc[b] = 0.1;
        v.if_prev[b] = 0.1;
        v.phs_prev[b] = 0;
    }
    t0 = core.rt.clockNs(8);
    for (0..1000) |_| v.integrate(0, 2049, 1024, 1e-6);
    std.debug.print("  heap integrate: {d:.1} us\n", .{@as(f64, @floatFromInt(core.rt.clockNs(8) - t0)) / 1000 / 1000});
}

// ---- R26 hq tests

test "pv: low + high bands of a crossover sum to the full band" {
    ensure();
    const gpa = testing.allocator;
    const x = try gpa.alloc(f32, 48_000);
    defer gpa.free(x);
    var prng = std.Random.DefaultPrng.init(7);
    for (x, 0..) |*q, i| q.* = 0.3 * @sin(@as(f32, @floatFromInt(i)) * 0.03) + 0.2 * @sin(@as(f32, @floatFromInt(i)) * 0.31) + 0.05 * (prng.random().float(f32) - 0.5);
    const v = try testVoice(gpa);
    defer gpa.destroy(v);
    var outs: [3][2][]f32 = undefined;
    for ([_]Band{ .full, .low, .high }, 0..) |band, bi| {
        const s: Source = .{ .ch = .{ x, x }, .mono = true, .map = .{ .t = &.{ 0, 60_000 }, .s = &.{ 0, 48_000 } }, .origin = 0, .pv = .{ .transients = false, .band = band, .split = 0.06 } };
        v.key = 0;
        outs[bi] = try renderAll(gpa, v, &s, 60_000, 512);
    }
    defer for (outs) |o| {
        gpa.free(o[0]);
        gpa.free(o[1]);
    };
    var err: f32 = 0;
    var pk: f32 = 0;
    for (outs[0][0], outs[1][0], outs[2][0]) |f, lo, hi| {
        err = @max(err, @abs(f - lo - hi));
        pk = @max(pk, @abs(f));
    }
    try testing.expect(err < 1e-4 * pk);
    // and the low side really is low: the 0.31 rad/sample tone (≈ 0.1 of Nyquist) is gone
    var lo_e: f64 = 0;
    var hi_e: f64 = 0;
    for (outs[1][0][10_000..50_000], outs[2][0][10_000..50_000]) |a, b| {
        lo_e += a * a;
        hi_e += b * b;
    }
    try testing.expect(lo_e > 0.5 * hi_e and lo_e < 2.5 * hi_e); // 0.3² vs 0.2² sines, one on each side
}

test "hpss: parts sum to the input; tones go harmonic, clicks percussive" {
    ensure();
    const gpa = testing.allocator;
    const period = 24_000;
    const c = try clicks(gpa, 4 * period, period);
    defer gpa.free(c);
    const t = try sine(gpa, 4 * period, 330, 48_000);
    defer gpa.free(t);
    const x = try gpa.alloc(f32, c.len);
    defer gpa.free(x);
    for (x, c, t) |*q, a, b| q.* = a + b;
    var h = try hpss(gpa, x, x, true, 2048, 17, 17, 1);
    defer h.deinit(gpa);
    var e_err: f64 = 0;
    var e_th: f64 = 0; // energy of the tone in the harmonic part (correlation with the sine)
    var e_tp: f64 = 0;
    var e_cp: f64 = 0; // click energy in the percussive part
    var e_c: f64 = 0;
    for (x, h.harm[0], h.perc[0], t, c) |xv, hv, pv, tv, cv| {
        e_err += (xv - hv - pv) * (xv - hv - pv);
        e_th += hv * tv;
        e_tp += pv * tv;
        e_cp += pv * cv;
        e_c += cv * cv;
    }
    try testing.expect(e_err < 1e-6);
    try testing.expect(e_th > 20 * @abs(e_tp));
    try testing.expect(e_cp > 0.6 * e_c);
}

test "hq: tones keep their frequency, clicks stay sharp, block size independent" {
    ensure();
    const gpa = testing.allocator;
    const period = 24_000;
    const c = try clicks(gpa, 6 * period, period);
    defer gpa.free(c);
    const t = try sine(gpa, 6 * period, 440, 48_000);
    defer gpa.free(t);
    const x = try gpa.alloc(f32, c.len);
    defer gpa.free(x);
    for (x, c, t) |*q, a, b| q.* = a + 0.5 * b;
    const on = try detectOnsets(gpa, x, x, 48_000);
    defer gpa.free(on);
    const lo_on = try lowOnsets(gpa, x, x, 48_000, on, 0.08, 6);
    defer gpa.free(lo_on);
    // the clicks are broadband noise: their low-band rise is small next to the sine, not anchored
    try testing.expectEqual(@as(usize, 1), lo_on.len);
    const h = try gpa.create(Hq);
    defer gpa.destroy(h);
    h.init();
    const ratio = 1.5;
    const len: usize = @intFromFloat(@as(f64, @floatFromInt(x.len)) * ratio);
    const s: Source = .{ .ch = .{ x, x }, .mono = true, .algo = .hq, .onsets = on, .lo_onsets = lo_on, .map = .{ .t = &.{ 0, @as(f64, @floatFromInt(x.len)) * ratio }, .s = &.{ 0, @floatFromInt(x.len) } }, .origin = 0 };
    var outs: [2][2][]f32 = undefined;
    for ([_]usize{ 512, 77 }, 0..) |block, bi| {
        const l = try gpa.alloc(f32, len);
        const r = try gpa.alloc(f32, len);
        h.forget();
        var o: usize = 0;
        while (o < len) {
            const m = @min(block, len - o);
            h.render(&s, 1, @intCast(o), l[o..][0..m], r[o..][0..m]);
            o += m;
        }
        outs[bi] = .{ l, r };
    }
    defer for (outs) |o| {
        gpa.free(o[0]);
        gpa.free(o[1]);
    };
    try testing.expectEqualSlices(f32, outs[0][0], outs[1][0]);
    for (1..5) |k| {
        const src_at = period / 2 + k * period;
        const at: usize = @intFromFloat(@round(on[k + 1] * ratio + (@as(f64, @floatFromInt(src_at)) - on[k + 1])));
        // the tone is under the click, so pre-echo is measured on the 2-pole highpassed difference
        const d = try gpa.alloc(f32, 6000);
        defer gpa.free(d);
        for (0..6000) |i| {
            const j = at - 3000 + i;
            d[i] = outs[0][0][j] - 2 * outs[0][0][j - 1] + outs[0][0][j - 2];
        }
        const st = clickStats(d, 3000);
        if (verbose) std.debug.print("hq click {d}: rise {d} pre {d:.1} dB\n", .{ k, st.rise, st.pre_db });
        try testing.expect(st.pre_db < -25);
    }
    // the tone between clicks: 440 Hz, steady
    const tone = try gpa.alloc(f32, 12_000);
    defer gpa.free(tone);
    const mid0: usize = @intFromFloat(@as(f64, @floatFromInt(2 * period + period / 2 + 3000)) * ratio);
    @memcpy(tone, outs[0][0][mid0..][0..12_000]);
    try testing.expectApproxEqRel(@as(f64, 440), zcFreq(tone, 48_000), 0.003);
}

test "lowOnsets: kicks are low-band attacks, hats are not" {
    const gpa = testing.allocator;
    const x = try gpa.alloc(f32, 96_000);
    defer gpa.free(x);
    @memset(x, 0);
    var prng = std.Random.DefaultPrng.init(4);
    // a quiet 150 Hz pad, a kick at 24k, a hat at 48k, a kick at 72k
    for (x, 0..) |*q, i| q.* = 0.05 * @sin(2 * std.math.pi * 150 * @as(f32, @floatFromInt(i)) / 48_000);
    for ([_]usize{ 24_000, 72_000 }) |at| for (0..9600) |i| {
        const u = @as(f32, @floatFromInt(i)) / 48_000;
        x[at + i] += 0.8 * @exp(-u / 0.2) * @sin(2 * std.math.pi * (50 * u + 3.5 * (1 - @exp(-u / 0.035))));
    };
    var prev: f32 = 0;
    for (0..2400) |i| {
        const nz = prng.random().float(f32) * 2 - 1;
        x[48_000 + i] += 0.3 * (nz - prev) * @exp(-@as(f32, @floatFromInt(i)) / 1440);
        prev = nz;
    }
    const lo = try lowOnsets(gpa, x, x, 48_000, &.{ 0, 24_000, 48_000, 72_000 }, 0.08, 6);
    defer gpa.free(lo);
    try testing.expectEqualSlices(f64, &.{ 0, 24_000, 72_000 }, lo);
}

// ---- hq window per band tests (docs/tests/complexpro-bands)

/// Render all of `x` stretched `ratio`× through an `Hq` voice with `bands` (2 = R26, 4 = a
/// window per band). Mono; caller frees.
fn hqStretch(gpa: std.mem.Allocator, h: *Hq, x: []const f32, ratio: f64, bands: u8, on: []const f64, lo_on: []const f64) ![]f32 {
    const len: usize = @intFromFloat(@as(f64, @floatFromInt(x.len)) * ratio);
    const s: Source = .{ .ch = .{ x, x }, .mono = true, .algo = .hq, .onsets = on, .lo_onsets = lo_on, .hq = .{ .bands = bands }, .map = .{ .t = &.{ 0, @as(f64, @floatFromInt(x.len)) * ratio }, .s = &.{ 0, @floatFromInt(x.len) } }, .origin = 0 };
    const l = try gpa.alloc(f32, len);
    errdefer gpa.free(l);
    const r = try gpa.alloc(f32, len);
    defer gpa.free(r);
    h.forget();
    var o: usize = 0;
    while (o < len) {
        const m = @min(512, len - o);
        h.render(&s, 1, @intCast(o), l[o..][0..m], r[o..][0..m]);
        o += m;
    }
    return l;
}

/// Amplitude of the sinusoid at `hz` in `x` (Hann-windowed correlation, ≈ peak amplitude).
fn toneAmp(x: []const f32, hz: f64, sr: f64) f64 {
    var re: f64 = 0;
    var im: f64 = 0;
    var ws: f64 = 0;
    const n: f64 = @floatFromInt(x.len);
    for (x, 0..) |v, i| {
        const fi: f64 = @floatFromInt(i);
        const w = 0.5 - 0.5 * @cos(2 * std.math.pi * fi / n);
        const a = 2 * std.math.pi * hz * fi / sr;
        re += w * v * @cos(a);
        im += w * v * @sin(a);
        ws += w;
    }
    return 2 * @sqrt(re * re + im * im) / ws;
}

test "hq bands: two sines 8 Hz apart survive a 1.5x stretch as two partials" {
    ensure();
    const gpa = testing.allocator;
    const n = 4 * 48_000;
    const x = try gpa.alloc(f32, n);
    defer gpa.free(x);
    const fa = 150.0;
    const fb = 158.0;
    for (x, 0..) |*q, i| {
        const t = @as(f64, @floatFromInt(i)) / 48_000;
        q.* = @floatCast(0.3 * @sin(2 * std.math.pi * fa * t) + 0.3 * @sin(2 * std.math.pi * fb * t));
    }
    const h = try gpa.create(Hq);
    defer gpa.destroy(h);
    h.init();
    var err: [2]f64 = undefined; // worst partial level error, dB: R26 two-band, window per band
    for ([_]u8{ 2, 4 }, 0..) |bands, bi| {
        const y = try hqStretch(gpa, h, x, 1.5, bands, &.{0}, &.{0});
        defer gpa.free(y);
        // two windows in the steady middle of the output
        var worst: f64 = 0;
        for ([_]usize{ 2 * 48_000, 3 * 48_000 + 24_000 }) |at| {
            const seg = y[at..][0..48_000];
            for ([_]f64{ fa, fb }) |f| worst = @max(worst, @abs(20 * std.math.log10(toneAmp(seg, f, 48_000) / 0.3)));
        }
        err[bi] = worst;
        if (verbose) std.debug.print("hq bands={d}: worst level error {d:.2} dB\n", .{ bands, worst });
    }
    try testing.expect(err[1] < 1.0); // both partials within 1 dB: two partials, not one beating one
    try testing.expect(err[0] > 3.0); // R26's 8192 window merged them (documents the fix)
}

test "hq bands: transient smear is no worse than the two-band voice" {
    ensure();
    const gpa = testing.allocator;
    const period = 24_000;
    // clicks (not low-band attacks) over a 150 Hz + 440 Hz pad, then kicks (low-band attacks)
    const c = try clicks(gpa, 6 * period, period);
    defer gpa.free(c);
    const x = try gpa.alloc(f32, c.len);
    defer gpa.free(x);
    for (x, c, 0..) |*q, a, i| {
        const t = @as(f32, @floatFromInt(i)) / 48_000;
        q.* = a + 0.2 * @sin(2 * std.math.pi * 150 * t) + 0.2 * @sin(2 * std.math.pi * 440 * t);
    }
    const kick = try gpa.alloc(f32, 6 * period);
    defer gpa.free(kick);
    for (kick, 0..) |*q, i| q.* = 0.003 * @sin(2 * std.math.pi * 150 * @as(f32, @floatFromInt(i)) / 48_000);
    for (0..6) |k| for (0..9600) |i| { // the first 0.25 s after the clip start
        const u = @as(f32, @floatFromInt(i)) / 48_000;
        kick[k * period + period / 2 + i] += 0.8 * @exp(-u / 0.15) * @sin(2 * std.math.pi * (50 * u + 3.5 * (1 - @exp(-u / 0.035))));
    };
    const h = try gpa.create(Hq);
    defer gpa.destroy(h);
    h.init();
    const ratio = 1.5;
    for ([_][]const f32{ x, kick }, 0..) |sig, si| {
        const on = try detectOnsets(gpa, sig, sig, 48_000);
        defer gpa.free(on);
        const lo_on = try lowOnsets(gpa, sig, sig, 48_000, on, (HqParams{}).split, 6);
        defer gpa.free(lo_on);
        var pre: [2][6]f64 = undefined;
        for ([_]u8{ 2, 4 }, 0..) |bands, bi| {
            const y = try hqStretch(gpa, h, sig, ratio, bands, on, lo_on);
            defer gpa.free(y);
            for (0..6) |k| {
                // the hit nearest the synthetic position (onset times shift by detection)
                var j: usize = 0;
                for (on, 0..) |o, oi| if (@abs(o - @as(f64, @floatFromInt(k * period + period / 2))) < @abs(on[j] - @as(f64, @floatFromInt(k * period + period / 2)))) {
                    j = oi;
                };
                const src_at = k * period + period / 2;
                const at: usize = @intFromFloat(@round(on[j] * ratio + (@as(f64, @floatFromInt(src_at)) - on[j])));
                const d = try gpa.alloc(f32, 6000);
                defer gpa.free(d);
                // clicks: 2-pole highpassed difference (the pad is under them); kicks: as is
                for (0..6000) |i| {
                    const q = at - 3000 + i;
                    d[i] = if (si == 0) y[q] - 2 * y[q - 1] + y[q - 2] else y[q];
                }
                pre[bi][k] = clickStats(d, 3000).pre_db;
            }
        }
        for (0..6) |k| {
            if (verbose) std.debug.print("hq smear sig {d} hit {d}: two-band {d:.1} dB, per band {d:.1} dB\n", .{ si, k, pre[0][k], pre[1][k] });
            try testing.expect(pre[1][k] < pre[0][k] + 1.0);
        }
    }
}

test "hq bands: stacked band voices sum to the full band" {
    ensure();
    const q: HqParams = .{};
    var n: usize = 0;
    while (n <= 64) : (n += 1) {
        const f = @as(f32, @floatFromInt(n)) / 64 * 0.2;
        const w = bandWeight(.{ .band = .low, .split = q.sub_split }, f) +
            bandWeight(.{ .band = .low, .split = q.low_split, .split_lo = q.sub_split }, f) +
            bandWeight(.{ .band = .low, .split = q.split, .split_lo = q.low_split }, f) +
            bandWeight(.{ .band = .high, .split = q.split }, f);
        try testing.expectApproxEqAbs(@as(f32, 1), w, 1e-6);
        try testing.expect(bandWeight(.{ .band = .low, .split = q.low_split, .split_lo = q.sub_split }, f) >= 0);
    }
}

test "hq bands CPU (informative)" {
    ensure();
    const gpa = testing.allocator;
    const x = try gpa.alloc(f32, 10 * 48_000);
    defer gpa.free(x);
    var prng = std.Random.DefaultPrng.init(3);
    for (x, 0..) |*q, i| {
        const t = @as(f32, @floatFromInt(i)) / 48_000;
        q.* = 0.2 * @sin(2 * std.math.pi * 150 * t) + 0.1 * @sin(2 * std.math.pi * 1250 * t) + 0.02 * (prng.random().float(f32) - 0.5);
    }
    const h = try gpa.create(Hq);
    defer gpa.destroy(h);
    h.init();
    var pct: [2]f64 = undefined;
    for ([_]u8{ 2, 4 }, 0..) |bands, bi| {
        const t0 = core.rt.clockNs(8);
        const y = try hqStretch(gpa, h, x, 1.25, bands, &.{0}, &.{0});
        const dt = @as(f64, @floatFromInt(core.rt.clockNs(8) - t0)) / 1e9;
        pct[bi] = 100 * dt / (@as(f64, @floatFromInt(y.len)) / 48_000);
        gpa.free(y);
    }
    std.debug.print("[hq cpu] mono, % of one core: two-band {d:.2}, window per band {d:.2} ({d:.2}x); Hq size {d:.2} MiB\n", .{ pct[0], pct[1], pct[1] / pct[0], @as(f64, @floatFromInt(@sizeOf(Hq))) / (1 << 20) });
}
