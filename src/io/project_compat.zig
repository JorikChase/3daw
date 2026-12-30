//! R32 (docs/SPEC.md §9 "Compatibility"): project.json written by a newer 3DAW opens here and
//! saves back without losing what this build does not understand.
//!
//! - **Load** (`prepare`): before the typed parse, every object is checked against the JSON
//!   mirror types by reflection. Keys this build does not know, and enum values it does not know
//!   (patched to the field's default so the typed parse succeeds), are remembered in
//!   `Project.compat.json` with the whole object as read, keyed by its path (`tracks/#12/devices/#40`).
//!   An entity holding an unknown enum value becomes a placeholder (`compat.foreign`). An entity's
//!   `"loro"` object (document keys a build did not know, see below) is decoded with this build's
//!   schema (`apply`), so a newer build gets its fields back; what is still unknown stays kept.
//! - **Save** (`merge`): the written JSON gets those keys back (never a key this build knows, so a
//!   cleared optional stays cleared), a placeholder is written back as read except where it was
//!   moved, and every entity with document keys this build does not know carries them as `"loro"`.
const std = @import("std");
const core = @import("core");
const P = core.project;
const schema = core.schema;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

/// Keys a move may change on a placeholder (everything else is restored as read).
const moved_keys = [_][]const u8{ "start", "lane" };

fn isOpaque(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union" => @hasDecl(T, "jsonParse") or @hasDecl(T, "jsonStringify"),
        else => false,
    };
}

fn hasId(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "id");
}

fn hasKey(comptime T: type, key: []const u8) bool {
    inline for (std.meta.fields(T)) |f| if (std.mem.eql(u8, f.name, key)) return true;
    return false;
}

fn idOf(v: Value) ?core.Id {
    if (v != .object) return null;
    const x = v.object.get("id") orelse return null;
    return switch (x) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}

fn childPath(a: Allocator, base: []const u8, seg: []const u8) ![]const u8 {
    return if (base.len == 0) a.dupe(u8, seg) else std.fmt.allocPrint(a, "{s}/{s}", .{ base, seg });
}

fn elemSeg(a: Allocator, v: Value, i: usize) ![]const u8 {
    return if (idOf(v)) |id| std.fmt.allocPrint(a, "#{d}", .{id}) else std.fmt.allocPrint(a, "{d}", .{i});
}

// ---------------------------------------------------------------- detect

/// First unknown enum value under `v` (as type T), or null.
fn unknownEnum(comptime T: type, v: Value) ?[]const u8 {
    if (comptime isOpaque(T)) return null;
    switch (@typeInfo(T)) {
        .@"enum" => if (v == .string and std.meta.stringToEnum(T, v.string) == null) return v.string,
        .optional => |o| if (v != .null) return unknownEnum(o.child, v),
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8 and v == .array) {
            for (v.array.items) |x| if (unknownEnum(ptr.child, x)) |s| return s;
        },
        .array => |arr| if (v == .array) {
            for (v.array.items) |x| if (unknownEnum(arr.child, x)) |s| return s;
        },
        .@"struct" => if (v == .object) {
            inline for (std.meta.fields(T)) |f| {
                // child entities are their own placeholders
                if (comptime hasId(T) and isEntityList(f.type)) continue;
                if (v.object.get(f.name)) |x| if (unknownEnum(f.type, x)) |s| return s;
            }
        },
        else => {},
    }
    return null;
}

fn isEntityList(comptime F: type) bool {
    return switch (@typeInfo(F)) {
        .pointer => |ptr| ptr.size == .slice and hasId(ptr.child),
        else => false,
    };
}

/// Any key under `v` (not inside child entities) that T does not have.
fn unknownKey(comptime T: type, v: Value) bool {
    if (comptime isOpaque(T)) return false;
    switch (@typeInfo(T)) {
        .optional => |o| return v != .null and unknownKey(o.child, v),
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8 and !hasId(ptr.child) and v == .array) {
            for (v.array.items) |x| if (unknownKey(ptr.child, x)) return true;
        },
        .array => |arr| if (v == .array) {
            for (v.array.items) |x| if (unknownKey(arr.child, x)) return true;
        },
        .@"struct" => if (v == .object) {
            var it = v.object.iterator();
            while (it.next()) |e| if (!std.mem.eql(u8, e.key_ptr.*, "loro") and !std.mem.eql(u8, e.key_ptr.*, "extra_entities") and !hasKey(T, e.key_ptr.*)) return true;
            inline for (std.meta.fields(T)) |f| {
                if (comptime hasId(T) and isEntityList(f.type)) continue;
                if (v.object.get(f.name)) |x| if (unknownKey(f.type, x)) return true;
            }
        },
        else => {},
    }
    return false;
}

