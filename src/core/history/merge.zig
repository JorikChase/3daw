//! R27 H4: compare two history nodes, merge a branch into the current one, cherry-pick.
//!
//! All three work on the collab-schema documents (`doc.zig`) of history nodes, never on whole
//! Projects:
//!
//! - **Compare** (`compare`): the documents of two nodes (any branches) side by side, grouped by
//!   entity: tracks, clips, devices, automation, contents (notes, warp markers, gain points …)
//!   and project settings, each added / removed / changed (with the changed fields). Clip boxes
//!   of both states feed the panel's mini arrangement.
//! - **Merge** (`plan` with the merge base): three-way, field by field. For every entity map and
//!   every key, base (the deepest common ancestor, following both parents of earlier merges),
//!   ours (the head) and theirs (the other branch's node): only theirs changed → taken
//!   automatically; both changed to different values → a conflict. An entity removed on one side
//!   and edited on the other is one conflict for the whole entity; an order list both sides
//!   reordered differently is a conflict (lists where one side only added members merge by
//!   inserting the new members after their predecessor). Choosing per conflict gives the op
//!   batch, recorded as one undoable two-parent node (History.mergeApply).
//! - **Cherry-pick** (`plan` with base = the node before the picked action / segment): the same
//!   three-way rule, with the segment's start as the base; recorded as an ordinary node.
//!
//! Entity ids: two branches allocate ids from the same counter (`next_id` at the fork point), so
//! both may have created a different `clip:57`. Before the three-way pass, the entities theirs
//! created since the base are renumbered past ours' ids (`remapDoc`) whenever ours created any
//! too, rewriting the id fields that point at them (`id_keys`) and the order lists. Known limit:
//! a later merge of the same branch sees the renumbered entities as different ones (an edit of
//! them on the other branch shows as an entity conflict, ours kept by default).
const std = @import("std");
const core = @import("../root.zig");
const schema = core.schema;
const doc = @import("doc.zig");
const tree_mod = @import("tree.zig");
const Tree = tree_mod.Tree;
const Doc = doc.Doc;
const Buf = doc.Buf;
const Map = doc.Map;
const Allocator = std.mem.Allocator;
const nil = tree_mod.nil;

// ---------------------------------------------------------------- documents of nodes

/// The document at node `id` (a copy; the tree and its head are not moved).
pub fn docAt(t: *Tree, id: u32) !Doc {
    const gpa = t.gpa;
    if (id >= t.nodes.items.len) return error.NotFound;
    if (id == t.head) return t.doc.copy(gpa);
    var a = id;
    var path: std.ArrayList(u32) = .empty;
    defer path.deinit(gpa);
    while (a != nil and !t.ckptAvailable(a)) : (a = t.nodes.items[a].parent) try path.append(gpa, a);
    var d: Doc = if (a != nil) try tree_mod.loadCheckpoint(gpa, &t.store, t.nodes.items[a].ckpt) else .init(gpa);
    errdefer d.deinit();
    var k = path.items.len;
    while (k > 0) {
        k -= 1;
        const ops = try t.store.get(gpa, t.nodes.items[path.items[k]].fwd);
        defer gpa.free(ops);
        _ = try doc.apply(&d, gpa, ops, null, null, null);
    }
    return d;
}

/// Every ancestor of `from` (itself included), following both parents of merge nodes.
fn ancestors(t: *const Tree, gpa: Allocator, from: u32, set: *std.AutoHashMapUnmanaged(u32, void)) !void {
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, from);
    while (stack.pop()) |x| {
        if (x == nil or x >= t.nodes.items.len) continue;
        const g = try set.getOrPut(gpa, x);
        if (g.found_existing) continue;
        const n = t.nodes.items[x];
        try stack.append(gpa, n.parent);
        if (n.merge != nil) try stack.append(gpa, n.merge);
    }
}

/// `a` is `b` or an ancestor of it (through merges too).
pub fn contains(t: *const Tree, gpa: Allocator, b: u32, a: u32) !bool {
    var set: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer set.deinit(gpa);
    try ancestors(t, gpa, b, &set);
    return set.contains(a);
}

/// The deepest common ancestor of `a` and `b` (through merges: after merging a branch once, the
/// next merge of it starts from what was merged).
pub fn mergeBase(t: *const Tree, gpa: Allocator, a: u32, b: u32) !u32 {
    var sa: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer sa.deinit(gpa);
    try ancestors(t, gpa, a, &sa);
    var sb: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer sb.deinit(gpa);
    try ancestors(t, gpa, b, &sb);
    var best: u32 = 0;
    var it = sb.keyIterator();
    while (it.next()) |x| if (sa.contains(x.*)) {
        const dx = t.nodes.items[x.*].depth;
        const db = t.nodes.items[best].depth;
        if (dx > db or (dx == db and x.* > best)) best = x.*;
    };
    return best;
}

// ---------------------------------------------------------------- small helpers

fn kindOf(map: []const u8) []const u8 {
    const c = std.mem.indexOfScalar(u8, map, ':') orelse return map;
    return map[0..c];
}

