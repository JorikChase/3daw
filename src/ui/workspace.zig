//! Workspace presets (D27, D60, D64, D70): ZON files in `design/presets/` (shipped) and the
//! user's workspaces folder, in the schema R18 proposed for all DAW-style presets
//! (`experiments/R18-ableton/workspace_schema.zig` on claude/r18-ableton-06e25c, shared with
//! R19/R20). Fields this loader adds are optional, so R18's files parse unchanged:
//!   node: `ratio`, `collapsed`, `zoom`, `time_zoom`, `tool_device`
//!   workspace: `floating` (D68 floating/detached areas), `view` (sizes the view keeps outside
//!   the tree: header column, bottom-area heights, track height, time zoom), `theme` optional.
//! The same shape is what prefs store, so a saved workspace is itself a preset.
const std = @import("std");
const at = @import("area_tree.zig");
const T = @import("types.zig");

pub const schema_id = "3daw.workspace/1";

// ------------------------------------------------------------------ schema (R18 + additions)

pub const NodeKind = enum { row, column, area, bar };
pub const Collapse = enum { none, hide, strip, full_height };

pub const Node = struct {
    id: []const u8,
    kind: NodeKind,
    /// Logical pt at 100 % zoom along the parent's axis; 0 = take the remaining space.
    size: f32 = 0,
    min: f32 = 0,
    max: f32 = 0,
    /// Ours: fraction of the parent (area splits), instead of `size`.
    ratio: f32 = 0,
    collapse: Collapse = .none,
    editor: []const u8 = "",
    alt_editors: []const []const u8 = &.{},
    visible: bool = true,
    /// Ours: collapsed to its header strip.
    collapsed: bool = false,
    toggle: []const u8 = "",
    /// measured-als / estimate / ours (R18).
    source: []const u8 = "",
    /// Ours: per-area zoom (list editors) and time zoom (timeline editors, points per quarter).
    zoom: f32 = 1,
    time_zoom: f32 = 0,
    /// Ours: the device a `tool` area shows (0 = the selected device).
    tool_device: u64 = 0,
    /// Ours (D191): this panel's glass, "" / "auto", "clear" or "solid".
    glass: []const u8 = "",
    /// Ours (D196): this panel's own look and palette (theme ids), "" = same as the app.
    look: []const u8 = "",
    palette: []const u8 = "",
    children: []const Node = &.{},
};

pub const Section = struct { editor: []const u8, id: []const u8, visible: bool, size: f32 = 0, toggle: []const u8 = "", source: []const u8 = "" };

pub const ToggleKind = enum { show_hide, swap, focus, mode, stack };
pub const Toggle = struct {
    action: []const u8,
    mac: []const u8,
    win: []const u8 = "",
    kind: ToggleKind = .show_hide,
    target: []const u8 = "",
};

pub const Pair = struct { key: []const u8, value: []const u8 };
pub const RoleMap = struct { role: []const u8, token: []const u8, note: []const u8 = "" };

/// Colour proposal of a preset (applied by the theme system, R14/D76; parsed and kept here).
pub const Theme = struct {
    base: []const u8,
    variant: []const u8,
    provenance: []const u8 = "",
    color: []const Pair = &.{},
    roles: []const RoleMap = &.{},
    type_ui_px: f32 = 11,
    type_value_px: f32 = 11,
    density: []const u8 = "default",
};

/// D68: an area outside the tree, floating over the window or in its own OS window.
pub const Float = struct {
    node: Node,
    /// x, y, w, h in window points (floating); w, h of the OS window's content (detached).
    rect: [4]f32,
    detached: bool = false,
    /// Detached: top-left of the OS window on screen (points).
    screen: ?[2]f32 = null,
    home: []const u8 = "",
    home_side: []const u8 = "right",
};

/// Ours: sizes the view keeps outside the tree (docs/m5/layout.md), saved per workspace.
pub const ViewSizes = struct {
    header_w: f32 = 0,
    track_h: f32 = 0,
    bottom_devices: f32 = 0,
    bottom_piano: f32 = 0,
    bottom_collapsed: bool = false,
    ppq: f32 = 0,
    piano_ppq: f32 = 0,
    /// Header parts switched off (bits: in/out, sends, returns, mixer).
    hidden: u8 = 0,
    focus: []const u8 = "",
    maximized: []const u8 = "",
};

