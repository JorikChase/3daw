//! Frame pacing without CVDisplayLink (Linux / Windows): a monotonic-clock timer at the target
//! rate; present mode FIFO paces further. Same API as vsync.zig (the macOS reference).
const std = @import("std");
const core = @import("core");

pub const Vsync = struct {
    period_ns: u64,
    next: u64,
    divider: u32 = 1,

    pub fn start(display_hz: f64, target_hz: f64) Vsync {
        const hz = if (target_hz > 0) target_hz else if (display_hz > 0) display_hz else 60;
        const p: u64 = @intFromFloat(1e9 / hz);
        return .{ .period_ns = p, .next = core.rt.clockNs(8) + p };
    }

    pub fn wait(self: *Vsync) void {
        const now = core.rt.clockNs(8);
        if (now < self.next) {
            const d = self.next - now;
            var ts: std.c.timespec = .{ .sec = @intCast(d / std.time.ns_per_s), .nsec = @intCast(d % std.time.ns_per_s) };
            _ = std.c.nanosleep(&ts, null);
            self.next += self.period_ns;
        } else self.next = now + self.period_ns; // fell behind: don't queue up
    }

    pub fn refreshPeriod(self: *const Vsync) f64 {
        return @as(f64, @floatFromInt(self.period_ns)) / 1e9;
    }
    pub fn stop(_: *Vsync) void {}
};
