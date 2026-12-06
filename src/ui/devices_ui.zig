//! Bottom device panel, M2: device tabs for the selected track (EQ / Shaper / plugins) with a
//! bypass dot each, "+ EQ" / "+ Shaper", the shaper device editor (same curve editor as lanes)
//! and the plugin panel (name, format, sandbox flag, "Open editor", generic parameters from the
//! `PluginParams` provider). The EQ editor itself stays in view.zig.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const shaper = @import("shaper_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;

fn measure(v: *const View, face: draw.Face, s: []const u8) f32 {
    const e = draw.Emitter{ .out = &.{}, .s = v.scale, .glyphs = v.glyphs, .face_pt = .{ v.tok.font_sm, v.tok.font_xs, v.tok.font_micro, v.tok.font_xl } };
    return e.measure(face, s);
}

pub fn deviceName(d: *const core.Device) []const u8 {
    return switch (d.kind) {
        .eq => "EQ",
        .shaper => "Shaper",
        .plugin => if (d.plugin.name.len > 0) d.plugin.name.slice() else d.plugin.uid.slice(),
    };
}

pub const Tab = struct { dev: Id, rect: Rect, dot: Rect };
pub const TitleLayout = struct { tabs: [24]Tab = undefined, n: usize = 0, add_eq: Rect, add_shaper: Rect };

pub fn titleLayout(v: *const View, L: Layout, tr: *const core.Track) TitleLayout {
    const P = vw.deviceParts(L);
    var out = TitleLayout{ .add_eq = undefined, .add_shaper = undefined };
    var x = P.title.x + 8;
    const y = P.title.y + 3;
    for (tr.devices.items) |*d| {
        if (out.n >= out.tabs.len) break;
        const w = 30 + measure(v, .xs_medium, deviceName(d));
        out.tabs[out.n] = .{ .dev = d.id, .rect = .{ .x = x, .y = y, .w = w, .h = 16 }, .dot = .{ .x = x + 6, .y = y + 4, .w = 8, .h = 8 } };
        out.n += 1;
        x += w + 4;
    }
    out.add_eq = .{ .x = x + 6, .y = y, .w = 38, .h = 16 };
    out.add_shaper = .{ .x = x + 48, .y = y, .w = 58, .h = 16 };
    return out;
}

pub fn emitTitle(v: *View, e: *draw.Emitter, L: Layout, tr: *const core.Track) void {
    const t = &v.tok;
    const P = vw.deviceParts(L);
    const sel = if (v.project) |p| v.selectedDevice(p) else null;
    const TL = titleLayout(v, L, tr);
    for (TL.tabs[0..TL.n], tr.devices.items[0..TL.n]) |tab, *d| {
        const is_sel = sel != null and sel.?.dev.id == d.id;
        e.rect(tab.rect, if (is_sel) t.surface_hover else t.surface_raised, t.radius_sm, P.title);
        e.rect(tab.dot, if (d.bypass) t.text_dim else t.accent, 4, P.title);
        e.text(.xs_medium, deviceName(d), tab.rect.x + 20, tab.rect.y + 12, if (is_sel) t.text_primary else t.text_secondary, P.title);
        v.node(.{ .device_tab = d.id }, tab.rect, P.title);
        v.node(.{ .eq_bypass = d.id }, tab.dot.inset(-3), P.title);
    }
    v.button(e, TL.add_eq, "+ EQ", false, t.accent, P.title);
    v.node(.{ .add_eq = tr.id }, TL.add_eq, P.title);
    v.button(e, TL.add_shaper, "+ Shaper", false, t.accent, P.title);
    v.node(.{ .add_shaper = tr.id }, TL.add_shaper, P.title);
    const nw = measure(v, .sm, tr.name.slice());
    e.text(.sm, tr.name.slice(), P.title.x + P.title.w - nw - 12, P.title.y + 15, t.text_dim, P.title);
}

// ------------------------------------------------------------------ shaper device

pub const ShaperParts = struct { target_x: f32, chips_y: f32, depth: Rect, phase: Rect, graph: Rect };

pub fn shaperParts(L: Layout) ShaperParts {
    const p = L.panel;
    const y = p.y + Layout.panel_title_h + 8;
    return .{
        .target_x = p.x + 12,
        .chips_y = y + 3,
        .depth = .{ .x = p.x + 130, .y = y, .w = 120, .h = 18 },
        .phase = .{ .x = p.x + 262, .y = y, .w = 120, .h = 18 },
        .graph = .{ .x = p.x + 12, .y = y + 28, .w = p.w - 24, .h = p.h - Layout.panel_title_h - 44 },
    };
}

