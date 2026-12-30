//! EQ v2 through the engine (D61): phase-mode latency and PDC, the external key of dynamic bands,
//! analyzer rings and solo, realtime == offline, and CPU per instance per phase mode.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const engine = @import("engine.zig");
const graph = @import("graph.zig");
const eq2 = @import("eq2.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Name = core.Name;
const P = core.project;

const Song = struct {
    p: core.Project,
    store: io.MediaStore,
    fn deinit(s: *Song) void {
        s.p.deinit(gpa);
        s.store.deinit();
    }
};

fn newSong() Song {
    return .{ .p = .{ .tempo_bpm = 120, .sample_rate = 48_000 }, .store = .init(gpa, testing.io) };
}

fn addTrack(s: *Song, mid: core.MediaId, x: []f32, name: []const u8) !core.Id {
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = x;
    _ = try s.store.put(mid, 48_000, ch);
    _ = try s.p.addMedia(gpa, "media/x.wav", 48_000, 1, x.len);
    const t = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from(name) } })).created;
    _ = try s.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = mid, .start = 0, .length = core.time.sampleToTick(@floatFromInt(x.len), 120, 48_000) } });
    return t;
}

fn sine(n: usize, f: f64, a: f64) ![]f32 {
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(a * @sin(2 * std.math.pi * f * @as(f64, @floatFromInt(i)) / 48_000));
    return x;
}

fn peakDiff(a: []const f32, b: []const f32) f64 {
    var w: f64 = 0;
    for (a, b) |x, y| w = @max(w, @abs(@as(f64, x) - y));
    return w;
}

fn dbfs(x: f64) f64 {
    return if (x <= 0) -400 else 20 * std.math.log10(x);
}

/// Realtime (engine, odd blocks) == offline shifted by the graph latency, bit-exact.
fn expectRealtimeEqualsOffline(s: *Song, off: [2][]f32) !void {
    const n = off[0].len;
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    const lat = e.latency();
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n + lat);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n + lat);
    defer gpa.free(rr);
    const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333, 7 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n + lat) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n + lat - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl[lat..]);
    try testing.expectEqualSlices(f32, off[1], rr[lat..]);
}

test "EQ v2: natural and linear phase report latency; PDC lines the EQ'd track up with a plain one" {
    var s = newSong();
    defer s.deinit();
    const n = 48_000;
    const ta = try addTrack(&s, 1, try sine(n, 1000, 0.25), "A");
    _ = try addTrack(&s, 2, try sine(n, 1000, 0.25), "B");
    // reference: no EQ
    const ref = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (ref) |ch| gpa.free(ch);
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = ta, .kind = .eq } })).created;
    _ = try s.p.apply(gpa, .{ .set_eq_band = .{ .device = dev, .band = 0, .value = .{ .on = true, .kind = .bell, .freq_hz = 5000, .gain_db = 0, .q = 1 } } });
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const Case = struct { phase: P.EqPhase, lat: u32, null_db: f64 };
    const lin_n = dsp.eq.lin.taps(.medium, 48_000);
    for ([_]Case{
        .{ .phase = .zero_latency, .lat = 0, .null_db = -120 },
        .{ .phase = .natural, .lat = dsp.eq.natural_latency, .null_db = -70 }, // resampler passband ripple
        .{ .phase = .linear, .lat = @intCast(lin_n / 2 + dsp.eq.lin.part), .null_db = -100 },
    }) |c| {
        _ = try s.p.apply(gpa, .{ .set_eq_config = .{ .device = dev, .value = .{ .phase = c.phase } } });
        const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
        defer g.destroy(gpa);
        try testing.expectEqual(c.lat, g.latency);
        const out = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (out) |ch| gpa.free(ch);
        // skip the first few ms (the oversampler's filter fills from silence)
        const d = @max(peakDiff(out[0][4800..], ref[0][4800..]), peakDiff(out[1][4800..], ref[1][4800..]));
        std.debug.print("[eq2] {s}: latency {d}, a 0 dB band vs no EQ (PDC aligned): null {d:.1} dBFS\n", .{ @tagName(c.phase), c.lat, dbfs(d) });
        try testing.expect(dbfs(d) < c.null_db);
        if (c.phase != .zero_latency) try expectRealtimeEqualsOffline(&s, out);
    }
}

