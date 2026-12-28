//! D27/D68 areas in the view (docs/workspaces/README.md): workspaces (D122: listed in the top bar's
//! workspace menu, settings_menu.zig, and ⇧Space; no tab strip), the area tree of the
//! active workspace laid out into `Layout`, area chrome (dividers, corner split/join hotspots,
//! headers, the area menu), floating and detached areas, preset keymaps (⌥0–⌥8 focus, show/hide
//! toggles), ⌘K actions and the MCP `area_*` / `workspace_*` operations.
//!
//! The arrangement, the bottom area (devices ⇄ piano roll) and the control bar are drawn by the
//! existing code (view.zig, devices_ui, piano_ui) into the rects of the areas that host them;
//! one area hosts each. The other editors are in editors_ui.zig. All of it is view state per
//! user: never in the project, never synced (saved in prefs by the app).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const fglass = @import("float_glass.zig");
const plooks = @import("panel_looks.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const wsp = @import("workspace.zig");
const eds = @import("editors_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const nil = at.nil;

/// Header strip of the 3DAW editors (browser, info, mixer …) and of floating areas.
pub const header_h: f32 = 22;
/// Corner hotspot (Blender: drag into the area = split, into a neighbour = join).
pub const corner_sz: f32 = 9;
/// Pointer travel before a corner press becomes a split/join gesture.
pub const corner_slop: f32 = 10;
/// Edge band of a target area that docks to that side (else the middle swaps).
pub const dock_band: f32 = 0.28;

// ------------------------------------------------------------------ workspaces

/// Sizes the view keeps outside the tree (docs/m5/layout.md), per workspace tab.
pub const Sizes = struct {
    header_w: f32 = Layout.header_w_default,
    track_scale: f32 = 1,
    bottom_h: [2]?f32 = .{ null, null },
    bottom_collapsed: bool = false,
    ppq: f32 = 20,
    pr_ppq: f32 = 0,
    bottom: vw.Bottom = .devices,
    /// R20: the workspace's default edit mode (Edit + Mix starts in Slip).
    edit_default: @import("edit_ui.zig").EditMode = .grid,
    /// Track header parts shown: in/out, sends, returns, mixer (live_hdr_ui).
    show: [4]bool = .{ true, true, true, true },
};

pub const Ws = struct {
    id: at.Name,
    label: at.Name,
    tree: at.Tree,
    keys: []wsp.Binding = &.{},
    /// The preset as loaded (toggles, sections, theme, focus order), owned by `arena`.
    base: wsp.Workspace,
    arena: std.heap.ArenaAllocator,
    /// Loaded from the user folder (saved there again; can be deleted).
    user: bool = false,
    sizes: Sizes = .{},
    /// Preset sections (track height …) applied once when the tab is first shown.
    fresh: bool = true,
    /// Window configurations 1–9 (Pro Tools-style snapshots of this tab's layout, edit_ui.zig).
    configs: [9]?*@import("edit_ui.zig").Config = @splat(null),
};

pub const Ref = struct { id: []const u8, label: []const u8, path: []const u8, user: bool, order: u8 = 0, about: []const u8 = "" };

pub const MenuItem = struct {
    label: [48]u8 = undefined,
    len: u8 = 0,
    op: MenuOp,
    checked: bool = false,
    sep: bool = false,
    pub fn text(m: *const MenuItem) []const u8 {
        return m.label[0..m.len];
    }
};
pub const MenuOp = union(enum) {
    editor: at.Editor,
    split: at.Split,
    join: u16,
    maximize,
    float,
    detach,
    dock_home,
    close,
    swap,
    ws_reset,
    ws_save,
    /// D157: Report an issue… on this area.
    report,
};

pub const Menu = struct {
    open: bool = false,
    area: u16 = nil,
    x: f32 = 0,
    y: f32 = 0,
    items: [32]MenuItem = undefined,
    n: u8 = 0,
};

/// Drag feedback drawn by `emitChrome`.
pub const Preview = union(enum) {
    none,
    split: struct { area: u16, dir: at.Split, at: f32 },
    join: struct { keep: u16, gone: u16 },
    dock: struct { target: u16, side: at.Side, rect: Rect },
};

pub const State = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(*Ws) = .empty,
    active: usize = 0,
    /// The shown workspace was just switched to (`arrive`).
    arrived: bool = false,
    /// The track selected before a preset that selects Main (Mastering); back on it afterwards.
    before_main: ?core.Id = null,
    /// A track was just added here: the highest id before it. The new one gets selected and shown.
    new_track_after: ?core.Id = null,
    new_track_wait: u8 = 0,
    /// Areas hosting the legacy editors in the active tree.
    detail: u16 = nil,
    arr: u16 = nil,
    bar: u16 = nil,
    last_bottom: vw.Bottom = .devices,
    /// Mixer panels: the first strip shown, the wheel's rest, and the selection last brought into view.
    mix_first: usize = 0,
    mix_wheel: f32 = 0,
    mix_seen: ?core.Id = null,
    menu: Menu = .{},
    preview: Preview = .none,
    browser: eds.Browser = .{},
    info: eds.Info = .{},
    /// Folders: shipped presets and the user's workspaces (null = none; tests).
    presets_dir: ?[]u8 = null,
    user_dir: ?[]u8 = null,
    library: std.ArrayList(Ref) = .empty,
    lib_arena: std.heap.ArenaAllocator,
    /// OS windows closed by the user (window.zig): those areas dock back next frame.
    closed: std.ArrayList(u16) = .empty,
    /// Screen origin of the main window's content (points, top-left), set by window.zig;
    /// used to map a drag in a detached window back onto the main window (re-dock).
    main_screen: ?[2]f32 = null,
    /// Bumped when anything worth saving changed (tree edits, tab switch, legacy sizes).
    saved_serial: u64 = 0,
    message: [96]u8 = undefined,
    message_len: u8 = 0,
    /// Prefs file (`<prefs dir>/workspaces.zon`), written by `autosave`.
    prefs_path: ?[]u8 = null,
    saved_key: u64 = 0,
    saved_ns: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) State {
        var s = State{ .gpa = gpa, .lib_arena = std.heap.ArenaAllocator.init(gpa) };
        s.browser.init(gpa);
        return s;
    }

    pub fn deinit(s: *State) void {
        for (s.list.items) |w| freeWs(s.gpa, w);
        s.list.deinit(s.gpa);
        s.library.deinit(s.gpa);
        s.lib_arena.deinit();
        s.closed.deinit(s.gpa);
        s.browser.deinit(s.gpa);
        s.info.deinit(s.gpa);
        if (s.presets_dir) |d| s.gpa.free(d);
        if (s.user_dir) |d| s.gpa.free(d);
        if (s.prefs_path) |d| s.gpa.free(d);
    }
};

fn freeWs(gpa: std.mem.Allocator, w: *Ws) void {
    for (w.configs) |c| if (c) |x| gpa.destroy(x);
    gpa.free(w.keys);
    w.arena.deinit();
    gpa.destroy(w);
}

/// A workspace tab from a parsed preset (copied into its own arena).
pub fn newWs(gpa: std.mem.Allocator, src: *const wsp.Workspace, user: bool) !*Ws {
    const w = try gpa.create(Ws);
    errdefer gpa.destroy(w);
    w.* = .{ .id = at.Name.from(src.id), .label = at.Name.from(src.label), .tree = undefined, .base = undefined, .arena = std.heap.ArenaAllocator.init(gpa), .user = user };
    errdefer w.arena.deinit();
    w.base = try deepCopy(w.arena.allocator(), src.*);
    w.tree = try wsp.toTree(&w.base);
    w.keys = try wsp.keymap(gpa, &w.base);
    if (src.view) |vs| applySizes(&w.sizes, vs) else for (src.sections) |sec| if (std.mem.eql(u8, sec.editor, "arrangement")) { // D160
        for ([_][]const u8{ "mixer.io", "mixer.sends", "mixer.returns" }, 0..) |id, k| if (std.mem.eql(u8, sec.id, id)) {
            w.sizes.show[k] = sec.visible;
        };
    };
    return w;
}

fn applySizes(s: *Sizes, vs: wsp.ViewSizes) void {
    if (vs.header_w > 0) s.header_w = vs.header_w;
    if (vs.bottom_devices > 0) s.bottom_h[0] = vs.bottom_devices;
    if (vs.bottom_piano > 0) s.bottom_h[1] = vs.bottom_piano;
    s.bottom_collapsed = vs.bottom_collapsed;
    if (vs.ppq > 0) s.ppq = vs.ppq;
    if (vs.piano_ppq > 0) s.pr_ppq = vs.piano_ppq;
    for (&s.show, 0..) |*b, k| b.* = vs.hidden >> @intCast(k) & 1 == 0;
}

/// Deep copy of a ZON value (strings and slices) into `a`.
fn deepCopy(a: std.mem.Allocator, v: anytype) error{OutOfMemory}!@TypeOf(v) {
    const V = @TypeOf(v);
    switch (@typeInfo(V)) {
        .pointer => |p| {
            if (p.size != .slice) return v;
            const out = try a.alloc(p.child, v.len);
            for (v, 0..) |x, i| out[i] = try deepCopy(a, x);
            return out;
        },
        .@"struct" => |s| {
            var out = v;
            inline for (s.fields) |f| @field(out, f.name) = try deepCopy(a, @field(v, f.name));
            return out;
        },
        .optional => return if (v) |x| try deepCopy(a, x) else null,
        else => return v,
    }
}

/// The built-in 3DAW Default tab (always available).
pub fn initDefault(v: *View) void {
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const ws = wsp.defaultWorkspace(arena.allocator()) catch return;
    const w = newWs(v.gpa, &ws, false) catch return;
    w.fresh = false; // the defaults are what the view starts with
    v.ws.list.append(v.gpa, w) catch freeWs(v.gpa, w);
}

pub fn cur(v: *const View) *Ws {
    return v.ws.list.items[v.ws.active];
}

/// Floating areas a preset sized for its reference window keep that size in a smaller one: at
/// 1024x640 Patterns + Playlist's channel rack (680x290 for 1440x900) covered two thirds of the
/// window (polish-2). A float larger than its preset size scaled to this window is shrunk to it
/// (not below 200x120) and kept on screen. Idempotent; runs with `View.fitSizes`.
pub fn fitFloats(v: *View) void {
    if (v.ws.list.items.len == 0) return;
    const w = cur(v);
    const ref = w.base.reference_window;
    const sx = @min(1, v.w / @max(1, ref[0]));
    const sy = @min(1, v.h / @max(1, ref[1]));
    const t = &w.tree;
    for (t.floats[0..t.n_floats]) |*f| {
        if (f.detached) continue;
        var bw = f.rect.w;
        var bh = f.rect.h;
        for (w.base.floating) |bf| if (std.mem.eql(u8, bf.node.id, t.nodes[f.node].name.slice())) {
            bw = bf.rect[2];
            bh = bf.rect[3];
        };
        // the wanted size: set once, and again whenever the rect is not what the last fit left
        // (the user resized or the preset set it); fitting never loses it (D96: before, a
        // float shrunk for a small window stayed small after the window grew back)
        if (f.want[0] == 0 or f.rect.w != f.fitted[0] or f.rect.h != f.fitted[1]) f.want = .{ f.rect.w, f.rect.h };
        f.rect.w = @min(f.want[0], @max(200, @round(bw * sx)));
        f.rect.h = @min(f.want[1], @max(120, @round(bh * sy)));
        f.fitted = .{ f.rect.w, f.rect.h };
        f.rect.x = std.math.clamp(f.rect.x, 0, @max(0, v.w - f.rect.w));
        f.rect.y = std.math.clamp(f.rect.y, 0, @max(0, v.h - f.rect.h));
    }
}
pub fn tree(v: *const View) *at.Tree {
    return &cur(v).tree;
}

// ------------------------------------------------------------------ solve → Layout

fn legacySize(ctx: *const anyopaque, t: *const at.Tree, i: u16) ?f32 {
    const v: *const View = @ptrCast(@alignCast(ctx));
    if (i != v.ws.detail) return null;
    const par = t.nodes[i].parent;
    if (par == nil or t.nodes[par].kind != .column) return null;
    return v.bottomWant();
}

pub fn solve(v: *const View, out: *at.Solution) void {
    tree(v).solve(.{ .w = v.w, .h = v.h }, .{ .ctx = v, .size = legacySize }, out);
}

/// Content rect of area `i` (floating areas: below their header strip).
pub fn content(v: *const View, s: *const at.Solution, i: u16) Rect {
    const r = s.rect[i];
    if (tree(v).floatOf(i) != null) return .{ .x = r.x, .y = r.y + header_h, .w = r.w, .h = @max(0, r.h - header_h) };
    return r;
}

pub fn layout(v: *const View) Layout {
    var s: at.Solution = .{};
    solve(v, &s);
    return layoutFrom(v, &s);
}

pub fn layoutFrom(v: *const View, s: *const at.Solution) Layout {
    const st = &v.ws;
    const top: Rect = if (st.bar != nil and s.shown[st.bar]) content(v, s, st.bar) else .{};
    const main: Rect = if (st.arr != nil and s.shown[st.arr]) content(v, s, st.arr) else .{};
    const panel: Rect = if (st.detail != nil and s.shown[st.detail]) content(v, s, st.detail) else .{};
    const live = @import("live_hdr_ui.zig");
    var L = if (live.on(v)) Layout.fromAreasLive(v.w, v.h, top, main, panel, live.headerWidth(v), v.trackHDefault()) else Layout.fromAreas(v.w, v.h, top, main, panel, v.header_w, v.trackHDefault());
    if (live.on(v) and top.h >= Layout.live_bar_h + 20) { // D117: title row, then Live's control row
        L.top.h = top.h - Layout.live_bar_h;
        L.live_bar = .{ .x = top.x, .y = top.y + L.top.h, .w = top.w, .h = Layout.live_bar_h };
    }
    L.lead = lead(v, top);
    // D122: no workspace tabs and no look toggle in the top bar any more (both are in the
    // workspace menu by the Settings gear and in the ⇧Space palette)
    const cvm = @import("clip_view_midi.zig"); // MIDI Clip View: boxes left, piano roll right
    if (panel.w > 0 and cvm.embedded(v)) {
        L.pr_embed = true;
        L.pr_inset = cvm.boxesWidth(v, panel.w);
    }
    return L;
}

/// The status message goes to a status bar area when the workspace has one.
pub fn statusInBar(v: *const View, s: *const at.Solution) bool {
    return tree(v).findEditor(s, .status_bar) != null;
}

/// Largest bottom-area height (the legacy divider clamps to it).
pub fn detailMax(v: *const View) f32 {
    var s: at.Solution = .{};
    solve(v, &s);
    if (v.ws.detail != nil and s.max[v.ws.detail] > 0) return s.max[v.ws.detail];
    return @max(Layout.panel_title_h, v.h - Layout.top_h - Layout.ruler_h - 1);
}

// ------------------------------------------------------------------ hosts (once per frame)

fn chainVisible(t: *const at.Tree, i: u16) bool {
    if (t.floatOf(i) != null) return t.nodes[i].visible;
    var k = i;
    while (k != nil) : (k = t.nodes[k].parent) if (!t.nodes[k].visible) return false;
    return true;
}

fn reachable(t: *const at.Tree, i: u16) bool {
    if (t.floatOf(i) != null) return true;
    var k = i;
    while (t.nodes[k].parent != nil) k = t.nodes[k].parent;
    return k == t.root;
}

fn valid(t: *const at.Tree, i: u16, eds_ok: []const at.Editor) bool {
    if (i == nil or i >= t.n_nodes or !t.nodes[i].live or !reachable(t, i)) return false;
    for (eds_ok) |e| if (t.nodes[i].editor == e) return true;
    return false;
}

