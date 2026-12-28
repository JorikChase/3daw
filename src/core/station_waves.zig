//! The Synth Station's own wavetables (D194): computed, not sampled, so nothing third-party ships.
//! Additive: every frame is a list of harmonics up to `max_h`, so the engine's band-limited
//! playback starts from clean spectra. Used by the engine (control thread) and the panel's view.
const std = @import("std");

pub const size = 1024;
pub const frames = 32;
const max_h = 256;

pub const names = [_][]const u8{
    "Saw to Square", "Harmonic Climb", "Vowels",       "Pulse Width",  "Sync Sweep",  "Drawbars",
    "Glass Bell",    "Folded Sine",    "Comb Spectrum", "Odd to Even", "Noise Bands", "Hollow Reed",
};

fn sinc(x: f32) f32 {
    return if (@abs(x) < 1e-5) 1 else @sin(std.math.pi * x) / (std.math.pi * x);
}
fn hash(a: u32) f32 {
    var x = a *% 0x9E3779B1 ^ 0x5F356495;
    x = (x ^ (x >> 15)) *% 0x85EBCA6B;
    x ^= x >> 13;
    return @as(f32, @floatFromInt(x & 0xFFFF)) / 65535.0;
}
fn bump(x: f32, c: f32, w: f32) f32 {
    const d = (x - c) / w;
    return @exp(-d * d);
}

/// Sine and cosine amplitude of harmonic `h` (1..) in table `t` at morph `m` (0..1).
fn harmonic(t: usize, m: f32, h: usize) [2]f32 {
    const n: f32 = @floatFromInt(h);
    const odd = h % 2 == 1;
    return switch (t) {
        0 => .{ (if (odd) @as(f32, 1) else 1 - m) / n, 0 },
        1 => blk: { // partials enter one after another
            const top = 1 + m * m * 63;
            break :blk .{ std.math.clamp(top - n + 1, 0, 1) / std.math.pow(f32, n, 0.75), 0 };
        },
        2 => blk: { // three moving resonances over a 110 Hz voice: a e i o u
            const F = [5][3]f32{ .{ 730, 1090, 2440 }, .{ 530, 1840, 2480 }, .{ 270, 2290, 3010 }, .{ 570, 840, 2410 }, .{ 300, 870, 2240 } };
            const x = m * 4;
            const i: usize = @intFromFloat(@min(3, x));
            const f = x - @as(f32, @floatFromInt(i));
            var a: f32 = 0.04 / n;
            for (0..3) |k| {
                const c = F[i][k] + (F[i + 1][k] - F[i][k]) * f;
                a += bump(n * 110, c, 90 + 40 * @as(f32, @floatFromInt(k))) / @as(f32, @floatFromInt(1 + k));
            }
            break :blk .{ a, 0 };
        },
        3 => blk: { // pulse of width 50 % … 4 %
            const w = 0.5 - 0.46 * m;
            break :blk .{ 0, 2 * w * sinc(n * w) };
        },
        4 => blk: { // a resonant saw whose peak climbs, like hard sync
            const c = 1 + m * 23;
            break :blk .{ (0.35 / n) + bump(n, c, 1 + c * 0.12) * 0.9 / @sqrt(c) + 0.3 * bump(n, 2 * c, 1 + c * 0.2) / @sqrt(c), 0 };
        },
        5 => blk: { // nine pipes, registered from flute to full
            const pipes = [_]usize{ 1, 2, 3, 4, 6, 8, 10, 12, 16 };
            var a: f32 = 0;
            for (pipes, 0..) |q, k| if (q == h) {
                a = std.math.clamp(1 + m * 8 - @as(f32, @floatFromInt(k)), 0, 1) * (1 - 0.06 * @as(f32, @floatFromInt(k)));
            };
            break :blk .{ a, 0 };
        },
        6 => blk: { // sparse high partials that brighten
            const set = [_]usize{ 1, 3, 7, 12, 19, 28, 37, 51 };
            var a: f32 = 0;
            for (set, 0..) |q, k| if (q == h) {
                a = @exp(-@as(f32, @floatFromInt(k)) * (1.6 - 1.35 * m));
            };
            break :blk .{ a, 0 };
        },
        7 => .{ if (odd) bessel(h, 0.3 + m * 14) else 0, 0 }, // sin(b · sin x): a wavefolder
        8 => .{ (0.5 + 0.5 * @cos(std.math.tau * n * (0.02 + 0.23 * m))) / n, 0 },
        9 => .{ (if (odd) 1 - m else m) / @sqrt(n) * @exp(-n / 40), if (h == 1) 0.3 else 0 },
        10 => blk: { // random phases inside a band that opens
            const lo = 1 + m * 20;
            const a = bump(@log2(n), @log2(lo + 1), 0.6 + m) / @sqrt(n) + (if (h == 1) @as(f32, 0.4) else 0);
            const ph = hash(@intCast(h)) * std.math.tau;
            break :blk .{ a * @cos(ph), a * @sin(ph) };
        },
        else => blk: { // clarinet-like: odd partials, a register break
            const a = (if (odd) @as(f32, 1) else 0.12 + 0.3 * m) / std.math.pow(f32, n, 1.1 + 0.9 * (1 - m));
            break :blk .{ a * (1 + 1.5 * bump(n, 5 + 8 * m, 2.5)), 0 };
        },
    };
}

