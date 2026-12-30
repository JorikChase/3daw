//! Presence (D14, A5) and the Share / Join dialogs. Peers come in through `frame(…, presence)`
//! in model coordinates (track id + tick), so cursors land on the same musical spot whatever
//! each user's scroll/zoom. Each peer gets its token colour (presence.1..8) for cursor, name
//! chip and selection outlines (presence.outline). Idle peers draw at 40 % (instant, D36).
//! Share/Join are overlay dialogs (glass, D26) that only emit requests; the app runs collab.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const fglass = @import("float_glass.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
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
        e.text(.micro, pr.name, chip.x + 5, chip.y + 10.5, vw.inkOn(&v.tok, col), chip);
        v.node(.{ .peer = pr.id }, chip, L.arr);
    }
}

// ------------------------------------------------------------------ transport + dialogs

/// D103: the one collaboration button (where Share and Join sat).
pub fn collabRect(L: Layout) Rect {
    return .{ .x = L.top.x + L.top.w - @as(f32, if (vw.compactTop(L)) 260 else 392), .y = L.top.y + @round((L.top.h - 24) / 2), .w = 56, .h = 24 };
}
/// D199: 1-click Update pill left of Collab, shown only while a pre-staged update is `.ready`.
pub fn updateRect(L: Layout) Rect {
    const c = collabRect(L);
    return .{ .x = c.x - 66, .y = c.y, .w = 60, .h = 24 };
}
/// Left edge of the top bar's right-hand controls (views stop their labels before it).
pub const shareRect = collabRect;
/// D106: the Settings dropdown button, right of Collab.
pub fn settingsRect(L: Layout) Rect {
    return .{ .x = L.top.x + L.top.w - @as(f32, if (vw.compactTop(L)) 198 else 330), .y = L.top.y + @round((L.top.h - 24) / 2), .w = 30, .h = 24 };
}
/// Where a dropdown `w` wide opens under the bar button `r`: its top touches the bar (the
/// button's own bottom when `r` is not in the top bar), its left edge on the button's left
/// edge, or its right edge on the button's right edge when it would leave the window. Deeper
/// cascades flip side at the window edge on their own (`ctx_menu.levelRect`). Before, the
/// list was pushed left to leave room for three cascades and opened far from its button.
pub fn dropAt(v: *const View, r: Rect, w: f32) [2]f32 {
    const L = v.layout();
    const in_top = r.y >= L.top.y and r.y + r.h <= L.top.y + L.top.h + 0.5;
    const y = if (in_top) L.top.y + L.top.h else r.y + r.h;
    const x = if (r.x + w <= v.w - 4) r.x else r.x + r.w - w;
    return .{ @max(4, x), y };
}

/// `dropAt` for a list menu, opened with `ctx_menu.open`.
pub fn openDrop(v: *View, panel: @import("ctx_menu.zig").Panel, area: u16, r: Rect) void {
    const p = dropAt(v, r, @import("ctx_menu.zig").list_w);
    @import("ctx_menu.zig").open(v, panel, area, p[0], p[1]);
}

/// R25 / D122: the workspace menu button (every workspace and look), right of Settings.
pub fn layoutsRect(L: Layout) Rect {
    const s = settingsRect(L);
    return .{ .x = s.x + s.w + 4, .y = s.y, .w = 30, .h = 24 };
}
pub fn avatarRect(L: Layout, k: usize) Rect {
    return .{ .x = L.top.x + L.top.w - @as(f32, if (vw.compactTop(L)) 284 else 416) - @as(f32, @floatFromInt(k)) * 20, .y = L.top.y + @round((L.top.h - 16) / 2), .w = 16, .h = 16 };
}

