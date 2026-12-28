//! D194: the Synth Station's own sounds. Every preset is a list of edits on the start sound, made for
//! 3DAW (nothing comes from the engine's factory library). `zig build test-engine` renders each one and
//! checks level, DC and clipping (engine/station_presets_test.zig), so add new ones there with no more
//! than a row here. Macro 1 opens the sound, macro 2 moves it, macro 3 roughens it, macro 4 adds space.
const std = @import("std");
const S = @import("station.zig");
const s = S.s;
const Set = S.Set;

pub const Cat = enum {
    bass,
    lead,
    pad,
    keys,
    pluck,
    drums,
    texture,
    fx,
    pub fn label(c: Cat) []const u8 {
        return switch (c) {
            .bass => "Bass",
            .lead => "Lead",
            .pad => "Pad",
            .keys => "Keys",
            .pluck => "Pluck",
            .drums => "Drums",
            .texture => "Texture",
            .fx => "FX",
        };
    }
};
pub const Preset = struct {
    name: []const u8,
    cat: Cat,
    /// The key that shows it best (quick preview, level test).
    key: u8 = 60,
    /// Amp Gain in dB: brings the preset to the common loudness (the level test prints it).
    gain: f32 = 0,
    sets: []const Set,

    /// All parameters of the preset.
    pub fn params(p: *const Preset, out: *[S.fx_max]f32) void {
        out.* = S.defaults();
        out[S.at(0, s.amp_gain)] = p.gain;
        for (p.sets) |x| {
            const b = out[x.i];
            out[x.i] = x.v;
            S.edited(out, x.i, b);
        }
    }
};

// ---------------------------------------------------------------- words the list is written in

fn flat(comptime parts: anytype) []const Set {
    comptime {
        @setEvalBranchQuota(100_000);
        var o: []const Set = &.{};
        for (parts) |x| o = o ++ (if (@TypeOf(x) == Set) &[1]Set{x} else x);
        return o;
    }
}
fn set(comptime i: usize, comptime v: f32) Set {
    return .{ .i = i, .v = v };
}
/// Scene A parameter.
fn a(comptime off: usize, comptime v: f32) Set {
    return set(S.at(0, off), v);
}
const Kv = struct { usize, f32 };
const classic = 0;
const sine = 1;
const table = 2;
const shnoise = 3;
const fm3 = 5;
const fm2 = 6;
const window = 7;
const modern = 8;
const string = 9;
const twist = 10;
const alias = 11;
/// Oscillator `i`: type, octave, level (0..1, cubed in gain) and its own parameters (0..1).
fn osc(comptime i: usize, comptime ty: f32, comptime oct: f32, comptime level: f32, comptime kv: []const Kv) []const Set {
    comptime {
        var o: []const Set = &.{ set(S.oscType(0, i), ty), a(s.osc + 12 * i + 1, oct), a(s.mix + 4 * i, level), a(s.mix + 4 * i + 1, 0) };
        for (kv) |x| o = o ++ &[1]Set{set(S.oscParam(0, i, x[0]), x[1])};
        return o;
    }
}
fn uni(comptime i: usize, comptime voices: f32, comptime ct: f32) []const Set {
    return comptime &.{ set(S.oscParam(0, i, 5), ct / 100), set(S.oscParam(0, i, 6), (voices - 1) / 15) };
}
fn tab(comptime i: usize, comptime t: f32) Set {
    return set(S.wt0 + i, t);
}
fn noise(comptime level: f32, comptime color: f32) []const Set {
    return comptime &.{ a(s.mix + 20, level), a(s.mix + 21, 0), a(s.noise_color, color) };
}
fn env(comptime at: f32, comptime d: f32, comptime su: f32, comptime r: f32) []const Set {
    return comptime &.{ a(s.amp, at), a(s.amp + 2, d), a(s.amp + 4, su), a(s.amp + 5, r) };
}
fn fenv(comptime at: f32, comptime d: f32, comptime su: f32, comptime r: f32) []const Set {
    return comptime &.{ a(s.fenv, at), a(s.fenv + 2, d), a(s.fenv + 4, su), a(s.fenv + 5, r) };
}
/// Filter 1: type (engine list), subtype, cutoff, resonance, envelope amount (st), keytrack.
fn filt(comptime ty: f32, comptime sub: f32, comptime hz: f32, comptime res: f32, comptime amt: f32, comptime key: f32) []const Set {
    return comptime &.{ a(s.type1, ty), a(s.sub1, sub), a(s.cutoff1, hz), a(s.res1, res), a(s.env1, amt), a(s.key1, key) };
}
const lp12 = 1;
const lp24 = 2;
const hp12 = 4;
const bp12 = 6;
const comb = 8;
const ladder = 10;
const ob = 12;
const k35 = 13;
const diode = 15;
const tripole = 33;
fn shaper(comptime ty: f32, comptime db: f32) []const Set {
    return comptime &.{ a(s.shaper, ty), a(s.drive, db) };
}
/// Voice LFO `l`: shape (0 sine, 1 triangle, 2 square, 3 saw, 4 noise, 5 S&H, 6 envelope), rate in Hz.
fn lfo(comptime l: usize, comptime ty: f32, comptime hz: f32) []const Set {
    return comptime &.{ set(S.lfoAt(0, l, 0), ty), set(S.lfoAt(0, l, 1), hz) };
}
/// Cable `n` from a source (index into `S.sources`) to a target.
fn cable(comptime n: usize, comptime src: f32, comptime dst: usize, comptime depth: f32) []const Set {
    return comptime &.{ set(S.routeSrc(n), src), set(S.routeDst(n), dst + 1), set(S.routeDepth(n), depth) };
}
fn acable(comptime n: usize, comptime src: f32, comptime off: usize, comptime depth: f32) []const Set {
    return cable(n, src, S.at(0, off), depth);
}
const vel = 1;
const wheel = 6;
const m1 = 7;
const m2 = 8;
const m3 = 9;
const m4 = 10;
const aenv = 15;
const fenv_ = 16;
const l1 = 17;
const l2 = 18;
const l3 = 19;
const rnd = 31;

