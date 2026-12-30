//! D112 continual updates, the app's side: owns the `update.Updater`, checks at start and every
//! 6 hours (packaged app only, never in test runs), answers Settings ▸ Updates, relaunches after
//! an install, and reports the app's identity for status_get: version, bundle, and which process
//! macOS holds responsible for the microphone (the .app itself, or the terminal it ran from).
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update");
const ui = @import("ui");
const mcp = @import("mcp");
const App = @import("app.zig").App;
const settings_ctl = @import("settings_ctl.zig");
const recovery_ctl = @import("recovery_ctl.zig");
const handoff = @import("handoff.zig");
const build = @import("app_build");

const T = ui.types;
const Io = std.Io;

pub const version: []const u8 = build.version;
pub const build_number: u32 = build.build_number;
const recheck_ns: i96 = 6 * 3600 * std.time.ns_per_s;
/// D199: fast live tester channel (3die.fr) checks every 30 s and stages updates in background.
const live_recheck_ns: i96 = 30 * std.time.ns_per_s;

pub const State = struct {
    u: update.Updater = undefined,
    ready: bool = false,
    auto: bool = true,
    /// D199: use 3die.fr live tester channel (false = GitHub Releases stable channel).
    live: bool = true,
    /// True when TDAW_UPDATE_URL overrides the channel URL explicitly.
    url_override: bool = false,
    /// Auto checks are allowed (a packaged app outside a test run, or TDAW_UPDATE_URL set).
    auto_allowed: bool = false,
    started: bool = false,
    quit: bool = false,
    /// This run's arguments (after argv[0]), for the relaunch.
    args: []const []const u8 = &.{},
    /// Prefs dir where `handoff.json` is written for `--resume`.
    prefs_dir: ?[]const u8 = null,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    cache_buf: [std.fs.max_path_bytes]u8 = undefined,
    macos_buf: [32]u8 = undefined,
    resp_buf: [std.fs.max_path_bytes]u8 = undefined,
    resp_len: usize = 0,
};

/// A test run (scripts set HOME to a scratch folder, or pass --prefs): no automatic checks.
fn testRun(prefs_given: bool) bool {
    if (prefs_given) return true;
    if (std.c.getenv("TDAW_NO_UPDATE_CHECK")) |e| if (e[0] != 0 and e[0] != '0') return true;
    var rb: [1024]u8 = undefined;
    const real = @import("plugins").paths.realHome(&rb) orelse return false;
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return false;
    return !std.mem.eql(u8, std.mem.trimEnd(u8, home, "/"), std.mem.trimEnd(u8, real, "/"));
}

/// Called once after the App exists. `auto` and `live` come from settings.zon.
pub fn init(app: *App, auto: bool, live: bool, prefs_dir: ?[]const u8, prefs_given: bool, args: []const []const u8) void {
    const s = &app.upd;
    s.args = args;
    s.auto = auto;
    s.live = live;
    s.prefs_dir = prefs_dir;
    const env_url: ?[]const u8 = if (std.c.getenv("TDAW_UPDATE_URL")) |v| std.mem.span(v) else null;
    s.url_override = env_url != null;
    var app_path: ?[]const u8 = null;
    if (std.process.executableDirPathAlloc(app.io, app.gpa)) |dir| {
        defer app.gpa.free(dir);
        var eb: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&eb, "{s}/3daw", .{dir})) |exe| {
            if (update.bundleOf(exe)) |b| if (b.len <= s.path_buf.len) {
                @memcpy(s.path_buf[0..b.len], b);
                app_path = s.path_buf[0..b.len];
            };
        } else |_| {}
    } else |_| {}
    // TDAW_UPDATE_BUNDLE: tests point the swap at a copy of the app instead of the running one
    if (std.c.getenv("TDAW_UPDATE_BUNDLE")) |v| {
        const b = std.mem.span(v);
        if (b.len <= s.path_buf.len) {
            @memcpy(s.path_buf[0..b.len], b);
            app_path = s.path_buf[0..b.len];
        }
    }
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "/tmp";
    const cache = std.fmt.bufPrint(&s.cache_buf, "{s}/Library/Caches/3DAW/updates", .{home}) catch "/tmp/3daw-updates";
    const macos = @import("log.zig").macosVersion(&s.macos_buf);
    const chosen_url = env_url orelse if (live) update.live_manifest_url else update.default_manifest_url;
    s.u = .{ .gpa = app.gpa, .io = app.io, .app_path = app_path, .cache = cache, .url = chosen_url, .pubkey = build.update_pubkey, .current_build = build_number, .macos = macos };
    // a dev build (no bundle) only checks when pointed at a manifest; it never installs
    if (app_path == null and env_url == null) s.u.phase.store(.off, .release);
    s.auto_allowed = env_url != null or (app_path != null and !testRun(prefs_given));
    s.ready = true;
    if (app_path) |p| {
        const n = update.cleanup(app.io, p);
        if (n > 0) std.log.info("update: removed {d} old copy/copies next to {s}", .{ n, p });
    }
    responsible(s);
    std.log.info("3DAW {s} (build {d}); bundle {s}; updates {s} from {s}; mic {t}, responsible process {s}", .{ version, build_number, app_path orelse "none (dev build)", if (s.u.phase.load(.acquire) == .off) "off" else if (s.auto and s.auto_allowed) "auto" else "manual", s.u.url, settings_ctl.micAccess(), s.resp_buf[0..s.resp_len] });
}

