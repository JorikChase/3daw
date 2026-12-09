//! The shipped pattern library (D94), embedded so the desktop app, the web build and the
//! plugin builds all carry it. Add a file here when you add one to this folder; the io test
//! "every shipped pattern file parses" checks each.
pub const Src = struct { name: []const u8, src: [:0]const u8 };

pub const files = [_]Src{
    .{ .name = "house.zon", .src = @embedFile("house.zon") },
    .{ .name = "techno.zon", .src = @embedFile("techno.zon") },
    .{ .name = "hiphop.zon", .src = @embedFile("hiphop.zon") },
    .{ .name = "trap.zon", .src = @embedFile("trap.zon") },
    .{ .name = "dnb.zon", .src = @embedFile("dnb.zon") },
    .{ .name = "ukgarage.zon", .src = @embedFile("ukgarage.zon") },
    .{ .name = "reggaeton.zon", .src = @embedFile("reggaeton.zon") },
    .{ .name = "afrobeats.zon", .src = @embedFile("afrobeats.zon") },
    .{ .name = "lofi.zon", .src = @embedFile("lofi.zon") },
    .{ .name = "breakbeat.zon", .src = @embedFile("breakbeat.zon") },
    .{ .name = "rock.zon", .src = @embedFile("rock.zon") },
    .{ .name = "jazz.zon", .src = @embedFile("jazz.zon") },
    .{ .name = "odd-meters.zon", .src = @embedFile("odd-meters.zon") },
};
