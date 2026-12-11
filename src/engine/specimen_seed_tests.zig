//! D125: per-note randomness is seeded from (note start tick, key, device), never from a running
//! RNG or a note id — Specimen's noise and unison phases, and the Sampler's random round robin.
//! The same project renders to the same bits on every path (docs/tests/specimen-seed/report.md):
//!   * live: the engine's audio cycle (`engine_advance` runs `processCycle` in 512-sample blocks),
//!     single thread and 3 workers, odd block sizes too;
//!   * offline (`renderToBuffers`), the Render dialog's mixdown, frozen (freeze →
//!     set_track_freeze) and bounced (an instrument track: freeze + flatten);
//!   * the same notes rewritten with new note ids (what 3MAGIC's three input paths do);
//! and two Specimens with the same params and notes still differ (the per-device seed).
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const engine = @import("engine.zig");
const exp = @import("export.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Name = core.Name;
const P = core.project;
const F = core.fx;
const q = core.time.quarters;

const range_end = q(18);

const Song = struct {
    p: core.Project,
    store: io.MediaStore,
    alien: core.Id,
    alien2: core.Id,
    keys: core.Id,
    spc: core.Id,
    spc2: core.Id,

    fn deinit(s: *Song) void {
        s.p.deinit(gpa);
        s.store.deinit();
    }
};

fn putTone(s: *Song, id: core.MediaId, f: f32, noise: bool) !void {
    const n = 24_000;
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = try gpa.alloc(f32, n);
    var seed: u32 = id;
    for (ch[0], 0..) |*x, i| {
        const t: f32 = @floatFromInt(i);
        seed = seed *% 1664525 +% 1013904223;
        const w = if (noise) @as(f32, @floatFromInt(seed >> 9)) / 8388608.0 - 1 else 0;
        x.* = (0.35 * @sin(t * 2 * std.math.pi * f / 48_000) + 0.2 * w) * @exp(-t / 9000);
    }
    _ = try s.store.put(id, 48_000, ch);
    _ = try s.p.addMedia(gpa, "media/rr.wav", 48_000, 1, n);
}

fn specimen(p: *core.Project, name: []const u8) ![2]core.Id {
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from(name), .kind = .midi } })).created;
    const d = (try p.apply(gpa, .{ .set_instrument = .{ .track = t, .kind = .specimen } })).created;
    for ([_][2]f32{ .{ F.specimen.noise, 0.9 }, .{ F.specimen.unison, 4 }, .{ F.specimen.detune, 35 }, .{ F.specimen.lfo_target, 2 }, .{ F.specimen.lfo_rate, 2 } }) |pv|
        _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = d, .param = @intFromFloat(pv[0]), .value = pv[1] } });
    return .{ t, d };
}

/// Notes of the Specimen tracks: a repeated key (every hit its own seed), a chord and an
/// off-grid (triplet) line.
fn alienNotes(p: *core.Project, clip: core.Id) !void {
    for (0..8) |i| _ = try p.apply(gpa, .{ .add_note = .{ .clip = clip, .tick = q(@as(f64, @floatFromInt(i)) * 0.5), .length = q(0.375), .key = 45 } });
    for ([_]u8{ 57, 60, 64, 67 }) |k| _ = try p.apply(gpa, .{ .add_note = .{ .clip = clip, .tick = q(4), .length = q(4), .key = k, .velocity = 0.6 } });
    for (0..9) |i| _ = try p.apply(gpa, .{ .add_note = .{ .clip = clip, .tick = q(8) + @as(core.Tick, @intCast(i)) * @divExact(core.time.ticks_per_quarter, 3), .length = q(0.3), .key = @intCast(69 + (i % 3) * 3) } });
}

