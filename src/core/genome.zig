//! The specimen synth's genome (docs/instruments.md): what a seed decides about the sound.
//! Pure maths shared by the DSP (src/dsp/inst.zig) and the UI (specimen orbs draw the real
//! harmonic frames).
const std = @import("std");
const F = @import("fx.zig");

pub const n_harm = 16;

fn hash(x: u64) u64 {
    var z = x +% 0x9E3779B97F4A7C15;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}
fn unit(h: u64) f32 {
    return @as(f32, @floatFromInt(h >> 40)) / @as(f32, @floatFromInt(@as(u64, 1) << 24));
}

/// A specimen: everything about the sound that its seed decides.
pub const Genome = struct {
    /// Two harmonic frames (the "wavetable"): Wave moves from `h0` to `h1`.
    h0: [n_harm]f32,
    h1: [n_harm]f32,
    fm_ratio: f32,
    fm_index: f32,
    noise_color: f32,
    noise: f32,
    cut_mul: f32,
    res_add: f32,
    att_mul: f32,
    dec_mul: f32,
    /// 0 sine … 1 triangle-ish LFO
    lfo_shape: f32,
    grow_rate: f32,
    drift: f32,

    pub const n_genes = 2 * n_harm + 11;

    pub fn fromSeed(seed: u32) Genome {
        var g: Genome = undefined;
        var h = hash(@as(u64, seed) *% 0x2545F4914F6CDD1D +% 7);
        const R = struct {
            fn next(x: *u64) f32 {
                x.* = hash(x.*);
                return unit(x.*);
            }
        };
        // a spectral "species": tilt, odd/even balance, a formant bump
        const tilt = 0.4 + 1.6 * R.next(&h);
        const odd = R.next(&h);
        const bump = 2 + R.next(&h) * 12;
        const bump2 = 1 + R.next(&h) * 14;
        for (0..n_harm) |k| {
            const kf: f32 = @floatFromInt(k + 1);
            const base = 1 / std.math.pow(f32, kf, tilt);
            const oe: f32 = if ((k + 1) % 2 == 0) 1 - odd * 0.9 else 1;
            const f1 = 1 + 2 * @exp(-(kf - bump) * (kf - bump) / 4);
            const f2 = 1 + 2 * @exp(-(kf - bump2) * (kf - bump2) / 3);
            g.h0[k] = base * oe * f1 * (0.6 + 0.4 * R.next(&h));
            g.h1[k] = base * (1 - oe * 0.5) * f2 * (0.3 + 0.7 * R.next(&h));
        }
        g.fm_ratio = @round((0.5 + R.next(&h) * 6) * 2) / 2;
        g.fm_index = R.next(&h) * R.next(&h) * 6;
        g.noise_color = R.next(&h);
        g.noise = R.next(&h) * R.next(&h) * 0.6;
        g.cut_mul = 0.5 + R.next(&h) * 1.5;
        g.res_add = R.next(&h) * 0.4;
        g.att_mul = 0.3 + R.next(&h) * 2;
        g.dec_mul = 0.4 + R.next(&h) * 1.6;
        g.lfo_shape = R.next(&h);
        g.grow_rate = 0.1 + R.next(&h) * 2;
        g.drift = R.next(&h) * 0.15;
        return g;
    }

    pub fn genes(g: *Genome) *[n_genes]f32 {
        return @ptrCast(g);
    }
    pub fn genesC(g: *const Genome) *const [n_genes]f32 {
        return @ptrCast(g);
    }

    /// A blended into B by `t`.
    pub fn mix(a: *const Genome, b: *const Genome, t: f32) Genome {
        var o = a.*;
        for (o.genes(), b.genesC()) |*x, y| x.* += (y - x.*) * t;
        return o;
    }

    /// Bend the genome by `amount` (0..1) along a direction fixed by `seed` (same each time).
    pub fn mutate(g: *Genome, seed: u64, amount: f32) void {
        if (amount <= 0) return;
        var h = hash(seed ^ 0x6D757461);
        for (g.genes(), 0..) |*x, i| {
            h = hash(h +% i);
            const d = unit(h) * 2 - 1;
            x.* += d * amount * (@abs(x.*) * 0.8 + 0.25);
        }
        for (&g.h0) |*x| x.* = @max(0, x.*);
        for (&g.h1) |*x| x.* = @max(0, x.*);
        g.fm_ratio = std.math.clamp(@round(g.fm_ratio * 2) / 2, 0.5, 8);
        g.fm_index = std.math.clamp(g.fm_index, 0, 8);
        g.noise = std.math.clamp(g.noise, 0, 1);
        g.noise_color = std.math.clamp(g.noise_color, 0, 1);
        g.cut_mul = std.math.clamp(g.cut_mul, 0.25, 3);
        g.res_add = std.math.clamp(g.res_add, 0, 0.6);
        g.att_mul = std.math.clamp(g.att_mul, 0.1, 4);
        g.dec_mul = std.math.clamp(g.dec_mul, 0.1, 4);
        g.lfo_shape = std.math.clamp(g.lfo_shape, 0, 1);
        g.grow_rate = std.math.clamp(g.grow_rate, 0.05, 4);
        g.drift = std.math.clamp(g.drift, 0, 0.5);
    }
};

