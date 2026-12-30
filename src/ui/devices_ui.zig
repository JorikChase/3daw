//! Bottom device panel on the D55 layout kit: device tabs for the selected track (EQ / Shaper /
//! plugins) with a bypass dot each, "+ EQ" / "+ Shaper", and the selected device's editor:
//! EQ (response curve + band handles + band chips), shaper (chips, depth/phase, curve + points)
//! or plugin (sandbox, "Open editor", a ZON panel (D53) if one exists, else the generic grid).
//! Every element carries the MCP id/role/states it had before the port, and hit nodes come from
//! the same elements, so `ui_click` by id and the tree stay identical.
//! `shaperParts` / `pluginParts` / `view.deviceParts` remain the geometry the interaction code
//! uses; the kit layout reproduces them exactly (asserted in view_test).
//! M5 layout (docs/m5/layout.md): every device of the selected track is shown side by side in
//! a horizontally scrolling rack. A device is "auto" (shares the rack width by its default
//! width, never below its minimum) until its right edge is dragged; then it keeps that width
//! (double-click the edge: auto again). The parts functions take `devLayout(…)`, a Layout whose
//! `panel` is that device's column, so each body reflows to its own width.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const shaper = @import("shaper_ui.zig");
const wg = @import("layout/widgets.zig");
const gsw = @import("glass_switch.zig");
const panels = @import("layout/panels.zig");
const fxui = @import("fx_ui.zig");
const skin = @import("skin.zig");
const prim = @import("prim.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const LK = vw.LK;

/// R32: the project being drawn, only while the device panel / a tool area is emitted (so
/// placeholders get their label; never a pointer kept past the draw).
threadlocal var cur_project: ?*const core.Project = null;

pub const foreign_label = "Needs a newer 3DAW";

pub fn deviceName(d: *const core.Device) []const u8 {
    if (cur_project) |p| if (p.isForeign(d.id)) return foreign_label;
    return switch (d.kind) {
        .eq => "EQ",
        .shaper => "Shaper",
        .plugin => if (d.plugin.name.len > 0) d.plugin.name.slice() else d.plugin.uid.slice(),
        .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => fxui.kindName(d.kind),
    };
}

pub const ShaperParts = struct { target_x: f32, chips_y: f32, depth: Rect, phase: Rect, graph: Rect };

/// D62 Lane Stack geometry (== shaperBody): `graph` is the first module's lane graph when the
/// device has one module.
pub fn shaperParts(L: Layout) ShaperParts {
    const p = L.panel;
    const y = p.y + Layout.panel_title_h + 8;
    return .{
        .target_x = p.x + 12,
        .chips_y = y + 3,
        .depth = .{ .x = p.x + 210, .y = y, .w = 90, .h = 18 },
        .phase = .{ .x = p.x + 308, .y = y, .w = 90, .h = 18 },
        .graph = .{ .x = p.x + 86, .y = y + 42, .w = p.w - 98, .h = stackH(L) },
    };
}

/// Height of the Lane Stack (all module lanes).
pub fn stackH(L: Layout) f32 {
    return @max(18, L.panel.h - Layout.panel_title_h - 8 - 18 - 14 - 14 - 5 * 3 - 10);
}

pub const PluginParts = struct { sandbox: Rect, editor: Rect, grid: Rect };

pub fn pluginParts(L: Layout) PluginParts {
    const p = L.panel;
    const y = p.y + Layout.panel_title_h + 8;
    return .{
        .sandbox = .{ .x = p.x + p.w - 220, .y = y, .w = 70, .h = 18 },
        .editor = .{ .x = p.x + p.w - 142, .y = y, .w = 130, .h = 18 },
        .grid = .{ .x = p.x + 12, .y = y + 30, .w = p.w - 24, .h = p.h - Layout.panel_title_h - 44 },
    };
}

pub const col_w: f32 = 236;
pub const row_h: f32 = 18;

pub fn rowsPerColumn(grid: Rect) u32 {
    return @max(1, @as(u32, @intFromFloat(grid.h / row_h)));
}
pub fn pageSize(grid: Rect) u32 {
    return rowsPerColumn(grid) * @max(1, @as(u32, @intFromFloat(grid.w / col_w)));
}

// ------------------------------------------------------------------ rack geometry (M5)

/// Hairline between devices.
pub const sep_w: f32 = 1;
pub const dev_w_max: f32 = 4000;
pub const clip_bar_h: f32 = 22;

fn hasPanel(v: *const View, d: *const core.Device) bool {
    return d.kind == .plugin and v.panels.get(d.plugin.uid.slice()) != null;
}

/// Width a device starts from (its share of a wide rack is proportional to this).
pub fn defaultWidth(v: *const View, d: *const core.Device) f32 {
    return switch (d.kind) {
        .eq => @floatFromInt(d.eq_cfg.width), // EQ v2: wide (D61), "expand" fills the rack
        .shaper => 540, // D62/D63 Lane Stack: chips, curve / input, depth, phase
        .plugin => if (hasPanel(v, d)) 560 else 520,
        .compressor, .delay, .saturator, .limiter, .multiband, .tune, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock => 24 + 2 * fxui.col_w,
        .reverb => 900, // ---- Reverb: knob strip + display (Pro-R proportions)
        // D79 analysis devices: a square-ish display + a knob column
        .scope, .width => 420,
        .correlation => 380,
        .spectrum => 620,
        .loudness => 460,
        // native instruments: keyboard/zone map or pad grid beside the param columns
        .sampler => 920,
        .drums => 980,
        .specimen => 860,
        .fm => 620,
        .station => 1180,
    };
}

/// Smallest usable width: every control of the body still fits.
pub fn minWidth(d: *const core.Device) f32 {
    return switch (d.kind) {
        .eq => 560,
        .shaper => 440,
        .plugin => 360,
        .compressor, .delay, .saturator, .limiter, .multiband, .tune, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock => 260,
        .reverb => 820,
        .scope, .correlation, .width => 300,
        .spectrum, .loudness => 360,
        .sampler, .drums, .specimen, .fm => 520,
        .station => 640,
    };
}

fn clipBarH(v: *const View, p: *const core.Project) f32 {
    const cid = v.sel_clip orelse return 0;
    return if (p.findClip(cid) != null) clip_bar_h else 0;
}

/// The track whose devices the rack shows.
pub fn rackTrack(v: *const View, p: *const core.Project) ?*const core.Track {
    const ti = p.trackIndex(v.sel_track orelse return null) orelse return null;
    return &p.tracks.items[ti];
}

/// The rack row: below the panel title (and the clip bar), full width.
pub fn rackRect(v: *const View, L: Layout, p: *const core.Project) Rect {
    const y = L.panel.y + Layout.panel_title_h + clipBarH(v, p);
    return .{ .x = L.panel.x, .y = y, .w = L.panel.w, .h = @max(0, L.panel.y + L.panel.h - y) };
}

/// Smallest width a device gets when the rack shares out its width: `minWidth`, raised for the
/// parameter-grid devices to fit all their columns at the rack's current height (UX audit F2:
/// with many devices the second column of Compressor/Multiband was cut to an 8 px stub and its
/// parameters were unreachable). A width the user dragged is still only held to `minWidth`.
pub fn autoMinWidth(v: *const View, L: Layout, p: *const core.Project, d: *const core.Device) f32 {
    const kind = switch (d.kind) {
        .compressor, .delay, .saturator, .limiter, .multiband, .tune, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock => core.project.fxKind(d.kind) orelse return minWidth(d),
        else => return minWidth(d),
    };
    return @max(minWidth(d), fxui.fitWidth(kind, rackRect(v, L, p).h + Layout.panel_title_h));
}

/// Width of a device whose full editor is open in a tool area (D67): just its name.
pub const summary_w: f32 = 180;

fn summaryOnly(v: *const View, d: *const core.Device) bool {
    return vw.editors.toolShows(v, d.id);
}

/// Widths of a track's devices (unscrolled), written to `out` (first `out.len` devices).
pub fn widths(v: *const View, L: Layout, p: *const core.Project, tr: *const core.Track, out: []f32) []f32 {
    const n = @min(out.len, tr.devices.items.len);
    if (n == 0) return out[0..0];
    const avail = rackRect(v, L, p).w - sep_w * @as(f32, @floatFromInt(n - 1));
    var fixed: f32 = 0;
    var basis: f32 = 0;
    for (tr.devices.items[0..n]) |*d| {
        if (summaryOnly(v, d)) fixed += summary_w else if (v.dev_w.get(d.id)) |w| fixed += std.math.clamp(w, minWidth(d), dev_w_max) else basis += defaultWidth(v, d);
    }
    const k = if (basis > 0) @max(0, avail - fixed) / basis else 0;
    for (tr.devices.items[0..n], 0..) |*d, i| {
        out[i] = if (summaryOnly(v, d)) summary_w else if (v.dev_w.get(d.id)) |w|
            std.math.clamp(w, minWidth(d), dev_w_max)
        else
            std.math.clamp(@floor(defaultWidth(v, d) * k), autoMinWidth(v, L, p, d), dev_w_max);
    }
    // auto devices take the rounding rest so a fitting chain ends exactly at the rack edge
    if (basis > 0) {
        var sum: f32 = 0;
        for (out[0..n]) |w| sum += w;
        var i = n;
        while (i > 0) {
            i -= 1;
            if (v.dev_w.get(tr.devices.items[i].id) != null or summaryOnly(v, &tr.devices.items[i])) continue;
            const rest = avail - sum;
            if (rest > 0) out[i] += rest;
            break;
        }
    }
    return out[0..n];
}

pub const max_chain = 64;

/// Total width of the chain (devices + hairlines).
pub fn contentW(v: *const View, L: Layout, p: *const core.Project, tr: *const core.Track) f32 {
    var buf: [max_chain]f32 = undefined;
    const ws = widths(v, L, p, tr, &buf);
    var sum: f32 = 0;
    for (ws) |w| sum += w;
    if (ws.len > 1) sum += sep_w * @as(f32, @floatFromInt(ws.len - 1));
    return sum;
}

pub fn maxScroll(v: *const View, L: Layout, p: *const core.Project, tr: *const core.Track) f32 {
    return @max(0, contentW(v, L, p, tr) - rackRect(v, L, p).w);
}

/// Window x and width of device `dev`'s column (after the rack scroll), or null.
pub fn column(v: *const View, L: Layout, p: *const core.Project, dev: Id) ?struct { x: f32, w: f32, idx: usize } {
    const tr = rackTrack(v, p) orelse return null;
    var buf: [max_chain]f32 = undefined;
    const ws = widths(v, L, p, tr, &buf);
    var x = rackRect(v, L, p).x - v.rack_scroll;
    for (ws, 0..) |w, i| {
        if (tr.devices.items[i].id == dev) return .{ .x = x, .w = w, .idx = i };
        x += w + sep_w;
    }
    return null;
}

/// `L` with `panel` = the device's column (title row height included above the rack row), so
/// `deviceParts` / `shaperParts` / `pluginParts` and the bodies work per device. `L` itself
/// when the device is not in the rack.
pub fn devLayout(v: *const View, L: Layout, p: *const core.Project, dev: Id) Layout {
    const c = column(v, L, p, dev) orelse return L;
    const r = rackRect(v, L, p);
    var out = L;
    out.panel = .{ .x = c.x, .y = r.y - Layout.panel_title_h, .w = c.w, .h = r.h + Layout.panel_title_h };
    return out;
}

/// Right-edge grab zone of a device (drag = width, double-click = auto).
pub fn resizeRect(v: *const View, L: Layout, p: *const core.Project, dev: Id) ?Rect {
    const c = column(v, L, p, dev) orelse return null;
    const r = rackRect(v, L, p);
    const e = v.tok.hit_edge;
    return .{ .x = c.x + c.w + sep_w / 2 - e / 2, .y = r.y, .w = e, .h = r.h };
}

/// Scroll the rack so the selected device is in view (once per selection), and clamp.
fn reveal(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track) void {
    if (v.rack_track == null or v.rack_track.? != tr.id) {
        v.rack_track = tr.id;
        v.rack_scroll = 0;
        v.rack_revealed = null;
    }
    if (v.sel_device) |sd| if (v.rack_revealed == null or v.rack_revealed.? != sd) {
        v.rack_revealed = sd;
        if (column(v, L, p, sd)) |c| {
            const r = rackRect(v, L, p);
            if (c.x + c.w > r.x + r.w) v.rack_scroll += @min(c.x + c.w - (r.x + r.w), c.x - r.x);
            if (c.x < r.x) v.rack_scroll -= r.x - c.x;
        }
    };
    v.rack_scroll = std.math.clamp(v.rack_scroll, 0, maxScroll(v, L, p, tr));
}

// ------------------------------------------------------------------ panel

pub fn emitPanel(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    cur_project = p;
    defer cur_project = null;
    const t = &v.tok;
    const k = &v.lk;
    e.rect(.{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 }, t.line_divider, 0, .{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 });
    _ = k.begin(L.panel, L.panel);
    const rack = rackRect(v, L, p);
    var chain: ?*const core.Track = null;
    {
        // pinned to the area: a title row of many device tabs used to stretch the panel (and its
        // MCP bounds) past the area's right edge on narrow windows (polish-2)
        k.box(.{ .id = "device_panel", .tag = .device_panel, .role = "panel", .name = "Devices", .dir = .column, .w = .fixed, .wv = L.panel.w, .h = .grow, .bg = t.surface_panel, .clip = true });
        defer k.end();
        if (rackTrack(v, p)) |tr| {
            title(v, tr);
            if (!v.bottom_collapsed) {
                clipWarpBar(v, p);
                if (tr.devices.items.len == 0) {
                    k.box(.{ .w = .grow, .h = .grow, .pad = .{ .l = 44, .t = 18 } });
                    k.text("No devices on this track: add one above, or with Cmd+K", .{ .face = .sm, .color = t.text_dim });
                    k.end();
                } else {
                    reveal(v, L, p, tr);
                    chain = tr;
                    rackBody(v, L, p, tr);
                }
            }
        } else {
            k.box(.{ .w = .grow, .h = .fixed, .hv = Layout.panel_title_h, .bg = t.area_header, .pad = .{ .l = 12 }, .cross = .center });
            k.text("Select a track to see its devices", .{ .face = .sm, .color = t.text_dim });
            k.end();
        }
    }
    k.finish();
    k.emit(e, v.kitSink());
    const tr = chain orelse return;
    // hairlines between devices, the selected device's top edge, the clipped edges (no
    // scrollbar chrome: a line in the accent tint says "more this way")
    var buf: [max_chain]f32 = undefined;
    const ws = widths(v, L, p, tr, &buf);
    var x = rack.x - v.rack_scroll;
    const sel = v.selectedDevice(p);
    for (ws, 0..) |w, i| {
        const d = &tr.devices.items[i];
        if (skin.framed(t)) {
            moduleFrame(v, e, d, i, .{ .x = x, .y = rack.y, .w = w, .h = rack.h }, rack, sel != null and sel.?.dev.id == d.id);
        } else if (sel != null and sel.?.dev.id == d.id) e.rect(.{ .x = x, .y = rack.y, .w = w, .h = 1 }, t.accent, 0, rack);
        e.rect(.{ .x = x + w, .y = rack.y, .w = sep_w, .h = rack.h }, t.line_divider, 0, rack);
        if (resizeRect(v, L, p, d.id)) |rr| {
            v.node(.{ .dev_resize = d.id }, rr, rack);
            if (v.dividerActive(.{ .dev_resize = d.id })) e.rect(.{ .x = x + w, .y = rack.y, .w = 1, .h = rack.h }, t.accent, 0, rack);
        }
        x += w + sep_w;
    }
    const edge = tk.withAlpha(t.accent, 150);
    if (v.rack_scroll > 0.5) e.rect(.{ .x = rack.x, .y = rack.y, .w = 1, .h = rack.h }, edge, 0, rack);
    if (v.rack_scroll < maxScroll(v, L, p, tr) - 0.5) e.rect(.{ .x = rack.x + rack.w - 1, .y = rack.y, .w = 1, .h = rack.h }, edge, 0, rack);
}

/// Neon of a device's tool (A44).
pub fn deviceNeon(t: *const tk.Tokens, d: *const core.Device) tk.Rgba {
    return t.look.neon(skin.toolNamed(@tagName(d.kind)));
}

/// D76 Console: the module frame drawn over a device's column (rims only: the body fill is the
/// device box's background, under the content) and its "01 EQ" tab on the top edge.
fn moduleFrame(v: *View, e: *draw.Emitter, d: *const core.Device, i: usize, r: Rect, rack: Rect, selected: bool) void {
    const t = &v.tok;
    const tool = skin.toolNamed(@tagName(d.kind));
    const c = if (d.bypass) tk.mix(t.look.neon(tool), t.text_dim, 0.6) else t.look.neon(tool);
    var shape = t.look.deviceShape(tool);
    if (!selected) shape.glow = 0;
    skin.frame(e, t, r.inset(1), .device, .{ .color = c, .fill = false, .shape = shape }, rack);
    var nb: [48]u8 = undefined;
    const label = std.fmt.bufPrint(&nb, "{d:0>2} {s}", .{ i + 1, deviceName(d) }) catch deviceName(d);
    _ = skin.tab(e, t, r.x + shape.size[0] * 0.6 + 2, r.y + 1, 11, label, "", c, rack);
}

/// Every device side by side in one clipped, horizontally scrolled row (`device_panel.rack`).
fn rackBody(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track) void {
    const k = &v.lk;
    var buf: [max_chain]f32 = undefined;
    const ws = widths(v, L, p, tr, &buf);
    const rack = rackRect(v, L, p);
    k.box(.{
        .id = "device_panel.rack",
        .tag = .rack,
        .role = "scroll_area",
        .name = "Device rack",
        .value = k.fmt("{{\"scroll_x\":{d:.1},\"content_w\":{d:.1},\"view_w\":{d:.1}}}", .{ v.rack_scroll, contentW(v, L, p, tr), rack.w }),
        .actions = "[\"scroll\",\"drag\"]",
        .w = .grow,
        .h = .grow,
        .gap = sep_w,
        .clip = true,
        .scroll = .{ v.rack_scroll, 0 },
    });
    defer k.end();
    for (ws, 0..) |w, i| {
        const d = &tr.devices.items[i];
        const DL = devLayout(v, L, p, d.id);
        const box: LK.Opts = .{ .w = .fixed, .wv = w, .h = .fixed, .hv = rack.h, .clip = true, .tag = .{ .device_body = d.id } };
        if (p.isForeign(d.id)) { // R32: made by a newer 3DAW
            foreignBody(v, p, tr, d, box);
            continue;
        }
        if (vw.editors.toolShows(v, d.id)) { // D67: the full editor is in a tool area
            summaryBody(v, d, box);
            continue;
        }
        switch (d.kind) {
            .eq => eqBody(v, DL, p, tr, d, box),
            .shaper => shaperBody(v, DL, p, tr, d, box),
            .plugin => pluginBody(v, DL, tr, d, box),
            .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => fxBody(v, DL, p, tr, d, box),
        }
    }
}

/// D67: compact summary of a device whose full editor is open in a tool area.
fn summaryBody(v: *View, d: *const core.Device, col: LK.Opts) void {
    const k = &v.lk;
    const t = &v.tok;
    var o = col;
    o.id = k.fmt("device_panel.summary.{d}", .{d.id});
    o.role = "device";
    o.name = deviceName(d);
    o.dir = .column;
    o.pad = .{ .l = 10, .t = 10, .r = 8 };
    o.gap = 6;
    o.bg = t.surface_raised;
    o.actions = "[\"click\"]";
    k.box(o);
    defer k.end();
    k.text(deviceName(d), .{ .face = .sm, .color = if (d.bypass) t.text_dim else t.text_primary });
    k.text("Open in the tool editor area", .{ .face = .micro, .color = t.text_dim });
}

/// D67: one device's full editor in an area of its own; `r` is the area below its header.
/// Uses the rack's ids (`device_panel.device.<id>…`): the rack shows a summary meanwhile.
pub fn emitTool(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, r: Rect, dev: Id) bool {
    const loc = p.findDevice(dev) orelse return false;
    const tr = &p.tracks.items[loc.track];
    const d = &tr.devices.items[loc.device];
    cur_project = p;
    defer cur_project = null;
    var DL = L;
    DL.panel = .{ .x = r.x, .y = r.y - Layout.panel_title_h, .w = r.w, .h = r.h + Layout.panel_title_h };
    const k = &v.lk;
    v.tool_emit = true;
    defer v.tool_emit = false;
    _ = k.begin(r, r);
    {
        k.box(.{ .w = .grow, .h = .grow, .bg = v.tok.surface_panel });
        defer k.end();
        const box: LK.Opts = .{ .w = .fixed, .wv = r.w, .h = .fixed, .hv = r.h, .clip = true, .tag = .{ .device_body = d.id } };
        if (p.isForeign(d.id)) foreignBody(v, p, tr, d, box) else switch (d.kind) {
            .eq => eqBody(v, DL, p, tr, d, box),
            .shaper => shaperBody(v, DL, p, tr, d, box),
            .plugin => pluginBody(v, DL, tr, d, box),
            .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => fxBody(v, DL, p, tr, d, box),
        }
    }
    k.finish();
    k.emit(e, v.kitSink());
    return true;
}

fn title(v: *View, tr: *const core.Track) void {
    const t = &v.tok;
    const k = &v.lk;
    const p = v.project.?;
    const sel = v.selectedDevice(p);
    k.box(.{ .w = .grow, .h = .fixed, .hv = Layout.panel_title_h, .bg = t.area_header, .pad = .{ .l = 8, .r = 12 }, .gap = 4, .cross = .center, .clip = true });
    defer k.end();
    if (tr.kind == .midi) { // M4: this area can show the piano roll instead (D27)
        vw.piano.editorChips(v, true);
        k.leaf(.{ .w = .fixed, .wv = 6 });
    }
    for (tr.devices.items) |*d| {
        const is_sel = sel != null and sel.?.dev.id == d.id;
        k.box(.{
            .id = k.fmt("device_panel.tab.{d}", .{d.id}),
            .tag = .{ .device_tab = d.id },
            .role = "tab",
            .name = deviceName(d),
            .states = k.fmt(",\"selected\":{},\"kind\":\"{s}\",\"enabled\":{}", .{ is_sel, @tagName(d.kind), !d.bypass }),
            .actions = "[\"click\"]",
            .h = .fixed,
            .hv = 16,
            .pad = .{ .l = 3, .r = 10 },
            .gap = 3,
            .cross = .center,
            .bg = if (skin.framed(t)) null else if (is_sel) t.surface_hover else t.surface_raised,
            .radius = t.radius_sm,
            .custom = if (skin.framed(t)) drawDeviceTab else null,
            .custom_ctx = if (skin.framed(t)) k.keep(TabCtx, .{ .t = t, .color = deviceNeon(t, d), .selected = is_sel }) else null,
        });
        defer k.end();
        k.leaf(.{
            .id = k.fmt("device_panel.device.{d}.bypass", .{d.id}),
            .tag = .{ .eq_bypass = d.id },
            .role = "toggle",
            .name = "On",
            .states = k.fmt(",\"checked\":{}", .{!d.bypass}),
            .actions = "[\"click\"]",
            .w = .fixed,
            .wv = 14,
            .h = .fixed,
            .hv = 14,
            .custom = wg.drawDot,
            .custom_ctx = k.keep(wg.DotCtx, .{ .color = if (d.bypass) t.text_dim else t.accent, .size = 8 }),
        });
        const missing = d.kind == .plugin and !pluginLoaded(v, d.id);
        const name_c = if (missing) t.state_warn else if (skin.framed(t)) (if (is_sel) skin.onColor(deviceNeon(t, d)) else deviceNeon(t, d)) else if (is_sel) t.text_primary else t.text_secondary;
        k.text(deviceName(d), .{ .face = .xs_medium, .color = name_c });
        if (missing) k.text("!", .{ .face = .xs_medium, .color = t.state_warn });
    }
    k.leaf(.{ .w = .fixed, .wv = 2 });
    const track_v = k.fmt("{{\"track\":\"arrangement.track.{d}\"}}", .{tr.id});
    wg.button(k, t, LK.Opts{ .id = "device_panel.add_eq", .tag = .{ .add_eq = tr.id }, .role = "button", .name = "Add EQ", .value = track_v, .actions = "[\"click\"]", .w = .fixed, .wv = 38, .h = .fixed, .hv = 16 }, "+ EQ", false, t.accent);
    wg.button(k, t, LK.Opts{ .id = "device_panel.add_shaper", .tag = .{ .add_shaper = tr.id }, .role = "button", .name = "Add shaper", .value = track_v, .actions = "[\"click\"]", .w = .fixed, .wv = 58, .h = .fixed, .hv = 16 }, "+ Shaper", false, t.accent);
    k.leaf(.{ .w = .grow });
    k.text(tr.name.slice(), .{ .face = .sm, .color = t.text_dim });
}

const TabCtx = struct { t: *const tk.Tokens, color: tk.Rgba, selected: bool };

/// Console device tab in the panel title: neon plate cut at 45° when selected, an outline else.
fn drawDeviceTab(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const TabCtx = @ptrCast(@alignCast(ctx));
    const sh = c.t.look.shapeOf(.header);
    var st = sh.style();
    if (c.selected) {
        st.glow = c.t.look.glowOf(3);
        prim.shape(e, r, c.color, st, clip);
    } else {
        prim.shape(e, r, c.t.look.device_body, st, clip);
        st.stroke = 1;
        prim.shape(e, r, tk.withAlpha(c.color, 120), st, clip);
    }
}

fn deviceBox(v: *View, tr: *const core.Track, d: *const core.Device, col: LK.Opts, o: LK.Opts) []const u8 {
    const k = &v.lk;
    const did = k.fmt("device_panel.device.{d}", .{d.id});
    var opts = o;
    opts.w = col.w;
    opts.wv = col.wv;
    opts.h = col.h;
    opts.hv = col.hv;
    opts.clip = col.clip;
    opts.tag = col.tag;
    opts.actions = "[\"click\",\"drag\"]";
    opts.id = did;
    opts.role = "device";
    opts.name = deviceName(d);
    if (skin.framed(&v.tok)) { // D76: module plate (layout unchanged); Field: a rounded card
        opts.bg = v.tok.look.device_body;
        const ds = v.tok.look.shapeOf(.device);
        if (ds.corner[0] == .round) opts.radius = ds.size[0];
    }
    opts.states = k.fmt(",\"enabled\":{},\"kind\":\"{s}\"", .{ !d.bypass, @tagName(d.kind) });
    opts.value = k.fmt("{{\"track\":\"arrangement.track.{d}\"}}", .{tr.id});
    k.box(opts);
    return did;
}

// ------------------------------------------------------------------ EQ (v2: eq_ui.zig)

fn eqBody(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, column_opts: LK.Opts) void {
    const did = deviceBox(v, tr, dev, column_opts, .{ .dir = .column, .pad = .{ .l = 6, .r = 6, .t = 4 }, .gap = 4 });
    defer v.lk.end();
    vw.eq.body(v, L, p, tr, dev, did);
}

// ------------------------------------------------------------------ shaper (D62 Lane Stack)

/// One module lane's graph: before (grey) / after (module colour) scope behind the curve.
const ModCtx = struct { v: *View, p: *const core.Project, id: Id, shape: core.project.Shape, color: tk.Rgba };

fn drawModule(ctx: ?*const anyopaque, e: *draw.Emitter, g: Rect, clip: Rect) void {
    const c: *const ModCtx = @ptrCast(@alignCast(ctx));
    const t = &c.v.tok;
    const gc = g.intersect(clip);
    e.rect(g, t.surface_inset, t.radius_sm, gc);
    for (1..4) |q| {
        const x = g.x + g.w * @as(f32, @floatFromInt(q)) / 4;
        e.rect(.{ .x = x, .y = g.y, .w = 1 / c.v.scale, .h = g.h }, t.line_grid, 0, gc);
    }
    if (c.v.shaper_scope) |sc| {
        var bins: [2][T.shaper_scope_bins]f32 = undefined;
        if (sc.read(sc.ctx, c.id, &bins)) {
            const bw = g.w / @as(f32, T.shaper_scope_bins);
            const mid = g.y + g.h / 2;
            for (0..2) |j| for (bins[j], 0..) |pk, i| {
                const h = @min(1, pk) * g.h;
                if (h < 0.5) continue;
                const col = if (j == 0) tk.withAlpha(t.text_dim, 70) else tk.withAlpha(c.color, 60);
                e.rect(.{ .x = g.x + @as(f32, @floatFromInt(i)) * bw, .y = mid - h / 2, .w = bw - 0.5, .h = h }, col, 0, gc);
            };
        }
    }
    shaper.drawModuleCurve(c.v, e, c.p, &c.shape, g, gc, c.color);
}

fn chip(k: *LK, t: *const tk.Tokens, o: LK.Opts, label: []const u8, on: bool, color: tk.Rgba) void {
    var opts = o;
    opts.h = .fixed;
    opts.hv = 12;
    opts.bg = if (on) color else t.surface_raised;
    opts.radius = 2;
    opts.pad = .{ .l = 3 };
    opts.cross = .center;
    k.box(opts);
    defer k.end();
    k.text(label, .{ .face = .micro, .color = if (on) vw.inkOn(t, color) else t.text_primary });
}

/// MCP id of a module inside the device: the device's first module keeps the device's own ids
/// (`….curve`, `….point.N`), hosted modules are `device_panel.device.<dev>.module.<lane>`.
fn moduleUiId(k: *LK, did: []const u8, dev: Id, id: Id) []const u8 {
    return if (id == dev) did else k.fmt("{s}.module.{d}", .{ did, id });
}

/// R16 Lane Stack: the selected module's chips, depth / phase and params on top, then one lane
/// per module (processing order, top to bottom), then "+ Module" and its kind menu.
fn shaperBody(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, col: LK.Opts) void {
    const t = &v.tok;
    const k = &v.lk;
    const sel = shaper.selectedModule(v, p, dev.id);
    const s = shaper.pendingShape(v, sel, shaper.shapeOf(p, sel) orelse dev.shape);
    const kc = shaper.moduleColor(t, s.target);
    const did = deviceBox(v, tr, dev, col, .{ .dir = .column, .pad = .{ .l = 12, .r = 12, .t = 8 }, .gap = 5 });
    defer k.end();
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .cross = .center, .clip = true });
        defer k.end();
        chip(k, t, .{ .id = k.fmt("{s}.select", .{did}), .tag = .{ .shape_select = sel }, .role = "button", .name = "Edit points", .actions = "[\"click\"]", .w = .fixed, .wv = 14 }, "~", true, kc);
        k.leaf(.{ .w = .fixed, .wv = 2 });
        chip(k, t, .{ .id = k.fmt("{s}.target", .{did}), .tag = .{ .shape_chip_target = sel }, .role = "button", .name = "Module kind", .value = k.fmt("{{\"current\":\"{s}\",\"module\":\"{s}\"}}", .{ @tagName(s.target), moduleUiId(k, did, dev.id, sel) }), .actions = "[\"click\",\"shift_click\"]", .w = .fixed, .wv = 42 }, shaper.target_label[@intFromEnum(s.target)], false, kc);
        k.leaf(.{ .w = .fixed, .wv = 2 });
        chip(k, t, .{ .id = k.fmt("{s}.rate", .{did}), .tag = .{ .shape_chip_rate = sel }, .role = "button", .name = "Rate", .value = k.fmt("{{\"current\":\"{s}\"}}", .{@tagName(s.rate)}), .actions = "[\"click\",\"shift_click\"]", .w = .fixed, .wv = 34 }, shaper.rate_label[@intFromEnum(s.rate)], false, kc);
        k.leaf(.{ .w = .fixed, .wv = 2 });
        // D63: preset curves and the curve input
        const pm = v.shaper_preset_for != null and v.shaper_preset_for.? == sel;
        chip(k, t, .{ .id = k.fmt("{s}.presets", .{did}), .tag = .{ .shaper_preset_menu = sel }, .role = "button", .name = "Preset curves", .states = k.fmt(",\"expanded\":{}", .{pm}), .actions = "[\"click\"]", .w = .fixed, .wv = 40 }, "CURVE", pm, kc);
        k.leaf(.{ .w = .fixed, .wv = 2 });
        var ib: [24]u8 = undefined;
        const il = shaper.inputLabel(p, s.input, &ib);
        chip(k, t, .{ .id = k.fmt("{s}.input", .{did}), .tag = .{ .shaper_input = sel }, .role = "button", .name = "Curve input", .value = k.fmt("{{\"current\":{d},\"label\":\"{s}\"}}", .{ s.input, il }), .actions = "[\"click\",\"shift_click\"]", .w = .fixed, .wv = 52 }, k.fmt("{s}", .{il}), s.input != core.project.none, kc);
        k.leaf(.{ .w = .fixed, .wv = 8 });
        const fill = tk.withAlpha(kc, 120);
        k.leaf(.{ .id = k.fmt("{s}.depth", .{did}), .tag = .{ .shape_depth = sel }, .role = "slider", .name = "Depth", .value = k.fmt("{{\"current\":{d:.3},\"min\":0,\"max\":1}}", .{s.depth}), .actions = "[\"drag\"]", .w = .fixed, .wv = 90, .h = .fixed, .hv = 18, .custom = wg.drawSlider, .custom_ctx = k.keep(wg.SliderCtx, .{ .t = t, .u = s.depth, .label = k.fmt("Depth {d:.0}%", .{s.depth * 100}), .fill = fill }) });
        k.leaf(.{ .w = .fixed, .wv = 8 });
        k.leaf(.{ .id = k.fmt("{s}.phase", .{did}), .tag = .{ .shape_phase = sel }, .role = "slider", .name = "Phase", .value = k.fmt("{{\"current\":{d:.3},\"min\":0,\"max\":1}}", .{s.phase}), .actions = "[\"drag\"]", .w = .fixed, .wv = 90, .h = .fixed, .hv = 18, .custom = wg.drawSlider, .custom_ctx = k.keep(wg.SliderCtx, .{ .t = t, .u = s.phase, .label = k.fmt("Phase {d:.0} deg", .{s.phase * 360}), .fill = fill }) });
    }
    { // the selected module's params (D62), real values via its spec table
        k.box(.{ .w = .grow, .h = .fixed, .hv = 14, .gap = 4, .cross = .center, .clip = true });
        defer k.end();
        const ss = core.project.moduleSpecs(s.target);
        if (ss.len == 0) k.text(k.fmt("{s}: depth and phase only", .{core.project.moduleName(s.target)}), .{ .face = .micro, .color = t.text_dim });
        for (ss, 0..) |sp, i| {
            const x = s.p[i];
            const u = core.fx.toNorm(sp, x);
            var buf: [32]u8 = undefined;
            const disp = core.fx.formatSpec(sp, x, &buf);
            k.text(sp.name, .{ .face = .micro, .color = t.text_secondary });
            k.leaf(.{
                .id = k.fmt("{s}.param.{d}", .{ did, i }),
                .tag = .{ .shaper_param = .{ .target = sel, .param = @intCast(i) } },
                .role = "slider",
                .name = sp.name,
                .value = k.fmt("{{\"current\":{d:.4},\"real\":{d:.4},\"min\":{d},\"max\":{d},\"unit\":\"{s}\",\"display\":\"{s}\",\"module\":\"{s}\"}}", .{ u, x, sp.min, sp.max, sp.unit, disp, moduleUiId(k, did, dev.id, sel) }),
                .actions = "[\"click\",\"drag\",\"double_click\"]",
                .w = .fixed,
                .wv = 44,
                .h = .fixed,
                .hv = 10,
                .custom = wg.drawBar,
                .custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = u }),
            });
            k.textOpts(k.fmt("{s}", .{disp}), .{ .face = .micro, .color = t.text_dim }, .{ .value_of = .{ .shaper_param = .{ .target = sel, .param = @intCast(i) } } });
            k.leaf(.{ .w = .fixed, .wv = 4 });
        }
    }
    var buf: [33]Id = undefined;
    const mods = shaper.deviceModules(tr, dev.id, &buf);
    const n: f32 = @floatFromInt(mods.len);
    const stack_h = stackH(L);
    const lane_h = @max(16, (stack_h - 2 * (n - 1)) / n);
    {
        k.box(.{ .id = k.fmt("{s}.modules", .{did}), .role = "list", .name = "Modules", .value = k.fmt("{{\"count\":{d}}}", .{mods.len}), .dir = .column, .w = .grow, .h = .fixed, .hv = stack_h, .gap = 2, .clip = true });
        defer k.end();
        for (mods, 0..) |mid, i| moduleLane(v, p, dev, did, mid, i, lane_h, mid == sel);
    }
    { // "+ Module" and, when open, one chip per kind
        k.box(.{ .w = .grow, .h = .fixed, .hv = 14, .gap = 3, .cross = .center, .clip = true });
        defer k.end();
        if (v.shaper_preset_for != null and v.shaper_preset_for.? == sel) { // D63 preset menu
            const ncat = @typeInfo(core.project.CurveCategory).@"enum".fields.len;
            const cat: core.project.CurveCategory = @enumFromInt(v.shaper_preset_cat % ncat);
            wg.button(k, t, LK.Opts{ .id = k.fmt("{s}.preset_cat", .{did}), .tag = .{ .shaper_preset_cat = sel }, .role = "button", .name = "Preset category", .value = k.fmt("{{\"current\":\"{s}\"}}", .{@tagName(cat)}), .actions = "[\"click\",\"shift_click\"]", .w = .fixed, .wv = 96, .h = .fixed, .hv = 14 }, core.project.curveCategoryName(cat), true, kc);
            for (core.project.curve_presets, 0..) |cp, pi| if (cp.category == cat) {
                chip(k, t, .{ .id = k.fmt("{s}.preset.{d}", .{ did, pi }), .tag = .{ .shaper_preset = .{ .target = sel, .preset = @intCast(pi) } }, .role = "menu_item", .name = cp.name, .actions = "[\"click\"]", .w = .fixed, .wv = @as(f32, @floatFromInt(cp.name.len)) * 5 + 8 }, cp.name, false, kc);
            };
            return;
        }
        const open = v.shaper_menu != null and v.shaper_menu.? == dev.id;
        wg.button(k, t, LK.Opts{ .id = k.fmt("{s}.add_module", .{did}), .tag = .{ .shaper_add = dev.id }, .role = "button", .name = "Add module", .states = k.fmt(",\"expanded\":{}", .{open}), .actions = "[\"click\"]", .w = .fixed, .wv = 62, .h = .fixed, .hv = 14 }, "+ Module", open, t.accent);
        if (open) inline for (@typeInfo(core.project.ShapeTarget).@"enum".fields) |fd| {
            const kind: core.project.ShapeTarget = @enumFromInt(fd.value);
            chip(k, t, .{ .id = k.fmt("{s}.add.{s}", .{ did, fd.name }), .tag = .{ .shaper_add_kind = .{ .device = dev.id, .kind = kind } }, .role = "menu_item", .name = k.fmt("Shaper: {s}", .{core.project.moduleName(kind)}), .actions = "[\"click\"]", .w = .fixed, .wv = 40 }, shaper.target_label[fd.value], true, shaper.moduleColor(t, kind));
        };
    }
}