/// `churn` > 0: that many notes are added and removed first, so every real note gets another id.
fn song(churn: usize) !Song {
    var s: Song = .{ .p = .{ .tempo_bpm = 112, .sample_rate = 48_000 }, .store = .init(gpa, testing.io), .alien = 0, .alien2 = 0, .keys = 0, .spc = 0, .spc2 = 0 };
    errdefer s.deinit();
    const p = &s.p;
    _ = try P.ensureMain(p, gpa);
    try putTone(&s, 1, 330, false);
    try putTone(&s, 2, 440, true);
    const a = try specimen(p, "Alien");
    const b = try specimen(p, "Alien 2");
    s.alien = a[0];
    s.spc = a[1];
    s.alien2 = b[0];
    s.spc2 = b[1];
    // Sampler, random round robin over two zones
    s.keys = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } })).created;
    const smp = (try p.apply(gpa, .{ .set_instrument = .{ .track = s.keys, .kind = .sampler } })).created;
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = smp, .media = 1, .root = 60, .rr = 1 } });
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = smp, .media = 2, .root = 60, .rr = 2 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = smp, .param = F.sampler.rr, .value = 2 } });
    // the second Specimen panned: both audible
    _ = try p.apply(gpa, .{ .set_track_pan = .{ .track = s.alien2, .pan = 0.4 } });
    const ca = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = s.alien, .start = 0, .length = q(12) } })).created;
    const cb = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = s.alien2, .start = 0, .length = q(12) } })).created;
    const ck = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = s.keys, .start = 0, .length = q(12) } })).created;
    // churn: only the notes' ids move (devices, tracks and clips keep theirs)
    for (0..churn) |i| {
        const n = (try p.apply(gpa, .{ .add_note = .{ .clip = ca, .tick = q(@floatFromInt(i % 8)), .length = q(1), .key = 30 } })).created;
        _ = try p.apply(gpa, .{ .remove_note = .{ .note = n } });
    }
    try alienNotes(p, ca);
    try alienNotes(p, cb);
    for (0..16) |i| _ = try p.apply(gpa, .{ .add_note = .{ .clip = ck, .tick = q(@as(f64, @floatFromInt(i)) * 0.75), .length = q(0.5), .key = 60 } });
    return s;
}

fn free2(x: [2][]f32) void {
    gpa.free(x[0]);
    gpa.free(x[1]);
}

fn offline(s: *const Song) ![2][]f32 {
    return engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = range_end });
}

/// The live engine (device none = what `engine_advance` drives): `sizes` cycled as block sizes.
fn live(s: *const Song, workers: u32, sizes: []const usize, frames: usize) ![2][]f32 {
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000, .workers = workers });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const total = frames + 4096;
    const l = try gpa.alloc(f32, total);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, total);
    defer gpa.free(r);
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < total) : (k += 1) {
        const nn = @min(sizes[k % sizes.len], total - pos);
        e.processCycle(&.{}, l[pos..][0..nn], r[pos..][0..nn]);
        pos += nn;
    }
    const lat = e.latency();
    return .{ try gpa.dupe(f32, l[lat..][0..frames]), try gpa.dupe(f32, r[lat..][0..frames]) };
}

/// Render track `t` for `job` and add it as media.
fn renderTrack(s: *Song, t: core.Id, job: exp.TrackJob) !struct { media: core.MediaId, start: core.Tick, length: core.Tick } {
    const re = try exp.prepareTrack(gpa, &s.p, &s.store, null, t, job, null, 3);
    defer re.destroy();
    var m = try exp.MemSink.init(gpa, 1);
    defer m.deinit();
    try re.run(m.sink(), null);
    const n = re.streamFrames(0);
    const c = m.get(0, n);
    const id: core.MediaId = @intCast(s.p.media.items.len + 1);
    _ = try s.store.putCopy(id, 48_000, &.{ c[0], c[1] });
    _ = try s.p.addMedia(gpa, "media/render.wav", 48_000, 2, n);
    const ext = exp.trackExtent(&s.p, t).?;
    return .{ .media = id, .start = exp.trackStart(re, ext.start, s.p.tempo_bpm), .length = core.time.sampleToTick(@floatFromInt(n), s.p.tempo_bpm, 48_000) };
}

/// Bounce Alien 2 and Keys: freeze, then flatten into one audio clip.
fn bounce(b: *Song) !void {
    for ([_]core.Id{ b.alien2, b.keys }) |t| {
        const fz = try renderTrack(b, t, .freeze);
        _ = try b.p.apply(gpa, .{ .set_track_freeze = .{ .track = t, .media = fz.media, .start = fz.start } });
        _ = try b.p.apply(gpa, .{ .flatten_track = .{ .track = t } });
        const tr = b.p.findTrack(t).?;
        if (tr.devices.items.len != 0 or tr.clips.items.len != 1) return error.TestUnexpectedResult;
    }
}

