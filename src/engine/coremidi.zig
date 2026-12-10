//! M4: CoreMIDI input. One client + one input port connected to every MIDI source; incoming
//! bytes are parsed (running status, realtime bytes and SysEx skipped) into channel messages and
//! pushed to a `midi.Ring` the audio thread drains (monitoring + recording, see render.zig).
//! `refresh` connects sources that appeared since (call it from the UI idle loop now and then).
//! M5 MIDI: every message carries its packet's host timestamp (now, if the sender left it 0)
//! and its source's id (`midi.sourceId` of the display name) for per-track input filters.
const std = @import("std");
const midi = @import("midi.zig");

const OSStatus = i32;
const MIDIObjectRef = u32;
const CFStringRef = ?*const anyopaque;

const MIDIPacket = extern struct {
    // #pragma pack(4): the u64 timestamp is only 4-aligned
    ts_lo: u32,
    ts_hi: u32,
    length: u16,
    data: [256]u8,
};
const MIDIPacketList = extern struct { num: u32, first: MIDIPacket };

const ReadProc = *const fn (list: *const MIDIPacketList, read_ref: ?*anyopaque, src_ref: ?*anyopaque) callconv(.c) void;

extern "c" fn MIDIClientCreate(name: CFStringRef, notify: ?*const anyopaque, ref: ?*anyopaque, out: *MIDIObjectRef) OSStatus;
extern "c" fn MIDIClientDispose(client: MIDIObjectRef) OSStatus;
extern "c" fn MIDIInputPortCreate(client: MIDIObjectRef, name: CFStringRef, proc: ReadProc, ref: ?*anyopaque, out: *MIDIObjectRef) OSStatus;
extern "c" fn MIDIGetNumberOfSources() usize;
extern "c" fn MIDIGetSource(i: usize) MIDIObjectRef;
extern "c" fn MIDIPortConnectSource(port: MIDIObjectRef, src: MIDIObjectRef, ref: ?*anyopaque) OSStatus;
extern "c" fn MIDIObjectGetStringProperty(obj: MIDIObjectRef, prop: CFStringRef, out: *CFStringRef) OSStatus;
extern "c" fn CFStringCreateWithCString(alloc: ?*anyopaque, s: [*:0]const u8, enc: u32) CFStringRef;
extern "c" fn CFStringGetCString(s: CFStringRef, buf: [*]u8, len: isize, enc: u32) bool;
extern "c" fn CFRelease(x: ?*const anyopaque) void;
extern const kMIDIPropertyDisplayName: CFStringRef;
extern "c" fn mach_absolute_time() u64;
const utf8: u32 = 0x0800_0100;

/// Streaming parser for one source (running status, SysEx and realtime bytes skipped).
pub const Parser = struct {
    status: u8 = 0,
    data: [2]u8 = .{ 0, 0 },
    n: u8 = 0,
    sysex: bool = false,

    pub fn feed(p: *Parser, b: u8, out: anytype) void {
        if (b >= 0xF8) return; // realtime: clock, start/stop, active sensing
        if (b == 0xF0) {
            p.sysex = true;
            return;
        }
        if (b == 0xF7) {
            p.sysex = false;
            return;
        }
        if (b & 0x80 != 0) {
            p.sysex = false;
            if (b >= 0xF0) { // system common: drop and clear running status
                p.status = 0;
                return;
            }
            p.status = b;
            p.n = 0;
            return;
        }
        if (p.sysex or p.status == 0) return;
        p.data[p.n] = b;
        p.n += 1;
        const need: u8 = if (p.status & 0xF0 == 0xC0 or p.status & 0xF0 == 0xD0) 1 else 2;
        if (p.n == need) {
            out.emit(.{ .bytes = .{ p.status, p.data[0], if (need == 2) p.data[1] else 0 }, .len = need + 1 });
            p.n = 0; // running status stays
        }
    }
};

pub const max_sources = 64;

const Source = struct {
    input: *Input,
    ref: MIDIObjectRef,
    parser: Parser = .{},
    /// `midi.sourceId` of the display name.
    id: u16 = 0,
    /// Settings ▸ MIDI: this port feeds tracks (off = its messages are dropped).
    on: std.atomic.Value(bool) = .init(true),
};

