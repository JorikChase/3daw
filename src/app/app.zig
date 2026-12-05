//! The 3DAW app core. Owns the project model, undo history, media, engine and (optionally) the
//! window, and is the single place where edits are applied (docs/M1_PLAN.md: "every edit, from
//! mouse or MCP, is one core.Command applied on the UI thread").
//!
//! Threading: every method runs on the UI thread (the main thread: Cocoa). MCP reaches it through
//! `mcp.service` (the methods named like `mcp.Host.VTable` entries); the window through
//! `uiStep`, which applies the `ui.Request`s `ui.Window.frame()` returns.
//!
//! Ownership rules:
//!  - The Engine is destroyed before any MediaStore (WS-A rule). Stores replaced by
//!    `openProject` are kept on `old_media` until `deinit`, because a graph the audio thread
//!    may still hold points into them.
//!  - Media registration is not undoable (core): undo/redo never shrink the media table, so
//!    MediaIds and `media/NNNN-*.wav` names are never reused.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io_mod = @import("io");
const engine = @import("engine");
const mcp = @import("mcp");
pub const ui = @import("ui");
pub const Summaries = @import("summaries.zig").Summaries;

const Io = std.Io;
const Stringify = std.json.Stringify;

pub const Options = struct {
    /// Project folder ("…/Song.3daw"), absolute or relative to cwd. Recorded takes and imported
    /// media go to its `media/`. Opened if it holds a project.json, else a new project.
    project_folder: []const u8,
    /// `.none` = offline-only engine (tests, or no audio device). `.coreaudio` does not start
    /// the device; call `startAudio`.
    device: @FieldType(engine.Config, "device") = .coreaudio,
    sample_rate: ?f64 = null,
    output_ceiling_db: f32 = 0,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    io: Io,
    project: core.Project = .{},
    history: core.History = .{},
    media: *io_mod.MediaStore,
    old_media: std.ArrayList(*io_mod.MediaStore) = .empty,
    engine: *engine.Engine,
    /// Owned path of the current project folder (relative to cwd or absolute).
    folder: []u8,
    /// project.revision last published to the engine (null = force).
    published_rev: ?u64 = null,
    audio_running: bool = false,
    loop: engine.render.Loop = .{},
    meters: [engine.engine.max_tracks]mcp.Meter = undefined,
    /// Takes that failed to commit (reported in the log; counted for tests).
    take_errors: u64 = 0,
    /// The window (null = headless: ui_* MCP tools answer Unsupported).
    win: ?*ui.Window = null,
    summaries: Summaries,
    ui_meters: std.ArrayList(ui.Meter) = .empty,
    /// Every media of the project has its summary (set each uiStep; readable from any thread).
    summaries_ready: std.atomic.Value(bool) = .init(false),

    pub fn create(gpa: std.mem.Allocator, io: Io, opt: Options) !*App {
        const app = try gpa.create(App);
        errdefer gpa.destroy(app);
        const media = try gpa.create(io_mod.MediaStore);
        errdefer gpa.destroy(media);
        media.* = io_mod.MediaStore.init(gpa, io);
        errdefer media.deinit();
        const e = try engine.Engine.create(gpa, .{ .io = io, .device = opt.device, .sample_rate = opt.sample_rate, .output_ceiling_db = opt.output_ceiling_db });
        errdefer e.destroy();
        const folder = try gpa.dupe(u8, opt.project_folder);
        errdefer gpa.free(folder);
        app.* = .{ .gpa = gpa, .io = io, .media = media, .engine = e, .folder = folder, .summaries = Summaries.init(gpa) };
        if (hasProject(io, opt.project_folder)) {
            try app.openProject(opt.project_folder);
        } else {
            app.project.name = core.Name.from(std.fs.path.stem(opt.project_folder));
            try e.setProjectDir(Io.Dir.cwd(), folder);
            try app.syncEngine();
        }
        return app;
    }

    pub fn destroy(app: *App) void {
        const gpa = app.gpa;
        if (app.win) |w| w.deinit();
        app.ui_meters.deinit(gpa);
        app.summaries.deinit(); // joins builds reading MediaStore buffers
        app.engine.destroy(); // before any MediaStore
        app.history.deinit(gpa);
        app.project.deinit(gpa);
        app.media.deinit();
        gpa.destroy(app.media);
        for (app.old_media.items) |m| {
            m.deinit();
            gpa.destroy(m);
        }
        app.old_media.deinit(gpa);
        gpa.free(app.folder);
        gpa.destroy(app);
    }

    fn hasProject(io: Io, folder: []const u8) bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ folder, io_mod.project_file.json_name }) catch return false;
        Io.Dir.cwd().access(io, p, .{}) catch return false;
        return true;
    }

    /// Opens the default audio device. On failure the app keeps running offline-only.
    pub fn startAudio(app: *App) !void {
        try app.engine.start();
        app.audio_running = true;
    }

    // ------------------------------------------------------------ per-frame work

    /// One UI-thread frame without a window: MCP jobs, recorded takes, engine sync.
    /// `main` calls this at ~120 Hz; the windowed build calls the UI between steps 1 and 2.
    pub fn frame(app: *App, mailbox: *mcp.Mailbox) void {
        _ = mcp.service(mailbox, app.io, mcp.Host.of(App, app), .{});
        app.pollRecorded();
        app.syncEngine() catch |e| std.log.err("engine publish failed: {t}", .{e});
    }

    /// Publish the project to the engine if it changed since the last publish.
    pub fn syncEngine(app: *App) !void {
        if (app.published_rev) |r| if (r == app.project.revision) return;
        try app.engine.publish(&app.project, app.media);
        app.published_rev = app.project.revision;
    }

    fn forcePublish(app: *App) !void {
        app.published_rev = null;
        try app.syncEngine();
    }

    /// Finished takes → media table + store → `add_clip` through History (undoable).
    pub fn pollRecorded(app: *App) void {
        const takes = app.engine.drainRecorded(app.gpa) catch return;
        defer app.gpa.free(takes);
        for (takes) |*t| {
            const cmd = t.commit(app.gpa, &app.project, app.media) catch |e| {
                std.log.err("recorded take for track {d} could not be registered: {t}", .{ t.track, e });
                t.deinit(app.gpa);
                app.take_errors += 1;
                continue;
            };
            _ = app.history.do(app.gpa, &app.project, cmd, 0) catch |e| {
                // e.g. the track was removed while recording: media stays registered.
                std.log.err("recorded take clip not added: {t}", .{e});
                app.take_errors += 1;
            };
        }
        if (takes.len > 0) app.forcePublish() catch |e| std.log.err("engine publish failed: {t}", .{e});
    }

    // ------------------------------------------------------------ mcp.Host methods

    pub fn applyCommand(app: *App, c: core.Command) !core.project.Applied {
        const r = try app.history.do(app.gpa, &app.project, c, 0);
        try app.syncEngine();
        return r;
    }

    /// Apply a command from the UI with a coalesce key (one undo step per drag).
    pub fn applyCoalesced(app: *App, c: core.Command, coalesce: u64) !core.project.Applied {
        const r = try app.history.do(app.gpa, &app.project, c, coalesce);
        try app.syncEngine();
        return r;
    }

    pub fn eqBand(app: *App, device: core.Id, band: u8) !core.EqBand {
        const loc = app.project.findDevice(device) orelse return error.NotFound;
        if (band >= core.project.eq_bands) return error.BadValue;
        return app.project.tracks.items[loc.track].devices.items[loc.device].eq[band];
    }

    pub fn undo(app: *App) !bool {
        return app.historyStep(.undo);
    }

    pub fn redo(app: *App) !bool {
        return app.historyStep(.redo);
    }

    fn historyStep(app: *App, dir: enum { undo, redo }) !bool {
        // Media is append-only and outside undo: carry entries the snapshot lacks forward.
        var media = try app.project.media.clone(app.gpa);
        defer media.deinit(app.gpa);
        const ok = switch (dir) {
            .undo => try app.history.undo(app.gpa, &app.project),
            .redo => try app.history.redo(app.gpa, &app.project),
        };
        if (ok and app.project.media.items.len < media.items.len)
            try app.project.media.appendSlice(app.gpa, media.items[app.project.media.items.len..]);
        try app.syncEngine();
        return ok;
    }

    pub fn projectJson(app: *App, s: *Stringify) !void {
        try mcp.writeProjectJson(s, &app.project);
    }

    pub fn transport(app: *App, t: mcp.Transport) !void {
        const e = app.engine;
        switch (t) {
            .play => try e.transport(.play),
            .stop => try e.transport(.stop),
            .locate => |tick| try e.transport(.{ .locate = tick }),
            .record => |on| try e.transport(if (on) .record else .stop),
            .loop => |l| {
                app.loop.on = l.on;
                if (l.start) |s| app.loop.start = s;
                if (l.end) |x| app.loop.end = x;
                if (app.loop.on and app.loop.end <= app.loop.start) return error.BadValue;
                try e.transport(.{ .set_loop = app.loop });
            },
        }
    }

    pub fn status(app: *App) mcp.Status {
        const s = app.engine.snapshot();
        const tm = s.trackMeters();
        for (tm, 0..) |m, i| app.meters[i] = .{ .track = m.id, .peak_db = .{ dsp.linToDb(m.peak[0]), dsp.linToDb(m.peak[1]) } };
        return .{
            .playhead = s.playhead,
            .playing = s.playing,
            .recording = s.recording,
            .loop_on = app.loop.on,
            .loop_start = app.loop.start,
            .loop_end = app.loop.end,
            .meters = app.meters[0..tm.len],
        };
    }

    pub fn importAudio(app: *App, path: []const u8) !core.MediaId {
        const cwd = Io.Dir.cwd();
        const id = try io_mod.project_file.importWav(app.gpa, app.io, cwd, path, cwd, app.folder, &app.project, app.media);
        try app.forcePublish();
        return id;
    }

    pub fn renderOffline(app: *App, r: mcp.Range, out_path: []const u8) !void {
        if (r.end <= r.start) return error.BadValue;
        _ = try engine.renderOfflineTo(app.gpa, app.io, &app.project, app.media, .{ .start = r.start, .end = r.end }, Io.Dir.cwd(), out_path);
    }

    /// Save into `path` (a `name.3daw` folder). Saving to another folder copies the media
    /// files there, and the app continues in the new folder (Save As).
    pub fn saveProject(app: *App, path: []const u8) !void {
        const gpa = app.gpa;
        const cwd = Io.Dir.cwd();
        const same = std.mem.eql(u8, std.mem.trimEnd(u8, path, "/"), std.mem.trimEnd(u8, app.folder, "/"));
        if (!same) for (app.project.media.items) |m| {
            const src = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ app.folder, m.path.slice() });
            defer gpa.free(src);
            const dst = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ path, m.path.slice() });
            defer gpa.free(dst);
            cwd.copyFile(src, cwd, dst, app.io, .{ .make_path = true, .replace = true }) catch |e| switch (e) {
                error.FileNotFound => std.log.warn("media file missing, not copied: {s}", .{src}),
                else => return e,
            };
        };
        try io_mod.project_file.save(gpa, app.io, cwd, path, &app.project);
        if (!same) try app.setFolder(path);
    }

    /// Replace the project, media and history with the folder at `path`.
    pub fn openProject(app: *App, path: []const u8) !void {
        const gpa = app.gpa;
        const cwd = Io.Dir.cwd();
        var p = try io_mod.project_file.load(gpa, app.io, cwd, path);
        errdefer p.deinit(gpa);
        const store = try gpa.create(io_mod.MediaStore);
        errdefer gpa.destroy(store);
        store.* = io_mod.MediaStore.init(gpa, app.io);
        errdefer store.deinit();
        const missing = try io_mod.project_file.loadMedia(gpa, app.io, cwd, path, &p, store);
        if (missing > 0) std.log.warn("{d} media file(s) missing in {s}", .{ missing, path });
        try app.old_media.ensureUnusedCapacity(gpa, 1);
        try app.setFolder(path);

        // Swap in. The old store stays alive until destroy (the audio thread may still read
        // the previous graph for one cycle).
        app.engine.transport(.stop) catch {};
        app.old_media.appendAssumeCapacity(app.media);
        app.media = store;
        app.project.deinit(gpa);
        app.project = p;
        app.history.deinit(gpa);
        app.history = .{};
        app.loop = .{};
        // MediaIds restart in the new project: drop summaries keyed by the old ids.
        app.summaries.reset();
        if (app.win) |w| if (@hasField(ui.Window, "media")) w.media.clearRetainingCapacity();
        app.engine.transport(.{ .set_loop = app.loop }) catch {};
        try app.forcePublish();
    }

    fn setFolder(app: *App, path: []const u8) !void {
        const f = try app.gpa.dupe(u8, path);
        errdefer app.gpa.free(f);
        try app.engine.setProjectDir(Io.Dir.cwd(), f);
        app.gpa.free(app.folder);
        app.folder = f;
    }

    // ------------------------------------------------------------ window (src/ui, WS-D)

    pub const WindowOptions = struct {
        tokens_path: [:0]const u8 = "design/tokens.json",
        assets_dir: [:0]const u8 = "src/ui/deps",
        /// Non-activating floating panel (tests/bench: composited, never steals focus).
        float_panel: bool = false,
        width: f32 = 1440,
        height: f32 = 900,
    };

    /// Opens the window. error.GpuUnavailable when built without src/ui/deps (fetch-deps.sh).
    pub fn openWindow(app: *App, wo: WindowOptions) !void {
        app.win = try ui.Window.create(app.gpa, wo.tokens_path, .{
            .width = wo.width,
            .height = wo.height,
            .float_panel = wo.float_panel,
            .assets_dir = wo.assets_dir,
            .summaries = app.summaries.provider(),
            .response = .{ .call = eqResponse },
        });
    }

    fn eqResponse(_: ?*anyopaque, bands: *const [core.project.eq_bands]core.EqBand, sample_rate: f64, freqs: []const f64, out_db: []f64) void {
        dsp.eq.curveDb(bands, sample_rate, freqs, out_db);
    }

    /// One window frame: OS + injected input → requests → applied here (edits through History
    /// with the UI's coalesce keys) → engine publish. No-op without a window.
    pub fn uiStep(app: *App) void {
        const w = app.win orelse return;
        app.summaries.sync(&app.project, app.media);
        app.summaries_ready.store(app.summaries.allReady(&app.project), .release);
        const reqs = w.frame(&app.project, app.uiStatus());
        for (reqs) |r| app.handleRequest(r) catch |e| {
            // e.g. a drag clamped past a core limit: the model keeps its last valid value
            std.log.debug("ui request {t} rejected: {t}", .{ r, e });
        };
        app.syncEngine() catch |e| std.log.err("engine publish failed: {t}", .{e});
    }

    fn uiStatus(app: *App) ui.Status {
        const s = app.engine.snapshot();
        const tracks = app.project.tracks.items;
        app.ui_meters.resize(app.gpa, tracks.len) catch app.ui_meters.clearRetainingCapacity();
        for (app.ui_meters.items, 0..) |*m, i| {
            m.* = .{};
            for (s.trackMeters()) |tm| if (tm.id == tracks[i].id) {
                m.peak = tm.peak;
                break;
            };
        }
        return .{
            .playhead = s.playhead,
            .playing = s.playing,
            .recording = s.recording,
            .loop_on = app.loop.on,
            .loop_start = app.loop.start,
            .loop_end = app.loop.end,
            .meters = app.ui_meters.items,
            .master = .{ .peak = s.master_peak },
        };
    }

    fn handleRequest(app: *App, r: ui.Request) !void {
        switch (r) {
            .edit => |e| _ = try app.applyCoalesced(e.cmd, e.coalesce),
            .undo => _ = try app.undo(),
            .redo => _ = try app.redo(),
            .import => |i| for (i.paths) |p| try app.importAt(p, i.track, i.at),
            .transport => |t| switch (t) {
                .play => try app.transport(.play),
                .stop => try app.transport(.stop),
                .record => try app.transport(.{ .record = true }),
                .locate => |tick| try app.transport(.{ .locate = tick }),
                .toggle_play => try app.transport(if (app.engine.snapshot().playing) .stop else .play),
                .toggle_loop => {
                    if (!app.loop.on and app.loop.end <= app.loop.start) {
                        app.loop.start = 0;
                        app.loop.end = core.time.bars(4, app.project.beats_per_bar);
                    }
                    try app.transport(.{ .loop = .{ .on = !app.loop.on } });
                },
                .set_loop => |l| try app.transport(.{ .loop = .{ .on = app.loop.on, .start = l.start, .end = l.end } }),
            },
        }
    }

    /// File drop: import, then a clip at `at` on `track` (null = a new track named after the file).
    pub fn importAt(app: *App, path: []const u8, track: ?core.Id, at: core.Tick) !void {
        const id = try app.importAudio(path);
        const m = app.project.findMedia(id).?.*;
        const name = core.Name.from(std.fs.path.stem(path));
        const t = track orelse (try app.applyCommand(.{ .add_track = .{ .name = name } })).created;
        const len = core.time.sampleToTick(@floatFromInt(m.frames), app.project.tempo_bpm, m.sample_rate);
        _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = id, .start = @max(at, 0), .length = @max(len, 1), .name = name } });
    }

    /// Bounds (window points) of a UI-tree node from the last frame.
    fn nodeBounds(app: *App, id: []const u8) !?ui.draw.Rect {
        const w = app.win orelse return error.Unsupported;
        var aw: Io.Writer.Allocating = .init(app.gpa);
        defer aw.deinit();
        try w.treeFiltered(&aw.writer, .{ .root = id });
        const v = try std.json.parseFromSlice(std.json.Value, app.gpa, aw.written(), .{});
        defer v.deinit();
        for (v.value.object.get("nodes").?.array.items) |n| {
            if (!std.mem.eql(u8, n.object.get("id").?.string, id)) continue;
            const b = n.object.get("bounds").?.array.items;
            return .{ .x = jnum(b[0]), .y = jnum(b[1]), .w = jnum(b[2]), .h = jnum(b[3]) };
        }
        return null;
    }

    fn jnum(v: std.json.Value) f32 {
        return switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| @floatCast(f),
            else => 0,
        };
    }

    fn parseKey(name: []const u8) ?ui.Key {
        var b: [16]u8 = undefined;
        if (name.len > b.len) return null;
        const n = std.ascii.lowerString(&b, name);
        const aliases = .{ .{ "return", ui.Key.enter }, .{ "esc", ui.Key.escape }, .{ " ", ui.Key.space }, .{ "del", ui.Key.delete } };
        inline for (aliases) |a| if (std.mem.eql(u8, n, a[0])) return a[1];
        const k = std.meta.stringToEnum(ui.Key, n) orelse return null;
        return if (k == .other) null else k;
    }

    // MCP UI tools. Each runs a UI frame first, so the tree/layout reflects the current model,
    // and input tools run one after injecting, so the edit is applied when the call returns.
    pub fn uiTree(app: *App, s: *Stringify) !void {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        var aw: Io.Writer.Allocating = .init(app.gpa);
        defer aw.deinit();
        try w.tree(&aw.writer);
        try s.beginWriteRaw();
        try s.writer.writeAll(std.mem.trim(u8, aw.written(), " \r\n"));
        s.endWriteRaw();
    }

    pub fn click(app: *App, t: mcp.ClickTarget) !mcp.ClickResult {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        var res: mcp.ClickResult = .{};
        switch (t) {
            .id => |id| {
                const r = (try app.nodeBounds(id)) orelse return error.NotFound;
                res = .{ .hit = id, .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
            },
            .point => |p| res = .{ .x = p.x, .y = p.y },
        }
        try w.inject(.{ .pointer_down = .{ .x = res.x, .y = res.y } });
        try w.inject(.{ .pointer_up = .{ .x = res.x, .y = res.y } });
        app.uiStep();
        return res;
    }

    pub fn key(app: *App, k: mcp.KeyEvent) !void {
        const w = app.win orelse return error.Unsupported;
        const kk = parseKey(k.key) orelse return error.UnknownKey;
        try w.inject(.{ .key = .{ .key = kk, .mods = .{ .shift = k.mods.shift, .alt = k.mods.alt, .ctrl = k.mods.ctrl, .cmd = k.mods.cmd } } });
        app.uiStep();
    }

    pub fn screenshot(app: *App, arena: std.mem.Allocator, node: ?[]const u8) ![]u8 {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        const crop: ?ui.draw.Rect = if (node) |id| (try app.nodeBounds(id)) orelse return error.NotFound else null;
        return w.screenshot(arena, crop);
    }
};
