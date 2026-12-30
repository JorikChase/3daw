//! 3DAW entry point (docs/M1_PLAN.md step 3; notes in docs/m1/APP.md).
//!
//!   3daw [--project PATH.3daw] [--port N] [--no-audio] [--headless | --offscreen] [--root DIR] [--stats] [--theme ID] [--size WxH] [--prefs DIR] [--no-plugin-scan | --plugin-scan]
//!   3daw mcp [--url URL]                                stdio bridge to a running instance
//!
//! Threads: this (main) thread is the UI thread (Cocoa needs it). It owns the App and runs one
//! frame per display refresh (window) or at 120 Hz (`--headless`): MCP jobs (`mcp.service`),
//! recorded takes, engine publish, then the window (`uiFrame`). The MCP server has its own
//! accept/connection threads; the engine has the CoreAudio IOProc and its disk thread.
const std = @import("std");
const app_mod = @import("app");
const mcp = @import("mcp");
const plugins = @import("plugins");

const Io = std.Io;
const App = app_mod.App;
const log = app_mod.log;

/// Every std.log line also goes to ~/Library/Logs/3DAW/3daw-<date>-<pid>.log.
pub const std_options: std.Options = .{ .logFn = log.logFn };

const frame_ns: i96 = 8_333_333; // 120 Hz

var quit: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    quit.store(true, .release);
}

const usage =
    \\usage: 3daw [--project PATH.3daw] [--port N] [--no-audio] [--headless | --offscreen] [--root DIR] [--stats] [--theme ID] [--size WxH] [--prefs DIR] [--no-plugin-scan | --plugin-scan]
    \\       --root DIR: where design/tokens.json and fonts live (default: the .app's Resources, else cwd)
    \\       --theme ID: design/themes/<ID>.json (default classic, D77; console, studio-dark, studio-light, …)
    \\       --size WxH: window size in points (default 1440x900)
    \\       --prefs DIR: workspaces/prefs folder (default ~/Library/Application Support/3DAW)
    \\       --no-plugin-scan: don't scan plugins at startup (the cached catalog still loads); the
    \\         default whenever --prefs, TDAW_NO_PLUGIN_SCAN=1 or a HOME override marks a test run
    \\       --plugin-scan: scan even then
    \\       3daw mcp [--url http://127.0.0.1:7480/mcp]
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len > 1 and std.mem.eql(u8, args[1], "mcp")) {
        var url: ?[]const u8 = null;
        if (args.len > 3 and std.mem.eql(u8, args[2], "--url")) url = args[3];
        return mcp.runStdioBridge(io, gpa, .{ .url = url });
    }

    var port: u16 = mcp.server.default_port;
    var project: ?[]const u8 = null;
    var audio = true;
    var opt: RunOptions = .{ .args = args[1..] };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, a, "--project") and i + 1 < args.len) {
            i += 1;
            project = args[i];
        } else if (std.mem.eql(u8, a, "--no-audio")) {
            audio = false;
        } else if (std.mem.eql(u8, a, "--headless")) {
            opt.headless = true;
        } else if (std.mem.eql(u8, a, "--offscreen")) {
            // a window that is never shown or activated: the UI runs and MCP screenshots work
            // (offscreen renders), but nothing comes to the front (test runs)
            opt.offscreen = true;
        } else if (std.mem.eql(u8, a, "--stats")) {
            opt.stats = true;
        } else if (std.mem.eql(u8, a, "--prefs") and i + 1 < args.len) {
            // workspaces / prefs folder (default ~/Library/Application Support/3DAW); test runs
            // point it elsewhere so they never rewrite the user's saved workspaces
            i += 1;
            opt.prefs = args[i];
        } else if (std.mem.eql(u8, a, "--size") and i + 1 < args.len) {
            // window size in points, e.g. --size 1024x640 (small/large window checks over MCP)
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], 'x');
            opt.width = std.fmt.parseFloat(f32, it.next() orelse "") catch return error.BadArguments;
            opt.height = std.fmt.parseFloat(f32, it.next() orelse "") catch return error.BadArguments;
        } else if (std.mem.eql(u8, a, "--theme") and i + 1 < args.len) {
            i += 1;
            opt.theme = args[i];
        } else if (std.mem.eql(u8, a, "--no-plugin-scan")) {
            opt.plugin_scan = false;
        } else if (std.mem.eql(u8, a, "--plugin-scan")) {
            opt.plugin_scan = true;
        } else if (std.mem.eql(u8, a, "--root") and i + 1 < args.len) {
            i += 1;
            opt.root = args[i];
        } else if (std.mem.eql(u8, a, "--resume") and i + 1 < args.len) {
            // D199: seamless update handoff checkpoint (one-shot JSON written before relaunch)
            i += 1;
            opt.resume_path = args[i];
        } else if (std.mem.startsWith(u8, a, "-psn_")) {
            // Finder's old process serial number: ignored (D112, opened as an app)
        } else if (std.mem.startsWith(u8, a, "-NS") or std.mem.startsWith(u8, a, "-Apple")) {
            // AppKit defaults LaunchServices / Xcode may pass as `-Key value` pairs
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') i += 1;
        } else {
            std.debug.print(usage, .{});
            return error.BadArguments;
        }
    }
    const folder = project orelse try defaultSession(io, arena, init.environ_map);
    return run(io, gpa, arena, folder, port, audio, opt);
}

