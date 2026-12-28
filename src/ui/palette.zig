//! ⌘K command palette (D32–D34): a glass overlay (D26: glass only on overlays) with a text field
//! and results from the app's `PaletteProvider` in sections (actions, devices, plugins, tracks,
//! sounds). Sound rows show a licence badge (D34) and duration. Keys: ↑/↓, ⏎ runs/inserts, Esc.
//! Selecting a sound asks for a preview; dragging any row onto the timeline drops it there.
//! Instant (D36): no open/close animation.
//!
//! D50 (Spotlight-like): opens on scope `all` (everything local, never online sounds), results
//! grouped by section with the best match first as TOP HIT. Scope chips are hidden while the
//! user only types; moving the mouse over the palette or clicking in it reveals them (they stay).
//! Scopes by chip, ⌘1–⌘6 (⌘0 = All), or a typed prefix (`>` actions, `@`/`＠` tracks,
//! `#` devices & plugins, `s:` samples, `o:` online), which is consumed and shown as a token in
//! the field. Esc (first, when scoped) and Backspace on an empty field return to All.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

pub const max_rows = 12;
const header_h: f32 = 18;
const field_h: f32 = 40;
const chips_h: f32 = 28;

pub const scopes = [_]T.PaletteScope{ .all, .actions, .devices, .tracks, .samples, .online };

pub fn scopeLabel(sc: T.PaletteScope) []const u8 {
    return switch (sc) {
        .all => "All",
        .actions => "Actions",
        .devices => "Devices & Plugins",
        .tracks => "Tracks",
        .samples => "Samples",
        .online => "Online sounds",
    };
}

/// Display order of sections inside a result list.
fn sectionRank(sec: T.PaletteSection) u8 {
    return switch (sec) {
        .action => 0,
        .track => 1,
        .clip => 2,
        .device => 3,
        .plugin => 4,
        .sample => 5,
        .sound => 6,
    };
}

pub const State = struct {
    open: bool = false,
    text: [256]u8 = undefined,
    len: usize = 0,
    items: std.ArrayList(T.PaletteItem) = .empty,
    arena: std.heap.ArenaAllocator = undefined,
    gpa: std.mem.Allocator = undefined,
    sel: u32 = 0,
    scroll: u32 = 0, // first visible item
    last_rev: u64 = 0,
    dirty: bool = true,
    previewing: ?u64 = null,
    scope: T.PaletteScope = .all,
    chips_visible: bool = false,
    /// Item 0 is a TOP HIT (scope all, more than one result).
    top_hit: bool = false,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
    }
    pub fn deinit(s: *State) void {
        s.items.deinit(s.gpa);
        s.arena.deinit();
    }
    pub fn query(s: *const State) []const u8 {
        return s.text[0..s.len];
    }
};

pub fn sectionLabel(sec: T.PaletteSection) []const u8 {
    return switch (sec) {
        .action => "ACTIONS",
        .device => "DEVICES",
        .plugin => "PLUGINS",
        .track => "TRACKS",
        .sound => "ONLINE SOUNDS",
        .clip => "CLIPS",
        .sample => "SAMPLES",
    };
}

pub fn licenceLabel(l: T.Licence) []const u8 {
    return switch (l) {
        .cc0 => "CC0",
        .cc_by => "CC BY",
        .cc_by_sa => "BY-SA",
        .cc_by_nc => "BY-NC",
        .other => "?",
    };
}

/// D34 badge colours from existing tokens (tokens.json has no licence.* group yet).
pub fn licenceColor(t: *const tk.Tokens, l: T.Licence) tk.Rgba {
    return switch (l) {
        .cc0 => t.state_play,
        .cc_by, .cc_by_sa => t.accent,
        .cc_by_nc, .other => t.state_warn,
    };
}

fn sinkAdd(ctx: *anyopaque, item: T.PaletteItem) void {
    const s: *State = @ptrCast(@alignCast(ctx));
    const a = s.arena.allocator();
    var it = item;
    it.title = a.dupe(u8, item.title) catch return;
    it.detail = a.dupe(u8, item.detail) catch return;
    s.items.append(s.gpa, it) catch {};
}

pub fn toggle(v: *View) void {
    if (v.pal.open) return close(v);
    v.pal.open = true;
    v.pal.len = 0;
    v.pal.sel = 0;
    v.pal.scroll = 0;
    v.pal.dirty = true;
    v.pal.scope = .all;
    v.pal.chips_visible = false;
    v.dialog = .none;
}

