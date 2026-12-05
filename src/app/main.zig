//! 3DAW app entry. M1 integration happens here (docs/M1_PLAN.md step 3).
const std = @import("std");
const core = @import("core");

pub fn main() !void {
    std.debug.print("3DAW M1 skeleton — ticks/quarter {d}\n", .{core.time.ticks_per_quarter});
}
