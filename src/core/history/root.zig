//! R27 H1: the project history as an operations DAG (`tree.zig`) behind the API `core.History`
//! always had: `do` (apply + record, with a coalesce key), `undo`, `redo`.
//!
//! What the user sees is exactly the old linear undo: `undo_stack` / `redo_stack` hold the DAG
//! nodes that the old snapshot stacks held projects for, and move the same way (`do` pushes the
//! head and clears redo; `undo` / `redo` swap the head between the stacks). An edit after an undo
//! starts a fork inside the DAG; nothing is destroyed, but nothing shows it yet (H3).
//!
//! A change made to the Project outside `do` (media registered by io, a save fingerprinting
//! media, tests poking the Project) is folded in before the next step or move as a silent node:
//! the snapshot History restored such changes the same way (they belonged to the state the next
//! snapshot captured).
const std = @import("std");
const core = @import("../root.zig");
pub const doc = @import("doc.zig");
pub const store = @import("store.zig");
pub const tree = @import("tree.zig");
pub const persist = @import("persist.zig");
pub const meta = @import("meta.zig");
pub const graph = @import("graph.zig");
pub const merge = @import("merge.zig");
const P = core.project;
const Allocator = std.mem.Allocator;

pub const Tree = tree.Tree;
pub const Node = tree.Node;
pub const nil = tree.nil;
pub const Meta = meta.Meta;
pub const Mark = meta.Mark;
pub const Branch = meta.Branch;
pub const Link = meta.Link;

/// A panel action's "before" (H3: ⌘Z right after a jump, a branch switch, a fork or a name
/// undoes that action, as Photoshop's History panel does).
pub const MetaSnap = struct {
    head: u32,
    cur: u32,
    marks: []Mark,
    branches: []Branch,

    fn deinit(s: *MetaSnap, gpa: Allocator) void {
        gpa.free(s.marks);
        gpa.free(s.branches);
    }
};

