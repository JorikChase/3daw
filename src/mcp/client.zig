//! Minimal HTTP/1.1 POST client for loopback MCP (one request per connection). Used by the
//! `3daw mcp` stdio bridge and the end-to-end tests.
const std = @import("std");
const Io = std.Io;

pub const Response = struct {
    status: u16,
    body: []u8,

    pub fn deinit(r: Response, gpa: std.mem.Allocator) void {
        gpa.free(r.body);
    }
};

pub const Options = struct {
    /// Overrides the Host header (tests use this to check the DNS-rebinding defence).
    host_header: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    method: []const u8 = "POST",
};

pub const Url = struct { port: u16, path: []const u8 };

/// Accepts only `http://127.0.0.1:<port><path>` or `http://localhost:<port><path>`.
pub fn parseUrl(url: []const u8) !Url {
    const rest = if (std.mem.startsWith(u8, url, "http://127.0.0.1:"))
        url["http://127.0.0.1:".len..]
    else if (std.mem.startsWith(u8, url, "http://localhost:"))
        url["http://localhost:".len..]
    else
        return error.NotLoopbackUrl;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return .{ .port = try std.fmt.parseInt(u16, rest[0..slash], 10), .path = if (slash == rest.len) "/" else rest[slash..] };
}

pub fn post(io: Io, gpa: std.mem.Allocator, url: []const u8, body: []const u8, opt: Options) !Response {
    const u = try parseUrl(url);
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", u.port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    const w = &sw.interface;
    var hb: [64]u8 = undefined;
    const host = opt.host_header orelse try std.fmt.bufPrint(&hb, "127.0.0.1:{d}", .{u.port});
    try w.print("{s} {s} HTTP/1.1\r\nHost: {s}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ opt.method, u.path, host, body.len });
    if (opt.origin) |o| try w.print("Origin: {s}\r\n", .{o});
    try w.writeAll("\r\n");
    try w.writeAll(body);
    try w.flush();

    var rbuf: [16 * 1024]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const r = &sr.interface;
    // "HTTP/1.1 200 OK\r\n" headers "\r\n" body (Content-Length, else read to EOF)
    const status_line = try r.takeDelimiterInclusive('\n');
    if (status_line.len < 12 or !std.mem.startsWith(u8, status_line, "HTTP/1.")) return error.BadResponse;
    const status = try std.fmt.parseInt(u16, status_line[9..12], 10);
    var content_length: ?usize = null;
    while (true) {
        const l = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
        if (l.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, l[0..colon], " "), "content-length"))
            content_length = try std.fmt.parseInt(usize, std.mem.trim(u8, l[colon + 1 ..], " "), 10);
    }
    const resp_body = if (content_length) |n| try r.readAlloc(gpa, n) else try r.allocRemaining(gpa, .limited(64 << 20));
    return .{ .status = status, .body = resp_body };
}

test "parseUrl accepts loopback only" {
    const u = try parseUrl("http://127.0.0.1:7480/mcp");
    try std.testing.expectEqual(@as(u16, 7480), u.port);
    try std.testing.expectEqualStrings("/mcp", u.path);
    try std.testing.expectError(error.NotLoopbackUrl, parseUrl("http://10.0.0.2:7480/mcp"));
}
