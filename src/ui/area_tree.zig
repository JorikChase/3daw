//! D27 area model: the window is a tree of splits (row = side by side, column = stacked) whose
//! leaves are areas, each showing one editor; `bar`s are fixed chrome (control bar, overview,
//! status bar). D68: an area can leave the tree and float over the window, or detach into its
//! own OS window, and dock back. Everything here is per-user view state (never in the project,
//! never synced): saved in prefs and in workspace presets (workspace.zig, R18 schema).
//!
//! Pure data + geometry, no drawing: `solve` turns the tree into rects (points); the edit
//! operations (split, join, set editor, show/hide, resize, float, detach, dock) keep the tree
//! valid. Node indices are stable while a node lives (removed nodes are marked dead and reused).
const std = @import("std");
const draw = @import("draw.zig");

pub const Rect = draw.Rect;
pub const nil: u16 = 0xffff;
pub const max_nodes = 96;
pub const max_children = 8;
pub const max_floats = 8;
/// Height of a collapsed area's header strip (`collapse = .strip`), = Layout.panel_title_h.
pub const strip_h: f32 = 22;
/// Detached windows live in a virtual coordinate region of the one view, so the same editors,
/// hit testing and MCP ids work there: window k (0-based) starts at x = virt_base * (k + 1).
pub const virt_base: f32 = 20000;

/// Editor types an area can show (any editor in any area, D27). Names follow the R18 preset
/// registry (`device_chain`, `clip`), so presets from R18/R19/R20 load unchanged.
pub const Editor = enum(u8) {
    empty,
    control_bar,
    arrangement,
    session,
    device_chain,
    clip,
    mixer,
    browser,
    groove_pool,
    info,
    overview,
    status_bar,
    /// D67: one device's full editor (EQ, compressor, reverb, Tune, shaper …) as its own area.
    tool,
    /// D78 Alien Studio: a synth editor you grow (instrument plug-in as the seed).
    organism,
    /// D78 Alien Studio: the project's samples as liquid orbs.
    orbs,
    /// D142: the Specimen Lab (branches, stars, DNA bands, slots, breeding).
    specimen_lab,
    /// D194/D195: the Synth Station's panels.
    synth_station,
    /// R19/A53: step sequencer on any MIDI clip (the Patterns + Playlist channel rack).
    step_seq,
    /// R19: the pattern list (MIDI contents / link groups, D69).
    patterns,
    /// R20: every clip in the project (Pro Tools' Clip List).
    clip_list,
    /// R20: edit-mode chips, clip-gain toggle, window configurations (a bar).
    edit_tools,
    /// R20: a Min:Sec ruler aligned with the arrangement (a bar).
    time_ruler,
    /// D107/D108 3MAGIC: the alchemy grid (tile map, modules, waterways, cables).
    magic,
    /// Developer panels (src/ui/devtools): element inspector + live tokens, MCP command line,
    /// the app log. Each can Share a ticket.
    inspector,
    cmdline,
    syslog,
    /// R27 H3 (D131): the project history as a branching timeline (milestones + actions).
    history,
    /// R39: Live 3D PDB 8EE9 Protein–DNA `ATG` Structural Slice & Genomic Codon Sequencer.
    helix_slice,

    pub fn label(e: Editor) []const u8 {
        return switch (e) {
            .empty => "Empty",
            .control_bar => "Control bar",
            .arrangement => "Arrangement",
            .session => "Session",
            .device_chain => "Devices",
            .clip => "Piano roll",
            .mixer => "Mixer",
            .browser => "Browser",
            .groove_pool => "Groove pool",
            .info => "Info",
            .overview => "Overview",
            .status_bar => "Status bar",
            .tool => "Tool editor",
            .organism => "Organism",
            .specimen_lab => "Specimen Lab",
            .synth_station => "Synth Station",
            .orbs => "Sample orbs",
            .magic => "3MAGIC",
            .step_seq => "Step sequencer",
            .patterns => "Patterns",
            .clip_list => "Clip list",
            .edit_tools => "Edit tools",
            .time_ruler => "Min:Sec ruler",
            .inspector => "Inspector",
            .cmdline => "Command line",
            .syslog => "System log",
            .history => "History",
            .helix_slice => "Helix ATG Slice",
        };
    }

    /// Registry name, or an alias used by other presets / the MCP tools.
    pub fn parse(s: []const u8) ?Editor {
        if (std.meta.stringToEnum(Editor, s)) |e| return e;
        const aliases = [_]struct { []const u8, Editor }{
            .{ "channel_rack", .step_seq }, .{ "step_sequencer", .step_seq }, .{ "pattern_list", .patterns },
            .{ "clips", .clip_list },       .{ "toolbar", .edit_tools },    .{ "min_sec", .time_ruler },
            .{ "devices", .device_chain },  .{ "device", .device_chain },   .{ "rack", .device_chain },
            .{ "piano", .clip },            .{ "piano_roll", .clip },       .{ "transport", .control_bar },
            .{ "arrange", .arrangement },   .{ "playlist", .arrangement },  .{ "edit", .arrangement },
            .{ "status", .status_bar },     .{ "tool_editor", .tool },      .{ "help", .info },
            .{ "synth", .organism },        .{ "sound_organism", .organism }, .{ "sample_orbs", .orbs }, .{ "lab", .specimen_lab }, .{ "specimen", .specimen_lab }, .{ "station", .synth_station }, .{ "3magic", .magic }, .{ "alchemy", .magic },
            .{ "command_line", .cmdline },  .{ "console", .cmdline },       .{ "log", .syslog },          .{ "system_log", .syslog }, .{ "devtools", .inspector }, .{ "undo", .history }, .{ "undo_tree", .history }, .{ "timeline", .history },
            .{ "helix", .helix_slice },     .{ "atg", .helix_slice },       .{ "genoma", .helix_slice },  .{ "dna", .helix_slice },
            .{ "", .empty },
        };
        for (aliases) |a| if (std.mem.eql(u8, a[0], s)) return a[1];
        return null;
    }

    /// Shown in the "change editor" menu and accepted by `area_set_editor`.
    pub const choosable = [_]Editor{ .arrangement, .session, .device_chain, .clip, .mixer, .browser, .info, .overview, .groove_pool, .tool, .step_seq, .patterns, .clip_list, .organism, .specimen_lab, .synth_station, .orbs, .magic, .edit_tools, .time_ruler, .status_bar, .control_bar, .inspector, .cmdline, .syslog, .history, .helix_slice, .empty };
};

