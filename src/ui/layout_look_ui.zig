//! D191 Layout & Look: one visual sheet for choosing a layout (workflow preset), a look and how
//! each panel is set up, instead of lists of settings. Opened from the Layouts menu (under the workspaces),
//! ⇧Space "Layout & Look…" and ⌘⌥⇧W (⌘⌥W stays the plain workspace menu). Nothing in the default
//! Live view changes: the sheet only exists while it is open.
//!
//! Three parts, each a picture to click:
//!   * Layouts: a card per workspace with a thumbnail of its panels (the open ones solved at a
//!     1440 × 900 reference window), plus "Save as mine" (your own preset).
//!   * Looks: a card per look drawn in that look's own colours (`swatches`, checked against the
//!     theme files by a test), the app-wide glass and menu style, and the Specimen panel's looks
//!     (D186).
//!   * Panels: a map of the current workspace. Click a panel to set it up (its view, size, docked /
//!     floating / own window, its glass, and its own look where it has looks); drag a panel onto
//!     another to swap their views; split or remove it.
//! Changes apply at once (and undo like the menus they replace); Esc or Done closes the sheet.
//!
//! `Variant` keeps the three Phase 1 sketches (docs/showcase/layout-look/): `tabs` (one part at a
//! time, the built default), `sheet` (all three stacked) and `map` (the panel map first). Only
//! MCP `ui_layout_look` picks another variant, for comparing them.
const std = @import("std");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const lk = @import("look.zig");
const prim = @import("prim.zig");
const theme = @import("theme.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const wsp = @import("workspace.zig");
const fglass = @import("float_glass.zig");
const wg = @import("layout/widgets.zig");
const sm = @import("settings_menu.zig");
const cm = @import("ctx_menu.zig");
const plooks = @import("panel_looks.zig");
const sp = @import("style_packs.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const nil = at.nil;

pub const Tab = enum(u8) { layouts, looks, panels, customize };
pub const Variant = enum(u8) { tabs, sheet, map };

pub const Category = enum(u8) {
    all,
    studio,
    retro,
    hardware,
    light,
    cyber,
    atmospheric,
    minimal,

    pub fn label(c: Category) []const u8 {
        return switch (c) {
            .all => "All",
            .studio => "Studio",
            .retro => "Retro OS",
            .hardware => "Hardware",
            .light => "Light",
            .cyber => "Cyber",
            .atmospheric => "Atmospheric",
            .minimal => "Minimal",
        };
    }
};

pub fn categoryOf(id: []const u8) Category {
    if (std.mem.eql(u8, id, "win311") or std.mem.eql(u8, id, "winxp-luna") or
        std.mem.eql(u8, id, "macos9-platinum") or std.mem.eql(u8, id, "nextstep") or
        std.mem.eql(u8, id, "crt-amber") or std.mem.eql(u8, id, "pocket-lcd") or
        std.mem.eql(u8, id, "synthwave") or std.mem.eql(u8, id, "arcade") or
        std.mem.eql(u8, id, "win95-classic") or std.mem.eql(u8, id, "osx-aqua") or
        std.mem.eql(u8, id, "vista-aero") or std.mem.eql(u8, id, "dos-turbo") or
        std.mem.eql(u8, id, "amiga-wb") or std.mem.eql(u8, id, "beos-r5")) return .retro;
    if (std.mem.eql(u8, id, "console") or std.mem.eql(u8, id, "field") or
        std.mem.eql(u8, id, "op-tactile") or std.mem.eql(u8, id, "analog-console") or
        std.mem.eql(u8, id, "3die-specimen") or std.mem.eql(u8, id, "mpc-tactile") or
        std.mem.eql(u8, id, "elektron-oled") or std.mem.eql(u8, id, "tr-808-909") or
        std.mem.eql(u8, id, "eurorack-patch")) return .hardware;
    if (std.mem.eql(u8, id, "studio-light") or std.mem.eql(u8, id, "3die-paper") or
        std.mem.eql(u8, id, "soft-console-light") or std.mem.eql(u8, id, "warm-paper") or
        std.mem.eql(u8, id, "swiss-grid") or std.mem.eql(u8, id, "solarized-sand") or
        std.mem.eql(u8, id, "matcha-paper")) return .light;
    if (std.mem.eql(u8, id, "terminal") or std.mem.eql(u8, id, "3die") or
        std.mem.eql(u8, id, "3die-amber") or std.mem.eql(u8, id, "3die-phosphor") or
        std.mem.eql(u8, id, "vantage") or std.mem.eql(u8, id, "acid-cyber")) return .cyber;
    if (std.mem.eql(u8, id, "alien-studio") or std.mem.eql(u8, id, "alien-studio-abyss") or
        std.mem.eql(u8, id, "alien-studio-daylight") or std.mem.eql(u8, id, "nocturne") or
        std.mem.eql(u8, id, "liquid-obsidian") or std.mem.eql(u8, id, "rose-pine") or
        std.mem.eql(u8, id, "vapor-dreamglass") or std.mem.eql(u8, id, "helix-cryo")) return .atmospheric;
    if (std.mem.eql(u8, id, "minimal") or std.mem.eql(u8, id, "3die-mono") or
        std.mem.eql(u8, id, "brutalist-mono")) return .minimal;
    return .studio;
}

pub const DragCtl = enum(u8) { none, zen_pad, slider };

pub const State = struct {
    tab: Tab = .layouts,
    variant: Variant = .tabs,
    /// D204: active category filter in the Looks gallery.
    cat: Category = .all,
    /// R36: active Style Pack category filter (0 = All, 1 = OS Era, 2 = Hardware, 3 = Mood).
    pack_cat: u8 = 0,
    /// D204: scroll offset in the Looks gallery on compact viewports.
    looks_scroll: f32 = 0,
    /// D204: Zen color pad target (0 = Ambient Tint, 1 = Accent) & picked HSL coords.
    zen_target: u8 = 0,
    zen_hue: f32 = 215,
    zen_lit: f32 = 0.52,
    /// D204: active interactive drag inside Customize (2D color pad or slider).
    drag_ctl: DragCtl = .none,
    drag_slider: u8 = 0,
    drag_rect: Rect = .{},
    /// Keyboard cursor inside the focused part (card / panel index), null = none yet.
    cursor: ?u16 = null,
    /// Cards per row in the focused part (from the last frame), for ↑ / ↓.
    cols: u16 = 1,
    /// The panel being set up (area node), nil = the arrangement's.
    sel: u16 = nil,
    /// The view chooser shows every view (else the common ones).
    more_views: bool = false,
    /// A panel pressed in the map: dragged onto another it swaps their views.
    drag: u16 = nil,
    drag_from: [2]f32 = .{ 0, 0 },
    /// The Panels part shows the panel's colours (else its look) to pick from.
    colours: bool = false,
    /// A layout card is hovered: the workspace that was on (it comes back when the pointer leaves).
    ws_from: ?usize = null,
    /// The card just clicked or undone: it previews again only after the pointer left it.
    hold: ?u32 = null,
    /// Where the pointer was when the part opened: a card appearing under it is not a wish yet.
    still: ?[2]f32 = null,
};

/// What a click does (`Target.ll` = op << 16 | value).
pub const Op = enum(u8) {
    tab,
    ws,
    ws_save,
    ws_rename,
    ws_reset,
    default_setup,
    look,
    cat,
    pack,
    pack_cat,
    pack_pairings,
    glass_app,
    menus,
    lab_look,
    panel,
    view,
    more,
    place,
    glass,
    size,
    split,
    remove,
    panel_look,
    panel_pal,
    seg,
    pal,
    undo,
    redo,
    own_new,
    own_pick,
    own_save,
    own_cancel,
    own_delete,
    // D204 Zen Browser + Blender Preferences Style Studio ops
    zen_target,
    zen_pad,
    zen_dot,
    zen_slider,
    style_btn,
    style_corner,
    style_frame,
    style_brackets,
    style_screws,
    style_knob,
    style_bar,
    style_meter,
    style_tab,
    style_handle,
    style_viz,
    style_mono,
    style_num,
    style_case,
    style_reset,
    style_save_pal,
    done,
};

pub fn code(op: Op, val: u16) u32 {
    return @as(u32, @intFromEnum(op)) << 16 | val;
}
fn opOf(c: u32) Op {
    return @enumFromInt(@min(c >> 16, @intFromEnum(Op.done)));
}
fn valOf(c: u32) u16 {
    return @truncate(c);
}

/// Views offered first (a beginner's choice); "More views" shows every choosable one.
pub const common_views = [_]at.Editor{ .arrangement, .session, .mixer, .browser, .device_chain, .clip, .overview, .history };

/// The Specimen's looks (D186), `lab_ui.setLook` numbers.
pub const lab_looks = [_][]const u8{ "Classic", "Observatory", "Greenhouse", "Athanor" };

// ------------------------------------------------------------------ open / close / keys

pub fn shown(v: *const View) bool {
    return v.dialog == .layout_look;
}

pub fn open(v: *View, tab: ?Tab) void {
    @import("palette.zig").close(v);
    v.ctx.open = false;
    v.ll.tab = tab orelse v.ll.tab;
    v.ll.cursor = null;
    v.ll.drag = nil;
    if (v.ll.sel == nil or !validArea(v, v.ll.sel)) v.ll.sel = defaultPanel(v);
    v.ll.still = v.pointer;
    v.dialog = .layout_look;
}

pub fn close(v: *View) void {
    endPreview(v);
    v.plook.draft = null;
    if (v.dialog == .layout_look) v.dialog = .none;
    v.ll.drag = nil;
}

pub fn toggle(v: *View) void {
    if (shown(v)) close(v) else open(v, null);
}

/// ⌘⌥⇧W, anywhere (also closes the sheet).
pub fn isChord(k: T.Key, m: T.Mods) bool {
    return k == .w and m.cmd and m.alt and m.shift and !m.ctrl;
}

fn validArea(v: *const View, i: u16) bool {
    const t = av.tree(v);
    return i < t.n_nodes and t.nodes[i].live and t.isArea(i);
}

fn defaultPanel(v: *const View) u16 {
    if (v.ws.arr != nil and validArea(v, v.ws.arr)) return v.ws.arr;
    var b: [at.max_nodes]u16 = undefined;
    const ps = panels(v, &b);
    return if (ps.len > 0) ps[0] else nil;
}

/// The areas the map shows (tree order, floats included, detached windows too).
pub fn panels(v: *const View, out: []u16) []u16 {
    const t = av.tree(v);
    var s: at.Solution = .{};
    av.solve(v, &s);
    var n: usize = 0;
    for (t.nodes[0..t.n_nodes], 0..) |*nd, i| {
        if (n == out.len) break;
        if (!nd.live or !t.isArea(@intCast(i))) continue;
        if (!s.shown[i] or s.rect[i].w < 1 or s.rect[i].h < 1) continue;
        out[n] = @intCast(i);
        n += 1;
    }
    return out[0..n];
}

fn count(v: *const View, tab: Tab) usize {
    return switch (tab) {
        .layouts => blk: {
            var eb: [64]av.Entry = undefined;
            break :blk av.entries(v, &eb).len + 1; // + "Save as mine"
        },
        .looks => sm.themes.len,
        .panels => blk: {
            var b: [at.max_nodes]u16 = undefined;
            break :blk panels(v, &b).len;
        },
        .customize => 0,
    };
}

pub fn key(v: *View, k: T.Key, m: T.Mods) void {
    const st = &v.ll;
    v.focus_visible = true;
    if (isChord(k, m) or k == .escape) return close(v);
    if (k == .z and m.cmd) return run(v, code(if (m.shift) .redo else .undo, 0));
    const n = count(v, st.tab);
    switch (k) {
        .tab => {
            const d: u8 = if (m.shift) 3 else 1;
            st.tab = @enumFromInt((@intFromEnum(st.tab) + d) % 4);
            st.cursor = null;
        },
        .left, .right, .up, .down => {
            if (n == 0) return;
            const c: i32 = if (st.cursor) |x| x else if (st.tab == .panels) blk: {
                var b: [at.max_nodes]u16 = undefined;
                for (panels(v, &b), 0..) |p, j| if (p == st.sel) break :blk @intCast(j);
                break :blk 0;
            } else curIndex(v, st.tab);
            const step: i32 = switch (k) {
                .left => -1,
                .right => 1,
                .up => -@as(i32, @max(1, st.cols)),
                else => @max(1, st.cols),
            };
            const nx: u16 = @intCast(std.math.clamp(c + step, 0, @as(i32, @intCast(n)) - 1));
            st.cursor = nx;
            if (st.tab == .panels) {
                var b: [at.max_nodes]u16 = undefined;
                const ps = panels(v, &b);
                if (nx < ps.len) st.sel = ps[nx];
            }
        },
        .enter, .space => if (st.cursor) |c| switch (st.tab) {
            .layouts => run(v, code(if (c + 1 == n) .ws_save else .ws, c)),
            .looks => run(v, code(.look, c)),
            .panels, .customize => {},
        },
        .digit1 => setTab(st, .layouts),
        .digit2 => setTab(st, .looks),
        .digit3 => setTab(st, .panels),
        .digit4 => setTab(st, .customize),
        // the selected panel, by key (shown under the map)
        .v => if (st.tab == .panels) cycleView(v),
        .f => if (st.tab == .panels) run(v, code(.place, if (placeOf(v, st.sel) == 0) 1 else 0)),
        .g => if (st.tab == .panels) if (validArea(v, st.sel)) run(v, code(.glass, (@as(u16, @intFromEnum(av.tree(v).nodes[st.sel].glass)) + 1) % 3)),
        .s => if (st.tab == .panels) if (validArea(v, st.sel)) run(v, code(.size, @intCast((sizeIndex(av.tree(v).nodes[st.sel].zoom) + 1) % cm.densities.len))),
        else => {},
    }
}

fn setTab(st: *State, t: Tab) void {
    st.tab = t;
    st.cursor = null;
}

fn curIndex(v: *const View, tab: Tab) i32 {
    switch (tab) {
        .layouts => {
            var eb: [64]av.Entry = undefined;
            for (av.entries(v, &eb), 0..) |e, k| if (e.active) return @intCast(k);
        },
        .looks => if (sm.currentLook(v)) |k| return @intCast(k),
        .panels, .customize => {},
    }
    return 0;
}

fn cycleView(v: *View) void {
    const st = &v.ll;
    if (!validArea(v, st.sel)) return;
    const cur = av.tree(v).nodes[st.sel].editor;
    var k: usize = 0;
    for (common_views, 0..) |e, j| if (e == cur) {
        k = j + 1;
    };
    run(v, code(.view, @intFromEnum(common_views[k % common_views.len])));
}

/// 0 docked, 1 floating, 2 its own window.
fn placeOf(v: *const View, i: u16) u8 {
    if (!validArea(v, i)) return 0;
    const t = av.tree(v);
    const f = t.floatOf(i) orelse return 0;
    return if (t.floats[f].detached) 2 else 1;
}

fn sizeIndex(zoom: f32) usize {
    var best: usize = 1;
    var d: f32 = 9;
    for (cm.densities, 0..) |x, k| if (@abs(x.zoom - zoom) < d) {
        d = @abs(x.zoom - zoom);
        best = k;
    };
    return best;
}

// ------------------------------------------------------------------ pointer

/// Curated Zen ambient mood presets (hue, lightness).
const zen_dots = [_]struct { label: []const u8, h: f32, s: f32, l: f32 }{
    .{ .label = "Midnight", .h = 225, .s = 0.65, .l = 0.42 },
    .{ .label = "Ocean", .h = 198, .s = 0.78, .l = 0.48 },
    .{ .label = "Emerald", .h = 152, .s = 0.68, .l = 0.44 },
    .{ .label = "Acid", .h = 78, .s = 0.90, .l = 0.50 },
    .{ .label = "Amber", .h = 36, .s = 0.88, .l = 0.52 },
    .{ .label = "Vermilion", .h = 10, .s = 0.84, .l = 0.52 },
    .{ .label = "Rose", .h = 342, .s = 0.78, .l = 0.58 },
    .{ .label = "Magenta", .h = 305, .s = 0.80, .l = 0.54 },
    .{ .label = "Iris", .h = 262, .s = 0.76, .l = 0.60 },
    .{ .label = "Glacier", .h = 186, .s = 0.55, .l = 0.64 },
    .{ .label = "Sand", .h = 44, .s = 0.42, .l = 0.62 },
    .{ .label = "Graphite", .h = 220, .s = 0.06, .l = 0.46 },
};

fn applyZenPadAt(v: *View, r: Rect, x: f32, y: f32) void {
    if (r.w <= 1 or r.h <= 1) return;
    const u = std.math.clamp((x - r.x) / r.w, 0, 1);
    const vy = std.math.clamp((y - r.y) / r.h, 0, 1);
    v.ll.zen_hue = u * 360.0;
    v.ll.zen_lit = 0.82 - vy * 0.64; // top bright -> bottom deep
    const c = theme.colorAt(v.ll.zen_hue, 0.78, v.ll.zen_lit);
    var o = v.plook.style;
    if (v.ll.zen_target == 0) {
        o.tint_color = c;
        if (o.tint_strength < 0.05) o.tint_strength = 0.20;
    } else {
        o.accent_color = c;
    }
    plooks.setStyle(v, o);
}

fn applySliderAt(v: *View, idx: u8, r: Rect, x: f32) void {
    if (r.w <= 1) return;
    const u = std.math.clamp((x - r.x) / r.w, 0, 1);
    var o = v.plook.style;
    switch (idx) {
        0 => { // Ambient Tint 0..0.45
            o.tint_strength = u * 0.45;
            if (o.tint_color == 0 and o.tint_strength > 0.005)
                o.tint_color = theme.colorAt(v.ll.zen_hue, 0.78, v.ll.zen_lit);
        },
        1 => o.hue = @round((u * 360.0) - 180.0), // -180..180
        2 => o.saturation = @round(u * 200.0) / 100.0, // 0..2
        3 => o.lightness = @round((u * 0.70 - 0.35) * 100.0) / 100.0, // -0.35..0.35
        4 => o.contrast = @round((0.60 + u * 1.00) * 100.0) / 100.0, // 0.6..1.6
        5 => o.glow = @round(u * 150.0) / 100.0, // 0..1.5
        6 => o.radius = @round(u * 12.0), // 0..12
        else => {},
    }
    plooks.setStyle(v, o);
}

fn resetSlider(v: *View, idx: u8) void {
    plooks.mark(v);
    var o = v.plook.style;
    switch (idx) {
        0 => {
            o.tint_strength = 0;
            o.tint_color = 0;
        },
        1 => o.hue = 0,
        2 => o.saturation = 1,
        3 => o.lightness = 0,
        4 => o.contrast = 1,
        5 => o.glow = null,
        6 => o.radius = null,
        else => {},
    }
    plooks.setStyle(v, o);
}

pub fn pointerDown(v: *View, target: vw.Target, x: f32, y: f32, clicks: u8) void {
    const c = switch (target) {
        .ll => |c| c,
        else => return,
    };
    const op = opOf(c);
    if (op == .panel) {
        v.ll.drag = valOf(c);
        v.ll.drag_from = .{ x, y };
    } else if (op == .zen_pad) {
        if (v.findNode(target)) |n| {
            plooks.mark(v);
            v.ll.drag_ctl = .zen_pad;
            v.ll.drag_rect = n.rect;
            applyZenPadAt(v, n.rect, x, y);
            return;
        }
    } else if (op == .zen_slider) {
        const idx: u8 = @intCast(@min(valOf(c), 6));
        if (clicks >= 2) {
            resetSlider(v, idx);
            return;
        }
        if (v.findNode(target)) |n| {
            plooks.mark(v);
            v.ll.drag_ctl = .slider;
            v.ll.drag_slider = idx;
            v.ll.drag_rect = n.rect;
            applySliderAt(v, idx, n.rect, x);
            return;
        }
    }
    run(v, c);
}

pub fn pointerMove(v: *View, x: f32, y: f32) void {
    if (!shown(v)) return;
    switch (v.ll.drag_ctl) {
        .none => {},
        .zen_pad => applyZenPadAt(v, v.ll.drag_rect, x, y),
        .slider => applySliderAt(v, v.ll.drag_slider, v.ll.drag_rect, x),
    }
}

pub fn scrolled(v: *View, dy: f32) void {
    if (!shown(v)) return;
    if (v.ll.tab == .looks) {
        v.ll.looks_scroll = std.math.clamp(v.ll.looks_scroll + dy, 0, 500);
    }
}

/// Called on every pointer up: a panel dragged onto another panel in the map swaps their views.
pub fn pointerUp(v: *View, x: f32, y: f32) void {
    const st = &v.ll;
    st.drag_ctl = .none;
    const from = st.drag;
    st.drag = nil;
    if (from == nil or !shown(v)) return;
    if (@abs(x - st.drag_from[0]) + @abs(y - st.drag_from[1]) < 6) return;
    const to = switch (v.hitTest(x, y)) {
        .ll => |c| if (opOf(c) == .panel) valOf(c) else return,
        else => return,
    };
    swapViews(v, from, to);
}

/// Panel `a` shows `b`'s view and `b` shows `a`'s (the map's drag; MCP too).
pub fn swapViews(v: *View, a: u16, b: u16) void {
    if (a == b or !validArea(v, a) or !validArea(v, b)) return;
    const t = av.tree(v);
    const ea = t.nodes[a].editor;
    const eb = t.nodes[b].editor;
    if (fixedView(ea) or fixedView(eb)) return av.say(v, "The {s} stays where it is", .{if (fixedView(ea)) ea.label() else eb.label()});
    plooks.mark(v);
    _ = av.apply(v, a, .{ .set_editor = eb }) catch |e| return av.say(v, "Panel: {s}", .{@errorName(e)});
    _ = av.apply(v, b, .{ .set_editor = ea }) catch |e| return av.say(v, "Panel: {s}", .{@errorName(e)});
    // D196: a view keeps its look and glass when it moves
    std.mem.swap(at.Name, &t.nodes[a].look, &t.nodes[b].look);
    std.mem.swap(at.Name, &t.nodes[a].palette, &t.nodes[b].palette);
    std.mem.swap(at.Glass, &t.nodes[a].glass, &t.nodes[b].glass);
    v.ll.sel = b;
    av.say(v, "{s} \u{2194} {s}", .{ ea.label(), eb.label() });
}

/// Bars keep their place (they size the window's edges).
fn fixedView(e: at.Editor) bool {
    return switch (e) {
        .control_bar, .status_bar, .time_ruler, .edit_tools => true,
        else => false,
    };
}

pub fn run(v: *View, c: u32) void {
    const st = &v.ll;
    const val = valOf(c);
    endPreview(v);
    st.hold = switch (v.hover) { // a resting pointer does not preview over a choice made by keys
        .ll => |x| x,
        else => c,
    };
    switch (opOf(c)) { // everything that changes the layout or a look can be taken back
        .ws, .ws_reset, .default_setup, .look, .glass_app, .view, .place, .glass, .size, .split, .remove, .panel_look, .panel_pal, .pal, .own_save, .zen_dot, .style_btn, .style_corner, .style_frame, .style_brackets, .style_screws, .style_knob, .style_bar, .style_meter, .style_tab, .style_handle, .style_viz, .style_mono, .style_num, .style_case, .style_reset, .style_save_pal => plooks.mark(v),
        else => {},
    }
    switch (opOf(c)) {
        .tab => {
            setTab(st, @enumFromInt(@min(val, 3)));
            st.still = v.pointer;
        },
        .cat => {
            st.cat = @enumFromInt(@min(val, @intFromEnum(Category.minimal)));
            st.looks_scroll = 0;
            st.cursor = null;
        },
        .pack_cat => {
            st.pack_cat = @intCast(@min(val, 3));
        },
        .pack_pairings => {
            v.plook.pair_panels = !v.plook.pair_panels;
        },
        .pack => if (val < sp.packs.len) {
            plooks.applyPack(v, &sp.packs[val], v.plook.pair_panels);
        },
        .ws => {
            var eb: [64]av.Entry = undefined;
            const es = av.entries(v, &eb);
            if (val < es.len) av.activate(v, es[val]);
            st.sel = defaultPanel(v);
        },
        .ws_save => {
            const id = av.saveUser(v, "") catch |e| return av.say(v, "Workspace: {s}", .{@errorName(e)});
            av.say(v, "Saved as yours: {s}", .{av.cur(v).label.slice()});
            _ = id;
        },
        .ws_rename => {
            close(v);
            @import("palette.zig").openWith(v, av.rename_prefix);
        },
        .ws_reset => av.resetActive(v) catch |e| av.say(v, "Workspace: {s}", .{@errorName(e)}),
        .default_setup => {
            av.resetAll(v);
            st.sel = defaultPanel(v);
        },
        .look => if (val < sm.themes.len) { // a look comes in its own colours
            v.plook.active_pack = .{};
            if (std.mem.eql(u8, plooks.appTok(v).look.id.slice(), sm.themes[val].id)) plooks.setAppPalette(v, "");
            v.req(.{ .set_look = .{ .id = sm.themes[val].id } });
        },
        .pal => plooks.setAppPalette(v, palId(v, val)),
        .seg => st.colours = val == 1,
        .undo, .redo => if (!plooks.step(v, opOf(c) == .undo)) av.say(v, "Nothing to {s} here", .{if (opOf(c) == .undo) "undo" else "redo"}) else {
            if (!validArea(v, st.sel)) st.sel = defaultPanel(v);
        },
        .own_new => {
            const t = plooks.appTok(v);
            v.plook.draft = .{ .id = .from(plooks.draft_id), .label = .from("New colours"), .bg = t.surface_panel | 0xff000000, .main = t.accent | 0xff000000, .second = t.modulation | 0xff000000 };
            v.plook.gen +%= 1;
        },
        .own_pick => if (v.plook.draft) |*d| {
            setRole(d, val);
            v.plook.gen +%= 1;
        },
        .own_save => if (v.plook.draft) |d| {
            v.plook.draft = null;
            st.still = v.pointer;
            if (plooks.addOwn(v, "", d.bg, d.main, d.second)) |id| plooks.setAppPalette(v, id) else av.say(v, "{d} own palettes is the most: delete one first", .{plooks.max_own});
        },
        .own_cancel => {
            v.plook.draft = null;
            st.still = v.pointer;
        },
        .own_delete => plooks.deleteOwn(v, v.plook.pal.slice()),
        .glass_app => cm.setGlass(v, val == 1),
        .menus => cm.setStyle(v, if (val == 1) .radial else .list),
        .lab_look => {
            if (validArea(v, st.sel) and av.tree(v).nodes[st.sel].editor != .specimen_lab) _ = av.apply(v, st.sel, .{ .set_editor = .specimen_lab }) catch {};
            @import("lab_ui.zig").setLook(v, @intCast(@min(val, 5)));
        },
        .panel => if (validArea(v, val)) {
            st.sel = val;
        },
        .view => if (validArea(v, st.sel)) {
            const e: at.Editor = @enumFromInt(@as(u8, @intCast(@min(val, 255))));
            _ = av.apply(v, st.sel, .{ .set_editor = e }) catch |err| av.say(v, "Panel: {s}", .{@errorName(err)});
        },
        .more => st.more_views = !st.more_views,
        .place => if (validArea(v, st.sel)) {
            const now = placeOf(v, st.sel);
            if (now == val) return;
            const r: anyerror!u16 = switch (val) {
                0 => av.apply(v, st.sel, .dock_home),
                1 => if (now == 2) av.apply(v, st.sel, .{ .float = null }) else av.apply(v, st.sel, .{ .float = null }),
                else => av.apply(v, st.sel, .{ .detach = null }),
            };
            _ = r catch |e| av.say(v, "Panel: {s}", .{@errorName(e)});
        },
        .glass => if (validArea(v, st.sel)) {
            const t = av.tree(v);
            t.nodes[st.sel].glass = @enumFromInt(@min(val, 2));
            t.touch();
        },
        .size => if (validArea(v, st.sel)) {
            _ = av.apply(v, st.sel, .{ .zoom = cm.densities[@min(val, cm.densities.len - 1)].zoom }) catch {};
        },
        .split => if (validArea(v, st.sel)) {
            const n = av.apply(v, st.sel, .{ .split = .{ .dir = if (val == 0) .vertical else .horizontal } }) catch |e| return av.say(v, "Panel: {s}", .{@errorName(e)});
            st.sel = n;
        },
        .remove => if (validArea(v, st.sel)) {
            if (fixedView(av.tree(v).nodes[st.sel].editor) or st.sel == v.ws.arr) return av.say(v, "The {s} stays (hide it from its menu)", .{av.tree(v).nodes[st.sel].editor.label()});
            _ = av.apply(v, st.sel, .close) catch |e| return av.say(v, "Panel: {s}", .{@errorName(e)});
            st.sel = defaultPanel(v);
        },
        // D196: 0 = same as the app (the look's own colours), else 1 + index into the looks
        .panel_look => if (validArea(v, st.sel)) plooks.set(v, st.sel, if (val == 0) "" else sm.themes[@min(val, sm.themes.len) - 1].id, ""),
        .panel_pal => if (validArea(v, st.sel)) plooks.set(v, st.sel, null, palId(v, val)),
        // D204 Zen Browser + Blender Preferences Style Studio actions
        .zen_target => {
            if (val == 2) {
                plooks.mark(v);
                var o = v.plook.style;
                if (st.zen_target == 0) {
                    o.tint_color = 0;
                    o.tint_strength = 0;
                } else o.accent_color = 0;
                plooks.setStyle(v, o);
            } else st.zen_target = @intCast(@min(val, 1));
        },
        .zen_pad, .zen_slider => {},
        .zen_dot => if (val < zen_dots.len) {
            const d = zen_dots[val];
            st.zen_hue = d.h;
            st.zen_lit = d.l;
            const col = theme.colorAt(d.h, d.s, d.l);
            var o = v.plook.style;
            if (st.zen_target == 0) {
                o.tint_color = col;
                if (o.tint_strength < 0.05) o.tint_strength = 0.22;
            } else o.accent_color = col;
            plooks.setStyle(v, o);
        },
        .style_btn => {
            var o = v.plook.style;
            o.button = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.ButtonStyle.gel)));
            plooks.setStyle(v, o);
        },
        .style_corner => {
            var o = v.plook.style;
            o.corner = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(prim.Corner.chamfer)));
            plooks.setStyle(v, o);
        },
        .style_frame => {
            var o = v.plook.style;
            o.frame = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.Frame.rim)));
            plooks.setStyle(v, o);
        },
        .style_brackets => {
            var o = v.plook.style;
            const cur = o.brackets orelse (plooks.appTok(v).look.shape[@intFromEnum(lk.Class.device)].brackets > 0);
            o.brackets = !cur;
            plooks.setStyle(v, o);
        },
        .style_screws => {
            var o = v.plook.style;
            const cur = o.screws orelse plooks.appTok(v).look.shape[@intFromEnum(lk.Class.device)].screws;
            o.screws = !cur;
            plooks.setStyle(v, o);
        },
        .style_knob => {
            var o = v.plook.style;
            o.knob = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.KnobStyle.slider)));
            plooks.setStyle(v, o);
        },
        .style_bar => {
            var o = v.plook.style;
            o.bar = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.BarStyle.rule)));
            plooks.setStyle(v, o);
        },
        .style_meter => {
            var o = v.plook.style;
            o.meter = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.MeterStyle.led)));
            plooks.setStyle(v, o);
        },
        .style_tab => {
            var o = v.plook.style;
            o.tab = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.TabStyle.tag)));
            plooks.setStyle(v, o);
        },
        .style_handle => {
            var o = v.plook.style;
            o.handle = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.HandleStyle.diamond)));
            plooks.setStyle(v, o);
        },
        .style_viz => {
            var o = v.plook.style;
            o.viz = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.VizStyle.dots)));
            plooks.setStyle(v, o);
        },
        .style_mono => {
            var o = v.plook.style;
            const cur = o.monochrome orelse plooks.appTok(v).look.viz.monochrome;
            o.monochrome = !cur;
            plooks.setStyle(v, o);
        },
        .style_num => {
            var o = v.plook.style;
            o.numerals = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.Numerals.dots)));
            plooks.setStyle(v, o);
        },
        .style_case => {
            var o = v.plook.style;
            o.label_case = if (val == 0) null else @enumFromInt(@min(val - 1, @intFromEnum(lk.Case.upper)));
            plooks.setStyle(v, o);
        },
        .style_reset => {
            plooks.resetStyle(v);
            av.say(v, "Style overrides reset to theme defaults", .{});
        },
        .style_save_pal => {
            const t = plooks.appTok(v);
            if (plooks.addOwn(v, "", t.surface_panel | 0xff000000, t.accent | 0xff000000, t.modulation | 0xff000000)) |id| {
                av.say(v, "Saved custom palette ({s})", .{plooks.ownLabel(v, id) orelse id});
            } else av.say(v, "{d} own palettes is the most: delete one first", .{plooks.max_own});
        },
        .done => close(v),
    }
}

