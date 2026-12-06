//! D53 panel files: ZON → typed structs (std.zon.parse), as in docs/PLUGIN_PANELS.md.
const std = @import("std");

pub const Knob = struct { param: u32, label: []const u8 };
pub const Xy = struct { x: u32, y: u32 };
pub const Adsr = struct { attack: u32, decay: u32, sustain: u32, release: u32 };
pub const Widget = union(enum) { knob: Knob, xy: Xy, curve: Adsr };
pub const Section = struct { title: []const u8, widgets: []const Widget };
pub const Panel = struct {
    plugin: []const u8,
    version: u32,
    size: [2]f32,
    sections: []const Section,
};

/// The example from docs/PLUGIN_PANELS.md (D53).
pub const example: [:0]const u8 =
    \\.{
    \\    .plugin = "com.xfer.serum2",
    \\    .version = 1,
    \\    .size = .{ 640, 320 },
    \\    .sections = .{
    \\        .{ .title = "Filter", .widgets = .{
    \\            .{ .knob = .{ .param = 412, .label = "Cutoff" } },
    \\            .{ .knob = .{ .param = 413, .label = "Res" } },
    \\            .{ .xy = .{ .x = 412, .y = 413 } },
    \\        } },
    \\        .{ .title = "Env", .widgets = .{
    \\            .{ .curve = .{ .attack = 101, .decay = 102, .sustain = 103, .release = 104 } },
    \\        } },
    \\    },
    \\}
;

pub fn parse(gpa: std.mem.Allocator, src: [:0]const u8, diag: ?*std.zon.parse.Diagnostics) !Panel {
    return std.zon.parse.fromSliceAlloc(Panel, gpa, src, diag, .{});
}

pub fn free(gpa: std.mem.Allocator, p: Panel) void {
    std.zon.parse.free(gpa, p);
}