pub const Input = struct {
    gpa: std.mem.Allocator,
    ring: midi.Ring = .{},
    client: MIDIObjectRef = 0,
    port: MIDIObjectRef = 0,
    sources: [max_sources]Source = undefined,
    n: usize = 0,
    /// Messages received (any thread), for tests and the status line.
    received: std.atomic.Value(u64) = .init(0),
    dropped: std.atomic.Value(u64) = .init(0),

    /// Creates the client and port and connects every source. Errors when CoreMIDI is unavailable.
    pub fn create(gpa: std.mem.Allocator) !*Input {
        const in = try gpa.create(Input);
        errdefer gpa.destroy(in);
        in.* = .{ .gpa = gpa };
        const name = CFStringCreateWithCString(null, "3DAW", utf8);
        defer CFRelease(name);
        if (MIDIClientCreate(name, null, null, &in.client) != 0) return error.CoreMidi;
        errdefer _ = MIDIClientDispose(in.client);
        const pname = CFStringCreateWithCString(null, "3DAW in", utf8);
        defer CFRelease(pname);
        if (MIDIInputPortCreate(in.client, pname, readProc, in, &in.port) != 0) return error.CoreMidi;
        in.refresh();
        return in;
    }

    pub fn destroy(in: *Input) void {
        _ = MIDIClientDispose(in.client); // disposes the port and its connections
        in.gpa.destroy(in);
    }

    /// Connects sources not seen before (new devices). Main thread.
    pub fn refresh(in: *Input) void {
        const count = MIDIGetNumberOfSources();
        var i: usize = 0;
        while (i < count and in.n < max_sources) : (i += 1) {
            const s = MIDIGetSource(i);
            if (s == 0) continue;
            var known = false;
            for (in.sources[0..in.n]) |x| known = known or x.ref == s;
            if (known) continue;
            in.sources[in.n] = .{ .input = in, .ref = s };
            var nb: [128]u8 = undefined;
            in.sources[in.n].id = midi.sourceId(nameOf(s, &nb));
            if (MIDIPortConnectSource(in.port, s, &in.sources[in.n]) == 0) in.n += 1;
        }
    }

    /// Settings ▸ MIDI: let source `i` feed tracks or not (any thread).
    pub fn setEnabled(in: *Input, i: usize, on: bool) void {
        if (i < in.n) in.sources[i].on.store(on, .release);
    }
    pub fn enabled(in: *const Input, i: usize) bool {
        return i < in.n and in.sources[i].on.load(.acquire);
    }

    /// Display name of connected source `i` into `buf`.
    pub fn sourceName(in: *const Input, i: usize, buf: []u8) []const u8 {
        if (i >= in.n) return "";
        return nameOf(in.sources[i].ref, buf);
    }

    fn nameOf(ref: MIDIObjectRef, buf: []u8) []const u8 {
        var s: CFStringRef = null;
        if (MIDIObjectGetStringProperty(ref, kMIDIPropertyDisplayName, &s) != 0 or s == null) return "MIDI source";
        defer CFRelease(s);
        if (!CFStringGetCString(s, buf.ptr, @intCast(buf.len), utf8)) return "MIDI source";
        return std.mem.sliceTo(buf, 0);
    }

    fn emit(in: *Input, m: midi.Msg) void {
        _ = in.received.fetchAdd(1, .monotonic);
        if (!in.ring.push(m)) _ = in.dropped.fetchAdd(1, .monotonic);
    }

    const Emitter = struct {
        in: *Input,
        src: u16,
        host_time: u64,
        fn emit(e: Emitter, m: midi.Msg) void {
            var x = m;
            x.src = e.src;
            x.host_time = e.host_time;
            e.in.emit(x);
        }
    };

    /// CoreMIDI's thread.
    fn readProc(list: *const MIDIPacketList, _: ?*anyopaque, src_ref: ?*anyopaque) callconv(.c) void {
        const src: *Source = @ptrCast(@alignCast(src_ref orelse return));
        if (!src.on.load(.acquire)) return;
        var pkt: *const MIDIPacket = &list.first;
        var k: u32 = 0;
        while (k < list.num) : (k += 1) {
            const ts = @as(u64, pkt.ts_hi) << 32 | pkt.ts_lo;
            const em: Emitter = .{ .in = src.input, .src = src.id, .host_time = if (ts != 0) ts else mach_absolute_time() };
            for (pkt.data[0..@min(pkt.length, 256)]) |b| src.parser.feed(b, em);
            // MIDIPacketNext on arm64: next packet starts 4-aligned after the data
            const next = @intFromPtr(&pkt.data) + pkt.length;
            pkt = @ptrFromInt(std.mem.alignForward(usize, next, 4));
        }
    }
};

test "parser: running status, sysex and realtime bytes skipped, 2-byte messages" {
    const Col = struct {
        got: [8]midi.Msg = undefined,
        n: usize = 0,
        fn emit(c: *@This(), m: midi.Msg) void {
            c.got[c.n] = m;
            c.n += 1;
        }
    };
    var c: Col = .{};
    var p: Parser = .{};
    const bytes = [_]u8{ 0x90, 60, 100, 0xF8, 62, 90, 0xF0, 1, 2, 3, 0xF7, 0xD0, 77, 0xB1, 74, 10, 0x80, 60, 0 };
    for (bytes) |b| p.feed(b, &c);
    try std.testing.expectEqual(@as(usize, 5), c.n);
    try std.testing.expectEqual([3]u8{ 0x90, 62, 90 }, c.got[1].bytes); // running status across a clock byte
    try std.testing.expectEqual(@as(u8, 2), c.got[2].len); // channel pressure
    try std.testing.expectEqual([3]u8{ 0xB1, 74, 10 }, c.got[3].bytes);
}

test "CoreMIDI client opens (sources: however many are attached)" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const in = Input.create(std.testing.allocator) catch return error.SkipZigTest;
    defer in.destroy();
    var buf: [128]u8 = undefined;
    for (0..in.n) |i| std.debug.print("  MIDI source {d}: {s}\n", .{ i, in.sourceName(i, &buf) });
}
