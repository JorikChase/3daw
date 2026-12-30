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
pub const collab = @import("collab");
pub const sanitize = @import("sanitize.zig");
pub const plugin_ctl = @import("plugin_ctl.zig");
pub const appcore = @import("appcore");
const eq_ctl = appcore.eq_ctl;
pub const log = @import("log.zig");
pub const netdiag = @import("netdiag.zig");
pub const panels = @import("panels.zig");
pub const autorec = appcore.autorec;
pub const build_id: []const u8 = @import("app_build").build_id;
/// The app version (R32: sent in the collab handshake and shown to peers).
pub const app_version: []const u8 = @import("app_build").version;
pub const plugins = @import("plugins");
pub const ui = @import("ui");
pub const Summaries = @import("summaries.zig").Summaries;
const Heard = @import("heard_ctl.zig").Heard;
pub const audiofile = @import("audiofile.zig");
pub const sounds_ctl = @import("sounds_ctl.zig");
pub const reverse_ctl = @import("reverse_ctl.zig");
pub const consolidate_ctl = @import("consolidate_ctl.zig");
pub const rack_ctl = @import("rack_ctl.zig");
/// File dialogs (src/platform/file_dialog.zig): native with a window, the stub headless / in tests.
pub const file_dialog = @import("platform").file_dialog;
pub const palette = @import("palette.zig");
pub const places_ctl = @import("places_ctl.zig");
pub const session_ctl = @import("session_ctl.zig");
/// Settings ▸ Audio / Record / MIDI (R25): settings.zon, devices, microphone permission.
pub const settings_ctl = @import("settings_ctl.zig");
/// D111 ⌘R render dialog: settings per project + the render job.
pub const render_ctl = @import("render_ctl.zig");
pub const live_ctl = @import("live_ctl.zig");
pub const link_ctl = @import("link_ctl.zig");
pub const devtools_ctl = @import("devtools_ctl.zig");
/// D112 continual updates (Settings ▸ Updates; src/app/update.zig is the logic).
pub const update_ctl = @import("update_ctl.zig");
/// D199 seamless update handoff (`--resume <handoff.json>`).
pub const handoff = @import("handoff.zig");
pub const update = @import("update");
/// D119 crash recovery: backup snapshots of unsaved work, the offer after a crash.
pub const recovery = @import("recovery.zig");
pub const recovery_ctl = @import("recovery_ctl.zig");
pub const history_ctl = @import("history_ctl.zig");
/// D120 missing media: find files again, relink, replace (io/media_search.zig does the matching).
pub const missing_ctl = @import("missing_ctl.zig");
pub const links_ctl = @import("links_ctl.zig");
pub const test_hooks = @import("test_hooks.zig");
fn testHook(point: []const u8) void {
    test_hooks.hit(point);
}

test {
    _ = audiofile;
    _ = palette;
    _ = sanitize;
    _ = log;
    _ = panels;
    _ = autorec;
    _ = @import("inst_ctl.zig");
    _ = @import("dropouts.zig");
    _ = rack_ctl;
    _ = reverse_ctl;
    _ = consolidate_ctl;
    _ = settings_ctl;
    _ = devtools_ctl;
    _ = update_ctl;
    _ = handoff;
    _ = recovery;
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
    /// Co-editing transport (A11: n0 relays by default; tests use `.local` or `.offline`).
    collab_network: collab.Network = .n0,
    /// Co-editing identity; null = generated per run ("u-<hex>") / $USER.
    user_id: ?[]const u8 = null,
    user_name: ?[]const u8 = null,
    /// Plugin catalog scan, cache and crash-marker paths, extra entries (tests).
    plugins: plugin_ctl.Options = .{},
    /// A test / scripted run (--prefs, scratch HOME): no automatic update checks (D112).
    test_run: bool = false,
    /// D116: new files get one MIDI and one audio track (the app; tests and scripts start empty).
    starter_tracks: bool = false,
    /// The command line after argv[0] (kept for a relaunch after an update; must outlive the App).
    args: []const []const u8 = &.{},
    /// ⌘K local samples folder (D50); null = ~/Music/3DAW Samples (created if missing).
    samples_folder: ?[]const u8 = null,
    /// User panel folder (D53); null = ~/Library/Application Support/3DAW/panels.
    panels_dir: ?[]const u8 = null,
    /// Folder of settings.zon (Settings ▸ Audio / Record / MIDI); null = nothing read or written.
    settings_dir: ?[]const u8 = null,
    /// D119 crash-recovery backups (`<prefs>/recovery`); null = off (tests).
    recovery_dir: ?[]const u8 = null,
    /// D120 automatic search for missing media also looks in ~/Music, ~/Desktop, ~/Downloads
    /// (tests turn it off: they must not walk the user's folders).
    missing_search_home: bool = true,
};

pub const Role = enum { none, host, guest };

