//! R27 history, the DAG: one node per undo step (parent, forward ops, exact inverse ops, label,
//! time, optionally a checkpoint). A node with several children is a fork point; forks are
//! internal for now (no UI; H3). Moving between any two nodes walks inverse ops up to their
//! common ancestor and forward ops down, or loads the target's nearest available checkpoint and
//! replays forward, whichever is cheaper. The live Project follows by `doc.materializeInto`.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../root.zig");
const schema = core.schema;
const doc = @import("doc.zig");
const store_mod = @import("store.zig");
const P = core.project;
const Allocator = std.mem.Allocator;
const Buf = doc.Buf;
const Doc = doc.Doc;
const Store = store_mod.Store;
pub const Hash = store_mod.Hash;
const zero = store_mod.zero;

pub const nil: u32 = std.math.maxInt(u32);

/// Debug builds check every record: after the scoped ops, a full diff of the document against
/// the Project must be empty (the scoped diff missed nothing).
pub var verify_scoped: bool = builtin.mode == .Debug;

pub const Node = struct {
    parent: u32 = nil,
    /// Second parent of a merge node (a fork's changes brought back); ops are against `parent`.
    merge: u32 = nil,
    fwd: Hash = zero,
    inv: Hash = zero,
    ckpt: Hash = zero,
    has_ckpt: bool = false,
    /// A change made outside History (e.g. media registered by io) folded in as its own node; it
    /// is not an undo step of its own (History keeps it off the undo stack).
    silent: bool = false,
    op_bytes: u32 = 0,
    /// Redo target inside the tree (the child visited last); not persisted.
    last_child: u32 = nil,
    depth: u32 = 0,
    time_ms: i64 = 0,
    next_id: u64 = 0,
    label: [24]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn labelSlice(n: *const Node) []const u8 {
        return n.label[0..n.label_len];
    }
    pub fn setLabel(n: *Node, s: []const u8) void {
        const l = @min(s.len, n.label.len);
        @memcpy(n.label[0..l], s[0..l]);
        @memset(n.label[l..], 0);
        n.label_len = @intCast(l);
    }

    /// On-disk record (`nodes.log`): magic "N7", id, parent, merge, fwd, inv, ckpt, flags,
    /// depth, time, next id, op bytes, label len, label[24], crc32 of everything before it.
    pub const disk_size = 2 + 4 * 3 + 16 * 3 + 1 + 4 + 8 + 8 + 4 + 1 + 24 + 4;
    pub const magic = "N7";

    pub fn encode(n: *const Node, id: u32) [disk_size]u8 {
        var b: [disk_size]u8 = undefined;
        var w: usize = 0;
        const put = struct {
            fn f(buf: []u8, at: *usize, bytes: []const u8) void {
                @memcpy(buf[at.*..][0..bytes.len], bytes);
                at.* += bytes.len;
            }
        }.f;
        put(&b, &w, magic);
        put(&b, &w, &std.mem.toBytes(std.mem.nativeToLittle(u32, id)));
        put(&b, &w, &std.mem.toBytes(std.mem.nativeToLittle(u32, n.parent)));
        put(&b, &w, &std.mem.toBytes(std.mem.nativeToLittle(u32, n.merge)));
        put(&b, &w, &n.fwd);
        put(&b, &w, &n.inv);
        put(&b, &w, &n.ckpt);
        b[w] = @as(u8, @intFromBool(n.has_ckpt)) | (@as(u8, @intFromBool(n.silent)) << 1);
        w += 1;
        put(&b, &w, &std.mem.toBytes(std.mem.nativeToLittle(u32, n.depth)));
        put(&b, &w, &std.mem.toBytes(std.mem.nativeToLittle(i64, n.time_ms)));
        put(&b, &w, &std.mem.toBytes(std.mem.nativeToLittle(u64, n.next_id)));
        put(&b, &w, &std.mem.toBytes(std.mem.nativeToLittle(u32, n.op_bytes)));
        b[w] = n.label_len;
        w += 1;
        put(&b, &w, &n.label);
        std.mem.writeInt(u32, b[w..][0..4], std.hash.Crc32.hash(b[0..w]), .little);
        return b;
    }

    /// Null = torn or corrupt.
    pub fn decode(b: []const u8) ?struct { id: u32, node: Node } {
        if (b.len < disk_size or !std.mem.eql(u8, b[0..2], magic)) return null;
        if (std.hash.Crc32.hash(b[0 .. disk_size - 4]) != std.mem.readInt(u32, b[disk_size - 4 ..][0..4], .little)) return null;
        const u = struct {
            fn r(x: []const u8, at: usize, comptime T: type) T {
                return std.mem.readInt(T, x[at..][0..@sizeOf(T)], .little);
            }
        }.r;
        var n: Node = .{};
        n.parent = u(b, 6, u32);
        n.merge = u(b, 10, u32);
        n.fwd = b[14..30].*;
        n.inv = b[30..46].*;
        n.ckpt = b[46..62].*;
        n.has_ckpt = b[62] & 1 != 0;
        n.silent = b[62] & 2 != 0;
        n.depth = u(b, 63, u32);
        n.time_ms = u(b, 67, i64);
        n.next_id = u(b, 75, u64);
        n.op_bytes = u(b, 83, u32);
        n.label_len = @min(b[87], 24);
        n.label = b[88..112].*;
        return .{ .id = u(b, 2, u32), .node = n };
    }
};

pub const JumpStats = struct {
    ops_applied: usize = 0,
    nodes_walked: usize = 0,
    used_ckpt: bool = false,
    mode: doc.Mode = .none,
};

/// D129 tiers (store.zig): how many newest nodes stay hot, how many go in one warm segment,
/// from how far back warm segments are merged into cold ones (and how many at a time).
pub const Policy = struct {
    hot_nodes: u32 = 512,
    warm_nodes: u32 = 256,
    cold_after: u32 = 4096,
    cold_merge: u32 = 8,
};

