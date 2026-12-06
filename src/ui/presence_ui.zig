//! Presence (D14, A5) and the Share / Join dialogs. Peers come in through `frame(…, presence)`
//! in model coordinates (track id + tick), so cursors land on the same musical spot whatever
//! each user's scroll/zoom. Each peer gets its token colour (presence.1..8) for cursor, name
//! chip and selection outlines (presence.outline). Idle peers draw at 40 % (instant, D36).
//! Share/Join are overlay dialogs (glass, D26) that only emit requests; the app runs collab.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const palette = @import("palette.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

/// Copies the app's presence into view-owned memory (the tree is written after the frame).
pub fn copyIn(v: *View, pres: T.Presence) void {
    _ = v.presence_arena.reset(.retain_capacity);
    const a = v.presence_arena.allocator();
    v.peers.clearRetainingCapacity();
    for (pres.peers) |pr| {
        var q = pr;
        q.name = a.dupe(u8, pr.name) catch "";
        q.selected_clips = a.dupe(core.Id, pr.selected_clips) catch &.{};
        v.peers.append(v.gpa, q) catch {};
    }
    v.presence = .{ .peers = v.peers.items, .sharing = pres.sharing, .ticket = if (pres.ticket) |tk_| a.dupe(u8, tk_) catch null else null };
}

pub fn peerColor(v: *const View, pr: *const T.Peer) tk.Rgba {
    const c = v.tok.presence[(@max(pr.color, 1) - 1) % 8];
    return if (pr.idle) tk.withAlpha(c, 102) else c;
}

pub fn local(v: *View) T.LocalPresence {
    const p = v.project orelse return .{};
    const L = v.layout();
    var out: T.LocalPresence = .{ .selected_track = v.sel_track };
    if (v.sel_clip) |c| {
        v.local_sel[0] = c;
        out.selected_clips = v.local_sel[0..1];
    }
    const x = v.pointer[0];
    const y = v.pointer[1];
    if (L.lanes.contains(x, y)) if (v.trackAtY(L, p, y)) |ti| {
        const row = v.trackRow(L, ti);
        out.cursor = .{ .track = p.tracks.items[ti].id, .tick = @max(0, v.xToTick(L, x)), .y_frac = std.math.clamp((y - row.y) / row.h, 0, 1) };
    };
    return out;
}

fn outline(e: *draw.Emitter, r: Rect, th: f32, color: tk.Rgba, clip: Rect) void {
    e.rect(.{ .x = r.x - th, .y = r.y - th, .w = r.w + 2 * th, .h = th }, color, 0, clip);
    e.rect(.{ .x = r.x - th, .y = r.y + r.h, .w = r.w + 2 * th, .h = th }, color, 0, clip);
    e.rect(.{ .x = r.x - th, .y = r.y, .w = th, .h = r.h }, color, 0, clip);
    e.rect(.{ .x = r.x + r.w, .y = r.y, .w = th, .h = r.h }, color, 0, clip);
}

pub fn emitOutlines(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const th = v.tok.presence_outline;
    for (v.presence.peers) |*pr| {
        const col = peerColor(v, pr);
        for (pr.selected_clips) |cid| {
            const loc = p.findClip(cid) orelse continue;
            const r = v.clipRect(L, loc.track, &p.tracks.items[loc.track].clips.items[loc.clip]);
            if (r.y + r.h < L.arr.y or r.y > L.arr.y + L.arr.h) continue;
            outline(e, r, th, col, L.lanes);
        }
        if (pr.selected_track) |tid| if (p.trackIndex(tid)) |ti| {
            const row = v.trackRow(L, ti);
            outline(e, .{ .x = th, .y = row.y + th, .w = Layout.header_w - 1 - 2 * th, .h = row.h - 2 * th }, th, col, L.headers);
        };
    }
}

pub fn cursorRect(v: *const View, L: Layout, p: *const core.Project, c: T.PeerCursor) ?struct { pt: [2]f32, chip_x: f32 } {
    const ti = p.trackIndex(c.track) orelse return null;
    const row = v.trackRow(L, ti);
    return .{ .pt = .{ v.tickToX(L, c.tick), row.y + c.y_frac * row.h }, .chip_x = v.tickToX(L, c.tick) + 9 };
}

fn chipRect(e: *const draw.Emitter, pt: [2]f32, name: []const u8) Rect {
    return .{ .x = pt[0] + 9, .y = pt[1] + 4, .w = e.measure(.micro, name) + 10, .h = 14 };
}