// ---------------------------------------------------------------- patch (load)

fn defaultTag(comptime E: type, comptime F: ?type, comptime f: ?std.builtin.Type.StructField) []const u8 {
    if (f) |ff| if (ff.defaultValue()) |d| {
        if (F) |FT| if (@typeInfo(FT) == .optional) return ""; // optional: null
        return @tagName(d);
    };
    return std.meta.fieldNames(E)[0];
}

/// Replace unknown enum values with a default this build knows (so the typed parse succeeds).
fn patch(comptime T: type, v: *Value) void {
    if (comptime isOpaque(T)) return;
    switch (@typeInfo(T)) {
        .optional => |o| if (v.* != .null) {
            if (@typeInfo(o.child) == .@"enum" and v.* == .string and std.meta.stringToEnum(o.child, v.string) == null) {
                v.* = .null;
            } else patch(o.child, v);
        },
        .@"enum" => if (v.* == .string and std.meta.stringToEnum(T, v.string) == null) {
            v.* = .{ .string = std.meta.fieldNames(T)[0] };
        },
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8 and v.* == .array) {
            for (v.array.items) |*x| patch(ptr.child, x);
        },
        .array => |arr| if (v.* == .array) {
            for (v.array.items) |*x| patch(arr.child, x);
        },
        .@"struct" => if (v.* == .object) {
            inline for (std.meta.fields(T)) |f| if (v.object.getPtr(f.name)) |x| {
                if (@typeInfo(f.type) == .@"enum" and x.* == .string and std.meta.stringToEnum(f.type, x.string) == null) {
                    x.* = .{ .string = comptime defaultTag(f.type, f.type, f) };
                } else patch(f.type, x);
            };
        },
        else => {},
    }
}

pub const Loaded = struct {
    compat: ?*P.Compat = null,
    /// Entities with a `"loro"` object: decoded after the typed project is built (`finish`).
    loro: std.ArrayList(LoroObj) = .empty,
};
pub const LoroObj = struct { id: core.Id, obj: std.json.ObjectMap };

fn ensure(gpa: Allocator, l: *Loaded) !*P.Compat {
    if (l.compat == null) l.compat = try P.Compat.create(gpa);
    return l.compat.?;
}

fn stringify(a: Allocator, v: Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}

/// The keys of `v` that T does not have, plus its own fields holding unknown enum values.
fn shallowUnknown(a: Allocator, comptime T: type, v: Value) !Value {
    var o: std.json.ObjectMap = .empty;
    var it = v.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "loro") or std.mem.eql(u8, k, "extra_entities")) continue;
        var known = false;
        var bad_enum = false;
        inline for (std.meta.fields(T)) |f| if (std.mem.eql(u8, f.name, k)) {
            known = true;
            if (!isEntityList(f.type)) bad_enum = unknownEnum(f.type, e.value_ptr.*) != null;
        };
        if (!known or bad_enum) try o.put(a, k, e.value_ptr.*);
    }
    return .{ .object = o };
}

/// Walk `v` (as type T, at `path`): remember what this build does not know, then patch it.
fn prepareAt(gpa: Allocator, scratch: Allocator, comptime Root: type, comptime T: type, v: *Value, path: []const u8, l: *Loaded) !void {
    if (comptime isOpaque(T)) return;
    switch (@typeInfo(T)) {
        .optional => |o| if (v.* != .null) try prepareAt(gpa, scratch, Root, o.child, v, path, l),
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8 and v.* == .array) {
            for (v.array.items, 0..) |*x, i| try prepareAt(gpa, scratch, Root, ptr.child, x, try childPath(scratch, path, try elemSeg(scratch, x.*, i)), l);
        },
        .@"struct" => if (v.* == .object) {
            if (comptime hasId(T) or T == Root) {
                const what = unknownEnum(T, v.*);
                const keys = unknownKey(T, v.*);
                const id = idOf(v.*) orelse P.none;
                if (what != null or keys) {
                    const c = try ensure(gpa, l);
                    const ca = c.alloc();
                    // the whole entity as read (the project: only its own unknown keys)
                    const text = if (T == Root) try stringify(ca, try shallowUnknown(scratch, T, v.*)) else try stringify(ca, v.*);
                    try c.json.put(ca, try ca.dupe(u8, path), .{ .text = text, .placeholder = what != null and T != Root });
                    if (what) |w| if (T != Root) try c.foreign.put(ca, id, try ca.dupe(u8, w));
                }
                if (v.object.get("loro")) |lv| if (lv == .object) try l.loro.append(scratch, .{ .id = id, .obj = lv.object });
                // D200: preserve unknown entity kinds saved on root under "extra_entities".
                if (T == Root) if (v.object.get("extra_entities")) |ev| if (ev == .object) {
                    const c = try ensure(gpa, l);
                    const ca = c.alloc();
                    var eit = ev.object.iterator();
                    while (eit.next()) |ee| {
                        try c.extra_ents.put(ca, try ca.dupe(u8, ee.key_ptr.*), try stringify(ca, ee.value_ptr.*));
                    }
                };
                // own fields (patched), then child entities (each its own record)
                inline for (std.meta.fields(T)) |f| if (v.object.getPtr(f.name)) |x| {
                    if (comptime isEntityList(f.type)) {
                        try prepareAt(gpa, scratch, Root, f.type, x, try childPath(scratch, path, f.name), l);
                    } else if (@typeInfo(f.type) == .@"enum" and x.* == .string and std.meta.stringToEnum(f.type, x.string) == null) {
                        x.* = .{ .string = comptime defaultTag(f.type, f.type, f) };
                    } else patch(f.type, x);
                };
            } else patch(T, v);
        },
        else => patch(T, v),
    }
}

