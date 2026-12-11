//! R27 benchmark: today's `core.History` (whole-project snapshots, 200 steps) and today's crash
//! backup (one project.json per undo step) against the prototype operations DAG (hist.zig).
//!
//! Workload W1 replays the D119 crash-matrix "large" case: 1 track + 64 tracks, one media,
//! 1024 clips (16 per new track), 40 track-gain edits = 1128 steps. W2 adds 300 mixed edits
//! (moves, trims, gains, fades, renames, EQ knob drags coalesced into one step, adds/removes,
//! track moves). Then undo/redo, random jumps, a fork, a merge and GC.
//!
//!   r27 [--out DIR] [--ckpt K] [--verify] [--no-baseline] [--quiet]
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const schema = @import("schema");
const hist = @import("hist");
const P = core.project;
const pf = io_mod.project_file;
const Q = core.time.ticks_per_quarter;
const Allocator = std.mem.Allocator;

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

const Stat = struct {
    xs: std.ArrayList(f64) = .empty,
    fn add(s: *Stat, gpa: Allocator, ns: u64) !void {
        try s.xs.append(gpa, @as(f64, @floatFromInt(ns)) / 1000.0);
    }
    fn deinit(s: *Stat, gpa: Allocator) void {
        s.xs.deinit(gpa);
    }
    fn pct(s: *Stat, q: f64) f64 {
        if (s.xs.items.len == 0) return 0;
        std.mem.sort(f64, s.xs.items, {}, std.sort.asc(f64));
        const i: usize = @intFromFloat(@floor(q * @as(f64, @floatFromInt(s.xs.items.len - 1))));
        return s.xs.items[i];
    }
    fn mean(s: *const Stat) f64 {
        if (s.xs.items.len == 0) return 0;
        var t: f64 = 0;
        for (s.xs.items) |x| t += x;
        return t / @as(f64, @floatFromInt(s.xs.items.len));
    }
    fn total(s: *const Stat) f64 {
        var t: f64 = 0;
        for (s.xs.items) |x| t += x;
        return t;
    }
    fn line(s: *Stat, name: []const u8) void {
        std.debug.print("  {s:<34} n={d:>5}  p50 {d:>9.1} µs  p95 {d:>9.1} µs  max {d:>9.1} µs  mean {d:>9.1} µs\n", .{ name, s.xs.items.len, s.pct(0.5), s.pct(0.95), s.pct(1.0), s.mean() });
    }
};

fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasField(T, "capacity");
}

/// Heap bytes of one Project snapshot (what one `History` step holds).
fn deepSize(p: *const P.Project) usize {
    var n: usize = @sizeOf(P.Project);
    inline for (std.meta.fields(P.Project)) |f| if (comptime isList(f.type)) {
        n += @field(p, f.name).capacity * @sizeOf(@typeInfo(@FieldType(f.type, "items")).pointer.child);
    };
    for (p.tracks.items) |*t| inline for (std.meta.fields(P.Track)) |f| if (comptime isList(f.type)) {
        n += @field(t, f.name).capacity * @sizeOf(@typeInfo(@FieldType(f.type, "items")).pointer.child);
    };
    return n;
}

fn canonHash(gpa: Allocator, p: *const P.Project) !hist.Hash {
    const c = try schema.canonical(gpa, p);
    defer gpa.free(c);
    return hist.hashOf(c);
}

