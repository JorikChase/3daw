//! R27 H1/H2 tests: the DAG History against the snapshot History it replaced (same states,
//! same stacks, every step), persistence round trips, torn writes, refs loss, tiers.
const std = @import("std");
const core = @import("../root.zig");
const hist = @import("root.zig");
const persist = @import("persist.zig");
const tree_mod = @import("tree.zig");
const P = core.project;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const History = hist.History;
const Hash = tree_mod.Hash;

/// The snapshot History as it was before R27 (whole-Project clones), as the reference.
const RefHistory = struct {
    undo_stack: std.ArrayList(P.Project) = .empty,
    redo_stack: std.ArrayList(P.Project) = .empty,
    last_key: u64 = 0,

    fn deinit(h: *RefHistory, gpa: Allocator) void {
        for (h.undo_stack.items) |*s| s.deinit(gpa);
        for (h.redo_stack.items) |*s| s.deinit(gpa);
        h.undo_stack.deinit(gpa);
        h.redo_stack.deinit(gpa);
    }
    fn do(h: *RefHistory, gpa: Allocator, p: *P.Project, cmd: P.Command, coalesce: u64) !P.Applied {
        const merge = coalesce != 0 and coalesce == h.last_key and h.undo_stack.items.len > 0;
        var before: ?P.Project = if (merge) null else try p.clone(gpa);
        errdefer if (before) |*b| b.deinit(gpa);
        const r = try p.apply(gpa, cmd);
        if (before) |b| {
            try h.undo_stack.append(gpa, b);
            before = null;
        }
        for (h.redo_stack.items) |*s| s.deinit(gpa);
        h.redo_stack.clearRetainingCapacity();
        h.last_key = coalesce;
        return r;
    }
    fn undo(h: *RefHistory, gpa: Allocator, p: *P.Project) !bool {
        var prev = h.undo_stack.pop() orelse return false;
        errdefer prev.deinit(gpa);
        try h.redo_stack.append(gpa, p.*);
        p.* = prev;
        h.last_key = 0;
        return true;
    }
    fn redo(h: *RefHistory, gpa: Allocator, p: *P.Project) !bool {
        var next = h.redo_stack.pop() orelse return false;
        errdefer next.deinit(gpa);
        try h.undo_stack.append(gpa, p.*);
        p.* = next;
        h.last_key = 0;
        return true;
    }
};

fn canon(gpa: Allocator, p: *const P.Project) !Hash {
    return tree_mod.canonHash(gpa, p);
}

fn expectSame(gpa: Allocator, a: *const P.Project, b: *const P.Project) !void {
    const x = try core.schema.canonical(gpa, a);
    defer gpa.free(x);
    const y = try core.schema.canonical(gpa, b);
    defer gpa.free(y);
    try testing.expectEqualStrings(x, y);
    try testing.expectEqual(a.next_id, b.next_id);
}

/// A random edit on `p` (valid most of the time; a failing command changes nothing).
fn randomCmd(rng: std.Random, p: *const P.Project, media: core.MediaId) P.Command {
    const nt = p.tracks.items.len;
    const pick = rng.uintLessThan(u32, 10);
    if (nt == 0 or pick == 0) return .{ .add_track = .{ .name = P.Name.from("T") } };
    const t = &p.tracks.items[rng.uintLessThan(usize, nt)];
    return switch (pick) {
        1, 2 => .{ .add_clip = .{ .track = t.id, .media = media, .start = @as(i64, rng.uintLessThan(u32, 64)) * 176_400, .length = 705_600 } },
        3 => if (t.clips.items.len > 0) .{ .set_clip_gain = .{ .clip = t.clips.items[rng.uintLessThan(usize, t.clips.items.len)].id, .db = -@as(f32, @floatFromInt(rng.uintLessThan(u32, 24))) } } else .{ .set_tempo = .{ .bpm = 100 } },
        4 => if (t.clips.items.len > 0) .{ .remove_clip = .{ .clip = t.clips.items[rng.uintLessThan(usize, t.clips.items.len)].id } } else .{ .add_track = .{ .name = P.Name.from("U") } },
        5 => .{ .set_tempo = .{ .bpm = 60 + @as(f64, @floatFromInt(rng.uintLessThan(u32, 120))) } },
        6 => if (t.clips.items.len > 0) .{ .move_clip = .{ .clip = t.clips.items[rng.uintLessThan(usize, t.clips.items.len)].id, .track = p.tracks.items[rng.uintLessThan(usize, nt)].id, .start = @as(i64, rng.uintLessThan(u32, 64)) * 176_400 } } else .{ .set_tempo = .{ .bpm = 90 } },
        7 => if (nt > 2) .{ .remove_track = .{ .track = t.id } } else .{ .add_track = .{ .name = P.Name.from("V") } },
        8 => .{ .rename_track = .{ .track = t.id, .name = P.Name.from(if (rng.boolean()) "x" else "y") } },
        else => .{ .add_device = .{ .track = t.id, .kind = .eq } },
    };
}

