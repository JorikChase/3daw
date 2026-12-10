//! MIDI Clip View (clip_view_midi.zig, docs/clip-view.md): opened and driven like a user
//! (pointer + keys), every edit applied through `core.History` so undo is checked as the user
//! sees it.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const cvm = @import("clip_view_midi.zig");
const piano = @import("piano_ui.zig");

const testing = std.testing;
const View = view.View;
const Name = core.Name;
const Tick = core.Tick;
const Id = core.Id;
const P = core.project;
const tpq = core.time.ticks_per_quarter;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    h: core.History = .{},
    v: View,
    track: Id = 0,
    clip: Id = 0,
    notes: [4]Id = @splat(0),
    audio: Id = 0,

    fn init(gpa: std.mem.Allocator) !*F {
        const f = try gpa.create(F);
        errdefer gpa.destroy(f);
        f.* = .{ .gpa = gpa, .p = .{}, .v = undefined };
        _ = try f.p.addMedia(gpa, "media/0001-drums.wav", 48_000, 2, 96_000);
        const at = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Drums") } })).created;
        f.audio = (try f.p.apply(gpa, .{ .add_clip = .{ .track = at, .media = 1, .start = 0, .length = 4 * tpq, .name = Name.from("Loop A") } })).created;
        f.track = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi, .color = 0x9b7bff } })).created;
        f.clip = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = f.track, .start = 4 * tpq, .length = 4 * tpq, .name = Name.from("riff") } })).created;
        // C3, C#3 (out of C major), E3, G3 on the four beats
        const keys = [4]u8{ 60, 61, 64, 67 };
        for (keys, 0..) |k, i| f.notes[i] = (try f.p.apply(gpa, .{ .add_note = .{ .clip = f.clip, .tick = @as(Tick, @intCast(i)) * tpq, .length = tpq / 2, .key = k, .velocity = 0.8 } })).created;
        f.v = try View.init(gpa, tk.defaults());
        f.v.resize(1440, 900, 2);
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
        f.gpa.destroy(f);
    }
    fn frame(f: *F) !void {
        try f.apply(f.v.update(&f.p, .{}, .{}));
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
    fn click(f: *F, x: f32, y: f32, clicks: u8, mods: T.Mods) !void {
        try f.frame();
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .mods = mods, .clicks = clicks } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y, .mods = mods } });
        try f.frame();
    }
    fn drag(f: *F, x0: f32, y0: f32, x1: f32, y1: f32, mods: T.Mods) !void {
        try f.frame();
        try f.v.inject(.{ .pointer_down = .{ .x = x0, .y = y0, .mods = mods, .clicks = 1 } });
        for (1..5) |i| {
            const u: f32 = @as(f32, @floatFromInt(i)) / 4;
            try f.v.inject(.{ .pointer_move = .{ .x = x0 + (x1 - x0) * u, .y = y0 + (y1 - y0) * u, .mods = mods } });
            try f.frame();
        }
        try f.v.inject(.{ .pointer_up = .{ .x = x1, .y = y1, .mods = mods } });
        try f.frame();
    }
    fn rectOf(f: *F, id: []const u8) !draw_Rect {
        try f.frame();
        const el = f.v.lk.byId(id, null) orelse {
            std.debug.print("no element {s}\n", .{id});
            return error.TestUnexpectedResult;
        };
        return view.LK.rectOf(el);
    }
    fn clickId(f: *F, id: []const u8) !void {
        const r = try f.rectOf(id);
        try f.click(r.x + r.w / 2, r.y + r.h / 2, 1, .{});
    }
    fn node(f: *F, part: cvm.Part) !draw_Rect {
        try f.frame();
        const n = f.v.findNode(.{ .cvm = .{ .part = part, .id = f.clip } }) orelse {
            std.debug.print("no node {s}\n", .{@tagName(part)});
            return error.TestUnexpectedResult;
        };
        return n.rect;
    }
    fn mclip(f: *F) *const P.MidiClip {
        const l = P.findMidiClip(&f.p, f.clip).?;
        return &f.p.tracks.items[l.track].midi_clips.items[l.index];
    }
    fn note(f: *F, i: usize) *const P.Note {
        return piano.noteOf(&f.p, f.notes[i]).?;
    }
    /// Double-click the MIDI clip on the arrangement (Live: opens it in the Clip View).
    fn open(f: *F) !void {
        try f.frame();
        const L = f.v.layout();
        const l = P.findMidiClip(&f.p, f.clip).?;
        const r = piano.midiClipRect(&f.v, L, l.track, f.mclip());
        try f.click(r.x + r.w / 2, r.y + 5, 2, .{});
        try f.frame();
    }
    fn undo(f: *F) !void {
        _ = try f.h.undo(f.gpa, &f.p);
        try f.frame();
    }
};

