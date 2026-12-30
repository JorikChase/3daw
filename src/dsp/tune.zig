//! Hard-tune pitch correction (M5, D16/D18, D82–D87, R38): detect → correct → GCI TD-PSOLA.
//!
//!  - Detection: `pyin.Detector` (Live, 5.3 ms hop) or `swiftf0.Stream` + pYIN refinement (Mix,
//!    6-slice spread, ≤ 160 ms total Mix latency).
//!  - Correction (`Corrector`, once per frame): key/scale or graph-note target, hysteresis,
//!    retune speed, humanize, Flex-Tune tolerance curve (param 12), vibrato keep/add.
//!  - Shifting (`Tune`): causal GCI-synchronous TD-PSOLA (Zero-Frequency Resonator + 6th-order
//!    LPC residual peak refinement + fixed `EpochRing`) with pitch-synchronous asymmetric Hann
//!    windowing. Formant preservation/shifting uses Röbel & Rodet iterative True-Envelope
//!    cepstral warping (`N = 2048` in Mix, fast `N = 1024` in Live when formant warp != 1, and
//!    zero-FFT fast path when `formant == 1` and `formant_shift == 0`). High-passed aperiodic
//!    residual blend (`Breathiness`, param 13) restores natural air on tuned vocals.
//!  - Unvoiced input bypasses the shifter: a 5 ms linear crossfade to the dry signal, delayed by
//!    the same latency. Settled on "unvoiced" the output is the input, bit for bit.
//!  - RT-safe after `init`: zero allocations, zero locks, zero syscalls; deterministic across all
//!    block sizes (`offline == realtime` bit-exact).
const std = @import("std");
const fastm = @import("fastm.zig");
const pyin = @import("pyin.zig");
const swiftf0 = @import("swiftf0.zig");
const calib = @import("calib.zig");
const fft = @import("fft.zig");
const core = @import("core");

/// Reserved `core.fx.tune` slots 12–14 (R38 §3.2): Flex-Tune, Breathiness, Voice Range.
pub const param_flex_tune: usize = 12;
pub const param_breathiness: usize = 13;
pub const param_voice_range: usize = 14;

pub const VoiceRange = enum(u8) {
    auto = 0,
    soprano = 1,
    alto = 2,
    tenor = 3,
    baritone = 4,
    bass = 5,

    pub const Bounds = struct { fmin: f64, fmax: f64, max_co: usize };

    pub fn bounds(r: VoiceRange) Bounds {
        return switch (r) {
            .auto => .{ .fmin = 70, .fmax = 1600, .max_co = 160 },
            .soprano => .{ .fmin = 190, .fmax = 1400, .max_co = 72 },
            .alto => .{ .fmin = 140, .fmax = 1000, .max_co = 96 },
            .tenor => .{ .fmin = 100, .fmax = 750, .max_co = 128 },
            .baritone => .{ .fmin = 75, .fmax = 550, .max_co = 150 },
            .bass => .{ .fmin = 55, .fmax = 420, .max_co = 160 },
        };
    }
};

pub const Scale = enum(u8) {
    chromatic,
    major,
    minor,
    harmonic_minor,
    dorian,
    mixolydian,
    major_pentatonic,
    minor_pentatonic,
    blues,

    /// Pitch classes relative to the key (bit i = i semitones above the key).
    pub fn mask(s: Scale) u12 {
        return switch (s) {
            .chromatic => 0xfff,
            .major => bits(&.{ 0, 2, 4, 5, 7, 9, 11 }),
            .minor => bits(&.{ 0, 2, 3, 5, 7, 8, 10 }),
            .harmonic_minor => bits(&.{ 0, 2, 3, 5, 7, 8, 11 }),
            .dorian => bits(&.{ 0, 2, 3, 5, 7, 9, 10 }),
            .mixolydian => bits(&.{ 0, 2, 4, 5, 7, 9, 10 }),
            .major_pentatonic => bits(&.{ 0, 2, 4, 7, 9 }),
            .minor_pentatonic => bits(&.{ 0, 3, 5, 7, 10 }),
            .blues => bits(&.{ 0, 3, 5, 6, 7, 10 }),
        };
    }

    fn bits(comptime xs: []const u4) u12 {
        var m: u12 = 0;
        for (xs) |x| m |= @as(u12, 1) << x;
        return m;
    }
};

/// Device settings from the project model: a tune device's `Device.fx` values (real units,
/// indices `core.fx.tune`).
/// Detector mode (D82–D84). `live`: calibrated realtime pYIN, ≈ 12 ms device latency (D83).
/// `mix`: SwiftF0 at full look-ahead (≈ 212 ms at 48 kHz), for recorded tracks where the host
/// compensates the latency (D84). The device param "Mode" (Auto / Live / Mix) resolves to one of
/// these; Auto = Live on an armed or monitored track, Mix otherwise (engine/fx.zig).
pub const Mode = enum(u8) { live, mix };

/// A graph-editor note edit (D82 graph path), in input samples on the song timeline.
pub const NoteEdit = struct {
    start: i64,
    end: i64,
    /// Target pitch, MIDI (float: cents allowed). NaN = the device's key/scale decides.
    target: f32 = std.math.nan(f32),
    /// Per-note retune amount: 0 = leave the note as sung, 1 = all the way to the target.
    amount: f32 = 1,
    /// Per-note retune speed, ms; < 0 = the device's.
    speed_ms: f32 = -1,
    /// Keep this much of the note's own drift and vibrato (0..1); < 0 = the device's.
    keep: f32 = -1,
};

/// Device settings from the project model: a tune device's `Device.fx` values (real units,
/// indices `core.fx.tune`). `armed` resolves Mode = Auto (Live when the track is armed).
pub fn paramsOf(p: *const [core.fx.max_params]f32) Params {
    return paramsOfArmed(p, false);
}

pub fn paramsOfArmed(p: *const [core.fx.max_params]f32, armed: bool) Params {
    const T = core.fx.tune;
    var o: Params = .{
        .key = @intFromFloat(std.math.clamp(@round(p[T.key]), 0, 11)),
        .scale = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[T.scale]), 0, @as(f32, @floatFromInt(core.fx.scale_names.len - 1)))))),
        .speed_ms = std.math.clamp(p[T.speed], 0, 400),
        .humanize = std.math.clamp(p[T.humanize], 0, 1),
        .mix = std.math.clamp(p[T.mix], 0, 1),
        .formant = std.math.clamp(p[T.formant], 0, 1),
        .mode = modeOf(p, armed),
        .formant_shift = std.math.clamp(p[T.formant_shift], -12, 12),
        .vib_keep = std.math.clamp(p[T.vib_keep], 0, 1),
        .vib_depth = std.math.clamp(p[T.vib_depth], 0, 100),
        .vib_rate = std.math.clamp(p[T.vib_rate], 3, 9),
        .sensitivity = std.math.clamp(p[T.sensitivity], 0.05, 0.95),
        .flex_tune = std.math.clamp(p[param_flex_tune], 0, 1),
        .breathiness = std.math.clamp(p[param_breathiness], 0, 1),
        .voice_range = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[param_voice_range]), 0, 5)))),
    };
    if (p[T.cal_learned] >= 0.5) {
        for (&o.curve, 0..) |*v, i| v.* = std.math.clamp(p[T.cal0 + i], 0, 1);
    }
    return o;
}

/// The resolved detector mode of a tune device's params (Auto → Live when armed).
pub fn modeOf(p: *const [core.fx.max_params]f32, armed: bool) Mode {
    return switch (@as(u8, @intFromFloat(std.math.clamp(@round(p[core.fx.tune.mode]), 0, 2)))) {
        1 => .live,
        2 => .mix,
        else => if (armed) .live else .mix,
    };
}

comptime {
    // the device's Scale choices are these, in this order
    const a = @typeInfo(Scale).@"enum".fields;
    std.debug.assert(a.len == core.fx.scale_names.len);
    std.debug.assert(core.fx.tune_cal_default.len == calib.bins);
    for (core.fx.tune_cal_default, calib.default) |x, y| std.debug.assert(x == y);
}

pub const Params = struct {
    /// Key root pitch class, 0 = C .. 11 = B.
    key: u4 = 0,
    scale: Scale = .chromatic,
    /// Retune speed: time constant of the correction, ms (0 = instant, ≤ 400).
    speed_ms: f32 = 0,
    /// 0..1: how much sustained notes are left alone (adds up to 300 ms to the time constant).
    humanize: f32 = 0,
    /// Wet/dry, 0..1.
    mix: f32 = 1,
    /// Formant preservation, 0..1 (1 = formants stay where they are).
    formant: f32 = 1,
    /// Extra formant shift in semitones (throat length), independent of the pitch.
    formant_shift: f32 = 0,
    /// Forced target MIDI note (from a MIDI track later); -1 = use key/scale.
    target_note: i16 = -1,
    /// Concert pitch of A4.
    a4_hz: f32 = 440,
    mode: Mode = .live,
    /// Share of the singer's own vibrato / drift kept through the correction (0 = flattened).
    vib_keep: f32 = 0,
    /// Added vibrato, cents (0 = off), and its rate in Hz. Fades in over 250 ms of a held note.
    vib_depth: f32 = 0,
    vib_rate: f32 = 5.5,
    /// Calibrated voicing probability below which a frame is left dry (D85).
    sensitivity: f32 = 0.5,
    /// R38 param 12: Flex-Tune expressive tolerance (0..1; 0 = standard).
    flex_tune: f32 = 0,
    /// R38 param 13: High-passed (>2.5 kHz) aperiodic residual blend (0..1; 0 = off).
    breathiness: f32 = 0,
    /// R38 param 14: Voice Range pitch & cepstral lifter bounds (Auto / Soprano..Bass).
    voice_range: VoiceRange = .auto,
    /// Voicing calibration of the live detector (`calib.zig`; D87 per-singer curves).
    curve: calib.Curve = calib.default,
    /// Graph-editor note edits, sorted by start, on the song timeline (input samples), and the
    /// song sample of this block's first input sample (null = no timeline: edits ignored).
    edits: []const NoteEdit = &.{},
    song0: ?i64 = null,
};

/// Largest correction, semitones (the shifter's grain overlap and the latency are sized for it).
pub const max_shift: f32 = 4;
/// Largest graph-editor correction (a dragged note), semitones.
pub const max_edit_shift: f32 = 12;
const hysteresis: f64 = 0.15; // semitones past the midpoint before a held note lets go
const humanize_max_s: f64 = 0.3;

pub const Step = struct { ratio: f64, note: i16 };

