//! D202: Compact Power Topbar Navigation.
//!
//! Adds two native-feeling menu dropdowns (`Track`, `View`) beside `File` and `Edit`, followed
//! by a tidy, flat, high-contrast strip of 1-click preset navigation buttons (`Live`, `Prod`,
//! `Mix`, `Master`, `Sound`, `Rec`, `Edit`, plus user workspaces / `⋯` overflow on narrow
//! windows). Everything adapts cleanly from 800 px to 2560 px with zero collisions against the
//! centered project name, status message, or right-hand controls (`Update`, `Collab`, `Settings`,
//! `Layouts`, `?`, CPU, Meter).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const cm = @import("ctx_menu.zig");
const sm = @import("settings_menu.zig");
const fm = @import("file_menu_ui.zig");
const em = @import("edit_menu_ui.zig");
const presence = @import("presence_ui.zig");
const lh = @import("live_hdr_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

pub const track_w: f32 = 46;
pub const view_w: f32 = 42;
pub const more_w: f32 = 22;
pub const max_preset_btns = 12;

pub const TrackAct = enum(u8) {
    add_audio,
    add_midi,
    add_fx_layer,
    add_fx_layer_sel,
    add_return,
    group,
    ungroup,
    rename,
    freeze,
    unfreeze,
    flatten,
    delete,
};

pub const ViewAct = enum(u8) {
    main_arrange,
    main_session,
    main_mixer,
    toggle_detail,
    toggle_history,
    toggle_helix,
    toggle_io,
    toggle_sends,
    toggle_returns,
    toggle_mixer_hdr,
    fit_song,
    layout_look,
    palette,
    tool_inspector,
    tool_cmd,
    tool_log,
    toggle_browser,
    toggle_overview,
    toggle_info,
    toggle_status,
    wf_clip,
    wf_rainbow,
    wf_3band,
    wf_spec,
    wf_cycle,
    win_fill,
    win_left,
    win_right,
    win_center,
};

// ------------------------------------------------------------------ geometry

/// Left edge of the top bar's right-hand controls (respects `Update` pill and peer avatars).
pub fn rightClusterStart(v: *const View, L: Layout) f32 {
    var x = presence.collabRect(L).x;
    if (v.status.update.phase == .ready) x = @min(x, presence.updateRect(L).x);
    if (v.presence.peers.len > 0) {
        const k = @min(v.presence.peers.len, 8) - 1;
        x = @min(x, presence.avatarRect(L, k).x);
    }
    return x;
}

pub fn trackRect(L: Layout) Rect {
    const e = em.rect(L);
    if (e.w <= 0) return .{ .x = e.x, .y = e.y, .w = 0, .h = 0 };
    const r = Rect{ .x = e.x + e.w + 4, .y = e.y, .w = track_w, .h = e.h };
    const limit = presence.collabRect(L).x - 6;
    if (r.x + r.w > limit) return .{ .x = r.x, .y = r.y, .w = 0, .h = 0 };
    return r;
}

pub fn viewRect(L: Layout) Rect {
    const tr = trackRect(L);
    if (tr.w <= 0) return .{ .x = tr.x, .y = tr.y, .w = 0, .h = 0 };
    const r = Rect{ .x = tr.x + tr.w + 4, .y = tr.y, .w = view_w, .h = tr.h };
    const limit = presence.collabRect(L).x - 6;
    if (r.x + r.w > limit) return .{ .x = r.x, .y = r.y, .w = 0, .h = 0 };
    return r;
}

/// Right edge of whichever left menu dropdown is visible last (`File` / `Edit` / `Track` / `View`).
pub fn menusEnd(L: Layout) f32 {
    const vr = viewRect(L);
    if (vr.w > 0) return vr.x + vr.w;
    const tr = trackRect(L);
    if (tr.w > 0) return tr.x + tr.w;
    const er = em.rect(L);
    if (er.w > 0) return er.x + er.w;
    const fr = fm.rect(L);
    return fr.x + fr.w;
}

/// Short, crisp label for each workspace preset pill (full label stays in MCP tree & tooltip).
pub fn shortLabel(e: av.Entry) []const u8 {
    if (std.mem.eql(u8, e.id, "arrange_session")) return "Live";
    if (std.mem.eql(u8, e.id, "production")) return "Prod";
    if (std.mem.eql(u8, e.id, "mixing")) return "Mix";
    if (std.mem.eql(u8, e.id, "mastering")) return "Master";
    if (std.mem.eql(u8, e.id, "sound_design")) return "Sound";
    if (std.mem.eql(u8, e.id, "recording")) return "Rec";
    if (std.mem.eql(u8, e.id, "editing")) return "Edit";
    if (std.mem.eql(u8, e.id, "edit_mix")) return "E+M";
    if (std.mem.eql(u8, e.id, "patterns_playlist")) return "Pats";
    if (std.mem.eql(u8, e.id, "3daw_default")) return "3DAW";
    if (std.mem.eql(u8, e.id, "3magic")) return "3MAG";
    if (std.mem.eql(u8, e.id, "alien_studio")) return "Alien";
    return e.label;
}

fn pillWidth(label: []const u8) f32 {
    // Crisp, deterministic pill width matching micro font (~6 pt/char + 12 pt padding)
    const chars: f32 = @floatFromInt(@min(label.len, 10));
    return std.math.clamp(@round(chars * 6.0 + 12.0), 30, 68);
}

/// Whether an `av.Entry` belongs in the compact topbar preset strip.
pub fn isStripCandidate(e: av.Entry, k: usize) bool {
    return k == 0 or (e.order >= 1 and e.order <= av.n_workflows) or e.user or e.active;
}

pub const StripLayout = struct {
    /// Entry indices in `av.entries` shown as direct preset buttons.
    entry_idx: [max_preset_btns]u8 = undefined,
    rects: [max_preset_btns]Rect = undefined,
    n: usize = 0,
    /// Number of strip candidate workspaces that did not fit and are hidden behind `…`.
    n_hidden: usize = 0,
    /// Compact `⋯` overflow pill when candidate presets actually overflow.
    more: Rect = .{},
    /// Separator line x (0 = not drawn).
    sep_x: f32 = 0,
    /// Rightmost x used by the strip (or `menusEnd(L)` if no pills fit).
    end_x: f32 = 0,
};

/// Compute the collision-free compact preset tab strip inside `L.top`.
pub fn stripLayout(v: *const View, L: Layout) StripLayout {
    var out: StripLayout = .{ .end_x = menusEnd(L) };
    if (L.top.h < 20) return out;
    // Show preset buttons only when we actually have multiple workspace entries loaded
    var eb: [64]av.Entry = undefined;
    const es = av.entries(v, &eb);
    if (es.len < 2) return out;

    const start_x = menusEnd(L) + 12;
    const limit_x = rightClusterStart(v, L) - 8;
    // Need room for at least 2 pills (or 1 pill + overflow) to stay tidy
    if (limit_x - start_x < 72) return out;

    // Pick which entries to surface directly:
    //  * Always the Live default + the 6 workflow presets (order 1..6) + active workspace if outside
    //  * Plus user workspaces when space allows
    var cand: [64]u8 = undefined;
    var nc: usize = 0;
    for (es, 0..) |e, k| {
        if (!isStripCandidate(e, k)) continue;
        cand[nc] = @intCast(k);
        nc += 1;
    }
    if (nc == 0) return out;

    const y = L.top.y + @round((L.top.h - 20) / 2);
    const h: f32 = 20;
    out.sep_x = menusEnd(L) + 6;
    var x = start_x;

    for (0..nc) |ci| {
        const ei = cand[ci];
        if (out.n >= max_preset_btns) {
            if (x + more_w <= limit_x) {
                out.more = .{ .x = x, .y = y, .w = more_w, .h = h };
                x += more_w;
            }
            break;
        }
        const w = pillWidth(shortLabel(es[ei]));
        const more_after = (ci + 1 < nc);
        const reserve: f32 = if (more_after) (more_w + 3) else 0;
        if (x + w + reserve > limit_x) {
            if (out.n > 0 and x + more_w <= limit_x) {
                out.more = .{ .x = x, .y = y, .w = more_w, .h = h };
                x += more_w;
            }
            break;
        }
        out.entry_idx[out.n] = ei;
        out.rects[out.n] = .{ .x = x, .y = y, .w = w, .h = h };
        out.n += 1;
        x += w + 3;
    }
    if (out.n == 0) {
        out.sep_x = 0;
        return out;
    }
    out.n_hidden = nc - out.n;
    out.end_x = if (out.more.w > 0) out.more.x + out.more.w else out.rects[out.n - 1].x + out.rects[out.n - 1].w;
    return out;
}

/// Safe rect for the project title in `live_ui.emitBar` (never collides with preset tabs or Collab).
pub fn safeTitleRect(v: *const View, e: *const draw.Emitter, L: Layout, name: []const u8) Rect {
    const sl = stripLayout(v, L);
    const lo = sl.end_x + 10;
    const hi = rightClusterStart(v, L) - 8;
    const avail = hi - lo;
    if (avail < 48) return .{ .x = lo, .y = L.top.y, .w = 0, .h = 0 };
    const want = @min(e.measure(.xs_medium, name) + 8, @min(avail, L.top.w * 0.28));
    var x = L.top.x + (L.top.w - want) / 2;
    if (x < lo or x + want > hi) x = lo + (avail - want) / 2;
    return .{ .x = x, .y = L.top.y, .w = want, .h = L.top.h };
}

// ------------------------------------------------------------------ drawing

pub fn emit(v: *View, e: *draw.Emitter, L: Layout) void {
    if (L.top.h < 20) return;
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };

    // Track dropdown button
    const tr = trackRect(L);
    if (tr.w > 0) {
        const open = v.ctx.open and v.ctx.panel == .track;
        v.button(e, tr, "Track", open, t.accent, full);
        v.node(.track_button, tr, full);
    }

    // View dropdown button
    const vr = viewRect(L);
    if (vr.w > 0) {
        const open = v.ctx.open and v.ctx.panel == .view;
        v.button(e, vr, "View", open, t.accent, full);
        v.node(.view_button, vr, full);
    }

    // Compact Preset Tab Strip
    const sl = stripLayout(v, L);
    if (sl.n == 0) return;
    var eb: [64]av.Entry = undefined;
    const es = av.entries(v, &eb);

    if (sl.sep_x > 0) {
        e.rect(.{ .x = sl.sep_x, .y = L.top.y + 5, .w = 1, .h = @max(10, L.top.h - 10) }, t.line_divider, 0, full);
    }

    for (0..sl.n) |i| {
        const ei = sl.entry_idx[i];
        if (ei >= es.len) continue;
        const ent = es[ei];
        const r = sl.rects[i];
        const lab = shortLabel(ent);
        // Flat, native-minimal active state: raised fill + crisp 2 pt bottom accent bar
        if (ent.active) {
            e.rect(r, t.surface_hover, t.radius_sm, full);
            e.rect(.{ .x = r.x + 2, .y = r.y + r.h - 2, .w = @max(0, r.w - 4), .h = 2 }, t.accent, 0, full);
            const lw = e.measure(.micro, lab);
            vw.textFit(e, .micro, lab, r.x + @max(3, (r.w - lw) / 2), r.y + r.h / 2 + 3, t.text_primary, r.w - 6, r.intersect(full));
        } else {
            e.rect(r, t.surface_inset, t.radius_sm, full);
            const lw = e.measure(.micro, lab);
            const off_c = if (t.control_text != 0) t.control_text else t.text_secondary;
            vw.textFit(e, .micro, lab, r.x + @max(3, (r.w - lw) / 2), r.y + r.h / 2 + 3.5, off_c, r.w - 6, r.intersect(full));
        }
        v.node(.{ .preset_tab = ei }, r, full);
    }

    if (sl.more.w > 0) {
        const open = v.ctx.open and v.ctx.panel == .preset_overflow;
        v.button(e, sl.more, "\u{2026}", open, t.accent, full);
        v.node(.preset_more, sl.more, full);
    }
}

