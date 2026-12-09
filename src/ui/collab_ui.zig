//! Collaboration polish (docs/collab/polish.md): what peers do, drawn in every editor and every
//! look (colours come from the theme's `presence.1..8` tokens, shapes are plain lines/outlines so
//! every look renders them); "follow peer"; the link chip (reconnecting / offline + queued
//! changes); clips waiting for media; and the Chat / Notes panel. Everything is instant (D36).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const presence = @import("presence_ui.zig");
const piano = @import("piano_ui.zig");
const wg = @import("layout/widgets.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const tpq = core.time.ticks_per_quarter;

fn peerCol(v: *const View, pr: *const T.Peer) tk.Rgba {
    return presence.peerColor(v, pr);
}

fn tickPts(v: *const View, t: core.Tick) f32 {
    return @as(f32, @floatCast(@as(f64, @floatFromInt(t)) / @as(f64, @floatFromInt(tpq)))) * v.ppq;
}

// ------------------------------------------------------------------ local presence

/// The editor that has this user's focus: the area under the pointer.
pub fn localEditor(v: *View) T.PeerEditor {
    const L = v.layout();
    const x = v.pointer[0];
    const y = v.pointer[1];
    if (L.arr.contains(x, y) or L.ruler.contains(x, y)) return .arrangement;
    if (L.panel.contains(x, y)) return if (v.bottom == .piano) .piano else .device;
    if (v.sess.grid.contains(x, y)) return .session;
    return if (v.bottom == .piano) .piano else .arrangement;
}

/// Arrangement rect of an audio or MIDI clip (main row), if visible in the track list.
pub fn anyClipRect(v: *const View, L: Layout, p: *const core.Project, id: core.Id) ?Rect {
    const any = core.project.findAnyClip(p, id) orelse return null;
    switch (any) {
        .audio => |l| {
            const c = &p.tracks.items[l.track].clips.items[l.clip];
            if (c.lane != core.project.none) return null; // session slot / take lane
            return v.clipRect(L, l.track, c);
        },
        .midi => |l| {
            const c = &p.tracks.items[l.track].midi_clips.items[l.index];
            if (c.lane != core.project.none) return null;
            return piano.midiClipRect(v, L, l.track, c);
        },
    }
}

// ------------------------------------------------------------------ arrangement

/// Peers' playheads (a line in their colour; dashed when they are stopped), their visible range
/// as a band along the bottom of the ruler, and clips whose media has not arrived yet.
pub fn emitArrangement(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    emitMediaWaits(v, e, L, p);
    const n_peers: f32 = @floatFromInt(@max(v.presence.peers.len, 1));
    for (v.presence.peers, 0..) |*pr, k| {
        const col = peerCol(v, pr);
        if (pr.view) |pv| if (pv.end > pv.start) {
            // one 3-pt band per peer, stacked from the ruler's bottom edge
            const x0 = @max(L.lanes.x, v.tickToX(L, pv.start));
            const x1 = @min(L.lanes.x + L.lanes.w, v.tickToX(L, pv.end));
            const bh: f32 = @min(3, (L.ruler.h - 6) / n_peers);
            const y = L.ruler.y + L.ruler.h - bh * @as(f32, @floatFromInt(k + 1));
            if (x1 > x0) e.rect(.{ .x = x0, .y = y, .w = x1 - x0, .h = bh }, tk.withAlpha(col, 170), 0, L.ruler);
        };
        if (pr.playhead) |ph| {
            const x = v.tickToX(L, ph);
            if (x < L.lanes.x or x > L.lanes.x + L.lanes.w) continue;
            const clip = Rect{ .x = L.lanes.x, .y = L.ruler.y, .w = L.lanes.w, .h = L.ruler.h + L.arr.h };
            if (pr.playing) {
                e.rect(.{ .x = x - 0.75, .y = L.arr.y, .w = 1.5, .h = L.arr.h }, tk.withAlpha(col, 210), 0, clip);
            } else { // stopped: dashed, so it never reads as this user's own playhead
                var y = L.arr.y;
                while (y < L.arr.y + L.arr.h) : (y += 8) e.rect(.{ .x = x - 0.5, .y = y, .w = 1, .h = 4 }, tk.withAlpha(col, 170), 0, clip);
            }
            // flag with the initial on the ruler
            const fr = Rect{ .x = x - 0.5, .y = L.ruler.y + 2, .w = 11, .h = 11 };
            e.rect(fr, col, 2, clip);
            if (pr.name.len > 0) e.text(.micro, pr.name[0..1], fr.x + 2.5, fr.y + 9, tk.rgba(0, 0, 0, 255), fr);
        }
    }
    emitLink(v, e, L);
    if (v.follow) |fid| for (v.presence.peers) |*pr| if (pr.id == fid) {
        // "Following Ana · Esc" chip at the top-left of the lanes
        var b: [96]u8 = undefined;
        const label = std.fmt.bufPrint(&b, "Following {s} · Esc to stop", .{pr.name}) catch "Following";
        const r = Rect{ .x = L.lanes.x + 8, .y = L.arr.y + 6, .w = e.measure(.micro, label) + 16, .h = 18 };
        e.rect(r, peerCol(v, pr), 4, L.lanes);
        e.text(.micro, label, r.x + 8, r.y + 12.5, tk.rgba(0, 0, 0, 255), r);
        v.node(.follow_chip, r, L.lanes);
        _ = t;
    };
}

fn mediaWait(v: *const View, id: core.MediaId) ?T.MediaWait {
    for (v.presence.media) |m| if (m.id == id) return m;
    return null;
}

/// "Waiting for media": striped overlay + state text on clips whose file is not here yet.
fn emitMediaWaits(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    if (v.presence.media.len == 0) return;
    const t = &v.tok;
    for (p.tracks.items, 0..) |*tr, ti| for (tr.clips.items) |*c| {
        if (c.lane != core.project.none) continue;
        const mw = mediaWait(v, c.media) orelse continue;
        const r = v.clipRect(L, ti, c);
        if (r.x > L.lanes.x + L.lanes.w or r.x + r.w < L.lanes.x or r.y > L.arr.y + L.arr.h or r.y + r.h < L.arr.y) continue;
        const clip = r.intersect(L.lanes);
        e.rect(r, tk.withAlpha(t.surface_inset, 200), 0, clip);
        var x = r.x - r.h;
        while (x < r.x + r.w) : (x += 10) e.rect(.{ .x = x, .y = r.y, .w = 3, .h = r.h }, tk.withAlpha(t.text_dim, 60), 0, clip);
        var b: [96]u8 = undefined;
        const pct: u64 = if (mw.total > 0) @min(100, mw.done * 100 / mw.total) else 0;
        const label = switch (mw.state) {
            .fetching => std.fmt.bufPrint(&b, "Receiving media {d}%", .{pct}) catch "Receiving media",
            .failed => if (mw.retry_ms > 0) std.fmt.bufPrint(&b, "Media paused at {d}% · retry in {d} s", .{ pct, (mw.retry_ms + 999) / 1000 }) catch "Media paused" else std.fmt.bufPrint(&b, "Media paused at {d}% · waiting for a peer", .{pct}) catch "Media paused",
            .missing => if (pct > 0) std.fmt.bufPrint(&b, "Waiting for media ({d}% here)", .{pct}) catch "Waiting for media" else "Waiting for media",
        };
        if (mw.state == .fetching and mw.total > 0) e.rect(.{ .x = r.x, .y = r.y + r.h - 3, .w = r.w * @as(f32, @floatFromInt(pct)) / 100, .h = 3 }, t.accent, 0, clip);
        e.text(.micro, label, r.x + 6, r.y + @min(r.h - 6, 26), t.text_primary, clip);
    };
}

// ------------------------------------------------------------------ other editors

/// Session slot: peers' selection outline, and a count badge when two clips sit in one slot
/// (two people filled it at the same time; the first one plays, the other waits).
pub fn emitSlot(v: *View, e: *draw.Emitter, p: *const core.Project, ti: usize, scene: core.Id, cid: core.Id, sr: Rect, clip: Rect) void {
    const th = v.tok.presence_outline;
    var k: f32 = 0;
    for (v.presence.peers) |*pr| {
        var hit = false;
        if (cid != core.project.none) for (pr.selected_clips) |s| {
            hit = hit or s == cid;
        };
        if (!hit) continue;
        presence.outline(e, sr.inset(th + k), th, peerCol(v, pr), clip);
        k += th;
    }
    const n = occupants(p, ti, scene);
    if (n > 1) {
        var b: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "{d}", .{n}) catch "2";
        const br = Rect{ .x = sr.x + sr.w - 16, .y = sr.y + 2, .w = 14, .h = 12 };
        e.rect(br, v.tok.state_warn, 3, clip);
        e.text(.micro, s, br.x + 4, br.y + 9.5, tk.rgba(0, 0, 0, 255), br);
    }
}