pub const Corrector = struct {
    note: i16 = -1,
    active: bool = false,
    held: f64 = 0,
    c_s: f64 = 0,
    /// Slow pitch centre of the current note (MIDI), for vibrato keep.
    m_lp: f64 = 0,
    vib_ph: f64 = 0,

    pub fn reset(c: *Corrector) void {
        c.* = .{};
    }

    /// One frame: returns the frequency ratio to apply and the target note (−1 if unvoiced).
    pub fn step(c: *Corrector, p: Params, f0: f64, voiced: bool, hop_s: f64) Step {
        return c.stepEdit(p, f0, voiced, hop_s, null);
    }

    pub fn stepEdit(c: *Corrector, p: Params, f0: f64, voiced: bool, hop_s: f64, edit: ?NoteEdit) Step {
        if (!voiced or !(f0 > 0)) {
            c.active = false;
            return .{ .ratio = 1, .note = -1 };
        }
        const m = 69 + 12 * @log2(f0 / p.a4_hz);
        var target_f: f64 = undefined;
        var target: i16 = undefined;
        var amount: f64 = 1;
        var speed: f64 = p.speed_ms;
        var keep: f64 = p.vib_keep;
        var limit: f64 = max_shift;
        if (edit) |e| {
            amount = std.math.clamp(@as(f64, e.amount), 0, 1);
            if (e.speed_ms >= 0) speed = e.speed_ms;
            if (e.keep >= 0) keep = std.math.clamp(@as(f64, e.keep), 0, 1);
            limit = max_edit_shift;
        }
        if (edit != null and !std.math.isNan(edit.?.target)) {
            target_f = edit.?.target;
            target = @intFromFloat(@round(target_f));
        } else if (p.target_note >= 0) {
            target = p.target_note;
            target_f = @floatFromInt(target);
        } else {
            const msk = p.scale.mask();
            const near = nearest(msk, p.key, m);
            // a held note lets go only when another allowed note is closer by `hysteresis`
            const keep_note = c.active and c.note >= 0 and allowed(msk, p.key, c.note) and
                @abs(m - @as(f64, @floatFromInt(c.note))) < @abs(m - @as(f64, @floatFromInt(near))) + hysteresis;
            target = if (keep_note) c.note else near;
            target_f = @floatFromInt(target);
        }
        if (target != c.note or !c.active) {
            c.held = 0;
            c.m_lp = m;
            c.vib_ph = 0;
        } else c.held += hop_s;
        c.note = target;
        // slow centre (2 Hz one-pole): vibrato and fast drift ride on top of it
        c.m_lp += (m - c.m_lp) * (1 - @exp(-hop_s * 2 * std.math.pi * 2.0));
        // vibrato keep: correct the centre only, the deviation from it passes through
        const m_eff = m - keep * (m - c.m_lp);
        const corr = (target_f - m_eff) * amount;
        const flex = std.math.clamp(@as(f64, p.flex_tune), 0, 1);
        const flex_g: f64 = if (flex > 0) blk: {
            const w_flex = 0.45 * flex;
            const u = @abs(m_eff - target_f) / @max(w_flex, 1e-4);
            break :blk (u * u) / (1.0 + u * u);
        } else 1.0;
        if (!c.active) {
            c.c_s = corr * flex_g;
        } else {
            const tau = @max(speed, 0) / 1000 +
                std.math.clamp(@as(f64, p.humanize), 0, 1) * humanize_max_s * @min(1, c.held / humanize_max_s);
            if (tau <= 0) {
                if (flex > 0) {
                    const tau_f = (1.0 - flex_g) * 0.08;
                    if (tau_f <= 1e-5) c.c_s = corr else c.c_s += (corr - c.c_s) * (1 - @exp(-hop_s / tau_f));
                } else {
                    c.c_s = corr;
                }
            } else {
                const alpha = (1 - @exp(-hop_s / tau)) * flex_g;
                c.c_s += (corr - c.c_s) * alpha;
            }
        }
        c.active = true;
        var cs = std.math.clamp(c.c_s, -limit, limit);
        if (p.vib_depth > 0) {
            c.vib_ph += 2 * std.math.pi * @as(f64, p.vib_rate) * hop_s;
            const fade = std.math.clamp(c.held / 0.25, 0, 1);
            cs += fade * @as(f64, p.vib_depth) / 100 * @sin(c.vib_ph);
        }
        return .{ .ratio = fastm.pow(f64, 2, cs / 12), .note = target };
    }

    fn allowed(msk: u12, key: u4, note: i16) bool {
        const pc: u4 = @intCast(@mod(note - @as(i16, key), 12));
        return msk & (@as(u12, 1) << pc) != 0;
    }

    fn nearest(msk: u12, key: u4, m: f64) i16 {
        const base: i16 = @intFromFloat(@round(m));
        var best: i16 = base;
        var bd: f64 = std.math.inf(f64);
        var d: i16 = -6;
        while (d <= 6) : (d += 1) {
            const n = base + d;
            if (!allowed(msk, key, n)) continue;
            const dist = @abs(m - @as(f64, @floatFromInt(n)));
            if (dist < bd) {
                bd = dist;
                best = n;
            }
        }
        return best;
    }
};

const ring = 32768; // ≥ Mix latency + 2 periods at 96 kHz (2^15 at 48 kHz = 683 ms)
const mask = ring - 1;
const n_recs = 256;

const Rec = struct { center: i64, period: f64, voiced: bool, ratio: f64, f0: f32, note: i16 };

/// Mix: pYIN frames kept for refinement (≥ SwiftF0 look-ahead / pYIN hop: 180 ms / 5.3 ms).
const py_ring = 64;
const PyFrame = struct { center: i64 = 0, n: u8 = 0, c: [8]pyin.Candidate = undefined };
/// Mix: a pYIN candidate this close to SwiftF0's pitch (cents) refines it.
const refine_c: f64 = 35;

/// Live-mode device latency: 12 ms (D83 < 15 ms). The detector's frames are ≈ 17 ms behind the
/// newest input, so the shifter uses the newest pitch it has ("hold"; R21 E2: predicting it
/// instead gains ~1.5 c) and reads grains from past periods when the period is longer than
/// the latency.
pub fn liveLatency(fs: f64) usize {
    return @intFromFloat(@round(0.012 * fs));
}

/// Shifter margin in Mix mode (R38 §2.2): one GCI-anchored right half-period plus 0.15 safety.
/// Combined with SwiftF0's 142.35 ms look-ahead this keeps Mix latency ≤ 160 ms (158.8 ms @ 48 kHz).
fn grainMargin(fs: f64) usize {
    return @as(usize, @intFromFloat(@ceil(1.15 * fs / pyin.fmin_default))) + 2;
}

// ---------------------------------------------------------------- GCI epoch tracker (R38 §1.2)

const gci_ring = 4096;
const gci_mask = gci_ring - 1;
const epoch_ring = 512;
const epoch_mask = epoch_ring - 1;

pub const Epoch = struct {
    pos: f64 = 0,
    left: f32 = 240,
    right: f32 = 240,
};

