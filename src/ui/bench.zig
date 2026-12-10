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
    palette: bool = false,
    check_layout: bool = false,
    gpu_bench: u32 = 500,
    /// D59 theme id (design/themes); classic is the default look (D77).
    theme: []const u8 = "classic",
    /// D109 screenshots: select the first clip with warp on/off (the clip bar's glass switches
    /// in the Aero and 3die looks), no auto-scroll; `--hold-warp` keeps its switch pressed.
    clip_bar: ?bool = null,
    hold_warp: bool = false,
};

fn now() u64 {
    return core.rt.clockNs(8);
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

const FakePalette = struct {
    fn query(_: ?*anyopaque, text: []const u8, scope: ui.types.PaletteScope, sink: *const ui.types.PaletteSink) void {
        _ = .{ text, scope };
        sink.add(.{ .section = .track, .key = 100, .title = "001 Kick", .detail = "42 clips", .score = 1 });
        sink.add(.{ .section = .clip, .key = 101, .title = "Kick 12", .detail = "001 Kick, bar 37" });
        sink.add(.{ .section = .sample, .key = 102, .title = "kick_909.wav", .detail = "~/Samples/Drums", .duration_s = 0.8 });
        const acts = [_][]const u8{ "Add track", "Add shaper lane", "Toggle loop", "Share session" };
        for (acts, 0..) |a, i| sink.add(.{ .section = .action, .key = i, .title = a, .detail = "action" });
        sink.add(.{ .section = .device, .key = 10, .title = "EQ" });
        sink.add(.{ .section = .device, .key = 11, .title = "Shaper" });
        const snd = [_][]const u8{ "Kick 909 punchy", "Rain on window", "Vinyl crackle loop", "Snare roll" };
        const lic = [_]ui.types.Licence{ .cc0, .cc_by, .cc_by_nc, .cc_by_sa };
        for (snd, 0..) |n, i| sink.add(.{ .section = .sound, .key = 20 + i, .title = n, .detail = "freesound user", .licence = lic[i], .duration_s = 1.5 + @as(f32, @floatFromInt(i)) * 20 });
    }
    fn revision(_: ?*anyopaque) u64 {
        return 1;
    }
};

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
        } else if (std.mem.eql(u8, a, "--theme")) {
            o.theme = try gpa.dupe(u8, nxt);
            i += 1;
        } else if (std.mem.eql(u8, a, "--tracks")) {
            o.tracks = try std.fmt.parseInt(usize, nxt, 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--out")) {
            o.out = try gpa.dupe(u8, nxt);
            i += 1;
        } else if (std.mem.eql(u8, a, "--clip-bar")) {
            o.clip_bar = std.mem.eql(u8, nxt, "on");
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
        } else if (std.mem.eql(u8, a, "--hold-warp")) o.hold_warp = true else if (std.mem.eql(u8, a, "--selftest")) o.selftest = true else if (std.mem.eql(u8, a, "--palette")) o.palette = true else if (std.mem.eql(u8, a, "--check-layout")) o.check_layout = true;
    }
    return o;
}

