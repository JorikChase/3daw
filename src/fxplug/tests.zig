//! D71 plugin builds of our devices, tested through 3DAW's own plugin host (src/plugins, CLAP
//! path, the same code that loads third-party plugins):
//!   * every device loads, reports its params / latency / ports, and survives odd block sizes;
//!   * golden: the plugin's output nulls against the 3DAW engine rendering the same device
//!     (A8: −120 dBFS bit-exact class);
//!   * presets: plugin state is a `3daw-device` JSON a project can take, and a 3DAW device JSON
//!     loads into the plugin with the same parameter values (both directions);
//!   * automation: a host param change lands at the chunk it was sent for.
const std = @import("std");
const core = @import("core");
const io = @import("io");
const engine = @import("engine");
const plugins = @import("plugins");
const opts = @import("fxplug_test");
const params = @import("params.zig");
const plugin = @import("plugin.zig");

const testing = std.testing;
const gpa = testing.allocator;
const P = core.project;
const F = core.fx;
const SR: f64 = 48_000;
const BLOCK: u32 = 512;
const Kind = params.Kind;

fn info(comptime kind: Kind) plugins.Info {
    const m = plugin.meta(kind);
    return .{ .format = .clap, .uid = m.id, .name = m.name, .path = @field(opts, @tagName(kind)) };
}

/// Test signal: impulse, a 220 Hz + 3.1 kHz pair at −12 dBFS with a level step (drives dynamics),
/// then silence (tails).
fn signal(i: usize) f32 {
    const t = @as(f64, @floatFromInt(i)) / SR;
    if (i == 0) return 0.5;
    if (i < 4_800) return 0;
    if (i < 38_400) {
        const a: f64 = if (i < 21_600) 0.25 else 0.6;
        return @floatCast(a * (0.7 * @sin(2 * std.math.pi * 220 * t) + 0.3 * @sin(2 * std.math.pi * 3100 * t)));
    }
    return 0;
}

const N = 57_600; // 1.2 s

fn input() ![]f32 {
    const x = try gpa.alloc(f32, N);
    for (x, 0..) |*s, i| s.* = signal(i);
    return x;
}

/// Plugin render, uneven blocks (exercises chunking against block boundaries).
fn renderPlugin(inst: *plugins.Instance, x: []const f32) ![2][]f32 {
    const out = [2][]f32{ try gpa.alloc(f32, x.len), try gpa.alloc(f32, x.len) };
    const sizes = [_]usize{ 512, 61, 128, 7, 333, 480 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < x.len) : (k += 1) {
        const n = @min(sizes[k % sizes.len], x.len - pos);
        const ins = [_][]const f32{ x[pos..][0..n], x[pos..][0..n] };
        const outs = [_][]f32{ out[0][pos..][0..n], out[1][pos..][0..n] };
        inst.process(&ins, &outs, @intCast(n));
        pos += n;
    }
    return out;
}

/// 3DAW engine render of `x` (mono clip) through one track holding `dev` (offline renderer).
fn renderEngine(dev: ?P.Device, x: []const f32) ![2][]f32 {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = SR };
    defer p.deinit(gpa);
    var store: io.MediaStore = .init(gpa, testing.io);
    defer store.deinit();
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = try gpa.dupe(f32, x);
    _ = try store.put(1, SR, ch);
    _ = try p.addMedia(gpa, "media/x.wav", SR, 1, x.len);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = core.time.sampleToTick(@floatFromInt(x.len), 120, SR) } });
    if (dev) |d| {
        const id = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = d.kind } })).created;
        const ti = p.trackIndex(t).?;
        var nd = d;
        nd.id = id;
        p.tracks.items[ti].devices.items[0] = nd;
        p.revision += 1;
    }
    return engine.renderToBuffers(gpa, &p, &store, .{});
}

fn free2(x: [2][]f32) void {
    gpa.free(x[0]);
    gpa.free(x[1]);
}

/// Largest |a − b| over both channels, in dBFS (−inf → −300).
fn nullDb(a: [2][]f32, b: [2][]f32, n: usize) f64 {
    var m: f64 = 0;
    for (0..2) |c| for (a[c][0..n], b[c][0..n]) |x, y| {
        m = @max(m, @abs(@as(f64, x) - y));
    };
    return if (m == 0) -300 else 20 * std.math.log10(m);
}

/// The engine's track gain at 0 dB / centre pan, measured (render without devices / input).
fn trackGain(x: []const f32) ![2]f32 {
    const r = try renderEngine(null, x);
    defer free2(r);
    return .{ r[0][0] / x[0], r[1][0] / x[0] };
}

