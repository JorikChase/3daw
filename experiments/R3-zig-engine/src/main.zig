//! R3 experiment driver: CoreAudio I/O through a private aggregate device, one IOProc,
//! RT-safe engine, measurements. All output is capped at -30 dBFS by the engine.
//!
//!   r3 info                                   devices, buffer range, reported latencies
//!   r3 run --mode sine|clip|thru|all [--buffer N] [--seconds S] [--load F] [--swap-ms M] [--wav P]
//!   r3 latency [--buffer N]                   acoustic loop: chirps out the speaker, back in the mic
//!   r3 offline [--seconds S] [--wav P]        offline render to out/offline.wav, speed factor
const std = @import("std");
const ca = @import("ca.zig");
const rt = @import("rt.zig");
const eng = @import("engine.zig");
const wav = @import("wav.zig");

test {
    _ = rt;
    _ = eng;
    _ = wav;
}

const Mode = enum { sine, clip, thru, all, latency };

const Opts = struct {
    mode: Mode = .all,
    buffer: u32 = 128,
    seconds: f64 = 10,
    load: f64 = 0,
    swap_ms: u32 = 0,
    wav_path: ?[]const u8 = null,
};

const print = std.debug.print;
const level_amp: f32 = 0.0158; // -36 dBFS for sine/clip; passthrough gain is -30 dB

// ------------------------------------------------------------------ realtime context

/// Everything the IOProc touches; allocated and sized before AudioDeviceStart.
const Rt = struct {
    engine: *eng.Engine,
    slot: rt.Slot(eng.Graph) = .{},
    graph: *eng.Graph,
    frames_done: u64 = 0,
    expected_out_time: f64 = -1,
    discontinuities: u64 = 0,
    callbacks: u64 = 0,
    sizes_seen_min: u32 = std.math.maxInt(u32),
    sizes_seen_max: u32 = 0,
    ticks_to_ns: f64,
    period_ns: f64,
    burn_ns: f64,
    max_cb_ns: f64 = 0,
    hist: [1000]u32 = @splat(0), // callback duration, 10 µs bins
    over_budget: u64 = 0,
    max_interval_ns: f64 = 0,
    last_host: u64 = 0,
    cap_out: []f32,
    cap_in: []f32,
    input_peak: f32 = 0,
    in_buf: [eng.max_block]f32 = @splat(0),
    l: [eng.max_block]f32 = @splat(0),
    r: [eng.max_block]f32 = @splat(0),
    overloads: std.atomic.Value(u64) = .init(0),
    io_offset: f64 = 0,
    cap_filled: u64 = 0,
    warm_max_ns: f64 = 0, // max callback time during the first 16 cycles (page faults, cold caches)
};

