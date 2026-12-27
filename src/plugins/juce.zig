//! VST3 + AU through libtdaw_pluginhost.dylib (C ABI over JUCE 9 headless, shim/), loaded with
//! dlopen at runtime: `zig build` never needs JUCE, and a missing dylib only makes VST3/AU
//! report error.FormatUnavailable. Must be used from the main thread (JUCE MessageManager),
//! except `process` / `paramSetRt`.
const std = @import("std");
const sys = @import("sys.zig");
const paths = @import("paths.zig");

pub const FORMAT_VST3: c_int = 1;
pub const FORMAT_AU: c_int = 2;
pub const ABI_VERSION = 3;

pub const Desc = extern struct {
    name: [128]u8 = @splat(0),
    vendor: [128]u8 = @splat(0),
    version: [64]u8 = @splat(0),
    category: [128]u8 = @splat(0),
    format: [16]u8 = @splat(0),
    file_or_id: [1024]u8 = @splat(0),
    uid: i32 = 0,
    is_instrument: i32 = 0,
    num_inputs: i32 = 0,
    num_outputs: i32 = 0,
    format_uid: [64]u8 = @splat(0),
};

pub const ParamInfo = extern struct {
    name: [128]u8,
    label: [32]u8,
    default_normalized: f32,
    num_steps: i32,
    automatable: i32,
    id: u32,
    plain_min: f32,
    plain_max: f32,
};

pub const MidiEvent = extern struct { frame: i32, bytes: [3]u8, size: u8 };
pub const ParamEv = extern struct { frame: i32, index: i32, normalized: f32 };
pub const TouchCb = *const fn (ctx: ?*anyopaque, index: i32, normalized: f32, phase: i32) callconv(.c) void;

pub const HostH = opaque {};
pub const PluginH = opaque {};
pub const ChangeCb = *const fn (ctx: ?*anyopaque, p: ?*PluginH, kind: i32) callconv(.c) void;

/// Function table resolved from the dylib by field name.
pub const Api = struct {
    tdaw_abi_version: *const fn () callconv(.c) i32,
    tdaw_host_create: *const fn () callconv(.c) ?*HostH,
    tdaw_host_destroy: *const fn (*HostH) callconv(.c) void,
    tdaw_host_pump: *const fn (*HostH, i32) callconv(.c) void,
    tdaw_scan: *const fn (*HostH, c_int, [*:0]const u8, [*]Desc, i32) callconv(.c) i32,
    tdaw_list: *const fn (*HostH, c_int, ?[*]u8, i32) callconv(.c) i32,
    tdaw_find_au: *const fn (*HostH, [*:0]const u8, [*:0]const u8, [*:0]const u8, *Desc) callconv(.c) i32,
    tdaw_plugin_create: *const fn (*HostH, *const Desc, f64, i32, [*]u8, i32) callconv(.c) ?*PluginH,
    tdaw_plugin_destroy: *const fn (*PluginH) callconv(.c) void,
    tdaw_plugin_set_change_callback: *const fn (*PluginH, ?ChangeCb, ?*anyopaque) callconv(.c) void,
    tdaw_plugin_prepare: *const fn (*PluginH, f64, i32, i32, i32, i32) callconv(.c) i32,
    tdaw_plugin_release: *const fn (*PluginH) callconv(.c) void,
    tdaw_plugin_num_inputs: *const fn (*PluginH) callconv(.c) i32,
    tdaw_plugin_num_outputs: *const fn (*PluginH) callconv(.c) i32,
    tdaw_plugin_latency_samples: *const fn (*PluginH) callconv(.c) i32,
    tdaw_plugin_tail_seconds: *const fn (*PluginH) callconv(.c) f64,
    tdaw_plugin_process: *const fn (*PluginH, [*]const [*]f32, i32, i32, ?[*]const MidiEvent, i32) callconv(.c) void,
    tdaw_plugin_process_events: *const fn (*PluginH, [*]const [*]f32, i32, i32, ?[*]const MidiEvent, i32, ?[*]const ParamEv, i32) callconv(.c) void,
    tdaw_plugin_set_touch_callback: *const fn (*PluginH, ?TouchCb, ?*anyopaque) callconv(.c) void,
    tdaw_plugin_param_gesture: *const fn (*PluginH, i32, f32) callconv(.c) void,
    tdaw_plugin_param_text: *const fn (*PluginH, i32, f32, [*]u8, i32) callconv(.c) i32,
    tdaw_plugin_param_from_text: *const fn (*PluginH, i32, [*:0]const u8, *f32) callconv(.c) i32,
    tdaw_editor_set_size: *const fn (*PluginH, i32, i32, *i32, *i32) callconv(.c) i32,
    tdaw_editor_take_resize: *const fn (*PluginH, *i32, *i32) callconv(.c) i32,
    tdaw_plugin_param_get_rt: *const fn (*PluginH, i32) callconv(.c) f32,
    tdaw_plugin_param_set_rt: *const fn (*PluginH, i32, f32) callconv(.c) void,
    tdaw_plugin_num_params: *const fn (*PluginH) callconv(.c) i32,
    tdaw_plugin_param_info: *const fn (*PluginH, i32, *ParamInfo) callconv(.c) i32,
    tdaw_plugin_get_state: *const fn (*PluginH, ?[*]u8, i32) callconv(.c) i32,
    tdaw_plugin_set_state: *const fn (*PluginH, [*]const u8, i32) callconv(.c) i32,
    tdaw_plugin_has_editor: *const fn (*PluginH) callconv(.c) i32,
    tdaw_editor_open: *const fn (*PluginH, ?*anyopaque, *i32, *i32) callconv(.c) i32,
    tdaw_editor_close: *const fn (*PluginH) callconv(.c) void,
};