pub fn deinit(app: *App) void {
    if (app.upd.ready) app.upd.u.deinit();
}

/// Every frame: checks on schedule (30 s on live channel, 6 h on stable) and, on the live
/// channel with auto enabled, silently pre-stages available updates in the background so one
/// click resumes immediately (D199).
pub fn poll(app: *App) void {
    const s = &app.upd;
    if (!s.ready or !s.auto or !s.auto_allowed) return;
    const now = Io.Timestamp.now(app.io, .awake).nanoseconds;
    const p = s.u.phase.load(.acquire);
    if (p == .off or s.u.busy() or p == .installing or p == .ready) return;
    if (p == .available and s.live and s.u.app_path != null) {
        s.u.installFound();
        return;
    }
    const interval = if (s.live) live_recheck_ns else recheck_ns;
    if (!s.started or now - s.u.last_check_ns > interval) {
        s.started = true;
        s.u.last_check_ns = now;
        s.u.check();
    }
}

/// Settings ▸ Updates. Returns true when settings.zon should be saved.
pub fn apply(app: *App, r: T.SettingsReq) bool {
    const s = &app.upd;
    if (!s.ready) return false;
    switch (r) {
        .update_check => s.u.check(),
        .update_install => s.u.installFound(),
        .update_relaunch => relaunch(app),
        .update_auto => |on| {
            s.auto = on;
            return true;
        },
        .update_live => |on| {
            s.live = on;
            if (!s.url_override) {
                s.u.url = if (on) update.live_manifest_url else update.default_manifest_url;
                s.started = false;
                if (s.u.phase.load(.acquire) != .off) s.u.check();
            }
            return true;
        },
        else => {},
    }
    return false;
}

fn relaunch(app: *App) void {
    const s = &app.upd;
    if (s.u.phase.load(.acquire) != .ready) return;
    const p = s.u.app_path orelse return;
    // D199: write a seamless handoff checkpoint (unsaved project + R27 undo + view/transport/
    // guide/collab) so the new build resumes right where the tester left off in ~1 s.
    var hpath_buf: [std.fs.max_path_bytes]u8 = undefined;
    var handoff_path: ?[]const u8 = null;
    if (s.prefs_dir) |pdir| {
        const rec_dir = recovery_ctl.flushForHandoff(app);
        const snap = app.engine.snapshot();
        var cp: handoff.Checkpoint = .{
            .created_ms = @intCast(@divFloor(Io.Clock.real.now(app.io).nanoseconds, std.time.ns_per_ms)),
            .from_version = version,
            .project_folder = app.folder,
            .recovery_dir = rec_dir orelse "",
            .playhead = snap.playhead,
            .playing = snap.playing,
            .loop_on = app.core.loop.on,
            .loop_start = app.core.loop.start,
            .loop_end = app.core.loop.end,
            .collab_host = app.session != null and app.ticket != null,
            .collab_ticket = app.ticket orelse "",
        };
        if (app.win) |w| {
            const v = &w.view;
            cp.sel_track = v.sel_track orelse 0;
            cp.sel_clip = v.sel_clip orelse 0;
            cp.sel_device = v.sel_device orelse 0;
            cp.scroll_x = v.scroll_x;
            cp.scroll_y = v.scroll_y;
            cp.ppq = v.ppq;
            cp.bottom = @intFromEnum(v.bottom);
            cp.guide_active = v.guide.active;
            cp.guide_idx = v.guide.g;
            cp.guide_step = v.guide.step;
        }
        handoff_path = handoff.write(app.gpa, pdir, cp, &hpath_buf) catch |e| blk: {
            std.log.warn("handoff: checkpoint write failed ({t})", .{e});
            break :blk null;
        };
    }

    // Build relaunch args: preserve original args except any prior `--resume <path>` or `--project <path>`.
    var args_out: std.ArrayList([]const u8) = .empty;
    defer args_out.deinit(app.gpa);
    var ai: usize = 0;
    while (ai < s.args.len) : (ai += 1) {
        const a = s.args[ai];
        if (handoff_path != null and (std.mem.eql(u8, a, "--resume") or std.mem.eql(u8, a, "--project"))) {
            ai += 1; // skip value too
            continue;
        }
        args_out.append(app.gpa, a) catch break;
    }
    if (handoff_path) |hp| {
        args_out.appendSlice(app.gpa, &.{ "--resume", hp }) catch {};
    }

    // same HOME and TDAW_* switches as this run (open hands the app launchd's environment)
    var env: [24][]const u8 = undefined;
    var n: usize = 0;
    var eb: [24][1024]u8 = undefined;
    var i: usize = 0;
    while (std.c.environ[i]) |e| : (i += 1) {
        const kv = std.mem.span(e);
        if (n == env.len or kv.len > eb[n].len) continue;
        if (!std.mem.startsWith(u8, kv, "HOME=") and !std.mem.startsWith(u8, kv, "TDAW_")) continue;
        @memcpy(eb[n][0..kv.len], kv);
        env[n] = eb[n][0..kv.len];
        n += 1;
    }
    update.relaunchAfterExit(app.gpa, app.io, p, std.c.getpid(), args_out.items, env[0..n]) catch |e| {
        app.say("Relaunch failed ({t}): quit and open 3DAW again", .{e});
        return;
    };
    std.log.info("update: relaunching {s}{s}", .{ p, if (handoff_path != null) " (seamless handoff)" else "" });
    s.quit = true;
}