test "EQ v2: a dynamic band keyed by another track ducks only while the key plays; realtime == offline" {
    var s = newSong();
    defer s.deinit();
    const n = 48_000;
    const bass = try sine(n, 100, 0.25);
    const kick = try gpa.alloc(f32, n);
    @memset(kick, 0);
    for (kick[24_000..30_000], 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * 100 * @as(f64, @floatFromInt(i)) / 48_000));
    const tb = try addTrack(&s, 1, bass, "Bass");
    const tk = try addTrack(&s, 2, kick, "Kick");
    _ = try s.p.apply(gpa, .{ .set_track_gain = .{ .track = tk, .db = -150 } }); // key only
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = tb, .kind = .eq } })).created;
    _ = try s.p.apply(gpa, .{ .set_eq_band = .{ .device = dev, .band = 0, .value = .{ .on = true, .kind = .bell, .freq_hz = 100, .gain_db = 0, .q = 1, .dyn = true, .dyn_thresh_db = -30, .dyn_range_db = -12, .dyn_attack_ms = 1, .dyn_release_ms = 30, .dyn_ext = true } } });
    _ = try s.p.apply(gpa, .{ .set_sidechain = .{ .device = dev, .track = tk } });
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g.destroy(gpa);
    try testing.expectEqual(@as(u32, 0), g.sc_dropped);
    try testing.expect(g.tracks[g.order[0]].id == tk); // key first
    const out = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (out) |ch| gpa.free(ch);
    const pc = dsp.panGain(0)[0];
    var before: f32 = 0;
    var during: f32 = 0;
    var after: f32 = 0;
    for (out[0][12_000..23_000]) |v| before = @max(before, @abs(v));
    for (out[0][27_000..29_500]) |v| during = @max(during, @abs(v));
    for (out[0][40_000..47_000]) |v| after = @max(after, @abs(v));
    const db_d = 20 * std.math.log10(during / (0.25 * pc));
    std.debug.print("[eq2] external key: bass {d:.2} dB before, {d:.2} dB while keyed, {d:.2} dB after\n", .{ 20 * std.math.log10(before / (0.25 * pc)), db_d, 20 * std.math.log10(after / (0.25 * pc)) });
    try testing.expectApproxEqAbs(@as(f32, 0.25 * pc), before, 0.003);
    try testing.expect(db_d < -10 and db_d > -12.5);
    try testing.expectApproxEqAbs(@as(f32, 0.25 * pc), after, 0.003);
    try expectRealtimeEqualsOffline(&s, out);
}

test "EQ v2: analyzer rings fill while watched; solo plays the band; output meter" {
    var s = newSong();
    defer s.deinit();
    const n = 48_000;
    const x = try sine(n, 171.0 * 48_000.0 / 8192.0, 0.5);
    for (x, 0..) |*v, i| v.* += @floatCast(0.25 * @sin(2 * std.math.pi * 8000 * @as(f64, @floatFromInt(i)) / 48_000));
    const t = try addTrack(&s, 1, x, "T");
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .eq } })).created;
    _ = try s.p.apply(gpa, .{ .set_eq_band = .{ .device = dev, .band = 0, .value = .{ .on = true, .kind = .bell, .freq_hz = 8000, .gain_db = -12, .q = 2 } } });
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    const box = e.slots.eqs.find(dev).?;
    try testing.expectEqual(@as(u64, 0), box.post.w.load(.monotonic));
    box.pre.keepAlive(1 << 20);
    box.post.keepAlive(1 << 20);
    try e.transport(.play);
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    for (0..40) |_| e.processCycle(&.{}, &l, &r);
    try testing.expect(box.post.w.load(.monotonic) >= 16_000);
    var sc: dsp.analyzer.Scratch = .{};
    try sc.init(gpa);
    defer sc.deinit(gpa);
    var pre: dsp.analyzer.Spectrum = .{ .cols = 300 };
    var post: dsp.analyzer.Spectrum = .{ .cols = 300 };
    try testing.expect(pre.update(&sc, box.pre, 48_000, 0, .{ .tilt = 0 }));
    try testing.expect(post.update(&sc, box.post, 48_000, 0, .{ .tilt = 0 }));
    // the 8 kHz partial is 12 dB lower after the EQ; the 1 kHz one unchanged
    const col8k: usize = @intFromFloat(@floor(300 * @log(8000.0 / 10.0) / @log(3000.0)));
    var d8: f32 = -999;
    for (col8k -| 2..col8k + 3) |c| d8 = @max(d8, post.db[c] - pre.db[c]);
    std.debug.print("[eq2] analyzer: post − pre at 8 kHz = {d:.2} dB\n", .{d8});
    try testing.expect(d8 < -10 and d8 > -14);
    const pk = box.peakTake();
    try testing.expect(pk[0] > 0.2);
    // solo band 0: only the 8 kHz region passes (the 1 kHz partial drops)
    box.solo.store(1, .monotonic);
    for (0..20) |_| e.processCycle(&.{}, &l, &r);
    var low: f64 = 0;
    for (l, 0..) |v, i| low += v * @sin(2 * std.math.pi * (171.0 * 48_000.0 / 8192.0) * @as(f64, @floatFromInt(i)) / 48_000);
    try testing.expect(@abs(low) / 256 < 0.02);
    box.solo.store(0, .monotonic);
}

