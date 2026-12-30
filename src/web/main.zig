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
const appcore = @import("appcore");
const history_web = @import("history_web.zig");
const render_web = @import("render_web.zig");
const missing_web = @import("missing_web.zig");

const gpa = @import("alloc.zig").allocator;
const T = ui.types;

// ------------------------------------------------------------------ platform imports (3daw.js)

extern "env" fn web_panic(ptr: [*]const u8, len: usize) void;
extern "env" fn web_log(level: u32, ptr: [*]const u8, len: usize) void;
extern "env" fn web_now_ms() f64;
/// Wall-clock ms (Date.now): History node and milestone times (the History panel shows them).
extern "env" fn web_wall_ms() f64;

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
    retiring: std.ArrayList(Retired) = .empty,
    // summaries → GPU (the page owns the GPU buffers; it copies these each frame)
    sums: std.AutoHashMapUnmanaged(core.MediaId, io_mod.summary.Summary) = .empty,
    media_gpu: std.AutoHashMapUnmanaged(core.MediaId, ui.view.MediaGpu) = .empty,
    next_slice: usize = 0,
    uploads: std.ArrayList(Upload) = .empty,
    msg: [256]u8 = undefined,
    msg_len: usize = 0,
    msg_sev: T.Severity = .info,
    download: Download = .{},
    clipboard: std.ArrayList(u8) = .empty,
    clear: [4]f32 = .{ 0, 0, 0, 1 },
    theme_gen: u32 = 0,
    open_seq: u32 = 0,
    reqs_buf: std.ArrayList(T.Request) = .empty,
    /// The shared app core (src/appcore): request switch, status, automation recording, takes,
    /// Session view, EQ controller. This file is the browser shell around it.
    core: appcore.Core = undefined,
    midi_ring: engine.midi.Ring = .{},
    midi_parsers: [16]engine.coremidi.Parser = @splat(.{}),
    midi_ids: [16]u16 = @splat(0),
    take_errors: u32 = 0,
    /// Monitoring: the worklet mixes live input into the output while this is set (an armed
    /// audio track and the page's Monitor switch), read on the audio thread.
    page_monitor: bool = false,
    /// D120 missing media (missing_web.zig).
    miss: missing_web.State = undefined,
    /// D111 render dialog job (render_web.zig).
    rjob: ?*render_web.Job = null,
    /// R: source media ⇄ reversed media (re-reversing reuses the original, as on the desktop).
    rev_pairs: std.AutoHashMapUnmanaged(core.MediaId, core.MediaId) = .empty,
    /// D116: the revision of the untouched starter project (not autosaved until edited).
    starter_rev: ?u64 = null,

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

fn wallMs() i64 {
    return @intFromFloat(web_wall_ms());
}

fn nowNs() i96 {
    return @intFromFloat(web_now_ms() * 1e6);
}

/// `clock_gettime_nsec_np` (src/ui uses it for hot reload and timing): JS implements it with
/// performance.now in both instances.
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
    history_web.installVfs(&app.fs); // R27: the history folder lives in the MemFs here
    app.history.clock = wallMs;
    app.miss = missing_web.State.init(gpa);
    const fio = app.fs.io();
    app.setFolder("/projects/Untitled.3daw");
    app.project.sample_rate = sample_rate;
    // D116: a new file starts with one MIDI and one audio track (then Main), as the app does
    try core.project.addStarterTracks(&app.project, gpa);
    app.starter_rev = app.project.revision;
    app.media = try gpa.create(io_mod.MediaStore);
    app.media.* = io_mod.MediaStore.init(gpa, fio);
    app.eng = try engine.Engine.create(gpa, .{ .io = fio, .device = .none, .sample_rate = sample_rate, .buffer_frames = 128 });
    const tok = app.themes.load("classic") catch |e| blk: {
        std.log.warn("theme 'classic' did not load ({t}): {s}; built-in defaults", .{ e, app.themes.lastError() });
        break :blk ui.tokens.defaults();
    };
    app.atlas = try ui.text.Atlas.initBytes(gpa, reg, med, .{ tok.font_sm, tok.font_xs, tok.font_micro, tok.font_xl }, scale);
    app.view = try ui.View.init(gpa, tok);
    app.view.plook.loader = ui.panel_looks.storeLoader(&app.themes); // D196
    app.view.resize(w, h, scale);
    app.view.glyphs = app.atlas.glyphs();
    app.view.media = .{ .ctx = app, .get = lookup };
    app.core = appcore.Core.init(gpa, fio, &app.project, &app.history, &app.media, app.eng, .{ .ctx = app, .vt = &web_vt });
    app.view.response = .{ .call = appcore.Core.eqResponse };
    app.view.shape_eval = .{ .call = appcore.Core.shapeEval };
    app.view.shaper_scope = .{ .ctx = &app.core, .read = appcore.Core.shaperScope };
    app.view.station_live = .{ .ctx = &app.core, .available = appcore.Core.station_available, .read = appcore.Core.stationLive };
    app.view.palette_provider = .{ .query_scoped = palQuery, .revision = palRevision };
    app.view.eq_provider = app.core.eqc.provider();
    app.view.tune_provider = app.core.tunec.provider();
    app.view.param_info = app.core.paramInfo();
    app.eng.setMidiInput(&app.midi_ring);
    app.eng.setProjectDir(std.Io.Dir.cwd(), app.folderPath()) catch |e| std.log.warn("recording folder: {t}", .{e});
    // D27 workspaces: the shipped presets (design/presets, found through its .index) become
    // tabs, and tabs/sizes saved under prefs/ live in localStorage. Before this only the
    // built-in 3DAW Default existed on the web (polish pass).
    ui.view.av.startup(&app.view, "design/presets", "prefs");
    setClear();
    try app.eng.transport(.{ .set_loop = app.core.loop });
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
    if (glass_demo) return @intCast(glassDemo() catch app.view.drawList().len);
    return @intCast(app.view.drawList().len);
}

// ---- R22 Liquid Glass demo (tdaw.glassDemo(true) in the console): a glass panel, a toggle that
// clicks itself every 1.5 s and a held slider bubble on top of the UI, to see the web path.
var glass_demo = false;
var demo_list: std.ArrayList(ui.draw.Instance) = .empty;
var demo_toggle: ui.glass.Toggle = .{};
var demo_slider: ui.glass.Slider = .{ .value = 0.35, .pressed = true };
var demo_t: f64 = 0;
var demo_last_ms: f64 = 0;

