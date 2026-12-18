//! R32 tests (docs/SPEC.md §9 "Compatibility"): an older and a newer build share a project and
//! edit together without losing or corrupting anything, and builds that cannot work together
//! are refused before any data moves. The "newer" build is simulated (compat_kit.zig); the real
//! two-build run (an older commit vs this one) is `zig build test-compat`.
const std = @import("std");
const core = @import("core");
const collab = @import("root.zig");
const kit = @import("tests.zig");
const fut = @import("compat_kit.zig");
const schema = collab.schema;
const ffi = collab.ffi;
const P = core.project;
const Name = core.Name;
const testing = std.testing;
const Session = collab.Session;

fn openOffline(gpa: std.mem.Allocator, user: []const u8) !*Session {
    var buf: [64]u8 = undefined;
    return Session.createWith(gpa, kit.tmpDir(&buf), .{ .user_id = user, .name = user }, .{ .network = .offline, .version = "0.1.900" });
}

/// A session of a "newer" build: its own rules know the future schema.
fn openFuture(gpa: std.mem.Allocator, user: []const u8, net: collab.Network) !*Session {
    var buf: [64]u8 = undefined;
    const s = try Session.createWith(gpa, kit.tmpDir(&buf), .{ .user_id = user, .name = user }, .{ .network = net, .version = "9.9.9" });
    errdefer s.close();
    const d = try fut.futureDecl(gpa);
    defer gpa.free(d);
    try s.extendRules(d);
    return s;
}

fn sync(gpa: std.mem.Allocator, a: *Session, b: *Session) !void {
    const ua = try a.exportUpdates();
    defer gpa.free(ua);
    const ub = try b.exportUpdates();
    defer gpa.free(ub);
    try b.importUpdates(ua);
    try a.importUpdates(ub);
}

const Ids = struct { track: core.Id, clip: core.Id, device: core.Id, chord: core.Id, plain_dev: core.Id };

/// On `s` (a newer build): a track with a clip and an EQ, then everything only a newer build has.
fn futureContent(gpa: std.mem.Allocator, s: *Session, user: []const u8) !Ids {
    const t = (try s.apply(.{ .add_track = .{ .name = Name.from("Keys") } }, user)).created;
    const c = (try s.apply(.{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 960 * 4 } }, user)).created;
    const eq = (try s.apply(.{ .add_device = .{ .track = t, .kind = .eq } }, user)).created;
    var o: schema.Ops = .{ .gpa = gpa };
    defer o.deinit();
    const dev = s.id_base | 0xF00D;
    const chord = s.id_base | 0xC0DE;
    _ = try fut.futureOps(&o, t, c, dev, chord);
    try s.applyRaw(&o);
    return .{ .track = t, .clip = c, .device = dev, .chord = chord, .plain_dev = eq };
}

fn expectRawStr(gpa: std.mem.Allocator, s: *Session, map: []const u8, key: []const u8, want: []const u8) !void {
    const v = try s.rawGet(gpa, map, key);
    defer Session.freeRaw(gpa, v);
    try testing.expect(v != null and v.? == .str);
    try testing.expectEqualStrings(want, v.?.str);
}

/// Everything the newer build wrote is still in `s`'s document, exactly.
fn expectFutureKept(gpa: std.mem.Allocator, s: *Session, ids: Ids) !void {
    var nb: [48]u8 = undefined;
    var kb: [24]u8 = undefined;
    const tf = try s.rawGet(gpa, std.fmt.bufPrint(&nb, "track:{d}", .{ids.track}) catch unreachable, fut.future_field);
    try testing.expect(tf != null and tf.? == .float and tf.?.float == fut.future_field_value);
    try expectRawStr(gpa, s, std.fmt.bufPrint(&nb, "clip:{d}", .{ids.clip}) catch unreachable, "fade_shape", fut.future_curve);
    const dname = std.fmt.bufPrint(&nb, "device:{d}", .{ids.device}) catch unreachable;
    try expectRawStr(gpa, s, dname, "kind", fut.future_kind);
    try expectRawStr(gpa, s, dname, fut.future_kind ++ ".colour", "teal");
    const dd = try s.rawGet(gpa, dname, "del");
    try testing.expect(dd == null or (dd.? == .boolean and !dd.?.boolean));
    const ci = try s.rawGet(gpa, "idx:chord", std.fmt.bufPrint(&kb, "{d}", .{ids.chord}) catch unreachable);
    try testing.expect(ci != null and ci.? == .boolean and ci.?.boolean);
    const root = try s.rawGet(gpa, std.fmt.bufPrint(&nb, "chord:{d}", .{ids.chord}) catch unreachable, "root");
    try testing.expect(root != null and root.? == .int and root.?.int == fut.chord_root);
    const l = try s.rawList(gpa, std.fmt.bufPrint(&nb, "order:chords:{d}", .{ids.track}) catch unreachable);
    defer Session.freeList(gpa, l);
    try testing.expectEqual(@as(usize, 1), l.len);
    try testing.expectEqualStrings(std.fmt.bufPrint(&kb, "{d}", .{ids.chord}) catch unreachable, l[0]);
    const tm = try s.rawGet(gpa, "project", "future_tempo_map");
    defer Session.freeRaw(gpa, tm);
    try testing.expect(tm != null and tm.? == .bytes);
    try testing.expectEqualSlices(u8, &fut.tempo_map, tm.?.bytes);
}

