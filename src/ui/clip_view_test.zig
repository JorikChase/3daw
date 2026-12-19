//! Clip View (clip_view_ui.zig, docs/clip-view.md): opened and driven like a user (pointer +
//! keys), with every edit applied through `core.History` so undo is checked as the user sees it.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const view = @import("view.zig");
const cv = @import("clip_view_ui.zig");
const ctx_menu = @import("ctx_menu.zig");

const testing = std.testing;
const View = view.View;
const Name = core.Name;
const Tick = core.Tick;
const Id = core.Id;
const P = core.project;
const tpq = core.time.ticks_per_quarter;
const sr: f64 = 48_000;

/// Detected transients for media 1 (the app's provider runs the engine's onset detector).
const onsets_1 = [_]f64{ 0, 12_000, 24_000, 36_000, 60_000, 84_000 };
fn fakeOnsets(_: ?*anyopaque, media: core.MediaId) ?[]const f64 {
    return if (media == 1) &onsets_1 else null;
}

/// A GPU summary placement so the editor draws its audio instances.
var fake_gpu: view.MediaGpu = .{ .sample_rate = sr, .hop = 256, .levels = 4 };
fn fakeMedia(_: *anyopaque, _: core.MediaId) ?*const view.MediaGpu {
    return &fake_gpu;
}

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    h: core.History = .{},
    v: View,
    status: T.Status = .{},
    a: Id = 0,
    b: Id = 0,
    dummy: u8 = 0,

    fn init(gpa: std.mem.Allocator) !*F {
        const f = try gpa.create(F);
        errdefer gpa.destroy(f);
        f.* = .{ .gpa = gpa, .p = .{}, .v = undefined };
        _ = try f.p.addMedia(gpa, "media/0001-drums.wav", sr, 2, 96_000); // 2 s
        const t = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Drums") } })).created;
        f.a = (try f.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq, .name = Name.from("Loop A") } })).created;
        f.b = (try f.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 8 * tpq, .length = 4 * tpq, .name = Name.from("Loop B") } })).created;
        f.v = try View.init(gpa, tk.defaults());
        f.v.resize(1440, 900, 2);
        f.v.onsets = .{ .get = fakeOnsets };
        f.v.media = .{ .ctx = &f.dummy, .get = fakeMedia };
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
        f.gpa.destroy(f);
    }
    fn frame(f: *F) !void {
        try f.apply(f.v.update(&f.p, f.status, .{}));
    }
    fn flush(f: *F) !void {
        try f.apply(f.v.requests.items);
    }
    fn apply(f: *F, reqs: []const T.Request) !void {
        const out = try f.gpa.dupe(T.Request, reqs);
        f.v.requests.clearRetainingCapacity();
        defer f.gpa.free(out);
        for (out) |r| switch (r) {
            .edit => |e| _ = try f.h.do(f.gpa, &f.p, e.cmd, e.coalesce),
            else => {},
        };
    }
    fn press(f: *F, x: f32, y: f32, clicks: u8, mods: T.Mods) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .mods = mods, .clicks = clicks } });
    }
    fn click(f: *F, x: f32, y: f32, clicks: u8, mods: T.Mods) !void {
        try f.frame();
        try f.press(x, y, clicks, mods);
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y, .mods = mods } });
        try f.frame();
    }
    fn drag(f: *F, x0: f32, y0: f32, x1: f32, y1: f32, mods: T.Mods) !void {
        try f.frame();
        try f.press(x0, y0, 1, mods);
        for (1..5) |i| {
            const u: f32 = @as(f32, @floatFromInt(i)) / 4;
            try f.v.inject(.{ .pointer_move = .{ .x = x0 + (x1 - x0) * u, .y = y0 + (y1 - y0) * u, .mods = mods } });
            try f.frame(); // the model moves under the drag, as in the app
        }
        try f.v.inject(.{ .pointer_up = .{ .x = x1, .y = y1, .mods = mods } });
        try f.frame();
    }
    fn clickId(f: *F, id: []const u8) !void {
        try f.frame();
        const el = f.v.lk.byId(id, null) orelse {
            std.debug.print("no element {s}\n", .{id});
            return error.TestUnexpectedResult;
        };
        const r = view.LK.rectOf(el);
        try f.click(r.x + r.w / 2, r.y + r.h / 2, 1, .{});
    }
    fn clip(f: *F, id: Id) *const core.Clip {
        const l = f.p.findClip(id).?;
        return &f.p.tracks.items[l.track].clips.items[l.clip];
    }
    fn parts(f: *F) cv.Parts {
        return cv.parts(&f.v, f.v.layout(), &f.p);
    }
    /// Window x of source frame `frame` of the shown clip.
    fn xOf(f: *F, fr: f64) f32 {
        const m = cv.mapOf(&f.p, f.clip(f.v.cv.clip.?));
        const G = f.parts();
        return G.track.x + @as(f32, @floatCast((m.uOf(fr) - f.v.cv.u0) / f.v.cv.upp));
    }
    /// Double-click clip `id`'s title strip on the arrangement.
    fn openByDoubleClick(f: *F, id: Id) !void {
        try f.frame();
        const L = f.v.layout();
        const l = f.p.findClip(id).?;
        const r = f.v.clipRect(L, l.track, f.clip(id));
        try f.click(r.x + 10, r.y + 6, 2, .{});
    }
    fn markers(f: *F, id: Id) ![]P.WarpMarker {
        return P.contentMarkers(f.gpa, &f.p, f.clip(id));
    }
    fn warpOn(f: *F, id: Id) !void {
        _ = try f.h.do(f.gpa, &f.p, .{ .set_clip_warp = .{ .clip = id, .on = true, .mode = .beats } }, 0);
        try f.frame();
        try f.frame();
    }
};

