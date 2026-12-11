//! R27 H4 tests: compare two nodes, three-way merge (automatic changes, conflicts, choosing
//! ours / theirs per conflict), cherry-pick (one action, a segment), undo / redo of each, entity
//! ids both branches created, merging the same branch twice.
const std = @import("std");
const core = @import("../root.zig");
const hist = @import("root.zig");
const tree_mod = @import("tree.zig");
const M = @import("merge.zig");
const P = core.project;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const History = hist.History;

fn canon(gpa: Allocator, p: *const P.Project) ![]u8 {
    return core.schema.canonical(gpa, p);
}

fn expectState(gpa: Allocator, h: *History, node: u32, p: *const P.Project) !void {
    var q = try h.projectAt(node);
    defer q.deinit(gpa);
    const a = try canon(gpa, &q);
    defer gpa.free(a);
    const b = try canon(gpa, p);
    defer gpa.free(b);
    try testing.expectEqualStrings(a, b);
}

const F = struct {
    p: P.Project = .{},
    h: History = .{},
    media: core.MediaId = 0,
    bass: core.Id = 0,
    drums: core.Id = 0,
    clip: core.Id = 0,

    /// Two tracks ("Bass", "Drums"), one clip on Bass: the common start of both branches.
    fn init(gpa: Allocator) !F {
        var f: F = .{};
        f.media = try f.p.addMedia(gpa, "media/a.wav", 48_000, 2, 480_000);
        f.bass = (try f.do(gpa, .{ .add_track = .{ .name = P.Name.from("Bass") } })).created;
        f.drums = (try f.do(gpa, .{ .add_track = .{ .name = P.Name.from("Drums") } })).created;
        f.clip = (try f.do(gpa, .{ .add_clip = .{ .track = f.bass, .media = f.media, .start = 0, .length = 705_600, .name = P.Name.from("Verse") } })).created;
        return f;
    }
    fn deinit(f: *F, gpa: Allocator) void {
        f.p.deinit(gpa);
        f.h.deinit(gpa);
    }
    fn do(f: *F, gpa: Allocator, cmd: P.Command) !P.Applied {
        return f.h.do(gpa, &f.p, cmd, 0);
    }
    fn head(f: *const F) u32 {
        return f.h.headNode();
    }
    fn track(f: *const F, id: core.Id) *const P.Track {
        return &f.p.tracks.items[f.p.trackIndex(id).?];
    }
    fn clipOf(f: *const F, id: core.Id) ?*const P.Clip {
        for (f.p.tracks.items) |*t| for (t.clips.items) |*c| if (c.id == id) return c;
        return null;
    }
    /// A branch "Idea" from `at` (made current; the next edits grow it).
    fn fork(f: *F, gpa: Allocator, at: u32, name: []const u8) !u32 {
        const b = try f.h.forkAt(gpa, &f.p, at, name);
        f.h.clearPanelUndo(gpa);
        return b;
    }
    fn toBranch(f: *F, gpa: Allocator, b: u32) !void {
        try f.h.switchBranch(gpa, &f.p, b);
        f.h.clearPanelUndo(gpa);
    }
};

