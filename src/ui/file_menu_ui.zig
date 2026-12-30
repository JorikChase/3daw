//! D177 J2: the File menu: a small list dropdown at the left of the top bar (D112: a menu, not a
//! window): New, Open, Save, Save As, Save a Copy, Export Audio (the D168 sheet) and Export .als,
//! each with its shortcut. It opens under its button like the other top-bar dropdowns
//! (presence_ui.openDrop). In the Live-style layouts (the default) the button leads the title row
//! (the status line moves right of it); in the classic layouts the transport fills the bar's left
//! end, so it leads the status line after the transport and the view-mode label.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

pub const Act = enum(u8) { new, open, save, save_as, save_copy, history, export_audio, export_als, import_dawproject, export_dawproject };

pub const items = [_]struct { act: Act, label: []const u8 }{
    .{ .act = .new, .label = "New  \u{2318}N" },
    .{ .act = .open, .label = "Open\u{2026}  \u{2318}O" },
    .{ .act = .save, .label = "Save  \u{2318}S" },
    .{ .act = .save_as, .label = "Save As\u{2026}  \u{21e7}\u{2318}S" },
    .{ .act = .save_copy, .label = "Save a Copy\u{2026}" },
    .{ .act = .history, .label = "Version History\u{2026}  \u{21e7}\u{2318}H" },
    .{ .act = .export_audio, .label = "Export Audio\u{2026}  \u{21e7}\u{2318}R" },
    .{ .act = .export_als, .label = "Export .als\u{2026}" },
    .{ .act = .import_dawproject, .label = "Import .dawproject\u{2026}" },
    .{ .act = .export_dawproject, .label = "Export .dawproject\u{2026}" },
};

pub const button_w: f32 = 44;

pub fn rect(L: Layout) Rect {
    const y = L.top.y + @round((L.top.h - 24) / 2);
    if (L.live_bar.h > 0) return .{ .x = L.top.x + L.lead + 6, .y = y, .w = button_w, .h = 24 };
    // classic: where the status line starts (after the transport), else just left of the
    // right-hand controls; in the narrowest bar the gap between them, as "F" (D167 glyph rule)
    const t_end = L.top.x + vw.transportEnd(L.top.w);
    const c = @import("presence_ui.zig").collabRect(L);
    if (t_end + 140 + button_w + 6 <= c.x) return .{ .x = t_end + 140, .y = y, .w = button_w, .h = 24 };
    if (c.x - button_w - 6 >= t_end + 6) return .{ .x = c.x - button_w - 6, .y = y, .w = button_w, .h = 24 };
    const w = @max(0, c.x - t_end - 8);
    return .{ .x = t_end + 4, .y = y, .w = w, .h = 24 };
}

pub fn emitButton(v: *View, e: *draw.Emitter, L: Layout) void {
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    const r = rect(L);
    if (L.top.h < 20 or r.w <= 0) return;
    const open = v.ctx.open and v.ctx.panel == .file;
    v.button(e, r, if (r.w >= button_w) "File" else "F", open, t.accent, full);
    v.node(.file_button, r, full);
}

pub fn press(v: *View) void {
    const cm = @import("ctx_menu.zig");
    if (v.ctx.open and v.ctx.panel == .file) return cm.close(v);
    @import("presence_ui.zig").openDrop(v, .file, @import("area_tree.zig").nil, rect(v.layout()));
}

pub fn build(s: *@import("ctx_menu.zig").State) void {
    const cm = @import("ctx_menu.zig");
    for (items) |it| _ = cm.add(s, cm.nil, it.label, .{ .file = @intFromEnum(it.act) }, null);
}

pub fn act(v: *View, k: u8) void {
    switch (@as(Act, @enumFromInt(@min(k, @intFromEnum(Act.export_dawproject))))) {
        .new => v.req(.{ .file_action = .new }),
        .open => v.req(.{ .file_action = .open }),
        .save => v.req(.{ .file_action = .save }),
        .save_as => v.req(.{ .file_action = .save_as }),
        .save_copy => v.req(.{ .file_action = .save_copy }),
        .history => @import("history_ui.zig").togglePanel(v),
        .export_audio => if (v.project) |p| @import("render_ui.zig").open(v, p),
        .export_als => v.req(.{ .file_action = .export_als }),
        .import_dawproject => v.req(.{ .file_action = .import_dawproject }),
        .export_dawproject => v.req(.{ .file_action = .export_dawproject }),
    }
}