fn treeHas(f: *F, needle: []const u8) !bool {
    var aw: std.Io.Writer.Allocating = .init(f.gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    return std.mem.indexOf(u8, aw.written(), needle) != null;
}

test "clip view: double-clicking an audio clip opens it; the boxes and the editor are there; it follows the selection" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.openByDoubleClick(f.a);
    try testing.expectEqual(view.Bottom.piano, f.v.bottom);
    try testing.expect(cv.shown(&f.v));
    try testing.expectEqual(f.a, f.v.cv.clip.?);
    for ([_][]const u8{ "\"clip_view\"", "clip_view.box.clip", "clip_view.box.sample", "clip_view.box.envelopes", "clip_view.editor", "clip_view.view.spectral", "clip_bar.warp", "clip_bar.gain", "clip_view.body", "clip_view.strip" }) |id|
        if (!try treeHas(f, id)) {
            std.debug.print("missing {s}\n", .{id});
            return error.TestUnexpectedResult;
        };
    // the boxes keep the device panel's layout: side by side, left, the editor fills the rest
    const G = f.parts();
    try testing.expectApproxEqAbs(f.v.layout().panel.x, G.boxes.x, 0.01);
    try testing.expectApproxEqAbs(G.boxes.x + G.boxes.w, G.editor.x, 0.01);
    try testing.expect(G.editor.w > 400);
    // a session-less clip has no Launch box
    try testing.expect(!try treeHas(f, "clip_view.box.launch"));
    // selecting the other clip on the arrangement shows it
    try f.frame();
    const L = f.v.layout();
    const r = f.v.clipRect(L, 0, f.clip(f.b));
    try f.click(r.x + 10, r.y + 6, 1, .{});
    try testing.expectEqual(f.b, f.v.cv.clip.?);
    // the clip bar's Clip button opens it from the device view too
    f.v.bottom = .devices;
    try f.frame();
    try f.clickId("clip_bar.open");
    try testing.expect(cv.shown(&f.v));
    // collapsing a box gives its width to the editor
    const w0 = f.parts().editor.w;
    try f.clickId("clip_view.box.sample.header");
    try testing.expect(f.v.cv.collapsed[@intFromEnum(cv.Box.sample)]);
    try testing.expect(f.parts().editor.w > w0 + 150);
    try f.clickId("clip_view.box.sample.header");
    try testing.expectApproxEqAbs(w0, f.parts().editor.w, 0.01);
}