fn scale(r: [2][]f32, g: [2]f32) void {
    for (r[0]) |*s| s.* /= g[0];
    for (r[1]) |*s| s.* /= g[1];
}

fn load(comptime kind: Kind) !*plugins.Instance {
    return plugins.host.loadInfo(gpa, info(kind), SR, BLOCK, .{ .offline = true });
}

const golden_kinds = [_]Kind{ .compressor, .reverb, .delay, .saturator, .limiter, .multiband, .eq, .scope, .correlation, .spectrum, .loudness, .width };

fn goldenDevice(comptime kind: Kind) P.Device {
    var d = params.defaultDevice(kind);
    switch (kind) {
        .compressor => {
            d.fx[F.comp.threshold] = -30;
            d.fx[F.comp.ratio] = 6;
            d.fx[F.comp.lookahead] = 2;
        },
        .eq => {
            d.eq[0] = .{ .on = true, .kind = .low_cut, .freq_hz = 80, .slope_db = 24 };
            d.eq[1] = .{ .on = true, .kind = .bell, .freq_hz = 3000, .gain_db = 6, .q = 1.5, .dyn = true, .dyn_thresh_db = -24, .dyn_range_db = -6 };
            d.eq[2] = .{ .on = true, .kind = .high_shelf, .freq_hz = 8000, .gain_db = -3 };
            d.eq_cfg.phase = .natural;
        },
        else => {},
    }
    return d;
}

test "every device loads through 3DAW's host: params, ports, latency" {
    inline for (std.meta.fields(Kind)) |f| {
        const kind: Kind = @enumFromInt(f.value);
        var inst = try load(kind);
        defer inst.deinit();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ps = try inst.params(arena.allocator());
        try testing.expectEqual(params.defs(kind).len, ps.len);
        const d0 = params.defaultDevice(kind);
        const want_lat = plugin.Fx(kind).latencyFor(&d0, SR, null);
        try testing.expectEqual(want_lat, inst.latency());
        const x = try input();
        defer gpa.free(x);
        const out = try renderPlugin(inst, x);
        defer free2(out);
        for (out[0]) |s| try testing.expect(std.math.isFinite(s));
    }
}

test "golden: plugin == 3DAW engine for the same device (null ≤ −120 dBFS)" {
    const x = try input();
    defer gpa.free(x);
    const g = try trackGain(x);
    inline for (golden_kinds) |kind| {
        const dev = goldenDevice(kind);
        var inst = try load(kind);
        defer inst.deinit();
        // load the device as a preset (what a 3DAW user would save) — exercises the state path
        const text = try io.project_file.deviceToJson(gpa, &dev, &.{});
        defer gpa.free(text);
        try inst.setState(text);
        const lat = inst.latency();
        const xp = try gpa.alloc(f32, N + lat);
        defer gpa.free(xp);
        @memcpy(xp[0..N], x);
        @memset(xp[N..], 0);
        const pl = try renderPlugin(inst, xp);
        defer free2(pl);
        const en = try renderEngine(dev, x);
        defer free2(en);
        scale(en, g);
        // engine output is aligned to song time; the plugin's is late by its reported latency
        const shifted = [2][]f32{ pl[0][lat..], pl[1][lat..] };
        const n = @min(en[0].len, N);
        const db = nullDb(shifted, en, n);
        if (db > -120) std.debug.print("  {s}: null {d:.1} dBFS (latency {d})\n", .{ @tagName(kind), db, lat });
        try testing.expect(db <= -120);
    }
}