fn idOf(map: []const u8) ?u64 {
    const c = std.mem.lastIndexOfScalar(u8, map, ':') orelse return null;
    return std.fmt.parseInt(u64, map[c + 1 ..], 10) catch null;
}

fn rawEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn mapEq(a: ?*const Map, b: ?*const Map) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    if (a.?.count() != b.?.count()) return false;
    var it = a.?.iterator();
    while (it.next()) |e| if (!rawEql(e.value_ptr.*, b.?.get(e.key_ptr.*))) return false;
    return true;
}

const raw_true = [_]u8{2};

fn isDel(m: ?*const Map) bool {
    const mm = m orelse return false;
    return rawEql(mm.get("del"), &raw_true);
}

fn alive(m: ?*const Map) bool {
    return m != null and !isDel(m);
}

fn getInt(m: ?*const Map, key: []const u8) ?i64 {
    const raw = (m orelse return null).get(key) orelse return null;
    if (raw.len != 9 or raw[0] != 3) return null;
    return std.mem.readInt(i64, raw[1..9], .little);
}

fn getStr(m: ?*const Map, key: []const u8) []const u8 {
    const raw = (m orelse return "").get(key) orelse return "";
    var r: schema.Reader = .{ .b = raw };
    const v = r.value() catch return "";
    return if (v == .str) v.str else "";
}

fn opS(gpa: Allocator, b: *Buf, map: []const u8, key: []const u8, raw: []const u8) !void {
    try b.append(gpa, 'S');
    try doc.putStr(gpa, b, map);
    try doc.putStr(gpa, b, key);
    try b.appendSlice(gpa, raw);
}
fn opD(gpa: Allocator, b: *Buf, map: []const u8, key: []const u8) !void {
    try b.append(gpa, 'D');
    try doc.putStr(gpa, b, map);
    try doc.putStr(gpa, b, key);
}
fn opR(gpa: Allocator, b: *Buf, map: []const u8) !void {
    try b.append(gpa, 'R');
    try doc.putStr(gpa, b, map);
}
fn opO(gpa: Allocator, b: *Buf, list: []const u8, body: []const u8) !void {
    try b.append(gpa, 'O');
    try doc.putStr(gpa, b, list);
    try b.appendSlice(gpa, body);
}
fn opX(gpa: Allocator, b: *Buf, list: []const u8) !void {
    try b.append(gpa, 'X');
    try doc.putStr(gpa, b, list);
}

/// Ops turning map `from` (ours) into `to` (theirs).
fn opsWholeMap(gpa: Allocator, b: *Buf, map: []const u8, from: ?*const Map, to: ?*const Map) !usize {
    var n: usize = 0;
    const tm = to orelse {
        if (from != null) {
            try opR(gpa, b, map);
            n += 1;
        }
        return n;
    };
    const keys = try sortedKeys(gpa, &.{ tm, from });
    defer gpa.free(keys);
    for (keys) |k| {
        const vt = tm.get(k);
        const vo = if (from) |f| f.get(k) else null;
        if (rawEql(vt, vo)) continue;
        if (vt) |v| try opS(gpa, b, map, k, v) else try opD(gpa, b, map, k);
        n += 1;
    }
    return n;
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The union of the keys of `maps` (nulls skipped), sorted (deterministic output).
fn sortedKeys(gpa: Allocator, maps: []const ?*const Map) ![][]const u8 {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer set.deinit(gpa);
    for (maps) |m| if (m) |mm| {
        var it = mm.keyIterator();
        while (it.next()) |k| try set.put(gpa, k.*, {});
    };
    const out = try gpa.alloc([]const u8, set.count());
    var i: usize = 0;
    var it = set.keyIterator();
    while (it.next()) |k| : (i += 1) out[i] = k.*;
    std.mem.sort([]const u8, out, {}, lessStr);
    return out;
}

fn sortedMapNames(gpa: Allocator, docs: []const *const Doc) ![][]const u8 {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer set.deinit(gpa);
    for (docs) |d| {
        var it = d.maps.keyIterator();
        while (it.next()) |k| try set.put(gpa, k.*, {});
    }
    const out = try gpa.alloc([]const u8, set.count());
    var i: usize = 0;
    var it = set.keyIterator();
    while (it.next()) |k| : (i += 1) out[i] = k.*;
    std.mem.sort([]const u8, out, {}, lessStr);
    return out;
}

fn sortedListNames(gpa: Allocator, docs: []const *const Doc) ![][]const u8 {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer set.deinit(gpa);
    for (docs) |d| {
        var it = d.lists.keyIterator();
        while (it.next()) |k| try set.put(gpa, k.*, {});
    }
    const out = try gpa.alloc([]const u8, set.count());
    var i: usize = 0;
    var it = set.keyIterator();
    while (it.next()) |k| : (i += 1) out[i] = k.*;
    std.mem.sort([]const u8, out, {}, lessStr);
    return out;
}

fn parseList(a: Allocator, body: ?[]const u8) ![]u64 {
    const b = body orelse return &.{};
    var r: schema.Reader = .{ .b = b };
    const n = try r.int(u32);
    const out = try a.alloc(u64, n);
    for (out) |*x| x.* = std.fmt.parseInt(u64, try r.str(), 10) catch std.math.maxInt(u64);
    return out;
}

fn listBody(a: Allocator, ids: []const u64) ![]const u8 {
    var b: Buf = .empty;
    try doc.putU32(a, &b, @intCast(ids.len));
    var tmp: [24]u8 = undefined;
    for (ids) |id| try doc.putStr(a, &b, std.fmt.bufPrint(&tmp, "{d}", .{id}) catch unreachable);
    return b.items;
}

fn has(ids: []const u64, x: u64) bool {
    return std.mem.indexOfScalar(u64, ids, x) != null;
}

/// `xs` keeping only members of both `in1` and `in2`.
fn filterTo(a: Allocator, xs: []const u64, in1: []const u64, in2: []const u64) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    for (xs) |x| if (has(in1, x) and has(in2, x)) try out.append(a, x);
    return out.items;
}

