//! App end-to-end (`zig build test-app`): the real `App` (core.Project + History + MediaStore +
//! offline-only Engine) serviced by a "UI thread", the real MCP server on an ephemeral port, and
//! this test as an MCP HTTP client. Builds a song from two generated WAVs, round-trips it
//! through save/open, renders it over MCP and null-tests the WAV against an in-process render.
//! A second test records a take by injecting input through `Engine.processCycle` and checks it
//! lands as an undoable clip through the App's per-frame path.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io_mod = @import("io");
const engine = @import("engine");
const mcp = @import("mcp");
const App = @import("app").App;

const Io = std.Io;
const testing = std.testing;
const Stringify = std.json.Stringify;
const q = core.time.ticks_per_quarter;

// ------------------------------------------------------------------ helpers

const UiThread = struct {
    app: *App,
    mailbox: *mcp.Mailbox,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(u: *UiThread) void {
        while (!u.stop.load(.acquire)) {
            u.app.frame(u.mailbox);
            u.app.io.sleep(.fromMicroseconds(500), .awake) catch {};
        }
    }
};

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
        try testing.expectEqual(@as(u16, 200), r.status);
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
        return res.get("structuredContent").?.object;
    }

    fn callErr(c: *Client, name: []const u8, args: anytype) ![]const u8 {
        const res = try c.rpc("tools/call", .{ .name = name, .arguments = args });
        try testing.expect(res.get("isError").?.bool);
        return res.get("content").?.array.items[0].object.get("text").?.string;
    }
};

fn int(o: std.json.ObjectMap, k: []const u8) i64 {
    return o.get(k).?.integer;
}

fn num(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => std.math.nan(f64),
    };
}

fn dbfs(x: f64) f64 {
    return if (x <= 0) -400 else 20 * std.math.log10(x);
}

fn peakDiff(a: []const f32, b: []const f32) f64 {
    var w: f64 = 0;
    for (a, b) |x, y| w = @max(w, @abs(@as(f64, x) - y));
    return w;
}

fn peak(a: []const f32) f64 {
    var w: f64 = 0;
    for (a) |x| w = @max(w, @abs(@as(f64, x)));
    return w;
}

/// 110 Hz band-unlimited saw, 2 s mono at 48 kHz, peak 0.25 (−12 dBFS).
fn writeSaw(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) !void {
    const n = 2 * 48_000;
    const x = try gpa.alloc(f32, n);
    defer gpa.free(x);
    for (x, 0..) |*v, i| {
        const ph = @mod(@as(f64, @floatFromInt(i)) * 110.0 / 48_000.0, 1.0);
        v.* = @floatCast(0.25 * (2 * ph - 1));
    }
    try io_mod.wav.writeFile(gpa, io, dir, name, &.{x}, 48_000, .pcm24);
}

/// 0.5 s stereo white-noise burst at 44.1 kHz (exercises SRC), peak ≤ 0.25.
fn writeNoise(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) !void {
    const n = 22_050;
    var prng = std.Random.DefaultPrng.init(0x3DA7);
    const r = prng.random();
    const l = try gpa.alloc(f32, n);
    defer gpa.free(l);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    for (l, rr) |*a, *b| {
        a.* = (r.float(f32) * 2 - 1) * 0.25;
        b.* = (r.float(f32) * 2 - 1) * 0.25;
    }
    try io_mod.wav.writeFile(gpa, io, dir, name, &.{ l, rr }, 44_100, .f32);
}

// ------------------------------------------------------------------ tests

