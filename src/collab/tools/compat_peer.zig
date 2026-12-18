//! R32 two-build test peer (run by tools/compat-test.sh, `zig build test-compat`).
//! Env: ROLE (host | guest), DIR, TICKET (file), OUT (canonical project), USER (name),
//! OTHER (the other peer's name), EXPECT:
//!   co-edit   (default) both peers handshake builds: share, co-edit, check nothing is lost;
//!   refuse-old  host: an old (pre-handshake) guest must be refused, our project untouched;
//!   host-old    guest: the host is a pre-handshake build, join must fail with PeerTooOld.
//! Built twice by the script: as this build, and with `compat_opts.future = true` as a simulated
//! newer build (compat_kit.zig: new field, enum value, device kind, entity kind, project blob).
const std = @import("std");
const collab = @import("collab");
const core = @import("core");
const opts = @import("compat_opts");
const fut = collab.compat_kit;
const kit = collab.testkit;
const Session = collab.Session;
const ffi = collab.ffi;
const schema = collab.schema;
const Name = core.Name;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn rename(a: [*:0]const u8, b: [*:0]const u8) c_int;

fn env(n: [*:0]const u8, d: []const u8) []const u8 {
    return if (getenv(n)) |v| std.mem.span(v) else d;
}

var failures: usize = 0;
fn check(ok: bool, comptime what: []const u8, args: anytype) void {
    if (ok) return;
    failures += 1;
    std.debug.print("[{s}] FAIL " ++ what ++ "\n", .{tag} ++ args);
}
var tag: []const u8 = "?";

fn barrier(s: *Session, gpa: std.mem.Allocator, phase: i64, other: []const u8) !void {
    var i: usize = 0;
    while (i < 4000) : (i += 1) {
        s.setPresence(.{ .cursor_tick = phase });
        if (i % 20 == 0) s.flushPresence();
        _ = try s.poll();
        const ps = try s.peers(gpa);
        defer gpa.free(ps);
        for (ps) |p| if (std.mem.eql(u8, p.user_id.slice(), other) and p.cursor_tick >= phase) return;
        ffi.c3d_sleep_ms(5);
    }
    std.debug.print("[{s}] barrier {d} timeout\n", .{ tag, phase });
    return error.BarrierTimeout;
}

fn rawF(gpa: std.mem.Allocator, s: *Session, map: []const u8, key: []const u8) !?f64 {
    const v = try s.rawGet(gpa, map, key) orelse return null;
    return if (v == .float) v.float else null;
}

fn rawS(gpa: std.mem.Allocator, s: *Session, map: []const u8, key: []const u8, want: []const u8) !bool {
    const v = try s.rawGet(gpa, map, key);
    defer Session.freeRaw(gpa, v);
    return v != null and v.? == .str and std.mem.eql(u8, v.?.str, want);
}

const Ids = struct { track: core.Id, clip: core.Id, device: core.Id, chord: core.Id };

/// Ids the future peer used, published to the other side as presence selection.
fn futureContent(gpa: std.mem.Allocator, s: *Session, me: []const u8) !Ids {
    _ = try s.poll();
    const t = (try s.apply(.{ .add_track = .{ .name = Name.from("Keys") } }, me)).created;
    const c = (try s.apply(.{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 3840 } }, me)).created;
    var o: schema.Ops = .{ .gpa = gpa };
    defer o.deinit();
    const ids: Ids = .{ .track = t, .clip = c, .device = s.id_base | 0xF00D, .chord = s.id_base | 0xC0DE };
    _ = try fut.futureOps(&o, t, c, ids.device, ids.chord);
    try s.applyRaw(&o);
    return ids;
}

fn findIds(s: *Session) ?Ids {
    for (s.cur.tracks.items) |*t| if (std.mem.eql(u8, t.name.slice(), "Keys") or std.mem.eql(u8, t.name.slice(), "Keys (old)")) {
        if (t.clips.items.len == 0) return null;
        var dev: core.Id = 0;
        for (t.devices.items) |d| if (s.cur.isForeign(d.id) or d.id & 0xFFFF == 0xF00D) {
            dev = d.id;
        };
        return .{ .track = t.id, .clip = t.clips.items[0].id, .device = dev, .chord = (t.clips.items[0].id & ~@as(core.Id, 0xFFFF_FFFF)) | 0xC0DE };
    };
    return null;
}