test "presets: plugin state is a 3daw-device JSON both ways; param values match 3DAW normalisation" {
    var inst = try load(.reverb);
    defer inst.deinit();
    // host sets Space (param 0) to 0.5 normalised: 3DAW fromNorm(spec, 0.5)
    try testing.expect(inst.setParam(F.reverb.space, 0.5));
    const x = [_]f32{0} ** 512;
    var o = [2][512]f32{ undefined, undefined };
    inst.process(&.{ &x, &x }, &.{ &o[0], &o[1] }, 512);
    const st = try inst.getState(gpa);
    defer gpa.free(st);
    const pre = try io.project_file.deviceFromJson(gpa, st);
    try testing.expectEqual(P.DeviceKind.reverb, pre.device.kind);
    try testing.expectApproxEqRel(F.fromNorm(F.specs(.reverb)[F.reverb.space], 0.5), pre.device.fx[F.reverb.space], 1e-5);

    // the other way: a 3DAW EQ device (as a project stores it) into the plugin
    var e: P.Device = .{ .id = 42, .kind = .eq };
    e.eq[5] = .{ .on = true, .kind = .notch, .freq_hz = 440, .q = 8 };
    e.eq_cfg.out_gain_db = -2;
    const text = try io.project_file.deviceToJson(gpa, &e, &.{});
    defer gpa.free(text);
    var eq = try load(.eq);
    defer eq.deinit();
    try eq.setState(text);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ps = try eq.params(arena.allocator());
    var found: usize = 0;
    for (ps) |p| {
        if (p.id == P.params.eq(5, P.params.eq_on)) {
            try testing.expectEqual(@as(f64, 1), p.value);
            found += 1;
        }
        if (p.id == P.params.eq(5, P.params.eq_freq)) {
            // same normalisation as 3DAW's EQ automation (engine/automation.zig)
            try testing.expectApproxEqAbs(@as(f64, engine.automation.fromReal(.eq_freq, 440)), p.value, 1e-5);
            found += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), found);
    const back = try eq.getState(gpa);
    defer gpa.free(back);
    const pre2 = try io.project_file.deviceFromJson(gpa, back);
    try testing.expectEqual(e.eq[5].kind, pre2.device.eq[5].kind);
    try testing.expectApproxEqRel(@as(f32, 440), pre2.device.eq[5].freq_hz, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -2), pre2.device.eq_cfg.out_gain_db, 1e-4);
    // a preset of another kind is refused
    try testing.expectError(error.StateFailed, eq.setState(st));
}

test "automation: a host param change reaches the DSP (CLAP value = 3DAW normalised value)" {
    var inst = try load(.saturator);
    defer inst.deinit();
    const n = 4096;
    var x: [n]f32 = undefined;
    for (&x, 0..) |*s, i| s.* = @floatCast(0.3 * @sin(@as(f64, @floatFromInt(i)) * 0.05));
    var a: [2][n]f32 = undefined;
    inst.process(&.{ &x, &x }, &.{ &a[0], &a[1] }, n);
    // output gain −24 dB
    const spec = F.specs(.saturator)[F.sat.output];
    try testing.expect(inst.setParam(F.sat.output, F.toNorm(spec, -24)));
    var b: [2][n]f32 = undefined;
    inst.process(&.{ &x, &x }, &.{ &b[0], &b[1] }, n);
    var pa: f32 = 0;
    var pb: f32 = 0;
    for (a[0][n - 1024 ..], b[0][n - 1024 ..]) |p, q| {
        pa = @max(pa, @abs(p));
        pb = @max(pb, @abs(q));
    }
    // after the device's own smoothing: −24 dB (±0.5 dB)
    const db = 20 * std.math.log10(pb / pa);
    if (@abs(db + 24) > 0.5) std.debug.print("  automation: {d:.2} dB\n", .{db});
    try testing.expect(@abs(db + 24) <= 0.5);
    var tb: [64]u8 = undefined;
    try testing.expectEqualStrings("-24.0 dB", inst.valueToText(F.sat.output, F.toNorm(spec, -24), &tb).?);
}

// ---------------------------------------------------------------- shaper (needs a transport)