fn pick(t: *const at.Tree, prefer: at.Editor, also: ?at.Editor) u16 {
    var fallback: u16 = nil;
    for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
        const i: u16 = @intCast(ii);
        if (!n.live or !reachable(t, i)) continue;
        const ok = n.editor == prefer or (also != null and n.editor == also.?);
        if (!ok) continue;
        if (n.editor == prefer and chainVisible(t, i)) return i;
        if (fallback == nil or (chainVisible(t, i) and !chainVisible(t, fallback))) fallback = i;
    }
    return fallback;
}

fn bottomEditor(b: vw.Bottom) at.Editor {
    return if (b == .piano) .clip else .device_chain;
}

/// Start of a frame: pick the areas that host the legacy editors and keep the bottom area's
/// editor and `View.bottom` in step (either may have changed: the area menu or the chips).
pub fn sync(v: *View) void {
    const st = &v.ws;
    const t = tree(v);
    for (st.closed.items) |node| redockClosed(v, node);
    st.closed.clearRetainingCapacity();
    const dl = [_]at.Editor{ .device_chain, .clip };
    if (!valid(t, st.detail, &dl)) st.detail = pick(t, bottomEditor(v.bottom), if (v.bottom == .piano) .device_chain else .clip);
    if (st.detail != nil) {
        const want = bottomEditor(v.bottom);
        if (t.nodes[st.detail].editor != want) {
            if (v.bottom != st.last_bottom) {
                t.nodes[st.detail].editor = want;
                t.touch();
            } else v.bottom = if (t.nodes[st.detail].editor == .clip) .piano else .devices;
        }
    }
    st.last_bottom = v.bottom;
    if (!valid(t, st.arr, &.{.arrangement})) st.arr = pick(t, .arrangement, null);
    if (!valid(t, st.bar, &.{.control_bar})) st.bar = pick(t, .control_bar, null);
    if (t.focus != nil and (t.focus >= t.n_nodes or !t.nodes[t.focus].live)) t.focus = nil;
    if (t.maximized != nil and (t.maximized >= t.n_nodes or !t.nodes[t.maximized].live)) t.maximized = nil;
}

/// Make area `i` the host of its legacy editor (a second arrangement/device area shows a
/// placeholder until clicked).
pub fn hostHere(v: *View, i: u16) void {
    const t = tree(v);
    switch (t.nodes[i].editor) {
        .arrangement => v.ws.arr = i,
        .control_bar => v.ws.bar = i,
        .device_chain, .clip => {
            v.ws.detail = i;
            v.bottom = if (t.nodes[i].editor == .clip) .piano else .devices;
            v.ws.last_bottom = v.bottom;
        },
        else => {},
    }
}

pub fn isLegacy(e: at.Editor) bool {
    return e == .arrangement or e == .device_chain or e == .clip or e == .control_bar;
}

/// Area `i` draws a legacy editor itself (it is the host).
pub fn hosts(v: *const View, i: u16) bool {
    return i == v.ws.arr or i == v.ws.detail or i == v.ws.bar;
}

// ------------------------------------------------------------------ workspaces

/// The workspace has Live's headers, dock and control row (D117), itself or as the user's copy.
pub fn liveStyle(v: *const View) bool {
    const w = cur(v);
    return w.id.eql(wsp.live_default_id) or std.mem.eql(u8, w.base.headers, "live");
}

/// D160, each frame: a workspace that wants the Main track selected gets it on arriving.
pub fn arrive(v: *View, p: *const core.Project) void {
    if (!v.ws.arrived or v.ll.ws_from != null) return;
    v.ws.arrived = false;
    const is_main = for (p.tracks.items) |*t| {
        if (t.role == .main and v.sel_track != null and v.sel_track.? == t.id) break true;
    } else false;
    if (!std.mem.eql(u8, cur(v).base.select, "main")) {
        // back from Mastering: the track worked on before it, not Main
        if (v.ws.before_main) |id| if (is_main and p.trackIndex(id) != null) {
            if (liveStyle(v)) @import("live_hdr_ui.zig").selectHeader(v, p, id, .{}) else v.sel_track = id;
            v.sel_device = null;
        };
        v.ws.before_main = null;
        return;
    }
    if (!is_main) v.ws.before_main = v.sel_track;
    for (p.tracks.items) |*t| if (t.role == .main) {
        if (liveStyle(v)) @import("live_hdr_ui.zig").selectHeader(v, p, t.id, .{}) else v.sel_track = t.id;
        v.sel_clip = null;
        v.sel_device = null;
    };
}

/// A track is about to be added by the user: once it exists it is selected and scrolled into
/// view (`showNewTrack`), so the next key or browser item goes to it.
pub fn expectTrack(v: *View, p: *const core.Project) void {
    var top: core.Id = 0;
    for (p.tracks.items) |*t| top = @max(top, t.id);
    v.ws.new_track_after = top;
    v.ws.new_track_wait = 0;
}

pub fn showNewTrack(v: *View, p: *const core.Project) void {
    const top = v.ws.new_track_after orelse return;
    for (p.tracks.items) |*t| if (t.id > top) {
        v.ws.new_track_after = null;
        _ = v.revealTrack(p, t.id);
        @import("arrsel_ui.zig").clearSel(v);
        if (liveStyle(v)) @import("live_hdr_ui.zig").selectHeader(v, p, t.id, .{});
        return;
    };
    v.ws.new_track_wait +|= 1;
    if (v.ws.new_track_wait > 120) v.ws.new_track_after = null; // refused
}

pub fn switchTo(v: *View, k: usize) void {
    if (k >= v.ws.list.items.len or k == v.ws.active) return;
    v.ws.arrived = true;
    saveSizes(v, cur(v));
    v.ws.active = k;
    loadSizes(v, cur(v));
    v.ws.detail = nil;
    v.ws.arr = nil;
    v.ws.bar = nil;
    v.ws.menu.open = false;
    v.ws.preview = .none;
    sync(v);
    v.ws.saved_serial +%= 0; // the tree serial differs per tab; prefs compare a combined key
}

pub fn saveSizes(v: *const View, w: *Ws) void {
    w.sizes = .{
        .header_w = v.header_w,
        .track_scale = v.track_scale,
        .bottom_h = v.bottom_h,
        .bottom_collapsed = v.bottom_collapsed,
        .ppq = v.ppq,
        .pr_ppq = v.pr.ppq,
        .bottom = v.bottom,
        .edit_default = v.edit_default,
        .show = v.lh.show,
    };
}

fn loadSizes(v: *View, w: *Ws) void {
    if (w.fresh) {
        w.fresh = false;
        applySections(v, w);
        return;
    }
    restoreSizes(v, w);
}

/// The view takes the tab's stored sizes (tab switch, window configuration recall).
pub fn restoreSizes(v: *View, w: *Ws) void {
    v.header_w = w.sizes.header_w;
    v.track_scale = w.sizes.track_scale;
    v.bottom_h = w.sizes.bottom_h;
    v.bottom_collapsed = w.sizes.bottom_collapsed;
    v.ppq = w.sizes.ppq;
    if (w.sizes.pr_ppq > 0) v.pr.ppq = w.sizes.pr_ppq;
    v.bottom = w.sizes.bottom;
    v.ws.last_bottom = v.bottom;
    v.edit_default = w.sizes.edit_default;
    v.lh.show = w.sizes.show;
    v.fitSizes();
}

/// First time a preset's tab shows: its sizes (detail height, track height …) become the view's.
fn applySections(v: *View, w: *Ws) void {
    const t = &w.tree;
    v.bottom_collapsed = false;
    v.bottom_h = w.sizes.bottom_h;
    // the bottom area's own size is the devices height (piano roll keeps its 45 % default)
    // a bottom area that starts collapsed: the view's collapse flag owns it (Shift+Tab restores)
    for (t.nodes[0..t.n_nodes]) |*n| if (n.live and (n.editor == .device_chain or n.editor == .clip) and n.collapsed) {
        n.collapsed = false;
        v.bottom_collapsed = true;
        v.bottom = if (n.editor == .clip) .piano else .devices;
        break;
    };
    for (t.nodes[0..t.n_nodes]) |*n| if (n.live and (n.editor == .device_chain or n.editor == .clip) and n.size > 0) {
        if (v.bottom_h[0] == null) v.bottom_h[0] = n.size;
        // Live-style presets keep one detail height for devices and clip (the 3DAW Default
        // keeps M4's taller piano roll)
        if (v.bottom_h[1] == null and !w.id.eql(wsp.default_id)) v.bottom_h[1] = n.size;
        break;
    };
    v.header_w = w.sizes.header_w;
    v.track_scale = w.sizes.track_scale;
    v.edit_default = .grid;
    v.lh.show = w.sizes.show;
    for (w.base.sections) |sec| {
        if (std.mem.eql(u8, sec.editor, "arrangement") and std.mem.eql(u8, sec.id, "track_height") and sec.size > 0)
            v.track_scale = sec.size / v.tok.track_h;
        // R20: `.{ .editor = "arrangement", .id = "edit_mode", .toggle = "slip" }`
        if (std.mem.eql(u8, sec.editor, "arrangement") and std.mem.eql(u8, sec.id, "edit_mode"))
            if (std.meta.stringToEnum(@import("edit_ui.zig").EditMode, sec.toggle)) |m| {
                v.edit_default = m;
            };
    }
    if (w.base.view) |vs| if (vs.track_h > 0) {
        v.track_scale = vs.track_h / v.tok.track_h;
    };
    for (t.nodes[0..t.n_nodes]) |*n| if (n.live and n.time_zoom > 0) switch (n.editor) {
        .arrangement => v.ppq = n.time_zoom,
        .clip => v.pr.ppq = n.time_zoom,
        else => {},
    };
    v.ws.last_bottom = v.bottom;
}

pub fn findWs(v: *const View, id: []const u8) ?usize {
    for (v.ws.list.items, 0..) |w, k| if (w.id.eql(id) or w.label.eql(id)) return k;
    return null;
}

/// Open (or switch to) a preset from the library by id or label.
pub fn openPreset(v: *View, id: []const u8) !usize {
    if (findWs(v, id)) |k| {
        switchTo(v, k);
        return k;
    }
    const ref = blk: {
        for (v.ws.library.items) |r| if (std.mem.eql(u8, r.id, id) or std.mem.eql(u8, r.label, id)) break :blk r;
        return error.NotFound;
    };
    const w = try loadFile(v.gpa, ref.path, ref.user);
    try v.ws.list.append(v.gpa, w);
    switchTo(v, v.ws.list.items.len - 1);
    return v.ws.list.items.len - 1;
}

fn loadFile(gpa: std.mem.Allocator, path: []const u8, user: bool) !*Ws {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readFileZ(a, path);
    const ws = try wsp.parse(a, src, null);
    return newWs(gpa, &ws, user);
}

extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn fclose(f: *anyopaque) c_int;
extern fn fread(ptr: [*]u8, size: usize, n: usize, f: *anyopaque) usize;
extern fn fwrite(ptr: [*]const u8, size: usize, n: usize, f: *anyopaque) usize;
extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern fn rename(a: [*:0]const u8, b: [*:0]const u8) c_int;
extern fn remove(path: [*:0]const u8) c_int;

/// Delete a file (D122 rename / delete of user workspaces). The web page provides no `remove`:
/// there a renamed or deleted workspace's old file stays (the web prefs are per browser).
fn removeFile(pz: [*:0]const u8) void {
    if (comptime @import("builtin").target.cpu.arch.isWasm()) return;
    _ = remove(pz);
}

/// Small files via libc (the view has no Io instance; files are a few KB).
pub fn readFileZ(a: std.mem.Allocator, path: []const u8) ![:0]u8 {
    var pb: [1024]u8 = undefined;
    const pz = std.fmt.bufPrintZ(&pb, "{s}", .{path}) catch return error.NameTooLong;
    const f = fopen(pz.ptr, "rb") orelse return error.FileNotFound;
    defer _ = fclose(f);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        try out.appendSlice(a, buf[0..n]);
        if (out.items.len > 4 << 20) return error.FileTooBig;
    }
    return out.toOwnedSliceSentinel(a, 0);
}

/// D117 browser prefs: the same atomic write (and its folder) as the workspace prefs.
pub fn writePrefsFile(a: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| _ = mkdir((try a.dupeZ(u8, dir)).ptr, 0o755);
    return writeFile(a, path, data);
}

fn writeFile(a: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const tmp = try std.fmt.allocPrintSentinel(a, "{s}.tmp", .{path}, 0);
    const pz = try a.dupeZ(u8, path);
    const f = fopen(tmp.ptr, "wb") orelse return error.CannotWrite;
    const n = fwrite(data.ptr, 1, data.len, f);
    _ = fclose(f);
    if (n != data.len) return error.CannotWrite;
    if (rename(tmp.ptr, pz.ptr) != 0) return error.CannotWrite;
}

/// Folders for presets (`design/presets`) and the user's workspaces (prefs dir/workspaces).
/// Scans both into the library; the app calls this once at start.
pub fn setDirs(v: *View, presets_dir: ?[]const u8, user_dir: ?[]const u8) void {
    const st = &v.ws;
    if (presets_dir) |d| st.presets_dir = v.gpa.dupe(u8, d) catch null;
    if (user_dir) |d| st.user_dir = v.gpa.dupe(u8, d) catch null;
    rescan(v);
}