export fn web_glass_demo(on: u32) void {
    glass_demo = on != 0;
}

fn glassDemo() !usize {
    const now = web_now_ms();
    const dt: f32 = if (demo_last_ms == 0) 1.0 / 60.0 else @floatCast(@min(0.1, (now - demo_last_ms) / 1000));
    demo_last_ms = now;
    demo_t += dt;
    // a click every 1.5 s: press, release 100 ms later
    const phase = @mod(demo_t, 1.5);
    if (phase < 0.1 and !demo_toggle.pressed and phase > 0.0) demo_toggle.press();
    if (phase >= 0.1 and demo_toggle.pressed) demo_toggle.release();
    demo_toggle.update(dt);
    demo_slider.value = 0.35 + 0.25 * @as(f32, @floatCast(@sin(demo_t * 0.8)));
    demo_slider.update(dt);
    const s = app.view.scale;
    const vw = app.view.w;
    const vh = app.view.h;
    demo_list.clearRetainingCapacity();
    try demo_list.appendSlice(gpa, app.view.drawList());
    try ui.glass.shape(&demo_list, gpa, .{ .x = vw / 2 - 160, .y = vh / 2 - 70, .w = 320, .h = 140, .radius = 70 }, s);
    try demo_toggle.emit(&demo_list, gpa, vw / 2 - 32, vh / 2 + 110, .{ .accent = ui.tokens.rgba(0, 122, 255, 255) }, s);
    try demo_slider.emit(&demo_list, gpa, vw / 2 - 150, vh / 2 + 170, 300, ui.tokens.rgba(0, 122, 255, 255), s);
    return demo_list.items.len;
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
    var status = app.core.status(app.msg[0..app.msg_len], app.msg_sev);
    if (app.rjob) |j| status.job = .{ .kind = "render", .progress = j.progress() };
    syncMissing();
    app.view.hist.graph = app.core.historyGraph(); // R27 H3
    app.view.hist.cmp = app.core.historyCompare(); // R27 H4 (A/B audio: desktop only)
    app.view.hist.plan = app.core.historyPlan();
    const reqs = app.view.update(&app.project, status, .{});
    // copy: handling may re-enter the view (theme switch, open)
    app.reqs_buf.clearRetainingCapacity();
    try app.reqs_buf.appendSlice(gpa, reqs);
    for (app.reqs_buf.items) |r| {
        std.log.debug("request {t}", .{r});
        app.core.handle(r) catch |e| std.log.warn("request {t} rejected: {t}", .{ r, e });
    }
    stepJob();
    stepRender();
    publish(false) catch |e| std.log.err("engine publish failed: {t}", .{e});
    app.eng.collect();
}

// ------------------------------------------------------------------ app core host (src/appcore)
// The browser side of `appcore.Host`: local undo history, the page's status line, files in the
// MemFs, the web ⌘K, and "desktop-only" answers for plugins, collaboration and previews.

const desktop_only = "is desktop-only: get the 3DAW app for plugins, sharing and the MCP port";

const web_vt: appcore.Host.VTable = .{
    .apply = hostApply,
    .applyGrouped = hostApplyGrouped,
    .history = hostHistory,
    .publish = hostPublish,
    .say = hostSay,
    .now = hostNow,
    .takeMedia = hostTakeMedia,
    .takeError = hostTakeError,
    .pluginDesc = hostPluginDesc,
    .pluginText = hostPluginText,
    .pluginValue = hostPluginValue,
    .import = hostImport,
    .instSample = hostInstSample,
    .paletteRun = hostPaletteRun,
    .preview = hostPreview,
    .plugin = hostPlugin,
    .collab = hostCollab,
    .copyText = hostCopyText,
    .look = hostLook,
    .record = hostRecord,
    .devtools = hostDevtools,
    .reverse = hostReverse,
    .consolidate = hostConsolidate,
};

/// D173: joining audio needs an offline render; the browser build joins MIDI only for now.
fn hostConsolidate(_: *anyopaque, tracks: []const core.Id, range: core.arrange.Range) anyerror!void {
    _ = tracks;
    _ = range;
    app.say(.warn, "Consolidate: audio clips are joined in the desktop app (the browser joins MIDI clips)", .{});
}