/// The Render dialog's mixdown path.
fn mixdown(s: *const Song, workers: u32) ![2][]f32 {
    const re = try exp.Render.prepare(gpa, &s.p, &s.store, null, .{ .start = 0, .end = range_end, .workers = workers });
    defer re.destroy();
    var m = try exp.MemSink.init(gpa, 1);
    defer m.deinit();
    try re.run(m.sink(), null);
    const c = m.get(0, re.frames);
    return .{ try gpa.dupe(f32, c[0]), try gpa.dupe(f32, c[1]) };
}

/// Null test: the residual's peak in dBFS (−inf when the bits are equal).
fn nullDb(a: [2][]const f32, b: [2][]const f32) f64 {
    var worst: f32 = 0;
    for (0..2) |c| for (a[c][0..@min(a[c].len, b[c].len)], b[c][0..@min(a[c].len, b[c].len)]) |x, y| {
        worst = @max(worst, @abs(x - y));
    };
    if (a[0].len != b[0].len) return 0;
    return if (worst == 0) -std.math.inf(f64) else 20 * std.math.log10(@as(f64, worst));
}

fn bits(a: [2][]const f32, b: [2][]const f32) bool {
    return std.mem.eql(u8, std.mem.sliceAsBytes(a[0]), std.mem.sliceAsBytes(b[0])) and std.mem.eql(u8, std.mem.sliceAsBytes(a[1]), std.mem.sliceAsBytes(b[1]));
}

fn rmsDb(x: []const f32) f64 {
    var e: f64 = 0;
    for (x) |v| e += v * v;
    return 10 * std.math.log10(e / @as(f64, @floatFromInt(@max(1, x.len))) + 1e-30);
}

/// Pearson correlation of two signals (sample level).
fn corr(a: []const f32, b: []const f32) f64 {
    var sab: f64 = 0;
    var saa: f64 = 0;
    var sbb: f64 = 0;
    for (a, b) |x, y| {
        sab += x * y;
        saa += x * x;
        sbb += y * y;
    }
    return sab / @sqrt(saa * sbb + 1e-30);
}

/// Mono stem of one track (soloed offline render).
fn stem(s: *const Song, t: core.Id) ![2][]f32 {
    var solo = try exp.soloed(gpa, &s.p, t);
    defer solo.deinit(gpa);
    return engine.renderToBuffers(gpa, &solo, &s.store, .{ .start = 0, .end = range_end });
}

fn outDir() ?[]const u8 {
    if (!builtin.link_libc) return null;
    const v = std.c.getenv("TDAW_SPECIMEN_SEED_OUT") orelse return null;
    return std.mem.span(v);
}

test "D125: live (engine_advance blocks, odd blocks, 3 workers) == offline == frozen == bounced, bit for bit" {
    var s = try song(0);
    defer s.deinit();
    const off = try offline(&s);
    defer free2(off);
    try testing.expect(dsp.meter.peak(off[0]) > 0.05);
    const n = off[0].len;
    // live: engine_advance's 512-sample blocks, then odd sizes over 3 workers
    for ([_]struct { w: u32, sizes: []const usize }{ .{ .w = 0, .sizes = &.{512} }, .{ .w = 3, .sizes = &.{ 128, 61, 256, 1, 512, 97, 64, 1024 } } }) |c| {
        const lv = try live(&s, c.w, c.sizes, n);
        defer free2(lv);
        try testing.expect(bits(.{ off[0], off[1] }, .{ lv[0], lv[1] }));
    }
    // frozen: the Alien track's freeze file plays in its place
    {
        var f = try song(0);
        defer f.deinit();
        const fz = try renderTrack(&f, f.alien, .freeze);
        _ = try f.p.apply(gpa, .{ .set_track_freeze = .{ .track = f.alien, .media = fz.media, .start = fz.start } });
        const frozen = try offline(&f);
        defer free2(frozen);
        try testing.expect(bits(.{ off[0], off[1] }, .{ frozen[0], frozen[1] }));
    }
    // bounced: Alien 2 and Keys become one audio clip each (an instrument track's bounce is
    // freeze + flatten: bounce in place takes audio tracks only)
    {
        var b = try song(0);
        defer b.deinit();
        try bounce(&b);
        const bounced = try offline(&b);
        defer free2(bounced);
        try testing.expect(bits(.{ off[0], off[1] }, .{ bounced[0], bounced[1] }));
    }
    // the Render dialog's mixdown (export.Render, single thread and parallel)
    for ([_]u32{ 0, 3 }) |w| {
        const m = try mixdown(&s, w);
        defer free2(m);
        try testing.expect(bits(.{ off[0], off[1] }, .{ m[0], m[1] }));
    }
}

