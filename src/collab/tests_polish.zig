//! Collab polish tests (docs/collab/polish.md): presence v3, grouped undo, chat + notes,
//! conflict fuzz focused on the newer models (session clips/scenes, takes, automation batches,
//! MIDI depth), the offline queue + reconnect, and resumable media over iroh.
const std = @import("std");
const core = @import("core");
const collab = @import("root.zig");
const tk = @import("tests.zig");
const schema = collab.schema;
const ffi = collab.ffi;
const P = core.project;
const Command = core.Command;
const Name = core.Name;
const testing = std.testing;
const Session = collab.Session;
const Tag = std.meta.Tag(Command);

fn openOffline(gpa: std.mem.Allocator, user: []const u8) !*Session {
    var buf: [64]u8 = undefined;
    return Session.createWith(gpa, tk.tmpDir(&buf), .{ .user_id = user, .name = user }, .{ .network = .offline });
}

fn sync(gpa: std.mem.Allocator, a: *Session, b: *Session) !void {
    const ua = try a.exportUpdates();
    defer gpa.free(ua);
    const ub = try b.exportUpdates();
    defer gpa.free(ub);
    try b.importUpdates(ua);
    try a.importUpdates(ub);
}

fn expectSame(gpa: std.mem.Allocator, a: *Session, b: *Session) !void {
    const ca = try tk.canon(gpa, a);
    defer gpa.free(ca);
    const cb = try tk.canon(gpa, b);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);
}

fn waitFor(comptime what: []const u8, ctx: anytype, comptime pred: fn (@TypeOf(ctx)) bool, ms: usize) !void {
    var i: usize = 0;
    while (i < ms / 5) : (i += 1) {
        if (pred(ctx)) return;
        ffi.c3d_sleep_ms(5);
    }
    std.debug.print("timed out waiting for {s}\n", .{what});
    return error.Timeout;
}

// ---------------------------------------------------------------- presence v3

test "presence v3: view area, selected track, open clip round-trip; v2 still decodes" {
    var p: collab.Presence = .{
        .user_id = Name.from("ana"),
        .name = Name.from("Ana"),
        .colour = 3,
        .cursor_tick = 99,
        .cursor_track = 7,
        .playhead = 705_600 * 9,
        .playing = true,
        .sel_len = 2,
        .editor = .piano,
        .view_start = 705_600 * 4,
        .view_end = 705_600 * 20,
        .view_track = 7,
        .sel_track = 8,
        .focus_clip = 12,
        .ppq = 37.5,
    };
    p.selection[0] = 12;
    p.selection[1] = 13;
    var buf: [512]u8 = undefined;
    const b = p.encode(&buf);
    const q = collab.Presence.decode(b).?;
    try testing.expectEqual(collab.Presence.Editor.piano, q.editor);
    try testing.expectEqual(p.view_start, q.view_start);
    try testing.expectEqual(p.view_end, q.view_end);
    try testing.expectEqual(@as(core.Id, 7), q.view_track);
    try testing.expectEqual(@as(core.Id, 8), q.sel_track);
    try testing.expectEqual(@as(core.Id, 12), q.focus_clip);
    try testing.expectEqual(@as(f32, 37.5), q.ppq);
    try testing.expectEqual(p.playhead, q.playhead);
    try testing.expectEqualSlices(core.Id, p.selected(), q.selected());
    // a v2 peer (older build): same bytes minus the v3 tail, version byte 2
    var v2: [512]u8 = undefined;
    const n2 = b.len - (1 + 5 * 8 + 4);
    @memcpy(v2[0..n2], b[0..n2]);
    v2[0] = 2;
    const r2 = collab.Presence.decode(v2[0..n2]).?;
    try testing.expectEqual(collab.Presence.Editor.arrangement, r2.editor);
    try testing.expectEqual(p.playhead, r2.playhead);
    try testing.expectEqual(P.none, r2.sel_track);
    // garbage never decodes
    try testing.expect(collab.Presence.decode(b[0..10]) == null);
    v2[0] = 9;
    try testing.expect(collab.Presence.decode(v2[0..n2]) == null);
}

// ---------------------------------------------------------------- grouped undo

