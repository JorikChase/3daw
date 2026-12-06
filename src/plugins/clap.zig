//! Native CLAP host in Zig (no JUCE; R5 §3.2). One `Inst` per plugin instance; the clap_host_t
//! carries a pointer back to it, so restart/latency/callback requests are per instance.
//! Threads: everything except `run` is main-thread; `run` is the audio thread and never allocates.
const std = @import("std");
const k = @import("clap_abi.zig");
const sys = @import("sys.zig");
const T = @import("types.zig");
const editor = @import("editor.zig");

pub const Error = error{ OpenFailed, NoEntry, InitFailed, NoFactory, NoPlugin, CreateFailed, ActivateFailed, OutOfMemory };

// ------------------------------------------------------------------ bundles (refcounted dlopen)
/// clap_entry.init/deinit must pair once per loaded binary: share one per path.
const Bundle = struct { path: [1024]u8, lib: *anyopaque, entry: *const k.PluginEntry, refs: u32 };
var bundles: [64]?Bundle = @splat(null);
var main_thread: sys.pthread_t = null;

fn openBundle(path: []const u8) Error!usize {
    if (main_thread == null) main_thread = sys.pthread_self();
    for (&bundles, 0..) |*b, i| if (b.*) |*x| if (std.mem.eql(u8, std.mem.sliceTo(&x.path, 0), path)) {
        x.refs += 1;
        return i;
    };
    const slot = for (bundles, 0..) |b, i| {
        if (b == null) break i;
    } else return Error.OpenFailed;
    var pz: [1024]u8 = undefined;
    sys.copyZ(&pz, path);
    var exe_buf: [2048]u8 = undefined;
    const exe = findBundleExe(path, &exe_buf) orelse return Error.OpenFailed;
    const lib = sys.dlopen(exe.ptr, sys.RTLD_LOCAL | sys.RTLD_NOW) orelse return Error.OpenFailed;
    const sym = sys.dlsym(lib, "clap_entry") orelse {
        _ = sys.dlclose(lib);
        return Error.NoEntry;
    };
    const entry: *const k.PluginEntry = @ptrCast(@alignCast(sym));
    if (!entry.init(@ptrCast(&pz))) {
        _ = sys.dlclose(lib);
        return Error.InitFailed;
    }
    bundles[slot] = .{ .path = pz, .lib = lib, .entry = entry, .refs = 1 };
    return slot;
}

/// Bundles stay loaded (and init'ed) for the life of the process once opened: plugins built on
/// JUCE & co. leave ObjC classes, timers and run-loop sources behind, and unloading their code
/// crashes AppKit later (seen with Surge XT's editor). Same policy as most hosts.
fn closeBundle(i: usize) void {
    const b = &(bundles[i] orelse return);
    if (b.refs > 0) b.refs -= 1;
}

fn factory(bi: usize) Error!*const k.PluginFactory {
    const raw = bundles[bi].?.entry.get_factory(k.PLUGIN_FACTORY_ID) orelse return Error.NoFactory;
    return @ptrCast(@alignCast(raw));
}

/// `.clap` bundle → Contents/MacOS/<exe>; a plain file (a test dylib) is used as is.
fn findBundleExe(bundle: []const u8, buf: []u8) ?[:0]const u8 {
    var dir_buf: [2048]u8 = undefined;
    const dir = std.fmt.bufPrintZ(&dir_buf, "{s}/Contents/MacOS", .{bundle}) catch return null;
    const d = sys.opendir(dir.ptr) orelse return std.fmt.bufPrintZ(buf, "{s}", .{bundle}) catch null;
    defer _ = sys.closedir(d);
    while (sys.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.d_name, 0);
        if (name.len == 0 or name[0] == '.') continue;
        return std.fmt.bufPrintZ(buf, "{s}/{s}", .{ dir, name }) catch null;
    }
    return null;
}

// ------------------------------------------------------------------ host callbacks
threadlocal var is_audio_thread: bool = false;