/// A UI drag (knob, fader, point) while shared: streamed with `Session.drag`, committed once
/// with `release` when no new value came for `drag_release_ns`.
const SharedDrag = struct { key: u64, cmd: core.Command, last_ns: i96 };
const drag_release_ns: i96 = 150 * std.time.ns_per_ms;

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
    /// R27 H4: the History panel's A/B renders.
    hist_ab: history_ctl.Ab = .{},
    media: *io_mod.MediaStore,
    /// Replaced stores, freed once the engine no longer reads graphs older than `seq`.
    retiring: std.ArrayList(Retiring) = .empty,
    /// The running long job (render/save/open) and the ones waiting behind it.
    long: ?*Long = null,
    long_queue: std.ArrayList(*mcp.Job) = .empty,
    /// Counter for `project_new` session folders.
    new_count: u32 = 0,
    /// D116 (from Options): new files get one MIDI and one audio track.
    starter_tracks: bool = false,
    ui_jobs: std.ArrayList(*UiJob) = .empty,
    sounds: sounds_ctl.SoundCtl,
    /// ⌘K local samples (D50): the user's samples folder + this project's media, searched like
    /// sounds (no network), dropped like sounds.
    samples: sounds_ctl.SoundCtl,
    sample_locals: [2]sounds.Local = undefined,
    sample_srcs: [2]sounds.Source = undefined,
    sample_dirs: [2]?Io.Dir = .{ null, null },
    sample_paths: [2][]u8 = .{ &.{}, &.{} },
    sample_n: usize = 0,
    samples_folder: ?[]const u8 = null,
    panels_dir: ?[]const u8 = null,
    // ---- Reverb: panel data and per-device analysis state
    // ---- D79 analysis devices: panel data, per-device analysis state (heap), last frame time
    /// Plugin editor gestures in progress (begin seen, no end yet).
    gestures: std.ArrayList(core.project.ParamAddr) = .empty,
    /// Device whose editor is docked in the UI's editor area (D54), its host view and rect.
    docked: ?core.Id = null,
    dock_host: ?plugins.editor.View = null,
    dock_rect: ?ui.types.Rect4 = null,
    pal: palette.Palette = undefined,
    /// D117 browser Places: the user's folders, indexed (places_ctl.zig).
    places: places_ctl.Places = undefined,
    /// True while MCP jobs run (file dialogs then answer from the stub).
    in_mcp: bool = false,
    // ---- co-editing (WS-M)
    session: ?*collab.Session = null,
    role: Role = .none,
    ticket: ?[]u8 = null,
    user_id: [40]u8 = undefined,
    user_id_len: usize = 0,
    user_name: [48]u8 = undefined,
    user_name_len: usize = 0,
    collab_network: collab.Network = .n0,
    shared_drag: ?SharedDrag = null,
    /// M5 MIDI: owns the batch payload of `shared_drag.cmd` (the UI's copy lives one frame).
    drag_store: core.project.CommandStore = .{},
    had_overlay: bool = false,
    last_peers: usize = 0,
    last_rejected: u64 = 0,
    /// R32: version refusals already reported.
    last_refusals: usize = 0,
    last_path: @FieldType(collab.ConnInfo, "path") = .unknown,
    /// Plugin state blobs applied to live instances after they arrived (device, state path).
    applied_states: std.ArrayList(struct { device: core.Id, path: core.Name }) = .empty,
    diag: netdiag.Diag = .{},
    /// Media whose transfer start/end was logged.
    media_logged: std.ArrayList(struct { id: core.MediaId, done: bool }) = .empty,
    /// Values the sanitizer had to fix in remote state (tests, status).
    sanitized: u64 = 0,
    peers_raw: []collab.Presence = &.{},
    ui_peers: std.ArrayList(ui.types.Peer) = .empty,
    // ---- collab polish (docs/collab/polish.md)
    /// Chat + notes as of `extra_rev` (refreshed when the document changes).
    extra: ?collab.Extra = null,
    extra_rev: u64 = std.math.maxInt(u64),
    ui_chat: std.ArrayList(ui.types.ChatLine) = .empty,
    ui_media: std.ArrayList(ui.types.MediaWait) = .empty,
    /// Chat messages already seen (panel opened) and the count of others' messages at that time.
    chat_seen: usize = 0,
    /// Open per-user undo group while shared (`applyGrouped` / `applyStep` key), closed per frame.
    shared_group: ?u64 = null,
    last_link: @FieldType(collab.Link, "state") = .none,
    // ---- plugins (WS-P)
    plugs: plugin_ctl.PluginCtl = undefined,
    live_loader: plugin_ctl.PluginCtl.Loader = undefined,
    off_loader: plugin_ctl.PluginCtl.Loader = undefined,
    /// Status-line message (also in MCP status_get) and its severity for the UI.
    msg_buf: [240]u8 = undefined,
    msg_len: usize = 0,
    msg_severity: ui.types.Severity = .info,
    msg_ns: i96 = 0,
    conn_buf: [400]u8 = undefined,
    engine: *engine.Engine,
    /// Owned path of the current project folder (relative to cwd or absolute).
    folder: []u8,
    /// project.revision last published to the engine (null = force).
    published_rev: ?u64 = null,
    audio_running: bool = false,
    /// M4: CoreMIDI input (opened with the audio device), polled for new sources now and then.
    midi_in: ?*engine.midi_in.Input = null,
    midi_refresh_frame: u32 = 0,
    meters: [engine.engine.max_tracks]mcp.Meter = undefined,
    /// Takes that failed to commit (reported in the log; counted for tests).
    take_errors: u64 = 0,
    /// The shared app core (src/appcore): request handling, status, automation recording,
    /// takes, session, EQ controller. Points at this App's project, history, media and engine.
    core: appcore.Core = undefined,
    settings: settings_ctl.Settings = .{},
    upd: update_ctl.State = .{},
    /// D119 crash recovery (recovery_ctl.zig).
    rec: recovery_ctl.State = .{},
    /// D120 missing media (missing_ctl.zig).
    miss: missing_ctl.State = .{},
    /// D132 links to other projects (links_ctl.zig).
    links: links_ctl.State = .{},
    /// D139 Ableton Link (link_ctl.zig).
    lk: link_ctl.State = .{},
    /// Developer panels: in-process MCP calls, log tail, tickets (devtools_ctl.zig)
    dt: devtools_ctl.State = .{},
    /// The window (null = headless: ui_* MCP tools answer Unsupported).
    win: ?*ui.Window = null,
    summaries: Summaries,
    /// D192: clip waveforms after the tools.
    heard: Heard,
    /// R: background renders of reversed samples (reverse_ctl.zig).
    reverser: reverse_ctl.Reverse,
    /// D173 ⌘J with audio: the background render (consolidate_ctl.zig).
    consolidator: consolidate_ctl.Consolidate,
    /// Every media of the project has its summary (set each uiStep; readable from any thread).
    summaries_ready: std.atomic.Value(bool) = .init(false),

    pub fn create(gpa: std.mem.Allocator, io: Io, opt: Options) !*App {
        const app = try gpa.create(App);
        errdefer gpa.destroy(app);
        const media = try gpa.create(io_mod.MediaStore);
        errdefer gpa.destroy(media);
        media.* = io_mod.MediaStore.init(gpa, io);
        errdefer media.deinit();
        const st = settings_ctl.load(gpa, io, opt.settings_dir);
        errdefer if (st.path) |p| gpa.free(p);
        const rate = opt.sample_rate orelse if (st.sample_rate > 0 and opt.device != .none) st.sample_rate else null;
        const e = try engine.Engine.create(gpa, .{ .io = io, .device = opt.device, .sample_rate = rate, .output_ceiling_db = opt.output_ceiling_db, .buffer_frames = st.setup.buffer_frames });
        errdefer e.destroy();
        e.applySetup(st.setup) catch {}; // no device yet: only stored
        const folder = try gpa.dupe(u8, opt.project_folder);
        errdefer gpa.free(folder);
        app.* = .{ .gpa = gpa, .io = io, .media = media, .engine = e, .folder = folder, .summaries = Summaries.init(gpa), .heard = .{ .gpa = gpa }, .reverser = .{ .gpa = gpa }, .consolidator = .{ .gpa = gpa }, .sounds = sounds_ctl.SoundCtl.init(gpa, io, opt.sound_sources), .samples = sounds_ctl.SoundCtl.init(gpa, io, &.{}) };
        app.samples_folder = opt.samples_folder;
        app.panels_dir = opt.panels_dir;
        app.pal = palette.Palette.init(app);
        app.places = places_ctl.Places.init(gpa);
        app.plugs = try plugin_ctl.PluginCtl.init(gpa, io, opt.plugins);
        app.plugs.folder = app.folder;
        app.plugs.engine = e;
        app.core = appcore.Core.init(gpa, io, &app.project, &app.history, &app.media, e, app.coreHost());
        app.settings = st;
        app.core.rec_prefs = settings_ctl.loadRecordPrefs(gpa, io, &app.settings);
        app.live_loader = .{ .ctl = &app.plugs, .offline = false };
        app.off_loader = .{ .ctl = &app.plugs, .offline = true };
        e.setPluginLoader(app.live_loader.loader());
        if (opt.plugins.scan) app.plugs.startScan();
        update_ctl.init(app, st.update_auto, st.update_live, opt.settings_dir, opt.test_run, opt.args);
        if (opt.test_run) {
            test_hooks.enabled = true; // D119 crash tests (TDAW_TEST_CRASH)
            core.history.persist.hook = test_hooks.hit; // "snapshot": history records written, refs not yet
        }
        app.starter_tracks = opt.starter_tracks;
        app.miss.search_home = opt.missing_search_home;
        app.collab_network = opt.collab_network;
        {
            const uid = opt.user_id orelse blk: {
                var h = std.hash.Wyhash.init(@truncate(@as(u96, @bitCast(Io.Clock.real.now(io).nanoseconds))));
                h.update(std.mem.asBytes(&std.c.getpid()));
                break :blk std.fmt.bufPrint(&app.user_id, "u-{x:0>16}", .{h.final()}) catch unreachable;
            };
            const n = @min(uid.len, app.user_id.len);
            std.mem.copyForwards(u8, app.user_id[0..n], uid[0..n]);
            app.user_id_len = n;
            const nm = opt.user_name orelse if (std.c.getenv("USER")) |u| std.mem.span(u) else "3DAW";
            const k = @min(nm.len, app.user_name.len);
            @memcpy(app.user_name[0..k], nm[0..k]);
            app.user_name_len = k;
        }
        if (hasProject(io, opt.project_folder)) {
            try app.openProject(opt.project_folder);
        } else {
            app.project.name = core.Name.from(std.fs.path.stem(opt.project_folder));
            if (opt.starter_tracks) try core.project.addStarterTracks(&app.project, gpa);
            _ = try core.project.ensureMain(&app.project, gpa);
            try e.setProjectDir(Io.Dir.cwd(), folder);
            try app.syncEngine();
        }
        recovery_ctl.init(app, opt.recovery_dir);
        link_ctl.init(app, st.link_on, st.link_start_stop);
        return app;
    }

    pub fn destroy(app: *App) void {
        const gpa = app.gpa;
        update_ctl.deinit(app); // joins a check / install
        app.reverser.deinit(); // joins reverse renders reading the media store
        app.consolidator.deinit();
        devtools_ctl.deinit(app); // joins a ticket upload
        recovery_ctl.deinit(app, true); // clean quit: this session's backup goes
        missing_ctl.deinit(app); // joins a media search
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
        app.closeSession();
        app.ui_peers.deinit(gpa);
        app.ui_chat.deinit(gpa);
        app.ui_media.deinit(gpa);
        if (app.extra) |*x| x.deinit();
        app.media_logged.deinit(gpa);
        app.gestures.deinit(gpa);
        app.applied_states.deinit(gpa);
        app.sounds.deinit();
        app.closeSampleSources();
        app.samples.deinit();
        app.places.deinit();
        app.pal.deinit();
        app.undockEditor();
        if (app.win) |w| w.deinit();
        app.heard.deinit(); // joins a render reading MediaStore buffers
        app.summaries.deinit(); // joins builds reading MediaStore buffers
        app.engine.destroy(); // before any MediaStore (and frees plugin instances)
        link_ctl.deinit(app); // after the engine: the audio thread reads it
        if (app.midi_in) |m| m.destroy(); // after the engine: the audio thread reads its ring
        app.plugs.deinit(); // clean exit: crash markers cleared
        app.core.deinit(); // after the engine: the EQ controller reads its boxes
        app.history.deinit(gpa);
        app.hist_ab.deinit(gpa);
        app.drag_store.deinit(gpa);
        app.project.deinit(gpa);
        app.media.deinit();
        gpa.destroy(app.media);
        for (app.retiring.items) |r| {
            r.store.deinit();
            gpa.destroy(r.store);
        }
        app.retiring.deinit(gpa);
        gpa.free(app.folder);
        if (app.settings.path) |p| gpa.free(p);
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
        if (app.midi_in == null) {
            app.midi_in = engine.midi_in.Input.create(app.gpa) catch |e| blk: {
                std.log.warn("MIDI input unavailable: {t}", .{e});
                break :blk null;
            };
            if (app.midi_in) |m| app.engine.setMidiInput(&m.ring);
        }
        try app.engine.start();
        app.audio_running = true;
        settings_ctl.syncMidiPorts(app);
        settings_ctl.logDevices(app);
    }

    // ------------------------------------------------------------ per-frame work

    /// One UI-thread frame without a window: MCP jobs, recorded takes, engine sync.
    /// `main` calls this at ~120 Hz; the windowed build calls the UI between steps 1 and 2.
    pub fn frame(app: *App, mailbox: *mcp.Mailbox) void {
        app.in_mcp = true; // file dialogs raised by MCP work use the stub (never a panel on screen)
        _ = mcp.service(mailbox, app.io, mcp.Host.of(App, app), .{});
        app.in_mcp = false;
        app.pollLong();
        app.pollSounds();
        devtools_ctl.poll(app);
        app.pollShared();
        app.pollPlugins();
        app.pollMidiIn();
        update_ctl.poll(app);
        app.core.poll();
        link_ctl.poll(app); // D139: tempo both ways, peers; the headless clock
        app.syncEngine() catch |e| std.log.err("engine publish failed: {t}", .{e});
        app.freeRetired();
        recovery_ctl.poll(app);
        missing_ctl.poll(app);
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

    /// Publish now even if the revision did not move (media relinked in place).
    pub fn forcePublishPub(app: *App) !void {
        return app.forcePublish();
    }

    fn forcePublish(app: *App) !void {
        app.published_rev = null;
        try app.syncEngine();
    }

    /// Several commands as one undo step (same `key`); in a shared session each is its own op.
    /// `sync` false defers the engine publish (call `syncEngine` after the last one).
    pub fn applyGrouped(app: *App, c: core.Command, group: u64, sync: bool) !core.project.Applied {
        if (app.session) |s| {
            app.releaseDrag();
            try app.sharedGroup(s, group);
            const r = try s.apply(c, app.userId());
            try app.refreshShared(sync);
            return r;
        }
        const r = try app.history.do(app.gpa, &app.project, c, group);
        if (sync) try app.syncEngine();
        return r;
    }

    /// Shared: commands with the same non-zero key are one undo step for this user (R6 U2).
    /// A different key (or a plain command, undo, the end of the frame) closes the open group.
    fn sharedGroup(app: *App, s: *collab.Session, group_key: u64) !void {
        if (app.shared_group) |g| {
            if (g == group_key and group_key != 0) return;
            s.endGroup(app.userId());
            app.shared_group = null;
        }
        if (group_key == 0) return;
        try s.beginGroup(app.userId());
        app.shared_group = group_key;
    }

    fn closeSharedGroup(app: *App) void {
        const s = app.session orelse return;
        if (app.shared_group != null) s.endGroup(app.userId());
        app.shared_group = null;
    }

    /// D146: a change that is not an undo step (a tempo taken from the Link session): solo it
    /// is folded into the history as a silent node (no undo step; History, as for any change
    /// made outside it), shared it is a `sys:` change (on no user's undo stack).
    pub fn applyUntracked(app: *App, c: core.Command) !core.project.Applied {
        if (app.session) |s| {
            const r = try s.applySys(c, "link");
            try app.refreshShared(true);
            return r;
        }
        const r = try app.project.apply(app.gpa, c);
        try app.syncEngine();
        return r;
    }

    // ------------------------------------------------------------ mcp.Host methods

    pub fn applyCommand(app: *App, c: core.Command) !core.project.Applied {
        log.crumb("command {t}", .{c});
        if (app.session) |s| {
            app.closeSharedGroup();
            app.releaseDrag();
            const r = try s.apply(c, app.userId());
            try app.refreshShared(true);
            return r;
        }
        const r = try app.history.do(app.gpa, &app.project, c, 0);
        try app.syncEngine();
        return r;
    }

    // ---- M4 mixer
    /// One command of a multi-command edit: solo, `key` merges them into one undo step; shared,
    /// each is its own per-user step.
    fn applyStep(app: *App, c: core.Command, step_key: u64) !core.project.Applied {
        if (app.session) |s| {
            try app.sharedGroup(s, step_key);
            app.releaseDrag();
            const r = try s.apply(c, app.userId());
            try app.refreshShared(true);
            return r;
        }
        const r = try app.history.do(app.gpa, &app.project, c, step_key);
        try app.syncEngine();
        return r;
    }

    // ---- end M4 mixer

    /// Apply a command from the UI with a coalesce key (one undo step per drag).
    pub fn applyCoalesced(app: *App, c: core.Command, coalesce: u64) !core.project.Applied {
        if (app.core.rec.armed and coalesce != 0) app.core.recordEdit(c, coalesce);
        return app.applyEdit(c, coalesce);
    }

    /// `applyCoalesced` without automation recording (the core records UI edits itself).
    fn applyEdit(app: *App, c: core.Command, coalesce: u64) !core.project.Applied {
        if (app.session) |s| {
            if (coalesce == 0) return app.applyCommand(c);
            if (app.shared_drag) |d| if (d.key != coalesce) app.releaseDrag();
            try s.drag(c, app.userId()); // validates; streams ≤ 60 Hz to peers
            app.shared_drag = .{ .key = coalesce, .cmd = try app.drag_store.keep(app.gpa, c), .last_ns = Io.Timestamp.now(app.io, .awake).nanoseconds };
            // heard and seen locally right away, on top of the shared view
            _ = try app.project.apply(app.gpa, c);
            try app.forcePublish();
            return .{};
        }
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
        if (app.session) |s| {
            app.closeSharedGroup();
            app.releaseDrag();
            const ok = switch (dir) {
                .undo => try s.undo(app.userId()),
                .redo => try s.redo(app.userId()),
            };
            try app.refreshShared(true);
            link_ctl.afterHistory(app); // D146
            return ok;
        }
        const ok = try app.core.localHistoryStep(dir == .redo);
        link_ctl.afterHistory(app); // D146
        return ok;
    }

    pub fn projectJson(app: *App, s: *Stringify) !void {
        try mcp.writeProjectJson(s, &app.project);
    }

    pub fn status(app: *App) mcp.Status {
        const s = app.engine.snapshot();
        const tm = s.trackMeters();
        for (tm, 0..) |m, i| app.meters[i] = .{ .track = m.id, .peak_db = .{ dsp.linToDb(m.peak[0]), dsp.linToDb(m.peak[1]) } };
        var out: mcp.Status = .{
            .playhead = s.playhead,
            .playing = s.playing,
            .recording = s.recording,
            .loop_on = app.core.loop.on,
            .punch_in = app.core.punch_in,
            .punch_out = app.core.punch_out,
            .metronome = app.core.metro_on,
            .loop_start = app.core.loop.start,
            .loop_end = app.core.loop.end,
            .meters = app.meters[0..tm.len],
            .auto_record = app.core.rec.armed,
            .job = if (app.long) |l| .{ .kind = l.job.kindName(), .progress = l.fraction(), .queued = @intCast(app.long_queue.items.len) } else null,
            .message = if (app.msg_len > 0) app.msg_buf[0..app.msg_len] else null,
            .build_id = build_id,
        };
        session_ctl.status(app, &s, &out);
        out.audio = settings_ctl.mcpStatus(app, &s);
        out.app = update_ctl.mcpStatus(app);
        out.project = recovery_ctl.mcpStatus(app);
        return out;
    }

    pub fn importAudio(app: *App, path: []const u8) !core.MediaId {
        const cwd = Io.Dir.cwd();
        const id = try io_mod.project_file.importWav(app.gpa, app.io, cwd, path, cwd, app.folder, &app.project, app.media);
        if (app.session != null) {
            const sid = try app.shareMedia(id);
            try app.refreshShared(true);
            return sid;
        }
        try app.forcePublish();
        return id;
    }

    // ---- Native instruments (inst_ctl.zig)

    /// The project media holding the audio file at `path`: an existing media with the same name
    /// and the same bytes is reused (dragging one sample onto many pads copies it once), else
    /// the file is imported (WAV directly, other formats decoded first).
    pub fn mediaForFile(app: *App, path: []const u8) !core.MediaId {
        const cwd = Io.Dir.cwd();
        const want = std.fs.path.basename(path);
        const is_wav = std.ascii.endsWithIgnoreCase(path, ".wav");
        if (is_wav) {
            const src = cwd.readFileAlloc(app.io, path, app.gpa, .limited(1 << 31)) catch |e| return e;
            defer app.gpa.free(src);
            for (app.project.media.items) |m| {
                const base = std.fs.path.basename(m.path.slice());
                const dash = std.mem.indexOfScalar(u8, base, '-') orelse continue;
                const tail = base[dash + 1 ..];
                if (!(std.mem.eql(u8, tail, want) or (want.len > 30 and std.mem.endsWith(u8, want, tail)))) continue;
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                const abs = std.fmt.bufPrint(&pb, "{s}/{s}", .{ app.folder, m.path.slice() }) catch continue;
                const have = cwd.readFileAlloc(app.io, abs, app.gpa, .limited(1 << 31)) catch continue;
                defer app.gpa.free(have);
                if (std.mem.eql(u8, have, src)) return m.id;
            }
            return app.importAudio(path);
        }
        return app.importDecoded(path);
    }

    /// Generated audio (factory instrument samples) as project media named "<name>.wav": reused
    /// when the project already has it, else written once into the project's media folder.
    pub fn generatedMedia(app: *App, name: []const u8, chans: []const []const f32, rate: u32) !core.MediaId {
        var nb: [80]u8 = undefined;
        const suffix = try std.fmt.bufPrint(&nb, "-{s}.wav", .{name});
        for (app.project.media.items) |m| if (std.mem.endsWith(u8, m.path.slice(), suffix)) return m.id;
        const next: core.MediaId = @intCast(app.project.media.items.len + 1);
        var rb: [96]u8 = undefined;
        const rel = try std.fmt.bufPrint(&rb, "{s}/{d:0>4}{s}", .{ io_mod.project_file.media_dir, next, suffix });
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const abs = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ app.folder, rel });
        const cwd = Io.Dir.cwd();
        var db: [std.fs.max_path_bytes]u8 = undefined;
        try cwd.createDirPath(app.io, try std.fmt.bufPrint(&db, "{s}/{s}", .{ app.folder, io_mod.project_file.media_dir }));
        try io_mod.wav.writeFile(app.gpa, app.io, cwd, abs, chans, rate, .f32);
        const frames = if (chans.len > 0) chans[0].len else 0;
        const id = try app.project.addMedia(app.gpa, rel, @floatFromInt(rate), @intCast(@min(chans.len, 255)), frames);
        _ = try app.media.putCopy(id, @floatFromInt(rate), chans);
        if (app.session != null) {
            const sid = try app.shareMedia(id);
            try app.refreshShared(true);
            return sid;
        }
        try app.forcePublish();
        return id;
    }

    pub fn instrument(app: *App, r: mcp.InstRequest, a: std.mem.Allocator, s: *Stringify) !void {
        switch (r.op) {
            .rack_load, .rack_swap, .rack_pad_set, .rack_state => return rack_ctl.handle(app, r, a, s),
            else => {},
        }
        return @import("inst_ctl.zig").handle(app, r, a, s);
    }

    pub fn renderOffline(app: *App, r: mcp.Range, out_path: []const u8) !void {
        if (r.end <= r.start) return error.BadValue;
        _ = try engine.renderOfflineTo(app.gpa, app.io, &app.project, app.media, .{ .start = r.start, .end = r.end }, Io.Dir.cwd(), out_path);
    }

    /// Save into `path` (a `name.3daw` folder). Saving to another folder copies the media
    /// files there, and the app continues in the new folder (Save As).
    /// Save As: the project's media and, after them, every media file a step of the history
    /// uses (`history_media`), so the new project's undo and history resolve them too. A file
    /// already copied is not copied twice; a missing one is logged and skipped.
    pub fn copyMediaTo(gpa: std.mem.Allocator, io: Io, from: []const u8, to: []const u8, current: []const core.project.Media, history_media: []const core.project.Media, done: ?*std.atomic.Value(u32)) !usize {
        const cwd = Io.Dir.cwd();
        var copied: usize = 0;
        for ([2][]const core.project.Media{ current, history_media }, 0..) |list, li| for (list) |m| {
            defer if (done) |d| {
                _ = d.fetchAdd(1, .release);
            };
            const src = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ from, m.path.slice() });
            defer gpa.free(src);
            const dst = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ to, m.path.slice() });
            defer gpa.free(dst);
            if (li == 1) if (cwd.access(io, dst, .{})) |_| continue else |_| {};
            cwd.copyFile(src, cwd, dst, io, .{ .make_path = true, .replace = true }) catch |e| switch (e) {
                error.FileNotFound => {
                    std.log.warn("media file missing, not copied: {s}", .{src});
                    continue;
                },
                else => return e,
            };
            copied += 1;
        };
        return copied;
    }

    /// D132 follow-up: what `copyMediaTo` copies besides the project's own media (owned).
    fn historyMediaFor(app: *App) []core.project.Media {
        if (app.session != null or app.history.tree == null) return &.{};
        return app.history.mediaEver(app.gpa) catch |e| {
            std.log.warn("save as: history media not read ({t}); only the current media are copied", .{e});
            return &.{};
        };
    }

    /// Save As names the set after its file, as Live does (click-through test 2026-12-18: the
    /// title bar and the reopened file still said "Untitled-7").
    fn saveAsName(path: []const u8) []const u8 {
        return std.fs.path.stem(std.mem.trimEnd(u8, path, "/"));
    }

    pub fn saveProject(app: *App, path: []const u8) !void {
        const gpa = app.gpa;
        const cwd = Io.Dir.cwd();
        const same = std.mem.eql(u8, std.mem.trimEnd(u8, path, "/"), std.mem.trimEnd(u8, app.folder, "/"));
        if (!same) {
            const hm = app.historyMediaFor();
            defer gpa.free(hm);
            _ = try copyMediaTo(gpa, app.io, app.folder, path, app.project.media.items, hm, null);
        }
        io_mod.media_search.fingerprintAll(path, &app.project); // D120: to find them again
        if (!same) app.project.name = core.Name.from(saveAsName(path));
        try io_mod.project_file.save(gpa, app.io, cwd, path, &app.project);
        const was_untitled = app.isUntitled();
        if (!same and !was_untitled) recovery_ctl.beforeSaveAs(app); // R27 H3: the old file keeps its history
        if (!same) try app.setFolder(path);
        history_ctl.afterSave(app, path, same, was_untitled); // R27 H3: Save As is a branch
        recovery_ctl.markSaved(app, app.project.revision);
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
        _ = try core.project.ensureMain(&l.project, app.gpa);
        try app.install(l.project, l.store, path);
    }

    /// Swap in a loaded project + store (UI thread). The old store retires until the engine
    /// has moved past every graph that points into it.
    /// Fails only before anything is swapped (then the caller still owns `p` and `store`).
    fn install(app: *App, p: core.Project, store: *io_mod.MediaStore, path: []const u8) !void {
        const gpa = app.gpa;
        if (app.session != null) app.closeSession(); // a different project: stop sharing this one
        try app.retiring.ensureUnusedCapacity(gpa, 1);
        try app.setFolder(path);
        app.engine.transport(.stop) catch {};
        const old = app.media;
        app.media = store;
        app.project.deinit(gpa);
        app.project = p;
        recovery_ctl.resetHistory(app);
        recovery_ctl.openHistory(app); // R27: undo survives quit and reopen
        recovery_ctl.markSaved(app, app.project.revision); // opened (a recovery marks it unsaved)
        app.core.loop = .{};
        // MediaIds restart in the new project: drop summaries keyed by the old ids (joins
        // builds still reading the old store).
        app.summaries.reset();
        app.heard.reset();
        if (app.win) |w| if (@hasField(ui.Window, "media")) w.media.clearRetainingCapacity();
        // ids restart in the new project: drop view state keyed by the old ones (UX audit F11)
        if (app.win) |w| if (@hasField(ui.Window, "view")) w.view.forgetProject();
        app.engine.transport(.{ .set_loop = app.core.loop }) catch {};
        app.syncPanels();
        // From here the swap is done and must not fail. If the publish fails, the old graph keeps
        // playing, so the old store is kept until exit.
        if (app.forcePublish()) {
            app.retiring.appendAssumeCapacity(.{ .store = old, .seq = app.engine.publishedSeq() });
        } else |e| {
            std.log.err("engine publish after open failed: {t}", .{e});
            app.retiring.appendAssumeCapacity(.{ .store = old, .seq = std.math.maxInt(u64) });
        }
        app.freeRetired();
        missing_ctl.afterOpen(app); // D120: media that did not load
        links_ctl.afterOpen(app); // D132/D133: linked projects moved?
    }

    /// mcp.Host `media_missing` (D120).
    pub fn mediaMissing(app: *App, r: mcp.host.MissingRequest, s: *Stringify) !void {
        return missing_ctl.mcpRequest(app, r, s);
    }

    /// D119: a recovered project (recovery_ctl.restore) swapped in like an open.
    pub fn installRecovered(app: *App, p: core.Project, store: *io_mod.MediaStore, path: []const u8) !void {
        return app.install(p, store, path);
    }

    /// D199: restores unsaved edits + full R27 undo history from a seamless update handoff
    /// checkpoint before the window opens (silent — no recovery modal).
    pub fn applyHandoffProject(app: *App, cp: *const handoff.Checkpoint) void {
        if (cp.recovery_dir.len > 0) {
            recovery_ctl.restoreHandoff(app, cp.recovery_dir) catch |e| {
                std.log.warn("handoff: recovery restore failed ({t}); opening saved folder", .{e});
                if (cp.project_folder.len > 0 and hasProject(app.io, cp.project_folder)) {
                    app.openProject(cp.project_folder) catch {};
                }
            };
        } else if (cp.project_folder.len > 0 and !std.mem.eql(u8, cp.project_folder, app.folder) and hasProject(app.io, cp.project_folder)) {
            app.openProject(cp.project_folder) catch |e| std.log.warn("handoff: open failed ({t})", .{e});
        }
    }

    /// D199: restores transport, view scroll/zoom/selection, active workflow guide and
    /// multiplayer connection after the window opens.
    pub fn applyHandoffView(app: *App, cp: *const handoff.Checkpoint) void {
        app.core.syncLoop();
        if (cp.playhead > 0) app.engine.transport(.{ .locate = cp.playhead }) catch {};
        if (app.win) |w| {
            const v = &w.view;
            if (cp.sel_track != 0 and app.project.trackIndex(cp.sel_track) != null) v.sel_track = cp.sel_track;
            if (cp.sel_clip != 0) v.sel_clip = cp.sel_clip;
            if (cp.sel_device != 0) v.sel_device = cp.sel_device;
            if (std.math.isFinite(cp.ppq) and cp.ppq > 0) v.ppq = cp.ppq;
            if (std.math.isFinite(cp.scroll_x) and cp.scroll_x >= 0) v.scroll_x = cp.scroll_x;
            if (std.math.isFinite(cp.scroll_y) and cp.scroll_y >= 0) v.scroll_y = cp.scroll_y;
            v.bottom = if (cp.bottom == @intFromEnum(ui.view.Bottom.piano)) .piano else .devices;
            if (cp.guide_active) ui.view.guide_ui.start(v, cp.guide_idx, cp.guide_step);
        }
        if (cp.collab_host) {
            var arena = std.heap.ArenaAllocator.init(app.gpa);
            defer arena.deinit();
            _ = app.sessionShare(arena.allocator()) catch |e| std.log.warn("handoff: collab re-share failed ({t})", .{e});
        } else if (cp.collab_ticket.len > 0) {
            app.startUiLong(.{ .session_join = .{ .ticket = cp.collab_ticket } }) catch |e| std.log.warn("handoff: collab re-join failed ({t})", .{e});
        }
        if (cp.playing) app.engine.transport(.play) catch {};
        app.say("Updated to 3DAW {s} — resumed right where you left off", .{app_version});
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
        if (app.starter_tracks) try core.project.addStarterTracks(&p, app.gpa);
        _ = try core.project.ensureMain(&p, app.gpa);
        try app.install(p, store, folder);
        return folder;
    }

    // ------------------------------------------------------------ long jobs (worker threads)

    /// mcp.Host: take over render/save/open. Runs now if nothing else is, else queues.
    pub fn beginLong(app: *App, job: *mcp.Job) !bool {
        log.crumb("long job {s}", .{job.kindName()});
        std.log.info("job {s} started", .{job.kindName()});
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

    /// After an `.als` import (main thread, the catalog is ours): append to the job message how
    /// many plug-ins came across and which of them are not installed here.
    fn notePlugins(app: *App, l: *Long) void {
        var total: usize = 0;
        var with_state: usize = 0;
        var missing: std.ArrayList(u8) = .empty;
        defer missing.deinit(app.gpa);
        var n_missing: usize = 0;
        for (l.project.tracks.items) |t| for (t.devices.items) |d| {
            if (d.kind != .plugin) continue;
            total += 1;
            with_state += @intFromBool(d.plugin.state_path.len > 0);
            if (app.plugs.find(d.plugin.format, d.plugin.uid.slice()) != null) continue;
            n_missing += 1;
            if (n_missing <= 4) missing.print(app.gpa, "{s}{s}", .{ if (n_missing > 1) ", " else "", d.plugin.name.slice() }) catch {};
        };
        if (total == 0) return;
        const more = if (n_missing > 4) "…" else "";
        const msg = if (n_missing == 0)
            std.fmt.allocPrint(app.gpa, "{s}; {d} plug-in(s), {d} with their Live settings", .{ l.message, total, with_state })
        else
            std.fmt.allocPrint(app.gpa, "{s}; {d} plug-in(s), {d} not installed: {s}{s}", .{ l.message, total, n_missing, missing.items, more });
        const m = msg catch return;
        app.gpa.free(l.message);
        l.message = m;
    }

    /// mcp.Host (job_cancel) and the palette: cancel the running long job.
    pub fn cancelLong(app: *App) !bool {
        const l = app.long orelse return false;
        l.cancel();
        app.say("Canceling {s}…", .{l.job.kindName()});
        return true;
    }

    /// D130: the track menu's Freeze Track / Unfreeze Track / Flatten.
    fn trackRender(app: *App, track: core.Id, op: @FieldType(@FieldType(ui.types.Request, "track_render"), "op")) !void {
        switch (op) {
            .freeze => try app.startUiLong(.{ .render_track = .{ .track = track, .op = .freeze } }),
            .unfreeze => _ = try app.applyCommand(.{ .unfreeze_track = .{ .track = track } }),
            .flatten => _ = try app.applyCommand(.{ .flatten_track = .{ .track = track } }),
        }
    }

    /// Freeze / bounce done (main thread): the rendered audio becomes project media (shared with
    /// peers in a session), then one command applies it.
    fn finishTrack(app: *App, l: *Long) !void {
        const re = l.xr.?;
        const x = l.track_req;
        const t = app.project.findTrack(x.track) orelse return error.NotFound;
        var nb: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&nb, "{s} {s}.wav", .{ t.name.slice()[0..@min(t.name.slice().len, 24)], if (x.op == .freeze) "freeze" else "bounce" });
        var id = try io_mod.project_file.addMediaWav(app.gpa, app.io, Io.Dir.cwd(), app.folder, &app.project, app.media, name, l.track_wav);
        if (app.session != null) id = try app.shareMedia(id);
        const start = engine.export_.trackStart(re, l.track_range_start, app.project.tempo_bpm);
        const m = app.project.findMedia(id) orelse return error.NotFound;
        const length = core.time.sampleToTick(@as(f64, @floatFromInt(m.frames)) / m.sample_rate * app.project.sample_rate, app.project.tempo_bpm, app.project.sample_rate) + 1;
        _ = try app.applyCommand(switch (x.op) {
            .freeze => .{ .set_track_freeze = .{ .track = x.track, .media = id, .start = start } },
            .bounce => .{ .apply_bounce = .{ .track = x.track, .media = id, .start = start, .length = length, .with_fx = x.with_fx } },
        });
        l.result_json = try std.json.Stringify.valueAlloc(app.gpa, .{ .ok = true, .track = x.track, .media = id, .start = start, .frames = m.frames, .op = @tagName(x.op) }, .{});
        l.message = try std.fmt.allocPrint(app.gpa, "{s} {s}", .{ if (x.op == .freeze) "Froze" else "Bounced", t.name.slice() });
    }

    fn finishLong(app: *App, l: *Long, err_in: ?anyerror) void {
        var err = err_in;
        if (err == null) switch (l.kind) {
            .render, .mixdown, .stems, .rdialog => {},
            .track => app.finishTrack(l) catch |e| {
                err = e;
            },
            .als => if (blk: {
                app.notePlugins(l);
                // our own project (imported, opened): it gets a main track if it has none; a
                // joined project is the host's and stays as it is
                _ = core.project.ensureMain(&l.project, app.gpa) catch |e| break :blk e;
                break :blk app.install(l.project, l.store, l.path);
            }) {
                l.project = .{};
                l.store_owned = false;
            } else |e| {
                err = e;
            },
            .save => {
                const was_untitled = app.isUntitled();
                if (!l.same_folder and !was_untitled) recovery_ctl.beforeSaveAs(app); // R27 H3: the old file keeps its history
                if (!l.same_folder) app.setFolder(l.path) catch |e| {
                    err = e;
                };
                if (err == null and !l.same_folder) app.project.name = l.project.name; // the title follows the new file
                if (err == null) history_ctl.afterSave(app, l.path, l.same_folder, was_untitled); // R27 H3: Save As is a branch
                if (err == null) recovery_ctl.markSaved(app, l.project.revision);
                // D120: the fingerprints the save computed (not a change of the project)
                if (err == null) for (l.project.media.items) |sm| for (app.project.media.items) |*am| {
                    if (am.id == sm.id and am.hash == 0 and std.mem.eql(u8, am.path.slice(), sm.path.slice())) {
                        am.bytes = sm.bytes;
                        am.hash = sm.hash;
                    }
                };
                if (app.session) |sess| if (l.same_folder) sess.save() catch {}; // project.loro with history
            },
            .open, .aaf => if (blk: {
                _ = core.project.ensureMain(&l.project, app.gpa) catch |e| break :blk e;
                break :blk app.install(l.project, l.store, l.path);
            }) {
                l.project = .{}; // owned by the app now
                l.store_owned = false;
            } else |e| {
                err = e; // nothing was swapped: l.destroy frees the loaded project + store
            },
            .join => if (app.install(l.project, l.store, l.path)) {
                l.project = .{};
                l.store_owned = false;
                app.session = l.session;
                l.session = null;
                app.role = .guest;
                app.startDiag();
                std.log.info("session: joined as {s} into {s}", .{ app.userId(), app.folder });
                app.refreshShared(true) catch {};
            } else |e| {
                err = e;
            },
        };
        if (l.kind == .rdialog) if (app.win) |w| ui.render.finished(&w.view, err == null);
        if (err) |e| {
            if (l.kind == .join and e == error.PeerTooOld) {
                app.sayErr("Could not join: the host runs an older 3DAW (from before version checks). Nothing was shared. Ask them to update 3DAW, then join again.", .{});
            } else if (l.kind == .join and e == error.Incompatible) {
                app.sayErr("Could not join: your 3DAW and the host's are too far apart to work together. Whoever runs the older version should update. Nothing was shared.", .{});
            } else app.say("{s} failed: {t}", .{ l.job.kindName(), e });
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
            .open_aaf => |o| .{ .open_aaf = .{ .path = try a.dupe(u8, o.path), .folder = if (o.folder) |f| try a.dupe(u8, f) else null } },
            .session_join => |o| .{ .session_join = .{ .ticket = try a.dupe(u8, std.mem.trim(u8, o.ticket, " \t\r\n")), .folder = if (o.folder) |f| try a.dupe(u8, f) else null } },
            .export_mixdown => |x| .{ .export_mixdown = .{ .range = x.range, .path = try a.dupe(u8, x.path), .opts = x.opts } },
            .export_stems => |x| .{ .export_stems = .{ .range = x.range, .dir = try a.dupe(u8, x.dir), .tracks = try a.dupe(core.Id, x.tracks), .fx = x.fx, .post_fader = x.post_fader, .include_mix = x.include_mix, .opts = x.opts } },
            .render_track => |x| blk: {
                var y = x;
                y.clips = try a.dupe(core.Id, x.clips);
                break :blk .{ .render_track = y };
            },
            .render_export => |x| blk: {
                var y = x;
                y.tracks = try a.dupe(core.Id, x.tracks);
                y.path = try a.dupe(u8, x.path);
                y.settings.folder = try a.dupe(u8, x.settings.folder);
                break :blk .{ .render_export = y };
            },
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
        app.sayLevel(.info, fmt, args);
    }

    pub fn sayWarn(app: *App, comptime fmt: []const u8, args: anytype) void {
        app.sayLevel(.warn, fmt, args);
    }

    pub fn sayErr(app: *App, comptime fmt: []const u8, args: anytype) void {
        app.sayLevel(.err, fmt, args);
    }

    fn sayLevel(app: *App, sev: ui.types.Severity, comptime fmt: []const u8, args: anytype) void {
        const m = std.fmt.bufPrint(&app.msg_buf, fmt, args) catch blk: {
            break :blk app.msg_buf[0..];
        };
        app.msg_len = m.len;
        app.msg_severity = sev;
        app.msg_ns = Io.Timestamp.now(app.io, .awake).nanoseconds;
        switch (sev) {
            .info => std.log.info("{s}", .{m}),
            .warn => std.log.warn("{s}", .{m}),
            .err => std.log.warn("{s}", .{m}), // shown to the user as an error; not a program error
        }
    }

    /// ⌘K "Reveal logs in Finder": the current log file selected in Finder.
    pub fn revealLogs(app: *App) !void {
        const target = if (log.isOpen()) log.path() else if (log.dir().len > 0) log.dir() else return app.sayWarn("No log file this run", .{});
        var child = try std.process.spawn(app.io, .{ .argv = &.{ "/usr/bin/open", "-R", target } });
        _ = child.wait(app.io) catch {};
    }

    pub fn severity(app: *const App) ui.types.Severity {
        return app.msg_severity;
    }

    /// Per frame: plugin idle / latency → republish, sandbox crashes, finished scan, D46 sandbox
    /// commands for plugins that were loaded when the app last died.
    fn pollPlugins(app: *App) void {
        const f = app.plugs.frame(app.engine);
        if (f.crashed) |name| app.sayErr("Plugin {s} crashed (sandboxed): it is silent until reloaded", .{name});
        if (f.rejected) |name| app.sayWarn("Plugin {s} did not accept its saved settings: kept as a placeholder (passes audio, settings kept). Freezing it is not possible either; freeze the track in Live and import the audio", .{name.slice()});
        for (f.touches) |t| app.pluginTouch(t);
        app.followDockResize();
        if (f.rescanned) app.engine.slots.plugins.retryFailed();
        if (f.republish or f.rescanned) app.forcePublish() catch |e| std.log.err("engine publish failed: {t}", .{e});
        if (app.plugs.pending_sandbox.items.len > 0) {
            const ids = app.plugs.pending_sandbox.toOwnedSlice(app.gpa) catch return;
            defer app.gpa.free(ids);
            for (ids) |d| {
                _ = app.applyCommand(.{ .set_plugin_sandbox = .{ .device = d, .on = true } }) catch continue;
                app.sayWarn("A plugin was loaded when 3DAW last quit unexpectedly: it now runs sandboxed", .{});
            }
        }
    }

    pub fn message(app: *const App) []const u8 {
        return app.msg_buf[0..app.msg_len];
    }

    // ------------------------------------------------------------ sounds (⌘K)

    /// palette_drop / palette_run of a sound: download (with licence sidecar) on a worker, then
    /// import into media and add a clip at `at` on `track` (null = a new track) in `pollSounds`.
    pub fn dropSound(app: *App, sound_key: u64, track: ?core.Id, at: core.Tick) !void {
        return app.dropFrom(&app.sounds, sound_key, track, at);
    }

    /// A local sample (D50 `.sample` rows): copied with its sidecar (or as the user's own), then
    /// imported like a sound.
    pub fn dropSample(app: *App, sample_key: u64, track: ?core.Id, at: core.Tick) !void {
        return app.dropFrom(&app.samples, sample_key, track, at);
    }

    fn dropFrom(app: *App, ctl: *sounds_ctl.SoundCtl, sound_key: u64, track: ?core.Id, at: core.Tick) !void {
        return app.dropFromTo(ctl, sound_key, track, at, 0);
    }

    /// `scene` ≠ 0: into that Session slot of `track` (D188).
    fn dropFromTo(app: *App, ctl: *sounds_ctl.SoundCtl, sound_key: u64, track: ?core.Id, at: core.Tick, scene: core.Id) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest = try std.fmt.bufPrint(&buf, "{s}/.downloads", .{app.folder});
        ctl.startDownload(sound_key, dest, track, at, scene) catch |e| {
            if (e == error.SoundGone) app.say("That sound is no longer in the list", .{});
            return e;
        };
        app.say("Downloading…", .{});
    }

    /// (Re)open the local sample sources: the samples folder and this project's media folder.
    pub fn sampleSources(app: *App) void {
        var mb: [std.fs.max_path_bytes]u8 = undefined;
        const media_dir = std.fmt.bufPrint(&mb, "{s}/media", .{app.folder}) catch return;
        if (app.sample_n > 0 and std.mem.eql(u8, app.sample_paths[app.sample_n - 1], media_dir)) return;
        app.closeSampleSources();
        var ub: [std.fs.max_path_bytes]u8 = undefined;
        const user = app.samples_folder orelse blk: {
            const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else break :blk null;
            break :blk std.fmt.bufPrint(&ub, "{s}/Music/3DAW Samples", .{home}) catch null;
        };
        const cwd = Io.Dir.cwd();
        for ([_]?[]const u8{ user, media_dir }) |maybe| {
            const path = maybe orelse continue;
            cwd.createDirPath(app.io, path) catch {};
            const d = cwd.openDir(app.io, path, .{ .iterate = true }) catch continue;
            const owned = app.gpa.dupe(u8, path) catch {
                d.close(app.io);
                continue;
            };
            const i = app.sample_n;
            app.sample_dirs[i] = d;
            app.sample_paths[i] = owned;
            app.sample_locals[i] = .{ .io = app.io, .gpa = app.gpa, .dir = d, .path = owned };
            app.sample_srcs[i] = app.sample_locals[i].asSource();
            app.sample_n += 1;
        }
        app.samples.fixed = app.sample_srcs[0..app.sample_n];
    }

    fn closeSampleSources(app: *App) void {
        // searches hold the sources: let them finish first
        app.samples.deinit();
        app.samples = sounds_ctl.SoundCtl.init(app.gpa, app.io, &.{});
        for (app.sample_dirs[0..app.sample_n], app.sample_paths[0..app.sample_n]) |*d, pth| {
            if (d.*) |dd| dd.close(app.io);
            d.* = null;
            app.gpa.free(pth);
        }
        app.sample_n = 0;
    }

    pub fn pollSounds(app: *App) void {
        app.pollCtl(&app.sounds);
        app.pollCtl(&app.samples);
    }

    fn pollCtl(app: *App, ctl: *sounds_ctl.SoundCtl) void {
        var done: std.ArrayList(*sounds_ctl.Task) = .empty;
        defer done.deinit(app.gpa);
        ctl.poll(&done);
        for (done.items) |t| {
            defer t.destroy();
            if (t.err) |e| {
                app.sayErr("{s} \"{s}\" failed: {t}", .{ @tagName(t.kind), t.result.title, e });
                continue;
            }
            switch (t.kind) {
                .preview => if (ctl.previewCurrent(t)) if (t.audio) |d| {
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
        _ = try app.placeMedia(id, name, t.track, t.at, t.scene);
        try app.forcePublish();
        app.say("Added \"{s}\" by {s} ({s})", .{ t.result.title, t.result.author, t.result.terms.id });
    }

    // ------------------------------------------------------------ automation recording (M3)

    /// An edit from a plugin's own editor (WS-P `drainTouches`): a begin…end gesture records
    /// (touch/latch) like a knob drag; a change outside a gesture is the plugin changing itself
    /// (preset, linked params): the panel shows it on the next query, nothing is recorded.
    fn pluginTouch(app: *App, t: plugin_ctl.PluginCtl.Touch) void {
        const addr: core.project.ParamAddr = .{ .owner = t.device, .param = t.param };
        log.crumb("plugin touch {d}/{d}", .{ t.device, t.param });
        switch (t.phase) {
            .begin => {
                if (app.win) |w| if (@hasField(ui.Window, "view")) w.view.rows.touched.note(addr); // D192: offered first as a tool row
                app.gestures.append(app.gpa, addr) catch {};
                app.paramTouch(addr, t.value, .begin);
            },
            .change => {
                for (app.gestures.items) |g| if (g.eql(addr)) return app.paramTouch(addr, t.value, .change);
            },
            .end => for (app.gestures.items, 0..) |g, i| if (g.eql(addr)) {
                _ = app.gestures.swapRemove(i);
                app.paramTouch(addr, t.value, .end);
                return;
            },
        }
    }

    // ---- M3 display: live values, parameter names/text

    // ---- docked plugin editors (D54)
    //
    // The app owns a plain host NSView (`plugins.editor.View`) inside the window's content view;
    // the plugin's editor goes into it at (0, 0) (`openEditorInView`), and WS-D's
    // `Window.dockView(host, rect)` places the host where the UI's editor area is (y-flip there).
    // Plugin-initiated resizes (`takeEditorResize`, polled per frame) grow/shrink the host rect.
    // Sandboxed plugins cannot be embedded across processes: they keep a floating window.

    /// `dock_editor{device, rect}`: dock (or move/resize) an in-process plugin's editor.
    pub fn dockEditor(app: *App, device: core.Id, rect: ui.types.Rect4) !void {
        const w = app.win orelse return error.Unsupported;
        const inst = app.engine.pluginInstance(device) orelse return error.NotLoaded;
        if (app.docked != null and app.docked.? != device) app.undockEditor();
        if (app.docked == null) {
            if (inst.isSandboxed()) {
                try inst.openEditor(); // D54: floating window
                app.say("{s} runs sandboxed: its editor opens in its own window", .{inst.name});
                return;
            }
            const host = plugins.editor.View.create(w.contentView() orelse return error.Unsupported, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h });
            errdefer host.destroy();
            try inst.openEditorInView(host.nsView() orelse return error.Unsupported, .{ .w = rect.w, .h = rect.h });
            app.dock_host = host;
            app.docked = device;
        } else {
            _ = inst.setEditorRect(.{ .w = rect.w, .h = rect.h });
        }
        app.dock_rect = rect;
        w.dockView(app.dock_host.?.nsView() orelse return error.Unsupported, rect);
    }

    /// Plugin-initiated resize (per frame): the host view follows, keeping its top-left corner.
    fn followDockResize(app: *App) void {
        const d = app.docked orelse return;
        const w = app.win orelse return;
        const inst = app.engine.pluginInstance(d) orelse return app.undockEditor();
        const sz = inst.takeEditorResize() orelse return;
        var r = app.dock_rect orelse return;
        r.w = @floatFromInt(sz[0]);
        r.h = @floatFromInt(sz[1]);
        app.dock_rect = r;
        w.dockView(app.dock_host.?.nsView().?, r);
    }

    /// Last docked rect (tests, UI): the editor's area in window points.
    pub fn dockedRect(app: *const App) ?ui.types.Rect4 {
        return if (app.docked != null) app.dock_rect else null;
    }

    pub fn undockEditor(app: *App) void {
        const d = app.docked orelse return;
        if (app.engine.pluginInstance(d)) |inst| inst.closeEditor();
        if (app.dock_host) |h| {
            if (app.win) |w| w.dockView(h.nsView().?, null);
            h.destroy();
        }
        app.dock_host = null;
        app.dock_rect = null;
        app.docked = null;
    }

    // ------------------------------------------------------------ Tune (D82, D87)

    /// mcp.Host `tune_analyse` / `tune_learn` / `tune_forget` / `tune_curve`.
    pub fn tune(app: *App, r: mcp.TuneRequest, a: std.mem.Allocator, s: *Stringify) !void {
        switch (r) {
            .analyse => |x| {
                const res = try app.core.tuneAnalyse(x.device, x.clip);
                try s.write(.{ .ok = true, .clips = res.clips, .notes = res.notes });
            },
            .learn => |x| {
                const c = try app.core.tuneLearn(x.device);
                try s.write(.{ .ok = true, .learned = c != null, .curve = if (c) |cc| @as([]const f32, &cc) else &[_]f32{} });
            },
            .forget => |x| {
                try app.core.tuneForget(x.device);
                try s.write(.{ .ok = true });
            },
            .preset => |x| {
                const pr = core.fx.tunePreset(x.name) orelse return error.UnknownPreset;
                const loc = app.project.findDevice(x.device) orelse return error.NotFound;
                if (app.project.tracks.items[loc.track].devices.items[loc.device].kind != .tune) return error.BadValue;
                const group = 0x5450_5245_0000_0000 | @as(u64, @intFromPtr(pr)) & 0xffff_ffff; // "TPRE"
                for (pr.set) |kv| _ = try app.core.applyGrouped(.{ .set_fx_param = .{ .device = x.device, .param = kv[0], .value = kv[1] } }, group, false);
                try s.write(.{ .ok = true, .preset = pr.name });
            },
            .curve => |x| {
                const pts = app.core.tunec.curve(x.device, x.clip) orelse return error.NotAnalysed;
                const step = @max(1, pts.len / @max(1, x.max_points));
                const n = (pts.len + step - 1) / step;
                const fr = try a.alloc(i64, n);
                const mi = try a.alloc(f32, n);
                const cf = try a.alloc(f32, n);
                for (0..n) |i| {
                    fr[i] = pts[i * step].frame;
                    mi[i] = pts[i * step].midi;
                    cf[i] = pts[i * step].conf;
                }
                const loc = app.project.findDevice(x.device) orelse return error.NotFound;
                var notes: std.ArrayList(core.project.TuneNote) = .empty;
                for (app.project.tracks.items[loc.track].tune_notes.items) |nt| if (nt.device == x.device and nt.clip == x.clip) try notes.append(a, nt);
                try s.write(.{ .ok = true, .frames = fr, .midi = mi, .conf = cf, .notes = notes.items });
            },
        }
    }

    // ------------------------------------------------------------ EQ v2 (D61)

    /// mcp.Host `eq_add_band` / `eq_remove_band` / `eq_solo` / `eq_analyzer`.
    pub fn eq(app: *App, r: mcp.EqRequest, a: std.mem.Allocator, s: *Stringify) !void {
        const P = core.project;
        switch (r) {
            .add => |x| {
                const loc = app.project.findDevice(x.device) orelse return error.NotFound;
                const d = &app.project.tracks.items[loc.track].devices.items[loc.device];
                if (d.kind != .eq) return error.BadValue;
                const free = for (d.eq, 0..) |b, i| {
                    if (!b.on) break i;
                } else return error.NoFreeBand;
                const v: P.EqBand = .{
                    .on = true,
                    .kind = x.kind,
                    .freq_hz = x.freq_hz,
                    .gain_db = if (P.eqHasGain(x.kind)) x.gain_db else 0,
                    .q = x.q orelse if (P.eqIsCut(x.kind)) 0.7071 else 1,
                    .slope_db = x.slope_db,
                    .place = x.place,
                    .dyn = x.dyn,
                    .dyn_thresh_db = x.dyn_thresh_db,
                    .dyn_range_db = x.dyn_range_db,
                };
                _ = try app.applyCommand(.{ .set_eq_band = .{ .device = x.device, .band = @intCast(free), .value = v } });
                try s.write(.{ .ok = true, .band = free });
            },
            .config_patch => |x| {
                const loc = app.project.findDevice(x.device) orelse return error.NotFound;
                var cfg = app.project.tracks.items[loc.track].devices.items[loc.device].eq_cfg;
                var diag: mcp.codec.Diag = .{};
                try mcp.codec.mergeValue(P.EqConfig, &cfg, x.value, &diag);
                const cmd: core.Command = .{ .set_eq_config = .{ .device = x.device, .value = cfg } };
                _ = try app.applyCommand(cmd);
                try s.write(.{ .ok = true, .command = mcp.codec.commandName(cmd) });
            },
            .remove => |x| {
                if (x.band >= P.eq_bands) return error.BadValue;
                _ = try app.applyCommand(.{ .set_eq_band = .{ .device = x.device, .band = x.band, .value = .{} } });
                try s.write(.{ .ok = true, .band = x.band });
            },
            .solo => |x| {
                if (x.band) |b| if (b >= P.eq_bands) return error.BadValue;
                if (!app.core.eqc.solo(x.device, x.band)) return error.NotFound;
                try s.write(.{ .ok = true, .solo = x.band });
            },
            .analyzer => |x| {
                const loc = app.project.findDevice(x.device) orelse return error.NotFound;
                const d = &app.project.tracks.items[loc.track].devices.items[loc.device];
                if (d.kind != .eq) return error.BadValue;
                const cols: u16 = std.math.clamp(x.cols, 8, ui.types.eq_max_cols);
                const fr = try a.create(ui.types.EqFrame);
                fr.* = .{};
                const live = app.core.eqc.frame(x.device, &d.eq_cfg, cols, false, fr);
                const n: usize = cols;
                const freqs = try a.alloc(f64, n);
                const curve = try a.alloc(f64, n);
                for (freqs, 0..) |*f, i| f.* = @sqrt(dsp.analyzer.colFreq(@floatFromInt(i), n) * dsp.analyzer.colFreq(@as(f32, @floatFromInt(i)) + 1, n));
                dsp.eq.curveDb(&d.eq, d.eq_cfg.gain_scale, app.project.sample_rate, freqs, curve);
                const round = struct {
                    fn r1(al: std.mem.Allocator, xs: []const f32) ![]f32 {
                        const o = try al.alloc(f32, xs.len);
                        for (o, xs) |*y, v| y.* = @round(v * 10) / 10;
                        return o;
                    }
                };
                const curve32 = try a.alloc(f32, n);
                for (curve32, curve) |*y, v| y.* = @floatCast(@round(v * 100) / 100);
                const fq = try a.alloc(f32, n);
                for (fq, freqs) |*y, v| y.* = @floatCast(@round(v));
                const box = app.engine.slots.eqs.find(x.device);
                const lat: u32 = if (box) |b| engine.graph.eq2.EqBox.latencyOf(&d.eq_cfg, d.bypass, b.kern) else 0;
                const pk = fr.out_peak;
                try s.write(.{
                    .device = x.device,
                    .live = live,
                    .phase = @tagName(d.eq_cfg.phase),
                    .latency = lat,
                    .freq_hz = fq,
                    .curve_db = curve32,
                    .pre_db = if (fr.has_pre) try round.r1(a, fr.pre[0..n]) else null,
                    .post_db = if (fr.has_post) try round.r1(a, fr.post[0..n]) else null,
                    .peak_db = if (fr.has_post) try round.r1(a, fr.peak[0..n]) else null,
                    .other_db = if (fr.has_other) try round.r1(a, fr.other[0..n]) else null,
                    .collide = if (fr.has_other) try round.r1(a, fr.collide[0..n]) else null,
                    .dyn_db = try round.r1(a, &fr.dyn_db),
                    .out_peak_db = [2]f32{ if (pk[0] > 0) @round(200 * std.math.log10(pk[0])) / 10 else -150, if (pk[1] > 0) @round(200 * std.math.log10(pk[1])) / 10 else -150 },
                });
            },
        }
    }

    // ------------------------------------------------------------ panels (D53)

    /// mcp.Host `panel_get` / `panel_set` / `panel_suggest`.
    pub fn panel(app: *App, r: mcp.PanelRequest, a: std.mem.Allocator, s: *Stringify) !void {
        switch (r.op) {
            .get => {
                const f = try panels.get(a, app.io, app.folder, app.panels_dir, r.uid);
                if (f) |x| try s.write(.{ .found = true, .uid = r.uid, .scope = @tagName(x.scope), .path = x.path, .zon = x.text }) else try s.write(.{ .found = false, .uid = r.uid });
            },
            .set => switch (try panels.set(a, app.io, app.folder, app.panels_dir, r.uid, r.zon, if (r.scope == .project) .project else .user)) {
                .path => |pth| {
                    std.log.info("panel {s} written: {s}", .{ r.uid, pth });
                    // live in the window right away (the watcher would pick up the user file too)
                    if (app.win) |w| w.view.panels.set(r.uid, try a.dupeZ(u8, r.zon)) catch {};
                    try s.write(.{ .ok = true, .uid = r.uid, .path = pth });
                },
                .err => |e| try s.write(.{ .ok = false, .uid = r.uid, .errors = e }),
            },
            .suggest => {
                for (app.engine.pluginBoxes()) |b| if (std.mem.eql(u8, b.uid.slice(), r.uid)) {
                    const ps = try b.inst.params(a);
                    return panels.suggest(a, r.uid, ps, s);
                };
                return error.PluginNotLoaded;
            },
        }
    }

    // ------------------------------------------------------------ co-editing (WS-M)

    pub fn userId(app: *const App) []const u8 {
        return app.user_id[0..app.user_id_len];
    }

    fn identity(app: *const App) collab.Identity {
        return .{ .user_id = app.userId(), .name = app.user_name[0..app.user_name_len] };
    }

    /// mcp.Host / UI `share`: start sharing the open project (seeded from it) and return the
    /// ticket. Sharing again returns the same ticket.
    pub fn sessionShare(app: *App, arena: std.mem.Allocator) ![]const u8 {
        if (app.role == .guest) return error.AlreadyJoined;
        if (app.session == null) {
            // a fresh document for this share (an old project.loro / blob store would mix in
            // the state of an earlier session)
            const cwd = Io.Dir.cwd();
            try cwd.createDirPath(app.io, app.folder);
            var b: [std.fs.max_path_bytes]u8 = undefined;
            cwd.deleteFile(app.io, try std.fmt.bufPrint(&b, "{s}/project.loro", .{app.folder})) catch {};
            cwd.deleteTree(app.io, try std.fmt.bufPrint(&b, "{s}/.collab", .{app.folder})) catch {};
            const sess = try collab.Session.createWith(app.gpa, app.folder, app.identity(), .{ .network = app.collab_network, .version = app_version, .build = build_id });
            errdefer sess.close();
            try sess.seed(&app.project);
            app.ticket = sess.shareTicket(app.gpa) catch |e| switch (e) {
                error.NotShared => null, // offline network: no ticket
                else => return e,
            };
            app.session = sess;
            app.role = .host;
            app.startDiag();
            var rb: [512]u8 = undefined;
            std.log.info("session: sharing as {s}; ticket {s}", .{ app.userId(), if (app.ticket) |t| log.redactTicket(t, &rb) else "(offline)" });
            recovery_ctl.resetHistory(app);
            try app.refreshShared(true);
            app.say("Sharing: {d} peer(s) can join with the link", .{sess.peerCount()});
        }
        return arena.dupe(u8, app.ticket orelse "");
    }

    /// UI / MCP: post to the session chat (stored in the shared document).
    pub fn chatSend(app: *App, text: []const u8) !core.Id {
        const s = app.session orelse return error.NotShared;
        const id = try s.postChat(text);
        app.refreshExtra(s);
        return id;
    }

    /// UI / MCP: replace the shared project notes.
    pub fn notesSet(app: *App, text: []const u8) !void {
        const s = app.session orelse return error.NotShared;
        try s.setNotes(text);
        app.refreshExtra(s);
    }

    /// UI / MCP: work offline (edits queue in the document) or reconnect.
    pub fn sessionOffline(app: *App, on: bool) !void {
        const s = app.session orelse return error.NotShared;
        s.setOffline(on);
    }

    /// mcp.Host `session_collab`.
    pub fn sessionCollab(app: *App, r: mcp.CollabRequest, js: *Stringify) !void {
        switch (r) {
            .chat => try app.sessionChat(js),
            .chat_send => |t| try js.write(.{ .ok = true, .id = try app.chatSend(t) }),
            .notes_set => |t| {
                try app.notesSet(t);
                try js.write(.{ .ok = true });
            },
            .offline => |on| {
                try app.sessionOffline(on);
                try js.write(.{ .ok = true, .offline = on });
            },
        }
    }

    /// MCP `session_chat`: messages (oldest first) and notes as one JSON value.
    pub fn sessionChat(app: *App, js: *Stringify) !void {
        const s = app.session orelse return error.NotShared;
        app.refreshExtra(s);
        try js.beginObject();
        try js.objectField("messages");
        try js.beginArray();
        if (app.extra) |x| for (x.chat) |m| try js.write(.{ .id = m.id, .user_id = m.user_id, .name = m.name, .ts_ms = m.ts_ms, .text = m.text, .mine = std.mem.eql(u8, m.user_id, app.userId()) });
        try js.endArray();
        try js.objectField("notes");
        if (app.extra) |x| try js.write(.{ .text = x.notes.text, .by = x.notes.by, .ts_ms = x.notes.ts_ms }) else try js.write(.{ .text = "", .by = "", .ts_ms = 0 });
        try js.objectField("unread");
        try js.write(app.othersChat() -| app.chat_seen);
        try js.endObject();
    }

    /// mcp.Host / UI `leave_session`: keep the current project locally, fresh local history.
    pub fn sessionLeave(app: *App) !void {
        if (app.session == null) return error.NotShared;
        app.releaseDrag();
        app.refreshShared(true) catch {};
        app.closeSession();
        recovery_ctl.resetHistory(app);
        try app.forcePublish();
        app.say("Left the shared session; working locally", .{});
    }

    fn startDiag(app: *App) void {
        app.diag = .{ .me = app.userId(), .build_id = build_id, .version = app_version };
        app.last_refusals = 0;
        app.media_logged.clearRetainingCapacity();
    }

    fn closeSession(app: *App) void {
        const s = app.session orelse return;
        std.log.info("session: closed ({s})", .{@tagName(app.role)});
        s.save() catch {};
        s.close();
        app.session = null;
        app.role = .none;
        app.shared_drag = null;
        app.had_overlay = false;
        app.last_peers = 0;
        if (app.ticket) |t| app.gpa.free(t);
        app.ticket = null;
        if (app.peers_raw.len > 0) app.gpa.free(app.peers_raw);
        app.peers_raw = &.{};
        app.ui_peers.clearRetainingCapacity();
        if (app.extra) |*x| x.deinit();
        app.extra = null;
        app.extra_rev = std.math.maxInt(u64);
        app.chat_seen = 0;
        app.shared_group = null;
        app.last_link = .none;
    }

    /// Register a local media entry (already in `app.project` + store under `local_id`) with the
    /// session: the file is renamed to a peer-unique name, hashed (BLAKE3) and announced; the
    /// samples are stored again under the shared id. Returns the shared id.
    pub fn shareMediaPub(app: *App, local_id: core.MediaId) !core.MediaId {
        const id = try app.shareMedia(local_id);
        try app.refreshShared(true);
        return id;
    }

    fn shareMedia(app: *App, local_id: core.MediaId) !core.MediaId {
        const s = app.session orelse return local_id;
        const m = (app.project.findMedia(local_id) orelse return error.NotFound).*;
        const cwd = Io.Dir.cwd();
        // "media/NNNN-x.wav" is only unique on this machine: two peers would write the same name
        var tag = std.hash.Wyhash.init(@truncate(@as(u96, @bitCast(Io.Clock.real.now(app.io).nanoseconds))));
        tag.update(app.userId());
        tag.update(m.path.slice());
        const base = std.fs.path.basename(m.path.slice());
        var nb: [64]u8 = undefined;
        const rel = try std.fmt.bufPrint(&nb, "media/{x:0>8}-{s}", .{ @as(u32, @truncate(tag.final())), base[@min(base.len, 5)..] });
        var ob: [std.fs.max_path_bytes]u8 = undefined;
        var nb2: [std.fs.max_path_bytes]u8 = undefined;
        const old_abs = try std.fmt.bufPrint(&ob, "{s}/{s}", .{ app.folder, m.path.slice() });
        const new_abs = try std.fmt.bufPrint(&nb2, "{s}/{s}", .{ app.folder, rel });
        try cwd.rename(old_abs, cwd, new_abs, app.io);
        const id = try s.addMedia(rel, m.sample_rate, m.channels, m.frames);
        if (app.media.get(id) == null) if (app.media.get(local_id)) |b| {
            _ = try app.media.putCopy(id, b.sample_rate, @ptrCast(b.channels));
        };
        return id;
    }

    fn releaseDrag(app: *App) void {
        const d = app.shared_drag orelse return;
        app.shared_drag = null;
        const s = app.session orelse return;
        _ = s.release(d.cmd, app.userId()) catch |e| std.log.debug("drag release rejected: {t}", .{e});
    }

    /// Rebuild the project view from the shared document (+ the local drag in progress + other
    /// users' drags), sanitized, and republish. `force` rebuilds even if nothing changed.
    fn refreshShared(app: *App, force: bool) !void {
        const s = app.session orelse return;
        if (force) app.project.revision = std.math.maxInt(u64); // makes materialize rebuild
        const changed = try s.materialize(&app.project);
        if (!changed and !force and app.shared_drag == null and !app.had_overlay) return;
        if (!changed) {
            // the drag overlay sits on top of an unchanged doc: rebuild from it once more
            app.project.revision = std.math.maxInt(u64);
            _ = try s.materialize(&app.project);
        }
        const doc_rev = app.project.revision;
        const fixed = sanitize.sanitize(&app.project);
        if (fixed > 0) {
            app.sanitized += fixed;
            std.log.warn("shared project: {d} out-of-range value(s) from a peer clamped", .{fixed});
        }
        if (app.shared_drag) |d| _ = app.project.apply(app.gpa, d.cmd) catch {};
        const before = app.project.revision;
        s.overlayDrags(&app.project) catch {};
        app.had_overlay = app.project.revision != before;
        if (app.had_overlay) _ = sanitize.sanitize(&app.project);
        app.project.revision = doc_rev;
        try app.forcePublish();
        app.loadArrivedMedia();
    }

    /// Per frame while shared: network + presence housekeeping, remote changes, drag release.
    fn pollShared(app: *App) void {
        const s = app.session orelse return;
        app.closeSharedGroup();
        {
            const lk = s.link();
            if (lk.state != app.last_link) {
                switch (lk.state) {
                    .reconnecting => app.sayWarn("Connection to the host lost: reconnecting (your edits are kept)", .{}),
                    .offline => app.say("Working offline: edits sync when you reconnect", .{}),
                    .up => if (app.last_link != .none) app.say("Reconnected: {d} queued change(s) syncing", .{lk.pending}),
                    .none => {},
                }
                std.log.info("session: link {s} (pending {d}, reconnects {d})", .{ @tagName(lk.state), lk.pending, lk.reconnects });
                app.last_link = lk.state;
            }
        }
        if (app.shared_drag) |d| if (Io.Timestamp.now(app.io, .awake).nanoseconds - d.last_ns > drag_release_ns) {
            app.releaseDrag();
            app.refreshShared(true) catch |e| std.log.err("shared refresh: {t}", .{e});
            return;
        };
        const changed = s.poll() catch |e| {
            std.log.err("session poll: {t}", .{e});
            return;
        };
        const pc = s.peerCount();
        if (pc != app.last_peers) {
            if (pc > app.last_peers) app.say("A collaborator joined ({d} connected)", .{pc}) else app.sayWarn("A collaborator left ({d} connected)", .{pc});
            app.last_peers = pc;
        }
        var mm: ?*const netdiag.PeerDiag = null;
        app.diag.poll(s, &mm);
        mm = app.diag.nextMismatch();
        app.reportRefusals(s);
        const rej = s.rejectedCount();
        if (rej != app.last_rejected) {
            app.sayWarn("Rejected {d} invalid update(s) from a peer", .{rej - app.last_rejected});
            app.last_rejected = rej;
        }
        if (app.bestConn()) |c| if (c.path != app.last_path) {
            std.log.info("session: connection {s} (RTT {d:.0} ms)", .{ @tagName(c.path), c.rtt_ms });
            app.last_path = c.path;
        };
        app.applyArrivedStates(s);
        if (mm) |p| app.versionHint(p);
        var overlay = false;
        if (s.drags(app.gpa)) |ds| {
            overlay = ds.len > 0;
            collab.Session.freeDrags(app.gpa, ds);
        } else |_| {}
        if (changed or overlay or app.had_overlay) app.refreshShared(overlay) catch |e| std.log.err("shared refresh: {t}", .{e});
        app.loadArrivedMedia();
    }

    /// Media that peers announced arrive as files (by hash); load each into the store once.
    fn loadArrivedMedia(app: *App) void {
        const s = app.session orelse return;
        var loaded = false;
        for (app.project.media.items) |*m| {
            if (app.media.get(m.id) != null) continue;
            const ms = s.mediaStatus(m.id);
            app.logMedia(m, ms);
            if (ms.state != .local) continue;
            var pd = Io.Dir.cwd().openDir(app.io, app.folder, .{}) catch continue;
            defer pd.close(app.io);
            var a = io_mod.wav.readFile(app.gpa, app.io, pd, m.path.slice()) catch continue;
            _ = app.media.put(m.id, @floatFromInt(a.sample_rate), a.channels) catch {
                a.deinit(app.gpa);
                continue;
            };
            loaded = true;
        }
        if (loaded) {
            app.forcePublish() catch {};
            var have: usize = 0;
            for (app.project.media.items) |m| have += @intFromBool(app.media.get(m.id) != null);
            app.say("Media {d}/{d} received", .{ have, app.project.media.items.len });
        }
    }

    /// A peer's plugin state arrives by hash after the instance loaded: apply it once.
    fn applyArrivedStates(app: *App, s: *collab.Session) void {
        for (app.project.tracks.items) |t| for (t.devices.items) |d| {
            if (d.kind != .plugin or d.plugin.state_path.len == 0) continue;
            var done = false;
            for (app.applied_states.items) |a| done = done or (a.device == d.id and std.mem.eql(u8, a.path.slice(), d.plugin.state_path.slice()));
            if (done) continue;
            if (s.blobStatus(d.plugin.state_path.slice()).state != .local) continue;
            const inst = app.engine.pluginInstance(d.id) orelse continue;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ app.folder, d.plugin.state_path.slice() }) catch continue;
            const blob = Io.Dir.cwd().readFileAlloc(app.io, p, app.gpa, .limited(256 << 20)) catch continue;
            defer app.gpa.free(blob);
            inst.setState(blob) catch |e| std.log.warn("plugin state {s}: {t}", .{ p, e });
            app.applied_states.append(app.gpa, .{ .device = d.id, .path = d.plugin.state_path }) catch {};
            std.log.info("plugin state received: {s}", .{d.plugin.state_path.slice()});
        };
    }

    fn logMedia(app: *App, m: *const core.project.Media, ms: collab.MediaStatus) void {
        for (app.media_logged.items) |*e| if (e.id == m.id) {
            if (!e.done and (ms.state == .local or ms.state == .failed)) {
                e.done = true;
                if (ms.state == .local) std.log.info("media: received {s} ({d} bytes)", .{ m.path.slice(), ms.total }) else std.log.warn("media: transfer failed for {s} ({d}/{d} bytes)", .{ m.path.slice(), ms.done, ms.total });
            }
            return;
        };
        if (ms.state == .fetching or ms.state == .failed) {
            std.log.info("media: fetching {s} ({d} bytes)", .{ m.path.slice(), ms.total });
            app.media_logged.append(app.gpa, .{ .id = m.id, .done = false }) catch {};
        }
    }

    /// The best connection to any peer (iroh's selected path): direct beats relay, then lower RTT.
    fn bestConn(app: *App) ?collab.ConnInfo {
        const s = app.session orelse return null;
        const ps = s.peers(app.gpa) catch return null;
        defer app.gpa.free(ps);
        var best: ?collab.ConnInfo = null;
        for (ps) |*p| {
            if (std.mem.eql(u8, p.user_id.slice(), app.userId())) continue;
            const ci = s.connInfo(p.endpoint);
            if (ci.path == .unknown or ci.path == .via_host) continue;
            if (best) |b| {
                if (b.path == .relay and ci.path == .direct) best = ci else if (b.path == ci.path and ci.rtt_ms < b.rtt_ms) best = ci;
            } else best = ci;
        }
        return best;
    }

    /// R32: a gentle hint when a collaborator runs another 3DAW version (they can still co-edit:
    /// what one build does not know shows there as a "needs a newer 3DAW" placeholder).
    fn versionHint(app: *App, p: *const netdiag.PeerDiag) void {
        const v = p.versionStr();
        if (v.len == 0 or std.mem.eql(u8, v, app_version)) {
            app.say("{s} runs build {s}, you run {s}", .{ p.userId(), p.buildId(), build_id });
            return;
        }
        switch (netdiag.cmpVersion(v, app_version)) {
            .lt => app.sayWarn("{s} runs an older 3DAW ({s}; you have {s}). You can work together; anything new shows to them as a placeholder. Suggest they update.", .{ p.userId(), v, app_version }),
            .gt => app.sayWarn("{s} runs a newer 3DAW ({s}; you have {s}). You can work together; anything new shows here as a placeholder. Update 3DAW to see it all.", .{ p.userId(), v, app_version }),
            .eq => app.say("{s} runs 3DAW {s} (build {s})", .{ p.userId(), v, p.buildId() }),
        }
    }

    /// R32: someone could not join (or we could not reach them) because of their version.
    fn reportRefusals(app: *App, s: *collab.Session) void {
        const rs = s.refusals(app.gpa) catch return;
        defer app.gpa.free(rs);
        if (rs.len <= app.last_refusals) return;
        const r = rs[rs.len - 1];
        app.last_refusals = rs.len;
        switch (r.why) {
            .pre_handshake => app.sayWarn("Someone with an older 3DAW tried to join. Nothing was shared; they were asked to update 3DAW.", .{}),
            .peer_older => app.sayWarn("Someone with an older 3DAW ({s}) could not join: they need to update 3DAW.", .{r.version.slice()}),
            .peer_newer => app.sayWarn("Someone with a newer 3DAW ({s}) could not join: update your 3DAW to work with them.", .{r.version.slice()}),
        }
    }

    /// Live connection summary for the status line while shared.
    fn connSummary(app: *App) []const u8 {
        const s = app.session orelse return "";
        var have: usize = 0;
        for (app.project.media.items) |m| have += @intFromBool(app.media.get(m.id) != null);
        var rb: [48]u8 = undefined;
        const path = if (app.bestConn()) |c| (std.fmt.bufPrint(&rb, "{s} · RTT {d:.0} ms", .{ @tagName(c.path), c.rtt_ms }) catch "") else "connecting…";
        var w: std.Io.Writer = .fixed(&app.conn_buf);
        w.print("Shared ({s}) · {d} connected · {s} · media {d}/{d} · 3DAW {s}", .{ @tagName(app.role), s.peerCount(), path, have, app.project.media.items.len, app_version }) catch return w.buffered();
        // R32: each peer's version; a gentle hint for whoever is behind
        var behind = false;
        var ahead = false;
        for (app.diag.peers[0..app.diag.n]) |*p| {
            const v = p.versionStr();
            if (v.len == 0) continue;
            const o = netdiag.cmpVersion(v, app_version);
            behind = behind or o == .lt;
            ahead = ahead or o == .gt;
            w.print(" · {s} {s}{s}", .{ p.userId(), v, switch (o) {
                .lt => " (older)",
                .gt => " (newer)",
                .eq => "",
            } }) catch return w.buffered();
        }
        if (ahead) w.writeAll(" · update 3DAW to see everything") catch {} else if (behind) w.writeAll(" · suggest they update") catch {};
        return w.buffered();
    }

    fn uiPresence(app: *App, w: *ui.Window) ui.types.Presence {
        const s = app.session orelse return .{};
        const lp = w.localPresence();
        const st = app.engine.snapshot();
        s.setPresence(.{
            .cursor_tick = if (lp.cursor) |c| c.tick else 0,
            .cursor_track = if (lp.cursor) |c| c.track else core.project.none,
            .playhead = st.playhead,
            .playing = st.playing,
            .selection = lp.selected_clips,
            .editor = @enumFromInt(@intFromEnum(lp.editor)),
            .view_start = lp.view.start,
            .view_end = lp.view.end,
            .view_track = lp.view.track orelse core.project.none,
            .sel_track = lp.selected_track orelse core.project.none,
            .focus_clip = lp.focus_clip orelse core.project.none,
            .ppq = lp.view.ppq,
        }); // collab throttles to 30 Hz
        if (app.peers_raw.len > 0) app.gpa.free(app.peers_raw);
        app.peers_raw = s.peers(app.gpa) catch &.{};
        app.ui_peers.clearRetainingCapacity();
        for (app.peers_raw) |*p| {
            if (std.mem.eql(u8, p.user_id.slice(), app.userId())) continue;
            const none = core.project.none;
            app.ui_peers.append(app.gpa, .{
                .id = std.hash.Wyhash.hash(0, p.user_id.slice()),
                .name = p.name.slice(),
                .color = p.colour + 1,
                .cursor = if (p.cursor_track != none) .{ .track = p.cursor_track, .tick = p.cursor_tick } else null,
                .selected_clips = p.selected(),
                .selected_track = if (p.sel_track != none) p.sel_track else null,
                .playhead = p.playhead,
                .playing = p.playing,
                .view = if (p.view_end > p.view_start) .{ .start = p.view_start, .end = p.view_end, .track = if (p.view_track != none) p.view_track else null, .ppq = p.ppq } else null,
                .editor = @enumFromInt(@intFromEnum(p.editor)),
                .focus_clip = if (p.focus_clip != none) p.focus_clip else null,
            }) catch break;
        }
        const lk = s.link();
        app.refreshExtra(s);
        var others: usize = 0;
        app.ui_chat.clearRetainingCapacity();
        if (app.extra) |x| for (x.chat) |m| {
            const mine = std.mem.eql(u8, m.user_id, app.userId());
            others += @intFromBool(!mine);
            app.ui_chat.append(app.gpa, .{ .name = m.name, .color = collab.colourOf(m.user_id) + 1, .mine = mine, .ts_ms = m.ts_ms, .text = m.text }) catch break;
        };
        app.ui_media.clearRetainingCapacity();
        for (app.project.media.items) |m| {
            if (app.media.get(m.id) != null) continue;
            const ms = s.mediaStatus(m.id);
            if (ms.state == .local) continue; // on disk, loading
            app.ui_media.append(app.gpa, .{ .id = m.id, .state = switch (ms.state) {
                .fetching => .fetching,
                .failed => .failed,
                else => .missing,
            }, .done = ms.done, .total = ms.total, .retry_ms = ms.retry_ms }) catch break;
        }
        return .{
            .peers = app.ui_peers.items,
            .sharing = true,
            .guest = s.joined, // D177 J3: "Leave" for a guest, "Stop sharing" for the host
            .ticket = app.ticket,
            .link = switch (lk.state) {
                .none => .none,
                .up => .up,
                .reconnecting => .reconnecting,
                .offline => .offline,
            },
            .pending = if (lk.state == .up or lk.state == .none) 0 else lk.pending,
            .media = app.ui_media.items,
            .chat = app.ui_chat.items,
            .notes = if (app.extra) |x| x.notes.text else "",
            .notes_by = if (app.extra) |x| x.notes.by else "",
            .unread = @intCast(others -| app.chat_seen),
        };
    }

    /// Chat + notes from the document, re-read only when it changed.
    fn refreshExtra(app: *App, s: *collab.Session) void {
        const rev = s.revision();
        if (rev == app.extra_rev and app.extra != null) return;
        const x = s.extra(app.gpa) catch return;
        if (app.extra) |*old| old.deinit();
        app.extra = x;
        app.extra_rev = rev;
    }

    fn othersChat(app: *App) usize {
        var n: usize = 0;
        if (app.extra) |x| for (x.chat) |m| {
            n += @intFromBool(!std.mem.eql(u8, m.user_id, app.userId()));
        };
        return n;
    }

    pub fn sessionStatus(app: *App, s: *Stringify) !void {
        try s.beginObject();
        try s.objectField("role");
        try s.write(@tagName(app.role));
        try s.objectField("user_id");
        try s.write(app.userId());
        const sess = app.session orelse {
            try s.endObject();
            return;
        };
        try s.objectField("build_id");
        try s.write(build_id);
        try s.objectField("ticket");
        try s.write(app.ticket);
        try s.objectField("connection");
        const bc = app.bestConn();
        try s.write(.{ .path = if (bc) |c| @tagName(c.path) else "unknown", .rtt_ms = if (bc) |c| @as(?f64, c.rtt_ms) else null, .summary = app.connSummary() });
        try s.objectField("link");
        {
            const lk = sess.link();
            try s.write(.{ .state = @tagName(lk.state), .pending = lk.pending, .reconnects = lk.reconnects });
        }
        try s.objectField("rejected");
        try s.write(sess.rejectedCount());
        try s.objectField("revision");
        try s.write(sess.revision());
        try s.objectField("connected");
        try s.write(sess.peerCount());
        try s.objectField("sanitized");
        try s.write(app.sanitized);
        try s.objectField("peers");
        try s.beginArray();
        const ps = sess.peers(app.gpa) catch &.{};
        defer if (ps.len > 0) app.gpa.free(ps);
        for (ps) |*p| {
            const dg = app.diag.find(p.user_id.slice());
            const me = std.mem.eql(u8, p.user_id.slice(), app.userId());
            const ci = if (me) collab.ConnInfo{ .path = .unknown } else sess.connInfo(p.endpoint);
            try s.write(.{ .user_id = p.user_id.slice(), .name = p.name.slice(), .colour = p.colour, .me = me, .build_id = if (dg) |x| (if (x.build_len > 0) x.buildId() else null) else null, .version = if (dg) |x| (if (x.version_len > 0) x.versionStr() else null) else null, .path = @tagName(ci.path), .rtt_ms = if (ci.path == .direct or ci.path == .relay) @as(?f64, ci.rtt_ms) else null, .cursor_tick = p.cursor_tick, .cursor_track = p.cursor_track, .playhead = p.playhead, .playing = p.playing, .selection = p.selected(), .selected_track = p.sel_track, .editor = @tagName(p.editor), .view_start = p.view_start, .view_end = p.view_end, .view_track = p.view_track, .focus_clip = p.focus_clip, .ppq = p.ppq });
        }
        try s.endArray();
        try s.objectField("media");
        try s.beginArray();
        for (app.project.media.items) |*m| {
            const ms = sess.mediaStatus(m.id);
            try s.write(.{ .id = m.id, .path = m.path.slice(), .state = @tagName(ms.state), .done = ms.done, .total = ms.total, .retry_ms = ms.retry_ms, .loaded = app.media.get(m.id) != null });
        }
        try s.endArray();
        try s.endObject();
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
        app.plugs.folder = f;
        // R27 H3: the main branch of a new history is named after the project file
        app.history.setProjectName(if (app.isUntitled()) "Untitled" else history_ctl.stem(f));
    }

    // ------------------------------------------------------------ window (src/ui, WS-D)

    pub const WindowOptions = struct {
        tokens_path: [:0]const u8 = "design/tokens.json",
        assets_dir: [:0]const u8 = "src/ui/deps",
        /// Non-activating floating panel (tests/bench: composited, never steals focus).
        float_panel: bool = false,
        /// `--offscreen`: never shown (MCP screenshots still work).
        hidden: bool = false,
        width: f32 = 1440,
        height: f32 = 900,
        title: [:0]const u8 = "3DAW",
        /// D59 theme id (design/themes); Classic by default (D77), Console a toggle away.
        look: []const u8 = "classic",
        /// D27 workspace presets (`design/presets`); null = only the built-in 3DAW Default.
        presets_dir: ?[]const u8 = null,
        /// Where workspace tabs/areas are saved (`workspaces.zon`) and user presets go
        /// (`workspaces/`); null = not saved (tests).
        prefs_dir: ?[]const u8 = null,
    };

    /// Opens the window. error.GpuUnavailable when built without src/ui/deps (fetch-deps.sh).
    pub fn openWindow(app: *App, wo: WindowOptions) !void {
        app.win = try ui.Window.create(app.gpa, wo.tokens_path, .{
            .width = wo.width,
            .height = wo.height,
            .float_panel = wo.float_panel,
            .hidden = wo.hidden,
            .title = wo.title,
            .look = wo.look,
            .assets_dir = wo.assets_dir,
            .summaries = app.summaries.provider(),
            .onsets = app.summaries.onsetProvider(),
            .heard = app.heard.provider(),
            .response = .{ .call = appcore.Core.eqResponse },
            .eq_provider = app.core.eqc.provider(),
            .tune_provider = app.core.tunec.provider(),
            .palette = app.pal.provider(),
            .plugin_params = app.plugs.provider(),
            .param_info = app.core.paramInfo(),
            .shape_eval = .{ .call = appcore.Core.shapeEval },
            .shaper_scope = .{ .ctx = &app.core, .read = appcore.Core.shaperScope },
            .station_live = .{ .ctx = &app.core, .available = appcore.Core.station_available, .read = appcore.Core.stationLive },
        });
        app.win.?.workspaces(wo.presets_dir, wo.prefs_dir);
        app.win.?.setLiveResize(app, liveResizeCb);
        app.syncPanels();
    }

    fn liveResizeCb(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.uiStep();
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

    /// D53: the window's panel store watches the user's panel folder; the project's panels are
    /// loaded on top (project overrides win). Called when the window opens and on project change.
    fn syncPanels(app: *App) void {
        const w = app.win orelse return;
        var ub: [std.fs.max_path_bytes]u8 = undefined;
        if (panels.userDir(&ub, app.panels_dir)) |ud| {
            Io.Dir.cwd().createDirPath(app.io, ud) catch {};
            if (Io.Dir.cwd().openDir(app.io, ud, .{ .iterate = true })) |d| w.view.panels.watch(app.io, d) else |_| {}
        } else |_| {}
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const pd = std.fmt.bufPrint(&pb, "{s}/panels", .{app.folder}) catch return;
        var dir = Io.Dir.cwd().openDir(app.io, pd, .{ .iterate = true }) catch return;
        defer dir.close(app.io);
        var it = dir.iterate();
        while (it.next(app.io) catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".zon")) continue;
            const src = dir.readFileAllocOptions(app.io, e.name, app.gpa, .limited(1 << 20), .of(u8), 0) catch continue;
            defer app.gpa.free(src);
            w.view.panels.set(e.name[0 .. e.name.len - 4], src) catch {};
        }
    }

    /// One window frame: OS + injected input → requests → applied here (edits through History
    /// with the UI's coalesce keys) → engine publish. No-op without a window.
    // ------------------------------------------------------------ shared app core (src/appcore)
    // The request switch, UI status, automation recording, takes and the Session view live in
    // `appcore.Core`; this is the desktop side of its `Host` (collab-aware edits, plugins, the
    // window, files, MCP) and thin wrappers kept for MCP / palette / tests.

    pub fn coreHost(app: *App) appcore.Host {
        return .{ .ctx = app, .vt = &host_vt };
    }

    const host_vt: appcore.Host.VTable = .{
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

    fn of(ctx: *anyopaque) *App {
        return @ptrCast(@alignCast(ctx));
    }
    fn hostApply(ctx: *anyopaque, c: core.Command, coalesce: u64) anyerror!core.project.Applied {
        return of(ctx).applyEdit(c, coalesce);
    }
    fn hostApplyGrouped(ctx: *anyopaque, c: core.Command, group: u64, sync: bool) anyerror!core.project.Applied {
        return of(ctx).applyGrouped(c, group, sync);
    }
    fn hostHistory(ctx: *anyopaque, forward: bool) anyerror!bool {
        return of(ctx).historyStep(if (forward) .redo else .undo);
    }
    fn hostPublish(ctx: *anyopaque, force: bool) void {
        const app = of(ctx);
        (if (force) app.forcePublish() else app.syncEngine()) catch |e| std.log.err("engine publish failed: {t}", .{e});
    }
    fn hostSay(ctx: *anyopaque, sev: ui.types.Severity, msg: []const u8) void {
        of(ctx).sayLevel(sev, "{s}", .{msg});
    }
    fn hostNow(ctx: *anyopaque) i96 {
        return Io.Timestamp.now(of(ctx).io, .awake).nanoseconds;
    }
    /// Peers get a recorded take by hash.
    fn hostTakeMedia(ctx: *anyopaque, media: *core.MediaId) anyerror!void {
        const app = of(ctx);
        if (app.session != null) media.* = try app.shareMedia(media.*);
    }
    fn hostTakeError(ctx: *anyopaque) void {
        of(ctx).take_errors += 1;
    }
    fn hostPluginDesc(ctx: *anyopaque, device: core.Id, param: u32) ?ui.types.ParamDesc {
        const app = of(ctx);
        const inst = app.engine.pluginInstance(device) orelse return null;
        const ps = inst.params(app.plugs.params_arena.allocator()) catch return null;
        for (ps) |pp| if (pp.id == param) return .{ .name = pp.name, .steps = pp.steps, .default = @floatCast(pp.default) };
        return null;
    }
    fn hostPluginText(ctx: *anyopaque, device: core.Id, param: u32, value: f32, buf: []u8) ?[]const u8 {
        const inst = of(ctx).engine.pluginInstance(device) orelse return "";
        return inst.valueToText(param, value, buf);
    }
    fn hostPluginValue(ctx: *anyopaque, device: core.Id, param: u32) ?f32 {
        const app = of(ctx);
        const inst = app.engine.pluginInstance(device) orelse return null;
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        const ps = inst.params(arena.allocator()) catch return null;
        for (ps) |pp| if (pp.id == param) return @floatCast(pp.value);
        return null;
    }
    fn hostInstSample(ctx: *anyopaque, device: core.Id, pad: ?u8, note: ?u8, start: ?u8, paths: []const []const u8) anyerror!void {
        const app = of(ctx);
        // Sampler Rack: a drum rack takes files and folders by note (one undo step)
        if (app.project.findDevice(device)) |loc| if (app.project.tracks.items[loc.track].devices.items[loc.device].kind == .drums) {
            const t = &app.project.tracks.items[loc.track];
            var at_note: ?u8 = note;
            if (at_note == null) if (pad) |pi| for (t.pads.items) |pd| if (pd.device == device and pd.index == pi) {
                at_note = pd.note;
            };
            var arena = std.heap.ArenaAllocator.init(app.gpa);
            defer arena.deinit();
            const rack = rack_ctl;
            const r = rack.load(app, arena.allocator(), device, paths, at_note orelse start orelse rack.first_note, at_note != null) catch |e| {
                return app.say("Samples not loaded ({t})", .{e});
            };
            if (r.skipped > 0) app.say("Sampler Rack: {d} loaded, {d} did not fit", .{ r.notes.len, r.skipped }) else app.say("Sampler Rack: {d} sample(s) loaded", .{r.notes.len});
            return;
        };
        var next = pad;
        for (paths) |pth| {
            const r = @import("inst_ctl.zig").sampleAdd(app, .{ .op = .sample_add, .device = device, .path = pth, .pad = next }) catch |e| {
                app.say("Sample not added: {s} ({t})", .{ std.fs.path.basename(pth), e });
                continue;
            };
            if (r.pad) |pd| next = pd +| 1;
        }
    }
    fn hostImport(ctx: *anyopaque, paths: []const []const u8, track: ?core.Id, at: core.Tick) anyerror!void {
        // Sampler Rack: audio dropped on a MIDI track without another instrument = a rack with it
        if (track) |t| if (rack_ctl.dropOnTrack(of(ctx), t, paths) catch false) return;
        for (paths) |p| try of(ctx).importAt(p, track, at);
    }
    fn hostPaletteRun(ctx: *anyopaque, section: ui.types.PaletteSection, item: u64, track: ?core.Id, at: ?core.Tick) anyerror!void {
        try of(ctx).pal.run(section, item, track, at);
    }
    fn hostPreview(ctx: *anyopaque, sound: ?u64) anyerror!void {
        const app = of(ctx);
        if (sound) |k| if (k >= ui.types.place_key) return places_ctl.preview(app, k); // D117 Places
        if (sound) |k| return app.sounds.startPreview(k, app.engine.sample_rate);
        app.sounds.stopPreview();
        try app.engine.previewStop();
    }
    fn hostPlugin(ctx: *anyopaque, r: ui.Request) anyerror!void {
        const app = of(ctx);
        switch (r) {
            .save_panel => |x| {
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                switch (try panels.set(arena.allocator(), app.io, app.folder, app.panels_dir, x.uid, x.zon, .user)) {
                    .path => |pth| {
                        if (app.win) |w| w.view.panels.set(x.uid, try arena.allocator().dupeZ(u8, x.zon)) catch {};
                        // and a copy where the user wants it (the saved panel above is what loads)
                        const name = try std.fmt.allocPrint(arena.allocator(), "{s}.zon", .{std.fs.path.stem(pth)});
                        if (try app.saveFile(arena.allocator(), .{ .kind = .panel, .title = "Save panel as", .name = name, .folder = std.fs.path.dirname(pth) orelse "", .ext = "zon" })) |dest| {
                            if (!std.mem.eql(u8, dest, pth)) try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = dest, .data = x.zon });
                            app.say("Panel saved: {s}", .{dest});
                        } else app.say("Panel saved: {s}", .{pth});
                    },
                    .err => |e| app.sayErr("Panel not saved: {s}", .{e}),
                }
            },
            .pattern_file => |x| try app.patternFile(x),
            .dock_editor => |x| if (x.rect) |rc| {
                app.dockEditor(x.device, rc) catch |e| app.sayWarn("Editor not docked: {t}", .{e});
            } else app.undockEditor(),
            .plugin_param => |x| app.plugs.setParam(app.engine, x.device, x.param, x.value) catch |e| app.sayWarn("plugin parameter: {t}", .{e}),
            .open_plugin_editor => |x| {
                const inst = app.engine.pluginInstance(x.device) orelse return app.sayWarn("That plugin is not loaded", .{});
                inst.openEditor() catch |e| app.sayWarn("{s}: no editor ({t})", .{ inst.name, e });
            },
            .render_dialog => |rd| try app.renderDialog(rd),
            .track_render => |x| app.trackRender(x.track, x.op) catch |e| app.sayErr("{s}: {t}", .{ @tagName(x.op), e }),
            .recovery => |x| recovery_ctl.answer(app, x) catch |e| app.sayErr("Recovery failed: {t}", .{e}),
            .missing_media => |x| missing_ctl.uiRequest(app, x) catch |e| app.sayErr("Missing files: {t}", .{e}),
            .history => |x| history_ctl.uiRequest(app, x) catch {}, // R27 H3 (said in the status line)
            .drag_peek => |x| app.dragPeek(x.section, x.key), // D188
            .slot_drop => |x| try app.slotDrop(x.section, x.key, x.track, x.scene), // D188
            .file_action => |fa| {
                app.pal.text.clearRetainingCapacity(); // no typed path: the dialog asks
                const act: palette.Action = switch (fa) {
                    .save => .save,
                    .save_as => .save_as,
                    .open => .open_path,
                    .new => .new_project, // D177 J2: the File menu
                    .save_copy => .save_copy,
                    .export_als => .export_als,
                    .import_dawproject => .open_dawproject,
                    .export_dawproject => .export_dawproject,
                };
                try app.pal.run(.action, @intFromEnum(act), if (app.win) |w| w.view.sel_track else null, null);
            },
            .sonify_helix => |sh| try app.sonifyHelix(sh.scale),
            .specimen_file => |x| @import("inst_ctl.zig").specimenFile(app, x.device, x.op) catch |e| app.sayWarn("Specimen file: {t}", .{e}),
            .inst_preset => |x| {
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                _ = @import("inst_ctl.zig").presetLoad(app, arena.allocator(), x.device, x.name) catch |e| app.sayWarn("Preset {s}: {t}", .{ x.name, e });
            },
            // Sampler Rack: the open panel, and local browser samples dropped on the rack
            .rack_pick => |x| {
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                var exts: [rack_ctl.audio_exts.len][]const u8 = undefined;
                for (&exts, rack_ctl.audio_exts) |*e, ext| e.* = ext[1..];
                const paths = try app.openFiles(arena.allocator(), .{ .kind = .rack, .title = "Audio files or folders for the Sampler Rack", .exts = &exts, .multi = true, .folders = true });
                if (paths.len == 0) return;
                try hostInstSample(ctx, x.device, null, x.note, x.start, paths);
            },
            .browser_add_folder => try places_ctl.addFolder(app),
            .rack_item => |x| {
                if (x.section != .sample) return app.say("Download that sound to a track first, then drag the file onto a pad", .{});
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                const res = (try app.samples.resultFor(x.key, arena.allocator())) orelse return app.say("That sample is no longer in the list", .{});
                try hostInstSample(ctx, x.device, null, x.note, x.start, &.{res.preview_url});
            },
            else => unreachable,
        }
    }
    fn hostCollab(ctx: *anyopaque, r: ui.Request) anyerror!void {
        const app = of(ctx);
        switch (r) {
            .share => {
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                _ = try app.sessionShare(arena.allocator());
            },
            .join => |j| try app.startUiLong(.{ .session_join = .{ .ticket = j.ticket } }),
            .leave_session => try app.sessionLeave(),
            .chat_send => |c| _ = try app.chatSend(c.text),
            .notes_set => |n| try app.notesSet(n.text),
            .chat_seen => {
                if (app.session) |s| app.refreshExtra(s);
                app.chat_seen = app.othersChat();
            },
            .go_offline => |o| try app.sessionOffline(o.on),
            else => unreachable,
        }
    }
    fn hostCopyText(ctx: *anyopaque, text: []const u8) void {
        if (of(ctx).win) |w| w.copyToClipboard(text);
    }
    fn hostLook(ctx: *anyopaque, id: ?[]const u8) anyerror!void {
        const app = of(ctx);
        const look_id = id orelse return app.toggleLook();
        if (app.win) |w| w.setTheme(look_id) catch |e| app.say("Theme {s}: {s}", .{ look_id, @errorName(e) });
    }
    fn hostConsolidate(ctx: *anyopaque, tracks: []const core.Id, range: core.arrange.Range) anyerror!void {
        try of(ctx).consolidator.start(of(ctx), tracks, range);
    }
    fn hostReverse(ctx: *anyopaque, clips: []const core.Id) anyerror!void {
        _ = try of(ctx).reverser.start(of(ctx), clips);
    }

    /// MCP `clip_reverse` and tests: reverse `clips`; `wait` = block until swapped in.
    // ---- file dialogs

    /// The dialog layer for this call: the stub without a window, with TDAW_DIALOGS=stub, after
    /// `dialog_answer`, or while MCP work runs (a test must never put a panel on the user's
    /// screen, where a stray Return would accept it); else the native panels.
    fn dialogMode(app: *const App) file_dialog.Mode {
        const env_stub = if (std.c.getenv("TDAW_DIALOGS")) |e| std.mem.eql(u8, std.mem.span(e), "stub") else false;
        if (app.win == null or env_stub) file_dialog.mode = .stub;
        const was = file_dialog.mode;
        if (app.in_mcp) file_dialog.mode = .stub;
        return was;
    }
    /// Choose files / folders to open (empty = cancelled). Paths in `a`.
    /// D94 pattern library: import `.zon` pattern files into the open list, or save one.
    fn patternFile(app: *App, x: @FieldType(ui.Request, "pattern_file")) !void {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        switch (x) {
            .import => |given| {
                const paths = if (given.len > 0) given else try app.openFiles(a, .{ .kind = .pattern, .title = "Import patterns", .exts = &.{"zon"}, .multi = true });
                const w = app.win orelse return;
                for (paths) |pth| {
                    const src = Io.Dir.cwd().readFileAlloc(app.io, pth, a, .limited(4 << 20)) catch |e| {
                        ui.view.patlib.importFailed(&w.view, pth, e);
                        continue;
                    };
                    ui.view.patlib.importText(&w.view, pth, src) catch |e| ui.view.patlib.importFailed(&w.view, pth, e);
                }
            },
            .export_zon => |ex| {
                const dest = (try app.saveFile(a, .{ .kind = .pattern, .title = "Export pattern", .name = ex.name, .ext = "zon" })) orelse return;
                try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = dest, .data = ex.zon });
                app.say("Pattern exported: {s}", .{dest});
            },
        }
    }

    pub fn openFiles(app: *App, a: std.mem.Allocator, o: file_dialog.OpenOpts) ![]const []const u8 {
        const was = app.dialogMode();
        defer file_dialog.mode = was;
        return file_dialog.openFiles(a, o);
    }
    /// Choose where to save (null = cancelled). Path in `a`.
    pub fn saveFile(app: *App, a: std.mem.Allocator, o: file_dialog.SaveOpts) !?[]const u8 {
        const was = app.dialogMode();
        defer file_dialog.mode = was;
        return file_dialog.saveFile(a, o);
    }
    // ---- D111 render dialog (⌘R)

    /// The end of a render range given only its start: the end marker, else the song end.
    fn renderEnd(app: *App, start: core.Tick) core.Tick {
        if (app.win) |w| if (w.view.arr.end_marker) |m| if (m > start) return m;
        return @max(start + core.time.ticks_per_quarter * 4, engine.engine.projectEnd(&app.project));
    }

    /// The save window for a render: `<Project>.<ext>` in the last folder rendered to.
    fn askRenderPath(app: *App, a: std.mem.Allocator, s: core.render_opts.Settings) !?[]const u8 {
        const n = app.project.name.slice();
        const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ if (n.len > 0) n else "Untitled", s.mainExt() });
        return app.saveFile(a, .{ .kind = .export_audio, .title = "Export Audio", .name = name, .folder = if (s.folder.len > 0) s.folder else render_ctl.lastFolder(), .ext = s.mainExt() });
    }

    fn renderDialog(app: *App, rd: ui.types.RenderDialogReq) !void {
        const w = app.win orelse return;
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        switch (rd) {
            .load => {
                const s = render_ctl.load(a, app.io, app.folder);
                render_ctl.setLastFolder(s.folder);
                ui.render.applyLoaded(&w.view, s);
            },
            .cancel => _ = try app.cancelLong(),
            .go => |r| {
                var s = r.settings;
                s.folder = render_ctl.lastFolder();
                const path = (try app.askRenderPath(a, s)) orelse {
                    ui.render.finished(&w.view, false);
                    return app.say("Export cancelled", .{});
                };
                s.folder = std.fs.path.dirname(path) orelse "";
                render_ctl.setLastFolder(s.folder);
                render_ctl.save(app.gpa, app.io, app.folder, s); // per project (render.json)
                var req = r;
                req.settings = s;
                req.path = path;
                app.startUiLong(.{ .render_export = req }) catch |e| {
                    ui.render.finished(&w.view, false);
                    return e;
                };
            },
        }
    }

    /// The project still lives in its temp session folder ($TMPDIR/3daw/session-<pid>).
    pub fn isUntitled(app: *const App) bool {
        const parent = std.fs.path.dirname(app.folder) orelse return false;
        return std.mem.startsWith(u8, std.fs.path.basename(parent), "session-");
    }
    /// MCP `recovery_answer` (D119): the recovery dialog's Recover / Discard.
    pub fn recoveryAnswer(app: *App, recover: bool) !void {
        return recovery_ctl.answer(app, if (recover) .recover else .discard);
    }

    /// MCP `dialog_answer`.
    pub fn dialogAnswer(app: *App, paths: []const []const u8, s: *Stringify) !void {
        _ = app;
        try file_dialog.answer(paths);
        try s.beginObject();
        try s.objectField("queued");
        try s.write(file_dialog.queued());
        try s.objectField("last");
        if (file_dialog.last_ask) |k| try s.write(.{ .save = k.save, .kind = @tagName(k.kind), .title = k.title[0..k.title_len], .answered = k.answered }) else try s.write(null);
        try s.endObject();
    }

    pub fn reverseClips(app: *App, clips: []const core.Id, wait: bool) !usize {
        const n = try app.reverser.start(app, clips);
        if (wait) app.reverser.wait(app);
        return n;
    }

    fn hostDevtools(ctx: *anyopaque, r: ui.Request) anyerror!void {
        try devtools_ctl.request(of(ctx), r);
    }

    fn hostRecord(ctx: *anyopaque) anyerror!void {
        try of(ctx).engine.transport(.record);
    }

    /// mcp.Host transport: play/stop/locate/record/loop here, session actions in the core.
    pub fn transport(app: *App, t: mcp.Transport) !void {
        const e = app.engine;
        switch (t) {
            .play => try e.transport(.play),
            .stop => try e.transport(.stop),
            .locate => |tick| try e.transport(.{ .locate = tick }),
            .record => |on| try e.transport(if (on) .record else .stop),
            .loop => |l| try app.core.setLoop(l.on, l.start, l.end),
            .metronome => |m| app.core.setMetronome(m.on, m.level_db),
            .clip_launch, .track_stop, .scene_launch, .session_stop_all, .back_to_arrangement, .session_capture, .slot_record => try session_ctl.transport(app, t),
        }
    }

    /// mcp.Host `automation_record`.
    /// MCP arrange_edit / tests: a Live-style arrangement edit (core.arrange), one undo step.
    pub fn arrange(app: *App, r: core.arrange.Request) !core.arrange.Outcome {
        return app.core.arrange(r);
    }

    pub fn autoRecord(app: *App, on: bool, mode: mcp.RecordMode) !void {
        app.core.autoRecord(on, if (mode == .latch) .latch else .touch);
    }

    /// WS-P ParamTouch (plugin editors): begin/change/end with the plugin's normalised value.
    pub fn paramTouch(app: *App, addr: core.project.ParamAddr, value: f32, gesture: enum { begin, change, end }) void {
        app.core.paramTouch(addr, value, switch (gesture) {
            .begin => .begin,
            .change => .change,
            .end => .end,
        });
    }

    pub fn groupTrack(app: *App, track: core.Id) !void {
        return app.core.groupTrack(track);
    }
    pub fn addReturn(app: *App) !void {
        return app.core.addReturn();
    }

    pub const MidiImported = appcore.Core.MidiImported;
    pub fn importMidi(app: *App, path: []const u8, track: ?core.Id, at: core.Tick) !MidiImported {
        return app.core.importMidi(path, track, at);
    }

    /// M4: CoreMIDI sources come and go: look for new ones now and then (~2 s).
    fn pollMidiIn(app: *App) void {
        app.midi_refresh_frame +%= 1;
        if (app.midi_refresh_frame % 240 == 0) if (app.midi_in) |m| {
            m.refresh();
            settings_ctl.syncMidiPorts(app);
        };
    }

    pub fn analysisViews(app: *App) []const ui.types.AnalysisView {
        return app.core.analysisViews();
    }

    fn uiStatus(app: *App) ui.Status {
        const shared = app.session != null and Io.Timestamp.now(app.io, .awake).nanoseconds - app.msg_ns > 6 * std.time.ns_per_s;
        var s = app.core.status(if (shared) app.connSummary() else app.message(), if (shared) .info else app.msg_severity);
        s.message_seq = if (shared) 0 else @truncate(@as(u96, @bitCast(app.msg_ns)));
        settings_ctl.fillStatus(app, &s);
        update_ctl.fillStatus(app, &s);
        link_ctl.fillStatus(app, &s);
        if (app.long) |l| s.job = .{ .kind = l.job.kindName(), .progress = l.fraction() };
        return s;
    }

    fn handleRequest(app: *App, r: ui.Request) !void {
        log.crumb("ui request {t}", .{r});
        if (r == .window_snap) {
            if (app.win) |w| w.snapWindow(r.window_snap);
            return;
        }
        if (r == .settings) switch (r.settings) {
            .update_check, .update_install, .update_relaunch, .update_auto, .update_live => {
                if (update_ctl.apply(app, r.settings)) settings_ctl.save(app);
                return;
            },
            .link, .link_start_stop => {
                link_ctl.apply(app, r.settings);
                return settings_ctl.save(app);
            },
            else => {},
        };
        if (r == .settings) {
            try settings_ctl.apply(app, r.settings);
            try app.core.handle(r);
            return settings_ctl.save(app);
        }
        return app.core.handle(r);
    }

    pub fn uiStep(app: *App) void {
        app.reverser.poll(app);
        app.consolidator.poll(app);
        const w = app.win orelse return;
        app.summaries.sync(&app.project, app.media);
        app.heard.sync(&app.project, app.media);
        app.summaries_ready.store(app.summaries.allReady(&app.project) and app.heard.settled.load(.acquire), .release);
        history_ctl.syncView(app, &w.view); // R27 H3: the History panel's graph
        const reqs = w.frameWith(&app.project, app.uiStatus(), app.uiPresence(w));
        for (reqs) |r| app.handleRequest(r) catch |e| {
            // R32: a placeholder made by a newer 3DAW can only be moved or deleted here
            if (e == error.Foreign) app.sayWarn("That part needs a newer 3DAW: here it can only be moved or deleted.", .{});
            // e.g. a drag clamped past a core limit: the model keeps its last valid value
            std.log.debug("ui request {t} rejected: {t}", .{ r, e });
        };
        app.syncEngine() catch |e| std.log.err("engine publish failed: {t}", .{e});
        places_ctl.sync(app); // D117: Places folders added / removed in the browser
        w.saveWorkspaces(false);
    }

    /// Apply one UI request (what `uiStep` does with each request; tests call it directly).
    pub fn applyUiRequest(app: *App, r: ui.Request) !void {
        return app.handleRequest(r);
    }

    /// File drop: import, then a clip at `at` on `track` (null = a new track named after the file).
    pub fn importAt(app: *App, path: []const u8, track: ?core.Id, at: core.Tick) !void {
        if (std.ascii.endsWithIgnoreCase(path, ".als")) return app.startUiLong(.{ .open_als = .{ .path = path } });
        if (std.ascii.endsWithIgnoreCase(path, ".aaf")) return app.startUiLong(.{ .open_aaf = .{ .path = path } });
        if (std.ascii.endsWithIgnoreCase(path, ".dawproject")) {
            const n_tracks = try app.importDawproject(path);
            return app.say("Imported {s}: {d} track(s) (DAWproject 1.0)", .{ std.fs.path.basename(path), n_tracks });
        }
        if (isMidiPath(path)) { // M5 MIDI
            const r = try app.importMidi(path, track, at);
            return app.say("Imported {d} note(s) on {d} track(s)", .{ r.notes, @max(r.tracks, 1) });
        }
        const id = if (std.ascii.endsWithIgnoreCase(path, ".wav") or std.ascii.endsWithIgnoreCase(path, ".wave"))
            try app.importAudio(path)
        else
            try app.importDecoded(path);
        _ = try app.placeMedia(id, core.Name.from(std.fs.path.stem(path)), track, at, 0);
    }

    /// D188: a sample file let go on Session slot `scene` of `track` (null: a new audio track).
    pub fn importToSlot(app: *App, path: []const u8, track: ?core.Id, scene: core.Id) !void {
        if (isMidiPath(path) or std.ascii.endsWithIgnoreCase(path, ".als") or std.ascii.endsWithIgnoreCase(path, ".aaf"))
            return app.say("{s}: only audio files go on a Session slot", .{std.fs.path.basename(path)});
        const id = if (std.ascii.endsWithIgnoreCase(path, ".wav") or std.ascii.endsWithIgnoreCase(path, ".wave"))
            try app.importAudio(path)
        else
            try app.importDecoded(path);
        _ = try app.placeMedia(id, core.Name.from(std.fs.path.stem(path)), track, 0, scene);
    }

    /// Imported media `id` becomes a clip: on `track` (null: a new audio track under the last
    /// one, D188) at `at`, or in Session slot `scene` (≠ 0; a clip already there is replaced,
    /// as Live replaces it). The default warp mode (Settings ▸ Record) applies.
    fn placeMedia(app: *App, id: core.MediaId, name: core.Name, track: ?core.Id, at: core.Tick, scene: core.Id) !core.Id {
        const m = app.project.findMedia(id).?.*;
        const t = track orelse blk: {
            var idx: u32 = 0; // under the last ordinary track (above the returns, as Live)
            for (app.project.tracks.items, 0..) |tr, i| if (tr.role == .normal) {
                idx = @intCast(i + 1);
            };
            break :blk (try app.applyCommand(.{ .add_track = .{ .name = name, .index = idx } })).created;
        };
        const len = @max(1, core.time.sampleToTick(@floatFromInt(m.frames), app.project.tempo_bpm, m.sample_rate));
        const clip = if (scene != 0) blk: {
            const ti = app.project.trackIndex(t) orelse return error.NotFound;
            const old = core.project.session.slotClipId(&app.project, ti, scene);
            if (old != core.project.none) _ = try app.applyCommand(if (app.project.findClip(old) != null) .{ .remove_clip = .{ .clip = old } } else .{ .remove_midi_clip = .{ .clip = old } });
            break :blk (try app.applyCommand(.{ .add_session_clip = .{ .track = t, .scene = scene, .media = id, .length = len, .name = name } })).created;
        } else (try app.applyCommand(.{ .add_clip = .{ .track = t, .media = id, .start = @max(at, 0), .length = len, .name = name } })).created;
        // Settings ▸ Record ▸ Default warp mode: the mode warping uses when it is switched on
        const wm = app.core.rec_prefs.warp_mode;
        if (app.project.findClip(clip)) |l| {
            const w = app.project.tracks.items[l.track].clips.items[l.clip].warp;
            if (w.mode != wm) _ = try app.applyCommand(.{ .set_clip_warp = .{ .clip = clip, .on = w.on, .mode = wm } });
        }
        // D179 Loop Tempo Detection: surface estimated BPM & bar count for imported loops (1.5..30 s)
        if (app.media.get(id)) |buf| {
            const sr = @max(m.sample_rate, 1.0);
            const dur_s = @as(f64, @floatFromInt(buf.frames())) / sr;
            if (dur_s >= 1.5 and dur_s <= 30.0 and buf.channels.len > 0) {
                const right: ?[]const f32 = if (buf.channels.len > 1) buf.channels[1] else null;
                if (dsp.tempo_detect.detect(app.gpa, buf.channels[0], right, sr)) |td| {
                    if (td.confidence >= 0.45 and td.bpm >= 50.0 and td.bpm <= 220.0) {
                        if (td.bars) |nb| {
                            app.say("{s}: detected ~{d:.1} BPM ({d} bar{s})", .{ name.slice(), td.bpm, nb, if (nb == 1) "" else "s" });
                        } else {
                            app.say("{s}: detected ~{d:.1} BPM", .{ name.slice(), td.bpm });
                        }
                    }
                } else |_| {}
            }
        }
        return clip;
    }

    /// D188: a browser sample let go on a Session slot.
    pub fn slotDrop(app: *App, section: ui.types.PaletteSection, item: u64, track: ?core.Id, scene: core.Id) !void {
        switch (section) {
            .sample => {
                if (item >= ui.types.place_key) {
                    const e = places_ctl.entry(app, item) orelse return app.say("That file is no longer in the Places index", .{});
                    if (e.dir) return;
                    return app.importToSlot(e.path, track, scene);
                }
                return app.dropFromTo(&app.samples, item, track, 0, scene);
            },
            .sound => return app.dropFromTo(&app.sounds, item, track, 0, scene),
            else => {},
        }
    }

    /// D188: the dragged sample's length and waveform for the preview under the pointer. Only
    /// files on disk (Places) are read; others answer without data (the outline is one bar).
    pub fn dragPeek(app: *App, section: ui.types.PaletteSection, item: u64) void {
        const w = app.win orelse return;
        var peaks: [ui.view.drop_ui.max_peaks]f32 = @splat(0);
        const path: ?[]const u8 = if (section == .sample and item >= ui.types.place_key) (if (places_ctl.entry(app, item)) |e| (if (e.dir) null else e.path) else null) else null;
        const pth = path orelse return ui.view.drop_ui.setPeek(&w.view, item, 0, 0, &.{});
        if (isMidiPath(pth)) return ui.view.drop_ui.setPeek(&w.view, item, 0, 0, &.{});
        // a long file would stall the drag: its outline goes without a waveform
        const st = Io.Dir.cwd().statFile(app.io, pth, .{}) catch return ui.view.drop_ui.setPeek(&w.view, item, 0, 0, &.{});
        if (st.size > 64 << 20) return ui.view.drop_ui.setPeek(&w.view, item, 0, 0, &.{});
        var d = audiofile.decode(app.gpa, pth, null) catch return ui.view.drop_ui.setPeek(&w.view, item, 0, 0, &.{});
        defer d.deinit(app.gpa);
        const n_frames = d.frames();
        if (n_frames == 0) return ui.view.drop_ui.setPeek(&w.view, item, 0, 0, &.{});
        const cols = @min(peaks.len, n_frames);
        for (0..cols) |k| {
            const a = k * n_frames / cols;
            const b = @max(a + 1, (k + 1) * n_frames / cols);
            var mx: f32 = 0;
            for (d.channels) |ch| for (ch[a..b]) |x| {
                mx = @max(mx, @abs(x));
            };
            peaks[k] = mx;
        }
        ui.view.drop_ui.setPeek(&w.view, item, n_frames, d.sample_rate, peaks[0..cols]);
    }

    // ---- M5 MIDI
    pub const isMidiPath = appcore.Core.isMidiPath;

    /// Connected CoreMIDI source names (for ⌘K / MCP), into `a`.
    pub fn midiSources(app: *App, a: std.mem.Allocator) ![]const []const u8 {
        const m = app.midi_in orelse return &.{};
        const out = try a.alloc([]const u8, m.n);
        var buf: [128]u8 = undefined;
        for (out, 0..) |*o, i| o.* = try a.dupe(u8, m.sourceName(i, &buf));
        return out;
    }

    /// The whole song's MIDI tracks (`clip` null) or one MIDI clip → a type-1 MIDI file.
    /// Returns the number of notes written.
    pub fn exportMidi(app: *App, path: []const u8, clip: ?core.Id) !usize {
        if (clip) |c| if (core.project.findMidiClip(&app.project, c) == null) return error.NotFound;
        var song = try io_mod.smf.fromProject(app.gpa, &app.project, clip);
        defer song.deinit();
        const bytes = try io_mod.smf.write(app.gpa, &song);
        defer app.gpa.free(bytes);
        try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = bytes });
        return song.noteCount();
    }
    // ---- end M5 MIDI

    /// D71: write the project as an Ableton Live set at `path` (`.als`). Running plug-ins' current
    /// settings are saved into the project folder first (as a save does), so the set gets them.
    /// The report's lines are allocated in `arena`.
    pub fn exportAls(app: *App, path: []const u8, arena: std.mem.Allocator) !mcp.host.AlsExported {
        const gpa = app.gpa;
        if (app.session == null) {
            var changes: std.ArrayList(plugin_ctl.PluginCtl.StateChange) = .empty;
            defer changes.deinit(gpa);
            app.plugs.saveStates(app.engine, &app.project, app.folder, &changes) catch |e| std.log.warn("plugin states not saved: {t}", .{e});
            for (changes.items) |c| _ = app.applyCommand(.{ .set_plugin_state = .{ .device = c.device, .state_path = c.path } }) catch {};
        }
        var r = try io_mod.als_write.exportAls(gpa, app.io, &app.project, app.folder, path);
        defer r.deinit();
        const c = r.counts;
        const lines = try arena.alloc([]const u8, r.lines.len);
        for (r.lines, lines) |l, *o| o.* = try arena.dupe(u8, l);
        for (r.lines) |l| std.log.info(".als export {s}: {s}", .{ std.fs.path.basename(path), l });
        return .{ .tracks = c.tracks, .audio_clips = c.audio_clips, .midi_clips = c.midi_clips, .notes = c.notes, .plugins = c.plugins, .plugin_states = c.plugin_states, .stand_ins = c.stand_ins, .placeholders = c.placeholders, .lines = lines };
    }

    /// A55: write the project as an AAF at `path` (Pro Tools and other editors). Report lines
    /// are allocated in `arena`.
    pub fn exportAaf(app: *App, path: []const u8, embed: bool, arena: std.mem.Allocator) !mcp.host.AafExported {
        var r = try io_mod.aaf.exportAaf(app.gpa, app.io, &app.project, app.folder, path, .{ .media = if (embed) .embed else .link });
        defer r.deinit();
        const c = r.counts;
        const lines = try arena.alloc([]const u8, r.lines.items.len);
        for (r.lines.items, lines) |l, *o| o.* = try arena.dupe(u8, l);
        for (r.lines.items) |l| std.log.info(".aaf export {s}: {s}", .{ std.fs.path.basename(path), l });
        return .{ .tracks = c.tracks, .clips = c.clips, .media = c.media, .fades = c.fades, .clip_gain = c.clip_gain, .gain_envelopes = c.gain_envelopes, .markers = c.markers, .missing_media = c.missing_media, .lines = lines };
    }

    /// D181: write the project as an open `.dawproject` 1.0 ZIP archive at `path`.
    pub fn exportDawproject(app: *App, path: []const u8, arena: std.mem.Allocator) !usize {
        const dp = io_mod.dawproject;
        const tpq: f64 = @floatFromInt(core.time.ticks_per_quarter);
        const tracks = try arena.alloc(dp.Track, app.project.tracks.items.len);
        for (app.project.tracks.items, tracks, 0..) |*tr, *out, ti| {
            const tid = try std.fmt.allocPrint(arena, "t{d}", .{ti + 1});
            const col = try std.fmt.allocPrint(arena, "#{x:0>6}", .{tr.color & 0xffffff});
            const aclips = try arena.alloc(dp.AudioClip, tr.clips.items.len);
            for (tr.clips.items, aclips) |c, *ac| {
                const m = app.project.findMedia(c.media);
                ac.* = .{
                    .name = c.name.slice(),
                    .time = @as(f64, @floatFromInt(c.start)) / tpq,
                    .duration = @as(f64, @floatFromInt(c.length)) / tpq,
                    .play_start = if (m) |mm| @as(f64, @floatFromInt(c.offset)) / @max(mm.sample_rate, 1.0) else 0,
                    .fade_in = @as(f64, @floatFromInt(c.fade_in)) / tpq,
                    .fade_out = @as(f64, @floatFromInt(c.fade_out)) / tpq,
                    .file_ref = if (m) |mm| mm.path.slice() else "",
                    .sample_rate = if (m) |mm| @intFromFloat(@round(@max(mm.sample_rate, 1.0))) else 48000,
                    .channels = if (m) |mm| mm.channels else 2,
                };
            }
            const mclips = try arena.alloc(dp.MidiClip, tr.midi_clips.items.len);
            for (tr.midi_clips.items, mclips) |mc, *mo| {
                const cid = if (mc.link != core.project.none) mc.link else mc.id;
                var nlist: std.ArrayList(dp.MidiNote) = .empty;
                for (tr.notes.items) |nt| {
                    if (nt.clip != cid) continue;
                    try nlist.append(arena, .{
                        .time = @as(f64, @floatFromInt(nt.tick)) / tpq,
                        .duration = @as(f64, @floatFromInt(nt.length)) / tpq,
                        .key = nt.key,
                        .vel = nt.velocity,
                        .channel = 0,
                    });
                }
                mo.* = .{
                    .name = mc.name.slice(),
                    .time = @as(f64, @floatFromInt(mc.start)) / tpq,
                    .duration = @as(f64, @floatFromInt(mc.length)) / tpq,
                    .notes = nlist.items,
                };
            }
            var eq_bands: []dp.EqBand = &.{};
            for (tr.devices.items) |*d| {
                if (d.kind == .eq) {
                    var list: std.ArrayList(dp.EqBand) = .empty;
                    for (d.eq) |eb| {
                        try list.append(arena, .{
                            .enabled = eb.on,
                            .band_type = switch (eb.kind) {
                                .bell => .bell,
                                .low_shelf => .low_shelf,
                                .high_shelf => .high_shelf,
                                .low_cut => .low_cut,
                                .high_cut => .high_cut,
                                .notch => .notch,
                                .band_pass => .band_pass,
                                .tilt_shelf, .flat_tilt => .bell,
                            },
                            .freq = eb.freq_hz,
                            .gain = eb.gain_db,
                            .q = eb.q,
                        });
                    }
                    eq_bands = list.items;
                    break;
                }
            }
            const gain_lin: f32 = if (tr.gain_db <= -120) 0 else @floatCast(std.math.pow(f64, 10.0, @as(f64, tr.gain_db) / 20.0));
            out.* = .{
                .id = tid,
                .name = tr.name.slice(),
                .color = col,
                .kind = if (tr.role == .main) .master else if (tr.kind == .midi) .notes else .audio,
                .gain = gain_lin,
                .pan = tr.pan,
                .mute = tr.mute,
                .solo = tr.solo,
                .audio_clips = aclips,
                .midi_clips = mclips,
                .eq_bands = eq_bands,
            };
        }
        const title = history_ctl.stem(app.folder);
        const proj: dp.DawProject = .{
            .title = if (title.len > 0) title else "3DAW Project",
            .tempo_bpm = app.project.tempo_bpm,
            .time_sig_num = app.project.beats_per_bar,
            .time_sig_den = 4,
            .tracks = tracks,
        };
        const bytes = try dp.writeZip(arena, &proj, proj.title);
        try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = bytes });
        std.log.info(".dawproject export {s}: {d} tracks ({d} bytes)", .{ std.fs.path.basename(path), tracks.len, bytes.len });
        return tracks.len;
    }

    /// D181: import a `.dawproject` 1.0 ZIP archive into the current project (tempo, signature,
    /// tracks with color/gain/pan/mute/solo, MIDI clips & notes, and EQ bands).
    pub fn importDawproject(app: *App, path: []const u8) !usize {
        const dp = io_mod.dawproject;
        const raw = try Io.Dir.cwd().readFileAlloc(app.io, path, app.gpa, .limited(64 << 20));
        defer app.gpa.free(raw);
        var proj = try dp.readZip(app.gpa, raw);
        defer proj.deinit();

        if (proj.tempo_bpm >= 20.0 and proj.tempo_bpm <= 999.0) {
            _ = app.applyCommand(.{ .set_tempo = .{ .bpm = proj.tempo_bpm } }) catch {};
        }
        if (proj.time_sig_num >= 1 and proj.time_sig_num <= 32) {
            _ = app.applyCommand(.{ .set_signature = .{ .beats = @intCast(proj.time_sig_num) } }) catch {};
        }

        const tpq: f64 = @floatFromInt(core.time.ticks_per_quarter);
        var imported: usize = 0;
        for (proj.tracks) |tr| {
            if (tr.kind == .master) continue;
            const kind: core.project.TrackKind = if (tr.kind == .notes or (tr.midi_clips.len > 0 and tr.audio_clips.len == 0)) .midi else .audio;
            const col = parseHexColor(tr.color) orelse 0x4c9bff;
            const tid = (try app.applyCommand(.{
                .add_track = .{
                    .name = core.Name.from(if (tr.name.len > 0) tr.name else "Track"),
                    .color = col,
                    .kind = kind,
                },
            })).created;
            imported += 1;

            const gain_db: f32 = if (tr.gain <= 1e-6) -60.0 else std.math.clamp(@as(f32, @floatCast(20.0 * std.math.log10(@as(f64, tr.gain)))), -60.0, 12.0);
            _ = app.applyCommand(.{ .set_track_gain = .{ .track = tid, .db = gain_db } }) catch {};
            _ = app.applyCommand(.{ .set_track_pan = .{ .track = tid, .pan = std.math.clamp(tr.pan, -1.0, 1.0) } }) catch {};
            if (tr.mute) _ = app.applyCommand(.{ .set_track_mute = .{ .track = tid, .on = true } }) catch {};
            if (tr.solo) _ = app.applyCommand(.{ .set_track_solo = .{ .track = tid, .on = true } }) catch {};

            for (tr.midi_clips) |mc| {
                const start: core.Tick = @max(0, @as(core.Tick, @intFromFloat(@round(mc.time * tpq))));
                const len: core.Tick = @max(core.time.ticks_per_quarter / 4, @as(core.Tick, @intFromFloat(@round(@max(mc.duration, 0.25) * tpq))));
                const cid = (app.applyCommand(.{
                    .add_midi_clip = .{
                        .track = tid,
                        .start = start,
                        .length = len,
                        .name = core.Name.from(if (mc.name.len > 0) mc.name else "MIDI"),
                    },
                }) catch continue).created;
                for (mc.notes) |nt| {
                    const nt_tick: core.Tick = @max(0, @as(core.Tick, @intFromFloat(@round(nt.time * tpq))));
                    const nt_len: core.Tick = @max(1, @as(core.Tick, @intFromFloat(@round(@max(nt.duration, 1.0 / 64.0) * tpq))));
                    _ = app.applyCommand(.{
                        .add_note = .{
                            .clip = cid,
                            .tick = nt_tick,
                            .length = nt_len,
                            .key = @min(nt.key, 127),
                            .velocity = std.math.clamp(nt.vel, 0.01, 1.0),
                        },
                    }) catch {};
                }
            }

            if (tr.eq_bands.len > 0) {
                if (app.applyCommand(.{ .add_device = .{ .track = tid, .kind = .eq } })) |res| {
                    const eq_id = res.created;
                    const max_b = @min(tr.eq_bands.len, core.project.eq_bands);
                    for (tr.eq_bands[0..max_b], 0..) |eb, bi| {
                        const ek: core.project.EqBandKind = switch (eb.band_type) {
                            .bell => .bell,
                            .low_shelf => .low_shelf,
                            .high_shelf => .high_shelf,
                            .low_cut => .low_cut,
                            .high_cut => .high_cut,
                            .notch => .notch,
                            .band_pass => .band_pass,
                        };
                        _ = app.applyCommand(.{
                            .set_eq_band = .{
                                .device = eq_id,
                                .band = @intCast(bi),
                                .value = .{
                                    .on = eb.enabled,
                                    .kind = ek,
                                    .freq_hz = std.math.clamp(@as(f32, @floatCast(eb.freq)), 20.0, 20_000.0),
                                    .gain_db = std.math.clamp(@as(f32, @floatCast(eb.gain)), -24.0, 24.0),
                                    .q = std.math.clamp(@as(f32, @floatCast(eb.q)), 0.1, 18.0),
                                },
                            },
                        }) catch {};
                    }
                } else |_| {}
            }
        }
        std.log.info(".dawproject import {s}: {d} track(s)", .{ std.fs.path.basename(path), imported });
        return imported;
    }

    fn parseHexColor(s: []const u8) ?u32 {
        const hex = if (s.len > 0 and s[0] == '#') s[1..] else s;
        if (hex.len != 6) return null;
        return std.fmt.parseInt(u32, hex, 16) catch null;
    }

    /// R39: sonify PDB 8EE9's 15-bp `5'-ATAAAAGGA[ATG]GGG-3'` duplex into a musical MIDI clip
    /// on the currently selected (or newly created) MIDI track at the playhead.
    pub fn sonifyHelix(app: *App, scale_idx: u8) !void {
        const hu = ui.view.helix_ui;
        var target_track: ?core.Id = null;
        if (app.win) |w| if (w.view.sel_track) |sid| if (app.project.trackIndex(sid)) |ti| {
            if (app.project.tracks.items[ti].kind == .midi) target_track = sid;
        };
        if (target_track == null) {
            for (app.project.tracks.items) |*tr| {
                if (tr.kind == .midi and tr.role == .normal) {
                    target_track = tr.id;
                    break;
                }
            }
        }
        const tid = target_track orelse (try app.applyCommand(.{
            .add_track = .{ .name = core.Name.from("8EE9 ATG"), .color = 0x00f0d8, .kind = .midi },
        })).created;

        const tpq = core.time.ticks_per_quarter;
        const start: core.Tick = @max(0, app.engine.snapshot().playhead);
        const clip_len: core.Tick = 8 * tpq; // 2 bars (16 eighth-note steps)
        const cid = (try app.applyCommand(.{
            .add_midi_clip = .{
                .track = tid,
                .start = start,
                .length = clip_len,
                .name = core.Name.from("8EE9 5'-ATG-3'"),
                .color = 0x00f0d8,
            },
        })).created;

        var buf: [64]hu.CodonNote = undefined;
        const n = hu.buildCodonNotes(scale_idx, &buf);
        for (buf[0..n]) |nt| {
            _ = app.applyCommand(.{
                .add_note = .{
                    .clip = cid,
                    .tick = nt.tick,
                    .length = nt.length,
                    .key = nt.key,
                    .velocity = nt.velocity,
                },
            }) catch {};
        }
        if (app.win) |w| {
            w.view.sel_track = tid;
            w.view.sel_clip = cid;
            w.view.pr.clip = cid;
        }
        const sc_name = hu.scale_names[scale_idx % hu.scale_names.len];
        app.say("Sonified PDB 8EE9 5'-ATG-3' ({d} notes, {s})", .{ n, sc_name });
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
            var on_screen = n.visible and cx >= 0 and cy >= 0 and (n.win_w == 0 or cx < n.win_w) and (n.win_h == 0 or cy < n.win_h);
            // polish-3: a track row cut by the arrangement's edge is "visible" but its centre is
            // under the panel below it; the click would land there, so it scrolls in first
            if (on_screen and std.mem.startsWith(u8, id, "arrangement.")) if (try app.nodeBounds("arrangement")) |ab| {
                if (cy < ab.y or cy >= ab.y + ab.h) on_screen = false;
            };
            // a clip must be inside the lanes: since D117 the track headers sit right of the lanes
            // (the arrangement's rect spans both), and a clip scrolled under them is hidden there
            const clipish = std.mem.startsWith(u8, id, "arrangement.") and (std.mem.indexOf(u8, id, ".clip.") != null or std.mem.indexOf(u8, id, ".midi_clip.") != null);
            const lanes = if (clipish) try app.nodeBounds("arrangement.selection") else null;
            if (on_screen) if (lanes) |lb| {
                if (cx < lb.x or cx >= lb.x + lb.w) on_screen = false;
            };
            if (on_screen) return .{ .hit = id, .x = cx, .y = cy, .scrolled = scrolled };
            if (tries == 4) return error.NotVisible;
            // M5: devices scroll inside the rack (horizontally), everything else in the arrangement
            const in_rack = std.mem.startsWith(u8, id, "device_panel.device.");
            const arr = lanes orelse (try app.nodeBounds(if (in_rack) "device_panel.rack" else "arrangement")) orelse return error.NotVisible;
            const ax = arr.x + arr.w / 2;
            const ay = arr.y + arr.h / 2;
            const dx = if (cx < arr.x or cx >= arr.x + arr.w) cx - ax else 0;
            const dy = if (in_rack) 0 else if (cy < arr.y or cy >= arr.y + arr.h) cy - ay else 0;
            if (dx == 0 and dy == 0) return error.NotVisible; // hidden for another reason (e.g. a closed panel)
            // a wheel at the rack centre could land on a parameter (wheel = value), so the rack
            // offset moves directly; the next frame clamps it
            if (in_rack) w.view.rack_scroll = @max(0, w.view.rack_scroll + dx) else try w.inject(.{ .scroll = .{ .x = ax, .y = ay, .dx = dx, .dy = dy } });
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
        const aliases = .{ .{ "return", ui.Key.enter }, .{ "esc", ui.Key.escape }, .{ " ", ui.Key.space }, .{ "del", ui.Key.delete }, .{ "=", ui.Key.equal }, .{ "+", ui.Key.equal }, .{ "plus", ui.Key.equal }, .{ "-", ui.Key.minus }, .{ "/", ui.Key.slash }, .{ "?", ui.Key.slash }, .{ "[", ui.Key.bracket_left }, .{ "]", ui.Key.bracket_right } };
        if (n.len == 1 and n[0] >= '0' and n[0] <= '9') {
            var db: [8]u8 = undefined;
            const dn = std.fmt.bufPrint(&db, "digit{c}", .{n[0]}) catch return null;
            return std.meta.stringToEnum(ui.Key, dn);
        }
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

    /// ui_right_click (D81): a right-button press and release.
    pub fn rightClick(app: *App, t: mcp.ClickTarget) !mcp.ClickResult {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        const res = try app.targetPoint(t);
        try w.inject(.{ .pointer_down = .{ .x = res.x, .y = res.y, .button = .right } });
        try w.inject(.{ .pointer_up = .{ .x = res.x, .y = res.y } });
        app.uiStep();
        return res;
    }

    /// ui_hover: the pointer moves there (no button), then a frame so hover-driven UI updates.
    pub fn hover(app: *App, t: mcp.ClickTarget) !mcp.ClickResult {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        const res = try app.targetPoint(t);
        try w.inject(.{ .pointer_move = .{ .x = res.x, .y = res.y } });
        app.uiStep();
        app.uiStep(); // the Inspector resolves the element after the frame that saw the move
        return res;
    }

    /// ui_scroll (D154): one wheel / trackpad scroll, or a pinch, at a window point.
    pub fn wheel(app: *App, e: mcp.WheelEvent) !void {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        if (e.magnify != 0) {
            try w.inject(.{ .magnify = .{ .x = e.x, .y = e.y, .amount = e.magnify } });
        } else {
            try w.inject(.{ .scroll = .{ .x = e.x, .y = e.y, .dx = e.dx, .dy = e.dy, .mods = .{ .shift = e.mods.shift, .alt = e.mods.alt, .ctrl = e.mods.ctrl, .cmd = e.mods.cmd } } });
        }
        app.uiStep();
    }

    /// ui_double_click (M4): the second press carries clicks = 2.
    pub fn doubleClick(app: *App, t: mcp.ClickTarget) !mcp.ClickResult {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        const res = try app.targetPoint(t);
        try w.inject(.{ .pointer_down = .{ .x = res.x, .y = res.y } });
        try w.inject(.{ .pointer_up = .{ .x = res.x, .y = res.y } });
        try w.inject(.{ .pointer_down = .{ .x = res.x, .y = res.y, .clicks = 2 } });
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
        // legs: from → each `via` point → to, `steps` moves each
        var pts: [mcp.max_drag_via + 2][2]f32 = undefined;
        var np: usize = 0;
        pts[np] = .{ a.x, a.y };
        np += 1;
        for (d.via[0..d.n_via]) |q| {
            pts[np] = q;
            np += 1;
        }
        pts[np] = .{ b.x, b.y };
        np += 1;
        const em = d.end_mods orelse d.mods;
        const end_mods: ui.Mods = .{ .shift = em.shift, .alt = em.alt, .ctrl = em.ctrl, .cmd = em.cmd };
        for (pts[0 .. np - 1], pts[1..np], 0..) |p0, p1, leg| {
            const m = if (leg + 2 == np) end_mods else mods; // the last leg: `end_mods`
            for (1..@as(usize, @max(d.steps, 1)) + 1) |i| {
                const f = @as(f32, @floatFromInt(i)) / steps;
                try w.inject(.{ .pointer_move = .{ .x = p0[0] + (p1[0] - p0[0]) * f, .y = p0[1] + (p1[1] - p0[1]) * f, .mods = m } });
                app.uiStep();
            }
        }
        if (d.hold) return .{ .from = a, .to = b }; // the gesture stays in progress
        try w.inject(.{ .pointer_up = .{ .x = b.x, .y = b.y, .mods = end_mods } });
        app.uiStep();
        return .{ .from = a, .to = b };
    }

    pub fn key(app: *App, k: mcp.KeyEvent) !void {
        const w = app.win orelse return error.Unsupported;
        const kk = parseKey(k.key) orelse return error.UnknownKey;
        try w.inject(.{ .key = .{ .key = kk, .mods = .{ .shift = k.mods.shift, .alt = k.mods.alt, .ctrl = k.mods.ctrl, .cmd = k.mods.cmd } } });
        app.uiStep();
    }

    pub fn typeText(app: *App, text: []const u8) !void {
        const w = app.win orelse return error.Unsupported;
        try w.inject(.{ .text = .{ .text = text } });
        app.uiStep();
    }

    /// D77: Classic (default, Live-style) ⇄ Console; any other theme goes to Console.
    pub fn toggleLook(app: *App) void {
        const w = app.win orelse return;
        const to: []const u8 = if (w.view.tok.look.isConsole()) "classic" else "console";
        w.setTheme(to) catch |e| return app.say("Theme {s}: {s}", .{ to, @errorName(e) });
        app.say("Look: {s}", .{w.view.tok.look.name.slice()});
    }

    /// Live workflow gaps (punch, tap tempo, Capture MIDI, live MIDI input) over MCP.
    pub fn liveTools(app: *App, r: mcp.LiveRequest, _: std.mem.Allocator, s: *Stringify) !void {
        return live_ctl.handle(app, r, s);
    }

    /// MCP history_* / project_save_copy (R27 H3).
    pub fn historyTools(app: *App, r: mcp.HistoryRequest, _: std.mem.Allocator, s: *Stringify) !void {
        return history_ctl.mcpRequest(app, r, s);
    }

    /// D59 themes over MCP (ui_theme_list / get / set / patch).
    pub fn theme(app: *App, r: mcp.ThemeRequest, _: std.mem.Allocator, s: *Stringify) !void {
        const w = app.win orelse return error.Unsupported;
        switch (r) {
            .list => return w.themeList(s),
            .get => {},
            .set => |id| try w.setTheme(id),
            .patch => |json| try w.patchTheme(json),
        }
        app.uiStep();
        try w.themeInfo(s);
    }

    /// D27/D68 `area_*` / `workspace_*` tools: run on the view, then a frame so the result shows.
    pub fn area(app: *App, r: mcp.AreaRequest, arena: std.mem.Allocator, s: *Stringify) !void {
        const w = app.win orelse return error.Unsupported;
        app.uiStep();
        var aw: Io.Writer.Allocating = .init(arena);
        try ui.view.av.mcp(&w.view, .{ .op = r.op, .area = r.area, .other = r.other, .editor = r.editor, .dir = r.dir, .side = r.side, .frac = r.frac, .size = r.size, .zoom = r.zoom, .visible = r.visible, .rect = r.rect, .name = r.name, .device = r.device }, &aw.writer);
        app.uiStep();
        try s.beginWriteRaw();
        try s.writer.writeAll(aw.written());
        s.endWriteRaw();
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
    const Kind = enum { render, save, open, als, aaf, join, mixdown, stems, track, rdialog };
    const X = engine.export_;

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
    /// Save As: media only history steps use, copied too (owned).
    history_media: []core.project.Media = &.{},
    /// `.als` import: a copy of the installed plug-ins (VST2 devices load as their VST3/AU).
    installed: []io_mod.als.Installed = &.{},
    installed_arena: ?std.heap.ArenaAllocator = null,
    same_folder: bool = true,
    range: engine.Range = .{},
    render_progress: engine.Progress = .{},
    /// save/open: files handled out of `steps`.
    done_steps: std.atomic.Value(u32) = .init(0),
    steps: u32 = 1,
    /// Result JSON built by the worker (owned), and a status-line summary.
    result_json: ?[]u8 = null,
    message: []u8 = &.{},
    /// render: graph + plugin instances prepared on the main thread (destroyed there too).
    offline: ?*engine.Offline = null,
    /// D111 render dialog export (prepared on the main thread, rendered on the worker).
    rd: ?*render_ctl.Job = null,
    /// docs/export.md: mixdown / stems / freeze / bounce (prepared and destroyed on the main
    /// thread, rendered on the worker).
    xr: ?*X.Render = null,
    enc: X.Encode = .{},
    /// stems: output names (one per stream, owned).
    stem_names: [][]u8 = &.{},
    /// freeze / bounce: the request, where the media goes, and the rendered WAV (owned).
    track_req: mcp.TrackRender = .{ .track = 0, .op = .freeze },
    track_range_start: core.Tick = 0,
    track_wav: []u8 = &.{},
    /// join: the new session (owned until handed to the App), identity and network.
    session: ?*collab.Session = null,
    ident: collab.Identity = .{ .user_id = "", .name = "" },
    network: collab.Network = .n0,

    fn start(app: *App, job: *mcp.Job) !*Long {
        const gpa = app.gpa;
        const l = try gpa.create(Long);
        l.* = .{ .kind = switch (job.req) {
            .render_offline => .render,
            .save => .save,
            .open => .open,
            .open_als => .als,
            .open_aaf => .aaf,
            .session_join => .join,
            .export_mixdown => .mixdown,
            .export_stems => .stems,
            .render_track => .track,
            .render_export => .rdialog,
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
                // plugin instances for the render load here (main-thread rules); the worker renders
                l.offline = try engine.Offline.prepare(gpa, &l.project, l.store, app.off_loader.loader());
            },
            .save => |path| {
                // plugin states → plugins/<hash>.bin in the target folder, recorded in the project
                var changes: std.ArrayList(plugin_ctl.PluginCtl.StateChange) = .empty;
                defer changes.deinit(gpa);
                if (app.session) |sess|
                    app.plugs.saveStatesShared(app.engine, &app.project, sess, &changes) catch |e| std.log.warn("plugin states not shared: {t}", .{e})
                else
                    app.plugs.saveStates(app.engine, &app.project, path, &changes) catch |e| std.log.warn("plugin states not saved: {t}", .{e});
                for (changes.items) |c| _ = app.applyCommand(.{ .set_plugin_state = .{ .device = c.device, .state_path = c.path } }) catch {};
                l.path = try gpa.dupe(u8, path);
                l.old_folder = try gpa.dupe(u8, app.folder);
                l.same_folder = std.mem.eql(u8, std.mem.trimEnd(u8, path, "/"), std.mem.trimEnd(u8, app.folder, "/"));
                l.project = try app.project.clone(gpa);
                if (!l.same_folder) l.project.name = core.Name.from(App.saveAsName(path)); // Save As: named after the file (Live)
                if (!l.same_folder) l.history_media = app.historyMediaFor();
                l.steps = @intCast(1 + (if (l.same_folder) 0 else app.project.media.items.len + l.history_media.len));
            },
            .open => |path| l.path = try gpa.dupe(u8, path),
            .export_mixdown => |x| {
                l.path = try gpa.dupe(u8, x.path);
                l.project = try app.project.clone(gpa);
                l.store = app.media;
                l.enc = encodeOf(x.opts);
                l.xr = try X.Render.prepare(gpa, &l.project, l.store, app.off_loader.loader(), .{ .start = x.range.start, .end = endOf(&l.project, x.range.end), .tail = tailOf(x.opts) });
            },
            .render_export => |x| {
                var arena = std.heap.ArenaAllocator.init(gpa);
                defer arena.deinit();
                var r = x;
                if (r.end <= 0) r.end = app.renderEnd(r.start);
                const path = if (x.path.len > 0) x.path else (try app.askRenderPath(arena.allocator(), x.settings)) orelse return error.Canceled;
                l.rd = try render_ctl.Job.prepare(gpa, app.io, &app.project, app.media, app.off_loader.loader(), r, path);
            },
            .export_stems => |x| {
                l.path = try gpa.dupe(u8, x.dir);
                l.project = try app.project.clone(gpa);
                l.store = app.media;
                l.enc = encodeOf(x.opts);
                var stems: std.ArrayList(X.Stem) = .empty;
                defer stems.deinit(gpa);
                var names: std.ArrayList([]u8) = .empty;
                errdefer {
                    for (names.items) |n| gpa.free(n);
                    names.deinit(gpa);
                }
                if (x.include_mix) try names.append(gpa, try gpa.dupe(u8, "00 Mix.wav"));
                const point: X.CapPoint = if (!x.fx) .pre_fx else if (x.post_fader) .post_fader else .post_fx;
                for (l.project.tracks.items) |t| {
                    if (x.tracks.len > 0) {
                        if (std.mem.indexOfScalar(core.Id, x.tracks, t.id) == null) continue;
                    } else if (t.role == .main) continue;
                    try stems.append(gpa, .{ .track = t.id, .point = point });
                    try names.append(gpa, try stemName(gpa, stems.items.len, t.name.slice()));
                }
                if (stems.items.len == 0 and !x.include_mix) return error.BadValue;
                l.stem_names = try names.toOwnedSlice(gpa);
                l.xr = try X.Render.prepare(gpa, &l.project, l.store, app.off_loader.loader(), .{ .start = x.range.start, .end = endOf(&l.project, x.range.end), .tail = tailOf(x.opts), .mix = x.include_mix, .stems = stems.items });
            },
            .render_track => |x| {
                l.track_req = x;
                l.track_req.clips = &.{}; // not needed after prepare (the job arena owns them)
                l.project = try app.project.clone(gpa);
                l.store = app.media;
                const job_kind: X.TrackJob = if (x.op == .freeze) .freeze else if (x.clips.len > 0 or !x.with_fx) .bounce_clips else .bounce_fx;
                var range: ?[2]core.Tick = null;
                if (x.clips.len > 0) range = try clipSpan(&l.project, x.track, x.clips);
                l.track_range_start = if (range) |r| r[0] else (X.trackExtent(&l.project, x.track) orelse return error.BadValue).start;
                l.xr = try X.prepareTrack(gpa, &l.project, l.store, app.off_loader.loader(), x.track, job_kind, range, null);
            },
            .session_join => |o| {
                l.old_folder = try gpa.dupe(u8, o.ticket); // the ticket
                l.path = if (o.folder) |f| try gpa.dupe(u8, f) else try freeFolder(gpa, app.io, app.folder, "Shared");
                if (hasProjectAt(app.io, l.path)) return error.AlreadyExists;
                l.ident = app.identity(); // borrowed from the App (outlives the job)
                l.network = app.collab_network;
            },
            .open_aaf => |o| {
                l.old_folder = try gpa.dupe(u8, o.path); // the .aaf
                l.path = if (o.folder) |f| try gpa.dupe(u8, f) else try alsFolder(gpa, app.io, app.folder, o.path);
                if (hasProjectAt(app.io, l.path)) return error.AlreadyExists;
            },
            .open_als => |o| {
                l.old_folder = try gpa.dupe(u8, o.path); // the .als
                l.path = if (o.folder) |f| try gpa.dupe(u8, f) else try alsFolder(gpa, app.io, app.folder, o.path);
                if (hasProjectAt(app.io, l.path)) return error.AlreadyExists;
                // copied: a background rescan may replace the catalog while the job runs
                l.installed_arena = .init(gpa);
                const ia = l.installed_arena.?.allocator();
                var cat: std.ArrayList(plugins.Info) = .empty;
                try app.plugs.catalog(&cat, ia);
                l.installed = try ia.alloc(io_mod.als.Installed, cat.items.len);
                for (cat.items, l.installed) |i, *o2| o2.* = .{ .format = i.format, .uid = try ia.dupe(u8, i.uid), .name = try ia.dupe(u8, i.name) };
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
        gpa.free(l.history_media);
        if (l.installed_arena) |*a| a.deinit();
        if (l.result_json) |j| gpa.free(j);
        gpa.free(l.message);
        if (l.session) |s| s.close();
        if (l.offline) |o| o.destroy();
        if (l.xr) |x| x.destroy();
        if (l.rd) |r| r.destroy();
        for (l.stem_names) |n| gpa.free(n);
        gpa.free(l.stem_names);
        gpa.free(l.track_wav);
        gpa.destroy(l);
    }

    fn cancel(l: *Long) void {
        l.render_progress.cancel.store(true, .release);
    }

    fn fraction(l: *Long) f32 {
        if (l.kind == .render or l.kind == .mixdown or l.kind == .stems or l.kind == .track or l.kind == .rdialog) return l.render_progress.fraction();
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
                testHook("render"); // D119 crash tests
                _ = try l.offline.?.renderTo(l.io, l.range, cwd, l.path, &l.render_progress);
                try l.credits();
            },
            .mixdown => try l.exportMixdown(),
            .stems => try l.exportStems(),
            .rdialog => {
                const rd = l.rd.?;
                try rd.work(&l.render_progress);
                l.result_json = try rd.resultJson(l.gpa);
                l.message = try std.fmt.allocPrint(l.gpa, "Exported {d} file(s) to {s} ({d:.1}x real time)", .{ rd.written.items.len, rd.dir, if (rd.wall_s > 0) @as(f64, @floatFromInt(rd.frames)) / rd.renders[0].sampleRate() / rd.wall_s else 0 });
            },
            .track => {
                var m = try X.MemSink.init(l.gpa, 1);
                defer m.deinit();
                try l.xr.?.run(m.sink(), &l.render_progress);
                l.track_wav = try X.trackWav(l.gpa, l.xr.?, &m);
            },
            .als => try l.importAls(),
            .aaf => try l.importAaf(),
            .join => {
                try cwd.createDirPath(l.io, l.path);
                const s = try collab.Session.joinWith(l.gpa, l.path, l.ident, l.old_folder, .{ .network = l.network, .version = app_version, .build = build_id });
                l.session = s;
                _ = try s.materialize(&l.project);
                _ = sanitize.sanitize(&l.project);
                const store = try l.gpa.create(io_mod.MediaStore);
                store.* = io_mod.MediaStore.init(l.gpa, l.io);
                l.store = store;
                l.store_owned = true;
                s.syncMedia();
                l.result_json = try std.json.Stringify.valueAlloc(l.gpa, .{ .ok = true, .path = l.path, .tracks = l.project.tracks.items.len, .media = l.project.media.items.len }, .{});
                l.message = try std.fmt.allocPrint(l.gpa, "Joined: {d} tracks; {d} media file(s) on the way", .{ l.project.tracks.items.len, l.project.media.items.len });
            },
            .save => {
                if (!l.same_folder) _ = try App.copyMediaTo(l.gpa, l.io, l.old_folder, l.path, l.project.media.items, l.history_media, &l.done_steps);
                io_mod.media_search.fingerprintAll(l.path, &l.project); // D120
                testHook("save"); // D119 tests: a crash during a save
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

    /// docs/export.md: render the mix, encode it, write it; the result reports levels.
    fn exportMixdown(l: *Long) !void {
        const re = l.xr.?;
        var m = try X.MemSink.init(l.gpa, 1);
        defer m.deinit();
        try re.run(m.sink(), &l.render_progress);
        var rep: X.Report = undefined;
        const bytes = try X.encode(l.gpa, m.get(0, re.frames), re.sampleRate(), l.enc, &rep);
        defer l.gpa.free(bytes);
        try Io.Dir.cwd().writeFile(l.io, .{ .sub_path = l.path, .data = bytes });
        l.result_json = try std.json.Stringify.valueAlloc(l.gpa, .{ .ok = true, .path = l.path, .frames = rep.frames, .sample_rate = rep.sample_rate, .peak_db = finite(rep.peak_db), .lufs = finite(rep.lufs), .gain_db = rep.gain_db, .out_peak_db = finite(rep.out_peak_db), .out_lufs = finite(rep.out_lufs) }, .{});
        l.message = try std.fmt.allocPrint(l.gpa, "Exported {s}", .{std.fs.path.basename(l.path)});
    }

    /// docs/export.md: one pass, every stream to a raw temp file, then encode them one at a time
    /// (memory: one stem, not all of them).
    fn exportStems(l: *Long) !void {
        const gpa = l.gpa;
        const re = l.xr.?;
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(l.io, l.path);
        var dir = try cwd.openDir(l.io, l.path, .{});
        defer dir.close(l.io);
        const tmp_name = ".3daw-stems-tmp";
        dir.deleteTree(l.io, tmp_name) catch {};
        try dir.createDirPath(l.io, tmp_name);
        defer dir.deleteTree(l.io, tmp_name) catch {};
        var tmp = try dir.openDir(l.io, tmp_name, .{});
        defer tmp.close(l.io);
        var fs = FileSink{ .gpa = gpa, .io = l.io, .files = try gpa.alloc(FileSink.Out, l.stem_names.len) };
        defer gpa.free(fs.files);
        var made: usize = 0;
        defer for (fs.files[0..made]) |*o| {
            gpa.free(o.buf);
            o.file.close(l.io);
        };
        for (fs.files, 0..) |*o, i| {
            var nb: [32]u8 = undefined;
            const f = try tmp.createFile(l.io, try std.fmt.bufPrint(&nb, "{d}.f32", .{i}), .{});
            const buf = try gpa.alloc(u8, 1 << 16);
            o.* = .{ .file = f, .buf = buf };
            made += 1;
        }
        try re.run(fs.sink(), &l.render_progress);
        for (fs.files) |*o| try o.flush(l.io);
        var reports: std.ArrayList(struct { file: []const u8, peak_db: ?f32, lufs: ?f32, gain_db: f32 }) = .empty;
        defer reports.deinit(gpa);
        for (l.stem_names, 0..) |name, i| {
            var nb: [32]u8 = undefined;
            const raw = try tmp.readFileAlloc(l.io, try std.fmt.bufPrint(&nb, "{d}.f32", .{i}), gpa, .unlimited);
            defer gpa.free(raw);
            const n = @min(raw.len / 8, re.streamFrames(i));
            const lch = try gpa.alloc(f32, n);
            defer gpa.free(lch);
            const rch = try gpa.alloc(f32, n);
            defer gpa.free(rch);
            const fl = std.mem.bytesAsSlice(f32, raw[0 .. n * 8]);
            for (0..n) |k| {
                lch[k] = fl[2 * k];
                rch[k] = fl[2 * k + 1];
            }
            var rep: X.Report = undefined;
            const bytes = try X.encode(gpa, .{ lch, rch }, re.sampleRate(), l.enc, &rep);
            defer gpa.free(bytes);
            try dir.writeFile(l.io, .{ .sub_path = name, .data = bytes });
            try reports.append(gpa, .{ .file = name, .peak_db = finite(rep.out_peak_db), .lufs = finite(rep.out_lufs), .gain_db = rep.gain_db });
        }
        l.result_json = try std.json.Stringify.valueAlloc(gpa, .{ .ok = true, .dir = l.path, .frames = re.frames, .stems = reports.items }, .{});
        l.message = try std.fmt.allocPrint(gpa, "Exported {d} stem(s) to {s}", .{ l.stem_names.len, l.path });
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

    /// D100: MP3 / AAC / FLAC / ALAC… in a Live set → 32-bit float WAV bytes at the file's own
    /// rate, through AudioToolbox (`audiofile.decode`), for the importer's `Options.decode`.
    fn decodeToWav(gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        var d = try audiofile.decode(gpa, path, null);
        defer d.deinit(gpa);
        if (d.frames() == 0) return error.Empty;
        // D100: start the audio where Live does (Live keeps the MP3 decoder delay that
        // AudioToolbox trims; `als.liveDecoderDelay`)
        const pad = io_mod.als.liveDecoderDelay(path);
        if (pad == 0) return io_mod.wav.write(gpa, d.channels, @intFromFloat(@round(d.sample_rate)), .f32);
        const chans = try gpa.alloc([]f32, d.channels.len);
        defer gpa.free(chans);
        var made: usize = 0;
        defer for (chans[0..made]) |c| gpa.free(c);
        for (d.channels, chans) |src, *dst| {
            dst.* = try gpa.alloc(f32, src.len + pad);
            made += 1;
            @memset(dst.*[0..pad], 0);
            @memcpy(dst.*[pad..], src);
        }
        return io_mod.wav.write(gpa, chans, @intFromFloat(@round(d.sample_rate)), .f32);
    }

    /// `.als` → new project folder (media copied/converted, project.json saved) → loaded store.
    fn importAls(l: *Long) !void {
        const gpa = l.gpa;
        var r = try io_mod.als.importAlsOpts(gpa, l.io, l.old_folder, l.path, .{ .installed = l.installed, .decode = decodeToWav });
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
            .time_sig = [2]u16{ rep.time_sig[0], rep.time_sig[1] }, // [2]u8 would serialise as a 2-byte string ("\u0004\u0004")
            .tracks = r.project.tracks.items.len,
            .clips = clips,
            .counts = rep.counts,
            .skipped = rep.lines,
            .missing = rep.missing,
            .plugins = rep.plugins,
        }, .{});
        l.message = try std.fmt.allocPrint(gpa, "Imported {s}: {d} tracks, {d} clips; {d} note(s), {d} sample(s) missing", .{ std.fs.path.basename(l.old_folder), r.project.tracks.items.len, clips, rep.lines.len, rep.missing.len });
        l.project = r.project;
        l.store = store;
        l.store_owned = true;
    }

    /// `.aaf` → new project folder (media written/copied, project.json saved) → loaded store.
    fn importAaf(l: *Long) !void {
        const gpa = l.gpa;
        var r = try io_mod.aaf.importAaf(gpa, l.io, l.old_folder, l.path, .{});
        defer r.report.deinit();
        errdefer r.project.deinit(gpa);
        try io_mod.project_file.save(gpa, l.io, Io.Dir.cwd(), l.path, &r.project);
        l.steps = @intCast(@max(1, r.project.media.items.len));
        const store = try gpa.create(io_mod.MediaStore);
        errdefer gpa.destroy(store);
        store.* = io_mod.MediaStore.init(gpa, l.io);
        errdefer store.deinit();
        _ = try io_mod.project_file.loadMediaProgress(gpa, l.io, Io.Dir.cwd(), l.path, &r.project, store, &l.done_steps);
        const rep = &r.report;
        l.result_json = try std.json.Stringify.valueAlloc(gpa, .{
            .ok = true,
            .path = l.path,
            .aaf = l.old_folder,
            .creator = rep.creator,
            .sequence = rep.sequence_name,
            .sample_rate = rep.sample_rate,
            .tempo_bpm = rep.tempo_bpm,
            .counts = rep.counts,
            .markers = rep.markers.items,
            .skipped = rep.lines.items,
            .missing = rep.missing.items,
        }, .{});
        l.message = try std.fmt.allocPrint(gpa, "Imported {s}: {d} tracks, {d} clips; {d} note(s), {d} file(s) missing", .{ std.fs.path.basename(l.old_folder), rep.counts.tracks, rep.counts.clips, rep.lines.items.len, rep.missing.items.len });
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

/// `<dir of current project>/<stem>.3daw`, or "<stem> 2.3daw"… when taken.
fn freeFolder(gpa: std.mem.Allocator, io: Io, current: []const u8, stem: []const u8) ![]u8 {
    const base = std.fs.path.dirname(current) orelse ".";
    var k: usize = 1;
    while (k < 1000) : (k += 1) {
        const f = if (k == 1) try std.fmt.allocPrint(gpa, "{s}/{s}.3daw", .{ base, stem }) else try std.fmt.allocPrint(gpa, "{s}/{s} {d}.3daw", .{ base, stem, k });
        Io.Dir.cwd().access(io, f, .{}) catch return f;
        gpa.free(f);
    }
    return error.AlreadyExists;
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


// ---------------------------------------------------------------- docs/export.md helpers

/// Streams to raw interleaved f32 files (stems: encoded one at a time afterwards).
const FileSink = struct {
    /// Own buffering + positional writes (one file per stream).
    const Out = struct {
        file: Io.File,
        buf: []u8,
        used: usize = 0,
        off: u64 = 0,

        fn flush(o: *Out, io: Io) !void {
            if (o.used == 0) return;
            try o.file.writePositionalAll(io, o.buf[0..o.used], o.off);
            o.off += o.used;
            o.used = 0;
        }
    };
    gpa: std.mem.Allocator,
    io: Io,
    files: []Out,

    fn sink(f: *FileSink) engine.export_.Sink {
        return .{ .ctx = f, .put = put };
    }

    fn put(ctx: *anyopaque, stream: usize, l: []const f32, r: []const f32) anyerror!void {
        const f: *FileSink = @ptrCast(@alignCast(ctx));
        const o = &f.files[stream];
        for (l, r) |a, b| {
            if (o.used + 8 > o.buf.len) try o.flush(f.io);
            o.buf[o.used..][0..4].* = @bitCast(a);
            o.buf[o.used + 4 ..][0..4].* = @bitCast(b);
            o.used += 8;
        }
    }
};

fn encodeOf(o: mcp.ExportOpts) engine.export_.Encode {
    return .{
        .format = switch (o.format) {
            .wav16 => .pcm16,
            .wav24 => .pcm24,
            .wav32f => .f32,
        },
        .sample_rate = o.sample_rate,
        .dither = if (o.dither) .tpdf else .none,
        .normalize_db = o.normalize_db,
        .loudness_lufs = o.loudness_lufs,
    };
}

fn tailOf(o: mcp.ExportOpts) engine.export_.Tail {
    if (o.tail_auto) return .{ .auto = o.tail_s orelse engine.export_.max_auto_tail_s };
    if (o.tail_s) |s| if (s > 0) return .{ .seconds = s };
    return .none;
}

fn endOf(p: *const core.Project, end: core.Tick) core.Tick {
    return if (end > 0) end else engine.engine.projectEnd(p);
}

/// JSON-friendly: −inf (silence, no loudness) as null.
fn finite(x: f32) ?f32 {
    return if (std.math.isFinite(x)) x else null;
}

fn stemName(gpa: std.mem.Allocator, n: usize, track: []const u8) ![]u8 {
    var clean: [48]u8 = undefined;
    var k: usize = 0;
    for (track) |c| {
        if (k == clean.len) break;
        clean[k] = if (c == '/' or c == '\\' or c == ':' or c < 0x20) '_' else c;
        k += 1;
    }
    return std.fmt.allocPrint(gpa, "{d:0>2} {s}.wav", .{ n, if (k == 0) "Track" else clean[0..k] });
}

/// The span of `clips` on `track`, grown until no main-lane clip is cut by it (bounce in place
/// never splits a clip).
fn clipSpan(p: *const core.Project, track: core.Id, clips: []const core.Id) ![2]core.Tick {
    const t = &p.tracks.items[p.trackIndex(track) orelse return error.NotFound];
    var a: core.Tick = std.math.maxInt(core.Tick);
    var b: core.Tick = std.math.minInt(core.Tick);
    for (clips) |id| {
        const c = for (t.clips.items) |*x| {
            if (x.id == id and x.lane == core.project.none) break x;
        } else return error.NotFound;
        a = @min(a, c.start);
        b = @max(b, c.start + c.length);
    }
    var grew = true;
    while (grew) {
        grew = false;
        for (t.clips.items) |c| if (c.lane == core.project.none and c.start < b and c.start + c.length > a and (c.start < a or c.start + c.length > b)) {
            a = @min(a, c.start);
            b = @max(b, c.start + c.length);
            grew = true;
        };
    }
    return .{ a, b };
}
