//! D27/D68 areas in the view (docs/workspaces/README.md): workspace tabs, the area tree of the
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

pub const Ref = struct { id: []const u8, label: []const u8, path: []const u8, user: bool };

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
    ws_switch: u8,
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
    /// Areas hosting the legacy editors in the active tree.
    detail: u16 = nil,
    arr: u16 = nil,
    bar: u16 = nil,
    last_bottom: vw.Bottom = .devices,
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
    if (src.view) |vs| applySizes(&w.sizes, vs);
    return w;
}

fn applySizes(s: *Sizes, vs: wsp.ViewSizes) void {
    if (vs.header_w > 0) s.header_w = vs.header_w;
    if (vs.bottom_devices > 0) s.bottom_h[0] = vs.bottom_devices;
    if (vs.bottom_piano > 0) s.bottom_h[1] = vs.bottom_piano;
    s.bottom_collapsed = vs.bottom_collapsed;
    if (vs.ppq > 0) s.ppq = vs.ppq;
    if (vs.piano_ppq > 0) s.pr_ppq = vs.piano_ppq;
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
    L.tabs_w = if (top.h > 0 and !statusInBar(v, s)) tabsWidthIn(v, L) + 8 else 0;
    if (top.h > 0) L.tabs_x = tabsRect(v, L).x; // D77: the look toggle goes left of the tabs
    L.theme_toggle = top.h > 0 and tabsMode(v, L) != .no_toggle;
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

// ------------------------------------------------------------------ workspace tabs

pub fn switchTo(v: *View, k: usize) void {
    if (k >= v.ws.list.items.len or k == v.ws.active) return;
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
            st.library.append(v.gpa, .{ .id = ws.id, .label = ws.label, .path = path, .user = user }) catch {};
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
        };
        list[k] = try wsp.fromTree(a, &w.tree, &w.base, sz);
    }
    try wsp.write(out, wsp.Prefs{ .active = cur(v).id.slice(), .workspaces = list, .menu_style = @tagName(v.ctx.pref) });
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
    if (std.meta.stringToEnum(vw.ctx_menu.Style, prefs.menu_style)) |st| {
        v.ctx.pref = st;
        v.ctx.style = st;
    }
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
    v.fitSizes(); // saved in another window size (polish pass)
    sync(v);
    return true;
}

/// App start: preset folders, then the saved tabs from prefs (else the shipped presets open as
/// tabs, the 3DAW Default first). `prefs_dir` null = nothing is read or written (tests, CI).
pub fn startup(v: *View, presets_dir: ?[]const u8, prefs_dir: ?[]const u8) void {
    var ub: [1024]u8 = undefined;
    const user: ?[]const u8 = if (prefs_dir) |d| std.fmt.bufPrint(&ub, "{s}/workspaces", .{d}) catch null else null;
    setDirs(v, presets_dir, user);
    @import("live_browser_ui.zig").loadPrefs(v, prefs_dir); // D117 collections, Places, columns
    if (prefs_dir) |d| {
        v.ws.prefs_path = std.fmt.allocPrint(v.gpa, "{s}/workspaces.zon", .{d}) catch null;
        if (v.ws.prefs_path) |pp| {
            var arena = std.heap.ArenaAllocator.init(v.gpa);
            defer arena.deinit();
            if (readFileZ(arena.allocator(), pp)) |src| {
                if (readPrefs(v, src)) {
                    v.ws.saved_key = prefsKey(v);
                    return;
                }
                std.log.warn("ui: {s} did not parse; starting from the presets", .{pp});
            } else |_| {}
        }
    }
    openShipped(v);
    v.ws.saved_key = prefsKey(v);
}