// ------------------------------------------------------------------ input & dropdowns

pub fn pressTrack(v: *View) void {
    if (v.ctx.open and v.ctx.panel == .track) return cm.close(v);
    presence.openDrop(v, .track, at.nil, trackRect(v.layout()));
}

pub fn pressView(v: *View) void {
    if (v.ctx.open and v.ctx.panel == .view) return cm.close(v);
    presence.openDrop(v, .view, at.nil, viewRect(v.layout()));
}

pub fn pressPreset(v: *View, entry_idx: u8) void {
    var eb: [64]av.Entry = undefined;
    const es = av.entries(v, &eb);
    if (entry_idx < es.len) av.activate(v, es[entry_idx]);
}

pub fn pressMore(v: *View) void {
    if (v.ctx.open and v.ctx.panel == .preset_overflow) return cm.close(v);
    const sl = stripLayout(v, v.layout());
    if (sl.more.w <= 0) return;
    presence.openDrop(v, .preset_overflow, at.nil, sl.more);
}

/// Compact overflow menu for `…`: ONLY the candidate workspaces that did not fit in the strip,
/// plus `"All Layouts & Looks…"` at the bottom (never duplicating the full `.layouts` menu).
pub fn buildPresetOverflowMenu(v: *View, s: *cm.State) void {
    const sl = stripLayout(v, v.layout());
    var eb: [64]av.Entry = undefined;
    const es = av.entries(v, &eb);
    var b: [64]u8 = undefined;
    for (es, 0..) |e, k| {
        if (!isStripCandidate(e, k)) continue;
        var visible = false;
        for (sl.entry_idx[0..sl.n]) |shown| if (shown == k) {
            visible = true;
            break;
        };
        if (visible) continue;
        const lab = if (e.user) (std.fmt.bufPrint(&b, "{s} (yours)", .{e.label}) catch e.label) else e.label;
        _ = cm.add(s, cm.nil, lab, .{ .setting = .{ .ws_tab = @intCast(k) } }, e.active);
    }
    _ = cm.add(s, cm.nil, "All Layouts & Looks\u{2026}", .{ .setting = .layout_look }, null);
}

