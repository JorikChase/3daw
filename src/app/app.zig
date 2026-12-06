//! The 3DAW app core. Owns the project model, undo history, media, engine and (optionally) the
//! window, and is the single place where edits are applied (docs/M1_PLAN.md: "every edit, from
//! mouse or MCP, is one core.Command applied on the UI thread").
//!
//! Threading: every method runs on the UI thread (the main thread: Cocoa). MCP reaches it through
//! `mcp.service` (the methods named like `mcp.Host.VTable` entries); the window through
//! `uiStep`, which applies the `ui.Request`s `ui.Window.frame()` returns.
//!
//! Ownership rules:
//!  - The Engine is destroyed before any MediaStore (WS-A rule). A store replaced by opening or
//!    creating a project waits on `retiring` until the engine reports that no graph published
//!    before the swap can still be read (`Engine.released`), then it is freed.
//!  - Long MCP jobs (render_offline, project_save, project_open) run one at a time on a worker
//!    thread (`Long`); the rest queue. The worker gets its own data (a project clone, or a fresh
//!    project + store for open); results are applied and the MCP call completed on the UI thread.
//!  - Media registration is not undoable (core): undo/redo never shrink the media table, so
//!    MediaIds and `media/NNNN-*.wav` names are never reused.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io_mod = @import("io");
const engine = @import("engine");
const mcp = @import("mcp");
const sounds = @import("sounds");
pub const ui = @import("ui");
pub const Summaries = @import("summaries.zig").Summaries;
pub const audiofile = @import("audiofile.zig");
pub const sounds_ctl = @import("sounds_ctl.zig");
pub const palette = @import("palette.zig");

test {
    _ = audiofile;
    _ = palette;
}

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
    /// Sound sources for ⌘K; null = `sounds.Library` from the environment (Openverse, plus
    /// Freesound with FREESOUND_TOKEN), created on the first search. Must outlive the App.
    sound_sources: ?[]const sounds.Source = null,
};