/// The older build's edits, all allowed: on placeholders only moves; elsewhere anything.
fn olderEdits(s: *Session, ids: Ids, user: []const u8) !void {
    _ = try s.refresh();
    try testing.expect(s.cur.isForeign(ids.device));
    try testing.expectEqualStrings(fut.future_kind, s.cur.foreignWhat(ids.device).?);
    try testing.expect(s.cur.isForeign(ids.clip));
    try testing.expect(!s.cur.isForeign(ids.track) and !s.cur.isForeign(ids.plain_dev));
    // editing a placeholder is refused, and so is duplicating it
    try testing.expectError(error.Foreign, s.apply(.{ .set_device_bypass = .{ .device = ids.device, .on = true } }, user));
    try testing.expectError(error.Foreign, s.apply(.{ .set_clip_gain = .{ .clip = ids.clip, .db = -3 } }, user));
    // moving a placeholder and editing around it work
    _ = try s.apply(.{ .move_clip = .{ .clip = ids.clip, .track = ids.track, .start = 960 * 8 } }, user);
    _ = try s.apply(.{ .set_track_gain = .{ .track = ids.track, .db = -6 } }, user);
    _ = try s.apply(.{ .rename_track = .{ .track = ids.track, .name = Name.from("Keys (old)") } }, user);
    _ = try s.apply(.{ .set_device_bypass = .{ .device = ids.plain_dev, .on = true } }, user);
    _ = try s.apply(.{ .add_track = .{ .name = Name.from("Old peer's track") } }, user);
}

fn expectOlderEditsArrived(s: *Session, ids: Ids) !void {
    _ = try s.refresh();
    const t = &s.cur.tracks.items[s.cur.trackIndex(ids.track).?];
    try testing.expectEqual(@as(f32, -6), t.gain_db);
    try testing.expectEqualStrings("Keys (old)", t.name.slice());
    const cl = s.cur.findClip(ids.clip).?;
    try testing.expectEqual(@as(core.Tick, 960 * 8), s.cur.tracks.items[cl.track].clips.items[cl.clip].start);
    const dl = s.cur.findDevice(ids.plain_dev).?;
    try testing.expect(s.cur.tracks.items[dl.track].devices.items[dl.device].bypass);
    var found = false;
    for (s.cur.tracks.items) |x| found = found or std.mem.eql(u8, x.name.slice(), "Old peer's track");
    try testing.expect(found);
}

test "R32: newer data reaches an older build untouched; its edits merge back (newer host)" {
    const gpa = testing.allocator;
    const new = try openFuture(gpa, "fay", .offline);
    defer new.close();
    const old = try openOffline(gpa, "ned");
    defer old.close();
    var p = try kit.demoProject(gpa);
    defer p.deinit(gpa);
    try new.seed(&p);
    const ids = try futureContent(gpa, new, "fay");
    new.declareSchema();
    old.declareSchema();

    try sync(gpa, new, old); // the older build "joins": a catch-up with everything newer
    try testing.expectEqual(@as(u64, 0), old.rejectedCount());
    try testing.expectEqual(@as(u64, 0), new.rejectedCount());
    try expectFutureKept(gpa, old, ids);

    try olderEdits(old, ids, "ned");
    try sync(gpa, new, old);
    try expectFutureKept(gpa, new, ids);
    try expectFutureKept(gpa, old, ids);
    try expectOlderEditsArrived(new, ids);
    try testing.expectEqual(@as(u64, 0), old.rejectedCount() + new.rejectedCount());

    // both views agree on everything both builds know
    const ca = try kit.canon(gpa, new);
    defer gpa.free(ca);
    const cb = try kit.canon(gpa, old);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);

    // an explicit delete of the placeholder is allowed and reaches the newer build
    _ = try old.apply(.{ .remove_device = .{ .device = ids.device } }, "ned");
    try sync(gpa, new, old);
    var nb: [48]u8 = undefined;
    const del = try new.rawGet(gpa, std.fmt.bufPrint(&nb, "device:{d}", .{ids.device}) catch unreachable, "del");
    try testing.expect(del != null and del.? == .boolean and del.?.boolean);
}