fn rgb24(c: u32) u32 {
    return (c & 0xff) << 16 | (c & 0xff00) | ((c >> 16) & 0xff);
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    if (hasArg("--open-close")) return openClose();
    if (hasArg("--layout")) return layoutBench();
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
    // M2 content: shaper lanes on every 3rd track (4-point curves), a clip lane on every 7th clip,
    // fades on every clip
    var n_lanes: usize = 0;
    for (p.tracks.items, 0..) |*tr, i| {
        if (i % 3 == 0) {
            const lid = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = tr.id, .target = if (i % 2 == 0) .volume else .filter_cutoff } })).created;
            var sh: core.project.Shape = .{ .rate = if (i % 2 == 0) .quarter else .bar_1, .n = 4 };
            sh.points[0] = .{ .x = 0, .y = 1 };
            sh.points[1] = .{ .x = 0.3, .y = 0.2, .bend = -0.5 };
            sh.points[2] = .{ .x = 0.7, .y = 0.8, .bend = 0.4 };
            sh.points[3] = .{ .x = 1, .y = 1 };
            _ = try p.apply(gpa, .{ .set_shape = .{ .target = lid, .shape = sh } });
            n_lanes += 1;
        }
        const tid = tr.id;
        var k: usize = 0;
        while (k < p.tracks.items[i].clips.items.len) : (k += 1) {
            const c = p.tracks.items[i].clips.items[k];
            const fl = @min(@divTrunc(c.length, 8), tpq);
            _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = c.id, .fade_in = fl, .fade_out = fl, .shape = .equal_power } });
            if (k % 7 == 3) {
                _ = try p.apply(gpa, .{ .add_shaper_lane = .{ .track = tid, .clip = c.id, .target = .pan } });
                n_lanes += 1;
            }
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

    var win = try ui.Window.create(gpa, "design/tokens.json", .{ .float_panel = true, .palette = .{ .query_scoped = FakePalette.query, .revision = FakePalette.revision }, .summaries = .{ .ctx = &prov, .info = Provider.info, .level = Provider.level }, .response = .{ .call = fakeResponse }, .title = "3DAW bench-ui", .look = o.theme });
    defer win.deinit();
    win.view.sel_track = p.tracks.items[0].id;
    if (o.check_layout) return checkLayout(gpa, win, &p);
    var held: ?core.Id = null;
    if (o.clip_bar) |on| {
        const c = &p.tracks.items[0].clips.items[0];
        c.warp.on = on;
        win.view.sel_clip = c.id;
        held = c.id;
    }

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
        if (held) |cid| {
            if (o.hold_warp) win.view.pressed = .{ .clip_warp = cid };
        }
        const content_h = @as(f32, @floatFromInt(p.tracks.items.len)) * L.track_h;
        const ph = @mod(el, 6.0) / 6.0;
        const tri: f32 = @floatCast(if (ph < 0.5) ph * 2 else 2 - ph * 2);
        if (held == null) win.view.scroll_y = tri * @max(0, content_h - L.arr.h);
        if (held == null) win.view.scroll_x = @floatCast(@mod(el * 600, 256 * 4 * 20 - @as(f64, L.lanes.w)));
        for (meters, 0..) |*m, i| {
            const v: f32 = @floatCast(0.5 + 0.45 * @sin(el * 3 + @as(f64, @floatFromInt(i))));
            m.* = .{ .peak = .{ v, v * 0.9 } };
        }
        const status: ui.Status = .{ .playhead = core.time.quarters(el * 2), .playing = true, .loop_on = true, .loop_start = 0, .loop_end = 16 * tpq, .meters = meters, .master = .{ .peak = .{ 0.7, 0.6 } }, .message = "Bench: 200 tracks, 8525 clips, 3 peers", .severity = .info };

        if (o.selftest and visible_frames == 40) {
            // inject through the same queue as OS input: click Play, press V, Cmd+T
            const n = win.view.findNode(.play).?;
            try win.inject(.{ .pointer_down = .{ .x = n.rect.x + 5, .y = n.rect.y + 5 } });
            try win.inject(.{ .pointer_up = .{ .x = n.rect.x + 5, .y = n.rect.y + 5 } });
            try win.inject(.{ .key = .{ .key = .v } });
            try win.inject(.{ .key = .{ .key = .t, .mods = .{ .cmd = true } } });
            try win.inject(.{ .file_drop = .{ .x = L.lanes.x + 100, .y = L.arr.y + 10, .paths = &.{"/tmp/x.wav"} } });
        }
        if (o.palette and visible_frames == 5) {
            try win.inject(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
            try win.inject(.{ .text = .{ .text = "ki" } });
            try win.inject(.{ .pointer_move = .{ .x = L.w / 2, .y = 80 } }); // hover reveals the scope chips (D50)
        }
        // three collaborators: cursors sweep across visible tracks, each with a selection
        const first_t: usize = @intFromFloat(@max(0, win.view.scroll_y / L.track_h));
        var peers: [3]ui.types.Peer = undefined;
        var peer_sel: [3][1]core.Id = undefined;
        const names = [_][]const u8{ "Ana", "Bo", "Chen" };
        for (0..3) |k| {
            const ti = @min(p.tracks.items.len - 1, first_t + 2 + k * 5);
            const tr = &p.tracks.items[ti];
            peer_sel[k][0] = if (tr.clips.items.len > 0) tr.clips.items[tr.clips.items.len / 2].id else 0;
            const x_q = win.view.scroll_x / win.view.ppq + 10 + @as(f32, @floatCast(@sin(el * 2 + @as(f64, @floatFromInt(k))) * 20 + 20));
            peers[k] = .{ .id = k + 1, .name = names[k], .color = @intCast(k * 2 + 1), .cursor = .{ .track = tr.id, .tick = core.time.quarters(x_q) }, .selected_clips = &peer_sel[k], .idle = k == 2 };
        }
        const reqs = win.frameWith(&p, status, .{ .peers = &peers, .sharing = true, .ticket = "3daw:bench" });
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
    const js = try std.fmt.bufPrint(&jb, "{{\"theme\":\"{s}\",\"mode\":\"{s}\",\"hz\":{d:.0},\"display_hz\":{d},\"tracks\":{d},\"clips\":{d},\"frames\":{d},\"fps\":{d:.2},\"missed\":{d},\"interval_ms\":{{\"p50\":{d:.3},\"p99\":{d:.3},\"max\":{d:.3}}},\"cpu_ms\":{{\"p50\":{d:.3},\"p99\":{d:.3},\"max\":{d:.3}}},\"gpu_ms_offscreen\":{d:.3},\"instances\":{{\"mean\":{d},\"max\":{d}}},\"media\":{d},\"summary_ms\":{d:.1},\"synth_ms\":{d:.1},\"summary_bytes\":{d},\"selftest\":\"{d}/{d}\",\"lanes\":{d},\"palette\":{}}}\n", .{
        o.theme, o.mode,                    o.hz,                       win.displayHz(),                       p.tracks.items.len,                      n_clips,               ns,          1000.0 / (sum / @as(f64, @floatFromInt(ns))), missed,
        pct(interval[0..ns], 0.5), pct(interval[0..ns], 0.99), interval[ns - 1],                      pct(cpu[0..ns], 0.5),                    pct(cpu[0..ns], 0.99), cpu[ns - 1], gpu_ms,                                       inst_sum / ns,
        max_inst,                  n_media,                    @as(f64, @floatFromInt(sum_ns)) / 1e6, @as(f64, @floatFromInt(synth_ns)) / 1e6, bytes,                 st_pass,     st_total,                                     n_lanes,
        o.palette,
    });
    std.debug.print("{s}", .{js});
    if (o.out) |path| writeFile(path, js);
}

