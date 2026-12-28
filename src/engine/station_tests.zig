//! D194 Synth Station through graph compile + Renderer: offline == realtime (single thread and
//! workers, odd blocks) with automation, modulation and a structure change; no allocation or lock
//! on the audio thread; tuning, aliasing, level, bend, sustain, MPE; CPU per voice.
//! Skipped in builds without the engine (then the device is silent, which is tested instead).
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const engine = @import("engine.zig");
const station = @import("station.zig");

const testing = std.testing;
const gpa = testing.allocator;
const S = core.station;
const F = core.fx;
const C = core.project.station_curves;
const block = station.block;
const Params = [F.max_params]f32;

fn q(beats: f64) core.Tick {
    return core.time.quarters(beats);
}

/// A station playing by itself.
const Rig = struct {
    s: *station.Station,
    p: Params,
    x: i64 = 0,
    e: ?*station.Eng = null,
    cv: station.Curves = .{},

    fn init() !Rig {
        const s = try gpa.create(station.Station);
        s.* = station.Station.init(48_000);
        s.dev = 7;
        return .{ .s = s, .p = F.defaults(.station) };
    }
    fn deinit(r: *Rig) void {
        if (r.e) |e| e.refs -= 1;
        r.s.deinit(gpa);
        gpa.destroy(r.s);
    }
    fn set(r: *Rig, i: usize, v: f32) void {
        const b = r.p[i];
        r.p[i] = v;
        S.edited(&r.p, i, b);
    }
    fn build(r: *Rig) void {
        const n = r.s.engineFor(gpa, &r.p);
        if (r.e) |e| e.refs -= 1;
        r.e = n;
    }
    fn run(r: *Rig, evs: []const dsp.inst.Ev, l: []f32, rr: []f32) void {
        r.s.process(r.e, &r.p, &r.cv, evs, r.x, 120, true, l, rr);
        r.x += @intCast(l.len);
    }
    /// One note held for the whole of `n` samples (left channel, caller frees).
    fn note(r: *Rig, key: u8, vel: f32, n: usize) ![]f32 {
        const l = try gpa.alloc(f32, n);
        const rr = try gpa.alloc(f32, n);
        defer gpa.free(rr);
        r.run(&.{.{ .offset = 0, .kind = .on, .key = key, .value = vel, .note_id = 1 }}, l, rr);
        return l;
    }
};

/// Amplitude of the sine at `hz` (Hann window).
fn tone(x: []const f32, hz: f64) f64 {
    var re: f64 = 0;
    var im: f64 = 0;
    const w = std.math.tau * hz / 48_000;
    for (x, 0..) |v, i| {
        const t: f64 = @floatFromInt(i);
        const h = 0.5 - 0.5 * @cos(std.math.tau * t / @as(f64, @floatFromInt(x.len)));
        re += v * h * @cos(w * t);
        im += v * h * @sin(w * t);
    }
    return 4 * @sqrt(re * re + im * im) / @as(f64, @floatFromInt(x.len));
}
/// The strongest frequency near `hz` (± 60 cents, 0.5 cent steps).
fn pitchNear(x: []const f32, hz: f64) f64 {
    var best: f64 = 0;
    var at: f64 = 0;
    var c: f64 = -60;
    while (c <= 60) : (c += 0.5) {
        const f = hz * std.math.exp2(c / 1200);
        const a = tone(x, f);
        if (a > best) {
            best = a;
            at = f;
        }
    }
    return at;
}
fn cents(a: f64, b: f64) f64 {
    return 1200 * @log2(a / b);
}
fn peak(x: []const f32) f32 {
    var m: f32 = 0;
    for (x) |v| m = @max(m, @abs(v));
    return m;
}
fn rms(x: []const f32) f64 {
    var a: f64 = 0;
    for (x) |v| a += @as(f64, v) * v;
    return @sqrt(a / @as(f64, @floatFromInt(x.len)));
}

