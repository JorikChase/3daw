//! Minimal native CLAP host in Zig. CLAP is a plain C ABI, so it needs no JUCE and no shim:
//! dlopen the bundle, call clap_entry, create the plugin through the factory.
//! SPDX-License-Identifier: AGPL-3.0-or-later
const std = @import("std");
const sys = @import("sys.zig");
const k = @import("clap_c"); // CLAP SDK types

pub const Error = error{ OpenFailed, NoEntry, InitFailed, NoFactory, NoPlugin, CreateFailed, ActivateFailed };

// ---------------------------------------------------------------- host side
var main_thread: sys.pthread_t = undefined;
threadlocal var is_audio_thread: bool = false;

/// Set by the plugin through clap_host_latency.changed(); the engine polls it on the main thread.
pub var latency_changed = std.atomic.Value(bool).init(false);
pub var restart_requested = std.atomic.Value(bool).init(false);

fn hostGetExtension(_: [*c]const k.clap_host_t, id: [*c]const u8) callconv(.c) ?*const anyopaque {
    const s = std.mem.span(id);
    if (std.mem.eql(u8, s, "clap.latency")) return &host_latency;
    if (std.mem.eql(u8, s, "clap.log")) return &host_log;
    if (std.mem.eql(u8, s, "clap.thread-check")) return &host_thread_check;
    if (std.mem.eql(u8, s, "clap.params")) return &host_params;
    return null;
}
fn hostRequestRestart(_: [*c]const k.clap_host_t) callconv(.c) void {
    restart_requested.store(true, .release);
}
fn hostNoop(_: [*c]const k.clap_host_t) callconv(.c) void {}

fn latencyChanged(_: [*c]const k.clap_host_t) callconv(.c) void {
    latency_changed.store(true, .release);
}
fn logFn(_: [*c]const k.clap_host_t, sev: k.clap_log_severity, msg: [*c]const u8) callconv(.c) void {
    if (sev >= k.CLAP_LOG_WARNING) std.debug.print("    [clap log {d}] {s}\n", .{ sev, msg });
}
fn isMain(_: [*c]const k.clap_host_t) callconv(.c) bool {
    return sys.pthread_self() == main_thread;
}
fn isAudio(_: [*c]const k.clap_host_t) callconv(.c) bool {
    return is_audio_thread;
}
fn paramsRescan(_: [*c]const k.clap_host_t, _: k.clap_param_rescan_flags) callconv(.c) void {}
fn paramsClear(_: [*c]const k.clap_host_t, _: k.clap_id, _: k.clap_param_clear_flags) callconv(.c) void {}

const host_latency = k.clap_host_latency_t{ .changed = latencyChanged };
const host_log = k.clap_host_log_t{ .log = logFn };
const host_thread_check = k.clap_host_thread_check_t{ .is_main_thread = isMain, .is_audio_thread = isAudio };
const host_params = k.clap_host_params_t{ .rescan = paramsRescan, .clear = paramsClear, .request_flush = hostNoop };

var host = k.clap_host_t{
    .clap_version = .{ .major = 1, .minor = 2, .revision = 10 },
    .host_data = null,
    .name = "3DAW R5 experiment",
    .vendor = "3DAW",
    .url = "https://github.com/JorikChase/3daw",
    .version = "0.0.1",
    .get_extension = hostGetExtension,
    .request_restart = hostRequestRestart,
    .request_process = hostNoop,
    .request_callback = hostNoop,
};

// empty input event list / discarding output event list
fn inSize(_: [*c]const k.clap_input_events_t) callconv(.c) u32 {
    return 0;
}
fn inGet(_: [*c]const k.clap_input_events_t, _: u32) callconv(.c) [*c]const k.clap_event_header_t {
    return null;
}
fn outPush(_: [*c]const k.clap_output_events_t, _: [*c]const k.clap_event_header_t) callconv(.c) bool {
    return true;
}
const in_events = k.clap_input_events_t{ .ctx = null, .size = inSize, .get = inGet };
const out_events = k.clap_output_events_t{ .ctx = null, .try_push = outPush };

