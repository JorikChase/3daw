//! R27 H3 / D131: what the History panel shows on top of the DAG: milestones (saves, named
//! versions, Save As / Save a Copy points, app sessions, recoveries) and branches (named refs
//! to a tip: the project's own line, every Save As, every Save a Copy, every fork).
//!
//! A branch is a name for a line through the DAG: `base` is where it left its parent line,
//! `tip` the newest step on it. The current branch follows the head: a step recorded on top of
//! its line moves its tip there (an edit after an undo too: the undone steps stay in the DAG as
//! an unnamed side line). An edit from a node that is on no branch's line starts a new branch
//! ("Fork n"). Forks (nodes with several children) and merges (two parents) are read from the
//! DAG itself; they need no record here.
//!
//! Persisted in `history/refs.bin` (version 2, persist.zig), so the graph survives reopening.
const std = @import("std");
const doc = @import("doc.zig");
const Allocator = std.mem.Allocator;
const Buf = doc.Buf;

pub const nil: u32 = std.math.maxInt(u32);

pub const Name = struct {
    b: [48]u8 = @splat(0),
    n: u8 = 0,

    pub fn from(s: []const u8) Name {
        var x: Name = .{};
        x.set(s);
        return x;
    }
    pub fn set(x: *Name, s_in: []const u8) void {
        // cut on a UTF-8 boundary
        var l = @min(s_in.len, x.b.len);
        while (l > 0 and l < s_in.len and (s_in[l] & 0xc0) == 0x80) l -= 1;
        @memcpy(x.b[0..l], s_in[0..l]);
        @memset(x.b[l..], 0);
        x.n = @intCast(l);
    }
    pub fn slice(x: *const Name) []const u8 {
        return x.b[0..x.n];
    }
};

pub const MarkKind = enum(u8) {
    /// The project file was written at this node (⌘S).
    save,
    /// A version the user named (History panel ✎, MCP `history_name`).
    named,
    /// An app session opened the project here (or started it).
    session,
    /// Save As: the project continued under a new name from here (a branch starts).
    save_as,
    /// Save a Copy: a copy of this state was written to another file (a branch stub).
    copy,
    /// Crash recovery continued the history here.
    recovered,

    pub fn label(k: MarkKind) []const u8 {
        return switch (k) {
            .save => "Saved",
            .named => "Version",
            .session => "Session",
            .save_as => "Save As",
            .copy => "Copy",
            .recovered => "Recovered",
        };
    }
};

pub const Mark = struct {
    node: u32,
    kind: MarkKind,
    time_ms: i64 = 0,
    name: Name = .{},
};

pub const BranchKind = enum(u8) {
    /// The project's own line (named after the project file).
    main,
    save_as,
    copy,
    fork,
};

pub const Branch = struct {
    name: Name = .{},
    kind: BranchKind = .main,
    /// Where it left its parent line (the main branch: the root).
    base: u32 = 0,
    tip: u32 = 0,
    time_ms: i64 = 0,
};

pub const Meta = struct {
    marks: std.ArrayList(Mark) = .empty,
    branches: std.ArrayList(Branch) = .empty,
    /// Index into `branches` (the branch the head is on).
    cur: u32 = 0,

    pub fn deinit(m: *Meta, gpa: Allocator) void {
        m.marks.deinit(gpa);
        m.branches.deinit(gpa);
        m.* = .{};
    }

    pub fn clone(m: *const Meta, gpa: Allocator) !Meta {
        var o: Meta = .{ .cur = m.cur };
        errdefer o.deinit(gpa);
        try o.marks.appendSlice(gpa, m.marks.items);
        try o.branches.appendSlice(gpa, m.branches.items);
        return o;
    }

    pub fn current(m: *Meta) ?*Branch {
        if (m.cur >= m.branches.items.len) return null;
        return &m.branches.items[m.cur];
    }

    pub fn findBranch(m: *const Meta, name: []const u8) ?u32 {
        for (m.branches.items, 0..) |b, i| if (std.ascii.eqlIgnoreCase(b.name.slice(), name)) return @intCast(i);
        return null;
    }

    /// The mark of `kind` at `node`, if any.
    pub fn markAt(m: *const Meta, node: u32, kind: MarkKind) ?u32 {
        for (m.marks.items, 0..) |x, i| if (x.node == node and x.kind == kind) return @intCast(i);
        return null;
    }

    /// A name no branch has yet: `base`, else "base 2", "base 3" …
    pub fn uniqueName(m: *const Meta, base: []const u8, buf: []u8) []const u8 {
        if (m.findBranch(base) == null) return base;
        var k: u32 = 2;
        while (k < 10000) : (k += 1) {
            const s = std.fmt.bufPrint(buf, "{s} {d}", .{ base[0..@min(base.len, 40)], k }) catch return base;
            if (m.findBranch(s) == null) return s;
        }
        return base;
    }

    // ---- refs.bin (version 2 appends this after the stacks)

    pub fn encode(m: *const Meta, gpa: Allocator, out: *Buf) !void {
        try doc.putU32(gpa, out, m.cur);
        try doc.putU32(gpa, out, @intCast(m.marks.items.len));
        for (m.marks.items) |x| {
            try doc.putU32(gpa, out, x.node);
            try doc.putU32(gpa, out, @intFromEnum(x.kind));
            try putI64(gpa, out, x.time_ms);
            try putName(gpa, out, &x.name);
        }
        try doc.putU32(gpa, out, @intCast(m.branches.items.len));
        for (m.branches.items) |b| {
            try doc.putU32(gpa, out, @intFromEnum(b.kind));
            try doc.putU32(gpa, out, b.base);
            try doc.putU32(gpa, out, b.tip);
            try putI64(gpa, out, b.time_ms);
            try putName(gpa, out, &b.name);
        }
    }

    /// `b[p.*..end]` holds what `encode` wrote.
    pub fn decode(gpa: Allocator, b: []const u8, p: *usize, end: usize) !Meta {
        var m: Meta = .{};
        errdefer m.deinit(gpa);
        m.cur = try rd(b, p, end);
        const nm = try rd(b, p, end);
        if (nm > 1 << 20) return error.Corrupt;
        for (0..nm) |_| {
            const node = try rd(b, p, end);
            const kind = enumOf(MarkKind, try rd(b, p, end)) orelse return error.Corrupt;
            const t = try rdI64(b, p, end);
            try m.marks.append(gpa, .{ .node = node, .kind = kind, .time_ms = t, .name = try rdName(b, p, end) });
        }
        const nb = try rd(b, p, end);
        if (nb > 1 << 20) return error.Corrupt;
        for (0..nb) |_| {
            const kind = enumOf(BranchKind, try rd(b, p, end)) orelse return error.Corrupt;
            const base = try rd(b, p, end);
            const tip = try rd(b, p, end);
            const t = try rdI64(b, p, end);
            try m.branches.append(gpa, .{ .kind = kind, .base = base, .tip = tip, .time_ms = t, .name = try rdName(b, p, end) });
        }
        return m;
    }

    /// Drop or repair what names nodes a loaded history does not have (`n` complete nodes).
    pub fn validate(m: *Meta, n: u32) void {
        var i: usize = 0;
        while (i < m.marks.items.len) {
            if (m.marks.items[i].node >= n) _ = m.marks.orderedRemove(i) else i += 1;
        }
        for (m.branches.items) |*b| {
            if (b.tip >= n) b.tip = n - 1;
            if (b.base >= n) b.base = 0;
        }
        if (m.cur >= m.branches.items.len) m.cur = 0;
    }
};

