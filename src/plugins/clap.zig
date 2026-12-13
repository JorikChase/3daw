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
/// Tests: the crash marker as seen from inside a plugin call (see testplug "probe").
pub var test_marker_seen: ?*const @import("host.zig").Marker = null;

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
    if (std.mem.eql(u8, s, "3daw.test-marker")) { // test hook: what the crash marker says right now
        test_marker_seen = @import("host.zig").lastPluginOnThread();
        return null;
    }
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
    instOf(h).pluginResize(w, hh);
    return true;
}
fn paramsRequestFlush(h: *const k.Host) callconv(.c) void {
    instOf(h).flush_requested.store(true, .release);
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
const host_params = k.HostParams{ .rescan = paramsRescan, .clear = paramsClear, .request_flush = paramsRequestFlush };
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
/// Plugin → host events (from process or params.flush): edits made in the plugin's editor.
fn outPush(l: *const k.OutputEvents, h: *const k.EventHeader) callconv(.c) bool {
    const inst: *Inst = @ptrCast(@alignCast(l.ctx.?));
    if (h.space_id != 0) return true;
    switch (h.type) {
        k.EVENT_PARAM_VALUE => {
            const ev: *const k.EventParamValue = @ptrCast(@alignCast(h));
            const si = T.findSlot(inst.slots, ev.param_id) orelse return true;
            const v: f32 = @floatCast(inst.slots[si].toNorm(ev.value));
            inst.last_norm[si].store(@bitCast(v), .release);
            _ = inst.touches.push(.{ .param = ev.param_id, .value = v, .phase = .change });
        },
        k.EVENT_PARAM_GESTURE_BEGIN, k.EVENT_PARAM_GESTURE_END => {
            const ev: *const k.EventParamGesture = @ptrCast(@alignCast(h));
            const si = T.findSlot(inst.slots, ev.param_id) orelse return true;
            const v: f32 = @bitCast(inst.last_norm[si].load(.acquire));
            _ = inst.touches.push(.{ .param = ev.param_id, .value = v, .phase = if (h.type == k.EVENT_PARAM_GESTURE_BEGIN) .begin else .end });
        },
        else => {},
    }
    return true;
}

// ------------------------------------------------------------------ descriptor listing (scanner)
fn hasFeature(d: *const k.PluginDescriptor, f: []const u8) bool {
    const feats = d.features orelse return false;
    var i: usize = 0;
    while (feats[i]) |s| : (i += 1) if (std.mem.eql(u8, std.mem.span(s), f)) return true;
    return false;
}

/// D156: the descriptor's features, `|`-joined ("audio-effect|equalizer|stereo").
fn features(a: std.mem.Allocator, d: *const k.PluginDescriptor) ![]const u8 {
    const feats = d.features orelse return "";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (feats[i]) |s| : (i += 1) {
        if (i > 0) try out.append(a, '|');
        try out.appendSlice(a, std.mem.span(s));
    }
    return out.items;
}

/// Every plugin class in a .clap bundle. Creates each plugin briefly to read its audio ports,
/// so call it in the scanner child. Strings are allocated in `arena`.
/// Plugins in a CLAP bundle. `instantiate` = also create each plugin once for its port counts
/// (the scanner passes false: the descriptor needs only the entry point, D quiet scan).
pub fn list(arena: std.mem.Allocator, path: []const u8, out: *std.ArrayList(T.Info), instantiate: bool) Error!void {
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
            .category = try features(arena, d), // D156
            .path = try arena.dupe(u8, path),
            .mtime = sys.mtime(path),
            .probed = instantiate,
        };
        if (!instantiate) {
            if (info.is_instrument) info.n_in = 0;
            try out.append(arena, info);
            continue;
        }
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
pub const max_events = 1024;

/// One input event of any kind we send (all start with the CLAP header).
const EvSlot = extern union {
    header: k.EventHeader,
    param: k.EventParamValue,
    note: k.EventNote,
    expr: k.EventNoteExpression,
    midi: k.EventMidi,
};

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
    /// Sorted by id; read by the audio thread, rebuilt only on the main thread.
    slots: []T.ParamSlot = &.{},
    /// Last value seen per slot (normalised f32 bits): gesture begin/end report it.
    last_norm: []std.atomic.Value(u32) = &.{},
    touches: *T.TouchQueue,
    events: [max_events]EvSlot = undefined,
    n_events: u32 = 0,
    in_events: k.InputEvents = undefined,
    out_events: k.OutputEvents = undefined,
    active: bool = false,
    processing: bool = false,
    steady: i64 = 0,
    /// This block's transport event (lives until `process` returns).
    transport_ev: k.EventTransport = undefined,
    latency_changed: std.atomic.Value(bool) = .init(false),
    restart_requested: std.atomic.Value(bool) = .init(false),
    callback_requested: std.atomic.Value(bool) = .init(false),
    flush_requested: std.atomic.Value(bool) = .init(false),
    gui_closed: std.atomic.Value(bool) = .init(false),
    /// Flush (main thread) vs process (audio thread) handshake: never both inside the plugin.
    in_run: std.atomic.Value(u32) = .init(0),
    flushing: std.atomic.Value(u32) = .init(0),
    last_run_ns: std.atomic.Value(u64) = .init(0),
    window: ?editor.Window = null,
    dock: ?editor.View = null,
    gui_created: bool = false,
    /// Plugin-initiated resize not yet seen by the UI (w << 32 | h; 0 = none).
    resize_req: std.atomic.Value(u64) = .init(0),

    fn initHost(self: *Inst) void {
        self.host = .{
            .host_data = self,
            .name = "3DAW",
            .vendor = "3DAW",
            .url = "https://github.com/JorikChase/3daw",
            .version = "0.3.0",
            .get_extension = hostGetExtension,
            .request_restart = hostRequestRestart,
            .request_process = hostNoop,
            .request_callback = hostRequestCallback,
        };
    }

    pub fn create(gpa: std.mem.Allocator, path: []const u8, uid: []const u8, sr: f64, max_block: u32, touches: *T.TouchQueue) Error!*Inst {
        const bi = try openBundle(path);
        errdefer closeBundle(bi);
        const fac = try factory(bi);
        const self = try gpa.create(Inst);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .bundle = bi, .plugin = undefined, .host = undefined, .n_in = 0, .n_out = 0, .sr = sr, .max_block = max_block, .bufs = &.{}, .in_ptrs = &.{}, .out_ptrs = &.{}, .touches = touches };
        self.initHost();
        self.in_events = .{ .ctx = self, .size = inSize, .get = inGet };
        self.out_events = .{ .ctx = self, .try_push = outPush };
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
        try self.buildSlots();
        if (!p.activate(p, sr, 1, max_block)) return Error.ActivateFailed;
        self.active = true;
        return self;
    }

    /// Main thread, while not processing (load / restart).
    fn buildSlots(self: *Inst) !void {
        const pe = self.params_ext orelse return;
        const n = pe.count(self.plugin);
        var slots = try self.gpa.alloc(T.ParamSlot, n);
        var m: usize = 0;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var info: k.ParamInfo = undefined;
            if (!pe.get_info(self.plugin, i, &info)) continue;
            slots[m] = .{ .id = info.id, .index = @intCast(i), .plain_min = info.min_value, .plain_max = info.max_value, .stepped = info.flags & k.PARAM_IS_STEPPED != 0, .cookie = info.cookie };
            m += 1;
        }
        slots = try self.gpa.realloc(slots, m);
        T.sortSlots(slots);
        const last = try self.gpa.alloc(std.atomic.Value(u32), m);
        for (slots, last) |*sl, *l| {
            var v: f64 = sl.plain_min;
            _ = pe.get_value(self.plugin, sl.id, &v);
            l.* = .init(@bitCast(@as(f32, @floatCast(sl.toNorm(v)))));
        }
        self.gpa.free(self.slots);
        self.gpa.free(self.last_norm);
        self.slots = slots;
        self.last_norm = last;
    }

    pub fn destroy(self: *Inst) void {
        self.closeEditor();
        const p = self.plugin;
        if (self.processing) p.stop_processing(p); // audio is stopped by now; see WS-P notes
        if (self.active) p.deactivate(p);
        p.destroy(p);
        closeBundle(self.bundle);
        self.gpa.free(self.slots);
        self.gpa.free(self.last_norm);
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

    fn addEvent(self: *Inst, time: u32, ty: u16, id: u32, norm_or_amount: f64) void {
        if (self.n_events >= max_events) return;
        const si = T.findSlot(self.slots, id) orelse return;
        const sl = &self.slots[si];
        const v = if (ty == k.EVENT_PARAM_VALUE) sl.toPlain(norm_or_amount) else norm_or_amount * (sl.plain_max - sl.plain_min);
        if (ty == k.EVENT_PARAM_VALUE) self.last_norm[si].store(@bitCast(@as(f32, @floatCast(norm_or_amount))), .release);
        self.events[self.n_events] = .{ .param = .{
            .header = .{ .size = @sizeOf(k.EventParamValue), .time = time, .type = ty },
            .param_id = id,
            .cookie = sl.cookie,
            .value = v,
        } };
        self.n_events += 1;
    }

    /// M4: note on/off/expression or raw MIDI (live input) as CLAP events on note port 0.
    fn addNote(self: *Inst, time: u32, e: T.NoteEvent) void {
        if (self.n_events >= max_events) return;
        const live: u32 = if (e.note_id < 0) k.EVENT_IS_LIVE else 0;
        self.events[self.n_events] = switch (e.kind) {
            .on, .off => .{ .note = .{
                .header = .{ .size = @sizeOf(k.EventNote), .time = time, .type = if (e.kind == .on) k.EVENT_NOTE_ON else k.EVENT_NOTE_OFF, .flags = live },
                .note_id = e.note_id,
                .channel = e.channel,
                .key = e.key,
                .velocity = e.value,
            } },
            .expr => .{ .expr = .{
                .header = .{ .size = @sizeOf(k.EventNoteExpression), .time = time, .type = k.EVENT_NOTE_EXPRESSION, .flags = live },
                .expression_id = e.expr,
                .note_id = e.note_id,
                .channel = e.channel,
                .key = e.key,
                .value = e.value,
            } },
            .midi => .{ .midi = .{
                .header = .{ .size = @sizeOf(k.EventMidi), .time = time, .type = k.EVENT_MIDI, .flags = live },
                .data = e.midiBytes(),
            } },
        };
        self.n_events += 1;
    }

    /// Stable sort of the queued events by time (CLAP requires time order; params, mods and
    /// notes each arrive sorted, so this is a cheap merge in practice).
    fn sortEvents(self: *Inst) void {
        var i: usize = 1;
        while (i < self.n_events) : (i += 1) {
            const x = self.events[i];
            var j = i;
            while (j > 0 and self.events[j - 1].header.time > x.header.time) : (j -= 1) self.events[j] = self.events[j - 1];
            self.events[j] = x;
        }
    }

    /// Audio thread. Inputs are already in `inputs()`; results land in `outputs()`.
    /// `pev`/`mev` are this chunk's events (sorted), offsets relative to `base`.
    /// D128: the CLAP transport event for a block (beats and seconds on CLAP's fixed point).
    fn setTransport(self: *Inst, t: T.Transport) void {
        const bpb: f64 = @floatFromInt(@max(t.beats_per_bar, 1));
        const bar = @floor(t.beats / bpb);
        self.transport_ev = .{
            .header = .{ .size = @sizeOf(k.EventTransport), .time = 0, .type = k.EVENT_TRANSPORT },
            .flags = k.TRANSPORT_HAS_TEMPO | k.TRANSPORT_HAS_BEATS_TIMELINE | k.TRANSPORT_HAS_SECONDS_TIMELINE | k.TRANSPORT_HAS_TIME_SIGNATURE | (if (t.playing) k.TRANSPORT_IS_PLAYING else 0),
            .song_pos_beats = @intFromFloat(@round(t.beats * k.BEATTIME)),
            .song_pos_seconds = @intFromFloat(@round(t.beats * 60.0 / t.bpm * k.SECTIME)),
            .tempo = t.bpm,
            .tempo_inc = 0,
            .loop_start_beats = 0,
            .loop_end_beats = 0,
            .loop_start_seconds = 0,
            .loop_end_seconds = 0,
            .bar_start = @intFromFloat(@round(bar * bpb * k.BEATTIME)),
            .bar_number = @intFromFloat(bar),
            .tsig_num = t.beats_per_bar,
            .tsig_denom = 4,
        };
    }

    pub fn run(self: *Inst, frames: u32, q: *T.ParamQueue, pev: []const T.ParamEvent, mev: []const T.ModEvent, nev: []const T.NoteEvent, base: u32, tr: ?T.Transport) void {
        is_audio_thread = true;
        self.in_run.store(1, .seq_cst);
        defer {
            self.in_run.store(0, .seq_cst);
            self.last_run_ns.store(sys.nowNs(), .release);
        }
        while (self.flushing.load(.seq_cst) != 0) std.atomic.spinLoopHint(); // a flush is short
        const p = self.plugin;
        if (!self.processing) {
            if (!self.active) {
                for (self.out_ptrs) |o| @memset(o[0..frames], 0);
                return;
            }
            self.processing = p.start_processing(p);
        }
        self.n_events = 0;
        while (q.pop()) |it| self.addEvent(0, k.EVENT_PARAM_VALUE, it.id, it.value);
        var a: usize = 0;
        var b: usize = 0;
        while (a < pev.len or b < mev.len) {
            const take_param = b >= mev.len or (a < pev.len and pev[a].offset <= mev[b].offset);
            if (take_param) {
                self.addEvent(@min(pev[a].offset -| base, frames - 1), k.EVENT_PARAM_VALUE, pev[a].param, pev[a].value);
                a += 1;
            } else {
                self.addEvent(@min(mev[b].offset -| base, frames - 1), k.EVENT_PARAM_MOD, mev[b].param, mev[b].amount);
                b += 1;
            }
        }
        for (nev) |e| self.addNote(@min(e.offset -| base, frames - 1), e);
        if (nev.len > 0) self.sortEvents();
        const ib = k.AudioBuffer{ .data32 = self.in_ptrs.ptr, .channel_count = self.n_in };
        var ob = k.AudioBuffer{ .data32 = self.out_ptrs.ptr, .channel_count = self.n_out };
        const pr = k.Process{
            .steady_time = self.steady,
            .frames_count = frames,
            .transport = if (tr) |t| blk: {
                self.setTransport(t);
                break :blk &self.transport_ev;
            } else null,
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
    /// deactivate → activate, CLAP rule) and params.flush while audio is idle (editor edits and
    /// host sets made while nothing processes). Returns true if the latency may have changed.
    pub fn idle(self: *Inst, q: *T.ParamQueue) bool {
        const p = self.plugin;
        if (self.callback_requested.swap(false, .acq_rel)) p.on_main_thread(p);
        const quiet = sys.nowNs() -| self.last_run_ns.load(.acquire) > 100 * std.time.ns_per_ms;
        if (quiet and self.params_ext != null and (self.flush_requested.load(.acquire) or q.head.load(.monotonic) != q.tail.load(.acquire))) {
            self.flushing.store(1, .seq_cst);
            if (self.in_run.load(.seq_cst) == 0) {
                self.flush_requested.store(false, .release);
                self.n_events = 0;
                while (q.pop()) |it| self.addEvent(0, k.EVENT_PARAM_VALUE, it.id, it.value);
                self.params_ext.?.flush(p, &self.in_events, &self.out_events);
                self.n_events = 0;
            }
            self.flushing.store(0, .seq_cst);
        }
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
            const sl: T.ParamSlot = .{ .id = info.id, .index = 0, .plain_min = info.min_value, .plain_max = info.max_value };
            const steps: u32 = if (info.flags & k.PARAM_IS_STEPPED != 0) @intFromFloat(@max(0, info.max_value - info.min_value)) else 0;
            try out.append(arena, .{
                .id = info.id,
                .name = try arena.dupe(u8, std.mem.sliceTo(&info.name, 0)),
                .default = sl.toNorm(info.default_value),
                .value = sl.toNorm(v),
                .steps = steps,
                .plain_min = info.min_value,
                .plain_max = info.max_value,
                .automatable = info.flags & (1 << 5) != 0,
            });
        }
        return out.toOwnedSlice(arena);
    }

    /// Main thread: normalised value → the plugin's display text.
    pub fn valueToText(self: *Inst, id: u32, norm: f64, buf: []u8) ?[]const u8 {
        const pe = self.params_ext orelse return null;
        const si = T.findSlot(self.slots, id) orelse return null;
        if (buf.len < 2) return null;
        @memset(buf, 0);
        if (!pe.value_to_text(self.plugin, id, self.slots[si].toPlain(norm), buf.ptr, @intCast(buf.len))) return null;
        return std.mem.sliceTo(buf, 0);
    }

    /// Main thread: display text → normalised value.
    pub fn textToValue(self: *Inst, id: u32, text: []const u8) ?f64 {
        const pe = self.params_ext orelse return null;
        const si = T.findSlot(self.slots, id) orelse return null;
        var z: [256]u8 = undefined;
        sys.copyZ(&z, text);
        var v: f64 = 0;
        if (!pe.text_to_value(self.plugin, id, @ptrCast(&z), &v)) return null;
        return self.slots[si].toNorm(v);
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
        const pe = self.params_ext orelse return;
        for (self.slots, self.last_norm) |*sl, *l| {
            var v: f64 = sl.plain_min;
            if (pe.get_value(self.plugin, sl.id, &v)) l.store(@bitCast(@as(f32, @floatCast(sl.toNorm(v)))), .release);
        }
    }

    // ---- editor (main thread)

    pub fn hasEditor(self: *Inst) bool {
        const g = self.gui_ext orelse return false;
        return g.is_api_supported(self.plugin, editor.clap_api, false);
    }

    fn attach(self: *Inst, parent: ?*anyopaque) !void {
        const g = self.gui_ext orelse return error.NoEditor;
        if (parent == null) return error.NoEditor; // no window system (headless / no X11)
        const cw = k.Window{ .api = editor.clap_api, .handle = parent };
        if (!g.set_parent(self.plugin, &cw)) return error.NoEditor;
        _ = g.show(self.plugin);
    }

    fn pluginSize(self: *Inst) [2]u32 {
        var w: u32 = 400;
        var h: u32 = 300;
        if (self.gui_ext) |g| _ = g.get_size(self.plugin, &w, &h);
        return .{ w, h };
    }

    pub fn openEditor(self: *Inst, title: []const u8) !void {
        if (self.window != null or self.dock != null) return;
        const g = self.gui_ext orelse return error.NoEditor;
        if (!g.create(self.plugin, editor.clap_api, false)) return error.NoEditor;
        self.gui_created = true;
        const sz = self.pluginSize();
        const win = editor.Window.create(title, sz[0], sz[1]);
        self.window = win;
        self.attach(win.contentView()) catch |e| {
            self.closeEditor();
            return e;
        };
        win.show();
    }

    /// Docked (D54): the plugin's view inside `parent` (an NSView) at `r` (top-left origin).
    /// Resizable plugins are sized to `r`; fixed-size ones keep their size (see `takeResize`).
    pub fn openEditorInView(self: *Inst, parent: *anyopaque, r: T.Rect) !void {
        if (self.window != null or self.dock != null) return error.AlreadyOpen;
        const g = self.gui_ext orelse return error.NoEditor;
        if (!g.create(self.plugin, editor.clap_api, false)) return error.NoEditor;
        self.gui_created = true;
        const v = editor.View.create(parent, r);
        self.dock = v;
        self.attach(v.nsView()) catch |e| {
            self.closeEditor();
            return e;
        };
        _ = self.setEditorSize(@intFromFloat(@max(1, r.w)), @intFromFloat(@max(1, r.h)));
    }

    /// Host-initiated resize (docked area or floating window). Returns the size the plugin took.
    pub fn setEditorSize(self: *Inst, w_in: u32, h_in: u32) [2]u32 {
        const g = self.gui_ext orelse return .{ w_in, h_in };
        var w = w_in;
        var h = h_in;
        if (g.can_resize(self.plugin)) {
            _ = g.adjust_size(self.plugin, &w, &h);
            _ = g.set_size(self.plugin, w, h);
        }
        const sz = self.pluginSize();
        if (self.dock) |v| v.setSize(@floatFromInt(sz[0]), @floatFromInt(sz[1]));
        if (self.window) |win| win.setContentSize(sz[0], sz[1]);
        return sz;
    }

    /// Docked: move/resize the area.
    pub fn setEditorRect(self: *Inst, r: T.Rect) [2]u32 {
        if (self.dock) |v| v.setRect(r);
        return self.setEditorSize(@intFromFloat(@max(1, r.w)), @intFromFloat(@max(1, r.h)));
    }

    fn pluginResize(self: *Inst, w: u32, h: u32) void {
        if (self.window) |win| win.setContentSize(w, h);
        if (self.dock) |v| v.setSize(@floatFromInt(w), @floatFromInt(h));
        self.resize_req.store((@as(u64, w) << 32) | h, .release);
    }

    /// A size the plugin asked for since the last call (already applied to our view/window).
    pub fn takeResize(self: *Inst) ?[2]u32 {
        const v = self.resize_req.swap(0, .acq_rel);
        if (v == 0) return null;
        return .{ @intCast(v >> 32), @intCast(v & 0xffff_ffff) };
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
        if (self.dock) |v| v.destroy();
        self.window = null;
        self.dock = null;
    }
};