/// Re-read the preset folders (labels for the tab menu, ⌘K and `workspace_list`).
pub fn rescan(v: *View) void {
    const st = &v.ws;
    st.library.clearRetainingCapacity();
    _ = st.lib_arena.reset(.retain_capacity);
    const a = st.lib_arena.allocator();
    for ([_]?[]u8{ st.presets_dir, st.user_dir }, [_]bool{ false, true }) |dir, user| {
        const d = dir orelse continue;
        const names = listZon(a, d) catch continue;
        std.mem.sort([]const u8, @constCast(names.items), {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                // the default first, then alphabetical
                const dx = std.mem.startsWith(u8, x, "3daw-default");
                const dy = std.mem.startsWith(u8, y, "3daw-default");
                if (dx != dy) return dx;
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        for (names.items) |name| {
            const path = std.fmt.allocPrint(a, "{s}/{s}", .{ d, name }) catch continue;
            const src = readFileZ(a, path) catch continue;
            const ws = wsp.parse(a, src, null) catch continue;
            // a user file with a shipped id overrides nothing: it is listed as the user's copy
            st.library.append(v.gpa, .{ .id = ws.id, .label = ws.label, .path = path, .user = user, .order = ws.order, .about = ws.about }) catch {};
        }
    }
}

const DIR = opaque {};
const Dirent = extern struct { d_ino: u64, d_seekoff: u64, d_reclen: u16, d_namlen: u16, d_type: u8, d_name: [1024]u8 };
extern fn opendir(path: [*:0]const u8) ?*DIR;
extern fn closedir(d: *DIR) c_int;
extern fn readdir(d: *DIR) ?*Dirent;

fn listZon(a: std.mem.Allocator, dir: []const u8) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    const dz = try a.dupeZ(u8, dir);
    const d = opendir(dz.ptr) orelse {
        // no directory listing (the web build): `<dir>/.index`, one file name per line
        const idx = try std.fmt.allocPrint(a, "{s}/.index", .{dir});
        const src = readFileZ(a, idx) catch return error.FileNotFound;
        var lines = std.mem.tokenizeAny(u8, src, "\r\n");
        while (lines.next()) |name| if (std.mem.endsWith(u8, name, ".zon") and name[0] != '.') try out.append(a, name);
        return out;
    };
    defer _ = closedir(d);
    while (readdir(d)) |e| {
        const name = e.d_name[0..e.d_namlen];
        if (!std.mem.endsWith(u8, name, ".zon") or name[0] == '.') continue;
        try out.append(a, try a.dupe(u8, name));
    }
    return out;
}

/// Open the library's presets as tabs at start (default first), unless prefs restored tabs.
pub fn openShipped(v: *View) void {
    for (v.ws.library.items) |r| {
        if (r.user) continue;
        if (findWs(v, r.id) != null) continue;
        const w = loadFile(v.gpa, r.path, false) catch continue;
        v.ws.list.append(v.gpa, w) catch freeWs(v.gpa, w);
    }
}

/// Save the active workspace as a user preset (`name` = label; id derived). Returns its id.
pub fn saveUser(v: *View, label_in: []const u8) ![]const u8 {
    const dir = v.ws.user_dir orelse return error.NoUserDir;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const w = cur(v);
    saveSizes(v, w);
    var idb: [64]u8 = undefined;
    const label = if (label_in.len > 0) label_in else w.label.slice();
    var n: usize = 0;
    for (label) |c| {
        if (n == idb.len) break;
        idb[n] = if (std.ascii.isAlphanumeric(c)) std.ascii.toLower(c) else '_';
        n += 1;
    }
    const id = try std.fmt.allocPrint(a, "user_{s}", .{idb[0..n]});
    var base = w.base;
    base.id = id;
    base.label = label;
    base.order = 0;
    if (liveStyle(v)) base.headers = "live"; // a copy of Arrange + Session keeps its headers
    const ws = try wsp.fromTree(a, &w.tree, &base, sizesOut(v, w));
    _ = mkdir((try a.dupeZ(u8, dir)).ptr, 0o755);
    var aw: std.Io.Writer.Allocating = .init(a);
    try wsp.write(&aw.writer, ws);
    const path = try std.fmt.allocPrint(a, "{s}/{s}.zon", .{ dir, id });
    try writeFile(a, path, aw.written());
    rescan(v);
    // the tab becomes the user's workspace (same tree, new id/label)
    const nw = try newWs(v.gpa, &ws, true);
    nw.fresh = false;
    nw.sizes = w.sizes;
    if (findWs(v, id)) |k| {
        freeWs(v.gpa, v.ws.list.items[k]);
        v.ws.list.items[k] = nw;
        if (k != v.ws.active) switchTo(v, k);
    } else {
        try v.ws.list.append(v.gpa, nw);
        switchTo(v, v.ws.list.items.len - 1);
    }
    return nw.id.slice();
}

/// Back to the preset file's layout (the shipped/user file, else the built-in default).
pub fn resetActive(v: *View) !void {
    const w = cur(v);
    var path: ?[]const u8 = null;
    for (v.ws.library.items) |r| if (w.id.eql(r.id)) {
        path = r.path;
    };
    const nw = if (path) |p| try loadFile(v.gpa, p, w.user) else blk: {
        var arena = std.heap.ArenaAllocator.init(v.gpa);
        defer arena.deinit();
        const ws = try wsp.defaultWorkspace(arena.allocator());
        break :blk try newWs(v.gpa, &ws, false);
    };
    freeWs(v.gpa, w);
    v.ws.list.items[v.ws.active] = nw;
    v.ws.detail = nil;
    v.ws.arr = nil;
    v.ws.bar = nil;
    nw.fresh = false;
    applySections(v, nw);
    sync(v);
}

// ------------------------------------------------------------------ D122: the workspace menu

/// One workspace the top bar's workspace menu and the ⇧Space palette offer: an open one (`open`
/// = its index in `list`) or a library preset not opened yet (`lib` = its index in `library`).
pub const Entry = struct {
    label: []const u8,
    id: []const u8,
    user: bool,
    open: ?usize = null,
    lib: ?usize = null,
    active: bool = false,
    /// D160: 1–6 = the workflow presets in order.
    order: u8 = 0,
    about: []const u8 = "",
};

/// Every workspace, built-in and the user's: the Live default first, then the six workflow
/// presets (D160), then the other open ones in order, then the presets on disk not open yet (a user workspace saved earlier, …).
pub fn entries(v: *const View, out: []Entry) []Entry {
    var n: usize = 0;
    const def = findWs(v, wsp.live_default_id);
    if (def) |k| {
        const w = v.ws.list.items[k];
        out[0] = .{ .label = w.label.slice(), .id = w.id.slice(), .user = w.user, .open = k, .active = k == v.ws.active, .about = "Everything in one place, as in Live" };
        n = 1;
    }
    for (1..n_workflows + 1) |o| for (v.ws.list.items, 0..) |w, k| {
        if (n == out.len or w.base.order != o) continue;
        out[n] = .{ .label = w.label.slice(), .id = w.id.slice(), .user = w.user, .open = k, .active = k == v.ws.active, .order = w.base.order, .about = w.base.about };
        n += 1;
        break;
    };
    for (v.ws.list.items, 0..) |w, k| {
        if (n == out.len) return out[0..n];
        if (def != null and def.? == k) continue;
        if (w.base.order > 0 and w.base.order <= n_workflows) continue;
        out[n] = .{ .label = w.label.slice(), .id = w.id.slice(), .user = w.user, .open = k, .active = k == v.ws.active };
        n += 1;
    }
    for (v.ws.library.items, 0..) |r, k| {
        if (n == out.len) break;
        if (findWs(v, r.id) != null) continue;
        var dup = false; // a user file with a shipped id: one row
        for (out[0..n]) |o| dup = dup or std.mem.eql(u8, o.id, r.id);
        if (dup) continue;
        // a shipped preset closed by a reset stays listed (it opens again on a click)
        out[n] = .{ .label = r.label, .id = r.id, .user = r.user, .lib = k };
        n += 1;
    }
    return out[0..n];
}

/// D160: Production, Mixing, Mastering, Sound design, Recording, Editing.
pub const n_workflows = 6;

/// ⌃⌥1 = the Live default, ⌃⌥2–7 = the workflow presets. False when there is no such preset.
pub fn showWorkflow(v: *View, n: usize) bool {
    if (n == 0) return openDefault(v);
    for (v.ws.list.items, 0..) |w, k| if (w.base.order == n) {
        switchTo(v, k);
        return true;
    };
    for (v.ws.library.items) |r| if (r.order == n) {
        _ = openPreset(v, r.id) catch return false;
        return true;
    };
    return false;
}

/// Show a workspace from `entries` (switch to it, or open the preset first).
pub fn activate(v: *View, e: Entry) void {
    if (e.open) |k| return switchTo(v, k);
    if (e.lib) |k| if (k < v.ws.library.items.len) {
        _ = openPreset(v, v.ws.library.items[k].id) catch |err| say(v, "Workspace: {s}", .{@errorName(err)});
    };
}

/// D122: show the Live default (Arrange + Session), opening its preset if it is not open.
/// False when there is no such preset (tests without the preset folder): the view stays put.
pub fn openDefault(v: *View) bool {
    if (findWs(v, wsp.live_default_id)) |k| {
        switchTo(v, k);
        return true;
    }
    _ = openPreset(v, wsp.live_default_id) catch return false;
    return true;
}

/// Close open workspace `k` (its tab state is dropped; a preset stays in the library).
fn dropWs(v: *View, k: usize) void {
    if (k >= v.ws.list.items.len or v.ws.list.items.len < 2) return;
    if (k == v.ws.active) {
        // leave it first: the Live default, else its neighbour
        const to = if (findWs(v, wsp.live_default_id)) |d| (if (d != k) d else if (k == 0) 1 else k - 1) else if (k == 0) 1 else k - 1;
        switchTo(v, to);
    }
    freeWs(v.gpa, v.ws.list.items[k]);
    _ = v.ws.list.orderedRemove(k);
    if (v.ws.active > k) v.ws.active -= 1;
    v.ws.saved_serial +%= 1;
    v.aero.last_ws = std.math.maxInt(usize) - 1; // indices moved: re-check the workspace look (D78)
}

fn userPath(v: *const View, id: []const u8) ?[]const u8 {
    for (v.ws.library.items) |r| if (r.user and std.mem.eql(u8, r.id, id)) return r.path;
    return null;
}

/// Rename the active workspace. A user workspace is saved under the new name and its old file
/// goes; a built-in one is kept and a renamed copy becomes the user's (shipped presets are
/// never rewritten). Returns the new id.
pub fn renameActive(v: *View, label: []const u8) ![]const u8 {
    const name = std.mem.trim(u8, label, " \t");
    if (name.len == 0) return error.EmptyName;
    const old = cur(v);
    var oldb: [64]u8 = undefined;
    const old_id = oldb[0..old.id.slice().len];
    @memcpy(old_id, old.id.slice());
    const was_user = old.user;
    var pb: [1024]u8 = undefined;
    const old_path: ?[]const u8 = if (was_user) if (userPath(v, old_id)) |p| (std.fmt.bufPrint(&pb, "{s}", .{p}) catch null) else null else null;
    const id = try saveUser(v, name);
    if (was_user and !std.mem.eql(u8, id, old_id)) {
        if (old_path) |p| {
            var zb: [1030]u8 = undefined;
            if (std.fmt.bufPrintZ(&zb, "{s}", .{p})) |pz| {
                removeFile(pz.ptr);
            } else |_| {}
        }
        if (findWs(v, old_id)) |k| dropWs(v, k);
        rescan(v);
    }
    return cur(v).id.slice();
}

/// Delete the active user workspace: its file is kept as `<id>.zon.deleted` (out of the list,
/// recoverable by renaming it back) and the view goes to the Live default.
pub fn deleteActive(v: *View) !void {
    const w = cur(v);
    if (!w.user) return error.BuiltIn;
    if (userPath(v, w.id.slice())) |p| {
        var a: [1030]u8 = undefined;
        var b: [1040]u8 = undefined;
        const pz = try std.fmt.bufPrintZ(&a, "{s}", .{p});
        const dz = try std.fmt.bufPrintZ(&b, "{s}.deleted", .{p});
        removeFile(dz.ptr);
        if (rename(pz.ptr, dz.ptr) != 0) return error.CannotWrite;
    }
    const k = v.ws.active;
    if (v.ws.list.items.len < 2 and !openDefault(v)) return error.LastWorkspace;
    dropWs(v, k);
    rescan(v);
    if (!cur(v).id.eql(wsp.live_default_id)) _ = openDefault(v);
}

/// D122 "Reset to the default setup": every open workspace back to its preset (the user's own
/// files stay on disk and in the menu), Arrange + Session shown, the Live look on.
pub fn resetAll(v: *View) void {
    for (v.ws.list.items) |w| freeWs(v.gpa, w);
    v.ws.list.clearRetainingCapacity();
    v.ws.active = 0;
    v.ws.detail = nil;
    v.ws.arr = nil;
    v.ws.bar = nil;
    v.ws.menu.open = false;
    v.ws.preview = .none;
    initDefault(v);
    openShipped(v);
    if (findWs(v, wsp.live_default_id)) |k| {
        v.ws.active = k;
        loadSizes(v, cur(v));
    } else restoreSizes(v, cur(v));
    sync(v);
    v.ws.saved_serial +%= 1;
    v.aero.restore_set = false; // a workspace look (D78) has nothing to restore any more
    v.aero.last_ws = v.ws.active;
    v.req(.{ .set_look = .{ .id = wsp.live_default_look } });
}

fn hiddenBits(show: [4]bool) u8 {
    var b: u8 = 0;
    for (show, 0..) |s, k| if (!s) {
        b |= @as(u8, 1) << @intCast(k);
    };
    return b;
}

fn sizesOut(v: *const View, w: *const Ws) wsp.ViewSizes {
    _ = w;
    return .{
        .header_w = v.header_w,
        .track_h = v.trackHDefault(),
        .bottom_devices = v.bottom_h[0] orelse 0,
        .bottom_piano = v.bottom_h[1] orelse 0,
        .bottom_collapsed = v.bottom_collapsed,
        .ppq = v.ppq,
        .piano_ppq = v.pr.ppq,
        .hidden = hiddenBits(v.lh.show),
    };
}

// ------------------------------------------------------------------ prefs

/// Something worth saving changed since `markSaved` (the app polls this and writes prefs).
pub fn prefsKey(v: *const View) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&v.ws.active));
    for (v.ws.list.items) |w| h.update(std.mem.asBytes(&w.tree.serial));
    h.update(std.mem.asBytes(&v.header_w));
    h.update(std.mem.asBytes(&v.bottom_h));
    h.update(std.mem.asBytes(&v.bottom_collapsed));
    h.update(std.mem.asBytes(&v.track_scale));
    h.update(std.mem.asBytes(&v.ws.list.items.len));
    h.update(std.mem.asBytes(&v.ctx.style));
    h.update(std.mem.asBytes(&v.lab.pref));
    h.update(std.mem.asBytes(&v.lab.pref_jalt));
    h.update(plooks.appTok(v).look.id.slice());
    h.update(v.plook.pal.slice());
    h.update(std.mem.asBytes(&v.glass_off));
    h.update(if (v.anim.user) |m| @tagName(m) else "-");
    for (v.plook.owns()) |*o| h.update(o.id.slice());
    vw.station.hashPrefs(v, &h); // D195
    return h.final();
}

/// Every open tab (with its tree, floats and sizes) as one ZON document.
pub fn writePrefs(v: *View, out: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    saveSizes(v, cur(v));
    var list = try a.alloc(wsp.Workspace, v.ws.list.items.len);
    for (v.ws.list.items, 0..) |w, k| {
        const sz: wsp.ViewSizes = if (k == v.ws.active) sizesOut(v, w) else .{
            .header_w = w.sizes.header_w,
            .track_h = @round(v.tok.track_h * w.sizes.track_scale),
            .bottom_devices = w.sizes.bottom_h[0] orelse 0,
            .bottom_piano = w.sizes.bottom_h[1] orelse 0,
            .bottom_collapsed = w.sizes.bottom_collapsed,
            .ppq = w.sizes.ppq,
            .piano_ppq = w.sizes.pr_ppq,
            .hidden = hiddenBits(w.sizes.show),
        };
        list[k] = try wsp.fromTree(a, &w.tree, &w.base, sz);
    }
    const lab = @import("lab_ui.zig");
    // the app's look (under a workspace that brings its own: the one to go back to), D196
    const app_look: []const u8 = if (v.aero.restore_set) v.aero.restore.slice() else plooks.appTok(v).look.id.slice();
    const owns = try a.alloc(wsp.OwnPalette, v.plook.n_own);
    for (v.plook.owns(), owns) |*o, *x| x.* = .{ .id = o.id.slice(), .label = o.label.slice(), .bg = plooks.toRgb(o.bg), .main = plooks.toRgb(o.main), .second = plooks.toRgb(o.second) };
    try wsp.write(out, wsp.Prefs{ .app_look = app_look, .app_palette = if (v.aero.restore_set) "" else v.plook.pal.slice(), .palettes = owns, .active = cur(v).id.slice(), .workspaces = list, .menu_style = @tagName(v.ctx.pref), .glass = if (v.glass_off) "off" else "on", .motion = if (v.anim.user) |m| @tagName(m) else "", .default_rev = wsp.default_rev, .specimen_look = lab.prefName(v), .specimen_journey = if (v.lab.pref_jalt == 2) "counter" else "scene", .station = try vw.station.writePrefs(v, a) });
}

