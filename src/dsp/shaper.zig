//! Shaper engine (D17, R7 §7.5), M2 WS-S. One processor serves both the rack device
//! (`Device.shape`) and timeline lanes (`Lane.shape`): both are clocked by an absolute song
//! position (`processAt(song_tick_start, …)`), so a lane and a device with the same shape stay in
//! phase. A clip-pinned lane sets `anchor = clip.start` so its cycle moves with the clip.
//!
//! Curve: `core.project.Shape` breakpoints over one cycle, x/y in 0..1. `bend` belongs to the
//! segment that *ends* at the point and uses R7's exponential bend (k = 6·bend; 0 = straight).
//! The segment from the last point wraps to the first point of the next cycle. Equal x on two
//! points is a vertical step (the later point wins at that x).
//!
//! Targets (resting value at depth 0 in brackets):
//!   volume         gain = 1 − depth·(1 − y)                                    [unity]
//!   pan            pv = depth·(2y − 1), θ = (pv + 1)·π/4, L·√2·cos θ, R·√2·sin θ [unity, centre]
//!   filter_cutoff  2-pole TPT SVF low-pass, Q = 0.7071, fc = 20·1000^v Hz,
//!                  v = 1 − depth·(1 − y) (20 Hz–20 kHz log), v one-pole smoothed (τ = 1 ms),
//!                  fc clamped to 0.45·fs                                         [20 kHz LP]
//!   time           read position inside the cycle window (R7): lookback
//!                  d = depth·(p − min(y, p))·W, so the read head is never ahead of "now"
//!                  (realtime rule). Cubic (Catmull-Rom) reads from a ring buffer allocated in
//!                  `prepare`; read jumps (> 4 samples off the expected path) crossfade
//!                  linearly over `xfade_ms` (1–5 ms, default 2).                 [no delay]
//!
//! Live edits: `setShape` ramps from the old shape to the new one over `change_ms` (default 5 ms):
//! same target → the control value is blended; different targets → the two outputs are blended;
//! time→time → the new read path starts at once and the jump crossfade declicks it. A `setShape`
//! during a ramp is queued (latest wins) and starts when the ramp ends.
//! Realtime: `processAt`, `setShape`, `reset` never allocate, lock or make syscalls.
const std = @import("std");
const core = @import("core");
const smooth = @import("smooth.zig");
const time = core.time;
const Shape = core.project.Shape;
const ShapeRate = core.project.ShapeRate;
const ShapeTarget = core.project.ShapeTarget;
const Tick = core.Tick;

// ---------------------------------------------------------------- curve

/// R7 segment bend: monotonic, exact at (0,0) and (1,1); bend 0 is linear.
pub inline fn bendCurve(t: f64, bend: f64) f64 {
    if (@abs(bend) < 1e-6) return t;
    const k = bend * 6.0;
    return (@exp(k * t) - 1.0) / (@exp(k) - 1.0);
}

/// Curve value at x ∈ [0, 1) within one cycle (no phase applied).
pub fn evalCurve(s: *const Shape, x: f64) f64 {
    const n: usize = @max(1, @min(s.n, core.project.max_shape_points));
    const pts = s.points[0..n];
    if (n == 1) return pts[0].y;
    var j: usize = 0; // first point with x > position
    while (j < n and @as(f64, pts[j].x) <= x) j += 1;
    var xa: f64 = undefined;
    var ya: f64 = undefined;
    var xb: f64 = undefined;
    var yb: f64 = undefined;
    var bend: f64 = undefined;
    if (j == 0) {
        xa = @as(f64, pts[n - 1].x) - 1;
        ya = pts[n - 1].y;
        xb = pts[0].x;
        yb = pts[0].y;
        bend = pts[0].bend;
    } else if (j == n) {
        xa = pts[n - 1].x;
        ya = pts[n - 1].y;
        xb = @as(f64, pts[0].x) + 1;
        yb = pts[0].y;
        bend = pts[0].bend;
    } else {
        xa = pts[j - 1].x;
        ya = pts[j - 1].y;
        xb = pts[j].x;
        yb = pts[j].y;
        bend = pts[j].bend;
    }
    const w = xb - xa;
    if (!(w > 0)) return yb;
    return ya + (yb - ya) * bendCurve((x - xa) / w, bend);
}

/// Shape value (0..1) at `cycle_pos` cycles (any real; 1.0 = one full cycle), phase applied.
pub fn evalShape(shape: *const Shape, cycle_pos: f64) f32 {
    return @floatCast(evalShape64(shape, cycle_pos));
}

pub fn evalShape64(shape: *const Shape, cycle_pos: f64) f64 {
    const c = cycle_pos + shape.phase;
    return evalCurve(shape, c - @floor(c));
}

