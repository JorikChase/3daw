//! 3DAW in the browser (docs/web/README.md). One wasm module, shared memory (wasm threads):
//!  - the page's instance is the UI/control thread: input events → `ui.View` (the same view as
//!    the desktop app) → requests → `core.History` / engine transport, graph publish, and the
//!    draw list the page renders with WebGPU (same `ui.wgsl`);
//!  - the AudioWorklet's instance is the audio thread: `web_audio_process` → `Engine.processCycle`
//!    (the function CoreAudio's IOProc calls on the desktop), on the same memory.
//! Files live in a `MemFs` (`std.Io`): `src/io` saves, loads and imports through it unchanged.
//! Desktop-only parts (plugins and the sandbox, MCP, MIDI hardware, CoreAudio, collaboration)
//! answer with a clear message.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const engine = @import("engine");
const io_mod = @import("io");
const ui = @import("ui");
const MemFs = @import("memfs.zig").MemFs;
const zip = @import("zip.zig");
const eq_ctl = @import("eq_ctl");
const autorec = @import("autorec");

const gpa = @import("alloc.zig").allocator;
const T = ui.types;

// ------------------------------------------------------------------ platform imports (3daw.js)

extern "env" fn web_panic(ptr: [*]const u8, len: usize) void;
extern "env" fn web_log(level: u32, ptr: [*]const u8, len: usize) void;
extern "env" fn web_now_ms() f64;

pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, _: ?usize) noreturn {
        web_panic(msg.ptr, msg.len);
        @trap();
    }
}.f);

pub const std_options: std.Options = .{ .logFn = logFn, .log_level = .debug };
fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, (if (scope == .default) "" else @tagName(scope) ++ ": ") ++ fmt, args) catch buf[0..];
    web_log(@intFromEnum(level), s.ptr, s.len);
}

// libc pieces stb_truetype needs (src/web/stb_web.c)
export fn web_floor(x: f64) f64 {
    return @floor(x);
}
export fn web_ceil(x: f64) f64 {
    return @ceil(x);
}
export fn web_sqrt(x: f64) f64 {
    return @sqrt(x);
}
export fn web_pow(x: f64, y: f64) f64 {
    return std.math.pow(f64, x, y);
}
export fn web_fmod(x: f64, y: f64) f64 {
    return @rem(x, y);
}
export fn web_cos(x: f64) f64 {
    return @cos(x);
}
export fn web_acos(x: f64) f64 {
    return std.math.acos(x);
}
export fn web_fabs(x: f64) f64 {
    return @abs(x);
}
export fn web_strlen(s: [*:0]const u8) usize {
    return std.mem.len(s);
}
export fn web_malloc(n: usize) ?*anyopaque {
    const m = gpa.alignedAlloc(u8, .@"16", n + 16) catch return null;
    std.mem.writeInt(u32, m[0..4], @intCast(n + 16), .little);
    return m.ptr + 16;
}
export fn web_free(p: ?*anyopaque) void {
    const q: [*]align(16) u8 = @alignCast(@as([*]u8, @ptrCast(p orelse return)) - 16);
    const n = std.mem.readInt(u32, q[0..4], .little);
    gpa.free(q[0..n]);
}

/// JS ↔ wasm buffers.
export fn web_alloc(n: usize) ?[*]u8 {
    const m = gpa.alignedAlloc(u8, .@"16", @max(n, 1)) catch return null;
    return m.ptr;
}
export fn web_dealloc(p: [*]align(16) u8, n: usize) void {
    gpa.free(p[0..@max(n, 1)]);
}

// ------------------------------------------------------------------ state

const Download = struct { name: [128]u8 = undefined, name_len: usize = 0, data: []u8 = &.{}, mime: [32]u8 = undefined, mime_len: usize = 0 };
const Upload = extern struct { summ_at: u32, summ_ptr: u32, summ_len: u32, spec_at: u32, spec_ptr: u32, spec_len: u32 };

const Retired = struct { store: *io_mod.MediaStore, seq: u64 };

const App = struct {
    fs: MemFs,
    project: core.Project = .{},
    history: core.History = .{},
    media: *io_mod.MediaStore,
    eng: *engine.Engine,
    sample_rate: f64,
    view: ui.View,
    atlas: ui.text.Atlas,
    themes: ui.theme.Store,
    folder: [256]u8 = undefined,
    folder_len: usize = 0,
    published_rev: ?u64 = null,
    loop: engine.render.Loop = .{},
    retiring: std.ArrayList(Retired) = .empty,
    // summaries → GPU (the page owns the GPU buffers; it copies these each frame)
    sums: std.AutoHashMapUnmanaged(core.MediaId, io_mod.summary.Summary) = .empty,
    media_gpu: std.AutoHashMapUnmanaged(core.MediaId, ui.view.MediaGpu) = .empty,
    next_slice: usize = 0,
    uploads: std.ArrayList(Upload) = .empty,
    meters: std.ArrayList(T.Meter) = .empty,
    mod_vals: std.ArrayList(T.ModValue) = .empty,
    // D79 analysis devices: the same taps fill on the audio worklet thread; analysed here per frame
    analysis_views: std.ArrayList(T.AnalysisView) = .empty,
    analysis_state: std.ArrayList(struct { dev: core.Id, st: *dsp.analysis.State }) = .empty,
    analysis_ns: i96 = 0,
    msg: [256]u8 = undefined,
    msg_len: usize = 0,
    msg_sev: T.Severity = .info,
    download: Download = .{},
    clipboard: std.ArrayList(u8) = .empty,
    clear: [4]f32 = .{ 0, 0, 0, 1 },
    theme_gen: u32 = 0,
    open_seq: u32 = 0,
    reqs_buf: std.ArrayList(T.Request) = .empty,
    // ---- parity with the desktop app (src/app/app.zig): same helpers, same behaviour
    eqc: eq_ctl.EqCtl = undefined,
    rec: autorec.Recorder = .{},
    live_params: std.ArrayList(T.ParamValue) = .empty,
    fx_gr: std.ArrayList(T.FxGr) = .empty,
    reverb_views: std.ArrayList(T.ReverbView) = .empty,
    reverb_state: std.ArrayList(struct { dev: core.Id, st: dsp.reverb.ViewState }) = .empty,
    midi_ring: engine.midi.Ring = .{},
    midi_parsers: [16]engine.coremidi.Parser = @splat(.{}),
    midi_ids: [16]u16 = @splat(0),
    midi_takes: u64 = 0,
    take_errors: u32 = 0,
    /// Monitoring: the worklet mixes live input into the output while this is set (an armed
    /// audio track and the page's Monitor switch), read on the audio thread.
    page_monitor: bool = false,

    fn folderPath(a: *const App) []const u8 {
        return a.folder[0..a.folder_len];
    }
    fn setFolder(a: *App, p: []const u8) void {
        a.folder_len = @min(p.len, a.folder.len);
        @memcpy(a.folder[0..a.folder_len], p[0..a.folder_len]);
    }

    fn say(a: *App, sev: T.Severity, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&a.msg, fmt, args) catch a.msg[0..];
        a.msg_len = s.len;
        a.msg_sev = sev;
        std.log.info("{s}", .{s});
    }
};

var app: *App = undefined;
var ready = false;

fn nowNs() i96 {
    return @intFromFloat(web_now_ms() * 1e6);
}

/// `clock_gettime_nsec_np` (src/ui uses it for hot reload and timing): JS implements it with
/// performance.now in both instances.
fn eqResponse(_: ?*anyopaque, bands: *const [core.project.eq_bands]core.EqBand, sample_rate: f64, freqs: []const f64, out_db: []f64) void {
    dsp.eq.curveDb(bands, 1, sample_rate, freqs, out_db);
}
fn shapeEval(_: ?*anyopaque, shape: *const core.project.Shape, u: f32) f32 {
    return @floatCast(dsp.shaper.evalCurve(shape, u));
}
fn shaperScope(_: ?*anyopaque, id: core.Id, out: *[2][T.shaper_scope_bins]f32) bool {
    return app.eng.shaperScope(id, out);
}
fn lookup(_: *anyopaque, id: core.MediaId) ?*const ui.view.MediaGpu {
    return app.media_gpu.getPtr(id);
}

/// Boot: fonts (Inter Regular, Medium) from the page, themes through the JS file map
/// (design/tokens.json + design/themes/*.json, read with the same theme.Store as the desktop).
export fn web_init(w: f32, h: f32, scale: f32, sample_rate: f64, reg: [*]const u8, reg_len: usize, med: [*]const u8, med_len: usize) u32 {
    init(w, h, scale, sample_rate, reg[0..reg_len], med[0..med_len]) catch |e| {
        std.log.err("init failed: {t}", .{e});
        return 0;
    };
    ready = true;
    return 1;
}

fn init(w: f32, h: f32, scale: f32, sample_rate: f64, reg: []const u8, med: []const u8) !void {
    app = try gpa.create(App);
    app.* = .{
        .fs = MemFs.init(gpa),
        .media = undefined,
        .eng = undefined,
        .sample_rate = sample_rate,
        .view = undefined,
        .atlas = undefined,
        .themes = ui.theme.Store.init(gpa, "design/tokens.json", "design/themes"),
    };
    app.fs.now_ns = nowNs;
    const fio = app.fs.io();
    app.setFolder("/projects/Untitled.3daw");
    app.project.sample_rate = sample_rate;
    app.media = try gpa.create(io_mod.MediaStore);
    app.media.* = io_mod.MediaStore.init(gpa, fio);
    app.eng = try engine.Engine.create(gpa, .{ .io = fio, .device = .none, .sample_rate = sample_rate, .buffer_frames = 128 });
    const tok = app.themes.load("classic") catch |e| blk: {
        std.log.warn("theme 'classic' did not load ({t}): {s}; built-in defaults", .{ e, app.themes.lastError() });
        break :blk ui.tokens.defaults();
    };
    app.atlas = try ui.text.Atlas.initBytes(gpa, reg, med, .{ tok.font_sm, tok.font_xs, tok.font_micro, tok.font_xl }, scale);
    app.view = try ui.View.init(gpa, tok);
    app.view.resize(w, h, scale);
    app.view.glyphs = app.atlas.glyphs();
    app.view.media = .{ .ctx = app, .get = lookup };
    app.view.response = .{ .call = eqResponse };
    app.view.shape_eval = .{ .call = shapeEval };
    app.view.shaper_scope = .{ .read = shaperScope };
    app.view.palette_provider = .{ .query_scoped = palQuery, .revision = palRevision };
    app.eqc = .{ .gpa = gpa, .eng = app.eng, .io = fio };
    app.view.eq_provider = app.eqc.provider();
    app.view.param_info = .{ .describe = describeParam, .format = formatParam };
    app.eng.setMidiInput(&app.midi_ring);
    app.eng.setProjectDir(std.Io.Dir.cwd(), app.folderPath()) catch |e| std.log.warn("recording folder: {t}", .{e});
    // D27 workspaces: the shipped presets (design/presets, found through its .index) become
    // tabs, and tabs/sizes saved under prefs/ live in localStorage. Before this only the
    // built-in 3DAW Default existed on the web (polish pass).
    ui.view.av.startup(&app.view, "design/presets", "prefs");
    setClear();
    try app.eng.transport(.{ .set_loop = app.loop });
    try publish(true);
    app.say(.info, "3DAW for the web: open a .3daw / .als, or drop audio files", .{});
}