/// Write the prefs file when something changed (at most once a second unless `force`).
pub fn autosave(v: *View, force: bool) void {
    @import("live_browser_ui.zig").autosave(v, force);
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
    const w = cur(v);
    for (w.keys) |b| {
        if (b.key != key or !wsp.modsEql(b.mods, mods)) continue;
        if (runBinding(v, b)) return true;
    }
    // workspace tabs: ⌘⌥← / ⌘⌥→ (Blender: Ctrl PageUp/PageDown)
    if (mods.cmd and mods.alt and !mods.shift and (key == .left or key == .right)) {
        const n = v.ws.list.items.len;
        switchTo(v, if (key == .right) (v.ws.active + 1) % n else (v.ws.active + n - 1) % n);
        return true;
    }
    return false;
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
        // shadow + frame (floating only: a detached window is its own frame)
        if (!f.detached) e.rect(.{ .x = r.x + 2, .y = r.y + 3, .w = r.w, .h = r.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 90), 2, .{ .w = v.w, .h = v.h });
        if (!legacy_host) {
            e.rect(r, tok.surface_panel, 0, r);
            v.node(.{ .area_body = i }, r, r);
            const c = content(v, &s, i);
            if (isLegacy(n.editor)) eds.placeholder(v, e, i, c, n.editor) else eds.drawEditor(v, e, L, p, i, c, n.editor, &s);
        }
        // header strip: title, dock / detach / close
        const hr = Rect{ .x = r.x, .y = r.y, .w = r.w, .h = header_h };
        e.rect(hr, tok.area_header, 0, hr);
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
        if (!f.detached) {
            // D76 Console: a floating area is a framed overlay module with a neon rim
            if (tok.look.skinned()) @import("skin.zig").frame(e, tok, r, .overlay, .{ .color = tok.look.neon(.eq), .fill = false }, .{ .w = v.w, .h = v.h }) else outline(e, r, tok.line_divider, .{ .w = v.w, .h = v.h });
        }
    }
}

/// Workspace tabs in the control bar (Blender: tabs on top), left of Share/Join.
pub fn tabsRect(v: *const View, L: Layout) Rect {
    const pl = plan(v, tabsRoom(v, L.top));
    const w = planWidth(&pl);
    return .{ .x = tabsRight(v, L.top) - w, .y = L.top.y + @round((L.top.h - 20) / 2), .w = w, .h = 20 };
}

fn tabsRight(v: *const View, top: Rect) f32 {
    // while shared, the Chat button and extra avatars sit between the tabs and Share
    return top.x + top.w - 392 - 12 - 70 + 40 - @import("collab_ui.zig").topReserve(v);
}

/// How the control bar holds the workspace tabs and the D77 look toggle when room runs out
/// (polish pass; below ~1300 pt the tabs used to slide over the position and tempo fields):
/// full labels → every tab shrunk (labels cut with "…") → the active tab plus the others that
/// still fit, the rest behind a "+N" chip that opens the workspace menu (fl-pt) → also the
/// look toggle gives way (it stays in ⌘K and MCP, D77).
pub const TabsMode = enum { full, shrink, overflow, no_toggle };
const tab_min: f32 = 56;
pub const more_w: f32 = 30;
/// The "+" (save as user preset) button and its gap.
const add_w: f32 = 20;
const max_tabs = 32;

pub const Plan = struct {
    mode: TabsMode = .full,
    /// Width per tab (index = tab), 0 = behind the "+N" chip.
    w: [max_tabs]f32 = @splat(0),
    n: usize = 0,
    hidden: usize = 0,
    /// The "+" save button shows (the last stage drops it: the "+N" menu has the same item).
    add: bool = true,
};

