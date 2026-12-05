//! MCP server for R8: Streamable HTTP transport (JSON responses, no SSE stream)
//! bound to 127.0.0.1, with Host/Origin checks (DNS-rebinding defence) and a
//! per-launch bearer token published in a 0600 discovery file.
//!
//! Threading: this file runs on the *MCP thread*. It never reads or writes UI
//! state. Each tool call becomes a `Job` posted to the UI thread's mailbox; the
//! UI thread executes it between frames and signals completion. The audio
//! thread is never involved (engine tools would go through the same lock-free
//! command queue the UI uses).
const std = @import("std");
const Io = std.Io;

/// 2026-07-28 is stateless (server/discover, no initialize, no sessions); older
/// versions use the initialize handshake. We answer both.
pub const protocol_versions = [_][]const u8{ "2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26" };

pub const Tool = enum { get_ui_tree, click, screenshot, get_motion_log, wait_for_idle, set_reduced_motion };

pub const Job = struct {
    tool: Tool,
    args: std.json.ObjectMap,
    /// Allocator owned by the MCP thread; only used by the UI thread while the
    /// MCP thread is blocked waiting on `done`, so there is no concurrent use.
    arena: std.mem.Allocator,
    done: Io.Event = .unset,
    result: union(enum) { pending, json: []u8, png: []u8, err: []const u8 } = .pending,
    // wait_for_idle bookkeeping
    deadline_frame: u64 = 0,
};

/// Unbounded-in-practice MPSC mailbox, UI thread is the single consumer.
/// A mutex is fine here: neither side is the audio thread.
pub const Mailbox = struct {
    mutex: Io.Mutex = .init,
    items: [64]*Job = undefined,
    len: usize = 0,

    pub fn post(m: *Mailbox, io: Io, job: *Job) !void {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        if (m.len == m.items.len) return error.MailboxFull;
        m.items[m.len] = job;
        m.len += 1;
    }

    /// Non-blocking for the UI thread: if the MCP thread holds the lock, try next frame.
    pub fn drain(m: *Mailbox, io: Io, out: []*Job) usize {
        if (!m.mutex.tryLock()) return 0;
        defer m.mutex.unlock(io);
        const n = m.len;
        @memcpy(out[0..n], m.items[0..n]);
        m.len = 0;
        return n;
    }
};