/// Windowed layout check (M1 bug: the UI was offset by the window's screen origin). Resizes one
/// live window through several sizes and checks the view, layer, drawable and tree bounds.
fn checkLayout(gpa: std.mem.Allocator, win: *ui.Window, p: *core.Project) !void {
    const sizes = [_][2]f64{ .{ 1440, 900 }, .{ 2000, 1260 }, .{ 900, 600 }, .{ 2560, 1440 }, .{ 1280, 800 } };
    var fails: usize = 0;
    for (sizes) |sz| {
        win.setContentSize(sz[0], sz[1]);
        for (0..6) |_| {
            win.waitFrame();
            _ = win.frame(p, .{});
        }
        const g = win.geometry();
        const exp_w: u32 = @intFromFloat(@round(@as(f64, g.content.w) * g.scale));
        const exp_h: u32 = @intFromFloat(@round(@as(f64, g.content.h) * g.scale));
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try win.tree(&aw.writer);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
        defer parsed.deinit();
        var tb = [4]f64{ -1, -1, -1, -1 };
        var hb = [4]f64{ -1, -1, -1, -1 };
        var hdr_buf: [64]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&hdr_buf, "arrangement.track.{d}.header", .{p.tracks.items[0].id});
        for (parsed.value.object.get("nodes").?.array.items) |n| {
            const id = n.object.get("id").?.string;
            const b = n.object.get("bounds").?.array.items;
            const bb = [4]f64{ num(b[0]), num(b[1]), num(b[2]), num(b[3]) };
            if (std.mem.eql(u8, id, "transport")) tb = bb;
            if (std.mem.eql(u8, id, hdr)) hb = bb;
        }
        // D54: a docked editor NSView placed by a top-left rect lands at the flipped frame
        const dock_ok = blk: {
            const objc = ui.platform;
            var sub = objc.msg(objc.id, objc.cls("NSView"), "alloc", .{});
            sub = objc.msg(objc.id, sub, "initWithFrame:", .{objc.CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1, .height = 1 } }});
            defer objc.msg(void, sub, "release", .{});
            win.dockView(sub.?, .{ .x = 100, .y = 200, .w = 300, .h = 150 });
            const fr = objc.msg(objc.CGRect, sub, "frame", .{});
            const sup = objc.msg(objc.id, sub, "superview", .{});
            const top_is_editor = blk2: {
                const subs = objc.msg(objc.id, win.contentView(), "subviews", .{});
                const last = objc.msg(objc.id, subs, "lastObject", .{});
                break :blk2 last == sub;
            };
            win.dockView(sub.?, null);
            const gone = objc.msg(objc.id, sub, "superview", .{}) == null;
            break :blk sup == @as(objc.id, win.contentView()) and top_is_editor and gone and fr.origin.x == 100 and @abs(fr.origin.y - (g.content.h - 200 - 150)) < 0.5 and fr.size.width == 300 and fr.size.height == 150;
        };
        const checks = [_]struct { []const u8, bool }{
            .{ "docked editor view: frame y-flipped, above Metal, removable", dock_ok },
            .{ "view origin (0,0)", g.view.x == 0 and g.view.y == 0 },
            .{ "view size == content", g.view.w == g.content.w and g.view.h == g.content.h },
            .{ "layer == view bounds", g.layer.x == 0 and g.layer.y == 0 and g.layer.w == g.view.w and g.layer.h == g.view.h },
            .{ "drawable == content x scale", g.drawable[0] == exp_w and g.drawable[1] == exp_h },
            // macOS clamps a window to the screen: larger requests come back smaller, not wrong
            .{ "content == requested (or clamped to the screen)", g.content.w > 0 and g.content.h > 0 and g.content.w <= sz[0] + 1 and g.content.h <= sz[1] + 1 },
            .{ "tree: transport at (0,0), full width", tb[0] == 0 and tb[1] == 0 and @abs(tb[2] - g.content.w) < 0.5 },
            .{ "tree: first track header at x=0", hb[0] == 0 and hb[1] >= 40 },
        };
        for (checks) |ck| {
            if (!ck[1]) fails += 1;
            std.debug.print("layout {d:.0}x{d:.0} @{d:.0}x: {s}: {s}\n", .{ sz[0], sz[1], g.scale, ck[0], if (ck[1]) "PASS" else "FAIL" });
        }
        if (fails > 0) std.debug.print("  view {any} content {any} layer {any} drawable {any} transport {any}\n", .{ g.view, g.content, g.layer, g.drawable, tb });
    }
    std.debug.print("check-layout: {s} ({d} failures)\n", .{ if (fails == 0) "ALL PASS" else "FAILED", fails });
    if (fails > 0) std.process.exit(1);
}

