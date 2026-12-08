//! ALSA through libasound.so.2, dlopen'd (no headers / SDK at build time): PCM playback +
//! capture (the fallback when PipeWire is not running) and the sequencer API for MIDI input.
//! Constants and struct offsets are from alsa-lib's public headers (pcm.h, seq.h, seq_event.h).
const std = @import("std");
const dl = @import("dl.zig");
const audio = @import("audio.zig");

pub const Pcm = opaque {};
pub const Seq = opaque {};
pub const SeqClientInfo = opaque {};
pub const SeqPortInfo = opaque {};
pub const MidiEvent = opaque {};

pub const STREAM_PLAYBACK: c_int = 0;
pub const STREAM_CAPTURE: c_int = 1;
pub const FORMAT_FLOAT_LE: c_int = 14;
pub const ACCESS_RW_INTERLEAVED: c_int = 3;

pub const SEQ_OPEN_INPUT: c_int = 2;
pub const SEQ_PORT_CAP_READ: c_uint = 1 << 0;
pub const SEQ_PORT_CAP_WRITE: c_uint = 1 << 1;
pub const SEQ_PORT_CAP_SUBS_READ: c_uint = 1 << 5;
pub const SEQ_PORT_CAP_SUBS_WRITE: c_uint = 1 << 6;
pub const SEQ_PORT_CAP_NO_EXPORT: c_uint = 1 << 7;
pub const SEQ_PORT_TYPE_MIDI_GENERIC: c_uint = 1 << 1;
pub const SEQ_PORT_TYPE_APPLICATION: c_uint = 1 << 20;
/// snd_seq_event_t: type u8, flags u8, tag u8, queue u8, time 8 B, source {client, port},
/// dest {client, port}, data 12 B = 28 bytes.
pub const SeqEvent = extern struct {
    type: u8,
    flags: u8,
    tag: u8,
    queue: u8,
    time: [2]u32,
    source_client: u8,
    source_port: u8,
    dest_client: u8,
    dest_port: u8,
    data: [12]u8,
};
pub const SEQ_EVENT_PORT_START: u8 = 63; // a new port appeared (announce)
pub const SEQ_CLIENT_SYSTEM: c_int = 0;
pub const SEQ_PORT_SYSTEM_ANNOUNCE: c_int = 1;

