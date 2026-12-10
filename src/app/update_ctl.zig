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
const build = @import("app_build");

const T = ui.types;
const Io = std.Io;

pub const version: []const u8 = build.version;
pub const build_number: u32 = build.build_number;
const recheck_ns: i96 = 6 * 3600 * std.time.ns_per_s;

pub const State = struct {
    u: update.Updater = undefined,
    ready: bool = false,
    auto: bool = true,
    /// Auto checks are allowed (a packaged app outside a test run, or TDAW_UPDATE_URL set).
    auto_allowed: bool = false,
    started: bool = false,
    quit: bool = false,
    /// This run's arguments (after argv[0]), for the relaunch.
    args: []const []const u8 = &.{},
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

/// Called once after the App exists. `auto` comes from settings.zon.
pub fn init(app: *App, auto: bool, prefs_given: bool, args: []const []const u8) void {
    const s = &app.upd;
    s.args = args;
    s.auto = auto;
    const env_url: ?[]const u8 = if (std.c.getenv("TDAW_UPDATE_URL")) |v| std.mem.span(v) else null;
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
    s.u = .{ .gpa = app.gpa, .io = app.io, .app_path = app_path, .cache = cache, .url = env_url orelse update.default_manifest_url, .pubkey = build.update_pubkey, .current_build = build_number, .macos = macos };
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

/// Every frame: the first automatic check shortly after start, then every 6 hours.
pub fn poll(app: *App) void {
    const s = &app.upd;
    if (!s.ready or !s.auto or !s.auto_allowed) return;
    const now = Io.Timestamp.now(app.io, .awake).nanoseconds;
    const p = s.u.phase.load(.acquire);
    if (p == .off or s.u.busy() or p == .installing or p == .ready) return;
    if (!s.started or now - s.u.last_check_ns > recheck_ns) {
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
        else => {},
    }
    return false;
}

fn relaunch(app: *App) void {
    const s = &app.upd;
    if (s.u.phase.load(.acquire) != .ready) return;
    const p = s.u.app_path orelse return;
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
    update.relaunchAfterExit(app.gpa, app.io, p, std.c.getpid(), s.args, env[0..n]) catch |e| {
        app.say("Relaunch failed ({t}): quit and open 3DAW again", .{e});
        return;
    };
    std.log.info("update: relaunching {s}", .{p});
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
