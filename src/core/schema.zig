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
const core = @import("root.zig");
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

pub const Kind = enum { track, clip, device, lane, media, auto_lane, auto_point, modulator, route, warp_marker, blob, midi_clip, note, source, playlist, gain_point, scene, tune_note, zone, pad, transient, locator, block, fx_clip };
const n_kinds = @typeInfo(Kind).@"enum".fields.len;

pub const project_skip: []const []const u8 = &.{ "tracks", "media", "sources", "scenes", "locators", "next_id", "revision", "compat" };
pub const track_skip: []const []const u8 = &.{ "id", "clips", "devices", "lanes", "auto_lanes", "auto_points", "modulators", "routes", "midi_clips", "notes", "warp_markers", "playlists", "gain_points", "tune_notes", "zones", "pads", "transients", "blocks", "fx_clips" };
pub const entity_skip: []const []const u8 = &.{"id"};

fn inList(comptime list: []const []const u8, comptime name: []const u8) bool {
    @setEvalBranchQuota(10_000);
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
    if (F == P.ParamAddr) {
        // one atomic value: owner and param never merge from two different writes
        const buf = try a.alloc(u8, 12);
        std.mem.writeInt(u64, buf[0..8], p.owner, .little);
        std.mem.writeInt(u32, buf[8..12], p.param, .little);
        return out.append(a, .{ .key = key, .val = .{ .bytes = buf } });
    }
    if (F == P.SpecimenSlot) {
        // D142: one fixed-size value per slot (used flag, then the params), so a recall never
        // half-merges and the collab rules can check its length
        const buf = try a.alloc(u8, slot_bytes);
        std.mem.writeInt(u32, buf[0..4], @intFromBool(p.used), .little);
        for (p.fx, 0..) |x, i| std.mem.writeInt(u32, buf[4 + i * 4 ..][0..4], @bitCast(if (p.used) x else 0), .little);
        return out.append(a, .{ .key = key, .val = .{ .bytes = buf } });
    }
    if (F == P.ExprCurve) {
        // MIDI depth: one immutable value per curve (n, then 8 × (t u16, v u16)), like shape.pts
        const buf = try a.alloc(u8, curve_bytes);
        @memset(buf, 0);
        buf[0] = @min(p.n, P.max_curve_points);
        for (p.pts, 0..) |pt, i| {
            std.mem.writeInt(u16, buf[1 + i * 4 ..][0..2], pt.t, .little);
            std.mem.writeInt(u16, buf[3 + i * 4 ..][0..2], pt.v, .little);
        }
        return out.append(a, .{ .key = key, .val = .{ .bytes = buf } });
    }
    if (F == P.Shape) {
        try encode(a, P.Shape, p, key ++ ".", &.{ "n", "points" }, out);
        const n = @min(p.n, P.max_shape_points);
        const buf = try a.alloc(u8, @as(usize, n) * 12);
        for (p.points[0..n], 0..) |pt, i| {
            std.mem.writeInt(u32, buf[i * 12 ..][0..4], @bitCast(pt.x), .little);
            std.mem.writeInt(u32, buf[i * 12 + 4 ..][0..4], @bitCast(pt.y), .little);
            std.mem.writeInt(u32, buf[i * 12 + 8 ..][0..4], @bitCast(pt.bend), .little);
        }
        try out.append(a, .{ .key = key ++ ".pts", .val = .{ .bytes = buf } });
        // D198: segment types and tangents beside the points (older builds check `pts` as it is).
        // Empty = all plain; n × 5 bytes otherwise; ignored when the point count does not match.
        var plain = true;
        for (p.points[0..n]) |pt| plain = plain and pt.seg == .curve and pt.tan == P.curves.auto_tan;
        const seg = try a.alloc(u8, if (plain) 0 else @as(usize, n) * 5);
        if (!plain) for (p.points[0..n], 0..) |pt, i| {
            seg[i * 5] = @intCast(@intFromEnum(pt.seg));
            std.mem.writeInt(u32, seg[i * 5 + 1 ..][0..4], @bitCast(pt.tan), .little);
        };
        return out.append(a, .{ .key = key ++ ".seg", .val = .{ .bytes = seg } });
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
            @setEvalBranchQuota(20_000); // M5 FX: `fx` is 32 per-param LWW keys (fx0 … fx31)
            // the rest of a Synth Station's params: `fieldsOf`
            const own = comptime if (isDeviceFx(F, key)) P.fx.common_params else arr.len;
            inline for (0..own) |i| try encodeOne(a, arr.child, &p[i], key ++ std.fmt.comptimePrint("{d}", .{i}), out);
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

const curve_bytes = 1 + P.max_curve_points * 4;

const slot_bytes = 4 + P.fx.common_params * 4;

/// D194: `Device.fx` keys past the common ones (`fx128` …), only written for the Synth Station.
const station_keys: [P.station.n][]const u8 = blk: {
    @setEvalBranchQuota(200_000);
    var k: [P.station.n][]const u8 = undefined;
    for (&k, 0..) |*x, i| x.* = std.fmt.comptimePrint("fx{d}", .{i});
    break :blk k;
};
fn isDeviceFx(comptime F: type, comptime key: []const u8) bool {
    return F == [P.fx.max_params]f32 and std.mem.eql(u8, key, "fx");
}
const slot_bytes_64 = 4 + 64 * 4;

fn decodeOne(comptime F: type, p: *F, comptime key: []const u8, get: *const Lookup) void {
    if (F == P.SpecimenSlot) {
        if (get.get(key)) |v| if (v == .bytes) {
            // D164: slots saved with 64 params (before routes) load too; the rest stay 0
            if ((v.bytes.len == slot_bytes or v.bytes.len == slot_bytes_64) and std.mem.readInt(u32, v.bytes[0..4], .little) != 0) {
                var sl: P.SpecimenSlot = .{ .used = true };
                const n_saved = (v.bytes.len - 4) / 4;
                for (sl.fx[0..n_saved], 0..) |*x, i| {
                    const f: f32 = @bitCast(std.mem.readInt(u32, v.bytes[4 + i * 4 ..][0..4], .little));
                    x.* = if (std.math.isFinite(f)) f else 0;
                }
                p.* = sl;
            } else p.* = .{};
        };
        return;
    }
    if (F == P.ExprCurve) {
        if (get.get(key)) |v| if (v == .bytes and v.bytes.len == curve_bytes) {
            var c: P.ExprCurve = .{ .n = @min(v.bytes[0], P.max_curve_points) };
            var last: u16 = 0;
            for (&c.pts, 0..) |*pt, i| {
                const t = std.mem.readInt(u16, v.bytes[1 + i * 4 ..][0..2], .little);
                pt.* = .{ .t = if (i < c.n) @max(last, t) else t, .v = std.mem.readInt(u16, v.bytes[3 + i * 4 ..][0..2], .little) };
                if (i < c.n) last = pt.t;
            }
            p.* = c;
        };
        return;
    }
    if (F == P.ParamAddr) {
        if (get.get(key)) |v| if (v == .bytes and v.bytes.len == 12) {
            p.* = .{ .owner = std.mem.readInt(u64, v.bytes[0..8], .little), .param = std.mem.readInt(u32, v.bytes[8..12], .little) };
        };
        return;
    }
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
            // points without their types beside them (`overlay`): the types stay
            const keep = n == p.n and get.get(key ++ ".seg") == null;
            p.n = @intCast(n);
            for (0..n) |i| p.points[i] = .{
                .seg = if (keep) p.points[i].seg else .curve,
                .tan = if (keep) p.points[i].tan else P.curves.auto_tan,
                .x = @bitCast(std.mem.readInt(u32, v.bytes[i * 12 ..][0..4], .little)),
                .y = @bitCast(std.mem.readInt(u32, v.bytes[i * 12 + 4 ..][0..4], .little)),
                .bend = @bitCast(std.mem.readInt(u32, v.bytes[i * 12 + 8 ..][0..4], .little)),
            };
        };
        if (get.get(key ++ ".seg")) |v| if (v == .bytes) {
            const typed = v.bytes.len == @as(usize, p.n) * 5;
            if (typed or v.bytes.len == 0) for (p.points[0..p.n], 0..) |*q, i| {
                q.seg = if (typed) std.enums.fromInt(P.curves.Seg, v.bytes[i * 5]) orelse .curve else .curve;
                const tan: f32 = if (typed) @bitCast(std.mem.readInt(u32, v.bytes[i * 5 + 1 ..][0..4], .little)) else P.curves.auto_tan;
                q.tan = if (tan >= -1 and tan <= 1) tan else P.curves.auto_tan;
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
            @setEvalBranchQuota(20_000);
            if (comptime isDeviceFx(F, key)) {
                // absent for every other kind (they stay 0) and for params newer than the document. A whole
                // device names its kind, which spares the others these lookups on every sync; an
                // overlay (undo) holds just the changed keys, so there every key is looked for
                const other = if (get.get("kind")) |v| v == .str and !std.mem.eql(u8, v.str, "station") else false;
                if (!other) for (station_keys[P.fx.common_params..], P.fx.common_params..) |k, i| if (get.get(k)) |v| {
                    if (v == .float and std.math.isFinite(v.float)) p[i] = @floatCast(v.float);
                };
            }
            const own = comptime if (isDeviceFx(F, key)) P.fx.common_params else arr.len;
            inline for (0..own) |i| decodeOne(arr.child, &p[i], key ++ std.fmt.comptimePrint("{d}", .{i}), get);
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
        .float => if (v == .float and std.math.isFinite(v.float)) {
            p.* = @floatCast(v.float);
        },
        .@"enum" => if (v == .str) {
            if (std.meta.stringToEnum(F, v.str)) |e| p.* = e else unknown.hit(v.str);
        },
        .optional => |o| switch (v) {
            .nul => p.* = null,
            .str => if (@typeInfo(o.child) == .@"enum") {
                if (std.meta.stringToEnum(o.child, v.str)) |e| p.* = e else unknown.hit(v.str);
            },
            else => {},
        },
        else => {},
    }
}

/// R32: enum values `decode` did not know since the last `reset` (a newer 3DAW's device kind,
/// warp mode, …). The field keeps its default; `materialize` turns the entity into a
/// placeholder. Per thread, so concurrent materializes never mix.
pub const unknown = struct {
    threadlocal var hits: u32 = 0;
    threadlocal var first: [48]u8 = undefined;
    threadlocal var first_len: usize = 0;

    pub fn reset() void {
        hits = 0;
        first_len = 0;
    }
    fn hit(s: []const u8) void {
        if (hits == 0) {
            first_len = @min(s.len, first.len);
            @memcpy(first[0..first_len], s[0..first_len]);
        }
        hits += 1;
    }
    pub fn count() u32 {
        return hits;
    }
    /// The first unknown value (valid until the next `reset`).
    pub fn what() []const u8 {
        return first[0..first_len];
    }
};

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
/// D200: an entity whose kind this build does not know (`"<kind>:<id>"`), preserved into project.json.
pub const ExtraEntity = struct { name: []const u8, f: Lookup };

/// Parsed `c3d_dump`. All slices point into `bytes` or the arena.
pub const Dump = struct {
    arena: std.heap.ArenaAllocator,
    project: Lookup = .empty,
    ents: [n_kinds]std.ArrayList(Entity) = @splat(.empty),
    extra_ents: std.ArrayList(ExtraEntity) = .empty,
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
                    // a kind this build does not know stays in the document AND in project.json (D200)
                    if (std.meta.stringToEnum(Kind, name[0..colon])) |kind| {
                        try d.ents[@intFromEnum(kind)].append(a, .{ .key = name[colon + 1 ..], .f = m });
                    } else {
                        try d.extra_ents.append(a, .{ .name = name, .f = m });
                    }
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
/// A hashed blob (plugin state): file `plugins/<key hex>.bin`, key = first 16 bytes of the hash.
pub const BlobInfo = struct { key: [16]u8, hash: [32]u8, size: u64 };
/// An automation lane hidden because another lane on the same parameter has a smaller id
/// (concurrent adds). Its points are shown on `winner`.
pub const HiddenLane = struct { id: Id, winner: Id };

/// Side tables a materialize produces besides the Project.
pub const Side = struct {
    media: std.ArrayList(MediaInfo) = .empty,
    blobs: std.ArrayList(BlobInfo) = .empty,
    hidden_lanes: std.ArrayList(HiddenLane) = .empty,
    /// R32: this build's document keys; with it, `materialize` also keeps every key it does not
    /// know in `Project.compat.flat` (so a save never drops a newer build's fields).
    known: ?*const Known = null,

    pub fn deinit(x: *Side, gpa: Allocator) void {
        x.media.deinit(gpa);
        x.blobs.deinit(gpa);
        x.hidden_lanes.deinit(gpa);
    }
};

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
pub fn materialize(gpa: Allocator, d: *const Dump, side: ?*Side) !P.Project {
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
        if (side) |sd| {
            var h: [32]u8 = undefined;
            const has = e.key.len == 64 and (std.fmt.hexToBytes(&h, e.key) catch null) != null;
            const size: u64 = if (e.f.get("size")) |v| (if (v == .int) @bitCast(v.int) else 0) else 0;
            try sd.media.append(gpa, .{ .id = m.id, .hash = if (has) h else null, .size = size });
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
            // fades longer than the clip (after a trim, locally or concurrently) are kept as is,
            // exactly like core.Project.apply's trim_clip; the engine clamps at render time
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
    try materializeInst(gpa, a, d, &p); // before M3: lanes may aim at drum pad params
    try materializeM3(gpa, a, d, &p, &tracks, side);
    try materializeM4(gpa, a, d, &p, &tracks);
    try materializeScenes(gpa, a, d, &p);
    try materializeLocators(gpa, d, &p);
    try materializeLinks(gpa, a, d, &p, &tracks);
    try scanCompat(gpa, d, &p, if (side) |sd| sd.known else null);
    if (side) |sd| for (d.ents[@intFromEnum(Kind.blob)].items) |*e| {
        if (!alive(&e.f) or e.key.len != 32) continue;
        var key: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(&key, e.key) catch continue;
        const hv = e.f.get("hash") orelse continue;
        if (hv != .bytes or hv.bytes.len != 32) continue;
        const size: u64 = if (e.f.get("size")) |v| (if (v == .int) @bitCast(v.int) else 0) else 0;
        try sd.blobs.append(gpa, .{ .key = key, .hash = hv.bytes[0..32].*, .size = size });
    };
    return p;
}

/// M4 MIDI: clips grouped by track; notes follow their clip (a note whose clip was removed
/// concurrently dies with it, like core's remove_midi_clip cascade).
fn materializeM4(gpa: Allocator, a: Allocator, d: *const Dump, p: *P.Project, tracks: anytype) !void {
    const Group = std.AutoHashMapUnmanaged(Id, std.ArrayList(Id));
    const Child = struct { f: *const Lookup, track: Id };
    var clips: std.AutoHashMapUnmanaged(Id, Child) = .empty;
    var clip_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.midi_clip)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const t = getId(&e.f, "track");
        if (!tracks.contains(t)) continue;
        try clips.put(a, id, .{ .f = &e.f, .track = t });
        const g = try clip_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }
    for (p.tracks.items) |*tr| {
        const tid = tr.id;
        const co = try ordered(a, d.lists.get(try listName(a, "midi_clips", tid)), if (clip_g.get(tid)) |g| g.items else &.{});
        try tr.midi_clips.ensureTotalCapacity(gpa, co.len);
        for (co) |id| {
            var c: P.MidiClip = .{ .id = id, .start = 0, .length = 1 };
            decode(P.MidiClip, &c, "", entity_skip, clips.get(id).?.f);
            tr.midi_clips.appendAssumeCapacity(c);
        }
    }
}

/// D117 locators: every live entity, sorted by tick (then id, so peers agree).
fn materializeLocators(gpa: Allocator, d: *const Dump, p: *P.Project) !void {
    for (d.ents[@intFromEnum(Kind.locator)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        var x: P.Locator = .{ .id = id, .tick = 0 };
        decode(P.Locator, &x, "", entity_skip, &e.f);
        if (x.tick < 0) continue;
        try p.locators.insert(gpa, p.locatorSlot(x.tick, id), x);
    }
}

/// Session view (D75): scene rows in their movable order. Runs before `materializeLinks`, whose
/// lane check keeps clips sitting in a scene's slot.
fn materializeScenes(gpa: Allocator, a: Allocator, d: *const Dump, p: *P.Project) !void {
    var fs: std.AutoHashMapUnmanaged(Id, *const Lookup) = .empty;
    var ids: std.ArrayList(Id) = .empty;
    for (d.ents[@intFromEnum(Kind.scene)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        try fs.put(a, id, &e.f);
        try ids.append(a, id);
    }
    const order = try ordered(a, d.lists.get("order:scenes"), ids.items);
    const n = @min(order.len, P.session.max_scenes);
    try p.scenes.ensureTotalCapacity(gpa, n);
    for (order[0..n]) |id| {
        var x: P.session.Scene = .{ .id = id };
        decode(P.session.Scene, &x, "", entity_skip, fs.get(id).?);
        p.scenes.appendAssumeCapacity(x);
    }
}

/// Linked clips + playlists (D69, A54): the source pool, playlists per track, and the content
/// entities keyed by a clip content key (notes, warp markers, gain points). Content lives on its
/// key's home track (`core.project.homeTrack`: the instance with the smallest id) and dies when
/// no clip carries its key any more, exactly like core's commands; `normalizeLinks` then
/// mirrors each audio source onto its instances, so concurrent edits of shared fields through
/// different instances converge on the source's value.
fn materializeLinks(gpa: Allocator, a: Allocator, d: *const Dump, p: *P.Project, tracks: anytype) !void {
    for (d.ents[@intFromEnum(Kind.source)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        var s: P.ClipSource = .{ .id = id };
        decode(P.ClipSource, &s, "", entity_skip, &e.f);
        try p.sources.append(gpa, s);
    }
    std.mem.sort(P.ClipSource, p.sources.items, {}, struct {
        fn f(_: void, x: P.ClipSource, y: P.ClipSource) bool {
            return x.id < y.id;
        }
    }.f);

    const Group = std.AutoHashMapUnmanaged(Id, std.ArrayList(Id));
    var pls: std.AutoHashMapUnmanaged(Id, *const Lookup) = .empty;
    var pl_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.playlist)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const t = getId(&e.f, "track");
        if (!tracks.contains(t)) continue;
        try pls.put(a, id, &e.f);
        const g = try pl_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }

    // content key -> home track id
    const Home = struct { id: Id, track: Id };
    var homes: std.AutoHashMapUnmanaged(Id, Home) = .empty;
    for (p.tracks.items) |*t| {
        for (t.clips.items) |c| {
            const g = try homes.getOrPut(a, P.contentKey(c.link, c.id));
            if (!g.found_existing or c.id < g.value_ptr.id) g.value_ptr.* = .{ .id = c.id, .track = t.id };
        }
        for (t.midi_clips.items) |c| {
            const g = try homes.getOrPut(a, P.contentKey(c.link, c.id));
            if (!g.found_existing or c.id < g.value_ptr.id) g.value_ptr.* = .{ .id = c.id, .track = t.id };
        }
    }
    const Content = struct { f: *const Lookup };
    var items: [5]std.AutoHashMapUnmanaged(Id, Content) = @splat(.empty);
    var groups: [5]Group = @splat(.empty);
    // Tune graph notes live on their device's track
    for (d.ents[@intFromEnum(Kind.tune_note)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const dl = p.findDevice(getId(&e.f, "device")) orelse continue;
        try items[3].put(a, id, .{ .f = &e.f });
        const g = try groups[3].getOrPutValue(a, p.tracks.items[dl.track].id, .empty);
        try g.value_ptr.append(a, id);
    }
    inline for (.{ Kind.note, Kind.warp_marker, Kind.gain_point, Kind.transient }, 0..) |kind, k_| {
        const k = if (k_ == 3) 4 else k_; // slot 3 is the tune notes
        for (d.ents[@intFromEnum(kind)].items) |*e| {
            if (!alive(&e.f)) continue;
            const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
            const h = homes.get(getId(&e.f, "clip")) orelse continue;
            try items[k].put(a, id, .{ .f = &e.f });
            const g = try groups[k].getOrPutValue(a, h.track, .empty);
            try g.value_ptr.append(a, id);
        }
    }

    for (p.tracks.items) |*tr| {
        const tid = tr.id;
        const po = try ordered(a, d.lists.get(try listName(a, "playlists", tid)), if (pl_g.get(tid)) |g| g.items else &.{});
        try tr.playlists.ensureTotalCapacity(gpa, po.len);
        for (po) |id| {
            var x: P.Playlist = .{ .id = id };
            decode(P.Playlist, &x, "", entity_skip, pls.get(id).?);
            tr.playlists.appendAssumeCapacity(x);
        }
        const no = try ordered(a, d.lists.get(try listName(a, "notes", tid)), if (groups[0].get(tid)) |g| g.items else &.{});
        try tr.notes.ensureTotalCapacity(gpa, no.len);
        for (no) |id| {
            var n: P.Note = .{ .id = id, .clip = P.none, .tick = 0, .length = 1 };
            decode(P.Note, &n, "", entity_skip, items[0].get(id).?.f);
            tr.notes.appendAssumeCapacity(n);
        }
        const wo = try ordered(a, d.lists.get(try listName(a, "warp_markers", tid)), if (groups[1].get(tid)) |g| g.items else &.{});
        try tr.warp_markers.ensureTotalCapacity(gpa, wo.len);
        for (wo) |id| {
            var m: P.WarpMarker = .{ .id = id, .clip = P.none, .frame = 0, .tick = 0 };
            decode(P.WarpMarker, &m, "", entity_skip, items[1].get(id).?.f);
            tr.warp_markers.appendAssumeCapacity(m);
        }
        const go = try ordered(a, d.lists.get(try listName(a, "gain_points", tid)), if (groups[2].get(tid)) |g| g.items else &.{});
        try tr.gain_points.ensureTotalCapacity(gpa, go.len);
        for (go) |id| {
            var x: P.GainPoint = .{ .id = id, .clip = P.none, .frame = 0, .db = 0 };
            decode(P.GainPoint, &x, "", entity_skip, items[2].get(id).?.f);
            tr.gain_points.appendAssumeCapacity(x);
        }
        const tro = try ordered(a, d.lists.get(try listName(a, "transients", tid)), if (groups[4].get(tid)) |g| g.items else &.{});
        try tr.transients.ensureTotalCapacity(gpa, tro.len);
        for (tro) |id| {
            var x: P.Transient = .{ .id = id, .clip = P.none, .frame = 0 };
            decode(P.Transient, &x, "", entity_skip, items[4].get(id).?.f);
            tr.transients.appendAssumeCapacity(x);
        }
        // Tune graph notes (D82): on their device's track
        const tno = try ordered(a, d.lists.get(try listName(a, "tune_notes", tid)), if (groups[3].get(tid)) |g| g.items else &.{});
        try tr.tune_notes.ensureTotalCapacity(gpa, tno.len);
        for (tno) |id| {
            var x: P.TuneNote = .{ .id = id, .device = P.none, .clip = P.none, .start = 0, .end = 1, .centre = 60 };
            decode(P.TuneNote, &x, "", entity_skip, items[3].get(id).?.f);
            tr.tune_notes.appendAssumeCapacity(x);
        }
        // a clip whose lane (playlist or scene) was removed concurrently plays in the main playlist
        for (tr.clips.items) |*c| if (c.lane != P.none and !hasPlaylist(tr, c.lane) and !P.session.isScene(p, c.lane)) {
            c.lane = P.none;
        };
        for (tr.midi_clips.items) |*c| if (c.lane != P.none and !hasPlaylist(tr, c.lane) and !P.session.isScene(p, c.lane)) {
            c.lane = P.none;
        };
    }
    try P.normalizeLinks(p, gpa);
}

/// Native instruments: zones and pads live on their device's track and die with the device; a
/// zone of a removed pad (or of a sampler that became another kind) is dropped too.
fn materializeInst(gpa: Allocator, a: Allocator, d: *const Dump, p: *P.Project) !void {
    const Group = std.AutoHashMapUnmanaged(Id, std.ArrayList(Id));
    var items: [2]std.AutoHashMapUnmanaged(Id, *const Lookup) = @splat(.empty);
    var groups: [2]Group = @splat(.empty);
    inline for (.{ Kind.pad, Kind.zone }, 0..) |kind, k| {
        for (d.ents[@intFromEnum(kind)].items) |*e| {
            if (!alive(&e.f)) continue;
            const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
            const dev = getId(&e.f, "device");
            const loc = p.findDevice(dev) orelse continue;
            const tid = p.tracks.items[loc.track].id;
            if (getId(&e.f, "track") != tid) continue;
            try items[k].put(a, id, &e.f);
            const g = try groups[k].getOrPutValue(a, tid, .empty);
            try g.value_ptr.append(a, id);
        }
    }
    for (p.tracks.items) |*tr| {
        const po = try ordered(a, d.lists.get(try listName(a, "pads", tr.id)), if (groups[0].get(tr.id)) |g| g.items else &.{});
        try tr.pads.ensureTotalCapacity(gpa, po.len);
        for (po) |id| {
            var x: P.Pad = .{ .id = id };
            decode(P.Pad, &x, "", entity_skip, items[0].get(id).?);
            const dk = tr.devices.items[for (tr.devices.items, 0..) |dv, i| {
                if (dv.id == x.device) break i;
            } else unreachable].kind;
            if (dk != .drums) continue;
            var dup = false; // two peers adding a pad at once may pick the same index: keep the first
            for (tr.pads.items) |o| dup = dup or (o.device == x.device and o.index == x.index);
            if (dup) continue;
            for (&x.p, P.fx.pad_specs) |*v, sp| v.* = P.fx.clampReal(sp, v.*);
            tr.pads.appendAssumeCapacity(x);
        }
        const zo = try ordered(a, d.lists.get(try listName(a, "zones", tr.id)), if (groups[1].get(tr.id)) |g| g.items else &.{});
        try tr.zones.ensureTotalCapacity(gpa, zo.len);
        for (zo) |id| {
            var x: P.Zone = .{ .id = id };
            decode(P.Zone, &x, "", entity_skip, items[1].get(id).?);
            const dk = for (tr.devices.items) |dv| {
                if (dv.id == x.device) break dv.kind;
            } else unreachable;
            if (dk == .drums) {
                var ok = false;
                for (tr.pads.items) |o| ok = ok or (o.device == x.device and o.index == x.pad);
                if (!ok) continue;
            } else if (dk != .sampler or x.pad != P.no_pad) continue;
            tr.zones.appendAssumeCapacity(x);
        }
    }
}

fn hasPlaylist(t: *const P.Track, id: Id) bool {
    for (t.playlists.items) |x| if (x.id == id) return true;
    return false;
}

fn addrKey(a: P.ParamAddr) u128 {
    return (@as(u128, a.owner) << 32) | a.param;
}

/// Automation lanes, points, modulators and routes (M3). Runs after every track has its devices so
/// targets can be checked: a lane or route aimed at a parameter that no longer exists (its device
/// or track was removed concurrently) is purged here, exactly like core's purge cascade.
fn materializeM3(gpa: Allocator, a: Allocator, d: *const Dump, p: *P.Project, tracks: anytype, side: ?*Side) !void {
    const Child = struct { f: *const Lookup, track: Id };
    const Group = std.AutoHashMapUnmanaged(Id, std.ArrayList(Id));

    // automation lanes: one visible lane per parameter (smallest id wins)
    var cands: std.ArrayList(Id) = .empty;
    var cand_f: std.AutoHashMapUnmanaged(Id, *const Lookup) = .empty;
    for (d.ents[@intFromEnum(Kind.auto_lane)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        if (!tracks.contains(getId(&e.f, "track"))) continue;
        try cands.append(a, id);
        try cand_f.put(a, id, &e.f);
    }
    std.mem.sort(Id, cands.items, {}, lessId);
    var alanes: std.AutoHashMapUnmanaged(Id, Child) = .empty;
    var alane_g: Group = .empty;
    var winner_of: std.AutoHashMapUnmanaged(u128, Id) = .empty;
    var hidden: std.AutoHashMapUnmanaged(Id, Id) = .empty;
    for (cands.items) |id| {
        const f = cand_f.get(id).?;
        var l: P.AutoLane = .{ .id = id, .addr = .{ .owner = P.none, .param = 0 } };
        decode(P.AutoLane, &l, "", entity_skip, f);
        if (!p.paramExists(l.addr)) continue;
        const w = try winner_of.getOrPut(a, addrKey(l.addr));
        if (w.found_existing) {
            try hidden.put(a, id, w.value_ptr.*);
            if (side) |sd| try sd.hidden_lanes.append(gpa, .{ .id = id, .winner = w.value_ptr.* });
            continue;
        }
        w.value_ptr.* = id;
        const t = getId(f, "track");
        try alanes.put(a, id, .{ .f = f, .track = t });
        const g = try alane_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }

    // points follow their lane (or the lane that won over it)
    const PointChild = struct { f: *const Lookup, track: Id, lane: Id };
    var points: std.AutoHashMapUnmanaged(Id, PointChild) = .empty;
    var point_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.auto_point)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        var lane = getId(&e.f, "lane");
        if (!alanes.contains(lane)) lane = hidden.get(lane) orelse continue;
        const t = alanes.get(lane).?.track;
        try points.put(a, id, .{ .f = &e.f, .track = t, .lane = lane });
        const g = try point_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }

    var mods: std.AutoHashMapUnmanaged(Id, Child) = .empty;
    var mod_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.modulator)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const t = getId(&e.f, "track");
        if (!tracks.contains(t)) continue;
        try mods.put(a, id, .{ .f = &e.f, .track = t });
        const g = try mod_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }

    var routes: std.AutoHashMapUnmanaged(Id, Child) = .empty;
    var route_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.route)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const m = mods.get(getId(&e.f, "modulator")) orelse continue;
        var r: P.Route = .{ .id = id, .modulator = P.none, .addr = .{ .owner = P.none, .param = 0 } };
        decode(P.Route, &r, "", entity_skip, &e.f);
        if (!p.paramExists(r.addr)) continue;
        try routes.put(a, id, .{ .f = &e.f, .track = m.track });
        const g = try route_g.getOrPutValue(a, m.track, .empty);
        try g.value_ptr.append(a, id);
    }

    for (p.tracks.items) |*tr| {
        const tid = tr.id;
        const lo = try ordered(a, d.lists.get(try listName(a, "auto_lanes", tid)), if (alane_g.get(tid)) |g| g.items else &.{});
        try tr.auto_lanes.ensureTotalCapacity(gpa, lo.len);
        for (lo) |id| {
            var l: P.AutoLane = .{ .id = id, .addr = .{ .owner = P.none, .param = 0 } };
            decode(P.AutoLane, &l, "", entity_skip, alanes.get(id).?.f);
            tr.auto_lanes.appendAssumeCapacity(l);
        }
        const po = try ordered(a, d.lists.get(try listName(a, "auto_points", tid)), if (point_g.get(tid)) |g| g.items else &.{});
        try tr.auto_points.ensureTotalCapacity(gpa, po.len);
        for (po) |id| {
            const pc = points.get(id).?;
            var pt: P.AutoPoint = .{ .id = id, .lane = P.none, .tick = 0, .value = 0 };
            decode(P.AutoPoint, &pt, "", entity_skip, pc.f);
            pt.lane = pc.lane;
            tr.auto_points.appendAssumeCapacity(pt);
        }
        const mo = try ordered(a, d.lists.get(try listName(a, "modulators", tid)), if (mod_g.get(tid)) |g| g.items else &.{});
        try tr.modulators.ensureTotalCapacity(gpa, mo.len);
        for (mo) |id| {
            var m: P.Modulator = .{ .id = id, .kind = .lfo };
            decode(P.Modulator, &m, "", entity_skip, mods.get(id).?.f);
            tr.modulators.appendAssumeCapacity(m);
        }
        const ro = try ordered(a, d.lists.get(try listName(a, "routes", tid)), if (route_g.get(tid)) |g| g.items else &.{});
        try tr.routes.ensureTotalCapacity(gpa, ro.len);
        for (ro) |id| {
            var r: P.Route = .{ .id = id, .modulator = P.none, .addr = .{ .owner = P.none, .param = 0 } };
            decode(P.Route, &r, "", entity_skip, routes.get(id).?.f);
            tr.routes.appendAssumeCapacity(r);
        }
    }

    // D192: a block follows its lane, shaper device or automation lane (or the automation lane
    // that won over it) and dies with it, exactly like core's `blocks.normalize`
    var blocks: std.AutoHashMapUnmanaged(Id, PointChild) = .empty;
    var block_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.block)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        var lane = getId(&e.f, "lane");
        if (hidden.get(lane)) |w| lane = w;
        const o = P.blocks.ownerOf(p, lane) orelse continue;
        const t = p.tracks.items[o.track].id;
        try blocks.put(a, id, .{ .f = &e.f, .track = t, .lane = lane });
        const g = try block_g.getOrPutValue(a, t, .empty);
        try g.value_ptr.append(a, id);
    }
    for (p.tracks.items) |*tr| {
        const bo = try ordered(a, d.lists.get(try listName(a, "blocks", tr.id)), if (block_g.get(tr.id)) |g| g.items else &.{});
        try tr.blocks.ensureTotalCapacity(gpa, bo.len);
        for (bo) |id| {
            const bc = blocks.get(id).?;
            var b: P.Block = .{ .id = id, .lane = P.none, .start = 0, .length = P.blocks.min_len, .loop = P.blocks.min_len };
            decode(P.Block, &b, "", entity_skip, bc.f);
            b.lane = bc.lane;
            tr.blocks.appendAssumeCapacity(b);
        }
    }
    // D201: timeline Effect Regions live on their Effect Layer track
    var fx_clips: std.AutoHashMapUnmanaged(Id, *const Lookup) = .empty;
    var fx_g: Group = .empty;
    for (d.ents[@intFromEnum(Kind.fx_clip)].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        const tid = getId(&e.f, "track");
        if (!tracks.contains(tid)) continue;
        try fx_clips.put(a, id, &e.f);
        const g = try fx_g.getOrPutValue(a, tid, .empty);
        try g.value_ptr.append(a, id);
    }
    for (p.tracks.items) |*tr| {
        const fo = try ordered(a, d.lists.get(try listName(a, "fx_clips", tr.id)), if (fx_g.get(tr.id)) |g| g.items else &.{});
        try tr.fx_clips.ensureTotalCapacity(gpa, fo.len);
        for (fo) |id| {
            var fc: P.FxClip = .{ .id = id };
            decode(P.FxClip, &fc, "", entity_skip, fx_clips.get(id).?);
            tr.fx_clips.appendAssumeCapacity(fc);
        }
    }
}