fn slider(v: *View, e: *draw.Emitter, r: Rect, label: []const u8, u: f32, clip: Rect) void {
    const t = &v.tok;
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w * std.math.clamp(u, 0, 1), .h = r.h }, tk.withAlpha(t.modulation, 120), t.radius_sm, clip);
    e.text(.micro, label, r.x + 5, r.y + r.h / 2 + 3.5, t.text_primary, r.intersect(clip));
}

pub fn emitShaper(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, dev: *const core.Device) void {
    const t = &v.tok;
    const S = shaperParts(L);
    const s = shaper.pendingShape(v, dev.id, dev.shape);
    shaper.emitDeviceChips(v, e, dev, S.target_x, S.chips_y, L.panel);
    var buf: [48]u8 = undefined;
    slider(v, e, S.depth, std.fmt.bufPrint(&buf, "Depth {d:.0}%", .{s.depth * 100}) catch "", s.depth, L.panel);
    v.node(.{ .shape_depth = dev.id }, S.depth, L.panel);
    slider(v, e, S.phase, std.fmt.bufPrint(&buf, "Phase {d:.0} deg", .{s.phase * 360}) catch "", s.phase, L.panel);
    v.node(.{ .shape_phase = dev.id }, S.phase, L.panel);
    const g = S.graph;
    e.rect(g, t.surface_inset, t.radius_sm, L.panel);
    for (1..4) |k| {
        const x = g.x + g.w * @as(f32, @floatFromInt(k)) / 4;
        e.rect(.{ .x = x, .y = g.y, .w = 1 / v.scale, .h = g.h }, t.line_grid, 0, g);
    }
    e.rect(.{ .x = g.x, .y = g.y + g.h / 2, .w = g.w, .h = 1 / v.scale }, t.line_grid, 0, g);
    shaper.emitDeviceCurve(v, e, L, p, dev, g);
}

// ------------------------------------------------------------------ plugin device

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

pub fn paramRect(grid: Rect, slot: u32) struct { name: Rect, bar: Rect } {
    const rows: u32 = @max(1, @as(u32, @intFromFloat(grid.h / row_h)));
    const col: f32 = @floatFromInt(slot / rows);
    const row: f32 = @floatFromInt(slot % rows);
    const x = grid.x + col * col_w;
    const y = grid.y + row * row_h;
    return .{ .name = .{ .x = x, .y = y, .w = 92, .h = row_h - 3 }, .bar = .{ .x = x + 96, .y = y + 2, .w = 96, .h = row_h - 6 } };
}

pub fn pageSize(grid: Rect) u32 {
    const rows: u32 = @max(1, @as(u32, @intFromFloat(grid.h / row_h)));
    const cols: u32 = @max(1, @as(u32, @intFromFloat(grid.w / col_w)));
    return rows * cols;
}

