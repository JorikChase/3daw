//! D81 panel context menus (docs/ux/context-menus.md): right-click on an empty (inactive) part
//! of a panel — arrangement, track headers, control bar, device rack, piano roll, mixer,
//! browser and every other area — opens a short menu: a few actions for that panel and one
//! "Customize" entry whose sub-level holds the panel's customization (Look, Density, Show,
//! Layout, Save to workspace). Items keep their own right-click (EQ band menu; clips, tracks,
//! devices, notes select as before).
//!
//! One menu model, two renderings behind a setting (`Style`):
//!   list    a cascading dropdown: sub-levels open to the side on hover or click
//!   radial  a pie: the top level on a ring round the pointer, the whole wedge is the target
//!           (Fitts); a sub-level's items grow as branches out of the item the stroke reached,
//!           centred on the stroke's direction, so a choice is one stroke outwards (after the
//!           seed-garden synth's path menu; docs/ux/radial). Holding the button and dragging takes
//!           each branch on the way, coming back to the previous fork steps back, and releasing
//!           on a leaf runs it, so every centre-to-leaf path is a fixed stroke that can be
//!           flicked before the menu draws
//! D36: no animation in either.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const piano = @import("piano_ui.zig");
const zoom = @import("zoom_ui.zig");
const palette = @import("palette.zig");
const sm = @import("settings_menu.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
pub const nil: u8 = 0xff;

pub const Style = enum { list, radial };

pub const Panel = enum {
    arrangement,
    headers,
    control_bar,
    devices,
    piano,
    mixer,
    browser,
    info,
    overview,
    status_bar,
    session,
    tool,
    groove_pool,
    area,
    /// D106: the top bar's Settings dropdown (app-wide toggles; always a list).
    settings,
    /// Live workflow: right-click on an arrangement clip (State.clip).
    clip,
    /// Live workflow: right-click on a track lane or a time selection (edit and time actions).
    selection,
    /// R25 / D122: the top bar's workspace menu (every workspace and look, window; always a list).
    layouts,
    /// Sampler Rack: right-click on a pad (State.pad).
    pad,
    /// Clip View: right-click in the sample editor (View.cv.menu_frame / menu_hit).
    sample,
    /// D117: a Live-layout dropdown (key, scale, quantisation, track input / output …; always a
    /// list; live_ui.buildChoice).
    choice,
    /// D157: a right-click on something with no menu of its own: only "Report an issue…".
    report_only,

    pub fn label(p: Panel) []const u8 {
        return switch (p) {
            .arrangement => "Arrangement",
            .headers => "Tracks",
            .control_bar => "Control bar",
            .devices => "Devices",
            .piano => "Piano roll",
            .mixer => "Mixer",
            .browser => "Browser",
            .info => "Info",
            .overview => "Overview",
            .status_bar => "Status bar",
            .session => "Session",
            .tool => "Tool editor",
            .groove_pool => "Groove pool",
            .area => "Area",
            .settings => "Settings",
            .clip => "Clip",
            .selection => "Selection",
            .layouts => "Workspaces",
            .pad => "Pad",
            .sample => "Sample editor",
            .choice => "Choose",
            .report_only => "Report",
        };
    }
};

/// The looks Customize ▸ Look offers (theme ids in design/themes).
pub const looks = [_]struct { id: []const u8, label: []const u8 }{
    .{ .id = "classic", .label = "Classic" },
    .{ .id = "console", .label = "Console" },
    .{ .id = "terminal", .label = "Terminal" },
    .{ .id = "field", .label = "Field" },
    .{ .id = "minimal", .label = "Minimal" },
};

pub const densities = [_]struct { label: []const u8, zoom: f32, tracks: f32 }{
    .{ .label = "Compact", .zoom = 0.85, .tracks = 0.75 },
    .{ .label = "Normal", .zoom = 1, .tracks = 1 },
    .{ .label = "Roomy", .zoom = 1.25, .tracks = 1.5 },
};

pub const Act = union(enum) {
    sub,
    add_track,
    add_midi_track,
    add_return,
    fit_song,
    add_eq,
    add_shaper,
    find_device,
    palette,
    pr_draw,
    pr_select,
    pr_fit,
    /// D93: a quick action on the selected notes (or the clip).
    note: piano.NoteAct,
    pr_color,
    browser_fold: bool,
    look: u8,
    menu_style: Style,
    /// D106 Settings: metronome on/off and level (dB).
    metronome: bool,
    metronome_db: i8,
    // clip menu (State.clip / State.at)
    clip_rename,
    clip_color: u8,
    clip_duplicate,
    clip_split,
    clip_reverse,
    clip_consolidate,
    clip_warp: bool,
    clip_delete,
    /// Live's clip Loop switch (audio and MIDI clips).
    clip_loop,
    /// Live's lane / time-selection menu: one arrangement action (`arr_menu`).
    arr_item: u8,
    /// Track headers: the selected track's colour.
    track_color: u8,
    /// D130: Live's Freeze Track / Unfreeze Track / Flatten on the selected track.
    track_freeze,
    track_unfreeze,
    track_flatten,
    // Sampler Rack pad menu (State.pad)
    pad_rename,
    pad_clear,
    pad_duplicate,
    pad_reverse,
    pad_gate,
    pad_choke: u8,
    density: u8,
    show_area: u16,
    show_ghosts,
    show_others,
    show_gain,
    split: at.Split,
    maximize,
    float,
    detach,
    swap,
    save_ws,
    /// R25 Settings ▸ Audio / Record / MIDI and the Layouts menu (settings_menu.zig).
    setting: sm.Setting,
    /// Clip View sample editor (clip_view_ui.MenuAct).
    cv: u8,
    /// D117: item `k` of a Live-layout dropdown (live_ui.choose).
    live: u16,
    /// D156: group the browser's plug-ins (live_browser_ui.PlugGroup).
    plug_group: u8,
    /// D157: open the inline report strip for the panel the menu was opened on.
    report,
};

pub const Item = struct {
    label: [40]u8 = undefined,
    len: u8 = 0,
    act: Act,
    /// null = no check mark; true/false = toggle or radio state.
    checked: ?bool = null,
    parent: u8 = nil,
    pub fn text(i: *const Item) []const u8 {
        return i.label[0..i.len];
    }
    pub fn isSub(i: *const Item) bool {
        return i.act == .sub;
    }
};

pub const max_items = 192;
pub const max_depth = 3;

pub const State = struct {
    open: bool = false,
    /// How the open menu is drawn: `pref`, except the Settings dropdown, which is always a list.
    style: Style = .list,
    /// D89/D106/D172: the user's right-click menu style (saved with the workspace prefs). The list
    /// is the default until the D170 radial is approved; a radial chosen in Settings is kept.
    pref: Style = .list,
    /// The clip a clip menu was opened on, and the timeline tick under the pointer.
    clip: core.Id = 0,
    at: core.Tick = 0,
    /// The pad a pad menu was opened on.
    pad: core.Id = 0,
    panel: Panel = .area,
    /// D93: opened on a note — the quick note actions are the top level.
    on_notes: bool = false,
    area: u16 = at.nil,
    x: f32 = 0,
    y: f32 = 0,
    items: [max_items]Item = undefined,
    n: u8 = 0,
    /// Open sub-levels, outermost first (list: cascades; radial: the drill-in chain).
    path: [max_depth]u8 = @splat(nil),
    depth: u8 = 0,
    /// Item under the pointer / keyboard selection.
    hot: u8 = nil,
    /// Opened by a right-button press still held: a release after moving selects
    /// (press-drag-release; the radial marking gesture).
    pressed: bool = false,
    moved: bool = false,
    x0: f32 = 0,
    y0: f32 = 0,
    /// The stroke's last sample (radial mark-in-flow walks from here) and its recent trail.
    lx: f32 = 0,
    ly: f32 = 0,
    trail: [24][2]f32 = undefined,
    nt: u8 = 0,
    /// The held stroke that opened the menu is read relative to the press, not the drawn hub
    /// (D113): near a window edge the hub is clamped inwards, but the shape stays the same.
    rel: bool = false,
    /// The radial layout for the open levels (`geo`), and the key it was laid out for.
    geo: Geo = .{},
    geo_key: u64 = 0,
};

// ------------------------------------------------------------------ building

pub fn add(s: *State, parent: u8, label: []const u8, act: Act, checked: ?bool) u8 {
    if (s.n == max_items) return nil;
    var it = Item{ .act = act, .checked = checked, .parent = parent };
    it.len = @intCast(@min(label.len, it.label.len));
    @memcpy(it.label[0..it.len], label[0..it.len]);
    s.items[s.n] = it;
    s.n += 1;
    return s.n - 1;
}

/// Children of `parent` (nil = the top level), in order.
pub fn children(s: *const State, parent: u8, out: *[max_items]u8) []u8 {
    var n: usize = 0;
    for (s.items[0..s.n], 0..) |it, k| if (it.parent == parent) {
        out[n] = @intCast(k);
        n += 1;
    };
    return out[0..n];
}

pub fn countChildren(s: *const State, parent: u8) usize {
    var n: usize = 0;
    for (s.items[0..s.n]) |it| n += @intFromBool(it.parent == parent);
    return n;
}

/// The panel a right-click at `target` / (x, y) belongs to, if it is an empty part of one.
pub fn panelAt(v: *const View, target: vw.Target, x: f32, y: f32) ?struct { panel: Panel, area: u16 } {
    var s: at.Solution = .{};
    av.solve(v, &s);
    const t = av.tree(v);
    const area = t.areaAt(&s, x, y) orelse at.nil;
    const L = av.layoutFrom(v, &s);
    const p: Panel = switch (target) {
        .none => blk: {
            if (area == at.nil) return null;
            break :blk fromEditor(v, area);
        },
        .arrangement, .lane => if (x < L.lanes.x or x >= L.lanes.x + L.lanes.w) .headers else .arrangement,
        .transport_bar => .control_bar,
        .device_panel, .rack => .devices,
        .piano_grid, .piano_area, .piano_vel_lane, .piano_note, .piano_note_r => .piano,
        .area_header, .area_body => |i| fromEditor(v, i),
        .overview => .overview,
        .session_slot => .session,
        .info_body => .info,
        else => return null, // an item: its own right-click behaviour stays
    };
    return .{ .panel = p, .area = area };
}

fn fromEditor(v: *const View, i: u16) Panel {
    const t = av.tree(v);
    if (i == at.nil or i >= t.n_nodes) return .area;
    return switch (t.nodes[i].editor) {
        .arrangement => .arrangement,
        .device_chain => .devices,
        .clip => .piano,
        .mixer => .mixer,
        .browser => .browser,
        .info => .info,
        .overview => .overview,
        .status_bar => .status_bar,
        .session => .session,
        .tool => .tool,
        .groove_pool => .groove_pool,
        .control_bar => .control_bar,
        else => .area,
    };
}

/// Open the menu for a right-click at (x, y) on `target`. False when that is not a panel's
/// empty part (the caller keeps its normal handling).
pub fn openAt(v: *View, target: vw.Target, x: f32, y: f32, pressed: bool) bool {
    const pa = panelAt(v, target, x, y) orelse {
        // D157: right-click anywhere offers Report; items with a right-click of their own keep it
        if (ownRightClick(target)) return false;
        var sol: at.Solution = .{};
        av.solve(v, &sol);
        v.ctx.on_notes = false;
        open(v, .report_only, av.tree(v).areaAt(&sol, x, y) orelse at.nil, x, y);
        v.ctx.pressed = pressed;
        return true;
    };
    // D93: on a note, that note joins (or is) the selection and the note actions open
    const on_note: ?core.Id = switch (target) {
        .piano_note, .piano_note_r => |id| id,
        else => null,
    };
    if (on_note) |id| if (!v.pr.sel.contains(id)) {
        v.pr.sel.clearRetainingCapacity();
        v.pr.sel.put(v.gpa, id, {}) catch {};
    };
    v.ctx.on_notes = on_note != null;
    open(v, pa.panel, pa.area, x, y);
    v.ctx.pressed = pressed;
    return true;
}

/// Targets whose right-click does something of their own (handled after `openAt`).
fn ownRightClick(t: vw.Target) bool {
    return switch (t) {
        .eq_band, .eq_curve, .eq_ctl, .eq_cfg, .eq_menu, .area_corner, .dt_field, .dt_btn, .dt_token, .dt_hit, .ctx_item => true,
        else => false,
    };
}

pub fn open(v: *View, panel: Panel, area: u16, x: f32, y: f32) void {
    const pref = v.ctx.pref;
    const on_notes = v.ctx.on_notes and panel == .piano;
    v.ctx = .{ .open = true, .style = if (panel == .settings or panel == .layouts or panel == .choice) .list else pref, .pref = pref, .panel = panel, .area = area, .x = x, .y = y, .on_notes = on_notes, .x0 = x, .y0 = y, .lx = x, .ly = y, .rel = true };
    build(v);
    v.ws.menu.open = false;
    if (v.pal.open) palette.close(v);
}

pub fn close(v: *View) void {
    v.ctx.open = false;
    v.ctx.pressed = false;
}

fn build(v: *View) void {
    buildItems(v);
    addReport(v);
}

/// D157: every right-click menu ends with "Report an issue…" (the top bar's dropdowns are
/// left-click menus and do not; a browser Place's right-click menu does).
fn addReport(v: *View) void {
    const s = &v.ctx;
    switch (s.panel) {
        .settings, .layouts => return,
        .choice => if (v.lv.menu_kind != .br_place) return,
        else => {},
    }
    _ = add(s, nil, report_label, .report, null);
}

pub const report_label = "Report an issue\u{2026}";

fn buildItems(v: *View) void {
    const s = &v.ctx;
    const top = nil;
    if (s.panel == .report_only) return; // D157: only the Report entry
    if (s.panel == .settings) return buildSettings(v);
    if (s.panel == .layouts) return sm.buildLayouts(v, s);
    if (s.panel == .clip) return buildClip(v);
    if (s.panel == .pad) return buildPad(v);
    if (s.panel == .sample) return buildSample(v);
    if (s.panel == .choice) return @import("live_ui.zig").buildChoice(v, s);
    // a few actions for this panel
    switch (s.panel) {
        .arrangement => {
            _ = add(s, top, "Add audio track", .add_track, null);
            _ = add(s, top, "Add MIDI track", .add_midi_track, null);
            _ = add(s, top, "Fit song", .fit_song, null);
        },
        .selection => { // Live's lane / time-selection menu
            const time = add(s, top, "Time", .sub, null);
            for (arr_menu, 0..) |it, k| _ = add(s, if (it.time) time else top, it.label, .{ .arr_item = @intCast(k) }, null);
        },
        .headers, .mixer => {
            _ = add(s, top, "Add audio track", .add_track, null);
            _ = add(s, top, "Add MIDI track", .add_midi_track, null);
            _ = add(s, top, "Add return", .add_return, null);
            if (v.sel_track) |tid| if (v.project) |p| if (p.trackIndex(tid)) |ti| {
                const col = add(s, top, "Track colour", .sub, null);
                for (colour_names, 0..) |nm, k| _ = add(s, col, nm, .{ .track_color = @intCast(k) }, colourRgb(v, k) == p.tracks.items[ti].color);
                // D130, as Live: Freeze Track on a normal track; a frozen one offers Unfreeze
                // Track and Flatten
                const tr = &p.tracks.items[ti];
                if (tr.role == .normal) {
                    if (tr.freeze.media == 0) {
                        _ = add(s, top, "Freeze Track", .track_freeze, null);
                    } else {
                        _ = add(s, top, "Unfreeze Track", .track_unfreeze, null);
                        _ = add(s, top, "Flatten", .track_flatten, null);
                    }
                }
            };
        },
        .control_bar => _ = add(s, top, "Command palette", .palette, null),
        .devices => {
            _ = add(s, top, "Add EQ", .add_eq, null);
            _ = add(s, top, "Add shaper", .add_shaper, null);
            _ = add(s, top, "Find a device", .find_device, null);
        },
        .piano => {
            // D93: right-click on notes = the radial of quick note actions (selection, else clip)
            const notes = if (s.on_notes) top else add(s, top, "Note actions", .sub, null);
            for (std.enums.values(piano.NoteAct)) |na| _ = add(s, notes, piano.noteActLabel(na), .{ .note = na }, null);
            if (s.on_notes) return;
            if (v.pr.clip) |cid| { // the shown clip's own menu (Live's Clip View)
                s.clip = cid;
                clipItems(v, add(s, top, "Clip", .sub, null));
            }
            _ = add(s, top, v.pr.color_mode.label(), .pr_color, null);
            _ = add(s, top, "Draw tool", .pr_draw, v.pr.tool == .draw);
            _ = add(s, top, "Select tool", .pr_select, v.pr.tool == .select);
            _ = add(s, top, "Fit clip", .pr_fit, null);
        },
        .browser => {
            _ = add(s, top, "Collapse all", .{ .browser_fold = false }, null);
            _ = add(s, top, "Expand all", .{ .browser_fold = true }, null);
            // D156: the Plug-Ins grouping (also the column header's menu)
            const lb = @import("live_browser_ui.zig");
            const grp = add(s, top, "Group plug-ins", .sub, null);
            for (std.enums.values(lb.PlugGroup)) |pg| _ = add(s, grp, pg.label(), .{ .plug_group = @intFromEnum(pg) }, v.lv_br.plug_group == pg);
        },
        .overview => _ = add(s, top, "Fit song", .fit_song, null),
        else => {},
    }
    // the one Customize entry: Look, Density, Show, Layout, Save to workspace
    const cz = add(s, top, "Customize", .sub, null);
    const look = add(s, cz, "Look", .sub, null);
    for (looks, 0..) |l, k| _ = add(s, look, l.label, .{ .look = @intCast(k) }, std.mem.eql(u8, v.tok.look.id.slice(), l.id));
    const den = add(s, cz, "Density", .sub, null);
    const cur_d = currentDensity(v);
    for (densities, 0..) |d, k| _ = add(s, den, d.label, .{ .density = @intCast(k) }, cur_d == k);
    const show = add(s, cz, "Show", .sub, null);
    addShow(v, show);
    const lay = add(s, cz, "Layout", .sub, null);
    if (s.area != at.nil and av.tree(v).nodes[s.area].kind == .area) {
        _ = add(s, lay, "Split right", .{ .split = .vertical }, null);
        _ = add(s, lay, "Split below", .{ .split = .horizontal }, null);
        _ = add(s, lay, "Maximise", .maximize, av.tree(v).maximized == s.area);
        _ = add(s, lay, "Float", .float, null);
        _ = add(s, lay, "Own window", .detach, null);
        if (av.tree(v).nodes[s.area].n_alt > 1) _ = add(s, lay, "Swap view", .swap, null);
    }
    _ = add(s, cz, "Save to workspace", .save_ws, null);
}

/// Show ▸: the workspace parts round this panel (bars, side columns, the bottom area) and the
/// panel's own parts.
fn addShow(v: *View, show: u8) void {
    const s = &v.ctx;
    if (s.panel == .piano) {
        _ = add(s, show, "Ghost notes", .show_ghosts, v.pr.ghosts);
        _ = add(s, show, "Other tracks", .show_others, v.pr.others);
    }
    if (s.panel == .arrangement or s.panel == .selection) _ = add(s, show, "Clip gain lines", .show_gain, @import("edit_ui.zig").gainLineOn(v));
    const t = av.tree(v);
    const wanted = [_]struct { at.Editor, []const u8 }{
        .{ .overview, "Overview" },
        .{ .browser, "Browser" },
        .{ .info, "Info" },
        .{ .status_bar, "Status bar" },
        .{ .groove_pool, "Groove pool" },
        .{ .device_chain, "Detail view" },
        .{ .clip, "Detail view" },
    };
    var used: [8]u16 = @splat(at.nil);
    var nu: usize = 0;
    for (wanted) |w| {
        for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
            const i: u16 = @intCast(ii);
            if (!n.live or n.editor != w[0] or i == s.area or t.floatOf(i) != null) continue;
            // a part inside a column with its own toggle (Live's browser column) toggles the column
            var k = i;
            const par = t.nodes[k].parent;
            if (t.nodes[k].toggle.len > 0 and par != at.nil and t.nodes[par].parent != at.nil and t.nodes[par].toggle.eql(t.nodes[k].toggle.slice())) k = par;
            var dup = false;
            for (used[0..nu]) |u| dup = dup or u == k;
            if (dup or nu == used.len) continue;
            used[nu] = k;
            nu += 1;
            const shown = t.nodes[k].visible and !t.nodes[k].collapsed and !(i == v.ws.detail and v.bottom_collapsed);
            _ = add(s, show, w[1], .{ .show_area = i }, shown);
        }
    }
}

