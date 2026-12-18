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
const app_mod = @import("app");
const App = app_mod.App;

const Io = std.Io;
const no_scan: app_mod.plugin_ctl.Options = .{ .scan = false, .marker_path = "" };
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

    const app = try App.create(gpa, io, .{ .project_folder = try path(arena, base, "Song.3daw"), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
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
        try testing.expectEqual(@as(usize, 3), tr.len); // + the main track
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
    try testing.expectEqual(@as(usize, 1), p.get("tracks").?.array.items.len); // the main track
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
    try testing.expectEqual(@as(usize, 3), p2.get("tracks").?.array.items.len); // + the main track
    try testing.expectEqualStrings("Saved", p2.get("name").?.string); // Save As names it after the file
    try testing.expect(!(try c.call("project_undo", .{})).get("undone").?.bool); // history reset
    try testing.expectEqualStrings("FileNotFound", try c.callErr("project_open", .{ .path = try path(arena, base, "Missing.3daw") }));

    // --- D71: export as an Ableton set over MCP; the set imports back with the same tracks/clips
    {
        const set_path = try path(arena, base, "Live Set/Song.als");
        const ex = try c.call("project_export_als", .{ .path = set_path });
        try testing.expectEqual(@as(i64, 2), int(ex, "tracks")); // + Live's Main
        try testing.expectEqual(@as(i64, 3), int(ex, "audio_clips"));
        var back = try io_mod.als.importAlsOpts(gpa, io, set_path, try path(arena, base, "unused.3daw"), .{ .media = .locate_only });
        defer back.deinit(gpa);
        try testing.expectEqual(@as(usize, 3), back.project.tracks.items.len); // Saw, Noise, Main
        try testing.expectEqualStrings("Saw", back.project.tracks.items[0].name.slice());
        try testing.expectEqual(@as(usize, 2), back.project.tracks.items[0].clips.items.len);
        try testing.expectEqual(@as(usize, 1), back.report.counts.eq8_imported);
        try testing.expectEqual(@as(usize, 0), back.report.counts.media_missing); // found via the relative/absolute path
    }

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

    const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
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
    var rb: [64]u8 = undefined;
    try tmp.dir.access(io, try std.fmt.bufPrint(&rb, "Rec.3daw/media/rec-0001-t{d}.wav", .{t}), .{});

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

    const app = try App.create(gpa, io, .{ .project_folder = try path(arena, base, "Long.3daw"), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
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
        try testing.expectEqual(@as(usize, 1), p.get("tracks").?.array.items.len); // the main track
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
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Q.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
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
    // One service pass with no time budget: a frame's 2 ms budget can run out on a loaded machine
    // after the first job starts, leaving the others in the mailbox. No frame runs in between, so
    // the first job stays the running one (pollLong only runs in `frame`) whatever its speed.
    _ = mcp.service(&mailbox, io, mcp.Host.of(App, app), .{ .max_ns = std.math.maxInt(i96) });
    try testing.expect(jobs[0].deferred and jobs[1].deferred and jobs[2].deferred);
    const st = app.status();
    try testing.expectEqualStrings("render_offline", st.job.?.kind);
    try testing.expectEqual(@as(u32, 2), st.job.?.queued);
    // wait on the state (all three done), with a generous cap
    const deadline = Io.Timestamp.now(io, .awake).nanoseconds + 300 * std.time.ns_per_s;
    while (app.longBusy() and Io.Timestamp.now(io, .awake).nanoseconds < deadline) {
        app.frame(&mailbox);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(!app.longBusy());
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

    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/K.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .sound_sources = &srcs });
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
    try testing.expectEqual(@as(usize, 3), app.project.tracks.items.len); // + the main track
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
    // D62: "Shaper: Crush" adds a module to that shaper device
    sink.query(app, "shaper crush");
    try app.applyUiRequest(.{ .palette_run = .{ .section = .device, .key = sink.find(.device, "Shaper: Crush").?.key, .track = drums } });
    const hosted = app.project.tracks.items[0].lanes.items;
    try testing.expectEqual(@as(usize, 1), hosted.len);
    try testing.expectEqual(app.project.tracks.items[0].devices.items[0].id, hosted[0].host);
    try testing.expectEqual(core.project.ShapeTarget.crush, hosted[0].shape.target);
    // D63: "Curve: Trance gate" lands on the track's shaper device (no selection in headless)
    sink.query(app, "curve trance");
    try app.applyUiRequest(.{ .palette_run = .{ .section = .device, .key = sink.find(.device, "Curve: Trance gate").?.key, .track = drums } });
    try testing.expectEqual(@as(u8, 16), app.project.tracks.items[0].devices.items[0].shape.n);
    sink.query(app, "tempo 140");
    const ta = sink.find(.action, "Set tempo").?;
    try testing.expect(sink.find(.sound, "") == null); // argument actions don't search sounds
    try app.applyUiRequest(.{ .palette_run = .{ .section = .action, .key = ta.key, .track = null } });
    try testing.expectEqual(@as(f64, 140), app.project.tempo_bpm);
    sink.query(app, "drums");
    try testing.expect(sink.find(.track, "Drums") != null);
    sink.query(app, "new track");
    try app.applyUiRequest(.{ .palette_run = .{ .section = .action, .key = sink.find(.action, "New track").?.key, .track = null } });
    try testing.expectEqual(@as(usize, 4), app.project.tracks.items.len); // + the main track
    sink.query(app, "");
    try testing.expect(sink.find(.action, "Play") != null and sink.find(.device, "EQ") != null);
    try app.applyUiRequest(.{ .copy_text = .{ .text = "headless: ignored" } });
    try app.applyUiRequest(.{ .open_plugin_editor = .{ .device = 1 } });
    try testing.expect(std.mem.indexOf(u8, app.message(), "not loaded") != null);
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
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Start.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};

    // MCP job (what project_open_als posts)
    var job: mcp.Job = .{ .req = .{ .open_als = .{ .path = fixture } }, .arena = arena };
    try mailbox.post(io, &job);
    try pumpJob(app, &mailbox, &job);
    const res = try std.json.parseFromSliceLeaky(std.json.Value, arena, job.result.json, .{});
    try testing.expectEqual(@as(i64, 5), res.object.get("tracks").?.integer); // M4: 2 audio + 2 returns + main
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
    try testing.expectEqual(@as(usize, 5), app.project.tracks.items.len); // M4: + 2 return tracks + main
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

// ------------------------------------------------------------------ M2 phase B2: co-editing

const collab = @import("collab");

test "app co-edit: a peer's out-of-range write is sanitized before the engine sees it" {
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

    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Host.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .collab_network = .offline, .user_id = "host", .user_name = "Host" });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    const m = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base}));
    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Saw") } })).created;
    _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = m, .start = 0, .length = 4 * q } });
    const lane = (try app.applyCommand(.{ .add_shaper_lane = .{ .track = t } })).created;
    _ = try app.sessionShare(arena); // offline: no ticket, but every edit now goes through the doc
    try testing.expectEqual(app_mod.Role.host, app.role);
    _ = try app.applyCommand(.{ .set_track_gain = .{ .track = t, .db = -6 } });

    // an authenticated but hostile peer edits the document directly (no core validation)
    const evil = try collab.Session.createWith(gpa, try std.fmt.allocPrint(arena, "{s}/Evil.3daw", .{base}), .{ .user_id = "evil", .name = "Evil" }, .{ .network = .offline });
    defer evil.close();
    {
        const up = try app.session.?.exportUpdates();
        defer gpa.free(up);
        try evil.importUpdates(up);
    }
    var before: core.Project = .{};
    defer before.deinit(gpa);
    _ = try evil.materialize(&before);
    var after = try before.clone(gpa);
    defer after.deinit(gpa);
    const et = &after.tracks.items[0];
    et.gain_db = std.math.nan(f32);
    et.pan = 40;
    et.clips.items[0].fade_in = 1 << 50;
    et.lanes.items[0].shape.depth = 9;
    var ops: collab.schema.Ops = .{ .gpa = gpa };
    defer ops.deinit();
    try collab.schema.diff(gpa, &before, &after, &ops);
    try testing.expect(collab.ffi.c3d_apply(evil.h, ops.buf.items.ptr, ops.buf.items.len, "u:evil\x1f") == 0);
    {
        const up = try evil.exportUpdates();
        defer gpa.free(up);
        // first line (WS-M M3): libcollab validates incoming ops and drops the whole update
        app.session.?.importUpdates(up) catch {};
    }
    app.frame(&mailbox);
    if (app.session.?.rejectedCount() > 0) {
        std.debug.print("\n[collab] hostile write rejected by libcollab ({d} update(s)); app state untouched\n", .{app.session.?.rejectedCount()});
        try testing.expectEqual(@as(f32, -6), app.project.tracks.items[0].gain_db);
        // second line: the app's sanitizer on a state that slipped through (simulated here)
        app.project.tracks.items[0].gain_db = std.math.nan(f32);
        app.project.tracks.items[0].pan = 40;
        app.project.tracks.items[0].clips.items[0].fade_in = 1 << 50;
        app.project.tracks.items[0].lanes.items[0].shape.depth = 9;
        app.sanitized += app_mod.sanitize.sanitize(&app.project);
    }

    const tr = &app.project.tracks.items[0];
    std.debug.print("\n[collab] hostile write: {d} value(s) clamped; gain {d}, pan {d}, fade_in {d}\n", .{ app.sanitized, tr.gain_db, tr.pan, tr.clips.items[0].fade_in });
    try testing.expect(app.sanitized >= 3);
    try testing.expect(std.math.isFinite(tr.gain_db) and tr.gain_db >= -150 and tr.gain_db <= 24);
    try testing.expectEqual(@as(f32, 1), tr.pan);
    try testing.expect(tr.clips.items[0].fade_in <= tr.clips.items[0].length);
    try testing.expect(app.project.findLane(lane) != null and tr.lanes.items[0].shape.valid());
    // the engine's view renders finite audio
    const out = try engine.renderToBuffers(gpa, &app.project, app.media, .{ .start = 0, .end = 4 * q });
    defer for (out) |ch| gpa.free(ch);
    for (out[0], out[1]) |v, w| try testing.expect(std.math.isFinite(v) and std.math.isFinite(w));
    try testing.expect(peak(out[1]) > 0.01); // pan clamped to hard right

    // undo goes to the session (per-user; covered in the two-App test), then back to local History
    _ = try app.undo();
    try app.sessionLeave();
    try testing.expectEqual(app_mod.Role.none, app.role);
    _ = try app.applyCommand(.{ .rename_track = .{ .track = t, .name = core.Name.from("local again") } });
    try testing.expect(try app.undo()); // local History again
}

fn stripRevision(a: std.mem.Allocator, o: std.json.ObjectMap) ![]const u8 {
    var c = try o.clone(a);
    _ = c.orderedRemove("revision");
    return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = c }, .{});
}

