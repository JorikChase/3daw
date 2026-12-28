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

pub const State = struct {
    loader: ?Loader = null,
    cache: std.ArrayList(*Entry) = .empty,
    /// `View.theme_gen` the cache was made at (an edited theme file reloads the panels too).
    gen: u32 = 0,
    /// The app's tokens while a panel's are in `v.tok`.
    app: tk.Tokens = .{},
    on: bool = false,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.clear(gpa);
        s.cache.deinit(gpa);
    }
    fn clear(s: *State, gpa: std.mem.Allocator) void {
        for (s.cache.items) |x| gpa.destroy(x);
        s.cache.clearRetainingCapacity();
    }
};

pub fn own(n: *const at.Node) bool {
    return n.look.len > 0 or n.palette.len > 0;
}

/// Tokens of a look + palette mix (null: no loader, or a theme that is gone: the app's stay).
pub fn tokens(v: *View, look: []const u8, pal: []const u8) ?*const tk.Tokens {
    const s = &v.plook;
    const ld = s.loader orelse return null;
    if (s.gen != v.theme_gen) {
        s.clear(v.gpa);
        s.gen = v.theme_gen;
    }
    for (s.cache.items) |x| if (x.look.eql(look) and x.pal.eql(pal)) return if (x.ok) &x.tok else null;
    if (s.cache.items.len >= 64) s.clear(v.gpa); // 22 looks by hover, and their palettes
    const x = v.gpa.create(Entry) catch return null;
    x.* = .{ .look = .from(look), .pal = .from(pal), .ok = false, .tok = .{} };
    s.cache.append(v.gpa, x) catch {
        v.gpa.destroy(x);
        return null;
    };
    x.ok = ld.load(ld.ctx, look, pal, &x.tok);
    return if (x.ok) &x.tok else null;
}

/// The tokens area `i` draws with (the app's when it has no look of its own).
pub fn of(v: *View, i: u16) *const tk.Tokens {
    const app = if (v.plook.on) &v.plook.app else &v.tok;
    const t = av.tree(v);
    if (i >= t.n_nodes) return app;
    const n = &t.nodes[i];
    if (!own(n)) return app;
    return tokens(v, if (n.look.len > 0) n.look.slice() else app.look.id.slice(), n.palette.slice()) orelse app;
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