test "history H4 compare: added / removed / changed tracks, clips, devices, automation, with clip boxes" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit(gpa);
    const a = f.head();
    _ = try f.do(gpa, .{ .set_clip_gain = .{ .clip = f.clip, .db = -6 } });
    _ = try f.do(gpa, .{ .move_clip = .{ .clip = f.clip, .track = f.bass, .start = 705_600 } });
    _ = try f.do(gpa, .{ .add_device = .{ .track = f.bass, .kind = .eq } });
    const lane = (try f.do(gpa, .{ .add_auto_lane = .{ .track = f.bass, .addr = .{ .owner = f.bass, .param = 0 } } })).created;
    _ = try f.do(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 0.5 } });
    const keys = (try f.do(gpa, .{ .add_track = .{ .name = P.Name.from("Keys") } })).created;
    _ = try f.do(gpa, .{ .remove_track = .{ .track = f.drums } });
    const b = f.head();

    var d = try f.h.compare(gpa, &f.p, a, b);
    defer d.deinit();
    const C = M.Cat;
    const X = M.Change;
    try testing.expectEqual(@as(u32, 1), d.counts[@intFromEnum(C.track)][@intFromEnum(X.added)]);
    try testing.expectEqual(@as(u32, 1), d.counts[@intFromEnum(C.track)][@intFromEnum(X.removed)]);
    try testing.expectEqual(@as(u32, 1), d.counts[@intFromEnum(C.clip)][@intFromEnum(X.changed)]);
    try testing.expectEqual(@as(u32, 1), d.counts[@intFromEnum(C.device)][@intFromEnum(X.added)]);
    try testing.expect(d.counts[@intFromEnum(C.automation)][@intFromEnum(X.added)] >= 2);
    // the clip: moved, its gain changed (the detail says so)
    var found = false;
    for (d.items) |it| if (it.cat == .clip) {
        found = true;
        try testing.expect(std.mem.indexOf(u8, it.label, "Verse") != null);
        try testing.expect(std.mem.indexOf(u8, it.detail, "gain db 0 → -6") != null);
        try testing.expect(std.mem.indexOf(u8, it.detail, "start 0 → 705600") != null);
    };
    try testing.expect(found);
    try testing.expectEqual(@as(usize, 1), d.boxes.len);
    try testing.expectEqual(@as(i64, 0), d.boxes[0].a_start);
    try testing.expectEqual(@as(i64, 705_600), d.boxes[0].b_start);
    try testing.expectEqual(@as(i64, 1_411_200), d.end_tick);
    // rows: B's tracks, then the removed one
    try testing.expectEqual(@as(usize, 3), d.rows.len);
    try testing.expectEqualStrings("Drums", d.rows[2].name);
    try testing.expectEqual(M.Change.removed, d.rows[2].change.?);
    for (d.rows) |r| if (r.id == keys) try testing.expectEqual(M.Change.added, r.change.?);
    // comparing a node with itself: nothing
    var same = try f.h.compare(gpa, &f.p, b, b);
    defer same.deinit();
    try testing.expectEqual(@as(usize, 0), same.total());
    // the project and head did not move
    try testing.expectEqual(b, f.head());
}

test "history H4 merge: non-conflicting changes apply, conflicts listed, ours by default, one undo step, two parents" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit(gpa);
    const base = f.head();
    // main: Bass gain −6, clip gain −3
    _ = try f.do(gpa, .{ .set_track_gain = .{ .track = f.bass, .db = -6 } });
    _ = try f.do(gpa, .{ .set_clip_gain = .{ .clip = f.clip, .db = -3 } });
    const main_tip = f.head();
    // fork "Idea" from base: Bass gain −2 (conflict), rename Drums (theirs only), clip gain −9 (conflict), add EQ
    const idea = try f.fork(gpa, base, "Idea");
    _ = try f.do(gpa, .{ .set_track_gain = .{ .track = f.bass, .db = -2 } });
    _ = try f.do(gpa, .{ .rename_track = .{ .track = f.drums, .name = P.Name.from("Perc") } });
    _ = try f.do(gpa, .{ .set_clip_gain = .{ .clip = f.clip, .db = -9 } });
    _ = try f.do(gpa, .{ .add_device = .{ .track = f.drums, .kind = .eq } });
    const idea_tip = f.head();
    try f.toBranch(gpa, 0);
    try testing.expectEqual(main_tip, f.head());

    var pl = try f.h.mergePlan(gpa, &f.p, idea_tip);
    defer pl.deinit();
    try testing.expectEqual(base, pl.base);
    try testing.expectEqual(@as(usize, 2), pl.conflicts.len);
    for (pl.conflicts) |c| try testing.expectEqual(M.ConflictKind.field, c.kind);
    // sorted by entity: the clip first, then the track
    try testing.expect(std.mem.indexOf(u8, pl.conflicts[0].label, "Clip \"Verse\" on \"Bass\" · gain db") != null);
    try testing.expectEqualStrings("-3", pl.conflicts[0].ours);
    try testing.expectEqualStrings("-9", pl.conflicts[0].theirs);
    try testing.expectEqualStrings("0", pl.conflicts[0].base);
    try testing.expect(std.mem.indexOf(u8, pl.conflicts[1].label, "Track \"Bass\"") != null);
    try testing.expect(pl.auto_count >= 2);

    // apply: ours for both conflicts (default)
    const before = try canon(gpa, &f.p);
    defer gpa.free(before);
    const undo_n = f.h.undo_stack.items.len;
    const m = try f.h.applyPlan(gpa, &f.p, &pl, &.{});
    const t = f.h.tree.?;
    try testing.expectEqual(main_tip, t.nodes.items[m].parent);
    try testing.expectEqual(idea_tip, t.nodes.items[m].merge);
    try testing.expectEqual(undo_n + 1, f.h.undo_stack.items.len);
    try testing.expectEqualStrings("Perc", f.track(f.drums).name.slice());
    try testing.expectEqual(@as(usize, 1), f.track(f.drums).devices.items.len);
    try testing.expectEqual(@as(f32, -6), f.track(f.bass).gain_db);
    try testing.expectEqual(@as(f32, -3), f.clipOf(f.clip).?.gain_db);
    try expectState(gpa, &f.h, m, &f.p);
    // the main branch grew; the graph shows the merge
    try testing.expectEqual(m, f.h.meta.branches.items[0].tip);
    try testing.expectEqual(idea, @as(u32, 1));
    // ⌘Z undoes the whole merge
    try testing.expect(try f.h.undo(gpa, &f.p));
    const after_undo = try canon(gpa, &f.p);
    defer gpa.free(after_undo);
    try testing.expectEqualStrings(before, after_undo);
    try testing.expectEqualStrings("Drums", f.track(f.drums).name.slice());
    // ⇧⌘Z brings it back
    try testing.expect(try f.h.redo(gpa, &f.p));
    try testing.expectEqual(m, f.head());
    try testing.expectEqualStrings("Perc", f.track(f.drums).name.slice());
    // the merged branch counts as merged: nothing more to bring over
    try testing.expectError(error.AlreadyMerged, f.h.mergePlan(gpa, &f.p, idea_tip));
}

