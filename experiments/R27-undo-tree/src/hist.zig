//! R27 prototype: one project-wide operations DAG for undo, redo, forks, crash recovery and merge.
//!
//! State model = the collab document (src/collab/schema.zig): flat entity maps `<kind>:<id>` of
//! scalar fields plus order lists. The history stores *changes to that state*, never whole
//! projects:
//!
//!   node      = one undo step: parent, (merge parent), forward ops, inverse ops, label, time,
//!               optionally a checkpoint. A node with several children is a fork point.
//!   ops       = the schema's op batch ('S' map key value, 'O' list ids) plus 'D' (delete key),
//!               'R' (remove a map), 'X' (remove a list), 'N' (next id). Exact inverses are taken
//!               while the forward batch is applied, so undo never needs a whole-project copy.
//!   checkpoint= the whole state cut into buckets (one per track and entity kind, plus globals);
//!               each bucket is a content-addressed object, so a checkpoint only writes the buckets
//!               that changed since any earlier checkpoint on ANY fork.
//!   store     = content-addressed (BLAKE3-128), deflate-compressed objects in one append-only
//!               pack. Identical ops or buckets on two forks are stored once.
//!
//! A jump between any two nodes walks inverse ops up to their common ancestor and forward ops
//! down, or loads the target's nearest checkpoint and replays forward, whichever is cheaper.
const std = @import("std");
const core = @import("core");
const schema = @import("schema");
const P = core.project;
const Allocator = std.mem.Allocator;
const Blake3 = std.crypto.hash.Blake3;
const flate = std.compress.flate;

pub const Hash = [16]u8;
pub const zero: Hash = @splat(0);
pub const nil: u32 = std.math.maxInt(u32);
pub const Buf = std.ArrayList(u8);

pub fn hashOf(b: []const u8) Hash {
    var h: Hash = undefined;
    Blake3.hash(b, &h, .{});
    return h;
}

// ---------------------------------------------------------------- byte helpers

fn putU32(gpa: Allocator, b: *Buf, v: u32) !void {
    var x: [4]u8 = undefined;
    std.mem.writeInt(u32, &x, v, .little);
    try b.appendSlice(gpa, &x);
}
fn putU64(gpa: Allocator, b: *Buf, v: u64) !void {
    var x: [8]u8 = undefined;
    std.mem.writeInt(u64, &x, v, .little);
    try b.appendSlice(gpa, &x);
}
fn putStr(gpa: Allocator, b: *Buf, s: []const u8) !void {
    try putU32(gpa, b, @intCast(s.len));
    try b.appendSlice(gpa, s);
}

/// The raw bytes of one encoded value (tag + payload), as `schema.Ops.set` writes them.
fn valueRaw(r: *schema.Reader) ![]const u8 {
    const s = r.p;
    _ = try r.value();
    return r.b[s..r.p];
}

/// The raw body of an order list: u32 n, then n strings.
fn listRaw(r: *schema.Reader) ![]const u8 {
    const s = r.p;
    const n = try r.int(u32);
    for (0..n) |_| _ = try r.str();
    return r.b[s..r.p];
}

// ---------------------------------------------------------------- the document

pub const Map = std.StringHashMapUnmanaged([]const u8);

/// The current state as key/value data. Keys and values live in the arena (a changed value is
/// copied again; the prototype never frees inside a Doc, it rebuilds one when loading a
/// checkpoint).
pub const Doc = struct {
    arena: std.heap.ArenaAllocator,
    maps: std.StringHashMapUnmanaged(Map) = .empty,
    lists: std.StringHashMapUnmanaged([]const u8) = .empty,
    next_id: u64 = 1,

    pub fn init(gpa: Allocator) Doc {
        return .{ .arena = .init(gpa) };
    }
    pub fn deinit(d: *Doc) void {
        d.arena.deinit();
        d.* = undefined;
    }
    fn al(d: *Doc) Allocator {
        return d.arena.allocator();
    }
    fn dup(d: *Doc, s: []const u8) ![]const u8 {
        return d.al().dupe(u8, s);
    }
    pub fn fieldCount(d: *const Doc) usize {
        var n: usize = 0;
        var it = d.maps.valueIterator();
        while (it.next()) |m| n += m.count();
        return n;
    }
};

pub const Flags = struct {
    /// Entities appeared/disappeared, moved between tracks or lists reordered: the Project
    /// must be rebuilt (materialize). Otherwise the 'S' ops can be laid over the live Project.
    structural: bool = false,
};

const Rec = struct { b: Buf = .empty };