/// One lane of the stack: header (name, on, remove) + graph (scope, curve, points if selected).
fn moduleLane(v: *View, p: *const core.Project, dev: *const core.Device, did: []const u8, mid: Id, i: usize, h: f32, selected: bool) void {
    const t = &v.tok;
    const k = &v.lk;
    const model = shaper.shapeOf(p, mid) orelse return;
    const s = shaper.pendingShape(v, mid, model);
    const on = shaper.moduleOn(p, mid) and !dev.bypass;
    const kc = shaper.moduleColor(t, s.target);
    const color = if (on) kc else t.text_dim;
    const lid = moduleUiId(k, did, dev.id, mid);
    k.box(.{ .w = .grow, .h = .fixed, .hv = h, .gap = 4 });
    defer k.end();
    {
        k.box(.{
            .id = k.fmt("{s}.header", .{lid}),
            .tag = .{ .shape_select = mid },
            .role = "button",
            .name = core.project.moduleName(s.target),
            .states = k.fmt(",\"selected\":{},\"checked\":{}", .{ selected, shaper.moduleOn(p, mid) }),
            .value = k.fmt("{{\"kind\":\"{s}\",\"index\":{d},\"lane\":{d}}}", .{ @tagName(s.target), i, mid }),
            .actions = "[\"click\"]",
            .w = .fixed,
            .wv = 70,
            .h = .grow,
            .pad = .{ .l = 2, .r = 2 },
            .gap = 3,
            .cross = .center,
            .bg = if (selected) t.surface_hover else t.surface_raised,
            .radius = t.radius_sm,
            .clip = true,
        });
        defer k.end();
        // [colour bar | on | LABEL ......... x]: the empty middle selects the module
        k.leaf(.{ .w = .fixed, .wv = 2, .h = .grow, .bg = color });
        k.leaf(.{ .id = k.fmt("{s}.on", .{lid}), .tag = .{ .shape_toggle = mid }, .role = "toggle", .name = "Module on", .states = k.fmt(",\"checked\":{}", .{shaper.moduleOn(p, mid)}), .actions = "[\"click\"]", .w = .fixed, .wv = 12, .h = .fixed, .hv = 12, .custom = wg.drawDot, .custom_ctx = k.keep(wg.DotCtx, .{ .color = if (shaper.moduleOn(p, mid)) kc else t.text_dim, .size = 7 }) });
        k.text(shaper.target_label[@intFromEnum(s.target)], .{ .face = .micro, .color = color });
        k.leaf(.{ .w = .grow });
        if (mid != dev.id) {
            k.box(.{ .id = k.fmt("{s}.remove", .{lid}), .tag = .{ .shaper_module_remove = mid }, .role = "button", .name = "Remove module", .actions = "[\"click\"]", .w = .fixed, .wv = 12, .h = .fixed, .hv = 12, .cross = .center, .pad = .{ .l = 3 } });
            k.text("x", .{ .face = .micro, .color = t.text_dim });
            k.end();
        }
    }
    k.box(.{
        .id = k.fmt("{s}.curve", .{lid}),
        .tag = .{ .shape_area = mid },
        .role = "curve",
        .name = "Shape",
        .value = k.fmt("{{\"points\":{d},\"kind\":\"{s}\",\"rate\":\"{s}\",\"depth\":{d:.3}}}", .{ s.n, @tagName(s.target), @tagName(s.rate), s.depth }),
        .actions = "[\"click\"]",
        .w = .grow,
        .h = .grow,
        .custom = drawModule,
        .custom_ctx = k.keep(ModCtx, .{ .v = v, .p = p, .id = mid, .shape = s, .color = color }),
    });
    defer k.end();
    if (!selected) return;
    for (s.points[0..s.n], 0..) |pt, pi| {
        k.leaf(.{
            .id = k.fmt("{s}.point.{d}", .{ lid, pi }),
            .tag = .{ .shape_point = .{ .target = mid, .idx = @intCast(pi) } },
            .role = "handle",
            .name = "Point",
            .value = k.fmt("{{\"x\":{d:.3},\"y\":{d:.3},\"bend\":{d:.2}}}", .{ pt.x, pt.y, pt.bend }),
            .actions = "[\"drag\",\"double_click\"]",
            .w = .fixed,
            .wv = 10,
            .h = .fixed,
            .hv = 10,
            .floating = .{ .parent_anchor = .{ pt.x, 1 - pt.y }, .self_anchor = .{ 0.5, 0.5 }, .z = 2 },
            .custom = wg.drawHandle,
            .custom_ctx = k.keep(wg.HandleCtx, .{ .t = t, .color = color, .size = 7, .selected = v.sel_point != null and v.sel_point.? == pi }),
        });
    }
}

