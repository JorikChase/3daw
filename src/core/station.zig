//! D194 Synth Station: what its parameters are. The device's `fx` values in order:
//!
//!   0 .. 765     the engine's own parameters, by engine id (`station_table.zig`, generated),
//!   766 .. 773   eight macros,
//!   774 .. 917   48 cables × (source, target, depth),
//!   918 .. 923   the wavetable of each oscillator,
//!   924 .. 947   "follow the tempo" of each LFO's rate,
//!   948 .. 963   "follow the tempo" of each effect,
//!   964          MPE.
//!
//! Saved by index: append only, never reorder. Values are real units (Hz, s, dB as the engine's
//! level curve, …) except the parameters whose meaning depends on the oscillator / effect type
//! (`isUnit`): those hold 0..1 and `dynOf` tells what they are at the moment.
//!
//! Builds without the engine have all of this too, so projects, undo and shared sessions work the
//! same; only the sound is missing.
const std = @import("std");
const fx = @import("fx.zig");
const table = @import("station_table.zig");
pub const waves = @import("station_waves.zig");
pub const presets = @import("station_presets.zig");

pub const Kind = enum { f, int, sw, unit, off };
/// How an engine value reads: lin = k × v; freq = 440 · 2^(v/12) Hz; key = MIDI key as Hz;
/// time / rate = 2^v s / Hz; vol = level, v³ in gain; span = exponential, k = the top value.
pub const Class = enum { int, pct, db, vol, st, cents, oct, hz, freq, key, time, rate, span, num };

pub const Row = struct {
    name: []const u8,
    kind: Kind,
    class: Class,
    k: f32,
    min: f32,
    max: f32,
    def: f32,
    choices: []const []const u8,
    mod: bool,
    voice: bool,
    sync: bool,
    /// 0 = whole station, 1 = scene A, 2 = scene B.
    scene: u8,
};
/// A parameter of one oscillator / effect type (`def` is 0..1; `name` empty = unused).
pub const Dyn = struct {
    name: []const u8 = "",
    kind: Kind = .off,
    class: Class = .num,
    k: f32 = 1,
    min: f32 = 0,
    max: f32 = 1,
    def: f32 = 0,
    choices: []const []const u8 = &.{},
    mod: bool = false,
    sync: bool = false,
};

pub const rows = &table.engine;
pub const osc_types = &table.osc;
pub const fx_types = &table.fx;
pub const subtypes = &table.subtypes;

pub const n_engine = table.engine.len;
pub const n_macros = 8;
pub const n_routes = 48;
pub const n_fx = 16;
pub const n_lfos = 12;
pub const macro0 = n_engine;
pub const route0 = macro0 + n_macros;
pub const wt0 = route0 + n_routes * 3;
pub const sync0 = wt0 + 6;
pub const fxsync0 = sync0 + 2 * n_lfos;
pub const mpe = fxsync0 + n_fx;
pub const n = mpe + 1;

// ---------------------------------------------------------------- where things are

pub const volume = 4;
pub const scene_active = 5;
pub const scene_mode = 6;
pub const split = 7;
pub const poly = 9;
pub const fx_bypass = 10;
pub const character = 765;
const scene_a = 219;
pub const scene_len = 273;

/// Offsets inside a scene (`at(scene, s.cutoff1)`).
pub const s = struct {
    pub const octave = 0;
    pub const pitch = 1;
    pub const portamento = 2;
    pub const osc = 3; // + 12 per oscillator: type, octave, pitch, 7 params, keytrack, retrigger
    pub const mode = 39;
    pub const fm_routing = 40;
    pub const fm_depth = 41;
    pub const drift = 42;
    pub const noise_color = 43;
    pub const volume = 45;
    pub const pan = 46;
    pub const width = 47;
    pub const send = 48; // + 0..3
    pub const mix = 52; // + 4 per source (osc 1..3, ring 1x2, ring 2x3, noise): volume, mute, solo, route
    pub const pre_gain = 76;
    pub const bend_up = 77;
    pub const bend_down = 78;
    pub const amp_gain = 79;
    pub const velocity = 80;
    pub const feedback = 81;
    pub const config = 82;
    pub const balance = 83;
    pub const highpass = 84;
    pub const shaper = 85;
    pub const drive = 86;
    pub const type1 = 87; // type, subtype, cutoff, resonance, env amount, keytrack
    pub const sub1 = 88;
    pub const cutoff1 = 89;
    pub const res1 = 90;
    pub const env1 = 91;
    pub const key1 = 92;
    pub const type2 = 93;
    pub const sub2 = 94;
    pub const cutoff2 = 95;
    pub const offset2 = 96;
    pub const res2 = 97;
    pub const link2 = 98;
    pub const env2 = 99;
    pub const key2 = 100;
    pub const amp = 101; // attack, shape, decay, shape, sustain, release, shape, mode
    pub const fenv = 109;
    pub const lfo = 117; // + 13 per LFO: type, rate, phase, amplitude, deform, trigger, unipolar, delay, attack, hold, decay, sustain, release
};
pub const lfo_len = 13;