fn num(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => -1,
    };
}

fn hasArg(name: []const u8) bool {
    const C = @cImport(@cInclude("crt_externs.h"));
    const argc: usize = @intCast(C._NSGetArgc().*);
    const argv: [*][*:0]const u8 = @ptrCast(C._NSGetArgv().*);
    for (1..argc) |i| if (std.mem.eql(u8, std.mem.span(argv[i]), name)) return true;
    return false;
}

/// Repeated open/close under a leak-checking allocator: events (keys, typed text, pointer,
/// file drop) are queued, some processed, some left pending at close.
fn openClose() !void {
    var dbg: std.heap.DebugAllocator(.{ .safety = true, .stack_trace_frames = 12 }) = .init; // leak tracking even in ReleaseFast
    const gpa = dbg.allocator();
    var p: core.Project = .{};
    _ = try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T") } });
    for (0..3) |round| {
        var win = try ui.Window.create(gpa, "design/tokens.json", .{ .float_panel = true, .width = 900, .height = 600, .title = "open-close" });
        for (0..10) |k| {
            // both queues: MCP-style inject (view) and the OS-side Cocoa queue (where M2 leaked)
            try win.inject(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
            try win.inject(.{ .text = .{ .text = "kick drum" } });
            ui.platform.simulateOsEvent(.{ .pointer_move = .{ .x = 300, .y = 100 } });
            ui.platform.simulateOsEvent(.{ .text = .{ .text = "snare" } });
            ui.platform.simulateOsEvent(.{ .file_drop = .{ .x = 400, .y = 120, .paths = &.{"/tmp/a.wav"} } });
            try win.inject(.{ .file_drop = .{ .x = 400, .y = 120, .paths = &.{"/tmp/b.wav"} } });
            if (k < 8) _ = win.frame(&p, .{}); // the last batches stay queued at close
        }
        win.deinit();
        std.debug.print("open-close round {d}: ok\n", .{round + 1});
    }
    p.deinit(gpa);
    const leaked = dbg.deinit() == .leak;
    std.debug.print("open-close: {s}\n", .{if (leaked) "LEAK" else "no leaks"});
    if (leaked) std.process.exit(1);
}

// ------------------------------------------------------------------ D55 layout bench

const FakeParams = struct {
    const names = [_][]const u8{ "Cutoff", "Resonance", "Drive", "Mix", "Attack", "Decay", "Sustain", "Release" };
    fn count(_: ?*anyopaque, _: core.Id) u32 {
        return 120;
    }
    fn get(_: ?*anyopaque, _: core.Id, i: u32) ?ui.types.PluginParam {
        return .{ .id = 100 + i, .name = names[i % names.len], .value = @as(f32, @floatFromInt(i % 10)) / 10, .display = "50 %" };
    }
};

const bench_panel: [:0]const u8 =
    \\.{
    \\    .plugin = "com.example.synth",
    \\    .sections = .{
    \\        .{ .title = "Filter", .widgets = .{ .{ .knob = .{ .param = 100 } }, .{ .knob = .{ .param = 101 } }, .{ .knob = .{ .param = 102 } }, .{ .xy = .{ .x = 100, .y = 101 } } } },
    \\        .{ .title = "Env", .widgets = .{ .{ .curve = .{ .attack = 104, .decay = 105, .sustain = 106, .release = 107 } } } },
    \\        .{ .title = "Out", .widgets = .{ .{ .slider = .{ .param = 108 } }, .{ .toggle = .{ .param = 109 } }, .{ .menu = .{ .param = 110 } }, .{ .group = .{ .title = "Level", .widgets = .{ .{ .meter = .{ .param = 111 } }, .{ .label = .{ .text = "dB" } } } } } } },
    \\    },
    \\}
;

/// Layout cost of the kit screens (headless View, same code as the window) and a 6.5k-element
/// synthetic tree, for comparison with R12 (Clay). `zig build bench-ui -- --layout`
fn layoutBench() !void {
    const gpa = std.heap.c_allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const tr = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Synth") } })).created;
    _ = try p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .eq } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .shaper } });
    const plug = (try p.apply(gpa, .{ .add_plugin = .{ .track = tr, .format = .clap, .uid = core.Name.from("com.example.filter"), .name = core.Name.from("Filter") } })).created;
    const synth_dev = (try p.apply(gpa, .{ .add_plugin = .{ .track = tr, .format = .clap, .uid = core.Name.from("com.example.synth"), .name = core.Name.from("Synth") } })).created;
    const devs = p.tracks.items[0].devices.items;
    for (0..4) |i| {
        var b = devs[0].eq[i * 2];
        b.on = true;
        _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = devs[0].id, .band = @intCast(i * 2), .value = b } });
    }
    var v = try ui.View.init(gpa, ui.tokens.defaults());
    defer v.deinit();
    v.resize(1440, 900, 2);
    v.response = .{ .call = fakeResponse };
    v.plugin_params = .{ .count = FakeParams.count, .get = FakeParams.get };
    v.palette_provider = .{ .query_scoped = FakePalette.query, .revision = FakePalette.revision };
    try v.panels.set("com.example.synth", bench_panel);
    v.sel_track = tr;
    _ = v.update(&p, .{}, .{});
    const Screen = struct { name: []const u8, dev: core.Id, palette: bool = false, dialog: bool = false };
    const screens = [_]Screen{
        .{ .name = "device panel: EQ", .dev = devs[0].id },
        .{ .name = "device panel: shaper", .dev = devs[1].id },
        .{ .name = "device panel: plugin grid (120 params)", .dev = plug },
        .{ .name = "device panel: ZON panel (D53)", .dev = synth_dev },
        .{ .name = "EQ + cmd-K open (chips)", .dev = devs[0].id, .palette = true },
        .{ .name = "EQ + Share dialog", .dev = devs[0].id, .dialog = true },
    };
    const runs = 300;
    var samples: [runs]f64 = undefined;
    var frame_s: [runs]f64 = undefined;
    std.debug.print("D55 layout kit, 1440x900 pt, {d} runs each (layout = kit finish(), frame = whole headless update)\n", .{runs});
    for (screens) |sc| {
        v.sel_device = sc.dev;
        v.pal.open = false;
        v.dialog = .none;
        if (sc.palette) {
            try v.inject(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
            try v.inject(.{ .text = .{ .text = "k" } });
            v.pal.chips_visible = true;
        }
        if (sc.dialog) v.dialog = .collab;
        _ = v.update(&p, .{}, .{});
        for (0..runs) |i| {
            const t0 = now();
            _ = v.update(&p, .{}, .{});
            frame_s[i] = @as(f64, @floatFromInt(now() - t0)) / 1e6;
            samples[i] = @as(f64, @floatFromInt(v.lk.layout_ns)) / 1e6;
        }
        std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
        std.mem.sort(f64, &frame_s, {}, std.sort.asc(f64));
        var mean: f64 = 0;
        for (samples) |x| mean += x / runs;
        std.debug.print("  {s:<40} layout mean {d:.4} / p99 {d:.4} ms   elements {d:>4}   frame p50 {d:.3} ms\n", .{ sc.name, mean, samples[runs * 99 / 100], v.lk.elems.items.len, frame_s[runs / 2] });
    }
    // M3: 3 tracks open, each with 8 lanes x 200 points, 4 modulators and 8 routes (+ rings)
    {
        var q: core.Project = .{};
        defer q.deinit(gpa);
        var ids: [3]core.Id = undefined;
        for (0..12) |ti| {
            const id = (try q.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T") } })).created;
            if (ti < 3) ids[ti] = id;
        }
        for (ids) |id| {
            const eq = (try q.apply(gpa, .{ .add_device = .{ .track = id, .kind = .eq } })).created;
            var mods: [4]core.Id = undefined;
            for (&mods, [_]core.project.ModulatorKind{ .lfo, .random, .envelope_follower, .macro }) |*m, kd| m.* = (try q.apply(gpa, .{ .add_modulator = .{ .track = id, .kind = kd } })).created;
            for (0..8) |l| {
                const addr: core.project.ParamAddr = if (l < 2) .{ .owner = id, .param = @intCast(l) } else .{ .owner = eq, .param = core.project.params.eq(@intCast(l - 2), core.project.params.eq_gain) };
                const lane = (try q.apply(gpa, .{ .add_auto_lane = .{ .track = id, .addr = addr } })).created;
                for (0..200) |k| _ = try q.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = @as(core.Tick, @intCast(k)) * tpq, .value = @as(f32, @floatFromInt(k % 7)) / 7, .bend = if (k % 3 == 0) 0.5 else 0 } });
                _ = try q.apply(gpa, .{ .add_route = .{ .modulator = mods[l % 4], .addr = addr } });
            }
        }
        var w = try ui.View.init(gpa, ui.tokens.defaults());
        defer w.deinit();
        w.resize(1440, 900, 2);
        for (ids) |id| try w.auto_open.put(gpa, id, {});
        w.sel_track = ids[0];
        var pv: [24]ui.types.ParamValue = undefined;
        for (&pv, 0..) |*x, k| x.* = .{ .addr = .{ .owner = ids[k / 8], .param = @intCast(k % 2) }, .base = 0.5, .value = 0.6 };
        _ = w.update(&q, .{ .param_values = &pv }, .{});
        for (0..runs) |i| {
            const t0 = now();
            _ = w.update(&q, .{ .param_values = &pv }, .{});
            frame_s[i] = @as(f64, @floatFromInt(now() - t0)) / 1e6;
        }
        std.mem.sort(f64, &frame_s, {}, std.sort.asc(f64));
        std.debug.print("  M3 arrangement: 3 tracks open, 24 lanes x 200 pts, 12 mods, 24 routes   frame p50 {d:.3} / p99 {d:.3} ms   instances {d}\n", .{ frame_s[runs / 2], frame_s[runs * 99 / 100], w.n_instances });
    }
    // synthetic: 250 rows x 20 cells (6,501 elements incl. rows + root), a quarter with text
    const K = ui.layout.Kit(u32);
    const Measure = struct {
        fn w(_: ?*const anyopaque, _: ui.draw.Face, s: []const u8) f32 {
            return 6.5 * @as(f32, @floatFromInt(s.len));
        }
        fn lh(_: ?*const anyopaque, _: ui.draw.Face) f32 {
            return 15;
        }
    };
    var k = K.init(gpa, .{ .width = Measure.w, .line_h = Measure.lh });
    defer k.deinit();
    var build_s: [runs]f64 = undefined;
    for (0..runs) |i| {
        const t0 = now();
        k.reset();
        _ = k.begin(.{ .w = 1440, .h = 900 }, .{ .w = 1440, .h = 900 });
        k.box(.{ .id = "grid", .dir = .column, .w = .grow, .h = .grow, .clip = true, .gap = 1 });
        for (0..250) |r| {
            k.box(.{ .id = "row", .idx = @intCast(r), .w = .grow, .h = .fit, .gap = 2 });
            for (0..20) |c| {
                const n: u32 = @intCast(r * 20 + c);
                if (c % 4 == 0) { // a cell box with a text child, as in R12's Clay tree
                    k.box(.{ .id = "cell", .idx = n, .w = .grow, .h = .fit, .bg = 0xff333333 });
                    k.text("cell text", .{ .face = .micro, .color = 0xffffffff });
                    k.end();
                } else k.leaf(.{ .id = "cell", .idx = n, .w = .grow, .h = .fixed, .hv = 14, .bg = 0xff333333 });
            }
            k.end();
        }
        k.end();
        const t1 = now();
        k.finish();
        build_s[i] = @as(f64, @floatFromInt(t1 - t0)) / 1e6;
        samples[i] = @as(f64, @floatFromInt(k.layout_ns)) / 1e6;
    }
    std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
    std.mem.sort(f64, &build_s, {}, std.sort.asc(f64));
    var mean: f64 = 0;
    for (samples) |x| mean += x / runs;
    std.debug.print("  synthetic 250x20 ({d} elements, 1/4 text)   layout mean {d:.3} / p99 {d:.3} ms   declare p50 {d:.3} ms   duplicates {d}\n", .{ k.elems.items.len, mean, samples[runs * 99 / 100], build_s[runs / 2], k.duplicates });
}