pub fn buildTrackMenu(v: *View, s: *cm.State) void {
    const top = cm.nil;
    _ = cm.add(s, top, "Add Audio Track  \u{2318}T", .{ .track_menu = @intFromEnum(TrackAct.add_audio) }, null);
    _ = cm.add(s, top, "Add MIDI Track  \u{21e7}\u{2318}T", .{ .track_menu = @intFromEnum(TrackAct.add_midi) }, null);
    _ = cm.add(s, top, "Add Effect Layer", .{ .track_menu = @intFromEnum(TrackAct.add_fx_layer) }, null);
    if (v.sel_track != null) {
        _ = cm.add(s, top, "Effect Layer for Selected", .{ .track_menu = @intFromEnum(TrackAct.add_fx_layer_sel) }, null);
    }
    _ = cm.add(s, top, "Add Return Track  \u{2325}\u{2318}T", .{ .track_menu = @intFromEnum(TrackAct.add_return) }, null);

    if (v.sel_track) |tid| if (v.project) |p| if (p.trackIndex(tid)) |ti| {
        const tr = &p.tracks.items[ti];
        if (tr.role != .main) {
            _ = cm.add(s, top, "Rename Track  \u{2318}R", .{ .track_menu = @intFromEnum(TrackAct.rename) }, null);
            _ = cm.add(s, top, "Group Tracks  \u{2318}G", .{ .track_menu = @intFromEnum(TrackAct.group) }, null);
            if (tr.role == .group or tr.parent != core.project.none) {
                _ = cm.add(s, top, "Ungroup Tracks  \u{21e7}\u{2318}G", .{ .track_menu = @intFromEnum(TrackAct.ungroup) }, null);
            }
            if (tr.role == .normal) {
                if (tr.freeze.media == 0) {
                    _ = cm.add(s, top, "Freeze Track", .{ .track_menu = @intFromEnum(TrackAct.freeze) }, null);
                } else {
                    _ = cm.add(s, top, "Unfreeze Track", .{ .track_menu = @intFromEnum(TrackAct.unfreeze) }, null);
                    _ = cm.add(s, top, "Flatten Track", .{ .track_menu = @intFromEnum(TrackAct.flatten) }, null);
                }
            }
            _ = cm.add(s, top, "Delete Track  \u{2318}\u{232b}", .{ .track_menu = @intFromEnum(TrackAct.delete) }, null);
        }
    };
}

