//! R21 pitch-ML experiment (docs/research/R21-pitch-ml.md §4).
//!
//!  E1 detection   : M5 realtime pYIN (ours) vs fixed-lag pYIN smoothing (forward-backward over
//!                   the same candidates, decision delayed by L frames) vs offline smoothing vs
//!                   SwiftF0 (MIT CNN, hand-written Zig inference) at full and truncated
//!                   look-ahead, f32 / f16 / int8 weights. Synthetic singer with exact truth.
//!  E2 prediction  : "latency hiding": predict the pitch h ms past the newest detector frame
//!                   (hold, linear fit, damped trend). Error in cents = the hard-tune residual a
//!                   device would leave if it ran h ms earlier than its detector.
//!  E3 calibration : the Freenet router's tool (isotonic regression, PAV) applied to voicing:
//!                   map pYIN P(voiced) / SwiftF0 confidence to an empirical probability on one
//!                   song, apply on another, compare voicing error.
//!  E4 TTS voices  : detector agreement on local macOS voices (no ground truth).
//! All code here was written for this experiment; the singer comes from R16 (singer.zig).
const std = @import("std");
const dsp = @import("dsp");
const wav = @import("wav");
const opts = @import("opts");
const fft = @import("dsp").fft;
const sg = @import("singer.zig");
const sf = @import("swiftf0.zig");
const pyin = dsp.pyin;
const Io = std.Io;
const testing = std.testing;
const FS = sg.FS;
const gpa = sg.gpa;
const cents = sg.cents;

var out: std.ArrayList(u8) = .empty;
fn say(comptime f: []const u8, a: anytype) void {
    const s = std.fmt.allocPrint(gpa, f, a) catch return;
    defer gpa.free(s);
    out.appendSlice(gpa, s) catch {};
    std.debug.print("{s}", .{s});
}
fn now() Io.Timestamp {
    return Io.Clock.awake.now(testing.io);
}
fn msSince(t0: Io.Timestamp) f64 {
    const ns: i96 = t0.durationTo(now()).nanoseconds;
    return @as(f64, @floatFromInt(ns)) / 1e6;
}
fn readAll(path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(64 << 20));
}
fn asF32(bytes: []u8) []const f32 {
    const p: [*]const f32 = @ptrCast(@alignCast(bytes.ptr));
    return p[0 .. bytes.len / 4];
}

// ---------------------------------------------------------------- frames + metrics

/// center = input sample the frame describes; avail = input sample count when it exists.
const Fr = struct { center: i64, avail: i64, f0: f64, voiced: bool, p: f64 = 0 };

const Met = struct { look: f64, vr: f64, vfa: f64, rpa: f64, rca: f64, gpe: f64, vde: f64, p95: f64, n: usize };

fn evalDet(frs: []const Fr, s: *const sg.Song) !Met {
    const g: i64 = @intFromFloat(0.015 * FS);
    const n: i64 = @intCast(s.x.len);
    var tv: usize = 0;
    var tu: usize = 0;
    var vr: usize = 0;
    var vfa: usize = 0;
    var rpa: usize = 0;
    var rca: usize = 0;
    var both: usize = 0;
    var gross: usize = 0;
    var errs: std.ArrayList(f64) = .empty;
    var lats: std.ArrayList(f64) = .empty;
    for (frs) |f| {
        if (f.avail != std.math.maxInt(i64)) try lats.append(gpa, @as(f64, @floatFromInt(f.avail - f.center)) / FS * 1000);
        const c = f.center;
        if (c - g < 0 or c + g >= n) continue;
        const v0 = s.f0[@intCast(c)] > 0;
        var steady = true;
        for ([_]i64{ -g, -@divTrunc(g, 2), @divTrunc(g, 2), g }) |o| {
            if ((s.f0[@intCast(c + o)] > 0) != v0) steady = false;
        }
        if (!steady) continue;
        if (v0) {
            tv += 1;
            if (f.voiced) {
                vr += 1;
                both += 1;
                const e = cents(f.f0, s.f0[@intCast(c)]);
                if (@abs(e) < 50) {
                    rpa += 1;
                    try errs.append(gpa, @abs(e));
                }
                if (@abs(e) > 1200 * @log2(1.2)) gross += 1;
                const fold = @abs(@mod(e + 600, 1200) - 600);
                if (fold < 50) rca += 1;
            }
        } else {
            tu += 1;
            if (f.voiced) vfa += 1;
        }
    }
    std.mem.sort(f64, errs.items, {}, std.sort.asc(f64));
    std.mem.sort(f64, lats.items, {}, std.sort.asc(f64));
    const fv: f64 = @floatFromInt(@max(tv, 1));
    const fu: f64 = @floatFromInt(@max(tu, 1));
    const fb: f64 = @floatFromInt(@max(both, 1));
    return .{
        .look = if (lats.items.len > 0) pct(lats.items, 0.5) else std.math.inf(f64),
        .vr = 100 * @as(f64, @floatFromInt(vr)) / fv,
        .vfa = 100 * @as(f64, @floatFromInt(vfa)) / fu,
        .rpa = 100 * @as(f64, @floatFromInt(rpa)) / fv,
        .rca = 100 * @as(f64, @floatFromInt(rca)) / fv,
        .gpe = 100 * @as(f64, @floatFromInt(gross)) / fb,
        .vde = 100 * @as(f64, @floatFromInt((tv - vr) + vfa)) / (fv + fu),
        .p95 = pct(errs.items, 0.95),
        .n = tv + tu,
    };
}
fn pct(a: []const f64, q: f64) f64 {
    if (a.len == 0) return std.math.nan(f64);
    return a[@min(a.len - 1, @as(usize, @intFromFloat(q * @as(f64, @floatFromInt(a.len)))))];
}
fn row(name: []const u8, m: Met, cpu: ?f64) void {
    var lb: [32]u8 = undefined;
    const ls = if (std.math.isInf(m.look)) "offline" else std.fmt.bufPrint(&lb, "{d:.1}", .{m.look}) catch "?";
    var cb: [32]u8 = undefined;
    const cs = if (cpu) |c| std.fmt.bufPrint(&cb, "{d:.2}", .{c}) catch "?" else "—";
    say("| {s} | {s} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.2} | {d:.1} | {d:.1} | {s} |\n", .{ name, ls, m.vr, m.vfa, m.rpa, m.rca, m.gpe, m.vde, m.p95, cs });
}