/// Restore tabs from a prefs document (replaces the open tabs). False if it did not parse.
pub fn readPrefs(v: *View, src: [:0]const u8) bool {
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const prefs = wsp.parsePrefs(arena.allocator(), src, null) catch return false;
    if (prefs.workspaces.len == 0) return false;
    var fresh: std.ArrayList(*Ws) = .empty;
    for (prefs.workspaces) |*ws| {
        const w = newWs(v.gpa, ws, std.mem.startsWith(u8, ws.id, "user_")) catch continue;
        w.fresh = false;
        if (ws.view) |vs| if (vs.track_h > 0) {
            w.sizes.track_scale = vs.track_h / v.tok.track_h;
        };
        fresh.append(v.gpa, w) catch freeWs(v.gpa, w);
    }
    if (fresh.items.len == 0) {
        fresh.deinit(v.gpa);
        return false;
    }
    for (v.ws.list.items) |w| freeWs(v.gpa, w);
    v.ws.list.deinit(v.gpa);
    v.ws.list = fresh;
    v.ws.active = 0;
    @import("lab_ui.zig").setPrefName(v, prefs.specimen_look, prefs.specimen_journey);
    vw.station.readPrefs(v, &prefs.station); // D195
    if (std.meta.stringToEnum(vw.ctx_menu.Style, prefs.menu_style)) |st0| {
        const st: vw.ctx_menu.Style = if (st0 == .radial and prefs.default_rev < wsp.list_menu_rev) .list else st0; // D172
        v.ctx.pref = st;
        v.ctx.style = st;
    }
    v.glass_off = std.mem.eql(u8, prefs.glass, "off"); // D187
    v.anim.user = std.meta.stringToEnum(@import("anim.zig").Motion, prefs.motion);
    plooks.restore(v, prefs.palettes, prefs.app_look, prefs.app_palette); // D196
    for (v.ws.list.items, 0..) |w, k| if (w.id.eql(prefs.active)) {
        v.ws.active = k;
    };
    const w = cur(v);
    // sizes of the active tab
    v.header_w = w.sizes.header_w;
    v.track_scale = w.sizes.track_scale;
    v.bottom_h = w.sizes.bottom_h;
    v.bottom_collapsed = w.sizes.bottom_collapsed;
    v.ppq = w.sizes.ppq;
    if (w.sizes.pr_ppq > 0) v.pr.ppq = w.sizes.pr_ppq;
    v.ws.detail = nil;
    v.ws.arr = nil;
    v.ws.bar = nil;
    v.lh.show = w.sizes.show;
    v.fitSizes(); // saved in another window size (polish pass)
    sync(v);
    // D122: a file from before the Live default whose active workspace is the old default
    // (3DAW Default, what every install started in) moves to Arrange + Session once; any
    // other saved choice, and every choice saved since, is kept
    if (prefs.default_rev < wsp.live_default_rev and cur(v).id.eql(wsp.default_id)) _ = openDefault(v);
    return true;
}

/// App start: preset folders, then the saved workspaces from prefs (else the shipped presets
/// open, Arrange + Session shown: D122). `prefs_dir` null = nothing is read or written (tests, CI).
pub fn startup(v: *View, presets_dir: ?[]const u8, prefs_dir: ?[]const u8) void {
    var ub: [1024]u8 = undefined;
    const user: ?[]const u8 = if (prefs_dir) |d| std.fmt.bufPrint(&ub, "{s}/workspaces", .{d}) catch null else null;
    setDirs(v, presets_dir, user);
    @import("rows_curve.zig").loadPrefs(v, prefs_dir); // D198 your own curves
    @import("live_browser_ui.zig").loadPrefs(v, prefs_dir); // D117 collections, Places, columns
    if (prefs_dir) |d| {
        v.ws.prefs_path = std.fmt.allocPrint(v.gpa, "{s}/workspaces.zon", .{d}) catch null;
        if (v.ws.prefs_path) |pp| {
            var arena = std.heap.ArenaAllocator.init(v.gpa);
            defer arena.deinit();
            if (readFileZ(arena.allocator(), pp)) |src| {
                if (readPrefs(v, src)) {
                    openShipped(v); // presets newer than the file (D160), and a picture for every one
                    v.ws.saved_key = prefsKey(v);
                    return;
                }
                std.log.warn("ui: {s} did not parse; starting from the presets", .{pp});
            } else |_| {}
        }
    }
    openShipped(v);
    _ = openDefault(v); // D122: a fresh start is the faithful Live setup
    v.ws.saved_key = prefsKey(v);
}

/// Write the prefs file when something changed (at most once a second unless `force`).
pub fn autosave(v: *View, force: bool) void {
    @import("live_browser_ui.zig").autosave(v, force);
    if (v.ll.ws_from != null) { // a hovered layout is not a choice yet
        if (!force) return;
        @import("layout_look_ui.zig").endPreview(v);
    }
    const path = v.ws.prefs_path orelse return;
    const key = prefsKey(v);
    if (key == v.ws.saved_key) return;
    const now = core.rt.clockNs(8);
    if (!force and now -% v.ws.saved_ns < std.time.ns_per_s) return;
    v.ws.saved_ns = now;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    writePrefs(v, &aw.writer) catch return;
    if (std.fs.path.dirname(path)) |dir| _ = mkdir((a.dupeZ(u8, dir) catch return).ptr, 0o755);
    writeFile(a, path, aw.written()) catch |e| {
        std.log.warn("ui: workspace prefs not saved: {t}", .{e});
        return;
    };
    v.ws.saved_key = key;
}

// ------------------------------------------------------------------ operations (menu, keys, ⌘K, MCP)

pub const Op = union(enum) {
    split: struct { dir: at.Split, frac: f32 = 0.5, editor: ?at.Editor = null, new_first: bool = false },
    join: u16,
    set_editor: at.Editor,
    swap,
    show: bool,
    toggle,
    maximize,
    float: ?Rect,
    detach: ?Rect,
    dock: struct { target: u16, side: at.Side, frac: f32 = 0.35 },
    dock_home,
    close,
    size: f32,
    zoom: f32,
    focus,
    tool_device: u64,
};

pub const OpError = at.Error || error{ NotFound, Last };

/// Apply one area operation to area `i` of the active workspace. Returns the area the
/// operation produced (split: the new area), else `i`.
pub fn apply(v: *View, i: u16, op: Op) OpError!u16 {
    const t = tree(v);
    if (i >= t.n_nodes or !t.nodes[i].live) return error.NotFound;
    // splits (e.g. Live's left column) can be shown/hidden and sized; the rest is per area
    const split_ok = op == .show or op == .toggle or op == .size;
    if (!t.isArea(i) and !split_ok) return error.NotArea;
    defer sync(v);
    switch (op) {
        .split => |s| {
            const e = s.editor orelse dupEditor(t.nodes[i].editor);
            const n = try t.split(i, s.dir, s.frac, e, s.new_first);
            if (e == .tool) if (v.sel_device) |d| {
                t.nodes[n].tool_dev = d;
            };
            return n;
        },
        .join => |other| try t.join(i, other),
        .set_editor => |e| {
            t.setEditor(i, e);
            if (isLegacy(e)) hostHere(v, i);
            if (e == .tool and t.nodes[i].tool_dev == 0) if (v.sel_device) |d| {
                t.nodes[i].tool_dev = d;
            };
        },
        .swap => {
            t.swapEditor(i);
            if (isLegacy(t.nodes[i].editor)) hostHere(v, i);
        },
        .show => |on| if (on) t.reveal(i) else t.setVisible(i, false),
        .toggle => t.toggleNode(i),
        .maximize => {
            t.maximized = if (t.maximized == i) nil else i;
            t.touch();
        },
        .float => |r| {
            if (t.countAreas() <= 1 and t.floatOf(i) == null) return error.Last;
            _ = try t.float(i, r orelse defaultFloatRect(v, i));
        },
        .detach => |r| {
            const k = t.floatOf(i) orelse blk: {
                if (t.countAreas() <= 1) return error.Last;
                break :blk try t.float(i, defaultFloatRect(v, i));
            };
            const fr = t.floats[k].rect;
            t.setDetached(k, true, r orelse .{ .w = @max(fr.w, 320), .h = @max(fr.h, 200) });
        },
        .dock => |d| {
            const k = t.floatOf(i) orelse return error.NotFloating;
            try t.dock(k, d.target, d.side, d.frac);
        },
        .dock_home => {
            const k = t.floatOf(i) orelse return error.NotFloating;
            try t.dockHome(k);
        },
        .close => {
            if (t.countAreas() <= 1 and t.floatOf(i) == null) return error.Last;
            try t.close(i);
        },
        .size => |sz| {
            const n = &t.nodes[i];
            if (i == v.ws.detail) {
                v.bottom_h[@intFromEnum(v.bottom)] = sz;
                v.bottom_collapsed = false;
            } else if (t.floatOf(i)) |k| {
                t.floats[k].rect.h = sz;
            } else {
                n.size = sz;
                n.ratio = 0;
            }
            t.touch();
        },
        .zoom => |z| {
            t.nodes[i].zoom = std.math.clamp(z, 0.75, 2);
            t.touch();
        },
        .focus => {
            t.reveal(i);
            t.focus = i;
            t.touch();
        },
        .tool_device => |d| {
            t.nodes[i].tool_dev = d;
            t.touch();
        },
    }
    return i;
}

/// A split copies the editor, except singletons (they would only show a placeholder).
fn dupEditor(e: at.Editor) at.Editor {
    return if (isLegacy(e)) .browser else e;
}

fn defaultFloatRect(v: *const View, i: u16) Rect {
    var s: at.Solution = .{};
    solve(v, &s);
    const r = s.rect[i];
    const w = std.math.clamp(r.w, 280, @max(280, v.w * 0.6));
    const h = std.math.clamp(r.h + header_h, 180, @max(180, v.h * 0.6));
    return .{ .x = @round(@min(r.x + 24, v.w - w - 8)), .y = @round(@min(r.y + 24, v.h - h - 8)), .w = w, .h = h };
}

fn redockClosed(v: *View, node: u16) void {
    const t = tree(v);
    const k = t.floatOf(node) orelse return;
    t.dockHome(k) catch t.setDetached(k, false, .{ .x = 40, .y = 60, .w = 360, .h = 260 });
}

/// window.zig: the user closed detached window of area `node` (the OS red button).
pub fn osWindowClosed(v: *View, node: u16) void {
    v.ws.closed.append(v.gpa, node) catch {};
}

/// Detached areas the window should have OS windows for (node, virtual origin, size, title).
pub const Detached = struct { node: u16, name: at.Name, x: f32, w: f32, h: f32, screen: ?[2]f32, title: []const u8 };
pub fn detached(v: *const View, out: []Detached) []Detached {
    const t = tree(v);
    var n: usize = 0;
    for (t.floats[0..t.n_floats], 0..) |f, k| {
        if (!f.detached or n == out.len) continue;
        out[n] = .{ .node = f.node, .name = t.nodes[f.node].name, .x = at.virt_base * @as(f32, @floatFromInt(t.detachedSlot(k) + 1)), .w = f.rect.w, .h = f.rect.h, .screen = f.screen, .title = t.nodes[f.node].editor.label() };
        n += 1;
    }
    return out[0..n];
}

/// window.zig, each frame: the OS window's content size and screen origin.
pub fn setDetachedFrame(v: *View, node: u16, w: f32, h: f32, screen: [2]f32) void {
    const t = tree(v);
    const k = t.floatOf(node) orelse return;
    const f = &t.floats[k];
    if (f.rect.w != w or f.rect.h != h or f.screen == null or f.screen.?[0] != screen[0] or f.screen.?[1] != screen[1]) {
        f.rect.w = w;
        f.rect.h = h;
        f.screen = screen;
    }
}

// ------------------------------------------------------------------ keys

/// Preset keymap: show/hide toggles, view swaps, ⌥0–⌥8 focus. True if the key was used.
pub fn keyDown(v: *View, key: T.Key, mods: T.Mods) bool {
    if (key == .escape and v.ws.menu.open) {
        v.ws.menu.open = false;
        return true;
    }
    // D164 round 2: ⌘⌥⇧Y cycles the Specimen's looks (⌘⌥Y opens the Lab)
    if (mods.cmd and mods.alt and mods.shift and !mods.ctrl and key == .y) {
        @import("lab_ui.zig").setLook(v, 6);
        return true;
    }
    const w = cur(v);
    for (w.keys) |b| {
        if (b.key != key or !wsp.modsEql(b.mods, mods)) continue;
        if (runBinding(v, b)) return true;
    }
    // workspaces: ⌘⌥← / ⌘⌥→ (Blender: Ctrl PageUp/PageDown)
    if (mods.cmd and mods.alt and !mods.shift and (key == .left or key == .right)) {
        const n = v.ws.list.items.len;
        switchTo(v, if (key == .right) (v.ws.active + 1) % n else (v.ws.active + n - 1) % n);
        return true;
    }
    // D160: ⌃⌥1–7: the Live default and the six workflow presets
    if (mods.ctrl and mods.alt and !mods.cmd and !mods.shift) {
        const digits = [_]T.Key{ .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7 };
        for (digits, 0..) |d, n| if (d == key and showWorkflow(v, n)) return true;
    }
    // D191: ⌘⌥⇧W opens the Layout & Look sheet
    if (@import("layout_look_ui.zig").isChord(key, mods)) {
        @import("layout_look_ui.zig").toggle(v);
        return true;
    }
    // D122: ⌘⌥W opens the workspace menu (every workspace and look) at its button; arrows and
    // Return pick. Tab reaches the button too, except where a workspace keeps Tab for itself
    // (Arrange + Session: Live's view swap)
    if (mods.cmd and mods.alt and !mods.shift and !mods.ctrl and key == .w) {
        openWorkspaceMenu(v);
        return true;
    }
    return false;
}

/// The area that switches between the Arrangement and the Session view (Live's main view):
/// it shows one of them and has the other among its alternatives.
pub fn mainSwitchArea(v: *const View) ?u16 {
    const t = tree(v);
    for (t.nodes[0..t.n_nodes], 0..) |*n, k| {
        if (!n.live or n.kind != .area) continue;
        var arr = n.editor == .arrangement;
        var ses = n.editor == .session;
        for (n.alts()) |a| {
            arr = arr or a == .arrangement;
            ses = ses or a == .session;
        }
        if (arr and ses) return @intCast(k);
    }
    return null;
}

/// The editor Live's main view shows now (.arrangement / .session), null without such an area.
pub fn mainView(v: *const View) ?at.Editor {
    const i = mainSwitchArea(v) orelse return null;
    return tree(v).nodes[i].editor;
}

/// Live's view buttons (and Tab): show the Arrangement or the Session in the main area.
/// The keys follow (the panel that now shows takes them). False = no such area.
pub fn showMainView(v: *View, e: at.Editor) bool {
    const i = mainSwitchArea(v) orelse return false;
    if (tree(v).nodes[i].editor != e) _ = apply(v, i, .{ .set_editor = e }) catch return false;
    _ = apply(v, i, .focus) catch {};
    sync(v);
    return true;
}

/// D122: open the top bar's workspace menu under its button (also ⌘⌥W), the shown workspace hot.
pub fn openWorkspaceMenu(v: *View) void {
    const presence = @import("presence_ui.zig");
    presence.openDrop(v, .layouts, @import("settings_menu.zig").layoutArea(v), presence.layoutsRect(v.layout()));
    var eb: [64]Entry = undefined;
    for (entries(v, &eb), 0..) |e, k| if (e.active and k < v.ctx.n) {
        v.ctx.hot = @intCast(k); // the entries are the menu's first items, in order
    };
}

