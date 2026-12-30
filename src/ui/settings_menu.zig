//! R25 settings menus (docs/research/R25-live-preferences.md), on the D81 menu model:
//!  - Settings ▸ Audio / Record / MIDI (the top bar's gear, D106), modelled on Live's Audio,
//!    Record/Warp/Launch and Link/Tempo/MIDI preferences. Changes go to the app as
//!    `Request.settings`; the app saves them in settings.zon and reports them in `Status`.
//!  - Workspaces (the grid button right of the gear, D122): every workspace (built-in and the
//!    user's, the current one checked) at the top level, then the look (every look, the current
//!    one checked), workspace save / rename / delete / reset, and the window/area layout
//!    actions, so nothing is reachable only from a right-click or a key. It replaced the
//!    workspace tab strip and the Console toggle of the top bar.
//! The Audio panel (meters, latencies, microphone access) is audio_prefs_ui.zig.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const vw = @import("view.zig");
const cm = @import("ctx_menu.zig");
const av = @import("areas_view.zig");
const at = @import("area_tree.zig");

const View = vw.View;
const nil = cm.nil;

/// One menu action (kept small: it sits in `ctx_menu.Act`).
pub const Setting = union(enum) {
    audio_panel,
    /// Device index in `Status.audio.devices`; `default_dev` = the system default.
    in_dev: u8,
    no_input,
    out_dev: u8,
    rate: u8,
    buffer: u8,
    in_ch: u8,
    out_pair: u8,
    comp_ms: i8,
    tone: bool,
    tone_db: i8,
    tone_hz: u8,
    cpu: u8,
    count_in: u8,
    rec_quant: u8,
    warp: u8,
    ex_arm: bool,
    ex_solo: bool,
    midi_port: u8,
    /// D139 Settings ▸ Link
    link: bool,
    link_start_stop: bool,
    /// Settings ▸ Updates: one of `UpdateAct`
    update: UpdateAct,
    // Workspaces (D122)
    /// Index into `areas_view.entries`.
    ws_tab: u8,
    ws_save,
    /// Opens ⇧Space on "rename workspace " (the new name is typed there).
    ws_rename,
    ws_delete,
    ws_reset,
    ws_reset_all,
    look: u8,
    /// Layouts › Tools: show a developer panel (0 Inspector, 1 Command line, 2 System log)
    tool: u8,
    /// R27 H3: show / hide the History panel.
    history,
    /// D191: open the Layout & Look sheet.
    layout_look,
    /// How much the looks that move may move (On / Calm / Off).
    motion: @import("anim.zig").Motion,
    none,
};

pub const UpdateAct = enum(u8) { check, install, relaunch, auto_on, auto_off, live_on, live_off };

pub const default_dev: u8 = 0xff;
pub const rates = [_]f64{ 44_100, 48_000, 88_200, 96_000 };
pub const buffers = [_]u32{ 32, 64, 128, 256, 512, 1024, 2048 };
pub const comp_steps = [_]i8{ -5, -2, -1, 0, 1, 2, 5, 10 };
pub const tone_levels = [_]i8{ -36, -24, -12, -6 };
pub const tone_freqs = [_]f32{ 110, 440, 1000 };
pub const cpu_steps = [_]u8{ 0, 20, 40, 60, 80 };
pub const count_ins = [_]u8{ 0, 1, 2, 4 };
pub const warp_labels = [_][]const u8{ "Beats", "Tones", "Texture", "Re-Pitch", "Complex", "Complex Pro", "Complex Pro HQ" };