fn setClear() void {
    const bg = app.view.tok.bg_app;
    app.clear = .{ @as(f32, @floatFromInt(bg & 0xff)) / 255, @as(f32, @floatFromInt((bg >> 8) & 0xff)) / 255, @as(f32, @floatFromInt((bg >> 16) & 0xff)) / 255, 1 };
    app.theme_gen = app.view.theme_gen;
}

fn publish(force: bool) !void {
    if (!force) if (app.published_rev) |r| if (r == app.project.revision) return;
    try app.eng.publish(&app.project, app.media);
    app.published_rev = app.project.revision;
}

// ------------------------------------------------------------------ input

export fn web_resize(w: f32, h: f32, scale: f32) void {
    if (!ready) return;
    app.view.resize(w, h, scale);
}

fn mods(m: u32) T.Mods {
    return @bitCast(@as(u8, @truncate(m)));
}

export fn web_pointer(kind: u32, x: f32, y: f32, m: u32, clicks: u32, button: u32) void {
    if (!ready) return;
    const e: T.Event = switch (kind) {
        0 => .{ .pointer_down = .{ .x = x, .y = y, .mods = mods(m), .clicks = @intCast(@min(clicks, 3)), .button = if (button == 2) .right else .left } },
        1 => .{ .pointer_move = .{ .x = x, .y = y, .mods = mods(m) } },
        else => .{ .pointer_up = .{ .x = x, .y = y, .mods = mods(m) } },
    };
    app.view.inject(e) catch {};
}

export fn web_scroll(x: f32, y: f32, dx: f32, dy: f32, m: u32) void {
    if (!ready) return;
    app.view.inject(.{ .scroll = .{ .x = x, .y = y, .dx = dx, .dy = dy, .mods = mods(m) } }) catch {};
}

export fn web_magnify(x: f32, y: f32, amount: f32) void {
    if (!ready) return;
    app.view.inject(.{ .magnify = .{ .x = x, .y = y, .amount = amount } }) catch {};
}

/// `key` is an index into `web_key_names()` (the ui.Key enum).
export fn web_key(key: u32, m: u32) void {
    if (!ready) return;
    const fields = @typeInfo(T.Key).@"enum".fields;
    if (key >= fields.len) return;
    app.view.inject(.{ .key = .{ .key = @enumFromInt(key), .mods = mods(m) } }) catch {};
}

export fn web_text(ptr: [*]const u8, len: usize) void {
    if (!ready) return;
    app.view.inject(.{ .text = .{ .text = ptr[0..len] } }) catch {};
}

var key_names: [1024]u8 = undefined;
var key_names_len: usize = 0;
/// "v,space,delete,…" in enum order, so the page maps KeyboardEvent.code without a copy here.
export fn web_key_names() [*]const u8 {
    if (key_names_len == 0) {
        var wr: std.Io.Writer = .fixed(&key_names);
        inline for (@typeInfo(T.Key).@"enum".fields, 0..) |f, i| {
            if (i > 0) wr.writeByte(',') catch {};
            wr.writeAll(f.name) catch {};
        }
        key_names_len = wr.end;
    }
    return &key_names;
}
export fn web_key_names_len() usize {
    _ = web_key_names();
    return key_names_len;
}

// ------------------------------------------------------------------ frame

/// One UI frame: status → view (input already queued) → requests applied → engine publish →
/// draw list. Returns the instance count; the page reads the rest through the getters below.
export fn web_frame() u32 {
    if (!ready) return 0;
    frame() catch |e| std.log.err("frame: {t}", .{e});
    return @intCast(app.view.drawList().len);
}

fn frame() !void {
    freeRetired();
    background();
    syncSummaries();
    // tabs, active workspace and sizes to prefs/workspaces.zon (localStorage), at most once a
    // second, as the desktop does: a reload used to fall back to 3DAW Default (polish pass)
    ui.view.av.autosave(&app.view, false);
    if (app.themes.poll(false)) |t| app.view.setTokens(t);
    if (app.view.theme_gen != app.theme_gen) setClear();
    const status = uiStatus();
    const reqs = app.view.update(&app.project, status, .{});
    // copy: handling may re-enter the view (theme switch, open)
    app.reqs_buf.clearRetainingCapacity();
    try app.reqs_buf.appendSlice(gpa, reqs);
    for (app.reqs_buf.items) |r| {
        std.log.debug("request {t}", .{r});
        handle(r) catch |e| std.log.warn("request {t} rejected: {t}", .{ r, e });
    }
    publish(false) catch |e| std.log.err("engine publish failed: {t}", .{e});
    app.eng.collect();
}

fn uiStatus() T.Status {
    const s = app.eng.snapshot();
    const tracks = app.project.tracks.items;
    app.meters.resize(gpa, tracks.len) catch app.meters.clearRetainingCapacity();
    for (app.meters.items, 0..) |*m, i| {
        m.* = .{};
        for (s.trackMeters()) |tm| if (tm.id == tracks[i].id) {
            m.peak = tm.peak;
            m.sess = .{ .clip = tm.sess.clip, .queued = tm.sess.queued, .queued_stop = tm.sess.queued_stop, .phase = tm.sess.phase, .on = tm.sess.override };
            break;
        };
    }
    app.mod_vals.clearRetainingCapacity();
    for (s.mods[0..s.n_mods]) |m| app.mod_vals.append(gpa, .{ .modulator = m.id, .value = m.value }) catch {};
    return .{
        .playhead = s.playhead,
        .playing = s.playing,
        .recording = s.recording,
        .loop_on = app.loop.on,
        .loop_start = app.loop.start,
        .loop_end = app.loop.end,
        .meters = app.meters.items,
        .master = .{ .peak = s.master_peak },
        .mod_values = liveMods(),
        .param_values = liveParams(),
        .fx_gr = fxGr(),
        .reverb = reverbViews(),
        .auto_record = app.rec.armed,
        .session_capture = sess.capture,
        .slot_rec_track = if (sess.rec) |r| r.track else 0,
        .slot_rec_scene = if (sess.rec) |r| r.scene else 0,
        .analysis = analysisViews(),
        .message = app.msg[0..app.msg_len],
        .severity = app.msg_sev,
    };
}

/// D79: scope / correlation / spectrum / loudness / width data for the panels (same path as the
/// desktop app: the engine's pass-through tap, analysed on this thread).
fn analysisViews() []const T.AnalysisView {
    app.analysis_views.clearRetainingCapacity();
    const now = nowNs();
    const dt: f32 = if (app.analysis_ns == 0) 1.0 / 60.0 else std.math.clamp(@as(f32, @floatFromInt(now - app.analysis_ns)) * 1e-9, 0.001, 0.5);
    app.analysis_ns = now;
    const fs: f32 = @floatCast(app.sample_rate);
    for (app.project.tracks.items) |t| for (t.devices.items) |d| {
        const kind = dsp.analysis.kindOf(d.kind) orelse continue;
        var av: T.AnalysisView = .{ .dev = d.id };
        const box = app.eng.slots.fxs.find(d.id) orelse {
            app.analysis_views.append(gpa, av) catch {};
            continue;
        };
        const tap: *const dsp.analysis.Tap = switch (box.st) {
            .tap => |z| z,
            else => continue,
        };
        const st = blk: {
            for (app.analysis_state.items) |x| if (x.dev == d.id) break :blk x.st;
            const z = gpa.create(dsp.analysis.State) catch continue;
            z.* = .{};
            app.analysis_state.append(gpa, .{ .dev = d.id, .st = z }) catch {
                gpa.destroy(z);
                continue;
            };
            break :blk z;
        };
        var fr: dsp.analysis.Frame = undefined;
        fr = .{};
        dsp.analysis.analyze(tap, kind, fs, dsp.analysis.paramsOf(kind, &d.fx), dt, st, &fr);
        dsp.analysis.fill(T.AnalysisView, &av, &fr, st);
        app.analysis_views.append(gpa, av) catch {};
    };
    return app.analysis_views.items;
}

const desktop_only = "is desktop-only: get the 3DAW app for plugins, sharing and the MCP port";