/// New, unsaved sessions live in `$TMPDIR/3daw/session-<pid>/Untitled.3daw` until saved elsewhere.
/// Session folders untouched for 7 days whose process has exited are deleted here.
fn defaultSession(io: Io, arena: std.mem.Allocator, env: *std.process.Environ.Map) ![]const u8 {
    const tmp = env.get("TMPDIR") orelse "/tmp";
    const base = try std.fmt.allocPrint(arena, "{s}/3daw", .{std.mem.trimEnd(u8, tmp, "/")});
    const removed = App.cleanOldSessions(io, base, session_max_age_s, std.c.getpid());
    if (removed > 0) std.debug.print("3DAW: removed {d} session folder(s) older than 7 days from {s}\n", .{ removed, base });
    return std.fmt.allocPrint(arena, "{s}/session-{d}/Untitled.3daw", .{ base, std.c.getpid() });
}

const session_max_age_s: i64 = 7 * 24 * 3600;

const RunOptions = struct { headless: bool = false, offscreen: bool = false, stats: bool = false, root: ?[]const u8 = null, theme: []const u8 = "classic", width: f32 = 1440, height: f32 = 900, prefs: ?[]const u8 = null, plugin_scan: ?bool = null, resume_path: ?[]const u8 = null, args: []const []const u8 = &.{} };