test "app flow: MCP builds a song, undo/redo, save/open round trip, render_offline null test" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const path = struct {
        fn f(a: std.mem.Allocator, b: []const u8, name: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/{s}", .{ b, name });
        }
    }.f;

    try writeSaw(gpa, io, tmp.dir, "saw 110.wav");
    try writeNoise(gpa, io, tmp.dir, "noise.wav");

    const app = try App.create(gpa, io, .{ .project_folder = try path(arena, base, "Song.3daw"), .device = .none, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    var ui: UiThread = .{ .app = app, .mailbox = &mailbox };
    const ui_thread = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
    var ui_running = true;
    defer if (ui_running) {
        ui.stop.store(true, .release);
        ui_thread.join();
    };
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
    var srv_running = true;
    defer if (srv_running) srv.stop();
    var ub: [64]u8 = undefined;
    var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };

    // --- handshake + catalogue
    _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "app-flow", .version = "0" } });
    try testing.expectEqual(mcp.server.tool_count, (try c.rpc("tools/list", .{})).get("tools").?.array.items.len);

    // --- import (real WAV decode + copy into Song.3daw/media)
    const m_saw = int(try c.call("media_import", .{ .path = try path(arena, base, "saw 110.wav") }), "media");
    const m_noise = int(try c.call("media_import", .{ .path = try path(arena, base, "noise.wav") }), "media");
    try testing.expectEqual(@as(i64, 1), m_saw);
    try testing.expectEqual(@as(i64, 2), m_noise);
    try tmp.dir.access(io, "Song.3daw/media/0002-noise.wav", .{});
    try testing.expectEqualStrings("FileNotFound", try c.callErr("media_import", .{ .path = try path(arena, base, "nope.wav") }));

    // --- tracks, clips, move
    const t_saw = int(try c.call("track_add", .{ .name = "Saw" }), "created");
    const t_noise = int(try c.call("track_add", .{ .name = "Noise", .color = 0x44aa88 }), "created");
    _ = int(try c.call("clip_add", .{ .track = t_saw, .media = m_saw, .start = 0, .length = 4 * q, .name = "saw A" }), "created");
    _ = int(try c.call("clip_add", .{ .track = t_noise, .media = m_noise, .start = q, .length = q }), "created");
    const c3 = int(try c.call("clip_add", .{ .track = t_noise, .media = m_saw, .start = 6 * q, .length = 2 * q, .offset = 12_000 }), "created");
    _ = try c.call("clip_move", .{ .clip = c3, .track = t_saw, .start = 5 * q });

    // --- EQ: full band, then a partial update
    const eq = int(try c.call("device_add", .{ .track = t_saw, .kind = "eq" }), "created");
    _ = try c.call("eq_set_band", .{ .device = eq, .band = 0, .value = .{ .on = true, .kind = "low_cut", .freq_hz = 80, .slope_db = 24 } });
    _ = try c.call("eq_set_band", .{ .device = eq, .band = 3, .value = .{ .on = true, .kind = "bell", .freq_hz = 1000, .gain_db = 4, .q = 1.5 } });
    _ = try c.call("eq_set_band", .{ .device = eq, .band = 3, .value = .{ .gain_db = -3 } });
    _ = try c.call("track_set_pan", .{ .track = t_noise, .pan = -0.4 });

    // --- undo / redo
    try testing.expect((try c.call("project_undo", .{})).get("undone").?.bool);
    var p = try c.call("project_get", .{});
    try testing.expectEqual(@as(f64, 0), num(p.get("tracks").?.array.items[1].object.get("pan").?));
    try testing.expect((try c.call("project_redo", .{})).get("redone").?.bool);
    p = try c.call("project_get", .{});
    {
        const tr = p.get("tracks").?.array.items;
        try testing.expectEqual(@as(usize, 2), tr.len);
        try testing.expectApproxEqAbs(@as(f64, -0.4), num(tr[1].object.get("pan").?), 1e-6);
        try testing.expectEqual(@as(usize, 2), tr[0].object.get("clips").?.array.items.len); // c3 moved onto Saw
        try testing.expectEqual(@as(usize, 1), tr[1].object.get("clips").?.array.items.len);
        const band = tr[0].object.get("devices").?.array.items[0].object.get("eq").?.array.items[3].object;
        try testing.expect(band.get("on").?.bool);
        try testing.expectEqual(@as(f64, 1000), num(band.get("freq_hz").?));
        try testing.expectEqual(@as(f64, -3), num(band.get("gain_db").?));
        try testing.expectEqual(@as(usize, 2), p.get("media").?.array.items.len);
    }
    // undo all the way back keeps the media table (imports are not undoable)
    var undos: usize = 0;
    while ((try c.call("project_undo", .{})).get("undone").?.bool) undos += 1;
    try testing.expectEqual(@as(usize, 11), undos);
    p = try c.call("project_get", .{});
    try testing.expectEqual(@as(usize, 0), p.get("tracks").?.array.items.len);
    try testing.expectEqual(@as(usize, 2), p.get("media").?.array.items.len);
    for (0..undos) |_| try testing.expect((try c.call("project_redo", .{})).get("redone").?.bool);

    // --- headless UI tools answer Unsupported; status works without a device
    try testing.expectEqualStrings("Unsupported", try c.callErr("ui_get_tree", .{}));
    _ = try c.call("transport_locate", .{ .tick = 2 * q });
    _ = try c.call("transport_loop", .{ .on = true, .start = 0, .end = 8 * q });
    const st = try c.call("status_get", .{});
    try testing.expect(!st.get("playing").?.bool);
    try testing.expect(st.get("loop").?.object.get("on").?.bool);

    // --- save as → open (replaces project, media, history)
    const saved = try path(arena, base, "Saved.3daw");
    _ = try c.call("project_save", .{ .path = saved });
    try tmp.dir.access(io, "Saved.3daw/project.json", .{});
    try tmp.dir.access(io, "Saved.3daw/media/0001-saw 110.wav", .{});
    _ = try c.call("track_add", .{ .name = "discarded by open" });
    _ = try c.call("project_open", .{ .path = saved });
    const p2 = try c.call("project_get", .{});
    try testing.expectEqual(@as(usize, 2), p2.get("tracks").?.array.items.len);
    try testing.expect(!(try c.call("project_undo", .{})).get("undone").?.bool); // history reset
    try testing.expectEqualStrings("FileNotFound", try c.callErr("project_open", .{ .path = try path(arena, base, "Missing.3daw") }));

    // --- render over MCP
    const end = 8 * q;
    const out_path = try path(arena, base, "render.wav");
    _ = try c.call("render_offline", .{ .start = 0, .end = end, .path = out_path });
    var rendered = try io_mod.wav.readFile(gpa, io, tmp.dir, "render.wav");
    defer rendered.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), rendered.channels.len);
    try testing.expectEqual(@as(usize, 4 * 48_000), rendered.frames());

    // reference 1: the saved folder loaded fresh from disk, rendered in-process
    {
        var fp = try io_mod.project_file.load(gpa, io, tmp.dir, "Saved.3daw");
        defer fp.deinit(gpa);
        var store = io_mod.MediaStore.init(gpa, io);
        defer store.deinit();
        try testing.expectEqual(@as(usize, 0), try io_mod.project_file.loadMedia(gpa, io, tmp.dir, "Saved.3daw", &fp, &store));
        const ref = try engine.renderToBuffers(gpa, &fp, &store, .{ .start = 0, .end = end });
        defer for (ref) |ch| gpa.free(ch);
        const d = @max(peakDiff(rendered.channels[0], ref[0]), peakDiff(rendered.channels[1], ref[1]));
        const pk = @max(peak(ref[0]), peak(ref[1]));
        std.debug.print("[app] render_offline vs fresh-load render: null {d:.1} dBFS (signal peak {d:.1} dBFS)\n", .{ dbfs(d), dbfs(pk) });
        try testing.expect(dbfs(d) <= -120);
        try testing.expect(dbfs(pk) > -30); // not a trivially silent null
    }

    // stop MCP and the UI thread, then reference 2: the live App state
    srv.stop();
    srv_running = false;
    ui.stop.store(true, .release);
    ui_thread.join();
    ui_running = false;
    {
        const ref = try engine.renderToBuffers(gpa, &app.project, app.media, .{ .start = 0, .end = end });
        defer for (ref) |ch| gpa.free(ch);
        const d = @max(peakDiff(rendered.channels[0], ref[0]), peakDiff(rendered.channels[1], ref[1]));
        try testing.expect(dbfs(d) <= -120);
        // the noise clip panned left: left channel louder over its span
        const s0: usize = 24_000;
        try testing.expect(peak(ref[0][s0..][0..24_000]) > peak(ref[1][s0..][0..24_000]));
    }
    try testing.expect(std.mem.endsWith(u8, app.folder, "Saved.3daw"));
    try testing.expectEqual(app.project.revision, app.published_rev.?);
}