pub const Server = struct {
    io: Io,
    gpa: std.mem.Allocator,
    mailbox: *Mailbox,
    port: u16,
    token: [32]u8, // hex of 16 random bytes
    tools_json: []const u8 = tools_list_json,
    tokens_json: []const u8, // design/tokens.json, served as a resource

    pub fn run(srv: *Server) void {
        srv.serve() catch |e| std.log.err("mcp server stopped: {t}", .{e});
    }

    fn serve(srv: *Server) !void {
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", srv.port);
        var listener = try addr.listen(srv.io, .{ .reuse_address = true });
        defer listener.deinit(srv.io);
        std.log.info("MCP listening on http://127.0.0.1:{d}/mcp", .{srv.port});
        while (true) {
            const stream = listener.accept(srv.io) catch |e| {
                std.log.warn("accept: {t}", .{e});
                continue;
            };
            srv.handleConn(stream) catch |e| std.log.debug("conn: {t}", .{e});
            stream.close(srv.io);
        }
    }

    fn handleConn(srv: *Server, stream: Io.net.Stream) !void {
        var rbuf: [64 * 1024]u8 = undefined;
        var wbuf: [64 * 1024]u8 = undefined;
        var sr = stream.reader(srv.io, &rbuf);
        var sw = stream.writer(srv.io, &wbuf);
        var hs = std.http.Server.init(&sr.interface, &sw.interface);
        while (true) {
            var req = hs.receiveHead() catch |e| switch (e) {
                error.HttpConnectionClosing => return,
                else => return e,
            };
            var arena_state = std.heap.ArenaAllocator.init(srv.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            // Copy the headers we need before the body reader invalidates them.
            var host: ?[]const u8 = null;
            var origin: ?[]const u8 = null;
            var auth: ?[]const u8 = null;
            var mcp_method: ?[]const u8 = null;
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                const v = try arena.dupe(u8, h.value);
                if (std.ascii.eqlIgnoreCase(h.name, "host")) host = v;
                if (std.ascii.eqlIgnoreCase(h.name, "origin")) origin = v;
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) auth = v;
                if (std.ascii.eqlIgnoreCase(h.name, "mcp-method")) mcp_method = v;
            }
            const method = req.head.method;
            const target = try arena.dupe(u8, req.head.target);

            if (!std.mem.eql(u8, target, "/mcp")) {
                try req.respond("not found\n", .{ .status = .not_found });
                continue;
            }
            // DNS rebinding defence: Host must be loopback, Origin (if any) must be loopback.
            if (!srv.loopbackAuthority(host, false) or (origin != null and !srv.loopbackAuthority(origin, true))) {
                try req.respond("forbidden origin\n", .{ .status = .forbidden });
                continue;
            }
            if (!srv.tokenOk(auth)) {
                try req.respond("missing or bad bearer token\n", .{
                    .status = .unauthorized,
                    .extra_headers = &.{.{ .name = "www-authenticate", .value = "Bearer realm=\"3daw\"" }},
                });
                continue;
            }
            switch (method) {
                .POST => {},
                .GET => { // no server-initiated SSE stream in the experiment
                    try req.respond("", .{ .status = .method_not_allowed, .extra_headers = &.{.{ .name = "allow", .value = "POST, DELETE" }} });
                    continue;
                },
                .DELETE => {
                    try req.respond("", .{ .status = .ok });
                    continue;
                },
                else => {
                    try req.respond("", .{ .status = .method_not_allowed });
                    continue;
                },
            }

            var body_buf: [4096]u8 = undefined;
            const body_reader = req.readerExpectContinue(&body_buf) catch |e| return e;
            const body = body_reader.allocRemaining(arena, .limited(1 << 20)) catch |e| return e;

            const reply = srv.handleRpc(arena, body, mcp_method) catch |e| blk: {
                std.log.warn("rpc error: {t}", .{e});
                break :blk Reply{ .status = .bad_request, .body = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}" };
            };
            try req.respond(reply.body, .{
                .status = reply.status,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        }
    }

    fn loopbackAuthority(srv: *Server, value: ?[]const u8, is_origin: bool) bool {
        const v = value orelse return false;
        var buf: [64]u8 = undefined;
        const prefix = if (is_origin) "http://" else "";
        for ([_][]const u8{ "127.0.0.1", "localhost", "[::1]" }) |h| {
            const want = std.fmt.bufPrint(&buf, "{s}{s}:{d}", .{ prefix, h, srv.port }) catch return false;
            if (std.mem.eql(u8, v, want)) return true;
        }
        return false;
    }

    fn tokenOk(srv: *Server, auth: ?[]const u8) bool {
        const a = auth orelse return false;
        const pfx = "Bearer ";
        if (!std.mem.startsWith(u8, a, pfx)) return false;
        const got = a[pfx.len..];
        if (got.len != srv.token.len) return false;
        // constant-time compare
        var diff: u8 = 0;
        for (got, srv.token) |x, y| diff |= x ^ y;
        return diff == 0;
    }

    const Reply = struct { status: std.http.Status = .ok, body: []const u8 };

    fn handleRpc(srv: *Server, arena: std.mem.Allocator, body: []const u8, mcp_method: ?[]const u8) !Reply {
        const msg = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        if (msg != .object) return error.NotObject;
        const obj = msg.object;
        const method = (obj.get("method") orelse return error.NoMethod).string;
        const id = obj.get("id"); // null => notification
        const params: std.json.ObjectMap = if (obj.get("params")) |p| p.object else .empty;

        // 2026-07-28: Mcp-Method header must match the body (HeaderMismatch -32020).
        if (mcp_method) |hm| if (!std.mem.eql(u8, hm, method))
            return .{ .status = .bad_request, .body = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32020,\"message\":\"Mcp-Method header does not match body\"}}" };
        if (id == null) return .{ .status = .accepted, .body = "" }; // notifications/initialized etc.

        var aw: Io.Writer.Allocating = .init(arena);
        var s: std.json.Stringify = .{ .writer = &aw.writer };
        try s.beginObject();
        try s.objectField("jsonrpc");
        try s.write("2.0");
        try s.objectField("id");
        try s.write(id.?);

        if (std.mem.eql(u8, method, "server/discover")) {
            try s.objectField("result");
            try s.write(.{
                .supportedVersions = protocol_versions,
                .capabilities = .{ .tools = .{ .listChanged = false }, .resources = .{ .listChanged = false } },
                .serverInfo = .{ .name = "3daw", .title = "3DAW (R8 experiment)", .version = "0.0.1-r8" },
                .instructions = instructions,
            });
        } else if (std.mem.eql(u8, method, "initialize")) {
            const asked = if (params.get("protocolVersion")) |v| v.string else protocol_versions[0];
            var chosen: []const u8 = protocol_versions[0];
            for (protocol_versions) |pv| if (std.mem.eql(u8, pv, asked)) {
                chosen = pv;
            };
            try s.objectField("result");
            try s.write(.{
                .protocolVersion = chosen,
                .capabilities = .{ .tools = .{ .listChanged = false }, .resources = .{ .subscribe = false, .listChanged = false } },
                .serverInfo = .{ .name = "3daw", .title = "3DAW (R8 experiment)", .version = "0.0.1-r8" },
                .instructions = instructions,
            });
        } else if (std.mem.eql(u8, method, "ping")) {
            try s.objectField("result");
            try s.write(.{});
        } else if (std.mem.eql(u8, method, "tools/list")) {
            try s.objectField("result");
            try s.print("{s}", .{srv.tools_json});
        } else if (std.mem.eql(u8, method, "resources/list")) {
            try s.objectField("result");
            try s.print("{s}", .{resources_list_json});
        } else if (std.mem.eql(u8, method, "resources/read")) {
            const uri = (params.get("uri") orelse return error.NoUri).string;
            if (std.mem.eql(u8, uri, "design://tokens")) {
                try s.objectField("result");
                try s.write(.{ .contents = .{.{ .uri = uri, .mimeType = "application/json", .text = srv.tokens_json }} });
            } else if (std.mem.eql(u8, uri, "ui://tree")) {
                const job = try srv.runJob(arena, .get_ui_tree, .empty);
                try s.objectField("result");
                try s.write(.{ .contents = .{.{ .uri = uri, .mimeType = "application/json", .text = job.result.json }} });
            } else {
                try writeError(&s, -32002, "resource not found");
            }
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const name = (params.get("name") orelse return error.NoName).string;
            const args: std.json.ObjectMap = if (params.get("arguments")) |a| a.object else .empty;
            const tool = std.meta.stringToEnum(Tool, name) orelse {
                try writeError(&s, -32602, "unknown tool");
                try s.endObject();
                return .{ .body = aw.written() };
            };
            const job = try srv.runJob(arena, tool, args);
            try s.objectField("result");
            try s.beginObject();
            switch (job.result) {
                .json => |j| {
                    try s.objectField("content");
                    try s.write(.{.{ .type = "text", .text = j }});
                    try s.objectField("structuredContent");
                    try s.print("{s}", .{j});
                    try s.objectField("isError");
                    try s.write(false);
                },
                .png => |p| {
                    const enc = std.base64.standard.Encoder;
                    const b64 = try arena.alloc(u8, enc.calcSize(p.len));
                    _ = enc.encode(b64, p);
                    try s.objectField("content");
                    try s.write(.{.{ .type = "image", .data = b64, .mimeType = "image/png" }});
                    try s.objectField("isError");
                    try s.write(false);
                },
                .err => |e| { // tool-level errors are results, not protocol errors (so the model sees them)
                    try s.objectField("content");
                    try s.write(.{.{ .type = "text", .text = e }});
                    try s.objectField("isError");
                    try s.write(true);
                },
                .pending => unreachable,
            }
            try s.endObject();
        } else {
            try writeError(&s, -32601, "method not found");
        }
        try s.endObject();
        return .{ .body = aw.written() };
    }

    fn runJob(srv: *Server, arena: std.mem.Allocator, tool: Tool, args: std.json.ObjectMap) !*Job {
        const job = try arena.create(Job);
        job.* = .{ .tool = tool, .args = args, .arena = arena };
        try srv.mailbox.post(srv.io, job);
        // The UI thread completes it within a frame (or after `wait_for_idle`'s timeout).
        job.done.waitUncancelable(srv.io);
        return job;
    }

    fn writeError(s: *std.json.Stringify, code: i32, message: []const u8) !void {
        try s.objectField("error");
        try s.write(.{ .code = code, .message = message });
    }
};

const instructions = "3DAW exposes its UI tree, input injection and screenshots. Read ui://tree, act with click, verify with screenshot. Ids are stable dotted paths.";

const resources_list_json =
    \\{"resources":[
    \\ {"uri":"ui://tree","name":"ui-tree","title":"Live UI tree","mimeType":"application/json","description":"Current widget tree (schema 3daw.ui-tree/0.1)."},
    \\ {"uri":"design://tokens","name":"design-tokens","title":"Design tokens","mimeType":"application/json","description":"design/tokens.json as loaded by this instance."}
    \\]}
;

const tools_list_json =
    \\{"tools":[
    \\ {"name":"get_ui_tree","title":"Get UI tree","description":"Returns the live widget tree: stable ids, roles, names, bounds in logical px, states, actions.",
    \\  "inputSchema":{"type":"object","properties":{"root":{"type":"string","description":"Node id to start from (default: app)"}}},
    \\  "annotations":{"readOnlyHint":true,"idempotentHint":true}},
    \\ {"name":"click","title":"Click","description":"Injects pointer down+up through the same input queue as OS events. Target by node id (center of its visible bounds) or by x/y. Returns the node that was hit and the frame the feedback landed in.",
    \\  "inputSchema":{"type":"object","properties":{"id":{"type":"string"},"x":{"type":"number"},"y":{"type":"number"}}},
    \\  "annotations":{"readOnlyHint":false,"destructiveHint":false,"idempotentHint":false}},
    \\ {"name":"screenshot","title":"Screenshot","description":"PNG of the window framebuffer, or of one node's visible bounds.",
    \\  "inputSchema":{"type":"object","properties":{"id":{"type":"string"}}},
    \\  "annotations":{"readOnlyHint":true,"idempotentHint":true}},
    \\ {"name":"get_motion_log","title":"Motion log","description":"Animations started since seq N, with declared token duration and measured duration.",
    \\  "inputSchema":{"type":"object","properties":{"since":{"type":"integer","minimum":0}}},
    \\  "annotations":{"readOnlyHint":true}},
    \\ {"name":"wait_for_idle","title":"Wait for idle","description":"Returns once no animation or input is pending, or after timeout_ms.",
    \\  "inputSchema":{"type":"object","properties":{"timeout_ms":{"type":"integer","minimum":0,"maximum":10000}}},
    \\  "annotations":{"readOnlyHint":true}},
    \\ {"name":"set_reduced_motion","title":"Reduced motion","description":"Turns the reduced-motion preference on/off (every non-instant duration becomes 0).",
    \\  "inputSchema":{"type":"object","properties":{"on":{"type":"boolean"}},"required":["on"]},
    \\  "annotations":{"readOnlyHint":false,"idempotentHint":true}}
    \\]}
;
