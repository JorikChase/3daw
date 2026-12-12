//! Beats warp mode (stateless; `stretch.renderStateless` dispatches here).
//!
//! The source is cut into slices at its onsets (Preserve: Transients) or on a note-value grid
//! (Preserve: 1 Bar … 1/32; the graph compiler turns the grid into source frames). Each slice
//! starts at the timeline position its start maps to and plays at the original speed (× pitch),
//! so attacks are copied sample for sample. What happens in between is Live's model, written
//! from its manual (clean-room, docs/tests/beats-quality/report.md):
//!
//!  - Joins (D100 round 6, measured on Live 12.2.7, docs/tests/render-parity §3h): a slice's
//!    onset plays at its warped time; the slice fades in linearly over the 12 ms *before* that,
//!    reading the source just ahead of the onset, while the previous slice fades out under it.
//!    At speed 1 the two read the same frames with complementary gains, so an unstretched clip
//!    comes out as its source.
//!  - Transient Loop Mode, when a slice runs out before the next one starts (slowed down):
//!    the slice plays forward to its upper turn point (~23 ms before its end), then `forward`
//!    jumps back to the lower turn (~15 ms below the slice midpoint) and `back_forth` reverses
//!    between the two, each turn with a 16 ms linear crossfade that starts at the turn (the
//!    outgoing read runs on past it). `off` fades out at the slice end and leaves silence.
//!  - Transient Envelope (0–100): 100 = no fade; below, each slice fades out over that share of
//!    its timeline length (at least `min_env`).
//!
//! The pre-fix renderer stays as `renderLegacy` (gap until the next onset, 4 ms cut) for the
//! usertest's A/B only (`Params.legacy`, graph `beats_legacy`).
const std = @import("std");
const st = @import("stretch.zig");

/// Live's Transient Loop Mode (`.als` TransientLoopMode 0, 1, 2).
pub const Loop = enum(u8) { off, forward, back_forth };

pub const Params = struct {
    loop: Loop = .back_forth,
    /// Transient Envelope, 0–100 (100 = no fade).
    envelope: f32 = 100,
    /// Join into the next slice, engine samples (Live 12.2.7: 12 ms, linear, equal gain): the
    /// next slice fades in over this span *before* its start, reading the source just before its
    /// onset, while the current slice fades out; at the start the next one plays alone.
    join: f64 = 576,
    /// Loop Off: fade-out at the slice end, engine samples (4 ms at 48 kHz).
    fade_out: f64 = 192,
    /// Loop turn crossfade, engine samples (Live: 16 ms, linear). It starts at the turn: the
    /// outgoing read runs on past the turn point and fades out while the new direction fades in.
    turn_xfade: f64 = 768,
    /// Loop region (D100, measured on noise bursts and piano notes in Live): the upper turn
    /// `turn_hi` before the slice end, the lower one `turn_lo` below the slice midpoint (engine
    /// samples at natural speed). Live's exact choice varies by ±0.3 × these per slice.
    turn_hi: f64 = 1100,
    turn_lo: f64 = 700,
    /// Shortest slice decay at Transient Envelope 0, engine samples.
    min_env: f64 = 240,
    /// The pre-fix renderer (usertest A/B only).
    legacy: bool = false,
};

/// Timeline sample where slice `j` starts: its onset's warped time (Live places the detected
/// onset itself there; the detector puts it 1 ms before the attack).
fn startT(s: *const st.Source, j: usize) f64 {
    return s.map.inverse(s.onsets[j]);
}

const inf = std.math.inf(f64);