fn hostApply(_: *anyopaque, c: core.Command, coalesce: u64) anyerror!core.project.Applied {
    return app.history.do(gpa, &app.project, c, coalesce);
}
fn hostApplyGrouped(_: *anyopaque, c: core.Command, group: u64, sync: bool) anyerror!core.project.Applied {
    const r = try app.history.do(gpa, &app.project, c, group);
    if (sync) try publish(false);
    return r;
}
fn hostHistory(_: *anyopaque, forward: bool) anyerror!bool {
    return app.core.localHistoryStep(forward);
}
fn hostPublish(_: *anyopaque, force: bool) void {
    publish(force) catch |e| std.log.err("engine publish failed: {t}", .{e});
}
fn hostSay(_: *anyopaque, sev: T.Severity, msg: []const u8) void {
    app.say(sev, "{s}", .{msg});
}
fn hostNow(_: *anyopaque) i96 {
    return nowNs();
}
fn hostTakeMedia(_: *anyopaque, _: *core.MediaId) anyerror!void {}
fn hostTakeError(_: *anyopaque) void {
    app.take_errors += 1;
}
fn hostPluginDesc(_: *anyopaque, _: core.Id, _: u32) ?T.ParamDesc {
    return null;
}
fn hostPluginText(_: *anyopaque, _: core.Id, _: u32, _: f32, _: []u8) ?[]const u8 {
    return null;
}
fn hostPluginValue(_: *anyopaque, _: core.Id, _: u32) ?f32 {
    return null;
}
fn hostInstSample(_: *anyopaque, _: core.Id, _: ?u8, _: ?u8, _: ?u8, _: []const []const u8) anyerror!void {
    app.say(.err, "Samples on instruments need the desktop app", .{});
}
fn hostImport(_: *anyopaque, paths: []const []const u8, track: ?core.Id, at: core.Tick) anyerror!void {
    for (paths) |p| importAt(p, track, at) catch |e| app.say(.err, "Import failed: {s} ({t})", .{ std.fs.path.basename(p), e });
}
fn hostPaletteRun(_: *anyopaque, section: T.PaletteSection, item: u64, track: ?core.Id, _: ?core.Tick) anyerror!void {
    return palRun(section, item, track);
}
fn hostPreview(_: *anyopaque, _: ?u64) anyerror!void {
    app.say(.info, "Sound previews and online sounds are desktop-only for now", .{});
}
fn hostPlugin(_: *anyopaque, r: T.Request) anyerror!void {
    // R27 H3: the History panel works on the local history here too
    if (r == .history) {
        app.core.historyNav(r.history) catch |e| app.say(.warn, "History: {t}", .{e});
        return;
    }
    // D130: the track menu's Freeze Track / Unfreeze Track / Flatten (same as the palette's)
    if (r == .track_render) {
        const x = r.track_render;
        app.view.sel_track = x.track;
        const a: PalAction = switch (x.op) {
            .freeze => .freeze,
            .unfreeze => .unfreeze,
            .flatten => .flatten,
        };
        return palRun(.action, @intFromEnum(a), x.track);
    }
    switch (r) {
        .render_dialog => |rd| return renderDialog(rd),
        .file_action => |fa| switch (fa) {
            // the browser keeps one working copy (autosaved); Save hands it out as a download
            .save, .save_as => _ = web_save(),
            .open => page_action = 1,
            .new, .save_copy, .export_als, .import_dawproject, .export_dawproject => app.say(.info, "New, Save a Copy and Import/Export .als/.dawproject are in the desktop app (the browser keeps one working copy)", .{}),
        },
        .missing_media => |x| return missingRequest(x),
        .drag_peek => {}, // D188: the outline shows one bar and the name (no files to read here)
        .slot_drop => app.say(.info, "Dropping a sample on a Session slot is in the desktop app for now", .{}),
        .recovery => app.view.dialog = .none, // the page restores the last project itself (D119)
        .pattern_file => |x| return patternFile(x),
        .browser_add_folder => app.say(.info, "Places folders need the desktop app (the browser cannot index a folder); drop files or use Open folder…", .{}),
        .inst_preset, .rack_pick, .rack_item => app.say(.warn, "Instrument presets and the Sampler Rack's file picks are desktop-only for now", .{}),
        .sonify_helix => app.say(.info, "Helix ATG Sonifier is available in the desktop app", .{}),
        else => app.say(.warn, "Plugins (VST3, AU, CLAP) and the sandbox {s}", .{desktop_only}),
    }
}
fn hostCollab(_: *anyopaque, _: T.Request) anyerror!void {
    app.say(.warn, "Collaboration {s}", .{desktop_only});
}
fn hostCopyText(_: *anyopaque, text: []const u8) void {
    app.clipboard.clearRetainingCapacity();
    app.clipboard.appendSlice(gpa, text) catch {};
}
fn hostLook(_: *anyopaque, id: ?[]const u8) anyerror!void {
    const to: []const u8 = id orelse if (app.view.tok.look.framed()) "classic" else "console";
    const t = try app.themes.load(to);
    app.view.setTokens(t);
    app.say(.info, "Look: {s}", .{app.view.tok.look.name.slice()});
}
/// R / D118 (src/app/reverse_ctl.zig): a reversed copy of each clip's sample becomes project
/// media (`<name>-R.wav`, in the MemFs project folder) and is swapped in, one undo step per clip.
/// Rendered here at once (the desktop uses a thread); reversing twice reuses the original.
fn hostReverse(_: *anyopaque, clips: []const core.Id) anyerror!void {
    var n: usize = 0;
    for (clips) |id| {
        const loc = app.project.findClip(id) orelse continue;
        const c = app.project.tracks.items[loc.track].clips.items[loc.clip];
        const dst = app.rev_pairs.get(c.media) orelse blk: {
            const m = app.project.findMedia(c.media) orelse continue;
            const buf = app.media.get(c.media) orelse continue; // missing file
            const name = try reversedName(m.path.slice());
            defer gpa.free(name);
            const bytes = try reversedWav(buf.channels, buf.sample_rate);
            defer gpa.free(bytes);
            const d = try io_mod.project_file.addMediaWav(gpa, app.fs.io(), std.Io.Dir.cwd(), app.folderPath(), &app.project, app.media, name, bytes);
            try app.rev_pairs.put(gpa, c.media, d);
            try app.rev_pairs.put(gpa, d, c.media);
            break :blk d;
        };
        const m = app.project.findMedia(dst) orelse continue;
        _ = try app.core.reverseClip(id, dst, m.frames);
        n += 1;
    }
    if (n > 0) app.say(.info, "Reversed {d} clip(s)", .{n});
}

/// "media/0003-kick.wav" → "kick-R.wav"; "media/0009-kick-R.wav" → "kick.wav" (reverse_ctl.zig).
fn reversedName(path: []const u8) ![]u8 {
    var base = std.fs.path.basename(path);
    if (base.len > 5 and std.ascii.isDigit(base[0]) and base[4] == '-') base = base[5..];
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |k| base[0..k] else base;
    if (std.mem.endsWith(u8, stem, "-R")) return std.fmt.allocPrint(gpa, "{s}.wav", .{stem[0 .. stem.len - 2]});
    return std.fmt.allocPrint(gpa, "{s}-R.wav", .{stem});
}

fn reversedWav(src: []const []const f32, sr: f64) ![]u8 {
    const ch = try gpa.alloc([]f32, src.len);
    var done: usize = 0;
    defer {
        for (ch[0..done]) |c| gpa.free(c);
        gpa.free(ch);
    }
    while (done < src.len) : (done += 1) {
        ch[done] = try gpa.alloc(f32, src[done].len);
        for (ch[done], 0..) |*x, k| x.* = src[done][src[done].len - 1 - k];
    }
    const cc: []const []const f32 = @ptrCast(ch);
    return io_mod.wav.write(gpa, cc, @intFromFloat(@round(sr)), .f32);
}

/// Developer panels: the web build has no in-process MCP, log file or ticket upload yet.
fn hostDevtools(_: *anyopaque, r: ui.Request) anyerror!void {
    const v = &app.view;
    switch (r) {
        .dt_call => ui.view.devtools.cmdOutput(v, "  not in the web build yet: run tools against the desktop app"),
        .dt_share => |x| ui.view.devtools.shareResult(v, x.panel, false, "Tickets are not in the web build yet (use the desktop app)."),
        .dt_report => ui.view.devtools.report.result(v, false, "Tickets are not in the web build yet (use the desktop app)."),
        .dt_theme, .dt_open_source => {},
        else => {},
    }
}

fn hostRecord(_: *anyopaque) anyerror!void {
    return startRecording();
}

// ------------------------------------------------------------------ media + summaries