/// Cycle length in quarter notes, or null for `.free`. Bars use `beats_per_bar` quarters.
pub fn rateQuarters(rate: ShapeRate, beats_per_bar: u8) ?f64 {
    const bar: f64 = @floatFromInt(beats_per_bar);
    return switch (rate) {
        .bars_4 => 4 * bar,
        .bars_2 => 2 * bar,
        .bar_1 => bar,
        .half => 2,
        .quarter => 1,
        .eighth => 0.5,
        .sixteenth => 0.25,
        .thirtysecond => 0.125,
        .eighth_triplet => 1.0 / 3.0,
        .sixteenth_triplet => 1.0 / 6.0,
        .eighth_dotted => 0.75,
        .sixteenth_dotted => 0.375,
        .free => null,
    };
}

/// Cycle length in samples (4/4 bars). `.free` uses `shape.free_hz`.
pub fn cycleLength(shape: *const Shape, bpm: f64, sample_rate: f64) f64 {
    return cycleLengthSig(shape, bpm, sample_rate, 4);
}

pub fn cycleLengthSig(shape: *const Shape, bpm: f64, sample_rate: f64, beats_per_bar: u8) f64 {
    if (rateQuarters(shape.rate, beats_per_bar)) |q| return q * 60.0 / bpm * sample_rate;
    return sample_rate / @as(f64, shape.free_hz);
}

// ---------------------------------------------------------------- target maps

pub inline fn volumeGain(y: f64, depth: f64) f64 {
    return 1 - depth * (1 - y);
}

/// Pan value −1..1 from the curve.
pub inline fn panValue(y: f64, depth: f64) f64 {
    return depth * (2 * y - 1);
}

/// Unity-at-centre constant-power gains for pan value `pv`.
pub inline fn panGains(pv: f64) [2]f64 {
    const th = (pv + 1) * std.math.pi / 4;
    return .{ @cos(th) * std.math.sqrt2, @sin(th) * std.math.sqrt2 };
}

pub const cutoff_min_hz: f64 = 20;
pub const cutoff_max_hz: f64 = 20_000;
pub const cutoff_tau_ms: f64 = 1;
pub const filter_q: f64 = std.math.sqrt1_2;

/// Log-position 0..1 (0 = 20 Hz, 1 = 20 kHz).
pub inline fn cutoffPos(y: f64, depth: f64) f64 {
    return 1 - depth * (1 - y);
}

pub inline fn cutoffHz(v: f64) f64 {
    return cutoff_min_hz * std.math.pow(f64, cutoff_max_hz / cutoff_min_hz, v);
}

/// Time-remap lookback in samples for window position p (0..1) and window length `w`.
pub inline fn timeLookback(y: f64, p: f64, depth: f64, w: f64) f64 {
    return depth * (p - @min(y, p)) * w;
}

// ---------------------------------------------------------------- processor

pub const jump_threshold: f64 = 4;