/// Apply `ops` to `d`. With `inv`, append the exact inverse batch (so applying `inv` restores
/// `d`). With `values`, append every 'S' record applied (for `schema.overlay`).
pub fn apply(d: *Doc, gpa: Allocator, ops: []const u8, inv: ?*Buf, values: ?*Buf) !Flags {
    var recs: std.ArrayList(Buf) = .empty; // inverse records, written in reverse order
    defer {
        for (recs.items) |*x| x.deinit(gpa);
        recs.deinit(gpa);
    }
    var created: std.StringHashMapUnmanaged(void) = .empty; // maps new in this batch
    defer created.deinit(gpa);
    var fl: Flags = .{};
    var r: schema.Reader = .{ .b = ops };
    while (!r.done()) {
        const rs = r.p;
        switch (try r.byte()) {
            'S' => {
                const map = try r.str();
                const key = try r.str();
                const val = try valueRaw(&r);
                if (values) |v| try v.appendSlice(gpa, ops[rs..r.p]);
                const gm = try d.maps.getOrPut(d.al(), map);
                if (!gm.found_existing) {
                    gm.key_ptr.* = try d.dup(map);
                    gm.value_ptr.* = .empty;
                    fl.structural = true;
                    if (inv != null) {
                        try created.put(gpa, gm.key_ptr.*, {});
                        var x: Buf = .empty;
                        try x.append(gpa, 'R');
                        try putStr(gpa, &x, map);
                        try recs.append(gpa, x);
                    }
                }
                const gk = try gm.value_ptr.getOrPut(d.al(), key);
                if (inv != null and !created.contains(map)) {
                    var x: Buf = .empty;
                    if (gk.found_existing) {
                        try x.append(gpa, 'S');
                        try putStr(gpa, &x, map);
                        try putStr(gpa, &x, key);
                        try x.appendSlice(gpa, gk.value_ptr.*);
                    } else {
                        try x.append(gpa, 'D');
                        try putStr(gpa, &x, map);
                        try putStr(gpa, &x, key);
                    }
                    try recs.append(gpa, x);
                }
                if (!gk.found_existing) gk.key_ptr.* = try d.dup(key);
                gk.value_ptr.* = try d.dup(val);
                if (std.mem.eql(u8, key, "track") or std.mem.eql(u8, key, "del")) fl.structural = true;
            },
            'D' => {
                const map = try r.str();
                const key = try r.str();
                fl.structural = true;
                const m = d.maps.getPtr(map) orelse continue;
                const old = m.get(key) orelse continue;
                if (inv != null) {
                    var x: Buf = .empty;
                    try x.append(gpa, 'S');
                    try putStr(gpa, &x, map);
                    try putStr(gpa, &x, key);
                    try x.appendSlice(gpa, old);
                    try recs.append(gpa, x);
                }
                _ = m.remove(key);
            },
            'R' => {
                const map = try r.str();
                fl.structural = true;
                const m = d.maps.get(map) orelse continue;
                if (inv != null) {
                    var x: Buf = .empty;
                    var it = m.iterator();
                    while (it.next()) |e| {
                        try x.append(gpa, 'S');
                        try putStr(gpa, &x, map);
                        try putStr(gpa, &x, e.key_ptr.*);
                        try x.appendSlice(gpa, e.value_ptr.*);
                    }
                    try recs.append(gpa, x);
                }
                _ = d.maps.remove(map);
            },
            'O' => {
                const list = try r.str();
                const body = try listRaw(&r);
                fl.structural = true;
                const gl = try d.lists.getOrPut(d.al(), list);
                if (inv != null) {
                    var x: Buf = .empty;
                    if (gl.found_existing) {
                        try x.append(gpa, 'O');
                        try putStr(gpa, &x, list);
                        try x.appendSlice(gpa, gl.value_ptr.*);
                    } else {
                        try x.append(gpa, 'X');
                        try putStr(gpa, &x, list);
                    }
                    try recs.append(gpa, x);
                }
                if (!gl.found_existing) gl.key_ptr.* = try d.dup(list);
                gl.value_ptr.* = try d.dup(body);
            },
            'X' => {
                const list = try r.str();
                fl.structural = true;
                const old = d.lists.get(list) orelse continue;
                if (inv != null) {
                    var x: Buf = .empty;
                    try x.append(gpa, 'O');
                    try putStr(gpa, &x, list);
                    try x.appendSlice(gpa, old);
                    try recs.append(gpa, x);
                }
                _ = d.lists.remove(list);
            },
            'N' => {
                const v = try r.int(u64);
                if (inv != null) {
                    var x: Buf = .empty;
                    try x.append(gpa, 'N');
                    try putU64(gpa, &x, d.next_id);
                    try recs.append(gpa, x);
                }
                d.next_id = v;
            },
            else => return error.Corrupt,
        }
    }
    if (inv) |out| {
        var k = recs.items.len;
        while (k > 0) {
            k -= 1;
            try out.appendSlice(gpa, recs.items[k].items);
        }
    }
    return fl;
}

/// The full field stream of `p`, exactly what a collab session seeds a document with.
fn fullStream(gpa: Allocator, p: *const P.Project, o: *schema.Ops) !void {
    try schema.projectFields(gpa, p, o);
    for (p.media.items) |*m| {
        var kb: [24]u8 = undefined;
        try schema.mediaOps(gpa, m, std.fmt.bufPrint(&kb, "id{d}", .{m.id}) catch unreachable, m.bytes, o);
    }
}

/// Forward ops that turn `d` into `p`. Returns the op count. The cost is one reflective encode
/// of the whole project (what collab's `diff` does); commands that name their targets could
/// encode only those (see `diffScoped`).
pub fn diffProject(d: *const Doc, gpa: Allocator, p: *const P.Project, out: *Buf) !usize {
    var o1: schema.Ops = .{ .gpa = gpa };
    defer o1.deinit();
    try fullStream(gpa, p, &o1);
    var o2: schema.Ops = .{ .gpa = gpa };
    defer o2.deinit();
    const empty: P.Project = .{};
    try schema.diff(gpa, &empty, p, &o2);

    var seen_maps: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_maps.deinit(gpa);
    var seen_lists: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_lists.deinit(gpa);
    try seen_maps.ensureTotalCapacity(gpa, d.maps.count() + 64);
    var n: usize = 0;
    for ([_][]const u8{ o1.buf.items, o2.buf.items }, 0..) |stream, si| {
        var r: schema.Reader = .{ .b = stream };
        while (!r.done()) {
            const rs = r.p;
            switch (try r.byte()) {
                'S' => {
                    const map = try r.str();
                    const key = try r.str();
                    const val = try valueRaw(&r);
                    if (std.mem.startsWith(u8, map, "idx:")) continue; // membership = the map exists
                    if (si == 1 and std.mem.eql(u8, map, "project")) continue; // already in o1
                    try seen_maps.put(gpa, map, {});
                    const same = if (d.maps.getPtr(map)) |m| (if (m.get(key)) |old| std.mem.eql(u8, old, val) else false) else false;
                    if (!same) {
                        try out.appendSlice(gpa, stream[rs..r.p]);
                        n += 1;
                    }
                },
                'O' => {
                    const list = try r.str();
                    const body = try listRaw(&r);
                    try seen_lists.put(gpa, list, {});
                    const same = if (d.lists.get(list)) |old| std.mem.eql(u8, old, body) else false;
                    if (!same) {
                        try out.appendSlice(gpa, stream[rs..r.p]);
                        n += 1;
                    }
                },
                else => return error.Corrupt,
            }
        }
    }
    var mi = d.maps.keyIterator();
    while (mi.next()) |k| if (!seen_maps.contains(k.*)) {
        try out.append(gpa, 'R');
        try putStr(gpa, out, k.*);
        n += 1;
    };
    var li = d.lists.keyIterator();
    while (li.next()) |k| if (!seen_lists.contains(k.*)) {
        try out.append(gpa, 'X');
        try putStr(gpa, out, k.*);
        n += 1;
    };
    if (d.next_id != p.next_id) {
        try out.append(gpa, 'N');
        try putU64(gpa, out, p.next_id);
        n += 1;
    }
    return n;
}

fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasField(T, "capacity");
}

/// Byte-equal tracks (scalars and every list's items). A false "different" only costs time.
fn sameTrack(a: *const P.Track, b: *const P.Track) bool {
    inline for (std.meta.fields(P.Track)) |f| {
        const x = &@field(a.*, f.name);
        const y = &@field(b.*, f.name);
        if (comptime isList(f.type)) {
            if (!std.mem.eql(u8, std.mem.sliceAsBytes(x.items), std.mem.sliceAsBytes(y.items))) return false;
        } else if (!std.mem.eql(u8, std.mem.asBytes(x), std.mem.asBytes(y))) return false;
    }
    return true;
}

/// Forward ops from `before` (the state the document holds) to `after`, encoding only the tracks
/// that changed (found by memcmp) plus the small project-level lists. Same result as
/// `diffProject` for the document, at a cost that follows the edit, not the project.
pub fn diffScoped(gpa: Allocator, before: *const P.Project, after: *const P.Project, out: *Buf) !usize {
    var bt: std.ArrayList(P.Track) = .empty;
    defer bt.deinit(gpa);
    var at: std.ArrayList(P.Track) = .empty;
    defer at.deinit(gpa);
    for (after.tracks.items) |*t| {
        if (before.trackIndex(t.id)) |bi| {
            if (sameTrack(&before.tracks.items[bi], t)) continue;
            try bt.append(gpa, before.tracks.items[bi]);
        }
        try at.append(gpa, t.*);
    }
    for (before.tracks.items) |*t| if (after.trackIndex(t.id) == null) try bt.append(gpa, t.*);
    var bm = before.*;
    bm.tracks = bt;
    var am = after.*;
    am.tracks = at;
    var o: schema.Ops = .{ .gpa = gpa };
    defer o.deinit();
    try schema.diff(gpa, &bm, &am, &o);

    var n: usize = 0;
    var r: schema.Reader = .{ .b = o.buf.items };
    while (!r.done()) {
        const rs = r.p;
        switch (try r.byte()) {
            'S' => {
                const map = try r.str();
                const key = try r.str();
                const val = try r.value();
                if (std.mem.startsWith(u8, map, "idx:")) continue;
                if (std.mem.eql(u8, key, "del") and val == .boolean and val.boolean) {
                    try out.append(gpa, 'R');
                    try putStr(gpa, out, map);
                } else try out.appendSlice(gpa, o.buf.items[rs..r.p]);
                n += 1;
            },
            'O' => {
                const list = try r.str();
                _ = try listRaw(&r);
                if (std.mem.eql(u8, list, "order:tracks")) continue; // the subset's order: see below
                try out.appendSlice(gpa, o.buf.items[rs..r.p]);
                n += 1;
            },
            else => return error.Corrupt,
        }
    }
    // track order, from the full id lists
    var same_order = before.tracks.items.len == after.tracks.items.len;
    if (same_order) for (before.tracks.items, after.tracks.items) |x, y| {
        if (x.id != y.id) same_order = false;
    };
    if (!same_order) {
        var lo: schema.Ops = .{ .gpa = gpa };
        defer lo.deinit();
        const ids = try gpa.alloc(P.Id, after.tracks.items.len);
        defer gpa.free(ids);
        for (after.tracks.items, ids) |t, *x| x.* = t.id;
        if (ids.len > 0) {
            try lo.order("order:tracks", ids);
            try out.appendSlice(gpa, lo.buf.items);
        } else {
            try out.append(gpa, 'X');
            try putStr(gpa, out, "order:tracks");
        }
        n += 1;
    }
    // media (not Commands; rare): rewrite the list when it changed
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(before.media.items), std.mem.sliceAsBytes(after.media.items))) {
        var mo: schema.Ops = .{ .gpa = gpa };
        defer mo.deinit();
        for (after.media.items) |*m| {
            var kb: [24]u8 = undefined;
            try schema.mediaOps(gpa, m, std.fmt.bufPrint(&kb, "id{d}", .{m.id}) catch unreachable, m.bytes, &mo);
        }
        var mr: schema.Reader = .{ .b = mo.buf.items };
        while (!mr.done()) {
            const rs = mr.p;
            _ = try mr.byte();
            const map = try mr.str();
            _ = try mr.str();
            _ = try mr.value();
            if (std.mem.startsWith(u8, map, "idx:")) continue;
            try out.appendSlice(gpa, mo.buf.items[rs..mr.p]);
            n += 1;
        }
        for (before.media.items) |m| {
            var still = false;
            for (after.media.items) |x| if (x.id == m.id) {
                still = true;
            };
            if (!still) {
                var kb: [32]u8 = undefined;
                try out.append(gpa, 'R');
                try putStr(gpa, out, std.fmt.bufPrint(&kb, "media:id{d}", .{m.id}) catch unreachable);
                n += 1;
            }
        }
    }
    if (before.next_id != after.next_id) {
        try out.append(gpa, 'N');
        try putU64(gpa, out, after.next_id);
        n += 1;
    }
    return n;
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The document as a collab dump ('M' maps, 'L' lists), so `schema.materialize` can rebuild a
/// Project: the same code path a collab peer uses.
pub fn dump(d: *const Doc, gpa: Allocator, out: *Buf) !void {
    var it = d.maps.iterator();
    while (it.next()) |e| {
        try out.append(gpa, 'M');
        try putStr(gpa, out, e.key_ptr.*);
        try putU32(gpa, out, e.value_ptr.count());
        var ki = e.value_ptr.iterator();
        while (ki.next()) |f| {
            try putStr(gpa, out, f.key_ptr.*);
            try out.appendSlice(gpa, f.value_ptr.*);
        }
    }
    var li = d.lists.iterator();
    while (li.next()) |e| {
        try out.append(gpa, 'L');
        try putStr(gpa, out, e.key_ptr.*);
        try out.appendSlice(gpa, e.value_ptr.*);
    }
}

