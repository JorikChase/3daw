//! libc calls used by src/plugins, declared by hand (macOS arm64; Linux glibc x86_64/aarch64 for
//! the ports, docs/ports/README.md). macOS mach/spawn headers don't go through translate-c
//! cleanly (R5 §2.2), and std.Io would thread an `io` everywhere.
const std = @import("std");
const builtin = @import("builtin");
const linux = builtin.os.tag == .linux;

pub const pid_t = c_int;
pub const pthread_t = ?*anyopaque;
pub const RTLD_NOW: c_int = 0x2;
pub const RTLD_LOCAL: c_int = if (linux) 0 else 0x4;

pub extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
pub extern "c" fn dlsym(h: ?*anyopaque, sym: [*:0]const u8) ?*anyopaque;
pub extern "c" fn dlclose(h: *anyopaque) c_int;
pub extern "c" fn dlerror() ?[*:0]const u8;
pub extern "c" fn pthread_self() pthread_t;
pub extern "c" fn getpid() pid_t;
pub extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

pub extern "c" fn pipe(fds: *[2]c_int) c_int;
pub extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
pub extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
pub extern "c" fn close(fd: c_int) c_int;
pub extern "c" fn waitpid(pid: pid_t, status: *c_int, options: c_int) pid_t;
pub extern "c" fn kill(pid: pid_t, sig: c_int) c_int;
pub const SIGKILL: c_int = 9;
pub const SIGTERM: c_int = 15;
pub const WNOHANG: c_int = 1;

pub const pollfd = extern struct { fd: c_int, events: i16, revents: i16 };
pub const POLLIN: i16 = 0x1;
pub const POLLHUP: i16 = 0x10;
pub extern "c" fn poll(fds: [*]pollfd, n: c_uint, timeout_ms: c_int) c_int;

/// macOS: a pointer; glibc: an 80-byte struct (int, int, pointer, int[16]).
pub const posix_spawn_file_actions_t = if (linux) extern struct { opaque_: [10]u64 } else ?*anyopaque;
pub extern "c" fn posix_spawn_file_actions_init(fa: *posix_spawn_file_actions_t) c_int;
pub extern "c" fn posix_spawn_file_actions_destroy(fa: *posix_spawn_file_actions_t) c_int;
pub extern "c" fn posix_spawn_file_actions_adddup2(fa: *posix_spawn_file_actions_t, fd: c_int, newfd: c_int) c_int;
pub extern "c" fn posix_spawn_file_actions_addclose(fa: *posix_spawn_file_actions_t, fd: c_int) c_int;
pub extern "c" fn posix_spawn(pid: *pid_t, path: [*:0]const u8, fa: ?*const posix_spawn_file_actions_t, attr: ?*const anyopaque, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8) c_int;
pub extern "c" var environ: [*:null]?[*:0]u8;

pub const AF_UNIX: c_int = 1;
pub const SOCK_STREAM: c_int = 1;
pub const SOL_SOCKET: c_int = if (linux) 1 else 0xffff;
/// Linux has no SO_NOSIGPIPE (the setsockopt fails harmlessly); `ignoreSigpipe` covers it there.
pub const SO_NOSIGPIPE: c_int = if (linux) -1 else 0x1022;
extern "c" fn signal(sig: c_int, handler: usize) usize;
/// Linux: a write to a dead sandbox child must return EPIPE, not kill the app.
pub fn ignoreSigpipe() void {
    if (linux) _ = signal(13, 1); // SIGPIPE, SIG_IGN
}
pub extern "c" fn socketpair(domain: c_int, ty: c_int, proto: c_int, sv: *[2]c_int) c_int;
pub extern "c" fn setsockopt(fd: c_int, level: c_int, name: c_int, val: *const anyopaque, len: u32) c_int;