pub const Shaper = struct {
    fs: f64,
    /// Clock origin: song tick that is cycle position 0 (clip-pinned lanes: `clip.start`).
    anchor: Tick = 0,
    beats_per_bar: u8 = 4,

    shape: Shape = .{},
    old: Shape = .{},
    pending: Shape = .{},
    has_pending: bool = false,
    started: bool = false,
    ramp: smooth.LinearRamp,

    // time-remap ring
    ring: [2][]f32 = .{ &.{}, &.{} },
    mask: u64 = 0,
    max_lookback: u64 = 0,
    count: u64 = 0,
    filled: u64 = 0,
    expected_x: f64 = std.math.nan(f64),
    head_valid: bool = false,
    prev_read: f64 = 0,
    xf_len: u32,
    xf_k: u32 = 0,
    xf_active: bool = false,
    old_head: f64 = 0,

    // filter
    filter_live: bool = false,
    cut: smooth.OnePole,
    ic1: [2]f64 = .{ 0, 0 },
    ic2: [2]f64 = .{ 0, 0 },

    /// Allocates the time-remap ring for windows up to `max_window_seconds` (4 bars at 60 BPM
    /// = 16 s ≈ 6 MB stereo at 48 kHz). 0 disables time-remap (it then passes audio through).
    pub fn prepare(gpa: std.mem.Allocator, sample_rate: f64, max_window_seconds: f64) !Shaper {
        var s: Shaper = .{
            .fs = sample_rate,
            .ramp = smooth.LinearRamp.init(5, sample_rate, 1),
            .xf_len = smooth.LinearRamp.samplesFor(2, sample_rate),
            .cut = smooth.OnePole.init(cutoff_tau_ms, sample_rate, 1),
        };
        if (max_window_seconds > 0) {
            const need: u64 = @intFromFloat(@ceil(max_window_seconds * sample_rate) + 16);
            const size = std.math.ceilPowerOfTwoAssert(u64, need);
            const l = try gpa.alloc(f32, @intCast(size));
            errdefer gpa.free(l);
            const r = try gpa.alloc(f32, @intCast(size));
            @memset(l, 0);
            @memset(r, 0);
            s.ring = .{ l, r };
            s.mask = size - 1;
            s.max_lookback = size - 8;
        }
        return s;
    }

    pub fn deinit(self: *Shaper, gpa: std.mem.Allocator) void {
        if (self.ring[0].len > 0) {
            gpa.free(self.ring[0]);
            gpa.free(self.ring[1]);
        }
        self.ring = .{ &.{}, &.{} };
    }

    /// Ramp time for shape/depth/target changes (0 = switch instantly).
    pub fn setChangeMs(self: *Shaper, ms: f64) void {
        self.ramp.len = smooth.LinearRamp.samplesFor(ms, self.fs);
    }

    /// Time-remap jump crossfade, clamped to 1–5 ms.
    pub fn setXfadeMs(self: *Shaper, ms: f64) void {
        self.xf_len = smooth.LinearRamp.samplesFor(std.math.clamp(ms, 1, 5), self.fs);
    }

    pub fn setShape(self: *Shaper, s: *const Shape) void {
        if (!self.started) {
            self.shape = s.*;
            self.old = s.*;
            self.started = true;
            return;
        }
        if (self.ramp.active()) {
            self.pending = s.*;
            self.has_pending = true;
            return;
        }
        if (std.meta.eql(self.shape, s.*)) return;
        self.old = self.shape;
        self.shape = s.*;
        self.ramp.snap(0);
        self.ramp.set(1);
    }

    /// Forget audio history and filter state (transport stop, or a new song position).
    pub fn reset(self: *Shaper) void {
        self.filled = 0;
        self.head_valid = false;
        self.xf_active = false;
        self.filter_live = false;
        self.expected_x = std.math.nan(f64);
    }

    /// Process a stereo block whose first sample sits at `song_tick_start` (absolute song ticks).
    pub fn processAt(self: *Shaper, song_tick_start: Tick, bpm: f64, left: []f32, right: []f32) void {
        var x0 = time.tickToSample(song_tick_start - self.anchor, bpm, self.fs);
        // Ticks are coarser than samples at some tempos (29.4 ticks/sample at 120 BPM/48 k), so an
        // engine's sample-aligned block start arrives rounded to a tick. Snap back to the sample.
        const half_tick = 0.5 * self.fs * 60.0 / (bpm * @as(f64, @floatFromInt(time.ticks_per_quarter)));
        const rx = @round(x0);
        if (@abs(x0 - rx) <= half_tick + 1e-9) x0 = rx;
        self.processAtSample(x0, bpm, left, right);
    }

    /// Same, with the block start given in samples from `anchor`.
    pub fn processAtSample(self: *Shaper, x0: f64, bpm: f64, left: []f32, right: []f32) void {
        if (!self.started) {
            self.started = true;
            self.old = self.shape;
        }
        if (!(@abs(x0 - self.expected_x) <= 1.0)) { // seek, loop, first block
            self.filled = 0;
            self.head_valid = false;
            self.xf_active = false;
        }
        self.expected_x = x0 + @as(f64, @floatFromInt(left.len));

        var k: usize = 0;
        while (k < left.len) {
            // run until the ramp ends, then start a queued shape
            const ramping = self.ramp.active();
            const end = if (ramping) @min(left.len, k + self.ramp.remaining) else left.len;
            const uses_filter = self.shape.target == .filter_cutoff or (ramping and self.old.target == .filter_cutoff);
            const uses_time = self.shape.target == .time or (ramping and self.old.target == .time);
            if (!uses_filter) self.filter_live = false;
            if (!uses_time) {
                self.head_valid = false;
                self.xf_active = false;
            }
            const w_new = cycleLengthSig(&self.shape, bpm, self.fs, self.beats_per_bar);
            const w_old = cycleLengthSig(&self.old, bpm, self.fs, self.beats_per_bar);
            while (k < end) : (k += 1) {
                const n = self.count;
                self.writeRing(n, left[k], right[k]);
                const x = x0 + @as(f64, @floatFromInt(k));
                const in = [2]f64{ left[k], right[k] };
                const c_new = control(&self.shape, x, w_new);
                var out: [2]f64 = undefined;
                if (!ramping) {
                    out = self.apply(self.shape.target, c_new, n, in);
                } else {
                    const r = self.ramp.next();
                    const c_old = control(&self.old, x, w_old);
                    if (self.old.target == self.shape.target) {
                        const c = if (self.shape.target == .time) c_new else c_old + (c_new - c_old) * r;
                        out = self.apply(self.shape.target, c, n, in);
                    } else {
                        const a = self.apply(self.old.target, c_old, n, in);
                        const b = self.apply(self.shape.target, c_new, n, in);
                        out = .{ a[0] + (b[0] - a[0]) * r, a[1] + (b[1] - a[1]) * r };
                    }
                }
                left[k] = @floatCast(out[0]);
                right[k] = @floatCast(out[1]);
            }
            if (ramping and !self.ramp.active()) {
                self.old = self.shape;
                if (self.has_pending) {
                    self.has_pending = false;
                    const p = self.pending;
                    self.setShape(&p);
                }
            }
        }
    }

    inline fn writeRing(self: *Shaper, n: u64, l: f32, r: f32) void {
        if (self.ring[0].len > 0) {
            const i: usize = @intCast(n & self.mask);
            self.ring[0][i] = l;
            self.ring[1][i] = r;
            self.filled = @min(self.filled + 1, self.mask + 1);
        }
        self.count = n + 1;
    }

    /// Per-target control value at song-sample position x (see the file header).
    fn control(s: *const Shape, x: f64, w: f64) f64 {
        const cyc = x / w + s.phase;
        const p = cyc - @floor(cyc);
        const y = evalCurve(s, p);
        const depth: f64 = s.depth;
        return switch (s.target) {
            .volume => volumeGain(y, depth),
            .pan => panValue(y, depth),
            .filter_cutoff => cutoffPos(y, depth),
            .time => timeLookback(y, p, depth, w),
        };
    }

    fn apply(self: *Shaper, t: ShapeTarget, c: f64, n: u64, in: [2]f64) [2]f64 {
        return switch (t) {
            .volume => .{ in[0] * c, in[1] * c },
            .pan => blk: {
                const g = panGains(c);
                break :blk .{ in[0] * g[0], in[1] * g[1] };
            },
            .filter_cutoff => self.filterSample(c, in),
            .time => self.timeSample(c, n, in),
        };
    }

    fn filterSample(self: *Shaper, v_target: f64, in: [2]f64) [2]f64 {
        if (!self.filter_live) {
            self.ic1 = .{ 0, 0 };
            self.ic2 = .{ 0, 0 };
            self.cut.snap(v_target);
            self.filter_live = true;
        }
        self.cut.set(v_target);
        const v = self.cut.next();
        const fc = @min(cutoffHz(v), 0.45 * self.fs);
        const g = @tan(std.math.pi * fc / self.fs);
        const kq = 1 / filter_q;
        const a1 = 1 / (1 + g * (g + kq));
        const a2 = g * a1;
        const a3 = g * a2;
        var out: [2]f64 = undefined;
        inline for (0..2) |ch| {
            const v3 = in[ch] - self.ic2[ch];
            const v1 = a1 * self.ic1[ch] + a2 * v3;
            const v2 = self.ic2[ch] + a2 * self.ic1[ch] + a3 * v3;
            self.ic1[ch] = 2 * v1 - self.ic1[ch];
            self.ic2[ch] = 2 * v2 - self.ic2[ch];
            out[ch] = v2;
        }
        return out;
    }

    fn timeSample(self: *Shaper, d_in: f64, n: u64, in: [2]f64) [2]f64 {
        if (self.ring[0].len == 0 or self.filled == 0) return in;
        const lim: f64 = @floatFromInt(@min(self.filled - 1, self.max_lookback));
        const d = std.math.clamp(d_in, 0, lim);
        const nf: f64 = @floatFromInt(n);
        const read = nf - d;
        const lo = n + 1 - self.filled;
        if (self.head_valid and @abs(read - (self.prev_read + 1)) > jump_threshold and self.xf_len > 0) {
            self.old_head = @max(self.prev_read + 1, @as(f64, @floatFromInt(lo)));
            self.xf_k = 0;
            self.xf_active = true;
        }
        var out = [2]f64{ self.readAt(0, read, lo, n), self.readAt(1, read, lo, n) };
        if (self.xf_active) {
            const a = @as(f64, @floatFromInt(self.xf_k + 1)) / @as(f64, @floatFromInt(self.xf_len));
            inline for (0..2) |ch| {
                const o = self.readAt(ch, self.old_head, lo, n);
                out[ch] = o + (out[ch] - o) * a;
            }
            self.old_head += 1;
            self.xf_k += 1;
            if (self.xf_k >= self.xf_len) self.xf_active = false;
        }
        self.prev_read = read;
        self.head_valid = true;
        return out;
    }

    /// Catmull-Rom read at absolute sample position `pos`, indices clamped to [lo, hi].
    /// Integer positions return the stored sample exactly.
    inline fn readAt(self: *const Shaper, ch: usize, pos: f64, lo: u64, hi: u64) f64 {
        const fl = @floor(pos);
        const f = pos - fl;
        const i: i64 = @intFromFloat(fl);
        const buf = self.ring[ch];
        var y: [4]f64 = undefined;
        inline for (0..4) |j| {
            const idx: u64 = @intCast(std.math.clamp(i - 1 + @as(i64, j), @as(i64, @intCast(lo)), @as(i64, @intCast(hi))));
            y[j] = buf[@intCast(idx & self.mask)];
        }
        if (f == 0) return y[1];
        const c1 = 0.5 * (y[2] - y[0]);
        const c2 = y[0] - 2.5 * y[1] + 2 * y[2] - 0.5 * y[3];
        const c3 = 0.5 * (y[3] - y[0]) + 1.5 * (y[1] - y[2]);
        return ((c3 * f + c2) * f + c1) * f + y[1];
    }
};