fn nf(comptime hz: f32) f32 { // a frequency in an effect
    return (12 * @log2(hz / 440.0) + 60) / 130;
}
fn nt(comptime sec: f32) f32 { // a delay time
    return (@log2(sec) + 8) / 13;
}
fn nr(comptime hz: f32) f32 { // an effect's LFO rate
    return (@log2(hz) + 7) / 16;
}
fn fx(comptime slot: usize, comptime ty: f32, comptime kv: []const Kv) []const Set {
    comptime {
        var o: []const Set = &.{set(S.fxType(slot), ty)};
        for (kv) |x| o = o ++ &[1]Set{set(S.fxParam(slot, x[0]), x[1])};
        return o;
    }
}
// Slots: 0, 1 colour scene A; 6, 7 are the last two in the chain.
fn delay(comptime slot: usize, comptime l: f32, comptime r: f32, comptime fb: f32, comptime mix: f32) []const Set {
    return comptime flat(.{ fx(slot, 1, &.{ .{ 0, nt(l) }, .{ 1, nt(r) }, .{ 2, fb }, .{ 4, nf(180) }, .{ 5, nf(5200) }, .{ 10, mix } }), set(S.fxsync0 + slot, 1) });
}
fn verb(comptime slot: usize, comptime decay: f32, comptime mix: f32) []const Set {
    return fx(slot, 11, &.{ .{ 2, (@log2(decay) + 4) / 10 }, .{ 9, mix } });
}
fn chorus(comptime slot: usize, comptime depth: f32, comptime mix: f32) []const Set {
    return fx(slot, 9, &.{ .{ 1, nr(0.5) }, .{ 2, depth }, .{ 3, 0.1 }, .{ 6, mix } });
}
fn ensemble(comptime slot: usize, comptime mix: f32) []const Set {
    return fx(slot, 20, &.{.{ 10, mix }});
}
/// Macro 1 opens filter 1, macro 4 raises the mix of the reverb or delay in `slot`.
fn macros(comptime open: f32, comptime slot: usize, comptime mix_param: usize) []const Set {
    return comptime flat(.{ acable(44, m1, s.cutoff1, open), cable(47, m4, S.fxParam(slot, mix_param), 0.35) });
}
fn mono(comptime glide: f32) []const Set {
    return comptime &.{ a(s.mode, 4), a(s.portamento, glide) };
}
fn trim(comptime db: f32) Set {
    return set(S.volume, db);
}
const fast = 0.00391;

// ---------------------------------------------------------------- the sounds

