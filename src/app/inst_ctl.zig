//! Native instruments in the app (docs/instruments.md): adding samples (one copy per project),
//! factory and user presets, live readouts. MCP: instrument_sample_add / _preset_list /
//! _preset_load / _preset_save / _readout (mcp.InstRequest).
//!
//! Preset file (JSON, user presets in `<user dir>/instrument-presets/<kind>/<name>.json`):
//!   {"format":"3daw-instrument","version":1,"kind":"drums","name":"…","category":"…",
//!    "params":[{"name":"Volume","value":-3}, …],            // by param name (fx specs)
//!    "zones":[{"sample":"factory:kick"} | {"file":"/abs.wav"}, root, lo_key, …, "pad":0],
//!    "pads":[{"index":0,"note":36,"name":"Kick","choke":0,"params":[…]}]}
//! Factory presets are the same structure in code; their samples are generated (no sample files
//! ship), written once into the project's media folder when a preset first uses them.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const mcp = @import("mcp");
const app_mod = @import("app.zig");

const App = app_mod.App;
const F = core.fx;
const P = core.project;
const Stringify = std.json.Stringify;
const Io = std.Io;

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
};
pub const PadP = struct { index: u8, note: u8, name: []const u8 = "", choke: u8 = 0, params: []const Pv = &.{} };
pub const Preset = struct {
    format: []const u8 = "3daw-instrument",
    version: u32 = 1,
    kind: []const u8,
    name: []const u8,
    category: []const u8 = "",
    params: []const Pv = &.{},
    zones: []const ZoneP = &.{},
    pads: []const PadP = &.{},
};

// ------------------------------------------------------------------ factory samples (generated)

const fs_gen: u32 = 48_000;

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