fn instOf(h: *const k.Host) *Inst {
    return @ptrCast(@alignCast(h.host_data.?));
}
fn hostGetExtension(_: *const k.Host, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    const s = std.mem.span(id);
    if (std.mem.eql(u8, s, "clap.latency")) return &host_latency;
    if (std.mem.eql(u8, s, "clap.tail")) return &host_tail;
    if (std.mem.eql(u8, s, "clap.log")) return &host_log;
    if (std.mem.eql(u8, s, "clap.thread-check")) return &host_thread_check;
    if (std.mem.eql(u8, s, "clap.params")) return &host_params;
    if (std.mem.eql(u8, s, "clap.state")) return &host_state;
    if (std.mem.eql(u8, s, "clap.gui")) return &host_gui;
    return null;
}
fn hostRequestRestart(h: *const k.Host) callconv(.c) void {
    instOf(h).restart_requested.store(true, .release);
}
fn hostRequestCallback(h: *const k.Host) callconv(.c) void {
    instOf(h).callback_requested.store(true, .release);
}
fn hostNoop(_: *const k.Host) callconv(.c) void {}
fn latencyChanged(h: *const k.Host) callconv(.c) void {
    instOf(h).latency_changed.store(true, .release);
}
fn logFn(_: *const k.Host, sev: i32, m: [*:0]const u8) callconv(.c) void {
    if (sev >= 3 and sev != 5) std.log.scoped(.clap).warn("{s}", .{m});
}
fn isMain(_: *const k.Host) callconv(.c) bool {
    return sys.pthread_self() == main_thread;
}
fn isAudio(_: *const k.Host) callconv(.c) bool {
    return is_audio_thread;
}
fn paramsRescan(_: *const k.Host, _: u32) callconv(.c) void {}
fn paramsClear(_: *const k.Host, _: k.clap_id, _: u32) callconv(.c) void {}
fn guiRequestResize(h: *const k.Host, w: u32, hh: u32) callconv(.c) bool {
    const inst = instOf(h);
    if (inst.window) |win| win.setContentSize(w, hh);
    return true;
}
fn guiTrue(_: *const k.Host) callconv(.c) bool {
    return true;
}
fn guiClosed(h: *const k.Host, _: bool) callconv(.c) void {
    instOf(h).gui_closed.store(true, .release);
}

const host_latency = k.HostLatency{ .changed = latencyChanged };
const host_tail = k.HostTail{ .changed = hostNoop };
const host_log = k.HostLog{ .log = logFn };
const host_thread_check = k.HostThreadCheck{ .is_main_thread = isMain, .is_audio_thread = isAudio };
const host_params = k.HostParams{ .rescan = paramsRescan, .clear = paramsClear, .request_flush = hostNoop };
const host_state = k.HostState{ .mark_dirty = hostNoop };
const host_gui = k.HostGui{ .resize_hints_changed = hostNoop, .request_resize = guiRequestResize, .request_show = guiTrue, .request_hide = guiTrue, .closed = guiClosed };

// event lists
fn inSize(l: *const k.InputEvents) callconv(.c) u32 {
    const inst: *Inst = @ptrCast(@alignCast(l.ctx.?));
    return inst.n_events;
}
fn inGet(l: *const k.InputEvents, i: u32) callconv(.c) ?*const k.EventHeader {
    const inst: *Inst = @ptrCast(@alignCast(l.ctx.?));
    if (i >= inst.n_events) return null;
    return &inst.events[i].header;
}
fn outPush(_: *const k.OutputEvents, _: *const k.EventHeader) callconv(.c) bool {
    return true; // editor-originated param changes: the plugin keeps its own value; params() reads it
}

// ------------------------------------------------------------------ descriptor listing (scanner)
fn hasFeature(d: *const k.PluginDescriptor, f: []const u8) bool {
    const feats = d.features orelse return false;
    var i: usize = 0;
    while (feats[i]) |s| : (i += 1) if (std.mem.eql(u8, std.mem.span(s), f)) return true;
    return false;
}

/// Every plugin class in a .clap bundle. Creates each plugin briefly to read its audio ports,
/// so call it in the scanner child. Strings are allocated in `arena`.
pub fn list(arena: std.mem.Allocator, path: []const u8, out: *std.ArrayList(T.Info)) Error!void {
    const bi = try openBundle(path);
    defer closeBundle(bi);
    const fac = try factory(bi);
    const n = fac.get_plugin_count(fac);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const d = fac.get_plugin_descriptor(fac, i) orelse continue;
        var info: T.Info = .{
            .format = .clap,
            .uid = try arena.dupe(u8, std.mem.span(d.id)),
            .name = try arena.dupe(u8, std.mem.span(d.name)),
            .vendor = try arena.dupe(u8, if (d.vendor) |v| std.mem.span(v) else ""),
            .version = try arena.dupe(u8, if (d.version) |v| std.mem.span(v) else ""),
            .is_instrument = hasFeature(d, "instrument"),
            .path = try arena.dupe(u8, path),
            .mtime = sys.mtime(path),
        };
        var tmp: Inst = undefined;
        tmp.initHost();
        if (fac.create_plugin(fac, &tmp.host, d.id)) |p| {
            if (p.init(p)) {
                const ports = portCounts(p);
                info.n_in = ports[0];
                info.n_out = ports[1];
            }
            p.destroy(p);
        }
        try out.append(arena, info);
    }
}

