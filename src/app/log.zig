//! App log file (review builds): `~/Library/Logs/3DAW/3daw-<date>-<pid>.log`, the last 20 kept.
//! Every `std.log` line goes here (and to stderr), plus session/plugin events the app logs.
//! Never logged: audio, file contents, ticket secrets (`redactTicket`).
//!
//! Crash breadcrumb: `crumb()` records the last activity in a static buffer; on SIGSEGV, SIGBUS,
//! SIGILL or SIGABRT the handler writes one final line with it (only `write(2)`, async-signal-safe),
//! then re-raises the signal with the default action.
const std = @import("std");
const Io = std.Io;

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn time(t: ?*c_long) c_long;
extern "c" fn localtime_r(t: *const c_long, out: *Tm) ?*Tm;

fn now() Tm {
    var t: c_long = time(null);
    var tmv: Tm = undefined;
    _ = localtime_r(&t, &tmv);
    _ = &t;
    return tmv;
}

pub const keep = 20;

var fd: std.c.fd_t = -1;
var path_buf: [std.fs.max_path_bytes]u8 = undefined;
var path_len: usize = 0;
var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
var dir_len: usize = 0;
var mutex: std.atomic.Mutex = .unlocked;

var marker_path: [std.fs.max_path_bytes:0]u8 = @splat(0);

/// Where the crash handler writes the crashing plugin's uid (D46, `plugin_ctl`).
pub fn setCrashMarkerPath(p: []const u8) void {
    const n = @min(p.len, marker_path.len);
    @memcpy(marker_path[0..n], p[0..n]);
    marker_path[n] = 0;
}

/// Signal-safe: write `["<uid>"]` (only the plugin whose code was running) to the marker file.
pub fn writeCrashMarker(uid: []const u8) void {
    if (marker_path[0] == 0 or uid.len == 0) return;
    const f = std.c.open(&marker_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (f < 0) return;
    defer _ = std.c.close(f);
    var b: [300]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "[\"{s}\"]", .{uid}) catch return;
    _ = std.c.write(f, s.ptr, s.len);
}

var crumb_buf: [256]u8 = undefined;
var crumb_len: std.atomic.Value(usize) = .init(0);

pub fn path() []const u8 {
    return path_buf[0..path_len];
}

pub fn dir() []const u8 {
    return dir_buf[0..dir_len];
}

pub fn isOpen() bool {
    return fd >= 0;
}

fn writeAll(bytes: []const u8) void {
    if (fd < 0) return;
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

/// Open a new log file in `log_dir` (null = ~/Library/Logs/3DAW) and prune old ones.
pub fn open(io: Io, log_dir: ?[]const u8) !void {
    const d = log_dir orelse blk: {
        const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return error.NoHome;
        break :blk try std.fmt.bufPrint(&dir_buf, "{s}/Library/Logs/3DAW", .{home});
    };
    if (d.ptr != &dir_buf) @memcpy(dir_buf[0..d.len], d);
    dir_len = d.len;
    var zb: [std.fs.max_path_bytes]u8 = undefined;
    // mkdir -p
    var i: usize = 1;
    while (i <= d.len) : (i += 1) {
        if (i == d.len or d[i] == '/') {
            const z = std.fmt.bufPrintZ(&zb, "{s}", .{d[0..i]}) catch return error.NameTooLong;
            _ = std.c.mkdir(z, 0o755);
        }
    }
    prune(io, d, keep - 1);
    const tmv = now();
    const p = try std.fmt.bufPrint(&path_buf, "{s}/3daw-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{d}.log", .{ d, @as(u32, @intCast(tmv.year + 1900)), @as(u32, @intCast(tmv.mon + 1)), @as(u32, @intCast(tmv.mday)), @as(u32, @intCast(tmv.hour)), @as(u32, @intCast(tmv.min)), @as(u32, @intCast(tmv.sec)), std.c.getpid() });
    path_len = p.len;
    const z = try std.fmt.bufPrintZ(&zb, "{s}", .{p});
    const f = std.c.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o644));
    if (f < 0) return error.OpenFailed;
    fd = f;
}

pub fn close() void {
    if (fd >= 0) _ = std.c.close(fd);
    fd = -1;
}

