//! M5 reactive UI: hover, pressed and keyboard-focus states for every interactive node, and the
//! mouse cursor that goes with them (docs/m5/layout.md). D36: states switch instantly.
//!
//! - `View.hover` = topmost hit target under the pointer, updated on every pointer move and
//!   again after each layout (so it follows the UI moving under a still pointer);
//!   `View.hover_serial` changes only when it does (redraw hint).
//! - `View.pressed` = the target the pointer went down on, until it is released.
//! - `View.focus` = keyboard focus: Tab walks the buttons/toggles/chips on screen in paint order,
//!   Return activates the focused one, Esc drops it; the ring only shows after Tab.
//! - One generic overlay draws the states (`state.hover` / `state.pressed` tokens, focus ring
//!   in `focus.ring`), so every button, chip, toggle, tab, param row, knob and palette item gets
//!   them without per-widget code. Dividers keep their accent line (areas_ui).
//! - Cursors: pointing hand on buttons and value controls, open/closed hand on things you move
//!   (clips, notes, handles, the loop), left-right / up-down arrows on edges and dividers.
//! - `ui_get_tree`: the matching node gets `"hovered":true`, `"pressed":true`, `"focused":true`.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");

const View = vw.View;
const Target = vw.Target;
const Rect = draw.Rect;

pub const Kind = enum { none, button, value, grab, resize_ew, resize_ns };

/// What a target does under the pointer.
pub fn kind(t: Target) Kind {
    return switch (t) {
        .row => |h| vw.rows.kind(h),
        .station => |h| vw.station.kindOf(h.code),
        .fx => |h| vw.fx_layer.kind(h),
        .add_fx_layer, .update_button, .track_button, .view_button, .preset_tab, .preset_more, .loud_apply, .helix_btn => .button,
        .rv_set, .play, .stop, .record, .loop_toggle, .punch_in_toggle, .punch_out_toggle, .tap_tempo, .capture_midi, .auto_record, .add_track, .add_midi_track, .add_return, .mute, .solo, .arm, .fold, .add_eq, .eq_bypass, .eq_band_toggle, .device_tab, .add_shaper, .plugin_sandbox, .plugin_editor, .save_panel, .auto_toggle, .add_mod, .mod_card, .mod_on, .mod_remove, .mod_source, .auto_lane_on, .auto_lane_remove, .shape_select, .shape_toggle, .shape_chip_target, .shape_chip_rate, .clip_warp, .clip_warp_mode, .clip_transpose, .clip_beats, .clip_gain_step, .clip_loop, .clip_loop_step, .fx_key, .palette_item, .palette_orb, .palette_chip, .collab_button, .settings_button, .layouts_button, .help_button, .file_button, .edit_button, .guide_btn, .dialog_copy, .dialog_start, .dialog_stop, .dialog_join, .dialog_close, .peer, .area_editor, .pr_tool, .pr_root, .pr_mode, .pr_chord, .pr_ghosts, .pr_others, .track_header, .auto_lane, .shaper_add, .shaper_add_kind, .shaper_module_remove, .shaper_preset_menu, .shaper_preset_cat, .shaper_preset, .shaper_input, .eq_cfg, .eq_menu => .button,
        .gain, .pan, .width, .send, .tempo, .position, .plugin_param, .panel_param, .panel_xy, .fx_param, .rv_knob, .shape_depth, .shape_phase, .mod_macro, .piano_vel, .shaper_param, .eq_ctl => .value,
        .clip, .midi_clip, .piano_note, .loop_body, .eq_band, .shape_point, .auto_point, .mod_handle, .rv_handle, .helix_canvas => .grab,
        .clip_l, .clip_r, .midi_clip_l, .midi_clip_r, .piano_note_r, .loop_l, .loop_r, .fade_in, .fade_out, .dev_resize => .resize_ew,
        .track_resize => .resize_ns,
        .divider => |d| if (d == .headers) .resize_ew else .resize_ns,
        .area_chip, .area_here, .area_menu_item, .float_button, .browser_folder, .browser_row, .tool_pick, .ctx_item, .step_cell, .pattern_row, .edit_mode_chip, .gain_line_toggle, .win_config, .clip_list_row, .mix_insert, .mix_insert_add, .ae_pick, .ae_button, .ae_shape, .takes_toggle, .take_btn, .link_badge, .sess_launch, .sess_stop, .sess_scene, .sess_ctl, .dt_field, .dt_btn, .dt_token, .dt_hit, .hist_node, .hist_seg, .hist_branch, .hist_link, .hist_btn => .button,
        .sess_slot => .grab,
        .ae_stretch => .resize_ew,
        .mix_fader, .mix_crossfader => .value,
        .mix_xfade => .button,
        .warp_marker => .grab,
        .cv => |h| switch (h.part) {
            .marker, .trans_user, .trans_det, .gain_pt, .loop_body => .grab,
            .start_m, .end_m, .loop_l, .loop_r => .resize_ew,
            .transpose, .detune, .seg_bpm, .tenv => .value,
            .body, .ruler, .strip, .loopbar, .hiq, .edit => .none,
            else => .button,
        },
        .clip_gain => .resize_ns,
        .lane_fold, .view_switch, .track_io => .button,
        .live_br => .button,
        .live => |h| switch (h.kind) {
            .loop_start, .loop_len => .value,
            .locator => .grab,
            .loc_row, .time_ruler, .grid => .none,
            else => .button,
        },
        .clip_gain_bar => .value,
        .gain_point => .grab,
        .area_corner, .float_header => .grab,
        .area_split => |id| if (id >> 31 == 1) .resize_ew else .resize_ns,
        else => .none,
    };
}

