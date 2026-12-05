//! R4 experiment: Zig-owned Cocoa window + WebGPU (wgpu-native or Dawn) drawing a scrolling
//! 200-track arrangement timeline with colours from design/tokens.json. Measures frame times.
//!
//!   zig build -Dbackend=wgpu run -- --bench 10 --hz 120
//!   zig build -Dbackend=dawn run -- --bench 10 --hz 60
//!
//! Flags: --hz N  --loop vsync|spin|cadisplaylink  --present fifo|immediate|mailbox  --bench SECONDS
//!        --tracks N  --beat-w PT  --transparent  --theme dark|light  --screenshot out.png  --dump-tree out.json
//!        --out results.json  --size WxH (points)  --gpu-bench N (offscreen GPU throughput, no present)
//! D49:   --mode clip|rainbow|3band|spectrogram  --mixed  --ramp spectrum|heat|ice  --spectro-ramp heat|…
//!        --audio DIR (WAVs instead of synthesised material)  --scroll X,Y (points; with --screenshot)
//! Keys:  V cycles the timeline view mode · click a clip, Shift+V cycles its override ·
//!        click a track header, Alt+V cycles the track override
const std = @import("std");
const cz = @import("c.zig");
const c = cz.c;
const objc = @import("objc.zig");
const gpu_mod = @import("gpu.zig");
const tk = @import("tokens.zig");
const text = @import("text.zig");
const ui_mod = @import("ui.zig");
const png = @import("png.zig");
const vsync_mod = @import("vsync.zig");
const audio = @import("audio.zig");

const Opts = struct {
    hz: f32 = 120,
    spin: bool = false,
    cadisplaylink: bool = false,
    present: gpu_mod.PresentMode = .fifo,
    bench: f64 = 0,
    tracks: u32 = 200,
    beat_w: f32 = 20,
    transparent: bool = false,
    theme: []const u8 = "dark",
    screenshot: ?[*:0]const u8 = null,
    dump_tree: ?[*:0]const u8 = null,
    out: ?[*:0]const u8 = null,
    gpu_bench: u32 = 0,
    w: f64 = 1440,
    h: f64 = 900,
    mode: ui_mod.ViewMode = .rainbow,
    mixed: bool = false,
    ramp: u32 = 0,
    spectro_ramp: u32 = 1,
    audio_dir: ?[*:0]const u8 = null,
    scroll: ?[2]f32 = null,
    selftest_keys: bool = false,
};

fn rampRow(sv: []const u8) u32 {
    if (std.mem.eql(u8, sv, "heat")) return @intFromEnum(tk.RampId.heat);
    if (std.mem.eql(u8, sv, "ice")) return @intFromEnum(tk.RampId.ice);
    return @intFromEnum(tk.RampId.spectrum);
}

const Sample = struct { interval: f32, ui: f32, acquire: f32, encode: f32, submit: f32, present: f32, cpu: f32, instances: u32 };
const MAX_SAMPLES = 20000;
const MAX_INSTANCES = 400_000;

const App = struct {
    alloc: std.mem.Allocator,
    opts: Opts,
    win: objc.Window,
    gpu: gpu_mod.Gpu,
    tokens: tk.Tokens,
    atlas: text.Atlas,
    ui: ui_mod.Ui,
    instances: []gpu_mod.Instance,
    samples: []Sample,
    n_samples: usize = 0,
    frame_no: u64 = 0,
    start_ns: u64 = 0,
    prev_ns: u64 = 0,
    recent: [30]f32 = .{0} ** 30,
    done: bool = false,
    shot_taken: bool = false,
    skipped: u32 = 0,
    occluded_frames: u32 = 0,
    visible_frames: u64 = 0,
    last_bad_status: u32 = 0,
    lib: *audio.Library = undefined,
    st_clip: ?u32 = null,
    st_track: ?usize = null,
    st_log: [6][96]u8 = undefined,
    st_n: usize = 0,
};
var app: App = undefined;

fn argEq(a: [*:0]const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(a), b);
}

