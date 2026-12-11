//! R27 history, the state layer: the project as the collab document (`schema.zig`) — flat entity
//! maps `<kind>:<id>` of encoded field values plus order lists — and the op batches that move it.
//!
//! Ops (bytes): `S map key value` (set one field), `O list ids` (an order list), and the history's
//! own `D map key` (delete a key), `R map` (remove an entity map), `X list` (remove a list),
//! `N next_id`. `apply` writes the exact inverse batch while it applies a batch, so undo never
//! needs a whole-project copy. Ported from the R27 prototype (experiments/R27-undo-tree), plus
//! per-track touch tracking so a move rebuilds only the tracks it changed (`materializeInto`).
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../root.zig");
const schema = core.schema;
const P = core.project;
const Allocator = std.mem.Allocator;

pub const Buf = std.ArrayList(u8);
pub const Map = std.StringHashMapUnmanaged([]const u8);

// ---------------------------------------------------------------- byte helpers

pub fn putU32(gpa: Allocator, b: *Buf, v: u32) !void {
    var x: [4]u8 = undefined;
    std.mem.writeInt(u32, &x, v, .little);
    try b.appendSlice(gpa, &x);
}
pub fn putU64(gpa: Allocator, b: *Buf, v: u64) !void {
    var x: [8]u8 = undefined;
    std.mem.writeInt(u64, &x, v, .little);
    try b.appendSlice(gpa, &x);
}
pub fn putStr(gpa: Allocator, b: *Buf, s: []const u8) !void {
    try putU32(gpa, b, @intCast(s.len));
    try b.appendSlice(gpa, s);
}

/// The raw bytes of one encoded value (tag + payload), as `schema.Ops.set` writes them.
pub fn valueRaw(r: *schema.Reader) ![]const u8 {
    const s = r.p;
    _ = try r.value();
    return r.b[s..r.p];
}

/// The raw body of an order list: u32 n, then n strings.
pub fn listRaw(r: *schema.Reader) ![]const u8 {
    const s = r.p;
    const n = try r.int(u32);
    for (0..n) |_| _ = try r.str();
    return r.b[s..r.p];
}

// ---------------------------------------------------------------- the document

/// The state as key/value data. Keys and values live in the arena; a changed value is copied
/// again, so the arena grows with edits: `Tree` rebuilds the document (`compact`) when it has
/// grown well past the live data.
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
    pub fn al(d: *Doc) Allocator {
        return d.arena.allocator();
    }
    pub fn dup(d: *Doc, s: []const u8) ![]const u8 {
        return d.al().dupe(u8, s);
    }
    pub fn fieldCount(d: *const Doc) usize {
        var n: usize = 0;
        var it = d.maps.valueIterator();
        while (it.next()) |m| n += m.count();
        return n;
    }
    /// Bytes of live keys and values (what a compacted document needs).
    pub fn liveBytes(d: *const Doc) usize {
        var n: usize = 0;
        var it = d.maps.iterator();
        while (it.next()) |e| {
            n += e.key_ptr.len;
            var ki = e.value_ptr.iterator();
            while (ki.next()) |f| n += f.key_ptr.len + f.value_ptr.len;
        }
        var li = d.lists.iterator();
        while (li.next()) |e| n += e.key_ptr.len + e.value_ptr.len;
        return n;
    }
    /// A copy holding only live data (a fresh arena).
    pub fn copy(d: *const Doc, gpa: Allocator) !Doc {
        var c: Doc = .init(gpa);
        errdefer c.deinit();
        c.next_id = d.next_id;
        try c.maps.ensureTotalCapacity(c.al(), d.maps.count());
        var it = d.maps.iterator();
        while (it.next()) |e| {
            var m: Map = .empty;
            try m.ensureTotalCapacity(c.al(), e.value_ptr.count());
            var ki = e.value_ptr.iterator();
            while (ki.next()) |f| m.putAssumeCapacity(try c.dup(f.key_ptr.*), try c.dup(f.value_ptr.*));
            c.maps.putAssumeCapacity(try c.dup(e.key_ptr.*), m);
        }
        var li = d.lists.iterator();
        while (li.next()) |e| try c.lists.put(c.al(), try c.dup(e.key_ptr.*), try c.dup(e.value_ptr.*));
        return c;
    }
    /// Same maps, keys, values, lists and next id.
    pub fn eql(a: *const Doc, b: *const Doc) bool {
        if (a.next_id != b.next_id or a.maps.count() != b.maps.count() or a.lists.count() != b.lists.count()) return false;
        var it = a.maps.iterator();
        while (it.next()) |e| {
            const m = b.maps.get(e.key_ptr.*) orelse return false;
            if (m.count() != e.value_ptr.count()) return false;
            var ki = e.value_ptr.iterator();
            while (ki.next()) |f| {
                const v = m.get(f.key_ptr.*) orelse return false;
                if (!std.mem.eql(u8, v, f.value_ptr.*)) return false;
            }
        }
        var li = a.lists.iterator();
        while (li.next()) |e| {
            const v = b.lists.get(e.key_ptr.*) orelse return false;
            if (!std.mem.eql(u8, v, e.value_ptr.*)) return false;
        }
        return true;
    }
};