fn ioProc(
    _: ca.AudioObjectID,
    now: *const ca.AudioTimeStamp,
    in_data: *const ca.AudioBufferList,
    in_time: *const ca.AudioTimeStamp,
    out_data: *ca.AudioBufferList,
    out_time: *const ca.AudioTimeStamp,
    client: ?*anyopaque,
) callconv(.c) ca.OSStatus {
    const s: *Rt = @ptrCast(@alignCast(client.?));
    const t_start = ca.mach_absolute_time();
    const obufs = out_data.buffers();
    if (obufs.len == 0 or obufs[0].mData == null) return 0;
    const och = @max(obufs[0].mNumberChannels, 1);
    const n: u32 = obufs[0].mDataByteSize / (4 * och);
    if (n == 0 or n > eng.max_block) {
        for (obufs) |b| if (b.mData) |p| @memset(@as([*]u8, @ptrCast(p))[0..b.mDataByteSize], 0);
        return 0;
    }
    s.sizes_seen_min = @min(s.sizes_seen_min, n);
    s.sizes_seen_max = @max(s.sizes_seen_max, n);

    // xrun detector #2: the device's sample clock skipped (missed cycle).
    if (s.expected_out_time >= 0 and @abs(out_time.mSampleTime - s.expected_out_time) > 0.5) s.discontinuities += 1;
    s.expected_out_time = out_time.mSampleTime + @as(f64, @floatFromInt(n));
    if (s.last_host != 0) {
        const iv = @as(f64, @floatFromInt(now.mHostTime -% s.last_host)) * s.ticks_to_ns;
        s.max_interval_ns = @max(s.max_interval_ns, iv);
    }
    s.last_host = now.mHostTime;
    // HAL I/O offset: how far apart (in device samples) the input we read and the output we
    // write are, for the same cycle. Device/stream latencies come on top of this.
    s.io_offset = out_time.mSampleTime - in_time.mSampleTime;

    // Input: first stream, channel 0 (built-in mic is mono).
    var input: ?[]const f32 = null;
    const ibufs = in_data.buffers();
    if (ibufs.len > 0 and ibufs[0].mData != null) {
        const ich = @max(ibufs[0].mNumberChannels, 1);
        const p: [*]const f32 = @ptrCast(@alignCast(ibufs[0].mData.?));
        const in_n = @min(n, ibufs[0].mDataByteSize / (4 * ich));
        for (0..in_n) |i| {
            s.in_buf[i] = p[i * ich];
            s.input_peak = @max(s.input_peak, @abs(s.in_buf[i]));
        }
        @memset(s.in_buf[in_n..n], 0);
        input = s.in_buf[0..n];
    }

    // Lock-free graph update: pick up a pending graph, retire the old one to the control thread.
    s.graph = s.slot.acquire(s.graph);
    s.engine.process(s.graph, s.frames_done, n, input, s.l[0..n], s.r[0..n]);

    for (obufs) |b| {
        const p: [*]f32 = @ptrCast(@alignCast(b.mData orelse continue));
        const ch = @max(b.mNumberChannels, 1);
        for (0..n) |i| {
            for (0..ch) |c| p[i * ch + c] = if (c % 2 == 0) s.l[i] else s.r[i];
        }
    }

    if (s.frames_done + n <= s.cap_out.len) {
        @memcpy(s.cap_out[s.frames_done..][0..n], s.l[0..n]);
        @memcpy(s.cap_in[s.frames_done..][0..n], s.in_buf[0..n]);
        s.cap_filled = s.frames_done + n;
    }
    s.frames_done += n;
    s.callbacks += 1;

    // Synthetic DSP load: spin for a fraction of the buffer period (simulates plugin work).
    if (s.burn_ns > 0) {
        while (@as(f64, @floatFromInt(ca.mach_absolute_time() - t_start)) * s.ticks_to_ns < s.burn_ns) std.atomic.spinLoopHint();
    }
    const dur = @as(f64, @floatFromInt(ca.mach_absolute_time() - t_start)) * s.ticks_to_ns;
    if (s.callbacks <= 16) s.warm_max_ns = @max(s.warm_max_ns, dur) else s.max_cb_ns = @max(s.max_cb_ns, dur);
    s.hist[@min(s.hist.len - 1, @as(usize, @intFromFloat(dur / 10_000.0)))] += 1;
    if (dur > s.period_ns) s.over_budget += 1;
    return 0;
}

/// xrun detector #1: HAL reports the IOProc missed its deadline. Called on a HAL thread.
fn overloadListener(_: ca.AudioObjectID, _: u32, _: [*]const ca.AudioObjectPropertyAddress, client: ?*anyopaque) callconv(.c) ca.OSStatus {
    const s: *Rt = @ptrCast(@alignCast(client.?));
    _ = s.overloads.fetchAdd(1, .monotonic);
    return 0;
}

// ------------------------------------------------------------------ devices

