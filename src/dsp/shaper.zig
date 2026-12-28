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
const fastm = @import("fastm.zig");
const core = @import("core");
const smooth = @import("smooth.zig");
const sat = @import("sat.zig");
/// D192: the same modules playing placed blocks.
pub const placed = @import("placed.zig");
const P = core.project;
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
    return cutoff_min_hz * fastm.pow(f64, cutoff_max_hz / cutoff_min_hz, v);
}

/// Time-remap lookback in samples for window position p (0..1) and window length `w`.
pub inline fn timeLookback(y: f64, p: f64, depth: f64, w: f64) f64 {
    return depth * (p - @min(y, p)) * w;
}

// ---- Shaper modules (D62): the new module kinds' curve → control maps.

/// Time module "Range" choices: 0 = linked to the cycle (R7 lookback), else a fine window in ms
/// (lookback = depth·(1 − y)·range: wow, vibrato, chorus-like wobble).
pub const time_fine_ms = [_]f64{ 0, 2.5, 10, 20 };

/// Width factor on the side signal: y 0 = mono, 0.5 = unchanged, 1 = `max_w`; depth blends
/// toward 1 (unchanged).
pub inline fn widthFactor(y: f64, depth: f64, max_w: f64) f64 {
    const u = 2 * y - 1;
    const t = if (u < 0) 1 + u else 1 + u * (max_w - 1);
    return 1 + depth * (t - 1);
}

/// Amount 0..1 of the "more is up" modules (drive, crush, noise).
pub inline fn amount(y: f64, depth: f64) f64 {
    return depth * y;
}

/// Liquid sweep position 0..1 (depth 0 parks it at the middle).
pub inline fn liquidPos(y: f64, depth: f64) f64 {
    return 0.5 + depth * (y - 0.5);
}

/// Liquid sweep ranges: chorus / flanger delay in ms, phaser allpass corner in Hz (log sweeps).
pub const liquid_range = [3][2]f64{ .{ 5, 25 }, .{ 0.25, 8 }, .{ 100, 6000 } };
pub const phaser_stages = 6;

pub inline fn liquidValue(mode: usize, v: f64) f64 {
    const r = liquid_range[@min(mode, 2)];
    return r[0] * fastm.pow(f64, r[1] / r[0], v);
}

/// Pitch module transposition in semitones: y 0.5 = none, 1 = +range, 0 = −range.
pub inline fn pitchSemis(y: f64, depth: f64, range: f64, snap: bool) f64 {
    const st = depth * range * (2 * y - 1);
    return if (snap) @round(st) else st;
}

/// Crush: effective bit depth (≥ 23.99 means no quantisation) and hold length in samples.
pub inline fn crushBits(a: f64, bits: f64) f64 {
    return 24 - a * (24 - bits);
}
pub inline fn crushFactor(a: f64, down: f64) f64 {
    return fastm.pow(f64, @max(down, 1), a);
}

pub inline fn quantize(x: f64, bits: f64) f64 {
    if (bits >= 23.99) return x;
    const q = fastm.pow(f64, 2, bits - 1);
    return @round(x * q) / q;
}

inline fn dbLin(db: f64) f64 {
    return fastm.pow(f64, 10, db / 20);
}

/// Song-position noise: uniform −1..1 from the sample index and channel (splitmix64), so a
/// render from any start position is the same noise (offline == realtime).
pub inline fn noiseAt(i: i64, ch: u64) f64 {
    var z: u64 = @as(u64, @bitCast(i)) *% 2 +% ch +% 0x9E3779B97F4A7C15;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    z ^= z >> 31;
    return @as(f64, @floatFromInt(z >> 11)) / @as(f64, 1 << 52) - 1;
}

/// 2-pole TPT state-variable low-pass (one channel), coefficients per sample.
pub const Lp2 = struct {
    ic1: f64 = 0,
    ic2: f64 = 0,
    pub inline fn tick(f: *Lp2, x: f64, g: f64, k: f64) f64 {
        const a1 = 1 / (1 + g * (g + k));
        const a2 = g * a1;
        const a3 = g * a2;
        const v3 = x - f.ic2;
        const v1 = a1 * f.ic1 + a2 * v3;
        const v2 = f.ic2 + a2 * f.ic1 + a3 * v3;
        f.ic1 = 2 * v1 - f.ic1;
        f.ic2 = 2 * v2 - f.ic2;
        return v2;
    }
};
/// 4-pole Butterworth as two SVF sections (k = 1/Q).
pub const butter4_k = [2]f64{ 1.0 / 0.5411961001461970, 1.0 / 1.3065629648763766 };

/// Cubic (Catmull-Rom) read at fractional position `pos` from a power-of-two ring.
inline fn ringCubic(buf: []const f32, mask: u64, pos: f64) f64 {
    const fl = @floor(pos);
    const f = pos - fl;
    const i: i64 = @intFromFloat(fl);
    var y: [4]f64 = undefined;
    inline for (0..4) |j| y[j] = buf[@intCast(@as(u64, @bitCast(i - 1 + @as(i64, j))) & mask)];
    if (f == 0) return y[1];
    const c1 = 0.5 * (y[2] - y[0]);
    const c2 = y[0] - 2.5 * y[1] + 2 * y[2] - 0.5 * y[3];
    const c3 = 0.5 * (y[3] - y[0]) + 1.5 * (y[1] - y[2]);
    return ((c3 * f + c2) * f + c1) * f + y[1];
}

/// Linear read at fractional position `pos` from a power-of-two ring.
inline fn ringLinear(buf: []const f32, mask: u64, pos: f64) f64 {
    const fl = @floor(pos);
    const f = pos - fl;
    const i: u64 = @bitCast(@as(i64, @intFromFloat(fl)));
    const a: f64 = buf[@intCast(i & mask)];
    const b: f64 = buf[@intCast((i +% 1) & mask)];
    return a + (b - a) * f;
}

fn ringSize(fs: f64, seconds: f64) usize {
    return @intCast(std.math.ceilPowerOfTwoAssert(u64, @intFromFloat(@ceil(fs * seconds) + 16)));
}
pub const liquid_max_s: f64 = 0.03;
pub const pitch_max_s: f64 = 0.11;
pub const pitch_d0: f64 = 2;

