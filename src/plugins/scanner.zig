//! Plugin scanner (R5 §2.5, SPEC §8). Quiet by design (2026-12-08, after Melodyne popped a modal
//! dialog per scan child):
//!   1. Metadata first, nothing instantiated: VST3 `moduleinfo.json`; AU from the system registry
//!      (AudioComponentFindNext, in the helper child); CLAP descriptors (entry point only).
//!      Only a VST3 without moduleinfo.json is probed by instantiating it, in a
//!      `3daw-plughost --scan` child, never in the app; plugins on `meta.no_instantiate`
//!      (Melodyne & co.) are never probed: they are listed from Info.plist and instantiated
//!      when the user adds them.
//!   2. The cache + blocklist is machine-wide (`paths.defaultCachePath`:
//!      <real home>/Library/Caches/3DAW/plugins/catalog.json, or TDAW_PLUGIN_CACHE), keyed by
//!      bundle path + mtime + size (`meta.bundleKey`), so fresh prefs / HOME overrides reuse it.
//!   3. A child that opens a window (a dialog; polled every 250 ms) or hangs until the timeout is
//!      killed, and that bundle is blocklisted permanently until it changes. A crash blocklists
//!      too (retried with `retry_blocked`).
//!
//! Child protocol (fd 3, one line each): `B\t<i>` begin item i · `I\t<json Info>` one plugin ·
//! `E\t<i>\t<msg>` item failed cleanly · `A\t<au identifier>` (--list-au). Items arrive on stdin
//! as `<format>\t<path>` lines. Plugins print to stdout, so it goes to /dev/null.
const std = @import("std");
const T = @import("types.zig");
const sys = @import("sys.zig");
const paths = @import("paths.zig");
const meta = @import("meta.zig");

pub const Blocked = struct {
    format: T.Format,
    path: []const u8,
    reason: []const u8,
    mtime: i64 = 0,
    size: u64 = 0,
    /// Showed a dialog or hung: never reopened (not even with `retry_blocked`) until the bundle
    /// changes (path + mtime + size).
    permanent: bool = false,
};

const CacheFile = struct {
    version: u32 = 2,
    plugins: []const T.Info = &.{},
    blocked: []const Blocked = &.{},
};

pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    plugins: std.ArrayList(T.Info) = .empty,
    blocked: std.ArrayList(Blocked) = .empty,

    pub fn init(gpa: std.mem.Allocator) Catalog {
        return .{ .arena = .init(gpa) };
    }

    /// Reads a cache file; a missing or unreadable file gives an empty catalog.
    pub fn load(gpa: std.mem.Allocator, path: []const u8) Catalog {
        var c = Catalog.init(gpa);
        const a = c.arena.allocator();
        const bytes = sys.readFile(a, path) orelse return c;
        const parsed = std.json.parseFromSliceLeaky(CacheFile, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return c;
        if (parsed.version < 2) return c; // v1 had no size key: rescan
        c.plugins.appendSlice(a, parsed.plugins) catch {};
        c.blocked.appendSlice(a, parsed.blocked) catch {};
        enrich(&c);
        return c;
    }

    /// D156: entries cached before `category` existed get it from metadata alone (nothing is
    /// scanned or loaded): an AU's type from its uid, a VST3's sub-categories from the bundle's
    /// moduleinfo.json when it has one. CLAP features need the binary: they come with the next
    /// scan of a changed bundle.
    fn enrich(c: *Catalog) void {
        const a = c.arena.allocator();
        for (c.plugins.items) |*p| {
            if (p.category.len > 0) continue;
            switch (p.format) {
                .au => if (p.uid.len >= 4) {
                    p.category = p.uid[0..4];
                },
                .vst3 => if (meta.vst3ModuleInfo(a, p.path, .{})) |infos| for (infos) |mi| {
                    if (std.ascii.eqlIgnoreCase(mi.uid, p.uid)) p.category = mi.category;
                },
                else => {},
            }
        }
    }

    pub fn save(c: *const Catalog, path: []const u8) !void {
        const gpa = c.arena.child_allocator;
        const js = try std.json.Stringify.valueAlloc(gpa, CacheFile{ .plugins = c.plugins.items, .blocked = c.blocked.items }, .{ .whitespace = .indent_1 });
        defer gpa.free(js);
        try sys.writeFileAtomic(path, js);
    }

    pub fn deinit(c: *Catalog) void {
        c.arena.deinit();
    }

    pub fn find(c: *const Catalog, format: T.Format, uid: []const u8) ?T.Info {
        for (c.plugins.items) |p| if (p.format == format and std.mem.eql(u8, p.uid, uid)) return p;
        return null;
    }

    fn hasPath(c: *const Catalog, format: T.Format, path: []const u8, key: meta.Key) bool {
        for (c.plugins.items) |p| if (p.format == format and p.mtime == key.mtime and p.size == key.size and std.mem.eql(u8, p.path, path)) return true;
        return false;
    }
    pub fn blockedAt(c: *const Catalog, format: T.Format, path: []const u8, key: meta.Key) ?Blocked {
        for (c.blocked.items) |b| if (b.format == format and b.mtime == key.mtime and b.size == key.size and std.mem.eql(u8, b.path, path)) return b;
        return null;
    }
};