fn runBinding(v: *View, b: wsp.Binding) bool {
    const t = tree(v);
    const target = t.find(b.target.slice());
    const action = b.action.slice();
    switch (b.kind) {
        .show_hide => {
            // Live: ⌘⌥I / ⌘⌥S / ⌘⌥R / ⌘⌥M switch the arrangement header sections (not areas)
            const i = target orelse return @import("live_hdr_ui.zig").toggleAction(v, action);
            t.toggleNode(i);
            sync(v);
            return true;
        },
        .swap => {
            const i = target orelse return false;
            if (i == v.ws.detail) {
                v.bottom = if (v.bottom == .devices) .piano else .devices;
                sync(v);
                return true;
            }
            _ = apply(v, i, .swap) catch return false;
            return true;
        },
        .focus => {
            const i = target orelse return false;
            // focus.<editor>: also switch the area to that editor (⌥1 Session, ⌥2 Arrangement …)
            if (std.mem.startsWith(u8, action, "focus.")) if (at.Editor.parse(action["focus.".len..])) |e| {
                const n = &t.nodes[i];
                for (n.alts()) |a| if (a == e and n.editor != e) {
                    if (i == v.ws.detail) v.bottom = if (e == .clip) .piano else .devices else _ = apply(v, i, .{ .set_editor = e }) catch {};
                };
            };
            _ = apply(v, i, .focus) catch return false;
            return true;
        },
        .mode => {
            if (std.mem.eql(u8, action, "area.maximize")) {
                // the target area (FL: Enter maximises the playlist), else the one under the pointer
                const i = target orelse areaUnderPointer(v) orelse return false;
                _ = apply(v, i, .maximize) catch return false;
                return true;
            }
            // D80: the palette key is rebindable per preset (handled by View.paletteChord);
            // Live's Shift+Space "continue from stop point" moves to its own binding. 3DAW's
            // stop never rewinds, so continuing is the plain play toggle.
            if (std.mem.eql(u8, action, "transport.continue")) {
                v.req(.{ .transport = .toggle_play });
                return true;
            }
            // R20 edit modes (per track, A54) and window configurations
            const edit = @import("edit_ui.zig");
            if (std.mem.startsWith(u8, action, "edit.")) {
                const m = std.meta.stringToEnum(edit.EditMode, action["edit.".len..]) orelse return false;
                edit.setMode(v, null, m);
                return true;
            }
            if (std.mem.startsWith(u8, action, "config.") and action.len >= "config.store.1".len - 2) {
                const n = std.fmt.parseInt(u8, action[std.mem.lastIndexOfScalar(u8, action, '.').? + 1 ..], 10) catch return false;
                if (std.mem.startsWith(u8, action, "config.store.")) edit.storeConfig(v, n) else edit.recallConfig(v, n) catch |e| say(v, "Window configuration {d}: {s}", .{ n, @errorName(e) });
                return true;
            }
            // Live workflow: arr.* / grid.* / track.* / transport.record … (arrsel_ui)
            return @import("arrsel_ui.zig").run(v, action);
        },
        .stack => return false,
    }
}

pub fn areaUnderPointer(v: *const View) ?u16 {
    var s: at.Solution = .{};
    solve(v, &s);
    return tree(v).areaAt(&s, v.pointer[0], v.pointer[1]);
}

// ------------------------------------------------------------------ drawing

fn chromeColor(v: *const View) tk.Rgba {
    return v.tok.line_divider;
}

/// Before the legacy editors: every shown area that is not a legacy host draws here.
pub fn emitAreas(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    var s: at.Solution = .{};
    solve(v, &s);
    const t = tree(v);
    for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
        const i: u16 = @intCast(ii);
        if (!n.live or n.isSplit() or !s.shown[i] or t.floatOf(i) != null) continue;
        if (isLegacy(n.editor) and hosts(v, i)) continue; // the View draws it (with its look)
        const pl = plooks.begin(v, i); // D196: the panel's own look
        defer plooks.end(v, pl);
        if (pl) plooks.ground(v, e, s.rect[i]);
        drawArea(v, e, L, p, &s, i);
    }
}

fn drawArea(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, s: *const at.Solution, i: u16) void {
    const t = tree(v);
    const n = &t.nodes[i];
    const r = content(v, s, i);
    if (r.w <= 0 or r.h <= 0) return;
    if (isLegacy(n.editor)) {
        if (hosts(v, i)) return;
        eds.placeholder(v, e, i, r, n.editor);
        return;
    }
    eds.drawEditor(v, e, L, p, i, r, n.editor, s);
}

/// After the legacy editors: generic dividers, corner hotspots, focus outline, drag previews.
pub fn emitChrome(v: *View, e: *draw.Emitter, L: Layout) void {
    _ = L;
    var s: at.Solution = .{};
    solve(v, &s);
    const t = tree(v);
    const tok = &v.tok;
    const full = Rect{ .w = v.w, .h = v.h };
    // dividers between siblings
    for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
        const pi: u16 = @intCast(ii);
        if (!n.live or !n.isSplit() or !s.shown[pi]) continue;
        if (t.floatOf(pi) != null) continue;
        // a maximised area covers the docked tree: its dividers are not on screen (bars stay)
        if (t.maximized != nil and s.shown[t.maximized] and !inFloat(t, pi)) continue;
        var prev: u16 = nil;
        for (n.kidSlice()) |k| {
            if (!s.shown[k]) continue;
            if (prev != nil) emitDivider(v, e, &s, n.kind == .row, prev, k, full);
            prev = k;
        }
    }
    // corners (areas only; bars are fixed chrome)
    if (t.maximized == nil) for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
        const i: u16 = @intCast(ii);
        if (!n.live or n.kind != .area or !s.shown[i] or t.floatOf(i) != null) continue;
        const r = s.rect[i];
        if (r.w < 3 * corner_sz or r.h < 2 * corner_sz) continue;
        for (0..2) |c| {
            const cr = cornerRect(r, @intCast(c));
            const hot = std.meta.eql(v.hover, vw.Target{ .area_corner = cornerId(i, @intCast(c)) }) or (v.drag == .area_corner and v.drag.area_corner.node == i);
            emitCorner(e, cr, @intCast(c), if (hot) tok.accent else tk.withAlpha(tok.text_dim, 110), full);
            v.node(.{ .area_corner = cornerId(i, @intCast(c)) }, cr, full);
        }
    };
    // keyboard focus (⌥0–⌥8): a hairline round the focused area (Live: "Outline View in Focus")
    if (t.focus != nil and s.shown[t.focus]) outline(e, s.rect[t.focus], tk.withAlpha(tok.accent, 120), full);
    switch (v.ws.preview) {
        .none => {},
        .split => |sp| {
            const r = s.rect[sp.area];
            if (sp.dir == .vertical)
                e.rect(.{ .x = sp.at, .y = r.y, .w = 1, .h = r.h }, tok.accent, 0, r)
            else
                e.rect(.{ .x = r.x, .y = sp.at, .w = r.w, .h = 1 }, tok.accent, 0, r);
        },
        .join => |j| {
            e.rect(s.rect[j.gone], tk.withAlpha(tok.bg_app, 170), 0, full);
            outline(e, s.rect[j.keep], tok.accent, full);
            const g = s.rect[j.gone];
            const label = "Join";
            const lw = e.measure(.sm, label);
            e.text(.sm, label, g.x + (g.w - lw) / 2, g.y + g.h / 2 + 4, tok.text_primary, g);
        },
        .dock => |d| {
            e.rect(d.rect, tk.withAlpha(tok.accent, 60), 0, full);
            outline(e, d.rect, tok.accent, full);
        },
    }
}

/// Node `i` lies in a floating area (not in the docked tree).
fn inFloat(t: *const at.Tree, i: u16) bool {
    var k = i;
    while (k != nil) : (k = t.nodes[k].parent) if (t.floatOf(k) != null) return true;
    return false;
}

fn emitDivider(v: *View, e: *draw.Emitter, s: *const at.Solution, horiz: bool, a: u16, b: u16, full: Rect) void {
    const t = tree(v);
    // the arrangement ↔ bottom-area divider stays the legacy one (sizes per editor, collapse)
    if ((a == v.ws.detail or b == v.ws.detail) and !horiz and (a == v.ws.arr or b == v.ws.arr)) return;
    if (t.nodes[a].kind == .bar or t.nodes[b].kind == .bar) return;
    const ra = s.rect[a];
    const rb = s.rect[b];
    const tok = &v.tok;
    const g = tok.hit_edge;
    const line: Rect = if (horiz) .{ .x = ra.x + ra.w, .y = ra.y, .w = @max(1, rb.x - ra.x - ra.w), .h = ra.h } else .{ .x = ra.x, .y = ra.y + ra.h, .w = ra.w, .h = @max(1, rb.y - ra.y - ra.h) };
    const id = splitId(a, b, horiz);
    const active = std.meta.eql(v.hover, vw.Target{ .area_split = id }) or (v.drag == .area_split and v.drag.area_split.a == a and v.drag.area_split.b == b);
    e.rect(line, if (active) tok.accent else tok.line_divider, 0, full);
    const zone: Rect = if (horiz) .{ .x = line.x + line.w / 2 - g / 2, .y = line.y, .w = g, .h = line.h } else .{ .x = line.x, .y = line.y + line.h / 2 - g / 2, .w = line.w, .h = g };
    v.node(.{ .area_split = id }, zone, full);
}

pub fn splitId(a: u16, b: u16, horiz: bool) u32 {
    return @as(u32, @intFromBool(horiz)) << 31 | @as(u32, a) << 16 | b;
}
pub fn cornerId(i: u16, c: u2) u32 {
    return @as(u32, i) << 2 | c;
}

fn cornerRect(r: Rect, c: u2) Rect {
    return switch (c) {
        0 => .{ .x = r.x, .y = r.y, .w = corner_sz, .h = corner_sz },
        else => .{ .x = r.x + r.w - corner_sz, .y = r.y, .w = corner_sz, .h = corner_sz },
    };
}

fn emitCorner(e: *draw.Emitter, r: Rect, c: u2, col: tk.Rgba, clip: Rect) void {
    // three dots on the diagonal (Blender's corner action zone, our own mark)
    for (0..3) |k| {
        const d: f32 = @floatFromInt(k);
        const x = if (c == 0) r.x + 1.5 + d * 2 else r.x + r.w - 3.5 - d * 2;
        e.rect(.{ .x = x, .y = r.y + 1.5 + (2 - d) * 2, .w = 2, .h = 2 }, col, 1, clip);
    }
}

fn outline(e: *draw.Emitter, r: Rect, c: tk.Rgba, clip: Rect) void {
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, c, 0, clip);
    e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, c, 0, clip);
}

/// Floating and detached areas (after everything in the tree, under menus and ⌘K).
pub fn emitFloats(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    var s: at.Solution = .{};
    solve(v, &s);
    const t = tree(v);
    const tok = &v.tok;
    for (t.floats[0..t.n_floats]) |f| {
        const i = f.node;
        if (!s.shown[i]) continue;
        const r = s.rect[i];
        const n = &t.nodes[i];
        const legacy_host = isLegacy(n.editor) and hosts(v, i);
        const pl = plooks.begin(v, i); // D196: the panel's own look
        defer plooks.end(v, pl);
        // a panel with its own look shows its own colours: glass only when asked for
        const gl: at.Glass = if (pl and n.glass == .auto) .solid else n.glass;
        // shadow + frame (floating only: a detached window is its own frame)
        // D187: a floating area is Clear glass (its editor draws on top); detached = own window
        const glassy = !f.detached and !legacy_host and fglass.panelFor(v, e, r, 4, gl); // D191: per panel
        if (!f.detached and !glassy) e.rect(.{ .x = r.x + 2, .y = r.y + 3, .w = r.w, .h = r.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 90), 2, .{ .w = v.w, .h = v.h });
        if (!legacy_host) {
            if (!glassy and pl) plooks.ground(v, e, r);
            if (!glassy) e.rect(r, tok.surface_panel, 0, r);
            v.node(.{ .area_body = i }, r, r);
            const c = content(v, &s, i);
            if (isLegacy(n.editor)) eds.placeholder(v, e, i, c, n.editor) else eds.drawEditor(v, e, L, p, i, c, n.editor, &s);
        }
        // header strip: title, dock / detach / close
        const hr = Rect{ .x = r.x, .y = r.y, .w = r.w, .h = header_h };
        if (!glassy) e.rect(hr, tok.area_header, 0, hr);
        e.rect(.{ .x = r.x, .y = r.y + header_h - 1, .w = r.w, .h = 1 }, tok.line_divider, 0, hr);
        v.node(.{ .float_header = i }, hr, hr);
        var tb: [64]u8 = undefined;
        const title = std.fmt.bufPrint(&tb, "{s}{s}", .{ n.editor.label(), if (f.detached) "  (window)" else "" }) catch n.editor.label();
        e.text(.xs_medium, title, r.x + 10, r.y + 15, tok.text_secondary, hr);
        const labels = [_][]const u8{ "Dock", if (f.detached) "Float" else "Window", "x" };
        var bx = r.x + r.w - 6;
        var k: usize = labels.len;
        while (k > 0) {
            k -= 1;
            const bw: f32 = if (k == 2) 18 else 46;
            bx -= bw;
            const br = Rect{ .x = bx, .y = r.y + 3, .w = bw, .h = 16 };
            v.button(e, br, labels[k], false, tok.accent, hr);
            v.node(.{ .float_button = @as(u32, i) << 4 | @as(u32, @intCast(k)) }, br, hr);
            bx -= 4;
        }
        fglass.end(e);
        if (!f.detached and !glassy) {
            // D76 Console: a floating area is a framed overlay module with a neon rim
            if (tok.look.skinned()) @import("skin.zig").frame(e, tok, r, .overlay, .{ .color = tok.look.neon(.eq), .fill = false }, .{ .w = v.w, .h = v.h }) else outline(e, r, tok.line_divider, .{ .w = v.w, .h = v.h });
        }
    }
}

/// macOS: the window buttons sit over the transparent title bar at the top-left. When the control
/// bar is there, its left 78 pt are theirs (the transport starts at 84 in every look; a look
/// never changes layout), except in fullscreen, where they only appear with the menu bar.
pub fn lead(v: *const View, top: Rect) f32 {
    if (comptime @import("builtin").os.tag != .macos) return 0;
    if (v.fullscreen) return 0; // the buttons only show with the menu bar, over everything
    if (top.h > 0 and top.y < 20 and top.x < Layout.traffic_inset) return Layout.traffic_inset - top.x;
    return 0;
}

/// The area / workspace menu (an overlay list; Esc or a click outside closes it).
pub fn emitMenu(v: *View, e: *draw.Emitter) void {
    const m = &v.ws.menu;
    if (!m.open) return;
    const tok = &v.tok;
    const full = Rect{ .w = v.w, .h = v.h };
    v.node(.{ .area_menu_item = 0xffff }, full, full); // backdrop
    const r = menuRect(v);
    e.rect(.{ .x = r.x + 2, .y = r.y + 3, .w = r.w, .h = r.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 110), tok.radius_sm, full);
    e.rect(r, tok.surface_raised, tok.radius_sm, full);
    outline(e, r, tok.line_divider, full);
    var y = r.y + 4;
    for (m.items[0..m.n], 0..) |*it, k| {
        if (it.sep) {
            e.rect(.{ .x = r.x + 6, .y = y + 3, .w = r.w - 12, .h = 1 }, tok.line_divider, 0, r);
            y += 7;
        }
        const ir = Rect{ .x = r.x + 2, .y = y, .w = r.w - 4, .h = menu_row };
        if (it.checked) e.rect(.{ .x = ir.x + 6, .y = ir.y + 7, .w = 5, .h = 5 }, tok.accent, 2.5, ir);
        e.text(.xs_medium, it.text(), ir.x + 18, ir.y + 13, tok.text_primary, ir);
        v.node(.{ .area_menu_item = @intCast(k) }, ir, r);
        y += menu_row;
    }
}

const menu_row: f32 = 19;

pub fn menuRect(v: *const View) Rect {
    const m = &v.ws.menu;
    var h: f32 = 8;
    for (m.items[0..m.n]) |it| h += menu_row + (if (it.sep) @as(f32, 7) else 0);
    const w: f32 = 190;
    return .{ .x = @round(@min(m.x, v.w - w - 4)), .y = @round(@max(4, @min(m.y, v.h - h - 4))), .w = w, .h = h };
}