fn parseArgs() Opts {
    var o = Opts{};
    const argc: usize = @intCast(c._NSGetArgc().*);
    const argv: [*][*:0]const u8 = @ptrCast(c._NSGetArgv().*);
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        const a = argv[i];
        const nxt = if (i + 1 < argc) argv[i + 1] else "";
        if (argEq(a, "--hz")) {
            o.hz = std.fmt.parseFloat(f32, std.mem.span(nxt)) catch 120;
            i += 1;
        } else if (argEq(a, "--loop")) {
            o.spin = argEq(nxt, "spin");
            o.cadisplaylink = argEq(nxt, "cadisplaylink");
            i += 1;
        } else if (argEq(a, "--present")) {
            o.present = if (argEq(nxt, "immediate")) .immediate else if (argEq(nxt, "mailbox")) .mailbox else .fifo;
            i += 1;
        } else if (argEq(a, "--bench")) {
            o.bench = std.fmt.parseFloat(f64, std.mem.span(nxt)) catch 10;
            i += 1;
        } else if (argEq(a, "--tracks")) {
            o.tracks = std.fmt.parseInt(u32, std.mem.span(nxt), 10) catch 200;
            i += 1;
        } else if (argEq(a, "--beat-w")) {
            o.beat_w = std.fmt.parseFloat(f32, std.mem.span(nxt)) catch 20;
            i += 1;
        } else if (argEq(a, "--gpu-bench")) {
            o.gpu_bench = std.fmt.parseInt(u32, std.mem.span(nxt), 10) catch 500;
            i += 1;
        } else if (argEq(a, "--root")) {
            _ = c.chdir(nxt);
            i += 1;
        } else if (argEq(a, "--transparent")) {
            o.transparent = true;
        } else if (argEq(a, "--theme")) {
            o.theme = std.mem.span(nxt);
            i += 1;
        } else if (argEq(a, "--screenshot")) {
            o.screenshot = nxt;
            i += 1;
        } else if (argEq(a, "--dump-tree")) {
            o.dump_tree = nxt;
            i += 1;
        } else if (argEq(a, "--out")) {
            o.out = nxt;
            i += 1;
        } else if (argEq(a, "--mode")) {
            o.mode = ui_mod.ViewMode.parse(std.mem.span(nxt)) orelse .rainbow;
            i += 1;
        } else if (argEq(a, "--selftest-keys")) {
            o.selftest_keys = true;
        } else if (argEq(a, "--mixed")) {
            o.mixed = true;
        } else if (argEq(a, "--ramp")) {
            o.ramp = rampRow(std.mem.span(nxt));
            i += 1;
        } else if (argEq(a, "--spectro-ramp")) {
            o.spectro_ramp = rampRow(std.mem.span(nxt));
            i += 1;
        } else if (argEq(a, "--audio")) {
            o.audio_dir = nxt;
            i += 1;
        } else if (argEq(a, "--scroll")) {
            const sv = std.mem.span(nxt);
            if (std.mem.indexOfScalar(u8, sv, ',')) |x| {
                o.scroll = .{ std.fmt.parseFloat(f32, sv[0..x]) catch 0, std.fmt.parseFloat(f32, sv[x + 1 ..]) catch 0 };
            }
            i += 1;
        } else if (argEq(a, "--size")) {
            const s = std.mem.span(nxt);
            if (std.mem.indexOfScalar(u8, s, 'x')) |x| {
                o.w = std.fmt.parseFloat(f64, s[0..x]) catch 1440;
                o.h = std.fmt.parseFloat(f64, s[x + 1 ..]) catch 900;
            }
            i += 1;
        }
    }
    return o;
}

fn ms(ns: u64) f32 {
    return @as(f32, @floatFromInt(ns)) / 1e6;
}