/// Streaming causal GCI (glottal-closure-instant) epoch tracker: pre-emphasis + 6th-order
/// Levinson-Durbin LPC residual + Zero-Frequency Resonator (ZFR) with O(1) prefix-sum local
/// trend removal + polarity-aligned sub-sample residual peak refinement. Zero allocations.
const GciTracker = struct {
    fs: f64 = 48_000,
    pre_a: f32 = 0.97,
    x_prev: f32 = 0,
    d_ring: [gci_ring]f32 = @splat(0),
    res_ring: [gci_ring]f32 = @splat(0),
    lpc_a: [6]f32 = @splat(0),
    lpc_since: usize = 0,
    lpc_hop: usize = 256,

    zfr_c1: f64 = 0,
    zfr_c2: f64 = 0,
    y1_1: f64 = 0,
    y1_2: f64 = 0,
    y2_1: f64 = 0,
    y2_2: f64 = 0,
    y2_ring: [gci_ring]f64 = @splat(0),
    y2_pref: [gci_ring]f64 = @splat(0),
    y2_sum: f64 = 0,
    z_prev: f64 = 0,

    pol_pos: f32 = 0,
    pol_neg: f32 = 0,
    period_est: f64 = 240,
    half_w: usize = 150,

    epochs: [epoch_ring]Epoch = @splat(.{}),
    n_epoch: i64 = 0,

    fn reset(g: *GciTracker, fs: f64, hop: usize) void {
        g.fs = fs;
        g.pre_a = @floatCast(fastm.pow(f64, 0.97, 48_000.0 / fs));
        g.x_prev = 0;
        @memset(&g.d_ring, 0);
        @memset(&g.res_ring, 0);
        @memset(&g.lpc_a, 0);
        g.lpc_since = 0;
        g.lpc_hop = @max(64, hop);
        const r_zfr = fastm.pow(f64, 0.992, 48_000.0 / fs);
        g.zfr_c1 = 2.0 * r_zfr;
        g.zfr_c2 = r_zfr * r_zfr;
        g.y1_1 = 0;
        g.y1_2 = 0;
        g.y2_1 = 0;
        g.y2_2 = 0;
        @memset(&g.y2_ring, 0);
        @memset(&g.y2_pref, 0);
        g.y2_sum = 0;
        g.z_prev = 0;
        g.pol_pos = 0;
        g.pol_neg = 0;
        g.period_est = fs / 200.0;
        g.half_w = std.math.clamp(@as(usize, @intFromFloat(@round(0.625 * g.period_est))), 8, 700);
        g.n_epoch = 0;
    }

    fn setPeriod(g: *GciTracker, period: f64) void {
        const lo = g.fs / 1600.0;
        const hi = g.fs / 55.0;
        const clamped = std.math.clamp(period, lo, hi);
        g.period_est = 0.7 * g.period_est + 0.3 * clamped;
    }

    fn updateLpc(g: *GciTracker, t: i64) void {
        const win: usize = @min(g.lpc_hop, 512);
        var r: [7]f64 = @splat(0);
        var k: usize = 0;
        while (k < 7) : (k += 1) {
            var acc: f64 = 0;
            var j: usize = k;
            while (j < win) : (j += 1) {
                const a = g.d_ring[@intCast((t - @as(i64, @intCast(j))) & gci_mask)];
                const b = g.d_ring[@intCast((t - @as(i64, @intCast(j - k))) & gci_mask)];
                acc += @as(f64, a) * @as(f64, b);
            }
            r[k] = acc;
        }
        if (r[0] <= 1e-12) {
            @memset(&g.lpc_a, 0);
            return;
        }
        // Levinson-Durbin recursion (order 6) with tiny diagonal loading for stability on pure sines
        var err = r[0] * 1.0001;
        var a: [6]f64 = @splat(0);
        var prev: [6]f64 = @splat(0);
        for (0..6) |m| {
            var num: f64 = r[m + 1];
            for (0..m) |j| num += a[j] * r[m - j];
            const refl = std.math.clamp(-num / @max(err, 1e-24), -0.98, 0.98);
            prev = a;
            a[m] = refl;
            for (0..m) |j| a[j] = prev[j] + refl * prev[m - 1 - j];
            err *= (1.0 - refl * refl);
            if (err <= 1e-24) break;
        }
        for (0..6) |j| g.lpc_a[j] = @floatCast(a[j]);
    }

    fn pushEpoch(g: *GciTracker, pos: f64) void {
        const T0 = g.period_est;
        var left: f32 = @floatCast(T0);
        if (g.n_epoch > 0) {
            const p = &g.epochs[@intCast((g.n_epoch - 1) & epoch_mask)];
            const dt = std.math.clamp(pos - p.pos, 0.5 * T0, 1.8 * T0);
            p.right = @floatCast(dt);
            left = @floatCast(dt);
        }
        g.epochs[@intCast(g.n_epoch & epoch_mask)] = .{
            .pos = pos,
            .left = left,
            .right = @floatCast(T0),
        };
        g.n_epoch += 1;
    }

    fn push(g: *GciTracker, t: i64, x: f32) void {
        const d = x - g.pre_a * g.x_prev;
        g.x_prev = x;
        const idx: usize = @intCast(t & gci_mask);
        g.d_ring[idx] = d;

        g.lpc_since += 1;
        if (g.lpc_since >= g.lpc_hop and t >= @as(i64, @intCast(g.lpc_hop))) {
            g.lpc_since = 0;
            g.updateLpc(t);
        }

        var e: f32 = d;
        inline for (0..6) |k| {
            e += g.lpc_a[k] * g.d_ring[@intCast((t - @as(i64, @intCast(k + 1))) & gci_mask)];
        }
        g.res_ring[idx] = e;

        // ZFR cascaded leaky double-integrator (scaled by 1e-4 to keep f64 values O(1))
        const y1 = g.zfr_c1 * g.y1_1 - g.zfr_c2 * g.y1_2 + @as(f64, d) * 1e-4;
        g.y1_2 = g.y1_1;
        g.y1_1 = y1;
        const y2 = g.zfr_c1 * g.y2_1 - g.zfr_c2 * g.y2_2 + y1;
        g.y2_2 = g.y2_1;
        g.y2_1 = y2;
        g.y2_ring[idx] = y2;
        g.y2_sum += y2;
        g.y2_pref[idx] = g.y2_sum;

        const T0 = g.period_est;
        const target_hw: usize = std.math.clamp(@as(usize, @intFromFloat(@round(0.625 * T0))), 8, 700);
        const hw_diff = if (target_hw > g.half_w) target_hw - g.half_w else g.half_w - target_hw;
        var hw_changed = false;
        if (hw_diff >= @max(@as(usize, 8), g.half_w / 10)) {
            g.half_w = target_hw;
            hw_changed = true;
        }
        const half_w = g.half_w;
        const w_full: i64 = @intCast(2 * half_w);
        if (t < w_full + 1) return;

        const t_mid = t - @as(i64, @intCast(half_w));
        const sum_win = g.y2_pref[idx] - g.y2_pref[@intCast((t - w_full) & gci_mask)];
        const z_cur = g.y2_ring[@intCast(t_mid & gci_mask)] - sum_win / @as(f64, @floatFromInt(w_full));
        if (hw_changed) {
            g.z_prev = z_cur;
            return;
        }

        if (g.z_prev <= 0 and z_cur > 0) {
            const den = z_cur - g.z_prev;
            const frac = if (den > 1e-30) std.math.clamp(-g.z_prev / den, 0, 1) else 0.5;
            var tc = @as(f64, @floatFromInt(t_mid - 1)) + frac;
            const ok = g.n_epoch == 0 or (tc - g.epochs[@intCast((g.n_epoch - 1) & epoch_mask)].pos >= 0.65 * T0);
            if (ok) {
                // Refine to polarity-aligned LPC residual peak only when excitation is genuinely
                // impulsive (vocal glottal pulse, NOT LPC prediction noise floor on a pure sine)
                const rad: i64 = @max(1, @as(i64, @intFromFloat(@round(0.18 * T0))));
                const lo = @max(t - gci_ring + 4, t_mid - rad);
                const hi = @min(t - 1, t_mid + rad);
                if (hi > lo + 2) {
                    var mx_p: f32 = 0;
                    var mx_n: f32 = 0;
                    var sum_sq_r: f64 = 0;
                    var sum_sq_d: f64 = 0;
                    var cnt: usize = 0;
                    var tau = lo;
                    while (tau <= hi) : (tau += 1) {
                        const ti: usize = @intCast(tau & gci_mask);
                        const rv = g.res_ring[ti];
                        const dv = g.d_ring[ti];
                        if (rv > mx_p) mx_p = rv;
                        if (-rv > mx_n) mx_n = -rv;
                        sum_sq_r += @as(f64, rv) * @as(f64, rv);
                        sum_sq_d += @as(f64, dv) * @as(f64, dv);
                        cnt += 1;
                    }
                    g.pol_pos = 0.95 * g.pol_pos + 0.05 * mx_p;
                    g.pol_neg = 0.95 * g.pol_neg + 0.05 * mx_n;
                    const sgn: f32 = if (g.pol_neg > g.pol_pos) -1 else 1;
                    const rms_r = @sqrt(sum_sq_r / @as(f64, @floatFromInt(@max(cnt, 1))));
                    const rms_d = @sqrt(sum_sq_d / @as(f64, @floatFromInt(@max(cnt, 1))));
                    const pk: f64 = if (sgn > 0) mx_p else mx_n;
                    if (rms_r > 1e-5 and rms_r >= 0.08 * rms_d and pk >= 2.4 * rms_r) {
                        var best_tau = lo;
                        var best_v: f32 = -std.math.inf(f32);
                        tau = lo;
                        while (tau <= hi) : (tau += 1) {
                            const v = sgn * g.res_ring[@intCast(tau & gci_mask)];
                            if (v > best_v) {
                                best_v = v;
                                best_tau = tau;
                            }
                        }
                        var pos_r: f64 = @floatFromInt(best_tau);
                        if (best_tau > lo and best_tau < hi) {
                            const a_v: f64 = sgn * g.res_ring[@intCast((best_tau - 1) & gci_mask)];
                            const b_v: f64 = sgn * g.res_ring[@intCast(best_tau & gci_mask)];
                            const c_v: f64 = sgn * g.res_ring[@intCast((best_tau + 1) & gci_mask)];
                            const pden = a_v - 2.0 * b_v + c_v;
                            if (@abs(pden) > 1e-12) pos_r += std.math.clamp(0.5 * (a_v - c_v) / pden, -0.5, 0.5);
                        }
                        tc = pos_r;
                    }
                }
                g.pushEpoch(tc);
            }
        } else if (g.n_epoch > 0) {
            const last_pos = g.epochs[@intCast((g.n_epoch - 1) & epoch_mask)].pos;
            if (@as(f64, @floatFromInt(t_mid)) - last_pos > 1.45 * T0) {
                g.pushEpoch(last_pos + T0);
            }
        }
        g.z_prev = z_cur;
    }

    /// Find analysis epoch closest to `target` whose full right support fits before `t_last`.
    fn findNearest(g: *const GciTracker, cur: *i64, target: f64, period: f64, t_last: f64, t_oldest: f64) ?Epoch {
        if (g.n_epoch == 0) return null;
        const first = @max(@as(i64, 0), g.n_epoch - epoch_ring);
        if (cur.* < first) cur.* = first;
        if (cur.* >= g.n_epoch) cur.* = g.n_epoch - 1;
        while (cur.* + 1 < g.n_epoch and g.epochs[@intCast((cur.* + 1) & epoch_mask)].pos <= target) cur.* += 1;
        var k = cur.*;
        // Choose closer of k and k+1
        if (k + 1 < g.n_epoch) {
            const d0 = @abs(g.epochs[@intCast(k & epoch_mask)].pos - target);
            const d1 = @abs(g.epochs[@intCast((k + 1) & epoch_mask)].pos - target);
            if (d1 < d0) k += 1;
        }
        // Walk back if right support is not yet recorded
        while (k >= first) : (k -= 1) {
            const ep = g.epochs[@intCast(k & epoch_mask)];
            const l_span = std.math.clamp(@as(f64, ep.left), 0.6 * period, 1.5 * period);
            const r_span = std.math.clamp(@as(f64, ep.right), 0.6 * period, 1.5 * period);
            if (ep.pos + r_span + 3 <= t_last and ep.pos - l_span - 3 >= t_oldest) {
                if (@abs(ep.pos - target) <= 3.0 * period) return ep;
                return null;
            }
        }
        return null;
    }
};

// ---------------------------------------------------------------- Lock-free PitchTrace ring (R38 §3.1)

pub const trace_len = 512;

pub const TracePt = struct {
    det_midi: f32 = 0,
    cor_midi: f32 = 0,
    target_note: i8 = -1,
    voiced: bool = false,
};

pub const TraceRing = struct {
    det: [trace_len]std.atomic.Value(u32) = @splat(.init(0)),
    cor: [trace_len]std.atomic.Value(u32) = @splat(.init(0)),
    meta: [trace_len]std.atomic.Value(u32) = @splat(.init(0)),
    pos: std.atomic.Value(u64) = .init(0),

    pub fn reset(tr: *TraceRing) void {
        tr.pos.store(0, .release);
        for (&tr.det) |*v| v.store(0, .monotonic);
        for (&tr.cor) |*v| v.store(0, .monotonic);
        for (&tr.meta) |*v| v.store(0, .monotonic);
    }

    pub fn push(tr: *TraceRing, det_hz: f32, cor_hz: f32, note: i16, voiced: bool) void {
        const p = tr.pos.load(.monotonic);
        const idx: usize = @intCast(p & (trace_len - 1));
        const dm: f32 = if (voiced and det_hz > 0) @floatCast(69.0 + 12.0 * @log2(@as(f64, det_hz) / 440.0)) else 0;
        const cm: f32 = if (voiced and cor_hz > 0) @floatCast(69.0 + 12.0 * @log2(@as(f64, cor_hz) / 440.0)) else 0;
        const n8: u8 = @bitCast(@as(i8, @intCast(std.math.clamp(note, -128, 127))));
        const m: u32 = @as(u32, n8) | (if (voiced) @as(u32, 1 << 8) else 0);
        tr.det[idx].store(@bitCast(dm), .monotonic);
        tr.cor[idx].store(@bitCast(cm), .monotonic);
        tr.meta[idx].store(m, .monotonic);
        tr.pos.store(p + 1, .release);
    }

    /// Snapshot the newest `<= out.len` trace points oldest-first (lock-free, UI thread).
    pub fn snapshot(tr: *const TraceRing, out: []TracePt) usize {
        const total = tr.pos.load(.acquire);
        const n: usize = @intCast(@min(total, @min(trace_len, out.len)));
        const start = total - n;
        for (0..n) |i| {
            const idx: usize = @intCast((start + i) & (trace_len - 1));
            const m = tr.meta[idx].load(.monotonic);
            out[i] = .{
                .det_midi = @bitCast(tr.det[idx].load(.monotonic)),
                .cor_midi = @bitCast(tr.cor[idx].load(.monotonic)),
                .target_note = @bitCast(@as(u8, @truncate(m))),
                .voiced = (m & (1 << 8)) != 0,
            };
        }
        return n;
    }
};

const te_n_mix: usize = 2048;
const te_n_live: usize = 1024;

