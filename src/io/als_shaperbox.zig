//! ShaperBox 3 settings saved in an Ableton set → 3DAW shaper modules (D62/D63, D180), so a set
//! keeps its shaping when the plug-in is not installed.
//!
//! Clean-room: only the user's saved state is read (a binary JUCE ValueTree in every format; an AU
//! keeps it zlib-packed in its ClassInfo property list). What the values mean was measured against
//! a Live bounce of a set using it (time, volume, pan, width; cycle lengths 1 beat, 1 bar and
//! 8 bars). Cycle lengths between those are read off the same ordered list and marked `measured =
//! false`. Nothing here comes from the plug-in's binary.
const std = @import("std");
const core = @import("core");
const P = core.project;

pub const Error = error{BadState} || std.mem.Allocator.Error;

// ---------------------------------------------------------------- binary ValueTree

pub const Val = union(enum) { none, int: i64, float: f64, boolean: bool, str: []const u8 };
pub const Prop = struct { name: []const u8, v: Val };
pub const Node = struct {
    type: []const u8,
    props: []const Prop,
    kids: []const Node,

    fn prop(n: *const Node, name: []const u8) Val {
        for (n.props) |p| if (std.mem.eql(u8, p.name, name)) return p.v;
        return .none;
    }
    /// The child whose `id` property is `id`.
    fn child(n: *const Node, id: []const u8) ?*const Node {
        for (n.kids) |*k| switch (k.prop("id")) {
            .str => |s| if (std.mem.eql(u8, s, id)) return k,
            else => {},
        };
        return null;
    }
    /// The `value` of child `id` as a number.
    fn num(n: *const Node, id: []const u8) ?f64 {
        const k = n.child(id) orelse return null;
        return switch (k.prop("value")) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            .boolean => |b| @floatFromInt(@intFromBool(b)),
            else => null,
        };
    }
    fn yes(n: *const Node, id: []const u8) bool {
        return (n.num(id) orelse 0) != 0;
    }
};

const Reader = struct {
    ar: std.mem.Allocator,
    b: []const u8,
    i: usize = 0,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.b.len - r.i) return error.BadState;
        defer r.i += n;
        return r.b[r.i..][0..n];
    }
    fn compressed(r: *Reader) Error!usize {
        const h = (try r.take(1))[0];
        if (h & 0x80 != 0 or h > 4) return error.BadState; // sizes are never negative
        var v: usize = 0;
        for (try r.take(h), 0..) |c, k| v |= @as(usize, c) << @intCast(8 * k);
        return v;
    }
    fn string(r: *Reader) Error![]const u8 {
        const e = std.mem.indexOfScalarPos(u8, r.b, r.i, 0) orelse return error.BadState;
        defer r.i = e + 1;
        return r.b[r.i..e];
    }
    fn value(r: *Reader) Error!Val {
        const n = try r.compressed();
        if (n == 0) return .none;
        const d = try r.take(n);
        const x = d[1..];
        switch (d[0]) {
            1 => if (x.len == 4) return .{ .int = std.mem.readInt(i32, x[0..4], .little) },
            2 => return .{ .boolean = true },
            3 => return .{ .boolean = false },
            4 => if (x.len == 8) return .{ .float = @bitCast(std.mem.readInt(u64, x[0..8], .little)) },
            5 => return .{ .str = std.mem.trimEnd(u8, x, "\x00") },
            6 => if (x.len == 8) return .{ .int = std.mem.readInt(i64, x[0..8], .little) },
            else => {},
        }
        return .none;
    }
    fn node(r: *Reader, depth: u8) Error!Node {
        if (depth > 32) return error.BadState;
        const t = try r.string();
        const np = try r.compressed();
        if (np > r.b.len - r.i) return error.BadState;
        const props = try r.ar.alloc(Prop, np);
        for (props) |*p| p.* = .{ .name = try r.string(), .v = try r.value() };
        const nk = try r.compressed();
        if (nk > r.b.len - r.i) return error.BadState;
        const kids = try r.ar.alloc(Node, nk);
        for (kids) |*k| k.* = try r.node(depth + 1);
        return .{ .type = t, .props = props, .kids = kids };
    }
};

const root_tag = "PluginState\x00";

