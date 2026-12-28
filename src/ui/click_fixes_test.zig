//! Headless tests for the click-through fixes (docs/tests/click-through/REPORT.md) and
//! D188–D190: the drag preview and drop-to-new-track, the Session slot drop, Esc in a guide,
//! Live's view buttons, the Edit menu, ⌘I / ⇧⌘M in the Session view.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const at = @import("area_tree.zig");
const sui = @import("session_ui.zig");
const drop = @import("drop_ui.zig");
const guide = @import("guide_ui.zig");
const lh = @import("live_hdr_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const S = core.project.session;

const sample_key: u64 = 500;

const Provider = struct {
    fn query(_: ?*anyopaque, _: []const u8, scope: T.PaletteScope, sink: *const T.PaletteSink) void {
        if (scope == .samples) sink.add(.{ .section = .sample, .key = sample_key, .title = "beat.wav" });
    }
    fn revision(_: ?*anyopaque) u64 {
        return 1;
    }
};

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    keys: core.Id = 0,
    vox: core.Id = 0,
    scenes: [3]core.Id = undefined,
    reqs: std.ArrayList(T.Request) = .empty,
    status: T.Status = .{},
    meters: [4]T.Meter = @splat(.{}),

    fn init(gpa: std.mem.Allocator) !*F {
        const f = try gpa.create(F);
        errdefer gpa.destroy(f);
        f.* = .{ .gpa = gpa, .p = .{}, .v = undefined };
        errdefer f.p.deinit(gpa);
        f.keys = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi } })).created;
        f.vox = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vox") } })).created;
        for (&f.scenes) |*s| s.* = (try f.p.apply(gpa, .{ .add_scene = .{} })).created;
        _ = try core.project.ensureMain(&f.p, gpa);
        f.v = try View.init(gpa, tk.defaults());
        errdefer f.v.deinit();
        f.v.resize(1512, 982, 2);
        av.setDirs(&f.v, "design/presets", null);
        av.openShipped(&f.v);
        _ = try av.openPreset(&f.v, "arrange_session");
        f.v.palette_provider = .{ .query_scoped = Provider.query, .revision = Provider.revision };
        try f.frame();
        try f.frame();
        return f;
    }
    fn deinit(f: *F) void {
        const gpa = f.gpa;
        f.reqs.deinit(gpa);
        f.v.deinit();
        f.p.deinit(gpa);
        gpa.destroy(f);
    }
    fn frame(f: *F) !void {
        f.status.meters = &f.meters;
        const reqs = f.v.update(&f.p, f.status, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => try f.reqs.append(f.gpa, r),
        };
    }
    fn ev(f: *F, e: T.Event) !void {
        try f.v.inject(e);
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.ev(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn center(f: *F, target: view.Target) ![2]f32 {
        const n = f.v.findNode(target) orelse return error.NotDrawn;
        return .{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
    }
    fn click(f: *F, target: view.Target) !void {
        const c = try f.center(target);
        try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
        try f.ev(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
        try f.frame();
    }
    fn mainEditor(f: *F) at.Editor {
        return av.mainView(&f.v).?;
    }
    fn tree(f: *F) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(f.gpa);
        errdefer aw.deinit();
        try f.v.writeTree(&aw.writer, &f.p, .{});
        return aw.toOwnedSlice();
    }
    /// The sample's row in the browser list (added if the browser area does not list it).
    fn sampleIdx(f: *F) !u32 {
        const b = &f.v.ws.browser;
        for (b.items.items, 0..) |it, k| if (it.section == .sample and it.key == sample_key) return @intCast(k);
        try b.items.append(f.gpa, .{ .folder = 3, .section = .sample, .key = sample_key, .title = "beat.wav", .detail = "" });
        return @intCast(b.items.items.len - 1);
    }
    /// Press on the browser row, move to (x, y) past the drag threshold; no release.
    fn dragTo(f: *F, x: f32, y: f32) !void {
        const idx = try f.sampleIdx();
        f.v.drag = .{ .browser_item = .{ .idx = idx, .x0 = 20, .y0 = 300, .dragging = false } };
        try f.ev(.{ .pointer_move = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn release(f: *F, x: f32, y: f32) !void {
        try f.ev(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn countReq(f: *F, tag: std.meta.Tag(T.Request)) usize {
        var n: usize = 0;
        for (f.reqs.items) |r| if (r == tag) {
            n += 1;
        };
        return n;
    }
    fn lastReq(f: *F, comptime tag: std.meta.Tag(T.Request)) ?@FieldType(T.Request, @tagName(tag)) {
        var i = f.reqs.items.len;
        while (i > 0) {
            i -= 1;
            if (f.reqs.items[i] == tag) return @field(f.reqs.items[i], @tagName(tag));
        }
        return null;
    }
};

// ------------------------------------------------------------------ D189

test "D189: a new set has 8 empty scenes" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    try core.project.addStarterTracks(&p, gpa);
    try testing.expectEqual(@as(usize, 8), p.scenes.items.len);
    for (p.scenes.items) |sc| for (p.tracks.items, 0..) |_, ti| try testing.expectEqual(core.project.none, S.slotClipId(&p, ti, sc.id));
}

// ------------------------------------------------------------------ view buttons

test "click-through 1: Live's view buttons switch Arrangement ⇄ Session by mouse" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try testing.expectEqual(at.Editor.arrangement, f.mainEditor());
    const lv = @import("live_ui.zig");
    try f.click(.{ .live = .{ .kind = lv.Kind.view_sess, .id = 0, .k = 0 } });
    try testing.expectEqual(at.Editor.session, f.mainEditor());
    try testing.expect(sui.visible(&f.v));
    const t = try f.tree();
    defer f.gpa.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "\"id\":\"transport.view_sess\"") != null);
    try testing.expect(std.mem.indexOf(u8, t, "\"id\":\"transport.view_arr\"") != null);
    try f.click(.{ .live = .{ .kind = lv.Kind.view_arr, .id = 0, .k = 0 } });
    try testing.expectEqual(at.Editor.arrangement, f.mainEditor());
}

// ------------------------------------------------------------------ Edit menu

test "click-through 5: the Edit menu sits right of File and runs Undo / Redo like ⌘Z / ⇧⌘Z" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    const file = f.v.findNode(.file_button).?.rect;
    const edit = f.v.findNode(.edit_button).?.rect;
    try testing.expect(edit.x >= file.x + file.w);
    try f.click(.edit_button);
    try testing.expect(f.v.ctx.open);
    try testing.expectEqual(@import("ctx_menu.zig").Panel.edit, f.v.ctx.panel);
    try testing.expectEqual(@as(usize, 8), f.v.ctx.n); // no Report entry in a top-bar menu
    try testing.expectEqualStrings("Undo  \u{2318}Z", f.v.ctx.items[0].text());
    f.reqs.clearRetainingCapacity();
    try f.key(.down, .{}); // Undo
    try f.key(.enter, .{});
    try testing.expect(!f.v.ctx.open);
    try testing.expectEqual(@as(usize, 1), f.countReq(.undo));
    try f.click(.edit_button);
    try f.key(.down, .{});
    try f.key(.down, .{}); // Redo
    try f.key(.enter, .{});
    try testing.expectEqual(@as(usize, 1), f.countReq(.redo));
    const t = try f.tree();
    defer f.gpa.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "\"id\":\"transport.edit\"") != null);
}