fn handle(r: T.Request) !void {
    switch (r) {
        .edit => |e| {
            if (app.rec.armed and e.coalesce != 0) recordEdit(e.cmd, e.coalesce);
            _ = try app.history.do(gpa, &app.project, e.cmd, e.coalesce);
        },
        .undo => _ = try app.history.undo(gpa, &app.project),
        .redo => _ = try app.history.redo(gpa, &app.project),
        .audition => |a| _ = app.eng.audition(a.track, a.key, a.velocity, a.on),
        .transport => |t| try transport(t),
        .import => |i| for (i.paths) |p| importAt(p, i.track, i.at) catch |e| app.say(.err, "Import failed: {s} ({t})", .{ std.fs.path.basename(p), e }),
        .copy_text => |x| {
            app.clipboard.clearRetainingCapacity();
            try app.clipboard.appendSlice(gpa, x.text);
        },
        .toggle_theme => {
            const to: []const u8 = if (app.view.tok.look.framed()) "classic" else "console";
            const t = try app.themes.load(to);
            app.view.setTokens(t);
            app.say(.info, "Look: {s}", .{app.view.tok.look.name.slice()});
        },
        .set_look => |x| {
            const t = try app.themes.load(x.id);
            app.view.setTokens(t);
            app.say(.info, "Look: {s}", .{app.view.tok.look.name.slice()});
        },
        .param_gesture => |x| paramTouch(x.addr, x.value, x.gesture),
        .group_track => |x| try groupTrack(x.track),
        .add_return => try addReturn(),
        .eq_solo => |x| _ = app.eqc.solo(x.device, x.band),
        .automation_record => |x| {
            finishGesture();
            app.rec.reset();
            app.rec.armed = x.on;
            app.say(.info, "Automation record {s}", .{if (x.on) "on (touch)" else "off"});
        },
        .session => |x| try sessionRequest(x),
        .plugin_param, .open_plugin_editor, .save_panel, .dock_editor => app.say(.warn, "Plugins (VST3, AU, CLAP) and the sandbox {s}", .{desktop_only}),
        .share, .join, .leave_session => app.say(.warn, "Collaboration {s}", .{desktop_only}),
        .palette_run => |x| try palRun(x.section, x.key, x.track),
        .palette_drop => |x| try palRun(x.section, x.key, x.track),
        .preview, .preview_stop => app.say(.info, "Sound previews and online sounds are desktop-only for now", .{}),
    }
}

fn transport(t: T.Transport) !void {
    const e = app.eng;
    switch (t) {
        .play => try e.transport(.play),
        .stop => try e.transport(.stop),
        .record => try startRecording(),
        .locate => |tick| try e.transport(.{ .locate = tick }),
        .toggle_play => try e.transport(if (e.snapshot().playing) .stop else .play),
        .toggle_loop => {
            if (!app.loop.on and app.loop.end <= app.loop.start) {
                app.loop.start = 0;
                app.loop.end = core.time.bars(4, app.project.beats_per_bar);
            }
            app.loop.on = !app.loop.on;
            try e.transport(.{ .set_loop = app.loop });
        },
        .set_loop => |l| {
            app.loop.start = l.start;
            app.loop.end = l.end;
            try e.transport(.{ .set_loop = app.loop });
        },
    }
}

// ------------------------------------------------------------------ media + summaries

fn importAt(path: []const u8, track: ?core.Id, at: core.Tick) !void {
    if (std.ascii.endsWithIgnoreCase(path, ".als")) return openAls(path);
    if (std.ascii.endsWithIgnoreCase(path, ".mid") or std.ascii.endsWithIgnoreCase(path, ".midi")) return importMidi(path, track, at);
    const cwd = std.Io.Dir.cwd();
    const fio = app.fs.io();
    const id = try io_mod.project_file.importWav(gpa, fio, cwd, path, cwd, app.folderPath(), &app.project, app.media);
    try publish(true);
    const m = app.project.findMedia(id).?.*;
    const name = core.Name.from(std.fs.path.stem(path));
    const t = track orelse (try app.history.do(gpa, &app.project, .{ .add_track = .{ .name = name } }, 0)).created;
    const len = core.time.sampleToTick(@floatFromInt(m.frames), app.project.tempo_bpm, m.sample_rate);
    _ = try app.history.do(gpa, &app.project, .{ .add_clip = .{ .track = t, .media = id, .start = @max(at, 0), .length = @max(len, 1), .name = name } }, 0);
    app.say(.info, "Imported {s}", .{std.fs.path.basename(path)});
}

/// MIDI file import (src/io/smf.zig), as the desktop's `App.importMidi`: one undo step.
fn importMidi(path: []const u8, track: ?core.Id, at: core.Tick) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(app.fs.io(), path, gpa, .limited(64 << 20));
    defer gpa.free(bytes);
    var song = try io_mod.smf.parse(gpa, bytes);
    defer song.deinit();
    if (song.tracks.len == 0) return error.NoNotes;
    const stem = std.fs.path.stem(path);
    var target: io_mod.smf.Target = .{ .at = @max(at, 0), .name = stem };
    if (track) |id| if (app.project.trackIndex(id)) |i| {
        if (app.project.tracks.items[i].kind == .midi and song.tracks.len == 1) target.track = id else target.index = @intCast(i + 1);
    };
    app.midi_takes +%= 1;
    const Applier = struct {
        group: u64,
        pub fn apply(s: @This(), c: core.Command) !core.project.Applied {
            return app.history.do(gpa, &app.project, c, s.group);
        }
    };
    const group = 0x4D35_4D49_0000_0000 | @as(u64, app.midi_takes);
    const r = try io_mod.smf.importSong(&song, Applier{ .group = group }, target, app.project.beats_per_bar, &io_mod.als.clip_palette);
    try publish(true);
    app.say(.info, "Imported {s}: {d} note(s) on {d} track(s)", .{ std.fs.path.basename(path), r.notes, @max(r.tracks, 1) });
}

// ------------------------------------------------------------------ desktop parity (src/app/app.zig)

const P = core.project;

/// Background work the desktop does on its own threads, run from the page: the recorder's disk
/// writes (into MemFs), finished audio/MIDI takes, automation latch. Called every frame and from
/// a timer while the tab is hidden (rAF stops then), so the record ring never fills.
fn background() void {
    syncMonitor();
    _ = app.eng.recorder.drain();
    pollRecorded();
    pollMidiRecorded();
    pollRecord();
    sessionPoll();
}

export fn web_tick() void {
    if (!ready) return;
    background();
    publish(false) catch {};
}

fn startRecording() !void {
    var armed = false;
    for (app.project.tracks.items) |t| armed = armed or t.arm;
    if (!armed) return app.say(.warn, "Arm a track (R) to record: audio from the browser's input, MIDI from Web MIDI", .{});
    page_action = 3; // the page makes sure the microphone stream is connected first
    try app.eng.transport(.record);
}

fn pollRecorded() void {
    const takes = app.eng.drainRecorded(gpa) catch return;
    defer gpa.free(takes);
    for (takes) |*t| {
        var cmd = t.commit(gpa, &app.project, app.media) catch |e| {
            std.log.err("recorded take for track {d} could not be registered: {t}", .{ t.track, e });
            t.deinit(gpa);
            app.take_errors += 1;
            continue;
        };
        // D75: a take recorded into a session slot becomes that slot's clip
        const to_slot = slotTake(&cmd);
        // loop recording (D69/D75): one clip per pass, earlier passes on take lanes
        if (!to_slot and app.loop.on and app.loop.end > app.loop.start) {
            const ac = cmd.add_clip;
            if (ac.start < app.loop.end and ac.start + ac.length > app.loop.end)
                cmd = .{ .add_loop_takes = .{ .track = ac.track, .media = ac.media, .start = ac.start, .length = ac.length, .loop_start = app.loop.start, .loop_end = app.loop.end, .name = ac.name } };
        }
        const r = app.history.do(gpa, &app.project, cmd, 0) catch |e| {
            std.log.err("recorded take clip not added: {t}", .{e});
            app.take_errors += 1;
            continue;
        };
        if (to_slot) launchRecorded(cmd.add_session_clip.track, r.created) else app.say(.info, "Recorded a take", .{});
    }
    if (takes.len > 0) publish(true) catch |e| std.log.err("engine publish failed: {t}", .{e});
}

fn pollMidiRecorded() void {
    const takes = app.eng.drainMidiTakes(gpa) catch return;
    defer {
        for (takes) |*t| t.deinit(gpa);
        gpa.free(takes);
    }
    for (takes) |t| {
        if (slotMidiTake(t)) continue;
        app.midi_takes +%= 1;
        const group = 0x4D49_4449_0000_0000 | @as(u64, app.midi_takes);
        const c = app.history.do(gpa, &app.project, .{ .add_midi_clip = .{ .track = t.track, .start = t.start, .length = t.end - t.start, .name = core.Name.from("Recorded") } }, group) catch |e| {
            std.log.err("recorded MIDI take not added: {t}", .{e});
            continue;
        };
        for (t.notes) |n| _ = app.history.do(gpa, &app.project, .{ .add_note = .{ .clip = c.created, .tick = n.tick, .length = n.length, .key = n.key, .velocity = @max(n.velocity, 1.0 / 127.0) } }, group) catch {};
        publish(false) catch {};
        app.say(.info, "Recorded {d} note(s)", .{t.notes.len});
    }
}

// ---- Web MIDI: the page forwards each input port's bytes; parsed like CoreMIDI's (running
// status, SysEx/realtime skipped) into the engine's live MIDI ring (monitoring + recording).

/// Port `port` (0..15) is named `name` (per-track device filters match `midi.sourceId(name)`).
export fn web_midi_port(port: u32, name: [*]const u8, len: usize) void {
    if (!ready or port >= 16) return;
    app.midi_ids[port] = engine.midi.sourceId(name[0..len]);
    app.midi_parsers[port] = .{};
}

export fn web_midi_in(port: u32, bytes: [*]const u8, len: usize) void {
    if (!ready or port >= 16) return;
    const E = struct {
        src: u16,
        pub fn emit(e: @This(), m: engine.midi.Msg) void {
            var x = m;
            x.src = e.src;
            _ = app.midi_ring.push(x);
        }
    };
    for (bytes[0..len]) |b| app.midi_parsers[port].feed(b, E{ .src = app.midi_ids[port] });
}

/// Monitoring switch from the page: input is mixed to the output while a track is armed.
export fn web_set_monitor(on: u32) void {
    if (!ready) return;
    app.page_monitor = on != 0;
}
/// The page connects the browser's audio input once a track is armed for audio (and asks for
/// Web MIDI once one is armed for MIDI), so nothing prompts for permissions before that.
export fn web_wants_input() u32 {
    if (!ready) return 0;
    for (app.project.tracks.items) |t| if (t.arm and t.kind == .audio) return 1;
    return 0;
}
export fn web_wants_midi() u32 {
    if (!ready) return 0;
    for (app.project.tracks.items) |t| if (t.arm and t.kind == .midi) return 1;
    return 0;
}