/// Every look in design/themes (Layouts ▸ Looks); a test checks the files exist.
pub const themes = [_]struct { id: []const u8, label: []const u8 }{
    .{ .id = "classic", .label = "Classic" },
    .{ .id = "classic-tuning", .label = "Classic Tuning" },
    .{ .id = "console", .label = "Console" },
    .{ .id = "studio-dark", .label = "Studio Dark" },
    .{ .id = "studio-light", .label = "Studio Light" },
    .{ .id = "terminal", .label = "Terminal" },
    .{ .id = "field", .label = "Field" },
    .{ .id = "minimal", .label = "Minimal" },
    .{ .id = "3die", .label = "3die" },
    .{ .id = "3die-amber", .label = "3die Amber" },
    .{ .id = "3die-mono", .label = "3die Mono" },
    .{ .id = "3die-paper", .label = "3die Paper" },
    .{ .id = "3die-phosphor", .label = "3die Phosphor" },
    .{ .id = "3die-specimen", .label = "3die Specimen" },
    .{ .id = "alien-studio", .label = "Alien Studio" },
    .{ .id = "alien-studio-abyss", .label = "Alien Studio Abyss" },
    .{ .id = "alien-studio-daylight", .label = "Alien Studio Daylight" },
    // D95 theme experiments (colourful, rounded); docs/tests/theme-experiments/report.md
    .{ .id = "soft-console", .label = "Soft Console" },
    .{ .id = "soft-console-light", .label = "Soft Console Light" },
    .{ .id = "arcade", .label = "Arcade" },
    .{ .id = "warm-paper", .label = "Warm Paper" },
    .{ .id = "nocturne", .label = "Nocturne" },
    // D195 near-future HUD; docs/ux/hud-look-study.md
    .{ .id = "vantage", .label = "Vantage HUD" },
    // D204 Retro OS, Hardware, Editorial Light, Atmospheric & Modern Dark looks
    .{ .id = "win311", .label = "Win 3.11" },
    .{ .id = "winxp-luna", .label = "Win XP Luna" },
    .{ .id = "macos9-platinum", .label = "Mac OS 9" },
    .{ .id = "nextstep", .label = "NeXTSTEP" },
    .{ .id = "crt-amber", .label = "CRT Amber" },
    .{ .id = "pocket-lcd", .label = "Pocket LCD" },
    .{ .id = "synthwave", .label = "Synthwave 84" },
    .{ .id = "op-tactile", .label = "OP-Tactile" },
    .{ .id = "analog-console", .label = "Analog Console" },
    .{ .id = "acid-cyber", .label = "Acid Cyber" },
    .{ .id = "swiss-grid", .label = "Swiss Grid" },
    .{ .id = "solarized-sand", .label = "Solarized Sand" },
    .{ .id = "matcha-paper", .label = "Matcha Paper" },
    .{ .id = "brutalist-mono", .label = "Brutalist Mono" },
    .{ .id = "liquid-obsidian", .label = "Liquid Obsidian" },
    .{ .id = "tokyo-night", .label = "Tokyo Night" },
    .{ .id = "catppuccin-mocha", .label = "Catppuccin Mocha" },
    .{ .id = "rose-pine", .label = "Rosé Pine" },
    .{ .id = "nordic-frost", .label = "Nordic Frost" },
    // R36 Curated OS Era, Hardware & Studio Mood looks
    .{ .id = "win95-classic", .label = "Win 95 Classic" },
    .{ .id = "osx-aqua", .label = "Mac OS X Aqua" },
    .{ .id = "vista-aero", .label = "Vista Aero Glass" },
    .{ .id = "dos-turbo", .label = "DOS Turbo Vision" },
    .{ .id = "amiga-wb", .label = "Amiga Workbench" },
    .{ .id = "beos-r5", .label = "BeOS R5" },
    .{ .id = "mpc-tactile", .label = "MPC Tactile" },
    .{ .id = "elektron-oled", .label = "Elektron OLED" },
    .{ .id = "tr-808-909", .label = "TR-808 / 909" },
    .{ .id = "eurorack-patch", .label = "Eurorack Patch" },
    .{ .id = "vapor-dreamglass", .label = "Vapor Dreamglass" },
    // R39 Structural Biology Cryo-EM (PDB 8EE9 ATG)
    .{ .id = "helix-cryo", .label = "Helix Cryo" },
};

fn fmt(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, args) catch f;
}

fn item(s: *cm.State, parent: u8, label: []const u8, x: Setting, checked: ?bool) u8 {
    return cm.add(s, parent, label, .{ .setting = x }, checked);
}

// ------------------------------------------------------------------ Settings ▸ Audio / Record / MIDI