pub const Tune = struct {
    fs: f64 = 48_000,
    mode: Mode = .live,
    lat: usize = 0,
    hop_s: f64 = 0,
    det: pyin.Detector = .{},
    sw: swiftf0.Stream = .{},
    sw_prev: swiftf0.Frame = .{},
    sw_have_prev: bool = false,
    live_raw_prev: bool = false,
    py: [py_ring]PyFrame = @splat(.{}),
    py_n: i64 = 0,
    cor: Corrector = .{},

    t: i64 = 0,
    in: [2][ring]f32 = undefined,
    acc: [2][ring]f32 = undefined,
    wsum: [ring]f32 = undefined,

    /// Causal GCI epoch tracker (zero-allocation).
    gci: GciTracker = .{},
    cur_ep: i64 = 0,

    /// True-Envelope scratch buffers (zero-allocation, N = 2048 Mix / 1024 Live).
    te_grain: [te_n_mix]f32 = undefined,
    te_re: [te_n_mix / 2 + 1]f32 = undefined,
    te_im: [te_n_mix / 2 + 1]f32 = undefined,
    te_a0: [te_n_mix / 2 + 1]f32 = undefined,
    te_a: [te_n_mix / 2 + 1]f32 = undefined,
    te_env: [te_n_mix / 2 + 1]f32 = undefined,
    te_gain: [te_n_mix / 2 + 1]f32 = undefined,
    te_cep: [te_n_mix]f32 = undefined,
    te_zr: [te_n_mix / 2]f32 = undefined,
    te_zi: [te_n_mix / 2]f32 = undefined,
    te_zero: [te_n_mix / 2 + 1]f32 = @splat(0),

    /// Breathiness high-pass (>2.5 kHz) residual filter state per channel.
    hp_a: f32 = 0.72,
    hp_x: [2]f32 = @splat(0),
    hp_y: [2]f32 = @splat(0),

    /// Lock-free live pitch trace ring for the UI (512 points @ 5.3 ms = 2.7 s).
    trace: TraceRing = .{},

    recs: [n_recs]Rec = undefined,
    n_rec: i64 = 0,
    cur_g: i64 = -1,
    cur_e: i64 = -1,
    /// Next synthesis mark and the analysis grid anchor (input sample time).
    s_next: f64 = 0,
    a_ref: f64 = 0,
    prev_voiced_grain: bool = false,
    period_hold: f64 = 0,
    g: f32 = 0,
    g_step: f32 = 0,
    /// song sample − input sample index (valid while `song_ok`), for graph edits.
    song_off: i64 = 0,
    song_ok: bool = false,
    edit_cur: usize = 0,

    /// Last frame, for the device panel (written by the audio thread).
    detected_hz: f32 = 0,
    corrected_hz: f32 = 0,
    target_note: i16 = -1,
    voiced: bool = false,
    /// Calibrated voicing probability of the last frame (Live) or SwiftF0 confidence (Mix).
    p_voiced: f32 = 0,

    /// Set up for sample rate `fs` (control thread; `swiftf0.ensure()` must have run).
    pub fn init(z: *Tune, fs: f64) void {
        z.initMode(fs, .live);
    }

    pub fn initMode(z: *Tune, fs: f64, mode: Mode) void {
        z.fs = fs;
        z.mode = mode;
        z.lat = latencyFor(fs, mode);
        z.reset();
    }

    /// Device latency for a mode (PDC; `engine/fx.zig` `latencyOf` reports the same).
    pub fn latencyFor(fs: f64, mode: Mode) usize {
        return switch (mode) {
            .live => liveLatency(fs),
            .mix => swiftf0.latencyFor(fs) + grainMargin(fs),
        };
    }

    /// Clear the signal history (transport jump), keep the configuration.
    pub fn reset(z: *Tune) void {
        const fs = z.fs;
        z.det.init(fs);
        z.sw.init(fs);
        z.sw_have_prev = false;
        z.live_raw_prev = false;
        z.py_n = 0;
        z.hop_s = @as(f64, @floatFromInt(z.det.hop)) / fs;
        z.cor.reset();
        z.t = 0;
        for (&z.in) |*c| @memset(c, 0);
        for (&z.acc) |*c| @memset(c, 0);
        @memset(&z.wsum, 0);
        z.gci.reset(fs, z.det.hop);
        z.cur_ep = 0;
        @memset(&z.te_zero, 0);
        z.hp_a = @floatCast(@exp(-2.0 * std.math.pi * 2500.0 / fs));
        z.hp_x = @splat(0);
        z.hp_y = @splat(0);
        z.trace.reset();
        z.n_rec = 0;
        z.cur_g = -1;
        z.cur_e = -1;
        z.s_next = 0;
        z.a_ref = 0;
        z.prev_voiced_grain = false;
        z.period_hold = fs / 200;
        z.g = 0;
        z.g_step = @floatCast(1 / (0.005 * fs));
        z.song_ok = false;
        z.edit_cur = 0;
        z.detected_hz = 0;
        z.corrected_hz = 0;
        z.target_note = -1;
        z.voiced = false;
        z.p_voiced = 0;
    }

    pub fn latency(z: *const Tune) usize {
        return z.lat;
    }

    fn rec(z: *const Tune, i: i64) *const Rec {
        return &z.recs[@intCast(@mod(i, n_recs))];
    }

    /// Newest record at or before time `x`, moving `cur` forward (x never decreases per cursor).
    fn lookup(z: *const Tune, cur: *i64, x: f64) ?*const Rec {
        if (z.n_rec == 0) return null;
        if (cur.* < z.n_rec - n_recs) cur.* = z.n_rec - n_recs; // overwritten: skip ahead
        while (cur.* + 1 < z.n_rec and @as(f64, @floatFromInt(z.rec(cur.* + 1).center)) <= x) cur.* += 1;
        if (cur.* < 0) return null;
        return z.rec(cur.*);
    }

    /// The graph edit covering input sample `center`, if the block carries a timeline.
    fn editAt(z: *Tune, p: Params, center: i64) ?NoteEdit {
        if (!z.song_ok or p.edits.len == 0) return null;
        const s = center + z.song_off;
        if (z.edit_cur >= p.edits.len or p.edits[z.edit_cur].start > s) z.edit_cur = 0;
        while (z.edit_cur < p.edits.len and p.edits[z.edit_cur].end <= s) z.edit_cur += 1;
        if (z.edit_cur < p.edits.len) {
            const e = p.edits[z.edit_cur];
            if (e.start <= s and s < e.end) return e;
        }
        return null;
    }

    fn addRec(z: *Tune, p: Params, center_in: i64, f0: f32, voiced: bool, pv: f32) void {
        const r = z.cor.stepEdit(p, f0, voiced, z.hop_s, if (voiced) z.editAt(p, center_in) else null);
        var c = center_in;
        if (z.n_rec > 0) c = @max(c, z.rec(z.n_rec - 1).center + 1);
        const period = if (f0 > 0) z.fs / f0 else z.fs / 200;
        z.recs[@intCast(@mod(z.n_rec, n_recs))] = .{ .center = c, .period = period, .voiced = voiced, .ratio = r.ratio, .f0 = f0, .note = r.note };
        z.n_rec += 1;
        z.voiced = voiced;
        z.p_voiced = pv;
        z.detected_hz = if (voiced) f0 else 0;
        z.corrected_hz = if (voiced) @floatCast(f0 * r.ratio) else 0;
        z.target_note = r.note;
        if (voiced and f0 > 0) z.gci.setPeriod(period);
        z.trace.push(z.detected_hz, z.corrected_hz, r.note, voiced);
    }

    /// Constrain a detected frequency to the configured Voice Range (R38 §3.2).
    fn constrainRange(f0: f64, vr: VoiceRange) f64 {
        if (vr == .auto or !(f0 > 0)) return f0;
        const b = vr.bounds();
        if (f0 >= b.fmin and f0 <= b.fmax) return f0;
        if (f0 * 2 >= b.fmin and f0 * 2 <= b.fmax) return f0 * 2;
        if (f0 * 0.5 >= b.fmin and f0 * 0.5 <= b.fmax) return f0 * 0.5;
        return 0;
    }

    /// Live: one pYIN frame; voicing = calibrated probability ≥ sensitivity (uncertain → dry,
    /// D85). Switching on needs two frames in a row (an isolated noise frame stays dry);
    /// switching off is immediate.
    fn frameLive(z: *Tune, p: Params) void {
        const fr = z.det.last;
        const pv = calib.prob(&p.curve, fr.p_voiced);
        var f0: f32 = if (fr.voiced) fr.f0 else fr.cand_f0;
        if (p.voice_range != .auto) {
            const b = p.voice_range.bounds();
            var best_p: f32 = -1;
            var best_f: f32 = 0;
            for (z.det.cands[0..z.det.n_cands]) |cd| {
                if (cd.f0 >= b.fmin and cd.f0 <= b.fmax and cd.p > best_p) {
                    best_p = cd.p;
                    best_f = cd.f0;
                }
            }
            if (best_f > 0) f0 = best_f else f0 = @floatCast(constrainRange(f0, p.voice_range));
        }
        const raw = pv >= p.sensitivity and f0 > 0;
        const v = raw and (z.voiced or z.live_raw_prev);
        z.live_raw_prev = raw;
        z.addRec(p, fr.center, f0, v, pv);
    }

    /// Mix: SwiftF0 decides voicing and the pitch region (robust in noise, D82); the fine pitch
    /// is pYIN's candidate nearest to it when they agree within `refine_c` (pYIN's precision on
    /// clean voice, R21 hybrid), else SwiftF0's own pitch. One record per pYIN frame (5.3 ms)
    /// whose centre falls between the last two SwiftF0 frames, SwiftF0 pitch interpolated in log
    /// frequency.
    fn frameMix(z: *Tune, p: Params) void {
        const cur = z.sw.last;
        if (!z.sw_have_prev) {
            z.sw_prev = cur;
            z.sw_have_prev = true;
            return;
        }
        const prev = z.sw_prev;
        z.sw_prev = cur;
        const v_prev = prev.conf >= p.sensitivity and prev.f0 > 0;
        const v_cur = cur.conf >= p.sensitivity and cur.f0 > 0;
        const span: f64 = @floatFromInt(cur.center - prev.center);
        // pYIN frames with centres in (prev, cur], oldest first
        var k = z.py_n - @min(z.py_n, py_ring);
        while (k < z.py_n) : (k += 1) {
            const pf = &z.py[@intCast(@mod(k, py_ring))];
            if (pf.center <= prev.center or pf.center > cur.center) continue;
            const u = @as(f64, @floatFromInt(pf.center - prev.center)) / @max(span, 1);
            // D85: voiced only between two voiced SwiftF0 frames (an isolated one tunes nothing)
            const both = v_prev and v_cur;
            var v = both;
            var f_sw: f64 = if (both)
                @exp(@log(@as(f64, prev.f0)) * (1 - u) + @log(@as(f64, cur.f0)) * u)
            else if (u < 0.5) prev.f0 else cur.f0;
            if (v and p.voice_range != .auto) {
                f_sw = constrainRange(f_sw, p.voice_range);
                if (!(f_sw > 0)) v = false;
            }
            var f0 = f_sw;
            if (v) {
                const b = p.voice_range.bounds();
                var best: f64 = refine_c;
                for (pf.c[0..pf.n]) |cd| {
                    if (p.voice_range != .auto and (cd.f0 < b.fmin or cd.f0 > b.fmax)) continue;
                    const d = @abs(1200 * @log2(@as(f64, cd.f0) / f_sw));
                    if (d < best) {
                        best = d;
                        f0 = cd.f0;
                    }
                }
            } else f_sw = 0;
            z.addRec(p, pf.center, @floatCast(f0), v, if (u < 0.5) prev.conf else cur.conf);
        }
    }

    /// Mix: keep pYIN's candidates per frame until SwiftF0 has caught up (≈ 180 ms).
    fn notePyin(z: *Tune) void {
        const d = &z.det;
        const slot = &z.py[@intCast(@mod(z.py_n, py_ring))];
        slot.center = d.last.center;
        slot.n = @intCast(@min(d.n_cands, slot.c.len));
        @memcpy(slot.c[0..slot.n], d.cands[0..slot.n]);
        z.py_n += 1;
    }

    inline fn hermite(x: *const [ring]f32, pos: f64) f32 {
        const fl = @floor(pos);
        const i: i64 = @intFromFloat(fl);
        const f: f32 = @floatCast(pos - fl);
        const xm1 = x[@intCast((i - 1) & mask)];
        const x0 = x[@intCast(i & mask)];
        const x1 = x[@intCast((i + 1) & mask)];
        const x2 = x[@intCast((i + 2) & mask)];
        if (f == 0) return x0;
        const c1 = 0.5 * (x1 - xm1);
        const c2 = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2;
        const c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1);
        return ((c3 * f + c2) * f + c1) * f + x0;
    }

    inline fn asymHann(off: f64, l_span: f64, r_span: f64) f32 {
        if (off <= -l_span or off >= r_span) return 0;
        const u = if (off <= 0) off / l_span else off / r_span;
        return @floatCast(0.5 + 0.5 * @cos(std.math.pi * u));
    }

    /// Compact-support Tukey edge guard (1.0 over inner 80% of [-L, R], smooth cosine taper at ends).
    inline fn tukeyGuard(off: f64, l_span: f64, r_span: f64) f32 {
        const u = if (off <= 0) -off / l_span else off / r_span;
        if (u <= 0.8) return 1.0;
        if (u >= 1.0) return 0.0;
        return @floatCast(0.5 + 0.5 * @cos(std.math.pi * (u - 0.8) / 0.2));
    }

    inline fn circSample(buf: []const f32, off: f64) f32 {
        const n_i: i64 = @intCast(buf.len);
        const n_mask: i64 = n_i - 1;
        const fl = @floor(off);
        const idx0: i64 = @intFromFloat(fl);
        const f: f32 = @floatCast(off - fl);
        const a = buf[@intCast(idx0 & n_mask)];
        const b = buf[@intCast((idx0 + 1) & n_mask)];
        return a + f * (b - a);
    }

    /// True-Envelope iterative cepstral formant warp (Röbel & Rodet 2005, R38 §1.4).
    /// Zero-phase circularly aligned around GCI mark `a` with asymmetric Hann support [-l_span, r_span].
    fn grainTrueEnvelope(
        z: *Tune,
        p: Params,
        a: f64,
        s: f64,
        l_span_in: f64,
        r_span_in: f64,
        period: f64,
        beta: f64,
        from: i64,
        stereo: bool,
    ) void {
        const n: usize = if (z.mode == .mix) te_n_mix else te_n_live;
        const m: usize = n / 2;
        const iters: usize = 5;
        const max_half: f64 = @floatFromInt(m - 2);
        const l_span = @min(l_span_in, max_half);
        const r_span = @min(r_span_in, max_half);
        const li: i64 = @intFromFloat(@floor(l_span));
        const ri: i64 = @intFromFloat(@floor(r_span));
        const n_i: i64 = @intCast(n);
        const n_mask: i64 = n_i - 1;

        // 1. Extract zero-phase circular grain for ch 0 (GCI sits at bin 0)
        @memset(z.te_grain[0..n], 0);
        var d: i64 = -li;
        while (d <= ri) : (d += 1) {
            const df: f64 = @floatFromInt(d);
            const w = asymHann(df, l_span, r_span);
            z.te_grain[@intCast(d & n_mask)] = w * hermite(&z.in[0], a + df);
        }
        fft.forward(z.te_grain[0..n], z.te_re[0 .. m + 1], z.te_im[0 .. m + 1], z.te_zr[0..m], z.te_zi[0..m]);

        // 2. Iterative True-Envelope cepstral estimation
        for (0..m + 1) |k| {
            const mag = @sqrt(z.te_re[k] * z.te_re[k] + z.te_im[k] * z.te_im[k]);
            const lv = @log(mag + 1e-7);
            z.te_a0[k] = lv;
            z.te_a[k] = lv;
        }
        const f0_eff = z.fs / @max(period, 1.0);
        const max_co = @min(p.voice_range.bounds().max_co, m - 4);
        const co: usize = std.math.clamp(@as(usize, @intFromFloat(@floor(0.36 * z.fs / @max(f0_eff, 40.0)))), 12, max_co);

        for (0..iters) |_| {
            fft.inverse(z.te_a[0 .. m + 1], z.te_zero[0 .. m + 1], z.te_cep[0..n], z.te_zr[0..m], z.te_zi[0..m]);
            // Even-symmetric cepstral liftering with 4-tap half-Hann rolloff
            inline for (0..4) |j| {
                const q = co - 3 + j;
                const tap: f32 = @floatCast(0.5 * (1.0 + @cos(std.math.pi * @as(f64, @floatFromInt(j + 1)) / 5.0)));
                const v = z.te_cep[q] * tap;
                z.te_cep[q] = v;
                z.te_cep[n - q] = v;
            }
            @memset(z.te_cep[co + 1 .. n - co], 0);
            fft.forward(z.te_cep[0..n], z.te_env[0 .. m + 1], z.te_gain[0 .. m + 1], z.te_zr[0..m], z.te_zi[0..m]);
            var max_diff: f32 = 0;
            for (0..m + 1) |k| {
                const diff = z.te_a0[k] - z.te_env[k];
                if (diff > max_diff) max_diff = diff;
                z.te_a[k] = @max(z.te_a0[k], z.te_env[k]);
            }
            if (max_diff < 0.02) break;
        }

        // 3. Spectral envelope warp H[k] = exp(clamp(E[k / beta] - E[k], ±24 dB))
        const inv_beta: f32 = @floatCast(1.0 / beta);
        const mf: f32 = @floatFromInt(m);
        for (0..m + 1) |k| {
            const fk = std.math.clamp(@as(f32, @floatFromInt(k)) * inv_beta, 0, mf);
            const k0: usize = @intFromFloat(@floor(fk));
            const k1: usize = @min(m, k0 + 1);
            const frac = fk - @as(f32, @floatFromInt(k0));
            const e_tgt = z.te_env[k0] + frac * (z.te_env[k1] - z.te_env[k0]);
            z.te_gain[k] = @exp(std.math.clamp(e_tgt - z.te_env[k], -2.76, 2.76));
        }

        // 4. Filter ch 0 & overlap-add (accumulating wsum once)
        for (0..m + 1) |k| {
            z.te_re[k] *= z.te_gain[k];
            z.te_im[k] *= z.te_gain[k];
        }
        fft.inverse(z.te_re[0 .. m + 1], z.te_im[0 .. m + 1], z.te_grain[0..n], z.te_zr[0..m], z.te_zi[0..m]);

        var pi: i64 = @max(from, @as(i64, @intFromFloat(@ceil(s - l_span))));
        const pend: i64 = @intFromFloat(@floor(s + r_span));
        while (pi <= pend) : (pi += 1) {
            const off = @as(f64, @floatFromInt(pi)) - s;
            if (off <= -l_span or off >= r_span) continue;
            const k: usize = @intCast(pi & mask);
            z.acc[0][k] += circSample(z.te_grain[0..n], off) * tukeyGuard(off, l_span, r_span);
            z.wsum[k] += asymHann(off, l_span, r_span);
        }

        // 5. Stereo right channel reuses the exact same formant transfer H[k] (phase & timbre matched)
        if (stereo) {
            @memset(z.te_grain[0..n], 0);
            d = -li;
            while (d <= ri) : (d += 1) {
                const df: f64 = @floatFromInt(d);
                const w = asymHann(df, l_span, r_span);
                z.te_grain[@intCast(d & n_mask)] = w * hermite(&z.in[1], a + df);
            }
            fft.forward(z.te_grain[0..n], z.te_re[0 .. m + 1], z.te_im[0 .. m + 1], z.te_zr[0..m], z.te_zi[0..m]);
            for (0..m + 1) |k| {
                z.te_re[k] *= z.te_gain[k];
                z.te_im[k] *= z.te_gain[k];
            }
            fft.inverse(z.te_re[0 .. m + 1], z.te_im[0 .. m + 1], z.te_grain[0..n], z.te_zr[0..m], z.te_zi[0..m]);
            pi = @max(from, @as(i64, @intFromFloat(@ceil(s - l_span))));
            while (pi <= pend) : (pi += 1) {
                const off = @as(f64, @floatFromInt(pi)) - s;
                if (off <= -l_span or off >= r_span) continue;
                const k: usize = @intCast(pi & mask);
                z.acc[1][k] += circSample(z.te_grain[0..n], off) * tukeyGuard(off, l_span, r_span);
            }
        }
    }

    /// Overlap-add the grain for synthesis mark `s` (positions before `from` are already out).
    fn grain(z: *Tune, p: Params, s: f64, from: i64, stereo: bool) f64 {
        var cur = z.cur_g;
        const r_opt = z.lookup(&cur, s);
        z.cur_g = cur;
        var voiced = false;
        var ratio: f64 = 1;
        var period = z.period_hold;
        if (r_opt) |r| if (r.voiced) {
            voiced = true;
            ratio = r.ratio;
            period = r.period;
            z.period_hold = period;
        };
        const t_last: f64 = @floatFromInt(z.t);
        const t_oldest: f64 = t_last - @as(f64, ring) + 4;
        var a: f64 = s;
        var l_span: f64 = period;
        var r_span: f64 = period;
        if (voiced) {
            if (z.gci.findNearest(&z.cur_ep, s, period, t_last, t_oldest)) |ep| {
                a = ep.pos;
                l_span = std.math.clamp(@as(f64, ep.left), 0.6 * period, 1.5 * period);
                r_span = std.math.clamp(@as(f64, ep.right), 0.6 * period, 1.5 * period);
            } else {
                if (z.prev_voiced_grain) {
                    a = z.a_ref + @round((s - z.a_ref) / period) * period;
                }
                while (a + period + 3 > t_last) a -= period;
            }
        }
        z.a_ref = a;
        z.prev_voiced_grain = voiced;

        // Effective formant warp factor β = ratio^(1 − formant) · 2^(formant_shift / 12).
        // When β ≈ 1 (formant = 1, formant_shift = 0), GCI-synchronous TD-PSOLA is already
        // formant-preserving with zero FFT overhead!
        const beta: f64 = if (voiced)
            fastm.pow(f64, ratio, 1 - std.math.clamp(@as(f64, p.formant), 0, 1)) * fastm.pow(f64, 2, std.math.clamp(@as(f64, p.formant_shift), -12, 12) / 12)
        else
            1;
        if (voiced and z.mode == .mix and @abs(beta - 1.0) > 0.005) {
            z.grainTrueEnvelope(p, a, s, l_span, r_span, period, beta, from, stereo);
            return s + period / ratio;
        }

        // Live mode (and Mix mode when β ≈ 1): zero-FFT GCI-synchronous TD-PSOLA.
        const q: f64 = if (voiced and z.mode == .live) beta else 1.0;
        const l_out = l_span / q;
        const r_out = r_span / q;
        var pi: i64 = @max(from, @as(i64, @intFromFloat(@ceil(s - l_out))));
        const pend: i64 = @intFromFloat(@floor(s + r_out));
        while (pi <= pend) : (pi += 1) {
            const off = @as(f64, @floatFromInt(pi)) - s;
            const w = asymHann(off, l_out, r_out);
            if (w <= 0) continue;
            const pos = a + off * q;
            const k: usize = @intCast(pi & mask);
            z.acc[0][k] += w * hermite(&z.in[0], pos);
            if (stereo) z.acc[1][k] += w * hermite(&z.in[1], pos);
            z.wsum[k] += w;
        }
        // next mark: hold the period across the change, spacing = period / ratio
        return s + period / ratio;
    }

    /// Process a block in place. `r` = null for mono. A change of `p.mode` resets the device
    /// (the engine recompiles PDC at the same time).
    pub fn process(z: *Tune, p: Params, l: []f32, r: ?[]f32) void {
        if (p.mode != z.mode) z.initMode(z.fs, p.mode);
        if (p.song0) |s0| {
            const off = s0 - z.t;
            if (!z.song_ok or off != z.song_off) z.edit_cur = 0;
            z.song_off = off;
            z.song_ok = true;
        } else z.song_ok = false;
        const stereo = r != null;
        const lat: i64 = @intCast(z.lat);
        const mix: f32 = std.math.clamp(p.mix, 0, 1);
        const breath: f32 = std.math.clamp(p.breathiness, 0, 1);
        for (l, 0..) |*sl, i| {
            const t = z.t;
            const k_in: usize = @intCast(t & mask);
            const xl = sl.*;
            const xr = if (r) |rr| rr[i] else xl;
            z.in[0][k_in] = xl;
            if (stereo) z.in[1][k_in] = xr;
            const mono = if (stereo) 0.5 * (xl + xr) else xl;
            z.gci.push(t, mono);
            switch (z.mode) {
                .live => if (z.det.push(mono)) z.frameLive(p),
                .mix => {
                    if (z.det.push(mono)) z.notePyin();
                    if (z.sw.push(mono)) z.frameMix(p);
                },
            }
            z.t = t + 1;

            const to = t - lat;
            if (to < 0) {
                sl.* = 0;
                if (r) |rr| rr[i] = 0;
                continue;
            }
            // grains whose span reaches this output sample
            while (true) {
                var cur = z.cur_g;
                const hg_est = blk: {
                    const rr = z.lookup(&cur, z.s_next) orelse break :blk z.period_hold * 1.5;
                    break :blk if (rr.voiced) rr.period * 1.5 else z.period_hold * 1.5;
                };
                if (z.s_next - hg_est > @as(f64, @floatFromInt(to))) break;
                z.s_next = z.grain(p, z.s_next, to, stereo);
            }
            const ko: usize = @intCast(to & mask);
            var ecur = z.cur_e;
            const er = z.lookup(&ecur, @floatFromInt(to));
            z.cur_e = ecur;
            const want: f32 = if (er) |e| (if (e.voiced) 1 else 0) else 0;
            if (z.g < want) z.g = @min(want, z.g + z.g_step) else if (z.g > want) z.g = @max(want, z.g - z.g_step);
            const ws = z.wsum[ko];
            inline for (0..2) |ch| {
                if (ch == 0 or stereo) {
                    const dry = z.in[ch][ko];
                    var y = if (ws > 1e-3) z.acc[ch][ko] / ws else dry;
                    if (breath > 0) {
                        const diff = dry - y;
                        const hp = z.hp_a * (z.hp_y[ch] + diff - z.hp_x[ch]);
                        z.hp_x[ch] = diff;
                        z.hp_y[ch] = hp;
                        y += breath * hp;
                    }
                    const corr = dry + z.g * (y - dry);
                    const out = dry + mix * (corr - dry);
                    if (ch == 0) sl.* = out else r.?[i] = out;
                }
                z.acc[ch][ko] = 0;
            }
            z.wsum[ko] = 0;
        }
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn newTune(fs: f64) !*Tune {
    swiftf0.ensure();
    const z = try testing.allocator.create(Tune);
    z.* = .{};
    z.init(fs);
    return z;
}

fn runBlocks(z: *Tune, p: Params, x: []f32, block: usize) void {
    var i: usize = 0;
    while (i < x.len) : (i += block) z.process(p, x[i..@min(x.len, i + block)], null);
}

/// Per-period frequencies from upward zero crossings (linear interpolation), as cents re `ref`.
fn periodCents(y: []const f32, fs: f64, ref: f64, out: []f64) usize {
    var n: usize = 0;
    var last: ?f64 = null;
    for (1..y.len) |i| {
        if (y[i - 1] < 0 and y[i] >= 0) {
            const fr = @as(f64, @floatFromInt(i - 1)) + y[i - 1] / (y[i - 1] - y[i]);
            if (last) |lz| if (n < out.len) {
                out[n] = 1200 * @log2(fs / (fr - lz) / ref);
                n += 1;
            };
            last = fr;
        }
    }
    return n;
}

/// Average frequency over [a, b) from the first and last upward zero crossings.
fn meanHz(y: []const f32, fs: f64) f64 {
    var first: ?f64 = null;
    var lastz: f64 = 0;
    var count: usize = 0;
    for (1..y.len) |i| if (y[i - 1] < 0 and y[i] >= 0) {
        const fr = @as(f64, @floatFromInt(i - 1)) + y[i - 1] / (y[i - 1] - y[i]);
        if (first == null) first = fr else count += 1;
        lastz = fr;
    };
    return fs * @as(f64, @floatFromInt(count)) / (lastz - first.?);
}

test "corrector: nearest note in key, hysteresis, forced note" {
    var c: Corrector = .{};
    const hop = 256.0 / 48_000.0;
    // C major, 61.4 (C#+40c) → D? no: nearest allowed of 61.4 is C (60, dist 1.4) or D (62, 0.6) → D
    var r = c.step(.{ .scale = .major }, 440 * std.math.pow(f64, 2, (61.4 - 69) / 12.0), true, hop);
    try testing.expectEqual(@as(i16, 62), r.note);
    try testing.expectApproxEqAbs(@as(f64, 0.6), 12 * @log2(r.ratio), 1e-9);
    // hysteresis: drifting to 60.95 (past the C–D midpoint, within 0.15) keeps D; 60.8 lets go
    r = c.step(.{ .scale = .major }, 440 * std.math.pow(f64, 2, (60.95 - 69) / 12.0), true, hop);
    try testing.expectEqual(@as(i16, 62), r.note);
    r = c.step(.{ .scale = .major }, 440 * std.math.pow(f64, 2, (60.8 - 69) / 12.0), true, hop);
    try testing.expectEqual(@as(i16, 60), r.note);
    // chromatic, A minor key irrelevant
    c.reset();
    r = c.step(.{}, 440 * std.math.pow(f64, 2, 0.3 / 12.0), true, hop);
    try testing.expectEqual(@as(i16, 69), r.note);
    // forced note
    r = c.step(.{ .target_note = 72 }, 440, true, hop);
    try testing.expectEqual(@as(i16, 72), r.note);
    try testing.expectApproxEqAbs(@as(f64, 3), 12 * @log2(r.ratio), 1e-9);
    // unvoiced: ratio 1
    r = c.step(.{}, 440, false, hop);
    try testing.expectEqual(@as(f64, 1), r.ratio);
    // retune speed: a fresh note snaps, later changes glide
    c.reset();
    const p: Params = .{ .speed_ms = 50 };
    r = c.step(p, 440 * std.math.pow(f64, 2, 0.3 / 12.0), true, hop);
    try testing.expectApproxEqAbs(@as(f64, -0.3), 12 * @log2(r.ratio), 1e-9);
    r = c.step(p, 440 * std.math.pow(f64, 2, -0.3 / 12.0), true, hop);
    const got = 12 * @log2(r.ratio);
    try testing.expect(got > -0.3 and got < 0.3); // moving from −0.3 toward +0.3
}

test "golden: sine detuned +30 cents comes out on pitch at speed 0" {
    const fs = 48_000.0;
    const z = try newTune(fs);
    defer testing.allocator.destroy(z);
    const x = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(x);
    const f_in = 220 * std.math.pow(f64, 2, 30.0 / 1200.0);
    for (x, 0..) |*s, i| s.* = @floatCast(0.5 * @sin(2 * std.math.pi * f_in * @as(f64, @floatFromInt(i)) / fs));
    runBlocks(z, .{}, x, 128);
    const got = meanHz(x[12_000..], fs);
    const err = 1200 * @log2(got / 220);
    std.debug.print("\n[tune] +30 c sine → {d:.4} Hz ({d:.3} c from A3), input was +30 c\n", .{ got, err });
    try testing.expect(@abs(err) < 1);
    // and per period, nothing wobbles by more than 2 cents
    var pc: [600]f64 = undefined;
    const n = periodCents(x[12_000..], fs, 220, &pc);
    var worst: f64 = 0;
    for (pc[0..n]) |v| worst = @max(worst, @abs(v));
    std.debug.print("[tune] per-period worst {d:.3} c over {d} periods\n", .{ worst, n });
    try testing.expect(worst < 2);
}

test "golden: vibrato is flattened at speed 0 (Mix: within 3.5 c rms; Live 12 ms: within 12 c)" {
    const fs = 48_000.0;
    for ([_]Mode{ .mix, .live }) |mode| {
        const z = try newTune(fs);
        defer testing.allocator.destroy(z);
        const x = try testing.allocator.alloc(f32, 96_000);
        defer testing.allocator.free(x);
        const vib: Vib = .{ .fs = fs, .f = 220, .depth = 40, .rate = 5.5 };
        vib.render(x);
        var pc_in: [1000]f64 = undefined;
        const n_in = periodCents(x[24_000..], fs, 220, &pc_in);
        runBlocks(z, .{ .mode = mode }, x, 64);
        const skip = 24_000;
        var pc: [1000]f64 = undefined;
        const n = periodCents(x[skip..], fs, 220, &pc);
        const a = rmsMax(pc_in[0..n_in]);
        const b = rmsMax(pc[0..n]);
        std.debug.print("[tune] {s}: vibrato ±40 c @5.5 Hz: in rms {d:.2} c max {d:.2} c → out rms {d:.2} c max {d:.2} c\n", .{ @tagName(mode), a[0], a[1], b[0], b[1] });
        if (mode == .mix) {
            try testing.expect(b[0] < a[0] / 8);
            try testing.expect(b[1] < 8);
        } else {
            // D83 trade-off: the 12 ms device runs ≈ 5 ms ahead of its detector (R21 E2)
            try testing.expect(b[0] < 12);
        }
    }
}

fn rmsMax(v: []const f64) [2]f64 {
    var s: f64 = 0;
    var m: f64 = 0;
    for (v) |x| {
        s += x * x;
        m = @max(m, @abs(x));
    }
    return .{ @sqrt(s / @as(f64, @floatFromInt(v.len))), m };
}

const Vib = struct {
    fs: f64,
    f: f64,
    depth: f64,
    rate: f64,
    fn render(v: Vib, x: []f32) void {
        var ph: f64 = 0;
        for (x, 0..) |*s, i| {
            s.* = @floatCast(0.5 * @sin(ph));
            const f = v.f * std.math.pow(f64, 2, v.depth / 1200 * @sin(2 * std.math.pi * v.rate * @as(f64, @floatFromInt(i)) / v.fs));
            ph += 2 * std.math.pi * f / v.fs;
        }
    }
};

test "golden: unvoiced input passes unchanged (bit-exact, delayed by the latency)" {
    const fs = 48_000.0;
    const z = try newTune(fs);
    defer testing.allocator.destroy(z);
    const x = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(x);
    const y = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(y);
    const yr = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(yr);
    var prng = std.Random.DefaultPrng.init(9);
    for (x) |*s| s.* = 0.3 * (prng.random().float(f32) * 2 - 1);
    @memcpy(y, x);
    for (yr, x) |*a, b| a.* = -0.5 * b;
    var i: usize = 0;
    while (i < y.len) : (i += 100) z.process(.{ .scale = .minor, .key = 9 }, y[i..@min(y.len, i + 100)], yr[i..@min(y.len, i + 100)]);
    const lat = z.latency();
    try testing.expectEqual(liveLatency(fs), lat);
    for (0..lat) |k| try testing.expectEqual(@as(f32, 0), y[k]);
    for (lat..y.len) |k| {
        try testing.expectEqual(x[k - lat], y[k]);
        try testing.expectEqual(-0.5 * x[k - lat], yr[k]);
    }
}

test "offline == realtime: block size does not change a single sample (Live and Mix)" {
    const fs = 44_100.0;
    for ([_]Mode{ .live, .mix }) |mode| {
        var outs: [3][]f32 = undefined;
        const blocks = [_]usize{ 1, 97, 512 };
        const vib: Vib = .{ .fs = fs, .f = 180, .depth = 60, .rate = 4 };
        for (&outs, blocks) |*o, bs| {
            o.* = try testing.allocator.alloc(f32, 44_100);
            vib.render(o.*);
            const z = try newTune(fs);
            defer testing.allocator.destroy(z);
            runBlocks(z, .{ .mode = mode, .speed_ms = 20, .humanize = 0.3, .formant = 0.5, .formant_shift = 2, .vib_keep = 0.3, .vib_depth = 20, .scale = .major, .key = 2 }, o.*, bs);
        }
        defer for (outs) |o| testing.allocator.free(o);
        try testing.expectEqualSlices(f32, outs[0], outs[1]);
        try testing.expectEqualSlices(f32, outs[0], outs[2]);
    }
}

const singer = @import("tune_singer.zig");

const DetStats = struct { vr: f64, vfa: f64, rpa: f64, recs: usize };

/// Run a Tune over a song and score every record against the truth at its centre (frames
/// within 15 ms of a voicing change are skipped), like R21 E1.
fn detStats(z: *Tune, p: Params, s: *const singer.Song) DetStats {
    var tv: usize = 0;
    var tu: usize = 0;
    var vr: usize = 0;
    var vfa: usize = 0;
    var rpa: usize = 0;
    var seen: i64 = 0;
    const g: i64 = @intFromFloat(0.015 * singer.FS);
    var i: usize = 0;
    const y = testing.allocator.dupe(f32, s.x) catch unreachable;
    defer testing.allocator.free(y);
    while (i < y.len) : (i += 64) {
        z.process(p, y[i..@min(y.len, i + 64)], null);
        while (seen < z.n_rec) : (seen += 1) {
            if (seen < z.n_rec - n_recs) continue;
            const r = z.rec(seen);
            const c = r.center;
            if (c - g < 0 or c + g >= s.x.len) continue;
            const v0 = s.f0[@intCast(c)] > 0;
            if ((s.f0[@intCast(c - g)] > 0) != v0 or (s.f0[@intCast(c + g)] > 0) != v0) continue;
            if (v0) {
                tv += 1;
                if (r.voiced) {
                    vr += 1;
                    if (@abs(1200 * @log2(r.f0 / s.f0[@intCast(c)])) < 50) rpa += 1;
                }
            } else {
                tu += 1;
                if (r.voiced) vfa += 1;
            }
        }
    }
    const fv: f64 = @floatFromInt(@max(tv, 1));
    return .{ .vr = 100 * @as(f64, @floatFromInt(vr)) / fv, .vfa = 100 * @as(f64, @floatFromInt(vfa)) / @as(f64, @floatFromInt(@max(tu, 1))), .rpa = 100 * @as(f64, @floatFromInt(rpa)) / fv, .recs = tv + tu };
}

test "detection accuracy on the synthetic singer (D82: Live = calibrated pYIN, Mix = SwiftF0 + pYIN)" {
    const Case = struct { name: []const u8, st: singer.Style, mix_rpa: f64, live_rpa: f64 };
    const cases = [_]Case{
        .{ .name = "male clean", .st = .{ .seed = 11 }, .mix_rpa = 99, .live_rpa = 97 },
        .{ .name = "female clean", .st = .{ .seed = 12, .transpose = 12, .fscale = 1.17 }, .mix_rpa = 99, .live_rpa = 97 },
        .{ .name = "male 20 dB", .st = .{ .seed = 11, .snr_db = 20 }, .mix_rpa = 99, .live_rpa = 95 },
        .{ .name = "female 10 dB", .st = .{ .seed = 12, .transpose = 12, .fscale = 1.17, .snr_db = 10 }, .mix_rpa = 97, .live_rpa = 50 },
    };
    for (cases) |cs| {
        const s = try singer.synth(&singer.phrase, cs.st);
        var res: [2]DetStats = undefined;
        for ([_]Mode{ .mix, .live }, 0..) |mode, mi| {
            const z = try newTune(singer.FS);
            defer testing.allocator.destroy(z);
            res[mi] = detStats(z, .{ .mode = mode, .scale = .minor, .key = 9 }, &s);
        }
        std.debug.print("[tune] {s}: Mix VR {d:.1} VFA {d:.1} RPA {d:.1} | Live VR {d:.1} VFA {d:.1} RPA {d:.1} %\n", .{ cs.name, res[0].vr, res[0].vfa, res[0].rpa, res[1].vr, res[1].vfa, res[1].rpa });
        try testing.expect(res[0].rpa >= cs.mix_rpa);
        try testing.expect(res[1].rpa >= cs.live_rpa);
        // D85: uncertain frames stay dry rather than tuning noise
        try testing.expect(res[0].vfa <= 6);
        try testing.expect(res[1].vfa <= 5);
    }
}

test "graph edits: a note edit retunes only inside its span, by its own target and amount" {
    const fs = 48_000.0;
    const z = try newTune(fs);
    defer testing.allocator.destroy(z);
    const x = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(x);
    // A3 + 30 c throughout; an edit from 0.8 s to 1.6 s (song time = input time + 1000) asks for
    // C4 at half amount: (60 − 57.3)·0.5 = +1.35 st
    const f_in = 220 * std.math.pow(f64, 2, 30.0 / 1200.0);
    for (x, 0..) |*v, i| v.* = @floatCast(0.4 * @sin(2 * std.math.pi * f_in * @as(f64, @floatFromInt(i)) / fs));
    const edits = [_]NoteEdit{.{ .start = 1000 + 38_400, .end = 1000 + 76_800, .target = 60, .amount = 0.5 }};
    var i: usize = 0;
    while (i < x.len) : (i += 128) z.process(.{ .mode = .mix, .edits = &edits, .song0 = 1000 + @as(i64, @intCast(i)) }, x[i..@min(x.len, i + 128)], null);
    const lat = z.latency();
    const before = meanHz(x[lat + 24_000 .. lat + 34_000], fs);
    const inside = meanHz(x[lat + 50_000 .. lat + 70_000], fs);
    const want_in = 1200 * @log2(f_in / 220) + 135; // cents re A3
    std.debug.print("[tune] graph edit: before {d:.1} c, inside {d:.1} c (want {d:.1}) re A3\n", .{ 1200 * @log2(before / 220), 1200 * @log2(inside / 220), want_in });
    try testing.expect(@abs(1200 * @log2(before / 220)) < 2); // key/scale: hard-tuned to A3
    try testing.expect(@abs(1200 * @log2(inside / 220) - want_in) < 3);
}

/// Spectral centroid in Hz of a Hann-windowed 8192-sample excerpt.
fn centroid(y: []const f32, fs: f64) f64 {
    fft.ensure();
    const n = 8192;
    var buf: [n]f32 = undefined;
    for (&buf, 0..) |*b, i| b.* = y[i] * @as(f32, @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / n)));
    var xr: [n / 2 + 1]f32 = undefined;
    var xi: [n / 2 + 1]f32 = undefined;
    var zr: [n / 2]f32 = undefined;
    var zi: [n / 2]f32 = undefined;
    fft.forward(&buf, &xr, &xi, &zr, &zi);
    var num: f64 = 0;
    var den: f64 = 0;
    for (1..n / 2) |k| {
        const m = @sqrt(@as(f64, xr[k]) * xr[k] + @as(f64, xi[k]) * xi[k]);
        num += m * @as(f64, @floatFromInt(k)) * fs / n;
        den += m;
    }
    return num / den;
}