pub const Extra = struct { format: T.Format, path: []const u8 };

pub const Options = struct {
    /// Cache file; null = paths.defaultCachePath (machine-wide). "" = don't persist.
    cache_path: ?[]const u8 = null,
    /// Folders to search per format (null = the standard macOS locations).
    vst3_dirs: ?[]const []const u8 = null,
    clap_dirs: ?[]const []const u8 = null,
    /// AU: every registered component (system-wide, via AudioComponent). Off = skip AUs.
    au: bool = true,
    /// Only these AU identifiers ("aufx:dely:appl" or JUCE "AudioUnit:…/aufx,dely,appl"); null = all.
    au_filter: ?[]const []const u8 = null,
    /// Extra items to scan as is (tests; e.g. a dylib that is a CLAP plugin).
    extra: []const Extra = &.{},
    /// Per-item timeout; a hung plugin is killed and blocklisted.
    timeout_ms: u32 = 30_000,
    /// Re-open blocklisted items whose bundle did not change (not the permanent ones: dialogs, hangs).
    retry_blocked: bool = false,
    /// Kill a scan child as soon as it shows a window (a plugin dialog) instead of waiting for the
    /// timeout.
    dialog_check: bool = true,
    /// Re-open everything, ignoring the cache.
    full: bool = false,
};

/// Standard locations per OS (VST3 SDK "Plug-in Locations"; CLAP's entry.h search paths).
/// CLAP_PATH (':'-separated) is honoured too on Linux, see `clapEnvDirs`.
pub const standard_vst3 = switch (@import("builtin").os.tag) {
    .linux => [_][]const u8{ "/usr/lib/vst3", "/usr/local/lib/vst3", "~/.vst3" },
    else => [_][]const u8{ "/Library/Audio/Plug-Ins/VST3", "~/Library/Audio/Plug-Ins/VST3" },
};
pub const standard_clap = switch (@import("builtin").os.tag) {
    .linux => [_][]const u8{ "/usr/lib/clap", "/usr/local/lib/clap", "~/.clap" },
    else => [_][]const u8{ "/Library/Audio/Plug-Ins/CLAP", "~/Library/Audio/Plug-Ins/CLAP" },
};

const Item = struct { format: T.Format, path: []const u8, key: meta.Key };