pub fn materialize(d: *const Doc, gpa: Allocator) !P.Project {
    var b: Buf = .empty;
    defer b.deinit(gpa);
    try dump(d, gpa, &b);
    var dm = try schema.Dump.parse(gpa, b.items);
    defer dm.deinit();
    var p = try schema.materialize(gpa, &dm, null);
    p.next_id = d.next_id;
    return p;
}

// ---------------------------------------------------------------- content-addressed store

pub const Store = struct {
    gpa: Allocator,
    index: std.AutoHashMapUnmanaged(Hash, Loc) = .empty,
    /// The pack file's bytes: per object [hash 16][raw len u32][stored len u32][bytes].
    pack: Buf = .empty,
    compress: bool = true,
    raw_bytes: u64 = 0,
    puts: u64 = 0,
    dedup_hits: u64 = 0,

    pub const Loc = struct { off: u64, len: u32, raw: u32 };
    pub const header = 24;

    pub fn deinit(s: *Store) void {
        s.index.deinit(s.gpa);
        s.pack.deinit(s.gpa);
    }

    pub fn has(s: *const Store, h: Hash) bool {
        return s.index.contains(h);
    }

    pub fn put(s: *Store, data: []const u8) !Hash {
        const h = hashOf(data);
        s.puts += 1;
        if (s.index.contains(h)) {
            s.dedup_hits += 1;
            return h;
        }
        const z = if (s.compress and data.len > 64) try deflate(s.gpa, data) else null;
        defer if (z) |x| s.gpa.free(x);
        const body = if (z != null and z.?.len < data.len) z.? else data;
        const off = s.pack.items.len;
        try s.pack.appendSlice(s.gpa, &h);
        try putU32(s.gpa, &s.pack, @intCast(data.len));
        try putU32(s.gpa, &s.pack, @intCast(body.len));
        try s.pack.appendSlice(s.gpa, body);
        try s.index.put(s.gpa, h, .{ .off = off, .len = @intCast(body.len), .raw = @intCast(data.len) });
        s.raw_bytes += data.len;
        return h;
    }

    /// Caller frees.
    pub fn get(s: *const Store, gpa: Allocator, h: Hash) ![]u8 {
        const l = s.index.get(h) orelse return error.MissingObject;
        const body = s.pack.items[l.off + header ..][0..l.len];
        if (l.len == l.raw) return gpa.dupe(u8, body);
        return inflate(gpa, body, l.raw);
    }

    /// Copy one object's record (compressed as stored) into `dst`.
    fn copyTo(s: *const Store, dst: *Store, h: Hash) !void {
        if (dst.index.contains(h)) return;
        const l = s.index.get(h) orelse return error.MissingObject;
        const off = dst.pack.items.len;
        try dst.pack.appendSlice(dst.gpa, s.pack.items[l.off..][0 .. header + l.len]);
        try dst.index.put(dst.gpa, h, .{ .off = off, .len = l.len, .raw = l.raw });
        dst.raw_bytes += l.raw;
    }
};

fn deflate(gpa: Allocator, data: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 64 + data.len / 2);
    errdefer aw.deinit();
    const win = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(win);
    var c = try flate.Compress.init(&aw.writer, win, .raw, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return aw.toOwnedSlice();
}

fn inflate(gpa: Allocator, data: []const u8, raw: usize) ![]u8 {
    var r: std.Io.Reader = .fixed(data);
    const win = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(win);
    var dz: flate.Decompress = .init(&r, .raw, win);
    const out = try gpa.alloc(u8, raw);
    errdefer gpa.free(out);
    try dz.reader.readSliceAll(out);
    return out;
}

// ---------------------------------------------------------------- checkpoints