test "app: a recorded take lands as an undoable clip through the App frame path" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const folder = try std.fmt.bufPrint(&fb, "{s}/Rec.3daw", .{base});

    const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};

    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Mic") } })).created;
    _ = try app.applyCommand(.{ .set_track_arm = .{ .track = t, .on = true } });
    _ = try app.applyCommand(.{ .set_track_input = .{ .track = t, .input = 1 } });
    try app.transport(.{ .locate = 2 * q });
    try app.transport(.{ .record = true });

    // inject input as the IOProc would (WS-A's test pattern)
    const frames = 6 * 512 + 33;
    const in0 = try gpa.alloc(f32, frames);
    defer gpa.free(in0);
    const in1 = try gpa.alloc(f32, frames);
    defer gpa.free(in1);
    @memset(in0, 0.9); // other channel: must not be recorded
    for (in1, 0..) |*v, i| v.* = @floatCast(0.2 * @sin(2 * std.math.pi * 330.0 * @as(f64, @floatFromInt(i)) / 48_000.0));
    var out_l: [512]f32 = undefined;
    var out_r: [512]f32 = undefined;
    var pos: usize = 0;
    while (pos < frames) {
        const n = @min(512, frames - pos);
        app.engine.processCycle(&.{ in0[pos..][0..n], in1[pos..][0..n] }, out_l[0..n], out_r[0..n]);
        pos += n;
    }
    try testing.expect(app.status().recording);
    try app.transport(.{ .record = false });
    app.engine.processCycle(&.{}, out_l[0..64], out_r[0..64]);

    // the App's frame drains takes → Take.commit → History.do(add_clip) → publish
    var waited: usize = 0;
    while (app.project.tracks.items[0].clips.items.len == 0 and waited < 2000) : (waited += 5) {
        app.frame(&mailbox);
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    const clips = app.project.tracks.items[0].clips.items;
    try testing.expectEqual(@as(usize, 1), clips.len);
    try testing.expectEqual(2 * q, clips[0].start);
    try testing.expectEqual(@as(u64, 0), app.take_errors);
    try testing.expectEqual(@as(usize, 1), app.project.media.items.len);
    try testing.expectEqual(@as(u64, frames), app.project.media.items[0].frames);
    try testing.expectEqual(app.project.revision, app.published_rev.?);
    try tmp.dir.access(io, "Rec.3daw/media/rec-0001-t1.wav", .{});

    // undoable as a clip; the media stays registered
    try testing.expect(try app.undo());
    try testing.expectEqual(@as(usize, 0), app.project.tracks.items[0].clips.items.len);
    try testing.expectEqual(@as(usize, 1), app.project.media.items.len);
    try testing.expect(try app.redo());
    try testing.expectEqual(@as(usize, 1), app.project.tracks.items[0].clips.items.len);

    // it plays back what was recorded (24-bit quantised)
    _ = try app.applyCommand(.{ .set_track_arm = .{ .track = t, .on = false } });
    const out = try engine.renderToBuffers(gpa, &app.project, app.media, .{ .start = 2 * q });
    defer for (out) |ch| gpa.free(ch);
    try testing.expectEqual(@as(usize, frames), out[0].len);
    const pg = dsp.panGain(0);
    var worst: f64 = 0;
    for (out[0], in1) |a, b| worst = @max(worst, @abs(@as(f64, a) - b * pg[0]));
    try testing.expect(worst <= 1.0 / 8388608.0);
}

// ------------------------------------------------------------------ M2 gaps (WS-F)