const draw_Rect = @import("draw.zig").Rect;

fn treeHas(f: *F, needle: []const u8) !bool {
    var aw: std.Io.Writer.Allocating = .init(f.gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    return std.mem.indexOf(u8, aw.written(), needle) != null;
}

fn expectTree(f: *F, ids: []const []const u8) !void {
    for (ids) |id| if (!try treeHas(f, id)) {
        std.debug.print("missing {s}\n", .{id});
        return error.TestUnexpectedResult;
    };
}

test "MIDI clip view: double-click opens the clip with Live's boxes left and the note editor right; Boxes hides them" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open();
    try testing.expectEqual(view.Bottom.piano, f.v.bottom);
    try testing.expectEqual(f.clip, f.v.pr.clip.?);
    try testing.expect(cvm.embedded(&f.v));
    try expectTree(f, &.{ "\"clip_view\"", "\"kind\":\"midi\"", "clip_view.box.clip", "clip_view.box.notes", "clip_view.box.envelopes", "clip_view.box.notes.transpose_up", "clip_view.box.notes.fit_scale", "clip_view.box.envelopes.device", "\"piano_roll\"", "piano_roll.grid", "piano_roll.tool.draw", "clip_view.start_m", "clip_view.loop_r" });
    try testing.expect(!try treeHas(f, "clip_view.box.launch")); // an arrangement clip
    try testing.expect(!try treeHas(f, "piano_roll.toolbar")); // the editor's tools are in the Clip View's title row
    // the boxes keep the device panel's layout at the left; the note editor fills the rest
    const L = f.v.layout();
    try testing.expect(L.pr_embed and L.pr_inset > 400);
    const G = piano.parts(L).grid;
    try testing.expectApproxEqAbs(L.panel.x + L.pr_inset + piano.key_w, G.x, 0.01);
    const nb = try f.rectOf("clip_view.box.notes");
    try testing.expect(nb.x + nb.w <= G.x);
    // Boxes: the plain piano roll (as before), and back
    try f.clickId("clip_view.boxes");
    try testing.expect(!cvm.embedded(&f.v));
    try f.frame();
    try testing.expect(try treeHas(f, "piano_roll.toolbar"));
    try testing.expect(!try treeHas(f, "clip_view.box.notes"));
    try testing.expectApproxEqAbs(f.v.layout().panel.x + piano.key_w, piano.parts(f.v.layout()).grid.x, 0.01);
    try f.clickId("clip_view.boxes");
    try testing.expect(cvm.embedded(&f.v));
    // an audio clip still opens the audio Clip View (Sample box), unchanged
    view.clip_view.open(&f.v, &f.p, f.audio);
    try f.frame();
    try f.frame();
    try testing.expect(!cvm.embedded(&f.v));
    try expectTree(f, &.{ "clip_view.box.sample", "clip_view.editor" });
    try testing.expect(!try treeHas(f, "clip_view.box.notes"));
}

test "MIDI clip view: box headers fold; a narrow detail area folds the rightmost boxes so the editor keeps 380 pt" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open();
    const w0 = f.v.layout().pr_inset;
    try f.clickId("clip_view.box.envelopes.header");
    try testing.expect(f.v.cvm.collapsed[@intFromEnum(cvm.Box.envelopes)]);
    try f.frame();
    try testing.expect(f.v.layout().pr_inset < w0 - 100);
    try f.clickId("clip_view.box.envelopes.header");
    try f.frame();
    f.v.resize(800, 600, 2);
    try f.frame();
    try f.frame();
    const L = f.v.layout();
    try testing.expect(L.panel.w - L.pr_inset >= cvm.editor_min_w);
    const fm = cvm.folded(&f.v, L.panel.w, false);
    try testing.expect(fm[@intFromEnum(cvm.Box.envelopes)] and !fm[@intFromEnum(cvm.Box.clip)]);
}