pub fn emitCursors(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    for (v.presence.peers) |*pr| {
        const c = pr.cursor orelse continue;
        const cr = cursorRect(v, L, p, c) orelse continue;
        const pt = cr.pt;
        if (!L.arr.contains(pt[0], pt[1]) or pt[0] < L.lanes.x) continue;
        const col = peerColor(v, pr);
        // arrow-ish pointer: stem + head, then the name chip (A5: name tag)
        e.rect(.{ .x = pt[0] - 1, .y = pt[1] - 1, .w = 2.5, .h = 13 }, col, 1, L.lanes);
        e.triangle(.{ .x = pt[0] - 1, .y = pt[1] - 1, .w = 9, .h = 10 }, col, L.lanes);
        const chip = chipRect(e, pt, pr.name);
        e.rect(chip, col, 3, L.arr);
        e.text(.micro, pr.name, chip.x + 5, chip.y + 10.5, tk.rgba(0, 0, 0, 255), chip);
        v.node(.{ .peer = pr.id }, chip, L.arr);
    }
}

// ------------------------------------------------------------------ transport + dialogs

pub fn shareRect(L: Layout) Rect {
    return .{ .x = L.w - 392, .y = 8, .w = 56, .h = 24 };
}
pub fn joinRect(L: Layout) Rect {
    return .{ .x = L.w - 330, .y = 8, .w = 56, .h = 24 };
}
fn avatarRect(L: Layout, k: usize) Rect {
    return .{ .x = L.w - 416 - @as(f32, @floatFromInt(k)) * 20, .y = 12, .w = 16, .h = 16 };
}

pub fn emitTransport(v: *View, e: *draw.Emitter, L: Layout) void {
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    v.button(e, shareRect(L), if (v.presence.sharing) "Sharing" else "Share", v.presence.sharing, t.accent, full);
    v.node(.share_button, shareRect(L), full);
    v.button(e, joinRect(L), "Join", false, t.accent, full);
    v.node(.join_button, joinRect(L), full);
    for (v.presence.peers, 0..) |*pr, k| {
        if (k >= 8) break;
        const r = avatarRect(L, k);
        e.rect(r, peerColor(v, pr), 8, full);
        const ini = if (pr.name.len > 0) pr.name[0..1] else "?";
        e.text(.micro, ini, r.x + 5, r.y + 11.5, tk.rgba(0, 0, 0, 255), r);
        v.node(.{ .peer = pr.id }, r, full);
    }
}

pub const DialogParts = struct { box: Rect, close: Rect, field: Rect, primary: Rect, secondary: Rect };

pub fn dialogParts(v: *const View, L: Layout) DialogParts {
    const h: f32 = if (v.dialog == .share) 230 else 160;
    const box = Rect{ .x = (L.w - 480) / 2, .y = 90, .w = 480, .h = h };
    return .{
        .box = box,
        .close = .{ .x = box.x + box.w - 30, .y = box.y + 10, .w = 20, .h = 20 },
        .field = .{ .x = box.x + 20, .y = box.y + 50, .w = box.w - 40, .h = if (v.dialog == .share) 64 else 28 },
        .primary = .{ .x = box.x + box.w - 140, .y = box.y + box.h - 40, .w = 120, .h = 26 },
        .secondary = .{ .x = box.x + box.w - 272, .y = box.y + box.h - 40, .w = 120, .h = 26 },
    };
}