const CountingUi = struct {
    app: *App,
    mailbox: *mcp.Mailbox,
    stop: std.atomic.Value(bool) = .init(false),
    frames: std.atomic.Value(u64) = .init(0),

    fn run(u: *CountingUi) void {
        while (!u.stop.load(.acquire)) {
            u.app.frame(u.mailbox);
            _ = u.frames.fetchAdd(1, .release);
            u.app.io.sleep(.fromMicroseconds(500), .awake) catch {};
        }
    }
};

const Bg = struct {
    c: *Client,
    name: []const u8,
    args: std.json.Value,
    err: ?anyerror = null,
    ms: f64 = 0,

    fn run(b: *Bg) void {
        const t0 = Io.Timestamp.now(b.c.io, .awake).nanoseconds;
        _ = b.c.call(b.name, b.args) catch |e| {
            b.err = e;
        };
        b.ms = @as(f64, @floatFromInt(Io.Timestamp.now(b.c.io, .awake).nanoseconds - t0)) / 1e6;
    }
};

test "app M2: render/save/open run off the UI thread with progress; project_new; fades + M2 tools round-trip and null-test" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const path = struct {
        fn f(a: std.mem.Allocator, b: []const u8, name: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/{s}", .{ b, name });
        }
    }.f;
    try writeSaw(gpa, io, tmp.dir, "saw.wav");

    const app = try App.create(gpa, io, .{ .project_folder = try path(arena, base, "Long.3daw"), .device = .none, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    var ui: CountingUi = .{ .app = app, .mailbox = &mailbox };
    const ui_thread = try std.Thread.spawn(.{}, CountingUi.run, .{&ui});
    var ui_running = true;
    defer if (ui_running) {
        ui.stop.store(true, .release);
        ui_thread.join();
    };
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
    var srv_running = true;
    defer if (srv_running) srv.stop();
    var ub: [64]u8 = undefined;
    var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
    _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "app-m2", .version = "0" } });

    // --- M2 command tools exist under their names
    {
        const tools = (try c.rpc("tools/list", .{})).get("tools").?.array.items;
        for ([_][]const u8{ "clip_set_fades", "plugin_add", "plugin_set_state", "plugin_set_sandbox", "shape_set", "lane_add", "lane_set_on", "lane_remove", "ui_drag", "project_new" }) |want| {
            const found = for (tools) |t| {
                if (std.mem.eql(u8, t.object.get("name").?.string, want)) break true;
            } else false;
            if (!found) std.debug.print("missing tool {s}\n", .{want});
            try testing.expect(found);
        }
    }

    // --- a song: 4 tracks × 30 two-second clips with fades + an EQ each (60 s, long enough to watch)
    const m = int(try c.call("media_import", .{ .path = try path(arena, base, "saw.wav") }), "media");
    var first_clip: i64 = 0;
    var first_track: i64 = 0;
    for (0..4) |ti| {
        const t = int(try c.call("track_add", .{ .name = "T" }), "created");
        if (ti == 0) first_track = t;
        const eq = int(try c.call("device_add", .{ .track = t, .kind = "eq" }), "created");
        _ = try c.call("eq_set_band", .{ .device = eq, .band = 0, .value = .{ .on = true, .kind = "bell", .freq_hz = 300 + 100 * @as(f64, @floatFromInt(ti)), .gain_db = 3 } });
        for (0..30) |k| {
            const cl = int(try c.call("clip_add", .{ .track = t, .media = m, .start = @as(i64, @intCast(k)) * 4 * q, .length = 4 * q }), "created");
            if (ti == 0 and k == 0) first_clip = cl;
            _ = try c.call("clip_set_fades", .{ .clip = cl, .fade_in = q / 4, .fade_out = q / 2, .shape = "s_curve" });
        }
    }
    try testing.expectEqualStrings("BadValue", try c.callErr("clip_set_fades", .{ .clip = first_clip, .fade_in = 3 * q, .fade_out = 2 * q }));
    // the other M2 fields, so the save/open round trip carries them
    const shaper = int(try c.call("device_add", .{ .track = first_track, .kind = "shaper" }), "created");
    _ = try c.call("shape_set", .{ .target = shaper, .shape = .{ .target = "pan", .rate = "eighth", .points = .{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = 1, .bend = 0.4 }, .{ .x = 1, .y = 0 } } } });
    const plug = int(try c.call("plugin_add", .{ .track = first_track, .format = "clap", .uid = "org.example.gain", .name = "Gain" }), "created");
    _ = try c.call("plugin_set_state", .{ .device = plug, .state_path = "plugins/abc.bin" });
    const lane = int(try c.call("lane_add", .{ .track = first_track, .clip = first_clip, .target = "filter_cutoff" }), "created");
    _ = try c.call("lane_set_on", .{ .lane = lane, .on = false });
    {
        const p = try c.call("project_get", .{});
        const t0 = p.get("tracks").?.array.items[0].object;
        const c0 = t0.get("clips").?.array.items[0].object;
        try testing.expectEqual(@as(i64, q / 4), int(c0, "fade_in"));
        try testing.expectEqualStrings("s_curve", c0.get("fade_shape").?.string);
        const sh = t0.get("devices").?.array.items[1].object.get("shape").?.object;
        try testing.expectEqual(@as(usize, 3), sh.get("points").?.array.items.len); // only the used points
        try testing.expectEqualStrings("plugins/abc.bin", t0.get("devices").?.array.items[2].object.get("plugin").?.object.get("state_path").?.string);
        try testing.expect(!t0.get("lanes").?.array.items[0].object.get("on").?.bool);
    }

    // --- render_offline on a worker: the call blocks its client, frames keep running, status shows progress
    const out_path = try path(arena, base, "long.wav");
    var render_args: std.json.ObjectMap = .empty;
    try render_args.put(arena, "start", .{ .integer = 0 });
    try render_args.put(arena, "end", .{ .integer = 120 * q });
    try render_args.put(arena, "path", .{ .string = out_path });
    var bc_arena = std.heap.ArenaAllocator.init(gpa);
    defer bc_arena.deinit();
    var bc: Client = .{ .io = io, .gpa = gpa, .arena = bc_arena.allocator(), .url = c.url };
    var bg: Bg = .{ .c = &bc, .name = "render_offline", .args = .{ .object = render_args } };
    const frames0 = ui.frames.load(.acquire);
    const bg_thread = try std.Thread.spawn(.{}, Bg.run, .{&bg});
    var saw_job = false;
    var mid_progress: ?f64 = null;
    var edited_during = false;
    var polls: usize = 0;
    while (polls < 20_000) : (polls += 1) {
        const st = try c.call("status_get", .{});
        if (st.get("job")) |j| if (j == .object) {
            saw_job = true;
            try testing.expectEqualStrings("render_offline", j.object.get("kind").?.string);
            const pr = num(j.object.get("progress").?);
            if (pr > 0 and pr < 1 and mid_progress == null) mid_progress = pr;
            if (!edited_during) {
                // edits still apply while the render runs (and do not leak into it)
                _ = try c.call("track_set_gain", .{ .track = first_track, .db = -60 });
                edited_during = true;
            }
            try io.sleep(.fromMilliseconds(2), .awake);
            continue;
        };
        if (saw_job) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    bg_thread.join();
    if (bg.err) |e| return e;
    const frames_during = ui.frames.load(.acquire) - frames0;
    std.debug.print("\n[app m2] render_offline 60 s: {d:.0} ms, {d} UI frames meanwhile, first mid-job progress {?d:.3}\n", .{ bg.ms, frames_during, mid_progress });
    try testing.expect(saw_job);
    try testing.expect(mid_progress != null);
    try testing.expect(edited_during);
    try testing.expect(frames_during > 10);
    _ = try c.call("project_undo", .{}); // gain back to 0 dB
    const after = (try c.call("status_get", .{})).get("job");
    try testing.expect(after == null or after.? == .null);

    // --- save as + open (both on the worker), then null-test the render (made before the gain edit)
    const saved = try path(arena, base, "M2.3daw");
    _ = try c.call("project_save", .{ .path = saved });
    _ = try c.call("project_open", .{ .path = saved });
    {
        var rendered = try io_mod.wav.readFile(gpa, io, tmp.dir, "long.wav");
        defer rendered.deinit(gpa);
        try testing.expectEqual(@as(usize, 60 * 48_000), rendered.frames());
        var fp = try io_mod.project_file.load(gpa, io, tmp.dir, "M2.3daw");
        defer fp.deinit(gpa);
        try testing.expectEqual(@as(core.Tick, q / 2), fp.tracks.items[0].clips.items[0].fade_out);
        try testing.expectEqual(@as(usize, 1), fp.tracks.items[0].lanes.items.len);
        try testing.expectEqual(@as(u8, 3), fp.tracks.items[0].devices.items[1].shape.n);
        var store = io_mod.MediaStore.init(gpa, io);
        defer store.deinit();
        _ = try io_mod.project_file.loadMedia(gpa, io, tmp.dir, "M2.3daw", &fp, &store);
        const ref = try engine.renderToBuffers(gpa, &fp, &store, .{ .start = 0, .end = 120 * q });
        defer for (ref) |ch| gpa.free(ch);
        const d = @max(peakDiff(rendered.channels[0], ref[0]), peakDiff(rendered.channels[1], ref[1]));
        std.debug.print("[app m2] fades song: render vs saved-folder render null {d:.1} dBFS (peak {d:.1} dBFS)\n", .{ dbfs(d), dbfs(peak(ref[0])) });
        try testing.expect(dbfs(d) <= -120);
        try testing.expect(dbfs(peak(ref[0])) > -30);
        try testing.expectEqual(@as(f32, 0), ref[0][0]); // s-curve fade-in starts at silence
    }

    // --- project_new: replaces project + media; the old store is freed (no device → right away)
    try testing.expectEqualStrings("AlreadyExists", try c.callErr("project_new", .{ .path = saved }));
    const fresh = try path(arena, base, "Fresh.3daw");
    try testing.expectEqualStrings(fresh, (try c.call("project_new", .{ .path = fresh })).get("path").?.string);
    {
        const p = try c.call("project_get", .{});
        try testing.expectEqual(@as(usize, 0), p.get("tracks").?.array.items.len);
        try testing.expectEqual(@as(usize, 0), p.get("media").?.array.items.len);
        try testing.expect(!(try c.call("project_undo", .{})).get("undone").?.bool);
    }
    const auto = (try c.call("project_new", .{})).get("path").?.string;
    try testing.expect(std.mem.endsWith(u8, auto, "/Untitled-1.3daw"));

    srv.stop();
    srv_running = false;
    ui.stop.store(true, .release);
    ui_thread.join();
    ui_running = false;
    try testing.expectEqual(@as(usize, 0), app.retiring.items.len); // open + 2 × new: every replaced store freed
    try testing.expect(std.mem.endsWith(u8, app.folder, "/Untitled-1.3daw"));
}