const Devices = struct {
    in_dev: ca.AudioObjectID,
    out_dev: ca.AudioObjectID,
    in_name: [256]u8 = undefined,
    out_name: [256]u8 = undefined,
    in_uid: [256:0]u8 = @splat(0),
    out_uid: [256:0]u8 = @splat(0),
    in_name_len: usize = 0,
    out_name_len: usize = 0,

    fn get() !Devices {
        var d: Devices = .{
            .in_dev = try ca.get(ca.AudioObjectID, ca.kAudioObjectSystemObject, ca.prop.default_input, ca.scope_global),
            .out_dev = try ca.get(ca.AudioObjectID, ca.kAudioObjectSystemObject, ca.prop.default_output, ca.scope_global),
        };
        d.in_name_len = (try ca.getString(d.in_dev, ca.prop.name, &d.in_name)).len;
        d.out_name_len = (try ca.getString(d.out_dev, ca.prop.name, &d.out_name)).len;
        _ = try ca.getString(d.in_dev, ca.prop.device_uid, &d.in_uid);
        _ = try ca.getString(d.out_dev, ca.prop.device_uid, &d.out_uid);
        return d;
    }
};

const Reported = struct { in_frames: u32, out_frames: u32, detail: [160]u8, detail_len: usize };

/// Reported one-way latencies = device latency + stream latency + safety offset + buffer.
fn reportedLatency(in_dev: ca.AudioObjectID, out_dev: ca.AudioObjectID, buffer: u32) Reported {
    const il = ca.get(u32, in_dev, ca.prop.latency, ca.scope_input) catch 0;
    const isf = ca.get(u32, in_dev, ca.prop.safety_offset, ca.scope_input) catch 0;
    const isl = ca.streamLatency(in_dev, ca.scope_input);
    const ol = ca.get(u32, out_dev, ca.prop.latency, ca.scope_output) catch 0;
    const osf = ca.get(u32, out_dev, ca.prop.safety_offset, ca.scope_output) catch 0;
    const osl = ca.streamLatency(out_dev, ca.scope_output);
    var r: Reported = .{ .in_frames = il + isf + isl + buffer, .out_frames = ol + osf + osl + buffer, .detail = undefined, .detail_len = 0 };
    const s = std.fmt.bufPrint(&r.detail, "in: dev {d} + stream {d} + safety {d} + buf {d} | out: dev {d} + stream {d} + safety {d} + buf {d}", .{ il, isl, isf, buffer, ol, osl, osf, buffer }) catch "";
    r.detail_len = s.len;
    return r;
}

fn cmdInfo() !void {
    const d = try Devices.get();
    print("input : {s} (id {d}, uid {s})\n", .{ d.in_name[0..d.in_name_len], d.in_dev, std.mem.sliceTo(&d.in_uid, 0) });
    print("output: {s} (id {d}, uid {s})\n", .{ d.out_name[0..d.out_name_len], d.out_dev, std.mem.sliceTo(&d.out_uid, 0) });
    for ([_]struct { []const u8, ca.AudioObjectID, u32 }{ .{ "input", d.in_dev, ca.scope_input }, .{ "output", d.out_dev, ca.scope_output } }) |x| {
        const sr = try ca.get(f64, x[1], ca.prop.nominal_sample_rate, ca.scope_global);
        const range = try ca.get(ca.AudioValueRange, x[1], ca.prop.buffer_frame_size_range, ca.scope_global);
        const fsz = try ca.get(u32, x[1], ca.prop.buffer_frame_size, ca.scope_global);
        print("{s}: {d} Hz, buffer {d} (range {d}..{d})", .{ x[0], sr, fsz, range.mMinimum, range.mMaximum });
        if (ca.streamFormat(x[1], x[2])) |f| print(", stream fmt float={} nonint={} ch={d} bits={d}", .{ f.mFormatFlags & ca.kAudioFormatFlagIsFloat != 0, f.mFormatFlags & ca.kAudioFormatFlagIsNonInterleaved != 0, f.mChannelsPerFrame, f.mBitsPerChannel });
        print("\n", .{});
    }
    for ([_]u32{ 64, 128, 256 }) |b| {
        const r = reportedLatency(d.in_dev, d.out_dev, b);
        print("reported @{d}: in {d} + out {d} = {d} frames  ({s})\n", .{ b, r.in_frames, r.out_frames, r.in_frames + r.out_frames, r.detail[0..r.detail_len] });
    }
}

// ------------------------------------------------------------------ graph building

