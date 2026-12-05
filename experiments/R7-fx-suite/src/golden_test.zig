//! Offline golden-audio tests: read fixtures/input.wav, render through the Zig DSP in
//! 512-frame blocks (like the engine would), compare with goldens produced by the
//! independent Python reference (ref/reference.py). Rendered output is written to
//! zig-out/render/ for listening.
const std = @import("std");
const fx = @import("fx");
const opts = @import("build_options");
const Point = fx.curve.Point;

const block = 512;
/// -120 dBFS peak: float32 output rounding of two f64 implementations differs ~1e-7.
const tolerance = 1e-6;

fn load(name: []const u8) !fx.wav.Wav {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, opts.fixtures_dir, .{});
    defer dir.close(io);
    const bytes = try dir.readFileAlloc(io, name, gpa, .limited(64 << 20));
    defer gpa.free(bytes);
    return fx.wav.parse(gpa, bytes);
}

fn save(name: []const u8, chans: []const []const f32) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, opts.render_dir) catch {};
    var dir = try cwd.openDir(io, opts.render_dir, .{});
    defer dir.close(io);
    const bytes = try fx.wav.encode(gpa, 48000, chans);
    defer gpa.free(bytes);
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
}

const Diff = struct { peak: f64, rms_db: f64 };

fn diff(a: []const []const f32, b: []const []const f32) Diff {
    var peak: f64 = 0;
    var sum: f64 = 0;
    var n: f64 = 0;
    for (a, b) |ca, cb| for (ca, cb) |x, y| {
        const d: f64 = @as(f64, x) - y;
        peak = @max(peak, @abs(d));
        sum += d * d;
        n += 1;
    };
    return .{ .peak = peak, .rms_db = 10 * std.math.log10(sum / n + 1e-300) };
}

fn dupe(w: fx.wav.Wav) ![2][]f32 {
    const gpa = std.testing.allocator;
    return .{ try gpa.dupe(f32, w.channels[0]), try gpa.dupe(f32, w.channels[1]) };
}

pub const eq_preset = [_]fx.eq.Band{
    .{ .type = .low_cut, .freq = 30, .slope_db = 24 },
    .{ .type = .bell, .freq = 250, .gain_db = -4, .q = 1.2 },
    .{ .type = .bell, .freq = 3000, .gain_db = 5, .q = 0.8, .place = .mid },
    .{ .type = .high_shelf, .freq = 10000, .gain_db = 3, .q = 0.707, .place = .side },
    .{ .type = .notch, .freq = 1000, .q = 8, .place = .left },
    .{ .type = .low_shelf, .freq = 120, .gain_db = 2.5, .q = 0.6, .place = .right },
    .{ .type = .high_cut, .freq = 18000, .slope_db = 6 },
};

fn renderEq(input: fx.wav.Wav, preset: []const fx.eq.Band) ![2][]f32 {
    var out = try dupe(input);
    var eq = fx.eq.Eq.init(@floatFromInt(input.sample_rate));
    for (preset, 0..) |b, i| eq.setBand(i, b);
    var i: usize = 0;
    while (i < out[0].len) : (i += block) {
        const e = @min(i + block, out[0].len);
        eq.process(out[0][i..e], out[1][i..e]);
    }
    return out;
}

test "EQ golden: zig render == python reference within -120 dBFS" {
    const gpa = std.testing.allocator;
    var input = try load("input.wav");
    defer input.deinit(gpa);
    var golden = try load("eq_golden.wav");
    defer golden.deinit(gpa);

    const out = try renderEq(input, &eq_preset);
    defer for (out) |c| gpa.free(c);
    try save("eq_render.wav", &out);

    const d = diff(&out, golden.channels);
    const moved = diff(input.channels, golden.channels);
    std.debug.print("\n[EQ]     peak diff {e:.3} ({d:.1} dBFS), rms {d:.1} dB; golden vs dry peak {d:.3}\n", .{ d.peak, 20 * std.math.log10(d.peak + 1e-300), d.rms_db, moved.peak });
    try std.testing.expect(moved.peak > 0.05); // the preset really changes the audio
    try std.testing.expect(d.peak < tolerance);
}