test "undo group: a multi-object edit is one step for its user; the other user's edit stays" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try tk.demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t1 = (try a.apply(.{ .add_track = .{ .name = Name.from("1") } }, "ana")).created;
    const t2 = (try a.apply(.{ .add_track = .{ .name = Name.from("2") } }, "ana")).created;
    try sync(gpa, a, b);

    try a.beginGroup("ana");
    _ = try a.apply(.{ .set_track_gain = .{ .track = t1, .db = -6 } }, "ana");
    try a.beginGroup("ana"); // nests
    _ = try a.apply(.{ .set_track_gain = .{ .track = t2, .db = -6 } }, "ana");
    a.endGroup("ana");
    _ = try a.apply(.{ .set_track_mute = .{ .track = t2, .on = true } }, "ana");
    a.endGroup("ana");
    _ = try b.apply(.{ .rename_track = .{ .track = t1, .name = Name.from("Kick") } }, "ben");
    try sync(gpa, a, b);

    try testing.expect(try a.undo("ana")); // one step: all three
    try sync(gpa, a, b);
    for ([_]*Session{ a, b }) |s| {
        _ = try s.refresh();
        try testing.expectEqual(@as(f32, 0), s.cur.tracks.items[0].gain_db);
        try testing.expectEqual(@as(f32, 0), s.cur.tracks.items[1].gain_db);
        try testing.expect(!s.cur.tracks.items[1].mute);
        try testing.expectEqualStrings("Kick", s.cur.tracks.items[0].name.slice());
    }
    try expectSame(gpa, a, b);
    try testing.expect(try a.redo("ana"));
    _ = try a.refresh();
    try testing.expectEqual(@as(f32, -6), a.cur.tracks.items[1].gain_db);
    try testing.expect(a.cur.tracks.items[1].mute);
    // the next undo after the group is the track add, not part of the group
    try testing.expect(try a.undo("ana"));
    try testing.expect(try a.undo("ana"));
    _ = try a.refresh();
    try testing.expectEqual(@as(usize, 1), a.cur.tracks.items.len);
}

// ---------------------------------------------------------------- chat + notes

test "chat and notes: in the document, merge offline, never undone, oversize remote text rejected" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try tk.demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    try sync(gpa, a, b);

    _ = try a.apply(.{ .add_track = .{ .name = Name.from("Drums") } }, "ana");
    _ = try a.postChat("  hi, drums are in  ");
    ffi.c3d_sleep_ms(2);
    _ = try b.postChat("nice — Ž-pad next?");
    try testing.expectError(error.BadValue, a.postChat("   "));
    try a.setNotes("Key: F minor\nBPM 124");
    try sync(gpa, a, b);
    try b.setNotes("Key: F minor\nBPM 126");
    try sync(gpa, a, b);

    for ([_]*Session{ a, b }) |s| {
        var x = try s.extra(gpa);
        defer x.deinit();
        try testing.expectEqual(@as(usize, 2), x.chat.len);
        try testing.expectEqualStrings("hi, drums are in", x.chat[0].text);
        try testing.expectEqualStrings("ana", x.chat[0].user_id);
        try testing.expectEqualStrings("nice — Ž-pad next?", x.chat[1].text);
        try testing.expectEqualStrings("Key: F minor\nBPM 126", x.notes.text);
        try testing.expectEqualStrings("ben", x.notes.by);
    }
    // chat is outside every undo stack: ana's undo takes back her track, not her message
    try testing.expect(try a.undo("ana"));
    {
        var x = try a.extra(gpa);
        defer x.deinit();
        try testing.expectEqual(@as(usize, 2), x.chat.len);
    }
    // long text is clipped locally on a UTF-8 boundary
    const long = "é" ** 3000; // 6000 bytes
    _ = try a.postChat(long);
    {
        var x = try a.extra(gpa);
        defer x.deinit();
        const last = x.chat[x.chat.len - 1].text;
        try testing.expect(last.len <= collab.max_chat_len and std.unicode.utf8ValidateSlice(last));
    }
    try sync(gpa, a, b);
    // a peer that skips the clipping (raw op) is rejected by libcollab's validation
    {
        var o: schema.Ops = .{ .gpa = gpa };
        defer o.deinit();
        const big = try gpa.alloc(u8, 5000);
        defer gpa.free(big);
        @memset(big, 'x');
        try o.set("chat:77", "text", .{ .str = big });
        try o.set("idx:chat", "77", .{ .boolean = true });
        try testing.expectEqual(@as(i64, 0), ffi.c3d_apply(a.h, o.buf.items.ptr, o.buf.items.len, "sys:chat"));
        const r0 = b.rejectedCount();
        try sync(gpa, a, b);
        try testing.expect(b.rejectedCount() > r0);
        var x = try b.extra(gpa);
        defer x.deinit();
        for (x.chat) |m| try testing.expect(m.text.len <= collab.max_chat_len);
    }
}