// ---------------------------------------------------------------- processor

pub const jump_threshold: f64 = 4;
pub const scope_bins = 64;

/// Per-sample control of one module: the main value `c` (target units, see the maps above),
/// a right-channel value `c_r` (liquid spread) and the module params `p` (real values).
pub const Ctl = struct { c: f64, c_r: f64 = 0, p: [P.module_params]f64 = @splat(0) };

pub fn lerpCtl(a: Ctl, b: Ctl, r: f64) Ctl {
    var o: Ctl = .{ .c = a.c + (b.c - a.c) * r, .c_r = a.c_r + (b.c_r - a.c_r) * r };
    for (&o.p, a.p, b.p) |*x, u, v| x.* = u + (v - u) * r;
    return o;
}

/// Same target and the same choice / toggle params: a change can blend the controls.
pub fn blendable(a: *const Shape, b: *const Shape) bool {
    if (a.target != b.target) return false;
    for (P.moduleSpecs(a.target), 0..) |sp, i| if (sp.scale == .choice or sp.scale == .toggle) {
        if (a.p[i] != b.p[i]) return false;
    };
    return true;
}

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

    /// D63 curve input: per-sample curve values (0..1) for the block being processed, replacing
    /// the shape's own points (set by the caller around `processAtSample`; null = own curve).
    ext: ?[]const f32 = null,
    /// D192: state of a lane that plays blocks (`placed.process`).
    pl: placed.State = .{},

    /// Module kinds whose state is warm (a kind that sat out a block restarts from rest).
    live: std.EnumSet(ShapeTarget) = .initEmpty(),

    // filter
    cut: smooth.OnePole,
    ic1: [2]f64 = .{ 0, 0 },
    ic2: [2]f64 = .{ 0, 0 },

    // ---- Shaper modules (D62)
    // crush
    cr_phase: f64 = 1,
    cr_held: [2]f64 = .{ 0, 0 },
    cr_pre: [2][2]Lp2 = @splat(@splat(.{})),
    cr_post: [2][2]Lp2 = @splat(@splat(.{})),
    // liquid
    lq: [2][]f32 = .{ &.{}, &.{} },
    lq_mask: u64 = 0,
    lq_n: u64 = 0,
    lq_wet: [2]f64 = .{ 0, 0 },
    lq_v: [2]smooth.OnePole,
    lq_ap: [2][phaser_stages]f64 = @splat(@splat(0)),
    // pitch
    pt: [2][]f32 = .{ &.{}, &.{} },
    pt_mask: u64 = 0,
    pt_n: u64 = 0,
    pt_phase: f64 = 0,
    pt_st: smooth.OnePole,
    // noise
    nz_lp: [2]f64 = .{ 0, 0 },
    nz_env: f64 = 0,

    /// Before/after scope (UI, R16 B4): peak |input| and |output| per bin of the current module's
    /// cycle, the latest pass. Written by the audio thread only (atomic f32 bits), read by the UI.
    scope: [2][scope_bins]u32 = @splat(@splat(0)),
    sc_bin: usize = scope_bins,
    sc_peak: [2]f32 = .{ 0, 0 },

    /// Allocates the time-remap ring for windows up to `max_window_seconds` (4 bars at 60 BPM
    /// = 16 s ≈ 6 MB stereo at 48 kHz). 0 disables time-remap (it then passes audio through).
    /// The liquid and pitch modules' short delay lines are always allocated (≈ 0.3 MB at 48 kHz).
    pub fn prepare(gpa: std.mem.Allocator, sample_rate: f64, max_window_seconds: f64) !Shaper {
        var s: Shaper = .{
            .fs = sample_rate,
            .ramp = smooth.LinearRamp.init(5, sample_rate, 1),
            .xf_len = smooth.LinearRamp.samplesFor(2, sample_rate),
            .cut = smooth.OnePole.init(cutoff_tau_ms, sample_rate, 1),
            .lq_v = @splat(smooth.OnePole.init(1, sample_rate, 0.5)),
            .pt_st = smooth.OnePole.init(1, sample_rate, 0),
        };
        errdefer s.deinit(gpa);
        if (max_window_seconds > 0) {
            const need: u64 = @intFromFloat(@ceil(max_window_seconds * sample_rate) + 16);
            const size = std.math.ceilPowerOfTwoAssert(u64, need);
            s.ring[0] = try gpa.alloc(f32, @intCast(size));
            s.ring[1] = try gpa.alloc(f32, @intCast(size));
            @memset(s.ring[0], 0);
            @memset(s.ring[1], 0);
            s.mask = size - 1;
            s.max_lookback = size - 8;
        }
        const lqn = ringSize(sample_rate, liquid_max_s);
        const ptn = ringSize(sample_rate, pitch_max_s);
        for (0..2) |ch| {
            s.lq[ch] = try gpa.alloc(f32, lqn);
            @memset(s.lq[ch], 0);
            s.pt[ch] = try gpa.alloc(f32, ptn);
            @memset(s.pt[ch], 0);
        }
        s.lq_mask = lqn - 1;
        s.pt_mask = ptn - 1;
        return s;
    }

    pub fn deinit(self: *Shaper, gpa: std.mem.Allocator) void {
        if (self.ring[0].len > 0) gpa.free(self.ring[0]);
        if (self.ring[1].len > 0) gpa.free(self.ring[1]);
        for (&self.lq, &self.pt) |*a, *b| {
            if (a.len > 0) gpa.free(a.*);
            if (b.len > 0) gpa.free(b.*);
            a.* = &.{};
            b.* = &.{};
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
        self.live = .initEmpty();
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
            self.live = .initEmpty();
        }
        self.expected_x = x0 + @as(f64, @floatFromInt(left.len));

        var k: usize = 0;
        while (k < left.len) {
            // run until the ramp ends, then start a queued shape
            const ramping = self.ramp.active();
            const end = if (ramping) @min(left.len, k + self.ramp.remaining) else left.len;
            var used: std.EnumSet(ShapeTarget) = .initOne(self.shape.target);
            if (ramping) used.insert(self.old.target);
            self.live = self.live.intersectWith(used);
            if (!used.contains(.time)) {
                self.head_valid = false;
                self.xf_active = false;
            }
            const w_new = cycleLengthSig(&self.shape, bpm, self.fs, self.beats_per_bar);
            const w_old = cycleLengthSig(&self.old, bpm, self.fs, self.beats_per_bar);
            const blend = ramping and blendable(&self.old, &self.shape);
            while (k < end) : (k += 1) {
                const n = self.count;
                self.writeRing(n, left[k], right[k]);
                const x = x0 + @as(f64, @floatFromInt(k));
                const in = [2]f64{ left[k], right[k] };
                const yo: ?f64 = if (self.ext) |e| e[k] else null;
                const c_new = control(&self.shape, x, w_new, self.fs, yo);
                var out: [2]f64 = undefined;
                if (!ramping) {
                    out = self.apply(self.shape.target, c_new, n, x, in);
                } else {
                    const r = self.ramp.next();
                    const c_old = control(&self.old, x, w_old, self.fs, yo);
                    if (self.shape.target == .time and self.old.target == .time) {
                        out = self.apply(.time, c_new, n, x, in);
                    } else if (blend) {
                        out = self.apply(self.shape.target, lerpCtl(c_old, c_new, r), n, x, in);
                    } else if (self.old.target == self.shape.target) {
                        // a mode / toggle change: dip to silence and back across the ramp
                        var c = lerpCtl(c_old, c_new, r);
                        const src = if (r < 0.5) c_old else c_new;
                        for (P.moduleSpecs(self.shape.target), 0..) |sp, i| if (sp.scale == .choice or sp.scale == .toggle) {
                            c.p[i] = src.p[i];
                        };
                        const o = self.apply(self.shape.target, c, n, x, in);
                        const g = @abs(2 * r - 1);
                        out = .{ o[0] * g, o[1] * g };
                    } else {
                        const a = self.apply(self.old.target, c_old, n, x, in);
                        const b = self.apply(self.shape.target, c_new, n, x, in);
                        out = .{ a[0] + (b[0] - a[0]) * r, a[1] + (b[1] - a[1]) * r };
                    }
                }
                left[k] = @floatCast(out[0]);
                right[k] = @floatCast(out[1]);
                // scope: fold |in| / |out| peaks onto the cycle (one bin store per bin change)
                const cyc = x / w_new + self.shape.phase;
                self.scopeSample(cyc, in, left[k], right[k]);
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

    /// The before/after scope (any thread): [0] = input peaks, [1] = output peaks per bin.
    pub fn readScope(self: *const Shaper, out: *[2][scope_bins]f32) void {
        for (0..2) |j| for (0..scope_bins) |i| {
            out[j][i] = @bitCast(@atomicLoad(u32, &self.scope[j][i], .monotonic));
        };
    }

    /// D192: samples no block touches: the audio stays, the time module keeps recording.
    pub fn placedQuiet(self: *Shaper, l: []const f32, r: []const f32) void {
        self.live = .initEmpty();
        self.head_valid = false;
        self.xf_active = false;
        if (self.ring[0].len == 0) {
            self.count += l.len;
            return;
        }
        for (l, r) |a, b| self.writeRing(self.count, a, b);
    }

    pub inline fn placedSample(self: *Shaper, c: anytype, ask: anytype, x: i64, l: *f32, r: *f32) void {
        placed.sample(self, c, ask, x, l, r);
    }

    /// Fold one sample's |in| / |out| peaks onto the cycle for the scope.
    pub inline fn scopeSample(self: *Shaper, cyc: f64, in: [2]f64, ol: f32, or_: f32) void {
        const bin: usize = @min(scope_bins - 1, @as(usize, @intFromFloat((cyc - @floor(cyc)) * scope_bins)));
        if (bin != self.sc_bin) {
            if (self.sc_bin < scope_bins) for (0..2) |j| @atomicStore(u32, &self.scope[j][self.sc_bin], @bitCast(self.sc_peak[j]), .monotonic);
            self.sc_bin = bin;
            self.sc_peak = .{ 0, 0 };
        }
        self.sc_peak[0] = @max(self.sc_peak[0], @as(f32, @floatCast(@max(@abs(in[0]), @abs(in[1])))));
        self.sc_peak[1] = @max(self.sc_peak[1], @max(@abs(ol), @abs(or_)));
    }

    pub inline fn writeRing(self: *Shaper, n: u64, l: f32, r: f32) void {
        if (self.ring[0].len > 0) {
            const i: usize = @intCast(n & self.mask);
            self.ring[0][i] = l;
            self.ring[1][i] = r;
            self.filled = @min(self.filled + 1, self.mask + 1);
        }
        self.count = n + 1;
    }

    /// Per-target control at song-sample position x (see the file header).
    pub fn control(s: *const Shape, x: f64, w: f64, fs: f64, yo: ?f64) Ctl {
        const cyc = x / w + s.phase;
        const p = cyc - @floor(cyc);
        const y = yo orelse evalCurve(s, p);
        const depth: f64 = s.depth;
        var o: Ctl = .{ .c = 0 };
        for (&o.p, s.p) |*d, v| d.* = v;
        o.c = switch (s.target) {
            .volume => volumeGain(y, depth),
            .pan => panValue(y, depth),
            .filter_cutoff => cutoffPos(y, depth),
            .time => blk: {
                if (@round(s.p[0]) == P.time_look_back) break :blk depth * (1 - y) * w;
                const fine = time_fine_ms[@min(@as(usize, @intFromFloat(@max(0, @round(s.p[0])))), 3)];
                break :blk if (fine > 0) depth * (1 - y) * fine * 0.001 * fs else timeLookback(y, p, depth, w);
            },
            .width => widthFactor(y, depth, s.p[0]),
            .drive, .crush, .noise => amount(y, depth),
            .liquid => blk: {
                const cr = p + 0.5 * @as(f64, s.p[3]);
                o.c_r = liquidPos(if (yo != null) y else evalCurve(s, cr - @floor(cr)), depth);
                break :blk liquidPos(y, depth);
            },
            .pitch => pitchSemis(y, depth, s.p[0], s.p[1] >= 0.5),
        };
        return o;
    }

    pub fn apply(self: *Shaper, t: ShapeTarget, c: Ctl, n: u64, x: f64, in: [2]f64) [2]f64 {
        const warm = self.live.contains(t);
        self.live.insert(t);
        return switch (t) {
            .volume => .{ in[0] * c.c, in[1] * c.c },
            .pan => blk: {
                const g = panGains(c.c);
                break :blk .{ in[0] * g[0], in[1] * g[1] };
            },
            .filter_cutoff => self.filterSample(c.c, in, warm),
            .time => blk: {
                const wet = self.timeSample(c.c, n, in);
                const dry = c.p[1];
                if (dry == 0) break :blk wet;
                break :blk .{ wet[0] + (in[0] - wet[0]) * dry, wet[1] + (in[1] - wet[1]) * dry };
            },
            .width => widthSample(c, in),
            .drive => driveSample(c, in),
            .crush => self.crushSample(c, in, warm),
            .liquid => self.liquidSample(c, in, warm),
            .pitch => self.pitchSample(c, in, warm),
            .noise => self.noiseSample(c, x, in, warm),
        };
    }

    fn filterSample(self: *Shaper, v_target: f64, in: [2]f64, warm: bool) [2]f64 {
        if (!warm) {
            self.ic1 = .{ 0, 0 };
            self.ic2 = .{ 0, 0 };
            self.cut.snap(v_target);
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

    // ---- Shaper modules (D62)

    /// Width: M/S, only the side is scaled (mono compatible), then the output trim.
    pub fn widthSample(c: Ctl, in: [2]f64) [2]f64 {
        const m = 0.5 * (in[0] + in[1]);
        const s = 0.5 * (in[0] - in[1]) * c.c;
        const g = if (c.p[1] == 0) 1 else dbLin(c.p[1]);
        return .{ (m + s) * g, (m - s) * g };
    }

    /// Drive: the saturator's waveshaper curves (`sat.shape`, no oversampling: zero latency),
    /// drive = amount·Drive dB, wet = Mix·min(1, 8·amount) so amount 0 is bit-exact dry.
    pub fn driveSample(c: Ctl, in: [2]f64) [2]f64 {
        const a = c.c;
        if (a <= 0) return in;
        const g = dbLin(a * c.p[0]);
        const og = dbLin(c.p[2]);
        const curve: sat.Curve = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(c.p[1]), 0, 3))));
        const k = c.p[3] * @min(1, 8 * a);
        var out: [2]f64 = undefined;
        inline for (0..2) |ch| out[ch] = in[ch] + k * (sat.shape(curve, in[ch] * g) * og - in[ch]);
        return out;
    }

    /// Crush: bit depth 24 → Bits and hold factor 1 → Downsample (geometric) with the amount;
    /// anti-alias = 4-pole low-pass at the held rate's Nyquist before the hold and after it,
    /// faded in over the first ×2 of reduction so amount 0 stays bit-exact dry.
    fn crushSample(self: *Shaper, c: Ctl, in: [2]f64, warm: bool) [2]f64 {
        if (!warm) {
            self.cr_phase = 1;
            self.cr_pre = @splat(@splat(.{}));
            self.cr_post = @splat(@splat(.{}));
        }
        const a = c.c;
        const bits = crushBits(a, c.p[0]);
        const f = crushFactor(a, c.p[1]);
        const aa = c.p[2] >= 0.5;
        const kf = std.math.clamp(f - 1, 0, 1);
        const g = if (aa) @tan(std.math.pi * @min(0.45, 0.45 / f)) else 0;
        var xf = in;
        if (aa) inline for (0..2) |ch| {
            var y = in[ch];
            for (&self.cr_pre[ch], butter4_k) |*st, kk| y = st.tick(y, g, kk);
            xf[ch] = in[ch] + kf * (y - in[ch]);
        };
        if (self.cr_phase >= 1) {
            self.cr_held = xf;
            self.cr_phase -= 1;
        }
        self.cr_phase += 1 / f;
        var out: [2]f64 = undefined;
        inline for (0..2) |ch| {
            var w = quantize(self.cr_held[ch], bits);
            if (aa) {
                var y = w;
                for (&self.cr_post[ch], butter4_k) |*st, kk| y = st.tick(y, g, kk);
                w += kf * (y - w);
            }
            out[ch] = in[ch] + c.p[3] * (w - in[ch]);
        }
        return out;
    }

    /// Liquid: chorus / flanger (modulated delay with feedback, linear reads) or a 6-stage
    /// phaser; the sweep position is smoothed (1 ms) per channel; right channel follows the
    /// curve `Spread`·½ cycle later.
    fn liquidSample(self: *Shaper, c: Ctl, in: [2]f64, warm: bool) [2]f64 {
        if (!warm) {
            @memset(self.lq[0], 0);
            @memset(self.lq[1], 0);
            self.lq_wet = .{ 0, 0 };
            self.lq_ap = @splat(@splat(0));
            self.lq_v[0].snap(c.c);
            self.lq_v[1].snap(c.c_r);
        }
        const mode: usize = @intFromFloat(std.math.clamp(@round(c.p[0]), 0, 2));
        const fb = c.p[1];
        const mix = c.p[2];
        const tgt = [2]f64{ c.c, c.c_r };
        var out: [2]f64 = undefined;
        const n = self.lq_n;
        inline for (0..2) |ch| {
            self.lq_v[ch].set(tgt[ch]);
            const v = self.lq_v[ch].next();
            const val = liquidValue(mode, v);
            var wet: f64 = undefined;
            if (mode < 2) {
                const d = val * 0.001 * self.fs;
                wet = ringLinear(self.lq[ch], self.lq_mask, @as(f64, @floatFromInt(n)) - d);
                self.lq[ch][@intCast(n & self.lq_mask)] = @floatCast(in[ch] + fb * wet);
            } else {
                const t = @tan(std.math.pi * @min(val, 0.45 * self.fs) / self.fs);
                const ap = (t - 1) / (t + 1);
                var u = in[ch] + fb * self.lq_wet[ch];
                for (&self.lq_ap[ch]) |*z| {
                    const y = ap * u + z.*;
                    z.* = u - ap * y;
                    u = y;
                }
                wet = u;
            }
            self.lq_wet[ch] = wet;
            out[ch] = in[ch] + mix * (wet - in[ch]);
        }
        self.lq_n = n + 1;
        return out;
    }

    /// Pitch: dual-head delay-line shifter (two read heads ½ grain apart, sin²/cos² windows,
    /// cubic reads; polyphonic, zero latency). Semitones smoothed over 1 ms; below ½ st the
    /// shifted signal fades toward dry, so the rest position is bit-exact dry.
    fn pitchSample(self: *Shaper, c: Ctl, in: [2]f64, warm: bool) [2]f64 {
        if (!warm) {
            @memset(self.pt[0], 0);
            @memset(self.pt[1], 0);
            self.pt_n = 0;
            self.pt_phase = 0;
            self.pt_st.snap(c.c);
        }
        self.pt_st.set(c.c);
        const st = self.pt_st.next();
        const n = self.pt_n;
        inline for (0..2) |ch| self.pt[ch][@intCast(n & self.pt_mask)] = @floatCast(in[ch]);
        self.pt_n = n + 1;
        const e = @min(1, @abs(st) * 2) * c.p[3];
        if (e <= 0) return in;
        const ratio = fastm.pow(f64, 2, st / 12);
        const grain = std.math.clamp(c.p[2], 20, 100) * 0.001 * self.fs;
        self.pt_phase += (1 - ratio) / grain;
        self.pt_phase -= @floor(self.pt_phase);
        const ph2 = self.pt_phase + 0.5 - @floor(self.pt_phase + 0.5);
        const nf: f64 = @floatFromInt(n);
        const have: f64 = @floatFromInt(@min(n, self.pt_mask - 4));
        const r1 = nf - @min(pitch_d0 + self.pt_phase * grain, have);
        const r2 = nf - @min(pitch_d0 + ph2 * grain, have);
        const s1 = @sin(std.math.pi * self.pt_phase);
        const g1 = s1 * s1;
        var out: [2]f64 = undefined;
        inline for (0..2) |ch| {
            const y = g1 * ringCubic(self.pt[ch], self.pt_mask, r1) + (1 - g1) * ringCubic(self.pt[ch], self.pt_mask, r2);
            out[ch] = in[ch] + e * (y - in[ch]);
        }
        return out;
    }

    /// Noise: song-position white noise (`noiseAt`), Colour = one-pole low-pass (RMS kept),
    /// Stereo blends mono → independent, Follow scales it by the input envelope (10 ms).
    fn noiseSample(self: *Shaper, c: Ctl, x: f64, in: [2]f64, warm: bool) [2]f64 {
        if (!warm) {
            self.nz_lp = .{ 0, 0 };
            self.nz_env = 0;
        }
        const env_a = @exp(-1.0 / (0.01 * self.fs));
        self.nz_env = @max(@abs(in[0]), @abs(in[1])) + env_a * (self.nz_env - @max(@abs(in[0]), @abs(in[1])));
        const level = c.c * dbLin(c.p[0]) * (1 + c.p[3] * (@min(1, self.nz_env * 4) - 1));
        if (level <= 0) return in;
        const xi: i64 = @intFromFloat(@floor(x));
        const wl = noiseAt(xi, 0);
        const wr = wl + c.p[2] * (noiseAt(xi, 1) - wl);
        const al = std.math.clamp(c.p[1], 0, 1) * 0.95;
        const norm = 1 / @sqrt((1 - al) / (1 + al));
        var out: [2]f64 = undefined;
        inline for (0..2) |ch| {
            const w = if (ch == 0) wl else wr;
            self.nz_lp[ch] = (1 - al) * w + al * self.nz_lp[ch];
            out[ch] = in[ch] + level * self.nz_lp[ch] * norm;
        }
        return out;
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

// ---------------------------------------------------------------- Shaper modules (D62) tests

fn mkMod(target: ShapeTarget, rate: ShapeRate, depth: f32, pts: []const core.project.ShapePoint, p: [P.module_params]f32) Shape {
    var s: Shape = .{ .target = target, .rate = rate, .depth = depth, .n = @intCast(pts.len), .p = p };
    for (pts, 0..) |pt, i| s.points[i] = pt;
    std.debug.assert(s.valid());
    return s;
}

fn flatPts(y: f32) [2]core.project.ShapePoint {
    return .{ .{ .x = 0, .y = y }, .{ .x = 1, .y = y } };
}

/// Run `s` over noise in uneven engine-style blocks; returns (in, out) copies.
fn runModule(s: *const Shape, comptime N: usize, seed: u64, out_l: *[N]f32, out_r: *[N]f32) !void {
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 1);
    defer sh.deinit(gpa);
    sh.setShape(s);
    noise(out_l, seed);
    noise(out_r, seed + 1);
    render(&sh, 0, out_l, out_r);
}

fn goertzelDb(x: []const f32, hz: f64) f64 {
    const w = 2 * std.math.pi * hz / fs_t;
    const cw = 2 * @cos(w);
    var s1: f64 = 0;
    var s2: f64 = 0;
    for (x) |v| {
        const s0 = v + cw * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    const pw = s1 * s1 + s2 * s2 - cw * s1 * s2;
    return 10 * std.math.log10(pw / @as(f64, @floatFromInt(x.len * x.len)) + 1e-300);
}

test "module specs: forTarget rests flat, defaults are valid, specs line up with the kernel" {
    inline for (@typeInfo(ShapeTarget).@"enum".fields) |f| {
        const t: ShapeTarget = @enumFromInt(f.value);
        const s = Shape.forTarget(t);
        try testing.expect(s.valid());
        try testing.expect(P.moduleSpecs(t).len <= P.module_params);
    }
}

test "every module at rest (flat default) is bit-exact dry, in any block split" {
    const N = 20_000;
    inline for (@typeInfo(ShapeTarget).@"enum".fields) |f| {
        const t: ShapeTarget = @enumFromInt(f.value);
        // a 20 kHz low-pass is not a wire; liquid colours at any sweep position (Mix sets it)
        if (t == .filter_cutoff or t == .liquid) continue;
        const s = Shape.forTarget(t);
        var l: [N]f32 = undefined;
        var r: [N]f32 = undefined;
        try runModule(&s, N, 21, &l, &r);
        var il: [N]f32 = undefined;
        var ir: [N]f32 = undefined;
        noise(&il, 21);
        noise(&ir, 22);
        if (!std.mem.eql(f32, &il, &l) or !std.mem.eql(f32, &ir, &r)) {
            std.debug.print("module {s} is not transparent at rest\n", .{@tagName(t)});
            return error.TestUnexpectedResult;
        }
    }
}

test "width golden: M/S side scaling + trim vs analytic, -120 dBFS; y 0 is mono" {
    const N = 30_000;
    const s = mkMod(.width, .eighth, 0.8, &bendy, .{ 3, 3, 0, 0 });
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    try runModule(&s, N, 31, &l, &r);
    var il: [N]f32 = undefined;
    var ir: [N]f32 = undefined;
    noise(&il, 31);
    noise(&ir, 32);
    var ref_l: [N]f64 = undefined;
    var ref_r: [N]f64 = undefined;
    const g = std.math.pow(f64, 10, 3.0 / 20.0);
    for (0..N) |n| {
        const q = refShape(&s, @floatFromInt(n), 12_000);
        const u = 2 * q.y - 1;
        const tw = if (u < 0) 1 + u else 1 + 2 * u; // max 3
        const w = 1 + 0.8 * (tw - 1);
        const m = 0.5 * (@as(f64, il[n]) + ir[n]);
        const sd = 0.5 * (@as(f64, il[n]) - ir[n]);
        ref_l[n] = (m + w * sd) * g;
        ref_r[n] = (m - w * sd) * g;
    }
    try testing.expect(nullDb(&l, &ref_l) <= -120);
    try testing.expect(nullDb(&r, &ref_r) <= -120);
    // y = 0, depth 1: both channels equal (mono)
    const mono = mkMod(.width, .quarter, 1, &flatPts(0), .{ 2, 0, 0, 0 });
    try runModule(&mono, N, 33, &l, &r);
    for (l, r) |a, b| try testing.expectApproxEqAbs(a, b, 1e-7);
}

test "drive golden: sat curves x amount vs analytic, -120 dBFS" {
    const N = 20_000;
    for ([_]f32{ 0, 1, 2, 3 }) |curve| {
        const s = mkMod(.drive, .quarter, 0.9, &bendy, .{ 24, curve, -3, 0.8 });
        var l: [N]f32 = undefined;
        var r: [N]f32 = undefined;
        try runModule(&s, N, 41, &l, &r);
        var il: [N]f32 = undefined;
        var ir: [N]f32 = undefined;
        noise(&il, 41);
        noise(&ir, 42);
        var ref: [2][N]f64 = undefined;
        for (0..N) |n| {
            const q = refShape(&s, @floatFromInt(n), 24_000);
            const a = 0.9 * q.y;
            const g = std.math.pow(f64, 10, a * 24 / 20);
            const og = std.math.pow(f64, 10, -3.0 / 20.0);
            const k = 0.8 * @min(1, 8 * a);
            const c: sat.Curve = @enumFromInt(@as(u8, @intFromFloat(curve)));
            for ([_][]const f32{ &il, &ir }, 0..) |in, ch| {
                const x: f64 = in[n];
                ref[ch][n] = if (a <= 0) x else x + k * (sat.shape(c, x * g) * og - x);
            }
        }
        try testing.expect(nullDb(&l, &ref[0]) <= -120);
        try testing.expect(nullDb(&r, &ref[1]) <= -120);
    }
}

test "crush golden: bit depth exact, hold exact, anti-alias rejects the fold-down" {
    const N = 12_000;
    // full amount, 4 bits, no downsampling: round(x·8)/8
    {
        const s = mkMod(.crush, .quarter, 1, &flatPts(1), .{ 4, 1, 0, 1 });
        var l: [N]f32 = undefined;
        var r: [N]f32 = undefined;
        try runModule(&s, N, 51, &l, &r);
        var il: [N]f32 = undefined;
        noise(&il, 51);
        for (l, il) |o, x| try testing.expectEqual(@as(f32, @floatCast(@round(@as(f64, x) * 8) / 8)), o);
    }
    // full amount, 16 bits, hold ×4 without anti-alias: x[4⌊n/4⌋] quantised to 16 bits
    {
        const s = mkMod(.crush, .quarter, 1, &flatPts(1), .{ 16, 4, 0, 1 });
        var l: [N]f32 = undefined;
        var r: [N]f32 = undefined;
        try runModule(&s, N, 52, &l, &r);
        var il: [N]f32 = undefined;
        noise(&il, 52);
        for (l, 0..) |o, n| {
            const h: f64 = il[n - n % 4];
            try testing.expectEqual(@as(f32, @floatCast(@round(h * 32768) / 32768)), o);
        }
    }
    // a 14 kHz sine held ×8 (6 kHz) folds to 2 kHz; the anti-alias filter removes most of it
    {
        var alias: [2]f64 = undefined;
        for ([_]f32{ 0, 1 }, 0..) |aa, i| {
            const gpa = testing.allocator;
            var sh = try Shaper.prepare(gpa, fs_t, 0);
            defer sh.deinit(gpa);
            const s = mkMod(.crush, .quarter, 1, &flatPts(1), .{ 16, 8, aa, 1 });
            sh.setShape(&s);
            var l: [N]f32 = undefined;
            var r: [N]f32 = undefined;
            for (&l, &r, 0..) |*a, *b, n| {
                a.* = @floatCast(0.5 * @sin(2 * std.math.pi * 14_000 * @as(f64, @floatFromInt(n)) / fs_t));
                b.* = a.*;
            }
            sh.processAtSample(0, bpm_t, &l, &r);
            alias[i] = goertzelDb(l[2000..], 2000);
        }
        std.debug.print("[shaper crush] 14 kHz held x8: 2 kHz alias {d:.1} dB → {d:.1} dB with anti-alias\n", .{ alias[0], alias[1] });
        try testing.expect(alias[1] < alias[0] - 30);
    }
}

test "liquid golden: static flanger (feedback, mix) and phaser vs reference, -120 dBFS" {
    const N = 20_000;
    for ([_]f32{ 1, 2, 0 }) |mode| {
        const s = mkMod(.liquid, .quarter, 0.7, &flatPts(0.8), .{ mode, 0.6, 0.5, 0 });
        var l: [N]f32 = undefined;
        var r: [N]f32 = undefined;
        try runModule(&s, N, 61, &l, &r);
        var il: [N]f32 = undefined;
        var ir: [N]f32 = undefined;
        noise(&il, 61);
        noise(&ir, 62);
        const v = 0.5 + @as(f64, @as(f32, 0.7)) * (@as(f64, @as(f32, 0.8)) - 0.5);
        const m: usize = @intFromFloat(mode);
        const val = liquidValue(m, v);
        var ref: [2][N]f64 = undefined;
        for ([_][]const f32{ &il, &ir }, 0..) |in, ch| {
            var buf: [N]f64 = undefined;
            var ap: [phaser_stages]f64 = @splat(0);
            var last: f64 = 0;
            for (0..N) |n| {
                const x: f64 = in[n];
                var wet: f64 = undefined;
                if (m < 2) {
                    const pos = @as(f64, @floatFromInt(n)) - val * 0.001 * fs_t;
                    const fl0 = @floor(pos);
                    const fr = pos - fl0;
                    const k: i64 = @intFromFloat(fl0);
                    const a = if (k >= 0) buf[@intCast(k)] else 0;
                    const b = if (k + 1 >= 0) buf[@intCast(k + 1)] else 0;
                    wet = a + (b - a) * fr;
                    buf[n] = @as(f64, @as(f32, @floatCast(x + 0.6 * wet)));
                } else {
                    const t = @tan(std.math.pi * val / fs_t);
                    const c = (t - 1) / (t + 1);
                    var u = x + 0.6 * last;
                    for (&ap) |*z| {
                        const y = c * u + z.*;
                        z.* = u - c * y;
                        u = y;
                    }
                    wet = u;
                }
                last = wet;
                ref[ch][n] = x + 0.5 * (wet - x);
            }
        }
        try testing.expect(nullDb(&l, &ref[0]) <= -120);
        try testing.expect(nullDb(&r, &ref[1]) <= -120);
    }
}

test "pitch: +12 / -12 st moves a sine an octave; snap rounds; rest is dry" {
    const N = 24_000;
    for ([_]struct { y: f32, hz: f64 }{ .{ .y = 1, .hz = 880 }, .{ .y = 0, .hz = 220 } }) |cs| {
        const gpa = testing.allocator;
        var sh = try Shaper.prepare(gpa, fs_t, 0);
        defer sh.deinit(gpa);
        const s = mkMod(.pitch, .quarter, 1, &flatPts(cs.y), .{ 12, 1, 50, 1 });
        sh.setShape(&s);
        var l: [N]f32 = undefined;
        var r: [N]f32 = undefined;
        for (&l, &r, 0..) |*a, *b, n| {
            a.* = @floatCast(0.5 * @sin(2 * std.math.pi * 440 * @as(f64, @floatFromInt(n)) / fs_t));
            b.* = a.*;
        }
        sh.processAtSample(0, bpm_t, &l, &r);
        const want = goertzelDb(l[6000..], cs.hz);
        const orig = goertzelDb(l[6000..], 440);
        std.debug.print("[shaper pitch] 440 Hz → {d:.0} Hz: {d:.1} dB vs 440 Hz left {d:.1} dB\n", .{ cs.hz, want, orig });
        try testing.expect(want > orig + 20);
    }
    try testing.expectEqual(@as(f64, 5), pitchSemis(0.7, 1, 12, true)); // 4.8 → 5
    try testing.expectApproxEqAbs(@as(f64, 4.8), pitchSemis(0.7, 1, 12, false), 1e-12);
}

test "noise: song-position noise, level x amount; a render from any start matches" {
    const N = 10_000;
    const s = mkMod(.noise, .quarter, 1, &flatPts(0.5), .{ -6, 0, 1, 0 });
    const gpa = testing.allocator;
    var a = try Shaper.prepare(gpa, fs_t, 0);
    defer a.deinit(gpa);
    var b = try Shaper.prepare(gpa, fs_t, 0);
    defer b.deinit(gpa);
    a.setShape(&s);
    b.setShape(&s);
    var l: [N]f32 = @splat(0);
    var r: [N]f32 = @splat(0);
    a.processAtSample(0, bpm_t, &l, &r);
    const lvl = 0.5 * std.math.pow(f64, 10, -6.0 / 20.0);
    for (l, r, 0..) |x, y, n| {
        try testing.expectEqual(@as(f32, @floatCast(lvl * noiseAt(@intCast(n), 0))), x);
        try testing.expectEqual(@as(f32, @floatCast(lvl * noiseAt(@intCast(n), 1))), y);
    }
    var l2: [N - 3000]f32 = @splat(0);
    var r2: [N - 3000]f32 = @splat(0);
    b.processAtSample(3000, bpm_t, &l2, &r2);
    try testing.expectEqualSlices(f32, l[3000..], &l2);
    // noise is roughly uniform: mean ≈ 0, rms ≈ 1/√3
    var sum: f64 = 0;
    var sq: f64 = 0;
    for (0..100_000) |i| {
        const v = noiseAt(@intCast(i), 0);
        sum += v;
        sq += v * v;
    }
    try testing.expectApproxEqAbs(@as(f64, 0), sum / 100_000, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 1.0 / 3.0), sq / 100_000, 0.01);
}

test "time module fine range: a flat curve is a fixed lookback (10 ms = 480 samples)" {
    const N = 5_000;
    const s = mkMod(.time, .quarter, 1, &flatPts(0.5), .{ 2, 0, 0, 0 });
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    try runModule(&s, N, 71, &l, &r);
    var il: [N]f32 = undefined;
    noise(&il, 71);
    for (l[240..], 240..) |o, n| try testing.expectEqual(il[n - 240], o);
}

test "time module look back: reads the previous cycle; Dry blends the input in" {
    const N = 40_000;
    const w: usize = 24_000; // a quarter at 120 BPM, 48 kHz
    var il: [N]f32 = undefined;
    noise(&il, 72);
    for ([_]f32{ 0, 0.25 }) |dry| {
        // y 0.25 = three quarters of a cycle back: at the start of a cycle that is the cycle before
        const s = mkMod(.time, .quarter, 1, &flatPts(0.25), .{ P.time_look_back, dry, 0, 0 });
        var l: [N]f32 = undefined;
        var r: [N]f32 = undefined;
        try runModule(&s, N, 72, &l, &r);
        const d = w * 3 / 4;
        for (l[d + 240 ..], d + 240..) |o, n| try testing.expectApproxEqAbs(il[n - d] * (1 - dry) + il[n] * dry, o, 1e-6);
    }
}

test "offline == realtime: every module renders the same in one block and in uneven blocks" {
    const N = 30_000;
    inline for (@typeInfo(ShapeTarget).@"enum".fields) |f| {
        const t: ShapeTarget = @enumFromInt(f.value);
        var s = Shape.forTarget(t);
        s.n = bendy.len;
        for (bendy, 0..) |pt, i| s.points[i] = pt;
        s.depth = 0.9;
        s.rate = .eighth;
        const gpa = testing.allocator;
        var a = try Shaper.prepare(gpa, fs_t, 1);
        defer a.deinit(gpa);
        var b = try Shaper.prepare(gpa, fs_t, 1);
        defer b.deinit(gpa);
        a.setShape(&s);
        b.setShape(&s);
        var l1: [N]f32 = undefined;
        var r1: [N]f32 = undefined;
        noise(&l1, 81);
        noise(&r1, 82);
        var l2 = l1;
        var r2 = r1;
        a.processAtSample(0, bpm_t, &l1, &r1);
        render(&b, 0, &l2, &r2);
        if (!std.mem.eql(f32, &l1, &l2) or !std.mem.eql(f32, &r1, &r2)) {
            std.debug.print("module {s}: block split changes the output\n", .{@tagName(t)});
            return error.TestUnexpectedResult;
        }
    }
}

test "module changes mid-block stay click-free (blend, mode dip, kind crossfade)" {
    const sine_d = 2 * std.math.pi * 200 / fs_t * 0.5;
    const liq = mkMod(.liquid, .quarter, 1, &flatPts(0.5), .{ 1, 0.5, 0.5, 0.5 });
    var liq_ph = liq;
    liq_ph.p[0] = 2; // flanger → phaser: dip
    var liq_fb = liq;
    liq_fb.p[1] = -0.5; // feedback only: blend
    const crush = mkMod(.crush, .quarter, 1, &flatPts(0.6), .{ 6, 4, 1, 1 });
    const width = mkMod(.width, .quarter, 1, &flatPts(0.9), .{ 2, 0, 0, 0 });
    const pitch = mkMod(.pitch, .quarter, 1, &flatPts(0.75), .{ 12, 1, 50, 1 });
    const drive = mkMod(.drive, .quarter, 1, &flatPts(0.7), .{ 18, 0, 0, 1 });
    // bound: the louder of the two settings' own steady-state max step, + 20 %
    const pairs = [_][2]Shape{ .{ liq, liq_ph }, .{ liq, liq_fb }, .{ Shape.forTarget(.volume), drive }, .{ width, Shape.forTarget(.width) }, .{ Shape.forTarget(.pitch), pitch }, .{ Shape.forTarget(.volume), crush } };
    for (pairs) |pr| {
        const s0 = try runChange(.{ .from = pr[0], .to = pr[0], .sine = true, .bound = 0 }, 5);
        const s1 = try runChange(.{ .from = pr[1], .to = pr[1], .sine = true, .bound = 0 }, 5);
        const bound = @max(@max(s0, s1), sine_d) * 1.2 + 0.002;
        const d = try runChange(.{ .from = pr[0], .to = pr[1], .sine = true, .bound = bound }, 5);
        if (d > bound) std.debug.print("change {s}->{s}: max delta {d:.5} > {d:.5}\n", .{ @tagName(pr[0].target), @tagName(pr[1].target), d, bound });
        try testing.expect(d <= bound);
    }
}

test "D63 curve input: an external curve replaces the points, sample for sample" {
    const N = 4096;
    const gpa = testing.allocator;
    var sh = try Shaper.prepare(gpa, fs_t, 0);
    defer sh.deinit(gpa);
    const s = mkShape(.volume, .quarter, 1, 0, &bendy);
    sh.setShape(&s);
    var ext: [N]f32 = undefined;
    for (&ext, 0..) |*e, n| e.* = @floatCast(0.5 + 0.5 * @sin(@as(f64, @floatFromInt(n)) * 0.01));
    var l: [N]f32 = @splat(0.5);
    var r: [N]f32 = @splat(0.5);
    sh.ext = &ext;
    sh.processAtSample(0, bpm_t, &l, &r);
    sh.ext = null;
    for (l, ext) |o, e| try testing.expectEqual(@as(f32, @floatCast(0.5 * @as(f64, e))), o);
}

test "D63 CPU per shaper node (informative; -Doptimize=ReleaseFast for real numbers)" {
    const n = 512;
    const secs = 1;
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    inline for (@typeInfo(ShapeTarget).@"enum".fields) |f| {
        const gpa = testing.allocator;
        var sh = try Shaper.prepare(gpa, fs_t, 1);
        defer sh.deinit(gpa);
        var s = Shape.forTarget(@enumFromInt(f.value));
        s.n = bendy.len;
        for (bendy, 0..) |pt, i| s.points[i] = pt;
        s.rate = .eighth;
        sh.setShape(&s);
        const t0 = std.Io.Clock.awake.now(testing.io);
        var blk: usize = 0;
        while (blk < secs * 48_000 / n) : (blk += 1) {
            for (&l, &r, 0..) |*a, *b, i| {
                a.* = @floatCast(0.5 * @sin(@as(f64, @floatFromInt(blk * n + i)) * 0.05));
                b.* = a.*;
            }
            sh.processAtSample(@floatFromInt(blk * n), bpm_t, &l, &r);
        }
        const ns: u64 = @intCast(t0.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds);
        std.debug.print("[shaper cpu] {s}: {d:.2} % of one core (stereo, 48 kHz)\n", .{ f.name, @as(f64, @floatFromInt(ns)) / 1e9 / secs * 100 });
    }
}

test {
    _ = placed;
}