/// The genome the params describe (specimen A, B, morph, mutate, then the D142 DNA edits).
pub fn genomeOf(p: *const [F.max_params]f32, morph_add: f32) Genome {
    const sa: u32 = @intFromFloat(@round(p[F.specimen.seed_a]));
    const sb: u32 = @intFromFloat(@round(p[F.specimen.seed_b]));
    const a = Genome.fromSeed(sa);
    const b = Genome.fromSeed(sb);
    var g = Genome.mix(&a, &b, std.math.clamp(p[F.specimen.morph] + morph_add, 0, 1));
    const locks = locksOf(p);
    const before = if (locks != 0) toDna(&g) else undefined;
    g.mutate((@as(u64, sa) << 32) | sb, p[F.specimen.mutate]);
    // locked genes do not mutate
    if (locks != 0) for (0..n_dna) |k| if (locked(locks, k)) setGene(&g, k, before[k]);
    var off: Dna = undefined;
    for (&off, 0..) |*o, k| o.* = p[F.specimen.dna0 + k];
    applyOffset(&g, &off);
    return g;
}

// ------------------------------------------------------------------ D142 Specimen Lab
//
// Clean-room (D6): the ideas of a grown, bred synth (a seed, branches that grow away from it along
// fixed directions, a guardrail on how inharmonic it may get, crossing two parents) built on this
// genome. Everything here is a pure function of the device params and, per note, of the D125 note
// seed, so live, offline, freeze and the CLAP build (D128) render the same.

/// The 12 genes the Lab edits, normalised 0..1, in three bands (progressive disclosure: a band,
/// then its genes). "Tone" tilts the harmonic frames (0.5 = as grown).
pub const DnaGene = struct { name: []const u8, band: u2, lo: f32, hi: f32, log: bool = false };
pub const dna = [_]DnaGene{
    .{ .name = "Attack", .band = 0, .lo = 0.1, .hi = 4, .log = true },
    .{ .name = "Decay", .band = 0, .lo = 0.1, .hi = 4, .log = true },
    .{ .name = "Growth Rate", .band = 0, .lo = 0.05, .hi = 4, .log = true },
    .{ .name = "LFO Shape", .band = 0, .lo = 0, .hi = 1 },
    .{ .name = "Drift", .band = 0, .lo = 0, .hi = 0.5 },
    .{ .name = "Tone", .band = 1, .lo = 0, .hi = 1 },
    .{ .name = "FM Ratio", .band = 1, .lo = 0.5, .hi = 8 },
    .{ .name = "FM Index", .band = 1, .lo = 0, .hi = 8 },
    .{ .name = "Noise", .band = 1, .lo = 0, .hi = 1 },
    .{ .name = "Noise Colour", .band = 1, .lo = 0, .hi = 1 },
    .{ .name = "Cutoff", .band = 2, .lo = 0.25, .hi = 3, .log = true },
    .{ .name = "Resonance", .band = 2, .lo = 0, .hi = 0.6 },
};
pub const n_dna = dna.len;
pub const bands = [_][]const u8{ "Envelope & Motion", "Oscillator & FM", "Filter" };
pub const tone = 5;
pub const Dna = [n_dna]f32;

fn rawGene(g: *const Genome, k: usize) f32 {
    return switch (k) {
        0 => g.att_mul,
        1 => g.dec_mul,
        2 => g.grow_rate,
        3 => g.lfo_shape,
        4 => g.drift,
        5 => 0.5,
        6 => g.fm_ratio,
        7 => g.fm_index,
        8 => g.noise,
        9 => g.noise_color,
        10 => g.cut_mul,
        11 => g.res_add,
        else => unreachable,
    };
}