pub fn at(scene: usize, off: usize) usize {
    return scene_a + scene * scene_len + off;
}
pub fn oscType(scene: usize, o: usize) usize {
    return at(scene, s.osc + o * 12);
}
pub fn oscParam(scene: usize, o: usize, k: usize) usize {
    return oscType(scene, o) + 3 + k;
}
pub fn fxType(slot: usize) usize {
    return 11 + slot * 13;
}
pub fn fxParam(slot: usize, k: usize) usize {
    return fxType(slot) + 1 + k;
}
pub fn lfoAt(scene: usize, l: usize, k: usize) usize {
    return at(scene, s.lfo + l * lfo_len + k);
}
pub fn routeSrc(i: usize) usize {
    return route0 + i * 3;
}
pub fn routeDst(i: usize) usize {
    return route0 + i * 3 + 1;
}
pub fn routeDepth(i: usize) usize {
    return route0 + i * 3 + 2;
}

/// Effect slots in signal order: A inserts, B inserts, sends, global (engine slot numbers).
pub const fx_order = [n_fx]u8{ 0, 1, 8, 9, 2, 3, 10, 11, 4, 5, 12, 13, 6, 7, 14, 15 };

pub fn oscAvailable(t: usize) bool {
    return t != 4 and t < osc_types.len; // audio input: no input into an instrument
}
pub fn fxAvailable(t: usize) bool {
    return t != 14 and t != 29 and t != 31 and t < fx_types.len;
}
pub fn usesWavetable(t: usize) bool {
    return t == 2 or t == 7;
}

const Where = union(enum) { osc: struct { u8, u8, u8 }, fx: struct { u8, u8 }, none };
fn where(i: usize) Where {
    if (i >= 11 and i < 219) {
        const k = (i - 11) % 13;
        if (k > 0) return .{ .fx = .{ @intCast((i - 11) / 13), @intCast(k - 1) } };
    } else if (i >= scene_a and i < character) {
        const sc = (i - scene_a) / scene_len;
        const off = (i - scene_a) % scene_len;
        if (off >= s.osc and off < s.mode) {
            const k = (off - s.osc) % 12;
            if (k >= 3 and k < 10) return .{ .osc = .{ @intCast(sc), @intCast((off - s.osc) / 12), @intCast(k - 3) } };
        }
    }
    return .none;
}

pub fn isUnit(i: usize) bool {
    return i < n_engine and rows[i].kind == .unit;
}
/// Applied while playing (types rebuild the engine; `structureKey`).
pub fn live(i: usize) bool {
    if (i >= n_engine or rows[i].kind == .off) return false;
    return !isType(i);
}
pub fn isType(i: usize) bool {
    if (i >= 11 and i < 219) return (i - 11) % 13 == 0;
    if (i >= scene_a and i < character) {
        const off = (i - scene_a) % scene_len;
        return off >= s.osc and off < s.mode and (off - s.osc) % 12 == 0;
    }
    return false;
}

pub const fx_max = fx.max_params;
const Params = [fx_max]f32;
pub fn defaults() Params {
    return fx.defaults(.station);
}

fn idx(v: f32) usize {
    return if (v > 0) @intFromFloat(@round(v)) else 0;
}

/// What a type-dependent parameter is with the current types.
pub fn dynOf(p: *const Params, i: usize) ?*const Dyn {
    return switch (where(i)) {
        .osc => |o| &osc_types[@min(idx(p[oscType(o[0], o[1])]), osc_types.len - 1)][o[2]],
        .fx => |f| &fx_types[@min(idx(p[fxType(f[0])]), fx_types.len - 1)][f[1]],
        .none => null,
    };
}

// ---------------------------------------------------------------- sources and cables