/// One slice's geometry (source frames / timeline samples).
const Slice = struct {
    s0: f64, // first source frame
    len: f64, // source frames up to the next slice (inf for the last one)
    t0: f64, // timeline sample where it starts
    tl: f64, // timeline samples until the next slice starts (inf for the last one)
    loops: bool, // runs out of source before the next slice starts
    c_lo: f64 = 0, // loop region [c_lo, c_hi] (turn points)
    c_hi: f64 = 0,
    x: f64 = 0, // turn crossfade (source frames)

    fn of(s: *const st.Source, j: usize, speed: f64) Slice {
        const on = s.onsets;
        const m = s.map;
        const p = &s.beats;
        const t0 = startT(s, j);
        // the last slice ends where the source does
        const src_end: f64 = @floatFromInt(s.chan(0).len);
        const last = j + 1 >= on.len;
        if (last and src_end <= on[j] + 1) return .{ .s0 = on[j], .len = inf, .t0 = t0, .tl = inf, .loops = false };
        const end = if (last) src_end else on[j + 1];
        const len = end - on[j];
        const tl = (if (last) m.inverse(end) else startT(s, j + 1)) - t0;
        var sl: Slice = .{ .s0 = on[j], .len = len, .t0 = t0, .tl = tl, .loops = tl * speed > len + 1e-6 };
        // turn points: near the end and a little below the middle; never outside the slice
        const x = p.turn_xfade * speed;
        sl.c_hi = @max(on[j] + 0.5 * len, end - @max(p.turn_hi * speed, x));
        sl.c_lo = @max(on[j] + x, on[j] + 0.5 * len - p.turn_lo * speed);
        if (sl.c_hi - sl.c_lo < 2 * x) { // short slice: the second half, shorter fades
            sl.c_hi = end - 0.125 * len;
            sl.c_lo = on[j] + 0.5 * len;
        }
        sl.x = @min(x, 0.5 * (sl.c_hi - sl.c_lo));
        return sl;
    }
};

inline fn add(s: *const st.Source, pos: f64, c: f64, g: f32, vl: *f32, vr: *f32) void {
    if (g <= 0 or pos < 0) return;
    const l = st.interp(s.chan(0), pos, c);
    vl.* += g * l;
    vr.* += g * (if (s.mono) l else st.interp(s.chan(1), pos, c));
}

/// Transient Envelope gain `u` timeline samples into a slice.
fn envGain(p: *const Params, sl: Slice, u: f64) f32 {
    if (p.envelope >= 100) return 1;
    const natural = if (std.math.isInf(sl.tl)) p.min_env * 800 else sl.tl; // last slice: ~4 s
    const d = @max(p.min_env, natural * @max(0, p.envelope) / 100);
    const x = std.math.clamp(1 - @max(0, u) / d, 0, 1);
    return @floatCast(x * x);
}

/// Adds slice `sl` at `u` timeline samples from its start (negative: the join before it),
/// scaled by `g`.
fn voice(s: *const St, sl: Slice, u: f64, g0: f32, vl: *f32, vr: *f32) void {
    const p = &s.src.beats;
    const g = g0 * envGain(p, sl, u);
    if (g <= 0) return;
    const d = u * s.speed; // source frames from the slice start
    const src = s.src;
    const hi = sl.c_hi - sl.s0; // distance to the first turn
    if (!sl.loops or p.loop == .off or d < hi or sl.x <= 0) {
        var ge: f64 = 1;
        if (sl.loops and p.loop == .off) {
            // Loop Off: play to the end, fade out over the last few ms, then silence
            const fe = @min(p.fade_out * s.speed, 0.5 * sl.len);
            ge = std.math.clamp((sl.len - d) / fe, 0, 1);
        }
        add(src, sl.s0 + d, s.cut, g * @as(f32, @floatCast(ge)), vl, vr);
        return;
    }
    const big_r = sl.c_hi - sl.c_lo;
    const D = d - hi; // distance since the first turn
    const x = sl.x;
    switch (p.loop) {
        .off => unreachable,
        .forward => {
            // jump back from c_hi to c_lo; the outgoing read runs on past c_hi for `x`
            const delta = @mod(D, big_r);
            const k = @floor(D / big_r);
            _ = k;
            if (delta < x) {
                const w: f32 = @floatCast(delta / x);
                add(src, sl.c_hi + delta, s.cut, g * (1 - w), vl, vr);
                add(src, sl.c_lo + delta, s.cut, g * w, vl, vr);
            } else add(src, sl.c_lo + delta, s.cut, g, vl, vr);
        },
        .back_forth => {
            // ping-pong between c_hi and c_lo, mirrored at each turn; the read that was going
            // on runs past the turn for `x` and fades out
            const k = @floor(D / big_r);
            const delta = D - k * big_r;
            const down = @mod(k, 2) == 0; // turned at c_hi
            const main = if (down) sl.c_hi - delta else sl.c_lo + delta;
            if (delta < x) {
                const straight = if (down) sl.c_hi + delta else sl.c_lo - delta;
                const w: f32 = @floatCast(delta / x);
                add(src, straight, s.cut, g * (1 - w), vl, vr);
                add(src, main, s.cut, g * w, vl, vr);
            } else add(src, main, s.cut, g, vl, vr);
        },
    }
}