/// Gene `k` of `g`, normalised 0..1 (Tone always reads 0.5: it is a relative tilt).
pub fn gene(g: *const Genome, k: usize) f32 {
    const d = dna[k];
    const x = std.math.clamp(rawGene(g, k), d.lo, d.hi);
    return if (d.log) @log(x / d.lo) / @log(d.hi / d.lo) else (x - d.lo) / (d.hi - d.lo);
}
pub fn toDna(g: *const Genome) Dna {
    var o: Dna = undefined;
    for (&o, 0..) |*x, k| x.* = gene(g, k);
    return o;
}
/// The real value of normalised gene `k` at `v`.
pub fn geneReal(k: usize, v_in: f32) f32 {
    const d = dna[k];
    const v = std.math.clamp(v_in, 0, 1);
    return if (d.log) d.lo * std.math.pow(f32, d.hi / d.lo, v) else d.lo + (d.hi - d.lo) * v;
}
/// Set gene `k` of `g` to normalised `v`. Tone tilts both harmonic frames by k^(2·(v − ½)).
pub fn setGene(g: *Genome, k: usize, v: f32) void {
    const x = geneReal(k, v);
    switch (k) {
        0 => g.att_mul = x,
        1 => g.dec_mul = x,
        2 => g.grow_rate = x,
        3 => g.lfo_shape = x,
        4 => g.drift = x,
        5 => {
            const e = 2 * (x - 0.5);
            if (e == 0) return;
            for (&g.h0, &g.h1, 0..) |*a, *b, i| {
                const m = std.math.pow(f32, @floatFromInt(i + 1), e);
                a.* *= m;
                b.* *= m;
            }
        },
        6 => g.fm_ratio = x,
        7 => g.fm_index = x,
        8 => g.noise = x,
        9 => g.noise_color = x,
        10 => g.cut_mul = x,
        11 => g.res_add = x,
        else => unreachable,
    }
}
/// Move every gene by `off` (normalised units, clamped 0..1). Genes with a 0 offset are not
/// touched at all, so a genome without edits stays bit-identical.
pub fn applyOffset(g: *Genome, off: *const Dna) void {
    for (off, 0..) |o, k| if (o != 0) setGene(g, k, std.math.clamp(gene(g, k) + o, 0, 1));
}

pub fn locksOf(p: *const [F.max_params]f32) u32 {
    return @intFromFloat(std.math.clamp(@round(p[F.specimen.locks]), 0, 4095));
}
pub fn locked(locks: u32, k: usize) bool {
    return (locks >> @intCast(k)) & 1 != 0;
}

// ---- Atonality: the guardrail

fn smoothstep(e0: f32, e1: f32, x: f32) f32 {
    const t = std.math.clamp((x - e0) / (e1 - e0), 0, 1);
    return t * t * (3 - 2 * t);
}
/// The FM ratio a genome plays at Atonality `a`: on the harmonic half-step lattice (0.5, 1,
/// 1.5 … 8) up to a = 0.15, sliding free by a = 0.85. Lattice ratios are unchanged at any `a`.
pub fn ratioAt(raw: f32, a: f32) f32 {
    const snapped = std.math.clamp(@round(raw * 2) / 2, 0.5, 8);
    return snapped + (raw - snapped) * smoothstep(0.15, 0.85, a);
}
/// A note's detune in cents at Atonality `a` (`u` = the note's own seeded 0..1 draw).
pub fn detuneCents(a: f32, u: f32) f32 {
    return a * a * 21 * (u * 2 - 1);
}
/// A note's swoop: how many semitones above its pitch it starts (`u` seeded per note).
pub fn swoopSemis(a: f32, u: f32) f32 {
    if (a <= 0) return 0;
    return 12 * std.math.log2(1 + 0.35 * a * u);
}

// ---- branches: 12 directions a note's sound grows along

pub const n_branch = 12;
pub const BranchMode = enum(u8) { off, key, velocity, key_range, layered };
pub const Dirs = [n_branch]Dna;

