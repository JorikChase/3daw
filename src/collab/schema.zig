//! The Loro document schema for `core.Project` (R6 M1–M6) and the three conversions on it:
//! `diff` (two Projects -> op batch), `materialize` (doc dump -> Project) and `canonical`
//! (Project -> bytes for convergence checks).
//!
//! Entities (track, clip, device, lane, media) are flat maps `<kind>:<id>` listed in `idx:<kind>`;
//! every scalar is its own LWW key, found by reflecting over the core structs, so a field added to
//! core is synced without touching this file. Nested structs and arrays flatten to dotted keys
//! (`eq3.gain_db`, `plugin.uid`). A shape's points are one immutable value (`shape.pts`, n × 3 f32),
//! so a curve is always valid (x ordering, n ≤ 32) after a merge. Removal is a tombstone
//! (`del = true`), which keeps undo of a removal exact and order positions stable. Order lives in
//! movable lists (`order:tracks`, `order:clips:<tid>`, …) filtered by the entity's own parent
//! field (`track`), so concurrent moves never duplicate or lose an entity.
const std = @import("std");
const core = @import("core");
const P = core.project;
const Id = core.Id;
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    nul,
    boolean: bool,
    int: i64,
    float: f64,
    str: []const u8,
    bytes: []const u8,

    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .nul => true,
            .boolean => |x| x == b.boolean,
            .int => |x| x == b.int,
            .float => |x| @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.float)),
            .str => |x| std.mem.eql(u8, x, b.str),
            .bytes => |x| std.mem.eql(u8, x, b.bytes),
        };
    }
};

pub const Field = struct { key: []const u8, val: Value };
pub const Fields = std.ArrayList(Field);
pub const Lookup = std.StringHashMapUnmanaged(Value);

pub const Kind = enum { track, clip, device, lane, media };

pub const project_skip: []const []const u8 = &.{ "tracks", "media", "next_id", "revision" };
pub const track_skip: []const []const u8 = &.{ "id", "clips", "devices", "lanes" };
pub const entity_skip: []const []const u8 = &.{"id"};

fn inList(comptime list: []const []const u8, comptime name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn isArrayList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasField(T, "capacity");
}

// ---------------------------------------------------------------- encode (struct -> fields)

pub fn encode(a: Allocator, comptime T: type, v: *const T, comptime prefix: []const u8, comptime skip: []const []const u8, out: *Fields) Allocator.Error!void {
    inline for (std.meta.fields(T)) |f| {
        if (comptime inList(skip, f.name)) continue;
        try encodeOne(a, f.type, &@field(v.*, f.name), prefix ++ f.name, out);
    }
}

fn encodeOne(a: Allocator, comptime F: type, p: *const F, comptime key: []const u8, out: *Fields) Allocator.Error!void {
    if (F == P.Name) return out.append(a, .{ .key = key, .val = .{ .str = try a.dupe(u8, p.slice()) } });
    if (F == P.Shape) {
        try encode(a, P.Shape, p, key ++ ".", &.{ "n", "points" }, out);
        const n = @min(p.n, P.max_shape_points);
        const buf = try a.alloc(u8, @as(usize, n) * 12);
        for (p.points[0..n], 0..) |pt, i| {
            std.mem.writeInt(u32, buf[i * 12 ..][0..4], @bitCast(pt.x), .little);
            std.mem.writeInt(u32, buf[i * 12 + 4 ..][0..4], @bitCast(pt.y), .little);
            std.mem.writeInt(u32, buf[i * 12 + 8 ..][0..4], @bitCast(pt.bend), .little);
        }
        return out.append(a, .{ .key = key ++ ".pts", .val = .{ .bytes = buf } });
    }
    const val: Value = switch (@typeInfo(F)) {
        .bool => .{ .boolean = p.* },
        .int => |i| .{ .int = if (i.bits == 64) @bitCast(p.*) else @intCast(p.*) },
        .float => .{ .float = @floatCast(p.*) },
        .@"enum" => .{ .str = @tagName(p.*) },
        .optional => |o| {
            if (p.*) |*c| return encodeOne(a, o.child, c, key, out);
            return out.append(a, .{ .key = key, .val = .nul });
        },
        .@"struct" => {
            if (comptime isArrayList(F)) return;
            return encode(a, F, p, key ++ ".", &.{}, out);
        },
        .array => |arr| {
            inline for (0..arr.len) |i| try encodeOne(a, arr.child, &p[i], key ++ std.fmt.comptimePrint("{d}", .{i}), out);
            return;
        },
        else => @compileError("collab schema: unsupported field type " ++ @typeName(F)),
    };
    try out.append(a, .{ .key = key, .val = val });
}