pub const Tree = struct {
    gpa: Allocator,
    store: Store,
    nodes: std.ArrayList(Node) = .empty,
    doc: Doc,
    head: u32 = 0,
    /// A checkpoint every K steps along any branch (and at the root).
    ckpt_every: u32 = 64,
    /// Steps of replay one checkpoint load is worth (cost model for jumps).
    ckpt_cost: u32 = 300,
    /// A copy of the Project the document holds, so a record encodes only the tracks that
    /// changed. Null = unknown: the next record diffs the whole project.
    shadow: ?P.Project = null,
    /// false = always diff the whole project (the slow reference path).
    scoped: bool = true,
    policy: Policy = .{},
    /// Nodes below this id are sealed into warm/cold segments.
    sealed_upto: u32 = 0,
    /// Checkpoint manifest -> the bucket objects it names (cached for tiering).
    ckpt_refs: std.AutoHashMapUnmanaged(Hash, []Hash) = .empty,
    /// Persistence bookkeeping: nodes `< written` are on disk unless listed in `rewrite`.
    written: u32 = 0,
    rewrite: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    doc_live_at_compact: usize = 0,
    records_since_compact: u32 = 0,

    pub fn init(gpa: Allocator, p: *const P.Project) !Tree {
        var t: Tree = .{ .gpa = gpa, .store = .{ .gpa = gpa }, .doc = .init(gpa) };
        errdefer t.deinit();
        var fwd: Buf = .empty;
        defer fwd.deinit(gpa);
        _ = try doc.diffProject(&t.doc, gpa, p, &fwd);
        _ = try doc.apply(&t.doc, gpa, fwd.items, null, null, null);
        var n: Node = .{ .next_id = p.next_id, .fwd = try t.store.put(fwd.items), .op_bytes = @intCast(fwd.items.len) };
        n.ckpt = try t.writeCheckpoint();
        n.has_ckpt = true;
        n.setLabel("open");
        try t.nodes.append(gpa, n);
        try t.resync(p);
        return t;
    }

    /// An empty tree for loading (persist.zig fills nodes and store, then calls `seat`).
    pub fn initEmpty(gpa: Allocator) Tree {
        return .{ .gpa = gpa, .store = .{ .gpa = gpa }, .doc = .init(gpa) };
    }

    pub fn deinit(t: *Tree) void {
        if (t.shadow) |*sh| sh.deinit(t.gpa);
        t.store.deinit();
        t.nodes.deinit(t.gpa);
        t.doc.deinit();
        var it = t.ckpt_refs.valueIterator();
        while (it.next()) |v| t.gpa.free(v.*);
        t.ckpt_refs.deinit(t.gpa);
        t.rewrite.deinit(t.gpa);
    }

    // ---- shadow

    /// The shadow now equals `p`: clone only the tracks that differ.
    pub fn resync(t: *Tree, p: *const P.Project) !void {
        if (!t.scoped) return;
        const gpa = t.gpa;
        var sh = t.shadow orelse {
            t.shadow = try p.clone(gpa);
            return;
        };
        t.shadow = null;
        errdefer sh.deinit(gpa);
        var nt: std.ArrayList(P.Track) = .empty;
        errdefer {
            for (nt.items) |*x| x.deinitLists(gpa);
            nt.deinit(gpa);
        }
        try nt.ensureTotalCapacity(gpa, p.tracks.items.len);
        for (p.tracks.items) |*tr| {
            if (sh.trackIndex(tr.id)) |i| if (doc.sameTrack(&sh.tracks.items[i], tr)) {
                nt.appendAssumeCapacity(sh.tracks.items[i]);
                sh.tracks.items[i] = .{ .id = tr.id }; // moved
                continue;
            };
            nt.appendAssumeCapacity(try tr.cloneLists(gpa));
        }
        var q = p.*;
        q.tracks = nt;
        q.media = try p.media.clone(gpa);
        errdefer q.media.deinit(gpa);
        q.sources = try p.sources.clone(gpa);
        errdefer q.sources.deinit(gpa);
        q.scenes = try p.scenes.clone(gpa);
        errdefer q.scenes.deinit(gpa);
        q.locators = try p.locators.clone(gpa);
        sh.deinit(gpa);
        t.shadow = q;
    }

    pub fn invalidate(t: *Tree) void {
        if (t.shadow) |*sh| sh.deinit(t.gpa);
        t.shadow = null;
    }

    /// Ops from the document's state to `p` (scoped when the shadow is known).
    pub fn diffNow(t: *Tree, p: *const P.Project, out: *Buf) !usize {
        return if (t.shadow) |*sh| try doc.diffScoped(t.gpa, sh, p, out) else try doc.diffProject(&t.doc, t.gpa, p, out);
    }

    fn checkFull(t: *Tree, p: *const P.Project) !void {
        if (!verify_scoped) return;
        var rest: Buf = .empty;
        defer rest.deinit(t.gpa);
        if (try doc.diffProject(&t.doc, t.gpa, p, &rest) != 0) {
            const txt = doc.opsText(t.gpa, rest.items, 12) catch "";
            defer t.gpa.free(txt);
            std.log.err("history: the scoped diff missed changes the full diff sees:\n{s}", .{txt});
            return error.HistoryMismatch;
        }
    }

    // ---- recording

    /// Does the next edit start a new branch (the head already has a child)?
    pub fn forking(t: *const Tree) bool {
        return t.nodes.items[t.head].last_child != nil;
    }

    fn sinceCkpt(t: *const Tree, id: u32) u32 {
        var x = id;
        var n: u32 = 0;
        while (x != nil) : (x = t.nodes.items[x].parent) {
            if (t.ckptAvailable(x)) return n;
            n += 1;
        }
        return n;
    }

    pub fn ckptAvailable(t: *const Tree, id: u32) bool {
        const n = &t.nodes.items[id];
        return n.has_ckpt and t.store.has(n.ckpt);
    }

    /// Record the step that turned the head's state into `p` as a new child of the head, even
    /// when nothing changed (an empty step undoes to the same state, like a snapshot did).
    pub fn record(t: *Tree, p: *const P.Project, label: []const u8, time_ms: i64, silent: bool) !u32 {
        const gpa = t.gpa;
        var fwd: Buf = .empty;
        defer fwd.deinit(gpa);
        _ = try t.diffNow(p, &fwd);
        return t.recordOps(p, fwd.items, label, time_ms, silent);
    }

    /// `record` with the forward ops already computed (`diffNow`).
    pub fn recordOps(t: *Tree, p: *const P.Project, fwd: []const u8, label: []const u8, time_ms: i64, silent: bool) !u32 {
        const gpa = t.gpa;
        var inv: Buf = .empty;
        defer inv.deinit(gpa);
        _ = try doc.apply(&t.doc, gpa, fwd, &inv, null, null);
        try t.checkFull(p);
        try t.resync(p);
        const par = &t.nodes.items[t.head];
        var n: Node = .{
            .parent = t.head,
            .fwd = try t.store.put(fwd),
            .inv = try t.store.put(inv.items),
            .op_bytes = @intCast(fwd.len),
            .depth = par.depth + 1,
            .time_ms = time_ms,
            .next_id = p.next_id,
            .silent = silent,
        };
        n.setLabel(label);
        if (t.sinceCkpt(t.head) + 1 >= t.ckpt_every) {
            n.ckpt = try t.writeCheckpoint();
            n.has_ckpt = true;
        }
        const id: u32 = @intCast(t.nodes.items.len);
        try t.nodes.append(gpa, n);
        t.nodes.items[t.head].last_child = id;
        t.head = id;
        t.records_since_compact += 1;
        if (t.records_since_compact >= 256) try t.maybeCompact();
        return id;
    }

    /// R27 H4: record `fwd` (ops computed on the documents: a merge, a cherry-pick) as a new
    /// child of the head, `merge_parent` its second parent (or nil), and bring the live Project
    /// `p` (equal to the head's state) along, rebuilding only what the ops touched.
    pub fn recordApplied(t: *Tree, fwd: []const u8, merge_parent: u32, label: []const u8, time_ms: i64, p: *P.Project) !u32 {
        const gpa = t.gpa;
        var inv: Buf = .empty;
        defer inv.deinit(gpa);
        var values: Buf = .empty;
        defer values.deinit(gpa);
        var touch: doc.Touch = .{};
        defer touch.deinit(gpa);
        _ = try doc.apply(&t.doc, gpa, fwd, &inv, &values, &touch);
        errdefer {
            // the document moved but no node says so: back to the head's state
            _ = doc.apply(&t.doc, gpa, inv.items, null, null, null) catch {};
            t.invalidate();
        }
        _ = try doc.materializeInto(&t.doc, gpa, p, &touch, values.items);
        try t.resync(p);
        const par = &t.nodes.items[t.head];
        var n: Node = .{
            .parent = t.head,
            .merge = merge_parent,
            .fwd = try t.store.put(fwd),
            .inv = try t.store.put(inv.items),
            .op_bytes = @intCast(fwd.len),
            .depth = par.depth + 1,
            .time_ms = time_ms,
            .next_id = t.doc.next_id,
        };
        n.setLabel(label);
        if (t.sinceCkpt(t.head) + 1 >= t.ckpt_every) {
            n.ckpt = try t.writeCheckpoint();
            n.has_ckpt = true;
        }
        const id: u32 = @intCast(t.nodes.items.len);
        try t.nodes.append(gpa, n);
        t.nodes.items[t.head].last_child = id;
        t.head = id;
        return id;
    }

    /// Coalesce: fold the change from the head's state to `p` into the head node (one knob drag
    /// = one step). The old op objects become garbage (dropped when their tier is sealed).
    /// Rename the head step (written again to nodes.log with the next batch).
    pub fn relabelHead(t: *Tree, label: []const u8) void {
        if (t.head == 0) return;
        t.nodes.items[t.head].setLabel(label);
        if (t.head < t.written) t.rewrite.put(t.gpa, t.head, {}) catch {};
    }

    pub fn amend(t: *Tree, p: *const P.Project) !void {
        const gpa = t.gpa;
        if (t.head == 0) {
            _ = try t.record(p, "edit", 0, false);
            return;
        }
        var fwd2: Buf = .empty;
        defer fwd2.deinit(gpa);
        _ = try t.diffNow(p, &fwd2);
        if (fwd2.items.len == 0) {
            t.nodes.items[t.head].next_id = p.next_id;
            return;
        }
        var inv2: Buf = .empty;
        defer inv2.deinit(gpa);
        _ = try doc.apply(&t.doc, gpa, fwd2.items, &inv2, null, null);
        try t.checkFull(p);
        try t.resync(p);
        const n = &t.nodes.items[t.head];
        const f0 = try t.store.get(gpa, n.fwd);
        defer gpa.free(f0);
        const inv0 = try t.store.get(gpa, n.inv);
        defer gpa.free(inv0);
        var f: Buf = .empty;
        defer f.deinit(gpa);
        try f.appendSlice(gpa, f0);
        try f.appendSlice(gpa, fwd2.items);
        var iv: Buf = .empty;
        defer iv.deinit(gpa);
        try iv.appendSlice(gpa, inv2.items);
        try iv.appendSlice(gpa, inv0);
        const nf = try t.store.put(f.items);
        const ni = try t.store.put(iv.items);
        const ck = if (n.has_ckpt) try t.writeCheckpoint() else zero;
        const nn = &t.nodes.items[t.head];
        nn.fwd = nf;
        nn.inv = ni;
        nn.op_bytes = @intCast(f.items.len);
        nn.next_id = p.next_id;
        if (nn.has_ckpt) nn.ckpt = ck;
        if (t.head < t.written) try t.rewrite.put(gpa, t.head, {});
    }

    /// Rebuild the document in a fresh arena when edits have left it mostly garbage.
    fn maybeCompact(t: *Tree) !void {
        t.records_since_compact = 0;
        const cap = t.doc.arena.queryCapacity();
        const live = t.doc.liveBytes();
        if (cap < 4 * live + (1 << 20)) return;
        const c = try t.doc.copy(t.gpa);
        t.doc.deinit();
        t.doc = c;
    }

    // ---- moving

    fn applyObj(t: *Tree, h: Hash, values: *Buf, touch: *doc.Touch, st: *JumpStats) !void {
        const ops = try t.store.get(t.gpa, h);
        defer t.gpa.free(ops);
        _ = try doc.apply(&t.doc, t.gpa, ops, null, values, touch);
        st.ops_applied += ops.len;
        st.nodes_walked += 1;
    }

    pub fn lca(t: *const Tree, a: u32, b: u32) u32 {
        var x = a;
        var y = b;
        while (x != y) {
            if (t.nodes.items[x].depth >= t.nodes.items[y].depth) x = t.nodes.items[x].parent else y = t.nodes.items[y].parent;
        }
        return x;
    }

    /// Move the document to `target`. With `p` (the live Project, equal to the head's state),
    /// bring it along, rebuilding only what the move touched.
    pub fn jump(t: *Tree, target: u32, p: ?*P.Project) !JumpStats {
        var st: JumpStats = .{};
        if (target == t.head) return st;
        const gpa = t.gpa;
        var values: Buf = .empty;
        defer values.deinit(gpa);
        var touch: doc.Touch = .{};
        defer touch.deinit(gpa);
        // a move that fails half-way (no memory, a lost object) leaves the document at the head
        const from = t.head;
        errdefer {
            t.seat(from) catch {};
            t.invalidate();
        }
        const c = t.lca(t.head, target);
        const up = t.nodes.items[t.head].depth - t.nodes.items[c].depth;
        const down = t.nodes.items[target].depth - t.nodes.items[c].depth;
        var path: std.ArrayList(u32) = .empty;
        defer path.deinit(gpa);
        var stop = c;
        // nearest available checkpoint of the target (and how far it is)
        var a = target;
        var dist: u32 = 0;
        while (a != nil and !t.ckptAvailable(a)) : (a = t.nodes.items[a].parent) dist += 1;
        if (a != nil and dist + t.ckpt_cost < up + down) {
            const d = try loadCheckpoint(gpa, &t.store, t.nodes.items[a].ckpt);
            t.doc.deinit();
            t.doc = d;
            st.used_ckpt = true;
            touch.global = true;
            touch.structural = true;
            stop = a;
        } else {
            var x = t.head;
            while (x != c) : (x = t.nodes.items[x].parent) try t.applyObj(t.nodes.items[x].inv, &values, &touch, &st);
        }
        var y = target;
        while (y != stop) : (y = t.nodes.items[y].parent) try path.append(gpa, y);
        var k = path.items.len;
        var prev = stop;
        while (k > 0) {
            k -= 1;
            try t.applyObj(t.nodes.items[path.items[k]].fwd, &values, &touch, &st);
            t.nodes.items[prev].last_child = path.items[k];
            prev = path.items[k];
        }
        t.head = target;
        if (p) |pp| {
            st.mode = try doc.materializeInto(&t.doc, gpa, pp, &touch, values.items);
            try t.resync(pp);
        }
        // without `p` the shadow is left as is: the caller jumps back, or invalidates
        return st;
    }

    /// D133: every media entry the history holds anywhere (the head's document, and every
    /// step's forward and inverse ops: what a step removed or replaced is in its inverse), one
    /// per id and path. Reads every op object once (a few ms per thousand steps).
    pub fn mediaEver(t: *Tree, gpa: Allocator) ![]P.Media {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var maps: std.StringHashMapUnmanaged(doc.Map) = .empty;
        var out: std.ArrayList(P.Media) = .empty;
        errdefer out.deinit(gpa);
        var it = t.doc.maps.iterator();
        while (it.next()) |e| if (std.mem.startsWith(u8, e.key_ptr.*, "media:")) {
            var m: doc.Map = .empty;
            var fi = e.value_ptr.iterator();
            while (fi.next()) |f| try m.put(a, try a.dupe(u8, f.key_ptr.*), try a.dupe(u8, f.value_ptr.*));
            try maps.put(a, try a.dupe(u8, e.key_ptr.*), m);
            try emitMedia(gpa, a, &out, &m);
        };
        var hit: std.StringHashMapUnmanaged(void) = .empty;
        for (t.nodes.items[1..]) |n| for ([_]Hash{ n.fwd, n.inv }) |h| {
            if (std.mem.eql(u8, &h, &zero)) continue;
            const ops = t.store.get(gpa, h) catch continue; // a lost object: the rest still counts
            defer gpa.free(ops);
            hit.clearRetainingCapacity();
            var r: schema.Reader = .{ .b = ops };
            while (!r.done()) switch (try r.byte()) {
                'S' => {
                    const map = try r.str();
                    const key = try r.str();
                    const val = try doc.valueRaw(&r);
                    if (!std.mem.startsWith(u8, map, "media:")) continue;
                    const gm = try maps.getOrPut(a, map);
                    if (!gm.found_existing) {
                        gm.key_ptr.* = try a.dupe(u8, map);
                        gm.value_ptr.* = .empty;
                    }
                    try gm.value_ptr.put(a, try a.dupe(u8, key), try a.dupe(u8, val));
                    try hit.put(a, gm.key_ptr.*, {});
                },
                'D' => {
                    _ = try r.str();
                    _ = try r.str();
                },
                'R', 'X' => _ = try r.str(),
                'O' => {
                    _ = try r.str();
                    _ = try doc.listRaw(&r);
                },
                'N' => _ = try r.int(u64),
                else => return error.Corrupt,
            };
            var ti = hit.keyIterator();
            while (ti.next()) |k| try emitMedia(gpa, a, &out, maps.getPtr(k.*).?);
        };
        return out.toOwnedSlice(gpa);
    }

    /// Put the document at `id` from scratch: the nearest available checkpoint, then forward ops.
    pub fn seat(t: *Tree, id: u32) !void {
        const gpa = t.gpa;
        var a = id;
        var path: std.ArrayList(u32) = .empty;
        defer path.deinit(gpa);
        while (a != nil and !t.ckptAvailable(a)) : (a = t.nodes.items[a].parent) try path.append(gpa, a);
        var d: Doc = if (a != nil) try loadCheckpoint(gpa, &t.store, t.nodes.items[a].ckpt) else .init(gpa);
        errdefer d.deinit();
        var k = path.items.len;
        while (k > 0) {
            k -= 1;
            const ops = try t.store.get(gpa, t.nodes.items[path.items[k]].fwd);
            defer gpa.free(ops);
            _ = try doc.apply(&d, gpa, ops, null, null, null);
        }
        t.doc.deinit();
        t.doc = d;
        t.head = id;
        t.invalidate();
    }

    /// The Project at the head (a full rebuild).
    pub fn materializeHead(t: *Tree) !P.Project {
        return doc.materialize(&t.doc, t.gpa);
    }

    // ---- merge ("bring this fork's change back"; H4 builds on it)

    fn touched(t: *Tree, from: u32, to_anc: u32, keys: *std.StringHashMapUnmanaged(void), maps: *std.StringHashMapUnmanaged(void), arena: Allocator) !void {
        var x = from;
        while (x != to_anc) : (x = t.nodes.items[x].parent) {
            const ops = try t.store.get(arena, t.nodes.items[x].fwd);
            var r: schema.Reader = .{ .b = ops };
            while (!r.done()) switch (try r.byte()) {
                'S', 'D' => |tag| {
                    const map = try r.str();
                    const key = try r.str();
                    if (tag == 'S') _ = try doc.valueRaw(&r);
                    try maps.put(arena, map, {});
                    try keys.put(arena, try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ map, key }), {});
                },
                'R' => {
                    const map = try r.str();
                    try maps.put(arena, map, {});
                    try keys.put(arena, try std.fmt.allocPrint(arena, "{s}\x00*", .{map}), {});
                },
                'O', 'X' => |tag| {
                    const list = try r.str();
                    if (tag == 'O') _ = try doc.listRaw(&r);
                    try keys.put(arena, try std.fmt.allocPrint(arena, "\x01{s}", .{list}), {});
                },
                'N' => _ = try r.int(u64),
                else => return error.Corrupt,
            };
        }
    }

    pub const MergeResult = struct { node: u32, applied: usize, conflicts: usize };

    /// Three-way, field-level: every key the fork `src` changed since its common ancestor with
    /// the head is set to the fork's value, as one new node (parents: head, src). A key both
    /// sides changed is a conflict: the head keeps its value unless `theirs`. The live Project
    /// is not touched (call `jump`-style sync after, or `materializeHead`).
    pub fn merge(t: *Tree, src: u32, theirs: bool) !MergeResult {
        const gpa = t.gpa;
        var arena_s: std.heap.ArenaAllocator = .init(gpa);
        defer arena_s.deinit();
        const ar = arena_s.allocator();
        const head = t.head;
        t.invalidate();
        const c = t.lca(head, src);
        var src_keys: std.StringHashMapUnmanaged(void) = .empty;
        var src_maps: std.StringHashMapUnmanaged(void) = .empty;
        var head_keys: std.StringHashMapUnmanaged(void) = .empty;
        var head_maps: std.StringHashMapUnmanaged(void) = .empty;
        try t.touched(src, c, &src_keys, &src_maps, ar);
        try t.touched(head, c, &head_keys, &head_maps, ar);

        _ = try t.jump(src, null);
        var ops: Buf = .empty;
        defer ops.deinit(gpa);
        var conflicts: usize = 0;
        var ki = src_keys.keyIterator();
        while (ki.next()) |kp| {
            const k = kp.*;
            if (k[0] == 1) {
                const list = k[1..];
                if (head_keys.contains(k) and !theirs) {
                    conflicts += 1;
                    continue;
                }
                if (t.doc.lists.get(list)) |body| {
                    try ops.append(gpa, 'O');
                    try doc.putStr(gpa, &ops, list);
                    try ops.appendSlice(gpa, body);
                } else {
                    try ops.append(gpa, 'X');
                    try doc.putStr(gpa, &ops, list);
                }
                continue;
            }
            const z = std.mem.indexOfScalar(u8, k, 0).?;
            const map = k[0..z];
            const key = k[z + 1 ..];
            const clash = if (std.mem.eql(u8, key, "*")) head_maps.contains(map) else (head_keys.contains(k) or head_keys.contains(try std.fmt.allocPrint(ar, "{s}\x00*", .{map})));
            if (clash and !theirs) {
                conflicts += 1;
                continue;
            }
            const m = t.doc.maps.getPtr(map);
            if (std.mem.eql(u8, key, "*")) {
                if (m == null) {
                    try ops.append(gpa, 'R');
                    try doc.putStr(gpa, &ops, map);
                }
                continue;
            }
            if (m) |mm| if (mm.get(key)) |v| {
                try ops.append(gpa, 'S');
                try doc.putStr(gpa, &ops, map);
                try doc.putStr(gpa, &ops, key);
                try ops.appendSlice(gpa, v);
                continue;
            };
            try ops.append(gpa, 'D');
            try doc.putStr(gpa, &ops, map);
            try doc.putStr(gpa, &ops, key);
        }
        const src_next = t.doc.next_id;
        _ = try t.jump(head, null);
        if (src_next > t.doc.next_id) {
            try ops.append(gpa, 'N');
            try doc.putU64(gpa, &ops, src_next);
        }
        var inv: Buf = .empty;
        defer inv.deinit(gpa);
        _ = try doc.apply(&t.doc, gpa, ops.items, &inv, null, null);
        const par = &t.nodes.items[head];
        var n: Node = .{
            .parent = head,
            .merge = src,
            .fwd = try t.store.put(ops.items),
            .inv = try t.store.put(inv.items),
            .op_bytes = @intCast(ops.items.len),
            .depth = par.depth + 1,
            .next_id = t.doc.next_id,
        };
        n.setLabel("merge fork");
        const id: u32 = @intCast(t.nodes.items.len);
        try t.nodes.append(gpa, n);
        t.nodes.items[head].last_child = id;
        t.head = id;
        return .{ .node = id, .applied = src_keys.count() - conflicts, .conflicts = conflicts };
    }

    // ---- checkpoints

    const Entry = struct { name: []const u8, is_list: bool };
    fn lessEntry(_: void, a: Entry, b: Entry) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
    fn lessStr(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    /// Write the whole document as content-addressed buckets plus a manifest; returns the
    /// manifest hash. Buckets that exist already (any earlier checkpoint, any fork) cost nothing.
    pub fn writeCheckpoint(t: *Tree) !Hash {
        const gpa = t.gpa;
        const d = &t.doc;
        var groups: std.AutoArrayHashMapUnmanaged(u64, std.ArrayList(Entry)) = .empty;
        defer {
            for (groups.values()) |*g| g.deinit(gpa);
            groups.deinit(gpa);
        }
        var it = d.maps.iterator();
        while (it.next()) |e| {
            const g = try groups.getOrPut(gpa, doc.bucketOf(e.key_ptr.*, e.value_ptr));
            if (!g.found_existing) g.value_ptr.* = .empty;
            try g.value_ptr.append(gpa, .{ .name = e.key_ptr.*, .is_list = false });
        }
        var li = d.lists.keyIterator();
        while (li.next()) |k| {
            const g = try groups.getOrPut(gpa, doc.bucketOf(k.*, null));
            if (!g.found_existing) g.value_ptr.* = .empty;
            try g.value_ptr.append(gpa, .{ .name = k.*, .is_list = true });
        }
        const Pair = struct { key: u64, h: Hash };
        var pairs: std.ArrayList(Pair) = .empty;
        defer pairs.deinit(gpa);
        var b: Buf = .empty;
        defer b.deinit(gpa);
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(gpa);
        for (groups.keys(), groups.values()) |gk, *g| {
            std.mem.sort(Entry, g.items, {}, lessEntry);
            b.clearRetainingCapacity();
            for (g.items) |e| {
                if (e.is_list) {
                    try b.append(gpa, 'L');
                    try doc.putStr(gpa, &b, e.name);
                    try b.appendSlice(gpa, d.lists.get(e.name).?);
                    continue;
                }
                const m = d.maps.getPtr(e.name).?;
                keys.clearRetainingCapacity();
                var ki = m.keyIterator();
                while (ki.next()) |k| try keys.append(gpa, k.*);
                std.mem.sort([]const u8, keys.items, {}, lessStr);
                try b.append(gpa, 'M');
                try doc.putStr(gpa, &b, e.name);
                try doc.putU32(gpa, &b, @intCast(keys.items.len));
                for (keys.items) |k| {
                    try doc.putStr(gpa, &b, k);
                    try b.appendSlice(gpa, m.get(k).?);
                }
            }
            try pairs.append(gpa, .{ .key = gk, .h = try t.store.put(b.items) });
        }
        std.mem.sort(Pair, pairs.items, {}, struct {
            fn f(_: void, x: Pair, y: Pair) bool {
                return x.key < y.key;
            }
        }.f);
        b.clearRetainingCapacity();
        try b.append(gpa, 'C');
        try doc.putU64(gpa, &b, d.next_id);
        try doc.putU32(gpa, &b, @intCast(pairs.items.len));
        for (pairs.items) |x| {
            try doc.putU64(gpa, &b, x.key);
            try b.appendSlice(gpa, &x.h);
        }
        const mh = try t.store.put(b.items);
        if (!t.ckpt_refs.contains(mh)) {
            const hs = try gpa.alloc(Hash, pairs.items.len);
            for (pairs.items, hs) |x, *h| h.* = x.h;
            try t.ckpt_refs.put(gpa, mh, hs);
        }
        return mh;
    }

    /// The bucket objects a checkpoint manifest names (cached).
    pub fn ckptBuckets(t: *Tree, mh: Hash) ![]const Hash {
        if (t.ckpt_refs.get(mh)) |v| return v;
        const man = try t.store.get(t.gpa, mh);
        defer t.gpa.free(man);
        var r: schema.Reader = .{ .b = man };
        if (try r.byte() != 'C') return error.Corrupt;
        _ = try r.int(u64);
        const n = try r.int(u32);
        const hs = try t.gpa.alloc(Hash, n);
        errdefer t.gpa.free(hs);
        for (hs) |*h| {
            _ = try r.int(u64);
            h.* = (try r.take(16))[0..16].*;
        }
        try t.ckpt_refs.put(t.gpa, mh, hs);
        return hs;
    }

    // ---- D129 tiers

    fn addNodeObjects(t: *Tree, id: u32, out: *std.AutoArrayHashMapUnmanaged(Hash, void), with_ckpt: bool) !void {
        const n = &t.nodes.items[id];
        try out.put(t.gpa, n.fwd, {});
        if (n.parent != nil) try out.put(t.gpa, n.inv, {});
        if (with_ckpt and t.ckptAvailable(id)) {
            try out.put(t.gpa, n.ckpt, {});
            for (try t.ckptBuckets(n.ckpt)) |h| try out.put(t.gpa, h, {});
        }
    }

    /// The objects nodes `>= from` need (the hot set after sealing below `from`).
    fn liveFrom(t: *Tree, from: u32, out: *std.AutoHashMapUnmanaged(Hash, void)) !void {
        var tmp: std.AutoArrayHashMapUnmanaged(Hash, void) = .empty;
        defer tmp.deinit(t.gpa);
        for (from..t.nodes.items.len) |i| try t.addNodeObjects(@intCast(i), &tmp, true);
        for (tmp.keys()) |h| try out.put(t.gpa, h, {});
    }

    pub const TierWork = enum { none, seal, merge };

    /// The next tier job due under `policy`, built (raw) and ready to compress; null = none.
    pub fn nextTierJob(t: *Tree) !?store_mod.SealJob {
        const gpa = t.gpa;
        const n: u32 = @intCast(t.nodes.items.len);
        const pol = t.policy;
        // warm: seal the oldest unsealed `warm_nodes` beyond the hot window
        if (n > t.sealed_upto and n - t.sealed_upto >= pol.hot_nodes + pol.warm_nodes) {
            const first = t.sealed_upto;
            const last = first + pol.warm_nodes;
            var objs: std.AutoArrayHashMapUnmanaged(Hash, void) = .empty;
            defer objs.deinit(gpa);
            for (first..last) |i| try t.addNodeObjects(@intCast(i), &objs, true);
            // an object newer nodes still name (an unchanged checkpoint bucket) stays hot: it
            // goes with the last range that needs it, so a checkpoint's buckets stay together
            var newer: std.AutoHashMapUnmanaged(Hash, void) = .empty;
            defer newer.deinit(gpa);
            try t.liveFrom(last, &newer);
            var list: std.ArrayList(Hash) = .empty;
            defer list.deinit(gpa);
            for (objs.keys()) |h| {
                if (!t.store.has(h)) continue;
                if (t.store.tierOf(h) != .hot) continue; // already sealed
                if (newer.contains(h)) continue;
                try list.append(gpa, h);
            }
            return try t.store.buildSeal(list.items, first, last, .warm, &.{});
        }
        // cold: merge `cold_merge` consecutive warm segments lying `cold_after` steps back
        var run: std.ArrayList(u32) = .empty;
        defer run.deinit(gpa);
        const segs = try gpa.dupe(store_mod.Segment, t.store.segs.items);
        defer gpa.free(segs);
        std.mem.sort(store_mod.Segment, segs, {}, struct {
            fn f(_: void, a: store_mod.Segment, b: store_mod.Segment) bool {
                return a.first < b.first;
            }
        }.f);
        for (segs) |g| {
            if (g.tier != .warm or g.last + pol.cold_after > n) {
                run.clearRetainingCapacity();
                continue;
            }
            try run.append(gpa, g.id);
            if (run.items.len == pol.cold_merge) break;
        }
        if (run.items.len < pol.cold_merge or pol.cold_merge < 2) return null;
        var first: u32 = nil;
        var last: u32 = 0;
        for (run.items) |id| {
            const g = t.store.segs.items[t.store.segIndex(id).?];
            first = @min(first, g.first);
            last = @max(last, g.last);
        }
        // keep: every op of the range, the first available checkpoint of the range, and any
        // object another kept checkpoint (anywhere) still names
        var keep: std.AutoArrayHashMapUnmanaged(Hash, void) = .empty;
        defer keep.deinit(gpa);
        var kept_ckpt = false;
        for (first..last) |i| {
            const with = !kept_ckpt and t.ckptAvailable(@intCast(i));
            if (with) kept_ckpt = true;
            try t.addNodeObjects(@intCast(i), &keep, with);
        }
        var others: std.AutoHashMapUnmanaged(Hash, void) = .empty;
        defer others.deinit(gpa);
        for (0..n) |i| {
            if (i >= first and i < last) continue;
            if (!t.ckptAvailable(@intCast(i))) continue;
            const mh = t.nodes.items[i].ckpt;
            try others.put(gpa, mh, {});
            for (try t.ckptBuckets(mh)) |h| try others.put(gpa, h, {});
        }
        var list: std.ArrayList(Hash) = .empty;
        defer list.deinit(gpa);
        for (run.items) |id| {
            const g = t.store.segs.items[t.store.segIndex(id).?];
            for (g.entries) |e| if (keep.contains(e.hash) or others.contains(e.hash)) try list.append(gpa, e.hash);
        }
        return try t.store.buildSeal(list.items, first, last, .cold, run.items);
    }

    /// Swap a compressed tier job in.
    pub fn installTierJob(t: *Tree, j: *store_mod.SealJob) !void {
        var live: std.AutoHashMapUnmanaged(Hash, void) = .empty;
        defer live.deinit(t.gpa);
        const from = if (j.tier == .warm) j.last else t.sealed_upto;
        try t.liveFrom(from, &live);
        _ = try t.store.install(j, &live);
        if (j.tier == .warm) t.sealed_upto = @max(t.sealed_upto, j.last);
        // checkpoints whose manifest went with a cold merge are no longer cached
        var dead: std.ArrayList(Hash) = .empty;
        defer dead.deinit(t.gpa);
        var it = t.ckpt_refs.keyIterator();
        while (it.next()) |k| if (!t.store.has(k.*)) try dead.append(t.gpa, k.*);
        for (dead.items) |k| t.gpa.free(t.ckpt_refs.fetchRemove(k).?.value);
    }

    /// Run every due tier job now, on this thread (tests, benchmarks, loading).
    pub fn sealNow(t: *Tree) !usize {
        var jobs: usize = 0;
        while (try t.nextTierJob()) |j0| {
            var j = j0;
            defer j.deinit();
            try j.compress();
            try t.installTierJob(&j);
            jobs += 1;
        }
        return jobs;
    }
};

