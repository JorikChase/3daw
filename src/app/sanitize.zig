//! Validate a project that came from outside the local edit path (a co-editing peer's document,
//! WS-M gap "validate incoming ops") before it reaches the engine or the UI. Local commands are
//! already checked by `core.Project.apply`; a remote peer can write any value into the shared
//! document, so every field the audio thread or UI uses is clamped to the ranges core enforces,
//! and anything non-finite falls back to its default. Pure, allocation-free; returns the number
//! of values it had to fix (0 for any project built only through commands).
const std = @import("std");
const core = @import("core");
const P = core.project;

fn finite(x: anytype) bool {
    return std.math.isFinite(x);
}

const Fixer = struct {
    n: usize = 0,

    fn f32in(fx: *Fixer, v: *f32, lo: f32, hi: f32, def: f32) void {
        const ok = finite(v.*) and v.* >= lo and v.* <= hi;
        if (ok) return;
        fx.n += 1;
        v.* = if (finite(v.*)) std.math.clamp(v.*, lo, hi) else def;
    }

    fn f64in(fx: *Fixer, v: *f64, lo: f64, hi: f64, def: f64) void {
        const ok = finite(v.*) and v.* >= lo and v.* <= hi;
        if (ok) return;
        fx.n += 1;
        v.* = if (finite(v.*)) std.math.clamp(v.*, lo, hi) else def;
    }

    fn int(fx: *Fixer, comptime T: type, v: *T, lo: T, hi: T) void {
        if (v.* >= lo and v.* <= hi) return;
        fx.n += 1;
        v.* = std.math.clamp(v.*, lo, hi);
    }

    fn name(fx: *Fixer, n: *P.Name) void {
        if (n.len > n.buf.len) {
            n.len = n.buf.len;
            fx.n += 1;
        }
        if (!std.unicode.utf8ValidateSlice(n.slice())) {
            n.* = P.Name.from("?");
            fx.n += 1;
        }
    }

    fn shape(fx: *Fixer, s: *P.Shape) void {
        if (s.valid()) return;
        fx.n += 1;
        s.* = P.Shape.forTarget(s.target); // D62: the kind's rest shape and default params
    }

    fn band(fx: *Fixer, b: *P.EqBand) void {
        fx.f32in(&b.freq_hz, 10, 30_000, 1000);
        fx.f32in(&b.gain_db, -30, 30, 0);
        fx.f32in(&b.q, 0.011, 40, 0.707);
        if (b.slope_db < 6 or b.slope_db > 96 or b.slope_db % 6 != 0) {
            fx.n += 1;
            b.slope_db = 12;
        }
    }
};