/// `keep` (an order list) with every id of `donor` that `keep` lacks inserted after its
/// predecessor in `donor` (at the front when it has none there).
fn insertNew(a: Allocator, keep: []const u64, donor: []const u64) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    try out.appendSlice(a, keep);
    for (donor, 0..) |x, i| {
        if (has(out.items, x)) continue;
        var at: usize = 0;
        var j = i;
        while (j > 0) {
            j -= 1;
            if (std.mem.indexOfScalar(u64, out.items, donor[j])) |p| {
                at = p + 1;
                break;
            }
        }
        try out.insert(a, at, x);
    }
    return out.items;
}

// ---------------------------------------------------------------- ids

/// Fields that hold entity ids (`core.Id`) besides the entity's own map name. A field added to
/// core that points at another entity must be listed here for merges to renumber it.
pub const id_keys = [_][]const u8{ "track", "clip", "lane", "host", "sidechain", "link", "owner", "modulator", "source", "target", "parent", "input", "collide", "playlist", "note", "device" };

fn isIdKey(key: []const u8) bool {
    const seg = if (std.mem.lastIndexOfScalar(u8, key, '.')) |d| key[d + 1 ..] else key;
    for (id_keys) |k| if (std.mem.eql(u8, k, seg)) return true;
    return false;
}

const Remap = struct {
    lo: u64,
    hi: u64,
    off: u64,
    n: usize = 0,

    fn id(m: *const Remap, x: u64) u64 {
        return if (m.off != 0 and x >= m.lo and x < m.hi) x + m.off else x;
    }
};

/// A copy of `d` with the ids in [lo, hi) moved up by `off` (map names, id fields, ParamAddr
/// owners, order lists and their names).
fn remapDoc(gpa: Allocator, d: *const Doc, m: *Remap) !Doc {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var ops: Buf = .empty;
    var mi = d.maps.iterator();
    while (mi.next()) |e| {
        const map = e.key_ptr.*;
        var name = map;
        if (std.mem.indexOfScalar(u8, map, ':') != null and !std.mem.startsWith(u8, map, "media:")) if (idOf(map)) |id| {
            const nid = m.id(id);
            if (nid != id) {
                name = try std.fmt.allocPrint(a, "{s}:{d}", .{ map[0..std.mem.lastIndexOfScalar(u8, map, ':').?], nid });
                m.n += 1;
            }
        };
        var ki = e.value_ptr.iterator();
        while (ki.next()) |kv| {
            var raw = kv.value_ptr.*;
            const key = kv.key_ptr.*;
            if (raw.len == 9 and raw[0] == 3 and isIdKey(key)) {
                const v: u64 = @bitCast(std.mem.readInt(i64, raw[1..9], .little));
                const nv = m.id(v);
                if (nv != v) {
                    const nr = try a.alloc(u8, 9);
                    nr[0] = 3;
                    std.mem.writeInt(i64, nr[1..9], @bitCast(nv), .little);
                    raw = nr;
                }
            } else if (raw.len == 1 + 4 + 12 and raw[0] == 6 and std.mem.eql(u8, key, "addr")) {
                // ParamAddr: bytes (owner u64, param u32)
                const v = std.mem.readInt(u64, raw[5..13], .little);
                const nv = m.id(v);
                if (nv != v) {
                    const nr = try a.dupe(u8, raw);
                    std.mem.writeInt(u64, nr[5..13], nv, .little);
                    raw = nr;
                }
            }
            try opS(a, &ops, name, key, raw);
        }
    }
    var li = d.lists.iterator();
    while (li.next()) |e| {
        var name = e.key_ptr.*;
        if (idOf(name)) |id| {
            const nid = m.id(id);
            if (nid != id) name = try std.fmt.allocPrint(a, "{s}:{d}", .{ name[0..std.mem.lastIndexOfScalar(u8, name, ':').?], nid });
        }
        const ids = try parseList(a, e.value_ptr.*);
        for (ids) |*x| x.* = m.id(x.*);
        try opO(a, &ops, name, try listBody(a, ids));
    }
    try ops.append(a, 'N');
    try doc.putU64(a, &ops, m.id(d.next_id -| 1) + 1);
    var out: Doc = .init(gpa);
    errdefer out.deinit();
    _ = try doc.apply(&out, gpa, ops.items, null, null, null);
    if (d.next_id <= m.lo) out.next_id = d.next_id;
    return out;
}