// ---------------------------------------------------------------- Project pair -> ops

fn entityName(a: Allocator, kind: Kind, id: Id) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}:{d}", .{ @tagName(kind), id });
}

fn idKey(a: Allocator, id: Id) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{id});
}

/// Write the difference of one entity. `before == null`: created; `after == null`: removed.
/// `all`: write every field even where unchanged (a clip leaving or joining a link group: while
/// linked, its stored shared fields may be stale, the source being mirrored over them).
fn diffEntity(a: Allocator, o: *Ops, kind: Kind, id: Id, before: ?[]const Field, after: ?[]const Field) !void {
    return diffEntityAll(a, o, kind, id, before, after, false);
}

fn diffEntityAll(a: Allocator, o: *Ops, kind: Kind, id: Id, before: ?[]const Field, after: ?[]const Field, all: bool) !void {
    const name = try entityName(a, kind, id);
    const aft = after orelse return o.set(name, "del", .{ .boolean = true });
    if (before) |bef| {
        std.debug.assert(bef.len == aft.len);
        for (bef, aft) |x, y| if (all or !x.val.eql(y.val)) try o.set(name, y.key, y.val);
    } else {
        try o.set(try std.fmt.allocPrint(a, "idx:{s}", .{@tagName(kind)}), try idKey(a, id), .{ .boolean = true });
        // a source id is a content key: a group dissolved earlier (tombstoned) can form again
        if (kind == .source) try o.set(name, "del", .{ .boolean = false });
        for (aft) |f| try o.set(name, f.key, f.val);
    }
}

