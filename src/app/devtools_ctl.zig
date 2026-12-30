//! App side of the developer panels (src/ui/devtools): runs Command-line MCP calls in-process,
//! applies / saves live theme patches, tails the app log into the System log panel (and logs
//! audio dropouts), and files Share tickets at the 3die API (scrubbed; queued offline).
//!
//! Tickets: POST <url>/3daw/tickets with an `X-3DAW-Key: <key>` header (iori api/daw.py).
//! The per-install key + URL live in <prefs>/tickets.zon (0600), set from the Command line with
//! `tickets_config url=https://api.3die.fr key=3daw_…` (never a password); 3DAW_TICKETS_URL /
//! 3DAW_TICKETS_KEY override them (local dev, tests). Unsent tickets wait in
//! <prefs>/tickets-queue/ and are retried every minute.
const std = @import("std");
const builtin = @import("builtin");
const app_build = @import("app_build");
const mcp = @import("mcp");
const ui = @import("ui");
const sounds = @import("sounds");
const log = @import("log.zig");
const ticket_png = @import("ticket_png.zig");
const app_mod = @import("app.zig");
const dropouts = @import("dropouts.zig");
const App = app_mod.App;
const Io = std.Io;
const dt = ui.view.devtools;
const scrub = dt.scrub;
const cmdline = dt.cmdline;
const T = ui.types;

pub const default_url = "https://api.3die.fr";

const Call = struct {
    arena: std.heap.ArenaAllocator,
    job: mcp.host.Job,
    tool: []const u8,
};

const Send = struct {
    arena: std.heap.ArenaAllocator,
    panel: T.DtPanel,
    /// D157: a "Report an issue…" ticket (results go to the report strip).
    report: bool = false,
    url: []const u8,
    key: []const u8,
    body: []const u8,
    /// queue file this came from (retry) or null (fresh)
    queued: ?[]const u8,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    status: u16 = 0,
    resp: []const u8 = "",
    err: ?anyerror = null,
};

pub const State = struct {
    tools_arena: ?std.heap.ArenaAllocator = null,
    tools: []cmdline.Tool = &.{},
    calls: std.ArrayList(*Call) = .empty,
    log_off: u64 = 0,
    log_started: bool = false,
    next_log_ns: i96 = 0,
    drops: dropouts.Watch = .{},
    send: ?*Send = null,
    next_retry_ns: i96 = 0,
    // config
    url: [256]u8 = undefined,
    url_len: usize = 0,
    key: [128]u8 = undefined,
    key_len: usize = 0,
    loaded: bool = false,
};

fn viewOf(app: *App) ?*ui.view.View {
    const w = app.win orelse return null;
    if (!@hasField(@TypeOf(w.*), "view")) return null;
    return &w.view;
}

fn nowNs(app: *App) i96 {
    return Io.Timestamp.now(app.io, .awake).toNanoseconds();
}

// ------------------------------------------------------------------ config

fn prefsPath(app: *App, buf: []u8, name: []const u8) ?[]const u8 {
    // the prefs folder: where settings.zon lives (--prefs, else ~/Library/Application Support/3DAW)
    const sp = app.settings.path orelse return null;
    const dir = std.fs.path.dirname(sp) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch null;
}

const Cfg = struct { url: []const u8 = default_url, key: []const u8 = "" };

fn loadCfg(app: *App) void {
    const s = &app.dt;
    if (s.loaded) return;
    s.loaded = true;
    setCfg(s, default_url, app_build.ticket_key);
    var pb: [600]u8 = undefined;
    if (prefsPath(app, &pb, "tickets.zon")) |p| {
        if (Io.Dir.cwd().readFileAlloc(app.io, p, app.gpa, .limited(4096))) |text| {
            defer app.gpa.free(text);
            const z = app.gpa.dupeZ(u8, text) catch return;
            defer app.gpa.free(z);
            if (std.zon.parse.fromSliceAlloc(Cfg, app.gpa, z, null, .{ .ignore_unknown_fields = true })) |c| {
                defer std.zon.parse.free(app.gpa, c);
                const next_url = if (c.url.len > 0) c.url else s.url[0..s.url_len];
                const next_key = if (c.key.len > 0) c.key else s.key[0..s.key_len];
                setCfg(s, next_url, next_key);
            } else |_| {}
        } else |_| {}
    }
    if (std.c.getenv("3DAW_TICKETS_URL")) |u| {
        const uv = std.mem.span(u);
        if (uv.len > 0) setCfg(s, uv, s.key[0..s.key_len]);
    }
    if (std.c.getenv("3DAW_TICKETS_KEY")) |k| {
        const kv = std.mem.span(k);
        if (kv.len > 0) setCfg(s, s.url[0..s.url_len], kv);
    }
}

