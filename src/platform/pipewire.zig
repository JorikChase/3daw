//! PipeWire through libpipewire-0.3.so.0, dlopen'd (no headers / SDK at build time). One
//! playback stream drives the engine from PipeWire's realtime data thread (RT_PROCESS); with
//! input, a capture stream feeds a ring the playback side reads (one period of extra latency).
//! The format is an SPA POD built by hand (spa/param/audio/format-utils.h does it with inline
//! builder functions that dlopen cannot reach). Needs PipeWire ≥ 0.3.49 (`pw_buffer.requested`).
const std = @import("std");
const dl = @import("dl.zig");
const audio = @import("audio.zig");

const Loop = opaque {};
const ThreadLoop = opaque {};
const Properties = opaque {};
const PwStream = opaque {};

const SpaChunk = extern struct { offset: u32, size: u32, stride: i32, flags: i32 };
const SpaData = extern struct { type: u32, flags: u32, fd: i64, mapoffset: u32, maxsize: u32, data: ?*anyopaque, chunk: *SpaChunk };
const SpaBuffer = extern struct { n_metas: u32, n_datas: u32, metas: ?*anyopaque, datas: [*]SpaData };
const PwBuffer = extern struct { buffer: *SpaBuffer, user_data: ?*anyopaque, size: u64, requested: u64 };

/// struct pw_stream_events, version 0 (destroy … drained).
const Events = extern struct {
    version: u32 = 0,
    destroy: ?*const fn (?*anyopaque) callconv(.c) void = null,
    state_changed: ?*const fn (?*anyopaque, c_int, c_int, ?[*:0]const u8) callconv(.c) void = null,
    control_info: ?*const anyopaque = null,
    io_changed: ?*const anyopaque = null,
    param_changed: ?*const anyopaque = null,
    add_buffer: ?*const anyopaque = null,
    remove_buffer: ?*const anyopaque = null,
    process: ?*const fn (?*anyopaque) callconv(.c) void = null,
    drained: ?*const anyopaque = null,
};

const DIRECTION_INPUT: c_int = 0;
const DIRECTION_OUTPUT: c_int = 1;
const ID_ANY: u32 = 0xffff_ffff;
const FLAG_AUTOCONNECT: c_int = 1 << 0;
const FLAG_MAP_BUFFERS: c_int = 1 << 2;
const FLAG_RT_PROCESS: c_int = 1 << 4;

pub const Lib = struct {
    pw_init: *const fn (?*c_int, ?*anyopaque) callconv(.c) void,
    pw_get_library_version: *const fn () callconv(.c) [*:0]const u8,
    pw_thread_loop_new: *const fn ([*:0]const u8, ?*const anyopaque) callconv(.c) ?*ThreadLoop,
    pw_thread_loop_get_loop: *const fn (*ThreadLoop) callconv(.c) *Loop,
    pw_thread_loop_start: *const fn (*ThreadLoop) callconv(.c) c_int,
    pw_thread_loop_stop: *const fn (*ThreadLoop) callconv(.c) void,
    pw_thread_loop_destroy: *const fn (*ThreadLoop) callconv(.c) void,
    pw_thread_loop_lock: *const fn (*ThreadLoop) callconv(.c) void,
    pw_thread_loop_unlock: *const fn (*ThreadLoop) callconv(.c) void,
    pw_properties_new_string: *const fn ([*:0]const u8) callconv(.c) ?*Properties,
    pw_stream_new_simple: *const fn (*Loop, [*:0]const u8, *Properties, *const Events, ?*anyopaque) callconv(.c) ?*PwStream,
    pw_stream_connect: *const fn (*PwStream, c_int, u32, c_int, [*]const *const anyopaque, u32) callconv(.c) c_int,
    pw_stream_dequeue_buffer: *const fn (*PwStream) callconv(.c) ?*PwBuffer,
    pw_stream_queue_buffer: *const fn (*PwStream, *PwBuffer) callconv(.c) c_int,
    pw_stream_destroy: *const fn (*PwStream) callconv(.c) void,
};

var lib_once: ?Lib = null;
var lib_tried = false;
fn lib() ?*const Lib {
    if (!lib_tried) {
        lib_tried = true;
        lib_once = dl.load(Lib, &.{ "libpipewire-0.3.so.0", "libpipewire-0.3.so" });
        if (lib_once) |*l| l.pw_init(null, null);
    }
    return if (lib_once) |*l| l else null;
}

// ------------------------------------------------------------------ SPA format POD

const SPA_TYPE_Id: u32 = 3;
const SPA_TYPE_Int: u32 = 4;
const SPA_TYPE_Object: u32 = 15;
const SPA_TYPE_OBJECT_Format: u32 = 0x40003;
const SPA_PARAM_EnumFormat: u32 = 3;
const SPA_FORMAT_mediaType: u32 = 1;
const SPA_FORMAT_mediaSubtype: u32 = 2;
const SPA_FORMAT_AUDIO_format: u32 = 0x10001;
const SPA_FORMAT_AUDIO_rate: u32 = 0x10003;
const SPA_FORMAT_AUDIO_channels: u32 = 0x10004;
const SPA_MEDIA_TYPE_audio: u32 = 1;
const SPA_MEDIA_SUBTYPE_raw: u32 = 1;
/// SPA_AUDIO_FORMAT_F32_LE (spa/param/audio/raw.h: START_Interleaved 0x100 + 27).
const SPA_AUDIO_FORMAT_F32_LE: u32 = 0x11b;