const St = struct { src: *const st.Source, speed: f64, cut: f64 };

pub fn render(s: *const st.Source, t0: i64, l: []f32, r: []f32) void {
    if (s.beats.legacy) return renderLegacy(s, t0, l, r);
    const m = s.map;
    const on = s.onsets;
    std.debug.assert(on.len >= 1);
    const speed = s.rate * s.pitch; // source frames per timeline sample inside a slice
    const S: St = .{ .src = s, .speed = speed, .cut = if (speed <= 1) 1 else 0.97 / speed };
    const p = &s.beats;
    var cur_j: usize = std.math.maxInt(usize);
    var sl: Slice = undefined;
    var nx: Slice = undefined;
    for (l, r, 0..) |*ol, *or_, i| {
        const t: f64 = @floatFromInt(t0 + @as(i64, @intCast(i)));
        const j = st.onsetIndex(on, m.at(t));
        if (j != cur_j) {
            cur_j = j;
            sl = Slice.of(s, j, speed);
            if (j + 1 < on.len) nx = Slice.of(s, j + 1, speed);
        }
        var vl: f32 = 0;
        var vr: f32 = 0;
        // the join: the next slice fades in before it starts, this one fades out under it
        var w: f64 = 0;
        if (j + 1 < on.len) {
            const span = @min(p.join, sl.tl);
            const left = nx.t0 - t;
            if (span > 0 and left < span) w = std.math.clamp(1 - left / span, 0, 1);
        }
        voice(&S, sl, t - sl.t0, @floatCast(1 - w), &vl, &vr);
        if (w > 0) voice(&S, nx, t - nx.t0, @floatCast(w), &vl, &vr);
        ol.* = vl;
        or_.* = if (s.mono) vl else vr;
    }
}

// ---------------------------------------------------------------- pre-fix renderer (A/B)

fn renderLegacy(s: *const st.Source, t0: i64, l: []f32, r: []f32) void {
    const m = s.map;
    const on = s.onsets;
    std.debug.assert(on.len >= 1);
    const speed = s.rate * s.pitch;
    const c: f64 = if (speed <= 1) 1 else 0.97 / speed;
    const fade = s.beat_fade;
    var cur_j: usize = std.math.maxInt(usize);
    var tj: f64 = 0;
    var tp: f64 = 0;
    for (l, r, 0..) |*ol, *or_, i| {
        const t: f64 = @floatFromInt(t0 + @as(i64, @intCast(i)));
        const j = st.onsetIndex(on, m.at(t));
        if (j != cur_j) {
            cur_j = j;
            tj = m.inverse(on[j]);
            if (j > 0) tp = m.inverse(on[j - 1]);
        }
        var vl: f32 = 0;
        var vr: f32 = 0;
        {
            const pos = on[j] + (t - tj) * speed;
            const g = segGainLegacy(on, j, pos, fade * speed);
            if (g > 0) {
                vl += g * st.interp(s.chan(0), pos, c);
                vr += if (s.mono) 0 else g * st.interp(s.chan(1), pos, c);
            }
        }
        const since = t - tj;
        if (j > 0 and since < fade) {
            const pos = on[j - 1] + (t - tp) * speed;
            const g = segGainLegacy(on, j - 1, pos, fade * speed) * @as(f32, @floatCast(1 - since / fade));
            if (g > 0) {
                vl += g * st.interp(s.chan(0), pos, c);
                vr += if (s.mono) 0 else g * st.interp(s.chan(1), pos, c);
            }
        }
        ol.* = vl;
        or_.* = if (s.mono) vl else vr;
    }
}

