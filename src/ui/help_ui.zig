//! "?" help overlay (glyphs limited to text.zig `symbols`: ⌘⇧⌥⌃ and arrows; no ⌫ ⏎ ▶) (docs/guide): the keyboard shortcuts and gestures for the panel under the
//! pointer, the keys every panel shares, and the keys the active workspace preset binds.
//!
//! Open / close: ⌘? (⌘⇧/; Ctrl+? in a browser on Windows/Linux), also ⌘/ for keyboards where "?"
//! sits elsewhere; the web bar's "?" button sends the same chord. Plain "?" is left alone: the
//! Arrange + Session preset binds it to Live's Info view. Esc, the chord again, or a click
//! closes it; any other key closes it and then does its normal job (non-modal, D26).
//!
//! The panel comes from the pointer (the same panel detection as the D81 context menus), so
//! hovering the piano roll and pressing ⌘? shows the piano-roll keys.
//!
//! Workspace keys are listed only when they do something here (`works`): preset rows that
//! fall through in `areas_view.runBinding` are left out, so the overlay never promises a key
//! that is dead.
//!
//! Motion (R9, D36, A10): the overlay fades in over `motion.duration.fast` from
//! design/tokens.json. That token is 0 today (D36: everyday UI is instant), so it appears in
//! one frame; a later decision can raise it without code changes. Reduce motion (macOS or the
//! in-app setting), headless views and screenshots are always instant. Closing is instant.
const std = @import("std");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const fglass = @import("float_glass.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const wsp = @import("workspace.zig");
const ctx_menu = @import("ctx_menu.zig");

const View = vw.View;
const Rect = draw.Rect;
const Panel = ctx_menu.Panel;

pub const State = struct {
    open: bool = false,
    panel: Panel = .arrangement,
    /// Host time when it opened (0 = headless / no clock): the fade starts here.
    opened_ns: u64 = 0,
};

pub const Row = struct { keys: []const u8, what: []const u8 };

// ------------------------------------------------------------------ content

/// Keys that work in every panel (src/ui/view.zig keyDown, palette, areas_view).
const global_rows = [_]Row{
    .{ .keys = "Space", .what = "Play / stop" },
    .{ .keys = "Shift+Space  ⌘K", .what = "Command palette: every action, device, track" },
    .{ .keys = "Right-click", .what = "Panel menu (on an empty part), with Customize" },
    .{ .keys = "⌘Z  ⇧⌘Z", .what = "Undo / redo" },
    .{ .keys = "⌘T", .what = "New audio track" },
    .{ .keys = "⌘L", .what = "Loop on / off" },
    .{ .keys = "Home  Return", .what = "Go to the start" },
    .{ .keys = "Delete", .what = "Delete the selected clip (⌘Delete: track)" },
    .{ .keys = "Double-click a value", .what = "Back to its initial value" },
    .{ .keys = "⌘C  ⌘V over a value", .what = "Copy it / paste a number (units convert)" },
    .{ .keys = "Return, 1–9 over a value", .what = "Type it" },
    .{ .keys = "Esc", .what = "Clear the selection" },
    .{ .keys = "V", .what = "Cycle waveform view (⇧V clip, ⌥V track)" },
    .{ .keys = "⌘⌥←  ⌘⌥→", .what = "Previous / next workspace" },
    .{ .keys = "Corner drag", .what = "Split or join areas" },
    .{ .keys = "⌘ + wheel", .what = "Zoom the area under the pointer" },
    .{ .keys = "⌘?", .what = "This help" },
};

/// Tab and Shift+Tab: only when the workspace does not bind them (Arrange + Session does).
const tab_rows = [_]struct { key: T.Key, mods: T.Mods, row: Row }{
    .{ .key = .tab, .mods = .{}, .row = .{ .keys = "Tab", .what = "Next control (Return presses or types, ↑ ↓ change a value)" } },
    .{ .key = .tab, .mods = .{ .shift = true }, .row = .{ .keys = "⇧Tab", .what = "Hide / show the bottom area" } },
};

fn panelRows(p: Panel) []const Row {
    return switch (p) {
        .arrangement, .overview => &.{
            .{ .keys = "Drag lanes / clip body", .what = "Select time (⇧ extends); title bar moves a clip" },
            .{ .keys = "⌘E  ⌘J  ⇧⌘J", .what = "Split / consolidate MIDI / crop" },
            .{ .keys = "⌘D  ⌘C  ⌘X  ⌘V", .what = "Duplicate / copy / cut / paste" },
            .{ .keys = "⌘I  ⇧⌘⌫  ⇧⌘D", .what = "Insert silence / delete time / duplicate time" },
            .{ .keys = "←  →", .what = "Nudge by the grid" },
            .{ .keys = "⌘1 ⌘2 ⌘3 ⌘4 ⌘5", .what = "Grid narrower / wider / triplet / snap / fixed" },
            .{ .keys = "⌘L  ⌥⌘F", .what = "Loop the selection / fades" },
            .{ .keys = "S  C  0  U  ⌘R  A", .what = "Solo / arm / activator / fold / rename (or double-click the name) / automation" },
            .{ .keys = "⇧⌘R", .what = "Render dialog (Export Audio) on the current selection" },
            .{ .keys = "F1–F8", .what = "Activator of track 1–8" },
            .{ .keys = "⌘R", .what = "Rename the selected track or clip" },
            .{ .keys = "=  -", .what = "Zoom in / out" },
            .{ .keys = "Z", .what = "Zoom to the selection" },
            .{ .keys = "Drop files", .what = "Audio, MIDI, .als or .aaf, where you drop" },
            .{ .keys = "⇧⌘L", .what = "Shaper lane for the selection" },
            .{ .keys = "P", .what = "Open tool row: walk its curve bar (arrows, Enter, Esc)" },
            .{ .keys = "1 … 6", .what = "Open tool row: line, bend, S, steps, hold or smooth between selected points" },
            .{ .keys = "F  R  S", .what = "Open tool row: flip, reverse, simplify the selected points" },
            .{ .keys = "⌥↑  ⌥↓", .what = "Selected audio: its handle up or down (volume, pitch, time …)" },
            .{ .keys = "⌥P", .what = "Tool row for a parameter of the track: last touched first" },
            .{ .keys = "⌥⌘-click a control", .what = "Tool row for it" },
            .{ .keys = "⌥O", .what = "Clips as they sound after the tools / the original audio" },
            .{ .keys = "O  ⇧O", .what = "Open tool row over the audio / hide or show all tool rows" },
            .{ .keys = "⌘E  ⌘D  0  [  ]", .what = "In a tool row: split, copy, on or off, loop length" },
            .{ .keys = "⌘-click a control", .what = "Add an automation lane for it" },
            .{ .keys = "Click / drag", .what = "Automation: add / move a point" },
            .{ .keys = "⌥-drag", .what = "Automation: bend a segment" },
            .{ .keys = "S  B", .what = "Automation: segment shape / pencil" },
            .{ .keys = "⌘C  ⌘V", .what = "Automation: copy / paste at the playhead" },
            .{ .keys = "Drag a take lane", .what = "Comp that part (⌥-drag moves the clip)" },
        },
        .headers => &.{
            .{ .keys = "A", .what = "Button: open the track's automation" },
            .{ .keys = "T", .what = "Button: show take lanes" },
            .{ .keys = "⌘G  ⇧⌘G", .what = "Group / ungroup tracks" },
            .{ .keys = "⌘Delete", .what = "Delete the selected track" },
            .{ .keys = "Right-click", .what = "Add audio / MIDI track, return" },
        },
        .piano => &.{
            .{ .keys = "⌘A", .what = "Select all notes" },
            .{ .keys = "⌘C  ⌘V  ⌘D", .what = "Copy / paste / duplicate notes" },
            .{ .keys = "⌘U", .what = "Quantise" },
            .{ .keys = "⌘J", .what = "Legato" },
            .{ .keys = "↑  ↓", .what = "Move a semitone (⇧: an octave)" },
            .{ .keys = "←  →", .what = "Move by one grid step" },
            .{ .keys = "Delete", .what = "Delete notes" },
            .{ .keys = "Esc", .what = "Deselect" },
            .{ .keys = "=  -  Z", .what = "Zoom in / out / to the selection" },
        },
        .session => &.{
            .{ .keys = "Slot play button", .what = "Launch the clip on the next line" },
            .{ .keys = "Empty slot stop button", .what = "Stop the track" },
            .{ .keys = "Slot record button", .what = "Record into the slot" },
            .{ .keys = "Return", .what = "Launch the selected slot or scene" },
            .{ .keys = "Delete", .what = "Delete the selected clip" },
            .{ .keys = "⌘D", .what = "Duplicate the scene" },
            .{ .keys = "⌥-drag", .what = "Copy a clip" },
            .{ .keys = "Double-click", .what = "New MIDI clip / open it in the piano roll" },
            .{ .keys = "Capture", .what = "Write what you launched into the arrangement" },
        },
        .devices, .tool => &.{
            .{ .keys = "Shift+Space", .what = "Type a device name to add it" },
            .{ .keys = "Right-click", .what = "Add EQ / shaper, find a device" },
            .{ .keys = "Drag from the browser", .what = "Add a device to that track" },
            .{ .keys = "⌘-click a control", .what = "Add an automation lane for it" },
            .{ .keys = "Open editor", .what = "Plugin window (docked or floating)" },
        },
        .mixer => &.{
            .{ .keys = "⌘G  ⇧⌘G", .what = "Group / ungroup tracks" },
            .{ .keys = "Right-click", .what = "Add audio / MIDI track, return" },
            .{ .keys = "⌘-click a control", .what = "Add an automation lane for it" },
        },
        .browser => &.{
            .{ .keys = "Click", .what = "Select" },
            .{ .keys = "Double-click", .what = "Load onto the selected track" },
            .{ .keys = "Drag", .what = "Drop onto a track or the arrangement" },
            .{ .keys = "Right-click", .what = "Collapse / expand all" },
        },
        .control_bar => &.{
            .{ .keys = "AUTO", .what = "Record automation while playing" },
            .{ .keys = "Collab button", .what = "Share this project or join one" },
            .{ .keys = "Gear button", .what = "Settings: audio, record, MIDI …" },
            .{ .keys = "Grid button", .what = "Workspaces and looks (D122)" },
            .{ .keys = "Shift+Space", .what = "Type Workspace: or Look: + a name" },
        },
        else => &.{
            .{ .keys = "Editor chip", .what = "Pick what this area shows" },
            .{ .keys = "Right-click", .what = "Customize this panel" },
        },
    };
}

/// Readable names for workspace actions (fallback: the action id).
fn actionLabel(a: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "view.main.swap", "Swap the main view (Session / Arrangement)" },
        .{ "view.detail.swap", "Swap the detail view (Clip / Device)" },
        .{ "view.detail.swap.alt", "Swap the detail view" },
        .{ "view.browser", "Show / hide the browser" },
        .{ "view.overview", "Show / hide the overview" },
        .{ "view.io", "Show / hide mixer in/out" },
        .{ "view.sends", "Show / hide sends" },
        .{ "view.returns", "Show / hide returns" },
        .{ "view.mixer", "Show / hide the mixer" },
        .{ "view.clip", "Show the clip view" },
        .{ "view.device", "Show the device view" },
        .{ "view.groove_pool", "Show / hide the groove pool" },
        .{ "view.learn", "Show / hide help view" },
        .{ "view.info", "Show / hide the info view" },
        .{ "view.take_lanes", "Show / hide take lanes" },
        .{ "view.filter", "Show / hide browser filters" },
        .{ "transport.continue", "Continue playing" },
        .{ "area.maximize", "Maximise / restore the area" },
        .{ "focus.control_bar", "Focus the control bar" },
        .{ "focus.session", "Focus the Session view" },
        .{ "focus.arrangement", "Focus the Arrangement" },
        .{ "focus.clip", "Focus the clip view" },
        .{ "focus.device", "Focus the devices" },
        .{ "focus.browser", "Focus the browser" },
        .{ "focus.groove_pool", "Focus the groove pool" },
        .{ "focus.learn", "Focus the help view" },
        .{ "focus.clip_panel", "Focus the clip panel" },
        .{ "focus.arrangement_mixer", "Focus the mixer" },
        .{ "edit.shuffle", "Edit mode: Shuffle" },
        .{ "edit.slip", "Edit mode: Slip" },
        .{ "edit.grid", "Edit mode: Grid" },
        .{ "edit.spot", "Edit mode: Spot" },
    };
    for (names) |n| if (std.mem.eql(u8, n[0], a)) return n[1];
    if (std.mem.startsWith(u8, a, "config.store.")) return "Store window configuration";
    if (std.mem.startsWith(u8, a, "config.recall.")) return "Recall window configuration";
    return a;
}