// ---------------------------------------------------------------- decode (fields -> struct)

/// Overwrite the fields of `out` found in `get`; missing or mistyped keys keep their value.
pub fn decode(comptime T: type, out: *T, comptime prefix: []const u8, comptime skip: []const []const u8, get: *const Lookup) void {
    inline for (std.meta.fields(T)) |f| {
        if (comptime inList(skip, f.name)) continue;
        decodeOne(f.type, &@field(out.*, f.name), prefix ++ f.name, get);
    }
}

fn decodeOne(comptime F: type, p: *F, comptime key: []const u8, get: *const Lookup) void {
    if (F == P.Name) {
        if (get.get(key)) |v| if (v == .str) {
            p.* = P.Name.from(v.str);
        };
        return;
    }
    if (F == P.Shape) {
        decode(P.Shape, p, key ++ ".", &.{ "n", "points" }, get);
        if (get.get(key ++ ".pts")) |v| if (v == .bytes) {
            const n = @min(v.bytes.len / 12, P.max_shape_points);
            p.n = @intCast(n);
            for (0..n) |i| p.points[i] = .{
                .x = @bitCast(std.mem.readInt(u32, v.bytes[i * 12 ..][0..4], .little)),
                .y = @bitCast(std.mem.readInt(u32, v.bytes[i * 12 + 4 ..][0..4], .little)),
                .bend = @bitCast(std.mem.readInt(u32, v.bytes[i * 12 + 8 ..][0..4], .little)),
            };
        };
        return;
    }
    switch (@typeInfo(F)) {
        .@"struct" => {
            if (comptime isArrayList(F)) return;
            return decode(F, p, key ++ ".", &.{}, get);
        },
        .array => |arr| {
            inline for (0..arr.len) |i| decodeOne(arr.child, &p[i], key ++ std.fmt.comptimePrint("{d}", .{i}), get);
            return;
        },
        else => {},
    }
    const v = get.get(key) orelse return;
    switch (@typeInfo(F)) {
        .bool => if (v == .boolean) {
            p.* = v.boolean;
        },
        .int => |i| if (v == .int) {
            p.* = if (i.bits == 64) @bitCast(v.int) else (std.math.cast(F, v.int) orelse p.*);
        },
        .float => if (v == .float) {
            p.* = @floatCast(v.float);
        },
        .@"enum" => if (v == .str) {
            p.* = std.meta.stringToEnum(F, v.str) orelse p.*;
        },
        .optional => |o| switch (v) {
            .nul => p.* = null,
            .str => if (@typeInfo(o.child) == .@"enum") {
                if (std.meta.stringToEnum(o.child, v.str)) |e| p.* = e;
            },
            else => {},
        },
        else => {},
    }
}

// ---------------------------------------------------------------- op batch writer