/// The state tree in a plug-in blob: bare (VST2 chunk, VST3 component) or zlib-packed somewhere
/// inside it (AU ClassInfo).
fn tree(ar: std.mem.Allocator, blob: []const u8) Error!Node {
    if (std.mem.startsWith(u8, blob, root_tag)) {
        var r: Reader = .{ .ar = ar, .b = blob };
        return r.node(0);
    }
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, blob, at, 0x78)) |i| : (at = i + 1) {
        if (i + 2 > blob.len or std.mem.readInt(u16, blob[i..][0..2], .big) % 31 != 0) continue;
        var in: std.Io.Reader = .fixed(blob[i..]);
        var aw: std.Io.Writer.Allocating = .init(ar);
        var z: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
        // what follows the stream in the container is not ours: keep what was inflated
        _ = z.reader.streamRemaining(&aw.writer) catch {};
        if (!std.mem.startsWith(u8, aw.written(), root_tag)) continue;
        var r: Reader = .{ .ar = ar, .b = aw.written() };
        return r.node(0);
    }
    // an AU's ClassInfo as an XML property list: the state is one of its base64 <data> values
    at = 0;
    while (std.mem.indexOfPos(u8, blob, at, "<data>")) |i| {
        const end = std.mem.indexOfPos(u8, blob, i, "</data>") orelse break;
        at = end;
        const dec = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const text = blob[i + "<data>".len .. end];
        const raw = try ar.alloc(u8, dec.calcSizeUpperBound(text.len));
        const n = dec.decode(raw, text) catch continue;
        return tree(ar, raw[0..n]) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadState => continue,
        };
    }
    return error.BadState;
}

// ---------------------------------------------------------------- modules

pub const Module = struct { shape: P.Shape };
pub const Result = struct {
    /// In processing order.
    modules: []const Module,
    /// What the state asks for that is not rebuilt, one phrase each.
    losses: []const []const u8,
};

/// The state's module list index = this order (its children's order in the state).
const kinds = [_]struct { id: []const u8, target: ?P.ShapeTarget, section: []const u8 }{
    .{ .id = "time", .target = .time, .section = "time" },
    .{ .id = "crush", .target = null, .section = "" },
    .{ .id = "filter", .target = null, .section = "" },
    .{ .id = "pan", .target = .pan, .section = "pan" },
    .{ .id = "reverb", .target = null, .section = "" },
    .{ .id = "volume", .target = .volume, .section = "volume" },
    .{ .id = "delay", .target = null, .section = "" },
    .{ .id = "width", .target = .width, .section = "width" },
    .{ .id = "noise", .target = null, .section = "" },
    .{ .id = "drive", .target = null, .section = "" },
    .{ .id = "dynamics", .target = null, .section = "" },
    .{ .id = "liquid", .target = null, .section = "" },
    .{ .id = "oscilloscope", .target = null, .section = "" },
    .{ .id = "shift", .target = null, .section = "" },
    .{ .id = "limiter", .target = null, .section = "" },
    .{ .id = "pitch", .target = .pitch, .section = "pitch" },
};

const Length = struct { rate: P.ShapeRate, bars: f64 = 0, measured: bool = false };

fn lengthOf(i: i64) ?Length {
    return switch (i) {
        10 => .{ .rate = .quarter, .measured = true },
        13 => .{ .rate = .half },
        15 => .{ .rate = .bar_1, .measured = true },
        17 => .{ .rate = .bars_2 },
        19 => .{ .rate = .bars_4 },
        20 => .{ .rate = .free, .bars = 8, .measured = true },
        else => null,
    };
}

/// Full width range of the plug-in's width curve around the centre (measured: ±0.55 of the side).
const width_depth = 0.55;
/// Shortest wrap from the last point to the first where the plug-in smooths a hard step.
const min_step = 0.002;