// ------------------------------------------------------------------ Session keys

test "click-through 4: ⌘I inserts a scene below the selected one, ⇧⌘M a MIDI clip in the selected slot" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.key(.tab, .{}); // Session
    try testing.expectEqual(at.Editor.session, f.mainEditor());
    const ki = f.p.trackIndex(f.keys).?;
    try f.click(.{ .sess_slot = sui.pack(ki, 0) });
    try f.key(.i, .{ .cmd = true });
    try testing.expectEqual(@as(usize, 4), f.p.scenes.items.len);
    try testing.expectEqual(f.scenes[0], f.p.scenes.items[0].id); // below the selected scene
    try testing.expectEqual(f.scenes[1], f.p.scenes.items[2].id);
    try testing.expectEqual(sui.pack(ki, 1), f.v.sess.sel_slot); // the new scene's slot
    // ⇧⌘M: a one-bar MIDI clip in that slot, selected (⏎ launches it)
    try f.key(.m, .{ .cmd = true, .shift = true });
    try f.frame();
    const cid = S.slotClipId(&f.p, ki, f.p.scenes.items[1].id);
    try testing.expect(cid != core.project.none);
    try testing.expectEqual(cid, f.v.sess.sel);
    const ml = core.project.findMidiClip(&f.p, cid).?;
    try testing.expectEqual(tpq * 4, f.p.tracks.items[ml.track].midi_clips.items[ml.index].length);
    // a taken slot: nothing more
    try f.key(.m, .{ .cmd = true, .shift = true });
    var n: usize = 0;
    for (f.p.tracks.items[ki].midi_clips.items) |_| n += 1;
    try testing.expectEqual(@as(usize, 1), n);
    // a double-click on an empty MIDI slot makes a clip and selects it too (⏎ launches it)
    const s2 = try f.center(.{ .sess_slot = sui.pack(ki, 2) });
    try f.ev(.{ .pointer_down = .{ .x = s2[0], .y = s2[1], .clicks = 1 } });
    try f.ev(.{ .pointer_up = .{ .x = s2[0], .y = s2[1] } });
    try f.ev(.{ .pointer_down = .{ .x = s2[0], .y = s2[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = s2[0], .y = s2[1] } });
    try f.frame();
    try f.frame();
    const c2 = S.slotClipId(&f.p, ki, f.p.scenes.items[2].id);
    try testing.expect(c2 != core.project.none);
    try testing.expectEqual(c2, f.v.sess.sel);
    f.reqs.clearRetainingCapacity();
    try f.key(.enter, .{});
    var launched = false;
    for (f.reqs.items) |r| if (r == .session and r.session == .launch) {
        launched = launched or r.session.launch.clip == c2;
    };
    try testing.expect(launched);
    // an audio track's slot: no MIDI clip
    try f.click(.{ .sess_slot = sui.pack(f.p.trackIndex(f.vox).?, 0) });
    try f.key(.m, .{ .cmd = true, .shift = true });
    try testing.expectEqual(@as(usize, 0), f.p.tracks.items[f.p.trackIndex(f.vox).?].midi_clips.items.len);
}

