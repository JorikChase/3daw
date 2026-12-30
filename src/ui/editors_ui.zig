//! The 3DAW editors an area can show besides the arrangement, devices and piano roll
//! (D27; docs/workspaces/README.md). First versions:
//!   browser     ⌘K's local sources as a tree (Actions, Devices & Plugins, Tracks, Samples);
//!               click selects, double-click runs (loads onto the selected track), drag onto
//!               the arrangement drops it there (same requests as ⌘K, D32/D50)
//!   info        hover help: the MCP label, role and actions of the control under the pointer
//!   overview    the whole song in one strip; click/drag scrolls the arrangement
//!   status_bar  status message, area and workspace
//!   session     D75 Session view: clip slots, scenes, launching (session_ui.zig)
//!   mixer       one strip per track: meter, gain, pan, mute/solo (the header controls)
//!   tool        D67: one device's full editor (the selected one, or the one it was pinned to)
//!   groove_pool placeholder (no groove model yet)
//! Each area has a 22 pt header: the editor chip (click = area menu) and a title.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const devices = @import("devices_ui.zig");
const states = @import("states_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;

// ------------------------------------------------------------------ state

pub const Browser = struct {
    arena: std.heap.ArenaAllocator = undefined,
    items: std.ArrayList(Item) = .empty,
    key: u64 = 0,
    open: [n_folders]bool = .{ false, true, true, true },
    scroll: f32 = 0,
    sel: ?u32 = null,

    pub const Item = struct { folder: u8, section: T.PaletteSection, key: u64, title: []const u8, detail: []const u8, track: Id = 0, size: u64 = 0, mtime_s: i64 = 0, is_dir: bool = false };
    pub fn init(b: *Browser, gpa: std.mem.Allocator) void {
        b.arena = std.heap.ArenaAllocator.init(gpa);
    }
    pub fn deinit(b: *Browser, gpa: std.mem.Allocator) void {
        b.items.deinit(gpa);
        b.arena.deinit();
    }
};

pub const n_folders = 4;
const folder_labels = [n_folders][]const u8{ "Actions", "Devices & Plugins", "Tracks", "Samples" };
const folder_scopes = [n_folders]T.PaletteScope{ .actions, .devices, .tracks, .samples };

pub const Info = struct {
    serial: u32 = std.math.maxInt(u32),
    title: [96]u8 = undefined,
    title_len: u8 = 0,
    body: [256]u8 = undefined,
    body_len: u16 = 0,
    pub fn deinit(_: *Info, _: std.mem.Allocator) void {}
};

// ------------------------------------------------------------------ frame

pub fn headerPub(v: *View, e: *draw.Emitter, i: u16, r: Rect, title: []const u8) Rect {
    return header(v, e, i, r, title);
}
pub fn bodyBgPub(v: *View, e: *draw.Emitter, i: u16, r: Rect) void {
    bodyBg(v, e, i, r);
}
pub fn notePub(v: *View, e: *draw.Emitter, r: Rect, s: []const u8) void {
    note(v, e, r, s);
}

fn header(v: *View, e: *draw.Emitter, i: u16, r: Rect, title: []const u8) Rect {
    const t = &v.tok;
    const n = &av.tree(v).nodes[i];
    const hr = Rect{ .x = r.x, .y = r.y, .w = r.w, .h = av.header_h };
    e.rect(hr, t.area_header, 0, hr);
    e.rect(.{ .x = r.x, .y = r.y + hr.h - 1, .w = r.w, .h = 1 }, t.line_divider, 0, hr);
    v.node(.{ .area_header = i }, hr, hr);
    // editor chip: click = area menu (editor choice, split, float …)
    const label = n.editor.label();
    const cw = @round(e.measure(.xs_medium, label)) + 22;
    const chip = Rect{ .x = r.x + 12, .y = r.y + 3, .w = cw, .h = 16 };
    if (t.look.skinned()) { // D76 Console: the editor chip as a neon header tab
        const prim = @import("prim.zig");
        const c = t.look.neon(.eq);
        prim.shape(e, chip, c, t.look.shapeOf(.header).style(), hr);
        e.text(.xs_medium, label, chip.x + 7, chip.y + 12, @import("skin.zig").onColor(c), chip);
    } else {
        e.rect(chip, t.surface_raised, t.radius_sm, hr);
        e.text(.xs_medium, label, chip.x + 7, chip.y + 12, t.text_primary, chip);
    }
    e.triangle(.{ .x = chip.x + chip.w - 11, .y = chip.y + 6, .w = 6, .h = 5 }, t.text_dim, hr);
    v.node(.{ .area_chip = i }, chip, hr);
    if (title.len > 0) e.text(.micro, title, chip.x + chip.w + 8, r.y + 14.5, t.text_dim, hr);
    return .{ .x = r.x, .y = r.y + hr.h, .w = r.w, .h = @max(0, r.h - hr.h) };
}

fn bodyBg(v: *View, e: *draw.Emitter, i: u16, r: Rect) void {
    e.rect(r, v.tok.surface_panel, 0, r);
    v.node(.{ .area_body = i }, r, r);
}

/// One area's editor (not the legacy ones).
pub fn drawEditor(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, i: u16, r: Rect, ed: at.Editor, s: *const at.Solution) void {
    const n = &av.tree(v).nodes[i];
    if (n.kind == .bar or ed == .overview or ed == .status_bar or ed == .edit_tools or ed == .time_ruler) {
        switch (ed) {
            .overview => overview(v, e, L, p, i, r),
            .status_bar => statusBar(v, e, p, i, r, s),
            .edit_tools => @import("edit_ui.zig").drawEditTools(v, e, p, i, r),
            .time_ruler => @import("edit_ui.zig").drawTimeRuler(v, e, L, p, i, r),
            else => bodyBg(v, e, i, r),
        }
        return;
    }
    e.rect(r, v.tok.surface_panel, 0, r);
    switch (ed) {
        .browser => browser(v, e, L, p, i, r),
        .info => info(v, e, p, i, r),
        .session => @import("session_ui.zig").draw_(v, e, p, i, r),
        .mixer => mixer(v, e, p, i, r),
        .tool => tool(v, e, L, p, i, r),
        .step_seq => @import("pattern_ui.zig").drawStepSeq(v, e, p, i, r),
        .patterns => @import("pattern_ui.zig").drawPatterns(v, e, p, i, r),
        .clip_list => @import("edit_ui.zig").drawClipList(v, e, p, i, r),
        .organism => {
            const b = header(v, e, i, r, ""); // D96: "grow a sound" is the chip's dwell tip
            bodyBg(v, e, i, b);
            @import("aero_ui.zig").drawOrganism(v, e, p, i, b);
        },
        .magic => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            @import("magic_ui.zig").draw_(v, e, i, b);
        },
        .specimen_lab => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            @import("lab_ui.zig").draw_(v, e, p, b);
        },
        .synth_station => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            vw.station.drawArea(v, e, p, b);
        },
        .inspector, .cmdline, .syslog => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            const dt = @import("devtools/panels.zig");
            switch (ed) {
                .inspector => dt.drawInspector(v, e, b),
                .cmdline => dt.drawCmdline(v, e, b),
                else => dt.drawSyslog(v, e, b),
            }
        },
        .history => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            @import("history_ui.zig").draw_(v, e, b);
        },
        .helix_slice => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            @import("helix_ui.zig").draw_(v, e, p, b);
        },
        .orbs => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            @import("aero_ui.zig").drawOrbs(v, e, p, i, b);
        },
        .groove_pool => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            note(v, e, b, "No groove model yet: the groove pool comes with the groove entity (R18 §4).");
        },
        else => {
            const b = header(v, e, i, r, "");
            bodyBg(v, e, i, b);
            note(v, e, b, "Empty area: pick an editor from the chip, or drag a corner to split/join.");
        },
    }
}

fn note(v: *View, e: *draw.Emitter, r: Rect, s: []const u8) void {
    e.text(.xs_medium, s, r.x + 14, r.y + 22, v.tok.text_dim, r);
}

