//! libcollab stand-in for targets where the Rust library is not built (Linux / Windows
//! cross-compiles from macOS: their Rust std is a download that is not approved yet, see
//! docs/ports/README.md). Same C ABI as src/collab/src/lib.rs; `c3d_open` returns null, so
//! `collab.Session.open` fails with `error.OpenFailed` and the app runs without sharing.
//! Generated from ffi.zig by hand-checked rules: i64 → E_IO, handle → null, void → nothing.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn QueryPerformanceCounter(out: *i64) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceFrequency(out: *i64) callconv(.winapi) c_int;
const Handle = opaque {};
const E_IO: i64 = -12;

export fn c3d_open(_: u32, _: ?[*]const u8, _: [*:0]const u8) ?*Handle {
    return null;
}
export fn c3d_close(_: *Handle) void {}
export fn c3d_secret_key(_: *Handle, _: *[32]u8) i64 {
    return E_IO;
}
export fn c3d_endpoint_id(_: *Handle, _: ?[*]u8, _: usize) i64 {
    return E_IO;
}
export fn c3d_peer_id(_: *Handle) u64 {
    return 0;
}
export fn c3d_set_auth(_: *Handle, _: *const [16]u8, _: *const [32]u8) i64 {
    return E_IO;
}
export fn c3d_share_ticket(_: *Handle, _: ?[*]u8, _: usize) i64 {
    return E_IO;
}
export fn c3d_join(_: *Handle, _: [*:0]const u8, _: u32) i64 {
    return E_IO;
}
export fn c3d_peer_count(_: *Handle) i64 {
    return E_IO;
}
export fn c3d_version(_: *Handle) i64 {
    return E_IO;
}
export fn c3d_eph_version(_: *Handle) i64 {
    return E_IO;
}
export fn c3d_apply(_: *Handle, _: [*]const u8, _: usize, _: [*:0]const u8) i64 {
    return E_IO;
}
export fn c3d_dump(_: *Handle, _: *[*]u8, _: *usize) i64 {
    return E_IO;
}
export fn c3d_free(_: [*]u8, _: usize) void {}
export fn c3d_export(_: *Handle, _: u32, _: *[*]u8, _: *usize) i64 {
    return E_IO;
}
export fn c3d_import(_: *Handle, _: [*]const u8, _: usize) i64 {
    return E_IO;
}
export fn c3d_save(_: *Handle, _: [*:0]const u8) i64 {
    return E_IO;
}
export fn c3d_load(_: *Handle, _: [*:0]const u8) i64 {
    return E_IO;
}
export fn c3d_undo_user(_: *Handle, _: [*:0]const u8) i64 {
    return E_IO;
}
export fn c3d_undo(_: *Handle, _: [*:0]const u8) i64 {
    return E_IO;
}
export fn c3d_redo(_: *Handle, _: [*:0]const u8) i64 {
    return E_IO;
}
export fn c3d_undo_state(_: *Handle, _: [*:0]const u8) i64 {
    return E_IO;
}
export fn c3d_eph_set(_: *Handle, _: [*:0]const u8, _: ?[*]const u8, _: usize) i64 {
    return E_IO;
}
export fn c3d_eph_dump(_: *Handle, _: *[*]u8, _: *usize) i64 {
    return E_IO;
}
export fn c3d_blob_add(_: *Handle, _: [*:0]const u8, _: *[32]u8, _: *u64) i64 {
    return E_IO;
}
export fn c3d_blob_has(_: *Handle, _: *const [32]u8) i64 {
    return E_IO;
}
export fn c3d_blob_fetch(_: *Handle, _: *const [32]u8, _: u64, _: [*:0]const u8) i64 {
    return E_IO;
}
export fn c3d_blob_status(_: *Handle, _: *const [32]u8, _: *[2]u64) i64 {
    return E_IO;
}
export fn c3d_now_ns() i64 {
    if (windows) {
        var c: i64 = 0;
        var f: i64 = 1;
        _ = QueryPerformanceCounter(&c);
        _ = QueryPerformanceFrequency(&f);
        return @intCast(@divTrunc(@as(i128, c) * std.time.ns_per_s, @max(f, 1)));
    }
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}
export fn c3d_sleep_ms(ms: u32) void {
    if (windows) return Sleep(ms);
    var ts: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&ts, null);
}
export fn c3d_blake3(p: [*]const u8, len: usize, out: *[32]u8) void {
    std.crypto.hash.Blake3.hash(p[0..len], out, .{});
}
export fn c3d_random(out: [*]u8, len: usize) void {
    // only reached through a session, which never opens here; still: not a secret source
    var x: u64 = @bitCast(c3d_now_ns());
    for (out[0..len]) |*b| {
        x = x *% 6364136223846793005 +% 1442695040888963407;
        b.* = @truncate(x >> 56);
    }
}
export fn c3d_set_rules(_: *Handle, _: [*]const u8, _: usize) i64 {
    return E_IO;
}
export fn c3d_rejected(_: *Handle, _: ?[*]u8, _: usize) i64 {
    return E_IO;
}
export fn c3d_conn_info(_: *Handle, _: *const [32]u8, _: *f64) i64 {
    return E_IO;
}
export fn c3d_conn_peers(_: *Handle, _: [*]u8, _: usize) i64 {
    return E_IO;
}
export fn c3d_endpoint_bytes(_: *Handle, _: *[32]u8) i64 {
    return E_IO;
}
export fn c3d_write_file(_: [*:0]const u8, _: [*]const u8, _: usize) i64 {
    return E_IO;
}
export fn c3d_undo_group(_: *Handle, _: [*:0]const u8, _: u32) i64 {
    return E_IO;
}
export fn c3d_set_offline(_: *Handle, _: u32) i64 {
    return E_IO;
}
export fn c3d_link_state(_: *Handle, _: ?*u64) i64 {
    return E_IO;
}
export fn c3d_pending_ops(_: *Handle) i64 {
    return E_IO;
}
export fn c3d_blob_local(_: *Handle, _: *const [32]u8, _: *[2]u64) i64 {
    return E_IO;
}
export fn c3d_dump_extra(_: *Handle, _: *[*]u8, _: *usize) i64 {
    return E_IO;
}
