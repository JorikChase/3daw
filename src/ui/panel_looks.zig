//! D196: any panel in any look. Every panel (area) can carry its own look and palette (theme ids on
//! its layout node, saved with the layout); empty = same as the app. While a panel draws, the
//! View's tokens are the panel's (`begin` / `end`): each panel reads `v.tok` as before and needs
//! no code of its own. A look never changes layout (theme.lockLayout), so hit areas, the MCP tree
//! and handlers need no swap. Resolved tokens are cached by look + palette.
const std = @import("std");
const tk = @import("tokens.zig");
const lk = @import("look.zig");
const prim = @import("prim.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const aero = @import("aero_ui.zig");
const wsp = @import("workspace.zig");
const sp = @import("style_packs.zig");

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
    pack: struct { id: at.Name },
};

/// D204: Zen-Browser color/atmosphere transforms + Blender-Preferences app-wide widget overrides.
/// Every optional field defaults to `null` (= keep the active theme's own value).
pub const StyleOverride = struct {
    // Blender-style widget & chrome overrides
    button: ?lk.ButtonStyle = null,
    knob: ?lk.KnobStyle = null,
    bar: ?lk.BarStyle = null,
    meter: ?lk.MeterStyle = null,
    tab: ?lk.TabStyle = null,
    handle: ?lk.HandleStyle = null,
    corner: ?prim.Corner = null,
    radius: ?f32 = null,
    frame: ?lk.Frame = null,
    brackets: ?bool = null,
    screws: ?bool = null,
    viz: ?lk.VizStyle = null,
    monochrome: ?bool = null,
    numerals: ?lk.Numerals = null,
    label_case: ?lk.Case = null,
    glow: ?f32 = null,
    // Zen-Browser live color & atmosphere controls
    hue: f32 = 0,
    saturation: f32 = 1,
    lightness: f32 = 0,
    contrast: f32 = 1,
    tint_color: tk.Rgba = 0,
    tint_strength: f32 = 0,
    accent_color: tk.Rgba = 0,

    pub fn isEmpty(o: StyleOverride) bool {
        return o.button == null and o.knob == null and o.bar == null and o.meter == null and
            o.tab == null and o.handle == null and o.corner == null and o.radius == null and
            o.frame == null and o.brackets == null and o.screws == null and o.viz == null and
            o.monochrome == null and o.numerals == null and o.label_case == null and o.glow == null and
            @abs(o.hue) < 0.1 and @abs(o.saturation - 1) < 0.005 and @abs(o.lightness) < 0.005 and
            @abs(o.contrast - 1) < 0.005 and (o.tint_color == 0 or o.tint_strength < 0.005) and
            o.accent_color == 0;
    }

    pub fn apply(o: StyleOverride, t: *tk.Tokens) void {
        if (o.isEmpty()) return;
        const theme = @import("theme.zig");
        const l = &t.look;
        if (o.button) |x| l.control.button = x;
        if (o.knob) |x| l.control.knob = x;
        if (o.bar) |x| l.control.bar = x;
        if (o.meter) |x| l.control.meter = x;
        if (o.tab) |x| l.control.tab = x;
        if (o.handle) |x| l.control.handle = x;
        if (o.corner) |c| {
            const classes = [_]lk.Class{ .panel, .device, .display, .control, .chip, .button, .header, .clip, .readout, .overlay };
            for (classes) |cl| l.shape[@intFromEnum(cl)].corner = @splat(c);
        }
        if (o.radius) |r| {
            const rr = std.math.clamp(r, 0, 12);
            t.radius_sm = rr;
            t.radius_md = std.math.clamp(rr * 1.4, rr, 14);
            t.overlay_radius = @max(rr, 4);
            const classes = [_]lk.Class{ .control, .chip, .button, .clip, .device, .display, .readout };
            for (classes) |cl| l.shape[@intFromEnum(cl)].size = @splat(rr);
        }
        if (o.frame) |f| {
            l.shape[@intFromEnum(lk.Class.device)].frame = f;
            l.shape[@intFromEnum(lk.Class.panel)].frame = f;
        }
        if (o.brackets) |b| l.shape[@intFromEnum(lk.Class.device)].brackets = if (b) 8 else 0;
        if (o.screws) |sc| l.shape[@intFromEnum(lk.Class.device)].screws = sc;
        if (o.viz) |vz| {
            l.viz.spectrum = vz;
            l.viz.waveform = vz;
            l.viz.gr = vz;
            l.viz.pitch = vz;
            l.viz.curve = vz;
        }
        if (o.monochrome) |m| l.viz.monochrome = m;
        if (o.numerals) |n| l.type.numerals = n;
        if (o.label_case) |lc| l.type.label_case = lc;
        if (o.glow) |g| l.glow = std.math.clamp(g, 0, 1.5);

        var touched_color = false;
        if (o.tint_color != 0 and o.tint_strength > 0.005) {
            const amt = std.math.clamp(o.tint_strength, 0, 0.45);
            const tc = o.tint_color | 0xff000000;
            const blend = struct {
                fn f(dst: tk.Rgba, tint: tk.Rgba, k: f32) tk.Rgba {
                    const a: u8 = @intCast((dst >> 24) & 0xff);
                    return tk.withAlpha(tk.mix(dst, tint, k), a);
                }
            }.f;
            t.bg_app = blend(t.bg_app, tc, amt);
            t.surface_panel = blend(t.surface_panel, tc, amt * 0.9);
            t.surface_inset = blend(t.surface_inset, tc, amt * 0.75);
            t.surface_raised = blend(t.surface_raised, tc, amt * 0.85);
            t.area_header = blend(t.area_header, tc, amt * 0.95);
            l.device_body = blend(l.device_body, tc, amt * 0.85);
            l.track_plate = blend(l.track_plate, tc, amt * 0.85);
            l.display_well = blend(l.display_well, tc, amt * 0.65);
            if (t.arrangement_lane != 0) t.arrangement_lane = blend(t.arrangement_lane, tc, amt * 0.8);
            touched_color = true;
        }
        if (o.accent_color != 0) {
            const ac = theme.readable(o.accent_color | 0xff000000, theme.over(t.surface_panel, t.bg_app), 3.0);
            t.accent = ac;
            t.accent_soft = tk.mix(t.surface_panel, ac, 0.30);
            t.selection_inactive = tk.mix(t.surface_panel, ac, 0.16);
            t.loop_bar = ac;
            touched_color = true;
        }
        const xf = lk.Transform{
            .hue = std.math.clamp(o.hue, -180, 180),
            .saturation = std.math.clamp(o.saturation, 0, 2),
            .lightness = std.math.clamp(o.lightness, -0.35, 0.35),
            .contrast = std.math.clamp(o.contrast, 0.6, 1.6),
        };
        if (!xf.isIdentity()) {
            const prev = l.transform;
            l.transform = xf;
            theme.applyTransform(t);
            l.transform = prev;
            touched_color = true;
        }
        if (touched_color) theme.fixText(t);
    }
};