/// Open the palette on `q` (D122: the workspace menu's Rename… opens it on "rename workspace ").
pub fn openWith(v: *View, q: []const u8) void {
    if (v.pal.open) close(v);
    toggle(v);
    text(v, q);
}

pub fn close(v: *View) void {
    v.pal.open = false;
    if (v.pal.previewing != null) v.req(.preview_stop);
    v.pal.previewing = null;
}

pub fn text(v: *View, s: []const u8) void {
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f) continue;
        if (v.pal.len >= v.pal.text.len) break;
        v.pal.text[v.pal.len] = ch;
        v.pal.len += 1;
    }
    applyPrefix(v);
    v.pal.dirty = true;
}

pub fn setScope(v: *View, sc: T.PaletteScope) void {
    if (v.pal.scope == sc) return;
    v.pal.scope = sc;
    v.pal.dirty = true;
}

/// A scope prefix at the start of the query (only while on All) is consumed.
fn applyPrefix(v: *View) void {
    if (v.pal.scope != .all) return;
    const q = v.pal.text[0..v.pal.len];
    const P = struct { []const u8, T.PaletteScope };
    const prefixes = [_]P{ .{ ">", .actions }, .{ "@", .tracks }, .{ "\xEF\xBC\xA0", .tracks }, .{ "#", .devices }, .{ "s:", .samples }, .{ "S:", .samples }, .{ "o:", .online }, .{ "O:", .online } };
    for (prefixes) |pf| if (std.mem.startsWith(u8, q, pf[0])) {
        const n = pf[0].len;
        std.mem.copyForwards(u8, v.pal.text[0 .. v.pal.len - n], v.pal.text[n..v.pal.len]);
        v.pal.len -= n;
        setScope(v, pf[1]);
        return;
    };
}

pub fn run(v: *View, idx: u32) void {
    if (idx >= v.pal.items.items.len) return;
    const it = v.pal.items.items[idx];
    if (it.section == .action and it.key >= vw.av.pal_base) { // a view-local area/workspace action
        close(v);
        return vw.av.paletteRun(v, it.key);
    }
    v.req(.{ .palette_run = .{ .section = it.section, .key = it.key, .track = v.sel_track } });
    close(v);
}

pub fn key(v: *View, p: *const core.Project, k: T.Key, mods: T.Mods) void {
    // p: refresh before Return (below)
    const n: u32 = @intCast(v.pal.items.items.len);
    if (mods.cmd) switch (k) {
        .digit0 => return setScope(v, .all),
        .digit1, .digit2, .digit3, .digit4, .digit5, .digit6 => {
            v.pal.chips_visible = true;
            return setScope(v, scopes[@intFromEnum(k) - @intFromEnum(T.Key.digit1)]);
        },
        else => {},
    };
    switch (k) {
        .escape => if (v.pal.scope != .all) setScope(v, .all) else close(v),
        .enter => {
            // typed text not queried yet (keys and Return in one frame: fast typing, paste,
            // automation): query first, so Return runs the top result for what is in the field,
            // not a stale one from a shorter prefix (polish pass: "field" + Return added a Limiter)
            if (v.pal.dirty) refresh(v, p);
            run(v, v.pal.sel);
        },
        .down => if (n > 0) {
            v.pal.sel = @min(n - 1, v.pal.sel + 1);
        },
        .up => v.pal.sel -|= 1,
        // D79 3die orb launcher: ← / → walk round the ring (the top results), ⏎ runs the lit dot
        .left, .right => if (orbShown(v) and n > 0) {
            const ring: u32 = @min(orb_n, n);
            const s = if (v.pal.sel < ring) v.pal.sel else 0;
            v.pal.sel = if (k == .right) (s + 1) % ring else (s + ring - 1) % ring;
        },
        .backspace, .delete => {
            if (v.pal.len == 0 and v.pal.scope != .all) return setScope(v, .all); // empty field: back to All
            if (mods.cmd or mods.alt) v.pal.len = 0 else {
                // drop one UTF-8 character
                while (v.pal.len > 0) {
                    v.pal.len -= 1;
                    if ((v.pal.text[v.pal.len] & 0xC0) != 0x80) break;
                }
            }
            v.pal.dirty = true;
        },
        else => {},
    }
    keepVisible(v);
}