pub fn trackAct(v: *View, k: u8) void {
    const p = v.project orelse return;
    switch (@as(TrackAct, @enumFromInt(@min(k, @intFromEnum(TrackAct.delete))))) {
        .add_audio => v.addAudioTrack(p),
        .add_midi => @import("arrsel_ui.zig").addMidiTrack(v, p),
        .add_fx_layer => vw.fx_layer.addFxLayer(v, p, false),
        .add_fx_layer_sel => vw.fx_layer.addFxLayer(v, p, true),
        .add_return => v.req(.add_return),
        .group => _ = @import("trackorg_ui.zig").groupKey(v, p, .{ .cmd = true }),
        .ungroup => _ = @import("trackorg_ui.zig").groupKey(v, p, .{ .cmd = true, .shift = true }),
        .rename => {
            v.sel_clip = null;
            if (!vw.arrsel.run(v, "arr.rename")) av.say(v, "Select a track first", .{});
        },
        .freeze => if (v.sel_track) |tid| v.req(.{ .track_render = .{ .track = tid, .op = .freeze } }),
        .unfreeze => if (v.sel_track) |tid| v.req(.{ .track_render = .{ .track = tid, .op = .unfreeze } }),
        .flatten => if (v.sel_track) |tid| v.req(.{ .track_render = .{ .track = tid, .op = .flatten } }),
        .delete => if (v.sel_track) |tid| if (p.trackIndex(tid)) |ti| if (p.tracks.items[ti].role != .main) {
            v.edit(.{ .remove_track = .{ .track = tid } }, 0);
            v.sel_track = null;
        },
    }
}

fn areaShown(v: *const View, ed: at.Editor) bool {
    var sol: at.Solution = .{};
    av.solve(v, &sol);
    return av.tree(v).findEditor(&sol, ed) != null;
}

