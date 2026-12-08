//! End-to-end MCP test: a real server on an ephemeral loopback port, a fake Host that owns a
//! `core.Project` + `core.History` (so this works before the real app exists) serviced by a
//! "UI thread", and this test acting as an MCP client over HTTP.
const std = @import("std");
const core = @import("core");
const mcp = @import("mcp");

const Io = std.Io;
const testing = std.testing;
const Stringify = std.json.Stringify;

/// Stand-in for the app: same single edit path (History.do), fake import, fake transport.
const FakeHost = struct {
    gpa: std.mem.Allocator,
    project: core.Project = .{},
    history: core.History = .{},
    playing: bool = false,
    playhead: core.Tick = 0,
    clicks: u32 = 0,

    fn deinit(h: *FakeHost) void {
        h.history.deinit(h.gpa);
        h.project.deinit(h.gpa);
    }

    pub fn applyCommand(h: *FakeHost, c: core.Command) !core.project.Applied {
        return h.history.do(h.gpa, &h.project, c, 0);
    }
    pub fn eqBand(h: *FakeHost, device: core.Id, band: u8) !core.EqBand {
        const loc = h.project.findDevice(device) orelse return error.NotFound;
        if (band >= core.project.eq_bands) return error.BadValue;
        return h.project.tracks.items[loc.track].devices.items[loc.device].eq[band];
    }
    pub fn undo(h: *FakeHost) !bool {
        return h.history.undo(h.gpa, &h.project);
    }
    pub fn redo(h: *FakeHost) !bool {
        return h.history.redo(h.gpa, &h.project);
    }
    pub fn projectJson(h: *FakeHost, s: *Stringify) !void {
        try mcp.writeProjectJson(s, &h.project);
    }
    pub fn transport(h: *FakeHost, t: mcp.Transport) !void {
        switch (t) {
            .play => h.playing = true,
            .stop => h.playing = false,
            .locate => |tick| h.playhead = tick,
            else => return error.Unsupported,
        }
    }
    pub fn status(h: *FakeHost) mcp.Status {
        return .{ .playhead = h.playhead, .playing = h.playing };
    }
    /// Faked: registers 10 s of 48 kHz stereo without reading the file.
    pub fn importAudio(h: *FakeHost, path: []const u8) !core.MediaId {
        if (!std.mem.endsWith(u8, path, ".wav")) return error.UnsupportedFormat;
        return h.project.addMedia(h.gpa, path, 48_000, 2, 480_000);
    }
    pub fn uiTree(h: *FakeHost, s: *Stringify) !void {
        try s.write(.{ .schema = "3daw.ui-tree/1", .root = .{ .id = "app", .role = "window", .name = "3DAW", .tracks = h.project.tracks.items.len } });
    }
    pub fn click(h: *FakeHost, t: mcp.ClickTarget) !mcp.ClickResult {
        h.clicks += 1;
        return switch (t) {
            .id => |id| .{ .hit = id, .x = 10, .y = 10 },
            .point => |p| .{ .x = p.x, .y = p.y },
        };
    }
    pub fn screenshot(_: *FakeHost, arena: std.mem.Allocator, _: ?[]const u8) ![]u8 {
        return arena.dupe(u8, "\x89PNG\r\n\x1a\nfake");
    }
};

