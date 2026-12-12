//! Console look (D76, R14 rev 3 look C) for the hand-laid parts of the main view: the top
//! console (transport), track plates and clips. Same rects, same hit nodes and ids as the Studio
//! drawing in view.zig: only the drawing differs. Called from view.zig when the theme is framed.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const skin = @import("skin.zig");
const vw = @import("view.zig");
const T = @import("types.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

/// Top console: framed module, chamfered transport keys, 7-segment position and tempo, LED CPU
/// and master meter. Registers the same nodes as `View.emitTransport`.
pub fn transport(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    const l = &t.look;
    const s = v.status;
    const R = vw.transportRects(L);
    const full = Rect{ .w = L.w, .h = L.h };
    const cyan = l.neon(.eq);
    const top = L.top;
    e.rect(top, t.bg_app, 0, full);
    skin.frame(e, t, .{ .x = top.x + 2, .y = top.y + 2, .w = top.w - 4, .h = top.h - 4 }, .transport, .{ .color = cyan }, full);
    v.node(.transport_bar, top, full);
    // ident tab at the left (3DAW · theme); one line when the bar is short (30 pt presets)
    var nb: [48]u8 = undefined;
    const tall = top.h >= 36;
    const tab_r = Rect{ .x = top.x + 8, .y = top.y + (if (tall) @as(f32, 8) else @round((top.h - 12) / 2)), .w = 66, .h = 12 };
    // macOS window: the window buttons sit here (they covered "3DAW / CONSOLE"); the ident shows
    // in fullscreen and on other systems. The look's name is on the Console toggle anyway.
    if (L.lead > 0) {} else if (l.isDie() and l.die.status) { // D79 3die: the tri-chevron mark before the ident tag
        @import("die.zig").chevrons(e, tab_r.x, tab_r.y, 11, l.die.chevrons, t.bg_app, full);
        _ = skin.tab(e, t, tab_r.x + 15, tab_r.y, tab_r.h, "3daw", "", cyan, full);
    } else _ = skin.tab(e, t, tab_r.x, tab_r.y, tab_r.h, "3daw", "", cyan, full);
    // the look's name stops before Play ("3DIE · AMBER RECO" ran under it; polish-2)
    if (tall and L.lead == 0) vw.textFit(e, .micro, skin.caps(t, &nb, l.name.slice()), tab_r.x + 5, tab_r.y + 22, tk.withAlpha(cyan, 200), vw.transportRects(L).play.x - 6 - (tab_r.x + 5), full);
    // keys
    const play_c = t.state_play;
    skin.key(e, t, R.play, "", s.playing, play_c, full);
    e.triangle(.{ .x = R.play.x + 11, .y = R.play.y + 6, .w = 10, .h = 12 }, if (s.playing) skin.onColor(play_c) else play_c, full);
    v.node(.play, R.play, full);
    skin.key(e, t, R.stop, "", false, t.text_primary, full);
    e.rect(.{ .x = R.stop.x + 10, .y = R.stop.y + 7, .w = 10, .h = 10 }, t.text_primary, 0, full);
    v.node(.stop, R.stop, full);
    skin.key(e, t, R.record, "", s.recording, t.state_record, full);
    e.rect(.{ .x = R.record.x + 9, .y = R.record.y + 6, .w = 12, .h = 12 }, if (s.recording) skin.onColor(t.state_record) else t.state_record, 6, full);
    v.node(.record, R.record, full);
    skin.key(e, t, R.loop, "Loop", s.loop_on, t.accent, full);
    v.node(.loop_toggle, R.loop, full);
    if (R.tap.w > 0) {
        skin.key(e, t, R.punch_in, "", s.punch_in, t.state_record, full);
        vw.punchIcon(e, R.punch_in, true, if (s.punch_in) skin.onColor(t.state_record) else t.text_primary, full);
        v.node(.punch_in_toggle, R.punch_in, full);
        skin.key(e, t, R.punch_out, "", s.punch_out, t.state_record, full);
        vw.punchIcon(e, R.punch_out, false, if (s.punch_out) skin.onColor(t.state_record) else t.text_primary, full);
        v.node(.punch_out_toggle, R.punch_out, full);
        skin.key(e, t, R.capture, "", false, t.state_record, full);
        vw.captureIcon(e, R.capture, t.state_record, full);
        v.node(.capture_midi, R.capture, full);
        skin.key(e, t, R.tap, "Tap", v.pressed == .tap_tempo, l.neon(.compressor), full);
        v.node(.tap_tempo, R.tap, full);
    }
    skin.key(e, t, R.auto, "Auto", s.auto_record, t.state_record, full);
    v.node(.auto_record, R.auto, full);
    // 7-segment position and tempo (labels above in micro caps)
    var buf: [48]u8 = undefined;
    const b = core.time.toBbs(s.playhead, p.beats_per_bar);
    prim.shape(e, R.position, l.display_well, l.shapeOf(.readout).style(), full);
    const pos = std.fmt.bufPrint(&buf, "{d:0>3}.{d}.{d}", .{ @as(u64, @intCast(@min(999, b.bar))), @as(u64, @intCast(b.beat)), @as(u64, @intCast(b.six)) }) catch "";
    _ = skin.readout(e, t, R.position.x + 7, R.position.y + 5, 14, pos, cyan, R.position);
    v.node(.position, R.position, full);
    prim.shape(e, R.tempo, if (v.drag == .tempo) t.surface_hover else l.display_well, l.shapeOf(.readout).style(), full);
    const tempo = std.fmt.bufPrint(&buf, "{d:.2}", .{p.tempo_bpm}) catch "";
    const tw = skin.readout(e, t, R.tempo.x + 7, R.tempo.y + 5, 14, tempo, l.neon(.compressor), R.tempo);
    e.text(.micro, "BPM", R.tempo.x + 10 + tw, R.tempo.y + 17, t.text_dim, R.tempo);
    v.node(.tempo, R.tempo, full);
    // view mode, status line
    var vb: [48]u8 = undefined;
    // view label / 3die status line: both stop before the Collab button (polish
    // pass: on a narrow window they ran under them)
    const vx = R.auto.x + R.auto.w + 12;
    const vend = @import("presence_ui.zig").shareRect(L).x - 8;
    if (l.isDie() and l.die.status) { // D79 3die: a status line of live counters (iori.me HUD)
        var clips: usize = 0;
        for (p.tracks.items) |tr| clips += tr.clips.items.len;
        var b1: [8]u8 = undefined;
        var b2: [8]u8 = undefined;
        var b3: [8]u8 = undefined;
        const stats = [_]@import("die.zig").Stat{
            .{ .key = "VIEW", .val = skin.caps(t, &vb, vw.modeLabelPub(p.view_mode)) },
            .{ .key = "TRK", .val = std.fmt.bufPrint(&b1, "{d:0>2}", .{p.tracks.items.len}) catch "" },
            .{ .key = "CLIPS", .val = std.fmt.bufPrint(&b2, "{d:0>3}", .{clips}) catch "" },
            .{ .key = "CPU", .val = std.fmt.bufPrint(&b3, "{d:0>2}%", .{@as(u32, @intFromFloat(std.math.clamp(s.cpu * 100, 0, 999)))}) catch "" },
        };
        if (vend - vx >= 24) _ = @import("die.zig").statusLine(e, t, vx, R.auto.y + 16, &stats, cyan, .{ .x = vx, .y = top.y, .w = @max(0, vend - vx), .h = top.h });
    } else {
        const vm = std.fmt.bufPrint(&buf, "VIEW {s} (V)", .{skin.caps(t, &vb, vw.modeLabelPub(p.view_mode))}) catch "";
        if (vend - vx >= 24) vw.textFit(e, .micro, vm, vx, R.auto.y + 16, t.text_secondary, vend - vx, full);
    }
    if (s.message.len > 0 and !v.statusInBar()) {
        const mr = vw.statusRect(L);
        const col = switch (s.severity) {
            .info => cyan,
            .warn => t.state_warn,
            .err => t.state_record,
        };
        prim.shape(e, .{ .x = mr.x, .y = mr.y + 8, .w = 6, .h = 6 }, col, .{ .glow = l.glowOf(3) }, full);
        e.text(.xs_medium, s.message, mr.x + 12, mr.y + 15, if (s.severity == .info) t.text_primary else col, mr);
    }
    // CPU as an LED row, master as a stereo LED meter
    if (R.cpu.w > 0) e.text(.micro, "CPU", R.cpu.x, R.cpu.y + 9, t.text_dim, full);
    if (R.cpu.w > 0) prim.ledBar(e, .{ .x = R.cpu.x, .y = R.cpu.y + 12, .w = R.cpu.w - 4, .h = 8 }, std.math.clamp(s.cpu, 0, 1), if (s.cpu > 0.8) t.state_warn else t.state_play, .{ .cell = 2, .gap = 1, .off = tk.withAlpha(t.text_dim, 40), .vertical = false }, full, null);
    vw.View.meterPub(e, t, R.meter, s.master, full);
    v.node(.master_meter, R.meter, full);
    @import("presence_ui.zig").emitTransport(v, e, L);
}

/// Track plate: chamfered plate with the track colour as a spine, name in the colour, small
/// caps detail. Registers the same nodes as `View.emitHeader`.
pub fn header(v: *View, e: *draw.Emitter, L: Layout, tr: *const core.Track, i: usize, row: Rect, sel: bool) void {
    const t = &v.tok;
    const l = &t.look;
    const H = vw.headerParts(row, L.headers.w);
    const clip = L.headers;
    const hr = Rect{ .x = 0, .y = row.y, .w = L.headers.w - 1, .h = row.h - 1 / v.scale };
    const col = skin.trackColor(t, tr.color);
    e.rect(hr, t.bg_app, 0, clip);
    const plate = Rect{ .x = hr.x + 2, .y = hr.y + 1.5, .w = hr.w - 6, .h = hr.h - 3 };
    prim.shape(e, plate, if (sel) t.surface_hover else l.track_plate, l.shapeOf(.track_header).style(), clip);
    if (sel) {
        var st = l.shapeOf(.track_header).style();
        st.stroke = 1;
        prim.shape(e, plate, tk.withAlpha(col, 160), st, clip);
    }
    v.node(.{ .track_header = tr.id }, hr, clip);
    prim.shape(e, .{ .x = plate.x, .y = plate.y, .w = 4, .h = plate.h }, col, .{ .glow = if (sel) l.glowOf(3) else 0 }, clip);
    var nb: [64]u8 = undefined;
    // the skinned plate (Console, Field, Terminal, …) keeps the Classic rule: the name ends with
    // an ellipsis before the first title-row chip instead of running under it (polish pass)
    const name_w = @max(0, @import("mixer_ui.zig").nameRight(tr.role, row, L.headers.w) - H.name.x);
    vw.textFit(e, .sm, skin.caps(t, &nb, tr.name.slice()), H.name.x, H.name.y + 12, skin.legible(t, col, l.track_plate), name_w, H.name.intersect(clip));
    v.button(e, H.mute, "M", tr.mute, t.state_warn, clip);
    v.node(.{ .mute = tr.id }, H.mute, clip);
    v.button(e, H.solo, "S", tr.solo, t.modulation, clip);
    v.node(.{ .solo = tr.id }, H.solo, clip);
    v.button(e, H.arm, "R", tr.arm, t.state_record, clip);
    v.node(.{ .arm = tr.id }, H.arm, clip);
    if (row.h >= 40) {
        const gu = std.math.clamp((tr.gain_db - vw.gain_min) / (vw.gain_max - vw.gain_min), 0, 1);
        // LED strip along the bottom of the fader rect, the value above it
        prim.shape(e, H.gain, l.display_well, .{}, clip);
        prim.ledBar(e, .{ .x = H.gain.x + 1, .y = H.gain.y + H.gain.h - 4, .w = H.gain.w - 2, .h = 3 }, gu, col, .{ .cell = 2, .gap = 1, .off = tk.withAlpha(col, 30), .vertical = false }, clip, null);
        var buf: [24]u8 = undefined;
        const gs = std.fmt.bufPrint(&buf, "{d:.1} DB", .{tr.gain_db}) catch "";
        e.text(.micro, gs, H.gain.x + 4, H.gain.y + 8.5, t.text_primary, H.gain.intersect(clip));
        v.node(.{ .gain = tr.id }, H.gain, clip);
        prim.shape(e, H.pan, l.display_well, .{}, clip);
        const cx = H.pan.x + H.pan.w / 2;
        const px = cx + tr.pan * H.pan.w / 2;
        e.rect(.{ .x = @min(cx, px), .y = H.pan.y + 3, .w = @max(1, @abs(px - cx)), .h = H.pan.h - 6 }, col, 0, clip);
        e.rect(.{ .x = cx, .y = H.pan.y, .w = 1, .h = H.pan.h }, t.text_dim, 0, clip);
        const ps = if (tr.pan == 0) "C" else std.fmt.bufPrint(&buf, "{d:.0}{s}", .{ @abs(tr.pan) * 50, if (tr.pan < 0) "L" else "R" }) catch "";
        e.text(.micro, ps, H.pan.x + 3, H.pan.y + 10.5, t.text_secondary, H.pan.intersect(clip));
        v.node(.{ .pan = tr.id }, H.pan, clip);
        // D155: Width under Pan (same well)
        if (row.h >= 54) {
            prim.shape(e, H.width, l.display_well, .{}, clip);
            vw.emitWidthBox(v, e, H.width, tr.id, tr.width, tk.withAlpha(col, 0), col, t.text_secondary, false, clip);
        }
    }
    if (tr.view_mode) |m| {
        const chip = Rect{ .x = H.mute.x - 16, .y = H.mute.y + 1, .w = 13, .h = 13 };
        prim.shape(e, chip, t.accent_soft, .{ .corner = @splat(.chamfer), .size = @splat(3) }, clip);
        e.text(.micro, vw.modeBadgePub(m), chip.x + 3.5, chip.y + 10, t.accent, clip);
    }
    const m: T.Meter = if (i < v.status.meters.len) v.status.meters[i] else .{};
    vw.View.meterPub(e, t, H.meter, m, clip);
    v.node(.{ .track_meter = tr.id }, H.meter, clip);
}

/// Clip body behind the waveform: dark tinted plate, neon outline in the clip colour, a slim
/// name tab. Returns the strip height used (the waveform body starts below it, as Studio).
pub fn clipChrome(v: *const View, e: *draw.Emitter, r: Rect, col: tk.Rgba, sel: bool, name: []const u8, lc: Rect, strip_h: f32) void {
    const t = &v.tok;
    const l = &t.look;
    const cs = l.shapeOf(.clip);
    prim.shape(e, r, tk.mix(col, l.display_well, 1 - l.clip_tint), cs.style(), lc);
    if (sel or cs.frame != .none) {
        var st = cs.style();
        st.stroke = if (sel) 2 else @max(1, cs.stroke);
        st.glow = if (sel) l.glowOf(4) else 0;
        prim.shape(e, r, if (sel) t.focus_ring else tk.withAlpha(col, 200), st, lc);
    }
    // name in the theme's tab style: Console a neon plate with a 45° cut, Field a pill,
    // Terminal / Minimal neon text on the clip
    var nb: [64]u8 = undefined;
    const nm = skin.caps(t, &nb, name);
    const style = l.control.tab;
    const tw = @min(r.w, e.measure(.micro, nm) + 10 + strip_h * 0.8);
    if (r.w > 14) {
        const nc = Rect{ .x = r.x, .y = r.y, .w = tw - 4, .h = strip_h };
        switch (style) {
            .notch => prim.tab(e, .{ .x = r.x, .y = r.y, .w = tw, .h = strip_h - 2 }, col, lc),
            .pill => e.rect(.{ .x = r.x + 2, .y = r.y + 2, .w = tw - 6, .h = strip_h - 4 }, col, (strip_h - 4) / 2, lc),
            .inset, .text => {},
            .tag => { // D79 3die: colour spine + "> NAME" (the clip's own outline is the tag box)
                e.rect(.{ .x = r.x, .y = r.y, .w = 2, .h = strip_h - 1 }, col, 0, lc);
                e.rect(.{ .x = r.x, .y = r.y, .w = tw, .h = strip_h - 1 }, tk.withAlpha(col, 40), 0, lc);
            },
        }
        // the title sits on the clip fill (clip colour into the display well, plus the 3die tag
        // tint): measured there, at 4.5:1 for micro text. It was checked against surface.inset at
        // 3:1, so 3die Paper Data's pale clips on white got near-invisible titles (polish-2)
        const fill = tk.mix(col, l.display_well, 1 - l.clip_tint);
        const under = if (style == .tag) tk.mix(fill, col, 40.0 / 255.0) else fill;
        const ink = switch (style) {
            .notch, .pill => skin.onColor(col),
            .inset, .text => skin.legibleAt(t, tk.mix(col, t.text_primary, 0.35), under, 4.5),
            .tag => skin.legibleAt(t, col, under, 4.5),
        };
        e.text(.micro, nm, @max(r.x, lc.x) + (if (style == .pill) @as(f32, 6) else 4), r.y + 8.5, ink, nc.intersect(lc));
    }
}

/// Waveform body: dot columns when the theme draws waveforms as dots (D49 modes keep their
/// colouring; spectrogram stays a heat map).
pub fn audio(v: *const View, e: *draw.Emitter, body: Rect, prm: [4]f32, clip: Rect, col: tk.Rgba, kind: draw.Kind, alpha: f32) void {
    const l = &v.tok.look;
    if (l.viz.waveform == .dots and kind != .audio_spectrogram and kind != .audio_band3) {
        prim.audioDots(e, body, prm, clip, col, kind, alpha, @max(2, l.viz.cell[1] * 0.6));
    } else e.audio(body, prm, clip, col, kind, alpha);
}
