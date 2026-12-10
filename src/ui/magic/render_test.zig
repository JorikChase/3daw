//! D110 3MAGIC sound pipeline, rendered: a looping pattern on a source track, balls travelling a
//! waterway (musical delay), a pitch vial, and the output track's instrument (a Specimen stub
//! patch) playing the arrivals. Offline renders must be non-silent and bit-identical.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const engine = @import("engine");
const flow = @import("flow.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Name = core.Name;

fn q(beats: f64) core.Tick {
    return @intFromFloat(@round(beats * @as(f64, @floatFromInt(core.time.ticks_per_quarter))));
}

const Song = struct { p: core.Project, out: core.Id, arr_clip: core.Id, first_tick: core.Tick };

/// Source track (no instrument, a 1-bar pattern looping over 4 bars) → trace → arrivals written to
/// an ordinary MIDI clip on the output track (Specimen).
fn build(cfg: flow.Config) !Song {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    errdefer p.deinit(gpa);
    _ = try core.project.ensureMain(&p, gpa);
    const src = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("3MAGIC Source"), .kind = .midi } })).created;
    const pc = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = src, .start = 0, .length = q(16), .name = Name.from("3MAGIC pattern") } })).created;
    _ = try p.apply(gpa, .{ .set_clip_loop = .{ .clip = pc, .on = true, .start = 0, .end = q(4) } });
    var buf: [16]core.project.NewNote = undefined;
    const n = flow.patternNotes("X...x...x.x.x...", 48, &buf);
    _ = try p.apply(gpa, .{ .add_notes = .{ .clip = pc, .notes = buf[0..n] } });
    const out = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("3MAGIC Out"), .kind = .midi } })).created;
    _ = try p.apply(gpa, .{ .set_instrument = .{ .track = out, .kind = .specimen } });

    var m = try flow.testMap(gpa);
    defer m.deinit();
    var tr = try flow.trace(gpa, &m, cfg);
    defer tr.deinit(gpa);
    var em: std.ArrayList(flow.Emission) = .empty;
    defer em.deinit(gpa);
    try flow.emissions(gpa, &p, src, 0, &em);
    var arr: std.ArrayList(core.project.NewNote) = .empty;
    defer arr.deinit(gpa);
    try flow.arrivals(gpa, em.items, &tr, cfg, &arr);
    const ac = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = out, .start = 0, .length = q(32), .name = Name.from("3MAGIC arrivals") } })).created;
    _ = try p.apply(gpa, .{ .set_clip_loop = .{ .clip = ac, .on = false, .start = 0, .end = q(32) } });
    _ = try p.apply(gpa, .{ .add_notes = .{ .clip = ac, .notes = arr.items } });
    return .{ .p = p, .out = out, .arr_clip = ac, .first_tick = arr.items[0].tick };
}

fn render(p: *const core.Project, store: *io.MediaStore, end: core.Tick) ![2][]f32 {
    const off = try engine.Offline.prepare(gpa, p, store, null);
    defer off.destroy();
    return off.render(.{ .end = end }, null);
}

fn free2(o: [2][]f32) void {
    for (o) |c| gpa.free(c);
}

/// First sample index whose magnitude exceeds `thr`.
fn onset(x: []const f32, thr: f32) ?usize {
    for (x, 0..) |v, i| if (@abs(v) > thr) return i;
    return null;
}

test "3MAGIC: 4-bar offline render is non-silent, bit-identical twice; note-on = emit + travel" {
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const cfg = flow.Config{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .snap = 1 };
    var s = try build(cfg);
    defer s.p.deinit(gpa);
    const a = try render(&s.p, &store, q(16));
    defer free2(a);
    const b = try render(&s.p, &store, q(16));
    defer free2(b);
    const pk = dsp.meter.peak(a[0]);
    try testing.expect(pk > 0.01);
    try testing.expectEqualSlices(f32, a[0], b[0]);
    try testing.expectEqualSlices(f32, a[1], b[1]);
    // snapped travel on a 10-tile flat waterway = 6 beats: the first sound starts at beat 6
    try testing.expectEqual(q(6), s.first_tick);
    const on = onset(a[0], 1e-4).?;
    const want: usize = 6 * 24_000; // 6 beats at 120 bpm, 48 kHz
    try testing.expect(on >= want and on < want + 480);
    std.debug.print("\n[3magic] 4-bar render: peak {d:.3}, first note at sample {d} (beat 6), bit-identical twice\n", .{ pk, on });
}

test "3MAGIC: a pitch vial on the waterway changes the pitch the output plays" {
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var s0 = try build(.{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .snap = 1 });
    defer s0.p.deinit(gpa);
    const vials = [_]flow.Vial{.{ .x = 7, .y = 5, .kind = .pitch, .value = 12 }};
    var s1 = try build(.{ .src = .{ 2, 5 }, .out = .{ 12, 5 }, .snap = 1, .vials = &vials });
    defer s1.p.deinit(gpa);
    const t0 = &s0.p.tracks.items[s0.p.trackIndex(s0.out).?];
    const t1 = &s1.p.tracks.items[s1.p.trackIndex(s1.out).?];
    try testing.expectEqual(@as(u8, 48), t0.notes.items[0].key);
    try testing.expectEqual(@as(u8, 60), t1.notes.items[0].key);
    const a = try render(&s0.p, &store, q(8));
    defer free2(a);
    const b = try render(&s1.p, &store, q(8));
    defer free2(b);
    // an octave up: about twice the zero crossings over the first held note
    const st: usize = 6 * 24_000 + 2400;
    const pa = period(a[0][st .. st + 9600]);
    const pb = period(b[0][st .. st + 9600]);
    std.debug.print("\n[3magic] pitch vial +12: period {d} -> {d} samples\n", .{ pa, pb });
    const r = @as(f32, @floatFromInt(pa)) / @as(f32, @floatFromInt(pb));
    try testing.expect(r > 1.9 and r < 2.1);
}

/// Fundamental period (samples): the first autocorrelation peak within 90% of the best one.
fn period(x: []const f32) usize {
    const n = x.len / 2;
    var corr: [1200]f32 = @splat(0);
    var best: f32 = 0;
    for (40..1200) |lag| {
        var acc: f32 = 0;
        for (0..n) |i| acc += x[i] * x[i + lag];
        corr[lag] = acc;
        best = @max(best, acc);
    }
    for (41..1199) |lag| {
        if (corr[lag] >= 0.9 * best and corr[lag] >= corr[lag - 1] and corr[lag] >= corr[lag + 1]) return lag;
    }
    return 0;
}