fn currentDensity(v: *const View) usize {
    const s = &v.ctx;
    const val: f32 = if (s.panel == .arrangement or s.panel == .headers or s.panel == .selection) v.track_scale else if (s.area != at.nil) av.tree(v).nodes[s.area].zoom else 1;
    var best: usize = 1;
    var d: f32 = 9;
    for (densities, 0..) |x, k| {
        const ref = if (s.panel == .arrangement or s.panel == .headers or s.panel == .selection) x.tracks else x.zoom;
        if (@abs(ref - val) < d) {
            d = @abs(ref - val);
            best = k;
        }
    }
    return best;
}

// ------------------------------------------------------------------ running

/// Depth of item `k` (0 = top level).
pub fn levelOf(s: *const State, k: u8) u8 {
    var d: u8 = 0;
    var p = s.items[k].parent;
    while (p != nil) : (p = s.items[p].parent) d += 1;
    return d;
}

/// The level shown last (list: the deepest cascade; radial: the ring).
pub fn currentParent(s: *const State) u8 {
    return if (s.depth == 0) nil else s.path[s.depth - 1];
}

/// Select item `k`: a sub-level opens (list: cascades; radial: drills in), anything else runs
/// and closes the menu.
pub fn choose(v: *View, k: u8) void {
    const s = &v.ctx;
    if (k >= s.n) return;
    const it = s.items[k];
    if (it.isSub()) {
        if (countChildren(s, k) == 0) return;
        const d = levelOf(s, k);
        s.path[d] = k;
        s.depth = d + 1;
        var j: usize = d + 1;
        while (j < max_depth) : (j += 1) s.path[j] = nil;
        s.hot = nil;
        return;
    }
    close(v);
    run(v, it.act);
}