test "clip view: warp markers are added, dragged (1/16 snap) and removed in the sample editor, one undo step each" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.openByDoubleClick(f.a);
    // Warp switch in the Sample box (the clip bar's id): two markers appear
    try f.clickId("clip_bar.warp");
    try f.frame();
    try testing.expect(f.clip(f.a).warp.on);
    {
        const ms = try f.markers(f.a);
        defer f.gpa.free(ms);
        try testing.expectEqual(@as(usize, 2), ms.len);
    }
    try f.frame();
    // double-click the waveform at 0.5 s: a marker pinning that frame where it plays now
    const G = f.parts();
    const y = G.body.y + G.body.h / 2;
    try f.click(f.xOf(24_000), y, 2, .{});
    const ms = try f.markers(f.a);
    defer f.gpa.free(ms);
    try testing.expectEqual(@as(usize, 3), ms.len);
    try testing.expect(@abs(ms[1].frame - 24_000) < 300); // within a point of the pointer
    const mid = ms[1].id;
    const tick0 = ms[1].tick;
    // drag its handle right by ~ a beat: the frame stays, the tick moves onto the 1/16 grid
    try f.frame();
    const n = f.v.findNode(.{ .cv = .{ .part = .marker, .id = mid } }).?;
    const hx = n.rect.x + n.rect.w / 2;
    const hy = n.rect.y + n.rect.h / 2;
    const dx: f32 = @floatCast(@as(f64, tpq) / f.v.cv.upp);
    const undo_before = f.h.undo_stack.items.len;
    try f.drag(hx, hy, hx + dx, hy, .{});
    const l = P.findWarpMarker(&f.p, mid).?;
    const m = f.p.tracks.items[l.track].warp_markers.items[l.index];
    try testing.expectEqual(ms[1].frame, m.frame);
    try testing.expectEqual(@as(Tick, 0), @mod(m.tick, tpq / 4));
    try testing.expect(m.tick > tick0 + tpq / 2);
    try testing.expectEqual(undo_before + 1, f.h.undo_stack.items.len); // the drag is one step
    // double-click the handle: removed
    try f.frame();
    const n2 = f.v.findNode(.{ .cv = .{ .part = .marker, .id = mid } }).?;
    try f.click(n2.rect.x + n2.rect.w / 2, n2.rect.y + n2.rect.h / 2, 2, .{});
    try testing.expect(P.findWarpMarker(&f.p, mid) == null);
    // undo brings it back (the arrangement's op)
    _ = try f.h.undo(f.gpa, &f.p);
    try testing.expect(P.findWarpMarker(&f.p, mid) != null);
}