fn addItem(m: *Menu, label: []const u8, op: MenuOp, checked: bool, sep: bool) void {
    if (m.n == m.items.len) return;
    var it = MenuItem{ .op = op, .checked = checked, .sep = sep };
    it.len = @intCast(@min(label.len, it.label.len));
    @memcpy(it.label[0..it.len], label[0..it.len]);
    m.items[m.n] = it;
    m.n += 1;
}

/// Open the area menu for area `i` at (x, y): editors, split, join, maximise, float, detach …
pub fn openMenu(v: *View, i: u16, x: f32, y: f32) void {
    const t = tree(v);
    const m = &v.ws.menu;
    m.* = .{ .open = true, .area = i, .x = x, .y = y };
    const n = &t.nodes[i];
    for (at.Editor.choosable) |ed| {
        if (ed == .control_bar or ed == .status_bar) continue;
        var b: [48]u8 = undefined;
        addItem(m, std.fmt.bufPrint(&b, "{s}", .{ed.label()}) catch "", .{ .editor = ed }, n.editor == ed, false);
    }
    const floating = t.floatOf(i) != null;
    if (!floating and n.kind == .area) {
        addItem(m, "Split left | right", .{ .split = .vertical }, false, true);
        addItem(m, "Split top / bottom", .{ .split = .horizontal }, false, false);
        if (n.parent != nil) {
            const par = &t.nodes[n.parent];
            const at_i = t.indexIn(n.parent, i).?;
            var first = true;
            for ([_]isize{ 1, -1 }) |d| {
                const j: isize = @as(isize, @intCast(at_i)) + d;
                if (j < 0 or j >= par.n_kids) continue;
                const o = par.kids[@intCast(j)];
                if (t.nodes[o].kind != .area) continue;
                var b: [48]u8 = undefined;
                addItem(m, std.fmt.bufPrint(&b, "Join with {s}", .{t.nodes[o].editor.label()}) catch "Join", .{ .join = o }, false, first);
                first = false;
            }
        }
        if (n.n_alt > 1) addItem(m, "Swap view (alt editors)", .swap, false, false);
        addItem(m, if (t.maximized == i) "Restore size" else "Maximise area", .maximize, t.maximized == i, true);
        addItem(m, "Float over the window", .float, false, false);
        addItem(m, "Open in its own window", .detach, false, false);
        addItem(m, "Close area", .close, false, false);
    } else if (floating) {
        addItem(m, "Dock back", .dock_home, false, true);
        addItem(m, if (t.floats[t.floatOf(i).?].detached) "Float over the window" else "Open in its own window", if (t.floats[t.floatOf(i).?].detached) .float else .detach, false, false);
        addItem(m, "Close area", .close, false, false);
    }
    addItem(m, "Save workspace as user preset", .ws_save, false, true);
    addItem(m, "Reset workspace to its preset", .ws_reset, false, false);
    addItem(m, @import("ctx_menu.zig").report_label, .report, false, true); // D157
}

fn runMenu(v: *View, k: usize) void {
    const m = &v.ws.menu;
    m.open = false;
    if (k >= m.n) return;
    const i = m.area;
    const r: anyerror!u16 = switch (m.items[k].op) {
        .editor => |e| apply(v, i, .{ .set_editor = e }),
        .split => |d| apply(v, i, .{ .split = .{ .dir = d } }),
        .join => |o| apply(v, i, .{ .join = o }),
        .maximize => apply(v, i, .maximize),
        .float => if (tree(v).floatOf(i)) |fk| blk: {
            tree(v).setDetached(fk, false, defaultFloatRect(v, i));
            break :blk i;
        } else apply(v, i, .{ .float = null }),
        .detach => apply(v, i, .{ .detach = null }),
        .dock_home => apply(v, i, .dock_home),
        .close => apply(v, i, .close),
        .swap => apply(v, i, .swap),
        .ws_save => blk: {
            _ = saveUser(v, "") catch |e| break :blk e;
            break :blk i;
        },
        .ws_reset => blk: {
            resetActive(v) catch |e| break :blk e;
            break :blk i;
        },
        .report => blk: {
            @import("ctx_menu.zig").reportAt(v, i, .area, null, m.x, m.y);
            break :blk i;
        },
    };
    _ = r catch |e| say(v, "Area: {s}", .{@errorName(e)});
}

pub fn say(v: *View, comptime f: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&v.ws.message, f, args) catch return;
    v.ws.message_len = @intCast(s.len);
}

// ------------------------------------------------------------------ input

/// Pointer down on an area target. True if it was one.
pub fn pointerDown(v: *View, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8, right: bool) bool {
    const t = tree(v);
    switch (target) {
        .area_menu_item => |k| {
            if (k == 0xffff) v.ws.menu.open = false else runMenu(v, k);
        },
        .area_corner => |c| {
            const i: u16 = @intCast(c >> 2);
            if (right) {
                openMenu(v, i, x, y);
                return true;
            }
            if (mods.shift) { // Blender: Shift-drag a corner tears the area off
                const r = Rect{ .x = x - 40, .y = y - 10, .w = 420, .h = 300 };
                _ = apply(v, i, .{ .float = r }) catch |e| {
                    say(v, "Area: {s}", .{@errorName(e)});
                    return true;
                };
                v.drag = .{ .float_move = .{ .node = i, .dx = x - r.x, .dy = y - r.y, .moved = true } };
                return true;
            }
            v.drag = .{ .area_corner = .{ .node = i, .x0 = x, .y0 = y, .moved = false } };
        },
        .area_split => |id| {
            const a: u16 = @intCast((id >> 16) & 0x7fff);
            const b: u16 = @intCast(id & 0xffff);
            const horiz = t.nodes[t.nodes[a].parent].kind == .row;
            if (clicks >= 2) { // double-click: equal halves
                t.nodes[a].ratio = 0;
                t.nodes[a].size = 0;
                if (t.nodes[b].size > 0 or t.nodes[b].ratio > 0) {
                    t.nodes[b].ratio = 0.5;
                    t.nodes[b].size = 0;
                }
                t.touch();
                return true;
            }
            v.drag = .{ .area_split = .{ .a = a, .b = b, .last = if (horiz) x else y, .horiz = horiz } };
        },
        .area_header, .area_body => |i| {
            if (right) {
                openMenu(v, i, x, y);
                return true;
            }
            if (target == .area_header and t.floatOf(i) == null)
                v.drag = .{ .area_tear = .{ .node = i, .x0 = x, .y0 = y } };
            if (target == .area_header or target == .area_body) {
                t.focus = i;
            }
        },
        .area_chip => |i| openMenu(v, i, x, y + 4),
        .area_here => |i| hostHere(v, i),
        .float_header => |i| {
            if (right) {
                openMenu(v, i, x, y);
                return true;
            }
            const k = t.floatOf(i) orelse return true;
            const nk = t.raise(k);
            const f = t.floats[nk];
            var s: at.Solution = .{};
            solve(v, &s);
            const r = s.rect[i];
            v.drag = .{ .float_move = .{ .node = i, .dx = x - r.x, .dy = y - r.y, .moved = false, .detached = f.detached, .x0 = x, .y0 = y } };
        },
        .float_button => |id| {
            const i: u16 = @intCast(id >> 4);
            const k = t.floatOf(i) orelse return true;
            const res: anyerror!u16 = switch (id & 0xf) {
                0 => apply(v, i, .dock_home),
                1 => if (t.floats[k].detached) blk: {
                    t.setDetached(k, false, .{ .x = 60, .y = 80, .w = t.floats[k].rect.w, .h = t.floats[k].rect.h });
                    break :blk i;
                } else apply(v, i, .{ .detach = null }),
                else => apply(v, i, .close),
            };
            _ = res catch |e| say(v, "Area: {s}", .{@errorName(e)});
        },
        .browser_row, .browser_folder, .overview, .info_body, .session_slot, .tool_pick => eds.pointerDown(v, target, x, y, clicks),
        .orb_spec, .orb_act, .orb_pond, .sample_orb => @import("aero_ui.zig").pointerDown(v, target, x, clicks),
        .magic_tool, .magic_map => @import("magic_ui.zig").pointerDown(v, target, x, y, mods),
        .lab => @import("lab_ui.zig").pointerDown(v, target, x, y, mods),
        .station => |c| vw.station.pointerDown(v, c, x, y, clicks),
        else => return false,
    }
    return true;
}

fn firstArea(v: *const View) u16 {
    const t = tree(v);
    for (t.nodes[0..t.n_nodes], 0..) |*n, i| if (n.live and n.kind == .area) return @intCast(i);
    return 0;
}

pub fn pointerDrag(v: *View, x: f32, y: f32) void {
    const t = tree(v);
    switch (v.drag) {
        .area_split => |*d| {
            const horiz = t.nodes[t.nodes[d.a].parent].kind == .row;
            const p = if (horiz) x else y;
            var s: at.Solution = .{};
            solve(v, &s);
            t.resizeDivider(&s, d.a, d.b, p - d.last);
            // what actually moved (clamped)
            var s2: at.Solution = .{};
            solve(v, &s2);
            const ra = s2.rect[d.a];
            d.last = if (horiz) ra.x + ra.w + 0.5 else ra.y + ra.h + 0.5;
        },
        .area_corner => |*d| {
            if (!d.moved and @abs(x - d.x0) + @abs(y - d.y0) < corner_slop) return;
            d.moved = true;
            var s: at.Solution = .{};
            solve(v, &s);
            const r = s.rect[d.node];
            if (r.contains(x, y)) {
                // inside: split along the dominant axis of the motion
                const dir: at.Split = if (@abs(x - d.x0) > @abs(y - d.y0)) .vertical else .horizontal;
                v.ws.preview = .{ .split = .{ .area = d.node, .dir = dir, .at = if (dir == .vertical) x else y } };
            } else if (t.areaAt(&s, x, y)) |o| {
                const par = t.nodes[d.node].parent;
                const ok = o != d.node and par != nil and t.nodes[o].parent == par and t.nodes[o].kind == .area and blk: {
                    const a = t.indexIn(par, d.node).?;
                    const b = t.indexIn(par, o).?;
                    break :blk @max(a, b) - @min(a, b) == 1;
                };
                v.ws.preview = if (ok) .{ .join = .{ .keep = d.node, .gone = o } } else .none;
            } else v.ws.preview = .none;
        },
        .area_tear => |d| {
            var s: at.Solution = .{};
            solve(v, &s);
            const r = s.rect[d.node];
            // dragged out of its area: it floats under the pointer
            const out = !r.contains(x, y) and (@abs(x - d.x0) + @abs(y - d.y0) > 30);
            if (!out) return;
            const fr = Rect{ .x = x - 60, .y = y - 10, .w = std.math.clamp(r.w, 280, 600), .h = std.math.clamp(r.h, 180, 500) };
            _ = apply(v, d.node, .{ .float = fr }) catch |e| {
                say(v, "Area: {s}", .{@errorName(e)});
                v.drag = .none;
                return;
            };
            v.drag = .{ .float_move = .{ .node = d.node, .dx = 60, .dy = 10, .moved = true } };
        },
        .float_move => |*d| {
            const k = t.floatOf(d.node) orelse return;
            const f = &t.floats[k];
            if (!d.moved and @abs(x - d.x0) + @abs(y - d.y0) < 3) return;
            d.moved = true;
            // pointer in main-window coordinates (a detached window maps through the screen)
            const pm = mainPoint(v, d.*, x, y);
            d.px = pm[0];
            d.py = pm[1];
            if (!f.detached) {
                f.rect.x = @round(pm[0] - d.dx);
                f.rect.y = @round(pm[1] - d.dy);
                t.touch();
            }
            v.ws.preview = dockPreview(v, d.node, pm[0], pm[1]);
        },
        else => {},
    }
}

/// Where a drag in area `node`'s window is, in main-window points.
fn mainPoint(v: *const View, d: anytype, x: f32, y: f32) [2]f32 {
    if (!d.detached) return .{ x, y };
    const t = tree(v);
    const k = t.floatOf(d.node) orelse return .{ x, y };
    const f = t.floats[k];
    const ms = v.ws.main_screen orelse return .{ -1e6, -1e6 };
    const scr = f.screen orelse return .{ -1e6, -1e6 };
    const vx = at.virt_base * @as(f32, @floatFromInt(t.detachedSlot(k) + 1));
    return .{ x - vx + scr[0] - ms[0], y + scr[1] - ms[1] };
}

/// Drop target while a float moves: an edge band of a tree area docks to that side.
fn dockPreview(v: *const View, node: u16, x: f32, y: f32) Preview {
    const t = tree(v);
    var s: at.Solution = .{};
    solve(v, &s);
    if (x < 0 or y < 0 or x > v.w or y > v.h) return .none;
    // hit test the tree only (not the moving float)
    const target = blk: {
        const a = t.areaAt(&s, x, y) orelse break :blk null;
        if (a == node or t.floatOf(a) != null) {
            // under the float: look in the tree directly
            var k = t.root;
            while (t.nodes[k].isSplit()) {
                var next: u16 = nil;
                for (t.nodes[k].kidSlice()) |c| if (s.shown[c] and s.rect[c].contains(x, y)) {
                    next = c;
                };
                if (next == nil) break :blk null;
                k = next;
            }
            break :blk k;
        }
        break :blk a;
    } orelse return .none;
    if (t.nodes[target].kind != .area or t.nodes[target].parent == nil) return .none;
    const r = s.rect[target];
    const fx = (x - r.x) / @max(1, r.w);
    const fy = (y - r.y) / @max(1, r.h);
    const side: at.Side = if (fx < dock_band) .left else if (fx > 1 - dock_band) .right else if (fy < dock_band) .top else if (fy > 1 - dock_band) .bottom else return .none;
    const pr: Rect = switch (side) {
        .left => .{ .x = r.x, .y = r.y, .w = r.w * 0.35, .h = r.h },
        .right => .{ .x = r.x + r.w * 0.65, .y = r.y, .w = r.w * 0.35, .h = r.h },
        .top => .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h * 0.35 },
        .bottom => .{ .x = r.x, .y = r.y + r.h * 0.65, .w = r.w, .h = r.h * 0.35 },
        .center => r,
    };
    return .{ .dock = .{ .target = target, .side = side, .rect = pr } };
}

pub fn pointerUp(v: *View, x: f32, y: f32) void {
    const t = tree(v);
    defer v.ws.preview = .none;
    switch (v.drag) {
        .area_corner => |d| {
            if (!d.moved) {
                openMenu(v, d.node, x, y);
                return;
            }
            switch (v.ws.preview) {
                .split => |sp| {
                    var s: at.Solution = .{};
                    solve(v, &s);
                    const r = s.rect[sp.area];
                    const frac = if (sp.dir == .vertical) (r.x + r.w - sp.at) / @max(1, r.w) else (r.y + r.h - sp.at) / @max(1, r.h);
                    _ = apply(v, sp.area, .{ .split = .{ .dir = sp.dir, .frac = frac } }) catch |e| say(v, "Area: {s}", .{@errorName(e)});
                },
                .join => |j| _ = apply(v, j.keep, .{ .join = j.gone }) catch |e| say(v, "Area: {s}", .{@errorName(e)}),
                else => {},
            }
        },
        .float_move => |d| {
            const k = t.floatOf(d.node) orelse return;
            switch (v.ws.preview) {
                .dock => |dk| _ = apply(v, d.node, .{ .dock = .{ .target = dk.target, .side = dk.side } }) catch |e| say(v, "Area: {s}", .{@errorName(e)}),
                else => {
                    const f = &t.floats[k];
                    // a float dragged off the window becomes its own window there (D68)
                    if (!f.detached and d.moved and (d.px < -20 or d.py < -20 or d.px > v.w + 20 or d.py > v.h + 20)) {
                        const ms = v.ws.main_screen orelse .{ 0, 0 };
                        t.setDetached(k, true, .{ .w = f.rect.w, .h = @max(120, f.rect.h - header_h) });
                        t.floats[k].screen = .{ ms[0] + d.px - d.dx, ms[1] + d.py - d.dy };
                    } else if (f.detached and d.moved and d.px >= 0 and d.py >= 0 and d.px <= v.w and d.py <= v.h) {
                        // dragged back over the main window but not onto an edge: float there
                        t.setDetached(k, false, .{ .x = d.px - d.dx, .y = d.py - d.dy, .w = f.rect.w, .h = f.rect.h + header_h });
                    }
                },
            }
            sync(v);
        },
        else => {},
    }
}