var api_storage: Api = undefined;
var api_state: enum { untried, ok, missing } = .untried;
var host_h: ?*HostH = null;

/// The shim, loaded on first use (main thread). null if the dylib is absent or the ABI differs.
pub fn api() ?*const Api {
    switch (api_state) {
        .ok => return &api_storage,
        .missing => return null,
        .untried => {},
    }
    api_state = .missing;
    var buf: [2048]u8 = undefined;
    const path = paths.shimLib(&buf) orelse return null;
    const lib = sys.dlopen(path.ptr, sys.RTLD_NOW | sys.RTLD_LOCAL) orelse return null;
    inline for (@typeInfo(Api).@"struct".fields) |f| {
        const sym = sys.dlsym(lib, f.name ++ "") orelse return null;
        @field(api_storage, f.name) = @ptrCast(@alignCast(sym));
    }
    if (api_storage.tdaw_abi_version() != ABI_VERSION) return null;
    api_state = .ok;
    return &api_storage;
}

/// The process-wide JUCE host (creates JUCE's MessageManager on the calling = main thread).
pub fn host() ?*HostH {
    if (host_h) |h| return h;
    const a = api() orelse return null;
    host_h = a.tdaw_host_create();
    return host_h;
}

/// Runs JUCE's message loop for up to `ms` and delivers change callbacks (main thread).
pub fn pump(ms: i32) void {
    const a = api() orelse return;
    if (host_h) |h| a.tdaw_host_pump(h, ms);
}

pub fn zstr(b: []const u8) []const u8 {
    return std.mem.sliceTo(b, 0);
}

/// "AudioUnit:Effects/aufx,dely,appl" → "aufx:dely:appl"
pub fn auUid(identifier: []const u8, out: []u8) []const u8 {
    const tail = if (std.mem.lastIndexOfScalar(u8, identifier, '/')) |i| identifier[i + 1 ..] else identifier;
    const n = @min(out.len, tail.len);
    for (tail[0..n], 0..) |ch, i| out[i] = if (ch == ',') ':' else ch;
    return out[0..n];
}