pub fn buildSettings(v: *View, s: *cm.State) void {
    const a = &v.status.audio;
    var b: [64]u8 = undefined;
    const audio = cm.add(s, nil, "Audio", .sub, null);
    _ = item(s, audio, "Audio panel: meters, latency", .audio_panel, null);
    const in = cm.add(s, audio, "Input device", .sub, null);
    _ = item(s, in, "No input", .no_input, !a.input_on);
    _ = item(s, in, "System default", .{ .in_dev = default_dev }, a.input_on and a.in_uid.len == 0);
    for (a.devices, 0..) |d, k| if (d.in_ch > 0 and k < default_dev) {
        _ = item(s, in, fmt(&b, "{s} ({d} in)", .{ d.name, d.in_ch }), .{ .in_dev = @intCast(k) }, a.input_on and std.mem.eql(u8, a.in_uid, d.uid));
    };
    const out = cm.add(s, audio, "Output device", .sub, null);
    _ = item(s, out, "System default", .{ .out_dev = default_dev }, a.out_uid.len == 0);
    for (a.devices, 0..) |d, k| if (d.out_ch > 0 and k < default_dev) {
        _ = item(s, out, fmt(&b, "{s} ({d} out)", .{ d.name, d.out_ch }), .{ .out_dev = @intCast(k) }, std.mem.eql(u8, a.out_uid, d.uid));
    };
    const sr = cm.add(s, audio, "Sample rate", .sub, null);
    const want = if (a.pending_rate > 0) a.pending_rate else a.sample_rate;
    for (rates, 0..) |r, k| _ = item(s, sr, fmt(&b, "{d:.1} kHz", .{r / 1000}), .{ .rate = @intCast(k) }, want == r);
    const buf = cm.add(s, audio, "Buffer size", .sub, null);
    for (buffers, 0..) |n, k| {
        const ms = if (a.sample_rate > 0) @as(f64, @floatFromInt(n)) * 1000 / a.sample_rate else 0;
        _ = item(s, buf, fmt(&b, "{d} samples ({d:.1} ms)", .{ n, ms }), .{ .buffer = @intCast(k) }, a.buffer == n);
    }
    const ich = cm.add(s, audio, "Input channels", .sub, null);
    const nin = @min(a.in_channels, 16);
    if (nin == 0) _ = item(s, ich, "No input open", .none, null);
    for (0..nin) |k| _ = item(s, ich, fmt(&b, "In {d}", .{k + 1}), .{ .in_ch = @intCast(k) }, (a.in_mask >> @intCast(k)) & 1 != 0);
    const och = cm.add(s, audio, "Main output", .sub, null);
    const pairs = @max(1, @min(a.out_channels / 2, 8));
    for (0..pairs) |k| _ = item(s, och, fmt(&b, "Out {d}/{d}", .{ 2 * k + 1, 2 * k + 2 }), .{ .out_pair = @intCast(k) }, a.out_pair == k);
    const comp = cm.add(s, audio, "Driver error compensation", .sub, null);
    for (comp_steps) |ms| _ = item(s, comp, fmt(&b, "{s}{d} ms", .{ if (ms > 0) "+" else "", ms }), .{ .comp_ms = ms }, @round(a.driver_comp_ms) == @as(f32, @floatFromInt(ms)));
    const tone = cm.add(s, audio, "Test tone", .sub, null);
    _ = item(s, tone, "On", .{ .tone = !a.test_tone }, a.test_tone);
    for (tone_levels) |db| _ = item(s, tone, fmt(&b, "Level {d} dB", .{db}), .{ .tone_db = db }, @round(a.tone_db) == @as(f32, @floatFromInt(db)));
    for (tone_freqs, 0..) |hz, k| _ = item(s, tone, fmt(&b, "{d} Hz", .{hz}), .{ .tone_hz = @intCast(k) }, a.tone_hz == hz);
    const cpu = cm.add(s, audio, "CPU usage simulator", .sub, null);
    for (cpu_steps) |p| _ = item(s, cpu, if (p == 0) "Off" else fmt(&b, "{d} %", .{p}), .{ .cpu = p }, a.cpu_sim == p);

    const rp = &v.status.rec_prefs;
    const rec = cm.add(s, nil, "Record", .sub, null);
    const ci = cm.add(s, rec, "Count-in", .sub, null);
    for (count_ins) |n| _ = item(s, ci, if (n == 0) "None" else fmt(&b, "{d} bar{s}", .{ n, if (n == 1) "" else "s" }), .{ .count_in = n }, rp.count_in == n);
    const rq = cm.add(s, rec, "Record quantisation", .sub, null);
    for (T.rec_quant_labels, 0..) |l, k| _ = item(s, rq, l, .{ .rec_quant = @intCast(k) }, rp.rec_quant == k);
    const wm = cm.add(s, rec, "Default warp mode", .sub, null);
    for (warp_labels, 0..) |l, k| _ = item(s, wm, l, .{ .warp = @intCast(k) }, @intFromEnum(rp.warp_mode) == k);
    _ = item(s, rec, "Exclusive arm", .{ .ex_arm = !rp.exclusive_arm }, rp.exclusive_arm);
    _ = item(s, rec, "Exclusive solo", .{ .ex_solo = !rp.exclusive_solo }, rp.exclusive_solo);

    buildLink(v, s);

    buildUpdates(v, s);

    const midi = cm.add(s, nil, "MIDI inputs", .sub, null);
    if (v.status.midi_ports.len == 0) _ = item(s, midi, "No MIDI inputs connected", .none, null);
    for (v.status.midi_ports, 0..) |p, k| if (k < 32) {
        _ = item(s, midi, p.name, .{ .midi_port = @intCast(k) }, p.on);
    };
}