// ================================================================ tests

const testing = std.testing;
const fs_t = 48_000.0;
const bpm_t = 120.0;

fn mkShape(target: ShapeTarget, rate: ShapeRate, depth: f32, phase: f32, pts: []const core.project.ShapePoint) Shape {
    var s: Shape = .{ .target = target, .rate = rate, .depth = depth, .phase = phase, .n = @intCast(pts.len) };
    for (pts, 0..) |p, i| s.points[i] = p;
    std.debug.assert(s.valid());
    return s;
}

/// Independent curve reference: extended point list [last−1, points…, first+1], scan for the
/// last point at or before x.
fn refCurve(s: *const Shape, x: f64) f64 {
    const n: usize = s.n;
    var xs: [core.project.max_shape_points + 2]f64 = undefined;
    var ys: [core.project.max_shape_points + 2]f64 = undefined;
    var bs: [core.project.max_shape_points + 2]f64 = undefined;
    xs[0] = @as(f64, s.points[n - 1].x) - 1;
    ys[0] = s.points[n - 1].y;
    bs[0] = 0;
    for (s.points[0..n], 1..) |p, i| {
        xs[i] = p.x;
        ys[i] = p.y;
        bs[i] = p.bend;
    }
    xs[n + 1] = @as(f64, s.points[0].x) + 1;
    ys[n + 1] = s.points[0].y;
    bs[n + 1] = s.points[0].bend;
    var i: usize = n + 1;
    while (xs[i] > x) i -= 1;
    const t = (x - xs[i]) / (xs[i + 1] - xs[i]);
    const b = bs[i + 1];
    const sh = if (b == 0) t else (@exp(6 * b * t) - 1) / (@exp(6 * b) - 1);
    return ys[i] + (ys[i + 1] - ys[i]) * sh;
}