pub fn scroll(v: *View, dy: f32) void {
    const n: u32 = @intCast(v.pal.items.items.len);
    if (dy > 0 and v.pal.scroll + 1 < n) v.pal.scroll += 1;
    if (dy < 0) v.pal.scroll -|= 1;
}

fn keepVisible(v: *View) void {
    const vis_items = max_rows - 2; // leave room for section headers
    if (v.pal.sel < v.pal.scroll) v.pal.scroll = v.pal.sel;
    if (v.pal.sel >= v.pal.scroll + vis_items) v.pal.scroll = v.pal.sel + 1 - vis_items;
}

/// D50: keep only the scope's sections (online never in All), group by section in a fixed
/// order, and in All lift the best match to the top as the TOP HIT.
fn arrange(v: *View) void {
    var items = &v.pal.items;
    var w: usize = 0;
    for (items.items) |it| if (v.pal.scope.admits(it.section)) {
        items.items[w] = it;
        w += 1;
    };
    items.shrinkRetainingCapacity(w);
    var top: ?T.PaletteItem = null;
    if (v.pal.scope == .all and w > 1) {
        var bi: usize = 0;
        for (items.items, 0..) |it, i| if (it.score > items.items[bi].score) {
            bi = i;
        };
        top = items.orderedRemove(bi);
    }
    std.sort.insertion(T.PaletteItem, items.items, {}, struct {
        fn lt(_: void, a: T.PaletteItem, b: T.PaletteItem) bool {
            return sectionRank(a.section) < sectionRank(b.section);
        }
    }.lt);
    if (top) |t| items.insert(v.pal.gpa, 0, t) catch {};
    v.pal.top_hit = top != null;
}

/// Re-query when the text or the provider's revision changed; manage sound preview.
pub fn refresh(v: *View, p: *const core.Project) void {
    _ = p;
    if (!v.pal.open) return;
    if (v.palette_provider == null and v.pal.dirty) { // no app provider (tests): our own actions only
        v.pal.items.clearRetainingCapacity();
        _ = v.pal.arena.reset(.retain_capacity);
        const sink = T.PaletteSink{ .ctx = &v.pal, .addFn = sinkAdd };
        vw.av.paletteItems(v, v.pal.query(), v.pal.scope, &sink);
        arrange(v);
        v.pal.sel = 0;
        v.pal.scroll = 0;
    }
    if (v.palette_provider) |prov| {
        const rev = prov.revision(prov.ctx);
        if (v.pal.dirty or rev != v.pal.last_rev) {
            v.pal.items.clearRetainingCapacity();
            _ = v.pal.arena.reset(.retain_capacity);
            const sink = T.PaletteSink{ .ctx = &v.pal, .addFn = sinkAdd };
            if (prov.query_scoped) |qs| qs(prov.ctx, v.pal.query(), v.pal.scope, &sink) else if (prov.query) |q| q(prov.ctx, v.pal.query(), &sink);
            vw.av.paletteItems(v, v.pal.query(), v.pal.scope, &sink); // area + workspace actions (D27)
            arrange(v);
            v.pal.last_rev = rev;
            if (v.pal.dirty) {
                v.pal.sel = 0;
                v.pal.scroll = 0;
            }
        }
    }
    v.pal.dirty = false;
    const n: u32 = @intCast(v.pal.items.items.len);
    if (n == 0) v.pal.sel = 0 else v.pal.sel = @min(v.pal.sel, n - 1);
    const cur: ?T.PaletteItem = if (n > 0) v.pal.items.items[v.pal.sel] else null;
    if (cur != null and cur.?.section == .sound) {
        if (v.pal.previewing == null or v.pal.previewing.? != cur.?.key) {
            v.req(.{ .preview = .{ .key = cur.?.key } });
            v.pal.previewing = cur.?.key;
        }
    } else if (v.pal.previewing != null) {
        v.req(.preview_stop);
        v.pal.previewing = null;
    }
}

// ------------------------------------------------------------------ layout + drawing

const Row = struct { header: ?T.PaletteSection = null, item: u32 = 0, top_hit: bool = false };

fn visibleRows(v: *const View) usize {
    var buf: [max_rows]Row = undefined;
    return rowsInto(v, &buf).len;
}