pub fn convert(ar: std.mem.Allocator, blob: []const u8, bpm: f64, beats_per_bar: u8) Error!Result {
    const t = try tree(ar, blob);
    var out: std.ArrayList(Module) = .empty;
    var loss: std.ArrayList([]const u8) = .empty;
    const slots = t.child("moduleSlots") orelse return error.BadState;
    if (t.yes("bypassed")) return .{ .modules = &.{}, .losses = &.{} };
    if ((t.num("masterMix") orelse 1) != 1) try loss.append(ar, "the master mix");
    for (slots.kids) |*slot| {
        const which: i64 = switch (slot.prop("value")) {
            .int => |i| i,
            else => blk: {
                break :blk -1;
            },
        };
        if (which < 0 or which >= kinds.len) continue;
        const k = kinds[@intCast(which)];
        const m = t.child(k.id) orelse continue;
        if (!m.yes("on") or std.mem.eql(u8, k.id, "oscilloscope")) continue;
        const target = k.target orelse {
            try loss.append(ar, try std.fmt.allocPrint(ar, "{s}", .{k.id}));
            continue;
        };
        const bands = m.child("bands") orelse continue;
        if (bands.kids.len != 3) return error.BadState;
        if (m.child("split")) |sp| {
            if ((sp.num("lowFrequencyParameter") orelse 0) > 0 or (sp.num("highFrequencyParameter") orelse 1) < 1)
                try loss.append(ar, try std.fmt.allocPrint(ar, "{s}: its low and high bands (the mid band's curve is used for all)", .{k.id}));
        }
        const band = &bands.kids[1];
        const sec = band.child(k.section) orelse continue;
        const lfo = sec.child("lfo") orelse continue;
        const wave = lfo.child("wave") orelse continue;
        const pts = (wave.child("points") orelse continue).kids;
        if (pts.len == 0) continue; // no curve: at rest
        const mix: f32 = @floatCast(std.math.clamp(band.num("mix") orelse 1, 0, 1));
        if (mix == 0) continue;
        var s = P.Shape.forTarget(target);
        if (pts.len > P.max_shape_points) {
            try loss.append(ar, try std.fmt.allocPrint(ar, "{s}: a curve of {d} points", .{ k.id, pts.len }));
            continue;
        }
        const li: i64 = @intFromFloat(lfo.num("length") orelse -1);
        const len = lengthOf(li) orelse {
            try loss.append(ar, try std.fmt.allocPrint(ar, "{s}: cycle length {d} is not known yet", .{ k.id, li }));
            continue;
        };
        if ((lfo.num("timingMode") orelse 0) != 0 or (lfo.num("triggerMode") orelse 0) != 0) {
            try loss.append(ar, try std.fmt.allocPrint(ar, "{s}: free-running or triggered timing", .{k.id}));
            continue;
        }
        if (!len.measured) try loss.append(ar, try std.fmt.allocPrint(ar, "{s}: its cycle length is assumed, not measured", .{k.id}));
        s.rate = len.rate;
        if (len.rate == .free) s.free_hz = @floatCast(bpm / 60.0 / (len.bars * @as(f64, @floatFromInt(beats_per_bar))));
        s.n = 0;
        for (pts) |*pt| {
            const x = (pt.num("x") orelse return error.BadState) / 8192.0; // the cycle is 0..8192
            const y = pt.num("y") orelse return error.BadState; // -1..1
            s.points[s.n] = .{ .x = @floatCast(std.math.clamp(x, 0, 1)), .y = @floatCast(std.math.clamp((y + 1) / 2, 0, 1)) };
            s.n += 1;
        }
        if (s.n == 1) { // a flat curve; ours has two points at least
            s.points[1] = .{ .x = 1, .y = s.points[0].y };
            s.n = 2;
        }
        switch (target) {
            .time => {
                if ((band.num("delayTimeMax") orelse 0) != 0) {
                    try loss.append(ar, "time: a range other than Linked");
                    continue;
                }
                s.p[0] = P.time_look_back;
                s.p[1] = 1 - mix;
            },
            .width => s.depth = width_depth * mix,
            .pitch => {
                s.p[3] = mix;
                s.p[1] = 0;
            },
            else => s.depth = mix,
        }
        if (target != .time) { // a hard step at the wrap would click
            const last = &s.points[s.n - 1];
            if (last.x > 1 - min_step and s.points[0].y != last.y and s.points[s.n - 2].x < 1 - min_step) last.x = 1 - min_step;
        }
        if (!s.valid()) return error.BadState;
        try out.append(ar, .{ .shape = s });
    }
    return .{ .modules = out.items, .losses = loss.items };
}

