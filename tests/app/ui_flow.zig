//! Windowed end-to-end (`zig build test-app-ui`, opt-in: opens a real window, needs the Dawn SDK
//! from src/ui/fetch-deps.sh and a logged-in GUI session; skipped otherwise).
//!
//! The test thread is the UI thread (Cocoa: main thread) running the real App frame loop with
//! the window; a client thread drives it over the real MCP server: imports, tracks and clips by
//! tool calls, then selection, Shift+V (D49 clip override), track mute, undo/redo and an EQ band
//! through `ui_click` / `ui_key` on tree ids, checking project_get and ui_get_tree each time.
//! Four screenshots go to docs/m1/shots/.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const mcp = @import("mcp");
const App = @import("app").App;

const Io = std.Io;
const testing = std.testing;
const Stringify = std.json.Stringify;
const q = core.time.ticks_per_quarter;
const shots_dir = "docs/m1/shots";

const Client = struct {
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    url: []const u8,
    next_id: i64 = 1,

    fn rpc(c: *Client, method: []const u8, params: anytype) !std.json.ObjectMap {
        var aw: Io.Writer.Allocating = .init(c.arena);
        var s: Stringify = .{ .writer = &aw.writer };
        try s.write(.{ .jsonrpc = "2.0", .id = c.next_id, .method = method, .params = params });
        c.next_id += 1;
        const r = try mcp.client.post(c.io, c.gpa, c.url, aw.written(), .{});
        defer r.deinit(c.gpa);
        if (r.status != 200) return error.HttpStatus;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, c.arena, try c.arena.dupe(u8, r.body), .{});
        if (v.object.get("error") != null) {
            std.debug.print("rpc {s} error: {s}\n", .{ method, r.body });
            return error.RpcError;
        }
        return v.object.get("result").?.object;
    }

    fn call(c: *Client, name: []const u8, args: anytype) !std.json.ObjectMap {
        const res = try c.rpc("tools/call", .{ .name = name, .arguments = args });
        if (res.get("isError").?.bool) {
            std.debug.print("tool {s} failed: {s}\n", .{ name, res.get("content").?.array.items[0].object.get("text").?.string });
            return error.ToolError;
        }
        if (res.get("structuredContent")) |sc| return sc.object;
        return (try std.json.parseFromSliceLeaky(std.json.Value, c.arena, res.get("content").?.array.items[0].object.get("text").?.string, .{})).object;
    }

    fn tree(c: *Client) !std.json.ObjectMap {
        return c.call("ui_get_tree", .{});
    }

    fn shot(c: *Client, name: []const u8) !void {
        const res = try c.rpc("tools/call", .{ .name = "ui_screenshot", .arguments = .{} });
        if (res.get("isError").?.bool) return error.ToolError;
        const item = res.get("content").?.array.items[0].object;
        try testing.expectEqualStrings("image/png", item.get("mimeType").?.string);
        const b64 = item.get("data").?.string;
        const D = std.base64.standard.Decoder;
        const png = try c.arena.alloc(u8, try D.calcSizeForSlice(b64));
        try D.decode(png, b64);
        try testing.expectEqualSlices(u8, "\x89PNG", png[0..4]);
        var pb: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ shots_dir, name });
        try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = png });
        // ui's PNG encoder stores pixels uncompressed (~16 MB at 2560x1600); re-encode with
        // macOS sips (zlib) so the docs stay small. Best effort: the raw PNG stays otherwise.
        if (std.process.run(c.gpa, c.io, .{ .argv = &.{ "/usr/bin/sips", "-s", "format", "png", path, "--out", path } })) |rr| {
            c.gpa.free(rr.stdout);
            c.gpa.free(rr.stderr);
        } else |_| {}
        const st = try Io.Dir.cwd().statFile(c.io, path, .{});
        std.debug.print("[app-ui] screenshot {s} (raw {d} KiB -> {d} KiB)\n", .{ path, png.len / 1024, st.size / 1024 });
    }
};

fn node(t: std.json.ObjectMap, id: []const u8) ?std.json.ObjectMap {
    for (t.get("nodes").?.array.items) |n| if (std.mem.eql(u8, n.object.get("id").?.string, id)) return n.object;
    return null;
}

fn state(n: std.json.ObjectMap, k: []const u8) std.json.Value {
    return n.get("states").?.object.get(k) orelse .null;
}

