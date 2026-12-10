//! Metronome (docs/live-workflow.md; Live's O key): a click on every beat while the transport
//! plays, the downbeat of each bar higher. Realtime-safe: no allocation, no locks; the UI thread
//! only writes the two atomics. Beats come from the timeline position of each render segment, so
//! loop wraps and locates stay on the grid (a click is never late by a block).
//! Only the live engine's renderer clicks: exports use their own renderer (metronome off).
const std = @import("std");

pub const Metronome = struct {
    on: std.atomic.Value(bool) = .init(false),
    /// Linear gain, stored as f32 bits.
    gain_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 0.5))),
    /// The click sounding now: samples played, frequency (0 = none).
    t: u32 = 0,
    freq: f32 = 0,

    pub const click_ms: f64 = 40;
    pub const hi_hz: f32 = 1760; // bar
    pub const lo_hz: f32 = 1320; // beat

    pub fn setOn(m: *Metronome, on: bool) void {
        m.on.store(on, .release);
    }
    pub fn setGain(m: *Metronome, g: f32) void {
        m.gain_bits.store(@bitCast(std.math.clamp(g, 0, 2)), .release);
    }
    pub fn gain(m: *const Metronome) f32 {
        return @bitCast(m.gain_bits.load(.acquire));
    }

    /// Mix clicks into `out_l/out_r`, whose first sample is timeline sample `pos`.
    pub fn mix(m: *Metronome, bpm: f64, sr: f64, bpb: u8, pos: i64, out_l: []f32, out_r: []f32) void {
        if (!m.on.load(.acquire)) {
            m.freq = 0;
            return;
        }
        if (!(bpm > 0) or !(sr > 0)) return;
        const g = m.gain();
        const spb = sr * 60.0 / bpm; // samples per beat
        const len: u32 = @intFromFloat(sr * click_ms / 1000);
        const n = out_l.len;
        // the next beat at or after `pos`
        var k: i64 = @intFromFloat(@ceil(@as(f64, @floatFromInt(pos)) / spb));
        var next: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(k)) * spb));
        if (next < pos) {
            k += 1;
            next = @intFromFloat(@round(@as(f64, @floatFromInt(k)) * spb));
        }
        const tau = sr * 0.008; // decay constant (8 ms)
        for (0..n) |i| {
            const s = pos + @as(i64, @intCast(i));
            if (s == next) {
                m.t = 0;
                m.freq = if (@mod(k, @max(1, @as(i64, bpb))) == 0) hi_hz else lo_hz;
                k += 1;
                next = @intFromFloat(@round(@as(f64, @floatFromInt(k)) * spb));
            }
            if (m.freq == 0 or m.t >= len) continue;
            const tt: f64 = @floatFromInt(m.t);
            const v: f32 = @floatCast(@sin(2 * std.math.pi * @as(f64, m.freq) * tt / sr) * @exp(-tt / tau));
            out_l[i] += v * g;
            out_r[i] += v * g;
            m.t += 1;
        }
    }
};

const testing = std.testing;

test "metronome: clicks on the beats (bar higher), silent when off, continues across blocks" {
    var m: Metronome = .{};
    const sr = 48_000.0;
    var l: [48_000 * 2]f32 = @splat(0);
    var r: [48_000 * 2]f32 = @splat(0);
    m.mix(120, sr, 4, 0, &l, &r); // off
    for (l) |x| try testing.expectEqual(@as(f32, 0), x);
    m.setOn(true);
    m.setGain(1);
    // render 2 s (4 beats at 120 BPM) in 512-sample blocks starting at timeline sample 100
    var pos: i64 = 100;
    var off: usize = 0;
    while (off < l.len) : (off += 512) {
        const n = @min(512, l.len - off);
        m.mix(120, sr, 4, pos, l[off..][0..n], r[off..][0..n]);
        pos += @intCast(n);
    }
    // beats at timeline 24000, 48000, 72000 → buffer 23900, 47900, 71900; nothing between
    const energy = struct {
        fn f(x: []const f32) f32 {
            var e: f32 = 0;
            for (x) |v| e += v * v;
            return e;
        }
    }.f;
    try testing.expect(energy(l[0..23_900]) < 1e-9);
    try testing.expect(energy(l[23_900..][0..1920]) > 1);
    try testing.expect(energy(l[23_900 + 2000 .. 47_900]) < 1e-9);
    try testing.expect(energy(l[47_900..][0..1920]) > 1);
    try testing.expect(energy(l[71_900..][0..1920]) > 1);
    // beat 4 (timeline 96000) is the next bar's downbeat: outside this buffer
    try testing.expectEqualSlices(f32, &l, &r);
}

test "metronome: the bar's first beat is the high click" {
    var m: Metronome = .{};
    m.setOn(true);
    var l: [64]f32 = @splat(0);
    var r: [64]f32 = @splat(0);
    m.mix(120, 48_000, 4, 0, &l, &r);
    try testing.expectEqual(Metronome.hi_hz, m.freq);
    var l2: [64]f32 = @splat(0);
    var r2: [64]f32 = @splat(0);
    m.mix(120, 48_000, 4, 24_000, &l2, &r2);
    try testing.expectEqual(Metronome.lo_hz, m.freq);
}
