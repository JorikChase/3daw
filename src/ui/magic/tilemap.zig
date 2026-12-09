//! 3MAGIC tile map (D107, D108), ported from the R23 headless prototype
//! (experiments/R23-rct-building, docs/research/R23-rct-building.md), which was written
//! clean-room from a classic isometric park-builder's documented design (no code copied).
//!
//! Model:
//!   * every tile owns one contiguous *run* of 16-byte elements inside one fixed pool;
//!     the run is sorted by base height, starts with the tile's surface element and the
//!     last element carries the `last` flag;
//!   * `first[tile]` is the only per-tile index (u32), no per-tile allocation;
//!   * inserting into a tile copies its run to the end of the pool (old slots become free),
//!     removing shifts the run down in place; `compact()` squeezes the holes out into a
//!     pre-allocated twin pool. No allocation ever happens after `init`.
//!   * heights are u8 "units"; one land/water step is 2 units.
//!   * each element occupies a 4-bit quadrant mask (N,E,S,W quarters) in [base, clear).
//!
//! 3MAGIC kinds: surface (table top, terrace steps, water), channel (waterway, path-like,
//! auto-joining edges, may slope), dam (edge gate), cable (path-like connector),
//! module (quarter/half/full tile), large (multi-tile vial/room piece).

const std = @import("std");

pub const Kind = enum(u8) { free = 0, surface, channel, dam, cable, module, large };

pub const Flags = struct {
    pub const quads: u8 = 0x0F; // occupied quadrants, bit i = quarter i (0=N,1=E,2=S,3=W)
    pub const ghost: u8 = 0x10; // preview element: ignored by clearance, not saved
    pub const hidden: u8 = 0x20; // see-through / clipped by the view
    pub const last: u8 = 0x80; // last element of this tile's run
};

/// Direction / edge numbering. dx,dy below match this order.
pub const Dir = enum(u2) { n = 0, e = 1, s = 2, w = 3 };
const dx = [4]i32{ 0, 1, 0, -1 };
const dy = [4]i32{ -1, 0, 1, 0 };
inline fn rev(d: u2) u2 {
    return d +% 2;
}

/// 16 bytes, like the original. Payload meaning depends on `kind`.
pub const Element = extern struct {
    kind: Kind = .free,
    flags: u8 = 0,
    base: u8 = 0, // bottom, in height units
    clear: u8 = 0, // top (exclusive), in height units
    dir: u8 = 0, // bits0-1 rotation / slope dir / dam edge; bit2 sloped; bit3 queue-like (max 2 links)
    edges: u8 = 0, // channel/cable: low nibble = connected edges
    id: u16 = 0, // object type (module type, channel style...)
    group: u16 = 0, // large: group id; module: instance id
    seq: u8 = 0, // large: piece index in the footprint
    p: [5]u8 = .{0} ** 5, // surface: p[0]=slope, p[1]=water level, p[2]=style

    pub inline fn isLast(e: Element) bool {
        return e.flags & Flags.last != 0;
    }
    pub inline fn isGhost(e: Element) bool {
        return e.flags & Flags.ghost != 0;
    }
    pub inline fn quads(e: Element) u4 {
        return @truncate(e.flags & Flags.quads);
    }
    pub inline fn slope(e: Element) u8 {
        return e.p[0];
    }
    pub inline fn water(e: Element) u8 {
        return e.p[1];
    }
};
comptime {
    std.debug.assert(@sizeOf(Element) == 16);
}

// ---------------------------------------------------------------- surface slopes

/// Slope byte: bit i = corner i raised by one step (corners 0=N,1=E,2=S,3=W);
/// bit4 = steep diagonal (three corners raised, the one opposite the low corner is +2 steps).
pub const steep: u8 = 0x10;
pub const step: u8 = 2; // one land / water step in height units
pub const min_land: u8 = 2;
pub const max_land: u8 = 250;

pub fn cornerHeights(base: u8, slope: u8) [4]u8 {
    var h: [4]u8 = .{ base, base, base, base };
    for (0..4) |i| {
        if (slope & (@as(u8, 1) << @intCast(i)) != 0) h[i] += step;
    }
    if (slope & steep != 0) {
        // the corner opposite the single low corner goes up another step
        for (0..4) |i| {
            if (slope & (@as(u8, 1) << @intCast(i)) == 0) h[(i + 2) % 4] += step;
        }
    }
    return h;
}

/// Inverse of cornerHeights; null if the four corners are not a legal tile shape.
pub fn encodeCorners(h: [4]u8) ?struct { base: u8, slope: u8 } {
    const lo = @min(@min(h[0], h[1]), @min(h[2], h[3]));
    var slope: u8 = 0;
    var steep_corner: ?usize = null;
    for (0..4) |i| {
        const d = h[i] - lo;
        if (d == step) {
            slope |= @as(u8, 1) << @intCast(i);
        } else if (d == 2 * step) {
            if (steep_corner != null) return null;
            steep_corner = i;
        } else if (d != 0) return null;
    }
    if (steep_corner) |c| {
        // legal only as: c at +2 steps, its two neighbours at +1, opposite at 0
        if (h[(c + 2) % 4] != lo or h[(c + 1) % 4] != lo + step or h[(c + 3) % 4] != lo + step) return null;
        return .{ .base = lo, .slope = steep | (0x0F & ~(@as(u8, 1) << @intCast((c + 2) % 4))) };
    }
    return .{ .base = lo, .slope = slope };
}

// ---------------------------------------------------------------- results

pub const Mode = enum { query, execute, ghost };
pub const Status = enum { ok, off_map, no_clearance, terrain, water_partial, bad_shape, too_high, pool_full, not_found };
pub const no_index: u32 = std.math.maxInt(u32);

pub const Result = struct {
    status: Status = .ok,
    cost: i32 = 0,
    index: u32 = no_index, // pool index of the placed element (valid until the next insert on this tile)
    blocker: u32 = no_index, // pool index of the obstruction, for the error tooltip / highlight
    underground: bool = false,
    underwater: bool = false,
    pub inline fn ok(r: Result) bool {
        return r.status == .ok;
    }
};

pub const Cost = struct {
    pub const module: i32 = 10;
    pub const large_piece: i32 = 8;
    pub const channel: i32 = 2;
    pub const cable: i32 = 1;
    pub const dam: i32 = 4;
    pub const land_step: i32 = 1; // per corner step
    pub const water_step: i32 = 1;
};