test "app co-edit: two Apps share over iroh (local), edit concurrently via MCP, media by hash, converge, per-user undo" {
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
    try writeNoise(gpa, io, tmp.dir, "noise.wav");

    const host = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/a/Song.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .collab_network = .local, .user_id = "ana", .user_name = "Ana" });
    defer host.destroy();
    const guest = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/b/Empty.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .collab_network = .local, .user_id = "ben", .user_name = "Ben" });
    defer guest.destroy();
    var mb_a: mcp.Mailbox = .{};
    var mb_b: mcp.Mailbox = .{};
    var ua: UiThread = .{ .app = host, .mailbox = &mb_a };
    var ub_: UiThread = .{ .app = guest, .mailbox = &mb_b };
    const ta = try std.Thread.spawn(.{}, UiThread.run, .{&ua});
    const tb = try std.Thread.spawn(.{}, UiThread.run, .{&ub_});
    var running = true;
    defer if (running) {
        ua.stop.store(true, .release);
        ub_.stop.store(true, .release);
        ta.join();
        tb.join();
    };
    const sa = try mcp.Server.start(gpa, io, &mb_a, .{ .port = 0 });
    var sa_on = true;
    defer if (sa_on) sa.stop();
    const sb = try mcp.Server.start(gpa, io, &mb_b, .{ .port = 0 });
    var sb_on = true;
    defer if (sb_on) sb.stop();
    var ub1: [64]u8 = undefined;
    var ub2: [64]u8 = undefined;
    var a: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = sa.url(&ub1) };
    var b: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = sb.url(&ub2) };
    _ = try a.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "a", .version = "0" } });
    _ = try b.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "b", .version = "0" } });

    // host has a song before sharing
    const m1 = int(try a.call("media_import", .{ .path = try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base}) }), "media");
    const t1 = int(try a.call("track_add", .{ .name = "Saw" }), "created");
    _ = try a.call("clip_add", .{ .track = t1, .media = m1, .start = 0, .length = 4 * q });

    const ticket = (try a.call("session_share", .{})).get("ticket").?.string;
    try testing.expect(std.mem.startsWith(u8, ticket, "3daw1."));
    try testing.expectEqualStrings("host", (try a.call("session_status", .{})).get("role").?.string);
    const t0 = Io.Timestamp.now(io, .awake).nanoseconds;
    _ = try b.call("session_join", .{ .ticket = ticket, .folder = try std.fmt.allocPrint(arena, "{s}/b/Joined.3daw", .{base}) });
    std.debug.print("\n[co-edit] join took {d} ms\n", .{@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds - t0, std.time.ns_per_ms)});
    try testing.expectEqualStrings("guest", (try b.call("session_status", .{})).get("role").?.string);

    // concurrent edits on both sides; the host imports more media
    const tb1 = int(try b.call("track_add", .{ .name = "Ben's" }), "created");
    const ta2 = int(try a.call("track_add", .{ .name = "Ana's" }), "created");
    const m2 = int(try a.call("media_import", .{ .path = try std.fmt.allocPrint(arena, "{s}/noise.wav", .{base}) }), "media");
    _ = try a.call("clip_add", .{ .track = ta2, .media = m2, .start = q, .length = q });
    _ = try b.call("track_set_pan", .{ .track = t1, .pan = -0.5 });
    _ = try a.call("track_set_gain", .{ .track = t1, .db = -3 });

    // media arrives at the guest (by hash) and is loaded
    var tries: usize = 0;
    while (tries < 2000) : (tries += 1) {
        const st = try b.call("session_status", .{});
        var all = st.get("media").?.array.items.len == 2;
        for (st.get("media").?.array.items) |md| all = all and md.object.get("loaded").?.bool;
        if (all) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(tries < 2000);
    _ = try b.call("clip_add", .{ .track = tb1, .media = m2, .start = 2 * q, .length = q }); // guest uses host media

    // converge: identical project JSON (doc revision aside)
    var same = false;
    tries = 0;
    var ja: []const u8 = "";
    var jb: []const u8 = "";
    while (tries < 2000 and !same) : (tries += 1) {
        ja = try stripRevision(arena, try a.call("project_get", .{}));
        jb = try stripRevision(arena, try b.call("project_get", .{}));
        same = std.mem.eql(u8, ja, jb);
        if (!same) try io.sleep(.fromMilliseconds(5), .awake);
    }
    if (!same) std.debug.print("A: {s}\nB: {s}\n", .{ ja, jb });
    try testing.expect(same);
    const p = try a.call("project_get", .{});
    try testing.expectEqual(@as(usize, 4), p.get("tracks").?.array.items.len); // + the main track
    try testing.expectEqual(@as(f64, -0.5), num(trackPan(p, t1)));

    // per-user undo: Ana's undo reverts Ana's last edit (gain), never Ben's pan
    try testing.expect((try a.call("project_undo", .{})).get("undone").?.bool);
    tries = 0;
    while (tries < 2000) : (tries += 1) {
        const pb2 = try b.call("project_get", .{});
        if (num(trackField(pb2, t1, "gain_db")) == 0) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    const pb2 = try b.call("project_get", .{});
    try testing.expectEqual(@as(f64, 0), num(trackField(pb2, t1, "gain_db")));
    try testing.expectEqual(@as(f64, -0.5), num(trackField(pb2, t1, "pan")));
    const peers = (try a.call("session_status", .{})).get("peers").?.array.items;
    try testing.expectEqual(@as(usize, 2), peers.len);
    // review diagnostics: build ids exchanged, RTT measured through the session
    {
        var rtt: ?f64 = null;
        var bid: []const u8 = "";
        var n: usize = 0;
        while (n < 600 and rtt == null) : (n += 1) {
            const st = try a.call("session_status", .{});
            for (st.get("peers").?.array.items) |pp| if (std.mem.eql(u8, pp.object.get("user_id").?.string, "ben")) {
                if (pp.object.get("rtt_ms").? != .null) rtt = num(pp.object.get("rtt_ms").?);
                if (pp.object.get("build_id").? == .string) bid = pp.object.get("build_id").?.string;
            };
            if (rtt == null) try io.sleep(.fromMilliseconds(10), .awake);
        }
        std.debug.print("[co-edit] RTT host↔guest {?d:.2} ms, guest build {s}\n", .{ rtt, bid });
        try testing.expect(rtt != null and rtt.? >= 0 and rtt.? < 1000);
        try testing.expectEqualStrings(app_mod.build_id, bid);
        try testing.expectEqualStrings(app_mod.build_id, (try a.call("status_get", .{})).get("build_id").?.string);
        try testing.expect(std.mem.indexOf(u8, (try a.call("session_status", .{})).get("connection").?.object.get("summary").?.string, "connected") != null);
    }

    // guest renders the shared song (with host media) = host render
    const ra = try std.fmt.allocPrint(arena, "{s}/a.wav", .{base});
    const rb = try std.fmt.allocPrint(arena, "{s}/b.wav", .{base});
    _ = try a.call("render_offline", .{ .start = 0, .end = 4 * q, .path = ra });
    _ = try b.call("render_offline", .{ .start = 0, .end = 4 * q, .path = rb });
    var wa = try io_mod.wav.readFile(gpa, io, tmp.dir, "a.wav");
    defer wa.deinit(gpa);
    var wb = try io_mod.wav.readFile(gpa, io, tmp.dir, "b.wav");
    defer wb.deinit(gpa);
    try testing.expectEqualSlices(f32, wa.channels[0], wb.channels[0]);
    try testing.expect(peak(wa.channels[0]) > 0.01);

    _ = try b.call("session_leave", .{});
    try testing.expectEqualStrings("none", (try b.call("session_status", .{})).get("role").?.string);
    _ = try b.call("track_add", .{ .name = "solo again" }); // local now; host unaffected
    sa.stop();
    sa_on = false;
    sb.stop();
    sb_on = false;
    ua.stop.store(true, .release);
    ub_.stop.store(true, .release);
    ta.join();
    tb.join();
    running = false;
    try testing.expectEqual(@as(usize, 4), host.project.tracks.items.len); // + the main track
    try testing.expectEqual(@as(usize, 5), guest.project.tracks.items.len);
}

fn trackField(p: std.json.ObjectMap, id: i64, field: []const u8) std.json.Value {
    for (p.get("tracks").?.array.items) |t| if (t.object.get("id").?.integer == id) return t.object.get(field).?;
    return .null;
}

fn trackPan(p: std.json.ObjectMap, id: i64) std.json.Value {
    return trackField(p, id, "pan");
}

// ------------------------------------------------------------------ M2 phase B3: plugins

const plugins = @import("plugins");
const app_test = @import("app_test");

fn testplugInfo() plugins.Info {
    return .{ .format = .clap, .uid = "com.3daw.test.delay-gain", .name = "3DAW Test Delay-Gain", .vendor = "3DAW", .path = app_test.testplug };
}

test "app plugins: plugin_add over MCP, PDC render, params, state saved and restored, ⌘K plugin row" {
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
    const extra = [_]plugins.Info{testplugInfo()};
    const marker = try std.fmt.allocPrint(arena, "{s}/crashed-plugins.json", .{base});
    const popts: app_mod.plugin_ctl.Options = .{ .scan = false, .marker_path = marker, .extra = &extra };
    const folder = try std.fmt.allocPrint(arena, "{s}/P.3daw", .{base});
    var saved_state: []u8 = &.{};
    defer gpa.free(saved_state);
    {
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = popts });
        defer app.destroy();
        var mailbox: mcp.Mailbox = .{};
        var ui: UiThread = .{ .app = app, .mailbox = &mailbox };
        const th = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
        const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
        var ub: [64]u8 = undefined;
        var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
        _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "p", .version = "0" } });
        const m = int(try c.call("media_import", .{ .path = try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base}) }), "media");
        const dry = int(try c.call("track_add", .{ .name = "Dry" }), "created");
        const wet = int(try c.call("track_add", .{ .name = "Wet" }), "created");
        _ = try c.call("clip_add", .{ .track = dry, .media = m, .start = 0, .length = 4 * q });
        _ = try c.call("clip_add", .{ .track = wet, .media = m, .start = 0, .length = 4 * q });
        const dev = int(try c.call("plugin_add", .{ .track = wet, .format = "clap", .uid = "com.3daw.test.delay-gain", .name = "Delay-Gain" }), "created");
        const out = try std.fmt.allocPrint(arena, "{s}/pdc.wav", .{base});
        _ = try c.call("render_offline", .{ .start = 0, .end = 4 * q, .path = out });
        srv.stop();
        ui.stop.store(true, .release);
        th.join();

        // loaded in process, marker written, latency compensated (the two tracks add in phase)
        try testing.expectEqual(@as(u32, 64), app.engine.latency());
        const inst = app.engine.pluginInstance(@intCast(dev)).?;
        try testing.expect(!inst.isSandboxed());
        // markers are written only by the crash handler now (WS-P per-thread marker)
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "crashed-plugins.json", .{}));
        var w = try io_mod.wav.readFile(gpa, io, tmp.dir, "pdc.wav");
        defer w.deinit(gpa);
        const ref = try engine.renderToBuffers(gpa, &app.project, app.media, .{ .start = 0, .end = 4 * q }); // no plugins loaded: both dry
        defer for (ref) |ch| gpa.free(ch);
        const d = peakDiff(w.channels[0], ref[0]);
        std.debug.print("\n[plugins] PDC render (plugin track vs dry, in phase) null vs dry×2: {d:.1} dBFS\n", .{dbfs(d)});
        try testing.expect(dbfs(d) <= -120);

        // generic parameters (UI provider), normalized → plugin range
        const prov = app.plugs.provider();
        try testing.expect(prov.count(prov.ctx, @intCast(dev)) >= 3);
        try testing.expectEqualStrings("Gain", prov.get(prov.ctx, @intCast(dev), 0).?.name);
        try app.applyUiRequest(.{ .plugin_param = .{ .device = @intCast(dev), .param = 1, .value = 0.25, .gesture = .change } });
        var l: [256]f32 = undefined;
        var r: [256]f32 = undefined;
        app.engine.processCycle(&.{}, &l, &r); // the queued value applies at the next block
        app.frame(&mailbox);
        try testing.expectApproxEqAbs(@as(f32, 0.25), prov.get(prov.ctx, @intCast(dev), 0).?.value, 1e-6); // 0.5 of 0..2

        // save writes plugins/<hash>.bin and records it
        var job: mcp.Job = .{ .req = .{ .save = folder }, .arena = arena };
        try mailbox.post(io, &job);
        try pumpJob(app, &mailbox, &job);
        const sp = app.project.tracks.items[1].devices.items[0].plugin.state_path.slice();
        try testing.expect(std.mem.startsWith(u8, sp, "plugins/"));
        saved_state = try inst.getState(gpa);

        // ⌘K: the plugin shows in Devices & Plugins
        var sink = Sink.init(gpa);
        defer sink.deinit();
        const ssink: ui_types.PaletteSink = .{ .ctx = &sink, .addFn = Sink.add };
        app.pal.queryScoped("delay", .devices, &ssink);
        try testing.expect(sink.find(.plugin, "Delay-Gain") != null);
        sink.items.clearRetainingCapacity();
        app.pal.queryScoped("delay", .all, &ssink);
        try testing.expect(sink.find(.plugin, "Delay-Gain") != null);
        try testing.expect(sink.find(.sound, "") == null); // online never in All
    }
    // clean exit cleared the crash markers
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "crashed-plugins.json", .{}));

    // reopen: state restored from plugins/<hash>.bin into a fresh instance
    {
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = popts });
        defer app.destroy();
        const dev = app.project.tracks.items[1].devices.items[0].id;
        const st = try app.engine.pluginInstance(dev).?.getState(gpa);
        defer gpa.free(st);
        try testing.expectEqualSlices(u8, saved_state, st);
    }

    // D46: the app died while the plugin was loaded in process → next launch loads it sandboxed
    // and records sandbox=true; a sandboxed crash → silence + an error on the status line
    try tmp.dir.writeFile(io, .{ .sub_path = "crashed-plugins.json", .data = "[\"com.3daw.test.delay-gain\"]" });
    {
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = popts });
        defer app.destroy();
        var mailbox: mcp.Mailbox = .{};
        const dev = app.project.tracks.items[1].devices.items[0].id;
        try testing.expect(app.engine.pluginInstance(dev).?.isSandboxed());
        app.frame(&mailbox); // applies set_plugin_sandbox
        try testing.expect(app.project.tracks.items[1].devices.items[0].plugin.sandbox);
        try testing.expect(app.engine.pluginInstance(dev).?.isSandboxed());
        try testing.expectEqual(app_mod.ui.types.Severity.warn, app.severity());
        // make it crash (test plugin param 2) and run a block
        try app.applyUiRequest(.{ .plugin_param = .{ .device = dev, .param = 2, .value = 1, .gesture = .change } });
        var l: [256]f32 = undefined;
        var r: [256]f32 = undefined;
        var n: usize = 0;
        while (!app.engine.pluginInstance(dev).?.crashed() and n < 200) : (n += 1) {
            app.engine.processCycle(&.{}, &l, &r);
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        app.frame(&mailbox);
        try testing.expectEqual(app_mod.ui.types.Severity.err, app.severity());
        try testing.expect(std.mem.indexOf(u8, app.message(), "crashed") != null);
        std.debug.print("[plugins] sandboxed crash → {s}\n", .{app.message()});
        app.engine.processCycle(&.{}, &l, &r);
        for (l) |v| try testing.expect(std.math.isFinite(v));
    }
}

// ------------------------------------------------------------------ M3: automation recording, panels

test "app M3: touch recording from a UI drag (thinned, one undo step); panels get/set/suggest" {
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
    const extra = [_]plugins.Info{testplugInfo()};
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/R.3daw", .{base}), .device = .none, .sample_rate = 48_000, .plugins = .{ .scan = false, .marker_path = "", .extra = &extra }, .panels_dir = try std.fmt.allocPrint(arena, "{s}/panels-user", .{base}) });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    const m = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base}));
    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Saw") } })).created;
    _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = m, .start = 0, .length = 4 * q } });

    try app.autoRecord(true, .touch);
    try app.transport(.play);
    var l: [240]f32 = undefined; // 5 ms
    var r: [240]f32 = undefined;
    app.engine.processCycle(&.{}, &l, &r);
    const undo_depth = app.history.undo_stack.items.len;
    for (0..50) |i| {
        const db: f32 = -20 + @as(f32, @floatFromInt(i)) * 0.4;
        try app.applyUiRequest(.{ .edit = .{ .cmd = .{ .set_track_gain = .{ .track = t, .db = db } }, .coalesce = 0x77 } });
        app.engine.processCycle(&.{}, &l, &r);
    }
    try io.sleep(.fromMilliseconds(200), .awake);
    app.frame(&mailbox); // gesture ended → final value written
    const tr = &app.project.tracks.items[0];
    try testing.expectEqual(@as(usize, 1), tr.auto_lanes.items.len);
    const pts = tr.auto_points.items;
    std.debug.print("\n[rec] 50 drag values over 250 ms → {d} points (≤ 1 / 10 ms + final)\n", .{pts.len});
    try testing.expect(pts.len >= 20 and pts.len <= 28);
    for (pts[1..], pts[0 .. pts.len - 1]) |b, a| try testing.expect(b.tick > a.tick and b.value >= a.value);
    try testing.expectApproxEqAbs(engine.automation.fromReal(.gain_db, -20 + 49 * 0.4), pts[pts.len - 1].value, 1e-5);
    try testing.expectEqual(undo_depth + 1, app.history.undo_stack.items.len); // one undo step
    try testing.expect(try app.undo());
    try testing.expectEqual(@as(usize, 0), app.project.tracks.items[0].auto_lanes.items.len);
    try testing.expectEqual(@as(f32, 0), app.project.tracks.items[0].gain_db);

    // panels: invalid → line numbers, valid → user file, get finds it; suggest from the live plugin
    const uid = "com.3daw.test.delay-gain";
    _ = try app.applyCommand(.{ .add_plugin = .{ .track = t, .format = .clap, .uid = core.Name.from(uid) } });
    const call = struct {
        fn f(ap: *App, a: std.mem.Allocator, req: mcp.PanelRequest) !std.json.ObjectMap {
            var aw: Io.Writer.Allocating = .init(a);
            var s: Stringify = .{ .writer = &aw.writer };
            try ap.panel(req, a, &s);
            return (try std.json.parseFromSliceLeaky(std.json.Value, a, aw.written(), .{})).object;
        }
    }.f;
    try testing.expect(!(try call(app, arena, .{ .op = .get, .uid = uid })).get("found").?.bool);
    const bad = try call(app, arena, .{ .op = .set, .uid = uid, .zon = ".{\n .plugin = \"com.3daw.test.delay-gain\",\n .sections = .{ .{ .widgets = .{ .{ .dial = .{ .param = 1 } } } } },\n}" });
    try testing.expect(!bad.get("ok").?.bool);
    std.debug.print("[panels] invalid ZON → {s}\n", .{bad.get("errors").?.string});
    try testing.expect(std.mem.startsWith(u8, bad.get("errors").?.string, "3:"));
    const sug = try call(app, arena, .{ .op = .suggest, .uid = uid });
    try testing.expect(sug.get("groups").?.array.items.len >= 1);
    const ok = try call(app, arena, .{ .op = .set, .uid = uid, .zon = sug.get("zon").?.string });
    try testing.expect(ok.get("ok").?.bool);
    const got = try call(app, arena, .{ .op = .get, .uid = uid });
    try testing.expectEqualStrings("user", got.get("scope").?.string);
    try testing.expectEqualStrings(sug.get("zon").?.string, got.get("zon").?.string);
    _ = try call(app, arena, .{ .op = .set, .uid = uid, .zon = sug.get("zon").?.string, .scope = .project });
    try testing.expectEqualStrings("project", (try call(app, arena, .{ .op = .get, .uid = uid })).get("scope").?.string);

    // a knob turned in the plugin's own editor (test plugin: P_TOUCH makes it report
    // begin/change/end on Gain) → drained after idle → recorded like a UI drag
    const dev = app.project.tracks.items[0].devices.items[0].id;
    try app.applyUiRequest(.{ .plugin_param = .{ .device = dev, .param = TOUCH_PARAM, .value = 1, .gesture = .change } });
    var tries: usize = 0;
    while (tries < 50 and autorecLane(app, dev) == null) : (tries += 1) {
        app.engine.processCycle(&.{}, &l, &r);
        app.frame(&mailbox);
    }
    const lane_id = autorecLane(app, dev) orelse return error.NoLaneFromPluginTouch;
    // headless: docking needs a window (the request answers with a warning, nothing breaks)
    try app.applyUiRequest(.{ .dock_editor = .{ .device = dev, .rect = .{ .x = 0, .y = 0, .w = 300, .h = 200 } } });
    try testing.expect(std.mem.indexOf(u8, app.message(), "not docked") != null and app.dockedRect() == null);
    try app.applyUiRequest(.{ .dock_editor = .{ .device = dev, .rect = null } });
    var npts: usize = 0;
    for (app.project.tracks.items[0].auto_points.items) |pt| npts += @intFromBool(pt.lane == lane_id);
    std.debug.print("[rec] plugin editor gesture on Gain → lane with {d} point(s)\n", .{npts});
    try testing.expect(npts >= 1);
}

const TOUCH_PARAM: u32 = 5;

fn autorecLane(app: *App, dev: core.Id) ?core.Id {
    for (app.project.tracks.items[0].auto_lanes.items) |l| if (l.addr.owner == dev and l.addr.param == 1) return l.id;
    return null;
}

// ------------------------------------------------------------------ .als plug-ins (installed)

