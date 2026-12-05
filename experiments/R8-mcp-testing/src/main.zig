//! R8 experiment: stub 3DAW window + built-in MCP server.
//!
//!   main thread  = UI thread: 120 Hz frame loop, drains the MCP mailbox, owns all UI state.
//!   "mcp" thread = HTTP listener on 127.0.0.1, JSON-RPC, posts jobs, waits for results.
//!   (audio thread = not present here; the rule is that MCP never runs on or locks it.)
//!
//! Usage: r8-mcp [--port N] [--tokens path/to/tokens.json] [--discovery path/mcp.json]
const std = @import("std");
const Io = std.Io;
const ui = @import("ui.zig");
const mcp = @import("mcp.zig");

const frame_ns: i96 = 8_333_333; // 120 Hz

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = std.heap.smp_allocator;

    var port: u16 = 7480;
    var tokens_path: []const u8 = "../../design/tokens.json";
    var discovery_path: []const u8 = "mcp.json";
    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--port")) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, a, "--tokens")) {
            i += 1;
            tokens_path = args[i];
        } else if (std.mem.eql(u8, a, "--discovery")) {
            i += 1;
            discovery_path = args[i];
        }
    }

    const tokens_json = try Io.Dir.cwd().readFileAlloc(io, tokens_path, arena, .limited(1 << 20));
    const tokens = try ui.Tokens.load(arena, tokens_json);
    var app = try ui.App.init(gpa, tokens, now(io));

    // Per-launch secret, published in a 0600 discovery file next to the url.
    var raw: [16]u8 = undefined;
    io.random(&raw);
    var token: [32]u8 = undefined;
    _ = std.fmt.bufPrint(&token, "{x}", .{&raw}) catch unreachable;

    var mailbox: mcp.Mailbox = .{};
    var server: mcp.Server = .{
        .io = io,
        .gpa = gpa,
        .mailbox = &mailbox,
        .port = port,
        .token = token,
        .tokens_json = tokens_json,
    };
    const disc = try std.fmt.allocPrint(arena,
        \\{{"url":"http://127.0.0.1:{d}/mcp","token":"{s}","transport":"streamable-http","protocolVersions":["2026-07-28","2025-11-25"]}}
        \\
    , .{ port, &token });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = discovery_path, .data = disc, .flags = .{ .permissions = @enumFromInt(0o600) } });

    const t = try std.Thread.spawn(.{}, mcp.Server.run, .{&server});
    t.detach();

    // ---------------- UI thread frame loop ----------------
    var jobs: [64]*mcp.Job = undefined;
    var waiting: std.ArrayList(*mcp.Job) = .empty;
    var next = now(io);
    while (true) {
        const t_now = now(io);
        app.now_ns = t_now;
        app.frame += 1;

        const n = mailbox.drain(io, &jobs);
        for (jobs[0..n]) |job| {
            if (job.tool == .wait_for_idle) {
                const ms: u64 = if (job.args.get("timeout_ms")) |v| @intCast(v.integer) else 2000;
                job.deadline_frame = app.frame + ms * 120 / 1000 + 1;
                try waiting.append(gpa, job);
                continue;
            }
            execute(&app, job, io);
        }

        // rest of the frame: input -> animation -> layout -> render
        try app.processInput();
        stepFrame(&app);

        var k: usize = 0;
        while (k < waiting.items.len) {
            const job = waiting.items[k];
            if (app.idle() or app.frame >= job.deadline_frame) {
                finishJson(job, io, &app, writeIdle);
                _ = waiting.swapRemove(k);
            } else k += 1;
        }

        next += frame_ns;
        const sleep_ns = next - now(io);
        if (sleep_ns > 0) {
            io.sleep(.fromNanoseconds(sleep_ns), .awake) catch {};
        } else next = now(io); // missed a frame; don't try to catch up
    }
}

