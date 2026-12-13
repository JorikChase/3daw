//! D157: "Report an issue…" from anywhere (refines D97/D98). Every right-click menu ends with
//! it (ctx_menu.zig), and a right-click on anything without a menu of its own opens a menu with
//! only it. Choosing it opens this inline strip in place, where the menu was (D112: menus over
//! popups, nothing modal): a description field, the screenshot choice (Just this panel, the
//! default, or Whole window) and the D98 screenshot switch (off = no screenshot), Cancel and
//! Send. Nothing leaves before Send: then the app files the ticket through the devtools queue
//! (`T.Request.dt_report` → app/devtools_ctl.zig: scrubbed, `POST <url>/3daw/tickets`, queued
//! offline or while no key is set) with the panel id, build, git hash and OS; a panel
//! screenshot is cropped to that panel's bounds, and the strip itself is hidden while it is taken.
//!
//! MCP ids: report (the strip), report.note, report.shot.panel, report.shot.window,
//! report.screenshot, report.send, report.cancel, report.status.
const std = @import("std");
const draw = @import("../draw.zig");
const tk = @import("../tokens.zig");
const T = @import("../types.zig");
const vw = @import("../view.zig");
const panels = @import("panels.zig");

const View = vw.View;
const Rect = draw.Rect;

pub const w_strip: f32 = 380;
pub const h_strip: f32 = 124;

pub const State = struct {
    open: bool = false,
    /// Where the menu was (the strip opens there, kept inside the window).
    x: f32 = 0,
    y: f32 = 0,
    /// The panel it was opened on: its id ("arrangement/headers", "browser" …) and its bounds.
    panel: panels.Buf(64) = .{},
    menu: panels.Buf(32) = .{},
    bounds: Rect = .{},
    note: panels.Buf(600) = .{},
    shot: T.ReportShot = .panel,
    /// D98: everything on by default; the screenshot can be switched off (it is pixels).
    screenshot: bool = true,
    sending: bool = false,
    sent: bool = false,
    ok: ?bool = null,
    status: panels.Buf(160) = .{},
    /// Set by the app while it takes the screenshot: the strip is not drawn into it.
    hide: bool = false,
};

fn st(v: *View) *State {
    return &v.dt.report;
}

/// Open the strip for a report on `panel` (`bounds` in window points), at (x, y).
pub fn open(v: *View, panel: []const u8, menu: []const u8, bounds: Rect, x: f32, y: f32) void {
    const s = st(v);
    const keep_choice = s.shot;
    const keep_shot = s.screenshot;
    s.* = .{ .open = true, .x = x, .y = y, .bounds = bounds, .shot = keep_choice, .screenshot = keep_shot };
    if (s.shot == .none) s.shot = .panel;
    s.panel.set(panel);
    s.menu.set(menu);
    v.dt.focus = .report;
}

pub fn close(v: *View) void {
    st(v).open = false;
    if (v.dt.focus == .report) v.dt.focus = .none;
}

pub fn isOpen(v: *const View) bool {
    return v.dt.report.open;
}

/// What the ticket's screenshot will be.
pub fn shotMode(s: *const State) T.ReportShot {
    return if (!s.screenshot) .none else s.shot;
}

fn arena(v: *View) std.mem.Allocator {
    return v.arenas[v.arena_in].allocator();
}

/// Send: the note and the panel go to the app as one `dt_report` request (the app adds the
/// screenshot, build, git hash and OS, scrubs and queues it).
pub fn send(v: *View) void {
    const s = st(v);
    if (s.sending) return;
    if (std.mem.trim(u8, s.note.s(), " \n").len == 0) {
        s.ok = false;
        s.status.set("Describe the issue first (one line is enough).");
        return;
    }
    s.sending = true;
    s.ok = null;
    s.status.set("Sending… (home path and user name removed first)");
    const a = arena(v);
    const b = s.bounds;
    const content = std.fmt.allocPrint(a, "panel: {s}\nmenu: {s}\nbounds: {d:.0} {d:.0} {d:.0} {d:.0}\nclick: {d:.0} {d:.0}\nwindow: {d:.0} x {d:.0}\nlook: {s}\nscreenshot: {s}\n", .{ s.panel.s(), s.menu.s(), b.x, b.y, b.w, b.h, s.x, s.y, v.layout().w, v.layout().h, v.tok.look.id.slice(), @tagName(shotMode(s)) }) catch "";
    v.req(.{ .dt_report = .{
        .panel = a.dupe(u8, s.panel.s()) catch return,
        .note = a.dupe(u8, s.note.s()) catch return,
        .content = content,
        .shot = shotMode(s),
        .crop = .{ b.x, b.y, b.w, b.h },
    } });
}