pub const Ops = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: Allocator,
    n: usize = 0,

    pub fn deinit(o: *Ops) void {
        o.buf.deinit(o.gpa);
    }

    fn str(o: *Ops, s: []const u8) !void {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(s.len), .little);
        try o.buf.appendSlice(o.gpa, &len);
        try o.buf.appendSlice(o.gpa, s);
    }

    pub fn set(o: *Ops, map: []const u8, key: []const u8, v: Value) !void {
        try o.buf.append(o.gpa, 'S');
        try o.str(map);
        try o.str(key);
        switch (v) {
            .nul => try o.buf.append(o.gpa, 0),
            .boolean => |b| try o.buf.append(o.gpa, if (b) 2 else 1),
            .int => |i| {
                try o.buf.append(o.gpa, 3);
                var b: [8]u8 = undefined;
                std.mem.writeInt(i64, &b, i, .little);
                try o.buf.appendSlice(o.gpa, &b);
            },
            .float => |f| {
                try o.buf.append(o.gpa, 4);
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, @bitCast(f), .little);
                try o.buf.appendSlice(o.gpa, &b);
            },
            .str => |s| {
                try o.buf.append(o.gpa, 5);
                try o.str(s);
            },
            .bytes => |s| {
                try o.buf.append(o.gpa, 6);
                try o.str(s);
            },
        }
        o.n += 1;
    }

    pub fn order(o: *Ops, list: []const u8, ids: []const Id) !void {
        try o.buf.append(o.gpa, 'O');
        try o.str(list);
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(ids.len), .little);
        try o.buf.appendSlice(o.gpa, &len);
        var tmp: [24]u8 = undefined;
        for (ids) |id| try o.str(std.fmt.bufPrint(&tmp, "{d}", .{id}) catch unreachable);
        o.n += 1;
    }
};

// ---------------------------------------------------------------- byte reader (dump / ops)