const Song = struct { p: core.Project, dev: core.Id, track: core.Id };
fn song() !Song {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    errdefer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Station"), .kind = .midi } })).created;
    const d = (try p.apply(gpa, .{ .set_instrument = .{ .track = t, .kind = .station } })).created;
    const sets = [_]struct { usize, f32 }{
        .{ S.oscType(0, 1), 2 }, .{ S.wt0 + 1, 1 }, .{ S.at(0, S.s.mix + 5), 0 }, // osc 2: a wavetable, on
        .{ S.oscParam(0, 0, 6), 0.4 }, // unison
        .{ S.at(0, S.s.cutoff1), 900 },
        .{ S.at(0, S.s.amp + 5), 0.3 },
        .{ S.at(0, S.s.drift), 0.3 },
        .{ S.fxType(6), 2 }, // a reverb
        .{ S.routeSrc(0), S.src_lfo1 }, .{ S.routeDst(0), @floatFromInt(S.at(0, S.s.cutoff1) + 1) }, .{ S.routeDepth(0), 0.3 },
        .{ S.routeSrc(1), S.src_macro1 }, .{ S.routeDst(1), @floatFromInt(S.at(0, S.s.res1) + 1) }, .{ S.routeDepth(1), 0.6 },
        .{ S.sync0, 1 },
        .{ S.lfoAt(0, 1, 0), C.type_drawn }, .{ S.lfoAt(0, 2, 0), C.type_steps }, // drawn LFOs on the pitch and the level
        .{ S.routeSrc(2), S.src_lfo1 + 1 }, .{ S.routeDst(2), @floatFromInt(S.at(0, S.s.pitch) + 1) }, .{ S.routeDepth(2), 0.2 },
        .{ S.routeSrc(3), S.src_lfo1 + 2 }, .{ S.routeDst(3), @floatFromInt(S.at(0, S.s.volume) + 1) }, .{ S.routeDepth(3), -0.3 },
    };
    for (sets) |x| _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = d, .param = @intCast(x[0]), .value = x[1] } });
    _ = try p.apply(gpa, .{ .set_station_curve = .{ .device = d, .lfo = 1, .shape = .{ .src = .random, .sp = .{ 7, 3, 1, 0 } } } });
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 0, .length = q(8) } })).created;
    for ([_]u8{ 45, 57, 60, 64 }, 0..) |k, i| _ = try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = q(@as(f64, @floatFromInt(i)) * 0.37), .length = q(1.2), .key = k, .velocity = 0.7 } });
    // automation of an engine param and of a macro
    for ([_]usize{ S.at(0, S.s.cutoff1), S.macro0 }) |i| {
        const l = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = d, .param = @intCast(i) } } })).created;
        _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = l, .tick = 0, .value = 0.35 } });
        _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = l, .tick = q(3), .value = 0.9 } });
    }
    // a 3DAW LFO on the resonance (D52)
    const lfo = (try p.apply(gpa, .{ .add_modulator = .{ .track = t, .kind = .lfo } })).created;
    _ = try p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = d, .param = @intCast(S.at(0, S.s.res1)) }, .depth = 0.3 } });
    return .{ .p = p, .dev = d, .track = t };
}

test "station: offline == realtime (1 and 4 workers, odd blocks), nothing allocated on the audio thread" {
    if (!station.available) return error.SkipZigTest;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var s = try song();
    defer s.p.deinit(gpa);
    const off = try engine.Offline.prepare(gpa, &s.p, &store, null);
    defer off.destroy();
    const got = try off.render(.{ .end = q(4) }, null);
    defer for (got) |c| gpa.free(c);
    const pk = peak(got[0]);
    try testing.expect(pk > 0.03 and pk < 2);
    for ([_]u32{ 0, 4 }) |nw| {
        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000, .workers = nw });
        defer e.destroy();
        try e.publish(&s.p, &store);
        try e.transport(.play);
        const lat = e.latency(); // offline drops it
        try testing.expectEqual(station.latency, lat);
        const rl = try gpa.alloc(f32, got[0].len + lat);
        defer gpa.free(rl);
        const rr = try gpa.alloc(f32, got[0].len + lat);
        defer gpa.free(rr);
        const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333, 7 };
        var pos: usize = 0;
        var k: usize = 0;
        const before = core.rt.tripwire.read();
        while (pos < rl.len) : (k += 1) {
            const m = @min(sizes[k % sizes.len], rl.len - pos);
            e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
            pos += m;
        }
        if (before) |b| try testing.expectEqual(core.rt.tripwire.total(b), core.rt.tripwire.total(core.rt.tripwire.read().?));
        var worst: f32 = 0;
        for (got[0], rl[lat..], got[1], rr[lat..]) |a, b, c, d| worst = @max(worst, @max(@abs(a - b), @abs(c - d)));
        if (worst != 0) std.debug.print("\n[station] realtime differs from offline by {d:.6}\n", .{worst});
        try testing.expectEqual(@as(f32, 0), worst);
    }
    std.debug.print("\n[station] peak {d:.3}; realtime (1 and 4 workers, odd blocks) == offline\n", .{pk});
}