test "history: the DAG History matches the snapshot History step for step (do, coalesce, undo, redo, outside changes)" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x27_27);
    const rng = prng.random();
    var a: P.Project = .{};
    defer a.deinit(gpa);
    var b: P.Project = .{};
    defer b.deinit(gpa);
    const ma = try a.addMedia(gpa, "media/a.wav", 48_000, 2, 480_000);
    _ = try b.addMedia(gpa, "media/a.wav", 48_000, 2, 480_000);
    var ref: RefHistory = .{};
    defer ref.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    var modes: [4]usize = @splat(0);
    for (0..600) |i| {
        const r = rng.uintLessThan(u32, 100);
        if (r < 55) {
            const cmd = randomCmd(rng, &a, ma);
            const key: u64 = if (rng.uintLessThan(u32, 4) == 0) 7 else 0;
            const ra = ref.do(gpa, &a, cmd, key);
            const rb = h.do(gpa, &b, cmd, key);
            if (ra) |x| try testing.expectEqual(x, try rb) else |e| try testing.expectError(e, rb);
        } else if (r < 78) {
            try testing.expectEqual(try ref.undo(gpa, &a), try h.undo(gpa, &b));
            modes[@intFromEnum(h.last_mode)] += 1;
        } else if (r < 96) {
            try testing.expectEqual(try ref.redo(gpa, &a), try h.redo(gpa, &b));
        } else {
            // a change outside History (like io registering media): both Projects get it
            var buf: [32]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "media/x{d}.wav", .{i}) catch unreachable;
            _ = try a.addMedia(gpa, path, 48_000, 2, 1000);
            _ = try b.addMedia(gpa, path, 48_000, 2, 1000);
        }
        try expectSame(gpa, &a, &b);
        try testing.expectEqual(ref.undo_stack.items.len, h.undo_stack.items.len);
        try testing.expectEqual(ref.redo_stack.items.len, h.redo_stack.items.len);
    }
    // the cheap paths were exercised (every one verified against a full rebuild in Debug)
    try testing.expect(modes[@intFromEnum(hist.doc.Mode.overlay)] > 0);
    try testing.expect(modes[@intFromEnum(hist.doc.Mode.tracks)] > 0);
    // every undo-stack entry still holds its snapshot's state
    for (h.undo_stack.items, ref.undo_stack.items) |node, *want| {
        var got = try h.projectAt(node);
        defer got.deinit(gpa);
        try expectSame(gpa, want, &got);
    }
}

fn tmpPath(tmp: *testing.TmpDir, buf: []u8, sub: []const u8) ![]const u8 {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &pb);
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ pb[0..n], sub });
}