fn syncMonitor() void {
    var armed = false;
    for (app.project.tracks.items) |t| armed = armed or (t.arm and t.kind == .audio);
    const g: f32 = if (armed and app.page_monitor) 1 else 0;
    monitor_gain.store(@bitCast(g), .monotonic);
}

// ---- groups and returns

fn groupTrack(track: core.Id) !void {
    const i = app.project.trackIndex(track) orelse return error.NotFound;
    const t = app.project.tracks.items[i];
    if (t.role == .ret) return error.BadValue;
    const mk: u64 = 0x4d34_0000_0000_0000 | (app.project.revision & 0xffff_ffff);
    const g = (try app.history.do(gpa, &app.project, .{ .add_track = .{ .name = core.Name.from("Group"), .color = t.color, .index = @intCast(i) } }, mk)).created;
    _ = try app.history.do(gpa, &app.project, .{ .set_track_role = .{ .track = g, .role = .group } }, mk);
    if (t.parent != P.none) _ = try app.history.do(gpa, &app.project, .{ .set_track_parent = .{ .track = g, .parent = t.parent } }, mk);
    _ = try app.history.do(gpa, &app.project, .{ .set_track_parent = .{ .track = track, .parent = g } }, mk);
}

fn addReturn() !void {
    var n: u8 = 0;
    for (app.project.tracks.items) |t| n += @intFromBool(t.role == .ret);
    var nb: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "{c} Return", .{@as(u8, 'A') + @min(n, 25)}) catch "Return";
    const mk: u64 = 0x4d35_0000_0000_0000 | (app.project.revision & 0xffff_ffff);
    const r = (try app.history.do(gpa, &app.project, .{ .add_track = .{ .name = core.Name.from(name), .color = 0x6f7f8f } }, mk)).created;
    _ = try app.history.do(gpa, &app.project, .{ .set_track_role = .{ .track = r, .role = .ret } }, mk);
}

// ---- automation recording (M3 touch/latch, src/app/autorec.zig)

fn paramTouch(addr: P.ParamAddr, value: f32, gesture: T.Gesture) void {
    const gkey = std.hash.Wyhash.hash(0xA070, std.mem.asBytes(&addr)) | 1;
    touchParam(addr, value, gkey);
    if (gesture == .end) {
        finishGesture();
        if (app.rec.mode == .touch) app.rec.reset();
    }
}

fn recordEdit(c: core.Command, gkey: u64) void {
    var buf: [8]autorec.Touch = undefined;
    for (autorec.touches(&app.project, c, &buf)) |t| touchParam(t.addr, t.value, gkey);
}

fn touchParam(addr: P.ParamAddr, value: f32, gkey: u64) void {
    if (!app.rec.armed) return;
    if (app.rec.key != gkey) {
        finishGesture();
        app.rec.n_live = 0;
        app.rec.latched = false;
        app.rec.key = gkey;
    }
    app.rec.last_ns = nowNs();
    const live = app.rec.track(addr, value) orelse return;
    writePoint(live, false);
}

fn pollRecord() void {
    if (!app.rec.armed or app.rec.n_live == 0) return;
    if (!app.eng.snapshot().playing) return app.rec.reset();
    if (!app.rec.latched and nowNs() - app.rec.last_ns > 150 * std.time.ns_per_ms) {
        finishGesture();
        if (app.rec.mode == .latch) app.rec.latched = true else app.rec.reset();
    }
    if (app.rec.latched) for (app.rec.live[0..app.rec.n_live]) |*l| writePoint(l, false);
}

fn finishGesture() void {
    for (app.rec.live[0..app.rec.n_live]) |*l| writePoint(l, true);
}

fn writePoint(live: *autorec.Recorder.Live, force: bool) void {
    const st = app.eng.snapshot();
    if (!st.playing) return;
    const min_gap: i64 = @intFromFloat(app.sample_rate * 0.01); // ≤ 1 point / 10 ms
    if (!force and live.last_x != std.math.minInt(i64) and st.playhead_sample - live.last_x < min_gap) return;
    if (force and live.written == live.value) return;
    const gkey = app.rec.key;
    const lane = autorec.laneOf(&app.project, live.addr) orelse blk: {
        const tr = autorec.ownerTrack(&app.project, live.addr) orelse return;
        const r = app.history.do(gpa, &app.project, .{ .add_auto_lane = .{ .track = tr, .addr = live.addr } }, gkey) catch return;
        break :blk r.created;
    };
    _ = app.history.do(gpa, &app.project, .{ .add_auto_point = .{ .lane = lane, .tick = @max(st.playhead, 0), .value = std.math.clamp(live.value, 0, 1) } }, gkey) catch return;
    publish(false) catch {};
    live.last_x = st.playhead_sample;
    live.written = live.value;
}

// ---- live values for rings, meters and device views (Status)

fn baseOf(addr: P.ParamAddr) ?f32 {
    const A = engine.automation;
    if (app.project.trackIndex(addr.owner)) |ti| {
        const t = &app.project.tracks.items[ti];
        return switch (addr.param) {
            P.params.track_gain => A.fromReal(.gain_db, t.gain_db),
            P.params.track_pan => A.fromReal(.pan, t.pan),
            else => null,
        };
    }
    const loc = app.project.findDevice(addr.owner) orelse return null;
    const d = &app.project.tracks.items[loc.track].devices.items[loc.device];
    return switch (d.kind) {
        .eq => blk: {
            const b = d.eq[@min(addr.param / 8, P.eq_bands - 1)];
            const f = A.eqField(addr.param);
            break :blk A.fromReal(f, switch (f) {
                .eq_on => @as(f32, if (b.on) 1 else 0),
                .eq_freq => b.freq_hz,
                .eq_gain => b.gain_db,
                else => b.q,
            });
        },
        .shaper => if (addr.param == P.params.shaper_phase) d.shape.phase else d.shape.depth,
        .plugin => null,
        else => blk: {
            const k = P.fxKind(d.kind) orelse break :blk null;
            const ss = core.fx.specs(k);
            if (addr.param >= ss.len) break :blk null;
            break :blk core.fx.toNorm(ss[addr.param], d.fx[addr.param]);
        },
    };
}

fn liveParams() []const T.ParamValue {
    app.live_params.clearRetainingCapacity();
    const x = app.eng.snapshot().playhead_sample;
    for (app.project.tracks.items) |t| {
        for (t.auto_lanes.items) |l| addLive(l.addr, x);
        for (t.routes.items) |r| addLive(r.addr, x);
    }
    return app.live_params.items;
}

fn addLive(addr: P.ParamAddr, x: i64) void {
    for (app.live_params.items) |v| if (v.addr.eql(addr)) return;
    const base = baseOf(addr) orelse return;
    const lv = engine.automation.liveValue(&app.project, addr, base, x, app.sample_rate);
    app.live_params.append(gpa, .{ .addr = addr, .base = lv.base, .value = lv.value }) catch {};
}

fn liveMods() []const T.ModValue {
    app.mod_vals.clearRetainingCapacity();
    const s = app.eng.snapshot();
    const x = s.playhead_sample;
    for (app.project.tracks.items) |t| for (t.modulators.items) |*m| {
        const v = if (m.kind == .envelope_follower)
            (if (m.on) s.modValue(m.id) orelse 0 else 0)
        else
            engine.automation.modulatorAt(m, x, app.project.tempo_bpm, app.sample_rate, app.project.beats_per_bar);
        app.mod_vals.append(gpa, .{ .modulator = m.id, .value = v }) catch {};
    };
    return app.mod_vals.items;
}

fn fxGr() []const T.FxGr {
    app.fx_gr.clearRetainingCapacity();
    for (app.project.tracks.items) |t| for (t.devices.items) |d| switch (d.kind) {
        .compressor, .limiter, .multiband, .tune, .reverb => if (app.eng.slots.fxs.find(d.id)) |b| {
            app.fx_gr.append(gpa, .{ .dev = d.id, .gr = b.grDb() }) catch {};
        },
        else => {},
    };
    return app.fx_gr.items;
}

fn reverbViews() []const T.ReverbView {
    app.reverb_views.clearRetainingCapacity();
    const fs = app.sample_rate;
    for (app.project.tracks.items) |t| for (t.devices.items) |d| {
        if (d.kind != .reverb) continue;
        const prm = dsp.reverb.paramsOf(&d.fx, app.project.tempo_bpm, app.project.beats_per_bar, fs);
        var rv: T.ReverbView = .{ .dev = d.id };
        dsp.reverb.viewCurves(&prm, fs, &rv.decay_eq, &rv.decay_eff, &rv.post_db);
        rv.t60_1k = @floatCast(dsp.reverb.decayTime(&prm, 1000));
        if (app.eng.slots.fxs.find(d.id)) |b| switch (b.st) {
            .reverb => |z| {
                const st = blk: {
                    for (app.reverb_state.items) |*x| if (x.dev == d.id) break :blk &x.st;
                    app.reverb_state.append(gpa, .{ .dev = d.id, .st = .{} }) catch break :blk null;
                    break :blk &app.reverb_state.items[app.reverb_state.items.len - 1].st;
                };
                if (st) |sv| {
                    dsp.reverb.analyze(&z.scope, fs, &prm, sv);
                    rv.spec_db = sv.spec_db;
                    rv.trail_db = sv.trail_db;
                    rv.live = true;
                }
            },
            else => {},
        };
        app.reverb_views.append(gpa, rv) catch {};
    };
    return app.reverb_views.items;
}

// ---- parameter names and value text (ui.ParamInfo), as the desktop app

