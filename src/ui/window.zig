//! `ui.Window`: the native window the app drives once per display frame.
//! OS input and `inject`ed events share one queue (R8); the view turns them into requests;
//! summaries arrive per MediaId through `Options.summaries` and are uploaded to GPU storage
//! buffers once; `screenshot` re-renders the last presented draw list offscreen and reads it back.
const std = @import("std");
const core = @import("core");
const build = @import("ui_build");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const view_mod = @import("view.zig");

pub const Window = if (build.have_gpu) GpuWindow else NoGpuWindow;

/// Built without the Dawn SDK (src/ui/fetch-deps.sh not run): same API, `create` fails.
pub const NoGpuWindow = struct {
    view: view_mod.View,
    last: struct { ok: bool = false } = .{},
    last_cpu_ms: f64 = 0,
    pub fn waitFrameHz(_: *NoGpuWindow, _: f64) void {}
    pub fn isVisible(_: *const NoGpuWindow) bool {
        return false;
    }
    pub fn displayHz(_: *const NoGpuWindow) i64 {
        return 0;
    }
    pub fn gpuBench(_: *NoGpuWindow, _: u32) f64 {
        return 0;
    }
    pub fn setRampRows(_: *NoGpuWindow, _: tk.RampId, _: tk.RampId) void {}
    pub fn create(gpa: std.mem.Allocator, tokens_path: [:0]const u8, opts: T.Options) !*NoGpuWindow {
        _ = .{ gpa, tokens_path, opts };
        return error.GpuUnavailable;
    }
    pub fn deinit(_: *NoGpuWindow) void {}
    pub fn shouldClose(_: *const NoGpuWindow) bool {
        return true;
    }
    pub fn waitFrame(_: *NoGpuWindow) void {}
    pub fn frame(_: *NoGpuWindow, _: *const core.Project, _: T.Status) []const T.Request {
        return &.{};
    }
    pub fn inject(_: *NoGpuWindow, _: T.Event) !void {}
    pub fn tree(_: *NoGpuWindow, _: *std.Io.Writer) !void {}
    pub fn treeFiltered(_: *NoGpuWindow, _: *std.Io.Writer, _: view_mod.View.TreeFilter) !void {}
    pub fn screenshot(_: *NoGpuWindow, _: std.mem.Allocator, _: ?draw.Rect) ![]u8 {
        return error.GpuUnavailable;
    }
};