pub const chunk_shift = 3; // 8x8-tile render chunks for dirty tracking / instance buffers

// ---------------------------------------------------------------- map

pub const Map = struct {
    w: u16,
    h: u16,
    elems: []Element,
    twin: []Element, // compaction target, swapped with elems
    first: []u32,
    end: u32 = 0, // high-water mark
    live: u32 = 0, // elements in use (surfaces included)
    dirty: []u64, // one bit per chunk
    chunks_x: u16,
    queue: []u32, // BFS scratch for flow
    seen: []u64, // BFS visited bits
    next_group: u16 = 1,
    alloc: std.mem.Allocator,

    /// The only allocations. `capacity` is the element pool size (>= w*h + headroom).
    pub fn init(alloc: std.mem.Allocator, w: u16, h: u16, capacity: u32, ground: u8) !Map {
        const tiles: u32 = @as(u32, w) * h;
        std.debug.assert(capacity >= tiles * 2);
        const cx: u16 = @intCast((@as(u32, w) + 7) >> chunk_shift);
        const cy: u32 = (@as(u32, h) + 7) >> chunk_shift;
        var m = Map{
            .w = w,
            .h = h,
            .elems = try alloc.alloc(Element, capacity),
            .twin = try alloc.alloc(Element, capacity),
            .first = try alloc.alloc(u32, tiles),
            .dirty = try alloc.alloc(u64, (cx * cy + 63) / 64),
            .chunks_x = cx,
            .queue = try alloc.alloc(u32, tiles),
            .seen = try alloc.alloc(u64, (tiles + 63) / 64),
            .alloc = alloc,
        };
        @memset(m.elems, .{});
        @memset(m.dirty, ~@as(u64, 0));
        for (0..tiles) |t| {
            m.elems[t] = .{ .kind = .surface, .flags = Flags.last | Flags.quads, .base = ground, .clear = ground };
            m.first[t] = @intCast(t);
        }
        m.end = tiles;
        m.live = tiles;
        return m;
    }

    pub fn deinit(m: *Map) void {
        m.alloc.free(m.elems);
        m.alloc.free(m.twin);
        m.alloc.free(m.first);
        m.alloc.free(m.dirty);
        m.alloc.free(m.queue);
        m.alloc.free(m.seen);
    }

    pub fn bytes(m: *const Map) usize {
        return (m.elems.len + m.twin.len) * @sizeOf(Element) + m.first.len * 4 + m.dirty.len * 8 + m.queue.len * 4 + m.seen.len * 8;
    }

    pub inline fn inBounds(m: *const Map, x: i32, y: i32) bool {
        return x >= 0 and y >= 0 and x < m.w and y < m.h;
    }
    inline fn tileIndex(m: *const Map, x: i32, y: i32) u32 {
        return @as(u32, @intCast(y)) * m.w + @as(u32, @intCast(x));
    }

    /// The tile's element run (surface first, sorted by base). Slice into the pool:
    /// invalidated by the next insert on this tile or by compact().
    pub fn run(m: *const Map, x: i32, y: i32) []Element {
        const f = m.first[m.tileIndex(x, y)];
        var i = f;
        while (!m.elems[i].isLast()) i += 1;
        return m.elems[f .. i + 1];
    }

    pub fn surface(m: *const Map, x: i32, y: i32) *Element {
        return &m.elems[m.first[m.tileIndex(x, y)]];
    }

    fn markDirty(m: *Map, x: i32, y: i32) void {
        // a tile change can repaint its neighbours (cliff edges, path joins): mark the 3x3
        var oy: i32 = -1;
        while (oy <= 1) : (oy += 1) {
            var ox: i32 = -1;
            while (ox <= 1) : (ox += 1) {
                const tx = x + ox;
                const ty = y + oy;
                if (!m.inBounds(tx, ty)) continue;
                const c = (@as(u32, @intCast(ty)) >> chunk_shift) * m.chunks_x + (@as(u32, @intCast(tx)) >> chunk_shift);
                m.dirty[c >> 6] |= @as(u64, 1) << @intCast(c & 63);
            }
        }
    }

    pub fn dirtyCount(m: *const Map) u32 {
        var n: u32 = 0;
        for (m.dirty) |wd| n += @popCount(wd);
        return n;
    }
    pub fn clearDirty(m: *Map) void {
        @memset(m.dirty, 0);
    }

    // ------------------------------------------------------------ pool ops

    /// Insert `e` into tile (x,y) keeping the run sorted by base; returns the pool index.
    fn insert(m: *Map, x: i32, y: i32, e: Element) error{PoolFull}!u32 {
        const t = m.tileIndex(x, y);
        const f = m.first[t];
        var n: u32 = 1;
        while (!m.elems[f + n - 1].isLast()) n += 1;
        if (m.end + n + 1 > m.elems.len) {
            m.compact();
            if (m.end + n + 1 > m.elems.len) return error.PoolFull;
        }
        const src = m.first[t]; // compact may have moved it
        const dst = m.end;
        // insertion point: after every element with base <= e.base, never before the surface
        var at: u32 = 1;
        while (at < n and m.elems[src + at].base <= e.base) at += 1;
        var k: u32 = 0;
        while (k < at) : (k += 1) m.elems[dst + k] = m.elems[src + k];
        m.elems[dst + at] = e;
        k = at;
        while (k < n) : (k += 1) m.elems[dst + k + 1] = m.elems[src + k];
        for (0..n + 1) |j| m.elems[dst + j].flags &= ~Flags.last;
        m.elems[dst + n].flags |= Flags.last;
        k = 0;
        while (k < n) : (k += 1) m.elems[src + k] = .{}; // free the old run
        m.first[t] = dst;
        m.end += n + 1;
        m.live += 1;
        m.markDirty(x, y);
        return dst + at;
    }

    /// Remove the element at pool index `idx` from tile (x,y). Surfaces cannot be removed.
    fn removeAt(m: *Map, x: i32, y: i32, idx: u32) void {
        const f = m.first[m.tileIndex(x, y)];
        std.debug.assert(idx > f);
        var i = idx;
        const was_last = m.elems[i].isLast();
        while (!m.elems[i].isLast()) : (i += 1) m.elems[i] = m.elems[i + 1];
        m.elems[i] = .{};
        if (was_last) m.elems[idx - 1].flags |= Flags.last else m.elems[i - 1].flags |= Flags.last;
        m.live -= 1;
        m.markDirty(x, y);
    }

    /// Squeeze free slots out (the classic "reorganise"): copy runs tile by tile into the twin pool.
    pub fn compact(m: *Map) void {
        var dst: u32 = 0;
        for (m.first, 0..) |*f, t| {
            _ = t;
            var i = f.*;
            const start = dst;
            while (true) : (i += 1) {
                m.twin[dst] = m.elems[i];
                dst += 1;
                if (m.elems[i].isLast()) break;
            }
            f.* = start;
        }
        @memset(m.twin[dst..], .{});
        const tmp = m.elems;
        m.elems = m.twin;
        m.twin = tmp;
        m.end = dst;
        std.debug.assert(dst == m.live);
    }

    // ------------------------------------------------------------ clearance

    /// classic-style clearance: does [base, clear) with quadrant mask `q` fit on tile (x,y)?
    /// Ghosts never block. Elements of `ignore_group` are skipped (moving a large object).
    pub fn clearance(m: *const Map, x: i32, y: i32, base: u8, clear: u8, q: u4, ignore_group: u16) Result {
        var r = Result{};
        if (!m.inBounds(x, y)) return .{ .status = .off_map };
        const f = m.first[m.tileIndex(x, y)];
        const s = m.elems[f];
        // terrain: either fully above the occupied corners, or fully below the lowest corner
        const ch = cornerHeights(s.base, s.slope());
        var top: u8 = 0;
        var low: u8 = 255;
        for (0..4) |i| {
            if (q & (@as(u4, 1) << @intCast(i)) != 0) top = @max(top, ch[i]);
            low = @min(low, ch[i]);
        }
        if (base < top) {
            if (clear <= low) r.underground = true else return .{ .status = .terrain, .blocker = f };
        }
        const wl = s.water();
        if (wl != 0 and wl > base) {
            if (wl < clear) return .{ .status = .water_partial, .blocker = f };
            r.underwater = true;
        }
        if (s.isLast()) return r;
        var i = f + 1;
        while (true) : (i += 1) {
            const e = m.elems[i];
            if (!e.isGhost() and (ignore_group == 0 or e.group != ignore_group or e.kind != .large) and
                base < e.clear and clear > e.base and (e.quads() & q) != 0)
            {
                r.status = .no_clearance;
                r.blocker = i;
                return r;
            }
            if (e.isLast()) break;
        }
        return r;
    }

    inline fn ghostFlag(mode: Mode) u8 {
        return if (mode == .ghost) Flags.ghost else 0;
    }

    // ------------------------------------------------------------ modules (small scenery)

    /// Place a module occupying quadrants `q` (0x1 quarter, 0x3 half, 0xF full) at height `z`.
    pub fn placeModule(m: *Map, x: i32, y: i32, z: u8, height: u8, q: u4, dir: u2, id: u16, mode: Mode) Result {
        if (@as(u16, z) + height > 254) return .{ .status = .too_high };
        var r = m.clearance(x, y, z, z + height, q, 0);
        if (!r.ok()) return r;
        r.cost = Cost.module;
        if (mode == .query) return r;
        r.index = m.insert(x, y, .{ .kind = .module, .flags = q | ghostFlag(mode), .base = z, .clear = z + height, .dir = dir, .id = id }) catch return .{ .status = .pool_full };
        return r;
    }

    // ------------------------------------------------------------ large (multi-tile) objects

    /// Place a w x d footprint rotated by `rot` (all tiles full-quadrant). All-or-nothing:
    /// every tile is checked before anything is written, like the classic large scenery.
    pub fn placeLarge(m: *Map, x0: i32, y0: i32, fw: u8, fd: u8, rot: u2, z: u8, height: u8, id: u16, mode: Mode) Result {
        if (@as(u16, z) + height > 254) return .{ .status = .too_high };
        var r = Result{ .cost = 0 };
        var seq: u8 = 0;
        var pass: u8 = 0;
        const group = m.next_group;
        while (pass < 2) : (pass += 1) {
            seq = 0;
            for (0..fd) |j| {
                for (0..fw) |i| {
                    const o = rotate(@intCast(i), @intCast(j), rot);
                    const x = x0 + o[0];
                    const y = y0 + o[1];
                    if (pass == 0) {
                        const c = m.clearance(x, y, z, z + height, 0xF, 0);
                        if (!c.ok()) return c;
                        r.cost += Cost.large_piece;
                        r.underground = r.underground or c.underground;
                    } else {
                        const idx = m.insert(x, y, .{ .kind = .large, .flags = 0xF | ghostFlag(mode), .base = z, .clear = z + height, .dir = rot, .id = id, .group = group, .seq = seq }) catch return .{ .status = .pool_full };
                        if (seq == 0) r.index = idx;
                    }
                    seq += 1;
                }
            }
            if (mode == .query) return r;
        }
        m.next_group +%= 1;
        if (m.next_group == 0) m.next_group = 1;
        return r;
    }

    /// Remove every piece of a large object, given any one tile of it and its group id.
    pub fn removeLarge(m: *Map, x0: i32, y0: i32, group: u16, fw: u8, fd: u8, rot: u2, seq_at: u8) u32 {
        // find the origin from the clicked piece's seq, then remove each piece
        const oi: i32 = seq_at % fw;
        const oj: i32 = seq_at / fw;
        const o = rotate(oi, oj, rot);
        const ox = x0 - o[0];
        const oy = y0 - o[1];
        var removed: u32 = 0;
        for (0..fd) |j| {
            for (0..fw) |i| {
                const p = rotate(@intCast(i), @intCast(j), rot);
                const x = ox + p[0];
                const y = oy + p[1];
                if (!m.inBounds(x, y)) continue;
                const rn = m.run(x, y);
                const f = m.first[m.tileIndex(x, y)];
                for (rn, 0..) |e, k| {
                    if (e.kind == .large and e.group == group) {
                        m.removeAt(x, y, f + @as(u32, @intCast(k)));
                        removed += 1;
                        break;
                    }
                }
            }
        }
        return removed;
    }

    // ------------------------------------------------------------ channels & cables (path-like)

    /// Height at which a path-like element meets edge `d`, or null if it does not open there.
    fn edgeHeight(e: Element, d: u2) ?u8 {
        if (e.dir & 4 == 0) return e.base; // flat: all four edges at base
        const sd: u2 = @truncate(e.dir);
        if (d == sd) return e.base + step; // uphill edge
        if (d == rev(sd)) return e.base; // downhill edge
        return null; // sloped paths only join along the slope
    }

    /// Lay a channel (waterway) or cable tile; flat if `slope_dir` is null. Auto-joins
    /// neighbours of the same kind whose edge heights match, like classic footpaths.
    /// `queue` = may link to at most 2 neighbours (a single line, like a queue path).
    pub fn placeLink(m: *Map, kind: Kind, x: i32, y: i32, z: u8, slope_dir: ?u2, queue: bool, mode: Mode) Result {
        std.debug.assert(kind == .channel or kind == .cable);
        const height: u8 = if (kind == .channel) 2 * step else step;
        const extra: u8 = if (slope_dir != null) step else 0;
        if (@as(u16, z) + height + extra > 254) return .{ .status = .too_high };
        var r = m.clearance(x, y, z, z + height + extra, 0xF, 0);
        if (!r.ok()) return r;
        r.cost = if (kind == .channel) Cost.channel else Cost.cable;
        if (mode == .query) return r;
        var dir: u8 = if (queue) 8 else 0;
        if (slope_dir) |sd| dir |= 4 | @as(u8, sd);
        const idx = m.insert(x, y, .{ .kind = kind, .flags = 0xF | ghostFlag(mode), .base = z, .clear = z + height + extra, .dir = dir }) catch return .{ .status = .pool_full };
        r.index = idx;
        if (mode == .execute) m.connect(x, y, idx);
        return r;
    }

    fn connect(m: *Map, x: i32, y: i32, idx: u32) void {
        const e = m.elems[idx];
        var links: u8 = 0;
        for (0..4) |di| {
            const d: u2 = @intCast(di);
            const h = edgeHeight(e, d) orelse continue;
            const nx = x + dx[di];
            const ny = y + dy[di];
            if (!m.inBounds(nx, ny)) continue;
            const f = m.first[m.tileIndex(nx, ny)];
            var i = f;
            while (true) : (i += 1) {
                const n = &m.elems[i];
                if (n.kind == e.kind and !n.isGhost() and edgeHeight(n.*, rev(d)) == h) {
                    const n_links: u8 = @popCount(n.edges & 0xF);
                    const queue_full = (e.dir & 8 != 0 and links >= 2) or (n.dir & 8 != 0 and n_links >= 2);
                    if (!queue_full) {
                        m.elems[idx].edges |= @as(u8, 1) << d;
                        n.edges |= @as(u8, 1) << rev(d);
                        links += 1;
                        m.markDirty(nx, ny);
                    }
                    break;
                }
                if (n.isLast()) break;
            }
        }
    }

    /// Remove the path-like element of `kind` at height z and unlink its neighbours.
    pub fn removeLink(m: *Map, kind: Kind, x: i32, y: i32, z: u8) bool {
        const f = m.first[m.tileIndex(x, y)];
        var i = f;
        while (true) : (i += 1) {
            const e = m.elems[i];
            if (e.kind == kind and e.base == z) {
                for (0..4) |di| {
                    const d: u2 = @intCast(di);
                    if (e.edges & (@as(u8, 1) << d) == 0) continue;
                    const h = edgeHeight(e, d).?;
                    for (m.run(x + dx[di], y + dy[di])) |*n| {
                        if (n.kind == kind and edgeHeight(n.*, rev(d)) == h) n.edges &= ~(@as(u8, 1) << rev(d));
                    }
                }
                m.removeAt(x, y, i);
                return true;
            }
            if (e.isLast()) return false;
        }
    }

    // ------------------------------------------------------------ dams (edge gates)

    /// Put a dam on edge `d` of the channel at (x,y,z). It is an edge element (quadrant mask 0,
    /// like an classic wall), so it never blocks quadrant clearance, only flow across that edge.
    pub fn placeDam(m: *Map, x: i32, y: i32, z: u8, d: u2, mode: Mode) Result {
        if (!m.inBounds(x, y)) return .{ .status = .off_map };
        var has_channel = false;
        for (m.run(x, y)) |e| {
            if (e.kind == .channel and e.base == z) has_channel = true;
            if (e.kind == .dam and @as(u2, @truncate(e.dir)) == d and e.base < z + 2 * step and e.clear > z)
                return .{ .status = .no_clearance };
        }
        if (!has_channel) return .{ .status = .not_found };
        var r = Result{ .cost = Cost.dam };
        if (mode == .query) return r;
        r.index = m.insert(x, y, .{ .kind = .dam, .flags = ghostFlag(mode), .base = z, .clear = z + 2 * step, .dir = d }) catch return .{ .status = .pool_full };
        return r;
    }

    /// Is there a dam on edge `d` of tile (x,y) touching heights [lo, hi)?
    pub fn damOn(m: *const Map, x: i32, y: i32, lo: u8, hi: u8, d: u2) bool {
        if (!m.inBounds(x, y)) return false;
        for (m.run(x, y)) |e| {
            if (e.kind == .dam and !e.isGhost() and @as(u2, @truncate(e.dir)) == d and e.base < hi and e.clear > lo) return true;
        }
        return false;
    }

    /// Flood the waterway from (x,y,z) along linked channel edges, stopping at dams on either
    /// side of an edge. Returns the number of channel tiles the essence can reach. No allocation.
    pub fn flowReach(m: *Map, x: i32, y: i32, z: u8) u32 {
        @memset(m.seen, 0);
        var head: u32 = 0;
        var tail: u32 = 0;
        const start = m.tileIndex(x, y);
        m.queue[tail] = start;
        tail += 1;
        m.seen[start >> 6] |= @as(u64, 1) << @intCast(start & 63);
        _ = z;
        while (head < tail) {
            const t = m.queue[head];
            head += 1;
            const tx: i32 = @intCast(t % m.w);
            const ty: i32 = @intCast(t / m.w);
            for (m.run(tx, ty)) |e| {
                if (e.kind != .channel) continue;
                for (0..4) |di| {
                    const d: u2 = @intCast(di);
                    if (e.edges & (@as(u8, 1) << d) == 0) continue;
                    const h = edgeHeight(e, d).?;
                    const nx = tx + dx[di];
                    const ny = ty + dy[di];
                    if (m.damOn(tx, ty, e.base, e.clear, d) or m.damOn(nx, ny, h -| step, h +| step, rev(d))) continue;
                    const nt = m.tileIndex(nx, ny);
                    if (m.seen[nt >> 6] & (@as(u64, 1) << @intCast(nt & 63)) != 0) continue;
                    m.seen[nt >> 6] |= @as(u64, 1) << @intCast(nt & 63);
                    m.queue[tail] = nt;
                    tail += 1;
                }
            }
        }
        return tail;
    }

    // ------------------------------------------------------------ ghosts, bulldozer

    /// Remove every ghost in the rectangle (the cursor preview is rebuilt each mouse move).
    pub fn clearGhosts(m: *Map, x0: i32, y0: i32, x1: i32, y1: i32) u32 {
        return m.clearRect(x0, y0, x1, y1, true);
    }

    /// Bulldozer: remove every non-surface element (or only ghosts) in the rectangle.
    pub fn clearRect(m: *Map, x0: i32, y0: i32, x1: i32, y1: i32, ghosts_only: bool) u32 {
        var n: u32 = 0;
        var y = @max(y0, 0);
        while (y <= @min(y1, @as(i32, m.h) - 1)) : (y += 1) {
            var x = @max(x0, 0);
            while (x <= @min(x1, @as(i32, m.w) - 1)) : (x += 1) {
                while (true) {
                    const f = m.first[m.tileIndex(x, y)];
                    const rn = m.run(x, y);
                    var k: usize = 1;
                    while (k < rn.len and ghosts_only and !rn[k].isGhost()) k += 1;
                    if (k >= rn.len) break;
                    const e = rn[k];
                    if (!e.isGhost() and (e.kind == .channel or e.kind == .cable)) {
                        _ = m.removeLink(e.kind, x, y, e.base);
                    } else m.removeAt(x, y, f + @as(u32, @intCast(k)));
                    n += 1;
                }
            }
        }
        return n;
    }

    // ------------------------------------------------------------ terrain

    /// Can the surface of (x,y) take the shape `h` without cutting through anything built?
    fn terrainFits(m: *const Map, x: i32, y: i32, h: [4]u8) bool {
        const lo = @min(@min(h[0], h[1]), @min(h[2], h[3]));
        const hi = @max(@max(h[0], h[1]), @max(h[2], h[3]));
        for (m.run(x, y)[1..]) |e| {
            if (e.isGhost() or e.kind == .dam) continue;
            if (!(e.base >= hi or e.clear <= lo)) return false;
        }
        return true;
    }

    fn setShape(m: *Map, x: i32, y: i32, h: [4]u8) void {
        const enc = encodeCorners(h).?;
        const s = m.surface(x, y);
        s.base = enc.base;
        s.clear = enc.base;
        s.p[0] = enc.slope;
        if (s.p[1] != 0 and s.p[1] <= enc.base) s.p[1] = 0;
        m.markDirty(x, y);
    }

    /// Land tool, whole tiles: like classic, only the tiles at the selection's lowest (raise) or
    /// highest (lower) height move, so dragging repeatedly levels an area into a plateau/pit.
    pub fn raiseLand(m: *Map, x0: i32, y0: i32, x1: i32, y1: i32, up: bool, mode: Mode) Result {
        var r = Result{};
        // pass 0: find the extreme corner height
        var ext: u8 = if (up) 255 else 0;
        var y = y0;
        while (y <= y1) : (y += 1) {
            var x = x0;
            while (x <= x1) : (x += 1) {
                if (!m.inBounds(x, y)) continue;
                const s = m.surface(x, y).*;
                const ch = cornerHeights(s.base, s.slope());
                for (ch) |c| ext = if (up) @min(ext, c) else @max(ext, c);
            }
        }
        // pass 1 query, pass 2 execute
        var pass: u8 = 0;
        while (pass < 2) : (pass += 1) {
            y = y0;
            while (y <= y1) : (y += 1) {
                var x = x0;
                while (x <= x1) : (x += 1) {
                    if (!m.inBounds(x, y)) continue;
                    const s = m.surface(x, y).*;
                    var h = cornerHeights(s.base, s.slope());
                    var moved = false;
                    for (&h) |*c| if (c.* == ext) {
                        if (up and c.* + step > max_land) return .{ .status = .too_high };
                        if (!up and c.* < min_land + step) return .{ .status = .too_high };
                        c.* = if (up) c.* + step else c.* - step;
                        moved = true;
                        if (pass == 0) r.cost += Cost.land_step;
                    };
                    if (!moved) continue;
                    if (encodeCorners(h) == null) return .{ .status = .bad_shape };
                    if (pass == 0) {
                        if (!m.terrainFits(x, y, h)) return .{ .status = .terrain, .blocker = m.first[m.tileIndex(x, y)] };
                    } else m.setShape(x, y, h);
                }
            }
            if (mode != .execute) return r;
        }
        return r;
    }

    /// Land tool on one corner (the classic corner/edge selection). Neighbouring corners of the
    /// same tile follow when needed so the tile stays a legal shape (slope -> steep slope).
    pub fn raiseCorner(m: *Map, x: i32, y: i32, corner: u2, up: bool, mode: Mode) Result {
        if (!m.inBounds(x, y)) return .{ .status = .off_map };
        const s = m.surface(x, y).*;
        var h = cornerHeights(s.base, s.slope());
        const c: usize = corner;
        if (up) {
            if (h[c] + step > max_land) return .{ .status = .too_high };
            h[c] += step;
            // pull the two neighbours up until the shape is legal (max 2 steps from the top)
            for ([_]usize{ (c + 1) % 4, (c + 3) % 4 }) |n| if (h[c] - h[n] > step) {
                h[n] = h[c] - step;
            };
            if (h[c] - h[(c + 2) % 4] > 2 * step) h[(c + 2) % 4] = h[c] - 2 * step;
        } else {
            if (h[c] < min_land + step) return .{ .status = .too_high };
            h[c] -= step;
            for ([_]usize{ (c + 1) % 4, (c + 3) % 4 }) |n| if (h[n] - h[c] > step) {
                h[n] = h[c] + step;
            };
            if (h[(c + 2) % 4] - h[c] > 2 * step) h[(c + 2) % 4] = h[c] + 2 * step;
        }
        if (encodeCorners(h) == null) {
            // steep needs the opposite corner low; otherwise flatten the opposite toward c
            h[(c + 2) % 4] = h[(c + 1) % 4];
            if (encodeCorners(h) == null) return .{ .status = .bad_shape };
        }
        if (!m.terrainFits(x, y, h)) return .{ .status = .terrain };
        const r = Result{ .cost = Cost.land_step };
        if (mode == .execute) m.setShape(x, y, h);
        return r;
    }

    /// Water tool: like classic, raising lifts the lowest water level (or dry ground) in the
    /// selection by one step; lowering drops the highest. Water at/under the ground is removed.
    pub fn raiseWater(m: *Map, x0: i32, y0: i32, x1: i32, y1: i32, up: bool, mode: Mode) Result {
        var ext: u8 = if (up) 255 else 0;
        var any = false;
        var y = y0;
        while (y <= y1) : (y += 1) {
            var x = x0;
            while (x <= x1) : (x += 1) {
                if (!m.inBounds(x, y)) continue;
                const s = m.surface(x, y).*;
                const lvl = if (s.water() != 0) s.water() else s.base;
                if (!up and s.water() == 0) continue;
                any = true;
                ext = if (up) @min(ext, lvl) else @max(ext, lvl);
            }
        }
        if (!any) return .{ .status = .not_found };
        var r = Result{};
        y = y0;
        while (y <= y1) : (y += 1) {
            var x = x0;
            while (x <= x1) : (x += 1) {
                if (!m.inBounds(x, y)) continue;
                const s = m.surface(x, y);
                const lvl = if (s.water() != 0) s.water() else s.base;
                if (lvl != ext or (!up and s.water() == 0)) continue;
                r.cost += Cost.water_step;
                if (mode != .execute) continue;
                const nl: u8 = if (up) lvl + step else lvl - step;
                const ch = cornerHeights(s.base, s.slope());
                const top = @max(@max(ch[0], ch[1]), @max(ch[2], ch[3]));
                s.p[1] = if (nl > s.base and (nl >= top or up)) nl else 0;
                if (s.p[1] != 0 and s.p[1] <= s.base) s.p[1] = 0;
                m.markDirty(x, y);
            }
        }
        return r;
    }

    // ------------------------------------------------------------ painter (instance emission)

    pub const Instance = extern struct {
        sx: i16, // screen x of the tile's top corner, pixels at zoom 0
        sy: i16,
        sprite: u16, // (kind << 8) | (variant: slope / edges / rotation)
        z: u8,
        quads: u8,
    };

    /// Remove the dam on edge `d` of tile (x,y) at height z (toggle off). True if one was removed.
    pub fn removeDam(m: *Map, x: i32, y: i32, z: u8, d: u2) bool {
        if (!m.inBounds(x, y)) return false;
        const f = m.first[m.tileIndex(x, y)];
        var i = f;
        while (true) : (i += 1) {
            const e = m.elems[i];
            if (e.kind == .dam and !e.isGhost() and @as(u2, @truncate(e.dir)) == d and e.base == z) {
                m.removeAt(x, y, i);
                return true;
            }
            if (e.isLast()) return false;
        }
    }

    /// Eraser: remove the top-most built (non-surface, non-ghost) element of the tile, unlinking
    /// channels and cables. Returns its kind, or null when the tile only has its surface.
    pub fn removeTop(m: *Map, x: i32, y: i32) ?Kind {
        if (!m.inBounds(x, y)) return null;
        const r = m.run(x, y);
        var k: usize = r.len;
        while (k > 0) {
            k -= 1;
            const e = r[k];
            if (e.kind == .surface or e.isGhost()) continue;
            switch (e.kind) {
                .channel, .cable => _ = m.removeLink(e.kind, x, y, e.base),
                else => m.removeAt(x, y, m.first[m.tileIndex(x, y)] + @as(u32, @intCast(k))),
            }
            return e.kind;
        }
        return null;
    }

    /// The channel (or cable) element of `kind` on tile (x,y), if any (not a ghost).
    pub fn linkAt(m: *const Map, kind: Kind, x: i32, y: i32) ?Element {
        if (!m.inBounds(x, y)) return null;
        for (m.run(x, y)) |e| if (e.kind == kind and !e.isGhost()) return e;
        return null;
    }

    /// Screen projection, same convention as classic: a tile is 64x32 px, one height unit is 8 px.
    pub inline fn project(rx: i32, ry: i32, z: i32) [2]i32 {
        return .{ (ry - rx) * 32, (rx + ry) * 16 - z * 8 };
    }

    /// Emit all visible elements back-to-front for view rotation `rot`, walking the rotated
    /// map one diagonal at a time (the classic order). Runs are already base-sorted, so the output
    /// needs no sort: the GPU can alpha-blend in submission order. Returns instance count.
    pub fn emit(m: *const Map, rot: u2, clip_z: u8, out: []Instance) u32 {
        const W: i32 = m.w;
        const H: i32 = m.h;
        // rotated extents
        const RW: i32 = if (rot & 1 == 0) W else H;
        const RH: i32 = if (rot & 1 == 0) H else W;
        var n: u32 = 0;
        var s: i32 = 0;
        while (s < RW + RH - 1) : (s += 1) {
            var rx: i32 = @max(0, s - (RH - 1));
            while (rx <= @min(s, RW - 1)) : (rx += 1) {
                const ry = s - rx;
                const t = unrotate(rx, ry, rot, W, H);
                const p = project(rx, ry, 0);
                for (m.run(t[0], t[1])) |e| {
                    if (e.flags & Flags.hidden != 0 or e.base > clip_z) continue;
                    if (n == out.len) return n;
                    const variant: u8 = switch (e.kind) {
                        .surface => e.slope(),
                        .channel, .cable => e.edges | (e.dir << 4),
                        else => e.dir +% rot,
                    };
                    out[n] = .{ .sx = @intCast(p[0]), .sy = @intCast(p[1] - @as(i32, e.base) * 8), .sprite = (@as(u16, @intFromEnum(e.kind)) << 8) | variant, .z = e.base, .quads = e.flags & Flags.quads };
                    n += 1;
                }
            }
        }
        return n;
    }
};

