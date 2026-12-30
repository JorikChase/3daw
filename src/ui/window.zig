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
const theme = @import("theme.zig");

pub const Window = if (build.have_gpu) GpuWindow else NoGpuWindow;

/// Built without the Dawn SDK (src/ui/fetch-deps.sh not run): same API, `create` fails.
pub const NoGpuWindow = struct {
    view: view_mod.View,
    last: struct { ok: bool = false } = .{},
    last_cpu_ms: f64 = 0,
    pub fn waitFrameHz(_: *NoGpuWindow, _: f64) void {}
    pub fn geometry(_: *const NoGpuWindow) GpuWindow.Geometry {
        return std.mem.zeroes(GpuWindow.Geometry);
    }
    pub fn setContentSize(_: *NoGpuWindow, _: f64, _: f64) void {}
    pub fn snapWindow(_: *NoGpuWindow, _: T.WindowSnap) void {}
    pub fn setLiveResize(_: *NoGpuWindow, _: ?*anyopaque, _: ?*const fn (*anyopaque) void) void {}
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
    var no_view: u8 = 0;
    /// No window without the GPU build: a dummy pointer (never an NSView).
    pub fn contentView(_: *NoGpuWindow) ?*anyopaque {
        return &no_view;
    }
    pub fn dockView(_: *NoGpuWindow, _: *anyopaque, _: ?T.Rect4) void {}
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
    pub fn frameWith(_: *NoGpuWindow, _: *const core.Project, _: T.Status, _: T.Presence) []const T.Request {
        return &.{};
    }
    pub fn revealTrack(_: *NoGpuWindow, _: core.Id) bool {
        return false;
    }
    pub fn localPresence(_: *NoGpuWindow) T.LocalPresence {
        return .{};
    }
    pub fn copyToClipboard(_: *NoGpuWindow, _: []const u8) void {}
    pub fn inject(_: *NoGpuWindow, _: T.Event) !void {}
    pub fn tree(_: *NoGpuWindow, _: *std.Io.Writer) !void {}
    pub fn treeFiltered(_: *NoGpuWindow, _: *std.Io.Writer, _: view_mod.View.TreeFilter) !void {}
    pub fn screenshot(_: *NoGpuWindow, _: std.mem.Allocator, _: ?draw.Rect) ![]u8 {
        return error.GpuUnavailable;
    }
    pub fn renderList(_: *NoGpuWindow, _: std.mem.Allocator, _: []const draw.Instance, _: []const f32, _: [4]f64) !GpuWindow.Image {
        return error.GpuUnavailable;
    }
    pub fn benchList(_: *NoGpuWindow, _: []const draw.Instance, _: []const f32, _: u32) f64 {
        return 0;
    }
    pub fn setTheme(_: *NoGpuWindow, _: []const u8) !void {
        return error.GpuUnavailable;
    }
    pub fn themeStore(_: *NoGpuWindow) ?*theme.Store {
        return null;
    }
    pub fn patchTheme(_: *NoGpuWindow, _: []const u8) !void {
        return error.GpuUnavailable;
    }
    pub fn themeList(_: *NoGpuWindow, _: *std.json.Stringify) !void {
        return error.GpuUnavailable;
    }
    pub fn themeInfo(_: *NoGpuWindow, _: *std.json.Stringify) !void {
        return error.GpuUnavailable;
    }
    pub fn workspaces(w: *NoGpuWindow, presets_dir: ?[]const u8, prefs_dir: ?[]const u8) void {
        av.startup(&w.view, presets_dir, prefs_dir);
        @import("guide_ui.zig").loadPrefs(&w.view, prefs_dir); // D166 guide to resume
    }
    pub fn saveWorkspaces(w: *NoGpuWindow, force: bool) void {
        av.autosave(&w.view, force);
    }
};

const av = @import("areas_view.zig");
const at = @import("area_tree.zig");