/// Drives clicks and V / Shift+V / Alt+V through the same input queue Cocoa fills, then records
/// the resulting modes; finish() checks them. Frames are spaced so each step is processed.
fn selftestInject(a: *App) void {
    const f = a.frame_no;
    const ui = &a.ui;
    if (f == 20) { // click the centre of the first fully visible clip
        for (ui.nodes[0..ui.node_count]) |*n| {
            if (n.role != .clip) continue;
            const r = ui.screenRect(n);
            if (r.x > ui.lay.header_w + 4 and r.x + r.w < ui.view_w - 4 and r.y > ui.lay.top_h + ui.lay.ruler_h + 4 and r.y + r.h < ui.view_h - 4) {
                objc.input.click = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
                a.st_clip = n.id;
                break;
            }
        }
    } else if (f == 22 or f == 23) { // Shift+V twice: none → clip → rainbow
        objc.input.keys[objc.input.n_keys] = .{ .code = objc.KEY_V, .flags = objc.MOD_SHIFT };
        objc.input.n_keys += 1;
    } else if (f == 25) { // click the header of the clip's track
        const ti = ui.nodes[ui.nodes[a.st_clip.?].parent].key;
        const hr = ui.screenRect(&ui.nodes[ui.tracks[ti].header]);
        objc.input.click = .{ .x = 20, .y = hr.y + hr.h / 2 };
        a.st_track = ti;
    } else if (f == 27) { // Alt+V ×3 → track override 3-band
        for (0..3) |_| {
            objc.input.keys[objc.input.n_keys] = .{ .code = objc.KEY_V, .flags = objc.MOD_ALT };
            objc.input.n_keys += 1;
        }
    } else if (f == 29) { // V → global rainbow → 3-band
        objc.input.keys[objc.input.n_keys] = .{ .code = objc.KEY_V, .flags = 0 };
        objc.input.n_keys += 1;
    } else if (f == 31) {
        const c_ = &ui.nodes[a.st_clip.?];
        const checks = [_]struct { name: []const u8, ok: bool }{
            .{ .name = "clip selected by click", .ok = c_.selected },
            .{ .name = "Shift+V x2 -> clip override rainbow", .ok = c_.view_override == 1 + @intFromEnum(ui_mod.ViewMode.rainbow) },
            .{ .name = "track selected by header click", .ok = ui.selected_track != null and ui.selected_track.? == a.st_track.? },
            .{ .name = "Alt+V x3 -> track override 3band", .ok = ui.tracks[a.st_track.?].view_override == 1 + @intFromEnum(ui_mod.ViewMode.band3) },
            .{ .name = "V -> global 3band (from rainbow)", .ok = ui.global_mode == .band3 },
            .{ .name = "clip override beats track override", .ok = ui.clipMode(c_) == .rainbow },
        };
        var all = true;
        for (checks) |ck| {
            std.debug.print("selftest-keys: {s}: {s}\n", .{ if (ck.ok) "PASS" else "FAIL", ck.name });
            all = all and ck.ok;
        }
        std.debug.print("selftest-keys: {s}\n", .{if (all) "ALL PASS" else "FAILED"});
    }
}

fn tick(_: f64, _: f64) void {
    frame();
}