// ---------------------------------------------------------------- labels

pub fn prettyKind(kind: []const u8) []const u8 {
    const names = .{
        .{ "track", "Track" },          .{ "clip", "Clip" },           .{ "midi_clip", "MIDI clip" },
        .{ "device", "Device" },        .{ "lane", "Clip envelope" },  .{ "auto_lane", "Automation lane" },
        .{ "auto_point", "Automation point" }, .{ "note", "Note" },    .{ "modulator", "Modulator" },
        .{ "route", "Modulation route" }, .{ "warp_marker", "Warp marker" }, .{ "gain_point", "Gain point" },
        .{ "scene", "Scene" },          .{ "locator", "Locator" },     .{ "playlist", "Playlist" },
        .{ "source", "Clip source" },   .{ "media", "Media" },         .{ "project", "Project" },
        .{ "tune_note", "Tune note" },  .{ "zone", "Sampler zone" },   .{ "pad", "Drum pad" },
        .{ "transient", "Transient" },  .{ "blob", "Data" },
        .{ "block", "Tool block" },
    };
    inline for (names) |n| if (std.mem.eql(u8, kind, n[0])) return n[1];
    return kind;
}

/// "Clip "Verse"", "Device EQ on "Bass"", "Note 41 in "Lead"" (names looked up in `docs`).
pub fn entityLabel(a: Allocator, docs: []const *const Doc, map: []const u8) ![]const u8 {
    const kind = kindOf(map);
    if (std.mem.eql(u8, map, "project")) return "Project";
    var m: ?*const Map = null;
    for (docs) |d| if (d.maps.getPtr(map)) |x| {
        m = x;
        if (alive(x)) break;
    };
    var name = getStr(m, "name");
    if (std.mem.eql(u8, kind, "device")) {
        const pn = getStr(m, "plugin.name");
        name = if (pn.len > 0) pn else getStr(m, "kind");
    }
    const id = idOf(map) orelse 0;
    const own = if (name.len > 0) try std.fmt.allocPrint(a, "{s} \"{s}\"", .{ prettyKind(kind), name }) else if (std.mem.eql(u8, kind, "media")) "Media" else try std.fmt.allocPrint(a, "{s} {d}", .{ prettyKind(kind), id });
    if (std.mem.eql(u8, kind, "track")) return own;
    // where it lives
    if (ownerTrack(docs, m)) |tid| {
        var tb: [32]u8 = undefined;
        const tmap = std.fmt.bufPrint(&tb, "track:{d}", .{tid}) catch return own;
        for (docs) |d| if (d.maps.getPtr(tmap)) |tm| {
            const tn = getStr(tm, "name");
            if (tn.len > 0) return std.fmt.allocPrint(a, "{s} on \"{s}\"", .{ own, tn });
        };
    }
    return own;
}

/// The track an entity belongs to (its `track` field, or through its clip / lane).
fn ownerTrack(docs: []const *const Doc, m_in: ?*const Map) ?u64 {
    var m = m_in;
    var hops: usize = 0;
    while (hops < 4) : (hops += 1) {
        if (getInt(m, "track")) |t| return @bitCast(t);
        const via = [_]struct { key: []const u8, kinds: []const []const u8 }{
            .{ .key = "clip", .kinds = &.{ "clip", "midi_clip" } },
            .{ .key = "lane", .kinds = &.{ "auto_lane", "lane", "device" } },
        };
        var next: ?*const Map = null;
        outer: for (via) |v| if (getInt(m, v.key)) |pid| for (v.kinds) |k| {
            var b: [48]u8 = undefined;
            const nm = std.fmt.bufPrint(&b, "{s}:{d}", .{ k, pid }) catch continue;
            for (docs) |d| if (d.maps.getPtr(nm)) |x| {
                next = x;
                break :outer;
            };
        };
        m = next orelse return null;
    }
    return null;
}

/// A value for people: `-6`, `on`, `"Bass"`, `none`, `12 B of data`.
pub fn fmtValue(a: Allocator, raw: ?[]const u8) ![]const u8 {
    const r0 = raw orelse return "(none)";
    var r: schema.Reader = .{ .b = r0 };
    const v = r.value() catch return "?";
    return switch (v) {
        .nul => "none",
        .boolean => |b| if (b) "on" else "off",
        .int => |i| std.fmt.allocPrint(a, "{d}", .{i}),
        .float => |f| blk: {
            const s = try std.fmt.allocPrint(a, "{d:.3}", .{f});
            var e = s.len;
            if (std.mem.indexOfScalar(u8, s, '.') != null) {
                while (e > 0 and s[e - 1] == '0') e -= 1;
                if (e > 0 and s[e - 1] == '.') e -= 1;
            }
            break :blk s[0..e];
        },
        .str => |s| std.fmt.allocPrint(a, "\"{s}\"", .{s}),
        .bytes => |b| std.fmt.allocPrint(a, "{d} B of data", .{b.len}),
    };
}

