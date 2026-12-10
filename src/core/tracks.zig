//! D121: track reordering and group tracks as in Live (clean-room, after the Live 12 manual:
//! §6.1 item 11 and §18.2 "Arranging Tracks", §18.3 "Group Tracks", §42.19 "Commands for Tracks").
//!
//! Every operation here is a list of plain `Command`s sent through an applier (`a.apply(cmd)`,
//! `a.project()`), so the caller makes it one undo step (one coalesce key) and collab sees
//! ordinary edits. The plan is computed from the project as it is before the first command.
//!
//! Rules (the manual's, then ours where it says nothing):
//! - Dragging a selection drops it as one block: non-adjacent tracks close up (§18.2). A selected
//!   group carries its members; a member whose group is also selected moves with the group.
//! - Group members follow their group directly in the track list (Live draws them under it):
//!   after every move the list is rebuilt depth-first, so blocks stay together.
//! - Tracks stay above the returns, returns stay among the returns, Main stays last (§18.4 puts
//!   returns and Main at the bottom of the Arrangement).
//! - ⌘G (§18.3, §42.19 "Group Selected Tracks"): any audio / MIDI / group tracks; a new group track
//!   takes the place of the topmost selected track (inside that track's group, if any) and the
//!   selection moves into it, in order. Return and Main tracks cannot be grouped. The manual does
//!   not name the new track: it is called "Group" and takes the colour of the topmost track.
//! - ⇧⌘G "Ungroup Tracks": the group track goes; its members stay where they are, one level up.
const std = @import("std");
const P = @import("project.zig");

const Id = P.Id;
const Project = P.Project;
const Command = P.Command;
const none = P.none;

/// Where dragged tracks land: before the track at `gap` (an index in the current list; the list
/// length = at the end of their area), inside `parent` (`none` = top level).
pub const Drop = struct { gap: usize, parent: Id = none };

pub const Area = enum { tracks, returns, main };

pub fn area(role: P.TrackRole) Area {
    return switch (role) {
        .normal, .group => .tracks,
        .ret => .returns,
        .main => .main,
    };
}

/// `id` sits (at any depth) inside group `anc`.
pub fn isInside(p: *const Project, id: Id, anc: Id) bool {
    var up = if (p.trackIndex(id)) |i| p.tracks.items[i].parent else return false;
    var hops: usize = 0;
    while (up != none and hops <= p.tracks.items.len) : (hops += 1) {
        if (up == anc) return true;
        up = if (p.trackIndex(up)) |k| p.tracks.items[k].parent else return false;
    }
    return false;
}

/// [first, end) of the area `a` in the list (tracks: up to the first return / Main).
pub fn areaRange(p: *const Project, a: Area) [2]usize {
    var lo: usize = p.tracks.items.len;
    var hi: usize = 0;
    for (p.tracks.items, 0..) |t, i| if (area(t.role) == a) {
        lo = @min(lo, i);
        hi = i + 1;
    };
    if (lo > hi) { // empty area: where it would start
        const first_ret = for (p.tracks.items, 0..) |t, i| {
            if (t.role != .normal and t.role != .group) break i;
        } else p.tracks.items.len;
        const m = P.mainIndex(p) orelse p.tracks.items.len;
        return switch (a) {
            .tracks => .{ 0, 0 },
            .returns => .{ m, m },
            .main => .{ first_ret, first_ret },
        };
    }
    return .{ lo, hi };
}

/// End (exclusive) of track `i`'s block: the track and the members right under it.
pub fn blockEnd(p: *const Project, i: usize) usize {
    const id = p.tracks.items[i].id;
    var k = i + 1;
    while (k < p.tracks.items.len and isInside(p, p.tracks.items[k].id, id)) k += 1;
    return k;
}

/// The selection reduced to what moves as a unit, in list order: Main dropped, tracks whose
/// group is also selected dropped, only the area of the first (dragged) track kept.
pub fn roots(gpa: std.mem.Allocator, p: *const Project, ids: []const Id, lead: ?Id) ![]Id {
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    const lead_area: ?Area = if (lead) |l| (if (p.trackIndex(l)) |i| area(p.tracks.items[i].role) else null) else null;
    var first_area: ?Area = lead_area;
    for (p.tracks.items) |t| {
        if (std.mem.indexOfScalar(Id, ids, t.id) == null or t.role == .main) continue;
        if (first_area) |fa| {
            if (area(t.role) != fa) continue;
        } else first_area = area(t.role);
        var covered = false;
        for (ids) |o| if (o != t.id and isInside(p, t.id, o)) {
            covered = true;
            break;
        };
        if (!covered) try out.append(gpa, t.id);
    }
    return out.toOwnedSlice(gpa);
}