/// Esc / the radial centre: one level up, or close at the top.
pub fn back(v: *View) void {
    const s = &v.ctx;
    if (s.depth == 0) return close(v);
    s.depth -= 1;
    s.path[s.depth] = nil;
    s.hot = nil;
}

fn clipAct(v: *View, p: *const core.Project, a: Act) void {
    const s = &v.ctx;
    const id = s.clip;
    const any = core.project.findAnyClip(p, id) orelse return;
    const ti, const c0, const c1 = switch (any) {
        .audio => |l| .{ l.track, p.tracks.items[l.track].clips.items[l.clip].start, p.tracks.items[l.track].clips.items[l.clip].start + p.tracks.items[l.track].clips.items[l.clip].length },
        .midi => |l| .{ l.track, p.tracks.items[l.track].midi_clips.items[l.index].start, p.tracks.items[l.track].midi_clips.items[l.index].start + p.tracks.items[l.track].midi_clips.items[l.index].length },
    };
    const tid = p.tracks.items[ti].id;
    const arrsel = vw.arrsel;
    arrsel.selectClip(v, p, id); // the clip menu acts on (and selects) that clip
    const tracks = v.batch.allocator().dupe(core.Id, &.{tid}) catch return;
    const clips = v.batch.allocator().dupe(core.Id, &.{id}) catch return;
    switch (a) {
        .clip_rename => _ = arrsel.run(v, "arr.rename"),
        .clip_color => |k| v.edit(.{ .set_clip_color = .{ .clip = id, .color = colourRgb(v, k) } }, 0),
        .clip_duplicate => v.req(.{ .arrange = .{ .op = .duplicate, .clips = clips } }),
        .clip_split => v.req(.{ .arrange = .{ .op = .split, .tracks = tracks, .range = .{ .start = s.at, .end = s.at } } }),
        .clip_reverse => _ = arrsel.reverse(v, p, clips),
        .clip_consolidate => v.req(.{ .arrange = .{ .op = .consolidate, .tracks = tracks, .range = .{ .start = c0, .end = c1 } } }),
        .clip_warp => |on| if (any == .audio) {
            const c = p.tracks.items[any.audio.track].clips.items[any.audio.clip];
            v.edit(.{ .set_clip_warp = .{ .clip = id, .on = on, .mode = c.warp.mode } }, 0);
        },
        .clip_delete => v.req(.{ .arrange = .{ .op = .clear, .clips = clips } }),
        .clip_loop => @import("devices_ui.zig").toggleLoop(v, p, id),
        else => {},
    }
}

fn run(v: *View, a: Act) void {
    const p = v.project orelse return;
    const s = &v.ctx;
    const L = v.layout();
    switch (a) {
        .sub => {},
        .add_track => v.addAudioTrack(p),
        .add_midi_track => v.edit(.{ .add_track = .{ .name = core.Name.from("MIDI"), .color = 0x9b7bff, .kind = .midi } }, 0),
        .add_return => v.req(.add_return),
        .fit_song => zoom.fitSong(v, L, p),
        .add_eq, .add_shaper => if (v.sel_track) |tr| {
            v.edit(.{ .add_device = .{ .track = tr, .kind = if (a == .add_eq) .eq else .shaper } }, 0);
        } else av.say(v, "Select a track first", .{}),
        .find_device => {
            palette.toggle(v);
            palette.setScope(v, .devices);
        },
        .palette => palette.toggle(v),
        .note => |na| piano.noteAction(v, p, na),
        .pr_color => v.pr.color_mode = v.pr.color_mode.next(),
        .pr_draw => v.pr.tool = .draw,
        .pr_select => v.pr.tool = .select,
        .pr_fit => if (L.panel.w > 0 and v.bottom == .piano) zoom.prFitClip(v, piano.parts(L), p),
        .browser_fold => |on| v.ws.browser.open = @splat(on),
        .look => |k| v.req(.{ .set_look = .{ .id = looks[k].id } }),
        .menu_style => |st| setStyle(v, st),
        .track_color => |k| if (v.sel_track) |tid| v.edit(.{ .set_track_color = .{ .track = tid, .color = colourRgb(v, k) } }, 0),
        .track_freeze, .track_unfreeze, .track_flatten => if (v.sel_track) |tid| v.req(.{ .track_render = .{ .track = tid, .op = switch (a) {
            .track_freeze => .freeze,
            .track_unfreeze => .unfreeze,
            else => .flatten,
        } } }),
        .clip_rename, .clip_color, .clip_duplicate, .clip_split, .clip_reverse, .clip_consolidate, .clip_warp, .clip_delete, .clip_loop => clipAct(v, p, a),
        .arr_item => |k| if (!vw.arrsel.run(v, arr_menu[k].action)) av.say(v, "{s}: select time or clips first", .{arr_menu[k].label}),
        .setting => |x| sm.run(v, x),
        .cv => |k| @import("clip_view_ui.zig").menuAct(v, p, @enumFromInt(k)),
        .live => |k| @import("live_ui.zig").choose(v, k),
        .plug_group => |k| @import("live_browser_ui.zig").setPlugGroup(v, @enumFromInt(@min(k, 2))),
        .report => openReport(v),
        .pad_rename, .pad_clear, .pad_duplicate, .pad_reverse, .pad_gate, .pad_choke => @import("inst_ui.zig").padAct(v, p, s.pad, a),
        .metronome => |on| v.req(.{ .transport = .{ .metronome = on } }),
        .metronome_db => |db| v.req(.{ .transport = .{ .metronome_level = @floatFromInt(db) } }),
        .density => |k| {
            const d = densities[k];
            if (s.panel == .arrangement or s.panel == .headers or s.panel == .selection) {
                v.track_scale = d.tracks;
                v.track_hs.clearRetainingCapacity();
            } else if (s.area != at.nil) {
                _ = av.apply(v, s.area, .{ .zoom = d.zoom }) catch {};
            }
        },
        .show_area => |i| {
            if (i == v.ws.detail) {
                v.toggleBottom();
            } else {
                // toggle the column that carries the part's toggle, else the part itself
                const t = av.tree(v);
                const par = t.nodes[i].parent;
                const target = if (t.nodes[i].toggle.len > 0 and par != at.nil and t.nodes[par].parent != at.nil and t.nodes[par].toggle.eql(t.nodes[i].toggle.slice())) par else i;
                _ = av.apply(v, target, .toggle) catch |e| av.say(v, "Show: {s}", .{@errorName(e)});
            }
        },
        .show_ghosts => v.pr.ghosts = !v.pr.ghosts,
        .show_others => v.pr.others = !v.pr.others,
        .show_gain => v.clip_gain_line = !@import("edit_ui.zig").gainLineOn(v),
        .split => |d| areaOp(v, .{ .split = .{ .dir = d } }),
        .maximize => areaOp(v, .maximize),
        .float => areaOp(v, .{ .float = null }),
        .detach => areaOp(v, .{ .detach = null }),
        .swap => areaOp(v, .swap),
        .save_ws => {
            const id = av.saveUser(v, "") catch |e| return av.say(v, "Workspace: {s}", .{@errorName(e)});
            av.say(v, "Saved workspace {s}", .{id});
        },
    }
}

/// D157: the report strip, in place of the menu, for the panel under the menu's point.
fn openReport(v: *View) void {
    const s = &v.ctx;
    reportAt(v, s.area, s.panel, null, s.x, s.y);
}

/// D157: open the report strip at (x, y) for area `area_in` (nil: the area under the point);
/// `panel` / `sub` name the part of it the menu was about ("arrangement/headers", "device_chain/eq").
pub fn reportAt(v: *View, area_in: u16, panel: Panel, sub: ?[]const u8, x: f32, y: f32) void {
    var sol: at.Solution = .{};
    av.solve(v, &sol);
    const t = av.tree(v);
    const L = v.layout();
    const area = if (area_in != at.nil) area_in else (t.areaAt(&sol, x, y) orelse at.nil);
    var bounds: Rect = .{ .x = 0, .y = 0, .w = L.w, .h = L.h };
    var editor: []const u8 = "window";
    if (area != at.nil and area < t.n_nodes) {
        bounds = sol.rect[area];
        editor = @tagName(t.nodes[area].editor);
    }
    // the menu's own panel when it says more than the area (track headers in the arrangement …)
    var b: [64]u8 = undefined;
    const pl = sub orelse @tagName(panel);
    const plain = sub == null and (panel == .area or panel == .report_only or std.mem.eql(u8, pl, editor));
    const id = if (plain) editor else std.fmt.bufPrint(&b, "{s}/{s}", .{ editor, pl }) catch editor;
    @import("devtools/panels.zig").report.open(v, id, sub orelse panel.label(), bounds, x, y);
}

/// Names of the 16 clip colours (design/tokens.json clipColors order).
pub const colour_names = [16][]const u8{ "Red", "Orange", "Yellow", "Lime", "Green", "Mint", "Cyan", "Blue", "Indigo", "Violet", "Magenta", "Pink", "Sand", "Grey", "Silver", "Slate" };

pub fn colourRgb(v: *const View, k: usize) u32 {
    const c = v.tok.clip_colors[k % 16];
    return (c & 0xff) << 16 | (c & 0xff00) | ((c >> 16) & 0xff);
}

/// Live workflow: right-click on a clip (a list by default, D172; the radial via Settings).
fn buildClip(v: *View) void {
    clipItems(v, nil);
}

/// The selection menu opened over clip `id`: that clip's items under Clip ▸.
pub fn addClipSub(v: *View, id: core.Id) void {
    v.ctx.clip = id;
    v.ctx.at = @max(0, v.snap(v.xToTick(v.layout(), v.ctx.x), .{}));
    clipItems(v, add(&v.ctx, nil, "Clip", .sub, null));
}

/// Live's lane / time-selection menu (right-click on an empty lane or a time selection).
pub const arr_menu = [_]struct { label: []const u8, action: []const u8, time: bool = false }{
    .{ .label = "Cut  ⌘X", .action = "arr.cut" },
    .{ .label = "Copy  ⌘C", .action = "arr.copy" },
    .{ .label = "Paste  ⌘V", .action = "arr.paste" },
    .{ .label = "Duplicate  ⌘D", .action = "arr.duplicate" },
    .{ .label = "Delete  ⌫", .action = "arr.delete" },
    .{ .label = "Split  ⌘E", .action = "arr.split" },
    .{ .label = "Duplicate time  ⇧⌘D", .action = "arr.duplicate_time", .time = true },
    .{ .label = "Delete time  ⇧⌘⌫", .action = "arr.delete_time", .time = true },
    .{ .label = "Insert silence  ⌘I", .action = "arr.insert_silence", .time = true },
    .{ .label = "Loop selection  ⌘L", .action = "arr.loop_selection", .time = true },
    .{ .label = "Consolidate  ⌘J", .action = "arr.consolidate", .time = true },
    .{ .label = "Insert MIDI clip  ⇧⌘M", .action = "arr.insert_midi_clip", .time = true },
    .{ .label = "Select all  ⌘A", .action = "arr.select_all" },
};

