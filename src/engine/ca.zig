//! Hand-written CoreAudio / CoreFoundation bindings — ported from experiments/R3-zig-engine/src/ca.zig.
//! Written from Apple's public headers (CoreAudio/AudioHardware.h, AudioHardwareBase.h,
//! CoreAudioTypes.h, CoreFoundation). No @cImport: keeps the build independent of the SDK's
//! header quirks and of Zig's translate-c churn.
const std = @import("std");

pub const OSStatus = i32;
pub const AudioObjectID = u32;
pub const Boolean = u8;

/// Four-char-code helper: fourcc("dOut") == 'dOut'.
pub fn fourcc(comptime s: *const [4]u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | @as(u32, s[3]);
}

pub const kAudioObjectSystemObject: AudioObjectID = 1;
pub const kAudioObjectUnknown: AudioObjectID = 0;

pub const scope_global = fourcc("glob");
pub const scope_input = fourcc("inpt");
pub const scope_output = fourcc("outp");
pub const element_main: u32 = 0;

pub const prop = struct {
    pub const default_input = fourcc("dIn ");
    pub const default_output = fourcc("dOut");
    pub const devices = fourcc("dev#");
    pub const name = fourcc("lnam");
    pub const device_uid = fourcc("uid ");
    pub const buffer_frame_size = fourcc("fsiz");
    pub const buffer_frame_size_range = fourcc("fsz#");
    pub const nominal_sample_rate = fourcc("nsrt");
    pub const latency = fourcc("ltnc"); // device and stream
    pub const safety_offset = fourcc("saft");
    pub const streams = fourcc("stm#");
    pub const stream_virtual_format = fourcc("sfmt");
    pub const processor_overload = fourcc("over");
    pub const io_cycle_usage = fourcc("ncyc");
    pub const stream_configuration = fourcc("slay");
};

pub const AudioObjectPropertyAddress = extern struct {
    mSelector: u32,
    mScope: u32,
    mElement: u32 = element_main,
};

pub const SMPTETime = extern struct {
    mSubframes: i16,
    mSubframeDivisor: i16,
    mCounter: u32,
    mType: u32,
    mFlags: u32,
    mHours: i16,
    mMinutes: i16,
    mSeconds: i16,
    mFrames: i16,
};

pub const AudioTimeStamp = extern struct {
    mSampleTime: f64,
    mHostTime: u64,
    mRateScalar: f64,
    mWordClockTime: u64,
    mSMPTETime: SMPTETime,
    mFlags: u32,
    mReserved: u32,
};

pub const AudioBuffer = extern struct {
    mNumberChannels: u32,
    mDataByteSize: u32,
    mData: ?*anyopaque,
};

/// Variable-length in C (`AudioBuffer mBuffers[1]`); use `buffers()`.
pub const AudioBufferList = extern struct {
    mNumberBuffers: u32,
    mBuffers: [1]AudioBuffer,

    pub fn buffers(self: *const AudioBufferList) []AudioBuffer {
        const p: [*]AudioBuffer = @ptrCast(@constCast(&self.mBuffers));
        return p[0..self.mNumberBuffers];
    }
};

pub const AudioValueRange = extern struct { mMinimum: f64, mMaximum: f64 };

pub const AudioStreamBasicDescription = extern struct {
    mSampleRate: f64,
    mFormatID: u32,
    mFormatFlags: u32,
    mBytesPerPacket: u32,
    mFramesPerPacket: u32,
    mBytesPerFrame: u32,
    mChannelsPerFrame: u32,
    mBitsPerChannel: u32,
    mReserved: u32,
};
pub const kAudioFormatFlagIsFloat: u32 = 1 << 0;
pub const kAudioFormatFlagIsNonInterleaved: u32 = 1 << 5;

pub const AudioDeviceIOProc = *const fn (
    inDevice: AudioObjectID,
    inNow: *const AudioTimeStamp,
    inInputData: *const AudioBufferList,
    inInputTime: *const AudioTimeStamp,
    outOutputData: *AudioBufferList,
    inOutputTime: *const AudioTimeStamp,
    inClientData: ?*anyopaque,
) callconv(.c) OSStatus;
pub const AudioDeviceIOProcID = ?*anyopaque;

pub const AudioObjectPropertyListenerProc = *const fn (
    inObjectID: AudioObjectID,
    inNumberAddresses: u32,
    inAddresses: [*]const AudioObjectPropertyAddress,
    inClientData: ?*anyopaque,
) callconv(.c) OSStatus;