fn refShape(s: *const Shape, x_samples: f64, w: f64) struct { y: f64, p: f64 } {
    const c = x_samples / w + s.phase;
    const p = c - @floor(c);
    return .{ .y = refCurve(s, p), .p = p };
}

fn noise(buf: []f32, seed: u64) void {
    var st = seed;
    for (buf) |*v| {
        st = st *% 6364136223846793005 +% 1442695040888963407;
        v.* = @as(f32, @floatFromInt(@as(i32, @truncate(@as(i64, @bitCast(st >> 32)))))) / 2147483648.0 * 0.5;
    }
}

fn nullDb(a: []const f32, ref: []const f64) f64 {
    var peak: f64 = 0;
    for (a, ref) |x, r| peak = @max(peak, @abs(@as(f64, x) - r));
    return 20 * std.math.log10(peak + 1e-300);
}

/// Process `l`/`r` in uneven blocks starting at song tick `t0`.
fn render(sh: *Shaper, t0: Tick, l: []f32, r: []f32) void {
    const sizes = [_]usize{ 397, 64, 1024, 1, 511 };
    var pos: usize = 0;
    var i: usize = 0;
    while (pos < l.len) : (i += 1) {
        const e = @min(l.len, pos + sizes[i % sizes.len]);
        // engine-style: block start as a (rounded) song tick
        const tick = t0 + time.sampleToTick(@floatFromInt(pos), bpm_t, fs_t);
        sh.processAt(tick, bpm_t, l[pos..e], r[pos..e]);
        pos = e;
    }
}

const bendy = [_]core.project.ShapePoint{
    .{ .x = 0.05, .y = 0.2 },
    .{ .x = 0.3, .y = 1, .bend = 0.6 },
    .{ .x = 0.3, .y = 0.4 },
    .{ .x = 0.7, .y = 0.9, .bend = -0.8 },
    .{ .x = 0.85, .y = 0, .bend = 0.3 },
};

test "evalShape: segments, bends, steps, wrap, phase" {
    const s = mkShape(.volume, .quarter, 1, 0, &bendy);
    try testing.expectApproxEqAbs(@as(f32, 0.2), evalShape(&s, 0.05), 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 0.4), evalShape(&s, @as(f32, 0.3)), 1e-7); // step at the stored (f32) x: later point wins
    // bend −0.8 bends the segment above its chord (fast rise); +0.6 below
    try testing.expect(evalShape64(&s, 0.5) > 0.65);
    try testing.expect(evalShape64(&s, 0.175) < 0.6);
    // wrap 0.85 → 1.05: at 0.95, t = 0.5 with bend of point 0 (0) → straight
    try testing.expectApproxEqAbs(@as(f64, 0.1), evalShape64(&s, 0.95), 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.05), evalShape64(&s, 0.9), 1e-6);
    try testing.expectApproxEqAbs(evalShape64(&s, 0.95), evalShape64(&s, 7.95), 1e-9); // periodic
    try testing.expectApproxEqAbs(evalShape64(&s, 0.95), evalShape64(&s, -0.05), 1e-9);
    var ph = s;
    ph.phase = 0.25;
    try testing.expectApproxEqAbs(evalShape64(&s, 0.5), evalShape64(&ph, 0.25), 1e-12);
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        const x = @as(f64, @floatFromInt(i)) / 1000;
        try testing.expectApproxEqAbs(refCurve(&s, x), evalShape64(&s, x), 1e-12);
    }
    try testing.expectEqual(@as(f64, 0.25), bendCurve(0.25, 0));
    try testing.expectApproxEqAbs(@as(f64, 1), bendCurve(1, -0.9), 1e-12);
    const def: Shape = .{};
    try testing.expectEqual(@as(f32, 1), evalShape(&def, 0.42));
}

