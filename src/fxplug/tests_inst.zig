//! D71 (plugins-2): the native instruments and Tune as plugins, through 3DAW's own host.
//!   * golden: Sampler, Drum Rack and Specimen played by the plugin == the 3DAW engine playing
//!     the same instrument + notes (samples written as float WAVs, so both decode the same data);
//!   * state = a 3daw-instrument preset both ways (factory presets load too); samples stay
//!     referenced by path; a missing file keeps its zone and shows in "Missing Samples";
//!   * Drum Rack multi-out: a pad routed to "Pad Out 1" plays there and not on the main output;
//!   * Tune reports its Mix latency (D92: 210 ms) for PDC, and nulls against the engine.
const std = @import("std");
const core = @import("core");
const io = @import("io");
const engine = @import("engine");
const plugins = @import("plugins");
const opts = @import("fxplug_test");
const params = @import("params.zig");
const plugin = @import("plugin.zig");
const instplug = @import("instplug.zig");

const testing = std.testing;
const gpa = testing.allocator;
const P = core.project;
const F = core.fx;
const T = plugins.types;
const ip = io.inst_preset;
const k = engine.plugins.clap_abi;
const SR: f64 = 48_000;
const BLOCK: u32 = 512;
const Kind = params.Kind;

fn info(comptime kind: Kind) plugins.Info {
    const m = plugin.meta(kind);
    return .{ .format = .clap, .uid = m.id, .name = m.name, .path = @field(opts, @tagName(kind)) };
}
fn load(comptime kind: Kind) !*plugins.Instance {
    return plugins.host.loadInfo(gpa, info(kind), SR, BLOCK, .{ .offline = true });
}

// ---------------------------------------------------------------- samples (float WAVs)

const Samples = struct {
    dir: []const u8,
    tone_path: []const u8,
    hit_path: []const u8,
    tone: []f32,
    hit: [2][]f32,
    fn deinit(s: *Samples) void {
        gpa.free(s.tone);
        gpa.free(s.hit[0]);
        gpa.free(s.hit[1]);
        gpa.free(s.tone_path);
        gpa.free(s.hit_path);
        gpa.free(s.dir);
    }
};

fn samples() !Samples {
    const dir = try std.fmt.allocPrint(gpa, "/tmp/3daw-instplug-{d}", .{plugins.sys.getpid()});
    const tone = try gpa.alloc(f32, 48_000);
    for (tone, 0..) |*x, i| {
        const t: f32 = @floatFromInt(i);
        x.* = 0.4 * @sin(t * 2 * std.math.pi * 220 / 48_000) + 0.15 * @sin(t * 2 * std.math.pi * 660 / 48_000);
    }
    const hl = try gpa.alloc(f32, 12_000);
    const hr = try gpa.alloc(f32, 12_000);
    var seed: u32 = 99;
    for (hl, hr, 0..) |*l, *r, i| {
        seed = seed *% 1664525 +% 1013904223;
        const w = @as(f32, @floatFromInt(seed >> 9)) / 8388608.0 - 1;
        const env = @exp(-@as(f32, @floatFromInt(i)) / 2000);
        l.* = w * env * 0.6;
        r.* = w * env * 0.5;
    }
    const tp = try std.fmt.allocPrint(gpa, "{s}/tone.wav", .{dir});
    const hp = try std.fmt.allocPrint(gpa, "{s}/hit.wav", .{dir});
    for ([_]struct { []const u8, []const []const f32 }{ .{ tp, &.{tone} }, .{ hp, &.{ hl, hr } } }) |x| {
        const bytes = try io.wav.write(gpa, x[1], 48_000, .f32);
        defer gpa.free(bytes);
        try plugins.sys.writeFileAtomic(x[0], bytes);
    }
    return .{ .dir = dir, .tone_path = tp, .hit_path = hp, .tone = tone, .hit = .{ hl, hr } };
}

// ---------------------------------------------------------------- notes

/// `id`: the note id the host sends (-1 = none, as MIDI). The specimen seeds unison phases and
/// noise from it, so the golden test passes the engine's own note ids.
const Note = struct { start: u32, end: u32, key: u8, vel: f32, id: i32 = -1 };