pub fn isShaperBox(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "ShaperBox 3");
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Build = struct {
    out: std.ArrayList(u8) = .empty,
    ar: std.mem.Allocator,

    fn str(b: *Build, s: []const u8) !void {
        try b.out.appendSlice(b.ar, s);
        try b.out.append(b.ar, 0);
    }
    fn count(b: *Build, n: usize) !void {
        if (n == 0) return b.out.append(b.ar, 0);
        try b.out.appendSlice(b.ar, &.{ 1, @intCast(n) });
    }
    /// Opens a node with an `id` (when given) and a value; children follow.
    fn node(b: *Build, t: []const u8, id: []const u8, v: Val, kids: usize) !void {
        try b.str(t);
        try b.count(@as(usize, @intFromBool(id.len > 0)) + @intFromBool(v != .none));
        if (id.len > 0) {
            try b.str("id");
            try b.count(id.len + 2);
            try b.out.append(b.ar, 5);
            try b.str(id);
        }
        if (v != .none) try b.str("value");
        switch (v) {
            .int => |i| {
                try b.count(5);
                try b.out.append(b.ar, 1);
                try b.out.appendSlice(b.ar, std.mem.asBytes(&std.mem.nativeToLittle(i32, @intCast(i))));
            },
            .boolean => |x| {
                try b.count(1);
                try b.out.append(b.ar, if (x) 2 else 3);
            },
            .float => |f| {
                try b.count(9);
                try b.out.append(b.ar, 4);
                try b.out.appendSlice(b.ar, std.mem.asBytes(&std.mem.nativeToLittle(u64, @bitCast(f))));
            },
            else => {},
        }
        try b.count(kids);
    }
    fn module(b: *Build, id: []const u8, on: bool, mix: f64, length: i64, pts: []const [2]f64) !void {
        try b.node("S", id, .none, 2);
        try b.node("bool", "on", .{ .boolean = on }, 0);
        try b.node("enumeration", "bands", .none, 3);
        for (0..3) |_| {
            try b.node("Band", "", .none, 2);
            try b.node("float", "mix", .{ .float = mix }, 0);
            try b.node("SectionState", id, .none, 1);
            try b.node("LfoState", "lfo", .none, 2);
            try b.node("int", "length", .{ .int = length }, 0);
            try b.node("Wave", "wave", .none, 1);
            try b.node("enumeration", "points", .none, pts.len);
            for (pts) |p| {
                try b.node("Point", "", .none, 2);
                try b.node("int", "x", .{ .int = @intFromFloat(p[0] * 8192) }, 0);
                try b.node("float", "y", .{ .float = p[1] }, 0);
            }
        }
    }
};

pub fn testBlob(ar: std.mem.Allocator) ![]const u8 {
    var b: Build = .{ .ar = ar };
    try b.node("PluginState", "", .none, 5);
    try b.module("time", true, 0.75, 15, &.{ .{ 0, 1 }, .{ 0.5, 1 }, .{ 0.5, -1 }, .{ 1, -1 } });
    try b.module("volume", true, 1, 10, &.{ .{ 0, 0 }, .{ 0.25, 1 } });
    try b.module("width", false, 1, 20, &.{.{ 0, 1 }});
    try b.module("crush", true, 1, 15, &.{.{ 0, 1 }});
    try b.node("enumeration", "moduleSlots", .none, 4);
    for ([_]i64{ 5, 0, 7, 1 }) |i| try b.node("int", "", .{ .int = i }, 0);
    return b.out.items;
}

test "ShaperBox state: modules in slot order, look-back time, unknown modules reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try convert(arena.allocator(), try testBlob(arena.allocator()), 120, 4);
    try testing.expectEqual(@as(usize, 2), r.modules.len);
    const v = r.modules[0].shape;
    try testing.expectEqual(P.ShapeTarget.volume, v.target);
    try testing.expectEqual(P.ShapeRate.quarter, v.rate);
    try testing.expectEqual(@as(f32, 0.5), v.points[0].y);
    const t = r.modules[1].shape;
    try testing.expectEqual(P.ShapeTarget.time, t.target);
    try testing.expectEqual(P.ShapeRate.bar_1, t.rate);
    try testing.expectEqual(P.time_look_back, t.p[0]);
    try testing.expectEqual(@as(f32, 0.25), t.p[1]);
    try testing.expectEqual(@as(f32, 0), t.points[2].y);
    try testing.expectEqual(@as(usize, 1), r.losses.len);
    try testing.expectEqualStrings("crush", r.losses[0]);
}

test "ShaperBox state: an AU's XML property list" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const b = try testBlob(ar);
    const enc = std.base64.standard.Encoder;
    const text = enc.encode(try ar.alloc(u8, enc.calcSize(b.len)), b);
    const xml = try std.fmt.allocPrint(ar, "<plist><dict><key>data</key><data>\n\tAAAA\n</data><key>data2</key><data>\n\t{s}\n\t{s}\n</data></dict></plist>", .{ text[0..40], text[40..] });
    const r = try convert(ar, xml, 120, 4);
    try testing.expectEqual(@as(usize, 2), r.modules.len);
}

test "ShaperBox state: a damaged state is an error, not a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const b = try testBlob(arena.allocator());
    var n: usize = 0;
    while (n < b.len) : (n += 7) _ = convert(arena.allocator(), b[0..n], 120, 4) catch continue;
    try testing.expectError(error.BadState, convert(arena.allocator(), "nothing here", 120, 4));
}
