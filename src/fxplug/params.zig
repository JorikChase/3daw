//! D71: the parameter table of a 3DAW device as a plugin (CLAP, and through clap-wrapper VST3/AU).
//!
//! Rules, so a preset and an automation lane mean the same thing in 3DAW and in Live/Logic/FL:
//!  * param id = 3DAW `ParamAddr.param` wherever 3DAW has one (FX: the `core.fx` index; EQ band
//!    fields on/freq/gain/q: band·8 + field; shaper: 0 depth, 1 phase, 2+i module param).
//!    Fields 3DAW keeps only in state get ids from plugin-only ranges (EQ extras 1000+, EQ device
//!    settings 2000+, the plugin's bypass 9000, the compressor's sidechain switch 9001).
//!  * a continuous param's CLAP value IS 3DAW's normalised value (0..1, `core.fx.toNorm` or the
//!    EQ curves in `engine/automation.zig`). VST3 and AU normalise CLAP ranges linearly, so the
//!    host's automation value equals 3DAW's automation point value.
//!  * a stepped param (choice / toggle) uses its integer values; VST3's normalised value is then
//!    i/(n-1), which is also 3DAW's `toNorm` for a choice.
//! The table is comptime per kind; values live in a `core.Device` (real units, like a project).
const std = @import("std");
const core = @import("core");

const P = core.project;
const F = core.fx;

pub const Kind = enum {
    eq,
    shaper,
    compressor,
    delay,
    saturator,
    limiter,
    multiband,
    tune,
    reverb,
    scope,
    correlation,
    spectrum,
    loudness,
    width,
    // ---- native instruments (docs/instruments.md): note input, no audio input
    sampler,
    drums,
    specimen,

    pub fn device(k: Kind) P.DeviceKind {
        return std.meta.stringToEnum(P.DeviceKind, @tagName(k)).?;
    }
    pub fn fx(k: Kind) ?F.Kind {
        return P.fxKind(k.device());
    }
    pub fn isInstrument(k: Kind) bool {
        return k == .sampler or k == .drums or k == .specimen;
    }
    pub fn hasSamples(k: Kind) bool {
        return k == .sampler or k == .drums;
    }
};

/// Drum rack: the first `pad_slots` pads (by pad index) get host params; more pads still play
/// and keep their params in state.
pub const pad_slots = 16;
/// Drum rack multi-out: stereo outputs after the main one ("Pad Out 1".."Pad Out 16").
pub const pad_outs = 16;

// CLAP param flags
pub const STEPPED: u32 = 1 << 0;
pub const HIDDEN: u32 = 1 << 2;
pub const READONLY: u32 = 1 << 3;
pub const BYPASS: u32 = 1 << 4;
pub const AUTOMATABLE: u32 = 1 << 5;
pub const MODULATABLE: u32 = 1 << 10;
pub const ENUM: u32 = 1 << 16;

pub const id_bypass: u32 = 9000;
pub const id_sidechain: u32 = 9001;
/// Sampler / drum rack: read-only, the number of samples that could not be found (text lists them).
pub const id_missing: u32 = 9002;
/// Drum rack pad slot s, pad param i: 3000 + 32·s + i (3DAW addresses these by pad id).
pub const pad_base: u32 = 3000;
/// Drum rack pad slot s output: 4000 + s (0 = main, n = Pad Out n). Plugin-only.
pub const pad_out_base: u32 = 4000;
pub const eq_extra_base: u32 = 1000;
pub const eq_cfg_base: u32 = 2000;

pub const EqField = enum(u8) {
    // 3DAW automation fields (id = band·8 + field)
    on = 0,
    freq = 1,
    gain = 2,
    q = 3,
    // state-only in 3DAW (id = 1000 + band·16 + (field − 4))
    kind = 4,
    slope,
    place,
    bypass,
    dyn,
    dyn_thresh,
    dyn_range,
    dyn_attack,
    dyn_release,
    dyn_ext,
};
pub const CfgField = enum(u8) { phase, lin_quality, auto_gain, out_gain, out_pan, gain_scale };

pub const Tag = union(enum) {
    fx: u8,
    eq: struct { band: u8, f: EqField },
    cfg: CfgField,
    /// Shaper first module: 0 depth, 1 phase, 2.. module params.
    shape: u8,
    bypass,
    sidechain,
    /// Drum rack pad slot param (plugin-owned data, see fxplug/instplug.zig).
    pad: struct { slot: u8, param: u8 },
    pad_out: u8,
    missing,
};