fn q(beats: f64) u32 {
    return @intFromFloat(beats * 24_000); // 120 BPM at 48 kHz
}

/// Plugin render with notes (odd block sizes); events carry exact sample offsets.
fn renderPlugin(inst: *plugins.Instance, notes: []const Note, n: usize) ![2][]f32 {
    return renderPluginT(inst, notes, n, true);
}

/// `with_time` false: no transport, as a host that gives none.
fn renderPluginT(inst: *plugins.Instance, notes: []const Note, n: usize, with_time: bool) ![2][]f32 {
    const out = [2][]f32{ try gpa.alloc(f32, n), try gpa.alloc(f32, n) };
    const sizes = [_]usize{ 512, 61, 128, 7, 333, 480 };
    var evs: [64]T.NoteEvent = undefined;
    var pos: usize = 0;
    var bi: usize = 0;
    while (pos < n) : (bi += 1) {
        const m = @min(sizes[bi % sizes.len], n - pos);
        var ne: usize = 0;
        // offs before ons at the same sample
        for (notes) |nt| if (nt.end >= pos and nt.end < pos + m) {
            evs[ne] = .{ .offset = @intCast(nt.end - pos), .kind = .off, .key = nt.key, .note_id = nt.id, .value = 0.5 }; // 3DAW notes release at 0.5 by default
            ne += 1;
        };
        for (notes) |nt| if (nt.start >= pos and nt.start < pos + m) {
            evs[ne] = .{ .offset = @intCast(nt.start - pos), .kind = .on, .key = nt.key, .note_id = nt.id, .value = nt.vel };
            ne += 1;
        };
        std.mem.sort(T.NoteEvent, evs[0..ne], {}, struct {
            fn lt(_: void, a: T.NoteEvent, b: T.NoteEvent) bool {
                return a.offset < b.offset or (a.offset == b.offset and a.kind == .off and b.kind == .on);
            }
        }.lt);
        const outs = [_][]f32{ out[0][pos..][0..m], out[1][pos..][0..m] };
        // D128: the song position, as 3DAW's renderer gives it (120 BPM)
        inst.processEvents(&.{}, &outs, @intCast(m), .{ .notes = evs[0..ne], .transport = if (with_time) .{ .bpm = 120, .beats = @as(f64, @floatFromInt(pos)) / SR * 2 } else null });
        pos += m;
    }
    return out;
}

const Engine = struct {
    p: core.Project,
    store: io.MediaStore,
    track: core.Id,
    dev: core.Id,
    fn deinit(e: *Engine) void {
        e.p.deinit(gpa);
        e.store.deinit();
    }
    fn render(e: *Engine, n: usize) ![2][]f32 {
        const off = try engine.Offline.prepare(gpa, &e.p, &e.store, null);
        defer off.destroy();
        return off.render(.{ .end = core.time.sampleToTick(@floatFromInt(n), 120, SR) }, null);
    }
};

/// A project with one MIDI track playing `kind` with these notes; media 1 = tone, 2 = hit.
fn engineSong(kind: P.DeviceKind, s: *const Samples, notes: []const Note) !Engine {
    var e: Engine = .{ .p = .{ .tempo_bpm = 120, .sample_rate = SR }, .store = .init(gpa, testing.io), .track = 0, .dev = 0 };
    errdefer e.deinit();
    const c1 = try gpa.alloc([]f32, 1);
    c1[0] = try gpa.dupe(f32, s.tone);
    _ = try e.store.put(1, SR, c1);
    _ = try e.p.addMedia(gpa, "media/tone.wav", SR, 1, s.tone.len);
    const c2 = try gpa.alloc([]f32, 2);
    c2[0] = try gpa.dupe(f32, s.hit[0]);
    c2[1] = try gpa.dupe(f32, s.hit[1]);
    _ = try e.store.put(2, SR, c2);
    _ = try e.p.addMedia(gpa, "media/hit.wav", SR, 2, s.hit[0].len);
    e.track = (try e.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("I"), .kind = .midi } })).created;
    e.dev = (try e.p.apply(gpa, .{ .set_instrument = .{ .track = e.track, .kind = kind } })).created;
    const clip = (try e.p.apply(gpa, .{ .add_midi_clip = .{ .track = e.track, .start = 0, .length = core.time.quarters(16) } })).created;
    for (notes) |nt| _ = try e.p.apply(gpa, .{ .add_note = .{ .clip = clip, .tick = core.time.sampleToTick(@floatFromInt(nt.start), 120, SR), .length = core.time.sampleToTick(@floatFromInt(nt.end - nt.start), 120, SR), .key = nt.key, .velocity = nt.vel } });
    return e;
}