/// "gain_db" → "gain db", "eq3.freq" → "eq3 freq".
pub fn prettyKey(a: Allocator, key: []const u8) ![]const u8 {
    const o = try a.dupe(u8, key);
    for (o) |*c| if (c.* == '_' or c.* == '.') {
        c.* = ' ';
    };
    return o;
}

// ---------------------------------------------------------------- three-way plan

pub const ConflictKind = enum { field, entity, list };

pub const Conflict = struct {
    kind: ConflictKind,
    map: []const u8,
    /// The field (`field`), "" (`entity`, `list`).
    key: []const u8,
    /// For people: "Clip "Verse" on "Bass" · gain db".
    label: []const u8,
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
    /// Ops that take theirs (applied on top of the automatic ones).
    ops_theirs: []const u8,
};

pub const Mode = enum { merge, pick };

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    mode: Mode,
    base: u32,
    ours: u32,
    theirs: u32,
    /// Changes that apply without a question (op batch): how many entities / order lists they
    /// change, and how many fields.
    auto_ops: []const u8 = &.{},
    auto_count: usize = 0,
    auto_fields: usize = 0,
    /// What they are, for people (the first `max_labels`).
    auto_labels: []const []const u8 = &.{},
    conflicts: []Conflict = &.{},
    /// The document's next id after the merge (theirs' new ids renumbered past ours').
    next_id: u64 = 0,
    ours_next: u64 = 0,
    /// Entities of theirs renumbered (both sides created entities since the base).
    renumbered: usize = 0,

    pub const max_labels = 200;

    pub fn deinit(p: *Plan) void {
        p.arena.deinit();
    }

    /// The batch to record: the automatic changes, theirs for every conflict `take_theirs`
    /// says (missing entries keep ours), and the next id.
    pub fn ops(p: *const Plan, gpa: Allocator, take_theirs: []const bool, out: *Buf) !void {
        try out.appendSlice(gpa, p.auto_ops);
        for (p.conflicts, 0..) |c, i| if (i < take_theirs.len and take_theirs[i]) try out.appendSlice(gpa, c.ops_theirs);
        if (p.next_id > p.ours_next) {
            try out.append(gpa, 'N');
            try doc.putU64(gpa, out, p.next_id);
        }
    }

    /// Nothing to bring over (theirs is already contained, or changed nothing ours lacks).
    pub fn empty(p: *const Plan) bool {
        return p.auto_count == 0 and p.auto_fields == 0 and p.conflicts.len == 0;
    }
};

