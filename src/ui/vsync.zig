//! Vsync source for the frame loop. CVDisplayLink fires on its own thread every display refresh
//! and signals a dispatch semaphore; the main thread waits `divider` refreshes per frame
//! (120 Hz panel: divider 1 → 120 fps, 2 → 60 fps), pumps Cocoa events, renders, presents (FIFO).
//! CADisplayLink (macOS 14+) is the modern API, but it never fired for this CLI-launched,
//! non-bundled process — see report §2.
const std = @import("std");

extern fn CVDisplayLinkCreateWithActiveCGDisplays(out: *?*anyopaque) i32;
extern fn CVDisplayLinkSetOutputCallback(l: ?*anyopaque, cb: *const fn (?*anyopaque, ?*const anyopaque, ?*const anyopaque, u64, *u64, ?*anyopaque) callconv(.c) i32, ud: ?*anyopaque) i32;
extern fn CVDisplayLinkStart(l: ?*anyopaque) i32;
extern fn CVDisplayLinkStop(l: ?*anyopaque) i32;
extern fn CVDisplayLinkGetActualOutputVideoRefreshPeriod(l: ?*anyopaque) f64;
extern fn dispatch_semaphore_create(value: isize) ?*anyopaque;
extern fn dispatch_semaphore_signal(s: ?*anyopaque) isize;
extern fn dispatch_semaphore_wait(s: ?*anyopaque, timeout: u64) isize;
extern fn dispatch_time(when: u64, delta: i64) u64;

var sem: ?*anyopaque = null;
pub var ticks = std.atomic.Value(u64).init(0);

fn cb(_: ?*anyopaque, _: ?*const anyopaque, _: ?*const anyopaque, _: u64, _: *u64, _: ?*anyopaque) callconv(.c) i32 {
    _ = ticks.fetchAdd(1, .monotonic);
    _ = dispatch_semaphore_signal(sem);
    return 0;
}

pub const Vsync = struct {
    link: ?*anyopaque,
    divider: u32,
    period_s: f64,

    pub fn start(display_hz: f64, target_hz: f64) Vsync {
        sem = dispatch_semaphore_create(0);
        var l: ?*anyopaque = null;
        _ = CVDisplayLinkCreateWithActiveCGDisplays(&l);
        _ = CVDisplayLinkSetOutputCallback(l, cb, null);
        _ = CVDisplayLinkStart(l);
        const div: u32 = @intFromFloat(@max(1, @round(display_hz / target_hz)));
        return .{ .link = l, .divider = div, .period_s = 0 };
    }

    /// Block until the next frame slot. Drops stale signals so we never queue up behind.
    /// At most 50 ms per slot: when the display sleeps (or the window is offscreen on a sleeping
    /// display) the link stops firing, and the UI, MCP included, must keep running (~20 Hz).
    pub fn wait(self: *Vsync) void {
        var i: u32 = 0;
        while (i < self.divider) : (i += 1) {
            if (dispatch_semaphore_wait(sem, dispatch_time(0, 50 * std.time.ns_per_ms)) != 0) break;
        }
        while (dispatch_semaphore_wait(sem, 0) == 0) {} // drain if we fell behind
    }

    pub fn refreshPeriod(self: *const Vsync) f64 {
        return CVDisplayLinkGetActualOutputVideoRefreshPeriod(self.link);
    }

    pub fn stop(self: *Vsync) void {
        _ = CVDisplayLinkStop(self.link);
    }
};