// shared memory + named semaphores (macOS has no unnamed sem_init)
pub const O_RDWR: c_int = 0x2;
pub const O_CREAT: c_int = if (linux) 0o100 else 0x200;
pub const O_EXCL: c_int = if (linux) 0o200 else 0x800;
pub const PROT_READ: c_int = 1;
pub const PROT_WRITE: c_int = 2;
pub const MAP_SHARED: c_int = 1;
pub const MAP_FAILED: usize = std.math.maxInt(usize);
pub extern "c" fn shm_open(name: [*:0]const u8, oflag: c_int, ...) c_int;
pub extern "c" fn shm_unlink(name: [*:0]const u8) c_int;
pub extern "c" fn ftruncate(fd: c_int, len: i64) c_int;
pub extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) usize;
pub extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
pub const sem_t = opaque {};
pub extern "c" fn sem_open(name: [*:0]const u8, oflag: c_int, ...) ?*sem_t;
pub extern "c" fn sem_close(s: *sem_t) c_int;
pub extern "c" fn sem_unlink(name: [*:0]const u8) c_int;
pub extern "c" fn sem_wait(s: *sem_t) c_int;
pub extern "c" fn sem_post(s: *sem_t) c_int;
pub const SEM_FAILED: usize = std.math.maxInt(usize);

pub extern "c" fn clock_gettime_nsec_np(clock: c_int) u64;
pub fn nowNs() u64 {
    if (linux) {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
    return clock_gettime_nsec_np(4); // CLOCK_MONOTONIC_RAW (commpage, no syscall)
}
pub extern "c" fn usleep(us: c_uint) c_int;
pub extern "c" fn sched_yield() c_int;
extern "c" fn pthread_set_qos_class_self_np(qos: c_uint, prio: c_int) c_int;
/// macOS QoS class for the calling thread; no-op elsewhere.
pub fn setQos(qos: c_uint) void {
    if (builtin.os.tag == .macos) _ = pthread_set_qos_class_self_np(qos, 0);
}
pub const QOS_CLASS_USER_INTERACTIVE: c_uint = 0x21;

// files
pub const FILE = opaque {};
pub extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
pub extern "c" fn fwrite(p: *const anyopaque, size: usize, n: usize, f: *FILE) usize;
pub extern "c" fn fread(p: *anyopaque, size: usize, n: usize, f: *FILE) usize;
pub extern "c" fn fclose(f: *FILE) c_int;
pub extern "c" fn rename(a: [*:0]const u8, b: [*:0]const u8) c_int;
pub extern "c" fn mkdir(path: [*:0]const u8, mode: u16) c_int;
pub extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
pub const DIR = opaque {};
/// darwin 64-bit-inode struct dirent; glibc 64-bit struct dirent (= dirent64)
pub const dirent = if (linux)
    extern struct { d_ino: u64, d_off: i64, d_reclen: u16, d_type: u8, d_name: [256]u8 }
else
    extern struct { d_ino: u64, d_seekoff: u64, d_reclen: u16, d_namlen: u16, d_type: u8, d_name: [1024]u8 };
pub const DT_DIR: u8 = 4;
pub extern "c" fn opendir(p: [*:0]const u8) ?*DIR;
pub extern "c" fn readdir(d: *DIR) ?*dirent;
pub extern "c" fn closedir(d: *DIR) c_int;
/// darwin arm64 struct stat (64-bit inode). On Linux, the fields src/plugins reads, from statx.
pub const Stat = if (linux) struct { mode: u32, size: i64, mtime: [2]i64 } else DarwinStat;
const DarwinStat = extern struct {
    dev: i32,
    mode: u16,
    nlink: u16,
    ino: u64,
    uid: u32,
    gid: u32,
    rdev: i32,
    atime: [2]i64,
    mtime: [2]i64,
    ctime: [2]i64,
    birthtime: [2]i64,
    size: i64,
    blocks: i64,
    blksize: i32,
    flags: u32,
    gen: u32,
    lspare: i32,
    qspare: [2]i64,
};
extern "c" fn stat(path: [*:0]const u8, st: *DarwinStat) c_int;
pub fn statPath(path: [*:0]const u8, st: *Stat) c_int {
    if (linux) {
        var x: std.os.linux.Statx = undefined;
        const L = std.os.linux;
        if (L.errno(L.statx(L.AT.FDCWD, path, 0, .{ .MODE = true, .SIZE = true, .MTIME = true }, &x)) != .SUCCESS) return -1;
        st.* = .{ .mode = x.mode, .size = @intCast(x.size), .mtime = .{ x.mtime.sec, x.mtime.nsec } };
        return 0;
    }
    return stat(path, st);
}
extern "c" fn _NSGetExecutablePath(buf: [*]u8, size: *u32) c_int;
extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;

/// mtime in seconds of `path`, 0 if missing.
pub fn mtime(path: []const u8) i64 {
    var b: [2048]u8 = undefined;
    const z = std.fmt.bufPrintZ(&b, "{s}", .{path}) catch return 0;
    var st: Stat = undefined;
    if (statPath(z.ptr, &st) != 0) return 0;
    return st.mtime[0];
}

pub fn exists(path: []const u8) bool {
    var b: [2048]u8 = undefined;
    const z = std.fmt.bufPrintZ(&b, "{s}", .{path}) catch return false;
    return access(z.ptr, 0) == 0;
}

/// Whole file into `gpa` memory; null if unreadable.
pub fn readFile(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    var b: [2048]u8 = undefined;
    const z = std.fmt.bufPrintZ(&b, "{s}", .{path}) catch return null;
    const f = fopen(z.ptr, "rb") orelse return null;
    defer _ = fclose(f);
    var list: std.ArrayList(u8) = .empty;
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = fread(&chunk, 1, chunk.len, f);
        if (n == 0) break;
        list.appendSlice(gpa, chunk[0..n]) catch {
            list.deinit(gpa);
            return null;
        };
    }
    return list.toOwnedSlice(gpa) catch null;
}