pub const Workspace = struct {
    schema: []const u8 = schema_id,
    id: []const u8,
    label: []const u8,
    provenance: []const u8 = "",
    reference_window: [2]f32 = .{ 1440, 900 },
    theme: ?Theme = null,
    /// D78: a theme id this workspace switches to while it is the active tab ("" = keep).
    look: []const u8 = "",
    /// Ours (D160): "live" = the Live-style track headers, dock and control row (D117).
    headers: []const u8 = "",
    /// Ours (D160): "main" = the Main track is selected on arriving (Mastering).
    select: []const u8 = "",
    /// Ours (D160): place among the workflow presets (1–6, also ⌃⌥2–7); 0 = the others.
    order: u8 = 0,
    /// Ours (D160): what it is for, in a few words (under its picture).
    about: []const u8 = "",
    root: Node,
    sections: []const Section = &.{},
    toggles: []const Toggle = &.{},
    focus_order: []const []const u8 = &.{},
    floating: []const Float = &.{},
    view: ?ViewSizes = null,
};

/// A palette from three chosen colours (0xRRGGBB); the rest is derived (theme.paletteFrom).
pub const OwnPalette = struct { id: []const u8, label: []const u8 = "", bg: u32, main: u32, second: u32 };

/// D204/R36: persisted Zen live color & atmosphere transforms.
pub const ZenStylePrefs = struct {
    hue: f32 = 0,
    saturation: f32 = 1,
    lightness: f32 = 0,
    contrast: f32 = 1,
    tint_rgb: u32 = 0,
    tint_strength: f32 = 0,
    accent_rgb: u32 = 0,
};

/// D204/R36: persisted Zen + Blender live style overrides (all fields default to "keep theme").
/// Stored as compact strings / 0xRRGGBB ints so ZON stays human-readable and resilient to enum reordering.
pub const StylePrefs = struct {
    pack: []const u8 = "",
    pair_panels: bool = true,
    // Widget & chrome overrides ("" = keep theme's own value)
    button: []const u8 = "",
    knob: []const u8 = "",
    bar: []const u8 = "",
    meter: []const u8 = "",
    tab: []const u8 = "",
    handle: []const u8 = "",
    corner: []const u8 = "",
    radius: ?f32 = null,
    frame: []const u8 = "",
    brackets: ?bool = null,
    screws: ?bool = null,
    viz: []const u8 = "",
    monochrome: ?bool = null,
    numerals: []const u8 = "",
    label_case: []const u8 = "",
    glow: ?f32 = null,
    zen: ZenStylePrefs = .{},
};

/// Prefs file: every open workspace tab and the active one.
pub const Prefs = struct {
    schema: []const u8 = "3daw.workspaces/1",
    active: []const u8 = "",
    workspaces: []const Workspace = &.{},
    /// D81: context menu style, "list" or "radial".
    menu_style: []const u8 = "",
    /// D164 round 2: the Specimen look last used ("classic", "observatory", "greenhouse",
    /// "athanor") and the Athanor journey ("scene" or "counter"); a new Specimen opens in it.
    specimen_look: []const u8 = "",
    specimen_journey: []const u8 = "",
    /// D187: "off" = floating panels are solid; anything else = Clear glass.
    glass: []const u8 = "",
    /// Layouts ▸ Motion: "on", "calm" or "off"; "" = as the system says.
    motion: []const u8 = "",
    /// D196: the app's look and colours, and the palettes the user made.
    app_look: []const u8 = "",
    app_palette: []const u8 = "",
    palettes: []const OwnPalette = &.{},
    /// D204/R36: active Style Pack and Zen/Blender widget & color overrides.
    style: StylePrefs = .{},
    /// The newest default rule that wrote this file. Files from before D122 (0) whose active
    /// workspace is the old default (3DAW Default) move to Arrange + Session once; files from
    /// before D172 that saved "radial" (the old default style) open as a list once.
    default_rev: u32 = 0,
    /// D195: the Synth Station panel's arrangement and the saved ones.
    station: @import("station_layout.zig").Prefs = .{},
};