fn setCfg(s: *State, url: []const u8, key: []const u8) void {
    var ub: [256]u8 = undefined;
    var kb: [128]u8 = undefined;
    const u = ub[0..@min(ub.len, url.len)];
    @memcpy(u, url[0..u.len]);
    const k = kb[0..@min(kb.len, key.len)];
    @memcpy(k, key[0..k.len]);
    @memcpy(s.url[0..u.len], u);
    s.url_len = u.len;
    @memcpy(s.key[0..k.len], k);
    s.key_len = k.len;
}

fn saveCfg(app: *App) !void {
    const s = &app.dt;
    var pb: [600]u8 = undefined;
    const p = prefsPath(app, &pb, "tickets.zon") orelse return error.NoPrefsFolder;
    var aw: Io.Writer.Allocating = .init(app.gpa);
    defer aw.deinit();
    try std.zon.stringify.serialize(Cfg{ .url = s.url[0..s.url_len], .key = s.key[0..s.key_len] }, .{}, &aw.writer);
    try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = p, .data = aw.written(), .flags = .{ .permissions = @enumFromInt(0o600) } });
}

// ------------------------------------------------------------------ setup

/// The tool list for autocomplete (names + argument names from the MCP schema).
pub fn init(app: *App) void {
    const s = &app.dt;
    loadCfg(app);
    if (s.tools_arena != null) return;
    s.tools_arena = std.heap.ArenaAllocator.init(app.gpa);
    const a = s.tools_arena.?.allocator();
    var aw: Io.Writer.Allocating = .init(a);
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    mcp.server.writeToolsList(&js) catch return;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, aw.written(), .{}) catch return;
    const list = (v.object.get("tools") orelse return).array.items;
    var out = a.alloc(cmdline.Tool, list.len + 1) catch return;
    var n: usize = 0;
    for (list) |t| {
        const name = (t.object.get("name") orelse continue).string;
        var args: std.ArrayList([]const u8) = .empty;
        if (t.object.get("inputSchema")) |sch| if (sch.object.get("properties")) |props| if (props == .object) {
            var it = props.object.iterator();
            while (it.next()) |e| args.append(a, e.key_ptr.*) catch {};
        };
        out[n] = .{ .name = name, .args = args.items };
        n += 1;
    }
    out[n] = .{ .name = "tickets_config", .args = &.{ "url", "key" } };
    n += 1;
    s.tools = out[0..n];
    if (viewOf(app)) |vw| dt.setTools(vw, s.tools);
}

// ------------------------------------------------------------------ requests (UI thread)

pub fn request(app: *App, r: T.Request) !void {
    loadCfg(app);
    switch (r) {
        .dt_call => |c| try queueCall(app, c.tool, c.args_json),
        .dt_theme => |t| try theme(app, t.json, t.save),
        .dt_share => |x| try share(app, .{ .panel = x.panel }, x.note, x.content, if (x.screenshot) .window else .none),
        .dt_report => |x| try share(app, .{ .report = .{ .id = x.panel, .crop = .{ .x = x.crop[0], .y = x.crop[1], .w = x.crop[2], .h = x.crop[3] } } }, x.note, x.content, x.shot),
        .dt_open_source => |o| openSource(app, o.file, o.line),
        else => {},
    }
}

fn say(app: *App, text: []const u8) void {
    if (viewOf(app)) |vw| dt.cmdOutput(vw, text);
}

