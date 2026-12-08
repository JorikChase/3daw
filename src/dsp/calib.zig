//! Voicing calibration for Tune's live detector (D85, D87; R21 E3).
//!
//! pYIN's realtime P(voiced) is well ordered but badly scaled: in noise a voiced frame may score
//! 0.2 and still be far more likely voiced than not. An isotonic (monotone non-decreasing) map
//! from the raw score to an empirical probability fixes the scale without reordering frames.
//! The idea is the new Freenet router's estimator (isotonic regression by pool-adjacent-violators,
//! R21 §3); here it calibrates voicing.
//!
//! A curve is `bins` values: calibrated probability at raw scores (i + 0.5) / bins, linearly
//! interpolated in between (still monotone). Tune stores the curve in the device's hidden
//! params, so it is saved with the project, undone, and synced in collab with no extra schema
//! (D87). `learn` fits a per-singer curve from a take: pYIN's raw score against SwiftF0's
//! voicing (the Mix/graph detector, D82) as the teacher, so no hand labels are needed.
//! Uncertain frames (calibrated p below the device's sensitivity) are left dry (D85).
const std = @import("std");
const pyin = @import("pyin.zig");
const swiftf0 = @import("swiftf0.zig");

pub const bins = 16;
pub const Curve = [bins]f32;

/// Default curve: PAV fit (unvoiced weight 4) on R16's synthetic singer (male/female; clean,
/// 20/15/10 dB white noise) with ground-truth labels, plus noise-only material (white at three
/// levels, breath-like band noise) labelled unvoiced. Regenerate with the test
/// "calib: default curve reproduces" (prints the fit).
pub const default: Curve = .{ 0.01416, 0.01416, 0.01416, 0.01416, 0.01416, 0.13826, 0.96737, 0.96737, 0.96737, 0.96737, 1, 1, 1, 1, 1, 1 };

/// The curve's x axis: pYIN's P(voiced) is log-like on noisy voice (voiced frames in 10 dB noise
/// score ~1e-3, silence < 3e-4), so curves are indexed by log10(p) over 1e-6 … 1.
pub fn score(p_voiced: f32) f32 {
    return std.math.clamp((std.math.log10(@max(p_voiced, 1e-7)) + 6) / 6, 0, 1);
}

/// Calibrated voicing probability of a raw pYIN P(voiced).
pub fn prob(c: *const Curve, p_voiced: f32) f32 {
    return apply(c, score(p_voiced));
}

/// The identity map (raw score = probability).
pub fn identity() Curve {
    var c: Curve = undefined;
    for (&c, 0..) |*v, i| v.* = (@as(f32, @floatFromInt(i)) + 0.5) / bins;
    return c;
}

/// Calibrated probability of a raw score (monotone, piecewise linear between bin centres).
pub fn apply(c: *const Curve, raw: f32) f32 {
    const x = std.math.clamp(raw, 0, 1) * bins - 0.5;
    if (x <= 0) return c[0];
    if (x >= bins - 1) return c[bins - 1];
    const i: usize = @intFromFloat(@floor(x));
    const f = x - @as(f32, @floatFromInt(i));
    return c[i] + f * (c[i + 1] - c[i]);
}

/// D85: a false "voiced" (a breath or noise gets tuned) costs this many misses. The fit weights
/// unvoiced examples by it, so the 0.5 crossing sits where voicing is 4:1 likely.
pub const unvoiced_weight: f64 = 4;