fn describeParam(_: ?*anyopaque, addr: P.ParamAddr) ?T.ParamDesc {
    if (app.project.trackIndex(addr.owner) != null) return switch (addr.param) {
        P.params.track_gain => .{ .name = "Gain", .unit = "dB", .default = engine.automation.fromReal(.gain_db, 0) },
        P.params.track_pan => .{ .name = "Pan", .default = 0.5 },
        else => null,
    };
    const loc = app.project.findDevice(addr.owner) orelse return null;
    const d = &app.project.tracks.items[loc.track].devices.items[loc.device];
    return switch (d.kind) {
        .eq => switch (addr.param % 8) {
            P.params.eq_on => .{ .name = "Band on", .steps = 1 },
            P.params.eq_freq => .{ .name = "Frequency", .unit = "Hz" },
            P.params.eq_gain => .{ .name = "Gain", .unit = "dB", .default = 0.5 },
            else => .{ .name = "Q" },
        },
        .shaper => .{ .name = if (addr.param == P.params.shaper_phase) "Phase" else "Depth", .default = if (addr.param == P.params.shaper_phase) 0 else 1 },
        .plugin => null,
        else => blk: {
            const k = P.fxKind(d.kind) orelse break :blk null;
            const ss = core.fx.specs(k);
            if (addr.param >= ss.len) break :blk null;
            const sp = ss[addr.param];
            const steps: u32 = switch (sp.scale) {
                .choice => @intCast(sp.choices.len - 1),
                .toggle => 1,
                else => 0,
            };
            break :blk .{ .name = sp.name, .unit = sp.unit, .steps = steps, .default = core.fx.toNorm(sp, sp.def) };
        },
    };
}

fn formatParam(_: ?*anyopaque, addr: P.ParamAddr, value: f32, buf: []u8) []const u8 {
    const A = engine.automation;
    if (app.project.trackIndex(addr.owner) != null) return switch (addr.param) {
        P.params.track_gain => if (value <= 0) "-inf dB" else std.fmt.bufPrint(buf, "{d:.1} dB", .{A.toReal(.gain_db, value)}) catch "",
        else => std.fmt.bufPrint(buf, "{d:.2}", .{A.toReal(.pan, value)}) catch "",
    };
    const loc = app.project.findDevice(addr.owner) orelse return "";
    const d = &app.project.tracks.items[loc.track].devices.items[loc.device];
    return switch (d.kind) {
        .eq => switch (A.eqField(addr.param)) {
            .eq_on => if (value >= 0.5) "on" else "off",
            .eq_freq => std.fmt.bufPrint(buf, "{d:.0} Hz", .{A.toReal(.eq_freq, value)}) catch "",
            .eq_gain => std.fmt.bufPrint(buf, "{d:.1} dB", .{A.toReal(.eq_gain, value)}) catch "",
            else => std.fmt.bufPrint(buf, "{d:.2}", .{A.toReal(.eq_q, value)}) catch "",
        },
        .shaper => std.fmt.bufPrint(buf, "{d:.0} %", .{value * 100}) catch "",
        .plugin => std.fmt.bufPrint(buf, "{d:.3}", .{value}) catch "",
        else => blk: {
            const k = P.fxKind(d.kind) orelse break :blk "";
            const ss = core.fx.specs(k);
            if (addr.param >= ss.len) break :blk "";
            break :blk core.fx.format(k, addr.param, core.fx.fromNorm(ss[addr.param], value), buf);
        },
    };
}

/// Summaries for media the GPU has not seen (built here, synchronously: no worker threads on the
/// page instance), queued for the page to copy into its storage buffers.
fn syncSummaries() void {
    for (app.project.media.items) |m| {
        if (app.media_gpu.contains(m.id)) continue;
        const buf = app.media.get(m.id) orelse continue;
        const chans = gpa.alloc([]const f32, buf.channels.len) catch return;
        defer gpa.free(chans);
        for (chans, buf.channels) |*o, c| o.* = c;
        const s = io_mod.summary.build(gpa, chans, buf.sample_rate, .{}) catch continue;
        var mg: ui.view.MediaGpu = .{ .sample_rate = s.sample_rate, .hop = s.hop, .levels = @intCast(@min(s.levels.len, 32)) };
        for (s.levels[0..mg.levels], 0..) |lv, k| {
            const n = lv.words.len / 2;
            mg.base[k] = @intCast(app.next_slice);
            mg.len[k] = @intCast(n);
            const spec = lv.spectrum[0..@min(lv.spectrum.len, n * 16)];
            app.uploads.append(gpa, .{
                .summ_at = @intCast(app.next_slice * 2),
                .summ_ptr = @intCast(@intFromPtr(lv.words.ptr)),
                .summ_len = @intCast(lv.words.len),
                .spec_at = @intCast(app.next_slice * 16),
                .spec_ptr = @intCast(@intFromPtr(spec.ptr)),
                .spec_len = @intCast(spec.len),
            }) catch {};
            app.next_slice += n;
        }
        app.sums.put(gpa, m.id, s) catch {};
        app.media_gpu.put(gpa, m.id, mg) catch {};
    }
}

fn freeRetired() void {
    var i: usize = 0;
    while (i < app.retiring.items.len) {
        const r = app.retiring.items[i];
        if (app.eng.released(r.seq)) {
            r.store.deinit();
            gpa.destroy(r.store);
            _ = app.retiring.swapRemove(i);
        } else i += 1;
    }
}

/// A newly opened project replaces the current one (like the desktop app's `install`).
fn install(p: core.Project, store: *io_mod.MediaStore, folder: []const u8) !void {
    try app.retiring.ensureUnusedCapacity(gpa, 1);
    app.eng.transport(.stop) catch {};
    const old = app.media;
    app.media = store;
    app.project.deinit(gpa);
    app.project = p;
    app.history.deinit(gpa);
    app.history = .{};
    app.loop = .{};
    app.setFolder(folder);
    saved_rev = null; // a newly opened / imported project is kept once right away
    var it = app.sums.valueIterator();
    while (it.next()) |s| s.deinit(gpa);
    app.sums.clearRetainingCapacity();
    app.media_gpu.clearRetainingCapacity();
    app.uploads.clearRetainingCapacity();
    app.next_slice = 0;
    app.view.forgetProject();
    app.rec.reset();
    app.eng.setProjectDir(std.Io.Dir.cwd(), folder) catch |e| std.log.warn("recording folder: {t}", .{e});
    app.eng.transport(.{ .set_loop = app.loop }) catch {};
    publish(true) catch |e| {
        std.log.err("engine publish after open failed: {t}", .{e});
        app.retiring.appendAssumeCapacity(.{ .store = old, .seq = std.math.maxInt(u64) });
        return;
    };
    app.retiring.appendAssumeCapacity(.{ .store = old, .seq = app.eng.publishedSeq() });
}

// ------------------------------------------------------------------ files (page ↔ MemFs)

/// The page writes a picked/dropped file into the MemFs (path like "uploads/3/Set/Song.als").
export fn web_fs_put(path: [*]const u8, path_len: usize, data: [*]const u8, len: usize) u32 {
    if (!ready) return 0;
    app.fs.put(path[0..path_len], data[0..len]) catch return 0;
    return 1;
}

export fn web_next_upload_dir() u32 {
    app.open_seq += 1;
    return app.open_seq;
}

/// Drop files already in the MemFs onto the window: the view turns it into an import request
/// with the track and time under the pointer (same path as a Finder drop on the desktop).
export fn web_drop(x: f32, y: f32, paths: [*]const u8, len: usize) void {
    if (!ready) return;
    var list: [64][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, paths[0..len], '\n');
    while (it.next()) |p| if (p.len > 0 and n < list.len) {
        list[n] = p;
        n += 1;
    };
    app.view.inject(.{ .file_drop = .{ .x = x, .y = y, .paths = list[0..n] } }) catch {};
}

/// Import files already in the MemFs (Open… with audio files): each on a new track at bar 1.
export fn web_import(paths: [*]const u8, len: usize) void {
    if (!ready) return;
    var it = std.mem.splitScalar(u8, paths[0..len], '\n');
    while (it.next()) |p| if (p.len > 0) importAt(p, null, 0) catch |e| app.say(.err, "Import failed: {s} ({t})", .{ std.fs.path.basename(p), e });
}

/// Open what is at `path` in the MemFs: a project folder (holds project.json), a `.als`, or a
/// `.zip` holding either.
export fn web_open(path: [*]const u8, len: usize) u32 {
    if (!ready) return 0;
    openPath(path[0..len]) catch |e| {
        app.say(.err, "Open failed: {t}", .{e});
        return 0;
    };
    return 1;
}

fn openPath(path_in: []const u8) !void {
    var path = path_in;
    var zroot: ?[]u8 = null;
    defer if (zroot) |z| gpa.free(z);
    if (std.ascii.endsWithIgnoreCase(path, ".zip")) {
        const bytes = app.fs.get(path) orelse return error.FileNotFound;
        var db: [64]u8 = undefined;
        const dest = try std.fmt.bufPrint(&db, "unzipped/{d}", .{web_next_upload_dir()});
        zroot = try zip.read(gpa, &app.fs, bytes, dest);
        if (zroot.?.len == 0) return error.NoProjectInZip;
        path = zroot.?;
        // a zip holding a set: open its .als
        var it = app.fs.files.keyIterator();
        if (app.fs.get(try joinTmp(path, "project.json")) == null) while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, path) and std.ascii.endsWithIgnoreCase(k.*, ".als")) return openAls(k.*);
        };
    }
    if (std.ascii.endsWithIgnoreCase(path, ".als")) return openAls(path);
    // a project folder
    const fio = app.fs.io();
    const cwd = std.Io.Dir.cwd();
    var p = try io_mod.project_file.load(gpa, fio, cwd, path);
    errdefer p.deinit(gpa);
    const store = try gpa.create(io_mod.MediaStore);
    store.* = io_mod.MediaStore.init(gpa, fio);
    const missing = io_mod.project_file.loadMedia(gpa, fio, cwd, path, &p, store) catch |e| {
        store.deinit();
        gpa.destroy(store);
        return e;
    };
    p.sample_rate = app.sample_rate;
    try install(p, store, path);
    if (missing > 0) app.say(.warn, "Opened {s} ({d} media file(s) missing)", .{ std.fs.path.basename(path), missing }) else app.say(.info, "Opened {s}", .{std.fs.path.basename(path)});
}