/// Load step 1: on the parsed JSON tree (as `Root`), remember and patch what is unknown.
/// Allocations of the walk go to `scratch`; `Loaded.compat` is owned by the caller.
pub fn prepare(gpa: Allocator, scratch: Allocator, comptime Root: type, v: *Value) !Loaded {
    var l: Loaded = .{};
    errdefer if (l.compat) |c| c.release();
    try prepareAt(gpa, scratch, Root, Root, v, "", &l);
    return l;
}

fn decodeInto(comptime T: type, x: *T, comptime skip: []const []const u8, look: *const schema.Lookup) void {
    schema.decode(T, x, "", skip, look);
}

/// Load step 2, on the built project: decode each `"loro"` object with this build's schema (a
/// newer build gets its own fields back); keep what is still unknown. Sets `p.compat`.
pub fn finish(gpa: Allocator, p: *P.Project, l: *Loaded) !void {
    errdefer if (l.compat) |c| {
        c.release();
        l.compat = null;
    };
    if (l.loro.items.len > 0) {
        var known = try schema.Known.init(gpa);
        defer known.deinit();
        for (l.loro.items) |e| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const sa = arena.allocator();
            const look = try schema.flatFromJson(sa, e.obj);
            schema.unknown.reset();
            var kind: ?[]const u8 = null;
            if (e.id == P.none) {
                decodeInto(P.Project, p, schema.project_skip, &look);
                kind = "project";
            } else if (p.findTrack(e.id)) |t| {
                decodeInto(P.Track, t, schema.track_skip, &look);
                kind = "track";
            } else if (p.findClip(e.id)) |cl| {
                decodeInto(P.Clip, &p.tracks.items[cl.track].clips.items[cl.clip], schema.entity_skip, &look);
                kind = "clip";
            } else if (p.findDevice(e.id)) |dl| {
                decodeInto(P.Device, &p.tracks.items[dl.track].devices.items[dl.device], schema.entity_skip, &look);
                kind = "device";
            } else if (P.findMidiClip(p, e.id)) |ml| {
                decodeInto(P.MidiClip, &p.tracks.items[ml.track].midi_clips.items[ml.index], schema.entity_skip, &look);
                kind = "midi_clip";
            }
            const foreign = schema.unknown.count() > 0;
            const c = try ensure(gpa, l);
            const ca = c.alloc();
            if (foreign) try c.foreign.put(ca, e.id, try ca.dupe(u8, schema.unknown.what()));
            // a placeholder (or a kind we cannot decode) keeps every key; else only unknown ones
            const keep = if (foreign or kind == null) try schema.flatJson(sa, &look, null, "") else try schema.flatJson(sa, &look, &known, kind.?);
            if (keep) |j| try c.flat.put(ca, e.id, try ca.dupe(u8, j));
        }
        schema.unknown.reset();
    }
    if (l.compat) |c| if (c.isEmpty()) {
        c.release();
        l.compat = null;
    };
    if (p.compat) |old| old.release();
    p.compat = l.compat;
    l.compat = null;
}

// ---------------------------------------------------------------- save

fn isMoved(k: []const u8) bool {
    for (moved_keys) |m| if (std.mem.eql(u8, m, k)) return true;
    return false;
}

fn isEntityListKey(comptime T: type, k: []const u8) bool {
    inline for (std.meta.fields(T)) |f| if (comptime isEntityList(f.type)) {
        if (std.mem.eql(u8, f.name, k)) return true;
    };
    return false;
}