pub const Source = struct { name: []const u8, id: u8, scene: u8 = 0, index: u8 = 0 };
/// Cable sources (index = the stored value; append only).
pub const sources = [_]Source{
    .{ .name = "None", .id = 0 },
    .{ .name = "Velocity", .id = 1 },
    .{ .name = "Key", .id = 2 },
    .{ .name = "Poly Pressure", .id = 3 },
    .{ .name = "Pressure", .id = 4 },
    .{ .name = "Pitch Bend", .id = 5 },
    .{ .name = "Mod Wheel", .id = 6 },
    .{ .name = "Macro 1", .id = 7 },
    .{ .name = "Macro 2", .id = 8 },
    .{ .name = "Macro 3", .id = 9 },
    .{ .name = "Macro 4", .id = 10 },
    .{ .name = "Macro 5", .id = 11 },
    .{ .name = "Macro 6", .id = 12 },
    .{ .name = "Macro 7", .id = 13 },
    .{ .name = "Macro 8", .id = 14 },
    .{ .name = "Amp Env", .id = 15 },
    .{ .name = "Filter Env", .id = 16 },
    .{ .name = "LFO 1", .id = 17 },
    .{ .name = "LFO 2", .id = 18 },
    .{ .name = "LFO 3", .id = 19 },
    .{ .name = "LFO 4", .id = 20 },
    .{ .name = "LFO 5", .id = 21 },
    .{ .name = "LFO 6", .id = 22 },
    .{ .name = "Scene LFO 1", .id = 23 },
    .{ .name = "Scene LFO 2", .id = 24 },
    .{ .name = "Scene LFO 3", .id = 25 },
    .{ .name = "Scene LFO 4", .id = 26 },
    .{ .name = "Scene LFO 5", .id = 27 },
    .{ .name = "Scene LFO 6", .id = 28 },
    .{ .name = "Brightness", .id = 29 },
    .{ .name = "Release Velocity", .id = 30 },
    .{ .name = "Random ±", .id = 31 },
    .{ .name = "Random", .id = 32 },
    .{ .name = "Alternate ±", .id = 33 },
    .{ .name = "Alternate", .id = 34 },
    .{ .name = "Breath", .id = 35 },
    .{ .name = "Expression", .id = 36 },
    .{ .name = "Sustain Pedal", .id = 37 },
    .{ .name = "Lowest Key", .id = 38 },
    .{ .name = "Highest Key", .id = 39 },
    .{ .name = "Latest Key", .id = 40 },
    .{ .name = "Scene LFO 1 (B)", .id = 23, .scene = 1 },
    .{ .name = "Scene LFO 2 (B)", .id = 24, .scene = 1 },
    .{ .name = "Scene LFO 3 (B)", .id = 25, .scene = 1 },
    .{ .name = "Scene LFO 4 (B)", .id = 26, .scene = 1 },
    .{ .name = "Scene LFO 5 (B)", .id = 27, .scene = 1 },
    .{ .name = "Scene LFO 6 (B)", .id = 28, .scene = 1 },
};
pub const src_macro1 = 7;
pub const src_amp = 15;
pub const src_filter = 16;
pub const src_lfo1 = 17;
pub const src_scene_lfo1 = 23;

fn perScene(id: u8) bool { // one signal for all notes
    return (id >= 4 and id <= 14) or (id >= 23 and id <= 28) or (id >= 35 and id <= 40);
}

/// Can `src` (index into `sources`) move engine parameter `dst`?
pub fn canRoute(p: *const Params, src: usize, dst: usize) bool {
    if (src == 0 or src >= sources.len or dst >= n_engine) return false;
    const id = sources[src].id;
    const r = &rows[dst];
    if (dynOf(p, dst)) |d| {
        if (!d.mod) return false;
    } else if (!r.mod) return false;
    if (!r.voice and !perScene(id)) return false;
    if (r.scene > 0) {
        const off = (dst - scene_a) % scene_len;
        if (off == s.pitch and id == 2) return false;
        if (off >= s.lfo) {
            const l = (off - s.lfo) / lfo_len;
            if (id == 17 + l) return false;
            if (l >= 6 and !perScene(id)) return false;
        }
        if (off >= s.amp and off < s.lfo and (id == 15 or id == 16)) return false;
    }
    return true;
}

pub const Cable = struct { src: Source, src_i: u8, dst: usize, depth: f32 };
/// Cable `i`, or null when it is empty or cannot connect.
pub fn routeOf(p: *const Params, i: usize) ?Cable {
    const si = idx(p[routeSrc(i)]);
    const di = idx(p[routeDst(i)]);
    if (si == 0 or si >= sources.len or di == 0 or di > n_engine) return null;
    if (!canRoute(p, si, di - 1)) return null;
    return .{ .src = sources[si], .src_i = @intCast(si), .dst = di - 1, .depth = p[routeDepth(i)] };
}
/// The cable from `src` to `dst`, if there is one.
pub fn findRoute(p: *const Params, src: usize, dst: usize) ?usize {
    for (0..n_routes) |i| if (idx(p[routeSrc(i)]) == src and idx(p[routeDst(i)]) == dst + 1) return i;
    return null;
}
pub fn freeRoute(p: *const Params) ?usize {
    for (0..n_routes) |i| if (idx(p[routeSrc(i)]) == 0 or idx(p[routeDst(i)]) == 0) return i;
    return null;
}

/// Everything that needs a newly built engine, hashed.
pub fn structureKey(p: *const Params) u64 {
    var h = std.hash.Wyhash.init(0x57A7);
    for (0..2) |sc| for (0..3) |o| {
        const t = idx(p[oscType(sc, o)]);
        h.update(&.{ @intCast(t & 255), if (usesWavetable(t)) @intCast(idx(p[wt0 + sc * 3 + o]) & 255) else 0 });
    };
    for (0..n_fx) |k| h.update(&.{@intCast(idx(p[fxType(k)]) & 255)});
    for (0..n_routes) |i| if (routeOf(p, i)) |r| {
        h.update(std.mem.asBytes(&[4]u32{ @intCast(i), r.src_i, @intCast(r.dst), 1 }));
    };
    return h.final();
}

// ---------------------------------------------------------------- tempo sync