/// A vowel-like tone: harmonics of f weighted by a resonance at `formant` Hz.
fn vowel(x: []f32, fs: f64, f: f64, formant: f64) void {
    for (x, 0..) |*s, i| {
        const t: f64 = @floatFromInt(i);
        var v: f64 = 0;
        var k: f64 = 1;
        while (k * f < 6000) : (k += 1) {
            const fk = k * f;
            const env = 1 / (1 + std.math.pow(f64, (fk - formant) / 250, 2));
            v += env * @sin(2 * std.math.pi * fk * t / fs + k);
        }
        s.* = @floatCast(0.25 * v);
    }
}

test "formant: preserved at formant 1, moved with the pitch at formant 0" {
    const fs = 48_000.0;
    const x = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(x);
    vowel(x, fs, 150, 900);
    const c_in = centroid(x[20_000..], fs);
    var res: [2]f64 = undefined;
    for ([_]f32{ 1, 0 }, 0..) |fm, j| {
        const y = try testing.allocator.dupe(f32, x);
        defer testing.allocator.free(y);
        const z = try newTune(fs);
        defer testing.allocator.destroy(z);
        // force +3 semitones: 150 Hz ≈ D3 (50.0 → 50.04); target F3 = 53
        runBlocks(z, .{ .target_note = 53, .formant = fm }, y, 256);
        const f_out = meanHz(y[20_000..], fs);
        _ = f_out;
        res[j] = 1200 * @log2(centroid(y[20_000 + z.latency() ..], fs) / c_in);
    }
    std.debug.print("[tune] +3 st on a vowel: centroid moves {d:.0} c with formant=1, {d:.0} c with formant=0\n", .{ res[0], res[1] });
    try testing.expect(@abs(res[0]) < 80);
    try testing.expect(res[1] > 220);
}

