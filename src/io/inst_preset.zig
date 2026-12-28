//! The native instruments' preset format ("3daw-instrument", docs/instruments.md), their factory
//! samples (generated, no sample files ship) and factory presets. Shared by the app
//! (app/inst_ctl.zig: user presets, MCP) and the plugin builds (src/fxplug, D71), whose plugin
//! state IS this JSON: a preset saved in 3DAW loads into the VST3/AU/CLAP and back.
//!   {"format":"3daw-instrument","version":1,"kind":"drums","name":"…","category":"…",
//!    "params":[{"name":"Volume","value":-3}, …],            // by param name (fx specs)
//!    "zones":[{"sample":"factory:kick"} | {"file":"/abs.wav"}, root, lo_key, …, "pad":0],
//!    "pads":[{"index":0,"note":36,"name":"Kick","choke":0,"params":[…]}]}
//! Samples are referenced (absolute path or factory name), never embedded.
const std = @import("std");
const core = @import("core");

const F = core.fx;
const P = core.project;

pub const Pv = struct { name: []const u8, value: f32 };
pub const ZoneP = struct {
    /// "factory:<name>" (generated) — or empty when `file` is set.
    sample: []const u8 = "",
    file: []const u8 = "",
    pad: ?u8 = null,
    root: u8 = 60,
    lo_key: u8 = 0,
    hi_key: u8 = 127,
    lo_vel: u8 = 1,
    hi_vel: u8 = 127,
    rr: u8 = 0,
    gain_db: f32 = 0,
    tune: f32 = 0,
    loop: bool = false,
    loop_start: u64 = 0,
    loop_end: u64 = 0,
    xfade: u32 = 0,
    /// Sample range in media frames (`end` 0 = to the end). Absent in older presets.
    start: u64 = 0,
    end: u64 = 0,
};
pub const PadP = struct { index: u8, note: u8, name: []const u8 = "", choke: u8 = 0, params: []const Pv = &.{}, mute: bool = false, solo: bool = false };
/// Plugin builds only (src/fxplug): which output a drum pad plays on (0 = main, n = "Pad Out n").
/// 3DAW itself ignores it (its pads have their own sends).
pub const OutP = struct { index: u8, out: u8 };
pub const Preset = struct {
    format: []const u8 = "3daw-instrument",
    version: u32 = 1,
    kind: []const u8,
    name: []const u8,
    category: []const u8 = "",
    params: []const Pv = &.{},
    zones: []const ZoneP = &.{},
    pads: []const PadP = &.{},
    outputs: []const OutP = &.{},
    /// D128: the per-instance seed of per-note randomness (the 3DAW instrument plug-ins keep
    /// theirs in their state; a 3DAW device uses its device id and ignores this).
    seed: ?u64 = null,
};

pub const format_name = "3daw-instrument";
pub const format_version: u32 = 1;

