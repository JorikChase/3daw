//! Parallel render schedule (docs/perf/2026-12.md, "Parallel track rendering"), compiled with the
//! graph on the control thread. Nodes are positions in `Graph.order` (the single-thread processing
//! order). Every edge goes from an earlier position to a later one, so the graph is acyclic and
//! any schedule that respects it sees exactly what the single-thread loop sees:
//!
//!   bus input   a group / return / main track waits for every earlier track that sends to its
//!               bus or outputs into it (the single-thread loop only ever saw earlier ones)
//!   key tap     the tracks writing or reading sidechain tap k, chained in order (a reader before
//!               the writer reads the previous segment's key, as in the single-thread loop)
//!   pv voices   tracks with phase-vocoder warped clips, chained in order (the voice pool's LRU
//!               depends on the order of claims)
//!   MIDI record armed MIDI tracks, chained in order (one producer at a time on the SPSC ring, in
//!               the single-thread order)
//!   plugins     tracks hosting plugins, chained in order (instances may share a sandbox channel)
//!
//! Sums stay bit-identical: each track stores its post-fader output and each send its signal in
//! private buffers; a bus is summed just before its track runs, and the master after every track,
//! both in the single-thread order (`mix`, `master`): the same additions in the same order.
const std = @import("std");
const graph = @import("graph.zig");

pub const Mix = struct {
    /// Contributor's order position.
    pos: u16,
    /// null: its post-fader output; else its send slot.
    send_slot: ?u16,
};

pub const Sched = struct {
    n: u16 = 0,
    /// Unfinished dependencies of each node at the start of a segment.
    ndeps: []const u16 = &.{},
    /// Successors of node i: succ[succ_off[i]..succ_off[i + 1]].
    succ_off: []const u32 = &.{},
    succ: []const u16 = &.{},
    /// Bus inputs of node i (if its track has a bus): mix[mix_off[i]..mix_off[i + 1]], in order.
    mix_off: []const u32 = &.{},
    mix: []const Mix = &.{},
    /// Contributions to the master output (tracks without a destination), in order.
    master: []const Mix = &.{},
    /// First send slot of node i (its sends use consecutive slots).
    send_base: []const u16 = &.{},
    n_send_slots: u16 = 0,
    /// Longest dependency chain (nodes); `n / depth` bounds the speed-up.
    depth: u16 = 0,

    pub fn succOf(s: *const Sched, i: usize) []const u16 {
        return s.succ[s.succ_off[i]..s.succ_off[i + 1]];
    }
    pub fn mixOf(s: *const Sched, i: usize) []const Mix {
        return s.mix[s.mix_off[i]..s.mix_off[i + 1]];
    }
};

fn usesPv(t: *const graph.Track) bool {
    for (t.clips) |c| if (c.warp) |w| if (w.algo == .pv) return true;
    for (t.session) |sc| if (sc.audio) |au| if (au.warp) |w| if (w.algo == .pv) return true;
    return false;
}

fn usesTap(t: *const graph.Track, k: u16) bool {
    if (t.sc_tap) |x| if (x == k) return true;
    for (t.eqs) |e| if (e.key) |x| if (x == k) return true;
    for (t.fxs) |f| if (f.key) |x| if (x == k) return true;
    return false;
}

