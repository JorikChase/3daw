//! Realtime-safe primitives: a wait-free single-producer/single-consumer ring and an atomic
//! graph slot with deferred reclamation. Nothing here allocates, locks or makes a syscall.
const std = @import("std");

const cache_line = 128; // Apple Silicon L1 line is 128 bytes; avoids false sharing.

/// `std.atomic.Value(T)`, except on wasm32 (the web build, src/web) where Zig only allows atomics up
/// to 32 bits: there 64-bit values use `Wide`, a spin-locked cell with the same methods.
pub fn Atomic(comptime T: type) type {
    if (@import("builtin").cpu.arch == .wasm32 and @bitSizeOf(T) > 32) return Wide(T);
    return std.atomic.Value(T);
}

/// 64-bit atomic on wasm32: a 32-bit lock word guards the value (held for a few instructions).
pub fn Wide(comptime T: type) type {
    return struct {
        const Self = @This();
        raw: T,
        lock: std.atomic.Value(u32) = .init(0),

        pub fn init(v: T) Self {
            return .{ .raw = v };
        }
        inline fn acquireLock(s: *Self) void {
            while (s.lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        }
        inline fn releaseLock(s: *Self) void {
            s.lock.store(0, .release);
        }
        pub fn load(s: *const Self, comptime _: std.builtin.AtomicOrder) T {
            const m: *Self = @constCast(s);
            m.acquireLock();
            defer m.releaseLock();
            return m.raw;
        }
        pub fn store(s: *Self, v: T, comptime _: std.builtin.AtomicOrder) void {
            s.acquireLock();
            defer s.releaseLock();
            s.raw = v;
        }
        pub fn swap(s: *Self, v: T, comptime _: std.builtin.AtomicOrder) T {
            s.acquireLock();
            defer s.releaseLock();
            const old = s.raw;
            s.raw = v;
            return old;
        }
        pub fn fetchAdd(s: *Self, v: T, comptime _: std.builtin.AtomicOrder) T {
            s.acquireLock();
            defer s.releaseLock();
            const old = s.raw;
            s.raw +%= v;
            return old;
        }
        pub fn fetchSub(s: *Self, v: T, comptime _: std.builtin.AtomicOrder) T {
            s.acquireLock();
            defer s.releaseLock();
            const old = s.raw;
            s.raw -%= v;
            return old;
        }
        pub fn fetchMax(s: *Self, v: T, comptime _: std.builtin.AtomicOrder) T {
            s.acquireLock();
            defer s.releaseLock();
            const old = s.raw;
            s.raw = @max(old, v);
            return old;
        }
        pub fn fetchMin(s: *Self, v: T, comptime _: std.builtin.AtomicOrder) T {
            s.acquireLock();
            defer s.releaseLock();
            const old = s.raw;
            s.raw = @min(old, v);
            return old;
        }
        pub fn cmpxchgStrong(s: *Self, expected: T, new: T, comptime _: std.builtin.AtomicOrder, comptime _: std.builtin.AtomicOrder) ?T {
            s.acquireLock();
            defer s.releaseLock();
            if (s.raw != expected) return s.raw;
            s.raw = new;
            return null;
        }
        pub fn cmpxchgWeak(s: *Self, expected: T, new: T, comptime a: std.builtin.AtomicOrder, comptime b: std.builtin.AtomicOrder) ?T {
            return s.cmpxchgStrong(expected, new, a, b);
        }
    };
}

/// Bounded wait-free SPSC queue. `capacity` must be a power of two.
/// Producer and consumer each own one index; the other side only reads it (acquire/release).
pub fn Spsc(comptime T: type, comptime capacity: usize) type {
    std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        const Self = @This();
        head: std.atomic.Value(usize) align(cache_line) = .init(0), // consumer reads here
        tail: std.atomic.Value(usize) align(cache_line) = .init(0), // producer writes here
        items: [capacity]T align(cache_line) = undefined,

        pub fn push(self: *Self, v: T) bool {
            const t = self.tail.load(.monotonic);
            if (t -% self.head.load(.acquire) == capacity) return false;
            self.items[t & (capacity - 1)] = v;
            self.tail.store(t +% 1, .release);
            return true;
        }

        pub fn peek(self: *Self) ?*const T {
            const h = self.head.load(.monotonic);
            if (h == self.tail.load(.acquire)) return null;
            return &self.items[h & (capacity - 1)];
        }

        pub fn pop(self: *Self) ?T {
            const h = self.head.load(.monotonic);
            if (h == self.tail.load(.acquire)) return null;
            const v = self.items[h & (capacity - 1)];
            self.head.store(h +% 1, .release);
            return v;
        }

        pub fn freeSlots(self: *Self) usize {
            return capacity - (self.tail.load(.acquire) -% self.head.load(.acquire));
        }
    };
}

