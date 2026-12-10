//! D81 panel context menus (docs/ux/context-menus.md): right-click on an empty (inactive) part
//! of a panel — arrangement, track headers, control bar, device rack, piano roll, mixer,
//! browser and every other area — opens a short menu: a few actions for that panel and one
//! "Customize" entry whose sub-level holds the panel's customization (Look, Density, Show,
//! Layout, Save to workspace). Items keep their own right-click (EQ band menu; clips, tracks,
//! devices, notes select as before).
//!
//! One menu model, two renderings behind a setting (`Style`):
//!   list    a cascading dropdown: sub-levels open to the side on hover or click
//!   radial  a pie: items on a ring round the pointer, the whole wedge is the target (Fitts),
//!           sub-levels drill in on the same centre (the centre goes back); press-drag-release
//!           with the right button selects in one stroke (marking menu)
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

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const nil: u8 = 0xff;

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

pub const max_items = 64;
pub const max_depth = 3;

pub const State = struct {
    open: bool = false,
    /// How the open menu is drawn: `pref`, except the Settings dropdown, which is always a list.
    style: Style = .radial,
    /// D89/D106: the user's right-click menu style (saved with the workspace prefs).
    pref: Style = .radial,
    /// The clip a clip menu was opened on, and the timeline tick under the pointer.
    clip: core.Id = 0,
    at: core.Tick = 0,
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
};

// ------------------------------------------------------------------ building