pub const Scanner = struct {
    /// Scans (crash-safe, in child processes) and returns the updated catalog, also written to
    /// the cache. `catalog.plugins.items` is the `[]Info` list. Main thread or any thread.
    pub fn scan(gpa: std.mem.Allocator, o: Options) !Catalog {
        var cb: [2048]u8 = undefined;
        const cache_path = o.cache_path orelse paths.defaultCachePath(&cb) orelse "";
        var old = if (cache_path.len > 0 and !o.full) Catalog.load(gpa, cache_path) else Catalog.init(gpa);
        defer old.deinit();
        var cat = Catalog.init(gpa);
        errdefer cat.deinit();
        const a = cat.arena.allocator();

        var hb: [2048]u8 = undefined;
        const helper = paths.helperExe(&hb) orelse return error.HelperMissing;

        // 1. collect items (bundles + extras); AUs come from the registry, nothing to probe
        var items: std.ArrayList(Item) = .empty;
        for (o.vst3_dirs orelse &standard_vst3) |d| try walk(a, d, ".vst3", .vst3, &items);
        for (o.clap_dirs orelse &standard_clap) |d| try walk(a, d, ".clap", .clap, &items);
        if (o.clap_dirs == null and @import("builtin").os.tag == .linux) if (sys.getenv("CLAP_PATH")) |cp| {
            var it = std.mem.tokenizeScalar(u8, std.mem.span(cp), ':');
            while (it.next()) |d| try walk(a, d, ".clap", .clap, &items);
        };
        for (o.extra) |x| try items.append(a, .{ .format = x.format, .path = try a.dupe(u8, x.path), .key = meta.bundleKey(x.path) });
        if (o.au) {
            var aus: std.ArrayList(T.Info) = .empty;
            listAu(a, helper, o.timeout_ms, &aus) catch |e| std.log.scoped(.plugins).warn("AU listing failed: {s}", .{@errorName(e)});
            for (aus.items) |info| {
                if (o.au_filter) |f| {
                    const keep = for (f) |x| {
                        if (std.mem.eql(u8, x, info.uid) or std.mem.eql(u8, x, info.path)) break true;
                    } else false;
                    if (!keep) continue;
                }
                try cat.plugins.append(a, info);
            }
        }

        // 2. cache hits, blocklist, then metadata; only what is left gets probed
        var todo: std.ArrayList(Item) = .empty;
        for (items.items) |it| {
            if (old.hasPath(it.format, it.path, it.key)) {
                for (old.plugins.items) |p| if (p.format == it.format and std.mem.eql(u8, p.path, it.path))
                    try cat.plugins.append(a, try dupeInfo(a, p));
                continue;
            }
            if (old.blockedAt(it.format, it.path, it.key)) |b| if (b.permanent or !o.retry_blocked) {
                try cat.blocked.append(a, .{ .format = b.format, .path = try a.dupe(u8, b.path), .reason = try a.dupe(u8, b.reason), .mtime = b.mtime, .size = b.size, .permanent = b.permanent });
                continue;
            };
            if (it.format == .vst3) {
                if (meta.vst3ModuleInfo(a, it.path, it.key)) |infos| {
                    try cat.plugins.appendSlice(a, infos);
                    continue;
                }
                const pl = meta.plist(a, it.path);
                if (meta.noInstantiate(if (pl) |x| x.id else "", it.path)) |rule| {
                    try cat.plugins.append(a, meta.plistInfo(a, .vst3, it.path, it.key, rule.vendor));
                    continue;
                }
            }
            try todo.append(a, it);
        }

        // 3. scan in children; restart after each crash
        var next: usize = 0;
        while (next < todo.items.len) next = try runChild(&cat, helper, todo.items, next, o.timeout_ms, o.dialog_check);

        if (cache_path.len > 0) cat.save(cache_path) catch |e| std.log.scoped(.plugins).warn("plugin cache not saved: {s}", .{@errorName(e)});
        return cat;
    }
};

fn dupeInfo(a: std.mem.Allocator, p: T.Info) !T.Info {
    var r = p;
    r.uid = try a.dupe(u8, p.uid);
    r.name = try a.dupe(u8, p.name);
    r.vendor = try a.dupe(u8, p.vendor);
    r.version = try a.dupe(u8, p.version);
    r.path = try a.dupe(u8, p.path);
    return r;
}