test "R32: an older host keeps a newer guest's data (newer guest)" {
    const gpa = testing.allocator;
    const old = try openOffline(gpa, "ned");
    defer old.close();
    const new = try openFuture(gpa, "fay", .offline);
    defer new.close();
    var p = try kit.demoProject(gpa);
    defer p.deinit(gpa);
    try old.seed(&p);
    old.declareSchema();
    try sync(gpa, old, new);
    new.declareSchema();
    const ids = try futureContent(gpa, new, "fay");
    try sync(gpa, old, new); // live edits from the newer guest
    try testing.expectEqual(@as(u64, 0), old.rejectedCount() + new.rejectedCount());
    try expectFutureKept(gpa, old, ids);
    try olderEdits(old, ids, "ned");
    try sync(gpa, old, new);
    try expectFutureKept(gpa, new, ids);
    try expectOlderEditsArrived(new, ids);
    try testing.expectEqual(@as(u64, 0), old.rejectedCount() + new.rejectedCount());
}

test "R32: without a declaration the same data is still repaired (junk is junk)" {
    const gpa = testing.allocator;
    const new = try openFuture(gpa, "fay", .offline);
    defer new.close();
    const old = try openOffline(gpa, "ned");
    defer old.close();
    var p = try kit.demoProject(gpa);
    defer p.deinit(gpa);
    try new.seed(&p);
    _ = try futureContent(gpa, new, "fay");
    // no declareSchema on the newer side: nothing says these keys are real
    try sync(gpa, new, old);
    try testing.expect(old.rejectedCount() > 0);
}

// ---------------------------------------------------------------- the handshake over iroh

fn openNet(gpa: std.mem.Allocator, user: []const u8, version: []const u8) !*Session {
    var buf: [64]u8 = undefined;
    return Session.createWith(gpa, kit.tmpDir(&buf), .{ .user_id = user, .name = user }, .{ .network = .local, .version = version });
}

fn joinNet(gpa: std.mem.Allocator, user: []const u8, ticket: []const u8, version: []const u8, prep: ?*const fn (*ffi.Handle) void) !*Session {
    var buf: [64]u8 = undefined;
    // joinWith opens and joins in one call; to configure the handle first, open it ourselves
    if (prep) |f| {
        const s = try Session.createWith(gpa, kit.tmpDir(&buf), .{ .user_id = user, .name = user }, .{ .network = .local, .version = version });
        errdefer s.close();
        f(s.h);
        const t = try gpa.dupeZ(u8, ticket);
        defer gpa.free(t);
        const r = ffi.c3d_join(s.h, t, 4000);
        if (r == 0) {
            s.joined = true;
            return s;
        }
        return switch (r) {
            ffi.E_PEER_OLD => error.PeerTooOld,
            ffi.E_INCOMPATIBLE => error.Incompatible,
            ffi.E_TIMEOUT => error.Timeout,
            else => error.ConnectFailed,
        };
    }
    return Session.joinWith(gpa, kit.tmpDir(&buf), .{ .user_id = user, .name = user }, ticket, .{ .network = .local, .version = version, .join_timeout_ms = 4000 });
}

fn hostWithProject(gpa: std.mem.Allocator, version: []const u8) !*Session {
    const h = try openNet(gpa, "ana", version);
    errdefer h.close();
    var p = try kit.demoProject(gpa);
    defer p.deinit(gpa);
    try h.seed(&p);
    _ = try h.apply(.{ .add_track = .{ .name = Name.from("Drums") } }, "ana");
    return h;
}

fn legacy(h: *ffi.Handle) void {
    _ = ffi.c3d_test_compat(h, 1, 1, 1, 1);
}
fn epoch2(h: *ffi.Handle) void {
    _ = ffi.c3d_test_compat(h, 1, 1, 2, 0);
}

fn waitRefusal(gpa: std.mem.Allocator, s: *Session, why: collab.Refusal.Why) !collab.Refusal {
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const rs = try s.refusals(gpa);
        defer gpa.free(rs);
        for (rs) |r| if (r.why == why) return r;
        ffi.c3d_sleep_ms(10);
    }
    return error.Timeout;
}