test "installed: .als plug-ins load with the settings saved in Live (VST3 + AU)" {
    const io = testing.io;
    const gpa = testing.allocator;
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.SkipZigTest);
    // Jorik's own sets (not in the repo): ShaperBox 3 as VST3 and as AU, Ozone 12 as AU.
    // aquarius: ShaperBox 3 saved as VST2 in Live, loaded as the installed VST3 with its chunk
    const sets = [_][]const u8{ "Desktop/sound/aishteru Project/aishteru.als", "Desktop/sound/jamai Project/jamai.als", "Desktop/sound/fallen angels Project/fallen angels.als", "Desktop/sound/aquarius Project/aquarius.als" };
    var h = plugins.Host.init(gpa, null);
    defer h.deinit();
    const installed = try gpa.alloc(io_mod.als.Installed, h.catalog.plugins.items.len);
    defer gpa.free(installed);
    for (h.catalog.plugins.items, installed) |i, *o| o.* = .{ .format = i.format, .uid = i.uid, .name = i.name };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var checked: usize = 0;
    var changed_total: usize = 0;
    for (sets, 0..) |rel, si| {
        var ab: [std.fs.max_path_bytes]u8 = undefined;
        const als = try std.fmt.bufPrint(&ab, "{s}/{s}", .{ home, rel });
        Io.Dir.cwd().access(io, als, .{}) catch continue;
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        const folder = try std.fmt.bufPrint(&fb, "{s}/S{d}.3daw", .{ base, si });
        var r2 = try io_mod.als.importAlsOpts(gpa, io, als, folder, .{ .installed = installed });
        defer r2.deinit(gpa);
        for (r2.report.plugins) |pn| {
            if (h.find(pn.format, pn.uid) == null) continue;
            var ref: core.project.PluginRef = .{ .format = pn.format, .uid = core.Name.from(pn.uid), .name = core.Name.from(pn.name) };
            const loc = r2.project.findDevice(pn.device) orelse return error.DeviceMissing;
            ref.state_path = r2.project.tracks.items[loc.track].devices.items[loc.device].plugin.state_path;
            if (!pn.state) {
                std.debug.print("  {s}: {s} [{t}] loads with defaults (no transferable state)\n", .{ std.fs.path.basename(als), pn.name, pn.format });
                continue;
            }
            var sb: [std.fs.max_path_bytes]u8 = undefined;
            const sp = try std.fmt.bufPrint(&sb, "{s}/{s}", .{ folder, ref.state_path.slice() });
            const blob = try Io.Dir.cwd().readFileAlloc(io, sp, gpa, .limited(256 << 20));
            defer gpa.free(blob);

            var fresh = try h.load(gpa, ref, 48_000, 512);
            defer fresh.deinit();
            var live = try h.load(gpa, ref, 48_000, 512);
            defer live.deinit();
            try live.setState(blob);
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = try fresh.params(arena.allocator());
            const b = try live.params(arena.allocator());
            var changed: usize = 0;
            for (a, b) |pa, pbv| {
                if (@abs(pa.value - pbv.value) > 1e-4) changed += 1;
            }
            std.debug.print("  {s}: {s} [{t}] state {d} B, {d}/{d} params differ from a fresh instance\n", .{ std.fs.path.basename(als), pn.name, pn.format, blob.len, changed, b.len });
            checked += 1;
            changed_total += changed;
        }
    }
    if (checked == 0) return error.SkipZigTest;
    try testing.expect(changed_total > 0);
}

// ------------------------------------------------------------------ M4: MIDI

fn synthInfo() plugins.Info {
    return .{ .format = .clap, .uid = "com.3daw.test.synth", .name = "3DAW Test Synth", .vendor = "3DAW", .path = app_test.testplug, .is_instrument = true, .n_in = 0 };
}

test "app M4: MIDI over MCP — instrument, clip, notes, expression; render plays them on time; undo; save/open; ⌘K instrument slot" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const extra = [_]plugins.Info{synthInfo()};
    const popts: app_mod.plugin_ctl.Options = .{ .scan = false, .marker_path = "", .extra = &extra };
    const folder = try std.fmt.allocPrint(arena, "{s}/Midi.3daw", .{base});
    var notes_before: usize = 0;
    {
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = popts });
        defer app.destroy();
        var mailbox: mcp.Mailbox = .{};
        var ui: UiThread = .{ .app = app, .mailbox = &mailbox };
        const th = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
        const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
        var ub: [64]u8 = undefined;
        var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
        _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "m", .version = "0" } });
        const t = int(try c.call("track_add", .{ .name = "Keys", .kind = "midi" }), "created");
        const inst = int(try c.call("instrument_set", .{ .track = t, .format = "clap", .uid = "com.3daw.test.synth", .name = "Synth" }), "created");
        const clip = int(try c.call("midi_clip_add", .{ .track = t, .start = 4 * q, .length = 4 * q, .name = "riff" }), "created");
        const n1 = int(try c.call("note_add", .{ .clip = clip, .tick = 0, .length = q, .key = 69, .velocity = 1.0 }), "created");
        const n2 = int(try c.call("note_add", .{ .clip = clip, .tick = q, .length = q, .key = 60, .velocity = 0.5 }), "created");
        _ = try c.call("note_set_expression", .{ .note = n2, .bend = 12.0, .pan = -1.0 });
        _ = try c.call("note_move", .{ .note = n1, .tick = q / 2, .key = 69 });
        _ = try c.call("note_resize", .{ .note = n1, .tick = q / 2, .length = q / 2 });
        _ = try c.callErr("note_add", .{ .clip = clip, .tick = 0, .length = q, .key = 200 });
        // a throwaway note, then undo removes it again
        _ = try c.call("note_add", .{ .clip = clip, .tick = 2 * q, .length = q, .key = 72 });
        _ = try c.call("project_undo", .{});
        const pj = try c.call("project_get", .{});
        const tr = pj.get("tracks").?.array.items[0].object;
        try testing.expectEqualStrings("midi", tr.get("kind").?.string);
        try testing.expectEqual(@as(usize, 2), tr.get("notes").?.array.items.len);
        try testing.expectEqual(@as(usize, 1), tr.get("midi_clips").?.array.items.len);
        try testing.expect(tr.get("devices").?.array.items[0].object.get("instrument").?.bool);
        const out = try std.fmt.allocPrint(arena, "{s}/midi.wav", .{base});
        _ = try c.call("render_offline", .{ .start = 0, .end = 8 * q, .path = out });
        srv.stop();
        ui.stop.store(true, .release);
        th.join();

        try testing.expect(app.engine.pluginInstance(@intCast(inst)) != null);
        var w = try io_mod.wav.readFile(gpa, io, tmp.dir, "midi.wav");
        defer w.deinit(gpa);
        // note 1 at beat 4.5 = 2.25 s @120 → sample 108000; note 2 (hard left) at beat 5 = 120000
        const l = w.channels[0];
        const r = w.channels[1];
        var first: ?usize = null;
        for (l, 0..) |v, i| if (v != 0) {
            first = i;
            break;
        };
        std.debug.print("\n[midi] MCP song: first sound at sample {?d} (note at 108000), peak {d:.3}\n", .{ first, dsp.meter.peak(l) });
        try testing.expectEqual(@as(?usize, 108_000), first);
        for (l[108_000 + 12_000 .. 120_000]) |v| try testing.expectEqual(@as(f32, 0), v); // n1 ended at beat 5
        try testing.expect(dsp.meter.peak(l[120_000..144_000]) > 0.05);
        try testing.expect(dsp.meter.peak(r[120_000..144_000]) == 0); // pan -1: right silent
        notes_before = app.project.tracks.items[0].notes.items.len;

        // ⌘K: an instrument plugin goes into the instrument slot of the selected track
        const t2 = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Two") } })).created;
        try app.pal.run(.plugin, 0, t2, null);
        const tr2 = app.project.findTrack(t2).?;
        try testing.expectEqual(core.TrackKind.midi, tr2.kind);
        try testing.expect(tr2.devices.items[0].instrument);

        // ⌘K "Export stems" with no path: the folder dialog. Headless = the stub; nothing
        // queued = cancelled (never blocks), and the user is told (polish-3; it closed silently)
        {
            var nsink = Sink.init(gpa);
            defer nsink.deinit();
            app.pal.queryScoped("stems", .all, &.{ .ctx = &nsink, .addFn = Sink.add });
            const asks = app_mod.file_dialog.asks;
            try app.pal.run(.action, @intFromEnum(app_mod.palette.Action.export_stems), t2, null);
            try testing.expect(std.mem.indexOf(u8, app.message(), "no file chosen") != null);
            try testing.expectEqual(asks + 1, app_mod.file_dialog.asks);
            try testing.expect(!app_mod.file_dialog.last_ask.?.save and app_mod.file_dialog.last_ask.?.kind == .export_folder);
        }
        // ⌘K "Export song as MIDI file" with no path: the save dialog's answer, extension added
        {
            app.pal.text.clearRetainingCapacity();
            const want = try std.fmt.allocPrint(arena, "{s}/from-dialog", .{base});
            try app_mod.file_dialog.answer(&.{want});
            try app.pal.run(.action, @intFromEnum(app_mod.palette.Action.export_midi), t2, null);
            try testing.expect(app_mod.file_dialog.last_ask.?.save and app_mod.file_dialog.last_ask.?.answered);
            try tmp.dir.access(io, "from-dialog.mid", .{});
            try testing.expectEqualStrings(base, app_mod.file_dialog.lastFolder(.midi));
        }

        var job: mcp.Job = .{ .req = .{ .save = folder }, .arena = arena };
        try mailbox.post(io, &job);
        try pumpJob(app, &mailbox, &job);
    }
    // reopen: MIDI clips, notes with expression and the instrument come back
    {
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = popts });
        defer app.destroy();
        const tr = &app.project.tracks.items[0];
        try testing.expectEqual(notes_before, tr.notes.items.len);
        try testing.expectEqual(@as(f32, 12), tr.notes.items[1].bend);
        try testing.expect(tr.devices.items[0].instrument);
        try testing.expect(app.engine.pluginInstance(tr.devices.items[0].id) != null);
    }
}

test "app M4: live MIDI on an armed MIDI track records a take into a clip (one undo step) through the App frame path" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const folder = try std.fmt.bufPrint(&fb, "{s}/MRec.3daw", .{base});
    const extra = [_]plugins.Info{synthInfo()};
    const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = .{ .scan = false, .marker_path = "", .extra = &extra } });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    var ring: engine.midi.Ring = .{};
    app.engine.setMidiInput(&ring);
    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi } })).created;
    _ = try app.applyCommand(.{ .set_instrument = .{ .track = t, .uid = core.Name.from("com.3daw.test.synth") } });
    _ = try app.applyCommand(.{ .set_track_arm = .{ .track = t, .on = true } });
    try app.transport(.{ .locate = 4 * q });
    try app.transport(.{ .record = true });
    var l: [480]f32 = undefined;
    var r: [480]f32 = undefined;
    app.engine.processCycle(&.{}, &l, &r);
    for ([_][3]u8{ .{ 0x90, 60, 100 }, .{ 0x90, 64, 90 } }) |m| _ = ring.push(.{ .bytes = m, .len = 3 });
    app.engine.processCycle(&.{}, &l, &r);
    try testing.expect(dsp.meter.peak(&l) > 0.05); // monitored through the instrument
    for (0..20) |_| app.engine.processCycle(&.{}, &l, &r);
    for ([_][3]u8{ .{ 0x80, 60, 0 }, .{ 0x80, 64, 0 } }) |m| _ = ring.push(.{ .bytes = m, .len = 3 });
    app.engine.processCycle(&.{}, &l, &r);
    try app.transport(.{ .record = false });
    app.engine.processCycle(&.{}, &l, &r);
    var waited: usize = 0;
    while (app.project.tracks.items[0].midi_clips.items.len == 0 and waited < 2000) : (waited += 5) {
        app.frame(&mailbox);
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    const tr = &app.project.tracks.items[0];
    try testing.expectEqual(@as(usize, 1), tr.midi_clips.items.len);
    try testing.expectEqual(4 * q, tr.midi_clips.items[0].start);
    try testing.expectEqual(@as(usize, 2), tr.notes.items.len);
    try testing.expectEqual(@as(u8, 60), tr.notes.items[0].key);
    // one undo removes the whole take
    try testing.expect(try app.undo());
    try testing.expectEqual(@as(usize, 0), app.project.tracks.items[0].midi_clips.items.len);
    try testing.expectEqual(@as(usize, 0), app.project.tracks.items[0].notes.items.len);
}

test "app M4: Cmd+G groups a track in one undo step; + Return adds a return at the bottom" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Mix.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    const outer = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Outer") } })).created;
    _ = try app.applyCommand(.{ .set_track_role = .{ .track = outer, .role = .group } });
    const a = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("A") } })).created;
    _ = try app.applyCommand(.{ .set_track_parent = .{ .track = a, .parent = outer } });
    try app.groupTrack(a);
    const p = &app.project;
    try testing.expectEqual(@as(usize, 4), p.tracks.items.len); // + the main track
    const g = p.tracks.items[1];
    try testing.expectEqual(core.project.TrackRole.group, g.role);
    try testing.expectEqual(outer, g.parent); // the new group sits where the track was
    try testing.expectEqual(g.id, p.tracks.items[2].parent);
    try testing.expect(try app.undo()); // one step
    try testing.expectEqual(@as(usize, 3), app.project.tracks.items.len); // + the main track
    try testing.expectEqual(outer, app.project.tracks.items[1].parent);
    try app.addReturn();
    try app.addReturn();
    // returns go just above the main track, which stays last
    try testing.expectEqual(core.project.TrackRole.main, app.project.tracks.items[app.project.tracks.items.len - 1].role);
    const last = app.project.tracks.items[app.project.tracks.items.len - 2];
    try testing.expectEqual(core.project.TrackRole.ret, last.role);
    try testing.expectEqualStrings("B Return", last.name.slice());
}

// ------------------------------------------------------------------ M5: MIDI part 2

test "app M5: MIDI file export over MCP, import by drop and MCP (one undo step each), round trip" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Smf.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    var ui: UiThread = .{ .app = app, .mailbox = &mailbox };
    const th = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
    var ub: [64]u8 = undefined;
    var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
    _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "m", .version = "0" } });
    const t = int(try c.call("track_add", .{ .name = "Keys", .kind = "midi" }), "created");
    const clip = int(try c.call("midi_clip_add", .{ .track = t, .start = 4 * q, .length = 4 * q, .name = "riff" }), "created");
    _ = try c.call("note_add", .{ .clip = clip, .tick = 0, .length = q, .key = 60, .velocity = 1.0 });
    _ = try c.call("note_add", .{ .clip = clip, .tick = q, .length = q / 2, .key = 64, .velocity = 0.5 });
    const song = try std.fmt.allocPrint(arena, "{s}/song.mid", .{base});
    const one = try std.fmt.allocPrint(arena, "{s}/clip.mid", .{base});
    try testing.expectEqual(@as(i64, 2), int(try c.call("midi_export", .{ .path = song }), "notes"));
    try testing.expectEqual(@as(i64, 2), int(try c.call("midi_export", .{ .path = one, .clip = clip }), "notes"));
    _ = try c.callErr("midi_export", .{ .path = one, .clip = 999999 });
    // the song file → a new MIDI track (MCP), notes at the same song positions
    const r = try c.call("midi_import", .{ .path = song });
    try testing.expectEqual(@as(i64, 1), int(r, "tracks"));
    try testing.expectEqual(@as(i64, 2), int(r, "notes"));
    // the clip file onto the first (MIDI) track at bar 3: one clip on that track
    _ = try c.call("midi_import", .{ .path = one, .track = t, .at = 8 * q });
    _ = try c.callErr("midi_import", .{ .path = try std.fmt.allocPrint(arena, "{s}/missing.mid", .{base}) });
    srv.stop();
    ui.stop.store(true, .release);
    th.join();

    const p = &app.project;
    try testing.expectEqual(@as(usize, 3), p.tracks.items.len); // + the main track
    const k = &p.tracks.items[0];
    const n = &p.tracks.items[1];
    try testing.expectEqualStrings("Keys", n.name.slice());
    try testing.expectEqual(core.project.TrackKind.midi, n.kind);
    try testing.expectEqual(@as(usize, 2), n.notes.items.len);
    try testing.expectEqual(@as(core.Tick, 4 * q), n.notes.items[0].tick); // song file: absolute
    try testing.expectEqual(@as(usize, 2), k.midi_clips.items.len);
    try testing.expectEqual(@as(core.Tick, 8 * q), k.midi_clips.items[1].start);
    try testing.expectEqual(@as(usize, 4), k.notes.items.len);
    // each import is one undo step
    try testing.expect(try app.undo());
    try testing.expectEqual(@as(usize, 1), app.project.tracks.items[0].midi_clips.items.len);
    try testing.expect(try app.undo());
    try testing.expectEqual(@as(usize, 2), app.project.tracks.items.len); // + the main track
    // drop (UI path): a new track after the dropped-on audio... here: no track → new track
    try app.importAt(song, null, 0);
    try testing.expectEqual(@as(usize, 3), app.project.tracks.items.len);
    // export again from the imported track: same notes
    var a = try io_mod.smf.parse(gpa, try Io.Dir.cwd().readFileAlloc(io, song, arena, .limited(1 << 20)));
    defer a.deinit();
    try testing.expectEqual(@as(usize, 2), a.noteCount());
}

