//! The three src/ui screens rebuilt with Clay (transport bar, EQ device panel, ⌘K overlay), a
//! D53 ZON panel, and a synthetic N-element tree. Ids/roles mirror src/ui's MCP tree (R8).
const std = @import("std");
const ui = @import("ui");
const clay = @import("clay.zig");
const kit_mod = @import("kit.zig");
const zon = @import("zon_panel.zig");
const c = clay.c;
const tk = ui.tokens;
const Kit = kit_mod.Kit;
const grow = clay.grow;
const fit = clay.fit;
const fixed = clay.fixed;

pub const Item = struct { section: []const u8, title: []const u8, detail: []const u8 = "", licence: ?[]const u8 = null, licence_color: tk.Rgba = 0, dur: ?[]const u8 = null };

pub const State = struct {
    playing: bool = true,
    recording: bool = false,
    loop: bool = true,
    bpm: f64 = 120,
    bar: u32 = 12,
    beat: u32 = 3,
    six: u32 = 1,
    master: [2]f32 = .{ 0.7, 0.55 },
    view_mode: []const u8 = "Rainbow",
    status: []const u8 = "Imported Set.als: 12 tracks, 3 devices skipped",
    bands: [8]kit_mod.Custom.Band = undefined,
    sel_band: ?u8 = 2,
    track: []const u8 = "001 Kick",
    palette_open: bool = false,
    pal_text: []const u8 = "ki",
    scope: usize = 0,
    chips_visible: bool = true,
    items: []const Item = &.{},
    pal_sel: usize = 0,
    pal_scroll: f32 = 0,
};

pub const scope_labels = [_][]const u8{ "All", "Actions", "Devices & Plugins", "Tracks", "Samples", "Online sounds" };
pub const scope_ids = [_][]const u8{ "all", "actions", "devices", "tracks", "samples", "online" };

pub fn defaultBands(t: *const tk.Tokens) [8]kit_mod.Custom.Band {
    var b: [8]kit_mod.Custom.Band = undefined;
    const f = [_]f32{ 40, 100, 350, 600, 1500, 4000, 8000, 15000 };
    for (&b, 0..) |*x, i| x.* = .{ .on = i == 0 or i == 2 or i == 5, .freq = f[i], .gain = if (i == 2) -4 else if (i == 5) 5 else 0, .q = if (i == 2) 1.4 else 0.8, .color = t.clip_colors[(i * 2 + 1) % 16] };
    return b;
}

fn button(k: *Kit, id: []const u8, role: []const u8, label: []const u8, w: f32, on: bool, on_col: tk.Rgba) void {
    const t = &k.tok;
    k.open(.{ .id = id, .role = role, .name = label, .w = fixed(w), .h = fixed(24), .ax = c.CLAY_ALIGN_X_CENTER, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = if (on) on_col else t.surface_hover, .radius = t.radius_sm });
    k.text(label, .micro, if (on) tk.rgba(0, 0, 0, 255) else t.text_secondary);
    k.close();
}

