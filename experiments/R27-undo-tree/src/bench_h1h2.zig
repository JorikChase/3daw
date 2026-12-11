//! R27 H1/H2 benchmark: the product history (`core.history`) on the D119 "large" workload (W1,
//! 1128 steps) and a long one (W3, 12 000 steps), with persistence to a real folder and the D129
//! tiers. ReleaseFast (no debug cross-checks).
//!
//!   zig build bench-h1h2 -- [--out DIR]
const std = @import("std");
const core = @import("core");
const hist = core.history;
const P = core.project;
const Allocator = std.mem.Allocator;

fn nowNs() u64 {
    return core.rt.clockNs(8);
}

const Stat = struct {
    xs: std.ArrayList(u64) = .empty,
    fn add(s: *Stat, gpa: Allocator, ns: u64) !void {
        try s.xs.append(gpa, ns);
    }
    fn deinit(s: *Stat, gpa: Allocator) void {
        s.xs.deinit(gpa);
    }
    fn pct(s: *Stat, q: f64) f64 {
        if (s.xs.items.len == 0) return 0;
        std.mem.sort(u64, s.xs.items, {}, std.sort.asc(u64));
        const i: usize = @min(s.xs.items.len - 1, @as(usize, @intFromFloat(q * @as(f64, @floatFromInt(s.xs.items.len - 1)) + 0.5)));
        return @as(f64, @floatFromInt(s.xs.items[i])) / 1000;
    }
    fn line(s: *Stat, name: []const u8) void {
        std.debug.print("  {s:<40} n={d:>6}  p50 {d:>8.1} µs  p95 {d:>8.1} µs  max {d:>8.1} µs\n", .{ name, s.xs.items.len, s.pct(0.5), s.pct(0.95), s.pct(1.0) });
    }
};

fn kib(n: anytype) f64 {
    return @as(f64, @floatFromInt(n)) / 1024;
}

/// The tier a node's steps are kept in: its segment's, or hot past the sealed ones.
fn tierOfNode(t: *hist.Tree, id: u32) hist.store.Tier {
    for (t.store.segs.items) |g| if (id >= g.first and id < g.last) return g.tier;
    return .hot;
}

fn fileSize(path: []const u8) u64 {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&b, "{s}", .{path}) catch return 0;
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return 0;
    defer _ = std.c.close(fd);
    const n = std.c.lseek(fd, 0, std.c.SEEK.END);
    return if (n < 0) 0 else @intCast(n);
}

const Sizes = struct { hot: u64 = 0, warm: u64 = 0, cold: u64 = 0, nodes: u64 = 0, refs: u64 = 0, segs: usize = 0 };

fn sizes(t: *hist.Tree, dir: []const u8) Sizes {
    var s: Sizes = .{};
    var b: [std.fs.max_path_bytes]u8 = undefined;
    s.hot = fileSize(std.fmt.bufPrint(&b, "{s}/hot.pack", .{dir}) catch "");
    s.nodes = fileSize(std.fmt.bufPrint(&b, "{s}/nodes.log", .{dir}) catch "");
    s.refs = fileSize(std.fmt.bufPrint(&b, "{s}/refs.bin", .{dir}) catch "");
    for (t.store.segs.items) |g| {
        const n = fileSize(std.fmt.bufPrint(&b, "{s}/seg-{d}.seg", .{ dir, g.id }) catch "");
        if (g.tier == .warm) s.warm += n else s.cold += n;
        s.segs += 1;
    }
    return s;
}

fn printSizes(name: []const u8, s: Sizes, steps: usize) void {
    const total = s.hot + s.warm + s.cold + s.nodes + s.refs;
    std.debug.print("  {s}: {d:.1} KiB on disk for {d} steps ({d:.0} B/step): hot.pack {d:.1}, warm segs {d:.1}, cold segs {d:.1} ({d} files), nodes.log {d:.1}, refs.bin {d:.2} KiB\n", .{ name, kib(total), steps, @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(@max(steps, 1))), kib(s.hot), kib(s.warm), kib(s.cold), s.segs, kib(s.nodes), kib(s.refs) });
}