test "app EQ v2: eq tools over MCP (add/set/config/solo/analyzer/remove), save/open keeps 24 bands + config, 8-band v4 file migrates" {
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
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Eq.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    var ui: UiThread = .{ .app = app, .mailbox = &mailbox };
    const th = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
    var ub: [64]u8 = undefined;
    var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
    _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "eq", .version = "0" } });
    const m = int(try c.call("media_import", .{ .path = try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base}) }), "media");
    const t = int(try c.call("track_add", .{ .name = "Saw" }), "created");
    const t2 = int(try c.call("track_add", .{ .name = "Other" }), "created");
    _ = try c.call("clip_add", .{ .track = t, .media = m, .start = 0, .length = 4 * q });
    const eq = int(try c.call("device_add", .{ .track = t, .kind = "eq" }), "created");
    // add: first free slot, shape defaults
    try testing.expectEqual(@as(i64, 0), int(try c.call("eq_add_band", .{ .device = eq, .kind = "low_cut", .freq_hz = 40 }), "band"));
    try testing.expectEqual(@as(i64, 1), int(try c.call("eq_add_band", .{ .device = eq, .kind = "bell", .freq_hz = 2000, .gain_db = 4, .place = "mid", .dyn = true }), "band"));
    try testing.expectEqual(@as(i64, 2), int(try c.call("eq_add_band", .{ .device = eq, .kind = "flat_tilt", .freq_hz = 1000, .gain_db = 3 }), "band"));
    _ = try c.call("eq_set_band", .{ .device = eq, .band = 20, .value = .{ .on = true, .kind = "tilt_shelf", .freq_hz = 800, .gain_db = -2 } });
    _ = try c.call("eq_set_config", .{ .device = eq, .value = .{ .phase = "linear", .lin_quality = "low", .auto_gain = true, .out_gain_db = -1.5, .collide = t2 } });
    try testing.expectEqualStrings("BadValue", try c.callErr("eq_set_config", .{ .device = eq, .value = .{ .ana_range_db = 77 } }));
    _ = try c.call("fx_set_sidechain", .{ .device = eq, .track = t2 });
    _ = try c.call("eq_solo", .{ .device = eq, .band = 1 });
    _ = try c.call("eq_solo", .{ .device = eq });
    // analyzer snapshot as data (no audio device here: the curve and settings, no spectrum yet)
    const an = try c.call("eq_analyzer", .{ .device = eq, .cols = 48 });
    try testing.expectEqualStrings("linear", an.get("phase").?.string);
    try testing.expectEqual(@as(i64, @intCast(dsp.eq.lin.taps(.low, 48_000) / 2 + dsp.eq.lin.part)), int(an, "latency"));
    const curve = an.get("curve_db").?.array.items;
    try testing.expectEqual(@as(usize, 48), curve.len);
    try testing.expect(num(curve[0]) < -20); // the 40 Hz low cut, far below it
    try testing.expectEqual(@as(usize, 24), an.get("dyn_db").?.array.items.len);
    _ = try c.call("eq_remove_band", .{ .device = eq, .band = 2 });
    // save / open: 24 bands, placement, dynamics and config survive
    const saved = try std.fmt.allocPrint(arena, "{s}/Saved.3daw", .{base});
    _ = try c.call("project_save", .{ .path = saved });
    _ = try c.call("project_open", .{ .path = saved });
    const p = try c.call("project_get", .{});
    const dev = p.get("tracks").?.array.items[0].object.get("devices").?.array.items[0].object;
    const bands = dev.get("eq").?.array.items;
    try testing.expectEqual(@as(usize, 24), bands.len);
    try testing.expectEqualStrings("mid", bands[1].object.get("place").?.string);
    try testing.expect(bands[1].object.get("dyn").?.bool);
    try testing.expect(!bands[2].object.get("on").?.bool);
    try testing.expectEqualStrings("tilt_shelf", bands[20].object.get("kind").?.string);
    try testing.expectEqualStrings("linear", dev.get("eq_cfg").?.object.get("phase").?.string);
    try testing.expectEqual(@as(f64, -1.5), num(dev.get("eq_cfg").?.object.get("out_gain_db").?));
    srv.stop();
    ui.stop.store(true, .release);
    th.join();
    // a version-4 (8-band) file loads into bands 0..7 with v2 defaults
    {
        const old =
            \\{"format":"3daw-project","version":4,"name":"Old","tempo_bpm":120,"next_id":4,
            \\ "tracks":[{"id":1,"name":"T","gain_db":0,"pan":0,"mute":false,"solo":false,"arm":false,"input":0,"clips":[],
            \\   "devices":[{"id":3,"kind":"eq","bypass":false,"eq":[{"on":true,"kind":"bell","freq_hz":200,"gain_db":3,"q":1,"slope_db":12},{"on":true,"kind":"high_cut","freq_hz":9000,"gain_db":0,"q":0.7,"slope_db":48}]}]}]}
        ;
        var fp = try io_mod.project_file.fromJson(gpa, old);
        defer fp.deinit(gpa);
        const d = fp.tracks.items[0].devices.items[0];
        try testing.expectEqual(@as(f32, 200), d.eq[0].freq_hz);
        try testing.expectEqual(@as(u8, 48), d.eq[1].slope_db);
        try testing.expectEqual(core.project.EqPlace.stereo, d.eq[0].place);
        try testing.expect(!d.eq[0].dyn and !d.eq[0].bypass);
        try testing.expect(!d.eq[23].on);
        try testing.expectEqual(core.project.EqPhase.zero_latency, d.eq_cfg.phase);
    }
}

test "app D75: session over the App - launch, status, capture to the arrangement, record into a slot" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const folder = try std.fmt.bufPrint(&fb, "{s}/Sess.3daw", .{base});
    try writeSaw(gpa, io, tmp.dir, "saw.wav");
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const saw = try std.fmt.bufPrint(&sb, "{s}/saw.wav", .{base});

    const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Loops") } })).created;
    const m = try app.importAudio(saw);
    const s1 = (try app.applyCommand(.{ .add_scene = .{} })).created;
    const s2 = (try app.applyCommand(.{ .add_scene = .{} })).created;
    const c = (try app.applyCommand(.{ .add_session_clip = .{ .track = t, .scene = s1, .media = m, .length = 2 * q } })).created;
    app.frame(&mailbox);

    var out_l: [512]f32 = undefined;
    var out_r: [512]f32 = undefined;
    const run = struct {
        fn f(a: *App, mb: *mcp.Mailbox, frames: usize, l: []f32, r: []f32) void {
            var done: usize = 0;
            while (done < frames) : (done += l.len) {
                a.engine.processCycle(&.{}, l, r);
                a.frame(mb);
            }
        }
    }.f;

    // launch from a stopped transport: plays at once; status reports it
    try app.transport(.{ .session_capture = true });
    try app.transport(.{ .clip_launch = .{ .clip = c } });
    run(app, &mailbox, 48_000, &out_l, &out_r); // 1 s = 2 quarters
    var st = app.status();
    try testing.expect(st.playing and st.back_to_arrangement and st.session_capture);
    try testing.expectEqual(@as(usize, 1), st.session.len);
    try testing.expectEqual(t, st.session[0].track);
    try testing.expectEqual(c, st.session[0].playing.?);
    try testing.expect(st.session[0].on_session);

    // stop button: waits for the bar line (4 quarters = 2 s), then the capture is written
    try app.transport(.{ .track_stop = t });
    run(app, &mailbox, 512, &out_l, &out_r); // the engine takes it on its next cycle
    st = app.status();
    try testing.expect(st.session[0].queued_stop);
    run(app, &mailbox, 96_000 + 4096, &out_l, &out_r);
    st = app.status();
    try testing.expect(st.session[0].playing == null and st.session[0].on_session);
    var arr: usize = 0;
    var arr_len: core.Tick = 0;
    for (app.project.tracks.items[0].clips.items) |x| if (x.lane == core.project.none) {
        arr += 1;
        arr_len += x.length;
    };
    try testing.expectEqual(@as(usize, 2), arr); // two loop passes, bar 1
    try testing.expectEqual(4 * q, arr_len);
    try testing.expect(try app.undo()); // the capture is one undo step
    for (app.project.tracks.items[0].clips.items) |x| try testing.expect(x.lane != core.project.none);
    try app.transport(.{ .session_capture = false });

    // back to the arrangement
    try app.transport(.back_to_arrangement);
    run(app, &mailbox, 512, &out_l, &out_r);
    st = app.status();
    try testing.expect(!st.back_to_arrangement and st.session.len == 0);

    // record into slot 2: arms the track, records from the next bar line, ends on the line after
    // the second press; the take becomes the slot's clip and launches
    try app.transport(.{ .slot_record = .{ .track = t, .scene = s2 } });
    try testing.expect(app.project.tracks.items[0].arm);
    try testing.expect(app.status().slot_recording != null);
    const in = try gpa.alloc(f32, 512);
    defer gpa.free(in);
    @memset(in, 0.1);
    var done: usize = 0;
    var pressed = false;
    while (done < 48_000 * 8 and app.status().slot_recording != null) : (done += 512) {
        app.engine.processCycle(&.{in}, &out_l, &out_r);
        app.frame(&mailbox);
        if (!pressed and done > 96_000 * 2) {
            try app.transport(.{ .slot_record = .{ .track = t, .scene = s2 } });
            pressed = true;
        }
        try io.sleep(.fromMicroseconds(200), .awake);
    }
    var waited: usize = 0;
    while (core.project.session.slotClipId(&app.project, 0, s2) == core.project.none and waited < 2000) : (waited += 5) {
        app.engine.processCycle(&.{in}, &out_l, &out_r);
        app.frame(&mailbox);
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    const rc = core.project.session.slotClipId(&app.project, 0, s2);
    try testing.expect(rc != core.project.none);
    const loc = app.project.findClip(rc).?;
    const rclip = app.project.tracks.items[loc.track].clips.items[loc.clip];
    try testing.expectEqual(@as(core.Tick, 0), @mod(rclip.length, 4 * q)); // whole bars
    try testing.expect(rclip.length >= 4 * q);
    run(app, &mailbox, 96_000 + 1024, &out_l, &out_r);
    st = app.status();
    try testing.expectEqual(rc, st.session[0].playing.?);
}

test "app MIDI depth over MCP: strum, arpeggiate, humanise, glue, split, mute, per-note curve, a CC lane that renders; undo" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const extra = [_]plugins.Info{synthInfo()};
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Depth.3daw", .{base}), .device = .none, .sample_rate = 48_000, .plugins = .{ .scan = false, .marker_path = "", .extra = &extra } });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    var ui: UiThread = .{ .app = app, .mailbox = &mailbox };
    const th = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
    var ub: [64]u8 = undefined;
    var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
    _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "d", .version = "0" } });
    const t = int(try c.call("track_add", .{ .name = "Keys", .kind = "midi" }), "created");
    _ = try c.call("instrument_set", .{ .track = t, .format = "clap", .uid = "com.3daw.test.synth", .name = "Synth" });
    const clip = int(try c.call("midi_clip_add", .{ .track = t, .start = 0, .length = 8 * q }), "created");
    const first = int(try c.call("notes_add", .{ .clip = clip, .notes = .{ .{ .tick = 0, .length = 2 * q, .key = 60 }, .{ .tick = 0, .length = 2 * q, .key = 64 }, .{ .tick = 0, .length = 2 * q, .key = 67 }, .{ .tick = 4 * q, .length = q, .key = 72 }, .{ .tick = 5 * q, .length = q, .key = 72 } } }), "created");
    const chord = .{ first, first + 1, first + 2 };
    _ = try c.call("notes_strum", .{ .notes = chord, .step = q / 4 });
    _ = try c.call("project_undo", .{});
    _ = try c.call("notes_arpeggiate", .{ .notes = chord, .rate = q / 2, .style = "up_down", .gate = 0.5 });
    var pj = try c.call("project_get", .{});
    try testing.expectEqual(@as(usize, 2 + 4), pj.get("tracks").?.array.items[0].object.get("notes").?.array.items.len);
    _ = try c.call("project_undo", .{});
    _ = try c.call("notes_glue", .{ .notes = .{ first + 3, first + 4 } });
    _ = try c.call("notes_split", .{ .notes = .{first + 3}, .at = 5 * q });
    _ = try c.call("notes_humanize", .{ .notes = chord, .timing = q / 32, .velocity = 0.1, .seed = 3 });
    _ = try c.call("notes_set_mute", .{ .notes = .{first + 2}, .on = true });
    _ = try c.call("note_set_curve", .{ .note = first, .kind = "pitch", .points = .{ .{ .t = 0, .v = 0 }, .{ .t = 1, .v = 7 } } });
    try testing.expectEqualStrings("BadValue", try c.callErr("note_set_curve", .{ .note = first, .kind = "slide", .points = .{.{ .t = 0, .v = 3 }} }));
    _ = try c.call("notes_edit", .{ .edits = .{.{ .note = first + 1, .tick = 0, .length = q, .key = 64, .velocity = 0.5, .release = 0.1 }} });
    // CC 7 lane (params.midiCc(7) = 0x4D07) silences the synth from beat 1
    const cc7: i64 = 0x4D00 + 7;
    const lane = int(try c.call("auto_lane_add", .{ .track = t, .addr = .{ .owner = t, .param = cc7 } }), "created");
    _ = try c.call("auto_point_add", .{ .lane = lane, .tick = 0, .value = 1.0 });
    _ = try c.call("auto_point_add", .{ .lane = lane, .tick = q, .value = 1.0 });
    _ = try c.call("auto_point_add", .{ .lane = lane, .tick = q + 1, .value = 0.0 });
    const out = try std.fmt.allocPrint(arena, "{s}/depth.wav", .{base});
    _ = try c.call("render_offline", .{ .start = 0, .end = 2 * q, .path = out });
    pj = try c.call("project_get", .{});
    srv.stop();
    ui.stop.store(true, .release);
    th.join();

    const notes = pj.get("tracks").?.array.items[0].object.get("notes").?.array.items;
    try testing.expectEqual(@as(usize, 5), notes.len); // chord (3) + the glued 72 split back in two
    var w = try io_mod.wav.readFile(gpa, io, tmp.dir, "depth.wav");
    defer w.deinit(gpa);
    const loud = dsp.meter.peak(w.channels[0][0..23_000]);
    const after = dsp.meter.peak(w.channels[0][24_200..48_000]);
    std.debug.print("\n[midi depth] MCP: chord through CC 7 lane: {d:.3} before beat 1, {d:.4} after\n", .{ loud, after });
    try testing.expect(loud > 0.05 and after == 0);
    const tr = &app.project.tracks.items[0];
    try testing.expectEqual(@as(u8, 2), tr.notes.items[0].pitch_curve.n);
    try testing.expect(tr.notes.items[2].mute);
}

// ---------------------------------------------------------------- docs/export.md

fn readWav(gpa: std.mem.Allocator, io: Io, p: []const u8) !io_mod.wav.Audio {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, p, gpa, .unlimited);
    defer gpa.free(bytes);
    return io_mod.wav.read(gpa, bytes);
}