fn toggleEditorArea(v: *View, ed: at.Editor) void {
    const t = av.tree(v);
    for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
        const i: u16 = @intCast(ii);
        if (!n.live or n.editor != ed or t.floatOf(i) != null) continue;
        var k = i;
        const par = t.nodes[k].parent;
        if (t.nodes[k].toggle.len > 0 and par != at.nil and t.nodes[par].parent != at.nil and t.nodes[par].toggle.eql(t.nodes[k].toggle.slice())) k = par;
        _ = av.apply(v, k, .toggle) catch {};
        return;
    }
    // Not in this workspace yet: split it cleanly next to main
    _ = av.apply(v, sm.layoutArea(v), .{ .split = .{ .dir = .vertical, .frac = 0.72, .editor = ed } }) catch {};
}

fn setMainEditor(v: *View, ed: at.Editor) void {
    const t = av.tree(v);
    const id = t.find("main") orelse sm.layoutArea(v);
    _ = av.apply(v, id, .{ .set_editor = ed }) catch {};
}

pub fn buildViewMenu(v: *View, s: *cm.State) void {
    const top = cm.nil;
    const mv = av.mainView(v);
    _ = cm.add(s, top, "Arrangement View", .{ .view_menu = @intFromEnum(ViewAct.main_arrange) }, mv == .arrangement);
    _ = cm.add(s, top, "Session View", .{ .view_menu = @intFromEnum(ViewAct.main_session) }, mv == .session);
    _ = cm.add(s, top, "Mixer View", .{ .view_menu = @intFromEnum(ViewAct.main_mixer) }, mv == .mixer);

    const panels = cm.add(s, top, "Panels", .sub, null);
    _ = cm.add(s, panels, "Detail / Devices  \u{21e7}\u{21e5}", .{ .view_menu = @intFromEnum(ViewAct.toggle_detail) }, !v.bottom_collapsed);
    _ = cm.add(s, panels, "Browser", .{ .view_menu = @intFromEnum(ViewAct.toggle_browser) }, areaShown(v, .browser));
    _ = cm.add(s, panels, "Overview", .{ .view_menu = @intFromEnum(ViewAct.toggle_overview) }, areaShown(v, .overview));
    _ = cm.add(s, panels, "Info", .{ .view_menu = @intFromEnum(ViewAct.toggle_info) }, areaShown(v, .info));
    _ = cm.add(s, panels, "Status Bar", .{ .view_menu = @intFromEnum(ViewAct.toggle_status) }, areaShown(v, .status_bar));
    _ = cm.add(s, panels, "History  \u{21e7}\u{2318}H", .{ .view_menu = @intFromEnum(ViewAct.toggle_history) }, sm.historyShown(v));
    _ = cm.add(s, panels, "Helix ATG Slice (PDB 8EE9)", .{ .view_menu = @intFromEnum(ViewAct.toggle_helix) }, areaShown(v, .helix_slice));

    if (lh.on(v)) {
        const hdrs = cm.add(s, top, "Track Headers", .sub, null);
        _ = cm.add(s, hdrs, "In / Out  \u{2325}\u{2318}I", .{ .view_menu = @intFromEnum(ViewAct.toggle_io) }, v.lh.show[0]);
        _ = cm.add(s, hdrs, "Sends  \u{2325}\u{2318}S", .{ .view_menu = @intFromEnum(ViewAct.toggle_sends) }, v.lh.show[1]);
        _ = cm.add(s, hdrs, "Returns  \u{2325}\u{2318}R", .{ .view_menu = @intFromEnum(ViewAct.toggle_returns) }, v.lh.show[2]);
        _ = cm.add(s, hdrs, "Mixer  \u{2325}\u{2318}M", .{ .view_menu = @intFromEnum(ViewAct.toggle_mixer_hdr) }, v.lh.show[3]);
    }

    if (v.project) |p| {
        const cur_wm = v.currentViewMode(p);
        const wf = cm.add(s, top, "Waveform View", .sub, null);
        _ = cm.add(s, wf, "Clip colour", .{ .view_menu = @intFromEnum(ViewAct.wf_clip) }, cur_wm == .clip_colour);
        _ = cm.add(s, wf, "Rainbow", .{ .view_menu = @intFromEnum(ViewAct.wf_rainbow) }, cur_wm == .rainbow);
        _ = cm.add(s, wf, "3-band", .{ .view_menu = @intFromEnum(ViewAct.wf_3band) }, cur_wm == .three_band);
        _ = cm.add(s, wf, "Spectrogram", .{ .view_menu = @intFromEnum(ViewAct.wf_spec) }, cur_wm == .spectrogram);
        _ = cm.add(s, wf, "Cycle View  V", .{ .view_menu = @intFromEnum(ViewAct.wf_cycle) }, null);
    }

    _ = cm.add(s, top, "Fit Song", .{ .view_menu = @intFromEnum(ViewAct.fit_song) }, null);
    _ = cm.add(s, top, "Layout & Look\u{2026}  \u{21e7}\u{2325}\u{2318}W", .{ .view_menu = @intFromEnum(ViewAct.layout_look) }, null);
    _ = cm.add(s, top, "Command Palette\u{2026}  \u{2318}K", .{ .view_menu = @intFromEnum(ViewAct.palette) }, null);

    const win_m = cm.add(s, top, "Window Size", .sub, null);
    _ = cm.add(s, win_m, "Fill / Restore  \u{2303}\u{2325}\u{21a9}", .{ .view_menu = @intFromEnum(ViewAct.win_fill) }, null);
    _ = cm.add(s, win_m, "Left Half  \u{2303}\u{2325}\u{2190}", .{ .view_menu = @intFromEnum(ViewAct.win_left) }, null);
    _ = cm.add(s, win_m, "Right Half  \u{2303}\u{2325}\u{2192}", .{ .view_menu = @intFromEnum(ViewAct.win_right) }, null);
    _ = cm.add(s, win_m, "Center", .{ .view_menu = @intFromEnum(ViewAct.win_center) }, null);

    const tools = cm.add(s, top, "Developer Tools", .sub, null);
    _ = cm.add(s, tools, "Inspector", .{ .view_menu = @intFromEnum(ViewAct.tool_inspector) }, areaShown(v, .inspector));
    _ = cm.add(s, tools, "Command Line", .{ .view_menu = @intFromEnum(ViewAct.tool_cmd) }, areaShown(v, .cmdline));
    _ = cm.add(s, tools, "System Log", .{ .view_menu = @intFromEnum(ViewAct.tool_log) }, areaShown(v, .syslog));
}