const Built = struct {
    cfgs: [eng.max_tracks]eng.TrackCfg = undefined,
    n: usize = 0,
    chirp_starts: [16]u64 = undefined,
    n_chirps: usize = 0,
    chirp: []f32 = &.{},
    fn slice(b: *const Built) []const eng.TrackCfg {
        return b.cfgs[0..b.n];
    }
};

fn makeChirp(gpa: std.mem.Allocator, sr: f64) ![]f32 {
    const len: usize = 2400; // 50 ms log sweep 500 Hz → 8 kHz, Hann window, -30 dBFS peak
    const c = try gpa.alloc(f32, len);
    const f0 = 500.0;
    const f1 = 8000.0;
    const dur = @as(f64, @floatFromInt(len)) / sr;
    const k = std.math.log(f64, std.math.e, f1 / f0);
    for (c, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / sr;
        const phase = 2.0 * std.math.pi * f0 * dur / k * (@exp(t / dur * k) - 1.0);
        const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(len - 1)));
        v.* = @floatCast(@sin(phase) * w * eng.safety_peak);
    }
    return c;
}

/// Default test clip if no --wav: a 1.5 s two-note pluck written to out/r3-clip.wav and read
/// back through the WAV loader (so the load path is exercised).
fn defaultClipBytes(gpa: std.mem.Allocator) ![]u8 {
    const sr = 44100; // deliberately ≠ device rate to exercise resampling
    const n = sr * 3 / 2;
    const x = try gpa.alloc(f32, n * 2);
    defer gpa.free(x);
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / sr;
        const env = @exp(-t * 3.0);
        const v: f32 = @floatCast(env * (0.5 * @sin(2 * std.math.pi * 330 * t) + 0.3 * @sin(2 * std.math.pi * 495 * t)));
        x[i * 2] = v;
        x[i * 2 + 1] = v;
    }
    return wav.encodeF32(gpa, x, 2, sr);
}

fn loadClip(gpa: std.mem.Allocator, io: std.Io, path: ?[]const u8, sr: f64) ![]f32 {
    const cwd = std.Io.Dir.cwd();
    const bytes = if (path) |p| try cwd.readFileAlloc(io, p, gpa, .limited(256 << 20)) else blk: {
        const b = try defaultClipBytes(gpa);
        try cwd.createDirPath(io, "out");
        try cwd.writeFile(io, .{ .sub_path = "out/r3-clip.wav", .data = b });
        break :blk b;
    };
    defer gpa.free(bytes);
    const c = try wav.parse(gpa, bytes);
    defer gpa.free(c.samples);
    print("clip: {s}, {d} Hz, {d} ch, {d} bit, {d} frames\n", .{ path orelse "out/r3-clip.wav (generated)", c.rate, c.src_channels, c.src_bits, c.samples.len });
    const out = try wav.resample(gpa, c.samples, c.rate, @intFromFloat(sr));
    wav.normalize(out, level_amp);
    return out;
}

fn build(gpa: std.mem.Allocator, io: std.Io, o: Opts, sr: f64) !Built {
    var b: Built = .{};
    switch (o.mode) {
        .latency => {
            b.chirp = try makeChirp(gpa, sr);
            const total: usize = @intFromFloat(o.seconds * sr);
            const train = try gpa.alloc(f32, total);
            @memset(train, 0);
            var t: u64 = @intFromFloat(0.3 * sr);
            while (t + b.chirp.len + @as(u64, @intFromFloat(0.3 * sr)) < total and b.n_chirps < b.chirp_starts.len) : (t += @intFromFloat(0.4 * sr)) {
                @memcpy(train[t..][0..b.chirp.len], b.chirp);
                b.chirp_starts[b.n_chirps] = t;
                b.n_chirps += 1;
            }
            b.cfgs[0] = .{ .source = .{ .clip = .{ .samples = train } } };
            b.n = 1;
        },
        else => {
            if (o.mode == .sine or o.mode == .all) {
                b.cfgs[b.n] = .{ .source = .{ .sine = .{ .freq = 440, .amp = level_amp } } };
                b.n += 1;
            }
            if (o.mode == .clip or o.mode == .all) {
                const clip = try loadClip(gpa, io, o.wav_path, sr);
                // a second "plugin" with 512 samples latency on the clip track exercises PDC
                b.cfgs[b.n] = .{ .source = .{ .clip = .{ .samples = clip, .start = @intFromFloat(0.25 * sr), .loop = true } }, .latency = 512 };
                b.n += 1;
            }
            if (o.mode == .thru or o.mode == .all) {
                b.cfgs[b.n] = .{ .source = .{ .input = .{ .gain = 0.0316 } } }; // -30 dB monitor gain
                b.n += 1;
            }
        },
    }
    return b;
}