fn fieldsOf(a: Allocator, comptime T: type, v: *const T, comptime skip: []const []const u8, parent: ?Id) ![]const Field {
    var f: Fields = .empty;
    if (parent) |t| try f.append(a, .{ .key = "track", .val = .{ .int = @bitCast(t) } });
    try encode(a, T, v, "", skip, &f);
    if (T == P.Device and v.kind == .station) for (station_keys[P.fx.common_params..], v.fx[P.fx.common_params..P.station.n]) |k, x|
        try f.append(a, .{ .key = k, .val = .{ .float = x } });
    return f.items;
}

fn sameOrder(a: Allocator, after: []const Id, before: []const Id) !bool {
    // compare `before` filtered to the members of `after`
    var members: std.AutoHashMapUnmanaged(Id, void) = .empty;
    try members.ensureTotalCapacity(a, @intCast(after.len));
    for (after) |x| members.putAssumeCapacity(x, {});
    var i: usize = 0;
    for (before) |b| {
        if (!members.contains(b)) continue;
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
            const relinked = if (comptime @hasField(T, "link")) (if (bm.get(x.id)) |l| l.v.link != x.link else false) else false;
            try diffEntityAll(a, o, kind, x.id, fb, fa, relinked);
        }
        const aid = try idsOf(a, T, @field(t, field).items);
        const bid: []const Id = if (before.trackIndex(t.id)) |bi| try idsOf(a, T, @field(before.tracks.items[bi], field).items) else &.{};
        if (!try sameOrder(a, aid, bid)) try o.order(try listName(a, field, t.id), aid);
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
    if (!try sameOrder(a, ta, try idsOf(a, P.Track, before.tracks.items))) try o.order("order:tracks", ta);

    try childDiff(a, o, P.Clip, "clips", .clip, before, after);
    try childDiff(a, o, P.Device, "devices", .device, before, after);
    try childDiff(a, o, P.Lane, "lanes", .lane, before, after);
    try childDiff(a, o, P.AutoLane, "auto_lanes", .auto_lane, before, after);
    try childDiff(a, o, P.Block, "blocks", .block, before, after);
    try childDiff(a, o, P.FxClip, "fx_clips", .fx_clip, before, after);
    try childDiff(a, o, P.AutoPoint, "auto_points", .auto_point, before, after);
    try childDiff(a, o, P.Modulator, "modulators", .modulator, before, after);
    try childDiff(a, o, P.Route, "routes", .route, before, after);
    try childDiff(a, o, P.MidiClip, "midi_clips", .midi_clip, before, after);
    try childDiff(a, o, P.Note, "notes", .note, before, after);
    try childDiff(a, o, P.WarpMarker, "warp_markers", .warp_marker, before, after);
    // ---- Linked clips + playlists
    try childDiff(a, o, P.Playlist, "playlists", .playlist, before, after);
    try childDiff(a, o, P.GainPoint, "gain_points", .gain_point, before, after);
    try childDiff(a, o, P.Transient, "transients", .transient, before, after);
    try childDiff(a, o, P.Zone, "zones", .zone, before, after);
    try childDiff(a, o, P.Pad, "pads", .pad, before, after);
    try childDiff(a, o, P.TuneNote, "tune_notes", .tune_note, before, after);
    var bs: std.AutoHashMapUnmanaged(Id, *const P.ClipSource) = .empty;
    for (before.sources.items) |*x| try bs.put(a, x.id, x);
    for (after.sources.items) |*x| {
        const fb = if (bs.get(x.id)) |b| try fieldsOf(a, P.ClipSource, b, entity_skip, null) else null;
        try diffEntity(a, o, .source, x.id, fb, try fieldsOf(a, P.ClipSource, x, entity_skip, null));
    }
    for (before.sources.items) |x| if (P.findSource(after, x.id) == null) try diffEntity(a, o, .source, x.id, null, null);
    // ---- Session view (D75)
    for (after.scenes.items) |*x| {
        const fb = if (P.session.sceneIndex(before, x.id)) |i| try fieldsOf(a, P.session.Scene, &before.scenes.items[i], entity_skip, null) else null;
        try diffEntity(a, o, .scene, x.id, fb, try fieldsOf(a, P.session.Scene, x, entity_skip, null));
    }
    for (before.scenes.items) |x| if (P.session.sceneIndex(after, x.id) == null) try diffEntity(a, o, .scene, x.id, null, null);
    const sa = try idsOf(a, P.session.Scene, after.scenes.items);
    if (!try sameOrder(a, sa, try idsOf(a, P.session.Scene, before.scenes.items))) try o.order("order:scenes", sa);
    // ---- D117 locators (kept sorted by tick: no order list)
    for (after.locators.items) |*x| {
        const fb = if (before.locatorIndex(x.id)) |i| try fieldsOf(a, P.Locator, &before.locators.items[i], entity_skip, null) else null;
        try diffEntity(a, o, .locator, x.id, fb, try fieldsOf(a, P.Locator, x, entity_skip, null));
    }
    for (before.locators.items) |x| if (after.locatorIndex(x.id) == null) try diffEntity(a, o, .locator, x.id, null, null);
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
    // a curve's segment types come after its points: they need the new point count
    for ([_]bool{ false, true }) |types| try overlayPass(a, p, ops, types);
}