/// How a value maps between CLAP and real units.
pub const Map = union(enum) {
    /// CLAP 0..1 = `F.toNorm(spec, real)`.
    spec: F.Spec,
    /// CLAP 0..1 = min·(max/min)^v (log) or min + (max−min)·v (lin) — the EQ automation curves.
    curve: struct { min: f32, max: f32, log: bool },
    /// Integers min..max (choice / toggle), real = clap value (or a table lookup in `fromClap`).
    steps: struct { n: u32, names: []const []const u8 = &.{} },
};

pub const Def = struct {
    id: u32,
    name: []const u8,
    module: []const u8 = "",
    unit: []const u8 = "",
    tag: Tag,
    map: Map,
    automatable: bool = true,
    /// Changing it changes latency or needs a re-design (CLAP: request a restart).
    restart: bool = false,

    pub fn flags(d: Def) u32 {
        var f: u32 = 0;
        switch (d.map) {
            .steps => |s| f |= STEPPED | (if (s.names.len > 0) ENUM else 0),
            else => {},
        }
        if (d.automatable) f |= AUTOMATABLE | MODULATABLE;
        if (d.tag == .bypass) f |= BYPASS;
        if (d.tag == .missing) f = STEPPED | READONLY;
        return f;
    }
    pub fn min(_: Def) f64 {
        return 0;
    }
    pub fn max(d: Def) f64 {
        return switch (d.map) {
            .steps => |s| @floatFromInt(s.n - 1),
            else => 1,
        };
    }
};

const eq_kinds = [_][]const u8{ "Bell", "Low Shelf", "High Shelf", "Low Cut", "High Cut", "Notch", "Band Pass", "Tilt Shelf", "Flat Tilt" };
const eq_places = [_][]const u8{ "Stereo", "Left", "Right", "Mid", "Side" };
const eq_slopes = [_][]const u8{ "6 dB/oct", "12 dB/oct", "18 dB/oct", "24 dB/oct", "30 dB/oct", "36 dB/oct", "42 dB/oct", "48 dB/oct", "54 dB/oct", "60 dB/oct", "66 dB/oct", "72 dB/oct", "78 dB/oct", "84 dB/oct", "90 dB/oct", "96 dB/oct" };
const off_on = [_][]const u8{ "Off", "On" };
const phases = [_][]const u8{ "Zero Latency", "Natural Phase", "Linear Phase" };
const qualities = [_][]const u8{ "Low", "Medium", "High" };

fn bandName(comptime b: usize) []const u8 {
    return std.fmt.comptimePrint("Band {d}", .{b + 1});
}

