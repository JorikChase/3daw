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
const P = core.project;
const Allocator = std.mem.Allocator;

pub const Tree = tree.Tree;
pub const Node = tree.Node;
pub const nil = tree.nil;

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

    pub fn deinit(h: *History, gpa: Allocator) void {
        if (h.tree) |t| {
            t.deinit();
            gpa.destroy(t);
        }
        h.undo_stack.deinit(gpa);
        h.redo_stack.deinit(gpa);
        h.saved_undo.deinit(gpa);
        h.saved_redo.deinit(gpa);
        h.* = .{ .clock = h.clock };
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
            if (try t.diffNow(p, &fwd) > 0) _ = try t.recordOps(p, fwd.items, "outside change", h.now(), true);
            return t;
        }
        const t = try gpa.create(Tree);
        errdefer gpa.destroy(t);
        t.* = try Tree.init(gpa, p);
        h.tree = t;
        if (h.saved_root) h.saved = 0;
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
        return p;
    }

    /// `coalesce` = 0 always makes a new undo step.
    pub fn do(h: *History, gpa: Allocator, p: *P.Project, cmd: P.Command, coalesce: u64) P.ApplyError!P.Applied {
        const t = h.attach(gpa, p) catch |e| return mapErr(h, e);
        const merge = coalesce != 0 and coalesce == h.last_key and h.undo_stack.items.len > 0;
        const r = try p.apply(gpa, cmd);
        if (merge) {
            t.amend(p) catch |e| return mapErr(h, e);
        } else {
            const before = t.head;
            h.undo_stack.ensureUnusedCapacity(gpa, 1) catch return error.OutOfMemory;
            _ = t.record(p, @tagName(cmd), h.now(), false) catch |e| return mapErr(h, e);
            h.undo_stack.appendAssumeCapacity(before);
        }
        h.redo_stack.clearRetainingCapacity();
        h.last_key = coalesce;
        return r;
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

    pub fn undo(h: *History, gpa: Allocator, p: *P.Project) !bool {
        if (h.tree == null) return false;
        return h.step(gpa, p, .undo);
    }

    pub fn redo(h: *History, gpa: Allocator, p: *P.Project) !bool {
        if (h.tree == null) return false;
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
    _ = @import("tests.zig");
}