/// A Doc from a checkpoint manifest.
pub fn loadCheckpoint(gpa: Allocator, s: *Store, h: Hash) !Doc {
    var d: Doc = .init(gpa);
    errdefer d.deinit();
    const man = try s.get(gpa, h);
    defer gpa.free(man);
    var r: schema.Reader = .{ .b = man };
    if (try r.byte() != 'C') return error.Corrupt;
    d.next_id = try r.int(u64);
    const n = try r.int(u32);
    for (0..n) |_| {
        _ = try r.int(u64);
        const bh = (try r.take(16))[0..16].*;
        const blob = try s.get(gpa, bh);
        defer gpa.free(blob);
        var br: schema.Reader = .{ .b = blob };
        while (!br.done()) switch (try br.byte()) {
            'M' => {
                const name = try d.dup(try br.str());
                const cnt = try br.int(u32);
                var m: doc.Map = .empty;
                try m.ensureTotalCapacity(d.al(), cnt);
                for (0..cnt) |_| {
                    const k = try d.dup(try br.str());
                    m.putAssumeCapacity(k, try d.dup(try doc.valueRaw(&br)));
                }
                try d.maps.put(d.al(), name, m);
            },
            'L' => {
                const name = try d.dup(try br.str());
                try d.lists.put(d.al(), name, try d.dup(try doc.listRaw(&br)));
            },
            else => return error.Corrupt,
        };
    }
    return d;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

pub fn canonHash(gpa: Allocator, p: *const P.Project) !Hash {
    const c = try schema.canonical(gpa, p);
    defer gpa.free(c);
    return store_mod.hashOf(c);
}

test "tree: record, jump anywhere, fork, merge round-trip exactly (incremental rebuilds verified)" {
    const gpa = testing.allocator;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    const m = try p.addMedia(gpa, "media/a.wav", 48_000, 2, 480_000);
    var t = try Tree.init(gpa, &p);
    defer t.deinit();
    t.ckpt_every = 4;
    var expect: std.ArrayList(Hash) = .empty;
    defer expect.deinit(gpa);
    try expect.append(gpa, try canonHash(gpa, &p));
    const tr = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    _ = try t.record(&p, "add track", 0, false);
    try expect.append(gpa, try canonHash(gpa, &p));
    const tr2 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("B") } })).created;
    _ = try t.record(&p, "add track", 0, false);
    try expect.append(gpa, try canonHash(gpa, &p));
    var clips: [6]P.Id = undefined;
    for (&clips, 0..) |*c, k| {
        c.* = (try p.apply(gpa, .{ .add_clip = .{ .track = if (k % 2 == 0) tr else tr2, .media = m, .start = @as(i64, @intCast(k)) * 705_600, .length = 705_600 } })).created;
        _ = try t.record(&p, "add clip", 0, false);
        try expect.append(gpa, try canonHash(gpa, &p));
    }
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = clips[2], .db = -6 } });
    _ = try t.record(&p, "gain", 0, false);
    try expect.append(gpa, try canonHash(gpa, &p));
    _ = try p.apply(gpa, .{ .set_tempo = .{ .bpm = 99 } });
    _ = try t.record(&p, "tempo", 0, false);
    try expect.append(gpa, try canonHash(gpa, &p));
    _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = clips[0] } });
    const a_head = try t.record(&p, "remove", 0, false);
    try expect.append(gpa, try canonHash(gpa, &p));

    // walk the live project to every node and back (overlay / tracks / full rebuilds)
    var modes: [4]usize = @splat(0);
    var order = [_]u32{ 11, 10, 9, 3, 0, 7, 1, 11, 5, 2, 8, 11 };
    for (&order) |i| {
        const st = try t.jump(i, &p);
        modes[@intFromEnum(st.mode)] += 1;
        try testing.expectEqual(expect.items[i], try canonHash(gpa, &p));
    }
    try testing.expect(modes[@intFromEnum(doc.Mode.tracks)] > 0);
    try testing.expect(modes[@intFromEnum(doc.Mode.overlay)] > 0);
    // fork from node 4, rename a clip there; merge it back into A
    _ = try t.jump(4, &p);
    try testing.expect(t.forking());
    _ = try p.apply(gpa, .{ .rename_clip = .{ .clip = clips[1], .name = P.Name.from("fork") } });
    const b_head = try t.record(&p, "rename", 0, false);
    try testing.expectEqual(@as(u32, 4), t.nodes.items[b_head].parent);
    _ = try t.jump(a_head, &p);
    try testing.expectEqual(expect.items[a_head], try canonHash(gpa, &p));
    const mr = try t.merge(b_head, false);
    try testing.expectEqual(@as(usize, 0), mr.conflicts);
    var mrg = try t.materializeHead();
    defer mrg.deinit(gpa);
    const loc = mrg.findClip(clips[1]).?;
    try testing.expectEqualStrings("fork", mrg.tracks.items[loc.track].clips.items[loc.clip].name.slice());
    try testing.expect(mrg.findClip(clips[0]) == null);
}