/// Note lengths in quarter notes, long to short.
pub const Note = struct { name: []const u8, beats: f32 };
pub const notes = [_]Note{
    .{ .name = "8 bars", .beats = 32 },  .{ .name = "4 bars", .beats = 16 }, .{ .name = "2 bars", .beats = 8 },
    .{ .name = "1 bar", .beats = 4 },    .{ .name = "1/2 D", .beats = 3 },   .{ .name = "1/2", .beats = 2 },
    .{ .name = "1/4 D", .beats = 1.5 },  .{ .name = "1/2 T", .beats = 4.0 / 3.0 }, .{ .name = "1/4", .beats = 1 },
    .{ .name = "1/8 D", .beats = 0.75 }, .{ .name = "1/4 T", .beats = 2.0 / 3.0 }, .{ .name = "1/8", .beats = 0.5 },
    .{ .name = "1/16 D", .beats = 0.375 }, .{ .name = "1/8 T", .beats = 1.0 / 3.0 }, .{ .name = "1/16", .beats = 0.25 },
    .{ .name = "1/16 T", .beats = 1.0 / 6.0 }, .{ .name = "1/32", .beats = 0.125 }, .{ .name = "1/64", .beats = 0.0625 },
};
fn nearestNote(beats: f32) *const Note {
    var best: usize = 0;
    var d: f32 = std.math.floatMax(f32);
    for (notes, 0..) |nt, i| {
        const e = @abs(@log2(nt.beats / @max(beats, 1e-6)));
        if (e < d) {
            d = e;
            best = i;
        }
    }
    return &notes[best];
}

/// The parameters switched by sync param `i`.
pub const Synced = struct { ids: [12]u16 = undefined, len: usize = 0 };
pub fn syncedBy(p: *const Params, i: usize) Synced {
    var o: Synced = .{};
    if (i >= sync0 and i < fxsync0) {
        o.ids[0] = @intCast(lfoAt((i - sync0) / n_lfos, (i - sync0) % n_lfos, 1));
        o.len = 1;
    } else if (i >= fxsync0 and i < mpe) for (0..12) |k| {
        const id = fxParam(i - fxsync0, k);
        if (dynOf(p, id).?.sync) {
            o.ids[o.len] = @intCast(id);
            o.len += 1;
        }
    };
    return o;
}
/// Does parameter `i` follow the tempo now?
pub fn isSynced(p: *const Params, i: usize) bool {
    switch (where(i)) {
        .fx => |f| return p[fxsync0 + f[0]] >= 0.5 and dynOf(p, i).?.sync,
        .osc => return false,
        .none => {},
    }
    if (i < at(0, s.lfo) or i >= character) return false;
    const off = (i - scene_a) % scene_len;
    if (off < s.lfo or (off - s.lfo) % lfo_len != 1) return false;
    return p[sync0 + (i - scene_a) / scene_len * n_lfos + (off - s.lfo) / lfo_len] >= 0.5;
}

// ---------------------------------------------------------------- values

/// The type of an LFO (`lfoAt(scene, l, 0)`).
pub fn isLfoType(i: usize) bool {
    if (i < scene_a or i >= scene_a + 2 * scene_len) return false;
    const off = (i - scene_a) % scene_len;
    return off >= s.lfo and off < s.lfo + n_lfos * lfo_len and (off - s.lfo) % lfo_len == 0;
}

/// The value handed to the engine for parameter `i` holding `v`.
pub fn engineValue(p: *const Params, i: usize, v: f32) f32 {
    const r = &rows[i];
    if (isLfoType(i) and v == 7) return 8; // "Steps" is a drawn curve too (station_curves.zig)
    if (dynOf(p, i)) |d| {
        const x = d.min + std.math.clamp(v, 0, 1) * (d.max - d.min);
        if (d.kind == .f and isSynced(p, i)) return syncedValue(d.class, x);
        return if (d.kind == .f) x else @round(x);
    }
    const x = switch (r.class) {
        .freq => if (r.kind == .f) 12 * @log2(@max(v, 1e-3) / 440) else v,
        .time, .rate => @log2(@max(v, 1e-5)),
        else => v,
    };
    return if (isSynced(p, i)) syncedValue(r.class, x) else x;
}
/// At 120 BPM the engine's synced times are seconds: a quarter note is 0.5 s.
fn syncedValue(c: Class, x: f32) f32 {
    return switch (c) {
        .rate => @log2(2 / nearestNote(2 / std.math.exp2(x)).beats),
        .time => @log2(nearestNote(std.math.exp2(x) * 2).beats / 2),
        else => x,
    };
}

/// Display text of parameter `i` at `v` ("1.20 kHz", "1/8 D", "Lowpass 24 dB").
pub fn text(p: *const Params, i: usize, v: f32, buf: []u8) []const u8 {
    if (i >= n) return "";
    if (i >= n_engine) {
        if (i >= macro0 and i < route0) return print(buf, "{d:.0} %", .{v * 100});
        return fx.formatSpec(specs[i], v, buf);
    }
    const r = &rows[i];
    if (dynOf(p, i)) |d| {
        if (d.kind == .off) return "";
        const x = engineValue(p, i, v);
        if (d.kind != .f) {
            const k: usize = @intFromFloat(@max(0, x - d.min));
            if (k < d.choices.len) return d.choices[k];
            if (d.kind == .sw) return if (x >= 0.5) "On" else "Off";
            return print(buf, "{d:.0}", .{x});
        }
        return classText(d.class, d.k, d.min, d.max, x, isSynced(p, i), buf);
    }
    if (r.kind != .f) {
        if (subtypesAt(p, i)) |l| {
            const k = idx(v);
            return if (k < l.len) l[k] else if (l.len == 0) "–" else l[l.len - 1];
        }
        if (i == split or i == at(0, 44) or i == at(1, 44)) {
            const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
            const k: i32 = @intFromFloat(v);
            return print(buf, "{s}{d}", .{ names[@intCast(@mod(k, 12))], @divFloor(k, 12) - 2 });
        }
        return fx.formatSpec(specs[i], v, buf);
    }
    return classText(r.class, r.k, r.min, r.max, engineValue(p, i, v), isSynced(p, i), buf);
}