pub fn cursor(v: *const View) T.Cursor {
    return switch (v.drag) {
        .none => if (@import("stretch_ui.zig").hoverCursor(v)) .stretch else switch (kind(v.hover)) {
            .none => .arrow,
            .button, .value => .pointing_hand,
            .grab => .open_hand,
            .resize_ew => .resize_ew,
            .resize_ns => .resize_ns,
        },
        .divider => |d| if (d.which == .headers) .resize_ew else .resize_ns,
        .dev_resize, .trim_l, .trim_r, .midi_trim_l, .midi_trim_r, .midi_create, .pr_resize, .fade => .resize_ew,
        .track_resize => .resize_ns,
        .row => vw.rows.dragCursor(v),
        .fx => |d| vw.fx_layer.dragCursor(d),
        .stretch => .stretch,
        .sel_drag => if (!v.sd.moved) .closed_hand else if (v.sd.copy) .copy else .closed_hand,
        .sess_clip => |d| if (d.dragging and d.copy) .copy else .pointing_hand,
        .rack_pad => |d| if (d.moved and d.copy) .copy else .closed_hand,
        .clip_move, .midi_move, .pr_move, .band, .shape_point, .auto_point, .mod_route, .rack_pan, .palette_item, .palette_orb, .rv_handle => .closed_hand,
        .loop => |d| if (d.part == .body) .closed_hand else .resize_ew,
        .ruler_zoom, .pr_ruler_zoom => .arrow,
        .area_corner, .area_tear, .float_move, .browser_item => .closed_hand,
        .area_split => |d| if (d.horiz) .resize_ew else .resize_ns,
        .overview_seek => .arrow,
        else => .pointing_hand, // value drags (gain, pan, params, tempo …)
    };
}

/// Topmost node drawn for `t` (paint order).
pub fn topNode(v: *const View, t: Target) ?vw.Node {
    var i = v.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (std.meta.eql(v.nodes.items[i].target, t)) return v.nodes.items[i];
    }
    return null;
}

/// After layout: re-resolve what is under the (possibly still) pointer.
pub fn refreshHover(v: *View) void {
    if (v.drag != .none) return;
    setHover(v, v.hitTest(v.pointer[0], v.pointer[1]));
}

pub fn setHover(v: *View, t: Target) void {
    if (std.meta.eql(v.hover, t)) return;
    v.hover = t;
    v.hover_serial +%= 1;
}

// ------------------------------------------------------------------ drawing

fn overlay(e: *draw.Emitter, n: vw.Node, c: tk.Rgba, radius: f32) void {
    const r = n.rect.intersect(n.clip);
    if (r.w <= 0 or r.h <= 0) return;
    e.rect(r, c, radius, n.clip);
}

fn ring(e: *draw.Emitter, n: vw.Node, c: tk.Rgba, w: f32) void {
    const r = n.rect;
    const clip = n.clip;
    e.rect(.{ .x = r.x - w, .y = r.y - w, .w = r.w + 2 * w, .h = w }, c, 0, clip);
    e.rect(.{ .x = r.x - w, .y = r.y + r.h, .w = r.w + 2 * w, .h = w }, c, 0, clip);
    e.rect(.{ .x = r.x - w, .y = r.y, .w = w, .h = r.h }, c, 0, clip);
    e.rect(.{ .x = r.x + r.w, .y = r.y, .w = w, .h = r.h }, c, 0, clip);
}