fn stepFrame(app: *ui.App) void {
    // tick() without re-incrementing the frame (already done at frame start)
    app.frame -= 1;
    app.tick(app.now_ns) catch {};
}

fn now(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).toNanoseconds();
}

fn writeIdle(app: *ui.App, s: *std.json.Stringify, _: *mcp.Job) anyerror!void {
    try s.write(.{ .idle = app.idle(), .frame = app.frame, .time_ms = app.ms(app.now_ns) });
}

fn finishJson(job: *mcp.Job, io: Io, app: *ui.App, comptime f: fn (*ui.App, *std.json.Stringify, *mcp.Job) anyerror!void) void {
    var aw: Io.Writer.Allocating = .init(job.arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    if (f(app, &s, job)) |_| {
        job.result = .{ .json = aw.written() };
    } else |e| {
        job.result = .{ .err = @errorName(e) };
    }
    job.done.set(io);
}

/// Runs on the UI thread, between frames.
fn execute(app: *ui.App, job: *mcp.Job, io: Io) void {
    switch (job.tool) {
        .get_ui_tree => finishJson(job, io, app, struct {
            fn f(a: *ui.App, s: *std.json.Stringify, _: *mcp.Job) anyerror!void {
                try a.writeTree(s);
            }
        }.f),
        .get_motion_log => finishJson(job, io, app, struct {
            fn f(a: *ui.App, s: *std.json.Stringify, j: *mcp.Job) anyerror!void {
                const since: u32 = if (j.args.get("since")) |v| @intCast(v.integer) else 0;
                try a.writeMotionLog(s, since);
            }
        }.f),
        .set_reduced_motion => finishJson(job, io, app, struct {
            fn f(a: *ui.App, s: *std.json.Stringify, j: *mcp.Job) anyerror!void {
                a.reduced_motion = (j.args.get("on") orelse return error.MissingOn).bool;
                try s.write(.{ .reduced_motion = a.reduced_motion });
            }
        }.f),
        .click => finishJson(job, io, app, struct {
            fn f(a: *ui.App, s: *std.json.Stringify, j: *mcp.Job) anyerror!void {
                var x: f32 = 0;
                var y: f32 = 0;
                if (j.args.get("id")) |idv| {
                    const idx = a.find(idv.string) orelse return error.UnknownNodeId;
                    const n = a.nodes.items[idx];
                    if (!n.visible) return error.NodeNotVisible;
                    x = n.clip.x + n.clip.w / 2;
                    y = n.clip.y + n.clip.h / 2;
                } else {
                    x = num(j.args.get("x") orelse return error.NeedIdOrXY);
                    y = num(j.args.get("y") orelse return error.NeedIdOrXY);
                }
                // Same queue as OS input; processed immediately so feedback lands this frame.
                try a.input.append(a.gpa, .{ .kind = .pointer_down, .x = x, .y = y, .source = .mcp });
                try a.input.append(a.gpa, .{ .kind = .pointer_up, .x = x, .y = y, .source = .mcp });
                try a.processInput();
                const hit: ?[]const u8 = if (a.last_hit) |h| a.nodes.items[h].id else null;
                try s.write(.{ .hit = hit, .x = x, .y = y, .frame = a.frame, .feedback_frame = a.last_feedback_frame, .time_ms = a.ms(a.now_ns) });
            }
        }.f),
        .screenshot => {
            const node: ?u16 = if (job.args.get("id")) |v| app.find(v.string) else null;
            if (job.args.get("id") != null and node == null) {
                job.result = .{ .err = "UnknownNodeId" };
            } else if (app.screenshotPng(job.arena, node)) |p| {
                job.result = .{ .png = p };
            } else |e| job.result = .{ .err = @errorName(e) };
            job.done.set(io);
        },
        .wait_for_idle => unreachable,
    }
}

fn num(v: std.json.Value) f32 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        else => 0,
    };
}

test {
    _ = ui;
    _ = @import("png.zig");
}