const UiThread = struct {
    io: Io,
    mailbox: *mcp.Mailbox,
    host: mcp.Host,
    stop: std.atomic.Value(bool) = .init(false),
    frames: u64 = 0,

    fn run(u: *UiThread) void {
        while (!u.stop.load(.acquire)) {
            _ = mcp.service(u.mailbox, u.io, u.host, .{});
            u.frames += 1;
            u.io.sleep(.fromMicroseconds(500), .awake) catch {};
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
        if (v.object.get("error")) |e| {
            std.debug.print("rpc {s} error: {s}\n", .{ method, r.body });
            _ = e;
            return error.RpcError;
        }
        return v.object.get("result").?.object;
    }

    /// tools/call; returns structuredContent and fails the test on isError.
    fn call(c: *Client, name: []const u8, args: anytype) !std.json.ObjectMap {
        const res = try c.rpc("tools/call", .{ .name = name, .arguments = args });
        if (res.get("isError").?.bool) {
            std.debug.print("tool {s} failed: {s}\n", .{ name, res.get("content").?.array.items[0].object.get("text").?.string });
            return error.ToolError;
        }
        return res.get("structuredContent").?.object;
    }

    /// tools/call that must fail with isError; returns the message.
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

test "e2e: MCP client builds a song through the server and a fake host" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fake: FakeHost = .{ .gpa = gpa };
    defer fake.deinit();
    var mailbox: mcp.Mailbox = .{};
    var ui: UiThread = .{ .io = io, .mailbox = &mailbox, .host = mcp.Host.of(FakeHost, &fake) };
    const ui_thread = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
    defer {
        ui.stop.store(true, .release);
        ui_thread.join();
    }

    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0, .tokens_json = "{\"schema\":\"test-tokens\"}" });
    defer srv.stop();
    try testing.expect(srv.port != 0);

    // discovery file in a temp dir points at this server
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var disc = try mcp.Discovery.create(io, tmp.dir, srv.port);
    defer disc.remove(io);
    const found = (try mcp.discovery.findInstance(io, gpa, tmp.dir)).?;
    defer gpa.free(found);

    var c: Client = .{ .io = io, .gpa = gpa, .arena = arena, .url = found };

    // --- handshake (previous protocol version), stateless discover (current), notification
    const init = try c.rpc("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = .{}, .clientInfo = .{ .name = "e2e", .version = "0" } });
    try testing.expectEqualStrings("2025-11-25", init.get("protocolVersion").?.string);
    const disco = try c.rpc("server/discover", .{});
    try testing.expectEqualStrings("2026-07-28", disco.get("supportedVersions").?.array.items[0].string);
    {
        const r = try mcp.client.post(io, gpa, c.url, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", .{});
        defer r.deinit(gpa);
        try testing.expectEqual(@as(u16, 202), r.status);
    }

    // --- tools/list: generated command tools + hand tools
    const tl = try c.rpc("tools/list", .{});
    const tools = tl.get("tools").?.array.items;
    try testing.expectEqual(mcp.server.tool_count, tools.len);
    var saw_eq = false;
    for (tools) |t| if (std.mem.eql(u8, t.object.get("name").?.string, "eq_set_band")) {
        saw_eq = true;
        const props = t.object.get("inputSchema").?.object.get("properties").?.object;
        try testing.expect(props.get("value").?.object.get("properties").?.object.get("kind") != null);
    };
    try testing.expect(saw_eq);

    // --- build a song
    const drums: i64 = int(try c.call("track_add", .{ .name = "Drums" }), "created");
    const bass: i64 = int(try c.call("track_add", .{ .name = "Bass", .color = 0x3366ff }), "created");
    try testing.expect(drums != bass);
    const media = int(try c.call("media_import", .{ .path = "/fake/loop.wav" }), "media");
    try testing.expectEqualStrings("UnsupportedFormat", try c.callErr("media_import", .{ .path = "/fake/loop.mp3" }));

    const q = core.time.ticks_per_quarter;
    const clip1 = int(try c.call("clip_add", .{ .track = drums, .media = media, .start = 0, .length = 4 * q, .name = "beat" }), "created");
    const clip2 = int(try c.call("clip_add", .{ .track = bass, .media = media, .start = 4 * q, .length = 4 * q }), "created");
    _ = try c.call("clip_move", .{ .clip = clip2, .track = drums, .start = 8 * q });
    _ = try c.call("clip_trim", .{ .clip = clip1, .start = q, .length = 2 * q, .offset = 24_000 });
    const eq = int(try c.call("device_add", .{ .track = bass, .kind = "eq" }), "created");
    _ = try c.call("eq_set_band", .{ .device = eq, .band = 2, .value = .{ .on = true, .kind = "bell", .freq_hz = 3000, .gain_db = -4.5, .q = 2 } });
    _ = try c.call("project_set_tempo", .{ .bpm = 128 });

    // tool-level errors reach the model as isError results
    try testing.expectEqualStrings("NotFound", try c.callErr("clip_move", .{ .clip = 999, .track = drums, .start = 0 }));
    try testing.expectEqualStrings("BadValue", try c.callErr("eq_set_band", .{ .device = eq, .band = 30, .value = .{ .on = true } }));
    const bad = try c.callErr("track_set_gain", .{ .track = drums });
    try testing.expect(std.mem.indexOf(u8, bad, "MissingField") != null and std.mem.indexOf(u8, bad, "db") != null);

    // --- undo the tempo + EQ edits, redo the EQ
    try testing.expect((try c.call("project_undo", .{})).get("undone").?.bool); // tempo
    try testing.expect((try c.call("project_undo", .{})).get("undone").?.bool); // eq band
    var p = try c.call("project_get", .{});
    try testing.expectEqual(@as(f64, 120), num(p.get("tempo_bpm").?));
    var bass_t = p.get("tracks").?.array.items[1].object;
    try testing.expectEqual(@as(f64, 0), num(bass_t.get("devices").?.array.items[0].object.get("eq").?.array.items[2].object.get("gain_db").?));
    try testing.expect((try c.call("project_redo", .{})).get("redone").?.bool);

    // --- verify through the resource as well as the tool
    const rr = try c.rpc("resources/read", .{ .uri = "project://current" });
    const text = rr.get("contents").?.array.items[0].object.get("text").?.string;
    p = (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).object;
    const tracks = p.get("tracks").?.array.items;
    try testing.expectEqual(@as(usize, 2), tracks.len);
    try testing.expectEqualStrings("Drums", tracks[0].object.get("name").?.string);
    const dclips = tracks[0].object.get("clips").?.array.items;
    try testing.expectEqual(@as(usize, 2), dclips.len); // clip2 moved onto Drums
    try testing.expectEqual(q, int(dclips[0].object, "start")); // trimmed
    try testing.expectEqual(2 * q, int(dclips[0].object, "length"));
    try testing.expectEqual(@as(i64, 24_000), int(dclips[0].object, "offset"));
    try testing.expectEqualStrings("beat", dclips[0].object.get("name").?.string);
    try testing.expectEqual(8 * q, int(dclips[1].object, "start"));
    try testing.expectEqual(@as(usize, 0), tracks[1].object.get("clips").?.array.items.len);
    bass_t = tracks[1].object;
    const band = bass_t.get("devices").?.array.items[0].object.get("eq").?.array.items[2].object;
    try testing.expect(band.get("on").?.bool);
    try testing.expectEqual(@as(f64, -4.5), num(band.get("gain_db").?));
    try testing.expectEqual(@as(f64, 120), num(p.get("tempo_bpm").?)); // tempo still undone

    // --- eq_set_band is a partial update: omitted fields keep their current values
    _ = try c.call("eq_set_band", .{ .device = eq, .band = 2, .value = .{ .gain_db = -6 } });
    p = try c.call("project_get", .{});
    const band2 = p.get("tracks").?.array.items[1].object.get("devices").?.array.items[0].object.get("eq").?.array.items[2].object;
    try testing.expect(band2.get("on").?.bool); // not reset to the default (false)
    try testing.expectEqual(@as(f64, 3000), num(band2.get("freq_hz").?));
    try testing.expectEqual(@as(f64, 2), num(band2.get("q").?));
    try testing.expectEqual(@as(f64, -6), num(band2.get("gain_db").?));
    try testing.expectEqualStrings("NotFound", try c.callErr("eq_set_band", .{ .device = 999, .band = 0, .value = .{ .on = true } }));
    const unk = try c.callErr("eq_set_band", .{ .device = eq, .band = 0, .value = .{ .gain = 1 } });
    try testing.expect(std.mem.indexOf(u8, unk, "UnknownField") != null);

    // --- transport + status, UI tools, unsupported host method
    _ = try c.call("transport_locate", .{ .tick = 4 * q });
    _ = try c.call("transport_play", .{});
    const st = try c.call("status_get", .{});
    try testing.expect(st.get("playing").?.bool);
    try testing.expectEqual(4 * q, int(st, "playhead"));
    try testing.expectEqualStrings("Unsupported", try c.callErr("render_offline", .{ .start = 0, .end = q, .path = "/tmp/x.wav" }));
    try testing.expectEqualStrings("app", (try c.call("ui_get_tree", .{})).get("root").?.object.get("id").?.string);
    try testing.expectEqualStrings("transport_play", (try c.call("ui_click", .{ .id = "transport_play" })).get("hit").?.string);
    const shot = try c.rpc("tools/call", .{ .name = "ui_screenshot", .arguments = .{} });
    try testing.expectEqualStrings("image/png", shot.get("content").?.array.items[0].object.get("mimeType").?.string);
    const tok = try c.rpc("resources/read", .{ .uri = "design://tokens" });
    try testing.expectEqualStrings("{\"schema\":\"test-tokens\"}", tok.get("contents").?.array.items[0].object.get("text").?.string);

    // --- protocol-level: unknown tool is a JSON-RPC error
    {
        const r = try mcp.client.post(io, gpa, c.url, "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"}}", .{});
        defer r.deinit(gpa);
        try testing.expect(std.mem.indexOf(u8, r.body, "-32602") != null);
    }

    // --- DNS-rebinding defence: foreign Host or Origin -> 403; loopback Origin ok; no token needed
    const ping = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    {
        const r = try mcp.client.post(io, gpa, c.url, ping, .{ .host_header = "evil.example:80" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(u16, 403), r.status);
    }
    {
        const r = try mcp.client.post(io, gpa, c.url, ping, .{ .origin = "https://evil.example" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(u16, 403), r.status);
    }
    {
        var ob: [64]u8 = undefined;
        const r = try mcp.client.post(io, gpa, c.url, ping, .{ .origin = try std.fmt.bufPrint(&ob, "http://localhost:{d}", .{srv.port}) });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(u16, 200), r.status);
    }
    {
        const r = try mcp.client.post(io, gpa, c.url, "", .{ .method = "GET" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(u16, 405), r.status);
    }

    // the fake host's project matches what MCP reported (edits really went through History)
    try testing.expectEqual(@as(usize, 2), fake.project.tracks.items.len);
    try testing.expect(fake.clicks == 1);
}

test "e2e: stdio bridge proxies newline-delimited JSON-RPC" {
    const io = testing.io;
    const gpa = testing.allocator;
    var fake: FakeHost = .{ .gpa = gpa };
    defer fake.deinit();
    var mailbox: mcp.Mailbox = .{};
    var ui: UiThread = .{ .io = io, .mailbox = &mailbox, .host = mcp.Host.of(FakeHost, &fake) };
    const ui_thread = try std.Thread.spawn(.{}, UiThread.run, .{&ui});
    defer {
        ui.stop.store(true, .release);
        ui_thread.join();
    }
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = 0 });
    defer srv.stop();
    var ub: [64]u8 = undefined;

    var in: Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"track_add","arguments":{"name":"Keys"}}}
        \\
    );
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try mcp.bridge.bridge(io, gpa, .{ .url = srv.url(&ub) }, &in, &out.writer);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        const v = try std.json.parseFromSlice(std.json.Value, gpa, l, .{});
        defer v.deinit();
        try testing.expect(v.value.object.get("result") != null);
    }
    try testing.expectEqual(@as(usize, 2), n); // the notification produced no line
    try testing.expectEqualStrings("Keys", fake.project.tracks.items[0].name.slice());
}