test "D125: the same notes with other note ids render the same bits; two Specimens still differ" {
    var s = try song(0);
    defer s.deinit();
    var t = try song(37);
    defer t.deinit();
    // the ids really differ
    try testing.expect(s.p.tracks.items[s.p.trackIndex(s.alien).?].notes.items[0].id != t.p.tracks.items[t.p.trackIndex(t.alien).?].notes.items[0].id);
    const a = try offline(&s);
    defer free2(a);
    const b = try offline(&t);
    defer free2(b);
    try testing.expect(bits(.{ a[0], a[1] }, .{ b[0], b[1] }));
    // two instances, same params, same notes: same level, different noise and unison phases
    const x = try stem(&s, s.alien);
    defer free2(x);
    const y = try stem(&s, s.alien2);
    defer free2(y);
    try testing.expect(@abs(rmsDb(x[0]) - rmsDb(y[1])) < 3);
    try testing.expect(corr(x[0], y[0]) < 0.9);
}

test "D125: A/B dump (only with TDAW_SPECIMEN_SEED_OUT=<dir>): writes the renders and prints the null tests" {
    const dir_path = outDir() orelse return;
    var dir = try std.Io.Dir.cwd().createDirPathOpen(testing.io, dir_path, .{});
    defer dir.close(testing.io);
    var s = try song(0);
    defer s.deinit();
    var t = try song(37);
    defer t.deinit();
    const off = try offline(&s);
    defer free2(off);
    const mx = try mixdown(&s, 3);
    defer free2(mx);
    const ids = try offline(&t);
    defer free2(ids);
    const lv = try live(&s, 0, &.{512}, off[0].len);
    defer free2(lv);
    var f = try song(0);
    defer f.deinit();
    const fz = try renderTrack(&f, f.alien, .freeze);
    _ = try f.p.apply(gpa, .{ .set_track_freeze = .{ .track = f.alien, .media = fz.media, .start = fz.start } });
    const frozen = try offline(&f);
    defer free2(frozen);
    var b = try song(0);
    defer b.deinit();
    try bounce(&b);
    const bounced = try offline(&b);
    defer free2(bounced);
    const x = try stem(&s, s.alien);
    defer free2(x);
    const y = try stem(&s, s.alien2);
    defer free2(y);
    for ([_]struct { []const u8, [2][]f32 }{ .{ "mix-offline.wav", off }, .{ "mix-live.wav", lv }, .{ "mix-frozen.wav", frozen }, .{ "mix-bounced.wav", bounced }, .{ "mix-export.wav", mx }, .{ "mix-new-ids.wav", ids }, .{ "alien.wav", x }, .{ "alien2.wav", y } }) |w|
        try io.wav.writeFile(gpa, testing.io, dir, w[0], &.{ w[1][0], w[1][1] }, 48_000, .f32);
    std.debug.print("\n[specimen-seed] frames {d} peak {d:.3} rms {d:.2} dB\n", .{ off[0].len, dsp.meter.peak(off[0]), rmsDb(off[0]) });
    std.debug.print("[specimen-seed] null live {d:.1} export {d:.1} frozen {d:.1} bounced {d:.1} new-ids {d:.1} dBFS\n", .{ nullDb(.{ off[0], off[1] }, .{ lv[0], lv[1] }), nullDb(.{ off[0], off[1] }, .{ mx[0], mx[1] }), nullDb(.{ off[0], off[1] }, .{ frozen[0], frozen[1] }), nullDb(.{ off[0], off[1] }, .{ bounced[0], bounced[1] }), nullDb(.{ off[0], off[1] }, .{ ids[0], ids[1] }) });
    std.debug.print("[specimen-seed] alien rms {d:.2} alien2 rms {d:.2} corr {d:.4}\n", .{ rmsDb(x[0]), rmsDb(y[0]), corr(x[0], y[0]) });
}
