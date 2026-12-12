//! R27 H3 / D131: the History panel's graph, built from the DAG and its milestones/branches.
//! Pure data (no drawing): one lane per line through the DAG (the main branch first, then every
//! other branch in creation order, then unnamed side lines: steps that were undone and then
//! edited past), each node's lane and display time, which nodes are milestones (large markers)
//! and which are individual actions (small dots that fold into the segment between two
//! milestones), and the time axis.
//!
//! Display time is wall-clock time with long pauses shortened (a gap over `gap_cap_ms` is drawn
//! as `gap_draw_ms` with a break mark that says how long it really was) and a minimum spacing
//! (steps recorded within the same moment stay apart).
const std = @import("std");
const hroot = @import("root.zig");
const meta = @import("meta.zig");
const Allocator = std.mem.Allocator;
const nil = meta.nil;

pub const gap_cap_ms: i64 = 10 * 60 * 1000;
pub const gap_draw_ms: i64 = 90 * 1000;
pub const min_step_ms: i64 = 400;

/// Why a node is a milestone (bits).
pub const Flag = struct {
    pub const root: u16 = 1 << 0;
    pub const head: u16 = 1 << 1;
    pub const save: u16 = 1 << 2;
    pub const named: u16 = 1 << 3;
    pub const session: u16 = 1 << 4;
    pub const save_as: u16 = 1 << 5;
    pub const copy: u16 = 1 << 6;
    pub const recovered: u16 = 1 << 7;
    pub const fork: u16 = 1 << 8; // several children
    pub const merge: u16 = 1 << 9; // two parents
    pub const tip: u16 = 1 << 10; // a branch tip
    pub const base: u16 = 1 << 11; // a branch leaves here
    pub const lane_end: u16 = 1 << 12; // first / last step of a side line
    pub const link: u16 = 1 << 13; // D132: a linked project (origin / copy) parts here

    pub fn ofMark(k: meta.MarkKind) u16 {
        return switch (k) {
            .save => save,
            .named => named,
            .session => session,
            .save_as => save_as,
            .copy => copy,
            .recovered => recovered,
        };
    }
    /// Flags that make a node a milestone the user cares about (not only a lane end).
    pub const big: u16 = root | save | named | session | save_as | copy | recovered | fork | merge | tip | base | link;
};

pub const GNode = struct {
    parent: u32 = nil,
    merge: u32 = nil,
    lane: u16 = 0,
    flags: u16 = 0,
    silent: bool = false,
    time_ms: i64 = 0,
    /// Display time (pauses shortened), ms from the root.
    x_ms: i64 = 0,
    /// Index into `marks` of its first milestone with a name (or nil).
    mark: u32 = nil,
    label: [24]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn milestone(n: GNode) bool {
        return n.flags & (Flag.big | Flag.head | Flag.lane_end) != 0;
    }
    pub fn labelSlice(n: *const GNode) []const u8 {
        return n.label[0..n.label_len];
    }
};

pub const Lane = struct {
    /// Branch index, or nil for an unnamed side line.
    branch: u32 = nil,
    /// Its nodes, oldest first (path order); empty for a branch that has no step of its own
    /// yet (a Save a Copy, a Save As before the next edit): a stub at `from`.
    nodes: []u32 = &.{},
    /// The node it leaves from (nil for lane 0).
    from: u32 = nil,
    /// Row (0 = the main line; side lines below it).
    row: u16 = 0,
};

/// A stretch of actions between two milestones of one lane (`a`, `b` = node ids; `a` = nil:
/// from the lane's fork point).
pub const Segment = struct { lane: u16, a: u32, b: u32, actions: u32, first: u32, last: u32 };

/// A shortened pause on the time axis: at display time `x_ms`, really `real_ms` long.
pub const Break = struct { x_ms: i64, real_ms: i64 };

pub const Graph = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []GNode = &.{},
    lanes: []Lane = &.{},
    segments: []Segment = &.{},
    breaks: []Break = &.{},
    marks: []meta.Mark = &.{},
    branches: []meta.Branch = &.{},
    /// D132: links to other projects (origin, copies), drawn as markers at `node`.
    links: []meta.Link = &.{},
    cur: u32 = 0,
    head: u32 = 0,
    saved: u32 = nil,
    rows: u16 = 1,
    /// Display time span.
    x_max_ms: i64 = 0,
    gen: u64 = 0,

    pub fn deinit(g: *Graph) void {
        g.arena.deinit();
    }

    /// Wall-clock time at display time `x` (interpolated between the nodes around it).
    pub fn realAt(g: *const Graph, x: i64) i64 {
        if (g.nodes.len == 0) return 0;
        var lo: usize = 0;
        var hi: usize = g.nodes.len - 1;
        if (x <= g.nodes[0].x_ms) return g.nodes[0].time_ms + (x - g.nodes[0].x_ms);
        if (x >= g.nodes[hi].x_ms) return g.nodes[hi].time_ms + (x - g.nodes[hi].x_ms);
        while (hi - lo > 1) {
            const m = (lo + hi) / 2;
            if (g.nodes[m].x_ms <= x) lo = m else hi = m;
        }
        const a = g.nodes[lo];
        const b = g.nodes[hi];
        const dx = b.x_ms - a.x_ms;
        if (dx <= 0) return a.time_ms;
        const dt = b.time_ms - a.time_ms;
        return a.time_ms + @divTrunc((x - a.x_ms) * dt, dx);
    }

    /// Steps that are not silent (what the panel counts as actions).
    pub fn stepCount(g: *const Graph) usize {
        var n: usize = 0;
        for (g.nodes) |x| n += @intFromBool(!x.silent);
        return n;
    }

    /// The lane's name for display.
    pub fn laneName(g: *const Graph, li: usize) []const u8 {
        const l = g.lanes[li];
        if (l.branch != nil and l.branch < g.branches.len) return g.branches[l.branch].name.slice();
        return "";
    }
};

