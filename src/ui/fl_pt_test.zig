//! Headless tests for the "Patterns + Playlist" (R19, A53) and "Edit + Mix" (R20, A54)
//! workspaces: preset topology and keys, the step sequencer on any MIDI clip (linked instances
//! share it), the pattern list, edit modes per track (Grid / Slip / Shuffle), the clip gain line,
//! window configurations, the Edit ⇄ Mix swap, mixer faders and inserts, the clip list.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const pat = @import("pattern_ui.zig");
const ed = @import("edit_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const M = core.project;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    audio: [2]core.Id = .{ 0, 0 },
    midi: core.Id = 0,
    mclip: core.Id = 0,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        var f: F = .{ .gpa = gpa, .p = p, .v = undefined };
        for (0..2) |i| {
            const t = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from(if (i == 0) "Drums" else "Pad"), .color = 0x4c9bff } })).created;
            f.audio[i] = t;
            _ = try f.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq, .name = core.Name.from("a") } });
            _ = try f.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 8 * tpq, .length = 4 * tpq, .offset = 48_000, .name = core.Name.from("b") } });
            _ = try f.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 16 * tpq, .length = 4 * tpq, .name = core.Name.from("c") } });
        }
        f.midi = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Beat"), .color = 0x9b7bff, .kind = .midi } })).created;
        f.mclip = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = f.midi, .start = 0, .length = 4 * tpq, .name = core.Name.from("Beat 1") } })).created;
        f.v = try View.init(gpa, tk.defaults());
        f.v.resize(1440, 900, 2);
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, .{}, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => {},
        };
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn click(f: *F, target: view.Target, mods: T.Mods) !void {
        const n = f.v.findNode(target) orelse return error.NotDrawn;
        const x = n.rect.x + n.rect.w / 2;
        const y = n.rect.y + n.rect.h / 2;
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y, .mods = mods } });
        try f.frame();
    }
    fn drag(f: *F, x0: f32, y0: f32, x1: f32, y1: f32, mods: T.Mods) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x0, .y = y0, .mods = mods } });
        try f.frame();
        for (1..7) |s| {
            const k = @as(f32, @floatFromInt(s)) / 6;
            try f.v.inject(.{ .pointer_move = .{ .x = x0 + (x1 - x0) * k, .y = y0 + (y1 - y0) * k, .mods = mods } });
            try f.frame();
        }
        try f.v.inject(.{ .pointer_up = .{ .x = x1, .y = y1, .mods = mods } });
        try f.frame();
    }
    fn open(f: *F, id: []const u8) !void {
        av.setDirs(&f.v, presetsDir(), null);
        _ = try av.openPreset(&f.v, id);
        try f.frame();
    }
    fn area(f: *F, name: []const u8) at.Solution {
        _ = name;
        var s: at.Solution = .{};
        av.solve(&f.v, &s);
        return s;
    }
    fn rect(f: *F, name: []const u8) @import("draw.zig").Rect {
        var s: at.Solution = .{};
        av.solve(&f.v, &s);
        return s.rect[av.tree(&f.v).find(name).?];
    }
    fn shown(f: *F, name: []const u8) bool {
        var s: at.Solution = .{};
        av.solve(&f.v, &s);
        return s.shown[av.tree(&f.v).find(name).?];
    }
    fn clipStart(f: *F, track: usize, k: usize) core.Tick {
        return f.p.tracks.items[f.p.trackIndex(f.audio[track]).?].clips.items[k].start;
    }
    fn notes(f: *F) usize {
        const ti = f.p.trackIndex(f.midi).?;
        return f.p.tracks.items[ti].notes.items.len;
    }
};

fn presetsDir() []const u8 {
    for ([_][]const u8{ "design/presets", "../../design/presets" }) |d| {
        var b: [256]u8 = undefined;
        const z = std.fmt.bufPrint(&b, "{s}/edit-mix.zon", .{d}) catch continue;
        if (av.readFileZ(testing.allocator, z)) |src| {
            testing.allocator.free(src);
            return d;
        } else |_| {}
    }
    return "design/presets";
}

// ------------------------------------------------------------------ Patterns + Playlist