fn num(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => std.math.nan(f64),
    };
}

fn int(o: std.json.ObjectMap, k: []const u8) i64 {
    return o.get(k).?.integer;
}

fn trackObj(p: std.json.ObjectMap, id: i64) std.json.ObjectMap {
    for (p.get("tracks").?.array.items) |t| if (t.object.get("id").?.integer == id) return t.object;
    unreachable;
}

const Scenario = struct {
    c: Client,
    base: []const u8,
    app: *App, // read only through atomics below; everything else goes over MCP
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = {},

    fn run(s: *Scenario) void {
        s.result = s.steps();
        if (s.result) |_| {} else |e| {
            std.debug.print("[app-ui] scenario failed: {t}\n", .{e});
            if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
        }
        s.done.store(true, .release);
    }

    fn waitSummaries(s: *Scenario) void {
        // summaries build on worker threads; give them time (2 s of audio → a few ms each)
        var i: usize = 0;
        while (i < 100 and !s.app.summaries_ready.load(.acquire)) : (i += 1) s.c.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }

    fn steps(s: *Scenario) !void {
        const c = &s.c;
        const a = c.arena;
        _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "app-ui", .version = "0" } });

        // 1. empty project
        var t = try c.tree();
        try testing.expectEqualStrings("3daw.ui-tree/1", t.get("schema").?.string);
        try testing.expect(node(t, "transport.play") != null);
        try c.shot("01-empty.png");

        // 2. build a song over MCP
        const m1 = int(try c.call("media_import", .{ .path = try std.fmt.allocPrint(a, "{s}/saw.wav", .{s.base}) }), "media");
        const m2 = int(try c.call("media_import", .{ .path = try std.fmt.allocPrint(a, "{s}/noise.wav", .{s.base}) }), "media");
        const t1 = int(try c.call("track_add", .{ .name = "Saw" }), "created");
        const t2 = int(try c.call("track_add", .{ .name = "Noise", .color = 0x44aa88 }), "created");
        const c1 = int(try c.call("clip_add", .{ .track = t1, .media = m1, .start = 0, .length = 8 * q, .name = "saw" }), "created");
        _ = int(try c.call("clip_add", .{ .track = t2, .media = m2, .start = 2 * q, .length = 4 * q, .name = "noise" }), "created");
        const c3 = int(try c.call("clip_add", .{ .track = t2, .media = m1, .start = 10 * q, .length = 6 * q, .name = "saw 2" }), "created");
        s.waitSummaries();
        t = try c.tree();
        const c1_id = try std.fmt.allocPrint(a, "arrangement.track.{d}.clip.{d}", .{ t1, c1 });
        try testing.expect(node(t, c1_id) != null);
        try c.shot("02-song.png");

        // 3. select clip 1 by clicking it, then Shift+V until its override is spectrogram (D49)
        const r = try c.call("ui_click", .{ .id = c1_id });
        try testing.expectEqualStrings(c1_id, r.get("hit").?.string);
        t = try c.tree();
        try testing.expect(state(node(t, c1_id).?, "selected").bool);
        var mode: []const u8 = "";
        var presses: usize = 0;
        while (presses < 6 and !std.mem.eql(u8, mode, "spectrogram")) : (presses += 1) {
            _ = try c.call("ui_key", .{ .key = "v", .shift = true });
            const p = try c.call("project_get", .{});
            const vm = trackObj(p, t1).get("clips").?.array.items[0].object.get("view_mode").?;
            mode = if (vm == .string) vm.string else "";
        }
        try testing.expectEqualStrings("spectrogram", mode);
        t = try c.tree();
        try testing.expectEqualStrings("spectrogram", state(node(t, c1_id).?, "view_mode").string);
        try testing.expect(state(node(t, c1_id).?, "view_override") != .null);
        try c.shot("03-spectrogram-override.png");

        // 4. mute track 2 with its M button; Cmd+Z / Cmd+Shift+Z through the UI
        const mute_id = try std.fmt.allocPrint(a, "arrangement.track.{d}.header.mute", .{t2});
        _ = try c.call("ui_click", .{ .id = mute_id });
        try testing.expect(trackObj(try c.call("project_get", .{}), t2).get("mute").?.bool);
        t = try c.tree();
        try testing.expect(state(node(t, mute_id).?, "checked").bool);
        try testing.expect(state(node(t, try std.fmt.allocPrint(a, "arrangement.track.{d}", .{t2})).?, "muted").bool);
        _ = try c.call("ui_key", .{ .key = "z", .cmd = true });
        try testing.expect(!trackObj(try c.call("project_get", .{}), t2).get("mute").?.bool);
        _ = try c.call("ui_key", .{ .key = "z", .cmd = true, .shift = true });
        try testing.expect(trackObj(try c.call("project_get", .{}), t2).get("mute").?.bool);

        // 5. EQ panel: select track 1 by its header, add EQ by the panel button, band 3 on by its chip
        _ = try c.call("ui_click", .{ .id = try std.fmt.allocPrint(a, "arrangement.track.{d}.header", .{t1}) });
        t = try c.tree();
        try testing.expect(state(node(t, try std.fmt.allocPrint(a, "arrangement.track.{d}", .{t1})).?, "selected").bool);
        try testing.expect(node(t, "device_panel.add_eq") != null);
        _ = try c.call("ui_click", .{ .id = "device_panel.add_eq" });
        const devs = trackObj(try c.call("project_get", .{}), t1).get("devices").?.array.items;
        try testing.expectEqual(@as(usize, 1), devs.len);
        const dev = devs[0].object.get("id").?.integer;
        const tog = try std.fmt.allocPrint(a, "device_panel.device.{d}.band.3.toggle", .{dev});
        _ = try c.call("ui_click", .{ .id = tog });
        const band = trackObj(try c.call("project_get", .{}), t1).get("devices").?.array.items[0].object.get("eq").?.array.items[3].object;
        try testing.expect(band.get("on").?.bool);
        // shape it over MCP (partial update) so the curve shows a clear bell
        _ = try c.call("eq_set_band", .{ .device = dev, .band = 3, .value = .{ .gain_db = 9, .q = 1.2 } });
        t = try c.tree();
        const bn = node(t, try std.fmt.allocPrint(a, "device_panel.device.{d}.band.3", .{dev})).?;
        try testing.expect(state(bn, "checked").bool);
        try c.shot("04-eq-panel.png");

        // 6. (M2) ui_drag: move clip "saw 2" right by ~4 quarters with the pointer
        t = try c.tree();
        const c3_id = try std.fmt.allocPrint(a, "arrangement.track.{d}.clip.{d}", .{ t2, c3 });
        const ppq = num(t.get("scroll").?.object.get("ppq").?);
        const b3 = node(t, c3_id).?.get("bounds").?.array.items;
        const from_x = num(b3[0]) + 20;
        const from_y = num(b3[1]) + num(b3[3]) / 2;
        const dr = try c.call("ui_drag", .{ .from = .{ .x = from_x, .y = from_y }, .to = .{ .x = from_x + 4 * ppq, .y = from_y }, .steps = 6 });
        try testing.expectEqual(from_x + 4 * ppq, num(dr.get("to").?.object.get("x").?));
        const moved = trackObj(try c.call("project_get", .{}), t2).get("clips").?.array.items[1].object;
        std.debug.print("\n[ui m2] ui_drag clip: start {d} → {d} ticks\n", .{ 10 * q, int(moved, "start") });
        try testing.expect(int(moved, "start") > 10 * q + 2 * q);

        // 7. (M2) ui_click scrolls an off-screen node into view first: mute the 40th track
        var last: i64 = 0;
        for (0..40) |_| last = int(try c.call("track_add", .{ .name = "Many" }), "created");
        t = try c.tree();
        const last_mute = try std.fmt.allocPrint(a, "arrangement.track.{d}.header.mute", .{last});
        try testing.expect(!state(node(t, last_mute).?, "visible").bool);
        const rc = try c.call("ui_click", .{ .id = last_mute });
        try testing.expect(rc.get("scrolled").? != .null);
        try testing.expect(trackObj(try c.call("project_get", .{}), last).get("mute").?.bool);
        t = try c.tree();
        try testing.expect(state(node(t, last_mute).?, "visible").bool);
        std.debug.print("[ui m2] ui_click off-screen mute: scrolled by {d:.0} px, muted\n", .{num(rc.get("scrolled").?.array.items[1])});
        try c.shot("05-m2-scrolled.png");

        // 8. (M2 D50) ⌘K: Cmd+K opens it, `o:` scopes to online sounds, Esc goes back to All
        _ = try c.call("ui_key", .{ .key = "k", .cmd = true });
        t = try c.tree();
        try testing.expect(node(t, "palette") != null);
        _ = try c.call("ui_type", .{ .text = "o:kick" });
        t = try c.tree();
        try testing.expectEqualStrings("online", state(node(t, "palette").?, "scope").string);
        try testing.expectEqualStrings("kick", node(t, "palette.field").?.get("value").?.object.get("current").?.string);
        try c.shot("06-palette-online.png");
        _ = try c.call("ui_key", .{ .key = "escape" });
        t = try c.tree();
        try testing.expectEqualStrings("all", state(node(t, "palette").?, "scope").string);
        // Esc keeps the text ("kick"): clear it, then search All for the tracks named "Many"
        for (0..4) |_| _ = try c.call("ui_key", .{ .key = "backspace" });
        _ = try c.call("ui_type", .{ .text = "many" });
        t = try c.tree();
        std.debug.print("[ui m2] All 'many': {d} results\n", .{node(t, "palette").?.get("value").?.object.get("results").?.integer});
        try testing.expect(node(t, "palette.item.0") != null);
        _ = try c.call("ui_key", .{ .key = "escape" });
        t = try c.tree();
        try testing.expect(node(t, "palette") == null);
    }
};

