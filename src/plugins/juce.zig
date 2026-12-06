//! VST3 + AU through libtdaw_pluginhost.dylib (C ABI over JUCE 9 headless, shim/), loaded with
//! dlopen at runtime: `zig build` never needs JUCE, and a missing dylib only makes VST3/AU
//! report error.FormatUnavailable. Must be used from the main thread (JUCE MessageManager),
//! except `process` / `paramSetRt`.
const std = @import("std");
const sys = @import("sys.zig");
const paths = @import("paths.zig");

pub const FORMAT_VST3: c_int = 1;
pub const FORMAT_AU: c_int = 2;
pub const ABI_VERSION = 2;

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
};

pub const MidiEvent = extern struct { frame: i32, bytes: [3]u8, size: u8 };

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
    /// (param id, shim index) sorted by id, for the audio thread's lookups.
    ids: []IdIdx,
    latency_changed: std.atomic.Value(bool) = .init(false),
    window: ?editor.Window = null,

    const IdIdx = struct { id: u32, idx: i32 };

    fn onChange(ctx: ?*anyopaque, _: ?*PluginH, kind: i32) callconv(.c) void {
        const self: *Inst = @ptrCast(@alignCast(ctx.?));
        if (kind == 1) self.latency_changed.store(true, .release);
    }

    pub fn create(gpa: std.mem.Allocator, info: T.Info, sr: f64, max_block: u32, offline: bool) !*Inst {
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
            var pick: ?usize = if (info.format == .au) 0 else null;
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
        self.* = .{ .gpa = gpa, .a = a, .p = p, .n_in = n_in, .n_out = n_out, .nch = nch, .max_block = max_block, .bufs = &.{}, .ptrs = &.{}, .ids = &.{} };
        self.bufs = try gpa.alloc(f32, @as(usize, nch) * max_block);
        @memset(self.bufs, 0);
        self.ptrs = try gpa.alloc([*]f32, nch);
        for (self.ptrs, 0..) |*q, c| q.* = self.bufs[c * max_block ..].ptr;
        const np: usize = @intCast(@max(0, a.tdaw_plugin_num_params(p)));
        self.ids = try gpa.alloc(IdIdx, np);
        for (self.ids, 0..) |*x, i| {
            var pi: ParamInfo = undefined;
            x.* = .{ .id = @intCast(i), .idx = @intCast(i) };
            if (a.tdaw_plugin_param_info(p, @intCast(i), &pi) == 0) x.id = pi.id;
        }
        std.mem.sort(IdIdx, self.ids, {}, struct {
            fn lt(_: void, l: IdIdx, r: IdIdx) bool {
                return l.id < r.id;
            }
        }.lt);
        a.tdaw_plugin_set_change_callback(p, onChange, self);
        return self;
    }

    pub fn destroy(self: *Inst) void {
        self.closeEditor();
        self.a.tdaw_plugin_destroy(self.p);
        self.gpa.free(self.bufs);
        self.gpa.free(self.ptrs);
        self.gpa.free(self.ids);
        self.gpa.destroy(self);
    }

    pub fn inputs(self: *Inst) [][*]f32 {
        return self.ptrs[0..self.n_in];
    }
    pub fn outputs(self: *Inst) [][*]f32 {
        return self.ptrs[0..self.n_out];
    }

    fn indexOf(self: *const Inst, id: u32) ?i32 {
        var lo: usize = 0;
        var hi: usize = self.ids.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (self.ids[mid].id == id) return self.ids[mid].idx;
            if (self.ids[mid].id < id) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// Audio thread, in place over `ptrs` (inputs then outputs share channels).
    pub fn run(self: *Inst, frames: u32, q: *T.ParamQueue) void {
        while (q.pop()) |it| if (self.indexOf(it.id)) |idx| self.a.tdaw_plugin_param_set_rt(self.p, idx, @floatCast(it.value));
        // channels beyond the inputs (extra output channels) start silent
        for (self.ptrs[self.n_in..]) |c| @memset(c[0..frames], 0);
        self.a.tdaw_plugin_process(self.p, self.ptrs.ptr, @intCast(self.nch), @intCast(frames), null, 0);
    }

    pub fn latency(self: *Inst) u32 {
        return @intCast(@max(0, self.a.tdaw_plugin_latency_samples(self.p)));
    }

    pub fn idle(self: *Inst) bool {
        pump(0);
        if (self.window) |w| if (!w.isVisible()) self.closeEditor();
        return self.latency_changed.swap(false, .acq_rel);
    }

    pub fn params(self: *Inst, arena: std.mem.Allocator) ![]T.Param {
        const n: usize = @intCast(@max(0, self.a.tdaw_plugin_num_params(self.p)));
        var out: std.ArrayList(T.Param) = .empty;
        for (0..n) |i| {
            var pi: ParamInfo = undefined;
            if (self.a.tdaw_plugin_param_info(self.p, @intCast(i), &pi) != 0) continue;
            const steps: u32 = if (pi.num_steps > 0 and pi.num_steps < 0x7fffffff) @intCast(pi.num_steps - 1) else 0;
            try out.append(arena, .{
                .id = pi.id,
                .name = try arena.dupe(u8, zstr(&pi.name)),
                .default = pi.default_normalized,
                .value = self.a.tdaw_plugin_param_get_rt(self.p, @intCast(i)),
                .steps = steps,
            });
        }
        return out.toOwnedSlice(arena);
    }

    pub fn getState(self: *Inst, gpa: std.mem.Allocator) ![]u8 {
        const n = self.a.tdaw_plugin_get_state(self.p, null, 0);
        if (n < 0) return error.StateFailed;
        const buf = try gpa.alloc(u8, @intCast(n));
        errdefer gpa.free(buf);
        if (n > 0 and self.a.tdaw_plugin_get_state(self.p, buf.ptr, n) != n) return error.StateFailed;
        return buf;
    }

    pub fn setState(self: *Inst, data: []const u8) !void {
        const empty = [_]u8{0};
        const ptr: [*]const u8 = if (data.len > 0) data.ptr else &empty;
        if (self.a.tdaw_plugin_set_state(self.p, ptr, @intCast(data.len)) != 0) return error.StateFailed;
    }

    pub fn hasEditor(self: *Inst) bool {
        return self.a.tdaw_plugin_has_editor(self.p) != 0;
    }

    pub fn openEditor(self: *Inst, title: []const u8) !void {
        if (self.window != null) return;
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

    pub fn closeEditor(self: *Inst) void {
        if (self.window) |w| {
            self.a.tdaw_editor_close(self.p);
            w.destroy();
        }
        self.window = null;
    }
};