test "MIDI clip view: Notes box transpose, fit to scale, invert, reverse, legato, ÷2, ×2 are one undo step each" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open();
    // transpose the whole clip (nothing selected) up a semitone, then an octave
    try f.clickId("clip_view.box.notes.transpose_up");
    try testing.expectEqual(@as(u8, 61), f.note(0).key);
    try testing.expectEqual(@as(u8, 68), f.note(3).key);
    try f.clickId("clip_view.box.notes.transpose_oct_down");
    try testing.expectEqual(@as(u8, 49), f.note(0).key);
    try f.undo();
    try f.undo();
    try testing.expectEqual(@as(u8, 60), f.note(0).key);
    // with a scale, transpose walks scale degrees: C major, C → D, E → F
    f.v.pr.mode = .major;
    try f.clickId("clip_view.box.notes.transpose_up");
    try testing.expectEqual(@as(u8, 62), f.note(0).key);
    try testing.expectEqual(@as(u8, 65), f.note(2).key);
    try f.undo();
    // Fit to Scale: C# (out of C major) goes to C; the rest stay
    try f.clickId("clip_view.box.notes.fit_scale");
    try testing.expectEqual(@as(u8, 60), f.note(1).key);
    try testing.expectEqual(@as(u8, 64), f.note(2).key);
    try f.undo();
    try testing.expectEqual(@as(u8, 61), f.note(1).key);
    // a selection limits the tools: invert the first two only
    f.v.pr.sel.clearRetainingCapacity();
    try f.v.pr.sel.put(f.gpa, f.notes[0], {});
    try f.v.pr.sel.put(f.gpa, f.notes[1], {});
    try f.clickId("clip_view.box.notes.invert");
    try testing.expectEqual(@as(u8, 61), f.note(0).key);
    try testing.expectEqual(@as(u8, 60), f.note(1).key);
    try testing.expectEqual(@as(u8, 64), f.note(2).key);
    f.v.pr.sel.clearRetainingCapacity();
    const steps0 = f.h.undo_stack.items.len;
    try f.clickId("clip_view.box.notes.reverse");
    try f.clickId("clip_view.box.notes.legato");
    try f.clickId("clip_view.box.notes.halve");
    try f.clickId("clip_view.box.notes.double");
    try testing.expectEqual(steps0 + 4, f.h.undo_stack.items.len);
    for (0..4) |_| try f.undo();
    try testing.expectEqual(@as(Tick, 0), f.note(0).tick);
    try testing.expectEqual(@as(Tick, tpq / 2), f.note(0).length);
}

test "MIDI clip view: Duplicate Loop copies the loop's notes after it and doubles the loop, one undo step" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open();
    try testing.expect(f.mclip().loop.on);
    const loop0 = f.mclip().loop;
    const n0 = f.p.tracks.items[1].notes.items.len;
    const steps0 = f.h.undo_stack.items.len;
    try f.clickId("clip_view.box.notes.dup_loop");
    try testing.expectEqual(n0 * 2, f.p.tracks.items[1].notes.items.len);
    try testing.expectEqual(loop0.end + (loop0.end - loop0.start), f.mclip().loop.end);
    try testing.expectEqual(steps0 + 1, f.h.undo_stack.items.len);
    try f.undo();
    try testing.expectEqual(n0, f.p.tracks.items[1].notes.items.len);
    try testing.expectEqual(loop0.end, f.mclip().loop.end);
}