pub const all = [_]Preset{
    // -------- bass
    .{ .name = "Deep Anchor", .cat = .bass, .key = 36, .gain = -2.5, .sets = flat(.{
        osc(0, sine, 0, 1, &.{}), osc(1, modern, 0, 0.62, &.{ .{ 0, 0.5 }, .{ 2, 1 } }), filt(lp24, 0, 420, 0.1, 18, 0.3),
        env(fast, 0.6, 0.85, 0.12), fenv(fast, 0.25, 0.1, 0.12), mono(0.05), shaper(1, 4), acable(44, m1, s.cutoff1, 0.3), acable(46, m3, s.drive, 0.35),
    }) },
    .{ .name = "Rubber Belt", .cat = .bass, .key = 36, .gain = 17.5, .sets = flat(.{
        osc(0, modern, 0, 0.9, &.{ .{ 0, 0.5 }, .{ 1, 1 }, .{ 3, 0.35 } }), osc(1, sine, -1, 0.75, &.{}), filt(ladder, 0, 180, 0.45, 42, 0.4),
        env(fast, 0.4, 0.55, 0.1), fenv(fast, 0.16, 0.05, 0.1), mono(0.04), acable(0, vel, s.env1, 0.12), acable(44, m1, s.cutoff1, 0.3), acable(46, m3, s.res1, 0.4),
    }) },
    .{ .name = "Split Growl", .cat = .bass, .key = 36, .gain = 3.3, .sets = flat(.{
        osc(0, table, 0, 0.9, &.{ .{ 0, 0.2 }, .{ 2, 0.25 } }), tab(0, 7), osc(1, modern, -1, 0.7, &.{ .{ 0, 0.5 }, .{ 2, 1 } }), filt(lp24, 1, 900, 0.35, 12, 0.3),
        env(fast, 0.5, 0.9, 0.1), fenv(0.01, 0.3, 0.2, 0.1), lfo(0, 0, 2), set(S.sync0, 1), acable(0, l1, s.cutoff1, 0.16), cable(1, l1, S.oscParam(0, 0, 0), 0.35),
        shaper(5, 3), mono(0.05), acable(44, m1, s.cutoff1, 0.25), cable(45, m2, S.oscParam(0, 0, 0), 0.5), acable(46, m3, s.drive, 0.4),
    }) },
    .{ .name = "Iron Reed Bass", .cat = .bass, .key = 36, .gain = 4.9, .sets = flat(.{
        a(s.highpass, 24),
        osc(0, fm2, 0, 0.95, &.{ .{ 0, 0.28 }, .{ 2, 0.12 }, .{ 3, 2.0 / 31.0 }, .{ 6, 0.6 } }), osc(1, sine, -1, 0.7, &.{}), filt(lp12, 0, 2400, 0.1, 10, 0.4),
        env(fast, 0.7, 0.6, 0.12), fenv(fast, 0.2, 0, 0.1), cable(0, fenv_, S.oscParam(0, 0, 0), 0.25), acable(44, m1, s.cutoff1, 0.25), cable(45, m2, S.oscParam(0, 0, 2), 0.5),
    }) },
    .{ .name = "Acid Thread", .cat = .bass, .key = 36, .gain = 6.3, .sets = flat(.{
        osc(0, classic, 0, 1, &.{.{ 0, 0.5 }}), filt(diode, 0, 260, 0.72, 34, 0.35), env(fast, 0.3, 0.7, 0.05), fenv(fast, 0.14, 0, 0.08), mono(0.06),
        acable(0, vel, s.env1, 0.1), fx(0, 5, &.{ .{ 4, 0.62 }, .{ 3, nf(9000) }, .{ 9, nf(9000) } }), acable(44, m1, s.cutoff1, 0.3), acable(45, m2, s.res1, 0.25), cable(46, m3, S.fxParam(0, 4), 0.25),
    }) },
    .{ .name = "Wide Slab", .cat = .bass, .key = 36, .gain = 7.7, .sets = flat(.{
        osc(0, modern, 0, 0.85, &.{}), uni(0, 5, 14), osc(1, sine, -1, 0.85, &.{}), filt(ob, 0, 700, 0.15, 14, 0.4), env(fast, 0.8, 0.8, 0.16),
        fenv(fast, 0.35, 0.2, 0.15), acable(44, m1, s.cutoff1, 0.35), cable(45, m2, S.oscParam(0, 0, 5), 0.25),
    }) },
    // -------- lead
    .{ .name = "Neon Line", .cat = .lead, .key = 72, .gain = 12.7, .sets = flat(.{
        osc(0, modern, 0, 0.9, &.{}), uni(0, 3, 9), osc(1, modern, 0, 0.7, &.{ .{ 0, 0.5 }, .{ 1, 0.95 }, .{ 3, 0.4 } }), filt(lp24, 0, 3800, 0.2, 12, 0.5),
        env(0.004, 0.5, 0.85, 0.2), fenv(fast, 0.4, 0.4, 0.2), mono(0.07), lfo(0, 0, 5.4), set(S.lfoAt(0, 0, 7), 0.35), acable(0, l1, s.pitch, 0.018),
        delay(6, 0.375, 0.5, 0.35, 0.22), verb(7, 1.8, 0.14), macros(0.25, 7, 9), acable(45, m2, s.cutoff1, 0.1),
    }) },
    .{ .name = "Hard Edge Sync", .cat = .lead, .key = 67, .gain = 13.3, .sets = flat(.{
        osc(0, modern, 0, 1, &.{.{ 4, 0.2 }}), filt(lp12, 0, 7500, 0.1, 0, 0.4), env(fast, 0.6, 0.8, 0.15), fenv(fast, 0.45, 0.15, 0.2), mono(0.05),
        cable(0, fenv_, S.oscParam(0, 0, 4), 0.4), delay(6, 0.25, 0.375, 0.3, 0.18), cable(45, m2, S.oscParam(0, 0, 4), 0.5), macros(0.15, 6, 10),
    }) },
    .{ .name = "Glass Whistle", .cat = .lead, .key = 72, .sets = flat(.{
        osc(0, sine, 0, 0.95, &.{}), osc(1, sine, 1, 0.45, &.{}), noise(0.32, 0.4), filt(lp12, 0, 6000, 0.1, 0, 0.6), env(0.05, 0.4, 0.9, 0.3), mono(0.09),
        lfo(0, 0, 5), set(S.lfoAt(0, 0, 7), 0.4), acable(0, l1, s.pitch, 0.02), verb(7, 2.6, 0.24), macros(0.2, 7, 9),
    }) },
    .{ .name = "Vocal Wire", .cat = .lead, .key = 60, .gain = 6.7, .sets = flat(.{
        osc(0, table, 0, 0.95, &.{.{ 0, 0.3 }}), tab(0, 2), uni(0, 3, 8), filt(lp12, 0, 7000, 0.1, 0, 0.3), env(0.02, 0.5, 0.9, 0.2), mono(0.08),
        lfo(0, 1, 0.7), cable(0, l1, S.oscParam(0, 0, 0), 0.3), cable(1, wheel, S.oscParam(0, 0, 0), 0.6), delay(6, 0.375, 0.25, 0.35, 0.2), cable(45, m2, S.oscParam(0, 0, 0), 0.6), macros(0.15, 6, 10),
    }) },
    .{ .name = "Fifth Beacon", .cat = .lead, .key = 64, .gain = 18.5, .sets = flat(.{
        osc(0, modern, 0, 0.8, &.{}), uni(0, 5, 18), osc(1, modern, 0, 0.7, &.{}), a(s.osc + 12 + 2, 7), uni(1, 5, 18), filt(lp24, 0, 5200, 0.1, 10, 0.4),
        env(0.006, 0.6, 0.85, 0.3), fenv(0.01, 0.5, 0.3, 0.3), delay(6, 0.375, 0.5, 0.4, 0.2), verb(7, 2.4, 0.2), macros(0.2, 7, 9),
    }) },
    .{ .name = "Bent Circuit", .cat = .lead, .key = 60, .gain = 1.7, .sets = flat(.{
        a(s.highpass, 30),
        osc(0, alias, 0, 0.8, &.{ .{ 0, 1.0 / 17.0 }, .{ 1, 0.25 }, .{ 2, 0.06 } }), filt(lp24, 0, 4200, 0.25, 12, 0.5), env(fast, 0.4, 0.8, 0.12), fenv(fast, 0.2, 0.3, 0.1),
        lfo(0, 5, 8), set(S.sync0, 1), cable(0, l1, S.oscParam(0, 0, 1), 0.12), mono(0.03), delay(6, 0.25, 0.25, 0.3, 0.18), cable(45, m2, S.oscParam(0, 0, 1), 0.5), macros(0.2, 6, 10),
    }) },
    // -------- pad
    .{ .name = "Slow Horizon", .cat = .pad, .key = 60, .gain = 17.2, .sets = flat(.{
        osc(0, modern, 0, 0.75, &.{}), uni(0, 7, 16), osc(1, modern, -1, 0.6, &.{ .{ 0, 0.5 }, .{ 2, 0.95 } }), uni(1, 3, 10), filt(lp24, 0, 900, 0.1, 14, 0.4),
        env(0.9, 1, 0.9, 2.2), fenv(1.6, 2, 0.5, 2), a(s.drift, 0.25), lfo(0, 0, 0.12), acable(0, l1, s.cutoff1, 0.06), ensemble(6, 0.6), verb(7, 5, 0.32), macros(0.35, 7, 9),
    }) },
    .{ .name = "Choir of Glass", .cat = .pad, .key = 60, .gain = 7.3, .sets = flat(.{
        osc(0, table, 0, 0.85, &.{.{ 0, 0.25 }}), tab(0, 2), uni(0, 5, 12), osc(1, table, 1, 0.5, &.{.{ 0, 0.4 }}), tab(1, 6), filt(lp12, 0, 3200, 0.1, 0, 0.4),
        env(0.7, 1, 0.9, 2.5), lfo(0, 0, 0.17), cable(0, l1, S.oscParam(0, 0, 0), 0.2), lfo(1, 1, 0.09), cable(1, l2, S.oscParam(0, 1, 0), 0.3), chorus(6, 0.35, 0.4), verb(7, 6, 0.36),
        cable(45, m2, S.oscParam(0, 0, 0), 0.5), macros(0.3, 7, 9),
    }) },
    .{ .name = "Warm Static", .cat = .pad, .key = 55, .gain = 27.6, .sets = flat(.{
        osc(0, modern, 0, 0.8, &.{ .{ 0, 0.62 }, .{ 1, 0.72 }, .{ 3, 0.42 } }), uni(0, 4, 11), noise(0.3, -0.5), filt(ladder, 0, 1100, 0.15, 10, 0.4), env(0.5, 1, 0.85, 1.6),
        fenv(1, 2, 0.4, 1.5), lfo(0, 0, 0.3), cable(0, l1, S.oscParam(0, 0, 3), 0.15), fx(0, 23, &.{ .{ 0, 0.6 }, .{ 11, 0.7 } }), ensemble(6, 0.5), verb(7, 3.5, 0.26), macros(0.35, 7, 9),
    }) },
    .{ .name = "Northern Drift", .cat = .pad, .key = 60, .gain = 5.1, .sets = flat(.{
        osc(0, window, 0, 0.85, &.{ .{ 0, 0.35 }, .{ 1, 0.55 } }), uni(0, 5, 14), osc(1, sine, -1, 0.6, &.{}), filt(lp12, 0, 2600, 0.12, 0, 0.3), env(1.2, 1, 0.9, 3),
        lfo(0, 0, 0.08), cable(0, l1, S.oscParam(0, 0, 1), 0.07), lfo(1, 1, 0.13), acable(1, l2, s.pan, 0.35), verb(7, 8, 0.4), cable(45, m2, S.oscParam(0, 0, 1), 0.2), macros(0.3, 7, 9),
    }) },
    .{ .name = "Velvet Fifths", .cat = .pad, .key = 55, .gain = 12.7, .sets = flat(.{
        osc(0, modern, 0, 0.7, &.{ .{ 0, 0.5 }, .{ 2, 0.95 }, .{ 1, 0.6 } }), osc(1, modern, 0, 0.6, &.{ .{ 0, 0.5 }, .{ 2, 0.95 } }), a(s.osc + 14, 7), osc(2, modern, -1, 0.65, &.{}), uni(2, 3, 12),
        filt(ob, 0, 800, 0.15, 16, 0.4), env(0.4, 1, 0.9, 1.4), fenv(0.8, 1.5, 0.5, 1.2), ensemble(6, 0.7), verb(7, 3, 0.25), macros(0.35, 7, 9),
    }) },
    .{ .name = "Frozen Lake", .cat = .pad, .key = 67, .gain = 4.4, .sets = flat(.{
        osc(0, table, 0, 0.8, &.{.{ 0, 0.1 }}), tab(0, 6), uni(0, 3, 7), osc(1, sine, 0, 0.6, &.{}), filt(hp12, 0, 220, 0.05, 0, 0.3), env(0.6, 2, 0.7, 3.5),
        lfo(0, 0, 0.1), cable(0, l1, S.oscParam(0, 0, 0), 0.35), delay(6, 0.5, 0.75, 0.5, 0.25), verb(7, 9, 0.42), cable(45, m2, S.oscParam(0, 0, 0), 0.6), cable(47, m4, S.fxParam(7, 9), 0.35), acable(44, m1, s.cutoff1, 0.2),
    }) },
    // -------- keys
    .{ .name = "Tine Room", .cat = .keys, .key = 60, .sets = flat(.{
        osc(0, fm2, 0, 0.95, &.{ .{ 0, 0.12 }, .{ 2, 0.06 }, .{ 3, 13.0 / 31.0 } }), osc(1, sine, 0, 0.5, &.{}), filt(lp12, 0, 6500, 0.05, 0, 0.4), env(fast, 2.2, 0, 0.35), fenv(fast, 0.35, 0, 0.2),
        cable(0, fenv_, S.oscParam(0, 0, 2), 0.14), cable(1, vel, S.oscParam(0, 0, 0), 0.2), a(s.velocity, -14), chorus(6, 0.25, 0.35), verb(7, 1.6, 0.16), macros(0.15, 7, 9),
    }) },
    .{ .name = "Drawn Pipes", .cat = .keys, .key = 60, .gain = 1.6, .sets = flat(.{
        osc(0, table, 0, 0.9, &.{.{ 0, 0.45 }}), tab(0, 5), osc(1, sine, -1, 0.55, &.{}), filt(lp12, 0, 7000, 0.05, 0, 0.2), env(0.004, 0.5, 1, 0.06),
        fx(6, 4, &.{ .{ 0, nr(5.8) }, .{ 1, 0.3 }, .{ 2, 0.35 }, .{ 3, 0.4 }, .{ 7, 0.6 } }), verb(7, 1.8, 0.14), cable(45, m2, S.oscParam(0, 0, 0), 0.5), macros(0.1, 7, 9),
    }) },
    .{ .name = "Felt Upright", .cat = .keys, .key = 60, .gain = 9.2, .sets = flat(.{
        osc(0, string, 0, 1, &.{ .{ 0, 1.0 / 14.0 }, .{ 1, 0.8 }, .{ 2, 0.96 }, .{ 3, 0.95 }, .{ 4, 0.52 }, .{ 6, 0.42 } }), osc(1, sine, 0, 0.5, &.{}), filt(lp12, 0, 2600, 0.05, 14, 0.5), env(fast, 2.5, 0, 0.25),
        fenv(fast, 0.4, 0, 0.2), a(s.velocity, -12), acable(0, vel, s.cutoff1, 0.1), verb(7, 1.4, 0.18), macros(0.25, 7, 9),
    }) },
    .{ .name = "Clav Spark", .cat = .keys, .key = 55, .gain = 17.3, .sets = flat(.{
        osc(0, modern, 0, 0.9, &.{ .{ 0, 0.5 }, .{ 1, 1 }, .{ 3, 0.12 } }), filt(bp12, 0, 1500, 0.25, 20, 0.6), env(fast, 0.7, 0.1, 0.06), fenv(fast, 0.18, 0, 0.1), a(s.velocity, -10),
        acable(0, vel, s.env1, 0.1), fx(0, 3, &.{ .{ 3, nr(0.4) }, .{ 4, 0.5 }, .{ 6, 0.35 } }), verb(7, 1, 0.12), macros(0.2, 7, 9),
    }) },
    .{ .name = "Bell Lattice", .cat = .keys, .key = 72, .sets = flat(.{
        osc(0, fm3, 0, 0.9, &.{ .{ 0, 0.18 }, .{ 1, 3.5 / 32.0 }, .{ 2, 0.1 }, .{ 3, 7.1 / 32.0 } }), env(fast, 3, 0, 1.4), fenv(fast, 1, 0, 0.8), cable(0, fenv_, S.oscParam(0, 0, 0), 0.15),
        a(s.velocity, -14), delay(6, 0.375, 0.5, 0.35, 0.18), verb(7, 3.5, 0.26), cable(45, m2, S.oscParam(0, 0, 2), 0.4), macros(0.0, 7, 9),
    }) },
    .{ .name = "Night Organ", .cat = .keys, .key = 60, .sets = flat(.{
        osc(0, sine, 0, 0.8, &.{}), osc(1, sine, 1, 0.55, &.{}), osc(2, sine, 1, 0.45, &.{}), a(s.osc + 24 + 2, 7), filt(lp12, 0, 5000, 0, 0, 0), env(0.008, 0.5, 1, 0.12),
        fx(0, 25, &.{ .{ 2, 1.0 / 42.0 }, .{ 4, 0.62 }, .{ 7, 0.45 } }), ensemble(6, 0.45), verb(7, 2.4, 0.2), macros(0.15, 7, 9),
    }) },
    // -------- pluck
    .{ .name = "Copper String", .cat = .pluck, .key = 55, .gain = 13.9, .sets = flat(.{
        osc(0, string, 0, 1, &.{ .{ 0, 0 }, .{ 1, 0.9 }, .{ 2, 0.94 }, .{ 3, 0.9 }, .{ 4, 0.53 } }), filt(lp12, 0, 7000, 0.05, 0, 0.3), env(fast, 3, 0, 0.3), a(s.velocity, -10),
        delay(6, 0.375, 0.25, 0.25, 0.12), verb(7, 1.6, 0.16), cable(45, m2, S.oscParam(0, 0, 6), 0.4), macros(0.15, 7, 9),
    }) },
    .{ .name = "Rain on Tin", .cat = .pluck, .key = 72, .gain = 15.0, .sets = flat(.{
        osc(0, modern, 0, 0.9, &.{ .{ 0, 0.5 }, .{ 2, 1 } }), osc(1, sine, 1, 0.4, &.{}), filt(lp24, 0, 700, 0.3, 38, 0.6), env(fast, 0.45, 0, 0.3), fenv(fast, 0.12, 0, 0.12),
        acable(0, rnd, s.pan, 0.35), acable(1, vel, s.env1, 0.1), delay(6, 0.375, 0.5, 0.5, 0.32), verb(7, 2.5, 0.22), macros(0.25, 6, 10),
    }) },
    .{ .name = "Super Pluck", .cat = .pluck, .key = 64, .gain = 23.6, .sets = flat(.{
        osc(0, modern, 0, 0.85, &.{}), uni(0, 9, 22), filt(lp24, 0, 500, 0.15, 48, 0.5), env(fast, 0.6, 0, 0.35), fenv(fast, 0.22, 0, 0.2), acable(0, vel, s.env1, 0.08),
        delay(6, 0.375, 0.5, 0.35, 0.2), verb(7, 2, 0.2), macros(0.35, 7, 9),
    }) },
    .{ .name = "Marimba Cell", .cat = .pluck, .key = 60, .gain = 9.3, .sets = flat(.{
        osc(0, twist, 0, 0.95, &.{ .{ 0, 12.0 / 15.0 }, .{ 1, 0.35 }, .{ 2, 0.4 }, .{ 3, 0.35 }, .{ 4, 0.5 } }), osc(1, sine, 0, 0.6, &.{}), filt(lp12, 0, 5000, 0, 0, 0.4), env(fast, 0.7, 0, 0.3), a(s.velocity, -10),
        verb(7, 1.3, 0.16), cable(45, m2, S.oscParam(0, 0, 2), 0.4), macros(0.2, 7, 9),
    }) },
    .{ .name = "Koto Circuit", .cat = .pluck, .key = 60, .gain = 3.7, .sets = flat(.{
        osc(0, fm2, 0, 0.9, &.{ .{ 0, 0.2 }, .{ 1, 2.0 / 31.0 }, .{ 2, 0.1 }, .{ 3, 6.0 / 31.0 }, .{ 6, 0.58 } }), filt(lp12, 0, 5500, 0.1, 0, 0.4), env(fast, 0.9, 0, 0.3), fenv(fast, 0.1, 0, 0.1),
        cable(0, fenv_, S.oscParam(0, 0, 0), 0.3), acable(1, fenv_, s.pitch, 0.04), a(s.velocity, -10), delay(6, 0.25, 0.375, 0.3, 0.16), verb(7, 1.8, 0.18), macros(0.2, 7, 9),
    }) },
    .{ .name = "Tape Harp", .cat = .pluck, .key = 67, .gain = 14.7, .sets = flat(.{
        osc(0, classic, 0, 0.8, &.{ .{ 0, 0.1 }, .{ 3, 0.3 } }), uni(0, 2, 6), filt(lp12, 0, 1500, 0.1, 24, 0.5), env(fast, 1.1, 0, 0.8), fenv(fast, 0.3, 0, 0.3),
        fx(0, 23, &.{ .{ 0, 0.55 }, .{ 11, 1 } }), chorus(6, 0.5, 0.5), verb(7, 3, 0.26), macros(0.3, 7, 9),
    }) },
    // -------- drums
    .{ .name = "Round Kick", .cat = .drums, .key = 36, .gain = 4.0, .sets = flat(.{
        osc(0, sine, 0, 1, &.{}), a(s.osc + 11, 1), noise(0.35, 0.2), env(fast, 0.32, 0, 0.12), fenv(fast, 0.045, 0, 0.04), acable(0, fenv_, s.pitch, 1), shaper(1, 5),
        filt(lp12, 0, 4000, 0, 0, 0), acable(44, m1, s.cutoff1, 0.3), acable(46, m3, s.drive, 0.35),
    }) },
    .{ .name = "Long Boom", .cat = .drums, .key = 29, .gain = 3.2, .sets = flat(.{
        osc(0, sine, 0, 1, &.{}), a(s.osc + 11, 1), env(fast, 1.6, 0, 0.5), fenv(fast, 0.07, 0, 0.05), acable(0, fenv_, s.pitch, 1), shaper(41, 6), filt(lp12, 0, 1800, 0, 0, 0),
        acable(44, m1, s.cutoff1, 0.3), acable(46, m3, s.drive, 0.4),
    }) },
    .{ .name = "Paper Snare", .cat = .drums, .key = 50, .gain = 5.7, .sets = flat(.{
        osc(0, sine, 0, 0.75, &.{}), noise(0.95, 0.15), filt(hp12, 0, 180, 0.05, 0, 0), env(fast, 0.17, 0, 0.1), fenv(fast, 0.03, 0, 0.03), acable(0, fenv_, s.pitch, 0.8), shaper(1, 4),
        verb(7, 0.6, 0.14), macros(0.25, 7, 9),
    }) },
    .{ .name = "Machine Hat", .cat = .drums, .key = 72, .gain = 29.0, .sets = flat(.{
        osc(0, twist, 1, 0.9, &.{ .{ 0, 1 }, .{ 1, 0.6 }, .{ 2, 0.75 }, .{ 3, 0.3 }, .{ 4, 0.5 } }), noise(0.6, 0.9), filt(hp12, 0, 6500, 0.1, 0, 0), env(fast, 0.07, 0, 0.05), a(s.velocity, -10),
        acable(44, m1, s.cutoff1, -0.2), acable(45, m2, s.amp + 2, 0.25),
    }) },
    .{ .name = "Hollow Tom", .cat = .drums, .key = 45, .gain = 6.5, .sets = flat(.{
        osc(0, sine, 0, 1, &.{}), osc(1, modern, 0, 0.45, &.{ .{ 0, 0.5 }, .{ 2, 1 } }), noise(0.3, -0.2), filt(lp12, 0, 1800, 0.1, 12, 0.3), env(fast, 0.38, 0, 0.2), fenv(fast, 0.06, 0, 0.05), acable(0, fenv_, s.pitch, 0.7),
        verb(7, 0.9, 0.12), macros(0.25, 7, 9),
    }) },
    .{ .name = "Metal Tick", .cat = .drums, .key = 72, .gain = 12.9, .sets = flat(.{
        osc(0, fm3, 1, 0.85, &.{ .{ 0, 0.45 }, .{ 1, 1.41 / 32.0 }, .{ 2, 0.3 }, .{ 3, 5.3 / 32.0 } }), filt(bp12, 0, 4200, 0.3, 0, 0.3), env(fast, 0.09, 0, 0.08), delay(6, 0.25, 0.375, 0.3, 0.14), macros(0.2, 6, 10),
        cable(45, m2, S.oscParam(0, 0, 0), 0.4),
    }) },
    // -------- texture
    .{ .name = "Dust Field", .cat = .texture, .key = 60, .gain = 21.2, .sets = flat(.{
        osc(0, twist, 0, 0.95, &.{ .{ 0, 10.0 / 15.0 }, .{ 1, 0.45 }, .{ 2, 0.35 }, .{ 3, 0.6 }, .{ 4, 0.5 } }), osc(1, sine, -1, 0.45, &.{}), filt(lp12, 0, 5000, 0.2, 0, 0.2), env(0.6, 1, 1, 2), lfo(0, 4, 0.6), cable(0, l1, S.oscParam(0, 0, 1), 0.25),
        acable(1, l1, s.pan, 0.3), delay(6, 0.75, 0.5, 0.5, 0.3), verb(7, 6, 0.38), cable(45, m2, S.oscParam(0, 0, 1), 0.4), macros(0.2, 7, 9),
    }) },
    .{ .name = "Circuit Rain", .cat = .texture, .key = 60, .gain = 2.4, .sets = flat(.{
        osc(0, sine, 1, 0.85, &.{}), filt(lp12, 0, 4000, 0.2, 0, 0.3), env(0.2, 1, 1, 1.2), lfo(0, 5, 9), acable(0, l1, s.pitch, 0.8), lfo(1, 5, 13), acable(1, l2, s.pan, 0.6), acable(2, l2, s.mix, -0.4),
        delay(6, 0.375, 0.5, 0.6, 0.4), verb(7, 4, 0.32), cable(45, m2, S.lfoAt(0, 0, 1), 0.2), macros(0.2, 7, 9),
    }) },
    .{ .name = "Cave Breath", .cat = .texture, .key = 48, .gain = 5.0, .sets = flat(.{
        noise(1, -0.3), a(s.mix + 1, 1), filt(bp12, 1, 500, 0.55, 0, 0.8), env(0.9, 1, 1, 2), lfo(0, 0, 0.21), acable(0, l1, s.cutoff1, 0.12), lfo(1, 4, 0.35), acable(1, l2, s.mix + 20, 0.2), acable(2, l2, s.pan, 0.3),
        fx(0, 17, &.{.{ 11, 0.5 }}), verb(7, 7, 0.4), macros(0.25, 7, 9),
    }) },
    .{ .name = "Machine Room", .cat = .texture, .key = 36, .gain = 7.7, .sets = flat(.{
        osc(0, table, 0, 0.8, &.{.{ 0, 0.5 }}), tab(0, 8), osc(1, table, 0, 0.7, &.{.{ 0, 0.2 }}), tab(1, 10), a(s.osc + 14, 0.13), filt(lp24, 0, 1400, 0.2, 0, 0.2), env(0.4, 1, 1, 1.5), lfo(0, 2, 4), set(S.sync0, 1),
        acable(0, l1, s.cutoff1, 0.08), lfo(1, 0, 0.13), cable(1, l2, S.oscParam(0, 0, 0), 0.4), fx(0, 12, &.{ .{ 2, nr(0.1) }, .{ 7, 0.4 }, .{ 10, 0.7 } }), verb(7, 3, 0.25), cable(45, m2, S.oscParam(0, 1, 0), 0.6), macros(0.3, 7, 9),
    }) },
    .{ .name = "Grain Orchard", .cat = .texture, .key = 60, .gain = 15.0, .sets = flat(.{
        osc(0, twist, 0, 0.95, &.{ .{ 0, 8.0 / 15.0 }, .{ 1, 0.7 }, .{ 2, 0.35 }, .{ 3, 0.7 }, .{ 4, 0.5 } }), filt(lp12, 0, 4200, 0.1, 0, 0.3), env(0.5, 1, 1, 2), lfo(0, 0, 0.11), cable(0, l1, S.oscParam(0, 0, 2), 0.2),
        fx(6, 22, &.{ .{ 3, 0.7 }, .{ 5, 0.7 }, .{ 7, 0.8 }, .{ 11, 0.45 } }), verb(7, 5, 0.32), cable(45, m2, S.oscParam(0, 0, 1), 0.3), macros(0.25, 7, 9),
    }) },
    // -------- fx
    .{ .name = "Long Riser", .cat = .fx, .key = 60, .gain = 21.9, .sets = flat(.{
        osc(0, modern, 0, 0.7, &.{}), uni(0, 7, 30), noise(0.7, 0.3), filt(lp24, 0, 220, 0.35, 0, 0.2), env(0.6, 1, 1, 0.6), fenv(6, 1, 1, 0.5), acable(0, fenv_, s.cutoff1, 0.55), acable(1, fenv_, s.pitch, 0.85),
        delay(6, 0.25, 0.375, 0.4, 0.2), verb(7, 4, 0.3), macros(0.2, 7, 9),
    }) },
    .{ .name = "Falling Star", .cat = .fx, .key = 84, .gain = 6.6, .sets = flat(.{
        osc(0, sine, 0, 0.95, &.{}), osc(1, table, 0, 0.55, &.{.{ 0, 0.5 }}), tab(1, 6), filt(lp12, 0, 9000, 0, 0, 0), env(fast, 2.4, 0, 1), lfo(0, 3, 0.4), acable(0, aenv, s.pitch, 1), delay(6, 0.375, 0.5, 0.6, 0.4), verb(7, 5, 0.36), macros(0.1, 7, 9),
    }) },
    .{ .name = "Impact Core", .cat = .fx, .key = 29, .gain = -7.4, .sets = flat(.{
        osc(0, sine, 0, 1, &.{}), noise(0.85, -0.3), filt(lp24, 0, 220, 0.1, 50, 0), env(fast, 2.2, 0, 1.5), fenv(fast, 0.35, 0, 0.3), acable(0, fenv_, s.pitch, 0.9), shaper(1, 8), fx(0, 5, &.{ .{ 4, 0.65 }, .{ 3, nf(5000) }, .{ 9, nf(5000) } }), verb(7, 6, 0.4), macros(0.3, 7, 9),
    }) },
    .{ .name = "Alarm Grid", .cat = .fx, .key = 72, .gain = 20.6, .sets = flat(.{
        osc(0, modern, 0, 0.8, &.{ .{ 0, 0.5 }, .{ 1, 1 } }), filt(bp12, 0, 2400, 0.35, 0, 0.5), env(fast, 0.5, 1, 0.1), lfo(0, 2, 4), set(S.sync0, 1), acable(0, l1, s.pitch, 0.45), fx(0, 13, &.{ .{ 1, 0.5 }, .{ 8, 0.3 } }), delay(6, 0.25, 0.375, 0.5, 0.3), macros(0.2, 6, 10),
    }) },
    .{ .name = "Gate Glitch", .cat = .fx, .key = 48, .gain = 4.9, .sets = flat(.{
        a(s.highpass, 24),
        osc(0, alias, 0, 0.9, &.{ .{ 0, 5.0 / 17.0 }, .{ 1, 0.35 }, .{ 2, 0.12 }, .{ 4, 0.4 } }), filt(lp24, 0, 5000, 0.2, 0, 0.3), env(fast, 0.5, 1, 0.05), lfo(0, 5, 16), set(S.sync0, 1), cable(0, l1, S.oscParam(0, 0, 1), 0.5), acable(1, l1, s.cutoff1, 0.25),
        lfo(1, 2, 8), set(S.sync0 + 1, 1), acable(2, l2, s.mix, -0.5), delay(6, 0.125, 0.25, 0.4, 0.25), cable(45, m2, S.oscParam(0, 0, 2), 0.6), macros(0.2, 6, 10),
    }) },
};