fn checkFutureKept(gpa: std.mem.Allocator, s: *Session, ids: Ids) !void {
    var nb: [48]u8 = undefined;
    const tf = try rawF(gpa, s, std.fmt.bufPrint(&nb, "track:{d}", .{ids.track}) catch unreachable, fut.future_field);
    check(tf != null and tf.? == fut.future_field_value, "track.future_field kept: {any}", .{tf});
    check(try rawS(gpa, s, std.fmt.bufPrint(&nb, "clip:{d}", .{ids.clip}) catch unreachable, "fade_shape", fut.future_curve), "clip.fade_shape kept", .{});
    check(try rawS(gpa, s, std.fmt.bufPrint(&nb, "device:{d}", .{ids.device}) catch unreachable, "kind", fut.future_kind), "device kind kept", .{});
    check(try rawS(gpa, s, std.fmt.bufPrint(&nb, "device:{d}", .{ids.device}) catch unreachable, fut.future_kind ++ ".colour", "teal"), "device field kept", .{});
    const root = try s.rawGet(gpa, std.fmt.bufPrint(&nb, "chord:{d}", .{ids.chord}) catch unreachable, "root");
    check(root != null and root.? == .int and root.?.int == fut.chord_root, "chord entity kept", .{});
    const l = try s.rawList(gpa, std.fmt.bufPrint(&nb, "order:chords:{d}", .{ids.track}) catch unreachable);
    defer Session.freeList(gpa, l);
    check(l.len == 1, "chord order list kept ({d})", .{l.len});
    const tm = try s.rawGet(gpa, "project", "future_tempo_map");
    defer Session.freeRaw(gpa, tm);
    check(tm != null and tm.? == .bytes and std.mem.eql(u8, tm.?.bytes, &fut.tempo_map), "project tempo map kept", .{});
}