fn eqDefs() []const Def {
    comptime {
        @setEvalBranchQuota(100_000);
        var d: []const Def = &.{};
        for (0..P.eq_bands) |b| {
            const m = bandName(b);
            const base: u32 = P.params.eq(b, 0);
            const xb: u32 = eq_extra_base + 16 * b;
            const band: u8 = b;
            d = d ++ [_]Def{
                .{ .id = base + 0, .name = m ++ " On", .module = m, .tag = .{ .eq = .{ .band = band, .f = .on } }, .map = .{ .steps = .{ .n = 2, .names = &off_on } } },
                .{ .id = base + 1, .name = m ++ " Freq", .module = m, .unit = "Hz", .tag = .{ .eq = .{ .band = band, .f = .freq } }, .map = .{ .curve = .{ .min = 10, .max = 30_000, .log = true } } },
                .{ .id = base + 2, .name = m ++ " Gain", .module = m, .unit = "dB", .tag = .{ .eq = .{ .band = band, .f = .gain } }, .map = .{ .curve = .{ .min = -30, .max = 30, .log = false } } },
                .{ .id = base + 3, .name = m ++ " Q", .module = m, .tag = .{ .eq = .{ .band = band, .f = .q } }, .map = .{ .curve = .{ .min = 0.1, .max = 40, .log = true } } },
                .{ .id = xb + 0, .name = m ++ " Shape", .module = m, .tag = .{ .eq = .{ .band = band, .f = .kind } }, .map = .{ .steps = .{ .n = eq_kinds.len, .names = &eq_kinds } }, .automatable = false },
                .{ .id = xb + 1, .name = m ++ " Slope", .module = m, .tag = .{ .eq = .{ .band = band, .f = .slope } }, .map = .{ .steps = .{ .n = eq_slopes.len, .names = &eq_slopes } }, .automatable = false },
                .{ .id = xb + 2, .name = m ++ " Placement", .module = m, .tag = .{ .eq = .{ .band = band, .f = .place } }, .map = .{ .steps = .{ .n = eq_places.len, .names = &eq_places } }, .automatable = false },
                .{ .id = xb + 3, .name = m ++ " Bypass", .module = m, .tag = .{ .eq = .{ .band = band, .f = .bypass } }, .map = .{ .steps = .{ .n = 2, .names = &off_on } }, .automatable = false },
                .{ .id = xb + 4, .name = m ++ " Dynamic", .module = m, .tag = .{ .eq = .{ .band = band, .f = .dyn } }, .map = .{ .steps = .{ .n = 2, .names = &off_on } }, .automatable = false },
                .{ .id = xb + 5, .name = m ++ " Threshold", .module = m, .unit = "dB", .tag = .{ .eq = .{ .band = band, .f = .dyn_thresh } }, .map = .{ .curve = .{ .min = -80, .max = 0, .log = false } } },
                .{ .id = xb + 6, .name = m ++ " Range", .module = m, .unit = "dB", .tag = .{ .eq = .{ .band = band, .f = .dyn_range } }, .map = .{ .curve = .{ .min = -30, .max = 30, .log = false } } },
                .{ .id = xb + 7, .name = m ++ " Attack", .module = m, .unit = "ms", .tag = .{ .eq = .{ .band = band, .f = .dyn_attack } }, .map = .{ .curve = .{ .min = 0.1, .max = 500, .log = true } } },
                .{ .id = xb + 8, .name = m ++ " Release", .module = m, .unit = "ms", .tag = .{ .eq = .{ .band = band, .f = .dyn_release } }, .map = .{ .curve = .{ .min = 1, .max = 5000, .log = true } } },
                .{ .id = xb + 9, .name = m ++ " External Key", .module = m, .tag = .{ .eq = .{ .band = band, .f = .dyn_ext } }, .map = .{ .steps = .{ .n = 2, .names = &off_on } }, .automatable = false },
            };
        }
        d = d ++ [_]Def{
            .{ .id = eq_cfg_base + 0, .name = "Phase Mode", .module = "Output", .tag = .{ .cfg = .phase }, .map = .{ .steps = .{ .n = 3, .names = &phases } }, .automatable = false, .restart = true },
            .{ .id = eq_cfg_base + 1, .name = "Linear Quality", .module = "Output", .tag = .{ .cfg = .lin_quality }, .map = .{ .steps = .{ .n = 3, .names = &qualities } }, .automatable = false, .restart = true },
            .{ .id = eq_cfg_base + 2, .name = "Auto Gain", .module = "Output", .tag = .{ .cfg = .auto_gain }, .map = .{ .steps = .{ .n = 2, .names = &off_on } }, .automatable = false },
            .{ .id = eq_cfg_base + 3, .name = "Output Gain", .module = "Output", .unit = "dB", .tag = .{ .cfg = .out_gain }, .map = .{ .curve = .{ .min = -36, .max = 36, .log = false } } },
            .{ .id = eq_cfg_base + 4, .name = "Output Pan", .module = "Output", .tag = .{ .cfg = .out_pan }, .map = .{ .curve = .{ .min = -1, .max = 1, .log = false } } },
            .{ .id = eq_cfg_base + 5, .name = "Gain Scale", .module = "Output", .unit = "%", .tag = .{ .cfg = .gain_scale }, .map = .{ .curve = .{ .min = 0, .max = 2, .log = false } } },
        };
        return d;
    }
}

