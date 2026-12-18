//! D111 render dialog (⌘R / ⌘⇧R): Live's Export Audio options in one compact sheet under the
//! top bar (D112: as few popup windows as possible; the only other window is the native save
//! panel). It opens on the current selection (core.render_opts.rangeFor): a time selection's
//! start and length, else the loop brace when it is on, else the song start to the end marker.
//! D163 (Live's Export Audio): a Render Range row picks the time selection, the loop brace or the
//! whole song; Rendered Track picks Main (the default), All Individual Tracks or Selected Tracks
//! Only (the tracks of the time selection, else the selected track), each track to its own file.
//!
//! Export… sends `render_dialog.go`; the app asks where (file_dialog.saveFile), saves the
//! settings next to the project (render.json) and renders offline on a Long job. The sheet
//! stays open with a progress bar and Cancel until the render ends.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const fglass = @import("float_glass.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const arrsel = @import("arrsel_ui.zig");

const RO = core.render_opts;
const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Tick = core.Tick;
const Id = core.Id;
const tpq = core.time.ticks_per_quarter;

pub const max_tracks = 128;

pub const State = struct {
    s: RO.Settings = .{},
    start: Tick = 0,
    len: Tick = 0,
    tracks: [max_tracks]Id = undefined,
    n_tracks: usize = 0,
    /// A render started here is running (the sheet shows its progress).
    rendering: bool = false,
    /// Where the range came from (shown, and in the MCP tree).
    from: enum { selection, loop, end_marker, song } = .song,
    /// D163: the ranges the Render Range row offers (null = not available): time selection,
    /// loop brace (on or off), whole song (to the end marker).
    ranges: [3]?RO.Range = .{ null, null, null },
    /// D168: the chooser whose options are open (null: none).
    menu: ?Menu = null,

    pub fn selTracks(st: *const State) []const Id {
        return st.tracks[0..st.n_tracks];
    }
};

/// Dialog controls (`Target.render_ctl.ctl`).
pub const Ctl = enum(u8) { mode, start, len, include_fx, loop, mono, normalize, analysis, rate, pcm, file_type, depth, dither, mp3, export_, cancel, mp3_kbps, range, menu };

/// D168: the dialog's choosers (Live's pop-up menus).
pub const Menu = enum(u8) { mode, range, rate, file_type, depth, dither, mp3_kbps };

fn songEnd(p: *const core.Project) Tick {
    var e: Tick = 0;
    for (p.tracks.items) |t| {
        for (t.clips.items) |c| if (c.lane == core.project.none) {
            e = @max(e, c.start + c.length);
        };
        for (t.midi_clips.items) |c| if (c.lane == core.project.none) {
            e = @max(e, c.start + c.length);
        };
    }
    return e;
}

/// ⌘R: open on the current selection (or close when open and idle).
pub fn open(v: *View, p: *const core.Project) void {
    if (v.dialog == .render) {
        if (!v.render.rendering) v.dialog = .none;
        return;
    }
    const st = &v.render;
    const r = arrsel.range(v);
    const sel: ?RO.Range = if (v.arr.on and r.end > r.start) .{ .start = r.start, .end = r.end } else null;
    const loop: ?RO.Range = if (v.status.loop_on) .{ .start = v.status.loop_start, .end = v.status.loop_end } else null;
    const rg = RO.rangeFor(sel, loop, v.arr.end_marker, songEnd(p));
    st.from = if (sel != null) .selection else if (loop != null and loop.?.end > loop.?.start) .loop else if (v.arr.end_marker != null) .end_marker else .song;
    st.start = rg.start;
    st.len = rg.end - rg.start;
    const brace: ?RO.Range = if (v.status.loop_end > v.status.loop_start) .{ .start = v.status.loop_start, .end = v.status.loop_end } else null;
    st.ranges = .{ sel, brace, RO.rangeFor(null, null, v.arr.end_marker, songEnd(p)) };
    if (st.ranges[2].?.end <= st.ranges[2].?.start) st.ranges[2] = null;
    // the selected tracks: those the time selection spans, else the selected track
    st.n_tracks = 0;
    if (sel != null) {
        var list: std.ArrayList(Id) = .empty;
        defer list.deinit(v.gpa);
        arrsel.tracks(v, p, &list, v.gpa) catch {};
        for (list.items[0..@min(list.items.len, max_tracks)]) |id| {
            st.tracks[st.n_tracks] = id;
            st.n_tracks += 1;
        }
    } else if (v.sel_track) |id| if (p.trackIndex(id)) |ti| if (p.tracks.items[ti].role != .main) {
        st.tracks[0] = id;
        st.n_tracks = 1;
    };
    applyMode(st);
    st.menu = null;
    v.dialog = .render;
    v.req(.{ .render_dialog = .load }); // the project's saved settings (render.json)
}