// ---------------------------------------------------------------- shifter comparison (opt-in)

// PSOLA (this file) vs the M4 phase vocoder's re-pitch (`stretch.Pv`) for this job. Run with
// `TDAW_BENCH=1 zig build test-dsp -Doptimize=ReleaseFast`; numbers go to docs/m5/pitch.md.
test "bench: PSOLA vs stretch.Pv re-pitch (opt-in, TDAW_BENCH=1)" {
    if (std.c.getenv("TDAW_BENCH") == null) return error.SkipZigTest;
    const stretch = @import("stretch.zig");
    stretch.ensure();
    const gpa = testing.allocator;
    const fs = 48_000.0;
    const len = 48_000 * 10;
    const vow = try gpa.alloc(f32, len);
    defer gpa.free(vow);
    vowel(vow, fs, 150, 900);
    const sine = try gpa.alloc(f32, len);
    defer gpa.free(sine);
    const f_in = 220 * std.math.pow(f64, 2, 30.0 / 1200.0);
    for (sine, 0..) |*s, i| s.* = @floatCast(0.5 * @sin(2 * std.math.pi * f_in * @as(f64, @floatFromInt(i)) / fs));
    const y = try gpa.alloc(f32, len);
    defer gpa.free(y);
    const yr = try gpa.alloc(f32, len);
    defer gpa.free(yr);

    // PSOLA + pYIN: CPU on a stereo vowel, accuracy on the +30 c sine, formants on +3 st
    {
        const z = try newTune(fs);
        defer gpa.destroy(z);
        @memcpy(y, vow);
        @memcpy(yr, vow);
        const t0 = core.rt.clockNs(8);
        var i: usize = 0;
        while (i < len) : (i += 256) z.process(.{ .scale = .major }, y[i..][0..256], yr[i..][0..256]);
        const ns: f64 = @floatFromInt(core.rt.clockNs(8) - t0);
        std.debug.print("\n[cmp] PSOLA+pYIN: latency {d} smp ({d:.1} ms), CPU {d:.2} % of one core (stereo, 10 s in {d:.1} ms)\n", .{ z.latency(), @as(f64, @floatFromInt(z.latency())) / fs * 1000, ns / 1e9 / 10 * 100, ns / 1e6 });
    }
    // PV: constant oracle ratio (it cannot change ratio per frame without a reset)
    const v = try gpa.create(stretch.Pv);
    defer gpa.destroy(v);
    for ([_]u16{ 4096, 1024 }) |n| {
        const ratio = std.math.pow(f64, 2, -30.0 / 1200.0);
        const mk = struct {
            const ident = [_]f64{ 0, 1e9 };
            fn src(x: []const f32, r: f64, nn: u16, l: usize) stretch.Source {
                _ = l;
                return .{ .ch = .{ x, x }, .mono = true, .map = .{ .t = &ident, .s = &ident }, .origin = 0, .pitch = r, .algo = .pv, .pv = .{ .n = nn, .transients = false } };
            }
        };
        v.init();
        var s = mk.src(vow, 1, n, len);
        const t0 = core.rt.clockNs(8);
        var t: usize = 0;
        s.pitch = std.math.pow(f64, 2, 3.0 / 12.0);
        while (t < len) : (t += 256) v.render(&s, 1, @intCast(t), y[t..][0..256], yr[t..][0..256]);
        const ns: f64 = @floatFromInt(core.rt.clockNs(8) - t0);
        const cshift = 1200 * @log2(centroid(y[20_000..], fs) / centroid(vow[20_000..], fs));
        // accuracy on the sine with the oracle ratio
        v.init();
        s = mk.src(sine, ratio, n, len);
        t = 0;
        while (t < len) : (t += 256) v.render(&s, 2, @intCast(t), y[t..][0..256], yr[t..][0..256]);
        const err = 1200 * @log2(meanHz(y[12_000..96_000], fs) / 220);
        // lookahead: cut the source at X and find the first output sample that changes
        const cut = try gpa.dupe(f32, vow[0..96_000]);
        defer gpa.free(cut);
        @memset(cut[48_000..], 0);
        const ya = try gpa.alloc(f32, 96_000);
        defer gpa.free(ya);
        const yb = try gpa.alloc(f32, 96_000);
        defer gpa.free(yb);
        for ([_][]const f32{ vow[0..96_000], cut }, [_][]f32{ ya, yb }) |sx, out| {
            v.init();
            const ss = mk.src(sx, std.math.pow(f64, 2, 1.0 / 12.0), n, 96_000);
            t = 0;
            while (t < 96_000) : (t += 256) v.render(&ss, 3, @intCast(t), out[t..][0..256], yr[t..][0..256]);
        }
        var first: usize = 96_000;
        for (ya, yb, 0..) |a, b, k| if (a != b) {
            first = k;
            break;
        };
        // the pv keeps duration (output time k plays source time k), so lookahead = cut − first
        const look = 48_000.0 - @as(f64, @floatFromInt(first));
        std.debug.print("[cmp] stretch.Pv n={d}: lookahead {d:.0} smp ({d:.1} ms), CPU {d:.2} % (mono, 10 s in {d:.1} ms), oracle-ratio sine error {d:.3} c, +3 st vowel centroid moves {d:.0} c\n", .{ n, look, look / fs * 1000, ns / 1e9 / 10 * 100, ns / 1e6, err, cshift });
    }
}