pub const Reader = struct {
    b: []const u8,
    p: usize = 0,

    pub fn done(r: *const Reader) bool {
        return r.p >= r.b.len;
    }
    pub fn byte(r: *Reader) !u8 {
        if (r.p >= r.b.len) return error.Corrupt;
        r.p += 1;
        return r.b[r.p - 1];
    }
    pub fn take(r: *Reader, n: usize) ![]const u8 {
        if (r.b.len - r.p < n) return error.Corrupt;
        r.p += n;
        return r.b[r.p - n .. r.p];
    }
    pub fn int(r: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    pub fn str(r: *Reader) ![]const u8 {
        return r.take(try r.int(u32));
    }
    pub fn value(r: *Reader) !Value {
        return switch (try r.byte()) {
            0 => .nul,
            1 => .{ .boolean = false },
            2 => .{ .boolean = true },
            3 => .{ .int = try r.int(i64) },
            4 => .{ .float = @bitCast(try r.int(u64)) },
            5 => .{ .str = try r.str() },
            6 => .{ .bytes = try r.str() },
            else => error.Corrupt,
        };
    }
};

// ---------------------------------------------------------------- dump -> Project

pub const Entity = struct { key: []const u8, f: Lookup };

/// Parsed `c3d_dump`. All slices point into `bytes` or the arena.
pub const Dump = struct {
    arena: std.heap.ArenaAllocator,
    project: Lookup = .empty,
    ents: [5]std.ArrayList(Entity) = @splat(.empty),
    lists: std.StringHashMapUnmanaged([]const []const u8) = .empty,

    pub fn deinit(d: *Dump) void {
        d.arena.deinit();
    }

    pub fn parse(gpa: Allocator, bytes: []const u8) !Dump {
        var d: Dump = .{ .arena = .init(gpa) };
        errdefer d.deinit();
        const a = d.arena.allocator();
        var r: Reader = .{ .b = bytes };
        while (!r.done()) switch (try r.byte()) {
            'M' => {
                const name = try r.str();
                const n = try r.int(u32);
                var m: Lookup = .empty;
                try m.ensureTotalCapacity(a, n);
                for (0..n) |_| {
                    const k = try r.str();
                    m.putAssumeCapacity(k, try r.value());
                }
                if (std.mem.eql(u8, name, "project")) {
                    d.project = m;
                } else {
                    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return error.Corrupt;
                    const kind = std.meta.stringToEnum(Kind, name[0..colon]) orelse return error.Corrupt;
                    try d.ents[@intFromEnum(kind)].append(a, .{ .key = name[colon + 1 ..], .f = m });
                }
            },
            'L' => {
                const name = try r.str();
                const n = try r.int(u32);
                const ids = try a.alloc([]const u8, n);
                for (ids) |*s| s.* = try r.str();
                try d.lists.put(a, name, ids);
            },
            else => return error.Corrupt,
        };
        return d;
    }
};

pub const MediaInfo = struct { id: core.MediaId, hash: ?[32]u8, size: u64 };

fn alive(f: *const Lookup) bool {
    const v = f.get("del") orelse return true;
    return !(v == .boolean and v.boolean);
}

fn getId(f: *const Lookup, key: []const u8) Id {
    const v = f.get(key) orelse return P.none;
    return if (v == .int) @bitCast(v.int) else P.none;
}

fn lessId(_: void, x: Id, y: Id) bool {
    return x < y;
}

/// Order `members` by the movable list `list` (first occurrence wins), then the rest by id.
fn ordered(a: Allocator, list: ?[]const []const u8, members: []const Id) ![]Id {
    var set: std.AutoHashMapUnmanaged(Id, bool) = .empty; // id -> placed
    for (members) |m| try set.put(a, m, false);
    var out: std.ArrayList(Id) = .empty;
    if (list) |l| for (l) |s| {
        const id = std.fmt.parseInt(Id, s, 10) catch continue;
        const e = set.getPtr(id) orelse continue;
        if (e.*) continue;
        e.* = true;
        try out.append(a, id);
    };
    const rest_start = out.items.len;
    for (members) |m| if (!set.get(m).?) try out.append(a, m);
    std.mem.sort(Id, out.items[rest_start..], {}, lessId);
    return out.items;
}

fn listName(a: Allocator, comptime sub: []const u8, t: Id) ![]const u8 {
    return std.fmt.allocPrint(a, "order:" ++ sub ++ ":{d}", .{t});
}

/// Rebuild a Project from a dump. Deterministic: depends only on the document state.
pub fn materialize(gpa: Allocator, d: *const Dump, media_out: ?*std.ArrayList(MediaInfo)) !P.Project {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    var p: P.Project = .{};
    errdefer p.deinit(gpa);
    decode(P.Project, &p, "", project_skip, &d.project);

    // media
    for (d.ents[@intFromEnum(Kind.media)].items) |*e| {
        if (!alive(&e.f)) continue;
        var m: P.Media = .{ .id = 0, .path = .{}, .sample_rate = 48_000, .channels = 2, .frames = 0 };
        decode(P.Media, &m, "", &.{}, &e.f);
        if (m.id == 0) continue;
        try p.media.append(gpa, m);
        if (media_out) |mo| {
            var h: [32]u8 = undefined;
            const has = e.key.len == 64 and (std.fmt.hexToBytes(&h, e.key) catch null) != null;
            const size: u64 = if (e.f.get("size")) |v| (if (v == .int) @bitCast(v.int) else 0) else 0;
            try mo.append(gpa, .{ .id = m.id, .hash = if (has) h else null, .size = size });
        }
    }
    std.mem.sort(P.Media, p.media.items, {}, struct {
        fn f(_: void, x: P.Media, y: P.Media) bool {
            return x.id < y.id;
        }
    }.f);

    // tracks
    var tracks: std.AutoHashMapUnmanaged(Id, *const Lookup) = .empty;
    var track_ids: std.ArrayList(Id) = .empty;
    for (d.ents[@intFromEnum(Kind.track)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        try tracks.put(a, id, &e.f);
        try track_ids.append(a, id);
    }
    const torder = try ordered(a, d.lists.get("order:tracks"), track_ids.items);

    // children grouped by parent track
    const Group = std.AutoHashMapUnmanaged(Id, std.ArrayList(Id));
    const Child = struct { f: *const Lookup, track: Id };
    var clips: std.AutoHashMapUnmanaged(Id, Child) = .empty;
    var clip_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.clip)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const t = getId(&e.f, "track");
        if (!tracks.contains(t)) continue;
        try clips.put(a, id, .{ .f = &e.f, .track = t });
        const g = try clip_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }
    var devs: std.AutoHashMapUnmanaged(Id, Child) = .empty;
    var dev_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.device)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const t = getId(&e.f, "track");
        if (!tracks.contains(t)) continue;
        try devs.put(a, id, .{ .f = &e.f, .track = t });
        const g = try dev_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }
    var lanes: std.AutoHashMapUnmanaged(Id, Child) = .empty;
    var lane_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.lane)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const pin = getId(&e.f, "clip");
        // a clip-pinned lane lives on its clip's track and dies with the clip
        const t = if (pin != P.none) (if (clips.get(pin)) |c| c.track else continue) else getId(&e.f, "track");
        if (!tracks.contains(t)) continue;
        try lanes.put(a, id, .{ .f = &e.f, .track = t });
        const g = try lane_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }

    try p.tracks.ensureTotalCapacity(gpa, torder.len);
    for (torder) |tid| {
        var t: P.Track = .{ .id = tid };
        decode(P.Track, &t, "", track_skip, tracks.get(tid).?);
        p.tracks.appendAssumeCapacity(t);
        const tr = &p.tracks.items[p.tracks.items.len - 1];

        const corder = try ordered(a, d.lists.get(try listName(a, "clips", tid)), if (clip_g.get(tid)) |g| g.items else &.{});
        try tr.clips.ensureTotalCapacity(gpa, corder.len);
        for (corder) |cid| {
            var c: P.Clip = .{ .id = cid, .media = 0, .start = 0, .length = 0 };
            decode(P.Clip, &c, "", entity_skip, clips.get(cid).?.f);
            // fades can only be invalid after a concurrent trim; clamp the same way everywhere
            c.fade_in = std.math.clamp(c.fade_in, 0, @max(c.length, 0));
            c.fade_out = std.math.clamp(c.fade_out, 0, @max(c.length - c.fade_in, 0));
            tr.clips.appendAssumeCapacity(c);
        }
        const dorder = try ordered(a, d.lists.get(try listName(a, "devices", tid)), if (dev_g.get(tid)) |g| g.items else &.{});
        try tr.devices.ensureTotalCapacity(gpa, dorder.len);
        for (dorder) |did| {
            var dv: P.Device = .{ .id = did, .kind = .eq };
            decode(P.Device, &dv, "", entity_skip, devs.get(did).?.f);
            tr.devices.appendAssumeCapacity(dv);
        }
        const lorder = try ordered(a, d.lists.get(try listName(a, "lanes", tid)), if (lane_g.get(tid)) |g| g.items else &.{});
        try tr.lanes.ensureTotalCapacity(gpa, lorder.len);
        for (lorder) |lid| {
            var l: P.Lane = .{ .id = lid };
            decode(P.Lane, &l, "", entity_skip, lanes.get(lid).?.f);
            tr.lanes.appendAssumeCapacity(l);
        }
    }
    return p;
}

