//! Native instruments in the engine (docs/instruments.md): sampler, drum rack and specimen synth
//! through graph compile + Renderer; offline == realtime (single thread and parallel, odd block
//! sizes), pad sends into a return, pad-param automation, specimen readouts, RT tripwire.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const engine = @import("engine.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Name = core.Name;
const P = core.project;
const F = core.fx;

fn q(beats: f64) core.Tick {
    return core.time.quarters(beats);
}

/// Media 1: a 220 Hz saw-ish tone (1 s), media 2: a short noise burst with a decay (drum hit).
fn putMedia(store: *io.MediaStore, p: *core.Project) !void {
    {
        const n = 48_000;
        const ch = try gpa.alloc([]f32, 1);
        ch[0] = try gpa.alloc(f32, n);
        for (ch[0], 0..) |*x, i| {
            const t: f32 = @floatFromInt(i);
            x.* = 0.4 * @sin(t * 2 * std.math.pi * 220 / 48_000) + 0.15 * @sin(t * 2 * std.math.pi * 660 / 48_000);
        }
        _ = try store.put(1, 48_000, ch);
        _ = try p.addMedia(gpa, "media/0001-tone.wav", 48_000, 1, n);
    }
    {
        const n = 12_000;
        const ch = try gpa.alloc([]f32, 2);
        ch[0] = try gpa.alloc(f32, n);
        ch[1] = try gpa.alloc(f32, n);
        var seed: u32 = 99;
        for (ch[0], ch[1], 0..) |*l, *r, i| {
            seed = seed *% 1664525 +% 1013904223;
            const w = @as(f32, @floatFromInt(seed >> 9)) / 8388608.0 - 1;
            const env = @exp(-@as(f32, @floatFromInt(i)) / 2000);
            l.* = w * env * 0.6;
            r.* = w * env * 0.5;
        }
        _ = try store.put(2, 48_000, ch);
        _ = try p.addMedia(gpa, "media/0002-hit.wav", 48_000, 2, n);
    }
}

const Song = struct { p: core.Project, sampler: core.Id, drums: core.Id, specimen: core.Id, pad0: core.Id, ret: core.Id };

fn song(store: *io.MediaStore, send_a: f32) !Song {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    errdefer p.deinit(gpa);
    try putMedia(store, &p);
    _ = try P.ensureMain(&p, gpa);
    const ret = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Return A") } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = ret, .role = .ret } });
    // sampler: one looped zone, two notes (one glides in mono mode)
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } })).created;
    const s = (try p.apply(gpa, .{ .set_instrument = .{ .track = t1, .kind = .sampler } })).created;
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = s, .media = 1, .root = 57, .loop = true, .loop_start = 4800, .loop_end = 43_200, .xfade = 1200 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = s, .param = F.sampler.filter, .value = 2 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = s, .param = F.sampler.fenv, .value = 3 } });
    const c1 = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t1, .start = 0, .length = q(8) } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c1, .tick = 0, .length = q(3), .key = 57 } });
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c1, .tick = q(1), .length = q(2), .key = 64, .velocity = 0.5 } });
    // drum rack: pads 0 and 1 share a choke group; pad 0 sends to return A; its gain is automated
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Drums"), .kind = .midi } })).created;
    const d = (try p.apply(gpa, .{ .set_instrument = .{ .track = t2, .kind = .drums } })).created;
    const pads = p.tracks.items[p.trackIndex(t2).?].pads.items;
    const pad0 = pads[0].id;
    const pad1 = pads[1].id;
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = d, .media = 2, .pad = 0 } });
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = d, .media = 2, .pad = 1 } });
    _ = try p.apply(gpa, .{ .set_pad = .{ .pad = pad0, .choke = 1 } });
    _ = try p.apply(gpa, .{ .set_pad = .{ .pad = pad1, .choke = 1 } });
    _ = try p.apply(gpa, .{ .set_pad_param = .{ .pad = pad0, .param = F.pad.send_a, .value = send_a } });
    _ = try p.apply(gpa, .{ .set_pad_param = .{ .pad = pad1, .param = F.pad.filter, .value = 2 } });
    _ = try p.apply(gpa, .{ .set_pad_param = .{ .pad = pad1, .param = F.pad.crush, .value = 6 } });
    const c2 = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t2, .start = 0, .length = q(8) } })).created;
    for (0..12) |i| _ = try p.apply(gpa, .{ .add_note = .{ .clip = c2, .tick = q(@as(f64, @floatFromInt(i)) * 0.5), .length = q(0.25), .key = if (i % 3 == 2) 37 else 36 } });
    const pl = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t2, .addr = .{ .owner = pad0, .param = F.pad.gain } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = pl, .tick = 0, .value = 0.8 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = pl, .tick = q(6), .value = 0.2 } });
    // specimen: morph automated, a chord, LFO on the cutoff, unison
    const t3 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Alien"), .kind = .midi } })).created;
    const sp = (try p.apply(gpa, .{ .set_instrument = .{ .track = t3, .kind = .specimen } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = sp, .param = F.specimen.unison, .value = 3 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = sp, .param = F.specimen.lfo_target, .value = 2 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = sp, .param = F.specimen.lfo_rate, .value = 3 } });
    const ml = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t3, .addr = .{ .owner = sp, .param = F.specimen.morph } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = ml, .tick = 0, .value = 0 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = ml, .tick = q(6), .value = 1 } });
    const c3 = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t3, .start = 0, .length = q(8) } })).created;
    for ([_]u8{ 48, 55, 63 }) |k| _ = try p.apply(gpa, .{ .add_note = .{ .clip = c3, .tick = q(0.5), .length = q(4), .key = k, .velocity = 0.7 } });
    return .{ .p = p, .sampler = s, .drums = d, .specimen = sp, .pad0 = pad0, .ret = ret };
}