/// Clips in session slot (track index, scene id); same rule as collab.slotOccupants.
fn occupants(p: *const core.Project, ti: usize, scene: core.Id) usize {
    if (ti >= p.tracks.items.len or scene == core.project.none) return 0;
    const tr = &p.tracks.items[ti];
    var n: usize = 0;
    for (tr.clips.items) |c| n += @intFromBool(c.lane == scene);
    for (tr.midi_clips.items) |c| n += @intFromBool(c.lane == scene);
    return n;
}

/// Mixer strip: outline in the colour of every peer that has this track selected.
pub fn emitStrip(v: *View, e: *draw.Emitter, tr: *const core.Track, col: Rect, clip: Rect) void {
    const th = v.tok.presence_outline;
    var k: f32 = 0;
    for (v.presence.peers) |*pr| {
        const sel = pr.selected_track orelse continue;
        if (sel != tr.id) continue;
        presence.outline(e, col.inset(k), th, peerCol(v, pr), clip);
        k += th;
    }
}

/// Piano roll: peers' selected notes (outlined) and, for peers with the same clip open, their
/// playhead inside it and a name chip in the corner.
pub fn emitPiano(v: *View, e: *draw.Emitter, P: piano.Parts, cl: piano.ClipLoc, G: Rect) void {
    const th = v.tok.presence_outline;
    var chip_x = G.x + G.w - 6;
    for (v.presence.peers) |*pr| {
        const col = peerCol(v, pr);
        for (cl.nt.notes.items) |*n| {
            if (n.clip != cl.key) continue;
            var hit = false;
            for (pr.selected_clips) |s| hit = hit or s == n.id;
            if (!hit) continue;
            presence.outline(e, piano.noteRect(v, P, n), th, col, G);
        }
        const same = if (pr.focus_clip) |f| f == cl.clip.id else false;
        if (!same) continue;
        if (pr.playhead) |ph| if (ph >= cl.clip.start and ph < cl.clip.start + cl.clip.length) {
            const x = piano.tickXPub(v, P, ph - cl.clip.start + cl.clip.offset);
            e.rect(.{ .x = x - 0.5, .y = G.y, .w = 1, .h = G.h }, tk.withAlpha(col, 200), 0, G);
        };
        const w = e.measure(.micro, pr.name) + 10;
        chip_x -= w + 4;
        const r = Rect{ .x = chip_x, .y = G.y + 4, .w = w, .h = 14 };
        e.rect(r, col, 3, G);
        e.text(.micro, pr.name, r.x + 5, r.y + 10.5, tk.rgba(0, 0, 0, 255), r);
    }
}