/// The clip items under `parent` for clip `v.ctx.clip` (the clip menu, or Clip ▸ elsewhere).
fn clipItems(v: *View, parent: u8) void {
    const s = &v.ctx;
    const p = v.project orelse return;
    const any = core.project.findAnyClip(p, s.clip) orelse return;
    const lp_on = switch (any) {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].loop.on,
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].loop.on,
    };
    _ = add(s, parent, "Loop", .clip_loop, lp_on);
    _ = add(s, parent, "Rename  F2", .clip_rename, null);
    const col = add(s, parent, "Colour", .sub, null);
    const cur: u32 = switch (any) {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].color,
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].color,
    };
    for (colour_names, 0..) |nm, k| _ = add(s, col, nm, .{ .clip_color = @intCast(k) }, colourRgb(v, k) == cur);
    _ = add(s, parent, "Duplicate  ⌘D", .clip_duplicate, null);
    _ = add(s, parent, "Split here  ⌘E", .clip_split, null);
    switch (any) {
        .audio => |l| {
            const c = p.tracks.items[l.track].clips.items[l.clip];
            _ = add(s, parent, "Reverse  R", .clip_reverse, null);
            _ = add(s, parent, "Warp", .{ .clip_warp = !c.warp.on }, c.warp.on);
        },
        .midi => _ = add(s, parent, "Consolidate  ⌘J", .clip_consolidate, null),
    }
    _ = add(s, parent, "Delete  ⌫", .clip_delete, null);
}

/// Open the clip menu for a right-click on clip `id` at (x, y).
pub fn openClip(v: *View, id: core.Id, x: f32, y: f32) void {
    open(v, .clip, at.nil, x, y);
    v.ctx.clip = id;
    v.ctx.at = @max(0, v.snap(v.xToTick(v.layout(), x), .{}));
    v.ctx.n = 0;
    build(v);
}

/// Sampler Rack: right-click on a pad.
fn buildPad(v: *View) void {
    const s = &v.ctx;
    const p = v.project orelse return;
    const l = core.project.findPad(p, s.pad) orelse return;
    const pd = p.tracks.items[l.track].pads.items[l.index];
    _ = add(s, nil, "Rename", .pad_rename, null);
    _ = add(s, nil, "Clear", .pad_clear, null);
    _ = add(s, nil, "Duplicate", .pad_duplicate, null);
    _ = add(s, nil, "Reverse", .pad_reverse, pd.p[core.fx.pad.reverse] >= 0.5);
    _ = add(s, nil, "Gate (hold to play)", .pad_gate, pd.p[core.fx.pad.mode] >= 0.5);
    const ch = add(s, nil, "Choke group", .sub, null);
    _ = add(s, ch, "None", .{ .pad_choke = 0 }, pd.choke == 0);
    for (1..9) |g| {
        var b: [12]u8 = undefined;
        _ = add(s, ch, std.fmt.bufPrint(&b, "Group {d}", .{g}) catch "Group", .{ .pad_choke = @intCast(g) }, pd.choke == g);
    }
}

/// Clip View: Live's sample editor menu (warp from here, transients, view).
fn buildSample(v: *View) void {
    const s = &v.ctx;
    const p = v.project orelse return;
    const cv = @import("clip_view_ui.zig");
    for (cv.menu_items) |it| {
        if (!cv.menuEnabled(v, p, it.act)) continue;
        _ = add(s, nil, it.label, .{ .cv = @intFromEnum(it.act) }, cv.menuChecked(v, it.act));
    }
}

/// Open the pad menu for a right-click on pad `id` at (x, y).
pub fn openPad(v: *View, id: core.Id, x: f32, y: f32) void {
    open(v, .pad, at.nil, x, y);
    v.ctx.pad = id;
    v.ctx.n = 0;
    build(v);
}

/// D106 Settings dropdown: app-wide toggles, one sub-level per setting (add new settings here).
fn buildSettings(v: *View) void {
    const s = &v.ctx;
    sm.buildSettings(v, s); // R25: Audio, Record, MIDI inputs
    const menus = add(s, nil, "Right-click menus", .sub, null);
    _ = add(s, menus, "List", .{ .menu_style = .list }, s.pref == .list);
    _ = add(s, menus, "Radial", .{ .menu_style = .radial }, s.pref == .radial);
    const met = add(s, nil, "Metronome", .sub, null);
    _ = add(s, met, "On (O)", .{ .metronome = !v.status.metronome }, v.status.metronome);
    for ([_]i8{ -18, -12, -6, 0 }) |db| {
        var b: [16]u8 = undefined;
        _ = add(s, met, std.fmt.bufPrint(&b, "Level {d} dB", .{db}) catch "Level", .{ .metronome_db = db }, @round(v.status.metronome_db) == @as(f32, @floatFromInt(db)));
    }
}

/// The menu style setting (saved with the workspace prefs).
pub fn setStyle(v: *View, st: Style) void {
    if (v.ctx.pref == st) return;
    v.ctx.pref = st;
    if (v.ctx.panel != .settings and v.ctx.panel != .layouts and v.ctx.panel != .choice) v.ctx.style = st;
    av.tree(v).touch();
}

fn areaOp(v: *View, op: av.Op) void {
    const i = v.ctx.area;
    if (i == at.nil) return;
    _ = av.apply(v, i, op) catch |e| av.say(v, "Area: {s}", .{@errorName(e)});
}

// ------------------------------------------------------------------ geometry

pub const row_h: f32 = 20;
pub const list_w: f32 = 184;
/// D170: the top ring starts this close to the centre and grows (4 pt steps) only until its
/// pills clear each other and the hub; `ring_r` is the old fixed radius, kept as the cap the
/// list-style fallback for a tiny window uses.
pub const ring_min: f32 = 50;
pub const ring_r: f32 = 92;
pub const dead_r: f32 = 22;
const pill_h: f32 = 22;
/// The level-name chip under the hub: half its width (as laid out) and its height.
const chip_hw: f32 = 44;
const chip_h: f32 = 19;
/// Branches (after the seed-garden synth's path menu): the children of the item a stroke has
/// reached grow out of that item, centred on the direction the stroke came in, `branch_r` long
/// (longer only when they need the room), spread no wider than `max_spread`, ideally
/// `branch_gap` apart. A choice is one stroke outwards; there is no ring to hop round.
pub const branch_r: f32 = 60;
pub const max_spread: f32 = 150.0 * std.math.pi / 180.0;
pub const branch_gap: f32 = 0.5;
/// A stroke takes a branch once it is `pick_k` × the branch length out from the fork, and steps
/// back a level when it returns within `back_r` of the fork before.
pub const pick_k: f32 = 0.72;
pub const back_r: f32 = 30;
/// A colour item is drawn as a swatch dot this wide, not a labelled pill.
pub const swatch_d: f32 = 20;
/// Window margin every ring keeps.
pub const margin: f32 = 4;

/// List: the rect of level `d` (0 = top); a cascade opens beside its parent row.
pub fn levelRect(v: *const View, d: u8) Rect {
    const s = &v.ctx;
    var buf: [max_items]u8 = undefined;
    var x = s.x;
    var y = s.y;
    var k: u8 = 0;
    while (k < d) : (k += 1) {
        const r = levelRect(v, k);
        const par = if (k == 0) nil else s.path[k - 1];
        const kids = children(s, par, &buf);
        const at_i = std.mem.indexOfScalar(u8, kids, s.path[k]) orelse 0;
        x = r.x + r.w - 2;
        if (x + list_w > v.w - 4) x = r.x - list_w + 2;
        y = r.y + @as(f32, @floatFromInt(at_i)) * row_h;
    }
    const par = if (d == 0) nil else s.path[d - 1];
    const n = countChildren(s, par);
    const h = @as(f32, @floatFromInt(n)) * row_h + 8;
    return .{ .x = @round(@max(4, @min(x, v.w - list_w - 4))), .y = @round(@max(4, @min(y, v.h - h - 4))), .w = list_w, .h = h };
}

pub fn itemRect(v: *const View, d: u8, idx: usize) Rect {
    const r = levelRect(v, d);
    return .{ .x = r.x + 2, .y = r.y + 4 + @as(f32, @floatFromInt(idx)) * row_h, .w = r.w - 4, .h = row_h };
}

/// Ring 0's radius for `n` top-level items when the window is too small for anything better
/// (the pre-D170 fixed ring, used only by the clamped fallback).
pub fn topRadius(n: usize) f32 {
    return if (n > 6) ring_r + 16 else ring_r;
}

pub fn isSwatch(it: *const Item) bool {
    return it.act == .track_color or it.act == .clip_color;
}

fn swatchIndex(it: *const Item) usize {
    return switch (it.act) {
        .track_color, .clip_color => |k| k,
        else => 0,
    };
}

fn itemW(v: *const View, it: *const Item) f32 {
    if (isSwatch(it)) return swatch_d;
    return @round(v.emitter(&.{}).measure(.xs_medium, it.text())) + 38; // check dot + text + arrow
}

/// Radial: the centre (the hub). D170: it stays on the press point; only the hub disc and its
/// name chip are kept inside the window. Near an edge the top level lays out on an arc facing
/// away from it instead of the whole menu moving off the pointer (`placeTop`).
pub fn centre(v: *const View) [2]f32 {
    var g: Geo = undefined;
    geometry(v, &g);
    return g.c;
}

fn hubCentre(v: *const View) [2]f32 {
    const mx = chip_hw + margin;
    const top = dead_r + margin;
    const bot = dead_r + chip_h + 4 + margin;
    return .{ std.math.clamp(v.ctx.x, mx, @max(mx, v.w - mx)), std.math.clamp(v.ctx.y, top, @max(top, v.h - bot)) };
}

/// The pre-D170 centre: moved inwards until the whole fixed ring fits (the tiny-window fallback).
fn clampedCentre(v: *const View) [2]f32 {
    const s = &v.ctx;
    var buf: [max_items]u8 = undefined;
    const kids = children(s, nil, &buf);
    var wmax: f32 = 0;
    for (kids) |k| wmax = @max(wmax, itemW(v, &s.items[k]));
    const r = topRadius(kids.len);
    const mx = @max(ring_r + 80, r - 12 + wmax + 6);
    const my = @max(ring_r + 30, r + pill_h / 2 + 6);
    return .{ std.math.clamp(v.ctx.x, mx, @max(mx, v.w - mx)), std.math.clamp(v.ctx.y, my, @max(my, v.h - my)) };
}

/// Radial: angle of top-level slot `k` of `n` on the full ring (the first at the top,
/// clockwise), radians.
pub fn slotAngle(k: usize, n: usize) f32 {
    return -std.math.pi / 2.0 + @as(f32, @floatFromInt(k)) * 2 * std.math.pi / @as(f32, @floatFromInt(@max(n, 1)));
}