pub const Kind = enum(u8) { row, column, area, bar };
pub const Collapse = enum(u8) { none, hide, strip, full_height };
/// Split direction, Blender's names: a vertical split puts the two areas side by side.
pub const Split = enum { vertical, horizontal };
pub const Side = enum { left, right, top, bottom, center };

/// Short fixed string (node names are MCP ids: `area.<name>`).
pub const Name = struct {
    buf: [32]u8 = undefined,
    len: u8 = 0,
    pub fn from(s: []const u8) Name {
        var n = Name{};
        n.len = @intCast(@min(s.len, n.buf.len));
        @memcpy(n.buf[0..n.len], s[0..n.len]);
        return n;
    }
    pub fn slice(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
    pub fn eql(n: *const Name, s: []const u8) bool {
        return std.mem.eql(u8, n.slice(), s);
    }
};

/// D191 per-panel glass: `auto` follows Settings ▸ Glass (D187: floating panels Clear, docked
/// solid); `clear` keeps this panel Clear glass when it floats even with the app setting on Solid;
/// `solid` never draws it as glass.
pub const Glass = enum(u2) { auto, clear, solid };

pub const Node = struct {
    kind: Kind = .area,
    name: Name = .{},
    parent: u16 = nil,
    kids: [max_children]u16 = @splat(nil),
    n_kids: u8 = 0,
    /// Along the parent's axis, points at 100 %; 0 = take the remaining space (grow).
    size: f32 = 0,
    /// > 0: a fraction of the parent's extent instead of `size` (area splits, Blender-style).
    ratio: f32 = 0,
    min: f32 = 0,
    max: f32 = 0,
    collapse: Collapse = .none,
    visible: bool = true,
    /// `collapse = .strip`: only the header strip shows.
    collapsed: bool = false,
    editor: Editor = .empty,
    /// Editors the view switch cycles through (Tab / Shift+Tab in the Live-style preset).
    alt: [4]Editor = @splat(.empty),
    n_alt: u8 = 0,
    /// Action id that shows/hides this node (preset `toggle`).
    toggle: Name = .{},
    /// `.tool`: the device shown (0 = the selected device).
    tool_dev: u64 = 0,
    /// Per-area zoom (D27/D35): UI scale of list editors; timeline editors keep their own time
    /// zoom, stored here in `time_zoom` when the workspace is saved.
    zoom: f32 = 1,
    time_zoom: f32 = 0,
    /// D191: this panel's glass when it floats (auto = the app setting, D187).
    glass: Glass = .auto,
    /// D196: this panel's own look and palette (theme ids; empty = same as the app / the look's).
    look: Name = .{},
    palette: Name = .{},
    live: bool = true,

    pub fn isSplit(n: *const Node) bool {
        return n.kind == .row or n.kind == .column;
    }
    pub fn kidSlice(n: *const Node) []const u16 {
        return n.kids[0..n.n_kids];
    }
    pub fn alts(n: *const Node) []const Editor {
        return n.alt[0..n.n_alt];
    }
};

pub const Float = struct {
    node: u16,
    /// Floating: window points. Detached: w/h = the OS window's content size (x/y unused).
    rect: Rect,
    detached: bool = false,
    /// Detached: the OS window's top-left on screen (points, top-left origin), if known.
    screen: ?[2]f32 = null,
    /// Where it came from, to dock back when its window closes.
    home: Name = .{},
    home_side: Side = .right,
    /// D96: the size the preset or the user gave it (0 = not yet known) and the size the last
    /// window fit left, so a float shrunk for a small window grows back when the window does.
    want: [2]f32 = .{ 0, 0 },
    fitted: [2]f32 = .{ 0, 0 },
};

/// Rects of every node for one window size (and the detached windows' virtual rects).
pub const Solution = struct {
    rect: [max_nodes]Rect = @splat(.{}),
    /// Largest size a fixed node can take along its parent's axis (dividers clamp to it).
    max: [max_nodes]f32 = @splat(0),
    /// A node is on screen (visible, not inside a hidden parent, not covered by a maximised area).
    shown: [max_nodes]bool = @splat(false),
    win: Rect = .{},
};

/// Size override for one node (the view's legacy bottom-area height), else null.
pub const Sizer = struct {
    ctx: *const anyopaque,
    size: *const fn (ctx: *const anyopaque, t: *const Tree, i: u16) ?f32,
};

pub const Error = error{ TooManyNodes, TooManyChildren, TooManyFloats, NotArea, NotJoinable, NotFound, Root, NotFloating };

pub const Tree = struct {
    nodes: [max_nodes]Node = undefined,
    n_nodes: u16 = 0,
    root: u16 = nil,
    floats: [max_floats]Float = undefined,
    n_floats: u8 = 0,
    /// Area with keyboard focus (⌥0–⌥8), nil = none.
    focus: u16 = nil,
    /// Ctrl/Cmd+Space: one area fills the space below the top bars.
    maximized: u16 = nil,
    /// Bumped on every change the user would want saved (prefs dirty flag).
    serial: u32 = 0,
    /// Counter for generated names.
    next_name: u16 = 1,

    // ------------------------------------------------------------------ building

    pub fn add(t: *Tree, n: Node) Error!u16 {
        var i: u16 = 0;
        while (i < t.n_nodes) : (i += 1) if (!t.nodes[i].live) break;
        if (i == t.n_nodes) {
            if (t.n_nodes == max_nodes) return error.TooManyNodes;
            t.n_nodes += 1;
        }
        t.nodes[i] = n;
        t.nodes[i].live = true;
        t.nodes[i].parent = nil;
        t.nodes[i].n_kids = 0;
        return i;
    }

    pub fn addChild(t: *Tree, parent: u16, n: Node) Error!u16 {
        if (t.nodes[parent].n_kids == max_children) return error.TooManyChildren;
        const i = try t.add(n);
        t.attach(parent, i, t.nodes[parent].n_kids);
        return i;
    }

    fn attach(t: *Tree, parent: u16, i: u16, at: usize) void {
        const p = &t.nodes[parent];
        var k: usize = p.n_kids;
        while (k > at) : (k -= 1) p.kids[k] = p.kids[k - 1];
        p.kids[at] = i;
        p.n_kids += 1;
        t.nodes[i].parent = parent;
    }

    fn detachKid(t: *Tree, i: u16) void {
        const par = t.nodes[i].parent;
        if (par == nil) return;
        const p = &t.nodes[par];
        const at = t.indexIn(par, i).?;
        for (at..p.n_kids - 1) |k| p.kids[k] = p.kids[k + 1];
        p.n_kids -= 1;
        p.kids[p.n_kids] = nil;
        t.nodes[i].parent = nil;
    }

    fn freeSubtree(t: *Tree, i: u16) void {
        const n = &t.nodes[i];
        for (n.kidSlice()) |k| t.freeSubtree(k);
        n.live = false;
        if (t.focus == i) t.focus = nil;
        if (t.maximized == i) t.maximized = nil;
    }

    pub fn indexIn(t: *const Tree, parent: u16, i: u16) ?usize {
        for (t.nodes[parent].kidSlice(), 0..) |k, j| if (k == i) return j;
        return null;
    }

    pub fn touch(t: *Tree) void {
        t.serial +%= 1;
    }

    /// A name no live node has: `base`, else `base_2`, `base_3` …
    pub fn uniqueName(t: *Tree, base: []const u8) Name {
        if (t.find(base) == null) return Name.from(base);
        var b: [40]u8 = undefined;
        while (true) {
            t.next_name +%= 1;
            const s = std.fmt.bufPrint(&b, "{s}_{d}", .{ base[0..@min(base.len, 24)], t.next_name }) catch unreachable;
            if (t.find(s) == null) return Name.from(s);
        }
    }

    // ------------------------------------------------------------------ queries

    pub fn find(t: *const Tree, name: []const u8) ?u16 {
        for (t.nodes[0..t.n_nodes], 0..) |*n, i| if (n.live and n.name.eql(name)) return @intCast(i);
        return null;
    }

    /// Live areas (tree and floating) in index order.
    pub fn isArea(t: *const Tree, i: u16) bool {
        return i < t.n_nodes and t.nodes[i].live and (t.nodes[i].kind == .area or t.nodes[i].kind == .bar);
    }

    pub fn floatOf(t: *const Tree, i: u16) ?usize {
        for (t.floats[0..t.n_floats], 0..) |f, k| if (f.node == i) return k;
        return null;
    }

    /// First shown area (tree or float) whose editor is `e`.
    pub fn findEditor(t: *const Tree, s: *const Solution, e: Editor) ?u16 {
        for (t.nodes[0..t.n_nodes], 0..) |*n, i| if (n.live and n.editor == e and s.shown[i]) return @intCast(i);
        return null;
    }

    /// Index of the k-th detached float among detached floats (its virtual window slot).
    pub fn detachedSlot(t: *const Tree, fk: usize) usize {
        var d: usize = 0;
        for (t.floats[0..fk]) |f| if (f.detached) {
            d += 1;
        };
        return d;
    }

    // ------------------------------------------------------------------ solve

    pub fn solve(t: *const Tree, win: Rect, sizer: ?Sizer, out: *Solution) void {
        out.* = .{ .win = win };
        if (t.root != nil) t.layout(t.root, win, sizer, out, true);
        if (t.maximized != nil and t.nodes[t.maximized].live and out.shown[t.maximized]) {
            // keep the top-level bars, give the maximised area everything else
            var r = win;
            const root = &t.nodes[t.root];
            if (root.kind == .column) {
                for (root.kidSlice()) |k| if (t.nodes[k].kind == .bar and out.shown[k]) {
                    const br = out.rect[k];
                    if (br.y <= r.y + 0.5) {
                        r.y = br.y + br.h;
                        r.h = @max(0, win.y + win.h - r.y);
                    } else r.h = @max(0, br.y - r.y);
                };
            }
            for (t.nodes[0..t.n_nodes], 0..) |*n, i| if (n.live and n.kind == .area and i != t.maximized and t.floatOf(@intCast(i)) == null) {
                out.shown[i] = false;
                out.rect[i] = .{};
            };
            out.rect[t.maximized] = r;
        }
        for (t.floats[0..t.n_floats], 0..) |f, k| {
            var r = f.rect;
            if (f.detached) {
                r.x = virt_base * @as(f32, @floatFromInt(t.detachedSlot(k) + 1));
                r.y = 0;
            }
            if (t.nodes[f.node].visible) t.layout(f.node, r, sizer, out, true);
        }
    }

    fn gapBetween(t: *const Tree, a: u16, b: u16) f32 {
        return if (t.nodes[a].kind == .bar or t.nodes[b].kind == .bar) 0 else 1;
    }

    fn layout(t: *const Tree, i: u16, r: Rect, sizer: ?Sizer, out: *Solution, shown: bool) void {
        out.rect[i] = r;
        out.shown[i] = shown;
        const n = &t.nodes[i];
        if (!n.isSplit()) return;
        const horiz = n.kind == .row;
        const extent = if (horiz) r.w else r.h;
        var vis: [max_children]u16 = undefined;
        var nv: usize = 0;
        for (n.kidSlice()) |k| {
            const kn = &t.nodes[k];
            if (!kn.visible or !shown) {
                t.layout(k, .{ .x = r.x, .y = r.y }, sizer, out, false);
                continue;
            }
            vis[nv] = k;
            nv += 1;
        }
        if (nv == 0) return;
        // a small window: a panel that would be squeezed below its minimum is left out (the last
        // one first) instead of shown as a sliver; it comes back when there is room
        var got: [max_children]f32 = @splat(0);
        while (t.squeeze(vis[0..nv], extent, sizer, out, &got)) |j| {
            t.layout(vis[j], .{ .x = r.x, .y = r.y }, sizer, out, false);
            std.mem.copyForwards(u16, vis[j .. nv - 1], vis[j + 1 .. nv]);
            nv -= 1;
        }
        var pos: f32 = if (horiz) r.x else r.y;
        for (vis[0..nv], 0..) |k, j| {
            if (j > 0) pos += t.gapBetween(vis[j - 1], k);
            const kr: Rect = if (horiz) .{ .x = pos, .y = r.y, .w = got[j], .h = r.h } else .{ .x = r.x, .y = pos, .w = r.w, .h = got[j] };
            t.layout(k, kr, sizer, out, true);
            pos += got[j];
        }
    }

    /// Sizes of the shown children along the split. Returns one to leave out (then ask again).
    fn squeeze(t: *const Tree, vis: []const u16, extent: f32, sizer: ?Sizer, out: *Solution, got: *[max_children]f32) ?usize {
        const nv = vis.len;
        got.* = @splat(0);
        var gaps: f32 = 0;
        for (1..nv) |j| gaps += t.gapBetween(vis[j - 1], vis[j]);
        const avail = @max(0, extent - gaps);
        // wanted fixed sizes (null = grow)
        var want: [max_children]?f32 = undefined;
        var reserve: f32 = 0; // grow nodes keep their minimum
        for (vis, 0..) |k, j| {
            want[j] = t.fixedSize(k, avail, sizer);
            if (want[j] == null) reserve += t.nodes[k].min;
        }
        // fixed nodes in order, each clamped to what is left after the others' wishes
        var sum_fixed: f32 = 0;
        for (vis, 0..) |k, j| {
            const w = want[j] orelse continue;
            var others: f32 = 0;
            for (0..nv) |m| if (m != j) {
                if (want[m]) |o| others += if (m < j) got[m] else o;
            };
            const room = @max(0, avail - reserve - others);
            out.max[k] = @max(0, avail - reserve - others);
            got[j] = @min(@max(w, 0), room);
            sum_fixed += got[j];
        }
        var n_grow: f32 = 0;
        for (0..nv) |j| if (want[j] == null) {
            n_grow += 1;
        };
        const rest = @max(0, avail - sum_fixed);
        var grow_left = rest;
        var grow_seen: f32 = 0;
        for (vis, 0..) |_, j| if (want[j] == null) {
            grow_seen += 1;
            got[j] = if (grow_seen == n_grow) grow_left else @round(rest / n_grow);
            grow_left -= got[j];
        };
        var j = nv;
        while (j > 0) {
            j -= 1;
            const kn = &t.nodes[vis[j]];
            if (nv > 1 and kn.collapse == .hide and want[j] != null and got[j] < kn.min - 0.5) return j;
        }
        return null;
    }

    fn fixedSize(t: *const Tree, k: u16, avail: f32, sizer: ?Sizer) ?f32 {
        const n = &t.nodes[k];
        if (n.collapse == .strip and n.collapsed) return strip_h;
        if (sizer) |s| if (s.size(s.ctx, t, k)) |v| return v;
        var v: f32 = if (n.ratio > 0) @round(n.ratio * avail) else if (n.size > 0) n.size else return null;
        if (n.min > 0) v = @max(v, n.min);
        if (n.max > 0) v = @min(v, n.max);
        return v;
    }

    /// Hit test on area rects (tree, then floats on top): the area (or bar) under (x, y).
    pub fn areaAt(t: *const Tree, s: *const Solution, x: f32, y: f32) ?u16 {
        var k = t.n_floats;
        while (k > 0) {
            k -= 1;
            const f = t.floats[k];
            if (s.shown[f.node] and s.rect[f.node].contains(x, y)) return t.leafAt(s, f.node, x, y);
        }
        if (t.root == nil) return null;
        return t.leafAt(s, t.root, x, y);
    }

    fn leafAt(t: *const Tree, s: *const Solution, i: u16, x: f32, y: f32) ?u16 {
        if (!s.shown[i] or !s.rect[i].contains(x, y)) return null;
        const n = &t.nodes[i];
        if (!n.isSplit()) return i;
        for (n.kidSlice()) |k| if (t.leafAt(s, k, x, y)) |a| return a;
        return null;
    }

    // ------------------------------------------------------------------ edits

    /// Split area `i` in two. The new area (editor `e`) takes `frac` of the space, on the
    /// right/bottom (or left/top with `new_first`). Returns the new area.
    pub fn split(t: *Tree, i: u16, dir: Split, frac: f32, e: Editor, new_first: bool) Error!u16 {
        if (!t.isArea(i) or t.nodes[i].kind == .bar) return error.NotArea;
        if (t.floatOf(i) != null) return error.NotArea;
        const kind: Kind = if (dir == .vertical) .row else .column;
        const f = std.math.clamp(frac, 0.05, 0.95);
        const par = t.nodes[i].parent;
        if (par == nil) return error.Root;
        // same direction as the parent and the area grows: insert a sibling, no new container
        const new_node = Node{ .kind = .area, .editor = e, .name = t.uniqueName(@tagName(e)), .ratio = 0 };
        const cont = try t.add(.{
            .kind = kind,
            .name = t.uniqueName("split"),
            .size = t.nodes[i].size,
            .ratio = t.nodes[i].ratio,
            .min = t.nodes[i].min,
            .max = t.nodes[i].max,
            .collapse = t.nodes[i].collapse,
            .toggle = t.nodes[i].toggle,
        });
        const at = t.indexIn(par, i).?;
        t.detachKid(i);
        t.attach(par, cont, at);
        const nn = t.add(new_node) catch |err| {
            // undo: put the area back
            t.detachKid(cont);
            t.nodes[cont].live = false;
            t.attach(par, i, at);
            return err;
        };
        const old = &t.nodes[i];
        old.size = 0;
        old.ratio = 0;
        old.max = 0;
        old.collapse = .none;
        old.toggle = .{};
        t.nodes[nn].ratio = if (new_first) f else f;
        if (new_first) {
            t.attach(cont, nn, 0);
            t.attach(cont, i, 1);
        } else {
            t.attach(cont, i, 0);
            t.attach(cont, nn, 1);
        }
        t.touch();
        return nn;
    }

    /// Join: area `keep` takes over the space of its neighbour `gone` (Blender's area join).
    /// They must be siblings, `gone` an area. A container left with one child is replaced by it.
    pub fn join(t: *Tree, keep: u16, gone: u16) Error!void {
        if (!t.isArea(keep) or !t.isArea(gone)) return error.NotArea;
        const par = t.nodes[keep].parent;
        if (par == nil or par != t.nodes[gone].parent or keep == gone) return error.NotJoinable;
        if (t.nodes[keep].kind == .bar or t.nodes[gone].kind == .bar) return error.NotJoinable;
        const a = t.indexIn(par, keep).?;
        const b = t.indexIn(par, gone).?;
        if (@max(a, b) - @min(a, b) != 1) return error.NotJoinable;
        // the kept area inherits the size of the pair: grow if either grew
        const kn = &t.nodes[keep];
        const gn = &t.nodes[gone];
        const grows = (kn.size == 0 and kn.ratio == 0) or (gn.size == 0 and gn.ratio == 0);
        if (grows) {
            kn.size = 0;
            kn.ratio = 0;
        } else if (kn.ratio > 0 and gn.ratio > 0) {
            kn.ratio = @min(0.95, kn.ratio + gn.ratio);
        } else {
            kn.size += gn.size;
        }
        t.detachKid(gone);
        t.freeSubtree(gone);
        t.collapseSingle(par);
        t.touch();
    }

    /// A split with one child left is replaced by that child (which takes the split's size).
    fn collapseSingle(t: *Tree, par: u16) void {
        const p = &t.nodes[par];
        if (p.n_kids != 1 or !p.isSplit()) return;
        const only = p.kids[0];
        const gp = p.parent;
        const o = &t.nodes[only];
        o.size = p.size;
        o.ratio = p.ratio;
        o.min = @max(o.min, p.min);
        o.max = p.max;
        if (p.collapse != .none) o.collapse = p.collapse;
        if (p.toggle.len > 0 and o.toggle.len == 0) o.toggle = p.toggle;
        if (gp == nil) {
            // the root itself: keep the root index, the child becomes the root
            t.detachKid(only);
            p.live = false;
            t.root = only;
            return;
        }
        const at = t.indexIn(gp, par).?;
        t.detachKid(only);
        t.detachKid(par);
        p.live = false;
        t.attach(gp, only, at);
    }

    /// Remove an area from the tree (its neighbours grow into its space).
    pub fn close(t: *Tree, i: u16) Error!void {
        if (t.floatOf(i)) |k| {
            t.removeFloat(k);
            t.freeSubtree(i);
            t.touch();
            return;
        }
        const par = t.nodes[i].parent;
        if (par == nil) return error.Root;
        t.detachKid(i);
        t.freeSubtree(i);
        t.collapseSingle(par);
        t.touch();
    }

    pub fn setEditor(t: *Tree, i: u16, e: Editor) void {
        if (t.nodes[i].editor == e) return;
        t.nodes[i].editor = e;
        t.touch();
    }

    /// Next editor of the area's view switch (`alt`), e.g. arrangement ⇄ session.
    pub fn swapEditor(t: *Tree, i: u16) void {
        const n = &t.nodes[i];
        if (n.n_alt < 2) return;
        var at: usize = 0;
        for (n.alts(), 0..) |e, j| if (e == n.editor) {
            at = j;
        };
        t.setEditor(i, n.alt[(at + 1) % n.n_alt]);
    }

    pub fn setVisible(t: *Tree, i: u16, on: bool) void {
        const n = &t.nodes[i];
        if (n.visible == on and !(on and n.collapsed)) return;
        n.visible = on;
        if (on) n.collapsed = false;
        t.touch();
    }

    /// Show/hide (or collapse to the strip, for `collapse = .strip` areas).
    pub fn toggleNode(t: *Tree, i: u16) void {
        const n = &t.nodes[i];
        if (n.collapse == .strip and n.visible) {
            n.collapsed = !n.collapsed;
            t.touch();
        } else t.setVisible(i, !n.visible);
    }

    /// Show `i` and every hidden ancestor (focus keys reveal what they focus).
    pub fn reveal(t: *Tree, i: u16) void {
        var k = i;
        while (k != nil) : (k = t.nodes[k].parent) {
            if (!t.nodes[k].visible or t.nodes[k].collapsed) {
                t.nodes[k].visible = true;
                t.nodes[k].collapsed = false;
                t.touch();
            }
        }
    }

    /// Divider between the `j`-th visible child of split `c` and the next one moved by `delta`
    /// points (positive = right/down). Resizes whichever side has a fixed size.
    pub fn resizeDivider(t: *Tree, s: *const Solution, a: u16, b: u16, delta: f32) void {
        const par = t.nodes[a].parent;
        if (par == nil or t.nodes[b].parent != par) return;
        const horiz = t.nodes[par].kind == .row;
        const pr = s.rect[par];
        const extent = if (horiz) pr.w else pr.h;
        const ra = s.rect[a];
        const rb = s.rect[b];
        const sa = if (horiz) ra.w else ra.h;
        const sb = if (horiz) rb.w else rb.h;
        const fixed_b = t.nodes[b].size > 0 or t.nodes[b].ratio > 0;
        const fixed_a = t.nodes[a].size > 0 or t.nodes[a].ratio > 0;
        // move the fixed one; if neither is fixed, make b a ratio
        if (fixed_b or !fixed_a) {
            const nb = std.math.clamp(sb - delta, @max(t.nodes[b].min, 1), @max(1, sb + sa - @max(t.nodes[a].min, 1)));
            setExtent(&t.nodes[b], nb, extent);
        } else {
            const na = std.math.clamp(sa + delta, @max(t.nodes[a].min, 1), @max(1, sa + sb - @max(t.nodes[b].min, 1)));
            setExtent(&t.nodes[a], na, extent);
        }
        t.touch();
    }

    fn setExtent(n: *Node, v: f32, parent_extent: f32) void {
        var x = @round(v);
        if (n.max > 0) x = @min(x, n.max);
        if (n.ratio > 0 or n.size == 0) {
            n.ratio = if (parent_extent > 0) std.math.clamp(x / parent_extent, 0.02, 0.98) else 0.5;
            n.size = 0;
        } else n.size = x;
    }

    // ------------------------------------------------------------------ floating / detached (D68)

    /// Take area `i` out of the tree and float it at `r` (window points). Its neighbours take
    /// its space; it remembers where it came from to dock back.
    pub fn float(t: *Tree, i: u16, r: Rect) Error!usize {
        if (!t.isArea(i)) return error.NotArea;
        if (t.floatOf(i)) |k| {
            t.floats[k].rect = r;
            t.floats[k].detached = false;
            t.touch();
            return k;
        }
        if (t.n_floats == max_floats) return error.TooManyFloats;
        const par = t.nodes[i].parent;
        if (par == nil) return error.Root;
        // remember the neighbour to dock back next to
        const at = t.indexIn(par, i).?;
        const pk = t.nodes[par].kind;
        var home = Name{};
        var side: Side = .right;
        const sib: ?u16 = if (at > 0) t.nodes[par].kids[at - 1] else if (t.nodes[par].n_kids > 1) t.nodes[par].kids[1] else null;
        if (sib) |sb| {
            home = t.firstAreaName(sb);
            side = if (pk == .row) (if (at > 0) .right else .left) else (if (at > 0) .bottom else .top);
        }
        t.detachKid(i);
        t.collapseSingle(par);
        const n = &t.nodes[i];
        n.size = 0;
        n.ratio = 0;
        n.collapsed = false;
        n.visible = true;
        t.floats[t.n_floats] = .{ .node = i, .rect = r, .home = home, .home_side = side };
        t.n_floats += 1;
        if (t.maximized == i) t.maximized = nil;
        t.touch();
        return t.n_floats - 1;
    }

    fn firstAreaName(t: *const Tree, i: u16) Name {
        const n = &t.nodes[i];
        if (!n.isSplit()) return n.name;
        for (n.kidSlice()) |k| {
            const nm = t.firstAreaName(k);
            if (nm.len > 0) return nm;
        }
        return .{};
    }

    /// Float `k` becomes its own OS window (`w`×`h` points), or back to floating at `r`.
    pub fn setDetached(t: *Tree, k: usize, on: bool, r: Rect) void {
        const f = &t.floats[k];
        f.detached = on;
        f.rect = r;
        t.touch();
    }

    fn removeFloat(t: *Tree, k: usize) void {
        for (k..t.n_floats - 1) |j| t.floats[j] = t.floats[j + 1];
        t.n_floats -= 1;
    }

    /// Bring float `k` to the front (drawn last, hit first).
    pub fn raise(t: *Tree, k: usize) usize {
        if (k + 1 == t.n_floats) return k;
        const f = t.floats[k];
        t.removeFloat(k);
        t.floats[t.n_floats] = f;
        t.n_floats += 1;
        return t.n_floats - 1;
    }

    /// Dock float `k` into the tree next to area `target` (`side`), taking `frac` of its space;
    /// `.center` swaps it in place of the target (which floats where the float was).
    pub fn dock(t: *Tree, k: usize, target: u16, side: Side, frac: f32) Error!void {
        if (k >= t.n_floats) return error.NotFloating;
        if (!t.isArea(target) or t.floatOf(target) != null) return error.NotArea;
        const fnode = t.floats[k].node;
        const par = t.nodes[target].parent;
        if (par == nil) return error.Root;
        if (side == .center) {
            const r = t.floats[k].rect;
            const det = t.floats[k].detached;
            // the target takes the float's place, the float takes the target's
            const tn = t.nodes[target];
            const at = t.indexIn(par, target).?;
            t.detachKid(target);
            t.attach(par, fnode, at);
            t.nodes[fnode].size = tn.size;
            t.nodes[fnode].ratio = tn.ratio;
            t.nodes[fnode].min = tn.min;
            t.nodes[fnode].collapse = tn.collapse;
            t.nodes[target].size = 0;
            t.nodes[target].ratio = 0;
            t.floats[k] = .{ .node = target, .rect = r, .detached = det, .home = t.nodes[fnode].name, .home_side = .center };
            t.touch();
            return;
        }
        const dir: Split = if (side == .left or side == .right) .vertical else .horizontal;
        const new_first = side == .left or side == .top;
        // split the target with a placeholder, then put the float's node where it went
        const ph = try t.split(target, dir, frac, .empty, new_first);
        const cont = t.nodes[ph].parent;
        const at = t.indexIn(cont, ph).?;
        const ratio = t.nodes[ph].ratio;
        t.detachKid(ph);
        t.nodes[ph].live = false;
        t.attach(cont, fnode, at);
        const fnn = &t.nodes[fnode];
        fnn.ratio = ratio;
        fnn.size = 0;
        fnn.max = 0;
        t.removeFloat(k);
        t.touch();
    }

    /// Dock float `k` back where it came from (next to its home area), else at the right of the
    /// first split under the root.
    pub fn dockHome(t: *Tree, k: usize) Error!void {
        const f = t.floats[k];
        if (t.find(f.home.slice())) |h| if (t.floatOf(h) == null and t.nodes[h].parent != nil) {
            return t.dock(k, h, if (f.home_side == .center) .right else f.home_side, 0.3);
        };
        // fallback: the largest grow area
        var best: u16 = nil;
        for (t.nodes[0..t.n_nodes], 0..) |*n, i| if (n.live and n.kind == .area and n.parent != nil and t.floatOf(@intCast(i)) == null and n.size == 0 and n.ratio == 0) {
            best = @intCast(i);
            break;
        };
        if (best == nil) return error.NotFound;
        return t.dock(k, best, .right, 0.3);
    }

    // ------------------------------------------------------------------ copying

    /// Number of live areas in the tree (not floating).
    pub fn countAreas(t: *const Tree) usize {
        var n: usize = 0;
        for (t.nodes[0..t.n_nodes], 0..) |*x, i| if (x.live and x.kind == .area and t.floatOf(@intCast(i)) == null) {
            n += 1;
        };
        return n;
    }

    /// Debug check: parent/child links agree, the root has no parent, no dead node is linked.
    pub fn validate(t: *const Tree) bool {
        if (t.root == nil or !t.nodes[t.root].live or t.nodes[t.root].parent != nil) return false;
        for (t.nodes[0..t.n_nodes], 0..) |*n, i| {
            if (!n.live) continue;
            for (n.kidSlice()) |k| {
                if (!t.nodes[k].live or t.nodes[k].parent != i) return false;
            }
            if (n.parent != nil) {
                if (!t.nodes[n.parent].live or t.indexIn(n.parent, @intCast(i)) == null) return false;
            } else if (i != t.root and t.floatOf(@intCast(i)) == null) return false;
            if (n.isSplit() and n.n_kids == 0) return false;
        }
        return true;
    }
};

/// The 3DAW Default workspace (the M1–M5 layout): control bar 40, arrangement, bottom area
/// (devices ⇄ piano roll) whose height the view keeps per editor. Built in, so the app (and
/// the tests) work without preset files; `design/presets/3daw-default.zon` is the same tree.
pub fn defaultTree() Tree {
    var t = Tree{};
    const root = t.add(.{ .kind = .column, .name = Name.from("window") }) catch unreachable;
    t.root = root;
    _ = t.addChild(root, .{ .kind = .bar, .name = Name.from("control_bar"), .size = 40, .editor = .control_bar }) catch unreachable;
    const main = t.addChild(root, .{ .kind = .area, .name = Name.from("main"), .min = 22, .editor = .arrangement }) catch unreachable;
    t.nodes[main].alt = .{ .arrangement, .session, .empty, .empty };
    t.nodes[main].n_alt = 2;
    const det = t.addChild(root, .{ .kind = .area, .name = Name.from("detail"), .size = 194, .min = 22, .collapse = .strip, .editor = .device_chain }) catch unreachable;
    t.nodes[det].alt = .{ .device_chain, .clip, .empty, .empty };
    t.nodes[det].n_alt = 2;
    return t;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn solved(t: *const Tree, w: f32, h: f32) Solution {
    var s: Solution = .{};
    t.solve(.{ .w = w, .h = h }, null, &s);
    return s;
}

test "area tree: default workspace solves like the M1 layout" {
    const t = defaultTree();
    try testing.expect(t.validate());
    const s = solved(&t, 1440, 900);
    const bar = t.find("control_bar").?;
    const main = t.find("main").?;
    const det = t.find("detail").?;
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 1440, .h = 40 }, s.rect[bar]);
    try testing.expectEqual(Rect{ .x = 0, .y = 40, .w = 1440, .h = 900 - 40 - 194 - 1 }, s.rect[main]);
    try testing.expectEqual(Rect{ .x = 0, .y = 900 - 194, .w = 1440, .h = 194 }, s.rect[det]);
    // the bottom area can grow until the arrangement keeps its 22 pt (ruler)
    try testing.expectEqual(@as(f32, 900 - 40 - 22 - 1), s.max[det]);
}

