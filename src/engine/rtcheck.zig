//! Realtime tripwire: an interposer dylib (macOS `__DATA,__interpose`) loaded with
//! `DYLD_INSERT_LIBRARIES`. A thread marks itself realtime with `tdaw_rt_set(true)` (core.rt.tripwire
//! does this around every engine cycle); while it is marked, every call below is counted as a
//! violation and the first offender's name is kept. Calls pass through unchanged, so a violation
//! never changes behaviour, it only shows up in the counts (`zig build bench`, `zig build test-rt`).
//!
//!   alloc    malloc calloc realloc free posix_memalign aligned_alloc valloc malloc_zone_*
//!   lock     pthread_mutex_lock/trylock, pthread_rwlock_*, os_unfair_lock_lock, dispatch_sync
//!   wait     pthread_cond_wait/timedwait, semaphore_wait, dispatch_semaphore_wait,
//!            __ulock_wait (Zig's futex), usleep, nanosleep, sched_yield
//!   syscall  read write open close pread pwrite fsync mmap munmap mach_msg kevent select poll
//!
//! Not checked: inline atomics and spin loops (by design lock-free), code that enters the kernel
//! without a libSystem call.
const std = @import("std");

/// Threads currently marked realtime, by `pthread_self()` (no thread-locals: their lazy setup
/// calls malloc, which would re-enter the interposer). 0 = free slot.
const max_rt = 16;
var rt_threads: [max_rt]std.atomic.Value(usize) = @splat(.init(0));
var n_marked = std.atomic.Value(u32).init(0);

extern "c" fn pthread_self() usize;

inline fn inRt() bool {
    if (n_marked.load(.monotonic) == 0) return false; // fast path: nobody is in a cycle
    const me = pthread_self();
    for (&rt_threads) |*t| if (t.load(.monotonic) == me) return true;
    return false;
}

const Counts = extern struct {
    alloc: u64 = 0,
    lock: u64 = 0,
    wait: u64 = 0,
    syscall: u64 = 0,
    first: [48]u8 = @splat(0),
};

var c_alloc = std.atomic.Value(u64).init(0);
var c_lock = std.atomic.Value(u64).init(0);
var c_wait = std.atomic.Value(u64).init(0);
var c_sys = std.atomic.Value(u64).init(0);
var first: [48]u8 = @splat(0);
var first_set = std.atomic.Value(bool).init(false);

const Cat = enum { alloc, lock, wait, syscall };

inline fn hit(comptime cat: Cat, comptime name: []const u8) void {
    if (!inRt()) return;
    _ = switch (cat) {
        .alloc => c_alloc.fetchAdd(1, .monotonic),
        .lock => c_lock.fetchAdd(1, .monotonic),
        .wait => c_wait.fetchAdd(1, .monotonic),
        .syscall => c_sys.fetchAdd(1, .monotonic),
    };
    if (first_set.cmpxchgStrong(false, true, .acq_rel, .monotonic) == null) {
        const n = @min(name.len, first.len - 1);
        @memcpy(first[0..n], name[0..n]);
    }
}

export fn tdaw_rt_set(on: bool) callconv(.c) void {
    const me = pthread_self();
    if (on) {
        for (&rt_threads) |*t| if (t.load(.monotonic) == me) return;
        for (&rt_threads) |*t| if (t.cmpxchgStrong(0, me, .acq_rel, .monotonic) == null) {
            _ = n_marked.fetchAdd(1, .acq_rel);
            return;
        };
    } else {
        for (&rt_threads) |*t| if (t.cmpxchgStrong(me, 0, .acq_rel, .monotonic) == null) {
            _ = n_marked.fetchSub(1, .acq_rel);
            return;
        };
    }
}

export fn tdaw_rt_read(out: *Counts) callconv(.c) void {
    out.* = .{
        .alloc = c_alloc.load(.monotonic),
        .lock = c_lock.load(.monotonic),
        .wait = c_wait.load(.monotonic),
        .syscall = c_sys.load(.monotonic),
        .first = if (first_set.load(.acquire)) first else @splat(0),
    };
}

// ---------------------------------------------------------------- originals (libSystem)