/// The rect of an item `w` wide anchored on its ring (radius `r`) at angle `a`: a swatch is
/// centred there; a pill is centred at top and bottom and grows outwards on the sides.
pub fn rectAt(c: [2]f32, a: f32, r: f32, w: f32, swatch: bool) Rect {
    const px = c[0] + r * @cos(a);
    const py = c[1] + r * @sin(a);
    if (swatch) return .{ .x = px - w / 2, .y = py - w / 2, .w = w, .h = w };
    const ca = @cos(a);
    const x = if (ca > 0.3) px - 12 else if (ca < -0.3) px - w + 12 else px - w / 2;
    return .{ .x = @round(x), .y = @round(py - pill_h / 2), .w = w, .h = pill_h };
}

/// Radial: the pill of top-level slot `k` of `n` (as laid out for the open menu).
pub fn pillRect(v: *const View, label: []const u8, k: usize, n: usize) Rect {
    _ = label;
    _ = n;
    var g: Geo = undefined;
    geometry(v, &g);
    return g.rings[0].rects[k];
}

/// One level of the radial: the top level round the centre, or the branches growing out of the
/// open item one level up.
pub const Ring = struct {
    /// The item this level's items are children of (nil for the top level).
    parent: u8 = nil,
    /// Where the level forks: the centre, or the parent item's anchor; `dir` is the direction the
    /// stroke comes in (the parent's angle from its own fork).
    o: [2]f32 = .{ 0, 0 },
    dir: f32 = 0,
    /// The branch length (the top level: the ring's radius).
    r: f32 = 0,
    n: u8 = 0,
    items: [max_items]u8 = undefined,
    ang: [max_items]f32 = undefined,
    rects: [max_items]Rect = undefined,
    /// The fan's middle angle and half its width (between the outer item centres), radians.
    mid: f32 = 0,
    half: f32 = std.math.pi,
    /// The angle between neighbours (the top ring: one wedge).
    gap: f32 = 0,
    /// How far the branches were turned off the incoming direction to stay inside the window.
    turn: f32 = 0,
    /// Off-path items a deeper level had to grow over: not drawn, not hit (bit j = slot j).
    hidden: u64 = 0,
    /// D170, the top level only: laid out on an arc facing away from the nearest window edges
    /// (`mid` ± `half`) instead of a full ring.
    arc: bool = false,

    pub fn shown(R: *const Ring, j: usize) bool {
        return R.hidden & (@as(u64, 1) << @intCast(j)) == 0;
    }
};

/// The radial's layout: the top ring and one set of branches per open sub-level.
pub const Geo = struct {
    c: [2]f32 = .{ 0, 0 },
    n: u8 = 0,
    rings: [max_depth + 1]Ring = [_]Ring{.{}} ** (max_depth + 1),

    /// The ring an item is shown on, and its slot there.
    pub fn find(g: *const Geo, k: u8) ?struct { ring: usize, slot: usize } {
        for (g.rings[0..g.n], 0..) |*R, d| if (std.mem.indexOfScalar(u8, R.items[0..R.n], k)) |j| return .{ .ring = d, .slot = j };
        return null;
    }
    /// Where item `k` sits on its ring (the anchor a stroke aims at).
    pub fn anchor(g: *const Geo, k: u8) ?[2]f32 {
        const f = g.find(k) orelse return null;
        const R = &g.rings[f.ring];
        return polar(R.o, R.ang[f.slot], R.r);
    }
};

fn overlaps(a: Rect, b: Rect, pad: f32) bool {
    return a.x < b.x + b.w + pad and b.x < a.x + a.w + pad and a.y < b.y + b.h + pad and b.y < a.y + a.h + pad;
}

/// Whether `r` covers the centre disc or the level-name chip under it.
fn onHub(c: [2]f32, r: Rect) bool {
    const disc = Rect{ .x = c[0] - dead_r, .y = c[1] - dead_r, .w = 2 * dead_r, .h = 2 * dead_r };
    const chip = Rect{ .x = c[0] - chip_hw, .y = c[1] + dead_r + 3, .w = 2 * chip_hw, .h = chip_h };
    return overlaps(r, disc, 3) or overlaps(r, chip, 2);
}

fn overflow(r: Rect, w: f32, h: f32) f32 {
    return @max(0, margin - r.x) + @max(0, r.x + r.w - (w - margin)) + @max(0, margin - r.y) + @max(0, r.y + r.h - (h - margin));
}

fn wrapPi(a: f32) f32 {
    var x = a;
    while (x > std.math.pi) x -= 2 * std.math.pi;
    while (x < -std.math.pi) x += 2 * std.math.pi;
    return x;
}

/// Angles for `ws.len` items on an arc of radius `r` centred on `mid`: from the middle outwards,
/// each neighbour as close as its rect allows, then spread to at least `min_span`.
pub fn fanAngles(c: [2]f32, r: f32, mid: f32, ws: []const f32, sw: []const bool, min_span: f32, out: []f32) void {
    const n = ws.len;
    if (n == 0) return;
    if (n == 1) {
        out[0] = mid;
        return;
    }
    const pad: f32 = 3;
    const inc: f32 = 0.004;
    var lo: usize = n / 2;
    var hi: usize = n / 2;
    if (n % 2 == 1) {
        out[lo] = mid;
    } else {
        lo -= 1;
        var h: f32 = inc;
        while (h < std.math.pi and overlaps(rectAt(c, mid - h, r, ws[lo], sw[lo]), rectAt(c, mid + h, r, ws[hi], sw[hi]), pad)) h += inc;
        out[lo] = mid - h;
        out[hi] = mid + h;
    }
    while (hi + 1 < n) : (hi += 1) {
        const prev = rectAt(c, out[hi], r, ws[hi], sw[hi]);
        var a = out[hi] + inc;
        while (a < out[hi] + std.math.pi and overlaps(prev, rectAt(c, a, r, ws[hi + 1], sw[hi + 1]), pad)) a += inc;
        out[hi + 1] = a;
    }
    while (lo > 0) : (lo -= 1) {
        const prev = rectAt(c, out[lo], r, ws[lo], sw[lo]);
        var a = out[lo] - inc;
        while (a > out[lo] - std.math.pi and overlaps(prev, rectAt(c, a, r, ws[lo - 1], sw[lo - 1]), pad)) a -= inc;
        out[lo - 1] = a;
    }
    // centred on `mid` (axis-aligned rects pack a little unevenly off the axes)
    const sh = mid - (out[0] + out[n - 1]) / 2;
    for (out[0..n]) |*a| a.* += sh;
    // spread to the preferred gap
    const span = out[n - 1] - out[0];
    if (span > 0 and span < min_span) {
        const k = min_span / span;
        for (out[0..n]) |*a| a.* = mid + (a.* - mid) * k;
    }
}

const Fit = struct { clash: u32, soft: u32, out: f32 };

/// How level `d`, forking at `o`, `r` long, at angles `ang`, sits: how many of its items cover
/// each other, the hub or the open path (`clash`), how many cover an off-path item of an earlier
/// level (`soft`: that item would be hidden), and how far (pt) it leaves the window.
fn fit(g: *const Geo, path: []const u8, d: usize, o: [2]f32, r: f32, ang: []const f32, ws: []const f32, sw: []const bool, w: f32, h: f32) Fit {
    var rects: [max_items]Rect = undefined;
    var f: Fit = .{ .clash = 0, .soft = 0, .out = 0 };
    for (ang, 0..) |a, j| {
        rects[j] = rectAt(o, a, r, ws[j], sw[j]);
        f.out += overflow(rects[j], w, h);
    }
    for (rects[0..ang.len], 0..) |a, i| {
        if (onHub(g.c, a)) f.clash += 1;
        for (rects[i + 1 .. ang.len]) |b| f.clash += @intFromBool(overlaps(a, b, 1));
        for (g.rings[0..d], 0..) |*R, dd| for (R.rects[0..R.n], 0..) |b, j| {
            if (!overlaps(a, b, 2)) continue;
            if (R.items[j] == path[dd]) f.clash += 1 else f.soft += 1;
        };
    }
    return f;
}

/// Grow level `d`'s branches out of its fork, centred on the incoming direction `dir`. At the
/// window edge, or where they would cover the levels before them, the branches turn as a whole
/// (0.1 rad steps, up to a flip) and grow longer; they never shrink below `branch_r`.
fn placeBranches(g: *Geo, path: []const u8, d: usize, dir: f32, ws: []const f32, sw: []const bool, w: f32, h: f32) void {
    const R = &g.rings[d];
    const n = ws.len;
    const min_span = @min(max_spread, branch_gap * @as(f32, @floatFromInt(n - 1)));
    const scales = [_]f32{ 1, 1.2, 1.4, 1.7, 2, 2.4, 2.9 };
    var ang: [max_items]f32 = undefined;
    var best: f32 = std.math.inf(f32);
    var best_turn: f32 = 0;
    var best_r: f32 = branch_r * scales[scales.len - 1];
    var best_span: f32 = min_span;
    var ti: usize = 0;
    search: while (ti < 63) : (ti += 1) {
        const k: f32 = @floatFromInt((ti + 1) / 2); // 0, +0.1, -0.1, +0.2, ... ±3.1
        const turn = if (ti % 2 == 1) k * 0.1 else -k * 0.1;
        for (scales) |sc| for ([_]f32{ 1, 0.85, 0.7 }) |scl| {
            const r = branch_r * sc;
            fanAngles(R.o, r, dir + turn, ws, sw, min_span * scl, ang[0..n]);
            if (n > 1 and ang[n - 1] - ang[0] > max_spread + 0.001) continue; // too tight: grow
            const f = fit(g, path, d, R.o, r, ang[0..n], ws, sw, w, h);
            // every leaf stays one outward stroke: a branch that would come back nearer the
            // centre than its fork is a fault too (a longer top ring turns forks sideways)
            var inward: f32 = 0;
            const d0 = @sqrt((R.o[0] - g.c[0]) * (R.o[0] - g.c[0]) + (R.o[1] - g.c[1]) * (R.o[1] - g.c[1]));
            for (ang[0..n]) |a| {
                const q = polar(R.o, a, r);
                if (@sqrt((q[0] - g.c[0]) * (q[0] - g.c[0]) + (q[1] - g.c[1]) * (q[1] - g.c[1])) <= d0) inward += 1;
            }
            const cost = f.out * 1000 + @as(f32, @floatFromInt(f.clash)) * 400 + inward * 200 + @as(f32, @floatFromInt(f.soft)) * 15 + @abs(turn) * 10 + sc + (1 - scl) * 4;
            if (cost < best) {
                best = cost;
                best_turn = turn;
                best_r = r;
                best_span = min_span * scl;
            }
            if (f.out == 0 and f.clash == 0 and f.soft == 0 and inward == 0) break :search;
        };
    }
    fanAngles(R.o, best_r, dir + best_turn, ws, sw, best_span, ang[0..n]);
    R.r = best_r;
    R.turn = best_turn;
    R.dir = dir;
    for (0..n) |j| {
        R.ang[j] = ang[j];
        R.rects[j] = rectAt(R.o, ang[j], best_r, ws[j], sw[j]);
    }
    R.mid = (ang[0] + ang[n - 1]) / 2;
    R.half = (ang[n - 1] - ang[0]) / 2;
    R.gap = if (n > 1) (ang[n - 1] - ang[0]) / @as(f32, @floatFromInt(n - 1)) else 0.8;
}