fn overlayPass(a: Allocator, p: *P.Project, ops: []const u8, types: bool) !void {
    var r: Reader = .{ .b = ops };
    while (!r.done()) switch (try r.byte()) {
        'S' => {
            const map = try r.str();
            const key = try r.str();
            const v = try r.value();
            if (std.mem.endsWith(u8, key, "shape.seg") != types) continue;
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
                .auto_lane => if (p.findAutoLane(id)) |l| decode(P.AutoLane, &p.tracks.items[l.track].auto_lanes.items[l.index], "", entity_skip, &one),
                .auto_point => if (p.findAutoPoint(id)) |l| decode(P.AutoPoint, &p.tracks.items[l.track].auto_points.items[l.index], "", entity_skip, &one),
                .modulator => if (p.findModulator(id)) |l| decode(P.Modulator, &p.tracks.items[l.track].modulators.items[l.index], "", entity_skip, &one),
                .route => if (p.findRoute(id)) |l| decode(P.Route, &p.tracks.items[l.track].routes.items[l.index], "", entity_skip, &one),
                .midi_clip => if (P.findMidiClip(p, id)) |l| decode(P.MidiClip, &p.tracks.items[l.track].midi_clips.items[l.index], "", entity_skip, &one),
                .note => if (P.findNote(p, id)) |l| decode(P.Note, &p.tracks.items[l.track].notes.items[l.index], "", entity_skip, &one),
                .warp_marker => if (P.findWarpMarker(p, id)) |l| decode(P.WarpMarker, &p.tracks.items[l.track].warp_markers.items[l.index], "", entity_skip, &one),
                .playlist => if (P.findPlaylist(p, id)) |l| decode(P.Playlist, &p.tracks.items[l.track].playlists.items[l.index], "", entity_skip, &one),
                .gain_point => if (P.findGainPoint(p, id)) |l| decode(P.GainPoint, &p.tracks.items[l.track].gain_points.items[l.index], "", entity_skip, &one),
                .transient => if (P.findTransient(p, id)) |l| decode(P.Transient, &p.tracks.items[l.track].transients.items[l.index], "", entity_skip, &one),
                .tune_note => if (P.findTuneNote(p, id)) |l| decode(P.TuneNote, &p.tracks.items[l.track].tune_notes.items[l.index], "", entity_skip, &one),
                .block => if (P.blocks.find(p, id)) |l| decode(P.Block, &p.tracks.items[l.track].blocks.items[l.index], "", entity_skip, &one),
                .fx_clip => if (P.fx_layer.find(p, id)) |l| decode(P.FxClip, &p.tracks.items[l.track].fx_clips.items[l.clip], "", entity_skip, &one),
                .source => if (P.findSource(p, id)) |i| decode(P.ClipSource, &p.sources.items[i], "", entity_skip, &one),
                .scene => if (P.session.sceneIndex(p, id)) |i| decode(P.session.Scene, &p.scenes.items[i], "", entity_skip, &one),
                .locator => if (p.locatorIndex(id)) |i| decode(P.Locator, &p.locators.items[i], "", entity_skip, &one),
                .zone => if (P.findZone(p, id)) |l| decode(P.Zone, &p.tracks.items[l.track].zones.items[l.index], "", entity_skip, &one),
                .pad => if (P.findPad(p, id)) |l| decode(P.Pad, &p.tracks.items[l.track].pads.items[l.index], "", entity_skip, &one),
                .media, .blob => {},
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
    {
        const ss = try a.dupe(P.ClipSource, p.sources.items);
        std.mem.sort(P.ClipSource, ss, {}, struct {
            fn f(_: void, x: P.ClipSource, y: P.ClipSource) bool {
                return x.id < y.id;
            }
        }.f);
        for (ss) |*x| try canonFields(a, &out, "source", x.id, try fieldsOf(a, P.ClipSource, x, entity_skip, null));
    }
    for (p.scenes.items) |*x| try canonFields(a, &out, "scene", x.id, try fieldsOf(a, P.session.Scene, x, entity_skip, null));
    for (p.locators.items) |*x| try canonFields(a, &out, "locator", x.id, try fieldsOf(a, P.Locator, x, entity_skip, null));
    for (p.tracks.items) |*t| {
        try canonFields(a, &out, "track", t.id, try fieldsOf(a, P.Track, t, track_skip, null));
        for (t.clips.items) |*c| try canonFields(a, &out, " clip", c.id, try fieldsOf(a, P.Clip, c, entity_skip, null));
        for (t.devices.items) |*d| try canonFields(a, &out, " device", d.id, try fieldsOf(a, P.Device, d, entity_skip, null));
        for (t.lanes.items) |*l| try canonFields(a, &out, " lane", l.id, try fieldsOf(a, P.Lane, l, entity_skip, null));
        for (t.auto_lanes.items) |*l| try canonFields(a, &out, " auto_lane", l.id, try fieldsOf(a, P.AutoLane, l, entity_skip, null));
        for (t.auto_points.items) |*x| try canonFields(a, &out, " auto_point", x.id, try fieldsOf(a, P.AutoPoint, x, entity_skip, null));
        for (t.modulators.items) |*m| try canonFields(a, &out, " modulator", m.id, try fieldsOf(a, P.Modulator, m, entity_skip, null));
        for (t.routes.items) |*r| try canonFields(a, &out, " route", r.id, try fieldsOf(a, P.Route, r, entity_skip, null));
        for (t.midi_clips.items) |*c| try canonFields(a, &out, " midi_clip", c.id, try fieldsOf(a, P.MidiClip, c, entity_skip, null));
        for (t.notes.items) |*x| try canonFields(a, &out, " note", x.id, try fieldsOf(a, P.Note, x, entity_skip, null));
        for (t.warp_markers.items) |*x| try canonFields(a, &out, " warp_marker", x.id, try fieldsOf(a, P.WarpMarker, x, entity_skip, null));
        for (t.playlists.items) |*x| try canonFields(a, &out, " playlist", x.id, try fieldsOf(a, P.Playlist, x, entity_skip, null));
        for (t.gain_points.items) |*x| try canonFields(a, &out, " gain_point", x.id, try fieldsOf(a, P.GainPoint, x, entity_skip, null));
        for (t.zones.items) |*x| try canonFields(a, &out, " zone", x.id, try fieldsOf(a, P.Zone, x, entity_skip, null));
        for (t.pads.items) |*x| try canonFields(a, &out, " pad", x.id, try fieldsOf(a, P.Pad, x, entity_skip, null));
        for (t.tune_notes.items) |*x| try canonFields(a, &out, " tune_note", x.id, try fieldsOf(a, P.TuneNote, x, entity_skip, null));
        for (t.transients.items) |*x| try canonFields(a, &out, " transient", x.id, try fieldsOf(a, P.Transient, x, entity_skip, null));
        for (t.blocks.items) |*x| try canonFields(a, &out, " block", x.id, try fieldsOf(a, P.Block, x, entity_skip, null));
        for (t.fx_clips.items) |*x| try canonFields(a, &out, " fx_clip", x.id, try fieldsOf(a, P.FxClip, x, entity_skip, null));
    }
    return gpa.dupe(u8, out.items);
}

// ---------------------------------------------------------------- R32: what a newer build wrote

/// The document keys this build reads and writes, per kind (patterns, digit runs as `#`), from
/// the same reflection as `rules`. Build once per session (`init`), then read-only.
pub const Known = struct {
    arena: std.heap.ArenaAllocator,
    set: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(gpa: Allocator) !Known {
        var k: Known = .{ .arena = .init(gpa) };
        errdefer k.arena.deinit();
        const a = k.arena.allocator();
        const blob = try rules(gpa);
        defer gpa.free(blob);
        var r: Reader = .{ .b = blob };
        const nk = try r.int(u32);
        for (0..nk) |_| {
            const kind = try r.str();
            try k.set.put(a, try std.fmt.allocPrint(a, "{s}\x1fdel", .{kind}), {});
            const n = try r.int(u32);
            for (0..n) |_| {
                const key = try r.str();
                try k.set.put(a, try std.fmt.allocPrint(a, "{s}\x1f{s}", .{ kind, key }), {});
                switch (try r.byte()) { // skip the payload (`rules` wire format)
                    1, 7, 8, 10 => {},
                    2 => _ = try r.take(16),
                    3 => _ = try r.take(17),
                    4, 6 => {
                        _ = try r.byte();
                        const m = try r.int(u32);
                        for (0..m) |_| _ = try r.str();
                    },
                    5, 9 => _ = try r.take(4),
                    else => return error.Corrupt,
                }
            }
        }
        return k;
    }

    pub fn deinit(k: *Known) void {
        k.arena.deinit();
    }

    pub fn knows(k: *const Known, kind: []const u8, key: []const u8) bool {
        var buf: [160]u8 = undefined;
        if (kind.len + 1 + key.len > buf.len) return false;
        @memcpy(buf[0..kind.len], kind);
        buf[kind.len] = 0x1f;
        var n = kind.len + 1;
        var in_digits = false;
        for (key) |ch| {
            if (std.ascii.isDigit(ch)) {
                if (!in_digits) {
                    buf[n] = '#';
                    n += 1;
                }
                in_digits = true;
            } else {
                buf[n] = ch;
                n += 1;
                in_digits = false;
            }
        }
        return k.set.contains(buf[0..n]);
    }
};

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// Flat document fields as one JSON object (sorted keys; bytes as `{"$b": base64}`), keeping
/// only keys `known` does not know for `kind` when given. Null when nothing is kept.
pub fn flatJson(a: Allocator, f: *const Lookup, known: ?*const Known, kind: []const u8) Allocator.Error!?[]const u8 {
    return flatJsonW(a, f, known, kind) catch |e| switch (e) {
        error.WriteFailed => error.OutOfMemory,
        else => |x| x,
    };
}

fn flatJsonW(a: Allocator, f: *const Lookup, known: ?*const Known, kind: []const u8) !?[]const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    var it = f.iterator();
    while (it.next()) |e| {
        if (known) |k| if (k.knows(kind, e.key_ptr.*)) continue;
        try keys.append(a, e.key_ptr.*);
    }
    if (keys.items.len == 0) return null;
    std.mem.sort([]const u8, keys.items, {}, lessStr);
    var out: std.Io.Writer.Allocating = .init(a);
    var w: std.json.Stringify = .{ .writer = &out.writer };
    try w.beginObject();
    for (keys.items) |key| {
        try w.objectField(key);
        switch (f.get(key).?) {
            .nul => try w.write(null),
            .boolean => |b| try w.write(b),
            .int => |i| try w.write(i),
            .float => |x| if (std.math.isFinite(x)) try w.write(x) else try w.write(null),
            .str => |s| try w.write(s),
            .bytes => |b| {
                const enc = std.base64.standard.Encoder;
                const buf = try a.alloc(u8, enc.calcSize(b.len));
                try w.beginObject();
                try w.objectField("$b");
                try w.write(enc.encode(buf, b));
                try w.endObject();
            },
        }
    }
    try w.endObject();
    return out.written();
}

/// The inverse of `flatJson` (unreadable values are skipped).
pub fn flatFromJson(a: Allocator, obj: std.json.ObjectMap) !Lookup {
    var m: Lookup = .empty;
    var it = obj.iterator();
    while (it.next()) |e| {
        const v: Value = switch (e.value_ptr.*) {
            .null => .nul,
            .bool => |b| .{ .boolean = b },
            .integer => |i| .{ .int = i },
            .float => |x| .{ .float = x },
            .number_string => |s| if (std.fmt.parseInt(i64, s, 10)) |i| Value{ .int = i } else |_| Value{ .float = std.fmt.parseFloat(f64, s) catch continue },
            .string => |s| .{ .str = s },
            .object => |o| blk: {
                const b = o.get("$b") orelse continue;
                if (b != .string) continue;
                const dec = std.base64.standard.Decoder;
                const n = dec.calcSizeForSlice(b.string) catch continue;
                const buf = try a.alloc(u8, n);
                dec.decode(buf, b.string) catch continue;
                break :blk .{ .bytes = buf };
            },
            else => continue,
        };
        try m.put(a, e.key_ptr.*, v);
    }
    return m;
}

/// The kinds that can be a "needs a newer 3DAW" placeholder, with how they decode.
pub const placeholder_kinds = .{
    .{ Kind.track, P.Track, track_skip },
    .{ Kind.clip, P.Clip, entity_skip },
    .{ Kind.device, P.Device, entity_skip },
    .{ Kind.midi_clip, P.MidiClip, entity_skip },
};

/// After a rebuild: entities holding a value this build does not know become placeholders, and
/// (with `known`) every unknown key is kept, so nothing a newer build wrote is lost on save.
fn scanCompat(gpa: Allocator, d: *const Dump, p: *P.Project, known: ?*const Known) !void {
    var c: ?*P.Compat = null;
    errdefer if (c) |x| x.release();
    inline for (placeholder_kinds) |spec| for (d.ents[@intFromEnum(spec[0])].items) |*e| {
        if (!alive(&e.f)) continue;
        const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
        unknown.reset();
        var tmp = std.mem.zeroInit(spec[1], .{});
        decode(spec[1], &tmp, "", spec[2], &e.f);
        if (unknown.count() == 0) continue;
        if (c == null) c = try P.Compat.create(gpa);
        const ca = c.?.alloc();
        try c.?.foreign.put(ca, id, try ca.dupe(u8, unknown.what()));
        if (try flatJson(ca, &e.f, null, "")) |j| try c.?.flat.put(ca, id, j);
    };
    unknown.reset();
    if (known) |k| {
        var pscratch: std.heap.ArenaAllocator = .init(gpa);
        defer pscratch.deinit();
        if (try flatJson(pscratch.allocator(), &d.project, k, "project")) |j| {
            if (c == null) c = try P.Compat.create(gpa);
            try c.?.flat.put(c.?.alloc(), P.none, try c.?.alloc().dupe(u8, j));
        }
        inline for (std.meta.fields(Kind)) |kf| for (d.ents[kf.value].items) |*e| {
            if (!alive(&e.f)) continue;
            const id = std.fmt.parseInt(Id, e.key, 10) catch continue;
            if (c) |cc| if (cc.foreign.contains(id)) continue;
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            if (try flatJson(scratch.allocator(), &e.f, k, kf.name)) |j| {
                if (c == null) c = try P.Compat.create(gpa);
                try c.?.flat.put(c.?.alloc(), id, try c.?.alloc().dupe(u8, j));
            }
        };
    }
    // D200: preserve unknown entity kinds dumped by libcollab so Save never drops them.
    for (d.extra_ents.items) |*e| {
        if (!alive(&e.f)) continue;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        if (try flatJson(scratch.allocator(), &e.f, null, "")) |j| {
            if (c == null) c = try P.Compat.create(gpa);
            const ca = c.?.alloc();
            try c.?.extra_ents.put(ca, try ca.dupe(u8, e.name), try ca.dupe(u8, j));
        }
    }
    p.compat = c;
}

// ---------------------------------------------------------------- validation rules for libcollab

/// One rule per (kind, key pattern), derived from the core types by reflection (types, enum
/// names, integer widths) plus the value limits `core.Project.apply` enforces (`limit` below).
/// Sent to libcollab with `c3d_set_rules`; remote ops that break a rule are rejected (validate.rs).
const RuleWriter = struct {
    buf: std.ArrayList(u8) = .empty,
    a: Allocator,
    count_at: usize = 0,
    count: u32 = 0,

    fn raw(w: *RuleWriter, bytes: []const u8) !void {
        try w.buf.appendSlice(w.a, bytes);
    }
    fn int(w: *RuleWriter, comptime T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        try w.raw(&b);
    }
    fn str(w: *RuleWriter, s: []const u8) !void {
        try w.int(u32, @intCast(s.len));
        try w.raw(s);
    }
    fn begin(w: *RuleWriter, kind: []const u8) !void {
        try w.str(kind);
        w.count_at = w.buf.items.len;
        w.count = 0;
        try w.int(u32, 0);
    }
    fn end(w: *RuleWriter) void {
        std.mem.writeInt(u32, w.buf.items[w.count_at..][0..4], w.count, .little);
    }
    fn key(w: *RuleWriter, k: []const u8, tag: u8) !void {
        try w.str(k);
        try w.raw(&.{tag});
        w.count += 1;
    }
    fn intRule(w: *RuleWriter, k: []const u8, lo: i64, hi: i64) !void {
        try w.key(k, 2);
        try w.int(i64, lo);
        try w.int(i64, hi);
    }
    fn floatRule(w: *RuleWriter, k: []const u8, lo: f64, hi: f64, flags: u8) !void {
        try w.key(k, 3);
        try w.int(u64, @bitCast(lo));
        try w.int(u64, @bitCast(hi));
        try w.raw(&.{flags});
    }
    fn refRule(w: *RuleWriter, k: []const u8, zero: bool, kinds: []const []const u8) !void {
        try w.key(k, 6);
        try w.raw(&.{@intFromBool(zero)});
        try w.int(u32, @intCast(kinds.len));
        for (kinds) |x| try w.str(x);
    }
};

const Limit = union(enum) { float: struct { f64, f64, u8 }, int: struct { i64, i64 }, ref: struct { bool, []const []const u8 } };
const max_i64 = std.math.maxInt(i64);
const shape_limits = .{
    .{ "shape.free_hz", Limit{ .float = .{ 0, 200, 1 } } },
    .{ "shape.depth", Limit{ .float = .{ 0, 1, 0 } } },
    .{ "shape.phase", Limit{ .float = .{ 0, 1, 2 } } },
};

/// Value limits from core.Project.apply (and reference fields), per kind and key pattern.
fn limit(comptime kind: []const u8, comptime k: []const u8) ?Limit {
    const table = .{
        .{ "project", "tempo_bpm", Limit{ .float = .{ 20, 999, 0 } } },
        .{ "project", "sample_rate", Limit{ .float = .{ 0, 1e6, 1 } } },
        .{ "project", "beats_per_bar", Limit{ .int = .{ 1, 255 } } },
        .{ "project", "crossfader", Limit{ .float = .{ -1, 1, 0 } } }, // Live's crossfader (docs/live-gaps.md)
        .{ "track", "gain_db", Limit{ .float = .{ -150, 24, 0 } } },
        .{ "track", "pan", Limit{ .float = .{ -1, 1, 0 } } },
        .{ "track", "width", Limit{ .float = .{ 0, 2, 0 } } }, // D155
        .{ "track", "midi_in_channel", Limit{ .int = .{ 0, 16 } } }, // M5 MIDI
        // M4 mixer
        .{ "track", "parent", Limit{ .ref = .{ true, &.{"track"} } } },
        .{ "track", "sends#.target", Limit{ .ref = .{ true, &.{"track"} } } },
        .{ "track", "sends#.gain_db", Limit{ .float = .{ -150, 24, 0 } } },
        .{ "clip", "gain_db", Limit{ .float = .{ -150, 24, 0 } } },
        .{ "clip", "length", Limit{ .int = .{ 1, max_i64 } } },
        .{ "clip", "fade_in", Limit{ .int = .{ 0, max_i64 } } },
        .{ "clip", "fade_out", Limit{ .int = .{ 0, max_i64 } } },
        .{ "clip", "media", Limit{ .ref = .{ false, &.{"media_id"} } } },
        .{ "clip", "warp.transpose", Limit{ .int = .{ -48, 48 } } },
        .{ "clip", "warp.detune", Limit{ .float = .{ -50, 50, 0 } } },
        .{ "clip", "warp.transient_env", Limit{ .float = .{ 0, 100, 0 } } },
        .{ "warp_marker", "clip", Limit{ .ref = .{ false, &.{ "clip", "source" } } } },
        // ---- Linked clips + playlists
        .{ "clip", "link", Limit{ .ref = .{ true, &.{ "clip", "source" } } } },
        .{ "clip", "lane", Limit{ .ref = .{ true, &.{ "playlist", "scene" } } } },
        .{ "midi_clip", "link", Limit{ .ref = .{ true, &.{ "midi_clip", "source" } } } },
        .{ "midi_clip", "lane", Limit{ .ref = .{ true, &.{ "playlist", "scene" } } } },
        .{ "source", "media", Limit{ .ref = .{ true, &.{"media_id"} } } },
        .{ "source", "gain_db", Limit{ .float = .{ -150, 24, 0 } } },
        .{ "source", "fade_in", Limit{ .int = .{ 0, max_i64 } } },
        .{ "source", "fade_out", Limit{ .int = .{ 0, max_i64 } } },
        .{ "source", "warp.transpose", Limit{ .int = .{ -48, 48 } } },
        .{ "source", "warp.detune", Limit{ .float = .{ -50, 50, 0 } } },
        .{ "source", "warp.transient_env", Limit{ .float = .{ 0, 100, 0 } } },
        .{ "playlist", "rating", Limit{ .int = .{ 0, 5 } } },
        .{ "gain_point", "clip", Limit{ .ref = .{ false, &.{ "clip", "source" } } } },
        .{ "gain_point", "db", Limit{ .float = .{ -144, 36, 0 } } },
        .{ "transient", "clip", Limit{ .ref = .{ false, &.{ "clip", "source" } } } },
        .{ "transient", "frame", Limit{ .int = .{ 0, max_i64 } } },
        // ---- Native instruments
        .{ "zone", "device", Limit{ .ref = .{ false, &.{"device"} } } },
        .{ "zone", "media", Limit{ .ref = .{ false, &.{"media_id"} } } },
        .{ "zone", "root", Limit{ .int = .{ 0, 127 } } },
        .{ "zone", "lo_key", Limit{ .int = .{ 0, 127 } } },
        .{ "zone", "hi_key", Limit{ .int = .{ 0, 127 } } },
        .{ "zone", "lo_vel", Limit{ .int = .{ 0, 127 } } },
        .{ "zone", "hi_vel", Limit{ .int = .{ 0, 127 } } },
        .{ "zone", "gain_db", Limit{ .float = .{ -96, 24, 0 } } },
        .{ "zone", "tune", Limit{ .float = .{ -1200, 1200, 0 } } },
        .{ "pad", "device", Limit{ .ref = .{ false, &.{"device"} } } },
        .{ "pad", "note", Limit{ .int = .{ 0, 127 } } },
        .{ "pad", "choke", Limit{ .int = .{ 0, 16 } } },
        .{ "pad", "index", Limit{ .int = .{ 0, 127 } } },
        .{ "tune_note", "device", Limit{ .ref = .{ false, &.{"device"} } } },
        .{ "tune_note", "clip", Limit{ .ref = .{ false, &.{"clip"} } } },
        .{ "tune_note", "centre", Limit{ .float = .{ 0, 127, 0 } } },
        .{ "tune_note", "target", Limit{ .float = .{ -1, 127, 0 } } },
        .{ "tune_note", "amount", Limit{ .float = .{ 0, 1, 0 } } },
        .{ "tune_note", "speed_ms", Limit{ .float = .{ -1, 400, 0 } } },
        .{ "tune_note", "keep", Limit{ .float = .{ -1, 1, 0 } } },
        .{ "device", "eq#.freq_hz", Limit{ .float = .{ 10, 30_000, 0 } } },
        .{ "device", "eq#.gain_db", Limit{ .float = .{ -30, 30, 0 } } },
        .{ "device", "eq#.q", Limit{ .float = .{ 0.01, 40, 1 } } },
        .{ "device", "eq#.slope_db", Limit{ .int = .{ 6, 96 } } },
        // M5 FX: per-kind ranges are enforced by core (`fx.clampReal`) on edit and on load
        .{ "device", "sidechain", Limit{ .ref = .{ true, &.{"track"} } } },
        .{ "lane", "clip", Limit{ .ref = .{ true, &.{"clip"} } } },
        // D192 tool blocks
        .{ "block", "lane", Limit{ .ref = .{ false, &.{ "lane", "device", "auto_lane" } } } },
        .{ "block", "length", Limit{ .int = .{ 1, max_i64 } } },
        .{ "block", "loop", Limit{ .int = .{ 1, max_i64 } } },
        .{ "block", "offset", Limit{ .int = .{ 0, max_i64 } } },
        // D201 Effect Layer regions
        .{ "fx_clip", "start", Limit{ .int = .{ 0, max_i64 } } },
        .{ "fx_clip", "length", Limit{ .int = .{ 1, max_i64 } } },
        .{ "fx_clip", "fade_in", Limit{ .int = .{ 0, max_i64 } } },
        .{ "fx_clip", "fade_out", Limit{ .int = .{ 0, max_i64 } } },
        .{ "fx_clip", "mix", Limit{ .float = .{ 0, 1, 0 } } },
        .{ "fx_clip", "link", Limit{ .ref = .{ true, &.{ "fx_clip", "source" } } } },
        .{ "auto_point", "lane", Limit{ .ref = .{ false, &.{"auto_lane"} } } },
        .{ "auto_point", "tick", Limit{ .int = .{ 0, max_i64 } } },
        .{ "auto_point", "value", Limit{ .float = .{ 0, 1, 0 } } },
        .{ "auto_point", "bend", Limit{ .float = .{ -1, 1, 0 } } },
        .{ "modulator", "value", Limit{ .float = .{ 0, 1, 0 } } },
        .{ "modulator", "smooth_ms", Limit{ .float = .{ 0, 5000, 0 } } },
        .{ "modulator", "source", Limit{ .ref = .{ true, &.{"track"} } } },
        .{ "route", "modulator", Limit{ .ref = .{ false, &.{"modulator"} } } },
        .{ "route", "depth", Limit{ .float = .{ -1, 1, 0 } } },
        .{ "media", "sample_rate", Limit{ .float = .{ 0, 1e6, 1 } } },
        .{ "midi_clip", "start", Limit{ .int = .{ 0, max_i64 } } },
        .{ "midi_clip", "length", Limit{ .int = .{ 1, max_i64 } } },
        .{ "midi_clip", "offset", Limit{ .int = .{ 0, max_i64 } } },
        .{ "note", "clip", Limit{ .ref = .{ false, &.{ "midi_clip", "source" } } } },
        .{ "note", "tick", Limit{ .int = .{ 0, max_i64 } } },
        .{ "note", "length", Limit{ .int = .{ 1, max_i64 } } },
        .{ "note", "key", Limit{ .int = .{ 0, 127 } } },
        .{ "note", "velocity", Limit{ .float = .{ 0, 1, 1 } } },
        .{ "note", "bend", Limit{ .float = .{ -48, 48, 0 } } },
        .{ "note", "pressure", Limit{ .float = .{ 0, 1, 0 } } },
        .{ "note", "timbre", Limit{ .float = .{ 0, 1, 0 } } },
        .{ "note", "pan", Limit{ .float = .{ -1, 1, 0 } } },
        .{ "note", "release", Limit{ .float = .{ 0, 1, 0 } } },
        .{ "note", "chance", Limit{ .float = .{ 0, 1, 0 } } },
        .{ "note", "vel_range", Limit{ .float = .{ -1, 1, 0 } } },
    };
    inline for (table) |e| if (comptime std.mem.eql(u8, e[0], kind) and std.mem.eql(u8, e[1], k)) return e[2];
    inline for (shape_limits) |e| if (comptime std.mem.eql(u8, e[0], k)) return e[1];
    return null;
}

fn ruleFields(w: *RuleWriter, comptime kind: []const u8, comptime T: type, comptime prefix: []const u8, comptime skip: []const []const u8) !void {
    inline for (std.meta.fields(T)) |f| {
        if (comptime inList(skip, f.name)) continue;
        try ruleOne(w, kind, f.type, prefix ++ f.name);
    }
}

fn ruleOne(w: *RuleWriter, comptime kind: []const u8, comptime F: type, comptime k: []const u8) !void {
    if (comptime limit(kind, k)) |l| switch (l) {
        .float => |x| return w.floatRule(k, x[0], x[1], x[2]),
        .int => |x| return w.intRule(k, x[0], x[1]),
        .ref => |x| return w.refRule(k, x[0], x[1]),
    };
    if (F == P.Name) {
        try w.key(k, 5);
        return w.int(u32, @sizeOf(@FieldType(P.Name, "buf")));
    }
    if (F == P.ParamAddr) return w.key(k, 8);
    if (F == P.SpecimenSlot) {
        try w.key(k, 9);
        return w.int(u32, slot_bytes);
    }
    if (F == P.ExprCurve) {
        try w.key(k, 9);
        return w.int(u32, curve_bytes);
    }
    if (F == P.Shape) {
        try ruleFields(w, kind, P.Shape, k ++ ".", &.{ "n", "points" });
        try w.key(k ++ ".pts", 7);
        return w.key(k ++ ".seg", 10);
    }
    switch (@typeInfo(F)) {
        .bool => try w.key(k, 1),
        .int => |i| {
            if (i.bits == 64) return w.intRule(k, if (i.signedness == .signed) std.math.minInt(i64) else 0, max_i64);
            try w.intRule(k, std.math.minInt(F), std.math.maxInt(F));
        },
        .float => try w.floatRule(k, -std.math.floatMax(f64), std.math.floatMax(f64), 0),
        .@"enum", .optional => {
            const E = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
            try w.key(k, 4);
            try w.raw(&.{@intFromBool(@typeInfo(F) == .optional)});
            const names = comptime std.meta.fieldNames(E);
            try w.int(u32, names.len);
            inline for (names) |n| try w.str(n);
        },
        .@"struct" => try ruleFields(w, kind, F, k ++ ".", &.{}),
        .array => |arr| try ruleOne(w, kind, arr.child, k ++ "#"),
        else => @compileError("collab rules: unsupported field type " ++ @typeName(F)),
    }
}

/// The rules blob for `c3d_set_rules`. Caller frees.
pub fn rules(gpa: Allocator) ![]u8 {
    var w: RuleWriter = .{ .a = gpa };
    errdefer w.buf.deinit(gpa);
    try w.int(u32, n_kinds + 1);
    try w.begin("project");
    try ruleFields(&w, "project", P.Project, "", project_skip);
    w.end();
    const Spec = struct { []const u8, type, []const []const u8, bool };
    const specs = .{
        Spec{ "track", P.Track, track_skip, false },
        Spec{ "clip", P.Clip, entity_skip, true },
        Spec{ "device", P.Device, entity_skip, true },
        Spec{ "lane", P.Lane, entity_skip, true },
        Spec{ "media", P.Media, &.{}, false },
        Spec{ "auto_lane", P.AutoLane, entity_skip, true },
        Spec{ "auto_point", P.AutoPoint, entity_skip, true },
        Spec{ "modulator", P.Modulator, entity_skip, true },
        Spec{ "route", P.Route, entity_skip, true },
        Spec{ "midi_clip", P.MidiClip, entity_skip, true },
        Spec{ "note", P.Note, entity_skip, true },
        Spec{ "warp_marker", P.WarpMarker, entity_skip, true },
        Spec{ "source", P.ClipSource, entity_skip, false },
        Spec{ "playlist", P.Playlist, entity_skip, true },
        Spec{ "gain_point", P.GainPoint, entity_skip, true },
        Spec{ "tune_note", P.TuneNote, entity_skip, true },
        Spec{ "transient", P.Transient, entity_skip, true },
        Spec{ "scene", P.session.Scene, entity_skip, false },
        Spec{ "locator", P.Locator, entity_skip, false },
        Spec{ "zone", P.Zone, entity_skip, true },
        Spec{ "pad", P.Pad, entity_skip, true },
        Spec{ "block", P.Block, entity_skip, true },
        Spec{ "fx_clip", P.FxClip, entity_skip, true },
    };
    inline for (specs) |sp| {
        try w.begin(sp[0]);
        if (sp[3]) try w.refRule("track", false, &.{"track"});
        try ruleFields(&w, sp[0], sp[1], "", sp[2]);
        if (comptime std.mem.eql(u8, sp[0], "media")) try w.intRule("size", 0, max_i64);
        w.end();
    }
    try w.begin("blob");
    try w.key("hash", 9);
    try w.int(u32, 32);
    try w.intRule("size", 0, max_i64);
    w.end();
    return w.buf.toOwnedSlice(gpa);
}

/// Blob entity ops (plugin state etc.): key = first 16 bytes of the BLAKE3 hash, hex.
pub fn blobOps(gpa: Allocator, hash: *const [32]u8, size: u64, o: *Ops) !void {
    var kb: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "{x}", .{hash[0..16]}) catch unreachable;
    var nb: [40]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "blob:{s}", .{key}) catch unreachable;
    _ = gpa;
    try o.set("idx:blob", key, .{ .boolean = true });
    try o.set(name, "hash", .{ .bytes = hash });
    try o.set(name, "size", .{ .int = @bitCast(size) });
}