/// The snapshot History main had before R27 H1 (the baseline: whole-Project clones, 200 kept).
const SnapHistory = struct {
    undo_stack: std.ArrayList(P.Project) = .empty,
    redo_stack: std.ArrayList(P.Project) = .empty,
    limit: usize = 200,
    last_key: u64 = 0,

    fn deinit(h: *SnapHistory, gpa: Allocator) void {
        for (h.undo_stack.items) |*s| s.deinit(gpa);
        for (h.redo_stack.items) |*s| s.deinit(gpa);
        h.undo_stack.deinit(gpa);
        h.redo_stack.deinit(gpa);
    }
    fn do(h: *SnapHistory, gpa: Allocator, p: *P.Project, cmd: P.Command, coalesce: u64) !P.Applied {
        const merge = coalesce != 0 and coalesce == h.last_key and h.undo_stack.items.len > 0;
        var before: ?P.Project = if (merge) null else try p.clone(gpa);
        errdefer if (before) |*x| x.deinit(gpa);
        const r = try p.apply(gpa, cmd);
        if (before) |x| {
            if (h.undo_stack.items.len == h.limit) {
                var old = h.undo_stack.orderedRemove(0);
                old.deinit(gpa);
            }
            try h.undo_stack.append(gpa, x);
            before = null;
        }
        for (h.redo_stack.items) |*x| x.deinit(gpa);
        h.redo_stack.clearRetainingCapacity();
        h.last_key = coalesce;
        return r;
    }
    fn undo(h: *SnapHistory, gpa: Allocator, p: *P.Project) !bool {
        var prev = h.undo_stack.pop() orelse return false;
        errdefer prev.deinit(gpa);
        try h.redo_stack.append(gpa, p.*);
        p.* = prev;
        h.last_key = 0;
        return true;
    }
    fn redo(h: *SnapHistory, gpa: Allocator, p: *P.Project) !bool {
        var next = h.redo_stack.pop() orelse return false;
        errdefer next.deinit(gpa);
        try h.undo_stack.append(gpa, p.*);
        p.* = next;
        h.last_key = 0;
        return true;
    }
};