// ------------------------------------------------------------------ D190

test "D190: Esc leaves a guide; a step that uses Esc gets the first one" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    const g = guide.indexOf(&f.v, "report").?;
    guide.start(&f.v, g, 0);
    try f.frame();
    try testing.expect(f.v.guide.active);
    try f.key(.escape, .{});
    try testing.expect(!f.v.guide.active); // left, the place kept (the ? menu resumes)
    try testing.expect(f.v.guide.resume_len > 0);
    // the last step ("Press Esc to close the menu") uses Esc: the first Esc is the step's
    const last: u16 = @intCast(guide.guides(&f.v)[g].steps.len - 1);
    guide.start(&f.v, g, last);
    try f.key(.escape, .{});
    try testing.expect(f.v.guide.active);
    try f.key(.escape, .{});
    try testing.expect(!f.v.guide.active);
}

// ------------------------------------------------------------------ D188

test "D188: a dragged sample shows its clip on the lane under the pointer, snapped, with its length and waveform" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    const L = f.v.layout();
    const vi = f.p.trackIndex(f.vox).?;
    const row = f.v.trackRow(L, vi);
    const x = f.v.tickToX(L, 4 * tpq) + 3; // just past beat 5: snaps back to it
    try f.dragTo(x, row.y + row.h / 2);
    try testing.expectEqual(@as(usize, 1), f.countReq(.drag_peek));
    try testing.expectEqual(sample_key, f.lastReq(.drag_peek).?.key);
    // before the app answers: one bar, the name only
    var w = drop.current(&f.v, L, &f.p);
    try testing.expect(w == .lane);
    try testing.expectEqual(vi, w.lane.ti);
    try testing.expectEqual(drop.lengthTicks(&f.v, &f.p), tpq * 4);
    // the app's answer: 2 s at 120 BPM = 4 beats, with a waveform
    const peaks = [_]f32{ 0.1, 0.9, 0.5, 0.2 };
    drop.setPeek(&f.v, sample_key, 96_000, 48_000, &peaks);
    try f.frame();
    w = drop.current(&f.v, L, &f.p);
    try testing.expectEqual(@as(core.Tick, 4 * tpq), w.lane.at);
    try testing.expectEqual(@as(core.Tick, 4 * tpq), drop.lengthTicks(&f.v, &f.p));
    const t = try f.tree();
    defer f.gpa.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "\"id\":\"drop.preview\"") != null);
    try testing.expect(std.mem.indexOf(u8, t, "\"kind\":\"lane\"") != null);
    try testing.expect(std.mem.indexOf(u8, t, "\"waveform\":true") != null);
    // let go: onto that track at beat 5
    try f.release(x, row.y + row.h / 2);
    const d = f.lastReq(.palette_drop).?;
    try testing.expectEqual(f.vox, d.track.?);
    try testing.expectEqual(@as(core.Tick, 4 * tpq), d.at);
}