fn offline(p: *const core.Project, store: *io.MediaStore, beats: f64) ![2][]f32 {
    const off = try engine.Offline.prepare(gpa, p, store, null);
    defer off.destroy();
    return off.render(.{ .end = q(beats) }, null);
}

fn freeOut(o: [2][]f32) void {
    for (o) |c| gpa.free(c);
}

test "instruments: sampler + drum rack + specimen render; offline == realtime (single thread and 4 workers, odd blocks)" {
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var s = try song(&store, 0.6);
    defer s.p.deinit(gpa);
    const got = try offline(&s.p, &store, 4);
    defer freeOut(got);
    const pk = dsp.meter.peak(got[0]);
    try testing.expect(pk > 0.05 and pk < 4);
    for ([_]u32{ 0, 4 }) |nw| {
        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000, .workers = nw });
        defer e.destroy();
        try e.publish(&s.p, &store);
        try e.transport(.play);
        const rl = try gpa.alloc(f32, got[0].len);
        defer gpa.free(rl);
        const rr = try gpa.alloc(f32, got[0].len);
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
        if (before) |b| {
            const a = core.rt.tripwire.read().?;
            try testing.expectEqual(core.rt.tripwire.total(b), core.rt.tripwire.total(a));
        }
        try testing.expectEqualSlices(f32, got[0], rl);
        try testing.expectEqualSlices(f32, got[1], rr);
    }
    std.debug.print("\n[instruments] sampler + drums + specimen: peak {d:.3}; realtime (1 and 4 workers, odd blocks) == offline\n", .{pk});
}

test "instruments: drum pad send A reaches the return; pad-0 gain automation fades its hits" {
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var a = try song(&store, 0);
    defer a.p.deinit(gpa);
    var store2 = io.MediaStore.init(gpa, testing.io);
    defer store2.deinit();
    var b = try song(&store2, 1);
    defer b.p.deinit(gpa);
    // only the drums (and the return) play
    for ([_]*Song{ &a, &b }) |x| for (x.p.tracks.items) |t| {
        if (t.role != .normal) continue;
        if (!std.mem.eql(u8, t.name.slice(), "Drums")) _ = try x.p.apply(gpa, .{ .set_track_mute = .{ .track = t.id, .on = true } });
    };
    const oa = try offline(&a.p, &store, 6);
    defer freeOut(oa);
    const ob = try offline(&b.p, &store2, 6);
    defer freeOut(ob);
    // the difference is exactly the send (into a return without devices)
    var diff: f32 = 0;
    for (oa[0], ob[0]) |x, y| diff = @max(diff, @abs(x - y));
    try testing.expect(diff > 0.05);
    // pad 0 at beat 0 (gain 0 dB) vs beat 5 (automation at 0.3 → −30 dB)
    const early = dsp.meter.peak(oa[0][0..6000]);
    const late = dsp.meter.peak(oa[0][120_000..126_000]);
    try testing.expect(early > 0.1 and late < early / 10);
    std.debug.print("\n[instruments] pad send A → return: max diff {d:.3}; pad-0 gain lane: hit {d:.3} → {d:.4}\n", .{ diff, early, late });
}