const Bench = struct {
    gpa: Allocator,
    p: P.Project = .{},
    h: SnapHistory = .{},
    t: hist.Tree = undefined,
    baseline: bool = true,
    verify: bool = false,
    rng: std.Random.DefaultPrng = .init(27),
    media: P.MediaId = 0,
    /// expected canonical hash per node (verify)
    expect: std.ArrayList(hist.Hash) = .empty,
    last_key: u64 = 0,
    step_no: i64 = 0,
    forks: u64 = 0,
    s_do: Stat = .{},
    s_rec: Stat = .{},
    s_rec_struct: Stat = .{},

    fn deinit(b: *Bench) void {
        const g = b.gpa;
        b.p.deinit(g);
        b.h.deinit(g);
        b.t.deinit();
        b.expect.deinit(g);
        b.s_do.deinit(g);
        b.s_rec.deinit(g);
        b.s_rec_struct.deinit(g);
    }

    fn noteExpect(b: *Bench) !void {
        if (!b.verify) return;
        const id = b.t.head;
        while (b.expect.items.len <= id) try b.expect.append(b.gpa, hist.zero);
        b.expect.items[id] = try canonHash(b.gpa, &b.p);
    }

    /// One user action: today's History.do (baseline) and the DAG's record (or amend when
    /// `coalesce` continues the previous action, like a knob drag).
    fn step(b: *Bench, cmd: P.Command, coalesce: u64) !P.Applied {
        const g = b.gpa;
        if (b.t.forking() and !(coalesce != 0 and coalesce == b.last_key)) {
            // a new branch allocates ids from its own range, so forks never collide on merge
            b.forks += 1;
            b.p.next_id = @max(b.p.next_id, b.forks << 40);
        }
        var r: P.Applied = undefined;
        const t0 = nowNs();
        if (b.baseline) {
            r = try b.h.do(g, &b.p, cmd, coalesce);
        } else {
            r = try b.p.apply(g, cmd);
        }
        const t1 = nowNs();
        if (b.baseline) try b.s_do.add(g, t1 - t0);
        b.step_no += 1;
        const t2 = nowNs();
        if (coalesce != 0 and coalesce == b.last_key) {
            try b.t.amend(&b.p);
        } else {
            _ = try b.t.record(&b.p, @tagName(cmd), b.step_no);
        }
        const t3 = nowNs();
        try b.s_rec.add(g, t3 - t2);
        b.last_key = coalesce;
        try b.noteExpect();
        return r;
    }

    fn clipIds(b: *Bench, out: *std.ArrayList(P.Id)) !void {
        out.clearRetainingCapacity();
        for (b.p.tracks.items) |*t| for (t.clips.items) |c| try out.append(b.gpa, c.id);
    }

    fn w1(b: *Bench) !void {
        var tracks: [64]P.Id = undefined;
        for (&tracks, 0..) |*t, i| {
            var nb: [8]u8 = undefined;
            t.* = (try b.step(.{ .add_track = .{ .name = P.Name.from(std.fmt.bufPrint(&nb, "T{d}", .{i}) catch unreachable) } }, 0)).created;
        }
        for (tracks) |t| for (0..16) |k| {
            var nb: [8]u8 = undefined;
            _ = try b.step(.{ .add_clip = .{ .track = t, .media = b.media, .start = @as(i64, @intCast(k)) * 2 * Q, .length = Q, .name = P.Name.from(std.fmt.bufPrint(&nb, "c{d}", .{k}) catch unreachable) } }, 0);
        };
        for (0..40) |k| _ = try b.step(.{ .set_track_gain = .{ .track = tracks[k % 64], .db = -@as(f32, @floatFromInt(k % 12 + 1)) } }, 0);
    }

    /// One random mixed edit (W2). Returns the number of History steps it made.
    fn w2one(b: *Bench, clips: *std.ArrayList(P.Id)) !void {
        const g = b.gpa;
        const rnd = b.rng.random();
        try b.clipIds(clips);
        const nt = b.p.tracks.items.len;
        const pickClip = clips.items[rnd.uintLessThan(usize, clips.items.len)];
        const pickTrack = b.p.tracks.items[rnd.uintLessThan(usize, nt)].id;
        const roll = rnd.uintLessThan(u32, 100);
        if (roll < 28) {
            const loc = b.p.findClip(pickClip).?;
            const c = b.p.tracks.items[loc.track].clips.items[loc.clip];
            _ = try b.step(.{ .move_clip = .{ .clip = c.id, .track = b.p.tracks.items[loc.track].id, .start = c.start + @as(i64, rnd.intRangeAtMost(i32, -4, 4)) * @divTrunc(Q, 4) + 64 * Q } }, 0);
        } else if (roll < 33) {
            const loc = b.p.findClip(pickClip).?;
            _ = try b.step(.{ .move_clip = .{ .clip = pickClip, .track = pickTrack, .start = b.p.tracks.items[loc.track].clips.items[loc.clip].start + 128 * Q } }, 0);
        } else if (roll < 43) {
            const loc = b.p.findClip(pickClip).?;
            const c = b.p.tracks.items[loc.track].clips.items[loc.clip];
            _ = try b.step(.{ .trim_clip = .{ .clip = c.id, .start = c.start, .length = @max(Q / 8, c.length - Q / 8), .offset = c.offset } }, 0);
        } else if (roll < 53) {
            _ = try b.step(.{ .set_clip_gain = .{ .clip = pickClip, .db = -@as(f32, @floatFromInt(rnd.uintLessThan(u32, 24))) } }, 0);
        } else if (roll < 58) {
            var nb: [16]u8 = undefined;
            _ = try b.step(.{ .rename_clip = .{ .clip = pickClip, .name = P.Name.from(std.fmt.bufPrint(&nb, "take {d}", .{b.step_no}) catch unreachable) } }, 0);
        } else if (roll < 70) {
            // EQ knob drag: 8 moves, one undo step
            const t = &b.p.tracks.items[rnd.uintLessThan(usize, nt)];
            var dev: P.Id = P.none;
            for (t.devices.items) |d| if (d.kind == .eq) {
                dev = d.id;
            };
            if (dev == P.none) {
                _ = try b.step(.{ .add_device = .{ .track = t.id, .kind = .eq } }, 0);
                return;
            }
            const key = 0x1000 + b.step_no;
            var band: P.EqBand = .{ .on = true, .kind = .bell, .freq_hz = 1000, .gain_db = 0, .q = 1 };
            for (0..8) |k| {
                band.gain_db = @as(f32, @floatFromInt(k)) * 0.75;
                _ = try b.step(.{ .set_eq_band = .{ .device = dev, .band = 1, .value = band } }, @intCast(key));
            }
        } else if (roll < 77) {
            _ = try b.step(.{ .set_clip_fades = .{ .clip = pickClip, .fade_in = Q / 16, .fade_out = Q / 8 } }, 0);
        } else if (roll < 82) {
            _ = try b.step(.{ .set_track_pan = .{ .track = pickTrack, .pan = @as(f32, @floatFromInt(rnd.intRangeAtMost(i32, -10, 10))) / 10 } }, 0);
        } else if (roll < 87) {
            _ = try b.step(.{ .remove_clip = .{ .clip = pickClip } }, 0);
        } else if (roll < 94) {
            _ = try b.step(.{ .add_clip = .{ .track = pickTrack, .media = b.media, .start = @as(i64, rnd.uintLessThan(u32, 256)) * Q, .length = Q } }, 0);
        } else if (roll < 97) {
            _ = try b.step(.{ .move_track = .{ .track = pickTrack, .index = rnd.uintLessThan(u32, @intCast(nt)) } }, 0);
        } else {
            _ = try b.step(.{ .add_device = .{ .track = pickTrack, .kind = .compressor } }, 0);
        }
        _ = g;
    }

    /// Bring the live Project to the DAG head after a jump: overlay the 'S' values when the move
    /// was not structural, else rebuild from the document.
    fn syncProject(b: *Bench, st: hist.JumpStats, values: []const u8) !void {
        const rev = b.p.revision;
        if (!st.flags.structural) {
            try schema.overlay(b.gpa, &b.p, values);
            b.p.next_id = b.t.doc.next_id;
        } else {
            const q = try hist.materialize(&b.t.doc, b.gpa);
            b.p.deinit(b.gpa);
            b.p = q;
        }
        b.p.revision = rev + 1;
        try b.t.resync(&b.p);
    }

    fn check(b: *Bench) !void {
        if (!b.verify) return;
        const want = b.expect.items[b.t.head];
        const got = try canonHash(b.gpa, &b.p);
        if (!std.mem.eql(u8, &want, &got)) {
            std.debug.print("VERIFY FAILED at node {d}\n", .{b.t.head});
            return error.VerifyFailed;
        }
    }

    /// Jump the DAG + live project; returns (jump ns, project ns).
    fn jumpTo(b: *Bench, target: u32, sj: *Stat, sp: *Stat, s_all: *Stat, ck: *usize) !void {
        var values: hist.Buf = .empty;
        defer values.deinit(b.gpa);
        const t0 = nowNs();
        const st = try b.t.jump(target, &values);
        const t1 = nowNs();
        try b.syncProject(st, values.items);
        const t2 = nowNs();
        try sj.add(b.gpa, t1 - t0);
        try sp.add(b.gpa, t2 - t1);
        try s_all.add(b.gpa, t2 - t0);
        if (st.used_ckpt) ck.* += 1;
        try b.check();
    }
};