test "area tree: split, join and close keep the tree valid" {
    var t = defaultTree();
    const main = t.find("main").?;
    const b = try t.split(main, .vertical, 0.25, .browser, true);
    try testing.expect(t.validate());
    var s = solved(&t, 1000, 600);
    try testing.expectApproxEqAbs(@as(f32, 0.25 * 999), s.rect[b].w, 1);
    try testing.expectEqual(@as(f32, 0), s.rect[b].x);
    try testing.expectEqual(s.rect[b].w + 1, s.rect[main].x); // 1 pt divider
    try testing.expectEqual(@as(f32, 1000), s.rect[b].w + 1 + s.rect[main].w);
    // split again inside the same row, then join back
    const m2 = try t.split(main, .horizontal, 0.5, .mixer, false);
    try testing.expect(t.validate());
    s = solved(&t, 1000, 600);
    try testing.expectEqual(s.rect[main].x, s.rect[m2].x);
    try testing.expect(s.rect[m2].y > s.rect[main].y);
    try testing.expectEqual(@as(usize, 4), t.countAreas());
    try t.join(main, m2);
    try testing.expect(t.validate());
    try testing.expectEqual(@as(usize, 3), t.countAreas());
    try t.join(main, b);
    try testing.expect(t.validate());
    s = solved(&t, 1000, 600);
    try testing.expectEqual(Rect{ .x = 0, .y = 40, .w = 1000, .h = 600 - 40 - 194 - 1 }, s.rect[main]);
    // not neighbours / not siblings
    try testing.expectError(error.NotJoinable, t.join(main, t.find("control_bar").?));
    const det = t.find("detail").?;
    try t.close(det);
    try testing.expect(t.validate());
    s = solved(&t, 1000, 600);
    try testing.expectEqual(@as(f32, 560), s.rect[main].h);
}