test "EQ v2 CPU per instance per phase mode (informative)" {
    const fs = 48_000.0;
    const n: usize = 48_000 * 2;
    var bands: [P.eq_bands]P.EqBand = @splat(.{});
    // a typical 8-band mix EQ: cuts, shelves, bells, one dynamic band
    const set = [_]P.EqBand{
        .{ .on = true, .kind = .low_cut, .freq_hz = 30, .slope_db = 24 },
        .{ .on = true, .kind = .low_shelf, .freq_hz = 120, .gain_db = 2 },
        .{ .on = true, .kind = .bell, .freq_hz = 300, .gain_db = -3, .q = 1.5 },
        .{ .on = true, .kind = .bell, .freq_hz = 900, .gain_db = 2, .q = 1 },
        .{ .on = true, .kind = .bell, .freq_hz = 2500, .gain_db = -2, .q = 3, .dyn = true, .dyn_range_db = -6 },
        .{ .on = true, .kind = .bell, .freq_hz = 6000, .gain_db = 1.5, .q = 0.7, .place = .side },
        .{ .on = true, .kind = .high_shelf, .freq_hz = 10_000, .gain_db = 2 },
        .{ .on = true, .kind = .high_cut, .freq_hz = 19_000, .slope_db = 12 },
    };
    for (set, 0..) |b, i| bands[i] = b;
    const l = try gpa.alloc(f32, n);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, n);
    defer gpa.free(r);
    var prng = std.Random.DefaultPrng.init(1);
    for (l, r) |*a, *b| {
        a.* = prng.random().float(f32) - 0.5;
        b.* = prng.random().float(f32) - 0.5;
    }
    for ([_]P.EqPhase{ .zero_latency, .natural, .linear }) |ph| {
        const cfg: P.EqConfig = .{ .phase = ph };
        var pool: eq2.EqPool = .{};
        defer pool.deinit(gpa);
        const lin_n: usize = if (ph == .linear) dsp.eq.lin.taps(.medium, fs) else 0;
        const box = try pool.get(gpa, 1, 1, fs, lin_n);
        var kern: ?*eq2.Kernel = null;
        if (ph == .linear) kern = try box.kernelFor(gpa, &bands, &cfg);
        const settings: eq2.Settings = .{ .bypass = false, .cfg = cfg, .kernel = kern };
        const t0 = std.Io.Timestamp.now(testing.io, .awake).nanoseconds;
        var off: usize = 0;
        while (off < n) : (off += 256) box.run(1, &settings, &bands, l[off..][0..256], r[off..][0..256], null, 960, 32, 256);
        const t1 = std.Io.Timestamp.now(testing.io, .awake).nanoseconds;
        const secs = @as(f64, @floatFromInt(t1 - t0)) * 1e-9;
        std.debug.print("[eq2 cpu] {s}: {d:.2} % of one core per instance (8 bands, 1 dynamic, stereo, 48 kHz, {s})\n", .{ @tagName(ph), 100 * secs / (@as(f64, @floatFromInt(n)) / fs), @tagName(@import("builtin").mode) });
    }
}

test "EQ v2: EqBox dynDb resets cleanly to 0 when dynamic EQ is turned off and dynEnvDb tracks live level" {
    const fs = 48_000.0;
    var pool: eq2.EqPool = .{};
    defer pool.deinit(gpa);
    const box = try pool.get(gpa, 1, 99, fs, 0);
    var bands: [P.eq_bands]P.EqBand = @splat(.{});
    bands[0] = .{ .on = true, .kind = .bell, .freq_hz = 1000, .gain_db = 0, .q = 1, .dyn = true, .dyn_thresh_db = -30, .dyn_range_db = -9, .dyn_attack_ms = 1, .dyn_release_ms = 30 };
    const cfg: P.EqConfig = .{};
    const settings: eq2.Settings = .{ .bypass = false, .cfg = cfg };
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    var t: usize = 0;
    for (0..60) |_| {
        for (&l, &r) |*a, *b| {
            const v: f32 = @floatCast(0.5 * @sin(2 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(t)) / fs));
            a.* = v;
            b.* = v;
            t += 1;
        }
        box.run(1, &settings, &bands, &l, &r, null, 960, 32, 256);
    }
    try testing.expect(box.dynDb(0) < -7.0);
    try testing.expect(box.dynEnvDb(0) > -10.0 and box.dynEnvDb(0) < -4.0);

    // Disable dynamic EQ -> dynDb must immediately reset back to 0 (no stale GR readout)
    bands[0].dyn = false;
    box.run(1, &settings, &bands, &l, &r, null, 960, 32, 256);
    try testing.expectApproxEqAbs(@as(f32, 0.0), box.dynDb(0), 1e-6);
}