// ---------------------------------------------------------------- pYIN (M5) + fixed-lag HMM

const CandRec = struct { n: u8, c: [32]pyin.Candidate, count: i64 };
const PyinOut = struct { rt: []Fr, recs: []CandRec, det: *pyin.Detector, ms: f64 };

fn runPyin(x: []const f32) !PyinOut {
    const d = try gpa.create(pyin.Detector);
    d.init(FS);
    var rt: std.ArrayList(Fr) = .empty;
    var recs: std.ArrayList(CandRec) = .empty;
    // timing pass without bookkeeping
    {
        const d2 = try gpa.create(pyin.Detector);
        defer gpa.destroy(d2);
        d2.init(FS);
        const t0 = now();
        for (x) |v| _ = d2.push(v);
        const ms = msSince(t0);
        for (x) |v| {
            if (d.push(v)) {
                try rt.append(gpa, .{ .center = d.last.center, .avail = d.count, .f0 = d.last.f0, .voiced = d.last.voiced, .p = d.last.p_voiced });
                var r: CandRec = .{ .n = @intCast(d.n_cands), .c = undefined, .count = d.count };
                @memcpy(r.c[0..d.n_cands], d.cands[0..d.n_cands]);
                try recs.append(gpa, r);
            }
        }
        return .{ .rt = rt.items, .recs = recs.items, .det = d, .ms = ms };
    }
}

const HmmOpt = struct { lag: usize, trust: f32 = 0.5, vthr: f64 = 0.5, offline: bool = false };

/// Forward-backward over M5's HMM (5 bins/semitone, triangular ±25-bin transitions, voicing
/// switch 0.01, yin-trust), deciding frame t from observations up to t + lag (fixed-lag
/// smoothing) or up to the end (`offline`). lag 0 reproduces the realtime forward filter.
/// Returns frames and the per-frame decision cost in MACs (for the CPU estimate).
fn fixedLag(d: *const pyin.Detector, recs: []const CandRec, o: HmmOpt) ![]Fr {
    const nb = d.n_bins;
    const ns = 2 * nb;
    const T = recs.len;
    const tw: usize = 25;
    const ps: f32 = 0.01;
    const obs = try gpa.alloc(f32, T * ns);
    defer gpa.free(obs);
    for (recs, 0..) |r, t| {
        const ob = obs[t * ns ..][0..ns];
        @memset(ob[0..nb], 0);
        var mass: f32 = 0;
        for (r.c[0..r.n]) |c| {
            const x = 60 * @log2(@as(f64, c.f0) / d.fmin);
            const b = @round(x);
            if (b < 0 or b >= @as(f64, @floatFromInt(nb))) continue;
            ob[@intFromFloat(b)] += c.p * o.trust;
            mass += c.p;
        }
        @memset(ob[nb..ns], (1 - o.trust * mass) / @as(f32, @floatFromInt(nb)));
    }
    const conv = struct {
        fn f(dd: *const pyin.Detector, src: []const f32, dst: []f32, n_b: usize) void {
            for (0..n_b) |j| {
                var acc: f32 = 0;
                const lo = if (j >= 25) j - 25 else 0;
                const hi = @min(n_b - 1, j + 25);
                for (lo..hi + 1) |i| acc += src[i] * dd.tri[i + 25 - j];
                dst[j] = acc;
            }
        }
    }.f;
    _ = tw;
    // forward
    const alpha = try gpa.alloc(f32, T * ns);
    defer gpa.free(alpha);
    var prev = try gpa.alloc(f32, ns);
    var tmp = try gpa.alloc(f32, ns);
    for (prev) |*v| v.* = 1 / @as(f32, @floatFromInt(ns));
    for (0..T) |t| {
        conv(d, prev[0..nb], tmp[0..nb], nb);
        conv(d, prev[nb..ns], tmp[nb..ns], nb);
        const a = alpha[t * ns ..][0..ns];
        const ob = obs[t * ns ..][0..ns];
        var sum: f32 = 0;
        for (0..nb) |j| {
            a[j] = ((1 - ps) * tmp[j] + ps * tmp[nb + j]) * ob[j];
            a[nb + j] = ((1 - ps) * tmp[nb + j] + ps * tmp[j]) * ob[nb + j];
            sum += a[j] + a[nb + j];
        }
        if (!(sum > 1e-30)) {
            for (a) |*v| v.* = 1 / @as(f32, @floatFromInt(ns));
        } else for (a) |*v| {
            v.* /= sum;
        }
        @memcpy(prev, a);
    }
    // backward: beta over the window (t, t+lag]
    const frs = try gpa.alloc(Fr, T);
    const beta = try gpa.alloc(f32, ns);
    var u = try gpa.alloc(f32, ns);
    const post = try gpa.alloc(f32, ns);
    var full_beta: ?[]f32 = null;
    if (o.offline) {
        const fb = try gpa.alloc(f32, T * ns);
        @memset(fb[(T - 1) * ns ..][0..ns], 1);
        var t: usize = T - 1;
        while (t > 0) {
            t -= 1;
            backStep(d, fb[(t + 1) * ns ..][0..ns], obs[(t + 1) * ns ..][0..ns], fb[t * ns ..][0..ns], u, tmp, nb, ps, conv);
        }
        full_beta = fb;
    }
    for (0..T) |t| {
        if (full_beta) |fb| {
            @memcpy(beta, fb[t * ns ..][0..ns]);
        } else {
            const end = @min(T - 1, t + o.lag);
            @memset(beta, 1);
            var s = end;
            while (s > t) : (s -= 1) {
                backStep(d, beta, obs[s * ns ..][0..ns], post, u, tmp, nb, ps, conv);
                @memcpy(beta, post);
            }
        }
        const a = alpha[t * ns ..][0..ns];
        var sum: f64 = 0;
        for (0..ns) |j| {
            post[j] = a[j] * beta[j];
            sum += post[j];
        }
        var pv: f64 = 0;
        var best: usize = 0;
        for (0..nb) |j| {
            pv += post[j];
            if (post[j] > post[best]) best = j;
        }
        pv /= @max(sum, 1e-30);
        const r = &recs[t];
        var fr: Fr = .{ .center = 0, .avail = if (o.offline) std.math.maxInt(i64) else recs[@min(T - 1, t + o.lag)].count, .f0 = if (t > 0) frs[t - 1].f0 else 0, .voiced = pv > o.vthr, .p = pv };
        if (fr.voiced) {
            const hz = d.fmin * std.math.pow(f64, 2, @as(f64, @floatFromInt(best)) / 60);
            fr.f0 = hz;
            var bd: f64 = 1;
            for (r.c[0..r.n]) |c| {
                const dist = @abs(12 * @log2(@as(f64, c.f0) / hz));
                if (dist < bd) {
                    bd = dist;
                    fr.f0 = c.f0;
                }
            }
        }
        const tau = if (fr.f0 > 0) FS / fr.f0 else @as(f64, @floatFromInt(d.tau_max));
        fr.center = r.count - @as(i64, @intFromFloat(@round(d.centerLag(tau))));
        frs[t] = fr;
    }
    _ = &prev;
    _ = &tmp;
    _ = &u;
    return frs;
}

