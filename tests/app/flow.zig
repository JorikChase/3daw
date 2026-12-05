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
