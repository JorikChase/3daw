//! MediaStore: MediaId → immutable deinterleaved f32 sample buffers.
//!
//! Hand-off rule (engine): a `Buffer` is immutable once `put` returns and lives until the store
//! is deinitialised, so the engine may keep `[]const f32` slices into it inside a published
//! graph without locks or refcounts. M1 media is append-only (core has no "remove media"), so
//! nothing is freed while the engine runs. Replacing an id keeps the old buffer alive (on the
//! `graveyard`) until `deinit`, for the same reason. Destroy the engine before the store.
//!
//! `put`/`get` are thread-safe (a mutex; never call them from the audio thread). The disk thread
//! may `put` while the UI thread `get`s.
const std = @import("std");
const core = @import("core");
const Io = std.Io;

pub const Buffer = struct {
    id: core.MediaId,
    sample_rate: f64,
    /// Deinterleaved channels, all the same length.
    channels: []const []const f32,

    pub fn frames(b: *const Buffer) usize {
        return if (b.channels.len == 0) 0 else b.channels[0].len;
    }
};

pub const MediaStore = struct {
    gpa: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    map: std.AutoHashMapUnmanaged(core.MediaId, *Buffer) = .empty,
    graveyard: std.ArrayList(*Buffer) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io) MediaStore {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(s: *MediaStore) void {
        var it = s.map.valueIterator();
        while (it.next()) |b| s.destroyBuffer(b.*);
        for (s.graveyard.items) |b| s.destroyBuffer(b);
        s.map.deinit(s.gpa);
        s.graveyard.deinit(s.gpa);
        s.* = undefined;
    }

    fn destroyBuffer(s: *MediaStore, b: *Buffer) void {
        for (b.channels) |c| s.gpa.free(c);
        s.gpa.free(b.channels);
        s.gpa.destroy(b);
    }

    /// Takes ownership of `channels` (each slice and the outer slice must come from `s.gpa`).
    pub fn put(s: *MediaStore, id: core.MediaId, sample_rate: f64, channels: [][]f32) !*const Buffer {
        const b = try s.gpa.create(Buffer);
        errdefer s.gpa.destroy(b);
        b.* = .{ .id = id, .sample_rate = sample_rate, .channels = @ptrCast(channels) };
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try s.graveyard.ensureUnusedCapacity(s.gpa, 1);
        const gop = try s.map.getOrPut(s.gpa, id);
        if (gop.found_existing) s.graveyard.appendAssumeCapacity(gop.value_ptr.*);
        gop.value_ptr.* = b;
        return b;
    }

    /// Copies the samples (caller keeps its buffers).
    pub fn putCopy(s: *MediaStore, id: core.MediaId, sample_rate: f64, channels: []const []const f32) !*const Buffer {
        const chans = try s.gpa.alloc([]f32, channels.len);
        var done: usize = 0;
        errdefer {
            for (chans[0..done]) |c| s.gpa.free(c);
            s.gpa.free(chans);
        }
        while (done < channels.len) : (done += 1) chans[done] = try s.gpa.dupe(f32, channels[done]);
        return s.put(id, sample_rate, chans);
    }

    pub fn get(s: *const MediaStore, id: core.MediaId) ?*const Buffer {
        const m: *MediaStore = @constCast(s);
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return m.map.get(id);
    }

    pub fn count(s: *const MediaStore) usize {
        const m: *MediaStore = @constCast(s);
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return m.map.count();
    }
};

const testing = std.testing;

test "put/get, replace keeps old buffer alive, cross-thread put" {
    var s = MediaStore.init(testing.allocator, testing.io);
    defer s.deinit();
    const x = [_]f32{ 1, 2, 3 };
    const a = try s.putCopy(1, 48000, &.{&x});
    try testing.expectEqual(a, s.get(1).?);
    try testing.expectEqual(@as(usize, 3), a.frames());
    const old_slice = a.channels[0];
    _ = try s.putCopy(1, 44100, &.{ &x, &x });
    try testing.expectEqual(@as(f64, 44100), s.get(1).?.sample_rate);
    try testing.expectEqual(@as(f32, 2), old_slice[1]); // still valid
    const T = struct {
        fn run(st: *MediaStore) void {
            for (2..50) |i| _ = st.putCopy(@intCast(i), 48000, &.{&x}) catch unreachable;
        }
    };
    const th = try std.Thread.spawn(.{}, T.run, .{&s});
    for (0..1000) |_| _ = s.get(10);
    th.join();
    try testing.expectEqual(@as(usize, 49), s.count());
}
