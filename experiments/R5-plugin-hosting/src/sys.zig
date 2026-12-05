//! The few libc/libSystem calls the experiment needs, declared directly (macOS arm64).
pub const pid_t = c_int;
pub const pthread_t = ?*anyopaque;
pub const timespec = extern struct { tv_sec: c_long, tv_nsec: c_long };
pub const CLOCK_MONOTONIC_RAW: c_int = 4;
pub const RTLD_NOW: c_int = 0x2;
pub const RTLD_LOCAL: c_int = 0x4;

pub extern "c" fn clock_gettime(clk: c_int, tp: *timespec) c_int;
pub extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
pub extern "c" fn dlsym(h: ?*anyopaque, sym: [*:0]const u8) ?*anyopaque;
pub extern "c" fn dlclose(h: *anyopaque) c_int;
pub extern "c" fn dlerror() ?[*:0]const u8;
pub extern "c" fn pthread_self() pthread_t;
pub extern "c" fn pipe(fds: *[2]c_int) c_int;
pub extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
pub extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
pub extern "c" fn close(fd: c_int) c_int;
pub extern "c" fn waitpid(pid: pid_t, status: *c_int, options: c_int) pid_t;
pub const posix_spawn_file_actions_t = ?*anyopaque;
pub extern "c" fn posix_spawn_file_actions_init(fa: *posix_spawn_file_actions_t) c_int;
pub extern "c" fn posix_spawn_file_actions_adddup2(fa: *posix_spawn_file_actions_t, fd: c_int, newfd: c_int) c_int;
pub extern "c" fn posix_spawn_file_actions_addclose(fa: *posix_spawn_file_actions_t, fd: c_int) c_int;
pub extern "c" fn posix_spawn(pid: *pid_t, path: [*:0]const u8, fa: ?*const posix_spawn_file_actions_t, attr: ?*const anyopaque, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8) c_int;
pub extern "c" var environ: [*:null]?[*:0]u8;
pub const FILE = opaque {};
pub extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
pub extern "c" fn fwrite(p: *const anyopaque, size: usize, n: usize, f: *FILE) usize;
pub extern "c" fn fclose(f: *FILE) c_int;
pub const DIR = opaque {};
/// darwin 64-bit-inode struct dirent
pub const dirent = extern struct { d_ino: u64, d_seekoff: u64, d_reclen: u16, d_namlen: u16, d_type: u8, d_name: [1024]u8 };
pub extern "c" fn opendir(p: [*:0]const u8) ?*DIR;
pub extern "c" fn readdir(d: *DIR) ?*dirent;
pub extern "c" fn closedir(d: *DIR) c_int;