pub extern "c" fn AudioObjectGetPropertyDataSize(id: AudioObjectID, addr: *const AudioObjectPropertyAddress, qsize: u32, qdata: ?*const anyopaque, outSize: *u32) OSStatus;
pub extern "c" fn AudioObjectGetPropertyData(id: AudioObjectID, addr: *const AudioObjectPropertyAddress, qsize: u32, qdata: ?*const anyopaque, ioSize: *u32, outData: *anyopaque) OSStatus;
pub extern "c" fn AudioObjectSetPropertyData(id: AudioObjectID, addr: *const AudioObjectPropertyAddress, qsize: u32, qdata: ?*const anyopaque, size: u32, data: *const anyopaque) OSStatus;
pub extern "c" fn AudioObjectAddPropertyListener(id: AudioObjectID, addr: *const AudioObjectPropertyAddress, listener: AudioObjectPropertyListenerProc, client: ?*anyopaque) OSStatus;
pub extern "c" fn AudioObjectRemovePropertyListener(id: AudioObjectID, addr: *const AudioObjectPropertyAddress, listener: AudioObjectPropertyListenerProc, client: ?*anyopaque) OSStatus;
pub extern "c" fn AudioDeviceCreateIOProcID(dev: AudioObjectID, proc: AudioDeviceIOProc, client: ?*anyopaque, outID: *AudioDeviceIOProcID) OSStatus;
pub extern "c" fn AudioDeviceDestroyIOProcID(dev: AudioObjectID, id: AudioDeviceIOProcID) OSStatus;
pub extern "c" fn AudioDeviceStart(dev: AudioObjectID, id: AudioDeviceIOProcID) OSStatus;
pub extern "c" fn AudioDeviceStop(dev: AudioObjectID, id: AudioDeviceIOProcID) OSStatus;
pub extern "c" fn AudioHardwareCreateAggregateDevice(desc: CFDictionaryRef, outID: *AudioObjectID) OSStatus;
pub extern "c" fn AudioHardwareDestroyAggregateDevice(id: AudioObjectID) OSStatus;

// ---- mach time (libSystem) ----
pub const mach_timebase_info_data_t = extern struct { numer: u32, denom: u32 };
pub extern "c" fn mach_absolute_time() u64;
pub extern "c" fn mach_timebase_info(info: *mach_timebase_info_data_t) c_int;

// ---- CoreFoundation ----
pub const CFTypeRef = *const anyopaque;
pub const CFStringRef = *const anyopaque;
pub const CFDictionaryRef = *const anyopaque;
pub const CFMutableDictionaryRef = *anyopaque;
pub const CFMutableArrayRef = *anyopaque;
pub const CFNumberRef = *const anyopaque;
pub const kCFStringEncodingUTF8: u32 = 0x08000100;
pub const kCFNumberSInt32Type: isize = 3;

const Callbacks6 = extern struct { a: isize, b: ?*anyopaque, c: ?*anyopaque, d: ?*anyopaque, e: ?*anyopaque, f: ?*anyopaque };
const Callbacks5 = extern struct { a: isize, b: ?*anyopaque, c: ?*anyopaque, d: ?*anyopaque, e: ?*anyopaque };
pub extern "c" const kCFTypeDictionaryKeyCallBacks: Callbacks6;
pub extern "c" const kCFTypeDictionaryValueCallBacks: Callbacks5;
pub extern "c" const kCFTypeArrayCallBacks: Callbacks5;

pub extern "c" fn CFStringCreateWithCString(alloc: ?*anyopaque, cstr: [*:0]const u8, enc: u32) ?CFStringRef;
pub extern "c" fn CFStringGetCString(s: CFStringRef, buf: [*]u8, size: isize, enc: u32) Boolean;
pub extern "c" fn CFDictionaryCreateMutable(alloc: ?*anyopaque, cap: isize, k: *const Callbacks6, v: *const Callbacks5) ?CFMutableDictionaryRef;
pub extern "c" fn CFDictionarySetValue(d: CFMutableDictionaryRef, key: *const anyopaque, value: *const anyopaque) void;
pub extern "c" fn CFArrayCreateMutable(alloc: ?*anyopaque, cap: isize, cb: *const Callbacks5) ?CFMutableArrayRef;
pub extern "c" fn CFArrayAppendValue(a: CFMutableArrayRef, v: *const anyopaque) void;
pub extern "c" fn CFNumberCreate(alloc: ?*anyopaque, t: isize, v: *const anyopaque) ?CFNumberRef;
pub extern "c" fn CFRelease(o: *const anyopaque) void;

pub fn cfstr(s: [*:0]const u8) CFStringRef {
    return CFStringCreateWithCString(null, s, kCFStringEncodingUTF8).?;
}

// ---- convenience wrappers (main thread only) ----
pub const Error = error{CoreAudio};