fn rowsInto(v: *const View, out: *[max_rows]Row) []Row {
    var n: usize = 0;
    const items = v.pal.items.items;
    var i: u32 = v.pal.scroll;
    var prev: ?T.PaletteSection = null;
    while (i < items.len and n < max_rows) : (i += 1) {
        const top = v.pal.top_hit and i == 0;
        if (top or prev == null or prev.? != items[i].section) {
            if (n + 1 >= max_rows) break;
            out[n] = .{ .header = items[i].section, .top_hit = top };
            n += 1;
            prev = if (top) null else items[i].section;
        }
        out[n] = .{ .item = i };
        n += 1;
    }
    return out[0..n];
}

fn rowsHeight(v: *const View, n: usize) f32 {
    var buf: [max_rows]Row = undefined;
    var h: f32 = 0;
    for (rowsInto(v, &buf)[0..n]) |r| h += if (r.header != null) header_h else v.tok.palette_row;
    return h;
}

/// Hover: moving the mouse over the palette reveals the scope chips (they then stay).
pub fn hover(v: *View, L: Layout, x: f32, y: f32) void {
    _ = L;
    if (panelRect(v)) |r| if (r.contains(x, y)) {
        v.pal.chips_visible = true;
    };
}

/// The palette's rect from the last laid-out frame (kit node).
pub fn panelRect(v: *const View) ?Rect {
    return if (v.findNode(.palette)) |n| n.rect else null;
}

/// Glass overlay frame: shadow, hairline border, translucent fill (D26).
pub fn glass(v: *const View, e: *draw.Emitter, r: Rect, full: Rect) void {
    const t = &v.tok;
    if (@import("float_glass.zig").list(v, e, r, t.overlay_radius, t.surface_raised)) return; // D187: Clear glass
    if (t.look.skinned()) { // D76 Console: a framed overlay module with a neon rim (opaque body)
        const skin = @import("skin.zig");
        e.rect(.{ .x = r.x - 6, .y = r.y + 6, .w = r.w + 12, .h = r.h + 16 }, tk.withAlpha(t.overlay_shadow, 90), 12, full);
        skin.frame(e, t, r, .overlay, .{ .color = t.look.neon(.eq) }, full);
        return;
    }
    e.rect(.{ .x = r.x - 6, .y = r.y + 6, .w = r.w + 12, .h = r.h + 16 }, tk.withAlpha(t.overlay_shadow, 60), t.overlay_radius + 6, full);
    e.rect(r, t.overlay_border, t.overlay_radius, full);
    // tokens' glass alpha assumes a backdrop blur (macOS vibrancy); we have none yet, so keep
    // overlays legible over busy waveforms with at least 96 % opacity.
    const glass_a = @max(t.overlay_glass >> 24, 245);
    e.rect(r.inset(1), tk.withAlpha(t.overlay_glass, @intCast(glass_a)), t.overlay_radius - 1, full);
}

const GlassCtx = struct { v: *const View, full: Rect };
fn drawGlass(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, _: Rect) void {
    const c: *const GlassCtx = @ptrCast(@alignCast(ctx));
    glass(c.v, e, r, c.full);
}
const CaretCtx = struct { color: tk.Rgba };
fn drawCaret(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const CaretCtx = @ptrCast(@alignCast(ctx));
    e.rect(r, c.color, 0, clip);
}