const Fixture = struct {
    p: P.Project = .{},
    h: History = .{},
    states: std.ArrayList(Hash) = .empty,
    media: core.MediaId = 0,

    fn init(gpa: Allocator) !Fixture {
        var f: Fixture = .{};
        f.media = try f.p.addMedia(gpa, "media/a.wav", 48_000, 2, 480_000);
        return f;
    }
    fn deinit(f: *Fixture, gpa: Allocator) void {
        f.p.deinit(gpa);
        f.h.deinit(gpa);
        f.states.deinit(gpa);
    }
    /// `n` steps on two tracks; `states[i]` = the state after step i (states[0] = before).
    fn steps(f: *Fixture, gpa: Allocator, n: usize) !void {
        if (f.states.items.len == 0) try f.states.append(gpa, try canon(gpa, &f.p));
        for (0..n) |k| {
            const i = f.states.items.len;
            const cmd: P.Command = if (f.p.tracks.items.len < 2) .{ .add_track = .{ .name = P.Name.from("T") } } else switch (i % 4) {
                0 => .{ .add_clip = .{ .track = f.p.tracks.items[i % 2].id, .media = f.media, .start = @as(i64, @intCast(i)) * 705_600, .length = 705_600 } },
                1 => .{ .set_tempo = .{ .bpm = 60 + @as(f64, @floatFromInt(i % 100)) } },
                2 => .{ .rename_track = .{ .track = f.p.tracks.items[0].id, .name = P.Name.from(if (k % 2 == 0) "a" else "b") } },
                else => .{ .set_track_gain = .{ .track = f.p.tracks.items[1].id, .db = -@as(f32, @floatFromInt(i % 30)) } },
            };
            _ = try f.h.do(gpa, &f.p, cmd, 0);
            try f.states.append(gpa, try canon(gpa, &f.p));
        }
    }
};

test "history persist: flush, reload at the head, every undo step comes back after reopening" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(&tmp, &db, "Song.3daw/history");
    var f = try Fixture.init(gpa);
    defer f.deinit(gpa);
    try f.steps(gpa, 40);
    // undo 5: the redo steps are on disk too
    for (0..5) |_| try testing.expect(try f.h.undo(gpa, &f.p));
    {
        var s = try persist.Sync.init(gpa, dir);
        defer s.deinit();
        try s.flushNow(&f.h, true);
        // a second flush with nothing new writes nothing
        try testing.expect(try s.collect(&f.h, true) == null);
        // two more steps: appended
        try f.steps(gpa, 0);
        try testing.expect(try f.h.redo(gpa, &f.p));
        try s.flushNow(&f.h, true);
    }
    var l = try persist.load(gpa, dir);
    defer l.deinit(gpa);
    try testing.expect(!l.refs_fallback);
    var h2: History = .{};
    defer h2.deinit(gpa);
    var p2 = try h2.adoptLoaded(gpa, &l, .head);
    defer p2.deinit(gpa);
    try expectSame(gpa, &f.p, &p2);
    try testing.expectEqual(f.h.undo_stack.items.len, h2.undo_stack.items.len);
    try testing.expectEqual(f.h.redo_stack.items.len, h2.redo_stack.items.len);
    // redo to the top, then undo every step, comparing with the recorded states
    while (try h2.redo(gpa, &p2)) {}
    var i = f.states.items.len - 1;
    try testing.expectEqual(f.states.items[i], try canon(gpa, &p2));
    while (try h2.undo(gpa, &p2)) {
        i -= 1;
        try testing.expectEqual(f.states.items[i], try canon(gpa, &p2));
    }
    try testing.expectEqual(@as(usize, 0), i);
}