pub fn viewAct(v: *View, k: u8) void {
    switch (@as(ViewAct, @enumFromInt(@min(k, @intFromEnum(ViewAct.win_center))))) {
        .main_arrange => setMainEditor(v, .arrangement),
        .main_session => setMainEditor(v, .session),
        .main_mixer => setMainEditor(v, .mixer),
        .toggle_detail => v.toggleBottom(),
        .toggle_history => sm.toggleHistory(v),
        .toggle_helix => toggleEditorArea(v, .helix_slice),
        .toggle_io => _ = lh.toggleAction(v, "view.io"),
        .toggle_sends => _ = lh.toggleAction(v, "view.sends"),
        .toggle_returns => _ = lh.toggleAction(v, "view.returns"),
        .toggle_mixer_hdr => _ = lh.toggleAction(v, "view.mixer"),
        .fit_song => if (v.project) |p| vw.zoom.fitSong(v, v.layout(), p),
        .layout_look => @import("layout_look_ui.zig").open(v, null),
        .palette => @import("palette.zig").toggle(v),
        .tool_inspector => sm.showTool(v, .inspector),
        .tool_cmd => sm.showTool(v, .cmdline),
        .tool_log => sm.showTool(v, .syslog),
        .toggle_browser => toggleEditorArea(v, .browser),
        .toggle_overview => toggleEditorArea(v, .overview),
        .toggle_info => toggleEditorArea(v, .info),
        .toggle_status => toggleEditorArea(v, .status_bar),
        .wf_clip => if (v.project) |p| v.setGlobalViewMode(p, .clip_colour),
        .wf_rainbow => if (v.project) |p| v.setGlobalViewMode(p, .rainbow),
        .wf_3band => if (v.project) |p| v.setGlobalViewMode(p, .three_band),
        .wf_spec => if (v.project) |p| v.setGlobalViewMode(p, .spectrogram),
        .wf_cycle => if (v.project) |p| v.setGlobalViewMode(p, vw.nextMode(v.currentViewMode(p))),
        .win_fill => v.req(.{ .window_snap = .fill_toggle }),
        .win_left => v.req(.{ .window_snap = .left_half }),
        .win_right => v.req(.{ .window_snap = .right_half }),
        .win_center => v.req(.{ .window_snap = .center }),
    }
}

// ------------------------------------------------------------------ MCP tree