/// D163: Main unless chosen otherwise; Selected Tracks Only needs selected tracks.
fn applyMode(st: *State) void {
    if (st.s.mode == .selected and st.n_tracks == 0) st.s.mode = .main;
}

/// D163: the Render Range row (0 time selection, 1 loop brace, 2 whole song).
pub fn pickRange(st: *State, which: u8) void {
    const rg = st.ranges[@min(which, 2)] orelse return;
    st.start = rg.start;
    st.len = rg.end - rg.start;
    st.from = switch (which) {
        0 => .selection,
        1 => .loop,
        else => .song,
    };
}

/// The app's answer to `.load`: this project's saved settings (the mode still follows the
/// selection).
pub fn applyLoaded(v: *View, s: RO.Settings) void {
    var x = s;
    x.folder = "";
    v.render.s = x;
    applyMode(&v.render);
}

pub fn go(v: *View) void {
    const st = &v.render;
    if (st.rendering or st.len <= 0) return;
    if (st.s.mode == .selected and st.n_tracks == 0) return;
    if (!st.s.encodes()) return;
    st.rendering = true;
    v.req(.{ .render_dialog = .{ .go = .{ .start = st.start, .end = st.start + st.len, .tracks = st.selTracks(), .settings = st.s } } });
}

/// The app: the save window was cancelled or the render ended.
pub fn finished(v: *View, close: bool) void {
    v.render.rendering = false;
    if (close and v.dialog == .render) v.dialog = .none;
}

pub fn pointerDown(v: *View, target: vw.Target) void {
    const c = switch (target) {
        .render_ctl => |x| x,
        else => return,
    };
    const st = &v.render;
    const s = &st.s;
    const bpb: Tick = if (v.project) |p| p.beats_per_bar else 4;
    const ctl: Ctl = @enumFromInt(c.ctl);
    if (st.rendering and ctl != .cancel) return;
    // a choice (or any other control) closes the open chooser; its own button toggles it
    defer if (ctl != .menu) {
        st.menu = null;
    };
    switch (ctl) {
        .menu => {
            const m: Menu = @enumFromInt(c.val);
            st.menu = if (st.menu != null and st.menu.? == m) null else m;
        },
        .mode => {
            const m: RO.Mode = @enumFromInt(c.val);
            if (m == .selected and st.n_tracks == 0) return;
            s.mode = m;
        },
        .start, .len => {
            const steps = [_]Tick{ -tpq * bpb, -tpq, tpq, tpq * bpb };
            const d = steps[@min(c.val, 3)];
            if (ctl == .start) st.start = @max(0, st.start + d) else st.len = @max(tpq, st.len + d);
        },
        .include_fx => s.include_fx = !s.include_fx,
        .loop => s.loop = !s.loop,
        .mono => s.mono = !s.mono,
        .normalize => s.normalize = !s.normalize,
        .analysis => s.analysis = !s.analysis,
        .rate => s.sample_rate = RO.rates[@min(c.val, RO.rates.len - 1)],
        .pcm => s.pcm = !s.pcm,
        .file_type => s.file_type = @enumFromInt(c.val),
        .depth => s.depth = @enumFromInt(c.val),
        .dither => s.dither = @enumFromInt(c.val),
        .mp3 => s.mp3 = !s.mp3,
        .mp3_kbps => s.mp3_kbps = RO.mp3_bitrates[@min(c.val, RO.mp3_bitrates.len - 1)],
        .range => pickRange(st, c.val),
        .export_ => go(v),
        .cancel => if (st.rendering) v.req(.{ .render_dialog = .cancel }) else {
            v.dialog = .none;
        },
    }
}