fn putI64(gpa: Allocator, out: *Buf, v: i64) !void {
    const u: u64 = @bitCast(v);
    try doc.putU32(gpa, out, @truncate(u));
    try doc.putU32(gpa, out, @truncate(u >> 32));
}

fn putName(gpa: Allocator, out: *Buf, n: *const Name) !void {
    try doc.putU32(gpa, out, n.n);
    try out.appendSlice(gpa, n.slice());
}

fn rd(b: []const u8, p: *usize, end: usize) !u32 {
    if (p.* + 4 > end) return error.Corrupt;
    defer p.* += 4;
    return std.mem.readInt(u32, b[p.*..][0..4], .little);
}

fn rdI64(b: []const u8, p: *usize, end: usize) !i64 {
    const lo: u64 = try rd(b, p, end);
    const hi: u64 = try rd(b, p, end);
    return @bitCast(lo | (hi << 32));
}

fn rdName(b: []const u8, p: *usize, end: usize) !Name {
    const l = try rd(b, p, end);
    if (l > 48 or p.* + l > end) return error.Corrupt;
    defer p.* += l;
    return Name.from(b[p.*..][0..l]);
}

test "meta round trip" {
    const gpa = std.testing.allocator;
    var m: Meta = .{ .cur = 1 };
    defer m.deinit(gpa);
    try m.marks.append(gpa, .{ .node = 3, .kind = .named, .time_ms = -5, .name = .from("Mix v2") });
    try m.marks.append(gpa, .{ .node = 0, .kind = .session, .time_ms = 1_765_000_000_000 });
    try m.branches.append(gpa, .{ .name = .from("Song"), .kind = .main, .base = 0, .tip = 2 });
    try m.branches.append(gpa, .{ .name = .from("Song v2"), .kind = .save_as, .base = 2, .tip = 4, .time_ms = 9 });
    var out: Buf = .empty;
    defer out.deinit(gpa);
    try m.encode(gpa, &out);
    var p: usize = 0;
    var d = try Meta.decode(gpa, out.items, &p, out.items.len);
    defer d.deinit(gpa);
    try std.testing.expectEqual(out.items.len, p);
    try std.testing.expectEqual(@as(u32, 1), d.cur);
    try std.testing.expectEqualStrings("Mix v2", d.marks.items[0].name.slice());
    try std.testing.expectEqual(@as(i64, -5), d.marks.items[0].time_ms);
    try std.testing.expectEqual(@as(i64, 1_765_000_000_000), d.marks.items[1].time_ms);
    try std.testing.expectEqualStrings("Song v2", d.branches.items[1].name.slice());
    try std.testing.expectEqual(@as(u32, 4), d.branches.items[1].tip);
    var nb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Song 2", d.uniqueName("Song", &nb));
    try std.testing.expectEqualStrings("Other", d.uniqueName("Other", &nb));
    // truncated input is corrupt, never a crash
    var q: usize = 0;
    try std.testing.expectError(error.Corrupt, Meta.decode(gpa, out.items[0 .. out.items.len - 3], &q, out.items.len - 3));
}

fn enumOf(comptime E: type, v: u32) ?E {
    inline for (std.meta.fields(E)) |f| if (f.value == v) return @enumFromInt(f.value);
    return null;
}