// ------------------------------------------------------------------ plugin

/// False when the app knows this plug-in device has no running instance (not installed here,
/// failed to load); true when running or unknown (tests without a host).
pub fn pluginLoaded(v: *const View, dev: core.Id) bool {
    const pp = v.plugin_params orelse return true;
    const f = pp.loaded orelse return true;
    return f(pp.ctx, dev);
}

fn pluginBody(v: *View, L: Layout, tr: *const core.Track, dev: *const core.Device, col: LK.Opts) void {
    const t = &v.tok;
    const k = &v.lk;
    const pl = &dev.plugin;
    if (!pluginLoaded(v, dev.id)) return missingBody(v, tr, dev, col);
    // geometry == pluginParts: sandbox/editor at the right of the first row, grid 30 below
    const did = deviceBox(v, tr, dev, col, .{ .dir = .column, .pad = .{ .l = 12, .r = 12, .t = 8 }, .gap = 12 });
    defer k.end();
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .gap = 8, .cross = .center });
        defer k.end();
        { // M5: name + format clip in a narrow device; the buttons keep their place at the right
            k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .gap = 8, .cross = .center, .clip = true });
            defer k.end();
            k.text(deviceName(dev), .{ .face = .sm, .color = t.text_primary });
            k.text(k.fmt("{s}  {s}{s}", .{ @tagName(pl.format), pl.uid.slice(), if (pl.state_path.len > 0) "  (state saved)" else "" }), .{ .face = .micro, .color = t.text_dim });
        }
        if (v.panels.get(pl.uid.slice()) == null and v.plugin_params != null)
            wg.button(k, t, LK.Opts{ .id = k.fmt("{s}.save_panel", .{did}), .tag = .{ .save_panel = dev.id }, .role = "button", .name = "Save as panel", .actions = "[\"click\"]", .w = .fixed, .wv = 92, .h = .fixed, .hv = 18 }, "Save as panel", false, t.accent);
        gsw.button(v, k, t, LK.Opts{ .id = k.fmt("{s}.sandbox", .{did}), .tag = .{ .plugin_sandbox = dev.id }, .role = "toggle", .name = "Sandbox", .states = k.fmt(",\"checked\":{}", .{pl.sandbox}), .actions = "[\"click\"]", .w = .fixed, .wv = 70, .h = .fixed, .hv = 18 }, "Sandbox", pl.sandbox, t.state_warn);
        wg.button(k, t, LK.Opts{ .id = k.fmt("{s}.open_editor", .{did}), .tag = .{ .plugin_editor = dev.id }, .role = "button", .name = "Open editor", .value = k.fmt("{{\"format\":\"{s}\",\"uid\":\"{s}\"}}", .{ @tagName(pl.format), pl.uid.slice() }), .actions = "[\"click\"]", .w = .fixed, .wv = 130, .h = .fixed, .hv = 18 }, "Open editor", false, t.accent);
    }
    const grid_h = @max(0, L.panel.h - Layout.panel_title_h - 44);
    if (v.dock_dev != null and v.dock_dev.? == dev.id and !pl.sandbox) { // D54: the app hosts the editor's NSView here
        k.box(.{ .id = k.fmt("{s}.editor", .{did}), .tag = .{ .editor_area = dev.id }, .role = "editor", .name = "Plugin editor", .value = "{\"docked\":true}", .w = .grow, .h = .fixed, .hv = grid_h, .bg = tk.rgba(0, 0, 0, 255), .radius = t.radius_sm, .main = .center, .cross = .center });
        defer k.end();
        k.text("Plugin editor (docked)", .{ .face = .sm, .color = t.text_dim });
        return;
    }
    if (v.panels.get(pl.uid.slice())) |panel| {
        k.box(.{ .w = .grow, .h = .fixed, .hv = grid_h, .clip = true });
        defer k.end();
        panels.build(k, t, panel, .{ .dev = dev.id, .did = did, .params = v.plugin_params, .width = L.panel.w - 24 });
        return;
    }
    const prov = v.plugin_params orelse {
        k.text("Parameters appear when the plugin is loaded", .{ .face = .sm, .color = t.text_dim });
        return;
    };
    const grid = pluginParts(L).grid;
    const n = prov.count(prov.ctx, dev.id);
    const rows = rowsPerColumn(grid);
    const page = pageSize(grid);
    const cols = (n + rows - 1) / rows;
    const vis_cols = page / rows;
    v.param_scroll = @min(v.param_scroll, if (cols > vis_cols) cols - vis_cols else 0); // scroll by columns
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = grid_h, .clip = true, .scroll = .{ @as(f32, @floatFromInt(v.param_scroll)) * col_w, 0 } });
        defer k.end();
        var i: u32 = 0;
        var c: u32 = 0;
        while (c < cols) : (c += 1) {
            k.box(.{ .w = .fixed, .wv = col_w, .h = .grow, .dir = .column });
            defer k.end();
            var r: u32 = 0;
            while (r < rows and i < n) : ({
                r += 1;
                i += 1;
            }) {
                const prm = prov.get(prov.ctx, dev.id, i) orelse continue;
                k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 4, .cross = .center });
                defer k.end();
                k.box(.{ .w = .fixed, .wv = 92, .h = .fixed, .hv = row_h - 3, .clip = true, .cross = .center });
                k.text(k.fmt("{s}", .{prm.name}), .{ .face = .micro, .color = t.text_secondary });
                k.end();
                k.leaf(.{
                    .id = k.fmt("{s}.param.{d}", .{ did, prm.id }),
                    .tag = .{ .plugin_param = .{ .dev = dev.id, .index = i } },
                    .role = "slider",
                    .name = k.fmt("{s}", .{prm.name}),
                    .value = k.fmt("{{\"current\":{d:.4},\"min\":0,\"max\":1,\"display\":\"{s}\",\"steps\":{d}}}", .{ prm.value, prm.display, prm.steps }),
                    .actions = "[\"click\",\"drag\",\"scroll\"]",
                    .w = .fixed,
                    .wv = 96,
                    .h = .fixed,
                    .hv = row_h - 6,
                    .custom = wg.drawBar,
                    .custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = prm.value }),
                });
                k.textOpts(k.fmt("{s}", .{prm.display}), .{ .face = .micro, .color = t.text_dim }, .{ .value_of = .{ .plugin_param = .{ .dev = dev.id, .index = i } } });
            }
        }
    }
    if (n > page) {
        const start = v.param_scroll * rows;
        k.textOpts(k.fmt("{d}-{d} of {d} (scroll)", .{ start + 1, @min(n, start + page), n }), .{ .face = .micro, .color = t.text_dim }, .{ .floating = .{ .parent_anchor = .{ 0, 1 }, .self_anchor = .{ 0, 1 }, .offset = .{ 12, -1 } } });
    }
}