test "cpu: Tune per voice in Live and Mix (printed; 10 s mono, 128-sample blocks)" {
    const fs = 48_000.0;
    const s = try singer.synth(&singer.phrase, .{ .seed = 11 });
    const n: usize = 480_000;
    const x = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(x);
    for (x, 0..) |*v, i| v.* = s.x[i % s.x.len];
    for ([_]Mode{ .live, .mix }) |mode| {
        const z = try newTune(fs);
        defer testing.allocator.destroy(z);
        const y = try testing.allocator.dupe(f32, x);
        defer testing.allocator.free(y);
        const t0 = std.Io.Clock.awake.now(testing.io);
        runBlocks(z, .{ .mode = mode, .scale = .minor, .key = 9 }, y, 128);
        const ns: f64 = @floatFromInt(t0.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds);
        std.debug.print("[tune cpu] {s}: {d:.2} % of one core per mono voice (latency {d} smp = {d:.1} ms)\n", .{ @tagName(mode), ns / 1e9 / 10 * 100, z.latency(), @as(f64, @floatFromInt(z.latency())) / fs * 1000 });
    }
}

test "R38: Mix latency <= 160 ms at 44.1/48/96 kHz; Live = 12 ms" {
    for ([_]f64{ 44_100, 48_000, 96_000 }) |fs| {
        const mix_lat = Tune.latencyFor(fs, .mix);
        const mix_ms = @as(f64, @floatFromInt(mix_lat)) / fs * 1000.0;
        const live_lat = Tune.latencyFor(fs, .live);
        const live_ms = @as(f64, @floatFromInt(live_lat)) / fs * 1000.0;
        std.debug.print("[tune lat] {d:.0} Hz: Live {d} smp ({d:.2} ms), Mix {d} smp ({d:.2} ms)\n", .{ fs, live_lat, live_ms, mix_lat, mix_ms });
        try testing.expect(mix_ms <= 160.0);
        try testing.expect(live_ms < 15.0);
    }
}