/// The app's answer (ticket filed / saved for later / refused).
pub fn result(v: *View, ok: bool, msg: []const u8) void {
    const s = st(v);
    s.sending = false;
    s.sent = s.sent or ok;
    s.ok = ok;
    s.status.set(msg);
    if (ok) s.note.len = 0;
}

pub fn button(v: *View, b: panels.Btn) void {
    const s = st(v);
    switch (b) {
        .rep_panel => {
            s.shot = .panel;
            s.screenshot = true;
        },
        .rep_window => {
            s.shot = .window;
            s.screenshot = true;
        },
        .rep_shot => s.screenshot = !s.screenshot,
        .rep_send => send(v),
        .rep_cancel => close(v),
        else => {},
    }
}

// ------------------------------------------------------------------ geometry + drawing

pub const G = struct { box: Rect, title: Rect, note: Rect, panel: Rect, window: Rect, shot: Rect, status: Rect, cancel: Rect, send: Rect };

pub fn geo(v: *const View) G {
    const s = &v.dt.report;
    const L = v.layout();
    const x = std.math.clamp(s.x, 4, @max(4, L.w - w_strip - 4));
    const y = std.math.clamp(s.y, 4, @max(4, L.h - h_strip - 4));
    const box = Rect{ .x = x, .y = y, .w = w_strip, .h = h_strip };
    return .{
        .box = box,
        .title = .{ .x = x + 10, .y = y + 6, .w = w_strip - 20, .h = 14 },
        .note = .{ .x = x + 10, .y = y + 22, .w = w_strip - 20, .h = 42 },
        .panel = .{ .x = x + 10, .y = y + 70, .w = 108, .h = 20 },
        .window = .{ .x = x + 122, .y = y + 70, .w = 100, .h = 20 },
        .shot = .{ .x = x + w_strip - 10 - 108, .y = y + 70, .w = 108, .h = 20 },
        .status = .{ .x = x + 10, .y = y + 96, .w = w_strip - 20 - 128, .h = 20 },
        .cancel = .{ .x = x + w_strip - 10 - 122, .y = y + 96, .w = 58, .h = 20 },
        .send = .{ .x = x + w_strip - 10 - 60, .y = y + 96, .w = 60, .h = 20 },
    };
}

pub fn emit(v: *View, e: *draw.Emitter) void {
    const s = st(v);
    if (!s.open or s.hide) return;
    const t = &v.tok;
    const g = geo(v);
    const full = Rect{ .x = 0, .y = 0, .w = v.layout().w, .h = v.layout().h };
    // a menu-like card (no dimming: the rest of the window stays live)
    e.rect(.{ .x = g.box.x + 2, .y = g.box.y + 3, .w = g.box.w, .h = g.box.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 110), t.radius_md, full);
    e.rect(g.box, t.surface_raised, t.radius_md, full);
    e.rect(.{ .x = g.box.x, .y = g.box.y, .w = g.box.w, .h = 2 }, t.accent, 0, g.box);
    var tb: [120]u8 = undefined;
    const title = std.fmt.bufPrint(&tb, "Report an issue \u{00b7} {s}", .{s.panel.s()}) catch "Report an issue";
    vw.textFit(e, .xs_medium, title, g.title.x, g.title.y + 11, t.text_primary, g.title.w, g.box);
    // the description (last two lines shown; the whole note goes in the ticket)
    const focused = v.dt.focus == .report;
    e.rect(g.note, tk.withAlpha(t.surface_inset, 230), t.radius_sm, g.box);
    if (focused) e.rect(.{ .x = g.note.x, .y = g.note.y + g.note.h - 1.5, .w = g.note.w, .h = 1.5 }, t.accent, 0, g.note);
    const txt = s.note.s();
    if (txt.len == 0 and !focused) {
        e.text(.micro, "What went wrong? (\u{2318}\u{21a9} sends)", g.note.x + 6, g.note.y + 14, t.text_dim, g.note);
    } else {
        var lines: [2][]const u8 = .{ "", "" };
        var it = std.mem.splitScalar(u8, txt, '\n');
        while (it.next()) |l| {
            lines[0] = lines[1];
            lines[1] = l;
        }
        const per: usize = @max(1, @as(usize, @intFromFloat((g.note.w - 16) / (t.font_micro * 0.6))));
        for (lines, 0..) |l, k| {
            const tail = if (l.len > per) l[l.len - per ..] else l;
            e.text(.micro, tail, g.note.x + 6, g.note.y + 14 + @as(f32, @floatFromInt(k)) * 14, t.text_primary, g.note);
            if (k == 1 and focused) e.rect(.{ .x = g.note.x + 7 + e.measure(.micro, tail), .y = g.note.y + 18, .w = 1.5, .h = 12 }, t.accent, 0, g.note);
        }
    }
    v.node(.{ .dt_field = @intFromEnum(panels.Field.report) }, g.note, g.box);
    // the screenshot: Just this panel (default) / Whole window, and the D98 switch
    v.button(e, g.panel, "Just this panel", s.screenshot and s.shot == .panel, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_panel) }, g.panel, g.box);
    v.button(e, g.window, "Whole window", s.screenshot and s.shot == .window, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_window) }, g.window, g.box);
    v.button(e, g.shot, if (s.screenshot) "[x] screenshot" else "[ ] screenshot", s.screenshot, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_shot) }, g.shot, g.box);
    // status, Cancel / Close, Send
    if (s.status.len > 0) vw.textFit(e, .micro, s.status.s(), g.status.x, g.status.y + 13, if (s.ok) |o| (if (o) t.state_play else t.state_record) else t.text_secondary, g.status.w, g.box);
    v.button(e, g.cancel, if (s.sent) "Close" else "Cancel", false, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_cancel) }, g.cancel, g.box);
    v.button(e, g.send, if (s.sending) "Sending\u{2026}" else "Send", true, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_send) }, g.send, g.box);
}

