//! M5 FX: CPU per instance (informative). Debug numbers are not representative; for real ones:
//!   zig test src/dsp/root.zig -OReleaseFast --test-filter "M5 CPU" (with the `core` module), or
//!   zig build test-dsp -Doptimize=ReleaseFast
const std = @import("std");
const dyn = @import("dyn.zig");
const delay = @import("delay.zig");
const sat = @import("sat.zig");
const xover = @import("xover.zig");
const testing = std.testing;
const gpa = testing.allocator;
const Io = std.Io;

test "M5 CPU per instance (informative)" {
    const fs = 48_000.0;
    const secs = 4;
    const n = 512;
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    const Bench = struct {
        fn report(name: []const u8, ns: u64) void {
            const per_s = @as(f64, @floatFromInt(ns)) / 1e9 / secs;
            std.debug.print("[m5 cpu] {s}: {d:.2} % of one core per instance (stereo, 48 kHz)\n", .{ name, per_s * 100 });
        }
    };
    var c = try dyn.Comp.init(gpa, fs, true);
    defer c.deinit(gpa);
    var d = try delay.Delay.init(gpa, fs);
    defer d.deinit(gpa);
    var sa = sat.Saturator.init(fs);
    var lim = try dyn.Limiter.init(gpa, fs);
    defer lim.deinit(gpa);
    var mb = xover.Multiband.init(fs);
    const names = [_][]const u8{ "Compressor (rms, 5 ms lookahead)", "Delay (ping-pong)", "Saturator (4x)", "Limiter", "Multiband (3 bands)" };
    for (names, 0..) |name, which| {
        const t0 = Io.Clock.awake.now(testing.io);
        var blk: usize = 0;
        while (blk < secs * 48_000 / n) : (blk += 1) {
            for (&l, &r, 0..) |*a, *b, i| {
                a.* = @floatCast(0.5 * @sin(@as(f64, @floatFromInt(blk * n + i)) * 0.05));
                b.* = a.*;
            }
            switch (which) {
                0 => c.process(&.{ .detector = .rms, .lookahead_ms = 5 }, &l, &r, null),
                1 => d.process(&.{ .pingpong = true }, &l, &r),
                2 => sa.process(&.{}, &l, &r),
                3 => lim.process(&.{ .input_db = 6 }, &l, &r),
                else => mb.process(&.{}, &l, &r),
            }
        }
        const ns: u64 = @intCast(t0.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds);
        Bench.report(name, ns);
    }
}