fn ext(p: *const k.Plugin, comptime E: type, id: [*:0]const u8) ?*const E {
    const raw = p.get_extension(p, id) orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn portCounts(p: *const k.Plugin) [2]u32 {
    var r: [2]u32 = .{ 0, 0 };
    const ap = ext(p, k.PluginAudioPorts, k.EXT_AUDIO_PORTS) orelse return .{ 2, 2 };
    var info: k.AudioPortInfo = undefined;
    if (ap.count(p, true) > 0 and ap.get(p, 0, true, &info)) r[0] = info.channel_count;
    if (ap.count(p, false) > 0 and ap.get(p, 0, false, &info)) r[1] = info.channel_count;
    return r;
}

// ------------------------------------------------------------------ instance
pub const Inst = struct {
    gpa: std.mem.Allocator,
    bundle: usize,
    plugin: *const k.Plugin,
    host: k.Host,
    params_ext: ?*const k.PluginParams = null,
    state_ext: ?*const k.PluginState = null,
    latency_ext: ?*const k.PluginLatency = null,
    gui_ext: ?*const k.PluginGui = null,
    n_in: u32,
    n_out: u32,
    sr: f64,
    max_block: u32,
    bufs: []f32,
    in_ptrs: [][*]f32,
    out_ptrs: [][*]f32,
    cookies: std.AutoHashMapUnmanaged(u32, ?*anyopaque) = .empty,
    events: [T.ParamQueue.cap]k.EventParamValue = undefined,
    n_events: u32 = 0,
    in_events: k.InputEvents = undefined,
    out_events: k.OutputEvents = undefined,
    active: bool = false,
    processing: bool = false,
    steady: i64 = 0,
    latency_changed: std.atomic.Value(bool) = .init(false),
    restart_requested: std.atomic.Value(bool) = .init(false),
    callback_requested: std.atomic.Value(bool) = .init(false),
    gui_closed: std.atomic.Value(bool) = .init(false),
    window: ?editor.Window = null,
    gui_created: bool = false,

    fn initHost(self: *Inst) void {
        self.host = .{
            .host_data = self,
            .name = "3DAW",
            .vendor = "3DAW",
            .url = "https://github.com/JorikChase/3daw",
            .version = "0.2.0",
            .get_extension = hostGetExtension,
            .request_restart = hostRequestRestart,
            .request_process = hostNoop,
            .request_callback = hostRequestCallback,
        };
    }

    pub fn create(gpa: std.mem.Allocator, path: []const u8, uid: []const u8, sr: f64, max_block: u32) Error!*Inst {
        const bi = try openBundle(path);
        errdefer closeBundle(bi);
        const fac = try factory(bi);
        var uz: [512]u8 = undefined;
        sys.copyZ(&uz, uid);
        const self = try gpa.create(Inst);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .bundle = bi, .plugin = undefined, .host = undefined, .n_in = 0, .n_out = 0, .sr = sr, .max_block = max_block, .bufs = &.{}, .in_ptrs = &.{}, .out_ptrs = &.{} };
        self.initHost();
        self.in_events = .{ .ctx = self, .size = inSize, .get = inGet };
        self.out_events = .{ .ctx = self, .try_push = outPush };
        // Find the descriptor so we pass the plugin's own id pointer.
        var found = false;
        const n = fac.get_plugin_count(fac);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const d = fac.get_plugin_descriptor(fac, i) orelse continue;
            if (!std.mem.eql(u8, std.mem.span(d.id), uid)) continue;
            const p = fac.create_plugin(fac, &self.host, d.id) orelse return Error.CreateFailed;
            if (!p.init(p)) {
                p.destroy(p);
                return Error.CreateFailed;
            }
            self.plugin = p;
            found = true;
            break;
        }
        if (!found) return Error.NoPlugin;
        errdefer self.plugin.destroy(self.plugin);
        const p = self.plugin;
        self.params_ext = ext(p, k.PluginParams, k.EXT_PARAMS);
        self.state_ext = ext(p, k.PluginState, k.EXT_STATE);
        self.latency_ext = ext(p, k.PluginLatency, k.EXT_LATENCY);
        self.gui_ext = ext(p, k.PluginGui, k.EXT_GUI);
        const ports = portCounts(p);
        self.n_in = ports[0];
        self.n_out = ports[1];
        const nch = self.n_in + self.n_out;
        self.bufs = try gpa.alloc(f32, @as(usize, nch) * max_block);
        @memset(self.bufs, 0);
        self.in_ptrs = try gpa.alloc([*]f32, self.n_in);
        self.out_ptrs = try gpa.alloc([*]f32, self.n_out);
        for (self.in_ptrs, 0..) |*q, c| q.* = self.bufs[c * max_block ..].ptr;
        for (self.out_ptrs, 0..) |*q, c| q.* = self.bufs[(self.n_in + c) * max_block ..].ptr;
        try self.refreshCookies();
        if (!p.activate(p, sr, 1, max_block)) return Error.ActivateFailed;
        self.active = true;
        return self;
    }

    fn refreshCookies(self: *Inst) !void {
        self.cookies.clearRetainingCapacity();
        const pe = self.params_ext orelse return;
        const n = pe.count(self.plugin);
        try self.cookies.ensureTotalCapacity(self.gpa, n);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var info: k.ParamInfo = undefined;
            if (pe.get_info(self.plugin, i, &info)) self.cookies.putAssumeCapacity(info.id, info.cookie);
        }
    }

    pub fn destroy(self: *Inst) void {
        self.closeEditor();
        const p = self.plugin;
        if (self.processing) p.stop_processing(p); // audio is stopped by now; see WS-P notes
        if (self.active) p.deactivate(p);
        p.destroy(p);
        closeBundle(self.bundle);
        self.cookies.deinit(self.gpa);
        self.gpa.free(self.bufs);
        self.gpa.free(self.in_ptrs);
        self.gpa.free(self.out_ptrs);
        self.gpa.destroy(self);
    }

    pub fn inputs(self: *Inst) [][*]f32 {
        return self.in_ptrs;
    }
    pub fn outputs(self: *Inst) [][*]f32 {
        return self.out_ptrs;
    }

    /// Audio thread. Inputs are already in `inputs()`; results land in `outputs()`.
    pub fn run(self: *Inst, frames: u32, q: *T.ParamQueue) void {
        is_audio_thread = true;
        const p = self.plugin;
        if (!self.processing) {
            if (!self.active) return;
            self.processing = p.start_processing(p);
        }
        self.n_events = 0;
        while (self.n_events < self.events.len) {
            const it = q.pop() orelse break;
            self.events[self.n_events] = .{
                .header = .{ .size = @sizeOf(k.EventParamValue), .time = 0, .type = k.EVENT_PARAM_VALUE },
                .param_id = it.id,
                .cookie = self.cookies.get(it.id) orelse null, // read-only lookup, no alloc
                .value = it.value,
            };
            self.n_events += 1;
        }
        const ib = k.AudioBuffer{ .data32 = self.in_ptrs.ptr, .channel_count = self.n_in };
        var ob = k.AudioBuffer{ .data32 = self.out_ptrs.ptr, .channel_count = self.n_out };
        const pr = k.Process{
            .steady_time = self.steady,
            .frames_count = frames,
            .transport = null,
            .audio_inputs = if (self.n_in > 0) &ib else null,
            .audio_outputs = if (self.n_out > 0) &ob else null,
            .audio_inputs_count = if (self.n_in > 0) 1 else 0,
            .audio_outputs_count = if (self.n_out > 0) 1 else 0,
            .in_events = &self.in_events,
            .out_events = &self.out_events,
        };
        self.steady += frames;
        if (p.process(p, &pr) == k.PROCESS_ERROR) {
            for (self.out_ptrs) |o| @memset(o[0..frames], 0);
        }
    }

    pub fn latency(self: *Inst) u32 {
        const l = self.latency_ext orelse return 0;
        return l.get(self.plugin);
    }

    /// Main thread: services request_callback / request_restart (latency changes need a
    /// deactivate → activate, CLAP rule). Returns true if the latency may have changed.
    /// Only call while the audio thread is not inside `run` for this instance when a restart is pending.
    pub fn idle(self: *Inst) bool {
        const p = self.plugin;
        if (self.callback_requested.swap(false, .acq_rel)) p.on_main_thread(p);
        var changed = self.latency_changed.swap(false, .acq_rel);
        if (self.restart_requested.swap(false, .acq_rel) or changed) {
            if (self.processing) {
                p.stop_processing(p);
                self.processing = false;
            }
            if (self.active) p.deactivate(p);
            self.active = p.activate(p, self.sr, 1, self.max_block);
            changed = true;
        }
        if (self.gui_closed.swap(false, .acq_rel)) self.closeEditor();
        return changed;
    }

    pub fn params(self: *Inst, arena: std.mem.Allocator) ![]T.Param {
        const pe = self.params_ext orelse return &.{};
        const n = pe.count(self.plugin);
        var out: std.ArrayList(T.Param) = .empty;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var info: k.ParamInfo = undefined;
            if (!pe.get_info(self.plugin, i, &info)) continue;
            if (info.flags & k.PARAM_IS_HIDDEN != 0) continue;
            var v: f64 = info.default_value;
            _ = pe.get_value(self.plugin, info.id, &v);
            const steps: u32 = if (info.flags & k.PARAM_IS_STEPPED != 0) @intFromFloat(@max(0, info.max_value - info.min_value)) else 0;
            try out.append(arena, .{ .id = info.id, .name = try arena.dupe(u8, std.mem.sliceTo(&info.name, 0)), .min = info.min_value, .max = info.max_value, .default = info.default_value, .value = v, .steps = steps });
        }
        return out.toOwnedSlice(arena);
    }

    const Sink = struct { gpa: std.mem.Allocator, list: std.ArrayList(u8) = .empty, failed: bool = false };
    fn sinkWrite(s: *const k.OStream, buf: ?*const anyopaque, size: u64) callconv(.c) i64 {
        const sink: *Sink = @ptrCast(@alignCast(s.ctx.?));
        const src: [*]const u8 = @ptrCast(buf orelse return 0);
        sink.list.appendSlice(sink.gpa, src[0..@intCast(size)]) catch {
            sink.failed = true;
            return -1;
        };
        return @intCast(size);
    }
    const Source = struct { data: []const u8, pos: usize = 0 };
    fn sourceRead(s: *const k.IStream, buf: ?*anyopaque, size: u64) callconv(.c) i64 {
        const src: *Source = @ptrCast(@alignCast(s.ctx.?));
        const n = @min(@as(usize, @intCast(size)), src.data.len - src.pos);
        const dst: [*]u8 = @ptrCast(buf orelse return 0);
        @memcpy(dst[0..n], src.data[src.pos..][0..n]);
        src.pos += n;
        return @intCast(n);
    }

    pub fn getState(self: *Inst, gpa: std.mem.Allocator) ![]u8 {
        const st = self.state_ext orelse return gpa.alloc(u8, 0);
        var sink: Sink = .{ .gpa = gpa };
        const os = k.OStream{ .ctx = &sink, .write = sinkWrite };
        if (!st.save(self.plugin, &os) or sink.failed) {
            sink.list.deinit(gpa);
            return error.StateFailed;
        }
        return sink.list.toOwnedSlice(gpa);
    }

    pub fn setState(self: *Inst, data: []const u8) !void {
        const st = self.state_ext orelse return error.StateFailed;
        var src: Source = .{ .data = data };
        const is = k.IStream{ .ctx = &src, .read = sourceRead };
        if (!st.load(self.plugin, &is)) return error.StateFailed;
    }

    pub fn hasEditor(self: *Inst) bool {
        const g = self.gui_ext orelse return false;
        return g.is_api_supported(self.plugin, k.WINDOW_API_COCOA, false);
    }

    pub fn openEditor(self: *Inst, title: []const u8) !void {
        if (self.window != null) return;
        const g = self.gui_ext orelse return error.NoEditor;
        if (!g.create(self.plugin, k.WINDOW_API_COCOA, false)) return error.NoEditor;
        self.gui_created = true;
        var w: u32 = 400;
        var h: u32 = 300;
        _ = g.get_size(self.plugin, &w, &h);
        const win = editor.Window.create(title, w, h);
        self.window = win;
        const cw = k.Window{ .api = k.WINDOW_API_COCOA, .handle = win.contentView() };
        if (!g.set_parent(self.plugin, &cw)) {
            self.closeEditor();
            return error.NoEditor;
        }
        _ = g.show(self.plugin);
        win.show();
    }

    pub fn closeEditor(self: *Inst) void {
        if (self.gui_created) {
            if (self.gui_ext) |g| {
                _ = g.hide(self.plugin);
                g.destroy(self.plugin);
            }
            self.gui_created = false;
        }
        if (self.window) |w| w.destroy();
        self.window = null;
    }
};
