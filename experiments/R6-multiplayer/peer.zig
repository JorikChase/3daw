//! R6 experiment peer: a Zig process that co-edits a toy 3DAW project through libcollab
//! (Rust: iroh + Loro) over its C ABI. Two of these run a scripted concurrent-edit scenario.
//!
//! Config via env (keeps us independent of Zig 0.16 std arg/IO churn):
//!   ROLE=A|B   A hosts and writes the ticket, B reads it and joins
//!   TICKET=path  OUT=path (final canonical JSON)  MODE=0 local-only | 1 iroh N0 defaults
const std = @import("std");

// ---- libcollab (include/collab.h) ----
const Session = opaque {};
extern fn c3d_open(mode: u32) ?*Session;
extern fn c3d_close(s: *Session) void;
extern fn c3d_ticket(s: *Session, buf: [*]u8, cap: usize) i64;
extern fn c3d_join(s: *Session, ticket: [*:0]const u8) i64;
extern fn c3d_peer_count(s: *Session) i64;
extern fn c3d_set_project(s: *Session, key: [*:0]const u8, v: f64) i64;
extern fn c3d_get_project(s: *Session, key: [*:0]const u8) f64;
extern fn c3d_add_track(s: *Session, name: [*:0]const u8, out: ?[*]u8, cap: usize) i64;
extern fn c3d_track_count(s: *Session) i64;
extern fn c3d_track_id(s: *Session, index: u32, out: [*]u8, cap: usize) i64;
extern fn c3d_move_track(s: *Session, from: u32, to: u32) i64;
extern fn c3d_rename_track(s: *Session, track: [*:0]const u8, name: [*:0]const u8) i64;
extern fn c3d_add_clip(s: *Session, track: [*:0]const u8, start: f64, len: f64, media: [*:0]const u8, out: ?[*]u8, cap: usize) i64;
extern fn c3d_set_param(s: *Session, track: [*:0]const u8, param: [*:0]const u8, v: f64) i64;
extern fn c3d_add_automation_point(s: *Session, track: [*:0]const u8, param: [*:0]const u8, t: f64, v: f64) i64;
extern fn c3d_add_device(s: *Session, track: [*:0]const u8, parent: ?[*:0]const u8, kind: [*:0]const u8, out: ?[*]u8, cap: usize) i64;
extern fn c3d_device_id(s: *Session, index: u32, out: [*]u8, cap: usize) i64;
extern fn c3d_move_device(s: *Session, dev: [*:0]const u8, parent: ?[*:0]const u8) i64;
extern fn c3d_undo(s: *Session) i64;
extern fn c3d_set_presence(s: *Session, user: [*:0]const u8, json: [*:0]const u8) i64;
extern fn c3d_preview_param(s: *Session, track: [*:0]const u8, param: [*:0]const u8, v: f64, user: [*:0]const u8) i64;
extern fn c3d_eph_get_json(s: *Session, key: [*:0]const u8, buf: [*]u8, cap: usize) i64;
extern fn c3d_state_json(s: *Session, with_eph: u32, buf: ?[*]u8, cap: usize) i64;
extern fn c3d_snapshot_size(s: *Session) i64;
extern fn c3d_probe(s: *Session) i64;
extern fn c3d_latency_stats(s: *Session, out: *[4]f64) i64;

// ---- libc ----
const FILE = opaque {};
extern "c" fn printf(fmt: [*:0]const u8, ...) c_int;
extern "c" fn fflush(f: ?*FILE) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern "c" fn fclose(f: *FILE) c_int;
extern "c" fn fwrite(p: [*]const u8, size: usize, n: usize, f: *FILE) usize;
extern "c" fn fread(p: [*]u8, size: usize, n: usize, f: *FILE) usize;
extern "c" fn usleep(us: c_uint) c_int;
extern "c" fn malloc(n: usize) ?[*]u8;
extern "c" fn strstr(h: [*:0]const u8, n: [*:0]const u8) ?[*:0]const u8;
extern "c" fn clock_gettime_nsec_np(clock: c_int) u64;
extern "c" fn rename(a: [*:0]const u8, b: [*:0]const u8) c_int;

var role: u8 = 'A';
var failures: u32 = 0;

fn log(comptime fmt: [*:0]const u8, args: anytype) void {
    _ = printf("[%c] ", @as(c_int, role));
    _ = @call(.auto, printf, .{fmt} ++ args);
    _ = printf("\n");
    _ = fflush(null);
}

fn check(ok: bool, what: [*:0]const u8) void {
    if (!ok) failures += 1;
    log("%s %s", .{ if (ok) @as([*:0]const u8, "PASS") else @as([*:0]const u8, "FAIL"), what });
}