fn fxDefs(comptime k: F.Kind) []const Def {
    comptime {
        @setEvalBranchQuota(100_000);
        var d: []const Def = &.{};
        for (F.specs(k), 0..) |s, i| {
            const map: Map = switch (s.scale) {
                .choice => .{ .steps = .{ .n = @intFromFloat(s.max - s.min + 1), .names = s.choices } },
                .toggle => .{ .steps = .{ .n = 2, .names = &off_on } },
                else => .{ .spec = s },
            };
            // a non-zero-based choice would break i/(n-1) = toNorm; none exists today
            if (s.scale == .choice and s.min != 0) @compileError("choice params must start at 0");
            const lat = std.mem.eql(u8, s.name, "Lookahead") or (k == .tune and std.mem.eql(u8, s.name, "Mode"));
            d = d ++ [_]Def{.{ .id = i, .name = s.name, .unit = s.unit, .tag = .{ .fx = i }, .map = map, .automatable = s.automatable, .restart = lat }};
        }
        if (k == .compressor) d = d ++ [_]Def{.{ .id = id_sidechain, .name = "Sidechain", .tag = .sidechain, .map = .{ .steps = .{ .n = 2, .names = &off_on } }, .automatable = false }};
        return d;
    }
}

fn shaperDefs() []const Def {
    comptime {
        var d: []const Def = &.{
            .{ .id = P.params.shaper_depth, .name = "Depth", .unit = "%", .tag = .{ .shape = 0 }, .map = .{ .curve = .{ .min = 0, .max = 1, .log = false } } },
            .{ .id = P.params.shaper_phase, .name = "Phase", .unit = "%", .tag = .{ .shape = 1 }, .map = .{ .curve = .{ .min = 0, .max = 1, .log = false } } },
        };
        // module params: generic slots; their meaning (and range) follows the module's target,
        // CLAP carries 3DAW's normalised value (`F.toNorm(moduleSpecs(target)[i], …)`)
        for (0..P.module_params) |i| d = d ++ [_]Def{.{ .id = P.params.shaperParam(i), .name = std.fmt.comptimePrint("Module {d}", .{i + 1}), .tag = .{ .shape = 2 + i }, .map = .{ .curve = .{ .min = 0, .max = 1, .log = false } } }};
        return d;
    }
}

fn padDefs() []const Def {
    comptime {
        @setEvalBranchQuota(200_000);
        var d: []const Def = &.{};
        for (0..pad_slots) |slot| {
            const m = std.fmt.comptimePrint("Pad {d}", .{slot + 1});
            for (F.pad_specs, 0..) |sp, i| {
                const map: Map = switch (sp.scale) {
                    .choice => .{ .steps = .{ .n = @intFromFloat(sp.max - sp.min + 1), .names = sp.choices } },
                    .toggle => .{ .steps = .{ .n = 2, .names = &off_on } },
                    else => .{ .spec = sp },
                };
                d = d ++ [_]Def{.{ .id = pad_base + 32 * slot + i, .name = m ++ " " ++ sp.name, .module = m, .unit = sp.unit, .tag = .{ .pad = .{ .slot = slot, .param = i } }, .map = map, .automatable = sp.automatable }};
            }
        }
        for (0..pad_slots) |slot| {
            const m = std.fmt.comptimePrint("Pad {d}", .{slot + 1});
            d = d ++ [_]Def{.{ .id = pad_out_base + slot, .name = m ++ " Output", .module = m, .tag = .{ .pad_out = slot }, .map = .{ .steps = .{ .n = pad_outs + 1, .names = &out_names } }, .automatable = false, .restart = false }};
        }
        return d;
    }
}
const out_names = blk: {
    var n: [pad_outs + 1][]const u8 = undefined;
    n[0] = "Main";
    for (1..pad_outs + 1) |i| n[i] = std.fmt.comptimePrint("Pad Out {d}", .{i});
    break :blk n;
};

pub fn defs(comptime k: Kind) []const Def {
    const own: []const Def = comptime switch (k) {
        .eq => eqDefs(),
        .shaper => shaperDefs(),
        .drums => fxDefs(.drums) ++ padDefs() ++ [_]Def{.{ .id = id_missing, .name = "Missing Samples", .tag = .missing, .map = .{ .steps = .{ .n = 257 } }, .automatable = false }},
        .sampler => fxDefs(.sampler) ++ [_]Def{.{ .id = id_missing, .name = "Missing Samples", .tag = .missing, .map = .{ .steps = .{ .n = 257 } }, .automatable = false }},
        else => fxDefs(k.fx().?),
    };
    return comptime own ++ [_]Def{.{ .id = id_bypass, .name = "Bypass", .tag = .bypass, .map = .{ .steps = .{ .n = 2, .names = &off_on } } }};
}