/// D139: Settings ▸ Link, Live's Link/Tempo/MIDI preferences: Link on, Start Stop Sync, and who
/// is connected. Without the Link SDK (the web build) one line says why.
pub fn buildLink(v: *View, s: *cm.State) void {
    const l = v.status.link;
    var b: [64]u8 = undefined;
    const m = cm.add(s, nil, "Link", .sub, null);
    if (!l.available) {
        _ = item(s, m, "Ableton Link needs the desktop app", .none, null);
        return;
    }
    _ = item(s, m, "Link on", .{ .link = !l.on }, l.on);
    _ = item(s, m, "Start Stop Sync", .{ .link_start_stop = !l.start_stop }, l.start_stop);
    _ = item(s, m, if (!l.on) "Link is off" else if (l.peers == 0) "No other Link apps yet" else fmt(&b, "{d} Link app{s} connected", .{ l.peers, if (l.peers == 1) "" else "s" }), .none, null);
}

/// D112: Settings ▸ Updates (menus, no popup): what this build is, what the last check found,
/// and the one action that applies (install, relaunch); the gear carries a dot meanwhile.
pub fn buildUpdates(v: *View, s: *cm.State) void {
    const u = &v.status.update;
    var b: [96]u8 = undefined;
    var c: [96]u8 = undefined;
    const label = switch (u.phase) {
        .available => fmt(&b, "Update available: {s}", .{u.found}),
        .ready => fmt(&b, "Relaunch to update to {s}", .{u.found}),
        else => "Updates",
    };
    const up = cm.add(s, nil, label, .sub, null);
    _ = item(s, up, if (u.current.len > 0) fmt(&c, "This is 3DAW {s}", .{u.current}) else "This is 3DAW (dev)", .none, null);
    switch (u.phase) {
        .off => _ = item(s, up, "Dev build: update with git pull, zig build app", .none, null),
        .idle => {},
        .checking => _ = item(s, up, "Checking…", .none, null),
        .up_to_date => _ = item(s, up, "Up to date", .none, null),
        .too_new_macos => _ = item(s, up, fmt(&b, "{s} needs a newer macOS", .{u.found}), .none, null),
        .available => _ = item(s, up, fmt(&b, "Install {s} (relaunch after)", .{u.found}), .{ .update = .install }, null),
        .installing => _ = item(s, up, fmt(&b, "Staging {s} in background…", .{u.found}), .none, null),
        .ready => _ = item(s, up, fmt(&b, "Update & resume now ({s} ready)", .{u.found}), .{ .update = .relaunch }, null),
        .failed => _ = item(s, up, u.note, .none, null),
    }
    if (u.note.len > 0 and (u.phase == .available or u.phase == .ready)) _ = item(s, up, u.note, .none, null);
    if (u.phase != .off and u.phase != .checking and u.phase != .installing) _ = item(s, up, "Check now", .{ .update = .check }, null);
    if (u.phase != .off) _ = item(s, up, "Live updates (3die.fr)", .{ .update = if (u.live) .live_off else .live_on }, u.live);
    if (u.phase != .off) _ = item(s, up, "Check automatically", .{ .update = if (u.auto) .auto_off else .auto_on }, u.auto);
}