test "D188: below the last track a ghost lane appears; letting go there makes the track, elsewhere nothing" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    const L = f.v.layout();
    const vi = f.p.trackIndex(f.vox).?;
    const below = f.v.trackRow(L, vi).y + f.v.trackRow(L, vi).h + 10;
    const x = L.lanes.x + 40;
    try f.dragTo(x, below);
    const w = drop.current(&f.v, L, &f.p);
    try testing.expect(w == .new_lane);
    const t = try f.tree();
    defer f.gpa.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "\"kind\":\"new_lane\"") != null);
    const n_tracks = f.p.tracks.items.len;
    // Esc cancels: nothing lands, no request, no track
    try f.key(.escape, .{});
    try testing.expect(f.v.drag == .none);
    try f.release(x, below);
    try testing.expectEqual(@as(usize, 0), f.countReq(.palette_drop));
    try testing.expectEqual(n_tracks, f.p.tracks.items.len);
    // dragged out of the lanes (over the track headers) and let go: nothing
    try f.dragTo(x, below);
    const hx = if (L.hdr_right) L.headers.x + 10 else L.arr.x + 10;
    try f.ev(.{ .pointer_move = .{ .x = hx, .y = below } });
    try f.frame();
    try testing.expect(drop.current(&f.v, L, &f.p) == .none);
    try f.release(hx, below);
    try testing.expectEqual(@as(usize, 0), f.countReq(.palette_drop));
    // let go on the ghost lane: a drop with no track = the new track (the app makes it)
    try f.dragTo(x, below);
    try f.release(x, below);
    try testing.expectEqual(@as(usize, 1), f.countReq(.palette_drop));
    try testing.expect(f.lastReq(.palette_drop).?.track == null);
    // over the docked Main: nothing
    if (f.v.lh.docking) {
        const mi = core.project.mainIndex(&f.p).?;
        const mr = f.v.trackRow(L, mi);
        try f.dragTo(x, mr.y + mr.h / 2);
        try testing.expect(drop.current(&f.v, L, &f.p) == .none);
        try f.release(x, mr.y + mr.h / 2);
        try testing.expectEqual(@as(usize, 1), f.countReq(.palette_drop));
    }
}

test "D188 / click-through 2: a sample dragged onto a Session slot shows there and lands there; right of the last track, a new track" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.key(.tab, .{}); // Session
    const vi = f.p.trackIndex(f.vox).?;
    const ki = f.p.trackIndex(f.keys).?;
    const slot = try f.center(.{ .sess_slot = sui.pack(vi, 1) });
    try f.dragTo(slot[0], slot[1]);
    const L = f.v.layout();
    const w = drop.current(&f.v, L, &f.p);
    try testing.expect(w == .slot);
    try testing.expectEqual(vi, w.slot.ti);
    try testing.expectEqual(@as(usize, 1), w.slot.si);
    try f.release(slot[0], slot[1]);
    const d = f.lastReq(.slot_drop).?;
    try testing.expectEqual(f.vox, d.track.?);
    try testing.expectEqual(f.scenes[1], d.scene);
    try testing.expectEqual(sample_key, d.key);
    try testing.expectEqual(sui.pack(vi, 1), f.v.sess.sel_slot);
    // a MIDI track's slot does not take an audio file
    const ks = try f.center(.{ .sess_slot = sui.pack(ki, 1) });
    try f.dragTo(ks[0], ks[1]);
    try testing.expect(drop.current(&f.v, L, &f.p) == .none);
    try f.release(ks[0], ks[1]);
    try testing.expectEqual(@as(usize, 1), f.countReq(.slot_drop));
    // right of the last column: a ghost column, the drop asks for a new track
    const nx = slot[0] + f.v.sess.sw + 1;
    try f.dragTo(nx, slot[1]);
    const g = drop.current(&f.v, L, &f.p);
    try testing.expect(g == .new_col);
    try f.release(nx, slot[1]);
    try testing.expectEqual(@as(usize, 2), f.countReq(.slot_drop));
    try testing.expect(f.lastReq(.slot_drop).?.track == null);
    try testing.expectEqual(f.scenes[1], f.lastReq(.slot_drop).?.scene);
}

test "a track picked in the header or the mixer is what S acts on, not a clip selected elsewhere" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const c = (try f.p.apply(f.gpa, .{ .add_midi_clip = .{ .track = f.keys, .start = 0, .length = core.time.bars(1, 4) } })).created;
    try f.frame();
    @import("arrsel_ui.zig").selectClip(&f.v, &f.p, c);
    try f.frame();
    try testing.expect(f.v.arr.on);
    const h = f.v.findNode(.{ .track_header = f.vox }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = h.x + 40, .y = h.y + 8 } });
    try f.ev(.{ .pointer_up = .{ .x = h.x + 40, .y = h.y + 8 } });
    try f.frame();
    try testing.expectEqual(f.vox, f.v.sel_track.?);
    try testing.expect(!f.v.arr.on);
    try f.key(.s, .{});
    try testing.expect(f.p.tracks.items[f.p.trackIndex(f.vox).?].solo);
    try testing.expect(!f.p.tracks.items[f.p.trackIndex(f.keys).?].solo);
}