pub fn key(v: *View, k: T.Key) void {
    switch (k) {
        .escape => if (v.render.menu != null) {
            v.render.menu = null; // Esc closes an open chooser first
        } else if (v.render.rendering) v.req(.{ .render_dialog = .cancel }) else {
            v.dialog = .none;
        },
        .enter => go(v),
        else => {},
    }
}

// ------------------------------------------------------------------ drawing

const Fill = struct { color: tk.Rgba, radius: f32 = 6 };
fn drawFill(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Fill = @ptrCast(@alignCast(ctx));
    e.rect(r, c.color, c.radius, clip);
}

const Bar = struct { t: *const tk.Tokens, u: f32 };
fn drawBar(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Bar = @ptrCast(@alignCast(ctx));
    e.rect(r, c.t.surface_inset, 3, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w * std.math.clamp(c.u, 0, 1), .h = r.h }, c.t.accent, 3, clip);
}

const row_h = 20;
/// Label column of a row (the controls take the rest of the column).
const label_w = 168;
/// Two columns from this dialog width (Live's dialog is two columns wide); narrower: one.
const two_col_w = 620;

fn label(k: *vw.LK, t: *const tk.Tokens, text: []const u8) void {
    k.box(.{ .w = .fixed, .wv = label_w, .h = .grow, .cross = .center, .clip = true });
    k.text(text, .{ .face = .xs_medium, .color = t.text_secondary });
    k.end();
}

/// A section heading (Live's dialog groups its options under headings).
fn heading(k: *vw.LK, t: *const tk.Tokens, text: []const u8) void {
    k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .cross = .end, .pad = .{ .b = 2 } });
    k.text(text, .{ .face = .micro, .color = t.text_dim });
    k.end();
}

fn chip(v: *View, id: []const u8, ctl: Ctl, val: u8, text: []const u8, on: bool, enabled: bool, w: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    wg.button(k, t, vw.LK.Opts{
        .id = k.fmt("dialog.render.{s}", .{id}),
        .tag = .{ .render_ctl = .{ .ctl = @intFromEnum(ctl), .val = val } },
        .role = "button",
        .name = text,
        .states = k.fmt(",\"checked\":{},\"disabled\":{}", .{ on, !enabled }),
        .actions = "[\"click\"]",
        .w = .fixed,
        .wv = w,
        .h = .fixed,
        .hv = 18,
    }, text, on, if (enabled) t.accent else t.text_dim);
}

fn toggleRow(v: *View, id: []const u8, ctl: Ctl, text: []const u8, on: bool, enabled: bool) void {
    const k = &v.lk;
    const t = &v.tok;
    k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 6 });
    label(k, t, text);
    chip(v, id, ctl, 0, if (on) "On" else "Off", on, enabled, 44);
    k.end();
}

fn stepper(v: *View, id: []const u8, ctl: Ctl, text: []const u8, value: []const u8) void {
    const k = &v.lk;
    const t = &v.tok;
    k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 3 });
    label(k, t, text);
    const names = [_][]const u8{ "-bar", "-beat", "+beat", "+bar" };
    const glyph = [_][]const u8{ "<<", "<", ">", ">>" };
    for (0..2) |i| chip(v, k.fmt("{s}.{s}", .{ id, names[i] }), ctl, @intCast(i), glyph[i], false, true, 22);
    k.box(.{ .id = k.fmt("dialog.render.{s}", .{id}), .role = "text", .name = text, .value = k.fmt("\"{s}\"", .{value}), .w = .fixed, .wv = 62, .h = .grow, .main = .center, .cross = .center });
    k.text(value, .{ .face = .xs_medium, .color = t.text_primary });
    k.end();
    for (2..4) |i| chip(v, k.fmt("{s}.{s}", .{ id, names[i] }), ctl, @intCast(i), glyph[i], false, true, 22);
    k.end();
}