test "history persist: a torn write at any byte loses at most the steps after the last complete record" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(&tmp, &db, "h");
    var f = try Fixture.init(gpa);
    defer f.deinit(gpa);
    try f.steps(gpa, 12);
    {
        var s = try persist.Sync.init(gpa, dir);
        defer s.deinit();
        try s.flushNow(&f.h, false);
        try f.steps(gpa, 6);
        try s.flushNow(&f.h, false);
    }
    const cwd = std.Io.Dir.cwd();
    const io = testing.io;
    var nb: [std.fs.max_path_bytes]u8 = undefined;
    const nodes_path = try std.fmt.bufPrint(&nb, "{s}/{s}", .{ dir, persist.nodes_name });
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const hot_path = try std.fmt.bufPrint(&hb, "{s}/{s}", .{ dir, persist.hot_name });
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const refs_path = try std.fmt.bufPrint(&rb, "{s}/{s}", .{ dir, persist.refs_name });
    const nodes_full = try cwd.readFileAlloc(io, nodes_path, gpa, .unlimited);
    defer gpa.free(nodes_full);
    const hot_full = try cwd.readFileAlloc(io, hot_path, gpa, .unlimited);
    defer gpa.free(hot_full);
    // refs gone (a crash before the first refs, or a lost refs file): every truncation of
    // nodes.log and of hot.pack still loads, at the newest complete node
    try cwd.deleteFile(io, refs_path);
    var cuts: usize = 0;
    var off: usize = persist_min_nodes;
    while (off <= nodes_full.len) : (off += 37) {
        try cwd.writeFile(io, .{ .sub_path = nodes_path, .data = nodes_full[0..off] });
        var l = try persist.load(gpa, dir);
        defer l.deinit(gpa);
        try testing.expect(l.refs_fallback);
        const head = l.refs.head;
        var h2: History = .{};
        defer h2.deinit(gpa);
        var p2 = try h2.adoptLoaded(gpa, &l, .head);
        defer p2.deinit(gpa);
        // linear history: node i = state i
        try testing.expectEqual(f.states.items[head], try canon(gpa, &p2));
        try testing.expectEqual(@as(usize, head), h2.undo_stack.items.len);
        try testing.expectEqual(@as(usize, off / tree_mod.Node.disk_size), @as(usize, head) + 1);
        cuts += 1;
    }
    try cwd.writeFile(io, .{ .sub_path = nodes_path, .data = nodes_full });
    var hoff: usize = hot_full.len;
    while (hoff > hot_full.len / 2) : (hoff -= 53) {
        try cwd.writeFile(io, .{ .sub_path = hot_path, .data = hot_full[0..hoff] });
        var l = try persist.load(gpa, dir);
        defer l.deinit(gpa);
        var h2: History = .{};
        defer h2.deinit(gpa);
        var p2 = try h2.adoptLoaded(gpa, &l, .head);
        defer p2.deinit(gpa);
        try testing.expectEqual(f.states.items[l.refs.head], try canon(gpa, &p2));
        // and the history keeps working after the torn tail: a new step, flushed and reloaded
        var s2 = try persist.Sync.init(gpa, dir);
        defer s2.deinit();
        try s2.adoptLoaded(h2.tree.?, &l);
        _ = try h2.do(gpa, &p2, .{ .set_tempo = .{ .bpm = 77 } }, 0);
        try s2.flushNow(&h2, false);
        var l2 = try persist.load(gpa, dir);
        defer l2.deinit(gpa);
        try testing.expect(!l2.refs_fallback);
        var h3: History = .{};
        defer h3.deinit(gpa);
        var p3 = try h3.adoptLoaded(gpa, &l2, .head);
        defer p3.deinit(gpa);
        try expectSame(gpa, &p2, &p3);
        try testing.expect(try h3.undo(gpa, &p3));
        try testing.expectEqual(f.states.items[l.refs.head], try canon(gpa, &p3));
        // put the original files back for the next cut
        try cwd.writeFile(io, .{ .sub_path = nodes_path, .data = nodes_full });
        try cwd.writeFile(io, .{ .sub_path = hot_path, .data = hot_full });
        cwd.deleteFile(io, refs_path) catch {};
        cuts += 1;
    }
    try testing.expect(cuts > 10);
}

const persist_min_nodes = tree_mod.Node.disk_size; // the root record

test "history persist: a corrupt refs file falls back to the newest node; the saved node reopens with its stacks" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(&tmp, &db, "h");
    var f = try Fixture.init(gpa);
    defer f.deinit(gpa);
    try f.steps(gpa, 10);
    try testing.expect(try f.h.undo(gpa, &f.p));
    try f.h.markSaved(gpa, &f.p);
    var saved = try f.p.clone(gpa);
    defer saved.deinit(gpa);
    try f.steps(gpa, 3); // unsaved edits after the save (a fork: the redo step stays inside)
    var s = try persist.Sync.init(gpa, dir);
    defer s.deinit();
    try s.flushNow(&f.h, false);
    {
        var l = try persist.load(gpa, dir);
        defer l.deinit(gpa);
        var h2: History = .{};
        defer h2.deinit(gpa);
        var p2 = try h2.adoptLoaded(gpa, &l, .saved);
        defer p2.deinit(gpa);
        try expectSame(gpa, &saved, &p2);
        try testing.expectEqual(@as(usize, 9), h2.undo_stack.items.len);
        try testing.expectEqual(@as(usize, 1), h2.redo_stack.items.len);
        try testing.expect(try h2.redo(gpa, &p2));
        try testing.expectEqual(f.states.items[10], try canon(gpa, &p2));
    }
    // flip one byte of refs.bin: fallback to the newest complete node
    const io = testing.io;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const refs_path = try std.fmt.bufPrint(&rb, "{s}/{s}", .{ dir, persist.refs_name });
    const refs = try std.Io.Dir.cwd().readFileAlloc(io, refs_path, gpa, .unlimited);
    defer gpa.free(refs);
    refs[6] ^= 0x55;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = refs_path, .data = refs });
    var l = try persist.load(gpa, dir);
    defer l.deinit(gpa);
    try testing.expect(l.refs_fallback);
    var h2: History = .{};
    defer h2.deinit(gpa);
    var p2 = try h2.adoptLoaded(gpa, &l, .head);
    defer p2.deinit(gpa);
    try expectSame(gpa, &f.p, &p2);
}