/// Rotate a footprint offset by `rot` quarter turns (clockwise, y down).
pub fn rotate(i: i32, j: i32, rot: u2) [2]i32 {
    return switch (rot) {
        0 => .{ i, j },
        1 => .{ -j, i },
        2 => .{ -i, -j },
        3 => .{ j, -i },
    };
}

/// Rotated-view coordinates back to map tile coordinates.
pub fn unrotate(rx: i32, ry: i32, rot: u2, W: i32, H: i32) [2]i32 {
    return switch (rot) {
        0 => .{ rx, ry },
        1 => .{ ry, H - 1 - rx },
        2 => .{ W - 1 - rx, H - 1 - ry },
        3 => .{ W - 1 - ry, rx },
    };
}

// ================================================================ tests

const testing = std.testing;

fn newMap() !Map {
    return Map.init(testing.allocator, 16, 16, 16 * 16 * 3, 14);
}

fn check(m: *const Map) !void {
    // invariants: every run starts with a surface, is base-sorted, ends with `last`
    var live: u32 = 0;
    var y: i32 = 0;
    while (y < m.h) : (y += 1) {
        var x: i32 = 0;
        while (x < m.w) : (x += 1) {
            const r = m.run(x, y);
            try testing.expectEqual(Kind.surface, r[0].kind);
            for (r[0 .. r.len - 1]) |e| try testing.expect(!e.isLast());
            for (r[1..], 1..) |e, i| {
                try testing.expect(e.kind != .free and e.kind != .surface);
                if (i > 1) try testing.expect(r[i - 1].base <= e.base);
            }
            live += @intCast(r.len);
        }
    }
    try testing.expectEqual(m.live, live);
}