test "app export: mixdown / stems / freeze / bounce over MCP — exact renders, undo, save/open keeps freeze" {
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
    try writeNoise(gpa, io, tmp.dir, "noise.wav");
    const app = try App.create(gpa, io, .{ .project_folder = try path(arena, base, "Export.3daw"), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    var mailbox: mcp.Mailbox = .{};
    var ui: CountingUi = .{ .app = app, .mailbox = &mailbox };
    const ui_thread = try std.Thread.spawn(.{}, CountingUi.run, .{&ui});
    defer {
        ui.stop.store(true, .release);
        ui_thread.join();
    }
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
    defer srv.stop();
    var ub: [64]u8 = undefined;
    var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
    _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "app-export", .version = "0" } });

    // a song: T1 saw (EQ + saturator: latency), T2 noise (delay)
    const saw = int(try c.call("media_import", .{ .path = try path(arena, base, "saw.wav") }), "media");
    const noise = int(try c.call("media_import", .{ .path = try path(arena, base, "noise.wav") }), "media");
    const t1 = int(try c.call("track_add", .{ .name = "Saw" }), "created");
    const t2 = int(try c.call("track_add", .{ .name = "Noise" }), "created");
    _ = try c.call("clip_add", .{ .track = t1, .media = saw, .start = 0, .length = 4 * q });
    _ = try c.call("clip_add", .{ .track = t2, .media = noise, .start = 2 * q, .length = q });
    const eq = int(try c.call("device_add", .{ .track = t1, .kind = "eq" }), "created");
    _ = try c.call("eq_set_band", .{ .device = eq, .band = 0, .value = .{ .on = true, .kind = "bell", .freq_hz = 700, .gain_db = 4 } });
    _ = try c.call("device_add", .{ .track = t1, .kind = "saturator" });
    _ = try c.call("device_add", .{ .track = t2, .kind = "delay" });
    _ = try c.call("track_set_gain", .{ .track = t1, .db = -6 });
    const end: i64 = 8 * q;

    const ref_path = try path(arena, base, "ref.wav");
    _ = try c.call("render_offline", .{ .start = 0, .end = end, .path = ref_path });
    var ref = try readWav(gpa, io, ref_path);
    defer ref.deinit(gpa);
    try testing.expect(peak(ref.channels[0]) > 0.05);

    // mixdown, 32-bit float: the same samples as render_offline
    const mix_path = try path(arena, base, "mix.wav");
    _ = try c.call("export_mixdown", .{ .path = mix_path, .end = end, .format = "wav32f" });
    {
        var w = try readWav(gpa, io, mix_path);
        defer w.deinit(gpa);
        try testing.expectEqualSlices(f32, ref.channels[0], w.channels[0]);
        try testing.expectEqualSlices(f32, ref.channels[1], w.channels[1]);
    }
    // 16-bit at 44.1 kHz to −16 LUFS
    {
        const r = try c.call("export_mixdown", .{ .path = try path(arena, base, "mix16.wav"), .end = end, .format = "wav16", .sample_rate = 44_100, .loudness_lufs = -16 });
        try testing.expect(@abs(num(r.get("out_lufs").?) + 16) < 0.15);
        var w = try readWav(gpa, io, try path(arena, base, "mix16.wav"));
        defer w.deinit(gpa);
        try testing.expectEqual(@as(u32, 44_100), w.sample_rate);
        try testing.expectEqual(@as(u16, 16), w.src_bits);
    }
    // stems + the mix, one pass
    {
        const dir = try path(arena, base, "stems");
        const r = try c.call("export_stems", .{ .dir = dir, .end = end, .include_mix = true, .format = "wav24" });
        try testing.expectEqual(@as(usize, 3), r.get("stems").?.array.items.len); // mix + 2 tracks (main excluded)
        for ([_][]const u8{ "00 Mix.wav", "01 Saw.wav", "02 Noise.wav" }) |f| {
            var w = try readWav(gpa, io, try path(arena, dir, f));
            defer w.deinit(gpa);
            try testing.expectEqual(ref.channels[0].len, w.channels[0].len);
        }
    }

    // freeze T1: same render; undo / redo; unfreeze
    const fz = try c.call("track_freeze", .{ .track = t1 });
    try testing.expect(int(fz, "media") > 0);
    const frozen_media = int(fz, "media");
    const freezeOf = struct {
        fn f(cc: *Client, t: i64) !i64 {
            const p = try cc.call("project_get", .{});
            for (p.get("tracks").?.array.items) |tr| if (int(tr.object, "id") == t) return int(tr.object.get("freeze").?.object, "media");
            return error.NotFound;
        }
    }.f;
    try testing.expectEqual(frozen_media, try freezeOf(&c, t1));
    {
        const p2 = try path(arena, base, "frozen.wav");
        _ = try c.call("render_offline", .{ .start = 0, .end = end, .path = p2 });
        var w = try readWav(gpa, io, p2);
        defer w.deinit(gpa);
        try testing.expectEqualSlices(f32, ref.channels[0], w.channels[0]);
    }
    _ = try c.call("project_undo", .{});
    try testing.expectEqual(@as(i64, 0), try freezeOf(&c, t1));
    _ = try c.call("project_redo", .{});
    try testing.expectEqual(frozen_media, try freezeOf(&c, t1));
    // save / open keeps it
    const proj = try path(arena, base, "Saved.3daw");
    _ = try c.call("project_save", .{ .path = proj });
    _ = try c.call("project_open", .{ .path = proj });
    try testing.expectEqual(frozen_media, try freezeOf(&c, t1));
    _ = try c.call("track_unfreeze", .{ .track = t1 });
    try testing.expectEqual(@as(i64, 0), try freezeOf(&c, t1));

    // bounce T2 in place with its delay: same render; the original sits in "Bounced"
    _ = try c.call("bounce_in_place", .{ .track = t2 });
    {
        const p2 = try path(arena, base, "bounced.wav");
        _ = try c.call("render_offline", .{ .start = 0, .end = end, .path = p2 });
        var w = try readWav(gpa, io, p2);
        defer w.deinit(gpa);
        try testing.expectEqualSlices(f32, ref.channels[0], w.channels[0]);
        const p = try c.call("project_get", .{});
        for (p.get("tracks").?.array.items) |tr| if (int(tr.object, "id") == t2) {
            try testing.expectEqualStrings("Bounced", tr.object.get("playlists").?.array.items[0].object.get("name").?.string);
            try testing.expect(tr.object.get("devices").?.array.items[0].object.get("bypass").?.bool);
        };
    }
    // nothing running: job_cancel says so
    try testing.expect(!(try c.call("job_cancel", .{})).get("canceled").?.bool);
}

test "app instruments over MCP: sampler / drum rack / specimen, sample once per project, factory + user presets, notes render, undo, save/open" {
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
    const saw = try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base});
    const folder = try std.fmt.allocPrint(arena, "{s}/Inst.3daw", .{base});
    const pdir = try std.fmt.allocPrint(arena, "{s}/prefs/panels", .{base});
    var media_after: usize = 0;
    {
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .panels_dir = pdir, .plugins = .{ .scan = false, .marker_path = "" } });
        defer app.destroy();
        var mailbox: mcp.Mailbox = .{};
        var ui: UiThread = .{ .app = app, .mailbox = &mailbox };
        const th = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
        const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
        var ub: [64]u8 = undefined;
        var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
        _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "i", .version = "0" } });
        const keys = int(try c.call("track_add", .{ .name = "Keys", .kind = "midi" }), "created");
        const drums = int(try c.call("track_add", .{ .name = "Drums", .kind = "midi" }), "created");
        const alien = int(try c.call("track_add", .{ .name = "Alien", .kind = "midi" }), "created");
        const ret = int(try c.call("track_add", .{ .name = "Verb" }), "created");
        _ = try c.call("track_set_role", .{ .track = ret, .role = "ret" });
        const smp = int(try c.call("instrument_set", .{ .track = keys, .kind = "sampler" }), "created");
        const drm = int(try c.call("instrument_set", .{ .track = drums, .kind = "drums" }), "created");
        const spc = int(try c.call("instrument_set", .{ .track = alien, .kind = "specimen" }), "created");
        // the same file twice: one media
        const z1 = try c.call("instrument_sample_add", .{ .device = smp, .path = saw, .root = 45, .hi_key = 59 });
        const z2 = try c.call("instrument_sample_add", .{ .device = smp, .path = saw, .root = 57, .lo_key = 60, .loop = true, .xfade_ms = 50 });
        try testing.expectEqual(int(z1, "media"), int(z2, "media"));
        const z3 = try c.call("instrument_sample_add", .{ .device = drm, .path = saw });
        try testing.expectEqual(int(z1, "media"), int(z3, "media"));
        try testing.expectEqual(@as(i64, 0), int(z3, "pad"));
        // factory presets
        const lr = try c.rpc("tools/call", .{ .name = "instrument_preset_list", .arguments = .{ .kind = "drums" } });
        const list = try std.json.parseFromSliceLeaky(std.json.Value, arena, lr.get("content").?.array.items[0].object.get("text").?.string, .{});
        try testing.expect(list.array.items.len >= 2);
        const kit = try c.call("instrument_preset_load", .{ .device = drm, .name = "Alien Kit" });
        try testing.expectEqual(@as(i64, 8), int(kit, "zones"));
        _ = try c.call("instrument_preset_load", .{ .device = spc, .name = "Bloom" });
        _ = try c.call("instrument_preset_load", .{ .device = smp, .name = "Sub Pluck" });
        _ = try c.call("project_undo", .{}); // one undo step: the sampler is back to its two saw zones
        var pj = try c.call("project_get", .{});
        var nz: usize = 0;
        for (pj.get("tracks").?.array.items) |t| if (t.object.get("zones")) |zs| {
            for (zs.array.items) |z| nz += @intFromBool(z.object.get("device").?.integer == smp);
        };
        try testing.expectEqual(@as(usize, 2), nz);
        try testing.expectEqualStrings("BadValue", try c.callErr("instrument_preset_load", .{ .device = smp, .name = "Alien Kit" }));
        // user preset round trip (samples referenced, not copied)
        _ = try c.call("fx_set_param", .{ .device = spc, .param = 1, .value = 0.77 });
        const sv = try c.call("instrument_preset_save", .{ .device = spc, .name = "My Bloom" });
        try testing.expect(std.mem.endsWith(u8, sv.get("path").?.string, "specimen/My Bloom.json"));
        _ = try c.call("fx_set_param", .{ .device = spc, .param = 1, .value = 0 });
        _ = try c.call("instrument_preset_load", .{ .device = spc, .name = "My Bloom" });
        // notes everywhere, a pad send to the return, render
        for ([_]i64{ keys, drums, alien }, [_]u8{ 45, 36, 60 }) |t, k| {
            const cl = int(try c.call("midi_clip_add", .{ .track = t, .start = 0, .length = 4 * q }), "created");
            _ = try c.call("notes_add", .{ .clip = cl, .notes = .{ .{ .tick = 0, .length = q, .key = k }, .{ .tick = q, .length = q, .key = k + 2 }, .{ .tick = 2 * q, .length = q, .key = k + 6 } } });
        }
        const out = try std.fmt.allocPrint(arena, "{s}/inst.wav", .{base});
        _ = try c.call("render_offline", .{ .start = 0, .end = 4 * q, .path = out });
        const ro = try c.call("instrument_readout", .{ .device = spc });
        try testing.expectEqualStrings("specimen", ro.get("kind").?.string);
        _ = try c.call("project_save", .{ .path = folder });
        pj = try c.call("project_get", .{});
        media_after = pj.get("media").?.array.items.len;
        srv.stop();
        ui.stop.store(true, .release);
        th.join();
        try testing.expectEqual(@as(f32, 0.77), app.project.tracks.items[2].devices.items[0].fx[1]);
        var w = try io_mod.wav.readFile(gpa, io, tmp.dir, "inst.wav");
        defer w.deinit(gpa);
        const pk = dsp.meter.peak(w.channels[0]);
        std.debug.print("\n[instruments] MCP: sampler + Alien Kit + Bloom render peak {d:.3}; {d} media (1 file, 8 kit, 1 pluck)\n", .{ pk, media_after });
        try testing.expect(pk > 0.05);
    }
    // 1 imported file + 8 generated kit samples + the pluck of the undone Sub Pluck (media is
    // append-only, not undoable); reopened, zones and pads survive
    try testing.expectEqual(@as(usize, 10), media_after);
    {
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = .{ .scan = false, .marker_path = "" } });
        defer app.destroy();
        try testing.expectEqual(@as(usize, 16), app.project.tracks.items[1].pads.items.len);
        try testing.expectEqual(@as(usize, 8), app.project.tracks.items[1].zones.items.len);
        try testing.expectEqualStrings("Kick", app.project.tracks.items[1].pads.items[0].name.slice());
    }
}

test "app Sampler Rack over MCP: a folder fills pads in name order, files fill empty pads, replace, swap / copy, pad settings, undo, render, save/open, drop on a MIDI track" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    try tmp.dir.createDirPath(io, "kit/sub");
    // written out of order: the rack sorts a folder by name
    for ([_][]const u8{ "kit/05 Tom.wav", "kit/01 Kick.wav", "kit/03 Hat.wav", "kit/02 Snare.wav", "kit/04 Clap.wav", "kit/sub/06 Ride.wav" }) |n| try writeSaw(gpa, io, tmp.dir, n);
    try tmp.dir.writeFile(io, .{ .sub_path = "kit/notes.txt", .data = "not audio" });
    try writeSaw(gpa, io, tmp.dir, "Perc A.wav");
    try writeSaw(gpa, io, tmp.dir, "Perc B.wav");
    try writeSaw(gpa, io, tmp.dir, "Vox.wav");
    const kit = try std.fmt.allocPrint(arena, "{s}/kit", .{base});
    const pa = try std.fmt.allocPrint(arena, "{s}/Perc A.wav", .{base});
    const pbb = try std.fmt.allocPrint(arena, "{s}/Perc B.wav", .{base});
    const vox = try std.fmt.allocPrint(arena, "{s}/Vox.wav", .{base});
    const folder = try std.fmt.allocPrint(arena, "{s}/Rack.3daw", .{base});
    var rack_track: i64 = 0;
    {
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = .{ .scan = false, .marker_path = "" } });
        defer app.destroy();
        var mailbox: mcp.Mailbox = .{};
        var ui: UiThread = .{ .app = app, .mailbox = &mailbox };
        const th = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
        const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
        var ub: [64]u8 = undefined;
        var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = srv.url(&ub) };
        _ = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "r", .version = "0" } });
        rack_track = int(try c.call("track_add", .{ .name = "Rack", .kind = "midi" }), "created");
        // a folder, onto a new rack on that track: pads C1 … in name order (subfolder included)
        const l1 = try c.call("rack_load", .{ .track = rack_track, .paths = .{kit} });
        const dev = int(l1, "device");
        try testing.expectEqual(@as(usize, 6), l1.get("loaded").?.array.items.len);
        try testing.expectEqual(@as(i64, 36), l1.get("loaded").?.array.items[0].object.get("note").?.integer);
        // two more files fill the next empty pads; one dropped on D1 (38) replaces it
        _ = try c.call("rack_load", .{ .device = dev, .paths = .{ pa, pbb } });
        _ = try c.call("rack_load", .{ .device = dev, .paths = .{vox}, .note = 38, .replace = true });
        const Names = struct {
            fn of(cl: *Client, a: std.mem.Allocator, d: i64) ![]const []const u8 {
                const st = try cl.call("rack_state", .{ .device = d });
                var out: std.ArrayList([]const u8) = .empty;
                for (st.get("pads").?.array.items) |pd| try out.append(a, pd.object.get("name").?.string);
                return out.items;
            }
        };
        const want = [_][]const u8{ "01 Kick", "02 Snare", "Vox", "04 Clap", "05 Tom", "06 Ride", "Perc A", "Perc B" };
        var got = try Names.of(&c, arena, dev);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try testing.expectEqualStrings(w, g);
        // undo the replace: D1 is "03 Hat" again (one step)
        _ = try c.call("project_undo", .{});
        got = try Names.of(&c, arena, dev);
        try testing.expectEqualStrings("03 Hat", got[2]);
        // swap C1 ↔ D1, then copy C#1 onto C3 (a pad made there); undo the copy
        _ = try c.call("rack_swap", .{ .device = dev, .a = 36, .b = 38 });
        got = try Names.of(&c, arena, dev);
        try testing.expectEqualStrings("03 Hat", got[0]);
        try testing.expectEqualStrings("01 Kick", got[2]);
        _ = try c.call("rack_swap", .{ .device = dev, .a = 37, .b = 60, .copy = true });
        try testing.expectEqual(@as(usize, 9), (try Names.of(&c, arena, dev)).len);
        _ = try c.call("project_undo", .{});
        try testing.expectEqual(@as(usize, 8), (try Names.of(&c, arena, dev)).len);
        // pad settings
        _ = try c.call("rack_pad_set", .{ .device = dev, .note = 36, .transpose = 12, .fine = -10, .mode = "gate", .choke = 1, .end = 0.5, .name = "Hat Hi" });
        const st = try c.call("rack_state", .{ .device = dev });
        const p0 = st.get("pads").?.array.items[0].object;
        try testing.expectEqualStrings("Hat Hi", p0.get("name").?.string);
        try testing.expectEqualStrings("gate", p0.get("mode").?.string);
        try testing.expectEqual(@as(i64, 1), p0.get("choke").?.integer);
        try testing.expectEqual(@as(f64, 12), num(p0.get("transpose").?));
        try testing.expectEqualStrings("BadValue", try c.callErr("rack_pad_set", .{ .device = dev, .note = 36, .mode = "loop" }));
        // play pads from a MIDI clip; render
        const cl = int(try c.call("midi_clip_add", .{ .track = rack_track, .start = 0, .length = 4 * q }), "created");
        _ = try c.call("notes_add", .{ .clip = cl, .notes = .{ .{ .tick = 0, .length = q, .key = 36 }, .{ .tick = q, .length = q, .key = 37, .velocity = 0.5 }, .{ .tick = 2 * q, .length = q, .key = 43 } } });
        const out = try std.fmt.allocPrint(arena, "{s}/rack.wav", .{base});
        _ = try c.call("render_offline", .{ .start = 0, .end = 4 * q, .path = out });
        _ = try c.call("project_save", .{ .path = folder });
        srv.stop();
        ui.stop.store(true, .release);
        th.join();
        var w = try io_mod.wav.readFile(gpa, io, tmp.dir, "rack.wav");
        defer w.deinit(gpa);
        try testing.expect(dsp.meter.peak(w.channels[0]) > 0.05);
        // audio dropped on an empty MIDI track: a rack with the files loaded
        const t2 = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Drop"), .kind = .midi } })).created;
        try testing.expect(try app_mod.rack_ctl.dropOnTrack(app, t2, &.{ pa, pbb }));
        const tr2 = app.project.findTrack(t2).?;
        try testing.expectEqual(core.project.DeviceKind.drums, tr2.devices.items[core.project.instrumentIndex(tr2).?].kind);
        try testing.expectEqual(@as(usize, 2), tr2.zones.items.len);
        // …not on an audio track
        const t3 = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Audio") } })).created;
        try testing.expect(!try app_mod.rack_ctl.dropOnTrack(app, t3, &.{pa}));
    }
    {
        // reopened: the rack, its samples (media in the project folder) and settings
        const app = try App.create(gpa, io, .{ .project_folder = folder, .device = .none, .sample_rate = 48_000, .plugins = .{ .scan = false, .marker_path = "" } });
        defer app.destroy();
        const t = app.project.findTrack(@intCast(rack_track)).?;
        try testing.expectEqual(@as(usize, 8), t.zones.items.len);
        const d = t.devices.items[core.project.instrumentIndex(t).?].id;
        const pd = t.pads.items[core.project.padAtNote(t, d, 36).?];
        try testing.expectEqualStrings("Hat Hi", pd.name.slice());
        try testing.expectEqual(@as(f32, 1), pd.p[core.fx.pad.mode]);
        try testing.expectEqual(@as(f32, 0.5), pd.p[core.fx.pad.end]);
        for (t.zones.items) |z| try testing.expect(std.mem.startsWith(u8, app.project.findMedia(z.media).?.path.slice(), "media/"));
    }
}