/// Clamp `p` to core's valid ranges in place. Returns how many values were fixed.
pub fn sanitize(p: *P.Project) usize {
    var fx: Fixer = .{};
    fx.name(&p.name);
    fx.f64in(&p.tempo_bpm, 20, 999, 120);
    fx.int(u8, &p.beats_per_bar, 1, 32);
    fx.f64in(&p.sample_rate, 8_000, 384_000, 48_000);
    for (p.media.items) |*m| {
        fx.name(&m.path);
        fx.f64in(&m.sample_rate, 1_000, 768_000, 48_000);
        fx.int(u8, &m.channels, 1, 64);
    }
    for (p.tracks.items) |*t| {
        fx.name(&t.name);
        fx.f32in(&t.gain_db, -150, 24, 0);
        fx.f32in(&t.pan, -1, 1, 0);
        fx.int(u8, &t.input, 0, 63);
        var ci: usize = 0;
        while (ci < t.clips.items.len) {
            const c = &t.clips.items[ci];
            if (c.length <= 0 or c.start < -(1 << 60) or c.start > (1 << 60) or c.length > (1 << 60)) {
                // no sensible repair for a clip without a length: drop it from this view
                _ = t.clips.orderedRemove(ci);
                fx.n += 1;
                continue;
            }
            fx.name(&c.name);
            fx.f32in(&c.gain_db, -150, 24, 0);
            if (p.findMedia(c.media)) |m| {
                if (c.offset > m.frames) {
                    c.offset = m.frames;
                    fx.n += 1;
                }
            }
            if (c.fade_in < 0 or c.fade_in > c.length) {
                c.fade_in = std.math.clamp(c.fade_in, 0, c.length);
                fx.n += 1;
            }
            if (c.fade_out < 0 or c.fade_out > c.length - c.fade_in) {
                c.fade_out = std.math.clamp(c.fade_out, 0, c.length - c.fade_in);
                fx.n += 1;
            }
            ci += 1;
        }
        for (t.devices.items) |*d| {
            for (&d.eq) |*b| fx.band(b);
            fx.shape(&d.shape);
            fx.name(&d.plugin.uid);
            fx.name(&d.plugin.name);
            fx.name(&d.plugin.state_path);
            fx.name(&d.plugin.origin);
            // M5 FX: every param into its spec's range (choices/toggles rounded), the key a track
            if (P.fxKind(d.kind)) |k| for (core.fx.specs(k), 0..) |sp, i| {
                const want = if (finite(d.fx[i])) core.fx.clampReal(sp, d.fx[i]) else sp.def;
                if (want != d.fx[i]) {
                    fx.n += 1;
                    d.fx[i] = want;
                }
            };
            if (d.sidechain != P.none and (d.kind != .compressor or p.trackIndex(d.sidechain) == null or d.sidechain == t.id)) {
                fx.n += 1;
                d.sidechain = P.none;
            }
        }
        for (t.lanes.items) |*l| fx.shape(&l.shape);
        for (t.blocks.items) |*b| { // D192
            fx.shape(&b.shape);
            const big: core.Tick = 1 << 60;
            fx.int(core.Tick, &b.start, -big, big);
            fx.int(core.Tick, &b.length, P.blocks.min_len, big);
            fx.int(core.Tick, &b.loop, P.blocks.min_len, big);
            fx.int(core.Tick, &b.offset, 0, big);
        }
    }
    // M4 mixer (merged peer state can break what commands guarantee): parents must be groups and
    // acyclic, returns stay top level, sends go only to returns and never from a return; one main
    // track (two peers adding one at once: the later ones become plain tracks), no parent, no sends
    var seen_main = false;
    for (p.tracks.items) |*t| if (t.role == .main) {
        if (seen_main) {
            t.role = .normal;
            fx.n += 1;
        }
        seen_main = true;
    };
    for (p.tracks.items) |*t| {
        if (t.parent != P.none) {
            const ok = t.role != .ret and t.role != .main and t.parent != t.id and if (p.trackIndex(t.parent)) |k| p.tracks.items[k].role == .group else false;
            if (!ok or p.trackDepth(t.id) == 0) {
                t.parent = P.none;
                fx.n += 1;
            }
        }
        for (&t.sends) |*sd| {
            if (sd.target == P.none) continue;
            const ok = t.role != .ret and t.role != .main and if (p.trackIndex(sd.target)) |k| p.tracks.items[k].role == .ret else false;
            if (!ok) {
                sd.* = .{};
                fx.n += 1;
            } else fx.f32in(&sd.gain_db, -150, 24, 0);
        }
    }
    return fx.n;
}

const testing = std.testing;

test "sanitize: a command-built project needs no fixes; hostile values are clamped" {
    const gpa = testing.allocator;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/a.wav", 48_000, 2, 1000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 960 } })).created;
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = c, .fade_in = 100, .fade_out = 200 } });
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .eq } })).created;
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = 1, .value = .{ .on = true, .freq_hz = 400, .gain_db = 6 } } });
    _ = try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t } });
    try testing.expectEqual(@as(usize, 0), sanitize(&p));

    const tr = &p.tracks.items[0];
    tr.gain_db = std.math.nan(f32);
    tr.pan = 7;
    tr.clips.items[0].gain_db = std.math.inf(f32);
    tr.clips.items[0].fade_out = 5000;
    tr.clips.items[0].offset = 99_999;
    tr.devices.items[0].eq[1].freq_hz = -5;
    tr.devices.items[0].eq[1].q = std.math.nan(f32);
    tr.devices.items[0].eq[2].slope_db = 7;
    tr.lanes.items[0].shape.n = 99;
    p.tempo_bpm = std.math.inf(f64);
    try tr.clips.append(gpa, .{ .id = 77, .media = 1, .start = 0, .length = 0 });
    try testing.expectEqual(@as(usize, 11), sanitize(&p));
    try testing.expectEqual(@as(f32, 0), tr.gain_db);
    try testing.expectEqual(@as(f32, 1), tr.pan);
    try testing.expectEqual(@as(f32, 0), tr.clips.items[0].gain_db);
    try testing.expectEqual(@as(core.Tick, 860), tr.clips.items[0].fade_out);
    try testing.expectEqual(@as(u64, 1000), tr.clips.items[0].offset);
    try testing.expectEqual(@as(f32, 10), tr.devices.items[0].eq[1].freq_hz);
    try testing.expect(tr.lanes.items[0].shape.valid());
    try testing.expectEqual(@as(f64, 120), p.tempo_bpm);
    try testing.expectEqual(@as(usize, 1), tr.clips.items.len);
    try testing.expectEqual(@as(usize, 0), sanitize(&p));
}