pub fn build(gpa: Allocator, h: *const hroot.History) !Graph {
    var g: Graph = .{ .arena = .init(gpa), .gen = h.gen };
    errdefer g.deinit();
    const a = g.arena.allocator();
    const t = h.tree orelse return g;
    const N = t.nodes.items.len;
    g.head = t.head;
    g.saved = h.saved;
    g.cur = h.meta.cur;
    g.marks = try a.dupe(meta.Mark, h.meta.marks.items);
    g.branches = try a.dupe(meta.Branch, h.meta.branches.items);
    g.links = try a.dupe(meta.Link, h.meta.links.items);
    const nodes = try a.alloc(GNode, N);
    g.nodes = nodes;
    const kids = try gpa.alloc(u32, N);
    defer gpa.free(kids);
    @memset(kids, 0);
    // nodes, display time
    var x: i64 = 0;
    var brk: std.ArrayList(Break) = .empty;
    for (t.nodes.items, 0..) |n, i| {
        nodes[i] = .{ .parent = n.parent, .merge = n.merge, .silent = n.silent, .time_ms = n.time_ms, .label = n.label, .label_len = n.label_len };
        if (i > 0) {
            const gap = n.time_ms - t.nodes.items[i - 1].time_ms;
            if (gap > gap_cap_ms) {
                try brk.append(a, .{ .x_ms = x + @divTrunc(gap_draw_ms, 2), .real_ms = gap });
                x += gap_draw_ms;
            } else x += @max(min_step_ms, gap);
        }
        nodes[i].x_ms = x;
        if (n.parent != nil) kids[n.parent] += 1;
        if (n.merge != nil) nodes[i].flags |= Flag.merge;
    }
    g.breaks = brk.items;
    g.x_max_ms = x;
    nodes[0].flags |= Flag.root;
    if (t.head < N) nodes[t.head].flags |= Flag.head;
    for (kids, 0..) |k, i| if (k > 1) {
        nodes[i].flags |= Flag.fork;
    };
    for (g.marks, 0..) |m, mi| if (m.node < N) {
        nodes[m.node].flags |= Flag.ofMark(m.kind);
        const cur = nodes[m.node].mark;
        // the name a node shows: a named version's, else the first mark with a name
        if (m.name.n > 0 and (cur == nil or (m.kind == .named and g.marks[cur].kind != .named))) nodes[m.node].mark = @intCast(mi);
    };
    for (g.links) |l| if (l.node < N) {
        nodes[l.node].flags |= Flag.link;
    };
    for (g.branches) |b| {
        if (b.tip < N) nodes[b.tip].flags |= Flag.tip;
        if (b.base < N and b.base != 0) nodes[b.base].flags |= Flag.base;
    }
    // lanes: the main branch, the other branches, then unnamed leaves
    const assigned = try gpa.alloc(bool, N);
    defer gpa.free(assigned);
    @memset(assigned, false);
    var lanes: std.ArrayList(Lane) = .empty;
    var path: std.ArrayList(u32) = .empty;
    defer path.deinit(gpa);
    const S = struct {
        fn lane(al: Allocator, gp: Allocator, nds: []GNode, asg: []bool, pth: *std.ArrayList(u32), tip: u32, branch: u32, li: u16) !Lane {
            pth.clearRetainingCapacity();
            var y = tip;
            while (y != nil and !asg[y]) : (y = nds[y].parent) try pth.append(gp, y);
            std.mem.reverse(u32, pth.items);
            for (pth.items) |id| {
                asg[id] = true;
                nds[id].lane = li;
            }
            return .{ .branch = branch, .nodes = try al.dupe(u32, pth.items), .from = y };
        }
    };
    if (g.branches.len == 0) {
        try lanes.append(a, try S.lane(a, gpa, nodes, assigned, &path, t.head, nil, 0));
    } else for (g.branches, 0..) |b, bi| {
        if (b.tip >= N) continue;
        var l = try S.lane(a, gpa, nodes, assigned, &path, b.tip, @intCast(bi), @intCast(lanes.items.len));
        if (l.nodes.len == 0) l.from = b.base; // a stub where the branch starts
        try lanes.append(a, l);
    }
    // the main lane holds the root even when no branch reaches back to it (cannot happen with
    // a main branch, but keep the graph whole)
    for (0..N) |i| {
        const leaf = kids[i] == 0;
        if (!assigned[i] and leaf) try lanes.append(a, try S.lane(a, gpa, nodes, assigned, &path, @intCast(i), nil, @intCast(lanes.items.len)));
    }
    g.lanes = lanes.items;
    for (g.lanes, 0..) |*l, li| {
        l.row = @intCast(li);
        if (li > 0 and l.nodes.len > 0) {
            nodes[l.nodes[0]].flags |= Flag.lane_end;
            nodes[l.nodes[l.nodes.len - 1]].flags |= Flag.lane_end;
        }
    }
    g.rows = @intCast(@max(1, g.lanes.len));
    // segments: actions between consecutive milestones of each lane
    var segs: std.ArrayList(Segment) = .empty;
    for (g.lanes, 0..) |l, li| {
        var prev: u32 = l.from;
        var count: u32 = 0;
        var first: u32 = nil;
        var last: u32 = nil;
        for (l.nodes) |id| {
            const n = nodes[id];
            if (n.milestone()) {
                if (count > 0) try segs.append(a, .{ .lane = @intCast(li), .a = prev, .b = id, .actions = count, .first = first, .last = last });
                prev = id;
                count = 0;
                first = nil;
            } else if (!n.silent) {
                if (first == nil) first = id;
                last = id;
                count += 1;
            }
        }
        if (count > 0) try segs.append(a, .{ .lane = @intCast(li), .a = prev, .b = nil, .actions = count, .first = first, .last = last });
    }
    g.segments = segs.items;
    return g;
}