/// The engine's track gain at 0 dB / centre (an audio track without devices, output / input).
fn trackGain() ![2]f32 {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = SR };
    defer p.deinit(gpa);
    var store: io.MediaStore = .init(gpa, testing.io);
    defer store.deinit();
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = try gpa.alloc(f32, 64);
    @memset(ch[0], 0.5);
    _ = try store.put(1, SR, ch);
    _ = try p.addMedia(gpa, "media/x.wav", SR, 1, 64);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = core.time.sampleToTick(64, 120, SR) } });
    const r = try engine.renderToBuffers(gpa, &p, &store, .{});
    defer gpa.free(r[0]);
    defer gpa.free(r[1]);
    return .{ r[0][0] / 0.5, r[1][0] / 0.5 };
}

fn nullDb(a: [2][]f32, b: [2][]f32, g: [2]f32, n: usize) f64 {
    var m: f64 = 0;
    for (0..2) |c| for (a[c][0..n], b[c][0..n]) |x, y| {
        m = @max(m, @abs(@as(f64, x) - y / g[c]));
    };
    return if (m == 0) -300 else 20 * std.math.log10(m);
}

fn peak(x: [2][]f32) f32 {
    var m: f32 = 0;
    for (x) |c| for (c) |v| {
        m = @max(m, @abs(v));
    };
    return m;
}

fn free2(x: [2][]f32) void {
    gpa.free(x[0]);
    gpa.free(x[1]);
}

// ---------------------------------------------------------------- tests

test "instruments load through 3DAW's host: params, no audio input, a note port" {
    inline for (.{ Kind.sampler, Kind.drums, Kind.specimen }) |kind| {
        var inst = try load(kind);
        defer inst.deinit();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try testing.expectEqual(params.defs(kind).len, (try inst.params(arena.allocator())).len);
        try testing.expectEqual(@as(u32, 0), inst.n_in);
        try testing.expectEqual(@as(u32, 0), inst.latency());
    }
}