/// Whether a workspace binding does something (mirrors areas_view.runBinding).
pub fn works(v: *const View, b: wsp.Binding) bool {
    const a = b.action.slice();
    if (std.mem.eql(u8, a, "palette.open")) return false; // listed in the global rows
    const has_target = av.tree(v).find(b.target.slice()) != null;
    return switch (b.kind) {
        .show_hide, .swap, .focus => has_target,
        .mode => std.mem.eql(u8, a, "area.maximize") or std.mem.eql(u8, a, "transport.continue") or
            (std.mem.startsWith(u8, a, "edit.") and !std.mem.eql(u8, a, "edit.")) or std.mem.startsWith(u8, a, "config."),
        .stack => false,
    };
}

fn wsBinds(v: *const View, key: T.Key, mods: T.Mods) bool {
    for (av.cur(v).keys) |b| if (b.key == key and wsp.modsEql(b.mods, mods) and works(v, b)) return true;
    return false;
}

/// "⌥⌘B", "⇧Tab", "F5" …: a chord as macOS writes it.
pub fn chordText(buf: []u8, key: T.Key, mods: T.Mods) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    if (mods.ctrl) w.writeAll("⌃") catch {};
    if (mods.alt) w.writeAll("⌥") catch {};
    if (mods.shift and key != .slash) w.writeAll("⇧") catch {};
    if (mods.cmd) w.writeAll("⌘") catch {};
    const name: []const u8 = switch (key) {
        .space => "Space",
        .tab => "Tab",
        .enter => "Return",
        .escape => "Esc",
        .delete, .backspace => "Delete",
        .left => "←",
        .right => "→",
        .up => "↑",
        .down => "↓",
        .equal => "=",
        .minus => "-",
        .home => "Home",
        .slash => if (mods.shift) "?" else "/",
        .digit0 => "0",
        .digit1 => "1",
        .digit2 => "2",
        .digit3 => "3",
        .digit4 => "4",
        .digit5 => "5",
        .digit6 => "6",
        .digit7 => "7",
        .digit8 => "8",
        .digit9 => "9",
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .page_up => "PgUp",
        .page_down => "PgDn",
        .f12 => "F12",
        .other => "?",
        else => "",
    };
    if (name.len > 0) {
        w.writeAll(name) catch {};
    } else {
        const tag = @tagName(key); // letters: "b" → "B"
        if (tag.len == 1) w.writeByte(std.ascii.toUpper(tag[0])) catch {} else w.writeAll(tag) catch {};
    }
    return w.buffered();
}