/// A second arrangement/devices/piano area (each legacy editor draws in one area at a time).
pub fn placeholder(v: *View, e: *draw.Emitter, i: u16, r: Rect, ed: at.Editor) void {
    const t = &v.tok;
    const b = header(v, e, i, r, "shown in another area");
    bodyBg(v, e, i, b);
    var buf: [96]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{s} is shown in another area.", .{ed.label()}) catch "";
    e.text(.sm, s, b.x + 14, b.y + 24, t.text_secondary, b);
    const br = Rect{ .x = b.x + 14, .y = b.y + 36, .w = 104, .h = 20 };
    v.button(e, br, "Show it here", false, t.accent, b);
    v.node(.{ .area_here = i }, br, b);
}

fn zoomed(v: *const View, i: u16, x: f32) f32 {
    return @round(x * av.tree(v).nodes[i].zoom);
}

// ------------------------------------------------------------------ browser

fn sinkAdd(ctx: *anyopaque, item: T.PaletteItem) void {
    const C = struct { v: *View, folder: u8 };
    const c: *C = @ptrCast(@alignCast(ctx));
    const b = &c.v.ws.browser;
    const a = b.arena.allocator();
    if (item.key >= av.pal_base and item.key < T.place_key) return; // our own area actions are not browser items (D117 Places files are)
    b.items.append(c.v.gpa, .{ .folder = c.folder, .section = item.section, .key = item.key, .title = a.dupe(u8, item.title) catch return, .detail = a.dupe(u8, item.detail) catch "", .size = item.size, .mtime_s = item.mtime_s, .is_dir = item.is_dir }) catch {};
}

fn refreshBrowser(v: *View, p: *const core.Project) void {
    const b = &v.ws.browser;
    const prov_rev: u64 = if (v.palette_provider) |pp| pp.revision(pp.ctx) else 0;
    const key = prov_rev *% 31 +% p.revision +% 1;
    if (key == b.key) return;
    b.key = key;
    b.items.clearRetainingCapacity();
    _ = b.arena.reset(.retain_capacity);
    const a = b.arena.allocator();
    for (folder_scopes, 0..) |sc, f| {
        if (sc == .tracks) {
            // straight from the project (the palette provider may not list every track)
            for (p.tracks.items) |*tr| b.items.append(v.gpa, .{ .folder = @intCast(f), .section = .track, .key = tr.id, .title = a.dupe(u8, tr.name.slice()) catch "", .detail = "", .track = tr.id }) catch {};
            continue;
        }
        const pp = v.palette_provider orelse continue;
        var ctx = struct { v: *View, folder: u8 }{ .v = v, .folder = @intCast(f) };
        const sink = T.PaletteSink{ .ctx = &ctx, .addFn = sinkAdd };
        if (pp.query_scoped) |qs| qs(pp.ctx, "", sc, &sink);
    }
}

const Row = struct { folder: u8, item: ?u32, y: f32 };

fn browserRows(v: *const View, i: u16, body: Rect, out: []Row) []Row {
    const b = &v.ws.browser;
    const rh = zoomed(v, i, 18);
    var n: usize = 0;
    var y = body.y + 4 - b.scroll;
    for (0..n_folders) |f| {
        if (n == out.len) break;
        out[n] = .{ .folder = @intCast(f), .item = null, .y = y };
        n += 1;
        y += rh;
        if (!b.open[f]) continue;
        for (b.items.items, 0..) |it, k| {
            if (it.folder != f or it.key >= T.place_key) continue; // Places files: the Live browser's
            if (n == out.len) break;
            out[n] = .{ .folder = @intCast(f), .item = @intCast(k), .y = y };
            n += 1;
            y += rh;
        }
    }
    return out[0..n];
}

fn browser(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, i: u16, r: Rect) void {
    _ = L;
    refreshBrowser(v, p);
    const t = &v.tok;
    const body = header(v, e, i, r, ""); // D96: the ⌘K hint is the chip's dwell tip
    if (@import("live_browser_ui.zig").on(v)) { // D117
        bodyBg(v, e, i, body);
        return @import("live_browser_ui.zig").draw_(v, e, body);
    }
    bodyBg(v, e, i, body);
    const b = &v.ws.browser;
    const rh = zoomed(v, i, 18);
    const face: draw.Face = if (av.tree(v).nodes[i].zoom >= 1.3) .sm else .xs_medium;
    var rows: [512]Row = undefined;
    for (browserRows(v, i, body, &rows)) |row| {
        if (row.y + rh < body.y or row.y > body.y + body.h) continue;
        const rr = Rect{ .x = body.x, .y = row.y, .w = body.w, .h = rh };
        if (row.item) |k| {
            const it = b.items.items[k];
            const sel = b.sel != null and b.sel.? == k;
            if (sel) e.rect(rr, t.surface_hover, 0, body);
            e.text(face, it.title, rr.x + 28, rr.y + rh / 2 + 4, t.text_primary, rr.intersect(body));
            if (it.detail.len > 0 and body.w > 220) {
                // right-aligned, never over the title: clipped on its left at the title's end
                const tend = rr.x + 28 + e.measure(face, it.title) + 12;
                const dw = e.measure(.micro, it.detail);
                const dx = @max(tend, rr.x + rr.w - dw - 10);
                const dclip = Rect{ .x = tend, .y = rr.y, .w = @max(0, rr.x + rr.w - 10 - tend), .h = rr.h };
                // a detail longer than the room is cut with an ellipsis (it was cut mid-word)
                if (dclip.w > 24) {
                    if (dw <= dclip.w) e.text(.micro, it.detail, dx, rr.y + rh / 2 + 3, t.text_dim, dclip.intersect(body)) else vw.textFit(e, .micro, it.detail, tend, rr.y + rh / 2 + 3, t.text_dim, dclip.w, dclip.intersect(body));
                }
            }
            v.node(.{ .browser_row = k }, rr, body);
        } else {
            if (t.look.isDie() and t.look.die.specimen) { // D79 3die: folders as specimen tags
                var cnt: u32 = 0;
                for (b.items.items) |it| cnt += @intFromBool(it.folder == row.folder);
                const pal = [_]tk.Rgba{ t.look.die.chevrons[0], t.look.die.chevrons[1], t.look.die.chevrons[2], t.accent, t.look.die.hot };
                _ = @import("die.zig").tag(e, t, rr.x + 8, rr.y + 2, rh - 4, folder_labels[row.folder], cnt, pal[row.folder % pal.len], b.open[row.folder], rr.intersect(body));
                v.node(.{ .browser_folder = row.folder }, rr, body);
                continue;
            }
            const open = b.open[row.folder];
            const tri = Rect{ .x = rr.x + 10, .y = rr.y + rh / 2 - 3, .w = 7, .h = 6 };
            if (open) e.triangle(tri, t.text_dim, body) else e.triangle(.{ .x = tri.x + 1, .y = tri.y - 1, .w = 6, .h = 7 }, t.text_dim, body);
            var cb: [64]u8 = undefined;
            var cnt: usize = 0;
            for (b.items.items) |it| cnt += @intFromBool(it.folder == row.folder);
            const label = std.fmt.bufPrint(&cb, "{s}  {d}", .{ folder_labels[row.folder], cnt }) catch folder_labels[row.folder];
            e.text(.xs_medium, label, rr.x + 22, rr.y + rh / 2 + 4, t.text_secondary, rr.intersect(body));
            v.node(.{ .browser_folder = row.folder }, rr, body);
        }
    }
    if (t.look.isDie() and t.look.die.specimen) specimenMap(v, e, body, rows[0..browserRows(v, i, body, &rows).len]);
}

