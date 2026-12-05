//! The 3DAW app core (headless part). Owns the project model, undo history, media and engine,
//! and is the single place where edits are applied (docs/M1_PLAN.md: "every edit, from mouse or
//! MCP, is one core.Command applied on the UI thread").
//!
//! Threading: every method runs on the UI thread. MCP reaches it through `mcp.service` (the
//! methods named like `mcp.Host.VTable` entries); the window (WS-D) will reach it through
//! `applyCommand` with the commands `ui.Window.frame()` returns.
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
        app.* = .{ .gpa = gpa, .io = io, .media = media, .engine = e, .folder = folder };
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

    // UI tools: no window in headless mode. The windowed build forwards these to ui.Window.
    pub fn uiTree(_: *App, _: *Stringify) !void {
        return error.Unsupported;
    }
    pub fn click(_: *App, _: mcp.ClickTarget) !mcp.ClickResult {
        return error.Unsupported;
    }
    pub fn key(_: *App, _: mcp.KeyEvent) !void {
        return error.Unsupported;
    }
    pub fn screenshot(_: *App, _: std.mem.Allocator, _: ?[]const u8) ![]u8 {
        return error.Unsupported;
    }
};