fn backStep(d: *const pyin.Detector, beta_next: []const f32, ob: []const f32, dst: []f32, u: []f32, tmp: []f32, nb: usize, ps: f32, conv: anytype) void {
    const ns = 2 * nb;
    for (0..ns) |j| u[j] = ob[j] * beta_next[j];
    conv(d, u[0..nb], tmp[0..nb], nb);
    conv(d, u[nb..ns], tmp[nb..ns], nb);
    var mx: f32 = 0;
    for (0..nb) |i| {
        dst[i] = (1 - ps) * tmp[i] + ps * tmp[nb + i];
        dst[nb + i] = (1 - ps) * tmp[nb + i] + ps * tmp[i];
        mx = @max(mx, @max(dst[i], dst[nb + i]));
    }
    if (mx > 0) for (dst[0..ns]) |*v| {
        v.* /= mx;
    };
}

// ---------------------------------------------------------------- SwiftF0 frames

fn swiftFrames(o: sf.Out, look16: usize, thr: f64) ![]Fr {
    const frs = try gpa.alloc(Fr, o.pitch.len);
    var last: f64 = 0;
    for (0..o.pitch.len) |t| {
        const c16: i64 = @intCast(t * sf.HOP);
        const v = o.conf[t] >= thr;
        if (v) last = o.pitch[t];
        frs[t] = .{
            .center = 3 * c16,
            .avail = if (look16 == std.math.maxInt(usize)) std.math.maxInt(i64) else 3 * (c16 + @as(i64, @intCast(look16))) + 48,
            .f0 = if (v) o.pitch[t] else last,
            .voiced = v,
            .p = o.conf[t],
        };
    }
    return frs;
}

/// Hybrid: SwiftF0 decides voicing and the octave/region; the fine pitch is the pYIN candidate
/// nearest to SwiftF0's pitch (within half a semitone), else SwiftF0's own pitch.
fn hybrid(rt: []const Fr, recs: []const CandRec, sw: []const Fr) ![]Fr {
    const frs = try gpa.alloc(Fr, rt.len);
    var j: usize = 0;
    for (rt, recs, 0..) |a, r, i| {
        while (j + 1 < sw.len and @abs(sw[j + 1].center - a.center) <= @abs(sw[j].center - a.center)) j += 1;
        const w = sw[j];
        var fr: Fr = .{ .center = a.center, .avail = @max(a.avail, w.avail), .f0 = w.f0, .voiced = w.voiced, .p = w.p };
        if (w.voiced) {
            var bd: f64 = 0.5;
            for (r.c[0..r.n]) |c| {
                const d = @abs(12 * @log2(@as(f64, c.f0) / w.f0));
                if (d < bd) {
                    bd = d;
                    fr.f0 = c.f0;
                }
            }
        }
        frs[i] = fr;
    }
    return frs;
}