fn frame() void {
    const a = &app;
    if (a.done) return;
    const t_start = cz.nowNs();
    const interval = if (a.prev_ns == 0) 0 else ms(t_start - a.prev_ns);
    a.prev_ns = t_start;
    if (a.start_ns == 0 and a.visible_frames > 0) a.start_ns = t_start;
    if (a.start_ns == 0 and a.frame_no > 600) a.start_ns = t_start; // never visible: run anyway, flagged in results
    const elapsed = if (a.start_ns == 0) 0 else @as(f64, @floatFromInt(t_start - a.start_ns)) / 1e9;

    // size / scale
    const ps = a.win.pixelSize();
    if (ps.w != a.gpu.width or ps.h != a.gpu.height) {
        if (ps.w > 0 and ps.h > 0) a.gpu.configure(ps.w, ps.h);
    }
    a.ui.scale = @floatCast(ps.scale);
    a.ui.view_w = @as(f32, @floatFromInt(ps.w)) / a.ui.scale;
    a.ui.view_h = @as(f32, @floatFromInt(ps.h)) / a.ui.scale;

    // input / auto-scroll
    if (a.opts.bench > 0) {
        const m = a.ui.maxScroll();
        const period = 6.0; // full top→bottom→top sweep of all tracks
        const ph = @mod(elapsed, period) / period;
        const tri: f32 = @floatCast(if (ph < 0.5) ph * 2 else 2 - ph * 2);
        const sx: f32 = @floatCast(@mod(elapsed * 600.0, @as(f64, m[0]) + 1));
        a.ui.setScroll(sx, tri * m[1]);
    } else if (a.opts.scroll != null and a.frame_no == 0) {
        a.ui.setScroll(a.opts.scroll.?[0], a.opts.scroll.?[1]);
    } else {
        a.ui.setScroll(a.ui.scroll_x + @as(f32, @floatCast(objc.input.scroll_dx)), a.ui.scroll_y + @as(f32, @floatCast(objc.input.scroll_dy)));
    }
    objc.input.scroll_dx = 0;
    objc.input.scroll_dy = 0;
    if (a.opts.selftest_keys) selftestInject(a);
    if (objc.input.click) |p| {
        objc.input.click = null;
        if (a.ui.hitTest(@floatCast(p.x), @floatCast(p.y))) |nid| {
            const n = &a.ui.nodes[nid];
            if (n.role == .clip) {
                const was = n.selected;
                for (a.ui.nodes[0..a.ui.node_count]) |*o| o.selected = false;
                n.selected = !was;
            }
            if (n.role == .track_header or n.role == .button) a.ui.selected_track = a.ui.trackOfNode(n);
            std.debug.print("click ({d:.0},{d:.0}) -> node {d} {s} \"{s}\" (parent {d})\n", .{ p.x, p.y, nid, @tagName(n.role), a.ui.nodeName(n), n.parent });
        }
    }
    // D49 keys: V global, Shift+V selected clips, Alt+V selected track
    for (objc.input.keys[0..objc.input.n_keys]) |k| {
        if (k.code == 53 or (k.code == 12 and (k.flags & objc.MOD_CMD) != 0)) objc.input.quit = true; // Esc, Cmd+Q
        if (k.code != objc.KEY_V or (k.flags & objc.MOD_CMD) != 0) continue;
        if ((k.flags & objc.MOD_SHIFT) != 0) {
            for (a.ui.nodes[0..a.ui.node_count]) |*nd| {
                if (nd.role == .clip and nd.selected) nd.view_override = ui_mod.cycleOverride(nd.view_override);
            }
        } else if ((k.flags & objc.MOD_ALT) != 0) {
            if (a.ui.selected_track) |ti| a.ui.tracks[ti].view_override = ui_mod.cycleOverride(a.ui.tracks[ti].view_override);
        } else a.ui.global_mode = a.ui.global_mode.next();
    }
    objc.input.n_keys = 0;
    a.ui.playhead_beat = @floatCast(elapsed * 2.0); // 120 BPM

    // stats line in the control bar
    a.recent[a.frame_no % 30] = interval;
    var sum: f32 = 0;
    for (a.recent) |r| sum += r;
    const avg = sum / 30;
    const s = std.fmt.bufPrint(&a.ui.stats_line, "View: {s} (V)  |  {s} / {s}  |  {d} tracks, {d} clips  |  {d:.1} fps  {d:.2} ms", .{
        a.ui.global_mode.label(), @tagName(cz.backend), gpu_mod.Gpu.presentModeName(a.gpu.present_mode), a.ui.tracks.len, a.ui.clipCount(), if (avg > 0) 1000 / avg else 0, avg,
    }) catch "";
    a.ui.stats_len = s.len;

    const n = a.ui.emit(a.instances, &a.tokens, &a.atlas, a.opts.transparent);
    const t_ui = cz.nowNs();

    const bg = a.tokens.bg_app;
    const alpha: f64 = if (a.opts.transparent) 0 else 1;
    const clear = [4]f64{ @as(f64, @floatFromInt(bg & 0xff)) / 255 * alpha, @as(f64, @floatFromInt((bg >> 8) & 0xff)) / 255 * alpha, @as(f64, @floatFromInt((bg >> 16) & 0xff)) / 255 * alpha, alpha };

    var shot: []u8 = &.{};
    const want_shot = a.opts.screenshot != null and !a.shot_taken and a.visible_frames == 90;
    const ft = a.gpu.frame(a.instances[0..n], clear, if (want_shot) &shot else null, a.alloc);
    a.gpu.pump();
    const visible = a.win.occlusionVisible();
    if (visible) a.visible_frames += 1;
    if (!visible and a.visible_frames > 0) a.occluded_frames += 1; // occluded after first shown
    if (!ft.ok) {
        a.skipped += 1;
        a.last_bad_status = ft.status;
    }
    if (want_shot) {
        a.shot_taken = true;
        if (shot.len > 0) {
            const t_enc = cz.nowNs();
            const bytes = png.encodeRgba(a.alloc, a.gpu.width, a.gpu.height, shot) catch &.{};
            cz.writeFile(a.opts.screenshot.?, bytes) catch {};
            std.debug.print("screenshot {d}x{d} -> {s} ({d:.1} ms encode)\n", .{ a.gpu.width, a.gpu.height, a.opts.screenshot.?, ms(cz.nowNs() - t_enc) });
        } else std.debug.print("screenshot unsupported (surface has no CopySrc)\n", .{});
        if (a.opts.bench == 0 and a.opts.scroll != null) finish(); // one-shot screenshot run
    }

    // ignore warm-up and the screenshot frame
    if (a.visible_frames > 30 and !want_shot and a.visible_frames != 91 and ft.ok and a.n_samples < MAX_SAMPLES) {
        const ui_ms = ms(t_ui - t_start);
        a.samples[a.n_samples] = .{
            .interval = interval,
            .ui = ui_ms,
            .acquire = ms(ft.acquire_ns),
            .encode = ms(ft.encode_ns),
            .submit = ms(ft.submit_ns),
            .present = ms(ft.present_ns),
            .cpu = ui_ms + ms(ft.encode_ns + ft.submit_ns + ft.present_ns),
            .instances = @intCast(n),
        };
        a.n_samples += 1;
    }
    a.frame_no += 1;

    if ((a.opts.bench > 0 and elapsed >= a.opts.bench + 1.0) or objc.input.quit) finish();
}