/// Parse a preset (arena-allocated). Refuses other formats and newer versions.
pub fn parse(a: std.mem.Allocator, text: []const u8) !Preset {
    const pr = std.json.parseFromSliceLeaky(Preset, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.BadPreset;
    if (!std.mem.eql(u8, pr.format, format_name)) return error.BadPreset;
    if (pr.version > format_version) return error.UnsupportedVersion;
    if (kindOf(pr.kind) == null) return error.BadPreset;
    return pr;
}

pub fn stringify(a: std.mem.Allocator, pr: Preset) ![]u8 {
    return std.json.Stringify.valueAlloc(a, pr, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

// ------------------------------------------------------------------ factory samples (generated)

pub const fs_gen: u32 = 48_000;

const Rng = struct {
    s: u64,
    fn next(r: *Rng) f32 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return @as(f32, @floatFromInt(r.s >> 40)) / 8388608.0 - 1;
    }
};

fn secs(x: f32) usize {
    return @intFromFloat(x * @as(f32, @floatFromInt(fs_gen)));
}

/// Fill `l`/`r` with the named factory sound; false = unknown name.
pub fn genSample(name: []const u8, l: []f32, r: []f32) bool {
    const fs: f32 = @floatFromInt(fs_gen);
    var rng: Rng = .{ .s = std.hash.Wyhash.hash(7, name) | 1 };
    @memset(l, 0);
    @memset(r, 0);
    const T = struct {
        fn t(i: usize) f32 {
            return @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(fs_gen));
        }
    };
    if (std.mem.eql(u8, name, "kick")) {
        var ph: f32 = 0;
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            const f = 45 + 110 * @exp(-t * 28);
            ph += f / fs;
            const click = if (i < 120) (1 - @as(f32, @floatFromInt(i)) / 120) * 0.4 * rng.next() else 0;
            const y = (@sin(ph * std.math.tau) * @exp(-t * 6.5) + click) * 0.9;
            a.* = y;
            b.* = y;
        }
    } else if (std.mem.eql(u8, name, "snare")) {
        var lp: f32 = 0;
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            const n = rng.next();
            const hp = n - lp;
            lp += (n - lp) * 0.3;
            const tone = @sin(t * 190 * std.math.tau) * @exp(-t * 22) * 0.5;
            const y = (tone + hp * @exp(-t * 14) * 0.6) * 0.9;
            a.* = y;
            b.* = y * 0.95 + 0.05 * rng.next() * @exp(-t * 14);
        }
    } else if (std.mem.eql(u8, name, "hat_closed") or std.mem.eql(u8, name, "hat_open")) {
        const dec: f32 = if (name[4] == 'c') 70 else 9;
        var p1: f32 = 0;
        var p2: f32 = 0;
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            const n = rng.next();
            const d1 = n - p1; // two differentiators: bright noise
            p1 = n;
            const d2 = d1 - p2;
            p2 = d1;
            const y = d2 * 0.25 * @exp(-t * dec);
            a.* = y;
            b.* = y;
        }
    } else if (std.mem.eql(u8, name, "clap")) {
        var bp: f32 = 0;
        var lp: f32 = 0;
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            const n = rng.next();
            lp += (n - lp) * 0.25;
            bp = n - lp;
            var env: f32 = 0;
            for ([_]f32{ 0, 0.011, 0.022 }) |o| if (t >= o) {
                env = @max(env, @exp(-(t - o) * 90));
            };
            if (t >= 0.03) env = @max(env, 0.6 * @exp(-(t - 0.03) * 12));
            const y = bp * env * 0.8;
            a.* = y;
            b.* = y;
        }
    } else if (std.mem.eql(u8, name, "tom_low") or std.mem.eql(u8, name, "tom_high")) {
        const f0: f32 = if (name[4] == 'l') 110 else 190;
        var ph: f32 = 0;
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            ph += (f0 * (1 + 0.4 * @exp(-t * 20))) / fs;
            const y = @sin(ph * std.math.tau) * @exp(-t * 7) * 0.8;
            a.* = y;
            b.* = y;
        }
    } else if (std.mem.eql(u8, name, "rim")) {
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            const y = (@sin(t * 820 * std.math.tau) * 0.6 + rng.next() * 0.3) * @exp(-t * 60);
            a.* = y;
            b.* = y;
        }
    } else if (std.mem.eql(u8, name, "glass")) {
        // inharmonic bell partials, root C3 (MIDI 60 = 261.6 Hz)
        const f0: f32 = 261.63;
        const parts = [_][3]f32{ .{ 1, 0.5, 1.6 }, .{ 2.76, 0.3, 2.4 }, .{ 5.4, 0.18, 3.5 }, .{ 8.93, 0.1, 5 }, .{ 2.0, 0.12, 1.2 } };
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            var y: f32 = 0;
            for (parts, 0..) |pp, k| y += pp[1] * @sin(t * f0 * pp[0] * std.math.tau + @as(f32, @floatFromInt(k))) * @exp(-t * pp[2]);
            a.* = y * 0.8;
            b.* = y * 0.8 * (1 - 0.1 * @sin(t * 3));
        }
    } else if (std.mem.eql(u8, name, "pluck")) {
        // a saw whose upper harmonics die first, root C2 (MIDI 48)
        const f0: f32 = 130.81;
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            var y: f32 = 0;
            for (1..40) |k| {
                const kf: f32 = @floatFromInt(k);
                if (kf * f0 > 18_000) break;
                y += @sin(t * f0 * kf * std.math.tau) / kf * @exp(-t * (1.5 + kf * 0.9));
            }
            a.* = y * 0.6;
            b.* = y * 0.6;
        }
    } else if (std.mem.eql(u8, name, "pad")) {
        // a breathy vowel pad, root A2 (MIDI 57 = 220 Hz), loops from 0.5 s to 2.8 s
        const f0: f32 = 220;
        var lp: f32 = 0;
        for (l, r, 0..) |*a, *b, i| {
            const t = T.t(i);
            var yl: f32 = 0;
            var yr: f32 = 0;
            for (1..24) |k| {
                const kf: f32 = @floatFromInt(k);
                const form = @exp(-(kf * f0 - 700) * (kf * f0 - 700) / 2e5) + 0.6 * @exp(-(kf * f0 - 1200) * (kf * f0 - 1200) / 3e5);
                const amp = (0.25 / kf + form * 0.5);
                yl += amp * @sin(t * f0 * kf * 1.002 * std.math.tau + kf);
                yr += amp * @sin(t * f0 * kf * 0.998 * std.math.tau + kf * 1.3);
            }
            const n = rng.next();
            lp += (n - lp) * 0.05;
            const att = @min(1, t / 0.4);
            a.* = (yl * 0.15 + lp * 0.08) * att;
            b.* = (yr * 0.15 + lp * 0.08) * att;
        }
    } else return false;
    return true;
}