test "slope encoding round-trips every legal shape" {
    var legal: u32 = 0;
    for (0..32) |s| {
        const sl: u8 = @intCast(s);
        if (sl & steep != 0 and @popCount(sl & 0xF) != 3) continue;
        if (sl == 0x0F) continue; // all four corners up is just flat one step higher
        const h = cornerHeights(10, sl);
        const e = encodeCorners(h).?;
        try testing.expectEqual(@as(u8, 10), e.base);
        try testing.expectEqual(sl, e.slope);
        legal += 1;
    }
    try testing.expectEqual(@as(u32, 15 + 4), legal); // flat + 14 gentle + 4 steep
    try testing.expect(encodeCorners(.{ 10, 16, 10, 10 }) == null); // a 3-step spike is illegal
}

test "place, clearance by height and quadrant, remove" {
    var m = try newMap();
    defer m.deinit();
    // quarter module in N quadrant
    const a = m.placeModule(3, 3, 14, 4, 0b0001, 0, 1, .execute);
    try testing.expect(a.ok());
    // same height, same quadrant: blocked; other quadrant: fine
    try testing.expectEqual(Status.no_clearance, m.placeModule(3, 3, 14, 4, 0b0001, 0, 1, .query).status);
    try testing.expect(m.placeModule(3, 3, 14, 4, 0b0100, 0, 1, .execute).ok());
    // stacked above the first one: fine
    try testing.expect(m.placeModule(3, 3, 18, 4, 0b0001, 0, 1, .execute).ok());
    // half-tile across N+E now collides with the N quarter
    try testing.expectEqual(Status.no_clearance, m.placeModule(3, 3, 16, 2, 0b0011, 0, 1, .query).status);
    try check(&m);
    try testing.expectEqual(@as(usize, 4), m.run(3, 3).len);
    // query never mutates
    const live = m.live;
    _ = m.placeModule(5, 5, 14, 4, 0xF, 0, 1, .query);
    try testing.expectEqual(live, m.live);
    // bulldoze
    try testing.expectEqual(@as(u32, 3), m.clearRect(3, 3, 3, 3, false));
    try testing.expectEqual(@as(usize, 1), m.run(3, 3).len);
    try check(&m);
}

