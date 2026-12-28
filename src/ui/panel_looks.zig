//! D196: any panel in any look. Every panel (area) can carry its own look and palette (theme ids on
//! its layout node, saved with the layout); empty = same as the app. While a panel draws, the
//! View's tokens are the panel's (`begin` / `end`): each panel reads `v.tok` as before and needs
//! no code of its own. A look never changes layout (theme.lockLayout), so hit areas, the MCP tree
//! and handlers need no swap. Resolved tokens are cached by look + palette.
const std = @import("std");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const aero = @import("aero_ui.zig");

const View = vw.View;
const Rect = draw.Rect;

/// Resolves look `id` in palette `pal`; the window, the web build and tests set it.
pub const Loader = struct {
    ctx: *anyopaque,
    load: *const fn (ctx: *anyopaque, id: []const u8, pal: []const u8, out: *tk.Tokens) bool,
};

/// The loader over a theme folder.
pub fn storeLoader(s: *@import("theme.zig").Store) Loader {
    return .{ .ctx = s, .load = struct {
        fn f(ctx: *anyopaque, id: []const u8, pal: []const u8, out: *tk.Tokens) bool {
            const st: *@import("theme.zig").Store = @ptrCast(@alignCast(ctx));
            out.* = st.mixOf(id, pal) catch |e| {
                std.log.warn("ui: panel look '{s}' / '{s}' did not load ({t})", .{ id, pal, e });
                return false;
            };
            return true;
        }
    }.f };
}

const Entry = struct { look: at.Name, pal: at.Name, ok: bool, tok: tk.Tokens };

/// A palette the user made from three colours.
pub const Own = struct { id: at.Name, label: at.Name, bg: tk.Rgba, main: tk.Rgba, second: tk.Rgba };
pub const max_own = 12;
/// Ids of the palette being made and of the colour under the pointer in its editor.
pub const draft_id = "own-draft";
pub const hover_id = "own-hover";

/// What a hovered card shows until the pointer leaves (nothing is changed).
pub const Preview = union(enum) {
    none,
    app: struct { look: at.Name, pal: at.Name },
    area: struct { i: u16, look: at.Name, pal: at.Name },
};

/// One step of the layout / look undo (⌘Z in the Layout & Look sheet).
const Snap = struct { ws: at.Name, tree: at.Tree, sizes: av.Sizes, look: at.Name, pal: at.Name, glass_off: bool };
const max_undo = 24;

pub const State = struct {
    loader: ?Loader = null,
    cache: std.ArrayList(*Entry) = .empty,
    /// Theme files or own palettes changed: the cache is stale.
    gen: u32 = 0,
    cache_gen: u32 = 0,
    /// The app's tokens while a panel's are in `v.tok`.
    app: tk.Tokens = .{},
    on: bool = false,
    /// The app look as loaded, and with its palette (what `v.tok` returns to after a preview).
    raw: ?tk.Tokens = null,
    base: tk.Tokens = .{},
    /// The app's palette ("" = the look's own).
    pal: at.Name = .{},
    /// Palette to use with the look that was just asked for (undo, start).
    pal_next: ?at.Name = null,
    /// The saved look, asked for in the first frame.
    look_next: ?at.Name = null,
    pv: Preview = .none,
    own: [max_own]Own = undefined,
    n_own: u8 = 0,
    draft: ?Own = null,
    hover: ?Own = null,
    undo: std.ArrayList(*Snap) = .empty,
    redo: std.ArrayList(*Snap) = .empty,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.clear(gpa);
        s.cache.deinit(gpa);
        for ([_]*std.ArrayList(*Snap){ &s.undo, &s.redo }) |l| {
            for (l.items) |x| gpa.destroy(x);
            l.deinit(gpa);
        }
    }
    fn clear(s: *State, gpa: std.mem.Allocator) void {
        for (s.cache.items) |x| gpa.destroy(x);
        s.cache.clearRetainingCapacity();
    }
    pub fn owns(s: *const State) []const Own {
        return s.own[0..s.n_own];
    }
    pub fn findOwn(s: *const State, id: []const u8) ?*const Own {
        if (std.mem.eql(u8, id, draft_id)) return if (s.draft) |*x| x else null;
        if (std.mem.eql(u8, id, hover_id)) return if (s.hover) |*x| x else null;
        for (s.own[0..s.n_own]) |*x| if (x.id.eql(id)) return x;
        return null;
    }
};

pub fn own(n: *const at.Node) bool {
    return n.look.len > 0 or n.palette.len > 0;
}

