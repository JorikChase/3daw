//! Live MIDI input per OS, one API (the app holds `midi_in.Input`): `create`, `destroy`,
//! `refresh` (pick up new devices), `n` + `sourceName` (for ⌘K / MCP) and the `ring` the audio
//! thread drains. macOS: CoreMIDI (coremidi.zig, the reference). Linux: the ALSA sequencer
//! (libasound dlopen'd, src/platform/alsa.zig), every readable port subscribed, events decoded
//! back to MIDI bytes and parsed like CoreMIDI packets. Elsewhere: no input yet.
const std = @import("std");
const builtin = @import("builtin");
const midi = @import("midi.zig");
const coremidi = @import("coremidi.zig");
const platform = @import("platform");

pub const Input = switch (builtin.os.tag) {
    .macos => coremidi.Input,
    .linux => AlsaInput,
    else => NoInput,
};

pub const max_sources = coremidi.max_sources;

pub const NoInput = struct {
    ring: midi.Ring = .{},
    n: usize = 0,
    pub fn create(_: std.mem.Allocator) !*NoInput {
        return error.Unsupported;
    }
    pub fn destroy(_: *NoInput) void {}
    pub fn refresh(_: *NoInput) void {}
    pub fn sourceName(_: *const NoInput, _: usize, _: []u8) []const u8 {
        return "";
    }
    pub fn setEnabled(_: *NoInput, _: usize, _: bool) void {}
    pub fn enabled(_: *const NoInput, _: usize) bool {
        return false;
    }
};