test "terrain: below ground ok (underground), cutting the surface is not" {
    var m = try newMap();
    defer m.deinit();
    try testing.expectEqual(Status.terrain, m.placeModule(2, 2, 12, 4, 0xF, 0, 1, .query).status);
    const r = m.placeModule(2, 2, 6, 4, 0xF, 0, 1, .query);
    try testing.expect(r.ok() and r.underground);
}

test "ghosts never block and are swept" {
    var m = try newMap();
    defer m.deinit();
    try testing.expect(m.placeModule(4, 4, 14, 4, 0xF, 0, 1, .ghost).ok());
    try testing.expect(m.placeModule(4, 4, 14, 4, 0xF, 0, 2, .execute).ok());
    try testing.expectEqual(@as(u32, 1), m.clearGhosts(0, 0, 15, 15));
    try testing.expectEqual(@as(usize, 2), m.run(4, 4).len);
    try check(&m);
}

test "land raise levels from the lowest tiles, blocked by built things" {
    var m = try newMap();
    defer m.deinit();
    // one tile already a step higher
    try testing.expect(m.raiseLand(5, 5, 5, 5, true, .execute).ok());
    try testing.expectEqual(@as(u8, 16), m.surface(5, 5).base);
    // raising a 3x3 lifts only the 8 low tiles -> flat plateau at 16
    try testing.expect(m.raiseLand(4, 4, 6, 6, true, .execute).ok());
    var y: i32 = 4;
    while (y <= 6) : (y += 1) {
        var x: i32 = 4;
        while (x <= 6) : (x += 1) try testing.expectEqual(@as(u8, 16), m.surface(x, y).base);
    }
    // a module sitting on the ground blocks raising that tile
    try testing.expect(m.placeModule(10, 10, 14, 4, 0xF, 0, 1, .execute).ok());
    try testing.expectEqual(Status.terrain, m.raiseLand(10, 10, 10, 10, true, .execute).status);
    try testing.expectEqual(@as(u8, 14), m.surface(10, 10).base);
}