/// Scripted automation: a gain ramp on track 0 every 250 ms. Same script for realtime and offline.
fn pushAutomation(e: *eng.Engine, sr: f64, seconds: f64) void {
    var t: u64 = @intFromFloat(0.1 * sr);
    var up = false;
    const end: u64 = @intFromFloat(seconds * sr);
    while (t < end) : (t += @intFromFloat(0.25 * sr)) {
        if (!e.events.push(.{ .time = t, .param = 0, .value = if (up) 1.0 else 0.4, .ramp = 480 })) break;
        up = !up;
    }
}

// ------------------------------------------------------------------ run

fn cmdRun(gpa: std.mem.Allocator, io: std.Io, o: Opts) !void {
    const d = try Devices.get();
    var tb: ca.mach_timebase_info_data_t = undefined;
    _ = ca.mach_timebase_info(&tb);

    const agg = try ca.createAggregate(&d.in_uid, &d.out_uid);
    defer _ = ca.AudioHardwareDestroyAggregateDevice(agg);
    // aggregate needs a moment to publish its streams
    try io.sleep(.fromMilliseconds(200), .awake);

    const sr = try ca.get(f64, agg, ca.prop.nominal_sample_rate, ca.scope_global);
    try ca.set(u32, agg, ca.prop.buffer_frame_size, ca.scope_global, o.buffer);
    const buf = try ca.get(u32, agg, ca.prop.buffer_frame_size, ca.scope_global);
    const rep = reportedLatency(d.in_dev, d.out_dev, buf);
    const rep_agg = reportedLatency(agg, agg, buf);

    var b = try build(gpa, io, o, sr);
    const engine = try eng.Engine.create(gpa);
    defer gpa.destroy(engine);
    const g0 = try gpa.create(eng.Graph);
    g0.* = eng.Graph.compile(b.slice(), sr, 0);
    if (o.mode != .latency) pushAutomation(engine, sr, o.seconds);

    const frames: usize = @intFromFloat(o.seconds * sr);
    const s = try gpa.create(Rt);
    defer gpa.destroy(s);
    const period_ns = @as(f64, @floatFromInt(buf)) / sr * 1e9;
    s.* = .{
        .engine = engine,
        .graph = g0,
        .ticks_to_ns = @as(f64, @floatFromInt(tb.numer)) / @as(f64, @floatFromInt(tb.denom)),
        .period_ns = period_ns,
        .burn_ns = o.load * period_ns,
        .cap_out = try gpa.alloc(f32, frames),
        .cap_in = try gpa.alloc(f32, frames),
    };
    @memset(s.cap_out, 0);
    @memset(s.cap_in, 0);

    print("run mode={s} buffer={d} (asked {d}) sr={d} seconds={d} load={d:.2} swap_ms={d} tracks={d} pdc={d}\n", .{ @tagName(o.mode), buf, o.buffer, sr, o.seconds, o.load, o.swap_ms, g0.n, g0.total_latency });

    var proc_id: ca.AudioDeviceIOProcID = null;
    try ca.check(ca.AudioDeviceCreateIOProcID(agg, ioProc, s, &proc_id), "CreateIOProcID");
    defer _ = ca.AudioDeviceDestroyIOProcID(agg, proc_id);
    const over_addr = ca.AudioObjectPropertyAddress{ .mSelector = ca.prop.processor_overload, .mScope = ca.scope_global };
    try ca.check(ca.AudioObjectAddPropertyListener(agg, &over_addr, overloadListener, s), "AddPropertyListener");
    defer _ = ca.AudioObjectRemovePropertyListener(agg, &over_addr, overloadListener, s);

    // ---- realtime section: the control thread only publishes graphs and frees retired ones.
    try ca.check(ca.AudioDeviceStart(agg, proc_id), "AudioDeviceStart");
    var published: u64 = 0;
    var freed: u64 = 0;
    const tick_ms: u32 = if (o.swap_ms > 0) o.swap_ms else 50;
    var elapsed_ms: f64 = 0;
    while (elapsed_ms < o.seconds * 1000 + 300) : (elapsed_ms += @floatFromInt(tick_ms)) {
        try io.sleep(.fromMilliseconds(tick_ms), .awake);
        if (o.swap_ms > 0) {
            const g = try gpa.create(eng.Graph); // allocation happens here, never on the audio thread
            published += 1;
            g.* = eng.Graph.compile(b.slice(), sr, published);
            if (s.slot.publish(g)) |stale| {
                gpa.destroy(stale);
                freed += 1;
            }
        }
        while (s.slot.drainRetired()) |old| {
            gpa.destroy(old);
            freed += 1;
        }
    }
    try ca.check(ca.AudioDeviceStop(agg, proc_id), "AudioDeviceStop");
    // ---- device stopped: the IOProc no longer runs, stats are safe to read.

    while (s.slot.drainRetired()) |old| gpa.destroy(old);
    if (s.slot.pending.swap(null, .acq_rel)) |p| gpa.destroy(p);

    var p99_ns: f64 = 0;
    var cum: u64 = 0;
    for (s.hist, 0..) |h, i| {
        cum += h;
        if (cum * 100 >= s.callbacks * 99) {
            p99_ns = @as(f64, @floatFromInt(i + 1)) * 10_000;
            break;
        }
    }
    const overloads = s.overloads.load(.monotonic);
    print("callbacks={d} frames={d} block={d}..{d} overloads(HAL)={d} discontinuities={d} over_budget={d} late_events={d} clamped={d}\n", .{ s.callbacks, s.frames_done, s.sizes_seen_min, s.sizes_seen_max, overloads, s.discontinuities, s.over_budget, engine.late_events, engine.clamped });
    print("callback: warm-up max {d:.1} us; steady max {d:.1} us, p99 <= {d:.0} us, period {d:.1} us; max interval {d:.1} us\n", .{ s.warm_max_ns / 1000, s.max_cb_ns / 1000, p99_ns / 1000, period_ns / 1000, s.max_interval_ns / 1000 });
    print("graph swaps: published={d} taken by audio={d}; input peak {d:.1} dBFS\n", .{ published, s.slot.swaps.load(.monotonic), 20 * std.math.log10(@max(s.input_peak, 1e-9)) });
    print("reported RTL (subdevices) {d} frames = {d:.2} ms  [{s}]\n", .{ rep.in_frames + rep.out_frames, @as(f64, @floatFromInt(rep.in_frames + rep.out_frames)) / sr * 1000, rep.detail[0..rep.detail_len] });
    print("reported RTL (aggregate)  {d} frames = {d:.2} ms  [{s}]\n", .{ rep_agg.in_frames + rep_agg.out_frames, @as(f64, @floatFromInt(rep_agg.in_frames + rep_agg.out_frames)) / sr * 1000, rep_agg.detail[0..rep_agg.detail_len] });

    const dev_lat = (ca.get(u32, d.in_dev, ca.prop.latency, ca.scope_input) catch 0) + ca.streamLatency(d.in_dev, ca.scope_input) +
        (ca.get(u32, d.out_dev, ca.prop.latency, ca.scope_output) catch 0) + ca.streamLatency(d.out_dev, ca.scope_output);
    const predicted: f64 = s.io_offset + @as(f64, @floatFromInt(dev_lat));
    print("HAL I/O offset (out time - in time) = {d} frames; + device/stream latencies {d} = predicted RTL {d} frames = {d:.2} ms\n", .{ s.io_offset, dev_lat, predicted, predicted / sr * 1000 });

    var rtl_frames: i64 = -1;
    var confidence: f64 = 0;
    if (o.mode == .latency) {
        const res = measureLoop(s.cap_in, b.chirp, b.chirp_starts[0..b.n_chirps], @intFromFloat(0.25 * sr));
        rtl_frames = res.median;
        confidence = res.min_snr;
        print("measured loop lags:", .{});
        for (res.lags[0..b.n_chirps]) |l| print(" {d}", .{l});
        print("\nmeasured RTL median {d} frames = {d:.2} ms (peak/rms min {d:.1})\n", .{ res.median, @as(f64, @floatFromInt(res.median)) / sr * 1000, res.min_snr });
        if (s.input_peak < 1e-6) print("WARNING: input is silent — microphone permission not granted to this process?\n", .{});
    }

    var bit_exact: []const u8 = "n/a";
    if (o.mode == .sine or o.mode == .clip) {
        // Offline render of the same graph + same automation script, one big block size.
        const e2 = try eng.Engine.create(gpa);
        defer gpa.destroy(e2);
        pushAutomation(e2, sr, o.seconds);
        const n_cmp = s.cap_filled;
        const off = try gpa.alloc(f32, n_cmp * 2);
        defer gpa.free(off);
        eng.renderOffline(e2, g0copy(&b, sr), n_cmp, 4096, off);
        var max_diff: f32 = 0;
        for (0..n_cmp) |i| max_diff = @max(max_diff, @abs(off[i * 2] - s.cap_out[i]));
        bit_exact = if (max_diff == 0) "yes" else "NO";
        print("realtime capture vs offline render ({d} frames): bit_exact={s} max_diff={e}\n", .{ n_cmp, bit_exact, max_diff });
    }

    print("RESULT mode={s} buf={d} load={d:.2} swaps={d} callbacks={d} overloads={d} discont={d} over_budget={d} warm_us={d:.1} max_cb_us={d:.1} p99_us={d:.0} period_us={d:.1} rep_rtl={d} io_off={d} pred_rtl={d} meas_rtl={d} snr={d:.1} bit_exact={s}\n", .{
        @tagName(o.mode),                                        buf,                           o.load,          s.slot.swaps.load(.monotonic), s.callbacks,
        overloads,                                               s.discontinuities,             s.over_budget,   s.warm_max_ns / 1000, s.max_cb_ns / 1000,            p99_ns / 1000,
        period_ns / 1000, rep.in_frames + rep.out_frames, s.io_offset, predicted, rtl_frames, confidence, bit_exact,
    });
}