pub fn main() !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();
    const host = std.mem.eql(u8, env("ROLE", "host"), "host");
    const me = env("USER_ID", if (host) "ana" else "ben");
    const other = env("OTHER", if (host) "ben" else "ana");
    const expect = env("EXPECT", "co-edit");
    const dir = env("DIR", "/tmp/3daw-compat");
    const ticket_path = try gpa.dupeZ(u8, env("TICKET", "/tmp/3daw-compat-ticket.txt"));
    defer gpa.free(ticket_path);
    const out_path = try gpa.dupeZ(u8, env("OUT", "/tmp/3daw-compat-out.txt"));
    defer gpa.free(out_path);
    const version: []const u8 = if (opts.future) "9.9.9" else "0.1.900";
    tag = if (opts.future) "future" else "new";

    const s = if (host) try Session.createWith(gpa, dir, .{ .user_id = me, .name = me }, .{ .network = .local, .version = version }) else blk: {
        var ticket: []u8 = &.{};
        var i: usize = 0;
        while (i < 6000) : (i += 1) {
            ticket = kit.readFile(gpa, ticket_path, 4096) catch {
                ffi.c3d_sleep_ms(10);
                continue;
            };
            break;
        }
        defer gpa.free(ticket);
        const g = try Session.createWith(gpa, dir, .{ .user_id = me, .name = me }, .{ .network = .local, .version = version });
        if (opts.future) {
            const d = try fut.futureDecl(gpa);
            defer gpa.free(d);
            try g.extendRules(d);
        }
        const tz = try gpa.dupeZ(u8, std.mem.trim(u8, ticket, " \r\n"));
        defer gpa.free(tz);
        const r = ffi.c3d_join(g.h, tz, 15_000);
        if (std.mem.eql(u8, expect, "host-old")) {
            check(r == ffi.E_PEER_OLD, "join an old host: want PeerTooOld, got {d}", .{r});
            const rs = try g.refusals(gpa);
            defer gpa.free(rs);
            check(rs.len > 0 and rs[rs.len - 1].why == .pre_handshake, "refusal recorded", .{});
            g.close();
            std.debug.print("[{s}] {s} old host refused before anything was sent\n", .{ tag, if (failures == 0) "PASS" else "FAIL" });
            return if (failures == 0) {} else error.Failed;
        }
        if (r != 0) {
            std.debug.print("[{s}] join failed {d}\n", .{ tag, r });
            return error.JoinFailed;
        }
        g.joined = true;
        break :blk g;
    };
    defer s.close();

    if (host) {
        if (opts.future) {
            const d = try fut.futureDecl(gpa);
            defer gpa.free(d);
            try s.extendRules(d);
        }
        var p = try kit.demoProject(gpa);
        defer p.deinit(gpa);
        try s.seed(&p);
        _ = try s.apply(.{ .add_track = .{ .name = Name.from("Drums") } }, me);
        const ticket = try s.shareTicket(gpa);
        defer gpa.free(ticket);
        const tmp = try std.fmt.allocPrintSentinel(gpa, "{s}.tmp", .{ticket_path}, 0);
        defer gpa.free(tmp);
        kit.writeFile(tmp, ticket);
        _ = rename(tmp, ticket_path);
    }

    if (std.mem.eql(u8, expect, "refuse-old")) {
        // an old guest connects: it must be refused, and nothing of ours may change
        const before = try kit.canon(gpa, s);
        defer gpa.free(before);
        const rev = s.revision();
        var seen = false;
        var i: usize = 0;
        while (i < 6000 and !seen) : (i += 1) {
            _ = try s.poll();
            const rs = try s.refusals(gpa);
            defer gpa.free(rs);
            for (rs) |r| seen = seen or r.why == .pre_handshake;
            ffi.c3d_sleep_ms(5);
        }
        check(seen, "old guest refused (pre-handshake)", .{});
        ffi.c3d_sleep_ms(3000); // its redials are refused too
        _ = try s.poll();
        const after = try kit.canon(gpa, s);
        defer gpa.free(after);
        check(std.mem.eql(u8, before, after), "host project unchanged", .{});
        check(s.revision() == rev, "host document unchanged (rev {d} -> {d})", .{ rev, s.revision() });
        check(s.rejectedCount() == 0, "nothing imported", .{});
        std.debug.print("[{s}] {s} old guest refused, host untouched\n", .{ tag, if (failures == 0) "PASS" else "FAIL" });
        return if (failures == 0) {} else error.Failed;
    }

    // ---- co-edit between handshake builds (one may be the simulated newer one)
    try barrier(s, gpa, 1, other);
    var ids: ?Ids = null;
    if (opts.future) ids = try futureContent(gpa, s, me);
    try barrier(s, gpa, 2, other);
    // let the future content arrive, then the older side edits around (and on) it
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        _ = try s.poll();
        _ = try s.refresh();
        if (findIds(s)) |x| if (x.device != 0) {
            ids = ids orelse x;
            break;
        };
        ffi.c3d_sleep_ms(5);
    }
    check(ids != null, "the newer content arrived", .{});
    const x = ids orelse return error.Failed;
    if (!opts.future) {
        check(s.cur.isForeign(x.device), "unknown device is a placeholder", .{});
        check(s.cur.isForeign(x.clip), "clip with an unknown value is a placeholder", .{});
        if (s.apply(.{ .set_device_bypass = .{ .device = x.device, .on = true } }, me)) |_| check(false, "placeholder edit refused", .{}) else |e| check(e == error.Foreign, "placeholder edit refused ({t})", .{e});
        _ = try s.apply(.{ .move_clip = .{ .clip = x.clip, .track = x.track, .start = 7680 } }, me);
        _ = try s.apply(.{ .set_track_gain = .{ .track = x.track, .db = -6 } }, me);
        _ = try s.apply(.{ .rename_track = .{ .track = x.track, .name = Name.from("Keys (old)") } }, me);
        _ = try s.apply(.{ .add_track = .{ .name = Name.from("Old peer's track") } }, me);
    }
    try barrier(s, gpa, 3, other);
    // converge, then both sides must hold everything
    var conv: usize = 0;
    while (conv < 400) : (conv += 1) {
        _ = try s.poll();
        _ = try s.refresh();
        const t = s.cur.trackIndex(x.track) orelse break;
        if (s.cur.tracks.items[t].gain_db == -6) break;
        ffi.c3d_sleep_ms(10);
    }
    try checkFutureKept(gpa, s, x);
    _ = try s.refresh();
    if (s.cur.trackIndex(x.track)) |ti| {
        const t = &s.cur.tracks.items[ti];
        check(t.gain_db == -6, "older peer's gain edit arrived", .{});
        check(std.mem.eql(u8, t.name.slice(), "Keys (old)"), "older peer's rename arrived", .{});
    } else check(false, "track kept", .{});
    if (s.cur.findClip(x.clip)) |cl| check(s.cur.tracks.items[cl.track].clips.items[cl.clip].start == 7680, "placeholder move arrived", .{}) else check(false, "placeholder clip kept", .{});
    check(s.rejectedCount() == 0, "no rejected (repaired) updates: {d}", .{s.rejectedCount()});
    const c = try schema.canonical(gpa, &s.cur);
    defer gpa.free(c);
    kit.writeFile(out_path, c);
    try barrier(s, gpa, 4, other);
    ffi.c3d_sleep_ms(300);
    std.debug.print("[{s}] {s} co-edit: canonical {d} bytes, rev {d}\n", .{ tag, if (failures == 0) "PASS" else "FAIL", c.len, s.revision() });
    if (failures != 0) return error.Failed;
}