/// R32: a device a newer 3DAW made (a kind or value this build does not know). Not editable
/// here; it can be moved or deleted. Audio passes through it (an instrument is silent).
fn foreignBody(v: *View, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, col: LK.Opts) void {
    const t = &v.tok;
    const k = &v.lk;
    const did = deviceBox(v, tr, dev, col, .{ .dir = .column, .pad = .{ .l = 12, .r = 12, .t = 8 }, .gap = 8 });
    defer k.end();
    const what = p.foreignWhat(dev.id) orelse "";
    k.text(foreign_label, .{ .face = .sm, .color = t.text_primary });
    k.box(.{ .id = k.fmt("{s}.newer", .{did}), .role = "status", .name = foreign_label, .value = k.fmt("{{\"needs\":\"{s}\"}}", .{what}), .w = .grow, .h = .fit, .dir = .column, .gap = 6, .pad = .{ .l = 10, .r = 10, .t = 10, .b = 10 }, .bg = t.surface_raised, .radius = t.radius_sm });
    defer k.end();
    k.text(k.fmt("Made with a newer 3DAW ({s})", .{what}), .{ .face = .sm, .color = t.state_warn });
    if (tr.compat_proxy.media != 0) {
        k.text("Playing audio proxy from a newer 3DAW.", .{ .face = .micro, .color = t.accent });
    } else {
        k.text(if (dev.instrument) "It is silent here." else "Audio passes through it unchanged here.", .{ .face = .micro, .color = t.text_secondary });
    }
    k.text("You can move or delete it. Its settings are kept for everyone; update 3DAW to edit it.", .{ .face = .micro, .color = t.text_secondary });
}