test "history tiers (D129): warm and cold segments on disk, reload, every node exact; sizes shrink per tier" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(&tmp, &db, "h");
    var f = try Fixture.init(gpa);
    defer f.deinit(gpa);
    try f.steps(gpa, 2);
    f.h.tree.?.ckpt_every = 8;
    f.h.tree.?.policy = .{ .hot_nodes = 24, .warm_nodes = 16, .cold_after = 64, .cold_merge = 2 };
    var s = try persist.Sync.init(gpa, dir);
    defer s.deinit();
    for (0..10) |_| {
        try f.steps(gpa, 16);
        try s.flushNow(&f.h, true);
    }
    const t = f.h.tree.?;
    var tiers: [3]usize = @splat(0);
    for (t.nodes.items) |n| tiers[@intFromEnum(t.store.tierOf(n.fwd).?)] += 1;
    try testing.expect(tiers[0] > 0 and tiers[1] > 0 and tiers[2] > 0);
    var l = persist.load(gpa, dir) catch |e| {
        std.debug.print("segs {d} nodes {d}\n", .{ t.store.segs.items.len, t.nodes.items.len });
        return e;
    };
    defer l.deinit(gpa);
    try testing.expectEqual(t.store.segs.items.len, l.tree.store.segs.items.len);
    try testing.expectEqual(@as(usize, 0), l.corrupt_segments);
    var h2: History = .{};
    defer h2.deinit(gpa);
    var p2 = try h2.adoptLoaded(gpa, &l, .head);
    defer p2.deinit(gpa);
    var order = [_]u32{ 0, 161, 5, 80, 33, 150, 1, 120, 47, 161 };
    for (&order) |i| {
        _ = try h2.tree.?.jump(i, &p2);
        try testing.expectEqual(f.states.items[i], try canon(gpa, &p2));
    }
}

test "history persist: steps written after the last refs (a crash between nodes.log and refs.bin) are recovered" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(&tmp, &db, "h");
    const io = testing.io;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const refs_path = try std.fmt.bufPrint(&rb, "{s}/{s}", .{ dir, persist.refs_name });
    var f = try Fixture.init(gpa);
    defer f.deinit(gpa);
    try f.steps(gpa, 6);
    for (0..2) |_| try testing.expect(try f.h.undo(gpa, &f.p)); // head 4, redo 5 and 6
    var s = try persist.Sync.init(gpa, dir);
    defer s.deinit();
    try s.flushNow(&f.h, false);
    const old_refs = try std.Io.Dir.cwd().readFileAlloc(io, refs_path, gpa, .unlimited);
    defer gpa.free(old_refs);
    // a new step from node 4 (a fork inside), then two more; their refs never reach the disk
    try f.steps(gpa, 3);
    try s.flushNow(&f.h, false);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = refs_path, .data = old_refs });
    var l = try persist.load(gpa, dir);
    defer l.deinit(gpa);
    try testing.expect(l.refs_newer and !l.refs_fallback);
    var h2: History = .{};
    defer h2.deinit(gpa);
    var p2 = try h2.adoptLoaded(gpa, &l, .head);
    defer p2.deinit(gpa);
    try expectSame(gpa, &f.p, &p2);
    try testing.expectEqual(f.h.undo_stack.items.len, h2.undo_stack.items.len);
    try testing.expectEqualSlices(u32, f.h.undo_stack.items, h2.undo_stack.items);
    try testing.expectEqual(@as(usize, 0), h2.redo_stack.items.len);
}