// ---------------------------------------------------------------- Project pair -> ops

fn entityName(a: Allocator, kind: Kind, id: Id) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}:{d}", .{ @tagName(kind), id });
}

fn idKey(a: Allocator, id: Id) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{id});
}

/// Write the difference of one entity. `before == null`: created; `after == null`: removed.
fn diffEntity(a: Allocator, o: *Ops, kind: Kind, id: Id, before: ?[]const Field, after: ?[]const Field) !void {
    const name = try entityName(a, kind, id);
    const aft = after orelse return o.set(name, "del", .{ .boolean = true });
    if (before) |bef| {
        std.debug.assert(bef.len == aft.len);
        for (bef, aft) |x, y| if (!x.val.eql(y.val)) try o.set(name, y.key, y.val);
    } else {
        try o.set(try std.fmt.allocPrint(a, "idx:{s}", .{@tagName(kind)}), try idKey(a, id), .{ .boolean = true });
        for (aft) |f| try o.set(name, f.key, f.val);
    }
}

fn fieldsOf(a: Allocator, comptime T: type, v: *const T, comptime skip: []const []const u8, parent: ?Id) ![]const Field {
    var f: Fields = .empty;
    if (parent) |t| try f.append(a, .{ .key = "track", .val = .{ .int = @bitCast(t) } });
    try encode(a, T, v, "", skip, &f);
    return f.items;
}

