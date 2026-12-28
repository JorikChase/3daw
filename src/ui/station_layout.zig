//! D195 how the Synth Station's panel is arranged: which design, what sits where, how large, and the
//! user's own saved arrangements. View state of this user (saved in prefs with the workspaces), never
//! part of the sound or the project.
const std = @import("std");

/// The ways of working, one click apart. Append only (saved by number).
pub const Design = enum(u8) {
    /// Everything on one page; sections resize and swap places.
    page,
    /// Modules and cables: the signal's way through the station.
    patch,
    /// Playing: presets, macros, an XY pad, a big keyboard.
    play,
};
pub const design_names = [_][]const u8{ "Page", "Patch", "Play" };

/// Sections 0..8 as in `station_ui.Section`; 7 (macros) has its own strip.
pub const default_order = [8]u8{ 0, 1, 2, 3, 4, 5, 6, 8 };

/// Extern: no padding, so it hashes and compares as bytes.
pub const Arr = extern struct {
    order: [8]u8 = default_order,
    /// The macros under the XY pad's axes.
    xy: [2]u8 = .{ 0, 1 },
    design: u8 = 0,
    reserved: u8 = 0,
    /// Where the dividers of the page's two rows stand, 0..1.
    cols: [6]f32 = .{ 0.29, 0.54, 0.76, 0.25, 0.55, 0.8 },
    rows: f32 = 0.5,
    /// Height of the macro strip, points.
    macros: f32 = 78,
    /// Width of the patch view's editor, 0..1.
    inspector: f32 = 0.27,

    pub fn designOf(a: *const Arr) Design {
        return @enumFromInt(@min(a.design, design_names.len - 1));
    }
    /// Anything a file may hold becomes a panel that can be used.
    pub fn sane(a: *Arr) void {
        const d: Arr = .{};
        a.design = @min(a.design, design_names.len - 1);
        a.reserved = 0;
        for (&a.xy, d.xy) |*x, y| if (x.* > 7) {
            x.* = y;
        };
        var seen: u16 = 0;
        for (a.order) |o| {
            if (o < 9 and o != 7) seen |= @as(u16, 1) << @intCast(o);
        }
        if (@popCount(seen) != 8) a.order = d.order;
        for ([_]usize{ 0, 3 }) |r| {
            const c = a.cols[r..][0..3];
            var lo: f32 = 0;
            const ok = for (c) |x| {
                if (!(x >= lo + min_col - 1e-4)) break false;
                lo = x;
            } else c[2] <= 1 - min_col + 1e-4;
            if (!ok) c.* = d.cols[r..][0..3].*;
        }
        a.rows = clampOr(a.rows, 0.2, 0.8, d.rows);
        a.macros = clampOr(a.macros, 60, 220, d.macros);
        a.inspector = clampOr(a.inspector, 0.18, 0.55, d.inspector);
    }
    /// Move divider `i` (0..2 upper row, 3..5 lower row) to `x`.
    pub fn moveCol(a: *Arr, i: usize, x: f32) void {
        const r = i / 3 * 3;
        const lo = if (i == r) 0 else a.cols[i - 1];
        const hi = if (i == r + 2) 1 else a.cols[i + 1];
        a.cols[i] = std.math.clamp(x, lo + min_col, @max(lo + min_col, hi - min_col));
    }
    /// Two sections change places.
    pub fn swap(a: *Arr, x: u8, y: u8) void {
        const i = std.mem.indexOfScalar(u8, &a.order, x) orelse return;
        const j = std.mem.indexOfScalar(u8, &a.order, y) orelse return;
        std.mem.swap(u8, &a.order[i], &a.order[j]);
    }
    pub fn eql(a: *const Arr, b: *const Arr) bool {
        return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
    }
};
pub const min_col = 0.1;

fn clampOr(x: f32, lo: f32, hi: f32, def: f32) f32 {
    return if (std.math.isFinite(x)) std.math.clamp(x, lo, hi) else def;
}

pub const max_saved = 8;
pub const max_name = 24;
pub const Saved = struct {
    name: [max_name]u8 = @splat(0),
    len: u8 = 0,
    arr: Arr = .{},
    pub fn nameOf(s: *const Saved) []const u8 {
        return s.name[0..s.len];
    }
    pub fn setName(s: *Saved, x: []const u8) void {
        var n = @min(x.len, max_name);
        while (n > 0 and n < x.len and (x[n] & 0xc0) == 0x80) n -= 1; // never half a letter
        @memset(&s.name, 0);
        @memcpy(s.name[0..n], x[0..n]);
        s.len = @intCast(n);
    }
};

/// The part of the workspace prefs file.
pub const Prefs = struct {
    pub const One = struct { name: []const u8 = "", order: []const u8 = "", xy: [2]u8 = .{ 0, 1 }, design: u8 = 0, cols: [6]f32 = (Arr{}).cols, rows: f32 = 0.5, macros: f32 = 78, inspector: f32 = 0.27 };
    now: One = .{},
    rack: u8 = 0,
    /// scene, oscillator, filter, envelope, LFO, effect slot, first section, open section (255 = none).
    at: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 255 },
    saved: []const One = &.{},
};

/// The order is written as digits: a list of small numbers would read as text in the file.
pub fn toOne(a: std.mem.Allocator, name: []const u8, x: *const Arr) !Prefs.One {
    const o = try a.alloc(u8, 8);
    for (o, x.order) |*c, n| c.* = '0' + n;
    return .{ .name = name, .order = o, .xy = x.xy, .design = x.design, .cols = x.cols, .rows = x.rows, .macros = x.macros, .inspector = x.inspector };
}
pub fn fromOne(o: *const Prefs.One) Arr {
    var a: Arr = .{ .xy = o.xy, .design = o.design, .cols = o.cols, .rows = o.rows, .macros = o.macros, .inspector = o.inspector };
    if (o.order.len == 8) for (&a.order, o.order) |*x, c| {
        x.* = c -% '0';
    };
    a.sane();
    return a;
}

test "station arrangement: a broken file becomes a usable panel, a good one stays" {
    var a: Arr = .{ .order = .{ 0, 0, 2, 3, 4, 5, 6, 8 }, .xy = .{ 9, 3 }, .design = 77, .rows = std.math.nan(f32), .macros = 5000, .inspector = -1 };
    a.cols[1] = 0.1;
    a.sane();
    try std.testing.expectEqualSlices(u8, &default_order, &a.order);
    try std.testing.expectEqual([2]u8{ 0, 3 }, a.xy);
    try std.testing.expectEqual(@as(f32, 0.5), a.rows);
    try std.testing.expectEqual(@as(f32, 220), a.macros);
    try std.testing.expectEqual((Arr{}).cols, a.cols);
    _ = a.designOf();

    var b: Arr = .{};
    b.swap(0, 5);
    b.moveCol(1, 0.9);
    b.moveCol(4, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.66), b.cols[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), b.cols[4], 1e-5);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const c = fromOne(&try toOne(arena.allocator(), "x", &b));
    try std.testing.expect(c.eql(&b));
}