// ---------------------------------------------------------------- conflict fuzz: newer models

const focus = [_]Tag{
    // session view
    .add_scene,          .remove_scene,     .set_scene,         .duplicate_scene,  .add_session_clip,
    .set_clip_slot,      .set_clip_launch,  .set_launch_quant,  .capture_session,
    // takes / playlists
       .add_loop_takes,
    .flatten_takes,      .add_playlist,     .remove_playlist,   .rename_playlist,  .rate_playlist,
    .swap_playlist,      .comp_playlist,    .set_clip_lane,     .set_track_lanes_shown,
    // automation
    .add_auto_points,
    .edit_auto_points,   .remove_auto_points, .set_auto_shape,  .add_auto_point,   .move_auto_point,
    .remove_auto_point,
    // MIDI depth
     .add_notes,        .edit_notes,        .remove_notes,     .quantize_notes,
    .legato_notes,       .humanize_notes,   .glue_notes,        .split_notes,      .strum_notes,
    .arpeggiate_notes,   .set_note_curve,   .set_notes_mute,    .set_note_expression, .move_note,
    .resize_note,
    // freeze / flatten / bounce in place
    .set_track_freeze,   .unfreeze_track,   .flatten_track,     .apply_bounce,
};
// what the focused commands need to exist first
const builders = [_]Tag{ .add_track, .add_clip, .add_midi_clip, .add_note, .add_auto_lane, .add_scene, .add_session_clip, .add_playlist, .duplicate_clip };

fn inSet(t: Tag, set: []const Tag) bool {
    for (set) |x| if (x == t) return true;
    return false;
}

fn focusedCommand(r: std.Random, p: *const P.Project) Command {
    const want_builder = r.uintLessThan(u8, 4) == 0;
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const c = tk.randomCommand(r, p);
        const t = std.meta.activeTag(c);
        if (if (want_builder) inSet(t, &builders) else inSet(t, &focus)) return c;
    }
    return tk.randomCommand(r, p);
}

test "fuzz (newer models): session clips/scenes, takes, automation batches, MIDI depth converge under heavy concurrency" {
    const gpa = testing.allocator;
    var seen = std.EnumArray(Tag, usize).initFill(0);
    for ([_]u64{ 0x5E55, 0x7A6E, 0xA070, 0x4D1D }) |seed| {
        const a = try openOffline(gpa, "ana");
        defer a.close();
        const b = try openOffline(gpa, "ben");
        defer b.close();
        var p = try tk.demoProject(gpa);
        defer p.deinit(gpa);
        try a.seed(&p);
        try sync(gpa, a, b);
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var rounds: usize = 0;
        while (rounds < 120) : (rounds += 1) {
            // both peers edit the same small project between syncs: most edits collide on the
            // same scenes, lanes and notes
            for ([_]*Session{ a, b }, [_][]const u8{ "ana", "ben" }) |s, user| {
                const grouped = r.uintLessThan(u8, 5) == 0;
                if (grouped) try s.beginGroup(user);
                for (0..r.intRangeAtMost(usize, 1, 8)) |_| {
                    if (r.uintLessThan(u8, 10) == 0) {
                        _ = if (r.boolean()) try s.undo(user) else try s.redo(user);
                        continue;
                    }
                    _ = try s.refresh();
                    const cmd = focusedCommand(r, &s.cur);
                    if (s.apply(cmd, user)) |_| seen.getPtr(std.meta.activeTag(cmd)).* += 1 else |_| {}
                }
                if (grouped) s.endGroup(user);
            }
            try sync(gpa, a, b);
            try expectSame(gpa, a, b);
            try testing.expectEqual(@as(u64, 0), a.rejectedCount() + b.rejectedCount());
            // the merged project is still one core accepts: every edit applies on top of it
            _ = try a.refresh();
            var probe = try a.cur.clone(gpa);
            defer probe.deinit(gpa);
            _ = probe.apply(gpa, .{ .add_track = .{ .name = Name.from("probe") } }) catch |e| return e;
        }
    }
    var missing: usize = 0;
    for (focus) |t| if (seen.get(t) == 0) {
        std.debug.print("focused variant never applied: {s}\n", .{@tagName(t)});
        missing += 1;
    };
    try testing.expectEqual(@as(usize, 0), missing);
}