pub const Lib = struct {
    snd_strerror: *const fn (c_int) callconv(.c) [*:0]const u8,
    // PCM
    snd_pcm_open: *const fn (*?*Pcm, [*:0]const u8, c_int, c_int) callconv(.c) c_int,
    snd_pcm_close: *const fn (*Pcm) callconv(.c) c_int,
    snd_pcm_set_params: *const fn (*Pcm, c_int, c_int, c_uint, c_uint, c_int, c_uint) callconv(.c) c_int,
    snd_pcm_get_params: *const fn (*Pcm, *c_ulong, *c_ulong) callconv(.c) c_int,
    snd_pcm_writei: *const fn (*Pcm, *const anyopaque, c_ulong) callconv(.c) c_long,
    snd_pcm_readi: *const fn (*Pcm, *anyopaque, c_ulong) callconv(.c) c_long,
    snd_pcm_recover: *const fn (*Pcm, c_int, c_int) callconv(.c) c_int,
    snd_pcm_prepare: *const fn (*Pcm) callconv(.c) c_int,
    snd_pcm_start: *const fn (*Pcm) callconv(.c) c_int,
    snd_pcm_drop: *const fn (*Pcm) callconv(.c) c_int,
    snd_pcm_link: *const fn (*Pcm, *Pcm) callconv(.c) c_int,
    // sequencer (MIDI)
    snd_seq_open: *const fn (*?*Seq, [*:0]const u8, c_int, c_int) callconv(.c) c_int,
    snd_seq_close: *const fn (*Seq) callconv(.c) c_int,
    snd_seq_set_client_name: *const fn (*Seq, [*:0]const u8) callconv(.c) c_int,
    snd_seq_client_id: *const fn (*Seq) callconv(.c) c_int,
    snd_seq_create_simple_port: *const fn (*Seq, [*:0]const u8, c_uint, c_uint) callconv(.c) c_int,
    snd_seq_connect_from: *const fn (*Seq, c_int, c_int, c_int) callconv(.c) c_int,
    snd_seq_nonblock: *const fn (*Seq, c_int) callconv(.c) c_int,
    snd_seq_event_input: *const fn (*Seq, *?*SeqEvent) callconv(.c) c_int,
    snd_seq_poll_descriptors_count: *const fn (*Seq, c_short) callconv(.c) c_int,
    snd_seq_poll_descriptors: *const fn (*Seq, [*]std.c.pollfd, c_uint, c_short) callconv(.c) c_int,
    snd_seq_client_info_malloc: *const fn (*?*SeqClientInfo) callconv(.c) c_int,
    snd_seq_client_info_free: *const fn (*SeqClientInfo) callconv(.c) void,
    snd_seq_client_info_set_client: *const fn (*SeqClientInfo, c_int) callconv(.c) void,
    snd_seq_client_info_get_client: *const fn (*const SeqClientInfo) callconv(.c) c_int,
    snd_seq_client_info_get_name: *const fn (*SeqClientInfo) callconv(.c) [*:0]const u8,
    snd_seq_query_next_client: *const fn (*Seq, *SeqClientInfo) callconv(.c) c_int,
    snd_seq_port_info_malloc: *const fn (*?*SeqPortInfo) callconv(.c) c_int,
    snd_seq_port_info_free: *const fn (*SeqPortInfo) callconv(.c) void,
    snd_seq_port_info_set_client: *const fn (*SeqPortInfo, c_int) callconv(.c) void,
    snd_seq_port_info_set_port: *const fn (*SeqPortInfo, c_int) callconv(.c) void,
    snd_seq_port_info_get_port: *const fn (*const SeqPortInfo) callconv(.c) c_int,
    snd_seq_port_info_get_capability: *const fn (*const SeqPortInfo) callconv(.c) c_uint,
    snd_seq_port_info_get_type: *const fn (*const SeqPortInfo) callconv(.c) c_uint,
    snd_seq_port_info_get_name: *const fn (*const SeqPortInfo) callconv(.c) [*:0]const u8,
    snd_seq_query_next_port: *const fn (*Seq, *SeqPortInfo) callconv(.c) c_int,
    snd_midi_event_new: *const fn (usize, *?*MidiEvent) callconv(.c) c_int,
    snd_midi_event_free: *const fn (*MidiEvent) callconv(.c) void,
    snd_midi_event_no_status: *const fn (*MidiEvent, c_int) callconv(.c) void,
    snd_midi_event_decode: *const fn (*MidiEvent, [*]u8, c_long, *const SeqEvent) callconv(.c) c_long,
};

var lib_once: ?Lib = null;
var lib_tried = false;
/// libasound, loaded once (main thread first).
pub fn lib() ?*const Lib {
    if (!lib_tried) {
        lib_tried = true;
        lib_once = dl.load(Lib, &.{ "libasound.so.2", "libasound.so" });
    }
    return if (lib_once) |*l| l else null;
}

// ------------------------------------------------------------------ PCM stream