/// A long job started from the UI (⌘K, file drop) rather than MCP: the App owns its arena.
const UiJob = struct {
    arena: std.heap.ArenaAllocator,
    job: mcp.Job,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    io: Io,
    project: core.Project = .{},
    history: core.History = .{},
    media: *io_mod.MediaStore,
    /// Replaced stores, freed once the engine no longer reads graphs older than `seq`.
    retiring: std.ArrayList(Retiring) = .empty,
    /// The running long job (render/save/open) and the ones waiting behind it.
    long: ?*Long = null,
    long_queue: std.ArrayList(*mcp.Job) = .empty,
    /// Counter for `project_new` session folders.
    new_count: u32 = 0,
    ui_jobs: std.ArrayList(*UiJob) = .empty,
    sounds: sounds_ctl.SoundCtl,
    pal: palette.Palette = undefined,
    /// Status-line message (also in MCP status_get).
    msg_buf: [240]u8 = undefined,
    msg_len: usize = 0,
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
        app.* = .{ .gpa = gpa, .io = io, .media = media, .engine = e, .folder = folder, .summaries = Summaries.init(gpa), .sounds = sounds_ctl.SoundCtl.init(gpa, io, opt.sound_sources) };
        app.pal = palette.Palette.init(app);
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
        // Finish (cancel) long jobs first: their workers may read the media store.
        if (app.long) |l| {
            l.cancel();
            l.thread.join();
            app.finishLong(l, error.Shutdown);
        }
        for (app.long_queue.items) |j| mcp.completeLong(app.io, j, error.Shutdown);
        app.long_queue.deinit(gpa);
        app.freeUiJobs(true);
        app.ui_jobs.deinit(gpa);
        app.sounds.deinit();
        app.pal.deinit();
        if (app.win) |w| w.deinit();
        app.ui_meters.deinit(gpa);
        app.summaries.deinit(); // joins builds reading MediaStore buffers
        app.engine.destroy(); // before any MediaStore
        app.history.deinit(gpa);
        app.project.deinit(gpa);
        app.media.deinit();
        gpa.destroy(app.media);
        for (app.retiring.items) |r| {
            r.store.deinit();
            gpa.destroy(r.store);
        }
        app.retiring.deinit(gpa);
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
        app.pollLong();
        app.pollSounds();
        app.pollRecorded();
        app.syncEngine() catch |e| std.log.err("engine publish failed: {t}", .{e});
        app.freeRetired();
    }

    /// Free replaced MediaStores the audio thread can no longer reach.
    fn freeRetired(app: *App) void {
        var i: usize = 0;
        while (i < app.retiring.items.len) {
            const r = app.retiring.items[i];
            if (!app.engine.released(r.seq)) {
                i += 1;
                continue;
            }
            r.store.deinit();
            app.gpa.destroy(r.store);
            _ = app.retiring.swapRemove(i);
        }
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
            .job = if (app.long) |l| .{ .kind = l.job.kindName(), .progress = l.fraction(), .queued = @intCast(app.long_queue.items.len) } else null,
            .message = if (app.msg_len > 0) app.msg_buf[0..app.msg_len] else null,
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

    /// Replace the project, media and history with the folder at `path` (blocking; MCP opens
    /// go through `beginLong` and load on a worker).
    pub fn openProject(app: *App, path: []const u8) !void {
        var l = try Long.loadProject(app.gpa, app.io, path, null);
        errdefer {
            l.project.deinit(app.gpa);
            l.store.deinit();
            app.gpa.destroy(l.store);
        }
        try app.install(l.project, l.store, path);
    }

    /// Swap in a loaded project + store (UI thread). The old store retires until the engine
    /// has moved past every graph that points into it.
    /// Fails only before anything is swapped (then the caller still owns `p` and `store`).
    fn install(app: *App, p: core.Project, store: *io_mod.MediaStore, path: []const u8) !void {
        const gpa = app.gpa;
        try app.retiring.ensureUnusedCapacity(gpa, 1);
        try app.setFolder(path);
        app.engine.transport(.stop) catch {};
        const old = app.media;
        app.media = store;
        app.project.deinit(gpa);
        app.project = p;
        app.history.deinit(gpa);
        app.history = .{};
        app.loop = .{};
        // MediaIds restart in the new project: drop summaries keyed by the old ids (joins
        // builds still reading the old store).
        app.summaries.reset();
        if (app.win) |w| if (@hasField(ui.Window, "media")) w.media.clearRetainingCapacity();
        app.engine.transport(.{ .set_loop = app.loop }) catch {};
        // From here the swap is done and must not fail. If the publish fails, the old graph keeps
        // playing, so the old store is kept until exit.
        if (app.forcePublish()) {
            app.retiring.appendAssumeCapacity(.{ .store = old, .seq = app.engine.publishedSeq() });
        } else |e| {
            std.log.err("engine publish after open failed: {t}", .{e});
            app.retiring.appendAssumeCapacity(.{ .store = old, .seq = std.math.maxInt(u64) });
        }
        app.freeRetired();
    }

    /// `project_new`: an empty project in `path` (a `name.3daw` folder that holds no project
    /// yet), or in a fresh session folder next to the current one when `path` is null.
    pub fn newProject(app: *App, path: ?[]const u8, arena: std.mem.Allocator) ![]const u8 {
        if (app.long != null or app.long_queue.items.len > 0) return error.Busy;
        const folder = if (path) |pth| try arena.dupe(u8, pth) else blk: {
            app.new_count += 1;
            const base = std.fs.path.dirname(app.folder) orelse ".";
            break :blk try std.fmt.allocPrint(arena, "{s}/Untitled-{d}.3daw", .{ base, app.new_count });
        };
        if (hasProject(app.io, folder)) return error.AlreadyExists;
        Io.Dir.cwd().createDirPath(app.io, folder) catch |e| return e;
        const store = try app.gpa.create(io_mod.MediaStore);
        errdefer app.gpa.destroy(store);
        store.* = io_mod.MediaStore.init(app.gpa, app.io);
        errdefer store.deinit();
        var p: core.Project = .{ .name = core.Name.from(std.fs.path.stem(folder)), .sample_rate = app.project.sample_rate };
        errdefer p.deinit(app.gpa);
        try app.install(p, store, folder);
        return folder;
    }

    // ------------------------------------------------------------ long jobs (worker threads)

    /// mcp.Host: take over render/save/open. Runs now if nothing else is, else queues.
    pub fn beginLong(app: *App, job: *mcp.Job) !bool {
        if (app.long != null or app.long_queue.items.len > 0) {
            try app.long_queue.append(app.gpa, job);
            return true;
        }
        app.long = try Long.start(app, job);
        return true;
    }

    /// UI thread, every frame: apply a finished long job and start the next queued one.
    pub fn pollLong(app: *App) void {
        while (true) {
            if (app.long) |l| {
                if (!l.finished.load(.acquire)) return;
                l.thread.join();
                app.long = null;
                app.finishLong(l, l.err);
            }
            if (app.long_queue.items.len == 0) return;
            const j = app.long_queue.orderedRemove(0);
            app.long = Long.start(app, j) catch |e| {
                mcp.completeLong(app.io, j, e);
                continue;
            };
            return;
        }
    }

    /// True while a long job runs or waits (tests, shutdown).
    pub fn longBusy(app: *const App) bool {
        return app.long != null or app.long_queue.items.len > 0;
    }

    fn finishLong(app: *App, l: *Long, err_in: ?anyerror) void {
        var err = err_in;
        if (err == null) switch (l.kind) {
            .render => {},
            .als => if (app.install(l.project, l.store, l.path)) {
                l.project = .{};
                l.store_owned = false;
            } else |e| {
                err = e;
            },
            .save => if (!l.same_folder) app.setFolder(l.path) catch |e| {
                err = e;
            },
            .open => if (app.install(l.project, l.store, l.path)) {
                l.project = .{}; // owned by the app now
                l.store_owned = false;
            } else |e| {
                err = e; // nothing was swapped: l.destroy frees the loaded project + store
            },
        };
        if (err) |e| {
            app.say("{s} failed: {t}", .{ l.job.kindName(), e });
            mcp.completeLong(app.io, l.job, e);
        } else {
            if (l.message.len > 0) app.say("{s}", .{l.message});
            if (l.result_json) |j| mcp.completeLongJson(app.io, l.job, j) else mcp.completeLong(app.io, l.job, null);
        }
        l.destroy(app.gpa);
        app.freeUiJobs(false);
    }

    /// Start a long job from the UI (strings in `req` are copied).
    pub fn startUiLong(app: *App, req: mcp.Request) !void {
        const uj = try app.gpa.create(UiJob);
        uj.* = .{ .arena = .init(app.gpa), .job = undefined };
        errdefer {
            uj.arena.deinit();
            app.gpa.destroy(uj);
        }
        const a = uj.arena.allocator();
        uj.job = .{ .req = switch (req) {
            .save => |x| .{ .save = try a.dupe(u8, x) },
            .open => |x| .{ .open = try a.dupe(u8, x) },
            .render_offline => |r| .{ .render_offline = .{ .range = r.range, .path = try a.dupe(u8, r.path) } },
            .open_als => |o| .{ .open_als = .{ .path = try a.dupe(u8, o.path), .folder = if (o.folder) |f| try a.dupe(u8, f) else null } },
            else => return error.BadValue,
        }, .arena = a };
        try app.ui_jobs.ensureUnusedCapacity(app.gpa, 1);
        _ = try app.beginLong(&uj.job);
        app.ui_jobs.appendAssumeCapacity(uj);
        app.say("{s}…", .{uj.job.kindName()});
    }

    /// Free UI-owned jobs that completed (all of them at shutdown).
    fn freeUiJobs(app: *App, all: bool) void {
        var i: usize = 0;
        while (i < app.ui_jobs.items.len) {
            const uj = app.ui_jobs.items[i];
            if (!all and !uj.job.done.isSet()) {
                i += 1;
                continue;
            }
            uj.arena.deinit();
            app.gpa.destroy(uj);
            _ = app.ui_jobs.swapRemove(i);
        }
    }

    /// Set the status-line message (shown by status_get; logged).
    pub fn say(app: *App, comptime fmt: []const u8, args: anytype) void {
        const m = std.fmt.bufPrint(&app.msg_buf, fmt, args) catch blk: {
            break :blk app.msg_buf[0..];
        };
        app.msg_len = m.len;
        std.log.info("{s}", .{m});
    }

    pub fn message(app: *const App) []const u8 {
        return app.msg_buf[0..app.msg_len];
    }

    // ------------------------------------------------------------ sounds (⌘K)

    /// palette_drop / palette_run of a sound: download (with licence sidecar) on a worker, then
    /// import into media and add a clip at `at` on `track` (null = a new track) in `pollSounds`.
    pub fn dropSound(app: *App, sound_key: u64, track: ?core.Id, at: core.Tick) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest = try std.fmt.bufPrint(&buf, "{s}/.downloads", .{app.folder});
        app.sounds.startDownload(sound_key, dest, track, at) catch |e| {
            if (e == error.SoundGone) app.say("That sound is no longer in the list", .{});
            return e;
        };
        app.say("Downloading…", .{});
    }

    pub fn pollSounds(app: *App) void {
        var done: std.ArrayList(*sounds_ctl.Task) = .empty;
        defer done.deinit(app.gpa);
        app.sounds.poll(&done);
        for (done.items) |t| {
            defer t.destroy();
            if (t.err) |e| {
                app.say("{s} \"{s}\" failed: {t}", .{ @tagName(t.kind), t.result.title, e });
                continue;
            }
            switch (t.kind) {
                .preview => if (app.sounds.previewCurrent(t)) if (t.audio) |d| {
                    const l = d.channels[0];
                    const r = d.channels[if (d.channels.len > 1) 1 else 0];
                    app.engine.preview(l, r, -12) catch |e| std.log.warn("preview: {t}", .{e});
                },
                .download => app.importDownloaded(t) catch |e| app.say("import \"{s}\" failed: {t}", .{ t.result.title, e }),
            }
        }
    }

    fn importDownloaded(app: *App, t: *sounds_ctl.Task) !void {
        const cwd = Io.Dir.cwd();
        const id = try io_mod.project_file.importWav(app.gpa, app.io, cwd, t.wav_path, cwd, app.folder, &app.project, app.media);
        const m = app.project.findMedia(id).?.*;
        // the licence travels with the media file (credits on export)
        var db: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrint(&db, "{s}/{s}.licence.json", .{ app.folder, m.path.slice() });
        try cwd.copyFile(t.sidecar_path, cwd, dst, app.io, .{ .replace = true });
        const name = core.Name.from(t.result.title);
        const tr = t.track orelse (try app.applyCommand(.{ .add_track = .{ .name = name } })).created;
        const len = core.time.sampleToTick(@floatFromInt(m.frames), app.project.tempo_bpm, m.sample_rate);
        _ = try app.applyCommand(.{ .add_clip = .{ .track = tr, .media = id, .start = @max(t.at, 0), .length = @max(len, 1), .name = name } });
        try app.forcePublish();
        app.say("Added \"{s}\" by {s} ({s})", .{ t.result.title, t.result.author, t.result.terms.id });
    }

    // ------------------------------------------------------------ session folders

    /// Delete `base/session-*` folders (default sessions in `$TMPDIR/3daw`) not modified for
    /// `max_age_s` seconds whose 3daw process is gone. Returns how many were removed.
    pub fn cleanOldSessions(io: Io, base: []const u8, max_age_s: i64, own_pid: i32) usize {
        var dir = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return 0;
        defer dir.close(io);
        const now = Io.Clock.real.now(io).nanoseconds;
        var removed: usize = 0;
        var names: [64][std.fs.max_name_bytes]u8 = undefined;
        var lens: [64]usize = undefined;
        var n: usize = 0;
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory or !std.mem.startsWith(u8, e.name, "session-")) continue;
            const pid = std.fmt.parseInt(i32, e.name["session-".len..], 10) catch continue;
            if (pid == own_pid) continue;
            if (pid > 0 and std.c.kill(pid, @enumFromInt(0)) == 0) continue; // still running
            const newest = newestMtime(io, dir, e.name) orelse continue;
            if (now - newest < @as(i96, max_age_s) * std.time.ns_per_s) continue;
            if (n == names.len) break;
            @memcpy(names[n][0..e.name.len], e.name);
            lens[n] = e.name.len;
            n += 1;
        }
        for (names[0..n], lens[0..n]) |*nm, len| {
            dir.deleteTree(io, nm[0..len]) catch continue;
            removed += 1;
        }
        return removed;
    }

    /// Newest mtime of a session folder and its direct children (a project folder's
    /// project.json is rewritten on save, so look one level deeper too).
    fn newestMtime(io: Io, dir: Io.Dir, name: []const u8) ?i96 {
        var newest = (dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null).mtime.nanoseconds;
        var sd = dir.openDir(io, name, .{ .iterate = true }) catch return newest;
        defer sd.close(io);
        var it = sd.iterate();
        while (it.next(io) catch null) |e| {
            const st = sd.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
            newest = @max(newest, st.mtime.nanoseconds);
            if (e.kind == .directory) {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const pj = std.fmt.bufPrint(&buf, "{s}/{s}", .{ e.name, io_mod.project_file.json_name }) catch continue;
                if (sd.statFile(io, pj, .{})) |s2| newest = @max(newest, s2.mtime.nanoseconds) else |_| {}
            }
        }
        return newest;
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
            .palette = app.pal.provider(),
            .shape_eval = .{ .call = shapeEval },
        });
    }

    /// Import a non-WAV audio file (MP3, AIFF, FLAC, M4A…): decode with AudioToolbox, write a WAV
    /// next to the project's media, import that.
    fn importDecoded(app: *App, path: []const u8) !core.MediaId {
        var d = try audiofile.decode(app.gpa, path, null);
        defer d.deinit(app.gpa);
        const cwd = Io.Dir.cwd();
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const dl = try std.fmt.bufPrint(&b, "{s}/.downloads", .{app.folder});
        try cwd.createDirPath(app.io, dl);
        var b2: [std.fs.max_path_bytes]u8 = undefined;
        const wav = try std.fmt.bufPrint(&b2, "{s}/{s}.wav", .{ dl, std.fs.path.stem(path) });
        const cs = try app.gpa.alloc([]const f32, d.channels.len);
        defer app.gpa.free(cs);
        for (cs, d.channels) |*o, c| o.* = c;
        try io_mod.wav.writeFile(app.gpa, app.io, cwd, wav, cs, @intFromFloat(d.sample_rate), .f32);
        return app.importAudio(wav);
    }

    fn shapeEval(_: ?*anyopaque, shape: *const core.project.Shape, u: f32) f32 {
        return @floatCast(dsp.shaper.evalCurve(shape, u));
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

    /// Apply one UI request (what `uiStep` does with each request; tests call it directly).
    pub fn applyUiRequest(app: *App, r: ui.Request) !void {
        return app.handleRequest(r);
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
            .palette_run => |x| try app.pal.run(x.section, x.key, x.track, null),
            .palette_drop => |x| try app.pal.run(x.section, x.key, x.track, x.at),
            .preview => |x| try app.sounds.startPreview(x.key, app.engine.sample_rate),
            .preview_stop => {
                app.sounds.stopPreview();
                try app.engine.previewStop();
            },
            .copy_text => |x| if (app.win) |w| w.copyToClipboard(x.text),
            // Plugins and collaboration arrive in phase B part 2.
            .plugin_param, .open_plugin_editor => app.say("Plugins: not yet", .{}),
            .share, .join, .leave_session => app.say("Sharing: not yet", .{}),
        }
    }

    /// File drop: import, then a clip at `at` on `track` (null = a new track named after the file).
    pub fn importAt(app: *App, path: []const u8, track: ?core.Id, at: core.Tick) !void {
        if (std.ascii.endsWithIgnoreCase(path, ".als")) return app.startUiLong(.{ .open_als = .{ .path = path } });
        const id = if (std.ascii.endsWithIgnoreCase(path, ".wav") or std.ascii.endsWithIgnoreCase(path, ".wave"))
            try app.importAudio(path)
        else
            try app.importDecoded(path);
        const m = app.project.findMedia(id).?.*;
        const name = core.Name.from(std.fs.path.stem(path));
        const t = track orelse (try app.applyCommand(.{ .add_track = .{ .name = name } })).created;
        const len = core.time.sampleToTick(@floatFromInt(m.frames), app.project.tempo_bpm, m.sample_rate);
        _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = id, .start = @max(at, 0), .length = @max(len, 1), .name = name } });
    }

    /// Bounds (window points) of a UI-tree node from the last frame.
    fn nodeBounds(app: *App, id: []const u8) !?ui.draw.Rect {
        const n = (try app.nodeInfo(id)) orelse return null;
        return n.rect;
    }

    const NodeInfo = struct { rect: ui.draw.Rect, visible: bool, win_w: f32, win_h: f32 };

    fn nodeInfo(app: *App, id: []const u8) !?NodeInfo {
        const w = app.win orelse return error.Unsupported;
        var aw: Io.Writer.Allocating = .init(app.gpa);
        defer aw.deinit();
        try w.treeFiltered(&aw.writer, .{ .root = id });
        const v = try std.json.parseFromSlice(std.json.Value, app.gpa, aw.written(), .{});
        defer v.deinit();
        const win = v.value.object.get("window");
        for (v.value.object.get("nodes").?.array.items) |n| {
            if (!std.mem.eql(u8, n.object.get("id").?.string, id)) continue;
            const b = n.object.get("bounds").?.array.items;
            const st = n.object.get("states");
            return .{
                .rect = .{ .x = jnum(b[0]), .y = jnum(b[1]), .w = jnum(b[2]), .h = jnum(b[3]) },
                .visible = if (st) |x| (if (x.object.get("visible")) |vv| vv == .bool and vv.bool else true) else true,
                .win_w = if (win) |x| jnum(x.object.get("w") orelse .null) else 0,
                .win_h = if (win) |x| jnum(x.object.get("h") orelse .null) else 0,
            };
        }
        return null;
    }

    /// Resolve a click/drag target to a point, scrolling the arrangement first when the node is
    /// off screen: a scroll event (the same one a trackpad sends) at the arrangement's centre by
    /// the node's distance from that centre, repeated until the node shows (max 4 tries; the
    /// view clamps scrolling at the content edges).
    fn targetPoint(app: *App, t: mcp.ClickTarget) !mcp.ClickResult {
        const w = app.win orelse return error.Unsupported;
        const id = switch (t) {
            .point => |p| return .{ .x = p.x, .y = p.y },
            .id => |id| id,
        };
        var scrolled: ?[2]f32 = null;
        var tries: usize = 0;
        while (true) : (tries += 1) {
            const n = (try app.nodeInfo(id)) orelse return error.NotFound;
            const cx = n.rect.x + n.rect.w / 2;
            const cy = n.rect.y + n.rect.h / 2;
            const on_screen = n.visible and cx >= 0 and cy >= 0 and (n.win_w == 0 or cx < n.win_w) and (n.win_h == 0 or cy < n.win_h);
            if (on_screen) return .{ .hit = id, .x = cx, .y = cy, .scrolled = scrolled };
            if (tries == 4) return error.NotVisible;
            const arr = (try app.nodeBounds("arrangement")) orelse return error.NotVisible;
            const ax = arr.x + arr.w / 2;
            const ay = arr.y + arr.h / 2;
            const dx = if (cx < arr.x or cx >= arr.x + arr.w) cx - ax else 0;
            const dy = if (cy < arr.y or cy >= arr.y + arr.h) cy - ay else 0;
            if (dx == 0 and dy == 0) return error.NotVisible; // hidden for another reason (e.g. a closed panel)
            try w.inject(.{ .scroll = .{ .x = ax, .y = ay, .dx = dx, .dy = dy } });
            app.uiStep();
            const prev = scrolled orelse [2]f32{ 0, 0 };
            scrolled = .{ prev[0] + dx, prev[1] + dy };
        }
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
        const res = try app.targetPoint(t);
        try w.inject(.{ .pointer_down = .{ .x = res.x, .y = res.y } });
        try w.inject(.{ .pointer_up = .{ .x = res.x, .y = res.y } });
        app.uiStep();
        return res;
    }

    /// ui_drag: down at `from`, `steps` moves (one UI frame each, so drags that read the
    /// pointer per frame see them), up at `to`; modifiers held throughout.
    pub fn drag(app: *App, d: mcp.DragRequest) !mcp.DragResult {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        const a = try app.targetPoint(d.from);
        const b = try app.targetPoint(d.to);
        const mods: ui.Mods = .{ .shift = d.mods.shift, .alt = d.mods.alt, .ctrl = d.mods.ctrl, .cmd = d.mods.cmd };
        try w.inject(.{ .pointer_down = .{ .x = a.x, .y = a.y, .mods = mods } });
        app.uiStep();
        const steps: f32 = @floatFromInt(@max(d.steps, 1));
        for (1..@as(usize, @max(d.steps, 1)) + 1) |i| {
            const f = @as(f32, @floatFromInt(i)) / steps;
            try w.inject(.{ .pointer_move = .{ .x = a.x + (b.x - a.x) * f, .y = a.y + (b.y - a.y) * f, .mods = mods } });
            app.uiStep();
        }
        try w.inject(.{ .pointer_up = .{ .x = b.x, .y = b.y, .mods = mods } });
        app.uiStep();
        return .{ .from = a, .to = b };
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

const Retiring = struct { store: *io_mod.MediaStore, seq: u64 };

/// One long MCP job on a worker thread. The worker touches only this struct (and, for render,
/// the app's MediaStore, which is append-only with immutable buffers and is not replaced while
/// a long job runs: opens are long jobs too, and run one at a time).
const Long = struct {
    const Kind = enum { render, save, open, als };

    kind: Kind,
    job: *mcp.Job,
    io: Io,
    gpa: std.mem.Allocator,
    thread: std.Thread = undefined,
    finished: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    /// render/save: a clone of the project at the time of the call; open: the loaded project.
    project: core.Project = .{},
    /// render: the app's store (borrowed); open: the new store.
    store: *io_mod.MediaStore = undefined,
    store_owned: bool = false,
    path: []u8 = &.{},
    old_folder: []u8 = &.{},
    same_folder: bool = true,
    range: engine.Range = .{},
    render_progress: engine.Progress = .{},
    /// save/open: files handled out of `steps`.
    done_steps: std.atomic.Value(u32) = .init(0),
    steps: u32 = 1,
    /// Result JSON built by the worker (owned), and a status-line summary.
    result_json: ?[]u8 = null,
    message: []u8 = &.{},

    fn start(app: *App, job: *mcp.Job) !*Long {
        const gpa = app.gpa;
        const l = try gpa.create(Long);
        l.* = .{ .kind = switch (job.req) {
            .render_offline => .render,
            .save => .save,
            .open => .open,
            .open_als => .als,
            else => unreachable,
        }, .job = job, .io = app.io, .gpa = gpa };
        errdefer l.destroy(gpa);
        switch (job.req) {
            .render_offline => |r| {
                if (r.range.end <= r.range.start) return error.BadValue;
                l.path = try gpa.dupe(u8, r.path);
                l.range = .{ .start = r.range.start, .end = r.range.end };
                l.project = try app.project.clone(gpa);
                l.store = app.media;
                l.old_folder = try gpa.dupe(u8, app.folder);
            },
            .save => |path| {
                l.path = try gpa.dupe(u8, path);
                l.old_folder = try gpa.dupe(u8, app.folder);
                l.same_folder = std.mem.eql(u8, std.mem.trimEnd(u8, path, "/"), std.mem.trimEnd(u8, app.folder, "/"));
                l.project = try app.project.clone(gpa);
                l.steps = @intCast(1 + (if (l.same_folder) 0 else app.project.media.items.len));
            },
            .open => |path| l.path = try gpa.dupe(u8, path),
            .open_als => |o| {
                l.old_folder = try gpa.dupe(u8, o.path); // the .als
                l.path = if (o.folder) |f| try gpa.dupe(u8, f) else try alsFolder(gpa, app.io, app.folder, o.path);
                if (hasProjectAt(app.io, l.path)) return error.AlreadyExists;
            },
            else => unreachable,
        }
        l.thread = try std.Thread.spawn(.{}, run, .{l});
        return l;
    }

    fn destroy(l: *Long, gpa: std.mem.Allocator) void {
        l.project.deinit(gpa);
        if (l.store_owned) {
            l.store.deinit();
            gpa.destroy(l.store);
        }
        gpa.free(l.path);
        gpa.free(l.old_folder);
        if (l.result_json) |j| gpa.free(j);
        gpa.free(l.message);
        gpa.destroy(l);
    }

    fn cancel(l: *Long) void {
        l.render_progress.cancel.store(true, .release);
    }

    fn fraction(l: *Long) f32 {
        if (l.kind == .render) return l.render_progress.fraction();
        return @min(1, @as(f32, @floatFromInt(l.done_steps.load(.acquire))) / @as(f32, @floatFromInt(@max(1, l.steps))));
    }

    fn run(l: *Long) void {
        l.work() catch |e| {
            l.err = e;
        };
        l.finished.store(true, .release);
    }

    fn work(l: *Long) !void {
        const cwd = Io.Dir.cwd();
        switch (l.kind) {
            .render => {
                _ = try engine.renderOfflineToProgress(l.gpa, l.io, &l.project, l.store, l.range, cwd, l.path, &l.render_progress);
                try l.credits();
            },
            .als => try l.importAls(),
            .save => {
                if (!l.same_folder) for (l.project.media.items) |m| {
                    defer _ = l.done_steps.fetchAdd(1, .release);
                    const src = try std.fmt.allocPrint(l.gpa, "{s}/{s}", .{ l.old_folder, m.path.slice() });
                    defer l.gpa.free(src);
                    const dst = try std.fmt.allocPrint(l.gpa, "{s}/{s}", .{ l.path, m.path.slice() });
                    defer l.gpa.free(dst);
                    cwd.copyFile(src, cwd, dst, l.io, .{ .make_path = true, .replace = true }) catch |e| switch (e) {
                        error.FileNotFound => std.log.warn("media file missing, not copied: {s}", .{src}),
                        else => return e,
                    };
                };
                try io_mod.project_file.save(l.gpa, l.io, cwd, l.path, &l.project);
                _ = l.done_steps.fetchAdd(1, .release);
            },
            .open => {
                const r = try loadProject(l.gpa, l.io, l.path, l);
                l.project = r.project;
                l.store = r.store;
                l.store_owned = true;
            },
        }
    }

    /// After a render: CREDITS.txt next to the output when the song uses library sounds (media
    /// with a `.licence.json` sidecar), and the licence warnings in the result.
    fn credits(l: *Long) !void {
        const gpa = l.gpa;
        var files: std.ArrayList([]const u8) = .empty;
        defer files.deinit(gpa);
        for (l.project.media.items) |*m| {
            var used = false;
            for (l.project.tracks.items) |t| for (t.clips.items) |c| {
                used = used or c.media == m.id;
            };
            if (used) try files.append(gpa, m.path.slice());
        }
        const cwd = Io.Dir.cwd();
        var pd = cwd.openDir(l.io, l.old_folder, .{}) catch return;
        defer pd.close(l.io);
        var col = try sounds.credits.collect(gpa, l.io, pd, files.items);
        defer col.deinit(gpa);
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        var s: Stringify = .{ .writer = &aw.writer };
        const r = l.job.req.render_offline;
        try s.beginObject();
        try s.objectField("ok");
        try s.write(true);
        try s.objectField("path");
        try s.write(l.path);
        try s.objectField("start");
        try s.write(r.range.start);
        try s.objectField("end");
        try s.write(r.range.end);
        if (col.licences.len > 0) {
            const out_dir = std.fs.path.dirname(l.path) orelse ".";
            var od = try cwd.openDir(l.io, out_dir, .{});
            defer od.close(l.io);
            try sounds.credits.writeFile(gpa, l.io, od, col.licences);
            var w = try sounds.credits.check(gpa, col.licences);
            defer w.deinit(gpa);
            const cpath = try std.fs.path.join(gpa, &.{ out_dir, sounds.credits.file_name });
            defer gpa.free(cpath);
            try s.objectField("credits");
            try s.beginObject();
            try s.objectField("file");
            try s.write(cpath);
            try s.objectField("sounds");
            try s.write(col.licences.len);
            try s.objectField("worst");
            try s.write(@tagName(w.worst));
            try s.objectField("needs_confirmation");
            try s.write(w.needsConfirmation());
            try s.objectField("warnings");
            try s.beginArray();
            for (w.items) |it| {
                const lic = &col.licences[it.index];
                try s.write(.{ .title = lic.title, .author = lic.author, .licence = lic.licence_id, .severity = @tagName(it.severity), .reasons = it.reasons });
            }
            try s.endArray();
            try s.endObject();
            l.message = try std.fmt.allocPrint(gpa, "Rendered {s}; {s} lists {d} sound(s){s}", .{ std.fs.path.basename(l.path), sounds.credits.file_name, col.licences.len, if (w.needsConfirmation()) " — check licence warnings" else "" });
        } else {
            l.message = try std.fmt.allocPrint(gpa, "Rendered {s}", .{std.fs.path.basename(l.path)});
        }
        try s.endObject();
        l.result_json = try aw.toOwnedSlice();
    }

    /// `.als` → new project folder (media copied/converted, project.json saved) → loaded store.
    fn importAls(l: *Long) !void {
        const gpa = l.gpa;
        var r = try io_mod.als.importAls(gpa, l.io, l.old_folder, l.path);
        defer r.report.deinit();
        errdefer r.project.deinit(gpa);
        try io_mod.project_file.save(gpa, l.io, Io.Dir.cwd(), l.path, &r.project);
        l.steps = @intCast(@max(1, r.project.media.items.len));
        const store = try gpa.create(io_mod.MediaStore);
        errdefer gpa.destroy(store);
        store.* = io_mod.MediaStore.init(gpa, l.io);
        errdefer store.deinit();
        _ = try io_mod.project_file.loadMediaProgress(gpa, l.io, Io.Dir.cwd(), l.path, &r.project, store, &l.done_steps);
        var clips: usize = 0;
        for (r.project.tracks.items) |t| clips += t.clips.items.len;
        const rep = &r.report;
        l.result_json = try std.json.Stringify.valueAlloc(gpa, .{
            .ok = true,
            .path = l.path,
            .als = l.old_folder,
            .creator = rep.creator,
            .tempo_bpm = rep.tempo_bpm,
            .time_sig = rep.time_sig,
            .tracks = r.project.tracks.items.len,
            .clips = clips,
            .counts = rep.counts,
            .skipped = rep.lines,
            .missing = rep.missing,
        }, .{});
        l.message = try std.fmt.allocPrint(gpa, "Imported {s}: {d} tracks, {d} clips; {d} note(s), {d} sample(s) missing", .{ std.fs.path.basename(l.old_folder), r.project.tracks.items.len, clips, rep.lines.len, rep.missing.len });
        l.project = r.project;
        l.store = store;
        l.store_owned = true;
    }

    const Loaded = struct { project: core.Project, store: *io_mod.MediaStore };

    /// Load project.json + every media file into a new store (any thread).
    fn loadProject(gpa: std.mem.Allocator, io: Io, path: []const u8, progress: ?*Long) !Loaded {
        const cwd = Io.Dir.cwd();
        var p = try io_mod.project_file.load(gpa, io, cwd, path);
        errdefer p.deinit(gpa);
        if (progress) |l| l.steps = @intCast(@max(1, p.media.items.len));
        const store = try gpa.create(io_mod.MediaStore);
        errdefer gpa.destroy(store);
        store.* = io_mod.MediaStore.init(gpa, io);
        errdefer store.deinit();
        const missing = try io_mod.project_file.loadMediaProgress(gpa, io, cwd, path, &p, store, if (progress) |l| &l.done_steps else null);
        if (missing > 0) std.log.warn("{d} media file(s) missing in {s}", .{ missing, path });
        return .{ .project = p, .store = store };
    }
};

fn hasProjectAt(io: Io, folder: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ folder, io_mod.project_file.json_name }) catch return false;
    Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

/// New project folder for an imported set: `<dir of current project>/<set name>.3daw`, with
/// " 2", " 3"… when taken.
fn alsFolder(gpa: std.mem.Allocator, io: Io, current: []const u8, als_path: []const u8) ![]u8 {
    const base = std.fs.path.dirname(current) orelse ".";
    const stem = std.fs.path.stem(als_path);
    var k: usize = 1;
    while (k < 1000) : (k += 1) {
        const f = if (k == 1) try std.fmt.allocPrint(gpa, "{s}/{s}.3daw", .{ base, stem }) else try std.fmt.allocPrint(gpa, "{s}/{s} {d}.3daw", .{ base, stem, k });
        Io.Dir.cwd().access(io, f, .{}) catch return f;
        gpa.free(f);
    }
    return error.AlreadyExists;
}