/// Delete the oldest `3daw-*.log` files so at most `max` remain.
fn prune(io: Io, d: []const u8, max: usize) void {
    var dh = Io.Dir.cwd().openDir(io, d, .{ .iterate = true }) catch return;
    defer dh.close(io);
    var names: [512][64]u8 = undefined;
    var lens: [512]usize = undefined;
    var n: usize = 0;
    var it = dh.iterate();
    while (it.next(io) catch null) |e| {
        const name = e.name;
        if (!std.mem.startsWith(u8, name, "3daw-") or !std.mem.endsWith(u8, name, ".log") or name.len > 64) continue;
        if (n == names.len) break;
        @memcpy(names[n][0..name.len], name);
        lens[n] = name.len;
        n += 1;
    }
    if (n <= max) return;
    // names sort by time (3daw-YYYYMMDD-HHMMSS-pid.log): delete the smallest
    var idx: [512]usize = undefined;
    for (0..n) |k| idx[k] = k;
    const Ctx = struct {
        names: *[512][64]u8,
        lens: *[512]usize,
        fn lt(c: @This(), a: usize, b: usize) bool {
            return std.mem.order(u8, c.names[a][0..c.lens[a]], c.names[b][0..c.lens[b]]) == .lt;
        }
    };
    std.mem.sort(usize, idx[0..n], Ctx{ .names = &names, .lens = &lens }, Ctx.lt);
    for (idx[0 .. n - max]) |k| {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const fz = std.fmt.bufPrintZ(&pb, "{s}/{s}", .{ d, names[k][0..lens[k]] }) catch continue;
        _ = std.c.unlink(fz);
    }
}

/// One timestamped line (thread-safe).
pub fn line(comptime level: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (fd < 0) return;
    var buf: [2048]u8 = undefined;
    const tmv = now();
    const head = std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}:{d:0>2} {s} ", .{ @as(u32, @intCast(tmv.hour)), @as(u32, @intCast(tmv.min)), @as(u32, @intCast(tmv.sec)), level }) catch return;
    var used = head.len;
    const body = std.fmt.bufPrint(buf[used..], fmt, args) catch buf[used..][0 .. buf.len - used - 1];
    used += body.len;
    buf[used] = '\n';
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
    defer mutex.unlock();
    writeAll(buf[0 .. used + 1]);
}

/// `std.options.logFn`: stderr as usual, and the log file.
pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    std.log.defaultLog(level, scope, format, args);
    const prefix = comptime if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    line(comptime level.asText(), prefix ++ format, args);
}

/// Record the latest activity for the crash line (cheap; any thread; best effort).
pub fn crumb(comptime fmt: []const u8, args: anytype) void {
    var tmp: [crumb_buf.len]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, fmt, args) catch tmp[0..];
    crumb_len.store(0, .release);
    @memcpy(crumb_buf[0..s.len], s);
    crumb_len.store(s.len, .release);
}

pub fn lastCrumb() []const u8 {
    return crumb_buf[0..crumb_len.load(.acquire)];
}

fn onCrash(sig: std.posix.SIG) callconv(.c) void {
    var b: [400]u8 = undefined;
    const culprit = @import("plugins").lastPluginOnThread();
    const s = std.fmt.bufPrint(&b, "CRASH signal {d}; last activity: {s}; plugin: {s}\n", .{ @intFromEnum(sig), lastCrumb(), if (culprit) |m| m.nameSlice() else "none" }) catch "CRASH\n";
    writeAll(s);
    if (culprit) |m| writeCrashMarker(m.uidSlice());
    const msg = "3DAW crashed; see the log in ~/Library/Logs/3DAW\n";
    _ = std.c.write(2, msg, msg.len);
    // default action → core dump / crash report as usual
    var dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.mem.zeroes(std.posix.sigset_t), .flags = 0 };
    std.posix.sigaction(sig, &dfl, null);
    _ = std.c.raise(sig);
}

/// Install the crash breadcrumb handler for SIGSEGV, SIGBUS, SIGILL and SIGABRT.
pub fn installCrashHandler() void {
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onCrash }, .mask = std.mem.zeroes(std.posix.sigset_t), .flags = std.posix.SA.RESETHAND };
    for ([_]std.posix.SIG{ .SEGV, .BUS, .ILL, .ABRT }) |s| std.posix.sigaction(s, &act, null);
}