// ------------------------------------------------------------------ top bar

/// Room the workspace tabs leave for the Chat button and avatars beyond the first (shared only).
pub fn topReserve(v: *const View) f32 {
    if (!v.presence.sharing) return 0;
    const n: f32 = @floatFromInt(@min(v.presence.peers.len, 8));
    return @max(0, n - 1) * 20 + 52;
}

pub fn chatRect(v: *const View, L: Layout) Rect {
    const n: f32 = @floatFromInt(@min(v.presence.peers.len, 8));
    const a0 = presence.avatarRect(L, 0);
    return .{ .x = a0.x - (n - 1) * 20 - 52, .y = L.top.y + @round((L.top.h - 24) / 2), .w = 46, .h = 24 };
}

/// The link banner: top-left of the arrangement lanes (under the "Following" chip if any).
fn linkRect(v: *const View, e: *const draw.Emitter, L: Layout, label: []const u8) Rect {
    const w = e.measure(.micro, label) + 16;
    return .{ .x = L.lanes.x + 8, .y = L.arr.y + 6 + @as(f32, if (v.follow != null) 24 else 0), .w = w, .h = 18 };
}

fn linkLabel(v: *const View, buf: []u8) ?[]const u8 {
    const pres = &v.presence;
    return switch (pres.link) {
        .none, .up => null,
        .reconnecting => if (pres.pending > 0) std.fmt.bufPrint(buf, "Reconnecting… · {d} change{s} queued", .{ pres.pending, if (pres.pending == 1) "" else "s" }) catch "Reconnecting…" else "Reconnecting…",
        .offline => if (pres.pending > 0) std.fmt.bufPrint(buf, "Offline · {d} change{s} queued", .{ pres.pending, if (pres.pending == 1) "" else "s" }) catch "Offline" else "Offline · click to reconnect",
    };
}

