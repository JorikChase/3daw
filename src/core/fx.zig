//! M5 built-in FX (D16, D19): the parameter tables of the native devices.
//!
//! One table per device kind. A device stores real values (`Device.fx[i]`, units as below); the
//! parameter's address is `ParamAddr{ .owner = device, .param = i }` (D51). Normalised ↔ real is
//! `toNorm` / `fromNorm`, shared by the engine (automation, modulation), the UI knobs and MCP.
const std = @import("std");

/// D100 live-devices: 64 (was 32) for the FM synth (Live Operator imports); the project file
/// stores each kind's own count, so older files load unchanged.
/// Per-device params. Saved as one key per index, so projects saved with fewer load unchanged (the
/// new params read as their 0 = inert). D194: 1024 (was 128) for the Synth Station; the other kinds
/// use, save and sync the first `common_params` at most.
pub const max_params = 1024;
pub const common_params = 128;
const station = @import("station.zig");

/// `step`: whole numbers without names.
pub const Scale = enum { lin, log, choice, toggle, step };

pub const Spec = struct {
    name: []const u8,
    unit: []const u8 = "",
    min: f32,
    max: f32,
    def: f32,
    scale: Scale = .lin,
    choices: []const []const u8 = &.{},
    /// Lookahead-type params change the device latency: edits recompile (PDC), so they are not
    /// automation / modulation targets.
    automatable: bool = true,
    /// Stored state rather than a control (e.g. Tune's learned voicing curve): saved, undone and
    /// synced like any param, but not shown in generic panels, MCP param docs or plugin exports.
    hidden: bool = false,
};

pub const Kind = enum {
    compressor,
    delay,
    saturator,
    limiter,
    multiband,
    tune,
    // ---- Reverb
    reverb,
    // ---- Wave 3 SOTA Native FX (R37 §3)
    utility,
    modfx,
    autofilter,
    deesser,
    gate_trans,
    lofi,
    // ---- Wave 3 Native MIDI FX (R37 §3 Priority 6)
    arpeggiator,
    chord,
    scale_lock,
    // ---- D79 analysis devices (audio passes through; meters only)
    scope,
    correlation,
    spectrum,
    loudness,
    width,
    // ---- Native instruments (docs/instruments.md): params here, zones/pads in the project
    sampler,
    drums,
    specimen,
    // ---- D100 live-devices: four-operator FM synth (Live Operator imports), dsp/fm.zig
    fm,
    // ---- D194 Synth Station (core/station.zig; the engine is in src/synth)
    station,
};

/// Native instruments: receive the track's notes (chain index 0, `Device.instrument`).
pub fn isInstrument(k: Kind) bool {
    return switch (k) {
        .sampler, .drums, .specimen, .fm, .station => true,
        else => false,
    };
}

// ---- compressor
pub const comp = struct {
    pub const threshold = 0;
    pub const ratio = 1;
    pub const knee = 2;
    pub const attack = 3;
    pub const release = 4;
    pub const detector = 5;
    pub const lookahead = 6;
    pub const makeup = 7;
    pub const mix = 8;
    pub const sc_hpf = 9;
    pub const auto_release = 10;
};
/// Ratio at the top of the range means ∞:1 (dsp.dyn.ratio_inf).
const comp_specs = [_]Spec{
    .{ .name = "Threshold", .unit = "dB", .min = -60, .max = 0, .def = -18 },
    .{ .name = "Ratio", .unit = ":1", .min = 0.25, .max = 100, .def = 4, .scale = .log },
    .{ .name = "Knee", .unit = "dB", .min = 0, .max = 24, .def = 6 },
    .{ .name = "Attack", .unit = "ms", .min = 0.01, .max = 500, .def = 10, .scale = .log },
    .{ .name = "Release", .unit = "ms", .min = 1, .max = 5000, .def = 120, .scale = .log },
    .{ .name = "Detector", .min = 0, .max = 1, .def = 0, .scale = .choice, .choices = &.{ "Peak", "RMS" } },
    .{ .name = "Lookahead", .unit = "ms", .min = 0, .max = 20, .def = 0, .automatable = false },
    .{ .name = "Makeup", .unit = "dB", .min = -24, .max = 24, .def = 0 },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
    .{ .name = "SC HPF", .unit = "Hz", .min = 20, .max = 500, .def = 20, .scale = .log },
    .{ .name = "Auto Release", .min = 0, .max = 1, .def = 0, .scale = .toggle },
};