/// "AudioUnit:Effects/aufx,dely,appl" → "aufx:dely:appl"
pub fn auUid(identifier: []const u8, out: []u8) []const u8 {
    const tail = if (std.mem.lastIndexOfScalar(u8, identifier, '/')) |i| identifier[i + 1 ..] else identifier;
    const n = @min(out.len, tail.len);
    for (tail[0..n], 0..) |ch, i| out[i] = if (ch == ',') ':' else ch;
    return out[0..n];
}

fn expandHome(a: std.mem.Allocator, d: []const u8) ![]const u8 {
    if (d.len > 0 and d[0] == '~') {
        const home = sys.getenv("HOME") orelse return d;
        return std.fmt.allocPrint(a, "{s}{s}", .{ std.mem.span(home), d[1..] });
    }
    return d;
}

/// Bundles with `ext` under `dir` (descends into plain sub-folders, as VST3 allows).
fn walk(a: std.mem.Allocator, dir_in: []const u8, ext: []const u8, format: T.Format, out: *std.ArrayList(Item)) !void {
    const dir = try expandHome(a, dir_in);
    var zb: [2048]u8 = undefined;
    const z = std.fmt.bufPrintZ(&zb, "{s}", .{dir}) catch return;
    const d = sys.opendir(z.ptr) orelse return;
    defer _ = sys.closedir(d);
    while (sys.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.d_name, 0);
        if (name.len == 0 or name[0] == '.') continue;
        const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
        if (std.mem.endsWith(u8, name, ext)) {
            try out.append(a, .{ .format = format, .path = full, .key = meta.bundleKey(full) });
        } else if (ent.d_type == sys.DT_DIR) {
            try walk(a, full, ext, format, out);
        }
    }
}