pub fn check(st: OSStatus, what: []const u8) Error!void {
    if (st != 0) {
        const u: u32 = @bitCast(st);
        const b = [4]u8{ @truncate(u >> 24), @truncate(u >> 16), @truncate(u >> 8), @truncate(u) };
        std.debug.print("CoreAudio error in {s}: {d} ('{s}')\n", .{ what, st, &b });
        return error.CoreAudio;
    }
}

pub fn get(comptime T: type, id: AudioObjectID, selector: u32, scope: u32) Error!T {
    var v: T = undefined;
    var size: u32 = @sizeOf(T);
    const addr = AudioObjectPropertyAddress{ .mSelector = selector, .mScope = scope };
    try check(AudioObjectGetPropertyData(id, &addr, 0, null, &size, @ptrCast(&v)), "get");
    return v;
}

pub fn set(comptime T: type, id: AudioObjectID, selector: u32, scope: u32, v: T) Error!void {
    const addr = AudioObjectPropertyAddress{ .mSelector = selector, .mScope = scope };
    try check(AudioObjectSetPropertyData(id, &addr, 0, null, @sizeOf(T), @ptrCast(&v)), "set");
}

/// `get` without the error print (optional properties).
pub fn quiet(comptime T: type, id: AudioObjectID, selector: u32, scope: u32) ?T {
    var v: T = undefined;
    var size: u32 = @sizeOf(T);
    const addr = AudioObjectPropertyAddress{ .mSelector = selector, .mScope = scope };
    if (AudioObjectGetPropertyData(id, &addr, 0, null, &size, @ptrCast(&v)) != 0) return null;
    return v;
}

/// Returns the CFString property as UTF-8 in `buf`.
pub fn getString(id: AudioObjectID, selector: u32, buf: []u8) Error![]const u8 {
    const s = try get(CFStringRef, id, selector, scope_global);
    defer CFRelease(s);
    if (CFStringGetCString(s, buf.ptr, @intCast(buf.len), kCFStringEncodingUTF8) == 0) return error.CoreAudio;
    return std.mem.sliceTo(buf, 0);
}

/// Sum of stream latencies for a scope (first stream; built-in devices have one per direction).
pub fn streamLatency(dev: AudioObjectID, scope: u32) u32 {
    var ids: [8]AudioObjectID = undefined;
    var size: u32 = @sizeOf(@TypeOf(ids));
    const addr = AudioObjectPropertyAddress{ .mSelector = prop.streams, .mScope = scope };
    if (AudioObjectGetPropertyData(dev, &addr, 0, null, &size, @ptrCast(&ids)) != 0) return 0;
    const n = size / @sizeOf(AudioObjectID);
    if (n == 0) return 0;
    return quiet(u32, ids[0], prop.latency, scope_global) orelse 0;
}

pub fn streamFormat(dev: AudioObjectID, scope: u32) ?AudioStreamBasicDescription {
    var ids: [8]AudioObjectID = undefined;
    var size: u32 = @sizeOf(@TypeOf(ids));
    const addr = AudioObjectPropertyAddress{ .mSelector = prop.streams, .mScope = scope };
    if (AudioObjectGetPropertyData(dev, &addr, 0, null, &size, @ptrCast(&ids)) != 0) return null;
    if (size == 0) return null;
    return get(AudioStreamBasicDescription, ids[0], prop.stream_virtual_format, scope_global) catch null;
}