pub fn emitTransport(v: *View, e: *draw.Emitter, L: Layout) void {
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    // D199: 1-click "Update" pill once a background-staged update is ready to swap & resume
    if (v.status.update.phase == .ready) {
        const ur = updateRect(L);
        v.button(e, ur, "Update", true, t.accent, full);
        v.node(.update_button, ur, full);
    }
    // D103: one Collab control. Not connected: a two-people icon. Connected: the peers' colours.
    const cr = collabRect(L);
    const sharing = v.presence.sharing;
    v.button(e, cr, "", sharing or v.dialog == .collab, t.accent, full);
    const ic = iconColor(v, sharing or v.dialog == .collab);
    if (sharing and v.presence.peers.len > 0) {
        const n = @min(v.presence.peers.len, 4);
        const x0 = cr.x + (cr.w - @as(f32, @floatFromInt(n)) * 9 - 3) / 2;
        for (v.presence.peers[0..n], 0..) |*pr, k| e.rect(.{ .x = x0 + @as(f32, @floatFromInt(k)) * 9, .y = cr.y + 8, .w = 8, .h = 8 }, peerColor(v, pr), 4, full);
    } else {
        // Two crisp person silhouettes (head + shoulders), 19 × 12 pt centered (6 pt top/bottom inset)
        const cx = cr.x + cr.w / 2;
        const cy = cr.y + cr.h / 2;
        e.rect(.{ .x = cx - 7.75, .y = cy - 6, .w = 5, .h = 5 }, ic, 2.5, full);
        e.rect(.{ .x = cx - 9.5, .y = cy + 0.5, .w = 8.5, .h = 5.5 }, ic, 2.75, full);
        e.rect(.{ .x = cx + 2.75, .y = cy - 6, .w = 5, .h = 5 }, ic, 2.5, full);
        e.rect(.{ .x = cx + 1.0, .y = cy + 0.5, .w = 8.5, .h = 5.5 }, ic, 2.75, full);
        if (sharing) e.rect(.{ .x = cx + 12, .y = cy - 7, .w = 5, .h = 5 }, t.state_play, 2.5, full); // live, alone
    }
    v.node(.collab_button, cr, full);
    // D106: Settings dropdown (a gear)
    const sr = settingsRect(L);
    const open = v.ctx.open and v.ctx.panel == .settings;
    v.button(e, sr, "", open, t.accent, full);
    gear(e, sr.x + sr.w / 2, sr.y + sr.h / 2, iconColor(v, open), full);
    // D112: a quiet dot while an update waits (Settings ▸ Updates); no popup
    if (@import("settings_menu.zig").updateBadge(v)) e.rect(.{ .x = sr.x + sr.w - 8, .y = sr.y + 4, .w = 5, .h = 5 }, t.accent, 2.5, full);
    v.node(.settings_button, sr, full);
    // R25 / D122 / D204: unified Layout & Look Studio (left-click) + quick workspaces menu (right-click)
    const lr = layoutsRect(L);
    const lopen = v.dialog == .layout_look or (v.ctx.open and v.ctx.panel == .layouts);
    v.button(e, lr, "", lopen, t.accent, full);
    const lc = iconColor(v, lopen);
    for (0..4) |q| e.rect(.{ .x = lr.x + 8 + @as(f32, @floatFromInt(q % 2)) * 8, .y = lr.y + 5 + @as(f32, @floatFromInt(q / 2)) * 8, .w = 6, .h = 6 }, lc, 1, full);
    v.node(.layouts_button, lr, full);
    @import("guide_ui.zig").emitButton(v, e, L); // D166: ? (Report a problem, guides)
    @import("file_menu_ui.zig").emitButton(v, e, L); // D177 J2: File
    @import("edit_menu_ui.zig").emitButton(v, e, L); // D177 J2: Edit (Undo by mouse)
    @import("topbar_nav_ui.zig").emit(v, e, L); // D202: Track, View, compact preset buttons
    for (v.presence.peers, 0..) |*pr, k| {
        if (k >= 8) break;
        const r = avatarRect(L, k);
        if (v.follow == pr.id) e.rect(.{ .x = r.x - 2, .y = r.y - 2, .w = r.w + 4, .h = r.h + 4 }, t.text_primary, 10, full);
        e.rect(r, peerColor(v, pr), 8, full);
        const ini = if (pr.name.len > 0) pr.name[0..1] else "?";
        e.text(.micro, ini, r.x + 5, r.y + 11.5, vw.inkOn(t, peerColor(v, pr)), r);
        v.node(.{ .peer = pr.id }, r, full);
    }
    @import("collab_ui.zig").emitTopBar(v, e, L);
}