/// Atomic write (temp + rename), creating parent folders.
pub fn writeFileAtomic(path: []const u8, data: []const u8) !void {
    var b: [2048]u8 = undefined;
    // mkdir -p of the parent
    if (std.fs.path.dirname(path)) |dir| {
        var i: usize = 1;
        while (i <= dir.len) : (i += 1) {
            if (i == dir.len or dir[i] == '/') {
                const z = try std.fmt.bufPrintZ(&b, "{s}", .{dir[0..i]});
                _ = mkdir(z.ptr, 0o755);
            }
        }
    }
    var tb: [2048]u8 = undefined;
    const tmp = try std.fmt.bufPrintZ(&tb, "{s}.tmp{d}", .{ path, getpid() });
    const f = fopen(tmp.ptr, "wb") orelse return error.WriteFailed;
    const n = fwrite(data.ptr, 1, data.len, f);
    _ = fclose(f);
    if (n != data.len) return error.WriteFailed;
    const z = try std.fmt.bufPrintZ(&b, "{s}", .{path});
    if (rename(tmp.ptr, z.ptr) != 0) return error.WriteFailed;
}

pub fn writeAll(fd: c_int, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = write(fd, data[off..].ptr, data.len - off);
        if (n <= 0) return error.BrokenPipe;
        off += @intCast(n);
    }
}

pub fn readAll(fd: c_int, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = read(fd, buf[off..].ptr, buf.len - off);
        if (n <= 0) return error.BrokenPipe;
        off += @intCast(n);
    }
}

/// Absolute path of the running executable.
pub fn selfExe(buf: []u8) ?[]const u8 {
    if (linux) {
        const n = readlink("/proc/self/exe", buf.ptr, buf.len - 1);
        if (n <= 0) return null;
        buf[@intCast(n)] = 0;
        return buf[0..@intCast(n)];
    }
    var n: u32 = @intCast(buf.len);
    if (_NSGetExecutablePath(buf.ptr, &n) != 0) return null;
    return std.mem.sliceTo(buf, 0);
}

pub fn copyZ(dst: []u8, s: []const u8) void {
    const n = @min(dst.len - 1, s.len);
    @memcpy(dst[0..n], s[0..n]);
    dst[n] = 0;
}