test "station: a drawn and a stepped LFO play exactly the curve, and a new curve at once" {
    if (!station.available) return error.SkipZigTest;
    var drawn = C.default(C.type_drawn);
    const list = [_]station.Curves.One{ .{ .slot = C.slotOf(0, 0), .shape = drawn }, .{ .slot = C.slotOf(0, 7), .shape = C.default(C.type_steps) } };
    var r = try Rig.init();
    defer r.deinit();
    const hz = 3.0;
    for ([_]usize{ 0, 7 }, [_]usize{ C.type_drawn, C.type_steps }, 0..) |l, ty, i| {
        r.set(S.lfoAt(0, l, 0), @floatFromInt(ty));
        r.set(S.lfoAt(0, l, 1), hz);
        r.set(S.routeSrc(i), @floatFromInt(S.src_lfo1 + l));
        r.set(S.routeDst(i), @floatFromInt(S.at(0, S.s.res1) + 1 + i));
        r.set(S.routeDepth(i), 0.1);
    }
    r.cv = .{ .list = &list, .key = 1 };
    r.build();
    var l: [block]f32 = undefined;
    var rr: [block]f32 = undefined;
    const step = hz * block / 48_000.0;
    var worst: [2]f64 = @splat(0);
    var off: [2]f64 = @splat(0); // where in the cycle the first block is
    for (0..1500) |k| { // three cycles
        r.run(if (k == 0) &.{.{ .offset = 0, .kind = .on, .key = 50, .value = 0.8, .note_id = 1 }} else &.{}, &l, &rr);
        for ([_]usize{ 0, 7 }, 0..) |lfo, i| {
            const got: f64 = r.e.?.e.source(0, S.src_lfo1 + lfo);
            const at = struct {
                fn f(s: *const core.project.Shape, x: f64) f64 {
                    return 2 * core.project.curves.eval(s, @mod(x, 1)) - 1;
                }
            }.f;
            const s = &list[i].shape;
            if (k == 0) { // the engine may have moved on by a block or two
                var best: f64 = 9;
                for (0..4) |d| {
                    const x = step * @as(f64, @floatFromInt(d));
                    if (@abs(at(s, x) - got) < best) {
                        best = @abs(at(s, x) - got);
                        off[i] = x;
                    }
                }
            }
            const x = off[i] + step * @as(f64, @floatFromInt(k));
            // at a jump, either side: the engine's rate table is a little off (< 0.3 % of a cycle here)
            worst[i] = @max(worst[i], @min(@abs(at(s, x) - got), @min(@abs(at(s, x + 3e-3) - got), @abs(at(s, x - 3e-3) - got))));
        }
    }
    std.debug.print("\n[station] drawn LFO: off by {d:.5}, steps: {d:.5}\n", .{ worst[0], worst[1] });
    try testing.expect(worst[0] < 0.02 and worst[1] < 1e-5);
    // an edit while the note is held: heard at the next block, on the same engine
    for (drawn.points[0..drawn.n]) |*x| x.y = 0.25;
    r.cv = .{ .list = &.{.{ .slot = 1, .shape = drawn }}, .key = 2 };
    r.run(&.{}, &l, &rr);
    r.run(&.{}, &l, &rr);
    try testing.expectApproxEqAbs(@as(f32, -0.5), r.e.?.e.source(0, S.src_lfo1), 1e-4);
    // Deform keeps working, the ends stay
    r.set(S.lfoAt(0, 0, 4), 1);
    r.run(&.{}, &l, &rr);
    r.run(&.{}, &l, &rr);
    try testing.expect(r.e.?.e.source(0, S.src_lfo1) > 0);
}