/// Fixed directions from the seed (each one moves every gene at once: the coupling), made mostly
/// distinct from each other (55 % of each earlier direction is removed), rms 0.49 per gene.
pub fn branchDirs(seed: u32) Dirs {
    var d: Dirs = undefined;
    var h = hash(@as(u64, seed) ^ 0x9E3779B9_0000_D142);
    for (0..n_branch) |i| {
        var v: Dna = undefined;
        for (&v) |*x| {
            h = hash(h);
            x.* = unit(h) * 2 - 1;
        }
        for (d[0..i]) |*e| {
            var dot: f32 = 0;
            var ee: f32 = 0;
            for (v, e.*) |a, b| {
                dot += a * b;
                ee += b * b;
            }
            if (ee > 0) for (&v, e.*) |*a, b| {
                a.* -= 0.55 * dot / ee * b;
            };
        }
        var n: f32 = 0;
        for (v) |a| n += a * a;
        const s = 0.49 * @sqrt(@as(f32, n_dna)) / @max(1e-6, @sqrt(n));
        for (&v) |*a| a.* *= s;
        d[i] = v;
    }
    return d;
}
/// How far branch `i` has grown at Grow All `grow` (each a fixed 0.78…1.18 share of it).
pub fn branchDist(grow: f32, i: usize) f32 {
    return std.math.clamp(grow * (0.78 + @as(f32, @floatFromInt((5 * i) % 12)) * 0.036), 0, 1);
}
/// Branch `i`'s offset from the seed at growth `dist` (locked genes stay put).
pub fn branchOffset(dirs: *const Dirs, i: usize, dist: f32, locks: u32) Dna {
    const spread = std.math.pow(f32, std.math.clamp(dist, 0, 1), 1.25) * 0.85;
    var o: Dna = undefined;
    for (&o, dirs[i], 0..) |*x, dv, k| x.* = if (locked(locks, k)) 0 else dv * spread;
    return o;
}
/// Branches ordered by growth, least first (the order is fixed by `branchDist`).
pub const by_growth = [n_branch]u8{ 0, 5, 10, 3, 8, 1, 6, 11, 4, 9, 2, 7 };
/// The branches a note plays (1, or 4 when layered).
pub fn pickBranches(mode: BranchMode, key: u8, vel: f32, out: *[4]u8) usize {
    switch (mode) {
        .off => return 0,
        .key => out[0] = key % 12,
        .velocity => out[0] = by_growth[@min(n_branch - 1, @as(usize, @intFromFloat(@max(0, vel) * n_branch)))],
        // C1 … C8 in 12 zones of 7 keys: low notes on the least grown branch
        .key_range => out[0] = by_growth[@intCast(std.math.clamp(@divFloor(@as(i32, key) - 24, 7), 0, n_branch - 1))],
        .layered => {
            for (out, 0..) |*b, j| b.* = by_growth[n_branch - 1 - j];
            return 4;
        },
    }
    return 1;
}
/// Where branch `i` sits on the Lab's ring (world units; the seed is at 0,0; C at the top).
pub fn branchPos(i: usize, dist: f32) [2]f32 {
    const ang = std.math.pi / 2.0 - @as(f32, @floatFromInt(i)) * std.math.tau / n_branch;
    const r = 0.56 + std.math.clamp(dist, 0, 1) * 1.36;
    return .{ r * @cos(ang), r * @sin(ang) };
}

// ---- stars: signal generators with a range ring