const Stat = struct { mean: f32, p50: f32, p95: f32, p99: f32, max: f32 };
fn stat(alloc: std.mem.Allocator, samples: []const Sample, comptime field: []const u8) Stat {
    const v = alloc.alloc(f32, samples.len) catch unreachable;
    defer alloc.free(v);
    var sum: f64 = 0;
    for (samples, 0..) |sm, i| {
        v[i] = @field(sm, field);
        sum += v[i];
    }
    std.mem.sort(f32, v, {}, std.sort.asc(f32));
    const q = struct {
        fn at(xs: []const f32, p: f32) f32 {
            const idx: usize = @intFromFloat(@floor(p * @as(f32, @floatFromInt(xs.len - 1))));
            return xs[idx];
        }
    };
    return .{ .mean = @floatCast(sum / @as(f64, @floatFromInt(v.len))), .p50 = q.at(v, 0.5), .p95 = q.at(v, 0.95), .p99 = q.at(v, 0.99), .max = v[v.len - 1] };
}

fn finish() void {
    const a = &app;
    a.done = true;
    a.win.stopDisplayLink();
    const samples = a.samples[0..a.n_samples];
    if (a.opts.dump_tree) |p| {
        const t0 = cz.nowNs();
        const js = a.ui.dumpJson(a.alloc) catch &.{};
        std.debug.print("ui tree: {d} nodes, {d} KiB JSON in {d:.2} ms -> {s}\n", .{ a.ui.node_count, js.len / 1024, ms(cz.nowNs() - t0), p });
        cz.writeFile(p, js) catch {};
        const t1 = cz.nowNs();
        const vjs = a.ui.dumpJsonFiltered(a.alloc, true) catch &.{};
        std.debug.print("ui tree (visible only): {d} KiB JSON in {d:.3} ms -> results/ui-tree.visible.json\n", .{ vjs.len / 1024, ms(cz.nowNs() - t1) });
        cz.writeFile("results/ui-tree.visible.json", vjs) catch {};
        // self-check: hit-testing the centre of every visible clip returns that clip (tree == pixels)
        var checked: u32 = 0;
        var ok: u32 = 0;
        var idb: [96]u8 = undefined;
        for (a.ui.nodes[0..a.ui.node_count]) |*n| {
            if (n.role != .clip) continue;
            const r = a.ui.screenRect(n);
            const cx = r.x + r.w / 2;
            const cy = r.y + r.h / 2;
            if (cx < a.ui.lay.header_w or cx >= a.ui.view_w or cy < a.ui.lay.top_h + a.ui.lay.ruler_h or cy >= a.ui.view_h) continue;
            checked += 1;
            if (a.ui.hitTest(cx, cy)) |hit| {
                if (hit == n.id) ok += 1 else std.debug.print("hit mismatch {s}\n", .{a.ui.dottedId(n, &idb)});
            }
        }
        std.debug.print("hit-test self-check: {d}/{d} visible clip centres resolve to their own node\n", .{ ok, checked });
    }
    if (samples.len < 10) {
        std.debug.print("not enough samples\n", .{});
        std.process.exit(0);
    }
    const target_hz: f32 = if (a.opts.spin) @floatFromInt(a.win.maxFps()) else a.opts.hz;
    const budget = 1000.0 / target_hz;
    var missed: usize = 0;
    var inst_max: u32 = 0;
    var inst_sum: u64 = 0;
    for (samples) |sm| {
        if (sm.interval > budget * 1.5) missed += 1;
        inst_max = @max(inst_max, sm.instances);
        inst_sum += sm.instances;
    }
    const iv = stat(a.alloc, samples, "interval");
    const cpu = stat(a.alloc, samples, "cpu");
    const uis = stat(a.alloc, samples, "ui");
    const acq = stat(a.alloc, samples, "acquire");
    const enc = stat(a.alloc, samples, "encode");
    const sub = stat(a.alloc, samples, "submit");
    const pre = stat(a.alloc, samples, "present");
    const fps = 1000.0 / iv.mean;
    var buf: [4096]u8 = undefined;
    const S = struct {
        fn f(st: Stat, b: []u8) []const u8 {
            return std.fmt.bufPrint(b, "{{\"mean\":{d:.3},\"p50\":{d:.3},\"p95\":{d:.3},\"p99\":{d:.3},\"max\":{d:.3}}}", .{ st.mean, st.p50, st.p95, st.p99, st.max }) catch "";
        }
    };
    var b1: [160]u8 = undefined;
    var b2: [160]u8 = undefined;
    var b3: [160]u8 = undefined;
    var b4: [160]u8 = undefined;
    var b5: [160]u8 = undefined;
    var b6: [160]u8 = undefined;
    var b7: [160]u8 = undefined;
    var b8: [400]u8 = undefined;
    const d49 = std.fmt.bufPrint(&b8, "\"view_mode\":\"{s}\",\"mixed\":{},\"assets\":{d},\"audio_seconds\":{d:.1},\"analysis_ms\":{d:.1},\"synth_ms\":{d:.1},\"spectral_gpu_bytes\":{d},", .{
        a.ui.global_mode.id(), a.opts.mixed, a.lib.assets.len, a.lib.audio_seconds, a.lib.analysis_ms, a.lib.synth_ms, a.gpu.spectral_bytes,
    }) catch "";
    const js = std.fmt.bufPrint(&buf,
        \\{{"backend":"{s}","adapter":"{s}","loop":"{s}","present_mode":"{s}","target_hz":{d:.0},"display_max_fps":{d},
        \\"transparent":{},"surface":[{d},{d}],"tracks":{d},"clips":{d},"beat_w":{d:.0},"frames":{d},"skipped_acquires":{d},"occluded_frames":{d},"last_bad_status":{d},"fps":{d:.2},"missed_frames":{d},
        \\"instances_mean":{d},"instances_max":{d},"budget_ms":{d:.3},
        \\{s}
        \\"interval_ms":{s},"cpu_ms":{s},"ui_build_ms":{s},"acquire_ms":{s},"encode_ms":{s},"submit_ms":{s},"present_ms":{s}}}
        \\
    , .{
        @tagName(cz.backend),                      a.gpu.adapterName(),             if (a.opts.spin) "spin" else if (a.opts.cadisplaylink) "cadisplaylink" else "cvdisplaylink", gpu_mod.Gpu.presentModeName(a.gpu.present_mode), target_hz, a.win.maxFps(),
        a.opts.transparent,                        a.gpu.width,                     a.gpu.height,                                 a.ui.tracks.len,                                   a.ui.clipCount(), a.opts.beat_w,
        samples.len, a.skipped, a.occluded_frames, a.last_bad_status, fps,                             missed,                                       inst_sum / samples.len,                            inst_max,
        budget, d49, S.f(iv, &b1),                    S.f(cpu, &b2),                                S.f(uis, &b3),                                     S.f(acq, &b4),
        S.f(enc, &b5),                             S.f(sub, &b6),                   S.f(pre, &b7),
    }) catch "{}";
    std.debug.print("{s}", .{js});
    if (a.opts.out) |p| cz.writeFile(p, js) catch {};
    std.process.exit(0);
}

