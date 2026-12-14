//! `Host` (catalog + loading) and `Instance`, the one API the engine sees for VST3, AU, CLAP,
//! in process or sandboxed (D46).
//!
//! Threads: `process` and `setParam`'s consumer side are the audio thread (no alloc, no lock,
//! no syscalls in-process; sandboxed: a semaphore post at most). Everything else is the main
//! thread (JUCE's MessageManager and CLAP main-thread rules).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const clap = @import("clap.zig");
const juce = @import("juce.zig");
const sandbox = @import("sandbox.zig");
const editor = @import("editor.zig");
const scanner = @import("scanner.zig");
const paths = @import("paths.zig");
const sys = @import("sys.zig");

pub const LoadOptions = struct {
    /// Run in a `3daw-plughost` child process (D46).
    sandbox: bool = false,
    /// Offline render: plugins may use their non-realtime paths; a sandboxed instance waits for
    /// the child instead of dropping late blocks.
    offline: bool = false,
};

/// Who is running plugin code on this thread right now (crash breadcrumb, M3 gap 6).
pub const Marker = struct {
    format: T.Format,
    name: [128]u8 = @splat(0),
    uid: [256]u8 = @splat(0),

    pub fn nameSlice(m: *const Marker) []const u8 {
        return std.mem.sliceTo(&m.name, 0);
    }
    pub fn uidSlice(m: *const Marker) []const u8 {
        return std.mem.sliceTo(&m.uid, 0);
    }
};

threadlocal var current_marker: ?*const Marker = null;

/// The plugin whose code this thread is executing (in-process instances only; set around
/// process, state, params, editor and idle calls, cleared after). Readable from a crash signal
/// handler on the faulting thread: if it is non-null, that plugin crashed. Sandboxed plugins
/// never need it (their crash stays in the child).
pub fn lastPluginOnThread() ?*const Marker {
    return current_marker;
}

const Enter = struct {
    prev: ?*const Marker,
    fn begin(m: ?*const Marker) Enter {
        const e: Enter = .{ .prev = current_marker };
        if (m) |x| current_marker = x;
        return e;
    }
    fn end(e: Enter) void {
        current_marker = e.prev;
    }
};