test "conflicts: two peers fill the same empty session slot; both clips kept, same slot owner on both, undo frees it" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try tk.demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Loops") } }, "ana")).created;
    const sc = (try a.apply(.{ .add_scene = .{ .name = Name.from("Verse") } }, "ana")).created;
    try sync(gpa, a, b);
    const ca = (try a.apply(.{ .add_session_clip = .{ .track = t, .scene = sc, .length = 705_600, .media = 1 } }, "ana")).created;
    const cb = (try b.apply(.{ .add_session_clip = .{ .track = t, .scene = sc, .length = 705_600 * 2, .media = 2 } }, "ben")).created;
    try sync(gpa, a, b);
    try expectSame(gpa, a, b);
    _ = try a.refresh();
    _ = try b.refresh();
    const owner = P.session.slotClipId(&a.cur, 0, sc);
    try testing.expect(owner == ca or owner == cb);
    try testing.expectEqual(owner, P.session.slotClipId(&b.cur, 0, sc));
    try testing.expectEqual(@as(usize, 2), collab.slotOccupants(&a.cur, 0, sc));
    // the hidden one's author undoes: the slot has one clip again on both peers
    const loser_user: []const u8 = if (owner == ca) "ben" else "ana";
    const loser_s = if (owner == ca) b else a;
    try testing.expect(try loser_s.undo(loser_user));
    try sync(gpa, a, b);
    _ = try a.refresh();
    try testing.expectEqual(@as(usize, 1), collab.slotOccupants(&a.cur, 0, sc));
    try testing.expectEqual(owner, P.session.slotClipId(&a.cur, 0, sc));
    try expectSame(gpa, a, b);
}

test "conflicts: concurrent automation writes over one range and note edits on one chord converge" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try tk.demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } }, "ana")).created;
    const lane = (try a.apply(.{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = t, .param = 0 } } }, "ana")).created;
    const mc = (try a.apply(.{ .add_midi_clip = .{ .track = t, .start = 0, .length = 4 * 705_600 } }, "ana")).created;
    var notes: [3]core.Id = undefined;
    for (&notes, [_]u8{ 60, 63, 67 }) |*n, key| n.* = (try a.apply(.{ .add_note = .{ .clip = mc, .tick = 0, .length = 705_600, .key = key, .velocity = 0.8 } }, "ana")).created;
    try sync(gpa, a, b);

    // both draw over bar 1..2 of the same lane (pencil replaces the range locally)
    const pa = [_]P.auto_takes.NewAutoPoint{ .{ .tick = 0, .value = 0.1 }, .{ .tick = 705_600, .value = 0.9 } };
    const pb = [_]P.auto_takes.NewAutoPoint{ .{ .tick = 352_800, .value = 0.5 }, .{ .tick = 1_058_400, .value = 0.2 } };
    _ = try a.apply(.{ .add_auto_points = .{ .lane = lane, .points = &pa, .replace_from = 0, .replace_to = 2 * 705_600 } }, "ana");
    _ = try b.apply(.{ .add_auto_points = .{ .lane = lane, .points = &pb, .replace_from = 0, .replace_to = 2 * 705_600 } }, "ben");
    // ana glues/edits the chord while ben strums and mutes it
    const ea = [_]P.NoteEdit{.{ .note = notes[0], .tick = 0, .length = 2 * 705_600, .key = 61, .velocity = 1.0 }};
    _ = try a.apply(.{ .edit_notes = .{ .edits = &ea } }, "ana");
    _ = try b.apply(.{ .strum_notes = .{ .notes = &notes, .step = 22_050, .down = true } }, "ben");
    _ = try b.apply(.{ .set_notes_mute = .{ .notes = notes[1..], .on = true } }, "ben");
    try sync(gpa, a, b);
    try expectSame(gpa, a, b);
    _ = try a.refresh();
    // the drawn range keeps both writers' points (R6 P4: two people recording one lane keep both)
    const tr = a.cur.tracks.items[0];
    var in_lane: usize = 0;
    for (tr.auto_points.items) |pt| in_lane += @intFromBool(pt.lane == lane);
    try testing.expectEqual(@as(usize, 4), in_lane);
    try testing.expectEqual(@as(usize, 3), tr.notes.items.len);
}