extern "c" fn malloc(n: usize) ?*anyopaque;
extern "c" fn calloc(a: usize, b: usize) ?*anyopaque;
extern "c" fn realloc(p: ?*anyopaque, n: usize) ?*anyopaque;
extern "c" fn free(p: ?*anyopaque) void;
extern "c" fn posix_memalign(out: *?*anyopaque, al: usize, n: usize) c_int;
extern "c" fn aligned_alloc(al: usize, n: usize) ?*anyopaque;
extern "c" fn valloc(n: usize) ?*anyopaque;
extern "c" fn malloc_zone_malloc(z: ?*anyopaque, n: usize) ?*anyopaque;
extern "c" fn malloc_zone_calloc(z: ?*anyopaque, a: usize, b: usize) ?*anyopaque;
extern "c" fn malloc_zone_realloc(z: ?*anyopaque, p: ?*anyopaque, n: usize) ?*anyopaque;
extern "c" fn malloc_zone_free(z: ?*anyopaque, p: ?*anyopaque) void;
extern "c" fn malloc_zone_memalign(z: ?*anyopaque, al: usize, n: usize) ?*anyopaque;

extern "c" fn pthread_mutex_lock(m: *anyopaque) c_int;
extern "c" fn pthread_mutex_trylock(m: *anyopaque) c_int;
extern "c" fn pthread_rwlock_rdlock(m: *anyopaque) c_int;
extern "c" fn pthread_rwlock_wrlock(m: *anyopaque) c_int;
extern "c" fn os_unfair_lock_lock(m: *anyopaque) void;
extern "c" fn dispatch_sync(q: ?*anyopaque, b: ?*anyopaque) void;

extern "c" fn pthread_cond_wait(c: *anyopaque, m: *anyopaque) c_int;
extern "c" fn pthread_cond_timedwait(c: *anyopaque, m: *anyopaque, t: *const anyopaque) c_int;
extern "c" fn semaphore_wait(s: u32) c_int;
extern "c" fn dispatch_semaphore_wait(s: ?*anyopaque, t: u64) isize;
extern "c" fn __ulock_wait(op: u32, addr: ?*anyopaque, value: u64, timeout: u32) c_int;
extern "c" fn usleep(us: c_uint) c_int;
extern "c" fn nanosleep(a: *const anyopaque, b: ?*anyopaque) c_int;
extern "c" fn sched_yield() c_int;

extern "c" fn read(fd: c_int, b: ?*anyopaque, n: usize) isize;
extern "c" fn write(fd: c_int, b: ?*const anyopaque, n: usize) isize;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn pread(fd: c_int, b: ?*anyopaque, n: usize, off: i64) isize;
extern "c" fn pwrite(fd: c_int, b: ?*const anyopaque, n: usize, off: i64) isize;
extern "c" fn fsync(fd: c_int) c_int;
extern "c" fn mmap(a: ?*anyopaque, n: usize, p: c_int, f: c_int, fd: c_int, off: i64) ?*anyopaque;
extern "c" fn munmap(a: ?*anyopaque, n: usize) c_int;
extern "c" fn mach_msg(m: ?*anyopaque, o: c_int, s: u32, r: u32, n: u32, t: u32, p: u32) c_int;
extern "c" fn kevent(kq: c_int, a: ?*const anyopaque, na: c_int, b: ?*anyopaque, nb: c_int, t: ?*const anyopaque) c_int;
extern "c" fn select(n: c_int, a: ?*anyopaque, b: ?*anyopaque, c: ?*anyopaque, t: ?*anyopaque) c_int;
extern "c" fn poll(f: ?*anyopaque, n: c_uint, t: c_int) c_int;

// ---------------------------------------------------------------- replacements