pub const Instance = struct {
    gpa: std.mem.Allocator,
    backend: union(enum) { clap: *clap.Inst, juce: *juce.Inst, sandbox: *sandbox.Client },
    name: []u8,
    sample_rate: f64,
    max_block: u32,
    /// Main bus channel counts of the plugin (VST3/AU include sidechain channels in n_in).
    n_in: u32,
    n_out: u32,
    queue: T.ParamQueue = .{},
    touches: T.TouchQueue = .{},
    latency_cache: std.atomic.Value(u32) = .init(0),
    marker: Marker,
    /// D130 (main thread): the plug-in may hold settings its last saved / restored state does
    /// not: set by a parameter change from the host, a new state, its editor opening, an edit in
    /// its editor. The app clears it once the state is restored or saved; a plug-in nobody
    /// edited keeps the state file it was loaded from (its own re-serialisation, a save-time
    /// stamp say, is not a change).
    edited: bool = false,

    fn mark(self: *const Instance) ?*const Marker {
        return if (self.backend == .sandbox) null else &self.marker;
    }

    /// Audio thread, no timed events (= processEvents with none).
    pub fn process(self: *Instance, in: []const []const f32, out: []const []f32, frames: u32) void {
        self.processEvents(in, out, frames, .{});
    }

    /// Audio thread. `in`/`out` are caller-owned channel slices of at least `frames` samples.
    /// `ev.params` / `ev.mods` (sorted by offset, offsets < frames) are applied sample-accurately:
    /// CLAP gets PARAM_VALUE / PARAM_MOD events; VST3/AU get timed parameter changes (the shim
    /// splits the block at event offsets; a mod becomes base + amount, non-destructive).
    /// Missing plugin inputs are silent (a mono input feeds both channels of a stereo plugin);
    /// extra caller outputs get silence (a mono plugin output is copied to all of them).
    pub fn processEvents(self: *Instance, in: []const []const f32, out: []const []f32, frames: u32, ev: T.Events) void {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        var off: usize = 0;
        var pa: usize = 0;
        var ma: usize = 0;
        var na: usize = 0;
        while (off < frames) {
            const n: u32 = @intCast(@min(self.max_block, frames - off));
            const lim = off + n;
            var pb = pa;
            while (pb < ev.params.len and ev.params[pb].offset < lim) pb += 1;
            var mb = ma;
            while (mb < ev.mods.len and ev.mods[mb].offset < lim) mb += 1;
            var nb = na;
            while (nb < ev.notes.len and ev.notes[nb].offset < lim) nb += 1;
            const nev = ev.notes[na..nb];
            na = nb;
            const pev = ev.params[pa..pb];
            const mev = ev.mods[ma..mb];
            pa = pb;
            ma = mb;
            const ins = switch (self.backend) {
                inline else => |b| b.inputs(),
            };
            for (ins, 0..) |dst, c| {
                if (c < in.len) {
                    @memcpy(dst[0..n], in[c][off..][0..n]);
                } else if (in.len == 1 and c == 1) {
                    @memcpy(dst[0..n], in[0][off..][0..n]);
                } else @memset(dst[0..n], 0);
            }
            const base: u32 = @intCast(off);
            // the song time of this sub-block (D128; VST3/AU through the shim get none yet)
            const tr: ?T.Transport = if (ev.transport) |t| t.after(base, self.sample_rate) else null;
            const ok = switch (self.backend) {
                .clap => |b| blk: {
                    b.run(n, &self.queue, pev, mev, nev, base, tr);
                    break :blk true;
                },
                .juce => |b| blk: {
                    b.run(n, &self.queue, pev, mev, nev, base);
                    break :blk true;
                },
                .sandbox => |b| b.run(n, &self.queue, pev, mev, nev, base, tr),
            };
            const outs = switch (self.backend) {
                inline else => |b| b.outputs(),
            };
            for (out, 0..) |dst, c| {
                if (!ok or outs.len == 0) {
                    @memset(dst[off..][0..n], 0);
                } else if (c < outs.len) {
                    @memcpy(dst[off..][0..n], outs[c][0..n]);
                } else if (outs.len == 1) {
                    @memcpy(dst[off..][0..n], outs[0][0..n]);
                } else @memset(dst[off..][0..n], 0);
            }
            off += n;
        }
    }

    /// Reported latency in samples (PDC). Refreshed by `idle`; safe from any thread.
    pub fn latency(self: *const Instance) u32 {
        return self.latency_cache.load(.acquire);
    }

    /// Main thread, call regularly (each UI frame). Pumps JUCE/CLAP main-thread work (incl. CLAP
    /// params.flush while audio is idle) and editor windows. Returns true when the latency
    /// changed (the engine rebuilds its PDC). A CLAP restart (deactivate/activate) happens here:
    /// the engine must not be inside `process` for this instance (see `needsRestart`).
    pub fn idle(self: *Instance) bool {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        var changed = switch (self.backend) {
            .clap => |b| b.idle(&self.queue),
            .juce => |b| b.idle(),
            .sandbox => false,
        };
        const l = switch (self.backend) {
            inline else => |b| b.latency(),
        };
        if (l != self.latency_cache.load(.acquire)) changed = true;
        self.latency_cache.store(l, .release);
        return changed;
    }

    /// True when the next `idle` will deactivate/reactivate the plugin (CLAP restart or latency
    /// change): take the instance out of the audio graph first.
    pub fn needsRestart(self: *const Instance) bool {
        return switch (self.backend) {
            .clap => |b| b.restart_requested.load(.acquire) or b.latency_changed.load(.acquire),
            else => false,
        };
    }

    /// Queue a parameter change (main thread → audio thread, RT-safe, applied at the start of
    /// the next block; with no audio running, CLAP gets it through params.flush in `idle`).
    /// `value` is normalised 0..1. False if the queue is full.
    pub fn setParam(self: *Instance, id: u32, value: f64) bool {
        self.edited = true;
        return self.queue.push(id, std.math.clamp(value, 0, 1));
    }

    /// Main thread, with no audio running (plugharvest / plugspec): set one parameter now
    /// through the format's public API, so a following `getState` sees it. False if no such id.
    pub fn setParamNow(self: *Instance, id: u32, value: f64) bool {
        self.edited = true;
        const enter = Enter.begin(self.mark());
        defer enter.end();
        const v = std.math.clamp(value, 0, 1);
        switch (self.backend) {
            .juce => |b| return b.setParamNow(id, v),
            .clap => |b| {
                if (!self.queue.push(id, v)) return false;
                _ = b.idle(&self.queue); // params.flush: no process call is running
                return true;
            },
            .sandbox => |b| {
                var req: [12]u8 = undefined;
                std.mem.writeInt(u32, req[0..4], id, .little);
                std.mem.writeInt(u64, req[4..12], @bitCast(v), .little);
                const r = b.request(.set_param_now, &req, 10_000) catch return false;
                self.gpa.free(r);
                return true;
            },
        }
    }

    /// Main thread: one parameter's current normalised value (null: no such id, or the
    /// sandboxed child is gone).
    pub fn getParamNow(self: *Instance, id: u32) ?f64 {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .juce => |b| return b.getParamNow(id),
            .clap => |b| {
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arena.deinit();
                const ps = b.params(arena.allocator()) catch return null;
                for (ps) |q| if (q.id == id) return q.value;
                return null;
            },
            .sandbox => |b| {
                var req: [4]u8 = undefined;
                std.mem.writeInt(u32, &req, id, .little);
                const r = b.request(.get_param, &req, 10_000) catch return null;
                defer self.gpa.free(r);
                if (r.len != 8) return null;
                return @bitCast(std.mem.readInt(u64, r[0..8], .little));
            },
        }
    }

    /// Sandboxed only: the child's process id (to watch it for windows, or put it down).
    pub fn childPid(self: *const Instance) ?c_int {
        return switch (self.backend) {
            .sandbox => |b| b.pid,
            else => null,
        };
    }

    /// Main thread: edits made in the plugin's own editor since the last call (D51 capture), in
    /// order: begin / change / end, values normalised. Works in process and sandboxed.
    pub fn drainTouches(self: *Instance, out: []T.ParamTouch) usize {
        const n: usize = switch (self.backend) {
            .sandbox => |b| b.drainTouches(out),
            else => blk: {
                var n: usize = 0;
                while (n < out.len) : (n += 1) out[n] = self.touches.pop() orelse break;
                break :blk n;
            },
        };
        // a user's gesture (begin / end); a bare change can be the plug-in itself settling after
        // its state was restored, which edits nothing
        for (out[0..n]) |t| if (t.phase != .change) {
            self.edited = true;
        };
        return n;
    }

    /// Main thread. Values normalised (see `Param`). Strings and the slice live in `arena`.
    pub fn params(self: *Instance, arena: std.mem.Allocator) ![]T.Param {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .clap => |b| return b.params(arena),
            .juce => |b| return b.params(arena),
            .sandbox => |b| {
                const r = try b.request(.params, "", 10_000);
                defer self.gpa.free(r);
                return std.json.parseFromSliceLeaky([]T.Param, arena, r, .{ .allocate = .alloc_always });
            },
        }
    }

    /// Main thread: the plugin's display text for normalised `value` (e.g. "-6.0 dB").
    pub fn valueToText(self: *Instance, id: u32, value: f64, buf: []u8) ?[]const u8 {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .clap => |b| return b.valueToText(id, value, buf),
            .juce => |b| return b.valueToText(id, value, buf),
            .sandbox => |b| {
                var req: [12]u8 = undefined;
                std.mem.writeInt(u32, req[0..4], id, .little);
                std.mem.writeInt(u64, req[4..12], @bitCast(value), .little);
                const r = b.request(.value_to_text, &req, 5_000) catch return null;
                defer self.gpa.free(r);
                const n = @min(r.len, buf.len);
                @memcpy(buf[0..n], r[0..n]);
                return buf[0..n];
            },
        }
    }

    /// Main thread: parse display text into a normalised value (null if the plugin can't).
    pub fn textToValue(self: *Instance, id: u32, text: []const u8) ?f64 {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .clap => |b| return b.textToValue(id, text),
            .juce => |b| return b.textToValue(id, text),
            .sandbox => |b| {
                const req = self.gpa.alloc(u8, 4 + text.len) catch return null;
                defer self.gpa.free(req);
                std.mem.writeInt(u32, req[0..4], id, .little);
                @memcpy(req[4..], text);
                const r = b.request(.text_to_value, req, 5_000) catch return null;
                defer self.gpa.free(r);
                if (r.len != 8) return null;
                return @bitCast(std.mem.readInt(u64, r[0..8], .little));
            },
        }
    }

    /// Main thread. Opaque blob, owned by the caller (`gpa`).
    pub fn getState(self: *Instance, gpa: std.mem.Allocator) ![]u8 {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .clap => |b| return b.getState(gpa),
            .juce => |b| return b.getState(gpa),
            .sandbox => |b| {
                const r = try b.request(.get_state, "", 30_000);
                defer self.gpa.free(r);
                return gpa.dupe(u8, r);
            },
        }
    }

    pub fn setState(self: *Instance, data: []const u8) !void {
        self.edited = true;
        {
            const enter = Enter.begin(self.mark());
            defer enter.end();
            switch (self.backend) {
                .clap => |b| try b.setState(data),
                .juce => |b| try b.setState(data),
                .sandbox => |b| self.gpa.free(try b.request(.set_state, data, 30_000)),
            }
        }
        _ = self.idle();
    }

    pub fn hasEditor(self: *Instance) bool {
        return switch (self.backend) {
            .clap => |b| b.hasEditor(),
            .juce => |b| b.hasEditor(),
            .sandbox => |b| b.has_editor,
        };
    }

    /// Opens the plugin's own editor in a separate NSWindow (main thread). A sandboxed plugin's
    /// window belongs to its child process.
    pub fn openEditor(self: *Instance) !void {
        self.edited = true;
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .clap => |b| {
                editor.ensureApp(false);
                try b.openEditor(self.name);
            },
            .juce => |b| try b.openEditor(self.name),
            .sandbox => |b| self.gpa.free(try b.request(.open_editor, self.name, 30_000)),
        }
    }

    /// Docked editor (D54): the plugin's view as a child of `parent` (an NSView*) at `rect`
    /// (points, top-left origin, flipped or not). In-process only: sandboxed instances return
    /// error.Sandboxed (use `openEditor`, a floating window). Resizable editors take `rect`'s
    /// size; fixed-size ones keep theirs (read it from `takeEditorResize`).
    pub fn openEditorInView(self: *Instance, parent: *anyopaque, rect: T.Rect) !void {
        self.edited = true;
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .clap => |b| try b.openEditorInView(parent, rect),
            .juce => |b| try b.openEditorInView(parent, rect),
            .sandbox => return error.Sandboxed,
        }
    }

    /// Host-initiated resize (docked area or floating window). Returns the size the editor took
    /// (fixed-size editors keep theirs).
    pub fn setEditorSize(self: *Instance, w: u32, h: u32) [2]u32 {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .clap => |b| return b.setEditorSize(w, h),
            .juce => |b| return b.setEditorSize(w, h),
            .sandbox => |b| {
                var req: [8]u8 = undefined;
                std.mem.writeInt(u32, req[0..4], w, .little);
                std.mem.writeInt(u32, req[4..8], h, .little);
                const r = b.request(.set_editor_size, &req, 5_000) catch return .{ w, h };
                defer self.gpa.free(r);
                if (r.len != 8) return .{ w, h };
                return .{ std.mem.readInt(u32, r[0..4], .little), std.mem.readInt(u32, r[4..8], .little) };
            },
        }
    }

    /// Docked: move and resize the editor area (`rect` as in `openEditorInView`).
    pub fn setEditorRect(self: *Instance, rect: T.Rect) [2]u32 {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        return switch (self.backend) {
            .clap => |b| b.setEditorRect(rect),
            .juce => |b| b.setEditorRect(rect),
            .sandbox => .{ @intFromFloat(rect.w), @intFromFloat(rect.h) },
        };
    }

    /// Plugin-initiated resize since the last call (already applied to the window / dock view;
    /// a docked area should grow/shrink to it, D54). Call after `idle`.
    pub fn takeEditorResize(self: *Instance) ?[2]u32 {
        return switch (self.backend) {
            .clap => |b| b.takeResize(),
            .juce => |b| b.takeResize(),
            .sandbox => null,
        };
    }

    pub fn closeEditor(self: *Instance) void {
        const enter = Enter.begin(self.mark());
        defer enter.end();
        switch (self.backend) {
            .clap => |b| b.closeEditor(),
            .juce => |b| b.closeEditor(),
            .sandbox => |b| if (b.request(.close_editor, "", 5_000)) |r| self.gpa.free(r) else |_| {},
        }
    }

    pub fn isSandboxed(self: *const Instance) bool {
        return self.backend == .sandbox;
    }

    /// Sandboxed only: the child died. The instance outputs silence from then on; reload it
    /// (deinit + Host.load) to recover.
    pub fn crashed(self: *const Instance) bool {
        return switch (self.backend) {
            .sandbox => |b| b.crashed.load(.acquire),
            else => false,
        };
    }

    /// Sandboxed only: signal that killed the child (0 if none / not crashed).
    pub fn crashSignal(self: *const Instance) u32 {
        return switch (self.backend) {
            .sandbox => |b| b.status.load(.acquire) & 0x7f,
            else => 0,
        };
    }

    /// Sandboxed only: blocks dropped (deadline missed or child busy).
    pub fn missedBlocks(self: *const Instance) u32 {
        return switch (self.backend) {
            .sandbox => |b| b.misses.load(.monotonic),
            else => 0,
        };
    }

    /// Test hook (VST3/AU): an edit through the listener path a plugin's editor takes.
    pub fn simulateEditorEdit(self: *Instance, id: u32, value: f32) void {
        switch (self.backend) {
            .juce => |b| b.simulateEditorEdit(id, value),
            else => {},
        }
    }

    pub fn deinit(self: *Instance) void {
        {
            const enter = Enter.begin(self.mark());
            defer enter.end();
            switch (self.backend) {
                .clap => |b| b.destroy(),
                .juce => |b| b.destroy(),
                .sandbox => |b| b.destroy(),
            }
        }
        self.gpa.free(self.name);
        self.gpa.destroy(self);
    }
};