var shutdown_started: std.atomic.Value(bool) = .init(false);

/// Marks the start of shutdown and logs it (stderr + log file) with its reason. Returns true only
/// for the first call, so the shutdown path runs, and is logged, exactly once whatever triggers it
/// (window close, Cmd+Q, SIGINT/SIGTERM, a second signal while stopping).
pub fn beginShutdown(reason: []const u8) bool {
    if (shutdown_started.swap(true, .acq_rel)) return false;
    crumb("shutdown ({s})", .{reason});
    note("3DAW: shutting down ({s})", .{reason});
    return true;
}

/// stderr + log file, independent of `std_options.logFn` (so tests see the file line too).
fn note(comptime fmt: []const u8, args: anytype) void {
    if (!@import("builtin").is_test) std.debug.print(fmt ++ "\n", args);
    line("info", fmt, args);
}

pub fn shuttingDown() bool {
    return shutdown_started.load(.acquire);
}

/// Last line of a clean run, right before the log file is closed.
pub fn endShutdown() void {
    note("3DAW: shutdown complete", .{});
}

/// "3daw1.<iroh ticket>.<project key>.<join secret>" → the secret replaced by "<redacted>".
pub fn redactTicket(t: []const u8, buf: []u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, t, '.') orelse return "<ticket>";
    return std.fmt.bufPrint(buf, "{s}.<redacted>", .{t[0..dot]}) catch "<ticket>";
}

/// macOS product version ("15.6.1") via sysctl.
pub fn macosVersion(buf: []u8) []const u8 {
    // ports: the kernel release elsewhere (Linux "6.8.0-…"); "?" on Windows
    if (comptime @import("builtin").os.tag == .linux) {
        var u: std.c.utsname = undefined;
        if (std.c.uname(&u) != 0) return "?";
        const r = std.mem.sliceTo(&u.release, 0);
        const n = @min(r.len, buf.len);
        @memcpy(buf[0..n], r[0..n]);
        return buf[0..n];
    }
    if (comptime @import("builtin").os.tag != .macos) return "?";
    var len: usize = buf.len;
    if (std.c.sysctlbyname("kern.osproductversion", buf.ptr, &len, null, 0) != 0) return "?";
    return std.mem.sliceTo(buf[0..len], 0);
}

const testing = std.testing;

test "log file, rotation, redaction, crumbs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(testing.io, &pb)];
    for (0..25) |k| {
        var nb: [64]u8 = undefined;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&nb, "3daw-2026010{d}-0000{d:0>2}-1.log", .{ k % 9 + 1, k }), .data = "x" });
    }
    try open(testing.io, base);
    defer close();
    line("info", "hello {d}", .{42});
    crumb("doing {s}", .{"tests"});
    try testing.expectEqualStrings("doing tests", lastCrumb());
    var n: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |e| n += @intFromBool(std.mem.endsWith(u8, e.name, ".log"));
    try testing.expectEqual(@as(usize, keep), n); // 19 old + the new one
    const text = try tmp.dir.readFileAlloc(testing.io, std.fs.path.basename(path()), testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "info hello 42") != null);
    var rb: [128]u8 = undefined;
    try testing.expectEqualStrings("3daw1.abc.def.<redacted>", redactTicket("3daw1.abc.def.SECRET", &rb));
    var vb: [32]u8 = undefined;
    try testing.expect(macosVersion(&vb).len > 0);
}

test "shutdown is logged once, to the log file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(testing.io, &pb)];
    try open(testing.io, base);
    defer close();
    shutdown_started.store(false, .release);
    defer shutdown_started.store(false, .release);
    try testing.expect(beginShutdown("signal"));
    try testing.expect(!beginShutdown("window closed"));
    try testing.expect(shuttingDown());
    endShutdown();
    const text = try tmp.dir.readFileAlloc(testing.io, std.fs.path.basename(path()), testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "shutting down"));
    try testing.expect(std.mem.indexOf(u8, text, "shutting down (signal)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "shutdown complete") != null);
}