test "corner raise makes a slope, then a steep slope" {
    var m = try newMap();
    defer m.deinit();
    try testing.expect(m.raiseCorner(1, 1, 0, true, .execute).ok());
    try testing.expectEqual(@as(u8, 0b0001), m.surface(1, 1).slope());
    try testing.expect(m.raiseCorner(1, 1, 0, true, .execute).ok());
    const s = m.surface(1, 1).*;
    try testing.expect(s.slope() & steep != 0);
    try testing.expectEqual([4]u8{ 18, 16, 14, 16 }, cornerHeights(s.base, s.slope()));
}

test "water raise floods the lowest ground, lower drains" {
    var m = try newMap();
    defer m.deinit();
    _ = m.raiseLand(0, 0, 0, 0, true, .execute); // (0,0) is higher ground
    try testing.expect(m.raiseWater(0, 0, 1, 0, true, .execute).ok());
    try testing.expectEqual(@as(u8, 16), m.surface(1, 0).water());
    try testing.expectEqual(@as(u8, 0), m.surface(0, 0).water());
    // modules partly under water are refused
    try testing.expectEqual(Status.water_partial, m.placeModule(1, 0, 14, 4, 0xF, 0, 1, .query).status);
    try testing.expect(m.raiseWater(1, 0, 1, 0, false, .execute).ok());
    try testing.expectEqual(@as(u8, 0), m.surface(1, 0).water());
}