pub fn genLength(name: []const u8) usize {
    if (std.mem.eql(u8, name, "kick")) return secs(0.7);
    if (std.mem.eql(u8, name, "snare")) return secs(0.45);
    if (std.mem.eql(u8, name, "hat_closed")) return secs(0.12);
    if (std.mem.eql(u8, name, "hat_open")) return secs(0.6);
    if (std.mem.eql(u8, name, "clap")) return secs(0.5);
    if (std.mem.eql(u8, name, "tom_low") or std.mem.eql(u8, name, "tom_high")) return secs(0.6);
    if (std.mem.eql(u8, name, "rim")) return secs(0.12);
    if (std.mem.eql(u8, name, "glass")) return secs(2.5);
    if (std.mem.eql(u8, name, "pluck")) return secs(1.6);
    if (std.mem.eql(u8, name, "pad")) return secs(3.0);
    return 0;
}

// ------------------------------------------------------------------ factory presets

const kit_pads = [_]PadP{
    .{ .index = 0, .note = 36, .name = "Kick" },
    .{ .index = 1, .note = 37, .name = "Rim" },
    .{ .index = 2, .note = 38, .name = "Snare", .params = &.{.{ .name = "Send A", .value = 0.25 }} },
    .{ .index = 3, .note = 39, .name = "Clap", .params = &.{.{ .name = "Send A", .value = 0.35 }} },
    .{ .index = 4, .note = 42, .name = "Hat", .choke = 1, .params = &.{.{ .name = "Gain", .value = -4 }} },
    .{ .index = 5, .note = 46, .name = "Open Hat", .choke = 1, .params = &.{ .{ .name = "Gain", .value = -5 }, .{ .name = "Release", .value = 30 } } },
    .{ .index = 6, .note = 41, .name = "Low Tom", .params = &.{.{ .name = "Send A", .value = 0.15 }} },
    .{ .index = 7, .note = 43, .name = "High Tom", .params = &.{.{ .name = "Send A", .value = 0.15 }} },
};
const kit_zones = [_]ZoneP{
    .{ .sample = "factory:kick", .pad = 0 },
    .{ .sample = "factory:rim", .pad = 1 },
    .{ .sample = "factory:snare", .pad = 2 },
    .{ .sample = "factory:clap", .pad = 3 },
    .{ .sample = "factory:hat_closed", .pad = 4 },
    .{ .sample = "factory:hat_open", .pad = 5 },
    .{ .sample = "factory:tom_low", .pad = 6 },
    .{ .sample = "factory:tom_high", .pad = 7 },
};
const crushed_pads = [_]PadP{
    .{ .index = 0, .note = 36, .name = "Kick", .params = &.{ .{ .name = "Drive", .value = 0.5 }, .{ .name = "Decay", .value = 260 } } },
    .{ .index = 1, .note = 37, .name = "Rim", .params = &.{.{ .name = "Crush", .value = 6 }} },
    .{ .index = 2, .note = 38, .name = "Snare", .params = &.{ .{ .name = "Crush", .value = 8 }, .{ .name = "Filter", .value = 2 }, .{ .name = "Cutoff", .value = 400 } } },
    .{ .index = 3, .note = 39, .name = "Clap", .params = &.{ .{ .name = "Reverse", .value = 1 }, .{ .name = "Send B", .value = 0.4 } } },
    .{ .index = 4, .note = 42, .name = "Hat", .choke = 1, .params = &.{ .{ .name = "Tune", .value = 5 }, .{ .name = "Gain", .value = -6 } } },
    .{ .index = 5, .note = 46, .name = "Open Hat", .choke = 1, .params = &.{ .{ .name = "Tune", .value = 5 }, .{ .name = "Gain", .value = -7 } } },
    .{ .index = 6, .note = 41, .name = "Low Tom", .params = &.{.{ .name = "Tune", .value = -7 }} },
    .{ .index = 7, .note = 43, .name = "High Tom", .params = &.{.{ .name = "Tune", .value = -3 }} },
};

