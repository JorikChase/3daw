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
    var chat: []T.ChatLine = &.{};
    if (a.alloc(T.ChatLine, pres.chat.len)) |c| chat = c else |_| {}
    for (chat, pres.chat[0..chat.len]) |*d, c| d.* = .{ .name = a.dupe(u8, c.name) catch "", .color = c.color, .mine = c.mine, .ts_ms = c.ts_ms, .text = a.dupe(u8, c.text) catch "" };
    var q = pres;
    q.peers = v.peers.items;
    q.ticket = if (pres.ticket) |tk_| a.dupe(u8, tk_) catch null else null;
    q.media = a.dupe(T.MediaWait, pres.media) catch &.{};
    q.chat = chat;
    q.notes = a.dupe(u8, pres.notes) catch "";
    q.notes_by = a.dupe(u8, pres.notes_by) catch "";
    v.presence = q;
    if (v.follow) |f| {
        var still = false;
        for (v.peers.items) |pr| still = still or pr.id == f;
        if (!still) v.follow = null; // the followed peer left
    }
}

pub fn peerColor(v: *const View, pr: *const T.Peer) tk.Rgba {
    const c = v.tok.presence[(@max(pr.color, 1) - 1) % 8];
    return if (pr.idle) tk.withAlpha(c, 102) else c;
}

pub fn local(v: *View) T.LocalPresence {
    const p = v.project orelse return .{};
    const L = v.layout();
    var out: T.LocalPresence = .{ .selected_track = v.sel_track };
    var n: usize = 0;
    if (v.sel_clip) |c| {
        v.local_sel[n] = c;
        n += 1;
    }
    if (v.sess.sel != 0 and n < v.local_sel.len) {
        v.local_sel[n] = v.sess.sel; // the selected session slot's clip
        n += 1;
    }
    for (v.pr.sel.keys()) |nid| { // selected notes in the piano roll
        if (n == v.local_sel.len) break;
        v.local_sel[n] = nid;
        n += 1;
    }
    out.selected_clips = v.local_sel[0..n];
    out.focus_clip = if (v.bottom == .piano) v.pr.sel_clip else null;
    out.editor = @import("collab_ui.zig").localEditor(v);
    if (L.lanes.w > 0) out.view = .{
        .start = @max(0, v.xToTick(L, L.lanes.x)),
        .end = @max(0, v.xToTick(L, L.lanes.x + L.lanes.w)),
        .track = if (v.trackAtY(L, p, L.arr.y + 1)) |ti| p.tracks.items[ti].id else null,
        .ppq = v.ppq,
    };
    const x = v.pointer[0];
    const y = v.pointer[1];
    if (L.lanes.contains(x, y)) if (v.trackAtY(L, p, y)) |ti| {
        const row = v.trackRow(L, ti);
        out.cursor = .{ .track = p.tracks.items[ti].id, .tick = @max(0, v.xToTick(L, x)), .y_frac = std.math.clamp((y - row.y) / row.h, 0, 1) };
    };
    return out;
}

pub fn outline(e: *draw.Emitter, r: Rect, th: f32, color: tk.Rgba, clip: Rect) void {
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
            const r = @import("collab_ui.zig").anyClipRect(v, L, p, cid) orelse continue;
            if (r.y + r.h < L.arr.y or r.y > L.arr.y + L.arr.h) continue;
            outline(e, r, th, col, L.lanes);
        }
        if (pr.selected_track) |tid| if (p.trackIndex(tid)) |ti| {
            const row = v.trackRow(L, ti);
            outline(e, .{ .x = L.headers.x + th, .y = row.y + th, .w = L.headers.w - 1 - 2 * th, .h = row.h - 2 * th }, th, col, L.headers);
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
    return .{ .x = L.top.x + L.top.w - 392, .y = L.top.y + @round((L.top.h - 24) / 2), .w = 56, .h = 24 };
}
pub fn joinRect(L: Layout) Rect {
    return .{ .x = L.top.x + L.top.w - 330, .y = L.top.y + @round((L.top.h - 24) / 2), .w = 56, .h = 24 };
}
pub fn avatarRect(L: Layout, k: usize) Rect {
    return .{ .x = L.top.x + L.top.w - 416 - @as(f32, @floatFromInt(k)) * 20, .y = L.top.y + @round((L.top.h - 16) / 2), .w = 16, .h = 16 };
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
        if (v.follow == pr.id) e.rect(.{ .x = r.x - 2, .y = r.y - 2, .w = r.w + 4, .h = r.h + 4 }, t.text_primary, 10, full);
        e.rect(r, peerColor(v, pr), 8, full);
        const ini = if (pr.name.len > 0) pr.name[0..1] else "?";
        e.text(.micro, ini, r.x + 5, r.y + 11.5, tk.rgba(0, 0, 0, 255), r);
        v.node(.{ .peer = pr.id }, r, full);
    }
    @import("collab_ui.zig").emitTopBar(v, e, L);
}