pub fn transport(k: *Kit, st: *const State) void {
    const t = &k.tok;
    k.open(.{ .w = grow(), .h = fixed(40), .vertical = true });
    k.open(.{ .id = "transport", .role = "toolbar", .name = "Transport", .w = grow(), .h = fixed(39), .pad = .{ .left = 84, .right = 16 }, .gap = 4, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = t.surface_panel });
    k.leaf(.{ .id = "transport.play", .role = "toggle", .name = "Play", .w = fixed(30), .h = fixed(24), .custom = k.custom(.{ .play = st.playing }) });
    k.leaf(.{ .id = "transport.stop", .role = "button", .name = "Stop", .w = fixed(30), .h = fixed(24), .custom = k.custom(.stop) });
    k.leaf(.{ .id = "transport.record", .role = "toggle", .name = "Record", .w = fixed(30), .h = fixed(24), .custom = k.custom(.{ .record = st.recording }) });
    k.leaf(.{ .w = fixed(6) });
    button(k, "transport.loop", "toggle", "LOOP", 44, st.loop, t.accent);
    k.leaf(.{ .w = fixed(8) });
    k.open(.{ .id = "transport.position", .role = "textfield", .name = "Position", .w = fixed(104), .h = fixed(24), .pad = .{ .left = 10 }, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = t.surface_inset, .radius = t.radius_sm });
    k.text(k.fmt("{d:>4}. {d}. {d}", .{ st.bar, st.beat, st.six }), .sm, t.text_primary);
    k.close();
    k.open(.{ .id = "transport.tempo", .role = "slider", .name = "Tempo", .w = fixed(96), .h = fixed(24), .pad = .{ .left = 10 }, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = t.surface_inset, .radius = t.radius_sm });
    k.text(k.fmt("{d:.2} BPM", .{st.bpm}), .sm, t.text_primary);
    k.close();
    k.open(.{ .pad = .{ .left = 12 } });
    k.text(k.fmt("View: {s} (V)", .{st.view_mode}), .xs_medium, t.text_secondary);
    k.close();
    k.open(.{ .id = "transport.status", .role = "status", .name = "Status", .w = grow(), .pad = .{ .left = 16 }, .gap = 6, .ay = c.CLAY_ALIGN_Y_CENTER });
    k.leaf(.{ .w = fixed(6), .h = fixed(6), .bg = t.state_warn, .radius = 3 });
    k.text(st.status, .xs_medium, t.state_warn);
    k.close();
    button(k, "transport.share", "button", "Share", 56, false, t.accent);
    button(k, "transport.join", "button", "Join", 56, false, t.accent);
    k.leaf(.{ .w = fixed(12) });
    k.leaf(.{ .id = "transport.meter", .role = "meter", .name = "Master", .w = fixed(180), .h = fixed(14), .custom = k.custom(.{ .meter = st.master }) });
    k.close();
    k.leaf(.{ .w = grow(), .h = fixed(1), .bg = t.line_divider });
    k.close();
}

pub fn devicePanel(k: *Kit, st: *const State) void {
    const t = &k.tok;
    k.open(.{ .id = "device_panel", .role = "panel", .name = "Devices", .w = grow(), .h = fixed(t.device_h + 22), .vertical = true, .bg = t.surface_panel });
    // title: tabs + add buttons + track name
    k.open(.{ .w = grow(), .h = fixed(22), .pad = .{ .left = 8, .right = 12 }, .gap = 4, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = t.area_header });
    k.open(.{ .id = "device_panel.tab.1", .role = "tab", .name = "EQ", .h = fixed(16), .pad = .{ .left = 6, .right = 10 }, .gap = 6, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = t.surface_hover, .radius = t.radius_sm });
    k.leaf(.{ .id = "device_panel.device.1.bypass", .role = "toggle", .name = "On", .w = fixed(8), .h = fixed(8), .bg = t.accent, .radius = 4 });
    k.text("EQ", .xs_medium, t.text_primary);
    k.close();
    k.leaf(.{ .w = fixed(6) });
    button(k, "device_panel.add_eq", "button", "+ EQ", 38, false, t.accent);
    button(k, "device_panel.add_shaper", "button", "+ Shaper", 58, false, t.accent);
    k.leaf(.{ .w = grow() });
    k.text(st.track, .sm, t.text_dim);
    k.close();
    // body: response graph (custom) + band chips list
    k.open(.{ .w = grow(), .h = grow(), .pad = .{ .left = 44, .right = 8, .top = 10, .bottom = 20 }, .gap = 20 });
    k.leaf(.{ .id = "device_panel.device.1.curve", .role = "curve", .name = "Response", .w = grow(), .h = grow(), .custom = k.custom(.{ .eq_curve = .{ .bands = st.bands, .sel = st.sel_band } }) });
    k.open(.{ .w = fixed(300), .h = grow(), .vertical = true, .gap = 2 });
    for (st.bands, 0..) |b, i| {
        k.open(.{ .w = grow(), .h = fixed(17), .gap = 8, .ay = c.CLAY_ALIGN_Y_CENTER });
        k.open(.{ .id = k.fmt("device_panel.device.1.band.{d}.toggle", .{i}), .role = "toggle", .name = k.fmt("Band {d} on", .{i + 1}), .w = fixed(18), .h = fixed(17), .ax = c.CLAY_ALIGN_X_CENTER, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = if (b.on) b.color else t.surface_hover, .radius = t.radius_sm });
        k.text(k.fmt("{d}", .{i + 1}), .micro, if (b.on) tk.rgba(0, 0, 0, 255) else t.text_secondary);
        k.close();
        const sel = st.sel_band != null and st.sel_band.? == i;
        k.text(if (b.on) k.fmt("bell  {d:>7.0} Hz  {d:>5.1} dB  Q {d:.2}", .{ b.freq, b.gain, b.q }) else "off", .micro, if (sel) t.text_primary else if (b.on) t.text_secondary else t.text_dim);
        k.close();
    }
    k.close();
    k.close();
    k.close();
}