/// D79 3die: the browser's empty space shows the library as a specimen map (iori.me language):
/// one glowing node per folder, sized by its item count, linked to the centre, with a scale bar.
/// Decoration only (no nodes): every action stays on the rows above.
fn specimenMap(v: *View, e: *draw.Emitter, body: Rect, rows: []const Row) void {
    const t = &v.tok;
    const b = &v.ws.browser;
    var bottom = body.y;
    for (rows) |r| bottom = @max(bottom, r.y + 22);
    const area = Rect{ .x = body.x + 8, .y = bottom + 10, .w = body.w - 16, .h = body.y + body.h - bottom - 18 };
    if (area.h < 90 or area.w < 120) return;
    const prim = @import("prim.zig");
    const cx = area.x + area.w / 2;
    const cy = area.y + area.h / 2;
    const pal = [_]tk.Rgba{ t.look.die.chevrons[0], t.look.die.chevrons[1], t.look.die.chevrons[2], t.accent, t.look.die.hot };
    var counts: [n_folders]u32 = @splat(0);
    for (b.items.items) |it| counts[it.folder] += 1;
    for (0..n_folders) |f| {
        const a = @as(f32, @floatFromInt(f)) / @as(f32, n_folders) * 2 * std.math.pi + 0.6;
        const rad = @min(area.w, area.h) * 0.36;
        const x = cx + @cos(a) * rad;
        const y = cy + @sin(a) * rad * 0.8;
        const c = pal[f % pal.len];
        // link, then the glowing node (size by count)
        var k: f32 = 0;
        while (k < 1) : (k += 0.06) prim.shape(e, .{ .x = cx + (x - cx) * k, .y = cy + (y - cy) * k, .w = 1, .h = 1 }, tk.withAlpha(t.text_dim, 120), .{}, area);
        const d = 4 + @min(14, @sqrt(@as(f32, @floatFromInt(counts[f]))) * 2.5);
        prim.shape(e, .{ .x = x - d / 2, .y = y - d / 2, .w = d, .h = d }, tk.withAlpha(c, 200), .{ .corner = @splat(.round), .size = @splat(d / 2), .glow = t.look.glowOf(10) }, area);
    }
    prim.shape(e, .{ .x = cx - 4, .y = cy - 4, .w = 8, .h = 8 }, t.text_primary, .{ .corner = @splat(.round), .size = @splat(4), .glow = t.look.glowOf(6) }, area);
    var sb: [24]u8 = undefined;
    var total: u32 = 0;
    for (counts) |c| total += c;
    @import("die.zig").scaleBar(e, area.x + 4, area.y + area.h - 4, 40, std.fmt.bufPrint(&sb, "{d} ITEMS", .{total}) catch "", t.text_dim, area);
}

// ------------------------------------------------------------------ info (hover help)

fn refreshInfo(v: *View, p: *const core.Project) void {
    const inf = &v.ws.info;
    if (inf.serial == v.hover_serial) return;
    inf.serial = v.hover_serial;
    inf.title_len = 0;
    inf.body_len = 0;
    var ib: [160]u8 = undefined;
    const id = states.treeId(v, v.hover, &ib);
    if (id.len == 0) return;
    // the node's own MCP entry: its label, role and actions (D13: the tree is the help text)
    var aw: std.Io.Writer.Allocating = .init(v.gpa);
    defer aw.deinit();
    v.writeTree(&aw.writer, p, .{ .root = id }) catch return;
    const parsed = std.json.parseFromSlice(std.json.Value, v.gpa, aw.written(), .{}) catch return;
    defer parsed.deinit();
    const nodes = (parsed.value.object.get("nodes") orelse return).array.items;
    for (nodes) |nd| {
        const o = nd.object;
        const nid = (o.get("id") orelse continue).string;
        if (!std.mem.eql(u8, nid, id)) continue;
        const name = if (o.get("name")) |x| x.string else "";
        const role = if (o.get("role")) |x| x.string else "";
        const t = std.fmt.bufPrint(&inf.title, "{s}", .{if (name.len > 0) name else role}) catch "";
        inf.title_len = @intCast(t.len);
        var w: std.Io.Writer = .fixed(&inf.body);
        w.print("{s} · {s}", .{ role, id }) catch {};
        if (o.get("actions")) |acts| if (acts == .array and acts.array.items.len > 0) {
            w.writeAll(" · ") catch {};
            for (acts.array.items, 0..) |a, k| {
                if (k > 0) w.writeAll(", ") catch {};
                w.writeAll(a.string) catch {};
            }
        };
        if (o.get("value")) |val| if (val == .object) if (val.object.get("current")) |c| switch (c) {
            .float => |f| w.print(" · {d:.2}", .{f}) catch {},
            .integer => |n| w.print(" · {d}", .{n}) catch {},
            .string => |s| w.print(" · {s}", .{s}) catch {},
            else => {},
        };
        // D167: a value control collapsed to a glyph explains its gesture
        if (o.get("states")) |st| if (st == .object) if (st.object.get("glyph")) |cv| if (cv == .bool and cv.bool) {
            w.print(" · {s}", .{vw.wg.glyph_hint}) catch {};
        };
        inf.body_len = @intCast(w.end);
        return;
    }
}

fn info(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    refreshInfo(v, p);
    const t = &v.tok;
    const body = header(v, e, i, r, "");
    bodyBg(v, e, i, body);
    const inf = &v.ws.info;
    if (inf.title_len == 0) {
        e.text(.xs_medium, "Move the pointer over a control: its name and", body.x + 12, body.y + 20, t.text_dim, body);
        e.text(.xs_medium, "actions show here (the same labels MCP sees).", body.x + 12, body.y + 36, t.text_dim, body);
        return;
    }
    e.text(.sm, inf.title[0..inf.title_len], body.x + 12, body.y + 22, t.text_primary, body);
    // wrap the body line by words
    const text = inf.body[0..inf.body_len];
    var y = body.y + 42;
    var start: usize = 0;
    while (start < text.len and y < body.y + body.h) {
        var end = text.len;
        while (end > start and e.measure(.micro, text[start..end]) > body.w - 24) {
            const sp = std.mem.lastIndexOfScalar(u8, text[start .. end - 1], ' ') orelse break;
            end = start + sp;
        }
        if (end <= start) end = @min(text.len, start + 40);
        e.text(.micro, text[start..end], body.x + 12, y, t.text_secondary, body);
        y += 14;
        start = end;
        while (start < text.len and text[start] == ' ') start += 1;
    }
}

// ------------------------------------------------------------------ overview

fn songTicks(p: *const core.Project) core.Tick {
    const tpq = core.time.ticks_per_quarter;
    var end: core.Tick = tpq * @as(core.Tick, p.beats_per_bar) * 8;
    for (p.tracks.items) |*tr| {
        for (tr.clips.items) |c| end = @max(end, c.start + c.length);
        for (tr.midi_clips.items) |c| end = @max(end, c.start + c.length);
    }
    return end + @divTrunc(end, 8);
}