/// `{ Object(Format, EnumFormat): mediaType audio, subtype raw, F32LE, rate, channels }`:
/// 8-byte pod header + 8-byte object body + 5 properties × 24 bytes.
pub fn formatPod(rate: u32, channels: u32) [34]u32 {
    var w: [34]u32 = @splat(0);
    w[0] = (34 - 2) * 4; // body size (everything after this 8-byte header)
    w[1] = SPA_TYPE_Object;
    w[2] = SPA_TYPE_OBJECT_Format;
    w[3] = SPA_PARAM_EnumFormat;
    const props = [_][3]u32{
        .{ SPA_FORMAT_mediaType, SPA_TYPE_Id, SPA_MEDIA_TYPE_audio },
        .{ SPA_FORMAT_mediaSubtype, SPA_TYPE_Id, SPA_MEDIA_SUBTYPE_raw },
        .{ SPA_FORMAT_AUDIO_format, SPA_TYPE_Id, SPA_AUDIO_FORMAT_F32_LE },
        .{ SPA_FORMAT_AUDIO_rate, SPA_TYPE_Int, rate },
        .{ SPA_FORMAT_AUDIO_channels, SPA_TYPE_Int, channels },
    };
    for (props, 0..) |p, i| {
        const o = 4 + i * 6;
        w[o] = p[0]; // key
        w[o + 1] = 0; // flags
        w[o + 2] = 4; // value pod size
        w[o + 3] = p[1]; // value pod type
        w[o + 4] = p[2]; // value
        w[o + 5] = 0; // pad to 8
    }
    return w;
}

// ------------------------------------------------------------------ stream