pub fn palette(k: *Kit, st: *const State) void {
    if (!st.palette_open) return;
    const t = &k.tok;
    const glass = tk.withAlpha(t.overlay_glass, @intCast(@max(t.overlay_glass >> 24, 245)));
    k.open(.{ .id = "palette", .role = "dialog", .name = "Command palette", .floating = .{ .offset = .{ 0, 64 } }, .w = fixed(t.palette_w), .vertical = true, .pad = clay.pad(8), .gap = 6, .bg = glass, .radius = t.overlay_radius, .border = .{ .color = t.overlay_border } });
    k.open(.{ .id = "palette.field", .role = "textfield", .name = "Search", .w = grow(), .h = fixed(26), .pad = .{ .left = 6, .right = 6 }, .gap = 8, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = tk.withAlpha(t.surface_inset, 200), .radius = t.radius_md });
    if (st.scope != 0) {
        k.open(.{ .h = fixed(18), .pad = .{ .left = 7, .right = 7 }, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = t.accent, .radius = t.radius_sm });
        k.text(scope_labels[st.scope], .xs_medium, tk.rgba(0, 0, 0, 255));
        k.close();
    }
    if (st.pal_text.len == 0) k.text("Search actions, devices, tracks, clips, samples...", .sm, t.text_dim) else k.text(st.pal_text, .sm, t.text_primary);
    k.leaf(.{ .w = fixed(1.5), .h = fixed(14), .bg = t.accent }); // caret (static, D36)
    k.close();
    if (st.chips_visible) {
        k.open(.{ .gap = 6 });
        for (scope_labels, scope_ids, 0..) |lab, sid, i| {
            const on = st.scope == i;
            k.open(.{ .id = k.fmt("palette.chip.{s}", .{sid}), .role = "tab", .name = lab, .h = fixed(20), .pad = .{ .left = 9, .right = 9 }, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = if (on) t.accent else tk.withAlpha(t.surface_hover, 220), .radius = 10 });
            k.text(lab, .xs_medium, if (on) tk.rgba(0, 0, 0, 255) else t.text_secondary);
            k.close();
        }
        k.close();
    }
    // results: scroll container (offset is ours: instant, no momentum, D36)
    k.open(.{ .id = "palette.list", .role = "list", .name = "Results", .w = grow(), .h = clay.fitMax(12 * t.palette_row), .vertical = true, .clip_v = true, .child_offset = .{ 0, -st.pal_scroll } });
    var prev: []const u8 = "";
    for (st.items, 0..) |it, i| {
        const header = if (i == 0 and st.scope == 0) "TOP HIT" else if (i == 1 and st.scope == 0) it.section else if (!std.mem.eql(u8, prev, it.section)) it.section else "";
        if (header.len > 0) {
            k.open(.{ .h = fixed(18), .pad = .{ .left = 10 }, .ay = c.CLAY_ALIGN_Y_CENTER });
            k.text(header, .micro, t.text_dim);
            k.close();
        }
        prev = it.section;
        const sel = i == st.pal_sel;
        k.open(.{ .id = k.fmt("palette.item.{d}", .{i}), .role = "listitem", .name = it.title, .w = grow(), .h = fixed(t.palette_row), .pad = .{ .left = 10, .right = 8 }, .gap = 12, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = if (sel) tk.withAlpha(t.accent, 60) else null, .radius = t.radius_md });
        k.text(it.title, .sm, t.text_primary);
        if (it.detail.len > 0) k.text(it.detail, .micro, t.text_secondary);
        k.leaf(.{ .w = grow() });
        if (it.licence) |lic| {
            k.open(.{ .h = fixed(14), .pad = .{ .left = 5, .right = 5 }, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = it.licence_color, .radius = 3 });
            k.text(lic, .micro, tk.rgba(0, 0, 0, 255));
            k.close();
        }
        if (it.dur) |d| k.text(d, .micro, t.text_secondary);
        k.close();
    }
    k.close();
    k.close();
}

pub fn mainScreen(k: *Kit, st: *const State) void {
    const t = &k.tok;
    k.open(.{ .id = "app", .role = "window", .name = "3DAW (Clay spike)", .w = grow(), .h = grow(), .vertical = true, .bg = t.bg_app });
    transport(k, st);
    k.open(.{ .id = "arrangement", .role = "panel", .name = "Arrangement", .w = grow(), .h = grow(), .ax = c.CLAY_ALIGN_X_CENTER, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = t.surface_inset });
    k.text("Arrangement stays hand-laid-out (src/ui): not part of R12", .sm, t.text_dim);
    k.close();
    k.leaf(.{ .w = grow(), .h = fixed(1), .bg = t.line_divider });
    devicePanel(k, st);
    palette(k, st);
    k.close();
}

