//! Co-editing diagnostics for review sessions, on top of collab's ephemeral store (presence
//! channel, never in the document or history):
//!  - `build/<user>` = this build's id, `ver/<user>` = the app version (R32: the status line shows
//!    each peer's version and hints when someone is behind; the handshake decides who can join);
//!  - `ping/<user>` = "<seq>:<ns>" every 2 s; every peer answers `pong/<them>/<pinger>` with the same
//!    payload; the pinger's RTT = now − ns when its own seq comes back (a round trip through the
//!    session's real path, host relay included).
//! Direct vs relay now comes from `Session.connInfo` (guests see other guests as "via_host").
const std = @import("std");
const collab = @import("collab");

const ffi = collab.ffi;

pub const max_peers = 16;

pub const PeerDiag = struct {
    user: [48]u8 = undefined,
    user_len: usize = 0,
    build: [64]u8 = undefined,
    build_len: usize = 0,
    version: [32]u8 = undefined,
    version_len: usize = 0,
    rtt_ns: ?i64 = null,
    answered_seq: u64 = 0,
    warned: bool = false,

    pub fn userId(p: *const PeerDiag) []const u8 {
        return p.user[0..p.user_len];
    }
    pub fn buildId(p: *const PeerDiag) []const u8 {
        return p.build[0..p.build_len];
    }
    pub fn versionStr(p: *const PeerDiag) []const u8 {
        return p.version[0..p.version_len];
    }
};

/// Compare dotted version numbers ("0.1.742"); missing or non-numeric parts count as 0.
pub fn cmpVersion(a: []const u8, b: []const u8) std.math.Order {
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const x = ia.next();
        const y = ib.next();
        if (x == null and y == null) return .eq;
        const nx = if (x) |s| std.fmt.parseInt(u64, s, 10) catch 0 else 0;
        const ny = if (y) |s| std.fmt.parseInt(u64, s, 10) catch 0 else 0;
        if (nx != ny) return std.math.order(nx, ny);
    }
}

test "cmpVersion" {
    try std.testing.expectEqual(std.math.Order.lt, cmpVersion("0.1.742", "0.1.800"));
    try std.testing.expectEqual(std.math.Order.gt, cmpVersion("0.2", "0.1.999"));
    try std.testing.expectEqual(std.math.Order.eq, cmpVersion("1.0", "1.0.0"));
}