const Child = struct {
    pid: sys.pid_t,
    out_fd: c_int,

    fn spawn(helper: [:0]const u8, mode: [*:0]const u8, stdin_data: []const u8) !Child {
        var in_p: [2]c_int = undefined;
        var out_p: [2]c_int = undefined;
        if (sys.pipe(&in_p) != 0) return error.SpawnFailed;
        if (sys.pipe(&out_p) != 0) return error.SpawnFailed;
        var fa: sys.posix_spawn_file_actions_t = undefined;
        _ = sys.posix_spawn_file_actions_init(&fa);
        defer _ = sys.posix_spawn_file_actions_destroy(&fa);
        _ = sys.posix_spawn_file_actions_adddup2(&fa, in_p[0], 0);
        _ = sys.posix_spawn_file_actions_adddup2(&fa, out_p[1], 3);
        _ = sys.posix_spawn_file_actions_addclose(&fa, in_p[1]);
        _ = sys.posix_spawn_file_actions_addclose(&fa, out_p[0]);
        const verbose = sys.getenv("TDAW_SCAN_VERBOSE") != null;
        if (!verbose) {
            _ = posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", 1, 0);
            _ = posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", 1, 0);
        }
        const argv = [_:null]?[*:0]const u8{ helper.ptr, mode };
        var pid: sys.pid_t = 0;
        const rc = sys.posix_spawn(&pid, helper.ptr, &fa, null, &argv, @ptrCast(sys.environ));
        _ = sys.close(in_p[0]);
        _ = sys.close(out_p[1]);
        if (rc != 0) {
            _ = sys.close(in_p[1]);
            _ = sys.close(out_p[0]);
            return error.SpawnFailed;
        }
        // items are small (paths); the pipe buffer (64 KB) is enough for hundreds, so a plain
        // write before reading is fine; larger lists would block until the child reads.
        sys.writeAll(in_p[1], stdin_data) catch {};
        _ = sys.close(in_p[1]);
        return .{ .pid = pid, .out_fd = out_p[0] };
    }

    /// Next line (without '\n'), null at EOF, error.Timeout after `ms` of silence, error.Dialog
    /// as soon as the child shows a window (`dialog_check`).
    fn line(c: *Child, buf: *std.ArrayList(u8), a: std.mem.Allocator, pending: *std.ArrayList(u8), ms: u32, dialog_check: bool) !?[]const u8 {
        var waited: u32 = 0;
        while (true) {
            if (std.mem.indexOfScalar(u8, pending.items, '\n')) |i| {
                buf.clearRetainingCapacity();
                try buf.appendSlice(a, pending.items[0..i]);
                try pending.replaceRange(a, 0, i + 1, &.{});
                return buf.items;
            }
            var pfd = [1]sys.pollfd{.{ .fd = c.out_fd, .events = sys.POLLIN, .revents = 0 }};
            const slice: u32 = @min(250, ms -| waited);
            if (sys.poll(&pfd, 1, @intCast(slice)) <= 0) {
                waited += slice;
                if (dialog_check and meta.hasWindow(c.pid)) return error.Dialog;
                if (waited >= ms) return error.Timeout;
                continue;
            }
            waited = 0;
            var chunk: [8192]u8 = undefined;
            const n = sys.read(c.out_fd, &chunk, chunk.len);
            if (n <= 0) return null;
            try pending.appendSlice(a, chunk[0..@intCast(n)]);
        }
    }

    /// Reaps the child; returns the signal that killed it (0 = exited normally).
    fn finish(c: *Child, kill_it: bool) u32 {
        if (kill_it) _ = sys.kill(c.pid, sys.SIGKILL);
        _ = sys.close(c.out_fd);
        var status: c_int = 0;
        _ = sys.waitpid(c.pid, &status, 0);
        return @as(u32, @bitCast(status)) & 0x7f;
    }
};
extern "c" fn posix_spawn_file_actions_addopen(fa: *sys.posix_spawn_file_actions_t, fd: c_int, path: [*:0]const u8, oflag: c_int, mode: c_uint) c_int;

fn listAu(a: std.mem.Allocator, helper: [:0]const u8, timeout_ms: u32, out: *std.ArrayList(T.Info)) !void {
    var c = try Child.spawn(helper, "--list-au", "");
    var buf: std.ArrayList(u8) = .empty;
    var pending: std.ArrayList(u8) = .empty;
    var timed_out = false;
    while (true) {
        const l = c.line(&buf, a, &pending, timeout_ms, false) catch {
            timed_out = true;
            break;
        } orelse break;
        if (l.len > 2 and l[0] == 'I') {
            const info = std.json.parseFromSliceLeaky(T.Info, a, l[2..], .{ .allocate = .alloc_always }) catch continue;
            try out.append(a, info);
        }
    }
    const sig = c.finish(timed_out);
    if (timed_out) return error.Timeout;
    if (sig != 0) return error.Crashed;
}