/// Last in the frame: hover, pressed and focus over whatever drew the control.
pub fn emit(v: *View, e: *draw.Emitter) void {
    const t = tokensAt(v, v.hover); // D196: the marks of the panel they lie on
    const pressed_on = v.pressed != .none and std.meta.eql(v.pressed, v.hover);
    // reverb knobs/handles and EQ v2 nodes/knobs draw their own round hover/pressed look
    // D109: so do the glass switches (the overlay would lie over the glass knob)
    const glass_sw = @import("glass_switch.zig").enabled(t) and switch (v.hover) {
        .clip_warp, .clip_loop, .plugin_sandbox => true,
        else => false,
    };
    const self_lit = glass_sw or v.hover == .rv_knob or v.hover == .rv_handle or v.hover == .eq_band or v.hover == .eq_ctl;
    if (!self_lit and (v.drag == .none or pressed_on)) switch (kind(v.hover)) {
        .button, .value, .grab => if (topNode(v, v.hover)) |n| overlay(e, n, if (pressed_on) t.state_pressed else t.state_hover, t.radius_sm),
        else => {},
    };
    if (v.focus_visible) if (topNode(v, v.focus)) |n| ring(e, n, tokensAt(v, v.focus).focus_ring, 1.5);
}

/// The tokens of the panel a control sits in (a menu or dialog over it is the app's).
fn tokensAt(v: *View, target: Target) *const @import("tokens.zig").Tokens {
    if (v.dialog != .none or v.ctx.open or v.pal.open or v.ws.menu.open) return &v.tok;
    const n = topNode(v, target) orelse return &v.tok;
    const pl = @import("panel_looks.zig");
    return pl.of(v, pl.under(v, n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2) orelse return &v.tok);
}

// ------------------------------------------------------------------ keyboard focus

fn focusable(v: *const View, n: vw.Node) bool {
    switch (n.target) {
        .piano_vel => return false, // one per note: content
        else => {},
    }
    if (kind(n.target) != .button and kind(n.target) != .value) return false; // D193: values too (⌘C ⌘V ⏎ ↑ ↓)
    const r = n.rect.intersect(n.clip);
    return r.w > 2 and r.h > 2 and r.x >= 0 and r.y >= 0 and r.x < v.w and r.y < v.h;
}

/// Tab: the next focusable node after the focused one (paint order, wraps).
pub fn focusNext(v: *View) void {
    const ns = v.nodes.items;
    var start: usize = 0;
    if (v.focus != .none) for (ns, 0..) |n, i| if (std.meta.eql(n.target, v.focus)) {
        start = i + 1;
    };
    for (0..ns.len) |k| {
        const n = ns[(start + k) % ns.len];
        if (!focusable(v, n) or std.meta.eql(n.target, v.focus)) continue;
        v.focus = n.target;
        v.focus_visible = true;
        return;
    }
}