test "cycleLength: every rate at 120 BPM / 48 kHz" {
    var s: Shape = .{};
    inline for (@typeInfo(ShapeRate).@"enum".fields) |f| {
        s.rate = @enumFromInt(f.value);
        s.free_hz = 2;
        const want: f64 = switch (s.rate) {
            .bars_4 => 384_000,
            .bars_2 => 192_000,
            .bar_1 => 96_000,
            .half => 48_000,
            .quarter => 24_000,
            .eighth => 12_000,
            .sixteenth => 6_000,
            .thirtysecond => 3_000,
            .eighth_triplet => 8_000,
            .sixteenth_triplet => 4_000,
            .eighth_dotted => 18_000,
            .sixteenth_dotted => 9_000,
            .free => 24_000,
        };
        try testing.expectApproxEqAbs(want, cycleLength(&s, 120, 48_000), 1e-9);
    }
    s.rate = .bar_1;
    try testing.expectApproxEqAbs(@as(f64, 72_000), cycleLengthSig(&s, 120, 48_000, 3), 1e-9);
}

test "Shaper golden: volume (bent, depth, phase, dotted rate) null <= -120 dBFS" {
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 0);
    defer sh.deinit(gpa);
    const s = mkShape(.volume, .eighth_dotted, 0.7, 0.25, &bendy);
    sh.setShape(&s);
    sh.anchor = time.quarters(1);
    const N = 60_000;
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    noise(&l, 1);
    noise(&r, 2);
    const il = l;
    const ir = r;
    const t0 = time.quarters(3.5);
    render(&sh, t0, &l, &r);
    var ref_l: [N]f64 = undefined;
    var ref_r: [N]f64 = undefined;
    const x0 = 2.5 * 24_000.0; // 3.5 q − anchor 1 q
    for (0..N) |n| {
        const q = refShape(&s, x0 + @as(f64, @floatFromInt(n)), 0.75 * 24_000);
        const g = 1 - 0.7 * (1 - q.y);
        ref_l[n] = il[n] * g;
        ref_r[n] = ir[n] * g;
    }
    try testing.expect(nullDb(&l, &ref_l) <= -120);
    try testing.expect(nullDb(&r, &ref_r) <= -120);
}

test "Shaper golden: pan (constant power, sixteenth triplet) null <= -120 dBFS" {
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 0);
    defer sh.deinit(gpa);
    const s = mkShape(.pan, .sixteenth_triplet, 0.9, 0.6, &bendy);
    sh.setShape(&s);
    const N = 30_000;
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    noise(&l, 3);
    noise(&r, 4);
    const il = l;
    const ir = r;
    render(&sh, 0, &l, &r);
    var ref_l: [N]f64 = undefined;
    var ref_r: [N]f64 = undefined;
    for (0..N) |n| {
        const q = refShape(&s, @floatFromInt(n), 4_000);
        const pv = 0.9 * (2 * q.y - 1);
        // power check: gL² + gR² = 2 for every pan
        const gl = @sqrt(2.0) * @cos((pv + 1) * std.math.pi / 4);
        const gr = @sqrt(2.0) * @sin((pv + 1) * std.math.pi / 4);
        try testing.expectApproxEqAbs(@as(f64, 2), gl * gl + gr * gr, 1e-12);
        ref_l[n] = il[n] * gl;
        ref_r[n] = ir[n] * gr;
    }
    try testing.expect(nullDb(&l, &ref_l) <= -120);
    try testing.expect(nullDb(&r, &ref_r) <= -120);
}

test "Shaper golden: filter static cutoff == RBJ low-pass biquad (-120 dBFS)" {
    const eq = @import("eq.zig");
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 0);
    defer sh.deinit(gpa);
    const s = mkShape(.filter_cutoff, .quarter, 1, 0, &.{ .{ .x = 0, .y = 0.5 }, .{ .x = 1, .y = 0.5 } });
    sh.setShape(&s);
    const N = 20_000;
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    noise(&l, 5);
    noise(&r, 6);
    const il = l;
    const ir = r;
    render(&sh, 0, &l, &r);
    const fc = 20 * @sqrt(1000.0); // v = 0.5 → 632 Hz
    const c = eq.rbj(.lp2, fc, 0, std.math.sqrt1_2, fs_t);
    var ref_l: [N]f64 = undefined;
    var ref_r: [N]f64 = undefined;
    for ([_]struct { []const f32, []f64 }{ .{ &il, &ref_l }, .{ &ir, &ref_r } }) |io| {
        var z1: f64 = 0;
        var z2: f64 = 0;
        for (io[0], io[1]) |x, *y| {
            const o = c.b0 * x + z1;
            z1 = c.b1 * x - c.a1 * o + z2;
            z2 = c.b2 * x - c.a2 * o;
            y.* = o;
        }
    }
    try testing.expect(nullDb(&l, &ref_l) <= -120);
    try testing.expect(nullDb(&r, &ref_r) <= -120);
    try testing.expectApproxEqAbs(@as(f64, -3.0103), c.magDb(fc, fs_t), 1e-3);
}