// ---------------------------------------------------------------- what a batch touched

/// Kinds that are not stored on a track (their maps have no `track` field).
fn globalKind(k: schema.Kind) bool {
    return switch (k) {
        .media, .source, .scene, .locator, .blob => true,
        else => false,
    };
}

/// Parent keys: changing one moves an entity between lists, so a value overlay is not enough.
fn parentKey(key: []const u8) bool {
    const keys = [_][]const u8{ "track", "del", "clip", "lane", "modulator", "device", "link", "pad" };
    for (keys) |k| if (std.mem.eql(u8, key, k)) return true;
    return false;
}

fn trackOfValue(v: []const u8) ?u64 {
    if (v.len == 9 and v[0] == 3) return std.mem.readInt(u64, v[1..9], .little);
    return null;
}

fn kindOf(map: []const u8) ?schema.Kind {
    const c = std.mem.indexOfScalar(u8, map, ':') orelse return null;
    return std.meta.stringToEnum(schema.Kind, map[0..c]);
}

fn idOf(map: []const u8) ?u64 {
    const c = std.mem.indexOfScalar(u8, map, ':') orelse return null;
    return std.fmt.parseInt(u64, map[c + 1 ..], 10) catch null;
}

/// What a batch changed, coarse enough to be cheap: which tracks, and whether anything outside
/// tracks (or the track list itself) moved.
pub const Touch = struct {
    tracks: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Project-level fields (the `project` map).
    project: bool = false,
    /// Media, sources, scenes, locators, blobs or an unknown map/list.
    global: bool = false,
    /// A track was created or removed, or the track order changed.
    track_set: bool = false,
    /// Not a pure value change (entities added/removed/moved, lists reordered).
    structural: bool = false,

    pub fn deinit(t: *Touch, gpa: Allocator) void {
        t.tracks.deinit(gpa);
    }
    pub fn reset(t: *Touch) void {
        t.tracks.clearRetainingCapacity();
        t.* = .{ .tracks = t.tracks };
    }
    fn track(t: *Touch, gpa: Allocator, id: u64) !void {
        try t.tracks.put(gpa, id, {});
    }
    /// One entity map is about to change (`m` = its fields before, if it exists).
    fn entity(t: *Touch, gpa: Allocator, map: []const u8, m: ?*const Map) !void {
        if (std.mem.eql(u8, map, "project")) {
            t.project = true;
            return;
        }
        const k = kindOf(map) orelse {
            t.global = true;
            return;
        };
        if (globalKind(k)) {
            t.global = true;
            return;
        }
        if (k == .track) {
            if (idOf(map)) |id| try t.track(gpa, id) else t.global = true;
            return;
        }
        if (m) |mm| if (mm.get("track")) |v| if (trackOfValue(v)) |tid| try t.track(gpa, tid);
    }
    fn list(t: *Touch, gpa: Allocator, name: []const u8) !void {
        t.structural = true;
        if (std.mem.eql(u8, name, "order:tracks")) {
            t.track_set = true;
            return;
        }
        if (!std.mem.startsWith(u8, name, "order:")) {
            t.global = true;
            return;
        }
        const rest = name["order:".len..];
        const c = std.mem.lastIndexOfScalar(u8, rest, ':') orelse {
            t.global = true; // order:scenes
            return;
        };
        const tid = std.fmt.parseInt(u64, rest[c + 1 ..], 10) catch {
            t.global = true;
            return;
        };
        try t.track(gpa, tid);
    }
};