/// D53 ZON panel → Clay. Sections flow left→right when there is room, else stack (reflow).
pub fn zonScreen(k: *Kit, p: *const zon.Panel, w: f32) void {
    const t = &k.tok;
    k.open(.{ .id = "panel", .role = "panel", .name = p.plugin, .w = grow(), .h = grow(), .vertical = true, .bg = t.surface_panel });
    k.open(.{ .w = grow(), .h = fixed(22), .pad = .{ .left = 10 }, .ay = c.CLAY_ALIGN_Y_CENTER, .bg = t.area_header });
    k.text(k.fmt("{s}  (ZON panel v{d}, {d:.0}x{d:.0} pt nominal)", .{ p.plugin, p.version, p.size[0], p.size[1] }), .xs_medium, t.text_secondary);
    k.close();
    const wide = w >= 560;
    k.open(.{ .w = grow(), .h = grow(), .pad = clay.pad(10), .gap = 10, .vertical = !wide });
    for (p.sections, 0..) |sec, si| {
        k.open(.{ .id = k.fmt("panel.section.{d}", .{si}), .role = "group", .name = sec.title, .w = grow(), .h = grow(), .vertical = true, .pad = clay.pad(10), .gap = 8, .bg = t.surface_raised, .radius = t.radius_md });
        k.text(sec.title, .xs_medium, t.text_primary);
        k.open(.{ .w = grow(), .h = grow(), .gap = 12 });
        for (sec.widgets, 0..) |wd, wi| {
            const wid = k.fmt("panel.section.{d}.widget.{d}", .{ si, wi });
            switch (wd) {
                .knob => |kn| {
                    k.open(.{ .id = wid, .role = "knob", .name = kn.label, .vertical = true, .gap = 4, .ax = c.CLAY_ALIGN_X_CENTER });
                    k.leaf(.{ .w = fixed(44), .h = fixed(44), .custom = k.custom(.{ .knob = .{ .value = @as(f32, @floatFromInt(kn.param % 100)) / 100 } }) });
                    k.text(kn.label, .micro, t.text_secondary);
                    k.close();
                },
                .xy => k.leaf(.{ .id = wid, .role = "xy_pad", .name = "XY", .w = grow(), .h = grow(), .custom = k.custom(.{ .xy = .{ .x = 0.3, .y = 0.7 } }) }),
                .curve => k.leaf(.{ .id = wid, .role = "curve", .name = "Envelope", .w = grow(), .h = grow(), .custom = k.custom(.{ .adsr = .{ 0.15, 0.3, 0.6, 0.5 } }) }),
            }
        }
        k.close();
        k.close();
    }
    k.close();
    k.close();
}

/// Synthetic tree: `rows × cols` cells (every 4th with text) in a clipped column.
pub var synthetic_explicit_ids = true;

pub fn synthetic(k: *Kit, rows: usize, cols: usize) usize {
    const ex = synthetic_explicit_ids;
    const t = &k.tok;
    var n: usize = 1;
    k.open(.{ .w = grow(), .h = grow(), .vertical = true, .gap = 1, .clip_v = true, .bg = t.bg_app });
    for (0..rows) |r| {
        k.open(.{ .w = grow(), .h = fixed(14), .gap = 1, .raw_id = if (ex) c.Clay__HashString(clay.str("syn.row"), @intCast(r), 0) else null });
        n += 1;
        for (0..cols) |ci| {
            const bg = if ((r + ci) % 2 == 0) t.surface_raised else t.surface_panel;
            const cid: ?c.Clay_ElementId = if (ex) c.Clay__HashString(clay.str("syn.cell"), @intCast(r * cols + ci), 0) else null;
            if (ci % 4 == 0) {
                k.open(.{ .w = grow(), .h = grow(), .bg = bg, .pad = .{ .left = 2 }, .raw_id = cid });
                k.text("c123", .micro, t.text_secondary);
                k.close();
                n += 2;
            } else {
                k.leaf(.{ .w = grow(), .h = grow(), .bg = bg, .raw_id = cid });
                n += 1;
            }
        }
        k.close();
    }
    k.close();
    return n;
}