test "app M2: long jobs queue one at a time; status reports queued" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    try writeSaw(gpa, io, tmp.dir, "saw.wav");
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Q.3daw", .{base}), .device = .none, .sample_rate = 48_000 });
    defer app.destroy();
    const m = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base}));
    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("A") } })).created;
    _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = m, .start = 0, .length = 4 * q } });

    // three jobs posted directly (no server): render, save, render
    var jobs: [3]mcp.Job = .{
        .{ .req = .{ .render_offline = .{ .range = .{ .start = 0, .end = 400 * q }, .path = try std.fmt.allocPrint(arena, "{s}/a.wav", .{base}) } }, .arena = arena },
        .{ .req = .{ .save = try std.fmt.allocPrint(arena, "{s}/Q2.3daw", .{base}) }, .arena = arena },
        .{ .req = .{ .render_offline = .{ .range = .{ .start = 0, .end = 0 }, .path = "unused.wav" } }, .arena = arena }, // BadValue when it starts
    };
    var mailbox: mcp.Mailbox = .{};
    for (&jobs) |*j| try mailbox.post(io, j);
    app.frame(&mailbox);
    try testing.expect(jobs[0].deferred and jobs[1].deferred and jobs[2].deferred);
    const st = app.status();
    try testing.expectEqualStrings("render_offline", st.job.?.kind);
    try testing.expectEqual(@as(u32, 2), st.job.?.queued);
    var n: usize = 0;
    while (app.longBusy() and n < 60_000) : (n += 1) {
        app.frame(&mailbox);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    for (&jobs) |*j| try testing.expect(j.done.isSet());
    try testing.expect(jobs[0].result == .json);
    try testing.expect(jobs[1].result == .json);
    try testing.expectEqualStrings("BadValue", jobs[2].result.err);
    try tmp.dir.access(io, "Q2.3daw/project.json", .{});
    try tmp.dir.access(io, "Q2.3daw/media/0001-saw.wav", .{});
    try testing.expect(std.mem.endsWith(u8, app.folder, "Q2.3daw"));
}