fn queueCall(app: *App, tool: []const u8, args_json: []const u8) !void {
    if (std.mem.eql(u8, tool, "tickets_config")) return ticketsConfig(app, args_json);
    const c = try app.gpa.create(Call);
    c.* = .{ .arena = std.heap.ArenaAllocator.init(app.gpa), .job = undefined, .tool = "" };
    const a = c.arena.allocator();
    c.tool = try a.dupe(u8, tool);
    const args = std.json.parseFromSliceLeaky(std.json.Value, a, try a.dupe(u8, args_json), .{}) catch {
        say(app, "  error: the arguments are not JSON");
        c.arena.deinit();
        app.gpa.destroy(c);
        return;
    };
    var diag: mcp.codec.Diag = .{ .arena = a };
    const req = mcp.server.parseToolCall(c.tool, args, &diag) catch |e| {
        var b: [200]u8 = undefined;
        say(app, std.fmt.bufPrint(&b, "  error: {s}{s}{s}", .{ @errorName(e), if (diag.field.len > 0) " at " else "", diag.field }) catch "  error");
        c.arena.deinit();
        app.gpa.destroy(c);
        return;
    };
    c.job = .{ .req = req, .arena = a };
    try app.dt.calls.append(app.gpa, c); // runs in `poll`, outside the request loop
}

fn ticketsConfig(app: *App, args_json: []const u8) !void {
    const s = &app.dt;
    var ar = std.heap.ArenaAllocator.init(app.gpa);
    defer ar.deinit();
    const v = std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), args_json, .{}) catch return say(app, "  error: arguments");
    const url = if (v.object.get("url")) |u| (if (u == .string) u.string else null) else null;
    const key = if (v.object.get("key")) |k| (if (k == .string) k.string else null) else null;
    setCfg(s, url orelse s.url[0..s.url_len], key orelse s.key[0..s.key_len]);
    saveCfg(app) catch |e| {
        var b: [120]u8 = undefined;
        if (viewOf(app)) |vw| if (vw.dt.report.open) {
            vw.dt.report.sending = false;
            vw.dt.report.ok = false;
            vw.dt.report.status.set("Could not save tickets.zon.");
        };
        return say(app, std.fmt.bufPrint(&b, "  could not save tickets.zon: {s}", .{@errorName(e)}) catch "  save failed");
    };
    var b: [200]u8 = undefined;
    say(app, std.fmt.bufPrint(&b, "  tickets go to {s} with key {s}… (saved in the prefs folder, readable only by you)", .{ s.url[0..s.url_len], s.key[0..@min(8, s.key_len)] }) catch "  saved");
    if (s.key_len > 0) {
        s.next_retry_ns = 0;
        retryQueue(app);
        if (viewOf(app)) |vw| if (vw.dt.report.open and vw.dt.report.sending and s.send == null) {
            vw.dt.report.sending = false;
            vw.dt.report.ok = true;
            vw.dt.report.status.set("Key saved \u{2014} click Send to file your report.");
        };
    }
}

fn finishCall(app: *App, c: *Call) void {
    var b: [160]u8 = undefined;
    switch (c.job.result) {
        .json => |j| {
            const max = 4000;
            say(app, if (j.len > max) j[0..max] else j);
            if (j.len > max) say(app, std.fmt.bufPrint(&b, "  … {d} bytes in all", .{j.len}) catch "");
        },
        .png => |p| say(app, std.fmt.bufPrint(&b, "  PNG, {d} bytes (use Share to attach the screen)", .{p.len}) catch ""),
        .err => |e| say(app, std.fmt.bufPrint(&b, "  error: {s}", .{e}) catch "  error"),
        .pending => {},
    }
    c.arena.deinit();
    app.gpa.destroy(c);
}

