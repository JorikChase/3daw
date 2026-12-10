//! HTTP for sound sources: one shared `std.http.Client`, a descriptive User-Agent, a total
//! per-request timeout (the request races a timer; the loser is canceled), a body size limit,
//! and query-string building. Never runs on the audio thread.
const std = @import("std");
const Io = std.Io;
const http = std.http;

pub const user_agent = "3DAW/0.2 (open-source DAW; sounds module)";

pub const Error = error{ Timeout, HttpStatus, TooLarge };

pub const Response = struct {
    status: http.Status,
    body: []u8,
    content_type: ?[]u8 = null,

    pub fn deinit(r: *Response, gpa: std.mem.Allocator) void {
        gpa.free(r.body);
        if (r.content_type) |c| gpa.free(c);
        r.* = undefined;
    }
};

pub const Request = struct {
    url: []const u8,
    method: http.Method = .GET,
    /// Form or JSON body for POST.
    payload: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    /// Sent only to the original host (stripped on cross-domain redirects): use for credentials.
    authorization: ?[]const u8 = null,
    /// More request headers (e.g. an API key header), sent to the original host only.
    extra: []const http.Header = &.{},
    max_bytes: usize = 4 << 20,
    /// Milliseconds for the whole request; 0 = use `Net.timeout_ms`.
    timeout_ms: u32 = 0,
};

pub const Net = struct {
    gpa: std.mem.Allocator,
    io: Io,
    client: http.Client,
    timeout_ms: u32 = 10_000,
    /// Requests made (for tests and rate-limit accounting).
    requests: std.atomic.Value(u32) = .init(0),

    pub fn init(gpa: std.mem.Allocator, io: Io) Net {
        return .{ .gpa = gpa, .io = io, .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(n: *Net) void {
        n.client.deinit();
    }

    /// Perform `req` with a total timeout. Body owned by `gpa`. Non-2xx statuses are returned,
    /// not errors (use `expectOk`).
    pub fn send(n: *Net, gpa: std.mem.Allocator, req: Request) !Response {
        _ = n.requests.fetchAdd(1, .monotonic);
        const ms = if (req.timeout_ms != 0) req.timeout_ms else n.timeout_ms;
        const Race = union(enum) {
            got: anyerror!Response,
            timer: Io.Cancelable!void,
        };
        var buf: [2]Race = undefined;
        var sel = Io.Select(Race).init(n.io, &buf);
        sel.concurrent(.got, doSend, .{ n, gpa, req }) catch {
            // No concurrency available: plain blocking request (connect still bounded by the OS).
            return doSend(n, gpa, req);
        };
        sel.concurrent(.timer, Io.sleep, .{ n.io, Io.Duration.fromMilliseconds(ms), .awake }) catch {
            sel.cancelDiscard();
            return doSend(n, gpa, req);
        };
        const first = try sel.await();
        var out: anyerror!Response = error.Timeout;
        switch (first) {
            .got => |r| out = r,
            .timer => {},
        }
        // Cancel the other task; free a response that completed in the meantime.
        while (sel.cancel()) |late| switch (late) {
            .got => |r| if (r) |resp| {
                var x = resp;
                x.deinit(gpa);
            } else |_| {},
            .timer => {},
        };
        return out;
    }

    /// GET and require 2xx.
    pub fn get(n: *Net, gpa: std.mem.Allocator, url: []const u8, authorization: ?[]const u8, max_bytes: usize) ![]u8 {
        var r = try n.send(gpa, .{ .url = url, .authorization = authorization, .max_bytes = max_bytes });
        if (@intFromEnum(r.status) / 100 != 2) {
            r.deinit(gpa);
            return error.HttpStatus;
        }
        if (r.content_type) |c| gpa.free(c);
        return r.body;
    }

    fn doSend(n: *Net, gpa: std.mem.Allocator, req: Request) anyerror!Response {
        const uri = try std.Uri.parse(req.url);
        var hdrs: [9]http.Header = undefined;
        var nh: usize = 0;
        if (req.authorization) |a| {
            hdrs[0] = .{ .name = "Authorization", .value = a };
            nh = 1;
        }
        for (req.extra[0..@min(req.extra.len, hdrs.len - nh)]) |h| {
            hdrs[nh] = h;
            nh += 1;
        }
        const priv: []const http.Header = hdrs[0..nh];
        // Zig 0.16's std.http.Client keeps `privileged_headers` (stripped on a cross-domain
        // redirect) but never writes them on the wire. A request with a body follows no
        // redirect (below), so its private headers are safe as ordinary headers. GETs keep the
        // privileged path (redirect-safe, but currently not sent: see docs/feedback.md).
        const with_body = req.payload != null;
        var r = try n.client.request(req.method, uri, .{
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .content_type = if (req.content_type) |c| .{ .override = c } else .default,
            },
            .extra_headers = if (with_body) priv else &.{},
            .privileged_headers = if (with_body) &.{} else priv,
            .redirect_behavior = if (req.payload == null) @enumFromInt(5) else .unhandled,
            .keep_alive = true,
        });
        defer r.deinit();

        if (req.payload) |p| {
            r.transfer_encoding = .{ .content_length = p.len };
            var body = try r.sendBodyUnflushed(&.{});
            try body.writer.writeAll(p);
            try body.end();
            try r.connection.?.flush();
        } else {
            try r.sendBodiless();
        }
        var redirect_buf: [8 * 1024]u8 = undefined;
        var resp = try r.receiveHead(&redirect_buf);
        const ct: ?[]u8 = if (resp.head.content_type) |c| try gpa.dupe(u8, c) else null;
        errdefer if (ct) |c| gpa.free(c);
        if (resp.head.content_length) |len| if (len > req.max_bytes) return error.TooLarge;

        const dbuf: []u8 = switch (resp.head.content_encoding) {
            .identity => &.{},
            .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer gpa.free(dbuf);
        var transfer: [64]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const rd = resp.readerDecompressing(&transfer, &decompress, dbuf);
        const body = rd.allocRemaining(gpa, .limited(req.max_bytes)) catch |e| switch (e) {
            error.StreamTooLong => return error.TooLarge,
            error.ReadFailed => return resp.bodyErr() orelse error.ReadFailed,
            else => |x| return x,
        };
        return .{ .status = resp.head.status, .body = body, .content_type = ct };
    }
};

// ---------------------------------------------------------------- URL building

fn unreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

/// Append `s` percent-encoded (RFC 3986 unreserved set kept as is).
pub fn appendEncoded(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        if (unreserved(c)) {
            try out.append(gpa, c);
        } else {
            var b: [3]u8 = .{ '%', 0, 0 };
            _ = std.fmt.bufPrint(b[1..], "{X:0>2}", .{c}) catch unreachable;
            try out.appendSlice(gpa, &b);
        }
    }
}

/// Builds "base?k=v&k=v".
pub const Query = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    first: bool = true,

    pub fn init(gpa: std.mem.Allocator, base: []const u8) !Query {
        var q: Query = .{ .gpa = gpa };
        try q.buf.appendSlice(gpa, base);
        q.first = std.mem.indexOfScalar(u8, base, '?') == null;
        return q;
    }

    pub fn add(q: *Query, key: []const u8, value: []const u8) !void {
        try q.buf.append(q.gpa, if (q.first) '?' else '&');
        q.first = false;
        try appendEncoded(q.gpa, &q.buf, key);
        try q.buf.append(q.gpa, '=');
        try appendEncoded(q.gpa, &q.buf, value);
    }

    pub fn addInt(q: *Query, key: []const u8, v: anytype) !void {
        var b: [24]u8 = undefined;
        try q.add(key, std.fmt.bufPrint(&b, "{d}", .{v}) catch unreachable);
    }

    pub fn finish(q: *Query) ![]u8 {
        return q.buf.toOwnedSlice(q.gpa);
    }

    pub fn deinit(q: *Query) void {
        q.buf.deinit(q.gpa);
    }
};