fn print(buf: []u8, comptime f: []const u8, a: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, a) catch "";
}
fn classText(c: Class, k: f32, lo: f32, hi: f32, x: f32, synced: bool, buf: []u8) []const u8 {
    switch (c) {
        .pct => return print(buf, "{d:.0} %", .{x * k * 100}),
        .db => return print(buf, "{d:.1} dB", .{x * k}),
        .vol => return if (x <= 0.001) "−∞ dB" else print(buf, "{d:.1} dB", .{60 * std.math.log10(x)}),
        .st => return print(buf, "{d:.2} st", .{x * k}),
        .cents => return print(buf, "{d:.1} ct", .{x * k}),
        .oct => return print(buf, "{d:.2} oct", .{x * k}),
        .hz => return hz(x * k, buf),
        .freq => return hz(440 * std.math.exp2(x / 12), buf),
        .key => return hz(440 * std.math.exp2((x - 69) / 12), buf),
        .rate => return if (synced) nearestNote(2 / std.math.exp2(x)).name else hz(std.math.exp2(x), buf),
        .time => return if (synced) nearestNote(std.math.exp2(x) * 2).name else if (x <= lo + 0.001) "0 ms" else secs(std.math.exp2(x), buf),
        .span => {
            const u = (x - lo) / @max(1e-9, hi - lo); // two decades below k at most: the engine's own text is not linear
            return print(buf, "{d:.0} %", .{u * 100});
        },
        .int => return print(buf, "{d:.0}", .{x}),
        .num => return print(buf, "{d:.2}", .{x * k}),
    }
}
fn hz(f: f32, buf: []u8) []const u8 {
    if (@abs(f) >= 1000) return print(buf, "{d:.2} kHz", .{f / 1000});
    if (@abs(f) >= 100) return print(buf, "{d:.0} Hz", .{f});
    return if (@abs(f) >= 10) print(buf, "{d:.1} Hz", .{f}) else print(buf, "{d:.2} Hz", .{f});
}
fn secs(t: f32, buf: []u8) []const u8 {
    if (t < 0.1) return print(buf, "{d:.1} ms", .{t * 1000});
    return if (t < 1) print(buf, "{d:.0} ms", .{t * 1000}) else print(buf, "{d:.2} s", .{t});
}

/// The filter subtype names when `i` is a subtype parameter.
pub fn subtypesAt(p: *const Params, i: usize) ?[]const []const u8 {
    if (i < scene_a or i >= character) return null;
    const off = (i - scene_a) % scene_len;
    if (off != s.sub1 and off != s.sub2) return null;
    return subtypes[@min(idx(p[i - 1]), subtypes.len - 1)];
}

/// The choices of parameter `i` with the current types (empty = a continuous or plain number).
pub fn choicesOf(p: *const Params, i: usize) []const []const u8 {
    if (dynOf(p, i)) |d| return d.choices;
    if (subtypesAt(p, i)) |l| return l;
    return specs[i].choices;
}
/// Its name with the current types: "Unison Detune", not "Param 6".
pub fn nameOf(p: *const Params, i: usize) []const u8 {
    if (dynOf(p, i)) |d| return d.name;
    return if (i < n) specs[i].name else "";
}

/// A full name, for places that show one parameter alone (automation lanes, menus):
/// "A Osc 1 Unison Detune", "Send 1 Delay Feedback", "LFO 1 > A Filter 1 Cutoff".
pub fn label(p: *const Params, i: usize, buf: []u8) []const u8 {
    if (i >= n) return "?";
    const full = specs[i].name;
    if (i >= route0 and i < wt0) {
        const r = routeOf(p, (i - route0) / 3) orelse return full;
        if ((i - route0) % 3 != 2) return full;
        var b: [64]u8 = undefined;
        return print(buf, "{s} > {s}", .{ r.src.name, label(p, r.dst, &b) });
    }
    const d = dynOf(p, i) orelse return full;
    if (d.kind == .off) return full;
    switch (where(i)) {
        .osc => return print(buf, "{s} {s}", .{ full[0..std.mem.indexOf(u8, full, " Param").?], d.name }),
        .fx => |f| {
            const ty = fxType(f[0]);
            return print(buf, "{s} {s} {s}", .{ full[0..std.mem.indexOf(u8, full, " Param").?], rows[ty].choices[@min(idx(p[ty]), rows[ty].choices.len - 1)], d.name });
        },
        .none => return full,
    }
}