pub fn main() !void {
    const alloc = std.heap.c_allocator;
    const opts = parseArgs();
    const tokens = try tk.load(alloc, "../../design/tokens.json", opts.theme);

    var win = objc.Window.create(opts.w, opts.h, "3DAW — R4 WebGPU timeline", opts.transparent);
    const ps = win.pixelSize();
    const scale: f32 = @floatCast(ps.scale);
    const atlas = try text.Atlas.init(alloc, "deps/fonts/Inter-Regular.ttf", "deps/fonts/Inter-Medium.ttf", .{ tokens.font_sm, tokens.font_xs, tokens.font_micro }, scale);

    const lib = try alloc.create(audio.Library);
    lib.* = try audio.buildLibrary(alloc, opts.audio_dir);
    std.debug.print("audio: {d} assets ({s}), {d:.1} s of audio, synth/load {d:.1} ms, analysis {d:.1} ms on {d} threads ({d:.2} ms per audio second), {d} slices, spectral data {d:.2} MiB\n", .{
        lib.assets.len, if (lib.from_wav) "WAV" else "synthesised", lib.audio_seconds, lib.synth_ms, lib.analysis_ms, lib.threads, lib.analysis_ms / lib.audio_seconds, lib.total_slices, @as(f64, @floatFromInt(lib.gpuBytes())) / 1048576.0,
    });
    const t_init = cz.nowNs();
    var g = try gpu_mod.Gpu.init(win.layer, ps.w, ps.h, opts.present, opts.transparent, atlas.pixels, text.ATLAS_W, text.ATLAS_H, MAX_INSTANCES, lib.summary, lib.spectrum, @as([*]const u32, @ptrCast(&tokens.ramps))[0 .. tk.RAMP_ROWS * 256], tk.RAMP_ROWS);
    g.ramp_rows = .{ @floatFromInt(opts.ramp), @floatFromInt(opts.spectro_ramp) };
    const init_ms = ms(cz.nowNs() - t_init);
    const t_tree = cz.nowNs();
    var ui = try ui_mod.Ui.build(alloc, opts.tracks, opts.beat_w, &tokens, lib);
    ui.global_mode = opts.mode;
    if (opts.mixed) ui.applyMixed();
    const tree_ms = ms(cz.nowNs() - t_tree);

    app = .{
        .alloc = alloc,
        .opts = opts,
        .win = win,
        .gpu = g,
        .tokens = tokens,
        .atlas = atlas,
        .ui = ui,
        .instances = try alloc.alloc(gpu_mod.Instance, MAX_INSTANCES),
        .samples = try alloc.alloc(Sample, MAX_SAMPLES),
        .lib = lib,
    };
    var modes: [64]u8 = undefined;
    var ml: usize = 0;
    for (g.present_modes_supported[0..g.present_modes_count]) |m| {
        const nm = gpu_mod.Gpu.presentModeName(m);
        @memcpy(modes[ml..][0..nm.len], nm);
        ml += nm.len;
        modes[ml] = ' ';
        ml += 1;
    }
    std.debug.print("alpha modes supported:", .{});
    for (g.alpha_modes_supported[0..g.alpha_modes_count]) |m| std.debug.print(" {d}", .{m});
    std.debug.print(" (1=opaque 2=premultiplied 3=unpremultiplied 4=inherit)\n", .{});
    std.debug.print("backend={s} adapter=\"{s}\" ({s}) surface={d}x{d} format={d} present={s} [supported: {s}] alpha={d} copySrc={} display_max_fps={d}\n", .{
        @tagName(cz.backend), g.adapterName(), g.backend_desc, ps.w, ps.h, g.format, gpu_mod.Gpu.presentModeName(g.present_mode), modes[0..ml], g.alpha_mode, g.can_copy_src, win.maxFps(),
    });
    std.debug.print("gpu init {d:.1} ms, ui tree {d} nodes ({d} clips) built in {d:.2} ms\n", .{ init_ms, ui.node_count, ui.clipCount(), tree_ms });

    if (opts.gpu_bench > 0) {
        // mid-song, mid-list frame; one instance set rendered N times offscreen
        app.ui.scale = scale;
        app.ui.view_w = @as(f32, @floatFromInt(ps.w)) / scale;
        app.ui.view_h = @as(f32, @floatFromInt(ps.h)) / scale;
        const m = app.ui.maxScroll();
        app.ui.setScroll(m[0] * 0.4, m[1] * 0.5);
        const n = app.ui.emit(app.instances, &app.tokens, &app.atlas, false);
        const r = app.gpu.offscreenBench(app.instances[0..n], opts.gpu_bench);
        var jb: [768]u8 = undefined;
        const js = std.fmt.bufPrint(&jb, "{{\"backend\":\"{s}\",\"mode\":\"offscreen\",\"view_mode\":\"{s}\",\"mixed\":{},\"surface\":[{d},{d}],\"beat_w\":{d:.0},\"instances\":{d},\"frames\":{d},\"gpu_ms_per_frame\":{d:.4},\"cpu_encode_submit_ms\":{d:.4},\"max_fps\":{d:.0}}}\n", .{
            @tagName(cz.backend), app.ui.global_mode.id(), opts.mixed, app.gpu.width, app.gpu.height, opts.beat_w, n, opts.gpu_bench, r.gpu_ms, r.cpu_encode_ms, 1000.0 / r.gpu_ms,
        }) catch "{}";
        std.debug.print("{s}", .{js});
        if (opts.out) |p| cz.writeFile(p, js) catch {};
        std.process.exit(0);
    }
    if (opts.cadisplaylink) {
        objc.tick_fn = tick;
        app.win.startDisplayLink(opts.hz);
        app.win.run();
    } else if (opts.spin) {
        while (!app.done) {
            app.win.pumpEvents();
            frame();
        }
    } else {
        var vs = vsync_mod.Vsync.start(@floatFromInt(win.maxFps()), opts.hz);
        std.debug.print("vsync: CVDisplayLink period {d:.3} ms, divider {d}\n", .{ vs.refreshPeriod() * 1000, vs.divider });
        while (!app.done) {
            vs.wait();
            app.win.pumpEvents();
            frame();
        }
    }
}