fn writeSaw(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) !void {
    const x = try gpa.alloc(f32, 4 * 48_000);
    defer gpa.free(x);
    for (x, 0..) |*v, i| v.* = @floatCast(0.25 * (2 * @mod(@as(f64, @floatFromInt(i)) * 110.0 / 48_000.0, 1.0) - 1));
    try io_mod.wav.writeFile(gpa, io, dir, "saw.wav", &.{x}, 48_000, .pcm24);
}

fn writeNoise(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) !void {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    const x = try gpa.alloc(f32, 2 * 44_100);
    defer gpa.free(x);
    for (x, 0..) |*v, i| {
        const env: f32 = @floatCast(@exp(-@as(f64, @floatFromInt(i % 22_050)) / 4000.0)); // two bursts
        v.* = (r.float(f32) * 2 - 1) * 0.25 * env;
    }
    try io_mod.wav.writeFile(gpa, io, dir, "noise.wav", &.{ x, x }, 44_100, .f32);
}

test "app-ui: windowed app driven over MCP (click, keys, tree, screenshots)" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    try writeSaw(gpa, io, tmp.dir);
    try writeNoise(gpa, io, tmp.dir);
    try Io.Dir.cwd().createDirPath(io, shots_dir);

    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.bufPrint(&fb, "{s}/UiTest.3daw", .{base}), .device = .none, .sample_rate = 48_000, .sound_sources = &.{}, .samples_folder = try std.fmt.allocPrint(arena_state.allocator(), "{s}/samples", .{base}), .plugins = .{ .scan = false, .marker_path = "" } });
    defer app.destroy();
    app.openWindow(.{ .float_panel = true, .width = 1280, .height = 800 }) catch |e| {
        std.debug.print("[app-ui] skipped: no window ({t})\n", .{e});
        return error.SkipZigTest;
    };

    var mailbox: mcp.Mailbox = .{};
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
    var ub: [64]u8 = undefined;
    var sc: Scenario = .{ .c = .{ .io = io, .gpa = gpa, .arena = arena_state.allocator(), .url = srv.url(&ub) }, .base = base, .app = app };
    const th = try std.Thread.spawn(.{}, Scenario.run, .{&sc});

    // UI thread: the real frame loop (MCP jobs → takes → publish → window)
    var frames: usize = 0;
    const t0 = Io.Timestamp.now(io, .awake).nanoseconds;
    while (!sc.done.load(.acquire)) : (frames += 1) {
        app.frame(&mailbox);
        app.uiStep();
        if (Io.Timestamp.now(io, .awake).nanoseconds - t0 > 60 * std.time.ns_per_s) break; // hang guard
        io.sleep(.fromMilliseconds(4), .awake) catch {};
    }
    // keep servicing while the server shuts down (a connection may wait on a job)
    var stopped: std.atomic.Value(bool) = .init(false);
    const st = try std.Thread.spawn(.{}, struct {
        fn f(s: *mcp.Server, d: *std.atomic.Value(bool)) void {
            s.stop();
            d.store(true, .release);
        }
    }.f, .{ srv, &stopped });
    while (!stopped.load(.acquire)) {
        app.frame(&mailbox);
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    st.join();
    th.join();
    std.debug.print("[app-ui] {d} UI frames\n", .{frames});
    try sc.result;
}