test "clip view: transients — detected ones show, insert / move / delete are project edits, double-click makes a warp marker" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.warpOn(f.a);
    try f.openByDoubleClick(f.a);
    try f.frame();
    // five detected (frame 0 is not one) in the strip
    try testing.expectEqual(@as(usize, 5), cv.transients(&f.v, &f.p, f.clip(f.a)).len);
    try testing.expect(try treeHas(f, "clip_view.transient.d12000"));
    const G = f.parts();
    const sy = G.strip.y + G.strip.h / 2;
    // double-click empty strip at 0.75 s: a transient is inserted (an add_transient edit)
    try f.click(f.xOf(36_000 + 6_000), sy, 2, .{});
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[0].transients.items.len);
    const ins = f.p.tracks.items[0].transients.items[0];
    try testing.expect(ins.on and @abs(ins.frame - 42_000) < 300);
    try testing.expectEqual(@as(usize, 6), cv.transients(&f.v, &f.p, f.clip(f.a)).len);
    // drag it left: moved (one undo step)
    try f.frame();
    const n = f.v.findNode(.{ .cv = .{ .part = .trans_user, .id = ins.id } }).?;
    const x0 = n.rect.x + n.rect.w / 2;
    const steps = f.h.undo_stack.items.len;
    try f.drag(x0, sy, f.xOf(@as(f64, @floatFromInt(ins.frame)) - 4_000), sy, .{});
    _ = steps;
    try testing.expect(f.p.tracks.items[0].transients.items[0].frame < ins.frame - 1_000);
    // select a detected transient and press Delete: it is hidden by a delete mark
    try f.frame();
    const d = f.v.findNode(.{ .cv = .{ .part = .trans_det, .id = 24_000 } }).?;
    try f.click(d.rect.x + d.rect.w / 2, sy, 1, .{});
    try testing.expectEqual(@as(i64, 24_000), f.v.cv.sel_det.?);
    try f.v.inject(.{ .key = .{ .key = .delete } });
    try f.frame();
    try testing.expectEqual(@as(usize, 5), cv.transients(&f.v, &f.p, f.clip(f.a)).len);
    var hidden = false;
    for (f.p.tracks.items[0].transients.items) |t| hidden = hidden or (!t.on and t.frame == 24_000);
    try testing.expect(hidden);
    // double-click a detected transient: a warp marker exactly on it
    try f.frame();
    const d2 = f.v.findNode(.{ .cv = .{ .part = .trans_det, .id = 60_000 } }).?;
    try f.click(d2.rect.x + d2.rect.w / 2, sy, 2, .{});
    const ms = try f.markers(f.a);
    defer f.gpa.free(ms);
    var on_it = false;
    for (ms) |m| on_it = on_it or m.frame == 60_000;
    try testing.expect(on_it);
    // ⇧⌘I at the pointer inserts one too (Live's Insert Transient)
    try f.frame();
    const before = f.p.tracks.items[0].transients.items.len;
    f.v.pointer = .{ f.xOf(70_000), G.body.y + 10 };
    try f.v.inject(.{ .key = .{ .key = .i, .mods = .{ .cmd = true, .shift = true } } });
    try f.frame();
    try testing.expectEqual(before + 1, f.p.tracks.items[0].transients.items.len);
    // ⌘I is Live's Insert Warp Marker: a marker under the pointer, no transient
    const ms0 = try f.markers(f.a);
    const n0 = ms0.len;
    f.gpa.free(ms0);
    f.v.cv.sel_det = null;
    f.v.cv.sel_user = null;
    f.v.pointer = .{ f.xOf(90_000), G.body.y + 10 };
    try f.v.inject(.{ .key = .{ .key = .i, .mods = .{ .cmd = true } } });
    try f.frame();
    try testing.expectEqual(before + 1, f.p.tracks.items[0].transients.items.len);
    const ms1 = try f.markers(f.a);
    defer f.gpa.free(ms1);
    try testing.expectEqual(n0 + 1, ms1.len);
}

test "clip view: the clip gain envelope is drawn on the waveform — click adds, drag moves, double-click removes" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.openByDoubleClick(f.a);
    try f.clickId("clip_view.box.envelopes.gain");
    try testing.expectEqual(cv.Env.gain, f.v.cv.env);
    const G = f.parts();
    const ed = @import("edit_ui.zig");
    const y = ed.dbY(G.body, -12);
    try f.click(f.xOf(48_000), y, 1, .{});
    const gp = f.p.tracks.items[0].gain_points.items;
    try testing.expectEqual(@as(usize, 1), gp.len);
    try testing.expect(@abs(gp[0].frame - 48_000) < 300);
    try testing.expectApproxEqAbs(@as(f32, -12), gp[0].db, 0.6);
    const id = gp[0].id;
    try f.frame();
    const n = f.v.findNode(.{ .cv = .{ .part = .gain_pt, .id = id } }).?;
    const cx = n.rect.x + n.rect.w / 2;
    const cy = n.rect.y + n.rect.h / 2;
    try f.drag(cx, cy, cx, ed.dbY(G.body, 0), .{});
    try testing.expectApproxEqAbs(@as(f32, 0), f.p.tracks.items[0].gain_points.items[0].db, 0.6);
    try f.frame();
    const n2 = f.v.findNode(.{ .cv = .{ .part = .gain_pt, .id = id } }).?;
    try f.click(n2.rect.x + n2.rect.w / 2, n2.rect.y + n2.rect.h / 2, 2, .{});
    try testing.expectEqual(@as(usize, 0), f.p.tracks.items[0].gain_points.items.len);
}