fn sameOrder(after: []const Id, before: []const Id) bool {
    // compare `before` filtered to the members of `after`
    var i: usize = 0;
    for (before) |b| {
        if (std.mem.indexOfScalar(Id, after, b) == null) continue;
        if (i >= after.len or after[i] != b) return false;
        i += 1;
    }
    return i == after.len;
}

fn idsOf(a: Allocator, comptime T: type, items: []const T) ![]Id {
    const out = try a.alloc(Id, items.len);
    for (items, out) |x, *y| y.* = x.id;
    return out;
}

fn childDiff(a: Allocator, o: *Ops, comptime T: type, comptime field: []const u8, kind: Kind, before: *const P.Project, after: *const P.Project) !void {
    const Loc = struct { v: *const T, track: Id };
    var bm: std.AutoHashMapUnmanaged(Id, Loc) = .empty;
    for (before.tracks.items) |*t| for (@field(t, field).items) |*x| try bm.put(a, x.id, .{ .v = x, .track = t.id });
    var am: std.AutoHashMapUnmanaged(Id, void) = .empty;
    for (after.tracks.items) |*t| {
        for (@field(t, field).items) |*x| {
            try am.put(a, x.id, {});
            const fa = try fieldsOf(a, T, x, entity_skip, t.id);
            const fb = if (bm.get(x.id)) |l| try fieldsOf(a, T, l.v, entity_skip, l.track) else null;
            try diffEntity(a, o, kind, x.id, fb, fa);
        }
        const aid = try idsOf(a, T, @field(t, field).items);
        const bid: []const Id = if (before.trackIndex(t.id)) |bi| try idsOf(a, T, @field(before.tracks.items[bi], field).items) else &.{};
        if (!sameOrder(aid, bid)) try o.order(try listName(a, field, t.id), aid);
    }
    var it = bm.iterator();
    while (it.next()) |e| if (!am.contains(e.key_ptr.*)) try diffEntity(a, o, kind, e.key_ptr.*, null, null);
}

/// Ops that turn the document state `before` into `after` (both already valid Projects).
pub fn diff(gpa: Allocator, before: *const P.Project, after: *const P.Project, o: *Ops) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const pb = try fieldsOf(a, P.Project, before, project_skip, null);
    const pa = try fieldsOf(a, P.Project, after, project_skip, null);
    for (pb, pa) |x, y| if (!x.val.eql(y.val)) try o.set("project", y.key, y.val);

    var bt: std.AutoHashMapUnmanaged(Id, *const P.Track) = .empty;
    for (before.tracks.items) |*t| try bt.put(a, t.id, t);
    for (after.tracks.items) |*t| {
        const fa = try fieldsOf(a, P.Track, t, track_skip, null);
        const fb = if (bt.get(t.id)) |b| try fieldsOf(a, P.Track, b, track_skip, null) else null;
        try diffEntity(a, o, .track, t.id, fb, fa);
    }
    for (before.tracks.items) |*t| if (after.trackIndex(t.id) == null) try diffEntity(a, o, .track, t.id, null, null);
    const ta = try idsOf(a, P.Track, after.tracks.items);
    if (!sameOrder(ta, try idsOf(a, P.Track, before.tracks.items))) try o.order("order:tracks", ta);

    try childDiff(a, o, P.Clip, "clips", .clip, before, after);
    try childDiff(a, o, P.Device, "devices", .device, before, after);
    try childDiff(a, o, P.Lane, "lanes", .lane, before, after);
}

/// Every project-level field, for seeding a fresh document.
pub fn projectFields(gpa: Allocator, p: *const P.Project, o: *Ops) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (try fieldsOf(arena.allocator(), P.Project, p, project_skip, null)) |f| try o.set("project", f.key, f.val);
}