// ------------------------------------------------------------------ live preview

/// Palette `val` of the lists: 0 = the look's own, then the looks, then the user's.
pub fn palId(v: *const View, val: u16) []const u8 {
    if (val == 0) return "";
    if (val <= sm.themes.len) return sm.themes[val - 1].id;
    const k = val - 1 - sm.themes.len;
    return if (k < v.plook.n_own) v.plook.own[k].id.slice() else "";
}

const Name = at.Name;

/// Each frame: the card under the pointer (or the keyboard cursor) shows in the app behind the
/// sheet; leaving it brings back what was set.
pub fn tick(v: *View) void {
    if (v.ll.ws_from) |k| if (k >= v.ws.list.items.len) {
        v.ll.ws_from = null;
    };
    if (!shown(v)) {
        if (v.ll.ws_from != null or v.plook.pv != .none) endPreview(v);
        return;
    }
    const st = &v.ll;
    var c: ?u32 = switch (v.hover) {
        .ll => |x| x,
        else => null,
    };
    if (st.still) |q| if (q[0] == v.pointer[0] and q[1] == v.pointer[1]) {
        c = null;
    } else {
        st.still = null;
    };
    if (st.hold != c) st.hold = null;
    if (st.hold != null) c = null;
    if (v.focus_visible and st.tab == .looks and v.plook.draft == null) if (st.cursor) |k| {
        c = code(.look, k);
    };
    const op: Op = if (c) |x| opOf(x) else .done;
    const val: u16 = if (c) |x| valOf(x) else 0;
    // layouts
    if (op == .ws) {
        var eb: [64]av.Entry = undefined;
        const es = av.entries(v, &eb);
        if (val < es.len) if (es[val].open) |k| {
            if (st.ws_from == null and k != v.ws.active) st.ws_from = v.ws.active;
            if (k != v.ws.active) av.switchTo(v, k);
        };
    } else if (st.ws_from) |k| {
        st.ws_from = null;
        av.switchTo(v, k);
        v.ws.arrived = false;
    }
    // looks and colours
    const app_id = Name.from(plooks.appTok(v).look.id.slice());
    const none: Name = .{};
    const p: plooks.Preview = switch (op) {
        .look => .{ .app = .{ .look = .from(sm.themes[@min(val, sm.themes.len - 1)].id), .pal = none } },
        .pack => if (val < sp.packs.len) .{ .pack = .{ .id = .from(sp.packs[val].id) } } else .none,
        .pal => .{ .app = .{ .look = app_id, .pal = .from(palId(v, val)) } },
        .panel_look => .{ .area = .{ .i = st.sel, .look = if (val == 0) none else .from(sm.themes[@min(val, sm.themes.len) - 1].id), .pal = none } },
        .panel_pal => if (validArea(v, st.sel)) .{ .area = .{ .i = st.sel, .look = av.tree(v).nodes[st.sel].look, .pal = .from(palId(v, val)) } } else .none,
        else => if (v.plook.draft) |d| blk: {
            if (op != .own_pick) break :blk .{ .app = .{ .look = app_id, .pal = .from(plooks.draft_id) } };
            var h = d;
            setRole(&h, val);
            if (v.plook.hover == null or !std.meta.eql(h.bg, v.plook.hover.?.bg) or h.main != v.plook.hover.?.main or h.second != v.plook.hover.?.second) {
                plooks.endPreview(v);
                v.plook.hover = h;
                v.plook.gen +%= 1;
            }
            break :blk .{ .app = .{ .look = app_id, .pal = .from(plooks.hover_id) } };
        } else .none,
    };
    if (v.plook.gen != v.plook.cache_gen) plooks.endPreview(v); // edited colours: show them again
    plooks.preview(v, p);
}