// ---------------------------------------------------------------- plugin side
pub const Plugin = struct {
    lib: *anyopaque,
    entry: *const k.clap_plugin_entry_t,
    plugin: *const k.clap_plugin_t,
    name: [128]u8 = @splat(0),
    vendor: [128]u8 = @splat(0),
    version: [64]u8 = @splat(0),
    num_in: u32 = 2,
    num_out: u32 = 2,
    steady: i64 = 0,

    /// `bundle` is the .clap bundle path. Picks the first plugin in the factory whose
    /// descriptor id or name contains `want` (null = first plugin).
    pub fn load(bundle: [:0]const u8, want: ?[]const u8) Error!Plugin {
        main_thread = sys.pthread_self();
        // .clap on macOS is a bundle: Contents/MacOS/<single executable>
        var exe_buf: [2048]u8 = undefined;
        const exe = findBundleExe(bundle, &exe_buf) orelse return Error.OpenFailed;
        const lib = sys.dlopen(exe.ptr, sys.RTLD_LOCAL | sys.RTLD_NOW) orelse return Error.OpenFailed;
        const sym = sys.dlsym(lib, "clap_entry") orelse return Error.NoEntry;
        const entry: *const k.clap_plugin_entry_t = @ptrCast(@alignCast(sym));
        if (!entry.init.?(bundle.ptr)) return Error.InitFailed;
        const fac_raw = entry.get_factory.?(&k.CLAP_PLUGIN_FACTORY_ID) orelse return Error.NoFactory;
        const fac: *const k.clap_plugin_factory_t = @ptrCast(@alignCast(fac_raw));

        const n = fac.get_plugin_count.?(fac);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const d = fac.get_plugin_descriptor.?(fac, i);
            const id = std.mem.span(d.*.id);
            const nm = std.mem.span(d.*.name);
            if (want) |w| if (std.mem.indexOf(u8, id, w) == null and std.mem.indexOf(u8, nm, w) == null) continue;
            const p = fac.create_plugin.?(fac, &host, d.*.id) orelse return Error.CreateFailed;
            if (!p.*.init.?(p)) return Error.CreateFailed;
            var self = Plugin{ .lib = lib, .entry = entry, .plugin = p };
            copyZ(&self.name, nm);
            copyZ(&self.vendor, if (d.*.vendor) |v| std.mem.span(v) else "");
            copyZ(&self.version, if (d.*.version) |v| std.mem.span(v) else "");
            self.readPorts();
            return self;
        }
        return Error.NoPlugin;
    }

    fn ext(self: *const Plugin, comptime T: type, id: [*:0]const u8) ?*const T {
        const raw = self.plugin.get_extension.?(self.plugin, id) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    fn readPorts(self: *Plugin) void {
        const ap = self.ext(k.clap_plugin_audio_ports_t, "clap.audio-ports") orelse return;
        var info: k.clap_audio_port_info_t = undefined;
        if (ap.count.?(self.plugin, true) > 0 and ap.get.?(self.plugin, 0, true, &info)) self.num_in = info.channel_count;
        if (ap.count.?(self.plugin, false) > 0 and ap.get.?(self.plugin, 0, false, &info)) self.num_out = info.channel_count;
    }

    pub fn activate(self: *Plugin, sr: f64, max_block: u32) Error!void {
        if (!self.plugin.activate.?(self.plugin, sr, 1, max_block)) return Error.ActivateFailed;
    }

    pub fn latencySamples(self: *const Plugin) u32 {
        const l = self.ext(k.clap_plugin_latency_t, "clap.latency") orelse return 0;
        return l.get.?(self.plugin);
    }

    /// Size of the plugin's saved state (clap.state → our counting ostream); -1 if unsupported.
    pub fn stateSize(self: *const Plugin) i64 {
        const st = self.ext(k.clap_plugin_state_t, "clap.state") orelse return -1;
        var n: i64 = 0;
        const os = k.clap_ostream_t{ .ctx = &n, .write = countWrite };
        if (!st.save.?(self.plugin, &os)) return -1;
        return n;
    }

    pub fn tailSamples(self: *const Plugin) u32 {
        const t = self.ext(k.clap_plugin_tail_t, "clap.tail") orelse return 0;
        return t.get.?(self.plugin);
    }

    pub fn numParams(self: *const Plugin) u32 {
        const p = self.ext(k.clap_plugin_params_t, "clap.params") orelse return 0;
        return p.count.?(self.plugin);
    }

    pub fn startProcessing(self: *Plugin) void {
        is_audio_thread = true; // offline: our thread acts as the audio thread
        _ = self.plugin.start_processing.?(self.plugin);
    }

    pub fn stopProcessing(self: *Plugin) void {
        self.plugin.stop_processing.?(self.plugin);
        is_audio_thread = false;
    }

    /// Out-of-place, like CLAP itself. `in`/`out` are channel pointer arrays.
    pub fn process(self: *Plugin, in: [][*]f32, out: [][*]f32, frames: u32) k.clap_process_status {
        var ib = k.clap_audio_buffer_t{ .data32 = @ptrCast(in.ptr), .data64 = null, .channel_count = @intCast(in.len), .latency = 0, .constant_mask = 0 };
        var ob = k.clap_audio_buffer_t{ .data32 = @ptrCast(out.ptr), .data64 = null, .channel_count = @intCast(out.len), .latency = 0, .constant_mask = 0 };
        const pr = k.clap_process_t{
            .steady_time = self.steady,
            .frames_count = frames,
            .transport = null,
            .audio_inputs = &ib,
            .audio_outputs = &ob,
            .audio_inputs_count = 1,
            .audio_outputs_count = 1,
            .in_events = &in_events,
            .out_events = &out_events,
        };
        self.steady += frames;
        return self.plugin.process.?(self.plugin, &pr);
    }

    pub fn deinit(self: *Plugin) void {
        self.plugin.deactivate.?(self.plugin);
        self.plugin.destroy.?(self.plugin);
        self.entry.deinit.?();
        _ = sys.dlclose(self.lib);
    }
};

fn countWrite(os: [*c]const k.clap_ostream_t, _: ?*const anyopaque, size: u64) callconv(.c) i64 {
    const n: *i64 = @ptrCast(@alignCast(os.*.ctx));
    n.* += @intCast(size);
    return @intCast(size);
}

fn copyZ(dst: []u8, s: []const u8) void {
    const n = @min(dst.len - 1, s.len);
    @memcpy(dst[0..n], s[0..n]);
    dst[n] = 0;
}

fn findBundleExe(bundle: []const u8, buf: []u8) ?[:0]const u8 {
    var dir_buf: [2048]u8 = undefined;
    const dir = std.fmt.bufPrintZ(&dir_buf, "{s}/Contents/MacOS", .{bundle}) catch return null;
    const d = sys.opendir(dir.ptr) orelse return null;
    defer _ = sys.closedir(d);
    while (sys.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.*.d_name, 0);
        if (name.len == 0 or name[0] == '.') continue;
        return std.fmt.bufPrintZ(buf, "{s}/{s}", .{ dir, name }) catch null;
    }
    return null;
}