/// The quiet badge on the gear: an update waits for a click.
pub fn updateBadge(v: *const View) bool {
    return v.status.update.phase == .available or v.status.update.phase == .ready;
}

pub fn run(v: *View, x: Setting) void {
    const a = &v.status.audio;
    const dev = struct {
        fn uid(av_: *const T.AudioView, k: u8) []const u8 {
            return if (k == default_dev or k >= av_.devices.len) "" else av_.devices[k].uid;
        }
    }.uid;
    const r: T.SettingsReq = switch (x) {
        .audio_panel => {
            v.dialog = .audio;
            return;
        },
        .none, .ws_tab, .ws_save, .ws_rename, .ws_delete, .ws_reset, .ws_reset_all, .look, .tool, .history, .layout_look, .motion => return runLayout(v, x),
        .in_dev => |k| .{ .in_device = dev(a, k) },
        .no_input => .input_off,
        .out_dev => |k| .{ .out_device = dev(a, k) },
        .rate => |k| .{ .sample_rate = rates[@min(k, rates.len - 1)] },
        .buffer => |k| .{ .buffer = buffers[@min(k, buffers.len - 1)] },
        .in_ch => |k| .{ .in_channel = .{ .ch = k, .on = (a.in_mask >> @intCast(@min(k, 31))) & 1 == 0 } },
        .out_pair => |k| .{ .out_pair = k },
        .comp_ms => |ms| .{ .driver_comp_ms = @floatFromInt(ms) },
        .tone => |on| .{ .test_tone = on },
        .tone_db => |db| .{ .tone_db = @floatFromInt(db) },
        .tone_hz => |k| .{ .tone_hz = tone_freqs[@min(k, tone_freqs.len - 1)] },
        .cpu => |p| .{ .cpu_sim = p },
        .count_in => |n| .{ .count_in = n },
        .rec_quant => |q| .{ .rec_quant = q },
        .warp => |k| .{ .warp_mode = @enumFromInt(@min(k, warp_labels.len - 1)) },
        .ex_arm => |on| .{ .exclusive_arm = on },
        .ex_solo => |on| .{ .exclusive_solo = on },
        .midi_port => |k| .{ .midi_port = .{ .index = k, .on = !(k < v.status.midi_ports.len and v.status.midi_ports[k].on) } },
        .link => |on| .{ .link = on },
        .link_start_stop => |on| .{ .link_start_stop = on },
        .update => |u| switch (u) {
            .check => .update_check,
            .install => .update_install,
            .relaunch => .update_relaunch,
            .auto_on => .{ .update_auto = true },
            .auto_off => .{ .update_auto = false },
            .live_on => .{ .update_live = true },
            .live_off => .{ .update_live = false },
        },
    };
    v.req(.{ .settings = r });
}

// ------------------------------------------------------------------ Layouts

/// The area the Window actions act on: the arrangement's, else the first area.
pub fn layoutArea(v: *const View) u16 {
    if (v.ws.arr != at.nil) return v.ws.arr;
    const t = av.tree(v);
    for (t.nodes[0..t.n_nodes], 0..) |*n, i| if (n.live and n.kind == .area) return @intCast(i);
    return 0;
}

/// The look the view shows, as an index into `themes` (null: a look not in the list).
pub fn currentLook(v: *const View) ?usize {
    for (themes, 0..) |t, k| if (std.mem.eql(u8, t.id, vw.plooks.appTok(v).look.id.slice())) return k;
    return null;
}