/// Return on a focused control: where to click (the view runs the same path as the pointer).
pub fn focusPoint(v: *const View) ?[2]f32 {
    if (!v.focus_visible) return null;
    const n = topNode(v, v.focus) orelse return null;
    const r = n.rect.intersect(n.clip);
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

// ------------------------------------------------------------------ MCP tree

/// The ui_get_tree id of a target (hand-laid nodes; kit nodes are found by their tag).
pub fn treeId(v: *const View, t: Target, buf: []u8) []const u8 {
    if (t == .none) return "";
    for (v.lk.elems.items) |*el| if (el.o.tag) |tag| if (std.meta.eql(tag, t)) if (el.o.id != null) {
        const k: *vw.LK = @constCast(&v.lk);
        const s = k.idString(el);
        if (s.len <= buf.len) {
            @memcpy(buf[0..s.len], s);
            return buf[0..s.len];
        }
    };
    const p = v.project orelse return "";
    const F = std.fmt.bufPrint;
    return switch (t) {
        .play => "transport.play",
        .stop => "transport.stop",
        .record => "transport.record",
        .loop_toggle => "transport.loop",
        .punch_in_toggle => "transport.punch_in",
        .punch_out_toggle => "transport.punch_out",
        .tap_tempo => "transport.tap",
        .capture_midi => "transport.capture_midi",
        .auto_record => "transport.auto_record",
        .tempo => "transport.tempo",
        .position => "transport.position",
        .ruler => "arrangement.ruler",
        .loop_body, .loop_l, .loop_r => "arrangement.loop",
        .add_track => "arrangement.add_track",
        .add_midi_track => "arrangement.add_midi_track",
        .pr_ruler => "piano_roll.ruler",
        .divider => |d| if (d == .bottom) "area.divider.bottom" else "area.divider.headers",
        .track_header => |id| F(buf, "arrangement.track.{d}.header", .{id}) catch "",
        .strip_title => |id| F(buf, "mixer.track.{d}.title", .{id}) catch "",
        .mute => |id| F(buf, "arrangement.track.{d}.header.mute", .{id}) catch "",
        .solo => |id| F(buf, "arrangement.track.{d}.header.solo", .{id}) catch "",
        .arm => |id| F(buf, "arrangement.track.{d}.header.arm", .{id}) catch "",
        .gain => |id| F(buf, "arrangement.track.{d}.header.gain", .{id}) catch "",
        .pan => |id| F(buf, "arrangement.track.{d}.header.pan", .{id}) catch "",
        .width => |id| F(buf, "arrangement.track.{d}.header.width", .{id}) catch "",
        .track_meter => |id| F(buf, "arrangement.track.{d}.header.meter", .{id}) catch "",
        .main_meter => |id| F(buf, "arrangement.track.{d}.header.main_meter", .{id}) catch "",
        .auto_toggle => |id| F(buf, "arrangement.track.{d}.header.automation", .{id}) catch "",
        .track_resize => |id| F(buf, "arrangement.track.{d}.header.resize", .{id}) catch "",
        .lane_fold => |id| F(buf, "arrangement.track.{d}.header.fold", .{id}) catch "",
        .frozen => |id| F(buf, "arrangement.track.{d}.frozen", .{id}) catch "",
        .track_io => |id| F(buf, "arrangement.track.{d}.header.io", .{id}) catch "",
        .live => |h| @import("live_ui.zig").treeId(buf, h),
        .live_br => |h| @import("live_browser_ui.zig").treeId(buf, h),
        .view_switch => |k| F(buf, "arrangement.view_switch.{s}", .{if (k < 4) @tagName(@as(@import("live_hdr_ui.zig").Switch, @enumFromInt(k))) else "?"}) catch "",
        .dev_resize => |id| F(buf, "device_panel.device.{d}.resize", .{id}) catch "",
        .clip, .clip_l, .clip_r => |id| if (p.findClip(id)) |loc| F(buf, "arrangement.track.{d}.clip.{d}", .{ p.tracks.items[loc.track].id, id }) catch "" else "",
        .midi_clip, .midi_clip_l, .midi_clip_r => |id| blk: {
            for (p.tracks.items) |*tr| for (tr.midi_clips.items) |c| if (c.id == id) break :blk F(buf, "arrangement.track.{d}.midi_clip.{d}", .{ tr.id, id }) catch "";
            break :blk "";
        },
        .piano_note => |id| F(buf, "piano_roll.note.{d}", .{id}) catch "",
        .piano_note_r => |id| F(buf, "piano_roll.note.{d}.end", .{id}) catch "",
        .piano_grid => "piano_roll.grid",
        // UX audit F3: these had tree nodes (or now do) but no id here, so MCP saw no hover/focus
        // automation / modulator strip (UX audit F8)
        .add_mod => |a| F(buf, "arrangement.track.{d}.add_mod.{s}", .{ a.track, @tagName(a.kind) }) catch "",
        .mod_card, .mod_on, .mod_handle, .mod_remove, .mod_macro, .mod_source => |id| if (p.findModulator(id)) |loc| F(buf, "arrangement.track.{d}.mod.{d}{s}", .{ p.tracks.items[loc.track].id, id, switch (t) {
            .mod_on => ".on",
            .mod_handle => ".handle",
            .mod_remove => ".remove",
            .mod_macro => ".value",
            .mod_source => ".source",
            else => "",
        } }) catch "" else "",
        .shape_chip_rate => |id| if (p.findModulator(id)) |loc| F(buf, "arrangement.track.{d}.mod.{d}.rate", .{ p.tracks.items[loc.track].id, id }) catch "" else "",
        .auto_lane, .auto_lane_on, .auto_lane_remove => |id| if (p.findAutoLane(id)) |loc| F(buf, "arrangement.track.{d}.auto.{d}{s}", .{ p.tracks.items[loc.track].id, id, switch (t) {
            .auto_lane_on => ".on",
            .auto_lane_remove => ".remove",
            else => "",
        } }) catch "" else "",
        .auto_point => |id| if (p.findAutoPoint(id)) |loc| F(buf, "arrangement.track.{d}.auto.{d}.point.{d}", .{ p.tracks.items[loc.track].id, p.tracks.items[loc.track].auto_points.items[loc.index].lane, id }) catch "" else "",
        .collab_button => "transport.collab",
        .update_button => "transport.update",
        .settings_button => "transport.settings",
        .file_button => "transport.file",
        .edit_button => "transport.edit",
        .track_button, .view_button, .preset_tab, .preset_more => vw.topbar_nav.treeId(buf, t),
        .layouts_button => "transport.layouts",
        .add_return => "arrangement.add_return",
        .add_fx_layer => "arrangement.add_fx_layer",
        .fx => |h| vw.fx_layer.treeId(buf, h),
        .fold => |id| F(buf, "arrangement.track.{d}.header.fold", .{id}) catch "",
        .send => |sr| F(buf, "arrangement.track.{d}.header.send.{d}", .{ sr.track, sr.ret }) catch "",
        .fade_in, .fade_out => |id| if (p.findClip(id)) |loc| F(buf, "arrangement.track.{d}.clip.{d}.{s}", .{ p.tracks.items[loc.track].id, id, if (t == .fade_in) "fade_in" else "fade_out" }) catch "" else "",
        .ctx_item, .ctx_backdrop => vw.ctx_menu.treeId(v, t, buf),
        .help_backdrop => "help",
        .help_button, .guide_btn, .guide_card => @import("guide_ui.zig").treeId(t, buf),
        .ae_button, .ae_shape, .ae_stretch, .ae_pick => vw.autoedit.treeId(v, t, buf),
        .sess_slot, .sess_launch, .sess_stop, .sess_scene, .sess_ctl => vw.session_ui.treeId(v, t, buf),
        .row => |h| vw.rows.treeId(v, h, buf),
        .takes_toggle, .take_lane, .take_btn, .link_badge => @import("takes_ui.zig").treeId(v, t, buf),
        .mix_xfade => |a| F(buf, "mixer.track.{d}.xfade_{s}", .{ a.track, @tagName(a.side) }) catch "",
        .mix_crossfader => "mixer.main.crossfader",
        .mix_fader => |id| F(buf, "mixer.track.{d}.fader", .{id}) catch "",
        .mix_insert => |id| F(buf, "mixer.insert.{d}", .{id}) catch "",
        .mix_insert_add => |id| F(buf, "mixer.track.{d}.insert_add", .{id}) catch "",
        .warp_marker => |id| F(buf, "arrangement.warp_marker.{d}", .{id}) catch "",
        .clip_offline => |id| if (p.findClip(id)) |loc| F(buf, "arrangement.track.{d}.clip.{d}.offline", .{ p.tracks.items[loc.track].id, id }) catch "" else "",
        .cv => |h| switch (h.part) { // Clip View editor handles (clip_view_ui.writeTree)
            .marker => F(buf, "clip_view.marker.{d}", .{h.id}) catch "",
            .trans_user => F(buf, "clip_view.transient.{d}", .{h.id}) catch "",
            .trans_det => F(buf, "clip_view.transient.d{d}", .{@as(i64, @bitCast(h.id))}) catch "",
            .gain_pt => F(buf, "clip_view.gain_point.{d}", .{h.id}) catch "",
            .body, .ruler, .strip, .loopbar, .start_m, .end_m, .loop_l, .loop_r, .loop_body => F(buf, "clip_view.{s}", .{@tagName(h.part)}) catch "",
            else => vw.av.treeId(v, t, buf),
        },
        else => vw.av.treeId(v, t, buf),
    };
}

/// `,"hovered":true` etc. for the node with this id (appended to its states).
pub fn extra(f: View.TreeFilter, id: []const u8, buf: []u8) []const u8 {
    if (id.len == 0) return "";
    var w: std.Io.Writer = .fixed(buf);
    if (std.mem.eql(u8, id, f.hovered)) w.writeAll(",\"hovered\":true") catch {};
    if (std.mem.eql(u8, id, f.pressed)) w.writeAll(",\"pressed\":true") catch {};
    if (std.mem.eql(u8, id, f.focused)) w.writeAll(",\"focused\":true") catch {};
    return w.buffered();
}