fn add(s: *State, parent: u8, label: []const u8, act: Act, checked: ?bool) u8 {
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
        .arrangement, .lane => if (x < L.lanes.x) .headers else .arrangement,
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
    const pa = panelAt(v, target, x, y) orelse return false;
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

pub fn open(v: *View, panel: Panel, area: u16, x: f32, y: f32) void {
    const pref = v.ctx.pref;
    const on_notes = v.ctx.on_notes and panel == .piano;
    v.ctx = .{ .open = true, .style = if (panel == .settings) .list else pref, .pref = pref, .panel = panel, .area = area, .x = x, .y = y, .on_notes = on_notes };
    build(v);
    v.ws.menu.open = false;
    if (v.pal.open) palette.close(v);
}

pub fn close(v: *View) void {
    v.ctx.open = false;
    v.ctx.pressed = false;
}

fn build(v: *View) void {
    const s = &v.ctx;
    const top = nil;
    if (s.panel == .settings) return buildSettings(v);
    if (s.panel == .clip) return buildClip(v);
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
        .clip_rename, .clip_color, .clip_duplicate, .clip_split, .clip_reverse, .clip_consolidate, .clip_warp, .clip_delete, .clip_loop => clipAct(v, p, a),
        .arr_item => |k| if (!vw.arrsel.run(v, arr_menu[k].action)) av.say(v, "{s}: select time or clips first", .{arr_menu[k].label}),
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

/// Names of the 16 clip colours (design/tokens.json clipColors order).
pub const colour_names = [16][]const u8{ "Red", "Orange", "Yellow", "Lime", "Green", "Mint", "Cyan", "Blue", "Indigo", "Violet", "Magenta", "Pink", "Sand", "Grey", "Silver", "Slate" };

pub fn colourRgb(v: *const View, k: usize) u32 {
    const c = v.tok.clip_colors[k % 16];
    return (c & 0xff) << 16 | (c & 0xff00) | ((c >> 16) & 0xff);
}

/// Live workflow: right-click on a clip (radial by default, D89; a list via Settings).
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
    _ = add(s, parent, "Rename  ⌘R", .clip_rename, null);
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
    buildClip(v);
}

/// D106 Settings dropdown: app-wide toggles, one sub-level per setting (add new settings here).
fn buildSettings(v: *View) void {
    const s = &v.ctx;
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
    if (v.ctx.panel != .settings) v.ctx.style = st;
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
pub const ring_r: f32 = 92;
pub const dead_r: f32 = 22;
const pill_h: f32 = 22;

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

/// Radial: the centre, kept inside the window so the whole ring is reachable.
pub fn centre(v: *const View) [2]f32 {
    // the margin is the ring plus its widest pill: side pills grow outwards from the ring, so a
    // fixed ring + 80 let a long label ("Add MIDI track") run past the window edge (polish-2)
    const s = &v.ctx;
    var buf: [max_items]u8 = undefined;
    const kids = children(s, currentParent(s), &buf);
    var wmax: f32 = 0;
    for (kids) |k| wmax = @max(wmax, @round(v.emitter(&.{}).measure(.xs_medium, s.items[k].text())) + 38);
    const r: f32 = if (kids.len > 6) ring_r + 16 else ring_r;
    const mx = @max(ring_r + 80, r - 12 + wmax + 6);
    const my = @max(ring_r + 30, r + pill_h / 2 + 6);
    return .{ std.math.clamp(v.ctx.x, mx, @max(mx, v.w - mx)), std.math.clamp(v.ctx.y, my, @max(my, v.h - my)) };
}

/// Radial: angle of slot `k` of `n` (the first at the top, clockwise), radians.
pub fn slotAngle(k: usize, n: usize) f32 {
    return -std.math.pi / 2.0 + @as(f32, @floatFromInt(k)) * 2 * std.math.pi / @as(f32, @floatFromInt(@max(n, 1)));
}

/// Radial: the slot whose wedge holds (x, y) — wedges reach to the window edge — or null in
/// the dead zone (the centre).
pub fn slotAt(v: *const View, x: f32, y: f32, n: usize) ?usize {
    if (n == 0) return null;
    const c = centre(v);
    const dx = x - c[0];
    const dy = y - c[1];
    if (dx * dx + dy * dy < dead_r * dead_r) return null;
    const step = 2 * std.math.pi / @as(f32, @floatFromInt(n));
    var a = std.math.atan2(dy, dx) + std.math.pi / 2.0 + step / 2;
    while (a < 0) a += 2 * std.math.pi;
    while (a >= 2 * std.math.pi) a -= 2 * std.math.pi;
    return @min(n - 1, @as(usize, @intFromFloat(a / step)));
}

pub fn pillRect(v: *const View, label: []const u8, k: usize, n: usize) Rect {
    const c = centre(v);
    const a = slotAngle(k, n);
    const w = @round(v.emitter(&.{}).measure(.xs_medium, label)) + 38; // check dot + text + arrow
    const r: f32 = if (n > 6) ring_r + 16 else ring_r;
    const px = c[0] + r * @cos(a);
    const py = c[1] + r * @sin(a);
    // centred at top and bottom; on the sides the label grows outwards
    const ca = @cos(a);
    const x = if (ca > 0.3) px - 12 else if (ca < -0.3) px - w + 12 else px - w / 2;
    return .{ .x = @round(x), .y = @round(py - pill_h / 2), .w = w, .h = pill_h };
}

// ------------------------------------------------------------------ input (routed here while open)

pub fn pointerDown(v: *View, x: f32, y: f32, right: bool) void {
    const s = &v.ctx;
    s.pressed = right;
    s.moved = false;
    s.x0 = x;
    s.y0 = y;
    if (s.style == .radial) {
        var buf: [max_items]u8 = undefined;
        const kids = children(s, currentParent(s), &buf);
        if (slotAt(v, x, y, kids.len)) |k| return choose(v, kids[k]);
        return back(v);
    }
    if (listHit(v, x, y)) |k| return choose(v, k);
    close(v); // outside every level
}

pub fn pointerMove(v: *View, x: f32, y: f32) void {
    const s = &v.ctx;
    if ((x - s.x0) * (x - s.x0) + (y - s.y0) * (y - s.y0) > 36) s.moved = true;
    if (s.style == .radial) {
        var buf: [max_items]u8 = undefined;
        const kids = children(s, currentParent(s), &buf);
        s.hot = if (slotAt(v, x, y, kids.len)) |k| kids[k] else nil;
        // marking: with the button held, going past a sub-level's pill drills in there
        if (s.pressed and s.hot != nil and s.items[s.hot].isSub() and countChildren(s, s.hot) > 0) {
            const c = centre(v);
            const far = ring_r + 34;
            if ((x - c[0]) * (x - c[0]) + (y - c[1]) * (y - c[1]) > far * far) {
                choose(v, s.hot);
                s.x = x;
                s.y = y;
            }
        }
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
    if (!s.pressed or !s.moved) return; // a click: the menu stays for the next click
    if (s.style == .radial) {
        var buf: [max_items]u8 = undefined;
        const kids = children(s, currentParent(s), &buf);
        if (slotAt(v, x, y, kids.len)) |k| if (!s.items[kids[k]].isSub()) choose(v, kids[k]);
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

fn emitRadial(v: *View, e: *draw.Emitter) void {
    const s = &v.ctx;
    const t = &v.tok;
    const full = Rect{ .w = v.w, .h = v.h };
    const c = centre(v);
    var buf: [max_items]u8 = undefined;
    const par = currentParent(s);
    const kids = children(s, par, &buf);
    const n = kids.len;
    // dotted ring round the dead zone; the hot wedge lights its arc and points at its pill
    var a: f32 = 0;
    while (a < 2 * std.math.pi) : (a += 0.09) {
        e.rect(.{ .x = c[0] + (dead_r + 5) * @cos(a) - 0.75, .y = c[1] + (dead_r + 5) * @sin(a) - 0.75, .w = 1.5, .h = 1.5 }, tk.withAlpha(t.text_dim, 150), 0.75, full);
    }
    if (s.hot != nil) if (std.mem.indexOfScalar(u8, kids, s.hot)) |hk| {
        const mid = slotAngle(hk, n);
        const half = std.math.pi / @as(f32, @floatFromInt(@max(n, 1)));
        var b = mid - half;
        while (b < mid + half) : (b += 0.05) {
            e.rect(.{ .x = c[0] + (dead_r + 5) * @cos(b) - 1.5, .y = c[1] + (dead_r + 5) * @sin(b) - 1.5, .w = 3, .h = 3 }, t.accent, 1.5, full);
        }
        e.segment(c[0] + (dead_r + 9) * @cos(mid), c[1] + (dead_r + 9) * @sin(mid), c[0] + (ring_r - 28) * @cos(mid), c[1] + (ring_r - 28) * @sin(mid), 1.5, tk.withAlpha(t.accent, 200), full);
    };
    // centre: the level's name below; a click there goes back (or closes)
    const cr = Rect{ .x = c[0] - dead_r, .y = c[1] - dead_r, .w = 2 * dead_r, .h = 2 * dead_r };
    e.rect(cr, t.surface_raised, dead_r, full);
    const mark = if (par == nil) "x" else "<";
    e.text(.xs_medium, mark, c[0] - e.measure(.xs_medium, mark) / 2, c[1] + 4, t.text_secondary, full);
    const title = if (par == nil) s.panel.label() else s.items[par].text();
    const tw = e.measure(.micro, title);
    e.rect(.{ .x = c[0] - tw / 2 - 7, .y = c[1] + dead_r + 5, .w = tw + 14, .h = 15 }, tk.withAlpha(t.surface_inset, 235), 7.5, full);
    e.text(.micro, title, c[0] - tw / 2, c[1] + dead_r + 15.5, t.text_secondary, full);
    for (kids, 0..) |k, j| {
        const it = &s.items[k];
        const pr = pillRect(v, it.text(), j, n);
        const hot = k == s.hot;
        e.rect(.{ .x = pr.x + 1, .y = pr.y + 2, .w = pr.w, .h = pr.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 90), pill_h / 2, full);
        // a 1 pt rounded border under the pill (accent on the hot wedge)
        e.rect(.{ .x = pr.x - 1, .y = pr.y - 1, .w = pr.w + 2, .h = pr.h + 2 }, if (hot) t.accent else tk.mix(t.line_divider, t.text_dim, 0.5), pill_h / 2 + 1, full);
        e.rect(pr, if (hot) t.surface_hover else t.surface_raised, pill_h / 2, full);
        if (it.checked) |ch| if (ch) e.rect(.{ .x = pr.x + 8, .y = pr.y + 8, .w = 6, .h = 6 }, t.accent, 3, pr);
        const empty = it.isSub() and countChildren(s, k) == 0;
        e.text(.xs_medium, it.text(), pr.x + 17, pr.y + 15, if (empty) t.text_dim else t.text_primary, pr);
        if (it.isSub() and !empty) e.triangle(.{ .x = pr.x + pr.w - 11, .y = pr.y + 7, .w = 5, .h = 8 }, t.text_dim, pr);
        v.node(.{ .ctx_item = k }, pr, full);
    }
}

fn outline(e: *draw.Emitter, r: Rect, c: tk.Rgba, clip: Rect) void {
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, c, 0, clip);
    e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, c, 0, clip);
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    const s = &v.ctx;
    if (!s.open) return;
    const put = View.put;
    const F = std.fmt.bufPrint;
    var vb: [192]u8 = undefined;
    var idb: [64]u8 = undefined;
    var xb: [96]u8 = undefined;
    const full = Rect{ .w = v.w, .h = v.h };
    try put(w, first, filter, .{ .id = "ctx_menu", .parent = "app", .role = "menu", .name = s.panel.label(), .rect = full, .visible = true, .value = try F(&vb, "{{\"style\":\"{s}\",\"panel\":\"{s}\",\"depth\":{d},\"x\":{d:.0},\"y\":{d:.0}}}", .{ @tagName(s.style), @tagName(s.panel), s.depth, s.x, s.y }), .actions = "[\"escape\"]" });
    var buf: [max_items]u8 = undefined;
    var d: u8 = 0;
    while (d <= s.depth) : (d += 1) {
        const par = if (d == 0) nil else s.path[d - 1];
        if (d > 0 and par == nil) break;
        if (s.style == .radial and d != s.depth) continue; // the ring shows one level
        const kids = children(s, par, &buf);
        for (kids, 0..) |k, j| {
            const it = &s.items[k];
            const r = if (s.style == .radial) pillRect(v, it.text(), j, kids.len) else itemRect(v, d, j);
            const chk = if (it.checked) |c| (if (c) ",\"checked\":true" else ",\"checked\":false") else "";
            try put(w, first, filter, .{
                .id = try F(&idb, "ctx_menu.item.{d}", .{k}),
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

pub fn treeId(t: vw.Target, buf: []u8) []const u8 {
    return switch (t) {
        .ctx_item => |k| std.fmt.bufPrint(buf, "ctx_menu.item.{d}", .{k}) catch "",
        .ctx_backdrop => "ctx_menu",
        else => "",
    };
}