/// ⌘K on the D55 kit: the backdrop is the region root (tag `overlay_backdrop`), the palette a
/// floating element anchored top-centre with pointer capture; chips float at their row (hidden
/// until revealed, still in the tree), result rows follow the visible window of the list, and
/// items scrolled out stay in the tree as hidden elements.
pub fn emit(v: *View, e: *draw.Emitter, L: Layout) void {
    if (!v.pal.open) return;
    const t = &v.tok;
    const k = &v.lk;
    const full = Rect{ .w = L.w, .h = L.h };
    const q = v.pal.query();
    _ = k.begin(full, full);
    {
        k.box(.{ .tag = .overlay_backdrop, .w = .grow, .h = .grow });
        defer k.end();
        if (orbShown(v)) orbLauncher(v, @min(t.palette_w, L.w - 40));
        k.box(.{
            .id = "palette",
            .tag = .palette,
            .role = "dialog",
            .name = "Command palette",
            .states = k.fmt(",\"scope\":\"{s}\",\"chips_visible\":{},\"top_hit\":{}", .{ @tagName(v.pal.scope), v.pal.chips_visible, v.pal.top_hit }),
            .value = k.fmt("{{\"results\":{d}}}", .{v.pal.items.items.len}),
            .dir = .column,
            .pad = .{ .t = 8, .b = 8 },
            .w = .fixed,
            .wv = @min(t.palette_w, L.w - 40),
            .h = .fit,
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0.5, 0 }, .offset = .{ 0, 64 }, .z = 20, .capture = true },
            .custom = drawGlass,
            .custom_ctx = k.keep(GlassCtx, .{ .v = v, .full = full }),
        });
        defer k.end();
        // field
        {
            k.box(.{ .w = .grow, .h = .fit, .pad = .xy(10, 0) });
            defer k.end();
            const qv = blk: {
                var w: std.Io.Writer.Allocating = .init(k.arena.allocator());
                w.writer.writeAll("{\"current\":") catch {};
                View.jsonStrPub(&w.writer, q) catch {};
                w.writer.writeAll("}") catch {};
                break :blk w.written();
            };
            k.box(.{ .id = "palette.field", .tag = .palette_field, .role = "textfield", .name = "Search", .states = ",\"focused\":true", .value = qv, .actions = "[\"type\"]", .w = .grow, .h = .fixed, .hv = field_h - 14, .bg = tk.withAlpha(t.surface_inset, 200), .radius = t.radius_md, .clip = true, .pad = .{ .l = if (v.pal.scope != .all) 6 else 10 }, .gap = 8, .cross = .center });
            defer k.end();
            if (v.pal.scope != .all) { // active scope token (Spotlight-style), shown even with chips hidden
                k.box(.{ .h = .fixed, .hv = field_h - 22, .pad = .xy(7, 0), .bg = t.accent, .radius = t.radius_sm, .cross = .center });
                k.text(scopeLabel(v.pal.scope), .{ .face = .xs_medium, .color = vw.inkOn(t, t.accent) });
                k.end();
            }
            k.box(.{ .h = .fit, .gap = 1, .cross = .center });
            defer k.end();
            if (q.len == 0) {
                k.leaf(.{ .w = .fixed, .wv = 1.5, .h = .fixed, .hv = field_h - 26, .custom = drawCaret, .custom_ctx = k.keep(CaretCtx, .{ .color = t.accent }) }); // caret (static, D36)
                k.text(switch (v.pal.scope) {
                    .all => "Search actions, devices, tracks, clips, samples...  (o: online sounds)",
                    .online => "Search online sound libraries...",
                    else => "Search...",
                }, .{ .face = .sm, .color = t.text_dim });
            } else {
                k.text(q, .{ .face = .sm, .color = t.text_primary });
                k.leaf(.{ .w = .fixed, .wv = 1.5, .h = .fixed, .hv = field_h - 26, .custom = drawCaret, .custom_ctx = k.keep(CaretCtx, .{ .color = t.accent }) });
            }
        }
        // scope chips (revealed by hover/click/⌘-digit, D50): float at their row, take space only when shown
        {
            k.box(.{ .gap = 6, .h = .fit, .floating = .{ .offset = .{ 10, field_h - 2 }, .z = 21 } });
            defer k.end();
            for (scopes) |sc| {
                const on = v.pal.scope == sc;
                k.box(.{ .id = k.fmt("palette.chip.{s}", .{@tagName(sc)}), .tag = .{ .palette_chip = sc }, .role = "tab", .name = scopeLabel(sc), .states = if (on) ",\"selected\":true" else ",\"selected\":false", .actions = "[\"click\"]", .hidden = !v.pal.chips_visible, .h = .fixed, .hv = 20, .pad = .xy(9, 0), .cross = .center, .bg = if (on) t.accent else tk.withAlpha(t.surface_hover, 220), .radius = 10 });
                k.text(scopeLabel(sc), .{ .face = .xs_medium, .color = if (on) vw.inkOn(t, t.accent) else t.text_secondary });
                k.end();
            }
        }
        k.leaf(.{ .h = .fixed, .hv = if (v.pal.chips_visible) chips_h + 6 else 6 });
        // rows
        k.box(.{ .w = .grow, .h = .fit, .dir = .column, .pad = .xy(6, 0) });
        defer k.end();
        var buf: [max_rows]Row = undefined;
        const rows = rowsInto(v, &buf);
        var shown_lo: u32 = std.math.maxInt(u32);
        var shown_hi: u32 = 0;
        for (rows) |r| {
            if (r.header) |sec| {
                k.box(.{ .w = .grow, .h = .fixed, .hv = header_h, .pad = .{ .l = 10 }, .cross = .center });
                k.text(if (r.top_hit) "TOP HIT" else sectionLabel(sec), .{ .face = .micro, .color = t.text_dim });
                k.end();
                continue;
            }
            shown_lo = @min(shown_lo, r.item);
            shown_hi = @max(shown_hi, r.item + 1);
            itemRow(v, r.item, false);
        }
        // items outside the visible window: in the tree (visible=false), not laid out
        for (0..v.pal.items.items.len) |i| if (i < shown_lo or i >= shown_hi) itemRow(v, @intCast(i), true);
        if (v.pal.items.items.len == 0 and q.len > 0) {
            k.box(.{ .w = .grow, .h = .fixed, .hv = 28, .pad = .{ .l = 10 }, .cross = .center });
            k.text("No results", .{ .face = .sm, .color = t.text_dim });
            k.end();
        }
    }
    k.finish();
    k.emit(e, v.kitSink());
    // drag ghost (follows the pointer: hand-drawn)
    switch (v.drag) {
        .palette_item => |d| if (d.dragging and d.idx < v.pal.items.items.len) {
            const it = v.pal.items.items[d.idx];
            const gw = @min(260, e.measure(.sm, it.title) + 20);
            const gr = Rect{ .x = v.pointer[0] + 10, .y = v.pointer[1] + 6, .w = gw, .h = 22 };
            glass(v, e, gr, full);
            e.text(.sm, it.title, gr.x + 10, gr.y + 15, t.text_primary, gr);
        },
        else => {},
    }
}