/// A plug-in device whose plug-in is not running: say so instead of showing editor controls.
fn missingBody(v: *View, tr: *const core.Track, dev: *const core.Device, col: LK.Opts) void {
    const t = &v.tok;
    const k = &v.lk;
    const pl = &dev.plugin;
    const did = deviceBox(v, tr, dev, col, .{ .dir = .column, .pad = .{ .l = 12, .r = 12, .t = 8 }, .gap = 8 });
    defer k.end();
    k.text(deviceName(dev), .{ .face = .sm, .color = t.text_primary });
    k.box(.{ .id = k.fmt("{s}.missing", .{did}), .role = "status", .name = "Plug-in not available", .value = k.fmt("{{\"format\":\"{s}\",\"uid\":\"{s}\",\"state_saved\":{}}}", .{ @tagName(pl.format), pl.uid.slice(), pl.state_path.len > 0 }), .w = .grow, .h = .fit, .dir = .column, .gap = 6, .pad = .{ .l = 10, .r = 10, .t = 10, .b = 10 }, .bg = t.surface_raised, .radius = t.radius_sm });
    defer k.end();
    if (pl.format == .live) { // D100: a Live device kept from an imported set
        k.text(k.fmt("Ableton Live device: {s}", .{pl.uid.slice()}), .{ .face = .sm, .color = t.state_warn });
        k.text("3DAW has no version of it yet: audio passes through unchanged.", .{ .face = .micro, .color = t.text_secondary });
        k.text("Its settings are kept and go back to Live when you export the set.", .{ .face = .micro, .color = t.text_secondary });
        return;
    }
    k.text(k.fmt("{s} is not installed on this Mac", .{deviceName(dev)}), .{ .face = .sm, .color = t.state_warn });
    k.text(k.fmt("{s} {s}", .{ @tagName(pl.format), pl.uid.slice() }), .{ .face = .micro, .color = t.text_dim });
    k.text(if (pl.state_path.len > 0) "Its settings are kept in the project and load once it is installed." else "Install it, then reopen the project.", .{ .face = .micro, .color = t.text_secondary });
}