const GpuWindow = struct {
    /// The OS window layer: Cocoa on macOS (the reference), src/platform elsewhere.
    const objc = if (@import("builtin").os.tag == .macos) @import("objc.zig") else @import("os_platform.zig");
    const gpu_mod = @import("gpu.zig");
    const text = @import("text.zig");
    const vsync_mod = if (@import("builtin").os.tag == .macos) @import("vsync.zig") else @import("vsync_timer.zig");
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
    /// D192: GPU places of `heard_slices` slices each, used again when nobody drew them lately.
    heard: std.ArrayListUnmanaged(HeardSlot) = .empty,
    heard_frame: u64 = 0,
    clear: [4]f64 = .{ 0, 0, 0, 1 },
    last: gpu_mod.FrameTimes = .{},
    /// CPU ms of the last frame: events + layout/draw list + upload/encode/submit (excl. vsync wait).
    last_cpu_ms: f64 = 0,
    /// D65: last time Reduce motion was read (ns).
    reduce_checked: u64 = 0,
    /// D59 theme files (hot reload, ui_theme_set, ⌘K "Theme: …").
    themes: theme.Store,
    theme_gen: u32 = 0,
    /// D68: OS windows of detached areas (each its own Dawn surface on the shared device).
    aux: [objc.max_aux]?Aux = @splat(null),
    aux_buf: []draw.Instance = &.{},

    const Aux = struct { node: u16, name: at.Name, os: objc.AuxWindow, surf: gpu_mod.Gpu.Surface, x: f32, scale: f32 = 2 };

    pub fn create(gpa: std.mem.Allocator, tokens_path: [:0]const u8, opts: T.Options) !*GpuWindow {
        var dir_buf: [512]u8 = undefined;
        var store = theme.Store.init(gpa, tokens_path, opts.themes_dir orelse theme.Store.defaultDir(tokens_path, &dir_buf));
        const themed: ?tk.Tokens = if (opts.look.len == 0) null else store.load(opts.look) catch |e| blk: {
            std.log.warn("ui: theme '{s}' did not load ({s}): {s}", .{ opts.look, @errorName(e), store.lastError() });
            break :blk null;
        };
        const tok = themed orelse blk: {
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
        w.themes = store;
        w.theme_gen = 0;
        w.aux = @splat(null);
        w.aux_buf = &.{};
        w.os = try osWindow(gpa, opts);
        const sz = w.os.sizePoints();
        w.atlas = try text.Atlas.init(gpa, opts.assets_dir, .{ tok.font_sm, tok.font_xs, tok.font_micro, tok.font_xl }, sz.scale);
        errdefer w.atlas.deinit(gpa);
        w.gpu = try gpu_mod.Gpu.init(w.os.surfaceSource(), @intFromFloat(sz.w * sz.scale), @intFromFloat(sz.h * sz.scale), opts.transparent, w.atlas.pixels, text.atlas_w, text.atlas_h, @as([*]const u32, @ptrCast(&tok.ramps))[0 .. tk.ramp_rows * 256], tk.ramp_rows, view_mod.View.max_instances);
        w.view = try view_mod.View.init(gpa, tok);
        w.view.plook.loader = @import("panel_looks.zig").storeLoader(&w.themes); // D196
        w.view.resize(sz.w, sz.h, sz.scale);
        w.view.glyphs = w.atlas.glyphs();
        w.view.media = .{ .ctx = w, .get = lookup };
        w.heard = .empty;
        w.heard_frame = 0;
        if (opts.heard) |h| w.view.heard = .{ .ctx = w, .piece = h.piece_frames, .get = heardGet };
        w.view.response = opts.response;
        objc.topbar_hit_ctx = &w.view;
        objc.topbar_hit_empty = isEmptyTopbar;
        w.view.eq_provider = opts.eq_provider;
        w.view.tune_provider = opts.tune_provider;
        w.view.onsets = opts.onsets;
        w.view.palette_provider = opts.palette;
        w.view.plugin_params = opts.plugin_params;
        w.view.shape_eval = opts.shape_eval;
        w.view.shaper_scope = opts.shaper_scope;
        w.view.station_live = opts.station_live;
        w.view.param_info = opts.param_info;
        w.setClear();
        return w;
    }

    /// Cocoa's create cannot fail; Linux's can (no display): an error union either way.
    fn osWindow(gpa: std.mem.Allocator, opts: T.Options) !objc.Window {
        if (@hasDecl(objc.Window, "hidden")) objc.Window.hidden = opts.hidden;
        return objc.Window.create(gpa, opts.width, opts.height, opts.title.ptr, opts.transparent, opts.float_panel);
    }

    fn setClear(w: *GpuWindow) void {
        const bg = w.view.tok.bg_app;
        const a: f64 = if (w.opts.transparent) 0 else 1;
        w.clear = .{ @as(f64, @floatFromInt(bg & 0xff)) / 255 * a, @as(f64, @floatFromInt((bg >> 8) & 0xff)) / 255 * a, @as(f64, @floatFromInt((bg >> 16) & 0xff)) / 255 * a, a };
        w.theme_gen = w.view.theme_gen;
    }

    /// Switch theme by id (MCP `ui_theme_set`, ⌘K "Theme: …"); the old one stays on error.
    pub fn setTheme(w: *GpuWindow, id: []const u8) !void {
        const t = try w.themes.load(id);
        w.view.setTokens(t);
        w.setClear();
    }
    pub fn themeStore(w: *GpuWindow) *theme.Store {
        return &w.themes;
    }
    /// MCP `ui_theme_patch`: a live JSON layer over the current theme.
    pub fn patchTheme(w: *GpuWindow, json: []const u8) !void {
        const t = try w.themes.setPatch(json);
        w.view.setTokens(t);
        w.setClear();
    }
    pub fn themeList(w: *GpuWindow, s: *std.json.Stringify) !void {
        try theme.writeList(&w.themes, s);
    }
    pub fn themeInfo(w: *GpuWindow, s: *std.json.Stringify) !void {
        try theme.writeInfo(&w.themes, &w.view.tok, s);
    }

    pub fn deinit(w: *GpuWindow) void {
        objc.topbar_hit_empty = null;
        objc.topbar_hit_ctx = null;
        objc.live_resize_cb = null;
        objc.live_resize_ctx = null;
        av.autosave(&w.view, true);
        for (&w.aux) |*a| if (a.*) |*x| {
            w.gpu.releaseSurface(&x.surf);
            x.os.close();
            a.* = null;
        };
        if (w.aux_buf.len > 0) w.gpa.free(w.aux_buf);
        if (w.vsync) |*v| v.stop();
        w.os.close();
        w.os.pumpEvents(); // let AppKit deliver what the close produced, then drop it with the queue
        objc.shutdown();
        w.view.deinit();
        w.themes.deinit();
        w.atlas.deinit(w.gpa);
        w.media.deinit(w.gpa);
        w.heard.deinit(w.gpa);
        const gpa = w.gpa;
        gpa.destroy(w);
    }

    fn lookup(ctx: *anyopaque, id: core.MediaId) ?*const view_mod.MediaGpu {
        const w: *GpuWindow = @ptrCast(@alignCast(ctx));
        return w.media.getPtr(id);
    }

    const heard_slices = 4096;
    const HeardSlot = struct { gen: u64, used: u64, at: usize, mg: view_mod.MediaGpu };

    /// D192: the picture of piece `k` of a track after its tools, uploaded when first drawn.
    fn heardGet(ctx: *anyopaque, track: core.Id, k: u32) ?view_mod.MediaGpu {
        const w: *GpuWindow = @ptrCast(@alignCast(ctx));
        const prov = w.opts.heard orelse return null;
        const pc = prov.get(prov.ctx, track, k) orelse return null;
        var old: ?usize = null; // the place unused for longest (never one of this or the last frame)
        for (w.heard.items, 0..) |*s, i| {
            if (s.gen == pc.gen) {
                s.used = w.heard_frame;
                return s.mg;
            }
            if (s.used + 2 < w.heard_frame and (old == null or s.used < w.heard.items[old.?].used)) old = i;
        }
        if (old == null) {
            w.heard.append(w.gpa, .{ .gen = 0, .used = 0, .at = w.next_slice, .mg = undefined }) catch return null;
            w.next_slice += heard_slices;
            old = w.heard.items.len - 1;
        }
        const slot = &w.heard.items[old.?];
        var mg: view_mod.MediaGpu = .{ .sample_rate = pc.sample_rate, .hop = pc.hop, .levels = 0 };
        var pos = slot.at;
        for (0..@min(pc.levels, 32)) |q| {
            const lv = pc.level(pc.ctx, @intCast(q));
            const n = lv.words.len / 2;
            if (pos + n > slot.at + heard_slices) break;
            mg.base[q] = @intCast(pos);
            mg.len[q] = @intCast(n);
            mg.levels += 1;
            w.gpu.writeSummary(pos * 2, lv.words, pos * 16, lv.spectrum[0..@min(lv.spectrum.len, n * 16)]);
            pos += n;
        }
        slot.gen = pc.gen;
        slot.used = w.heard_frame;
        slot.mg = mg;
        return mg;
    }

    pub fn shouldClose(_: *const GpuWindow) bool {
        return objc.should_close;
    }

    pub const Geometry = struct { view: draw.Rect, content: draw.Rect, layer: draw.Rect, drawable: [2]u32, scale: f32 };

    /// Where the Metal view and its layer sit relative to the window content (all points; layer
    /// in its view's coordinates) and the drawable size: they must line up exactly.
    pub fn geometry(w: *const GpuWindow) Geometry {
        const g = w.os.viewGeometry();
        const R = struct {
            fn f(r: objc.CGRect) draw.Rect {
                return .{ .x = @floatCast(r.origin.x), .y = @floatCast(r.origin.y), .w = @floatCast(r.size.width), .h = @floatCast(r.size.height) };
            }
        };
        return .{ .view = R.f(g.view), .content = R.f(g.content), .layer = R.f(g.layer), .drawable = .{ w.gpu.width, w.gpu.height }, .scale = w.view.scale };
    }

    fn isEmptyTopbar(ctx: *anyopaque, x: f32, y: f32) bool {
        const v: *const view_mod.View = @ptrCast(@alignCast(ctx));
        if (v.ctx.open or v.dialog != .none or v.pal.open or v.help.open or v.dt.report.open) return false;
        const L = v.layout();
        if (y < L.top.y or y >= L.top.y + L.top.h) return false;
        return switch (v.hitTest(x, y)) {
            .none, .transport_bar => true,
            else => false,
        };
    }

    pub fn setContentSize(w: *GpuWindow, width: f64, height: f64) void {
        w.os.setContentSize(width, height);
    }

    pub fn snapWindow(w: *GpuWindow, mode: T.WindowSnap) void {
        w.os.snap(mode);
    }

    pub fn setLiveResize(_: *GpuWindow, ctx: ?*anyopaque, cb: ?*const fn (*anyopaque) void) void {
        objc.live_resize_ctx = ctx;
        objc.live_resize_cb = cb;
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
            var stats_done = false;
            for (0..mg.levels) |k| {
                const lv = prov.level(prov.ctx, m.id, @intCast(k)) orelse {
                    ok = false;
                    break;
                };
                const n = lv.words.len / 2;
                // D78 sample orbs: stats from the first level with ≤ 512 slices
                if (!stats_done and n <= 512 and n > 0) {
                    stats_done = true;
                    const st = @import("aero_ui.zig").statsFromLevel(lv.words, lv.spectrum, m.frames, m.sample_rate);
                    w.view.aero.media.put(w.gpa, m.id, st) catch {};
                }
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
    /// M1 signature, kept so the app builds while M2 is wired: no peers.
    pub fn frame(w: *GpuWindow, p: *const core.Project, status: T.Status) []const T.Request {
        return w.frameWith(p, status, .{});
    }

    /// One frame with collaborators' presence (D14).
    pub fn frameWith(w: *GpuWindow, p: *const core.Project, status: T.Status, presence: T.Presence) []const T.Request {
        const t0 = gpu_mod.nowNs();
        w.os.pumpEvents();
        for (objc.queue.items) |e| w.view.inject(e) catch {};
        objc.clearQueue();
        const sz = w.os.sizePoints();
        if (sz.w < 1 or sz.h < 1) return &.{};
        const pw: u32 = @intFromFloat(sz.w * sz.scale);
        const ph: u32 = @intFromFloat(sz.h * sz.scale);
        if ((pw != w.gpu.width or ph != w.gpu.height) and pw > 0 and ph > 0) w.gpu.configure(pw, ph);
        w.view.resize(sz.w, sz.h, sz.scale);
        if (comptime @hasDecl(@TypeOf(w.os), "fullscreen")) w.view.fullscreen = w.os.fullscreen();
        w.syncMedia(p);
        w.heard_frame += 1;
        if (w.opts.look.len > 0) if (w.themes.poll(false)) |t| w.view.setTokens(t); // hot reload
        if (w.view.theme_gen != w.theme_gen) w.setClear();
        w.auxBefore();
        // D65 animation clock + macOS Reduce motion (re-read every ~2 s)
        w.view.anim.tick(t0);
        if (t0 -% w.reduce_checked > 2_000_000_000) {
            w.reduce_checked = t0;
            w.view.anim.os_reduce = objc.reduceMotion();
            w.view.os_reduce_transparency = objc.reduceTransparency(); // D187: solid panels
        }
        const reqs = w.view.update(p, status, presence);
        if (glassBenchDue()) { // TDAW_GLASS_BENCH=<file>: frame ms with vs without the glass panes
            const list = w.view.drawList();
            const pl = w.view.plot.slice();
            var solid: std.ArrayList(draw.Instance) = .empty;
            defer solid.deinit(w.gpa);
            var panes: u32 = 0;
            for (list) |in| {
                if (draw.kindOf(in.kind) == .glass and in.kind & draw.pane_flag != 0) {
                    if (@as(u32, @intFromFloat(in.extra)) & 15 < 5) panes += 1;
                    continue;
                }
                solid.append(w.gpa, in) catch break;
            }
            const with = w.benchList(list, pl, 120);
            const without = w.benchList(solid.items, pl, 120);
            std.debug.print("glass bench: {d:.3} ms with {d} pane(s), {d:.3} ms without, {d} px wide\n", .{ with, panes, without, w.gpu.width });
        }
        objc.setCursor(w.view.cursor());
        w.auxAfter();
        const t1 = gpu_mod.nowNs();
        w.gpu.writePlot(w.view.plot.slice());
        w.gpu.setGlassScale(w.view.scale); // R22: the backdrop blur in this window's px per pt
        // --offscreen: nothing is presented (screenshots re-render the draw list offscreen)
        if (!w.opts.hidden) {
            w.last = w.gpu.render(w.view.drawList(), w.clear);
            w.auxRender();
        }
        w.last_cpu_ms = @as(f64, @floatFromInt(t1 - t0 + w.last.encode_ns + w.last.submit_ns + w.last.present_ns)) / 1e6;
        return reqs;
    }

    // ---------------------------------------------------------------- D68 detached areas

    /// Before the view's frame: OS windows the user closed dock back; sizes and screen
    /// positions go into the area tree (the layout uses them).
    fn auxBefore(w: *GpuWindow) void {
        w.view.ws.main_screen = w.os.screenTopLeft();
        for (&w.aux) |*slot| if (slot.*) |*a| {
            if (a.os.closedByUser()) {
                av.osWindowClosed(&w.view, a.node);
                w.gpu.releaseSurface(&a.surf);
                a.os.close();
                slot.* = null;
                continue;
            }
            const sz = a.os.sizePoints();
            a.scale = sz.scale;
            av.setDetachedFrame(&w.view, a.node, sz.w, sz.h, a.os.screenTopLeft());
            const pw: u32 = @intFromFloat(@max(1, sz.w * sz.scale));
            const ph: u32 = @intFromFloat(@max(1, sz.h * sz.scale));
            if (pw != a.surf.width or ph != a.surf.height) w.gpu.configureSurface(&a.surf, pw, ph);
        };
    }

    /// After the view's frame: open windows for newly detached areas, close the ones docked back.
    fn auxAfter(w: *GpuWindow) void {
        var buf: [objc.max_aux]av.Detached = undefined;
        const want = av.detached(&w.view, &buf);
        // close what is no longer detached (docked, closed, other workspace tab)
        for (&w.aux) |*slot| if (slot.*) |*a| {
            var keep = false;
            for (want) |d| if (d.node == a.node and std.mem.eql(u8, d.name.slice(), a.name.slice())) {
                keep = true;
                a.x = d.x;
                a.os.setOffset(.{ d.x, 0 });
            };
            if (!keep) {
                w.gpu.releaseSurface(&a.surf);
                a.os.close();
                slot.* = null;
            }
        };
        for (want) |d| {
            var have = false;
            for (w.aux) |slot| if (slot) |a| if (a.node == d.node and std.mem.eql(u8, d.name.slice(), a.name.slice())) {
                have = true;
            };
            if (have) continue;
            var free: ?usize = null;
            for (w.aux, 0..) |slot, k| if (slot == null) {
                free = k;
                break;
            };
            const k = free orelse break;
            var tb: [96]u8 = undefined;
            const title = std.fmt.bufPrintZ(&tb, "3DAW — {s}", .{d.title}) catch "3DAW";
            const os = objc.AuxWindow.create(@max(200, d.w), @max(120, d.h), d.screen, title.ptr, .{ d.x, 0 }) orelse continue;
            const sz = os.sizePoints();
            const surf = w.gpu.createSurface(os.surfaceSource(), @intFromFloat(@max(1, sz.w * sz.scale)), @intFromFloat(@max(1, sz.h * sz.scale))) catch {
                var o = os;
                o.close();
                continue;
            };
            w.aux[k] = .{ .node = d.node, .name = d.name, .os = os, .surf = surf, .x = d.x, .scale = sz.scale };
        }
    }

    /// Draw each detached window: the instances of its virtual region, moved to its origin (and
    /// rescaled when that monitor's backing scale differs).
    fn auxRender(w: *GpuWindow) void {
        const list = w.view.drawList();
        const s = w.view.scale;
        for (&w.aux) |*slot| if (slot.*) |*a| {
            if (w.aux_buf.len < list.len) {
                if (w.aux_buf.len > 0) w.gpa.free(w.aux_buf);
                w.aux_buf = w.gpa.alloc(draw.Instance, @max(list.len, 4096)) catch &.{};
            }
            const x0 = a.x * s;
            const x1 = (a.x + at.virt_base - 1) * s;
            const k = a.scale / s;
            var n: usize = 0;
            for (list) |in| {
                if (in.clip[0] < x0 - 1 or in.clip[0] >= x1) continue;
                if (n == w.aux_buf.len) break;
                var o = in;
                o.rect = .{ (in.rect[0] - x0) * k, in.rect[1] * k, in.rect[2] * k, in.rect[3] * k };
                o.clip = .{ (in.clip[0] - x0) * k, in.clip[1] * k, (in.clip[2] - x0) * k, in.clip[3] * k };
                o.radius = if (draw.kindOf(in.kind) == .orb) in.radius else in.radius * k; // orb: plot offset
                switch (draw.kindOf(in.kind)) { // R14 primitives keep sizes in uv/extra (px)
                    .shape => o.uv = .{ in.uv[0] * k, in.uv[1] * k, in.uv[2] * k, in.uv[3] * k },
                    .iso => o.uv = .{ in.uv[0] * k, in.uv[1] * k, in.uv[2] * k, in.uv[3] },
                    .arc => {
                        o.uv[2] = in.uv[2] * k;
                        o.extra = in.extra * k;
                    },
                    else => {}, // plot: evaluated in main-window px through gpu.plot_xform
                }
                w.aux_buf[n] = o;
                n += 1;
            }
            w.gpu.plot_xform = .{ x0, 0, 1 / k };
            _ = w.gpu.renderTo(&a.surf, w.aux_buf[0..n], w.clear);
            w.gpu.plot_xform = .{ 0, 0, 1 };
        };
    }

    /// Workspace presets and prefs (D27): `presets_dir` = design/presets, `prefs_dir` = the
    /// user's 3DAW folder (null: nothing saved).
    pub fn workspaces(w: *GpuWindow, presets_dir: ?[]const u8, prefs_dir: ?[]const u8) void {
        av.startup(&w.view, presets_dir, prefs_dir);
        @import("guide_ui.zig").loadPrefs(&w.view, prefs_dir); // D166 guide to resume
    }
    /// Save the workspace prefs if they changed (call once a frame; `force` at exit).
    pub fn saveWorkspaces(w: *GpuWindow, force: bool) void {
        av.autosave(&w.view, force);
    }

    /// Select a track, scroll it into view and show its devices (⌘K track rows).
    /// Uses the project passed to the last frame; false if the track is not there.
    pub fn revealTrack(w: *GpuWindow, id: core.Id) bool {
        const p = w.view.project orelse return false;
        return w.view.revealTrack(p, id);
    }

    /// Pointer position + selection in model terms, to send to peers (D14).
    pub fn localPresence(w: *GpuWindow) T.LocalPresence {
        return w.view.localPresence();
    }

    /// Handles `Request.copy_text`.
    pub fn copyToClipboard(w: *GpuWindow, s: []const u8) void {
        // tests (D166 guides usertest): TDAW_NO_CLIPBOARD=1 keeps the user's clipboard untouched
        if (std.c.getenv("TDAW_NO_CLIPBOARD") != null) return std.log.info("ui: copy to clipboard skipped (TDAW_NO_CLIPBOARD), {d} bytes", .{s.len});
        if (w.opts.hidden) return; // an offscreen (test) run leaves the user's clipboard alone
        objc.copyToClipboard(s);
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
    pub fn screenshot(w: *GpuWindow, gpa: std.mem.Allocator, crop_in: ?draw.Rect) ![]u8 {
        const s = w.view.scale;
        // D68: a node in a detached window's virtual region renders that window's instances,
        // moved to the origin (offscreen, so no screen-recording permission is involved)
        var crop = crop_in;
        var list = w.view.drawList();
        if (crop) |r| if (r.x >= at.virt_base) {
            const vx = @floor(r.x / at.virt_base) * at.virt_base;
            const x0 = vx * s;
            const x1 = (vx + at.virt_base - 1) * s;
            if (w.aux_buf.len < list.len) {
                if (w.aux_buf.len > 0) w.gpa.free(w.aux_buf);
                w.aux_buf = try w.gpa.alloc(draw.Instance, @max(list.len, 4096));
            }
            var n: usize = 0;
            for (list) |in| {
                if (in.clip[0] < x0 - 1 or in.clip[0] >= x1) continue;
                var o = in;
                o.rect[0] -= x0;
                o.clip[0] -= x0;
                o.clip[2] -= x0;
                w.aux_buf[n] = o;
                n += 1;
            }
            list = w.aux_buf[0..n];
            crop = .{ .x = r.x - vx, .y = r.y, .w = r.w, .h = r.h };
        };
        const cr: ?[4]u32 = if (crop) |r| .{
            @intFromFloat(@max(0, r.x * s)),        @intFromFloat(@max(0, r.y * s)),
            @intFromFloat(@max(1, @ceil(r.w * s))), @intFromFloat(@max(1, @ceil(r.h * s))),
        } else null;
        const img = try w.gpu.readback(gpa, list, w.clear, cr);
        defer gpa.free(img.rgba);
        return png.encodeRgba(gpa, img.w, img.h, img.rgba);
    }

    /// Offscreen GPU cost of the last draw list (bench).
    pub fn gpuBench(w: *GpuWindow, n: u32) f64 {
        return w.gpu.offscreenBench(w.view.drawList(), n);
    }

    /// Golden tests / theme boards: render any draw list (+ its plot samples) offscreen and read
    /// it back as straight RGBA at the drawable size. Caller frees `rgba`.
    pub fn renderList(w: *GpuWindow, gpa: std.mem.Allocator, instances: []const draw.Instance, plot: []const f32, clear: [4]f64) !Image {
        w.gpu.writePlot(plot);
        const img = try w.gpu.readback(gpa, instances, clear, null);
        return .{ .rgba = img.rgba, .w = img.w, .h = img.h };
    }
    /// GPU ms per frame of an arbitrary draw list (`n` offscreen repeats).
    pub fn benchList(w: *GpuWindow, instances: []const draw.Instance, plot: []const f32, n: u32) f64 {
        w.gpu.writePlot(plot);
        return w.gpu.offscreenBench(instances, n);
    }
    pub const Image = struct { rgba: []u8, w: u32, h: u32 };

    /// D54: the NSView docked plugin editors are added to (subviews above the Metal view).
    /// null where editors cannot be docked (Wayland, until a subsurface host exists).
    pub fn contentView(w: *GpuWindow) ?*anyopaque {
        return w.os.contentView();
    }
    /// D54: put a plugin editor NSView where `dock_editor` says (window points, top-left origin;
    /// the y-flip is done here), or remove it with `rect == null`. Call on every `dock_editor`.
    pub fn dockView(w: *GpuWindow, nsview: *anyopaque, rect: ?T.Rect4) void {
        w.os.placeSubview(@ptrCast(nsview), if (rect) |r| .{ r.x, r.y, r.w, r.h } else null);
    }

    pub fn setRampRows(w: *GpuWindow, rainbow: tk.RampId, spectrogram: tk.RampId) void {
        w.gpu.ramp_rows = .{ @floatFromInt(@intFromEnum(rainbow)), @floatFromInt(@intFromEnum(spectrogram)) };
    }
};

var glass_bench_frames: u32 = 0;
/// TDAW_GLASS_BENCH=<file>: true once each time that file appears (checked every 30th frame, then
/// deleted), so a test script can time the glass after it has set up the screen (D187 perf pass).
fn glassBenchDue() bool {
    const path = std.c.getenv("TDAW_GLASS_BENCH") orelse return false;
    glass_bench_frames += 1;
    if (glass_bench_frames % 30 != 0) return false;
    return std.c.unlink(path) == 0;
}