/// The three-way plan bringing the changes from `base` to `theirs` onto the tree's head (ours).
/// The tree's document must be at its head (History attaches first).
pub fn plan(t: *Tree, mode: Mode, base: u32, theirs: u32) !Plan {
    const gpa = t.gpa;
    const n = t.nodes.items.len;
    if (base >= n or theirs >= n) return error.NotFound;
    var pl: Plan = .{ .arena = .init(gpa), .mode = mode, .base = base, .ours = t.head, .theirs = theirs };
    errdefer pl.deinit();
    const a = pl.arena.allocator();

    var bd = try docAt(t, base);
    defer bd.deinit();
    var td0 = try docAt(t, theirs);
    defer td0.deinit();
    const od = &t.doc;
    pl.ours_next = od.next_id;

    // theirs' new entities get ids past ours' when both sides created some since the base;
    // nothing to renumber when theirs is already part of ours (its entities are ours)
    var rm: Remap = .{ .lo = bd.next_id, .hi = td0.next_id, .off = 0 };
    const theirs_in_ours = try contains(t, gpa, t.head, theirs);
    if (!theirs_in_ours and td0.next_id > bd.next_id and od.next_id > bd.next_id) rm.off = od.next_id - bd.next_id;
    var td_r: ?Doc = if (rm.off != 0) try remapDoc(gpa, &td0, &rm) else null;
    defer if (td_r) |*x| x.deinit();
    const td: *const Doc = if (td_r) |*x| x else &td0;
    pl.renumbered = rm.n;
    pl.next_id = @max(od.next_id, td.next_id);

    const docs = [_]*const Doc{ od, td, &bd };
    var auto: Buf = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    var conflicts: std.ArrayList(Conflict) = .empty;

    const names = try sortedMapNames(gpa, &.{ &bd, od, td });
    defer gpa.free(names);
    for (names) |map| {
        const bm = bd.maps.getPtr(map);
        const om = od.maps.getPtr(map);
        const tm = td.maps.getPtr(map);
        if (mapEq(tm, bm)) continue; // theirs left it alone
        if (mapEq(om, tm)) continue; // both ended the same
        if (mapEq(om, bm)) {
            // only theirs changed it: theirs, whole
            const k = try opsWholeMap(a, &auto, map, om, tm);
            pl.auto_fields += k;
            pl.auto_count += @intFromBool(k > 0);
            if (k > 0 and labels.items.len < Plan.max_labels) try labels.append(a, try autoLabel(a, &docs, map, om, tm));
            continue;
        }
        // both sides changed this entity
        const del_one = (tm == null) != (om == null) or
            (isDel(tm) and !isDel(bm) and !isDel(om)) or (isDel(om) and !isDel(bm) and !isDel(tm));
        if (del_one and bm != null) {
            var ot: Buf = .empty;
            _ = try opsWholeMap(a, &ot, map, om, tm);
            try conflicts.append(a, .{
                .kind = .entity,
                .map = try a.dupe(u8, map),
                .key = "",
                .label = try entityLabel(a, &docs, map),
                .base = "present",
                .ours = if (!alive(om)) "removed" else "edited",
                .theirs = if (!alive(tm)) "removed" else "edited",
                .ops_theirs = ot.items,
            });
            continue;
        }
        const keys = try sortedKeys(gpa, &.{ bm, om, tm });
        defer gpa.free(keys);
        var touched = false;
        for (keys) |k| {
            const vb = if (bm) |x| x.get(k) else null;
            const vo = if (om) |x| x.get(k) else null;
            const vt = if (tm) |x| x.get(k) else null;
            if (rawEql(vt, vb) or rawEql(vo, vt)) continue;
            if (rawEql(vo, vb)) {
                if (vt) |v| try opS(a, &auto, map, k, v) else try opD(a, &auto, map, k);
                pl.auto_fields += 1;
                touched = true;
                continue;
            }
            var ot: Buf = .empty;
            if (vt) |v| try opS(a, &ot, map, k, v) else try opD(a, &ot, map, k);
            try conflicts.append(a, .{
                .kind = .field,
                .map = try a.dupe(u8, map),
                .key = try a.dupe(u8, k),
                .label = try std.fmt.allocPrint(a, "{s} · {s}", .{ try entityLabel(a, &docs, map), try prettyKey(a, k) }),
                .base = try fmtValue(a, vb),
                .ours = try fmtValue(a, vo),
                .theirs = try fmtValue(a, vt),
                .ops_theirs = ot.items,
            });
        }
        pl.auto_count += @intFromBool(touched);
        if (touched and labels.items.len < Plan.max_labels) try labels.append(a, try std.fmt.allocPrint(a, "{s} changed", .{try entityLabel(a, &docs, map)}));
    }

    // order lists
    const lists = try sortedListNames(gpa, &.{ &bd, od, td });
    defer gpa.free(lists);
    for (lists) |list| {
        const vb = bd.lists.get(list);
        const vo = od.lists.get(list);
        const vt = td.lists.get(list);
        if (rawEql(vt, vb) or rawEql(vo, vt)) continue;
        if (rawEql(vo, vb)) {
            if (vt) |v| try opO(a, &auto, list, v) else try opX(a, &auto, list);
            pl.auto_count += 1;
            continue;
        }
        const lb = try parseList(a, vb);
        const lo = try parseList(a, vo);
        const lt = try parseList(a, vt);
        // the members all three have, in each side's order
        const rb = try filterTo(a, lb, lo, lt);
        const ro = try filterTo(a, lo, lb, lt);
        const rt = try filterTo(a, lt, lb, lo);
        if (std.mem.eql(u64, rt, rb)) {
            // theirs only added (or dropped) members: ours' order with theirs' new ones
            const merged = try insertNew(a, lo, lt);
            if (!std.mem.eql(u64, merged, lo)) {
                try opO(a, &auto, list, try listBody(a, merged));
                pl.auto_count += 1;
            }
            continue;
        }
        if (std.mem.eql(u64, ro, rb)) {
            // ours only added: theirs' order with ours' new ones
            try opO(a, &auto, list, try listBody(a, try insertNew(a, lt, lo)));
            pl.auto_count += 1;
            continue;
        }
        var ot: Buf = .empty;
        try opO(a, &ot, list, try listBody(a, try insertNew(a, lt, lo)));
        try conflicts.append(a, .{
            .kind = .list,
            .map = try a.dupe(u8, list),
            .key = "",
            .label = try listLabel(a, &docs, list),
            .base = "order before",
            .ours = "my order",
            .theirs = "their order",
            .ops_theirs = ot.items,
        });
    }
    pl.auto_ops = auto.items;
    pl.auto_labels = labels.items;
    pl.conflicts = conflicts.items;
    return pl;
}

fn autoLabel(a: Allocator, docs: []const *const Doc, map: []const u8, om: ?*const Map, tm: ?*const Map) ![]const u8 {
    const what = if (!alive(om) and alive(tm)) "added" else if (alive(om) and !alive(tm)) "removed" else "changed";
    return std.fmt.allocPrint(a, "{s} {s}", .{ try entityLabel(a, docs, map), what });
}

fn listLabel(a: Allocator, docs: []const *const Doc, list: []const u8) ![]const u8 {
    // "order:clips:12" → "Order of clips on "Bass""
    var it = std.mem.splitScalar(u8, list, ':');
    _ = it.next();
    const what = it.next() orelse "items";
    const owner = it.next();
    if (owner) |o| {
        var b: [40]u8 = undefined;
        const tm = std.fmt.bufPrint(&b, "track:{s}", .{o}) catch "";
        for (docs) |d| if (d.maps.getPtr(tm)) |m| {
            const tn = getStr(m, "name");
            if (tn.len > 0) return std.fmt.allocPrint(a, "Order of {s} on \"{s}\"", .{ what, tn });
        };
    }
    return std.fmt.allocPrint(a, "Order of {s}", .{what});
}