var g_copy: eng.Graph = undefined;
fn g0copy(b: *const Built, sr: f64) *const eng.Graph {
    g_copy = eng.Graph.compile(b.slice(), sr, 0);
    return &g_copy;
}

const LoopResult = struct { lags: [16]i64, median: i64, min_snr: f64 };

/// Matched filter: correlate the recorded input against the chirp around each emission.
fn measureLoop(rec: []const f32, chirp: []const f32, starts: []const u64, max_lag: usize) LoopResult {
    var r: LoopResult = .{ .lags = @splat(-1), .median = -1, .min_snr = 1e9 };
    for (starts, 0..) |st, k| {
        var best: f64 = 0;
        var best_lag: usize = 0;
        var sum_sq: f64 = 0;
        var cnt: f64 = 0;
        var lag: usize = 0;
        while (lag < max_lag) : (lag += 1) {
            const base = st + lag;
            if (base + chirp.len > rec.len) break;
            var acc: f64 = 0;
            for (chirp, 0..) |c, j| acc += @as(f64, c) * @as(f64, rec[base + j]);
            const a = @abs(acc);
            sum_sq += a * a;
            cnt += 1;
            if (a > best) {
                best = a;
                best_lag = lag;
            }
        }
        r.lags[k] = @intCast(best_lag);
        const rms = @sqrt(sum_sq / @max(cnt, 1));
        r.min_snr = @min(r.min_snr, best / @max(rms, 1e-30));
    }
    var sorted: [16]i64 = r.lags;
    std.mem.sort(i64, sorted[0..starts.len], {}, std.sort.asc(i64));
    if (starts.len > 0) r.median = sorted[starts.len / 2];
    return r;
}