pub fn emitPlugin(v: *View, e: *draw.Emitter, L: Layout, dev: *const core.Device) void {
    const t = &v.tok;
    const P = pluginParts(L);
    const pl = &dev.plugin;
    var buf: [160]u8 = undefined;
    e.text(.sm, deviceName(dev), L.panel.x + 12, P.sandbox.y + 13, t.text_primary, L.panel);
    const info = std.fmt.bufPrint(&buf, "{s}  {s}{s}", .{ @tagName(pl.format), pl.uid.slice(), if (pl.state_path.len > 0) "  (state saved)" else "" }) catch "";
    e.text(.micro, info, L.panel.x + 20 + measure(v, .sm, deviceName(dev)), P.sandbox.y + 13, t.text_dim, L.panel);
    v.button(e, P.sandbox, "Sandbox", pl.sandbox, t.state_warn, L.panel);
    v.node(.{ .plugin_sandbox = dev.id }, P.sandbox, L.panel);
    v.button(e, P.editor, "Open editor", false, t.accent, L.panel);
    v.node(.{ .plugin_editor = dev.id }, P.editor, L.panel);
    const prov = v.plugin_params orelse {
        e.text(.sm, "Parameters appear when the plugin is loaded", P.grid.x, P.grid.y + 14, t.text_dim, L.panel);
        return;
    };
    const n = prov.count(prov.ctx, dev.id);
    const page = pageSize(P.grid);
    const rows = pageSize(.{ .h = P.grid.h, .w = col_w });
    const max_scroll: u32 = if (n > page) (n - page + rows - 1) / rows else 0; // scroll by columns
    v.param_scroll = @min(v.param_scroll, max_scroll);
    const start = v.param_scroll * rows;
    var slot: u32 = 0;
    var i = start;
    while (i < n and slot < page) : ({
        i += 1;
        slot += 1;
    }) {
        const prm = prov.get(prov.ctx, dev.id, i) orelse continue;
        const R = paramRect(P.grid, slot);
        e.text(.micro, prm.name, R.name.x, R.name.y + 11, t.text_secondary, R.name.intersect(P.grid));
        e.rect(R.bar, t.surface_inset, t.radius_sm, P.grid);
        e.rect(.{ .x = R.bar.x, .y = R.bar.y, .w = R.bar.w * std.math.clamp(prm.value, 0, 1), .h = R.bar.h }, tk.withAlpha(t.accent, 170), t.radius_sm, P.grid);
        e.text(.micro, prm.display, R.bar.x + R.bar.w + 6, R.name.y + 11, t.text_dim, P.grid);
        v.node(.{ .plugin_param = .{ .dev = dev.id, .index = i } }, R.bar, P.grid);
    }
    if (n > page) {
        const more = std.fmt.bufPrint(&buf, "{d}-{d} of {d} (scroll)", .{ start + 1, @min(n, start + page), n }) catch "";
        e.text(.micro, more, P.grid.x, P.grid.y + P.grid.h + 10, t.text_dim, L.panel);
    }
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, clicks: u8) void {
    _ = .{ L, y, clicks };
    switch (target) {
        .device_tab => |id| v.sel_device = id,
        .add_shaper => |track| v.edit(.{ .add_device = .{ .track = track, .kind = .shaper } }, 0),
        .plugin_sandbox => |id| if (p.findDevice(id)) |loc| {
            const d = p.tracks.items[loc.track].devices.items[loc.device];
            v.edit(.{ .set_plugin_sandbox = .{ .device = id, .on = !d.plugin.sandbox } }, 0);
        },
        .plugin_editor => |id| v.req(.{ .open_plugin_editor = .{ .device = id } }),
        .plugin_param => |pr| {
            const prov = v.plugin_params orelse return;
            const prm = prov.get(prov.ctx, pr.dev, pr.index) orelse return;
            const r = (v.findNode(target) orelse return).rect;
            const val = std.math.clamp((x - r.x) / r.w, 0, 1); // click sets, drag adjusts
            v.req(.{ .plugin_param = .{ .device = pr.dev, .param = prm.id, .value = val, .gesture = .begin } });
            v.drag = .{ .plugin_param = .{ .dev = pr.dev, .param = prm.id, .x0 = x, .v0 = val, .w = r.w, .last = val } };
        },
        else => {},
    }
}

