//! Shared by plugharvest and plugspec (docs/m3-harvest.md): finding installed plug-ins from
//! metadata, the never-instantiate rules, loading one plug-in per sandboxed child process with a
//! watchdog for windows (licence / activation dialogs), progress with an estimate, and the
//! rule that results never land inside a git checkout.
const std = @import("std");
const Io = std.Io;
const plugins = @import("plugins");
const io_mod = @import("io");
const pc = io_mod.plugcheck;
const T = plugins.types;
const sys = plugins.sys;

pub const sample_rate: f64 = 48000;

/// Progress and status lines (stderr); silent in unit tests.
pub fn say(comptime fmt: []const u8, args: anytype) void {
    if (@import("builtin").is_test) return;
    std.debug.print(fmt, args);
}
pub const block: u32 = 64;

// ---------------------------------------------------------------- never instantiate

pub const Skip = enum {
    none,
    /// Celemony / Melodyne and other ARA plug-ins: never instantiated, whatever the flags.
    ara,
    /// Known to put up a licence prompt when unlicensed (meta.no_instantiate): only with
    /// --allow-licence-prompting (where the plug-in is licensed).
    licence,

    pub fn label(s: Skip) []const u8 {
        return switch (s) {
            .none => "",
            .ara => "skipped: ARA plug-in (Celemony/Melodyne and similar are never instantiated)",
            .licence => "skipped: licence-managed (run with --allow-licence-prompting where it is licensed)",
        };
    }
};

const ara_words = [_][]const u8{ "celemony", "melodyne", "synchro arts", "synchroarts", "revoice", "vocalign", "repitch", "sonic academy", "spectralayers ara" };
const licence_words = [_][]const u8{ "antares", "auto-tune", "autotune" };

/// `text` = name, vendor, bundle path and bundle id joined: any hit decides.
pub fn skipFor(name: []const u8, vendor: []const u8, bundle: []const u8, bundle_id: []const u8, allow_licence: bool) Skip {
    const parts = [_][]const u8{ name, vendor, bundle, bundle_id };
    for (parts) |p| for (ara_words) |w| if (std.ascii.indexOfIgnoreCase(p, w) != null) return .ara;
    // the host's own list (Melodyne, RePitch, Sonic Academy: ARA; Antares: licence prompt)
    if (bundle.len > 0 or bundle_id.len > 0) if (plugins.meta.noInstantiate(bundle_id, bundle)) |r| {
        if (std.mem.indexOf(u8, r.why, "ARA") != null) return .ara;
        if (!allow_licence) return .licence;
    };
    if (!allow_licence) for (parts) |p| for (licence_words) |w| if (std.ascii.indexOfIgnoreCase(p, w) != null) return .licence;
    // AU manufacturer codes of ARA vendors
    if (std.mem.endsWith(u8, bundle, ":Celm") or std.mem.endsWith(u8, bundle, ",Celm")) return .ara;
    return .none;
}

// ---------------------------------------------------------------- installed plug-ins

pub const Installed = struct {
    au: []T.Info,
    vst3: []pc.Installed,

    /// Reads metadata only: the AU registry and VST3 bundles' moduleinfo.json / Info.plist.
    pub fn read(ar: std.mem.Allocator, io: Io, plugin_dirs: []const []const u8) !Installed {
        var au: std.ArrayList(T.Info) = .empty;
        try plugins.meta.listAu(ar, &au);
        var v3: std.ArrayList(pc.Installed) = .empty;
        var skipped: std.ArrayList([]const u8) = .empty;
        var dirs: std.ArrayList([]const u8) = .empty;
        for (plugin_dirs) |d| if (std.ascii.endsWithIgnoreCase(d, "VST3")) try dirs.append(ar, d);
        try io_mod.plugcheck_cli.inventory(ar, io, dirs.items, &v3, &skipped);
        var only: std.ArrayList(pc.Installed) = .empty;
        for (v3.items) |x| if (x.format == .vst3) try only.append(ar, x);
        return .{ .au = au.items, .vst3 = only.items };
    }

    /// Candidates to load for a backup's format + id (text as plugcheck writes it: AU
    /// "aufx:dely:appl", VST3 32 hex digits). VST3 bundles without moduleinfo.json match by
    /// name; the loader then checks the class id itself.
    pub fn candidates(self: Installed, ar: std.mem.Allocator, format: []const u8, id: []const u8, name: []const u8, vendor: []const u8) ![]T.Info {
        var out: std.ArrayList(T.Info) = .empty;
        if (std.mem.eql(u8, format, "AU")) {
            for (self.au) |x| if (std.mem.eql(u8, x.uid, id)) try out.append(ar, x);
        } else if (std.mem.eql(u8, format, "VST3")) {
            var hb: [64]u8 = undefined;
            for (self.vst3) |x| if (x.has_id and std.ascii.eqlIgnoreCase(pc.hex16(&x.vst3, &hb), id)) try out.append(ar, vst3Info(ar, x, id));
            if (out.items.len == 0) {
                const want = try pc.ident(ar, name, vendor);
                for (self.vst3) |x| if (!x.has_id) {
                    const got = try pc.ident(ar, x.name, x.vendor);
                    if (got.same(want)) try out.append(ar, vst3Info(ar, x, id));
                };
            }
        }
        return out.items;
    }
};