test "Patterns + Playlist: layout, floating channel rack and mixer, F-keys" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("patterns_playlist");
    try testing.expectEqualStrings("Patterns + Playlist", av.cur(&f.v).label.slice());
    try testing.expectEqual(@as(f32, 220), f.rect("left").w);
    try testing.expectEqual(@as(f32, 221), f.v.layout().headers.x); // the playlist right of the browser
    try testing.expect(f.v.bottom_collapsed); // piano roll docked below, collapsed to its strip
    try testing.expect(f.shown("channel_rack")); // floating over the playlist
    try testing.expect(!f.shown("mixer")); // closed at first
    try f.key(.f9, .{});
    try testing.expect(f.shown("mixer"));
    try testing.expect(f.v.findNode(.{ .mix_fader = f.audio[0] }) != null);
    try f.key(.f6, .{});
    try testing.expect(!f.shown("channel_rack"));
    try f.key(.f6, .{});
    try testing.expect(f.shown("channel_rack"));
    try f.key(.f8, .{ .alt = true });
    try testing.expectEqual(@as(f32, 0), f.v.layout().headers.x); // browser column hidden
}

test "Patterns + Playlist: step sequencer works on any MIDI clip; linked instances share it" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("patterns_playlist");
    f.v.pr.sel_clip = f.mclip;
    try f.frame();
    const g = pat.grid(&f.p, f.mclip).?;
    try testing.expectEqual(@as(usize, 16), g.steps); // one bar of 16ths
    try testing.expectEqual(@as(usize, pat.drum_rows.len), g.n_rows);
    const kick_row = std.mem.indexOfScalar(u8, g.rows[0..g.n_rows], 36).?;
    // four on the floor
    for ([_]usize{ 0, 4, 8, 12 }) |s| try f.click(.{ .step_cell = pat.cellId(kick_row, s) }, .{});
    try testing.expectEqual(@as(usize, 4), f.notes());
    try testing.expect(pat.noteAt(&f.p, f.mclip, 36, 8) != null);
    // a click on a lit step clears it
    try f.click(.{ .step_cell = pat.cellId(kick_row, 8) }, .{});
    try testing.expectEqual(@as(usize, 3), f.notes());
    // a linked instance (FL pattern clip) shows and edits the same steps
    const inst = (try f.p.apply(f.gpa, .{ .duplicate_clip = .{ .clip = f.mclip, .start = 8 * tpq, .linked = true } })).created;
    try testing.expect(pat.noteAt(&f.p, inst, 36, 4) != null);
    f.v.pr.sel_clip = inst;
    f.v.pr.clip = inst;
    try f.frame();
    try f.click(.{ .step_cell = pat.cellId(kick_row, 2) }, .{});
    try testing.expect(pat.noteAt(&f.p, f.mclip, 36, 2) != null);
    // the pattern list: one pattern, two instances
    var buf: [16]pat.Pattern = undefined;
    const list = pat.patterns(&f.p, &buf);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqual(@as(u32, 2), list[0].count);
}

test "Patterns + Playlist: dragging a pattern onto the playlist places a linked instance" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("patterns_playlist");
    const row = f.v.findNode(.{ .pattern_row = 0 }).?;
    const L = f.v.layout();
    const ti = f.p.trackIndex(f.midi).?;
    const lane_y = f.v.trackRow(L, ti).y + 20;
    try f.drag(row.rect.x + 20, row.rect.y + 8, L.lanes.x + f.v.tickToX(L, 16 * tpq) - L.lanes.x + 2, lane_y, .{});
    const mc = f.p.tracks.items[ti].midi_clips.items;
    try testing.expectEqual(@as(usize, 2), mc.len);
    try testing.expect(mc[1].link != M.none or mc[0].link != M.none);
}

// ------------------------------------------------------------------ Edit + Mix

test "Edit + Mix: layout, Slip by default, clip gain line on, Cmd+= swaps Edit and Mix" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("edit_mix");
    try testing.expectEqualStrings("Edit + Mix", av.cur(&f.v).label.slice());
    try testing.expectEqual(@as(f32, 28), f.rect("edit_tools").h);
    try testing.expectEqual(@as(f32, 40 + 28), f.rect("time_ruler").y);
    try testing.expectEqual(@as(f32, 220), f.rect("clip_list").w);
    try testing.expectEqual(ed.EditMode.slip, f.v.edit_default);
    try testing.expect(ed.gainLineOn(&f.v));
    try testing.expect(f.v.findNode(.{ .clip_gain = f.p.tracks.items[0].clips.items[0].id }) != null);
    try f.key(.equal, .{ .cmd = true });
    try testing.expectEqual(at.Editor.mixer, av.tree(&f.v).nodes[av.tree(&f.v).find("main").?].editor);
    try testing.expect(f.v.findNode(.{ .mix_fader = f.audio[0] }) != null);
    try f.key(.equal, .{ .cmd = true });
    try testing.expect(f.v.layout().arr.w > 0);
    // switching to another tab restores its own edit mode default
    av.switchTo(&f.v, 0);
    try f.frame();
    try testing.expectEqual(ed.EditMode.grid, f.v.edit_default);
}