fn env(name: [*:0]const u8, default: [*:0]const u8) [*:0]const u8 {
    return getenv(name) orelse default;
}

const Id = struct {
    buf: [96]u8 = undefined,
    fn z(self: *const Id) [*:0]const u8 {
        return @ptrCast(&self.buf);
    }
};

fn trackId(s: *Session, i: u32) Id {
    var id = Id{};
    _ = c3d_track_id(s, i, &id.buf, id.buf.len);
    return id;
}
fn deviceId(s: *Session, i: u32) Id {
    var id = Id{};
    _ = c3d_device_id(s, i, &id.buf, id.buf.len);
    return id;
}

/// Barrier through the shared document itself: write ready_<me>=n, wait for ready_<other> >= n.
fn barrier(s: *Session, n: f64) void {
    const me: [*:0]const u8 = if (role == 'A') "ready_A" else "ready_B";
    const other: [*:0]const u8 = if (role == 'A') "ready_B" else "ready_A";
    _ = c3d_set_project(s, me, n);
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        const v = c3d_get_project(s, other);
        if (v == v and v >= n) break; // v == v filters NaN
        if (waited > 3000) {
            log("barrier %d timed out", .{@as(c_int, @intFromFloat(n))});
            failures += 1;
            return;
        }
        _ = usleep(2000);
    }
}

fn stateJson(s: *Session, with_eph: u32) [*:0]const u8 {
    const n: usize = @intCast(c3d_state_json(s, with_eph, null, 0));
    const buf = malloc(n + 1).?;
    _ = c3d_state_json(s, with_eph, buf, n + 1);
    return @ptrCast(buf);
}

fn contains(h: [*:0]const u8, n: [*:0]const u8) bool {
    return strstr(h, n) != null;
}

