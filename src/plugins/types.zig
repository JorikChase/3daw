//! Shared plugin types (WS-P).
const std = @import("std");
const core = @import("core");

pub const Format = core.project.PluginFormat; // vst3, au, clap

/// One catalog entry (one plugin class; a bundle may hold several).
/// Strings are owned by whoever made the Info (the Catalog's arena, or the caller).
pub const Info = struct {
    format: Format,
    /// Same id as `core.PluginRef.uid`: VST3 class id (32 hex chars), AU "type:subtype:manufacturer",
    /// CLAP plugin id.
    uid: []const u8,
    name: []const u8,
    vendor: []const u8 = "",
    version: []const u8 = "",
    is_instrument: bool = false,
    /// Main-bus channel counts as the plugin reports them (VST3/AU include sidechain buses).
    n_in: u32 = 2,
    n_out: u32 = 2,
    /// VST3/CLAP bundle path; AU: JUCE identifier ("AudioUnit:Effects/aufx,dely,appl").
    path: []const u8 = "",
    /// Bundle mtime (s) at scan time; rescans skip unchanged bundles.
    mtime: i64 = 0,
};

/// A plugin parameter, normalised like every value in 3DAW (core.ParamAddr, D51).
pub const Param = struct {
    /// Stable format id: CLAP clap_id, VST3 ParamID, AU parameter id.
    id: u32,
    name: []const u8,
    /// Always 0..1: `value` and `default` are normalised for every format. (Kept so callers that
    /// map value ↔ min..max keep working unchanged.)
    min: f64 = 0,
    max: f64 = 1,
    default: f64 = 0,
    value: f64 = 0,
    /// 0 = continuous; else the number of steps (stepped/enum params).
    steps: u32 = 0,
    /// The plugin's own (plain) range: CLAP min/max; VST3/AU expose only normalised values, so 0..1.
    /// Use `Instance.valueToText` for display.
    plain_min: f64 = 0,
    plain_max: f64 = 1,
    automatable: bool = true,
};

/// A parameter change at a sample offset inside the block given to `Instance.processEvents`.
/// Sorted by `offset`. `value` is normalised 0..1.
pub const ParamEvent = extern struct { offset: u32, param: u32, value: f32 };

/// A modulation offset (D52) at a sample offset: the parameter plays at clamp(base + amount),
/// non-destructively (the plugin's own value stays `base`). `amount` is normalised -1..1 and holds
/// until the next ModEvent for that param. Sorted by `offset`.
pub const ModEvent = extern struct { offset: u32, param: u32, amount: f32 };

pub const Events = struct {
    params: []const ParamEvent = &.{},
    mods: []const ModEvent = &.{},
};

pub const TouchPhase = enum(u8) { begin = 0, change = 1, end = 2 };

/// An edit made in the plugin's own editor (D51 capture): begin/change/end of a gesture.
pub const ParamTouch = extern struct { param: u32, value: f32, phase: TouchPhase };