/// How far past its pill a top-level item with sub-levels needs room for its branches (D170:
/// "when the branches would touch the edge (or their children)").
const branch_room: f32 = branch_r + 14;

/// The full ring's angles for `n` items, or `n` angles packed then spread over `mid` ± `half`.
fn topAngles(c: [2]f32, r: f32, arc: bool, mid: f32, half: f32, ws: []const f32, sw: []const bool, out: []f32) bool {
    const n = ws.len;
    if (!arc) {
        for (0..n) |j| out[j] = slotAngle(j, n);
        return true;
    }
    fanAngles(c, r, mid, ws, sw, 2 * half, out[0..n]);
    return n < 2 or out[n - 1] - out[0] <= 2 * half + 0.001;
}

/// Whether the top level at radius `r`, angles `ang`, is clean: no pill covers another or the
/// hub, every pill is inside the window and (with `subs`) every direction keeps `branch_room`.
fn topClean(c: [2]f32, r: f32, ang: []const f32, ws: []const f32, sw: []const bool, subs: bool, w: f32, h: f32, rects: []Rect) bool {
    for (ang, 0..) |a, j| {
        rects[j] = rectAt(c, a, r, ws[j], sw[j]);
        if (overflow(rects[j], w, h) > 0 or onHub(c, rects[j])) return false;
        if (subs and !reachIn(c, a, r, w, h)) return false;
        for (rects[0..j]) |o| if (overlaps(rects[j], o, 2)) return false;
    }
    return true;
}

/// A branch growing out at angle `a` from radius `r` stays inside the window.
fn reachIn(c: [2]f32, a: f32, r: f32, w: f32, h: f32) bool {
    const q = polar(c, a, r + branch_room);
    return q[0] >= margin and q[0] <= w - margin and q[1] >= margin and q[1] <= h - margin;
}

/// D170: the top level as close round the hub as its pills allow. A full ring when it (and the
/// room its branches need) fits the window; else an arc over the directions facing away from
/// the nearest edges, the widest such run at the smallest radius that packs every pill.
/// Returns false when no clean layout exists (a tiny window).
fn placeTop(g: *Geo, ws: []const f32, sw: []const bool, subs: bool, w: f32, h: f32) bool {
    const R = &g.rings[0];
    const c = g.c;
    const n = ws.len;
    if (n == 0) return true;
    var wmax: f32 = 0;
    for (ws) |x| wmax = @max(wmax, x);
    const samples = 180;
    const da = 2 * std.math.pi / @as(f32, samples);
    var r: f32 = ring_min;
    while (r <= 300) : (r += 4) {
        // 1. the full ring
        if (topAngles(c, r, false, 0, std.math.pi, ws, sw, R.ang[0..n]) and topClean(c, r, R.ang[0..n], ws, sw, subs, w, h, R.rects[0..n])) {
            R.r = r;
            R.arc = false;
            R.mid = 0;
            R.half = std.math.pi;
            R.gap = 2 * std.math.pi / @as(f32, @floatFromInt(n));
            return true;
        }
        // the full ring's pills only clash (no edge in the way): grow it
        var ok: [samples]bool = undefined;
        var all = true;
        for (0..samples) |i| {
            const a = -std.math.pi + @as(f32, @floatFromInt(i)) * da;
            const pr = rectAt(c, a, r, wmax, false);
            ok[i] = overflow(pr, w, h) == 0 and (!subs or reachIn(c, a, r, w, h));
            all = all and ok[i];
        }
        if (all) continue;
        // 2. the longest run of free directions (circular)
        var best_len: usize = 0;
        var best_start: usize = 0;
        var st: usize = 0;
        while (st < samples) : (st += 1) {
            if (!ok[st] or ok[(st + samples - 1) % samples]) continue; // a run starts here
            var len: usize = 0;
            while (len < samples and ok[(st + len) % samples]) len += 1;
            if (len > best_len) {
                best_len = len;
                best_start = st;
            }
        }
        if (best_len < 2) continue;
        const a0 = -std.math.pi + @as(f32, @floatFromInt(best_start)) * da;
        const half = @as(f32, @floatFromInt(best_len - 1)) * da / 2;
        const mid = a0 + half;
        if (!topAngles(c, r, true, mid, half, ws, sw, R.ang[0..n])) continue;
        if (!topClean(c, r, R.ang[0..n], ws, sw, subs, w, h, R.rects[0..n])) continue;
        R.r = r;
        R.arc = true;
        R.mid = mid;
        R.half = half;
        R.gap = if (n > 1) (R.ang[n - 1] - R.ang[0]) / @as(f32, @floatFromInt(n - 1)) else 2 * half;
        return true;
    }
    if (subs) return placeTopNoRoom(g, ws, sw, w, h);
    return false;
}

/// No layout keeps room for every branch (a small window): lay the top level out cleanly
/// anyway; its branches turn on their own (`placeBranches`).
fn placeTopNoRoom(g: *Geo, ws: []const f32, sw: []const bool, w: f32, h: f32) bool {
    return placeTop(g, ws, sw, false, w, h);
}

/// The radial layout for the open levels.
pub fn geometry(v: *const View, g: *Geo) void {
    const s = &v.ctx;
    var buf: [max_items]u8 = undefined;
    var ws: [max_items]f32 = undefined;
    var sw: [max_items]bool = undefined;
    const top = children(s, nil, &buf);
    var subs = false;
    for (top, 0..) |k, j| {
        ws[j] = itemW(v, &s.items[k]);
        sw[j] = isSwatch(&s.items[k]);
        subs = subs or (s.items[k].isSub() and countChildren(s, k) > 0);
    }
    g.* = .{ .c = hubCentre(v) };
    const R0 = &g.rings[0];
    R0.* = .{ .o = g.c, .n = @intCast(top.len) };
    @memcpy(R0.items[0..top.len], top);
    if (!placeTop(g, ws[0..top.len], sw[0..top.len], subs, v.w, v.h)) {
        // a window too small for any arc: the pre-D170 ring, its centre moved inwards
        g.c = clampedCentre(v);
        R0.o = g.c;
        R0.arc = false;
        R0.r = topRadius(top.len);
        R0.mid = 0;
        R0.half = std.math.pi;
        R0.gap = 2 * std.math.pi / @as(f32, @floatFromInt(@max(top.len, 1)));
        for (0..top.len) |j| {
            R0.ang[j] = slotAngle(j, top.len);
            R0.rects[j] = rectAt(g.c, R0.ang[j], R0.r, ws[j], sw[j]);
        }
    }
    g.n = 1;
    var d: usize = 1;
    while (d <= s.depth) : (d += 1) {
        const par = s.path[d - 1];
        if (par == nil) break;
        const P = &g.rings[d - 1];
        const pj = std.mem.indexOfScalar(u8, P.items[0..P.n], par) orelse break;
        const kids = children(s, par, &buf);
        if (kids.len == 0) break;
        for (kids, 0..) |k, j| {
            ws[j] = itemW(v, &s.items[k]);
            sw[j] = isSwatch(&s.items[k]);
        }
        const R = &g.rings[d];
        R.* = .{ .parent = par, .n = @intCast(kids.len), .o = polar(P.o, P.ang[pj], P.r) };
        @memcpy(R.items[0..kids.len], kids);
        placeBranches(g, &s.path, d, P.ang[pj], ws[0..kids.len], sw[0..kids.len], v.w, v.h);
        g.n = @intCast(d + 1);
    }
    // off-path items that a deeper level grew over step aside (the open path always shows)
    for (g.rings[0..g.n], 0..) |*R, dd| for (R.rects[0..R.n], 0..) |a, j| {
        if (dd + 1 >= g.n or R.items[j] == s.path[dd]) continue;
        for (g.rings[dd + 1 .. g.n]) |*D| for (D.rects[0..D.n]) |b| if (overlaps(a, b, 2)) {
            R.hidden |= @as(u64, 1) << @intCast(j);
        };
    };
}

fn geoKey(v: *const View) u64 {
    const s = &v.ctx;
    var h = std.hash.Wyhash.init(0x3da);
    h.update(std.mem.asBytes(&s.path));
    h.update(&[_]u8{ s.depth, s.n });
    h.update(std.mem.asBytes(&[_]f32{ s.x, s.y, v.w, v.h }));
    return h.final() | 1;
}

/// The radial layout, cached until the open levels, the menu or the window change.
pub fn geo(v: *View) *const Geo {
    const want = geoKey(v);
    if (v.ctx.geo_key != want) {
        geometry(v, &v.ctx.geo);
        v.ctx.geo_key = want;
    }
    return &v.ctx.geo;
}

/// The item whose pill or swatch holds (x, y), the deepest level first.
pub fn hitRect(g: *const Geo, x: f32, y: f32) ?u8 {
    var d: usize = g.n;
    while (d > 0) {
        d -= 1;
        const R = &g.rings[d];
        for (R.rects[0..R.n], 0..) |r, j| if (R.shown(j) and r.contains(x, y)) return R.items[j];
    }
    return null;
}

/// Radial click target at (x, y): an item's own pill or swatch, else null in the dead zone (the
/// centre), else the top level's whole wedge out to the window edge.
pub fn hitAt(g: *const Geo, x: f32, y: f32) ?u8 {
    if (hitRect(g, x, y)) |k| return k;
    const dx = x - g.c[0];
    const dy = y - g.c[1];
    if (dx * dx + dy * dy < dead_r * dead_r) return null;
    const R0 = &g.rings[0];
    if (R0.n == 0) return null;
    // the wedge round each item (D170: on an arc, nothing behind it, towards the edge)
    const a = std.math.atan2(dy, dx);
    var best: usize = 0;
    var bd: f32 = 9;
    for (R0.ang[0..R0.n], 0..) |ia, j| {
        const e = @abs(wrapPi(a - ia));
        if (e < bd) {
            bd = e;
            best = j;
        }
    }
    if (R0.arc and bd > @max(R0.gap, 0.5) * 0.75) return null;
    return R0.items[best];
}