/// Is scene `sc` heard?
pub fn sceneOn(p: *const Params, sc: usize) bool {
    return idx(p[scene_mode]) != 0 or idx(p[scene_active]) == sc;
}
/// Does anything use source `id` (engine id) of scene `sc`?
pub fn sourceUsed(p: *const Params, id: u8, sc: usize) bool {
    for (0..n_routes) |i| if (routeOf(p, i)) |r| {
        if (r.src.id != id) continue;
        const ds = rows[r.dst].scene;
        if (ds == 0 or ds == sc + 1) return true;
    };
    return false;
}
/// Does parameter `i` matter for the sound as it is now? The short lists (automation menu, MCP)
/// show these; the rest is one click further.
pub fn inUse(p: *const Params, i: usize) bool {
    if (i >= n) return false;
    if (i >= n_engine) {
        if (i < route0) return true;
        if (i < wt0) return (i - route0) % 3 == 2 and routeOf(p, (i - route0) / 3) != null;
        if (i < sync0) return usesWavetable(idx(p[oscType((i - wt0) / 3, (i - wt0) % 3)]));
        return p[i] != specs[i].def;
    }
    if (rows[i].kind == .off) return false;
    if (i < scene_a) {
        if (i < 11) return i == volume or p[i] != specs[i].def;
        const k = (i - 11) % 13;
        if (k == 0) return p[i] != 0;
        return dynOf(p, i).?.kind != .off;
    }
    if (i == character) return p[i] != specs[i].def;
    const sc = (i - scene_a) / scene_len;
    if (!sceneOn(p, sc)) return false;
    const off = (i - scene_a) % scene_len;
    switch (where(i)) {
        .osc => |o| return p[at(sc, s.mix + 4 * @as(usize, o[1]) + 1)] < 0.5 and dynOf(p, i).?.kind != .off,
        else => {},
    }
    if (off >= s.osc and off < s.mode) return p[at(sc, s.mix + 4 * ((off - s.osc) / 12) + 1)] < 0.5 and (off - s.osc) % 12 < 3;
    if (off >= s.mix and off < s.pre_gain) return (off - s.mix) % 4 == 0 and p[i + 1] < 0.5;
    if (off >= s.cutoff1 and off <= s.key1) return p[at(sc, s.type1)] != 0;
    if (off >= s.cutoff2 and off <= s.key2) return p[at(sc, s.type2)] != 0 and off != s.offset2 and off != s.link2;
    if (off >= s.amp and off < s.fenv) return (off - s.amp) % 8 != 1 and (off - s.amp) % 8 != 3 and off - s.amp < 6;
    if (off >= s.fenv and off < s.lfo) {
        const on = (p[at(sc, s.type1)] != 0 and p[at(sc, s.env1)] != 0) or (p[at(sc, s.type2)] != 0 and p[at(sc, s.env2)] != 0) or sourceUsed(p, 16, sc);
        const k = off - s.fenv;
        return on and (k == 0 or k == 2 or k == 4 or k == 5);
    }
    if (off >= s.lfo) {
        const l = (off - s.lfo) / lfo_len;
        return sourceUsed(p, @intCast(17 + l), sc) and (off - s.lfo) % lfo_len < 5;
    }
    return switch (off) {
        s.octave, s.pitch, s.volume, s.pan, s.width => true,
        else => p[i] != specs[i].def,
    };
}

/// Follow-up of an edit of parameter `i` (part of the same undo step): a new oscillator or effect
/// type starts at its own values, a filter type at its first subtype.
pub fn edited(p: *Params, i: usize, before: f32) void {
    if (i >= n or p[i] == before) return;
    if (isType(i)) {
        if (i < scene_a) {
            if (!fxAvailable(idx(p[i]))) p[i] = 0;
            for (0..12) |k| p[i + 1 + k] = fx_types[idx(p[i])][k].def;
        } else {
            if (!oscAvailable(idx(p[i]))) p[i] = before;
            for (0..7) |k| p[i + 3 + k] = osc_types[idx(p[i])][k].def;
        }
    } else if (i >= scene_a and i < character) {
        const off = (i - scene_a) % scene_len;
        if (off == s.type1 or off == s.type2) p[i + 1] = 0;
    }
}

pub const Set = struct { i: u16, v: f32 };
/// The edits that turn `cur` into `want`, in the order that lands exactly there (a type resets what
/// depends on it, so types come first and their followers after).
pub fn diff(cur: *const Params, want: *const Params, out: *[n]Set) []Set {
    // a value that a type change resets may equal the wanted one before the change and not after:
    // the loop looks at the state as it will be then, types always precede what they reset
    var sim = cur.*;
    var k: usize = 0;
    for (0..n) |i| if (sim[i] != want[i]) {
        const before = sim[i];
        sim[i] = want[i];
        edited(&sim, i, before);
        out[k] = .{ .i = @intCast(i), .v = want[i] };
        k += 1;
    };
    return out[0..k];
}

// ---------------------------------------------------------------- specs

fn hzOf(v: f32) f32 {
    return 440 * std.math.exp2(v / 12);
}