var tmp_path: [512]u8 = undefined;
fn joinTmp(a: []const u8, b: []const u8) ![]const u8 {
    return std.fmt.bufPrint(&tmp_path, "{s}/{s}", .{ a, b });
}

fn openAls(path: []const u8) !void {
    const fio = app.fs.io();
    var fb: [300]u8 = undefined;
    const folder = try std.fmt.bufPrint(&fb, "/projects/{s}.3daw", .{std.fs.path.stem(path)});
    app.fs.clear(folder[1..]);
    var abs: [600]u8 = undefined;
    const apath = if (path.len > 0 and path[0] == '/') path else try std.fmt.bufPrint(&abs, "/{s}", .{path});
    var r = try io_mod.als.importAls(gpa, fio, apath, folder);
    errdefer r.project.deinit(gpa);
    defer r.report.deinit();
    const store = try gpa.create(io_mod.MediaStore);
    store.* = io_mod.MediaStore.init(gpa, fio);
    const missing = io_mod.project_file.loadMedia(gpa, fio, std.Io.Dir.cwd(), folder, &r.project, store) catch |e| {
        store.deinit();
        gpa.destroy(store);
        return e;
    };
    r.project.sample_rate = app.sample_rate;
    const p = r.project;
    r.project = .{};
    try install(p, store, folder);
    if (missing > 0)
        app.say(.warn, "Imported {s}: {d} sample(s) not found (pick the set's folder to include its Samples)", .{ std.fs.path.basename(path), missing })
    else
        app.say(.info, "Imported {s}", .{std.fs.path.basename(path)});
}

/// Save: the project folder (project.json + media/) as `<name>.3daw.zip`, handed to the page as
/// a download. Unzipped, it is a folder the desktop app opens.
export fn web_save() u32 {
    if (!ready) return 0;
    save() catch |e| {
        app.say(.err, "Save failed: {t}", .{e});
        return 0;
    };
    return 1;
}

fn save() !void {
    const fio = app.fs.io();
    const folder = app.folderPath();
    try io_mod.project_file.save(gpa, fio, std.Io.Dir.cwd(), folder, &app.project);
    const data = try zip.write(gpa, &app.fs, if (folder[0] == '/') folder[1..] else folder);
    var nb: [128]u8 = undefined;
    setDownload(try std.fmt.bufPrint(&nb, "{s}.zip", .{std.fs.path.basename(folder)}), "application/zip", data);
    app.say(.info, "Saved {s}.zip ({d} KB)", .{ std.fs.path.basename(folder), data.len / 1024 });
}

/// Export: the arrangement mixed offline (same renderer as the desktop's render_offline) as a
/// 24-bit WAV download.
export fn web_export_wav() u32 {
    if (!ready) return 0;
    exportWav() catch |e| {
        app.say(.err, "Export failed: {t}", .{e});
        return 0;
    };
    return 1;
}

fn exportWav() !void {
    const o = try engine.Offline.prepare(gpa, &app.project, app.media, null);
    defer o.destroy();
    const ch = try o.render(.{}, null);
    defer gpa.free(ch[0]);
    defer gpa.free(ch[1]);
    const data = try io_mod.wav.write(gpa, &.{ ch[0], ch[1] }, @intFromFloat(o.sample_rate), .pcm24);
    var nb: [128]u8 = undefined;
    setDownload(try std.fmt.bufPrint(&nb, "{s}.wav", .{std.fs.path.stem(app.folderPath())}), "audio/wav", data);
    app.say(.info, "Exported {s}.wav ({d:.1} s)", .{ std.fs.path.stem(app.folderPath()), @as(f64, @floatFromInt(ch[0].len)) / o.sample_rate });
}

fn setDownload(name: []const u8, mime: []const u8, data: []u8) void {
    if (app.download.data.len > 0) gpa.free(app.download.data);
    app.download.name_len = @min(name.len, app.download.name.len);
    @memcpy(app.download.name[0..app.download.name_len], name[0..app.download.name_len]);
    app.download.mime_len = @min(mime.len, app.download.mime.len);
    @memcpy(app.download.mime[0..app.download.mime_len], mime[0..app.download.mime_len]);
    app.download.data = data;
}

export fn web_download_ptr() ?[*]const u8 {
    return if (app.download.data.len > 0) app.download.data.ptr else null;
}
export fn web_download_len() usize {
    return app.download.data.len;
}
export fn web_download_name() [*]const u8 {
    return &app.download.name;
}
export fn web_download_name_len() usize {
    return app.download.name_len;
}
export fn web_download_mime() [*]const u8 {
    return &app.download.mime;
}
export fn web_download_mime_len() usize {
    return app.download.mime_len;
}
export fn web_download_done() void {
    if (app.download.data.len > 0) gpa.free(app.download.data);
    app.download.data = &.{};
}

export fn web_clipboard_ptr() [*]const u8 {
    return app.clipboard.items.ptr;
}
export fn web_clipboard_len() usize {
    const n = app.clipboard.items.len;
    return n;
}
export fn web_clipboard_done() void {
    app.clipboard.clearRetainingCapacity();
}

/// A message from the page (desktop-only features, errors) on the status line.
export fn web_say(sev: u32, ptr: [*]const u8, len: usize) void {
    if (!ready) return;
    app.say(@enumFromInt(@min(sev, 2)), "{s}", .{ptr[0..len]});
}

// ------------------------------------------------------------------ draw list getters

export fn web_instances() [*]const u8 {
    return @ptrCast(app.view.drawList().ptr);
}
export fn web_instance_size() u32 {
    return @sizeOf(ui.draw.Instance);
}
export fn web_plot_ptr() [*]const f32 {
    return app.view.plot.slice().ptr;
}
export fn web_plot_len() u32 {
    return @intCast(app.view.plot.slice().len);
}
export fn web_uploads_ptr() [*]const Upload {
    return app.uploads.items.ptr;
}
export fn web_uploads_len() u32 {
    return @intCast(app.uploads.items.len);
}
/// The page copied the queued slices into its GPU buffers (until then they stay queued).
export fn web_uploads_done() void {
    app.uploads.clearRetainingCapacity();
}
export fn web_clear_ptr() [*]const f32 {
    return &app.clear;
}
/// Rainbow / spectrogram ramp rows (uniform), as the desktop's `setRampRows`.
export fn web_ramp_rows_ptr() [*]const f32 {
    const S = struct {
        var rows: [2]f32 = .{ 0, 1 };
    };
    return &S.rows;
}
export fn web_cursor() u32 {
    return @intFromEnum(app.view.cursor());
}
export fn web_atlas_ptr() [*]const u8 {
    return app.atlas.pixels.ptr;
}
export fn web_atlas_w() u32 {
    return ui.text.atlas_w;
}
export fn web_atlas_h() u32 {
    return ui.text.atlas_h;
}
export fn web_ramps_ptr() [*]const u32 {
    return @ptrCast(&app.view.tok.ramps);
}
export fn web_ramp_count() u32 {
    return ui.tokens.ramp_rows;
}
export fn web_wgsl_ptr() [*]const u8 {
    return ui.wgsl.ptr;
}
export fn web_wgsl_len() usize {
    return ui.wgsl.len;
}
export fn web_max_instances() u32 {
    return ui.View.max_instances;
}

/// MCP tree (R8), for the page's debugging / tests (`window.tdaw.tree()`).
var tree_buf: std.ArrayList(u8) = .empty;
export fn web_tree() [*]const u8 {
    tree_buf.clearRetainingCapacity();
    var w: std.Io.Writer.Allocating = .init(gpa);
    app.view.writeTree(&w.writer, &app.project, .{}) catch {};
    tree_buf = w.toArrayList();
    return tree_buf.items.ptr;
}
export fn web_tree_len() usize {
    return tree_buf.items.len;
}

// ------------------------------------------------------------------ audio thread (AudioWorklet)

/// Per-thread stack + TLS for the worklet's instance, allocated by the page's instance (the
/// worklet never allocates).
const thread_stack = 1 << 20;
export fn web_thread_alloc() ?[*]u8 {
    const tls_size = asm volatile (
        \\ .globaltype __tls_size, i32, immutable
        \\ global.get __tls_size
        \\ local.set %[ret]
        : [ret] "=r" (-> u32),
    );
    const m = gpa.alignedAlloc(u8, .@"16", thread_stack + std.mem.alignForward(usize, tls_size, 16) + 16) catch return null;
    return m.ptr;
}

extern fn __wasm_init_tls(memory: [*]u8) void;

/// First call in the worklet's instance: its own stack (top of the block) and TLS (after it).
export fn web_thread_init(block: [*]u8) callconv(.c) void {
    asm volatile (
        \\ local.get %[ptr]
        \\ global.set __stack_pointer
        :
        : [ptr] "r" (block + thread_stack),
    );
    __wasm_init_tls(block + thread_stack + 16);
}

var audio_out: [2][engine.engine.max_block]f32 align(16) = undefined;
export fn web_audio_out(ch: u32) [*]f32 {
    return &audio_out[@min(ch, 1)];
}

/// Live input (getUserMedia → the worklet's input): the worklet copies each quantum here.
var audio_in: [2][engine.engine.max_block]f32 align(16) = @splat(@splat(0));
export fn web_audio_in(ch: u32) [*]f32 {
    return &audio_in[@min(ch, 1)];
}
/// Monitoring gain, set by the page's thread each frame (an armed audio track and the page's
/// Monitor switch); the audio thread only reads it.
var monitor_gain: std.atomic.Value(u32) = .init(0);

/// AudioWorkletProcessor.process: one render quantum (128 frames) into `web_audio_out`, with
/// `nin` live input channels in `web_audio_in` (track inputs 0, 1; recorded by armed tracks).
export fn web_audio_process(frames: u32, nin: u32) void {
    if (!ready) {
        @memset(&audio_out[0], 0);
        @memset(&audio_out[1], 0);
        return;
    }
    const n = @min(frames, engine.engine.max_block);
    var ins: [2][]const f32 = .{ audio_in[0][0..n], audio_in[1][0..n] };
    if (nin == 1) ins[1] = audio_in[0][0..n];
    app.eng.processCycle(ins[0..@min(nin, 2)], audio_out[0][0..n], audio_out[1][0..n]);
    const g: f32 = @bitCast(monitor_gain.load(.monotonic));
    if (g > 0 and nin > 0) for (0..n) |i| {
        audio_out[0][i] += ins[0][i] * g;
        audio_out[1][i] += ins[1][i] * g;
    };
}

