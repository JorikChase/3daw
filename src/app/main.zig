//! 3DAW entry point (docs/M1_PLAN.md step 3; notes in docs/m1/APP.md).
//!
//!   3daw [--project PATH.3daw] [--port N] [--no-audio]   headless app + MCP server (M1 for now)
//!   3daw mcp [--url URL]                                stdio bridge to a running instance
//!
//! Threads: this (main) thread is the UI thread. It owns the App and runs `frame` at ~120 Hz:
//! MCP jobs (`mcp.service`), recorded takes, engine publish. The MCP server has its own
//! accept/connection threads; the engine has the CoreAudio IOProc and its disk thread.
const std = @import("std");
const app_mod = @import("app");
const mcp = @import("mcp");

const Io = std.Io;
const App = app_mod.App;

const frame_ns: i96 = 8_333_333; // 120 Hz

var quit: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    quit.store(true, .release);
}

const usage =
    \\usage: 3daw [--project PATH.3daw] [--port N] [--no-audio]
    \\       3daw mcp [--url http://127.0.0.1:7480/mcp]
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len > 1 and std.mem.eql(u8, args[1], "mcp")) {
        var url: ?[]const u8 = null;
        if (args.len > 3 and std.mem.eql(u8, args[2], "--url")) url = args[3];
        return mcp.runStdioBridge(io, gpa, .{ .url = url });
    }

    var port: u16 = mcp.server.default_port;
    var project: ?[]const u8 = null;
    var audio = true;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, a, "--project") and i + 1 < args.len) {
            i += 1;
            project = args[i];
        } else if (std.mem.eql(u8, a, "--no-audio")) {
            audio = false;
        } else {
            std.debug.print(usage, .{});
            return error.BadArguments;
        }
    }
    const folder = project orelse try defaultSession(arena, init.environ_map);
    return runHeadless(io, gpa, folder, port, audio);
}

/// New, unsaved sessions live in `$TMPDIR/3daw/session-<pid>/Untitled.3daw` until saved elsewhere.
fn defaultSession(arena: std.mem.Allocator, env: *std.process.Environ.Map) ![]const u8 {
    const tmp = env.get("TMPDIR") orelse "/tmp";
    return std.fmt.allocPrint(arena, "{s}/3daw/session-{d}/Untitled.3daw", .{ std.mem.trimEnd(u8, tmp, "/"), std.c.getpid() });
}

fn runHeadless(io: Io, gpa: std.mem.Allocator, folder: []const u8, port: u16, audio: bool) !void {
    const app = try App.create(gpa, io, .{ .project_folder = folder, .device = if (audio) .coreaudio else .none });
    defer app.destroy();

    if (audio) {
        if (app.startAudio()) {
            std.debug.print("3DAW: audio device running at {d} Hz\n", .{app.engine.sample_rate});
        } else |e| {
            std.debug.print("3DAW: audio device unavailable ({t}); continuing offline-only (render_offline still works)\n", .{e});
        }
    } else std.debug.print("3DAW: --no-audio, offline-only\n", .{});

    var mailbox: mcp.Mailbox = .{};
    const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .port = port });
    var disc: ?mcp.Discovery = mcp.Discovery.create(io, null, srv.port) catch |e| blk: {
        std.debug.print("3DAW: discovery file not written ({t})\n", .{e});
        break :blk null;
    };
    var ub: [64]u8 = undefined;
    std.debug.print("3DAW: project {s}\n3DAW: MCP server at {s}  (Ctrl-C to quit)\n", .{ app.folder, srv.url(&ub) });

    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.mem.zeroes(std.posix.sigset_t), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);

    var next = Io.Timestamp.now(io, .awake).nanoseconds;
    while (!quit.load(.acquire)) {
        frame(app, &mailbox);
        next += frame_ns;
        const now = Io.Timestamp.now(io, .awake).nanoseconds;
        if (next > now) io.sleep(.fromNanoseconds(next - now), .awake) catch {} else next = now;
    }

    // Shutdown: Server.stop waits for open connections, which may wait on a job, so keep
    // servicing the mailbox until it returns.
    std.debug.print("\n3DAW: shutting down\n", .{});
    var stopped: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, stopServer, .{ srv, &stopped });
    while (!stopped.load(.acquire)) {
        frame(app, &mailbox);
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    t.join();
    if (disc) |*d| d.remove(io);
}

fn stopServer(srv: *mcp.Server, done: *std.atomic.Value(bool)) void {
    srv.stop();
    done.store(true, .release);
}

/// One UI-thread frame. The window seam: once WS-D lands, this becomes
///   OS input → `app.frame` (MCP jobs, takes, publish) → `uiFrame`
///   → apply the commands it returns with `app.applyCommand` / `applyCoalesced` → present.
fn frame(app: *App, mailbox: *mcp.Mailbox) void {
    app.frame(mailbox);
    uiFrame(app);
}

/// THE seam for `ui.Window.frame(&app.project, app.status())` (src/ui, WS-D). Headless: no-op.
fn uiFrame(app: *App) void {
    _ = app;
}