/// Isotonic fit (pool adjacent violators) of labels (0/1) on scores, sampled into a curve;
/// unvoiced examples weigh `unvoiced_weight`. Bins with no data take the value of the fitted
/// step function at their centre. Allocates.
pub fn fit(gpa: std.mem.Allocator, scores: []const f32, labels: []const bool) !Curve {
    std.debug.assert(scores.len == labels.len);
    if (scores.len == 0) return identity();
    const idx = try gpa.alloc(u32, scores.len);
    defer gpa.free(idx);
    for (idx, 0..) |*v, i| v.* = @intCast(i);
    std.mem.sort(u32, idx, scores, struct {
        fn lt(s: []const f32, a: u32, b: u32) bool {
            return s[a] < s[b];
        }
    }.lt);
    const Block = struct { x_hi: f32, y: f64, w: f64 };
    var bl: std.ArrayList(Block) = .empty;
    defer bl.deinit(gpa);
    for (idx) |i| {
        try bl.append(gpa, .{ .x_hi = scores[i], .y = if (labels[i]) 1 else 0, .w = if (labels[i]) 1 else unvoiced_weight });
        while (bl.items.len > 1 and bl.items[bl.items.len - 2].y > bl.items[bl.items.len - 1].y) {
            const b = bl.pop().?;
            const a = &bl.items[bl.items.len - 1];
            a.y = (a.y * a.w + b.y * b.w) / (a.w + b.w);
            a.w += b.w;
            a.x_hi = b.x_hi;
        }
    }
    var c: Curve = undefined;
    for (&c, 0..) |*v, i| {
        const x = (@as(f32, @floatFromInt(i)) + 0.5) / bins;
        var y = bl.items[bl.items.len - 1].y;
        for (bl.items) |b| if (x <= b.x_hi) {
            y = b.y;
            break;
        };
        v.* = @floatCast(y);
    }
    // keep it non-decreasing after sampling
    for (1..bins) |i| c[i] = @max(c[i], c[i - 1]);
    return c;
}

