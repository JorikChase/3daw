//! Raw C ABI of libcollab (src/collab/src/lib.rs, include/collab.h). Use `root.zig` instead.
pub const Handle = opaque {};

pub const E_ARG: i64 = -2;
pub const E_TICKET: i64 = -3;
pub const E_CONNECT: i64 = -4;
pub const E_LORO: i64 = -5;
pub const E_REJECTED: i64 = -10;
pub const E_TIMEOUT: i64 = -11;
pub const E_IO: i64 = -12;
pub const E_PEER_OLD: i64 = -13;
pub const E_INCOMPATIBLE: i64 = -14;
/// Refusal kinds (`c3d_refusals`).
pub const R_PRE_HANDSHAKE: u8 = 1;
pub const R_PEER_OLDER: u8 = 2;
pub const R_PEER_NEWER: u8 = 3;

pub extern fn c3d_open(mode: u32, secret_key: ?[*]const u8, blob_dir: [*:0]const u8) ?*Handle;
pub extern fn c3d_close(s: *Handle) void;
pub extern fn c3d_secret_key(s: *Handle, out: *[32]u8) i64;
pub extern fn c3d_endpoint_id(s: *Handle, buf: ?[*]u8, cap: usize) i64;
pub extern fn c3d_peer_id(s: *Handle) u64;
pub extern fn c3d_set_auth(s: *Handle, project: *const [16]u8, secret: *const [32]u8) i64;
pub extern fn c3d_share_ticket(s: *Handle, buf: ?[*]u8, cap: usize) i64;
pub extern fn c3d_join(s: *Handle, ticket: [*:0]const u8, timeout_ms: u32) i64;
pub extern fn c3d_peer_count(s: *Handle) i64;
pub extern fn c3d_version(s: *Handle) i64;
pub extern fn c3d_eph_version(s: *Handle) i64;

pub extern fn c3d_apply(s: *Handle, ops: [*]const u8, len: usize, origin: [*:0]const u8) i64;
pub extern fn c3d_dump(s: *Handle, out: *[*]u8, out_len: *usize) i64;
pub extern fn c3d_free(p: [*]u8, len: usize) void;
pub extern fn c3d_export(s: *Handle, mode: u32, out: *[*]u8, out_len: *usize) i64;
pub extern fn c3d_import(s: *Handle, p: [*]const u8, len: usize) i64;
pub extern fn c3d_save(s: *Handle, path: [*:0]const u8) i64;
pub extern fn c3d_load(s: *Handle, path: [*:0]const u8) i64;

pub extern fn c3d_undo_user(s: *Handle, user: [*:0]const u8) i64;
pub extern fn c3d_undo(s: *Handle, user: [*:0]const u8) i64;
pub extern fn c3d_redo(s: *Handle, user: [*:0]const u8) i64;
pub extern fn c3d_undo_state(s: *Handle, user: [*:0]const u8) i64;

pub extern fn c3d_eph_set(s: *Handle, key: [*:0]const u8, p: ?[*]const u8, len: usize) i64;
pub extern fn c3d_eph_dump(s: *Handle, out: *[*]u8, out_len: *usize) i64;

pub extern fn c3d_blob_add(s: *Handle, path: [*:0]const u8, out_hash: *[32]u8, out_size: *u64) i64;
pub extern fn c3d_blob_has(s: *Handle, hash: *const [32]u8) i64;
pub extern fn c3d_blob_fetch(s: *Handle, hash: *const [32]u8, size: u64, dest: [*:0]const u8) i64;
pub extern fn c3d_blob_status(s: *Handle, hash: *const [32]u8, out: *[2]u64) i64;

pub extern fn c3d_now_ns() i64;
pub extern fn c3d_sleep_ms(ms: u32) void;
pub extern fn c3d_blake3(p: [*]const u8, len: usize, out: *[32]u8) void;
pub extern fn c3d_random(out: [*]u8, len: usize) void;

pub extern fn c3d_set_rules(s: *Handle, p: [*]const u8, len: usize) i64;
pub extern fn c3d_rejected(s: *Handle, buf: ?[*]u8, cap: usize) i64;
pub extern fn c3d_conn_info(s: *Handle, peer: *const [32]u8, out_rtt_ms: *f64) i64;
pub extern fn c3d_conn_peers(s: *Handle, out: [*]u8, cap: usize) i64;
pub extern fn c3d_endpoint_bytes(s: *Handle, out: *[32]u8) i64;
pub extern fn c3d_write_file(path: [*:0]const u8, p: [*]const u8, len: usize) i64;

// collab polish (docs/collab/polish.md)
pub const LINK_NONE: i64 = 0;
pub const LINK_UP: i64 = 1;
pub const LINK_RECONNECTING: i64 = 2;
pub const LINK_OFFLINE: i64 = 3;
pub extern fn c3d_undo_group(s: *Handle, user: [*:0]const u8, begin: u32) i64;
pub extern fn c3d_set_offline(s: *Handle, on: u32) i64;
pub extern fn c3d_link_state(s: *Handle, out_reconnects: ?*u64) i64;
pub extern fn c3d_pending_ops(s: *Handle) i64;
pub extern fn c3d_blob_local(s: *Handle, hash: *const [32]u8, out: *[2]u64) i64;
pub extern fn c3d_dump_extra(s: *Handle, out: *[*]u8, out_len: *usize) i64;

// R32 versions (docs/SPEC.md §9 "Compatibility")
pub extern fn c3d_set_caps(s: *Handle, version: [*:0]const u8, build: [*:0]const u8) i64;
pub extern fn c3d_declare(s: *Handle) i64;
pub extern fn c3d_schema_id(s: *Handle, out: *[32]u8) i64;
pub extern fn c3d_peer_caps(s: *Handle, out: *[*]u8, out_len: *usize) i64;
pub extern fn c3d_refusals(s: *Handle, out: *[*]u8, out_len: *usize) i64;
pub extern fn c3d_extend_rules(s: *Handle, p: [*]const u8, len: usize) i64;
pub extern fn c3d_raw_get(s: *Handle, map: [*:0]const u8, key: [*:0]const u8, out: *[*]u8, out_len: *usize) i64;
pub extern fn c3d_raw_list(s: *Handle, name: [*:0]const u8, out: *[*]u8, out_len: *usize) i64;
pub extern fn c3d_test_compat(s: *Handle, proto_min: u16, proto_max: u16, epoch: u16, legacy: u32) i64;
