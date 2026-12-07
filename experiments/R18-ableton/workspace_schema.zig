//! R18 research sketch (not product code): the typed shape a D27 workspace preset file needs,
//! used only to check that `design/presets/live12.zon` parses with `std.zon.parse`.
//! Run from the repo root:  zig run experiments/R18-ableton/workspace_schema.zig -- design/presets/live12.zon
const std = @import("std");

/// One node of the area tree. `row` / `column` split their children; `area` hosts an editor
/// (any editor can go in any area, D27); `bar` is fixed chrome (control bar, overview, status bar).
pub const Node = struct {
    id: []const u8,
    kind: enum { row, column, area, bar },
    /// Logical pt at 100 % zoom along the parent's axis; 0 = take the remaining space.
    size: f32 = 0,
    min: f32 = 0,
    max: f32 = 0,
    /// What happens when the user drags it below `min` or presses its toggle.
    collapse: enum { none, hide, strip, full_height } = .none,
    /// Editor shown in an `area` (registry name), and the editors its view switch cycles through.
    editor: []const u8 = "",
    alt_editors: []const []const u8 = &.{},
    /// Shown at start.
    visible: bool = true,
    /// Action id (see `toggles`) that shows/hides or swaps this node.
    toggle: []const u8 = "",
    /// Where the size came from: measured-als (Live view state in Jorik's sets), estimate, ours.
    source: []const u8 = "",
    children: []const Node = &.{},
};

/// Editor-internal sections a preset switches on or off (Live's View ▸ … toggles).
pub const Section = struct { editor: []const u8, id: []const u8, visible: bool, size: f32 = 0, toggle: []const u8 = "", source: []const u8 = "" };

pub const Toggle = struct {
    action: []const u8,
    mac: []const u8,
    win: []const u8 = "",
    kind: enum { show_hide, swap, focus, mode, stack } = .show_hide,
    target: []const u8 = "",
};

pub const Pair = struct { key: []const u8, value: []const u8 };
pub const RoleMap = struct { role: []const u8, token: []const u8, note: []const u8 = "" };

pub const Theme = struct {
    base: []const u8,
    variant: []const u8,
    provenance: []const u8,
    color: []const Pair,
    roles: []const RoleMap,
    type_ui_px: f32,
    type_value_px: f32,
    density: []const u8,
};

pub const Workspace = struct {
    schema: []const u8,
    id: []const u8,
    label: []const u8,
    provenance: []const u8,
    reference_window: [2]f32,
    theme: Theme,
    root: Node,
    sections: []const Section,
    toggles: []const Toggle,
    focus_order: []const []const u8,
};

fn countNodes(n: Node) usize {
    var c: usize = 1;
    for (n.children) |ch| c += countNodes(ch);
    return c;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse return error.Usage;
    const src = try std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(1 << 20), .of(u8), 0);
    defer gpa.free(src);
    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(gpa);
    const ws = std.zon.parse.fromSliceAlloc(Workspace, gpa, src, &diag, .{}) catch |e| {
        std.debug.print("{f}\n", .{diag});
        return e;
    };
    defer std.zon.parse.free(gpa, ws);
    std.debug.print("ok: {s} · {d} nodes · {d} sections · {d} toggles · {d} colours · {d} roles\n", .{
        ws.id, countNodes(ws.root), ws.sections.len, ws.toggles.len, ws.theme.color.len, ws.theme.roles.len,
    });
}