fn r_malloc(n: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "malloc");
    return malloc(n);
}
fn r_calloc(a: usize, b: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "calloc");
    return calloc(a, b);
}
fn r_realloc(p: ?*anyopaque, n: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "realloc");
    return realloc(p, n);
}
fn r_free(p: ?*anyopaque) callconv(.c) void {
    if (p != null) hit(.alloc, "free");
    free(p);
}
fn r_posix_memalign(out: *?*anyopaque, al: usize, n: usize) callconv(.c) c_int {
    hit(.alloc, "posix_memalign");
    return posix_memalign(out, al, n);
}
fn r_aligned_alloc(al: usize, n: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "aligned_alloc");
    return aligned_alloc(al, n);
}
fn r_valloc(n: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "valloc");
    return valloc(n);
}
fn r_zmalloc(z: ?*anyopaque, n: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "malloc_zone_malloc");
    return malloc_zone_malloc(z, n);
}
fn r_zcalloc(z: ?*anyopaque, a: usize, b: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "malloc_zone_calloc");
    return malloc_zone_calloc(z, a, b);
}
fn r_zrealloc(z: ?*anyopaque, p: ?*anyopaque, n: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "malloc_zone_realloc");
    return malloc_zone_realloc(z, p, n);
}
fn r_zfree(z: ?*anyopaque, p: ?*anyopaque) callconv(.c) void {
    if (p != null) hit(.alloc, "malloc_zone_free");
    malloc_zone_free(z, p);
}
fn r_zmemalign(z: ?*anyopaque, al: usize, n: usize) callconv(.c) ?*anyopaque {
    hit(.alloc, "malloc_zone_memalign");
    return malloc_zone_memalign(z, al, n);
}

fn r_mutex_lock(m: *anyopaque) callconv(.c) c_int {
    hit(.lock, "pthread_mutex_lock");
    return pthread_mutex_lock(m);
}
fn r_mutex_trylock(m: *anyopaque) callconv(.c) c_int {
    hit(.lock, "pthread_mutex_trylock");
    return pthread_mutex_trylock(m);
}
fn r_rdlock(m: *anyopaque) callconv(.c) c_int {
    hit(.lock, "pthread_rwlock_rdlock");
    return pthread_rwlock_rdlock(m);
}
fn r_wrlock(m: *anyopaque) callconv(.c) c_int {
    hit(.lock, "pthread_rwlock_wrlock");
    return pthread_rwlock_wrlock(m);
}
fn r_unfair(m: *anyopaque) callconv(.c) void {
    hit(.lock, "os_unfair_lock_lock");
    os_unfair_lock_lock(m);
}
fn r_dispatch_sync(q: ?*anyopaque, b: ?*anyopaque) callconv(.c) void {
    hit(.lock, "dispatch_sync");
    dispatch_sync(q, b);
}

fn r_cond_wait(c: *anyopaque, m: *anyopaque) callconv(.c) c_int {
    hit(.wait, "pthread_cond_wait");
    return pthread_cond_wait(c, m);
}
fn r_cond_timedwait(c: *anyopaque, m: *anyopaque, t: *const anyopaque) callconv(.c) c_int {
    hit(.wait, "pthread_cond_timedwait");
    return pthread_cond_timedwait(c, m, t);
}
fn r_sem_wait(s: u32) callconv(.c) c_int {
    hit(.wait, "semaphore_wait");
    return semaphore_wait(s);
}
fn r_dsem_wait(s: ?*anyopaque, t: u64) callconv(.c) isize {
    hit(.wait, "dispatch_semaphore_wait");
    return dispatch_semaphore_wait(s, t);
}
fn r_ulock_wait(op: u32, addr: ?*anyopaque, value: u64, timeout: u32) callconv(.c) c_int {
    hit(.wait, "__ulock_wait");
    return __ulock_wait(op, addr, value, timeout);
}
fn r_usleep(us: c_uint) callconv(.c) c_int {
    hit(.wait, "usleep");
    return usleep(us);
}
fn r_nanosleep(a: *const anyopaque, b: ?*anyopaque) callconv(.c) c_int {
    hit(.wait, "nanosleep");
    return nanosleep(a, b);
}
fn r_sched_yield() callconv(.c) c_int {
    hit(.wait, "sched_yield");
    return sched_yield();
}