test "station: the graph carries the curves of the LFOs that are drawn" {
    var s = try song();
    defer s.p.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const t = s.p.findTrack(s.track).?;
    const a = try station.Curves.of(arena.allocator(), t, &t.devices.items[0]);
    try testing.expectEqual(@as(usize, 2), a.list.len);
    try testing.expectEqual(C.slotOf(0, 1), a.list[0].slot);
    try testing.expectEqual(t.lanes.items[0].shape, a.list[0].shape);
    try testing.expectEqual(C.default(C.type_steps), a.list[1].shape); // never drawn: the default
    _ = try s.p.apply(gpa, .{ .edit_curve = .{ .target = t.lanes.items[0].id, .op = .flip } });
    const b = try station.Curves.of(arena.allocator(), t, &t.devices.items[0]);
    try testing.expect(a.key != b.key);
}

test "station: 3DAW's own wavetables are the ones that sound" {
    if (!station.available) return error.SkipZigTest;
    var first: [2][]f32 = undefined;
    for (&first, [_]f32{ 0, 5 }) |*o, table| {
        var r = try Rig.init();
        defer r.deinit();
        r.set(S.oscType(0, 0), 2);
        r.set(S.wt0, table);
        r.set(S.at(0, S.s.drift), 0);
        r.build();
        o.* = try r.note(45, 0.8, 12_000);
    }
    defer for (first) |x| gpa.free(x);
    var diff: f64 = 0;
    for (first[0], first[1]) |a, b| diff = @max(diff, @abs(a - b));
    try testing.expect(diff > 0.05);
}

test "station: tuning within 2 cents, bend range, sustain pedal, per-note tuning, silence after release" {
    if (!station.available) return error.SkipZigTest;
    for ([_]u8{ 33, 57, 81 }) |key| {
        var r = try Rig.init();
        defer r.deinit();
        r.set(S.at(0, S.s.drift), 0);
        r.build();
        const x = try r.note(key, 0.8, 24_000);
        defer gpa.free(x);
        const hz = 440 * std.math.exp2((@as(f64, @floatFromInt(key)) - 69) / 12);
        const c = cents(pitchNear(x[4000..], hz), hz);
        try testing.expect(@abs(c) < 2);
        // whole-channel bend up = the range's default
        var b: [24_000]f32 = undefined;
        var b2: [24_000]f32 = undefined;
        const up = r.p[S.at(0, S.s.bend_up)];
        r.run(&.{.{ .offset = 0, .kind = .bend, .value = 1 }}, &b, &b2);
        const bhz = hz * std.math.exp2(up / 12);
        try testing.expect(@abs(cents(pitchNear(b[8000..], bhz), bhz)) < 3);
        // the note's own tuning (MPE / note expression), half a semitone
        r.run(&.{ .{ .offset = 0, .kind = .bend, .value = 0 }, .{ .offset = 1, .kind = .expr, .expr = .tuning, .key = key, .note_id = 1, .value = 0.5 } }, &b, &b2);
        const thz = hz * std.math.exp2(0.5 / 12.0);
        try testing.expect(@abs(cents(pitchNear(b[8000..], thz), thz)) < 3);
        // pedal down, key up: still sounding; pedal up: silent
        r.run(&.{ .{ .offset = 0, .kind = .cc, .cc = 64, .value = 1 }, .{ .offset = 40, .kind = .off, .key = key, .note_id = 1 } }, &b, &b2);
        try testing.expect(rms(b[20_000..]) > 0.01);
        r.run(&.{.{ .offset = 0, .kind = .cc, .cc = 64, .value = 0 }}, &b, &b2);
        r.run(&.{}, &b, &b2);
        try testing.expect(peak(b[12_000..]) < 1e-4);
        try testing.expectEqual(@as(f32, 0), r.s.voices);
    }
}

test "station: a 3DAW macro on a station parameter is heard" {
    if (!station.available) return error.SkipZigTest;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var lv: [2]f64 = undefined;
    for (&lv, [_]f32{ 0, 1 }) |*y, m| {
        var s = try song();
        defer s.p.deinit(gpa);
        const mac = (try s.p.apply(gpa, .{ .add_modulator = .{ .track = s.track, .kind = .macro } })).created;
        _ = try s.p.apply(gpa, .{ .set_macro_value = .{ .modulator = mac, .value = m } });
        _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = mac, .addr = .{ .owner = s.dev, .param = S.volume }, .depth = -0.5, .bipolar = false } });
        const off = try engine.Offline.prepare(gpa, &s.p, &store, null);
        defer off.destroy();
        const got = try off.render(.{ .end = q(2) }, null);
        defer for (got) |c| gpa.free(c);
        y.* = rms(got[0]);
    }
    try testing.expect(lv[0] > 0.01 and lv[1] < lv[0] * 0.5);
}