// ---- D79 3die: the orb launcher next to ⌘K (after 3die.fr/audio): the top results sit on a
// ring around a contour orb; clicking a dot runs that result (same tag as its row, so the
// keyboard, MCP and drag paths are unchanged). Decoration + nodes only; the list stays primary.
const orb_w: f32 = 220;
const orb_n = 8;
/// The orb launcher is drawn (3die look, results, room beside the palette).
pub fn orbShown(v: *const View) bool {
    const t = &v.tok;
    return v.pal.open and t.look.isDie() and t.look.die.orb and v.pal.items.items.len > 0 and v.w > t.palette_w + 2 * (orb_w + 24);
}
const OrbCtx = struct { t: *const tk.Tokens, n: usize, sel: usize, labels: [orb_n][]const u8 };
fn orbLauncher(v: *View, pal_w: f32) void {
    const t = &v.tok;
    const k = &v.lk;
    const n = @min(orb_n, v.pal.items.items.len);
    var c: OrbCtx = .{ .t = t, .n = n, .sel = v.pal.sel, .labels = @splat("") };
    for (0..n) |i| c.labels[i] = v.pal.items.items[i].title;
    k.box(.{
        .id = "palette.orb",
        .role = "group",
        .name = "Orb launcher",
        .w = .fixed,
        .wv = orb_w,
        .h = .fixed,
        .hv = orb_w + 20,
        .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0, 0 }, .offset = .{ pal_w / 2 + 18, 64 }, .z = 20 },
        .custom = drawOrb,
        .custom_ctx = k.keep(OrbCtx, c),
    });
    defer k.end();
    const die = @import("die.zig");
    // the hub: hold and drag toward a dot (MCP: ui_drag from palette.orb.hub to palette.orb.<i>)
    k.leaf(.{
        .id = "palette.orb.hub",
        .tag = .palette_orb,
        .role = "button",
        .name = "Orb: hold and drag toward a result",
        .actions = "[\"drag\"]",
        .w = .fixed,
        .wv = orb_w * 0.44,
        .h = .fixed,
        .hv = orb_w * 0.44,
        .floating = .{ .offset = .{ orb_w * 0.28, orb_w * 0.28 }, .z = 22 },
    });
    for (0..n) |i| {
        const p = die.orbDot(orb_w / 2, orb_w / 2, orb_w * 0.4, i, n);
        k.leaf(.{
            .id = k.fmt("palette.orb.{d}", .{i}),
            .tag = .{ .palette_item = @intCast(i) },
            .role = "button",
            .name = v.pal.items.items[i].title,
            .actions = "[\"click\"]",
            .w = .fixed,
            .wv = 22,
            .h = .fixed,
            .hv = 22,
            .floating = .{ .offset = .{ p[0] - 11, p[1] - 11 }, .z = 22 },
        });
    }
}
fn drawOrb(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const OrbCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    const prim = @import("prim.zig");
    const die = @import("die.zig");
    const cx = r.x + orb_w / 2;
    const cy = r.y + orb_w / 2;
    const ro = orb_w * 0.22;
    @import("skin.zig").frame(e, t, r, .overlay, .{ .color = t.accent }, clip); // opaque module behind the ring
    // the orb: dark disc, contour rings, an ink mass and a highlight cap, hairline rim
    prim.shape(e, .{ .x = cx - ro, .y = cy - ro, .w = ro * 2, .h = ro * 2 }, t.look.display_well, .{ .corner = @splat(.round), .size = @splat(ro), .glow = t.look.glowOf(6) }, clip);
    var k: f32 = 1;
    while (k <= 6) : (k += 1) prim.arc(e, cx + ro * 0.18, cy + ro * 0.1, ro * (0.14 * k), 0, 2 * std.math.pi, tk.withAlpha(t.text_secondary, 70), .{ .thickness = 0.8 }, clip);
    prim.shape(e, .{ .x = cx - ro, .y = cy - ro * 0.2, .w = ro * 1.05, .h = ro * 1.2 }, t.accent, .{ .corner = .{ .round, .round, .round, .round }, .size = .{ ro * 0.6, ro * 0.6, ro * 0.6, ro }, .glow = 0 }, .{ .x = cx - ro, .y = cy - ro, .w = ro * 2, .h = ro * 2 });
    prim.shape(e, .{ .x = cx - ro * 0.45, .y = cy - ro * 0.85, .w = ro * 0.9, .h = ro * 0.4 }, t.text_primary, .{ .corner = @splat(.round), .size = @splat(ro * 0.2) }, clip);
    prim.arc(e, cx, cy, ro, 0, 2 * std.math.pi, tk.withAlpha(t.text_primary, 160), .{ .thickness = 1 }, clip);
    // the ring of results
    for (0..c.n) |i| {
        const p = die.orbDot(cx, cy, orb_w * 0.4, i, c.n);
        const sel = i == c.sel;
        const d: f32 = if (sel) 9 else 5;
        prim.shape(e, .{ .x = p[0] - d / 2, .y = p[1] - d / 2, .w = d, .h = d }, if (sel) t.accent else t.text_primary, .{ .corner = @splat(.round), .size = @splat(d / 2), .glow = if (sel) t.look.glowOf(5) else 0 }, clip);
        var nb: [14]u8 = undefined;
        const lab = c.labels[i][0..@min(c.labels[i].len, nb.len)];
        for (lab, 0..) |ch, j| nb[j] = std.ascii.toUpper(ch);
        const w = e.measure(.micro, nb[0..lab.len]);
        const lx = if (p[0] < cx - 4) p[0] - w - 8 else if (p[0] > cx + 4) p[0] + 8 else p[0] - w / 2;
        const ly = if (p[1] < cy - 4 and @abs(p[0] - cx) < 4) p[1] - 8 else if (p[1] > cy + 4 and @abs(p[0] - cx) < 4) p[1] + 16 else p[1] + 3;
        e.text(.micro, nb[0..lab.len], lx, ly, if (sel) t.accent else t.text_secondary, clip);
    }
    e.text(.micro, "HOLD + DRAG TO A DOT · ←/→ · ⏎", r.x + 18, r.y + orb_w + 14, t.text_dim, clip);
}