pub const Diag = struct {
    me: []const u8 = "",
    build_id: []const u8 = "",
    version: []const u8 = "",
    seq: u64 = 0,
    last_ping_ns: i64 = 0,
    sent_build: bool = false,
    /// App-level ping (M2 stand-in); off now that `Session.connInfo` gives the real path + RTT.
    ping: bool = false,
    peers: [max_peers]PeerDiag = undefined,
    n: usize = 0,

    fn peer(d: *Diag, user: []const u8) ?*PeerDiag {
        for (d.peers[0..d.n]) |*p| if (std.mem.eql(u8, p.userId(), user)) return p;
        if (d.n == max_peers or user.len > 48) return null;
        const p = &d.peers[d.n];
        p.* = .{};
        @memcpy(p.user[0..user.len], user);
        p.user_len = user.len;
        d.n += 1;
        return p;
    }

    fn set(s: *collab.Session, key: []const u8, val: []const u8) void {
        var kb: [128]u8 = undefined;
        const kz = std.fmt.bufPrintZ(&kb, "{s}", .{key}) catch return;
        _ = ffi.c3d_eph_set(s.h, kz, val.ptr, val.len);
    }

    /// Per frame while shared. Returns a peer whose version or build differs (once each) via
    /// `mismatch`, once both are known.
    pub fn poll(d: *Diag, s: *collab.Session, mismatch: *?*const PeerDiag) void {
        mismatch.* = null; // see `nextMismatch`
        const now = ffi.c3d_now_ns();
        var kb: [128]u8 = undefined;
        if (!d.sent_build) {
            set(s, std.fmt.bufPrint(&kb, "build/{s}", .{d.me}) catch return, d.build_id);
            set(s, std.fmt.bufPrint(&kb, "ver/{s}", .{d.me}) catch return, d.version);
            d.sent_build = true;
        }
        if (d.ping and now - d.last_ping_ns > 2 * std.time.ns_per_s) {
            d.seq += 1;
            d.last_ping_ns = now;
            var vb: [48]u8 = undefined;
            set(s, std.fmt.bufPrint(&kb, "ping/{s}", .{d.me}) catch return, std.fmt.bufPrint(&vb, "{d}:{d}", .{ d.seq, now }) catch return);
        }
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_eph_dump(s.h, &ptr, &len) < 0) return;
        defer ffi.c3d_free(ptr, len);
        var r: collab.schema.Reader = .{ .b = ptr[0..len] };
        const n = r.int(u32) catch return;
        for (0..n) |_| {
            const k = r.str() catch return;
            const v = r.str() catch return;
            if (std.mem.startsWith(u8, k, "build/")) {
                const u = k["build/".len..];
                if (std.mem.eql(u8, u, d.me)) continue;
                const p = d.peer(u) orelse continue;
                const bl = @min(v.len, p.build.len);
                @memcpy(p.build[0..bl], v[0..bl]);
                p.build_len = bl;
            } else if (std.mem.startsWith(u8, k, "ver/")) {
                const u = k["ver/".len..];
                if (std.mem.eql(u8, u, d.me)) continue;
                const p = d.peer(u) orelse continue;
                const vl = @min(v.len, p.version.len);
                @memcpy(p.version[0..vl], v[0..vl]);
                p.version_len = vl;
            } else if (std.mem.startsWith(u8, k, "ping/")) {
                // answer every other user's ping (once per seq)
                const u = k["ping/".len..];
                if (std.mem.eql(u8, u, d.me)) continue;
                const p = d.peer(u) orelse continue;
                const colon = std.mem.indexOfScalar(u8, v, ':') orelse continue;
                const seq = std.fmt.parseInt(u64, v[0..colon], 10) catch continue;
                if (seq == p.answered_seq) continue;
                p.answered_seq = seq;
                set(s, std.fmt.bufPrint(&kb, "pong/{s}/{s}", .{ d.me, u }) catch continue, v);
            } else if (std.mem.startsWith(u8, k, "pong/")) {
                // pong/<them>/<me>
                const rest = k["pong/".len..];
                const slash = std.mem.lastIndexOfScalar(u8, rest, '/') orelse continue;
                if (!std.mem.eql(u8, rest[slash + 1 ..], d.me)) continue;
                const p = d.peer(rest[0..slash]) orelse continue;
                const colon = std.mem.indexOfScalar(u8, v, ':') orelse continue;
                const seq = std.fmt.parseInt(u64, v[0..colon], 10) catch continue;
                const sent = std.fmt.parseInt(i64, v[colon + 1 ..], 10) catch continue;
                if (seq == d.seq) p.rtt_ns = now - sent;
            }
        }
    }

    /// A peer whose version (or, same version, build) differs from ours, not reported yet.
    pub fn nextMismatch(d: *Diag) ?*const PeerDiag {
        for (d.peers[0..d.n]) |*p| {
            if (p.warned or p.build_len == 0) continue;
            const differs = if (p.version_len > 0) !std.mem.eql(u8, p.versionStr(), d.version) or !std.mem.eql(u8, p.buildId(), d.build_id) else !std.mem.eql(u8, p.buildId(), d.build_id);
            if (!differs) continue;
            p.warned = true;
            return p;
        }
        return null;
    }

    pub fn find(d: *const Diag, user: []const u8) ?*const PeerDiag {
        for (d.peers[0..d.n]) |*p| if (std.mem.eql(u8, p.userId(), user)) return p;
        return null;
    }

    /// Best (lowest) RTT over the peers, ms.
    pub fn rttMs(d: *const Diag) ?f64 {
        var best: ?i64 = null;
        for (d.peers[0..d.n]) |p| if (p.rtt_ns) |r| {
            best = if (best) |b| @min(b, r) else r;
        };
        return if (best) |b| @as(f64, @floatFromInt(b)) / 1e6 else null;
    }
};