pub const StarShape = enum(u8) { sine, ticks, gate, ramp, chaos, euclid };
pub const StarTarget = enum(u8) { cutoff, fm, growth };
pub const Star = struct {
    on: bool,
    shape: StarShape,
    target: StarTarget,
    rate: f32,
    pos: [2]f32,
    range: f32,
    pulses: u8,
    steps: u8,

    pub fn of(p: *const [F.max_params]f32, k: usize) Star {
        const S = F.specimen;
        const ang = p[S.star(k, S.star_angle)] * std.math.pi / 180.0;
        const d = p[S.star(k, S.star_dist)];
        const steps: u8 = @intFromFloat(std.math.clamp(@round(p[S.star(k, S.star_steps)]), 2, 16));
        return .{
            .on = p[S.star(k, S.star_on)] >= 0.5,
            .shape = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[S.star(k, S.star_shape)]), 0, 5)))),
            .target = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[S.star(k, S.star_target)]), 0, 2)))),
            .rate = std.math.clamp(p[S.star(k, S.star_rate)], 0.05, 10),
            .pos = .{ d * @cos(ang), d * @sin(ang) },
            .range = std.math.clamp(p[S.star(k, S.star_range)], 0.35, 3.2),
            .pulses = @intFromFloat(std.math.clamp(@round(p[S.star(k, S.star_pulses)]), 1, @as(f32, @floatFromInt(steps)))),
            .steps = steps,
        };
    }

    /// Euclidean hit on step `i` (pulses spread evenly over steps, step 0 a hit).
    pub fn hit(s: Star, i: u64) bool {
        const st: u64 = s.steps;
        const k = i % st;
        return (k * s.pulses) % st < s.pulses;
    }

    /// The output 0..1 at song second `t` (a pure function of song time).
    pub fn out(s: Star, k: usize, t: f64) f32 {
        const cyc = t * s.rate;
        const n: u64 = @intFromFloat(@max(0, @floor(cyc)));
        const ph: f32 = @floatCast(cyc - @floor(cyc));
        return switch (s.shape) {
            .sine => 0.5 + 0.5 * @sin(ph * std.math.tau),
            .ticks => if (ph < 0.16) 1 - ph / 0.16 else 0,
            .gate => if (ph < 0.5) 1 else 0,
            .ramp => ph,
            .chaos => unit(hash(n *% 0x2545F4914F6CDD1D +% k)),
            // a decaying pulse on each hit step (one step per cycle)
            .euclid => if (s.hit(n)) @exp(-9.5 * ph / s.rate) else 0,
        };
    }

    /// How much of the star reaches a cell at `at` (radius 0.1): 0 outside the range ring.
    pub fn reach(s: Star, at: [2]f32) f32 {
        const dx = at[0] - s.pos[0];
        const dy = at[1] - s.pos[1];
        const d = @sqrt(dx * dx + dy * dy);
        const rr = s.range + 0.1;
        if (d > rr) return 0;
        return @max(0.32, 1 - 0.65 * d / (1.18 * rr));
    }
};

/// What the stars do to one cell at song second `t`.
pub const StarMod = struct {
    /// Octaves added to the cutoff.
    cut_oct: f32 = 0,
    /// FM index multiplier.
    fm: f32 = 1,
    /// Branch growth (or Grow, for the seed) added.
    grow: f32 = 0,
};
pub fn starMod(p: *const [F.max_params]f32, at: [2]f32, t: f64) StarMod {
    var m: StarMod = .{};
    for (0..F.specimen.n_stars) |k| {
        const s = Star.of(p, k);
        if (!s.on) continue;
        const r = s.reach(at);
        if (r == 0) continue;
        const o = s.out(k, t);
        const sig = @min(1, o * r);
        switch (s.target) {
            .cutoff => m.cut_oct += 2.2 * sig,
            .fm => m.fm *= 1 + 2 * sig,
            .growth => m.grow += (o - 0.5) * 0.55 * r,
        }
    }
    return m;
}
pub fn anyStar(p: *const [F.max_params]f32) bool {
    for (0..F.specimen.n_stars) |k| if (p[F.specimen.star(k, F.specimen.star_on)] >= 0.5) return true;
    return false;
}

// ---- routes v2 (D164 phase 2): any source to any gene
pub const RouteSrc = enum(u8) { off, star1, star2, velocity, key, pressure, modwheel, dice, branch };
/// What a note offers the routes, each 0..1 (`t` = song seconds for the stars).
pub const NoteSrc = struct { vel: f32 = 0, key: f32 = 0, press: f32 = 0, mod: f32 = 0, dice: f32 = 0, branch: f32 = 0, t: f64 = 0 };
pub const Route = struct { src: RouteSrc, gene: u8, depth: f32 };
pub fn routeOf(p: *const [F.max_params]f32, k: usize) Route {
    const S = F.specimen;
    return .{
        .src = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[S.route(k, S.route_src)]), 0, 8)))),
        .gene = @intFromFloat(std.math.clamp(@round(p[S.route(k, S.route_gene)]), 0, @as(f32, n_dna - 1))),
        .depth = std.math.clamp(p[S.route(k, S.route_depth)], -1, 1),
    };
}
/// Any route that does something (a source and a depth): without one the synth skips routing
/// entirely, so a Specimen without routes renders exactly as before.
pub fn anyRoute(p: *const [F.max_params]f32) bool {
    for (0..F.specimen.n_routes) |k| {
        const r = routeOf(p, k);
        if (r.src != .off and r.depth != 0) return true;
    }
    return false;
}
/// The DNA offset the routes give one note (locked genes never move).
pub fn routeOffset(p: *const [F.max_params]f32, ns: NoteSrc, locks: u32) Dna {
    var o: Dna = @splat(0);
    for (0..F.specimen.n_routes) |k| {
        const r = routeOf(p, k);
        if (r.src == .off or r.depth == 0 or locked(locks, r.gene)) continue;
        const v: f32 = switch (r.src) {
            .off => 0,
            .star1, .star2 => blk: {
                const si: usize = if (r.src == .star1) 0 else 1;
                const st = Star.of(p, si);
                break :blk if (st.on) st.out(si, ns.t) else 0;
            },
            .velocity => ns.vel,
            .key => ns.key,
            .pressure => ns.press,
            .modwheel => ns.mod,
            .dice => ns.dice,
            .branch => ns.branch,
        };
        o[r.gene] += r.depth * std.math.clamp(v, 0, 1);
    }
    for (&o) |*x| x.* = std.math.clamp(x.*, -1, 1);
    return o;
}