/// Scans items[start..] in one child. Returns the index to continue from.
fn runChild(cat: *Catalog, helper: [:0]const u8, items: []const Item, start: usize, timeout_ms: u32, dialog_check: bool) !usize {
    const a = cat.arena.allocator();
    var stdin_data: std.ArrayList(u8) = .empty;
    for (items[start..]) |it| try stdin_data.print(a, "{s}\t{s}\n", .{ @tagName(it.format), it.path });
    var c = Child.spawn(helper, "--scan", stdin_data.items) catch {
        for (items[start..]) |it| try cat.blocked.append(a, .{ .format = it.format, .path = it.path, .reason = "scanner failed to start", .mtime = it.key.mtime, .size = it.key.size });
        return items.len;
    };
    var buf: std.ArrayList(u8) = .empty;
    var pending: std.ArrayList(u8) = .empty;
    var current: ?usize = null; // absolute index of the item being scanned
    var timed_out = false;
    var dialog = false;
    while (true) {
        const l = c.line(&buf, a, &pending, timeout_ms, dialog_check) catch |e| {
            timed_out = true;
            dialog = e == error.Dialog;
            break;
        } orelse break;
        if (l.len < 2) continue;
        switch (l[0]) {
            'B' => {
                const i = start + (std.fmt.parseInt(usize, l[2..], 10) catch continue);
                current = i;
            },
            'I' => {
                var info = std.json.parseFromSliceLeaky(T.Info, a, l[2..], .{ .allocate = .alloc_always }) catch continue;
                if (current) |i| {
                    info.mtime = items[i].key.mtime;
                    info.size = items[i].key.size;
                }
                try cat.plugins.append(a, info);
            },
            'E' => {
                const rest = l[2..];
                const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse rest.len;
                const i = start + (std.fmt.parseInt(usize, rest[0..tab], 10) catch continue);
                const msg = if (tab < rest.len) rest[tab + 1 ..] else "error";
                try cat.blocked.append(a, .{ .format = items[i].format, .path = items[i].path, .reason = try a.dupe(u8, msg), .mtime = items[i].key.mtime, .size = items[i].key.size });
            },
            else => {},
        }
    }
    const sig = c.finish(timed_out);
    if (current) |i| {
        if (timed_out or sig != 0) {
            const reason = if (dialog)
                "showed a dialog while being scanned (killed); not reopened until the bundle changes"
            else if (timed_out)
                try std.fmt.allocPrint(a, "hung for {d} ms (likely a modal dialog); not reopened until the bundle changes", .{timeout_ms})
            else
                try std.fmt.allocPrint(a, "crashed the scanner (signal {d})", .{sig});
            std.log.scoped(.plugins).warn("scan: {s}: {s}", .{ items[i].path, reason });
            try cat.blocked.append(a, .{ .format = items[i].format, .path = items[i].path, .reason = reason, .mtime = items[i].key.mtime, .size = items[i].key.size, .permanent = timed_out });
            return i + 1;
        }
    } else if (timed_out or sig != 0) {
        // died before its first item (helper broken): don't loop forever
        try cat.blocked.append(a, .{ .format = items[start].format, .path = items[start].path, .reason = "scanner died before scanning", .mtime = items[start].key.mtime, .size = items[start].key.size });
        return start + 1;
    }
    return items.len;
}

// ------------------------------------------------------------------ child side
const clap = @import("clap.zig");
const juce = @import("juce.zig");

fn emit(fd: c_int, comptime fmt: []const u8, args: anytype) void {
    var b: [8192]u8 = undefined;
    const s = std.fmt.bufPrint(&b, fmt, args) catch return;
    sys.writeAll(fd, s) catch {};
}

fn emitInfo(gpa: std.mem.Allocator, fd: c_int, info: T.Info) void {
    const js = std.json.Stringify.valueAlloc(gpa, info, .{}) catch return;
    defer gpa.free(js);
    emit(fd, "I\t{s}\n", .{js});
}

/// `3daw-plughost --list-au`: every registered AU from the registry, as `I\t<json Info>` lines.
/// Nothing is instantiated (meta.listAu); it runs in the child anyway so that a broken AU
/// registration can never take the app down.
pub fn childListAu(fd: c_int) void {
    const gpa = std.heap.c_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var l: std.ArrayList(T.Info) = .empty;
    meta.listAu(arena.allocator(), &l) catch return;
    for (l.items) |info| emitInfo(gpa, fd, info);
}