/// The stroke that selects item `k` from the centre: the centre, then each ancestor's anchor,
/// then `k`'s, laid out as the menu shows them once that path is open. The shape is stable
/// across opens (items are never re-sorted), so it can be learnt and flicked blind. D113: it
/// starts at the press, the hub's shape moved there, as the opening stroke is read that way.
pub fn strokeTo(v: *View, k: u8, out: *[max_depth + 2][2]f32) [][2]f32 {
    const s = &v.ctx;
    // lay out with the path to `k` open, then put the menu back as it was
    const path0 = s.path;
    const depth0 = s.depth;
    defer {
        s.path = path0;
        s.depth = depth0;
        s.geo_key = 0;
    }
    const d = levelOf(s, k);
    var chain: [max_depth + 1]u8 = undefined;
    var p = s.items[k].parent;
    var i: usize = d;
    while (p != nil) : (p = s.items[p].parent) {
        i -= 1;
        chain[i] = p;
    }
    s.path = @splat(nil);
    for (chain[0..d], 0..) |c, j| s.path[j] = c;
    s.depth = d;
    s.geo_key = 0;
    const g = geo(v);
    out[0] = g.c;
    for (chain[0..d], 0..) |c, j| out[j + 1] = g.anchor(c).?;
    out[d + 1] = g.anchor(k).?;
    const sh: [2]f32 = .{ s.x - g.c[0], s.y - g.c[1] };
    for (out[0 .. d + 2]) |*q| q.* = .{ q[0] + sh[0], q[1] + sh[1] };
    return out[0 .. d + 2];
}

// ------------------------------------------------------------------ input (routed here while open)

pub fn pointerDown(v: *View, x: f32, y: f32, right: bool) void {
    const s = &v.ctx;
    s.pressed = right;
    s.moved = false;
    s.rel = false; // a press on the open menu aims at what is drawn
    s.x0 = x;
    s.y0 = y;
    s.lx = x;
    s.ly = y;
    s.nt = 0;
    if (s.style == .radial) {
        if (hitAt(geo(v), x, y)) |k| return choose(v, k);
        return back(v);
    }
    if (listHit(v, x, y)) |k| return choose(v, k);
    close(v); // outside every level
}

/// Hover (no button): the pill or swatch under the pointer is hot; a sub-level there opens its
/// branches (instant, D36); a leaf folds deeper ones away.
fn hover(v: *View, x: f32, y: f32) void {
    const s = &v.ctx;
    const k = hitRect(geo(v), x, y) orelse {
        s.hot = nil;
        return;
    };
    s.hot = k;
    const d = levelOf(s, k);
    if (s.items[k].isSub() and countChildren(s, k) > 0) {
        s.path[d] = k;
        s.depth = d + 1;
    } else if (s.depth > d) {
        s.depth = d;
    } else return;
    for (s.path[s.depth..]) |*p| p.* = nil;
}

/// One sample of a held stroke (the seed-garden synth's path menu): measured from the fork it
/// has reached, the branch nearest its direction is hot; a sub-level is taken once the stroke is
/// `pick_k` of the way along its branch, and its own branches grow on from there. Coming back
/// within `back_r` of the fork before steps back a level.
fn markAt(v: *View, x: f32, y: f32) void {
    const s = &v.ctx;
    const g = geo(v);
    const d: usize = @min(s.depth, g.n - 1);
    if (d > 0) {
        const prev = if (d == 1) g.c else g.anchor(s.path[d - 2]).?;
        if ((x - prev[0]) * (x - prev[0]) + (y - prev[1]) * (y - prev[1]) < back_r * back_r) {
            s.depth = @intCast(d - 1);
            for (s.path[s.depth..]) |*p| p.* = nil;
            s.hot = nil;
            return;
        }
    }
    const R = &g.rings[d];
    if (R.n == 0) return;
    const dx = x - R.o[0];
    const dy = y - R.o[1];
    const dist = @sqrt(dx * dx + dy * dy);
    if (dist < (if (d == 0) dead_r else 0.4 * R.r)) {
        s.hot = nil;
        return;
    }
    const a = std.math.atan2(dy, dx);
    var best: usize = 0;
    var bd: f32 = 9;
    for (R.ang[0..R.n], 0..) |ia, j| {
        const e = @abs(wrapPi(a - ia));
        if (e < bd) {
            bd = e;
            best = j;
        }
    }
    if (d > 0 and bd > R.gap * 0.6 + 0.12) {
        s.hot = nil;
        return;
    }
    const k = R.items[best];
    s.hot = k;
    if (s.items[k].isSub() and countChildren(s, k) > 0 and dist >= pick_k * R.r) {
        s.path[d] = k;
        s.depth = @intCast(d + 1);
        for (s.path[d + 1 ..]) |*p| p.* = nil;
    }
}

/// Walk a held stroke from the last sample to (x, y) in steps of 6 pt, so a fast flick (few,
/// far-apart samples, perhaps all queued before the menu's first frame) still passes every fork.
fn stroke(v: *View, x: f32, y: f32) void {
    const s = &v.ctx;
    const dx = x - s.lx;
    const dy = y - s.ly;
    const steps = @max(1, @ceil(@sqrt(dx * dx + dy * dy) / 6));
    // D113: the opening stroke is measured from the press, shifted onto the hub
    const off: [2]f32 = if (s.rel) blk: {
        const c = geo(v).c;
        break :blk .{ c[0] - s.x, c[1] - s.y };
    } else .{ 0, 0 };
    var i: f32 = 1;
    while (i <= steps) : (i += 1) markAt(v, s.lx + dx * i / steps + off[0], s.ly + dy * i / steps + off[1]);
    s.lx = x;
    s.ly = y;
    if (s.nt == s.trail.len) {
        std.mem.copyForwards([2]f32, s.trail[0 .. s.trail.len - 1], s.trail[1..]);
        s.nt -= 1;
    }
    s.trail[s.nt] = .{ x, y };
    s.nt += 1;
}

pub fn pointerMove(v: *View, x: f32, y: f32) void {
    const s = &v.ctx;
    if ((x - s.x0) * (x - s.x0) + (y - s.y0) * (y - s.y0) > 36) s.moved = true;
    if (s.style == .radial) {
        if (s.pressed) return stroke(v, x, y);
        hover(v, x, y);
        s.lx = x;
        s.ly = y;
        return;
    }
    const k = listHit(v, x, y) orelse return;
    s.hot = k;
    // hovering a sub-level opens it (instant, D36); a leaf closes deeper cascades
    const d = levelOf(s, k);
    if (s.items[k].isSub() and countChildren(s, k) > 0) {
        s.path[d] = k;
        s.depth = d + 1;
    } else s.depth = d;
}

pub fn pointerUp(v: *View, x: f32, y: f32) void {
    const s = &v.ctx;
    defer s.pressed = false;
    if (s.pressed and (x - s.x0) * (x - s.x0) + (y - s.y0) * (y - s.y0) > 36) s.moved = true;
    if (!s.pressed or !s.moved) return; // a click: the menu stays for the next click
    if (s.style == .radial) {
        stroke(v, x, y);
        // the stroke ends on a leaf: run it; on a sub-level (or the centre) the menu stays open
        if (s.hot != nil and !s.items[s.hot].isSub()) choose(v, s.hot);
        return;
    }
    if (listHit(v, x, y)) |k| if (!s.items[k].isSub()) choose(v, k);
}

fn listHit(v: *const View, x: f32, y: f32) ?u8 {
    const s = &v.ctx;
    var buf: [max_items]u8 = undefined;
    var d: i32 = s.depth;
    while (d >= 0) : (d -= 1) {
        const du: u8 = @intCast(d);
        const par = if (du == 0) nil else s.path[du - 1];
        if (du > 0 and par == nil) continue;
        for (children(s, par, &buf), 0..) |k, j| if (itemRect(v, du, j).contains(x, y)) return k;
    }
    return null;
}

pub fn key(v: *View, k: T.Key) void {
    const s = &v.ctx;
    var buf: [max_items]u8 = undefined;
    const kids = children(s, currentParent(s), &buf);
    if (kids.len == 0) return back(v);
    const at_i: ?usize = if (s.hot != nil) std.mem.indexOfScalar(u8, kids, s.hot) else null;
    switch (k) {
        .escape, .left, .backspace => back(v),
        .down, .tab => s.hot = kids[if (at_i) |i| (i + 1) % kids.len else 0],
        .up => s.hot = kids[if (at_i) |i| (i + kids.len - 1) % kids.len else kids.len - 1],
        .enter, .right, .space => if (s.hot != nil) choose(v, s.hot),
        else => {},
    }
}

// ------------------------------------------------------------------ drawing

pub fn emit(v: *View, e: *draw.Emitter) void {
    const s = &v.ctx;
    if (!s.open) return;
    const full = Rect{ .w = v.w, .h = v.h };
    v.node(.ctx_backdrop, full, full);
    if (s.style == .radial) emitRadial(v, e) else emitList(v, e);
}

fn emitList(v: *View, e: *draw.Emitter) void {
    const s = &v.ctx;
    const t = &v.tok;
    const full = Rect{ .w = v.w, .h = v.h };
    var buf: [max_items]u8 = undefined;
    var d: u8 = 0;
    while (d <= s.depth) : (d += 1) {
        const par = if (d == 0) nil else s.path[d - 1];
        if (d > 0 and par == nil) break;
        const r = levelRect(v, d);
        e.rect(.{ .x = r.x + 2, .y = r.y + 3, .w = r.w, .h = r.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 110), t.radius_sm, full);
        e.rect(r, t.surface_raised, t.radius_sm, full);
        outline(e, r, t.line_divider, full);
        for (children(s, par, &buf), 0..) |k, j| {
            const it = &s.items[k];
            const ir = itemRect(v, d, j);
            const open_here = d < s.depth and s.path[d] == k;
            if (k == s.hot or open_here) e.rect(ir, t.surface_hover, t.radius_sm, r);
            if (it.checked) |c| if (c) e.rect(.{ .x = ir.x + 7, .y = ir.y + 7, .w = 6, .h = 6 }, t.accent, 3, ir);
            const empty = it.isSub() and countChildren(s, k) == 0;
            e.text(.xs_medium, it.text(), ir.x + 20, ir.y + 14, if (empty) t.text_dim else t.text_primary, ir);
            if (it.isSub() and !empty) e.triangle(.{ .x = ir.x + ir.w - 12, .y = ir.y + 6, .w = 5, .h = 8 }, t.text_dim, ir);
            v.node(.{ .ctx_item = k }, ir, r);
        }
    }
}

fn polar(c: [2]f32, a: f32, r: f32) [2]f32 {
    return .{ c[0] + r * @cos(a), c[1] + r * @sin(a) };
}

/// A quadratic curve p0 → p2 bending through p1, as short segments.
fn curve(e: *draw.Emitter, p0: [2]f32, p1: [2]f32, p2: [2]f32, width: f32, col: tk.Rgba, clip: Rect) void {
    var prev = p0;
    var i: f32 = 1;
    while (i <= 16) : (i += 1) {
        const u = i / 16;
        const a = (1 - u) * (1 - u);
        const b = 2 * (1 - u) * u;
        const cc = u * u;
        const q = [2]f32{ a * p0[0] + b * p1[0] + cc * p2[0], a * p0[1] + b * p1[1] + cc * p2[1] };
        e.segment(prev[0], prev[1], q[0], q[1], width, col, clip);
        prev = q;
    }
}

/// A dimmed colour: text and marks at 55 %; `fill` (a pill body) stays nearly opaque so a dimmed
/// item reads over busy panels.
fn fadeK(c: tk.Rgba, dim: bool, fill: bool) tk.Rgba {
    if (!dim) return c;
    const a: u32 = c >> 24;
    return tk.withAlpha(c, @intCast(if (fill) a * 9 / 10 else a * 11 / 20));
}