// ---------------------------------------------------------------- compare

pub const Change = enum(u8) { added, removed, changed };
pub const Cat = enum(u8) { track, clip, device, automation, contents, project, other };
pub const n_cats = @typeInfo(Cat).@"enum".fields.len;

pub fn catOf(kind: []const u8) Cat {
    const m = .{
        .{ "track", Cat.track },          .{ "clip", Cat.clip },               .{ "midi_clip", Cat.clip },
        .{ "device", Cat.device },        .{ "modulator", Cat.device },        .{ "route", Cat.device },
        .{ "zone", Cat.device },          .{ "pad", Cat.device },              .{ "auto_lane", Cat.automation },
        .{ "auto_point", Cat.automation }, .{ "lane", Cat.automation },        .{ "note", Cat.contents },
        .{ "tune_note", Cat.contents },   .{ "warp_marker", Cat.contents },    .{ "gain_point", Cat.contents },
        .{ "block", Cat.automation },
        .{ "transient", Cat.contents },   .{ "project", Cat.project },
    };
    inline for (m) |x| if (std.mem.eql(u8, kind, x[0])) return x[1];
    return .other;
}

pub const Item = struct {
    change: Change,
    cat: Cat,
    map: []const u8,
    label: []const u8,
    /// Owning track id (0 = none).
    track: u64 = 0,
    /// Changed fields with before → after, for people ("gain db −6 → −3; mute off → on").
    detail: []const u8 = "",
};

/// A clip in the mini arrangement: where it is in A and in B (ticks; len 0 = absent there).
pub const Box = struct {
    track: u64,
    a_start: i64 = 0,
    a_len: i64 = 0,
    b_start: i64 = 0,
    b_len: i64 = 0,
    /// null = the same in both.
    change: ?Change = null,
    midi: bool = false,
};

/// A track row of the mini arrangement (B's order, then tracks only A has).
pub const Row = struct {
    id: u64,
    name: []const u8,
    change: ?Change = null,
    /// Devices / automation / contents changed on this track (badges).
    devices: u16 = 0,
    automation: u16 = 0,
    contents: u16 = 0,
};

pub const Diff = struct {
    arena: std.heap.ArenaAllocator,
    a: u32,
    b: u32,
    items: []Item = &.{},
    rows: []Row = &.{},
    boxes: []Box = &.{},
    counts: [n_cats][3]u32 = @splat(@splat(0)),
    /// Items beyond `max_items` are counted but not listed.
    dropped: usize = 0,
    /// The last clip end in either state (ticks).
    end_tick: i64 = 0,

    pub const max_items = 4000;
    pub const max_boxes = 4000;

    pub fn deinit(d: *Diff) void {
        d.arena.deinit();
    }

    pub fn total(d: *const Diff) usize {
        var n: usize = 0;
        for (d.counts) |c| n += c[0] + c[1] + c[2];
        return n;
    }
};