/// Startup plugin scan: on for a normal launch; off by default in test / e2e / screenshot runs,
/// recognised by `--prefs DIR`, TDAW_NO_PLUGIN_SCAN=1, or HOME pointing somewhere other than the
/// user's real home (scripts run `HOME=<scratch> 3daw`). `--plugin-scan` / `--no-plugin-scan`
/// decide explicitly. A skipped scan still loads the machine-wide catalog (plugins.paths).
fn pluginScan(opt: RunOptions) bool {
    if (opt.plugin_scan) |x| return x;
    if (opt.prefs != null) return false;
    if (std.c.getenv("TDAW_NO_PLUGIN_SCAN")) |e| if (e[0] != 0 and e[0] != '0') return false;
    var rb: [1024]u8 = undefined;
    const real = plugins.paths.realHome(&rb) orelse return true;
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return true;
    return std.mem.eql(u8, std.mem.trimEnd(u8, home, "/"), std.mem.trimEnd(u8, real, "/"));
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Resources root: `--root`, else `<exe dir>/../Resources` when it has design/tokens.json (the
/// packaged .app), else the cwd (a dev checkout).
fn resourcesRoot(io: Io, arena: std.mem.Allocator, given: ?[]const u8) []const u8 {
    if (given) |g| return g;
    const exe_dir = std.process.executableDirPathAlloc(io, arena) catch return ".";
    const res = std.fmt.allocPrint(arena, "{s}/../Resources", .{exe_dir}) catch return ".";
    const tok = std.fmt.allocPrint(arena, "{s}/design/tokens.json", .{res}) catch return ".";
    return if (exists(io, tok)) res else ".";
}

/// Font/asset folder: `<root>/src/ui/deps` (dev) or `<root>` itself (bundle: Resources/fonts/).
fn assetsDir(io: Io, arena: std.mem.Allocator, root: []const u8) ![:0]const u8 {
    const dev = try std.fmt.allocPrintSentinel(arena, "{s}/src/ui/deps", .{root}, 0);
    const dev_font = try std.fmt.allocPrint(arena, "{s}/fonts/Inter-Regular.ttf", .{dev});
    if (exists(io, dev_font)) return dev;
    return std.fmt.allocPrintSentinel(arena, "{s}", .{root}, 0);
}

fn run(io: Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, folder: []const u8, port: u16, audio: bool, opt: RunOptions) !void {
    log.open(io, null) catch |e| std.debug.print("3DAW: no log file ({t})\n", .{e});
    defer log.close();
    defer if (log.shuttingDown()) log.endShutdown(); // after app.destroy: the last line of a clean run
    log.installCrashHandler();
    var vb: [32]u8 = undefined;
    std.log.info("3DAW {s} starting; macOS {s}; pid {d}", .{ app_mod.build_id, log.macosVersion(&vb), std.c.getpid() });
    const root = resourcesRoot(io, arena, opt.root);
    std.log.info("resources: {s}", .{root});
    log.crumb("startup", .{});

    const scan = pluginScan(opt);
    if (!scan) std.log.info("plugin scan skipped (test run or --no-plugin-scan); using the cached catalog", .{});
    // Co-editing test hooks: TDAW_COLLAB_NETWORK=local keeps iroh on direct addresses only (two
    // instances on one machine, no relay or DNS traffic); TDAW_USER / TDAW_USER_NAME fix the identity.
    const env_net = if (std.c.getenv("TDAW_COLLAB_NETWORK")) |v| std.mem.span(v) else "";
    const net: @FieldType(app_mod.Options, "collab_network") = if (std.mem.eql(u8, env_net, "local")) .local else .n0;
    const env_user: ?[]const u8 = if (std.c.getenv("TDAW_USER")) |v| std.mem.span(v) else null;
    const env_name: ?[]const u8 = if (std.c.getenv("TDAW_USER_NAME")) |v| std.mem.span(v) else null;
    // prefs folder (workspaces, settings.zon): --prefs, else ~/Library/Application Support/3DAW
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else null;
    const prefs: ?[]const u8 = if (opt.prefs) |pp| pp else if (home) |h| try std.fmt.allocPrint(arena, "{s}/Library/Application Support/3DAW", .{h}) else null;
    // D119 crash-recovery backups: durable (never $TMPDIR, which macOS may empty)
    const recovery: ?[]const u8 = if (prefs) |pp| try std.fmt.allocPrint(arena, "{s}/recovery", .{pp}) else null;
    // D199: one-shot seamless update handoff checkpoint (--resume <handoff.json>)
    var resumed: ?std.json.Parsed(app_mod.handoff.Checkpoint) = if (opt.resume_path) |rp|
        app_mod.handoff.take(gpa, io, rp) catch |e| blk: {
            std.log.warn("handoff: could not read {s} ({t})", .{ rp, e });
            break :blk null;
        }
    else
        null;
    defer if (resumed) |*r| r.deinit();
    const open_folder = if (resumed) |*r|
        if (r.value.recovery_dir.len == 0 and r.value.project_folder.len > 0) r.value.project_folder else folder
    else
        folder;
    const app = try App.create(gpa, io, .{ .settings_dir = prefs, .project_folder = open_folder, .device = if (audio) .coreaudio else .none, .plugins = .{ .scan = scan }, .test_run = opt.prefs != null, .starter_tracks = audio and !opt.headless and opt.prefs == null and resumed == null, .args = opt.args, .recovery_dir = recovery, .collab_network = net, .user_id = env_user, .user_name = env_name });
    defer app.destroy();
    if (resumed) |*r| app.applyHandoffProject(&r.value);

    if (!opt.headless) {
        const tokens = try std.fmt.allocPrintSentinel(arena, "{s}/design/tokens.json", .{root}, 0);
        const assets = try assetsDir(io, arena, root);
        const title = try std.fmt.allocPrintSentinel(arena, "3DAW ({s})", .{app_mod.build_id}, 0);
        // D27 workspaces: shipped presets next to tokens.json; tabs/areas saved per user
        const presets = try std.fmt.allocPrint(arena, "{s}/design/presets", .{root});
        if (app.openWindow(.{ .tokens_path = tokens, .assets_dir = assets, .title = title, .presets_dir = presets, .prefs_dir = prefs, .look = opt.theme, .width = opt.width, .height = opt.height, .hidden = opt.offscreen })) {
            std.debug.print("3DAW: window open\n", .{});
        } else |e| {
            std.debug.print("3DAW: no window ({t}; run src/ui/fetch-deps.sh?); continuing headless\n", .{e});
        }
    }

    if (audio) {
        if (app.startAudio()) {
            var nb: [128]u8 = undefined;
            std.debug.print("3DAW: audio device running at {d} Hz\n", .{app.engine.sample_rate});
            std.log.info("audio: {s} at {d} Hz, buffer {?d}", .{ app.engine.deviceName(&nb), app.engine.sample_rate, app.engine.deviceBuffer() });
        } else |e| {
            std.debug.print("3DAW: audio device unavailable ({t}); continuing offline-only (render_offline still works)\n", .{e});
            std.log.warn("audio device unavailable: {t}", .{e});
        }
    } else std.debug.print("3DAW: --no-audio, offline-only\n", .{});
    if (resumed) |*r| app.applyHandoffView(&r.value);

    var mailbox: mcp.Mailbox = .{};
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = port });
    var disc: ?mcp.Discovery = mcp.Discovery.create(io, null, srv.port) catch |e| blk: {
        std.debug.print("3DAW: discovery file not written ({t})\n", .{e});
        break :blk null;
    };
    var ub: [64]u8 = undefined;
    std.debug.print("3DAW: project {s}\n3DAW: MCP server at {s}  (Ctrl-C to quit)\n", .{ app.folder, srv.url(&ub) });

    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.mem.zeroes(std.posix.sigset_t), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);

    var stats: FrameStats = .{};
    var next = Io.Timestamp.now(io, .awake).nanoseconds;
    var reason: []const u8 = "signal";
    while (!quit.load(.acquire)) {
        if (app_mod.update_ctl.wantsQuit(app)) {
            reason = "relaunch after an update";
            break;
        }
        if (app.win) |w| {
            if (w.shouldClose()) {
                reason = "window closed";
                break;
            }
            w.waitFrame(); // display-paced
        } else {
            next += frame_ns;
            const now = Io.Timestamp.now(io, .awake).nanoseconds;
            if (next > now) io.sleep(.fromNanoseconds(next - now), .awake) catch {} else next = now;
        }
        const t0 = Io.Timestamp.now(io, .awake).nanoseconds;
        frame(app, &mailbox);
        stats.add(t0, Io.Timestamp.now(io, .awake).nanoseconds);
    }
    if (opt.stats) stats.print();

    // Shutdown: Server.stop waits for open connections, which may wait on a job, so keep
    // servicing the mailbox until it returns.
    // Once only (log.beginShutdown), and logged to the file as well as stderr.
    if (!log.beginShutdown(reason)) return;
    var stopped: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, stopServer, .{ srv, &stopped });
    while (!stopped.load(.acquire)) {
        frame(app, &mailbox);
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    t.join();
    if (disc) |*d| d.remove(io);
    // app.destroy (deferred above) runs next; the final line goes out after it, before log.close
}