pub fn endPreview(v: *View) void {
    plooks.endPreview(v);
    if (v.ll.ws_from) |k| {
        v.ll.ws_from = null;
        av.switchTo(v, k);
        v.ws.arrived = false;
    }
}

// ------------------------------------------------------------------ your own colours

/// The strips of the colour editor: hues, then greys (`cells` per role; role << 8 | cell).
const hues = 24;
const shades = 7;
const greys = 6;
pub const own_cells = hues + shades + greys;

/// HSL of a colour (h 0–360, s, l 0–1).
fn hslOf(c: tk.Rgba) [3]f32 {
    const r = @as(f32, @floatFromInt(c & 0xff)) / 255;
    const g = @as(f32, @floatFromInt(c >> 8 & 0xff)) / 255;
    const b = @as(f32, @floatFromInt(c >> 16 & 0xff)) / 255;
    const mx = @max(r, @max(g, b));
    const mn = @min(r, @min(g, b));
    const l = (mx + mn) / 2;
    const d = mx - mn;
    if (d < 0.004) return .{ 0, 0, l };
    const s = if (l > 0.5) d / (2 - mx - mn) else d / (mx + mn);
    const h = if (mx == r) @mod((g - b) / d, 6) else if (mx == g) (b - r) / d + 2 else (r - g) / d + 4;
    return .{ h * 60, s, l };
}

/// Colour of cell `k` for a role now at `c`: a hue keeps the lightness, a shade keeps the hue.
fn cellColor(bg: bool, c: tk.Rgba, k: usize) tk.Rgba {
    const x = hslOf(c);
    if (k < hues) return theme.colorAt(@as(f32, @floatFromInt(k)) * 360 / hues, if (bg) @max(0.18, @min(x[1], 0.6)) else @max(0.65, x[1]), if (bg) (if (x[2] > 0.5) std.math.clamp(x[2], 0.8, 0.94) else std.math.clamp(x[2], 0.12, 0.3)) else std.math.clamp(x[2], 0.4, 0.7));
    if (k < hues + shades) {
        const q = @as(f32, @floatFromInt(k - hues)) / (shades - 1);
        return theme.colorAt(x[0], if (x[1] < 0.05) 0 else @max(x[1], 0.12), 0.07 + 0.86 * q);
    }
    return theme.colorAt(0, 0, 0.05 + 0.9 * @as(f32, @floatFromInt(k - hues - shades)) / (greys - 1));
}

fn roleOf(o: *plooks.Own, role: usize) *tk.Rgba {
    return switch (role) {
        0 => &o.bg,
        1 => &o.main,
        else => &o.second,
    };
}

fn setRole(o: *plooks.Own, val: u16) void {
    const p = roleOf(o, val >> 8);
    p.* = cellColor(val >> 8 == 0, p.*, val & 0xff);
}

fn ownEditor(v: *View, inner: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    var d = v.plook.draft.?;
    const names = [_][]const u8{ "Background", "Main", "Second" };
    const cw = @floor((inner - 90 - 34 - 24) / own_cells);
    k.box(.{ .id = "ll.own", .role = "group", .name = "Your own colours", .w = .grow, .dir = .column, .gap = 5 });
    for (names, 0..) |n, r| {
        const c = roleOf(&d, r).*;
        k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .cross = .center });
        k.box(.{ .w = .fixed, .wv = 82 });
        k.text(n, .{ .face = .xs_medium, .color = t.text_secondary });
        k.end();
        k.leaf(.{ .w = .fixed, .wv = 28, .h = .fixed, .hv = 18, .custom = drawFill, .custom_ctx = k.keep(Fill, .{ .color = c, .radius = 3 }) });
        k.leaf(.{ .w = .fixed, .wv = 6 });
        for (0..own_cells) |i| {
            if (i == hues or i == hues + shades) k.leaf(.{ .w = .fixed, .wv = 8 });
            k.leaf(.{ .id = k.fmt("ll.own.{d}", .{r}), .idx = @intCast(i), .tag = .{ .ll = code(.own_pick, @intCast(r << 8 | i)) }, .role = "button", .name = k.fmt("{s} {s}", .{ n, if (i < hues) "hue" else if (i < hues + shades) "shade" else "grey" }), .actions = "[\"click\"]", .w = .fixed, .wv = cw, .h = .fixed, .hv = 18, .custom = drawFill, .custom_ctx = k.keep(Fill, .{ .color = cellColor(r == 0, c, i), .radius = 0 }) });
        }
        k.end();
    }
    k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 6, .cross = .center });
    k.text("The app shows them now. Text and signal colours are kept readable for you.", .{ .face = .micro, .color = t.text_dim });
    k.leaf(.{ .w = .grow });
    chip(v, "ll.own_cancel", null, .own_cancel, 0, "Cancel", false, 0);
    chip(v, "ll.own_save", null, .own_save, 0, "Save colours", true, 0);
    k.end();
    k.end();
}

// ------------------------------------------------------------------ look swatches

/// A look's own colours for its card (bg, inset, panel, raised, header, accent, text, dim and
/// three clip colours). Checked against design/themes by a test (it prints the right row).
pub const Swatch = struct { bg: u32, inset: u32, panel: u32, raised: u32, header: u32, accent: u32, text: u32, dim: u32, c0: u32, c1: u32, c2: u32 };

pub fn swatchOf(t: *const tk.Tokens) Swatch {
    return .{ .bg = t.bg_app, .inset = t.surface_inset, .panel = t.surface_panel, .raised = t.surface_raised, .header = t.area_header, .accent = t.accent, .text = t.text_primary, .dim = t.text_dim, .c0 = t.clip_colors[0], .c1 = t.clip_colors[3], .c2 = t.clip_colors[6] };
}