// ------------------------------------------------------------------ H3: the History panel model

test "history H3: jump anywhere, ⌘Z right after jumps back; stacks follow the jump" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa);
    defer f.deinit(gpa);
    try f.steps(gpa, 12);
    const head = f.h.headNode();
    try f.h.jumpTo(gpa, &f.p, 5);
    try testing.expectEqual(f.states.items[5], try canon(gpa, &f.p));
    try testing.expectEqual(@as(usize, 5), f.h.undo_stack.items.len);
    try testing.expectEqual(@as(usize, 7), f.h.redo_stack.items.len);
    // ⌘Z right after the jump: back where it was
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(head, f.h.headNode());
    try testing.expectEqual(f.states.items[12], try canon(gpa, &f.p));
    // ⇧⌘Z: the jump again
    try testing.expect(try f.h.redo(gpa, &f.p));
    try testing.expectEqual(@as(u32, 5), f.h.headNode());
    // a plain redo walks down the same line, an edit after the jump forks
    f.h.clearPanelUndo(gpa);
    try testing.expect(try f.h.redo(gpa, &f.p));
    try testing.expectEqual(f.states.items[6], try canon(gpa, &f.p));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(f.states.items[4], try canon(gpa, &f.p));
}

test "history H3: an edit after an undo keeps the undone steps as a side line; ⌥⌘Z travels in time order across lines" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa);
    defer f.deinit(gpa);
    try f.steps(gpa, 6);
    for (0..2) |_| _ = try f.h.undo(gpa, &f.p);
    _ = try f.h.do(gpa, &f.p, .{ .set_tempo = .{ .bpm = 177 } }, 0);
    const n = f.h.nodeCount();
    try testing.expectEqual(@as(usize, 8), n);
    try testing.expectEqual(@as(u32, 7), f.h.headNode());
    // the main branch moved to the new step, the undone ones are on no branch
    try testing.expectEqual(@as(u32, 7), f.h.meta.branches.items[0].tip);
    // ⌥⌘Z: node 6 (undone, on the side line), then 5, … ⇧⌥⌘Z back to 7
    try testing.expect(try f.h.chrono(gpa, &f.p, true));
    try testing.expectEqual(@as(u32, 6), f.h.headNode());
    try testing.expectEqual(f.states.items[6], try canon(gpa, &f.p));
    try testing.expect(try f.h.chrono(gpa, &f.p, true));
    try testing.expectEqual(f.states.items[5], try canon(gpa, &f.p));
    try testing.expect(try f.h.chrono(gpa, &f.p, false));
    try testing.expect(try f.h.chrono(gpa, &f.p, false));
    try testing.expectEqual(@as(u32, 7), f.h.headNode());
    try testing.expect(!try f.h.chrono(gpa, &f.p, false)); // the newest
    try testing.expectEqual(@as(f64, 177), f.p.tempo_bpm);
}