fn vst3Info(ar: std.mem.Allocator, x: pc.Installed, uid: []const u8) T.Info {
    return .{ .format = .vst3, .uid = std.ascii.allocUpperString(ar, uid) catch uid, .name = x.name, .vendor = x.vendor, .version = x.version, .path = x.bundle };
}

pub fn vst3InfoOf(ar: std.mem.Allocator, x: pc.Installed) T.Info {
    var hb: [64]u8 = undefined;
    const uid = if (x.has_id) (ar.dupe(u8, pc.hex16(&x.vst3, &hb)) catch "") else std.fmt.allocPrint(ar, "{s}{s}", .{ plugins.meta.bundle_uid_prefix, if (x.bundle_id.len > 0) x.bundle_id else x.bundle }) catch "";
    return .{ .format = .vst3, .uid = uid, .name = x.name, .vendor = x.vendor, .version = x.version, .path = x.bundle };
}

pub fn defaultPluginDirs(ar: std.mem.Allocator, home: []const u8) ![]const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "/", home }) |base| for ([_][]const u8{ "Components", "VST3" }) |f| {
        try l.append(ar, try std.fs.path.join(ar, &.{ base, "Library", "Audio", "Plug-Ins", f }));
    };
    return l.items;
}

// ---------------------------------------------------------------- sandboxed instances

/// Children whose window the watchdog found, and killed: a licence / activation dialog.
var window_kills = std.atomic.Value(u32).init(0);
var watchdog_on = std.atomic.Value(bool).init(false);

extern "c" fn proc_listchildpids(ppid: c_int, buffer: ?*anyopaque, buffersize: c_int) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

fn watchdogMain() void {
    const me = sys.getpid();
    while (watchdog_on.load(.acquire)) {
        var pids: [64]c_int = @splat(0);
        _ = proc_listchildpids(me, &pids, @sizeOf(@TypeOf(pids)));
        for (pids) |p| if (p > 0 and plugins.meta.hasWindow(p)) {
            _ = sys.kill(p, sys.SIGKILL);
            _ = window_kills.fetchAdd(1, .acq_rel);
        };
        _ = sys.usleep(150_000);
    }
}

/// Call once at start: children run background-only (no focus, no editor), and a watchdog puts
/// down any child that shows a window.
pub fn startSandbox() void {
    _ = setenv("TDAW_PLUGHOST_BACKGROUND", "1", 1);
    if (!watchdog_on.swap(true, .acq_rel)) {
        const t = std.Thread.spawn(.{}, watchdogMain, .{}) catch return;
        t.detach();
    }
}

pub fn stopSandbox() void {
    watchdog_on.store(false, .release);
}

pub fn windowKills() u32 {
    return window_kills.load(.acquire);
}

pub const LoadResult = union(enum) {
    ok: struct { inst: *plugins.Instance, info: T.Info },
    /// Status text for the JSON ("needs activation", "load failed: …").
    failed: []const u8,
};

/// Tries each candidate in its own sandboxed child; the first that loads wins.
pub fn loadFirst(gpa: std.mem.Allocator, ar: std.mem.Allocator, cands: []const T.Info) LoadResult {
    var last: []const u8 = "not installed";
    for (cands) |c| {
        const k0 = windowKills();
        const t0 = sys.nowNs();
        const inst = plugins.loadInfo(gpa, c, sample_rate, block, .{ .sandbox = true, .offline = true }) catch |e| {
            if (windowKills() != k0) return .{ .failed = "needs activation (the plug-in opened a window; it was closed unseen)" };
            const secs = @as(f64, @floatFromInt(sys.nowNs() - t0)) / 1e9;
            last = if (e == error.Crashed and secs > 50)
                "needs activation? (no answer within 60 s while loading)"
            else if (e == error.Crashed)
                "crashed while loading"
            else
                std.fmt.allocPrint(ar, "load failed: {s}", .{@errorName(e)}) catch "load failed";
            continue;
        };
        return .{ .ok = .{ .inst = inst, .info = c } };
    }
    return .{ .failed = last };
}