/// Chat button (with unread count) and the link chip, next to the avatars. Shared sessions only.
pub fn emitTopBar(v: *View, e: *draw.Emitter, L: Layout) void {
    if (!v.presence.sharing) return;
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    const cr = chatRect(v, L);
    v.button(e, cr, "Chat", v.dialog == .chat, t.accent, full);
    v.node(.chat_button, cr, full);
    if (v.presence.unread > 0) {
        var b: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "{d}", .{@min(v.presence.unread, 99)}) catch "";
        const br = Rect{ .x = cr.x + cr.w - 10, .y = cr.y - 3, .w = e.measure(.micro, s) + 8, .h = 13 };
        e.rect(br, t.state_record, 6, full);
        e.text(.micro, s, br.x + 4, br.y + 9.5, tk.rgba(255, 255, 255, 255), br);
    }
}

fn emitLink(v: *View, e: *draw.Emitter, L: Layout) void {
    const t = &v.tok;
    var lb: [80]u8 = undefined;
    const label = linkLabel(v, &lb) orelse return;
    const r = linkRect(v, e, L, label);
    e.rect(r, if (v.presence.link == .offline) t.surface_raised else tk.withAlpha(t.state_warn, 230), 4, L.lanes);
    e.text(.micro, label, r.x + 8, r.y + 12.5, if (v.presence.link == .offline) t.text_primary else tk.rgba(0, 0, 0, 255), r);
    v.node(.link_chip, r, L.lanes);
}

// ------------------------------------------------------------------ follow

/// A click on these does not end "follow" (they are part of it, or overlays).
pub fn endsFollow(target: vw.Target) bool {
    return switch (target) {
        .peer, .follow_chip, .chat_button, .link_chip, .collab_button, .settings_button, .none => false,
        else => true,
    };
}

/// Mirror the followed peer's view: arrangement zoom and range, top track, and the MIDI clip
/// they have open (instant, D36).
pub fn applyFollow(v: *View, p: *const core.Project) void {
    if (v.dialog == .chat and v.presence.unread > 0) v.req(.chat_seen); // the panel shows them
    const fid = v.follow orelse return;
    var peer: ?*const T.Peer = null;
    for (v.presence.peers) |*pr| if (pr.id == fid) {
        peer = pr;
    };
    const pr = peer orelse {
        v.follow = null;
        return;
    };
    if (pr.view) |pv| {
        if (pv.ppq > 0) v.ppq = std.math.clamp(pv.ppq, 0.05, 4000);
        v.scroll_x = @max(0, tickPts(v, pv.start));
        if (pv.track) |tid| if (p.trackIndex(tid)) |ti| {
            v.scroll_y = @max(0, v.rowTop(v.layout(), ti));
        };
    }
    if (pr.editor == .piano) if (pr.focus_clip) |fc| if (core.project.findAnyClip(p, fc)) |any| if (any == .midi) {
        if (v.pr.sel_clip != fc) v.pr.sel_clip = fc;
        if (v.bottom != .piano) v.bottom = .piano;
    };
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, target: vw.Target) void {
    switch (target) {
        .peer => |id| v.follow = if (v.follow == id) null else id, // click an avatar: follow / stop
        .follow_chip => v.follow = null,
        .chat_button => {
            if (v.dialog == .chat) {
                v.dialog = .none;
            } else {
                v.dialog = .chat;
                syncNotes(v);
                v.req(.chat_seen);
            }
        },
        .chat_tab => |i| {
            v.chat_tab = i;
            if (i == 1) syncNotes(v);
        },
        .chat_send => send(v),
        .notes_save => saveNotes(v),
        .link_chip => v.req(.{ .go_offline = .{ .on = v.presence.link != .offline } }),
        .chat_field, .notes_field => {},
        else => {},
    }
}

fn syncNotes(v: *View) void {
    if (v.notes_dirty) return;
    const n = @min(v.presence.notes.len, v.notes_text.len);
    @memcpy(v.notes_text[0..n], v.presence.notes[0..n]);
    v.notes_len = n;
}