fn segGainLegacy(on: []const f64, j: usize, pos: f64, f: f64) f32 {
    if (j + 1 >= on.len) return 1;
    const end = on[j + 1];
    if (pos >= end) return 0;
    if (pos > end - f) return @floatCast((end - pos) / f);
    return 1;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Band-limited sawtooth-like tone (110 Hz, harmonics to ~5 kHz), level 0.3.
fn tone(gpa: std.mem.Allocator, len: usize) ![]f32 {
    const x = try gpa.alloc(f32, len);
    for (x, 0..) |*v, i| {
        var acc: f64 = 0;
        for (1..46) |k| {
            const kf: f64 = @floatFromInt(k);
            acc += @sin(2 * std.math.pi * 110 * kf * @as(f64, @floatFromInt(i)) / 48_000) / kf;
        }
        v.* = @floatCast(0.3 * 2 / std.math.pi * acc);
    }
    return x;
}

/// 1, then a linear fade over the last 5 ms of an `n`-sample hit.
fn tailFade(i: usize, n: usize) f64 {
    const f: usize = 240;
    return if (i + f < n) 1 else @as(f64, @floatFromInt(n - i)) / f;
}

/// Kick (pitch-dropping sine), snare (noise + 190 Hz) and closed hats on 8ths, 120 BPM, 48 kHz.
pub fn drumLoop(gpa: std.mem.Allocator, beats: usize) ![]f32 {
    const spb = 24_000;
    const x = try gpa.alloc(f32, beats * spb);
    @memset(x, 0);
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (0..beats * 2) |e| {
        const at = e * spb / 2;
        const beat = e / 2;
        if (e % 2 == 0 and beat % 2 == 0) { // kick on 1 and 3
            var ph: f64 = 0;
            const n = @min(19_200, x.len - at);
            for (0..n) |i| {
                const u = @as(f64, @floatFromInt(i)) / 48_000;
                ph += 2 * std.math.pi * (45 + 110 * @exp(-u / 0.03)) / 48_000;
                x[at + i] += @floatCast(0.8 * @exp(-u / 0.08) * @sin(ph) * tailFade(i, n));
            }
        }
        if (e % 2 == 0 and beat % 2 == 1) { // snare on 2 and 4
            const len = @min(9_600, x.len - at);
            for (0..len) |i| {
                const u = @as(f64, @floatFromInt(i)) / 48_000;
                const n = rnd.float(f64) * 2 - 1;
                x[at + i] += @floatCast((0.45 * @exp(-u / 0.05) * n + 0.3 * @exp(-u / 0.08) * @sin(2 * std.math.pi * 190 * u)) * tailFade(i, len));
            }
        }
        { // hats on every 8th
            var prev: f64 = 0;
            for (0..@min(2400, x.len - at)) |i| {
                const n = rnd.float(f64) * 2 - 1;
                x[at + i] += @floatCast(0.18 * (n - prev) * @exp(-@as(f64, @floatFromInt(i)) / 300));
                prev = n;
            }
        }
    }
    return x;
}

fn renderRatio(gpa: std.mem.Allocator, x: []const f32, on: []const f64, ratio: f64, p: Params) ![]f32 {
    const len: usize = @intFromFloat(@as(f64, @floatFromInt(x.len)) * ratio);
    const s: st.Source = .{ .ch = .{ x, x }, .mono = true, .algo = .beats, .onsets = on, .beats = p, .map = .{ .t = &.{ 0, @as(f64, @floatFromInt(x.len)) * ratio }, .s = &.{ 0, @floatFromInt(x.len) } }, .origin = 0 };
    const l = try gpa.alloc(f32, len);
    errdefer gpa.free(l);
    const r = try gpa.alloc(f32, len);
    defer gpa.free(r);
    st.renderStateless(&s, 0, l, r);
    return l;
}

/// Largest |2nd difference| within ±1 ms of the timeline joins, over the source's largest
/// |2nd difference| (a step at a join reads ≫ 1; a smooth join ≈ 1).
fn joinClick(y: []const f32, x: []const f32, on: []const f64, ratio: f64) f64 {
    var ref: f32 = 0;
    for (2..x.len) |i| ref = @max(ref, @abs(x[i] - 2 * x[i - 1] + x[i - 2]));
    var worst: f32 = 0;
    for (on[1..]) |o| {
        const at: usize = @intFromFloat(o * ratio);
        if (at < 60 or at + 60 >= y.len) continue;
        for (at - 48..at + 48) |i| worst = @max(worst, @abs(y[i] - 2 * y[i - 1] + y[i - 2]));
    }
    return worst / ref;
}

/// Quietest 10 ms RMS of `y` over the steady part, in dB against `x`'s RMS.
fn minFrameDb(y: []const f32, x: []const f32) f64 {
    var ex: f64 = 0;
    for (x) |v| ex += v * v;
    const rx = @sqrt(ex / @as(f64, @floatFromInt(x.len)));
    var lo: f64 = 1e9;
    var i: usize = 4800;
    while (i + 480 < y.len - 4800) : (i += 480) {
        var e: f64 = 0;
        for (y[i .. i + 480]) |v| e += v * v;
        const dbv = 20 * std.math.log10(@sqrt(e / 480) / rx + 1e-9);
        lo = @min(lo, dbv);
    }
    return lo;
}

/// Slice starts every `step` frames, from 0, not phase-aligned to the tone.
fn grid(gpa: std.mem.Allocator, len: usize, step: usize) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    var f: usize = 0;
    while (f < len) : (f += step) try out.append(gpa, @floatFromInt(f));
    return out.toOwnedSlice(gpa);
}