/// The decision number `Prefs.default_rev` carries in files written since (D122, then D172).
pub const default_rev = 172;
/// D122: files older than this get the Live default workspace once.
pub const live_default_rev = 122;
/// D172: files older than this that say "radial" open as a list once (radial was the default,
/// so it was saved whether or not it was chosen); a radial chosen since is kept.
pub const list_menu_rev = 172;
/// D122: the faithful Live setup is the default workspace (D117) …
pub const live_default_id = "arrange_session";
/// … with the look closest to Live (measured in docs/tests/live-default/report.md).
pub const live_default_look = "classic";

// ------------------------------------------------------------------ parse / write

pub fn parse(arena: std.mem.Allocator, src: [:0]const u8, diag: ?*std.zon.parse.Diagnostics) !Workspace {
    return std.zon.parse.fromSliceAlloc(Workspace, arena, src, diag, .{ .ignore_unknown_fields = true });
}

pub fn parsePrefs(arena: std.mem.Allocator, src: [:0]const u8, diag: ?*std.zon.parse.Diagnostics) !Prefs {
    return std.zon.parse.fromSliceAlloc(Prefs, arena, src, diag, .{ .ignore_unknown_fields = true });
}

pub fn write(w: *std.Io.Writer, value: anytype) !void {
    try w.writeAll("// 3DAW workspace (D27). Written by 3DAW; schema: src/ui/workspace.zig, docs/workspaces/README.md\n");
    try std.zon.stringify.serializeArbitraryDepth(value, .{ .emit_default_optional_fields = false }, w);
    try w.writeAll("\n");
}

// ------------------------------------------------------------------ preset → tree

pub const LoadError = at.Error || error{ BadEditor, NoRoot, BadTree };

pub fn toTree(ws: *const Workspace) LoadError!at.Tree {
    var t = at.Tree{};
    t.root = try addNode(&t, at.nil, &ws.root);
    if (!t.nodes[t.root].isSplit()) return error.BadTree;
    for (ws.floating) |*f| {
        if (t.n_floats == at.max_floats) return error.TooManyFloats;
        const i = try addNode(&t, at.nil, &f.node);
        t.floats[t.n_floats] = .{
            .node = i,
            .rect = .{ .x = f.rect[0], .y = f.rect[1], .w = f.rect[2], .h = f.rect[3] },
            .detached = f.detached,
            .screen = f.screen,
            .home = at.Name.from(f.home),
            .home_side = std.meta.stringToEnum(at.Side, f.home_side) orelse .right,
        };
        t.n_floats += 1;
    }
    if (ws.view) |vs| {
        if (vs.focus.len > 0) t.focus = t.find(vs.focus) orelse at.nil;
        if (vs.maximized.len > 0) t.maximized = t.find(vs.maximized) orelse at.nil;
    }
    if (!t.validate()) return error.BadTree;
    return t;
}

fn addNode(t: *at.Tree, parent: u16, n: *const Node) LoadError!u16 {
    var node = at.Node{
        .kind = switch (n.kind) {
            .row => .row,
            .column => .column,
            .area => .area,
            .bar => .bar,
        },
        .name = at.Name.from(n.id),
        .size = n.size,
        .ratio = n.ratio,
        .min = n.min,
        .max = n.max,
        .collapse = switch (n.collapse) {
            .none => .none,
            .hide => .hide,
            .strip => .strip,
            .full_height => .full_height,
        },
        .visible = n.visible,
        .collapsed = n.collapsed,
        .editor = if (n.editor.len == 0) .empty else at.Editor.parse(n.editor) orelse return error.BadEditor,
        .toggle = at.Name.from(n.toggle),
        .tool_dev = n.tool_device,
        .zoom = if (n.zoom > 0) n.zoom else 1,
        .time_zoom = n.time_zoom,
        .glass = std.meta.stringToEnum(at.Glass, n.glass) orelse .auto,
        .look = at.Name.from(n.look),
        .palette = at.Name.from(n.palette),
    };
    for (n.alt_editors) |a| {
        if (node.n_alt == node.alt.len) break;
        node.alt[node.n_alt] = at.Editor.parse(a) orelse return error.BadEditor;
        node.n_alt += 1;
    }
    if (n.editor.len == 0 and node.n_alt > 0) node.editor = node.alt[0];
    const i = if (parent == at.nil) try t.add(node) else try t.addChild(parent, node);
    // R18 gives some areas `.children = .{}`; an area with children would be a split
    if (n.children.len > 0) {
        if (!t.nodes[i].isSplit()) return error.BadTree;
        for (n.children) |*c| _ = try addNode(t, i, c);
    }
    return i;
}