test "station and specimen: a preview pressed and let go within one block does not hang" {
    for ([_]core.project.DeviceKind{ .station, .specimen }) |kind| {
        if (kind == .station and !station.available) continue;
        var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
        defer p.deinit(gpa);
        const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T"), .kind = .midi } })).created;
        _ = try p.apply(gpa, .{ .set_instrument = .{ .track = t, .kind = kind } });
        var store = io.MediaStore.init(gpa, testing.io);
        defer store.deinit();
        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
        defer e.destroy();
        try e.publish(&p, &store);
        var l: [512]f32 = undefined;
        var r: [512]f32 = undefined;
        try testing.expect(e.audition(t, 72, 0.8, true));
        try testing.expect(e.audition(t, 72, 0, false));
        for (0..400) |_| e.processCycle(&.{}, &l, &r); // 4 s: past any release
        try testing.expect(peak(&l) < 1e-4);
        // and a held one sounds
        try testing.expect(e.audition(t, 72, 0.8, true));
        for (0..20) |_| e.processCycle(&.{}, &l, &r);
        try testing.expect(peak(&l) > 1e-3);
    }
}

test "station: MPE bends one channel's note and leaves the other alone" {
    if (!station.available) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    r.set(S.at(0, S.s.drift), 0);
    r.set(S.mpe, 1);
    r.build();
    var b: [24_000]f32 = undefined;
    var b2: [24_000]f32 = undefined;
    r.run(&.{ .{ .offset = 0, .kind = .on, .key = 57, .value = 0.8, .note_id = 1, .ch = 1 }, .{ .offset = 0, .kind = .on, .key = 64, .value = 0.8, .note_id = 2, .ch = 2 } }, &b, &b2);
    const lo: f64 = 220;
    const hi = 440 * std.math.exp2(-5.0 / 12.0);
    try testing.expect(@abs(cents(pitchNear(b[8000..], lo), lo)) < 3);
    // +2 semitones of the MPE range of 48 on channel 1
    r.run(&.{.{ .offset = 0, .kind = .bend, .ch = 1, .value = 2.0 / 48.0 }}, &b, &b2);
    const bent = lo * std.math.exp2(2.0 / 12.0);
    try testing.expect(@abs(cents(pitchNear(b[8000..], bent), bent)) < 5);
    try testing.expect(@abs(cents(pitchNear(b[8000..], hi), hi)) < 3);
    try testing.expect(tone(b[8000..], bent) > 10 * tone(b[8000..], lo));
}

test "station: in tune at 44.1, 88.2 and 96 kHz" {
    if (!station.available) return error.SkipZigTest;
    for ([_]f64{ 44_100, 88_200, 96_000 }) |sr| {
        var r = try Rig.init();
        defer r.deinit();
        r.s.* = station.Station.init(sr);
        r.s.dev = 7;
        r.set(S.at(0, S.s.drift), 0);
        r.build();
        const x = try r.note(69, 0.8, 40_000);
        defer gpa.free(x);
        const seen = 440 * 48_000 / sr; // `tone` counts in 48 kHz samples
        try testing.expect(@abs(cents(pitchNear(x[8000..], seen), seen)) < 2);
    }
}

test "station: a high saw has no audible aliases; no DC" {
    if (!station.available) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    r.set(S.at(0, S.s.type1), 0); // no filter
    r.set(S.at(0, S.s.drift), 0);
    r.set(S.oscParam(0, 0, 0), 1); // saw 100 %
    r.build();
    const key = 96; // 2093 Hz
    const x = try r.note(key, 1, 48_000);
    defer gpa.free(x);
    const y = x[8000..];
    const f0 = 440 * std.math.exp2(@as(f64, key - 69) / 12);
    const base = tone(y, f0);
    var dc: f64 = 0;
    for (y) |v| dc += v;
    dc /= @floatFromInt(y.len);
    try testing.expect(@abs(dc) < 2e-3);
    // images of the harmonics above 24 kHz fold to 48 kHz − n f0
    var worst: f64 = 0;
    var n: f64 = @ceil(24_000 / f0);
    while (n * f0 < 47_000) : (n += 1) {
        const a = 48_000 - n * f0;
        if (a > 100 and a < 16_000) worst = @max(worst, tone(y, a));
    }
    const db = 20 * std.math.log10(worst / base);
    std.debug.print("\n[station] C7 saw: worst alias below 16 kHz {d:.1} dB under the fundamental, DC {d:.5}\n", .{ db, dc });
    try testing.expect(db < -55);
}