fn send(v: *View) void {
    if (v.chat_len == 0) return;
    const a = v.arenas[v.arena_in].allocator();
    v.req(.{ .chat_send = .{ .text = a.dupe(u8, v.chat_text[0..v.chat_len]) catch return } });
    v.chat_len = 0;
}

fn saveNotes(v: *View) void {
    const a = v.arenas[v.arena_in].allocator();
    v.req(.{ .notes_set = .{ .text = a.dupe(u8, v.notes_text[0..v.notes_len]) catch return } });
    v.notes_dirty = false;
}

/// Back up to the start of the previous UTF-8 character.
fn backspace(buf: []const u8, len: usize) usize {
    if (len == 0) return 0;
    var n = len - 1;
    while (n > 0 and (buf[n] & 0xc0) == 0x80) n -= 1;
    return n;
}

pub fn text(v: *View, s: []const u8) void {
    for (s) |ch| {
        if (ch < 0x20 and ch != '\n') continue;
        if (v.chat_tab == 0) {
            if (ch == '\n' or v.chat_len >= v.chat_text.len) continue;
            v.chat_text[v.chat_len] = ch;
            v.chat_len += 1;
        } else {
            if (v.notes_len >= v.notes_text.len) continue;
            v.notes_text[v.notes_len] = ch;
            v.notes_len += 1;
            v.notes_dirty = true;
        }
    }
}

pub fn key(v: *View, k: T.Key, mods: T.Mods) void {
    switch (k) {
        .escape => {
            if (v.chat_tab == 1 and v.notes_dirty) saveNotes(v);
            v.dialog = .none;
        },
        .tab => {
            v.chat_tab = 1 - v.chat_tab;
            if (v.chat_tab == 1) syncNotes(v);
        },
        .enter => if (v.chat_tab == 0) send(v) else if (mods.cmd) saveNotes(v) else text(v, "\n"),
        .backspace, .delete => if (v.chat_tab == 0) {
            v.chat_len = if (mods.cmd or mods.alt) 0 else backspace(&v.chat_text, v.chat_len);
        } else {
            v.notes_len = if (mods.cmd) 0 else backspace(&v.notes_text, v.notes_len);
            v.notes_dirty = true;
        },
        else => {},
    }
}

// ------------------------------------------------------------------ chat / notes panel

const PanelCtx = struct { v: *const View };

fn hhmm(ts_ms: i64, buf: []u8) []const u8 {
    const s = @divFloor(ts_ms, 1000);
    const lt = @mod(s, 86_400);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(@divFloor(lt, 3600))), @as(u64, @intCast(@divFloor(@mod(lt, 3600), 60))) }) catch "";
}

fn drawLines(ctx: ?*const anyopaque, e: *draw.Emitter, f: Rect, _: Rect) void {
    const c: *const PanelCtx = @ptrCast(@alignCast(ctx));
    const v = c.v;
    const t = &v.tok;
    e.rect(f, tk.withAlpha(t.surface_inset, 200), t.radius_md, f);
    if (v.chat_tab == 1) {
        // notes: the text as it will be saved, wrapped by line, with a static caret (D36)
        const body = v.notes_text[0..v.notes_len];
        var y = f.y + 16;
        var it = std.mem.splitScalar(u8, body, '\n');
        var last_w: f32 = 0;
        var last_y = y;
        while (it.next()) |line| {
            if (y > f.y + f.h - 4) break;
            e.text(.sm, line, f.x + 8, y, t.text_primary, f);
            last_w = e.measure(.sm, line);
            last_y = y;
            y += 15;
        }
        e.rect(.{ .x = f.x + 9 + last_w, .y = last_y - 11, .w = 1.5, .h = 14 }, t.accent, 0, f);
        if (body.len == 0) e.text(.sm, "Shared notes: key, tempo ideas, to-dos…", f.x + 8, f.y + 16, t.text_dim, f);
        return;
    }
    // chat: newest at the bottom
    const lines = v.presence.chat;
    if (lines.len == 0) {
        e.text(.sm, "No messages yet.", f.x + 8, f.y + 18, t.text_dim, f);
        return;
    }
    var y = f.y + f.h - 8;
    var i = lines.len;
    while (i > 0 and y > f.y + 14) {
        i -= 1;
        const m = lines[i];
        var tb: [8]u8 = undefined;
        const who_col = if (m.color > 0) t.presence[(m.color - 1) % 8] else t.text_secondary;
        const name_w = e.measure(.micro, m.name);
        e.text(.micro, hhmm(m.ts_ms, &tb), f.x + 8, y, t.text_dim, f);
        e.text(.micro, m.name, f.x + 44, y, who_col, f);
        vw.textFit(e, .micro, m.text, f.x + 52 + name_w, y, t.text_primary, f.w - 60 - name_w, f);
        y -= 15;
    }
}