test "golden: Sampler / Drum Rack / Specimen plugins == the 3DAW engine with the same notes (D128: Specimen seeded with the device id and the host transport)" {
    var s = try samples();
    defer s.deinit();
    const g = try trackGain();
    const N = q(5);
    // ---- sampler: looped tone, filter env, a held chord + a late note
    {
        const notes = [_]Note{ .{ .start = 0, .end = q(3), .key = 57, .vel = 0.8 }, .{ .start = q(1), .end = q(2.5), .key = 64, .vel = 0.5 }, .{ .start = q(3.25), .end = q(4), .key = 69, .vel = 1 } };
        var e = try engineSong(.sampler, &s, &notes);
        defer e.deinit();
        _ = try e.p.apply(gpa, .{ .add_zone = .{ .device = e.dev, .media = 1, .root = 57, .loop = true, .loop_start = 4800, .loop_end = 43_200, .xfade = 1200 } });
        _ = try e.p.apply(gpa, .{ .set_fx_param = .{ .device = e.dev, .param = F.sampler.filter, .value = 2 } });
        _ = try e.p.apply(gpa, .{ .set_fx_param = .{ .device = e.dev, .param = F.sampler.fenv, .value = 3 } });
        const en = try e.render(N);
        defer free2(en);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const pre: ip.Preset = .{ .kind = "sampler", .name = "G", .params = &.{ .{ .name = F.specs(.sampler)[F.sampler.filter].name, .value = 2 }, .{ .name = F.specs(.sampler)[F.sampler.fenv].name, .value = 3 } }, .zones = &.{.{ .file = s.tone_path, .root = 57, .loop = true, .loop_start = 4800, .loop_end = 43_200, .xfade = 1200 }} };
        var inst = try load(.sampler);
        defer inst.deinit();
        try inst.setState(try ip.stringify(arena.allocator(), pre));
        const pl = try renderPlugin(inst, &notes, N);
        defer free2(pl);
        const db = nullDb(pl, en, g, N);
        if (db > -120) {
            std.debug.print("  sampler: null {d:.1} dBFS; peaks plugin {d} engine {d} g {d}\n", .{ db, peak(pl), peak(en), g[0] });
            for (0..N) |i| if (@abs(pl[0][i] - en[0][i] / g[0]) > 1e-4) {
                std.debug.print("  first diff at {d}: plugin {d} engine {d}\n", .{ i, pl[0][i], en[0][i] / g[0] });
                break;
            };
        }
        try testing.expect(db <= -120 and peak(pl) > 0.05);
    }
    // ---- drum rack: two pads in one choke group, pad 1 filtered + crushed
    {
        var notes: [12]Note = undefined;
        for (&notes, 0..) |*nt, i| nt.* = .{ .start = q(@as(f64, @floatFromInt(i)) * 0.4), .end = q(@as(f64, @floatFromInt(i)) * 0.4 + 0.2), .key = if (i % 3 == 2) 37 else 36, .vel = 0.9 };
        var e = try engineSong(.drums, &s, &notes);
        defer e.deinit();
        const pads = e.p.tracks.items[e.p.trackIndex(e.track).?].pads.items;
        _ = try e.p.apply(gpa, .{ .add_zone = .{ .device = e.dev, .media = 2, .pad = 0 } });
        _ = try e.p.apply(gpa, .{ .add_zone = .{ .device = e.dev, .media = 2, .pad = 1 } });
        _ = try e.p.apply(gpa, .{ .set_pad = .{ .pad = pads[0].id, .choke = 1 } });
        _ = try e.p.apply(gpa, .{ .set_pad = .{ .pad = pads[1].id, .choke = 1 } });
        _ = try e.p.apply(gpa, .{ .set_pad_param = .{ .pad = pads[1].id, .param = F.pad.filter, .value = 2 } });
        _ = try e.p.apply(gpa, .{ .set_pad_param = .{ .pad = pads[1].id, .param = F.pad.crush, .value = 6 } });
        const en = try e.render(N);
        defer free2(en);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var pp: [16]ip.PadP = undefined;
        for (&pp, 0..) |*x, i| x.* = .{ .index = @intCast(i), .note = @intCast(36 + i), .choke = if (i < 2) 1 else 0 };
        pp[1].params = &.{ .{ .name = F.pad_specs[F.pad.filter].name, .value = 2 }, .{ .name = F.pad_specs[F.pad.crush].name, .value = 6 } };
        const pre: ip.Preset = .{ .kind = "drums", .name = "G", .pads = &pp, .zones = &.{ .{ .file = s.hit_path, .pad = 0 }, .{ .file = s.hit_path, .pad = 1 } } };
        var inst = try load(.drums);
        defer inst.deinit();
        try inst.setState(try ip.stringify(arena.allocator(), pre));
        const pl = try renderPlugin(inst, &notes, N);
        defer free2(pl);
        const db = nullDb(pl, en, g, N);
        if (db > -120) std.debug.print("  drums: null {d:.1} dBFS\n", .{db});
        try testing.expect(db <= -120 and peak(pl) > 0.05);
    }
    // ---- specimen: a chord with unison and the LFO on the cutoff (the clock is the song sample)
    {
        var notes = [_]Note{ .{ .start = q(0.5), .end = q(4), .key = 48, .vel = 0.7 }, .{ .start = q(0.5), .end = q(4), .key = 55, .vel = 0.7 }, .{ .start = q(0.5), .end = q(4), .key = 63, .vel = 0.7 } };
        var e = try engineSong(.specimen, &s, &notes);
        defer e.deinit();
        for (&notes, e.p.tracks.items[e.p.trackIndex(e.track).?].notes.items) |*nt, pn| nt.id = @intCast(pn.id);
        _ = try e.p.apply(gpa, .{ .set_fx_param = .{ .device = e.dev, .param = F.specimen.unison, .value = 3 } });
        _ = try e.p.apply(gpa, .{ .set_fx_param = .{ .device = e.dev, .param = F.specimen.lfo_target, .value = 2 } });
        _ = try e.p.apply(gpa, .{ .set_fx_param = .{ .device = e.dev, .param = F.specimen.lfo_rate, .value = 3 } });
        const en = try e.render(N);
        defer free2(en);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const sp = F.specs(.specimen);
        const pre: ip.Preset = .{ .kind = "specimen", .name = "G", .seed = e.dev, .params = &.{ .{ .name = sp[F.specimen.unison].name, .value = 3 }, .{ .name = sp[F.specimen.lfo_target].name, .value = 2 }, .{ .name = sp[F.specimen.lfo_rate].name, .value = 3 } } };
        var inst = try load(.specimen);
        defer inst.deinit();
        try inst.setState(try ip.stringify(arena.allocator(), pre));
        const pl = try renderPlugin(inst, &notes, N);
        defer free2(pl);
        const db = nullDb(pl, en, g, N);
        if (db > -120) {
            std.debug.print("  specimen: null {d:.1} dBFS; peaks plugin {d} engine {d}\n", .{ db, peak(pl), peak(en) / g[0] });
            for (0..N) |i| if (@abs(pl[0][i] - en[0][i] / g[0]) > 1e-5) {
                std.debug.print("  first diff at {d}: plugin {d} engine {d}\n", .{ i, pl[0][i], en[0][i] / g[0] });
                break;
            };
        }
        try testing.expect(db <= -120 and peak(pl) > 0.05);
        // sandboxed (the plug-in host process) gets the same transport: the same bits
        {
            const sb = try plugins.host.loadInfo(gpa, info(.specimen), SR, BLOCK, .{ .offline = true, .sandbox = true });
            defer sb.deinit();
            try sb.setState(try ip.stringify(arena.allocator(), pre));
            const ps = try renderPlugin(sb, &notes, N);
            defer free2(ps);
            try testing.expect(nullDb(ps, en, g, N) <= -120);
        }
        // the seed is in the state; a fresh instance has its own
        {
            const st = try inst.getState(gpa);
            defer gpa.free(st);
            const want = try std.fmt.allocPrint(arena.allocator(), "\"seed\": {d}", .{e.dev});
            try testing.expect(std.mem.indexOf(u8, st, want) != null);
            const f1 = try load(.specimen);
            defer f1.deinit();
            const f2 = try load(.specimen);
            defer f2.deinit();
            const s1 = try ip.parse(arena.allocator(), try f1.getState(arena.allocator()));
            const s2 = try ip.parse(arena.allocator(), try f2.getState(arena.allocator()));
            try testing.expect(s1.seed != null and s2.seed != null and s1.seed.? != s2.seed.?);
        }
        // a host that gives no transport: the song sample stands in for the tick, so the same
        // sound but not the engine's bits (docs/tests/specimen-seed/report.md)
        {
            const nt = try load(.specimen);
            defer nt.deinit();
            try nt.setState(try ip.stringify(arena.allocator(), pre));
            const pn = try renderPluginT(nt, &notes, N, false);
            defer free2(pn);
            try testing.expect(nullDb(pn, en, g, N) > -60 and peak(pn) > 0.05);
        }
    }
}

