//! D157: "Report an issue…" from anywhere (refines D97/D98). Every right-click menu ends with
//! it (ctx_menu.zig), and a right-click on anything without a menu of its own opens a menu with
//! only it. Choosing it opens this inline strip in place, where the menu was (D112: menus over
//! popups, nothing modal): a multi-line word-wrapped description field, the screenshot choice
//! (Just this panel, the default, or Whole window) and the D98 screenshot switch (off = no
//! screenshot), an inline Set key flow for one-step tester key setup, Cancel and Send. Nothing
//! leaves before Send: then the app files the ticket through the devtools queue
//! (`T.Request.dt_report` → app/devtools_ctl.zig: scrubbed, `POST <url>/3daw/tickets`, queued
//! offline or while no key is set) with the panel id, build, git hash and OS; a panel
//! screenshot is cropped to that panel's bounds, and the strip itself is hidden while it is taken.
//!
//! MCP ids: report (the strip), report.note, report.shot.panel, report.shot.window,
//! report.screenshot, report.key.toggle, report.key.input, report.key.save, report.send,
//! report.cancel, report.status.
const std = @import("std");
const draw = @import("../draw.zig");
const tk = @import("../tokens.zig");
const T = @import("../types.zig");
const vw = @import("../view.zig");
const panels = @import("panels.zig");

const View = vw.View;
const Rect = draw.Rect;

pub const w_strip: f32 = 420;
pub const h_strip: f32 = 160;
pub const h_strip_key: f32 = 188;

pub const State = struct {
    open: bool = false,
    /// Where the menu was (the strip opens there, kept inside the window and below the top bar).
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
    /// Inline ticket key editor (expanded manually via Set key or after a missing-key error).
    key_open: bool = false,
    needs_key: bool = false,
    key_input: panels.Buf(128) = .{},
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
    if (v.dt.focus == .report or v.dt.focus == .report_key) v.dt.focus = .none;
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
    s.status.set("Sending\u{2026} (home path and user name removed first)");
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

/// Save the inline ticket key to `<prefs>/tickets.zon` (via `tickets_config`) and immediately
/// retry any queued report or send the current note.
pub fn saveKey(v: *View) void {
    const s = st(v);
    const k = std.mem.trim(u8, s.key_input.s(), " \t\r\n");
    if (k.len == 0) {
        s.ok = false;
        s.status.set("Paste a tester key first.");
        return;
    }
    const a = arena(v);
    var aw: std.Io.Writer.Allocating = .init(a);
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    js.write(.{ .key = k }) catch return;
    v.req(.{ .dt_call = .{ .tool = "tickets_config", .args_json = aw.written() } });
    const had_queued = s.needs_key;
    s.key_input.len = 0;
    s.key_open = false;
    s.needs_key = false;
    v.dt.focus = .report;
    if (had_queued) {
        s.sending = true;
        s.ok = null;
        s.status.set("Key saved \u{2014} sending queued report\u{2026}");
    } else if (std.mem.trim(u8, s.note.s(), " \n").len > 0) {
        send(v);
    } else {
        s.ok = true;
        s.status.set("Key saved.");
    }
}

/// The app's answer (ticket filed / saved for later / refused).
pub fn result(v: *View, ok: bool, msg: []const u8) void {
    const s = st(v);
    s.sending = false;
    s.sent = s.sent or ok;
    s.ok = ok;
    s.status.set(msg);
    if (ok) {
        s.note.len = 0;
        s.needs_key = false;
        s.key_open = false;
    } else if (std.mem.indexOf(u8, msg, "key") != null) {
        s.needs_key = true;
        s.key_open = true;
    }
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
        .rep_key_toggle => {
            s.key_open = !s.key_open;
            v.dt.focus = if (s.key_open) .report_key else .report;
        },
        .rep_key_save => saveKey(v),
        .rep_send => send(v),
        .rep_cancel => close(v),
        else => {},
    }
}

// ------------------------------------------------------------------ multi-line word wrapping

pub const max_wrap_lines = 64;

pub const WrapLines = struct {
    lines: [max_wrap_lines][]const u8 = undefined,
    n: usize = 0,

    fn push(w: *WrapLines, line: []const u8) void {
        if (w.n < max_wrap_lines) {
            w.lines[w.n] = line;
            w.n += 1;
        } else {
            // Keep the tail when a very long note exceeds 64 wrapped lines
            std.mem.copyForwards([]const u8, w.lines[0 .. max_wrap_lines - 1], w.lines[1..max_wrap_lines]);
            w.lines[max_wrap_lines - 1] = line;
        }
    }
};