test "Shaper golden: filter modulated (smoothed log cutoff) vs Zavalishin SVF, -120 dBFS" {
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 0);
    defer sh.deinit(gpa);
    const s = mkShape(.filter_cutoff, .eighth, 0.8, 0.1, &bendy);
    sh.setShape(&s);
    const N = 40_000;
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    noise(&l, 7);
    noise(&r, 8);
    const il = l;
    const ir = r;
    render(&sh, 0, &l, &r);
    const a = @exp(-1.0 / (0.001 * fs_t));
    var ref: [2][N]f64 = undefined;
    for (0..2) |ch| {
        const in = if (ch == 0) &il else &ir;
        var v_s: f64 = std.math.nan(f64);
        var s1: f64 = 0;
        var s2: f64 = 0;
        for (0..N) |n| {
            const q = refShape(&s, @floatFromInt(n), 12_000);
            const vt = 1 - 0.8 * (1 - q.y);
            v_s = if (n == 0) vt else vt + a * (v_s - vt);
            const fc = 20 * std.math.pow(f64, 1000, v_s);
            const g = @tan(std.math.pi * fc / fs_t);
            const R: f64 = 1.0 / (2.0 * std.math.sqrt1_2);
            const hp = (in[n] - (2 * R + g) * s1 - s2) / (1 + 2 * R * g + g * g);
            const bp = g * hp + s1;
            s1 = g * hp + bp;
            const lp = g * bp + s2;
            s2 = g * bp + lp;
            ref[ch][n] = lp;
        }
    }
    try testing.expect(nullDb(&l, &ref[0]) <= -120);
    try testing.expect(nullDb(&r, &ref[1]) <= -120);
}

/// Analytic time-remap reference: main head h(n) = n − d(n); at each jump a linear crossfade
/// over L samples from the old head (previous head + 1, advancing 1/sample) to the new one.
fn refTime(in: []const f32, out: []f64, head: []const f64, L: usize) void {
    var xf: ?struct { j: usize, old0: f64 } = null;
    for (0..in.len) |n| {
        const h = head[n];
        if (n > 0 and @abs(h - (head[n - 1] + 1)) > jump_threshold) xf = .{ .j = n, .old0 = head[n - 1] + 1 };
        var y: f64 = in[@intFromFloat(h)];
        if (xf) |x| {
            const k = n - x.j;
            if (k < L) {
                const o: f64 = in[@intFromFloat(x.old0 + @as(f64, @floatFromInt(k)))];
                const w = @as(f64, @floatFromInt(k + 1)) / @as(f64, @floatFromInt(L));
                y = o + (y - o) * w;
            } else xf = null;
        }
        out[n] = y;
    }
}

test "Shaper golden: time-remap stutter + reverse vs analytic reads, -120 dBFS" {
    const gpa = testing.allocator;
    const N = 100_000;
    const cases = [_]struct { pts: []const core.project.ShapePoint, head: *const fn (usize) f64 }{
        // repeat the first half of each quarter: second half reads 12000 samples back
        .{ .pts = &.{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = 0.5 }, .{ .x = 0.5, .y = 0 }, .{ .x = 1, .y = 0.5 } }, .head = struct {
            fn f(n: usize) f64 {
                return @floatFromInt(if (n % 24_000 >= 12_000) n - 12_000 else n);
            }
        }.f },
        // reverse the second half: read = window start + W − k (y = 1 − p, clamped to ≤ p)
        .{ .pts = &.{ .{ .x = 0, .y = 1 }, .{ .x = 1, .y = 0 } }, .head = struct {
            fn f(n: usize) f64 {
                const k = n % 24_000;
                const ws = n - k;
                return @floatFromInt(if (k > 12_000) ws + 24_000 - k else n);
            }
        }.f },
    };
    for (cases) |cs| {
        var sh = try Shaper.prepare(gpa, fs_t, 1);
        defer sh.deinit(gpa);
        const s = mkShape(.time, .quarter, 1, 0, cs.pts);
        sh.setShape(&s);
        var l: [N]f32 = undefined;
        var r: [N]f32 = undefined;
        noise(&l, 9);
        noise(&r, 10);
        const il = l;
        const ir = r;
        render(&sh, 0, &l, &r);
        var head: [N]f64 = undefined;
        for (&head, 0..) |*h, n| h.* = cs.head(n);
        var ref_l: [N]f64 = undefined;
        var ref_r: [N]f64 = undefined;
        refTime(&il, &ref_l, &head, 96);
        refTime(&ir, &ref_r, &head, 96);
        try testing.expect(nullDb(&l, &ref_l) <= -120);
        try testing.expect(nullDb(&r, &ref_r) <= -120);
    }
}