fn iconColor(v: *const View, on: bool) tk.Rgba {
    const t = &v.tok;
    if (on) return vw.inkOn(t, t.accent);
    return if (t.control_text != 0) t.control_text else t.text_secondary;
}

/// A crisp hollow gear (~13.8 × 13.8 pt, ≥ 5 pt inset on 30×24 buttons): ring + 6 radial teeth.
fn gear(e: *draw.Emitter, cx: f32, cy: f32, c: tk.Rgba, clip: Rect) void {
    prim.shape(e, .{ .x = cx - 5, .y = cy - 5, .w = 10, .h = 10 }, c, .{ .corner = @splat(.round), .size = @splat(5), .stroke = 2.2 }, clip);
    prim.arc(e, cx, cy, 5.9, 0, 5.0 * std.math.pi / 3.0, c, .{ .thickness = 1.2, .tick_step = std.math.pi / 3.0, .tick_w = 2.0 }, clip);
}

/// D96 dwell tooltip: a control's name appears when the pointer rests on it (or keyboard focus
/// sits on it) for about 0.4 s of frames, and goes when the pointer moves. The text is the
/// control's own tree name (what MCP and screen readers get), looked up once per dwell, so every
/// control has one without a table; `dwellText` overrides it where a longer hint helps. MCP
/// reads the shown tip as the node "tooltip".
pub fn emitDwell(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const kb = v.focus_visible and v.focus != .none;
    const tgt = if (kb) v.focus else v.hitTest(v.pointer[0], v.pointer[1]);
    const d = &v.dwell;
    const still = std.meta.eql(tgt, d.target) and (kb or (d.x == v.pointer[0] and d.y == v.pointer[1]));
    if (still) d.frames +|= 1 else d.* = .{ .target = tgt, .x = v.pointer[0], .y = v.pointer[1], .keyboard = kb };
    d.rect = .{};
    if (d.frames < dwell_frames or v.dialog != .none or v.ctx.open or tgt == .none) return;
    if (d.frames == dwell_frames) {
        d.len = 0;
        if (dwellText(v, tgt)) |text| {
            const n = @min(text.len, d.text.len);
            @memcpy(d.text[0..n], text[0..n]);
            d.len = n;
        } else if (treeName(v, p, tgt, &d.text)) |text| d.len = text.len;
    }
    if (d.len == 0) return;
    const text = d.text[0..d.len];
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    const w = @min(e.measure(.xs_medium, text) + 18, L.w - 8);
    // under the pointer, or under the focused control; kept inside the window
    var ax = v.pointer[0] + 4;
    var ay = v.pointer[1] + 18;
    if (kb) if (v.findNode(tgt)) |n| {
        ax = n.rect.x;
        ay = n.rect.y + n.rect.h + 4;
    };
    const r = Rect{ .x = std.math.clamp(ax, 4, @max(4, L.w - w - 4)), .y = if (ay + 24 > L.h) @max(0, ay - 44) else ay, .w = w, .h = 20 };
    d.rect = r;
    if (!fglass.list(v, e, r, 3, t.surface_raised)) e.rect(r, t.surface_raised, 3, full); // D187: Clear glass tooltip
    vw.textFit(e, .xs_medium, text, r.x + 8, r.y + 14, t.text_primary, w - 16, full);
    fglass.end(e);
}