/// ⌘ + wheel over a 3DAW editor = that area's zoom (D27 per-area zoom; timeline editors keep
/// their time zoom). Plain wheel scrolls lists. True if used.
pub fn scrolled(v: *View, x: f32, y: f32, dy: f32, mods: T.Mods) bool {
    var s: at.Solution = .{};
    solve(v, &s);
    const t = tree(v);
    const i = t.areaAt(&s, x, y) orelse return false;
    const n = &t.nodes[i];
    if (isLegacy(n.editor) and hosts(v, i)) return false;
    if (mods.cmd) {
        n.zoom = std.math.clamp(n.zoom * @exp(-dy * 0.01), 0.75, 2);
        t.touch();
        return true;
    }
    return eds.scrolled(v, i, n.editor, dy);
}

// ------------------------------------------------------------------ ⌘K

/// View-local ⌘K actions (areas, workspaces): keys at and above `pal_base`.
pub const pal_base: u64 = 0x7a00_0000_0000;

const PalAct = struct { title: []const u8, detail: []const u8, key: u64 };

fn palActions(out: []PalAct, buf: *[4096]u8) []PalAct {
    var n: usize = 0;
    var used: usize = 0;
    const put = struct {
        fn f(o: []PalAct, nn: *usize, b: *[4096]u8, u: *usize, title: []const u8, detail: []const u8, key: u64) void {
            if (nn.* == o.len or u.* + title.len > b.len) return;
            @memcpy(b[u.*..][0..title.len], title);
            o[nn.*] = .{ .title = b[u.*..][0..title.len], .detail = detail, .key = key };
            u.* += title.len;
            nn.* += 1;
        }
    }.f;
    put(out, &n, buf, &used, "Area: split left | right", "corner drag · area menu", pal_base + 1);
    put(out, &n, buf, &used, "Area: split top / bottom", "corner drag · area menu", pal_base + 2);
    put(out, &n, buf, &used, "Area: join with next", "corner drag onto a neighbour", pal_base + 3);
    put(out, &n, buf, &used, "Area: maximise / restore", "Cmd+Shift+M", pal_base + 4);
    put(out, &n, buf, &used, "Area: float over the window", "Shift-drag a corner", pal_base + 5);
    put(out, &n, buf, &used, "Area: open in its own window", "drag a float off the window", pal_base + 6);
    put(out, &n, buf, &used, "Area: dock back", "drag a float onto an area edge", pal_base + 7);
    put(out, &n, buf, &used, "Area: close", "", pal_base + 8);
    for (at.Editor.choosable, 0..) |e, k| {
        var tb: [48]u8 = undefined;
        const s = std.fmt.bufPrint(&tb, "Area: show {s}", .{e.label()}) catch continue;
        put(out, &n, buf, &used, s, "in the area under the pointer", pal_base + 0x100 + k);
    }
    return out[0..n];
}

const ws_aka = "workspaces layouts presets tabs";

/// D122: "rename workspace <new name>" in ⇧Space renames the active workspace (the workspace
/// menu's Rename… opens the palette on this text).
pub const rename_prefix = "rename workspace ";

fn renameArg(q: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, q, " \t");
    if (t.len < rename_prefix.len - 1 or !std.ascii.startsWithIgnoreCase(t, rename_prefix[0 .. rename_prefix.len - 1])) return null;
    return std.mem.trim(u8, t[rename_prefix.len - 1 ..], " \t");
}

/// How well `q` finds `title` (null = not at all): every word of the query must be in the title,
/// or in `aka` (other words for the kind of row: "theme" for a look), or (fuzzy, D122) have its
/// letters in order in `name` with the first at a word start, so "arr ses", "edmx", "clsc" and
/// "pat play" all find their rows.
pub fn fuzzy(title: []const u8, name: []const u8, aka: []const u8, q: []const u8) ?f32 {
    var it = std.mem.tokenizeAny(u8, q, " \t");
    var sc: f32 = 0;
    var words: f32 = 0;
    while (it.next()) |w| {
        words += 1;
        if (std.ascii.indexOfIgnoreCase(title, w) != null) {
            sc += 1;
            continue;
        }
        if (std.ascii.indexOfIgnoreCase(aka, w) != null) {
            sc += 0.7;
            continue;
        }
        if (!subseq(name, w)) return null;
        sc += 0.5;
    }
    if (words == 0) return 0.1;
    return 0.3 + 0.4 * sc / words;
}

fn subseq(name: []const u8, w: []const u8) bool {
    var start: usize = 0;
    while (start < name.len) : (start += 1) {
        if (start > 0 and std.ascii.isAlphanumeric(name[start - 1])) continue; // a word start
        if (std.ascii.toLower(name[start]) != std.ascii.toLower(w[0])) continue;
        var j: usize = 1;
        for (name[start + 1 ..]) |c| {
            if (j == w.len) break;
            if (std.ascii.toLower(c) == std.ascii.toLower(w[j])) j += 1;
        }
        if (j == w.len) return true;
    }
    return false;
}

/// Add matching area/workspace actions to the ⌘K list (scopes All and Actions).
pub fn paletteItems(v: *View, q: []const u8, scope: T.PaletteScope, sink: *const T.PaletteSink) void {
    if (scope != .all and scope != .actions) return;
    var buf: [64]PalAct = undefined;
    var sb: [4096]u8 = undefined;
    for (palActions(&buf, &sb)) |a| {
        if (!matches(a.title, q)) continue;
        sink.add(.{ .section = .action, .key = a.key, .title = a.title, .detail = a.detail, .score = if (q.len == 0) 0.1 else 0.6 });
    }
    // D122: "Workspace: <name>" for every workspace, "Look: <name>" for every look
    var tb: [96]u8 = undefined;
    const w = cur(v);
    if (renameArg(q)) |name| {
        if (name.len == 0) {
            sink.add(.{ .section = .action, .key = pal_base + 12, .title = std.fmt.bufPrint(&tb, "Workspace: rename \u{201c}{s}\u{201d} to …", .{w.label.slice()}) catch "Workspace: rename", .detail = "type the new name", .score = 0.9 });
        } else {
            sink.add(.{ .section = .action, .key = pal_base + 11, .title = std.fmt.bufPrint(&tb, "Workspace: rename \u{201c}{s}\u{201d} to \u{201c}{s}\u{201d}", .{ w.label.slice(), name }) catch "Workspace: rename", .detail = if (w.user) "Return renames it" else "a built-in one stays; yours is the renamed copy", .score = 0.95 });
        }
        return;
    }
    { // D191: the visual sheet
        const ll = @import("layout_look_ui.zig");
        if (fuzzy(ll.pal_title, "Layout & Look", ll.pal_aka, q)) |sc| sink.add(.{ .section = .action, .key = pal_base + 15, .title = ll.pal_title, .detail = ll.pal_detail, .score = if (q.len == 0) 0.1 else sc });
    }
    const ws_rows = [_]struct { title: []const u8, detail: []const u8, key: u64, when: bool }{
        .{ .title = "Workspace: save as a new workspace", .detail = "the layout becomes yours, in the workspace menu", .key = pal_base + 9, .when = true },
        .{ .title = "Workspace: reset to its preset", .detail = "", .key = pal_base + 10, .when = true },
        .{ .title = "Workspace: rename …", .detail = "type: rename workspace <name>", .key = pal_base + 12, .when = true },
        .{ .title = "Workspace: delete this one (yours)", .detail = "its file is kept as .deleted", .key = pal_base + 13, .when = w.user },
        .{ .title = "Workspace: reset all to the default setup", .detail = "Arrange + Session, Classic look", .key = pal_base + 14, .when = true },
    };
    for (ws_rows) |r| if (r.when) {
        if (fuzzy(r.title, r.title["Workspace: ".len..], ws_aka, q)) |sc| sink.add(.{ .section = .action, .key = r.key, .title = r.title, .detail = r.detail, .score = sc * 0.8 });
    };
    var eb: [64]Entry = undefined;
    for (entries(v, &eb), 0..) |e, k| {
        const title = std.fmt.bufPrint(&tb, "Workspace: {s}", .{e.label}) catch continue;
        const sc = fuzzy(title, e.label, ws_aka, q) orelse continue;
        const detail = if (e.active) "current workspace" else if (e.user) "yours" else if (e.id.len > 0 and std.mem.eql(u8, e.id, wsp.live_default_id)) "the default (Live)" else "built in";
        sink.add(.{ .section = .action, .key = pal_base + 0x200 + k, .title = title, .detail = detail, .score = sc });
    }
    if (q.len == 0) return; // looks: typed only (never clutters the opening list)
    const sm = @import("settings_menu.zig");
    const cl = sm.currentLook(v);
    for (sm.themes, 0..) |t, k| {
        const title = std.fmt.bufPrint(&tb, "Look: {s}", .{t.label}) catch continue;
        // "theme" still finds them (the rows were "Theme: …" before D122)
        const sc = fuzzy(title, t.label, "themes looks skins colours appearance", q) orelse continue;
        sink.add(.{ .section = .action, .key = pal_base + 0x400 + k, .title = title, .detail = if (cl != null and cl.? == k) "current look" else "switch the whole UI (colours, shapes, data styles)", .score = sc });
    }
}

fn matches(title: []const u8, q: []const u8) bool {
    if (q.len == 0) return true;
    var it = std.mem.tokenizeScalar(u8, q, ' ');
    while (it.next()) |w| if (std.ascii.indexOfIgnoreCase(title, w) == null) return false;
    return true;
}

/// ⌘K ran one of our keys. Acts on the area under the pointer (else the focused one).
pub fn paletteRun(v: *View, key: u64) void {
    const k = key - pal_base;
    const i = areaUnderPointer(v) orelse (if (tree(v).focus != nil) tree(v).focus else firstArea(v));
    const t = tree(v);
    const r: anyerror!u16 = switch (k) {
        1 => apply(v, i, .{ .split = .{ .dir = .vertical } }),
        2 => apply(v, i, .{ .split = .{ .dir = .horizontal } }),
        3 => blk: {
            const par = t.nodes[i].parent;
            if (par == nil) break :blk error.NotJoinable;
            const j = t.indexIn(par, i).?;
            const o = if (j + 1 < t.nodes[par].n_kids) t.nodes[par].kids[j + 1] else if (j > 0) t.nodes[par].kids[j - 1] else break :blk error.NotJoinable;
            break :blk apply(v, i, .{ .join = o });
        },
        4 => apply(v, i, .maximize),
        5 => apply(v, i, .{ .float = null }),
        6 => apply(v, i, .{ .detach = null }),
        7 => blk: {
            if (t.n_floats == 0) break :blk error.NotFloating;
            break :blk apply(v, if (t.floatOf(i) != null) i else t.floats[t.n_floats - 1].node, .dock_home);
        },
        8 => apply(v, i, .close),
        9 => blk: {
            _ = saveUser(v, "") catch |e| break :blk e;
            break :blk i;
        },
        10 => blk: {
            resetActive(v) catch |e| break :blk e;
            break :blk i;
        },
        11 => blk: {
            var nb: [64]u8 = undefined;
            const name = renameArg(v.pal.query()) orelse break :blk i;
            const nm = nb[0..@min(name.len, nb.len)];
            @memcpy(nm, name[0..nm.len]);
            _ = renameActive(v, nm) catch |e| break :blk e;
            say(v, "Workspace: {s}", .{cur(v).label.slice()});
            break :blk i;
        },
        12 => { // the hint row: open the palette again on "rename workspace "
            @import("palette.zig").openWith(v, rename_prefix);
            return;
        },
        13 => blk: {
            deleteActive(v) catch |e| break :blk e;
            break :blk i;
        },
        14 => blk: {
            resetAll(v);
            break :blk i;
        },
        15 => {
            @import("layout_look_ui.zig").open(v, null); // D191
            return;
        },
        0x100...0x1ff => if (k - 0x100 < at.Editor.choosable.len) apply(v, i, .{ .set_editor = at.Editor.choosable[@intCast(k - 0x100)] }) else i,
        0x200...0x3ff => blk: {
            var eb: [64]Entry = undefined;
            const es = entries(v, &eb);
            if (k - 0x200 < es.len) activate(v, es[@intCast(k - 0x200)]);
            break :blk i;
        },
        0x400...0x4ff => blk: {
            const sm = @import("settings_menu.zig");
            if (k - 0x400 < sm.themes.len) v.req(.{ .set_look = .{ .id = sm.themes[@intCast(k - 0x400)].id } });
            break :blk i;
        },
        else => i,
    };
    _ = r catch |e| say(v, "Area: {s}", .{@errorName(e)});
}

// ------------------------------------------------------------------ MCP

pub const Call = struct {
    op: []const u8,
    area: []const u8 = "",
    other: []const u8 = "",
    editor: []const u8 = "",
    dir: []const u8 = "",
    side: []const u8 = "",
    frac: f32 = 0.5,
    size: f32 = 0,
    zoom: f32 = 0,
    visible: ?bool = null,
    rect: ?[4]f32 = null,
    name: []const u8 = "",
    device: u64 = 0,
};

fn areaArg(v: *const View, s: []const u8) ?u16 {
    const t = tree(v);
    const name = if (std.mem.startsWith(u8, s, "area.")) s["area.".len..] else s;
    if (t.find(name)) |i| return i;
    // an editor name: the first area showing it
    if (at.Editor.parse(name)) |e| {
        var sol: at.Solution = .{};
        solve(v, &sol);
        return t.findEditor(&sol, e);
    }
    return null;
}