pub const Flags = struct {
    /// Entities appeared/disappeared, moved between tracks or lists reordered: the Project
    /// must be rebuilt. Otherwise the 'S' ops can be laid over the live Project.
    structural: bool = false,
};

/// Apply `ops` to `d`. With `inv`, append the exact inverse batch (so applying `inv` restores
/// `d`). With `values`, append every 'S' record applied (for `schema.overlay`). With `touch`,
/// note which tracks (and whether anything else) changed.
pub fn apply(d: *Doc, gpa: Allocator, ops: []const u8, inv: ?*Buf, values: ?*Buf, touch: ?*Touch) !Flags {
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
                if (touch) |t| try t.entity(gpa, map, d.maps.getPtr(map));
                const gm = try d.maps.getOrPut(d.al(), map);
                if (!gm.found_existing) {
                    gm.key_ptr.* = try d.dup(map);
                    gm.value_ptr.* = .empty;
                    fl.structural = true;
                    if (touch) |t| if (kindOf(map) == .track) {
                        t.track_set = true;
                    };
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
                if (parentKey(key)) {
                    fl.structural = true;
                    if (touch) |t| {
                        if (std.mem.eql(u8, key, "track")) if (trackOfValue(val)) |tid| try t.track(gpa, tid);
                        if (std.mem.eql(u8, key, "del") and kindOf(map) == .track) t.track_set = true;
                    }
                }
            },
            'D' => {
                const map = try r.str();
                const key = try r.str();
                fl.structural = true;
                const m = d.maps.getPtr(map) orelse continue;
                const old = m.get(key) orelse continue;
                if (touch) |t| try t.entity(gpa, map, m);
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
                const m = d.maps.getPtr(map) orelse continue;
                if (touch) |t| {
                    try t.entity(gpa, map, m);
                    if (kindOf(map) == .track) t.track_set = true;
                }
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
                if (touch) |t| try t.list(gpa, list);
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
                if (touch) |t| try t.list(gpa, list);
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
    if (touch) |t| if (fl.structural) {
        t.structural = true;
    };
    if (inv) |out| {
        var k = recs.items.len;
        while (k > 0) {
            k -= 1;
            try out.appendSlice(gpa, recs.items[k].items);
        }
    }
    return fl;
}

/// Ops as text (diagnostics): one record per line, values abbreviated.
pub fn opsText(gpa: Allocator, ops: []const u8, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var r: schema.Reader = .{ .b = ops };
    var n: usize = 0;
    while (!r.done() and n < max) : (n += 1) {
        const tag = try r.byte();
        switch (tag) {
            'S' => {
                const map = try r.str();
                const key = try r.str();
                const v = try r.value();
                try out.print(gpa, "S {s} {s} = ", .{ map, key });
                switch (v) {
                    .nul => try out.appendSlice(gpa, "null"),
                    .boolean => |b| try out.print(gpa, "{}", .{b}),
                    .int => |i| try out.print(gpa, "{d}", .{i}),
                    .float => |f| try out.print(gpa, "{d}", .{f}),
                    .str => |x| try out.print(gpa, "\"{s}\"", .{x}),
                    .bytes => |x| try out.print(gpa, "<{d} bytes>", .{x.len}),
                }
            },
            'D' => {
                const map = try r.str();
                try out.print(gpa, "D {s} {s}", .{ map, try r.str() });
            },
            'R' => try out.print(gpa, "R {s}", .{try r.str()}),
            'O' => {
                const l = try r.str();
                const body = try listRaw(&r);
                try out.print(gpa, "O {s} ({d} B)", .{ l, body.len });
            },
            'X' => try out.print(gpa, "X {s}", .{try r.str()}),
            'N' => try out.print(gpa, "N {d}", .{try r.int(u64)}),
            else => return error.Corrupt,
        }
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- Project -> ops

fn mediaKey(buf: []u8, m: *const P.Media) []const u8 {
    return std.fmt.bufPrint(buf, "id{d}", .{m.id}) catch unreachable;
}

/// The full field stream of `p`, exactly what a collab session seeds a document with.
fn fullStream(gpa: Allocator, p: *const P.Project, o: *schema.Ops) !void {
    try schema.projectFields(gpa, p, o);
    for (p.media.items) |*m| {
        var kb: [24]u8 = undefined;
        try schema.mediaOps(gpa, m, mediaKey(&kb, m), m.bytes, o);
    }
}

/// Forward ops that turn `d` into `p`. Returns the op count. The cost is one reflective encode
/// of the whole project (what collab's `diff` does); `diffScoped` is the fast path.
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
    // keys a map holds in `p` (to delete keys `d` has and `p` no longer writes)
    var seen_keys: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty;
    defer {
        var it = seen_keys.valueIterator();
        while (it.next()) |m| m.deinit(gpa);
        seen_keys.deinit(gpa);
    }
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
                    const sk = try seen_keys.getOrPut(gpa, map);
                    if (!sk.found_existing) sk.value_ptr.* = .empty;
                    try sk.value_ptr.put(gpa, key, {});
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
                    const same = if (d.lists.get(list)) |old| try sameOrder(gpa, old, body) else false;
                    if (!same) {
                        try out.appendSlice(gpa, stream[rs..r.p]);
                        n += 1;
                    }
                },
                else => return error.Corrupt,
            }
        }
    }
    var mi = d.maps.iterator();
    while (mi.next()) |e| {
        const keys = seen_keys.getPtr(e.key_ptr.*) orelse {
            try out.append(gpa, 'R');
            try putStr(gpa, out, e.key_ptr.*);
            n += 1;
            continue;
        };
        var ki = e.value_ptr.keyIterator();
        while (ki.next()) |k| if (!keys.contains(k.*)) {
            try out.append(gpa, 'D');
            try putStr(gpa, out, e.key_ptr.*);
            try putStr(gpa, out, k.*);
            n += 1;
        };
    }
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