pub fn treeId(buf: []u8, t: vw.Target) []const u8 {
    return switch (t) {
        .track_button => "transport.track",
        .view_button => "transport.view",
        .preset_tab => |k| std.fmt.bufPrint(buf, "transport.preset.{d}", .{k}) catch "",
        .preset_more => "transport.preset.more",
        else => "",
    };
}

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout) !void {
    const F = std.fmt.bufPrint;
    var b1: [128]u8 = undefined;
    var idb: [64]u8 = undefined;
    const put = View.put;

    const tr = trackRect(L);
    try put(w, first, filter, .{
        .id = "transport.track",
        .parent = "transport",
        .role = "button",
        .name = "Track",
        .rect = tr,
        .visible = L.top.h >= 20 and tr.w > 0,
        .extra = try F(&b1, ",\"open\":{},\"haspopup\":\"menu\"", .{v.ctx.open and v.ctx.panel == .track}),
        .actions = "[\"click\"]",
    });
    const vr = viewRect(L);
    try put(w, first, filter, .{
        .id = "transport.view",
        .parent = "transport",
        .role = "button",
        .name = "View",
        .rect = vr,
        .visible = L.top.h >= 20 and vr.w > 0,
        .extra = try F(&b1, ",\"open\":{},\"haspopup\":\"menu\"", .{v.ctx.open and v.ctx.panel == .view}),
        .actions = "[\"click\"]",
    });

    const sl = stripLayout(v, L);
    var eb: [64]av.Entry = undefined;
    const es = av.entries(v, &eb);
    for (0..sl.n) |i| {
        const ei = sl.entry_idx[i];
        if (ei >= es.len) continue;
        const ent = es[ei];
        try put(w, first, filter, .{
            .id = try F(&idb, "transport.preset.{d}", .{ei}),
            .parent = "transport",
            .role = "button",
            .name = ent.label,
            .rect = sl.rects[i],
            .visible = true,
            .extra = try F(&b1, ",\"checked\":{}", .{ent.active}),
            .actions = "[\"click\"]",
        });
    }
    if (sl.more.w > 0) {
        try put(w, first, filter, .{
            .id = "transport.preset.more",
            .parent = "transport",
            .role = "button",
            .name = "More workspaces",
            .rect = sl.more,
            .visible = true,
            .extra = try F(&b1, ",\"open\":{},\"haspopup\":\"menu\"", .{v.ctx.open and v.ctx.panel == .preset_overflow}),
            .actions = "[\"click\"]",
        });
    }
}

// ------------------------------------------------------------------ unit tests

test "D202 topbar navigation: dropdowns + preset buttons never overlap across widths and switch workspaces" {
    const gpa = std.testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    var v = try View.init(gpa, tk.defaults());
    defer v.deinit();
    av.startup(&v, "design/presets", null);

    // Check zero-overlap geometry at 800, 1024, 1440, 1920
    for ([_]f32{ 800, 1024, 1440, 1920 }) |w| {
        v.resize(w, 900, 2);
        _ = v.update(&p, .{}, .{});
        const L = v.layout();
        const fr = fm.rect(L);
        const er = em.rect(L);
        const tr = trackRect(L);
        const vr = viewRect(L);
        const sl = stripLayout(&v, L);
        const right = rightClusterStart(&v, L);
        try std.testing.expect(er.x >= fr.x + fr.w);
        try std.testing.expect(tr.x >= er.x + er.w);
        try std.testing.expect(vr.x >= tr.x + tr.w);
        try std.testing.expect(sl.n >= 3);
        try std.testing.expect(sl.end_x <= right);
        // Wide widths fit all core workflow presets -> no redundant `…` overflow button
        if (w >= 1440) {
            try std.testing.expectEqual(@as(usize, 0), sl.n_hidden);
            try std.testing.expectEqual(@as(f32, 0), sl.more.w);
            try std.testing.expect(v.findNode(.preset_more) == null);
        }
    }

    // Narrow width forces preset overflow: `…` appears and lists ONLY hidden workspaces + "All Layouts & Looks…"
    v.resize(720, 900, 2);
    _ = v.update(&p, .{}, .{});
    const sl_narrow = stripLayout(&v, v.layout());
    try std.testing.expect(sl_narrow.n_hidden > 0);
    try std.testing.expect(sl_narrow.more.w > 0);
    pressMore(&v);
    try std.testing.expect(v.ctx.open and v.ctx.panel == .preset_overflow and v.ctx.style == .list);
    try std.testing.expectEqual(@as(usize, sl_narrow.n_hidden + 1), v.ctx.n);
    try std.testing.expectEqualStrings("All Layouts & Looks\u{2026}", v.ctx.items[v.ctx.n - 1].text());
    // Must not duplicate already-visible presets or the full .layouts submenus ("Window", "Tools", etc.)
    var eb0: [64]av.Entry = undefined;
    const es0 = av.entries(&v, &eb0);
    for (v.ctx.items[0 .. v.ctx.n - 1]) |it| {
        for (sl_narrow.entry_idx[0..sl_narrow.n]) |shown| {
            try std.testing.expect(!std.mem.eql(u8, it.text(), es0[shown].label));
        }
        try std.testing.expect(!std.mem.eql(u8, it.text(), "Window"));
    }
    cm.close(&v);

    // Click a non-active preset button (e.g. entry 1 = Production) -> workspace switches immediately
    v.resize(1440, 900, 2);
    _ = v.update(&p, .{}, .{});
    var eb: [64]av.Entry = undefined;
    const es = av.entries(&v, &eb);
    try std.testing.expect(es.len >= 3);
    var target_id_buf: [64]u8 = undefined;
    const target_id = target_id_buf[0..es[1].id.len];
    @memcpy(target_id, es[1].id);
    const btn = v.findNode(.{ .preset_tab = 1 }) orelse return error.MissingPresetButton;
    const cx = btn.rect.x + btn.rect.w / 2;
    const cy = btn.rect.y + btn.rect.h / 2;
    try v.inject(.{ .pointer_down = .{ .x = cx, .y = cy } });
    try v.inject(.{ .pointer_up = .{ .x = cx, .y = cy } });
    _ = v.update(&p, .{}, .{});
    try std.testing.expectEqualStrings(target_id, av.cur(&v).id.slice());

    // Open Track dropdown and add an Effect Layer via menu
    pressTrack(&v);
    try std.testing.expect(v.ctx.open and v.ctx.panel == .track);
    var fx_idx: ?u8 = null;
    for (v.ctx.items[0..v.ctx.n], 0..) |it, k| {
        if (std.mem.eql(u8, it.text(), "Add Effect Layer")) fx_idx = @intCast(k);
    }
    try std.testing.expect(fx_idx != null);
    cm.choose(&v, fx_idx.?);
    for (v.requests.items) |req| if (req == .edit) {
        _ = try p.apply(gpa, req.edit.cmd);
    };
    try std.testing.expectEqual(@as(usize, 1), p.tracks.items.len);
    try std.testing.expectEqual(core.project.TrackRole.fx_layer, p.tracks.items[0].role);
}