test "app live workflow: reverse a clip (background render, swap in, one undo step), reverse back reuses the original; metronome on/off" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // a ramp so the direction is visible: sample k = k / n
    const n = 48_000;
    const ramp = try arena.alloc(f32, n);
    for (ramp, 0..) |*x, k| x.* = @as(f32, @floatFromInt(k)) / n;
    try io_mod.wav.writeFile(gpa, io, tmp.dir, "ramp.wav", &.{ ramp, ramp }, 48_000, .f32);
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Rev.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    const media = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/ramp.wav", .{base}));
    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Rev") } })).created;
    const qn = core.time.ticks_per_quarter;
    const c = (try app.applyCommand(.{ .add_clip = .{ .track = t, .media = media, .start = 0, .length = qn, .offset = 12_000 } })).created; // plays 0.25 s .. 0.75 s
    try testing.expectEqual(@as(usize, 1), try app.reverseClips(&.{c}, true));
    const ti = app.project.trackIndex(t).?;
    const rc = app.project.tracks.items[ti].clips.items[0];
    try testing.expect(rc.media != media);
    try testing.expectEqual(@as(u64, 12_000), rc.offset); // mirrored window: 48 000 - 36 000
    const buf = app.media.get(rc.media).?;
    try testing.expectApproxEqAbs(@as(f32, 35_999.0 / 48_000.0), buf.channels[0][rc.offset], 1e-6); // starts where the original ended
    try testing.expectEqual(@as(usize, 2), app.project.media.items.len);
    // reverse back: the original sample again, no new media
    const rc_id = rc.id;
    try testing.expectEqual(@as(usize, 1), try app.reverseClips(&.{rc_id}, true));
    try testing.expectEqual(media, app.project.tracks.items[ti].clips.items[0].media);
    try testing.expectEqual(@as(usize, 2), app.project.media.items.len);
    // undo: one step back to the reversed clip
    try testing.expect(try app.undo());
    try testing.expect(app.project.tracks.items[ti].clips.items[0].media != media);
    // metronome over the MCP transport path
    try app.transport(.{ .metronome = .{ .on = true, .level_db = -12 } });
    try testing.expect(app.core.metro_on);
    try testing.expectEqual(@as(f32, -12), app.core.metro_db);
    try app.transport(.{ .metronome = .{ .on = false } });
    try testing.expect(!app.core.metro_on);
}

// ------------------------------------------------------------------ D119 crash recovery

fn backupCurrent(app: *App) bool {
    return app_mod.recovery_ctl.upToDate(app);
}

fn backupCleared(app: *App) bool {
    return app.rec.worker == null and !app.rec.has_snapshot;
}

/// Copy the regular files of `src` and its subfolders (the session's `history/`) into a new
/// folder `dst` (a "crashed" session: new inodes, so no lock is held on them).
fn copyFlat(io: Io, src: []const u8, dst: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dst);
    var d = try cwd.openDir(io, src, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    while (try it.next(io)) |e| {
        const from = try std.fmt.bufPrint(&b1, "{s}/{s}", .{ src, e.name });
        const to = try std.fmt.bufPrint(&b2, "{s}/{s}", .{ dst, e.name });
        switch (e.kind) {
            .file => try cwd.copyFile(from, cwd, to, io, .{}),
            .directory => {
                var f2: [std.fs.max_path_bytes]u8 = undefined;
                var t2: [std.fs.max_path_bytes]u8 = undefined;
                try copyFlat(io, try std.fmt.bufPrint(&f2, "{s}", .{from}), try std.fmt.bufPrint(&t2, "{s}", .{to}));
            },
            else => {},
        }
    }
}

/// The projects an undo stack names, as project.json text (R27: nodes of the history).
fn undoJsons(gpa: std.mem.Allocator, app: *App, out: *std.ArrayList([]u8)) !void {
    for (app.history.undo_stack.items) |node| {
        var p = try app.history.projectAt(node);
        defer p.deinit(gpa);
        p.revision = 0;
        try out.append(gpa, try io_mod.project_file.toJson(gpa, &p));
    }
}

fn exists(io: Io, p: []const u8) bool {
    Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

test "app D119: unsaved work is backed up with its undo history, recovered after a crash, cleared by save and clean quit" {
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
    const root = try std.fmt.allocPrint(arena, "{s}/recovery", .{base});
    const own = try std.fmt.allocPrint(arena, "{s}/{d}", .{ root, std.c.getpid() });
    const crashed = try std.fmt.allocPrint(arena, "{s}/99999999", .{root});
    var mailbox: mcp.Mailbox = .{};

    // 1. a session edits without saving: the backup follows
    var want_json: []u8 = &.{};
    defer gpa.free(want_json);
    var undo_jsons: std.ArrayList([]u8) = .empty;
    defer {
        for (undo_jsons.items) |j| gpa.free(j);
        undo_jsons.deinit(gpa);
    }
    {
        const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Song.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = root });
        defer app.destroy();
        try testing.expect(app.rec.offer == null);
        try testing.expect(!app.status().project.?.unsaved);
        try testing.expect(exists(io, own)); // this session's folder + lock
        const m = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base})); // like a recorded take: media of an unsaved project
        const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Lead") } })).created;
        _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = m, .start = q, .length = 4 * q } });
        _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = 97 } });
        try testing.expect(app.status().project.?.unsaved);
        try pump(app, &mailbox, backupCurrent);
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/manifest.json", .{own})));
        // more edits, including an undo (a redo step on disk): written incrementally
        _ = try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Pad") } });
        try testing.expect(try app.undo());
        try pump(app, &mailbox, backupCurrent);
        try testing.expectEqual(@as(usize, 3), app.history.undo_stack.items.len);
        try testing.expectEqual(@as(usize, 1), app.history.redo_stack.items.len);
        try testing.expect(app.status().project.?.backups >= 2);
        want_json = try io_mod.project_file.toJson(gpa, &app.project);
        try undoJsons(gpa, app, &undo_jsons);
        // the "crash": this backup as a session whose process is gone
        try copyFlat(io, own, crashed);
    }
    // a clean quit removed its own backup, not the crashed one
    try testing.expect(!exists(io, own));
    try testing.expect(exists(io, crashed));

    // 2. the next launch offers it; recovering brings back the project, media and history, unsaved
    {
        const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Other.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = root });
        defer app.destroy();
        const st = app.status().project.?;
        try testing.expectEqualStrings("Song", st.offer.?.name);
        try testing.expectEqual(@as(u32, 3), st.offer.?.undo_steps);
        try app_mod.recovery_ctl.answer(app, .recover);
        try testing.expect(std.mem.endsWith(u8, app.folder, "Song.3daw"));
        const got = try io_mod.project_file.toJson(gpa, &app.project);
        defer gpa.free(got);
        try testing.expectEqualStrings(want_json, got);
        try testing.expectEqual(@as(usize, 3), app.history.undo_stack.items.len);
        try testing.expectEqual(@as(usize, 1), app.history.redo_stack.items.len);
        var got_undo: std.ArrayList([]u8) = .empty;
        defer {
            for (got_undo.items) |j| gpa.free(j);
            got_undo.deinit(gpa);
        }
        try undoJsons(gpa, app, &got_undo);
        for (got_undo.items, undo_jsons.items) |j, w| try testing.expectEqualStrings(w, j);
        try testing.expect(app.media.get(1) != null); // the unsaved take's audio is loaded
        const st2 = app.status().project.?;
        try testing.expect(st2.unsaved and st2.recovered and st2.offer == null);
        try testing.expect(!exists(io, crashed)); // taken over by this session's backup
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/manifest.json", .{own})));
        // undo / redo work across the crash
        try testing.expect(try app.redo());
        var pads: usize = 0;
        for (app.project.tracks.items) |tr| pads += @intFromBool(std.mem.eql(u8, tr.name.slice(), "Pad"));
        try testing.expectEqual(@as(usize, 1), pads);
        try testing.expect(try app.undo());
        try testing.expect(try app.undo());
        try testing.expect(try app.undo());
        try testing.expectEqual(@as(f64, 120), app.project.tempo_bpm);
        try testing.expect(try app.redo());
        try testing.expect(try app.redo());
        try testing.expectEqual(@as(f64, 97), app.project.tempo_bpm);
        // a clean save clears the backup (the lock stays)
        try app.saveProject(app.folder);
        try pump(app, &mailbox, backupCleared);
        try testing.expect(!app.status().project.?.unsaved and !app.status().project.?.recovered);
        try testing.expect(!exists(io, try std.fmt.allocPrint(arena, "{s}/manifest.json", .{own})));
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/lock", .{own})));
        // edit again, back up, and leave a copy as another crashed session
        _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = 140 } });
        try pump(app, &mailbox, backupCurrent);
        try copyFlat(io, own, crashed);
    }

    // 3. discard deletes the backup and leaves the app as it started
    {
        const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Third.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = root });
        defer app.destroy();
        try testing.expect(app.rec.offer != null);
        try app_mod.recovery_ctl.answer(app, .discard);
        try testing.expect(!exists(io, crashed));
        try testing.expect(std.mem.endsWith(u8, app.folder, "Third.3daw"));
        try testing.expect(!app.status().project.?.unsaved);
        try testing.expectError(error.NotFound, app_mod.recovery_ctl.answer(app, .recover));
    }
    try testing.expect(!exists(io, own));
}

test "app R27: a backup keeps every undo step (D124's 30-step cap retired); undo survives quit and reopen" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const root = try std.fmt.allocPrint(arena, "{s}/recovery", .{base});
    const own = try std.fmt.allocPrint(arena, "{s}/{d}", .{ root, std.c.getpid() });
    const crashed = try std.fmt.allocPrint(arena, "{s}/99999999", .{root});
    const song = try std.fmt.allocPrint(arena, "{s}/Long.3daw", .{base});
    var mailbox: mcp.Mailbox = .{};

    var want_json: []u8 = &.{};
    defer gpa.free(want_json);
    var kept: std.ArrayList([]u8) = .empty;
    defer {
        for (kept.items) |j| gpa.free(j);
        kept.deinit(gpa);
    }
    {
        const app = try App.create(gpa, io, .{ .project_folder = song, .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = root });
        defer app.destroy();
        // 45 edits, 40 undos, 40 redos: the backup holds all 45 steps (no step files)
        for (0..45) |i| _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = 60 + @as(f64, @floatFromInt(i)) } });
        try pump(app, &mailbox, backupCurrent);
        try testing.expectEqual(@as(usize, 45), app.history.undo_stack.items.len);
        try testing.expectEqual(@as(usize, 1), try countJson(io, own)); // the manifest only
        for (0..40) |_| try testing.expect(try app.undo());
        try pump(app, &mailbox, backupCurrent);
        for (0..40) |_| try testing.expect(try app.redo());
        try pump(app, &mailbox, backupCurrent);
        want_json = try io_mod.project_file.toJson(gpa, &app.project);
        try undoJsons(gpa, app, &kept);
        try copyFlat(io, own, crashed);
    }
    {
        const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Other.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = root });
        defer app.destroy();
        const offer = app.status().project.?.offer.?;
        try testing.expectEqual(@as(u32, 45), offer.undo_steps);
        try testing.expectEqual(@as(u32, 0), offer.undo_dropped);
        try app_mod.recovery_ctl.answer(app, .recover);
        const got = try io_mod.project_file.toJson(gpa, &app.project);
        defer gpa.free(got);
        try testing.expectEqualStrings(want_json, got);
        // every step comes back, in order
        try testing.expectEqual(@as(usize, 45), app.history.undo_stack.items.len);
        var got_undo: std.ArrayList([]u8) = .empty;
        defer {
            for (got_undo.items) |j| gpa.free(j);
            got_undo.deinit(gpa);
        }
        try undoJsons(gpa, app, &got_undo);
        for (got_undo.items, kept.items) |j, w| try testing.expectEqualStrings(w, j);
        for (0..45) |_| try testing.expect(try app.undo());
        try testing.expect(!try app.undo());
        try testing.expectEqual(@as(f64, 120), app.project.tempo_bpm); // before the first edit
        for (0..45) |_| try testing.expect(try app.redo());
        // save, quit: the history moves into the project and stays there
        try app.saveProject(song);
        try pump(app, &mailbox, backupCleared);
    }
    try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/history/nodes.log", .{song})));
    {
        // reopen: undo goes back through all 45 steps
        const app = try App.create(gpa, io, .{ .project_folder = song, .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = root });
        defer app.destroy();
        try testing.expect(app.rec.offer == null);
        try testing.expectEqual(@as(f64, 104), app.project.tempo_bpm);
        try testing.expectEqual(@as(usize, 45), app.history.undo_stack.items.len);
        try testing.expect(!app.status().project.?.unsaved);
        for (0..45) |_| try testing.expect(try app.undo());
        try testing.expectEqual(@as(f64, 120), app.project.tempo_bpm);
        try testing.expect(try app.redo());
        try testing.expectEqual(@as(f64, 60), app.project.tempo_bpm);
    }
}

fn countJson(io: Io, dir: []const u8) !usize {
    var d = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(io)) |e| n += @intFromBool(std.mem.endsWith(u8, e.name, ".json"));
    return n;
}

// ------------------------------------------------------------------ D120 missing media

fn writeTone(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, frames: usize, f: f64) !void {
    const x = try gpa.alloc(f32, frames);
    defer gpa.free(x);
    for (x, 0..) |*v, i| v.* = @floatCast(0.2 * @sin(@as(f64, @floatFromInt(i)) * f * 2 * std.math.pi / 48_000.0));
    try io_mod.wav.writeFile(gpa, io, dir, name, &.{x}, 48_000, .f32);
}

fn missIdle(app: *App) bool {
    return !app_mod.missing_ctl.searching(app);
}

fn missRow(app: *App, id: core.MediaId) ?*app_mod.missing_ctl.Row {
    for (app.miss.rows.items) |*r| if (r.id == id) return r;
    return null;
}