/// One entry of the overlay: a section title or a row.
pub const Entry = struct {
    title: ?[]const u8 = null,
    keys: []const u8 = "",
    what: []const u8 = "",
};

pub const max_entries = 96;

/// The overlay's content for `panel`, in order. `chord_buf` holds the workspace chords.
pub fn build(v: *const View, panel: Panel, out: *[max_entries]Entry, chord_buf: *[max_entries][24]u8) usize {
    var n: usize = 0;
    const add = struct {
        fn f(o: *[max_entries]Entry, k: *usize, e: Entry) void {
            if (k.* < max_entries) {
                o[k.*] = e;
                k.* += 1;
            }
        }
    }.f;
    add(out, &n, .{ .title = panel.label() });
    for (panelRows(panel)) |r| add(out, &n, .{ .keys = r.keys, .what = r.what });
    add(out, &n, .{ .title = "Everywhere" });
    for (global_rows) |r| add(out, &n, .{ .keys = r.keys, .what = r.what });
    for (tab_rows) |tr| if (!wsBinds(v, tr.key, tr.mods)) add(out, &n, .{ .keys = tr.row.keys, .what = tr.row.what });
    const w = av.cur(v);
    var first = true;
    var ci: usize = 0;
    for (w.keys) |b| {
        if (!works(v, b) or ci >= chord_buf.len) continue;
        if (first) {
            add(out, &n, .{ .title = w.label.slice() });
            first = false;
        }
        const ct = chordText(&chord_buf[ci], b.key, b.mods);
        ci += 1;
        add(out, &n, .{ .keys = ct, .what = actionLabel(b.action.slice()) });
    }
    return n;
}