test "area tree: hide, strip collapse, reveal, maximise" {
    var t = defaultTree();
    const det = t.find("detail").?;
    const main = t.find("main").?;
    t.toggleNode(det); // strip
    var s = solved(&t, 800, 600);
    try testing.expectEqual(strip_h, s.rect[det].h);
    t.toggleNode(det);
    t.setVisible(det, false);
    s = solved(&t, 800, 600);
    try testing.expect(!s.shown[det]);
    try testing.expectEqual(@as(f32, 560), s.rect[main].h);
    t.reveal(det);
    s = solved(&t, 800, 600);
    try testing.expect(s.shown[det]);
    t.maximized = det;
    s = solved(&t, 800, 600);
    try testing.expect(!s.shown[main]);
    try testing.expectEqual(Rect{ .x = 0, .y = 40, .w = 800, .h = 560 }, s.rect[det]);
}

test "area tree: divider drag resizes the fixed side, ratios follow the parent" {
    var t = defaultTree();
    const main = t.find("main").?;
    const det = t.find("detail").?;
    var s = solved(&t, 800, 600);
    t.resizeDivider(&s, main, det, -100); // drag up: the bottom area grows
    s = solved(&t, 800, 600);
    try testing.expectEqual(@as(f32, 294), s.rect[det].h);
    const b = try t.split(main, .vertical, 0.5, .browser, false);
    s = solved(&t, 800, 600);
    t.resizeDivider(&s, main, b, 200);
    s = solved(&t, 1600, 600); // ratio: scales with the window
    try testing.expectApproxEqAbs(@as(f32, 1599 * (1 - 599.0 / 799.0)), s.rect[b].w, 2);
}