/// Frames a pointer (or focus) rests before the tip shows: about 0.4 s at 60 Hz.
pub const dwell_frames: u32 = 24;

/// The control's name from the MCP tree ("name" of its node), or null when it has none.
fn treeName(v: *const View, p: *const core.Project, tgt: vw.Target, out: *[96]u8) ?[]const u8 {
    var ib: [128]u8 = undefined;
    const id = @import("states_ui.zig").treeId(v, tgt, &ib);
    if (id.len == 0) return null;
    var aw: std.Io.Writer.Allocating = .init(v.gpa);
    defer aw.deinit();
    v.writeTree(&aw.writer, p, .{ .root = id }) catch return null;
    const json = aw.written();
    var kb: [160]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "\"id\":\"{s}\"", .{id}) catch return null;
    const at_id = std.mem.indexOf(u8, json, key) orelse return null;
    const obj_end = std.mem.indexOfScalarPos(u8, json, at_id, '}') orelse json.len;
    // controls only: content (clips, notes) and containers show their own names or need none
    const rk = "\"role\":\"";
    if (std.mem.indexOfPos(u8, json[0..obj_end], at_id, rk)) |at_role| {
        const rs = at_role + rk.len;
        const re = std.mem.indexOfScalarPos(u8, json, rs, '"') orelse rs;
        const role = json[rs..re];
        for ([_][]const u8{ "clip", "midi_clip", "device", "note", "grid", "lane", "track", "track_header", "area", "panel", "region", "window", "group", "list", "editor", "scroll_area", "ruler", "toolbar" }) |skip|
            if (std.mem.eql(u8, role, skip)) return null;
    }
    const nk = "\"name\":\"";
    const at_name = std.mem.indexOfPos(u8, json[0..obj_end], at_id, nk) orelse return null;
    var i = at_name + nk.len;
    var n: usize = 0;
    while (i < json.len and json[i] != '"' and n < out.len) : (i += 1) {
        if (json[i] == '\\' and i + 1 < json.len) i += 1;
        out[n] = json[i];
        n += 1;
    }
    return if (n == 0) null else out[0..n];
}

pub fn dwellText(v: *const View, tgt: vw.Target) ?[]const u8 {
    return switch (tgt) {
        .collab_button => if (v.presence.sharing) "Collaborating: code, chat, leave" else "Collaborate: share this project or join one",
        .settings_button => "Settings: audio, record, MIDI",
        .update_button => "Update ready — click to swap & resume right here",
        .layouts_button => "Layout & Look Studio (click) \u{00b7} Quick workspaces menu (right-click, \u{2318}\u{2325}W)",
        .help_button => "Help: report a problem, workflow guides, shortcuts",
        .file_button => "File: New ⌘N, Open ⌘O, Save ⌘S, Save As ⇧⌘S, Save a Copy, Export Audio ⇧⌘R, Export .als",
        .edit_button => "Edit: Undo ⌘Z, Redo ⇧⌘Z, Cut ⌘X, Copy ⌘C, Paste ⌘V, Duplicate ⌘D, Delete, Select All ⌘A",
        // area editor chips: the hints that used to sit in the header (D96)
        .area_chip => |i| if (i < @import("areas_view.zig").tree(v).n_nodes) switch (@import("areas_view.zig").tree(v).nodes[i].editor) {
            .browser => "Browser: ⌘K searches the same sources. Click to change this area",
            .organism => "Organism: grow a sound. Click to change this area",
            .synth_station => "Synth Station: page, patch and HUD panels of the same sound. Click to change this area",
            .specimen_lab => "Specimen Lab: branches, stars, DNA, slots, breeding. Click to change this area",
            .helix_slice => "Helix ATG Slice: 1.22 A PDB 8EE9 protein-DNA slice & codon sonifier. Click to change this area",
            else => "Change this area: editor, split, float",
        } else null,
        else => null,
    };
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
    if (s.len == 0) return e.text(.sm, "Paste a code (Cmd+V)", f.x + 8, f.y + 18, t.text_dim, f);
    const per: usize = @max(1, @as(usize, @intFromFloat((f.w - 24) / (t.font_sm * 0.58))));
    const tail = if (s.len > per) s[s.len - per ..] else s;
    e.text(.sm, tail, f.x + 8, f.y + 18, t.text_primary, f);
    e.rect(.{ .x = f.x + 9 + e.measure(.sm, tail), .y = f.y + 6, .w = 1.5, .h = f.h - 12 }, t.accent, 0, f);
}