/// Loads `info` directly (no catalog lookup). Main thread.
pub fn loadInfo(gpa: std.mem.Allocator, info: T.Info, sample_rate: f64, max_block: u32, o: LoadOptions) !*Instance {
    const self = try gpa.create(Instance);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .backend = undefined, .name = try gpa.dupe(u8, info.name), .sample_rate = sample_rate, .max_block = max_block, .n_in = 0, .n_out = 0, .marker = .{ .format = info.format } };
    errdefer gpa.free(self.name);
    sys.copyZ(&self.marker.name, info.name);
    sys.copyZ(&self.marker.uid, info.uid);
    const enter = Enter.begin(if (o.sandbox) null else &self.marker);
    defer enter.end();
    if (o.sandbox) {
        var hb: [2048]u8 = undefined;
        const helper = paths.helperExe(&hb) orelse return error.HelperMissing;
        const c = try sandbox.Client.create(gpa, helper, info, sample_rate, max_block, o.offline);
        self.backend = .{ .sandbox = c };
        self.n_in = c.n_in;
        self.n_out = c.n_out;
    } else switch (info.format) {
        .clap => {
            const c = try clap.Inst.create(gpa, info.path, info.uid, sample_rate, max_block, &self.touches);
            self.backend = .{ .clap = c };
            self.n_in = c.n_in;
            self.n_out = c.n_out;
        },
        .live => return error.NotLoadable, // D100: a Live device placeholder, never loaded
        .vst3, .au => {
            const j = try juce.Inst.create(gpa, info, sample_rate, max_block, o.offline, &self.touches);
            self.backend = .{ .juce = j };
            self.n_in = j.n_in;
            self.n_out = j.n_out;
        },
    }
    _ = self.idle();
    return self;
}