// ------------------------------------------------------------------ M5 FX

fn fxBody(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, col: LK.Opts) void {
    const did = deviceBox(v, tr, dev, col, .{ .dir = .column, .pad = .{ .l = 12, .r = 12, .t = 8 }, .gap = 12 });
    defer v.lk.end();
    // the device's own column, so the parameter grid splits its width, not the whole rack's
    // in a D67 tool area the area itself is the panel (not the device's rack column)
    fxui.body(v, if (v.tool_emit) L else devLayout(v, L, p, dev.id), p, tr, dev, did);
}

// ------------------------------------------------------------------ M4 stretch: clip warp bar

const mode_labels = [_][]const u8{ "Beats", "Tones", "Texture", "Re-Pitch", "Complex", "Complex Pro", "Complex Pro HQ" };

/// Beats mode labels, by `core.project.BeatsPreserve` / `TransientLoop`.
pub const preserve_labels = [_][]const u8{ "1 Bar", "1/2", "1/4", "1/8", "1/16", "1/32", "Transients" };
pub const tloop_labels = [_][]const u8{ "Loop Off", "Loop Fwd", "Back-Forth" };

/// A `clip_beats` click: cycle Preserve (what 0) or Transient Loop Mode (1), step Transient
/// Envelope by 10 × delta (2; double-click: 100).
pub fn beatsStep(v: *View, c: *const core.Clip, what: u8, delta: i8, clicks: u8) void {
    const w = c.warp;
    var pres = w.preserve;
    var lp = w.transient_loop;
    var env = w.transient_env;
    switch (what) {
        0 => pres = @enumFromInt((@intFromEnum(pres) + 1) % @typeInfo(core.project.BeatsPreserve).@"enum".fields.len),
        1 => lp = @enumFromInt((@intFromEnum(lp) + 1) % @typeInfo(core.project.TransientLoop).@"enum".fields.len),
        else => env = if (clicks >= 2) 100 else std.math.clamp(@round(env / 10) * 10 + 10 * @as(f32, @floatFromInt(delta)), 0, 100),
    }
    v.edit(.{ .set_clip_beats = .{ .clip = c.id, .preserve = pres, .loop = lp, .envelope = env } }, 0);
}

/// The Beats controls (Live: Preserve, Transient Loop Mode, Transient Envelope), shown while the
/// clip is in Beats mode. Ids `clip_bar.preserve`, `clip_bar.tloop`, `clip_bar.tenv_down/up`.
pub fn beatsControls(v: *View, c: *const core.Clip, compact: bool) void {
    const t = &v.tok;
    const k = &v.lk;
    const w = c.warp;
    const cv = k.fmt("{{\"preserve\":\"{s}\",\"loop\":\"{s}\",\"envelope\":{d:.0}}}", .{ @tagName(w.preserve), @tagName(w.transient_loop), w.transient_env });
    wg.button(k, t, LK.Opts{ .id = "clip_bar.preserve", .tag = .{ .clip_beats = .{ .clip = c.id, .what = 0 } }, .role = "button", .name = "Preserve", .value = cv, .actions = "[\"click\"]", .w = .fixed, .wv = if (compact) 58 else 66, .h = .fixed, .hv = 16 }, preserve_labels[@intFromEnum(w.preserve)], false, t.accent);
    wg.button(k, t, LK.Opts{ .id = "clip_bar.tloop", .tag = .{ .clip_beats = .{ .clip = c.id, .what = 1 } }, .role = "button", .name = "Transient Loop Mode", .value = k.fmt("\"{s}\"", .{@tagName(w.transient_loop)}), .actions = "[\"click\"]", .w = .fixed, .wv = if (compact) 58 else 66, .h = .fixed, .hv = 16 }, tloop_labels[@intFromEnum(w.transient_loop)], false, t.accent);
    if (compact) return;
    wg.button(k, t, LK.Opts{ .id = "clip_bar.tenv_down", .tag = .{ .clip_beats = .{ .clip = c.id, .what = 2, .delta = -1 } }, .role = "button", .name = "Transient Envelope down", .actions = "[\"click\",\"double_click\"]", .w = .fixed, .wv = 16, .h = .fixed, .hv = 16 }, "-", false, t.accent);
    k.textOpts(k.fmt("Env {d:.0}", .{w.transient_env}), .{ .face = .xs_medium, .color = t.text_primary }, .{ .value_of = .{ .clip_beats = .{ .clip = c.id, .what = 2 } } });
    wg.button(k, t, LK.Opts{ .id = "clip_bar.tenv_up", .tag = .{ .clip_beats = .{ .clip = c.id, .what = 2, .delta = 1 } }, .role = "button", .name = "Transient Envelope up", .value = k.fmt("{{\"envelope\":{d:.0}}}", .{w.transient_env}), .actions = "[\"click\",\"double_click\"]", .w = .fixed, .wv = 16, .h = .fixed, .hv = 16 }, "+", false, t.accent);
}