fn theme(app: *App, json: []const u8, save: bool) !void {
    const w = app.win orelse return error.Unsupported;
    const vw = viewOf(app);
    if (!save) {
        w.patchTheme(json) catch |e| {
            var b: [120]u8 = undefined;
            if (vw) |v| dt.tokenMessage(v, std.fmt.bufPrint(&b, "Theme patch refused: {s}", .{@errorName(e)}) catch "refused");
            return;
        };
        return;
    }
    // Save: <prefs>/themes/<look>-edited.json, a theme file that extends the current look.
    const v = vw orelse return;
    const look = v.tok.look.id.slice();
    var pb: [600]u8 = undefined;
    const dir = prefsPath(app, &pb, "themes") orelse return dt.tokenMessage(v, "No prefs folder: not saved.");
    Io.Dir.cwd().createDirPath(app.io, dir) catch {};
    var fb: [700]u8 = undefined;
    const path = std.fmt.bufPrint(&fb, "{s}/{s}-edited.json", .{ dir, look }) catch return;
    var aw: Io.Writer.Allocating = .init(app.gpa);
    defer aw.deinit();
    // {"$theme":{...}, <patch keys>}
    const body = std.mem.trim(u8, json, " ");
    try aw.writer.print("{{\"$theme\":{{\"id\":\"{s}-edited\",\"name\":\"{s} (edited)\",\"extends\":\"{s}\"}}", .{ look, look, look });
    if (body.len > 2) try aw.writer.print(",{s}", .{body[1 .. body.len - 1]});
    try aw.writer.writeAll("}\n");
    Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = aw.written() }) catch |e| {
        var b: [120]u8 = undefined;
        return dt.tokenMessage(v, std.fmt.bufPrint(&b, "Not saved: {s}", .{@errorName(e)}) catch "Not saved");
    };
    var b: [400]u8 = undefined;
    var sb: [400]u8 = undefined;
    const shown = scrubbed(app, path, &sb);
    dt.tokenMessage(v, std.fmt.bufPrint(&b, "Saved {s} (to use it, copy it into design/themes).", .{shown}) catch "Saved.");
    log.line("info", "devtools: theme patch saved to {s}", .{shown});
}

fn who() scrub.Who {
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "";
    const user = if (std.c.getenv("USER")) |u| std.mem.span(u) else if (std.c.getenv("LOGNAME")) |u| std.mem.span(u) else "";
    return .{ .home = std.mem.trimEnd(u8, home, "/"), .user = user };
}

fn scrubbed(app: *App, s: []const u8, buf: []u8) []const u8 {
    const out = scrub.scrub(app.gpa, s, who()) catch return "";
    defer app.gpa.free(out);
    const n = @min(buf.len, out.len);
    @memcpy(buf[0..n], out[0..n]);
    return buf[0..n];
}

fn openSource(app: *App, file: []const u8, line_no: u32) void {
    var b: [700]u8 = undefined;
    const cwd = std.process.currentPathAlloc(app.io, app.gpa) catch return;
    defer app.gpa.free(cwd);
    const abs = std.fmt.bufPrint(&b, "{s}/{s}", .{ cwd, file }) catch return;
    // TDAW_NO_OPEN=1 (tests, unattended runs): never open an editor window
    if (std.c.getenv("TDAW_NO_OPEN") != null or app.in_mcp) {
        log.line("info", "devtools: open {s}:{d} (not opened: TDAW_NO_OPEN)", .{ file, line_no });
        return;
    }
    var lb: [720]u8 = undefined;
    const target = std.fmt.bufPrint(&lb, "{s}:{d}", .{ abs, line_no }) catch return;
    // VS Code / Cursor understand file:line (-g); otherwise the default text editor (-t, no line)
    const argv: []const []const u8 = if (which(app, "code")) &.{ "code", "-g", target } else &.{ "/usr/bin/open", "-t", abs };
    var child = std.process.spawn(app.io, .{ .argv = argv }) catch |e| {
        log.line("warning", "devtools: could not open the editor: {t}", .{e});
        return;
    };
    _ = &child;
}

fn which(app: *App, name: []const u8) bool {
    const path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else return false;
    var it = std.mem.splitScalar(u8, path, ':');
    var b: [600]u8 = undefined;
    while (it.next()) |d| {
        const p = std.fmt.bufPrint(&b, "{s}/{s}", .{ d, name }) catch continue;
        Io.Dir.cwd().access(app.io, p, .{}) catch continue;
        return true;
    }
    return false;
}

// ------------------------------------------------------------------ tickets

/// Where a ticket comes from: a devtools panel's Share strip, or (D157) a report on any panel
/// (its id, and its bounds for a "Just this panel" screenshot).
const Origin = union(enum) {
    panel: T.DtPanel,
    report: struct { id: []const u8, crop: ui.draw.Rect = .{} },

    fn result(o: Origin, v: *ui.view.View, ok: bool, msg: []const u8) void {
        switch (o) {
            .panel => |p| dt.shareResult(v, p, ok, msg),
            .report => dt.report.result(v, ok, msg),
        }
    }
};