pub const Stream = struct {
    gpa: std.mem.Allocator,
    a: *const Lib,
    play: *Pcm,
    cap: ?*Pcm = null,
    cb: audio.Callback,
    period: u32,
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(true),
    out: []f32,
    in: []f32,
    chunk: audio.Chunker = .{},
    dev_name: [64]u8 = undefined,
    dev_len: usize = 0,

    const channels = 2;

    pub fn open(gpa: std.mem.Allocator, cfg: audio.Config, cb: audio.Callback) audio.Error!*Stream {
        const a = lib() orelse return error.NoAudioDevice;
        const dev: [*:0]const u8 = std.c.getenv("TDAW_ALSA_DEVICE") orelse "default";
        // two periods of the requested size
        const latency_us: c_uint = @intCast(@as(u64, cfg.buffer_frames) * 2 * 1_000_000 / cfg.sample_rate);
        var play: ?*Pcm = null;
        if (a.snd_pcm_open(&play, dev, STREAM_PLAYBACK, 0) < 0) return error.NoAudioDevice;
        errdefer _ = a.snd_pcm_close(play.?);
        if (a.snd_pcm_set_params(play.?, FORMAT_FLOAT_LE, ACCESS_RW_INTERLEAVED, channels, cfg.sample_rate, 1, latency_us) < 0) return error.DeviceFailed;
        var buf_size: c_ulong = 0;
        var period: c_ulong = 0;
        if (a.snd_pcm_get_params(play.?, &buf_size, &period) < 0 or period == 0) return error.DeviceFailed;
        var cap: ?*Pcm = null;
        if (cfg.input) {
            if (a.snd_pcm_open(&cap, dev, STREAM_CAPTURE, 0) >= 0) {
                if (a.snd_pcm_set_params(cap.?, FORMAT_FLOAT_LE, ACCESS_RW_INTERLEAVED, channels, cfg.sample_rate, 1, latency_us) < 0 or
                    a.snd_pcm_link(cap.?, play.?) < 0)
                {
                    _ = a.snd_pcm_close(cap.?);
                    cap = null;
                    std.log.warn("audio: ALSA capture not usable; recording is silent", .{});
                }
            } else cap = null;
        }
        errdefer if (cap) |c| {
            _ = a.snd_pcm_close(c);
        };
        const s = try gpa.create(Stream);
        errdefer gpa.destroy(s);
        const p: u32 = @intCast(period);
        s.* = .{ .gpa = gpa, .a = a, .play = play.?, .cap = cap, .cb = cb, .period = p, .out = try gpa.alloc(f32, p * channels), .in = undefined };
        errdefer gpa.free(s.out);
        s.in = try gpa.alloc(f32, p * channels);
        errdefer gpa.free(s.in);
        @memset(s.in, 0);
        const nm = std.fmt.bufPrint(&s.dev_name, "ALSA {s}", .{std.mem.span(dev)}) catch "ALSA";
        s.dev_len = nm.len;
        // prime the playback buffer with silence so the first period has a deadline to meet
        @memset(s.out, 0);
        _ = a.snd_pcm_writei(s.play, s.out.ptr, period);
        _ = a.snd_pcm_writei(s.play, s.out.ptr, period);
        s.thread = std.Thread.spawn(.{}, run, .{s}) catch return error.DeviceFailed;
        return s;
    }

    fn run(s: *Stream) void {
        audio.promoteThread();
        const a = s.a;
        while (s.running.load(.acquire)) {
            if (s.cap) |c| {
                const r = a.snd_pcm_readi(c, s.in.ptr, s.period);
                if (r < 0) {
                    if (s.cb.xrun) |x| x(s.cb.ctx);
                    _ = a.snd_pcm_recover(c, @intCast(r), 1);
                    @memset(s.in, 0);
                }
            }
            s.chunk.run(s.cb, if (s.cap != null) s.in else &.{}, if (s.cap != null) channels else 0, s.out, channels, s.period, dl.monotonicNs());
            const w = a.snd_pcm_writei(s.play, s.out.ptr, s.period);
            if (w < 0) {
                if (s.cb.xrun) |x| x(s.cb.ctx);
                if (a.snd_pcm_recover(s.play, @intCast(w), 1) < 0) break;
            }
        }
    }

    pub fn close(s: *Stream) void {
        s.running.store(false, .release);
        if (s.thread) |t| t.join();
        _ = s.a.snd_pcm_drop(s.play);
        if (s.cap) |c| _ = s.a.snd_pcm_close(c);
        _ = s.a.snd_pcm_close(s.play);
        s.gpa.free(s.out);
        s.gpa.free(s.in);
        s.gpa.destroy(s);
    }

    pub fn name(s: *const Stream) []const u8 {
        return s.dev_name[0..s.dev_len];
    }
    pub fn bufferFrames(s: *const Stream) u32 {
        return s.period;
    }
};

test "seq event layout is alsa-lib's 28 bytes" {
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(SeqEvent));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(SeqEvent, "source_client"));
}