/// Minimal clip inspector for the selected clip: warp on/off, mode, transpose (D-later: a full
/// clip view with marker editing).
fn clipWarpBar(v: *View, p: *const core.Project) void {
    const t = &v.tok;
    const k = &v.lk;
    const cid = v.sel_clip orelse return;
    const loc = p.findClip(cid) orelse return;
    const c = &p.tracks.items[loc.track].clips.items[loc.clip];
    const w = c.warp;
    var nm: usize = 0;
    for (p.tracks.items[loc.track].warp_markers.items) |m| nm += @intFromBool(m.clip == cid);
    k.box(.{ .id = "clip_bar", .role = "toolbar", .name = "Clip", .w = .grow, .h = .fixed, .hv = 22, .bg = t.surface_raised, .pad = .{ .l = 8, .r = 12 }, .gap = 6, .cross = .center });
    defer k.end();
    // Live: the clip's own view (property boxes + sample editor); double-clicking the clip too
    wg.button(k, t, LK.Opts{ .id = "clip_bar.open", .tag = .{ .cv = .{ .part = .open, .id = cid } }, .role = "button", .name = "Show in the Clip View", .actions = "[\"click\"]", .w = .fixed, .wv = 34, .h = .fixed, .hv = 16 }, "Clip", false, t.accent);
    k.text(c.name.slice(), .{ .face = .xs_medium, .color = t.text_secondary });
    const clip_v = k.fmt("{{\"clip\":\"arrangement.clip.{d}\"}}", .{cid});
    gsw.button(v, k, t, LK.Opts{ .id = "clip_bar.warp", .tag = .{ .clip_warp = cid }, .role = "toggle", .name = "Warp", .value = clip_v, .states = k.fmt(",\"checked\":{}", .{w.on}), .actions = "[\"click\"]", .w = .fixed, .wv = 40, .h = .fixed, .hv = 16 }, "WARP", w.on, t.accent);
    wg.button(k, t, LK.Opts{ .id = "clip_bar.mode", .tag = .{ .clip_warp_mode = cid }, .role = "button", .name = "Warp mode", .value = k.fmt("\"{s}\"", .{@tagName(w.mode)}), .actions = "[\"click\"]", .w = .fixed, .wv = 72, .h = .fixed, .hv = 16 }, mode_labels[@intFromEnum(w.mode)], false, t.accent);
    if (w.mode == .beats) beatsControls(v, c, false);
    k.leaf(.{ .w = .fixed, .wv = 6 });
    k.text("Transpose", .{ .face = .micro, .color = t.text_dim });
    wg.button(k, t, LK.Opts{ .id = "clip_bar.transpose_down", .tag = .{ .clip_transpose = .{ .clip = cid, .delta = -1 } }, .role = "button", .name = "Transpose down", .actions = "[\"click\"]", .w = .fixed, .wv = 16, .h = .fixed, .hv = 16 }, "-", false, t.accent);
    k.textOpts(k.fmt("{d:>3} st{s}", .{ w.transpose, if (w.detune != 0) k.fmt(" {d:.0} ct", .{w.detune}) else "" }), .{ .face = .xs_medium, .color = if (w.on) t.text_primary else t.text_dim }, .{ .value_of = .{ .clip_transpose = .{ .clip = cid, .delta = 0 } } });
    wg.button(k, t, LK.Opts{ .id = "clip_bar.transpose_up", .tag = .{ .clip_transpose = .{ .clip = cid, .delta = 1 } }, .role = "button", .name = "Transpose up", .actions = "[\"click\"]", .w = .fixed, .wv = 16, .h = .fixed, .hv = 16 }, "+", false, t.accent);
    loopControls(v, p, cid);
    // clip gain (Live: the Gain slider of the audio Clip View), ±1 dB; the waveform follows it
    k.leaf(.{ .w = .fixed, .wv = 6 });
    k.text("Gain", .{ .face = .micro, .color = t.text_dim });
    wg.button(k, t, LK.Opts{ .id = "clip_bar.gain_down", .tag = .{ .clip_gain_step = .{ .clip = cid, .delta = -1 } }, .role = "button", .name = "Clip gain down", .actions = "[\"click\"]", .w = .fixed, .wv = 16, .h = .fixed, .hv = 16 }, "-", false, t.accent);
    { // Live's Gain slider: drag (⇧ fine), click and type a value, double-click 0 dB
        const live = @import("live_hdr_ui.zig");
        var lb: [32]u8 = undefined;
        const label = k.fmt("{s}", .{live.gainLabel(c.gain_db, &lb)});
        const u = (c.gain_db - live.gain_min) / (live.gain_max - live.gain_min);
        const typing = vw.values.isEditing(v, .{ .clip_gain_bar = cid });
        wg.sliderLeaf(k, LK.Opts{ .id = "clip_bar.gain", .tag = .{ .clip_gain_bar = cid }, .role = "slider", .name = "Clip gain", .value = k.fmt("{{\"current\":{d:.2},\"min\":{d},\"max\":{d},\"unit\":\"dB\",\"editing\":{}}}", .{ c.gain_db, live.gain_min, live.gain_max, typing }), .actions = "[\"drag\",\"click\",\"double_click\",\"type\"]", .w = .fixed, .wv = 84, .h = .fixed, .hv = 16 }, t, u, label, if (typing) tk.withAlpha(t.accent, 70) else tk.withAlpha(t.text_dim, 200)); // the track fader's fill; a faint accent while typing
    }
    wg.button(k, t, LK.Opts{ .id = "clip_bar.gain_up", .tag = .{ .clip_gain_step = .{ .clip = cid, .delta = 1 } }, .role = "button", .name = "Clip gain up", .value = k.fmt("{{\"gain_db\":{d:.2}}}", .{c.gain_db}), .actions = "[\"click\"]", .w = .fixed, .wv = 16, .h = .fixed, .hv = 16 }, "+", false, t.accent);
    k.leaf(.{ .w = .grow });
    k.text(k.fmt("{d} warp markers", .{nm}), .{ .face = .micro, .color = t.text_dim });
}

// ------------------------------------------------------------------ clip loop (Live's Clip View)

/// One beat in the clip's own units (audio: media frames at the project tempo; MIDI: ticks).
fn beatUnits(p: *const core.Project, cid: core.Id) i64 {
    const q: i64 = core.time.ticks_per_quarter;
    if (p.findClip(cid)) |loc| {
        const c = p.tracks.items[loc.track].clips.items[loc.clip];
        const sr = if (p.findMedia(c.media)) |m| m.sample_rate else p.sample_rate;
        return @max(1, @as(i64, @intFromFloat(@round(sr * 60 / p.tempo_bpm))));
    }
    return q;
}

const LoopView = struct { lp: core.project.ClipLoop, offset: i64, span: i64 };

/// The clip's loop, its start marker and its timeline span, all in the clip's own units.
fn loopView(p: *const core.Project, cid: core.Id) ?LoopView {
    switch (core.project.findAnyClip(p, cid) orelse return null) {
        .audio => |l| {
            const c = p.tracks.items[l.track].clips.items[l.clip];
            const sr = if (p.findMedia(c.media)) |m| m.sample_rate else p.sample_rate;
            const span: i64 = @intFromFloat(@round(core.time.tickToSample(c.length, p.tempo_bpm, sr)));
            return .{ .lp = c.loop, .offset = @intCast(c.offset), .span = @max(1, span) };
        },
        .midi => |l| {
            const c = p.tracks.items[l.track].midi_clips.items[l.index];
            return .{ .lp = c.loop, .offset = c.offset, .span = c.length };
        },
    }
}

fn beatLabel(k: anytype, units: i64, beat: i64) []const u8 {
    const b = @as(f64, @floatFromInt(units)) / @as(f64, @floatFromInt(beat));
    return k.fmt("{d:.2}", .{b + 1});
}

/// Live's Loop switch, Start (position) and Loop start / end, each ± one beat. Shared by the
/// audio clip bar and the piano roll's toolbar.
pub fn loopControls(v: *View, p: *const core.Project, cid: core.Id) void {
    const t = &v.tok;
    const k = &v.lk;
    const lv = loopView(p, cid) orelse return;
    const beat = beatUnits(p, cid);
    k.leaf(.{ .w = .fixed, .wv = 6 });
    gsw.button(v, k, t, LK.Opts{ .id = "clip_bar.loop", .tag = .{ .clip_loop = cid }, .role = "toggle", .name = "Loop", .states = k.fmt(",\"checked\":{}", .{lv.lp.on}), .value = k.fmt("{{\"on\":{},\"start\":{d},\"end\":{d},\"position\":{d}}}", .{ lv.lp.on, lv.lp.start, lv.lp.end, lv.offset }), .actions = "[\"click\"]", .w = .fixed, .wv = 40, .h = .fixed, .hv = 16 }, "LOOP", lv.lp.on, t.accent);
    const names = [_][]const u8{ "Start", "Loop", "End" };
    const vals = [_]i64{ lv.offset, lv.lp.start, lv.lp.end };
    const ids = [_][2][]const u8{ .{ "clip_bar.position_down", "clip_bar.position_up" }, .{ "clip_bar.loop_start_down", "clip_bar.loop_start_up" }, .{ "clip_bar.loop_end_down", "clip_bar.loop_end_up" } };
    for (names, vals, ids, 0..) |nm, val, id2, w| {
        if (w > 0 and !lv.lp.on) break; // loop start / end only matter while looping
        k.leaf(.{ .w = .fixed, .wv = 4 });
        k.text(nm, .{ .face = .micro, .color = t.text_dim });
        wg.button(k, t, LK.Opts{ .id = id2[0], .tag = .{ .clip_loop_step = .{ .clip = cid, .what = @intCast(w), .delta = -1 } }, .role = "button", .name = k.fmt("{s} earlier", .{nm}), .actions = "[\"click\"]", .w = .fixed, .wv = 14, .h = .fixed, .hv = 16 }, "-", false, t.accent);
        k.textOpts(beatLabel(k, val, beat), .{ .face = .xs_medium, .color = t.text_primary }, .{ .value_of = .{ .clip_loop_step = .{ .clip = cid, .what = @intCast(w), .delta = 0 } } });
        wg.button(k, t, LK.Opts{ .id = id2[1], .tag = .{ .clip_loop_step = .{ .clip = cid, .what = @intCast(w), .delta = 1 } }, .role = "button", .name = k.fmt("{s} later", .{nm}), .actions = "[\"click\"]", .w = .fixed, .wv = 14, .h = .fixed, .hv = 16 }, "+", false, t.accent);
    }
}

/// The Loop switch: switching on with no region yet loops the clip as it stands (Live).
pub fn toggleLoop(v: *View, p: *const core.Project, cid: core.Id) void {
    const lv = loopView(p, cid) orelse return;
    var lp = lv.lp;
    if (lp.end <= lp.start) lp = .{ .start = lv.offset, .end = lv.offset + lv.span };
    v.edit(.{ .set_clip_loop = .{ .clip = cid, .on = !lv.lp.on, .start = lp.start, .end = lp.end } }, 0);
}

/// D109: the on/off value of a toggle drawn as a glass switch (null: not one of them).
pub fn switchValue(p: *const core.Project, target: vw.Target) ?bool {
    return switch (target) {
        .clip_warp => |id| if (p.findClip(id)) |loc| p.tracks.items[loc.track].clips.items[loc.clip].warp.on else null,
        .clip_loop => |id| if (loopView(p, id)) |lv| lv.lp.on else null,
        .plugin_sandbox => |id| if (p.findDevice(id)) |loc| p.tracks.items[loc.track].devices.items[loc.device].plugin.sandbox else null,
        else => null,
    };
}

/// D109: set a glass switch's value on release (no edit when it already holds it).
pub fn setSwitch(v: *View, p: *const core.Project, target: vw.Target, on: bool) void {
    const cur = switchValue(p, target) orelse return;
    if (cur == on) return;
    switch (target) {
        .clip_warp => |id| if (p.findClip(id)) |loc| {
            const w = p.tracks.items[loc.track].clips.items[loc.clip].warp;
            v.edit(.{ .set_clip_warp = .{ .clip = id, .on = on, .mode = w.mode } }, 0);
        },
        .clip_loop => |id| toggleLoop(v, p, id),
        .plugin_sandbox => |id| v.edit(.{ .set_plugin_sandbox = .{ .device = id, .on = on } }, 0),
        else => {},
    }
}