/// Index of `id` in the table (linear; tables are ≤ 350 entries and lookups are off the hot path
/// except for incoming events, where `Lookup` is used).
pub fn indexOf(comptime k: Kind, id: u32) ?usize {
    return Lookup(k).find(id);
}

/// O(1) id → index for the audio thread (ids ≤ 9002).
pub fn Lookup(comptime k: Kind) type {
    return struct {
        pub const table: [9003]u16 = blk: {
            @setEvalBranchQuota(1_000_000);
            var t: [9003]u16 = @splat(0xffff);
            for (defs(k), 0..) |d, i| t[d.id] = i;
            break :blk t;
        };
        pub fn find(id: u32) ?usize {
            if (id >= table.len) return null;
            const i = table[id];
            return if (i == 0xffff) null else i;
        }
    };
}

// ---------------------------------------------------------------- value mapping

fn curveTo(c: anytype, v: f64) f32 {
    const x = std.math.clamp(v, 0, 1);
    return @floatCast(if (c.log) c.min * std.math.pow(f64, c.max / c.min, x) else c.min + (c.max - c.min) * x);
}
fn curveFrom(c: anytype, real: f32) f64 {
    const r = std.math.clamp(real, c.min, c.max);
    return if (c.log) @log(r / c.min) / @log(c.max / c.min) else (r - c.min) / (c.max - c.min);
}

/// The real-unit value a CLAP value means for this param.
pub fn toReal(d: Def, v: f64) f32 {
    return switch (d.map) {
        .spec => |s| F.fromNorm(s, @floatCast(v)),
        .curve => |c| curveTo(c, v),
        .steps => |s| @floatFromInt(@min(@as(u32, @intFromFloat(@round(std.math.clamp(v, 0, @as(f64, @floatFromInt(s.n - 1)))))), s.n - 1)),
    };
}

/// The CLAP value of a real-unit value.
pub fn toClap(d: Def, real: f32) f64 {
    return switch (d.map) {
        .spec => |s| F.toNorm(s, real),
        .curve => |c| curveFrom(c, real),
        .steps => |s| std.math.clamp(@round(real), 0, @as(f32, @floatFromInt(s.n - 1))),
    };
}

/// Read the param's CLAP value out of a device.
pub fn get(d: Def, dev: *const core.Device) f64 {
    return switch (d.tag) {
        .fx => |i| toClap(d, dev.fx[i]),
        .bypass => if (dev.bypass) 1 else 0,
        .sidechain => if (dev.sidechain != P.none) 1 else 0,
        .pad, .pad_out, .missing => 0, // plugin-owned (instplug.zig)
        .shape => |i| switch (i) {
            0 => dev.shape.depth,
            1 => dev.shape.phase,
            else => moduleNorm(&dev.shape, i - 2),
        },
        .cfg => |f| switch (f) {
            .phase => @floatFromInt(@intFromEnum(dev.eq_cfg.phase)),
            .lin_quality => @floatFromInt(@intFromEnum(dev.eq_cfg.lin_quality)),
            .auto_gain => if (dev.eq_cfg.auto_gain) 1 else 0,
            .out_gain => toClap(d, dev.eq_cfg.out_gain_db),
            .out_pan => toClap(d, dev.eq_cfg.out_pan),
            .gain_scale => toClap(d, dev.eq_cfg.gain_scale),
        },
        .eq => |e| blk: {
            const b = &dev.eq[e.band];
            break :blk switch (e.f) {
                .on => if (b.on) 1 else 0,
                .freq => toClap(d, b.freq_hz),
                .gain => toClap(d, b.gain_db),
                .q => toClap(d, b.q),
                .kind => @floatFromInt(@intFromEnum(b.kind)),
                .slope => @floatFromInt(@as(u32, b.slope_db / 6) -| 1),
                .place => @floatFromInt(@intFromEnum(b.place)),
                .bypass => if (b.bypass) 1 else 0,
                .dyn => if (b.dyn) 1 else 0,
                .dyn_thresh => toClap(d, b.dyn_thresh_db),
                .dyn_range => toClap(d, b.dyn_range_db),
                .dyn_attack => toClap(d, b.dyn_attack_ms),
                .dyn_release => toClap(d, b.dyn_release_ms),
                .dyn_ext => if (b.dyn_ext) 1 else 0,
            };
        },
    };
}