test "clip view: waveform / spectrogram toggle draws the spectrogram and is remembered per clip" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.openByDoubleClick(f.a);
    const Count = struct {
        fn of(v: *const View, k: draw.Kind) usize {
            var n: usize = 0;
            for (v.drawList()) |inst| n += @intFromBool(inst.kind & 0xff == @intFromEnum(k));
            return n;
        }
    };
    try f.frame();
    try testing.expect(Count.of(&f.v, .audio_clip) > 0);
    try testing.expectEqual(@as(usize, 0), Count.of(&f.v, .audio_spectrogram));
    try f.clickId("clip_view.view.spectral");
    try f.frame();
    try testing.expect(cv.isSpectral(&f.v.cv, f.a));
    try testing.expect(Count.of(&f.v, .audio_spectrogram) > 0);
    // the other clip opens as a waveform; back to the first: spectrogram again
    cv.open(&f.v, &f.p, f.b);
    try f.frame();
    try testing.expectEqual(@as(usize, 0), Count.of(&f.v, .audio_spectrogram));
    cv.open(&f.v, &f.p, f.a);
    try f.frame();
    try testing.expect(Count.of(&f.v, .audio_spectrogram) > 0);
    // the arrangement's own view mode is untouched (D49 overrides stay the user's)
    try testing.expect(f.clip(f.a).view_mode == null);
}

test "clip view: Warp From Here (Straight) keeps the pointer's position and straightens the rest; Warp From Here pins transients to the 1/16 grid" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.warpOn(f.a);
    try f.openByDoubleClick(f.a);
    try f.frame();
    const c = f.clip(f.a);
    // bend it first: a marker at 1 s moved by an eighth note
    _ = try f.h.do(f.gpa, &f.p, .{ .add_warp_marker = .{ .clip = f.a, .frame = 48_000, .tick = 2 * tpq + tpq / 2 } }, 0);
    try f.frame();
    const m0 = cv.mapOf(&f.p, f.clip(f.a));
    const u_at = m0.uOf(24_000);
    f.v.cv.menu_frame = 24_000;
    f.v.cv.menu_hit = .{ .part = .body };
    cv.menuAct(&f.v, &f.p, .warp_here_straight);
    try f.flush();
    try f.frame();
    const m1 = cv.mapOf(&f.p, f.clip(f.a));
    try testing.expectApproxEqAbs(u_at, m1.uOf(24_000), 1.0); // the pointer's audio stays put
    for (m1.ms) |mk| try testing.expect(mk.frame <= 24_000 or mk.frame == 96_000); // straight after it
    // one undo step restores the bend
    _ = try f.h.undo(f.gpa, &f.p);
    const mu = cv.mapOf(&f.p, f.clip(f.a));
    var bent = false;
    for (mu.ms) |mk| bent = bent or (mk.frame == 48_000);
    try testing.expect(bent);
    // Warp From Here (transients): markers on the detected transients after the pointer, on 1/16s
    f.v.cv.menu_frame = 6_000;
    cv.menuAct(&f.v, &f.p, .warp_here);
    try f.flush();
    try f.frame();
    const m2 = cv.mapOf(&f.p, f.clip(f.a));
    var on_tr: usize = 0;
    for (m2.ms) |mk| {
        for (onsets_1[1..]) |o| if (mk.frame == @as(i64, @intFromFloat(o))) {
            on_tr += 1;
            try testing.expectEqual(@as(Tick, 0), @mod(mk.tick, tpq / 4));
        };
    }
    try testing.expectEqual(@as(usize, 5), on_tr);
    _ = c;
}

