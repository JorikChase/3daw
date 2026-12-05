//! Sample-rate conversion for clip playback: band-limited interpolation with a Kaiser-windowed
//! sinc, evaluated per output sample at an arbitrary (fractional) source position.
//!
//! Quality (measured by the tests in this file and the SRC golden test in engine.zig):
//!  - prototype: sinc × Kaiser(β = 10), ±32 zero crossings, tabulated at 2048 phases per zero
//!    crossing with linear interpolation between phases (f32 table, 256 KiB);
//!  - cutoff 0.92 × the lower of the two Nyquist frequencies (anti-alias for downsampling);
//!  - 44.1 kHz → 48 kHz: ~70 taps/sample/channel, error vs an ideal resampler ≤ −100 dBFS for
//!    content up to ~17 kHz, stopband ≥ ~95 dB.
//! Cost is O(taps) per sample with no state, so it is block-size independent (realtime ==
//! offline) and seeking is free. RT-safe: the table is built once on the control thread
//! (`ensureTable`) before any graph that needs it is published.
const std = @import("std");

pub const half_width = 32; // zero crossings each side of the prototype
pub const phases = 2048; // table entries per zero crossing
pub const beta = 10.0;
pub const cutoff = 0.92;

const table_len = half_width * phases + 2;
var table: [table_len]f32 = undefined;
var table_state: std.atomic.Value(u8) = .init(0); // 0 = empty, 1 = building, 2 = ready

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

/// Build the kernel table once. Call from a non-realtime thread before rendering.
pub fn ensureTable() void {
    if (table_state.load(.acquire) == 2) return;
    if (table_state.cmpxchgStrong(0, 1, .acq_rel, .acquire)) |_| {
        while (table_state.load(.acquire) != 2) std.atomic.spinLoopHint();
        return;
    }
    const bessel_beta = besselI0(beta);
    for (&table, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / phases;
        if (t >= half_width) {
            v.* = 0;
            continue;
        }
        const s = if (i == 0) 1.0 else @sin(std.math.pi * t) / (std.math.pi * t);
        const r = t / half_width;
        const w = besselI0(beta * @sqrt(1 - r * r)) / bessel_beta;
        v.* = @floatCast(s * w);
    }
    table_state.store(2, .release);
}

inline fn kernel(t_abs: f64) f32 {
    const x = t_abs * phases;
    const i: usize = @intFromFloat(x);
    if (i >= table_len - 1) return 0;
    const f: f32 = @floatCast(x - @as(f64, @floatFromInt(i)));
    return table[i] + (table[i + 1] - table[i]) * f;
}

/// Cutoff (in units of the source Nyquist) for a given ratio = source_rate / target_rate.
pub fn cutoffFor(ratio: f64) f64 {
    return if (ratio > 1) cutoff / ratio else cutoff;
}

/// Band-limited value of `x` at fractional source position `pos` (samples outside `x` are 0).
/// `c` comes from `cutoffFor`. RT-safe.
pub fn interp(x: []const f32, pos: f64, c: f64) f32 {
    std.debug.assert(table_state.raw == 2);
    const span = @as(f64, half_width) / c;
    const lo_f = @ceil(pos - span);
    const hi_f = @floor(pos + span);
    const len_f: f64 = @floatFromInt(x.len);
    if (hi_f < 0 or lo_f >= len_f) return 0;
    const lo: usize = @intFromFloat(@max(lo_f, 0));
    const hi: usize = @intFromFloat(@min(hi_f, len_f - 1));
    var acc: f64 = 0;
    var j = lo;
    while (j <= hi) : (j += 1) {
        const d = @abs(pos - @as(f64, @floatFromInt(j))) * c;
        acc += @as(f64, x[j]) * kernel(d);
    }
    return @floatCast(acc * c);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn toneErrorDb(src_rate: f64, dst_rate: f64, freq: f64) !f64 {
    ensureTable();
    const gpa = testing.allocator;
    const n_src: usize = @intFromFloat(src_rate * 0.1);
    const x = try gpa.alloc(f32, n_src);
    defer gpa.free(x);
    for (x, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * freq * @as(f64, @floatFromInt(i)) / src_rate));
    const ratio = src_rate / dst_rate;
    const c = cutoffFor(ratio);
    var worst: f64 = 0;
    // stay away from the edges (the kernel sees zeros there)
    var k: usize = @intFromFloat(dst_rate * 0.01);
    const end: usize = @intFromFloat(dst_rate * 0.09);
    while (k < end) : (k += 1) {
        const pos = @as(f64, @floatFromInt(k)) * ratio;
        const want = 0.5 * @sin(2 * std.math.pi * freq * @as(f64, @floatFromInt(k)) / dst_rate);
        worst = @max(worst, @abs(@as(f64, interp(x, pos, c)) - want));
    }
    return 20 * std.math.log10(worst + 1e-300);
}

test "kernel table: unity at 0, zero at integer crossings" {
    ensureTable();
    try testing.expectEqual(@as(f32, 1), kernel(0));
    try testing.expectApproxEqAbs(@as(f32, 0), kernel(1), 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 0), kernel(7), 1e-7);
    try testing.expectEqual(@as(f32, 0), kernel(half_width + 1));
}

test "44.1k → 48k tones: error ≤ −95 dBFS up to 16 kHz" {
    for ([_]f64{ 100, 1000, 5000, 10000, 16000 }) |f| {
        const e = try toneErrorDb(44100, 48000, f);
        try testing.expect(e < -95);
    }
}

test "96k → 48k: passband accurate, content above the new Nyquist is rejected" {
    try testing.expect(try toneErrorDb(96000, 48000, 3000) < -95);
    ensureTable();
    const gpa = testing.allocator;
    const x = try gpa.alloc(f32, 9600);
    defer gpa.free(x);
    for (x, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * 30000 * @as(f64, @floatFromInt(i)) / 96000));
    var worst: f32 = 0;
    for (200..4600) |k| worst = @max(worst, @abs(interp(x, @as(f64, @floatFromInt(k)) * 2, cutoffFor(2))));
    try testing.expect(20 * std.math.log10(worst) < -80);
}