export fn web_sample_rate() f64 {
    return if (ready) app.sample_rate else 0;
}

/// Desktop-only features, as one line for the page's menu.
export fn web_desktop_only() [*]const u8 {
    return desktop_only_text.ptr;
}
export fn web_desktop_only_len() usize {
    return desktop_only_text.len;
}
const desktop_only_text = "Desktop-only in this build: VST3 / AU / CLAP plugins and the plugin sandbox, the MCP port (Claude control), collaboration, online sounds. Recording uses the browser's audio input; MIDI uses Web MIDI.";

/// Debug: engine snapshot as "playing,playhead_tick,revision,swaps".
var dbg_buf: [128]u8 = undefined;
export fn web_debug() [*]const u8 {
    const st = app.eng.snapshot();
    const t = std.fmt.bufPrint(&dbg_buf, "{},{d},{d},{d},rec={},rec_err={d},rec_drop={d},take_err={d}\x00", .{ st.playing, st.playhead, st.revision, st.graph_swaps, st.recording, st.rec_errors, st.rec_dropped_frames, app.take_errors }) catch "";
    _ = t;
    return &dbg_buf;
}

// ------------------------------------------------------------------ ⌘K (web)
// The desktop's provider (src/app/palette.zig) is tied to the desktop app (sounds, plugins,
// paths). This one offers what the web build has: native devices, actions, tracks.

const PalAction = enum(u32) { play = 1, stop, toggle_loop, undo, redo, add_track, save, export_wav, open, open_folder, toggle_look, set_tempo };
const pal_actions = [_]struct { PalAction, []const u8, []const u8 }{
    .{ .play, "Play", "Space" },
    .{ .stop, "Stop", "" },
    .{ .toggle_loop, "Toggle loop", "Cmd+L" },
    .{ .undo, "Undo", "Cmd+Z" },
    .{ .redo, "Redo", "Cmd+Shift+Z" },
    .{ .add_track, "Add track", "Cmd+T" },
    .{ .save, "Save (download .3daw.zip)", "Cmd+S" },
    .{ .export_wav, "Export WAV (download)", "Cmd+Shift+E" },
    .{ .open, "Open… (.3daw zip, .als, audio)", "Cmd+O" },
    .{ .open_folder, "Open folder… (.3daw or Ableton set)", "" },
    .{ .toggle_look, "Toggle look (Classic / Console)", "" },
    .{ .set_tempo, "Tempo <bpm>", "e.g. tempo 128" },
};
const pal_devices = [_]struct { core.project.DeviceKind, []const u8, []const u8 }{
    .{ .eq, "EQ", "8-band parametric" },
    .{ .shaper, "Shaper", "curve modules: volume, pan, filter, time, width, drive…" },
    .{ .compressor, "Compressor", "dynamics with sidechain" },
    .{ .delay, "Delay", "tempo-synced, ping-pong" },
    .{ .saturator, "Saturator", "drive, 4 curves, 4x oversampled" },
    .{ .limiter, "Limiter", "brickwall, lookahead" },
    .{ .multiband, "Multiband", "3-band compressor" },
    .{ .tune, "Tune", "hard-tune pitch correction" },
    .{ .reverb, "Reverb", "algorithmic: space, decay EQ, distance, freeze" },
    .{ .scope, "Vectorscope", "goniometer: dots, polar, phosphor" },
    .{ .correlation, "Correlation", "phase correlation meter" },
    .{ .spectrum, "Spectrum", "analyzer + spectrogram" },
    .{ .loudness, "Loudness", "LUFS M/S/I, LRA, true peak" },
    .{ .width, "Stereo Width", "stereo field and balance" },
};
const track_key_base: u64 = 1 << 32;
/// ⌘K "Look: <name>" rows (every theme in design/themes, as on the desktop).
const look_key_base: u64 = 1 << 40;
var pal_looks: [32]ui.look.Name = undefined;
var n_pal_looks: usize = 0;

fn palScore(q: []const u8, title: []const u8) ?f32 {
    if (q.len == 0) return 0.1;
    var words = std.mem.tokenizeScalar(u8, q, ' ');
    var score: f32 = 0;
    while (words.next()) |w| {
        if (std.ascii.startsWithIgnoreCase(title, w)) score += 2 else if (std.ascii.indexOfIgnoreCase(title, w) != null) score += 1 else return null;
    }
    return score;
}

fn palQuery(_: ?*anyopaque, text: []const u8, scope: T.PaletteScope, sink: *const T.PaletteSink) void {
    if (scope == .all or scope == .actions) for (pal_actions) |a| {
        const words = if (a[0] == .set_tempo and std.ascii.startsWithIgnoreCase(text, "tempo")) "tempo" else text;
        if (palScore(words, a[1])) |sc| sink.add(.{ .section = .action, .key = @intFromEnum(a[0]), .title = a[1], .detail = a[2], .score = sc });
    };
    if (scope == .all or scope == .actions) {
        var buf: [32]ui.theme.Store.Entry = undefined;
        var tb: [80]u8 = undefined;
        n_pal_looks = 0;
        for (app.themes.list(&buf)) |e| {
            const title = std.fmt.bufPrint(&tb, "Look: {s}", .{e.name.slice()}) catch continue;
            const sc = palScore(text, title) orelse continue;
            pal_looks[n_pal_looks] = e.id;
            const current = std.mem.eql(u8, e.id.slice(), app.view.tok.look.id.slice());
            sink.add(.{ .section = .action, .key = look_key_base + n_pal_looks, .title = title, .detail = if (current) "current look" else "switch the whole UI", .score = sc });
            n_pal_looks += 1;
            if (n_pal_looks == pal_looks.len) break;
        }
    }
    if (scope == .all or scope == .devices) for (pal_devices) |d| {
        if (palScore(text, d[1])) |sc| sink.add(.{ .section = .device, .key = @intFromEnum(d[0]) + 1, .title = d[1], .detail = d[2], .score = sc + 0.5 });
    };
    if (scope == .all or scope == .tracks) for (app.project.tracks.items) |*t| {
        if (palScore(text, t.name.slice())) |sc| sink.add(.{ .section = .track, .key = track_key_base + t.id, .title = t.name.slice(), .score = sc });
    };
    if (scope == .devices) sink.add(.{ .section = .plugin, .key = 0, .title = "VST3 / AU / CLAP plugins", .detail = "desktop app only", .score = 0 });
}

var pal_rev: u64 = 1;
fn palRevision(_: ?*anyopaque) u64 {
    return pal_rev;
}

/// What the page should do next (Open… needs a user-gesture file picker): 1 open, 2 open folder.
var page_action: u32 = 0;
export fn web_take_page_action() u32 {
    const a = page_action;
    page_action = 0;
    return a;
}

fn palRun(sec: T.PaletteSection, key: u64, track: ?core.Id) anyerror!void {
    switch (sec) {
        .device => {
            const kind: core.project.DeviceKind = @enumFromInt(key - 1);
            const t = track orelse app.view.sel_track orelse if (app.project.tracks.items.len > 0) app.project.tracks.items[0].id else (try app.history.do(gpa, &app.project, .{ .add_track = .{ .name = core.Name.from("Track 1") } }, 0)).created;
            _ = try app.history.do(gpa, &app.project, .{ .add_device = .{ .track = t, .kind = kind } }, 0);
            app.view.sel_track = t;
        },
        .track => _ = app.view.revealTrack(&app.project, @intCast(key - track_key_base)),
        .action => if (key >= look_key_base and key < look_key_base + n_pal_looks) {
            try handle(.{ .set_look = .{ .id = pal_looks[@intCast(key - look_key_base)].slice() } });
        } else switch (@as(PalAction, @enumFromInt(key))) {
            .play => try app.eng.transport(.play),
            .stop => try app.eng.transport(.stop),
            .toggle_loop => try transport(.toggle_loop),
            .undo => _ = try app.history.undo(gpa, &app.project),
            .redo => _ = try app.history.redo(gpa, &app.project),
            .add_track => {
                var nb: [32]u8 = undefined;
                const name = std.fmt.bufPrint(&nb, "Track {d}", .{app.project.tracks.items.len + 1}) catch "Track";
                _ = try app.history.do(gpa, &app.project, .{ .add_track = .{ .name = core.Name.from(name) } }, 0);
            },
            .save => _ = web_save(),
            .export_wav => _ = web_export_wav(),
            .open => page_action = 1,
            .open_folder => page_action = 2,
            .toggle_look => try handle(.toggle_theme),
            .set_tempo => {
                const q = app.view.pal.query();
                var it = std.mem.tokenizeAny(u8, q, " \t");
                while (it.next()) |w| if (std.fmt.parseFloat(f64, w)) |bpm| {
                    _ = try app.history.do(gpa, &app.project, .{ .set_tempo = .{ .bpm = std.math.clamp(bpm, 20, 999) } }, 0);
                    return;
                } else |_| {};
                app.say(.info, "Type the tempo after the word: tempo 128", .{});
            },
        },
        .plugin => app.say(.warn, "Plugins (VST3, AU, CLAP) {s}", .{desktop_only}),
        else => {},
    }
}

// ------------------------------------------------------------------ autosave (IndexedDB, page)
// The page asks every few seconds; when the project changed, it is saved into its MemFs folder
// (the same project.json + media/ as Save) and the page copies the changed files to IndexedDB.

var saved_rev: ?u64 = null;
var autosave_list: std.ArrayList(u8) = .empty;

/// 1 when the project was written to its folder now (then `web_autosave_files` lists it).
export fn web_autosave() u32 {
    if (!ready) return 0;
    if (saved_rev) |r| if (r == app.project.revision) return 0;
    if (app.project.tracks.items.len == 0 and app.project.media.items.len == 0) return 0; // nothing worth keeping
    io_mod.project_file.save(gpa, app.fs.io(), std.Io.Dir.cwd(), app.folderPath(), &app.project) catch |e| {
        std.log.warn("autosave: {t}", .{e});
        return 0;
    };
    saved_rev = app.project.revision;
    return 1;
}