// ------------------------------------------------------------------ tree → preset (prefs, user presets)

/// `base` supplies everything the tree does not hold (toggles, sections, theme, labels).
pub fn fromTree(arena: std.mem.Allocator, t: *const at.Tree, base: *const Workspace, sizes: ViewSizes) !Workspace {
    var out = base.*;
    out.schema = schema_id;
    out.root = try nodeOut(arena, t, t.root);
    var fl = try arena.alloc(Float, t.n_floats);
    for (t.floats[0..t.n_floats], 0..) |f, k| fl[k] = .{
        .node = try nodeOut(arena, t, f.node),
        .rect = .{ f.rect.x, f.rect.y, f.rect.w, f.rect.h },
        .detached = f.detached,
        .screen = f.screen,
        .home = try arena.dupe(u8, f.home.slice()),
        .home_side = @tagName(f.home_side),
    };
    out.floating = fl;
    var vs = sizes;
    if (t.focus != at.nil) vs.focus = try arena.dupe(u8, t.nodes[t.focus].name.slice());
    if (t.maximized != at.nil) vs.maximized = try arena.dupe(u8, t.nodes[t.maximized].name.slice());
    out.view = vs;
    return out;
}

fn nodeOut(arena: std.mem.Allocator, t: *const at.Tree, i: u16) !Node {
    const n = &t.nodes[i];
    const kids = try arena.alloc(Node, n.n_kids);
    for (n.kidSlice(), 0..) |k, j| kids[j] = try nodeOut(arena, t, k);
    const alts = try arena.alloc([]const u8, n.n_alt);
    for (n.alts(), 0..) |e, j| alts[j] = @tagName(e);
    return .{
        .id = try arena.dupe(u8, n.name.slice()),
        .kind = switch (n.kind) {
            .row => .row,
            .column => .column,
            .area => .area,
            .bar => .bar,
        },
        .size = n.size,
        .min = n.min,
        .max = n.max,
        .ratio = n.ratio,
        .collapse = switch (n.collapse) {
            .none => .none,
            .hide => .hide,
            .strip => .strip,
            .full_height => .full_height,
        },
        .editor = if (n.isSplit()) "" else @tagName(n.editor),
        .alt_editors = alts,
        .visible = n.visible,
        .collapsed = n.collapsed,
        .toggle = try arena.dupe(u8, n.toggle.slice()),
        .zoom = n.zoom,
        .time_zoom = n.time_zoom,
        .tool_device = n.tool_dev,
        .glass = if (n.glass == .auto) "" else @tagName(n.glass),
        .look = try arena.dupe(u8, n.look.slice()),
        .palette = try arena.dupe(u8, n.palette.slice()),
        .children = kids,
    };
}

// ------------------------------------------------------------------ keymap

pub const Binding = struct {
    key: T.Key,
    mods: T.Mods,
    kind: ToggleKind,
    action: at.Name,
    target: at.Name,
};