pub const factory = own ++ stationFactory();

/// The Synth Station's sounds (core.station.presets) in this file's form.
fn stationFactory() [core.station.presets.all.len]Preset {
    @setEvalBranchQuota(200_000);
    var o: [core.station.presets.all.len]Preset = undefined;
    for (core.station.presets.all, &o) |pr, *q| {
        var pv: [pr.sets.len + 1]Pv = undefined;
        pv[pr.sets.len] = .{ .name = core.station.specs[core.station.at(0, core.station.s.amp_gain)].name, .value = pr.gain };
        for (pr.sets, pv[0..pr.sets.len]) |x, *y| y.* = .{ .name = core.station.specs[x.i].name, .value = x.v };
        const done = pv;
        q.* = .{ .kind = "station", .name = pr.name, .category = pr.cat.label(), .params = &done };
    }
    return o;
}

const own = [_]Preset{
    .{ .kind = "drums", .name = "Alien Kit", .category = "Kits", .pads = &kit_pads, .zones = &kit_zones },
    .{ .kind = "drums", .name = "Crushed Kit", .category = "Kits", .pads = &crushed_pads, .zones = &kit_zones, .params = &.{.{ .name = "Volume", .value = -5 }} },
    .{ .kind = "sampler", .name = "Glass Keys", .category = "Keys", .zones = &.{.{ .sample = "factory:glass", .root = 60 }}, .params = &.{ .{ .name = "Release", .value = 900 }, .{ .name = "Filter", .value = 1 }, .{ .name = "Cutoff", .value = 6000 }, .{ .name = "Key Track", .value = 0.6 } } },
    .{ .kind = "sampler", .name = "Sub Pluck", .category = "Bass", .zones = &.{.{ .sample = "factory:pluck", .root = 48 }}, .params = &.{ .{ .name = "Filter", .value = 2 }, .{ .name = "Cutoff", .value = 300 }, .{ .name = "Resonance", .value = 0.45 }, .{ .name = "Filter Env", .value = 4 }, .{ .name = "F Decay", .value = 220 }, .{ .name = "Mode", .value = 2 }, .{ .name = "Glide", .value = 60 }, .{ .name = "Decay", .value = 900 }, .{ .name = "Sustain", .value = 0.3 } } },
    .{ .kind = "sampler", .name = "Breath Pad", .category = "Pads", .zones = &.{.{ .sample = "factory:pad", .root = 57, .loop = true, .loop_start = 24_000, .loop_end = 134_400, .xfade = 9600 }}, .params = &.{ .{ .name = "Attack", .value = 350 }, .{ .name = "Release", .value = 1800 }, .{ .name = "Filter", .value = 1 }, .{ .name = "Cutoff", .value = 3500 }, .{ .name = "Slide > Filter", .value = 2 } } },
    .{ .kind = "specimen", .name = "Seedling", .category = "Specimens", .params = &.{ .{ .name = "Seed A", .value = 1 }, .{ .name = "Seed B", .value = 2 }, .{ .name = "Grow", .value = 0.5 } } },
    .{ .kind = "specimen", .name = "Bloom", .category = "Specimens", .params = &.{ .{ .name = "Seed A", .value = 17 }, .{ .name = "Seed B", .value = 42 }, .{ .name = "Grow", .value = 0.85 }, .{ .name = "Morph", .value = 0.3 }, .{ .name = "Unison", .value = 3 }, .{ .name = "Attack", .value = 120 }, .{ .name = "Release", .value = 1400 } } },
    .{ .kind = "specimen", .name = "Xeno Bass", .category = "Specimens", .params = &.{ .{ .name = "Seed A", .value = 5 }, .{ .name = "Seed B", .value = 9 }, .{ .name = "FM", .value = 0.8 }, .{ .name = "Cutoff", .value = 900 }, .{ .name = "Resonance", .value = 0.5 }, .{ .name = "Grow", .value = 0.2 }, .{ .name = "Glide", .value = 40 }, .{ .name = "Voices", .value = 1 }, .{ .name = "LFO Target", .value = 2 }, .{ .name = "LFO Rate", .value = 2 }, .{ .name = "LFO Depth", .value = 0.3 } } },
    .{ .kind = "specimen", .name = "Coral Pad", .category = "Specimens", .params = &.{ .{ .name = "Seed A", .value = 31 }, .{ .name = "Seed B", .value = 77 }, .{ .name = "Morph", .value = 0.45 }, .{ .name = "Mutate", .value = 0.25 }, .{ .name = "Unison", .value = 5 }, .{ .name = "Detune", .value = 18 }, .{ .name = "Width", .value = 0.9 }, .{ .name = "Attack", .value = 600 }, .{ .name = "Release", .value = 2500 }, .{ .name = "LFO Target", .value = 4 }, .{ .name = "LFO Rate", .value = 0.15 }, .{ .name = "LFO Depth", .value = 0.5 } } },
};