/// Per-singer curve from a take (any length; mono, host rate): pYIN's realtime score vs SwiftF0
/// voicing at the nearest frame. Returns null when the take has too little voiced and unvoiced
/// material to say anything (< 0.5 s of each).
pub fn learn(gpa: std.mem.Allocator, x: []const f32, fs: f64) !?Curve {
    swiftf0.ensure();
    const teacher = try swiftf0.analyse(gpa, x, fs);
    defer gpa.free(teacher);
    const d = try gpa.create(pyin.Detector);
    defer gpa.destroy(d);
    d.init(fs);
    var sc: std.ArrayList(f32) = .empty;
    defer sc.deinit(gpa);
    var lb: std.ArrayList(bool) = .empty;
    defer lb.deinit(gpa);
    var j: usize = 0;
    var nv: usize = 0;
    var nu: usize = 0;
    for (x) |v| {
        if (!d.push(v)) continue;
        const c = d.last.center;
        if (teacher.len == 0) break;
        while (j + 1 < teacher.len and @abs(teacher[j + 1].center - c) <= @abs(teacher[j].center - c)) j += 1;
        // skip frames near a teacher voicing change (labels there are a coin toss)
        const t = teacher[j];
        const lab = t.conf >= 0.5;
        if (j > 0 and (teacher[j - 1].conf >= 0.5) != lab) continue;
        if (j + 1 < teacher.len and (teacher[j + 1].conf >= 0.5) != lab) continue;
        if (@abs(t.center - c) > @as(i64, @intFromFloat(0.012 * fs))) continue;
        if (lab) nv += 1 else nu += 1;
        try sc.append(gpa, score(d.last.p_voiced));
        try lb.append(gpa, lab);
    }
    const need: usize = @intFromFloat(0.5 * fs / @as(f64, @floatFromInt(d.hop)));
    if (nv < need or nu < need) return null;
    return try fit(gpa, sc.items, lb.items);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const singer = @import("tune_singer.zig");

test "calib: PAV fit is monotone and recovers a step" {
    var s: [400]f32 = undefined;
    var l: [400]bool = undefined;
    var prng = std.Random.DefaultPrng.init(3);
    for (&s, &l) |*a, *b| {
        a.* = prng.random().float(f32);
        // voiced iff score > 0.2, with 10 % label noise
        b.* = (a.* > 0.2) != (prng.random().float(f32) < 0.1);
    }
    const c = try fit(testing.allocator, &s, &l);
    for (1..bins) |i| try testing.expect(c[i] >= c[i - 1]);
    try testing.expect(apply(&c, 0.05) < 0.3);
    try testing.expect(apply(&c, 0.5) > 0.6);
    const id = identity();
    try testing.expectApproxEqAbs(@as(f32, 0.5), apply(&id, 0.5), 1e-6);
}

fn songOf(evs: []const singer.Ev, st: singer.Style) !singer.Song {
    return singer.synth(evs, st);
}

test "calib: learning from a noisy take lifts voiced recall (R21 E3), clean takes stay tight" {
    swiftf0.ensure();
    const fs = singer.FS;
    // a noisy female take to learn from, a different noisy phrase to test on
    const learn_on = try songOf(&singer.phrase, .{ .seed = 12, .transpose = 12, .fscale = 1.17, .snr_db = 10 });
    const test_on = try songOf(&singer.phrase, .{ .seed = 21, .transpose = 10, .fscale = 1.12, .snr_db = 10 });
    const c = (try learn(testing.allocator, learn_on.x, fs)).?;
    const Rec = struct {
        fn recall(x: []const f32, truth: []const f32, curve: ?*const Curve) f64 {
            const d = testing.allocator.create(pyin.Detector) catch unreachable;
            defer testing.allocator.destroy(d);
            d.init(fs);
            var tv: usize = 0;
            var hit: usize = 0;
            for (x) |v| {
                if (!d.push(v)) continue;
                const cidx = d.last.center;
                if (cidx < 0 or cidx >= truth.len or truth[@intCast(cidx)] <= 0) continue;
                tv += 1;
                const p = if (curve) |cc| prob(cc, d.last.p_voiced) else d.last.p_voiced;
                if (p >= 0.5) hit += 1;
            }
            return @as(f64, @floatFromInt(hit)) / @as(f64, @floatFromInt(@max(tv, 1)));
        }
    };
    const raw = Rec.recall(test_on.x, test_on.f0, null);
    const cal = Rec.recall(test_on.x, test_on.f0, &c);
    try testing.expect(raw < 0.6);
    try testing.expect(cal > 0.85);
}

/// The default curve's training set (also used by the regeneration test).
fn defaultFit(gpa: std.mem.Allocator) !Curve {
    swiftf0.ensure();
    var sc: std.ArrayList(f32) = .empty;
    defer sc.deinit(gpa);
    var lb: std.ArrayList(bool) = .empty;
    defer lb.deinit(gpa);
    const cases = [_]singer.Style{
        .{ .seed = 11 },                                                 .{ .seed = 11, .snr_db = 20 },
        .{ .seed = 12, .transpose = 12, .fscale = 1.17 },                .{ .seed = 12, .transpose = 12, .fscale = 1.17, .snr_db = 20 },
        .{ .seed = 14, .snr_db = 10 },                                   .{ .seed = 12, .transpose = 12, .fscale = 1.17, .snr_db = 10 },
        .{ .seed = 15, .transpose = 5, .fscale = 1.08, .snr_db = 15 },
    };
    // noise-only material (labelled unvoiced): white at three levels and a breath-like band
    var prng = std.Random.DefaultPrng.init(77);
    const rnd = prng.random();
    for ([_]f32{ 0.01, 0.1, 0.3, -0.05, -0.2 }) |lvl| {
        const n: usize = @intFromFloat(3 * singer.FS);
        const x = try gpa.alloc(f32, n);
        defer gpa.free(x);
        var lp: f32 = 0;
        var lp2: f32 = 0;
        for (x) |*v| {
            const w = rnd.floatNorm(f32);
            if (lvl > 0) v.* = lvl * w else {
                // breath: one-pole low-pass minus a slower one ≈ 300 Hz … 3 kHz band
                lp += 0.33 * (w - lp);
                lp2 += 0.04 * (w - lp2);
                v.* = -lvl * 3 * (lp - lp2);
            }
        }
        const d = try gpa.create(pyin.Detector);
        defer gpa.destroy(d);
        d.init(singer.FS);
        for (x) |v| if (d.push(v)) {
            try sc.append(gpa, score(d.last.p_voiced));
            try lb.append(gpa, false);
        };
    }
    for (cases) |st| {
        const s = try singer.synth(&singer.phrase, st);
        const d = try gpa.create(pyin.Detector);
        defer gpa.destroy(d);
        d.init(singer.FS);
        const g: i64 = @intFromFloat(0.015 * singer.FS);
        for (s.x) |v| {
            if (!d.push(v)) continue;
            const c = d.last.center;
            if (c - g < 0 or c + g >= s.x.len) continue;
            const lab = s.f0[@intCast(c)] > 0;
            if ((s.f0[@intCast(c - g)] > 0) != lab or (s.f0[@intCast(c + g)] > 0) != lab) continue;
            try sc.append(gpa, score(d.last.p_voiced));
            try lb.append(gpa, lab);
        }
    }
    return fit(gpa, sc.items, lb.items);
}

test "calib: default curve reproduces (fit on the synthetic singer, ground truth labels)" {
    const c = try defaultFit(testing.allocator);
        for (c, default) |a, b| try testing.expectApproxEqAbs(b, a, 0.002);
}