/// Room between the transport cluster and the tabs' right edge (look toggle + tabs + chips).
fn tabsRoom(v: *const View, top: Rect) f32 {
    return tabsRight(v, top) - (top.x + vw.transportEnd(top.w) + 8); // right of AUTO (view.transportRects)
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

fn tabNatural(v: *const View, label: []const u8) f32 {
    return @round(v.emitter(&.{}).measure(.xs_medium, label)) + 16;
}

pub fn plan(v: *const View, room: f32) Plan {
    var p: Plan = .{ .n = @min(v.ws.list.items.len, max_tabs) };
    if (p.n == 0) return p;
    const n: f32 = @floatFromInt(p.n);
    const tog = vw.theme_toggle_w + 6;
    var nat: [max_tabs]f32 = undefined;
    var sum: f32 = 0;
    for (0..p.n) |k| {
        nat[k] = tabNatural(v, v.ws.list.items[k].label.slice());
        sum += nat[k];
    }
    if (sum + 2 * n + add_w + tog <= room) {
        p.mode = .full;
        for (0..p.n) |k| p.w[k] = nat[k];
        return p;
    }
    if (n * (tab_min + 2) + add_w + tog <= room) {
        p.mode = .shrink;
        const avail = room - tog - add_w - 2 * n;
        for (0..p.n) |k| p.w[k] = @max(tab_min, @floor(nat[k] * avail / sum));
        // tabs held at tab_min can push the total past `avail` (then the strip ran left over
        // AUTO); take the excess back from the tabs still above the minimum
        var guard: usize = 0;
        while (guard < 8) : (guard += 1) {
            var tot: f32 = 0;
            var flex: f32 = 0;
            for (0..p.n) |k| {
                tot += p.w[k];
                if (p.w[k] > tab_min) flex += p.w[k] - tab_min;
            }
            const over = tot - avail;
            if (over <= 0 or flex <= 0) break;
            for (0..p.n) |k| if (p.w[k] > tab_min) {
                p.w[k] = @max(tab_min, @floor(p.w[k] - over * (p.w[k] - tab_min) / flex) - 1);
            };
        }
        return p;
    }
    // overflow: the active tab first, then the others in order while they fit
    p.mode = .overflow;
    var budget = room - tog - add_w - (more_w + 2);
    if (budget < tab_min + 2) {
        p.mode = .no_toggle;
        p.add = false;
        budget += tog + add_w;
    }
    const act = @min(v.ws.active, p.n - 1);
    p.w[act] = std.math.clamp(budget - 2, 36, nat[act]);
    var used = p.w[act] + 2;
    for (0..p.n) |k| {
        if (k == act) continue;
        const wk = @min(nat[k], @max(tab_min, budget - used - 2));
        if (p.hidden == 0 and wk >= tab_min and used + wk + 2 <= budget) {
            p.w[k] = wk;
            used += wk + 2;
        } else p.hidden += 1;
    }
    return p;
}

fn planWidth(p: *const Plan) f32 {
    var w: f32 = 0;
    for (p.w[0..p.n]) |x| if (x > 0) {
        w += x + 2;
    };
    if (p.hidden > 0) w += more_w + 2;
    return w + (if (p.add) add_w else 0);
}

pub fn tabsMode(v: *const View, L: Layout) TabsMode {
    return plan(v, tabsRoom(v, L.top)).mode;
}

/// Which tabs show in a control bar as wide as the window (`out[k]`); returns how many sit
/// behind the "+N" chip.
pub fn shownTabs(v: *const View, out: []bool) usize {
    const p = plan(v, tabsRoom(v, .{ .w = v.w }));
    for (out, 0..) |*o, k| o.* = k < p.n and p.w[k] > 0;
    return p.hidden;
}

/// Width of the tab strip in this layout.
pub fn tabsWidthIn(v: *const View, L: Layout) f32 {
    const p = plan(v, tabsRoom(v, L.top));
    return planWidth(&p);
}

/// The workspace menu (the "+N" chip): every open tab, then save/reset.
pub fn openWsMenu(v: *View, x: f32, y: f32) void {
    const m = &v.ws.menu;
    m.* = .{ .open = true, .area = firstArea(v), .x = x, .y = y };
    for (v.ws.list.items, 0..) |w, k| addItem(m, w.label.slice(), .{ .ws_switch = @intCast(k) }, k == v.ws.active, false);
    addItem(m, "Save workspace as user preset", .ws_save, false, true);
    addItem(m, "Reset workspace to its preset", .ws_reset, false, false);
}

pub fn emitTabs(v: *View, e: *draw.Emitter, L: Layout) void {
    if (L.top.h <= 0) return;
    const tok = &v.tok;
    const r = tabsRect(v, L);
    var x = r.x;
    const pl = plan(v, tabsRoom(v, L.top));
    const hidden = pl.hidden;
    for (v.ws.list.items, 0..) |w, k| {
        const tw = if (k < pl.n) pl.w[k] else 0;
        if (tw <= 0) continue;
        const tr = Rect{ .x = x, .y = r.y, .w = tw, .h = r.h };
        const on = k == v.ws.active;
        if (tok.look.skinned()) { // D76 Console: workspace tabs as notch tabs, active one lit
            const prim = @import("prim.zig");
            const c = tok.look.neon(.eq);
            var st = tok.look.shapeOf(.header).style();
            if (st.corner[1] == .chamfer) st.size = .{ 0, 8, 0, 0 };
            if (on) prim.shape(e, tr, c, st, tr) else {
                prim.shape(e, tr, tok.look.device_body, st, tr);
                st.stroke = 1;
                prim.shape(e, tr, tk.withAlpha(c, 110), st, tr);
            }
            vw.textFit(e, .xs_medium, w.label.slice(), tr.x + 8, tr.y + 14, if (on) @import("skin.zig").onColor(c) else tok.text_secondary, tr.w - 12, tr);
        } else {
            e.rect(tr, if (on) tok.surface_hover else tok.surface_inset, tok.radius_sm, tr);
            if (on) e.rect(.{ .x = tr.x + 4, .y = tr.y + tr.h - 2, .w = tr.w - 8, .h = 2 }, tok.accent, 0, tr);
            vw.textFit(e, .xs_medium, w.label.slice(), tr.x + 8, tr.y + 14, if (on) tok.text_primary else tok.text_secondary, tr.w - 12, tr);
        }
        v.node(.{ .ws_tab = @intCast(k) }, tr, tr);
        x += tw + 2;
    }
    if (hidden > 0) {
        const mr = Rect{ .x = x, .y = r.y, .w = more_w, .h = r.h };
        var mb: [8]u8 = undefined;
        v.button(e, mr, std.fmt.bufPrint(&mb, "+{d}", .{hidden}) catch "+", false, tok.accent, mr);
        v.node(.ws_more, mr, mr);
        x += more_w + 2;
    }
    if (pl.add) {
        const ar = Rect{ .x = x, .y = r.y, .w = 18, .h = r.h };
        v.button(e, ar, "+", false, tok.accent, ar);
        v.node(.ws_add, ar, ar);
    }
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
        .ws_switch => |tab| blk: {
            switchTo(v, tab);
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
        .ws_tab => |k| {
            if (right or clicks >= 2) {
                switchTo(v, k);
                openMenu(v, firstArea(v), x, y + 12);
                return true;
            }
            switchTo(v, k);
        },
        .ws_more => openWsMenu(v, x - 120, y + 14),
        .ws_add => {
            _ = saveUser(v, "") catch |e| say(v, "Workspace: {s}", .{@errorName(e)});
        },
        .browser_row, .browser_folder, .overview, .info_body, .session_slot, .tool_pick => eds.pointerDown(v, target, x, y, clicks),
        .orb_spec, .orb_act, .orb_pond, .sample_orb => @import("aero_ui.zig").pointerDown(v, target, x, clicks),
        .magic_tool, .magic_map => @import("magic_ui.zig").pointerDown(v, target, x, y, mods),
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

fn palActions(v: *const View, out: []PalAct, buf: *[4096]u8) []PalAct {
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
    put(out, &n, buf, &used, "Workspace: save as user preset", "", pal_base + 9);
    put(out, &n, buf, &used, "Workspace: reset to preset", "", pal_base + 10);
    for (at.Editor.choosable, 0..) |e, k| {
        var tb: [48]u8 = undefined;
        const s = std.fmt.bufPrint(&tb, "Area: show {s}", .{e.label()}) catch continue;
        put(out, &n, buf, &used, s, "in the area under the pointer", pal_base + 0x100 + k);
    }
    for (v.ws.library.items, 0..) |r, k| {
        var tb: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&tb, "Workspace: {s}", .{r.label}) catch continue;
        put(out, &n, buf, &used, s, if (r.user) "user preset" else "preset", pal_base + 0x200 + k);
    }
    for (v.ws.list.items, 0..) |w, k| {
        var tb: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&tb, "Workspace: {s}", .{w.label.slice()}) catch continue;
        var dup = false;
        for (out[0..n]) |o| if (std.mem.eql(u8, o.title, s)) {
            dup = true;
        };
        if (!dup) put(out, &n, buf, &used, s, "open tab", pal_base + 0x300 + k);
    }
    return out[0..n];
}

/// Add matching area/workspace actions to the ⌘K list (scopes All and Actions).
pub fn paletteItems(v: *View, q: []const u8, scope: T.PaletteScope, sink: *const T.PaletteSink) void {
    if (scope != .all and scope != .actions) return;
    var buf: [64]PalAct = undefined;
    var sb: [4096]u8 = undefined;
    for (palActions(v, &buf, &sb)) |a| {
        if (!matches(a.title, q)) continue;
        sink.add(.{ .section = .action, .key = a.key, .title = a.title, .detail = a.detail, .score = if (q.len == 0) 0.1 else 0.6 });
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
        0x100...0x1ff => if (k - 0x100 < at.Editor.choosable.len) apply(v, i, .{ .set_editor = at.Editor.choosable[@intCast(k - 0x100)] }) else i,
        0x200...0x2ff => blk: {
            if (k - 0x200 >= v.ws.library.items.len) break :blk i;
            _ = openPreset(v, v.ws.library.items[@intCast(k - 0x200)].id) catch |e| break :blk e;
            break :blk i;
        },
        0x300...0x3ff => blk: {
            switchTo(v, @intCast(k - 0x300));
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
    if (std.mem.eql(u8, op, "menu_style")) { // D81 setting
        const st = std.meta.stringToEnum(vw.ctx_menu.Style, c.name) orelse return error.BadStyle;
        vw.ctx_menu.setStyle(v, st);
        return w.print("{{\"ok\":true,\"style\":\"{s}\"}}", .{@tagName(st)});
    }
    const i = areaArg(v, c.area) orelse return error.NotFound;
    const t = tree(v);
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
    try w.print(",\"editor\":\"{s}\",\"zoom\":{d:.2},\"focused\":{},\"maximized\":{}}}", .{ @tagName(n.editor), n.zoom, t.focus == i, t.maximized == i });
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
    try put(w, first, filter, .{ .id = "workspace", .parent = "app", .role = "tablist", .name = "Workspaces", .rect = if (L.top.h > 0) tabsRect(v, L) else .{}, .visible = L.top.h > 0, .value = try F(&vb, "{{\"active\":\"{s}\",\"label\":\"{s}\"}}", .{ cur(v).id.slice(), cur(v).label.slice() }) });
    var x = tabsRect(v, L).x;
    const pl = plan(v, tabsRoom(v, L.top));
    const hidden = pl.hidden;
    for (v.ws.list.items, 0..) |ws, k| {
        const tw = if (k < pl.n) pl.w[k] else 0; // 0 = behind the "+N" chip
        const vis = tw > 0;
        try put(w, first, filter, .{ .id = try F(&idb, "workspace.tab.{s}", .{ws.id.slice()}), .parent = "workspace", .role = "tab", .name = ws.label.slice(), .rect = if (vis) .{ .x = x, .y = tabsRect(v, L).y, .w = tw, .h = 20 } else .{}, .visible = L.top.h > 0 and vis, .extra = try F(&xb, ",\"selected\":{},\"user\":{}", .{ k == v.ws.active, ws.user }), .actions = "[\"click\"]" });
        if (vis) x += tw + 2;
    }
    if (hidden > 0) {
        try put(w, first, filter, .{ .id = "workspace.more", .parent = "workspace", .role = "button", .name = "More workspaces", .rect = .{ .x = x, .y = tabsRect(v, L).y, .w = more_w, .h = 20 }, .visible = L.top.h > 0, .value = try F(&vb, "{{\"hidden\":{d}}}", .{hidden}), .actions = "[\"click\"]" });
        x += more_w + 2;
    }
    try put(w, first, filter, .{ .id = "workspace.add", .parent = "workspace", .role = "button", .name = "Save workspace as user preset", .rect = .{ .x = x, .y = tabsRect(v, L).y, .w = 18, .h = 20 }, .visible = L.top.h > 0 and pl.add, .actions = "[\"click\"]" });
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
        .ws_tab => |k| if (k < v.ws.list.items.len) F(buf, "workspace.tab.{s}", .{v.ws.list.items[k].id.slice()}) catch "" else "",
        .ws_add => "workspace.add",
        .ws_more => "workspace.more",
        .area_menu_item => |k| F(buf, "area_menu.item.{d}", .{k}) catch "",
        else => "",
    };
}