// ------------------------------------------------------------------ open / close / input

/// The panel under the pointer, else the arrangement.
pub fn panelUnderPointer(v: *const View) Panel {
    const x = v.pointer[0];
    const y = v.pointer[1];
    if (ctx_menu.panelAt(v, v.hitTest(x, y), x, y)) |pa| return pa.panel;
    // over an item (a clip, a header button): the panel it sits in
    const L = v.layout();
    if (L.arr.contains(x, y) and (x < L.lanes.x or x >= L.lanes.x + L.lanes.w)) return .headers;
    if (ctx_menu.panelAt(v, .none, x, y)) |pa| return pa.panel;
    return .arrangement;
}

pub fn isChord(key: T.Key, mods: T.Mods) bool {
    return key == .slash and mods.cmd and !mods.alt and !mods.ctrl;
}

pub fn open(v: *View) void {
    v.help = .{ .open = true, .panel = panelUnderPointer(v), .opened_ns = v.anim.now_ns };
    if (v.ctx.open) ctx_menu.close(v);
    if (v.pal.open) @import("palette.zig").close(v);
}

pub fn close(v: *View) void {
    v.help.open = false;
}

pub fn toggle(v: *View) void {
    if (v.help.open) close(v) else open(v);
}

/// A key while the overlay is open. True = used (Esc, the chord); any other key closes it and
/// returns false so the key does its normal job.
pub fn keyDown(v: *View, k: T.Key, mods: T.Mods) bool {
    if (k == .escape or isChord(k, mods)) {
        close(v);
        return true;
    }
    close(v);
    return false;
}