pub fn emitDialog(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.dialog == .none) return;
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    const D = dialogParts(v, L);
    v.node(.overlay_backdrop, full, full);
    palette.glass(v, e, D.box, full);
    v.node(.dialog, D.box, full);
    v.button(e, D.close, "x", false, t.accent, D.box);
    v.node(.dialog_close, D.close, D.box);
    var buf: [96]u8 = undefined;
    switch (v.dialog) {
        .share => {
            e.text(.sm, "Share this session", D.box.x + 20, D.box.y + 28, t.text_primary, D.box);
            e.rect(D.field, tk.withAlpha(t.surface_inset, 200), t.radius_md, D.box);
            if (v.presence.sharing) {
                const tkt = v.presence.ticket orelse "Creating link...";
                // wrap the ticket into up to 4 lines
                const per: usize = @max(1, @as(usize, @intFromFloat((D.field.w - 16) / (t.font_micro * 0.62))));
                var i: usize = 0;
                var line: usize = 0;
                while (i < tkt.len and line < 4) : (line += 1) {
                    const end = @min(tkt.len, i + per);
                    e.text(.micro, tkt[i..end], D.field.x + 8, D.field.y + 14 + @as(f32, @floatFromInt(line)) * 13, t.text_primary, D.field);
                    i = end;
                }
                v.button(e, D.primary, "Copy link", false, t.accent, D.box);
                v.node(.dialog_copy, D.primary, D.box);
                v.button(e, D.secondary, "Stop sharing", false, t.accent, D.box);
                v.node(.dialog_stop, D.secondary, D.box);
            } else {
                e.text(.micro, "Start sharing to get a link others paste into Join.", D.field.x + 8, D.field.y + 18, t.text_secondary, D.field);
                v.button(e, D.primary, "Start sharing", true, t.accent, D.box);
                v.node(.dialog_start, D.primary, D.box);
            }
            v.node(.dialog_field, D.field, D.box);
            const who = std.fmt.bufPrint(&buf, "{d} connected", .{v.presence.peers.len}) catch "";
            e.text(.micro, who, D.box.x + 20, D.primary.y + 17, t.text_secondary, D.box);
            for (v.presence.peers, 0..) |*pr, k| {
                if (k >= 6) break;
                const r = Rect{ .x = D.box.x + 96 + @as(f32, @floatFromInt(k)) * 18, .y = D.primary.y + 5, .w = 14, .h = 14 };
                e.rect(r, peerColor(v, pr), 7, D.box);
            }
        },
        .join => {
            e.text(.sm, "Join a session", D.box.x + 20, D.box.y + 28, t.text_primary, D.box);
            e.rect(D.field, tk.withAlpha(t.surface_inset, 200), t.radius_md, D.box);
            const s = v.join_text[0..v.join_len];
            if (s.len == 0) {
                e.text(.sm, "Paste a ticket (Cmd+V)", D.field.x + 8, D.field.y + 18, t.text_dim, D.field);
            } else {
                // show the tail so the caret stays visible
                const per: usize = @max(1, @as(usize, @intFromFloat((D.field.w - 24) / (t.font_sm * 0.58))));
                const tail = if (s.len > per) s[s.len - per ..] else s;
                e.text(.sm, tail, D.field.x + 8, D.field.y + 18, t.text_primary, D.field);
                e.rect(.{ .x = D.field.x + 9 + e.measure(.sm, tail), .y = D.field.y + 6, .w = 1.5, .h = D.field.h - 12 }, t.accent, 0, D.field);
            }
            v.node(.dialog_field, D.field, D.box);
            v.button(e, D.primary, "Join", s.len > 0, t.accent, D.box);
            v.node(.dialog_join, D.primary, D.box);
            v.button(e, D.secondary, "Cancel", false, t.accent, D.box);
            v.node(.dialog_close, D.secondary, D.box);
        },
        .none => {},
    }
}

fn doJoin(v: *View) void {
    if (v.join_len == 0) return;
    const a = v.arenas[v.arena_in].allocator();
    const ticket = a.dupe(u8, v.join_text[0..v.join_len]) catch return;
    v.req(.{ .join = .{ .ticket = ticket } });
    v.dialog = .none;
}

pub fn pointerDown(v: *View, target: vw.Target) void {
    switch (target) {
        .share_button => {
            v.dialog = .share;
            palette.close(v);
        },
        .join_button => {
            v.dialog = .join;
            v.join_len = 0;
            palette.close(v);
        },
        .dialog_close => v.dialog = .none,
        .dialog_start => v.req(.share),
        .dialog_stop => {
            v.req(.leave_session);
            v.dialog = .none;
        },
        .dialog_copy => if (v.presence.ticket) |t| {
            const a = v.arenas[v.arena_in].allocator();
            v.req(.{ .copy_text = .{ .text = a.dupe(u8, t) catch return } });
        },
        .dialog_join => doJoin(v),
        .peer => |id| { // reveal that peer's cursor
            const p = v.project orelse return;
            for (v.presence.peers) |pr| if (pr.id == id) if (pr.cursor) |c| if (p.trackIndex(c.track)) |ti| {
                const L = v.layout();
                v.scroll_y = @max(0, @as(f32, @floatFromInt(ti)) * L.track_h - L.arr.h / 2);
                v.scroll_x = @max(0, @as(f32, @floatCast(@as(f64, @floatFromInt(c.tick)) / @as(f64, @floatFromInt(core.time.ticks_per_quarter)))) * v.ppq - L.lanes.w / 3);
            };
        },
        else => {},
    }
}

pub fn dialogKey(v: *View, k: T.Key, mods: T.Mods) void {
    switch (k) {
        .escape => v.dialog = .none,
        .enter => if (v.dialog == .join) doJoin(v),
        .backspace, .delete => if (v.dialog == .join) {
            if (mods.cmd or mods.alt) v.join_len = 0 else v.join_len -|= 1;
        },
        else => {},
    }
}

pub fn joinText(v: *View, s: []const u8) void {
    for (s) |ch| {
        if (ch <= 0x20 or ch == 0x7f) continue; // tickets have no whitespace; pasted newlines drop
        if (v.join_len >= v.join_text.len) break;
        v.join_text[v.join_len] = ch;
        v.join_len += 1;
    }
}