fn overview(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, i: u16, r: Rect) void {
    _ = i;
    const t = &v.tok;
    e.rect(r, t.surface_inset, 0, r);
    v.node(.overview, r, r);
    const total: f64 = @floatFromInt(songTicks(p));
    const n = p.tracks.items.len;
    if (n > 0 and r.h > 2) {
        const lh = @max(1, (r.h - 2) / @as(f32, @floatFromInt(n)));
        for (p.tracks.items, 0..) |*tr, k| {
            const y = r.y + 1 + lh * @as(f32, @floatFromInt(k));
            const col = tk.withAlpha(tk.fromRgb24(tr.color), 200);
            for (tr.clips.items) |c| e.rect(.{ .x = r.x + @as(f32, @floatCast(@as(f64, @floatFromInt(c.start)) / total)) * r.w, .y = y, .w = @max(1, @as(f32, @floatCast(@as(f64, @floatFromInt(c.length)) / total)) * r.w), .h = @max(1, lh - 0.5) }, col, 0, r);
            for (tr.midi_clips.items) |c| e.rect(.{ .x = r.x + @as(f32, @floatCast(@as(f64, @floatFromInt(c.start)) / total)) * r.w, .y = y, .w = @max(1, @as(f32, @floatCast(@as(f64, @floatFromInt(c.length)) / total)) * r.w), .h = @max(1, lh - 0.5) }, col, 0, r);
        }
    }
    // visible range of the arrangement
    if (L.lanes.w > 0) {
        const t0: f64 = @floatFromInt(v.xToTick(L, L.lanes.x));
        const t1: f64 = @floatFromInt(v.xToTick(L, L.lanes.x + L.lanes.w));
        const x0 = r.x + @as(f32, @floatCast(@max(0, t0) / total)) * r.w;
        const x1 = r.x + @as(f32, @floatCast(@min(total, t1) / total)) * r.w;
        const vr = Rect{ .x = x0, .y = r.y, .w = @max(2, x1 - x0), .h = r.h };
        e.rect(vr, tk.withAlpha(t.text_primary, 28), 0, r);
        e.rect(.{ .x = vr.x, .y = r.y, .w = 1, .h = r.h }, tk.withAlpha(t.text_primary, 120), 0, r);
        e.rect(.{ .x = vr.x + vr.w - 1, .y = r.y, .w = 1, .h = r.h }, tk.withAlpha(t.text_primary, 120), 0, r);
    }
    const ph = r.x + @as(f32, @floatCast(@as(f64, @floatFromInt(v.status.playhead)) / total)) * r.w;
    e.rect(.{ .x = ph, .y = r.y, .w = 1, .h = r.h }, t.accent, 0, r);
}

/// Click/drag in the overview: centre the arrangement on that point of the song.
pub fn overviewSeek(v: *View, x: f32) void {
    const p = v.project orelse return;
    var s: at.Solution = .{};
    av.solve(v, &s);
    const t = av.tree(v);
    const i = t.findEditor(&s, .overview) orelse return;
    const r = av.content(v, &s, i);
    const L = av.layoutFrom(v, &s);
    const frac = std.math.clamp((x - r.x) / @max(1, r.w), 0, 1);
    const tick: f64 = frac * @as(f64, @floatFromInt(songTicks(p)));
    const q = tick / @as(f64, @floatFromInt(core.time.ticks_per_quarter));
    v.scroll_x = @max(0, @as(f32, @floatCast(q * v.ppq)) - L.lanes.w / 2);
}

// ------------------------------------------------------------------ status bar

fn statusBar(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect, s: *const at.Solution) void {
    _ = p;
    const t = &v.tok;
    bodyBg(v, e, i, r);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, t.line_divider, 0, r);
    const st = v.status;
    const msg = if (v.ws.message_len > 0) v.ws.message[0..v.ws.message_len] else st.message;
    if (msg.len > 0) {
        const col = switch (st.severity) {
            .info => t.text_secondary,
            .warn => t.state_warn,
            .err => t.state_record,
        };
        e.rect(.{ .x = r.x + 10, .y = r.y + r.h / 2 - 3, .w = 6, .h = 6 }, col, 3, r);
        e.text(.xs_medium, msg, r.x + 22, r.y + r.h / 2 + 4, if (st.severity == .info) t.text_primary else col, r);
    }
    // right: area under the pointer · workspace
    var b: [128]u8 = undefined;
    const tree = av.tree(v);
    const under = tree.areaAt(s, v.pointer[0], v.pointer[1]);
    const right = std.fmt.bufPrint(&b, "{s}  ·  {s}", .{ if (under) |u| tree.nodes[u].editor.label() else "", av.cur(v).label.slice() }) catch "";
    const rw = e.measure(.micro, right);
    e.text(.micro, right, r.x + r.w - rw - 12, r.y + r.h / 2 + 3.5, t.text_dim, r);
}

// ------------------------------------------------------------------ session: session_ui.zig (D75)

// ------------------------------------------------------------------ mixer (simple strips)

fn mixer(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    const t = &v.tok;
    const body = header(v, e, i, r, "");
    bodyBg(v, e, i, body);
    const sw = zoomed(v, i, 78);
    var x = body.x + 4;
    const win = mixWindow(v, p, sw, body.w);
    var nth: usize = 0;
    for (p.tracks.items, 0..) |*tr, ti| {
        if (@import("mixer_ui.zig").hidden(v, p, ti)) continue; // D121: inside a folded group
        if (win.pin_main and tr.role == .main) {
            x = body.x + body.w - sw - 4;
        } else {
            defer nth += 1;
            if (nth < win.first or nth >= win.first + win.fit) continue;
        }
        if (x + sw > body.x + body.w) break;
        const col = Rect{ .x = x, .y = body.y + 4, .w = sw, .h = body.h - 8 };
        { // D121: the title drags to reorder (and into / out of groups)
            const tr_r = Rect{ .x = x, .y = col.y, .w = sw, .h = 20 };
            v.node(.{ .strip_title = tr.id }, tr_r, body);
            @import("trackorg_ui.zig").addStrip(v, tr.id, tr_r, .mixer);
        }
        if (t.look.skinned()) { // instrument looks (Console, Terminal, Field, Minimal, 3die): same rects and nodes
            mixerStripSkinned(v, e, tr, ti, col, sw, body);
            if (@import("live_hdr_ui.zig").isSelected(v, tr.id)) pickedStrip(e, t, col, body);
            @import("collab_ui.zig").emitStrip(v, e, tr, col, body);
            x += sw + 2;
            continue;
        }
        e.rect(col, t.surface_raised, 0, body);
        e.rect(.{ .x = x, .y = col.y, .w = sw, .h = 3 }, tk.fromRgb24(tr.color), 0, col);
        vw.textFit(e, .micro, tr.name.slice(), x + 6, col.y + 16, t.text_primary, sw - 10, .{ .x = x, .y = col.y, .w = sw - 4, .h = 20 });
        // mute / solo
        const mr = Rect{ .x = x + 6, .y = col.y + 24, .w = 20, .h = 15 };
        const sr = Rect{ .x = x + 30, .y = col.y + 24, .w = 20, .h = 15 };
        v.button(e, mr, "M", tr.mute, t.state_warn, col);
        v.node(.{ .mute = tr.id }, mr, col);
        v.button(e, sr, "S", tr.solo, t.modulation, col);
        v.node(.{ .solo = tr.id }, sr, col);
        xfadeKeys(v, e, tr, col, false);
        // pan (horizontal)
        const pr = Rect{ .x = x + 6, .y = col.y + 43, .w = sw - 12, .h = 8 };
        e.rect(pr, t.surface_inset, 2, col);
        const pc = pr.x + pr.w / 2;
        const px = pc + tr.pan * pr.w / 2;
        e.rect(.{ .x = @min(pc, px), .y = pr.y + 1, .w = @max(1, @abs(px - pc)), .h = pr.h - 2 }, t.accent, 1, col);
        v.node(.{ .pan = tr.id }, .{ .x = pr.x, .y = pr.y - 2, .w = pr.w, .h = 12 }, col); // D96: ≥ 12 pt
        // D155: Width right under Pan
        vw.emitWidthBox(v, e, .{ .x = x + 6, .y = col.y + 53, .w = sw - 12, .h = 8 }, tr.id, tr.width, t.surface_inset, t.accent, t.text_secondary, false, col);
        // gain: value + bar; meter
        var gb: [16]u8 = undefined;
        e.text(.micro, std.fmt.bufPrint(&gb, "{d:.1} dB", .{tr.gain_db}) catch "", x + 6, col.y + 71.5, t.text_secondary, col);
        const gr = Rect{ .x = x + 6, .y = col.y + 76, .w = sw - 12, .h = 8 };
        e.rect(gr, t.surface_inset, 2, col);
        const u = std.math.clamp((tr.gain_db - vw.gain_min) / (vw.gain_max - vw.gain_min), 0, 1);
        e.rect(.{ .x = gr.x + 1, .y = gr.y + 1, .w = (gr.w - 2) * u, .h = gr.h - 2 }, t.text_secondary, 1, col);
        v.node(.{ .gain = tr.id }, .{ .x = gr.x, .y = gr.y - 2, .w = gr.w, .h = 12 }, col);
        const lower = mixLower(v, e, tr, col, false);
        const m: T.Meter = if (ti < v.status.meters.len) v.status.meters[ti] else .{};
        View.meterPub(e, t, lower.meter, m, col);
        if (@import("live_hdr_ui.zig").isSelected(v, tr.id)) pickedStrip(e, t, col, body);
        @import("collab_ui.zig").emitStrip(v, e, tr, col, body);
        x += sw + 2;
    }
}