test "area tree: float, detach, dock back home" {
    var t = defaultTree();
    const main = t.find("main").?;
    const b = try t.split(main, .vertical, 0.25, .browser, true);
    const k = try t.float(b, .{ .x = 100, .y = 100, .w = 300, .h = 400 });
    try testing.expect(t.validate());
    var s = solved(&t, 1000, 600);
    try testing.expectEqual(Rect{ .x = 100, .y = 100, .w = 300, .h = 400 }, s.rect[b]);
    try testing.expectEqual(@as(f32, 1000), s.rect[main].w); // the split collapsed: main has it all
    try testing.expectEqual(b, t.areaAt(&s, 150, 150).?); // floats are on top
    try testing.expectEqual(main, t.areaAt(&s, 50, 150).?);
    t.setDetached(k, true, .{ .w = 500, .h = 300 });
    s = solved(&t, 1000, 600);
    try testing.expectEqual(Rect{ .x = virt_base, .y = 0, .w = 500, .h = 300 }, s.rect[b]);
    try testing.expectEqual(main, t.areaAt(&s, 150, 150).?);
    try testing.expectEqual(b, t.areaAt(&s, virt_base + 10, 10).?);
    try t.dockHome(k);
    try testing.expect(t.validate());
    try testing.expectEqual(@as(u8, 0), t.n_floats);
    s = solved(&t, 1000, 600);
    try testing.expectEqual(@as(f32, 0), s.rect[b].x); // back on the left of main
    try testing.expect(s.rect[main].x > 200);
    // dock into the middle = swap
    const k2 = try t.float(b, .{ .x = 10, .y = 10, .w = 100, .h = 100 });
    try t.dock(k2, t.find("detail").?, .center, 0.5);
    try testing.expect(t.validate());
    try testing.expectEqual(Editor.device_chain, t.nodes[t.floats[0].node].editor);
    try testing.expectEqual(Editor.browser, t.nodes[b].editor);
    try testing.expect(t.nodes[b].parent != nil);
}

test "area tree: names are unique, editors parse with aliases" {
    var t = defaultTree();
    const a = try t.split(t.find("main").?, .vertical, 0.5, .browser, false);
    const b = try t.split(t.find("main").?, .vertical, 0.5, .browser, false);
    try testing.expect(!std.mem.eql(u8, t.nodes[a].name.slice(), t.nodes[b].name.slice()));
    try testing.expectEqual(Editor.device_chain, Editor.parse("devices").?);
    try testing.expectEqual(Editor.clip, Editor.parse("piano_roll").?);
    try testing.expectEqual(Editor.session, Editor.parse("session").?);
    try testing.expect(Editor.parse("nope") == null);
}