// ------------------------------------------------------------------ tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    var b1: [256]u8 = undefined;
    var b2: [1024]u8 = undefined;
    var idb: [64]u8 = undefined;
    const F = std.fmt.bufPrint;
    const put = View.put;
    try put(w, first, filter, .{ .id = "transport.share", .parent = "transport", .role = "button", .name = "Share", .rect = shareRect(L), .visible = true, .extra = try F(&b1, ",\"checked\":{}", .{v.presence.sharing}), .actions = "[\"click\"]" });
    try put(w, first, filter, .{ .id = "transport.join", .parent = "transport", .role = "button", .name = "Join", .rect = joinRect(L), .visible = true, .actions = "[\"click\"]" });
    const e = draw.Emitter{ .out = &.{}, .s = v.scale, .glyphs = v.glyphs, .face_pt = .{ v.tok.font_sm, v.tok.font_xs, v.tok.font_micro, v.tok.font_xl } };
    for (v.presence.peers) |*pr| {
        var r = Rect{};
        var shown = false;
        if (pr.cursor) |c| if (cursorRect(v, L, p, c)) |cr| {
            r = chipRect(&e, cr.pt, pr.name);
            shown = L.arr.contains(cr.pt[0], cr.pt[1]) and cr.pt[0] >= L.lanes.x;
        };
        var vb: std.Io.Writer = .fixed(&b2);
        try vb.print("{{\"color\":\"presence.{d}\"", .{pr.color});
        if (pr.cursor) |c| try vb.print(",\"cursor\":{{\"track\":\"arrangement.track.{d}\",\"tick\":{d}}}", .{ c.track, c.tick });
        try vb.writeAll(",\"selected_clips\":[");
        for (pr.selected_clips, 0..) |cid, i| try vb.print("{s}{d}", .{ if (i == 0) "" else ",", cid });
        try vb.writeAll("]}");
        try put(w, first, filter, .{ .id = try F(&idb, "presence.peer.{d}", .{pr.id}), .parent = "app", .role = "presence", .name = pr.name, .rect = r, .visible = shown, .extra = try F(&b1, ",\"idle\":{}", .{pr.idle}), .value = vb.buffered(), .actions = "[\"click\"]" });
    }
    if (v.dialog == .none) return;
    const D = dialogParts(v, L);
    const did = if (v.dialog == .share) "dialog.share" else "dialog.join";
    try put(w, first, filter, .{ .id = did, .parent = "app", .role = "dialog", .name = if (v.dialog == .share) "Share this session" else "Join a session", .rect = D.box, .visible = true, .extra = try F(&b1, ",\"sharing\":{}", .{v.presence.sharing}) });
    try put(w, first, filter, .{ .id = try F(&idb, "{s}.close", .{did}), .parent = did, .role = "button", .name = "Close", .rect = D.close, .visible = true, .actions = "[\"click\"]" });
    if (v.dialog == .share) {
        var vb: std.Io.Writer = .fixed(&b2);
        try vb.writeAll("{\"current\":");
        try View.jsonStrPub(&vb, v.presence.ticket orelse "");
        try vb.writeAll("}");
        try put(w, first, filter, .{ .id = "dialog.share.ticket", .parent = did, .role = "text", .name = "Ticket", .rect = D.field, .visible = true, .value = vb.buffered() });
        if (v.presence.sharing) {
            try put(w, first, filter, .{ .id = "dialog.share.copy", .parent = did, .role = "button", .name = "Copy link", .rect = D.primary, .visible = true, .actions = "[\"click\"]" });
            try put(w, first, filter, .{ .id = "dialog.share.stop", .parent = did, .role = "button", .name = "Stop sharing", .rect = D.secondary, .visible = true, .actions = "[\"click\"]" });
        } else try put(w, first, filter, .{ .id = "dialog.share.start", .parent = did, .role = "button", .name = "Start sharing", .rect = D.primary, .visible = true, .actions = "[\"click\"]" });
    } else {
        var vb: std.Io.Writer = .fixed(&b2);
        try vb.writeAll("{\"current\":");
        try View.jsonStrPub(&vb, v.join_text[0..v.join_len]);
        try vb.writeAll("}");
        try put(w, first, filter, .{ .id = "dialog.join.field", .parent = did, .role = "textfield", .name = "Ticket", .rect = D.field, .visible = true, .extra = ",\"focused\":true", .value = vb.buffered(), .actions = "[\"type\",\"paste\"]" });
        try put(w, first, filter, .{ .id = "dialog.join.join", .parent = did, .role = "button", .name = "Join", .rect = D.primary, .visible = true, .extra = try F(&b1, ",\"enabled\":{}", .{v.join_len > 0}), .actions = "[\"click\"]" });
    }
}