const wg = @import("layout/widgets.zig");

const TicketCtx = struct { v: *const View, share: bool };
/// Field contents: the share ticket wrapped into up to 4 lines (no spaces to wrap at), or the
/// join text's tail with a static caret (D36).
fn drawTicket(ctx: ?*const anyopaque, e: *draw.Emitter, f: Rect, _: Rect) void {
    const c: *const TicketCtx = @ptrCast(@alignCast(ctx));
    const v = c.v;
    const t = &v.tok;
    e.rect(f, tk.withAlpha(t.surface_inset, 200), t.radius_md, f);
    if (c.share) {
        if (!v.presence.sharing) {
            e.text(.micro, "Start sharing to get a link others paste into Join.", f.x + 8, f.y + 18, t.text_secondary, f);
            return;
        }
        const tkt = v.presence.ticket orelse "Creating link...";
        const per: usize = @max(1, @as(usize, @intFromFloat((f.w - 16) / (t.font_micro * 0.62))));
        var i: usize = 0;
        var line: usize = 0;
        while (i < tkt.len and line < 4) : (line += 1) {
            const end = @min(tkt.len, i + per);
            e.text(.micro, tkt[i..end], f.x + 8, f.y + 14 + @as(f32, @floatFromInt(line)) * 13, t.text_primary, f);
            i = end;
        }
        return;
    }
    const s = v.join_text[0..v.join_len];
    if (s.len == 0) return e.text(.sm, "Paste a ticket (Cmd+V)", f.x + 8, f.y + 18, t.text_dim, f);
    const per: usize = @max(1, @as(usize, @intFromFloat((f.w - 24) / (t.font_sm * 0.58))));
    const tail = if (s.len > per) s[s.len - per ..] else s;
    e.text(.sm, tail, f.x + 8, f.y + 18, t.text_primary, f);
    e.rect(.{ .x = f.x + 9 + e.measure(.sm, tail), .y = f.y + 6, .w = 1.5, .h = f.h - 12 }, t.accent, 0, f);
}

const GlassCtx = struct { v: *const View, full: Rect };
fn drawGlass(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, _: Rect) void {
    const c: *const GlassCtx = @ptrCast(@alignCast(ctx));
    palette.glass(c.v, e, r, c.full);
}