/// Opacity 0–1 for this frame: fades in over motion.duration.fast unless motion is off.
pub fn opacity(v: *const View) f32 {
    const dur_ms = v.tok.motion_fast_ms;
    if (dur_ms <= 0 or v.help.opened_ns == 0 or v.anim.now_ns == 0 or v.anim.motion() == .off) return 1;
    const dt: f32 = @floatCast(@as(f64, @floatFromInt(v.anim.now_ns -| v.help.opened_ns)) / 1e6);
    return std.math.clamp(dt / dur_ms, 0, 1);
}

// ------------------------------------------------------------------ drawing

const pad: f32 = 16;
const row_h: f32 = 18;
const title_h: f32 = 24;
const head_h: f32 = 40;
const foot_h: f32 = 26;
const keys_w: f32 = 118;
const col_gap: f32 = 24;

pub const Geometry = struct { box: Rect, cols: usize, col_w: f32, rows_per_col: usize };

fn entryH(e: Entry) f32 {
    return if (e.title != null) title_h else row_h;
}

/// Lay the entries out in 1–3 columns that fit the window; a section title never ends a column.
pub fn geometry(v: *const View, entries: []const Entry) Geometry {
    const avail_h = @max(120, v.h - 48 - head_h - foot_h - 2 * pad);
    var total: f32 = 0;
    for (entries) |e| total += entryH(e);
    var cols: usize = @intFromFloat(@ceil(total / avail_h));
    cols = std.math.clamp(cols, 1, 3);
    if (v.w < 560) cols = 1;
    const col_w: f32 = 340;
    const w = @min(v.w - 32, @as(f32, @floatFromInt(cols)) * col_w + @as(f32, @floatFromInt(cols - 1)) * col_gap + 2 * pad);
    const per_col_h = @min(avail_h, total / @as(f32, @floatFromInt(cols)) + title_h);
    const h = @min(v.h - 32, head_h + per_col_h + foot_h + 2 * pad);
    return .{
        .box = .{ .x = @round((v.w - w) / 2), .y = @round(@max(16, (v.h - h) / 2)), .w = w, .h = h },
        .cols = cols,
        .col_w = (w - 2 * pad - @as(f32, @floatFromInt(cols - 1)) * col_gap) / @as(f32, @floatFromInt(cols)),
        .rows_per_col = 0,
    };
}