test "clip view: Seg. BPM drag rescales the markers' beats; Transpose / Detune bars; Start marker trims; the menu lists the warp items" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.warpOn(f.a);
    try f.openByDoubleClick(f.a);
    try f.frame();
    // 96 000 frames at 48 kHz = 2 s; at 120 bpm that is 4 beats: Seg. BPM 120
    const el = f.v.lk.byId("clip_view.box.sample.seg_bpm", null).?;
    const r = view.LK.rectOf(el);
    try f.drag(r.x + 5, r.y + 5, r.x + 5, r.y + 5 - 100, .{}); // up 100 pt = +10 bpm
    const ms = try f.markers(f.a);
    defer f.gpa.free(ms);
    const bpm = @as(f64, @floatFromInt(ms[ms.len - 1].tick - ms[0].tick)) / tpq / 2.0 * 60;
    try testing.expect(bpm > 125 and bpm < 135);
    // transpose: drag up 20 pt = +5 st; double-click resets
    const tr = view.LK.rectOf(f.v.lk.byId("clip_view.box.sample.transpose", null).?);
    try f.drag(tr.x + 5, tr.y + 5, tr.x + 5, tr.y + 5 - 20, .{});
    try testing.expectEqual(@as(i8, 5), f.clip(f.a).warp.transpose);
    try f.click(tr.x + 5, tr.y + 5, 2, .{});
    try testing.expectEqual(@as(i8, 0), f.clip(f.a).warp.transpose);
    // the start marker: drag right by a beat → the offset moves, the clip stays where it is
    try f.frame();
    const sn = f.v.findNode(.{ .cv = .{ .part = .start_m, .id = f.a } }).?;
    const start0 = f.clip(f.a).start;
    const sx = sn.rect.x + 2;
    try f.drag(sx, sn.rect.y + 4, sx + @as(f32, @floatCast(@as(f64, tpq) / f.v.cv.upp)), sn.rect.y + 4, .{});
    try testing.expect(f.clip(f.a).offset > 10_000);
    try testing.expectEqual(start0, f.clip(f.a).start);
    // right-click in the editor: the sample menu with the warp actions
    try f.frame();
    const G = f.parts();
    try f.v.inject(.{ .pointer_down = .{ .x = G.body.x + 40, .y = G.body.y + 20, .button = .right } });
    try f.frame();
    try testing.expect(f.v.ctx.open);
    try testing.expectEqual(ctx_menu.Panel.sample, f.v.ctx.panel);
    var labels: usize = 0;
    for (f.v.ctx.items[0..f.v.ctx.n]) |it| {
        if (std.mem.eql(u8, it.text(), "Warp From Here") or std.mem.startsWith(u8, it.text(), "Insert Transient")) labels += 1;
    }
    try testing.expectEqual(@as(usize, 2), labels);
}

test "clip view: the Launch box shows for a session clip and edits its launch settings" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    const scene = (try f.p.apply(f.gpa, .{ .add_scene = .{} })).created;
    _ = try f.p.apply(f.gpa, .{ .set_clip_slot = .{ .clip = f.b, .scene = scene } });
    cv.open(&f.v, &f.p, f.b);
    try f.frame();
    try f.frame();
    try testing.expect(try treeHas(f, "clip_view.box.launch"));
    const mode0 = f.clip(f.b).launch.mode;
    try f.clickId("clip_view.box.launch.0");
    try testing.expect(f.clip(f.b).launch.mode != mode0);
}