fn genLength(name: []const u8) usize {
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

pub const factory = [_]Preset{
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

// ------------------------------------------------------------------ handling

fn kindOf(name: []const u8) ?P.DeviceKind {
    if (std.mem.eql(u8, name, "sampler")) return .sampler;
    if (std.mem.eql(u8, name, "drums")) return .drums;
    if (std.mem.eql(u8, name, "specimen")) return .specimen;
    return null;
}

fn userDir(app: *const App, buf: []u8) ![]const u8 {
    if (app.panels_dir) |pd| return std.fmt.bufPrint(buf, "{s}/../instrument-presets", .{pd});
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return error.NoHome;
    return std.fmt.bufPrint(buf, "{s}/Library/Application Support/3DAW/instrument-presets", .{home});
}

pub fn handle(app: *App, r: mcp.InstRequest, a: std.mem.Allocator, s: *Stringify) !void {
    switch (r.op) {
        .sample_add => {
            const z = try sampleAdd(app, r);
            try s.write(.{ .zone = z.zone, .media = z.media, .pad = z.pad });
        },
        .preset_list => {
            try s.beginArray();
            for (factory) |pr| if (r.kind.len == 0 or std.mem.eql(u8, r.kind, pr.kind)) try s.write(.{ .name = pr.name, .kind = pr.kind, .factory = true, .category = pr.category });
            for (try userPresets(app, a, r.kind)) |pr| try s.write(.{ .name = pr.name, .kind = pr.kind, .factory = false, .category = pr.category });
            try s.endArray();
        },
        .preset_load => {
            const n = try presetLoad(app, a, r.device, r.name);
            try s.write(.{ .ok = true, .name = r.name, .zones = n.zones, .pads = n.pads, .missing = n.missing });
        },
        .preset_save => {
            const path = try presetSave(app, a, r.device, r.name);
            try s.write(.{ .ok = true, .path = path });
        },
        .advance => {
            if (app.audio_running) return error.Unsupported;
            try app.syncEngine();
            const n = @min(r.samples, 480_000);
            var l: [512]f32 = undefined;
            var rr: [512]f32 = undefined;
            var done: u32 = 0;
            while (done < n) {
                const m = @min(512, n - done);
                app.engine.processCycle(&.{}, l[0..m], rr[0..m]);
                done += m;
            }
            try s.write(.{ .ok = true, .samples = done, .playhead = app.engine.snapshot().playhead });
        },
        .readout => {
            const loc = app.project.findDevice(r.device) orelse return error.NotFound;
            const d = app.project.tracks.items[loc.track].devices.items[loc.device];
            const g: [3]f32 = if (app.engine.slots.fxs.find(r.device)) |b| b.grDb() else .{ 0, 0, 0 };
            switch (d.kind) {
                .sampler => try s.write(.{ .kind = "sampler", .level = g[0], .voices = g[1], .last_key = g[2] }),
                .drums => try s.write(.{ .kind = "drums", .level = g[0], .last_pad = g[1] }),
                .specimen => try s.write(.{ .kind = "specimen", .level = g[0], .centroid_hz = g[1], .lfo = g[2] }),
                else => return error.BadValue,
            }
        },
    }
}

pub const Added = struct { zone: core.Id, media: core.MediaId, pad: ?u8 };

pub fn sampleAdd(app: *App, r: mcp.InstRequest) !Added {
    const loc = app.project.findDevice(r.device) orelse return error.NotFound;
    const kind = app.project.tracks.items[loc.track].devices.items[loc.device].kind;
    if (kind != .sampler and kind != .drums) return error.BadValue;
    const media = try app.mediaForFile(r.path);
    // the project may have changed (import publishes): look the device up again
    const loc2 = app.project.findDevice(r.device) orelse return error.NotFound;
    const t = &app.project.tracks.items[loc2.track];
    var pad: ?u8 = null;
    if (kind == .drums) pad = r.pad orelse blk: {
        // the first pad (lowest index) without a sample
        var best: ?u8 = null;
        for (t.pads.items) |pd| if (pd.device == r.device) {
            var used = false;
            for (t.zones.items) |z| used = used or (z.device == r.device and z.pad == pd.index);
            if (!used and (best == null or pd.index < best.?)) best = pd.index;
        };
        break :blk best orelse return error.BadValue; // every pad has a sample: give `pad`
    };
    const m = app.project.findMedia(media) orelse return error.NotFound;
    const xf: u32 = @intFromFloat(@min(@as(f64, r.xfade_ms) * 0.001 * m.sample_rate, @as(f64, @floatFromInt(m.frames / 3))));
    const c: core.Command = .{ .add_zone = .{
        .device = r.device,
        .media = media,
        .pad = pad,
        .root = r.root orelse 60,
        .lo_key = r.lo_key orelse 0,
        .hi_key = r.hi_key orelse 127,
        .lo_vel = r.lo_vel orelse 1,
        .hi_vel = r.hi_vel orelse 127,
        .rr = r.rr,
        .loop = r.loop,
        .loop_start = if (r.loop) xf else 0,
        .loop_end = if (r.loop) m.frames else 0,
        .xfade = if (r.loop) xf else 0,
    } };
    const res = try app.applyCommand(c);
    return .{ .zone = res.created, .media = media, .pad = pad };
}

fn userPresets(app: *const App, a: std.mem.Allocator, kind: []const u8) ![]Preset {
    var out: std.ArrayList(Preset) = .empty;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const base = userDir(app, &db) catch return out.items;
    for ([_][]const u8{ "sampler", "drums", "specimen" }) |k| {
        if (kind.len > 0 and !std.mem.eql(u8, kind, k)) continue;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = std.fmt.bufPrint(&pb, "{s}/{s}", .{ base, k }) catch continue;
        var dir = Io.Dir.cwd().openDir(app.io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(app.io);
        var it = dir.iterate();
        while (it.next(app.io) catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
            const text = dir.readFileAlloc(app.io, e.name, a, .limited(4 << 20)) catch continue;
            const pr = std.json.parseFromSliceLeaky(Preset, a, text, .{ .ignore_unknown_fields = true }) catch continue;
            if (!std.mem.eql(u8, pr.format, "3daw-instrument")) continue;
            try out.append(a, pr);
        }
    }
    return out.items;
}

fn findPreset(app: *const App, a: std.mem.Allocator, name: []const u8) !Preset {
    for (try userPresets(app, a, "")) |pr| if (std.mem.eql(u8, pr.name, name)) return pr; // user presets shadow factory ones
    for (factory) |pr| if (std.mem.eql(u8, pr.name, name)) return pr;
    return error.NotFound;
}

fn valueOf(pvs: []const Pv, name: []const u8) ?f32 {
    for (pvs) |pv| if (std.ascii.eqlIgnoreCase(pv.name, name)) return pv.value;
    return null;
}

pub const Loaded = struct { zones: usize, pads: usize, missing: usize };

pub fn presetLoad(app: *App, a: std.mem.Allocator, device: core.Id, name: []const u8) !Loaded {
    const pr = try findPreset(app, a, name);
    const loc0 = app.project.findDevice(device) orelse return error.NotFound;
    const d0 = app.project.tracks.items[loc0.track].devices.items[loc0.device];
    const want = kindOf(pr.kind) orelse return error.BadValue;
    if (d0.kind != want) return error.BadValue;
    const fk = P.fxKind(want).?;
    const key: u64 = std.hash.Wyhash.hash(device, name) | 1;
    var out: Loaded = .{ .zones = 0, .pads = 0, .missing = 0 };
    // samples first (imports publish and must not split the undo step)
    const media = try a.alloc(?core.MediaId, pr.zones.len);
    for (pr.zones, media) |zp, *mo| {
        mo.* = null;
        if (std.mem.startsWith(u8, zp.sample, "factory:")) {
            const nm = zp.sample["factory:".len..];
            const n = genLength(nm);
            if (n == 0) {
                out.missing += 1;
                continue;
            }
            const l = try a.alloc(f32, n);
            const r = try a.alloc(f32, n);
            if (!genSample(nm, l, r)) {
                out.missing += 1;
                continue;
            }
            var nb: [64]u8 = undefined;
            const fname = try std.fmt.bufPrint(&nb, "factory-{s}", .{nm});
            mo.* = try app.generatedMedia(fname, &.{ l, r }, fs_gen);
        } else if (zp.file.len > 0) {
            mo.* = app.mediaForFile(zp.file) catch blk: {
                out.missing += 1;
                break :blk null;
            };
        }
    }
    // params: every param to the preset's value or its default
    const loc = app.project.findDevice(device) orelse return error.NotFound;
    const cur = app.project.tracks.items[loc.track].devices.items[loc.device].fx;
    for (F.specs(fk), 0..) |sp, i| {
        const v = F.clampReal(sp, valueOf(pr.params, sp.name) orelse sp.def);
        if (v != cur[i]) _ = try app.applyGrouped(.{ .set_fx_param = .{ .device = device, .param = @intCast(i), .value = v } }, key, false);
    }
    // zones: the old ones go
    while (true) {
        const t = &app.project.tracks.items[(app.project.findDevice(device) orelse return error.NotFound).track];
        const old = for (t.zones.items) |z| {
            if (z.device == device) break z.id;
        } else break;
        _ = try app.applyGrouped(.{ .remove_zone = .{ .zone = old } }, key, false);
    }
    // pads (drums): every preset pad set; pads the preset does not name return to defaults
    if (want == .drums) {
        for (pr.pads) |pp| {
            var pid = padId(app, device, pp.index);
            while (pid == null) {
                _ = try app.applyGrouped(.{ .add_pad = .{ .device = device } }, key, false);
                pid = padId(app, device, pp.index);
                if (pid == null and padCount(app, device) >= P.max_pads) return error.BadValue;
            }
            _ = try app.applyGrouped(.{ .set_pad = .{ .pad = pid.?, .note = pp.note, .name = core.Name.from(pp.name), .choke = pp.choke, .mute = false, .solo = false } }, key, false);
            try setPadParams(app, pid.?, pp.params, key);
            out.pads += 1;
        }
        const t = &app.project.tracks.items[(app.project.findDevice(device) orelse return error.NotFound).track];
        var ids: std.ArrayList(core.Id) = .empty;
        for (t.pads.items) |pd| if (pd.device == device) {
            var named = false;
            for (pr.pads) |pp| named = named or pp.index == pd.index;
            if (!named) try ids.append(a, pd.id);
        };
        for (ids.items) |pid| try setPadParams(app, pid, &.{}, key);
    }
    for (pr.zones, media) |zp, mo| {
        const m = mo orelse continue;
        _ = app.applyGrouped(.{ .add_zone = .{ .device = device, .media = m, .pad = zp.pad, .root = zp.root, .lo_key = zp.lo_key, .hi_key = zp.hi_key, .lo_vel = zp.lo_vel, .hi_vel = zp.hi_vel, .rr = zp.rr, .gain_db = zp.gain_db, .tune = zp.tune, .loop = zp.loop, .loop_start = zp.loop_start, .loop_end = zp.loop_end, .xfade = zp.xfade } }, key, false) catch {
            out.missing += 1;
            continue;
        };
        out.zones += 1;
    }
    try app.syncEngine();
    return out;
}

fn padId(app: *const App, device: core.Id, index: u8) ?core.Id {
    for (app.project.tracks.items) |t| for (t.pads.items) |pd| if (pd.device == device and pd.index == index) return pd.id;
    return null;
}
fn padCount(app: *const App, device: core.Id) usize {
    var n: usize = 0;
    for (app.project.tracks.items) |t| for (t.pads.items) |pd| {
        n += @intFromBool(pd.device == device);
    };
    return n;
}

fn setPadParams(app: *App, pid: core.Id, pvs: []const Pv, key: u64) !void {
    const pl = P.findPad(&app.project, pid) orelse return error.NotFound;
    const cur = app.project.tracks.items[pl.track].pads.items[pl.index].p;
    for (F.pad_specs, 0..) |sp, i| {
        const v = F.clampReal(sp, valueOf(pvs, sp.name) orelse sp.def);
        if (v != cur[i]) _ = try app.applyGrouped(.{ .set_pad_param = .{ .pad = pid, .param = @intCast(i), .value = v } }, key, false);
    }
}

/// The device as a preset (params by name; zones reference the media file's absolute path).
pub fn presetOf(app: *const App, a: std.mem.Allocator, device: core.Id, name: []const u8) !Preset {
    const loc = app.project.findDevice(device) orelse return error.NotFound;
    const t = &app.project.tracks.items[loc.track];
    const d = t.devices.items[loc.device];
    const fk = P.fxKind(d.kind) orelse return error.BadValue;
    if (!F.isInstrument(fk)) return error.BadValue;
    var params: std.ArrayList(Pv) = .empty;
    for (F.specs(fk), 0..) |sp, i| try params.append(a, .{ .name = sp.name, .value = d.fx[i] });
    var zones: std.ArrayList(ZoneP) = .empty;
    for (t.zones.items) |z| if (z.device == device) {
        const m = app.project.findMedia(z.media) orelse continue;
        const base = std.fs.path.basename(m.path.slice());
        // factory samples stay generated; anything else by absolute path (no copy)
        var zp: ZoneP = .{ .pad = if (z.pad == P.no_pad) null else z.pad, .root = z.root, .lo_key = z.lo_key, .hi_key = z.hi_key, .lo_vel = z.lo_vel, .hi_vel = z.hi_vel, .rr = z.rr, .gain_db = z.gain_db, .tune = z.tune, .loop = z.loop, .loop_start = z.loop_start, .loop_end = z.loop_end, .xfade = z.xfade };
        if (std.mem.indexOf(u8, base, "-factory-")) |fi| {
            zp.sample = try std.fmt.allocPrint(a, "factory:{s}", .{base[fi + "-factory-".len .. base.len - 4]});
        } else {
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const rel = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ app.folder, m.path.slice() });
            zp.file = Io.Dir.cwd().realPathFileAlloc(app.io, rel, a) catch try a.dupe(u8, rel);
        }
        try zones.append(a, zp);
    };
    var pads: std.ArrayList(PadP) = .empty;
    for (t.pads.items) |pd| if (pd.device == device) {
        var pv: std.ArrayList(Pv) = .empty;
        for (F.pad_specs, 0..) |sp, i| if (pd.p[i] != sp.def) try pv.append(a, .{ .name = sp.name, .value = pd.p[i] });
        try pads.append(a, .{ .index = pd.index, .note = pd.note, .name = try a.dupe(u8, pd.name.slice()), .choke = pd.choke, .params = pv.items });
    };
    return .{ .kind = @tagName(d.kind), .name = name, .category = "User", .params = params.items, .zones = zones.items, .pads = pads.items };
}

pub fn presetSave(app: *App, a: std.mem.Allocator, device: core.Id, name: []const u8) ![]const u8 {
    if (name.len == 0 or name.len > 64 or std.mem.indexOfAny(u8, name, "/\\:") != null or name[0] == '.') return error.BadValue;
    const pr = try presetOf(app, a, device, name);
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const base = try userDir(app, &db);
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, pr.kind });
    try Io.Dir.cwd().createDirPath(app.io, dir);
    const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ dir, name });
    const text = try std.json.Stringify.valueAlloc(a, pr, .{ .whitespace = .indent_2 });
    try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = text });
    return path;
}