test "beats: no clicks at slice joins, every loop mode and ratio" {
    st.ensure();
    const gpa = testing.allocator;
    const x = try tone(gpa, 96_000);
    defer gpa.free(x);
    const on = try grid(gpa, x.len, 5_311); // ~110 ms slices, joins at arbitrary phases
    defer gpa.free(on);
    for ([_]f64{ 0.75, 1.5, 2 }) |ratio| {
        for ([_]Loop{ .off, .forward, .back_forth }) |lp| {
            const y = try renderRatio(gpa, x, on, ratio, .{ .loop = lp });
            defer gpa.free(y);
            const c = joinClick(y, x, on, ratio);
            // a raw cut between two phases of this tone reads ~10×; a 0.4 ms fade ≤ ~2.5×
            try testing.expect(c < 3);
        }
        // the pre-fix renderer cut slices hard when sped up: this is what the fade removes
        if (ratio < 1) {
            const y = try renderRatio(gpa, x, on, ratio, .{ .legacy = true });
            defer gpa.free(y);
            try testing.expect(joinClick(y, x, on, ratio) > 4);
        }
    }
}

test "beats: speed 1 reproduces the source" {
    st.ensure();
    const gpa = testing.allocator;
    const x = try tone(gpa, 48_000);
    defer gpa.free(x);
    const on = try grid(gpa, x.len, 4_000);
    defer gpa.free(on);
    for ([_]Loop{ .off, .forward, .back_forth }) |lp| {
        const y = try renderRatio(gpa, x, on, 1, .{ .loop = lp });
        defer gpa.free(y);
        for (x[0..y.len], y) |a, b| try testing.expectApproxEqAbs(a, b, 1e-4);
    }
}

test "beats: loop modes fill a slowed-down slice, Loop Off leaves the gap" {
    st.ensure();
    const gpa = testing.allocator;
    const x = try tone(gpa, 96_000);
    defer gpa.free(x);
    const on = try grid(gpa, x.len, 6_000);
    defer gpa.free(on);
    for ([_]f64{ 1.5, 2 }) |ratio| {
        for ([_]Loop{ .off, .forward, .back_forth }) |lp| {
            const y = try renderRatio(gpa, x, on, ratio, .{ .loop = lp });
            defer gpa.free(y);
            const lo = minFrameDb(y, x);
            // Live's turn crossfades are linear (equal gain, D100 §3h): mirrored reads of a tone
            // can dip at a turn, but a loop mode never leaves a gap
            if (lp == .off) try testing.expect(lo < -40) else try testing.expect(lo > -12);
        }
        const y = try renderRatio(gpa, x, on, ratio, .{ .legacy = true });
        defer gpa.free(y);
        try testing.expect(minFrameDb(y, x) < -40); // the gaps Jorik heard
    }
}