/// Bucket of a map or list: one per (track, kind), one per global kind, one for the project.
fn bucketOf(name: []const u8, m: ?*const Map) u64 {
    if (std.mem.eql(u8, name, "project")) return 0;
    if (std.mem.startsWith(u8, name, "order:")) {
        const rest = name["order:".len..];
        const c = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return 0xff;
        const tid = std.fmt.parseInt(u64, rest[c + 1 ..], 10) catch return 0xff;
        return (tid << 8) | 0xff;
    }
    const c = std.mem.indexOfScalar(u8, name, ':') orelse return 0xfe;
    const kind = std.meta.stringToEnum(schema.Kind, name[0..c]) orelse return 0xfe;
    const k: u64 = @intFromEnum(kind) + 1;
    if (kind == .track) {
        const tid = std.fmt.parseInt(u64, name[c + 1 ..], 10) catch return k;
        return (tid << 8) | k;
    }
    if (m) |mm| if (mm.get("track")) |v| if (v.len == 9 and v[0] == 3) {
        const tid: u64 = std.mem.readInt(u64, v[1..9], .little);
        return (tid << 8) | k;
    };
    return k;
}

const Entry = struct { name: []const u8, is_list: bool };
fn lessEntry(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Write the whole document as content-addressed buckets plus a manifest; returns the manifest
/// hash. Buckets that exist already (any earlier checkpoint, any fork) cost nothing.
pub fn writeCheckpoint(d: *const Doc, gpa: Allocator, s: *Store) !Hash {
    var groups: std.AutoArrayHashMapUnmanaged(u64, std.ArrayList(Entry)) = .empty;
    defer {
        for (groups.values()) |*g| g.deinit(gpa);
        groups.deinit(gpa);
    }
    var it = d.maps.iterator();
    while (it.next()) |e| {
        const g = try groups.getOrPut(gpa, bucketOf(e.key_ptr.*, e.value_ptr));
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.append(gpa, .{ .name = e.key_ptr.*, .is_list = false });
    }
    var li = d.lists.keyIterator();
    while (li.next()) |k| {
        const g = try groups.getOrPut(gpa, bucketOf(k.*, null));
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
                try putStr(gpa, &b, e.name);
                try b.appendSlice(gpa, d.lists.get(e.name).?);
                continue;
            }
            const m = d.maps.getPtr(e.name).?;
            keys.clearRetainingCapacity();
            var ki = m.keyIterator();
            while (ki.next()) |k| try keys.append(gpa, k.*);
            std.mem.sort([]const u8, keys.items, {}, lessStr);
            try b.append(gpa, 'M');
            try putStr(gpa, &b, e.name);
            try putU32(gpa, &b, @intCast(keys.items.len));
            for (keys.items) |k| {
                try putStr(gpa, &b, k);
                try b.appendSlice(gpa, m.get(k).?);
            }
        }
        try pairs.append(gpa, .{ .key = gk, .h = try s.put(b.items) });
    }
    std.mem.sort(Pair, pairs.items, {}, struct {
        fn f(_: void, x: Pair, y: Pair) bool {
            return x.key < y.key;
        }
    }.f);
    b.clearRetainingCapacity();
    try b.append(gpa, 'C');
    try putU64(gpa, &b, d.next_id);
    try putU32(gpa, &b, @intCast(pairs.items.len));
    for (pairs.items) |x| {
        try putU64(gpa, &b, x.key);
        try b.appendSlice(gpa, &x.h);
    }
    return s.put(b.items);
}

/// Hashes a checkpoint manifest names (for GC).
fn checkpointObjects(gpa: Allocator, s: *const Store, h: Hash, out: *std.AutoHashMapUnmanaged(Hash, void)) !void {
    try out.put(gpa, h, {});
    const man = try s.get(gpa, h);
    defer gpa.free(man);
    var r: schema.Reader = .{ .b = man };
    if (try r.byte() != 'C') return error.Corrupt;
    _ = try r.int(u64);
    const n = try r.int(u32);
    for (0..n) |_| {
        _ = try r.int(u64);
        try out.put(gpa, (try r.take(16))[0..16].*, {});
    }
}

pub fn loadCheckpoint(gpa: Allocator, s: *const Store, h: Hash) !Doc {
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
                var m: Map = .empty;
                try m.ensureTotalCapacity(d.al(), cnt);
                for (0..cnt) |_| {
                    const k = try d.dup(try br.str());
                    m.putAssumeCapacity(k, try d.dup(try valueRaw(&br)));
                }
                try d.maps.put(d.al(), name, m);
            },
            'L' => {
                const name = try d.dup(try br.str());
                try d.lists.put(d.al(), name, try d.dup(try listRaw(&br)));
            },
            else => return error.Corrupt,
        };
    }
    return d;
}

// ---------------------------------------------------------------- the DAG

pub const Node = struct {
    parent: u32 = nil,
    /// Second parent of a merge node (a fork's changes brought back); ops are against `parent`.
    merge: u32 = nil,
    fwd: Hash = zero,
    inv: Hash = zero,
    ckpt: Hash = zero,
    has_ckpt: bool = false,
    /// Steps from the nearest ancestor with a checkpoint (0 = this node has one).
    since_ckpt: u32 = 0,
    op_bytes: u32 = 0,
    /// Redo target: the child visited last (Vim's / Emacs undo-tree's rule).
    last_child: u32 = nil,
    depth: u32 = 0,
    time_ms: i64 = 0,
    next_id: u64 = 0,
    label: [24]u8 = @splat(0),
    label_len: u8 = 0,
    alive: bool = true,

    pub fn labelSlice(n: *const Node) []const u8 {
        return n.label[0..n.label_len];
    }
    /// On-disk record size (nodes log).
    pub const disk_size = 4 + 4 + 16 * 3 + 1 + 4 + 4 + 4 + 8 + 8 + 1 + 24;
};

