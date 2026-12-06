//! Two-OS-process convergence test peer (run by two_process.sh). ROLE=A hosts, ROLE=B joins.
//! Env: ROLE, DIR (project dir), TICKET (file), OUT (canonical project output), NET (0 local, 1 n0).
const std = @import("std");
const collab = @import("collab");
const core = @import("core");
const kit = collab.testkit;
const Session = collab.Session;
const ffi = collab.ffi;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn rename(a: [*:0]const u8, b: [*:0]const u8) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;

fn env(n: [*:0]const u8, d: []const u8) []const u8 {
    return if (getenv(n)) |v| std.mem.span(v) else d;
}

fn barrier(s: *Session, gpa: std.mem.Allocator, phase: i64, other: []const u8) !void {
    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        s.setPresence(.{ .cursor_tick = phase });
        if (i % 20 == 0) s.flushPresence();
        _ = try s.poll();
        const ps = try s.peers(gpa);
        defer gpa.free(ps);
        for (ps) |p| if (std.mem.eql(u8, p.user_id.slice(), other) and p.cursor_tick >= phase) return;
        ffi.c3d_sleep_ms(5);
    }
    const ps = try s.peers(gpa);
    defer gpa.free(ps);
    std.debug.print("barrier {d} timeout: peers {d}, rev {d}, presences {d}:", .{ phase, s.peerCount(), s.revision(), ps.len });
    for (ps) |p| std.debug.print(" {s}={d}", .{ p.user_id.slice(), p.cursor_tick });
    std.debug.print("\n", .{});
    return error.BarrierTimeout;
}

pub fn main() !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();
    const role = env("ROLE", "A")[0];
    const dir = env("DIR", "/tmp/3daw-peer");
    const ticket_path = try gpa.dupeZ(u8, env("TICKET", "/tmp/3daw-ticket.txt"));
    defer gpa.free(ticket_path);
    const out_path = try gpa.dupeZ(u8, env("OUT", "/tmp/3daw-out.txt"));
    defer gpa.free(out_path);
    const net: collab.Network = if (env("NET", "0")[0] == '1') .n0 else .local;
    const me: []const u8 = if (role == 'A') "ana" else "ben";
    const other: []const u8 = if (role == 'A') "ben" else "ana";

    var s: *Session = undefined;
    var mid: core.MediaId = 0;
    if (role == 'A') {
        const md = try std.fmt.allocPrintSentinel(gpa, "{s}/media", .{dir}, 0);
        defer gpa.free(md);
        _ = mkdir(md, 0o755);
        const audio = try gpa.alloc(u8, 17_280_000); // 60 s 48k/24-bit stereo
        defer gpa.free(audio);
        var x: u32 = 1;
        for (audio) |*c| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            c.* = @truncate(x >> 24);
        }
        const f = try std.fmt.allocPrintSentinel(gpa, "{s}/media/take.wav", .{dir}, 0);
        defer gpa.free(f);
        kit.writeFile(f, audio);
        s = try Session.createWith(gpa, dir, .{ .user_id = me, .name = "Ana" }, .{ .network = net });
        var p = try kit.demoProject(gpa);
        defer p.deinit(gpa);
        try s.seed(&p);
        mid = try s.addMedia("media/take.wav", 48_000, 2, 2_880_000);
        const t = (try s.apply(.{ .add_track = .{ .name = core.Name.from("Take") } }, me)).created;
        _ = try s.apply(.{ .add_clip = .{ .track = t, .media = mid, .start = 0, .length = 705_600 * 8 } }, me);
        const ticket = try s.shareTicket(gpa);
        defer gpa.free(ticket);
        const tmp = try std.fmt.allocPrintSentinel(gpa, "{s}.tmp", .{ticket_path}, 0);
        defer gpa.free(tmp);
        kit.writeFile(tmp, ticket);
        _ = rename(tmp, ticket_path);
    } else {
        var ticket: []u8 = &.{};
        var i: usize = 0;
        while (i < 3000) : (i += 1) {
            ticket = kit.readFile(gpa, ticket_path, 4096) catch {
                ffi.c3d_sleep_ms(10);
                continue;
            };
            break;
        }
        defer gpa.free(ticket);
        s = try Session.joinWith(gpa, dir, .{ .user_id = me, .name = "Ben" }, ticket, .{ .network = net });
    }
    defer s.close();
    try barrier(s, gpa, 1, other);

    // concurrent random edits from both processes
    var prng = std.Random.DefaultPrng.init(if (role == 'A') 11 else 22);
    const r = prng.random();
    var ok: usize = 0;
    for (0..400) |i| {
        _ = try s.poll();
        if (r.uintLessThan(u8, 15) == 0) {
            _ = try s.undo(me);
        } else if (s.apply(kit.randomCommand(r, &s.cur), me)) |_| ok += 1 else |_| {}
        if (i % 20 == 0) ffi.c3d_sleep_ms(1);
    }
    try barrier(s, gpa, 2, other);
    _ = try s.poll();

    // media: the joiner fetches the take by hash
    if (role == 'B') {
        s.syncMedia();
        for (s.cur.media.items) |m| if (m.id & 0x8000_0000 != 0) {
            mid = m.id;
        };
        const t0 = ffi.c3d_now_ns();
        var i: usize = 0;
        while (s.mediaStatus(mid).state != .local and i < 6000) : (i += 1) ffi.c3d_sleep_ms(5);
        const st = s.mediaStatus(mid);
        std.debug.print("[B] media {s}: {d} bytes in {d} ms\n", .{ @tagName(st.state), st.total, @divTrunc(ffi.c3d_now_ns() - t0, 1_000_000) });
    }
    try barrier(s, gpa, 3, other);
    _ = try s.poll();
    const c = try collab.schema.canonical(gpa, &s.cur);
    defer gpa.free(c);
    kit.writeFile(out_path, c);
    var lanes: usize = 0;
    var pts: usize = 0;
    var routes: usize = 0;
    for (s.cur.tracks.items) |t| {
        lanes += t.auto_lanes.items.len;
        pts += t.auto_points.items.len;
        routes += t.routes.items.len;
    }
    const ps = try s.peers(gpa);
    defer gpa.free(ps);
    for (ps) |p| if (!std.mem.eql(u8, p.user_id.slice(), me)) {
        const ci = s.connInfo(p.endpoint);
        std.debug.print("[{c}] link to {s}: {s}, rtt {d:.2} ms\n", .{ role, p.user_id.slice(), @tagName(ci.path), ci.rtt_ms });
    };
    std.debug.print("[{c}] applied {d}, tracks {d}, auto lanes {d}, points {d}, routes {d}, canonical {d} bytes, rev {d}, rejected {d}\n", .{ role, ok, s.cur.tracks.items.len, lanes, pts, routes, c.len, s.revision(), s.rejectedCount() });
    if (s.rejectedCount() != 0) return error.Rejected;
    try barrier(s, gpa, 4, other);
    ffi.c3d_sleep_ms(300); // let our last presence frame reach the other side before closing
}