fn itemRow(v: *View, idx: u32, off: bool) void {
    const t = &v.tok;
    const k = &v.lk;
    const it = v.pal.items.items[idx];
    const sel = idx == v.pal.sel;
    const val = blk: {
        var w: std.Io.Writer.Allocating = .init(k.arena.allocator());
        const vb = &w.writer;
        vb.print("{{\"section\":\"{s}\",\"key\":{d}", .{ @tagName(it.section), it.key }) catch {};
        if (it.licence) |l| vb.print(",\"licence\":\"{s}\"", .{@tagName(l)}) catch {};
        if (it.section == .sound) vb.print(",\"duration_s\":{d:.2}", .{it.duration_s}) catch {};
        vb.writeAll(",\"detail\":") catch {};
        View.jsonStrPub(vb, it.detail) catch {};
        vb.writeAll("}") catch {};
        break :blk w.written();
    };
    k.box(.{
        .id = k.fmt("palette.item.{d}", .{idx}),
        .tag = .{ .palette_item = idx },
        .role = "listitem",
        .name = it.title,
        .states = if (sel) ",\"selected\":true" else ",\"selected\":false",
        .value = val,
        .actions = "[\"click\",\"drag\"]",
        .hidden = off,
        .floating = if (off) .{} else null,
        .w = .grow,
        .h = .fixed,
        .hv = t.palette_row,
        .pad = .{ .l = 10, .r = 8 },
        .gap = 12,
        .cross = .center,
        .bg = if (sel) tk.withAlpha(t.accent, 60) else null,
        .radius = t.radius_md,
        .clip = true,
    });
    defer k.end();
    if (off) return;
    k.text(it.title, .{ .face = .sm, .color = t.text_primary });
    k.box(.{ .w = .grow, .h = .fit, .clip = true });
    if (it.detail.len > 0) k.text(it.detail, .{ .face = .micro, .color = t.text_secondary });
    k.end();
    if (it.section == .sound) {
        if (it.licence) |l| {
            k.box(.{ .h = .fixed, .hv = 14, .pad = .xy(5, 0), .cross = .center, .bg = licenceColor(t, l), .radius = 3 });
            k.text(licenceLabel(l), .{ .face = .micro, .color = vw.inkOn(t, licenceColor(t, l)) });
            k.end();
        }
        const secs: u32 = @intFromFloat(@max(0, @round(it.duration_s)));
        k.text(k.fmt("{d}:{d:0>2}", .{ secs / 60, secs % 60 }), .{ .face = .micro, .color = t.text_secondary });
    }
}