test "history H4 merge: choosing theirs per conflict; entity removed on one side and edited on the other" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit(gpa);
    const base = f.head();
    _ = try f.do(gpa, .{ .set_track_gain = .{ .track = f.bass, .db = -6 } });
    _ = try f.do(gpa, .{ .set_clip_gain = .{ .clip = f.clip, .db = -3 } });
    _ = try f.fork(gpa, base, "Idea");
    _ = try f.do(gpa, .{ .set_track_gain = .{ .track = f.bass, .db = -2 } });
    _ = try f.do(gpa, .{ .remove_clip = .{ .clip = f.clip } });
    const tip = f.head();
    try f.toBranch(gpa, 0);
    var pl = try f.h.mergePlan(gpa, &f.p, tip);
    defer pl.deinit();
    try testing.expectEqual(@as(usize, 2), pl.conflicts.len);
    var ent: ?usize = null;
    var fld: ?usize = null;
    for (pl.conflicts, 0..) |c, i| switch (c.kind) {
        .entity => ent = i,
        .field => fld = i,
        .list => {},
    };
    try testing.expectEqualStrings("edited", pl.conflicts[ent.?].ours);
    try testing.expectEqualStrings("removed", pl.conflicts[ent.?].theirs);
    // theirs for the track gain, ours (keep the clip) for the removal
    var choice = [_]bool{ false, false };
    choice[fld.?] = true;
    _ = try f.h.applyPlan(gpa, &f.p, &pl, &choice);
    try testing.expectEqual(@as(f32, -2), f.track(f.bass).gain_db);
    try testing.expect(f.clipOf(f.clip) != null);
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(@as(f32, -6), f.track(f.bass).gain_db);
    // again, theirs for both: the clip goes
    var pl2 = try f.h.mergePlan(gpa, &f.p, tip);
    defer pl2.deinit();
    const all = [_]bool{ true, true };
    _ = try f.h.applyPlan(gpa, &f.p, &pl2, &all);
    try testing.expect(f.clipOf(f.clip) == null);
    try testing.expectEqual(@as(f32, -2), f.track(f.bass).gain_db);
}