// ------------------------------------------------------------------ tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    var idb: [160]u8 = undefined;
    var did_b: [96]u8 = undefined;
    const F = std.fmt.bufPrint;
    const put = View.put;
    try put(w, first, filter, .{ .id = "device_panel", .parent = "app", .role = "panel", .name = "Devices", .rect = L.panel, .visible = true });
    const stid = v.sel_track orelse return;
    const ti = p.trackIndex(stid) orelse return;
    const tr = &p.tracks.items[ti];
    const TL = titleLayout(v, L, tr);
    const sel = v.selectedDevice(p);
    for (TL.tabs[0..TL.n], tr.devices.items[0..TL.n]) |tab, *d| {
        try put(w, first, filter, .{ .id = try F(&idb, "device_panel.tab.{d}", .{d.id}), .parent = "device_panel", .role = "tab", .name = deviceName(d), .rect = tab.rect, .visible = true, .extra = try F(&b1, ",\"selected\":{},\"kind\":\"{s}\",\"enabled\":{}", .{ sel != null and sel.?.dev.id == d.id, @tagName(d.kind), !d.bypass }), .actions = "[\"click\"]" });
    }
    try put(w, first, filter, .{ .id = "device_panel.add_eq", .parent = "device_panel", .role = "button", .name = "Add EQ", .rect = TL.add_eq, .visible = true, .value = try F(&b2, "{{\"track\":\"arrangement.track.{d}\"}}", .{tr.id}), .actions = "[\"click\"]" });
    try put(w, first, filter, .{ .id = "device_panel.add_shaper", .parent = "device_panel", .role = "button", .name = "Add shaper", .rect = TL.add_shaper, .visible = true, .value = try F(&b2, "{{\"track\":\"arrangement.track.{d}\"}}", .{tr.id}), .actions = "[\"click\"]" });
    const s = sel orelse return;
    const d = s.dev;
    const did = try F(&did_b, "device_panel.device.{d}", .{d.id});
    try put(w, first, filter, .{ .id = did, .parent = "device_panel", .role = "device", .name = deviceName(d), .rect = L.panel, .visible = true, .extra = try F(&b1, ",\"enabled\":{},\"kind\":\"{s}\"", .{ !d.bypass, @tagName(d.kind) }), .value = try F(&b2, "{{\"track\":\"arrangement.track.{d}\"}}", .{tr.id}) });
    const dot = for (TL.tabs[0..TL.n]) |tab| (if (tab.dev == d.id) break tab.dot) else Rect{};
    try put(w, first, filter, .{ .id = try F(&idb, "{s}.bypass", .{did}), .parent = did, .role = "toggle", .name = "On", .rect = dot.inset(-3), .visible = true, .extra = try F(&b1, ",\"checked\":{}", .{!d.bypass}), .actions = "[\"click\"]" });
    switch (d.kind) {
        .eq => try v.writeEqTree(w, first, filter, L, d, did),
        .shaper => {
            const S = shaperParts(L);
            const sh = &d.shape;
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.target", .{did}), .parent = did, .role = "button", .name = "Target", .rect = .{ .x = S.target_x + 16, .y = S.chips_y, .w = 30, .h = 12 }, .visible = true, .value = try F(&b2, "{{\"current\":\"{s}\"}}", .{@tagName(sh.target)}), .actions = "[\"click\"]" });
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.rate", .{did}), .parent = did, .role = "button", .name = "Rate", .rect = .{ .x = S.target_x + 48, .y = S.chips_y, .w = 34, .h = 12 }, .visible = true, .value = try F(&b2, "{{\"current\":\"{s}\"}}", .{@tagName(sh.rate)}), .actions = "[\"click\",\"shift_click\"]" });
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.depth", .{did}), .parent = did, .role = "slider", .name = "Depth", .rect = S.depth, .visible = true, .value = try F(&b2, "{{\"current\":{d:.3},\"min\":0,\"max\":1}}", .{sh.depth}), .actions = "[\"drag\"]" });
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.phase", .{did}), .parent = did, .role = "slider", .name = "Phase", .rect = S.phase, .visible = true, .value = try F(&b2, "{{\"current\":{d:.3},\"min\":0,\"max\":1}}", .{sh.phase}), .actions = "[\"drag\"]" });
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.curve", .{did}), .parent = did, .role = "curve", .name = "Shape", .rect = S.graph, .visible = true, .value = try F(&b2, "{{\"points\":{d}}}", .{sh.n}), .actions = "[\"click\"]" });
            for (sh.points[0..sh.n], 0..) |pt, i| {
                const g = S.graph;
                const hr = Rect{ .x = g.x + pt.x * g.w - 4, .y = g.y + (1 - pt.y) * g.h - 4, .w = 8, .h = 8 };
                try put(w, first, filter, .{ .id = try F(&idb, "{s}.point.{d}", .{ did, i }), .parent = did, .role = "handle", .name = "Point", .rect = hr, .visible = true, .value = try F(&b2, "{{\"x\":{d:.3},\"y\":{d:.3},\"bend\":{d:.2}}}", .{ pt.x, pt.y, pt.bend }), .actions = "[\"drag\",\"double_click\"]" });
            }
        },
        .plugin => {
            const P = pluginParts(L);
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.sandbox", .{did}), .parent = did, .role = "toggle", .name = "Sandbox", .rect = P.sandbox, .visible = true, .extra = try F(&b1, ",\"checked\":{}", .{d.plugin.sandbox}), .actions = "[\"click\"]" });
            try put(w, first, filter, .{ .id = try F(&idb, "{s}.open_editor", .{did}), .parent = did, .role = "button", .name = "Open editor", .rect = P.editor, .visible = true, .value = try F(&b2, "{{\"format\":\"{s}\",\"uid\":\"{s}\"}}", .{ @tagName(d.plugin.format), d.plugin.uid.slice() }), .actions = "[\"click\"]" });
            if (v.plugin_params) |prov| {
                const n = prov.count(prov.ctx, d.id);
                const page = pageSize(P.grid);
                const rows = pageSize(.{ .h = P.grid.h, .w = col_w });
                const start = v.param_scroll * rows;
                var i: u32 = 0;
                while (i < n) : (i += 1) {
                    const prm = prov.get(prov.ctx, d.id, i) orelse continue;
                    const on_page = i >= start and i < start + page;
                    const R = paramRect(P.grid, if (on_page) i - start else 0);
                    try put(w, first, filter, .{ .id = try F(&idb, "{s}.param.{d}", .{ did, prm.id }), .parent = did, .role = "slider", .name = prm.name, .rect = R.bar, .visible = on_page, .value = try F(&b2, "{{\"current\":{d:.4},\"min\":0,\"max\":1,\"display\":\"{s}\",\"steps\":{d}}}", .{ prm.value, prm.display, prm.steps }), .actions = "[\"click\",\"drag\",\"scroll\"]" });
                }
            }
        },
    }
}