/// main.zig's loop ends when this is set (Relaunch).
pub fn wantsQuit(app: *const App) bool {
    return app.upd.quit;
}

fn phaseView(p: update.Phase) T.UpdatePhase {
    return @enumFromInt(@intFromEnum(p));
}

comptime {
    for (@typeInfo(update.Phase).@"enum".fields, @typeInfo(T.UpdatePhase).@"enum".fields) |a, b| std.debug.assert(std.mem.eql(u8, a.name, b.name));
}

pub fn fillStatus(app: *App, out: *T.Status) void {
    const s = &app.upd;
    if (!s.ready) return;
    const p = s.u.phase.load(.acquire);
    out.update = .{
        .phase = phaseView(p),
        .current = version,
        .found = switch (p) {
            .available, .installing, .ready, .too_new_macos, .up_to_date => s.u.version(),
            else => "",
        },
        .note = switch (p) {
            .failed => s.u.err(),
            .available, .ready => firstLine(s.u.notes()),
            else => "",
        },
        .auto = s.auto,
        .live = s.live,
    };
}

fn firstLine(t: []const u8) []const u8 {
    return t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
}

pub fn mcpStatus(app: *App) mcp.AppStatus {
    const s = &app.upd;
    var v: T.Status = .{};
    fillStatus(app, &v);
    return .{
        .version = version,
        .build = build_number,
        .bundle = if (s.ready) s.u.app_path else null,
        .update = @tagName(v.update.phase),
        .update_found = v.update.found,
        .update_note = v.update.note,
        .update_auto = s.auto and s.auto_allowed,
        .update_url = if (s.ready) s.u.url else "",
        .microphone = @tagName(settings_ctl.micAccess()),
        .responsible = s.resp_buf[0..s.resp_len],
    };
}

// ------------------------------------------------------------------ mic attribution

extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
extern "c" fn proc_pidpath(pid: c_int, buf: [*]u8, size: u32) c_int;

/// The executable macOS holds responsible for this process (TCC asks about the microphone for
/// it): 3DAW.app when opened as an app, the terminal when started from one. Private but stable
/// libsystem call, looked up at run time; empty when unavailable.
fn responsible(s: *State) void {
    if (comptime builtin.os.tag != .macos) return;
    const RTLD_DEFAULT: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
    const sym = dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid") orelse return;
    const f: *const fn (c_int) callconv(.c) c_int = @ptrCast(@alignCast(sym));
    const pid = f(std.c.getpid());
    if (pid <= 0) return;
    const n = proc_pidpath(pid, &s.resp_buf, @intCast(s.resp_buf.len));
    s.resp_len = if (n > 0) @intCast(n) else 0;
}