test "app M2: old $TMPDIR session folders are cleaned on start" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const old_ns: i96 = Io.Clock.real.now(io).nanoseconds - 8 * 24 * 3600 * std.time.ns_per_s;
    const old: Io.Timestamp = .{ .nanoseconds = old_ns };
    // pids far above macOS's pid_max (99998), so never alive
    for ([_][]const u8{ "session-999901", "session-999902", "session-999903" }) |s| {
        var b: [64]u8 = undefined;
        const pj = try std.fmt.bufPrint(&b, "{s}/Untitled.3daw/project.json", .{s});
        try tmp.dir.createDirPath(io, std.fs.path.dirname(pj).?);
        try tmp.dir.writeFile(io, .{ .sub_path = pj, .data = "{}" });
    }
    try tmp.dir.createDirPath(io, "not-a-session");
    // 999901: everything old → removed. 999902: project saved recently → kept. 999903: own pid → kept.
    for ([_][]const u8{ "session-999901/Untitled.3daw/project.json", "session-999901/Untitled.3daw", "session-999901", "session-999902/Untitled.3daw", "session-999902", "session-999903/Untitled.3daw/project.json", "session-999903/Untitled.3daw", "session-999903", "not-a-session" }) |sp|
        try tmp.dir.setTimestamps(io, sp, .{ .access_timestamp = .{ .new = old }, .modify_timestamp = .{ .new = old } });
    try testing.expectEqual(@as(usize, 1), App.cleanOldSessions(io, base, 7 * 24 * 3600, 999903));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "session-999901", .{}));
    try tmp.dir.access(io, "session-999902/Untitled.3daw/project.json", .{});
    try tmp.dir.access(io, "session-999903", .{});
    try tmp.dir.access(io, "not-a-session", .{});
    try testing.expectEqual(@as(usize, 0), App.cleanOldSessions(io, "/nonexistent/3daw", 1, 1));
}

// ------------------------------------------------------------------ M2 phase B: ⌘K, sounds, .als, credits

const sounds = @import("sounds");
const ui_types = @import("app").ui.types;

const Sink = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(ui_types.PaletteItem) = .empty,

    fn init(gpa: std.mem.Allocator) Sink {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }
    fn deinit(s: *Sink) void {
        s.items.deinit(s.gpa);
        s.arena.deinit();
    }
    fn add(ctx: *anyopaque, it: ui_types.PaletteItem) void {
        const s: *Sink = @ptrCast(@alignCast(ctx));
        var c = it;
        c.title = s.arena.allocator().dupe(u8, it.title) catch return;
        c.detail = s.arena.allocator().dupe(u8, it.detail) catch return;
        s.items.append(s.gpa, c) catch {};
    }
    fn query(s: *Sink, app: *App, text: []const u8) void {
        s.items.clearRetainingCapacity();
        const sink: ui_types.PaletteSink = .{ .ctx = s, .addFn = add };
        app.pal.query(text, &sink);
    }
    fn find(s: *Sink, section: ui_types.PaletteSection, title: []const u8) ?ui_types.PaletteItem {
        for (s.items.items) |it| if (it.section == section and std.mem.indexOf(u8, it.title, title) != null) return it;
        return null;
    }
};