/// Bounded multi-producer / single-consumer queue (Vyukov) for touches: the plugin may report
/// edits from its UI thread and its audio thread; the main thread drains. Lock-free, no alloc.
pub const TouchQueue = struct {
    pub const cap = 1024;
    const Cell = struct { seq: std.atomic.Value(u32), item: ParamTouch };
    cells: [cap]Cell = blk: {
        @setEvalBranchQuota(10000);
        var c: [cap]Cell = undefined;
        for (&c, 0..) |*x, i| x.* = .{ .seq = .init(i), .item = undefined };
        break :blk c;
    },
    enq: std.atomic.Value(u32) = .init(0),
    deq: u32 = 0,
    dropped: std.atomic.Value(u32) = .init(0),

    pub fn push(q: *TouchQueue, t: ParamTouch) bool {
        var pos = q.enq.load(.monotonic);
        while (true) {
            const cell = &q.cells[pos % cap];
            const seq = cell.seq.load(.acquire);
            const dif = @as(i32, @bitCast(seq -% pos));
            if (dif == 0) {
                if (q.enq.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |p| {
                    pos = p;
                    continue;
                }
                cell.item = t;
                cell.seq.store(pos +% 1, .release);
                return true;
            } else if (dif < 0) {
                _ = q.dropped.fetchAdd(1, .monotonic);
                return false;
            } else pos = q.enq.load(.monotonic);
        }
    }

    pub fn pop(q: *TouchQueue) ?ParamTouch {
        const cell = &q.cells[q.deq % cap];
        const seq = cell.seq.load(.acquire);
        if (seq != q.deq +% 1) return null;
        const t = cell.item;
        cell.seq.store(q.deq +% cap, .release);
        q.deq +%= 1;
        return t;
    }
};

/// Per-parameter lookup, sorted by id, built on the main thread at load (audio thread reads only).
pub const ParamSlot = struct {
    id: u32,
    /// JUCE parameter index (VST3/AU); CLAP: index in clap.params.
    index: i32,
    plain_min: f64 = 0,
    plain_max: f64 = 1,
    stepped: bool = false,
    cookie: ?*anyopaque = null,

    pub fn toPlain(s: *const ParamSlot, norm: f64) f64 {
        const v = s.plain_min + std.math.clamp(norm, 0, 1) * (s.plain_max - s.plain_min);
        return if (s.stepped) @round(v) else v;
    }
    pub fn toNorm(s: *const ParamSlot, plain: f64) f64 {
        const span = s.plain_max - s.plain_min;
        return if (span > 0) std.math.clamp((plain - s.plain_min) / span, 0, 1) else 0;
    }
};

pub fn findSlot(slots: []const ParamSlot, id: u32) ?usize {
    var lo: usize = 0;
    var hi: usize = slots.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (slots[mid].id == id) return mid;
        if (slots[mid].id < id) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub fn sortSlots(slots: []ParamSlot) void {
    std.mem.sort(ParamSlot, slots, {}, struct {
        fn lt(_: void, l: ParamSlot, r: ParamSlot) bool {
            return l.id < r.id;
        }
    }.lt);
}

/// Rectangle in a parent NSView, top-left origin, points.
pub const Rect = struct { x: f64 = 0, y: f64 = 0, w: f64, h: f64 };

/// Single-producer (main thread) / single-consumer (audio thread) queue of parameter changes
/// (normalised values).
/// Fixed capacity, no allocation, no locks: when full, setParam reports false.
pub const ParamQueue = struct {
    pub const cap = 512;
    pub const Item = extern struct { id: u32, _pad: u32 = 0, value: f64 };
    head: std.atomic.Value(u32) = .init(0), // written by consumer
    tail: std.atomic.Value(u32) = .init(0), // written by producer
    items: [cap]Item = undefined,

    pub fn push(q: *ParamQueue, id: u32, value: f64) bool {
        const t = q.tail.load(.monotonic);
        if (t -% q.head.load(.acquire) >= cap) return false;
        q.items[t % cap] = .{ .id = id, .value = value };
        q.tail.store(t +% 1, .release);
        return true;
    }

    pub fn pop(q: *ParamQueue) ?Item {
        const h = q.head.load(.monotonic);
        if (h == q.tail.load(.acquire)) return null;
        const it = q.items[h % cap];
        q.head.store(h +% 1, .release);
        return it;
    }
};

/// Fixed copy of a string for extern/shared-memory structs.
pub fn Str(comptime n: usize) type {
    return extern struct {
        buf: [n]u8 = @splat(0),
        pub fn from(s: []const u8) @This() {
            var r: @This() = .{};
            const k = @min(n - 1, s.len);
            @memcpy(r.buf[0..k], s[0..k]);
            return r;
        }
        pub fn slice(s: *const @This()) []const u8 {
            return std.mem.sliceTo(&s.buf, 0);
        }
    };
}

test "param queue wraps and stays FIFO" {
    var q: ParamQueue = .{};
    for (0..3) |round| {
        for (0..ParamQueue.cap) |i| try std.testing.expect(q.push(@intCast(i), @floatFromInt(round)));
        try std.testing.expect(!q.push(0, 0));
        for (0..ParamQueue.cap) |i| try std.testing.expectEqual(@as(u32, @intCast(i)), q.pop().?.id);
        try std.testing.expect(q.pop() == null);
    }
}

test "touch queue: multi-producer FIFO per producer, drops when full" {
    const q = try std.testing.allocator.create(TouchQueue);
    defer std.testing.allocator.destroy(q);
    q.* = .{};
    const N = 400;
    const P = struct {
        fn run(qq: *TouchQueue, base: u32) void {
            var i: u32 = 0;
            while (i < N) : (i += 1) while (!qq.push(.{ .param = base + i, .value = 0, .phase = .change })) std.atomic.spinLoopHint();
        }
    };
    const t1 = try std.Thread.spawn(.{}, P.run, .{ q, 0 });
    const t2 = try std.Thread.spawn(.{}, P.run, .{ q, 10000 });
    var last = [2]i64{ -1, -1 };
    var got: u32 = 0;
    while (got < 2 * N) {
        const t = q.pop() orelse continue;
        const k: usize = if (t.param >= 10000) 1 else 0;
        const v: i64 = t.param - @as(u32, if (k == 1) 10000 else 0);
        try std.testing.expect(v > last[k]);
        last[k] = v;
        got += 1;
    }
    t1.join();
    t2.join();
    for (0..TouchQueue.cap) |_| _ = q.push(.{ .param = 1, .value = 0, .phase = .begin });
    try std.testing.expect(!q.push(.{ .param = 1, .value = 0, .phase = .begin }));
}