/// The strips as drawn (scrolled, Main pinned), each control at its own place.
fn writeMixer(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, area_id: []const u8, r: Rect) !void {
    const p = v.project orelse return;
    const F = std.fmt.bufPrint;
    const put = View.put;
    for (v.tm.strips[0..v.tm.n_strips]) |st| {
        if (st.src != .mixer or !r.contains(st.r.x + 1, st.r.y + 1)) continue;
        const tr = &p.tracks.items[p.trackIndex(st.id) orelse continue];
        const col = Rect{ .x = st.r.x, .y = st.r.y, .w = st.r.w, .h = r.y + r.h - 4 - st.r.y };
        var gb: [64]u8 = undefined;
        var vb: [96]u8 = undefined;
        const group = try F(&gb, "mixer.track.{d}", .{tr.id});
        try put(w, first, filter, .{ .id = group, .parent = area_id, .role = "group", .name = tr.name.slice(), .rect = col, .visible = true, .value = try F(&vb, "{{\"gain_db\":{d:.1},\"pan\":{d:.2},\"width\":{d:.2},\"xfade\":\"{s}\"}}", .{ tr.gain_db, tr.pan, tr.width, @tagName(tr.xfade) }) });
        var ib: [64]u8 = undefined;
        try put(w, first, filter, .{ .id = try F(&ib, "{s}.title", .{group}), .parent = group, .role = "button", .name = tr.name.slice(), .rect = st.r, .visible = true, .actions = "[\"click\",\"drag\"]" });
        const drag = "[\"drag\",\"double_click\"]";
        const click = "[\"click\"]";
        for (v.nodes.items) |n| {
            if (!col.contains(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2)) continue; // the track header has the same targets
            switch (n.target) {
                .mute => |id| if (id == tr.id) try put(w, first, filter, .{ .id = try F(&ib, "{s}.mute", .{group}), .parent = group, .role = "toggle", .name = "Mute", .rect = n.rect, .visible = true, .extra = if (tr.mute) ",\"checked\":true" else ",\"checked\":false", .actions = click }),
                .solo => |id| if (id == tr.id) try put(w, first, filter, .{ .id = try F(&ib, "{s}.solo", .{group}), .parent = group, .role = "toggle", .name = "Solo", .rect = n.rect, .visible = true, .extra = if (tr.solo) ",\"checked\":true" else ",\"checked\":false", .actions = click }),
                .pan => |id| if (id == tr.id) try put(w, first, filter, .{ .id = try F(&ib, "{s}.pan", .{group}), .parent = group, .role = "slider", .name = "Pan", .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"current\":{d:.2},\"min\":-1,\"max\":1}}", .{tr.pan}), .actions = drag }),
                .width => |id| if (id == tr.id) try put(w, first, filter, .{ .id = try F(&ib, "{s}.width", .{group}), .parent = group, .role = "slider", .name = "Width", .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"current\":{d:.2},\"min\":0,\"max\":2}}", .{tr.width}), .actions = drag }),
                .gain => |id| if (id == tr.id) try put(w, first, filter, .{ .id = try F(&ib, "{s}.gain", .{group}), .parent = group, .role = "slider", .name = "Volume", .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"current\":{d:.1},\"unit\":\"dB\"}}", .{tr.gain_db}), .actions = drag }),
                .mix_fader => |id| if (id == tr.id) try put(w, first, filter, .{ .id = try F(&ib, "{s}.fader", .{group}), .parent = group, .role = "slider", .name = "Volume", .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"current\":{d:.1},\"unit\":\"dB\"}}", .{tr.gain_db}), .actions = drag }),
                .mix_insert => |dev| for (tr.devices.items) |*d| if (d.id == dev) {
                    try put(w, first, filter, .{ .id = try F(&ib, "mixer.insert.{d}", .{dev}), .parent = group, .role = "button", .name = devices.deviceName(d), .rect = n.rect, .visible = true, .actions = click });
                },
                .mix_insert_add => |id| if (id == tr.id) try put(w, first, filter, .{ .id = try F(&ib, "{s}.insert_add", .{group}), .parent = group, .role = "button", .name = "Add a device", .rect = n.rect, .visible = true, .actions = click }),
                // Live's crossfader: A/B keys on track strips, the crossfader on Main
                .mix_xfade => |xa| if (xa.track == tr.id) try put(w, first, filter, .{ .id = try F(&ib, "{s}.xfade_{s}", .{ group, @tagName(xa.side) }), .parent = group, .role = "toggle", .name = if (xa.side == .a) "Crossfader A" else "Crossfader B", .rect = n.rect, .visible = true, .extra = if (tr.xfade == xa.side) ",\"checked\":true" else ",\"checked\":false", .actions = click }),
                .mix_crossfader => |id| if (id == tr.id) try put(w, first, filter, .{ .id = "mixer.main.crossfader", .parent = group, .role = "slider", .name = "Crossfader", .rect = n.rect, .visible = true, .value = try F(&vb, "{d:.2}", .{p.crossfader}), .actions = drag }),
                else => {},
            }
        }
    }
}

/// The selected track's strip: a line around it in the text colour, so it shows on every look.
fn pickedStrip(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, clip: Rect) void {
    const w: f32 = 1.5;
    for ([_]Rect{
        .{ .x = r.x, .y = r.y, .w = r.w, .h = w },
        .{ .x = r.x, .y = r.y + r.h - w, .w = r.w, .h = w },
        .{ .x = r.x, .y = r.y, .w = w, .h = r.h },
        .{ .x = r.x + r.w - w, .y = r.y, .w = w, .h = r.h },
    }) |l| e.rect(l, t.text_primary, 0, clip);
}

const MixWindow = struct { first: usize = 0, fit: usize = std.math.maxInt(usize), pin_main: bool = false };

/// Which strips show when they do not all fit: Main stays at the right edge, the others scroll
/// (wheel), and a newly selected track comes into view.
fn mixWindow(v: *View, p: *const core.Project, sw: f32, w: f32) MixWindow {
    const st = &v.ws;
    var n: usize = 0;
    var main = false;
    var sel: ?usize = null;
    for (p.tracks.items, 0..) |*tr, ti| {
        if (@import("mixer_ui.zig").hidden(v, p, ti)) continue;
        if (tr.role == .main) {
            main = true;
            continue;
        }
        if (v.sel_track != null and v.sel_track.? == tr.id) sel = n;
        n += 1;
    }
    const step = sw + 2;
    const room: usize = @intFromFloat(@max(0, @floor((w - 8 + 2) / step)));
    if (n + @intFromBool(main) <= room or room < 2) return .{};
    const fit = room - @intFromBool(main);
    if (st.mix_seen != v.sel_track) {
        st.mix_seen = v.sel_track;
        if (sel) |k| {
            if (k < st.mix_first) st.mix_first = k else if (k >= st.mix_first + fit) st.mix_first = k + 1 - fit;
        }
    }
    st.mix_first = @min(st.mix_first, n - fit);
    return .{ .first = st.mix_first, .fit = fit, .pin_main = main };
}