/// Sidechain marker id stored in `Device.sidechain` when the plugin's external key is on. 3DAW
/// resolves keys by track id at compile and drops unknown ones, so a preset carried into 3DAW
/// simply runs keyless until the user picks a key track.
pub const external_key: core.Id = std.math.maxInt(core.Id);

/// Write a CLAP value into a device (clamped and rounded like 3DAW's own setters).
pub fn set(d: Def, dev: *core.Device, v: f64) void {
    const st = struct {
        fn step(x: f64) u32 {
            return @intFromFloat(@max(0, @round(x)));
        }
    };
    switch (d.tag) {
        .fx => |i| dev.fx[i] = toReal(d, v),
        .bypass => dev.bypass = v >= 0.5,
        .sidechain => dev.sidechain = if (v >= 0.5) external_key else P.none,
        .pad, .pad_out, .missing => {}, // plugin-owned (instplug.zig)
        .shape => |i| switch (i) {
            0 => dev.shape.depth = @floatCast(std.math.clamp(v, 0, 1)),
            1 => dev.shape.phase = @floatCast(std.math.clamp(v, 0, 0.9999)), // as automation.toReal
            else => setModuleNorm(&dev.shape, i - 2, v),
        },
        .cfg => |f| switch (f) {
            .phase => dev.eq_cfg.phase = @enumFromInt(@min(st.step(v), 2)),
            .lin_quality => dev.eq_cfg.lin_quality = @enumFromInt(@min(st.step(v), 2)),
            .auto_gain => dev.eq_cfg.auto_gain = v >= 0.5,
            .out_gain => dev.eq_cfg.out_gain_db = toReal(d, v),
            .out_pan => dev.eq_cfg.out_pan = toReal(d, v),
            .gain_scale => dev.eq_cfg.gain_scale = toReal(d, v),
        },
        .eq => |e| {
            const b = &dev.eq[e.band];
            switch (e.f) {
                .on => b.on = v >= 0.5,
                .freq => b.freq_hz = toReal(d, v),
                .gain => b.gain_db = toReal(d, v),
                .q => b.q = @max(0.1, toReal(d, v)),
                .kind => b.kind = @enumFromInt(@min(st.step(v), eq_kinds.len - 1)),
                .slope => b.slope_db = @intCast(6 * (@as(u32, @min(st.step(v), eq_slopes.len - 1)) + 1)),
                .place => b.place = @enumFromInt(@min(st.step(v), eq_places.len - 1)),
                .bypass => b.bypass = v >= 0.5,
                .dyn => b.dyn = v >= 0.5,
                .dyn_thresh => b.dyn_thresh_db = toReal(d, v),
                .dyn_range => b.dyn_range_db = toReal(d, v),
                .dyn_attack => b.dyn_attack_ms = toReal(d, v),
                .dyn_release => b.dyn_release_ms = toReal(d, v),
                .dyn_ext => b.dyn_ext = v >= 0.5,
            }
        },
    }
}

fn moduleNorm(s: *const P.Shape, i: usize) f64 {
    const ss = P.moduleSpecs(s.target);
    if (i >= ss.len) return 0;
    return F.toNorm(ss[i], s.p[i]);
}
fn setModuleNorm(s: *P.Shape, i: usize, v: f64) void {
    const ss = P.moduleSpecs(s.target);
    if (i >= ss.len) return;
    s.p[i] = F.fromNorm(ss[i], @floatCast(v));
}

/// Display text of a CLAP value ("−18.0 dB", "1/8D", "On", "2.50 kHz").
pub fn text(d: Def, dev: *const core.Device, v: f64, buf: []u8) []const u8 {
    return switch (d.map) {
        .steps => |s| if (s.names.len > 0) s.names[@min(@as(usize, @intFromFloat(@max(0, @round(v)))), s.names.len - 1)] else std.fmt.bufPrint(buf, "{d:.0}", .{v}) catch "",
        .spec => |s| F.formatSpec(s, toReal(d, v), buf),
        .curve => switch (d.tag) {
            .shape => |i| blk: {
                if (i < 2) break :blk std.fmt.bufPrint(buf, "{d:.0} %", .{v * 100}) catch "";
                const ss = P.moduleSpecs(dev.shape.target);
                if (i - 2 >= ss.len) break :blk "—";
                break :blk F.formatSpec(ss[i - 2], F.fromNorm(ss[i - 2], @floatCast(v)), buf);
            },
            else => F.formatSpec(.{ .name = d.name, .unit = d.unit, .min = d.map.curve.min, .max = d.map.curve.max, .def = 0 }, toReal(d, v), buf),
        },
    };
}