/// The strip's nodes for MCP (`ui_get_tree`).
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    const s = &v.dt.report;
    if (!s.open) return;
    const g = geo(v);
    var vb: [900]u8 = undefined;
    var sw: std.Io.Writer = .fixed(&vb);
    try sw.writeAll("{\"panel\":");
    try View.jsonStrPub(&sw, s.panel.s());
    try sw.print(",\"bounds\":[{d:.0},{d:.0},{d:.0},{d:.0}],\"shot\":\"{s}\",\"menu\":", .{ s.bounds.x, s.bounds.y, s.bounds.w, s.bounds.h, @tagName(shotMode(s)) });
    try View.jsonStrPub(&sw, s.menu.s());
    try sw.writeAll("}");
    try View.put(w, first, filter, .{ .id = "report", .parent = "app", .role = "group", .name = "Report an issue", .rect = g.box, .visible = true, .value = sw.buffered() });
    var nb: [700]u8 = undefined;
    var nw: std.Io.Writer = .fixed(&nb);
    try nw.writeAll("{\"current\":");
    try View.jsonStrPub(&nw, s.note.s());
    try nw.writeAll("}");
    var fb: [40]u8 = undefined;
    try View.put(w, first, filter, .{ .id = "report.note", .parent = "report", .role = "textfield", .name = "Description", .rect = g.note, .visible = true, .value = nw.buffered(), .extra = std.fmt.bufPrint(&fb, ",\"focused\":{}", .{v.dt.focus == .report}) catch "", .actions = "[\"click\",\"type\"]" });
    const toggles = [_]struct { []const u8, []const u8, bool, Rect }{
        .{ "report.shot.panel", "Just this panel", s.screenshot and s.shot == .panel, g.panel },
        .{ "report.shot.window", "Whole window", s.screenshot and s.shot == .window, g.window },
        .{ "report.screenshot", "Screenshot", s.screenshot, g.shot },
    };
    for (toggles) |x| {
        var cb: [24]u8 = undefined;
        try View.put(w, first, filter, .{ .id = x[0], .parent = "report", .role = "toggle", .name = x[1], .rect = x[3], .visible = true, .extra = std.fmt.bufPrint(&cb, ",\"checked\":{}", .{x[2]}) catch "", .actions = "[\"click\"]" });
    }
    try View.put(w, first, filter, .{ .id = "report.cancel", .parent = "report", .role = "button", .name = if (s.sent) "Close" else "Cancel", .rect = g.cancel, .visible = true, .actions = "[\"click\"]" });
    try View.put(w, first, filter, .{ .id = "report.send", .parent = "report", .role = "button", .name = "Send", .rect = g.send, .visible = true, .actions = "[\"click\"]" });
    var sb: [400]u8 = undefined;
    var ss: std.Io.Writer = .fixed(&sb);
    try ss.writeAll("{\"current\":");
    try View.jsonStrPub(&ss, s.status.s());
    try ss.print(",\"ok\":{s},\"sending\":{}}}", .{ if (s.ok) |o| (if (o) "true" else "false") else "null", s.sending });
    try View.put(w, first, filter, .{ .id = "report.status", .parent = "report", .role = "status", .name = "Report status", .rect = g.status, .visible = s.status.len > 0, .value = ss.buffered() });
}