/// Build a private aggregate device (input device + output device, output is clock master,
/// drift compensation on the input). This is how a DAW gets one IOProc with both directions on
/// Macs where the built-in mic and speakers are separate devices.
pub fn createAggregate(in_uid: [*:0]const u8, out_uid: [*:0]const u8) Error!AudioObjectID {
    const desc = CFDictionaryCreateMutable(null, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks).?;
    defer CFRelease(desc);
    const one: i32 = 1;
    const num_one = CFNumberCreate(null, kCFNumberSInt32Type, &one).?;
    defer CFRelease(num_one);

    const k_uid = cfstr("uid");
    const k_name = cfstr("name");
    const k_sub = cfstr("subdevices");
    const k_master = cfstr("master");
    const k_clock = cfstr("clock");
    const k_private = cfstr("private");
    const k_drift = cfstr("drift");
    // Per process: a private aggregate's UID is still unique system-wide, so a second 3DAW
    // (or a leftover from a crashed one) with a fixed UID made creation fail with 'nope'.
    var ub: [64:0]u8 = @splat(0);
    _ = std.fmt.bufPrint(&ub, "dev.3daw.engine.aggregate.{d}", .{std.c.getpid()}) catch {};
    const v_uid = cfstr(&ub);
    const v_name = cfstr("3DAW engine aggregate");
    const s_in = cfstr(in_uid);
    const s_out = cfstr(out_uid);
    defer for ([_]CFStringRef{ k_uid, k_name, k_sub, k_master, k_clock, k_private, k_drift, v_uid, v_name, s_in, s_out }) |o| CFRelease(o);

    const sub_in = CFDictionaryCreateMutable(null, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks).?;
    defer CFRelease(sub_in);
    CFDictionarySetValue(sub_in, k_uid, s_in);
    CFDictionarySetValue(sub_in, k_drift, num_one);
    const sub_out = CFDictionaryCreateMutable(null, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks).?;
    defer CFRelease(sub_out);
    CFDictionarySetValue(sub_out, k_uid, s_out);

    const list = CFArrayCreateMutable(null, 0, &kCFTypeArrayCallBacks).?;
    defer CFRelease(list);
    CFArrayAppendValue(list, sub_in);
    CFArrayAppendValue(list, sub_out);

    CFDictionarySetValue(desc, k_uid, v_uid);
    CFDictionarySetValue(desc, k_name, v_name);
    CFDictionarySetValue(desc, k_sub, list);
    CFDictionarySetValue(desc, k_master, s_out);
    CFDictionarySetValue(desc, k_clock, s_out);
    CFDictionarySetValue(desc, k_private, num_one);

    var id: AudioObjectID = 0;
    try check(AudioHardwareCreateAggregateDevice(desc, &id), "AudioHardwareCreateAggregateDevice");
    return id;
}

// ---- device list (Settings ▸ Audio) ----
pub const available_rates = fourcc("nsr#");

/// Channels a device offers in `scope` (input / output): the sum over its stream configuration.
pub fn channelCount(dev: AudioObjectID, scope: u32) u32 {
    const addr = AudioObjectPropertyAddress{ .mSelector = prop.stream_configuration, .mScope = scope };
    var size: u32 = 0;
    if (AudioObjectGetPropertyDataSize(dev, &addr, 0, null, &size) != 0 or size < @sizeOf(u32)) return 0;
    var buf: [1024]u8 align(8) = undefined;
    if (size > buf.len) return 0;
    if (AudioObjectGetPropertyData(dev, &addr, 0, null, &size, @ptrCast(&buf)) != 0) return 0;
    const abl: *const AudioBufferList = @ptrCast(&buf);
    var n: u32 = 0;
    for (abl.buffers()) |b| n += b.mNumberChannels;
    return n;
}

/// Every audio device on the system (ids); at most `out.len`.
pub fn deviceIds(out: []AudioObjectID) []AudioObjectID {
    const addr = AudioObjectPropertyAddress{ .mSelector = prop.devices, .mScope = scope_global };
    var size: u32 = @intCast(out.len * @sizeOf(AudioObjectID));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, null, &size, @ptrCast(out.ptr)) != 0) return out[0..0];
    return out[0 .. size / @sizeOf(AudioObjectID)];
}

/// Nominal rates a device supports (discrete values, or the ends of ranges).
pub fn sampleRates(dev: AudioObjectID, out: []f64) []f64 {
    var rs: [16]AudioValueRange = undefined;
    var size: u32 = @sizeOf(@TypeOf(rs));
    const addr = AudioObjectPropertyAddress{ .mSelector = available_rates, .mScope = scope_global };
    if (AudioObjectGetPropertyData(dev, &addr, 0, null, &size, @ptrCast(&rs)) != 0) return out[0..0];
    var n: usize = 0;
    const common = [_]f64{ 44_100, 48_000, 88_200, 96_000, 176_400, 192_000 };
    for (common) |c| for (rs[0 .. size / @sizeOf(AudioValueRange)]) |r| if (c >= r.mMinimum and c <= r.mMaximum and n < out.len) {
        out[n] = c;
        n += 1;
        break;
    };
    return out[0..n];
}

/// Latency the device adds in `scope`, frames: device latency + safety offset + stream latency
/// (the buffer itself is added by the caller).
pub fn scopeLatency(dev: AudioObjectID, scope: u32) u32 {
    return (quiet(u32, dev, prop.latency, scope) orelse 0) + (quiet(u32, dev, prop.safety_offset, scope) orelse 0) + streamLatency(dev, scope);
}

/// Device whose UID is `uid` (kAudioObjectUnknown when it is not connected).
pub fn deviceByUid(uid: []const u8) AudioObjectID {
    var ids: [64]AudioObjectID = undefined;
    for (deviceIds(&ids)) |d| {
        var b: [256]u8 = @splat(0);
        const u = getString(d, prop.device_uid, &b) catch continue;
        if (std.mem.eql(u8, u, uid)) return d;
    }
    return kAudioObjectUnknown;
}