pub const swatches = [sm.themes.len]Swatch{
    // generated: zig build test-ui -Dtest-filter="D191 look swatches" (prints the right rows)
    .{ .bg = 0xff262422, .inset = 0xff1a1816, .panel = 0xff3a3735, .raised = 0xff4a4745, .header = 0xff403e3c, .accent = 0xff3aa3f2, .text = 0xffcac7c4, .dim = 0xffbab8b7, .c0 = 0xff6b6bff, .c1 = 0xff65e2c9, .c2 = 0xffe6c83c }, // classic [0]
    .{ .bg = 0xff262422, .inset = 0xff1a1816, .panel = 0xff3a3735, .raised = 0xff4a4745, .header = 0xff403e3c, .accent = 0xff3aa3f2, .text = 0xffcac7c4, .dim = 0xffbab8b7, .c0 = 0xff6b6bff, .c1 = 0xff65e2c9, .c2 = 0xffe6c83c }, // classic-tuning [1]
    .{ .bg = 0xff0c0603, .inset = 0xff120a05, .panel = 0xff1c110a, .raised = 0xff24170e, .header = 0xff1c110a, .accent = 0xff3ab2ff, .text = 0xfff2e4d6, .dim = 0xff968371, .c0 = 0xff6b6bff, .c1 = 0xff65e2c9, .c2 = 0xffe6c83c }, // console [2]
    .{ .bg = 0xff1f1d1c, .inset = 0xff191716, .panel = 0xff2a2726, .raised = 0xff353130, .header = 0xff2e2b2a, .accent = 0xff3aa3f2, .text = 0xffe3e6e6, .dim = 0xff9d9a99, .c0 = 0xff6b6bff, .c1 = 0xff65e2c9, .c2 = 0xffe6c83c }, // studio-dark [3]
    .{ .bg = 0xffcdcac9, .inset = 0xffeae9e9, .panel = 0xffd9d7d6, .raised = 0xffc3c0bf, .header = 0xffd1cecd, .accent = 0xff00559a, .text = 0xff181615, .dim = 0xff504e4d, .c0 = 0xff6b6bff, .c1 = 0xff65e2c9, .c2 = 0xffe6c83c }, // studio-light [4]
    .{ .bg = 0xff000000, .inset = 0xff000000, .panel = 0xff050505, .raised = 0xff0e0e0e, .header = 0xff050505, .accent = 0xff00ffc6, .text = 0xffe8e8e8, .dim = 0xff7f7f7f, .c0 = 0xff9a9a9a, .c1 = 0xff7a7a7a, .c2 = 0xffbababa }, // terminal [5]
    .{ .bg = 0xff0f0e0e, .inset = 0xff0b0a0a, .panel = 0xff0f0e0e, .raised = 0xff1e1c1c, .header = 0xff0f0e0e, .accent = 0xff2affe8, .text = 0xffeef2f2, .dim = 0xff8a8686, .c0 = 0xff6b6bff, .c1 = 0xff65e2c9, .c2 = 0xffe6c83c }, // field [6]
    .{ .bg = 0xff0a0808, .inset = 0xff060505, .panel = 0xff0d0b0b, .raised = 0xff171414, .header = 0xff0d0b0b, .accent = 0xff3ab2ff, .text = 0xffdfdcdc, .dim = 0xff878181, .c0 = 0xff6b6bff, .c1 = 0xff65e2c9, .c2 = 0xffe6c83c }, // minimal [7]
    .{ .bg = 0xff050505, .inset = 0xff000000, .panel = 0xff0a0b0b, .raised = 0xff101212, .header = 0xff0a0b0b, .accent = 0xff3aeef2, .text = 0xffe6f1f4, .dim = 0xff737e80, .c0 = 0xff3aeef2, .c1 = 0xff8ad35f, .c2 = 0xffffb8c9 }, // 3die [8]
    .{ .bg = 0xff04070a, .inset = 0xff020406, .panel = 0xff060b10, .raised = 0xff0a1017, .header = 0xff060b10, .accent = 0xff00b0ff, .text = 0xffb8e7ff, .dim = 0xff4c7895, .c0 = 0xff00b0ff, .c1 = 0xff2a8ac9, .c2 = 0xff00b0ff }, // 3die-amber [9]
    .{ .bg = 0xff000000, .inset = 0xff000000, .panel = 0xff050505, .raised = 0xff0c0c0c, .header = 0xff050505, .accent = 0xffffffff, .text = 0xffffffff, .dim = 0xff7d7d7d, .c0 = 0xffffffff, .c1 = 0xffe0e0e0, .c2 = 0xffffffff }, // 3die-mono [10]
    .{ .bg = 0xffe6edef, .inset = 0xffffffff, .panel = 0xfff1f6f7, .raised = 0xffffffff, .header = 0xfff1f6f7, .accent = 0xff111111, .text = 0xff111111, .dim = 0xff62686a, .c0 = 0xff00d5e8, .c1 = 0xff6ba800, .c2 = 0xff00d5e8 }, // 3die-paper [11]
    .{ .bg = 0xff080a06, .inset = 0xff040603, .panel = 0xff0d100a, .raised = 0xff13180f, .header = 0xff0d100a, .accent = 0xffc8f5b8, .text = 0xffe4f5df, .dim = 0xff76896e, .c0 = 0xffc8f5b8, .c1 = 0xffa8b87f, .c2 = 0xffc8f5b8 }, // 3die-phosphor [12]
    .{ .bg = 0xff060303, .inset = 0xff000000, .panel = 0xff0c0707, .raised = 0xff160d0d, .header = 0xff0c0707, .accent = 0xff6be9f6, .text = 0xfff5ebec, .dim = 0xff917d7d, .c0 = 0xffc87aff, .c1 = 0xff6be9f6, .c2 = 0xffc87aff }, // 3die-specimen [13]
    .{ .bg = 0xfff2c95f, .inset = 0xd81f1603, .panel = 0x247a4a0a, .raised = 0x4c4c2803, .header = 0x404c2803, .accent = 0xff5ff7c9, .text = 0xfffffbf2, .dim = 0xfffbf5e7, .c0 = 0xffd6e62f, .c1 = 0xffd84fff, .c2 = 0xff39ffb4 }, // alien-studio [14]
    .{ .bg = 0xff2a1204, .inset = 0xd81f1603, .panel = 0x20000000, .raised = 0x4c4c2803, .header = 0x404c2803, .accent = 0xff39ffb4, .text = 0xfffffbf2, .dim = 0xfff8eed6, .c0 = 0xffd6e62f, .c1 = 0xffd84fff, .c2 = 0xff39ffb4 }, // alien-studio-abyss [15]
    .{ .bg = 0xfffbc46c, .inset = 0xd81f1603, .panel = 0x247a4a0a, .raised = 0x4c4c2803, .header = 0x404c2803, .accent = 0xff5ff7c9, .text = 0xfffffbf2, .dim = 0xfffcf7eb, .c0 = 0xffd6e62f, .c1 = 0xffd84fff, .c2 = 0xff39ffb4 }, // alien-studio-daylight [16]
    .{ .bg = 0xff2c2326, .inset = 0xff20191b, .panel = 0xff392d31, .raised = 0xff4a3a3f, .header = 0xff3f3338, .accent = 0xffa1b3ff, .text = 0xfff7e9ef, .dim = 0xffc3aab3, .c0 = 0xffa1b3ff, .c1 = 0xffb5e39d, .c2 = 0xffa0e8b5 }, // soft-console [17]
    .{ .bg = 0xfff0e5e9, .inset = 0xffe8d8de, .panel = 0xfffaf4f6, .raised = 0xffffffff, .header = 0xfff4eaee, .accent = 0xff334ab4, .text = 0xff2f2328, .dim = 0xff735861, .c0 = 0xff788de5, .c1 = 0xff93c46c, .c2 = 0xff6fcf8c }, // soft-console-light [18]
    .{ .bg = 0xff2b1214, .inset = 0xff220d0f, .panel = 0xff3d1b1e, .raised = 0xff58282c, .header = 0xff502226, .accent = 0xff2ecfff, .text = 0xfffff2f4, .dim = 0xffdca5ab, .c0 = 0xff6e3dff, .c1 = 0xffa8e62e, .c2 = 0xff3af0b6 }, // arcade [19]
    .{ .bg = 0xffdce8ef, .inset = 0xffd0dfe8, .panel = 0xffeef6fa, .raised = 0xffffffff, .header = 0xffddeaf1, .accent = 0xff0c41c2, .text = 0xff20262b, .dim = 0xff54606a, .c0 = 0xff224fd2, .c1 = 0xffc45f3a, .c2 = 0xff5b18c2 }, // warm-paper [20]
    .{ .bg = 0xff1c1a11, .inset = 0xff14130c, .panel = 0xff262318, .raised = 0xff363222, .header = 0xff2d2a1d, .accent = 0xff4bb0e3, .text = 0xffeaeee3, .dim = 0xffa6ac96, .c0 = 0xff8ecf3f, .c1 = 0xff7a56e0, .c2 = 0xff56d39f }, // nocturne [21]
    .{ .bg = 0xff0f0608, .inset = 0xff0a0405, .panel = 0xff1d0f12, .raised = 0xff331c21, .header = 0xff261317, .accent = 0xffffa2b9, .text = 0xfffff1f4, .dim = 0xffc09aa2, .c0 = 0xff6b6bff, .c1 = 0xff65e2c9, .c2 = 0xffe6c83c }, // vantage [22]
    .{ .bg = 0xff808000, .inset = 0xffffffff, .panel = 0xffc0c0c0, .raised = 0xffc8d0d4, .header = 0xffb4b4b4, .accent = 0xff800000, .text = 0xff000000, .dim = 0xff000000, .c0 = 0xff808000, .c1 = 0xff008080, .c2 = 0xff996633 }, // win311 [23]
    .{ .bg = 0xfff7dfd6, .inset = 0xffffffff, .panel = 0xffd8e9ec, .raised = 0xfff0f6f7, .header = 0xfff8e4d8, .accent = 0xffdb5e24, .text = 0xff271811, .dim = 0xff6c5b52, .c0 = 0xfff3813c, .c1 = 0xff384ad9, .c2 = 0xff19a4d6 }, // winxp-luna [24]
    .{ .bg = 0xffc4b8b8, .inset = 0xfff6f4f4, .panel = 0xffdddddd, .raised = 0xffece8e8, .header = 0xffd8d0d0, .accent = 0xff9e5252, .text = 0xff141111, .dim = 0xff564949, .c0 = 0xffb36666, .c1 = 0xff3b7dc4, .c2 = 0xff8f8f3a }, // macos9-platinum [25]
    .{ .bg = 0xff888888, .inset = 0xffcccccc, .panel = 0xffaaaaaa, .raised = 0xffc4c4c4, .header = 0xff9a9a9a, .accent = 0xff111111, .text = 0xff000000, .dim = 0xff212121, .c0 = 0xff555555, .c1 = 0xff7c7c7c, .c2 = 0xff3a5a78 }, // nextstep [26]
    .{ .bg = 0xff000509, .inset = 0xff000305, .panel = 0xff000a11, .raised = 0xff00121e, .header = 0xff000e17, .accent = 0xff00aaff, .text = 0xff33b8ff, .dim = 0xff2c77a8, .c0 = 0xff00b0ff, .c1 = 0xff007acc, .c2 = 0xff33bfff }, // crt-amber [27]
    .{ .bg = 0xff0fac8b, .inset = 0xff0fbc9b, .panel = 0xff0fbc9b, .raised = 0xff24c6a7, .header = 0xff0fac8b, .accent = 0xff0f380f, .text = 0xff0f380f, .dim = 0xff1b3e1b, .c0 = 0xff306230, .c1 = 0xff1d471d, .c2 = 0xff286636 }, // pocket-lcd [28]
    .{ .bg = 0xff1c060d, .inset = 0xff120308, .panel = 0xff2e0b16, .raised = 0xff471324, .header = 0xff3b0f1d, .accent = 0xff852aff, .text = 0xffffe6f5, .dim = 0xffc17999, .c0 = 0xff852aff, .c1 = 0xffff55a8, .c2 = 0xfff6823b }, // synthwave [29]
    .{ .bg = 0xffdcd8d6, .inset = 0xfff5f3f2, .panel = 0xffe8e5e4, .raised = 0xfff8f6f5, .header = 0xffe2dedc, .accent = 0xff0043d9, .text = 0xff191614, .dim = 0xff695e59, .c0 = 0xff0048e8, .c1 = 0xff14a0d9, .c2 = 0xff999919 }, // op-tactile [30]
    .{ .bg = 0xff101215, .inset = 0xff0b0d10, .panel = 0xff1a1d22, .raised = 0xff262b33, .header = 0xff1f232a, .accent = 0xff3ca9e5, .text = 0xffd8e6f0, .dim = 0xff83919e, .c0 = 0xff389bd9, .c1 = 0xff4e5bd9, .c2 = 0xff96a847 }, // analog-console [31]
    .{ .bg = 0xff060907, .inset = 0xff040604, .panel = 0xff0d140f, .raised = 0xff17241b, .header = 0xff111b14, .accent = 0xff00ffc8, .text = 0xffe4f7ee, .dim = 0xff71917a, .c0 = 0xff00ffc8, .c1 = 0xffef46d9, .c2 = 0xfff8bd38 }, // acid-cyber [32]
    .{ .bg = 0xffe4e8e8, .inset = 0xffffffff, .panel = 0xfff5f7f7, .raised = 0xffffffff, .header = 0xffecefef, .accent = 0xff1c1cd9, .text = 0xff0a0a0a, .dim = 0xff505454, .c0 = 0xff1c1cd9, .c1 = 0xff0084c4, .c2 = 0xff7a7a00 }, // swiss-grid [33]
    .{ .bg = 0xffcbdee4, .inset = 0xffe3f6fd, .panel = 0xffd5e8ee, .raised = 0xffe3f6fd, .header = 0xffcbe0e7, .accent = 0xffb87520, .text = 0xff423607, .dim = 0xff6c6447, .c0 = 0xffd28b26, .c1 = 0xff0089b5, .c2 = 0xff8236d3 }, // solarized-sand [34]
    .{ .bg = 0xffd6e4df, .inset = 0xfff5faf9, .panel = 0xffe7f1ee, .raised = 0xfff2f9f7, .header = 0xffdceae5, .accent = 0xff407326, .text = 0xff1d2619, .dim = 0xff586652, .c0 = 0xff568c3a, .c1 = 0xff2890b8, .c2 = 0xff3a8a4d }, // matcha-paper [35]
    .{ .bg = 0xff060606, .inset = 0xff000000, .panel = 0xff0f0f0f, .raised = 0xff1a1a1a, .header = 0xff141414, .accent = 0xffffffff, .text = 0xfff5f5f5, .dim = 0xff858585, .c0 = 0xffd4d4d4, .c1 = 0xffe6e6e6, .c2 = 0xff787878 }, // brutalist-mono [36]
    .{ .bg = 0xff140b09, .inset = 0xff0f0806, .panel = 0xff241511, .raised = 0xff3d241c, .header = 0xff301c16, .accent = 0xffff9b85, .text = 0xfffff2ed, .dim = 0xffb58c7c, .c0 = 0xffff9b85, .c1 = 0xffff75d8, .c2 = 0xffffa85e }, // liquid-obsidian [37]
    .{ .bg = 0xff1e1616, .inset = 0xff1a1313, .panel = 0xff35231f, .raised = 0xff422e29, .header = 0xff3b2824, .accent = 0xfff7a27a, .text = 0xfff5cac0, .dim = 0xffb69792, .c0 = 0xfff7a27a, .c1 = 0xff6ace9e, .c2 = 0xffdec32a }, // tokyo-night [38]
    .{ .bg = 0xff251818, .inset = 0xff1b1111, .panel = 0xff2e1e1e, .raised = 0xff443231, .header = 0xff382626, .accent = 0xfff7a6cb, .text = 0xfff4d6cd, .dim = 0xffaf9b97, .c0 = 0xfff7a6cb, .c1 = 0xffa1e3a6, .c2 = 0xffa88bf3 }, // catppuccin-mocha [39]
    .{ .bg = 0xff1f1315, .inset = 0xff1a0f11, .panel = 0xff2e1d1f, .raised = 0xff452a2e, .header = 0xff3a2326, .accent = 0xffbabceb, .text = 0xfff4dee0, .dim = 0xffb19196, .c0 = 0xffbabceb, .c1 = 0xff77c1f6, .c2 = 0xffa0d46f }, // rose-pine [40]
    .{ .bg = 0xff332924, .inset = 0xff2b221e, .panel = 0xff40342e, .raised = 0xff52423b, .header = 0xff4a3c35, .accent = 0xffd0c088, .text = 0xfff4efec, .dim = 0xffc1afa5, .c0 = 0xffd0c088, .c1 = 0xff8bcbeb, .c2 = 0xffad8eb4 }, // nordic-frost [41]
    .{ .bg = 0xff868600, .inset = 0xffffffff, .panel = 0xffc0c0c0, .raised = 0xffc8d0d4, .header = 0xffb4b4b4, .accent = 0xff800000, .text = 0xff000000, .dim = 0xff080808, .c0 = 0xff808000, .c1 = 0xff008080, .c2 = 0xff845b2b }, // win95-classic [42]
    .{ .bg = 0xffe6ded8, .inset = 0xffffffff, .panel = 0xfff2ece8, .raised = 0xfffcf8f5, .header = 0xffece3dd, .accent = 0xffc55c00, .text = 0xff1c1612, .dim = 0xff5e524a, .c0 = 0xffe5781a, .c1 = 0xff4545d9, .c2 = 0xff149ecc }, // osx-aqua [43]
    .{ .bg = 0xff281b0a, .inset = 0xff201508, .panel = 0xff382711, .raised = 0xff523b1b, .header = 0xff453116, .accent = 0xffffb638, .text = 0xfffff7ee, .dim = 0xffd8c09d, .c0 = 0xffffb638, .c1 = 0xff43b4f0, .c2 = 0xff7ae04c }, // vista-aero [44]
    .{ .bg = 0xff880000, .inset = 0xff550000, .panel = 0xffaa0000, .raised = 0xffbb1400, .header = 0xff770000, .accent = 0xff55ffff, .text = 0xffffffff, .dim = 0xffffc4a8, .c0 = 0xffffff55, .c1 = 0xffff55ff, .c2 = 0xffaaaa00 }, // dos-turbo [45]
    .{ .bg = 0xff994c00, .inset = 0xff663300, .panel = 0xffaa5500, .raised = 0xffb86008, .header = 0xff884400, .accent = 0xff0088ff, .text = 0xffffffff, .dim = 0xffffe4cc, .c0 = 0xff0088ff, .c1 = 0xff44ddff, .c2 = 0xffff99cc }, // amiga-wb [46]
    .{ .bg = 0xffd4d4d4, .inset = 0xfff4f4f4, .panel = 0xffdcdcdc, .raised = 0xffe8e8e8, .header = 0xff34c4e8, .accent = 0xff00c2f2, .text = 0xff101010, .dim = 0xff4a4a4a, .c0 = 0xff00c2f2, .c1 = 0xff4444cc, .c2 = 0xff2b82d9 }, // beos-r5 [47]
    .{ .bg = 0xffc5ced2, .inset = 0xffdce6ea, .panel = 0xffd0dade, .raised = 0xffdee7eb, .header = 0xffc4cfd4, .accent = 0xff2828c4, .text = 0xff151718, .dim = 0xff474e52, .c0 = 0xff2828c4, .c1 = 0xff528f2d, .c2 = 0xff828c2a }, // mpc-tactile [48]
    .{ .bg = 0xff090807, .inset = 0xff060504, .panel = 0xff12100e, .raised = 0xff201c18, .header = 0xff1a1714, .accent = 0xff1a5eff, .text = 0xfff7f5f2, .dim = 0xff9e968d, .c0 = 0xff1a5eff, .c1 = 0xffffdc3d, .c2 = 0xffccc2b8 }, // elektron-oled [49]
    .{ .bg = 0xff18191a, .inset = 0xff101112, .panel = 0xff222426, .raised = 0xff303336, .header = 0xff292b2e, .accent = 0xff1e5af0, .text = 0xffe6eff4, .dim = 0xff96a2ab, .c0 = 0xff283be8, .c1 = 0xffdce6eb, .c2 = 0xff47c2de }, // tr-808-909 [50]
    .{ .bg = 0xffd0ccc8, .inset = 0xffeeebe8, .panel = 0xffe0ddda, .raised = 0xfff0edea, .header = 0xffd8d3cf, .accent = 0xffb85f00, .text = 0xff181614, .dim = 0xff554f4a, .c0 = 0xffb85f00, .c1 = 0xff1495cc, .c2 = 0xff6438c4 }, // eurorack-patch [51]
    .{ .bg = 0xff290d18, .inset = 0xff200911, .panel = 0xff3d1524, .raised = 0xff542033, .header = 0xff481a2b, .accent = 0xffd56aff, .text = 0xffffecf7, .dim = 0xffdba6bf, .c0 = 0xffd56aff, .c1 = 0xffb5f059, .c2 = 0xff9966ff }, // vapor-dreamglass [52]
    .{ .bg = 0xff100b07, .inset = 0xff0b0704, .panel = 0xff1d140d, .raised = 0xff2f2115, .header = 0xff23180f, .accent = 0xffd8f000, .text = 0xfffff6e8, .dim = 0xffbca382, .c0 = 0xffd8f000, .c1 = 0xffff7b9d, .c2 = 0xff54d0ff }, // helix-cryo [53]
};

// ------------------------------------------------------------------ drawing helpers

/// Thumbnail of a workspace: its panels as boxes (0..1 of the card), coloured by kind.
const max_thumb = 40;
const Thumb = struct {
    t: *const tk.Tokens,
    n: u8 = 0,
    r: [max_thumb][4]f32 = undefined,
    ed: [max_thumb]at.Editor = undefined,
    float: [max_thumb]bool = undefined,
    known: bool = true,
};

fn thumbOf(tok: *const tk.Tokens, t: *const at.Tree, live: ?*const View) Thumb {
    var th: Thumb = .{ .t = tok };
    var s: at.Solution = .{};
    var ww: f32 = 1440;
    var hh: f32 = 900;
    if (live) |v| {
        av.solve(v, &s);
        ww = v.w;
        hh = v.h;
    } else t.solve(.{ .w = ww, .h = hh }, null, &s);
    for (t.nodes[0..t.n_nodes], 0..) |*nd, i| {
        if (th.n == max_thumb) break;
        if (!nd.live or !t.isArea(@intCast(i)) or !s.shown[i]) continue;
        const fl = t.floatOf(@intCast(i));
        if (fl != null and t.floats[fl.?].detached) continue;
        const r = s.rect[i];
        if (r.w < 1 or r.h < 1) continue;
        th.r[th.n] = .{ r.x / ww, r.y / hh, r.w / ww, r.h / hh };
        th.ed[th.n] = nd.editor;
        th.float[th.n] = fl != null;
        th.n += 1;
    }
    return th;
}

/// Fill of a panel of kind `e` (thumbnails and the map): bars dark, timelines tinted with the
/// accent, mixers with the modulation colour, lists plain.
pub fn kindColor(t: *const tk.Tokens, e: at.Editor) tk.Rgba {
    return switch (e) {
        .control_bar, .status_bar, .time_ruler, .edit_tools, .cmdline => t.area_header,
        .arrangement, .session, .clip_list, .patterns, .step_seq, .overview => tk.mix(t.surface_inset, t.accent, 0.22),
        .mixer => tk.mix(t.surface_raised, t.modulation, 0.25),
        .device_chain, .clip, .tool, .specimen_lab, .synth_station, .organism, .orbs, .magic, .helix_slice => tk.mix(t.surface_raised, t.state_play, 0.16),
        .browser, .info, .groove_pool, .inspector, .syslog, .history => t.surface_panel,
        else => t.surface_raised,
    };
}