/// One option of a chooser: its tree id suffix, its text, whether it can be chosen.
const Opt = struct { id: []const u8, text: []const u8, ok: bool = true };

/// D168: a Live-style chooser: the current value in a pop-up button; a click opens its options
/// under it (ids `dialog.render.<id>.<option>`, the controls the earlier rows of chips had).
fn chooser(v: *View, comptime menu: Menu, text: []const u8, ctl: Ctl, opts: []const Opt, cur: usize, enabled: bool) void {
    const k = &v.lk;
    const t = &v.tok;
    const st = &v.render;
    const open_ = enabled and st.menu != null and st.menu.? == menu;
    k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 6 });
    label(k, t, text);
    const shown = if (cur < opts.len) opts[cur].text else "Custom";
    wg.button(k, t, vw.LK.Opts{
        .id = k.fmt("dialog.render.{s}", .{menuId(menu)}),
        .tag = .{ .render_ctl = .{ .ctl = @intFromEnum(Ctl.menu), .val = @intFromEnum(menu) } },
        .role = "combobox",
        .name = text,
        .value = k.fmt("\"{s}\"", .{shown}),
        .states = k.fmt(",\"expanded\":{},\"disabled\":{}", .{ open_, !enabled }),
        .actions = "[\"click\"]",
        .w = .grow,
        .max_w = 190,
        .h = .fixed,
        .hv = 18,
    }, shown, open_, if (enabled) t.accent else t.text_dim);
    if (open_) {
        // the options, under the button and above everything else in the sheet
        k.box(.{
            .dir = .column,
            .gap = 2,
            .pad = .{ .l = 4, .r = 4, .t = 4, .b = 4 },
            .w = .fixed,
            .wv = 190,
            .floating = .{ .parent_anchor = .{ 0, 1 }, .self_anchor = .{ 0, 0 }, .offset = .{ label_w + 6, 2 }, .z = 30, .capture = true },
            .custom = fglass.drawKit, // D187: Clear glass, else solid
            .custom_ctx = k.keep(fglass.Kit, fglass.kit(v, t.surface_inset, 6)),
        });
        for (opts, 0..) |o, i| chip(v, k.fmt("{s}.{s}", .{ menuId(menu), o.id }), ctl, @intCast(i), o.text, i == cur, o.ok, 182);
        k.end();
    }
    k.end();
}

fn menuId(m: Menu) []const u8 {
    return switch (m) {
        .mode => "mode",
        .range => "range",
        .rate => "rate",
        .file_type => "type",
        .depth => "depth",
        .dither => "dither",
        .mp3_kbps => "mp3_kbps",
    };
}