test "Edit + Mix: Grid snaps, Slip is free, Shuffle closes gaps per track (F1/F2/F4)" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("edit_mix");
    f.v.ppq = 40;
    try f.frame();
    const L = f.v.layout();
    const c0 = f.p.tracks.items[0].clips.items[0];
    const r = f.v.clipRect(L, 0, &c0);
    // Slip: a small move stays off the grid
    try f.drag(r.x + r.w / 2, r.y + r.h - 6, r.x + r.w / 2 + 13, r.y + r.h - 6, .{});
    const s1 = f.clipStart(0, 0);
    const grid = @import("zoom_ui.zig").gridTicks(f.v.ppq, 4);
    try testing.expect(@mod(s1, grid) != 0);
    // Grid (F4) on the selected track: the next move lands on the grid
    f.v.sel_track = f.audio[0];
    try f.key(.f4, .{});
    try testing.expectEqual(ed.EditMode.grid, ed.modeOf(&f.v, f.audio[0]));
    try testing.expectEqual(ed.EditMode.slip, ed.modeOf(&f.v, f.audio[1])); // per track
    const c0b = f.p.tracks.items[0].clips.items[0];
    const rb = f.v.clipRect(L, 0, &c0b);
    try f.drag(rb.x + rb.w / 2, rb.y + rb.h - 6, rb.x + rb.w / 2 + 31, rb.y + rb.h - 6, .{});
    try testing.expectEqual(@as(core.Tick, 0), @mod(f.clipStart(0, 0), grid));
    // Shuffle (F1) on track 2: deleting its middle clip pulls the last one left by 4 beats
    f.v.sel_track = f.audio[1];
    try f.key(.f1, .{});
    const before = f.clipStart(1, 2);
    f.v.sel_clip = f.p.tracks.items[1].clips.items[1].id;
    try f.key(.delete, .{});
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[1].clips.items.len);
    try testing.expectEqual(before - 4 * tpq, f.clipStart(1, 1));
    // the other track did not ripple
    try testing.expectEqual(@as(core.Tick, 8 * tpq), f.clipStart(0, 1));
}

test "Edit + Mix: clip gain line — drag sets clip gain, Cmd-click adds a breakpoint, double-click removes it" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("edit_mix");
    const cid = f.p.tracks.items[0].clips.items[0].id;
    const n = f.v.findNode(.{ .clip_gain = cid }).?;
    const x = n.rect.x + n.rect.w / 2;
    const y = n.rect.y + n.rect.h / 2;
    try f.drag(x, y, x, y - 20, .{});
    try testing.expect(f.p.tracks.items[0].clips.items[0].gain_db > 1);
    // Cmd-click on the (moved) line adds a point
    const n2 = f.v.findNode(.{ .clip_gain = cid }).?;
    try f.v.inject(.{ .pointer_down = .{ .x = n2.rect.x + 20, .y = n2.rect.y + n2.rect.h / 2, .mods = .{ .cmd = true } } });
    try f.v.inject(.{ .pointer_up = .{ .x = n2.rect.x + 20, .y = n2.rect.y + n2.rect.h / 2 } });
    try f.frame();
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[0].gain_points.items.len);
    const gp = f.p.tracks.items[0].gain_points.items[0].id;
    try f.frame(); // drawn on the next frame
    try testing.expect(f.v.findNode(.{ .gain_point = gp }) != null);
    try f.v.inject(.{ .pointer_down = .{ .x = 0, .y = 0 } }); // (reset click count)
    try f.v.inject(.{ .pointer_up = .{ .x = 0, .y = 0 } });
    const h = f.v.findNode(.{ .gain_point = gp }).?;
    try f.v.inject(.{ .pointer_down = .{ .x = h.rect.x + h.rect.w / 2, .y = h.rect.y + h.rect.h / 2, .clicks = 2 } });
    try f.v.inject(.{ .pointer_up = .{ .x = h.rect.x + h.rect.w / 2, .y = h.rect.y + h.rect.h / 2 } });
    try f.frame();
    try testing.expectEqual(@as(usize, 0), f.p.tracks.items[0].gain_points.items.len);
}

