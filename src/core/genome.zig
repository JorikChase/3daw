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

/// The genome the params describe (specimen A, B, morph, mutate).
pub fn genomeOf(p: *const [F.max_params]f32, morph_add: f32) Genome {
    const sa: u32 = @intFromFloat(@round(p[F.specimen.seed_a]));
    const sb: u32 = @intFromFloat(@round(p[F.specimen.seed_b]));
    const a = Genome.fromSeed(sa);
    const b = Genome.fromSeed(sb);
    var g = Genome.mix(&a, &b, std.math.clamp(p[F.specimen.morph] + morph_add, 0, 1));
    g.mutate((@as(u64, sa) << 32) | sb, p[F.specimen.mutate]);
    return g;
}