fn moving(p: *const Project, rs: []const Id, id: Id) bool {
    for (rs) |r| if (r == id or isInside(p, id, r)) return true;
    return false;
}

/// The drop is allowed: the target group is not being moved (nor inside what moves), returns
/// only move among returns, tracks never below the returns.
pub fn dropOk(p: *const Project, rs: []const Id, d: Drop) bool {
    if (rs.len == 0) return false;
    const a = area(p.tracks.items[p.trackIndex(rs[0]) orelse return false].role);
    if (d.parent != none) {
        if (a != .tracks) return false;
        const gi = p.trackIndex(d.parent) orelse return false;
        if (p.tracks.items[gi].role != .group or moving(p, rs, d.parent)) return false;
    }
    const r = areaRange(p, a);
    if (d.gap < r[0] or d.gap > r[1]) return false;
    return true;
}

/// The new order (ids) and each moving root's parent, or null when nothing would change.
pub const Plan = struct {
    order: []Id,
    parents: []Id, // per entry of `order`

    pub fn deinit(pl: *Plan, gpa: std.mem.Allocator) void {
        gpa.free(pl.order);
        gpa.free(pl.parents);
    }
};

pub fn plan(gpa: std.mem.Allocator, p: *const Project, rs: []const Id, d: Drop) !?Plan {
    if (!dropOk(p, rs, d)) return null;
    const n = p.tracks.items.len;
    var rest: std.ArrayList(Id) = .empty;
    defer rest.deinit(gpa);
    var mv: std.ArrayList(Id) = .empty;
    defer mv.deinit(gpa);
    var pos: usize = 0;
    for (p.tracks.items, 0..) |t, i| {
        if (moving(p, rs, t.id)) {
            try mv.append(gpa, t.id);
        } else {
            if (i < d.gap) pos += 1;
            try rest.append(gpa, t.id);
        }
    }
    // the moving block: each root followed by its members (in list order)
    var block: std.ArrayList(Id) = .empty;
    defer block.deinit(gpa);
    for (rs) |r| {
        try block.append(gpa, r);
        for (mv.items) |id| if (isInside(p, id, r)) try block.append(gpa, id);
    }
    try rest.insertSlice(gpa, pos, block.items);
    // parents after the move
    const par = try gpa.alloc(Id, n);
    defer gpa.free(par);
    for (rest.items, 0..) |id, k| {
        const t = &p.tracks.items[p.trackIndex(id).?];
        par[k] = if (std.mem.indexOfScalar(Id, rs, id) != null) d.parent else t.parent;
    }
    // depth-first rebuild: every group's members directly under it
    const order = try gpa.alloc(Id, n);
    errdefer gpa.free(order);
    const parents = try gpa.alloc(Id, n);
    errdefer gpa.free(parents);
    var len: usize = 0;
    const Walk = struct {
        fn go(ids: []const Id, pr: []const Id, under: Id, o: []Id, op: []Id, l: *usize, depth: usize) void {
            if (depth > ids.len) return;
            for (ids, 0..) |id, k| {
                if (pr[k] != under) continue;
                o[l.*] = id;
                op[l.*] = pr[k];
                l.* += 1;
                go(ids, pr, id, o, op, l, depth + 1);
            }
        }
    };
    // top level: tracks whose parent is none or is not in the list (stale)
    for (rest.items, 0..) |id, k| {
        const top = par[k] == none or std.mem.indexOfScalar(Id, rest.items, par[k]) == null;
        if (!top) continue;
        order[len] = id;
        parents[len] = par[k];
        len += 1;
        Walk.go(rest.items, par, id, order, parents, &len, 0);
    }
    if (len != n) { // a cycle (merged collab state): keep the list as it is
        gpa.free(order);
        gpa.free(parents);
        return null;
    }
    var same = true;
    for (p.tracks.items, 0..) |t, k| {
        if (t.id != order[k] or t.parent != parents[k]) same = false;
    }
    if (same) {
        gpa.free(order);
        gpa.free(parents);
        return null;
    }
    return .{ .order = order, .parents = parents };
}

