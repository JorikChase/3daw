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

pub const LoadOptions = struct {
    /// Run in a `3daw-plughost` child process (D46).
    sandbox: bool = false,
    /// Offline render: plugins may use their non-realtime paths; a sandboxed instance waits for
    /// the child instead of dropping late blocks.
    offline: bool = false,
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
    latency_cache: std.atomic.Value(u32) = .init(0),

    /// Audio thread. `in`/`out` are caller-owned channel slices of at least `frames` samples.
    /// Missing plugin inputs are silent (a mono input feeds both channels of a stereo plugin);
    /// extra caller outputs get silence (a mono plugin output is copied to all of them).
    pub fn process(self: *Instance, in: []const []const f32, out: []const []f32, frames: u32) void {
        var off: usize = 0;
        while (off < frames) {
            const n: u32 = @intCast(@min(self.max_block, frames - off));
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
            const ok = switch (self.backend) {
                .clap => |b| blk: {
                    b.run(n, &self.queue);
                    break :blk true;
                },
                .juce => |b| blk: {
                    b.run(n, &self.queue);
                    break :blk true;
                },
                .sandbox => |b| b.run(n, &self.queue),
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

    /// Main thread, call regularly (each UI frame). Pumps JUCE/CLAP main-thread work and editor
    /// windows. Returns true when the latency changed (the engine rebuilds its PDC).
    /// A CLAP restart (deactivate/activate) happens here: the engine must not be inside
    /// `process` for this instance at the time (swap it out of the graph first).
    pub fn idle(self: *Instance) bool {
        var changed = switch (self.backend) {
            .clap => |b| b.idle(),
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

    /// Queue a parameter change (main thread → audio thread, RT-safe, applied at the next
    /// block). `value` is in the param's own range (`Param.min..max`). False if the queue is full.
    pub fn setParam(self: *Instance, id: u32, value: f64) bool {
        return self.queue.push(id, value);
    }

    /// Main thread. Strings and the slice live in `arena`.
    pub fn params(self: *Instance, arena: std.mem.Allocator) ![]T.Param {
        switch (self.backend) {
            .clap => |b| return b.params(arena),
            .juce => |b| return b.params(arena),
            .sandbox => |b| {
                const r = try b.request(.params, "", 10_000);
                defer self.gpa.free(r);
                const p = try std.json.parseFromSliceLeaky([]T.Param, arena, r, .{ .allocate = .alloc_always });
                return p;
            },
        }
    }

    /// Main thread. Opaque blob, owned by the caller (`gpa`).
    pub fn getState(self: *Instance, gpa: std.mem.Allocator) ![]u8 {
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
        switch (self.backend) {
            .clap => |b| try b.setState(data),
            .juce => |b| try b.setState(data),
            .sandbox => |b| self.gpa.free(try b.request(.set_state, data, 30_000)),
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
        switch (self.backend) {
            .clap => |b| {
                editor.ensureApp(false);
                try b.openEditor(self.name);
            },
            .juce => |b| try b.openEditor(self.name),
            .sandbox => |b| self.gpa.free(try b.request(.open_editor, self.name, 30_000)),
        }
    }

    pub fn closeEditor(self: *Instance) void {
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

    pub fn deinit(self: *Instance) void {
        switch (self.backend) {
            .clap => |b| b.destroy(),
            .juce => |b| b.destroy(),
            .sandbox => |b| b.destroy(),
        }
        self.gpa.free(self.name);
        self.gpa.destroy(self);
    }
};

/// Loads `info` directly (no catalog lookup). Main thread.
pub fn loadInfo(gpa: std.mem.Allocator, info: T.Info, sample_rate: f64, max_block: u32, o: LoadOptions) !*Instance {
    const self = try gpa.create(Instance);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .backend = undefined, .name = try gpa.dupe(u8, info.name), .sample_rate = sample_rate, .max_block = max_block, .n_in = 0, .n_out = 0 };
    errdefer gpa.free(self.name);
    if (o.sandbox) {
        var hb: [2048]u8 = undefined;
        const helper = paths.helperExe(&hb) orelse return error.HelperMissing;
        const c = try sandbox.Client.create(gpa, helper, info, sample_rate, max_block, o.offline);
        self.backend = .{ .sandbox = c };
        self.n_in = c.n_in;
        self.n_out = c.n_out;
    } else switch (info.format) {
        .clap => {
            const c = try clap.Inst.create(gpa, info.path, info.uid, sample_rate, max_block);
            self.backend = .{ .clap = c };
            self.n_in = c.n_in;
            self.n_out = c.n_out;
        },
        .vst3, .au => {
            const j = try juce.Inst.create(gpa, info, sample_rate, max_block, o.offline);
            self.backend = .{ .juce = j };
            self.n_in = j.n_in;
            self.n_out = j.n_out;
        },
    }
    _ = self.idle();
    return self;
}

/// Plugin host: owns the catalog (read from the scanner's cache) and turns `core.PluginRef`s
/// into running instances.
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