pub fn buildLayouts(v: *View, s: *cm.State) void {
    var b: [64]u8 = undefined;
    // D122: every workspace at the top level, one click away; the current one checked
    var eb: [64]av.Entry = undefined;
    for (av.entries(v, &eb), 0..) |e, k| if (k < 0xfe) {
        _ = item(s, nil, if (e.user) fmt(&b, "{s} (yours)", .{e.label}) else e.label, .{ .ws_tab = @intCast(k) }, e.active);
    };
    // D191: the visual sheet (thumbnails, looks, each panel), right under the workspaces
    _ = item(s, nil, "Layout & Look…  ⌘⌥⇧W", .layout_look, null);
    const cl = currentLook(v);
    const lk = cm.add(s, nil, fmt(&b, "Look: {s}", .{if (cl) |k| themes[k].label else v.tok.look.name.slice()}), .sub, null);
    const ll = @import("layout_look_ui.zig");
    const cats = [_]ll.Category{ .studio, .retro, .hardware, .light, .cyber, .atmospheric, .minimal };
    for (cats) |cat| {
        const sub = cm.add(s, lk, cat.label(), .sub, null);
        for (themes, 0..) |t, k| if (ll.categoryOf(t.id) == cat) {
            _ = item(s, sub, t.label, .{ .look = @intCast(k) }, cl != null and cl.? == k);
        };
    }
    const w = av.cur(v);
    const wm = cm.add(s, nil, "Workspace", .sub, null);
    _ = item(s, wm, "Save as a new workspace", .ws_save, null);
    _ = item(s, wm, fmt(&b, "Rename \u{201c}{s}\u{201d}…", .{w.label.slice()}), .ws_rename, null);
    if (w.user) _ = item(s, wm, fmt(&b, "Delete \u{201c}{s}\u{201d}", .{w.label.slice()}), .ws_delete, null);
    _ = item(s, wm, "Reset to its preset", .ws_reset, null);
    _ = item(s, wm, "Reset all to the default setup", .ws_reset_all, null);
    const win = cm.add(s, nil, "Window", .sub, null);
    _ = cm.add(s, win, "Split right", .{ .split = .vertical }, null);
    _ = cm.add(s, win, "Split below", .{ .split = .horizontal }, null);
    _ = cm.add(s, win, "Maximize / restore", .maximize, null);
    _ = cm.add(s, win, "Float", .float, null);
    _ = cm.add(s, win, "Open in its own window", .detach, null);
    const dn = cm.add(s, win, "Density", .sub, null);
    for (cm.densities, 0..) |d, k| _ = cm.add(s, dn, d.label, .{ .density = @intCast(k) }, null);
    // R27 H3: the project history (Live has none: closed by default, D122)
    _ = item(s, nil, "History  ⇧⌘H", .history, toolShown(v, .history));
    const tools = cm.add(s, nil, "Tools", .sub, null);
    for (tool_editors, 0..) |e, k| _ = item(s, tools, e.label(), .{ .tool = @intCast(k) }, toolShown(v, e));
    const menus = cm.add(s, nil, "Right-click menus", .sub, null);
    _ = cm.add(s, menus, "List", .{ .menu_style = .list }, s.pref == .list);
    _ = cm.add(s, menus, "Radial", .{ .menu_style = .radial }, s.pref == .radial);
    const mo = cm.add(s, nil, "Motion", .sub, null); // looks that move: Alien Studio, Vantage HUD
    for ([_]@import("anim.zig").Motion{ .on, .calm, .off }, [_][]const u8{ "On", "Calm", "Off" }) |m, n| _ = item(s, mo, n, .{ .motion = m }, v.anim.motion() == m);
    const gl = cm.add(s, nil, "Glass", .sub, null); // D187
    _ = cm.add(s, gl, "Clear glass panels", .{ .glass = true }, !v.glass_off);
    _ = cm.add(s, gl, "Solid panels", .{ .glass = false }, v.glass_off);
}