test "time-remap: depth 0 and look-ahead curves pass audio through bit-exact (read <= now)" {
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 1);
    defer sh.deinit(gpa);
    const ahead = mkShape(.time, .quarter, 1, 0, &.{ .{ .x = 0, .y = 1 }, .{ .x = 0.0001, .y = 1 } }); // y ≥ p everywhere
    sh.setShape(&ahead);
    var l: [30_000]f32 = undefined;
    var r: [30_000]f32 = undefined;
    noise(&l, 11);
    noise(&r, 12);
    const il = l;
    render(&sh, 0, &l, &r);
    try testing.expectEqualSlices(f32, &il, &l);
}

fn maxDelta(a: []const f32) f64 {
    var m: f64 = 0;
    for (a[1..], a[0 .. a.len - 1]) |x, y| m = @max(m, @abs(@as(f64, x) - y));
    return m;
}

const Change = struct { from: Shape, to: Shape, sine: bool, bound: f64 };

fn runChange(c: Change, change_ms: f64) !f64 {
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 1);
    defer sh.deinit(gpa);
    sh.setChangeMs(change_ms);
    sh.setShape(&c.from);
    const N = 12_000;
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, n| {
        const v: f32 = if (c.sine) @floatCast(0.5 * @sin(2 * std.math.pi * 200 * @as(f64, @floatFromInt(n)) / fs_t)) else 0.5;
        a.* = v;
        b.* = v;
    }
    // change in the middle of an engine block (block 256 split at 100)
    sh.processAtSample(0, bpm_t, l[0..4096], r[0..4096]);
    sh.processAtSample(4096, bpm_t, l[4096..4196], r[4096..4196]);
    sh.setShape(&c.to);
    sh.processAtSample(4196, bpm_t, l[4196..], r[4196..]);
    return @max(maxDelta(l[3000..]), maxDelta(r[3000..]));
}

test "continuity: shape, depth and target changes mid-block stay click-free" {
    const flat = struct {
        fn f(t: ShapeTarget, y: f32, depth: f32) Shape {
            return mkShape(t, .quarter, depth, 0, &.{ .{ .x = 0, .y = y }, .{ .x = 1, .y = y } });
        }
    }.f;
    const sine_d = 2 * std.math.pi * 200 / fs_t * 0.5; // natural max step of the test sine
    const stutter = mkShape(.time, .eighth, 1, 0, &.{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = 0.5 }, .{ .x = 0.5, .y = 0 }, .{ .x = 1, .y = 0.5 } });
    const cases = [_]Change{
        // DC 0.5: 5 ms ramp (240 samples) → step ≤ 0.5·Δgain/240
        .{ .from = flat(.volume, 1, 1), .to = flat(.volume, 0.1, 1), .sine = false, .bound = 0.0025 },
        .{ .from = flat(.volume, 0, 0), .to = flat(.volume, 0, 1), .sine = false, .bound = 0.0025 }, // depth only
        .{ .from = flat(.volume, 0.5, 1), .to = flat(.pan, 0, 1), .sine = false, .bound = 0.0025 }, // target
        .{ .from = flat(.pan, 1, 1), .to = flat(.pan, 0, 1), .sine = false, .bound = 0.005 },
        // sine: bound = natural step + allowance
        .{ .from = flat(.filter_cutoff, 1, 1), .to = flat(.filter_cutoff, 0.2, 1), .sine = true, .bound = sine_d * 1.1 },
        .{ .from = flat(.volume, 1, 1), .to = stutter, .sine = true, .bound = sine_d + 1.0 / 96.0 + 0.003 },
        .{ .from = flat(.time, 1, 1), .to = stutter, .sine = true, .bound = sine_d + 1.0 / 96.0 + 0.003 },
    };
    for (cases) |c| {
        const d = try runChange(c, 5);
        if (d > c.bound) std.debug.print("change {s}->{s}: max delta {d:.5} > {d:.5}\n", .{ @tagName(c.from.target), @tagName(c.to.target), d, c.bound });
        try testing.expect(d <= c.bound);
    }
    // negative control: an instant switch clicks
    try testing.expect(try runChange(cases[0], 0) > 0.4);
}

test "seek resets time-remap history; queued shape applies after the ramp" {
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 1);
    defer sh.deinit(gpa);
    const back = mkShape(.time, .quarter, 1, 0, &.{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 } }); // hold window start
    sh.setShape(&back);
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, n| {
        a.* = @floatFromInt(n + 1);
        b.* = a.*;
    }
    sh.processAtSample(30_000, bpm_t, &l, &r); // mid-window, no history: clamps to first sample
    for (l) |v| try testing.expectEqual(@as(f32, 1), v);
    const v1 = mkShape(.volume, .quarter, 1, 0, &.{ .{ .x = 0, .y = 0.5 }, .{ .x = 1, .y = 0.5 } });
    var v2 = v1;
    v2.points[0].y = 0.25;
    v2.points[1].y = 0.25;
    sh.setShape(&v1);
    sh.setShape(&v2); // queued behind v1's ramp
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        @memset(&l, 1);
        @memset(&r, 1);
        sh.processAtSample(30_512 + @as(f64, @floatFromInt(k * 512)), bpm_t, &l, &r);
    }
    try testing.expectEqual(@as(f32, 0.25), l[511]);
    try testing.expect(!sh.has_pending);
}