const RuleCtx = struct { color: tk.Rgba };
fn drawRule(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const RuleCtx = @ptrCast(@alignCast(ctx));
    e.rect(r, c.color, 0, clip);
}

const GlassCtx = struct { v: *const View, full: Rect };
fn drawGlass(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, _: Rect) void {
    const c: *const GlassCtx = @ptrCast(@alignCast(ctx));
    palette.glass(c.v, e, r, c.full);
}

pub const collab_w: f32 = 480;

/// D103: one Collaborate dialog on the D55 kit (backdrop, a floating glass box 480 wide, opening
/// under the Collaborate button like the bar's other dropdowns, `dropAt`). Not connected: "Share this project" (Start sharing) and "Join a project" (paste a
/// code, Join). Connected: the code with Copy, who is here, Chat and Leave. Ids of the former
/// Share / Join dialogs are kept for MCP (dialog.share.*, dialog.join.*).
pub fn emitDialog(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.dialog != .collab) return; // .chat: collab_ui.emitChat
    const t = &v.tok;
    const k = &v.lk;
    const full = Rect{ .w = L.w, .h = L.h };
    const sharing = v.presence.sharing;
    const did = "dialog.collab";
    // under its button like the other bar dropdowns (left-aligned, right-aligned at the edge)
    const drop = dropAt(v, collabRect(L), collab_w);
    const btn = struct {
        fn f(kk: *vw.LK, tt: *const tk.Tokens, id: []const u8, tag: vw.Target, name: []const u8, states: []const u8, on: bool) void {
            wg.button(kk, tt, vw.LK.Opts{ .id = id, .tag = tag, .role = "button", .name = name, .states = states, .actions = "[\"click\"]", .w = .fixed, .wv = 120, .h = .fixed, .hv = 26 }, name, on, tt.accent);
        }
    }.f;
    const heading = struct {
        fn f(kk: *vw.LK, tt: *const tk.Tokens, text: []const u8) void {
            kk.box(.{ .w = .grow, .h = .fixed, .hv = 20, .cross = .center });
            kk.text(text, .{ .face = .xs_medium, .color = tt.text_secondary });
            kk.end();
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
            .name = "Collaborate",
            .states = k.fmt(",\"sharing\":{}", .{sharing}),
            .dir = .column,
            .pad = .{ .l = 20, .r = 20, .t = 14, .b = 14 },
            .gap = 6,
            .w = .fixed,
            .wv = collab_w,
            .h = .fixed,
            .hv = if (sharing) 220 else 250,
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 0, 0 }, .self_anchor = .{ 0, 0 }, .offset = .{ drop[0], drop[1] }, .z = 20, .capture = true },
            .custom = drawGlass,
            .custom_ctx = k.keep(GlassCtx, .{ .v = v, .full = full }),
        });
        defer k.end();
        wg.button(k, t, vw.LK.Opts{ .id = "dialog.collab.close", .tag = .dialog_close, .role = "button", .name = "Close", .actions = "[\"click\"]", .w = .fixed, .wv = 20, .h = .fixed, .hv = 20, .floating = .{ .parent_anchor = .{ 1, 0 }, .self_anchor = .{ 1, 0 }, .offset = .{ -10, 10 }, .z = 21 } }, "x", false, t.accent);
        k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .cross = .center });
        k.text(if (sharing) "Collaborating on this project" else "Collaborate", .{ .face = .sm, .color = t.text_primary });
        k.end();
        const ticket_val = blk: {
            var w: std.Io.Writer.Allocating = .init(k.arena.allocator());
            w.writer.writeAll("{\"current\":") catch {};
            View.jsonStrPub(&w.writer, if (sharing) v.presence.ticket orelse "" else v.join_text[0..v.join_len]) catch {};
            w.writer.writeAll("}") catch {};
            break :blk w.written();
        };
        if (sharing) {
            heading(k, t, "Code to send (they paste it under Join)");
            k.leaf(.{ .id = "dialog.share.ticket", .tag = .dialog_field, .role = "text", .name = "Code", .value = ticket_val, .w = .grow, .h = .fixed, .hv = 64, .custom = drawTicket, .custom_ctx = k.keep(TicketCtx, .{ .v = v, .share = true }) });
            k.leaf(.{ .h = .grow });
            k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 8, .cross = .center });
            defer k.end();
            k.text(k.fmt("{d} connected", .{v.presence.peers.len}), .{ .face = .micro, .color = t.text_secondary });
            k.box(.{ .gap = 4, .cross = .center });
            for (v.presence.peers, 0..) |*pr, i| {
                if (i >= 6) break;
                k.leaf(.{ .w = .fixed, .wv = 14, .h = .fixed, .hv = 14, .custom = wg.drawDot, .custom_ctx = k.keep(wg.DotCtx, .{ .color = peerColor(v, pr), .size = 14 }) });
            }
            k.end();
            k.leaf(.{ .w = .grow });
            wg.button(k, t, vw.LK.Opts{ .id = "dialog.collab.chat", .tag = .chat_button, .role = "button", .name = "Chat", .actions = "[\"click\"]", .w = .fixed, .wv = 64, .h = .fixed, .hv = 26 }, "Chat", false, t.accent);
            // D177 J3: the host stops sharing; a guest leaves the host's session
            btn(k, t, "dialog.share.stop", .dialog_stop, if (v.presence.guest) "Leave" else "Stop sharing", "", false);
            btn(k, t, "dialog.share.copy", .dialog_copy, "Copy code", "", false);
        } else {
            heading(k, t, "Share this project");
            k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 12, .cross = .center });
            k.text("Others join with a code; media follow in the background.", .{ .face = .micro, .color = t.text_dim });
            k.leaf(.{ .w = .grow });
            btn(k, t, "dialog.share.start", .dialog_start, "Start sharing", "", true);
            k.end();
            k.leaf(.{ .w = .grow, .h = .fixed, .hv = 1, .custom = drawRule, .custom_ctx = k.keep(RuleCtx, .{ .color = t.line_divider }) });
            heading(k, t, "Join a project");
            k.leaf(.{ .id = "dialog.join.field", .tag = .dialog_field, .role = "textfield", .name = "Code", .states = ",\"focused\":true", .value = ticket_val, .actions = "[\"type\",\"paste\"]", .w = .grow, .h = .fixed, .hv = 28, .custom = drawTicket, .custom_ctx = k.keep(TicketCtx, .{ .v = v, .share = false }) });
            k.leaf(.{ .h = .grow });
            k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 12, .cross = .center });
            defer k.end();
            k.leaf(.{ .w = .grow });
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
        .collab_button => toggleCollab(v),
        .settings_button => {
            if (v.ctx.open and v.ctx.panel == .settings) return @import("ctx_menu.zig").close(v);
            openDrop(v, .settings, @import("area_tree.zig").nil, settingsRect(v.layout()));
        },
        .update_button => v.req(.{ .settings = .update_relaunch }),
        .layouts_button => @import("layout_look_ui.zig").toggle(v),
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

