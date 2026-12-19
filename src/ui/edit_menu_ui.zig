//! D177 J2 / click-through issue 5: the Edit menu, right of the File menu (Live: Edit ▸ Undo …),
//! so a mouse user can undo. Undo, Redo, Cut, Copy, Paste, Duplicate, Delete and Select All,
//! each with its shortcut. An entry does what its key does in the focused panel (the menu runs
//! the same chord), so the two never disagree.
const std = @import("std");
const T = @import("types.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const fm = @import("file_menu_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

pub const Act = enum(u8) { undo, redo, cut, copy, paste, duplicate, delete, select_all };

pub const items = [_]struct { act: Act, label: []const u8, key: T.Key, mods: T.Mods }{
    .{ .act = .undo, .label = "Undo  \u{2318}Z", .key = .z, .mods = .{ .cmd = true } },
    .{ .act = .redo, .label = "Redo  \u{21e7}\u{2318}Z", .key = .z, .mods = .{ .cmd = true, .shift = true } },
    .{ .act = .cut, .label = "Cut  \u{2318}X", .key = .x, .mods = .{ .cmd = true } },
    .{ .act = .copy, .label = "Copy  \u{2318}C", .key = .c, .mods = .{ .cmd = true } },
    .{ .act = .paste, .label = "Paste  \u{2318}V", .key = .v, .mods = .{ .cmd = true } },
    .{ .act = .duplicate, .label = "Duplicate  \u{2318}D", .key = .d, .mods = .{ .cmd = true } },
    .{ .act = .delete, .label = "Delete  \u{232b}", .key = .delete, .mods = .{} },
    .{ .act = .select_all, .label = "Select All  \u{2318}A", .key = .a, .mods = .{ .cmd = true } },
};

pub const button_w: f32 = 44;

pub fn rect(L: Layout) Rect {
    const f = fm.rect(L);
    const r = Rect{ .x = f.x + f.w + 4, .y = f.y, .w = button_w, .h = f.h };
    if (f.w < fm.button_w) return .{ .x = f.x + f.w, .y = f.y, .w = 0, .h = 0 }; // the narrowest bar: File only
    // classic bars: only where it fits left of the right-hand controls (⌘Z and the History
    // panel stay); the Live title row always has room after File
    if (L.live_bar.h <= 0 and r.x + r.w + 6 > @import("presence_ui.zig").collabRect(L).x) return .{ .x = r.x, .y = r.y, .w = 0, .h = 0 };
    return r;
}

pub fn emitButton(v: *View, e: *draw.Emitter, L: Layout) void {
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    const r = rect(L);
    if (L.top.h < 20 or r.w <= 0) return;
    const open = v.ctx.open and v.ctx.panel == .edit;
    v.button(e, r, "Edit", open, t.accent, full);
    v.node(.edit_button, r, full);
}

pub fn press(v: *View) void {
    const cm = @import("ctx_menu.zig");
    if (v.ctx.open and v.ctx.panel == .edit) return cm.close(v);
    @import("presence_ui.zig").openDrop(v, .edit, @import("area_tree.zig").nil, rect(v.layout()));
}

pub fn build(s: *@import("ctx_menu.zig").State) void {
    const cm = @import("ctx_menu.zig");
    for (items) |it| _ = cm.add(s, cm.nil, it.label, .{ .edit = @intFromEnum(it.act) }, null);
}

pub fn act(v: *View, k: u8) void {
    const it = items[@min(k, items.len - 1)];
    v.menuChord(it.key, it.mods);
}

test "the Edit menu lists Live's Edit entries with their shortcuts" {
    const want = [_][]const u8{ "Undo", "Redo", "Cut", "Copy", "Paste", "Duplicate", "Delete", "Select All" };
    for (items, want) |it, w| try std.testing.expect(std.mem.startsWith(u8, it.label, w));
}