/// The wheel over a mixer panel scrolls its strips, one at a time.
pub fn mixerWheel(v: *View, x: f32, y: f32, dx: f32, dy: f32, mods: T.Mods) bool {
    if (mods.cmd or mods.alt) return false;
    var sol: at.Solution = .{};
    av.solve(v, &sol);
    const i = av.tree(v).areaAt(&sol, x, y) orelse return false;
    if (av.tree(v).nodes[i].editor != .mixer) return false;
    v.ws.mix_wheel += if (@abs(dx) > @abs(dy)) dx else dy;
    const k = @trunc(v.ws.mix_wheel / 30);
    v.ws.mix_wheel -= k * 30;
    if (k > 0) v.ws.mix_first += @intFromFloat(k) else v.ws.mix_first -|= @intFromFloat(-k);
    return true;
}

/// One mixer strip in the instrument drawing: framed module in the track colour, title in the
/// theme's tab style, themed keys, bars and LED meter, readout in the theme's numerals.
fn mixerStripSkinned(v: *View, e: *draw.Emitter, tr: *const core.Track, ti: usize, col: Rect, sw: f32, body: Rect) void {
    const t = &v.tok;
    const skin = @import("skin.zig");
    const c = skin.trackColor(t, tr.color);
    skin.frame(e, t, col, .track_header, .{ .color = c }, body);
    skin.frame(e, t, col.inset(1), .device, .{ .color = tk.withAlpha(c, 200), .fill = false }, body);
    _ = skin.tab(e, t, col.x + 4, col.y + 4, 12, tr.name.slice(), "", c, .{ .x = col.x, .y = col.y, .w = sw - 2, .h = 20 });
    const mr = Rect{ .x = col.x + 6, .y = col.y + 24, .w = 20, .h = 15 };
    const sr = Rect{ .x = col.x + 30, .y = col.y + 24, .w = 20, .h = 15 };
    skin.key(e, t, mr, "M", tr.mute, t.state_warn, col);
    v.node(.{ .mute = tr.id }, mr, col);
    skin.key(e, t, sr, "S", tr.solo, t.modulation, col);
    v.node(.{ .solo = tr.id }, sr, col);
    xfadeKeys(v, e, tr, col, true);
    // pan: bipolar from the centre
    const pr = Rect{ .x = col.x + 6, .y = col.y + 43, .w = sw - 12, .h = 8 };
    e.rect(pr, t.look.display_well, 0, col);
    const pc = pr.x + pr.w / 2;
    const px = pc + tr.pan * pr.w / 2;
    e.rect(.{ .x = @min(pc, px), .y = pr.y + 1, .w = @max(1.5, @abs(px - pc)), .h = pr.h - 2 }, c, 0, col);
    e.rect(.{ .x = pc - 0.5, .y = pr.y - 1, .w = 1, .h = pr.h + 2 }, t.text_dim, 0, col);
    v.node(.{ .pan = tr.id }, .{ .x = pr.x, .y = pr.y - 2, .w = pr.w, .h = 12 }, col); // D96: ≥ 12 pt
    vw.emitWidthBox(v, e, .{ .x = col.x + 6, .y = col.y + 53, .w = sw - 12, .h = 8 }, tr.id, tr.width, t.look.display_well, c, t.text_secondary, false, col); // D155
    var gb: [16]u8 = undefined;
    _ = skin.readout(e, t, col.x + 6, col.y + 64.5, 8, std.fmt.bufPrint(&gb, "{d:.1}", .{tr.gain_db}) catch "", t.text_primary, col);
    const gr = Rect{ .x = col.x + 6, .y = col.y + 76, .w = sw - 12, .h = 8 };
    const u = std.math.clamp((tr.gain_db - vw.gain_min) / (vw.gain_max - vw.gain_min), 0, 1);
    if (@import("glass_slider.zig").enabled(t)) @import("glass_slider.zig").slider(e, t, gr, u, .{}, col) else skin.bar(e, t, gr, u, c, col); // D123
    v.node(.{ .gain = tr.id }, .{ .x = gr.x, .y = gr.y - 2, .w = gr.w, .h = 12 }, col);
    const meter_r = mixLower(v, e, tr, col, true).meter;
    const m: T.Meter = if (ti < v.status.meters.len) v.status.meters[ti] else .{};
    if (t.look.control.meter == .led) {
        var db: [2]f32 = undefined;
        for (&db, m.peak) |*d, pk| d.* = if (pk > 1e-6) 20 * std.math.log10(pk) else -120;
        skin.meterLed(e, t, meter_r, db, 2, col);
    } else View.meterPub(e, t, meter_r, m, col);
}

/// Live's crossfader assign: A and B keys right of M/S on a track strip (Main has none).
fn xfadeKeys(v: *View, e: *draw.Emitter, tr: *const core.Track, col: Rect, skinned: bool) void {
    if (tr.role == .main or col.w < 76) return;
    const t = &v.tok;
    const skin = @import("skin.zig");
    for ([_]core.project.XfadeSide{ .a, .b }, 0..) |side, k| {
        const r = Rect{ .x = col.x + 52 + @as(f32, @floatFromInt(k)) * 12, .y = col.y + 24, .w = 12, .h = 15 }; // D96: ≥ 12 pt
        const on = tr.xfade == side;
        const lab = if (side == .a) "A" else "B";
        const c = if (side == .a) t.accent else t.modulation;
        if (skinned) skin.key(e, t, r, lab, on, c, col) else v.button(e, r, lab, on, c, col);
        v.node(.{ .mix_xfade = .{ .track = tr.id, .side = side } }, r, col);
    }
}

/// Main's crossfader (a horizontal slider, A left, B right) above Main's fader. Returns the y
/// below it.
fn crossfaderRow(v: *View, e: *draw.Emitter, p: *const core.Project, tr: *const core.Track, col: Rect, y: f32) f32 {
    const t = &v.tok;
    e.text(.micro, "A", col.x + 6, y + 8, t.accent, col);
    e.text(.micro, "B", col.x + col.w - 12, y + 8, t.modulation, col);
    const r = Rect{ .x = col.x + 16, .y = y + 2, .w = col.w - 32, .h = 8 };
    const hit = Rect{ .x = r.x - 3, .y = r.y - 3, .w = r.w + 6, .h = r.h + 6 };
    if (@import("glass_slider.zig").enabled(t)) { // D123: the bubble, from the middle
        @import("glass_slider.zig").slider(e, t, hit, (p.crossfader + 1) / 2, .{ .bipolar = true }, col);
        v.node(.{ .mix_crossfader = tr.id }, hit, col);
        return y + 16;
    }
    e.rect(r, t.surface_inset, 2, col);
    const cx = r.x + r.w / 2;
    e.rect(.{ .x = cx - 0.5, .y = r.y - 1, .w = 1, .h = r.h + 2 }, t.text_dim, 0, col);
    const hx = cx + p.crossfader * (r.w / 2);
    e.rect(.{ .x = hx - 3, .y = r.y - 2, .w = 6, .h = r.h + 4 }, t.text_primary, 1, col);
    v.node(.{ .mix_crossfader = tr.id }, .{ .x = r.x - 3, .y = r.y - 3, .w = r.w + 6, .h = r.h + 6 }, col);
    return y + 16;
}