// D54 docked editor, opt-in (TDAW_TEST_EDITOR=1): needs a window and an installed plugin with an
// editor (Surge XT Effects CLAP; the CLAP test plugin has no GUI). Surge prints to stdout, which
// is the build runner's pipe: fd 1 goes to /dev/null while it is loaded.
extern "c" fn dup(fd: c_int) c_int;
extern "c" fn dup2(a: c_int, b: c_int) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;

test "app-ui: plugin editor docks into the window, follows the area, undocks (opt-in)" {
    if (std.c.getenv("TDAW_TEST_EDITOR") == null) return error.SkipZigTest;
    const surge = "/Library/Audio/Plug-Ins/CLAP/Surge XT Effects.clap";
    const io = testing.io;
    Io.Dir.cwd().access(io, surge, .{}) catch return error.SkipZigTest;
    const gpa = testing.allocator;
    const plugins = @import("app").plugins;
    const saved = dup(1);
    const devnull = open("/dev/null", 1);
    _ = dup2(devnull, 1);
    _ = close(devnull);
    defer {
        _ = dup2(saved, 1);
        _ = close(saved);
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const none: []const []const u8 = &.{};
    var cat = try plugins.Scanner.scan(gpa, .{ .cache_path = try std.fmt.bufPrint(&cb, "{s}/cat.json", .{base}), .vst3_dirs = none, .clap_dirs = none, .au = false, .extra = &.{.{ .format = .clap, .path = surge }} });
    defer cat.deinit();
    if (cat.plugins.items.len == 0) return error.SkipZigTest;
    const info = cat.plugins.items[0];

    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.bufPrint(&fb, "{s}/Dock.3daw", .{base}), .device = .none, .sample_rate = 48_000, .sound_sources = &.{}, .plugins = .{ .scan = false, .marker_path = "", .extra = &.{info} } });
    defer app.destroy();
    app.openWindow(.{ .float_panel = true, .width = 1280, .height = 800 }) catch return error.SkipZigTest;
    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("FX") } })).created;
    const dev = (try app.applyCommand(.{ .add_plugin = .{ .track = t, .format = .clap, .uid = core.Name.from(info.uid), .name = core.Name.from(info.name) } })).created;
    for (0..3) |_| app.uiStep();
    try testing.expect(app.engine.pluginInstance(dev) != null);

    try app.applyUiRequest(.{ .dock_editor = .{ .device = dev, .rect = .{ .x = 200, .y = 120, .w = 700, .h = 480 } } });
    for (0..10) |_| app.uiStep();
    const r1 = app.dockedRect() orelse return error.NotDocked;
    std.debug.print("\n[dock] {s} docked at {d}x{d} (+{d},{d})\n", .{ info.name, r1.w, r1.h, r1.x, r1.y });
    try testing.expectEqual(@as(f32, 200), r1.x);
    try app.applyUiRequest(.{ .dock_editor = .{ .device = dev, .rect = .{ .x = 60, .y = 300, .w = 833, .h = 680 } } }); // the area moved/grew
    for (0..10) |_| app.uiStep();
    try testing.expectEqual(@as(f32, 60), app.dockedRect().?.x);
    try app.applyUiRequest(.{ .dock_editor = .{ .device = dev, .rect = null } });
    app.uiStep();
    try testing.expect(app.dockedRect() == null);
    // sandboxed plugins never dock: they float
    _ = try app.applyCommand(.{ .set_plugin_sandbox = .{ .device = dev, .on = true } });
    for (0..3) |_| app.uiStep();
    try app.applyUiRequest(.{ .dock_editor = .{ .device = dev, .rect = .{ .x = 0, .y = 0, .w = 400, .h = 300 } } });
    try testing.expect(app.dockedRect() == null);
    app.engine.pluginInstance(dev).?.closeEditor();
}