pub const Host = struct {
    gpa: std.mem.Allocator,
    catalog: scanner.Catalog,

    /// Reads the catalog cache (`null` = ~/Library/Application Support/3DAW/plugins.json).
    /// No scanning happens here; run `Scanner.scan` (child processes) to refresh it.
    pub fn init(gpa: std.mem.Allocator, cache_path: ?[]const u8) Host {
        var b: [2048]u8 = undefined;
        const p = cache_path orelse paths.defaultCachePath(&b) orelse "";
        return .{ .gpa = gpa, .catalog = scanner.Catalog.load(gpa, p) };
    }

    pub fn deinit(self: *Host) void {
        self.catalog.deinit();
    }

    pub fn find(self: *const Host, format: T.Format, uid: []const u8) ?T.Info {
        return self.catalog.find(format, uid);
    }

    /// Main thread. `ref.sandbox` picks the process mode. AU loads even without a catalog entry
    /// (by its type:subtype:manufacturer); VST3 and CLAP need one (bundle path).
    pub fn load(self: *Host, gpa: std.mem.Allocator, ref: core.project.PluginRef, sample_rate: f64, max_block: u32) !*Instance {
        return self.loadWith(gpa, ref, sample_rate, max_block, .{ .sandbox = ref.sandbox });
    }

    pub fn loadWith(self: *Host, gpa: std.mem.Allocator, ref: core.project.PluginRef, sample_rate: f64, max_block: u32, o: LoadOptions) !*Instance {
        const info = self.find(ref.format, ref.uid.slice()) orelse blk: {
            if (ref.format != .au) return error.NotInCatalog;
            break :blk T.Info{ .format = .au, .uid = ref.uid.slice(), .name = ref.name.slice() };
        };
        return loadInfo(gpa, info, sample_rate, max_block, o);
    }
};
