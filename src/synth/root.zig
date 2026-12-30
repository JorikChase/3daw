//! The Synth Station's engine (D194): Surge XT's open-source engine behind a small C ABI
//! (`shim/synth_shim.h`), without its GUI. `available` is false on builds without the fetched
//! source (`fetch-deps.sh`) and on the web build: `create` then returns null and nothing is linked.
//!
//! Threading: `create`, the `*Type` / `wavetable` / `route` / `seal` setup calls, `destroy` and the
//! describing calls allocate (control thread). The rest is realtime safe, one thread at a time.
const std = @import("std");
pub const available = @import("synth_build").available;

/// Frames per `block`; also 3DAW's automation grid.
pub const block = 32;

pub const Param = extern struct {
    id: c_int,
    scene: c_int,
    group: c_int,
    entry: c_int,
    valtype: c_int,
    ctrltype: c_int,
    modulatable: c_int,
    per_voice: c_int,
    can_sync: c_int,
    bipolar: c_int,
    min: f32,
    max: f32,
    def: f32,
    name: [64]u8,
    storage: [64]u8,
};

const H = opaque {};
/// Value -1..1 of a drawn LFO curve at a phase 0..1.
pub const CurveFn = *const fn (curve: *const anyopaque, phase: f64) callconv(.c) f32;
const c = struct {
    extern fn tdaw_synth_create(fs: f64) ?*H;
    extern fn tdaw_synth_destroy(s: *H) void;
    extern fn tdaw_synth_param_count() c_int;
    extern fn tdaw_synth_param(s: *H, id: c_int, out: *Param) void;
    extern fn tdaw_synth_param_text(s: *H, id: c_int, v: f32, out: [*]u8, cap: c_int) void;
    extern fn tdaw_synth_osc_type(s: *H, scene: c_int, osc: c_int, t: c_int) void;
    extern fn tdaw_synth_fx_type(s: *H, slot: c_int, t: c_int) void;
    extern fn tdaw_synth_wavetable(s: *H, scene: c_int, osc: c_int, data: [*]const f32, frames: c_int, size: c_int) bool;
    extern fn tdaw_synth_route(s: *H, slot: c_int, src: c_int, index: c_int, src_scene: c_int, dst: c_int) bool;
    extern fn tdaw_synth_seal(s: *H) void;
    extern fn tdaw_synth_curve(s: *H, scene: c_int, lfo: c_int, eval: CurveFn, curve: *const anyopaque) void;
    extern fn tdaw_synth_set(s: *H, id: c_int, v: f32) void;
    extern fn tdaw_synth_set01(s: *H, id: c_int, v: f32) void;
    extern fn tdaw_synth_sync(s: *H, id: c_int, on: bool) void;
    extern fn tdaw_synth_route_depth(s: *H, slot: c_int, d: f32) void;
    extern fn tdaw_synth_macro(s: *H, i: c_int, v: f32) void;
    extern fn tdaw_synth_mpe(s: *H, on: bool) void;
    extern fn tdaw_synth_seed(s: *H, seed: u32) void;
    extern fn tdaw_synth_note_on(s: *H, ch: c_int, key: c_int, vel: f32, id: c_int) void;
    extern fn tdaw_synth_note_off(s: *H, ch: c_int, key: c_int, vel: f32, id: c_int) void;
    extern fn tdaw_synth_expr(s: *H, kind: c_int, ch: c_int, key: c_int, id: c_int, v: f32) void;
    extern fn tdaw_synth_midi(s: *H, st: u8, a: u8, b: u8) void;
    extern fn tdaw_synth_reset(s: *H) void;
    extern fn tdaw_synth_voices(s: *const H) c_int;
    extern fn tdaw_synth_block(s: *H, ppq: f64, bpm: f64, playing: bool, l: [*]f32, r: [*]f32) void;
    extern fn tdaw_synth_source(s: *const H, scene: c_int, src: c_int) f32;
};

pub const Expr = enum(c_int) { volume = 0, pan = 1, tuning = 2, brightness = 5, pressure = 6 };

