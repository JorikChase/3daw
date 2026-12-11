//! Plugins in the app (WS-P → engine): catalog + background scan, the engine's instance loader
//! (state restore, D46 crash markers → sandbox), per-frame `idle`, generic parameters for the
//! device panel, plugin state files on save.
//!
//! D46 crash markers: the crash signal handler (log.zig) asks WS-P's per-thread marker
//! (`plugins.lastPluginOnThread()`) which plugin's code was running and writes only that uid to
//! `crashed-plugins.json`. The next launch loads that plugin sandboxed and records
//! `sandbox = true` in the project (a `set_plugin_sandbox` command); a clean exit deletes the file.
const std = @import("std");
const core = @import("core");
const plugins = @import("plugins");
const engine = @import("engine");
const ui = @import("ui");

const Io = std.Io;

pub const Options = struct {
    /// Scan in the background at startup (`Scanner.scan`: metadata first, child processes for
    /// probes, machine-wide cache). `3daw --no-plugin-scan` and test runs turn it off.
    scan: bool = true,
    /// Catalog cache; null = machine-wide (plugins.paths.defaultCachePath).
    cache_path: ?[]const u8 = null,
    /// Crash-marker file; null = ~/Library/Application Support/3DAW/crashed-plugins.json.
    marker_path: ?[]const u8 = null,
    /// Extra catalog entries (tests: WS-P's CLAP test plugin).
    extra: []const plugins.Info = &.{},
};