// ---------------------------------------------------------------- E2 predictors

const Pred = enum { hold, lin3, lin6, lin12, damped };

/// For every voiced detector frame i, predict f0 at center_i + h from frames ≤ i (only the
/// current voiced run), compare with the truth there. Returns |error| cents list.
fn predErr(frs: []const Fr, s: *const sg.Song, h_ms: f64, p: Pred) !struct { med: f64, p95: f64, in10: f64 } {
    const h: i64 = @intFromFloat(h_ms / 1000 * FS);
    var errs: std.ArrayList(f64) = .empty;
    var run_start: usize = 0;
    var lvl: f64 = 0;
    var trend: f64 = 0;
    for (frs, 0..) |f, i| {
        if (!f.voiced) {
            run_start = i + 1;
            continue;
        }
        const cf = 1200 * @log2(f.f0 / 440);
        if (i == run_start) {
            lvl = cf;
            trend = 0;
        } else {
            // damped trend (Holt with phi), per frame
            const a = 0.6;
            const bta = 0.3;
            const prev_lvl = lvl;
            lvl = a * cf + (1 - a) * (lvl + 0.8 * trend);
            trend = bta * (lvl - prev_lvl) + (1 - bta) * 0.8 * trend;
        }
        const tgt = f.center + h;
        if (tgt < 0 or tgt >= s.x.len) continue;
        const g: i64 = @intFromFloat(0.015 * FS);
        if (tgt - g < 0 or tgt + g >= s.x.len) continue;
        if (s.f0[@intCast(tgt)] <= 0 or s.f0[@intCast(tgt - g)] <= 0 or s.f0[@intCast(tgt + g)] <= 0) continue;
        const truth = 1200 * @log2(s.f0[@intCast(tgt)] / 440);
        // detector itself must be right at its own centre (else we measure detection, not prediction)
        if (s.f0[@intCast(f.center)] <= 0 or @abs(cents(f.f0, s.f0[@intCast(f.center)])) > 50) continue;
        var pred = cf;
        switch (p) {
            .hold => {},
            .lin3, .lin6, .lin12 => {
                const N: usize = switch (p) {
                    .lin3 => 3,
                    .lin6 => 6,
                    else => 12,
                };
                const k0 = if (i + 1 >= N and i + 1 - N >= run_start) i + 1 - N else run_start;
                if (i > k0) {
                    var sx: f64 = 0;
                    var sy: f64 = 0;
                    var sxx: f64 = 0;
                    var sxy: f64 = 0;
                    var nn: f64 = 0;
                    for (frs[k0 .. i + 1]) |q| {
                        const x = @as(f64, @floatFromInt(q.center - f.center)) / FS;
                        const y = 1200 * @log2(q.f0 / 440);
                        sx += x;
                        sy += y;
                        sxx += x * x;
                        sxy += x * y;
                        nn += 1;
                    }
                    const den = nn * sxx - sx * sx;
                    if (den > 1e-12) {
                        const slope = (nn * sxy - sx * sy) / den;
                        const icpt = (sy - slope * sx) / nn;
                        pred = icpt + slope * (h_ms / 1000);
                    }
                }
            },
            .damped => {
                const hop_s = if (i > run_start) @as(f64, @floatFromInt(f.center - frs[i - 1].center)) / FS else 0.005;
                const steps = (h_ms / 1000) / @max(hop_s, 1e-3);
                // Σ φ^k for k=1..steps, φ = 0.8
                const phi = 0.8;
                const damp = phi * (1 - std.math.pow(f64, phi, steps)) / (1 - phi);
                pred = lvl + damp * trend;
            },
        }
        pred = std.math.clamp(pred, cf - 150, cf + 150);
        try errs.append(gpa, @abs(pred - truth));
    }
    std.mem.sort(f64, errs.items, {}, std.sort.asc(f64));
    var in10: usize = 0;
    for (errs.items) |e| {
        if (e <= 10) in10 += 1;
    }
    return .{ .med = pct(errs.items, 0.5), .p95 = pct(errs.items, 0.95), .in10 = 100 * @as(f64, @floatFromInt(in10)) / @as(f64, @floatFromInt(@max(errs.items.len, 1))) };
}

// ---------------------------------------------------------------- E3 isotonic calibration (PAV)

const Iso = struct { x: []f64, y: []f64 };