/// `area_*` / `workspace_*` MCP tools. Writes one JSON value.
pub fn mcp(v: *View, c: Call, w: *std.Io.Writer) !void {
    const op = c.op;
    if (std.mem.startsWith(u8, op, "magic_")) { // D108 3MAGIC tools
        var s: std.json.Stringify = .{ .writer = w };
        const r = c.rect orelse [4]f32{ 0, 0, 0, 0 };
        // z / z2 ride in `device` as (z + 1) | (z2 + 1) << 16, 0 = unset
        const zz: i32 = @intCast(c.device & 0xffff);
        const zz2: i32 = @intCast((c.device >> 16) & 0xffff);
        return @import("magic_ui.zig").mcp(v, op, .{ .name = c.name, .x = @intFromFloat(r[0]), .y = @intFromFloat(r[1]), .x2 = @intFromFloat(r[2]), .y2 = @intFromFloat(r[3]), .n = c.size, .z = zz - 1, .z2 = zz2 - 1 }, &s);
    }
    if (std.mem.eql(u8, op, "workspace_list")) return writeWorkspaces(v, w);
    if (std.mem.eql(u8, op, "workspace_switch")) {
        const k = try openPreset(v, c.name);
        return w.print("{{\"ok\":true,\"active\":\"{s}\",\"index\":{d}}}", .{ cur(v).id.slice(), k });
    }
    if (std.mem.eql(u8, op, "workspace_save")) {
        const id = try saveUser(v, c.name);
        return w.print("{{\"ok\":true,\"id\":\"{s}\"}}", .{id});
    }
    if (std.mem.eql(u8, op, "workspace_reset")) {
        try resetActive(v);
        return w.print("{{\"ok\":true,\"active\":\"{s}\"}}", .{cur(v).id.slice()});
    }
    if (std.mem.eql(u8, op, "area_list")) return writeAreas(v, w);
    if (std.mem.eql(u8, op, "glass")) { // D187 setting
        if (!std.mem.eql(u8, c.name, "on") and !std.mem.eql(u8, c.name, "off")) return error.BadMode;
        vw.ctx_menu.setGlass(v, std.mem.eql(u8, c.name, "on"));
        return w.print("{{\"ok\":true,\"glass\":\"{s}\"}}", .{if (v.glass_off) "off" else "on"});
    }
    if (std.mem.eql(u8, op, "layout_look")) return @import("layout_look_ui.zig").mcp(v, c.name, c.dir, w); // D191
    if (std.mem.eql(u8, op, "menu_style")) { // D81 setting
        const st = std.meta.stringToEnum(vw.ctx_menu.Style, c.name) orelse return error.BadStyle;
        vw.ctx_menu.setStyle(v, st);
        return w.print("{{\"ok\":true,\"style\":\"{s}\"}}", .{@tagName(st)});
    }
    if (std.mem.eql(u8, op, "app_palette")) return plooks.mcp(v, c.name, c.dir, c.other, w); // D196
    const i = areaArg(v, c.area) orelse return error.NotFound;
    const t = tree(v);
    if (std.mem.eql(u8, op, "panel_look")) { // D196: "app" / "look" = same as the app / the look's own
        const lk: ?[]const u8 = if (c.name.len == 0) null else if (std.mem.eql(u8, c.name, "app")) "" else c.name;
        const pal: ?[]const u8 = if (c.dir.len == 0) null else if (std.mem.eql(u8, c.dir, "look")) "" else c.dir;
        const n = &t.nodes[i];
        const l1 = lk orelse n.look.slice();
        const p1 = pal orelse n.palette.slice();
        if (l1.len + p1.len > 0 and v.plook.loader != null and plooks.tokens(v, if (l1.len > 0) l1 else v.tok.look.id.slice(), p1) == null) return error.ThemeNotFound;
        plooks.mark(v);
        plooks.set(v, i, lk, pal);
        return w.print("{{\"ok\":true,\"area\":\"{s}\",\"look\":\"{s}\",\"palette\":\"{s}\"}}", .{ n.name.slice(), n.look.slice(), n.palette.slice() });
    }
    var res: u16 = i;
    if (std.mem.eql(u8, op, "area_split")) {
        const dir: at.Split = if (std.mem.eql(u8, c.dir, "horizontal") or std.mem.eql(u8, c.dir, "h")) .horizontal else .vertical;
        res = try apply(v, i, .{ .split = .{ .dir = dir, .frac = if (c.frac > 0) c.frac else 0.5, .editor = if (c.editor.len > 0) at.Editor.parse(c.editor) orelse return error.BadEditor else null, .new_first = std.mem.eql(u8, c.side, "left") or std.mem.eql(u8, c.side, "top") } });
    } else if (std.mem.eql(u8, op, "area_join")) {
        const o = areaArg(v, c.other) orelse return error.NotFound;
        res = try apply(v, i, .{ .join = o });
    } else if (std.mem.eql(u8, op, "area_set")) {
        if (c.editor.len > 0) res = try apply(v, i, .{ .set_editor = at.Editor.parse(c.editor) orelse return error.BadEditor });
        if (c.visible) |on| res = try apply(v, i, .{ .show = on });
        if (c.size > 0) res = try apply(v, i, .{ .size = c.size });
        if (c.zoom > 0) res = try apply(v, i, .{ .zoom = c.zoom });
        if (c.device > 0) res = try apply(v, i, .{ .tool_device = c.device });
        if (std.mem.eql(u8, c.name, "focus")) res = try apply(v, i, .focus);
        if (std.mem.eql(u8, c.name, "maximize")) res = try apply(v, i, .maximize);
        if (std.mem.eql(u8, c.name, "swap")) res = try apply(v, i, .swap);
        if (std.mem.eql(u8, c.name, "toggle")) res = try apply(v, i, .toggle);
    } else if (std.mem.eql(u8, op, "area_float")) {
        const r: ?Rect = if (c.rect) |q| .{ .x = q[0], .y = q[1], .w = q[2], .h = q[3] } else null;
        const mode = if (c.name.len > 0) c.name else "float";
        if (std.mem.eql(u8, mode, "float")) {
            if (t.floatOf(i)) |k| t.setDetached(k, false, r orelse defaultFloatRect(v, i)) else res = try apply(v, i, .{ .float = r });
        } else if (std.mem.eql(u8, mode, "detach")) {
            res = try apply(v, i, .{ .detach = r });
        } else if (std.mem.eql(u8, mode, "dock")) {
            if (c.other.len == 0) {
                res = try apply(v, i, .dock_home);
            } else {
                const o = areaArg(v, c.other) orelse return error.NotFound;
                const side = std.meta.stringToEnum(at.Side, if (c.side.len > 0) c.side else "right") orelse return error.BadSide;
                res = try apply(v, i, .{ .dock = .{ .target = o, .side = side, .frac = if (c.frac > 0 and c.frac < 1) c.frac else 0.35 } });
            }
        } else return error.BadMode;
    } else if (std.mem.eql(u8, op, "area_close")) {
        res = try apply(v, i, .close);
    } else return error.UnknownOp;
    try w.print("{{\"ok\":true,\"area\":\"area.{s}\",\"areas\":", .{t.nodes[res].name.slice()});
    try writeAreas(v, w);
    try w.writeAll("}");
}

fn writeWorkspaces(v: *const View, w: *std.Io.Writer) !void {
    try w.print("{{\"active\":\"{s}\",\"tabs\":[", .{cur(v).id.slice()});
    for (v.ws.list.items, 0..) |ws, k| {
        if (k > 0) try w.writeAll(",");
        try w.writeAll("{\"id\":");
        try View.jsonStrPub(w, ws.id.slice());
        try w.writeAll(",\"label\":");
        try View.jsonStrPub(w, ws.label.slice());
        try w.print(",\"user\":{}}}", .{ws.user});
    }
    try w.writeAll("],\"presets\":[");
    for (v.ws.library.items, 0..) |r, k| {
        if (k > 0) try w.writeAll(",");
        try w.writeAll("{\"id\":");
        try View.jsonStrPub(w, r.id);
        try w.writeAll(",\"label\":");
        try View.jsonStrPub(w, r.label);
        try w.writeAll(",\"path\":");
        try View.jsonStrPub(w, r.path);
        try w.print(",\"user\":{}}}", .{r.user});
    }
    try w.writeAll("]}");
}

/// The tree as JSON (ids, kinds, editors, rects), for `area_list` and tool results.
pub fn writeAreas(v: *const View, w: *std.Io.Writer) !void {
    var s: at.Solution = .{};
    solve(v, &s);
    const t = tree(v);
    try w.print("{{\"workspace\":\"{s}\",\"root\":", .{cur(v).id.slice()});
    try writeNode(v, w, &s, t.root);
    try w.writeAll(",\"floating\":[");
    for (t.floats[0..t.n_floats], 0..) |f, k| {
        if (k > 0) try w.writeAll(",");
        try w.print("{{\"detached\":{},\"area\":", .{f.detached});
        try writeNode(v, w, &s, f.node);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

fn writeNode(v: *const View, w: *std.Io.Writer, s: *const at.Solution, i: u16) !void {
    const t = tree(v);
    const n = &t.nodes[i];
    const r = s.rect[i];
    try w.print("{{\"id\":\"area.{s}\",\"kind\":\"{s}\",\"shown\":{},\"rect\":[{d:.0},{d:.0},{d:.0},{d:.0}]", .{ n.name.slice(), @tagName(n.kind), s.shown[i], r.x, r.y, r.w, r.h });
    if (n.isSplit()) {
        try w.writeAll(",\"children\":[");
        for (n.kidSlice(), 0..) |k, j| {
            if (j > 0) try w.writeAll(",");
            try writeNode(v, w, s, k);
        }
        try w.writeAll("]}");
        return;
    }
    try w.print(",\"editor\":\"{s}\",\"zoom\":{d:.2},\"focused\":{},\"maximized\":{},\"look\":\"{s}\",\"palette\":\"{s}\"}}", .{ @tagName(n.editor), n.zoom, t.focus == i, t.maximized == i, n.look.slice(), n.palette.slice() });
}

/// UI-tree nodes (`ui_get_tree`): `workspace.tabs.*`, `area.<name>` per area with role, editor,
/// bounds and actions; dividers `area.<a>.divider` and corners `area.<name>.corner.{0,1}`.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout) !void {
    var s: at.Solution = .{};
    solve(v, &s);
    const t = tree(v);
    const put = View.put;
    const F = std.fmt.bufPrint;
    var idb: [96]u8 = undefined;
    var pb: [96]u8 = undefined;
    var vb: [256]u8 = undefined;
    var xb: [160]u8 = undefined;
    _ = L;
    // D122: the workspace menu (the top bar's grid button, `transport.layouts`) holds every
    // workspace; `workspace.tab.<id>` are its entries (shown while that menu is open)
    try put(w, first, filter, .{ .id = "workspace", .parent = "app", .role = "menu", .name = "Workspaces", .rect = .{}, .visible = false, .value = try F(&vb, "{{\"active\":\"{s}\",\"label\":\"{s}\"}}", .{ cur(v).id.slice(), cur(v).label.slice() }) });
    var eb: [64]Entry = undefined;
    for (entries(v, &eb)) |e| {
        try put(w, first, filter, .{ .id = try F(&idb, "workspace.tab.{s}", .{e.id}), .parent = "workspace", .role = "menuitemradio", .name = e.label, .rect = .{}, .visible = false, .extra = try F(&xb, ",\"selected\":{},\"user\":{},\"open\":{}", .{ e.active, e.user, e.open != null }), .actions = "[]" });
    }
    for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
        const i: u16 = @intCast(ii);
        if (!n.live) continue;
        const id = try F(&idb, "area.{s}", .{n.name.slice()});
        const par = if (n.parent != nil) try F(&pb, "area.{s}", .{t.nodes[n.parent].name.slice()}) else "app";
        const fk = t.floatOf(i);
        const role = if (n.isSplit()) "split" else if (n.kind == .bar) "toolbar" else "area";
        const val = if (n.isSplit())
            try F(&vb, "{{\"kind\":\"{s}\",\"size\":{d:.0},\"ratio\":{d:.3}}}", .{ @tagName(n.kind), n.size, n.ratio })
        else
            try F(&vb, "{{\"editor\":\"{s}\",\"alt_editors\":{d},\"size\":{d:.0},\"ratio\":{d:.3},\"zoom\":{d:.2},\"floating\":{},\"detached\":{},\"hosts\":{}}}", .{ @tagName(n.editor), n.n_alt, n.size, n.ratio, n.zoom, fk != null, fk != null and t.floats[fk.?].detached, hosts(v, i) });
        try put(w, first, filter, .{
            .id = id,
            .parent = par,
            .role = role,
            .name = if (n.isSplit()) n.name.slice() else n.editor.label(),
            .rect = s.rect[i],
            .visible = s.shown[i],
            .extra = try F(&xb, ",\"focused\":{},\"maximized\":{},\"collapsed\":{}", .{ t.focus == i, t.maximized == i, n.collapsed }),
            .value = val,
            .actions = if (n.kind == .area) "[\"split\",\"join\",\"set_editor\",\"float\",\"detach\",\"close\",\"maximize\"]" else "[]",
        });
        if (n.kind == .area and s.shown[i] and fk == null and t.maximized == nil) for (0..2) |c| {
            var cb: [96]u8 = undefined;
            try put(w, first, filter, .{ .id = try F(&cb, "{s}.corner.{d}", .{ id, c }), .parent = id, .role = "handle", .name = "Split / join corner", .rect = cornerRect(s.rect[i], @intCast(c)), .visible = true, .actions = "[\"drag\",\"click\"]" });
        };
        if (fk) |k| {
            var hb: [96]u8 = undefined;
            const r = s.rect[i];
            try put(w, first, filter, .{ .id = try F(&hb, "{s}.float_header", .{id}), .parent = id, .role = "titlebar", .name = "Floating area header", .rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = header_h }, .visible = s.shown[i], .extra = try F(&xb, ",\"detached\":{}", .{t.floats[k].detached}), .actions = "[\"drag\"]" });
        }
        if (n.isSplit() and s.shown[i]) {
            var prev: u16 = nil;
            for (n.kidSlice()) |kk| {
                if (!s.shown[kk]) continue;
                if (prev != nil and t.nodes[prev].kind != .bar and t.nodes[kk].kind != .bar and !((prev == v.ws.detail or kk == v.ws.detail) and n.kind == .column and (prev == v.ws.arr or kk == v.ws.arr))) {
                    var db: [128]u8 = undefined;
                    const ra = s.rect[prev];
                    const zone: Rect = if (n.kind == .row) .{ .x = ra.x + ra.w - 2, .y = ra.y, .w = 5, .h = ra.h } else .{ .x = ra.x, .y = ra.y + ra.h - 2, .w = ra.w, .h = 5 };
                    try put(w, first, filter, .{ .id = try F(&db, "area.{s}.divider.{s}", .{ t.nodes[prev].name.slice(), t.nodes[kk].name.slice() }), .parent = id, .role = "separator", .name = "Area divider", .rect = zone, .visible = true, .actions = "[\"drag\",\"double_click\"]" });
                }
                prev = kk;
            }
        }
        if (!n.isSplit() and s.shown[i]) try eds.writeTree(v, w, first, filter, i, content(v, &s, i), n.editor);
    }
    if (v.ws.menu.open) {
        const m = &v.ws.menu;
        const r = menuRect(v);
        try put(w, first, filter, .{ .id = "area_menu", .parent = "app", .role = "menu", .name = "Area menu", .rect = r, .visible = true });
        var y = r.y + 4;
        for (m.items[0..m.n], 0..) |*it, k| {
            if (it.sep) y += 7;
            var mb: [64]u8 = undefined;
            try put(w, first, filter, .{ .id = try F(&mb, "area_menu.item.{d}", .{k}), .parent = "area_menu", .role = "menuitem", .name = it.text(), .rect = .{ .x = r.x + 2, .y = y, .w = r.w - 4, .h = menu_row }, .visible = true, .extra = try F(&xb, ",\"checked\":{}", .{it.checked}), .actions = "[\"click\"]" });
            y += menu_row;
        }
    }
}

/// Map a ui-tree id of ours to the target to click (ids are found through `writeTree` rects by
/// the app; this is only for the hovered-state lookup).
pub fn treeId(v: *const View, t: vw.Target, buf: []u8) []const u8 {
    const tr = tree(v);
    const F = std.fmt.bufPrint;
    return switch (t) {
        .area_corner => |c| F(buf, "area.{s}.corner.{d}", .{ tr.nodes[c >> 2].name.slice(), c & 3 }) catch "",
        .area_split => |id| F(buf, "area.{s}.divider.{s}", .{ tr.nodes[(id >> 16) & 0x7fff].name.slice(), tr.nodes[id & 0xffff].name.slice() }) catch "",
        .float_header => |i| F(buf, "area.{s}.float_header", .{tr.nodes[i].name.slice()}) catch "",
        .area_menu_item => |k| F(buf, "area_menu.item.{d}", .{k}) catch "",
        else => "",
    };
}