test "channels auto-join, slopes join along the slope, queue caps links" {
    var m = try newMap();
    defer m.deinit();
    var x: i32 = 2;
    while (x <= 5) : (x += 1) try testing.expect(m.placeLink(.channel, x, 8, 14, null, false, .execute).ok());
    const mid = m.run(3, 8)[1];
    try testing.expectEqual(@as(u8, 0b1010), mid.edges & 0xF); // E + W
    // sloped tile going east, up one step, joins (5,8) at the bottom
    try testing.expect(m.placeLink(.channel, 6, 8, 14, @intFromEnum(Dir.e), false, .execute).ok());
    try testing.expect(m.run(6, 8)[1].edges & (1 << 3) != 0);
    // next flat tile must sit one step higher to join the top
    try testing.expect(m.placeLink(.channel, 7, 8, 16, null, false, .execute).ok());
    try testing.expect(m.run(7, 8)[1].edges & (1 << 3) != 0);
    // a queue-like channel in a crossroads takes only 2 links
    _ = m.placeLink(.channel, 10, 9, 14, null, false, .execute);
    _ = m.placeLink(.channel, 10, 11, 14, null, false, .execute);
    _ = m.placeLink(.channel, 9, 10, 14, null, false, .execute);
    _ = m.placeLink(.channel, 11, 10, 14, null, false, .execute);
    try testing.expect(m.placeLink(.channel, 10, 10, 14, null, true, .execute).ok());
    try testing.expectEqual(@as(u4, 2), @as(u4, @popCount(m.run(10, 10)[1].edges & 0xF)));
    // removing unlinks the neighbour
    try testing.expect(m.removeLink(.channel, 4, 8, 14));
    try testing.expectEqual(@as(u8, 0b1000), m.run(3, 8)[1].edges & 0xF); // only W left
    try check(&m);
}