fn r_read(fd: c_int, b: ?*anyopaque, n: usize) callconv(.c) isize {
    hit(.syscall, "read");
    return read(fd, b, n);
}
fn r_write(fd: c_int, b: ?*const anyopaque, n: usize) callconv(.c) isize {
    hit(.syscall, "write");
    return write(fd, b, n);
}
fn r_open(path: [*:0]const u8, flags: c_int, mode: c_uint) callconv(.c) c_int {
    hit(.syscall, "open");
    return open(path, flags, mode);
}
fn r_close(fd: c_int) callconv(.c) c_int {
    hit(.syscall, "close");
    return close(fd);
}
fn r_pread(fd: c_int, b: ?*anyopaque, n: usize, off: i64) callconv(.c) isize {
    hit(.syscall, "pread");
    return pread(fd, b, n, off);
}
fn r_pwrite(fd: c_int, b: ?*const anyopaque, n: usize, off: i64) callconv(.c) isize {
    hit(.syscall, "pwrite");
    return pwrite(fd, b, n, off);
}
fn r_fsync(fd: c_int) callconv(.c) c_int {
    hit(.syscall, "fsync");
    return fsync(fd);
}
fn r_mmap(a: ?*anyopaque, n: usize, p: c_int, f: c_int, fd: c_int, off: i64) callconv(.c) ?*anyopaque {
    hit(.syscall, "mmap");
    return mmap(a, n, p, f, fd, off);
}
fn r_munmap(a: ?*anyopaque, n: usize) callconv(.c) c_int {
    hit(.syscall, "munmap");
    return munmap(a, n);
}
fn r_mach_msg(m: ?*anyopaque, o: c_int, s: u32, r: u32, n: u32, t: u32, p: u32) callconv(.c) c_int {
    hit(.syscall, "mach_msg");
    return mach_msg(m, o, s, r, n, t, p);
}
fn r_kevent(kq: c_int, a: ?*const anyopaque, na: c_int, b: ?*anyopaque, nb: c_int, t: ?*const anyopaque) callconv(.c) c_int {
    hit(.syscall, "kevent");
    return kevent(kq, a, na, b, nb, t);
}
fn r_select(n: c_int, a: ?*anyopaque, b: ?*anyopaque, c: ?*anyopaque, t: ?*anyopaque) callconv(.c) c_int {
    hit(.syscall, "select");
    return select(n, a, b, c, t);
}
fn r_poll(f: ?*anyopaque, n: c_uint, t: c_int) callconv(.c) c_int {
    hit(.syscall, "poll");
    return poll(f, n, t);
}

const Interpose = extern struct { replacement: *const anyopaque, original: *const anyopaque };

fn ip(comptime repl: anytype, comptime orig: anytype) Interpose {
    return .{ .replacement = @ptrCast(repl), .original = @ptrCast(orig) };
}

export const tdaw_interpose linksection("__DATA,__interpose") = [_]Interpose{
    ip(&r_malloc, &malloc),                     ip(&r_calloc, &calloc),                         ip(&r_realloc, &realloc),
    ip(&r_free, &free),                         ip(&r_posix_memalign, &posix_memalign),         ip(&r_aligned_alloc, &aligned_alloc),
    ip(&r_valloc, &valloc),                     ip(&r_zmalloc, &malloc_zone_malloc),            ip(&r_zcalloc, &malloc_zone_calloc),
    ip(&r_zrealloc, &malloc_zone_realloc),      ip(&r_zfree, &malloc_zone_free),                ip(&r_zmemalign, &malloc_zone_memalign),
    ip(&r_mutex_lock, &pthread_mutex_lock),     ip(&r_mutex_trylock, &pthread_mutex_trylock),   ip(&r_rdlock, &pthread_rwlock_rdlock),
    ip(&r_wrlock, &pthread_rwlock_wrlock),      ip(&r_unfair, &os_unfair_lock_lock),            ip(&r_dispatch_sync, &dispatch_sync),
    ip(&r_cond_wait, &pthread_cond_wait),       ip(&r_cond_timedwait, &pthread_cond_timedwait), ip(&r_sem_wait, &semaphore_wait),
    ip(&r_dsem_wait, &dispatch_semaphore_wait), ip(&r_ulock_wait, &__ulock_wait),               ip(&r_usleep, &usleep),
    ip(&r_nanosleep, &nanosleep),               ip(&r_sched_yield, &sched_yield),               ip(&r_read, &read),
    ip(&r_write, &write),                       ip(&r_open, &open),                             ip(&r_close, &close),
    ip(&r_pread, &pread),                       ip(&r_pwrite, &pwrite),                         ip(&r_fsync, &fsync),
    ip(&r_mmap, &mmap),                         ip(&r_munmap, &munmap),                         ip(&r_mach_msg, &mach_msg),
    ip(&r_kevent, &kevent),                     ip(&r_select, &select),                         ip(&r_poll, &poll),
};