/// The colours of palette `pal` over `t`. False when there is no such palette.
fn applyPal(v: *View, t: *tk.Tokens, pal: []const u8) bool {
    if (pal.len == 0 or std.mem.eql(u8, pal, t.look.id.slice())) return true;
    const s = &v.plook;
    const theme = @import("theme.zig");
    const ld = s.loader orelse return false;
    var q: tk.Tokens = undefined;
    if (s.findOwn(pal)) |o| {
        var b: tk.Tokens = .{};
        _ = ld.load(ld.ctx, "studio-dark", "", &b);
        q = theme.paletteFrom(&b, o.bg, o.main, o.second);
    } else if (!ld.load(ld.ctx, pal, "", &q)) return false;
    theme.applyPalette(t, &q);
    return true;
}

/// Tokens of a look + palette mix (null: no loader, or a theme that is gone: the app's stay).
/// The pointer is good for this frame.
pub fn tokens(v: *View, look: []const u8, pal: []const u8) ?*const tk.Tokens {
    const s = &v.plook;
    const ld = s.loader orelse return null;
    if (s.gen != s.cache_gen) {
        s.clear(v.gpa);
        s.cache_gen = s.gen;
    }
    for (s.cache.items) |x| if (x.look.eql(look) and x.pal.eql(pal)) return if (x.ok) &x.tok else null;
    const x = v.gpa.create(Entry) catch return null;
    x.* = .{ .look = .from(look), .pal = .from(pal), .ok = false, .tok = .{} };
    s.cache.append(v.gpa, x) catch {
        v.gpa.destroy(x);
        return null;
    };
    x.ok = ld.load(ld.ctx, look, "", &x.tok) and applyPal(v, &x.tok, pal);
    return if (x.ok) &x.tok else null;
}

/// The app's own tokens, whatever is previewed or drawing now.
pub fn appTok(v: *const View) *const tk.Tokens {
    if (v.plook.pv == .app and v.plook.raw != null) return &v.plook.base;
    return if (v.plook.on) &v.plook.app else &v.tok;
}

/// `View.setTokens`: a look was loaded (or its file changed). A new look comes in its own colours.
pub fn setApp(v: *View, t: *const tk.Tokens) void {
    const s = &v.plook;
    const was: []const u8 = if (s.raw) |*r| r.look.id.slice() else v.tok.look.id.slice();
    if (s.pal_next) |p| s.pal = p else if (!std.mem.eql(u8, was, t.look.id.slice())) s.pal = .{};
    s.pal_next = null;
    s.raw = t.*;
    s.gen +%= 1;
    refreshApp(v);
}

fn refreshApp(v: *View) void {
    const s = &v.plook;
    if (s.raw == null) s.raw = v.tok;
    s.base = s.raw.?;
    if (!applyPal(v, &s.base, s.pal.slice())) s.pal = .{};
    s.pv = .none;
    v.tok = s.base;
    v.theme_gen +%= 1;
}

/// The app's palette ("" = the look's own colours).
pub fn setAppPalette(v: *View, pal: []const u8) void {
    endPreview(v);
    v.plook.pal = .from(pal);
    refreshApp(v);
}

/// Show `p` until the next call (`.none` = back to what is set).
pub fn preview(v: *View, p: Preview) void {
    const s = &v.plook;
    if (std.meta.activeTag(p) == std.meta.activeTag(s.pv)) switch (p) {
        .none => return,
        .app => |x| if (s.pv.app.look.eql(x.look.slice()) and s.pv.app.pal.eql(x.pal.slice())) return,
        .area => |x| if (s.pv.area.i == x.i and s.pv.area.look.eql(x.look.slice()) and s.pv.area.pal.eql(x.pal.slice())) return,
    };
    endPreview(v);
    if (p == .app) {
        if (s.raw == null) s.raw = v.tok;
        const t = tokens(v, p.app.look.slice(), p.app.pal.slice()) orelse return;
        s.base = v.tok;
        v.tok = t.*;
        v.theme_gen +%= 1;
    }
    s.pv = p;
}

pub fn endPreview(v: *View) void {
    const s = &v.plook;
    if (s.pv == .app) {
        v.tok = s.base;
        v.theme_gen +%= 1;
    }
    s.pv = .none;
}

/// Frame start: what the Layout & Look sheet previews, and a bounded cache.
pub fn tick(v: *View) void {
    if (v.plook.cache.items.len > 96) v.plook.gen +%= 1;
    if (v.plook.look_next) |x| {
        v.plook.look_next = null;
        if (v.batch.allocator().dupe(u8, x.slice())) |id| v.req(.{ .set_look = .{ .id = id } }) else |_| {}
    }
    @import("layout_look_ui.zig").tick(v);
}

// ------------------------------------------------------------------ own palettes