fn importAt(path: []const u8, track: ?core.Id, at: core.Tick) !void {
    if (std.ascii.endsWithIgnoreCase(path, ".als")) return openAls(path);
    if (std.ascii.endsWithIgnoreCase(path, ".mid") or std.ascii.endsWithIgnoreCase(path, ".midi")) {
        const r = try app.core.importMidi(path, track, at);
        try publish(true);
        return app.say(.info, "Imported {s}: {d} note(s) on {d} track(s)", .{ std.fs.path.basename(path), r.notes, @max(r.tracks, 1) });
    }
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

// ------------------------------------------------------------------ desktop parity (src/app/app.zig)

const P = core.project;

/// Background work the desktop does on its own threads, run from the page: the recorder's disk
/// writes (into MemFs), finished audio/MIDI takes, automation latch. Called every frame and from
/// a timer while the tab is hidden (rAF stops then), so the record ring never fills.
fn background() void {
    syncMonitor();
    _ = app.eng.recorder.drain();
    app.core.poll();
}

export fn web_tick() void {
    if (!ready) return;
    background();
    stepRender(); // a render keeps going while the tab is hidden (no animation frames then)
    publish(false) catch {};
}

fn startRecording() !void {
    var armed = false;
    for (app.project.tracks.items) |t| armed = armed or t.arm;
    if (!armed) return app.say(.warn, "Arm a track (R) to record: audio from the browser's input, MIDI from Web MIDI", .{});
    page_action = 3; // the page makes sure the microphone stream is connected first
    try app.eng.transport(.record);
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
    history_web.detach();
    app.history.deinit(gpa);
    app.history = .{ .clock = wallMs, .gen = app.history.gen +% 1 };
    app.history.setProjectName(folderStem(folder));
    app.core.loop = .{};
    app.setFolder(folder);
    app.starter_rev = null;
    if (app.rjob) |j| {
        j.destroy();
        app.rjob = null;
        ui.render.finished(&app.view, false);
    }
    app.rev_pairs.clearRetainingCapacity();
    saved_rev = null; // a newly opened / imported project is kept once right away
    var it = app.sums.valueIterator();
    while (it.next()) |s| s.deinit(gpa);
    app.sums.clearRetainingCapacity();
    app.media_gpu.clearRetainingCapacity();
    app.uploads.clearRetainingCapacity();
    app.next_slice = 0;
    app.view.forgetProject();
    app.core.rec.reset();
    app.eng.setProjectDir(std.Io.Dir.cwd(), folder) catch |e| std.log.warn("recording folder: {t}", .{e});
    app.eng.transport(.{ .set_loop = app.core.loop }) catch {};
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
    // R27 / D119: an autosaved (or zipped) project brings its history: undo survives reloads
    const cont = history_web.continueAfterOpen(gpa, &app.history, &app.project, app.folderPath());
    if (missing > 0) {
        app.say(.warn, "Opened {s} ({d} media file(s) missing)", .{ std.fs.path.basename(path), missing });
    } else if (cont) |c| {
        app.say(.info, "Opened {s} with its history ({d} undo step(s))", .{ std.fs.path.basename(path), c.undo });
    } else app.say(.info, "Opened {s}", .{std.fs.path.basename(path)});
    afterOpenMissing();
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
    // the project folder exists even when no sample could be copied (a set opened without its
    // Samples), and project.json is written first, as the desktop's import does
    try io_mod.project_file.save(gpa, fio, std.Io.Dir.cwd(), folder, &r.project);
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
    afterOpenMissing();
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
    missing_web.fingerprintAll(&app.fs, folder, &app.project); // D120
    try io_mod.project_file.save(gpa, fio, std.Io.Dir.cwd(), folder, &app.project);
    // R27 H3: a Saved milestone; the zip carries history/, so the desktop continues it
    app.history.markSaved(gpa, &app.project) catch |e| std.log.warn("history: saved node not marked ({t})", .{e});
    history_web.flush(gpa, &app.history, &app.project, folder);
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

/// Export MP3: the same offline mix as Export WAV, encoded by our own MPEG-1 Layer III encoder
/// (io/mp3.zig) at `kbps` (128–320, CBR; 0 = 320). Project rates other than 32/44.1/48 kHz
/// are resampled to 44.1 or 48 kHz.
export fn web_export_mp3(kbps: u32) u32 {
    if (!ready) return 0;
    exportMp3(if (kbps == 0) 320 else @intCast(@min(kbps, 320))) catch |e| {
        app.say(.err, "MP3 export failed: {t}", .{e});
        return 0;
    };
    return 1;
}

fn exportMp3(kbps: u16) !void {
    const o = try engine.Offline.prepare(gpa, &app.project, app.media, null);
    defer o.destroy();
    const ch = try o.render(.{}, null);
    defer gpa.free(ch[0]);
    defer gpa.free(ch[1]);
    const name = std.fs.path.stem(app.folderPath());
    const s: core.render_opts.Settings = .{ .mp3 = true, .pcm = false, .mp3_kbps = kbps };
    const data = try engine.export_.encodeMp3(gpa, .{ ch[0], ch[1] }, o.sample_rate, s, name, null);
    var nb: [128]u8 = undefined;
    setDownload(try std.fmt.bufPrint(&nb, "{s}.mp3", .{name}), "audio/mpeg", data);
    app.say(.info, "Exported {s}.mp3 ({d} kbps, {d:.1} s)", .{ name, s.mp3Kbps(), @as(f64, @floatFromInt(ch[0].len)) / o.sample_rate });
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
    if (glass_demo and demo_list.items.len > 0) return @ptrCast(demo_list.items.ptr);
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
// R22 Liquid Glass (Kind.glass): the page builds the same backdrop passes as src/ui/gpu.zig.
export fn web_glass_wgsl_ptr() [*]const u8 {
    return ui.glass_wgsl.ptr;
}
export fn web_glass_wgsl_len() usize {
    return ui.glass_wgsl.len;
}
export fn web_glass_lut_ptr() [*]const f32 {
    return @ptrCast(&ui.glass_lut.data);
}
export fn web_glass_lut_len() usize {
    return ui.glass_lut.data.len; // vec4f entries
}
export fn web_glass_sigma_pt() f32 {
    return ui.glass_lut.backdrop_sigma_pt;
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

const PalAction = enum(u32) { play = 1, stop, toggle_loop, undo, redo, add_track, save, export_wav, open, open_folder, toggle_look, set_tempo, export_mix, export_stems, freeze, unfreeze, flatten, bounce, cancel, export_mp3 };
const pal_actions = [_]struct { PalAction, []const u8, []const u8 }{
    .{ .play, "Play", "Space" },
    .{ .stop, "Stop", "" },
    .{ .toggle_loop, "Toggle loop", "Cmd+L" },
    .{ .undo, "Undo", "Cmd+Z" },
    .{ .redo, "Redo", "Cmd+Shift+Z" },
    .{ .add_track, "Add track", "Cmd+T" },
    .{ .save, "Save (download .3daw.zip)", "Cmd+S" },
    .{ .export_wav, "Export WAV (download)", "Cmd+Shift+E" },
    .{ .export_mp3, "Export MP3 (download)", "320 kbps CBR; or type 128 | 160 | 192 | 224 | 256" },
    .{ .open, "Open… (.3daw zip, .als, audio)", "Cmd+O" },
    .{ .open_folder, "Open folder… (.3daw or Ableton set)", "" },
    .{ .toggle_look, "Toggle look (Classic / Console)", "" },
    .{ .set_tempo, "Tempo <bpm>", "e.g. tempo 128" },
    // docs/export.md
    .{ .export_mix, "Export mixdown (download)", "options: 16 | 24 | 32f, 44.1k, -14 lufs, norm -1, tail" },
    .{ .export_stems, "Export stems (zip download)", "options: dry, prefader, mix, 16 | 24 | 32f, tail" },
    .{ .freeze, "Freeze selected track", "plays its rendered audio; devices kept" },
    .{ .unfreeze, "Unfreeze selected track", "" },
    .{ .flatten, "Flatten selected track", "the frozen audio for good" },
    .{ .bounce, "Bounce selected track in place", "original kept in the Bounced playlist" },
    .{ .cancel, "Cancel the running export", "" },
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
        // the export rows match on their first word; the rest of the text is their options
        const first = std.mem.sliceTo(std.mem.trim(u8, text, " \t"), ' ');
        const words = if (a[0] == .set_tempo and std.ascii.startsWithIgnoreCase(text, "tempo")) "tempo" else if ((a[0] == .export_mix or a[0] == .export_stems) and first.len > 0 and palScore(first, a[1]) != null) first else text;
        if (palScore(words, a[1])) |sc| sink.add(.{ .section = .action, .key = @intFromEnum(a[0]), .title = a[1], .detail = a[2], .score = sc });
    };
    // "Look: <name>" rows come from the view with the workspace rows (D122, areas_view.paletteItems)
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
        .action => switch (@as(PalAction, @enumFromInt(key))) {
            .play => try app.eng.transport(.play),
            .stop => try app.eng.transport(.stop),
            .toggle_loop => try app.core.transport(.toggle_loop),
            .undo => _ = try app.core.localHistoryStep(false),
            .redo => _ = try app.core.localHistoryStep(true),
            .add_track => {
                var nb: [32]u8 = undefined;
                const name = std.fmt.bufPrint(&nb, "Track {d}", .{app.project.tracks.items.len + 1}) catch "Track";
                _ = try app.history.do(gpa, &app.project, .{ .add_track = .{ .name = core.Name.from(name) } }, 0);
            },
            .save => _ = web_save(),
            .export_wav => _ = web_export_wav(),
            .export_mp3 => {
                var kbps: u32 = 320;
                var it = std.mem.tokenizeAny(u8, app.view.pal.query(), " \t");
                while (it.next()) |w| if (std.fmt.parseInt(u32, std.mem.trimEnd(u8, w, "kbps"), 10)) |v| {
                    kbps = v;
                } else |_| {};
                _ = web_export_mp3(kbps);
            },
            .open => page_action = 1,
            .open_folder => page_action = 2,
            .toggle_look => try app.core.handle(.toggle_theme),
            .export_mix => try startJob(.mixdown, app.view.pal.query()),
            .export_stems => try startJob(.stems, app.view.pal.query()),
            .freeze, .bounce => try startJob(if (@as(PalAction, @enumFromInt(key)) == .freeze) .freeze else .bounce, ""),
            .unfreeze, .flatten => {
                const t = track orelse app.view.sel_track orelse return app.say(.info, "Select a track first", .{});
                _ = try app.history.do(gpa, &app.project, if (@as(PalAction, @enumFromInt(key)) == .unfreeze) .{ .unfreeze_track = .{ .track = t } } else .{ .flatten_track = .{ .track = t } }, 0);
            },
            .cancel => if (job) |j| {
                finishJob(j, true);
            } else app.say(.info, "No export running", .{}),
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
    const proj_due = if (saved_rev) |r| r != app.project.revision else true;
    if (!proj_due and !history_web.pending(&app.history)) return 0;
    if (app.project.tracks.items.len == 0 and app.project.media.items.len == 0) return 0; // nothing worth keeping
    if (app.starter_rev) |r| if (r == app.project.revision and app.history.tree == null) return 0; // D116 starter, untouched
    missing_web.fingerprintAll(&app.fs, app.folderPath(), &app.project); // D120: to find them again
    io_mod.project_file.save(gpa, app.fs.io(), std.Io.Dir.cwd(), app.folderPath(), &app.project) catch |e| {
        std.log.warn("autosave: {t}", .{e});
        return 0;
    };
    saved_rev = app.project.revision;
    // R27 / D119: the history goes with it (the crash backup: every step, D129)
    history_web.flush(gpa, &app.history, &app.project, app.folderPath());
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

// ------------------------------------------------------------------ rendering workflows (docs/export.md)
// The same engine renders as the desktop (engine/export.zig), single-threaded here: a few blocks
// per frame so the page stays live. Exports are downloads (a WAV, or a zip of stems); freeze and
// bounce add the rendered audio to the project folder (MemFs) and apply the same commands.

const X = engine.export_;
const JobKind = enum { mixdown, stems, freeze, bounce };
const WebJob = struct {
    kind: JobKind,
    /// The project as it was when the export started (the render reads it).
    project: core.Project,
    re: *X.Render,
    sink: X.MemSink,
    opts: X.TextOptions,
    names: [][]u8 = &.{},
    track: core.Id = 0,
    range_start: core.Tick = 0,
    with_fx: bool = true,
    last_pct: u32 = 101,
};
var job: ?*WebJob = null;
const blocks_per_frame = 6;

fn startJob(kind: JobKind, text: []const u8) !void {
    if (job != null) return app.say(.info, "An export is running (Cancel to stop it)", .{});
    const j = try gpa.create(WebJob);
    errdefer gpa.destroy(j);
    j.* = .{ .kind = kind, .project = try app.project.clone(gpa), .re = undefined, .sink = undefined, .opts = X.parseOptions(text) };
    errdefer j.project.deinit(gpa);
    const end = engine.engine.projectEnd(&j.project);
    switch (kind) {
        .mixdown => j.re = try X.Render.prepare(gpa, &j.project, app.media, null, .{ .start = 0, .end = end, .tail = j.opts.tail(), .workers = 0 }),
        .stems => {
            var stems: std.ArrayList(X.Stem) = .empty;
            defer stems.deinit(gpa);
            var names: std.ArrayList([]u8) = .empty;
            errdefer {
                for (names.items) |n| gpa.free(n);
                names.deinit(gpa);
            }
            if (j.opts.mix) try names.append(gpa, try gpa.dupe(u8, "00 Mix.wav"));
            const point: X.CapPoint = if (j.opts.dry) .pre_fx else if (j.opts.prefader) .post_fx else .post_fader;
            for (j.project.tracks.items) |t| if (t.role != .main) {
                try stems.append(gpa, .{ .track = t.id, .point = point });
                try names.append(gpa, try std.fmt.allocPrint(gpa, "{d:0>2} {s}.wav", .{ stems.items.len, t.name.slice() }));
            };
            j.names = try names.toOwnedSlice(gpa);
            j.re = try X.Render.prepare(gpa, &j.project, app.media, null, .{ .start = 0, .end = end, .tail = j.opts.tail(), .mix = j.opts.mix, .stems = stems.items, .workers = 0 });
        },
        .freeze, .bounce => {
            const t = app.view.sel_track orelse return error.NoTrackSelected;
            j.track = t;
            j.range_start = (X.trackExtent(&j.project, t) orelse return error.EmptyTrack).start;
            j.re = try X.prepareTrack(gpa, &j.project, app.media, null, t, if (kind == .freeze) .freeze else .bounce_fx, null, 0);
        },
    }
    j.sink = try X.MemSink.init(gpa, j.re.n_streams);
    job = j;
    app.say(.info, "{s}…", .{@tagName(kind)});
}

fn stepJob() void {
    const j = job orelse return;
    const done = j.re.step(j.sink.sink(), blocks_per_frame * X.block) catch |e| {
        app.say(.err, "{s} failed: {t}", .{ @tagName(j.kind), e });
        return finishJob(j, true);
    };
    if (!done) {
        const pct: u32 = @intFromFloat(100 * @as(f64, @floatFromInt(j.re.rendered)) / @as(f64, @floatFromInt(@max(1, j.re.totalFrames()))));
        if (pct != j.last_pct) app.say(.info, "{s}: {d}%", .{ @tagName(j.kind), pct });
        j.last_pct = pct;
        return;
    }
    finish(j) catch |e| app.say(.err, "{s} failed: {t}", .{ @tagName(j.kind), e });
    finishJob(j, false);
}

fn finishJob(j: *WebJob, canceled: bool) void {
    if (canceled) app.say(.info, "{s} canceled", .{@tagName(j.kind)});
    j.sink.deinit();
    j.re.destroy();
    j.project.deinit(gpa);
    for (j.names) |n| gpa.free(n);
    gpa.free(j.names);
    gpa.destroy(j);
    job = null;
}

fn finish(j: *WebJob) !void {
    const re = j.re;
    const song = std.fs.path.stem(app.folderPath());
    var nb: [160]u8 = undefined;
    switch (j.kind) {
        .mixdown => {
            const data = try X.encode(gpa, j.sink.get(0, re.frames), re.sampleRate(), j.opts.encode(), null);
            setDownload(try std.fmt.bufPrint(&nb, "{s} mix.wav", .{song}), "audio/wav", data);
            app.say(.info, "Exported {s} mix.wav", .{song});
        },
        .stems => {
            // into a MemFs folder, zipped, downloaded
            const fio = app.fs.io();
            const cwd = std.Io.Dir.cwd();
            const folder = try std.fmt.bufPrint(&nb, "/{s} stems", .{song});
            try cwd.createDirPath(fio, folder);
            for (j.names, 0..) |name, i| {
                const bytes = try X.encode(gpa, j.sink.get(i, re.streamFrames(i)), re.sampleRate(), j.opts.encode(), null);
                defer gpa.free(bytes);
                var pb: [256]u8 = undefined;
                try cwd.writeFile(fio, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ folder, name }), .data = bytes });
            }
            const data = try zip.write(gpa, &app.fs, folder[1..]);
            for (j.names) |name| {
                var pb: [256]u8 = undefined;
                cwd.deleteFile(fio, std.fmt.bufPrint(&pb, "{s}/{s}", .{ folder, name }) catch continue) catch {};
            }
            var zb: [160]u8 = undefined;
            setDownload(try std.fmt.bufPrint(&zb, "{s} stems.zip", .{song}), "application/zip", data);
            app.say(.info, "Exported {d} stem(s)", .{j.names.len});
        },
        .freeze, .bounce => {
            const wav = try X.trackWav(gpa, re, &j.sink);
            defer gpa.free(wav);
            const t = app.project.findTrack(j.track) orelse return error.NotFound;
            const name = try std.fmt.bufPrint(&nb, "{s} {s}.wav", .{ t.name.slice()[0..@min(t.name.slice().len, 24)], @tagName(j.kind) });
            const id = try io_mod.project_file.addMediaWav(gpa, app.fs.io(), std.Io.Dir.cwd(), app.folderPath(), &app.project, app.media, name, wav);
            const start = X.trackStart(re, j.range_start, app.project.tempo_bpm);
            const m = app.project.findMedia(id).?;
            const length = core.time.sampleToTick(@as(f64, @floatFromInt(m.frames)) / m.sample_rate * app.project.sample_rate, app.project.tempo_bpm, app.project.sample_rate) + 1;
            _ = try app.history.do(gpa, &app.project, if (j.kind == .freeze) .{ .set_track_freeze = .{ .track = j.track, .media = id, .start = start } } else .{ .apply_bounce = .{ .track = j.track, .media = id, .start = start, .length = length, .with_fx = true } }, 0);
            app.say(.info, "{s} {s}", .{ if (j.kind == .freeze) "Froze" else "Bounced", t.name.slice() });
        },
    }
}

// ------------------------------------------------------------------ D111 render dialog (⇧⌘R)

fn folderStem(folder: []const u8) []const u8 {
    const b = std.fs.path.basename(std.mem.trimEnd(u8, folder, "/"));
    return if (std.ascii.endsWithIgnoreCase(b, ".3daw")) b[0 .. b.len - 5] else b;
}

fn renderDialog(rd: T.RenderDialogReq) !void {
    switch (rd) {
        .load => {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            ui.render.applyLoaded(&app.view, loadRenderSettings(arena.allocator()));
        },
        .cancel => if (app.rjob) |j| {
            j.destroy();
            app.rjob = null;
            ui.render.finished(&app.view, false);
            app.say(.info, "Export cancelled", .{});
        },
        .go => |r| {
            if (app.rjob != null) return app.say(.info, "A render is running", .{});
            saveRenderSettings(r.settings);
            app.rjob = render_web.Job.prepare(gpa, &app.project, app.media, r, folderStem(app.folderPath())) catch |e| {
                ui.render.finished(&app.view, false);
                app.say(.err, "Export failed: {t}", .{e});
                return;
            };
            app.say(.info, "Rendering…", .{});
        },
    }
}

/// render.json in the project folder, as the desktop keeps it (per project; autosaved with it).
fn loadRenderSettings(a: std.mem.Allocator) core.render_opts.Settings {
    var b: [600]u8 = undefined;
    const path = std.fmt.bufPrint(&b, "{s}/render.json", .{app.folderPath()}) catch return .{};
    const text = app.fs.get(path) orelse return .{};
    return core.render_opts.fromJson(a, text) catch .{};
}

fn saveRenderSettings(s_in: core.render_opts.Settings) void {
    var s = s_in;
    s.folder = "";
    const text = core.render_opts.toJson(gpa, s) catch return;
    defer gpa.free(text);
    var b: [600]u8 = undefined;
    const path = std.fmt.bufPrint(&b, "{s}/render.json", .{app.folderPath()}) catch return;
    app.fs.put(path, text) catch {};
}

/// Rendering shares the page's thread: up to ~8 ms of it per animation frame (or timer tick
/// while the tab is hidden), in slices of 16 blocks.
const render_budget_ms = 8.0;

fn stepRender() void {
    const j = app.rjob orelse return;
    const t0 = web_now_ms();
    var done = false;
    while (!done and web_now_ms() - t0 < render_budget_ms) done = j.step(16 * engine.export_.block) catch |e| {
        app.say(.err, "Export failed: {t}", .{e});
        j.destroy();
        app.rjob = null;
        ui.render.finished(&app.view, false);
        return;
    };
    if (!done) return;
    app.rjob = null;
    defer j.destroy();
    finishRender(j) catch |e| app.say(.err, "Export failed: {t}", .{e});
    ui.render.finished(&app.view, true);
}

/// One file: downloaded as itself; several: one zip.
fn finishRender(j: *render_web.Job) !void {
    const files = j.files.items;
    if (files.len == 0) return error.NothingToRender;
    if (files.len == 1) {
        const f = files[0];
        setDownload(f.name, render_web.mimeOf(f.name), f.data); // the download owns the bytes now
        files[0].data = &.{};
        return app.say(.info, "Exported {s}", .{f.name});
    }
    const song = folderStem(app.folderPath());
    var fb: [200]u8 = undefined;
    const folder = try std.fmt.bufPrint(&fb, "render/{s}", .{song});
    app.fs.clear(folder);
    for (files) |f| {
        var pb: [600]u8 = undefined;
        try app.fs.put(try std.fmt.bufPrint(&pb, "{s}/{s}", .{ folder, f.name }), f.data);
    }
    const data = try zip.write(gpa, &app.fs, folder);
    app.fs.clear(folder);
    var nb: [200]u8 = undefined;
    setDownload(try std.fmt.bufPrint(&nb, "{s} render.zip", .{song}), "application/zip", data);
    app.say(.info, "Exported {d} file(s) as {s} render.zip", .{ files.len, song });
}

// ------------------------------------------------------------------ D120 missing media

fn afterOpenMissing() void {
    if (!app.miss.afterOpen(&app.project, app.media)) {
        app.view.offline = &.{};
        if (app.view.dialog == .missing) app.view.dialog = .none;
        return;
    }
    // the files this page already has (the set's folder, earlier picks) first
    _ = app.miss.search(&app.fs, &app.project, "", app.folderPath());
    autoRelink();
    const left = app.miss.count(.missing) + app.miss.count(.choose);
    if (left > 0) app.say(.warn, "{d} audio file(s) missing: Locate… them, or Search Folder… (the set's Samples)", .{left});
}

/// Rows with one sure candidate are relinked (missing_ctl.finishSearch).
fn autoRelink() void {
    var relinked: usize = 0;
    for (app.miss.rows.items) |*r| {
        if (r.state == .found or r.cands.items.len == 0) continue;
        r.sel = 0;
        if (io_mod.media_search.autoPick(r.cands.items)) |k| {
            relink(r.id, r.cands.items[k].path, .locate) catch |e| {
                std.log.warn("missing: relink of media {d} failed ({t})", .{ r.id, e });
                r.state = .choose;
                continue;
            };
            relinked += 1;
        } else r.state = .choose;
    }
    app.miss.syncOffline();
    if (relinked > 0) app.say(.info, "{d} missing file(s) found and relinked", .{relinked});
}

fn syncMissing() void {
    app.view.offline = app.miss.offline.items;
    if (app.miss.show_pending and app.view.dialog == .none) {
        app.miss.show_pending = false;
        if (app.miss.count(.found) < app.miss.rows.items.len) app.view.dialog = .missing;
    }
    if (app.view.dialog == .missing) app.miss.fillView(&app.project, &app.view.missing);
}

/// Copy `src` (a MemFs file) into the project as media `id` and load it (missing_ctl.relink).
fn relink(id: core.MediaId, src: []const u8, how: missing_web.How) !void {
    const m = app.project.findMedia(id) orelse return error.NotFound;
    const bytes = app.fs.get(src) orelse return error.FileNotFound;
    var audio = try io_mod.wav.read(gpa, bytes); // a file that is not audio never lands in the project
    var nb: [64]u8 = undefined;
    const rel: []const u8 = switch (how) {
        .locate => m.path.slice(),
        .replace => blk: {
            const stem = std.fs.path.stem(src);
            const room = m.path.buf.len - "media/0000-.wav".len;
            var cut = @min(stem.len, room);
            while (cut > 0 and cut < stem.len and (stem[cut] & 0xc0) == 0x80) cut -= 1;
            break :blk try std.fmt.bufPrint(&nb, "{s}/{d:0>4}-{s}.wav", .{ io_mod.project_file.media_dir, id, stem[0..cut] });
        },
    };
    var db: [600]u8 = undefined;
    const dst = try std.fmt.bufPrint(&db, "{s}/{s}", .{ app.folderPath(), rel });
    app.fs.put(dst, bytes) catch |e| {
        audio.deinit(gpa);
        return e;
    };
    const rate: f64 = @floatFromInt(audio.sample_rate);
    const chans: u8 = @intCast(@min(audio.channels.len, 255));
    const frames: u64 = if (audio.channels.len > 0) audio.channels[0].len else 0;
    _ = app.media.put(id, rate, audio.channels) catch |e| {
        audio.deinit(gpa);
        return e;
    };
    const fp = io_mod.media_search.fingerprintBytes(bytes);
    const changed = !std.mem.eql(u8, rel, m.path.slice()) or frames != m.frames or rate != m.sample_rate or chans != m.channels;
    if (changed) {
        try app.project.relinkMedia(id, rel, rate, chans, frames, fp.bytes, fp.hash);
    } else for (app.project.media.items) |*mm| if (mm.id == id) {
        mm.bytes = fp.bytes;
        mm.hash = fp.hash;
    };
    // waveforms by id: built again from the new audio
    if (app.sums.fetchRemove(id)) |kv| {
        var sm = kv.value;
        sm.deinit(gpa);
    }
    _ = app.media_gpu.remove(id);
    if (app.miss.findRow(id)) |r| {
        r.state = .found;
        r.found = app.miss.arena.allocator().dupe(u8, src) catch "";
    }
    app.miss.syncOffline();
    try publish(true);
}

fn missingRequest(x: T.MissingReq) !void {
    switch (x) {
        .close => app.view.dialog = .none,
        .auto_search => {
            const n = app.miss.search(&app.fs, &app.project, "", app.folderPath());
            autoRelink();
            app.say(.info, "Searched {d} file(s) given to this page; {d} still missing", .{ n, app.miss.count(.missing) });
        },
        .search_folder => page_action = @intFromEnum(missing_web.Pick.folder),
        .locate, .replace => |id| {
            app.miss.want = .{ .id = id, .how = if (x == .locate) .locate else .replace };
            page_action = @intFromEnum(missing_web.Pick.file);
        },
        .pick => |p| {
            const r = app.miss.findRow(p.media) orelse return;
            if (p.idx >= r.cands.items.len) return;
            r.sel = p.idx;
            try relink(p.media, r.cands.items[p.idx].path, .locate);
            app.say(.info, "Relinked {s}", .{std.fs.path.basename(r.cands.items[p.idx].path)});
        },
        .select => |p| if (app.miss.findRow(p.media)) |r| {
            if (p.idx < r.cands.items.len) r.sel = p.idx;
        },
    }
}

/// The page's answer to Locate… / Replace…: the picked file, already in the MemFs (decoded to
/// WAV by the page when it was mp3/m4a/ogg/flac).
export fn web_missing_file(path: [*]const u8, len: usize) u32 {
    if (!ready) return 0;
    const w = app.miss.want orelse return 0;
    app.miss.want = null;
    const p = path[0..len];
    relink(w.id, p, w.how) catch |e| {
        app.say(.err, "{s} not used: {t}", .{ std.fs.path.basename(p), e });
        return 0;
    };
    app.say(.info, "{s} {s}", .{ if (w.how == .locate) "Relinked" else "Replaced with", std.fs.path.basename(p) });
    return 1;
}

/// The page's answer to Search Folder…: the folder's files are in the MemFs under `dir`.
export fn web_missing_folder(dir: [*]const u8, len: usize) u32 {
    if (!ready) return 0;
    const n = app.miss.search(&app.fs, &app.project, dir[0..len], app.folderPath());
    autoRelink();
    app.say(.info, "Searched {d} file(s): {d} still missing, {d} to choose", .{ n, app.miss.count(.missing), app.miss.count(.choose) });
    return 1;
}

// ------------------------------------------------------------------ D94 pattern files

fn patternFile(x: @FieldType(T.Request, "pattern_file")) !void {
    switch (x) {
        .import => |given| {
            if (given.len == 0) {
                page_action = 6; // the page's .zon picker → web_pattern_import
                return;
            }
            for (given) |pth| patternImport(pth);
        },
        .export_zon => |ex| {
            var nb: [160]u8 = undefined;
            const name = try std.fmt.bufPrint(&nb, "{s}.zon", .{std.fs.path.stem(ex.name)});
            setDownload(name, "text/plain", try gpa.dupe(u8, ex.zon));
            app.say(.info, "Pattern exported: {s}", .{name});
        },
    }
}

fn patternImport(pth: []const u8) void {
    const src = app.fs.get(pth) orelse return ui.view.patlib.importFailed(&app.view, pth, error.FileNotFound);
    ui.view.patlib.importText(&app.view, pth, src) catch |e| ui.view.patlib.importFailed(&app.view, pth, e);
}

/// Picked `.zon` pattern files (newline-separated MemFs paths).
export fn web_pattern_import(paths: [*]const u8, len: usize) void {
    if (!ready) return;
    var it = std.mem.splitScalar(u8, paths[0..len], '\n');
    while (it.next()) |p| if (p.len > 0) patternImport(p);
}

/// Tests (web-smoke): open the render dialog's export with its current settings, as the
/// Export… button does.
export fn web_test_render(mode: u32, mp3: u32) void {
    if (!ready) return;
    app.view.dialog = .none;
    ui.render.open(&app.view, &app.project);
    app.view.render.s.mode = @enumFromInt(mode);
    app.view.render.s.mp3 = mp3 != 0;
    // as the Export… button (ui.render.go), handled now: requests queued outside a frame's
    // update are not delivered
    const st = &app.view.render;
    st.rendering = true;
    renderDialog(.{ .go = .{ .start = st.start, .end = st.start + st.len, .tracks = st.selTracks(), .settings = st.s } }) catch |e| app.say(.err, "Export failed: {t}", .{e});
}

/// Tests: how many media are offline (missing) now.
export fn web_missing_count() u32 {
    return if (ready) @intCast(app.miss.offline.items.len) else 0;
}
/// Tests: undo depth and history nodes.
export fn web_undo_depth() u32 {
    return if (ready) @intCast(app.history.undo_stack.items.len) else 0;
}