/// The screenshot for a ticket: the window as it is now, or (D157) cropped to the reported
/// panel; the report strip is hidden while it is taken (it is not what went wrong).
fn screenshotFor(app: *App, a: std.mem.Allocator, origin: Origin, shot: T.ReportShot) ![]u8 {
    const w = app.win orelse return error.Unsupported;
    const vw = viewOf(app);
    if (vw) |v| v.dt.report.hide = true;
    defer if (vw) |v| {
        v.dt.report.hide = false;
    };
    app.uiStep();
    const crop: ?ui.draw.Rect = switch (origin) {
        .report => |r| if (shot == .panel and r.crop.w >= 1 and r.crop.h >= 1) r.crop else null,
        .panel => null,
    };
    return w.screenshot(a, crop);
}

fn share(app: *App, origin_in: Origin, note_in: []const u8, content_in: []const u8, shot: T.ReportShot) !void {
    // the request's strings live in the view's frame arena, which the screenshot's UI step
    // recycles: copy them first
    var ar = std.heap.ArenaAllocator.init(app.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const note = try a.dupe(u8, note_in);
    const content = try a.dupe(u8, content_in);
    const origin: Origin = switch (origin_in) {
        .panel => origin_in,
        .report => |r| .{ .report = .{ .id = try a.dupe(u8, r.id), .crop = r.crop } },
    };
    const panel: T.DtPanel = switch (origin) {
        .panel => |p| p,
        .report => .inspector, // unused for reports (results go to the strip)
    };
    const s = &app.dt;
    const vw = viewOf(app);
    const w_ = who();
    const note_s = try scrub.scrub(a, note, w_);
    const content_s = try scrub.scrub(a, content, w_);
    // screenshot of the frame as it is now (the panel included), 1x, deflated
    var shot_b64: ?[]const u8 = null;
    if (shot == .none) {} else if (screenshotFor(app, a, origin, shot)) |png| {
        if (ticket_png.forTicket(a, png, 1600)) |small| {
            const enc = std.base64.standard.Encoder;
            const out = try a.alloc(u8, enc.calcSize(small.len));
            shot_b64 = enc.encode(out, small);
        } else |e| log.line("warning", "devtools: screenshot not attached: {t}", .{e});
    } else |e| log.line("warning", "devtools: screenshot failed: {t}", .{e});
    var osb: [64]u8 = undefined;
    const os = try std.fmt.allocPrint(a, "macOS {s} {s}", .{ log.macosVersion(&osb), @tagName(builtin.cpu.arch) });
    const bid = app_mod.build_id;
    const git = if (std.mem.indexOfScalar(u8, bid, '-')) |i| bid[0..i] else bid;
    var body: Io.Writer.Allocating = .init(a);
    var js: std.json.Stringify = .{ .writer = &body.writer };
    const panel_name = switch (origin) {
        .panel => @tagName(panel),
        .report => |r| r.id,
    };
    try js.write(.{
        .panel = panel_name,
        .source = if (origin == .report) "report" else "share",
        .screenshot_kind = @tagName(shot),
        .note = note_s,
        .content = content_s,
        .app_version = bid,
        .git_hash = git,
        .os = os,
        .install = "",
        .screenshot_png = shot_b64,
    });
    // queue first: nothing is lost if the app quits or the network is down
    const qname = try std.fmt.allocPrint(a, "{d}-{s}.json", .{ @as(u64, @intCast(@max(0, @divTrunc(Io.Timestamp.now(app.io, .real).toNanoseconds(), 1000)))), if (origin == .report) "report" else @tagName(panel) });
    const qpath = queueWrite(app, qname, body.written());
    if (s.key_len == 0) {
        if (vw) |v| origin.result(v, false, "Saved locally \u{2014} click Set key to add your tester key and send.");
        if (qpath) |q| app.gpa.free(q);
        return;
    }
    if (s.send != null) {
        if (vw) |v| origin.result(v, true, "Queued: another ticket is still sending; this one follows.");
        if (qpath) |q| app.gpa.free(q);
        return;
    }
    try startSend(app, panel, origin == .report, body.written(), qpath);
}

fn queueDir(app: *App, buf: []u8) ?[]const u8 {
    return prefsPath(app, buf, "tickets-queue");
}

fn queueWrite(app: *App, name: []const u8, data: []const u8) ?[]const u8 {
    var db: [600]u8 = undefined;
    const dir = queueDir(app, &db) orelse return null;
    Io.Dir.cwd().createDirPath(app.io, dir) catch return null;
    var pb: [700]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }) catch return null;
    Io.Dir.cwd().writeFile(app.io, .{ .sub_path = p, .data = data, .flags = .{ .permissions = @enumFromInt(0o600) } }) catch return null;
    return app.gpa.dupe(u8, p) catch null;
}