pub const PluginCtl = struct {
    gpa: std.mem.Allocator,
    io: Io,
    host: plugins.Host,
    extra: []const plugins.Info,
    cache_path: ?[]const u8,
    marker_path: []u8,
    /// uids found in the marker file at startup (loaded in-process when the app last died).
    suspects: std.ArrayList([]u8) = .empty,
    /// uids loaded in process this run (written to the marker file).
    loaded: std.ArrayList([]u8) = .empty,
    /// (device) commands the App applies next frame: sandbox after a crash marker.
    pending_sandbox: std.ArrayList(core.Id) = .empty,
    /// Project folder for state files (set by the App).
    folder: []const u8 = "",
    // background scan
    scan_thread: ?std.Thread = null,
    scan_done: std.atomic.Value(bool) = .init(false),
    scan_result: ?plugins.Catalog = null,
    scan_err: ?anyerror = null,
    // params cache (per UI frame)
    params_arena: std.heap.ArenaAllocator,
    params_dev: core.Id = 0,
    params: []plugins.Param = &.{},
    crash_reported: std.ArrayList(core.Id) = .empty,
    /// D130: devices whose plug-in refused its saved state (kept as placeholders, warned once).
    rejected: std.ArrayList(core.Id) = .empty,
    /// The newest such plug-in's name, until `frame` reports it.
    reject_name: ?core.Name = null,
    engine: ?*engine.Engine = null,

    pub fn init(gpa: std.mem.Allocator, io: Io, o: Options) !PluginCtl {
        var mb: [2048]u8 = undefined;
        const mp = if (o.marker_path) |m| try gpa.dupe(u8, m) else blk: {
            const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "/tmp";
            break :blk try gpa.dupe(u8, try std.fmt.bufPrint(&mb, "{s}/Library/Application Support/3DAW/crashed-plugins.json", .{home}));
        };
        var c: PluginCtl = .{ .gpa = gpa, .io = io, .host = plugins.Host.init(gpa, o.cache_path), .extra = o.extra, .cache_path = o.cache_path, .marker_path = mp, .params_arena = .init(gpa) };
        c.readMarkers();
        @import("log.zig").setCrashMarkerPath(mp);
        return c;
    }

    /// Background scan (call once the struct is at its final address).
    pub fn startScan(c: *PluginCtl) void {
        if (c.scan_thread != null) return;
        c.scan_done.store(false, .release);
        c.scan_thread = std.Thread.spawn(.{}, scanMain, .{c}) catch null;
    }

    fn scanMain(c: *PluginCtl) void {
        c.scan_result = plugins.Scanner.scan(c.gpa, .{ .cache_path = c.cache_path }) catch |e| blk: {
            c.scan_err = e;
            break :blk null;
        };
        c.scan_done.store(true, .release);
    }

    /// Clean exit: instances must be gone (engine destroyed) first. Deletes the marker file.
    pub fn deinit(c: *PluginCtl) void {
        if (c.scan_thread) |t| t.join();
        if (c.scan_result) |*r| r.deinit();
        c.host.deinit();
        Io.Dir.cwd().deleteFile(c.io, c.marker_path) catch {};
        for (c.suspects.items) |s| c.gpa.free(s);
        c.suspects.deinit(c.gpa);
        for (c.loaded.items) |s| c.gpa.free(s);
        c.loaded.deinit(c.gpa);
        c.pending_sandbox.deinit(c.gpa);
        c.crash_reported.deinit(c.gpa);
        c.rejected.deinit(c.gpa);
        c.params_arena.deinit();
        c.gpa.free(c.marker_path);
    }

    fn readMarkers(c: *PluginCtl) void {
        const text = Io.Dir.cwd().readFileAlloc(c.io, c.marker_path, c.gpa, .limited(1 << 20)) catch return;
        defer c.gpa.free(text);
        const v = std.json.parseFromSlice([]const []const u8, c.gpa, text, .{}) catch return;
        defer v.deinit();
        for (v.value) |u| c.suspects.append(c.gpa, c.gpa.dupe(u8, u) catch continue) catch {};
        if (c.suspects.items.len > 0) std.log.warn("{d} plugin(s) were loaded when 3DAW last quit unexpectedly: they load sandboxed now", .{c.suspects.items.len});
    }

    fn writeMarkers(c: *PluginCtl) void {
        const text = std.json.Stringify.valueAlloc(c.gpa, c.loaded.items, .{}) catch return;
        defer c.gpa.free(text);
        if (std.fs.path.dirname(c.marker_path)) |d| Io.Dir.cwd().createDirPath(c.io, d) catch {};
        Io.Dir.cwd().writeFile(c.io, .{ .sub_path = c.marker_path, .data = text }) catch {};
    }

    pub fn isSuspect(c: *const PluginCtl, uid: []const u8) bool {
        for (c.suspects.items) |s| if (std.mem.eql(u8, s, uid)) return true;
        return false;
    }

    pub fn find(c: *const PluginCtl, format: core.project.PluginFormat, uid: []const u8) ?plugins.Info {
        for (c.extra) |i| if (i.format == format and std.mem.eql(u8, i.uid, uid)) return i;
        return c.host.find(format, uid);
    }

    /// Every known plugin (extra first, then the catalog).
    pub fn catalog(c: *const PluginCtl, out: *std.ArrayList(plugins.Info), a: std.mem.Allocator) !void {
        try out.appendSlice(a, c.extra);
        try out.appendSlice(a, c.host.catalog.plugins.items);
    }

    pub const Loader = struct {
        ctl: *PluginCtl,
        offline: bool,

        pub fn loader(lc: *Loader) engine.PluginLoader {
            return .{ .ctx = lc, .load = loadFn };
        }
    };

    fn loadFn(ctx: ?*anyopaque, device: core.Id, ref: *const core.project.PluginRef, sr: f64, max_block: u32) ?*plugins.Instance {
        const lc: *Loader = @ptrCast(@alignCast(ctx.?));
        return lc.ctl.load(device, ref, sr, max_block, lc.offline) catch |e| {
            std.log.warn("plugin {s} ({s}) not loaded: {t}", .{ ref.name.slice(), ref.uid.slice(), e });
            if (e == error.StateRejected) lc.ctl.noteRejected(device, ref);
            return null;
        };
    }

    fn load(c: *PluginCtl, device: core.Id, ref: *const core.project.PluginRef, sr: f64, max_block: u32, offline: bool) !*plugins.Instance {
        const uid = ref.uid.slice();
        var sandbox = ref.sandbox;
        if (!sandbox and c.isSuspect(uid)) {
            sandbox = true;
            if (!offline) try c.pending_sandbox.append(c.gpa, device);
        }
        const info: plugins.Info = c.find(ref.format, uid) orelse blk: {
            if (ref.format != .au) return error.NotInCatalog;
            break :blk .{ .format = .au, .uid = uid, .name = ref.name.slice() };
        };
        _ = &c.loaded; // markers come from the crash handler now (WS-P per-thread marker)
        const inst = try plugins.loadInfo(c.gpa, info, sr, max_block, .{ .sandbox = sandbox, .offline = offline });
        errdefer inst.deinit();
        if (ref.state_path.len > 0 and c.folder.len > 0) {
            var b: [std.fs.max_path_bytes]u8 = undefined;
            const p = try std.fmt.bufPrint(&b, "{s}/{s}", .{ c.folder, ref.state_path.slice() });
            if (Io.Dir.cwd().readFileAlloc(c.io, p, c.gpa, .limited(256 << 20))) |blob| {
                defer c.gpa.free(blob);
                // D130: a plug-in that will not take its saved state (a Live set's, ours) would
                // play its defaults: keep the device a placeholder (pass-through, state kept).
                // An empty state (a plug-in that saves none) has nothing to restore.
                if (blob.len > 0) inst.setState(blob) catch |e| {
                    std.log.warn("plugin state {s} not restored: {t}", .{ p, e });
                    return error.StateRejected;
                };
            } else |e| std.log.warn("plugin state {s} missing: {t}", .{ p, e });
        }
        inst.edited = false; // as saved
        return inst;
    }

    fn noteRejected(c: *PluginCtl, device: core.Id, ref: *const core.project.PluginRef) void {
        for (c.rejected.items) |d| if (d == device) return;
        c.rejected.append(c.gpa, device) catch return;
        c.reject_name = ref.name;
    }

    /// D130: has the plug-in of `device` refused its saved state (a placeholder)?
    pub fn isRejected(c: *const PluginCtl, device: core.Id) bool {
        for (c.rejected.items) |d| if (d == device) return true;
        return false;
    }

    pub const Frame = struct { republish: bool = false, crashed: ?[]const u8 = null, rescanned: bool = false, touches: []const Touch = &.{}, rejected: ?core.Name = null };

    /// Main thread, once per frame: plugin idle (latency changes → republish), sandbox crashes,
    /// a finished background scan (catalog reloaded).
    pub fn frame(c: *PluginCtl, e: *engine.Engine) Frame {
        var out: Frame = .{};
        _ = c.params_arena.reset(.retain_capacity);
        c.params_dev = 0;
        var touches: std.ArrayList(Touch) = .empty;
        for (e.pluginBoxes()) |b| {
            if (b.inst.idle()) out.republish = true;
            var tb: [64]plugins.types.ParamTouch = undefined;
            while (true) {
                const k = b.inst.drainTouches(&tb);
                for (tb[0..k]) |t| touches.append(c.params_arena.allocator(), .{ .device = b.id, .param = t.param, .value = t.value, .phase = t.phase }) catch {};
                if (k < tb.len) break;
            }
            if (b.inst.crashed()) {
                var seen = false;
                for (c.crash_reported.items) |d| seen = seen or d == b.id;
                if (!seen) {
                    c.crash_reported.append(c.gpa, b.id) catch {};
                    out.crashed = b.inst.name;
                }
            }
        }
        out.touches = touches.items;
        out.rejected = c.reject_name;
        c.reject_name = null;
        if (c.scan_thread != null and c.scan_done.load(.acquire)) {
            c.scan_thread.?.join();
            c.scan_thread = null;
            if (c.scan_result) |*r| {
                r.deinit();
                c.scan_result = null;
                c.host.deinit();
                c.host = plugins.Host.init(c.gpa, c.cache_path);
                out.rescanned = true;
            }
        }
        return out;
    }

    // ---- ui.PluginParams

    pub fn provider(c: *PluginCtl) ui.types.PluginParams {
        return .{ .ctx = c, .count = countFn, .get = getFn, .loaded = loadedFn };
    }

    fn loadedFn(ctx: ?*anyopaque, device: core.Id) bool {
        const c: *PluginCtl = @ptrCast(@alignCast(ctx.?));
        const e = c.engine orelse return true;
        return e.pluginInstance(device) != null;
    }

    fn paramsOf(c: *PluginCtl, device: core.Id) []plugins.Param {
        if (c.params_dev == device) return c.params;
        const e = c.engine orelse return &.{};
        const inst = e.pluginInstance(device) orelse return &.{};
        c.params = inst.params(c.params_arena.allocator()) catch &.{};
        c.params_dev = device;
        return c.params;
    }

    fn countFn(ctx: ?*anyopaque, device: core.Id) u32 {
        const c: *PluginCtl = @ptrCast(@alignCast(ctx.?));
        return @intCast(c.paramsOf(device).len);
    }

    fn getFn(ctx: ?*anyopaque, device: core.Id, index: u32) ?ui.types.PluginParam {
        const c: *PluginCtl = @ptrCast(@alignCast(ctx.?));
        const ps = c.paramsOf(device);
        if (index >= ps.len) return null;
        const p = ps[index];
        const span = p.max - p.min;
        return .{
            .id = p.id,
            .name = p.name,
            .value = @floatCast(if (span > 0) std.math.clamp((p.value - p.min) / span, 0, 1) else 0),
            .display = c.valueText(device, p.id, p.value),
            .steps = p.steps,
        };
    }

    /// The plugin's own text for a normalised value ("30.00 %", "0.500x"), in the frame arena.
    pub fn valueText(c: *PluginCtl, device: core.Id, id: u32, norm: f64) []const u8 {
        const e = c.engine orelse return "";
        const inst = e.pluginInstance(device) orelse return "";
        var buf: [64]u8 = undefined;
        const t = inst.valueToText(id, norm, &buf) orelse return std.fmt.allocPrint(c.params_arena.allocator(), "{d:.3}", .{norm}) catch "";
        return c.params_arena.allocator().dupe(u8, t) catch "";
    }

    /// `plugin_param` request: values are normalised 0..1 for every format (WS-P M3).
    pub fn setParam(c: *PluginCtl, e: *engine.Engine, device: core.Id, id: u32, value: f32) !void {
        const inst = e.pluginInstance(device) orelse return error.NotLoaded;
        if (!inst.setParam(id, std.math.clamp(value, 0, 1))) return error.QueueFull;
        c.params_dev = 0; // re-read values next query
    }

    /// An edit made in a plugin's own editor (or by the plugin itself).
    pub const Touch = struct { device: core.Id, param: u32, value: f32, phase: plugins.types.TouchPhase };

    /// Save every live instance's state into `folder/plugins/<hash>.bin`. Returns the
    /// (device, relative path) pairs whose path changed, for `set_plugin_state` commands.
    pub fn saveStates(c: *PluginCtl, e: *engine.Engine, p: *const core.Project, folder: []const u8, out: *std.ArrayList(StateChange)) !void {
        for (p.tracks.items) |t| for (t.devices.items) |d| {
            if (d.kind != .plugin) continue;
            // D130: the Live device it came from goes with the project (Save As)
            keepState(c, d.plugin.origin.slice(), folder);
            const inst = e.pluginInstance(d.id) orelse {
                // D120: a plug-in that is not running (not installed here) keeps the state it
                // was saved with; Save As carries that file to the new folder
                keepState(c, d.plugin.state_path.slice(), folder);
                continue;
            };
            // D130: nobody edited it since its state was restored or saved: that file still is
            // its state (a plug-in that stamps its state with the save time would otherwise make
            // a "new" state every save, and lose a Live set's original chunk on .als export)
            if (!inst.edited and d.plugin.state_path.len > 0) {
                keepState(c, d.plugin.state_path.slice(), folder);
                continue;
            }
            const blob = inst.getState(c.gpa) catch continue;
            defer c.gpa.free(blob);
            inst.edited = false;
            const h = std.hash.Wyhash.hash(0x3da3, blob);
            var nb: [48]u8 = undefined;
            const rel = try std.fmt.bufPrint(&nb, "plugins/{x:0>16}.bin", .{h});
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const abs = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ folder, rel });
            try Io.Dir.cwd().createDirPath(c.io, std.fs.path.dirname(abs).?);
            try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = abs, .data = blob });
            if (!std.mem.eql(u8, d.plugin.state_path.slice(), rel)) try out.append(c.gpa, .{ .device = d.id, .path = core.Name.from(rel) });
        };
    }

    fn keepState(c: *PluginCtl, rel: []const u8, folder: []const u8) void {
        if (rel.len == 0 or std.mem.eql(u8, std.mem.trimEnd(u8, folder, "/"), std.mem.trimEnd(u8, c.folder, "/"))) return;
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        var db: [std.fs.max_path_bytes]u8 = undefined;
        const src = std.fmt.bufPrint(&sb, "{s}/{s}", .{ c.folder, rel }) catch return;
        const dst = std.fmt.bufPrint(&db, "{s}/{s}", .{ folder, rel }) catch return;
        const cwd = Io.Dir.cwd();
        cwd.copyFile(src, cwd, dst, c.io, .{ .make_path = true, .replace = true }) catch |e| std.log.warn("plugin state {s} not copied: {t}", .{ src, e });
    }

    /// Shared session: states go through `Session.addBlob` (BLAKE3, `plugins/<hash>.bin`,
    /// registered in the document) so peers fetch them by hash.
    pub fn saveStatesShared(c: *PluginCtl, e: *engine.Engine, p: *const core.Project, sess: *@import("collab").Session, out: *std.ArrayList(StateChange)) !void {
        for (p.tracks.items) |t| for (t.devices.items) |d| {
            if (d.kind != .plugin) continue;
            const inst = e.pluginInstance(d.id) orelse continue;
            const blob = inst.getState(c.gpa) catch continue;
            defer c.gpa.free(blob);
            const b = try sess.addBlob(blob);
            if (!std.mem.eql(u8, d.plugin.state_path.slice(), b.path.slice())) try out.append(c.gpa, .{ .device = d.id, .path = b.path });
        };
    }

    pub const StateChange = struct { device: core.Id, path: core.Name };
};