test "app D120: missing media found by hash (moved, renamed), candidates to pick, replace, offline, missing plug-in state kept" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const song = try std.fmt.allocPrint(arena, "{s}/proj/Song.3daw", .{base});
    try tmp.dir.createDirPath(io, "src");
    try writeTone(gpa, io, tmp.dir, "src/kick.wav", 4800, 60);
    try writeTone(gpa, io, tmp.dir, "src/vox.wav", 9600, 300);
    try writeTone(gpa, io, tmp.dir, "src/pad.wav", 14400, 220);
    try writeTone(gpa, io, tmp.dir, "src/fx.wav", 2400, 900);
    var mailbox: mcp.Mailbox = .{};
    var ids: [4]core.MediaId = undefined;
    var plug_dev: core.Id = 0;
    {
        const app = try App.create(gpa, io, .{ .project_folder = song, .device = .none, .plugins = no_scan, .sample_rate = 48_000, .missing_search_home = false });
        defer app.destroy();
        const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("A") } })).created;
        for ([_][]const u8{ "kick", "vox", "pad", "fx" }, &ids, 0..) |n, *id, i| {
            id.* = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/src/{s}.wav", .{ base, n }));
            _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = id.*, .start = @as(core.Tick, @intCast(i)) * 4 * q, .length = 2 * q } });
        }
        // a plug-in that is not installed here, with a saved state
        plug_dev = (try app.applyCommand(.{ .add_plugin = .{ .track = t, .format = .clap, .uid = core.Name.from("com.example.not-installed"), .name = core.Name.from("Ghost Synth") } })).created;
        try tmp.dir.createDirPath(io, "proj/Song.3daw/plugins");
        try tmp.dir.writeFile(io, .{ .sub_path = "proj/Song.3daw/plugins/ghost.bin", .data = "GHOST-STATE" });
        _ = try app.applyCommand(.{ .set_plugin_state = .{ .device = plug_dev, .state_path = core.Name.from("plugins/ghost.bin") } });
        try app.saveProject(song);
        for (app.project.media.items) |m| try testing.expect(m.hash != 0 and m.bytes > 0); // fingerprints saved
    }
    // the files wander off: kick moves deep, vox is renamed, pad goes missing with two
    // look-alikes around (a tie), fx is gone
    for ([_][]const u8{ "kick", "vox", "pad", "fx" }) |n| try tmp.dir.deleteFile(io, try std.fmt.allocPrint(arena, "src/{s}.wav", .{n})); // the import sources
    try tmp.dir.createDirPath(io, "moved/a/b");
    try tmp.dir.createDirPath(io, "lib1");
    try tmp.dir.createDirPath(io, "lib2");
    try tmp.dir.rename("proj/Song.3daw/media/0001-kick.wav", tmp.dir, "moved/a/b/0001-kick.wav", io);
    try tmp.dir.rename("proj/Song.3daw/media/0002-vox.wav", tmp.dir, "moved/lead vocal.wav", io);
    try tmp.dir.deleteFile(io, "proj/Song.3daw/media/0003-pad.wav");
    try writeTone(gpa, io, tmp.dir, "lib1/pad.wav", 14400, 330);
    try writeTone(gpa, io, tmp.dir, "lib2/pad.wav", 14400, 440);
    try tmp.dir.deleteFile(io, "proj/Song.3daw/media/0004-fx.wav");
    try writeTone(gpa, io, tmp.dir, "src/new fx.wav", 7200, 1200);

    {
        const app = try App.create(gpa, io, .{ .project_folder = song, .device = .none, .plugins = no_scan, .sample_rate = 48_000, .missing_search_home = false });
        defer app.destroy();
        // opened with 4 missing: offline, silent, a search running (project folder, around it)
        try testing.expectEqual(@as(usize, 4), app.miss.rows.items.len);
        try testing.expectEqual(@as(usize, 1), app.miss.plugins);
        // the automatic search looks around the project folder (proj/, depth 4): moved/ and
        // lib*/ are next to it under base, so search base itself like "Search Folder…"
        try pump(app, &mailbox, missIdle);
        try app_mod.missing_ctl.startSearch(app, base);
        try pump(app, &mailbox, missIdle);
        try testing.expect(missRow(app, ids[0]).?.state == .found);
        try testing.expectEqual(io_mod.media_search.Match.hash, missRow(app, ids[0]).?.by.?);
        try testing.expect(missRow(app, ids[1]).?.state == .found); // renamed: by hash
        try testing.expectEqual(io_mod.media_search.Match.hash, missRow(app, ids[1]).?.by.?);
        try testing.expect(std.mem.endsWith(u8, missRow(app, ids[1]).?.found, "moved/lead vocal.wav"));
        const pad = missRow(app, ids[2]).?;
        try testing.expect(pad.state == .choose);
        try testing.expectEqual(@as(usize, 2), pad.cands.len);
        try testing.expect(missRow(app, ids[3]).?.state == .missing);
        try testing.expectEqual(@as(u32, 2), app.status().project.?.missing_media);
        try testing.expect(app.media.get(ids[0]) != null and app.media.get(ids[1]) != null);
        // found files were copied back under their own names (Collect)
        try tmp.dir.access(io, "proj/Song.3daw/media/0001-kick.wav", .{});
        try tmp.dir.access(io, "proj/Song.3daw/media/0002-vox.wav", .{});
        // a render with offline media plays silence for them, no crash
        try app.renderOffline(.{ .start = 0, .end = 16 * q }, try std.fmt.allocPrint(arena, "{s}/r.wav", .{base}));
        // pick the second pad, replace fx with a longer file
        try app_mod.missing_ctl.pick(app, ids[2], 1);
        try testing.expect(std.mem.endsWith(u8, missRow(app, ids[2]).?.found, "lib2/pad.wav"));
        const rev = app.project.revision;
        try app_mod.missing_ctl.relink(app, ids[3], try std.fmt.allocPrint(arena, "{s}/src/new fx.wav", .{base}), .replace);
        const fx = app.project.findMedia(ids[3]).?;
        try testing.expectEqualStrings("media/0004-new fx.wav", fx.path.slice());
        try testing.expectEqual(@as(u64, 7200), fx.frames);
        try testing.expect(app.project.revision > rev); // unsaved until saved
        try testing.expectEqual(@as(usize, 0), app.miss.offline.items.len);
        try testing.expectEqual(@as(u32, 0), app.status().project.?.missing_media);
        // MCP state
        var aw: Io.Writer.Allocating = .init(arena);
        var js: Stringify = .{ .writer = &aw.writer };
        try app_mod.missing_ctl.writeState(app, &js);
        try testing.expect(std.mem.indexOf(u8, aw.written(), "\"Ghost Synth\"") != null);
        // Save As elsewhere carries the missing plug-in's state file
        const other = try std.fmt.allocPrint(arena, "{s}/Other.3daw", .{base});
        var j: mcp.Job = .{ .req = .{ .save = other }, .arena = arena };
        try mailbox.post(io, &j);
        try pumpJob(app, &mailbox, &j);
        try tmp.dir.access(io, "Other.3daw/plugins/ghost.bin", .{});
        try tmp.dir.access(io, "Other.3daw/media/0004-new fx.wav", .{});
    }
    // reopened: nothing missing but the plug-in, whose state path is still recorded
    {
        const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Other.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000, .missing_search_home = false });
        defer app.destroy();
        try testing.expectEqual(@as(usize, 0), app.miss.rows.items.len);
        try testing.expectEqual(@as(usize, 1), app.miss.plugins);
        const loc = app.project.findDevice(plug_dev).?;
        try testing.expectEqualStrings("plugins/ghost.bin", app.project.tracks.items[loc.track].devices.items[loc.device].plugin.state_path.slice());
        for (ids) |id| try testing.expect(app.media.get(id) != null);
    }
}

// ------------------------------------------------------------------ D132 linked copies, D133 relinking

fn histDir(a: std.mem.Allocator, project: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/history", .{project});
}

test "app D132: Save a Copy is a project of its own, linked both ways; moving, deleting or editing either never breaks the other" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const root = try std.fmt.allocPrint(arena, "{s}/recovery", .{base});
    try tmp.dir.createDirPath(io, "src");
    try writeTone(gpa, io, tmp.dir, "src/a.wav", 4800, 220);
    const song = try std.fmt.allocPrint(arena, "{s}/proj/Song.3daw", .{base});
    const copy = try std.fmt.allocPrint(arena, "{s}/copies/Song copy.3daw", .{base});
    const opts = struct {
        fn f(folder: []const u8, rd: []const u8) app_mod.Options {
            return .{ .project_folder = folder, .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = rd, .missing_search_home = false };
        }
    }.f;
    const LC = app_mod.links_ctl;
    var orig_id: core.history.meta.ProjectId = undefined;
    var copy_id: core.history.meta.ProjectId = undefined;
    var steps_at_copy: usize = 0;
    var m1: core.MediaId = 0;

    // 1. the original: a few steps, saved, one more, then Save a Copy; then the original goes on
    {
        const app = try App.create(gpa, io, opts(song, root));
        defer app.destroy();
        m1 = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/src/a.wav", .{base}));
        const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("A") } })).created;
        _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = m1, .start = 0, .length = 2 * q } });
        _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = 100 } });
        try app.saveProject(song);
        _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = 110 } });
        try app_mod.history_ctl.saveCopy(app, copy);
        // a complete project of its own: project, media, history
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/project.json", .{copy})));
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/media/0001-a.wav", .{copy})));
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/history/nodes.log", .{copy})));
        try testing.expect(!exists(io, try std.fmt.allocPrint(arena, "{s}/history/lock", .{copy}))); // nobody has it open
        const h = &app.history;
        try testing.expectEqual(@as(usize, 1), h.meta.links.items.len);
        const l = h.meta.links.items[0];
        try testing.expectEqual(core.history.meta.LinkKind.copy, l.kind);
        try testing.expectEqualStrings(copy, l.path.slice());
        try testing.expectEqualStrings("Song copy", l.name.slice());
        try testing.expectEqual(h.headNode(), l.node);
        try testing.expect(LC.isOk(app, 0));
        const g = app.core.historyGraph().?;
        try testing.expect(g.nodes[l.node].flags & core.history.graph.Flag.link != 0);
        try testing.expectEqual(@as(usize, 1), g.links.len);
        orig_id = h.meta.id;
        copy_id = l.other;
        try testing.expect(!std.mem.eql(u8, &orig_id, &copy_id));
        steps_at_copy = h.nodeCount();
        // the original goes on after the copy
        _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = 130 } });
        try app.saveProject(song);
    }
    // 2. the copy opens on its own: the history up to the copy point, its own id, a link back
    {
        const app = try App.create(gpa, io, opts(copy, root));
        defer app.destroy();
        try testing.expectEqual(@as(f64, 110), app.project.tempo_bpm);
        try testing.expectEqual(@as(usize, 0), app.miss.rows.items.len);
        try testing.expect(app.media.get(m1) != null);
        const h = &app.history;
        try testing.expect(h.nodeCount() >= steps_at_copy);
        try testing.expectEqualSlices(u8, &copy_id, &h.meta.id);
        try testing.expectEqualStrings("Song copy", h.meta.current().?.name.slice());
        try testing.expectEqual(@as(usize, 1), h.meta.links.items.len);
        const l = h.meta.links.items[0];
        try testing.expectEqual(core.history.meta.LinkKind.origin, l.kind);
        try testing.expectEqualSlices(u8, &orig_id, &l.other);
        try testing.expectEqualStrings(song, l.path.slice());
        try testing.expect(LC.isOk(app, 0));
        // its undo reaches back before the copy (its own history)
        try testing.expect(try app.undo());
        try testing.expectEqual(@as(f64, 100), app.project.tempo_bpm);
        try testing.expect(try app.redo());
        _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = 99 } });
        try app.saveProject(copy);
    }
    // 3. editing the copy did not touch the original
    {
        const app = try App.create(gpa, io, opts(song, root));
        defer app.destroy();
        try testing.expectEqual(@as(f64, 130), app.project.tempo_bpm);
        try testing.expect(LC.isOk(app, 0));
        try testing.expectEqualSlices(u8, &orig_id, &app.history.meta.id);
    }
    // 4. the original moves (its whole folder): the copy finds it by id, and both sides follow
    try tmp.dir.createDirPath(io, "moved/deeper");
    try tmp.dir.rename("proj", tmp.dir, "moved/deeper/proj", io);
    const song2 = try std.fmt.allocPrint(arena, "{s}/moved/deeper/proj/Song.3daw", .{base});
    {
        const app = try App.create(gpa, io, opts(copy, root));
        defer app.destroy();
        try testing.expectEqualStrings(song2, app.history.meta.links.items[0].path.slice());
        try testing.expect(LC.isOk(app, 0));
        try testing.expectEqual(@as(f64, 99), app.project.tempo_bpm);
    }
    // the copy moves too: the original finds it, and tells it where the original is now
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.rename("copies", tmp.dir, "elsewhere/copies", io);
    const copy2 = try std.fmt.allocPrint(arena, "{s}/elsewhere/copies/Song copy.3daw", .{base});
    {
        const app = try App.create(gpa, io, opts(song2, root));
        defer app.destroy();
        try testing.expectEqualStrings(copy2, app.history.meta.links.items[0].path.slice());
        try testing.expect(LC.isOk(app, 0));
        try testing.expectEqual(@as(f64, 130), app.project.tempo_bpm);
    }
    {
        var r = try core.history.persist.readRefs(gpa, try histDir(arena, copy2));
        defer r.deinit(gpa);
        try testing.expectEqualStrings(song2, r.meta.links.items[0].path.slice()); // the back-link
    }
    // 5. the copy is deleted: the original keeps all of itself; the link is missing (greyed),
    //    Locate refuses another project and takes the right one
    try tmp.dir.createDirPath(io, "x/a/b/c/d/e");
    try copyFlat(io, copy2, try std.fmt.allocPrint(arena, "{s}/x/a/b/c/d/e/Song copy.3daw", .{base}));
    try tmp.dir.deleteTree(io, "elsewhere");
    {
        const app = try App.create(gpa, io, opts(song2, root));
        defer app.destroy();
        try testing.expect(!LC.isOk(app, 0));
        try testing.expectEqual(@as(u32, 0), app.status().project.?.missing_media);
        try testing.expectEqual(@as(f64, 130), app.project.tempo_bpm);
        var undos: usize = 0;
        while (try app.undo()) undos += 1;
        try testing.expect(undos >= 4);
        try testing.expectEqual(@as(f64, 120), app.project.tempo_bpm);
        while (try app.redo()) {}
        try testing.expectError(error.LinkMissing, LC.open(app, 0, true));
        try testing.expectError(error.NotThatProject, LC.locate(app, 0, song2));
        try LC.locate(app, 0, try std.fmt.allocPrint(arena, "{s}/x/a/b/c/d/e/Song copy.3daw", .{base}));
        try testing.expect(LC.isOk(app, 0));
        try app.saveProject(song2);
    }
    // 6. the original is deleted: the copy still opens with all its history; its link is missing
    try tmp.dir.deleteTree(io, "moved");
    {
        const app = try App.create(gpa, io, opts(try std.fmt.allocPrint(arena, "{s}/x/a/b/c/d/e/Song copy.3daw", .{base}), root));
        defer app.destroy();
        try testing.expectEqual(@as(f64, 99), app.project.tempo_bpm);
        try testing.expect(!LC.isOk(app, 0));
        try testing.expect(app.media.get(m1) != null);
        try testing.expect(try app.undo());
        try testing.expectEqual(@as(f64, 110), app.project.tempo_bpm);
    }
}

fn nodeLabel(app: *App, id: u32) []const u8 {
    return app.history.tree.?.nodes.items[id].labelSlice();
}

/// The label of the newest step at or above `id` that is not a silent (folded-in) change.
fn stepLabel(app: *App, id_in: u32) []const u8 {
    const ns = app.history.tree.?.nodes.items;
    var id = id_in;
    while (ns[id].silent and ns[id].parent != core.history.nil) id = ns[id].parent;
    return ns[id].labelSlice();
}