// ---- breeding

/// A child of parents `a` and `b` (normalised genes): per band, one draw picks a (42 %), b (42 %)
/// or their mean; every gene then jitters by 0.03 + 0.08 · Atonality. Locked genes keep `a`.
/// Deterministic in `seed` (the Lab seeds it from the parents' params).
pub fn breed(a: *const Dna, b: *const Dna, locks: u32, aton: f32, seed: u64) Dna {
    var h = hash(seed ^ 0x62726565_64D142);
    const jitter = 0.03 + 0.08 * std.math.clamp(aton, 0, 1);
    var pick: [bands.len]f32 = undefined;
    for (&pick) |*m| {
        h = hash(h);
        m.* = unit(h);
    }
    var c: Dna = undefined;
    for (&c, 0..) |*x, k| {
        h = hash(h);
        if (locked(locks, k)) {
            x.* = a[k];
            continue;
        }
        const m = pick[dna[k].band];
        const v = if (m < 0.42) a[k] else if (m < 0.84) b[k] else (a[k] + b[k]) / 2;
        x.* = std.math.clamp(v + (unit(h) * 2 - 1) * jitter, 0, 1);
    }
    return c;
}

pub fn seedHash(x: u64) u64 {
    return hash(x);
}

test "D164 routes: off by default, a velocity route moves its gene with velocity, locks hold" {
    var p = F.defaults(.specimen);
    try std.testing.expect(!anyRoute(&p));
    const S = F.specimen;
    p[S.route(3, S.route_src)] = @intFromEnum(RouteSrc.velocity);
    p[S.route(3, S.route_gene)] = 10;
    try std.testing.expect(!anyRoute(&p)); // depth 0 still does nothing
    p[S.route(3, S.route_depth)] = 0.5;
    try std.testing.expect(anyRoute(&p));
    const soft = routeOffset(&p, .{ .vel = 0.2 }, 0);
    const hard = routeOffset(&p, .{ .vel = 1 }, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), soft[10], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), hard[10], 1e-6);
    for (0..n_dna) |k| if (k != 10) try std.testing.expectEqual(@as(f32, 0), hard[k]);
    const held = routeOffset(&p, .{ .vel = 1 }, @as(u32, 1) << 10);
    try std.testing.expectEqual(@as(f32, 0), held[10]);
}
test "D142: DNA genes round-trip, offsets of 0 leave a genome bit-identical, Tone tilts the frames" {
    const g = Genome.fromSeed(31);
    var h = g;
    const zero: Dna = @splat(0);
    applyOffset(&h, &zero);
    try std.testing.expectEqualSlices(f32, g.genesC(), h.genesC());
    for (0..n_dna) |k| if (k != tone) {
        var x = g;
        setGene(&x, k, 0.3);
        try std.testing.expectApproxEqAbs(@as(f32, 0.3), gene(&x, k), 1e-4);
    };
    var bright = g;
    setGene(&bright, tone, 0.9);
    try std.testing.expect(bright.h0[15] / bright.h0[0] > g.h0[15] / g.h0[0]);
}