test "graph: lanes for branches, unnamed side lines, milestones and segments" {
    const gpa = std.testing.allocator;
    const core = @import("../root.zig");
    const P = core.project;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    var h: hroot.History = .{};
    defer h.deinit(gpa);
    const clock = struct {
        var now: i64 = 1_000_000;
        fn f() i64 {
            now += 1000;
            return now;
        }
    };
    h.clock = clock.f;
    // main: 6 steps, a save after 3
    var ids: [6]core.Id = undefined;
    for (0..6) |i| {
        ids[i] = (try h.do(gpa, &p, .{ .add_track = .{ .name = P.Name.from("t") } }, 0)).created;
        if (i == 2) try h.markSaved(gpa, &p);
    }
    // undo twice, edit: the two undone steps become an unnamed side line
    _ = try h.undo(gpa, &p);
    _ = try h.undo(gpa, &p);
    _ = try h.do(gpa, &p, .{ .set_track_gain = .{ .track = ids[0], .db = -3 } }, 0);
    // Save As "B": the main line ends here, B goes on; a long pause, then 3 steps on B
    _ = try h.saveAsBranch(gpa, &p, "B");
    clock.now += 2 * 3600 * 1000;
    for (0..3) |_| _ = try h.do(gpa, &p, .{ .set_track_gain = .{ .track = ids[1], .db = -1 } }, 0);
    _ = try h.copyBranch(gpa, &p, "B copy");
    var g = try build(gpa, &h);
    defer g.deinit();
    // lanes: main ("Untitled"), B, the copy stub, the unnamed side line
    try std.testing.expectEqual(@as(usize, 4), g.lanes.len);
    try std.testing.expectEqual(@as(u32, 0), g.lanes[0].branch);
    try std.testing.expectEqual(@as(u32, 1), g.lanes[1].branch);
    try std.testing.expectEqual(@as(usize, 3), g.lanes[1].nodes.len);
    try std.testing.expectEqual(@as(usize, 0), g.lanes[2].nodes.len); // copy: a stub
    try std.testing.expectEqual(g.head, g.lanes[2].from);
    try std.testing.expectEqual(nil, g.lanes[3].branch);
    try std.testing.expectEqual(@as(usize, 2), g.lanes[3].nodes.len);
    try std.testing.expect(g.nodes[g.lanes[3].from].flags & Flag.fork != 0);
    // the save, the Save As base, the head are milestones
    try std.testing.expect(g.nodes[3].flags & Flag.save != 0);
    try std.testing.expect(g.nodes[g.head].flags & Flag.head != 0);
    try std.testing.expect(g.nodes[g.lanes[1].from].flags & Flag.save_as != 0);
    // one pause over 10 min: a break; display span far below the wall-clock span
    try std.testing.expectEqual(@as(usize, 1), g.breaks.len);
    try std.testing.expect(g.x_max_ms < 10 * 60 * 1000);
    try std.testing.expect(g.realAt(g.x_max_ms) - g.realAt(0) > 2 * 3600 * 1000);
    // segments count every action exactly once
    var acts: usize = 0;
    for (g.segments) |s| acts += s.actions;
    var mil: usize = 0;
    for (g.nodes) |n| mil += @intFromBool(n.milestone() or n.silent);
    try std.testing.expectEqual(g.nodes.len, acts + mil);
}