/// "path\tsize\n" for every file of the project folder (paths without the leading '/').
export fn web_autosave_files() [*]const u8 {
    autosave_list.clearRetainingCapacity();
    const f = app.folderPath();
    const folder = if (f.len > 0 and f[0] == '/') f[1..] else f;
    var it = app.fs.files.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (!(std.mem.startsWith(u8, k, folder) and k.len > folder.len and k[folder.len] == '/')) continue;
        autosave_list.print(gpa, "{s}\t{d}\n", .{ k, e.value_ptr.items.len }) catch {};
    }
    return autosave_list.items.ptr;
}
export fn web_autosave_files_len() usize {
    return autosave_list.items.len;
}

/// A file of the MemFs, for the page to copy out (null when missing).
export fn web_fs_get(path: [*]const u8, len: usize) ?[*]const u8 {
    const d = app.fs.get(path[0..len]) orelse return null;
    return d.ptr;
}
export fn web_fs_size(path: [*]const u8, len: usize) usize {
    const d = app.fs.get(path[0..len]) orelse return 0;
    return d.len;
}

/// The project folder (MemFs path) and display name, for the Recent list.
export fn web_folder() [*]const u8 {
    return app.folderPath().ptr;
}
export fn web_folder_len() usize {
    return app.folder_len;
}
export fn web_revision() u64 {
    return if (ready) app.project.revision else 0;
}

// ------------------------------------------------------------------ Session view (D75)
// The desktop's src/app/session_ctl.zig, minus MCP/collab: launching is a transport action the
// worklet engine runs on the song-time grid (quantised, sample-accurate); captures and recorded
// slot clips are commands, so they undo like any edit.

const SS = P.session;
const SessOpen = struct { track: core.Id, clip: core.Id, pos: i64, lpos: i64 };
const SlotRec = struct { track: core.Id, scene: core.Id, start: core.Tick, stop: ?core.Tick = null, ended: bool = false };
var sess: struct {
    capture: bool = false,
    open: std.ArrayList(SessOpen) = .empty,
    spans: std.ArrayList(SS.cmd.Span) = .empty,
    rec: ?SlotRec = null,
} = .{};

fn sessCmd(c: engine.SessionCmd) !void {
    try app.eng.transport(.{ .session = c });
}

fn nextLine(t: core.Tick) core.Tick {
    const p = &app.project;
    return SS.quantStart(t, SS.quantTicks(SS.resolve(.global, p.launch_quant), p.beats_per_bar));
}

fn sessionRequest(r: T.SessionReq) !void {
    const p = &app.project;
    try publish(false); // a slot clip added this frame must be in the playing graph first
    switch (r) {
        .launch => |l| {
            const slot = SS.slotOf(p, l.clip) orelse return error.NotFound;
            const track = p.tracks.items[slot.track].id;
            if (sess.rec) |x| if (x.track == track and !l.release) try finishSlotRecording();
            try sessCmd(.{ .launch = .{ .track = track, .clip = l.clip, .release = l.release } });
        },
        .stop_track => |track| {
            _ = p.trackIndex(track) orelse return error.NotFound;
            try sessCmd(.{ .launch = .{ .track = track, .clip = 0 } });
        },
        .scene => |scene| {
            const si = SS.sceneIndex(p, scene) orelse return error.NotFound;
            try sessCmd(.{ .scene = @intCast(si) });
        },
        .stop_all => try sessCmd(.stop_all),
        .back_to_arrangement => try sessCmd(.back_to_arrangement),
        .capture => |on| {
            if (!on and sess.capture) {
                const st = app.eng.snapshot();
                for (sess.open.items) |o| try closeSpan(o, st.playhead_sample);
                sess.open.clearRetainingCapacity();
                try flushSpans();
            }
            sess.capture = on;
            app.say(.info, "Session capture {s}", .{if (on) "on: launches are written into the arrangement" else "off"});
        },
        .slot_record => |x| try slotRecord(x.track, x.scene),
    }
}

fn slotRecord(track: core.Id, scene: core.Id) !void {
    const p = &app.project;
    if (sess.rec) |r| {
        if (r.track == track and r.scene == scene) return finishSlotRecording();
        return error.BadValue; // one slot at a time
    }
    const ti = p.trackIndex(track) orelse return error.NotFound;
    _ = SS.sceneIndex(p, scene) orelse return error.NotFound;
    if (p.tracks.items[ti].role != .normal) return error.BadValue;
    if (SS.slotClip(p, ti, scene) != null) return error.BadValue; // slot taken
    if (!p.tracks.items[ti].arm) _ = try app.history.do(gpa, &app.project, .{ .set_track_arm = .{ .track = track, .on = true } }, 0);
    try publish(false);
    page_action = 3; // connect the input (microphone permission) if it is not yet
    const st = app.eng.snapshot();
    const start = if (st.playing) nextLine(st.playhead) else st.playhead;
    if (!st.recording) try app.eng.transport(.record);
    sess.rec = .{ .track = track, .scene = scene, .start = start };
    app.say(.info, "Recording into the slot", .{});
}

fn finishSlotRecording() !void {
    const r = &(sess.rec orelse return);
    if (r.stop != null) return;
    const st = app.eng.snapshot();
    r.stop = @max(nextLine(st.playhead + 1), r.start + 1);
}

fn sessionPoll() void {
    var evs: [128]engine.SessEvent = undefined;
    while (true) {
        const n = app.eng.drainSession(&evs);
        for (evs[0..n]) |ev| sessEvent(ev) catch |e| std.log.err("session capture: {t}", .{e});
        if (n < evs.len) break;
    }
    flushSpans() catch |e| std.log.err("session capture not written: {t}", .{e});
    if (sess.rec) |*r| if (r.stop) |stop| if (!r.ended) {
        const st = app.eng.snapshot();
        if (!st.recording) {
            r.ended = true;
        } else if (st.playhead >= stop) {
            app.eng.transport(.rec_off) catch return;
            r.ended = true;
        }
    };
}

fn sessEvent(ev: engine.SessEvent) !void {
    if (!sess.capture) return;
    var i: usize = 0;
    while (i < sess.open.items.len) {
        if (sess.open.items[i].track == ev.track) {
            try closeSpan(sess.open.items[i], ev.pos);
            _ = sess.open.swapRemove(i);
        } else i += 1;
    }
    if (ev.clip != 0) try sess.open.append(gpa, .{ .track = ev.track, .clip = ev.clip, .pos = ev.pos, .lpos = ev.lpos });
}

fn sampleTick(x: i64) core.Tick {
    return core.time.sampleToTick(@floatFromInt(x), app.project.tempo_bpm, app.sample_rate);
}

fn closeSpan(o: SessOpen, end_pos: i64) !void {
    const start = sampleTick(o.pos);
    const len = sampleTick(end_pos) - start;
    if (len <= 0 or SS.slotOf(&app.project, o.clip) == null) return;
    try sess.spans.append(gpa, .{ .clip = o.clip, .start = start, .length = len, .phase = sampleTick(o.lpos) });
}

fn flushSpans() !void {
    if (sess.spans.items.len == 0) return;
    defer sess.spans.clearRetainingCapacity();
    _ = try app.history.do(gpa, &app.project, .{ .capture_session = .{ .spans = sess.spans.items } }, 0);
    app.say(.info, "Captured {d} session clip(s) into the arrangement", .{sess.spans.items.len});
}

/// A finished audio take on the recording slot's track → that slot's clip, trimmed to the lines.
fn slotTake(cmd: *P.Command) bool {
    const r = sess.rec orelse return false;
    if (cmd.* != .add_clip or cmd.add_clip.track != r.track) return false;
    const ac = cmd.add_clip;
    const p = &app.project;
    const m = p.findMedia(ac.media) orelse return false;
    const stop = r.stop orelse ac.start + ac.length;
    const len = @min(stop, ac.start + ac.length) - r.start;
    if (len <= 0 or r.start < ac.start) {
        sess.rec = null;
        return false; // too short: keep it as an arrangement clip
    }
    const frames: u64 = @intFromFloat(@round(core.time.tickToSample(r.start - ac.start, p.tempo_bpm, m.sample_rate)));
    cmd.* = .{ .add_session_clip = .{ .track = r.track, .scene = r.scene, .media = ac.media, .offset = frames, .length = len, .name = ac.name } };
    return true;
}

fn slotMidiTake(t: anytype) bool {
    const r = sess.rec orelse return false;
    if (t.track != r.track) return false;
    sess.rec = null;
    const stop = r.stop orelse t.end;
    const len = @min(stop, t.end) - r.start;
    if (len <= 0) return false;
    const group = 0x534c_4f54_0000_0000 | (app.project.revision & 0xffff_ffff);
    const c = app.history.do(gpa, &app.project, .{ .add_session_clip = .{ .track = r.track, .scene = r.scene, .length = len, .name = core.Name.from("Recorded") } }, group) catch |e| {
        std.log.err("recorded slot clip not added: {t}", .{e});
        return false;
    };
    var notes: usize = 0;
    for (t.notes) |n| {
        const tick = n.tick + (t.start - r.start);
        if (tick < 0 or tick >= len) continue;
        _ = app.history.do(gpa, &app.project, .{ .add_note = .{ .clip = c.created, .tick = tick, .length = n.length, .key = n.key, .velocity = @max(n.velocity, 1.0 / 127.0) } }, group) catch continue;
        notes += 1;
    }
    launchRecorded(r.track, c.created);
    app.say(.info, "Recorded {d} note(s) into the slot", .{notes});
    return true;
}

/// The slot clip just recorded plays on (at its quantisation).
fn launchRecorded(track: core.Id, clip: core.Id) void {
    sess.rec = null;
    publish(true) catch {};
    sessCmd(.{ .launch = .{ .track = track, .clip = clip } }) catch {};
    app.say(.info, "Recorded into the slot", .{});
}
