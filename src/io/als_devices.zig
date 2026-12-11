//! Live's built-in devices in an `.als` → 3DAW devices or track settings (M4).
//!
//! Clean-room (D2, D25): only the values the set's XML stores are read; the mapping follows
//! Live's documented controls, never its binaries.
//! - EQ Eight (`Eq8`): eight bands, `Bands.N/ParameterA/{IsOn, Mode, Freq, Gain, Q}` (ParameterB
//!   is the second channel in L/R or M/S mode), `Scale` (gain scale), `GlobalGain`, `Mode`.
//!   Filter modes in the order of Live's manual: 0 low cut 48 dB, 1 low cut 12 dB, 2 low shelf,
//!   3 bell, 4 notch, 5 high shelf, 6 high cut 12 dB, 7 high cut 48 dB.
//!   → our 8-band EQ (`core.EqBand` per band), gains × Scale; the device's own On → bypass.
//! - Utility (`StereoGain`): `Gain` (linear; `LegacyGain` dB when `LegacyMode`), `Balance`,
//!   `Mute` → folded into the track's gain, pan and mute. Phase invert, width, mono, bass mono
//!   and channel mode have no 3DAW equivalent yet and are reported.
const std = @import("std");
const core = @import("core");

pub const Kind = enum { none, eq8, utility, compressor, glue, delay, reverb, limiter, saturator, cabinet };

pub fn kindOf(tag: []const u8) Kind {
    if (std.mem.eql(u8, tag, "Eq8")) return .eq8;
    if (std.mem.eql(u8, tag, "StereoGain")) return .utility;
    // D100: Live's dynamics, delay and reverb → 3DAW's compressor, delay and reverb (their main
    // controls; the sound is ours, so render parity is a loudness tolerance, not a null)
    if (std.mem.eql(u8, tag, "Compressor2")) return .compressor;
    if (std.mem.eql(u8, tag, "GlueCompressor")) return .glue;
    if (std.mem.eql(u8, tag, "Delay")) return .delay;
    if (std.mem.eql(u8, tag, "Reverb")) return .reverb;
    if (std.mem.eql(u8, tag, "Limiter")) return .limiter;
    if (std.mem.eql(u8, tag, "Saturator")) return .saturator;
    if (std.mem.eql(u8, tag, "Cabinet")) return .cabinet; // D100 live-devices
    return .none;
}

/// D100: a top-level `X/Manual` value of a mapped device (names point into the set's XML).
pub const Val = struct { name: []const u8, v: f64 };

pub const Band = struct { on: bool = false, mode: i64 = 3, freq: f64 = 1000, gain: f64 = 0, q: f64 = 0.71 };