test "tree: tiers seal old steps into warm and cold segments; every node still materializes exactly" {
    const gpa = testing.allocator;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    const m = try p.addMedia(gpa, "media/a.wav", 48_000, 2, 480_000);
    const tr = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    var t = try Tree.init(gpa, &p);
    defer t.deinit();
    t.ckpt_every = 8;
    t.policy = .{ .hot_nodes = 16, .warm_nodes = 8, .cold_after = 40, .cold_merge = 2 };
    var expect: std.ArrayList(Hash) = .empty;
    defer expect.deinit(gpa);
    try expect.append(gpa, try canonHash(gpa, &p));
    for (0..90) |k| {
        if (k % 3 == 0) {
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = tr, .media = m, .start = @as(i64, @intCast(k)) * 705_600, .length = 705_600 } });
        } else _ = try p.apply(gpa, .{ .set_tempo = .{ .bpm = 60 + @as(f64, @floatFromInt(k)) } });
        _ = try t.record(&p, "edit", 0, false);
        try expect.append(gpa, try canonHash(gpa, &p));
        _ = try t.sealNow();
    }
    var tiers: [3]usize = @splat(0);
    for (t.nodes.items) |n| tiers[@intFromEnum(t.store.tierOf(n.fwd).?)] += 1;
    try testing.expect(tiers[0] > 0 and tiers[1] > 0 and tiers[2] > 0);
    // a cold range kept fewer checkpoints than it had
    var avail: usize = 0;
    var flagged: usize = 0;
    for (t.nodes.items, 0..) |n, i| {
        flagged += @intFromBool(n.has_ckpt);
        avail += @intFromBool(t.ckptAvailable(@intCast(i)));
    }
    try testing.expect(avail < flagged);
    var order = [_]u32{ 0, 90, 3, 45, 17, 88, 1, 60, 33, 90 };
    for (&order) |i| {
        _ = try t.jump(i, &p);
        try testing.expectEqual(expect.items[i], try canonHash(gpa, &p));
    }
}