// ---- delay (Echo v2, R37 §2.1: indices 0..7 backward-compatible, 8..20 appended)
pub const delay = struct {
    pub const sync = 0;
    pub const division = 1;
    pub const time = 2;
    pub const feedback = 3;
    pub const pingpong = 4;
    pub const hp = 5;
    pub const lp = 6;
    pub const mix = 7;
    pub const mode = 8;
    pub const r_division = 9;
    pub const r_time = 10;
    pub const offset = 11;
    pub const time_mode = 12;
    pub const drive = 13;
    pub const mod_rate = 14;
    pub const mod_depth = 15;
    pub const ducking = 16;
    pub const freeze = 17;
    pub const width = 18;
    pub const filter_q = 19;
    pub const mix_law = 20;
};
pub const delay_modes = [_][]const u8{ "Stereo", "Ping-Pong", "Dual L/R", "Mid/Side" };
pub const delay_time_modes = [_][]const u8{ "Fade", "Repitch", "Jump" };
pub const delay_mix_laws = [_][]const u8{ "Equal Power", "Linear" };
pub const divisions = [_][]const u8{ "1/32", "1/16T", "1/16", "1/16D", "1/8T", "1/8", "1/8D", "1/4T", "1/4", "1/4D", "1/2", "1 bar", "2 bars" };
/// Length of each division in quarter notes (bars use the project's beats per bar).
pub fn divisionQuarters(i: usize, beats_per_bar: u8) f64 {
    const q = [_]f64{ 0.125, 1.0 / 6.0, 0.25, 0.375, 1.0 / 3.0, 0.5, 0.75, 2.0 / 3.0, 1, 1.5, 2, 0, 0 };
    const bpb: f64 = @floatFromInt(@max(beats_per_bar, 1));
    return switch (@min(i, divisions.len - 1)) {
        11 => bpb,
        12 => 2 * bpb,
        else => |k| q[k],
    };
}
const delay_specs = [_]Spec{
    .{ .name = "Sync", .min = 0, .max = 1, .def = 1, .scale = .toggle },
    .{ .name = "Division", .min = 0, .max = divisions.len - 1, .def = 6, .scale = .choice, .choices = &divisions },
    .{ .name = "Time", .unit = "ms", .min = 1, .max = 5000, .def = 375, .scale = .log },
    .{ .name = "Feedback", .unit = "%", .min = 0, .max = 1.1, .def = 0.35 },
    .{ .name = "Ping-pong", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "High-pass", .unit = "Hz", .min = 20, .max = 2000, .def = 40, .scale = .log },
    .{ .name = "Low-pass", .unit = "Hz", .min = 500, .max = 20000, .def = 12000, .scale = .log },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 0.3 },
    .{ .name = "Mode", .min = 0, .max = delay_modes.len - 1, .def = 0, .scale = .choice, .choices = &delay_modes },
    .{ .name = "R Division", .min = 0, .max = divisions.len - 1, .def = 5, .scale = .choice, .choices = &divisions },
    .{ .name = "R Time", .unit = "ms", .min = 1, .max = 5000, .def = 250, .scale = .log },
    .{ .name = "Offset", .unit = "%", .min = -0.5, .max = 0.5, .def = 0 },
    .{ .name = "Time Mode", .min = 0, .max = delay_time_modes.len - 1, .def = 0, .scale = .choice, .choices = &delay_time_modes },
    .{ .name = "Drive", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Mod Rate", .unit = "Hz", .min = 0.05, .max = 8, .def = 0.6, .scale = .log },
    .{ .name = "Mod Depth", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Ducking", .unit = "dB", .min = 0, .max = 30, .def = 0 },
    .{ .name = "Freeze", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Width", .unit = "%", .min = 0, .max = 2, .def = 1 },
    .{ .name = "Filter Q", .min = 0.5, .max = 4.0, .def = 0.707, .scale = .log },
    .{ .name = "Mix Law", .min = 0, .max = delay_mix_laws.len - 1, .def = 0, .scale = .choice, .choices = &delay_mix_laws },
};

// ---- saturator
pub const sat = struct {
    pub const drive = 0;
    pub const curve = 1;
    pub const output = 2;
    pub const mix = 3;
    pub const bias = 4;
    pub const auto_gain = 5;
};
const sat_specs = [_]Spec{
    .{ .name = "Drive", .unit = "dB", .min = 0, .max = 36, .def = 6 },
    .{ .name = "Curve", .min = 0, .max = 3, .def = 0, .scale = .choice, .choices = &.{ "Soft", "Hard", "Tube", "Fold" } },
    .{ .name = "Output", .unit = "dB", .min = -24, .max = 12, .def = 0 },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
    .{ .name = "Bias", .unit = "%", .min = -0.5, .max = 0.5, .def = 0 },
    .{ .name = "Auto Gain", .min = 0, .max = 1, .def = 0, .scale = .toggle },
};

// ---- limiter
pub const lim = struct {
    pub const input = 0;
    pub const ceiling = 1;
    pub const release = 2;
    pub const lookahead = 3;
    pub const true_peak = 4;
};
const lim_specs = [_]Spec{
    .{ .name = "Input", .unit = "dB", .min = 0, .max = 24, .def = 0 },
    .{ .name = "Ceiling", .unit = "dB", .min = -24, .max = 0, .def = -1 },
    .{ .name = "Release", .unit = "ms", .min = 1, .max = 1000, .def = 80, .scale = .log },
    .{ .name = "Lookahead", .unit = "ms", .min = 0.5, .max = 10, .def = 1.5, .automatable = false },
    .{ .name = "True Peak", .min = 0, .max = 1, .def = 0, .scale = .choice, .choices = &.{ "On", "Off" } },
};

// ---- multiband compressor (3 bands)
pub const mb = struct {
    pub const xlo = 0;
    pub const xhi = 1;
    /// Band b's field f: 2 + 5·b + f.
    pub fn band(b: u32, f: u32) u32 {
        return 2 + 5 * b + f;
    }
    pub const threshold = 0;
    pub const ratio = 1;
    pub const attack = 2;
    pub const release = 3;
    pub const makeup = 4;
    pub const output = 17;
    pub const mix = 18;
};
const band_names = [3][]const u8{ "Low", "Mid", "High" };
const mb_specs = blk: {
    var s: [19]Spec = undefined;
    s[0] = .{ .name = "Low / Mid", .unit = "Hz", .min = 40, .max = 1000, .def = 120, .scale = .log };
    s[1] = .{ .name = "Mid / High", .unit = "Hz", .min = 1000, .max = 12000, .def = 2500, .scale = .log };
    for (0..3) |b| {
        const atk = [3]f32{ 20, 10, 5 };
        const rel = [3]f32{ 200, 120, 80 };
        s[2 + 5 * b + 0] = .{ .name = band_names[b] ++ " Threshold", .unit = "dB", .min = -60, .max = 0, .def = -18 };
        s[2 + 5 * b + 1] = .{ .name = band_names[b] ++ " Ratio", .unit = ":1", .min = 0.25, .max = 100, .def = 3, .scale = .log };
        s[2 + 5 * b + 2] = .{ .name = band_names[b] ++ " Attack", .unit = "ms", .min = 0.01, .max = 500, .def = atk[b], .scale = .log };
        s[2 + 5 * b + 3] = .{ .name = band_names[b] ++ " Release", .unit = "ms", .min = 1, .max = 5000, .def = rel[b], .scale = .log };
        s[2 + 5 * b + 4] = .{ .name = band_names[b] ++ " Makeup", .unit = "dB", .min = -24, .max = 24, .def = 0 };
    }
    s[17] = .{ .name = "Output", .unit = "dB", .min = -24, .max = 24, .def = 0 };
    s[18] = .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 };
    break :blk s;
};

// ---- M5 pitch: hard-tune pitch correction (dsp/tune.zig, docs/m5/pitch.md)
pub const tune = struct {
    pub const key = 0;
    pub const scale = 1;
    pub const speed = 2;
    pub const humanize = 3;
    pub const mix = 4;
    pub const formant = 5;
    // ---- Tune v2 (D82–D87, docs/tune.md)
    /// Auto / Live / Mix: changes the latency, so it is not automatable.
    pub const mode = 6;
    pub const formant_shift = 7;
    pub const vib_keep = 8;
    pub const vib_depth = 9;
    pub const vib_rate = 10;
    pub const sensitivity = 11;
    // ---- Tune v2 / R38 vocal-chain controls (slots 12..14)
    pub const flex_tune = 12;
    pub const breathiness = 13;
    pub const voice_range = 14;
    /// Hidden: 1 = the voicing curve below was learned for this singer (D87), 0 = default.
    pub const cal_learned = 15;
    /// Hidden: the 16 points of the voicing calibration curve (`dsp.calib`).
    pub const cal0 = 16;
};
pub const tune_mode_names = [_][]const u8{ "Auto", "Live", "Mix" };
pub const tune_voice_ranges = [_][]const u8{ "Auto", "Soprano", "Alto", "Tenor", "Baritone", "Bass" };

/// Factory presets of the Tune device: param overrides (key, scale, mode and the voicing curve
/// are left as they are). Applied by the editor's preset chips and MCP `tune_preset`.
pub const TunePreset = struct { name: []const u8, set: []const struct { u32, f32 } };
pub const tune_presets = [_]TunePreset{
    .{ .name = "Hard tune", .set = &.{ .{ tune.speed, 0 }, .{ tune.humanize, 0 }, .{ tune.vib_keep, 0 }, .{ tune.vib_depth, 0 }, .{ tune.formant, 1 }, .{ tune.formant_shift, 0 }, .{ tune.mix, 1 } } },
    .{ .name = "Natural", .set = &.{ .{ tune.speed, 60 }, .{ tune.humanize, 0.5 }, .{ tune.vib_keep, 0.8 }, .{ tune.vib_depth, 0 }, .{ tune.formant, 1 }, .{ tune.formant_shift, 0 }, .{ tune.mix, 1 } } },
    .{ .name = "Gentle", .set = &.{ .{ tune.speed, 140 }, .{ tune.humanize, 0.8 }, .{ tune.vib_keep, 1 }, .{ tune.vib_depth, 0 }, .{ tune.formant, 1 }, .{ tune.formant_shift, 0 }, .{ tune.mix, 0.8 } } },
    .{ .name = "Robot", .set = &.{ .{ tune.speed, 0 }, .{ tune.humanize, 0 }, .{ tune.vib_keep, 0 }, .{ tune.vib_depth, 0 }, .{ tune.formant, 1 }, .{ tune.formant_shift, -2 }, .{ tune.mix, 1 } } },
    .{ .name = "Vibrato voice", .set = &.{ .{ tune.speed, 20 }, .{ tune.humanize, 0.3 }, .{ tune.vib_keep, 0 }, .{ tune.vib_depth, 35 }, .{ tune.vib_rate, 5.8 }, .{ tune.formant, 1 }, .{ tune.formant_shift, 0 }, .{ tune.mix, 1 } } },
    .{ .name = "Chipmunk", .set = &.{ .{ tune.speed, 0 }, .{ tune.humanize, 0 }, .{ tune.vib_keep, 0.5 }, .{ tune.formant, 0 }, .{ tune.formant_shift, 3 }, .{ tune.mix, 1 } } },
};

pub fn tunePreset(name: []const u8) ?*const TunePreset {
    for (&tune_presets) |*pr| if (std.ascii.eqlIgnoreCase(pr.name, name)) return pr;
    return null;
}
/// `dsp.calib.default` (checked at compile time in dsp/tune.zig).
pub const tune_cal_default = [16]f32{ 0.01416, 0.01416, 0.01416, 0.01416, 0.01416, 0.13826, 0.96737, 0.96737, 0.96737, 0.96737, 1, 1, 1, 1, 1, 1 };
pub const key_names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
/// Same order as `dsp.tune.Scale` (checked in engine/fx.zig).
pub const scale_names = [_][]const u8{ "Chromatic", "Major", "Minor", "Harmonic minor", "Dorian", "Mixolydian", "Major pentatonic", "Minor pentatonic", "Blues" };
const tune_specs = [_]Spec{
    .{ .name = "Key", .min = 0, .max = 11, .def = 0, .scale = .choice, .choices = &key_names },
    .{ .name = "Scale", .min = 0, .max = scale_names.len - 1, .def = 0, .scale = .choice, .choices = &scale_names },
    // 0 = instant: the classic hard-tune sound
    .{ .name = "Retune speed", .unit = "ms", .min = 0, .max = 400, .def = 0 },
    .{ .name = "Humanize", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
    .{ .name = "Formant", .unit = "%", .min = 0, .max = 1, .def = 1 },
    // Auto = Live while the track is armed or monitored, Mix otherwise (D84)
    .{ .name = "Mode", .min = 0, .max = 2, .def = 0, .scale = .choice, .choices = &tune_mode_names, .automatable = false },
    .{ .name = "Formant shift", .unit = "st", .min = -12, .max = 12, .def = 0 },
    .{ .name = "Vibrato keep", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Vibrato depth", .unit = "c", .min = 0, .max = 100, .def = 0 },
    .{ .name = "Vibrato rate", .unit = "Hz", .min = 3, .max = 9, .def = 5.5 },
    // calibrated voicing probability below which a frame stays dry (D85)
    .{ .name = "Sensitivity", .unit = "%", .min = 0.05, .max = 0.95, .def = 0.5 },
    .{ .name = "Flex-Tune", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Breathiness", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Voice range", .min = 0, .max = tune_voice_ranges.len - 1, .def = 0, .scale = .choice, .choices = &tune_voice_ranges, .automatable = false },
    .{ .name = "Voicing curve learned", .min = 0, .max = 1, .def = 0, .scale = .toggle, .automatable = false, .hidden = true },
} ++ calSpecs();

fn calSpecs() [16]Spec {
    var o: [16]Spec = undefined;
    for (&o, 0..) |*sp, i| sp.* = .{ .name = std.fmt.comptimePrint("Voicing curve {d}", .{i + 1}), .min = 0, .max = 1, .def = tune_cal_default[i], .automatable = false, .hidden = true };
    return o;
}

/// Visible params of a kind (the generic panels and MCP docs skip hidden state params).
/// The params a generic device panel shows: the visible ones, except that the Specimen's D142
/// controls live in the Specimen Lab (they are still params: automation, MCP, plug-in builds).
pub fn panelCount(k: Kind) usize {
    return if (k == .specimen) specimen.n_classic else visibleCount(k);
}

pub fn visibleCount(k: Kind) usize {
    var n: usize = 0;
    for (specs(k)) |s| {
        if (!s.hidden) n += 1;
    }
    return n;
}

// ---- Reverb (D61: the flagship reverb, Pro-R 2 class; dsp/reverb.zig, docs/reverb.md)
pub const reverb = struct {
    pub const space = 0;
    pub const decay_rate = 1;
    pub const style = 2;
    pub const predelay = 3;
    pub const predelay_sync = 4;
    pub const predelay_offset = 5;
    pub const character = 6;
    pub const thickness = 7;
    pub const distance = 8;
    pub const brightness = 9;
    pub const width = 10;
    pub const ducking = 11;
    pub const gate = 12;
    pub const gate_hold = 13;
    pub const freeze = 14;
    pub const mix = 15;
    pub const wet_only = 16;
    pub const output = 17;
    // decay-rate EQ: low shelf, bell, high shelf; rates are ratios of the decay time
    pub const eq_low_hz = 18;
    pub const eq_low = 19;
    pub const eq_mid_hz = 20;
    pub const eq_mid = 21;
    pub const eq_mid_q = 22;
    pub const eq_high_hz = 23;
    pub const eq_high = 24;
    // post-EQ on the wet signal
    pub const post_lc = 25;
    pub const post_hc = 26;
    pub const post_low = 27;
    pub const post_high = 28;
};
pub const reverb_styles = [_][]const u8{ "Modern", "Vintage", "Plate", "Shimmer" };
pub const predelay_syncs = [_][]const u8{ "Off", "1/4", "1/8", "1/16", "1/32" };
pub fn predelaySyncQuarters(i: usize) f64 {
    return switch (i) {
        1 => 1,
        2 => 0.5,
        3 => 0.25,
        4 => 0.125,
        else => 0,
    };
}
const reverb_specs = [_]Spec{
    .{ .name = "Space", .unit = "s", .min = 0.2, .max = 10, .def = 1.8, .scale = .log },
    .{ .name = "Decay Rate", .unit = "%", .min = 0.25, .max = 4, .def = 1, .scale = .log },
    .{ .name = "Style", .min = 0, .max = reverb_styles.len - 1, .def = 0, .scale = .choice, .choices = &reverb_styles },
    .{ .name = "Predelay", .unit = "ms", .min = 0, .max = 500, .def = 0 },
    .{ .name = "Predelay Sync", .min = 0, .max = predelay_syncs.len - 1, .def = 0, .scale = .choice, .choices = &predelay_syncs },
    .{ .name = "Predelay Offset", .unit = "%", .min = 0.5, .max = 2, .def = 1, .scale = .log },
    .{ .name = "Character", .unit = "%", .min = 0, .max = 1, .def = 0.25 },
    .{ .name = "Thickness", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "Distance", .unit = "%", .min = 0, .max = 1, .def = 0.3 },
    .{ .name = "Brightness", .unit = "%", .min = -1, .max = 1, .def = 0 },
    .{ .name = "Stereo Width", .unit = "%", .min = 0, .max = 2, .def = 1 },
    .{ .name = "Ducking", .unit = "dB", .min = 0, .max = 30, .def = 0 },
    .{ .name = "Auto Gate", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Gate Hold", .unit = "ms", .min = 10, .max = 2000, .def = 250, .scale = .log },
    .{ .name = "Freeze", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 0.25 },
    .{ .name = "Wet Only", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Output", .unit = "dB", .min = -24, .max = 12, .def = 0 },
    .{ .name = "Decay Low Freq", .unit = "Hz", .min = 20, .max = 2000, .def = 200, .scale = .log },
    .{ .name = "Decay Low", .unit = "%", .min = 0.12, .max = 4, .def = 1, .scale = .log },
    .{ .name = "Decay Mid Freq", .unit = "Hz", .min = 100, .max = 10000, .def = 1000, .scale = .log },
    .{ .name = "Decay Mid", .unit = "%", .min = 0.12, .max = 4, .def = 1, .scale = .log },
    .{ .name = "Decay Mid Q", .min = 0.2, .max = 6, .def = 1, .scale = .log },
    .{ .name = "Decay High Freq", .unit = "Hz", .min = 1000, .max = 20000, .def = 6000, .scale = .log },
    .{ .name = "Decay High", .unit = "%", .min = 0.12, .max = 4, .def = 1, .scale = .log },
    .{ .name = "Post Low Cut", .unit = "Hz", .min = 20, .max = 2000, .def = 20, .scale = .log },
    .{ .name = "Post High Cut", .unit = "Hz", .min = 1000, .max = 20000, .def = 20000, .scale = .log },
    .{ .name = "Post Low", .unit = "dB", .min = -18, .max = 18, .def = 0 },
    .{ .name = "Post High", .unit = "dB", .min = -18, .max = 18, .def = 0 },
};

// ---- D79 analysis devices. Audio passes through unchanged; params only shape the display.
pub const scope = struct {
    pub const style = 0;
    pub const gain = 1;
    pub const auto_gain = 2;
    pub const persistence = 3;
};
pub const scope_styles = [_][]const u8{ "Lissajous", "Polar", "Phosphor" };
const scope_specs = [_]Spec{
    .{ .name = "Style", .min = 0, .max = scope_styles.len - 1, .def = 0, .scale = .choice, .choices = &scope_styles },
    .{ .name = "Gain", .unit = "dB", .min = -12, .max = 24, .def = 0 },
    .{ .name = "Auto Gain", .min = 0, .max = 1, .def = 1, .scale = .choice, .choices = &.{ "Off", "On" } },
    .{ .name = "Persistence", .unit = "ms", .min = 20, .max = 2000, .def = 250, .scale = .log },
};
pub const correlation = struct {
    pub const window = 0;
    pub const hold = 1;
};
const correlation_specs = [_]Spec{
    .{ .name = "Window", .unit = "ms", .min = 50, .max = 2000, .def = 300, .scale = .log },
    .{ .name = "History", .unit = "s", .min = 2, .max = 30, .def = 8 },
};
pub const spectrum = struct {
    pub const view = 0;
    pub const channel = 1;
    pub const slope = 2;
    pub const range = 3;
    pub const speed = 4;
};
pub const spectrum_views = [_][]const u8{ "Spectrum", "Spectrogram", "Both" };
pub const spectrum_channels = [_][]const u8{ "Mid", "Side", "Left", "Right" };
const spectrum_specs = [_]Spec{
    .{ .name = "View", .min = 0, .max = spectrum_views.len - 1, .def = 2, .scale = .choice, .choices = &spectrum_views },
    .{ .name = "Channel", .min = 0, .max = spectrum_channels.len - 1, .def = 0, .scale = .choice, .choices = &spectrum_channels },
    .{ .name = "Slope", .unit = "dB/oct", .min = 0, .max = 6, .def = 4.5 },
    .{ .name = "Range", .unit = "dB", .min = 30, .max = 120, .def = 90 },
    .{ .name = "Speed", .min = 0, .max = 2, .def = 1, .scale = .choice, .choices = &.{ "Slow", "Normal", "Fast" } },
};
pub const loud = struct {
    pub const target = 0;
    pub const scale = 1;
    pub const reset = 2;
};
const loudness_specs = [_]Spec{
    .{ .name = "Target", .unit = "LUFS", .min = -36, .max = 0, .def = -14 },
    .{ .name = "Scale", .min = 0, .max = 1, .def = 0, .scale = .choice, .choices = &.{ "EBU +9", "EBU +18" } },
    // any change clears integrated, LRA and peaks (set 1, then 0 to reset again)
    .{ .name = "Reset", .min = 0, .max = 1, .def = 0, .scale = .choice, .choices = &.{ "Off", "On" }, .automatable = false },
};
pub const width = struct {
    pub const window = 0;
    pub const bands = 1;
};
const width_specs = [_]Spec{
    .{ .name = "Window", .unit = "ms", .min = 50, .max = 2000, .def = 300, .scale = .log },
    .{ .name = "Bands", .min = 0, .max = 1, .def = 1, .scale = .choice, .choices = &.{ "Off", "On" } },
};

// ---- Native instruments (docs/instruments.md)

/// 5–7 (D100 round 6): Live Simpler's 24 dB/oct modes, two identical 12 dB state-variable stages.
pub const filter_types = [_][]const u8{ "Off", "LP 12", "LP 24 Ladder", "HP 12", "BP 12", "LP 24", "HP 24", "BP 24" };

pub const sampler = struct {
    pub const volume = 0;
    pub const pan = 1;
    pub const transpose = 2;
    pub const fine = 3;
    pub const amp_a = 4;
    pub const amp_d = 5;
    pub const amp_s = 6;
    pub const amp_r = 7;
    pub const vel_amp = 8;
    pub const filter = 9;
    pub const cutoff = 10;
    pub const reso = 11;
    pub const fenv = 12;
    pub const flt_a = 13;
    pub const flt_d = 14;
    pub const flt_s = 15;
    pub const flt_r = 16;
    pub const keytrack = 17;
    pub const vel_flt = 18;
    pub const penv = 19;
    pub const penv_decay = 20;
    pub const glide = 21;
    pub const mode = 22;
    pub const voices = 23;
    pub const rr = 24;
    pub const slide_flt = 25;
    pub const press_amp = 26;
    // ---- D100 live-devices: Live Simpler laws for imported Simplers (hidden state)
    /// 1 = the envelope, velocity and filter-modulation laws of Live's Simpler (set by `.als`
    /// import); 0 = 3DAW's own.
    pub const live = 27;
    /// Live envelope slopes (−1 … 1) for attack, decay and release.
    pub const a_slope = 28;
    pub const d_slope = 29;
    pub const r_slope = 30;
    /// Live Simpler's Time < Key (%): envelope times scale with the played key.
    pub const time_key = 31;
};
pub const voice_modes = [_][]const u8{ "Poly", "Mono", "Legato" };
const sampler_specs = [_]Spec{
    .{ .name = "Volume", .unit = "dB", .min = -48, .max = 12, .def = -6 },
    .{ .name = "Pan", .min = -1, .max = 1, .def = 0 },
    .{ .name = "Transpose", .unit = "st", .min = -48, .max = 48, .def = 0 },
    .{ .name = "Fine", .unit = "ct", .min = -100, .max = 100, .def = 0 },
    .{ .name = "Attack", .unit = "ms", .min = 0.1, .max = 10000, .def = 1, .scale = .log },
    .{ .name = "Decay", .unit = "ms", .min = 1, .max = 20000, .def = 600, .scale = .log },
    .{ .name = "Sustain", .unit = "%", .min = 0, .max = 1, .def = 1 },
    .{ .name = "Release", .unit = "ms", .min = 1, .max = 20000, .def = 120, .scale = .log },
    .{ .name = "Vel > Amp", .unit = "%", .min = 0, .max = 1, .def = 0.7 },
    .{ .name = "Filter", .min = 0, .max = filter_types.len - 1, .def = 0, .scale = .choice, .choices = &filter_types },
    .{ .name = "Cutoff", .unit = "Hz", .min = 20, .max = 20000, .def = 8000, .scale = .log },
    .{ .name = "Resonance", .unit = "%", .min = 0, .max = 1, .def = 0.15 },
    .{ .name = "Filter Env", .unit = "oct", .min = -8, .max = 8, .def = 0 },
    .{ .name = "F Attack", .unit = "ms", .min = 0.1, .max = 10000, .def = 1, .scale = .log },
    .{ .name = "F Decay", .unit = "ms", .min = 1, .max = 20000, .def = 400, .scale = .log },
    .{ .name = "F Sustain", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "F Release", .unit = "ms", .min = 1, .max = 20000, .def = 200, .scale = .log },
    .{ .name = "Key Track", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Vel > Filter", .unit = "oct", .min = 0, .max = 4, .def = 0 },
    .{ .name = "Pitch Env", .unit = "st", .min = -48, .max = 48, .def = 0 },
    .{ .name = "P Decay", .unit = "ms", .min = 1, .max = 5000, .def = 80, .scale = .log },
    .{ .name = "Glide", .unit = "ms", .min = 0, .max = 2000, .def = 0 },
    .{ .name = "Mode", .min = 0, .max = 2, .def = 0, .scale = .choice, .choices = &voice_modes },
    .{ .name = "Voices", .min = 1, .max = 32, .def = 16 },
    .{ .name = "Round Robin", .min = 0, .max = 2, .def = 1, .scale = .choice, .choices = &.{ "Off", "Cycle", "Random" } },
    .{ .name = "Slide > Filter", .unit = "oct", .min = 0, .max = 4, .def = 1 },
    .{ .name = "Press > Amp", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "Live laws", .min = 0, .max = 1, .def = 0, .scale = .toggle, .automatable = false, .hidden = true },
    .{ .name = "Attack slope", .min = -1, .max = 1, .def = 0, .automatable = false, .hidden = true },
    .{ .name = "Decay slope", .min = -1, .max = 1, .def = 1, .automatable = false, .hidden = true },
    .{ .name = "Release slope", .min = -1, .max = 1, .def = 1, .automatable = false, .hidden = true },
    .{ .name = "Time < Key", .unit = "%", .min = -100, .max = 100, .def = 0, .automatable = false, .hidden = true },
};

pub const drums = struct {
    pub const volume = 0;
    pub const transpose = 1;
    pub const vel_amp = 2;
};
const drums_specs = [_]Spec{
    .{ .name = "Volume", .unit = "dB", .min = -48, .max = 12, .def = -3 },
    .{ .name = "Transpose", .unit = "st", .min = -24, .max = 24, .def = 0 },
    .{ .name = "Vel > Amp", .unit = "%", .min = 0, .max = 1, .def = 0.8 },
};

/// A drum pad's own chain (sampler voice → filter → drive → crush → pan/gain, sends A/B).
pub const pad = struct {
    pub const gain = 0;
    pub const pan = 1;
    pub const tune = 2;
    pub const attack = 3;
    pub const decay = 4;
    pub const release = 5;
    pub const filter = 6;
    pub const cutoff = 7;
    pub const reso = 8;
    pub const drive = 9;
    pub const crush = 10;
    pub const send_a = 11;
    pub const send_b = 12;
    pub const start = 13;
    pub const reverse = 14;
    pub const vel_amp = 15;
    /// Sampler Rack additions: fine tune, sample end, trigger mode (one-shot / gate).
    pub const fine = 16;
    pub const end = 17;
    pub const mode = 18;
};
pub const max_pad_params = 19;
pub const pad_modes = [_][]const u8{ "One-shot", "Gate" };
pub const pad_filters = [_][]const u8{ "Off", "LP 12", "HP 12", "BP 12" };
pub const pad_specs = [_]Spec{
    .{ .name = "Gain", .unit = "dB", .min = -48, .max = 12, .def = 0 },
    .{ .name = "Pan", .min = -1, .max = 1, .def = 0 },
    .{ .name = "Tune", .unit = "st", .min = -24, .max = 24, .def = 0 },
    .{ .name = "Attack", .unit = "ms", .min = 0.1, .max = 2000, .def = 0.1, .scale = .log },
    .{ .name = "Decay", .unit = "ms", .min = 5, .max = 20000, .def = 20000, .scale = .log },
    .{ .name = "Release", .unit = "ms", .min = 1, .max = 5000, .def = 40, .scale = .log },
    .{ .name = "Filter", .min = 0, .max = 3, .def = 0, .scale = .choice, .choices = &pad_filters },
    .{ .name = "Cutoff", .unit = "Hz", .min = 20, .max = 20000, .def = 12000, .scale = .log },
    .{ .name = "Resonance", .unit = "%", .min = 0, .max = 1, .def = 0.1 },
    .{ .name = "Drive", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Crush", .unit = "bits", .min = 2, .max = 16, .def = 16 },
    .{ .name = "Send A", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Send B", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Start", .unit = "%", .min = 0, .max = 0.99, .def = 0 },
    .{ .name = "Reverse", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Vel > Amp", .unit = "%", .min = 0, .max = 1, .def = 0.8 },
    .{ .name = "Fine", .unit = "ct", .min = -100, .max = 100, .def = 0 },
    .{ .name = "End", .unit = "%", .min = 0.01, .max = 1, .def = 1 },
    .{ .name = "Mode", .min = 0, .max = 1, .def = 0, .scale = .choice, .choices = &pad_modes },
};
pub fn padDefaults() [max_pad_params]f32 {
    var v: [max_pad_params]f32 = @splat(0);
    for (pad_specs, 0..) |s, i| v[i] = s.def;
    return v;
}

/// The Alien Studio synth (D65/D78): a specimen is a seeded genome (harmonic frames, FM ratio and
/// index, noise colour, envelope and LFO character); Morph blends specimen A into B, Mutate bends
/// the genome, Grow lets each note's sound grow over its life. The orb controls drive these three.
pub const specimen = struct {
    pub const volume = 0;
    pub const morph = 1;
    pub const mutate = 2;
    pub const grow = 3;
    pub const seed_a = 4;
    pub const seed_b = 5;
    pub const wave = 6;
    pub const fm = 7;
    pub const noise = 8;
    pub const cutoff = 9;
    pub const reso = 10;
    pub const amp_a = 11;
    pub const amp_d = 12;
    pub const amp_s = 13;
    pub const amp_r = 14;
    pub const lfo_rate = 15;
    pub const lfo_depth = 16;
    pub const lfo_target = 17;
    pub const unison = 18;
    pub const detune = 19;
    pub const glide = 20;
    pub const voices = 21;
    pub const width = 22;
    pub const transpose = 23;
    /// The params before D142 (the Organism editor breeds only these; the Lab owns the rest).
    pub const n_classic = 24;
    // ---- D142 Specimen Lab. Every one is inert at 0, which is also what a project saved before
    // D142 holds for them, so old Specimens sound exactly as before.
    /// The guardrail: 0 keeps the FM ratio on the harmonic half-step lattice with no detune or
    /// swoop; up to 1 the ratio slides free, notes detune (±21 ct · a²) and swoop in (D125 seeds).
    pub const atonality = 24;
    /// Per-note branches: Off, Key (pitch class), Velocity, Key range, Layered.
    pub const branch_mode = 25;
    /// How far the 12 branches have grown from the seed (Grow All).
    pub const branch_grow = 26;
    /// 3-band DNA edits: offsets (−1..1) on the 12 normalised genes of `core.genome.dna`.
    pub const dna0 = 27;
    /// Gene locks: bit k pins DNA gene k against Mutate, branch growth and breeding.
    pub const locks = 39;
    /// Two star generators (range rings): `star0 + k * star_n + star_*`.
    pub const star0 = 40;
    pub const star_n = 9;
    pub const star_on = 0;
    pub const star_shape = 1;
    pub const star_target = 2;
    pub const star_rate = 3;
    pub const star_angle = 4;
    pub const star_dist = 5;
    pub const star_range = 6;
    pub const star_pulses = 7;
    pub const star_steps = 8;
    pub const n_stars = 2;
    pub fn star(k: usize, field: usize) usize {
        return star0 + k * star_n + field;
    }
    // ---- D164 phase 2: routes v2, 16 slots of (source, gene, depth) after the stars. A slot
    // with source Off or depth 0 does nothing; a Specimen saved before them has every slot off.
    pub const route0 = star0 + n_stars * star_n;
    pub const route_n = 3;
    pub const route_src = 0;
    pub const route_gene = 1;
    pub const route_depth = 2;
    pub const n_routes = 16;
    pub fn route(k: usize, field: usize) usize {
        return route0 + k * route_n + field;
    }
};
/// Route sources (D164): each a per-note or per-song value 0..1.
pub const route_sources = [_][]const u8{ "Off", "Star I", "Star II", "Velocity", "Key", "Pressure", "Mod wheel", "Note dice", "Branch growth" };
pub const route_genes = [_][]const u8{ "Attack", "Decay", "Growth Rate", "LFO Shape", "Drift", "Tone", "FM Ratio", "FM Index", "Noise", "Noise Colour", "Cutoff", "Resonance" };
fn routeSpecs() [specimen.n_routes * specimen.route_n]Spec {
    var o: [specimen.n_routes * specimen.route_n]Spec = undefined;
    for (0..specimen.n_routes) |k| {
        const n = std.fmt.comptimePrint("{d}", .{k + 1});
        o[k * 3 + 0] = .{ .name = "Route " ++ n ++ " Source", .min = 0, .max = route_sources.len - 1, .def = 0, .scale = .choice, .choices = &route_sources };
        o[k * 3 + 1] = .{ .name = "Route " ++ n ++ " Gene", .min = 0, .max = route_genes.len - 1, .def = 0, .scale = .choice, .choices = &route_genes };
        o[k * 3 + 2] = .{ .name = "Route " ++ n ++ " Depth", .unit = "%", .min = -1, .max = 1, .def = 0 };
    }
    return o;
}
pub const branch_modes = [_][]const u8{ "Off", "Key", "Velocity", "Key range", "Layered" };
pub const star_shapes = [_][]const u8{ "Sine", "Ticks", "Gate", "Ramp", "Chaos", "Euclid" };
pub const star_targets = [_][]const u8{ "Cutoff", "FM", "Growth" };
pub const off_on = [_][]const u8{ "Off", "On" };
fn dnaSpec(comptime name: []const u8) Spec {
    return .{ .name = "DNA " ++ name, .unit = "%", .min = -1, .max = 1, .def = 0 };
}
fn starSpecs(comptime n: []const u8, comptime angle: f32, comptime shape: f32) [specimen.star_n]Spec {
    return .{
        .{ .name = "Star " ++ n, .min = 0, .max = 1, .def = 0, .scale = .choice, .choices = &off_on },
        .{ .name = "Star " ++ n ++ " Signal", .min = 0, .max = star_shapes.len - 1, .def = shape, .scale = .choice, .choices = &star_shapes },
        .{ .name = "Star " ++ n ++ " Target", .min = 0, .max = star_targets.len - 1, .def = 0, .scale = .choice, .choices = &star_targets },
        .{ .name = "Star " ++ n ++ " Rate", .unit = "Hz", .min = 0.05, .max = 10, .def = 1, .scale = .log },
        .{ .name = "Star " ++ n ++ " Angle", .unit = "°", .min = 0, .max = 360, .def = angle },
        .{ .name = "Star " ++ n ++ " Distance", .min = 0, .max = 3.2, .def = 1.9 },
        .{ .name = "Star " ++ n ++ " Range", .min = 0.35, .max = 3.2, .def = 1.05 },
        .{ .name = "Star " ++ n ++ " Pulses", .min = 1, .max = 16, .def = 5 },
        .{ .name = "Star " ++ n ++ " Steps", .min = 2, .max = 16, .def = 8 },
    };
}
pub const lfo_targets = [_][]const u8{ "Wave", "FM", "Cutoff", "Pitch", "Morph" };
const specimen_specs = [_]Spec{
    .{ .name = "Volume", .unit = "dB", .min = -48, .max = 12, .def = -9 },
    .{ .name = "Morph", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Mutate", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Grow", .unit = "%", .min = 0, .max = 1, .def = 0.3 },
    .{ .name = "Seed A", .min = 0, .max = 9999, .def = 1, .automatable = false },
    .{ .name = "Seed B", .min = 0, .max = 9999, .def = 2, .automatable = false },
    .{ .name = "Wave", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "FM", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "Noise", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "Cutoff", .unit = "Hz", .min = 20, .max = 20000, .def = 6000, .scale = .log },
    .{ .name = "Resonance", .unit = "%", .min = 0, .max = 1, .def = 0.2 },
    .{ .name = "Attack", .unit = "ms", .min = 0.1, .max = 10000, .def = 5, .scale = .log },
    .{ .name = "Decay", .unit = "ms", .min = 1, .max = 20000, .def = 800, .scale = .log },
    .{ .name = "Sustain", .unit = "%", .min = 0, .max = 1, .def = 0.6 },
    .{ .name = "Release", .unit = "ms", .min = 1, .max = 20000, .def = 400, .scale = .log },
    .{ .name = "LFO Rate", .unit = "Hz", .min = 0.01, .max = 40, .def = 0.5, .scale = .log },
    .{ .name = "LFO Depth", .unit = "%", .min = 0, .max = 1, .def = 0.2 },
    .{ .name = "LFO Target", .min = 0, .max = 4, .def = 0, .scale = .choice, .choices = &lfo_targets },
    .{ .name = "Unison", .min = 1, .max = 7, .def = 1 },
    .{ .name = "Detune", .unit = "ct", .min = 0, .max = 100, .def = 12 },
    .{ .name = "Glide", .unit = "ms", .min = 0, .max = 2000, .def = 0 },
    .{ .name = "Voices", .min = 1, .max = 16, .def = 8 },
    .{ .name = "Width", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "Transpose", .unit = "st", .min = -48, .max = 48, .def = 0 },
    // D142 Specimen Lab (see `specimen`)
    .{ .name = "Atonality", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Branches", .min = 0, .max = branch_modes.len - 1, .def = 0, .scale = .choice, .choices = &branch_modes },
    .{ .name = "Grow All", .unit = "%", .min = 0, .max = 1, .def = 0.34 },
    dnaSpec("Attack"),
    dnaSpec("Decay"),
    dnaSpec("Growth Rate"),
    dnaSpec("LFO Shape"),
    dnaSpec("Drift"),
    dnaSpec("Tone"),
    dnaSpec("FM Ratio"),
    dnaSpec("FM Index"),
    dnaSpec("Noise"),
    dnaSpec("Noise Colour"),
    dnaSpec("Cutoff"),
    dnaSpec("Resonance"),
    .{ .name = "Gene Locks", .min = 0, .max = 4095, .def = 0, .automatable = false },
} ++ starSpecs("1", 150, 0) ++ starSpecs("2", 330, 5) ++ routeSpecs();

// ---- D100 live-devices: FM synth (dsp/fm.zig). Per operator (A–D) 12 params from `fm.op(i, …)`,
// then the globals. Ratios are frequency multiples, levels linear, times in ms.
pub const fm = struct {
    pub const per_op = 12;
    pub const on = 0;
    pub const ratio = 1;
    pub const fixed = 2;
    pub const fixed_hz = 3;
    pub const level = 4;
    pub const initial = 5;
    pub const peak = 6;
    pub const sustain = 7;
    pub const attack = 8;
    pub const decay = 9;
    pub const release = 10;
    pub const vel = 11;
    pub fn op(i: usize, f: usize) u32 {
        return @intCast(i * per_op + f);
    }
    pub const algorithm = 48;
    pub const volume = 49;
    pub const pan = 50;
    pub const tone = 51;
    pub const spread = 52;
    pub const transpose = 53;
    pub const time = 54;
    /// feedback of operators A–D (55 … 58)
    pub const feedback = 55;
    pub const voices = 59;
    /// Retrigger mode: a key played again takes over its own voice
    pub const retrigger = 60;
    /// which oscillators restart their phase on a note (bit 0 = A), hidden state
    pub const retrig_mask = 61;
};
const fm_specs = blk: {
    var o: [62]Spec = undefined;
    const names = [_][]const u8{ "A", "B", "C", "D" };
    for (0..4) |i| {
        const n = names[i];
        const b = i * fm.per_op;
        o[b + fm.on] = .{ .name = n ++ " On", .min = 0, .max = 1, .def = 1, .scale = .toggle };
        o[b + fm.ratio] = .{ .name = n ++ " Ratio", .min = 0.0625, .max = 64, .def = 1, .scale = .log };
        o[b + fm.fixed] = .{ .name = n ++ " Fixed", .min = 0, .max = 1, .def = 0, .scale = .toggle };
        o[b + fm.fixed_hz] = .{ .name = n ++ " Fixed Hz", .unit = "Hz", .min = 0.1, .max = 20000, .def = 100, .scale = .log };
        o[b + fm.level] = .{ .name = n ++ " Level", .min = 0, .max = 1, .def = if (i == 0) 1 else 0 };
        o[b + fm.initial] = .{ .name = n ++ " Initial", .min = 0, .max = 1, .def = 0 };
        o[b + fm.peak] = .{ .name = n ++ " Peak", .min = 0, .max = 1, .def = 1 };
        o[b + fm.sustain] = .{ .name = n ++ " Sustain", .min = 0, .max = 1, .def = 1 };
        o[b + fm.attack] = .{ .name = n ++ " Attack", .unit = "ms", .min = 0.1, .max = 20000, .def = 0.1, .scale = .log };
        o[b + fm.decay] = .{ .name = n ++ " Decay", .unit = "ms", .min = 1, .max = 60000, .def = 600, .scale = .log };
        o[b + fm.release] = .{ .name = n ++ " Release", .unit = "ms", .min = 1, .max = 60000, .def = 50, .scale = .log };
        o[b + fm.vel] = .{ .name = n ++ " Vel", .unit = "%", .min = 0, .max = 1, .def = 0 };
    }
    o[fm.algorithm] = .{ .name = "Algorithm", .min = 0, .max = 10, .def = 0, .scale = .choice, .choices = &.{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11" } };
    o[fm.volume] = .{ .name = "Volume", .unit = "dB", .min = -70, .max = 6, .def = -12 };
    o[fm.pan] = .{ .name = "Pan", .min = -1, .max = 1, .def = 0 };
    o[fm.tone] = .{ .name = "Tone", .unit = "%", .min = 0, .max = 1, .def = 0.7 };
    o[fm.spread] = .{ .name = "Spread", .unit = "%", .min = 0, .max = 1, .def = 0 };
    o[fm.transpose] = .{ .name = "Transpose", .unit = "st", .min = -48, .max = 48, .def = 0 };
    o[fm.time] = .{ .name = "Time", .min = 0.01, .max = 100, .def = 1, .scale = .log };
    for (0..4) |i| o[fm.feedback + i] = .{ .name = names[i] ++ " Feedback", .unit = "%", .min = 0, .max = 1, .def = 0 };
    o[fm.voices] = .{ .name = "Voices", .min = 1, .max = 16, .def = 16 };
    o[fm.retrigger] = .{ .name = "Retrigger", .min = 0, .max = 1, .def = 0, .scale = .toggle };
    o[fm.retrig_mask] = .{ .name = "Phase reset", .min = 0, .max = 15, .def = 15, .automatable = false, .hidden = true };
    break :blk o;
};

// ---- D100: Live MIDI effects kept from an imported set (`live` plug-in placeholders) that the
// engine also plays: their settings in `Device.fx` (`liveMidiSpecs`), applied to the track's
// notes before its instrument (`engine/midi.zig`). Values in the units Live's `.als` stores.
pub const live_pitch = struct {
    pub const pitch = 0;
    pub const lowest = 1;
    pub const range = 2;
    pub const played = 3;
};
/// `Played` (hidden): off when the device uses a setting 3DAW does not follow; then it passes
/// notes through like the other kept MIDI effects.
const live_pitch_specs = [_]Spec{
    .{ .name = "Pitch", .unit = "st", .min = -128, .max = 128, .def = 0 },
    .{ .name = "Lowest", .min = 0, .max = 127, .def = 0 },
    .{ .name = "Range", .min = 0, .max = 127, .def = 127 },
    .{ .name = "Played", .min = 0, .max = 1, .def = 1, .scale = .toggle, .hidden = true },
};

pub const live_note_length = struct {
    pub const time_ms = 0;
    pub const gate = 1;
    pub const played = 2;
};
const live_note_length_specs = [_]Spec{
    .{ .name = "Time Length", .unit = "ms", .min = 1, .max = 60000, .def = 100, .scale = .log },
    .{ .name = "Gate", .unit = "%", .min = 1, .max = 200, .def = 100 },
    .{ .name = "Played", .min = 0, .max = 1, .def = 1, .scale = .toggle, .hidden = true },
};

/// The settings table of a Live MIDI effect 3DAW plays (by its `.als` tag = the placeholder's
/// uid), or null.
pub fn liveMidiSpecs(uid: []const u8) ?[]const Spec {
    if (std.mem.eql(u8, uid, "MidiPitcher")) return &live_pitch_specs;
    if (std.mem.eql(u8, uid, "MidiNoteLength")) return &live_note_length_specs;
    return null;
}

// ---- Wave 3 SOTA Native FX parameter tables (R37 §3)
pub const util = struct {
    pub const gain_db = 0;
    pub const pan = 1;
    pub const width = 2;
    pub const mono = 3;
    pub const bass_mono = 4;
    pub const bass_freq = 5;
    pub const bass_audition = 6;
    pub const phase_l = 7;
    pub const phase_r = 8;
    pub const channel_mode = 9;
    pub const dc_filter = 10;
    pub const mute = 11;
};
const util_specs = [_]Spec{
    .{ .name = "Gain", .unit = "dB", .min = -96, .max = 35, .def = 0 },
    .{ .name = "Pan", .min = -1, .max = 1, .def = 0 },
    .{ .name = "Width", .unit = "%", .min = 0, .max = 4, .def = 1 },
    .{ .name = "Mono", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Bass Mono", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Bass Freq", .unit = "Hz", .min = 50, .max = 500, .def = 120, .scale = .log },
    .{ .name = "Bass Audition", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Phase L", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Phase R", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Channel", .min = 0, .max = 3, .def = 0, .scale = .choice, .choices = &.{ "Stereo", "Swap", "Left", "Right" } },
    .{ .name = "DC Filter", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Mute", .min = 0, .max = 1, .def = 0, .scale = .toggle },
};

pub const modfx = struct {
    pub const mode = 0;
    pub const rate_hz = 1;
    pub const sync = 2;
    pub const division = 3;
    pub const depth = 4;
    pub const feedback = 5;
    pub const delay_ms = 6;
    pub const stages = 7;
    pub const stereo_phase = 8;
    pub const warmth = 9;
    pub const hpf_hz = 10;
    pub const mix = 11;
};
const modfx_specs = [_]Spec{
    .{ .name = "Mode", .min = 0, .max = 2, .def = 0, .scale = .choice, .choices = &.{ "Chorus", "Flanger", "Phaser" } },
    .{ .name = "Rate", .unit = "Hz", .min = 0.05, .max = 10, .def = 0.5, .scale = .log },
    .{ .name = "Sync", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Division", .min = 0, .max = divisions.len - 1, .def = 8, .scale = .choice, .choices = &divisions },
    .{ .name = "Depth", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "Feedback", .unit = "%", .min = -0.95, .max = 0.95, .def = 0.2 },
    .{ .name = "Delay / Center", .unit = "ms", .min = 0.3, .max = 30, .def = 10, .scale = .log },
    .{ .name = "Voices / Stages", .min = 0, .max = 3, .def = 1, .scale = .choice, .choices = &.{ "2 / 4", "3 / 6", "4 / 8", "4 / 12" } },
    .{ .name = "Stereo Phase", .unit = "°", .min = 0, .max = 180, .def = 90 },
    .{ .name = "Warmth", .unit = "%", .min = 0, .max = 1, .def = 0.25 },
    .{ .name = "Wet HPF", .unit = "Hz", .min = 20, .max = 1000, .def = 20, .scale = .log },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
};

pub const autofilter = struct {
    pub const topology = 0;
    pub const ftype = 1;
    pub const cutoff_hz = 2;
    pub const resonance = 3;
    pub const drive_db = 4;
    pub const env_amt = 5;
    pub const env_atk_ms = 6;
    pub const env_rel_ms = 7;
    pub const lfo_shape = 8;
    pub const lfo_rate_hz = 9;
    pub const lfo_sync = 10;
    pub const lfo_div = 11;
    pub const lfo_amt = 12;
    pub const lfo_phase = 13;
    pub const mix = 14;
    pub const output_db = 15;
};
const autofilter_specs = [_]Spec{
    .{ .name = "Topology", .min = 0, .max = 2, .def = 0, .scale = .choice, .choices = &.{ "SVF 12", "SVF 24", "Ladder 24" } },
    .{ .name = "Type", .min = 0, .max = 4, .def = 0, .scale = .choice, .choices = &.{ "Low-pass", "High-pass", "Band-pass", "Notch", "Morph" } },
    .{ .name = "Cutoff", .unit = "Hz", .min = 20, .max = 20000, .def = 1200, .scale = .log },
    .{ .name = "Resonance", .unit = "%", .min = 0, .max = 1, .def = 0.25 },
    .{ .name = "Drive", .unit = "dB", .min = 0, .max = 24, .def = 0 },
    .{ .name = "Env Amount", .unit = "%", .min = -1, .max = 1, .def = 0 },
    .{ .name = "Env Attack", .unit = "ms", .min = 0.5, .max = 200, .def = 10, .scale = .log },
    .{ .name = "Env Release", .unit = "ms", .min = 5, .max = 1000, .def = 120, .scale = .log },
    .{ .name = "LFO Shape", .min = 0, .max = 4, .def = 0, .scale = .choice, .choices = &.{ "Sine", "Tri", "Saw", "Square", "S&H" } },
    .{ .name = "LFO Rate", .unit = "Hz", .min = 0.05, .max = 20, .def = 1, .scale = .log },
    .{ .name = "LFO Sync", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "LFO Div", .min = 0, .max = divisions.len - 1, .def = 8, .scale = .choice, .choices = &divisions },
    .{ .name = "LFO Amount", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "LFO Phase", .unit = "°", .min = 0, .max = 180, .def = 0 },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
    .{ .name = "Output", .unit = "dB", .min = -24, .max = 24, .def = 0 },
};

pub const deesser = struct {
    pub const mode = 0;
    pub const freq_hz = 1;
    pub const q = 2;
    pub const thresh_db = 3;
    pub const range_db = 4;
    pub const atk_ms = 5;
    pub const rel_ms = 6;
    pub const listen = 7;
};
const deesser_specs = [_]Spec{
    .{ .name = "Mode", .min = 0, .max = 1, .def = 0, .scale = .choice, .choices = &.{ "Split-Band", "Wideband" } },
    .{ .name = "Frequency", .unit = "Hz", .min = 2000, .max = 16000, .def = 6500, .scale = .log },
    .{ .name = "Q", .min = 0.5, .max = 4, .def = 1.4, .scale = .log },
    .{ .name = "Threshold", .unit = "dB", .min = -60, .max = 0, .def = -24 },
    .{ .name = "Range", .unit = "dB", .min = -24, .max = 0, .def = -10 },
    .{ .name = "Attack", .unit = "ms", .min = 0.1, .max = 10, .def = 1, .scale = .log },
    .{ .name = "Release", .unit = "ms", .min = 10, .max = 200, .def = 40, .scale = .log },
    .{ .name = "Listen", .min = 0, .max = 1, .def = 0, .scale = .toggle },
};

pub const gate_trans = struct {
    pub const mode = 0;
    pub const thresh_db = 1;
    pub const hysteresis_db = 2;
    pub const floor_db = 3;
    pub const atk_ms = 4;
    pub const hold_ms = 5;
    pub const rel_ms = 6;
    pub const sc_hpf_hz = 7;
    pub const trans_attack = 8;
    pub const trans_sustain = 9;
    pub const mix = 10;
};
const gate_trans_specs = [_]Spec{
    .{ .name = "Mode", .min = 0, .max = 2, .def = 2, .scale = .choice, .choices = &.{ "Gate", "Transient", "Both" } },
    .{ .name = "Threshold", .unit = "dB", .min = -80, .max = 0, .def = -40 },
    .{ .name = "Hysteresis", .unit = "dB", .min = 0, .max = 12, .def = 4 },
    .{ .name = "Floor", .unit = "dB", .min = -80, .max = 0, .def = -60 },
    .{ .name = "Attack", .unit = "ms", .min = 0.1, .max = 50, .def = 1, .scale = .log },
    .{ .name = "Hold", .unit = "ms", .min = 0, .max = 500, .def = 30 },
    .{ .name = "Release", .unit = "ms", .min = 5, .max = 1000, .def = 120, .scale = .log },
    .{ .name = "SC HPF", .unit = "Hz", .min = 20, .max = 500, .def = 20, .scale = .log },
    .{ .name = "Transient Atk", .unit = "%", .min = -1, .max = 1, .def = 0 },
    .{ .name = "Transient Sus", .unit = "%", .min = -1, .max = 1, .def = 0 },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
};

pub const lofi = struct {
    pub const bit_depth = 0;
    pub const downsample = 1;
    pub const jitter = 2;
    pub const dither = 3;
    pub const pre_filter = 4;
    pub const post_lp_hz = 5;
    pub const wow_flutter = 6;
    pub const noise = 7;
    pub const drive_db = 8;
    pub const mix = 9;
};
const lofi_specs = [_]Spec{
    .{ .name = "Bits", .unit = "bit", .min = 1, .max = 24, .def = 24 },
    .{ .name = "Downsample", .unit = "×", .min = 1, .max = 64, .def = 1, .scale = .log },
    .{ .name = "Jitter", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Dither", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Pre-Filter", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Post LP", .unit = "Hz", .min = 500, .max = 20000, .def = 20000, .scale = .log },
    .{ .name = "Wow / Flutter", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Vinyl Noise", .unit = "%", .min = 0, .max = 1, .def = 0 },
    .{ .name = "Drive", .unit = "dB", .min = 0, .max = 24, .def = 0 },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
};

pub const arp = struct {
    pub const style = 0;
    pub const rate_div = 1;
    pub const gate = 2;
    pub const octaves = 3;
    pub const swing = 4;
    pub const hold = 5;
    pub const vel_mode = 6;
};
const arp_specs = [_]Spec{
    .{ .name = "Style", .min = 0, .max = 5, .def = 0, .scale = .choice, .choices = &.{ "Up", "Down", "Up-Down", "Random", "Order", "Chord" } },
    .{ .name = "Rate", .min = 0, .max = 5, .def = 3, .scale = .choice, .choices = &.{ "1/4", "1/8", "1/8T", "1/16", "1/16T", "1/32" } },
    .{ .name = "Gate", .unit = "%", .min = 0.1, .max = 2.0, .def = 0.8 },
    .{ .name = "Octaves", .min = 1, .max = 4, .def = 1, .scale = .step },
    .{ .name = "Swing", .unit = "%", .min = -0.5, .max = 0.5, .def = 0 },
    .{ .name = "Hold", .min = 0, .max = 1, .def = 0, .scale = .toggle },
    .{ .name = "Velocity", .min = 0, .max = 2, .def = 0, .scale = .choice, .choices = &.{ "As Played", "Accent", "Ramp" } },
};

pub const chord_fx = struct {
    pub const shift1 = 0;
    pub const shift2 = 1;
    pub const shift3 = 2;
    pub const shift4 = 3;
    pub const shift5 = 4;
    pub const shift6 = 5;
    pub const vel1 = 6;
    pub const vel2 = 7;
    pub const vel3 = 8;
    pub const vel4 = 9;
    pub const vel5 = 10;
    pub const vel6 = 11;
    pub const strum_ms = 12;
};
const chord_specs = [_]Spec{
    .{ .name = "Shift 1", .unit = "st", .min = -24, .max = 24, .def = 4, .scale = .step },
    .{ .name = "Shift 2", .unit = "st", .min = -24, .max = 24, .def = 7, .scale = .step },
    .{ .name = "Shift 3", .unit = "st", .min = -24, .max = 24, .def = 0, .scale = .step },
    .{ .name = "Shift 4", .unit = "st", .min = -24, .max = 24, .def = 0, .scale = .step },
    .{ .name = "Shift 5", .unit = "st", .min = -24, .max = 24, .def = 0, .scale = .step },
    .{ .name = "Shift 6", .unit = "st", .min = -24, .max = 24, .def = 0, .scale = .step },
    .{ .name = "Vel 1", .unit = "%", .min = 0, .max = 1.5, .def = 1 },
    .{ .name = "Vel 2", .unit = "%", .min = 0, .max = 1.5, .def = 1 },
    .{ .name = "Vel 3", .unit = "%", .min = 0, .max = 1.5, .def = 1 },
    .{ .name = "Vel 4", .unit = "%", .min = 0, .max = 1.5, .def = 1 },
    .{ .name = "Vel 5", .unit = "%", .min = 0, .max = 1.5, .def = 1 },
    .{ .name = "Vel 6", .unit = "%", .min = 0, .max = 1.5, .def = 1 },
    .{ .name = "Strum", .unit = "ms", .min = 0, .max = 80, .def = 0 },
};

pub const scale_lock = struct {
    pub const root = 0;
    pub const scale = 1;
    pub const mode = 2;
    pub const transpose = 3;
};
const scale_lock_specs = [_]Spec{
    .{ .name = "Root", .min = 0, .max = 11, .def = 0, .scale = .choice, .choices = &key_names },
    .{ .name = "Scale", .min = 0, .max = scale_names.len - 1, .def = 1, .scale = .choice, .choices = &scale_names },
    .{ .name = "Mode", .min = 0, .max = 3, .def = 0, .scale = .choice, .choices = &.{ "Nearest", "Fold Up", "Fold Down", "Filter" } },
    .{ .name = "Transpose", .unit = "st", .min = -24, .max = 24, .def = 0, .scale = .step },
};

pub fn specs(k: Kind) []const Spec {
    return switch (k) {
        .compressor => &comp_specs,
        .delay => &delay_specs,
        .saturator => &sat_specs,
        .limiter => &lim_specs,
        .multiband => &mb_specs,
        .tune => &tune_specs,
        .reverb => &reverb_specs,
        .utility => &util_specs,
        .modfx => &modfx_specs,
        .autofilter => &autofilter_specs,
        .deesser => &deesser_specs,
        .gate_trans => &gate_trans_specs,
        .lofi => &lofi_specs,
        .arpeggiator => &arp_specs,
        .chord => &chord_specs,
        .scale_lock => &scale_lock_specs,
        .scope => &scope_specs,
        .correlation => &correlation_specs,
        .spectrum => &spectrum_specs,
        .loudness => &loudness_specs,
        .width => &width_specs,
        .sampler => &sampler_specs,
        .drums => &drums_specs,
        .specimen => &specimen_specs,
        .fm => &fm_specs,
        .station => &station.specs,
    };
}

/// D79: the analysis devices (pass-through meters).
pub fn isAnalysis(k: Kind) bool {
    return switch (k) {
        .scope, .correlation, .spectrum, .loudness, .width => true,
        else => false,
    };
}

pub fn defaults(k: Kind) [max_params]f32 {
    var v: [max_params]f32 = @splat(0);
    for (specs(k), 0..) |s, i| v[i] = s.def;
    return v;
}

/// Clamp (and round choices / toggles) a real value into the spec's range.
pub fn clampReal(s: Spec, x: f32) f32 {
    const c = std.math.clamp(x, s.min, s.max);
    return switch (s.scale) {
        .choice, .step => @round(c),
        .toggle => if (c >= 0.5) 1 else 0,
        else => c,
    };
}

pub fn toNorm(s: Spec, x: f32) f32 {
    const c = clampReal(s, x);
    if (s.max <= s.min) return 0;
    return switch (s.scale) {
        .log => @log(c / s.min) / @log(s.max / s.min),
        else => (c - s.min) / (s.max - s.min),
    };
}

pub fn fromNorm(s: Spec, v_in: f32) f32 {
    const v = std.math.clamp(v_in, 0, 1);
    const x = switch (s.scale) {
        .log => s.min * std.math.pow(f32, s.max / s.min, v),
        else => s.min + (s.max - s.min) * v,
    };
    return clampReal(s, x);
}

/// Display text for a real value ("−18.0 dB", "4.0:1", "∞:1", "1/8D", "On").
pub fn format(k: Kind, i: usize, x: f32, buf: []u8) []const u8 {
    const ss = specs(k);
    if (i >= ss.len) return "";
    return formatSpec(ss[i], x, buf);
}

/// Display text for a real value of spec `s` (shared with the D62 shaper module params).
pub fn formatSpec(s: Spec, x: f32, buf: []u8) []const u8 {
    return switch (s.scale) {
        .choice => s.choices[@intFromFloat(@min(@round(clampReal(s, x)), @as(f32, @floatFromInt(s.choices.len - 1))))],
        .toggle => if (x >= 0.5) "On" else "Off",
        .step => std.fmt.bufPrint(buf, "{d:.0}", .{x}) catch "",
        else => blk: {
            if (std.mem.eql(u8, s.unit, ":1")) break :blk if (x >= 100) "∞:1" else std.fmt.bufPrint(buf, "{d:.1}:1", .{x}) catch "";
            if (std.mem.eql(u8, s.unit, "vol")) break :blk if (x <= 0.001) "−∞ dB" else std.fmt.bufPrint(buf, "{d:.1} dB", .{60 * std.math.log10(x)}) catch "";
            if (std.mem.eql(u8, s.unit, "%")) break :blk std.fmt.bufPrint(buf, "{d:.0} %", .{x * 100}) catch "";
            if (std.mem.eql(u8, s.unit, "Hz") and x >= 1000) break :blk std.fmt.bufPrint(buf, "{d:.2} kHz", .{x / 1000}) catch "";
            if (std.mem.eql(u8, s.unit, "s")) break :blk if (x < 1) std.fmt.bufPrint(buf, "{d:.0} ms", .{x * 1000}) catch "" else std.fmt.bufPrint(buf, "{d:.2} s", .{x}) catch "";
            if (std.mem.eql(u8, s.unit, "ms") and x < 1) break :blk std.fmt.bufPrint(buf, "{d:.2} ms", .{x}) catch "";
            break :blk std.fmt.bufPrint(buf, "{d:.1} {s}", .{ x, s.unit }) catch "";
        },
    };
}

/// Every kind's param list for MCP (`set_fx_param.param` docs).
pub const mcp_doc: []const u8 = blk: {
    @setEvalBranchQuota(400_000);
    var s: []const u8 = "Param index (ParamAddr.param; automation/modulation address the same index). ";
    for (std.meta.fields(Kind)) |f| {
        s = s ++ f.name ++ ": ";
        if (std.mem.eql(u8, f.name, "station")) { // 965 params: listed by its own tool
            s = s ++ "see the station_params tool; ";
            continue;
        }
        for (specs(@enumFromInt(f.value)), 0..) |sp, i| {
            if (sp.hidden) continue;
            s = s ++ std.fmt.comptimePrint("{d} {s}", .{ i, sp.name });
            if (sp.scale == .choice) {
                s = s ++ " [";
                for (sp.choices, 0..) |c, ci| s = s ++ (if (ci > 0) "|" else "") ++ c;
                s = s ++ "]";
            } else if (sp.scale == .toggle) {
                s = s ++ " (0/1)";
            } else s = s ++ std.fmt.comptimePrint(" {d}..{d}{s}{s}", .{ sp.min, sp.max, if (sp.unit.len > 0) " " else "", sp.unit });
            s = s ++ "; ";
        }
    }
    break :blk s;
};

const testing = std.testing;

test "fx specs: defaults in range, norm round-trips, names unique per kind" {
    inline for (std.meta.fields(Kind)) |f| {
        const k: Kind = @enumFromInt(f.value);
        const ss = specs(k);
        try testing.expect(ss.len <= max_params);
        for (ss, 0..) |s, i| {
            try testing.expect(s.def >= s.min and s.def <= s.max);
            try testing.expect(s.scale != .log or s.min > 0);
            try testing.expectApproxEqRel(clampReal(s, s.def), fromNorm(s, toNorm(s, s.def)), 1e-4);
            if (k != .station) for (ss[i + 1 ..]) |o| try testing.expect(!std.mem.eql(u8, s.name, o.name));
            // hidden state params trail the visible ones (panels slice [0..visibleCount])
            if (i >= visibleCount(k)) try testing.expect(s.hidden) else try testing.expect(!s.hidden);
        }
    }
    try testing.expectEqual(@as(f32, 2), fromNorm(specs(.saturator)[sat.curve], 0.62));
    // Tune presets stay inside the params' ranges
    for (tune_presets) |pr| for (pr.set) |kv| {
        const s = specs(.tune)[kv[0]];
        try testing.expect(!s.hidden and kv[1] >= s.min and kv[1] <= s.max);
    };
    try testing.expect(tunePreset("natural") != null);
    try testing.expectEqual(@as(f64, 1.5), divisionQuarters(9, 4));
    try testing.expectEqual(@as(f64, 3), divisionQuarters(11, 3));
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("∞:1", format(.compressor, comp.ratio, 100, &b));
    try testing.expectEqualStrings("1/8D", format(.delay, delay.division, 6, &b));
}