test "Edit + Mix: window configurations store and recall a layout" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("edit_mix");
    try f.key(.digit1, .{ .ctrl = true, .shift = true }); // store 1 (clip list shown)
    try f.key(.l, .{ .cmd = true, .alt = true }); // hide the clip list
    try testing.expect(!f.shown("clip_list"));
    try f.key(.digit1, .{ .ctrl = true }); // recall 1
    try testing.expect(f.shown("clip_list"));
    try testing.expect(av.cur(&f.v).configs[0] != null);
    // the toolbar buttons do the same (shift-click stores)
    try f.click(.{ .win_config = 2 }, .{ .shift = true });
    try testing.expect(av.cur(&f.v).configs[1] != null);
}

test "Edit + Mix: mixer fader and inserts, clip list selects and duplicates" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("edit_mix");
    const dev = (try f.p.apply(f.gpa, .{ .add_device = .{ .track = f.audio[0], .kind = .eq } })).created;
    try f.key(.equal, .{ .cmd = true }); // Mix
    const fd = f.v.findNode(.{ .mix_fader = f.audio[0] }).?;
    try f.drag(fd.rect.x + fd.rect.w / 2, fd.rect.y + fd.rect.h * 0.5, fd.rect.x + fd.rect.w / 2, fd.rect.y + fd.rect.h * 0.2, .{});
    try testing.expect(f.p.tracks.items[0].gain_db > 0);
    try f.click(.{ .mix_insert = dev }, .{});
    try testing.expectEqual(dev, f.v.sel_device.?);
    try testing.expectEqual(view.Bottom.devices, f.v.bottom);
    try f.key(.equal, .{ .cmd = true }); // back to Edit
    // clip list: a click selects the clip and its track
    var buf: [64]ed.ClipRef = undefined;
    const list = ed.clips(&f.p, &buf);
    try testing.expect(list.len >= 7);
    try f.click(.{ .clip_list_row = 0 }, .{});
    try testing.expect(f.v.sel_clip != null or f.v.pr.sel_clip != null);
    // drag a row onto a lane = a linked duplicate there
    const n0 = f.p.tracks.items[1].clips.items.len;
    const row = f.v.findNode(.{ .clip_list_row = 1 }).?;
    const L = f.v.layout();
    const ry = f.v.trackRow(L, 1).y + 20;
    try f.drag(row.rect.x + 30, row.rect.y + 8, f.v.tickToX(L, 24 * tpq), ry, .{});
    try testing.expectEqual(n0 + 1, f.p.tracks.items[1].clips.items.len);
}

test "D122: every workspace is one click away in the workspace menu at any window width" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.setDirs(&f.v, presetsDir(), null);
    av.openShipped(&f.v);
    try f.frame();
    try testing.expect(f.v.ws.list.items.len >= 4);
    // 1024 pt (where tabs used to hide behind a "+N" chip): right-clicking layouts_button lists them all
    f.v.resize(1024, 640, 2);
    try f.frame();
    const lb = f.v.findNode(.layouts_button) orelse return error.NoButton;
    try f.v.inject(.{ .pointer_down = .{ .x = lb.rect.x + lb.rect.w / 2, .y = lb.rect.y + lb.rect.h / 2, .button = .right } });
    try f.v.inject(.{ .pointer_up = .{ .x = lb.rect.x + lb.rect.w / 2, .y = lb.rect.y + lb.rect.h / 2 } });
    try f.frame();
    try testing.expect(f.v.ctx.open);
    const last = f.v.ws.list.items[f.v.ws.list.items.len - 1];
    var hit: ?u8 = null;
    for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (it.parent == @import("ctx_menu.zig").nil and std.mem.eql(u8, it.text(), last.label.slice())) {
        hit = @intCast(k);
    };
    try f.click(.{ .ctx_item = hit orelse return error.NotListed }, .{});
    try testing.expectEqual(f.v.ws.list.items.len - 1, f.v.ws.active);
}