/// One step of the layout / look undo (⌘Z in the Layout & Look sheet).
const Snap = struct { ws: at.Name, tree: at.Tree, sizes: av.Sizes, look: at.Name, pal: at.Name, glass_off: bool, style: StyleOverride, active_pack: at.Name };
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
    /// D204: live Zen + Blender style overrides layered on top of the active look & palette.
    style: StyleOverride = .{},
    /// R36: active curated Style Pack id ("" = none / custom) and panel role pairing preference.
    active_pack: at.Name = .{},
    pair_panels: bool = true,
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
    if ((v.plook.pv == .app or v.plook.pv == .pack) and v.plook.raw != null) return &v.plook.base;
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
    s.style.apply(&s.base);
    s.pv = .none;
    v.tok = s.base;
    v.theme_gen +%= 1;
}

/// D204: update the live Zen + Blender style overrides and re-resolve tokens immediately.
pub fn setStyle(v: *View, o: StyleOverride) void {
    endPreview(v);
    v.plook.active_pack = .{};
    v.plook.style = o;
    refreshApp(v);
}

/// D204: clear all live style overrides back to the active look's native defaults.
pub fn resetStyle(v: *View) void {
    setStyle(v, .{});
}

/// R36: 1-click apply of a curated StylePack (base look, palette, glass, StyleOverride, and
/// optional role-based panel pairings). Undoable in a single ⌘Z via `mark(v)`.
pub fn applyPack(v: *View, pack: *const sp.StylePack, apply_pairings: bool) void {
    endPreview(v);
    mark(v);
    const s = &v.plook;
    s.active_pack = .from(pack.id);
    s.style = pack.style;
    if (pack.glass_off) |goff| v.glass_off = goff;
    if (apply_pairings) {
        const t = av.tree(v);
        var touched = false;
        for (t.nodes[0..t.n_nodes], 0..) |*n, i| {
            if (!n.live or !t.isArea(@intCast(i))) continue;
            n.look = .{};
            n.palette = .{};
            n.glass = .auto;
            if (sp.pairingFor(pack, n.editor)) |pr| {
                n.look = .from(pr.look);
                n.palette = .from(pr.palette);
                if (pr.glass) |g| n.glass = g;
            }
            touched = true;
        }
        if (touched) t.touch();
    }
    const cur = appTok(v).look.id.slice();
    if (std.mem.eql(u8, cur, pack.base_look)) {
        s.pal = .from(pack.base_palette);
        refreshApp(v);
    } else {
        s.pal_next = .from(pack.base_palette);
        if (s.loader) |ld| {
            var loaded: tk.Tokens = .{};
            if (ld.load(ld.ctx, pack.base_look, "", &loaded)) {
                setApp(v, &loaded);
            } else {
                refreshApp(v);
            }
        } else {
            refreshApp(v);
        }
        v.req(.{ .set_look = .{ .id = pack.base_look } });
    }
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
        .pack => |x| if (s.pv.pack.id.eql(x.id.slice())) return,
    };
    endPreview(v);
    if (p == .app) {
        if (s.raw == null) s.raw = v.tok;
        const t = tokens(v, p.app.look.slice(), p.app.pal.slice()) orelse return;
        s.base = v.tok;
        v.tok = t.*;
        v.theme_gen +%= 1;
    } else if (p == .pack) {
        const pack = sp.find(p.pack.id.slice()) orelse return;
        if (s.raw == null) s.raw = v.tok;
        const t = tokens(v, pack.base_look, pack.base_palette) orelse return;
        var tok = t.*;
        pack.style.apply(&tok);
        s.base = v.tok;
        v.tok = tok;
        v.theme_gen +%= 1;
    }
    s.pv = p;
}