/// Publish-and-retire slot for an immutable object (the compiled graph).
///  - Control thread: `publish(new)` — atomically replaces the pending pointer. If the audio
///    thread never picked up the previous pending one, it comes back to the caller to free.
///  - Audio thread: `acquire(current)` at the top of each cycle — if something is pending and
///    the retire queue has room, swap it in and push the old one to the retire queue.
///  - Control thread: `drainRetired()` frees what the audio thread no longer uses.
/// The audio thread never frees memory; the control thread never touches the active pointer.
pub fn Slot(comptime T: type) type {
    return struct {
        const Self = @This();
        pending: std.atomic.Value(?*T) = .init(null),
        retired: Spsc(*T, 64) = .{},
        swaps: Atomic(u64) = .init(0),

        pub fn publish(self: *Self, new: *T) ?*T {
            return self.pending.swap(new, .acq_rel);
        }

        /// RT-safe. Returns the graph to use for this cycle.
        pub fn acquire(self: *Self, current: *T) *T {
            if (self.pending.load(.monotonic) == null) return current;
            if (self.retired.freeSlots() == 0) return current; // control thread is behind; try next cycle
            const next = self.pending.swap(null, .acq_rel) orelse return current;
            _ = self.retired.push(current);
            _ = self.swaps.fetchAdd(1, .monotonic);
            return next;
        }

        pub fn drainRetired(self: *Self) ?*T {
            return self.retired.pop();
        }
    };
}

test "spsc order and capacity" {
    var q: Spsc(u32, 4) = .{};
    try std.testing.expect(q.push(1));
    try std.testing.expect(q.push(2));
    try std.testing.expect(q.push(3));
    try std.testing.expect(q.push(4));
    try std.testing.expect(!q.push(5));
    try std.testing.expectEqual(@as(u32, 1), q.peek().?.*);
    try std.testing.expectEqual(@as(?u32, 1), q.pop());
    try std.testing.expect(q.push(5));
    try std.testing.expectEqual(@as(?u32, 2), q.pop());
    try std.testing.expectEqual(@as(?u32, 3), q.pop());
    try std.testing.expectEqual(@as(?u32, 4), q.pop());
    try std.testing.expectEqual(@as(?u32, 5), q.pop());
    try std.testing.expectEqual(@as(?u32, null), q.pop());
}