fn runLayout(v: *View, x: Setting) void {
    switch (x) {
        .motion => |m| {
            v.anim.user = m;
            av.tree(v).touch();
        },
        .ws_tab => |k| {
            var eb: [64]av.Entry = undefined;
            const es = av.entries(v, &eb);
            if (k < es.len) av.activate(v, es[k]);
        },
        .ws_save => _ = av.saveUser(v, "") catch |e| av.say(v, "Workspace: {s}", .{@errorName(e)}),
        .ws_rename => @import("palette.zig").openWith(v, av.rename_prefix),
        .ws_delete => av.deleteActive(v) catch |e| av.say(v, "Workspace: {s}", .{@errorName(e)}),
        .ws_reset => av.resetActive(v) catch |e| av.say(v, "Workspace: {s}", .{@errorName(e)}),
        .ws_reset_all => av.resetAll(v),
        .look => |k| v.req(.{ .set_look = .{ .id = themes[@min(k, themes.len - 1)].id } }),
        .tool => |k| showTool(v, tool_editors[@min(k, tool_editors.len - 1)]),
        .history => toggleHistory(v),
        .layout_look => @import("layout_look_ui.zig").open(v, null),
        else => {},
    }
}

pub const tool_editors = [_]at.Editor{ .inspector, .cmdline, .syslog };

pub fn historyShown(v: *const View) bool {
    return toolShown(v, .history);
}

/// R27 H3: show the History panel: focus it when it is on screen, else a strip under the main
/// area (a quarter of its height; a timeline reads left to right). A dockable area like any
/// other: move, float or detach it from its header.
pub fn showHistory(v: *View) void {
    var sol: at.Solution = undefined;
    av.solve(v, &sol);
    if (av.tree(v).findEditor(&sol, .history)) |i| {
        _ = av.apply(v, i, .focus) catch {};
        return;
    }
    const n = av.apply(v, layoutArea(v), .{ .split = .{ .dir = .horizontal, .frac = 0.36, .editor = .history } }) catch |err| {
        av.say(v, "History: {s}", .{@errorName(err)});
        return;
    };
    _ = av.apply(v, n, .focus) catch {};
}

/// ⇧⌘H, the workspace menu's History item: show it, or close it when it is shown.
pub fn toggleHistory(v: *View) void {
    var sol: at.Solution = undefined;
    av.solve(v, &sol);
    if (av.tree(v).findEditor(&sol, .history)) |i| {
        _ = av.apply(v, i, .close) catch {};
        return;
    }
    showHistory(v);
}

fn toolShown(v: *const View, e: at.Editor) bool {
    var sol: at.Solution = undefined;
    av.solve(v, &sol);
    return av.tree(v).findEditor(&sol, e) != null;
}

/// Show a developer panel: focus it when it is already on screen, else split it off the right
/// of the main area (about a third of the width).
pub fn showTool(v: *View, e: at.Editor) void {
    var sol: at.Solution = undefined;
    av.solve(v, &sol);
    if (av.tree(v).findEditor(&sol, e)) |i| {
        _ = av.apply(v, i, .focus) catch {};
        return;
    }
    // a tool already open: stack the new one under it (one tools column); else split the main
    // area and put the tools column on the right (about a third of the width)
    var other: ?u16 = null;
    for (tool_editors) |te| if (te != e) if (av.tree(v).findEditor(&sol, te)) |i| {
        other = i;
    };
    const n = (if (other) |o|
        av.apply(v, o, .{ .split = .{ .dir = .horizontal, .frac = 0.56, .editor = e } })
    else
        av.apply(v, layoutArea(v), .{ .split = .{ .dir = .vertical, .frac = 0.64, .editor = e } })) catch |err| {
        av.say(v, "{s}: {s}", .{ e.label(), @errorName(err) });
        return;
    };
    _ = av.apply(v, n, .focus) catch {};
}

test "every look in the Layouts menu is a theme file" {
    const io = std.testing.io;
    var b: [128]u8 = undefined;
    for (themes) |t| {
        const p = try std.fmt.bufPrint(&b, "design/themes/{s}.json", .{t.id});
        const st = std.Io.Dir.cwd().statFile(io, p, .{}) catch |e| {
            std.debug.print("missing theme {s}\n", .{p});
            return e;
        };
        try std.testing.expect(st.size > 0);
    }
}