/// Word-wrap `txt` to fit within `max_w` points (respecting explicit `\n` breaks and falling back
/// to character-boundary wraps for single unbroken tokens wider than `max_w`).
pub fn wrapText(e: *const draw.Emitter, face: draw.Face, txt: []const u8, max_w: f32) WrapLines {
    var out: WrapLines = .{};
    const w = @max(max_w, 16);
    var para_it = std.mem.splitScalar(u8, txt, '\n');
    while (para_it.next()) |para| {
        if (para.len == 0) {
            out.push("");
            continue;
        }
        var start: usize = 0;
        while (start < para.len) {
            if (e.measure(face, para[start..]) <= w) {
                out.push(para[start..]);
                break;
            }
            var i: usize = start;
            var last_space: ?usize = null;
            var last_fit: usize = start;
            while (i < para.len) {
                const before = i;
                const cp = draw.nextCp(para, &i);
                if (e.measure(face, para[start..i]) > w) {
                    if (before == start) {
                        // Even one code point is wider than w: force advance by 1 code point
                        last_fit = i;
                    }
                    break;
                }
                if (cp == ' ') last_space = before;
                last_fit = i;
            }
            if (last_space) |sp| {
                if (sp > start) {
                    out.push(para[start..sp]);
                    start = sp + 1;
                    if (start == para.len) out.push("");
                    continue;
                }
            }
            const end = if (last_fit > start) last_fit else para.len;
            out.push(para[start..end]);
            start = end;
        }
    }
    if (out.n == 0) out.push("");
    return out;
}

// ------------------------------------------------------------------ geometry + drawing

pub const G = struct {
    box: Rect,
    title: Rect,
    note: Rect,
    panel: Rect,
    window: Rect,
    shot: Rect,
    key_btn: Rect,
    key_field: Rect,
    key_save: Rect,
    status: Rect,
    cancel: Rect,
    send: Rect,
};