test "R32 handshake: same protocol joins and shows the peer's version; another epoch is refused both ways" {
    const gpa = testing.allocator;
    const host = try hostWithProject(gpa, "0.1.900");
    defer host.close();
    const ticket = try host.shareTicket(gpa);
    defer gpa.free(ticket);

    const guest = try joinNet(gpa, "ben", ticket, "0.1.950", null);
    defer guest.close();
    try kit.waitConverged(gpa, host, guest);
    const vs = try guest.peerVersions(gpa);
    defer gpa.free(vs);
    try testing.expectEqual(@as(usize, 1), vs.len);
    try testing.expectEqualStrings("0.1.900", vs[0].version.slice());
    try testing.expect(vs[0].same_schema);

    const before = try kit.canon(gpa, host);
    defer gpa.free(before);
    try testing.expectError(error.Incompatible, joinNet(gpa, "eve", ticket, "2.0.0", &epoch2));
    _ = try waitRefusal(gpa, host, .peer_newer);
    const after = try kit.canon(gpa, host);
    defer gpa.free(after);
    try testing.expectEqualStrings(before, after);
}

test "R32 handshake: a build from before it is refused with a message, both ways, and nothing moves" {
    const gpa = testing.allocator;
    // new host, old guest: the guest gets only the notice; the host's project is untouched
    {
        const host = try hostWithProject(gpa, "0.1.900");
        defer host.close();
        const ticket = try host.shareTicket(gpa);
        defer gpa.free(ticket);
        const before = try kit.canon(gpa, host);
        defer gpa.free(before);
        const rev = host.revision();
        const old = try joinNet(gpa, "old", ticket, "0.1.700", &legacy);
        defer old.close();
        _ = try waitRefusal(gpa, host, .pre_handshake);
        _ = try old.refresh();
        try testing.expectEqualStrings("Update 3DAW to join", old.cur.name.slice());
        try testing.expectEqual(@as(usize, 0), old.cur.tracks.items.len);
        var x = try old.extra(gpa);
        defer x.deinit();
        try testing.expectEqual(@as(usize, 1), x.chat.len);
        try testing.expect(std.mem.indexOf(u8, x.chat[0].text, "Update 3DAW") != null);
        ffi.c3d_sleep_ms(300);
        const after = try kit.canon(gpa, host);
        defer gpa.free(after);
        try testing.expectEqualStrings(before, after);
        try testing.expectEqual(rev, host.revision());
        try testing.expectEqual(@as(usize, 0), host.peerCount());
    }
    // old host, new guest: the guest refuses before anything is sent
    {
        const host = try openNet(gpa, "ana", "0.1.700");
        defer host.close();
        legacy(host.h);
        var p = try kit.demoProject(gpa);
        defer p.deinit(gpa);
        try host.seed(&p);
        const ticket = try host.shareTicket(gpa);
        defer gpa.free(ticket);
        const rev = host.revision();
        try testing.expectError(error.PeerTooOld, joinNet(gpa, "ben", ticket, "0.1.900", null));
        ffi.c3d_sleep_ms(300);
        try testing.expectEqual(rev, host.revision());
        try testing.expectEqual(@as(u64, 0), host.rejectedCount());
    }
}

test "R32 over iroh: a newer guest's catch-up and edits are kept by an older host, never repaired" {
    const gpa = testing.allocator;
    const host = try hostWithProject(gpa, "0.1.900");
    defer host.close();
    const ticket = try host.shareTicket(gpa);
    defer gpa.free(ticket);
    var buf: [64]u8 = undefined;
    const guest = try Session.createWith(gpa, kit.tmpDir(&buf), .{ .user_id = "fay", .name = "Fay" }, .{ .network = .local, .version = "9.9.9" });
    defer guest.close();
    const d = try fut.futureDecl(gpa);
    defer gpa.free(d);
    try guest.extendRules(d);
    const t = try gpa.dupeZ(u8, ticket);
    defer gpa.free(t);
    try testing.expectEqual(@as(i64, 0), ffi.c3d_join(guest.h, t, 4000));
    guest.joined = true;
    try kit.waitConverged(gpa, host, guest);
    const ids = try futureContent(gpa, guest, "fay");
    try kit.waitConverged(gpa, host, guest);
    try expectFutureKept(gpa, host, ids);
    try testing.expectEqual(@as(u64, 0), host.rejectedCount() + guest.rejectedCount());
    const vs = try host.peerVersions(gpa);
    defer gpa.free(vs);
    try testing.expectEqualStrings("9.9.9", vs[0].version.slice());
    try testing.expect(!vs[0].same_schema);
}