fn startSend(app: *App, panel: T.DtPanel, report: bool, body: []const u8, queued: ?[]const u8) !void {
    const s = &app.dt;
    const t = try app.gpa.create(Send);
    t.* = .{ .arena = std.heap.ArenaAllocator.init(app.gpa), .panel = panel, .report = report, .url = "", .key = "", .body = "", .queued = null };
    const a = t.arena.allocator();
    t.url = try std.fmt.allocPrint(a, "{s}/3daw/tickets", .{std.mem.trimEnd(u8, s.url[0..s.url_len], "/")});
    t.key = try a.dupe(u8, s.key[0..s.key_len]);
    t.body = try a.dupe(u8, body);
    if (queued) |q| {
        t.queued = try a.dupe(u8, q);
        app.gpa.free(q);
    }
    t.thread = try std.Thread.spawn(.{}, runSend, .{ t, app.io, app.gpa });
    s.send = t;
}

fn runSend(t: *Send, io: Io, gpa: std.mem.Allocator) void {
    defer t.done.store(true, .release);
    var net = sounds.net.Net.init(gpa, io);
    defer net.deinit();
    const hdr = [_]std.http.Header{.{ .name = "X-3DAW-Key", .value = t.key }};
    const r = net.send(gpa, .{ .url = t.url, .method = .POST, .payload = t.body, .content_type = "application/json", .extra = &hdr, .max_bytes = 64 * 1024, .timeout_ms = 20_000 }) catch |e| {
        t.err = e;
        return;
    };
    t.status = @intCast(@intFromEnum(r.status));
    t.resp = t.arena.allocator().dupe(u8, r.body) catch "";
    var rr = r;
    rr.deinit(gpa);
}

fn pollSend(app: *App) void {
    const s = &app.dt;
    const t = s.send orelse return;
    if (!t.done.load(.acquire)) return;
    if (t.thread) |th| th.join();
    s.send = null;
    defer {
        t.arena.deinit();
        app.gpa.destroy(t);
    }
    var b: [200]u8 = undefined;
    const vw = viewOf(app);
    const ok = t.err == null and t.status >= 200 and t.status < 300;
    if (ok) {
        if (t.queued) |q| Io.Dir.cwd().deleteFile(app.io, q) catch {};
        var id: i64 = 0;
        if (std.json.parseFromSlice(std.json.Value, app.gpa, t.resp, .{})) |p| {
            defer p.deinit();
            if (p.value == .object) if (p.value.object.get("id")) |x| if (x == .integer) {
                id = x.integer;
            };
        } else |_| {}
        log.line("info", "devtools: ticket #{d} filed ({s})", .{ id, if (t.report) "report" else @tagName(t.panel) });
        if (vw) |v| result(v, t, true, std.fmt.bufPrint(&b, "Ticket #{d} filed: dash.3die.fr/3daw/#ticket-{d}", .{ id, id }) catch "Ticket filed");
        return;
    }
    // 4xx (except 429): the ticket itself is wrong; drop it so it does not retry forever
    const permanent = t.err == null and t.status >= 400 and t.status < 500 and t.status != 429;
    if (permanent) {
        if (t.queued) |q| Io.Dir.cwd().deleteFile(app.io, q) catch {};
    }
    const why = if (t.err) |e| @errorName(e) else std.fmt.bufPrint(b[100..], "HTTP {d} {s}", .{ t.status, t.resp[0..@min(t.resp.len, 60)] }) catch "HTTP error";
    log.line("warning", "devtools: ticket not sent: {s}", .{why});
    if (vw) |v| result(v, t, false, std.fmt.bufPrint(b[0..100], "{s}: {s}", .{ if (permanent) "Refused" else "Saved, will retry", why }) catch "Not sent");
    s.next_retry_ns = nowNs(app) + 60 * std.time.ns_per_s;
}

fn result(v: *ui.view.View, t: *const Send, ok: bool, msg: []const u8) void {
    if (t.report) dt.report.result(v, ok, msg) else dt.shareResult(v, t.panel, ok, msg);
}