pub const AlsaInput = struct {
    const alsa = platform.alsa;

    gpa: std.mem.Allocator,
    a: *const alsa.Lib,
    seq: *alsa.Seq,
    port: c_int,
    me: c_int,
    dec: *alsa.MidiEvent,
    ring: midi.Ring = .{},
    sources: [max_sources]Source = undefined,
    n: usize = 0,
    /// set by the reader when the system announces a new port; `refresh` (main thread) connects it
    announced: std.atomic.Value(bool) = .init(false),
    received: std.atomic.Value(u64) = .init(0),
    dropped: std.atomic.Value(u64) = .init(0),
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(true),

    const Source = struct { client: u8, port: u8, id: u16, parser: coremidi.Parser = .{}, name: [64]u8 = @splat(0), on: std.atomic.Value(bool) = .init(true) };

    /// Settings ▸ MIDI: let source `i` feed tracks or not.
    pub fn setEnabled(in: *AlsaInput, i: usize, on: bool) void {
        if (i < in.n) in.sources[i].on.store(on, .release);
    }
    pub fn enabled(in: *const AlsaInput, i: usize) bool {
        return i < in.n and in.sources[i].on.load(.acquire);
    }

    pub fn create(gpa: std.mem.Allocator) !*AlsaInput {
        const a = alsa.lib() orelse return error.NoAlsa;
        var seq: ?*alsa.Seq = null;
        if (a.snd_seq_open(&seq, "default", alsa.SEQ_OPEN_INPUT, 0) < 0) return error.NoSequencer;
        errdefer _ = a.snd_seq_close(seq.?);
        _ = a.snd_seq_set_client_name(seq.?, "3DAW");
        const port = a.snd_seq_create_simple_port(seq.?, "3DAW in", alsa.SEQ_PORT_CAP_WRITE | alsa.SEQ_PORT_CAP_SUBS_WRITE, alsa.SEQ_PORT_TYPE_MIDI_GENERIC | alsa.SEQ_PORT_TYPE_APPLICATION);
        if (port < 0) return error.NoSequencer;
        var dec: ?*alsa.MidiEvent = null;
        if (a.snd_midi_event_new(256, &dec) < 0) return error.NoSequencer;
        a.snd_midi_event_no_status(dec.?, 1); // full status bytes: our parser handles running status
        const in = try gpa.create(AlsaInput);
        errdefer gpa.destroy(in);
        in.* = .{ .gpa = gpa, .a = a, .seq = seq.?, .port = port, .me = a.snd_seq_client_id(seq.?), .dec = dec.? };
        // hot-plug: the system announce port tells us about new ports
        _ = a.snd_seq_connect_from(in.seq, port, alsa.SEQ_CLIENT_SYSTEM, alsa.SEQ_PORT_SYSTEM_ANNOUNCE);
        in.refresh();
        _ = a.snd_seq_nonblock(in.seq, 1);
        in.thread = try std.Thread.spawn(.{}, reader, .{in});
        return in;
    }

    pub fn destroy(in: *AlsaInput) void {
        in.running.store(false, .release);
        if (in.thread) |t| t.join();
        in.a.snd_midi_event_free(in.dec);
        _ = in.a.snd_seq_close(in.seq);
        in.gpa.destroy(in);
    }

    /// Subscribes to readable ports not seen before. Main thread.
    pub fn refresh(in: *AlsaInput) void {
        const a = in.a;
        var ci: ?*alsa.SeqClientInfo = null;
        var pi: ?*alsa.SeqPortInfo = null;
        if (a.snd_seq_client_info_malloc(&ci) < 0) return;
        defer a.snd_seq_client_info_free(ci.?);
        if (a.snd_seq_port_info_malloc(&pi) < 0) return;
        defer a.snd_seq_port_info_free(pi.?);
        a.snd_seq_client_info_set_client(ci.?, -1);
        while (a.snd_seq_query_next_client(in.seq, ci.?) >= 0) {
            const client = a.snd_seq_client_info_get_client(ci.?);
            if (client == alsa.SEQ_CLIENT_SYSTEM or client == in.me) continue;
            a.snd_seq_port_info_set_client(pi.?, client);
            a.snd_seq_port_info_set_port(pi.?, -1);
            while (a.snd_seq_query_next_port(in.seq, pi.?) >= 0) {
                const caps = a.snd_seq_port_info_get_capability(pi.?);
                const want = alsa.SEQ_PORT_CAP_READ | alsa.SEQ_PORT_CAP_SUBS_READ;
                if (caps & want != want or caps & alsa.SEQ_PORT_CAP_NO_EXPORT != 0) continue;
                const port = a.snd_seq_port_info_get_port(pi.?);
                var known = false;
                for (in.sources[0..in.n]) |x| known = known or (x.client == client and x.port == port);
                if (known or in.n == max_sources) continue;
                if (a.snd_seq_connect_from(in.seq, in.port, client, port) < 0) continue;
                var src: Source = .{ .client = @intCast(client), .port = @intCast(port), .id = 0 };
                const nm = std.mem.span(a.snd_seq_port_info_get_name(pi.?));
                const len = @min(nm.len, src.name.len - 1);
                @memcpy(src.name[0..len], nm[0..len]);
                src.id = midi.sourceId(src.name[0..len]);
                in.sources[in.n] = src;
                in.n += 1; // the reader only reads `sources[0..n]` entries already published
            }
        }
        in.announced.store(false, .release);
    }

    pub fn sourceName(in: *const AlsaInput, i: usize, buf: []u8) []const u8 {
        if (i >= in.n) return "";
        const s = std.mem.sliceTo(&in.sources[i].name, 0);
        const len = @min(s.len, buf.len);
        @memcpy(buf[0..len], s[0..len]);
        return buf[0..len];
    }

    const Emitter = struct {
        in: *AlsaInput,
        src: u16,
        host_time: u64,
        pub fn emit(e: Emitter, m: midi.Msg) void {
            var x = m;
            x.src = e.src;
            x.host_time = e.host_time;
            _ = e.in.received.fetchAdd(1, .monotonic);
            if (!e.in.ring.push(x)) _ = e.in.dropped.fetchAdd(1, .monotonic);
        }
    };

    fn reader(in: *AlsaInput) void {
        const a = in.a;
        var fds: [4]std.c.pollfd = undefined;
        const nfd: c_uint = @intCast(@min(@max(a.snd_seq_poll_descriptors_count(in.seq, std.c.POLL.IN), 0), fds.len));
        _ = a.snd_seq_poll_descriptors(in.seq, &fds, nfd, std.c.POLL.IN);
        var bytes: [256]u8 = undefined;
        while (in.running.load(.acquire)) {
            if (std.c.poll(&fds, nfd, 100) <= 0) continue;
            while (true) {
                var ev: ?*alsa.SeqEvent = null;
                if (a.snd_seq_event_input(in.seq, &ev) < 0) break;
                const e = ev orelse break;
                if (e.type == alsa.SEQ_EVENT_PORT_START) {
                    in.announced.store(true, .release);
                    continue;
                }
                const n = a.snd_midi_event_decode(in.dec, &bytes, bytes.len, e);
                if (n <= 0) continue;
                const src = in.find(e.source_client, e.source_port) orelse continue;
                const em: Emitter = .{ .in = in, .src = src.id, .host_time = platform.dl.monotonicNs() };
                if (src.on.load(.acquire)) for (bytes[0..@intCast(n)]) |b| src.parser.feed(b, em);
            }
        }
    }

    fn find(in: *AlsaInput, client: u8, port: u8) ?*Source {
        for (in.sources[0..in.n]) |*s| if (s.client == client and s.port == port) return s;
        return null;
    }
};