test "dams stop the flow; essences only reach the open side" {
    var m = try newMap();
    defer m.deinit();
    var x: i32 = 0;
    while (x < 10) : (x += 1) _ = m.placeLink(.channel, x, 5, 14, null, false, .execute);
    try testing.expectEqual(@as(u32, 10), m.flowReach(0, 5, 14));
    try testing.expect(m.placeDam(4, 5, 14, @intFromEnum(Dir.e), .execute).ok());
    try testing.expectEqual(@as(u32, 5), m.flowReach(0, 5, 14));
    try testing.expectEqual(@as(u32, 5), m.flowReach(9, 5, 14));
    // a module can still use the tile next to the dam (dams take no quadrants)
    try testing.expect(m.placeModule(4, 5, 18, 2, 0xF, 0, 1, .query).ok());
}

test "large objects are all-or-nothing and rotate" {
    var m = try newMap();
    defer m.deinit();
    try testing.expect(m.placeModule(9, 2, 14, 4, 0b0100, 0, 1, .execute).ok());
    // 3x2 vial bench whose footprint covers (9,2): refused, nothing written
    const live = m.live;
    try testing.expectEqual(Status.no_clearance, m.placeLarge(7, 1, 3, 2, 0, 14, 8, 7, .execute).status);
    try testing.expectEqual(live, m.live);
    // rotated 90 degrees it extends to -x and misses (9,2)
    const r = m.placeLarge(7, 1, 3, 2, 1, 14, 8, 7, .execute);
    try testing.expect(r.ok());
    try testing.expectEqual(live + 6, m.live);
    const g = m.elems[r.index].group;
    // removing via any piece removes all six
    try testing.expectEqual(@as(u32, 6), m.removeLarge(6, 3, g, 3, 2, 1, 5));
    try testing.expectEqual(live, m.live);
    try check(&m);
}

test "pool compaction reclaims holes without allocation" {
    var m = try Map.init(testing.allocator, 8, 8, 8 * 8 * 2 + 2, 14); // inserts need run+1 free slots
    defer m.deinit();
    var i: u32 = 0;
    while (i < 500) : (i += 1) {
        const x: i32 = @intCast(i % 8);
        const y: i32 = @intCast((i / 8) % 8);
        try testing.expect(m.placeModule(x, y, 20, 2, 0xF, 0, 1, .execute).ok());
        _ = m.clearRect(x, y, x, y, false);
    }
    try check(&m);
    try testing.expectEqual(@as(u32, 64), m.live);
    // fill: pool holds 128, 64 surfaces + 64 modules fits exactly after compaction
    var y: i32 = 0;
    while (y < 8) : (y += 1) {
        var x: i32 = 0;
        while (x < 8) : (x += 1) try testing.expect(m.placeModule(x, y, 20, 2, 0xF, 0, 1, .execute).ok());
    }
    try testing.expectEqual(Status.pool_full, m.placeModule(0, 0, 30, 2, 0xF, 0, 1, .execute).status);
    try check(&m);
}

test "emit walks back to front in every rotation" {
    var m = try newMap();
    defer m.deinit();
    _ = m.placeModule(0, 0, 14, 4, 0xF, 0, 1, .execute);
    var buf: [16 * 16 * 2]Map.Instance = undefined;
    for (0..4) |r| {
        const n = m.emit(@intCast(r), 255, &buf);
        try testing.expectEqual(@as(u32, 257), n);
        // screen y of tile tops never decreases by more than a tile when going front-ward
        var prev_row: i32 = -1;
        for (buf[0..n]) |inst| {
            if (inst.sprite >> 8 != @intFromEnum(Kind.surface)) continue;
            const row = @divFloor(@as(i32, inst.sy) + 14 * 8, 16);
            try testing.expect(row >= prev_row);
            prev_row = row;
        }
    }
    // clipping (the see-through / cut-away view) drops everything whose base is above z
    try testing.expectEqual(@as(u32, 0), m.emit(0, 13, &buf));
    try testing.expectEqual(@as(u32, 257), m.emit(0, 14, &buf));
}