/// What a panel holds, as a few strokes, so a layout reads at a glance: clips on lanes, faders,
/// notes, knobs, step pads, a curve, or lines of a list.
fn sketch(t: *const tk.Tokens, e: *draw.Emitter, ed: at.Editor, r: Rect, clip: Rect) void {
    if (r.w < 6 or r.h < 5) return;
    const ink = tk.withAlpha(t.text_primary, 110);
    const soft = tk.withAlpha(t.text_primary, 55);
    const c = r.intersect(clip);
    const S = struct {
        fn frac(k: usize) f32 { // steady, uneven 0–1
            return @as(f32, @floatFromInt((k * 37 + 11) % 64)) / 64;
        }
        fn many(room: f32, step: f32) usize {
            return @intFromFloat(@max(1, @min(48, room / step)));
        }
    };
    switch (ed) {
        .arrangement, .magic => {
            const cols = [_]tk.Rgba{ t.accent, t.modulation, t.state_play };
            for (0..S.many(r.h, 7)) |k| {
                const y = r.y + @as(f32, @floatFromInt(k)) * 7;
                const a = S.frac(k) * 0.4;
                const m = a + 0.2 + S.frac(k + 5) * 0.25;
                e.rect(.{ .x = r.x + a * r.w, .y = y, .w = (m - a) * r.w, .h = 4 }, tk.withAlpha(cols[k % 3], 200), 1, c);
                e.rect(.{ .x = r.x + (m + 0.03) * r.w, .y = y, .w = (0.97 - m) * r.w * (0.4 + 0.6 * S.frac(k + 9)), .h = 4 }, tk.withAlpha(cols[k % 3], 140), 1, c);
            }
        },
        .mixer, .session => for (0..S.many(r.w, 8)) |k| {
            const x = r.x + @as(f32, @floatFromInt(k)) * 8;
            e.rect(.{ .x = x + 2, .y = r.y, .w = 1, .h = r.h }, soft, 0, c);
            e.rect(.{ .x = x, .y = r.y + r.h * (0.15 + 0.5 * S.frac(k)), .w = 5, .h = 3 }, ink, 1, c);
        },
        .clip => for (0..S.many(r.w, 7)) |k| e.rect(.{ .x = r.x + @as(f32, @floatFromInt(k)) * 7, .y = r.y + S.frac(k * 3) * (r.h - 3), .w = 6, .h = 2 }, tk.withAlpha(t.accent, 200), 0, c),
        .step_seq => for (0..S.many(r.h, 6)) |line| for (0..16) |k| {
            const w = r.w / 16;
            e.rect(.{ .x = r.x + @as(f32, @floatFromInt(k)) * w, .y = r.y + @as(f32, @floatFromInt(line)) * 6, .w = @max(1, w - 1.5), .h = 4 }, if ((k * (line + 2)) % 4 == 0) tk.withAlpha(t.accent, 220) else soft, 0, c);
        },
        .device_chain, .synth_station => for (0..S.many(r.w, 22)) |k| {
            const x = r.x + @as(f32, @floatFromInt(k)) * 22;
            e.rect(.{ .x = x, .y = r.y, .w = 19, .h = r.h }, soft, 1, c);
            for (0..3) |q| e.rect(.{ .x = x + 2 + @as(f32, @floatFromInt(q)) * 5.5, .y = r.y + 3, .w = 4, .h = 4 }, ink, 2, c);
        },
        .tool => {
            e.rect(.{ .x = r.x, .y = r.y + r.h * 0.5, .w = r.w, .h = 1 }, soft, 0, c);
            for (0..S.many(r.w, 2)) |k| {
                const u = @as(f32, @floatFromInt(k)) * 2 / r.w;
                e.rect(.{ .x = r.x + u * r.w, .y = r.y + r.h * (0.5 - 0.28 * @sin(u * 7) * (1 - u * 0.5)), .w = 2, .h = 2 }, tk.withAlpha(t.accent, 220), 1, c);
            }
        },
        .organism, .specimen_lab, .orbs, .helix_slice => for (0..7) |k| {
            const d = (0.16 + 0.2 * S.frac(k)) * @min(r.w, r.h);
            e.rect(.{ .x = r.x + S.frac(k * 5 + 1) * (r.w - d), .y = r.y + S.frac(k * 11 + 3) * (r.h - d), .w = d, .h = d }, tk.withAlpha(if (k % 2 == 0) t.modulation else t.accent, 150), d / 2, c);
        },
        .browser, .patterns, .clip_list, .history, .groove_pool, .info => for (0..S.many(r.h, 5)) |k| e.rect(.{ .x = r.x + (if (k % 4 == 0) @as(f32, 0) else 3), .y = r.y + @as(f32, @floatFromInt(k)) * 5, .w = (r.w - 3) * (0.45 + 0.5 * S.frac(k)), .h = 1.5 }, if (k % 4 == 0) ink else soft, 0, c),
        else => {},
    }
}

fn drawThumb(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const th: *const Thumb = @ptrCast(@alignCast(ctx));
    const t = th.t;
    e.rect(r, t.bg_app, 3, clip);
    if (!th.known) {
        e.rect(.{ .x = r.x + 4, .y = r.y + 4, .w = r.w - 8, .h = r.h - 8 }, t.surface_panel, 2, clip);
        return;
    }
    for (0..th.n) |k| {
        const q = th.r[k];
        const b = Rect{ .x = r.x + q[0] * r.w + 0.5, .y = r.y + q[1] * r.h + 0.5, .w = @max(1, q[2] * r.w - 1), .h = @max(1, q[3] * r.h - 1) };
        if (th.float[k]) e.rect(.{ .x = b.x + 1, .y = b.y + 2, .w = b.w, .h = b.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 110), 1, clip);
        e.rect(b, kindColor(t, th.ed[k]), 1, clip);
        sketch(t, e, th.ed[k], .{ .x = b.x + 3, .y = b.y + 3, .w = b.w - 6, .h = b.h - 6 }, clip);
        if (th.float[k]) e.rect(.{ .x = b.x, .y = b.y, .w = b.w, .h = 1 }, t.text_dim, 0, clip);
    }
}

const SwatchCtx = struct { s: Swatch };
fn drawSwatch(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const s = (@as(*const SwatchCtx, @ptrCast(@alignCast(ctx)))).s;
    // a tiny window in the look's colours: top bar, track column, lanes with clips, bottom panel
    e.rect(r, s.bg, 3, clip);
    const bar_h = @max(3, r.h * 0.14);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = bar_h }, s.header, 3, clip);
    e.rect(.{ .x = r.x + 4, .y = r.y + bar_h * 0.35, .w = r.w * 0.22, .h = @max(1, bar_h * 0.3) }, s.text, 1, clip);
    e.rect(.{ .x = r.x + r.w - 4 - r.w * 0.08, .y = r.y + bar_h * 0.25, .w = r.w * 0.08, .h = bar_h * 0.5 }, s.accent, 1, clip);
    const body_y = r.y + bar_h + 1;
    const panel_h = r.h * 0.26;
    const body_h = r.h - bar_h - 1 - panel_h - 1;
    const col_w = r.w * 0.2;
    e.rect(.{ .x = r.x, .y = body_y, .w = col_w, .h = body_h }, s.panel, 0, clip);
    const lane_h = body_h / 3;
    const clips = [_]u32{ s.c0, s.c1, s.c2 };
    const starts = [_]f32{ 0.04, 0.3, 0.12 };
    const lens = [_]f32{ 0.42, 0.5, 0.62 };
    for (0..3) |k| {
        const ly = body_y + lane_h * @as(f32, @floatFromInt(k));
        e.rect(.{ .x = r.x + 3, .y = ly + lane_h * 0.3, .w = col_w * 0.6, .h = @max(1, lane_h * 0.22) }, s.dim, 0, clip);
        const lx = r.x + col_w + 2 + (r.w - col_w - 4) * starts[k];
        e.rect(.{ .x = lx, .y = ly + 2, .w = (r.w - col_w - 4) * lens[k], .h = @max(2, lane_h - 4) }, clips[k] | 0xff000000, 1, clip);
    }
    e.rect(.{ .x = r.x, .y = body_y + body_h + 1, .w = r.w, .h = panel_h }, s.raised, 3, clip);
    e.rect(.{ .x = r.x + 5, .y = body_y + body_h + 1 + panel_h * 0.3, .w = r.w * 0.3, .h = @max(2, panel_h * 0.4) }, s.inset, 1, clip);
    e.rect(.{ .x = r.x + 5 + r.w * 0.34, .y = body_y + body_h + 1 + panel_h * 0.3, .w = r.w * 0.12, .h = @max(2, panel_h * 0.4) }, s.accent, 1, clip);
}

/// The Specimen looks' cards: a dark field with the look's own mark (no reference art).
const LabCtx = struct { t: *const tk.Tokens, k: u8 };
fn drawLab(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const LabCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    const fields = [_]tk.Rgba{ t.surface_inset, tk.rgba(10, 14, 32, 255), tk.rgba(18, 40, 26, 255), tk.rgba(40, 20, 12, 255) };
    const marks = [_]tk.Rgba{ t.accent, tk.rgba(150, 190, 255, 255), tk.rgba(120, 220, 140, 255), tk.rgba(255, 150, 70, 255) };
    e.rect(r, fields[c.k], 3, clip);
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const u = @min(r.w, r.h);
    switch (c.k) {
        0 => for (0..4) |j| { // rows of knobs
            const fj: f32 = @floatFromInt(j);
            e.rect(.{ .x = r.x + 6 + fj * (r.w - 12) / 4, .y = cy - u * 0.12, .w = (r.w - 12) / 4 - 4, .h = u * 0.24 }, marks[0], 2, clip);
        },
        1 => for (0..3) |j| { // rings
            const fj: f32 = @floatFromInt(j + 1);
            const d = u * 0.22 * fj;
            e.rect(.{ .x = cx - d / 2, .y = cy - d / 2, .w = d, .h = d }, tk.withAlpha(marks[1], 70), d / 2, clip);
        },
        2 => for (0..5) |j| { // stems
            const fj: f32 = @floatFromInt(j);
            const hgt = u * (0.25 + 0.1 * @mod(fj * 1.7, 3));
            e.rect(.{ .x = r.x + 8 + fj * (r.w - 16) / 5, .y = r.y + r.h - 4 - hgt, .w = 3, .h = hgt }, marks[2], 1, clip);
        },
        else => { // a vessel
            e.rect(.{ .x = cx - u * 0.18, .y = cy - u * 0.1, .w = u * 0.36, .h = u * 0.36 }, marks[3], u * 0.18, clip);
            e.rect(.{ .x = cx - u * 0.05, .y = cy - u * 0.32, .w = u * 0.1, .h = u * 0.24 }, marks[3], 1, clip);
        },
    }
}

const Fill = struct { color: tk.Rgba, radius: f32 = 2 };
fn drawFill(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Fill = @ptrCast(@alignCast(ctx));
    e.rect(r, c.color, c.radius, clip);
}

fn heading(k: *vw.LK, t: *const tk.Tokens, text: []const u8, note: []const u8) void {
    k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .cross = .end, .gap = 8 });
    k.text(text, .{ .face = .xs_medium, .color = t.text_primary });
    if (note.len > 0) k.text(note, .{ .face = .micro, .color = t.text_dim });
    k.end();
}

fn chip(v: *View, id: []const u8, idx: ?u32, op: Op, val: u16, label: []const u8, on: bool, w: f32) void {
    const k = &v.lk;
    wg.button(k, &v.tok, vw.LK.Opts{ .id = id, .idx = idx, .tag = .{ .ll = code(op, val) }, .role = "button", .name = label, .states = k.fmt(",\"checked\":{}", .{on}), .actions = "[\"click\"]", .w = if (w > 0) .fixed else .fit, .wv = w, .min_w = 34, .h = .fixed, .hv = 20, .pad = .{ .l = 8, .r = 8 } }, label, on, v.tok.accent);
}

fn cardBorder(v: *const View, on: bool, cursor: bool) ?tk.Rgba {
    if (cursor and v.focus_visible) return v.tok.focus_ring;
    if (on) return v.tok.accent;
    return null;
}

// ------------------------------------------------------------------ parts

fn layoutsPart(v: *View, inner: f32, card_w: f32, one_row: bool) void {
    const k = &v.lk;
    const t = &v.tok;
    const st = &v.ll;
    var eb: [64]av.Entry = undefined;
    const es = av.entries(v, &eb);
    const gap: f32 = 10;
    const cols: usize = if (one_row) es.len + 1 else @max(1, @as(usize, @intFromFloat((inner + gap) / (card_w + gap))));
    if (st.tab == .layouts) st.cols = @intCast(cols);
    const th_h = card_w * 0.62;
    const on_ws = st.ws_from orelse v.ws.active; // not the one being previewed
    var i: usize = 0;
    k.box(.{ .w = .grow, .dir = .column, .gap = gap, .clip = one_row });
    while (i < es.len + 1) {
        k.box(.{ .w = .grow, .gap = gap });
        var c: usize = 0;
        while (c < cols and i < es.len + 1) : ({
            c += 1;
            i += 1;
        }) {
            const cursor = st.tab == .layouts and st.cursor != null and st.cursor.? == i;
            if (i == es.len) { // your own preset
                k.box(.{ .id = "ll.ws_save", .tag = .{ .ll = code(.ws_save, 0) }, .role = "button", .name = "Save as mine", .actions = "[\"click\"]", .dir = .column, .gap = 4, .w = .fixed, .wv = card_w, .pad = .all(3), .radius = 5, .border = cardBorder(v, false, cursor), .border_w = 2 });
                k.box(.{ .w = .grow, .h = .fixed, .hv = th_h, .main = .center, .cross = .center, .bg = t.surface_inset, .radius = 3, .border = t.line_grid_bar });
                k.text("+", .{ .face = .xl, .color = t.text_secondary });
                k.end();
                k.text("Save as mine", .{ .face = .micro, .color = t.text_secondary });
                k.end();
                continue;
            }
            const e = es[i];
            const active = e.open != null and e.open.? == on_ws;
            const th: Thumb = if (e.open) |o| thumbOf(t, &v.ws.list.items[o].tree, if (o == v.ws.active) v else null) else .{ .t = t, .known = false };
            k.box(.{ .id = "ll.ws", .idx = @intCast(i), .tag = .{ .ll = code(.ws, @intCast(i)) }, .role = "button", .name = e.label, .states = k.fmt(",\"checked\":{},\"yours\":{}", .{ active, e.user }), .actions = "[\"click\"]", .dir = .column, .gap = 4, .w = .fixed, .wv = card_w, .pad = .all(3), .radius = 5, .bg = if (active) tk.withAlpha(t.accent, 28) else null, .border = cardBorder(v, active, cursor), .border_w = 2 });
            k.leaf(.{ .w = .grow, .h = .fixed, .hv = th_h, .custom = drawThumb, .custom_ctx = k.keep(Thumb, th) });
            k.box(.{ .w = .grow, .gap = 4, .clip = true });
            k.text(e.label, .{ .face = .micro, .color = if (active) t.text_primary else t.text_secondary });
            if (e.user) k.text("yours", .{ .face = .micro, .color = t.accent });
            k.end();
            if (!one_row) {
                k.box(.{ .w = .grow, .clip = true });
                k.text(if (e.about.len > 0) e.about else " ", .{ .face = .micro, .color = t.text_dim });
                k.end();
            }
            k.end();
        }
        k.end();
        if (one_row) break;
    }
    k.end();
}

const PackChromeCtx = struct {
    sw: [6]tk.Rgba,
    radius: f32,
    screws: bool,
    brackets: bool,
    pill: bool,
};

fn drawPackChrome(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const PackChromeCtx = @ptrCast(@alignCast(ctx));
    const rad = std.math.clamp(c.radius * 0.5, 0, 5);
    // 3-zone mini-chrome bar: bg ground | panel body | inset well + accent trigger pill
    e.rect(r, c.sw[0], rad, clip);
    const body = Rect{ .x = r.x + 1, .y = r.y + 1, .w = @max(2, r.w - 2), .h = @max(2, r.h - 2) };
    e.rect(body, c.sw[1], @max(0, rad - 0.5), clip);
    // Inset display well on the left
    const well_w = @max(10, body.w * 0.44);
    e.rect(.{ .x = body.x + 3, .y = body.y + 2, .w = well_w, .h = @max(2, body.h - 4) }, c.sw[2], @min(rad, 2), clip);
    // Mini text tick inside well
    e.rect(.{ .x = body.x + 5, .y = body.y + body.h * 0.42, .w = well_w * 0.55, .h = 1.5 }, c.sw[4], 0, clip);
    // Accent button / knob badge on the right
    const btn_w: f32 = if (c.pill) 16 else 12;
    const btn_h: f32 = @max(3, body.h - 4);
    const btn_r: f32 = if (c.pill) btn_h * 0.5 else @min(rad, 2);
    e.rect(.{ .x = body.x + body.w - btn_w - 3, .y = body.y + 2, .w = btn_w, .h = btn_h }, c.sw[3], btn_r, clip);
    // Subtle hardware screws or corner brackets hint
    if (c.screws) {
        e.rect(.{ .x = body.x + 1, .y = body.y + 1, .w = 1.5, .h = 1.5 }, c.sw[5], 1, clip);
        e.rect(.{ .x = body.x + body.w - 2.5, .y = body.y + 1, .w = 1.5, .h = 1.5 }, c.sw[5], 1, clip);
    } else if (c.brackets) {
        e.rect(.{ .x = body.x, .y = body.y, .w = 3, .h = 1 }, c.sw[3], 0, clip);
        e.rect(.{ .x = body.x + body.w - 3, .y = body.y + body.h - 1, .w = 3, .h = 1 }, c.sw[3], 0, clip);
    }
}