/// The range row's current option (a custom start / length matches none: shown as such).
fn rangeIndex(st: *const State) ?usize {
    for (st.ranges, 0..) |r_, i| if (r_) |rg| if (rg.start == st.start and rg.end == st.start + st.len) return i;
    return null;
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.dialog != .render) return;
    const st = &v.render;
    const s = st.s;
    const t = &v.tok;
    const k = &v.lk;
    const bpb: u8 = if (v.project) |p| p.beats_per_bar else 4;
    const full = Rect{ .w = L.w, .h = L.h };
    const job = v.status.job;
    // D168: Live's Export Audio/Video sections in Live's order, two columns when there is room
    const dw = std.math.clamp(L.w - 40, 380, 760);
    const two = dw >= two_col_w;
    const col_w = if (two) (dw - 36 - 24) / 2 else dw - 36;
    _ = k.begin(full, full);
    {
        k.box(.{ .tag = .overlay_backdrop, .w = .grow, .h = .grow });
        defer k.end();
        k.box(.{
            .id = "dialog.render",
            .tag = .dialog,
            .role = "dialog",
            .name = "Export Audio",
            .states = k.fmt(",\"rendering\":{},\"from\":\"{t}\",\"mode\":\"{t}\",\"tracks\":{d},\"start_tick\":{d},\"length_tick\":{d},\"columns\":{d}", .{ st.rendering, st.from, s.mode, st.n_tracks, st.start, st.len, @as(u8, if (two) 2 else 1) }),
            .dir = .column,
            .pad = .{ .l = 18, .r = 18, .t = 12, .b = 14 },
            .gap = 4,
            .w = .fixed,
            .wv = dw,
            .max_h = L.h - 56,
            .clip = true,
            // a sheet hanging from the top bar (no separate window)
            .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0.5, 0 }, .offset = .{ 0, 44 }, .z = 20, .capture = true },
            .custom = fglass.drawKit, // D187: Clear glass, else solid
            .custom_ctx = k.keep(fglass.Kit, fglass.kit(v, t.surface_raised, 6)),
        });
        defer k.end();
        k.box(.{ .w = .grow, .h = .fixed, .hv = 24, .cross = .center });
        k.text("Export Audio", .{ .face = .sm, .color = t.text_primary });
        k.leaf(.{ .w = .grow });
        k.text(switch (st.from) {
            .selection => "from the time selection",
            .loop => "from the loop brace",
            .end_marker => "to the end marker",
            .song => "the whole song",
        }, .{ .face = .micro, .color = t.text_dim });
        k.end();
        k.box(.{ .w = .grow, .dir = if (two) .row else .column, .gap = 24 });
        {
            // ---- left: Selection, Rendering Options
            k.box(.{ .w = .fixed, .wv = col_w, .dir = .column, .gap = 3 });
            heading(k, t, "Selection");
            const mode_opts = [_]Opt{
                .{ .id = "main", .text = "Main" },
                .{ .id = "all", .text = "All Individual Tracks" },
                .{ .id = "selected", .text = if (st.n_tracks > 0) k.fmt("Selected Tracks Only ({d})", .{st.n_tracks}) else "Selected Tracks Only", .ok = st.n_tracks > 0 },
            };
            chooser(v, .mode, "Rendered Track", .mode, &mode_opts, @intFromEnum(s.mode), true);
            // 3DAW (D163): which span, where Live sets Render Start / Length
            const range_opts = [_]Opt{
                .{ .id = "selection", .text = "Time Selection", .ok = st.ranges[0] != null },
                .{ .id = "loop", .text = "Loop", .ok = st.ranges[1] != null },
                .{ .id = "song", .text = "Whole Song", .ok = st.ranges[2] != null },
            };
            const ri = rangeIndex(st);
            chooser(v, .range, "Render Range", .range, &range_opts, ri orelse 3, true);
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            stepper(v, "start", .start, "Render Start", RO.fmtPos(&b1, st.start, bpb));
            stepper(v, "length", .len, "Render Length", RO.fmtLen(&b2, st.len, bpb));
            heading(k, t, "Rendering Options");
            toggleRow(v, "include_fx", .include_fx, "Include Return and Main Effects", s.include_fx, s.mode != .main);
            toggleRow(v, "loop", .loop, "Render as Loop", s.loop, true);
            toggleRow(v, "mono", .mono, "Convert to Mono", s.mono, true);
            toggleRow(v, "normalize", .normalize, "Normalize", s.normalize, true);
            toggleRow(v, "analysis", .analysis, "Create Analysis File", s.analysis, true);
            var rate_opts: [RO.rates.len]Opt = undefined;
            var rate_cur: usize = 0;
            for (RO.rates, 0..) |r_, i| {
                rate_opts[i] = .{ .id = k.fmt("{d}", .{r_}), .text = if (r_ == 0) "Project" else k.fmt("{d} Hz", .{r_}) };
                if (s.sample_rate == r_) rate_cur = i;
            }
            chooser(v, .rate, "Sample Rate", .rate, &rate_opts, rate_cur, true);
            k.end();
        }
        {
            // ---- right: Encode PCM, Encode MP3, Video
            k.box(.{ .w = .fixed, .wv = col_w, .dir = .column, .gap = 3 });
            heading(k, t, "Encode PCM");
            toggleRow(v, "pcm", .pcm, "Encode PCM", s.pcm, true);
            const type_opts = [_]Opt{ .{ .id = "wav", .text = "WAV" }, .{ .id = "aiff", .text = "AIFF" }, .{ .id = "flac", .text = "FLAC" } };
            chooser(v, .file_type, "File Type", .file_type, &type_opts, @intFromEnum(s.file_type), s.pcm);
            const depth_opts = [_]Opt{ .{ .id = "b16", .text = "16" }, .{ .id = "b24", .text = "24" }, .{ .id = "f32", .text = "32 float", .ok = s.file_type != .flac } };
            chooser(v, .depth, "Bit Depth", .depth, &depth_opts, @intFromEnum(s.effectiveDepth()), s.pcm);
            const int = s.effectiveDepth() != .f32;
            const dither_opts = [_]Opt{ .{ .id = "none", .text = "No Dither" }, .{ .id = "rectangular", .text = "Rectangular" }, .{ .id = "triangular", .text = "Triangular" }, .{ .id = "shaped", .text = "Noise Shaped" } };
            chooser(v, .dither, "Dither Options", .dither, &dither_opts, @intFromEnum(s.dither), s.pcm and int);
            heading(k, t, "Encode MP3");
            toggleRow(v, "mp3", .mp3, "Encode MP3", s.mp3, true);
            var kbps_opts: [RO.mp3_bitrates.len]Opt = undefined;
            var kbps_cur: usize = 0;
            for (RO.mp3_bitrates, 0..) |b, i| {
                kbps_opts[i] = .{ .id = k.fmt("{d}", .{b}), .text = k.fmt("{d} kbps CBR", .{b}) };
                if (s.mp3Kbps() == b) kbps_cur = i;
            }
            chooser(v, .mp3_kbps, "MP3 Bitrate", .mp3_kbps, &kbps_opts, kbps_cur, s.mp3);
            heading(k, t, "Video");
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 6 });
            label(k, t, "Create Video");
            k.box(.{ .w = .grow, .h = .grow, .cross = .center, .clip = true });
            k.text("no video clips in 3DAW", .{ .face = .micro, .color = t.text_dim });
            k.end();
            k.end();
            k.end();
        }
        k.end();
        k.leaf(.{ .w = .grow, .h = .fixed, .hv = 6 });
        // progress + buttons
        k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 8, .cross = .center });
        if (st.rendering) {
            const u: f32 = if (job) |j| j.progress else 0;
            k.leaf(.{ .id = "dialog.render.progress", .role = "progressbar", .name = "Render progress", .value = k.fmt("{d:.3}", .{u}), .w = .grow, .h = .fixed, .hv = 8, .custom = drawBar, .custom_ctx = k.keep(Bar, .{ .t = t, .u = u }) });
            k.box(.{ .w = .fixed, .wv = 40, .h = .grow, .cross = .center });
            k.text(k.fmt("{d:.0}%", .{u * 100}), .{ .face = .micro, .color = t.text_secondary });
            k.end();
        } else k.leaf(.{ .w = .grow });
        wg.button(k, t, vw.LK.Opts{ .id = "dialog.render.cancel", .tag = .{ .render_ctl = .{ .ctl = @intFromEnum(Ctl.cancel), .val = 0 } }, .role = "button", .name = "Cancel", .actions = "[\"click\"]", .w = .fixed, .wv = 80, .h = .fixed, .hv = 26 }, "Cancel", false, t.accent);
        const can = !st.rendering and s.encodes() and !(s.mode == .selected and st.n_tracks == 0);
        wg.button(k, t, vw.LK.Opts{ .id = "dialog.render.export", .tag = .{ .render_ctl = .{ .ctl = @intFromEnum(Ctl.export_), .val = 0 } }, .role = "button", .name = "Export", .states = k.fmt(",\"disabled\":{}", .{!can}), .actions = "[\"click\"]", .w = .fixed, .wv = 96, .h = .fixed, .hv = 26 }, "Export...", can, t.accent);
        k.end();
    }
    k.finish();
    k.emit(e, v.kitSink());
}