/// One media entry from its fields (raw values), if new (by id and path).
fn emitMedia(gpa: Allocator, a: Allocator, out: *std.ArrayList(P.Media), fields: *const doc.Map) !void {
    var look: schema.Lookup = .empty;
    var it = fields.iterator();
    while (it.next()) |f| {
        var r: schema.Reader = .{ .b = f.value_ptr.* };
        try look.put(a, f.key_ptr.*, r.value() catch continue);
    }
    if (look.get("del")) |v| if (v == .boolean and v.boolean) return;
    var m: P.Media = .{ .id = 0, .path = .{}, .sample_rate = 48_000, .channels = 2, .frames = 0 };
    schema.decode(P.Media, &m, "", &.{}, &look);
    if (m.id == 0 or m.path.len == 0) return;
    for (out.items) |*x| if (x.id == m.id and std.mem.eql(u8, x.path.slice(), m.path.slice())) {
        // the newest fingerprint wins (a save fills them in)
        if (m.bytes != 0) {
            x.bytes = m.bytes;
            x.hash = m.hash;
        }
        return;
    };
    try out.append(gpa, m);
}

test "mediaEver: media of every step, also removed and replaced ones" {
    const gpa = std.testing.allocator;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48_000, 2, 100);
    var t = try Tree.init(gpa, &p);
    defer t.deinit();
    _ = try p.addMedia(gpa, "media/0002-b.wav", 48_000, 1, 200);
    _ = try t.record(&p, "import", 0, true);
    try p.relinkMedia(2, "media/0002-c.wav", 44_100, 1, 300, 1234, 99);
    _ = try t.record(&p, "replace", 0, false);
    // back to the root: the head's document only knows media 1 now
    _ = try t.jump(0, null);
    const all = try t.mediaEver(gpa);
    defer gpa.free(all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    var seen_c = false;
    for (all) |m| if (std.mem.eql(u8, m.path.slice(), "media/0002-c.wav")) {
        seen_c = true;
        try std.testing.expectEqual(@as(u64, 1234), m.bytes);
        try std.testing.expectEqual(@as(u64, 300), m.frames);
    };
    try std.testing.expect(seen_c);
}