/// Parse typed text back to a CLAP value (number in the param's display unit; choice names).
pub fn parse(d: Def, s: []const u8) ?f64 {
    const t = std.mem.trim(u8, s, " \t");
    switch (d.map) {
        .steps => |st| {
            for (st.names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, t)) return @floatFromInt(i);
            const x = std.fmt.parseFloat(f64, t) catch return null;
            return std.math.clamp(@round(x), 0, @as(f64, @floatFromInt(st.n - 1)));
        },
        else => {},
    }
    var end: usize = 0;
    while (end < t.len and (std.ascii.isDigit(t[end]) or t[end] == '.' or t[end] == '-' or t[end] == '+' or t[end] == 'e')) end += 1;
    var x = std.fmt.parseFloat(f32, t[0..end]) catch return null;
    const rest = std.mem.trim(u8, t[end..], " ");
    if (std.ascii.startsWithIgnoreCase(rest, "k")) x *= 1000;
    const unit = switch (d.map) {
        .spec => |sp| sp.unit,
        else => d.unit,
    };
    if (std.mem.eql(u8, unit, "%") and !(d.tag == .shape)) x /= 100;
    return switch (d.map) {
        .spec, .curve => toClap(d, x),
        .steps => unreachable,
    };
}

/// Default CLAP value (from a default device of the kind).
pub fn defaultDevice(comptime k: Kind) core.Device {
    var dev: core.Device = .{ .id = 1, .kind = k.device() };
    if (k.fx()) |fk| dev.fx = F.defaults(fk);
    if (k == .shaper) dev.shape = P.Shape.forTarget(.volume);
    return dev;
}

const testing = std.testing;

test "params: ids unique, CLAP ↔ real round-trips, 3DAW normalisation" {
    inline for (std.meta.fields(Kind)) |f| {
        const k: Kind = @enumFromInt(f.value);
        const ds = defs(k);
        const dev0 = defaultDevice(k);
        for (ds, 0..) |d, i| {
            for (ds[i + 1 ..]) |o| try testing.expect(d.id != o.id);
            try testing.expectEqual(@as(?usize, i), Lookup(k).find(d.id));
            const v = get(d, &dev0);
            try testing.expect(v >= d.min() and v <= d.max());
            var dev = dev0;
            set(d, &dev, v);
            try testing.expectApproxEqAbs(v, get(d, &dev), 1e-5);
        }
    }
    // the compressor threshold's CLAP value is 3DAW's normalised value
    const th = defs(.compressor)[F.comp.threshold];
    var c = defaultDevice(.compressor);
    set(th, &c, 0.5);
    try testing.expectApproxEqAbs(@as(f32, -30), c.fx[F.comp.threshold], 1e-4);
    try testing.expectApproxEqAbs(@as(f64, F.toNorm(F.specs(.compressor)[0], -30)), get(th, &c), 1e-6);
    // EQ: band 2 freq at id 2·8+1 uses the automation curve (10·3000^v)
    const fi = indexOf(.eq, P.params.eq(2, P.params.eq_freq)).?;
    var e = defaultDevice(.eq);
    set(defs(.eq)[fi], &e, 0.5);
    try testing.expectApproxEqRel(@as(f32, 10 * @sqrt(3000.0)), e.eq[2].freq_hz, 1e-4);
    // slopes step by 6 dB
    const si = indexOf(.eq, eq_extra_base + 16 * 2 + 1).?;
    set(defs(.eq)[si], &e, 3);
    try testing.expectEqual(@as(u8, 24), e.eq[2].slope_db);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("24 dB/oct", text(defs(.eq)[si], &e, 3, &buf));
    try testing.expectEqual(@as(?f64, 2), parse(defs(.eq)[si], "18 dB/oct"));
    try testing.expectApproxEqAbs(@as(f64, 0.5), parse(th, "-30 dB").?, 1e-5);
}