test "history H4 merge: entities both branches created get distinct ids; order lists merge; merging twice" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit(gpa);
    const base = f.head();
    const mine = (try f.do(gpa, .{ .add_clip = .{ .track = f.bass, .media = f.media, .start = 705_600, .length = 705_600, .name = P.Name.from("Mine") } })).created;
    const keys = (try f.do(gpa, .{ .add_track = .{ .name = P.Name.from("Keys") } })).created;
    _ = try f.fork(gpa, base, "Idea");
    const theirs_clip = (try f.do(gpa, .{ .add_clip = .{ .track = f.bass, .media = f.media, .start = 1_411_200, .length = 705_600, .name = P.Name.from("Theirs") } })).created;
    const pads = (try f.do(gpa, .{ .add_track = .{ .name = P.Name.from("Pads") } })).created;
    _ = try f.do(gpa, .{ .add_clip = .{ .track = pads, .media = f.media, .start = 0, .length = 705_600, .name = P.Name.from("Pad") } });
    try testing.expectEqual(mine, theirs_clip); // same counter: a collision without renumbering
    try testing.expectEqual(keys, pads);
    const tip1 = f.head();
    try f.toBranch(gpa, 0);
    {
        // compare pairs entities as the merge would: same ids, different things → added + removed
        var d = try f.h.compare(gpa, &f.p, f.head(), tip1);
        defer d.deinit();
        try testing.expectEqual(@as(u32, 2), d.counts[@intFromEnum(M.Cat.clip)][@intFromEnum(M.Change.added)]);
        try testing.expectEqual(@as(u32, 1), d.counts[@intFromEnum(M.Cat.clip)][@intFromEnum(M.Change.removed)]);
        try testing.expectEqual(@as(u32, 0), d.counts[@intFromEnum(M.Cat.clip)][@intFromEnum(M.Change.changed)]);
        try testing.expectEqual(@as(u32, 1), d.counts[@intFromEnum(M.Cat.track)][@intFromEnum(M.Change.added)]);
        try testing.expectEqual(@as(u32, 1), d.counts[@intFromEnum(M.Cat.track)][@intFromEnum(M.Change.removed)]);
    }
    var pl = try f.h.mergePlan(gpa, &f.p, tip1);
    defer pl.deinit();
    try testing.expectEqual(@as(usize, 0), pl.conflicts.len);
    try testing.expect(pl.renumbered >= 3);
    const m1 = try f.h.applyPlan(gpa, &f.p, &pl, &.{});
    // both clips on Bass, four tracks, every id unique, the Pad clip on the Pads track
    try testing.expectEqual(@as(usize, 3), f.track(f.bass).clips.items.len);
    try testing.expectEqual(@as(usize, 4), f.p.tracks.items.len);
    // theirs' new track goes after its predecessor in theirs' order (Drums), ours' stays after it
    try testing.expectEqualStrings("Pads", f.p.tracks.items[2].name.slice());
    try testing.expectEqualStrings("Keys", f.p.tracks.items[3].name.slice());
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[2].clips.items.len);
    try testing.expectEqualStrings("Pad", f.p.tracks.items[2].clips.items[0].name.slice());
    var ids: std.AutoHashMapUnmanaged(core.Id, void) = .empty;
    defer ids.deinit(gpa);
    for (f.p.tracks.items) |*t| {
        try testing.expect(!ids.contains(t.id));
        try ids.put(gpa, t.id, {});
        for (t.clips.items) |c| {
            try testing.expect(!ids.contains(c.id));
            try ids.put(gpa, c.id, {});
        }
    }
    var ki = ids.keyIterator();
    while (ki.next()) |x| try testing.expect(x.* < f.p.next_id);
    try expectState(gpa, &f.h, m1, &f.p);
    // a new id after the merge does not collide either
    const after = (try f.do(gpa, .{ .add_track = .{ .name = P.Name.from("After") } })).created;
    try testing.expect(!ids.contains(after));

    // the branch goes on; merging it again starts from what was merged (no old conflicts)
    try f.toBranch(gpa, 1);
    _ = try f.do(gpa, .{ .set_track_gain = .{ .track = f.drums, .db = -12 } });
    const tip2 = f.head();
    try f.toBranch(gpa, 0);
    var pl2 = try f.h.mergePlan(gpa, &f.p, tip2);
    defer pl2.deinit();
    try testing.expectEqual(tip1, pl2.base);
    try testing.expectEqual(@as(usize, 0), pl2.conflicts.len);
    _ = try f.h.applyPlan(gpa, &f.p, &pl2, &.{});
    try testing.expectEqual(@as(f32, -12), f.track(f.drums).gain_db);
    try testing.expectEqual(@as(usize, 5), f.p.tracks.items.len);
}