test "EQ golden catches a 1% frequency error (negative control)" {
    const gpa = std.testing.allocator;
    var input = try load("input.wav");
    defer input.deinit(gpa);
    var golden = try load("eq_golden.wav");
    defer golden.deinit(gpa);
    var wrong = eq_preset;
    wrong[2].freq *= 1.01;
    const out = try renderEq(input, &wrong);
    defer for (out) |c| gpa.free(c);
    const d = diff(&out, golden.channels);
    std.debug.print("[EQ-neg] 1% detune peak diff {e:.3} (must exceed {e})\n", .{ d.peak, tolerance });
    try std.testing.expect(d.peak > tolerance * 100);
}

const vol_pts = [_]Point{ .{ .x = 0, .y = 1, .tension = -0.8 }, .{ .x = 0.5, .y = 0.1, .tension = 0.5 }, .{ .x = 0.75, .y = 0.6 } };
const pan_pts = [_]Point{ .{ .x = 0, .y = 0.5 }, .{ .x = 1, .y = 0, .tension = 0.3 }, .{ .x = 2, .y = 0.5 }, .{ .x = 3, .y = 1, .tension = -0.3 } };
const time_pts = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = 0.25 }, .{ .x = 0.75, .y = 0.25 } };

test "Shaper golden: volume + pan + time-remap at 120 BPM" {
    const gpa = std.testing.allocator;
    var input = try load("input.wav");
    defer input.deinit(gpa);
    var golden = try load("shaper_golden.wav");
    defer golden.deinit(gpa);

    var sh = try fx.shaper.Shaper.init(gpa, 48000, 120, 1);
    defer sh.deinit(gpa);
    sh.volume = .{ .points = &vol_pts, .length = 1 };
    sh.pan = .{ .points = &pan_pts, .length = 4 };
    sh.time = .{ .points = &time_pts, .length = 1 };
    sh.time_window_beats = 1;

    var out = try dupe(input);
    defer for (out) |c| gpa.free(c);
    var i: usize = 0;
    while (i < out[0].len) : (i += block) {
        const e = @min(i + block, out[0].len);
        sh.process(out[0][i..e], out[1][i..e], i);
    }
    try save("shaper_render.wav", &out);
    const d = diff(&out, golden.channels);
    std.debug.print("[Shaper] peak diff {e:.3} ({d:.1} dBFS), rms {d:.1} dB\n", .{ d.peak, 20 * std.math.log10(d.peak + 1e-300), d.rms_db });
    try std.testing.expect(d.peak < tolerance);
}

test "EQ throughput (informative)" {
    const gpa = std.testing.allocator;
    const n = block * 1000; // ~10.7 s at 48 kHz
    const l = try gpa.alloc(f32, n);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, n);
    defer gpa.free(r);
    for (l, r, 0..) |*a, *b, k| {
        a.* = @floatCast(@sin(@as(f64, @floatFromInt(k)) * 0.01));
        b.* = a.*;
    }
    var eq = fx.eq.Eq.init(48000);
    for (eq_preset, 0..) |b, k| eq.setBand(k, b);
    const io = std.testing.io;
    const t0 = std.Io.Clock.awake.now(io);
    var i: usize = 0;
    while (i < n) : (i += block) eq.process(l[i .. i + block], r[i .. i + block]);
    const ns: f64 = @floatFromInt(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    std.debug.print("[EQ-perf] 7 bands (12 sections) stereo: 10.67 s audio in {d:.2} ms = {d:.0}x realtime\n", .{ ns / 1e6, (@as(f64, n) / 48000.0) * 1e9 / ns });
}