/// Why a sandboxed instance stopped answering (after a failed request).
pub fn deathReason(inst: *plugins.Instance, kills_before: u32) []const u8 {
    if (windowKills() != kills_before) return "needs activation (the plug-in opened a window; it was closed unseen)";
    if (inst.crashed()) {
        const sig = inst.crashSignal();
        return if (sig == 9) "hung (no answer before the timeout; put down)" else "crashed";
    }
    return "";
}

/// One block of silence through the plug-in (VST3 hands parameter changes to its processor
/// only inside process).
pub fn processBlock(inst: *plugins.Instance) void {
    var z: [2][block]f32 = @splat(@splat(0));
    var o: [2][block]f32 = undefined;
    const ins = [_][]const f32{ &z[0], &z[1] };
    const outs = [_][]f32{ &o[0], &o[1] };
    inst.process(&ins, &outs, block);
}

// ---------------------------------------------------------------- output rules

/// Results name songs (harvest) or are unpublished (specs): never inside a git checkout.
pub fn checkOutDir(ar: std.mem.Allocator, io: Io, out: []const u8) !void {
    const abs = if (std.fs.path.isAbsolute(out)) out else return error.OutDirMustBeAbsolute;
    var d: []const u8 = abs;
    while (true) {
        const g = try std.fs.path.join(ar, &.{ d, ".git" });
        if (Io.Dir.cwd().statFile(io, g, .{})) |_| {
            say("refusing to write results inside a git checkout ({s}): use a folder such as ~/Documents/3DAW plugin check\n", .{d});
            return error.OutDirInsideRepository;
        } else |_| {}
        d = std.fs.path.dirname(d) orelse break;
    }
}

pub fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// File-name-safe: letters, digits, '-' and '.'; runs of anything else become one '-'.
pub fn slug(ar: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var dash = false;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '.') {
            try o.append(ar, std.ascii.toLower(c));
            dash = false;
        } else if (!dash and o.items.len > 0) {
            try o.append(ar, '-');
            dash = true;
        }
    }
    while (o.items.len > 0 and o.items[o.items.len - 1] == '-') o.items.len -= 1;
    return if (o.items.len == 0) "unnamed" else o.items;
}

// ---------------------------------------------------------------- progress

pub const Progress = struct {
    total: usize,
    done: usize = 0,
    /// Items that did real work (an estimate from skipped ones would be too optimistic).
    worked: usize = 0,
    work_ns: u64 = 0,
    t0: u64 = 0,
    item_t0: u64 = 0,

    pub fn begin(p: *Progress, what: []const u8) void {
        p.item_t0 = sys.nowNs();
        if (p.t0 == 0) p.t0 = p.item_t0;
        var eb: [32]u8 = undefined;
        say("[{d}/{d}] {s}  (left: {s})\n", .{ p.done + 1, p.total, what, p.eta(&eb) });
    }

    pub fn end(p: *Progress, worked: bool) void {
        p.done += 1;
        if (worked) {
            p.worked += 1;
            p.work_ns += sys.nowNs() - p.item_t0;
        }
    }

    pub fn eta(p: *const Progress, buf: []u8) []const u8 {
        if (p.worked == 0) return "estimating…";
        const per = p.work_ns / p.worked;
        const secs = per * (p.total - p.done) / std.time.ns_per_s;
        if (secs >= 3600) return std.fmt.bufPrint(buf, "~{d} h {d:0>2} min", .{ secs / 3600, (secs % 3600) / 60 }) catch "";
        return std.fmt.bufPrint(buf, "~{d} min {d:0>2} s", .{ secs / 60, secs % 60 }) catch "";
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "never instantiate: ARA always, licence-managed unless allowed" {
    try testing.expectEqual(Skip.ara, skipFor("Melodyne", "Celemony", "", "", true));
    try testing.expectEqual(Skip.ara, skipFor("x", "", "/Library/Audio/Plug-Ins/VST3/Melodyne.vst3", "com.celemony.melodyne", true));
    try testing.expectEqual(Skip.licence, skipFor("Auto-Tune Artist", "Antares", "", "", false));
    try testing.expectEqual(Skip.none, skipFor("Auto-Tune Artist", "Antares", "", "", true));
    try testing.expectEqual(Skip.none, skipFor("AUDelay", "Apple", "AudioUnit:Effects/aufx,dely,appl", "", false));
}

test "slug" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    try testing.expectEqualStrings("fabfilter-pro-q-3-vst3", try slug(a.allocator(), "FabFilter Pro-Q 3 (VST3)"));
}