fn stylePacksPart(v: *View, inner: f32, compact: bool) void {
    const k = &v.lk;
    const t = &v.tok;
    const st = &v.ll;
    const active_id = v.plook.active_pack.slice();

    k.box(.{ .id = "ll.packs", .role = "group", .name = "Style Packs", .w = .grow, .dir = .column, .gap = 4 });
    // Header + category pills + Pair panels toggle
    k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .gap = 5, .cross = .center });
    k.text("Style Packs", .{ .face = .xs_medium, .color = t.text_primary });
    k.leaf(.{ .w = .fixed, .wv = 2 });
    const f_labels = [_][]const u8{ "All", "OS Era", "Hardware", "Mood" };
    for (f_labels, 0..) |lbl, fi| {
        chip(v, "ll.pack_cat", @intCast(fi), .pack_cat, @intCast(fi), lbl, st.pack_cat == fi, 0);
    }
    k.leaf(.{ .w = .grow });
    chip(v, "ll.pack_pairings", null, .pack_pairings, 0, if (v.plook.pair_panels) "Pair panels \u{2713}" else "Pair panels", v.plook.pair_panels, 0);
    k.end();

    // Filter packs
    var idx_buf: [sp.packs.len]usize = undefined;
    var n_vis: usize = 0;
    for (sp.packs, 0..) |pk, pi| {
        const want = st.pack_cat == 0 or (@as(u8, @intFromEnum(pk.category)) + 1 == st.pack_cat);
        if (want) {
            idx_buf[n_vis] = pi;
            n_vis += 1;
        }
    }

    const gap: f32 = 5;
    const target_cols: usize = if (st.pack_cat == 0) 8 else @max(4, @min(n_vis, 6));
    const card_w = @floor((inner - gap * @as(f32, @floatFromInt(target_cols - 1))) / @as(f32, @floatFromInt(target_cols)));
    const bar_h: f32 = if (compact) 10 else 12;
    var vi: usize = 0;
    while (vi < n_vis) {
        k.box(.{ .w = .grow, .gap = gap });
        var c: usize = 0;
        while (c < target_cols and vi < n_vis) : ({
            c += 1;
            vi += 1;
        }) {
            const pi = idx_buf[vi];
            const pk = &sp.packs[pi];
            const on = active_id.len > 0 and std.mem.eql(u8, active_id, pk.id);
            k.box(.{
                .id = "ll.pack",
                .idx = @intCast(pi),
                .tag = .{ .ll = code(.pack, @intCast(pi)) },
                .role = "button",
                .name = pk.label,
                .states = k.fmt(",\"checked\":{},\"pack\":\"{s}\",\"cat\":\"{s}\"", .{ on, pk.id, pk.category.label() }),
                .actions = "[\"click\"]",
                .dir = .column,
                .gap = 2,
                .w = .fixed,
                .wv = card_w,
                .pad = .all(3),
                .radius = 4,
                .bg = if (on) tk.withAlpha(t.accent, 30) else tk.withAlpha(t.surface_inset, 140),
                .border = if (on) t.accent else t.line_grid_bar,
                .border_w = if (on) 2 else 1,
            });
            k.leaf(.{
                .w = .grow,
                .h = .fixed,
                .hv = bar_h,
                .custom = drawPackChrome,
                .custom_ctx = k.keep(PackChromeCtx, .{
                    .sw = pk.swatch,
                    .radius = pk.style.radius orelse 2,
                    .screws = pk.style.screws orelse false,
                    .brackets = pk.style.brackets orelse false,
                    .pill = pk.style.button == .pill or pk.style.button == .gel,
                }),
            });
            k.box(.{ .w = .grow, .clip = true });
            k.text(pk.label, .{ .face = .micro, .color = if (on) t.text_primary else t.text_secondary });
            k.end();
            if (!compact) {
                k.box(.{ .w = .grow, .clip = true });
                k.text(pk.category.label(), .{ .face = .micro, .color = t.text_dim });
                k.end();
            }
            k.end();
        }
        k.end();
    }
    k.end();
}

fn looksFilterRow(v: *View) void {
    const k = &v.lk;
    const st = &v.ll;
    const cats = [_]Category{ .all, .studio, .retro, .hardware, .light, .cyber, .atmospheric, .minimal };
    k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 5, .cross = .center });
    for (cats) |cat| {
        chip(v, "ll.cat", @intFromEnum(cat), .cat, @intFromEnum(cat), cat.label(), st.cat == cat, 0);
    }
    k.leaf(.{ .w = .grow });
    const cust_lab = if (v.plook.style.isEmpty()) "Customize \u{2192}" else "Customize \u{2022} \u{2192}";
    chip(v, "ll.go_customize", null, .tab, @intFromEnum(Tab.customize), cust_lab, !v.plook.style.isEmpty(), 0);
    k.end();
}

fn looksPart(v: *View, inner: f32, card_w: f32, max_rows: usize) void {
    const k = &v.lk;
    const t = &v.tok;
    const st = &v.ll;
    const gap: f32 = 5;
    const cols: usize = @max(1, @as(usize, @intFromFloat((inner + gap) / (card_w + gap))));
    if (st.tab == .looks) st.cols = @intCast(cols);
    const cl = sm.currentLook(v);
    const sw_h = card_w * 0.42;
    // Collect filtered theme indices (all themes when st.cat == .all or in sheet/map mode)
    var idx_buf: [sm.themes.len]usize = undefined;
    var n_vis: usize = 0;
    const use_filter = st.variant == .tabs and st.tab == .looks and st.cat != .all;
    for (sm.themes, 0..) |th, ti| {
        if (!use_filter or categoryOf(th.id) == st.cat) {
            idx_buf[n_vis] = ti;
            n_vis += 1;
        }
    }
    var vi: usize = 0;
    var rows: usize = 0;
    k.box(.{ .w = .grow, .dir = .column, .gap = gap });
    while (vi < n_vis and rows < max_rows) : (rows += 1) {
        k.box(.{ .w = .grow, .gap = gap });
        var c: usize = 0;
        while (c < cols and vi < n_vis) : ({
            c += 1;
            vi += 1;
        }) {
            const i = idx_buf[vi];
            const on = cl != null and cl.? == i;
            const cursor = st.tab == .looks and st.cursor != null and st.cursor.? == i;
            k.box(.{ .id = "ll.look", .idx = @intCast(i), .tag = .{ .ll = code(.look, @intCast(i)) }, .role = "button", .name = sm.themes[i].label, .states = k.fmt(",\"checked\":{},\"look\":\"{s}\"", .{ on, sm.themes[i].id }), .actions = "[\"click\"]", .dir = .column, .gap = 2, .w = .fixed, .wv = card_w, .pad = .all(3), .radius = 4, .bg = if (on) tk.withAlpha(t.accent, 28) else null, .border = cardBorder(v, on, cursor), .border_w = 2 });
            k.leaf(.{ .w = .grow, .h = .fixed, .hv = sw_h, .custom = drawSwatch, .custom_ctx = k.keep(SwatchCtx, .{ .s = swatches[i] }) });
            k.box(.{ .w = .grow, .clip = true });
            k.text(sm.themes[i].label, .{ .face = .micro, .color = if (on) t.text_primary else t.text_secondary });
            k.end();
            k.end();
        }
        k.end();
    }
    k.end();
}

/// One labelled picture to click.
fn tile(v: *View, id: []const u8, idx: u32, c: u32, name: []const u8, extra: []const u8, sw: Swatch, colours: bool, on: bool, cursor: bool, w: f32, h: f32, label: bool) void {
    const k = &v.lk;
    const t = &v.tok;
    k.box(.{ .id = id, .idx = idx, .tag = .{ .ll = c }, .role = "button", .name = name, .states = k.fmt(",\"checked\":{},\"look\":\"{s}\"", .{ on, extra }), .actions = "[\"click\"]", .dir = .column, .gap = 2, .w = .fixed, .wv = w, .pad = .all(2), .radius = 4, .border = cardBorder(v, on, cursor), .border_w = if (on) 2 else 1 });
    k.leaf(.{ .w = .grow, .h = .fixed, .hv = h, .custom = if (colours) drawColours else drawSwatch, .custom_ctx = k.keep(SwatchCtx, .{ .s = sw }) });
    if (label) {
        k.box(.{ .w = .grow, .clip = true });
        k.text(name, .{ .face = .micro, .color = if (on) t.text_primary else t.text_secondary });
        k.end();
    }
    k.end();
}

/// Every palette as tiles: the looks' colours, then the user's own.
fn colourTiles(v: *View, id: []const u8, op: Op, cur: []const u8, w: f32, cw: f32, h: f32, label: bool) void {
    const k = &v.lk;
    const gap: f32 = 4;
    const per: usize = @max(1, @as(usize, @intFromFloat((w + gap) / (cw + gap))));
    const total = sm.themes.len + v.plook.n_own;
    var i: usize = 0;
    while (i < total) {
        k.box(.{ .w = .grow, .gap = gap });
        var c: usize = 0;
        while (c < per and i < total) : ({
            c += 1;
            i += 1;
        }) {
            const val: u16 = @intCast(i + 1);
            const pid = palId(v, val);
            const mine = i >= sm.themes.len;
            const sw = if (!mine) swatches[i] else if (plooks.tokens(v, "studio-dark", pid)) |x| swatchOf(x) else swatches[0];
            tile(v, id, val, code(op, val), if (mine) k.fmt("{s}", .{plooks.ownLabel(v, pid).?}) else sm.themes[i].label, pid, sw, true, std.mem.eql(u8, cur, pid), false, cw, h, label);
        }
        k.end();
    }
}

/// D196: the app's colours, apart from its look; and your own.
fn coloursPart(v: *View, inner: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    const cur = v.plook.pal.slice();
    k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .cross = .center, .gap = 8 });
    k.text("Colours", .{ .face = .xs_medium, .color = t.text_primary });
    chip(v, "ll.pal", 0, .pal, 0, "The look's own", cur.len == 0, 0);
    k.leaf(.{ .w = .grow });
    if (cur.len > 0 and plooks.ownLabel(v, cur) != null and v.plook.draft == null) chip(v, "ll.own_delete", null, .own_delete, 0, "Delete these colours", false, 0);
    if (v.plook.draft == null) chip(v, "ll.own_new", null, .own_new, 0, "Make your own…", false, 0);
    k.end();
    if (v.plook.draft != null) return ownEditor(v, inner);
    k.box(.{ .w = .grow, .dir = .column, .gap = 3 });
    colourTiles(v, "ll.pal", .pal, cur, inner, 74, 11, true);
    k.end();
}

/// App-wide feel: glass and menu style (D187, D81).
fn feelRow(v: *View) void {
    const k = &v.lk;
    const t = &v.tok;
    k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 6, .cross = .center });
    k.box(.{ .w = .fixed, .wv = 64, .cross = .center });
    k.text("Glass", .{ .face = .xs_medium, .color = t.text_secondary });
    k.end();
    chip(v, "ll.glass_app", 1, .glass_app, 1, "Clear", !v.glass_off, 0);
    chip(v, "ll.glass_app", 0, .glass_app, 0, "Solid", v.glass_off, 0);
    k.leaf(.{ .w = .fixed, .wv = 18 });
    k.box(.{ .w = .fixed, .wv = 92, .cross = .center });
    k.text("Right-click", .{ .face = .xs_medium, .color = t.text_secondary });
    k.end();
    chip(v, "ll.menus", 0, .menus, 0, "List", v.ctx.pref == .list, 0);
    chip(v, "ll.menus", 1, .menus, 1, "Radial", v.ctx.pref == .radial, 0);
    k.end();
}

fn labLooksRow(v: *View, card_w: f32, sel_lab: bool) void {
    const k = &v.lk;
    const t = &v.tok;
    const cur: ?usize = if (v.lab.proto == 0) 0 else @as(usize, @import("specimen_proto.zig").lookOf(v.lab.proto)) + 1;
    k.box(.{ .w = .grow, .gap = 8 });
    for (lab_looks, 0..) |name, i| {
        const on = sel_lab and cur != null and cur.? == i;
        k.box(.{ .id = "ll.lab_look", .idx = @intCast(i), .tag = .{ .ll = code(.lab_look, @intCast(i)) }, .role = "button", .name = name, .states = k.fmt(",\"checked\":{}", .{on}), .actions = "[\"click\"]", .dir = .column, .gap = 3, .w = .fixed, .wv = card_w, .pad = .all(3), .radius = 5, .border = cardBorder(v, on, false), .border_w = 2 });
        k.leaf(.{ .w = .grow, .h = .fixed, .hv = card_w * 0.5, .custom = drawLab, .custom_ctx = k.keep(LabCtx, .{ .t = t, .k = @intCast(i) }) });
        k.text(name, .{ .face = .micro, .color = if (on) t.text_primary else t.text_secondary });
        k.end();
    }
    k.end();
}

const MapCell = struct { t: *const tk.Tokens, e: at.Editor, float: bool };
fn drawCell(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MapCell = @ptrCast(@alignCast(ctx));
    if (c.float) e.rect(.{ .x = r.x + 2, .y = r.y + 3, .w = r.w, .h = r.h }, tk.withAlpha(tk.rgba(0, 0, 0, 255), 110), 2, clip);
    e.rect(r, kindColor(c.t, c.e), 2, clip);
}

fn mapPart(v: *View, mw: f32, mh: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    const st = &v.ll;
    const tr = av.tree(v);
    var s: at.Solution = .{};
    av.solve(v, &s);
    var b: [at.max_nodes]u16 = undefined;
    const ps = panels(v, &b);
    st.cols = 1;
    const hover_to: u16 = if (st.drag != nil) switch (v.hitTest(v.pointer[0], v.pointer[1])) {
        .ll => |c| if (opOf(c) == .panel) valOf(c) else nil,
        else => nil,
    } else nil;
    k.box(.{ .id = "ll.map", .role = "group", .name = "Panel map", .w = .fixed, .wv = mw, .h = .fixed, .hv = mh, .bg = t.bg_app, .radius = 4 });
    for (ps, 0..) |i, j| {
        const fl = tr.floatOf(i);
        const detached = fl != null and tr.floats[fl.?].detached;
        var r = s.rect[i];
        if (detached) r = .{ .x = v.w - 220 - 10 * @as(f32, @floatFromInt(j % 4)), .y = 40, .w = 200, .h = 120 }; // shown as a small card at the top right
        const x = r.x / v.w * mw;
        const y = r.y / v.h * mh;
        const w = @max(10, r.w / v.w * mw - 2);
        const h = @max(8, r.h / v.h * mh - 2);
        const ed = tr.nodes[i].editor;
        const on = i == st.sel;
        const target = i == hover_to and st.drag != nil and hover_to != st.drag;
        k.box(.{
            .id = "ll.panel",
            .idx = i,
            .tag = .{ .ll = code(.panel, i) },
            .role = "button",
            .name = ed.label(),
            .states = k.fmt(",\"selected\":{},\"place\":\"{s}\",\"glass\":\"{t}\"", .{ on, ([_][]const u8{ "docked", "floating", "window" })[placeOf(v, i)], tr.nodes[i].glass }),
            .actions = "[\"click\",\"drag\"]",
            .w = .fixed,
            .wv = w,
            .h = .fixed,
            .hv = h,
            .main = .center,
            .cross = .center,
            .clip = true,
            .border = if (target) t.focus_ring else if (on) t.accent else null,
            .border_w = 2,
            .custom = drawCell,
            .custom_ctx = k.keep(MapCell, .{ .t = plooks.of(v, i), .e = ed, .float = fl != null }),
            .floating = .{ .offset = .{ x + 1, y + 1 }, .z = if (fl != null) 23 else 22 },
        });
        if (w > 40 and h > 12) k.text(if (detached) k.fmt("{s} (window)", .{ed.label()}) else ed.label(), .{ .face = .micro, .color = plooks.of(v, i).text_primary });
        k.end();
    }
    k.end();
}