const Run = struct {
    gpa: Allocator,
    p: P.Project = .{},
    h: hist.History = .{},
    sync: hist.persist.Sync,
    rec: Stat = .{},
    collect: Stat = .{},
    write: Stat = .{},
    compress: Stat = .{},
    steps: usize = 0,

    fn step(r: *Run, cmd: P.Command, key: u64) !void {
        const t0 = nowNs();
        _ = try r.h.do(r.gpa, &r.p, cmd, key);
        try r.rec.add(r.gpa, nowNs() - t0);
        r.steps += 1;
        // a backup every 20 steps (the app: 0.3 s debounce, at most every 2 s)
        if (r.steps % 20 == 0) try r.flush(true);
    }

    fn flush(r: *Run, tier: bool) !void {
        while (true) {
            const t0 = nowNs();
            const b = (try r.sync.collect(&r.h, tier)) orelse break;
            try r.collect.add(r.gpa, nowNs() - t0);
            b.run();
            try r.write.add(r.gpa, b.write_ns);
            if (b.job != null) try r.compress.add(r.gpa, b.compress_ns);
            try r.sync.finish(&r.h, b);
            if (!tier) break;
        }
    }
};

fn undoAll(gpa: Allocator, h: *hist.History, p: *P.Project, label: []const u8) !void {
    var st: Stat = .{};
    defer st.deinit(gpa);
    var by: [4]Stat = .{ .{}, .{}, .{}, .{} };
    defer for (&by) |*x| x.deinit(gpa);
    while (true) {
        const t0 = nowNs();
        if (!try h.undo(gpa, p)) break;
        const dt = nowNs() - t0;
        try st.add(gpa, dt);
        try by[@intFromEnum(h.last_mode)].add(gpa, dt);
    }
    var buf: [96]u8 = undefined;
    st.line(std.fmt.bufPrint(&buf, "{s}: undo every step", .{label}) catch label);
    for (&by, 0..) |*x, i| if (x.xs.items.len > 0) {
        x.line(std.fmt.bufPrint(&buf, "    rebuild = {t}", .{@as(hist.doc.Mode, @enumFromInt(i))}) catch "");
    };
    var rs: Stat = .{};
    defer rs.deinit(gpa);
    while (true) {
        const t0 = nowNs();
        if (!try h.redo(gpa, p)) break;
        try rs.add(gpa, nowNs() - t0);
    }
    rs.line(std.fmt.bufPrint(&buf, "{s}: redo every step", .{label}) catch label);
}

/// Random jumps to nodes of each tier (the live Project follows), cold and warm segment caches.
fn jumps(gpa: Allocator, h: *hist.History, p: *P.Project, rng: std.Random) !void {
    const t = h.tree.?;
    var lists: [3]std.ArrayList(u32) = .{ .empty, .empty, .empty };
    defer for (&lists) |*l| l.deinit(gpa);
    for (0..t.nodes.items.len) |i| try lists[@intFromEnum(tierOfNode(t, @intCast(i)))].append(gpa, @intCast(i));
    const home = t.head;
    for (lists, 0..) |l, ti| {
        if (l.items.len == 0) continue;
        var st: Stat = .{};
        defer st.deinit(gpa);
        var first: Stat = .{};
        defer first.deinit(gpa);
        for (0..60) |k| {
            const target = l.items[rng.uintLessThan(usize, l.items.len)];
            // from the head each time (a user jumping back from the present)
            _ = try t.jump(home, p);
            for (t.store.segs.items) |*g| if (k % 2 == 0) if (g.cache) |c| {
                gpa.free(c);
                g.cache = null;
            };
            const t0 = nowNs();
            _ = try t.jump(target, p);
            const dt = nowNs() - t0;
            try (if (k % 2 == 0) &first else &st).add(gpa, dt);
        }
        var buf: [96]u8 = undefined;
        first.line(std.fmt.bufPrint(&buf, "jump head -> {t} node (segment not cached)", .{@as(hist.store.Tier, @enumFromInt(ti))}) catch "");
        st.line(std.fmt.bufPrint(&buf, "jump head -> {t} node (cached)", .{@as(hist.store.Tier, @enumFromInt(ti))}) catch "");
    }
    _ = try t.jump(home, p);
}