test "instrument state is a 3daw-instrument preset both ways; factory presets load; missing files are reported" {
    var s = try samples();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // a factory kit (generated samples) loads and plays
    var kit = try load(.drums);
    defer kit.deinit();
    for (ip.factory) |pr| if (std.mem.eql(u8, pr.name, "Alien Kit")) try kit.setState(try ip.stringify(a, pr));
    const hit = [_]Note{.{ .start = 100, .end = 2000, .key = 36, .vel = 1 }};
    const o = try renderPlugin(kit, &hit, 9600);
    defer free2(o);
    try testing.expect(peak(o) > 0.05);
    var ps = try kit.params(a);
    for (ps) |p| if (p.id == params.id_missing) try testing.expectEqual(@as(f64, 0), p.value);

    // a user sampler preset with a real file and a missing one: state keeps both, by path
    const pre: ip.Preset = .{ .kind = "sampler", .name = "Mine", .category = "User", .params = &.{.{ .name = "Volume", .value = -9 }}, .zones = &.{ .{ .file = s.tone_path, .root = 57, .start = 100, .end = 40_000 }, .{ .file = "/nonexistent/3daw/lost-kick.wav", .root = 36, .lo_key = 30, .hi_key = 40 } } };
    var smp = try load(.sampler);
    defer smp.deinit();
    try smp.setState(try ip.stringify(a, pre));
    ps = try smp.params(a);
    var tb: [256]u8 = undefined;
    for (ps) |p| if (p.id == params.id_missing) {
        try testing.expectEqual(@as(f64, 1), @round(p.value * 256)); // host values are normalised (0..256 steps)
        const t = smp.valueToText(params.id_missing, p.value, &tb).?;
        try testing.expect(std.mem.indexOf(u8, t, "lost-kick.wav") != null);
    };
    const back = try ip.parse(a, try smp.getState(a));
    try testing.expectEqualStrings("sampler", back.kind);
    try testing.expectEqual(@as(usize, 2), back.zones.len);
    try testing.expectEqualStrings(s.tone_path, back.zones[0].file); // referenced, not embedded
    try testing.expectEqual(@as(u64, 40_000), back.zones[0].end);
    try testing.expectEqualStrings("/nonexistent/3daw/lost-kick.wav", back.zones[1].file);
    try testing.expectEqual(@as(?f32, -9), ip.valueOf(back.params, "Volume"));
    // a host param change shows up in the saved preset (by name, like 3DAW's presets)
    const vi = F.sampler.volume;
    try testing.expect(smp.setParam(vi, F.toNorm(F.specs(.sampler)[vi], -12)));
    const z = [_]f32{0} ** 64;
    _ = z;
    var oo: [2][64]f32 = undefined;
    smp.processEvents(&.{}, &.{ &oo[0], &oo[1] }, 64, .{});
    const back2 = try ip.parse(a, try smp.getState(a));
    try testing.expectApproxEqAbs(@as(f32, -12), ip.valueOf(back2.params, "Volume").?, 1e-3);
    // a preset of another kind is refused
    try testing.expectError(error.StateFailed, smp.setState(try ip.stringify(a, .{ .kind = "drums", .name = "x" })));
}