test "app D133: relinking restores clips, take lanes, freezes, sampler zones and history-only media as one undoable step; survives crash, save and reopen; a moved project folder needs none" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const root = try std.fmt.allocPrint(arena, "{s}/recovery", .{base});
    const own = try std.fmt.allocPrint(arena, "{s}/{d}", .{ root, std.c.getpid() });
    const crashed = try std.fmt.allocPrint(arena, "{s}/99999998", .{root});
    try tmp.dir.createDirPath(io, "src");
    const names = [_][]const u8{ "a", "take", "frz", "zone", "late" };
    for (names, 0..) |n, i| try writeTone(gpa, io, tmp.dir, try std.fmt.allocPrint(arena, "src/{s}.wav", .{n}), 2400 + 1200 * i, 110 + 70 * @as(f64, @floatFromInt(i)));
    const song = try std.fmt.allocPrint(arena, "{s}/proj/Song.3daw", .{base});
    const opts = struct {
        fn f(folder: []const u8, rd: []const u8) app_mod.Options {
            return .{ .project_folder = folder, .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = rd, .missing_search_home = false };
        }
    }.f;
    var mailbox: mcp.Mailbox = .{};
    var ids: [5]core.MediaId = undefined;
    var take_clip: core.Id = 0;
    var frozen: core.Id = 0;
    var dev: core.Id = 0;
    var late_node: u32 = 0;
    {
        const app = try App.create(gpa, io, opts(song, root));
        defer app.destroy();
        for (names[0..4], ids[0..4]) |n, *id| id.* = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/src/{s}.wav", .{ base, n }));
        const tr = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Audio") } })).created;
        _ = try app.applyCommand(.{ .add_clip = .{ .track = tr, .media = ids[0], .start = 0, .length = q } });
        const pl = (try app.applyCommand(.{ .add_playlist = .{ .track = tr } })).created;
        take_clip = (try app.applyCommand(.{ .add_clip = .{ .track = tr, .media = ids[1], .start = q, .length = q } })).created;
        _ = try app.applyCommand(.{ .set_clip_lane = .{ .clip = take_clip, .lane = pl } });
        frozen = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Frozen") } })).created;
        _ = try app.applyCommand(.{ .add_clip = .{ .track = frozen, .media = ids[0], .start = 0, .length = q } });
        _ = try app.applyCommand(.{ .set_track_freeze = .{ .track = frozen, .media = ids[2] } });
        const mt = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi } })).created;
        dev = (try app.applyCommand(.{ .set_instrument = .{ .track = mt, .kind = .sampler } })).created;
        _ = try app.applyCommand(.{ .add_zone = .{ .device = dev, .media = ids[3] } });
        try app.saveProject(song);
        // imported after the save and never saved: only the history knows it
        ids[4] = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/src/late.wav", .{base}));
        _ = try app.applyCommand(.{ .add_clip = .{ .track = tr, .media = ids[4], .start = 2 * q, .length = q } });
        late_node = app.history.headNode();
    }
    // the media folder is moved to another place; the take is renamed there
    try tmp.dir.createDirPath(io, "elsewhere/stuff");
    var d = try tmp.dir.openDir(io, "proj/Song.3daw/media", .{ .iterate = true });
    var moved: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| if (e.kind == .file) try moved.append(arena, try arena.dupe(u8, e.name));
    d.close(io);
    try testing.expectEqual(@as(usize, 5), moved.items.len);
    for (moved.items) |n| {
        const to = if (std.mem.indexOf(u8, n, "take") != null) "renamed take.wav" else n;
        try tmp.dir.rename(try std.fmt.allocPrint(arena, "proj/Song.3daw/media/{s}", .{n}), tmp.dir, try std.fmt.allocPrint(arena, "elsewhere/stuff/{s}", .{to}), io);
    }
    for (moved.items) |n| try testing.expect(!exists(io, try std.fmt.allocPrint(arena, "{s}/media/{s}", .{ song, n })));
    {
        const app = try App.create(gpa, io, opts(song, root));
        defer app.destroy();
        try pump(app, &mailbox, missIdle);
        // the four the project uses (offline) and the one only a later step uses
        try testing.expectEqual(@as(usize, 5), app.miss.rows.items.len);
        var hist_only: usize = 0;
        for (app.miss.rows.items) |r| hist_only += @intFromBool(r.hist_only);
        try testing.expectEqual(@as(usize, 1), hist_only);
        try testing.expectEqual(@as(usize, 4), app.miss.offline.items.len);
        const n0 = app.history.nodeCount();
        const undo0 = app.history.undo_stack.items.len;
        // one Locate: the rest of the folder follows (the renamed take by hash)
        try app_mod.missing_ctl.relink(app, ids[0], try std.fmt.allocPrint(arena, "{s}/elsewhere/stuff/{s}", .{ base, moved.items[0] }), .locate);
        for (app.miss.rows.items) |r| try testing.expect(r.state == .found);
        try testing.expectEqual(@as(usize, 0), app.miss.offline.items.len);
        try testing.expectEqual(@as(u32, 0), app.status().project.?.missing_media);
        for (ids) |id| try testing.expect(app.media.get(id) != null);
        // every reference resolves: the clip, the take lane, the freeze, the sampler zone
        const p = &app.project;
        const tl = p.findClip(take_clip).?;
        try testing.expect(p.tracks.items[tl.track].clips.items[tl.clip].lane != core.project.none);
        try testing.expect(p.findMedia(p.tracks.items[tl.track].clips.items[tl.clip].media) != null);
        try testing.expectEqual(ids[2], p.findTrack(frozen).?.freeze.media);
        var zone_media: core.MediaId = 0;
        for (p.tracks.items) |t| for (t.zones.items) |z| if (z.device == dev) {
            zone_media = z.media;
        };
        try testing.expectEqual(ids[3], zone_media);
        for (ids[0..4]) |id| try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ song, p.findMedia(id).?.path.slice() })));
        // ONE step, an action on the graph
        try testing.expectEqual(n0 + 1, app.history.nodeCount());
        try testing.expectEqual(undo0 + 1, app.history.undo_stack.items.len);
        const head = app.history.headNode();
        try testing.expectEqualStrings("relink 5 media", nodeLabel(app, head));
        try testing.expect(!app.history.tree.?.nodes.items[head].silent);
        const g = app.core.historyGraph().?;
        try testing.expectEqual(head, g.head);
        try testing.expect(!g.nodes[head].silent);
        // undo / redo it
        try testing.expect(try app.undo());
        try testing.expect(app.history.headNode() != head);
        try testing.expect(try app.redo());
        try testing.expectEqual(head, app.history.headNode());
        // the step only history knew: its media plays when the history goes there
        try app.core.historyNav(.{ .op = .jump, .node = late_node });
        app.frame(&mailbox);
        try testing.expect(app.project.findMedia(ids[4]) != null);
        try testing.expect(app.media.get(ids[4]) != null);
        try app.core.historyNav(.{ .op = .jump, .node = head });
        app.frame(&mailbox);
        // the crash backup has it: a "crashed" copy of this session's backup
        try pump(app, &mailbox, backupCurrent);
        try copyFlat(io, own, crashed);
    }
    // recovered after a "crash": the relink step and the media are there
    {
        const app = try App.create(gpa, io, opts(try std.fmt.allocPrint(arena, "{s}/Other.3daw", .{base}), root));
        defer app.destroy();
        try testing.expect(app.rec.offer != null);
        try app_mod.recovery_ctl.answer(app, .recover);
        try testing.expect(std.mem.endsWith(u8, app.folder, "Song.3daw"));
        try testing.expectEqualStrings("relink 5 media", stepLabel(app, app.history.headNode()));
        try testing.expectEqual(@as(u32, 0), app.status().project.?.missing_media);
        for (ids[0..4]) |id| try testing.expect(app.media.get(id) != null);
        try app.saveProject(app.folder);
    }
    // saved and reopened: nothing missing, the step is on the graph
    {
        const app = try App.create(gpa, io, opts(song, root));
        defer app.destroy();
        try testing.expectEqual(@as(usize, 0), app.miss.rows.items.len);
        var found = false;
        for (app.history.tree.?.nodes.items) |n| found = found or std.mem.eql(u8, n.labelSlice(), "relink 5 media");
        try testing.expect(found);
    }
    // the project folder moves as a whole: paths are relative, nothing to relink
    try tmp.dir.createDirPath(io, "new place");
    try tmp.dir.rename("proj", tmp.dir, "new place/proj2", io);
    {
        const app = try App.create(gpa, io, opts(try std.fmt.allocPrint(arena, "{s}/new place/proj2/Song.3daw", .{base}), root));
        defer app.destroy();
        try testing.expectEqual(@as(usize, 0), app.miss.rows.items.len);
        for (ids) |id| try testing.expect(app.media.get(id) != null);
        try testing.expect(try app.undo());
    }
}

test "app ⌥-drag duplicate: the UI's copy request lands copies on another track in one undo step named \"duplicate clips\"; ⌥ pressed mid-drag folds into the drag's step" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try writeSaw(gpa, io, tmp.dir, "saw.wav");
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Dup.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    const media = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/saw.wav", .{base}));
    const a = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("A") } })).created;
    const b = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("B") } })).created;
    const c = (try app.applyCommand(.{ .add_clip = .{ .track = a, .media = media, .start = 0, .length = 2 * q } })).created;
    const head = struct {
        fn label(ap: *App) []const u8 {
            const t = ap.history.tree.?;
            return t.nodes.items[t.head].labelSlice();
        }
    }.label;
    const depth0 = app.history.undo_stack.items.len;

    // ⌥-drag from A to B, 8 beats later (seldrag_ui sends one `.copy`)
    try app.applyUiRequest(.{ .arrange = .{ .op = .copy, .clips = &.{c}, .tracks = &.{a}, .to = &.{b}, .delta = 8 * q } });
    try testing.expectEqual(depth0 + 1, app.history.undo_stack.items.len);
    try testing.expectEqualStrings("duplicate_clips", head(app));
    const tb = &app.project.tracks.items[app.project.trackIndex(b).?];
    try testing.expectEqual(@as(usize, 1), tb.clips.items.len);
    const copy = tb.clips.items[0];
    try testing.expectEqual(@as(core.Tick, 8 * q), copy.start);
    try testing.expectEqual(media, copy.media);
    try testing.expect(copy.id != c);
    try testing.expect(app.project.findClip(c) != null); // the original stays
    try testing.expect(try app.undo());
    try testing.expectEqual(@as(usize, 0), app.project.tracks.items[app.project.trackIndex(b).?].clips.items.len);

    // a live move drag (coalesced edits) turned into a copy by ⌥: the clip goes back in the same
    // step, the copy folds into it — still one undo step, named for the copy
    const key: u64 = 0x5EED_0000_0001;
    try app.applyUiRequest(.{ .edit = .{ .cmd = .{ .move_clip = .{ .clip = c, .track = a, .start = 4 * q } }, .coalesce = key } });
    try app.applyUiRequest(.{ .edit = .{ .cmd = .{ .move_clip = .{ .clip = c, .track = a, .start = 0 } }, .coalesce = key } });
    try app.applyUiRequest(.{ .arrange = .{ .op = .copy, .clips = &.{c}, .tracks = &.{a}, .delta = 12 * q, .group = key } });
    try testing.expectEqual(depth0 + 1, app.history.undo_stack.items.len);
    try testing.expectEqualStrings("duplicate_clips", head(app));
    const ta = &app.project.tracks.items[app.project.trackIndex(a).?];
    try testing.expectEqual(@as(usize, 2), ta.clips.items.len);
    try testing.expectEqual(@as(core.Tick, 0), ta.clips.items[app.project.findClip(c).?.clip].start);
    try testing.expect(try app.undo());
    try testing.expectEqual(@as(usize, 1), app.project.tracks.items[app.project.trackIndex(a).?].clips.items.len);
    try testing.expectEqual(@as(core.Tick, 0), app.project.tracks.items[app.project.trackIndex(a).?].clips.items[0].start);
    try testing.expectEqual(depth0, app.history.undo_stack.items.len);
}

test "app D132 follow-up: Save As copies every media file the history uses, so the new project's undo resolves them all" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const root = try std.fmt.allocPrint(arena, "{s}/recovery", .{base});
    try tmp.dir.createDirPath(io, "src");
    try writeTone(gpa, io, tmp.dir, "src/a.wav", 2400, 200);
    try writeTone(gpa, io, tmp.dir, "src/late.wav", 3600, 500);
    const song = try std.fmt.allocPrint(arena, "{s}/one/Song.3daw", .{base});
    const v2 = try std.fmt.allocPrint(arena, "{s}/two/Song v2.3daw", .{base});
    const v3 = try std.fmt.allocPrint(arena, "{s}/three/Song v3.3daw", .{base});
    const opts = struct {
        fn f(folder: []const u8, rd: []const u8) app_mod.Options {
            return .{ .project_folder = folder, .device = .none, .plugins = no_scan, .sample_rate = 48_000, .recovery_dir = rd, .missing_search_home = false };
        }
    }.f;
    var mailbox: mcp.Mailbox = .{};
    var a: core.MediaId = 0;
    var late: core.MediaId = 0;
    var late_node: u32 = 0;
    {
        const app = try App.create(gpa, io, opts(song, root));
        defer app.destroy();
        a = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/src/a.wav", .{base}));
        const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("A") } })).created;
        _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = a, .start = 0, .length = q } });
        try app.saveProject(song);
        // an import the file never saved: only history steps use it
        late = try app.importAudio(try std.fmt.allocPrint(arena, "{s}/src/late.wav", .{base}));
        _ = try app.applyCommand(.{ .add_clip = .{ .track = t, .media = late, .start = q, .length = q } });
        late_node = app.history.headNode();
    }
    // reopened at the saved state: `late` is not the project's, only its history's
    {
        const app = try App.create(gpa, io, opts(song, root));
        defer app.destroy();
        try testing.expect(app.project.findMedia(late) == null);
        try testing.expect(app.media.get(late) != null); // loaded from the folder for the history
        // Save As (the blocking path)
        try app.saveProject(v2);
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/media/0001-a.wav", .{v2})));
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/media/0002-late.wav", .{v2})));
    }
    // the first folder goes: the new one stands on its own
    try tmp.dir.deleteTree(io, "one");
    {
        const app = try App.create(gpa, io, opts(v2, root));
        defer app.destroy();
        try testing.expectEqual(@as(usize, 0), app.miss.rows.items.len);
        try testing.expect(app.media.get(late) != null);
        // its history reaches the late step, and it plays
        try app.core.historyNav(.{ .op = .jump, .node = late_node });
        app.frame(&mailbox);
        try testing.expect(app.project.findMedia(late) != null);
        try testing.expect(app.media.get(late) != null);
        try app.core.historyNav(.{ .op = .chrono_back });
        app.frame(&mailbox);
        // Save As over MCP (the worker path)
        var j: mcp.Job = .{ .req = .{ .save = v3 }, .arena = arena };
        try mailbox.post(io, &j);
        try pumpJob(app, &mailbox, &j);
        try testing.expect(exists(io, try std.fmt.allocPrint(arena, "{s}/media/0002-late.wav", .{v3})));
    }
    try tmp.dir.deleteTree(io, "two");
    {
        const app = try App.create(gpa, io, opts(v3, root));
        defer app.destroy();
        try testing.expectEqual(@as(usize, 0), app.miss.rows.items.len);
        try testing.expectEqual(@as(u32, 0), app.status().project.?.missing_media);
        try testing.expect(app.media.get(a) != null and app.media.get(late) != null);
    }
}

test "app D142 Specimen Lab: Export / Import through the file dialogs (one undo step), and a browser-prototype patch loads" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const app = try App.create(gpa, io, .{ .project_folder = try std.fmt.allocPrint(arena, "{s}/Lab.3daw", .{base}), .device = .none, .plugins = no_scan, .sample_rate = 48_000 });
    defer app.destroy();
    const S = core.fx.specimen;
    const t = (try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Alien"), .kind = .midi } })).created;
    const d = (try app.applyCommand(.{ .set_instrument = .{ .track = t, .kind = .specimen } })).created;
    const dev = struct {
        fn of(ap: *App, id: core.Id) *const core.Device {
            const l = ap.project.findDevice(id).?;
            return &ap.project.tracks.items[l.track].devices.items[l.device];
        }
    }.of;
    _ = try app.applyCommand(.{ .set_fx_param = .{ .device = d, .param = S.atonality, .value = 0.5 } });
    _ = try app.applyCommand(.{ .set_fx_param = .{ .device = d, .param = S.dna0 + 2, .value = 0.3 } });
    _ = try app.applyCommand(.{ .specimen_slot = .{ .device = d, .slot = 3, .op = .store } });
    _ = try app.applyCommand(.{ .set_fx_param = .{ .device = d, .param = S.branch_mode, .value = 2 } });
    const saved = dev(app, d).fx;

    // Export: the save dialog's answer gets the extension
    try app_mod.file_dialog.answer(&.{try std.fmt.allocPrint(arena, "{s}/mine", .{base})});
    try app.applyUiRequest(.{ .specimen_file = .{ .device = d, .op = .save } });
    try tmp.dir.access(io, "mine.specimen.json", .{});
    try testing.expect(app_mod.file_dialog.last_ask.?.save);

    // change everything, then Import: params and slots come back as one step
    _ = try app.applyCommand(.{ .set_fx_param = .{ .device = d, .param = S.atonality, .value = 0.1 } });
    _ = try app.applyCommand(.{ .specimen_slot = .{ .device = d, .slot = 3, .op = .clear } });
    _ = try app.applyCommand(.{ .specimen_slot = .{ .device = d, .slot = 5, .op = .store } });
    const depth = app.history.undo_stack.items.len;
    try app_mod.file_dialog.answer(&.{try std.fmt.allocPrint(arena, "{s}/mine.specimen.json", .{base})});
    try app.applyUiRequest(.{ .specimen_file = .{ .device = d, .op = .open } });
    try testing.expectEqual(depth + 1, app.history.undo_stack.items.len);
    try testing.expectEqualStrings("import_specimen", app.history.tree.?.nodes.items[app.history.tree.?.head].labelSlice());
    try testing.expectEqualSlices(f32, &saved, &dev(app, d).fx);
    try testing.expect(dev(app, d).slots[3].used and !dev(app, d).slots[5].used);
    try testing.expectEqual(@as(f32, 0.5), dev(app, d).slots[3].fx[S.atonality]);
    try testing.expectEqual(@as(f32, 0), dev(app, d).slots[3].fx[S.branch_mode]);
    try testing.expect(try app.undo());
    try testing.expectEqual(@as(f32, 0.1), dev(app, d).fx[S.atonality]);
    try testing.expect(!dev(app, d).slots[3].used and dev(app, d).slots[5].used);

    // a patch saved by the browser prototype
    try tmp.dir.writeFile(io, .{ .sub_path = "proto.specimen.json", .data =
        \\{"v":1,"engine":{"seedHash":41456,"bulbMode":"LAYERED","atonality":0.4,"growAll":0.6,
        \\ "seed":{"atk":0.2,"fmIndex":0.7,"reverb":0.5},"chromLocks":{},"geneLocks":{},"branches":[]},
        \\ "stars":[]}
    });
    try app_mod.file_dialog.answer(&.{try std.fmt.allocPrint(arena, "{s}/proto.specimen.json", .{base})});
    try app.applyUiRequest(.{ .specimen_file = .{ .device = d, .op = .open } });
    try testing.expect(std.mem.indexOf(u8, app.message(), "browser-prototype") != null);
    try testing.expectEqual(@as(f32, 1456), dev(app, d).fx[S.seed_a]);
    try testing.expectEqual(@as(f32, 4), dev(app, d).fx[S.branch_mode]);
    try testing.expectEqual(@as(f32, 0.4), dev(app, d).fx[S.atonality]);

    // a file that is not a Specimen is refused with a message, nothing changes
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{\"format\":\"3daw-project\"}" });
    const depth2 = app.history.undo_stack.items.len;
    try app_mod.file_dialog.answer(&.{try std.fmt.allocPrint(arena, "{s}/bad.json", .{base})});
    try app.applyUiRequest(.{ .specimen_file = .{ .device = d, .op = .open } });
    try testing.expect(std.mem.indexOf(u8, app.message(), "NotASpecimen") != null);
    try testing.expectEqual(depth2, app.history.undo_stack.items.len);
}