/// Add (or replace, by id) a palette; returns its id. Null when the list is full.
pub fn addOwn(v: *View, label: []const u8, bg: tk.Rgba, main: tk.Rgba, second: tk.Rgba) ?[]const u8 {
    const s = &v.plook;
    if (s.n_own == max_own) return null;
    var n: u32 = 1;
    var b: [32]u8 = undefined;
    const id = while (n < 1000) : (n += 1) {
        const x = std.fmt.bufPrint(&b, "own-{d}", .{n}) catch return null;
        if (s.findOwn(x) == null) break x;
    } else return null;
    var lb: [32]u8 = undefined;
    const l = if (label.len > 0) label else std.fmt.bufPrint(&lb, "My colours {d}", .{n}) catch "My colours";
    s.own[s.n_own] = .{ .id = .from(id), .label = .from(l), .bg = bg, .main = main, .second = second };
    s.n_own += 1;
    v.ws.saved_serial +%= 1;
    return s.own[s.n_own - 1].id.slice();
}

/// Delete an own palette: whatever used it goes back to its look's colours.
pub fn deleteOwn(v: *View, id: []const u8) void {
    const s = &v.plook;
    const nm = at.Name.from(id);
    for (s.own[0..s.n_own], 0..) |*x, i| if (x.id.eql(nm.slice())) {
        std.mem.copyForwards(Own, s.own[i .. s.n_own - 1], s.own[i + 1 .. s.n_own]);
        s.n_own -= 1;
        break;
    };
    for (v.ws.list.items) |w| for (w.tree.nodes[0..w.tree.n_nodes]) |*n| if (n.live and n.palette.eql(nm.slice())) {
        n.palette = .{};
        w.tree.touch();
    };
    s.gen +%= 1;
    if (s.pal.eql(nm.slice())) setAppPalette(v, "");
}

pub fn ownLabel(v: *const View, id: []const u8) ?[]const u8 {
    return if (v.plook.findOwn(id)) |x| x.label.slice() else null;
}

// ------------------------------------------------------------------ undo

fn snap(v: *View) ?*Snap {
    const w = av.cur(v);
    av.saveSizes(v, w);
    const x = v.gpa.create(Snap) catch return null;
    x.* = .{ .ws = w.id, .tree = w.tree, .sizes = w.sizes, .look = .from(appTok(v).look.id.slice()), .pal = v.plook.pal, .glass_off = v.glass_off };
    return x;
}

/// Before a layout or look change: remember how it was.
pub fn mark(v: *View) void {
    const s = &v.plook;
    for (s.redo.items) |x| v.gpa.destroy(x);
    s.redo.clearRetainingCapacity();
    if (s.undo.items.len == max_undo) v.gpa.destroy(s.undo.orderedRemove(0));
    const x = snap(v) orelse return;
    s.undo.append(v.gpa, x) catch v.gpa.destroy(x);
}

/// Take back (or do again) the last layout or look change. False when there is none.
pub fn step(v: *View, back: bool) bool {
    const s = &v.plook;
    const from = if (back) &s.undo else &s.redo;
    const to = if (back) &s.redo else &s.undo;
    endPreview(v);
    const x = from.pop() orelse return false;
    defer v.gpa.destroy(x);
    if (snap(v)) |y| to.append(v.gpa, y) catch v.gpa.destroy(y);
    if (av.findWs(v, x.ws.slice())) |k| {
        av.switchTo(v, k);
        const w = av.cur(v);
        const serial = w.tree.serial;
        w.tree = x.tree;
        w.tree.serial = serial +% 1;
        w.sizes = x.sizes;
        v.ws.detail = at.nil;
        v.ws.arr = at.nil;
        v.ws.bar = at.nil;
        av.restoreSizes(v, w);
        av.sync(v);
    }
    v.glass_off = x.glass_off;
    if (!std.mem.eql(u8, appTok(v).look.id.slice(), x.look.slice())) {
        s.pal_next = x.pal;
        v.req(.{ .set_look = .{ .id = v.batch.allocator().dupe(u8, x.look.slice()) catch return true } });
    } else if (!s.pal.eql(x.pal.slice())) setAppPalette(v, x.pal.slice());
    return true;
}

/// The tokens area `i` draws with (the app's when it has no look of its own).
pub fn of(v: *View, i: u16) *const tk.Tokens {
    const app = if (v.plook.on) &v.plook.app else &v.tok;
    const t = av.tree(v);
    if (i >= t.n_nodes) return app;
    const n = &t.nodes[i];
    var look = n.look.slice();
    var pal = n.palette.slice();
    if (v.plook.pv == .area and v.plook.pv.area.i == i) {
        look = v.plook.pv.area.look.slice();
        pal = v.plook.pv.area.pal.slice();
    }
    if (look.len + pal.len == 0) return app;
    return tokens(v, if (look.len > 0) look else app.look.id.slice(), pal) orelse app;
}