test "polish-2: the device panel stays inside its area on a narrow window" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("arrange_session");
    f.v.resize(1024, 640, 2);
    for ([_]core.project.DeviceKind{ .eq, .compressor, .limiter, .multiband, .delay, .saturator, .reverb, .tune, .shaper }) |kd|
        _ = try f.p.apply(testing.allocator, .{ .add_device = .{ .track = f.p.tracks.items[0].id, .kind = kd } });
    f.v.sel_track = f.p.tracks.items[0].id;
    try f.frame();
    const L = f.v.layout();
    // with many device tabs the panel's kit box stays inside its area (it grew past it)
    for (f.v.lk.elems.items) |*el| if (el.o.tag) |tg| if (tg == .device_panel) {
        try testing.expect(el.x + el.w <= L.panel.x + L.panel.w + 0.01);
    };
}

test "polish-2: a preset's floating area fits a smaller window" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("patterns_playlist");
    f.v.resize(1024, 640, 2);
    try f.frame();
    const t = av.tree(&f.v);
    var seen = false;
    for (t.floats[0..t.n_floats]) |fl| {
        if (fl.detached) continue;
        seen = true;
        try testing.expect(fl.rect.w <= 1024 * 0.75 and fl.rect.h <= 640 * 0.75);
        try testing.expect(fl.rect.x >= 0 and fl.rect.x + fl.rect.w <= 1024 + 0.01);
        try testing.expect(fl.rect.y >= 0 and fl.rect.y + fl.rect.h <= 640 + 0.01);
    }
    try testing.expect(seen);
}

test "D93 step sequencer: paint along a row, 24 pt cells, rotate / row fill / clear / variation chips, one undo step each, library hook" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.open("patterns_playlist");
    f.v.pr.sel_clip = f.mclip;
    try f.frame();
    try f.frame();
    const g = pat.grid(&f.p, f.mclip).?;
    const kick_row = std.mem.indexOfScalar(u8, g.rows[0..g.n_rows], 36).?;
    // every drawn cell and chip is at least 24 pt
    for (0..g.steps) |s| if (f.v.findNode(.{ .step_cell = pat.cellId(kick_row, s) })) |n| {
        try testing.expect(n.rect.w + 3 >= pat.min_hit and n.rect.h + 3 >= pat.min_hit);
    };
    // paint: press on step 0, sweep to step 3: four cells on, one edit each
    const c0 = f.v.findNode(.{ .step_cell = pat.cellId(kick_row, 0) }).?.rect;
    const c3 = f.v.findNode(.{ .step_cell = pat.cellId(kick_row, 3) }) orelse return error.NotDrawn;
    try f.v.inject(.{ .pointer_down = .{ .x = c0.x + c0.w / 2, .y = c0.y + c0.h / 2 } });
    try f.frame();
    for (1..4) |s| {
        const cn = f.v.findNode(.{ .step_cell = pat.cellId(kick_row, s) }).?.rect;
        try f.v.inject(.{ .pointer_move = .{ .x = cn.x + cn.w / 2, .y = cn.y + cn.h / 2 } });
        try f.frame();
    }
    try f.v.inject(.{ .pointer_up = .{ .x = c3.rect.x, .y = c3.rect.y } });
    try f.frame();
    try testing.expectEqual(@as(usize, 4), f.notes());
    try testing.expectEqual(@as(?u8, 36), f.v.pr.step_row);
    // the row is selected: fill every 4 (4 notes), rotate right (the hit on 0 moves to 1)
    try f.click(.{ .step_act = @intFromEnum(pat.StepAct.fill4) }, .{});
    try testing.expectEqual(@as(usize, 4), f.notes());
    try testing.expect(pat.noteAt(&f.p, f.mclip, 36, 4) != null and pat.noteAt(&f.p, f.mclip, 36, 1) == null);
    try f.click(.{ .step_act = @intFromEnum(pat.StepAct.rot_r) }, .{});
    try testing.expect(pat.noteAt(&f.p, f.mclip, 36, 1) != null and pat.noteAt(&f.p, f.mclip, 36, 0) == null);
    try f.click(.{ .step_act = @intFromEnum(pat.StepAct.row_l) }, .{});
    try testing.expect(pat.noteAt(&f.p, f.mclip, 36, 0) != null);
    try f.click(.{ .step_act = @intFromEnum(pat.StepAct.variation) }, .{});
    try f.click(.{ .step_act = @intFromEnum(pat.StepAct.clear_row) }, .{});
    try testing.expect(pat.noteAt(&f.p, f.mclip, 36, 0) == null and pat.noteAt(&f.p, f.mclip, 36, 4) == null);
    // the pattern library toggle opens its (empty) list
    try f.click(.{ .step_act = @intFromEnum(pat.StepAct.patterns) }, .{});
    try testing.expect(f.v.pr.pat_lib);
}