/// Pool-adjacent-violators: non-decreasing fit of y (0/1 truth) on x (score).
fn pav(xs_in: []const f64, ys_in: []const f64) !Iso {
    const n = xs_in.len;
    const idx = try gpa.alloc(usize, n);
    for (idx, 0..) |*v, i| v.* = i;
    std.mem.sort(usize, idx, xs_in, struct {
        fn lt(xs: []const f64, a: usize, b: usize) bool {
            return xs[a] < xs[b];
        }
    }.lt);
    var bx: std.ArrayList(f64) = .empty;
    var by: std.ArrayList(f64) = .empty;
    var bw: std.ArrayList(f64) = .empty;
    for (idx) |i| {
        try bx.append(gpa, xs_in[i]);
        try by.append(gpa, ys_in[i]);
        try bw.append(gpa, 1);
        while (by.items.len > 1 and by.items[by.items.len - 2] > by.items[by.items.len - 1]) {
            const k = by.items.len - 1;
            const w = bw.items[k - 1] + bw.items[k];
            by.items[k - 1] = (by.items[k - 1] * bw.items[k - 1] + by.items[k] * bw.items[k]) / w;
            bw.items[k - 1] = w;
            bx.items[k - 1] = bx.items[k]; // block keeps its right edge
            _ = by.pop();
            _ = bw.pop();
            _ = bx.pop();
        }
    }
    return .{ .x = bx.items, .y = by.items };
}
fn isoEval(m: Iso, x: f64) f64 {
    // step function: first block whose right edge ≥ x
    for (m.x, m.y) |bx, by| if (x <= bx) return by;
    return m.y[m.y.len - 1];
}
/// Truth labels for frames (voiced/unvoiced, steady only) → (score, label) pairs.
fn labels(frs: []const Fr, s: *const sg.Song, xs: *std.ArrayList(f64), ys: *std.ArrayList(f64)) !void {
    const g: i64 = @intFromFloat(0.015 * FS);
    for (frs) |f| {
        const c = f.center;
        if (c - g < 0 or c + g >= s.x.len) continue;
        const v0 = s.f0[@intCast(c)] > 0;
        if ((s.f0[@intCast(c - g)] > 0) != v0 or (s.f0[@intCast(c + g)] > 0) != v0) continue;
        try xs.append(gpa, f.p);
        try ys.append(gpa, if (v0) 1 else 0);
    }
}

// ---------------------------------------------------------------- material

/// A brighter, faster female line: runs (melisma, 90–120 ms notes), wide slow vibrato, a long
/// held high note, an octave leap. A minor, around E4–A5.
const runs = [_]sg.Ev{
    .{ .midi = 64, .dur = 0.40, .detune = -20, .vowel = 0, .gap = .breath, .gap_s = 0.30 },
    .{ .midi = 67, .dur = 0.11, .detune = 15, .vowel = 0, .legato = true },
    .{ .midi = 69, .dur = 0.10, .detune = -10, .vowel = 0, .legato = true },
    .{ .midi = 71, .dur = 0.10, .detune = 20, .vowel = 0, .legato = true },
    .{ .midi = 72, .dur = 0.12, .detune = -15, .vowel = 0, .legato = true },
    .{ .midi = 71, .dur = 0.10, .detune = 10, .vowel = 0, .legato = true },
    .{ .midi = 69, .dur = 0.90, .detune = -5, .vib = 80, .vowel = 3, .legato = true },
    .{ .midi = 76, .dur = 0.35, .detune = 25, .vowel = 1, .gap = .fricative, .gap_s = 0.10 },
    .{ .midi = 81, .dur = 1.30, .detune = -12, .vib = 70, .vowel = 0, .legato = true },
    .{ .midi = 69, .dur = 0.50, .detune = 15, .vowel = 4, .gap = .silence, .gap_s = 0.20 },
    .{ .midi = 72, .dur = 0.12, .detune = -20, .vowel = 2, .legato = true },
    .{ .midi = 71, .dur = 0.12, .detune = 10, .vowel = 2, .legato = true },
    .{ .midi = 69, .dur = 0.12, .detune = -10, .vowel = 2, .legato = true },
    .{ .midi = 67, .dur = 0.12, .detune = 20, .vowel = 2, .legato = true },
    .{ .midi = 64, .dur = 1.00, .detune = 5, .vib = 50, .vowel = 0, .legato = true },
};

const Case = struct { name: []const u8, evs: []const sg.Ev, st: sg.Style };
const cases = [_]Case{
    .{ .name = "male, clean", .evs = &sg.phrase, .st = .{ .seed = 11 } },
    .{ .name = "male, noise 20 dB", .evs = &sg.phrase, .st = .{ .seed = 11, .snr_db = 20 } },
    .{ .name = "female (+12 st)", .evs = &sg.phrase, .st = .{ .seed = 12, .transpose = 12, .fscale = 1.17 } },
    .{ .name = "female, noise 10 dB", .evs = &sg.phrase, .st = .{ .seed = 12, .transpose = 12, .fscale = 1.17, .snr_db = 10 } },
    .{ .name = "female runs, clean", .evs = &runs, .st = .{ .seed = 13, .fscale = 1.17 } },
    .{ .name = "female runs, noise 10 dB", .evs = &runs, .st = .{ .seed = 13, .fscale = 1.17, .snr_db = 10 } },
};

// ---------------------------------------------------------------- the experiment