/// D103: open / close the Collaborate dialog (also the palette's Share / Join commands).
pub fn toggleCollab(v: *View) void {
    if (v.dialog == .collab) {
        v.dialog = .none;
        return;
    }
    v.dialog = .collab;
    v.join_len = 0;
    palette.close(v);
}

pub fn dialogKey(v: *View, k: T.Key, mods: T.Mods) void {
    if (v.dialog == .chat) return @import("collab_ui.zig").key(v, k, mods);
    if (v.dialog == .render) return @import("render_ui.zig").key(v, k);
    if (v.dialog == .recovery) return @import("recovery_ui.zig").key(v, k);
    if (v.dialog == .missing) return @import("missing_ui.zig").key(v, k);
    if (v.dialog == .layout_look) return @import("layout_look_ui.zig").key(v, k, mods);
    switch (k) {
        .escape => v.dialog = .none,
        .enter => if (v.dialog == .collab and !v.presence.sharing) doJoin(v),
        .backspace, .delete => if (v.dialog == .collab and !v.presence.sharing) {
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
    try put(w, first, filter, .{ .id = "transport.collab", .parent = "transport", .role = "button", .name = dwellText(v, .collab_button).?, .rect = collabRect(L), .visible = true, .extra = try F(&b1, ",\"checked\":{},\"sharing\":{},\"peers\":{d},\"open\":{}", .{ v.dialog == .collab, v.presence.sharing, v.presence.peers.len, v.dialog == .collab }), .actions = "[\"click\"]" });
    if (v.status.update.phase == .ready) {
        try put(w, first, filter, .{ .id = "transport.update", .parent = "transport", .role = "button", .name = "Update & resume", .rect = updateRect(L), .visible = true, .extra = try F(&b1, ",\"version\":\"{s}\"", .{v.status.update.found}), .actions = "[\"click\"]" });
    }
    try put(w, first, filter, .{ .id = "transport.settings", .parent = "transport", .role = "button", .name = "Settings", .rect = settingsRect(L), .visible = true, .extra = try F(&b2, ",\"open\":{},\"update_badge\":{}", .{ v.ctx.open and v.ctx.panel == .settings, @import("settings_menu.zig").updateBadge(v) }), .actions = "[\"click\"]" });
    try put(w, first, filter, .{ .id = "transport.layouts", .parent = "transport", .role = "button", .name = "Workspaces and looks", .rect = layoutsRect(L), .visible = true, .extra = try F(&b1, ",\"open\":{},\"haspopup\":\"menu\"", .{v.dialog == .layout_look or (v.ctx.open and v.ctx.panel == .layouts)}), .actions = "[\"click\"]" });
    try put(w, first, filter, .{ .id = "transport.help", .parent = "transport", .role = "button", .name = "Help: report a problem, workflow guides", .rect = @import("guide_ui.zig").helpRect(L), .visible = true, .extra = try F(&b1, ",\"open\":{},\"haspopup\":\"menu\",\"guide_active\":{}", .{ v.ctx.open and v.ctx.panel == .help, v.guide.active }), .actions = "[\"click\"]" });
    // D177 J2: the File menu
    try put(w, first, filter, .{ .id = "transport.file", .parent = "transport", .role = "button", .name = "File", .rect = @import("file_menu_ui.zig").rect(L), .visible = L.top.h >= 20, .extra = try F(&b1, ",\"open\":{},\"haspopup\":\"menu\"", .{v.ctx.open and v.ctx.panel == .file}), .actions = "[\"click\"]" });
    try put(w, first, filter, .{ .id = "transport.edit", .parent = "transport", .role = "button", .name = "Edit", .rect = @import("edit_menu_ui.zig").rect(L), .visible = L.top.h >= 20 and @import("edit_menu_ui.zig").rect(L).w > 0, .extra = try F(&b1, ",\"open\":{},\"haspopup\":\"menu\"", .{v.ctx.open and v.ctx.panel == .edit}), .actions = "[\"click\"]" });
    try @import("topbar_nav_ui.zig").writeTree(v, w, first, filter, L);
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