test "station presets: names are unique, every category is there, values are in range and land as written" {
    var per: [8]usize = @splat(0);
    for (&all, 0..) |*p, i| {
        per[@intFromEnum(p.cat)] += 1;
        for (all[0..i]) |*q| try std.testing.expect(!std.ascii.eqlIgnoreCase(p.name, q.name));
        var v: [S.fx_max]f32 = undefined;
        p.params(&v);
        for (S.specs, v[0..S.n], 0..) |sp, x, k| {
            if (x < sp.min - 1e-4 or x > sp.max + 1e-4) {
                std.debug.print("{s}: {s} = {d} (param {d})\n", .{ p.name, sp.name, x, k });
                return error.OutOfRange;
            }
        }
        // every cable of the list connects
        for (0..S.n_routes) |r| if (v[S.routeSrc(r)] != 0) {
            if (S.routeOf(&v, r) == null) std.debug.print("{s}: cable {d} does not connect\n", .{ p.name, r });
            try std.testing.expect(S.routeOf(&v, r) != null);
        };
        // the edits a load sends land exactly on it, from any other sound
        var cur: [S.fx_max]f32 = undefined;
        all[(i * 7 + 3) % all.len].params(&cur);
        var b: [S.n]Set = undefined;
        for (S.diff(&cur, &v, &b)) |x| {
            const before = cur[x.i];
            cur[x.i] = x.v;
            S.edited(&cur, x.i, before);
        }
        try std.testing.expectEqualSlices(f32, v[0..S.n], cur[0..S.n]);
    }
    for (per) |k| try std.testing.expect(k >= 4);
    try std.testing.expect(all.len >= 40);
}