test "history H3: Save As and Save a Copy are branches; fork from any node; names; ⌘Z undoes panel actions; all survive reopening" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(&tmp, &db, "Song.3daw/history");
    var f = try Fixture.init(gpa);
    defer f.deinit(gpa);
    f.h.setProjectName("Song");
    try f.steps(gpa, 4);
    try f.h.markSaved(gpa, &f.p);
    const b_as = try f.h.saveAsBranch(gpa, &f.p, "Song v2");
    try testing.expectEqual(b_as, f.h.meta.cur);
    try f.steps(gpa, 3);
    try testing.expectEqual(@as(u32, 4), f.h.meta.branches.items[0].tip); // Song ends at the Save As
    try testing.expectEqual(f.h.headNode(), f.h.meta.branches.items[b_as].tip);
    const b_copy = try f.h.copyBranch(gpa, &f.p, "Song v2 copy");
    try testing.expectEqual(b_as, f.h.meta.cur); // a copy does not switch
    // switch to Song: the head goes to its tip; ⌘Z switches back
    try f.h.switchBranch(gpa, &f.p, 0);
    try testing.expectEqual(@as(u32, 4), f.h.headNode());
    try testing.expectEqual(f.states.items[4], try canon(gpa, &f.p));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(b_as, f.h.meta.cur);
    try testing.expectEqual(f.states.items[7], try canon(gpa, &f.p));
    // fork at node 2, edit: the fork grows, Song and Song v2 keep their tips
    const fk = try f.h.forkAt(gpa, &f.p, 2, "Idea");
    try testing.expectEqual(f.states.items[2], try canon(gpa, &f.p));
    _ = try f.h.do(gpa, &f.p, .{ .set_tempo = .{ .bpm = 99 } }, 0);
    try testing.expectEqual(f.h.headNode(), f.h.meta.branches.items[fk].tip);
    try testing.expectEqual(@as(u32, 4), f.h.meta.branches.items[0].tip);
    // name a version, rename it, ⌘Z undoes the rename
    try f.h.nameNode(gpa, &f.p, 3, "Rough");
    try f.h.nameNode(gpa, &f.p, 3, "Rough mix");
    try testing.expect(try f.h.undo(gpa, &f.p));
    const mi = f.h.meta.markAt(3, .named).?;
    try testing.expectEqualStrings("Rough", f.h.meta.marks.items[mi].name.slice());
    // an edit right after: ⌘Z is a project undo again
    // switch to the copy stub: the state the copy was written from
    try f.h.switchBranch(gpa, &f.p, b_copy);
    try testing.expectEqual(f.states.items[7], try canon(gpa, &f.p));
    _ = try f.h.do(gpa, &f.p, .{ .set_tempo = .{ .bpm = 101 } }, 0);
    try testing.expectEqual(f.h.headNode(), f.h.meta.branches.items[b_copy].tip);
    try testing.expectEqual(f.h.meta.branches.items[b_copy].base, f.h.meta.branches.items[b_as].tip); // v2 unchanged
    // reopen: branches, marks and the current branch come back
    {
        var s = try persist.Sync.init(gpa, dir);
        defer s.deinit();
        try s.flushNow(&f.h, true);
    }
    var l = try persist.load(gpa, dir);
    defer l.deinit(gpa);
    var h2: History = .{};
    defer h2.deinit(gpa);
    var p2 = try h2.adoptLoaded(gpa, &l, .head);
    defer p2.deinit(gpa);
    try testing.expectEqual(f.h.meta.branches.items.len, h2.meta.branches.items.len);
    try testing.expectEqual(f.h.meta.marks.items.len, h2.meta.marks.items.len);
    try testing.expectEqual(f.h.meta.cur, h2.meta.cur);
    for (f.h.meta.branches.items, h2.meta.branches.items) |x, y| {
        try testing.expectEqualStrings(x.name.slice(), y.name.slice());
        try testing.expectEqual(x.tip, y.tip);
        try testing.expectEqual(x.base, y.base);
        try testing.expectEqual(x.kind, y.kind);
    }
    try testing.expectEqualStrings("Song", h2.meta.branches.items[0].name.slice());
    // the reopened history can still switch to Song v2's tip
    try h2.switchBranch(gpa, &p2, b_as);
    try testing.expectEqual(f.states.items[7], try canon(gpa, &p2));
}

test "history H3: refs version 1 (H2) still load, with an empty graph meta" {
    const gpa = testing.allocator;
    var r: persist.Refs = .{ .head = 3 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try persist.encodeRefs(gpa, &r, &out);
    // rewrite as version 1: drop the meta block, fix the version and crc
    const meta_len = 4 * 3; // cur, 0 marks, 0 branches
    const body = out.items[0 .. out.items.len - 4 - meta_len];
    var v1: std.ArrayList(u8) = .empty;
    defer v1.deinit(gpa);
    try v1.appendSlice(gpa, body);
    std.mem.writeInt(u32, v1.items[4..8], 1, .little);
    var crc: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc, std.hash.Crc32.hash(v1.items), .little);
    try v1.appendSlice(gpa, &crc);
    var d = try persist.decodeRefs(gpa, v1.items);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(u32, 3), d.head);
    try testing.expectEqual(@as(usize, 0), d.meta.branches.items.len);
    r.deinit(gpa);
}
