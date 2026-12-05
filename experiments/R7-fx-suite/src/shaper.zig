//! Shaper engine (D17): tempo-synced curves driving volume, pan and time-remap.
//! (Filter target is specified in the R7 report; omitted from this experiment.)
//! Realtime: no allocation in `process`; the ring buffer is sized at init.
//! Time-remap rule for realtime use: the read position may never be ahead of "now"
//! inside the window (y <= phase). Timeline lanes render from disk and drop that rule.
const std = @import("std");
const Curve = @import("curve.zig").Curve;

pub const Shaper = struct {
    fs: f64,
    bpm: f64,
    volume: ?Curve = null,
    pan: ?Curve = null,
    time: ?Curve = null,
    time_window_beats: f64 = 1,
    ring: [2][]f32,
    mask: usize,

    pub fn init(gpa: std.mem.Allocator, fs: f64, bpm: f64, max_window_beats: f64) !Shaper {
        const need: usize = @intFromFloat(@ceil(max_window_beats * fs * 60 / bpm) + 4);
        const size = std.math.ceilPowerOfTwoAssert(usize, need);
        const l = try gpa.alloc(f32, size);
        const r = try gpa.alloc(f32, size);
        @memset(l, 0);
        @memset(r, 0);
        return .{ .fs = fs, .bpm = bpm, .ring = .{ l, r }, .mask = size - 1 };
    }

    pub fn deinit(self: *Shaper, gpa: std.mem.Allocator) void {
        gpa.free(self.ring[0]);
        gpa.free(self.ring[1]);
    }

    /// `start` = transport position of left[0] in samples (sample-accurate sync).
    pub fn process(self: *Shaper, left: []f32, right: []f32, start: u64) void {
        const spb = self.fs * 60.0 / self.bpm;
        const W = self.time_window_beats * spb;
        for (left, right, 0..) |*lo, *ro, k| {
            const n: u64 = start + k;
            const nf: f64 = @floatFromInt(n);
            const ri: usize = @intCast(n & self.mask);
            self.ring[0][ri] = lo.*;
            self.ring[1][ri] = ro.*;
            var l: f64 = lo.*;
            var r: f64 = ro.*;
            const beat = nf / spb;

            if (self.time) |tc| {
                const ws = @floor(nf / W) * W;
                const p = (nf - ws) / W;
                const y = tc.eval(p * tc.length);
                const d = (nf - ws) - @min(y, p) * W; // lookback, 0..W
                const pos = nf - d;
                const base = @floor(pos);
                const fr = pos - base;
                const ia: u64 = @intFromFloat(base);
                const ib: u64 = @min(ia + 1, n);
                const a0: f64 = self.ring[0][@intCast(ia & self.mask)];
                const a1: f64 = self.ring[0][@intCast(ib & self.mask)];
                const b0: f64 = self.ring[1][@intCast(ia & self.mask)];
                const b1: f64 = self.ring[1][@intCast(ib & self.mask)];
                l = a0 + (a1 - a0) * fr;
                r = b0 + (b1 - b0) * fr;
            }
            if (self.volume) |vc| {
                const g = vc.eval(beat);
                l *= g;
                r *= g;
            }
            if (self.pan) |pc| {
                const pv = pc.eval(beat) * 2.0 - 1.0;
                const th = (pv + 1.0) * std.math.pi / 4.0;
                l *= @cos(th) * std.math.sqrt2;
                r *= @sin(th) * std.math.sqrt2;
            }
            lo.* = @floatCast(l);
            ro.* = @floatCast(r);
        }
    }
};
