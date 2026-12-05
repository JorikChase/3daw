//! bench-ui: the M1 UI on a 200-track project at display rate (R4 method), with real D49
//! summaries built by src/io/summary.zig from synthesised material.
//!
//!   zig build bench-ui -- --seconds 10 --hz 120 --mode rainbow --out bench.json
//!   … --mode clip|rainbow|3band|spectrogram|mixed  --screenshot shot.png  --tree tree.json  --selftest
//!
//! The window is a floating non-activating panel so it is composited even when a full-screen
//! app owns the Space; samples are taken only while it is visible.
const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const summary = @import("summary");
const synth = @import("bench_audio.zig");

const tpq = core.time.ticks_per_quarter;
const variants = 3;
const sr: f64 = 48_000;

const Opts = struct {
    seconds: f64 = 8,
    hz: f64 = 120,
    mode: []const u8 = "rainbow",
    tracks: usize = 200,
    out: ?[]const u8 = null,
    screenshot: ?[]const u8 = null,
    tree: ?[]const u8 = null,
    selftest: bool = false,
    gpu_bench: u32 = 500,
};

extern fn clock_gettime_nsec_np(clock: c_int) u64;
fn now() u64 {
    return clock_gettime_nsec_np(8);
}
const cstd = @cImport(@cInclude("stdio.h"));
fn writeFile(path: []const u8, data: []const u8) void {
    var b: [1024]u8 = undefined;
    const z = std.fmt.bufPrintZ(&b, "{s}", .{path}) catch return;
    const f = cstd.fopen(z.ptr, "wb") orelse return;
    defer _ = cstd.fclose(f);
    _ = cstd.fwrite(data.ptr, 1, data.len, f);
}

const Provider = struct {
    sums: []summary.Summary,
    fn info(ctx: ?*anyopaque, id: core.MediaId) ?ui.SummaryInfo {
        const p: *Provider = @ptrCast(@alignCast(ctx));
        if (id == 0 or id > p.sums.len) return null;
        const s = &p.sums[id - 1];
        return .{ .sample_rate = s.sample_rate, .hop = s.hop, .levels = @intCast(s.levels.len) };
    }
    fn level(ctx: ?*anyopaque, id: core.MediaId, k: u32) ?ui.SummaryLevel {
        const p: *Provider = @ptrCast(@alignCast(ctx));
        const l = p.sums[id - 1].levels[k];
        return .{ .words = l.words, .spectrum = l.spectrum };
    }
};

/// Stand-in for dsp.eq.curveDb (the UI never imports dsp): sum of Gaussian bumps per band.
fn fakeResponse(_: ?*anyopaque, bands: *const [core.project.eq_bands]core.EqBand, _: f64, freqs: []const f64, out: []f64) void {
    for (freqs, out) |f, *o| {
        var db: f64 = 0;
        for (bands) |b| if (b.on) {
            const d = @log(f / b.freq_hz) * b.q;
            db += b.gain_db * @exp(-d * d);
        };
        o.* = db;
    }
}