/// Below the gain bar: insert slots (the track's devices; click = show it in the rack, R19/R20
/// mixer inserts) when the strip is tall enough, then a vertical fader and the meter.
fn mixLower(v: *View, e: *draw.Emitter, tr: *const core.Track, col: Rect, skinned: bool) struct { meter: Rect } {
    const t = &v.tok;
    var y = col.y + 92;
    const slots: usize = if (col.h > 330) 5 else if (col.h > 240) 3 else 0;
    if (slots > 0) {
        e.text(.micro, "INSERTS", col.x + 6, y + 8, t.text_dim, col);
        y += 12;
        for (0..slots) |k| {
            const sr = Rect{ .x = col.x + 5, .y = y, .w = col.w - 10, .h = 14 };
            if (k < tr.devices.items.len) {
                const d = &tr.devices.items[k];
                e.rect(sr, if (d.bypass) t.surface_inset else t.surface_hover, t.radius_sm, col);
                e.text(.micro, devices.deviceName(d), sr.x + 5, sr.y + 10, if (d.bypass) t.text_dim else t.text_primary, sr);
                v.node(.{ .mix_insert = d.id }, sr, col);
            } else {
                e.rect(sr, t.surface_inset, t.radius_sm, col);
                if (k == tr.devices.items.len) {
                    e.text(.micro, "+", sr.x + sr.w / 2 - 2, sr.y + 10, t.text_dim, sr);
                    v.node(.{ .mix_insert_add = tr.id }, sr, col);
                }
            }
            y += 16;
        }
        y += 4;
    }
    if (tr.role == .main) if (v.project) |p| {
        y = crossfaderRow(v, e, p, tr, col, y);
    };
    // vertical fader (drag up/down; double-click = 0 dB) beside the meter
    const fh = @max(16, col.y + col.h - 6 - y);
    const fr = Rect{ .x = col.x + col.w / 2 - 16, .y = y, .w = 10, .h = fh };
    const u = std.math.clamp((tr.gain_db - vw.gain_min) / (vw.gain_max - vw.gain_min), 0, 1);
    const hit = Rect{ .x = fr.x - 4, .y = fr.y, .w = fr.w + 8, .h = fr.h };
    if (@import("glass_slider.zig").enabled(t)) { // D123: the bubble, vertical, in the fader's hit box
        @import("glass_slider.zig").slider(e, t, hit, u, .{ .vertical = true }, col);
        v.node(.{ .mix_fader = tr.id }, hit, col);
        return .{ .meter = .{ .x = col.x + col.w / 2 + 2, .y = y, .w = 10, .h = fh } };
    }
    e.rect(fr, if (skinned) t.look.display_well else t.surface_inset, if (skinned) 0 else 2, col);
    e.rect(.{ .x = fr.x + 1, .y = fr.y + fr.h - (fr.h - 2) * u - 1, .w = fr.w - 2, .h = (fr.h - 2) * u }, tk.withAlpha(t.text_secondary, 160), 0, col);
    const zy = fr.y + fr.h - (fr.h - 2) * ((0 - vw.gain_min) / (vw.gain_max - vw.gain_min)) - 1;
    e.rect(.{ .x = fr.x - 3, .y = zy, .w = fr.w + 6, .h = 1 }, t.text_dim, 0, col);
    e.rect(.{ .x = fr.x - 4, .y = fr.y + fr.h - (fr.h - 2) * u - 3, .w = fr.w + 8, .h = 5 }, t.text_primary, 1, col);
    v.node(.{ .mix_fader = tr.id }, .{ .x = fr.x - 4, .y = fr.y, .w = fr.w + 8, .h = fr.h }, col);
    return .{ .meter = .{ .x = col.x + col.w / 2 + 2, .y = y, .w = 10, .h = fh } };
}

pub fn mixPointerDown(v: *View, p: *const core.Project, target: vw.Target, y: f32) bool {
    switch (target) {
        .mix_fader => |id| {
            const ti = p.trackIndex(id) orelse return true;
            v.sel_track = id;
            const n = v.findNode(target) orelse return true;
            v.drag = .{ .mix_fader = .{ .track = id, .y0 = y, .db0 = @max(vw.gain_min, p.tracks.items[ti].gain_db), .h = n.rect.h } };
        },
        .mix_insert => |dev| {
            const loc = p.findDevice(dev) orelse return true;
            v.sel_track = p.tracks.items[loc.track].id;
            v.sel_device = dev;
            v.bottom = .devices;
            v.bottom_collapsed = false;
        },
        .mix_xfade => |a| {
            const ti = p.trackIndex(a.track) orelse return true;
            const cur = p.tracks.items[ti].xfade;
            v.edit(.{ .set_track_xfade = .{ .track = a.track, .side = if (cur == a.side) .none else a.side } }, 0);
        },
        .mix_crossfader => {
            const n = v.findNode(target) orelse return true;
            v.drag = .{ .crossfader = .{ .x0 = v.pointer[0], .v0 = p.crossfader, .w = @max(1, n.rect.w - 6) } };
        },
        .mix_insert_add => |tr| {
            v.sel_track = tr;
            @import("palette.zig").toggle(v);
            @import("palette.zig").setScope(v, .devices);
        },
        else => return false,
    }
    return true;
}

/// Main's crossfader: drag left/right (Shift = fine).
pub fn crossfaderDrag(v: *View, x: f32, mods: T.Mods) void {
    const d = v.drag.crossfader;
    const k: f32 = if (mods.shift) 0.1 else 1;
    const val = std.math.clamp(d.v0 + (x - d.x0) / (d.w / 2) * k, -1, 1);
    v.edit(.{ .set_crossfader = .{ .value = @round(val * 100) / 100 } }, v.dragKey(0x58, 1));
}

pub fn mixDrag(v: *View, y: f32, mods: T.Mods) void {
    const d = v.drag.mix_fader;
    const k: f32 = if (mods.shift) 0.1 else 1;
    const db = std.math.clamp(d.db0 + (d.y0 - y) / @max(1, d.h) * (vw.gain_max - vw.gain_min) * k, vw.gain_min, vw.gain_max);
    v.edit(.{ .set_track_gain = .{ .track = d.track, .db = @round(db * 10) / 10 } }, v.dragKey(2, d.track));
}

// ------------------------------------------------------------------ tool editor (D67)

/// The device a tool area shows: pinned, else the selected device, else the last selected
/// device (or the project's first device) so the Tool panel never opens blank by default.
pub fn toolDevice(v: *const View, i: u16) ?Id {
    const n = &av.tree(v).nodes[i];
    if (n.tool_dev != 0) return n.tool_dev;
    const p = v.project orelse return v.sel_device;
    if (v.sel_device) |d| {
        // a device chosen earlier on another track no longer overrides a track with its own devices
        if (p.findDevice(d)) |loc| {
            if (v.sel_track == null or p.tracks.items[loc.track].id == v.sel_track.?) return d;
        }
    }
    // selected track's first device
    if (v.sel_track) |st| if (p.trackIndex(st)) |ti| {
        const tr = &p.tracks.items[ti];
        if (tr.devices.items.len > 0) return tr.devices.items[0].id;
    };
    // last selected device (default fallback when current track has no devices or none selected)
    if (v.ws.last_tool_dev != 0 and p.findDevice(v.ws.last_tool_dev) != null) return v.ws.last_tool_dev;
    // first device anywhere in the project so the Tool panel starts populated
    for (p.tracks.items) |*tr| if (tr.devices.items.len > 0) return tr.devices.items[0].id;
    return null;
}

/// A visible tool area shows device `dev` (the rack then shows a compact summary, D67).
pub fn toolShows(v: *const View, dev: Id) bool {
    const t = av.tree(v);
    const p = v.project orelse return false;
    for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
        if (!n.live or n.editor != .tool) continue;
        const i: u16 = @intCast(ii);
        if (!visibleChain(t, i)) continue;
        const d = toolDevice(v, i) orelse continue;
        if (d == dev and p.findDevice(d) != null) return true;
    }
    return false;
}

fn visibleChain(t: *const at.Tree, i: u16) bool {
    if (t.floatOf(i) != null) return t.nodes[i].visible;
    var k = i;
    while (k != at.nil) : (k = t.nodes[k].parent) if (!t.nodes[k].visible) return false;
    var root = i;
    while (t.nodes[root].parent != at.nil) root = t.nodes[root].parent;
    return root == t.root and (t.maximized == at.nil or t.maximized == i);
}