pub const JumpStats = struct { ops_applied: usize = 0, nodes_walked: usize = 0, used_ckpt: bool = false, flags: Flags = .{} };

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
    /// A copy of the Project the document holds (the live Project as of the last record), so a
    /// record encodes only the tracks that changed. Null = unknown: the next record encodes all.
    shadow: ?P.Project = null,
    /// false = always diff the whole project (the slow reference path).
    scoped: bool = true,

    pub fn init(gpa: Allocator, p: *const P.Project, ckpt_every: u32) !Tree {
        var t: Tree = .{ .gpa = gpa, .store = .{ .gpa = gpa }, .doc = .init(gpa), .ckpt_every = ckpt_every };
        errdefer t.deinit();
        var fwd: Buf = .empty;
        defer fwd.deinit(gpa);
        _ = try diffProject(&t.doc, gpa, p, &fwd);
        _ = try apply(&t.doc, gpa, fwd.items, null, null);
        var n: Node = .{ .next_id = p.next_id, .fwd = try t.store.put(fwd.items), .op_bytes = @intCast(fwd.items.len) };
        n.ckpt = try writeCheckpoint(&t.doc, gpa, &t.store);
        n.has_ckpt = true;
        setLabel(&n, "open");
        try t.nodes.append(gpa, n);
        try t.resync(p);
        return t;
    }

    pub fn deinit(t: *Tree) void {
        if (t.shadow) |*sh| sh.deinit(t.gpa);
        t.store.deinit();
        t.nodes.deinit(t.gpa);
        t.doc.deinit();
    }

    fn setLabel(n: *Node, s: []const u8) void {
        const l = @min(s.len, n.label.len);
        @memcpy(n.label[0..l], s[0..l]);
        n.label_len = @intCast(l);
    }

    /// The live Project now equals the document (after a jump / merge was synced into it).
    pub fn resync(t: *Tree, p: *const P.Project) !void {
        if (!t.scoped) return;
        if (t.shadow) |*sh| sh.deinit(t.gpa);
        t.shadow = null;
        t.shadow = try p.clone(t.gpa);
    }

    pub fn invalidate(t: *Tree) void {
        if (t.shadow) |*sh| sh.deinit(t.gpa);
        t.shadow = null;
    }

    fn diffNow(t: *Tree, p: *const P.Project, out: *Buf) !usize {
        const n = if (t.shadow) |*sh| try diffScoped(t.gpa, sh, p, out) else try diffProject(&t.doc, t.gpa, p, out);
        return n;
    }

    /// Does the next edit start a new branch (the head already has a child)?
    pub fn forking(t: *const Tree) bool {
        return t.nodes.items[t.head].last_child != nil;
    }

    /// Record the step that turned the head's state into `p`. No change = no node.
    pub fn record(t: *Tree, p: *const P.Project, label: []const u8, time_ms: i64) !u32 {
        const gpa = t.gpa;
        var fwd: Buf = .empty;
        defer fwd.deinit(gpa);
        if (try t.diffNow(p, &fwd) == 0) return t.head;
        try t.resync(p);
        var inv: Buf = .empty;
        defer inv.deinit(gpa);
        _ = try apply(&t.doc, gpa, fwd.items, &inv, null);
        const par = &t.nodes.items[t.head];
        var n: Node = .{
            .parent = t.head,
            .fwd = try t.store.put(fwd.items),
            .inv = try t.store.put(inv.items),
            .since_ckpt = par.since_ckpt + 1,
            .op_bytes = @intCast(fwd.items.len),
            .depth = par.depth + 1,
            .time_ms = time_ms,
            .next_id = p.next_id,
        };
        setLabel(&n, label);
        if (n.since_ckpt >= t.ckpt_every) {
            n.ckpt = try writeCheckpoint(&t.doc, gpa, &t.store);
            n.has_ckpt = true;
            n.since_ckpt = 0;
        }
        const id: u32 = @intCast(t.nodes.items.len);
        try t.nodes.append(gpa, n);
        t.nodes.items[t.head].last_child = id;
        t.head = id;
        return id;
    }

    /// Coalesce: fold the change from the head's state to `p` into the head node (one knob drag
    /// = one step). The old op objects become garbage for `gc`.
    pub fn amend(t: *Tree, p: *const P.Project) !void {
        const gpa = t.gpa;
        if (t.head == 0) {
            _ = try t.record(p, "edit", 0);
            return;
        }
        var fwd2: Buf = .empty;
        defer fwd2.deinit(gpa);
        if (try t.diffNow(p, &fwd2) == 0) return;
        try t.resync(p);
        var inv2: Buf = .empty;
        defer inv2.deinit(gpa);
        _ = try apply(&t.doc, gpa, fwd2.items, &inv2, null);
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
        n.fwd = try t.store.put(f.items);
        n.inv = try t.store.put(iv.items);
        n.op_bytes = @intCast(f.items.len);
        n.next_id = p.next_id;
        if (n.has_ckpt) n.ckpt = try writeCheckpoint(&t.doc, gpa, &t.store);
    }

    fn applyObj(t: *Tree, h: Hash, values: ?*Buf, st: *JumpStats) !void {
        const ops = try t.store.get(t.gpa, h);
        defer t.gpa.free(ops);
        const fl = try apply(&t.doc, t.gpa, ops, null, values);
        if (fl.structural) st.flags.structural = true;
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

    /// Move the document to `target`. `values` receives the 'S' records applied (for an overlay
    /// on the live Project when the move is not structural).
    pub fn jump(t: *Tree, target: u32, values: ?*Buf) !JumpStats {
        var st: JumpStats = .{};
        if (target == t.head) return st;
        const gpa = t.gpa;
        t.invalidate();
        const c = t.lca(t.head, target);
        const up = t.nodes.items[t.head].depth - t.nodes.items[c].depth;
        const down = t.nodes.items[target].depth - t.nodes.items[c].depth;
        const via_ckpt = t.nodes.items[target].since_ckpt + t.ckpt_cost;
        var path: std.ArrayList(u32) = .empty;
        defer path.deinit(gpa);
        var stop = c;
        if (via_ckpt < up + down) {
            // nearest checkpoint ancestor of the target, then replay forward
            var a = target;
            while (!t.nodes.items[a].has_ckpt) a = t.nodes.items[a].parent;
            const d = try loadCheckpoint(gpa, &t.store, t.nodes.items[a].ckpt);
            t.doc.deinit();
            t.doc = d;
            st.used_ckpt = true;
            st.flags.structural = true;
            stop = a;
        } else {
            var x = t.head;
            while (x != c) : (x = t.nodes.items[x].parent) try t.applyObj(t.nodes.items[x].inv, values, &st);
        }
        var y = target;
        while (y != stop) : (y = t.nodes.items[y].parent) try path.append(gpa, y);
        var k = path.items.len;
        var prev = stop;
        while (k > 0) {
            k -= 1;
            try t.applyObj(t.nodes.items[path.items[k]].fwd, values, &st);
            t.nodes.items[prev].last_child = path.items[k];
            prev = path.items[k];
        }
        t.head = target;
        return st;
    }

    pub fn undo(t: *Tree, values: ?*Buf) !?JumpStats {
        const par = t.nodes.items[t.head].parent;
        if (par == nil) return null;
        return try t.jump(par, values);
    }

    pub fn redo(t: *Tree, values: ?*Buf) !?JumpStats {
        const ch = t.nodes.items[t.head].last_child;
        if (ch == nil) return null;
        return try t.jump(ch, values);
    }

    // ---- merge ("bring this fork's change back")

    const KeyRef = struct { map: []const u8, key: []const u8 };

    fn touched(t: *Tree, from: u32, to_anc: u32, keys: *std.StringHashMapUnmanaged(void), maps: *std.StringHashMapUnmanaged(void), arena: Allocator) !void {
        var x = from;
        while (x != to_anc) : (x = t.nodes.items[x].parent) {
            const ops = try t.store.get(arena, t.nodes.items[x].fwd);
            var r: schema.Reader = .{ .b = ops };
            while (!r.done()) switch (try r.byte()) {
                'S', 'D' => |tag| {
                    const map = try r.str();
                    const key = try r.str();
                    if (tag == 'S') _ = try valueRaw(&r);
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
                    if (tag == 'O') _ = try listRaw(&r);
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
    /// sides changed is a conflict: the head keeps its value unless `theirs`.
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

        // read the fork's values for the keys it touched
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
                    try putStr(gpa, &ops, list);
                    try ops.appendSlice(gpa, body);
                } else {
                    try ops.append(gpa, 'X');
                    try putStr(gpa, &ops, list);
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
                    try putStr(gpa, &ops, map);
                }
                continue;
            }
            if (m) |mm| if (mm.get(key)) |v| {
                try ops.append(gpa, 'S');
                try putStr(gpa, &ops, map);
                try putStr(gpa, &ops, key);
                try ops.appendSlice(gpa, v);
                continue;
            };
            try ops.append(gpa, 'D');
            try putStr(gpa, &ops, map);
            try putStr(gpa, &ops, key);
        }
        const src_next = t.doc.next_id;
        _ = try t.jump(head, null);
        if (src_next > t.doc.next_id) {
            try ops.append(gpa, 'N');
            try putU64(gpa, &ops, src_next);
        }
        var inv: Buf = .empty;
        defer inv.deinit(gpa);
        _ = try apply(&t.doc, gpa, ops.items, &inv, null);
        const par = &t.nodes.items[head];
        var n: Node = .{
            .parent = head,
            .merge = src,
            .fwd = try t.store.put(ops.items),
            .inv = try t.store.put(inv.items),
            .since_ckpt = par.since_ckpt + 1,
            .op_bytes = @intCast(ops.items.len),
            .depth = par.depth + 1,
            .next_id = t.doc.next_id,
        };
        setLabel(&n, "merge fork");
        const id: u32 = @intCast(t.nodes.items.len);
        try t.nodes.append(gpa, n);
        t.nodes.items[head].last_child = id;
        t.head = id;
        return .{ .node = id, .applied = src_keys.count() - conflicts, .conflicts = conflicts };
    }

    // ---- garbage collection

    pub const GcStats = struct { nodes_before: usize, nodes_after: usize, bytes_before: usize, bytes_after: usize };

    /// Keep only the nodes on the paths root → `keep[i]` (fork heads, saved versions, the head),
    /// and rewrite the pack with only the objects those nodes name. Node ids are renumbered;
    /// `keep` is updated in place.
    pub fn gc(t: *Tree, keep: []u32) !GcStats {
        const gpa = t.gpa;
        const n0 = t.nodes.items.len;
        const b0 = t.store.pack.items.len;
        const live = try gpa.alloc(bool, n0);
        defer gpa.free(live);
        @memset(live, false);
        for (keep) |k| {
            var x = k;
            while (x != nil and !live[x]) : (x = t.nodes.items[x].parent) live[x] = true;
        }
        var x = t.head;
        while (x != nil and !live[x]) : (x = t.nodes.items[x].parent) live[x] = true;
        const remap = try gpa.alloc(u32, n0);
        defer gpa.free(remap);
        var nn: std.ArrayList(Node) = .empty;
        errdefer nn.deinit(gpa);
        var objs: std.AutoHashMapUnmanaged(Hash, void) = .empty;
        defer objs.deinit(gpa);
        for (t.nodes.items, 0..) |n, i| {
            if (!live[i]) {
                remap[i] = nil;
                continue;
            }
            remap[i] = @intCast(nn.items.len);
            try nn.append(gpa, n);
            try objs.put(gpa, n.fwd, {});
            if (n.parent != nil) try objs.put(gpa, n.inv, {});
            if (n.has_ckpt) try checkpointObjects(gpa, &t.store, n.ckpt, &objs);
        }
        for (nn.items) |*n| {
            if (n.parent != nil) n.parent = remap[n.parent];
            n.merge = if (n.merge != nil) remap[n.merge] else nil;
            n.last_child = if (n.last_child != nil) remap[n.last_child] else nil;
        }
        var ns: Store = .{ .gpa = gpa, .compress = t.store.compress };
        errdefer ns.deinit();
        var oi = objs.keyIterator();
        while (oi.next()) |h| if (!std.mem.eql(u8, h, &zero)) try t.store.copyTo(&ns, h.*);
        t.store.deinit();
        t.store = ns;
        t.nodes.deinit(gpa);
        t.nodes = nn;
        t.head = remap[t.head];
        for (keep) |*k| k.* = remap[k.*];
        return .{ .nodes_before = n0, .nodes_after = t.nodes.items.len, .bytes_before = b0, .bytes_after = t.store.pack.items.len };
    }

    /// Nodes log as it would be written next to the pack (fixed-size records).
    pub fn nodesBytes(t: *const Tree) usize {
        return t.nodes.items.len * Node.disk_size;
    }

    /// One node as its on-disk record.
    pub fn writeNodes(t: *const Tree, gpa: Allocator, out: *Buf) !void {
        for (t.nodes.items) |n| {
            try putU32(gpa, out, n.parent);
            try putU32(gpa, out, n.merge);
            try out.appendSlice(gpa, &n.fwd);
            try out.appendSlice(gpa, &n.inv);
            try out.appendSlice(gpa, &n.ckpt);
            try out.append(gpa, @intFromBool(n.has_ckpt));
            try putU32(gpa, out, n.since_ckpt);
            try putU32(gpa, out, n.op_bytes);
            try putU32(gpa, out, n.depth);
            try putU64(gpa, out, @bitCast(n.time_ms));
            try putU64(gpa, out, n.next_id);
            try out.append(gpa, n.label_len);
            try out.appendSlice(gpa, &n.label);
        }
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn canonHash(gpa: Allocator, p: *const P.Project) !Hash {
    const c = try schema.canonical(gpa, p);
    defer gpa.free(c);
    return hashOf(c);
}

test "record, undo, redo, fork, jump, merge, gc round-trip exactly" {
    const gpa = testing.allocator;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    const m = try p.addMedia(gpa, "media/a.wav", 48_000, 2, 480_000);
    var t = try Tree.init(gpa, &p, 4);
    defer t.deinit();
    var expect: std.ArrayList(Hash) = .empty;
    defer expect.deinit(gpa);
    try expect.append(gpa, try canonHash(gpa, &p));
    const tr = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    _ = try t.record(&p, "add track", 0);
    try expect.append(gpa, try canonHash(gpa, &p));
    var clips: [6]P.Id = undefined;
    for (&clips, 0..) |*c, k| {
        c.* = (try p.apply(gpa, .{ .add_clip = .{ .track = tr, .media = m, .start = @as(i64, @intCast(k)) * 705_600, .length = 705_600 } })).created;
        _ = try t.record(&p, "add clip", 0);
        try expect.append(gpa, try canonHash(gpa, &p));
    }
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = clips[2], .db = -6 } });
    _ = try t.record(&p, "gain", 0);
    try expect.append(gpa, try canonHash(gpa, &p));
    _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = clips[0] } });
    const a_head = try t.record(&p, "remove", 0);
    try expect.append(gpa, try canonHash(gpa, &p));

    // every node materializes to exactly the project it was recorded from
    for (expect.items, 0..) |h, i| {
        _ = try t.jump(@intCast(i), null);
        var q = try materialize(&t.doc, gpa);
        defer q.deinit(gpa);
        try testing.expectEqual(h, try canonHash(gpa, &q));
    }
    // fork from node 3, rename a clip there
    _ = try t.jump(3, null);
    var q = try materialize(&t.doc, gpa);
    defer q.deinit(gpa);
    try testing.expect(t.forking());
    _ = try q.apply(gpa, .{ .rename_clip = .{ .clip = clips[1], .name = P.Name.from("fork") } });
    const b_head = try t.record(&q, "rename", 0);
    try testing.expectEqual(@as(u32, 3), t.nodes.items[b_head].parent);
    // back to A, merge B's rename
    _ = try t.jump(a_head, null);
    const mr = try t.merge(b_head, false);
    try testing.expectEqual(@as(usize, 0), mr.conflicts);
    var mrg = try materialize(&t.doc, gpa);
    defer mrg.deinit(gpa);
    const loc = mrg.findClip(clips[1]).?;
    try testing.expectEqualStrings("fork", mrg.tracks.items[loc.track].clips.items[loc.clip].name.slice());
    try testing.expect(mrg.findClip(clips[0]) == null);
    // undo the merge = A's head again
    _ = (try t.undo(null)).?;
    var back = try materialize(&t.doc, gpa);
    defer back.deinit(gpa);
    try testing.expectEqual(expect.items[expect.items.len - 1], try canonHash(gpa, &back));
    // gc keeping only A: B's node goes, A still round-trips
    var keep = [_]u32{ a_head, mr.node };
    _ = try t.jump(a_head, null);
    const g = try t.gc(&keep);
    try testing.expect(g.nodes_after < g.nodes_before);
    for (expect.items, 0..) |h, i| {
        _ = try t.jump(@intCast(i), null);
        var z = try materialize(&t.doc, gpa);
        defer z.deinit(gpa);
        try testing.expectEqual(h, try canonHash(gpa, &z));
    }
}