test "D142: Atonality keeps lattice ratios, snaps free ones at 0, lets them slide by 0.85" {
    try std.testing.expectEqual(@as(f32, 2.5), ratioAt(2.5, 0));
    try std.testing.expectEqual(@as(f32, 2.5), ratioAt(2.5, 1));
    try std.testing.expectEqual(@as(f32, 3), ratioAt(3.1, 0));
    try std.testing.expectEqual(@as(f32, 3), ratioAt(3.1, 0.15));
    try std.testing.expectApproxEqAbs(@as(f32, 3.1), ratioAt(3.1, 0.85), 1e-6);
    try std.testing.expectEqual(@as(f32, 0), detuneCents(0, 0.9));
    try std.testing.expectApproxEqAbs(@as(f32, 21), detuneCents(1, 1), 1e-5);
    try std.testing.expectEqual(@as(f32, 0), swoopSemis(0, 1));
}

test "D142: branch directions are fixed by the seed, distinct, and growth retraces its path" {
    const d1 = branchDirs(7);
    const d2 = branchDirs(7);
    try std.testing.expectEqualSlices(f32, &d1[3], &d2[3]);
    const d3 = branchDirs(8);
    try std.testing.expect(!std.mem.eql(f32, &d1[3], &d3[3]));
    var rms: f32 = 0;
    for (d1[0]) |x| rms += x * x;
    try std.testing.expectApproxEqAbs(@as(f32, 0.49), @sqrt(rms / n_dna), 1e-3);
    // growth: more grown = further from the seed, along the same line
    const a = branchOffset(&d1, 2, 0.3, 0);
    const b = branchOffset(&d1, 2, 0.6, 0);
    for (a, b) |x, y| try std.testing.expect(@abs(y) >= @abs(x));
    // a locked gene does not move
    const c = branchOffset(&d1, 2, 0.6, 1 << 4);
    try std.testing.expectEqual(@as(f32, 0), c[4]);
    // velocity picks least grown for soft notes, most grown for hard ones
    var out: [4]u8 = undefined;
    _ = pickBranches(.velocity, 60, 0.01, &out);
    try std.testing.expectEqual(by_growth[0], out[0]);
    _ = pickBranches(.velocity, 60, 1, &out);
    try std.testing.expectEqual(by_growth[11], out[0]);
    for (by_growth[0..11], by_growth[1..]) |x, y| try std.testing.expect(branchDist(0.5, x) <= branchDist(0.5, y));
    try std.testing.expectEqual(@as(usize, 4), pickBranches(.layered, 60, 0.5, &out));
    _ = pickBranches(.key, 61, 0.5, &out);
    try std.testing.expectEqual(@as(u8, 1), out[0]);
}

test "D142: stars reach only inside their range ring; euclid hits are spread; breeding is replayable" {
    var p = F.defaults(.specimen);
    const S = F.specimen;
    p[S.star(0, S.star_on)] = 1;
    p[S.star(0, S.star_angle)] = 90;
    p[S.star(0, S.star_dist)] = 1;
    p[S.star(0, S.star_range)] = 0.5;
    const s = Star.of(&p, 0);
    try std.testing.expect(s.reach(.{ 0, 1 }) > 0.99);
    try std.testing.expect(s.reach(.{ 0, 0.45 }) > 0);
    try std.testing.expectEqual(@as(f32, 0), s.reach(.{ 0, -1 }));
    p[S.star(0, S.star_target)] = 0;
    try std.testing.expect(starMod(&p, .{ 0, 1 }, 0.25 / s.rate).cut_oct > 2);
    try std.testing.expectEqual(@as(f32, 0), starMod(&p, .{ 0, -1 }, 0.25 / s.rate).cut_oct);
    var e = s;
    e.pulses = 3;
    e.steps = 8;
    var hits: u32 = 0;
    for (0..8) |i| hits += @intFromBool(e.hit(i));
    try std.testing.expectEqual(@as(u32, 3), hits);
    try std.testing.expect(e.hit(0));
    const a: Dna = @splat(0.2);
    const b: Dna = @splat(0.8);
    const c1 = breed(&a, &b, 0, 0.3, 99);
    const c2 = breed(&a, &b, 0, 0.3, 99);
    try std.testing.expectEqualSlices(f32, &c1, &c2);
    const c3 = breed(&a, &b, 0b1, 0.3, 99);
    try std.testing.expectEqual(@as(f32, 0.2), c3[0]);
    for (c1) |x| try std.testing.expect(x >= 0 and x <= 1);
}