fn parseIds(gpa: Allocator, body: []const u8) ![]u64 {
    var r: schema.Reader = .{ .b = body };
    const n = try r.int(u32);
    const ids = try gpa.alloc(u64, n);
    errdefer gpa.free(ids);
    for (ids) |*x| x.* = std.fmt.parseInt(u64, try r.str(), 10) catch std.math.maxInt(u64);
    return ids;
}

/// Does the stored order list `old` order the members of `full` (a complete list of the
/// current members, in order) exactly as `full` does? `schema.materialize` reads a list as:
/// members in list order (first occurrence), then the rest by id. A stored list keeps ids of
/// removed entities (a movable list is filtered by its members, never rewritten for a removal).
fn sameOrder(gpa: Allocator, old: []const u8, full: []const u8) !bool {
    if (std.mem.eql(u8, old, full)) return true;
    const a = try parseIds(gpa, old);
    defer gpa.free(a);
    const b = try parseIds(gpa, full);
    defer gpa.free(b);
    var members: std.AutoHashMapUnmanaged(u64, bool) = .empty; // id -> placed
    defer members.deinit(gpa);
    for (b) |x| try members.put(gpa, x, false);
    var out: std.ArrayList(u64) = .empty;
    defer out.deinit(gpa);
    for (a) |x| {
        const e = members.getPtr(x) orelse continue;
        if (e.*) continue;
        e.* = true;
        try out.append(gpa, x);
    }
    const rest = out.items.len;
    for (b) |x| if (!members.get(x).?) try out.append(gpa, x);
    std.mem.sort(u64, out.items[rest..], {}, std.sort.asc(u64));
    return std.mem.eql(u64, out.items, b);
}

fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasField(T, "capacity");
}

/// Byte-equal tracks (scalars and every list's items). A false "different" only costs time.
/// Relies on clones copying bytes exactly (`Track.cloneLists` does).
pub fn sameTrack(a: *const P.Track, b: *const P.Track) bool {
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
/// that changed (found by memcmp) plus the small project-level lists. Same document result as
/// `diffProject` (a debug build checks this on every record), at a cost that follows the edit.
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
    // order lists of child lists that became empty (or whose track went): the document keeps
    // a list exactly while its list has items, as a diff from nothing would write it
    for (bt.items) |*b| {
        const ai = after.trackIndex(b.id);
        inline for (std.meta.fields(P.Track)) |f| {
            if (comptime isList(f.type)) {
                const gone = if (ai) |i| @field(after.tracks.items[i], f.name).items.len == 0 else true;
                if (@field(b.*, f.name).items.len > 0 and gone) {
                    var nb: [64]u8 = undefined;
                    try out.append(gpa, 'X');
                    try putStr(gpa, out, std.fmt.bufPrint(&nb, "order:" ++ f.name ++ ":{d}", .{b.id}) catch unreachable);
                    n += 1;
                }
            }
        }
    }
    if (before.scenes.items.len > 0 and after.scenes.items.len == 0) {
        try out.append(gpa, 'X');
        try putStr(gpa, out, "order:scenes");
        n += 1;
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
    // media (not Commands; rare): rewrite the changed entries
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(before.media.items), std.mem.sliceAsBytes(after.media.items))) {
        var mo: schema.Ops = .{ .gpa = gpa };
        defer mo.deinit();
        for (after.media.items) |*m| {
            var same = false;
            for (before.media.items) |*x| if (x.id == m.id) {
                same = std.mem.eql(u8, std.mem.asBytes(x), std.mem.asBytes(m));
                break;
            };
            if (same) continue;
            var kb: [24]u8 = undefined;
            try schema.mediaOps(gpa, m, mediaKey(&kb, m), m.bytes, &mo);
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

// ---------------------------------------------------------------- document -> Project

fn dumpMap(gpa: Allocator, out: *Buf, name: []const u8, m: *const Map) !void {
    try out.append(gpa, 'M');
    try putStr(gpa, out, name);
    try putU32(gpa, out, m.count());
    var ki = m.iterator();
    while (ki.next()) |f| {
        try putStr(gpa, out, f.key_ptr.*);
        try out.appendSlice(gpa, f.value_ptr.*);
    }
}

fn dumpList(gpa: Allocator, out: *Buf, name: []const u8, body: []const u8) !void {
    try out.append(gpa, 'L');
    try putStr(gpa, out, name);
    try out.appendSlice(gpa, body);
}

/// The document as a collab dump ('M' maps, 'L' lists), so `schema.materialize` can rebuild a
/// Project: the same code path a collab peer uses.
pub fn dump(d: *const Doc, gpa: Allocator, out: *Buf) !void {
    var it = d.maps.iterator();
    while (it.next()) |e| try dumpMap(gpa, out, e.key_ptr.*, e.value_ptr);
    var li = d.lists.iterator();
    while (li.next()) |e| try dumpList(gpa, out, e.key_ptr.*, e.value_ptr.*);
}

/// The whole Project the document describes.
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

/// The track a map or list belongs to (null = not on a track).
fn trackOfMap(name: []const u8, m: *const Map) ?u64 {
    const k = kindOf(name) orelse return null;
    if (globalKind(k)) return null;
    if (k == .track) return idOf(name);
    const v = m.get("track") orelse return null;
    return trackOfValue(v);
}

fn trackOfList(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, "order:")) return null;
    const rest = name["order:".len..];
    const c = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return null;
    return std.fmt.parseInt(u64, rest[c + 1 ..], 10) catch null;
}