fn parseArgs(gpa: std.mem.Allocator) !Opts {
    var o = Opts{};
    const C = @cImport(@cInclude("crt_externs.h"));
    const argc: usize = @intCast(C._NSGetArgc().*);
    const argv: [*][*:0]const u8 = @ptrCast(C._NSGetArgv().*);
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        const a = std.mem.span(argv[i]);
        const nxt = if (i + 1 < argc) std.mem.span(argv[i + 1]) else "";
        if (std.mem.eql(u8, a, "--seconds")) {
            o.seconds = try std.fmt.parseFloat(f64, nxt);
            i += 1;
        } else if (std.mem.eql(u8, a, "--hz")) {
            o.hz = try std.fmt.parseFloat(f64, nxt);
            i += 1;
        } else if (std.mem.eql(u8, a, "--mode")) {
            o.mode = try gpa.dupe(u8, nxt);
            i += 1;
        } else if (std.mem.eql(u8, a, "--tracks")) {
            o.tracks = try std.fmt.parseInt(usize, nxt, 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--out")) {
            o.out = try gpa.dupe(u8, nxt);
            i += 1;
        } else if (std.mem.eql(u8, a, "--screenshot")) {
            o.screenshot = try gpa.dupe(u8, nxt);
            i += 1;
        } else if (std.mem.eql(u8, a, "--tree")) {
            o.tree = try gpa.dupe(u8, nxt);
            i += 1;
        } else if (std.mem.eql(u8, a, "--gpu-bench")) {
            o.gpu_bench = try std.fmt.parseInt(u32, nxt, 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--selftest")) o.selftest = true;
    }
    return o;
}

fn rgb24(c: u32) u32 {
    return (c & 0xff) << 16 | (c & 0xff00) | ((c >> 16) & 0xff);
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    const o = try parseArgs(gpa);

    // --- media: 12 track types × 3 variants, 16 s each, summaries via io/summary.zig
    const t_syn = now();
    const n_media = synth.KINDS.len * variants;
    const frames: usize = @intFromFloat(sr * 60.0 / synth.BPM * synth.SYNTH_BEATS);
    const sums = try gpa.alloc(summary.Summary, n_media);
    const buf = try gpa.alloc(f32, frames);
    var synth_ns: u64 = 0;
    var sum_ns: u64 = 0;
    const ncpu: u32 = @intCast(std.Thread.getCpuCount() catch 4);
    for (0..n_media) |m| {
        const a = now();
        synth.synth(m / variants, @intCast(m % variants), buf, @intFromFloat(sr));
        const b = now();
        sums[m] = try summary.build(gpa, &.{buf}, sr, .{ .threads = ncpu });
        synth_ns += b - a;
        sum_ns += now() - b;
    }
    _ = t_syn;
    var prov = Provider{ .sums = sums };
    var bytes: usize = 0;
    for (sums) |*s| bytes += s.bytes();

    // --- project: 200 tracks, ~42 clips each over 256 bars
    var p: core.Project = .{};
    for (0..n_media) |m| {
        var nb: [48]u8 = undefined;
        _ = try p.addMedia(gpa, try std.fmt.bufPrint(&nb, "media/{s}-{d}.wav", .{ synth.KINDS[m / variants], m % variants + 1 }), sr, 1, frames);
    }
    const tok = ui.tokens.defaults();
    var rng: u64 = 0x9e3779b97f4a7c15;
    const xs = struct {
        fn f(s: *u64) u64 {
            s.* ^= s.* << 13;
            s.* ^= s.* >> 7;
            s.* ^= s.* << 17;
            return s.*;
        }
    }.f;
    var n_clips: usize = 0;
    for (0..o.tracks) |i| {
        var nb: [48]u8 = undefined;
        const kind = i % synth.KINDS.len;
        const col = rgb24(tok.clip_colors[(i * 5) % 16]);
        const tid = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from(try std.fmt.bufPrint(&nb, "{d:0>3} {s}", .{ i + 1, synth.KINDS[kind] })), .color = col } })).created;
        var bar: i64 = 0;
        var k: usize = 0;
        while (true) {
            bar += @intCast(xs(&rng) % 4);
            const len: i64 = 1 + @as(i64, @intCast(xs(&rng) % 8));
            if (bar + len > 256) break;
            k += 1;
            const media: core.MediaId = @intCast(kind * variants + xs(&rng) % variants + 1);
            const len_frames: u64 = @intCast(@divTrunc(len * 4 * @as(i64, @intFromFloat(sr * 60 / synth.BPM)), 1));
            const off = xs(&rng) % (frames - @min(frames, len_frames) + 1);
            const c_col: ?u32 = if (xs(&rng) % 5 == 0) rgb24(tok.clip_colors[xs(&rng) % 16]) else null;
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = tid, .media = media, .start = bar * 4 * tpq, .length = len * 4 * tpq, .offset = off, .name = core.Name.from(try std.fmt.bufPrint(&nb, "{s} {d}", .{ synth.KINDS[kind], k })), .color = c_col } });
            n_clips += 1;
            bar += len;
        }
    }
    // EQ on track 1 with a few bands, so the device panel draws a live curve
    const dev = (try p.apply(gpa, .{ .add_device = .{ .track = p.tracks.items[0].id, .kind = .eq } })).created;
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = dev, .band = 0, .value = .{ .on = true, .kind = .low_cut, .freq_hz = 60 } } });
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = dev, .band = 2, .value = .{ .on = true, .freq_hz = 350, .gain_db = -4, .q = 1.4 } } });
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = dev, .band = 5, .value = .{ .on = true, .freq_hz = 4000, .gain_db = 5, .q = 0.8 } } });

    // view mode
    if (std.mem.eql(u8, o.mode, "mixed")) {
        p.view_mode = .rainbow;
        for (p.tracks.items, 0..) |*t, i| {
            t.view_mode = if (i % 4 == 0) .spectrogram else if (i % 4 == 2) .three_band else null;
            if (t.view_mode == null) for (t.clips.items, 0..) |*c, k| {
                if (k % 5 == 0) c.view_mode = .clip_colour;
            };
        }
    } else if (std.mem.eql(u8, o.mode, "clip")) p.view_mode = .clip_colour else if (std.mem.eql(u8, o.mode, "3band")) p.view_mode = .three_band else if (std.mem.eql(u8, o.mode, "spectrogram")) p.view_mode = .spectrogram else p.view_mode = .rainbow;

    var win = try ui.Window.create(gpa, "design/tokens.json", .{ .float_panel = true, .summaries = .{ .ctx = &prov, .info = Provider.info, .level = Provider.level }, .response = .{ .call = fakeResponse }, .title = "3DAW bench-ui" });
    defer win.deinit();
    win.view.sel_track = p.tracks.items[0].id;

    // --- run
    const max_samples = 100_000;
    const interval = try gpa.alloc(f64, max_samples);
    const cpu = try gpa.alloc(f64, max_samples);
    var ns: usize = 0;
    var visible_frames: usize = 0;
    var start: u64 = 0;
    var prev: u64 = 0;
    var frame_no: usize = 0;
    const meters = try gpa.alloc(ui.Meter, p.tracks.items.len);
    var st_pass: usize = 0;
    var st_total: usize = 0;
    var max_inst: usize = 0;
    var inst_sum: usize = 0;
    while (!win.shouldClose()) : (frame_no += 1) {
        win.waitFrameHz(o.hz);
        const t = now();
        if (win.isVisible()) visible_frames += 1;
        if (start == 0 and visible_frames > 0) start = t;
        if (start == 0 and frame_no > 600) start = t;
        const el = if (start == 0) 0 else @as(f64, @floatFromInt(t - start)) / 1e9;
        if (el > o.seconds + 1) break;
        // auto-scroll: whole track list top→bottom→top every 6 s, 600 pt/s horizontally
        const L = win.view.layout();
        const content_h = @as(f32, @floatFromInt(p.tracks.items.len)) * L.track_h;
        const ph = @mod(el, 6.0) / 6.0;
        const tri: f32 = @floatCast(if (ph < 0.5) ph * 2 else 2 - ph * 2);
        win.view.scroll_y = tri * @max(0, content_h - L.arr.h);
        win.view.scroll_x = @floatCast(@mod(el * 600, 256 * 4 * 20 - @as(f64, L.lanes.w)));
        for (meters, 0..) |*m, i| {
            const v: f32 = @floatCast(0.5 + 0.45 * @sin(el * 3 + @as(f64, @floatFromInt(i))));
            m.* = .{ .peak = .{ v, v * 0.9 } };
        }
        const status: ui.Status = .{ .playhead = core.time.quarters(el * 2), .playing = true, .loop_on = true, .loop_start = 0, .loop_end = 16 * tpq, .meters = meters, .master = .{ .peak = .{ 0.7, 0.6 } } };

        if (o.selftest and visible_frames == 40) {
            // inject through the same queue as OS input: click Play, press V, Cmd+T
            const n = win.view.findNode(.play).?;
            try win.inject(.{ .pointer_down = .{ .x = n.rect.x + 5, .y = n.rect.y + 5 } });
            try win.inject(.{ .pointer_up = .{ .x = n.rect.x + 5, .y = n.rect.y + 5 } });
            try win.inject(.{ .key = .{ .key = .v } });
            try win.inject(.{ .key = .{ .key = .t, .mods = .{ .cmd = true } } });
            try win.inject(.{ .file_drop = .{ .x = L.lanes.x + 100, .y = L.arr.y + 10, .paths = &.{"/tmp/x.wav"} } });
        }
        const reqs = win.frame(&p, status);
        if (o.selftest and visible_frames == 40) {
            const want = [_][]const u8{ "transport.play", "set_view_mode", "add_track", "import" };
            const got = [_]bool{
                for (reqs) |r| (if (r == .transport and r.transport == .play) break true) else false,
                for (reqs) |r| (if (r == .edit and r.edit.cmd == .set_view_mode) break true) else false,
                for (reqs) |r| (if (r == .edit and r.edit.cmd == .add_track) break true) else false,
                for (reqs) |r| (if (r == .import) break true) else false,
            };
            for (want, got) |w, g| {
                st_total += 1;
                if (g) st_pass += 1;
                std.debug.print("selftest inject → {s}: {s}\n", .{ w, if (g) "PASS" else "FAIL" });
            }
        }
        // the bench does not apply edits (keeps the project fixed for timing)
        const cpu_ms = win.last_cpu_ms;
        const n_inst = win.view.n_instances;
        if (visible_frames > 30 and win.last.ok and ns < max_samples and frame_no > 0) {
            interval[ns] = @as(f64, @floatFromInt(t - prev)) / 1e6;
            cpu[ns] = cpu_ms;
            ns += 1;
            max_inst = @max(max_inst, n_inst);
            inst_sum += n_inst;
        }
        prev = t;
    }

    if (o.screenshot) |path| {
        const png = try win.screenshot(gpa, null);
        writeFile(path, png);
        std.debug.print("screenshot -> {s} ({d} KiB)\n", .{ path, png.len / 1024 });
    }
    if (o.tree) |path| {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        const t0 = now();
        try win.tree(&aw.writer);
        const tree_ms = @as(f64, @floatFromInt(now() - t0)) / 1e6;
        writeFile(path, aw.written());
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
        std.debug.print("tree -> {s}: {d} nodes, {d} KiB, {d:.2} ms, valid JSON\n", .{ path, parsed.value.object.get("nodes").?.array.items.len, aw.written().len / 1024, tree_ms });
    }
    const gpu_ms = win.gpuBench(o.gpu_bench);
    if (ns < 10) {
        std.debug.print("not enough visible frames ({d})\n", .{ns});
        return;
    }
    std.mem.sort(f64, interval[0..ns], {}, std.sort.asc(f64));
    std.mem.sort(f64, cpu[0..ns], {}, std.sort.asc(f64));
    const pct = struct {
        fn f(v: []const f64, q: f64) f64 {
            return v[@intFromFloat(@floor(q * @as(f64, @floatFromInt(v.len - 1))))];
        }
    }.f;
    var sum: f64 = 0;
    var missed: usize = 0;
    const budget = 1000.0 / o.hz;
    for (interval[0..ns]) |x| {
        sum += x;
        if (x > budget * 1.5) missed += 1;
    }
    var jb: [1024]u8 = undefined;
    const js = try std.fmt.bufPrint(&jb, "{{\"mode\":\"{s}\",\"hz\":{d:.0},\"display_hz\":{d},\"tracks\":{d},\"clips\":{d},\"frames\":{d},\"fps\":{d:.2},\"missed\":{d},\"interval_ms\":{{\"p50\":{d:.3},\"p99\":{d:.3},\"max\":{d:.3}}},\"cpu_ms\":{{\"p50\":{d:.3},\"p99\":{d:.3},\"max\":{d:.3}}},\"gpu_ms_offscreen\":{d:.3},\"instances\":{{\"mean\":{d},\"max\":{d}}},\"media\":{d},\"summary_ms\":{d:.1},\"synth_ms\":{d:.1},\"summary_bytes\":{d},\"selftest\":\"{d}/{d}\"}}\n", .{
        o.mode,                    o.hz,                   win.displayHz(),          p.tracks.items.len,   n_clips,            ns,             1000.0 / (sum / @as(f64, @floatFromInt(ns))), missed,
        pct(interval[0..ns], 0.5), pct(interval[0..ns], 0.99), interval[ns - 1],      pct(cpu[0..ns], 0.5), pct(cpu[0..ns], 0.99), cpu[ns - 1], gpu_ms, inst_sum / ns, max_inst, n_media,
        @as(f64, @floatFromInt(sum_ns)) / 1e6, @as(f64, @floatFromInt(synth_ns)) / 1e6, bytes, st_pass, st_total,
    });
    std.debug.print("{s}", .{js});
    if (o.out) |path| writeFile(path, js);
}