/// Media entity ops. `key` = BLAKE3 hex, or "id<n>" when the file could not be hashed.
pub fn mediaOps(gpa: Allocator, m: *const P.Media, key: []const u8, size: u64, o: *Ops) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try o.set("idx:media", key, .{ .boolean = true });
    const name = try std.fmt.allocPrint(a, "media:{s}", .{key});
    for (try fieldsOf(a, P.Media, m, &.{}, null)) |f| try o.set(name, f.key, f.val);
    try o.set(name, "size", .{ .int = @bitCast(size) });
}

// ---------------------------------------------------------------- drag overlay

/// Apply the `S` ops of a drag preview to `p` (values only; parent/order keys are ignored).
pub fn overlay(gpa: Allocator, p: *P.Project, ops: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Reader = .{ .b = ops };
    while (!r.done()) switch (try r.byte()) {
        'S' => {
            const map = try r.str();
            const key = try r.str();
            const v = try r.value();
            var one: Lookup = .empty;
            try one.put(a, key, v);
            if (std.mem.eql(u8, map, "project")) {
                decode(P.Project, p, "", project_skip, &one);
                continue;
            }
            const colon = std.mem.indexOfScalar(u8, map, ':') orelse continue;
            const kind = std.meta.stringToEnum(Kind, map[0..colon]) orelse continue;
            const id = std.fmt.parseInt(Id, map[colon + 1 ..], 10) catch continue;
            switch (kind) {
                .track => if (p.findTrack(id)) |t| decode(P.Track, t, "", track_skip, &one),
                .clip => if (p.findClip(id)) |l| decode(P.Clip, &p.tracks.items[l.track].clips.items[l.clip], "", entity_skip, &one),
                .device => if (p.findDevice(id)) |l| decode(P.Device, &p.tracks.items[l.track].devices.items[l.device], "", entity_skip, &one),
                .lane => if (p.findLane(id)) |l| decode(P.Lane, &p.tracks.items[l.track].lanes.items[l.lane], "", entity_skip, &one),
                .media => {},
            }
        },
        'O' => {
            _ = try r.str();
            const n = try r.int(u32);
            for (0..n) |_| _ = try r.str();
        },
        else => return error.Corrupt,
    };
}

// ---------------------------------------------------------------- canonical form

fn canonFields(a: Allocator, out: *std.ArrayList(u8), tag: []const u8, id: Id, fields: []const Field) !void {
    try out.print(a, "{s} {d}\n", .{ tag, id });
    for (fields) |f| {
        try out.print(a, "  {s}=", .{f.key});
        switch (f.val) {
            .nul => try out.appendSlice(a, "null"),
            .boolean => |b| try out.appendSlice(a, if (b) "true" else "false"),
            .int => |i| try out.print(a, "{d}", .{i}),
            .float => |x| try out.print(a, "f{x}", .{@as(u64, @bitCast(x))}),
            .str => |s| try out.print(a, "\"{s}\"", .{s}),
            .bytes => |s| for (s) |c| try out.print(a, "{x:0>2}", .{c}),
        }
        try out.append(a, '\n');
    }
}

/// Everything in the Project except `next_id` and `revision` (per-peer counters), as text.
pub fn canonical(gpa: Allocator, p: *const P.Project) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try canonFields(a, &out, "project", 0, try fieldsOf(a, P.Project, p, project_skip, null));
    for (p.media.items) |*m| try canonFields(a, &out, "media", m.id, try fieldsOf(a, P.Media, m, &.{}, null));
    for (p.tracks.items) |*t| {
        try canonFields(a, &out, "track", t.id, try fieldsOf(a, P.Track, t, track_skip, null));
        for (t.clips.items) |*c| try canonFields(a, &out, " clip", c.id, try fieldsOf(a, P.Clip, c, entity_skip, null));
        for (t.devices.items) |*d| try canonFields(a, &out, " device", d.id, try fieldsOf(a, P.Device, d, entity_skip, null));
        for (t.lanes.items) |*l| try canonFields(a, &out, " lane", l.id, try fieldsOf(a, P.Lane, l, entity_skip, null));
    }
    return gpa.dupe(u8, out.items);
}