fn hasLinks(p: *const P.Project) bool {
    if (p.sources.items.len > 0) return true;
    for (p.tracks.items) |*t| {
        for (t.clips.items) |c| if (c.link != P.none) return true;
        for (t.midi_clips.items) |c| if (c.link != P.none) return true;
    }
    return false;
}

/// How `materializeInto` brought the Project to the document's state.
pub const Mode = enum { none, overlay, tracks, full };

/// Debug builds compare every fast rebuild with a full one (canonical form + next id).
pub var verify_fast: bool = builtin.mode == .Debug;

/// Bring `p` (which equals the document's state before the batch that produced `touch`/`values`)
/// to the document's current state, rebuilding as little as possible: a value overlay when
/// nothing moved, only the touched tracks when every change is on tracks that exist before and
/// after, else everything. `revision` is kept (the caller bumps it); media always come from the
/// document (exactly like restoring a whole snapshot).
pub fn materializeInto(d: *const Doc, gpa: Allocator, p: *P.Project, touch: *const Touch, values: []const u8) !Mode {
    const mode: Mode = blk: {
        if (touch.global or touch.track_set or hasLinks(p)) break :blk .full;
        if (!touch.structural and values.len > 0) {
            try schema.overlay(gpa, p, values);
            p.next_id = d.next_id;
            break :blk .overlay;
        }
        if (touch.tracks.count() == 0 and !touch.project) {
            p.next_id = d.next_id;
            break :blk .none;
        }
        if (try materializeTracks(d, gpa, p, touch)) break :blk .tracks;
        break :blk .full;
    };
    if (mode == .full) {
        var q = try materialize(d, gpa);
        q.revision = p.revision;
        p.deinit(gpa);
        p.* = q;
    }
    if (verify_fast and mode != .full) try verifyAgainstFull(d, gpa, p, mode);
    return mode;
}

fn verifyAgainstFull(d: *const Doc, gpa: Allocator, p: *const P.Project, mode: Mode) !void {
    var q = try materialize(d, gpa);
    defer q.deinit(gpa);
    const a = try schema.canonical(gpa, p);
    defer gpa.free(a);
    const b = try schema.canonical(gpa, &q);
    defer gpa.free(b);
    if (!std.mem.eql(u8, a, b) or p.next_id != q.next_id) {
        std.log.err("history: {t} rebuild differs from the full rebuild\n--- fast\n{s}\n--- full\n{s}", .{ mode, a, b });
        return error.HistoryMismatch;
    }
}

