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

    pub fn selTracks(st: *const State) []const Id {
        return st.tracks[0..st.n_tracks];
    }
};

/// Dialog controls (`Target.render_ctl.ctl`).
pub const Ctl = enum(u8) { mode, start, len, include_fx, loop, mono, normalize, analysis, rate, pcm, file_type, depth, dither, mp3, export_, cancel, mp3_kbps, range };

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
    switch (ctl) {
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
        .escape => if (v.render.rendering) v.req(.{ .render_dialog = .cancel }) else {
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

fn label(k: *vw.LK, t: *const tk.Tokens, text: []const u8) void {
    k.box(.{ .w = .fixed, .wv = 168, .h = .grow, .cross = .center });
    k.text(text, .{ .face = .xs_medium, .color = t.text_secondary });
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
    k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 4 });
    label(k, t, text);
    const names = [_][]const u8{ "-bar", "-beat", "+beat", "+bar" };
    const glyph = [_][]const u8{ "<<", "<", ">", ">>" };
    for (0..2) |i| chip(v, k.fmt("{s}.{s}", .{ id, names[i] }), ctl, @intCast(i), glyph[i], false, true, 24);
    k.box(.{ .id = k.fmt("dialog.render.{s}", .{id}), .role = "text", .name = text, .value = k.fmt("\"{s}\"", .{value}), .w = .fixed, .wv = 72, .h = .grow, .main = .center, .cross = .center });
    k.text(value, .{ .face = .xs_medium, .color = t.text_primary });
    k.end();
    for (2..4) |i| chip(v, k.fmt("{s}.{s}", .{ id, names[i] }), ctl, @intCast(i), glyph[i], false, true, 24);
    k.end();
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
    _ = k.begin(full, full);
    {
        k.box(.{ .tag = .overlay_backdrop, .w = .grow, .h = .grow });
        defer k.end();
        k.box(.{
            .id = "dialog.render",
            .tag = .dialog,
            .role = "dialog",
            .name = "Export Audio",
            .states = k.fmt(",\"rendering\":{},\"from\":\"{t}\",\"mode\":\"{t}\",\"tracks\":{d},\"start_tick\":{d},\"length_tick\":{d}", .{ st.rendering, st.from, s.mode, st.n_tracks, st.start, st.len }),
            .dir = .column,
            .pad = .{ .l = 18, .r = 18, .t = 12, .b = 12 },
            .gap = 3,
            .w = .fixed,
            .wv = 540,
            .h = .fixed,
            .hv = 517,
            .clip = true,
            // a sheet hanging from the top bar (no separate window)
            .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0.5, 0 }, .offset = .{ 0, 44 }, .z = 20, .capture = true },
            .custom = drawFill,
            .custom_ctx = k.keep(Fill, .{ .color = t.surface_raised }),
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
        // Rendered Track
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 4 });
            label(k, t, "Rendered Track");
            chip(v, "mode.main", .mode, 0, "Main", s.mode == .main, true, 56);
            chip(v, "mode.all", .mode, 1, "All Individual Tracks", s.mode == .all, true, 128);
            chip(v, "mode.selected", .mode, 2, if (st.n_tracks > 0) k.fmt("Selected Tracks Only ({d})", .{st.n_tracks}) else "Selected Tracks Only", s.mode == .selected, st.n_tracks > 0, 150);
            k.end();
        }
        // D163 Render Range: the time selection, the loop brace or the whole song
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 4 });
            label(k, t, "Render Range");
            const is = struct {
                fn f(x: *const State, i: usize) bool {
                    const rg = x.ranges[i] orelse return false;
                    return rg.start == x.start and rg.end == x.start + x.len;
                }
            }.f;
            chip(v, "range.selection", .range, 0, "Time Selection", is(st, 0), st.ranges[0] != null, 104);
            chip(v, "range.loop", .range, 1, "Loop", is(st, 1) and !is(st, 0), st.ranges[1] != null, 56);
            chip(v, "range.song", .range, 2, "Whole Song", is(st, 2) and !is(st, 0) and !is(st, 1), st.ranges[2] != null, 88);
            k.end();
        }
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        stepper(v, "start", .start, "Render Start", RO.fmtPos(&b1, st.start, bpb));
        stepper(v, "length", .len, "Render Length", RO.fmtLen(&b2, st.len, bpb));
        toggleRow(v, "include_fx", .include_fx, "Include Return and Main Effects", s.include_fx, s.mode != .main);
        toggleRow(v, "loop", .loop, "Render as Loop", s.loop, true);
        toggleRow(v, "mono", .mono, "Convert to Mono", s.mono, true);
        toggleRow(v, "normalize", .normalize, "Normalize", s.normalize, true);
        toggleRow(v, "analysis", .analysis, "Create Analysis File", s.analysis, true);
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 3 });
            label(k, t, "Sample Rate");
            const names = [_][]const u8{ "Project", "44.1", "48", "88.2", "96", "176.4", "192" };
            for (names, 0..) |n, i| chip(v, k.fmt("rate.{d}", .{RO.rates[i]}), .rate, @intCast(i), n, s.sample_rate == RO.rates[i], true, if (i == 0) 50 else 38);
            k.end();
        }
        k.leaf(.{ .w = .grow, .h = .fixed, .hv = 4 });
        toggleRow(v, "pcm", .pcm, "Encode PCM", s.pcm, true);
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 4 });
            label(k, t, "File Type");
            for ([_]RO.FileType{ .wav, .aiff, .flac }) |f| chip(v, k.fmt("type.{t}", .{f}), .file_type, @intFromEnum(f), f.label(), s.file_type == f, s.pcm, 50);
            k.end();
        }
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 4 });
            label(k, t, "Bit Depth");
            for ([_]RO.Depth{ .b16, .b24, .f32 }) |d| chip(v, k.fmt("depth.{t}", .{d}), .depth, @intFromEnum(d), d.label(), s.effectiveDepth() == d, s.pcm and !(s.file_type == .flac and d == .f32), if (d == .f32) 64 else 40);
            k.end();
        }
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 4 });
            label(k, t, "Dither Options");
            const int = s.effectiveDepth() != .f32;
            for ([_]RO.Dither{ .none, .rectangular, .triangular, .shaped }) |d| chip(v, k.fmt("dither.{t}", .{d}), .dither, @intFromEnum(d), d.label(), s.dither == d and int, s.pcm and int, 80);
            k.end();
        }
        k.leaf(.{ .w = .grow, .h = .fixed, .hv = 4 });
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 6 });
            label(k, t, "Encode MP3");
            chip(v, "mp3", .mp3, 0, if (s.mp3) "On" else "Off", s.mp3, true, 44);
            k.end();
        }
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .cross = .center, .gap = 4 });
            label(k, t, "MP3 Bitrate (CBR kbps)");
            for (RO.mp3_bitrates, 0..) |b, i| chip(v, k.fmt("mp3_kbps.{d}", .{b}), .mp3_kbps, @intCast(i), k.fmt("{d}", .{b}), s.mp3 and s.mp3Kbps() == b, s.mp3, 38);
            k.end();
        }
        k.leaf(.{ .h = .grow });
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