/// Area `i` draws next: its tokens become the View's. True = call `end` after it.
pub fn begin(v: *View, i: u16) bool {
    if (v.plook.on) return false;
    const t = of(v, i);
    if (t == &v.tok) return false;
    v.plook.app = v.tok;
    v.plook.on = true;
    v.tok = t.*;
    return true;
}

pub fn end(v: *View, was: bool) void {
    if (!was) return;
    v.tok = v.plook.app;
    v.plook.on = false;
}

/// The ground under a panel with its own look: the window's is the app's (its colour, or an Aero
/// look's sky and glass).
pub fn ground(v: *View, e: *draw.Emitter, r: Rect) void {
    const l = &v.tok.look;
    e.rect(r, v.tok.bg_app | 0xff000000, 0, r);
    if (!l.aeroOn()) return;
    aero.emitBackdrop(v, e, r);
    if (l.aero.glass > 0) aero.glassPanel(e, l, r, false, r);
}

/// `begin` plus the ground, for the docked areas the View draws itself.
pub fn beginDocked(v: *View, e: *draw.Emitter, i: u16) bool {
    if (i == at.nil or !begin(v, i)) return false;
    var s: at.Solution = .{};
    av.solve(v, &s);
    if (s.shown[i]) ground(v, e, s.rect[i]);
    return true;
}

/// The tokens under a point (hover and focus marks drawn after the panels).
pub fn under(v: *View, x: f32, y: f32) ?u16 {
    var s: at.Solution = .{};
    av.solve(v, &s);
    return av.tree(v).areaAt(&s, x, y);
}

/// Set a panel's own look and / or palette ("" = same as the app); null keeps that half.
pub fn set(v: *View, i: u16, look: ?[]const u8, pal: ?[]const u8) void {
    const t = av.tree(v);
    const n = &t.nodes[i];
    if (look) |x| n.look = .from(x);
    if (pal) |x| n.palette = .from(x);
    t.touch();
}

pub fn toRgb(c: tk.Rgba) u32 {
    return (c & 0xff) << 16 | (c & 0xff00) | (c >> 16 & 0xff);
}

/// From the prefs file: own palettes, then the app's look and colours. A look given on the command
/// line (anything but the default) wins.
pub fn restore(v: *View, palettes: []const @import("workspace.zig").OwnPalette, look: []const u8, pal: []const u8) void {
    const s = &v.plook;
    s.n_own = 0;
    for (palettes) |p| {
        if (s.n_own == max_own) break;
        s.own[s.n_own] = .{ .id = .from(p.id), .label = .from(if (p.label.len > 0) p.label else p.id), .bg = tk.fromRgb24(p.bg), .main = tk.fromRgb24(p.main), .second = tk.fromRgb24(p.second) };
        s.n_own += 1;
    }
    s.gen +%= 1;
    const cur = appTok(v).look.id.slice();
    if (!std.mem.eql(u8, cur, "classic")) return;
    if (look.len > 0 and !std.mem.eql(u8, look, cur)) {
        s.pal_next = .from(pal);
        s.look_next = .from(look);
    } else if (pal.len > 0) setAppPalette(v, pal);
}

/// `ui_palette`: the app's colours, or a new own palette from "bg,main,second" hex colours.
pub fn mcp(v: *View, id: []const u8, colors: []const u8, label: []const u8, w: *std.Io.Writer) !void {
    if (colors.len > 0) {
        var c: [3]tk.Rgba = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, colors, ", ");
        while (it.next()) |x| : (n += 1) {
            if (n == 3 or x.len != 7 or x[0] != '#') return error.BadColors;
            _ = std.fmt.parseInt(u32, x[1..], 16) catch return error.BadColors;
            c[n] = tk.parseHex(x);
        }
        if (n != 3) return error.BadColors;
        mark(v);
        setAppPalette(v, addOwn(v, label, c[0], c[1], c[2]) orelse return error.TooManyPalettes);
    } else if (id.len > 0) {
        const p: []const u8 = if (std.mem.eql(u8, id, "look")) "" else id;
        if (p.len > 0 and v.plook.findOwn(p) == null and tokens(v, p, "") == null) return error.ThemeNotFound;
        mark(v);
        setAppPalette(v, p);
    }
    try w.print("{{\"ok\":true,\"look\":\"{s}\",\"palette\":\"{s}\",\"own\":[", .{ appTok(v).look.id.slice(), v.plook.pal.slice() });
    for (v.plook.owns(), 0..) |*o, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("{{\"id\":\"{s}\",\"label\":", .{o.id.slice()});
        try View.jsonStrPub(w, o.label.slice());
        try w.print(",\"colors\":[\"#{x:0>6}\",\"#{x:0>6}\",\"#{x:0>6}\"]}}", .{ toRgb(o.bg), toRgb(o.main), toRgb(o.second) });
    }
    try w.writeAll("]}");
}