pub fn geo(v: *const View) G {
    const s = &v.dt.report;
    const L = v.layout();
    const h = if (s.key_open) h_strip_key else h_strip;
    const min_y: f32 = if (L.top.h > 0) L.top.y + L.top.h + 4 else 4;
    const max_y: f32 = @max(4, L.h - h - 4);
    const x = std.math.clamp(s.x, 4, @max(4, L.w - w_strip - 4));
    const y = std.math.clamp(s.y, @min(min_y, max_y), max_y);
    const box = Rect{ .x = x, .y = y, .w = w_strip, .h = h };
    const row_y = if (s.key_open) y + 150 else y + 122;
    return .{
        .box = box,
        .title = .{ .x = x + 10, .y = y + 6, .w = w_strip - 20, .h = 16 },
        .note = .{ .x = x + 10, .y = y + 24, .w = w_strip - 20, .h = 66 },
        .panel = .{ .x = x + 10, .y = y + 96, .w = 104, .h = 20 },
        .window = .{ .x = x + 118, .y = y + 96, .w = 96, .h = 20 },
        .shot = .{ .x = x + 218, .y = y + 96, .w = 104, .h = 20 },
        .key_btn = .{ .x = x + w_strip - 10 - 64, .y = y + 96, .w = 64, .h = 20 },
        .key_field = if (s.key_open) .{ .x = x + 10, .y = y + 122, .w = w_strip - 20 - 100, .h = 22 } else .{},
        .key_save = if (s.key_open) .{ .x = x + w_strip - 10 - 94, .y = y + 122, .w = 94, .h = 22 } else .{},
        .status = .{ .x = x + 10, .y = row_y, .w = w_strip - 20 - 130, .h = 30 },
        .cancel = .{ .x = x + w_strip - 10 - 122, .y = row_y + 4, .w = 58, .h = 22 },
        .send = .{ .x = x + w_strip - 10 - 60, .y = row_y + 4, .w = 60, .h = 22 },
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

    // Multi-line word-wrapped description (up to 4 visible lines; live caret at end of last line)
    const focused = v.dt.focus == .report;
    e.rect(g.note, tk.withAlpha(t.surface_inset, 230), t.radius_sm, g.box);
    if (focused) e.rect(.{ .x = g.note.x, .y = g.note.y + g.note.h - 1.5, .w = g.note.w, .h = 1.5 }, t.accent, 0, g.note);
    const txt = s.note.s();
    const inner_w = g.note.w - 14;
    if (txt.len == 0) {
        if (focused) {
            e.rect(.{ .x = g.note.x + 6, .y = g.note.y + 5, .w = 1.5, .h = 12 }, t.accent, 0, g.note);
            e.text(.micro, "What went wrong? (\u{2318}\u{21a9} sends)", g.note.x + 11, g.note.y + 15, t.text_dim, g.note);
        } else {
            e.text(.micro, "What went wrong? (\u{2318}\u{21a9} sends)", g.note.x + 6, g.note.y + 15, t.text_dim, g.note);
        }
    } else {
        const wrapped = wrapText(e, .micro, txt, inner_w);
        const vis = @min(wrapped.n, 4);
        const first = wrapped.n - vis;
        for (0..vis) |k| {
            const line = wrapped.lines[first + k];
            e.text(.micro, line, g.note.x + 6, g.note.y + 15 + @as(f32, @floatFromInt(k)) * 14, t.text_primary, g.note);
        }
        if (focused and vis > 0) {
            const last_line = wrapped.lines[wrapped.n - 1];
            const caret_x = @min(g.note.x + g.note.w - 4, g.note.x + 7 + e.measure(.micro, last_line));
            const caret_y = g.note.y + 5 + @as(f32, @floatFromInt(vis - 1)) * 14;
            e.rect(.{ .x = caret_x, .y = caret_y, .w = 1.5, .h = 12 }, t.accent, 0, g.note);
        }
    }
    v.node(.{ .dt_field = @intFromEnum(panels.Field.report) }, g.note, g.box);

    // Screenshot choices + inline Set key toggle
    v.button(e, g.panel, "Just this panel", s.screenshot and s.shot == .panel, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_panel) }, g.panel, g.box);
    v.button(e, g.window, "Whole window", s.screenshot and s.shot == .window, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_window) }, g.window, g.box);
    v.button(e, g.shot, if (s.screenshot) "[x] screenshot" else "[ ] screenshot", s.screenshot, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_shot) }, g.shot, g.box);
    v.button(e, g.key_btn, if (s.needs_key or s.key_open) "Set key" else "Key", s.needs_key or s.key_open, t.accent, g.box);
    v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_key_toggle) }, g.key_btn, g.box);

    // Optional inline ticket key row
    if (s.key_open) {
        const kfocus = v.dt.focus == .report_key;
        e.rect(g.key_field, tk.withAlpha(t.surface_inset, 230), t.radius_sm, g.box);
        if (kfocus) e.rect(.{ .x = g.key_field.x, .y = g.key_field.y + g.key_field.h - 1.5, .w = g.key_field.w, .h = 1.5 }, t.accent, 0, g.key_field);
        const ks = s.key_input.s();
        if (ks.len == 0) {
            if (kfocus) {
                e.rect(.{ .x = g.key_field.x + 6, .y = g.key_field.y + 5, .w = 1.5, .h = 12 }, t.accent, 0, g.key_field);
                e.text(.micro, "Paste tester key (3daw_\u{2026})", g.key_field.x + 11, g.key_field.y + 14.5, t.text_dim, g.key_field);
            } else {
                e.text(.micro, "Paste tester key (3daw_\u{2026})", g.key_field.x + 6, g.key_field.y + 14.5, t.text_dim, g.key_field);
            }
        } else {
            const per: usize = @max(1, @as(usize, @intFromFloat((g.key_field.w - 16) / (t.font_micro * 0.6))));
            const tail = if (ks.len > per) ks[ks.len - per ..] else ks;
            e.text(.micro, tail, g.key_field.x + 6, g.key_field.y + 14.5, t.text_primary, g.key_field);
            if (kfocus) {
                const cx = @min(g.key_field.x + g.key_field.w - 4, g.key_field.x + 7 + e.measure(.micro, tail));
                e.rect(.{ .x = cx, .y = g.key_field.y + 5, .w = 1.5, .h = 12 }, t.accent, 0, g.key_field);
            }
        }
        v.node(.{ .dt_field = @intFromEnum(panels.Field.report_key) }, g.key_field, g.box);
        const save_label = if (s.needs_key or std.mem.trim(u8, s.note.s(), " \n").len > 0) "Save & Send" else "Save key";
        v.button(e, g.key_save, save_label, true, t.accent, g.box);
        v.node(.{ .dt_btn = @intFromEnum(panels.Btn.rep_key_save) }, g.key_save, g.box);
    }

    // Status message word-wrapped across up to 2 lines (never clipped mid-sentence)
    if (s.status.len > 0) {
        const col = if (s.ok) |o| (if (o) t.state_play else t.state_record) else t.text_secondary;
        const msg = s.status.s();
        const sw = wrapText(e, .micro, msg, g.status.w);
        if (sw.n >= 1) {
            e.text(.micro, sw.lines[0], g.status.x, g.status.y + 11, col, g.box);
        }
        if (sw.n == 2) {
            e.text(.micro, sw.lines[1], g.status.x, g.status.y + 24, col, g.box);
        } else if (sw.n > 2) {
            const line1_ptr = @intFromPtr(sw.lines[1].ptr);
            const msg_ptr = @intFromPtr(msg.ptr);
            const rest = if (line1_ptr >= msg_ptr and line1_ptr <= msg_ptr + msg.len) msg[line1_ptr - msg_ptr ..] else sw.lines[1];
            vw.textFit(e, .micro, rest, g.status.x, g.status.y + 24, col, g.status.w, g.box);
        }
    }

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
    try View.put(w, first, filter, .{ .id = "report.key.toggle", .parent = "report", .role = "button", .name = if (s.needs_key or s.key_open) "Set key" else "Key", .rect = g.key_btn, .visible = true, .extra = std.fmt.bufPrint(&fb, ",\"open\":{}", .{s.key_open}) catch "", .actions = "[\"click\"]" });
    if (s.key_open) {
        try View.put(w, first, filter, .{ .id = "report.key.input", .parent = "report", .role = "textfield", .name = "Ticket key", .rect = g.key_field, .visible = true, .extra = std.fmt.bufPrint(&fb, ",\"focused\":{}", .{v.dt.focus == .report_key}) catch "", .actions = "[\"click\",\"type\",\"paste\"]" });
        try View.put(w, first, filter, .{ .id = "report.key.save", .parent = "report", .role = "button", .name = "Save & Send", .rect = g.key_save, .visible = true, .actions = "[\"click\"]" });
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
