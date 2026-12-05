//! Retained widget tree for the arrangement timeline + per-frame draw-list emission.
//!
//! Model: the tree (nodes with stable ids, roles, names, rects) is built once and only changes
//! when the project changes. Each frame we *cull* it against the scroll viewport and emit GPU
//! instances (immediate-mode style output from retained state). Hit-testing and the MCP
//! `get_ui_tree` dump read the same tree, so what MCP sees is exactly what is drawn (D13).
const std = @import("std");
const tk = @import("tokens.zig");
const text = @import("text.zig");
const Instance = @import("gpu.zig").Instance;
const audio = @import("audio.zig");

/// D49 clip view modes. Global mode for the timeline; a track or clip may override it.
pub const ViewMode = enum(u8) {
    clip = 0,
    rainbow = 1,
    band3 = 2,
    spectrogram = 3,
    pub fn id(m: ViewMode) []const u8 {
        return switch (m) {
            .clip => "clip",
            .rainbow => "rainbow",
            .band3 => "3band",
            .spectrogram => "spectrogram",
        };
    }
    pub fn label(m: ViewMode) []const u8 {
        return switch (m) {
            .clip => "Clip colour",
            .rainbow => "Rainbow",
            .band3 => "3-band",
            .spectrogram => "Spectrogram",
        };
    }
    pub fn badge(m: ViewMode) []const u8 {
        return switch (m) {
            .clip => "C",
            .rainbow => "R",
            .band3 => "3",
            .spectrogram => "S",
        };
    }
    pub fn next(m: ViewMode) ViewMode {
        return @enumFromInt((@intFromEnum(m) + 1) % 4);
    }
    pub fn parse(sv: []const u8) ?ViewMode {
        inline for (.{ ViewMode.clip, ViewMode.rainbow, ViewMode.band3, ViewMode.spectrogram }) |m| {
            if (std.mem.eql(u8, sv, m.id())) return m;
        }
        return null;
    }
};

/// Override cycle: none → clip → rainbow → 3-band → spectrogram → none. 0 = none, 1+mode.
pub fn cycleOverride(o: u8) u8 {
    return (o + 1) % 5;
}
fn overrideMode(o: u8) ?ViewMode {
    return if (o == 0) null else @enumFromInt(o - 1);
}

pub const Role = enum(u8) { window, control_bar, ruler, track_list, track, track_header, button, lane, clip, playhead };

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    fn contains(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
};

/// Which scroll offset applies to a node's rect.
pub const Space = enum(u8) { fixed, scroll_y, scroll_xy };

pub const Node = struct {
    id: u32,
    parent: u32,
    role: Role,
    space: Space,
    rect: Rect, // points; content space for scrolled nodes
    name_off: u32,
    name_len: u16,
    color: u8 = 0, // clip colour index
    selected: bool = false,
    seed: u32 = 0,
    key: u32 = 0, // model ordinal: track index for track/header/lane/buttons, clip number for clips
    asset: u16 = 0, // audio asset the clip plays
    off_beat: u16 = 0, // start offset into the asset, beats
    view_override: u8 = 0, // D49: 0 none, 1+ViewMode
};

pub const Track = struct { node: u32, header: u32, y: f32, h: f32, clip_first: u32, clip_count: u32, color: u8, view_override: u8 = 0 };

pub const Layout = struct {
    top_h: f32 = 28, // control bar (title bar area, fullSizeContentView)
    ruler_h: f32 = 20,
    header_w: f32 = 200,
    beat_w: f32 = 20,
    beats_per_bar: u32 = 4,
    bars: u32 = 256,
};