test "R38: GCI epoch ring locks to vocal glottal impulses & True-Envelope shifts formants cleanly" {
    const fs = 48_000.0;
    const s = try singer.synth(&singer.phrase, .{ .seed = 11 });
    const z = try newTune(fs);
    defer testing.allocator.destroy(z);
    const y = try testing.allocator.dupe(f32, s.x[0..48_000]);
    defer testing.allocator.free(y);
    runBlocks(z, .{ .mode = .mix, .scale = .minor, .key = 9, .formant = 1.0, .formant_shift = 4.0 }, y, 128);
    // GCI epoch tracker populated consistent epochs across the 1 s vocal phrase
    try testing.expect(z.gci.n_epoch > 80);
    // Lock-free pitch trace ring recorded voiced frames
    var pts: [64]TracePt = undefined;
    const n_pts = z.trace.snapshot(&pts);
    try testing.expect(n_pts >= 32);
    var any_voiced = false;
    for (pts[0..n_pts]) |pt| if (pt.voiced and pt.det_midi > 30 and pt.cor_midi > 30) {
        any_voiced = true;
    };
    try testing.expect(any_voiced);

    // True-Envelope formant shift (+4 st vs -4 st) moves spectral centroid in opposite directions
    const vx = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(vx);
    vowel(vx, fs, 150, 900);
    const c_in = centroid(vx[20_000..], fs);
    var c_shift: [2]f64 = undefined;
    for ([_]f32{ 4.0, -4.0 }, 0..) |fsh, j| {
        const vy = try testing.allocator.dupe(f32, vx);
        defer testing.allocator.free(vy);
        const zt = try newTune(fs);
        defer testing.allocator.destroy(zt);
        runBlocks(zt, .{ .mode = .mix, .target_note = 50, .formant = 1, .formant_shift = fsh }, vy, 128);
        c_shift[j] = 1200 * @log2(centroid(vy[20_000 + zt.latency() ..], fs) / c_in);
    }
    std.debug.print("[tune te] formant_shift +4 st -> {d:.0} c, -4 st -> {d:.0} c\n", .{ c_shift[0], c_shift[1] });
    try testing.expect(c_shift[0] > 180);
    try testing.expect(c_shift[1] < -180);
}

test "R38: Flex-Tune, Breathiness, Voice Range (params 12-14) and 1/97/128/512 determinism" {
    // 1. Flex-Tune: leaves small expressive inflections (+15 c) gentler than wide off-pitch (+45 c)
    var c_std: Corrector = .{};
    var c_flex: Corrector = .{};
    const hop = 256.0 / 48_000.0;
    const f_small = 440.0 * std.math.pow(f64, 2, 15.0 / 1200.0);
    const f_wide = 440.0 * std.math.pow(f64, 2, 45.0 / 1200.0);
    const r_std_small = c_std.step(.{ .speed_ms = 0, .flex_tune = 0 }, f_small, true, hop);
    const r_flex_small = c_flex.step(.{ .speed_ms = 0, .flex_tune = 1 }, f_small, true, hop);
    try testing.expect(@abs(1200 * @log2(r_flex_small.ratio)) < @abs(1200 * @log2(r_std_small.ratio)) * 0.5);
    c_flex.reset();
    const r_flex_wide = c_flex.step(.{ .speed_ms = 0, .flex_tune = 1 }, f_wide, true, hop);
    try testing.expect(@abs(1200 * @log2(r_flex_wide.ratio)) > @abs(1200 * @log2(r_flex_small.ratio)) * 2.0);

    // 2. paramsOfArmed reads reserved slots 12-14 cleanly
    var raw: [core.fx.max_params]f32 = @splat(0);
    raw[core.fx.tune.mix] = 1;
    raw[core.fx.tune.formant] = 1;
    raw[core.fx.tune.sensitivity] = 0.5;
    raw[param_flex_tune] = 0.6;
    raw[param_breathiness] = 0.35;
    raw[param_voice_range] = 3; // Tenor
    const pp = paramsOfArmed(&raw, false);
    try testing.expectApproxEqAbs(@as(f32, 0.6), pp.flex_tune, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.35), pp.breathiness, 1e-6);
    try testing.expectEqual(VoiceRange.tenor, pp.voice_range);

    // 3. Bit-identical determinism across 1 / 97 / 128 / 512 blocks with True-Envelope + Flex + Breathiness
    const fs = 48_000.0;
    const blocks = [_]usize{ 1, 97, 128, 512 };
    var outs: [4][]f32 = undefined;
    const vib: Vib = .{ .fs = fs, .f = 196, .depth = 45, .rate = 5 };
    for (&outs, blocks) |*o, bs| {
        o.* = try testing.allocator.alloc(f32, 36_000);
        vib.render(o.*);
        const z = try newTune(fs);
        defer testing.allocator.destroy(z);
        runBlocks(z, .{
            .mode = .mix,
            .speed_ms = 15,
            .formant = 0.5,
            .formant_shift = 2.5,
            .flex_tune = 0.5,
            .breathiness = 0.25,
            .voice_range = .tenor,
            .scale = .major,
            .key = 0,
        }, o.*, bs);
    }
    defer for (outs) |o| testing.allocator.free(o);
    try testing.expectEqualSlices(f32, outs[0], outs[1]);
    try testing.expectEqualSlices(f32, outs[0], outs[2]);
    try testing.expectEqualSlices(f32, outs[0], outs[3]);
}