test "station: a structure change while a note is held keeps it sounding without a click; engines are freed" {
    if (!station.available) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    r.set(S.at(0, S.s.drift), 0);
    r.build();
    const a = try r.note(45, 0.8, 9600);
    defer gpa.free(a);
    var step: f32 = 0;
    for (a[4801..], a[4800 .. a.len - 1]) |x, y| step = @max(step, @abs(x - y));
    r.set(S.fxType(0), 5); // a distortion is inserted
    r.build();
    try testing.expectEqual(@as(usize, 2), r.s.all.items.len);
    var l: [9600]f32 = undefined;
    var rr: [9600]f32 = undefined;
    const before = core.rt.tripwire.read();
    r.run(&.{}, &l, &rr);
    if (before) |b| try testing.expectEqual(core.rt.tripwire.total(b), core.rt.tripwire.total(core.rt.tripwire.read().?));
    try testing.expect(rms(l[0..2400]) > 0.01 and rms(l[7200..]) > 0.01);
    var jump: f32 = @abs(l[0] - a[a.len - 1]);
    for (l[1..1500], l[0..1499]) |x, y| jump = @max(jump, @abs(x - y));
    try testing.expect(jump < 4 * step + 0.1);
    r.set(S.at(0, S.s.cutoff1), 300);
    r.build(); // same structure: same engine; the first one has faded out and goes
    try testing.expectEqual(@as(usize, 1), r.s.all.items.len);
}

test "station: every oscillator and effect type runs, finite and bounded, and allocates nothing while playing" {
    if (!station.available) return error.SkipZigTest;
    var l: [9600]f32 = undefined;
    var rr: [9600]f32 = undefined;
    for (0..S.osc_types.len) |t| if (S.oscAvailable(t)) {
        var r = try Rig.init();
        defer r.deinit();
        r.set(S.oscType(0, 0), @floatFromInt(t));
        r.build();
        const before = core.rt.tripwire.read();
        r.run(&.{.{ .offset = 0, .kind = .on, .key = 50, .value = 0.8, .note_id = 1 }}, &l, &rr);
        if (before) |b| if (core.rt.tripwire.total(b) != core.rt.tripwire.total(core.rt.tripwire.read().?)) {
            std.debug.print("\n[station] oscillator type {d} is not realtime safe\n", .{t});
            return error.NotRealtimeSafe;
        };
        const pk = peak(&l);
        if (!(pk > 0.003 and pk < 4)) {
            std.debug.print("\n[station] oscillator type {d}: peak {d:.4}\n", .{ t, pk });
            return error.BadLevel;
        }
    };
    for (1..S.fx_types.len) |t| if (S.fxAvailable(t)) {
        var r = try Rig.init();
        defer r.deinit();
        r.set(S.fxType(6), @floatFromInt(t));
        r.build();
        const before = core.rt.tripwire.read();
        r.run(&.{.{ .offset = 0, .kind = .on, .key = 50, .value = 0.8, .note_id = 1 }}, &l, &rr);
        // each parameter of the effect moved while it plays
        for (0..12) |k| r.p[S.fxParam(6, k)] = 1 - r.p[S.fxParam(6, k)];
        r.run(&.{}, &l, &rr);
        for (0..12) |k| r.p[S.fxParam(6, k)] = 0.3;
        r.run(&.{}, &l, &rr);
        if (before) |b| if (core.rt.tripwire.total(b) != core.rt.tripwire.total(core.rt.tripwire.read().?)) {
            std.debug.print("\n[station] effect type {d} is not realtime safe\n", .{t});
            return error.NotRealtimeSafe;
        };
        for (l) |v| try testing.expect(std.math.isFinite(v));
    };
}