const Placed = struct { r: Rect, e: Entry };

/// Positions of every entry (shared by drawing and the MCP tree).
fn place(v: *const View, entries: []const Entry, g: Geometry, out: []Placed) usize {
    const top = g.box.y + pad + head_h;
    const bottom = g.box.y + g.box.h - pad - foot_h;
    var col: usize = 0;
    var y = top;
    var n: usize = 0;
    for (entries, 0..) |e, i| {
        const h = entryH(e);
        // a title needs its first row with it
        const need = if (e.title != null and i + 1 < entries.len) h + row_h else h;
        if (y + need > bottom and y > top) {
            if (col + 1 >= g.cols) break; // out of room: the rest is cut (MCP still has all rows)
            col += 1;
            y = top;
        }
        const x = g.box.x + pad + @as(f32, @floatFromInt(col)) * (g.col_w + col_gap);
        out[n] = .{ .r = .{ .x = x, .y = y, .w = g.col_w, .h = h }, .e = e };
        n += 1;
        y += h;
    }
    _ = v;
    return n;
}

fn fade(c: tk.Rgba, a: f32) tk.Rgba {
    const orig: f32 = @floatFromInt(c >> 24);
    return tk.withAlpha(c, @intFromFloat(@round(orig * a)));
}

pub fn emit(v: *View, e: *draw.Emitter) void {
    if (!v.help.open) return;
    const t = &v.tok;
    const full = Rect{ .w = v.w, .h = v.h };
    const a = opacity(v);
    var entries: [max_entries]Entry = undefined;
    var chords: [max_entries][24]u8 = undefined;
    const n = build(v, v.help.panel, &entries, &chords);
    const g = geometry(v, entries[0..n]);
    v.node(.help_backdrop, full, full);
    const b = g.box;
    // overlay glass (D26), drawn like the palette's: no backdrop blur yet, so the glass is
    // nearly opaque (palette.zig) over a soft shadow and a 1 px hairline
    if (!fglass.list(v, e, b, t.overlay_radius, t.surface_raised)) { // D187: Clear glass, else the solid overlay
        e.rect(.{ .x = b.x - 6, .y = b.y + 6, .w = b.w + 12, .h = b.h + 16 }, tk.withAlpha(t.overlay_shadow, @intFromFloat(60 * a)), t.overlay_radius + 6, full);
        e.rect(b, fade(t.overlay_border, a), t.overlay_radius, full);
        const glass_a: f32 = @floatFromInt(@max(t.overlay_glass >> 24, 245));
        e.rect(b.inset(1), tk.withAlpha(t.overlay_glass, @intFromFloat(glass_a * a)), t.overlay_radius - 1, full);
    }
    // header: "Shortcuts · <panel>" and the workspace name
    const title = "Keyboard shortcuts";
    e.text(.sm, title, b.x + pad, b.y + pad + 12, fade(t.text_primary, a), b);
    var hb: [96]u8 = undefined;
    const sub = std.fmt.bufPrint(&hb, "{s} · workspace {s}", .{ v.help.panel.label(), av.cur(v).label.slice() }) catch "";
    e.text(.micro, sub, b.x + pad, b.y + pad + 27, fade(t.text_secondary, a), b);
    const close_hint = "Esc closes";
    e.text(.micro, close_hint, b.x + b.w - pad - e.measure(.micro, close_hint), b.y + pad + 12, fade(t.text_dim, a), b);
    var placed: [max_entries]Placed = undefined;
    const m = place(v, entries[0..n], g, &placed);
    for (placed[0..m]) |p| {
        if (p.e.title) |ti| {
            e.text(.xs_medium, ti, p.r.x, p.r.y + 16, fade(t.accent, a), b);
            e.rect(.{ .x = p.r.x, .y = p.r.y + 20, .w = p.r.w, .h = 1 }, fade(t.line_divider, a), 0, b);
            continue;
        }
        const kw = @min(keys_w, e.measure(.xs_medium, p.e.keys) + 10);
        const kr = Rect{ .x = p.r.x, .y = p.r.y + 2, .w = kw, .h = row_h - 4 };
        e.rect(kr, fade(t.surface_inset, a), t.radius_sm, b);
        e.text(.xs_medium, p.e.keys, kr.x + 5, kr.y + 11, fade(t.text_primary, a), kr);
        const tx = p.r.x + keys_w + 8;
        const tr = Rect{ .x = tx, .y = p.r.y, .w = p.r.x + p.r.w - tx, .h = row_h };
        e.text(.xs_medium, p.e.what, tx, p.r.y + 13, fade(t.text_secondary, a), tr);
    }
    const foot = "⌘ = Ctrl and ⌥ = Alt in a browser on Windows / Linux · Full guide: docs/guide";
    e.text(.micro, foot, b.x + pad, b.y + b.h - pad + 2, fade(t.text_dim, a), b);
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    if (!v.help.open) return;
    const put = View.put;
    const F = std.fmt.bufPrint;
    var entries: [max_entries]Entry = undefined;
    var chords: [max_entries][24]u8 = undefined;
    const n = build(v, v.help.panel, &entries, &chords);
    const g = geometry(v, entries[0..n]);
    var placed: [max_entries]Placed = undefined;
    const m = place(v, entries[0..n], g, &placed);
    var vb: [160]u8 = undefined;
    var idb: [32]u8 = undefined;
    var nb: [160]u8 = undefined;
    try put(w, first, filter, .{ .id = "help", .parent = "app", .role = "dialog", .name = "Keyboard shortcuts", .rect = g.box, .visible = true, .value = try F(&vb, "{{\"panel\":\"{s}\",\"rows\":{d},\"shown\":{d},\"opacity\":{d:.2}}}", .{ @tagName(v.help.panel), n, m, opacity(v) }), .actions = "[\"escape\"]" });
    for (entries[0..n], 0..) |en, i| {
        const r = if (i < m) placed[i].r else Rect{};
        const name = if (en.title) |ti| ti else F(&nb, "{s} — {s}", .{ en.keys, en.what }) catch en.what;
        try put(w, first, filter, .{ .id = try F(&idb, "help.row.{d}", .{i}), .parent = "help", .role = if (en.title != null) "heading" else "text", .name = name, .rect = r, .visible = i < m });
    }
}