/// J_n(b) by its integral, 64 steps (exact enough for n + b < 60).
fn bessel(h: usize, b: f32) f32 {
    if (h > 48) return 0;
    var a: f32 = 0;
    for (0..64) |i| {
        const x = (@as(f32, @floatFromInt(i)) + 0.5) * std.math.pi / 64;
        a += @cos(@as(f32, @floatFromInt(h)) * x - b * @sin(x));
    }
    return a / 64;
}

/// One frame of table `t` at morph `m`, peak 0.9; `out.len` a power of two up to `size`.
pub fn frame(t: usize, m: f32, out: []f32) void {
    @memset(out, 0);
    const top = @min(max_h, out.len / 2 - 1);
    var peak: f32 = 1e-6;
    for (1..top + 1) |h| {
        const a = harmonic(t, m, h);
        if (@abs(a[0]) + @abs(a[1]) < 1e-5) continue;
        // a rotating phasor: no sine per sample
        const w: f64 = std.math.tau * @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(out.len));
        const cr = @cos(w);
        const ci = @sin(w);
        var re: f64 = 1;
        var im: f64 = 0;
        for (out) |*x| {
            x.* += @floatCast(a[0] * im + a[1] * re);
            const r = re * cr - im * ci;
            im = re * ci + im * cr;
            re = r;
        }
    }
    for (out) |x| peak = @max(peak, @abs(x));
    for (out) |*x| x.* *= 0.9 / peak;
}

/// All frames of table `t`, one after another. Caller frees.
pub fn build(gpa: std.mem.Allocator, t: usize) ![]f32 {
    const d = try gpa.alloc(f32, size * frames);
    for (0..frames) |i| frame(@min(t, names.len - 1), @as(f32, @floatFromInt(i)) / (frames - 1), d[i * size ..][0..size]);
    return d;
}

test "station wavetables: every frame is level, free of DC and different along the morph" {
    var a: [256]f32 = undefined;
    var b: [256]f32 = undefined;
    for (0..names.len) |t| {
        frame(t, 0, &a);
        frame(t, 1, &b);
        var dc: f32 = 0;
        var diff: f32 = 0;
        var pk: f32 = 0;
        for (a, b) |x, y| {
            dc += x;
            diff += @abs(x - y);
            pk = @max(pk, @abs(x));
        }
        try std.testing.expectApproxEqAbs(@as(f32, 0.9), pk, 1e-3);
        try std.testing.expect(@abs(dc / 256) < 1e-3);
        try std.testing.expect(diff / 256 > 0.02);
    }
}