test "station: every type sounds the same built later and beside another station" {
    if (!station.available) return error.SkipZigTest;
    const n_osc = S.osc_types.len;
    const n_fx = S.fx_types.len;
    const n_ws: usize = @intFromFloat(F.specs(.station)[S.at(0, S.s.shaper)].max + 1);
    const total = n_osc + n_fx + n_ws;
    const first = try gpa.alloc(u64, total);
    defer gpa.free(first);
    var l: [6400]f32 = undefined;
    var rr: [6400]f32 = undefined;
    var bad: usize = 0;
    for (0..2) |pass| {
        // the engine once took its seed from the clock's second: cross one
        if (pass == 1) try testing.io.sleep(.fromMilliseconds(1100), .awake);
        for (0..total) |i| {
            var r = try Rig.init();
            defer r.deinit();
            var what: []const u8 = undefined;
            if (i < n_osc) {
                if (!S.oscAvailable(i)) continue;
                what = "oscillator";
                r.set(S.oscType(0, 0), @floatFromInt(i));
                r.set(S.at(0, S.s.drift), 0.5);
            } else if (i < n_osc + n_fx) {
                if (i == n_osc or !S.fxAvailable(i - n_osc)) continue;
                what = "effect";
                r.set(S.fxType(6), @floatFromInt(i - n_osc));
                for (0..12) |k| r.p[S.fxParam(6, k)] = 0.6;
            } else {
                what = "shaper";
                r.set(S.at(0, S.s.shaper), @floatFromInt(i - n_osc - n_fx));
                r.set(S.at(0, S.s.drive), 12);
            }
            r.build();
            var other = try Rig.init();
            defer other.deinit();
            other.set(S.oscType(0, 0), 9);
            if (pass == 1) other.build();
            const on: dsp.inst.Ev = .{ .offset = 0, .kind = .on, .key = 50, .value = 0.8, .note_id = 1, .tick = 0 };
            var h: std.hash.Wyhash = .init(0);
            for (0..3) |k| {
                if (pass == 1) other.run(if (k == 0) &.{on} else &.{}, &l, &rr);
                r.run(if (k == 0) &.{on} else &.{}, &l, &rr);
                h.update(std.mem.sliceAsBytes(&l));
                h.update(std.mem.sliceAsBytes(&rr));
            }
            const v = h.final();
            if (pass == 0) first[i] = v else if (first[i] != v) {
                std.debug.print("\n[station] {s} type {d} differs when built later\n", .{ what, i });
                bad += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "station: the filter routing the patch view draws is the one that is heard" {
    if (!station.available) return error.SkipZigTest;
    var l: [9600]f32 = undefined;
    var rr: [9600]f32 = undefined;
    // filter 1 lets nothing of the note through, filter 2 is off: what is heard went past filter 1
    const Case = struct { cfg: f32, route: f32, heard: bool };
    for ([_]Case{
        .{ .cfg = 0, .route = 0, .heard = false }, .{ .cfg = 0, .route = 1, .heard = false }, // serial: "Both" is filter 1
        .{ .cfg = 0, .route = 2, .heard = true }, .{ .cfg = 2, .route = 2, .heard = false }, // Serial 3: filter 2 feeds back only
        .{ .cfg = 3, .route = 0, .heard = false }, .{ .cfg = 3, .route = 1, .heard = true }, .{ .cfg = 3, .route = 2, .heard = true },
    }) |k| {
        var r = try Rig.init();
        defer r.deinit();
        r.set(S.at(0, S.s.type1), 2);
        r.set(S.at(0, S.s.cutoff1), 60);
        r.set(S.at(0, S.s.type2), 0);
        r.set(S.at(0, S.s.config), k.cfg);
        r.set(S.at(0, S.s.mix + 3), k.route);
        r.build();
        const on: dsp.inst.Ev = .{ .offset = 0, .kind = .on, .key = 72, .value = 0.8, .note_id = 1, .tick = 0 };
        r.run(&.{on}, &l, &rr);
        r.run(&.{}, &l, &rr);
        var e: f32 = 0;
        for (l) |x| e += x * x;
        try testing.expectEqual(k.heard, 10 * std.math.log10(e / l.len + 1e-12) > -60);
    }
}

test "station: cost per voice and to build an engine" {
    if (!station.available) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    const t0 = std.Io.Clock.awake.now(testing.io);
    r.build();
    const t1 = std.Io.Clock.awake.now(testing.io);
    var l: [4800]f32 = undefined;
    var rr: [4800]f32 = undefined;
    var evs: [16]dsp.inst.Ev = undefined;
    for (&evs, 0..) |*e, i| e.* = .{ .offset = 0, .kind = .on, .key = @intCast(40 + 2 * i), .value = 0.5, .note_id = @intCast(i) };
    r.run(&evs, &l, &rr);
    const t2 = std.Io.Clock.awake.now(testing.io);
    for (0..10) |_| r.run(&.{}, &l, &rr);
    const t3 = std.Io.Clock.awake.now(testing.io);
    const us: f64 = @as(f64, @floatFromInt(t2.durationTo(t3).nanoseconds)) / 1000;
    std.debug.print("\n[station] engine built in {d:.1} ms; 16 voices (saw + filter): {d:.2} % of one core per voice at 48 kHz\n", .{ @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6, us / 1e6 / 16 * 100 });
    try testing.expectEqual(@as(f32, 16), r.s.voices);
}

test "station: without the engine the device is there, silent and saved" {
    if (station.available) return error.SkipZigTest;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var s = try song();
    defer s.p.deinit(gpa);
    const off = try engine.Offline.prepare(gpa, &s.p, &store, null);
    defer off.destroy();
    const got = try off.render(.{ .end = q(1) }, null);
    defer for (got) |c| gpa.free(c);
    try testing.expectEqual(@as(f32, 0), peak(got[0]));
}

test "station: every preset sounds, with sane level, no DC, no clipping, and ends" {
    if (!station.available) return error.SkipZigTest;
    const show = std.c.getenv("TDAW_PRESETS") != null;
    var bad: usize = 0;
    for (&S.presets.all) |*pr| {
        var r = try Rig.init();
        defer r.deinit();
        pr.params(&r.p);
        r.build();
        // a chord for what is played in chords, one note for the rest; 2 s held, 1 s after
        const chord: []const u8 = switch (pr.cat) {
            .pad, .keys => &.{ 0, 4, 7 },
            else => &.{0},
        };
        const n = 96_000;
        const x = try gpa.alloc(f32, n + 48_000);
        defer gpa.free(x);
        const y = try gpa.alloc(f32, n + 48_000);
        defer gpa.free(y);
        var on: [3]dsp.inst.Ev = undefined;
        var off: [3]dsp.inst.Ev = undefined;
        for (chord, 0..) |c, i| {
            on[i] = .{ .offset = 0, .kind = .on, .key = pr.key + c, .value = 0.8, .note_id = @intCast(i + 1) };
            off[i] = .{ .offset = 0, .kind = .off, .key = pr.key + c, .value = 0, .note_id = @intCast(i + 1) };
        }
        r.run(on[0..chord.len], x[0..n], y[0..n]);
        r.run(off[0..chord.len], x[n..], y[n..]);
        const pk = @max(peak(x), peak(y));
        // loudest 400 ms (left + right power)
        var loud: f64 = 0;
        var at: usize = 0;
        while (at + 19_200 <= n) : (at += 4_800) loud = @max(loud, @sqrt((std.math.pow(f64, rms(x[at..][0..19_200]), 2) + std.math.pow(f64, rms(y[at..][0..19_200]), 2)) / 2));
        var dc: f64 = 0;
        for (x, y) |a, b| dc += a + b;
        dc /= @floatFromInt(2 * x.len);
        const pk_db = 20 * std.math.log10(@max(1e-9, pk));
        const ld = 20 * std.math.log10(@max(1e-9, loud));
        const lo: f64 = if (pr.cat == .drums) -34 else -26;
        const ok = std.math.isFinite(pk) and pk_db < -1 and pk_db > -22 and ld > lo and ld < @as(f64, if (pr.cat == .drums) -8 else -11) and @abs(dc) < 0.004;
        bad += @intFromBool(!ok);
        if (show or !ok) std.debug.print("{s} {s:<8} {s:<18} peak {d:>6.1} dB  loud {d:>6.1} dB  dc {d:.5}\n", .{ if (ok) "ok " else "BAD", @tagName(pr.cat), pr.name, pk_db, ld, dc });
    }
    try testing.expectEqual(@as(usize, 0), bad);
}
