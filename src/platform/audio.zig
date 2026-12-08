//! Audio device interface for the Linux / Windows ports (docs/ports/README.md). macOS keeps its
//! CoreAudio device in src/engine (the reference: aggregate devices, the IO workgroup for the
//! parallel renderer); the engine adapts these streams to the same audio cycle.
//!
//!   const s = try audio.open(gpa, .{ .sample_rate = 48000, .buffer_frames = 128 }, cb);
//!   defer s.close();
//!
//! The backend runs its own realtime thread and calls `cb.process` once per period with
//! deinterleaved input, stereo output to fill (at most `max_block` frames) and the host time.
//! Linux tries PipeWire first, then ALSA (`TDAW_AUDIO=alsa` / `pipewire` forces one); Windows
//! has WASAPI. All are dlopen'd / system DLLs: nothing here needs an SDK to build.
const std = @import("std");
const builtin = @import("builtin");
pub const alsa = @import("alsa.zig");
pub const pipewire = @import("pipewire.zig");
pub const wasapi = @import("wasapi.zig");

/// Largest block handed to `process` (the engine's `max_block`).
pub const max_block = 4096;
pub const max_inputs = 2;

pub const Block = struct {
    inputs: []const []const f32,
    out_l: []f32,
    out_r: []f32,
    /// CLOCK_MONOTONIC ns (Linux) / QPC-derived ns (Windows) for when the block was requested.
    host_ns: u64,
};

pub const Callback = struct {
    ctx: *anyopaque,
    process: *const fn (ctx: *anyopaque, b: *const Block) void,
    /// The device missed a deadline (xrun); counted by the engine.
    xrun: ?*const fn (ctx: *anyopaque) void = null,
};

pub const Config = struct {
    sample_rate: u32 = 48_000,
    buffer_frames: u32 = 128,
    /// Open the default capture device too (armed audio tracks).
    input: bool = false,
    client_name: [*:0]const u8 = "3DAW",
};

/// Only this OS's backends are compiled in (a Linux backend does not build for Windows).
pub const Stream = switch (builtin.os.tag) {
    .linux => union(enum) {
        pipewire: *pipewire.Stream,
        alsa: *alsa.Stream,
        pub const close = streamClose;
        pub const name = streamName;
        pub const bufferFrames = streamBufferFrames;
    },
    else => union(enum) {
        wasapi: *wasapi.Stream,
        pub const close = streamClose;
        pub const name = streamName;
        pub const bufferFrames = streamBufferFrames;
    },
};

fn streamClose(s: Stream) void {
    switch (s) {
        inline else => |x| x.close(),
    }
}
/// Device / server name for logs.
fn streamName(s: Stream) []const u8 {
    return switch (s) {
        inline else => |x| x.name(),
    };
}
/// Period actually granted (frames).
fn streamBufferFrames(s: Stream) u32 {
    return switch (s) {
        inline else => |x| x.bufferFrames(),
    };
}

pub const Error = error{ NoAudioDevice, Unsupported, OutOfMemory, DeviceFailed };

/// Opens the platform's default output (and input) device.
pub fn open(gpa: std.mem.Allocator, cfg: Config, cb: Callback) Error!Stream {
    switch (builtin.os.tag) {
        .linux => {
            const force = std.c.getenv("TDAW_AUDIO");
            const want: ?[]const u8 = if (force) |f| std.mem.span(f) else null;
            if (want == null or std.mem.eql(u8, want.?, "pipewire")) {
                if (pipewire.Stream.open(gpa, cfg, cb)) |s| return .{ .pipewire = s } else |e| {
                    std.log.info("audio: PipeWire unavailable ({t}), trying ALSA", .{e});
                    if (want != null) return e;
                }
            }
            return .{ .alsa = try alsa.Stream.open(gpa, cfg, cb) };
        },
        .windows => return .{ .wasapi = try wasapi.Stream.open(gpa, cfg, cb) },
        else => return error.Unsupported,
    }
}