/// Share / Join on the D55 kit: backdrop root, a floating glass box (480 wide, 90 from the top),
/// title, field, and a bottom row (peers | secondary, primary). Ids as before (MCP).
pub fn emitDialog(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.dialog != .share and v.dialog != .join) return; // .chat: collab_ui.emitChat
    const t = &v.tok;
    const k = &v.lk;
    const full = Rect{ .w = L.w, .h = L.h };
    const share = v.dialog == .share;
    const did = if (share) "dialog.share" else "dialog.join";
    const btn = struct {
        fn f(kk: *vw.LK, tt: *const tk.Tokens, id: []const u8, tag: vw.Target, name: []const u8, states: []const u8, on: bool) void {
            wg.button(kk, tt, vw.LK.Opts{ .id = id, .tag = tag, .role = "button", .name = name, .states = states, .actions = "[\"click\"]", .w = .fixed, .wv = 120, .h = .fixed, .hv = 26 }, name, on, tt.accent);
        }
    }.f;
    _ = k.begin(full, full);
    {
        k.box(.{ .tag = .overlay_backdrop, .w = .grow, .h = .grow });
        defer k.end();
        k.box(.{
            .id = did,
            .tag = .dialog,
            .role = "dialog",
            .name = if (share) "Share this session" else "Join a session",
            .states = k.fmt(",\"sharing\":{}", .{v.presence.sharing}),
            .dir = .column,
            .pad = .{ .l = 20, .r = 20, .t = 14, .b = 14 },
            .gap = 6,
            .w = .fixed,
            .wv = 480,
            .h = .fixed,
            .hv = if (share) 230 else 160,
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0.5, 0 }, .offset = .{ 0, 90 }, .z = 20, .capture = true },
            .custom = drawGlass,
            .custom_ctx = k.keep(GlassCtx, .{ .v = v, .full = full }),
        });
        defer k.end();
        wg.button(k, t, vw.LK.Opts{ .id = k.fmt("{s}.close", .{did}), .tag = .dialog_close, .role = "button", .name = "Close", .actions = "[\"click\"]", .w = .fixed, .wv = 20, .h = .fixed, .hv = 20, .floating = .{ .parent_anchor = .{ 1, 0 }, .self_anchor = .{ 1, 0 }, .offset = .{ -10, 10 }, .z = 21 } }, "x", false, t.accent);
        k.box(.{ .w = .grow, .h = .fixed, .hv = 30, .cross = .center });
        k.text(if (share) "Share this session" else "Join a session", .{ .face = .sm, .color = t.text_primary });
        k.end();
        const val = blk: {
            var w: std.Io.Writer.Allocating = .init(k.arena.allocator());
            w.writer.writeAll("{\"current\":") catch {};
            View.jsonStrPub(&w.writer, if (share) v.presence.ticket orelse "" else v.join_text[0..v.join_len]) catch {};
            w.writer.writeAll("}") catch {};
            break :blk w.written();
        };
        const fctx = k.keep(TicketCtx, .{ .v = v, .share = share });
        if (share)
            k.leaf(.{ .id = "dialog.share.ticket", .tag = .dialog_field, .role = "text", .name = "Ticket", .value = val, .w = .grow, .h = .fixed, .hv = 64, .custom = drawTicket, .custom_ctx = fctx })
        else
            k.leaf(.{ .id = "dialog.join.field", .tag = .dialog_field, .role = "textfield", .name = "Ticket", .states = ",\"focused\":true", .value = val, .actions = "[\"type\",\"paste\"]", .w = .grow, .h = .fixed, .hv = 28, .custom = drawTicket, .custom_ctx = fctx });
        k.leaf(.{ .h = .grow });
        k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 12, .cross = .center });
        defer k.end();
        if (share) {
            k.text(k.fmt("{d} connected", .{v.presence.peers.len}), .{ .face = .micro, .color = t.text_secondary });
            k.box(.{ .gap = 4, .cross = .center });
            for (v.presence.peers, 0..) |*pr, i| {
                if (i >= 6) break;
                k.leaf(.{ .w = .fixed, .wv = 14, .h = .fixed, .hv = 14, .custom = wg.drawDot, .custom_ctx = k.keep(wg.DotCtx, .{ .color = peerColor(v, pr), .size = 14 }) });
            }
            k.end();
        }
        k.leaf(.{ .w = .grow });
        if (share and v.presence.sharing) {
            btn(k, t, "dialog.share.stop", .dialog_stop, "Stop sharing", "", false);
            btn(k, t, "dialog.share.copy", .dialog_copy, "Copy link", "", false);
        } else if (share) {
            btn(k, t, "dialog.share.start", .dialog_start, "Start sharing", "", true);
        } else {
            btn(k, t, "dialog.join.cancel", .dialog_close, "Cancel", "", false);
            btn(k, t, "dialog.join.join", .dialog_join, "Join", k.fmt(",\"enabled\":{}", .{v.join_len > 0}), v.join_len > 0);
        }
    }
    k.finish();
    k.emit(e, v.kitSink());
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
        else => {},
    }
}

pub fn dialogKey(v: *View, k: T.Key, mods: T.Mods) void {
    if (v.dialog == .chat) return @import("collab_ui.zig").key(v, k, mods);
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
    var b2: [2048]u8 = undefined;
    var idb: [64]u8 = undefined;
    const F = std.fmt.bufPrint;
    const put = View.put;
    try put(w, first, filter, .{ .id = "transport.share", .parent = "transport", .role = "button", .name = "Share", .rect = shareRect(L), .visible = true, .extra = try F(&b1, ",\"checked\":{}", .{v.presence.sharing}), .actions = "[\"click\"]" });
    try put(w, first, filter, .{ .id = "transport.join", .parent = "transport", .role = "button", .name = "Join", .rect = joinRect(L), .visible = true, .actions = "[\"click\"]" });
    try @import("collab_ui.zig").writeTree(v, w, first, filter, L);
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
        try vb.writeAll("]");
        if (pr.selected_track) |st| try vb.print(",\"selected_track\":{d}", .{st});
        if (pr.playhead) |ph| try vb.print(",\"playhead\":{d},\"playing\":{}", .{ ph, pr.playing });
        if (pr.view) |pv| try vb.print(",\"view\":{{\"start\":{d},\"end\":{d},\"ppq\":{d:.3}}}", .{ pv.start, pv.end, pv.ppq });
        try vb.print(",\"editor\":\"{s}\",\"following\":{}", .{ @tagName(pr.editor), v.follow == pr.id });
        if (pr.focus_clip) |fc| try vb.print(",\"focus_clip\":{d}", .{fc});
        try vb.writeAll("}");
        try put(w, first, filter, .{ .id = try F(&idb, "presence.peer.{d}", .{pr.id}), .parent = "app", .role = "presence", .name = pr.name, .rect = r, .visible = shown, .extra = try F(&b1, ",\"idle\":{}", .{pr.idle}), .value = vb.buffered(), .actions = "[\"click\"]" });
    }
}