/// Put back into `v` (as T) what `orig` has and this build does not know: unknown keys and
/// unknown enum values, recursively (child entities are handled on their own).
fn addUnknown(a: Allocator, comptime T: type, v: *Value, orig: Value) Allocator.Error!void {
    if (comptime isOpaque(T)) return;
    switch (@typeInfo(T)) {
        .optional => |o| if (v.* != .null and orig != .null) try addUnknown(a, o.child, v, orig),
        .@"enum" => if (orig == .string and std.meta.stringToEnum(T, orig.string) == null) {
            v.* = orig;
        },
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8 and !hasId(ptr.child) and v.* == .array and orig == .array) {
            for (v.array.items[0..@min(v.array.items.len, orig.array.items.len)], orig.array.items[0..@min(v.array.items.len, orig.array.items.len)]) |*x, y| try addUnknown(a, ptr.child, x, y);
        },
        .array => |arr| if (v.* == .array and orig == .array) {
            for (v.array.items[0..@min(v.array.items.len, orig.array.items.len)], orig.array.items[0..@min(v.array.items.len, orig.array.items.len)]) |*x, y| try addUnknown(a, arr.child, x, y);
        },
        .@"struct" => if (v.* == .object and orig == .object) {
            var it = orig.object.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if (std.mem.eql(u8, k, "loro")) continue;
                var known = false;
                inline for (std.meta.fields(T)) |f| if (std.mem.eql(u8, f.name, k)) {
                    known = true;
                    if (comptime !isEntityList(f.type)) {
                        if (v.object.getPtr(k)) |x| try addUnknown(a, f.type, x, e.value_ptr.*);
                    }
                };
                if (!known) try v.object.put(a, k, e.value_ptr.*);
            }
        },
        else => {},
    }
}

/// A placeholder is written back as read, except where it was moved (and its child entities,
/// which are written as they are now).
fn restore(a: Allocator, comptime T: type, v: *Value, orig: Value) !void {
    if (v.* != .object or orig != .object) return;
    var drop: std.ArrayList([]const u8) = .empty;
    defer drop.deinit(a);
    var it = v.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (isEntityListKey(T, k) or isMoved(k) or std.mem.eql(u8, k, "loro")) continue;
        if (!orig.object.contains(k)) try drop.append(a, k);
    }
    for (drop.items) |k| _ = v.object.orderedRemove(k);
    var oi = orig.object.iterator();
    while (oi.next()) |e| {
        const k = e.key_ptr.*;
        if (isEntityListKey(T, k) or isMoved(k) or std.mem.eql(u8, k, "loro")) continue;
        try v.object.put(a, k, e.value_ptr.*);
    }
}

fn mergeAt(a: Allocator, comptime Root: type, comptime T: type, v: *Value, path: []const u8, c: *const P.Compat) !void {
    if (comptime isOpaque(T)) return;
    switch (@typeInfo(T)) {
        .optional => |o| if (v.* != .null) try mergeAt(a, Root, o.child, v, path, c),
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8 and hasId(ptr.child) and v.* == .array) {
            for (v.array.items, 0..) |*x, i| try mergeAt(a, Root, ptr.child, x, try childPath(a, path, try elemSeg(a, x.*, i)), c);
        },
        .@"struct" => if (v.* == .object and (comptime hasId(T) or T == Root)) {
            if (c.json.get(path)) |x| {
                const orig = try std.json.parseFromSliceLeaky(Value, a, x.text, .{});
                if (x.placeholder) try restore(a, T, v, orig) else try addUnknown(a, T, v, orig);
            }
            const id = if (T == Root) P.none else idOf(v.*) orelse return;
            if (c.flat.get(id)) |f| try v.object.put(a, "loro", try std.json.parseFromSliceLeaky(Value, a, f, .{}));
            if (T == Root and c.extra_ents.count() > 0) {
                var eo: std.json.ObjectMap = .empty;
                var eit = c.extra_ents.iterator();
                while (eit.next()) |ee| {
                    try eo.put(a, ee.key_ptr.*, try std.json.parseFromSliceLeaky(Value, a, ee.value_ptr.*, .{}));
                }
                try v.object.put(a, "extra_entities", .{ .object = eo });
            }
            inline for (std.meta.fields(T)) |f| if (comptime isEntityList(f.type)) {
                if (v.object.getPtr(f.name)) |x| try mergeAt(a, Root, f.type, x, try childPath(a, path, f.name), c);
            };
        },
        else => {},
    }
}

/// Save: `text` (written from the typed mirror `Root`) with everything `c` kept put back.
pub fn merge(gpa: Allocator, comptime Root: type, c: *const P.Compat, text: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var v = try std.json.parseFromSliceLeaky(Value, a, text, .{});
    try mergeAt(a, Root, Root, &v, "", c);
    return std.json.Stringify.valueAlloc(gpa, v, .{ .whitespace = .indent_2 });
}