fn tool(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, i: u16, r: Rect) void {
    const t = &v.tok;
    const dev = toolDevice(v, i);
    var tb: [96]u8 = undefined;
    const loc = if (dev) |d| p.findDevice(d) else null;
    const title = if (loc) |l| std.fmt.bufPrint(&tb, "{s} · {s}{s}", .{ devices.deviceName(&p.tracks.items[l.track].devices.items[l.device]), p.tracks.items[l.track].name.slice(), if (av.tree(v).nodes[i].tool_dev == 0) " · follows selection" else " · pinned" }) catch "" else "";
    const body = header(v, e, i, r, title);
    // pin / follow toggle
    if (loc != null) {
        const pr = Rect{ .x = r.x + r.w - 62, .y = r.y + 3, .w = 52, .h = 16 };
        v.button(e, pr, if (av.tree(v).nodes[i].tool_dev == 0) "Pin" else "Unpin", av.tree(v).nodes[i].tool_dev != 0, t.accent, r);
        v.node(.{ .tool_pick = i }, pr, r);
    }
    if (loc == null) {
        bodyBg(v, e, i, body);
        note(v, e, body, "No devices yet — add an EQ, FX, or synth to edit it here.");
        return;
    }
    if (!devices.emitTool(v, e, L, p, body, dev.?)) {
        bodyBg(v, e, i, body);
        note(v, e, body, "Device not found.");
    }
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, target: vw.Target, x: f32, y: f32, clicks: u8) void {
    switch (target) {
        .browser_folder => |f| v.ws.browser.open[f] = !v.ws.browser.open[f],
        .browser_row => |k| {
            const b = &v.ws.browser;
            if (k >= b.items.items.len) return;
            b.sel = k;
            @import("live_browser_ui.zig").selected(v, k); // D117 preview
            const it = b.items.items[k];
            if (it.is_dir) { // D117 Places tree: a click opens / closes the folder
                if (clicks < 2) @import("live_browser_ui.zig").toggleDir(v, it.detail);
                return;
            }
            if (it.section == .track) {
                if (v.project) |p| _ = v.revealTrack(p, it.track);
                return;
            }
            if (clicks >= 2) {
                v.req(.{ .palette_run = .{ .section = it.section, .key = it.key, .track = v.sel_track } });
                return;
            }
            v.drag = .{ .browser_item = .{ .idx = k, .x0 = x, .y0 = y, .dragging = false } };
        },
        .overview => {
            overviewSeek(v, x);
            v.drag = .overview_seek;
        },
        .tool_pick => |i| {
            const n = &av.tree(v).nodes[i];
            n.tool_dev = if (n.tool_dev == 0) (v.sel_device orelse 0) else 0;
            av.tree(v).touch();
        },
        else => {},
    }
}

pub fn pointerDrag(v: *View, x: f32, y: f32) void {
    switch (v.drag) {
        .browser_item => |*d| if (@abs(x - d.x0) + @abs(y - d.y0) > 4) {
            if (!d.dragging) @import("drop_ui.zig").begin(v, d.idx); // D188: length + waveform
            d.dragging = true;
        },
        .overview_seek => overviewSeek(v, x),
        else => {},
    }
}

pub fn pointerUp(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32) void {
    switch (v.drag) {
        .browser_item => |d| {
            if (!d.dragging) return;
            @import("drop_ui.zig").release(v, L, p, d.idx, x, y); // D188: lanes, the new lane, Session slots
        },
        else => {},
    }
}

/// Wheel over a list editor scrolls it.
pub fn scrolled(v: *View, i: u16, ed: at.Editor, dy: f32) bool {
    _ = i;
    switch (ed) {
        .browser => {
            if (@import("live_browser_ui.zig").on(v)) v.lv_br.scroll = @max(0, v.lv_br.scroll + dy) else v.ws.browser.scroll = @max(0, v.ws.browser.scroll + dy);
            return true;
        },
        .session => {
            @import("session_ui.zig").scrolled(v, dy);
            return true;
        },
        else => return false,
    }
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, i: u16, r: Rect, ed: at.Editor) !void {
    const put = View.put;
    const F = std.fmt.bufPrint;
    const t = av.tree(v);
    var idb: [128]u8 = undefined;
    var pb: [96]u8 = undefined;
    const area_id = try F(&pb, "area.{s}", .{t.nodes[i].name.slice()});
    if (t.nodes[i].kind == .area and !(av.isLegacy(ed) and av.hosts(v, i))) {
        try put(w, first, filter, .{ .id = try F(&idb, "{s}.editor", .{area_id}), .parent = area_id, .role = "button", .name = ed.label(), .rect = .{ .x = r.x + 12, .y = r.y + 3, .w = 80, .h = 16 }, .visible = true, .value = "", .actions = "[\"click\"]" });
    }
    switch (ed) {
        .step_seq, .patterns => try @import("pattern_ui.zig").writeTree(v, w, first, filter, ed, area_id, .{ .x = r.x, .y = r.y + av.header_h, .w = r.w, .h = @max(0, r.h - av.header_h) }),
        .edit_tools, .clip_list, .time_ruler => try @import("edit_ui.zig").writeTree(v, w, first, filter, ed, area_id, .{ .x = r.x, .y = r.y + av.header_h, .w = r.w, .h = @max(0, r.h - av.header_h) }),
        .browser => {
            if (@import("live_browser_ui.zig").on(v)) return @import("live_browser_ui.zig").writeTree(v, w, first, filter); // D117
            const b = &v.ws.browser;
            const body = Rect{ .x = r.x, .y = r.y + av.header_h, .w = r.w, .h = @max(0, r.h - av.header_h) };
            var rows: [512]Row = undefined;
            const rh = zoomed(v, i, 18);
            for (browserRows(v, i, body, &rows)) |row| {
                const rr = Rect{ .x = body.x, .y = row.y, .w = body.w, .h = rh };
                if (row.item) |k| {
                    const it = b.items.items[k];
                    var vb: [64]u8 = undefined;
                    try put(w, first, filter, .{ .id = try F(&idb, "browser.item.{d}", .{k}), .parent = "browser", .role = "treeitem", .name = it.title, .rect = rr, .visible = View.vis(rr, body), .value = try F(&vb, "{{\"section\":\"{s}\",\"key\":{d}}}", .{ @tagName(it.section), it.key }), .actions = "[\"click\",\"double_click\",\"drag\"]" });
                } else {
                    try put(w, first, filter, .{ .id = try F(&idb, "browser.folder.{d}", .{row.folder}), .parent = "browser", .role = "treeitem", .name = folder_labels[row.folder], .rect = rr, .visible = View.vis(rr, body), .extra = if (b.open[row.folder]) ",\"expanded\":true" else ",\"expanded\":false", .actions = "[\"click\"]" });
                }
            }
        },
        .info => {
            const inf = &v.ws.info;
            try put(w, first, filter, .{ .id = "info", .parent = area_id, .role = "status", .name = inf.title[0..inf.title_len], .rect = r, .visible = true });
        },
        .overview => try put(w, first, filter, .{ .id = "overview", .parent = area_id, .role = "scrollbar", .name = "Song overview", .rect = r, .visible = true, .actions = "[\"click\",\"drag\"]" }),
        .session => try @import("session_ui.zig").writeTree(v, w, first, filter, area_id, r),
        .mixer => {
            try writeMixer(v, w, first, filter, area_id, r);
        },
        .magic => try @import("magic_ui.zig").writeTree(v, w, first, filter, area_id, .{ .x = r.x, .y = r.y + av.header_h, .w = r.w, .h = @max(0, r.h - av.header_h) }),
        .synth_station => try vw.station.writeTree(v, w, first, filter, area_id, 0),
        .specimen_lab => try @import("lab_ui.zig").writeTree(v, w, first, filter, area_id, .{ .x = r.x, .y = r.y + av.header_h, .w = r.w, .h = @max(0, r.h - av.header_h) }),
        .organism, .orbs => try @import("aero_ui.zig").writeTree(v, w, first, filter, area_id, .{ .x = r.x, .y = r.y + av.header_h, .w = r.w, .h = @max(0, r.h - av.header_h) }, ed == .organism),
        .tool => {
            var vb: [64]u8 = undefined;
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.tool", .{area_id}), .parent = area_id, .role = "group", .name = "Tool editor", .rect = r, .visible = true, .value = try F(&vb, "{{\"device\":{d},\"pinned\":{}}}", .{ toolDevice(v, i) orelse 0, t.nodes[i].tool_dev != 0 }) });
        },
        else => {},
    }
}