// ------------------------------------------------------------------ offline

fn cmdOffline(gpa: std.mem.Allocator, io: std.Io, o: Opts) !void {
    const sr: f64 = 48000;
    var oo = o;
    oo.mode = .all;
    var b = try build(gpa, io, oo, sr);
    b.n -= 1; // drop the input track: offline has no live input
    const g = eng.Graph.compile(b.slice(), sr, 0);
    const e = try eng.Engine.create(gpa);
    defer gpa.destroy(e);
    pushAutomation(e, sr, o.seconds);
    const frames: u64 = @intFromFloat(o.seconds * sr);
    const out = try gpa.alloc(f32, frames * 2);
    defer gpa.free(out);
    var tb: ca.mach_timebase_info_data_t = undefined;
    _ = ca.mach_timebase_info(&tb);
    const t0 = ca.mach_absolute_time();
    eng.renderOffline(e, &g, frames, 4096, out);
    const ns = @as(f64, @floatFromInt(ca.mach_absolute_time() - t0)) * @as(f64, @floatFromInt(tb.numer)) / @as(f64, @floatFromInt(tb.denom));
    const bytes = try wav.encodeF32(gpa, out, 2, @intFromFloat(sr));
    defer gpa.free(bytes);
    try std.Io.Dir.cwd().createDirPath(io, "out");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "out/offline.wav", .data = bytes });
    const speed = o.seconds / (ns / 1e9);
    print("offline: {d} s of audio ({d} tracks, PDC {d}) rendered in {d:.1} ms = {d:.0}x realtime -> out/offline.wav\n", .{ o.seconds, g.n, g.total_latency, ns / 1e6, speed });
    print("RESULT offline seconds={d} render_ms={d:.1} speed={d:.0}x\n", .{ o.seconds, ns / 1e6, speed });
}