fn drawInput(ctx: ?*const anyopaque, e: *draw.Emitter, f: Rect, _: Rect) void {
    const c: *const PanelCtx = @ptrCast(@alignCast(ctx));
    const v = c.v;
    const t = &v.tok;
    e.rect(f, tk.withAlpha(t.surface_inset, 200), t.radius_md, f);
    const s = v.chat_text[0..v.chat_len];
    if (s.len == 0) return e.text(.sm, "Message (Enter sends)", f.x + 8, f.y + 18, t.text_dim, f);
    const per: usize = @max(1, @as(usize, @intFromFloat((f.w - 24) / (t.font_sm * 0.58))));
    var start: usize = if (s.len > per) s.len - per else 0;
    while (start > 0 and start < s.len and (s[start] & 0xc0) == 0x80) start += 1; // UTF-8 boundary
    const tail = s[start..];
    e.text(.sm, tail, f.x + 8, f.y + 18, t.text_primary, f);
    e.rect(.{ .x = f.x + 9 + e.measure(.sm, tail), .y = f.y + 6, .w = 1.5, .h = f.h - 12 }, t.accent, 0, f);
}

const GlassCtx = struct { v: *const View, full: Rect };
fn drawGlass(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, _: Rect) void {
    const c: *const GlassCtx = @ptrCast(@alignCast(ctx));
    @import("palette.zig").glass(c.v, e, r, c.full);
}

/// The Chat / Notes panel: floating on the right under the top bar, not modal (the project keeps
/// playing and the rest of the UI stays usable apart from the keys it takes while open).
pub fn emitChat(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.dialog != .chat) return;
    const t = &v.tok;
    const k = &v.lk;
    const full = Rect{ .w = L.w, .h = L.h };
    _ = k.begin(full, full);
    {
        k.box(.{
            .id = "dialog.chat",
            .tag = .dialog,
            .role = "dialog",
            .name = "Session chat and notes",
            .states = k.fmt(",\"tab\":\"{s}\",\"unread\":{d}", .{ if (v.chat_tab == 0) "chat" else "notes", v.presence.unread }),
            .dir = .column,
            .pad = .{ .l = 12, .r = 12, .t = 10, .b = 10 },
            .gap = 6,
            .w = .fixed,
            .wv = 380,
            .h = .fixed,
            .hv = 320,
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 1, 0 }, .self_anchor = .{ 1, 0 }, .offset = .{ -12, L.top.h + 6 }, .z = 18, .capture = true },
            .custom = drawGlass,
            .custom_ctx = k.keep(GlassCtx, .{ .v = v, .full = full }),
        });
        defer k.end();
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = 24, .gap = 6, .cross = .center });
            defer k.end();
            inline for (.{ "Chat", "Notes" }, 0..) |label, i| {
                wg.button(k, t, vw.LK.Opts{ .id = "dialog.chat.tab." ++ label, .tag = .{ .chat_tab = i }, .role = "tab", .name = label, .states = k.fmt(",\"selected\":{}", .{v.chat_tab == i}), .actions = "[\"click\"]", .w = .fixed, .wv = 64, .h = .fixed, .hv = 22 }, label, v.chat_tab == i, t.accent);
            }
            k.leaf(.{ .w = .grow });
            wg.button(k, t, vw.LK.Opts{ .id = "dialog.chat.close", .tag = .chat_button, .role = "button", .name = "Close", .actions = "[\"click\"]", .w = .fixed, .wv = 20, .h = .fixed, .hv = 20 }, "x", false, t.accent);
        }
        const ctx = k.keep(PanelCtx, .{ .v = v });
        const val = blk: {
            var w: std.Io.Writer.Allocating = .init(k.arena.allocator());
            w.writer.writeAll("{\"current\":") catch {};
            View.jsonStrPub(&w.writer, if (v.chat_tab == 0) v.chat_text[0..v.chat_len] else v.notes_text[0..v.notes_len]) catch {};
            w.writer.print(",\"messages\":{d},\"notes_by\":", .{v.presence.chat.len}) catch {};
            View.jsonStrPub(&w.writer, v.presence.notes_by) catch {};
            w.writer.writeAll("}") catch {};
            break :blk w.written();
        };
        if (v.chat_tab == 0) {
            k.leaf(.{ .id = "dialog.chat.log", .tag = .dialog_field, .role = "log", .name = "Messages", .value = val, .w = .grow, .h = .grow, .custom = drawLines, .custom_ctx = ctx });
            k.box(.{ .w = .grow, .h = .fixed, .hv = 28, .gap = 6, .cross = .center });
            defer k.end();
            k.leaf(.{ .id = "dialog.chat.field", .tag = .chat_field, .role = "textfield", .name = "Message", .states = ",\"focused\":true", .value = val, .actions = "[\"type\",\"paste\"]", .w = .grow, .h = .fixed, .hv = 28, .custom = drawInput, .custom_ctx = ctx });
            wg.button(k, t, vw.LK.Opts{ .id = "dialog.chat.send", .tag = .chat_send, .role = "button", .name = "Send", .states = k.fmt(",\"enabled\":{}", .{v.chat_len > 0}), .actions = "[\"click\"]", .w = .fixed, .wv = 56, .h = .fixed, .hv = 26 }, "Send", v.chat_len > 0, t.accent);
        } else {
            k.leaf(.{ .id = "dialog.chat.notes", .tag = .notes_field, .role = "textfield", .name = "Notes", .states = k.fmt(",\"focused\":true,\"dirty\":{}", .{v.notes_dirty}), .value = val, .actions = "[\"type\",\"paste\"]", .w = .grow, .h = .grow, .custom = drawLines, .custom_ctx = ctx });
            k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 6, .cross = .center });
            defer k.end();
            const by = if (v.presence.notes_by.len > 0) k.fmt("Last saved by {s}", .{v.presence.notes_by}) else "Everyone in the session sees these";
            k.text(by, .{ .face = .micro, .color = t.text_secondary });
            k.leaf(.{ .w = .grow });
            wg.button(k, t, vw.LK.Opts{ .id = "dialog.chat.notes_save", .tag = .notes_save, .role = "button", .name = "Save notes", .states = k.fmt(",\"enabled\":{}", .{v.notes_dirty}), .actions = "[\"click\"]", .w = .fixed, .wv = 90, .h = .fixed, .hv = 24 }, "Save notes", v.notes_dirty, t.accent);
        }
    }
    k.finish();
    k.emit(e, v.kitSink());
}