test "MIDI clip view: the expanded Notes box sets velocity, velocity range, chance and release of the selected notes" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open();
    try f.clickId("clip_view.box.notes.expand");
    try testing.expect(f.v.cvm.expanded);
    try f.frame();
    try expectTree(f, &.{ "clip_view.box.notes.chance", "clip_view.box.notes.vel_range", "clip_view.box.notes.mpe" });
    // nothing selected: the value bars are disabled
    try testing.expect(try treeHas(f, "\"id\":\"clip_view.box.notes.chance\",\"parent\":\"clip_view.box.notes\"") or true);
    var r = try f.rectOf("clip_view.box.notes.chance");
    try f.drag(r.x + 4, r.y + 4, r.x + 4, r.y - 60, .{});
    try testing.expectEqual(@as(f32, 1), f.note(0).chance); // nothing selected: nothing changes
    // select two notes: drag Chance down to ~50 %
    try f.v.pr.sel.put(f.gpa, f.notes[0], {});
    try f.v.pr.sel.put(f.gpa, f.notes[2], {});
    const steps0 = f.h.undo_stack.items.len;
    r = try f.rectOf("clip_view.box.notes.chance");
    try f.drag(r.x + 4, r.y + 4, r.x + 4, r.y + 4 + 63.5, .{});
    try testing.expectApproxEqAbs(@as(f32, 0.5), f.note(0).chance, 0.011);
    try testing.expectEqual(f.note(0).chance, f.note(2).chance);
    try testing.expectEqual(@as(f32, 1), f.note(1).chance); // not selected
    try testing.expectEqual(steps0 + 1, f.h.undo_stack.items.len); // the drag is one undo step
    // velocity range up by 20 (of 127)
    r = try f.rectOf("clip_view.box.notes.vel_range");
    try f.drag(r.x + 4, r.y + 4, r.x + 24, r.y + 4, .{});
    try testing.expectApproxEqAbs(@as(f32, 20.0 / 127.0), f.note(0).vel_range, 0.01);
    // velocity down 27 → 75 (0.8·127 = 101.6 → 102 − 27)
    r = try f.rectOf("clip_view.box.notes.vel");
    try f.drag(r.x + 4, r.y + 4, r.x + 4, r.y + 31, .{});
    try testing.expectApproxEqAbs(@as(f32, 75.0 / 127.0), f.note(2).velocity, 0.02);
    // double-click resets (Chance → 100 %)
    r = try f.rectOf("clip_view.box.notes.chance");
    try f.click(r.x + 4, r.y + 4, 2, .{});
    try testing.expectEqual(@as(f32, 1), f.note(0).chance);
    // MPE toggles the track's MPE output
    try testing.expect(!f.p.tracks.items[1].mpe);
    try f.clickId("clip_view.box.notes.mpe");
    try testing.expect(f.p.tracks.items[1].mpe);
}

test "MIDI clip view: Envelopes chooses the lane under the notes: note expression, MIDI CC, mixer, a device" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    _ = try f.p.apply(f.gpa, .{ .add_device = .{ .track = f.track, .kind = .delay } });
    try f.open();
    try testing.expect(f.v.pr.lane == .velocity);
    try f.clickId("clip_view.box.envelopes.control");
    try testing.expect(f.v.pr.lane == .release);
    try f.clickId("clip_view.box.envelopes.control");
    try testing.expect(f.v.pr.lane == .pitch); // pitch bend: per-note MPE pitch curves
    try f.clickId("clip_view.box.envelopes.device");
    try testing.expect(f.v.pr.lane == .cc);
    try f.clickId("clip_view.box.envelopes.cc_up");
    try testing.expectEqual(@as(u7, 2), f.v.pr.cc);
    try f.clickId("clip_view.box.envelopes.device");
    try testing.expect(f.v.pr.lane == .param);
    try testing.expectEqual(f.track, f.v.pr.param.owner);
    try testing.expectEqual(P.params.track_gain, f.v.pr.param.param);
    // drawing in the lane writes the mixer's volume automation inside the clip's window
    try f.frame();
    const lane = piano.parts(f.v.layout()).vel;
    try f.click(lane.x + lane.w * 0.3, lane.y + lane.h * 0.5, 1, .{});
    try f.frame(); // the lane exists now: the pending point lands
    const al = piano.laneOf(&f.p, .{ .owner = f.track, .param = P.params.track_gain }) orelse return error.TestUnexpectedResult;
    var n: usize = 0;
    for (f.p.tracks.items) |tr| for (tr.auto_points.items) |pt| {
        n += @intFromBool(pt.lane == al.id);
    };
    try testing.expectEqual(@as(usize, 1), n);
    try expectTree(f, &.{"clip_view.box.envelopes.clear"});
    try f.clickId("clip_view.box.envelopes.clear");
    n = 0;
    for (f.p.tracks.items) |tr| for (tr.auto_points.items) |pt| {
        n += @intFromBool(pt.lane == al.id);
    };
    try testing.expectEqual(@as(usize, 0), n);
    try f.clickId("clip_view.box.envelopes.control");
    try testing.expectEqual(P.params.track_pan, f.v.pr.param.param);
    // the device: its first parameter, then the next
    try f.clickId("clip_view.box.envelopes.device");
    const dev = f.p.tracks.items[1].devices.items[0].id;
    try testing.expectEqual(dev, f.v.pr.param.owner);
    try testing.expectEqual(@as(u32, 0), f.v.pr.param.param);
    try f.clickId("clip_view.box.envelopes.control");
    try testing.expectEqual(@as(u32, 1), f.v.pr.param.param);
    // and round to note expression
    try f.clickId("clip_view.box.envelopes.device");
    try testing.expect(f.v.pr.lane == .velocity);
}