/// Deinterleave / interleave helpers shared by the backends.
pub fn deinterleave(src: []const f32, ch: usize, frames: usize, dst: []const []f32) void {
    for (dst, 0..) |d, c| {
        if (c >= ch) {
            @memset(d[0..frames], 0);
            continue;
        }
        for (0..frames) |i| d[i] = src[i * ch + c];
    }
}

pub fn interleave(l: []const f32, r: []const f32, ch: usize, frames: usize, dst: []f32) void {
    for (0..frames) |i| for (0..ch) |c| {
        const v = if (c % 2 == 0) l[i] else r[i];
        dst[i * ch + c] = if (std.math.isNan(v)) 0 else v;
    };
}

/// Runs `cb.process` over `frames` (any size) in chunks of at most `max_block`, reading
/// interleaved input `in` (`in_ch` channels, may be empty) and writing interleaved `out`.
pub const Chunker = struct {
    ins: [max_inputs][max_block]f32 = undefined,
    l: [max_block]f32 = undefined,
    r: [max_block]f32 = undefined,

    pub fn run(k: *Chunker, cb: Callback, in: []const f32, in_ch: usize, out: []f32, out_ch: usize, frames: usize, host_ns: u64) void {
        var off: usize = 0;
        while (off < frames) {
            const n = @min(frames - off, max_block);
            var views: [max_inputs][]f32 = undefined;
            var ro: [max_inputs][]const f32 = undefined;
            const nin = @min(in_ch, max_inputs);
            for (0..nin) |c| {
                views[c] = k.ins[c][0..n];
                ro[c] = views[c];
            }
            if (nin > 0) deinterleave(in[off * in_ch ..], in_ch, n, views[0..nin]);
            const b: Block = .{ .inputs = ro[0..nin], .out_l = k.l[0..n], .out_r = k.r[0..n], .host_ns = host_ns };
            cb.process(cb.ctx, &b);
            interleave(k.l[0..n], k.r[0..n], out_ch, n, out[off * out_ch ..]);
            off += n;
        }
    }
};

/// Asks for realtime scheduling for the calling thread (SCHED_FIFO); fine to fail (no rtkit /
/// limits): the stream still runs, just with more xrun risk.
pub fn promoteThread() void {
    if (builtin.os.tag != .linux) return;
    const Param = extern struct { priority: c_int };
    const S = struct {
        extern "c" fn pthread_self() usize;
        extern "c" fn pthread_setschedparam(t: usize, policy: c_int, p: *const Param) c_int;
    };
    const p: Param = .{ .priority = 70 };
    if (S.pthread_setschedparam(S.pthread_self(), 1, &p) != 0) // SCHED_FIFO
        std.log.info("audio: no realtime priority (rtkit / limits.conf); running at normal priority", .{});
}

test "chunker splits long periods and interleaves" {
    const Ctx = struct {
        calls: usize = 0,
        fn process(ctx: *anyopaque, b: *const Block) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.calls += 1;
            for (b.out_l, b.out_r, 0..) |*l, *r, i| {
                l.* = if (b.inputs.len > 0) b.inputs[0][i] else 0.25;
                r.* = -0.5;
            }
        }
    };
    var ctx: Ctx = .{};
    var k: Chunker = .{};
    const frames = max_block + 10;
    const in = try std.testing.allocator.alloc(f32, frames * 2);
    defer std.testing.allocator.free(in);
    for (in, 0..) |*x, i| x.* = if (i % 2 == 0) 0.75 else 0;
    const out = try std.testing.allocator.alloc(f32, frames * 2);
    defer std.testing.allocator.free(out);
    k.run(.{ .ctx = &ctx, .process = Ctx.process }, in, 2, out, 2, frames, 0);
    try std.testing.expectEqual(@as(usize, 2), ctx.calls);
    try std.testing.expectEqual(@as(f32, 0.75), out[2 * (frames - 1)]);
    try std.testing.expectEqual(@as(f32, -0.5), out[2 * (frames - 1) + 1]);
}