/// "Cmd+Opt+B", "Opt+1", "Shift+Tab", "?", "F12", "Ctrl+Cmd+F" → key + modifiers. Bindings that
/// are not plain key chords ("Opt-click view toggle") return null.
pub fn parseChord(s: []const u8) ?struct { key: T.Key, mods: T.Mods } {
    var mods: T.Mods = .{};
    var it = std.mem.splitScalar(u8, s, '+');
    var last: []const u8 = "";
    var parts: usize = 0;
    while (it.next()) |part| {
        parts += 1;
        last = part;
        if (it.peek() == null) break;
        if (eqlI(part, "cmd")) mods.cmd = true else if (eqlI(part, "opt") or eqlI(part, "alt")) mods.alt = true else if (eqlI(part, "shift")) mods.shift = true else if (eqlI(part, "ctrl")) mods.ctrl = true else return null;
    }
    if (last.len == 0) return null;
    if (std.mem.eql(u8, last, "?")) {
        mods.shift = true;
        return .{ .key = .slash, .mods = mods };
    }
    if (last.len == 1) {
        const c = std.ascii.toLower(last[0]);
        if (c >= '0' and c <= '9') {
            var b: [8]u8 = undefined;
            const n = std.fmt.bufPrint(&b, "digit{c}", .{c}) catch return null;
            return .{ .key = std.meta.stringToEnum(T.Key, n) orelse return null, .mods = mods };
        }
        if (c == '/') return .{ .key = .slash, .mods = mods };
        if (c == '=') return .{ .key = .equal, .mods = mods };
        if (c == '-') return .{ .key = .minus, .mods = mods };
        const k = std.meta.stringToEnum(T.Key, &.{c}) orelse return null;
        return .{ .key = k, .mods = mods };
    }
    var lb: [16]u8 = undefined;
    if (last.len > lb.len) return null;
    const lower = std.ascii.lowerString(&lb, last);
    const k = std.meta.stringToEnum(T.Key, lower) orelse return null;
    if (k == .other) return null;
    return .{ .key = k, .mods = mods };
}

fn eqlI(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Bindings of a preset's `toggles` (macOS column) that are plain key chords.
pub fn keymap(gpa: std.mem.Allocator, ws: *const Workspace) ![]Binding {
    var out: std.ArrayList(Binding) = .empty;
    errdefer out.deinit(gpa);
    for (ws.toggles) |tg| {
        const c = parseChord(tg.mac) orelse continue;
        try out.append(gpa, .{ .key = c.key, .mods = c.mods, .kind = tg.kind, .action = at.Name.from(tg.action), .target = at.Name.from(tg.target) });
    }
    return out.toOwnedSlice(gpa);
}

pub fn modsEql(a: T.Mods, b: T.Mods) bool {
    return a.cmd == b.cmd and a.alt == b.alt and a.shift == b.shift and a.ctrl == b.ctrl;
}

// ------------------------------------------------------------------ built-in default as a preset

pub const default_id = "3daw_default";
pub const default_label = "3DAW Default";

/// The built-in 3DAW Default workspace (area_tree.defaultTree) as a preset value.
pub fn defaultWorkspace(arena: std.mem.Allocator) !Workspace {
    const t = at.defaultTree();
    const base = Workspace{ .id = default_id, .label = default_label, .provenance = "Built in: the M1–M5 layout (control bar, arrangement, bottom area).", .root = undefined };
    var ws = try fromTree(arena, &t, &base, .{});
    ws.view = null;
    ws.floating = &.{};
    return ws;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// Shipped preset text (tests run from the repo root, or from src/ui with `zig test`).
fn readPreset(a: std.mem.Allocator, name: []const u8) ![:0]const u8 {
    const io = testing.io;
    var b: [256]u8 = undefined;
    for ([_][]const u8{ "design/presets/", "../../design/presets/" }) |dir| {
        const path = try std.fmt.bufPrint(&b, "{s}{s}", .{ dir, name });
        return std.Io.Dir.cwd().readFileAllocOptions(io, path, a, .limited(1 << 20), .of(u8), 0) catch continue;
    }
    return error.FileNotFound;
}

test "workspace: chords parse" {
    const a = parseChord("Cmd+Opt+B").?;
    try testing.expectEqual(T.Key.b, a.key);
    try testing.expect(a.mods.cmd and a.mods.alt and !a.mods.shift);
    try testing.expectEqual(T.Key.digit3, parseChord("Opt+3").?.key);
    try testing.expect(parseChord("Shift+Tab").?.mods.shift);
    try testing.expectEqual(T.Key.tab, parseChord("Tab").?.key);
    try testing.expectEqual(T.Key.slash, parseChord("?").?.key);
    try testing.expectEqual(T.Key.f12, parseChord("F12").?.key);
    try testing.expect(parseChord("Opt-click view toggle") == null);
    try testing.expect(parseChord("Ctrl+Cmd+F").?.mods.ctrl);
}

test "workspace: tree round-trips through ZON" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    var t = at.defaultTree();
    const b = try t.split(t.find("main").?, .vertical, 0.2, .browser, true);
    _ = try t.float(try t.split(t.find("main").?, .horizontal, 0.3, .mixer, false), .{ .x = 10, .y = 20, .w = 300, .h = 200 });
    t.nodes[b].zoom = 1.25;
    const base = Workspace{ .id = "x", .label = "X", .root = undefined };
    const ws = try fromTree(a, &t, &base, .{ .header_w = 300 });
    var aw: std.Io.Writer.Allocating = .init(a);
    try write(&aw.writer, ws);
    const src = try a.dupeZ(u8, aw.written());
    var diag: std.zon.parse.Diagnostics = .{};
    const back = parse(a, src, &diag) catch |e| {
        std.debug.print("{f}\n", .{diag});
        return e;
    };
    try testing.expectEqual(@as(f32, 300), back.view.?.header_w);
    const t2 = try toTree(&back);
    try testing.expect(t2.validate());
    try testing.expectEqual(@as(u8, 1), t2.n_floats);
    var s1: at.Solution = .{};
    var s2: at.Solution = .{};
    t.solve(.{ .w = 1200, .h = 800 }, null, &s1);
    t2.solve(.{ .w = 1200, .h = 800 }, null, &s2);
    const b2 = t2.find(t.nodes[b].name.slice()).?;
    try testing.expectEqual(s1.rect[b], s2.rect[b2]);
    try testing.expectEqual(@as(f32, 1.25), t2.nodes[b2].zoom);
    try testing.expectEqual(at.Editor.mixer, t2.nodes[t2.floats[0].node].editor);
}

test "workspace: the built-in default equals design/presets/3daw-default.zon" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const src = try readPreset(a, "3daw-default.zon");
    const ws = try parse(a, src, null);
    try testing.expectEqualStrings(default_id, ws.id);
    const t = try toTree(&ws);
    const d = at.defaultTree();
    var s1: at.Solution = .{};
    var s2: at.Solution = .{};
    t.solve(.{ .w = 1440, .h = 900 }, null, &s1);
    d.solve(.{ .w = 1440, .h = 900 }, null, &s2);
    for ([_][]const u8{ "control_bar", "main", "detail" }) |n| try testing.expectEqual(s2.rect[d.find(n).?], s1.rect[t.find(n).?]);
}