test "beats: slices start where the map puts them (transients and grid, every loop mode)" {
    st.ensure();
    const gpa = testing.allocator;
    const x = try drumLoop(gpa, 8);
    defer gpa.free(x);
    const det = try st.detectOnsets(gpa, x, x, 48_000);
    defer gpa.free(det);
    // every 8th is a hit: 16 hits, onset ≈ 0.5 ms before each (the first one is frame 0)
    try testing.expectEqual(@as(usize, 16), det.len);
    for (det[1..], 1..) |o, k| try testing.expectApproxEqAbs(@as(f64, @floatFromInt(k * 12_000)) - 24, o, 8);
    const gr = try grid(gpa, x.len, 12_000); // Preserve 1/8: the grid lands on the hits
    defer gpa.free(gr);
    for ([_][]const f64{ det, gr }) |on| {
        for ([_]f64{ 0.75, 1.5, 2 }) |ratio| {
            for ([_]Loop{ .off, .forward, .back_forth }) |lp| {
                const y = try renderRatio(gpa, x, on, ratio, .{ .loop = lp });
                defer gpa.free(y);
                // the hits are detected again where the map puts them (±1 ms)
                const got = try st.detectOnsets(gpa, y, y, 48_000);
                defer gpa.free(got);
                // Loop Off adds nothing between the hits. (The loop modes replay a slice's
                // decaying second half, forwards or reversed: soft re-attacks or swells the
                // detector may count, which are those modes' sound; the sample check covers them.)
                if (lp == .off) {
                    try testing.expectEqual(det.len, got.len);
                    for (1..16) |k| try testing.expectApproxEqAbs(@as(f64, @floatFromInt(k * 12_000)) * ratio - 24, got[k], 48);
                }
                for (1..15) |k| {
                    const src_at = k * 12_000;
                    // where the hit lands: its slice start through the map, plus its offset in the slice
                    const at = on[k] * ratio + (@as(f64, @floatFromInt(src_at)) - on[k]);
                    const ai: usize = @intFromFloat(@ceil(at));
                    const frac = @as(f64, @floatFromInt(ai)) - at;
                    // sample for sample once the previous slice's 4 ms tail is gone
                    for (200..800) |i| try testing.expectApproxEqAbs(st.interp(x, @as(f64, @floatFromInt(src_at + i)) + frac, 1), y[ai + i], 2e-3);
                }
            }
        }
    }
}

test "beats: Transient Envelope fades each slice" {
    st.ensure();
    const gpa = testing.allocator;
    const x = try tone(gpa, 48_000);
    defer gpa.free(x);
    const on = try grid(gpa, x.len, 6_000);
    defer gpa.free(on);
    const rms = struct {
        fn f(y: []const f32) f64 {
            var e: f64 = 0;
            for (y) |v| e += v * v;
            return @sqrt(e / @as(f64, @floatFromInt(y.len)));
        }
    }.f;
    const full = try renderRatio(gpa, x, on, 1.5, .{});
    defer gpa.free(full);
    var last: f64 = 1e9;
    for ([_]f32{ 100, 60, 20, 0 }) |env| {
        const y = try renderRatio(gpa, x, on, 1.5, .{ .envelope = env });
        defer gpa.free(y);
        // second half of slice 3 (timeline 27 000 … 36 000) against the unfaded render
        const tail = rms(y[31_500..35_000]) / rms(full[31_500..35_000]);
        try testing.expect(tail <= last + 1e-9);
        last = tail;
        if (env == 100) try testing.expectApproxEqAbs(@as(f64, 1), tail, 1e-6);
        if (env == 0) try testing.expect(tail < 1e-3);
        // the slice start keeps its level (the fade is over the slice, not a cut at its start)
        if (env >= 20) try testing.expect(rms(y[27_200..27_400]) > 0.5 * rms(full[27_200..27_400]));
    }
}