/// In-process CLAP harness with a playing transport (3DAW's own host passes none offline).
const Harness = struct {
    const k = engine.plugins.clap_abi;
    fn hostExt(_: *const k.Host, _: [*:0]const u8) callconv(.c) ?*const anyopaque {
        return null;
    }
    fn hostNop(_: *const k.Host) callconv(.c) void {}
    const host: k.Host = .{ .host_data = null, .name = "test", .vendor = "3DAW", .url = "", .version = "0", .get_extension = hostExt, .request_restart = hostNop, .request_process = hostNop, .request_callback = hostNop };
    fn inSize(_: *const k.InputEvents) callconv(.c) u32 {
        return 0;
    }
    fn inGet(_: *const k.InputEvents, _: u32) callconv(.c) ?*const k.EventHeader {
        return null;
    }
    fn outPush(_: *const k.OutputEvents, _: *const k.EventHeader) callconv(.c) bool {
        return true;
    }
    const in_ev: k.InputEvents = .{ .ctx = null, .size = inSize, .get = inGet };
    const out_ev: k.OutputEvents = .{ .ctx = null, .try_push = outPush };

    /// Render `x` through a shaper preset at 120 BPM, 4/4, playing from song position 0.
    fn render(text: []const u8, x: []const f32) ![2][]f32 {
        const p = plugin.Fx(.shaper).create(&host).?;
        defer p.destroy(p);
        if (!p.init(p)) return error.InitFailed;
        const st: *const k.PluginState = @ptrCast(@alignCast(p.get_extension(p, k.EXT_STATE).?));
        const Src = struct {
            data: []const u8,
            pos: usize = 0,
            fn read(is: *const k.IStream, buf: ?*anyopaque, size: u64) callconv(.c) i64 {
                const self: *@This() = @ptrCast(@alignCast(is.ctx.?));
                const n = @min(size, self.data.len - self.pos);
                const dst: [*]u8 = @ptrCast(buf.?);
                @memcpy(dst[0..n], self.data[self.pos..][0..n]);
                self.pos += n;
                return @intCast(n);
            }
        };
        var src: Src = .{ .data = text };
        const is: k.IStream = .{ .ctx = &src, .read = Src.read };
        if (!st.load(p, &is)) return error.StateFailed;
        if (!p.activate(p, SR, 1, BLOCK)) return error.ActivateFailed;
        defer p.deactivate(p);
        _ = p.start_processing(p);
        const out = [2][]f32{ try gpa.alloc(f32, x.len), try gpa.alloc(f32, x.len) };
        var pos: usize = 0;
        while (pos < x.len) {
            const n = @min(BLOCK, x.len - pos);
            const tr: plugin.Transport = .{
                .header = .{ .size = @sizeOf(plugin.Transport), .time = 0, .type = 9 },
                .flags = plugin.T_HAS_TEMPO | plugin.T_HAS_BEATS | plugin.T_HAS_TSIG | plugin.T_PLAYING,
                .song_pos_beats = @intFromFloat(@round(@as(f64, @floatFromInt(pos)) / SR * 2.0 * plugin.beattime)),
                .song_pos_seconds = 0,
                .tempo = 120,
                .tempo_inc = 0,
                .loop_start_beats = 0,
                .loop_end_beats = 0,
                .loop_start_seconds = 0,
                .loop_end_seconds = 0,
                .bar_start = 0,
                .bar_number = 0,
                .tsig_num = 4,
                .tsig_denom = 4,
            };
            const ins = [2][*]f32{ @constCast(x[pos..].ptr), @constCast(x[pos..].ptr) };
            const outs = [2][*]f32{ out[0][pos..].ptr, out[1][pos..].ptr };
            const ib: k.AudioBuffer = .{ .data32 = &ins, .channel_count = 2 };
            var ob: k.AudioBuffer = .{ .data32 = &outs, .channel_count = 2 };
            const pr: k.Process = .{ .steady_time = @intCast(pos), .frames_count = @intCast(n), .transport = &tr, .audio_inputs = &ib, .audio_outputs = &ob, .audio_inputs_count = 1, .audio_outputs_count = 1, .in_events = &in_ev, .out_events = &out_ev };
            _ = p.process(p, &pr);
            pos += n;
        }
        p.stop_processing(p);
        return out;
    }
};

test "golden: shaper (tempo-synced, host transport) == 3DAW engine" {
    const x = try input();
    defer gpa.free(x);
    const g = try trackGain(x);
    inline for ([_]P.ShapeTarget{ .volume, .pan, .filter_cutoff, .drive }) |target| {
        var dev = params.defaultDevice(.shaper);
        dev.shape = P.Shape.forTarget(target);
        dev.shape.rate = .eighth;
        dev.shape.n = 3;
        dev.shape.points[0] = .{ .x = 0, .y = 1 };
        dev.shape.points[1] = .{ .x = 0.5, .y = 0.1, .bend = 0.4 };
        dev.shape.points[2] = .{ .x = 1, .y = 1 };
        const text = try io.project_file.deviceToJson(gpa, &dev, &.{});
        defer gpa.free(text);
        const pl = try Harness.render(text, x);
        defer free2(pl);
        const en = try renderEngine(dev, x);
        defer free2(en);
        scale(en, g);
        const db = nullDb(pl, en, @min(N, en[0].len));
        if (db > -120) std.debug.print("  shaper {s}: null {d:.1} dBFS\n", .{ @tagName(target), db });
        try testing.expect(db <= -120);
        // and it really shapes (not a pass-through)
        var diff: f32 = 0;
        for (pl[0], x) |a, b| diff = @max(diff, @abs(a - b));
        try testing.expect(diff > 0.01);
    }
}
