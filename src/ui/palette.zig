//! ⌘K command palette (D32–D34): a glass overlay (D26: glass only on overlays) with a text field
//! and results from the app's `PaletteProvider` in sections (actions, devices, plugins, tracks,
//! sounds). Sound rows show a licence badge (D34) and duration. Keys: ↑/↓, ⏎ runs/inserts, Esc.
//! Selecting a sound asks for a preview; dragging any row onto the timeline drops it there.
//! Instant (D36): no open/close animation.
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
        .sound => "SOUNDS",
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
    v.dialog = .none;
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
    v.pal.dirty = true;
}

fn run(v: *View, idx: u32) void {
    if (idx >= v.pal.items.items.len) return;
    const it = v.pal.items.items[idx];
    v.req(.{ .palette_run = .{ .section = it.section, .key = it.key, .track = v.sel_track } });
    close(v);
}

pub fn key(v: *View, p: *const core.Project, k: T.Key, mods: T.Mods) void {
    _ = p;
    const n: u32 = @intCast(v.pal.items.items.len);
    switch (k) {
        .escape => close(v),
        .enter => run(v, v.pal.sel),
        .down => if (n > 0) {
            v.pal.sel = @min(n - 1, v.pal.sel + 1);
        },
        .up => v.pal.sel -|= 1,
        .backspace, .delete => {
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

/// Re-query when the text or the provider's revision changed; manage sound preview.
pub fn refresh(v: *View, p: *const core.Project) void {
    _ = p;
    if (!v.pal.open) return;
    if (v.palette_provider) |prov| {
        const rev = prov.revision(prov.ctx);
        if (v.pal.dirty or rev != v.pal.last_rev) {
            v.pal.items.clearRetainingCapacity();
            _ = v.pal.arena.reset(.retain_capacity);
            const sink = T.PaletteSink{ .ctx = &v.pal, .addFn = sinkAdd };
            prov.query(prov.ctx, v.pal.query(), &sink);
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

pub fn panelRect(v: *const View, L: Layout) Rect {
    const w = @min(v.tok.palette_w, L.w - 40);
    const rows = visibleRows(v);
    const h = field_h + rowsHeight(v, rows) + 8;
    return .{ .x = (L.w - w) / 2, .y = 64, .w = w, .h = h };
}

const Row = struct { header: ?T.PaletteSection = null, item: u32 = 0 };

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
        if (prev == null or prev.? != items[i].section) {
            if (n + 1 >= max_rows) break;
            out[n] = .{ .header = items[i].section };
            n += 1;
            prev = items[i].section;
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

pub const ItemRect = struct { item: u32, rect: Rect };

pub fn itemRects(v: *const View, L: Layout, out: *[max_rows]ItemRect) usize {
    const P = panelRect(v, L);
    var buf: [max_rows]Row = undefined;
    var y = P.y + field_h;
    var n: usize = 0;
    for (rowsInto(v, &buf)) |r| {
        if (r.header != null) {
            y += header_h;
            continue;
        }
        out[n] = .{ .item = r.item, .rect = .{ .x = P.x + 6, .y = y, .w = P.w - 12, .h = v.tok.palette_row } };
        n += 1;
        y += v.tok.palette_row;
    }
    return n;
}

/// Glass overlay frame: shadow, hairline border, translucent fill (D26).
pub fn glass(v: *const View, e: *draw.Emitter, r: Rect, full: Rect) void {
    const t = &v.tok;
    e.rect(.{ .x = r.x - 6, .y = r.y + 6, .w = r.w + 12, .h = r.h + 16 }, tk.withAlpha(t.overlay_shadow, 60), t.overlay_radius + 6, full);
    e.rect(r, t.overlay_border, t.overlay_radius, full);
    // tokens' glass alpha assumes a backdrop blur (macOS vibrancy); we have none yet, so keep
    // overlays legible over busy waveforms with at least 96 % opacity.
    const glass_a = @max(t.overlay_glass >> 24, 245);
    e.rect(r.inset(1), tk.withAlpha(t.overlay_glass, @intCast(glass_a)), t.overlay_radius - 1, full);
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout) void {
    if (!v.pal.open) return;
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    v.node(.overlay_backdrop, full, full);
    const P = panelRect(v, L);
    glass(v, e, P, full);
    v.node(.palette, P, full);
    // field
    const f = Rect{ .x = P.x + 10, .y = P.y + 8, .w = P.w - 20, .h = field_h - 14 };
    e.rect(f, tk.withAlpha(t.surface_inset, 200), t.radius_md, P);
    const q = v.pal.query();
    if (q.len == 0) {
        e.text(.sm, "Search actions, devices, plugins, tracks, sounds...", f.x + 10, f.y + 17, t.text_dim, f);
    } else e.text(.sm, q, f.x + 10, f.y + 17, t.text_primary, f);
    const cx = f.x + 10 + e.measure(.sm, q);
    e.rect(.{ .x = cx + 1, .y = f.y + 6, .w = 1.5, .h = f.h - 12 }, t.accent, 0, f); // caret (static, D36)
    v.node(.palette_field, f, P);
    // rows
    var buf: [max_rows]Row = undefined;
    var y = P.y + field_h;
    var ibuf: [32]u8 = undefined;
    for (rowsInto(v, &buf)) |r| {
        if (r.header) |sec| {
            e.text(.micro, sectionLabel(sec), P.x + 16, y + 13, t.text_dim, P);
            y += header_h;
            continue;
        }
        const it = v.pal.items.items[r.item];
        const row = Rect{ .x = P.x + 6, .y = y, .w = P.w - 12, .h = t.palette_row };
        const sel = r.item == v.pal.sel;
        if (sel) e.rect(row, tk.withAlpha(t.accent, 60), t.radius_md, P);
        e.text(.sm, it.title, row.x + 10, row.y + 18, t.text_primary, row);
        const tw = e.measure(.sm, it.title);
        var right = row.x + row.w - 8;
        if (it.section == .sound) {
            const secs: u32 = @intFromFloat(@max(0, @round(it.duration_s)));
            const dur = std.fmt.bufPrint(&ibuf, "{d}:{d:0>2}", .{ secs / 60, secs % 60 }) catch "";
            const dw = e.measure(.micro, dur);
            e.text(.micro, dur, right - dw, row.y + 17, t.text_secondary, row);
            right -= dw + 10;
            if (it.licence) |l| {
                const lab = licenceLabel(l);
                const bw = e.measure(.micro, lab) + 10;
                const br = Rect{ .x = right - bw, .y = row.y + 7, .w = bw, .h = 14 };
                e.rect(br, licenceColor(t, l), 3, row);
                e.text(.micro, lab, br.x + 5, br.y + 10.5, tk.rgba(0, 0, 0, 255), row);
                right = br.x - 8;
            }
        }
        if (it.detail.len > 0) {
            const dx = row.x + 10 + tw + 12;
            if (dx < right) e.text(.micro, it.detail, dx, row.y + 17, t.text_secondary, .{ .x = dx, .y = row.y, .w = right - dx, .h = row.h });
        }
        v.node(.{ .palette_item = r.item }, row, P);
        y += t.palette_row;
    }
    if (v.pal.items.items.len == 0 and q.len > 0) e.text(.sm, "No results", P.x + 16, P.y + field_h + 18, t.text_dim, P);
    // drag ghost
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

// ------------------------------------------------------------------ pointer

pub fn pointerDown(v: *View, target: vw.Target, x: f32, y: f32) void {
    switch (target) {
        .overlay_backdrop => if (v.pal.open) close(v) else {
            v.dialog = .none;
        },
        .palette_item => |idx| {
            v.pal.sel = idx;
            v.drag = .{ .palette_item = .{ .idx = idx, .x0 = x, .y0 = y, .dragging = false } };
        },
        else => {},
    }
}

/// Click = run; drag released over the arrangement = drop there (null track = new track).
pub fn release(v: *View, L: Layout, p: *const core.Project, idx: u32, dragging: bool, x: f32, y: f32) void {
    if (!dragging) return run(v, idx);
    if (idx >= v.pal.items.items.len) return;
    if (panelRect(v, L).contains(x, y)) return;
    if (!L.arr.contains(x, y) or x < L.lanes.x) return;
    const it = v.pal.items.items[idx];
    const ti = v.trackAtY(L, p, y);
    v.req(.{ .palette_drop = .{ .section = it.section, .key = it.key, .track = if (ti) |i| p.tracks.items[i].id else null, .at = @max(0, v.snap(v.xToTick(L, x), .{})) } });
    close(v);
}

// ------------------------------------------------------------------ tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout) !void {
    if (!v.pal.open) return;
    var b1: [256]u8 = undefined;
    var b2: [512]u8 = undefined;
    var idb: [64]u8 = undefined;
    const F = std.fmt.bufPrint;
    const P = panelRect(v, L);
    try View.put(w, first, filter, .{ .id = "palette", .parent = "app", .role = "dialog", .name = "Command palette", .rect = P, .visible = true, .value = try F(&b2, "{{\"results\":{d}}}", .{v.pal.items.items.len}) });
    var qb: std.Io.Writer = .fixed(&b2);
    try qb.writeAll("{\"current\":");
    try View.jsonStrPub(&qb, v.pal.query());
    try qb.writeAll("}");
    try View.put(w, first, filter, .{ .id = "palette.field", .parent = "palette", .role = "textfield", .name = "Search", .rect = .{ .x = P.x + 10, .y = P.y + 8, .w = P.w - 20, .h = field_h - 14 }, .visible = true, .extra = ",\"focused\":true", .value = qb.buffered(), .actions = "[\"type\"]" });
    var rects: [max_rows]ItemRect = undefined;
    const n = itemRects(v, L, &rects);
    for (v.pal.items.items, 0..) |it, i| {
        var rect = Rect{};
        var shown = false;
        for (rects[0..n]) |r| if (r.item == i) {
            rect = r.rect;
            shown = true;
        };
        var vb: std.Io.Writer = .fixed(&b1);
        try vb.print("{{\"section\":\"{s}\",\"key\":{d}", .{ @tagName(it.section), it.key });
        if (it.licence) |l| try vb.print(",\"licence\":\"{s}\"", .{@tagName(l)});
        if (it.section == .sound) try vb.print(",\"duration_s\":{d:.2}", .{it.duration_s});
        try vb.writeAll(",\"detail\":");
        try View.jsonStrPub(&vb, it.detail);
        try vb.writeAll("}");
        try View.put(w, first, filter, .{ .id = try F(&idb, "palette.item.{d}", .{i}), .parent = "palette", .role = "listitem", .name = it.title, .rect = rect, .visible = shown, .extra = if (i == v.pal.sel) ",\"selected\":true" else ",\"selected\":false", .value = vb.buffered(), .actions = "[\"click\",\"drag\"]" });
    }
}