fn pump(app: *App, mailbox: *mcp.Mailbox, cond: *const fn (*App) bool) !void {
    var n: usize = 0;
    while (!cond(app)) : (n += 1) {
        if (n > 20_000) return error.Timeout;
        app.frame(mailbox);
        try app.io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn pumpJob(app: *App, mailbox: *mcp.Mailbox, job: *mcp.Job) !void {
    var n: usize = 0;
    while (!job.done.isSet()) : (n += 1) {
        if (n > 20_000) return error.Timeout;
        app.frame(mailbox);
        try app.io.sleep(.fromMilliseconds(1), .awake);
    }
    if (job.result == .err) {
        std.debug.print("job failed: {s}\n", .{job.result.err});
        return error.JobFailed;
    }
}

fn soundsIdle(app: *App) bool {
    return !app.sounds.busy() and app.sounds.tasksRunning() == 0;
}
fn longIdle(app: *App) bool {
    return !app.longBusy();
}

test "app M2-B: ⌘K sounds from a local source: search, preview, drop with licence, credits on render; actions, devices, tempo" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];

    // the fake library: one CC BY-NC kick (sidecar) and one own recording (no sidecar)
    try tmp.dir.createDirPath(io, "lib/drums");
    try writeSaw(gpa, io, tmp.dir, "lib/drums/Big Kick.wav");
    try writeSaw(gpa, io, tmp.dir, "lib/drums/my snare.wav");
    {
        var lic: sounds.Licence = .{ .licence_id = "", .licence_url = "", .author = "kickmaker", .title = "Big Kick", .source = "freesound", .source_id = "42", .landing_url = "https://freesound.org/people/kickmaker/sounds/42/", .attribution = "", .quality = .original };
        lic.setTerms(sounds.licence.normalise("by-nc", "4.0", ""));
        var ld = try tmp.dir.openDir(io, "lib/drums", .{});
        defer ld.close(io);
        try lic.writeSidecar(gpa, io, ld, "Big Kick.wav");
    }
    var libdir = try tmp.dir.openDir(io, "lib", .{ .iterate = true });
    defer libdir.close(io);
    var local: sounds.Local = .{ .io = io, .gpa = gpa, .dir = libdir, .path = try std.fmt.allocPrint(arena, "{s}/lib", .{base}) };
    const srcs = [_]sounds.Source{local.asSource()};

    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/K.3daw", .{base}), .device = .none, .sample_rate = 48_000, .sound_sources = &srcs });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    var sink = Sink.init(gpa);
    defer sink.deinit();
    const drums = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Drums") } })).created;

    // --- search streams in after the debounce; the UI re-queries on the revision change
    sink.query(app, "kick");
    const rev0 = app.pal.provider().revision(app.pal.provider().ctx);
    try pump(app, &mailbox, soundsIdle);
    try testing.expect(app.pal.provider().revision(app.pal.provider().ctx) != rev0);
    sink.query(app, "kick");
    const kick = sink.find(.sound, "Big Kick") orelse return error.NoSound;
    try testing.expectEqual(ui_types.Licence.cc_by_nc, kick.licence.?);
    try testing.expectEqualStrings("kickmaker", kick.detail);
    try testing.expect(sink.find(.sound, "snare") == null);
    sink.query(app, "snare");
    try pump(app, &mailbox, soundsIdle);
    sink.query(app, "snare");
    try testing.expectEqual(ui_types.Licence.cc0, sink.find(.sound, "my snare").?.licence.?); // own material
    sink.query(app, "kick");
    try pump(app, &mailbox, soundsIdle);
    sink.query(app, "kick");
    const k2 = sink.find(.sound, "Big Kick").?;

    // --- preview: decoded (AudioToolbox) and played through the engine's preview voice at −12 dB
    try app.applyUiRequest(.{ .preview = .{ .key = k2.key } });
    try pump(app, &mailbox, soundsIdle);
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    app.engine.processCycle(&.{}, &l, &r);
    try testing.expect(app.engine.previewLeft() > 90_000);
    try testing.expect(peak(&l) > 0.01 and peak(&l) <= 0.25 * dsp.dbToLin(-12) + 1e-4);
    try app.applyUiRequest(.preview_stop);
    app.engine.processCycle(&.{}, &l, &r);
    try testing.expectEqual(@as(u64, 0), app.engine.previewLeft());

    // --- drop onto Drums at beat 2, and onto empty space (new track named after the sound)
    try app.applyUiRequest(.{ .palette_drop = .{ .section = .sound, .key = k2.key, .track = drums, .at = 2 * q } });
    try pump(app, &mailbox, soundsIdle);
    try app.applyUiRequest(.{ .palette_drop = .{ .section = .sound, .key = k2.key, .track = null, .at = 0 } });
    try pump(app, &mailbox, soundsIdle);
    try testing.expectEqual(@as(usize, 2), app.project.tracks.items.len);
    const dc = app.project.tracks.items[0].clips.items;
    try testing.expectEqual(@as(usize, 1), dc.len);
    try testing.expectEqual(@as(core.Tick, 2 * q), dc[0].start);
    try testing.expectEqualStrings("Big Kick", dc[0].name.slice());
    try testing.expectEqualStrings("Big Kick", app.project.tracks.items[1].name.slice());
    try tmp.dir.access(io, "K.3daw/media/0001-Big Kick.wav.licence.json", .{});
    try testing.expect(std.mem.indexOf(u8, app.message(), "Big Kick") != null);

    // --- render: CREDITS.txt next to the WAV, NC warning in the result
    var job: mcp.Job = .{ .req = .{ .render_offline = .{ .range = .{ .start = 0, .end = 8 * q }, .path = try std.fmt.allocPrint(arena, "{s}/out/mix.wav", .{base}) } }, .arena = arena };
    try tmp.dir.createDirPath(io, "out");
    try mailbox.post(io, &job);
    try pumpJob(app, &mailbox, &job);
    const res = try std.json.parseFromSliceLeaky(std.json.Value, arena, job.result.json, .{});
    const cr = res.object.get("credits").?.object;
    try testing.expectEqual(@as(i64, 2), cr.get("sounds").?.integer); // both clips, same sound
    try testing.expectEqualStrings("warn", cr.get("worst").?.string);
    try testing.expectEqual(@as(usize, 1), cr.get("warnings").?.array.items.len);
    try testing.expect(cr.get("warnings").?.array.items[0].object.get("reasons").?.object.get("noncommercial").?.bool);
    const credits_txt = try tmp.dir.readFileAlloc(io, "out/CREDITS.txt", arena, .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, credits_txt, "Big Kick") != null);
    try testing.expect(std.mem.indexOf(u8, credits_txt, "kickmaker") != null);
    std.debug.print("\n[app ⌘K] sound drop + render: {s}\n", .{app.message()});

    // --- devices, actions, tracks
    sink.query(app, "shaper");
    try app.applyUiRequest(.{ .palette_run = .{ .section = .device, .key = sink.find(.device, "Shaper").?.key, .track = drums } });
    try testing.expectEqual(core.project.DeviceKind.shaper, app.project.tracks.items[0].devices.items[0].kind);
    sink.query(app, "tempo 140");
    const ta = sink.find(.action, "Set tempo").?;
    try testing.expect(sink.find(.sound, "") == null); // argument actions don't search sounds
    try app.applyUiRequest(.{ .palette_run = .{ .section = .action, .key = ta.key, .track = null } });
    try testing.expectEqual(@as(f64, 140), app.project.tempo_bpm);
    sink.query(app, "drums");
    try testing.expect(sink.find(.track, "Drums") != null);
    sink.query(app, "new track");
    try app.applyUiRequest(.{ .palette_run = .{ .section = .action, .key = sink.find(.action, "New track").?.key, .track = null } });
    try testing.expectEqual(@as(usize, 3), app.project.tracks.items.len);
    sink.query(app, "");
    try testing.expect(sink.find(.action, "Play") != null and sink.find(.device, "EQ") != null);
    try app.applyUiRequest(.{ .copy_text = .{ .text = "headless: ignored" } });
    try app.applyUiRequest(.share);
    try testing.expect(std.mem.indexOf(u8, app.message(), "not yet") != null);
}