test "a new MIDI track is selected; ⇧⌘M without a range asks for one bar in free space on it" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    f.v.sel_track = f.vox;
    try f.key(.t, .{ .cmd = true, .shift = true });
    try f.frame();
    const id = f.v.sel_track.?;
    const tr = &f.p.tracks.items[f.p.trackIndex(id).?];
    try testing.expect(id != f.vox and tr.kind == .midi);
    try testing.expect(f.p.tracks.items[f.p.tracks.items.len - 1].role == .main); // before Main
    const bar = core.time.bars(1, f.p.beats_per_bar);
    try f.key(.m, .{ .cmd = true, .shift = true });
    const a = f.lastReq(.arrange).?;
    try testing.expect(a.op == .insert_midi_clip);
    try testing.expectEqual(@as(core.Tick, 0), a.range.start);
    try testing.expectEqual(bar, a.range.end);
    // that bar is taken: the next one goes after it (the new clip's editor had the keys)
    _ = try f.p.apply(f.gpa, .{ .add_midi_clip = .{ .track = id, .start = 0, .length = bar } });
    try f.frame();
    av.tree(&f.v).focus = av.tree(&f.v).find("main").?;
    f.v.arr.on = false;
    try f.key(.m, .{ .cmd = true, .shift = true });
    try testing.expectEqual(bar, f.lastReq(.arrange).?.range.start);
    // an audio track: says so, adds nothing
    const n = f.countReq(.arrange);
    f.v.sel_track = f.vox;
    try f.key(.m, .{ .cmd = true, .shift = true });
    try testing.expectEqual(n, f.countReq(.arrange));
}

test "Mastering selects Main and the next preset goes back to the track before it; every mixer control has a name" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    f.v.sel_track = f.vox;
    try f.key(.digit4, .{ .ctrl = true, .alt = true });
    try f.frame();
    try testing.expectEqual(core.project.TrackRole.main, f.p.tracks.items[f.p.trackIndex(f.v.sel_track.?).?].role);
    try f.key(.digit3, .{ .ctrl = true, .alt = true });
    try f.frame();
    try testing.expectEqual(f.vox, f.v.sel_track.?);
    const js = try f.tree();
    defer f.gpa.free(js);
    for ([_][]const u8{ "title", "mute", "solo", "pan", "width", "gain", "fader", "insert_add" }) |part| {
        var b: [64]u8 = undefined;
        const id = try std.fmt.bufPrint(&b, "\"mixer.track.{d}.{s}\"", .{ f.vox, part });
        try testing.expect(std.mem.indexOf(u8, js, id) != null);
    }
}

test "the keys come back to the timeline: after a preset switch, and with Esc in the browser" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const sel = @import("arrsel_ui.zig");
    _ = try av.apply(&f.v, av.tree(&f.v).find("browser").?, .focus);
    try testing.expect(sel.keyPanel(&f.v) == .browser);
    try f.key(.escape, .{});
    try testing.expect(sel.keyPanel(&f.v) == .arrangement);
    _ = try av.apply(&f.v, av.tree(&f.v).find("browser").?, .focus);
    try f.key(.digit2, .{ .ctrl = true, .alt = true });
    try testing.expect(sel.keyPanel(&f.v) == .arrangement);
    // a small window: the step sequencer gives way before the timeline does
    f.v.resize(1024, 640, 2);
    try f.frame();
    try f.frame();
    try testing.expect(f.v.layout().arr.h >= 100);
}

test "Missing plug-ins: the note speaks of silent clips only when audio files are missing" {
    const note = @import("missing_ui.zig").note;
    var buf: [192]u8 = undefined;
    try testing.expectEqualStrings("1 plug-in is not installed: it passes audio through and keeps its settings.", note(&buf, 0, 1));
    try testing.expectEqualStrings("3 plug-ins are not installed: they pass audio through and keep their settings.", note(&buf, 0, 3));
    try testing.expectEqualStrings("Their clips play silence until found. 12 plug-ins are not installed: they pass audio through and keep their settings.", note(&buf, 2, 12));
    try testing.expectEqualStrings("Their clips play silence until found. Found files are copied into the project.", note(&buf, 2, 0));
}