test "Tool panel shows last selected device by default, and V cycles waveform view in Arrangement + Clip View" {
    const gpa = std.testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 10);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Lead") } })).created;
    const eq1 = (try p.apply(gpa, .{ .add_device = .{ .track = t1, .kind = .eq } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Empty") } })).created;
    const c1 = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = 4 * core.time.ticks_per_quarter } })).created;

    var v = try View.init(gpa, tk.defaults());
    defer v.deinit();
    av.startup(&v, "design/presets", null);
    v.resize(1440, 900, 2);

    // 1. Tool panel: selecting t1 remembers eq1 as last_tool_dev, so even after switching to t2 (no devices),
    //    toolDevice still defaults to eq1 instead of blank.
    v.sel_track = t1;
    v.sel_device = eq1;
    _ = v.update(&p, .{}, .{});
    try std.testing.expectEqual(eq1, v.ws.last_tool_dev);
    v.sel_track = t2;
    v.sel_device = null;
    _ = v.update(&p, .{}, .{});
    // Switch to Mixing (which has a Tool editor area) and check toolDevice
    if (av.findWs(&v, "mixing")) |mk| {
        av.switchTo(&v, mk);
        _ = v.update(&p, .{}, .{});
        const tool_node = av.tree(&v).find("tool") orelse return error.MissingToolNode;
        try std.testing.expectEqual(@as(?core.Id, eq1), vw.editors.toolDevice(&v, tool_node));
    }

    // 2. Pressing V cycles waveform mode across all 4 modes (Clip colour -> Rainbow -> 3-band -> Spectrogram)
    //    and Clip View follows V too.
    av.switchTo(&v, av.findWs(&v, "arrange_session").?);
    v.sel_track = t1;
    v.sel_clip = c1;
    vw.clip_view.open(&v, &p, c1);
    _ = v.update(&p, .{}, .{});
    try std.testing.expectEqual(core.ViewMode.clip_colour, v.currentViewMode(&p));
    try v.inject(.{ .key = .{ .key = .v } });
    _ = v.update(&p, .{}, .{});
    try std.testing.expectEqual(core.ViewMode.rainbow, v.currentViewMode(&p));
    try v.inject(.{ .key = .{ .key = .v } });
    _ = v.update(&p, .{}, .{});
    try std.testing.expectEqual(core.ViewMode.three_band, v.currentViewMode(&p));
    try v.inject(.{ .key = .{ .key = .v } });
    _ = v.update(&p, .{}, .{});
    try std.testing.expectEqual(core.ViewMode.spectrogram, v.currentViewMode(&p));
}