/// D193: the Start / Loop start / Loop end numbers as values: beats from 1 (audio), bar.beat.16th
/// (MIDI clips, whose units are ticks).
pub fn loopVal(p: *const core.Project, cid: core.Id, what: u8) ?vw.values.Val {
    const lv = loopView(p, cid) orelse return null;
    const names = [_][]const u8{ "Start", "Loop start", "Loop end" };
    if (what >= names.len) return null;
    const x: f64 = @floatFromInt(switch (what) {
        0 => lv.offset,
        1 => lv.lp.start,
        else => lv.lp.end,
    });
    const def: f64 = if (what == 2) @floatFromInt(lv.offset + lv.span) else if (what == 1) @floatFromInt(lv.offset) else 0;
    if (p.findClip(cid) == null) return .{ .x = x, .def = def, .min = 0, .max = 1e12, .unit = .bbs, .name = names[what], .bpb = p.beats_per_bar, .step = 1 };
    const beat: f64 = @floatFromInt(beatUnits(p, cid));
    return .{ .x = x / beat + 1, .def = def / beat + 1, .min = 1, .max = 1e9, .unit = .beat_pos, .name = names[what] };
}

pub fn setLoopVal(v: *View, p: *const core.Project, cid: core.Id, what: u8, x: f64, key: u64) void {
    const lv = loopView(p, cid) orelse return;
    const units: i64 = @intFromFloat(@round(if (p.findClip(cid) == null) x else (x - 1) * @as(f64, @floatFromInt(beatUnits(p, cid)))));
    loopMove(v, p, cid, what, units - switch (what) {
        0 => lv.offset,
        1 => lv.lp.start,
        else => lv.lp.end,
    }, key);
}

fn loopStep(v: *View, p: *const core.Project, cid: core.Id, what: u8, delta: i8) void {
    const key = v.dragKey(0x10F, cid);
    v.drag_serial +%= 1;
    loopMove(v, p, cid, what, beatUnits(p, cid) * delta, key);
}

fn loopMove(v: *View, p: *const core.Project, cid: core.Id, what: u8, d: i64, key: u64) void {
    const lv = loopView(p, cid) orelse return;
    var lp = lv.lp;
    if (lp.end <= lp.start) lp = .{ .on = lp.on, .start = lv.offset, .end = lv.offset + lv.span };
    switch (what) {
        0 => { // the start marker (position): a trim that keeps the clip where it is
            const off = @max(0, lv.offset + d);
            switch (core.project.findAnyClip(p, cid).?) {
                .audio => |l| {
                    const c = p.tracks.items[l.track].clips.items[l.clip];
                    const frames: i64 = if (p.findMedia(c.media)) |m| @intCast(m.frames) else off;
                    v.edit(.{ .trim_clip = .{ .clip = cid, .start = c.start, .length = c.length, .offset = @intCast(@min(off, frames)) } }, key);
                },
                .midi => |l| {
                    const c = p.tracks.items[l.track].midi_clips.items[l.index];
                    v.edit(.{ .trim_midi_clip = .{ .clip = cid, .start = c.start, .length = c.length, .offset = off } }, key);
                },
            }
        },
        1 => lp.start = std.math.clamp(lp.start + d, 0, lp.end - 1),
        else => lp.end = @max(lp.start + 1, lp.end + d),
    }
    // the loop stays where it is when the position moves (a trim would carry it along)
    v.edit(.{ .set_clip_loop = .{ .clip = cid, .on = lp.on, .start = lp.start, .end = lp.end } }, key);
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, clicks: u8) void {
    _ = L;
    switch (target) {
        .device_tab => |id| v.sel_device = id,
        // M4 stretch
        .clip_warp => |id| if (p.findClip(id)) |loc| {
            const w = p.tracks.items[loc.track].clips.items[loc.clip].warp;
            v.edit(.{ .set_clip_warp = .{ .clip = id, .on = !w.on, .mode = w.mode } }, 0);
        },
        .clip_warp_mode => |id| if (p.findClip(id)) |loc| {
            const w = p.tracks.items[loc.track].clips.items[loc.clip].warp;
            const n = @typeInfo(core.project.WarpMode).@"enum".fields.len;
            const next: core.project.WarpMode = @enumFromInt((@intFromEnum(w.mode) + 1) % n);
            v.edit(.{ .set_clip_warp = .{ .clip = id, .on = w.on, .mode = next } }, 0);
        },
        .clip_loop => |id| toggleLoop(v, p, id),
        .clip_loop_step => |ls| loopStep(v, p, ls.clip, ls.what, ls.delta),
        .clip_gain_step => |cg| if (p.findClip(cg.clip)) |loc| {
            const g0 = p.tracks.items[loc.track].clips.items[loc.clip].gain_db;
            const g = if (clicks >= 2) 0 else std.math.clamp(@round(g0) + @as(f32, @floatFromInt(cg.delta)), -70, 24);
            v.edit(.{ .set_clip_gain = .{ .clip = cg.clip, .db = g } }, 0);
        },
        .clip_beats => |cb| if (p.findClip(cb.clip)) |loc| beatsStep(v, &p.tracks.items[loc.track].clips.items[loc.clip], cb.what, cb.delta, clicks),
        .clip_transpose => |ct| if (p.findClip(ct.clip)) |loc| {
            const w = p.tracks.items[loc.track].clips.items[loc.clip].warp;
            const st = std.math.clamp(@as(i16, w.transpose) + ct.delta, -48, 48);
            v.edit(.{ .set_clip_pitch = .{ .clip = ct.clip, .transpose = @intCast(st), .detune = w.detune } }, 0);
        },
        .add_shaper => |track| v.edit(.{ .add_device = .{ .track = track, .kind = .shaper } }, 0),
        .plugin_sandbox => |id| if (p.findDevice(id)) |loc| {
            const d = p.tracks.items[loc.track].devices.items[loc.device];
            v.edit(.{ .set_plugin_sandbox = .{ .device = id, .on = !d.plugin.sandbox } }, 0);
        },
        .plugin_editor => |id| if (p.findDevice(id)) |loc| { // D54: dock in-process, float sandboxed
            const d = p.tracks.items[loc.track].devices.items[loc.device];
            if (v.pendingBool(.set_plugin_sandbox, id, d.plugin.sandbox)) return v.req(.{ .open_plugin_editor = .{ .device = id } });
            v.dock_dev = if (v.dock_dev != null and v.dock_dev.? == id) null else id;
        },
        .save_panel => |id| if (p.findDevice(id)) |loc| {
            const d = &p.tracks.items[loc.track].devices.items[loc.device];
            const prov = v.plugin_params orelse return;
            const a = v.arenas[v.arena_in].allocator();
            var w: std.Io.Writer.Allocating = .init(a);
            panels.suggest(&w.writer, d.plugin.uid.slice(), prov, id) catch return;
            v.req(.{ .save_panel = .{ .device = id, .uid = a.dupe(u8, d.plugin.uid.slice()) catch return, .zon = w.written() } });
        },
        .plugin_param => |pr| {
            const prov = v.plugin_params orelse return;
            const prm = prov.get(prov.ctx, pr.dev, pr.index) orelse return;
            const r = (v.findNode(target) orelse return).rect;
            const val = prm.value; // D193: a press never changes a value, a drag adjusts it
            v.req(.{ .plugin_param = .{ .device = pr.dev, .param = prm.id, .value = val, .gesture = .begin } });
            v.drag = .{ .plugin_param = .{ .dev = pr.dev, .param = prm.id, .x0 = x, .v0 = val, .w = r.w, .last = val } };
        },
        .panel_param => |pp| {
            const cur = panels.paramValue(v.plugin_params, pp.dev, pp.param) orelse 0;
            switch (pp.kind) {
                .toggle => {
                    const nv: f32 = if (cur >= 0.5) 0 else 1;
                    v.req(.{ .plugin_param = .{ .device = pp.dev, .param = pp.param, .value = nv, .gesture = .begin } });
                    v.req(.{ .plugin_param = .{ .device = pp.dev, .param = pp.param, .value = nv, .gesture = .end } });
                },
                .menu => {
                    const steps: f32 = @floatFromInt(@max(2, panels.paramSteps(v.plugin_params, pp.dev, pp.param)));
                    var nv = cur + 1 / (steps - 1);
                    if (nv > 1.0001) nv = 0;
                    v.req(.{ .plugin_param = .{ .device = pp.dev, .param = pp.param, .value = nv, .gesture = .begin } });
                    v.req(.{ .plugin_param = .{ .device = pp.dev, .param = pp.param, .value = nv, .gesture = .end } });
                },
                .knob, .slider => {
                    v.req(.{ .plugin_param = .{ .device = pp.dev, .param = pp.param, .value = cur, .gesture = .begin } });
                    v.drag = .{ .plugin_param = .{ .dev = pp.dev, .param = pp.param, .x0 = x, .v0 = cur, .w = 120, .last = cur } };
                },
            }
        },
        .panel_xy => |xy| {
            const r = (v.findNode(target) orelse return).rect;
            const nx = std.math.clamp((x - r.x) / r.w, 0, 1);
            const ny = std.math.clamp(1 - (y - r.y) / r.h, 0, 1);
            v.req(.{ .plugin_param = .{ .device = xy.dev, .param = xy.x, .value = nx, .gesture = .begin } });
            v.req(.{ .plugin_param = .{ .device = xy.dev, .param = xy.y, .value = ny, .gesture = .begin } });
            v.drag = .{ .panel_xy = .{ .dev = xy.dev, .px = xy.x, .py = xy.y, .rect = r, .last = .{ nx, ny } } };
        },
        else => {},
    }
}

/// D54: tell the app where the docked editor is (on appear, move/resize, and when it goes away).
pub fn syncDock(v: *View, L: Layout, p: *const core.Project) void {
    _ = L;
    var now: ?struct { dev: Id, rect: Rect } = null;
    if (v.dock_dev) |dev| {
        if (p.findDevice(dev) == null) v.dock_dev = null else if (v.findNode(.{ .editor_area = dev })) |n| {
            now = .{ .dev = dev, .rect = n.rect };
        }
    }
    const prev = v.dock_sent;
    const same = if (prev == null and now == null) true else if (prev != null and now != null)
        prev.?.dev == now.?.dev and std.meta.eql(prev.?.rect, now.?.rect)
    else
        false;
    if (same) return;
    if (prev) |pv| if (now == null or now.?.dev != pv.dev) v.req(.{ .dock_editor = .{ .device = pv.dev, .rect = null } });
    if (now) |nw| v.req(.{ .dock_editor = .{ .device = nw.dev, .rect = .{ .x = nw.rect.x, .y = nw.rect.y, .w = nw.rect.w, .h = nw.rect.h } } });
    v.dock_sent = if (now) |nw| .{ .dev = nw.dev, .rect = nw.rect } else null;
}