pub fn kindOf(name: []const u8) ?P.DeviceKind {
    if (std.mem.eql(u8, name, "sampler")) return .sampler;
    if (std.mem.eql(u8, name, "drums")) return .drums;
    if (std.mem.eql(u8, name, "specimen")) return .specimen;
    if (std.mem.eql(u8, name, "station")) return .station;
    return null;
}

pub fn valueOf(pvs: []const Pv, name: []const u8) ?f32 {
    for (pvs) |pv| if (std.ascii.eqlIgnoreCase(pv.name, name)) return pv.value;
    return null;
}

test "preset: parse/stringify round trip keeps zones, pads, outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pr: Preset = .{ .kind = "drums", .name = "T", .params = &.{.{ .name = "Volume", .value = -3 }}, .zones = &.{.{ .file = "/x/kick.wav", .pad = 0, .start = 10, .end = 900 }}, .pads = &.{.{ .index = 0, .note = 36, .name = "Kick", .mute = true }}, .outputs = &.{.{ .index = 0, .out = 2 }} };
    const back = try parse(a, try stringify(a, pr));
    try std.testing.expectEqualStrings("/x/kick.wav", back.zones[0].file);
    try std.testing.expectEqual(@as(u64, 900), back.zones[0].end);
    try std.testing.expect(back.pads[0].mute);
    try std.testing.expectEqual(@as(u8, 2), back.outputs[0].out);
    try std.testing.expectError(error.BadPreset, parse(a, "{\"format\":\"x\",\"kind\":\"drums\",\"name\":\"n\"}"));
}
