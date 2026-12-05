// Calls Audacity's compressor and StaffPad time/pitch through the C ABI in au3shim.h.
const std = @import("std");
const c = @cImport(@cInclude("au3shim.h"));

extern "c" fn clock_gettime_nsec_np(clock_id: c_uint) u64;
fn now() u64 {
    return clock_gettime_nsec_np(4); // CLOCK_MONOTONIC_RAW on macOS
}

const sr: c_int = 48000;
const block: c_int = 512;

fn sine(buf: []f32, freq: f32, amp: f32) void {
    for (buf, 0..) |*s, i| s.* = amp * @sin(2.0 * std.math.pi * freq * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(sr)));
}
fn peakDb(buf: []const f32) f32 {
    var p: f32 = 0;
    for (buf) |s| p = @max(p, @abs(s));
    return 20.0 * std.math.log10(p);
}
/// Frequency estimate from positive-going zero crossings.
fn zcFreq(buf: []const f32) f32 {
    var n: usize = 0;
    var first: usize = 0;
    var last: usize = 0;
    for (1..buf.len) |i| if (buf[i - 1] < 0 and buf[i] >= 0) {
        if (n == 0) first = i;
        last = i;
        n += 1;
    };
    return @as(f32, @floatFromInt(n - 1)) * @as(f32, @floatFromInt(sr)) / @as(f32, @floatFromInt(last - first));
}

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    const secs = 10;
    const n: usize = @intCast(sr * secs);

    // ---- 1. Compressor: 10 s stereo 440 Hz at -1 dBFS, threshold -20 dB, ratio 4:1 ----
    const inL = try gpa.alloc(f32, n);
    const inR = try gpa.alloc(f32, n);
    const outL = try gpa.alloc(f32, n);
    const outR = try gpa.alloc(f32, n);
    sine(inL, 440, 0.891);
    sine(inR, 440, 0.891);
    const p = c.au3_compressor_params{ .threshold_db = -20, .makeup_db = 0, .knee_db = 0, .ratio = 4, .lookahead_ms = 1, .attack_ms = 5, .release_ms = 50 };
    const comp = c.au3_compressor_create(sr, 2, block, &p) orelse return error.CreateFailed;
    defer c.au3_compressor_destroy(comp);
    var t0 = now();
    var i: usize = 0;
    while (i < n) : (i += @intCast(block)) {
        const len: usize = @min(@as(usize, @intCast(block)), n - i);
        const ins = [2][*c]const f32{ inL[i..].ptr, inR[i..].ptr };
        const outs = [2][*c]f32{ outL[i..].ptr, outR[i..].ptr };
        if (c.au3_compressor_process(comp, &ins, &outs, @intCast(len)) != 0) return error.ProcessFailed;
    }
    var dt = now() - t0;
    const expect = -20.0 + (-1.0 + 20.0) / 4.0;
    std.debug.print("compressor: in peak {d:.2} dBFS -> out peak (last 1 s) {d:.2} dBFS (static curve predicts {d:.2}); " ++
        "{d:.1} ms for {d} s stereo = {d:.0}x realtime\n", .{ peakDb(inL), peakDb(outL[n - @as(usize, @intCast(sr)) ..]), expect, @as(f64, @floatFromInt(dt)) / 1e6, secs, @as(f64, secs) * 1e9 / @as(f64, @floatFromInt(dt)) });

    // ---- 2. StaffPad time stretch x2 and pitch shift x2 (one octave) ----
    for ([_][2]f64{ .{ 2.0, 1.0 }, .{ 1.0, 2.0 } }) |cfg| {
        const tp = c.au3_timepitch_create(sr, 1, block) orelse return error.CreateFailed;
        defer c.au3_timepitch_destroy(tp);
        c.au3_timepitch_set(tp, cfg[0], cfg[1]);
        const want: usize = @intFromFloat(@as(f64, @floatFromInt(n)) * cfg[0]);
        const out = try gpa.alloc(f32, want);
        defer gpa.free(out);
        var fed: usize = 0;
        var got: usize = 0;
        const zeros = try gpa.alloc(f32, @intCast(block));
        defer gpa.free(zeros);
        @memset(zeros, 0);
        t0 = now();
        while (got < want) {
            const avail: usize = @intCast(c.au3_timepitch_available(tp));
            if (avail > 0) {
                const k = @min(avail, want - got);
                const o = [1][*c]f32{out[got..].ptr};
                _ = c.au3_timepitch_retrieve(tp, &o, @intCast(k));
                got += k;
                continue;
            }
            const hop: usize = @intCast(@max(1, c.au3_timepitch_samples_to_next_hop(tp)));
            const k = @min(hop, @as(usize, @intCast(block)));
            const src: [*c]const f32 = if (fed + k <= n) inL[fed..].ptr else zeros.ptr; // pad with silence at the end
            const in = [1][*c]const f32{src};
            _ = c.au3_timepitch_feed(tp, &in, @intCast(k));
            fed += k;
        }
        dt = now() - t0;
        const lat: usize = @intCast(c.au3_timepitch_latency(tp));
        const mid = out[want / 4 .. want / 4 + @as(usize, @intCast(sr))];
        std.debug.print("timepitch stretch={d} pitch={d}: in {d} -> out {d} samples, freq {d:.1} Hz (from 440), " ++
            "latency {d} smp, {d:.1} ms = {d:.0}x realtime\n", .{ cfg[0], cfg[1], n, got, zcFreq(mid), lat, @as(f64, @floatFromInt(dt)) / 1e6, @as(f64, @floatFromInt(want)) / @as(f64, @floatFromInt(sr)) * 1e9 / @as(f64, @floatFromInt(dt)) });
    }
}