fn stopServer(srv: *mcp.Server, done: *std.atomic.Value(bool)) void {
    srv.stop();
    done.store(true, .release);
}

/// One UI-thread frame: `app.frame` (MCP jobs, takes, publish) → `uiFrame`.
fn frame(app: *App, mailbox: *mcp.Mailbox) void {
    app.frame(mailbox);
    uiFrame(app);
}

/// The window: `ui.Window.frame(&project, status)` (OS input, layout, draw, present); its
/// requests are applied through History with their coalesce keys. Headless: no-op.
fn uiFrame(app: *App) void {
    app.uiStep();
}

/// Frame-interval statistics for `--stats` (fps of the real app loop).
const FrameStats = struct {
    n: usize = 0,
    first: i96 = 0,
    prev: i96 = 0,
    work_ns: i96 = 0,
    intervals: [1 << 16]f32 = undefined,

    fn add(s: *FrameStats, t0: i96, t1: i96) void {
        if (s.n == 0) s.first = t0 else if (s.n - 1 < s.intervals.len) s.intervals[s.n - 1] = @floatFromInt(@divTrunc(t0 - s.prev, 1000));
        s.prev = t0;
        s.work_ns += t1 - t0;
        s.n += 1;
    }

    fn print(s: *FrameStats) void {
        if (s.n < 3) return;
        const k: usize = @min(s.n - 1, s.intervals.len); // usize: the inferred u17 overflowed at k * 99
        const iv = s.intervals[0..k];
        std.mem.sort(f32, iv, {}, std.sort.asc(f32));
        const secs: f64 = @as(f64, @floatFromInt(s.prev - s.first)) / 1e9;
        std.debug.print("3DAW stats: {d} frames in {d:.1} s = {d:.1} fps, interval p50 {d:.2} ms p99 {d:.2} ms, frame work mean {d:.2} ms\n", .{
            s.n,                                                                     secs, @as(f64, @floatFromInt(s.n - 1)) / secs, iv[k / 2] / 1000, iv[(k * 99) / 100] / 1000,
            @as(f64, @floatFromInt(s.work_ns)) / @as(f64, @floatFromInt(s.n)) / 1e6,
        });
    }
};