/// Rebuild only the touched tracks (plus project fields) from the document and splice them into
/// `p`. False = not possible exactly (a track missing, an entity dropped for lack of another
/// track's context): the caller rebuilds everything.
fn materializeTracks(d: *const Doc, gpa: Allocator, p: *P.Project, touch: *const Touch) !bool {
    var b: Buf = .empty;
    defer b.deinit(gpa);
    // per touched track: alive entities of the kinds a track holds, to catch silent drops
    var alive_count: usize = 0;
    var it = d.maps.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        if (std.mem.eql(u8, name, "project")) {
            try dumpMap(gpa, &b, name, e.value_ptr);
            continue;
        }
        const tid = trackOfMap(name, e.value_ptr) orelse {
            try dumpMap(gpa, &b, name, e.value_ptr); // media, sources, scenes, locators: small
            continue;
        };
        if (!touch.tracks.contains(tid)) continue;
        try dumpMap(gpa, &b, name, e.value_ptr);
        if (kindOf(name) != .track) {
            const del = e.value_ptr.get("del");
            if (del == null or !(del.?.len == 1 and del.?[0] == 2)) alive_count += 1;
        }
    }
    var li = d.lists.iterator();
    while (li.next()) |e| {
        const tid = trackOfList(e.key_ptr.*) orelse {
            try dumpList(gpa, &b, e.key_ptr.*, e.value_ptr.*);
            continue;
        };
        if (touch.tracks.contains(tid)) try dumpList(gpa, &b, e.key_ptr.*, e.value_ptr.*);
    }
    var dm = try schema.Dump.parse(gpa, b.items);
    defer dm.deinit();
    var side: schema.Side = .{};
    defer side.deinit(gpa);
    var q = try schema.materialize(gpa, &dm, &side);
    defer q.deinit(gpa);
    // every touched track must exist on both sides, and nothing may have been dropped
    if (q.tracks.items.len != touch.tracks.count()) return false;
    var got: usize = side.hidden_lanes.items.len;
    for (q.tracks.items) |*t| {
        if (p.trackIndex(t.id) == null) return false;
        inline for (std.meta.fields(P.Track)) |f| {
            if (comptime isList(f.type)) got += @field(t.*, f.name).items.len;
        }
    }
    if (got != alive_count) return false;
    // splice
    for (q.tracks.items) |*t| {
        const i = p.trackIndex(t.id).?;
        p.tracks.items[i].deinitLists(gpa);
        p.tracks.items[i] = t.*;
        t.* = .{ .id = t.id };
    }
    if (touch.project) {
        inline for (std.meta.fields(P.Project)) |f| {
            const skip = comptime blk: {
                for (schema.project_skip) |s| if (std.mem.eql(u8, s, f.name)) break :blk true;
                break :blk false;
            };
            if (!skip) @field(p.*, f.name) = @field(q, f.name);
        }
    }
    p.next_id = d.next_id;
    return true;
}

// ---------------------------------------------------------------- checkpoints (buckets)

/// Bucket of a map or list: one per (track, kind), one per global kind, one for the project.
pub fn bucketOf(name: []const u8, m: ?*const Map) u64 {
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
    if (m) |mm| if (mm.get("track")) |v| if (trackOfValue(v)) |tid| {
        return (tid << 8) | k;
    };
    return k;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn canon(gpa: Allocator, p: *const P.Project) ![]u8 {
    return schema.canonical(gpa, p);
}

test "doc: apply writes an exact inverse; scoped diff = full diff; materialize round-trips" {
    const gpa = testing.allocator;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    const m = try p.addMedia(gpa, "media/a.wav", 48_000, 2, 480_000);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    _ = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("B") } })).created;
    const c1 = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = m, .start = 0, .length = 705_600 } })).created;

    var d: Doc = .init(gpa);
    defer d.deinit();
    var f: Buf = .empty;
    defer f.deinit(gpa);
    _ = try diffProject(&d, gpa, &p, &f);
    _ = try apply(&d, gpa, f.items, null, null, null);
    var q = try materialize(&d, gpa);
    defer q.deinit(gpa);
    const ca = try canon(gpa, &p);
    defer gpa.free(ca);
    const cb = try canon(gpa, &q);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);

    var before = try p.clone(gpa);
    defer before.deinit(gpa);
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = c1, .db = -3 } });
    _ = try p.apply(gpa, .{ .remove_track = .{ .track = t1 } });
    var s: Buf = .empty;
    defer s.deinit(gpa);
    _ = try diffScoped(gpa, &before, &p, &s);
    var snap = try d.copy(gpa);
    defer snap.deinit();
    var inv: Buf = .empty;
    defer inv.deinit(gpa);
    _ = try apply(&d, gpa, s.items, &inv, null, null);
    var rest: Buf = .empty;
    defer rest.deinit(gpa);
    if (try diffProject(&d, gpa, &p, &rest) != 0) {
        const txt = try opsText(gpa, rest.items, 20);
        defer gpa.free(txt);
        std.debug.print("left:\n{s}\n", .{txt});
        return error.TestUnexpectedResult;
    }
    _ = try apply(&d, gpa, inv.items, null, null, null);
    try testing.expect(d.eql(&snap));
}