/// `3daw-plughost --scan`: items on stdin, results on fd 3.
pub fn childScan(fd: c_int) void {
    const gpa = std.heap.c_allocator;
    var input: std.ArrayList(u8) = .empty;
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = sys.read(0, &chunk, chunk.len);
        if (n <= 0) break;
        input.appendSlice(gpa, chunk[0..@intCast(n)]) catch return;
    }
    var lines = std.mem.splitScalar(u8, input.items, '\n');
    var i: usize = 0;
    while (lines.next()) |l| : (i += 1) {
        if (l.len == 0) break;
        const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
        const format = std.meta.stringToEnum(T.Format, l[0..tab]) orelse continue;
        const path = l[tab + 1 ..];
        emit(fd, "B\t{d}\n", .{i});
        if (sys.getenv("TDAW_TEST_SCAN_CRASH")) |needle| if (std.mem.indexOf(u8, path, std.mem.span(needle)) != null) {
            const bad: *allowzero volatile u8 = @ptrFromInt(0);
            bad.* = 1; // test hook: simulate a plugin that segfaults while being scanned
        };
        if (sys.getenv("TDAW_TEST_SCAN_HANG")) |needle| if (std.mem.indexOf(u8, path, std.mem.span(needle)) != null) {
            while (true) _ = sys.poll(@constCast(&[_]sys.pollfd{}), 0, 1000); // test hook: a modal dialog never returns
        };
        scanOne(gpa, fd, i, format, path);
    }
}

fn scanOne(gpa: std.mem.Allocator, fd: c_int, i: usize, format: T.Format, path: []const u8) void {
    var arena_s = std.heap.ArenaAllocator.init(gpa);
    defer arena_s.deinit();
    const arena = arena_s.allocator();
    switch (format) {
        .live => return emit(fd, "E\t{d}\tLive devices are not scanned\n", .{i}),
        .clap => {
            var list: std.ArrayList(T.Info) = .empty;
            clap.list(arena, path, &list, false) catch |e| return emit(fd, "E\t{d}\t{s}\n", .{ i, @errorName(e) });
            if (list.items.len == 0) return emit(fd, "E\t{d}\tno plugins in bundle\n", .{i});
            for (list.items) |info| emitInfo(gpa, fd, info);
        },
        .vst3, .au => {
            // belt and braces: the parent never sends these, but a hand-made item list might
            if (format == .vst3) if (meta.noInstantiate(if (meta.plist(arena, path)) |p| p.id else "", path)) |rule| {
                return emitInfo(gpa, fd, meta.plistInfo(arena, .vst3, path, meta.bundleKey(path), rule.vendor));
            };
            const a = juce.api() orelse return emit(fd, "E\t{d}\tVST3/AU shim missing\n", .{i});
            const h = juce.host() orelse return emit(fd, "E\t{d}\tVST3/AU shim failed\n", .{i});
            var descs: [32]juce.Desc = undefined;
            var pz: [1024]u8 = undefined;
            sys.copyZ(&pz, path);
            const n = a.tdaw_scan(h, if (format == .vst3) juce.FORMAT_VST3 else juce.FORMAT_AU, @ptrCast(&pz), &descs, descs.len);
            if (n <= 0) return emit(fd, "E\t{d}\tnot loadable ({d})\n", .{ i, n });
            for (descs[0..@intCast(n)]) |*d| {
                var ub: [64]u8 = undefined;
                const uid = if (format == .au)
                    auUid(juce.zstr(&d.file_or_id), &ub)
                else if (juce.zstr(&d.format_uid).len > 0)
                    juce.zstr(&d.format_uid)
                else
                    std.fmt.bufPrint(&ub, "J{X:0>8}", .{@as(u32, @bitCast(d.uid))}) catch "";
                emitInfo(gpa, fd, .{
                    .format = format,
                    .uid = uid,
                    .name = juce.zstr(&d.name),
                    .vendor = juce.zstr(&d.vendor),
                    .version = juce.zstr(&d.version),
                    .is_instrument = d.is_instrument != 0,
                    .category = juce.zstr(&d.category), // D156: VST3 "Fx|EQ", AU JUCE category
                    .n_in = @intCast(@max(0, d.num_inputs)),
                    .n_out = @intCast(@max(0, d.num_outputs)),
                    .path = juce.zstr(&d.file_or_id),
                });
            }
        },
    }
}