pub const History = struct {
    /// DAG nodes to undo to, oldest first (`items.len` = undo depth).
    undo_stack: std.ArrayList(u32) = .empty,
    /// DAG nodes to redo to (the next redo last).
    redo_stack: std.ArrayList(u32) = .empty,
    /// D129: every step is kept (the old snapshot History kept 200).
    limit: usize = std.math.maxInt(usize),
    last_key: u64 = 0,
    /// Created on the first step (its root is the Project as it was then).
    tree: ?*Tree = null,
    /// Wall-clock ms for node times (the app sets it; 0 without).
    clock: ?*const fn () i64 = null,
    /// The node the project file on disk holds (set by `markSaved`), and the stacks then (a
    /// reopened project continues from there).
    saved: u32 = nil,
    saved_undo: std.ArrayList(u32) = .empty,
    saved_redo: std.ArrayList(u32) = .empty,
    /// The project file holds the state the tree's root will have (opened, not yet edited).
    saved_root: bool = false,
    /// Last move: how the Project was brought along, and how long it took.
    last_mode: doc.Mode = .none,
    last_ns: u64 = 0,
    /// H3 (D131): milestones and branches (persisted in refs.bin).
    meta: Meta = .{},
    /// The project's file name (the main branch is named after it).
    project_name: meta.Name = .from("Untitled"),
    /// Panel actions to undo / redo (cleared by any edit, undo or redo of the project).
    meta_undo: std.ArrayList(MetaSnap) = .empty,
    meta_redo: std.ArrayList(MetaSnap) = .empty,
    /// Bumped whenever the graph (nodes, head, milestones, branches) changes: the panel and the
    /// backup writer compare it.
    gen: u64 = 0,

    pub fn deinit(h: *History, gpa: Allocator) void {
        h.meta.deinit(gpa);
        h.clearMetaStacks(gpa);
        h.meta_undo.deinit(gpa);
        h.meta_redo.deinit(gpa);
        if (h.tree) |t| {
            t.deinit();
            gpa.destroy(t);
        }
        h.undo_stack.deinit(gpa);
        h.redo_stack.deinit(gpa);
        h.saved_undo.deinit(gpa);
        h.saved_redo.deinit(gpa);
        h.* = .{ .clock = h.clock, .project_name = h.project_name, .gen = h.gen +% 1 };
    }

    fn now(h: *const History) i64 {
        return if (h.clock) |c| c() else 0;
    }

    /// The tree, created from `p` on first use; then any change made to `p` outside History is
    /// folded in (a silent node), so the tree's head state equals `p`.
    pub fn attach(h: *History, gpa: Allocator, p: *const P.Project) !*Tree {
        if (h.tree) |t| {
            var fwd: doc.Buf = .empty;
            defer fwd.deinit(gpa);
            if (try t.diffNow(p, &fwd) > 0) {
                const par = t.head;
                const id = try t.recordOps(p, fwd.items, "outside change", h.now(), true);
                try h.recorded(gpa, par, id);
            }
            return t;
        }
        const t = try gpa.create(Tree);
        errdefer gpa.destroy(t);
        t.* = try Tree.init(gpa, p);
        t.nodes.items[0].time_ms = h.now();
        h.tree = t;
        if (h.saved_root) h.saved = 0;
        try h.ensureMain(gpa);
        h.gen +%= 1;
        return t;
    }

    /// Continue a loaded history (persist.zig) at its head (`.head`: crash recovery) or at the
    /// node the project file holds (`.saved`: reopening). Returns that node's Project (the
    /// caller owns it). The tree moves into `h`.
    pub fn adoptLoaded(h: *History, gpa: Allocator, l: *persist.Loaded, at: enum { head, saved }) !P.Project {
        const t = l.tree;
        var undo_ids = l.refs.undo;
        var redo_ids = l.refs.redo;
        if (at == .saved and l.refs.saved != nil) {
            if (l.refs.saved != t.head) try persist.seat(t, l.refs.saved);
            undo_ids = l.refs.saved_undo;
            redo_ids = l.refs.saved_redo;
        }
        var p = try t.materializeHead();
        errdefer p.deinit(gpa);
        try t.resync(&p);
        const clock = h.clock;
        h.deinit(gpa);
        h.clock = clock;
        try h.undo_stack.appendSlice(gpa, undo_ids);
        try h.redo_stack.appendSlice(gpa, redo_ids);
        h.saved = l.refs.saved;
        try h.saved_undo.appendSlice(gpa, l.refs.saved_undo);
        try h.saved_redo.appendSlice(gpa, l.refs.saved_redo);
        h.tree = t;
        l.tree_owned = false;
        h.meta = l.refs.meta;
        l.refs.meta = .{};
        try h.ensureMain(gpa);
        h.followMove(false);
        return p;
    }

    /// A step's name: its command's, except copies made by an ⌥-drag (Live: Alt/Option copies).
    fn cmdLabel(cmd: P.Command) []const u8 {
        return switch (cmd) {
            .set_clip_slot => |a| if (a.copy) "duplicate_clip" else "set_clip_slot",
            .swap_pads => |a| if (a.copy) "copy_pad" else "swap_pads",
            // D142 Specimen Lab snapshot slots
            .specimen_slot => |a| switch (a.op) {
                .store => "store_specimen",
                .recall => "recall_specimen",
                .clear => "clear_specimen_slot",
            },
            else => @tagName(cmd),
        };
    }

    /// `coalesce` = 0 always makes a new undo step.
    pub fn do(h: *History, gpa: Allocator, p: *P.Project, cmd: P.Command, coalesce: u64) P.ApplyError!P.Applied {
        const t = h.attach(gpa, p) catch |e| return mapErr(h, e);
        const coalesced = coalesce != 0 and coalesce == h.last_key and h.undo_stack.items.len > 0;
        const r = try p.apply(gpa, cmd);
        if (coalesced) {
            t.amend(p) catch |e| return mapErr(h, e);
        } else {
            const before = t.head;
            h.undo_stack.ensureUnusedCapacity(gpa, 1) catch return error.OutOfMemory;
            const id = t.record(p, cmdLabel(cmd), h.now(), false) catch |e| return mapErr(h, e);
            h.undo_stack.appendAssumeCapacity(before);
            h.recorded(gpa, before, id) catch return error.OutOfMemory;
        }
        h.clearMetaStacks(gpa);
        h.gen +%= 1;
        h.redo_stack.clearRetainingCapacity();
        h.last_key = coalesce;
        return r;
    }

    /// The newest step was made under `key` (an op of several commands, e.g. an ⌥-drag copy):
    /// name it `label` instead of after its first command. Nothing when another step came since.
    pub fn labelLast(h: *History, key: u64, label: []const u8) void {
        if (key == 0 or key != h.last_key or h.undo_stack.items.len == 0) return;
        const t = h.tree orelse return;
        t.relabelHead(label);
        h.gen +%= 1;
    }

    fn mapErr(h: *History, e: anyerror) P.ApplyError {
        // the tree no longer knows the Project for sure: the next step diffs the whole project
        if (h.tree) |t| t.invalidate();
        std.log.err("history: {t}", .{e});
        return switch (e) {
            error.NotFound => error.NotFound,
            error.BadValue => error.BadValue,
            else => error.OutOfMemory,
        };
    }

    /// Right after a History-panel action (jump, branch switch, fork, name), that action is
    /// undone; otherwise the step before the head on this line (tree undo: ⌘Z = parent).
    pub fn undo(h: *History, gpa: Allocator, p: *P.Project) !bool {
        if (h.tree == null) return false;
        if (h.meta_undo.items.len > 0) return h.metaStep(gpa, p, .undo);
        return h.step(gpa, p, .undo);
    }

    pub fn redo(h: *History, gpa: Allocator, p: *P.Project) !bool {
        if (h.tree == null) return false;
        if (h.meta_redo.items.len > 0) return h.metaStep(gpa, p, .redo);
        return h.step(gpa, p, .redo);
    }

    fn step(h: *History, gpa: Allocator, p: *P.Project, dir: enum { undo, redo }) !bool {
        const from = if (dir == .undo) &h.undo_stack else &h.redo_stack;
        const to = if (dir == .undo) &h.redo_stack else &h.undo_stack;
        if (from.items.len == 0) return false;
        const t = try h.attach(gpa, p);
        try to.ensureUnusedCapacity(gpa, 1);
        const from_node = t.head; // after folding outside changes in: the state to come back to
        const target = from.items[from.items.len - 1];
        const t0 = core.rt.clockNs(8);
        const rev = p.revision;
        const st = try t.jump(target, p);
        _ = from.pop();
        to.appendAssumeCapacity(from_node);
        p.revision = rev + 1;
        h.last_key = 0;
        h.last_mode = st.mode;
        h.last_ns = core.rt.clockNs(8) - t0;
        h.followMove(false);
        h.clearMetaStacks(gpa);
        h.gen +%= 1;
        return true;
    }

    /// The project file now holds `p` (a save): fold outside changes in and remember the node.
    pub fn markSaved(h: *History, gpa: Allocator, p: *const P.Project) !void {
        const t = try h.attach(gpa, p);
        h.saved = t.head;
        h.saved_undo.clearRetainingCapacity();
        try h.saved_undo.appendSlice(gpa, h.undo_stack.items);
        h.saved_redo.clearRetainingCapacity();
        try h.saved_redo.appendSlice(gpa, h.redo_stack.items);
        if (h.meta.markAt(t.head, .save) == null) try h.meta.marks.append(gpa, .{ .node = t.head, .kind = .save, .time_ms = h.now() });
        h.clearMetaStacks(gpa);
        h.gen +%= 1;
    }

    // ------------------------------------------------------------ H3: milestones, branches

    /// The main branch exists once there is a tree (named after the project file).
    fn ensureMain(h: *History, gpa: Allocator) !void {
        h.ensureId();
        if (h.meta.branches.items.len > 0) return;
        const t = h.tree orelse return;
        try h.meta.branches.append(gpa, .{ .name = h.project_name, .kind = .main, .base = 0, .tip = t.head, .time_ms = if (t.nodes.items.len > 0) t.nodes.items[0].time_ms else 0 });
        h.meta.cur = 0;
    }

    /// D132: the project's id (made once, kept in refs.bin).
    pub fn ensureId(h: *History) void {
        if (!std.mem.eql(u8, &h.meta.id, &meta.no_id)) return;
        var seed: [64]u8 = undefined;
        // no clock read here (a step's time must not depend on when the id was made)
        const t0: i64 = if (h.tree) |t| (if (t.nodes.items.len > 0) t.nodes.items[0].time_ms else 0) else 0;
        var nonce: u64 = 0;
        if (comptime @import("builtin").os.tag.isDarwin()) {
            std.c.arc4random_buf(std.mem.asBytes(&nonce), @sizeOf(u64));
        }
        const s = std.fmt.bufPrint(&seed, "{d}:{x}:{x}:{s}", .{ t0, @intFromPtr(h), nonce, h.project_name.slice() }) catch &seed;
        h.meta.id = meta.makeId(s);
    }

    /// A new id (Save As: the new file is a project of its own; the old file keeps the old id).
    pub fn renewId(h: *History) void {
        h.meta.id = meta.no_id;
        h.ensureId();
        h.gen +%= 1;
    }

    /// D132: record a link to another project (one per project and kind: an existing one is
    /// updated). Not a panel action (⌘Z does not undo it).
    pub fn addLink(h: *History, gpa: Allocator, l: Link) !u32 {
        h.gen +%= 1;
        if (h.meta.findLink(l.other, l.kind)) |i| {
            h.meta.links.items[i] = l;
            return i;
        }
        try h.meta.links.append(gpa, l);
        return @intCast(h.meta.links.items.len - 1);
    }

    /// The linked project was found at `path` (Locate, a search, or opened from there).
    pub fn setLinkPath(h: *History, idx: u32, path: []const u8) !void {
        if (idx >= h.meta.links.items.len) return error.NotFound;
        h.meta.links.items[idx].path = .from(path);
        h.gen +%= 1;
    }

    /// D133: media found again (`entries`: the media with their new file, size and hash) as
    /// ONE step of its own, labelled `label`: it shows on the graph as an action, ⌘Z undoes it.
    pub fn relinkStep(h: *History, gpa: Allocator, p: *P.Project, entries: []const P.Media, label: []const u8) !u32 {
        const t = try h.attach(gpa, p); // outside changes first: they are not part of this step
        for (entries) |e| try p.relinkMedia(e.id, e.path.slice(), e.sample_rate, e.channels, e.frames, e.bytes, e.hash);
        const before = t.head;
        try h.undo_stack.ensureUnusedCapacity(gpa, 1);
        const id = try t.record(p, label, h.now(), false);
        h.undo_stack.appendAssumeCapacity(before);
        try h.recorded(gpa, before, id);
        h.clearMetaStacks(gpa);
        h.redo_stack.clearRetainingCapacity();
        h.last_key = 0;
        h.gen +%= 1;
        return id;
    }

    /// D133: every media entry any step of the history holds (one per id and path: a media
    /// replaced by another file is there twice). The caller frees the slice.
    pub fn mediaEver(h: *History, gpa: Allocator) ![]P.Media {
        const t = h.tree orelse return gpa.alloc(P.Media, 0);
        return t.mediaEver(gpa);
    }

    /// `a` is `b` or one of its ancestors (first parents).
    pub fn ancestorOrSelf(h: *const History, a: u32, b_in: u32) bool {
        const t = h.tree orelse return false;
        if (a >= t.nodes.items.len or b_in >= t.nodes.items.len) return false;
        const da = t.nodes.items[a].depth;
        var b = b_in;
        while (b != nil and t.nodes.items[b].depth > da) b = t.nodes.items[b].parent;
        return b == a;
    }

    /// A step `id` was recorded on top of `parent`: the current branch's tip moves there when
    /// `parent` is on its line; from anywhere else a new branch starts ("Fork n").
    fn recorded(h: *History, gpa: Allocator, parent: u32, id: u32) !void {
        try h.ensureMain(gpa);
        if (h.meta.current()) |b| if (b.tip == parent or h.ancestorOrSelf(parent, b.tip)) {
            b.tip = id;
            return;
        };
        var nb: [64]u8 = undefined;
        var k: usize = 1;
        for (h.meta.branches.items) |b| k += @intFromBool(b.kind == .fork);
        const base = std.fmt.bufPrint(&nb, "Fork {d}", .{k}) catch "Fork";
        var ub: [64]u8 = undefined;
        try h.meta.branches.append(gpa, .{ .name = .from(h.meta.uniqueName(base, &ub)), .kind = .fork, .base = parent, .tip = id, .time_ms = h.now() });
        h.meta.cur = @intCast(h.meta.branches.items.len - 1);
    }

    /// After the head moved without a new step: the current branch follows it forward; when
    /// the head left its line, the branch whose line holds the head (nearest tip) is current.
    fn followMove(h: *History, prefer_tip: bool) void {
        const t = h.tree orelse return;
        const head = t.head;
        if (h.meta.current()) |b| {
            if (h.ancestorOrSelf(b.tip, head)) b.tip = head;
            if (b.tip == head) return;
        }
        // a jump onto a branch's tip (its end clicked): that branch (undo / redo keep theirs)
        if (prefer_tip) for (h.meta.branches.items, 0..) |b, i| if (b.tip == head and b.kind != .copy) {
            h.meta.cur = @intCast(i);
            return;
        };
        if (h.meta.current()) |b| if (h.ancestorOrSelf(head, b.tip)) return;
        var best: ?u32 = null;
        var best_d: u32 = nil;
        for (h.meta.branches.items, 0..) |b, i| if (h.ancestorOrSelf(head, b.tip)) {
            const d = t.nodes.items[b.tip].depth - t.nodes.items[head].depth;
            if (d < best_d) {
                best_d = d;
                best = @intCast(i);
            }
        };
        if (best) |i| h.meta.cur = i;
    }

    /// Undo / redo stacks for the head (after a jump): its ancestors (an ancestor whose child
    /// on the path is a silent node is skipped, as `do` records them), and the last-visited
    /// children below it.
    fn rebuildStacks(h: *History, gpa: Allocator) !void {
        const t = h.tree orelse return;
        const undo_ids = try persist.fallbackUndo(gpa, t, t.head);
        defer gpa.free(undo_ids);
        h.undo_stack.clearRetainingCapacity();
        try h.undo_stack.appendSlice(gpa, undo_ids);
        h.redo_stack.clearRetainingCapacity();
        var chain: std.ArrayList(u32) = .empty;
        defer chain.deinit(gpa);
        var x = t.nodes.items[t.head].last_child;
        var guard: usize = 0;
        while (x != nil and guard < t.nodes.items.len) : (guard += 1) {
            const nx = t.nodes.items[x].last_child;
            // the state a redo lands on: a node whose next step is not a silent one
            if (nx == nil or !t.nodes.items[nx].silent) try chain.append(gpa, x);
            x = nx;
        }
        std.mem.reverse(u32, chain.items);
        try h.redo_stack.appendSlice(gpa, chain.items);
    }

    fn snap(h: *History, gpa: Allocator) !MetaSnap {
        const marks = try gpa.dupe(Mark, h.meta.marks.items);
        errdefer gpa.free(marks);
        return .{ .head = h.headNode(), .cur = h.meta.cur, .marks = marks, .branches = try gpa.dupe(Branch, h.meta.branches.items) };
    }

    /// Before a panel action: remember the state for ⌘Z (a new action clears redo).
    fn pushMeta(h: *History, gpa: Allocator) !void {
        try h.meta_undo.ensureUnusedCapacity(gpa, 1);
        h.meta_undo.appendAssumeCapacity(try h.snap(gpa));
        for (h.meta_redo.items) |*x| x.deinit(gpa);
        h.meta_redo.clearRetainingCapacity();
    }

    /// Forget the panel actions ⌘Z would undo (the next ⌘Z is a project undo).
    pub fn clearPanelUndo(h: *History, gpa: Allocator) void {
        h.clearMetaStacks(gpa);
    }

    fn clearMetaStacks(h: *History, gpa: Allocator) void {
        for (h.meta_undo.items) |*x| x.deinit(gpa);
        for (h.meta_redo.items) |*x| x.deinit(gpa);
        h.meta_undo.clearRetainingCapacity();
        h.meta_redo.clearRetainingCapacity();
    }

    fn metaStep(h: *History, gpa: Allocator, p: *P.Project, dir: enum { undo, redo }) !bool {
        const from = if (dir == .undo) &h.meta_undo else &h.meta_redo;
        const to = if (dir == .undo) &h.meta_redo else &h.meta_undo;
        try to.ensureUnusedCapacity(gpa, 1);
        var now_s = try h.snap(gpa);
        errdefer now_s.deinit(gpa);
        var s = from.pop().?;
        defer s.deinit(gpa);
        try h.moveTo(gpa, p, s.head);
        h.meta.marks.clearRetainingCapacity();
        try h.meta.marks.appendSlice(gpa, s.marks);
        h.meta.branches.clearRetainingCapacity();
        try h.meta.branches.appendSlice(gpa, s.branches);
        h.meta.cur = @min(s.cur, @as(u32, @intCast(h.meta.branches.items.len -| 1)));
        to.appendAssumeCapacity(now_s);
        h.gen +%= 1;
        return true;
    }

    /// Move the head (and the live Project) to `node`; the stacks follow. No meta record.
    fn moveTo(h: *History, gpa: Allocator, p: *P.Project, node: u32) !void {
        const t = try h.attach(gpa, p);
        if (node >= t.nodes.items.len) return error.NotFound;
        if (node != t.head) {
            const t0 = core.rt.clockNs(8);
            const rev = p.revision;
            const st = try t.jump(node, p);
            p.revision = rev + 1;
            h.last_mode = st.mode;
            h.last_ns = core.rt.clockNs(8) - t0;
        }
        h.last_key = 0;
        try h.rebuildStacks(gpa);
        h.gen +%= 1;
    }

    /// History panel click / MCP `history_jump`: the project becomes the state at `node` (the
    /// next edit continues from there; on another line it forks). ⌘Z right after it jumps back.
    pub fn jumpTo(h: *History, gpa: Allocator, p: *P.Project, node: u32) !void {
        const t = try h.attach(gpa, p);
        if (node >= t.nodes.items.len) return error.NotFound;
        if (node == t.head) return;
        try h.pushMeta(gpa);
        try h.moveTo(gpa, p, node);
        h.followMove(true);
    }

    /// ⌥⌘Z / ⇧⌥⌘Z: the state recorded just before / after the head's, in time order, across
    /// every branch (Vim's g- / g+). Silent nodes are passed over. False at either end.
    pub fn chrono(h: *History, gpa: Allocator, p: *P.Project, back: bool) !bool {
        const t = try h.attach(gpa, p);
        var x: i64 = t.head;
        const n: i64 = @intCast(t.nodes.items.len);
        while (true) {
            x += if (back) -1 else 1;
            if (x < 0 or x >= n) return false;
            if (!t.nodes.items[@intCast(x)].silent or x == 0) break;
        }
        try h.moveTo(gpa, p, @intCast(x));
        h.followMove(false);
        h.clearMetaStacks(gpa);
        return true;
    }

    /// Make branch `idx` current: the head goes to its tip.
    pub fn switchBranch(h: *History, gpa: Allocator, p: *P.Project, idx: u32) !void {
        _ = try h.attach(gpa, p);
        if (idx >= h.meta.branches.items.len) return error.NotFound;
        try h.pushMeta(gpa);
        h.meta.cur = idx;
        try h.moveTo(gpa, p, h.meta.branches.items[idx].tip);
    }

    /// Start a named branch at `node` and continue there (the next edit grows it).
    pub fn forkAt(h: *History, gpa: Allocator, p: *P.Project, node: u32, name: []const u8) !u32 {
        const t = try h.attach(gpa, p);
        if (node >= t.nodes.items.len) return error.NotFound;
        try h.pushMeta(gpa);
        var nb: [64]u8 = undefined;
        var ub: [64]u8 = undefined;
        var k: usize = 1;
        for (h.meta.branches.items) |b| k += @intFromBool(b.kind == .fork);
        const want = if (std.mem.trim(u8, name, " ").len > 0) std.mem.trim(u8, name, " ") else (std.fmt.bufPrint(&nb, "Fork {d}", .{k}) catch "Fork");
        try h.meta.branches.append(gpa, .{ .name = .from(h.meta.uniqueName(want, &ub)), .kind = .fork, .base = node, .tip = node, .time_ms = h.now() });
        h.meta.cur = @intCast(h.meta.branches.items.len - 1);
        try h.moveTo(gpa, p, node);
        return h.meta.cur;
    }

    /// Name the version at `node` (an empty name removes the name).
    pub fn nameNode(h: *History, gpa: Allocator, p: *P.Project, node: u32, name: []const u8) !void {
        const t = try h.attach(gpa, p);
        if (node >= t.nodes.items.len) return error.NotFound;
        try h.pushMeta(gpa);
        const nm = std.mem.trim(u8, name, " ");
        if (h.meta.markAt(node, .named)) |i| {
            if (nm.len == 0) _ = h.meta.marks.orderedRemove(i) else h.meta.marks.items[i].name = .from(nm);
        } else if (nm.len > 0) try h.meta.marks.append(gpa, .{ .node = node, .kind = .named, .time_ms = h.now(), .name = .from(nm) });
        h.gen +%= 1;
    }

    pub fn renameBranch(h: *History, gpa: Allocator, idx: u32, name: []const u8) !void {
        if (idx >= h.meta.branches.items.len) return error.NotFound;
        const nm = std.mem.trim(u8, name, " ");
        if (nm.len == 0) return error.BadValue;
        if (h.meta.findBranch(nm)) |o| if (o != idx) return error.Exists;
        try h.pushMeta(gpa);
        h.meta.branches.items[idx].name = .from(nm);
        h.gen +%= 1;
    }

    /// The project file's name changed (first save, Save As, open): the main branch of a new
    /// or Untitled project takes it.
    pub fn setProjectName(h: *History, name: []const u8) void {
        h.project_name = .from(name);
        if (h.meta.branches.items.len > 0) {
            const b = &h.meta.branches.items[0];
            if (b.kind == .main and std.mem.eql(u8, b.name.slice(), "Untitled")) b.name = .from(name);
        }
        h.gen +%= 1;
    }

    /// Save As (D131): the project continues as a new branch named after the new file; the
    /// line it came from keeps its name and ends here.
    pub fn saveAsBranch(h: *History, gpa: Allocator, p: *const P.Project, name: []const u8) !u32 {
        const t = try h.attach(gpa, p);
        try h.ensureMain(gpa);
        var ub: [64]u8 = undefined;
        const nm = h.meta.uniqueName(name, &ub);
        try h.meta.marks.append(gpa, .{ .node = t.head, .kind = .save_as, .time_ms = h.now(), .name = .from(nm) });
        try h.meta.branches.append(gpa, .{ .name = .from(nm), .kind = .save_as, .base = t.head, .tip = t.head, .time_ms = h.now() });
        h.meta.cur = @intCast(h.meta.branches.items.len - 1);
        h.project_name = .from(name);
        h.renewId(); // D132: the new file is a project of its own (the old file keeps its id)
        h.clearMetaStacks(gpa);
        h.gen +%= 1;
        return h.meta.cur;
    }

    /// Save a Copy (D131): a branch stub at the head named after the copy (switching to it
    /// continues that state inside this project); the current branch stays current.
    pub fn copyBranch(h: *History, gpa: Allocator, p: *const P.Project, name: []const u8) !u32 {
        const t = try h.attach(gpa, p);
        try h.ensureMain(gpa);
        var ub: [64]u8 = undefined;
        const nm = h.meta.uniqueName(name, &ub);
        try h.meta.marks.append(gpa, .{ .node = t.head, .kind = .copy, .time_ms = h.now(), .name = .from(nm) });
        try h.meta.branches.append(gpa, .{ .name = .from(nm), .kind = .copy, .base = t.head, .tip = t.head, .time_ms = h.now() });
        h.clearMetaStacks(gpa);
        h.gen +%= 1;
        return @intCast(h.meta.branches.items.len - 1);
    }

    /// A milestone at the head (an app session opening the project, a recovery).
    pub fn addMark(h: *History, gpa: Allocator, p: *const P.Project, kind: meta.MarkKind, name: []const u8) !void {
        const t = try h.attach(gpa, p);
        if (h.meta.markAt(t.head, kind) != null) return;
        try h.meta.marks.append(gpa, .{ .node = t.head, .kind = kind, .time_ms = h.now(), .name = .from(name) });
        h.gen +%= 1;
    }

    // ------------------------------------------------------------ H4: compare, merge, pick

    /// What differs between the states of nodes `a` and `b` (any branches; the project and
    /// the head stay where they are).
    pub fn compare(h: *History, gpa: Allocator, p: *const P.Project, a: u32, b: u32) !merge.Diff {
        const t = try h.attach(gpa, p);
        if (a >= t.nodes.items.len or b >= t.nodes.items.len) return error.NotFound;
        return merge.compare(t, a, b);
    }

    /// The three-way plan for merging node `src` (a branch's tip, or any node) into the head:
    /// what applies automatically and the conflicts. Nothing changes yet.
    pub fn mergePlan(h: *History, gpa: Allocator, p: *const P.Project, src: u32) !merge.Plan {
        const t = try h.attach(gpa, p);
        if (src >= t.nodes.items.len) return error.NotFound;
        if (try merge.contains(t, gpa, t.head, src)) return error.AlreadyMerged;
        const base = try merge.mergeBase(t, gpa, t.head, src);
        return merge.plan(t, .merge, base, src);
    }

    /// The plan for a cherry-pick: the change from node `from` to node `to` (`to`'s own step:
    /// `from` = its parent; a milestone's segment: `from` = the milestone before it) onto the
    /// head. `from` must be an ancestor of `to`.
    pub fn pickPlan(h: *History, gpa: Allocator, p: *const P.Project, from: u32, to: u32) !merge.Plan {
        const t = try h.attach(gpa, p);
        const n = t.nodes.items.len;
        if (from >= n or to >= n) return error.NotFound;
        if (from == to or !try merge.contains(t, gpa, to, from)) return error.BadValue;
        return merge.plan(t, .pick, from, to);
    }

    /// The parent of node `id` (nil for the root): a single action's cherry-pick base.
    pub fn parentOf(h: *const History, id: u32) u32 {
        const t = h.tree orelse return nil;
        return if (id < t.nodes.items.len) t.nodes.items[id].parent else nil;
    }

    /// Apply a plan (from `mergePlan` / `pickPlan` on the current head) as ONE undo step:
    /// the automatic changes plus theirs for every conflict `take_theirs[i]` (missing = mine).
    /// A merge is a node with two parents (the head and the merged node); a pick is an
    /// ordinary step. ⌘Z undoes it whole.
    pub fn applyPlan(h: *History, gpa: Allocator, p: *P.Project, pl: *const merge.Plan, take_theirs: []const bool) !u32 {
        const t = try h.attach(gpa, p);
        if (t.head != pl.ours) return error.Stale;
        var ops: doc.Buf = .empty;
        defer ops.deinit(gpa);
        try pl.ops(gpa, take_theirs, &ops);
        if (ops.items.len == 0 and pl.mode == .pick) return error.NothingToApply;
        const before = t.head;
        try h.undo_stack.ensureUnusedCapacity(gpa, 1);
        const rev = p.revision;
        const id = t.recordApplied(ops.items, if (pl.mode == .merge) pl.theirs else nil, if (pl.mode == .merge) "merge_branch" else "cherry_pick", h.now(), p) catch |e| {
            t.invalidate();
            return e;
        };
        p.revision = rev + 1;
        h.undo_stack.appendAssumeCapacity(before);
        try h.recorded(gpa, before, id);
        h.clearMetaStacks(gpa);
        h.redo_stack.clearRetainingCapacity();
        h.last_key = 0;
        h.gen +%= 1;
        return id;
    }

    pub const Applied = struct { node: u32, auto: usize, conflicts: usize, theirs: usize, renumbered: usize };

    /// Merge node `src` into the head in one go (`mergePlan` + `applyPlan`).
    pub fn mergeNode(h: *History, gpa: Allocator, p: *P.Project, src: u32, take_theirs: []const bool) !Applied {
        var pl = try h.mergePlan(gpa, p, src);
        defer pl.deinit();
        return h.finish(gpa, p, &pl, take_theirs);
    }

    /// Cherry-pick the change from `from` to `to` onto the head in one go.
    pub fn pick(h: *History, gpa: Allocator, p: *P.Project, from: u32, to: u32, take_theirs: []const bool) !Applied {
        var pl = try h.pickPlan(gpa, p, from, to);
        defer pl.deinit();
        return h.finish(gpa, p, &pl, take_theirs);
    }

    fn finish(h: *History, gpa: Allocator, p: *P.Project, pl: *const merge.Plan, take_theirs: []const bool) !Applied {
        var k: usize = 0;
        for (take_theirs[0..@min(take_theirs.len, pl.conflicts.len)]) |x| k += @intFromBool(x);
        const id = try h.applyPlan(gpa, p, pl, take_theirs);
        return .{ .node = id, .auto = pl.auto_count, .conflicts = pl.conflicts.len, .theirs = k, .renumbered = pl.renumbered };
    }

    pub fn headNode(h: *const History) u32 {
        return if (h.tree) |t| t.head else nil;
    }

    pub fn nodeCount(h: *const History) usize {
        return if (h.tree) |t| t.nodes.items.len else 0;
    }

    /// The Project of an undo-stack entry (tests, diagnostics): a full rebuild, the live Project
    /// is not touched.
    pub fn projectAt(h: *History, node: u32) !P.Project {
        const t = h.tree orelse return error.NotFound;
        const back = t.head;
        _ = try t.jump(node, null); // the shadow stays: the document comes back below
        defer _ = t.jump(back, null) catch {};
        return t.materializeHead();
    }
};

test {
    _ = doc;
    _ = store;
    _ = tree;
    _ = persist;
    _ = meta;
    _ = graph;
    _ = merge;
    _ = @import("tests.zig");
    _ = @import("merge_test.zig");
}