pub fn main() void {
    role = env("ROLE", "A")[0];
    const ticket_path = env("TICKET", "ticket.txt");
    const out_path = env("OUT", if (role == 'A') "state_A.json" else "state_B.json");
    const mode: u32 = if (env("MODE", "0")[0] == '1') 1 else 0;
    const user: [*:0]const u8 = if (role == 'A') "A" else "B";

    const s = c3d_open(mode) orelse {
        log("c3d_open failed", .{});
        return;
    };

    // ---- connect: A hosts and writes ticket, B joins ----
    if (role == 'A') {
        var tbuf: [2048]u8 = undefined;
        const n: usize = @intCast(c3d_ticket(s, &tbuf, tbuf.len));
        const tmp = "ticket.tmp";
        const f = fopen(tmp, "w").?;
        _ = fwrite(&tbuf, 1, n, f);
        _ = fclose(f);
        _ = rename(tmp, ticket_path); // atomic publish
        log("hosting, ticket %d chars written to %s", .{ @as(c_int, @intCast(n)), ticket_path });
    } else {
        var tbuf: [2048]u8 = [_]u8{0} ** 2048;
        var tries: u32 = 0;
        while (tries < 500) : (tries += 1) {
            if (fopen(ticket_path, "r")) |f| {
                _ = fread(&tbuf, 1, tbuf.len - 1, f);
                _ = fclose(f);
                break;
            }
            _ = usleep(10_000);
        }
        const rc = c3d_join(s, @ptrCast(&tbuf));
        log("join rc=%lld", .{rc});
        if (rc != 0) return;
    }
    while (c3d_peer_count(s) < 1) _ = usleep(1000);
    log("connected", .{});
    _ = c3d_set_presence(s, user, if (role == 'A') "{\"view\":\"arrangement\",\"cursor_beats\":4.0}" else "{\"view\":\"mixer\",\"selection\":[\"track:0\"]}");
    barrier(s, 1);

    // ---- step 1: concurrent structure edits (tracks, devices) ----
    if (role == 'A') {
        _ = c3d_add_track(s, "Drums", null, 0);
        _ = c3d_add_track(s, "Bass", null, 0);
        _ = c3d_add_device(s, "", null, "EQ", null, 0);
        _ = c3d_add_device(s, "", null, "Compressor", null, 0);
    } else {
        _ = c3d_add_track(s, "Keys", null, 0);
        _ = c3d_add_track(s, "Vox", null, 0);
    }
    barrier(s, 2);
    check(c3d_track_count(s) == 4, "4 tracks after concurrent adds");
    const t0 = trackId(s, 0);
    const t1 = trackId(s, 1);
    const t2 = trackId(s, 2);
    const dx = deviceId(s, 0);
    const dy = deviceId(s, 1);

    // ---- step 2: conflicts ----
    // 2a knob war on track0 vol: both stream drag previews (ephemeral), then commit on release.
    var saw_remote_drag = false;
    var i: u32 = 0;
    var dkey: [160]u8 = undefined;
    _ = std.fmt.bufPrintZ(&dkey, "drag/{s}/vol", .{std.mem.span(t0.z())}) catch unreachable;
    while (i < 30) : (i += 1) {
        const v: f64 = if (role == 'A') -@as(f64, @floatFromInt(i)) * 0.2 else -@as(f64, @floatFromInt(i)) * 0.1;
        _ = c3d_preview_param(s, t0.z(), "vol", v, user);
        _ = usleep(16_000); // ~60 Hz
        var eb: [256]u8 = [_]u8{0} ** 256;
        _ = c3d_eph_get_json(s, @ptrCast(&dkey), &eb, eb.len);
        const other_user: [*:0]const u8 = if (role == 'A') "\"user\":\"B\"" else "\"user\":\"A\"";
        if (contains(@ptrCast(&eb), other_user)) saw_remote_drag = true;
    }
    check(saw_remote_drag, "saw the other user's live drag preview on the same knob");
    _ = c3d_set_param(s, t0.z(), "vol", if (role == 'A') -6.0 else -3.0); // release = commit
    _ = c3d_preview_param(s, t0.z(), "vol", std.math.nan(f64), user);

    // 2b both write the same automation lane that did not exist yet -> both points must survive
    _ = c3d_add_automation_point(s, t1.z(), "pan", if (role == 'A') 0.0 else 8.0, if (role == 'A') -1.0 else 1.0);
    // 2c both move the same track to different places
    _ = c3d_move_track(s, 3, if (role == 'A') 0 else 1);
    // 2d both rename the same track
    _ = c3d_rename_track(s, t2.z(), if (role == 'A') "Keys (A)" else "Keys (B)");
    // 2e rack-tree cycle: A puts X under Y, B puts Y under X
    if (role == 'A') _ = c3d_move_device(s, dx.z(), dy.z()) else _ = c3d_move_device(s, dy.z(), dx.z());
    // 2f clips with media hashes (media itself would go through iroh-blobs)
    _ = c3d_add_clip(s, t1.z(), if (role == 'A') 0 else 16, 8, "blake3:placeholder", null, 0);
    barrier(s, 3);

    // ---- step 3: local undo in a shared doc ----
    if (role == 'B') {
        _ = c3d_add_clip(s, t2.z(), 32, 4, "blake3:undo-me", null, 0);
        const u = c3d_undo(s);
        check(u == 1, "B undid its own last clip");
    } else {
        _ = c3d_set_param(s, t2.z(), "pan", 0.25);
    }
    barrier(s, 4);
    {
        const js = stateJson(s, 0);
        check(!contains(js, "undo-me"), "B's undone clip is gone on both peers");
        check(contains(js, "\"pan\":0.25"), "A's concurrent edit survived B's undo");
    }

    // ---- step 4: latency probes (same machine => same wall clock) ----
    i = 0;
    while (i < 200) : (i += 1) {
        if ((role == 'A') == (i % 2 == 0)) _ = c3d_probe(s);
        _ = usleep(5_000);
    }
    barrier(s, 5);

    // ---- step 5: burst: 2000 automation points in 2000 commits, time until the other sees them ----
    const burst_t0 = clock_gettime_nsec_np(4);
    if (role == 'A') {
        i = 0;
        while (i < 2000) : (i += 1) _ = c3d_add_automation_point(s, t0.z(), "cutoff", @floatFromInt(i), @as(f64, @floatFromInt(i % 100)) / 100.0);
    }
    barrier(s, 6);
    if (role == 'A') log("burst: 2000 commits sent + peer ack in %.1f ms", .{@as(f64, @floatFromInt(clock_gettime_nsec_np(4) - burst_t0)) / 1e6});
    barrier(s, 7);

    // ---- report ----
    var st: [4]f64 = undefined;
    _ = c3d_latency_stats(s, &st);
    log("commit->remote import latency: n=%.0f p50=%.0fus p99=%.0fus max=%.0fus", .{ st[0], st[1], st[2], st[3] });
    log("snapshot with history: %lld bytes", .{c3d_snapshot_size(s)});
    const js = stateJson(s, 0);
    const f = fopen(out_path, "w").?;
    _ = fwrite(js, 1, std.mem.len(js), f);
    _ = fclose(f);
    const eph = stateJson(s, 1);
    check(contains(eph, "presence/A") and contains(eph, "presence/B"), "both presences visible");
    log("done, failures=%u, state -> %s", .{ failures, out_path });
    _ = usleep(300_000); // let the last frames flush before closing
    c3d_close(s);
}