// ---------------------------------------------------------------- offline queue, reconnect, media resume (iroh)

const Pair = struct { a: *Session, b: *Session };

fn linkUp(s: *Session) bool {
    return s.link().state == .up and s.peerCount() > 0;
}
fn linkDown(s: *Session) bool {
    return s.link().state == .reconnecting;
}
fn hostSeesNone(s: *Session) bool {
    return s.peerCount() == 0;
}

test "offline queue + reconnect: edits made while a link is down arrive when it comes back (both directions)" {
    const gpa = testing.allocator;
    var da: [64]u8 = undefined;
    const a = try Session.createWith(gpa, tk.tmpDir(&da), .{ .user_id = "ana", .name = "Ana" }, .{ .network = .local });
    defer a.close();
    var p = try tk.demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Vox") } }, "ana")).created;
    const ticket = try a.shareTicket(gpa);
    defer gpa.free(ticket);
    var dbb: [64]u8 = undefined;
    const b = try Session.joinWith(gpa, tk.tmpDir(&dbb), .{ .user_id = "ben", .name = "Ben" }, ticket, .{ .network = .local });
    defer b.close();
    try waitFor("guest link up", b, linkUp, 5000);
    try testing.expectEqual(@as(u64, 0), a.link().reconnects);
    try testing.expect(a.link().state == .none); // host

    // 1. guest works offline
    b.setOffline(true);
    try testing.expect(b.link().state == .offline);
    try waitFor("host sees the guest leave", a, hostSeesNone, 5000);
    _ = try b.apply(.{ .set_track_gain = .{ .track = t, .db = -4 } }, "ben");
    _ = try b.apply(.{ .rename_track = .{ .track = t, .name = Name.from("Lead vox") } }, "ben");
    _ = try b.postChat("edited on the train");
    try testing.expect(b.link().pending > 0);
    _ = try a.apply(.{ .set_track_pan = .{ .track = t, .pan = 0.3 } }, "ana");
    ffi.c3d_sleep_ms(300); // nothing leaks while offline
    _ = try a.refresh();
    try testing.expectEqualStrings("Vox", a.cur.tracks.items[0].name.slice());
    b.setOffline(false);
    try waitFor("guest reconnects", b, linkUp, 10_000);
    try tk.waitConverged(gpa, a, b);
    _ = try a.refresh();
    try testing.expectEqualStrings("Lead vox", a.cur.tracks.items[0].name.slice());
    try testing.expectEqual(@as(f32, 0.3), a.cur.tracks.items[0].pan);
    try testing.expect(b.link().reconnects >= 1);
    var i: usize = 0;
    while (b.link().pending != 0 and i < 400) : (i += 1) ffi.c3d_sleep_ms(5);
    try testing.expectEqual(@as(u64, 0), b.link().pending);
    {
        var x = try a.extra(gpa);
        defer x.deinit();
        try testing.expectEqual(@as(usize, 1), x.chat.len);
    }

    // 2. the host drops: the guest shows "reconnecting" and redials by itself
    const rc0 = b.link().reconnects;
    a.setOffline(true);
    try waitFor("guest notices the drop", b, linkDown, 10_000);
    _ = try b.apply(.{ .set_track_mute = .{ .track = t, .on = true } }, "ben");
    _ = try a.apply(.{ .set_track_solo = .{ .track = t, .on = true } }, "ana");
    a.setOffline(false);
    try waitFor("guest redials the host", b, linkUp, 20_000);
    try tk.waitConverged(gpa, a, b);
    _ = try a.refresh();
    try testing.expect(a.cur.tracks.items[0].mute and a.cur.tracks.items[0].solo);
    try testing.expect(b.link().reconnects > rc0);
    try testing.expectEqual(@as(u64, 0), a.rejectedCount() + b.rejectedCount());
}