test "history H4 cherry-pick: one action, a segment, conflicts, undo; picking what is already here" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit(gpa);
    const base = f.head();
    _ = try f.do(gpa, .{ .set_track_gain = .{ .track = f.bass, .db = -6 } });
    _ = try f.fork(gpa, base, "Idea");
    const s0 = f.head();
    _ = try f.do(gpa, .{ .rename_track = .{ .track = f.drums, .name = P.Name.from("Perc") } });
    const a1 = f.head();
    _ = try f.do(gpa, .{ .set_track_gain = .{ .track = f.bass, .db = -1 } });
    const a2 = f.head();
    _ = try f.do(gpa, .{ .add_device = .{ .track = f.drums, .kind = .eq } });
    const a3 = f.head();
    try f.toBranch(gpa, 0);
    const main_tip = f.head();

    // one action (a3: the EQ) — nothing else of the branch comes along
    const before = try canon(gpa, &f.p);
    defer gpa.free(before);
    const r = try f.h.pick(gpa, &f.p, f.h.parentOf(a3), a3, &.{});
    try testing.expectEqual(@as(usize, 0), r.conflicts);
    try testing.expectEqual(@as(usize, 1), f.track(f.drums).devices.items.len);
    try testing.expectEqualStrings("Drums", f.track(f.drums).name.slice());
    try testing.expectEqual(@as(f32, -6), f.track(f.bass).gain_db);
    const t = f.h.tree.?;
    try testing.expectEqual(main_tip, t.nodes.items[r.node].parent);
    try testing.expectEqual(hist.nil, t.nodes.items[r.node].merge); // an ordinary step
    try testing.expect(try f.h.undo(gpa, &f.p));
    const back = try canon(gpa, &f.p);
    defer gpa.free(back);
    try testing.expectEqualStrings(before, back);

    // the segment s0 → a2: the rename comes; the gain both changed is a conflict
    var pl = try f.h.pickPlan(gpa, &f.p, s0, a2);
    defer pl.deinit();
    try testing.expectEqual(@as(usize, 1), pl.conflicts.len);
    try testing.expectEqualStrings("-6", pl.conflicts[0].ours);
    try testing.expectEqualStrings("-1", pl.conflicts[0].theirs);
    _ = try f.h.applyPlan(gpa, &f.p, &pl, &.{true});
    try testing.expectEqualStrings("Perc", f.track(f.drums).name.slice());
    try testing.expectEqual(@as(f32, -1), f.track(f.bass).gain_db);
    try testing.expectEqual(@as(usize, 0), f.track(f.drums).devices.items.len);
    // picking the same again: nothing to apply
    try testing.expectError(error.NothingToApply, f.h.pick(gpa, &f.p, s0, a1, &.{}));
    // a pick needs `from` before `to`
    try testing.expectError(error.BadValue, f.h.pickPlan(gpa, &f.p, a2, s0));
}

test "history H4: merge and pick nodes survive a persist round trip (two parents on disk)" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &pb);
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "{s}/Song.3daw/history", .{pb[0..n]});
    var f = try F.init(gpa);
    defer f.deinit(gpa);
    const base = f.head();
    _ = try f.do(gpa, .{ .set_track_gain = .{ .track = f.bass, .db = -6 } });
    _ = try f.fork(gpa, base, "Idea");
    _ = try f.do(gpa, .{ .rename_track = .{ .track = f.drums, .name = P.Name.from("Perc") } });
    const tip = f.head();
    try f.toBranch(gpa, 0);
    const r = try f.h.mergeNode(gpa, &f.p, tip, &.{});
    {
        var s = try hist.persist.Sync.init(gpa, dir);
        defer s.deinit();
        try s.flushNow(&f.h, true);
    }
    var l = try hist.persist.load(gpa, dir);
    defer l.deinit(gpa);
    var h2: History = .{};
    defer h2.deinit(gpa);
    var p2 = try h2.adoptLoaded(gpa, &l, .head);
    defer p2.deinit(gpa);
    try testing.expectEqual(r.node, h2.headNode());
    try testing.expectEqual(tip, h2.tree.?.nodes.items[r.node].merge);
    const x = try canon(gpa, &p2);
    defer gpa.free(x);
    const y = try canon(gpa, &f.p);
    defer gpa.free(y);
    try testing.expectEqualStrings(y, x);
    // undo after reopening = the state before the merge
    try testing.expect(try h2.undo(gpa, &p2));
    try testing.expectEqualStrings("Drums", p2.tracks.items[p2.trackIndex(f.drums).?].name.slice());
}