fn reopen(gpa: Allocator, dir: []const u8, want: *const P.Project, label: []const u8) !void {
    const t0 = nowNs();
    var l = try hist.persist.load(gpa, dir);
    defer l.deinit(gpa);
    const t1 = nowNs();
    var h: hist.History = .{};
    defer h.deinit(gpa);
    var p = try h.adoptLoaded(gpa, &l, .head);
    defer p.deinit(gpa);
    const t2 = nowNs();
    const a = try core.schema.canonical(gpa, &p);
    defer gpa.free(a);
    const b = try core.schema.canonical(gpa, want);
    defer gpa.free(b);
    const t3 = nowNs();
    _ = try h.undo(gpa, &p);
    const t4 = nowNs();
    std.debug.print("  {s}: load {d:.2} ms, materialize head {d:.2} ms, exact {}, first undo {d:.1} µs, {d} undo steps\n", .{ label, @as(f64, @floatFromInt(t1 - t0)) / 1e6, @as(f64, @floatFromInt(t2 - t1)) / 1e6, std.mem.eql(u8, a, b), @as(f64, @floatFromInt(t4 - t3)) / 1000, h.undo_stack.items.len + 1 });
}

fn clean(dir: []const u8) void {
    hist.persist.removeDir(std.heap.c_allocator, dir);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out: []const u8 = "/tmp/r27-h1h2";
    var i: usize = 1;
    while (i < args.len) : (i += 1) if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
        i += 1;
        out = args[i];
    };
    var prng: std.Random.DefaultPrng = .init(27);
    const rng = prng.random();
    const Q: i64 = 705_600;

    // ---------------- W1: the D119 crash matrix "large" case
    {
        var db: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try std.fmt.bufPrint(&db, "{s}/w1/history", .{out});
        clean(dir);
        var r: Run = .{ .gpa = gpa, .sync = try hist.persist.Sync.init(gpa, dir) };
        _ = try r.p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("1 Audio") } });
        var tracks: [64]P.Id = undefined;
        for (&tracks, 0..) |*t, k| {
            var nb: [8]u8 = undefined;
            const t0 = r.p.next_id;
            _ = t0;
            try r.step(.{ .add_track = .{ .name = P.Name.from(std.fmt.bufPrint(&nb, "T{d}", .{k}) catch "T") } }, 0);
            t.* = r.p.tracks.items[r.p.tracks.items.len - 1].id;
        }
        const m = try r.p.addMedia(gpa, "media/take.wav", 48_000, 1, 48_000);
        for (tracks) |t| for (0..16) |k| try r.step(.{ .add_clip = .{ .track = t, .media = m, .start = @as(i64, @intCast(k)) * 2 * Q, .length = Q } }, 0);
        for (0..40) |k| try r.step(.{ .set_track_gain = .{ .track = tracks[k % 64], .db = -@as(f32, @floatFromInt(k % 12 + 1)) } }, 0);
        try r.flush(true);
        const t = r.h.tree.?;
        std.debug.print("W1 (D119 'large'): {d} tracks, {d} steps, {d} nodes (incl. silent), every step kept\n", .{ r.p.tracks.items.len, r.h.undo_stack.items.len, t.nodes.items.len });
        r.rec.line("record (History.do: apply + scoped diff + ops)");
        r.collect.line("backup, UI thread (Sync.collect)");
        r.write.line("backup, worker (append + fsync)");
        r.compress.line("tier job, worker (seal, deflate best)");
        printSizes("W1 history folder", sizes(t, dir), r.h.undo_stack.items.len);
        try reopen(gpa, dir, &r.p, "W1 reopen");
        try undoAll(gpa, &r.h, &r.p, "W1");
        try jumps(gpa, &r.h, &r.p, rng);
        std.debug.print("  doc arena {d:.0} KiB (live {d:.0} KiB); store RAM {d:.0} KiB\n\n", .{ kib(t.doc.arena.queryCapacity()), kib(t.doc.liveBytes()), kib(t.store.diskBytes()) });
        r.sync.deinit();
        r.h.deinit(gpa);
        r.p.deinit(gpa);
        r.rec.deinit(gpa);
        r.collect.deinit(gpa);
        r.write.deinit(gpa);
        r.compress.deinit(gpa);
    }

    // ---------------- W3: 12 000 mixed steps on 16 tracks (cold tier reached)
    {
        var db: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try std.fmt.bufPrint(&db, "{s}/w3/history", .{out});
        clean(dir);
        var r: Run = .{ .gpa = gpa, .sync = try hist.persist.Sync.init(gpa, dir) };
        const m = try r.p.addMedia(gpa, "media/take.wav", 48_000, 1, 48_000);
        var tracks: [16]P.Id = undefined;
        for (&tracks) |*t| {
            try r.step(.{ .add_track = .{ .name = P.Name.from("T") } }, 0);
            t.* = r.p.tracks.items[r.p.tracks.items.len - 1].id;
        }
        var drag: u64 = 100;
        while (r.steps < 12_000) {
            const t = tracks[rng.uintLessThan(usize, tracks.len)];
            const tr = &r.p.tracks.items[r.p.trackIndex(t).?];
            const pick = rng.uintLessThan(u32, 10);
            if (pick < 3 or tr.clips.items.len == 0) {
                try r.step(.{ .add_clip = .{ .track = t, .media = m, .start = @as(i64, rng.uintLessThan(u32, 256)) * Q, .length = Q } }, 0);
            } else if (pick < 5) {
                const c = tr.clips.items[rng.uintLessThan(usize, tr.clips.items.len)].id;
                try r.step(.{ .move_clip = .{ .clip = c, .track = t, .start = @as(i64, rng.uintLessThan(u32, 256)) * Q } }, 0);
            } else if (pick < 7) {
                // a knob drag: 8 coalesced moves = one step
                drag += 1;
                for (0..8) |k| {
                    _ = try r.h.do(gpa, &r.p, .{ .set_track_gain = .{ .track = t, .db = -@as(f32, @floatFromInt(k)) } }, drag);
                }
                r.steps += 1;
                if (r.steps % 20 == 0) try r.flush(true);
            } else if (pick < 8 and tr.clips.items.len > 2) {
                try r.step(.{ .remove_clip = .{ .clip = tr.clips.items[0].id } }, 0);
            } else {
                try r.step(.{ .set_clip_gain = .{ .clip = tr.clips.items[rng.uintLessThan(usize, tr.clips.items.len)].id, .db = -@as(f32, @floatFromInt(rng.uintLessThan(u32, 24))) } }, 0);
            }
        }
        try r.flush(true);
        const t = r.h.tree.?;
        var tiers: [3]usize = @splat(0);
        for (0..t.nodes.items.len) |k| tiers[@intFromEnum(tierOfNode(t, @intCast(k)))] += 1;
        std.debug.print("W3 (12 000 mixed steps, 16 tracks): {d} clips, {d} nodes; nodes per tier: hot {d}, warm {d}, cold {d}\n", .{ blk: {
            var n: usize = 0;
            for (r.p.tracks.items) |x| n += x.clips.items.len;
            break :blk n;
        }, t.nodes.items.len, tiers[0], tiers[1], tiers[2] });
        r.rec.line("record");
        r.collect.line("backup, UI thread");
        r.write.line("backup, worker");
        r.compress.line("tier job, worker");
        const s = sizes(t, dir);
        printSizes("W3 history folder", s, r.h.undo_stack.items.len);
        const per = struct {
            fn f(bytes: u64, nodes: usize) f64 {
                return @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(@max(nodes, 1)));
            }
        }.f;
        std.debug.print("  bytes per step by tier (objects only): hot {d:.0}, warm {d:.0}, cold {d:.0}\n", .{ per(s.hot, tiers[0]), per(s.warm, tiers[1]), per(s.cold, tiers[2]) });
        try reopen(gpa, dir, &r.p, "W3 reopen");
        try jumps(gpa, &r.h, &r.p, rng);
        // undo the last 2000 steps (hot + warm)
        var st: Stat = .{};
        defer st.deinit(gpa);
        for (0..2000) |_| {
            const t0 = nowNs();
            if (!try r.h.undo(gpa, &r.p)) break;
            try st.add(gpa, nowNs() - t0);
        }
        st.line("W3: undo the last 2000 steps");
        r.sync.deinit();
        r.h.deinit(gpa);
        r.p.deinit(gpa);
    }
}