test "spsc across threads" {
    const Q = Spsc(u64, 256);
    const q = try std.testing.allocator.create(Q);
    defer std.testing.allocator.destroy(q);
    q.* = .{};
    const n: u64 = 200_000;
    const Producer = struct {
        fn run(qq: *Q) void {
            var i: u64 = 0;
            while (i < n) {
                if (qq.push(i)) i += 1 else std.atomic.spinLoopHint();
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Producer.run, .{q});
    var expect: u64 = 0;
    while (expect < n) {
        if (q.pop()) |v| {
            try std.testing.expectEqual(expect, v);
            expect += 1;
        } else std.atomic.spinLoopHint();
    }
    th.join();
}

test "slot publish/acquire/retire" {
    var a: u32 = 1;
    var b: u32 = 2;
    var c: u32 = 3;
    var s: Slot(u32) = .{};
    var cur: *u32 = &a;
    try std.testing.expectEqual(@as(?*u32, null), s.publish(&b));
    // a second publish before the audio thread looked: b comes back to be freed by control
    try std.testing.expectEqual(@as(?*u32, &b), s.publish(&c));
    cur = s.acquire(cur);
    try std.testing.expectEqual(&c, cur);
    try std.testing.expectEqual(@as(?*u32, &a), s.drainRetired());
    try std.testing.expectEqual(@as(?*u32, null), s.drainRetired());
}

// ---------------------------------------------------------------- realtime tripwire hook

/// Realtime tripwire (docs/perf/2026-12.md). When the process runs with the `rtcheck` interposer
/// (`DYLD_INSERT_LIBRARIES=zig-out/lib/librtcheck.dylib`, done by `zig build bench` and
/// `zig build test-rt`), `tripwire.enter()` / `leave()` mark the calling thread as an audio
/// thread, and the interposer counts every malloc/free, lock, wait and blocking syscall made on it.
/// Without the interposer both are a single load and an untaken branch.
pub const tripwire = struct {
    pub const Counts = extern struct {
        alloc: u64 = 0,
        lock: u64 = 0,
        wait: u64 = 0,
        syscall: u64 = 0,
        /// Name of the first offending function (NUL-terminated).
        first: [48]u8 = @splat(0),
    };
    const SetFn = *const fn (on: bool) callconv(.c) void;
    const ReadFn = *const fn (out: *Counts) callconv(.c) void;

    var set_fn: ?SetFn = null;
    var read_fn: ?ReadFn = null;
    var resolved = std.atomic.Value(bool).init(false);

    /// Look the interposer up (control thread, once). True when it is loaded.
    pub fn init() bool {
        if (comptime @import("builtin").target.os.tag != .macos) return false else if (!resolved.load(.acquire)) {
            const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2)))); // macOS RTLD_DEFAULT
            set_fn = @ptrCast(@alignCast(std.c.dlsym(rtld_default, "tdaw_rt_set")));
            read_fn = @ptrCast(@alignCast(std.c.dlsym(rtld_default, "tdaw_rt_read")));
            resolved.store(true, .release);
        }
        return set_fn != null;
    }

    pub inline fn enter() void {
        if (set_fn) |f| f(true);
    }

    pub inline fn leave() void {
        if (set_fn) |f| f(false);
    }

    /// Violations so far (all threads), or null without the interposer.
    pub fn read() ?Counts {
        const f = read_fn orelse return null;
        var c: Counts = .{};
        f(&c);
        return c;
    }

    pub fn total(c: Counts) u64 {
        return c.alloc + c.lock + c.wait + c.syscall;
    }
};

// ---- clock (ports, docs/ports/README.md)

extern fn clock_gettime_nsec_np(clock: c_int) u64;
extern "kernel32" fn QueryPerformanceCounter(out: *i64) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceFrequency(out: *i64) callconv(.winapi) c_int;

/// Monotonic nanoseconds. macOS (and the web build, where the page implements the import):
/// `clock_gettime_nsec_np(clock)`; Linux: CLOCK_MONOTONIC; Windows: QueryPerformanceCounter.
/// For timing and pacing on the UI / control threads.
pub fn clockNs(clock: c_int) u64 {
    switch (@import("builtin").os.tag) {
        .linux => {
            var ts: std.c.timespec = undefined;
            _ = std.c.clock_gettime(.MONOTONIC, &ts);
            return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
        },
        .windows => {
            var c: i64 = 0;
            var f: i64 = 1;
            _ = QueryPerformanceCounter(&c);
            _ = QueryPerformanceFrequency(&f);
            return @intCast(@divTrunc(@as(i128, c) * std.time.ns_per_s, @max(f, 1)));
        },
        else => return clock_gettime_nsec_np(clock),
    }
}

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

/// This process's id (std.c.getpid is a HANDLE on Windows).
pub fn pid() i32 {
    return switch (@import("builtin").os.tag) {
        .windows => @bitCast(GetCurrentProcessId()),
        else => std.c.getpid(),
    };
}
