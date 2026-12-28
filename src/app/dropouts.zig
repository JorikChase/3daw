//! What the app does about audio dropouts (docs/perf/2026-12-dropouts.md): one log line per event
//! that says how late the slowest block was, and, when they keep coming, the offer of a larger
//! buffer (ui/dropout_ui.zig: one click takes it).
const std = @import("std");
const Blocks = @import("engine").engine.Blocks;

/// This many within `window_ns` count as "keeps dropping out".
pub const enough = 4;
const window_ns: i96 = 60 * std.time.ns_per_s;
/// Above this the delay is felt when playing; more would hide a problem instead of solving it.
pub const max_buffer = 1024;

pub const Watch = struct {
    seen: u64 = 0,
    /// Times of the latest dropouts (a ring; 0 = none).
    at: [enough]i96 = @splat(0),
    n: usize = 0,
    /// Buffer the offer is for, and the largest one it was turned down at.
    offered: u32 = 0,
    count: u32 = 0,
    refused: u32 = 0,
    prev: Blocks = .{},

    /// `total` dropouts since the engine started, the device's buffer now. Returns the new ones.
    pub fn update(w: *Watch, total: u64, now: i96, buffer: u32) u64 {
        const new = total -| w.seen;
        w.seen = total;
        if (w.offered != buffer) {
            w.offered = 0;
            w.count = 0;
        }
        for (0..@min(new, enough)) |_| {
            w.at[w.n] = now;
            w.n = (w.n + 1) % enough;
        }
        if (w.offered != 0) w.count +|= @intCast(@min(new, 1 << 20));
        if (new > 0 and w.offered == 0 and buffer != 0 and buffer * 2 <= max_buffer and buffer > w.refused) {
            const oldest = w.at[w.n];
            if (oldest != 0 and now - oldest <= window_ns) {
                w.offered = buffer;
                w.count = @intCast(@max(new, enough));
                w.at = @splat(0);
            }
        }
        return new;
    }

    /// The buffer to offer (0 = nothing to offer).
    pub fn offer(w: *const Watch) u32 {
        return w.offered * 2;
    }
    /// "Not now": not again at this buffer until the next start.
    pub fn dismiss(w: *Watch) void {
        w.refused = @max(w.refused, w.offered);
        w.offered = 0;
    }
};

/// The log's words for what the blocks around a dropout looked like.
pub fn why(buf: []u8, a: Blocks, b: Blocks) []const u8 {
    const worst = @max(a.worst_ms, b.worst_ms);
    const gap = @max(a.gap_ms, b.gap_ms);
    const budget = @max(a.budget_ms, b.budget_ms);
    if (budget <= 0) return "";
    if (a.over + b.over > 0) return std.fmt.bufPrint(buf, "; slowest block took {d:.1} ms of {d:.1} ms", .{ worst, budget }) catch "";
    if (gap > budget * 1.5) return std.fmt.bufPrint(buf, "; macOS started a block {d:.1} ms late (slowest block {d:.1} ms of {d:.1} ms)", .{ gap - budget, worst, budget }) catch "";
    return std.fmt.bufPrint(buf, "; every block was in time (slowest {d:.1} ms of {d:.1} ms): the device or another program", .{ worst, budget }) catch "";
}

const testing = std.testing;
const s_ns: i96 = std.time.ns_per_s;

test "four dropouts in a minute offer the next buffer, once per buffer" {
    var w: Watch = .{};
    try testing.expectEqual(@as(u64, 3), w.update(3, 10 * s_ns, 128));
    try testing.expectEqual(@as(u32, 0), w.offer());
    _ = w.update(4, 90 * s_ns, 128); // the first three are too long ago
    try testing.expectEqual(@as(u32, 0), w.offer());
    _ = w.update(7, 100 * s_ns, 128);
    try testing.expectEqual(@as(u32, 256), w.offer());
    _ = w.update(9, 101 * s_ns, 128);
    try testing.expectEqual(@as(u32, 6), w.count);
    w.dismiss();
    _ = w.update(30, 102 * s_ns, 128);
    try testing.expectEqual(@as(u32, 0), w.offer()); // turned down
    _ = w.update(40, 103 * s_ns, 256); // a larger buffer still drops out: a new offer
    try testing.expectEqual(@as(u32, 512), w.offer());
    _ = w.update(40, 104 * s_ns, 512); // taken: gone
    try testing.expectEqual(@as(u32, 0), w.offer());
    _ = w.update(80, 105 * s_ns, 1024); // nothing larger is offered
    try testing.expectEqual(@as(u32, 0), w.offer());
}

test "the log tells a slow block from a late start" {
    var b: [160]u8 = undefined;
    try testing.expectEqualStrings("; slowest block took 9.1 ms of 2.7 ms", why(&b, .{ .worst_ms = 9.1, .over = 1, .gap_ms = 3, .budget_ms = 2.7 }, .{}));
    try testing.expectEqualStrings("; macOS started a block 5.3 ms late (slowest block 0.6 ms of 2.7 ms)", why(&b, .{}, .{ .worst_ms = 0.6, .gap_ms = 8, .budget_ms = 2.7 }));
    try testing.expectEqualStrings("", why(&b, .{}, .{}));
}