/// What differs between the states of nodes `a` and `b` (any branches).
pub fn compare(t: *Tree, a_id: u32, b_id: u32) !Diff {
    const gpa = t.gpa;
    var df: Diff = .{ .arena = .init(gpa), .a = a_id, .b = b_id };
    errdefer df.deinit();
    const a = df.arena.allocator();
    var da = try docAt(t, a_id);
    defer da.deinit();
    var db0 = try docAt(t, b_id);
    defer db0.deinit();
    // two lines that both created entities since they parted count ids from the same point:
    // B's new ones are renumbered as a merge would, so two different clips never pair up
    var db_r: ?Doc = null;
    defer if (db_r) |*x| x.deinit();
    if (!try contains(t, gpa, a_id, b_id) and !try contains(t, gpa, b_id, a_id)) {
        const base = try mergeBase(t, gpa, a_id, b_id);
        const lo = t.nodes.items[base].next_id;
        if (lo > 0 and da.next_id > lo and db0.next_id > lo) {
            var rm: Remap = .{ .lo = lo, .hi = db0.next_id, .off = da.next_id - lo };
            db_r = try remapDoc(gpa, &db0, &rm);
        }
    }
    const db: *const Doc = if (db_r) |*x| x else &db0;
    const docs = [_]*const Doc{ db, &da };
    var items: std.ArrayList(Item) = .empty;
    var boxes: std.ArrayList(Box) = .empty;
    var rows: std.ArrayList(Row) = .empty;
    var row_of: std.AutoHashMapUnmanaged(u64, usize) = .empty;

    // rows: B's track order, then A's tracks B lacks
    for ([_]*const Doc{ db, &da }) |d| {
        const ids = try parseList(a, d.lists.get("order:tracks"));
        var all: std.ArrayList(u64) = .empty;
        try all.appendSlice(a, ids);
        var it = d.maps.iterator();
        var extra: std.ArrayList(u64) = .empty;
        while (it.next()) |e| if (std.mem.eql(u8, kindOf(e.key_ptr.*), "track") and alive(e.value_ptr)) {
            const id = idOf(e.key_ptr.*) orelse continue;
            if (!has(ids, id)) try extra.append(a, id);
        };
        std.mem.sort(u64, extra.items, {}, std.sort.asc(u64));
        try all.appendSlice(a, extra.items);
        for (all.items) |id| {
            if (row_of.contains(id)) continue;
            var b: [32]u8 = undefined;
            const tm = d.maps.getPtr(std.fmt.bufPrint(&b, "track:{d}", .{id}) catch continue);
            if (!alive(tm)) continue;
            try row_of.put(a, id, rows.items.len);
            try rows.append(a, .{ .id = id, .name = try a.dupe(u8, getStr(tm, "name")) });
        }
    }

    const names = try sortedMapNames(gpa, &.{ &da, db });
    defer gpa.free(names);
    for (names) |map| {
        const ma = da.maps.getPtr(map);
        const mb = db.maps.getPtr(map);
        const kind = kindOf(map);
        const in_a = alive(ma) or std.mem.eql(u8, map, "project");
        const in_b = alive(mb) or std.mem.eql(u8, map, "project");
        const is_clip = std.mem.eql(u8, kind, "clip") or std.mem.eql(u8, kind, "midi_clip");
        const owner = ownerTrack(&docs, if (mb != null) mb else ma) orelse 0;
        var change: ?Change = null;
        if (in_a and !in_b) change = .removed else if (!in_a and in_b) change = .added else if (in_a and in_b and !mapEq(ma, mb)) change = .changed;
        if (is_clip and (in_a or in_b) and boxes.items.len < Diff.max_boxes) {
            var bx: Box = .{ .track = owner, .change = change, .midi = std.mem.eql(u8, kind, "midi_clip") };
            if (in_a) {
                bx.a_start = getInt(ma, "start") orelse 0;
                bx.a_len = getInt(ma, "length") orelse 0;
            }
            if (in_b) {
                bx.b_start = getInt(mb, "start") orelse 0;
                bx.b_len = getInt(mb, "length") orelse 0;
            }
            df.end_tick = @max(df.end_tick, @max(bx.a_start + bx.a_len, bx.b_start + bx.b_len));
            try boxes.append(a, bx);
        }
        const ch = change orelse continue;
        const cat = catOf(kind);
        df.counts[@intFromEnum(cat)][@intFromEnum(ch)] += 1;
        if (row_of.get(if (cat == .track) (idOf(map) orelse 0) else owner)) |ri| {
            const r = &rows.items[ri];
            switch (cat) {
                .track => r.change = ch,
                .device => r.devices +|= 1,
                .automation => r.automation +|= 1,
                .contents => r.contents +|= 1,
                else => {},
            }
        }
        if (items.items.len >= Diff.max_items) {
            df.dropped += 1;
            continue;
        }
        var detail: []const u8 = "";
        if (ch == .changed) {
            var w: std.ArrayList(u8) = .empty;
            const keys = try sortedKeys(gpa, &.{ ma, mb });
            defer gpa.free(keys);
            var shown: usize = 0;
            for (keys) |k| {
                const va = if (ma) |x| x.get(k) else null;
                const vb = if (mb) |x| x.get(k) else null;
                if (rawEql(va, vb)) continue;
                if (shown == 6) {
                    try w.appendSlice(a, "; …");
                    break;
                }
                if (shown > 0) try w.appendSlice(a, "; ");
                try w.print(a, "{s} {s} → {s}", .{ try prettyKey(a, k), try fmtValue(a, va), try fmtValue(a, vb) });
                shown += 1;
            }
            detail = w.items;
        }
        try items.append(a, .{ .change = ch, .cat = cat, .map = try a.dupe(u8, map), .label = try entityLabel(a, &docs, map), .track = owner, .detail = detail });
    }
    // order changes count as a change of the track list / the track
    const lists = try sortedListNames(gpa, &.{ &da, db });
    defer gpa.free(lists);
    for (lists) |list| {
        const la = da.lists.get(list);
        const lb = db.lists.get(list);
        if (rawEql(la, lb)) continue;
        // compare as the materialized order would (members of both, in each list's order)
        const xa = try parseList(a, la);
        const xb = try parseList(a, lb);
        const fa = try filterTo(a, xa, xb, xb);
        const fb = try filterTo(a, xb, xa, xa);
        if (std.mem.eql(u64, fa, fb)) continue;
        if (std.mem.eql(u8, list, "order:tracks")) {
            df.counts[@intFromEnum(Cat.track)][@intFromEnum(Change.changed)] += 1;
            if (items.items.len < Diff.max_items) try items.append(a, .{ .change = .changed, .cat = .track, .map = try a.dupe(u8, list), .label = "Track order", .detail = "tracks reordered" });
        } else if (items.items.len < Diff.max_items) {
            const cat: Cat = if (std.mem.indexOf(u8, list, "devices") != null) .device else if (std.mem.indexOf(u8, list, "clips") != null) .clip else .other;
            df.counts[@intFromEnum(cat)][@intFromEnum(Change.changed)] += 1;
            try items.append(a, .{ .change = .changed, .cat = cat, .map = try a.dupe(u8, list), .label = try listLabel(a, &docs, list), .detail = "reordered" });
        }
    }
    df.items = items.items;
    df.rows = rows.items;
    df.boxes = boxes.items;
    return df;
}