test "app M2-B: .als → new project through project_open_als (R10 fixture) and the ⌘K/drop path" {
    const io = testing.io;
    const gpa = testing.allocator;
    const fixture = "experiments/R10-formats/fixtures/taigidechted.als";
    Io.Dir.cwd().access(io, fixture, .{}) catch return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Start.3daw", .{base}), .device = .none, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};

    // MCP job (what project_open_als posts)
    var job: mcp.Job = .{ .req = .{ .open_als = .{ .path = fixture } }, .arena = arena };
    try mailbox.post(io, &job);
    try pumpJob(app, &mailbox, &job);
    const res = try std.json.parseFromSliceLeaky(std.json.Value, arena, job.result.json, .{});
    try testing.expectEqual(@as(i64, 2), res.object.get("tracks").?.integer);
    try testing.expectEqualStrings("Ableton Live 12.2.7", res.object.get("creator").?.string);
    {
        // the set's one sample: missing in a clean checkout, found (and copied) where the set lives
        const counts = res.object.get("counts").?.object;
        const found = counts.get("media_copied").?.integer + counts.get("media_converted").?.integer;
        try testing.expectEqual(@as(i64, 1), found + @as(i64, @intCast(res.object.get("missing").?.array.items.len)));
    }
    try testing.expect(res.object.get("skipped").?.array.items.len > 0); // returns, devices, take lanes…
    try testing.expect(std.mem.endsWith(u8, app.folder, "/taigidechted.3daw"));
    try tmp.dir.access(io, "taigidechted.3daw/project.json", .{});
    try testing.expectEqual(@as(usize, 2), app.project.tracks.items.len);
    try testing.expectEqualStrings("1-Audio", app.project.tracks.items[0].name.slice());
    try testing.expect(std.mem.startsWith(u8, app.message(), "Imported taigidechted.als"));
    std.debug.print("\n[app als] {s}\n", .{app.message()});

    // the window's file-drop path (.import with an .als) → a second folder, " 2"
    var ap: [std.fs.max_path_bytes]u8 = undefined;
    const abs = try Io.Dir.cwd().realPathFile(io, fixture, &ap);
    try app.applyUiRequest(.{ .import = .{ .paths = &.{ap[0..abs]}, .track = null, .at = 0 } });
    try pump(app, &mailbox, longIdle);
    try testing.expect(std.mem.endsWith(u8, app.folder, "/taigidechted 2.3daw"));
    try testing.expectEqual(@as(usize, 0), app.ui_jobs.items.len); // UI-owned job freed
}