pub const Stream = struct {
    gpa: std.mem.Allocator,
    a: *const Lib,
    tl: *ThreadLoop,
    play: *PwStream,
    cap: ?*PwStream = null,
    cb: audio.Callback,
    cfg: audio.Config,
    chunk: audio.Chunker = .{},
    events: Events = .{},
    cap_events: Events = .{},
    /// capture → playback (interleaved stereo), single producer / consumer
    ring: []f32,
    ring_w: std.atomic.Value(usize) = .init(0),
    ring_r: std.atomic.Value(usize) = .init(0),
    in_tmp: []f32,
    pod: [34]u32,

    const channels = 2;
    const ring_frames = 16384;

    pub fn open(gpa: std.mem.Allocator, cfg: audio.Config, cb: audio.Callback) audio.Error!*Stream {
        const a = lib() orelse return error.NoAudioDevice;
        const tl = a.pw_thread_loop_new("3daw-pw", null) orelse return error.NoAudioDevice;
        errdefer a.pw_thread_loop_destroy(tl);
        const s = try gpa.create(Stream);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .a = a, .tl = tl, .play = undefined, .cb = cb, .cfg = cfg, .ring = try gpa.alloc(f32, ring_frames * channels), .in_tmp = undefined, .pod = formatPod(cfg.sample_rate, channels) };
        errdefer gpa.free(s.ring);
        s.in_tmp = try gpa.alloc(f32, audio.max_block * channels);
        errdefer gpa.free(s.in_tmp);
        s.events = .{ .process = onPlay };
        s.cap_events = .{ .process = onCapture };

        var pb: [256]u8 = undefined;
        const props_s = std.fmt.bufPrintZ(&pb, "media.type=Audio media.category=Playback media.role=Production node.name={s} node.latency={d}/{d}", .{ std.mem.span(cfg.client_name), cfg.buffer_frames, cfg.sample_rate }) catch return error.DeviceFailed;
        const loop = a.pw_thread_loop_get_loop(tl);
        a.pw_thread_loop_lock(tl);
        const props = a.pw_properties_new_string(props_s.ptr) orelse {
            a.pw_thread_loop_unlock(tl);
            return error.DeviceFailed;
        };
        s.play = a.pw_stream_new_simple(loop, cfg.client_name, props, &s.events, s) orelse {
            a.pw_thread_loop_unlock(tl);
            return error.DeviceFailed;
        };
        const params = [_]*const anyopaque{@ptrCast(&s.pod)};
        if (a.pw_stream_connect(s.play, DIRECTION_OUTPUT, ID_ANY, FLAG_AUTOCONNECT | FLAG_MAP_BUFFERS | FLAG_RT_PROCESS, &params, 1) < 0) {
            a.pw_stream_destroy(s.play);
            a.pw_thread_loop_unlock(tl);
            return error.NoAudioDevice;
        }
        if (cfg.input) capture: {
            const cprops_s = std.fmt.bufPrintZ(&pb, "media.type=Audio media.category=Capture media.role=Production node.name={s}-in node.latency={d}/{d}", .{ std.mem.span(cfg.client_name), cfg.buffer_frames, cfg.sample_rate }) catch break :capture;
            const cprops = a.pw_properties_new_string(cprops_s.ptr) orelse break :capture;
            const c = a.pw_stream_new_simple(loop, cfg.client_name, cprops, &s.cap_events, s) orelse break :capture;
            if (a.pw_stream_connect(c, DIRECTION_INPUT, ID_ANY, FLAG_AUTOCONNECT | FLAG_MAP_BUFFERS | FLAG_RT_PROCESS, &params, 1) < 0) {
                a.pw_stream_destroy(c);
                std.log.warn("audio: PipeWire capture not usable; recording is silent", .{});
                break :capture;
            }
            s.cap = c;
        }
        a.pw_thread_loop_unlock(tl);
        if (a.pw_thread_loop_start(tl) < 0) {
            a.pw_thread_loop_lock(tl);
            if (s.cap) |c| a.pw_stream_destroy(c);
            a.pw_stream_destroy(s.play);
            a.pw_thread_loop_unlock(tl);
            return error.DeviceFailed;
        }
        return s;
    }

    /// PipeWire's realtime data thread: one playback quantum.
    fn onPlay(data: ?*anyopaque) callconv(.c) void {
        const s: *Stream = @ptrCast(@alignCast(data.?));
        const a = s.a;
        const b = a.pw_stream_dequeue_buffer(s.play) orelse return;
        defer _ = a.pw_stream_queue_buffer(s.play, b);
        const d = &b.buffer.datas[0];
        const p: [*]f32 = @ptrCast(@alignCast(d.data orelse return));
        const stride = 4 * channels;
        var n: usize = d.maxsize / stride;
        if (b.requested != 0) n = @min(n, @as(usize, @intCast(b.requested)));
        const out = p[0 .. n * channels];
        var in: []const f32 = &.{};
        if (s.cap != null) {
            const want = @min(n, audio.max_block);
            for (0..want * channels) |i| s.in_tmp[i] = s.ringPop();
            in = s.in_tmp[0 .. want * channels];
            // longer quanta than max_block: the rest of the input is zeros (rare: quantum > 4096)
        }
        s.chunk.run(s.cb, in, if (in.len > 0) channels else 0, out, channels, if (in.len > 0) @min(n, audio.max_block) else n, dl.monotonicNs());
        if (in.len > 0 and n > audio.max_block) s.chunk.run(s.cb, &.{}, 0, out[audio.max_block * channels ..], channels, n - audio.max_block, dl.monotonicNs());
        d.chunk.* = .{ .offset = 0, .size = @intCast(n * stride), .stride = @intCast(stride), .flags = 0 };
    }

    fn onCapture(data: ?*anyopaque) callconv(.c) void {
        const s: *Stream = @ptrCast(@alignCast(data.?));
        const a = s.a;
        const c = s.cap orelse return;
        const b = a.pw_stream_dequeue_buffer(c) orelse return;
        defer _ = a.pw_stream_queue_buffer(c, b);
        const d = &b.buffer.datas[0];
        const p: [*]const f32 = @ptrCast(@alignCast(d.data orelse return));
        const off = d.chunk.offset / 4;
        const n = d.chunk.size / 4;
        for (p[off .. off + n]) |v| s.ringPush(v);
    }

    fn ringPush(s: *Stream, v: f32) void {
        const w = s.ring_w.load(.monotonic);
        const next = (w + 1) % s.ring.len;
        if (next == s.ring_r.load(.acquire)) return; // full: drop
        s.ring[w] = v;
        s.ring_w.store(next, .release);
    }
    fn ringPop(s: *Stream) f32 {
        const r = s.ring_r.load(.monotonic);
        if (r == s.ring_w.load(.acquire)) return 0;
        const v = s.ring[r];
        s.ring_r.store((r + 1) % s.ring.len, .release);
        return v;
    }

    pub fn close(s: *Stream) void {
        const a = s.a;
        a.pw_thread_loop_lock(s.tl);
        if (s.cap) |c| a.pw_stream_destroy(c);
        a.pw_stream_destroy(s.play);
        a.pw_thread_loop_unlock(s.tl);
        a.pw_thread_loop_stop(s.tl);
        a.pw_thread_loop_destroy(s.tl);
        s.gpa.free(s.ring);
        s.gpa.free(s.in_tmp);
        s.gpa.destroy(s);
    }

    pub fn name(_: *const Stream) []const u8 {
        return "PipeWire";
    }
    pub fn bufferFrames(s: *const Stream) u32 {
        return s.cfg.buffer_frames;
    }
};

test "format pod: object header, five 24-byte properties" {
    const w = formatPod(48000, 2);
    try std.testing.expectEqual(@as(u32, 128), w[0]); // body bytes = 136 - 8
    try std.testing.expectEqual(SPA_TYPE_Object, w[1]);
    try std.testing.expectEqual(@as(u32, 48000), w[4 + 3 * 6 + 4]);
    try std.testing.expectEqual(@as(u32, 2), w[4 + 4 * 6 + 4]);
}