/// Oldest queued ticket, sent when nothing else is sending (once a minute).
fn retryQueue(app: *App) void {
    const s = &app.dt;
    if (s.send != null or s.key_len == 0) return;
    const now = nowNs(app);
    if (now < s.next_retry_ns) return;
    s.next_retry_ns = now + 60 * std.time.ns_per_s;
    var db: [600]u8 = undefined;
    const dir_path = queueDir(app, &db) orelse return;
    var dir = Io.Dir.cwd().openDir(app.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(app.io);
    var it = dir.iterate();
    var oldest: ?[96]u8 = null;
    var oldest_len: usize = 0;
    while (it.next(app.io) catch null) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json") or e.name.len > 96) continue;
        if (oldest == null or std.mem.lessThan(u8, e.name, oldest.?[0..oldest_len])) {
            oldest = undefined;
            @memcpy(oldest.?[0..e.name.len], e.name);
            oldest_len = e.name.len;
        }
    }
    const name = (oldest orelse return)[0..oldest_len];
    var pb: [700]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir_path, name }) catch return;
    const body = Io.Dir.cwd().readFileAlloc(app.io, p, app.gpa, .limited(16 << 20)) catch return;
    defer app.gpa.free(body);
    const panel: T.DtPanel = if (std.mem.indexOf(u8, name, "cmdline") != null) .cmdline else if (std.mem.indexOf(u8, name, "syslog") != null) .syslog else .inspector;
    startSend(app, panel, std.mem.indexOf(u8, name, "report") != null, body, app.gpa.dupe(u8, p) catch null) catch {};
}

// ------------------------------------------------------------------ per frame

pub fn poll(app: *App) void {
    const s = &app.dt;
    if (s.tools_arena == null) init(app);
    // in-process MCP calls (outside the UI request loop, like mcp.service)
    var i: usize = 0;
    while (i < s.calls.items.len) {
        const c = s.calls.items[i];
        if (c.job.result == .pending and !c.job.deferred) {
            app.in_mcp = true;
            mcp.host.execute(mcp.Host.of(App, app), &c.job);
            app.in_mcp = false;
        }
        if (c.job.result != .pending) {
            _ = s.calls.orderedRemove(i);
            finishCall(app, c);
        } else i += 1; // a long job: completes later
    }
    pollSend(app);
    retryQueue(app);
    const now = nowNs(app);
    if (now >= s.next_log_ns) {
        s.next_log_ns = now + 150 * std.time.ns_per_ms;
        tailLog(app);
        // audio dropouts into the log (the engine only counts them)
        const x = app.engine.snapshot().xruns;
        const blocks = app.engine.takeBlocks();
        const new = s.drops.update(x, now, app.engine.deviceBuffer() orelse 0);
        var wb: [160]u8 = undefined;
        // the device may report a late block after the next poll: look at the last two spans
        if (new > 0) log.line("warning", "audio: {d} dropout(s) (xruns), {d} since start{s}", .{ new, x, dropouts.why(&wb, s.drops.prev, blocks) });
        s.drops.prev = blocks;
    }
}

fn tailLog(app: *App) void {
    const s = &app.dt;
    const vw = viewOf(app) orelse return;
    if (!log.isOpen()) return;
    var f = Io.Dir.cwd().openFile(app.io, log.path(), .{}) catch return;
    defer f.close(app.io);
    const size = (f.stat(app.io) catch return).size;
    if (!s.log_started) {
        s.log_started = true;
        s.log_off = size -| 96 * 1024;
    }
    if (size < s.log_off) s.log_off = 0; // a new file
    if (size == s.log_off) return;
    const n = @min(size - s.log_off, 256 * 1024);
    const buf = app.gpa.alloc(u8, n) catch return;
    defer app.gpa.free(buf);
    const got = f.readPositionalAll(app.io, buf, s.log_off) catch return;
    s.log_off += got;
    dt.logFeed(vw, buf[0..got]);
}

pub fn deinit(app: *App) void {
    const s = &app.dt;
    if (s.send) |t| {
        if (t.thread) |th| th.join();
        t.arena.deinit();
        app.gpa.destroy(t);
        s.send = null;
    }
    for (s.calls.items) |c| {
        c.arena.deinit();
        app.gpa.destroy(c);
    }
    s.calls.deinit(app.gpa);
    if (s.tools_arena) |*ar| ar.deinit();
    s.tools_arena = null;
}

test {
    _ = ticket_png;
}