pub const specs: [n]fx.Spec = blk: {
    @setEvalBranchQuota(2_000_000);
    var o: [n]fx.Spec = undefined;
    for (table.engine, 0..) |r, i| {
        o[i] = .{ .name = r.name, .min = r.min, .max = r.max, .def = r.def };
        const q = &o[i];
        switch (r.kind) {
            .off => {
                q.* = .{ .name = r.name, .min = 0, .max = 1, .def = 0, .scale = .toggle, .automatable = false };
            },
            .unit => q.unit = "%",
            .sw => q.scale = .toggle,
            .int => if (r.choices.len > 0) {
                q.scale = .choice;
                q.choices = r.choices;
            } else {
                q.scale = .step;
            },
            .f => switch (r.class) {
                .freq => {
                    q.scale = .log;
                    q.unit = "Hz";
                    q.min = hzOf(r.min);
                    q.max = hzOf(r.max);
                    q.def = hzOf(r.def);
                },
                .time, .rate => {
                    q.scale = .log;
                    q.unit = if (r.class == .time) "s" else "Hz";
                    q.min = std.math.exp2(r.min);
                    q.max = std.math.exp2(r.max);
                    q.def = std.math.exp2(r.def);
                },
                .pct => q.unit = "%",
                .db => q.unit = "dB",
                .vol => q.unit = "vol",
                .st => q.unit = "st",
                else => {},
            },
        }
        if (isTypeAt(i)) q.automatable = false;
    }
    // a start sound: one saw through an open low-pass, the other sources muted but ready
    for (0..2) |sc| {
        for (0..3) |k| {
            const t = oscType(sc, k);
            o[t].def = 8;
            for (0..7) |j| o[t + 3 + j].def = table.osc[8][j].def;
        }
        for (1..6) |k| o[at(sc, s.mix + k * 4 + 1)].def = 1;
        for ([_]usize{ s.type1, s.type2 }) |t| o[at(sc, t)].def = 2;
        for ([_]usize{ s.cutoff1, s.cutoff2 }) |t| o[at(sc, t)].def = 20_000;
        o[at(sc, s.type2)].def = 0;
    }
    o[poly].def = 32;
    for (0..n_macros) |i| o[macro0 + i] = .{ .name = std.fmt.comptimePrint("Macro {d}", .{i + 1}), .unit = "%", .min = 0, .max = 1, .def = 0 };
    var src: [sources.len][]const u8 = undefined;
    for (sources, 0..) |x, i| src[i] = x.name;
    var dst: [n_engine + 1][]const u8 = undefined;
    dst[0] = "None";
    for (table.engine, 0..) |r, i| dst[i + 1] = r.name;
    const src_names = src;
    const dst_names = dst;
    for (0..n_routes) |i| {
        o[routeSrc(i)] = .{ .name = std.fmt.comptimePrint("Cable {d} Source", .{i + 1}), .min = 0, .max = sources.len - 1, .def = 0, .scale = .choice, .choices = &src_names, .automatable = false };
        o[routeDst(i)] = .{ .name = std.fmt.comptimePrint("Cable {d} Target", .{i + 1}), .min = 0, .max = n_engine, .def = 0, .scale = .choice, .choices = &dst_names, .automatable = false };
        o[routeDepth(i)] = .{ .name = std.fmt.comptimePrint("Cable {d} Depth", .{i + 1}), .unit = "%", .min = -1, .max = 1, .def = 0 };
    }
    for (0..6) |i| o[wt0 + i] = .{ .name = std.fmt.comptimePrint("{s} Osc {d} Wavetable", .{ if (i < 3) "A" else "B", i % 3 + 1 }), .min = 0, .max = waves.names.len - 1, .def = 0, .scale = .choice, .choices = &waves.names, .automatable = false };
    for (0..2 * n_lfos) |i| o[sync0 + i] = .{ .name = std.fmt.comptimePrint("{s} {s}LFO {d} Sync", .{ if (i < n_lfos) "A" else "B", if (i % n_lfos < 6) "" else "Scene ", i % 6 + 1 }), .min = 0, .max = 1, .def = 0, .scale = .toggle, .automatable = false };
    for (0..n_fx) |i| {
        const nm = table.engine[11 + i * 13].name;
        o[fxsync0 + i] = .{ .name = nm[0 .. nm.len - 4] ++ "Sync", .min = 0, .max = 1, .def = 0, .scale = .toggle, .automatable = false };
    }
    o[mpe] = .{ .name = "MPE", .min = 0, .max = 1, .def = 0, .scale = .toggle, .automatable = false };
    break :blk o;
};
fn isTypeAt(comptime i: usize) bool {
    return isType(i);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test {
    _ = presets;
}

test "station: offsets point at the engine parameters they name" {
    const want = .{
        .{ s.octave, "A Octave" },         .{ s.portamento, "A Portamento" },    .{ s.osc, "A Osc 1 Type" },
        .{ s.osc + 12, "A Osc 2 Type" },   .{ s.mode, "A Play Mode" },           .{ s.fm_depth, "A FM Depth" },
        .{ s.drift, "A Osc Drift" },       .{ s.volume, "A Volume" },            .{ s.width, "A Width" },
        .{ s.send, "A Send FX 1 Level" },  .{ s.mix + 1, "A Osc 1 Mute" },       .{ s.mix + 20, "A Noise Volume" },
        .{ s.pre_gain, "A Pre-Filter Gain" }, .{ s.bend_up, "A Pitch Bend Up Range" }, .{ s.feedback, "A Feedback" },
        .{ s.highpass, "A Highpass" },     .{ s.shaper, "A Waveshaper Type" },   .{ s.cutoff1, "A Filter 1 Cutoff" },
        .{ s.cutoff2, "A Filter 2 Cutoff" }, .{ s.offset2, "A Filter 2 Offset Mode" }, .{ s.key2, "A Filter 2 Keytrack" },
        .{ s.amp, "A Amp Env Attack" },    .{ s.amp + 7, "A Amp Env Mode" },     .{ s.fenv + 4, "A Filter Env Sustain" },
        .{ s.lfo + 1, "A LFO 1 Rate" },    .{ s.lfo + 6 * 13 + 12, "A Scene LFO 1 Release" },
    };
    inline for (want) |w| try testing.expectEqualStrings(w[1], specs[at(0, w[0])].name);
    try testing.expectEqualStrings("B LFO 1 Rate", specs[lfoAt(1, 0, 1)].name);
    try testing.expectEqualStrings("Global 4 Param 12", specs[fxParam(15, 11)].name);
    try testing.expectEqualStrings("Character", specs[character].name);
    try testing.expectEqualStrings("Volume", specs[volume].name);
    try testing.expect(n <= fx.max_params);
}

test "station: engine values, sync and text" {
    var p = fx.defaults(.station);
    var b: [32]u8 = undefined;
    const cut = at(0, s.cutoff1);
    try testing.expectApproxEqAbs(@as(f32, 12), engineValue(&p, cut, 880), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1), engineValue(&p, lfoAt(0, 0, 1), 2), 1e-4);
    try testing.expectEqualStrings("880 Hz", text(&p, cut, 880, &b));
    p[sync0] = 1;
    try testing.expect(isSynced(&p, lfoAt(0, 0, 1)) and !isSynced(&p, lfoAt(0, 1, 1)));
    try testing.expectEqualStrings("1/4", text(&p, lfoAt(0, 0, 1), 2.1, &b));
    try testing.expectApproxEqAbs(@as(f32, 1), engineValue(&p, lfoAt(0, 0, 1), 2.1), 1e-4);
    // type change: the new type's own values; an unavailable type is refused
    const t = fxType(4);
    p[t] = 1;
    edited(&p, t, 0);
    try testing.expectEqual(fx_types[1][10].def, p[t + 11]);
    try testing.expectEqualStrings("Feedback", nameOf(&p, fxParam(4, 2)));
    p[fxsync0 + 4] = 1;
    try testing.expect(syncedBy(&p, fxsync0 + 4).len == 3);
    p[t] = 14;
    edited(&p, t, 1);
    try testing.expectEqual(@as(f32, 0), p[t]);
}