/// "application/x-www-form-urlencoded" body from pairs.
pub fn formBody(gpa: std.mem.Allocator, pairs: []const [2][]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (pairs, 0..) |p, i| {
        if (i != 0) try out.append(gpa, '&');
        try appendEncoded(gpa, &out, p[0]);
        try out.append(gpa, '=');
        try appendEncoded(gpa, &out, p[1]);
    }
    return out.toOwnedSlice(gpa);
}

/// Decode a percent-encoded query value ('+' = space) into `buf`.
pub fn decodeComponent(buf: []u8, s: []const u8) ![]u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (o += 1) {
        if (o >= buf.len) return error.NoSpaceLeft;
        if (s[i] == '%' and i + 2 < s.len) {
            buf[o] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return error.BadEncoding;
            i += 3;
        } else {
            buf[o] = if (s[i] == '+') ' ' else s[i];
            i += 1;
        }
    }
    return buf[0..o];
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "query encoding" {
    var q = try Query.init(testing.allocator, "https://api.openverse.org/v1/audio/");
    defer q.deinit();
    try q.add("q", "kick drum & snare/äh");
    try q.addInt("page", 2);
    const u = try q.finish();
    defer testing.allocator.free(u);
    try testing.expectEqualStrings("https://api.openverse.org/v1/audio/?q=kick%20drum%20%26%20snare%2F%C3%A4h&page=2", u);
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("kick drum & snare", try decodeComponent(&b, "kick+drum%20%26%20snare"));
}

test "timeout: server accepts but never answers" {
    const io = testing.io;
    var addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var n = Net.init(testing.allocator, io);
    defer n.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/slow", .{port});
    const t0 = Io.Clock.awake.now(io);
    const r = n.send(testing.allocator, .{ .url = url, .timeout_ms = 300 });
    try testing.expectError(error.Timeout, r);
    const ms = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expect(ms >= 250 and ms < 5000);
}