// ------------------------------------------------------------------ tests

test "factory samples: every preset sample generates, is finite and not silent" {
    const gpa = std.testing.allocator;
    for (factory) |pr| for (pr.zones) |z| {
        const nm = z.sample["factory:".len..];
        const n = genLength(nm);
        try std.testing.expect(n > 0);
        const l = try gpa.alloc(f32, n);
        defer gpa.free(l);
        const r = try gpa.alloc(f32, n);
        defer gpa.free(r);
        try std.testing.expect(genSample(nm, l, r));
        var pk: f32 = 0;
        for (l) |x| {
            try std.testing.expect(std.math.isFinite(x));
            pk = @max(pk, @abs(x));
        }
        try std.testing.expect(pk > 0.05 and pk < 1.5);
    };
    // every factory param name exists in its kind's table
    for (factory) |pr| {
        const fk = P.fxKind(kindOf(pr.kind).?).?;
        for (pr.params) |pv| {
            var ok = false;
            for (F.specs(fk)) |sp| ok = ok or std.ascii.eqlIgnoreCase(sp.name, pv.name);
            if (!ok) std.debug.print("unknown param {s} in {s}\n", .{ pv.name, pr.name });
            try std.testing.expect(ok);
        }
        for (pr.pads) |pp| for (pp.params) |pv| {
            var ok = false;
            for (F.pad_specs) |sp| ok = ok or std.ascii.eqlIgnoreCase(sp.name, pv.name);
            try std.testing.expect(ok);
        };
    }
}