test "station: names and the short list follow the sound" {
    var p = fx.defaults(.station);
    var b: [96]u8 = undefined;
    try testing.expectEqualStrings("A Osc 1 Unison Detune", label(&p, oscParam(0, 0, 5), &b));
    var few: usize = 0;
    for (0..n) |i| few += @intFromBool(inUse(&p, i));
    try testing.expect(few > 25 and few < 60);
    const t = fxType(4);
    p[t] = 1;
    edited(&p, t, 0);
    try testing.expectEqualStrings("Send 1 Delay Feedback", label(&p, fxParam(4, 2), &b));
    p[routeSrc(0)] = src_lfo1;
    p[routeDst(0)] = @floatFromInt(at(0, s.cutoff1) + 1);
    try testing.expectEqualStrings("LFO 1 > A Filter 1 Cutoff", label(&p, routeDepth(0), &b));
    try testing.expect(inUse(&p, lfoAt(0, 0, 1)) and !inUse(&p, lfoAt(0, 1, 1)) and !inUse(&p, oscType(1, 0)));
}

test "station: cables — what may connect, and the structure key" {
    var p = fx.defaults(.station);
    const cut = at(0, s.cutoff1);
    try testing.expect(canRoute(&p, src_lfo1, cut));
    try testing.expect(!canRoute(&p, src_lfo1, lfoAt(0, 0, 1))); // itself
    try testing.expect(!canRoute(&p, src_lfo1, volume)); // a voice's LFO on the whole station
    try testing.expect(canRoute(&p, src_scene_lfo1, volume));
    try testing.expect(!canRoute(&p, src_amp, at(0, s.fenv)));
    try testing.expect(!canRoute(&p, src_lfo1, oscType(0, 0)));
    const k0 = structureKey(&p);
    p[cut] = 500;
    p[macro0] = 1;
    try testing.expectEqual(k0, structureKey(&p));
    p[routeSrc(3)] = src_lfo1;
    p[routeDst(3)] = @floatFromInt(cut + 1);
    const k1 = structureKey(&p);
    try testing.expect(k1 != k0);
    p[routeDepth(3)] = 0.5;
    try testing.expectEqual(k1, structureKey(&p));
    try testing.expectEqual(@as(?usize, 3), findRoute(&p, src_lfo1, cut));
    try testing.expectEqual(@as(?usize, 0), freeRoute(&p));
}