pub const Ui = struct {
    alloc: std.mem.Allocator,
    nodes: []Node,
    node_count: usize = 0,
    names: []u8,
    names_len: usize = 0,
    tracks: []Track,
    lay: Layout = .{},
    content_h: f32 = 0,
    content_w: f32 = 0,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    playhead_beat: f32 = 0,
    // view
    view_w: f32 = 0,
    view_h: f32 = 0,
    scale: f32 = 2,
    stats_line: [160]u8 = undefined,
    stats_len: usize = 0,
    visible_clips: u32 = 0,
    lib: *const audio.Library = undefined,
    global_mode: ViewMode = .rainbow, // D28 default
    selected_track: ?usize = null,

    pub fn build(alloc: std.mem.Allocator, n_tracks: u32, beat_w: f32, t: *const tk.Tokens, lib: *const audio.Library) !Ui {
        var ui = Ui{
            .alloc = alloc,
            .nodes = try alloc.alloc(Node, 64 + n_tracks * 80),
            .names = try alloc.alloc(u8, 64 * 1024 + n_tracks * 80 * 12),
            .tracks = try alloc.alloc(Track, n_tracks),
        };
        ui.lay.beat_w = beat_w;
        ui.lib = lib;
        const n_assets: u32 = @intCast(lib.assets.len);
        const kinds = [_][]const u8{ "Kick", "Snare", "Hats", "Bass", "Pad", "Lead", "Vox", "FX", "Perc", "Keys", "Strings", "Bus" };
        var rng: u64 = 0x9e3779b97f4a7c15;
        const root = ui.add(0, .window, .fixed, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, "3DAW");
        _ = ui.add(root, .control_bar, .fixed, .{ .x = 0, .y = 0, .w = 0, .h = ui.lay.top_h }, "Control bar");
        _ = ui.add(root, .ruler, .fixed, .{ .x = 0, .y = 0, .w = 0, .h = ui.lay.ruler_h }, "Ruler");
        const list = ui.add(root, .track_list, .fixed, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, "Arrangement");
        _ = ui.add(root, .playhead, .scroll_xy, .{ .x = 0, .y = 0, .w = 1, .h = 0 }, "Playhead");
        const bar_w = ui.lay.beat_w * @as(f32, @floatFromInt(ui.lay.beats_per_bar));
        ui.content_w = bar_w * @as(f32, @floatFromInt(ui.lay.bars));
        var y: f32 = 0;
        var buf: [64]u8 = undefined;
        for (0..n_tracks) |i| {
            const h: f32 = if (i % 9 == 0) t.track_h_tall else t.track_h;
            const tname = std.fmt.bufPrint(&buf, "{d:0>3} {s}", .{ i + 1, kinds[i % kinds.len] }) catch "track";
            const color: u8 = @intCast((i * 5) % t.clip_color_count);
            const tn = ui.add(list, .track, .scroll_y, .{ .x = 0, .y = y, .w = 0, .h = h }, tname);
            ui.nodes[tn].key = @intCast(i);
            const hn = ui.add(tn, .track_header, .scroll_y, .{ .x = 0, .y = y, .w = ui.lay.header_w, .h = h }, tname);
            _ = ui.add(hn, .button, .scroll_y, .{ .x = ui.lay.header_w - 66, .y = y + 6, .w = 18, .h = 14 }, "Mute");
            _ = ui.add(hn, .button, .scroll_y, .{ .x = ui.lay.header_w - 45, .y = y + 6, .w = 18, .h = 14 }, "Solo");
            _ = ui.add(hn, .button, .scroll_y, .{ .x = ui.lay.header_w - 24, .y = y + 6, .w = 18, .h = 14 }, "Arm");
            const lane = ui.add(tn, .lane, .scroll_xy, .{ .x = 0, .y = y, .w = ui.content_w, .h = h }, "Lane");
            for (hn..lane + 1) |k| ui.nodes[k].key = @intCast(i);
            const first: u32 = @intCast(ui.node_count);
            var bar: u32 = 0;
            var k: u32 = 0;
            while (true) {
                bar += @intCast(xs(&rng) % 4);
                const len: u32 = 1 + @as(u32, @intCast(xs(&rng) % 8));
                if (bar + len > ui.lay.bars) break;
                k += 1;
                const cname = std.fmt.bufPrint(&buf, "{s} {d}", .{ kinds[i % kinds.len], k }) catch "clip";
                const cn = ui.add(lane, .clip, .scroll_xy, .{
                    .x = @as(f32, @floatFromInt(bar)) * bar_w,
                    .y = y + 1,
                    .w = @as(f32, @floatFromInt(len)) * bar_w,
                    .h = h - 2,
                }, cname);
                ui.nodes[cn].color = if (xs(&rng) % 5 == 0) @intCast(xs(&rng) % t.clip_color_count) else color;
                ui.nodes[cn].seed = @truncate(xs(&rng));
                ui.nodes[cn].key = k;
                const sd = ui.nodes[cn].seed;
                ui.nodes[cn].asset = @intCast(if (lib.from_wav)
                    (@as(u32, @intCast(i)) * 7 + (sd >> 4)) % n_assets
                else
                    @as(u32, @intCast(i % audio.KINDS.len)) * audio.VARIANTS + (sd >> 4) % audio.VARIANTS);
                ui.nodes[cn].off_beat = @intCast((sd >> 12) % 16);
                bar += len;
            }
            ui.tracks[i] = .{ .node = tn, .header = hn, .y = y, .h = h, .clip_first = first, .clip_count = @as(u32, @intCast(ui.node_count)) - first, .color = color };
            y += h;
        }
        ui.content_h = y;
        return ui;
    }

    fn xs(s: *u64) u64 {
        s.* ^= s.* << 13;
        s.* ^= s.* >> 7;
        s.* ^= s.* << 17;
        return s.*;
    }

    fn add(ui: *Ui, parent: u32, role: Role, space: Space, r: Rect, label: []const u8) u32 {
        const idx: u32 = @intCast(ui.node_count);
        @memcpy(ui.names[ui.names_len..][0..label.len], label);
        ui.nodes[idx] = .{ .id = idx, .parent = parent, .role = role, .space = space, .rect = r, .name_off = @intCast(ui.names_len), .name_len = @intCast(label.len) };
        ui.names_len += label.len;
        ui.node_count += 1;
        return idx;
    }

    pub fn nodeName(ui: *const Ui, n: *const Node) []const u8 {
        return ui.names[n.name_off..][0..n.name_len];
    }

    pub fn clipCount(ui: *const Ui) usize {
        var n: usize = 0;
        for (ui.tracks) |tr| n += tr.clip_count;
        return n;
    }

    /// Effective view mode of a clip: clip override, else track override, else global (D49).
    pub fn clipMode(ui: *const Ui, n: *const Node) ViewMode {
        if (overrideMode(n.view_override)) |m| return m;
        const ti = ui.nodes[n.parent].key;
        if (overrideMode(ui.tracks[ti].view_override)) |m| return m;
        return ui.global_mode;
    }

    pub fn trackOfNode(ui: *const Ui, n: *const Node) ?usize {
        return switch (n.role) {
            .track, .track_header, .lane, .button => n.key,
            .clip => ui.nodes[n.parent].key,
            else => null,
        };
    }

    /// Deterministic mixed-override demo (`--mixed`): every 4th track → spectrogram, every 4th+2 →
    /// 3-band, and every 5th clip elsewhere → clip colour. Global mode is left as is.
    pub fn applyMixed(ui: *Ui) void {
        for (ui.tracks, 0..) |*tr, i| {
            tr.view_override = if (i % 4 == 0) 1 + @intFromEnum(ViewMode.spectrogram) else if (i % 4 == 2) 1 + @intFromEnum(ViewMode.band3) else 0;
            if (tr.view_override != 0) continue;
            for (tr.clip_first..tr.clip_first + tr.clip_count) |ci| {
                if (ui.nodes[ci].key % 5 == 0) ui.nodes[ci].view_override = 1 + @intFromEnum(ViewMode.clip);
            }
        }
    }

    // ------------------------------------------------------------------ geometry

    fn lanesRect(ui: *const Ui) Rect {
        const top = ui.lay.top_h + ui.lay.ruler_h;
        return .{ .x = ui.lay.header_w, .y = top, .w = @max(0, ui.view_w - ui.lay.header_w), .h = @max(0, ui.view_h - top) };
    }

    /// Node rect in window points after applying scroll.
    pub fn screenRect(ui: *const Ui, n: *const Node) Rect {
        const lanes = ui.lanesRect();
        return switch (n.space) {
            .fixed => n.rect,
            .scroll_y => .{ .x = n.rect.x, .y = n.rect.y - ui.scroll_y + lanes.y, .w = n.rect.w, .h = n.rect.h },
            .scroll_xy => .{ .x = n.rect.x - ui.scroll_x + lanes.x, .y = n.rect.y - ui.scroll_y + lanes.y, .w = n.rect.w, .h = n.rect.h },
        };
    }

    pub fn setScroll(ui: *Ui, x: f32, y: f32) void {
        const lanes = ui.lanesRect();
        ui.scroll_x = std.math.clamp(x, 0, @max(0, ui.content_w - lanes.w));
        ui.scroll_y = std.math.clamp(y, 0, @max(0, ui.content_h - lanes.h));
    }

    pub fn maxScroll(ui: *const Ui) [2]f32 {
        const lanes = ui.lanesRect();
        return .{ @max(0, ui.content_w - lanes.w), @max(0, ui.content_h - lanes.h) };
    }

    /// First track whose bottom is below content y (binary search; tracks are sorted by y).
    fn firstTrackAt(ui: *const Ui, cy: f32) usize {
        var lo: usize = 0;
        var hi: usize = ui.tracks.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (ui.tracks[mid].y + ui.tracks[mid].h <= cy) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// First clip in track whose right edge is past content x.
    fn firstClipAt(ui: *const Ui, tr: Track, cx: f32) u32 {
        var lo: u32 = tr.clip_first;
        var hi: u32 = tr.clip_first + tr.clip_count;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const r = ui.nodes[mid].rect;
            if (r.x + r.w <= cx) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Hit test in window points → deepest node id.
    pub fn hitTest(ui: *const Ui, px: f32, py: f32) ?u32 {
        const lanes = ui.lanesRect();
        if (py < ui.lay.top_h) return 1;
        if (py < lanes.y) return 2;
        const cy = py - lanes.y + ui.scroll_y;
        const ti = ui.firstTrackAt(cy);
        if (ti >= ui.tracks.len) return 3;
        const tr = ui.tracks[ti];
        if (px < lanes.x) {
            for (tr.header + 1..tr.header + 4) |b| {
                if (ui.screenRect(&ui.nodes[b]).contains(px, py)) return @intCast(b);
            }
            return tr.header;
        }
        const cx = px - lanes.x + ui.scroll_x;
        const ci = ui.firstClipAt(tr, cx);
        if (ci < tr.clip_first + tr.clip_count and ui.nodes[ci].rect.contains(cx, cy)) return ci;
        return tr.header + 4; // lane
    }

    // ------------------------------------------------------------------ draw emission

    pub const Emitter = struct {
        out: []Instance,
        n: usize = 0,
        s: f32, // points → px
        fn rect(e: *Emitter, r: Rect, color: tk.Rgba, radius: f32, clip: [4]f32) void {
            if (e.n >= e.out.len) return;
            e.out[e.n] = .{
                .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s },
                .uv = .{ 0, 0, 0, 0 },
                .clip = clip,
                .color = color,
                .kind = 0,
                .radius = radius * e.s,
            };
            e.n += 1;
        }
        fn str(e: *Emitter, atlas: *const text.Atlas, face: usize, s: []const u8, x_pt: f32, baseline_pt: f32, color: tk.Rgba, clip: [4]f32) void {
            var x = @round(x_pt * e.s);
            const y = @round(baseline_pt * e.s);
            for (s) |ch| {
                if (x > clip[2]) break;
                const g = atlas.glyph(face, ch, &x, y) orelse continue;
                if (e.n >= e.out.len) return;
                e.out[e.n] = .{
                    .rect = .{ g.x0, g.y0, g.x1 - g.x0, g.y1 - g.y0 },
                    .uv = .{ g.u0, g.v0, g.u1, g.v1 },
                    .clip = clip,
                    .color = color,
                    .kind = 1,
                    .radius = 0,
                };
                e.n += 1;
            }
        }
        fn audioBody(e: *Emitter, r: Rect, prm: [4]f32, clip: [4]f32, color: tk.Rgba, mode: ViewMode, alpha: f32) void {
            if (e.n >= e.out.len) return;
            e.out[e.n] = .{
                .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s },
                .uv = prm,
                .clip = clip,
                .color = color,
                .kind = 2 + @as(u32, @intFromEnum(mode)),
                .radius = 0,
                .extra = alpha,
            };
            e.n += 1;
        }
        fn clipOf(e: *const Emitter, r: Rect) [4]f32 {
            return .{ r.x * e.s, r.y * e.s, (r.x + r.w) * e.s, (r.y + r.h) * e.s };
        }
    };

    pub fn emit(ui: *Ui, out: []Instance, t: *const tk.Tokens, atlas: *const text.Atlas, transparent: bool) usize {
        var e = Emitter{ .out = out, .s = ui.scale };
        const W = ui.view_w;
        const H = ui.view_h;
        const full = Rect{ .x = 0, .y = 0, .w = W, .h = H };
        const fullc = e.clipOf(full);
        const lanes = ui.lanesRect();
        const lc = e.clipOf(lanes);
        const bg = if (transparent) tk.withAlpha(t.bg_app, 150) else t.bg_app;
        e.rect(full, bg, 0, fullc);
        e.rect(lanes, if (transparent) tk.withAlpha(t.surface_inset, 200) else t.surface_inset, 0, lc);

        // grid
        const bar_w = ui.lay.beat_w * @as(f32, @floatFromInt(ui.lay.beats_per_bar));
        const b0: u32 = @intFromFloat(@floor(ui.scroll_x / ui.lay.beat_w));
        const b1: u32 = @intFromFloat(@ceil((ui.scroll_x + lanes.w) / ui.lay.beat_w));
        var b = b0;
        while (b <= b1) : (b += 1) {
            const x = lanes.x + @as(f32, @floatFromInt(b)) * ui.lay.beat_w - ui.scroll_x;
            const is_bar = b % ui.lay.beats_per_bar == 0;
            e.rect(.{ .x = x, .y = lanes.y, .w = 1.0 / ui.scale, .h = lanes.h }, if (is_bar) t.line_grid_bar else t.line_grid, 0, lc);
        }

        // tracks + clips
        const t0 = ui.firstTrackAt(ui.scroll_y);
        var ti = t0;
        ui.visible_clips = 0;
        const header_clip = e.clipOf(.{ .x = 0, .y = lanes.y, .w = ui.lay.header_w, .h = lanes.h });
        while (ti < ui.tracks.len and ui.tracks[ti].y < ui.scroll_y + lanes.h) : (ti += 1) {
            const tr = ui.tracks[ti];
            const ty = tr.y - ui.scroll_y + lanes.y;
            e.rect(.{ .x = lanes.x, .y = ty + tr.h - 1.0 / ui.scale, .w = lanes.w, .h = 1.0 / ui.scale }, t.line_divider, 0, lc);
            var ci = ui.firstClipAt(tr, ui.scroll_x);
            const end = tr.clip_first + tr.clip_count;
            while (ci < end and ui.nodes[ci].rect.x < ui.scroll_x + lanes.w) : (ci += 1) {
                ui.emitClip(&e, &ui.nodes[ci], t, atlas, lanes, lc, tr.view_override);
                ui.visible_clips += 1;
            }
            // header
            const hr = Rect{ .x = 0, .y = ty, .w = ui.lay.header_w - 1, .h = tr.h - 1.0 / ui.scale };
            const tsel = ui.selected_track != null and ui.selected_track.? == ti;
            e.rect(hr, if (tsel) t.surface_hover else t.surface_raised, 0, header_clip);
            if (overrideMode(tr.view_override)) |m| {
                const bx = Rect{ .x = ui.lay.header_w - 66, .y = ty + 24, .w = 60, .h = 13 };
                e.rect(bx, t.accent_soft, 2, header_clip);
                e.str(atlas, 2, m.label(), bx.x + 4, bx.y + 9.5, t.accent, header_clip);
            }
            e.rect(.{ .x = 0, .y = ty, .w = 4, .h = tr.h - 1.0 / ui.scale }, t.clip_colors[tr.color], 0, header_clip);
            const hn = &ui.nodes[tr.header];
            e.str(atlas, 0, ui.nodeName(hn), 12, ty + 17, t.text_primary, e.clipOf(.{ .x = 0, .y = ty, .w = ui.lay.header_w - 70, .h = tr.h }));
            const labels = [_][]const u8{ "M", "S", "R" };
            for (0..3) |k| {
                const bn = &ui.nodes[tr.header + 1 + k];
                const br = ui.screenRect(bn);
                e.rect(br, t.surface_hover, 2, header_clip);
                const lw = atlas.measure(2, labels[k]) / ui.scale;
                e.str(atlas, 2, labels[k], br.x + (br.w - lw) / 2, br.y + 10.5, if (k == 2) t.state_record else t.text_secondary, header_clip);
            }
        }
        e.rect(.{ .x = ui.lay.header_w - 1, .y = lanes.y, .w = 1, .h = lanes.h }, t.line_divider, 0, fullc);

        // playhead (audio-bound visual: never eased, motion.duration.instant)
        const px = lanes.x + ui.playhead_beat * ui.lay.beat_w - ui.scroll_x;
        if (px >= lanes.x and px < lanes.x + lanes.w) e.rect(.{ .x = px, .y = lanes.y, .w = 1, .h = lanes.h }, t.accent, 0, lc);

        // ruler
        const rr = Rect{ .x = 0, .y = ui.lay.top_h, .w = W, .h = ui.lay.ruler_h };
        e.rect(rr, t.surface_panel, 0, fullc);
        const rc = e.clipOf(.{ .x = lanes.x, .y = rr.y, .w = lanes.w, .h = rr.h });
        var bar: u32 = b0 / ui.lay.beats_per_bar;
        var nb: [8]u8 = undefined;
        while (@as(f32, @floatFromInt(bar)) * bar_w < ui.scroll_x + lanes.w) : (bar += 1) {
            const x = lanes.x + @as(f32, @floatFromInt(bar)) * bar_w - ui.scroll_x;
            e.rect(.{ .x = x, .y = rr.y + 10, .w = 1, .h = 10 }, t.text_dim, 0, rc);
            const s = std.fmt.bufPrint(&nb, "{d}", .{bar + 1}) catch "";
            e.str(atlas, 2, s, x + 3, rr.y + 10, t.text_secondary, rc);
        }
        if (px >= lanes.x) e.rect(.{ .x = px - 4, .y = rr.y + rr.h - 6, .w = 9, .h = 6 }, t.accent, 1, rc);
        e.rect(.{ .x = 0, .y = rr.y + rr.h - 1, .w = W, .h = 1 }, t.line_divider, 0, fullc);

        // control bar (sits under the transparent title bar; traffic lights are AppKit's)
        const cb = Rect{ .x = 0, .y = 0, .w = W, .h = ui.lay.top_h };
        e.rect(cb, if (transparent) tk.withAlpha(t.surface_panel, 210) else t.surface_panel, 0, fullc);
        e.str(atlas, 0, ui.stats_line[0..ui.stats_len], 84, 18, t.text_secondary, fullc);
        e.rect(.{ .x = 0, .y = cb.h - 1, .w = W, .h = 1 }, t.line_divider, 0, fullc);

        // vertical scrollbar
        const ms = ui.maxScroll();
        if (ms[1] > 0) {
            const th = @max(24, lanes.h * lanes.h / ui.content_h);
            const ty = lanes.y + (lanes.h - th) * (ui.scroll_y / ms[1]);
            e.rect(.{ .x = W - 6, .y = ty, .w = 4, .h = th }, tk.withAlpha(t.text_dim, 180), 2, lc);
        }
        return e.n;
    }

    fn emitClip(ui: *Ui, e: *Emitter, n: *const Node, t: *const tk.Tokens, atlas: *const text.Atlas, lanes: Rect, lc: [4]f32, track_override: u8) void {
        const r = ui.screenRect(n);
        const col = t.clip_colors[n.color];
        const mode = ui.clipMode(n);
        if (n.selected) e.rect(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, t.accent, t.radius_sm + 1, lc);
        const body = if (mode == .spectrogram) t.waveform_body else tk.mix(col, t.waveform_body, 0.74);
        e.rect(r, body, t.radius_sm, lc);
        const strip_h: f32 = 13;
        e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = strip_h }, col, t.radius_sm, lc);
        // override badge (clip override: accent; inherited track override: dim)
        var name_right = r.x + r.w - 3;
        const ov: ?ViewMode = overrideMode(n.view_override) orelse overrideMode(track_override);
        if (ov) |m| {
            if (r.w > 30) {
                const bx = Rect{ .x = r.x + r.w - 14, .y = r.y + 2, .w = 11, .h = 9 };
                const own = n.view_override != 0;
                e.rect(bx, if (own) t.accent else tk.mix(col, 0xff000000, 0.45), 2, lc);
                const lw = atlas.measure(2, m.badge()) / ui.scale;
                e.str(atlas, 2, m.badge(), bx.x + (bx.w - lw) / 2, bx.y + 7.5, if (own) 0xff000000 else col, lc);
                name_right = bx.x - 2;
            }
        }
        // clip name, clipped to the clip
        const cc = [4]f32{ @max(lc[0], (r.x + 3) * e.s), @max(lc[1], r.y * e.s), @min(lc[2], name_right * e.s), @min(lc[3], (r.y + strip_h) * e.s) };
        if (cc[2] > cc[0]) e.str(atlas, 1, ui.nodeName(n), @max(r.x, lanes.x) + 4, r.y + 10, tk.mix(col, 0xff000000, 0.82), cc);
        // audio body: one instance; the fragment shader reads the precomputed slice analysis
        const by = r.y + strip_h + 1;
        const bh = r.h - strip_h - 2;
        if (bh < 4) return;
        const a = &ui.lib.assets[n.asset];
        const spb0 = a.slicesPerBeat();
        const slices0 = r.w / ui.lay.beat_w * spb0;
        var ratio = slices0 / @max(1, r.w * e.s);
        var level: u32 = 0;
        while (level + 1 < a.levels and ratio >= 2) : (level += 1) ratio /= 2;
        const div: f32 = @floatFromInt(@as(u32, 1) << @intCast(level));
        const s_0 = @as(f32, @floatFromInt(n.off_beat)) * spb0 / div;
        const prm = [4]f32{ s_0, s_0 + slices0 / div, @floatFromInt(a.level_base[level]), @floatFromInt(a.level_len[level]) };
        const br = Rect{ .x = r.x, .y = by, .w = r.w, .h = bh };
        const bc = [4]f32{ @max(lc[0], br.x * e.s), @max(lc[1], br.y * e.s), @min(lc[2], (br.x + br.w) * e.s), @min(lc[3], (br.y + br.h) * e.s) };
        if (bc[2] > bc[0] and bc[3] > bc[1]) e.audioBody(br, prm, bc, col, mode, t.waveform_alpha);
    }

    // ------------------------------------------------------------------ MCP view of the tree

    /// Stable dotted automation id (R8 §10.5): built from model ordinals, never labels/positions.
    pub fn dottedId(ui: *const Ui, n: *const Node, buf: []u8) []const u8 {
        const trk = if (n.role == .clip) ui.nodes[n.parent].key else n.key;
        return switch (n.role) {
            .window => "app",
            .control_bar => "app.control_bar",
            .ruler => "arrangement.ruler",
            .track_list => "arrangement",
            .playhead => "arrangement.playhead",
            .track => std.fmt.bufPrint(buf, "arrangement.track.{d}", .{trk}) catch "",
            .track_header => std.fmt.bufPrint(buf, "arrangement.track.{d}.header", .{trk}) catch "",
            .lane => std.fmt.bufPrint(buf, "arrangement.track.{d}.lane", .{trk}) catch "",
            .button => std.fmt.bufPrint(buf, "arrangement.track.{d}.header.{s}", .{ trk, if (std.mem.eql(u8, ui.nodeName(n), "Mute")) "mute" else if (std.mem.eql(u8, ui.nodeName(n), "Solo")) "solo" else "arm" }) catch "",
            .clip => std.fmt.bufPrint(buf, "arrangement.track.{d}.clip.{d}", .{ trk, n.key }) catch "",
        };
    }

    /// Writes the tree as a flat node table (parent links, R8's "snapshot-able node table").
    /// visible_only drops nodes outside the viewport (what an agent usually wants).
    pub fn dumpJson(ui: *const Ui, alloc: std.mem.Allocator) ![]u8 {
        return ui.dumpJsonFiltered(alloc, false);
    }

    pub fn dumpJsonFiltered(ui: *const Ui, alloc: std.mem.Allocator, visible_only: bool) ![]u8 {
        var buf = try alloc.alloc(u8, 256 + ui.node_count * 320);
        var len: usize = 0;
        const lanes = ui.lanesRect();
        var idb: [96]u8 = undefined;
        var pidb: [96]u8 = undefined;
        var first = true;
        len += (try std.fmt.bufPrint(buf[len..], "{{\"schema\":\"3daw.ui-tree/1-flat\",\"nodes_total\":{d},\"viewport\":{{\"w\":{d:.0},\"h\":{d:.0},\"scale\":{d:.1}}},\"scroll\":{{\"x\":{d:.1},\"y\":{d:.1}}},\"nodes\":[", .{ ui.node_count, ui.view_w, ui.view_h, ui.scale, ui.scroll_x, ui.scroll_y })).len;
        for (ui.nodes[0..ui.node_count], 0..) |*n, i| {
            var r = ui.screenRect(n);
            if (n.role == .window or n.role == .control_bar or n.role == .ruler) r.w = ui.view_w;
            if (n.role == .window) r.h = ui.view_h;
            if (n.role == .ruler) r.y = ui.lay.top_h;
            if (n.role == .track_list) r = lanes;
            if (n.role == .track) r.w = ui.view_w;
            const vis = switch (n.space) {
                .fixed => true,
                else => r.y + r.h > lanes.y and r.y < lanes.y + lanes.h and r.x + r.w > (if (n.space == .scroll_xy) lanes.x else 0) and r.x < ui.view_w,
            };
            if (visible_only and !vis) continue;
            _ = i;
            len += (try std.fmt.bufPrint(buf[len..], "{s}{{\"id\":\"{s}\",\"parent\":\"{s}\",\"role\":\"{s}\",\"name\":\"{s}\",\"bounds\":[{d:.1},{d:.1},{d:.1},{d:.1}],\"states\":{{\"visible\":{},\"selected\":{}", .{
                if (first) "" else ",", ui.dottedId(n, &idb), if (n.id == 0) "" else ui.dottedId(&ui.nodes[n.parent], &pidb), @tagName(n.role), ui.nodeName(n), r.x, r.y, r.w, r.h, vis, n.selected,
            })).len;
            // D49 view-mode state: effective mode + override (null = inherited)
            switch (n.role) {
                .window, .track_list => len += (try std.fmt.bufPrint(buf[len..], ",\"view_mode\":\"{s}\"", .{ui.global_mode.id()})).len,
                .clip => len += (try std.fmt.bufPrint(buf[len..], ",\"view_mode\":\"{s}\",\"view_override\":{s}{s}{s},\"asset\":\"{s}\"", .{
                    ui.clipMode(n).id(), if (n.view_override != 0) "\"" else "", if (overrideMode(n.view_override)) |m| m.id() else "null", if (n.view_override != 0) "\"" else "", ui.lib.assets[n.asset].name[0..ui.lib.assets[n.asset].name_len],
                })).len,
                .track, .track_header => {
                    const tr = ui.tracks[n.key];
                    len += (try std.fmt.bufPrint(buf[len..], ",\"view_override\":{s}{s}{s}", .{ if (tr.view_override != 0) "\"" else "", if (overrideMode(tr.view_override)) |m| m.id() else "null", if (tr.view_override != 0) "\"" else "" })).len;
                    if (n.role == .track_header) len += (try std.fmt.bufPrint(buf[len..], ",\"selected_track\":{}", .{ui.selected_track != null and ui.selected_track.? == n.key})).len;
                },
                else => {},
            }
            len += (try std.fmt.bufPrint(buf[len..], "}}}}", .{})).len;
            first = false;
        }
        len += (try std.fmt.bufPrint(buf[len..], "]}}\n", .{})).len;
        return buf[0..len];
    }
};