pub const Engine = struct {
    h: *H,

    /// null: the engine is not in this build, or it could not be built (out of memory).
    pub fn create(fs: f64) ?Engine {
        if (comptime !available) return null;
        return .{ .h = c.tdaw_synth_create(fs) orelse return null };
    }
    pub fn destroy(e: Engine) void {
        if (comptime available) c.tdaw_synth_destroy(e.h);
    }

    // ---- setup (control thread)
    pub fn paramCount() usize {
        return if (comptime available) @intCast(c.tdaw_synth_param_count()) else 0;
    }
    pub fn param(e: Engine, id: usize) Param {
        var o: Param = std.mem.zeroes(Param);
        if (comptime available) c.tdaw_synth_param(e.h, @intCast(id), &o);
        return o;
    }
    pub fn text(e: Engine, id: usize, v: f32, buf: []u8) []const u8 {
        if (comptime !available) return "";
        buf[0] = 0;
        c.tdaw_synth_param_text(e.h, @intCast(id), v, buf.ptr, @intCast(buf.len));
        return std.mem.sliceTo(buf, 0);
    }
    pub fn oscType(e: Engine, scene: usize, osc: usize, t: usize) void {
        if (comptime available) c.tdaw_synth_osc_type(e.h, @intCast(scene), @intCast(osc), @intCast(t));
    }
    pub fn fxType(e: Engine, slot: usize, t: usize) void {
        if (comptime available) c.tdaw_synth_fx_type(e.h, @intCast(slot), @intCast(t));
    }
    pub fn wavetable(e: Engine, scene: usize, osc: usize, data: []const f32, frames: usize) bool {
        if (comptime !available) return false;
        return c.tdaw_synth_wavetable(e.h, @intCast(scene), @intCast(osc), data.ptr, @intCast(frames), @intCast(data.len / frames));
    }
    pub fn route(e: Engine, slot: usize, src: usize, index: usize, src_scene: usize, dst: usize) bool {
        if (comptime !available) return false;
        return c.tdaw_synth_route(e.h, @intCast(slot), @intCast(src), @intCast(index), @intCast(src_scene), @intCast(dst));
    }
    pub fn seal(e: Engine) void {
        if (comptime available) c.tdaw_synth_seal(e.h);
    }

    /// LFO `lfo` (0..11), when its type is 8, plays `f(curve, phase)`. `curve` outlives the engine.
    pub fn curve(e: Engine, scene: usize, lfo: usize, f: CurveFn, ctx: *const anyopaque) void {
        if (comptime available) c.tdaw_synth_curve(e.h, @intCast(scene), @intCast(lfo), f, ctx);
    }

    // ---- realtime
    /// Engine units (floats) or the index (ints, switches).
    pub fn set(e: Engine, id: usize, v: f32) void {
        if (comptime available) c.tdaw_synth_set(e.h, @intCast(id), v);
    }
    /// 0..1 of the parameter's current range (type-dependent oscillator and effect params).
    pub fn set01(e: Engine, id: usize, v: f32) void {
        if (comptime available) c.tdaw_synth_set01(e.h, @intCast(id), v);
    }
    pub fn sync(e: Engine, id: usize, on: bool) void {
        if (comptime available) c.tdaw_synth_sync(e.h, @intCast(id), on);
    }
    pub fn routeDepth(e: Engine, slot: usize, d: f32) void {
        if (comptime available) c.tdaw_synth_route_depth(e.h, @intCast(slot), d);
    }
    pub fn macro(e: Engine, i: usize, v: f32) void {
        if (comptime available) c.tdaw_synth_macro(e.h, @intCast(i), v);
    }
    pub fn mpe(e: Engine, on: bool) void {
        if (comptime available) c.tdaw_synth_mpe(e.h, on);
    }
    pub fn seed(e: Engine, s: u32) void {
        if (comptime available) c.tdaw_synth_seed(e.h, s);
    }
    pub fn noteOn(e: Engine, ch: u4, key: i32, vel: f32, id: i32) void {
        if (comptime available) c.tdaw_synth_note_on(e.h, ch, key, vel, id);
    }
    pub fn noteOff(e: Engine, ch: u4, key: i32, vel: f32, id: i32) void {
        if (comptime available) c.tdaw_synth_note_off(e.h, ch, key, vel, id);
    }
    pub fn expr(e: Engine, kind: Expr, ch: u4, key: i32, id: i32, v: f32) void {
        if (comptime available) c.tdaw_synth_expr(e.h, @intFromEnum(kind), ch, key, id, v);
    }
    pub fn midi(e: Engine, st: u8, a: u8, b: u8) void {
        if (comptime available) c.tdaw_synth_midi(e.h, st, a, b);
    }
    /// Silence: voices, sustain, filters and effects as after `seal`.
    pub fn reset(e: Engine) void {
        if (comptime available) c.tdaw_synth_reset(e.h);
    }
    pub fn voices(e: Engine) u32 {
        return if (comptime available) @intCast(@max(0, c.tdaw_synth_voices(e.h))) else 0;
    }
    pub fn render(e: Engine, ppq: f64, bpm: f64, playing: bool, l: *[block]f32, r: *[block]f32) void {
        if (comptime available) c.tdaw_synth_block(e.h, ppq, bpm, playing, l, r);
    }
    pub fn source(e: Engine, scene: usize, src: usize) f32 {
        return if (comptime available) c.tdaw_synth_source(e.h, @intCast(scene), @intCast(src)) else 0;
    }
};

// Surge embedded resources (`tdaw_synth_resource`) live in libtdaw_synth (src/synth/resources.zig).

test "D194 engine: a note sounds at its pitch, then the voice ends" {
    if (!available) {
        try std.testing.expect(Engine.create(48_000) == null);
        return error.SkipZigTest;
    }
    const e = Engine.create(48_000).?;
    defer e.destroy();
    e.seal();
    e.noteOn(0, 69, 0.8, 1);
    var l: [block]f32 = undefined;
    var r: [block]f32 = undefined;
    var peak: f32 = 0;
    var sum: f64 = 0;
    for (0..300) |i| {
        e.render(@as(f64, @floatFromInt(i)) * 32.0 / 48_000.0 * 2.0, 120, true, &l, &r);
        for (l) |x| {
            peak = @max(peak, @abs(x));
            sum += x;
        }
    }
    try std.testing.expect(peak > 0.01 and peak < 2);
    try std.testing.expect(@abs(sum / 9600.0) < 0.05);
    try std.testing.expectEqual(@as(u32, 1), e.voices());
    e.noteOff(0, 69, 0, 1);
    for (0..3000) |_| e.render(0, 120, true, &l, &r);
    try std.testing.expectEqual(@as(u32, 0), e.voices());
}