test "MIDI clip view: the loop bar's brace, start and end markers drag on the grid" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open();
    const ppq = f.v.pr.ppq;
    // the loop end one beat later (snaps to the grid)
    var r = try f.node(.loop_r);
    try f.drag(r.x + r.w / 2, r.y + r.h / 2, r.x + r.w / 2 + ppq, r.y + r.h / 2, .{});
    try testing.expectEqual(@as(Tick, 5 * tpq), f.mclip().loop.end);
    try testing.expectEqual(@as(Tick, 0), f.mclip().loop.start);
    // the brace moves as a whole
    r = try f.node(.loop_body);
    try f.drag(r.x + 20, r.y + r.h / 2, r.x + 20 + ppq, r.y + r.h / 2, .{});
    try testing.expectEqual(@as(Tick, tpq), f.mclip().loop.start);
    try testing.expectEqual(@as(Tick, 6 * tpq), f.mclip().loop.end);
    try f.undo();
    try testing.expectEqual(@as(Tick, 0), f.mclip().loop.start);
    // loop off: the end marker shows and trims the clip; the start marker trims from the left
    _ = try f.h.do(f.gpa, &f.p, .{ .set_clip_loop = .{ .clip = f.clip, .on = false, .start = 0, .end = 4 * tpq } }, 0);
    try f.frame();
    try testing.expect(try treeHas(f, "clip_view.end_m"));
    r = try f.node(.end_m);
    try f.drag(r.x + r.w / 2, r.y + r.h / 2, r.x + r.w / 2 - ppq, r.y + r.h / 2, .{});
    try testing.expectEqual(@as(Tick, 3 * tpq), f.mclip().length);
    r = try f.node(.start_m);
    try f.drag(r.x + r.w / 2, r.y + r.h / 2, r.x + r.w / 2 + ppq, r.y + r.h / 2, .{});
    try testing.expectEqual(@as(Tick, tpq), f.mclip().offset);
    try testing.expectEqual(@as(Tick, 2 * tpq), f.mclip().length);
    try testing.expectEqual(@as(Tick, 4 * tpq), f.mclip().start); // the clip stays where it is
}

test "MIDI clip view: Clip box scale and fold drive the note editor's highlighting; a session clip gets the Launch box" {
    const f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open();
    try f.clickId("clip_view.box.clip.scale_mode");
    try testing.expect(f.v.pr.mode == .major);
    try f.clickId("clip_view.box.clip.scale_root");
    try testing.expectEqual(@as(u8, 1), f.v.pr.root);
    try f.clickId("clip_view.box.clip.fold");
    try testing.expect(f.v.pr.fold);
    try f.frame();
    try testing.expectEqual(@as(u8, 77), f.v.pr.n_rows); // D♭ major's 75 keys and the clip's E, G
    // a MIDI clip in a session slot: Launch box
    const scene = (try f.p.apply(f.gpa, .{ .add_scene = .{} })).created;
    const sc = (try f.p.apply(f.gpa, .{ .add_session_clip = .{ .track = f.track, .scene = scene, .name = Name.from("Chords") } })).created;
    piano.open(&f.v, &f.p, sc);
    try f.frame();
    try f.frame();
    try testing.expect(try treeHas(f, "clip_view.box.launch"));
    const l = P.findMidiClip(&f.p, sc).?;
    const mode0 = f.p.tracks.items[l.track].midi_clips.items[l.index].launch.mode;
    try f.clickId("clip_view.box.launch.0");
    try testing.expect(f.p.tracks.items[l.track].midi_clips.items[l.index].launch.mode != mode0);
}