// ---------------------------------------------------------------- multi-out (in-process CLAP)

const Harness = struct {
    const Ev = struct {
        list: []const k.EventNote,
        fn size(l: *const k.InputEvents) callconv(.c) u32 {
            const self: *const Ev = @ptrCast(@alignCast(l.ctx.?));
            return @intCast(self.list.len);
        }
        fn get(l: *const k.InputEvents, i: u32) callconv(.c) ?*const k.EventHeader {
            const self: *const Ev = @ptrCast(@alignCast(l.ctx.?));
            return &self.list[i].header;
        }
    };
    fn outPush(_: *const k.OutputEvents, _: *const k.EventHeader) callconv(.c) bool {
        return true;
    }
    fn hostExt(_: *const k.Host, _: [*:0]const u8) callconv(.c) ?*const anyopaque {
        return null;
    }
    fn hostNop(_: *const k.Host) callconv(.c) void {}
    const host: k.Host = .{ .host_data = null, .name = "test", .vendor = "3DAW", .url = "", .version = "0", .get_extension = hostExt, .request_restart = hostNop, .request_process = hostNop, .request_callback = hostNop };
};

test "Drum Rack multi-out: a pad routed to Pad Out 1 plays there, not on the main output" {
    var s = try samples();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const X = instplug.Inst(.drums);
    const p = X.create(&Harness.host).?;
    defer p.destroy(p);
    try testing.expect(p.init(p));
    const xs: *X = @ptrCast(@alignCast(p.plugin_data.?));
    var pp: [2]ip.PadP = .{ .{ .index = 0, .note = 36 }, .{ .index = 1, .note = 38 } };
    _ = &pp;
    try testing.expect(xs.loadText(try ip.stringify(arena.allocator(), .{ .kind = "drums", .name = "M", .pads = &pp, .zones = &.{ .{ .file = s.hit_path, .pad = 0 }, .{ .file = s.hit_path, .pad = 1 } }, .outputs = &.{.{ .index = 0, .out = 1 }} })));
    const ports: *const k.PluginAudioPorts = @ptrCast(@alignCast(p.get_extension(p, k.EXT_AUDIO_PORTS).?));
    try testing.expectEqual(@as(u32, 1 + params.pad_outs), ports.count(p, false));
    try testing.expectEqual(@as(u32, 0), ports.count(p, true));
    try testing.expect(p.activate(p, SR, 1, 1024));
    defer p.deactivate(p);
    const n = 1024;
    var bufs: [1 + params.pad_outs][2][n]f32 = undefined;
    var ptrs: [1 + params.pad_outs][2][*]f32 = undefined;
    var obs: [1 + params.pad_outs]k.AudioBuffer = undefined;
    for (&bufs, &ptrs, &obs) |*b, *pt, *ob| {
        pt.* = .{ &b[0], &b[1] };
        ob.* = .{ .data32 = pt, .channel_count = 2 };
    }
    const notes = [_]k.EventNote{
        .{ .header = .{ .size = @sizeOf(k.EventNote), .time = 0, .type = k.EVENT_NOTE_ON }, .key = 36, .velocity = 1 },
        .{ .header = .{ .size = @sizeOf(k.EventNote), .time = 512, .type = k.EVENT_NOTE_ON }, .key = 38, .velocity = 1 },
    };
    var ev: Harness.Ev = .{ .list = &notes };
    const in_ev: k.InputEvents = .{ .ctx = &ev, .size = Harness.Ev.size, .get = Harness.Ev.get };
    const out_ev: k.OutputEvents = .{ .ctx = null, .try_push = Harness.outPush };
    const pr: k.Process = .{ .steady_time = 0, .frames_count = n, .transport = null, .audio_inputs = null, .audio_outputs = &obs[0], .audio_inputs_count = 0, .audio_outputs_count = obs.len, .in_events = &in_ev, .out_events = &out_ev };
    _ = p.process(p, &pr);
    const pk = struct {
        fn f(x: []const f32) f32 {
            var m: f32 = 0;
            for (x) |v| m = @max(m, @abs(v));
            return m;
        }
    }.f;
    // pad 0 (kick, 0..511) only on Pad Out 1; pad 1 (from 512) only on main
    try testing.expect(pk(bufs[1][0][0..512]) > 0.05);
    try testing.expectEqual(@as(f32, 0), pk(bufs[0][0][0..512]));
    try testing.expect(pk(bufs[0][0][512..]) > 0.05);
    try testing.expectEqual(@as(f32, 0), pk(bufs[2][0][0..]));
}

// ---------------------------------------------------------------- Tune

test "Tune: Mix latency (D92 ≈ 210 ms) reported for PDC, same as the engine's" {
    var inst = try plugins.host.loadInfo(gpa, .{ .format = .clap, .uid = plugin.meta(.tune).id, .name = "3DAW Tune", .path = opts.tune }, SR, BLOCK, .{ .offline = true });
    defer inst.deinit();
    const want = engine.graph.fx.latencyOf(.tune, &F.defaults(.tune), SR);
    try testing.expectEqual(want, inst.latency());
    const ms = @as(f64, @floatFromInt(inst.latency())) / SR * 1000;
    try testing.expect(ms > 195 and ms < 225);
}
