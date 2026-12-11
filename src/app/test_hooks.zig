//! D119 crash tests: points where a test run can make the app crash or stop, so a script can
//! kill it at exactly that moment (scripts/usertest_crash_recovery.py).
//!
//!   TDAW_TEST_CRASH=<point>         raise SIGSEGV there (the crash handler runs, then the
//!                                   default action: like a real crash)
//!   TDAW_TEST_CRASH=<point>:pause   log "test hook: paused at <point>" and sleep (the script
//!                                   SIGKILLs the app while it is stopped there)
//!
//! Points: save (worker, after the media copies, before project.json), snapshot (worker,
//! undo steps written, manifest not yet), render (worker, after rendering, before the file is
//! finished), recover (after the recovered project is installed, before its own backup).
//! Only active in a test run (`--prefs DIR`): the variable does nothing in a user's app.
const std = @import("std");

pub var enabled: bool = false;

pub fn hit(point: []const u8) void {
    if (!enabled) return;
    const v = std.mem.span(std.c.getenv("TDAW_TEST_CRASH") orelse return);
    var it = std.mem.splitScalar(u8, v, ':');
    const name = it.next() orelse return;
    if (!std.mem.eql(u8, name, point)) return;
    const pause = if (it.next()) |m| std.mem.eql(u8, m, "pause") else false;
    var b: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&b, "3DAW test hook: {s} at {s}\n", .{ if (pause) "paused" else "crashing", point }) catch return;
    _ = std.c.write(2, line.ptr, line.len);
    if (pause) {
        while (true) _ = std.c.nanosleep(&.{ .sec = 60, .nsec = 0 }, null);
    }
    _ = std.c.raise(.SEGV);
}