/// Emit the commands that turn `p` into `pl`: parent changes, then `move_track`s.
fn emit(a: anytype, gpa: std.mem.Allocator, p: *const Project, pl: Plan) !void {
    for (pl.order, pl.parents) |id, par| {
        const t = &p.tracks.items[p.trackIndex(id).?];
        if (t.parent != par) _ = try a.apply(.{ .set_track_parent = .{ .track = id, .parent = par } });
    }
    var cur = try gpa.alloc(Id, p.tracks.items.len);
    defer gpa.free(cur);
    for (p.tracks.items, 0..) |t, k| cur[k] = t.id;
    for (pl.order, 0..) |id, k| {
        if (cur[k] == id) continue;
        const j = std.mem.indexOfScalar(Id, cur, id).?;
        _ = try a.apply(.{ .move_track = .{ .track = id, .index = @intCast(k) } });
        std.mem.copyBackwards(Id, cur[k + 1 .. j + 1], cur[k..j]);
        cur[k] = id;
    }
}

/// Move the selection `ids` (dragged by `lead`) to `d`. False when nothing changes.
pub fn move(a: anytype, gpa: std.mem.Allocator, ids: []const Id, lead: ?Id, d: Drop) !bool {
    const p = a.project();
    const rs = try roots(gpa, p, ids, lead);
    defer gpa.free(rs);
    var pl = (try plan(gpa, p, rs, d)) orelse return false;
    defer pl.deinit(gpa);
    try emit(a, gpa, p, pl);
    return true;
}

/// ⌘G: a new group track holding the selection (see the file comment). Returns its id, or
/// null when nothing in `ids` can be grouped.
pub fn group(a: anytype, gpa: std.mem.Allocator, ids: []const Id) !?Id {
    const p0 = a.project();
    var ok: std.ArrayList(Id) = .empty;
    defer ok.deinit(gpa);
    for (ids) |id| if (p0.trackIndex(id)) |i| if (area(p0.tracks.items[i].role) == .tracks) try ok.append(gpa, id);
    const rs = try roots(gpa, p0, ok.items, null);
    defer gpa.free(rs);
    if (rs.len == 0) return null;
    const top = p0.tracks.items[p0.trackIndex(rs[0]).?];
    const at = p0.trackIndex(rs[0]).?;
    const g = (try a.apply(.{ .add_track = .{ .name = P.Name.from("Group"), .color = top.color, .index = @intCast(at) } })).created;
    _ = try a.apply(.{ .set_track_role = .{ .track = g, .role = .group } });
    if (top.parent != none) _ = try a.apply(.{ .set_track_parent = .{ .track = g, .parent = top.parent } });
    const p = a.project();
    var pl = (try plan(gpa, p, rs, .{ .gap = at + 1, .parent = g })) orelse return g;
    defer pl.deinit(gpa);
    try emit(a, gpa, p, pl);
    return g;
}

/// ⇧⌘G: remove each selected group track; its members stay in place, one level up. Returns
/// how many groups went.
pub fn ungroup(a: anytype, ids: []const Id) !usize {
    var n: usize = 0;
    for (ids) |id| {
        const p = a.project();
        const i = p.trackIndex(id) orelse continue;
        if (p.tracks.items[i].role != .group) continue;
        _ = try a.apply(.{ .remove_track = .{ .track = id } }); // members go to its parent
        n += 1;
    }
    return n;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

const TA = struct {
    gpa: std.mem.Allocator,
    p: *Project,
    h: *P.History,
    pub fn apply(s: TA, c: Command) !P.Applied {
        return s.h.do(s.gpa, s.p, c, 0x7121);
    }
    pub fn project(s: TA) *const Project {
        return s.p;
    }
};

fn fixture(gpa: std.mem.Allocator, p: *Project, ids: *[6]Id) !void {
    _ = try P.ensureMain(p, gpa);
    for (0..5) |i| {
        var b: [8]u8 = undefined;
        ids[i] = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})) } })).created;
    }
    ids[5] = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A Return") } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = ids[5], .role = .ret } });
}

