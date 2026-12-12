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

pub const Kind = enum { none, eq8, utility, compressor, glue, delay, reverb, limiter, saturator, midi_pitch, midi_note_length, cabinet, auto_filter };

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
    if (std.mem.eql(u8, tag, "AutoFilter")) return .auto_filter; // D100 round 6
    // D100: Live MIDI effects kept as placeholders that the engine also plays
    if (std.mem.eql(u8, tag, "MidiPitcher")) return .midi_pitch;
    if (std.mem.eql(u8, tag, "MidiNoteLength")) return .midi_note_length;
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
    /// Auto Filter: its LFO's switch (`Lfo/IsOn`).
    lfo_on: bool = false,
    balance: f64 = 0,
    mute: bool = false,
    phase: bool = false,
    width: f64 = 1,
    mono: bool = false,
    bass_mono: bool = false,
    channel_mode: i64 = 1,
    // D100: Compressor / Glue sidechain: on, the routed source (`AudioIn/Track.<id>/<tap>`), its
    // gain (linear) and the S/C mix
    sc_on: bool = false,
    sc_target: []const u8 = "",
    sc_gain: f64 = 1,
    sc_mix: f64 = 1,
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
        .compressor, .glue, .delay, .reverb, .limiter, .saturator, .midi_pitch, .midi_note_length, .cabinet, .auto_filter => {
            if (b.kind == .auto_filter and R == 1 and eq(rel[0], "LegacyMode")) b.legacy_mode = yes(value);
            if (b.kind == .auto_filter and R == 3 and eq(rel[0], "Lfo") and eq(rel[1], "IsOn") and eq(rel[2], "Manual")) b.lfo_on = yes(value);
            if ((b.kind == .compressor or b.kind == .glue) and R >= 3 and eq(rel[0], "SideChain")) {
                if (R == 3 and eq(rel[1], "OnOff") and eq(rel[2], "Manual")) b.sc_on = yes(value);
                if (R == 3 and eq(rel[1], "DryWet") and eq(rel[2], "Manual")) b.sc_mix = num(value);
                if (R == 4 and eq(rel[1], "RoutedInput") and eq(rel[2], "Routable") and eq(rel[3], "Target")) b.sc_target = value orelse "";
                if (R == 4 and eq(rel[1], "RoutedInput") and eq(rel[2], "Volume") and eq(rel[3], "Manual")) b.sc_gain = num(value);
                return;
            }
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

// Glue's stepped controls (read from Live 12.2.7's own display strings): ratio 2 / 4 / 10;
// attack .01 … 30 ms; release .1 … 1.2 s, then A (Auto, taken as .4 s).
// Calibrated black-box against Live's renders (docs/tests/render-parity/report.md §3c, §3d):
//  - round 3, a 1 kHz level staircase: a ~10 dB soft knee, a single release time constant.
//  - round 4, pink noise at five levels, sines at 40 Hz–5 kHz, loud bursts of 50 ms–3 s then a
//    quiet probe, and kicks over noise, at attack 1 ms / release .6 and attack 10 ms / release .2:
//    the gain reduction is the same at every frequency (no sidechain filter), the release does
//    not depend on how long the signal was loud (not program-dependent), and noise is
//    compressed 2.2 dB more than a sine of the same RMS: the detector follows peaks (an RMS
//    detector compresses both alike). Peak detection with the threshold 0.64 dB above the knob,
//    attack ≈ 2.25 × the knob and release τ = 225 ms × (knob / .6 s)^0.586 (τ = 226 ms at .6,
//    118 ms at .2) lands within 0.15 dB of Live on every steady segment at 1 ms / .6.
pub const glue = struct {
    pub const ratios = [_]f64{ 2, 4, 10 };
    pub const attacks = [_]f64{ 0.01, 0.1, 0.3, 1, 3, 10, 30 };
    pub const releases = [_]f64{ 100, 200, 400, 600, 800, 1200, 400 };
    pub const thr_offset = 0.64;
    pub const attack_scale = 2.25;
    pub const knee = 10;
    pub fn idx(x: f64, len: usize) usize {
        return @intFromFloat(std.math.clamp(@round(x), 0, @as(f64, @floatFromInt(len - 1))));
    }
    /// Our release time (ms, the one-pole's τ) for Glue's release knob (ms).
    pub fn releaseMs(knob_ms: f64) f64 {
        return 225 * std.math.pow(f64, knob_ms / 600, 0.586);
    }
};

/// D100: one 3DAW parameter and its real value (units of `core.fx` / `core.EqBand`).
pub const Out = struct { param: u32, real: f64 };

/// D100: one value of a mapped Live device's parameter (`rel` = the parameter's path below the
/// device tag, e.g. `Threshold` or `Bands.3/ParameterA/Gain`; `v` in the units the `.als`
/// stores, as in its `Manual` and in its automation events) → the 3DAW parameters it sets. One
/// Live parameter can set two of ours (Delay's filter centre/bandwidth → high-pass and low-pass;
/// the other one comes from the device's static settings in `b`). Empty: no counterpart.
pub fn paramReal(b: *const Builtin, rel: []const []const u8, v: f64, out: *[2]Out) []const Out {
    const F = core.project.fx;
    const P = core.project.params;
    if (!std.math.isFinite(v)) return out[0..0];
    const one = struct {
        fn f(o: *[2]Out, p: u32, x: f64) []const Out {
            o[0] = .{ .param = p, .real = x };
            return o[0..1];
        }
    }.f;
    if (b.kind == .eq8) {
        if (rel.len != 3 or !std.mem.startsWith(u8, rel[0], "Bands.") or !eq(rel[1], "ParameterA")) return out[0..0];
        const band = std.fmt.parseInt(u32, rel[0]["Bands.".len..], 10) catch return out[0..0];
        if (band >= 8) return out[0..0];
        const f = rel[2];
        if (eq(f, "IsOn")) return one(out, P.eq(band, P.eq_on), if (v >= 0.5) 1 else 0);
        if (eq(f, "Freq")) return one(out, P.eq(band, P.eq_freq), std.math.clamp(v, 10, 30_000));
        if (eq(f, "Gain")) return one(out, P.eq(band, P.eq_gain), std.math.clamp(v * b.scale, -30, 30));
        if (eq(f, "Q")) return one(out, P.eq(band, P.eq_q), std.math.clamp(v, 0.01, 40));
        return out[0..0];
    }
    if (rel.len != 1) return out[0..0];
    const n = rel[0];
    switch (b.kind) {
        .compressor => {
            if (eq(n, "Threshold")) return one(out, F.comp.threshold, 20 * std.math.log10(@max(v, 1e-6)));
            if (eq(n, "Ratio")) return one(out, F.comp.ratio, v);
            if (eq(n, "Knee")) return one(out, F.comp.knee, v);
            if (eq(n, "Attack")) return one(out, F.comp.attack, v);
            if (eq(n, "Release")) return one(out, F.comp.release, v);
            if (eq(n, "Model")) return one(out, F.comp.detector, if (v >= 0.5 and v < 1.5) 1 else 0);
            if (eq(n, "Gain")) return one(out, F.comp.makeup, v);
            if (eq(n, "DryWet")) return one(out, F.comp.mix, v);
        },
        .glue => {
            if (eq(n, "Threshold")) return one(out, F.comp.threshold, v + glue.thr_offset);
            if (eq(n, "Ratio")) return one(out, F.comp.ratio, glue.ratios[glue.idx(v, glue.ratios.len)]);
            if (eq(n, "Attack")) return one(out, F.comp.attack, glue.attack_scale * glue.attacks[glue.idx(v, glue.attacks.len)]);
            if (eq(n, "Release")) return one(out, F.comp.release, glue.releaseMs(glue.releases[glue.idx(v, glue.releases.len)]));
            if (eq(n, "Makeup")) return one(out, F.comp.makeup, v);
            if (eq(n, "DryWet")) return one(out, F.comp.mix, v);
        },
        .delay => {
            if (eq(n, "DelayLine_SyncL")) return one(out, F.delay.sync, if (v >= 0.5) 1 else 0);
            if (eq(n, "DelayLine_SyncedSixteenthL")) {
                const six = [_]f64{ 1, 2, 3, 4, 5, 6, 8, 16 };
                const q = six[@intFromFloat(std.math.clamp(@round(v), 0, 7))] / 4;
                var best: usize = 0;
                for (0..F.divisions.len - 2) |i| if (@abs(F.divisionQuarters(i, 4) - q) < @abs(F.divisionQuarters(best, 4) - q)) {
                    best = i;
                };
                return one(out, F.delay.division, @floatFromInt(best));
            }
            if (eq(n, "DelayLine_TimeL")) return one(out, F.delay.time, v * 1000);
            if (eq(n, "Feedback")) return one(out, F.delay.feedback, v);
            if (eq(n, "DelayLine_PingPong")) return one(out, F.delay.pingpong, v);
            if (eq(n, "DryWet")) return one(out, F.delay.mix, v);
            const filt_f = eq(n, "Filter_Frequency");
            if (filt_f or eq(n, "Filter_Bandwidth")) {
                if ((b.get("Filter_On") orelse 1) < 0.5) return out[0..0];
                const c = if (filt_f) v else b.get("Filter_Frequency") orelse 1000;
                const bw = if (filt_f) b.get("Filter_Bandwidth") orelse 9 else v;
                const k = std.math.pow(f64, 2, bw / 2);
                out[0] = .{ .param = F.delay.hp, .real = c / k };
                out[1] = .{ .param = F.delay.lp, .real = c * k };
                return out[0..2];
            }
        },
        .limiter => {
            if (eq(n, "Gain")) return one(out, F.lim.input, v);
            if (eq(n, "Ceiling")) return one(out, F.lim.ceiling, v);
            if (eq(n, "Release")) return one(out, F.lim.release, v);
        },
        .saturator => {
            if (eq(n, "PreDrive")) return one(out, F.sat.drive, v);
            // Live's curve types → ours: Analog Clip → Tube, Soft Sine → Soft, Sinoid Fold → Fold,
            // Digital Clip → Hard; the waveshaper types without a counterpart → Soft
            if (eq(n, "Type")) return one(out, F.sat.curve, switch (@as(i64, @intFromFloat(std.math.clamp(@round(v), -1, 99)))) {
                0 => 2,
                4 => 3,
                5 => 1,
                else => 0,
            });
            if (eq(n, "PostDrive")) return one(out, F.sat.output, v);
            if (eq(n, "DryWet")) return one(out, F.sat.mix, v);
        },
        .reverb => {
            if (eq(n, "DecayTime")) return one(out, F.reverb.space, v / 1000);
            if (eq(n, "PreDelay")) return one(out, F.reverb.predelay, v);
            if (eq(n, "StereoSeparation")) return one(out, F.reverb.width, v / 100);
            if (eq(n, "MixDirect")) return one(out, F.reverb.mix, v);
        },
        else => {},
    }
    return out[0..0];
}

/// D100: a mapped device's settings as (3DAW fx param, real value) pairs for `set_fx_param`;
/// the 3DAW device kind is `deviceKind`. Units follow Live's controls as the `.als` stores them
/// (Compressor threshold as linear amplitude, times in ms, Glue's stepped controls as indices,
/// Delay time in seconds, Reverb decay/pre-delay in ms). Every stored value goes through
/// `paramReal`, the same mapping automation uses.
pub fn fxParams(b: *const Builtin, out: *[24][2]f32) []const [2]f32 {
    const F = core.project.fx;
    var n: usize = 0;
    const put = struct {
        fn f(o: *[24][2]f32, k: *usize, p: u32, v: f64) void {
            if (!std.math.isFinite(v)) return;
            for (o[0..k.*]) |*x| if (@as(u32, @intFromFloat(x[0])) == p) {
                x[1] = @floatCast(v); // a later value of the same param wins
                return;
            };
            if (k.* == o.len) return;
            o[k.*] = .{ @floatFromInt(p), @floatCast(v) };
            k.* += 1;
        }
    }.f;
    if (b.kind == .glue) { // Glue's defaults when the set leaves them out
        put(out, &n, F.comp.threshold, glue.thr_offset);
        put(out, &n, F.comp.release, glue.releaseMs(glue.releases[3]));
    }
    for (b.vals[0..b.n_vals]) |x| {
        var o: [2]Out = undefined;
        for (paramReal(b, &.{x.name}, x.v, &o)) |r| put(out, &n, r.param, r.real);
    }
    switch (b.kind) {
        .compressor => if (b.get("LookAhead")) |x| put(out, &n, F.comp.lookahead, if (x >= 1.5) 10 else if (x >= 0.5) 1 else 0),
        .glue => {
            put(out, &n, F.comp.knee, glue.knee);
            put(out, &n, F.comp.detector, 0); // peak (round 4)
        },
        .delay => if (b.get("Filter_On")) |on| if (on < 0.5) {
            put(out, &n, F.delay.hp, 20);
            put(out, &n, F.delay.lp, 20000);
        },
        .limiter => if (b.get("Lookahead")) |x| put(out, &n, F.lim.lookahead, if (x >= 1.5) 6 else if (x >= 0.5) 3 else 1.5),
        else => {},
    }
    return out[0..n];
}

/// D100: a Live MIDI effect 3DAW plays → its settings as (`core.fx.liveMidiSpecs` index, value)
/// for `set_fx_param` on its placeholder; `what` names a setting we do not follow (reported).
pub fn liveMidiParams(b: *const Builtin, out: *[8][2]f32, what: *?[]const u8) []const [2]f32 {
    var n: usize = 0;
    what.* = null;
    const put = struct {
        fn f(o: *[8][2]f32, k: *usize, p: u32, v: f64) void {
            o[k.*] = .{ @floatFromInt(p), @floatCast(v) };
            k.* += 1;
        }
    }.f;
    switch (b.kind) {
        .midi_pitch => {
            const L = core.fx.live_pitch;
            for ([_]struct { []const u8, u32 }{ .{ "Pitch", L.pitch }, .{ "Lowest", L.lowest }, .{ "Range", L.range } }) |x| if (b.get(x[0])) |v| put(out, &n, x[1], v);
            if ((b.get("UseCurrentScale") orelse 0) >= 0.5) what.* = "scale-degree transpose (Use Current Scale)";
            if ((b.get("RangeMode") orelse 0) >= 0.5) what.* = "Fold / Limit range mode";
            put(out, &n, L.played, if (what.* == null) 1 else 0);
        },
        .midi_note_length => {
            const L = core.fx.live_note_length;
            if (b.get("TimeLength")) |v| put(out, &n, L.time_ms, v);
            if (b.get("Gate")) |v| put(out, &n, L.gate, v);
            if ((b.get("Mode") orelse 0) >= 0.5) what.* = "note-off trigger";
            if ((b.get("SyncState") orelse 0) >= 0.5) what.* = "tempo-synced length";
            put(out, &n, L.played, if (what.* == null) 1 else 0);
        },
        else => {},
    }
    return out[0..n];
}

/// D100: a 3DAW device parameter's real value → its normalised automation value (0..1); null
/// when the parameter is not automatable. EQ fields use the engine's mapping
/// (`engine/automation.zig` `fromReal`, mirrored here: io does not depend on the engine).
pub fn toNorm(kind: core.project.DeviceKind, param: u32, real: f64) ?f32 {
    const P = core.project.params;
    const x: f32 = @floatCast(real);
    if (kind == .eq) {
        if (param / 8 >= 8) return null;
        const v: f32 = switch (param % 8) {
            P.eq_on => if (x >= 0.5) 1 else 0,
            P.eq_freq => @log(@max(x, 10) / 10) / @log(@as(f32, 3000)),
            P.eq_gain => (x + 30) / 60,
            P.eq_q => @log(@max(x, 0.1) / 0.1) / @log(@as(f32, 400)),
            else => return null,
        };
        return std.math.clamp(v, 0, 1);
    }
    const fk = core.project.fxKind(kind) orelse return null;
    const ss = core.fx.specs(fk);
    if (param >= ss.len or !ss[param].automatable) return null;
    return core.fx.toNorm(ss[param], x);
}

/// The inverse of `toNorm`.
pub fn fromNorm(kind: core.project.DeviceKind, param: u32, v_in: f32) ?f64 {
    const P = core.project.params;
    const v = std.math.clamp(v_in, 0, 1);
    if (kind == .eq) {
        if (param / 8 >= 8) return null;
        return switch (param % 8) {
            P.eq_on => if (v >= 0.5) 1 else 0,
            P.eq_freq => 10 * std.math.pow(f64, 3000, v),
            P.eq_gain => -30 + 60 * @as(f64, v),
            P.eq_q => 0.1 * std.math.pow(f64, 400, v),
            else => null,
        };
    }
    const fk = core.project.fxKind(kind) orelse return null;
    const ss = core.fx.specs(fk);
    if (param >= ss.len or !ss[param].automatable) return null;
    return core.fx.fromNorm(ss[param], v);
}

/// D100 export: what kind of event a Live envelope of that parameter holds.
pub const Event = enum { float, boolean };

/// D100 export: a 3DAW device parameter → the parameter of the Live device it is exported as
/// (EQ Eight, or the stand-in `als_write` writes: Compressor, Limiter, Saturator, Delay,
/// Reverb) and the value in that parameter's `.als` units. `band` is set for EQ Eight
/// (`Bands.<band>/ParameterA/<name>`). Null: Live's device has no such parameter.
pub const LiveParam = struct { name: []const u8, band: ?u32 = null, v: f64, ev: Event = .float };

pub fn liveParam(kind: core.project.DeviceKind, param: u32, real: f64) ?LiveParam {
    const F = core.project.fx;
    const P = core.project.params;
    const x = real;
    switch (kind) {
        .eq => {
            const band = param / 8;
            if (band >= 8) return null;
            return switch (param % 8) {
                P.eq_on => .{ .name = "IsOn", .band = band, .v = if (x >= 0.5) 1 else 0, .ev = .boolean },
                P.eq_freq => .{ .name = "Freq", .band = band, .v = std.math.clamp(x, 10, 22050) },
                P.eq_gain => .{ .name = "Gain", .band = band, .v = std.math.clamp(x, -15, 15) },
                P.eq_q => .{ .name = "Q", .band = band, .v = std.math.clamp(x, 0.1, 18) },
                else => null,
            };
        },
        .compressor => return switch (param) {
            F.comp.threshold => .{ .name = "Threshold", .v = std.math.clamp(std.math.pow(f64, 10, x / 20), 0.0003162277571, 1.99526238) },
            F.comp.ratio => .{ .name = "Ratio", .v = @max(x, 1) },
            F.comp.knee => .{ .name = "Knee", .v = std.math.clamp(x, 0, 18) },
            F.comp.attack => .{ .name = "Attack", .v = std.math.clamp(x, 0.01, 1000) },
            F.comp.release => .{ .name = "Release", .v = std.math.clamp(x, 1, 3000) },
            F.comp.makeup => .{ .name = "Gain", .v = std.math.clamp(x, -36, 36) },
            F.comp.mix => .{ .name = "DryWet", .v = std.math.clamp(x, 0, 1) },
            else => null,
        },
        .limiter => return switch (param) {
            F.lim.input => .{ .name = "Gain", .v = std.math.clamp(x, -24, 24) },
            F.lim.ceiling => .{ .name = "Ceiling", .v = std.math.clamp(x, -24, 0) },
            F.lim.release => .{ .name = "Release", .v = std.math.clamp(x, 0.01, 3000) },
            else => null,
        },
        .saturator => return switch (param) {
            F.sat.drive => .{ .name = "PreDrive", .v = std.math.clamp(x, -36, 36) },
            F.sat.output => .{ .name = "PostDrive", .v = std.math.clamp(x, -36, 0) },
            F.sat.mix => .{ .name = "DryWet", .v = std.math.clamp(x, 0, 1) },
            else => null,
        },
        .delay => return switch (param) {
            F.delay.time => .{ .name = "DelayLine_TimeL", .v = std.math.clamp(x / 1000, 0.001, 5) },
            F.delay.feedback => .{ .name = "Feedback", .v = std.math.clamp(x, 0, 0.95) },
            F.delay.pingpong => .{ .name = "DelayLine_PingPong", .v = if (x >= 0.5) 1 else 0, .ev = .boolean },
            F.delay.mix => .{ .name = "DryWet", .v = std.math.clamp(x, 0, 1) },
            else => null,
        },
        .reverb => return switch (param) {
            F.reverb.space => .{ .name = "DecayTime", .v = std.math.clamp(x * 1000, 200, 60000) },
            F.reverb.predelay => .{ .name = "PreDelay", .v = std.math.clamp(x, 0.5, 250) },
            F.reverb.width => .{ .name = "StereoSeparation", .v = std.math.clamp(x * 100, 0, 120) },
            F.reverb.mix => .{ .name = "MixDirect", .v = std.math.clamp(x, 0, 1) },
            else => null,
        },
        else => return null,
    }
}

/// D100: a sidechain source `AudioIn/Track.<id>/<tap>` → (Live track id, tap), or null for
/// anything else (no input, an external input, a return or the main track).
pub fn sidechainSource(target: []const u8) ?struct { i64, []const u8 } {
    const pre = "AudioIn/Track.";
    if (!std.mem.startsWith(u8, target, pre)) return null;
    const rest = target[pre.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const id = std.fmt.parseInt(i64, rest[0..slash], 10) catch return null;
    return .{ id, rest[slash + 1 ..] };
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

/// D100 round 6: Live 12's Auto Filter (Clean circuit) as 3DAW EQ bands, measured on Live 12.2.7
/// (docs/tests/render-parity/report.md §3h, R5lab A02–A13). Each 12 dB/oct stage is a 2-pole state
/// variable filter at f = 440·2^((Cutoff − 69)/12) Hz with Q = 0.5 at Resonance 0 (1.45 at 0.5:
/// Q = 0.5·e^(2.128·Res)); 24 dB/oct is two identical stages. Low/high pass and notch are the
/// standard sections (EQ high cut / low cut at 12 dB/oct, notch, with that Q); band pass peaks at Q
/// (−6.02 dB at Resonance 0), so its stages are EQ band passes (0 dB peak) plus 20·log10(Q) dB each
/// of output gain. Live's sections are prewarped bilinear (TPT) state-variable filters: at
/// Resonance 0 they match it within 0.3 dB (median 0.005 dB) wherever Live is above −60 dB, 30 Hz
/// to 16 kHz; at Resonance 0.5 the resonant peak is 1.3 dB off. Morph, the other circuits, Drive,
/// the LFO and the envelope follower are not modelled.
pub const AutoFilterFit = struct {
    bands: [2]core.project.EqBand = @splat(.{}),
    n: u8 = 0,
    out_gain_db: f32 = 0,
    /// The setting is one the fit does not follow (reported; the device still maps statically).
    loss: ?[]const u8 = null,
};

pub fn autoFilterFit(b: *const Builtin) ?AutoFilterFit {
    if (b.legacy_mode) return null;
    const ty: i64 = @intFromFloat(b.get("FilterType") orelse 0);
    if (ty < 0 or ty > 3) return null; // Morph: not measured
    const steep = (b.get("Slope") orelse 0) >= 0.5;
    const cut = b.get("Cutoff") orelse 69;
    const res = std.math.clamp(b.get("Resonance") orelse 0, 0, 1.25);
    const f: f32 = @floatCast(std.math.clamp(440 * std.math.pow(f64, 2, (cut - 69) / 12), 10, 22_000));
    const q: f32 = @floatCast(0.5 * @exp(2.128 * res));
    var o: AutoFilterFit = .{ .n = if (steep) 2 else 1 };
    const kind: core.project.EqBandKind = switch (ty) {
        0 => .high_cut,
        1 => .low_cut,
        2 => .band_pass,
        else => .notch,
    };
    for (o.bands[0..o.n]) |*bd| bd.* = .{ .on = true, .kind = kind, .freq_hz = f, .q = q, .slope_db = 12 };
    if (ty == 2) o.out_gain_db = @as(f32, @floatFromInt(o.n)) * 20 * std.math.log10(q);
    const circuit = if (ty <= 1) b.get("CircuitLpHp") orelse 0 else b.get("CircuitBpNoMo") orelse 0;
    if (circuit != 0) o.loss = "a non-Clean circuit (played as Clean)";
    if ((b.get("Drive") orelse 0) > 0) o.loss = "Drive";
    if (b.lfo_on and (b.get("LfoAmount") orelse 0) != 0) o.loss = "its LFO (the cutoff stays at its knob value)";
    if ((b.get("EnvelopeAmount") orelse 0) != 0) o.loss = "its envelope follower";
    return o;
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
// Live 12.2.7's measured response of each setting to our own sweep (§3e). Fit error is the RMS dB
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
    try testing.expectApproxEqAbs(@as(f32, -19.36), Find.f(ps, F.comp.threshold).?, 1e-3); // +0.64 dB, peak
    try testing.expectEqual(@as(f32, 0), Find.f(ps, F.comp.detector).?);
    try testing.expectEqual(@as(f32, 10), Find.f(ps, F.comp.ratio).?);
    try testing.expectEqual(@as(f32, 2.25), Find.f(ps, F.comp.attack).?); // 1 ms × 2.25
    try testing.expectApproxEqAbs(@as(f32, 177.4), Find.f(ps, F.comp.release).?, 0.1); // Auto: .4 s
    // the two measured release points
    try testing.expectApproxEqAbs(@as(f64, 225), glue.releaseMs(600), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 118), glue.releaseMs(200), 0.5);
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

test "D100: sidechain sources" {
    const a = sidechainSource("AudioIn/Track.22/PostFxOut").?;
    try testing.expectEqual(@as(i64, 22), a[0]);
    try testing.expectEqualStrings("PostFxOut", a[1]);
    try testing.expect(sidechainSource("AudioIn/External/S0") == null);
    try testing.expect(sidechainSource("AudioIn/None") == null);
}

test "D100 round 6: Auto Filter settings become Live's measured filter as EQ bands" {
    // P5's Auto Filter: band pass 24 dB/oct at Cutoff 75.35, Resonance 0, LFO on
    var a: Builtin = .{ .kind = kindOf("AutoFilter") };
    for ([_][]const []const u8{ &.{ "FilterType", "Manual" }, &.{ "Slope", "Manual" }, &.{ "Cutoff", "Manual" }, &.{ "Resonance", "Manual" }, &.{ "LfoAmount", "Manual" }, &.{ "Lfo", "IsOn", "Manual" } }, [_][]const u8{ "2", "true", "75.3475952", "0", "12.86", "true" }) |rel, v| field(&a, rel, v);
    const f = autoFilterFit(&a).?;
    try testing.expectEqual(@as(u8, 2), f.n);
    for (f.bands[0..2]) |b| {
        try testing.expectEqual(core.project.EqBandKind.band_pass, b.kind);
        try testing.expectApproxEqAbs(@as(f32, 634.4), b.freq_hz, 0.5);
        try testing.expectApproxEqAbs(@as(f32, 0.5), b.q, 1e-6);
    }
    // two band passes peaking at Q = 0.5: Live's −12.04 dB at the cutoff
    try testing.expectApproxEqAbs(@as(f32, -12.04), f.out_gain_db, 0.01);
    try testing.expect(f.loss != null); // the LFO is reported, not followed
    // low pass 12 dB/oct at Resonance 0.5: one high cut, Q 1.45
    var l: Builtin = .{ .kind = kindOf("AutoFilter") };
    for ([_][]const []const u8{ &.{ "FilterType", "Manual" }, &.{ "Slope", "Manual" }, &.{ "Resonance", "Manual" } }, [_][]const u8{ "0", "false", "0.5" }) |rel, v| field(&l, rel, v);
    const g = autoFilterFit(&l).?;
    try testing.expectEqual(@as(u8, 1), g.n);
    try testing.expectEqual(core.project.EqBandKind.high_cut, g.bands[0].kind);
    try testing.expectEqual(@as(u8, 12), g.bands[0].slope_db);
    try testing.expectApproxEqAbs(@as(f32, 1.449), g.bands[0].q, 0.005);
    try testing.expectEqual(@as(f32, 0), g.out_gain_db);
    try testing.expect(g.loss == null);
    // Morph and the legacy device stay placeholders
    var m: Builtin = .{ .kind = kindOf("AutoFilter") };
    field(&m, &.{ "FilterType", "Manual" }, "4");
    try testing.expect(autoFilterFit(&m) == null);
    var o: Builtin = .{ .kind = kindOf("AutoFilter") };
    field(&o, &.{"LegacyMode"}, "true");
    try testing.expect(autoFilterFit(&o) == null);
}