pub const Builtin = struct {
    kind: Kind = .none,
    // EQ Eight
    bands: [8]Band = @splat(.{}),
    eq_mode: i64 = 0,
    scale: f64 = 1,
    global_gain: f64 = 0,
    // Utility
    gain: f64 = 1,
    legacy_gain: f64 = 0,
    legacy_mode: bool = false,
    balance: f64 = 0,
    mute: bool = false,
    phase: bool = false,
    width: f64 = 1,
    mono: bool = false,
    bass_mono: bool = false,
    channel_mode: i64 = 1,
    // D100: Compressor / Glue / Delay / Reverb — their top-level manual values
    vals: [48]Val = undefined,
    n_vals: usize = 0,

    pub fn get(b: *const Builtin, name: []const u8) ?f64 {
        for (b.vals[0..b.n_vals]) |x| if (eq(x.name, name)) return x.v;
        return null;
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn num(v: ?[]const u8) f64 {
    const x = std.fmt.parseFloat(f64, v orelse return 0) catch return 0;
    return if (std.math.isFinite(x)) x else 0;
}

fn yes(v: ?[]const u8) bool {
    return eq(v orelse "", "true");
}

/// One element below the device tag (`rel` = path below it), as `als_plugins.field` sees it.
pub fn field(b: *Builtin, rel: []const []const u8, value: ?[]const u8) void {
    const R = rel.len;
    switch (b.kind) {
        .none => {},
        .eq8 => {
            if (R == 1 and eq(rel[0], "Mode")) b.eq_mode = @intFromFloat(num(value));
            if (R == 2 and eq(rel[1], "Manual")) {
                if (eq(rel[0], "Scale")) b.scale = num(value);
                if (eq(rel[0], "GlobalGain")) b.global_gain = num(value);
            }
            if (R == 4 and std.mem.startsWith(u8, rel[0], "Bands.") and eq(rel[1], "ParameterA") and eq(rel[3], "Manual")) {
                const i = std.fmt.parseInt(usize, rel[0]["Bands.".len..], 10) catch return;
                if (i >= 8) return;
                const bd = &b.bands[i];
                const f = rel[2];
                if (eq(f, "IsOn")) bd.on = yes(value) else if (eq(f, "Mode")) bd.mode = @intFromFloat(num(value)) else if (eq(f, "Freq")) bd.freq = num(value) else if (eq(f, "Gain")) bd.gain = num(value) else if (eq(f, "Q")) bd.q = num(value);
            }
        },
        .compressor, .glue, .delay, .reverb, .limiter, .saturator, .cabinet => {
            if (R != 2 or !eq(rel[1], "Manual") or b.n_vals == b.vals.len) return;
            const v = value orelse return;
            const x: f64 = if (eq(v, "true")) 1 else if (eq(v, "false")) 0 else num(v);
            b.vals[b.n_vals] = .{ .name = rel[0], .v = x };
            b.n_vals += 1;
        },
        .utility => {
            if (R == 1 and eq(rel[0], "LegacyMode")) b.legacy_mode = yes(value);
            if (R != 2 or !eq(rel[1], "Manual")) return;
            const f = rel[0];
            if (eq(f, "Gain")) b.gain = num(value) else if (eq(f, "LegacyGain")) b.legacy_gain = num(value) else if (eq(f, "Balance")) b.balance = num(value) else if (eq(f, "Mute")) b.mute = yes(value) else if (eq(f, "PhaseInvertL") or eq(f, "PhaseInvertR")) b.phase = b.phase or yes(value) else if (eq(f, "StereoWidth")) b.width = num(value) else if (eq(f, "Mono")) b.mono = yes(value) else if (eq(f, "BassMono")) b.bass_mono = yes(value) else if (eq(f, "ChannelMode")) b.channel_mode = @intFromFloat(num(value));
        },
    }
}

/// EQ Eight band → our band (gains scaled by `Scale`, values clamped to what core accepts).
pub fn eqBand(b: *const Builtin, i: usize) core.EqBand {
    const s = b.bands[i];
    const kind: core.project.EqBandKind, const slope: u8 = switch (s.mode) {
        0 => .{ .low_cut, 48 },
        1 => .{ .low_cut, 12 },
        2 => .{ .low_shelf, 12 },
        4 => .{ .notch, 12 },
        5 => .{ .high_shelf, 12 },
        6 => .{ .high_cut, 12 },
        7 => .{ .high_cut, 48 },
        else => .{ .bell, 12 },
    };
    return .{
        .on = s.on,
        .kind = kind,
        .freq_hz = @floatCast(std.math.clamp(s.freq, 10, 30_000)),
        .gain_db = @floatCast(std.math.clamp(s.gain * b.scale, -30, 30)),
        .q = @floatCast(std.math.clamp(s.q, 0.01, 40)),
        .slope_db = slope,
    };
}

/// D100: a mapped device's settings as (3DAW fx param, real value) pairs for `set_fx_param`;
/// the 3DAW device kind is `deviceKind`. Units follow Live's controls as the `.als` stores them
/// (Compressor threshold as linear amplitude, times in ms, Glue's stepped controls as indices,
/// Delay time in seconds, Reverb decay/pre-delay in ms).
pub fn fxParams(b: *const Builtin, out: *[24][2]f32) []const [2]f32 {
    const F = core.project.fx;
    var n: usize = 0;
    const put = struct {
        fn f(o: *[24][2]f32, k: *usize, p: u32, v: f64) void {
            if (k.* == o.len or !std.math.isFinite(v)) return;
            o[k.*] = .{ @floatFromInt(p), @floatCast(v) };
            k.* += 1;
        }
    }.f;
    switch (b.kind) {
        .compressor => {
            if (b.get("Threshold")) |x| put(out, &n, F.comp.threshold, 20 * std.math.log10(@max(x, 1e-6)));
            if (b.get("Ratio")) |x| put(out, &n, F.comp.ratio, x);
            if (b.get("Knee")) |x| put(out, &n, F.comp.knee, x);
            if (b.get("Attack")) |x| put(out, &n, F.comp.attack, x);
            if (b.get("Release")) |x| put(out, &n, F.comp.release, x);
            if (b.get("Model")) |x| put(out, &n, F.comp.detector, if (x >= 0.5 and x < 1.5) 1 else 0);
            if (b.get("Gain")) |x| put(out, &n, F.comp.makeup, x);
            if (b.get("DryWet")) |x| put(out, &n, F.comp.mix, x);
            if (b.get("LookAhead")) |x| put(out, &n, F.comp.lookahead, if (x >= 1.5) 10 else if (x >= 0.5) 1 else 0);
        },
        .glue => {
            // Glue's stepped controls (read from Live 12.2.7's own display strings): ratio 2 / 4 /
            // 10; attack .01 … 30 ms; release .1 … 1.2 s, then A (Auto, taken as .4 s).
            // Calibrated black-box against Live's render of a 1 kHz level staircase (threshold
            // −17.1, ratio 4, attack 1 ms, release .6 s; docs/tests/render-parity/report.md §3c):
            // gain reduction 0.97 / 3.46 / 6.18 / 9.05 / 12.02 dB at −16 / −12 / −8 / −4 / 0 dBFS
            // peak = a ~10 dB soft knee with its threshold ~1.1 dB above the knob (in peak terms;
            // RMS detection, which fits music better, reads a sine 3 dB lower), and a release
            // whose time constant is ~0.375 × the knob (".6" recovers with τ ≈ 0.225 s). Ours
            // then lands within 0.4 dB of Live on that staircase; on dense mastered music it
            // still compresses harder (P3 T01: −5.6 LU), which a crest-factor test should pin.
            const ratios = [_]f64{ 2, 4, 10 };
            const attacks = [_]f64{ 0.01, 0.1, 0.3, 1, 3, 10, 30 };
            const releases = [_]f64{ 100, 200, 400, 600, 800, 1200, 400 };
            const release_tau = 0.375;
            const thr_offset = 1.1 - 3.0103; // RMS detector: a sine reads 3 dB under its peak
            const knee = 10;
            const idx = struct {
                fn f(x: f64, len: usize) usize {
                    return @intFromFloat(std.math.clamp(@round(x), 0, @as(f64, @floatFromInt(len - 1))));
                }
            }.f;
            put(out, &n, F.comp.threshold, (b.get("Threshold") orelse 0) + thr_offset);
            if (b.get("Ratio")) |x| put(out, &n, F.comp.ratio, ratios[idx(x, ratios.len)]);
            if (b.get("Attack")) |x| put(out, &n, F.comp.attack, attacks[idx(x, attacks.len)]);
            put(out, &n, F.comp.release, release_tau * releases[idx(b.get("Release") orelse 3, releases.len)]);
            put(out, &n, F.comp.knee, knee);
            put(out, &n, F.comp.detector, 1); // RMS
            if (b.get("Makeup")) |x| put(out, &n, F.comp.makeup, x);
            if (b.get("DryWet")) |x| put(out, &n, F.comp.mix, x);
        },
        .delay => {
            if (b.get("DelayLine_SyncL")) |x| put(out, &n, F.delay.sync, if (x >= 0.5) 1 else 0);
            if (b.get("DelayLine_SyncedSixteenthL")) |x| {
                const six = [_]f64{ 1, 2, 3, 4, 5, 6, 8, 16 };
                const q = six[@intFromFloat(std.math.clamp(@round(x), 0, 7))] / 4;
                var best: usize = 0;
                for (0..F.divisions.len - 2) |i| if (@abs(F.divisionQuarters(i, 4) - q) < @abs(F.divisionQuarters(best, 4) - q)) {
                    best = i;
                };
                put(out, &n, F.delay.division, @floatFromInt(best));
            }
            if (b.get("DelayLine_TimeL")) |x| put(out, &n, F.delay.time, x * 1000);
            if (b.get("Feedback")) |x| put(out, &n, F.delay.feedback, x);
            if (b.get("DelayLine_PingPong")) |x| put(out, &n, F.delay.pingpong, x);
            if (b.get("Filter_On")) |on| {
                if (on >= 0.5) {
                    const c = b.get("Filter_Frequency") orelse 1000;
                    const bw = b.get("Filter_Bandwidth") orelse 9;
                    put(out, &n, F.delay.hp, c / std.math.pow(f64, 2, bw / 2));
                    put(out, &n, F.delay.lp, c * std.math.pow(f64, 2, bw / 2));
                } else {
                    put(out, &n, F.delay.hp, 20);
                    put(out, &n, F.delay.lp, 20000);
                }
            }
            if (b.get("DryWet")) |x| put(out, &n, F.delay.mix, x);
        },
        .limiter => {
            if (b.get("Gain")) |x| put(out, &n, F.lim.input, x);
            if (b.get("Ceiling")) |x| put(out, &n, F.lim.ceiling, x);
            if (b.get("Release")) |x| put(out, &n, F.lim.release, x);
            if (b.get("Lookahead")) |x| put(out, &n, F.lim.lookahead, if (x >= 1.5) 6 else if (x >= 0.5) 3 else 1.5);
        },
        .saturator => {
            if (b.get("PreDrive")) |x| put(out, &n, F.sat.drive, x);
            // Live's curve types → ours: Analog Clip → Tube, Soft Sine → Soft, Sinoid Fold → Fold,
            // Digital Clip → Hard; the waveshaper types without a counterpart → Soft
            if (b.get("Type")) |x| put(out, &n, F.sat.curve, switch (@as(i64, @intFromFloat(@round(x)))) {
                0 => 2,
                4 => 3,
                5 => 1,
                else => 0,
            });
            if (b.get("PostDrive")) |x| put(out, &n, F.sat.output, x);
            if (b.get("DryWet")) |x| put(out, &n, F.sat.mix, x);
        },
        .reverb => {
            if (b.get("DecayTime")) |x| put(out, &n, F.reverb.space, x / 1000);
            if (b.get("PreDelay")) |x| put(out, &n, F.reverb.predelay, x);
            if (b.get("StereoSeparation")) |x| put(out, &n, F.reverb.width, x / 100);
            if (b.get("MixDirect")) |x| put(out, &n, F.reverb.mix, x);
        },
        else => {},
    }
    return out[0..n];
}

/// The 3DAW device a mapped Live device becomes.
pub fn deviceKind(k: Kind) ?core.project.DeviceKind {
    return switch (k) {
        .compressor, .glue => .compressor,
        .delay => .delay,
        .reverb => .reverb,
        .limiter => .limiter,
        .saturator => .saturator,
        else => null,
    };
}

/// Utility's level in dB (−150 = silence).
pub fn utilityDb(b: *const Builtin) f32 {
    if (b.legacy_mode) return @floatCast(std.math.clamp(b.legacy_gain, -150, 35));
    if (b.gain <= 0.0000001) return -150;
    return @floatCast(std.math.clamp(20 * std.math.log10(b.gain), -150, 35));
}

/// What a Utility does that we drop (for the report), or null.
pub fn utilityLoss(b: *const Builtin) ?[]const u8 {
    if (b.phase) return "phase invert";
    if (b.mono or @abs(b.width - 1) > 1e-6) return "width/mono";
    if (b.bass_mono) return "bass mono";
    if (b.channel_mode != 1) return "channel mode";
    return null;
}


// ---- D100 live-devices: Cabinet → 3DAW EQ
//
// Cabinet is linear (a 1 kHz staircase comes out in exact 4 dB steps) and has no latency, so it
// imports as a 3DAW EQ whose bands were fitted (tools/live-devices/eqfit.zig, matched design) to
// Live 12.2.7's measured response of each setting to our own sweep (§3d). Fit error is the RMS dB
// over 1/6-octave points, 30 Hz–16 kHz; settings not measured use the nearest one (reported).
pub const CabBand = struct { kind: core.project.EqBandKind, freq: f32, gain: f32, q: f32, slope: u8 };
pub const CabFit = struct { cab: u8, pos: u8, dynamic: bool, wet: f32, rms_db: f32, bands: []const CabBand };
pub const cabinet_fits = [_]CabFit{
    .{ .cab = 0, .pos = 0, .dynamic = false, .wet = 1.0, .rms_db = 0.47, .bands = &.{ .{ .kind = .low_cut, .freq = 121.7, .gain = 0.00, .q = 0.707, .slope = 12 }, .{ .kind = .high_cut, .freq = 3251.6, .gain = 0.00, .q = 0.786, .slope = 24 }, .{ .kind = .bell, .freq = 20.0, .gain = -0.21, .q = 0.530, .slope = 12 }, .{ .kind = .bell, .freq = 38.1, .gain = 11.77, .q = 1.439, .slope = 12 }, .{ .kind = .bell, .freq = 127.9, .gain = -4.12, .q = 0.971, .slope = 12 }, .{ .kind = .bell, .freq = 122.9, .gain = 0.95, .q = 2.162, .slope = 12 }, .{ .kind = .bell, .freq = 41.7, .gain = -2.92, .q = 6.018, .slope = 12 }, .{ .kind = .bell, .freq = 1471.4, .gain = -4.83, .q = 0.841, .slope = 12 }, .{ .kind = .bell, .freq = 228.2, .gain = 1.20, .q = 0.298, .slope = 12 }, .{ .kind = .bell, .freq = 5775.5, .gain = 11.07, .q = 4.428, .slope = 12 }, .{ .kind = .bell, .freq = 8261.2, .gain = 7.81, .q = 4.516, .slope = 12 }, .{ .kind = .bell, .freq = 19015.2, .gain = 16.10, .q = 2.204, .slope = 12 } } },
    .{ .cab = 4, .pos = 2, .dynamic = false, .wet = 1.0, .rms_db = 0.85, .bands = &.{ .{ .kind = .low_cut, .freq = 119.7, .gain = 0.00, .q = 1.048, .slope = 12 }, .{ .kind = .high_cut, .freq = 2976.4, .gain = 0.00, .q = 2.697, .slope = 12 }, .{ .kind = .bell, .freq = 139.0, .gain = -5.88, .q = 0.121, .slope = 12 }, .{ .kind = .bell, .freq = 23.2, .gain = 9.90, .q = 1.564, .slope = 12 }, .{ .kind = .bell, .freq = 156.0, .gain = 7.30, .q = 0.698, .slope = 12 }, .{ .kind = .bell, .freq = 37.7, .gain = 4.59, .q = 3.272, .slope = 12 }, .{ .kind = .bell, .freq = 1153.0, .gain = -11.84, .q = 0.634, .slope = 12 }, .{ .kind = .bell, .freq = 2144.9, .gain = -6.22, .q = 1.318, .slope = 12 }, .{ .kind = .bell, .freq = 1214.4, .gain = 6.00, .q = 0.220, .slope = 12 }, .{ .kind = .bell, .freq = 1862.9, .gain = -6.76, .q = 1.357, .slope = 12 }, .{ .kind = .bell, .freq = 7667.7, .gain = -16.06, .q = 1.259, .slope = 12 }, .{ .kind = .bell, .freq = 13506.9, .gain = -28.03, .q = 4.083, .slope = 12 } } },
    .{ .cab = 4, .pos = 2, .dynamic = true, .wet = 0.6904761791, .rms_db = 0.72, .bands = &.{ .{ .kind = .low_cut, .freq = 120.0, .gain = 0.00, .q = 0.546, .slope = 12 }, .{ .kind = .high_cut, .freq = 3866.9, .gain = 0.00, .q = 1.633, .slope = 12 }, .{ .kind = .bell, .freq = 125.4, .gain = -0.03, .q = 0.101, .slope = 12 }, .{ .kind = .bell, .freq = 397.9, .gain = 6.18, .q = 0.375, .slope = 12 }, .{ .kind = .bell, .freq = 36.3, .gain = 10.30, .q = 1.017, .slope = 12 }, .{ .kind = .bell, .freq = 158.9, .gain = 7.85, .q = 2.245, .slope = 12 }, .{ .kind = .bell, .freq = 118.4, .gain = 11.39, .q = 7.033, .slope = 12 }, .{ .kind = .bell, .freq = 61.1, .gain = -12.62, .q = 8.966, .slope = 12 }, .{ .kind = .bell, .freq = 3152.3, .gain = -11.40, .q = 1.545, .slope = 12 }, .{ .kind = .bell, .freq = 2521.5, .gain = -5.11, .q = 0.258, .slope = 12 }, .{ .kind = .bell, .freq = 1280.5, .gain = -7.19, .q = 0.819, .slope = 12 }, .{ .kind = .bell, .freq = 14407.2, .gain = 18.02, .q = 0.934, .slope = 12 } } },
    .{ .cab = 1, .pos = 0, .dynamic = false, .wet = 1.0, .rms_db = 0.88, .bands = &.{ .{ .kind = .low_cut, .freq = 46.7, .gain = 0.00, .q = 0.707, .slope = 24 }, .{ .kind = .high_cut, .freq = 3287.7, .gain = 0.00, .q = 1.958, .slope = 12 }, .{ .kind = .bell, .freq = 932.6, .gain = -6.00, .q = 0.100, .slope = 12 }, .{ .kind = .bell, .freq = 982.3, .gain = 2.72, .q = 0.316, .slope = 12 }, .{ .kind = .bell, .freq = 48.6, .gain = -8.07, .q = 1.363, .slope = 12 }, .{ .kind = .bell, .freq = 285.1, .gain = 5.41, .q = 0.564, .slope = 12 }, .{ .kind = .bell, .freq = 94.6, .gain = -1.62, .q = 1.268, .slope = 12 }, .{ .kind = .bell, .freq = 364.0, .gain = -6.26, .q = 2.432, .slope = 12 }, .{ .kind = .bell, .freq = 70.3, .gain = -3.72, .q = 1.712, .slope = 12 }, .{ .kind = .bell, .freq = 10376.9, .gain = -13.37, .q = 0.405, .slope = 12 }, .{ .kind = .bell, .freq = 6130.1, .gain = 18.25, .q = 11.513, .slope = 12 }, .{ .kind = .bell, .freq = 2775.6, .gain = -9.14, .q = 12.000, .slope = 12 } } },
    .{ .cab = 2, .pos = 0, .dynamic = false, .wet = 1.0, .rms_db = 1.24, .bands = &.{ .{ .kind = .low_cut, .freq = 60.0, .gain = 0.00, .q = 0.743, .slope = 12 }, .{ .kind = .high_cut, .freq = 3000.0, .gain = 0.00, .q = 0.487, .slope = 24 }, .{ .kind = .bell, .freq = 5327.2, .gain = -7.10, .q = 0.100, .slope = 12 }, .{ .kind = .bell, .freq = 31.7, .gain = 6.19, .q = 2.855, .slope = 12 }, .{ .kind = .bell, .freq = 22.5, .gain = -5.87, .q = 0.609, .slope = 12 }, .{ .kind = .bell, .freq = 373.6, .gain = -4.97, .q = 3.140, .slope = 12 }, .{ .kind = .bell, .freq = 2588.5, .gain = 5.49, .q = 1.084, .slope = 12 }, .{ .kind = .bell, .freq = 61.1, .gain = -3.05, .q = 2.465, .slope = 12 }, .{ .kind = .bell, .freq = 4131.7, .gain = 6.75, .q = 9.595, .slope = 12 }, .{ .kind = .bell, .freq = 231.2, .gain = 2.43, .q = 2.348, .slope = 12 }, .{ .kind = .bell, .freq = 5293.1, .gain = 14.50, .q = 1.411, .slope = 12 }, .{ .kind = .bell, .freq = 12260.3, .gain = 30.00, .q = 5.821, .slope = 12 } } },
    .{ .cab = 3, .pos = 0, .dynamic = false, .wet = 1.0, .rms_db = 0.48, .bands = &.{ .{ .kind = .low_cut, .freq = 60.0, .gain = 0.00, .q = 0.766, .slope = 24 }, .{ .kind = .high_cut, .freq = 3000.0, .gain = 0.00, .q = 1.001, .slope = 12 }, .{ .kind = .bell, .freq = 194.2, .gain = 4.02, .q = 0.231, .slope = 12 }, .{ .kind = .bell, .freq = 67.8, .gain = -11.26, .q = 0.776, .slope = 12 }, .{ .kind = .bell, .freq = 33.7, .gain = 12.58, .q = 1.563, .slope = 12 }, .{ .kind = .bell, .freq = 276.4, .gain = 2.08, .q = 0.400, .slope = 12 }, .{ .kind = .bell, .freq = 1043.7, .gain = -6.59, .q = 0.537, .slope = 12 }, .{ .kind = .bell, .freq = 3013.6, .gain = 8.30, .q = 6.933, .slope = 12 }, .{ .kind = .bell, .freq = 149.3, .gain = -4.04, .q = 0.884, .slope = 12 }, .{ .kind = .bell, .freq = 12318.1, .gain = -24.49, .q = 0.847, .slope = 12 }, .{ .kind = .bell, .freq = 6979.4, .gain = 14.98, .q = 1.703, .slope = 12 }, .{ .kind = .bell, .freq = 9709.5, .gain = -21.77, .q = 4.100, .slope = 12 } } },
    .{ .cab = 0, .pos = 1, .dynamic = false, .wet = 1.0, .rms_db = 0.95, .bands = &.{ .{ .kind = .low_cut, .freq = 60.0, .gain = 0.00, .q = 0.708, .slope = 24 }, .{ .kind = .high_cut, .freq = 3000.0, .gain = 0.00, .q = 0.586, .slope = 24 }, .{ .kind = .bell, .freq = 1598.8, .gain = -10.87, .q = 1.706, .slope = 12 }, .{ .kind = .bell, .freq = 86.9, .gain = -10.06, .q = 0.737, .slope = 12 }, .{ .kind = .bell, .freq = 261.1, .gain = 10.21, .q = 0.359, .slope = 12 }, .{ .kind = .bell, .freq = 398.2, .gain = -7.74, .q = 0.926, .slope = 12 }, .{ .kind = .bell, .freq = 27.4, .gain = 18.72, .q = 1.857, .slope = 12 }, .{ .kind = .bell, .freq = 59.8, .gain = -4.36, .q = 1.530, .slope = 12 }, .{ .kind = .bell, .freq = 1891.4, .gain = -23.79, .q = 9.533, .slope = 12 }, .{ .kind = .bell, .freq = 12100.0, .gain = 12.10, .q = 0.685, .slope = 12 }, .{ .kind = .bell, .freq = 7748.4, .gain = -8.00, .q = 3.348, .slope = 12 }, .{ .kind = .bell, .freq = 7752.3, .gain = -12.26, .q = 1.793, .slope = 12 } } },
    .{ .cab = 0, .pos = 0, .dynamic = true, .wet = 1.0, .rms_db = 0.54, .bands = &.{ .{ .kind = .low_cut, .freq = 60.0, .gain = 0.00, .q = 0.707, .slope = 12 }, .{ .kind = .high_cut, .freq = 3494.3, .gain = 0.00, .q = 1.757, .slope = 12 }, .{ .kind = .bell, .freq = 111.9, .gain = 0.00, .q = 0.367, .slope = 12 }, .{ .kind = .bell, .freq = 35.9, .gain = 1.60, .q = 3.752, .slope = 12 }, .{ .kind = .bell, .freq = 241.6, .gain = 3.36, .q = 0.684, .slope = 12 }, .{ .kind = .bell, .freq = 71.5, .gain = -3.26, .q = 0.985, .slope = 12 }, .{ .kind = .bell, .freq = 852.4, .gain = 2.86, .q = 5.141, .slope = 12 }, .{ .kind = .bell, .freq = 90.0, .gain = 0.00, .q = 0.117, .slope = 12 }, .{ .kind = .bell, .freq = 1925.4, .gain = -10.01, .q = 1.209, .slope = 12 }, .{ .kind = .bell, .freq = 9583.4, .gain = -13.63, .q = 1.864, .slope = 12 }, .{ .kind = .bell, .freq = 3854.4, .gain = -14.28, .q = 2.822, .slope = 12 }, .{ .kind = .bell, .freq = 13255.6, .gain = -13.52, .q = 1.584, .slope = 12 } } },
};

/// The fitted setting for Cabinet type / mic position / mic type / dry-wet, and whether it is the
/// measured one (false = the nearest: same cabinet, else cabinet 1x12, condenser, near on-axis).
pub fn cabinetFit(cab: i64, pos: i64, dynamic: bool, wet: f64) struct { fit: *const CabFit, exact: bool } {
    var best: *const CabFit = &cabinet_fits[0];
    var score: i32 = -1;
    for (&cabinet_fits) |*c| {
        var s: i32 = 0;
        if (c.cab == cab) s += 8;
        if (c.pos == pos) s += 4;
        if (c.dynamic == dynamic) s += 2;
        if (@abs(c.wet - wet) < 0.01) s += 1;
        if (s > score) {
            score = s;
            best = c;
        }
    }
    return .{ .fit = best, .exact = score == 15 };
}

const testing = std.testing;

test "EQ Eight band modes, scale, clamps; Utility gain/balance" {
    var b: Builtin = .{ .kind = .eq8, .scale = 0.5 };
    b.bands[0] = .{ .on = true, .mode = 0, .freq = 5, .gain = 0, .q = 0.7 };
    b.bands[3] = .{ .on = true, .mode = 3, .freq = 1000, .gain = 12, .q = 2 };
    b.bands[7] = .{ .on = false, .mode = 7, .freq = 18000, .gain = 0, .q = 0.7 };
    const b0 = eqBand(&b, 0);
    try testing.expectEqual(core.project.EqBandKind.low_cut, b0.kind);
    try testing.expectEqual(@as(u8, 48), b0.slope_db);
    try testing.expectEqual(@as(f32, 10), b0.freq_hz);
    try testing.expectEqual(@as(f32, 6), eqBand(&b, 3).gain_db);
    try testing.expectEqual(core.project.EqBandKind.high_cut, eqBand(&b, 7).kind);
    try testing.expect(!eqBand(&b, 7).on);
    var u: Builtin = .{ .kind = .utility, .gain = 0.5 };
    try testing.expectApproxEqAbs(@as(f32, -6.0206), utilityDb(&u), 1e-3);
    u.legacy_mode = true;
    u.legacy_gain = -3;
    try testing.expectEqual(@as(f32, -3), utilityDb(&u));
    try testing.expect(utilityLoss(&u) == null);
    u.width = 0;
    try testing.expectEqualStrings("width/mono", utilityLoss(&u).?);
}

test "D100: Compressor, Glue, Delay and Reverb settings map onto 3DAW's devices" {
    const F = core.project.fx;
    const Find = struct {
        fn f(ps: []const [2]f32, p: u32) ?f32 {
            for (ps) |x| if (@as(u32, @intFromFloat(x[0])) == p) return x[1];
            return null;
        }
    };
    var buf: [24][2]f32 = undefined;
    var c: Builtin = .{ .kind = kindOf("Compressor2") };
    for ([_][]const []const u8{ &.{ "Threshold", "Manual" }, &.{ "Ratio", "Manual" }, &.{ "Attack", "Manual" }, &.{ "Model", "Manual" }, &.{ "LookAhead", "Manual" } }, [_][]const u8{ "0.25", "4", "3", "1", "2" }) |rel, v| field(&c, rel, v);
    var ps = fxParams(&c, &buf);
    try testing.expectEqual(core.project.DeviceKind.compressor, deviceKind(c.kind).?);
    try testing.expectApproxEqAbs(@as(f32, -12.041), Find.f(ps, F.comp.threshold).?, 1e-3);
    try testing.expectEqual(@as(f32, 4), Find.f(ps, F.comp.ratio).?);
    try testing.expectEqual(@as(f32, 1), Find.f(ps, F.comp.detector).?); // RMS
    try testing.expectEqual(@as(f32, 10), Find.f(ps, F.comp.lookahead).?);

    var g: Builtin = .{ .kind = kindOf("GlueCompressor") };
    for ([_][]const []const u8{ &.{ "Threshold", "Manual" }, &.{ "Ratio", "Manual" }, &.{ "Attack", "Manual" }, &.{ "Release", "Manual" } }, [_][]const u8{ "-20", "2", "3", "6" }) |rel, v| field(&g, rel, v);
    ps = fxParams(&g, &buf);
    try testing.expectApproxEqAbs(@as(f32, -21.9103), Find.f(ps, F.comp.threshold).?, 1e-3); // +1.1 dB −3 dB (RMS)
    try testing.expectEqual(@as(f32, 1), Find.f(ps, F.comp.detector).?);
    try testing.expectEqual(@as(f32, 10), Find.f(ps, F.comp.ratio).?);
    try testing.expectEqual(@as(f32, 1), Find.f(ps, F.comp.attack).?);
    try testing.expectEqual(@as(f32, 150), Find.f(ps, F.comp.release).?); // Auto: .4 s × 0.375
    try testing.expectEqual(@as(f32, 10), Find.f(ps, F.comp.knee).?);

    var d: Builtin = .{ .kind = kindOf("Delay") };
    for ([_][]const []const u8{ &.{ "DelayLine_SyncL", "Manual" }, &.{ "DelayLine_SyncedSixteenthL", "Manual" }, &.{ "Feedback", "Manual" }, &.{ "Filter_On", "Manual" }, &.{ "Filter_Frequency", "Manual" }, &.{ "Filter_Bandwidth", "Manual" } }, [_][]const u8{ "true", "3", "0.5", "true", "1000", "2" }) |rel, v| field(&d, rel, v);
    ps = fxParams(&d, &buf);
    try testing.expectEqual(core.project.DeviceKind.delay, deviceKind(d.kind).?);
    try testing.expectEqual(@as(f32, 1), Find.f(ps, F.delay.sync).?);
    try testing.expectEqual(@as(f32, 8), Find.f(ps, F.delay.division).?); // 4 sixteenths = 1/4
    try testing.expectApproxEqAbs(@as(f32, 500), Find.f(ps, F.delay.hp).?, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 2000), Find.f(ps, F.delay.lp).?, 1e-3);

    var r: Builtin = .{ .kind = kindOf("Reverb") };
    for ([_][]const []const u8{ &.{ "DecayTime", "Manual" }, &.{ "MixDirect", "Manual" } }, [_][]const u8{ "2500", "0.4" }) |rel, v| field(&r, rel, v);
    ps = fxParams(&r, &buf);
    try testing.expectEqual(@as(f32, 2.5), Find.f(ps, F.reverb.space).?);
    try testing.expectApproxEqAbs(@as(f32, 0.4), Find.f(ps, F.reverb.mix).?, 1e-6);
}

test "D100 live-devices: Cabinet settings pick their measured fit" {
    const a = cabinetFit(0, 0, false, 1);
    try testing.expect(a.exact);
    try testing.expect(a.fit.bands.len >= 3);
    const b = cabinetFit(4, 2, true, 0.6904761791);
    try testing.expect(b.exact);
    try testing.expectApproxEqAbs(@as(f32, 0.69), b.fit.wet, 0.01);
    const c = cabinetFit(2, 2, true, 1);
    try testing.expect(!c.exact);
    try testing.expectEqual(@as(u8, 2), c.fit.cab);
}