pub fn endPreview(v: *View) void {
    const s = &v.plook;
    if (s.pv == .app or s.pv == .pack) {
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
    x.* = .{ .ws = w.id, .tree = w.tree, .sizes = w.sizes, .look = .from(appTok(v).look.id.slice()), .pal = v.plook.pal, .glass_off = v.glass_off, .style = v.plook.style, .active_pack = v.plook.active_pack };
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
    v.plook.style = x.style;
    v.plook.active_pack = x.active_pack;
    if (!std.mem.eql(u8, appTok(v).look.id.slice(), x.look.slice())) {
        s.pal_next = x.pal;
        if (s.loader) |ld| {
            var loaded: tk.Tokens = .{};
            if (ld.load(ld.ctx, x.look.slice(), "", &loaded)) {
                setApp(v, &loaded);
            } else refreshApp(v);
        } else refreshApp(v);
        v.req(.{ .set_look = .{ .id = v.batch.allocator().dupe(u8, x.look.slice()) catch return true } });
    } else {
        s.pal = x.pal;
        refreshApp(v);
    }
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
    e.aero_bubbles = false;
    e.rect(r, v.tok.bg_app | 0xff000000, 0, r);
    if (!l.aeroOn()) return;
    aero.emitBackdrop(v, e, r);
    if (l.aero.glass > 0) aero.glassPanel(e, l, r, false, r);
    e.aero_bubbles = true;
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

fn f32Bits(x: f32) u32 {
    return @bitCast(if (x == 0) @as(f32, 0) else x);
}

/// D204/R36: serialize active Style Pack + StyleOverride to compact ZON-friendly prefs.
pub fn toStylePrefs(s: *const State) wsp.StylePrefs {
    const o = s.style;
    return .{
        .pack = s.active_pack.slice(),
        .pair_panels = s.pair_panels,
        .button = if (o.button) |x| @tagName(x) else "",
        .knob = if (o.knob) |x| @tagName(x) else "",
        .bar = if (o.bar) |x| @tagName(x) else "",
        .meter = if (o.meter) |x| @tagName(x) else "",
        .tab = if (o.tab) |x| @tagName(x) else "",
        .handle = if (o.handle) |x| @tagName(x) else "",
        .corner = if (o.corner) |x| @tagName(x) else "",
        .radius = o.radius,
        .frame = if (o.frame) |x| @tagName(x) else "",
        .brackets = o.brackets,
        .screws = o.screws,
        .viz = if (o.viz) |x| @tagName(x) else "",
        .monochrome = o.monochrome,
        .numerals = if (o.numerals) |x| @tagName(x) else "",
        .label_case = if (o.label_case) |x| @tagName(x) else "",
        .glow = o.glow,
        .zen = .{
            .hue = if (o.hue == 0) 0 else o.hue,
            .saturation = o.saturation,
            .lightness = if (o.lightness == 0) 0 else o.lightness,
            .contrast = o.contrast,
            .tint_rgb = if (o.tint_color != 0) toRgb(o.tint_color) else 0,
            .tint_strength = if (o.tint_strength == 0) 0 else o.tint_strength,
            .accent_rgb = if (o.accent_color != 0) toRgb(o.accent_color) else 0,
        },
    };
}

/// D204/R36: parse ZON StylePrefs back into a live StyleOverride.
pub fn fromStylePrefs(p: *const wsp.StylePrefs) StyleOverride {
    return .{
        .button = if (p.button.len > 0) std.meta.stringToEnum(lk.ButtonStyle, p.button) else null,
        .knob = if (p.knob.len > 0) std.meta.stringToEnum(lk.KnobStyle, p.knob) else null,
        .bar = if (p.bar.len > 0) std.meta.stringToEnum(lk.BarStyle, p.bar) else null,
        .meter = if (p.meter.len > 0) std.meta.stringToEnum(lk.MeterStyle, p.meter) else null,
        .tab = if (p.tab.len > 0) std.meta.stringToEnum(lk.TabStyle, p.tab) else null,
        .handle = if (p.handle.len > 0) std.meta.stringToEnum(lk.HandleStyle, p.handle) else null,
        .corner = if (p.corner.len > 0) std.meta.stringToEnum(prim.Corner, p.corner) else null,
        .radius = p.radius,
        .frame = if (p.frame.len > 0) std.meta.stringToEnum(lk.Frame, p.frame) else null,
        .brackets = p.brackets,
        .screws = p.screws,
        .viz = if (p.viz.len > 0) std.meta.stringToEnum(lk.VizStyle, p.viz) else null,
        .monochrome = p.monochrome,
        .numerals = if (p.numerals.len > 0) std.meta.stringToEnum(lk.Numerals, p.numerals) else null,
        .label_case = if (p.label_case.len > 0) std.meta.stringToEnum(lk.Case, p.label_case) else null,
        .glow = p.glow,
        .hue = p.zen.hue,
        .saturation = p.zen.saturation,
        .lightness = p.zen.lightness,
        .contrast = p.zen.contrast,
        .tint_color = if (p.zen.tint_rgb != 0) tk.fromRgb24(p.zen.tint_rgb) else 0,
        .tint_strength = p.zen.tint_strength,
        .accent_color = if (p.zen.accent_rgb != 0) tk.fromRgb24(p.zen.accent_rgb) else 0,
    };
}

/// Hash style override & active pack deterministically (no struct padding or -0.0 jitter).
pub fn hashStyle(s: *const State, h: *std.hash.Wyhash) void {
    h.update(s.active_pack.slice());
    h.update(std.mem.asBytes(&s.pair_panels));
    const o = s.style;
    const tagOpt = struct {
        fn put(hh: *std.hash.Wyhash, x: anytype) void {
            if (x) |val| {
                const b: u8 = @as(u8, @intFromEnum(val)) + 1;
                hh.update(&.{b});
            } else hh.update(&.{0});
        }
        fn putBool(hh: *std.hash.Wyhash, x: ?bool) void {
            const b: u8 = if (x) |val| (if (val) 2 else 1) else 0;
            hh.update(&.{b});
        }
        fn putF32(hh: *std.hash.Wyhash, x: ?f32) void {
            if (x) |val| {
                hh.update(&.{1});
                const bits = f32Bits(val);
                hh.update(std.mem.asBytes(&bits));
            } else hh.update(&.{0});
        }
    };
    tagOpt.put(h, o.button);
    tagOpt.put(h, o.knob);
    tagOpt.put(h, o.bar);
    tagOpt.put(h, o.meter);
    tagOpt.put(h, o.tab);
    tagOpt.put(h, o.handle);
    tagOpt.put(h, o.corner);
    tagOpt.putF32(h, o.radius);
    tagOpt.put(h, o.frame);
    tagOpt.putBool(h, o.brackets);
    tagOpt.putBool(h, o.screws);
    tagOpt.put(h, o.viz);
    tagOpt.putBool(h, o.monochrome);
    tagOpt.put(h, o.numerals);
    tagOpt.put(h, o.label_case);
    tagOpt.putF32(h, o.glow);
    for ([_]f32{ o.hue, o.saturation, o.lightness, o.contrast, o.tint_strength }) |f| {
        const bits = f32Bits(f);
        h.update(std.mem.asBytes(&bits));
    }
    h.update(std.mem.asBytes(&o.tint_color));
    h.update(std.mem.asBytes(&o.accent_color));
}

/// From the prefs file: own palettes, style overrides, then the app's look and colours.
/// A look given on the command line (anything but the default) wins for the base theme,
/// while saved StyleOverrides / active Style Pack are always restored.
pub fn restore(v: *View, palettes: []const wsp.OwnPalette, look: []const u8, pal: []const u8, style: *const wsp.StylePrefs) void {
    const s = &v.plook;
    s.n_own = 0;
    for (palettes) |p| {
        if (s.n_own == max_own) break;
        s.own[s.n_own] = .{ .id = .from(p.id), .label = .from(if (p.label.len > 0) p.label else p.id), .bg = tk.fromRgb24(p.bg), .main = tk.fromRgb24(p.main), .second = tk.fromRgb24(p.second) };
        s.n_own += 1;
    }
    s.active_pack = .from(style.pack);
    s.pair_panels = style.pair_panels;
    s.style = fromStylePrefs(style);
    s.gen +%= 1;
    const cur = appTok(v).look.id.slice();
    if (std.mem.eql(u8, cur, "classic")) {
        if (look.len > 0 and !std.mem.eql(u8, look, cur)) {
            s.pal_next = .from(pal);
            s.look_next = .from(look);
            refreshApp(v);
            return;
        } else if (pal.len > 0) {
            setAppPalette(v, pal);
            return;
        }
    }
    refreshApp(v);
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