const GpuWindow = struct {
    const objc = @import("objc.zig");
    const gpu_mod = @import("gpu.zig");
    const text = @import("text.zig");
    const vsync_mod = @import("vsync.zig");
    const png = @import("png.zig");

    gpa: std.mem.Allocator,
    opts: T.Options,
    os: objc.Window,
    gpu: gpu_mod.Gpu,
    atlas: text.Atlas,
    view: view_mod.View,
    vsync: ?vsync_mod.Vsync = null,
    media: std.AutoHashMapUnmanaged(core.MediaId, view_mod.MediaGpu) = .empty,
    next_slice: usize = 0,
    clear: [4]f64 = .{ 0, 0, 0, 1 },
    last: gpu_mod.FrameTimes = .{},
    /// CPU ms of the last frame: events + layout/draw list + upload/encode/submit (excl. vsync wait).
    last_cpu_ms: f64 = 0,

    pub fn create(gpa: std.mem.Allocator, tokens_path: [:0]const u8, opts: T.Options) !*GpuWindow {
        const tok = blk: {
            const bytes = text.Atlas.readFile(gpa, tokens_path) catch {
                std.log.warn("ui: {s} not readable, using built-in token defaults", .{tokens_path});
                break :blk tk.defaults();
            };
            defer gpa.free(bytes);
            break :blk try tk.parse(gpa, bytes, opts.theme);
        };
        const w = try gpa.create(GpuWindow);
        errdefer gpa.destroy(w);
        w.* = undefined;
        w.gpa = gpa;
        w.opts = opts;
        w.media = .empty;
        w.next_slice = 0;
        w.vsync = null;
        w.last = .{};
        w.last_cpu_ms = 0;
        w.os = objc.Window.create(gpa, opts.width, opts.height, opts.title.ptr, opts.transparent, opts.float_panel);
        const sz = w.os.sizePoints();
        w.atlas = try text.Atlas.init(gpa, opts.assets_dir, .{ tok.font_sm, tok.font_xs, tok.font_micro, tok.font_xl }, sz.scale);
        errdefer w.atlas.deinit(gpa);
        w.gpu = try gpu_mod.Gpu.init(w.os.layer, @intFromFloat(sz.w * sz.scale), @intFromFloat(sz.h * sz.scale), opts.transparent, w.atlas.pixels, text.atlas_w, text.atlas_h, @as([*]const u32, @ptrCast(&tok.ramps))[0 .. tk.ramp_rows * 256], tk.ramp_rows, view_mod.View.max_instances);
        w.view = try view_mod.View.init(gpa, tok);
        w.view.resize(sz.w, sz.h, sz.scale);
        w.view.glyphs = w.atlas.glyphs();
        w.view.media = .{ .ctx = w, .get = lookup };
        w.view.response = opts.response;
        const bg = tok.bg_app;
        const a: f64 = if (opts.transparent) 0 else 1;
        w.clear = .{ @as(f64, @floatFromInt(bg & 0xff)) / 255 * a, @as(f64, @floatFromInt((bg >> 8) & 0xff)) / 255 * a, @as(f64, @floatFromInt((bg >> 16) & 0xff)) / 255 * a, a };
        return w;
    }

    pub fn deinit(w: *GpuWindow) void {
        if (w.vsync) |*v| v.stop();
        w.os.close();
        w.view.deinit();
        w.atlas.deinit(w.gpa);
        w.media.deinit(w.gpa);
        const gpa = w.gpa;
        gpa.destroy(w);
    }

    fn lookup(ctx: *anyopaque, id: core.MediaId) ?*const view_mod.MediaGpu {
        const w: *GpuWindow = @ptrCast(@alignCast(ctx));
        return w.media.getPtr(id);
    }

    pub fn shouldClose(_: *const GpuWindow) bool {
        return objc.should_close;
    }

    pub fn isVisible(w: *const GpuWindow) bool {
        return w.os.visible();
    }

    pub fn displayHz(w: *const GpuWindow) i64 {
        return w.os.maxFps();
    }

    /// Blocks until the next display refresh (or every `divider`-th one: 120 Hz panel, 60 Hz UI).
    pub fn waitFrame(w: *GpuWindow) void {
        w.waitFrameHz(0);
    }
    pub fn waitFrameHz(w: *GpuWindow, hz: f64) void {
        if (w.vsync == null) {
            const disp: f64 = @floatFromInt(w.os.maxFps());
            w.vsync = vsync_mod.Vsync.start(disp, if (hz > 0) hz else disp);
        }
        w.vsync.?.wait();
    }

    /// Upload summaries for media the GPU has not seen yet (provider may return null = later).
    fn syncMedia(w: *GpuWindow, p: *const core.Project) void {
        const prov = w.opts.summaries orelse return;
        for (p.media.items) |m| {
            if (w.media.contains(m.id)) continue;
            const info = prov.info(prov.ctx, m.id) orelse continue;
            var mg: view_mod.MediaGpu = .{ .sample_rate = info.sample_rate, .hop = info.hop, .levels = @min(info.levels, 32) };
            var ok = true;
            for (0..mg.levels) |k| {
                const lv = prov.level(prov.ctx, m.id, @intCast(k)) orelse {
                    ok = false;
                    break;
                };
                const n = lv.words.len / 2;
                mg.base[k] = @intCast(w.next_slice);
                mg.len[k] = @intCast(n);
                w.gpu.writeSummary(w.next_slice * 2, lv.words, w.next_slice * 16, lv.spectrum[0..@min(lv.spectrum.len, n * 16)]);
                w.next_slice += n;
            }
            if (ok) w.media.put(w.gpa, m.id, mg) catch {};
        }
    }

    /// One UI frame: OS events → view (requests), media upload, draw, present.
    /// The returned requests stay valid until the next `frame`.
    pub fn frame(w: *GpuWindow, p: *const core.Project, status: T.Status) []const T.Request {
        const t0 = gpu_mod.nowNs();
        w.os.pumpEvents();
        for (objc.queue.items) |e| w.view.inject(e) catch {};
        objc.clearQueue();
        const sz = w.os.sizePoints();
        const pw: u32 = @intFromFloat(sz.w * sz.scale);
        const ph: u32 = @intFromFloat(sz.h * sz.scale);
        if ((pw != w.gpu.width or ph != w.gpu.height) and pw > 0 and ph > 0) w.gpu.configure(pw, ph);
        w.view.resize(sz.w, sz.h, sz.scale);
        w.syncMedia(p);
        const reqs = w.view.update(p, status);
        const t1 = gpu_mod.nowNs();
        w.last = w.gpu.render(w.view.drawList(), w.clear);
        w.last_cpu_ms = @as(f64, @floatFromInt(t1 - t0 + w.last.encode_ns + w.last.submit_ns + w.last.present_ns)) / 1e6;
        return reqs;
    }

    pub fn inject(w: *GpuWindow, e: T.Event) !void {
        try w.view.inject(e);
    }

    /// MCP UI tree of the last frame (R8 `3daw.ui-tree/1`). Call between frames, with the
    /// project passed to the last `frame` still alive.
    pub fn tree(w: *GpuWindow, out: *std.Io.Writer) !void {
        try w.treeFiltered(out, .{});
    }
    pub fn treeFiltered(w: *GpuWindow, out: *std.Io.Writer, filter: view_mod.View.TreeFilter) !void {
        const p = w.view.project orelse return error.NoFrameYet;
        try w.view.writeTree(out, p, filter);
    }

    /// PNG of the last presented frame (re-rendered offscreen from its draw list), optionally
    /// cropped to `crop` in window points. Caller frees.
    pub fn screenshot(w: *GpuWindow, gpa: std.mem.Allocator, crop: ?draw.Rect) ![]u8 {
        const s = w.view.scale;
        const cr: ?[4]u32 = if (crop) |r| .{
            @intFromFloat(@max(0, r.x * s)),             @intFromFloat(@max(0, r.y * s)),
            @intFromFloat(@max(1, @ceil(r.w * s))), @intFromFloat(@max(1, @ceil(r.h * s))),
        } else null;
        const img = try w.gpu.readback(gpa, w.view.drawList(), w.clear, cr);
        defer gpa.free(img.rgba);
        return png.encodeRgba(gpa, img.w, img.h, img.rgba);
    }

    /// Offscreen GPU cost of the last draw list (bench).
    pub fn gpuBench(w: *GpuWindow, n: u32) f64 {
        return w.gpu.offscreenBench(w.view.drawList(), n);
    }

    pub fn setRampRows(w: *GpuWindow, rainbow: tk.RampId, spectrogram: tk.RampId) void {
        w.gpu.ramp_rows = .{ @floatFromInt(@intFromEnum(rainbow)), @floatFromInt(@intFromEnum(spectrogram)) };
    }
};