test "workspace: Arrange + Session preset loads, R18 sizes and keys" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    var diag: std.zon.parse.Diagnostics = .{};
    const ws = parse(a, try readPreset(a, "arrange-session.zon"), &diag) catch |e| {
        std.debug.print("{f}\n", .{diag});
        return e;
    };
    try testing.expectEqualStrings("Arrange + Session", ws.label);
    const t = try toTree(&ws);
    var s: at.Solution = .{};
    t.solve(.{ .w = 1512, .h = 982 }, null, &s);
    const br = s.rect[t.find("browser").?];
    try testing.expectEqual(@as(f32, 0), br.x);
    try testing.expectEqual(@as(f32, 260), s.rect[t.find("left").?].w);
    const main = s.rect[t.find("main").?];
    try testing.expectEqual(@as(f32, 261), main.x);
    try testing.expectEqual(@as(f32, 56 + 16), main.y); // control bar (title row + Live control row, D117) + overview
    try testing.expectEqual(@as(f32, 230), s.rect[t.find("detail").?].h);
    try testing.expectEqual(@as(f32, 20), s.rect[t.find("status_bar").?].h);
    try testing.expect(!s.shown[t.find("groove_pool").?]);
    const km = try keymap(a, &ws);
    var focus_keys: usize = 0;
    for (km) |b| if (b.kind == .focus and b.mods.alt and !b.mods.cmd) {
        focus_keys += 1;
    };
    try testing.expect(focus_keys >= 9); // ⌥0–⌥8
}
