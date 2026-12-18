//! R32 test support: a simulated *newer* 3DAW. A real newer build differs only in what it writes
//! into the document and in the rules it declares, so a session becomes "newer" by widening its
//! own rules (`Session.extendRules(futureDecl)`) and writing what such a build would write
//! (`futureOps`): a new field on a track, a new enum value on a clip, a new device kind, a new
//! entity kind with its own order list, and a new project-level blob. Used by tests_compat.zig and
//! tools/compat_peer.zig (the two-build test, `zig build test-compat`).
const std = @import("std");
const core = @import("core");
const schema = core.schema;
const P = core.project;
const Id = core.Id;

pub const future_kind = "future_dev";
pub const future_curve = "future_curve";
pub const future_field = "future_field";
pub const future_field_value: f64 = 1.25;
pub const chord_root: i64 = 60;
pub const tempo_map = [16]u8{ 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8, 9, 7, 9, 3 };

const W = struct {
    b: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,
    fn u32_(w: *W, v: u32) !void {
        var x: [4]u8 = undefined;
        std.mem.writeInt(u32, &x, v, .little);
        try w.b.appendSlice(w.a, &x);
    }
    fn str(w: *W, s: []const u8) !void {
        try w.u32_(@intCast(s.len));
        try w.b.appendSlice(w.a, s);
    }
    /// One alternative: tag, payload length, payload.
    fn alt(w: *W, tag: u8, payload: []const u8) !void {
        try w.b.append(w.a, tag);
        try w.u32_(@intCast(payload.len));
        try w.b.appendSlice(w.a, payload);
    }
};

fn enumPayload(a: std.mem.Allocator, comptime E: type, extra: []const u8) ![]u8 {
    var w: W = .{ .a = a };
    try w.b.append(a, 0);
    const names = comptime std.meta.fieldNames(E);
    try w.u32_(@intCast(names.len + 1));
    inline for (names) |n| try w.str(n);
    try w.str(extra);
    return w.b.items;
}

fn i64s(a: std.mem.Allocator, lo: i64, hi: i64) ![]u8 {
    const b = try a.alloc(u8, 16);
    std.mem.writeInt(i64, b[0..8], lo, .little);
    std.mem.writeInt(i64, b[8..16], hi, .little);
    return b;
}

/// The rules a newer build would declare on top of ours (validate.rs declaration format).
pub fn futureDecl(gpa: std.mem.Allocator) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var w: W = .{ .a = a };
    try w.b.appendSlice(a, "3DR1");
    try w.u32_(5);
    // device: a new kind, and a field only that kind has
    try w.str("device");
    try w.u32_(2);
    try w.str("kind");
    try w.u32_(1);
    try w.alt(4, try enumPayload(a, P.DeviceKind, future_kind));
    try w.str(future_kind ++ ".colour");
    try w.u32_(1);
    try w.alt(5, &.{ 64, 0, 0, 0 });
    // track: a new float field
    try w.str("track");
    try w.u32_(1);
    try w.str(future_field);
    try w.u32_(1);
    var fl: [17]u8 = undefined;
    std.mem.writeInt(u64, fl[0..8], @bitCast(@as(f64, -1e9)), .little);
    std.mem.writeInt(u64, fl[8..16], @bitCast(@as(f64, 1e9)), .little);
    fl[16] = 0;
    try w.alt(3, &fl);
    // clip: a new fade shape
    try w.str("clip");
    try w.u32_(1);
    try w.str("fade_shape");
    try w.u32_(1);
    try w.alt(4, try enumPayload(a, P.FadeShape, future_curve));
    // a new entity kind
    try w.str("chord");
    try w.u32_(3);
    try w.str("track");
    try w.u32_(1);
    {
        var r: W = .{ .a = a };
        try r.b.append(a, 0);
        try r.u32_(1);
        try r.str("track");
        try w.alt(6, r.b.items);
    }
    try w.str("root");
    try w.u32_(1);
    try w.alt(2, try i64s(a, 0, 127));
    try w.str("name");
    try w.u32_(1);
    try w.alt(5, &.{ 64, 0, 0, 0 });
    // project: a new fixed-size blob
    try w.str("project");
    try w.u32_(1);
    try w.str("future_tempo_map");
    try w.u32_(1);
    try w.alt(9, &.{ 16, 0, 0, 0 });
    // lists
    try w.u32_(1);
    try w.str("chords");
    return gpa.dupe(u8, w.b.items);
}

pub const Made = struct { device: Id, chord: Id };

/// What a newer build writes into a project: on `track`, a `future_dev` device and a chord
/// entity; the track's new field; on `clip`, the new fade shape; a project-level tempo map.
pub fn futureOps(o: *schema.Ops, track: Id, clip: Id, device: Id, chord: Id) !Made {
    var nb: [48]u8 = undefined;
    var ib: [24]u8 = undefined;
    const dname = std.fmt.bufPrint(&nb, "device:{d}", .{device}) catch unreachable;
    try o.set("idx:device", std.fmt.bufPrint(&ib, "{d}", .{device}) catch unreachable, .{ .boolean = true });
    try o.set(dname, "track", .{ .int = @bitCast(track) });
    try o.set(dname, "kind", .{ .str = future_kind });
    try o.set(dname, "bypass", .{ .boolean = false });
    try o.set(dname, "fx0", .{ .float = 0.5 });
    try o.set(dname, future_kind ++ ".colour", .{ .str = "teal" });
    var lb: [48]u8 = undefined;
    try o.order(std.fmt.bufPrint(&lb, "order:devices:{d}", .{track}) catch unreachable, &.{device});

    try o.set(std.fmt.bufPrint(&nb, "track:{d}", .{track}) catch unreachable, future_field, .{ .float = future_field_value });
    try o.set(std.fmt.bufPrint(&nb, "clip:{d}", .{clip}) catch unreachable, "fade_shape", .{ .str = future_curve });

    try o.set("idx:chord", std.fmt.bufPrint(&ib, "{d}", .{chord}) catch unreachable, .{ .boolean = true });
    const cname = std.fmt.bufPrint(&nb, "chord:{d}", .{chord}) catch unreachable;
    try o.set(cname, "track", .{ .int = @bitCast(track) });
    try o.set(cname, "root", .{ .int = chord_root });
    try o.set(cname, "name", .{ .str = "Cmaj7" });
    try o.order(std.fmt.bufPrint(&lb, "order:chords:{d}", .{track}) catch unreachable, &.{chord});

    try o.set("project", "future_tempo_map", .{ .bytes = &tempo_map });
    return .{ .device = device, .chord = chord };
}