// ------------------------------------------------------------------ main

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator; // libc malloc: fine for the control thread
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        print("usage: r3 info | run [--mode sine|clip|thru|all] [--buffer N] [--seconds S] [--load F] [--swap-ms M] [--wav P] | latency [--buffer N] | offline [--seconds S] [--wav P]\n", .{});
        return;
    }
    var o: Opts = .{};
    var i: usize = 2;
    while (i + 1 < args.len) : (i += 2) {
        const k = args[i];
        const v = args[i + 1];
        if (std.mem.eql(u8, k, "--mode")) o.mode = std.meta.stringToEnum(Mode, v) orelse return error.BadMode
        else if (std.mem.eql(u8, k, "--buffer")) o.buffer = try std.fmt.parseInt(u32, v, 10)
        else if (std.mem.eql(u8, k, "--seconds")) o.seconds = try std.fmt.parseFloat(f64, v)
        else if (std.mem.eql(u8, k, "--load")) o.load = try std.fmt.parseFloat(f64, v)
        else if (std.mem.eql(u8, k, "--swap-ms")) o.swap_ms = try std.fmt.parseInt(u32, v, 10)
        else if (std.mem.eql(u8, k, "--wav")) o.wav_path = v
        else return error.UnknownOption;
    }
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "info")) return cmdInfo();
    if (std.mem.eql(u8, cmd, "run")) return cmdRun(gpa, io, o);
    if (std.mem.eql(u8, cmd, "latency")) {
        o.mode = .latency;
        if (o.seconds == 10) o.seconds = 3;
        return cmdRun(gpa, io, o);
    }
    if (std.mem.eql(u8, cmd, "offline")) return cmdOffline(gpa, io, o);
    return error.UnknownCommand;
}
