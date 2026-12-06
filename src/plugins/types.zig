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

pub const Param = struct {
    /// Stable format id: CLAP clap_id, VST3 ParamID, AU parameter id.
    id: u32,
    name: []const u8,
    /// Plain range for CLAP; 0..1 (normalized) for VST3/AU, which JUCE exposes normalized.
    min: f64 = 0,
    max: f64 = 1,
    default: f64 = 0,
    value: f64 = 0,
    /// 0 = continuous.
    steps: u32 = 0,
};

/// Single-producer (main thread) / single-consumer (audio thread) queue of parameter changes.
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