test "R21 pitch-ML experiment" {
    fft.ensure();
    const root = opts.root;
    say("# R21 pitch-ML experiment — results\n\nGenerated by `zig build run -Doptimize=ReleaseFast` in experiments/R21-pitch-ml on an Apple M3 Pro, one thread. 48 kHz input.\n\n", .{});

    // ---- model + validation against ONNX Runtime
    const wpath = try std.fmt.allocPrint(gpa, "{s}/models/dl_swiftf0/swiftf0.f32", .{root});
    const wbytes = readAll(wpath) catch {
        say("SwiftF0 weights missing: run tools/export_swiftf0.py (README).\n", .{});
        return;
    };
    const model = try sf.Model.load(gpa, asF32(wbytes));
    var m16 = model;
    var m8 = model;
    m16.win = model.win; // shallow; conv weights must be private copies:
    inline for (.{ &m16, &m8 }) |mm| {
        for (&mm.conv) |*cv| {
            cv.w = try gpa.dupe(f32, cv.w);
        }
        mm.vc5.w = try gpa.dupe(f32, mm.vc5.w);
        mm.vc1.w = try gpa.dupe(f32, mm.vc1.w);
    }
    m16.quantise(.f16_weights);
    m8.quantise(.int8_weights);
    {
        const rin = asF32(try readAll(try std.fmt.allocPrint(gpa, "{s}/models/dl_swiftf0/ref_in.f32", .{root})));
        const rout = asF32(try readAll(try std.fmt.allocPrint(gpa, "{s}/models/dl_swiftf0/ref_out.f32", .{root})));
        const o = try sf.detectOpt(gpa, &model, rin, false);
        const T = o.pitch.len;
        var mp: f64 = 0;
        var mc: f64 = 0;
        var agree: usize = 0;
        for (0..T) |t| {
            const rc = rout[T + t];
            mc = @max(mc, @abs(o.conf[t] - rc));
            if (rc >= 0.5) mp = @max(mp, @abs(cents(o.pitch[t], rout[t])));
            if ((o.conf[t] >= 0.5) == (rc >= 0.5)) agree += 1;
        }
        const ol = try sf.detectLookahead(gpa, &model, rin, 7);
        var ml: f64 = 0;
        for (0..T) |t| if (rout[T + t] >= 0.5) {
            ml = @max(ml, @abs(cents(ol.pitch[t], o.pitch[t])));
        };
        say("## Validation\n\nZig SwiftF0 vs ONNX Runtime 1.32 on a 16 kHz test signal ({d} frames): max pitch difference {d:.4} c on voiced frames, max confidence difference {d:.5} (silence gate off, as in the ORT reference), voicing agreement {d}/{d}. Windowed look-ahead path at k = 7 vs batch: max {d:.4} c.\n\n", .{ T, mp, mc, agree, T, ml });
        const ot = readAll(try std.fmt.allocPrint(gpa, "{s}/models/dl_swiftf0/ort_timing.txt", .{root})) catch "";
        say("ONNX Runtime timing (same model, Python, 1 thread):\n\n```\n{s}```\n\n", .{ot});
    }

    // ---- E1
    say("## E1 Detection on the synthetic singer (exact ground truth)\n\nFrames within 15 ms of a voicing change are skipped. look = median ms from a frame's centre until its result exists (input side). VR voiced recall, VFA voicing false alarm, RPA/RCA raw pitch/chroma accuracy (50 c), GPE gross pitch error (> 20 %, of frames voiced in both), VDE voicing decision error (misses + false alarms over all frames), p95 = 95th percentile |cents| of RPA-correct frames. CPU = % of one core for that detector on this file, mono.\n\n", .{});
    var songs: [cases.len]sg.Song = undefined;
    var pys: [cases.len]PyinOut = undefined;
    var swf: [cases.len][]Fr = undefined; // full look-ahead
    var sw0: [cases.len][]Fr = undefined; // k = 0
    var lag4: [cases.len][]Fr = undefined;
    const summary = try gpa.alloc([8]Met, cases.len);
    for (cases, 0..) |cs, ci| {
        const s = try sg.synth(cs.evs, cs.st);
        songs[ci] = s;
        const secs = @as(f64, @floatFromInt(s.x.len)) / FS;
        say("### {s} ({d:.1} s)\n\n| detector | look ms | VR % | VFA % | RPA % | RCA % | GPE % | VDE % | p95 c | CPU % |\n|---|---|---|---|---|---|---|---|---|---|\n", .{ cs.name, secs });
        const po = try runPyin(s.x);
        pys[ci] = po;
        const cpu_py = po.ms / (secs * 1000) * 100;
        const m_rt = try evalDet(po.rt, &s);
        row("pYIN realtime (M5)", m_rt, cpu_py);
        const l0 = try fixedLag(po.det, po.recs, .{ .lag = 0 });
        row("  fixed-lag L=0 (check = realtime)", try evalDet(l0, &s), null);
        var m_l: [3]Met = undefined;
        for ([_]usize{ 2, 4, 8 }, 0..) |L, li| {
            const t0 = now();
            const fl = try fixedLag(po.det, po.recs, .{ .lag = L });
            const ms = msSince(t0);
            if (L == 4) lag4[ci] = fl;
            m_l[li] = try evalDet(fl, &s);
            const nm = try std.fmt.allocPrint(gpa, "pYIN fixed-lag L={d} (+{d:.1} ms)", .{ L, @as(f64, @floatFromInt(L * 256)) / 48 });
            row(nm, m_l[li], cpu_py + ms / (secs * 1000) * 100);
        }
        const flt = try fixedLag(po.det, po.recs, .{ .lag = 4, .vthr = 0.25 });
        row("pYIN fixed-lag L=4, voiced if P > 0.25", try evalDet(flt, &s), null);
        const m_off = try evalDet(try fixedLag(po.det, po.recs, .{ .lag = 0, .offline = true }), &s);
        row("pYIN offline smoothing (whole file)", m_off, null);

        // SwiftF0
        const t0 = now();
        const x16 = try sf.decimate3(gpa, s.x);
        const ms_dec = msSince(t0);
        const t1 = now();
        const ofull = try sf.detect(gpa, &model, x16);
        const ms_net = msSince(t1);
        const cpu_sw = (ms_dec + ms_net) / (secs * 1000) * 100;
        swf[ci] = try swiftFrames(ofull, 7 * 256 + 1024, 0.5);
        const m_sw = try evalDet(swf[ci], &s);
        row("SwiftF0 full look-ahead (Zig, f32)", m_sw, cpu_sw);
        var m_k: [3]Met = undefined;
        for ([_]usize{ 3, 1, 0 }, 0..) |k, ki| {
            const o = try sf.detectLookahead(gpa, &model, x16, k);
            const fr = try swiftFrames(o, k * 256 + 1024, 0.5);
            if (k == 0) sw0[ci] = fr;
            m_k[ki] = try evalDet(fr, &s);
            const nm = try std.fmt.allocPrint(gpa, "SwiftF0 look-ahead k={d} frames", .{k});
            row(nm, m_k[ki], null);
        }
        row("hybrid: SwiftF0 k=0 voicing + pYIN fine pitch", try evalDet(try hybrid(po.rt, po.recs, sw0[ci]), &s), null);
        row("SwiftF0 full, f16 weights", try evalDet(try swiftFrames(try sf.detect(gpa, &m16, x16), 7 * 256 + 1024, 0.5), &s), null);
        row("SwiftF0 full, int8 weights (per-channel)", try evalDet(try swiftFrames(try sf.detect(gpa, &m8, x16), 7 * 256 + 1024, 0.5), &s), null);
        say("\n", .{});
        summary[ci] = .{ m_rt, m_l[1], m_l[2], m_off, m_sw, m_k[0], m_k[2], m_k[1] };
    }

    // compact summary
    say("### E1 summary: RPA % / VDE % per case\n\n| case | pYIN RT | fixed-lag L=4 | fixed-lag L=8 | pYIN offline | SwiftF0 full | SwiftF0 k=3 | SwiftF0 k=0 |\n|---|---|---|---|---|---|---|---|\n", .{});
    for (cases, 0..) |cs, ci| {
        const m = summary[ci];
        say("| {s} | {d:.1} / {d:.1} | {d:.1} / {d:.1} | {d:.1} / {d:.1} | {d:.1} / {d:.1} | {d:.1} / {d:.1} | {d:.1} / {d:.1} | {d:.1} / {d:.1} |\n", .{ cs.name, m[0].rpa, m[0].vde, m[1].rpa, m[1].vde, m[2].rpa, m[2].vde, m[3].rpa, m[3].vde, m[4].rpa, m[4].vde, m[5].rpa, m[5].vde, m[6].rpa, m[6].vde });
    }

    // ---- E2 prediction
    say("\n## E2 Predictive pitch continuation (latency hiding)\n\nFor each voiced detector frame, predict the pitch h ms after its centre from that frame and earlier ones in the same voiced run; error = |cents| vs truth there. Only frames the detector got right (< 50 c) count, so this isolates prediction. A hard-tune device that runs h ms ahead of its detector leaves exactly this residual. Cells: median / p95 c / % within 10 c. Synthetic singer cases: male clean + female runs clean.\n\n| detector | h ms | hold | linear 3 | linear 6 | linear 12 | damped trend |\n|---|---|---|---|---|---|---|\n", .{});
    for ([_]struct { name: []const u8, which: u8 }{ .{ .name = "pYIN RT (hop 5.3 ms)", .which = 0 }, .{ .name = "SwiftF0 (hop 16 ms)", .which = 1 } }) |dt| {
        for ([_]f64{ 5, 10, 17, 33, 64 }) |h| {
            say("| {s} | {d:.0} |", .{ dt.name, h });
            for ([_]Pred{ .hold, .lin3, .lin6, .lin12, .damped }) |p| {
                var med: f64 = 0;
                var p95: f64 = 0;
                var in10: f64 = 0;
                for ([_]usize{ 0, 4 }) |ci| {
                    const frs = if (dt.which == 0) pys[ci].rt else swf[ci];
                    const r = try predErr(frs, &songs[ci], h, p);
                    med += r.med / 2;
                    p95 += r.p95 / 2;
                    in10 += r.in10 / 2;
                }
                say(" {d:.1} / {d:.0} / {d:.0} |", .{ med, p95, in10 });
            }
            say("\n", .{});
        }
    }

    // ---- E3 isotonic calibration
    say("\n## E3 Isotonic voicing calibration (the Freenet router's estimator, applied to voicing)\n\nPAV isotonic regression of truth-voiced (0/1) on the detector's own score, fitted on the training cases, applied on the test case; voiced when the calibrated probability ≥ 0.5. Score = P(voiced) of fixed-lag pYIN L=4, or SwiftF0 k=0 confidence.\n\n| score | train | test | VDE % raw | VDE % calibrated | VR % raw → cal | VFA % raw → cal |\n|---|---|---|---|---|---|---|\n", .{});
    for ([_]u8{ 0, 1 }) |which| {
        for ([_][2]usize{ .{ 3, 5 }, .{ 5, 3 }, .{ 1, 3 } }) |tt| {
            var xs: std.ArrayList(f64) = .empty;
            var ys: std.ArrayList(f64) = .empty;
            const tr = tt[0];
            const te = tt[1];
            const ftr = if (which == 0) lag4[tr] else sw0[tr];
            const fte = if (which == 0) lag4[te] else sw0[te];
            try labels(ftr, &songs[tr], &xs, &ys);
            const iso = try pav(xs.items, ys.items);
            const cal = try gpa.dupe(Fr, fte);
            for (cal) |*f| {
                f.voiced = isoEval(iso, f.p) >= 0.5;
            }
            // unvoiced frames carry the previous pitch in SwiftF0/fixed-lag paths only when voiced; refill f0 for newly voiced frames
            const swo = if (which == 1) true else false;
            _ = swo;
            const a = try evalDet(fte, &songs[te]);
            const b = try evalDet(cal, &songs[te]);
            say("| {s} | {s} | {s} | {d:.1} | {d:.1} | {d:.1} → {d:.1} | {d:.1} → {d:.1} |\n", .{ if (which == 0) "pYIN L=4 P(voiced)" else "SwiftF0 k=0 conf", cases[tr].name, cases[te].name, a.vde, b.vde, a.vr, b.vr, a.vfa, b.vfa });
        }
    }

    // ---- E4 TTS voices
    say("\n## E4 Local TTS voices (no ground truth)\n\nReference = pYIN offline smoothing. Agreement = both voiced and within 50 c, % of reference-voiced frames (frames matched by nearest centre). Glitches = consecutive voiced frames > 700 c apart, per minute.\n\n| file | s | pYIN RT agree % | fixed-lag L=4 agree % | SwiftF0 full agree % | SwiftF0 k=0 agree % | glitches/min RT / L=4 / SwiftF0 |\n|---|---|---|---|---|---|---|\n", .{});
    const files = [_][]const u8{ "speech_f", "speech_m", "speech_fred", "sung_cellos", "sung_goodnews" };
    for (files) |fname| {
        const path = try std.fmt.allocPrint(gpa, "{s}/fixtures/{s}.wav", .{ root, fname });
        const bytes = readAll(path) catch {
            say("| {s} | (missing: run gen_fixtures.sh) | | | | | |\n", .{fname});
            continue;
        };
        const au = try wav.read(gpa, bytes);
        const x = au.channels[0];
        const secs = @as(f64, @floatFromInt(x.len)) / FS;
        const po = try runPyin(x);
        const ref = try fixedLag(po.det, po.recs, .{ .lag = 0, .offline = true });
        const l4 = try fixedLag(po.det, po.recs, .{ .lag = 4 });
        const x16 = try sf.decimate3(gpa, x);
        const fw = try swiftFrames(try sf.detect(gpa, &model, x16), 7 * 256 + 1024, 0.5);
        const f0k = try swiftFrames(try sf.detectLookahead(gpa, &model, x16, 0), 1024, 0.5);
        const A = struct {
            fn agree(r: []const Fr, o: []const Fr) f64 {
                var tot: usize = 0;
                var ok: usize = 0;
                var j: usize = 0;
                for (r) |a| {
                    if (!a.voiced) continue;
                    while (j + 1 < o.len and @abs(o[j + 1].center - a.center) <= @abs(o[j].center - a.center)) j += 1;
                    tot += 1;
                    if (o[j].voiced and @abs(cents(a.f0, o[j].f0)) < 50) ok += 1;
                }
                return 100 * @as(f64, @floatFromInt(ok)) / @as(f64, @floatFromInt(@max(tot, 1)));
            }
            fn glitches(f: []const Fr, minutes: f64) f64 {
                var g: usize = 0;
                for (1..f.len) |i| {
                    if (f[i].voiced and f[i - 1].voiced and @abs(cents(f[i].f0, f[i - 1].f0)) > 700) g += 1;
                }
                return @as(f64, @floatFromInt(g)) / minutes;
            }
        };
        say("| {s} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.1} / {d:.1} / {d:.1} |\n", .{ fname, secs, A.agree(ref, po.rt), A.agree(ref, l4), A.agree(ref, fw), A.agree(ref, f0k), A.glitches(po.rt, secs / 60), A.glitches(l4, secs / 60), A.glitches(fw, secs / 60) });
    }

    // ---- CPU micro-benchmark: SwiftF0 per frame
    {
        const secs = 10.0;
        const n: usize = @intFromFloat(secs * 16000);
        const x = try gpa.alloc(f32, n);
        var prng = std.Random.DefaultPrng.init(5);
        for (x, 0..) |*v, i| v.* = 0.3 * @sin(@as(f32, @floatFromInt(i)) * 0.1) + 0.01 * prng.random().floatNorm(f32);
        const t0 = now();
        const feat = try sf.features(gpa, &model, x);
        const ms_f = msSince(t0);
        const T = feat.len / (3 * sf.NB);
        var net = try sf.Net.init(gpa, T);
        const p = try gpa.alloc(f32, T);
        const c = try gpa.alloc(f32, T);
        const t1 = now();
        net.run(&model, feat, T, p, c);
        const ms_n = msSince(t1);
        say("\n## CPU\n\nSwiftF0 in Zig, 10 s at 16 kHz ({d} frames): features (3 FFTs + band matrices) {d:.1} ms, network {d:.1} ms → {d:.3} % of one core; per frame {d:.1} µs features + {d:.1} µs network (budget per 16 ms hop: 16000 µs). The decimator (97-tap FIR, unoptimised) is counted in E1's CPU column. A cached streaming implementation does the same arithmetic per frame (each layer computes one new column), so this is the per-voice streaming cost too.\n", .{ T, ms_f, ms_n, (ms_f + ms_n) / (secs * 1000) * 100, ms_f * 1000 / @as(f64, @floatFromInt(T)), ms_n * 1000 / @as(f64, @floatFromInt(T)) });
    }

    const rp = try std.fmt.allocPrint(gpa, "{s}/results.md", .{root});
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = rp, .data = out.items });
}