fn names(p: *const Project, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (p.tracks.items, 0..) |t, k| {
        if (k > 0) w.writeAll(" ") catch {};
        const d = p.trackDepth(t.id);
        for (0..d) |_| w.writeAll(">") catch {};
        w.writeAll(t.name.slice()) catch {};
    }
    return w.buffered();
}

test "D121 move: a non-adjacent selection closes up at the drop, one undo step, Main last" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    var ids: [6]Id = undefined;
    try fixture(gpa, &p, &ids);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    var b: [128]u8 = undefined;
    try testing.expectEqualStrings("T0 T1 T2 T3 T4 A Return Main", names(&p, &b));
    // T0 and T3 dragged below T4
    try testing.expect(try move(a, gpa, &.{ ids[0], ids[3] }, ids[0], .{ .gap = 5 }));
    try testing.expectEqualStrings("T1 T2 T4 T0 T3 A Return Main", names(&p, &b));
    try testing.expectEqual(@as(usize, 1), h.undo_stack.items.len);
    _ = try h.undo(gpa, &p);
    try testing.expectEqualStrings("T0 T1 T2 T3 T4 A Return Main", names(&p, &b));
    // tracks cannot go below the returns; returns cannot go among tracks
    try testing.expect(!try move(a, gpa, &.{ids[1]}, ids[1], .{ .gap = 6 }));
    try testing.expect(!try move(a, gpa, &.{ids[5]}, ids[5], .{ .gap = 0 }));
    // to the top
    try testing.expect(try move(a, gpa, &.{ids[4]}, ids[4], .{ .gap = 0 }));
    try testing.expectEqualStrings("T4 T0 T1 T2 T3 A Return Main", names(&p, &b));
}

test "D121 group / ungroup / drag into and out of groups / nesting" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    var ids: [6]Id = undefined;
    try fixture(gpa, &p, &ids);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    var b: [128]u8 = undefined;
    // ⌘G on T1 and T3: the group takes T1's place, T3 closes up under it
    const g = (try group(a, gpa, &.{ ids[3], ids[1], ids[5] })).?;
    try testing.expectEqualStrings("T0 Group >T1 >T3 T2 T4 A Return Main", names(&p, &b));
    try testing.expectEqual(P.TrackRole.group, p.tracks.items[p.trackIndex(g).?].role);
    try testing.expectEqual(@as(usize, 1), h.undo_stack.items.len); // one undo step
    // drag T4 onto the group (into it, at its end)
    const gi = p.trackIndex(g).?;
    try testing.expect(try move(a, gpa, &.{ids[4]}, ids[4], .{ .gap = blockEnd(&p, gi), .parent = g }));
    try testing.expectEqualStrings("T0 Group >T1 >T3 >T4 T2 A Return Main", names(&p, &b));
    // drag T1 out of it, to the top
    try testing.expect(try move(a, gpa, &.{ids[1]}, ids[1], .{ .gap = 0 }));
    try testing.expectEqualStrings("T1 T0 Group >T3 >T4 T2 A Return Main", names(&p, &b));
    // the group moves with its members
    try testing.expect(try move(a, gpa, &.{g}, g, .{ .gap = 0 }));
    try testing.expectEqualStrings("Group >T3 >T4 T1 T0 T2 A Return Main", names(&p, &b));
    // nesting: group the group with T1 → a group around it
    const g2 = (try group(a, gpa, &.{ g, ids[1], ids[3] })).?;
    try testing.expectEqualStrings("Group >Group >>T3 >>T4 >T1 T0 T2 A Return Main", names(&p, &b));
    try testing.expectEqual(@as(usize, 2), p.trackDepth(ids[3]));
    try testing.expectEqual(g2, p.tracks.items[p.trackIndex(g).?].parent);
    // a group cannot be dropped inside itself
    try testing.expect(!try move(a, gpa, &.{g2}, g2, .{ .gap = 2, .parent = g }));
    // ⇧⌘G on the outer group: members stay, one level up
    try testing.expectEqual(@as(usize, 1), try ungroup(a, &.{g2}));
    try testing.expectEqualStrings("Group >T3 >T4 T1 T0 T2 A Return Main", names(&p, &b));
    try testing.expectEqual(@as(usize, 1), try ungroup(a, &.{ g, ids[0] }));
    try testing.expectEqualStrings("T3 T4 T1 T0 T2 A Return Main", names(&p, &b));
}
