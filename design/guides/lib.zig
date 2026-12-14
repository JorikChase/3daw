//! The shipped workflow guides (D166), embedded so the desktop app and the web build carry them.
//! One ZON file per guide; the schema is `src/ui/guide_ui.zig` (`Guide`), the format is
//! described in design/guides/README.md. Add a file here when you add one to this folder; the ui
//! test "every shipped guide parses and names real ids" checks each.
pub const Src = struct { name: []const u8, src: [:0]const u8 };

pub const files = [_]Src{
    .{ .name = "default.zon", .src = @embedFile("default.zon") },
    .{ .name = "specimen.zon", .src = @embedFile("specimen.zon") },
    .{ .name = "share.zon", .src = @embedFile("share.zon") },
    .{ .name = "report.zon", .src = @embedFile("report.zon") },
};