// ------------------------------------------------------------------ instance
const T = @import("types.zig");
const editor = @import("editor.zig");

pub const max_events = 1024;

/// The state through `get`, asked once for the size and then for the bytes. A state holding a time
/// stamp or a counter (compressed, say: ShaperBox 3) comes out a little longer or shorter each time,
/// so the buffer has slack and a miss asks again.
pub fn readState(gpa: std.mem.Allocator, get: *const fn (*PluginH, ?[*]u8, i32) callconv(.c) i32, p: *PluginH) ![]u8 {
    for (0..8) |_| {
        const n = get(p, null, 0);
        if (n < 0) return error.StateFailed;
        const cap: i32 = n +| @divTrunc(n, 8) +| 4096;
        const buf = try gpa.alloc(u8, @intCast(cap));
        const got = get(p, buf.ptr, cap);
        if (got >= 0 and got <= cap) {
            errdefer gpa.free(buf);
            return try gpa.realloc(buf, @intCast(got));
        }
        gpa.free(buf);
    }
    return error.StateFailed;
}

pub const Inst = struct {
    gpa: std.mem.Allocator,
    a: *const Api,
    p: *PluginH,
    n_in: u32,
    n_out: u32,
    nch: u32,
    max_block: u32,
    bufs: []f32,
    ptrs: [][*]f32,
    /// Sorted by id (→ shim index); audio thread reads only.
    slots: []T.ParamSlot,
    /// By shim index.
    idx_to_id: []u32,
    /// Base (automation / host / editor) value per index, normalised f32 bits; any thread.
    base: []std.atomic.Value(u32),
    /// Modulation offset per index (audio thread only).
    mod: []f32,
    /// Last value the host sent per index (f32 bits): edits that echo it back are not touches.
    host_val: []std.atomic.Value(u32),
    touches: *T.TouchQueue,
    ev: [max_events]ParamEv = undefined,
    /// M4: timed MIDI for this block (notes from clips, live input).
    midi: [max_events]MidiEvent = undefined,
    latency_changed: std.atomic.Value(bool) = .init(false),
    window: ?editor.Window = null,
    dock: ?editor.View = null,
    resize_req: std.atomic.Value(u64) = .init(0),

    fn onChange(ctx: ?*anyopaque, _: ?*PluginH, kind: i32) callconv(.c) void {
        const self: *Inst = @ptrCast(@alignCast(ctx.?));
        if (kind == 1) self.latency_changed.store(true, .release);
    }

    /// Plugin-side edits (editor knob, automation from the plugin's own UI). Any thread.
    fn onTouch(ctx: ?*anyopaque, index: i32, v: f32, phase: i32) callconv(.c) void {
        const self: *Inst = @ptrCast(@alignCast(ctx.?));
        if (index < 0 or index >= self.idx_to_id.len) return;
        const i: usize = @intCast(index);
        if (phase == 1) {
            const hv: f32 = @bitCast(self.host_val[i].load(.acquire));
            if (@abs(hv - v) < 1e-6) return; // our own set, echoed back (AU notifies async)
            self.base[i].store(@bitCast(v), .release);
        }
        _ = self.touches.push(.{ .param = self.idx_to_id[i], .value = v, .phase = @enumFromInt(@as(u8, @intCast(std.math.clamp(phase, 0, 2)))) });
    }

    pub fn create(gpa: std.mem.Allocator, info: T.Info, sr: f64, max_block: u32, offline: bool, touches: *T.TouchQueue) !*Inst {
        const a = api() orelse return error.FormatUnavailable;
        const h = host() orelse return error.FormatUnavailable;
        var desc: Desc = .{};
        if (info.format == .au and info.path.len == 0) {
            // "type:subtype:manu" only (no catalog): ask JUCE for the component.
            var it = std.mem.splitScalar(u8, info.uid, ':');
            var codes: [3][8]u8 = undefined;
            for (&codes) |*c| sys.copyZ(c, it.next() orelse "");
            if (a.tdaw_find_au(h, @ptrCast(&codes[0]), @ptrCast(&codes[1]), @ptrCast(&codes[2]), &desc) <= 0) return error.NotFound;
        } else {
            var descs: [16]Desc = undefined;
            var pz: [1024]u8 = undefined;
            sys.copyZ(&pz, info.path);
            const fmt = if (info.format == .vst3) FORMAT_VST3 else FORMAT_AU;
            const n = a.tdaw_scan(h, fmt, @ptrCast(&pz), &descs, descs.len);
            if (n <= 0) return error.NotFound;
            // AU, or a VST3 listed from Info.plist only ("bundle:<id>", quiet scan): the first class
            var pick: ?usize = if (info.format == .au or std.mem.startsWith(u8, info.uid, "bundle:")) 0 else null;
            for (descs[0..@intCast(n)], 0..) |*d, i| if (std.mem.eql(u8, zstr(&d.format_uid), info.uid)) {
                pick = i;
            };
            desc = descs[pick orelse return error.NotFound];
        }
        var err: [256]u8 = @splat(0);
        const p = a.tdaw_plugin_create(h, &desc, sr, @intCast(max_block), &err, err.len) orelse {
            std.log.scoped(.plugins).warn("load {s}: {s}", .{ info.name, zstr(&err) });
            return error.LoadFailed;
        };
        errdefer a.tdaw_plugin_destroy(p);
        _ = a.tdaw_plugin_prepare(p, sr, @intCast(max_block), 0, 0, @intFromBool(offline));
        const self = try gpa.create(Inst);
        errdefer gpa.destroy(self);
        const n_in: u32 = @intCast(@max(0, a.tdaw_plugin_num_inputs(p)));
        const n_out: u32 = @intCast(@max(0, a.tdaw_plugin_num_outputs(p)));
        const nch = @max(1, @max(n_in, n_out));
        const np: usize = @intCast(@max(0, a.tdaw_plugin_num_params(p)));
        self.* = .{ .gpa = gpa, .a = a, .p = p, .n_in = n_in, .n_out = n_out, .nch = nch, .max_block = max_block, .bufs = &.{}, .ptrs = &.{}, .slots = &.{}, .idx_to_id = &.{}, .base = &.{}, .mod = &.{}, .host_val = &.{}, .touches = touches };
        errdefer self.freeArrays();
        self.bufs = try gpa.alloc(f32, @as(usize, nch) * max_block);
        @memset(self.bufs, 0);
        self.ptrs = try gpa.alloc([*]f32, nch);
        for (self.ptrs, 0..) |*q, c| q.* = self.bufs[c * max_block ..].ptr;
        self.slots = try gpa.alloc(T.ParamSlot, np);
        self.idx_to_id = try gpa.alloc(u32, np);
        self.base = try gpa.alloc(std.atomic.Value(u32), np);
        self.mod = try gpa.alloc(f32, np);
        self.host_val = try gpa.alloc(std.atomic.Value(u32), np);
        for (0..np) |i| {
            var pi: ParamInfo = undefined;
            var id: u32 = @intCast(i);
            var steps: i32 = 0;
            if (a.tdaw_plugin_param_info(p, @intCast(i), &pi) == 0) {
                id = pi.id;
                steps = pi.num_steps;
            }
            self.slots[i] = .{ .id = id, .index = @intCast(i), .stepped = steps > 1 and steps < 0x7fffffff };
            self.idx_to_id[i] = id;
            const v = a.tdaw_plugin_param_get_rt(p, @intCast(i));
            self.base[i] = .init(@bitCast(v));
            self.host_val[i] = .init(@bitCast(@as(f32, -1)));
            self.mod[i] = 0;
        }
        T.sortSlots(self.slots);
        a.tdaw_plugin_set_change_callback(p, onChange, self);
        a.tdaw_plugin_set_touch_callback(p, onTouch, self);
        return self;
    }

    fn freeArrays(self: *Inst) void {
        self.gpa.free(self.bufs);
        self.gpa.free(self.ptrs);
        self.gpa.free(self.slots);
        self.gpa.free(self.idx_to_id);
        self.gpa.free(self.base);
        self.gpa.free(self.mod);
        self.gpa.free(self.host_val);
    }

    pub fn destroy(self: *Inst) void {
        self.closeEditor();
        self.a.tdaw_plugin_set_touch_callback(self.p, null, null);
        self.a.tdaw_plugin_destroy(self.p);
        self.freeArrays();
        self.gpa.destroy(self);
    }

    pub fn inputs(self: *Inst) [][*]f32 {
        return self.ptrs[0..self.n_in];
    }
    pub fn outputs(self: *Inst) [][*]f32 {
        return self.ptrs[0..self.n_out];
    }

    fn indexOf(self: *const Inst, id: u32) ?usize {
        const si = T.findSlot(self.slots, id) orelse return null;
        return @intCast(self.slots[si].index);
    }

    fn emit(self: *Inst, n: *usize, frame: u32, idx: usize) void {
        if (n.* >= max_events) return;
        const b: f32 = @bitCast(self.base[idx].load(.monotonic));
        const v = std.math.clamp(b + self.mod[idx], 0, 1);
        self.host_val[idx].store(@bitCast(v), .release);
        self.ev[n.*] = .{ .frame = @intCast(frame), .index = @intCast(idx), .normalized = v };
        n.* += 1;
    }

    /// Audio thread, in place over `ptrs` (inputs then outputs share channels). Automation and
    /// modulation (base + offset, D52) become timed parameter events; the shim splits the block.
    pub fn run(self: *Inst, frames: u32, q: *T.ParamQueue, pev: []const T.ParamEvent, mev: []const T.ModEvent, nev: []const T.NoteEvent, base_off: u32) void {
        var n: usize = 0;
        while (q.pop()) |it| if (self.indexOf(it.id)) |idx| {
            self.base[idx].store(@bitCast(@as(f32, @floatCast(it.value))), .monotonic);
            self.emit(&n, 0, idx);
        };
        var a: usize = 0;
        var b: usize = 0;
        while (a < pev.len or b < mev.len) {
            const take_param = b >= mev.len or (a < pev.len and pev[a].offset <= mev[b].offset);
            if (take_param) {
                const e = pev[a];
                a += 1;
                const idx = self.indexOf(e.param) orelse continue;
                self.base[idx].store(@bitCast(e.value), .monotonic);
                self.emit(&n, @min(e.offset -| base_off, frames - 1), idx);
            } else {
                const e = mev[b];
                b += 1;
                const idx = self.indexOf(e.param) orelse continue;
                if (self.mod[idx] == e.amount) continue;
                self.mod[idx] = e.amount;
                self.emit(&n, @min(e.offset -| base_off, frames - 1), idx);
            }
        }
        for (self.ptrs[self.n_in..]) |c| @memset(c[0..frames], 0);
        var nm: usize = 0;
        var last_on: ?usize = null;
        for (nev) |e| {
            if (nm >= self.midi.len) break;
            var mb: [3]u8 = undefined;
            const len = T.toMidi(e, &mb);
            if (len == 0) continue;
            const ev: MidiEvent = .{ .frame = @intCast(@min(e.offset -| base_off, frames - 1)), .bytes = mb, .size = len };
            if (e.kind == .expr and last_on != null and self.midi[last_on.?].frame == ev.frame and (self.midi[last_on.?].bytes[0] & 0x0F) == (mb[0] & 0x0F)) {
                // MPE: a note's expression goes out before its note-on (on its member channel)
                const at = last_on.?;
                std.mem.copyBackwards(MidiEvent, self.midi[at + 1 .. nm + 1], self.midi[at..nm]);
                self.midi[at] = ev;
                last_on = at + 1;
            } else {
                self.midi[nm] = ev;
                last_on = if (e.kind == .on) nm else null;
            }
            nm += 1;
        }
        self.a.tdaw_plugin_process_events(self.p, self.ptrs.ptr, @intCast(self.nch), @intCast(frames), if (nm > 0) &self.midi else null, @intCast(nm), &self.ev, @intCast(n));
    }

    pub fn latency(self: *Inst) u32 {
        return @intCast(@max(0, self.a.tdaw_plugin_latency_samples(self.p)));
    }

    pub fn idle(self: *Inst) bool {
        pump(0);
        if (self.window) |w| if (!w.isVisible()) self.closeEditor();
        var w: i32 = 0;
        var h: i32 = 0;
        if ((self.window != null or self.dock != null) and self.a.tdaw_editor_take_resize(self.p, &w, &h) != 0 and w > 0 and h > 0) {
            if (self.window) |win| win.setContentSize(@intCast(w), @intCast(h));
            if (self.dock) |v| v.setSize(@floatFromInt(w), @floatFromInt(h));
            self.resize_req.store((@as(u64, @intCast(w)) << 32) | @as(u64, @intCast(h)), .release);
        }
        return self.latency_changed.swap(false, .acq_rel);
    }

    pub fn params(self: *Inst, arena: std.mem.Allocator) ![]T.Param {
        const n: usize = @intCast(@max(0, self.a.tdaw_plugin_num_params(self.p)));
        var out: std.ArrayList(T.Param) = .empty;
        for (0..n) |i| {
            var pi: ParamInfo = undefined;
            if (self.a.tdaw_plugin_param_info(self.p, @intCast(i), &pi) != 0) continue;
            const steps: u32 = if (pi.num_steps > 1 and pi.num_steps < 0x7fffffff) @intCast(pi.num_steps - 1) else 0;
            try out.append(arena, .{
                .id = pi.id,
                .name = try arena.dupe(u8, zstr(&pi.name)),
                .default = pi.default_normalized,
                .value = self.a.tdaw_plugin_param_get_rt(self.p, @intCast(i)),
                .steps = steps,
                .automatable = pi.automatable != 0,
                .plain_min = pi.plain_min,
                .plain_max = pi.plain_max,
                .units = try arena.dupe(u8, zstr(&pi.label)),
            });
        }
        return out.toOwnedSlice(arena);
    }

    /// Main thread, no audio running (plugharvest / plugspec): set one parameter now, through
    /// the plug-in's public parameter API (JUCE `setValue` → VST3 `setParamNormalized` / AU
    /// `AudioUnitSetParameter`).
    pub fn setParamNow(self: *Inst, id: u32, norm: f64) bool {
        const idx = self.indexOf(id) orelse return false;
        const f: f32 = @floatCast(std.math.clamp(norm, 0, 1));
        self.host_val[idx].store(@bitCast(f), .release);
        self.a.tdaw_plugin_param_set_rt(self.p, @intCast(idx), f);
        self.base[idx].store(@bitCast(f), .release);
        return true;
    }

    /// Main thread: one parameter's current normalised value.
    pub fn getParamNow(self: *Inst, id: u32) ?f64 {
        const idx = self.indexOf(id) orelse return null;
        return self.a.tdaw_plugin_param_get_rt(self.p, @intCast(idx));
    }

    pub fn valueToText(self: *Inst, id: u32, norm: f64, buf: []u8) ?[]const u8 {
        const idx = self.indexOf(id) orelse return null;
        if (buf.len < 2) return null;
        if (self.a.tdaw_plugin_param_text(self.p, @intCast(idx), @floatCast(norm), buf.ptr, @intCast(buf.len)) != 0) return null;
        return zstr(buf);
    }

    pub fn textToValue(self: *Inst, id: u32, text: []const u8) ?f64 {
        const idx = self.indexOf(id) orelse return null;
        var z: [256]u8 = undefined;
        sys.copyZ(&z, text);
        var v: f32 = 0;
        if (self.a.tdaw_plugin_param_from_text(self.p, @intCast(idx), @ptrCast(&z), &v) != 0) return null;
        return v;
    }

    /// Test hook: an edit through the same listener path a plugin editor uses.
    pub fn simulateEditorEdit(self: *Inst, id: u32, norm: f32) void {
        const idx = self.indexOf(id) orelse return;
        self.a.tdaw_plugin_param_gesture(self.p, @intCast(idx), norm);
    }

    pub fn getState(self: *Inst, gpa: std.mem.Allocator) ![]u8 {
        return readState(gpa, self.a.tdaw_plugin_get_state, self.p);
    }

    pub fn setState(self: *Inst, data: []const u8) !void {
        const empty = [_]u8{0};
        const ptr: [*]const u8 = if (data.len > 0) data.ptr else &empty;
        if (self.a.tdaw_plugin_set_state(self.p, ptr, @intCast(data.len)) != 0) return error.StateFailed;
        for (self.base, 0..) |*b, i| b.store(@bitCast(self.a.tdaw_plugin_param_get_rt(self.p, @intCast(i))), .release);
    }

    // ---- editor (main thread)

    pub fn hasEditor(self: *Inst) bool {
        return self.a.tdaw_plugin_has_editor(self.p) != 0;
    }

    pub fn openEditor(self: *Inst, title: []const u8) !void {
        if (self.window != null or self.dock != null) return;
        if (!self.hasEditor()) return error.NoEditor;
        const win = editor.Window.create(title, 400, 300);
        var w: i32 = 0;
        var h: i32 = 0;
        if (self.a.tdaw_editor_open(self.p, win.contentView(), &w, &h) != 0) {
            win.destroy();
            return error.NoEditor;
        }
        win.setContentSize(@intCast(@max(w, 50)), @intCast(@max(h, 50)));
        win.show();
        self.window = win;
    }

    pub fn openEditorInView(self: *Inst, parent: *anyopaque, r: T.Rect) !void {
        if (self.window != null or self.dock != null) return error.AlreadyOpen;
        if (!self.hasEditor()) return error.NoEditor;
        const v = editor.View.create(parent, r);
        var w: i32 = 0;
        var h: i32 = 0;
        if (self.a.tdaw_editor_open(self.p, v.nsView(), &w, &h) != 0) {
            v.destroy();
            return error.NoEditor;
        }
        self.dock = v;
        _ = self.setEditorSize(@intFromFloat(@max(1, r.w)), @intFromFloat(@max(1, r.h)));
    }

    pub fn setEditorSize(self: *Inst, w: u32, h: u32) [2]u32 {
        var ow: i32 = @intCast(w);
        var oh: i32 = @intCast(h);
        _ = self.a.tdaw_editor_set_size(self.p, @intCast(w), @intCast(h), &ow, &oh);
        const sz = [2]u32{ @intCast(@max(1, ow)), @intCast(@max(1, oh)) };
        if (self.dock) |v| v.setSize(@floatFromInt(sz[0]), @floatFromInt(sz[1]));
        if (self.window) |win| win.setContentSize(sz[0], sz[1]);
        return sz;
    }

    pub fn setEditorRect(self: *Inst, r: T.Rect) [2]u32 {
        if (self.dock) |v| v.setRect(r);
        return self.setEditorSize(@intFromFloat(@max(1, r.w)), @intFromFloat(@max(1, r.h)));
    }

    pub fn takeResize(self: *Inst) ?[2]u32 {
        const v = self.resize_req.swap(0, .acq_rel);
        if (v == 0) return null;
        return .{ @intCast(v >> 32), @intCast(v & 0xffff_ffff) };
    }

    pub fn closeEditor(self: *Inst) void {
        if (self.window != null or self.dock != null) self.a.tdaw_editor_close(self.p);
        if (self.window) |w| w.destroy();
        if (self.dock) |v| v.destroy();
        self.window = null;
        self.dock = null;
    }
};