fn kib(x: anytype) f64 {
    return @as(f64, @floatFromInt(x)) / 1024.0;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_dir: []const u8 = "";
    var ckpt: u32 = 64;
    var full_diff = false;
    var ckpt_cost: u32 = 300;
    var b: Bench = .{ .gpa = gpa };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, a, "--ckpt") and i + 1 < args.len) {
            i += 1;
            ckpt = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--verify")) {
            b.verify = true;
        } else if (std.mem.eql(u8, a, "--ckpt-cost") and i + 1 < args.len) {
            i += 1;
            ckpt_cost = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--full-diff")) {
            full_diff = true;
        } else if (std.mem.eql(u8, a, "--no-baseline")) {
            b.baseline = false;
        }
    }

    // ---- initial project: one audio track and one media (not undoable, like an import)
    _ = try b.p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("1 Audio") } });
    b.media = try b.p.addMedia(gpa, "media/0001-loop.wav", 48_000, 2, 48_000 * 8);
    b.t = try hist.Tree.init(gpa, &b.p, ckpt);
    defer b.deinit();
    b.t.ckpt_cost = ckpt_cost;
    if (full_diff) {
        b.t.scoped = false;
        b.t.invalidate();
    }
    try b.noteExpect();
    std.debug.print("R27 benchmark  (checkpoint every {d} steps, load cost {d} steps, verify={}, baseline={}, diff={s})\n\n", .{ ckpt, ckpt_cost, b.verify, b.baseline, if (full_diff) "full" else "scoped" });

    // ================================================================ W1
    const w1_t0 = nowNs();
    try b.w1();
    const w1_ns = nowNs() - w1_t0;
    const w1_nodes = b.t.nodes.items.len;
    const w1_pack = b.t.store.pack.items.len;
    const cur_json = try pf.toJson(gpa, &b.p);
    defer gpa.free(cur_json);
    std.debug.print("W1 (D119 'large'): {d} tracks, {d} clips, {d} steps recorded in {d:.0} ms\n", .{ b.p.tracks.items.len, blk: {
        var n: usize = 0;
        for (b.p.tracks.items) |t| n += t.clips.items.len;
        break :blk n;
    }, w1_nodes - 1, @as(f64, @floatFromInt(w1_ns)) / 1e6 });
    std.debug.print("  project.json (a save)              {d:>10.1} KiB\n", .{kib(cur_json.len)});

    var base_mem: usize = 0;
    var base_json: usize = 0;
    var base_json30: usize = 0;
    var json_ns: u64 = 0;
    if (b.baseline) {
        const us = b.h.undo_stack.items;
        for (us, 0..) |*s, k| {
            base_mem += deepSize(s);
            const t0 = nowNs();
            const j = try pf.toJson(gpa, s);
            json_ns += nowNs() - t0;
            base_json += j.len;
            if (k + 30 >= us.len) base_json30 += j.len;
            gpa.free(j);
        }
        std.debug.print("  TODAY  History: {d} steps kept (limit 200), RAM {d:.1} MiB\n", .{ us.len, kib(base_mem) / 1024 });
        std.debug.print("  TODAY  crash backup (200 step files + current): {d:.1} MiB  (toJson {d:.0} ms)\n", .{ kib(base_json + cur_json.len) / 1024, @as(f64, @floatFromInt(json_ns)) / 1e6 });
        std.debug.print("  D124   crash backup capped at 30 steps:         {d:.1} MiB\n", .{kib(base_json30 + cur_json.len) / 1024});
    }
    std.debug.print("  R27    op DAG, ALL {d} steps: pack {d:.1} KiB + nodes {d:.1} KiB = {d:.1} KiB  (raw {d:.1} KiB before deflate)\n", .{ w1_nodes - 1, kib(w1_pack), kib(b.t.nodesBytes()), kib(w1_pack + b.t.nodesBytes()), kib(b.t.store.raw_bytes) });
    {
        // the last 200 steps alone: ops of those nodes (what a 200-step comparison stores)
        var bytes200: usize = 0;
        var k: usize = w1_nodes - 200;
        while (k < w1_nodes) : (k += 1) {
            const n = b.t.nodes.items[k];
            bytes200 += b.t.store.index.get(n.fwd).?.len + b.t.store.index.get(n.inv).?.len + 2 * hist.Store.header + hist.Node.disk_size;
        }
        std.debug.print("  R27    of which the last 200 steps' ops:         {d:.1} KiB (+ checkpoints)\n", .{kib(bytes200)});
    }
    if (b.baseline) {
        b.s_do.line("TODAY  History.do (clone) per step");
    }
    b.s_rec.line("R27    record (diff+inverse+store)");
    {
        // one whole-state checkpoint in a fresh store (no sharing with earlier ones)
        var fresh: hist.Store = .{ .gpa = gpa };
        defer fresh.deinit();
        const t0 = nowNs();
        _ = try hist.writeCheckpoint(&b.t.doc, gpa, &fresh);
        const t1 = nowNs();
        const h = try hist.writeCheckpoint(&b.t.doc, gpa, &fresh);
        const t2 = nowNs();
        var d = try hist.loadCheckpoint(gpa, &fresh, h);
        const t3 = nowNs();
        var q = try hist.materialize(&d, gpa);
        const t4 = nowNs();
        q.deinit(gpa);
        d.deinit();
        std.debug.print("  R27    one full checkpoint: {d:.1} KiB deflated ({d:.1} KiB raw), write {d:.2} ms (unchanged: {d:.2} ms), load {d:.2} ms, materialize {d:.2} ms\n", .{ kib(fresh.pack.items.len), kib(fresh.raw_bytes), @as(f64, @floatFromInt(t1 - t0)) / 1e6, @as(f64, @floatFromInt(t2 - t1)) / 1e6, @as(f64, @floatFromInt(t3 - t2)) / 1e6, @as(f64, @floatFromInt(t4 - t3)) / 1e6 });
    }
    std.debug.print("  R27    doc arena {d:.1} MiB, fields {d}, maps {d}\n", .{ kib(b.t.doc.arena.queryCapacity()) / 1024, b.t.doc.fieldCount(), b.t.doc.maps.count() });

    // ================================================================ W2
    var clips: std.ArrayList(P.Id) = .empty;
    defer clips.deinit(gpa);
    const pack_w2_0 = b.t.store.pack.items.len;
    const nodes_w2_0 = b.t.nodes.items.len;
    b.s_rec.xs.clearRetainingCapacity();
    b.s_do.xs.clearRetainingCapacity();
    for (0..300) |_| try b.w2one(&clips);
    std.debug.print("\nW2 (300 mixed edits incl. coalesced EQ drags): {d} new nodes, pack +{d:.1} KiB ({d:.0} B/step)\n", .{ b.t.nodes.items.len - nodes_w2_0, kib(b.t.store.pack.items.len - pack_w2_0), @as(f64, @floatFromInt(b.t.store.pack.items.len - pack_w2_0)) / @as(f64, @floatFromInt(b.t.nodes.items.len - nodes_w2_0)) });
    if (b.baseline) b.s_do.line("TODAY  History.do (clone) per call");
    b.s_rec.line("R27    record/amend per call");

    // ================================================================ undo / redo
    std.debug.print("\nUndo/redo 100 steps back and forth\n", .{});
    var s_bu: Stat = .{};
    defer s_bu.deinit(gpa);
    if (b.baseline) {
        // today's undo is a pointer swap of whole snapshots
        for (0..100) |_| {
            const t0 = nowNs();
            _ = try b.h.undo(gpa, &b.p);
            try s_bu.add(gpa, nowNs() - t0);
        }
        for (0..100) |_| {
            const t0 = nowNs();
            _ = try b.h.redo(gpa, &b.p);
            try s_bu.add(gpa, nowNs() - t0);
        }
        s_bu.line("TODAY  History.undo/redo");
    }
    var sj: Stat = .{};
    defer sj.deinit(gpa);
    var sp: Stat = .{};
    defer sp.deinit(gpa);
    var sa: Stat = .{};
    defer sa.deinit(gpa);
    var ck: usize = 0;
    const head_a = b.t.head;
    var structural: usize = 0;
    for (0..100) |_| {
        const par = b.t.nodes.items[b.t.head].parent;
        const n0 = sp.xs.items.len;
        try b.jumpTo(par, &sj, &sp, &sa, &ck);
        _ = n0;
    }
    for (0..100) |_| try b.jumpTo(b.t.nodes.items[b.t.head].last_child, &sj, &sp, &sa, &ck);
    _ = &structural;
    sj.line("R27    DAG move (ops)");
    sp.line("R27    project rebuild/overlay");
    sa.line("R27    undo/redo total");
    if (b.t.head != head_a) return error.RedoLost;

    // ================================================================ random jumps
    std.debug.print("\nRandom jumps across the whole history ({d} nodes)\n", .{b.t.nodes.items.len});
    var rj: Stat = .{};
    defer rj.deinit(gpa);
    var rp: Stat = .{};
    defer rp.deinit(gpa);
    var ra: Stat = .{};
    defer ra.deinit(gpa);
    ck = 0;
    var dist_sum: u64 = 0;
    for (0..200) |_| {
        const tgt: u32 = b.rng.random().uintLessThan(u32, @intCast(b.t.nodes.items.len));
        const c = b.t.lca(b.t.head, tgt);
        dist_sum += (b.t.nodes.items[b.t.head].depth - b.t.nodes.items[c].depth) + (b.t.nodes.items[tgt].depth - b.t.nodes.items[c].depth);
        try b.jumpTo(tgt, &rj, &rp, &ra, &ck);
    }
    rj.line("R27    DAG move");
    rp.line("R27    project rebuild");
    ra.line("R27    jump total");
    std.debug.print("  mean distance {d} steps, {d}/200 via a checkpoint\n", .{ dist_sum / 200, ck });
    if (b.baseline) {
        // today: a jump of N steps = N undos; only the last 200 exist and no other branch
        std.debug.print("  TODAY  only the last 200 steps on one line are reachable; forks: none (redo is cleared by the next edit)\n", .{});
    }
    // back to A's head
    try b.jumpTo(head_a, &rj, &rp, &ra, &ck);

    // ================================================================ fork
    std.debug.print("\nFork: go back 150 steps, make 60 different edits there (branch B)\n", .{});
    var fork_at = head_a;
    for (0..150) |_| fork_at = b.t.nodes.items[fork_at].parent;
    try b.jumpTo(fork_at, &rj, &rp, &ra, &ck);
    const pack_f0 = b.t.store.pack.items.len;
    const nodes_f0 = b.t.nodes.items.len;
    b.last_key = 0;
    for (0..60) |_| try b.w2one(&clips);
    const head_b = b.t.head;
    std.debug.print("  branch B: {d} nodes, pack +{d:.1} KiB; A's 150 steps are kept (today they are destroyed)\n", .{ b.t.nodes.items.len - nodes_f0, kib(b.t.store.pack.items.len - pack_f0) });
    var fa: Stat = .{};
    defer fa.deinit(gpa);
    var fj: Stat = .{};
    defer fj.deinit(gpa);
    var fp: Stat = .{};
    defer fp.deinit(gpa);
    ck = 0;
    for (0..20) |k| try b.jumpTo(if (k % 2 == 0) head_a else head_b, &fj, &fp, &fa, &ck);
    fa.line("R27    A <-> B switch total");
    std.debug.print("  {d}/20 switches via a checkpoint\n", .{ck});

    // ================================================================ merge B -> A
    try b.jumpTo(head_a, &fj, &fp, &fa, &ck);
    const tm0 = nowNs();
    const mr = try b.t.merge(head_b, false);
    const tm1 = nowNs();
    {
        const q = try hist.materialize(&b.t.doc, gpa);
        b.p.deinit(gpa);
        b.p = q;
        try b.t.resync(&b.p);
    }
    const tm2 = nowNs();
    std.debug.print("  merge B into A: {d} keys applied, {d} conflicts (A kept), {d:.1} ms merge + {d:.1} ms rebuild\n", .{ mr.applied, mr.conflicts, @as(f64, @floatFromInt(tm1 - tm0)) / 1e6, @as(f64, @floatFromInt(tm2 - tm1)) / 1e6 });
    if (b.verify) {
        while (b.expect.items.len <= b.t.head) try b.expect.append(gpa, hist.zero);
        b.expect.items[b.t.head] = try canonHash(gpa, &b.p);
        // the merge undoes exactly
        var sx: Stat = .{};
        defer sx.deinit(gpa);
        try b.jumpTo(head_a, &sx, &sx, &sx, &ck);
        try b.jumpTo(mr.node, &sx, &sx, &sx, &ck);
    }
    const merged_head = b.t.head;

    // ================================================================ disk + GC
    std.debug.print("\nOn disk (history/pack + history/nodes)\n", .{});
    const total_before = b.t.store.pack.items.len + b.t.nodesBytes();
    std.debug.print("  everything ({d} nodes, 2 forks + merge):  {d:.1} KiB   ({d} objects, {d} dedup hits)\n", .{ b.t.nodes.items.len, kib(total_before), b.t.store.index.count(), b.t.store.dedup_hits });
    if (out_dir.len > 0) {
        var nodes: hist.Buf = .empty;
        defer nodes.deinit(gpa);
        try b.t.writeNodes(gpa, &nodes);
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, out_dir) catch {};
        var pb: [512]u8 = undefined;
        const t0 = nowNs();
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/pack", .{out_dir}), .data = b.t.store.pack.items });
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/nodes", .{out_dir}), .data = nodes.items });
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/project.json", .{out_dir}), .data = cur_json });
        std.debug.print("  written to {s} in {d:.1} ms\n", .{ out_dir, @as(f64, @floatFromInt(nowNs() - t0)) / 1e6 });
    }
    var keep = [_]u32{ merged_head, head_b };
    const g1 = try b.t.gc(&keep);
    std.debug.print("  GC keeping both forks + merge:  {d} -> {d} nodes, pack {d:.1} -> {d:.1} KiB (drops amended-away ops)\n", .{ g1.nodes_before, g1.nodes_after, kib(g1.bytes_before), kib(g1.bytes_after) });
    var keep1 = [_]u32{keep[0]};
    const g2 = try b.t.gc(&keep1);
    std.debug.print("  GC dropping fork B:              {d} -> {d} nodes, pack {d:.1} -> {d:.1} KiB\n", .{ g2.nodes_before, g2.nodes_after, kib(g2.bytes_before), kib(g2.bytes_after) });
    if (b.verify) {
        var sx: Stat = .{};
        defer sx.deinit(gpa);
        // after GC the survivors still round-trip (ids renumbered: re-check against fresh hashes)
        const h0 = try canonHash(gpa, &b.p);
        const mh = b.t.head;
        try b.jumpTo(0, &sx, &sx, &sx, &ck);
        b.verify = false;
        try b.jumpTo(mh, &sx, &sx, &sx, &ck);
        if (!std.mem.eql(u8, &h0, &(try canonHash(gpa, &b.p)))) return error.VerifyFailed;
        std.debug.print("  verify: every jump matched the recorded project (canonical BLAKE3)\n", .{});
    }
}