fn row(k: *vw.LK, t: *const tk.Tokens, label: []const u8) void {
    k.box(.{ .w = .grow, .h = .fit, .gap = 6, .cross = .center });
    k.box(.{ .w = .fixed, .wv = 58, .h = .fixed, .hv = 20, .cross = .center });
    k.text(label, .{ .face = .xs_medium, .color = t.text_secondary });
    k.end();
}

fn inspector(v: *View, w: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    const st = &v.ll;
    k.box(.{ .id = "ll.inspector", .role = "group", .name = "Panel", .w = .fixed, .wv = w, .dir = .column, .gap = 6 });
    defer k.end();
    if (!validArea(v, st.sel)) {
        k.text("Click a panel in the map", .{ .face = .xs_medium, .color = t.text_dim });
        return;
    }
    const nd = &av.tree(v).nodes[st.sel];
    k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .cross = .center, .gap = 6 });
    k.text(nd.editor.label(), .{ .face = .sm, .color = t.text_primary });
    k.text("panel", .{ .face = .micro, .color = t.text_dim });
    k.end();
    // view: the common ones, then every view
    row(k, t, "View");
    {
        k.box(.{ .w = .grow, .dir = .column, .gap = 4 });
        const list: []const at.Editor = if (st.more_views) at.Editor.choosable[0 .. at.Editor.choosable.len - 1] else &common_views;
        const per: usize = @max(1, @as(usize, @intFromFloat((w - 64 + 4) / 92)));
        var i: usize = 0;
        while (i < list.len) {
            k.box(.{ .w = .grow, .gap = 4 });
            var c: usize = 0;
            while (c < per and i < list.len) : ({
                c += 1;
                i += 1;
            }) chip(v, "ll.view", @intFromEnum(list[i]), .view, @intFromEnum(list[i]), list[i].label(), nd.editor == list[i], 88);
            k.end();
        }
        chip(v, "ll.more", null, .more, 0, if (st.more_views) "Fewer views" else "More views…", false, 88);
        k.end();
    }
    k.end();
    row(k, t, "Size");
    for (cm.densities, 0..) |d, i| chip(v, "ll.size", @intCast(i), .size, @intCast(i), d.label, sizeIndex(nd.zoom) == i, 0);
    k.end();
    const place = placeOf(v, st.sel);
    row(k, t, "Place");
    chip(v, "ll.place", 0, .place, 0, "Docked", place == 0, 0);
    chip(v, "ll.place", 1, .place, 1, "Floating", place == 1, 0);
    chip(v, "ll.place", 2, .place, 2, "Own window", place == 2, 0);
    k.end();
    row(k, t, "Glass");
    chip(v, "ll.glass", 0, .glass, 0, "Auto", nd.glass == .auto, 0);
    chip(v, "ll.glass", 1, .glass, 1, "Clear", nd.glass == .clear, 0);
    chip(v, "ll.glass", 2, .glass, 2, "Solid", nd.glass == .solid, 0);
    k.end();
    if (place == 0) {
        k.box(.{ .w = .grow, .pad = .{ .l = 64 } });
        k.text("glass shows when the panel floats", .{ .face = .micro, .color = t.text_dim });
        k.end();
    }
    if (nd.editor == .specimen_lab) {
        row(k, t, "Specimen");
        labLooksRow(v, @min(66, (w - 90) / 4), true);
        k.end();
    }
    panelLook(v, nd, w);
    row(k, t, "Panel");
    chip(v, "ll.split", 0, .split, 0, "Split right", false, 0);
    chip(v, "ll.split", 1, .split, 1, "Split below", false, 0);
    chip(v, "ll.remove", null, .remove, 0, "Remove", false, 0);
    k.end();
}

/// The index of a look id in the lists (null: not one of them).
pub fn lookIndex(id: []const u8) ?usize {
    for (sm.themes, 0..) |x, i| if (std.mem.eql(u8, x.id, id)) return i;
    return null;
}

/// D196: the panel's look, or its colours: "same as the app" and every one as a labelled picture.
fn panelLook(v: *View, nd: *const at.Node, w: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    const st = &v.ll;
    const small = v.h < 760;
    k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 6, .cross = .center });
    chip(v, "ll.seg", 0, .seg, 0, "Look", !st.colours, 56);
    chip(v, "ll.seg", 1, .seg, 1, "Colours", st.colours, 64);
    k.leaf(.{ .w = .fixed, .wv = 8 });
    const cur = if (st.colours) nd.palette.slice() else nd.look.slice();
    chip(v, if (st.colours) "ll.panel_pal" else "ll.panel_look", 0, if (st.colours) .panel_pal else .panel_look, 0, if (st.colours) "The look's own" else "Same as app", cur.len == 0, 0);
    // the tile under the pointer in full (small windows cut the longer names), else what is set
    const at_hand: []const u8 = switch (v.hover) {
        .ll => |c| if ((opOf(c) == .panel_look or opOf(c) == .panel_pal) and valOf(c) > 0) palId(v, valOf(c)) else cur,
        else => cur,
    };
    if (at_hand.len > 0) k.text(if (lookIndex(at_hand)) |i| sm.themes[i].label else k.fmt("{s}", .{plooks.ownLabel(v, at_hand) orelse at_hand}), .{ .face = .xs_medium, .color = t.text_primary });
    k.end();
    const per: f32 = if (small) 6 else 4;
    const cw = @floor((w - 4 * (per - 1)) / per);
    const h: f32 = if (small) 12 else 24;
    k.box(.{ .w = .grow, .dir = .column, .gap = 3 });
    if (st.colours) colourTiles(v, "ll.panel_pal", .panel_pal, cur, w, cw, if (small) 12 else 16, true) else {
        var i: usize = 0;
        while (i < sm.themes.len) {
            k.box(.{ .w = .grow, .gap = 4 });
            var c: usize = 0;
            while (c < @as(usize, @intFromFloat(per)) and i < sm.themes.len) : ({
                c += 1;
                i += 1;
            }) tile(v, "ll.panel_look", @intCast(i + 1), code(.panel_look, @intCast(i + 1)), sm.themes[i].label, sm.themes[i].id, swatches[i], false, std.mem.eql(u8, cur, sm.themes[i].id), false, cw, h, true);
            k.end();
        }
    }
    k.end();
}

/// A palette: its panel colour with the accent, the text and two clip colours.
fn drawColours(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const s = (@as(*const SwatchCtx, @ptrCast(@alignCast(ctx)))).s;
    e.rect(r, s.bg | 0xff000000, 3, clip);
    e.rect(.{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = r.h - 2 }, s.panel, 2, clip);
    const cs = [_]u32{ s.accent, s.text, s.c0, s.c1 };
    const w = (r.w - 6) / cs.len;
    for (cs, 0..) |c, j| e.rect(.{ .x = r.x + 3 + w * @as(f32, @floatFromInt(j)), .y = r.y + 4, .w = w - 1, .h = r.h - 8 }, c | 0xff000000, 1, clip);
}

fn panelsPart(v: *View, inner: f32, map_h: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    const insp_w: f32 = @min(380, @max(300, inner * 0.42));
    const mw = inner - insp_w - 16;
    const mh = @min(map_h, mw * v.h / @max(1, v.w));
    k.box(.{ .w = .grow, .gap = 16 });
    k.box(.{ .w = .fixed, .wv = mw, .dir = .column, .gap = 4 });
    mapPart(v, mw, mh);
    k.text("Click a panel to set it up \u{00b7} drag one onto another to swap them", .{ .face = .micro, .color = t.text_dim });
    if (v.focus_visible) k.text("Keys: arrows pick a panel \u{00b7} V view \u{00b7} F float \u{00b7} G glass \u{00b7} S size", .{ .face = .micro, .color = t.text_dim });
    k.end();
    inspector(v, insp_w);
    k.end();
}

// ------------------------------------------------------------------ D204 Zen + Blender Customize Studio

const ZenPadCtx = struct { hue: f32, lit: f32, border: tk.Rgba, ring: tk.Rgba };

fn drawZenPad(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const ZenPadCtx = @ptrCast(@alignCast(ctx));
    const cols: usize = 36;
    const rows: usize = 12;
    const cw = r.w / @as(f32, @floatFromInt(cols));
    const ch = r.h / @as(f32, @floatFromInt(rows));
    const ic = r.intersect(clip);
    for (0..rows) |ry| {
        const l = 0.82 - (@as(f32, @floatFromInt(ry)) + 0.5) / @as(f32, @floatFromInt(rows)) * 0.64;
        for (0..cols) |rx| {
            const h = (@as(f32, @floatFromInt(rx)) + 0.5) / @as(f32, @floatFromInt(cols)) * 360.0;
            const col = theme.colorAt(h, 0.78, l);
            e.rect(.{ .x = r.x + @as(f32, @floatFromInt(rx)) * cw, .y = r.y + @as(f32, @floatFromInt(ry)) * ch, .w = cw + 0.6, .h = ch + 0.6 }, col, 0, ic);
        }
    }
    // Crisp 1pt border
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, c.border, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, c.border, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, c.border, 0, clip);
    e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, c.border, 0, clip);
    // Live crosshair ring at (hue, lit)
    const u = std.math.clamp(c.hue / 360.0, 0, 1);
    const vy = std.math.clamp((0.82 - c.lit) / 0.64, 0, 1);
    const cx = r.x + u * r.w;
    const cy = r.y + vy * r.h;
    e.rect(.{ .x = cx - 6, .y = cy - 6, .w = 12, .h = 12 }, tk.rgba(0, 0, 0, 190), 6, clip);
    e.rect(.{ .x = cx - 5, .y = cy - 5, .w = 10, .h = 10 }, c.ring, 5, clip);
    e.rect(.{ .x = cx - 3, .y = cy - 3, .w = 6, .h = 6 }, theme.colorAt(c.hue, 0.78, c.lit), 3, clip);
}

const SliderCtx = struct { frac: f32, def_frac: f32, well: tk.Rgba, fill: tk.Rgba, border: tk.Rgba, knob: tk.Rgba };

fn drawSlider(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const SliderCtx = @ptrCast(@alignCast(ctx));
    const t_h: f32 = 8;
    const ty = r.y + @round((r.h - t_h) / 2);
    e.rect(.{ .x = r.x, .y = ty, .w = r.w, .h = t_h }, c.well, 3, clip);
    const f = std.math.clamp(c.frac, 0, 1);
    const df = std.math.clamp(c.def_frac, 0, 1);
    const x0 = r.x + @min(f, df) * r.w;
    const x1 = r.x + @max(f, df) * r.w;
    if (x1 - x0 > 1) e.rect(.{ .x = x0, .y = ty, .w = x1 - x0, .h = t_h }, c.fill, 2, clip);
    // Center/default notch tick
    e.rect(.{ .x = r.x + df * r.w - 0.5, .y = ty - 2, .w = 1, .h = t_h + 4 }, c.border, 0, clip);
    // Thumb pill
    const kx = std.math.clamp(r.x + f * r.w - 4, r.x, r.x + r.w - 8);
    e.rect(.{ .x = kx, .y = r.y + 2, .w = 8, .h = r.h - 4 }, c.knob, 3, clip);
}

fn zenSliderRow(v: *View, idx: u8, label: []const u8, frac: f32, def_frac: f32, val_txt: []const u8) void {
    const k = &v.lk;
    const t = &v.tok;
    k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .gap = 6, .cross = .center });
    k.box(.{ .w = .fixed, .wv = 82, .cross = .center });
    k.text(label, .{ .face = .micro, .color = t.text_secondary });
    k.end();
    k.leaf(.{
        .id = "ll.zen_slider",
        .idx = idx,
        .tag = .{ .ll = code(.zen_slider, idx) },
        .role = "slider",
        .name = label,
        .actions = "[\"click\",\"drag\"]",
        .w = .grow,
        .h = .fixed,
        .hv = 18,
        .custom = drawSlider,
        .custom_ctx = k.keep(SliderCtx, .{ .frac = frac, .def_frac = def_frac, .well = t.surface_inset, .fill = t.accent, .border = t.line_grid_bar, .knob = t.text_primary }),
    });
    k.box(.{ .w = .fixed, .wv = 46, .main = .end, .cross = .center });
    k.text(val_txt, .{ .face = .micro, .color = t.text_primary });
    k.end();
    k.end();
}

fn styleRow(v: *View, label: []const u8) void {
    const k = &v.lk;
    const t = &v.tok;
    k.box(.{ .w = .grow, .h = .fit, .gap = 4, .cross = .center });
    k.box(.{ .w = .fixed, .wv = 66, .h = .fixed, .hv = 20, .cross = .center });
    k.text(label, .{ .face = .micro, .color = t.text_secondary });
    k.end();
}