/// Build the schedule of `g` (arena `a`). Order positions follow `g.order` (or `g.tracks`).
pub fn build(a: std.mem.Allocator, g: *const graph.Graph) !Sched {
    const n: usize = if (g.order.len > 0) g.order.len else g.tracks.len;
    if (n == 0) return .{};
    const trk = struct {
        fn at(gg: *const graph.Graph, i: usize) *const graph.Track {
            return &gg.tracks[if (gg.order.len > 0) gg.order[i] else i];
        }
    };
    // edges as a dense list of (from, to), deduplicated through a bitset row per node
    var edges: std.ArrayList([2]u16) = .empty;
    const seen = try a.alloc(std.DynamicBitSetUnmanaged, n);
    for (seen) |*b| b.* = try .initEmpty(a, n);
    const E = struct {
        fn add(al: std.mem.Allocator, es: *std.ArrayList([2]u16), sn: []std.DynamicBitSetUnmanaged, from: usize, to: usize) !void {
            if (from == to or sn[to].isSet(from)) return;
            std.debug.assert(from < to);
            sn[to].set(from);
            try es.append(al, .{ @intCast(from), @intCast(to) });
        }
    };

    // send slots
    const send_base = try a.alloc(u16, n);
    var slots: usize = 0;
    for (0..n) |i| {
        send_base[i] = @intCast(slots);
        slots += trk.at(g, i).sends.len;
    }

    // bus inputs, in the single-thread order: for each earlier track, its sends then its output
    var mix: std.ArrayList(Mix) = .empty;
    const mix_off = try a.alloc(u32, n + 1);
    for (0..n) |i| {
        mix_off[i] = @intCast(mix.items.len);
        const t = trk.at(g, i);
        const b = t.bus orelse continue;
        for (0..i) |j| {
            const c = trk.at(g, j);
            var any = false;
            for (c.sends, 0..) |sd, si| if (sd.bus == b) {
                try mix.append(a, .{ .pos = @intCast(j), .send_slot = @intCast(send_base[j] + si) });
                any = true;
            };
            if (c.dest) |d| if (d == b) {
                try mix.append(a, .{ .pos = @intCast(j), .send_slot = null });
                any = true;
            };
            if (any) try E.add(a, &edges, seen, j, i);
        }
    }
    mix_off[n] = @intCast(mix.items.len);
    var master: std.ArrayList(Mix) = .empty;
    for (0..n) |i| if (trk.at(g, i).dest == null) try master.append(a, .{ .pos = @intCast(i), .send_slot = null });

    // ordered chains
    const Chain = struct {
        fn run(al: std.mem.Allocator, es: *std.ArrayList([2]u16), sn: []std.DynamicBitSetUnmanaged, gg: *const graph.Graph, nn: usize, comptime pred: anytype, arg: anytype) !void {
            var last: ?usize = null;
            for (0..nn) |i| if (pred(trk.at(gg, i), arg)) {
                if (last) |l| try E.add(al, es, sn, l, i);
                last = i;
            };
        }
    };
    for (0..graph.fx.max_taps) |k| try Chain.run(a, &edges, seen, g, n, usesTap, @as(u16, @intCast(k)));
    try Chain.run(a, &edges, seen, g, n, struct {
        fn f(t: *const graph.Track, _: void) bool {
            return usesPv(t);
        }
    }.f, {});
    try Chain.run(a, &edges, seen, g, n, struct {
        fn f(t: *const graph.Track, _: void) bool {
            return t.midi_armed or t.midi_monitor;
        }
    }.f, {});
    try Chain.run(a, &edges, seen, g, n, struct {
        fn f(t: *const graph.Track, _: void) bool {
            return t.plugins.len > 0;
        }
    }.f, {});

    // CSR successors + dependency counts + depth
    const ndeps = try a.alloc(u16, n);
    @memset(ndeps, 0);
    const succ_off = try a.alloc(u32, n + 1);
    @memset(succ_off, 0);
    for (edges.items) |e| {
        ndeps[e[1]] += 1;
        succ_off[e[0] + 1] += 1;
    }
    for (1..n + 1) |i| succ_off[i] += succ_off[i - 1];
    const succ = try a.alloc(u16, edges.items.len);
    const fill = try a.alloc(u32, n);
    @memcpy(fill, succ_off[0..n]);
    std.mem.sort([2]u16, edges.items, {}, struct {
        fn lt(_: void, x: [2]u16, y: [2]u16) bool {
            return x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
        }
    }.lt);
    for (edges.items) |e| {
        succ[fill[e[0]]] = e[1];
        fill[e[0]] += 1;
    }
    const level = try a.alloc(u16, n);
    var depth: u16 = 0;
    for (0..n) |i| level[i] = 1;
    for (0..n) |i| { // positions are a topological order
        for (succ[succ_off[i]..succ_off[i + 1]]) |s| level[s] = @max(level[s], level[i] + 1);
        depth = @max(depth, level[i]);
    }
    return .{
        .n = @intCast(n),
        .ndeps = ndeps,
        .succ_off = succ_off,
        .succ = succ,
        .mix_off = mix_off,
        .mix = mix.items,
        .master = master.items,
        .send_base = send_base,
        .n_send_slots = @intCast(slots),
        .depth = depth,
    };
}