const MediaWait = struct { s: *Session, id: core.MediaId };
fn fetchMoving(ctx: MediaWait) bool {
    const st = ctx.s.mediaStatus(ctx.id);
    return st.state == .local or (st.state == .fetching and st.done > 0);
}

test "media: a transfer cut mid-way keeps its verified bytes, shows waiting state, and resumes after reconnect" {
    const gpa = testing.allocator;
    var da: [64]u8 = undefined;
    const dir_a = tk.tmpDir(&da);
    const media_dir = try std.fmt.allocPrintSentinel(gpa, "{s}/media", .{dir_a}, 0);
    defer gpa.free(media_dir);
    _ = std.c.mkdir(media_dir, 0o755);
    const size: usize = 192 << 20; // big enough that loopback cannot finish before we cut it
    const audio = try gpa.alloc(u8, size);
    defer gpa.free(audio);
    var x: u32 = 1;
    for (audio) |*c| {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        c.* = @truncate(x >> 24);
    }
    const fpath = try std.fmt.allocPrintSentinel(gpa, "{s}/media/long-take.wav", .{dir_a}, 0);
    defer gpa.free(fpath);
    tk.writeFile(fpath, audio);

    const a = try Session.createWith(gpa, dir_a, .{ .user_id = "ana", .name = "Ana" }, .{ .network = .local });
    defer a.close();
    var p = try tk.demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const mid = try a.addMedia("media/long-take.wav", 48_000, 2, size / 6);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Take") } }, "ana")).created;
    _ = try a.apply(.{ .add_clip = .{ .track = t, .media = mid, .start = 0, .length = 705_600 } }, "ana");
    const ticket = try a.shareTicket(gpa);
    defer gpa.free(ticket);
    var dbb: [64]u8 = undefined;
    const dir_b = tk.tmpDir(&dbb);
    const b = try Session.joinWith(gpa, dir_b, .{ .user_id = "ben", .name = "Ben" }, ticket, .{ .network = .local });
    defer b.close();

    _ = try b.poll(); // starts the fetch
    try waitFor("transfer under way", MediaWait{ .s = b, .id = mid }, fetchMoving, 20_000);
    a.setOffline(true); // the network drops mid-transfer
    var cut: collab.MediaStatus = undefined;
    var i: usize = 0;
    while (i < 4000) : (i += 1) {
        _ = try b.poll();
        cut = b.mediaStatus(mid);
        if (cut.state != .fetching) break;
        ffi.c3d_sleep_ms(5);
    }
    if (cut.state == .local) {
        std.debug.print("media resume test: transfer finished before the cut ({d} MB); resume not exercised\n", .{size >> 20});
        return;
    }
    try testing.expect(cut.state == .failed or cut.state == .missing);
    try testing.expect(cut.done > 0 and cut.done < size); // verified bytes kept on disk
    try testing.expectEqual(@as(u64, size), cut.total);
    const kept = cut.done;

    a.setOffline(false);
    try waitFor("guest reconnects", b, linkUp, 20_000);
    var first_fetching: ?u64 = null;
    i = 0;
    while (i < 12_000) : (i += 1) {
        _ = try b.poll();
        const st = b.mediaStatus(mid);
        if (st.state == .fetching and first_fetching == null and st.done > 0) first_fetching = st.done;
        if (st.state == .local) break;
        ffi.c3d_sleep_ms(5);
    }
    try testing.expectEqual(collab.MediaState.local, b.mediaStatus(mid).state);
    // progress continued from the kept bytes instead of starting over
    if (first_fetching) |f| try testing.expect(f >= kept);
    const bpath = try std.fmt.allocPrintSentinel(gpa, "{s}/media/long-take.wav", .{dir_b}, 0);
    defer gpa.free(bpath);
    const got = try tk.readFile(gpa, bpath, size + 1);
    defer gpa.free(got);
    try testing.expect(std.mem.eql(u8, audio, got));
}