fn fade(c: tk.Rgba, dim: bool) tk.Rgba {
    return fadeK(c, dim, false);
}

fn emitRadial(v: *View, e: *draw.Emitter) void {
    const s = &v.ctx;
    const t = &v.tok;
    const full = Rect{ .w = v.w, .h = v.h };
    const g = geo(v);
    const c = g.c;
    const R0 = &g.rings[0];
    // dotted ring round the dead zone; the open (or hot) top-level wedge lights its arc
    var a: f32 = 0;
    while (a < 2 * std.math.pi) : (a += 0.09) {
        e.rect(.{ .x = c[0] + (dead_r + 5) * @cos(a) - 0.75, .y = c[1] + (dead_r + 5) * @sin(a) - 0.75, .w = 1.5, .h = 1.5 }, tk.withAlpha(t.text_dim, 150), 0.75, full);
    }
    const hot_f = if (s.hot != nil) g.find(s.hot) else null;
    const lit: u8 = if (s.depth > 0) s.path[0] else if (hot_f != null and hot_f.?.ring == 0) s.hot else nil;
    if (lit != nil) if (std.mem.indexOfScalar(u8, R0.items[0..R0.n], lit)) |hk| {
        const mid = R0.ang[hk];
        const half = R0.gap / 2;
        var b = mid - half;
        while (b < mid + half) : (b += 0.05) {
            e.rect(.{ .x = c[0] + (dead_r + 5) * @cos(b) - 1.5, .y = c[1] + (dead_r + 5) * @sin(b) - 1.5, .w = 3, .h = 3 }, t.accent, 1.5, full);
        }
    };
    // branches grow out of each open item, bending from the direction the stroke came in
    for (1..g.n) |d| {
        const R = &g.rings[d];
        const ctl = polar(R.o, R.dir, 0.45 * R.r);
        for (0..R.n) |j| curve(e, R.o, ctl, polar(R.o, R.ang[j], R.r), 1, tk.withAlpha(t.text_dim, 110), full);
    }
    // the stroke that reaches the hot item (centre → each open item → it): the shape to learn
    if (hot_f) |hf| {
        for (0..hf.ring + 1) |d| {
            const R = &g.rings[d];
            const k = if (d == hf.ring) s.hot else s.path[d];
            const j = std.mem.indexOfScalar(u8, R.items[0..R.n], k) orelse break;
            const q = polar(R.o, R.ang[j], R.r);
            if (d == 0) {
                const from = polar(c, R.ang[j], dead_r + 9);
                e.segment(from[0], from[1], q[0], q[1], 2, tk.withAlpha(t.accent, 200), full);
            } else curve(e, R.o, polar(R.o, R.dir, 0.45 * R.r), q, 2, tk.withAlpha(t.accent, 200), full);
        }
    }
    // the live stroke while the button is held (a fading ink trail)
    if (s.pressed and s.nt > 1) for (1..s.nt) |i| {
        const al: u8 = @intCast(40 + 160 * i / s.nt);
        e.segment(s.trail[i - 1][0], s.trail[i - 1][1], s.trail[i][0], s.trail[i][1], 2.5, tk.withAlpha(t.text_secondary, al), full);
    };
    // centre: the deepest open level's name (or the hot swatch's colour name) below; a click
    // there goes back (or closes)
    const par = currentParent(s);
    const cr = Rect{ .x = c[0] - dead_r, .y = c[1] - dead_r, .w = 2 * dead_r, .h = 2 * dead_r };
    e.rect(cr, t.surface_raised, dead_r, full);
    const mark = if (par == nil) "x" else "<";
    e.text(.xs_medium, mark, c[0] - e.measure(.xs_medium, mark) / 2, c[1] + 4, t.text_secondary, full);
    const title = if (s.hot != nil and isSwatch(&s.items[s.hot])) s.items[s.hot].text() else if (par == nil) s.panel.label() else s.items[par].text();
    const tw = e.measure(.micro, title);
    e.rect(.{ .x = c[0] - tw / 2 - 7, .y = c[1] + dead_r + 5, .w = tw + 14, .h = 15 }, tk.withAlpha(t.surface_inset, 235), 7.5, full);
    e.text(.micro, title, c[0] - tw / 2, c[1] + dead_r + 15.5, t.text_secondary, full);
    // the items; the rings inside the open path dim all but the open parent
    for (0..g.n) |d| {
        const R = &g.rings[d];
        for (0..R.n) |j| {
            if (!R.shown(j)) continue;
            const k = R.items[j];
            const it = &s.items[k];
            const pr = R.rects[j];
            const hot = k == s.hot;
            const dim = d + 1 < g.n and k != s.path[d] and !hot;
            if (isSwatch(it)) {
                const col = t.clip_colors[swatchIndex(it) % 16];
                e.rect(.{ .x = pr.x + 1, .y = pr.y + 2, .w = pr.w, .h = pr.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 90), pr.w / 2, full);
                if (hot) e.rect(.{ .x = pr.x - 3, .y = pr.y - 3, .w = pr.w + 6, .h = pr.h + 6 }, t.accent, pr.w / 2 + 3, full);
                e.rect(.{ .x = pr.x - 1, .y = pr.y - 1, .w = pr.w + 2, .h = pr.h + 2 }, fade(tk.mix(t.line_divider, t.text_dim, 0.5), dim), pr.w / 2 + 1, full);
                e.rect(pr, fadeK(col, dim, true), pr.w / 2, full);
                if (it.checked) |ch| if (ch) e.rect(.{ .x = pr.x + pr.w / 2 - 3.5, .y = pr.y + pr.h / 2 - 3.5, .w = 7, .h = 7 }, t.surface_raised, 3.5, full);
            } else {
                e.rect(.{ .x = pr.x + 1, .y = pr.y + 2, .w = pr.w, .h = pr.h }, fade(tk.withAlpha(tk.rgba(0, 0, 0, 255), 90), dim), pill_h / 2, full);
                // a 1 pt rounded border under the pill (accent on the hot item and the open path)
                const open_here = d + 1 < g.n and k == s.path[d];
                e.rect(.{ .x = pr.x - 1, .y = pr.y - 1, .w = pr.w + 2, .h = pr.h + 2 }, if (hot or open_here) t.accent else fade(tk.mix(t.line_divider, t.text_dim, 0.5), dim), pill_h / 2 + 1, full);
                e.rect(pr, if (hot) t.surface_hover else fadeK(t.surface_raised, dim, true), pill_h / 2, full);
                if (it.checked) |ch| if (ch) e.rect(.{ .x = pr.x + 8, .y = pr.y + 8, .w = 6, .h = 6 }, fade(t.accent, dim), 3, pr);
                const empty = it.isSub() and countChildren(s, k) == 0;
                e.text(.xs_medium, it.text(), pr.x + 17, pr.y + 15, fade(if (empty) t.text_dim else t.text_primary, dim), pr);
                if (it.isSub() and !empty) e.triangle(.{ .x = pr.x + pr.w - 11, .y = pr.y + 7, .w = 5, .h = 8 }, fade(t.text_dim, dim), pr);
            }
            v.node(.{ .ctx_item = k }, pr, full);
        }
    }
}

fn outline(e: *draw.Emitter, r: Rect, c: tk.Rgba, clip: Rect) void {
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, c, 0, clip);
    e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, c, 0, clip);
}

// ------------------------------------------------------------------ MCP tree

/// The MCP id of item `k`: `ctx_menu.item.<k>` at the top level; a nested item adds its
/// ancestors' ids in front, e.g. `ctx_menu.item.3.5` (item 5 under item 3).
pub fn itemId(s: *const State, k: u8, buf: []u8) []const u8 {
    var chain: [max_depth + 2]u8 = undefined;
    var n: usize = 0;
    var p = k;
    while (p != nil and n < chain.len) : (p = s.items[p].parent) {
        chain[n] = p;
        n += 1;
    }
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("ctx_menu.item") catch return "";
    while (n > 0) {
        n -= 1;
        w.print(".{d}", .{chain[n]}) catch return "";
    }
    return w.buffered();
}

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    const s = &v.ctx;
    if (!s.open) return;
    const put = View.put;
    const F = std.fmt.bufPrint;
    var vb: [256]u8 = undefined;
    var idb: [64]u8 = undefined;
    var xb: [128]u8 = undefined;
    const full = Rect{ .w = v.w, .h = v.h };
    var g: Geo = undefined;
    if (s.style == .radial) geometry(v, &g);
    const rings: u8 = if (s.style == .radial) g.n else s.depth + 1;
    const hub: [2]f32 = if (s.style == .radial) g.c else .{ s.x, s.y };
    // D170: the top level's radius, and whether it is an arc (its middle direction, degrees)
    const R0: ?*const Ring = if (s.style == .radial) &g.rings[0] else null;
    const arc = if (R0) |r| r.arc else false;
    const r0: f32 = if (R0) |r| r.r else 0;
    const mid_deg: f32 = if (R0) |r| r.mid * 180 / std.math.pi else 0;
    try put(w, first, filter, .{ .id = "ctx_menu", .parent = "app", .role = "menu", .name = s.panel.label(), .rect = full, .visible = true, .value = try F(&vb, "{{\"style\":\"{s}\",\"panel\":\"{s}\",\"depth\":{d},\"rings\":{d},\"x\":{d:.0},\"y\":{d:.0},\"cx\":{d:.0},\"cy\":{d:.0},\"r\":{d:.0},\"arc\":{},\"mid\":{d:.0}}}", .{ @tagName(s.style), @tagName(s.panel), s.depth, rings, s.x, s.y, hub[0], hub[1], r0, arc, mid_deg }), .actions = "[\"escape\"]" });
    var buf: [max_items]u8 = undefined;
    var d: u8 = 0;
    while (d < rings) : (d += 1) {
        const par = if (d == 0) nil else s.path[d - 1];
        if (d > 0 and par == nil) break;
        const kids: []const u8 = if (s.style == .radial) g.rings[d].items[0..g.rings[d].n] else children(s, par, &buf);
        for (kids, 0..) |k, j| {
            if (s.style == .radial and !g.rings[d].shown(j)) continue;
            const it = &s.items[k];
            const r = if (s.style == .radial) g.rings[d].rects[j] else itemRect(v, d, j);
            const chk = if (it.checked) |c| (if (c) ",\"checked\":true" else ",\"checked\":false") else "";
            try put(w, first, filter, .{
                .id = itemId(s, k, &idb),
                .parent = "ctx_menu",
                .role = if (it.isSub()) "menu" else "menuitem",
                .name = it.text(),
                .rect = r,
                .visible = true,
                .extra = try F(&xb, ",\"level\":{d},\"hot\":{}{s}", .{ d, k == s.hot, chk }),
                .actions = "[\"click\"]",
            });
        }
    }
}

pub fn treeId(v: *const View, t: vw.Target, buf: []u8) []const u8 {
    return switch (t) {
        .ctx_item => |k| if (k < v.ctx.n) itemId(&v.ctx, k, buf) else "",
        .ctx_backdrop => "ctx_menu",
        else => "",
    };
}