fn customizePart(v: *View, inner: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    const st = &v.ll;
    const o = v.plook.style;
    const left_w: f32 = @floor((inner - 18) * 0.46);
    const right_w: f32 = inner - left_w - 18;

    k.box(.{ .id = "ll.customize", .role = "group", .name = "Style Studio", .w = .grow, .gap = 18 });

    // ---- LEFT COLUMN: Zen Browser Color & Atmosphere Lab ----
    k.box(.{ .w = .fixed, .wv = left_w, .dir = .column, .gap = 7 });
    heading(k, t, "Color & Atmosphere", "drag the pad or double-click any slider to reset");

    // Target selector (Ambient Tint vs Accent vs Clear)
    k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 5, .cross = .center });
    chip(v, "ll.zen_target", 0, .zen_target, 0, "Ambient Tint", st.zen_target == 0, 0);
    chip(v, "ll.zen_target", 1, .zen_target, 1, "Accent", st.zen_target == 1, 0);
    k.leaf(.{ .w = .grow });
    if ((st.zen_target == 0 and o.tint_color != 0 and o.tint_strength > 0.005) or (st.zen_target == 1 and o.accent_color != 0)) {
        chip(v, "ll.zen_clear", null, .zen_target, 2, "Clear", false, 0);
    }
    k.end();

    // Interactive 2D Zen Color Pad
    k.leaf(.{
        .id = "ll.zen_pad",
        .tag = .{ .ll = code(.zen_pad, 0) },
        .role = "slider",
        .name = "Color pad",
        .actions = "[\"click\",\"drag\"]",
        .w = .grow,
        .h = .fixed,
        .hv = 112,
        .custom = drawZenPad,
        .custom_ctx = k.keep(ZenPadCtx, .{ .hue = st.zen_hue, .lit = st.zen_lit, .border = t.line_grid_bar, .ring = tk.rgba(255, 255, 255, 240) }),
    });

    // 12 Curated Zen Mood Dots
    k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .gap = 5, .cross = .center });
    const dot_w = @floor((left_w - 5 * (zen_dots.len - 1)) / zen_dots.len);
    for (zen_dots, 0..) |d, di| {
        const dc = theme.colorAt(d.h, d.s, d.l);
        k.leaf(.{
            .id = "ll.zen_dot",
            .idx = @intCast(di),
            .tag = .{ .ll = code(.zen_dot, @intCast(di)) },
            .role = "button",
            .name = d.label,
            .actions = "[\"click\"]",
            .w = .fixed,
            .wv = dot_w,
            .h = .fixed,
            .hv = 16,
            .custom = drawFill,
            .custom_ctx = k.keep(Fill, .{ .color = dc, .radius = 8 }),
        });
    }
    k.end();

    // 7 Live Transform & Atmosphere Sliders (drag, or double-click to reset)
    const glow_v = o.glow orelse t.look.glow;
    const rad_v = o.radius orelse t.radius_sm;
    zenSliderRow(v, 0, "Ambient Tint", o.tint_strength / 0.45, 0.0, k.fmt("{d:.0}%", .{o.tint_strength * 100.0}));
    zenSliderRow(v, 1, "Hue Shift", (o.hue + 180.0) / 360.0, 0.5, k.fmt("{d:.0}\u{00b0}", .{o.hue}));
    zenSliderRow(v, 2, "Saturation", o.saturation / 2.0, 0.5, k.fmt("{d:.0}%", .{o.saturation * 100.0}));
    zenSliderRow(v, 3, "Lightness", (o.lightness + 0.35) / 0.70, 0.5, k.fmt("{d:.0}%", .{o.lightness * 100.0}));
    zenSliderRow(v, 4, "Contrast", (o.contrast - 0.60) / 1.00, 0.4, k.fmt("{d:.0}%", .{o.contrast * 100.0}));
    zenSliderRow(v, 5, "Glow", glow_v / 1.50, 0.0, k.fmt("{d:.0}%", .{glow_v * 100.0}));
    zenSliderRow(v, 6, "Corner Radius", rad_v / 12.0, 2.0 / 12.0, k.fmt("{d:.0} pt", .{rad_v}));

    // Live contrast guard & save/reset actions
    const cr = theme.contrast(t.text_primary, theme.textGrounds(t)[1]);
    k.box(.{ .w = .grow, .h = .fixed, .hv = 24, .gap = 6, .cross = .center });
    k.text(k.fmt("Contrast {d:.1}:1 \u{2713}", .{cr}), .{ .face = .micro, .color = if (cr >= 4.5) t.state_play else t.state_warn });
    k.leaf(.{ .w = .grow });
    chip(v, "ll.style_save_pal", null, .style_save_pal, 0, "Save palette", false, 0);
    if (!o.isEmpty()) chip(v, "ll.style_reset", null, .style_reset, 0, "Reset style", false, 0);
    k.end();

    k.end(); // end left column

    // ---- RIGHT COLUMN: Blender Preferences Widget & Chrome Studio ----
    k.box(.{ .w = .fixed, .wv = right_w, .dir = .column, .gap = 6 });
    heading(k, t, "Widgets & Chrome", "override button types, corners, frames, knobs and readouts live");

    // 1. Button Styles (two tidy rows: Theme + 7 distinct button chrome types!)
    styleRow(v, "Buttons");
    k.box(.{ .w = .grow, .dir = .column, .gap = 4 });
    k.box(.{ .w = .grow, .gap = 4 });
    chip(v, "ll.style_btn", 0, .style_btn, 0, "Theme", o.button == null, 0);
    chip(v, "ll.style_btn", 1, .style_btn, 1, "Flat", o.button == .flat, 0);
    chip(v, "ll.style_btn", 2, .style_btn, 2, "Tinted", o.button == .tinted, 0);
    chip(v, "ll.style_btn", 3, .style_btn, 3, "Outline", o.button == .outline, 0);
    k.end();
    k.box(.{ .w = .grow, .gap = 4 });
    chip(v, "ll.style_btn", 4, .style_btn, 4, "3D Bevel", o.button == .bevel, 0);
    chip(v, "ll.style_btn", 5, .style_btn, 5, "Pill", o.button == .pill, 0);
    chip(v, "ll.style_btn", 6, .style_btn, 6, "Chamfer", o.button == .chamfer, 0);
    chip(v, "ll.style_btn", 7, .style_btn, 7, "Gel", o.button == .gel, 0);
    k.end();
    k.end();
    k.end();

    // 2. Corners
    styleRow(v, "Corners");
    chip(v, "ll.style_corner", 0, .style_corner, 0, "Theme", o.corner == null, 0);
    chip(v, "ll.style_corner", 1, .style_corner, 1, "Square", o.corner == .square, 0);
    chip(v, "ll.style_corner", 2, .style_corner, 2, "Round", o.corner == .round, 0);
    chip(v, "ll.style_corner", 3, .style_corner, 3, "Chamfer", o.corner == .chamfer, 0);
    k.end();

    // 3. Frames + Hardware details
    styleRow(v, "Frames");
    chip(v, "ll.style_frame", 0, .style_frame, 0, "Theme", o.frame == null, 0);
    chip(v, "ll.style_frame", 1, .style_frame, 1, "None", o.frame == .none, 0);
    chip(v, "ll.style_frame", 2, .style_frame, 2, "Line", o.frame == .line, 0);
    chip(v, "ll.style_frame", 3, .style_frame, 3, "Rim", o.frame == .rim, 0);
    const br_on = o.brackets orelse (t.look.shape[@intFromEnum(lk.Class.device)].brackets > 0);
    const sc_on = o.screws orelse t.look.shape[@intFromEnum(lk.Class.device)].screws;
    chip(v, "ll.style_brackets", null, .style_brackets, 0, "Brackets", br_on, 0);
    chip(v, "ll.style_screws", null, .style_screws, 0, "Screws", sc_on, 0);
    k.end();

    // 4. Knobs
    styleRow(v, "Knobs");
    k.box(.{ .w = .grow, .dir = .column, .gap = 4 });
    k.box(.{ .w = .grow, .gap = 4 });
    chip(v, "ll.style_knob", 0, .style_knob, 0, "Theme", o.knob == null, 0);
    chip(v, "ll.style_knob", 1, .style_knob, 1, "Ring", o.knob == .ring, 0);
    chip(v, "ll.style_knob", 2, .style_knob, 2, "Dial", o.knob == .dial, 0);
    chip(v, "ll.style_knob", 3, .style_knob, 3, "Wedge", o.knob == .wedge, 0);
    k.end();
    k.box(.{ .w = .grow, .gap = 4 });
    chip(v, "ll.style_knob", 4, .style_knob, 4, "Disc", o.knob == .disc, 0);
    chip(v, "ll.style_knob", 5, .style_knob, 5, "Field", o.knob == .field, 0);
    chip(v, "ll.style_knob", 6, .style_knob, 6, "Slider", o.knob == .slider, 0);
    k.end();
    k.end();
    k.end();

    // 5. Param Bars & Meters
    styleRow(v, "Bars");
    chip(v, "ll.style_bar", 0, .style_bar, 0, "Theme", o.bar == null, 0);
    chip(v, "ll.style_bar", 1, .style_bar, 1, "Fill", o.bar == .fill, 0);
    chip(v, "ll.style_bar", 2, .style_bar, 2, "LED", o.bar == .outline, 0);
    chip(v, "ll.style_bar", 3, .style_bar, 3, "Rule", o.bar == .rule, 0);
    k.leaf(.{ .w = .fixed, .wv = 8 });
    chip(v, "ll.style_meter", 1, .style_meter, 1, "Bar Mtr", o.meter == .bar, 0);
    chip(v, "ll.style_meter", 2, .style_meter, 2, "LED Mtr", o.meter == .led, 0);
    k.end();

    // 6. Header Tabs
    styleRow(v, "Headers");
    chip(v, "ll.style_tab", 0, .style_tab, 0, "Theme", o.tab == null, 0);
    chip(v, "ll.style_tab", 1, .style_tab, 1, "Notch", o.tab == .notch, 0);
    chip(v, "ll.style_tab", 2, .style_tab, 2, "Inset", o.tab == .inset, 0);
    chip(v, "ll.style_tab", 3, .style_tab, 3, "Pill", o.tab == .pill, 0);
    chip(v, "ll.style_tab", 4, .style_tab, 4, "Text", o.tab == .text, 0);
    chip(v, "ll.style_tab", 5, .style_tab, 5, "Tag", o.tab == .tag, 0);
    k.end();

    // 7. Handles
    styleRow(v, "Handles");
    chip(v, "ll.style_handle", 0, .style_handle, 0, "Theme", o.handle == null, 0);
    chip(v, "ll.style_handle", 1, .style_handle, 1, "Disc", o.handle == .disc, 0);
    chip(v, "ll.style_handle", 2, .style_handle, 2, "Ring", o.handle == .ring, 0);
    chip(v, "ll.style_handle", 3, .style_handle, 3, "Square", o.handle == .square, 0);
    chip(v, "ll.style_handle", 4, .style_handle, 4, "Diamond", o.handle == .diamond, 0);
    k.end();

    // 8. Visualizers
    styleRow(v, "Visuals");
    chip(v, "ll.style_viz", 0, .style_viz, 0, "Theme", o.viz == null, 0);
    chip(v, "ll.style_viz", 1, .style_viz, 1, "Line", o.viz == .line, 0);
    chip(v, "ll.style_viz", 2, .style_viz, 2, "Terrain", o.viz == .terrain, 0);
    chip(v, "ll.style_viz", 3, .style_viz, 3, "Cells", o.viz == .cells, 0);
    chip(v, "ll.style_viz", 4, .style_viz, 4, "Dots", o.viz == .dots, 0);
    const mono_on = o.monochrome orelse t.look.viz.monochrome;
    chip(v, "ll.style_mono", null, .style_mono, 0, "Mono", mono_on, 0);
    k.end();

    // 9. Typography & Case
    styleRow(v, "Type");
    chip(v, "ll.style_num", 0, .style_num, 0, "Theme", o.numerals == null, 0);
    chip(v, "ll.style_num", 1, .style_num, 1, "Font", o.numerals == .font, 0);
    chip(v, "ll.style_num", 2, .style_num, 2, "7-Seg", o.numerals == .seg7, 0);
    chip(v, "ll.style_num", 3, .style_num, 3, "Dots", o.numerals == .dots, 0);
    k.leaf(.{ .w = .fixed, .wv = 6 });
    chip(v, "ll.style_case", 1, .style_case, 1, "Mixed", o.label_case == .asis, 0);
    chip(v, "ll.style_case", 2, .style_case, 2, "UPPER", o.label_case == .upper, 0);
    k.end();

    // 10. Global feel controls (Glass & Right-click menu) right in Customize too
    feelRow(v);

    k.end(); // end right column
    k.end(); // end ll.customize
}

fn tabsRow(v: *View) void {
    const cust_label = if (v.plook.style.isEmpty()) "Customize" else "Customize \u{2022}";
    const labels = [_][]const u8{ "Layouts", "Looks", "Panels", cust_label };
    for (labels, 0..) |l, i| chip(v, "ll.tab", @intCast(i), .tab, @intCast(i), l, @intFromEnum(v.ll.tab) == i, if (i == 3) 94 else 82);
}

fn footer(v: *View) void {
    const k = &v.lk;
    const t = &v.tok;
    const w = av.cur(v);
    k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 6, .cross = .center });
    if (v.ll.variant != .tabs or v.ll.tab == .layouts) {
        chip(v, "ll.ws_rename", null, .ws_rename, 0, "Rename…", false, 0);
        chip(v, "ll.ws_reset", null, .ws_reset, 0, "Reset layout", false, 0);
    }
    if (v.plook.undo.items.len > 0) chip(v, "ll.undo", null, .undo, 0, "Undo  \u{2318}Z", false, 0);
    if (v.plook.redo.items.len > 0) chip(v, "ll.redo", null, .redo, 0, "Redo", false, 0);
    chip(v, "ll.default_setup", null, .default_setup, 0, "Default setup", false, 0);
    k.leaf(.{ .w = .grow });
    k.text(k.fmt("{s} \u{00b7} {s}", .{ w.label.slice(), if (sm.currentLook(v)) |c| sm.themes[c].label else v.tok.look.name.slice() }), .{ .face = .micro, .color = t.text_dim });
    k.leaf(.{ .w = .fixed, .wv = 8 });
    wg.button(k, t, vw.LK.Opts{ .id = "ll.done", .tag = .{ .ll = code(.done, 0) }, .role = "button", .name = "Done", .actions = "[\"click\"]", .w = .fixed, .wv = 80, .h = .fixed, .hv = 24 }, "Done", true, t.accent);
    k.end();
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout) void {
    if (!shown(v)) return;
    const st = &v.ll;
    if (!validArea(v, st.sel)) st.sel = defaultPanel(v);
    const t = &v.tok;
    const k = &v.lk;
    const full = Rect{ .w = L.w, .h = L.h };
    const dw = std.math.clamp(L.w - 40, 520, 980);
    const inner = dw - 36;
    const avail_h = L.h - 56 - 26;
    _ = k.begin(full, full);
    {
        k.box(.{ .tag = .overlay_backdrop, .w = .grow, .h = .grow });
        defer k.end();
        k.box(.{
            .id = "dialog.layout_look",
            .tag = .dialog,
            .role = "dialog",
            .name = "Layout & Look",
            .states = k.fmt(",\"tab\":\"{t}\",\"variant\":\"{t}\",\"workspace\":\"{s}\",\"look\":\"{s}\",\"panel\":\"{s}\"", .{ st.tab, st.variant, av.cur(v).id.slice(), plooks.appTok(v).look.id.slice(), if (validArea(v, st.sel)) @tagName(av.tree(v).nodes[st.sel].editor) else "" }),
            .dir = .column,
            .pad = .{ .l = 18, .r = 18, .t = 12, .b = 14 },
            .gap = 8,
            .w = .fixed,
            .wv = dw,
            .max_h = L.h - 56,
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0.5, 0 }, .offset = .{ 0, 44 }, .z = 20, .capture = true },
            .custom = drawSheet, // D187 glass edge; thumbnails need a calm field behind them
            .custom_ctx = k.keep(fglass.Kit, fglass.kit(v, t.surface_raised, 6)),
        });
        defer k.end();
        k.box(.{ .w = .grow, .h = .fixed, .hv = 24, .cross = .center, .gap = 6 });
        k.text("Layout & Look", .{ .face = .sm, .color = t.text_primary });
        k.leaf(.{ .w = .fixed, .wv = 12 });
        if (st.variant == .tabs) tabsRow(v);
        k.leaf(.{ .w = .grow });
        k.text("\u{2318}\u{2325}\u{21e7}W", .{ .face = .micro, .color = t.text_dim });
        k.end();
        switch (st.variant) {
            .tabs => switch (st.tab) {
                .layouts => {
                    heading(k, t, "Pick a layout", "point at one to see it, click to keep it; yours are marked");
                    layoutsPart(v, inner, 150, false);
                },
                .looks => {
                    stylePacksPart(v, inner, L.h < 760);
                    k.box(.{ .w = .grow, .dir = .column, .gap = 4 });
                    heading(k, t, "Pick a look", k.fmt("{d} themes \u{00b7} point to preview, click to keep, or Customize for Zen color & widgets", .{sm.themes.len}));
                    looksFilterRow(v);
                    looksPart(v, inner, if (L.h < 760) 72 else 80, 99);
                    k.end();
                    coloursPart(v, inner);
                    feelRow(v);
                },
                .panels => {
                    heading(k, t, "Set up each panel", "");
                    panelsPart(v, inner, @min(400, avail_h - 120));
                },
                .customize => {
                    customizePart(v, inner);
                },
            },
            .sheet => {
                heading(k, t, "Layout", "");
                layoutsPart(v, inner, 108, true);
                heading(k, t, "Look", "");
                looksPart(v, inner, 74, 2);
                feelRow(v);
                heading(k, t, "Panels", "click one to set it up");
                panelsPart(v, inner, @max(160, avail_h - 470));
            },
            .map => {
                layoutsPart(v, inner, 96, true);
                looksPart(v, inner, 62, 1);
                panelsPart(v, inner, @max(200, avail_h - 290));
            },
        }
        footer(v);
    }
    k.finish();
    k.emit(e, v.kitSink());
    // the drag: the panel's name under the pointer
    if (st.drag != nil and validArea(v, st.drag) and @abs(v.pointer[0] - st.drag_from[0]) + @abs(v.pointer[1] - st.drag_from[1]) >= 6) {
        const label = av.tree(v).nodes[st.drag].editor.label();
        const r = Rect{ .x = v.pointer[0] + 10, .y = v.pointer[1] + 8, .w = 12 + 6.5 * @as(f32, @floatFromInt(label.len)), .h = 18 };
        e.rect(r, t.accent, 3, full);
        e.text(.micro, label, r.x + 6, r.y + 12, vw.inkOn(t, t.accent), full);
    }
}

/// The sheet: D187 Clear glass at the edge only, then a solid field (the cards are pictures and
/// must not sit on busy clips; text backings alone are not enough for thumbnails).
fn drawSheet(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const fglass.Kit = @ptrCast(@alignCast(ctx));
    fglass.drawKit(ctx, e, r, clip);
    if (c.glass) e.rect(.{ .x = r.x + 2, .y = r.y + 2, .w = r.w - 4, .h = r.h - 4 }, c.solid | 0xff000000, @max(0, c.radius - 1), clip);
}

fn labHere(v: *const View) bool {
    return @import("lab_ui.zig").labArea(v) != null;
}

// ------------------------------------------------------------------ ⇧Space

pub const pal_title = "Layout & Look…";
pub const pal_detail = "pick a layout, a look and set up each panel  \u{2318}\u{2325}\u{21e7}W";
pub const pal_aka = "customize customise appearance theme themes looks layouts workspace workspaces panels glass skin style settings pack packs win95 aqua vista dos amiga beos mpc elektron 808 909 eurorack ssl techno dub swiss vapor";

// ------------------------------------------------------------------ MCP

/// `ui_layout_look`: open on a part (layouts / looks / panels), pick a variant, or close.
pub fn mcp(v: *View, part: []const u8, variant: []const u8, w: *std.Io.Writer) !void {
    if (std.mem.eql(u8, part, "close")) {
        close(v);
    } else {
        const tab: ?Tab = if (part.len == 0) null else std.meta.stringToEnum(Tab, part) orelse return error.BadPart;
        if (variant.len > 0) v.ll.variant = std.meta.stringToEnum(Variant, variant) orelse return error.BadVariant;
        open(v, tab);
    }
    try w.print("{{\"ok\":true,\"open\":{},\"tab\":\"{t}\",\"variant\":\"{t}\"}}", .{ shown(v), v.ll.tab, v.ll.variant });
}