// ------------------------------------------------------------------ pointer

pub fn pointerDown(v: *View, target: vw.Target, x: f32, y: f32) void {
    switch (target) {
        .overlay_backdrop => if (v.pal.open) close(v) else {
            v.dialog = .none;
        },
        .palette, .palette_field => v.pal.chips_visible = true,
        .palette_chip => |sc| {
            v.pal.chips_visible = true;
            setScope(v, sc);
        },
        .palette_orb => if (v.findNode(.palette_orb)) |n| { // hold the orb: drag toward a dot
            v.drag = .{ .palette_orb = .{ .cx = n.rect.x + n.rect.w / 2, .cy = n.rect.y + n.rect.h / 2, .pick = null } };
        },
        .palette_item => |idx| {
            v.pal.chips_visible = true;
            v.pal.sel = idx;
            v.drag = .{ .palette_item = .{ .idx = idx, .x0 = x, .y0 = y, .dragging = false } };
        },
        else => {},
    }
}

/// Orb drag: the dot nearest the drag direction lights (the list selection follows), release runs it.
pub fn orbDrag(v: *View, d: anytype, x: f32, y: f32) void {
    const n = @min(orb_n, v.pal.items.items.len);
    d.pick = if (@import("die.zig").orbPick(d.cx, d.cy, x, y, n, 14)) |i| @intCast(i) else null;
    if (d.pick) |i| v.pal.sel = i;
}

/// Click = run; drag released over the arrangement = drop there (null track = new track).
pub fn release(v: *View, L: Layout, p: *const core.Project, idx: u32, dragging: bool, x: f32, y: f32) void {
    if (!dragging) return run(v, idx);
    if (idx >= v.pal.items.items.len) return;
    if (panelRect(v)) |r| if (r.contains(x, y)) return;
    if (!L.arr.contains(x, y) or x < L.lanes.x or x >= L.lanes.x + L.lanes.w) return;
    const it = v.pal.items.items[idx];
    const ti = v.trackAtY(L, p, y);
    v.req(.{ .palette_drop = .{ .section = it.section, .key = it.key, .track = if (ti) |i| p.tracks.items[i].id else null, .at = @max(0, v.snap(v.xToTick(L, x), .{})) } });
    close(v);
}