// ------------------------------------------------------------------ tree (MCP)

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout) !void {
    if (!v.presence.sharing) return;
    var b1: [160]u8 = undefined;
    const put = View.put;
    const e = draw.Emitter{ .out = &.{}, .s = v.scale, .glyphs = v.glyphs, .face_pt = .{ v.tok.font_sm, v.tok.font_xs, v.tok.font_micro, v.tok.font_xl } };
    try put(w, first, filter, .{ .id = "transport.chat", .parent = "transport", .role = "button", .name = "Chat", .rect = chatRect(v, L), .visible = true, .extra = try std.fmt.bufPrint(&b1, ",\"checked\":{},\"unread\":{d}", .{ v.dialog == .chat, v.presence.unread }), .actions = "[\"click\"]" });
    for (v.presence.peers, 0..) |*pr, k| {
        if (k >= 8) break;
        var ib: [48]u8 = undefined;
        var xb: [64]u8 = undefined;
        try put(w, first, filter, .{ .id = try std.fmt.bufPrint(&ib, "transport.peer.{d}", .{pr.id}), .parent = "transport", .role = "button", .name = pr.name, .rect = presence.avatarRect(L, k), .visible = true, .extra = try std.fmt.bufPrint(&xb, ",\"following\":{}", .{v.follow == pr.id}), .actions = "[\"click\"]" });
    }
    var lb: [80]u8 = undefined;
    var b2: [160]u8 = undefined;
    const label = linkLabel(v, &lb);
    try put(w, first, filter, .{ .id = "arrangement.link", .parent = "arrangement", .role = "status", .name = label orelse "Connected", .rect = if (label) |l| linkRect(v, &e, L, l) else .{}, .visible = label != null, .extra = try std.fmt.bufPrint(&b2, ",\"link\":\"{s}\",\"pending\":{d},\"following\":{d}", .{ @tagName(v.presence.link), v.presence.pending, v.follow orelse 0 }), .actions = "[\"click\"]" });
}
