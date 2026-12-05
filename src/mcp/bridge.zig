//! `3daw mcp`: stdio <-> Streamable-HTTP bridge for MCP clients that only speak stdio.
//! Reads newline-delimited JSON-RPC from stdin, POSTs each message to the running instance
//! (found through the discovery file unless a url is given) and writes each JSON response as one
//! line to stdout. Notifications (HTTP 202, empty body) produce no output.
const std = @import("std");
const client = @import("client.zig");
const discovery = @import("discovery.zig");

const Io = std.Io;

pub const Options = struct {
    /// e.g. "http://127.0.0.1:7480/mcp"; null = discover a running instance.
    url: ?[]const u8 = null,
};

/// The app's `3daw mcp` subcommand calls this and exits when it returns (stdin closed).
pub fn runStdio(io: Io, gpa: std.mem.Allocator, opt: Options) !void {
    var in_buf: [64 * 1024]u8 = undefined;
    var out_buf: [64 * 1024]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &in_buf);
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    return bridge(io, gpa, opt, &in.interface, &out.interface);
}

pub fn bridge(io: Io, gpa: std.mem.Allocator, opt: Options, in: *Io.Reader, out: *Io.Writer) !void {
    const found: ?[]u8 = if (opt.url == null) try discovery.findInstance(io, gpa, null) else null;
    defer if (found) |f| gpa.free(f);
    const url = opt.url orelse found orelse {
        std.log.err("3daw mcp: no running 3DAW instance found (start 3DAW first)", .{});
        return error.NoInstance;
    };
    while (true) {
        const line = in.takeDelimiterInclusive('\n') catch |e| switch (e) {
            error.EndOfStream => return,
            else => return e,
        };
        const msg = std.mem.trim(u8, line, " \r\n\t");
        if (msg.len == 0) continue;
        const resp = client.post(io, gpa, url, msg, .{}) catch |e| {
            std.log.err("3daw mcp: {t}", .{e});
            try writeTransportError(out, msg, gpa);
            continue;
        };
        defer resp.deinit(gpa);
        const body = std.mem.trim(u8, resp.body, " \r\n\t");
        if (body.len == 0) continue;
        try out.writeAll(body);
        try out.writeAll("\n");
        try out.flush();
    }
}

fn writeTransportError(out: *Io.Writer, msg: []const u8, gpa: std.mem.Allocator) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, msg, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const id = parsed.value.object.get("id") orelse return; // notification: nothing to answer
    var s: std.json.Stringify = .{ .writer = out };
    try s.write(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32000, .message = "3DAW instance unreachable" } });
    try out.writeAll("\n");
    try out.flush();
}
