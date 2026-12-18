//! Headless tests (hit tests + requests) for the Session view (D75): the slot grid in the
//! Arrange + Session preset, launch / stop / record buttons, scenes, header controls, the
//! launch-settings inspector, drag between slots, keys, session state from the engine, MCP tree.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const at = @import("area_tree.zig");
const sui = @import("session_ui.zig");
const states = @import("states_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const S = core.project.session;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    keys: core.Id = 0,
    vox: core.Id = 0,
    scenes: [3]core.Id = undefined,
    clip_k: core.Id = 0,
    clip_v: core.Id = 0,
    status: T.Status = .{},
    meters: [2]T.Meter = .{ .{}, .{} },
    reqs: std.ArrayList(T.SessionReq) = .empty,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/loop.wav", 48_000, 1, 48_000 * 10);
        var f: F = .{ .gpa = gpa, .p = p, .v = undefined };
        f.keys = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi, .color = 0x9a6bff } })).created;
        f.vox = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vox"), .color = 0x4c9bff } })).created;
        for (&f.scenes) |*s| s.* = (try f.p.apply(gpa, .{ .add_scene = .{} })).created;
        f.clip_k = (try f.p.apply(gpa, .{ .add_session_clip = .{ .track = f.keys, .scene = f.scenes[0], .name = core.Name.from("Chords") } })).created;
        f.clip_v = (try f.p.apply(gpa, .{ .add_session_clip = .{ .track = f.vox, .scene = f.scenes[1], .media = 1, .name = core.Name.from("Hook") } })).created;
        f.v = try View.init(gpa, tk.defaults());
        f.v.resize(1512, 982, 2);
        errdefer f.v.deinit();
        av.setDirs(&f.v, "design/presets", null);
        av.openShipped(&f.v);
        _ = try av.openPreset(&f.v, "arrange_session");
        try f.frame();
        try f.key(.tab, .{}); // main area: Session
        try testing.expectEqual(at.Editor.session, av.tree(&f.v).nodes[av.tree(&f.v).find("main").?].editor);
        return f;
    }
    fn deinit(f: *F) void {
        f.reqs.deinit(f.gpa);
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        f.status.meters = &f.meters;
        const reqs = f.v.update(&f.p, f.status, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            .session => |s| try f.reqs.append(f.gpa, s),
            else => {},
        };
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn center(f: *F, target: view.Target) ![2]f32 {
        const n = f.v.findNode(target) orelse return error.NotDrawn;
        return .{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
    }
    fn click(f: *F, target: view.Target, mods: T.Mods) !void {
        const c = try f.center(target);
        try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.frame();
    }
    fn dblClick(f: *F, target: view.Target) !void {
        const c = try f.center(target);
        for (1..3) |k| {
            try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .clicks = @intCast(k) } });
            try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
        }
        try f.frame();
    }
    fn drag(f: *F, a: view.Target, b: view.Target, mods: T.Mods) !void {
        const c0 = try f.center(a);
        const c1 = try f.center(b);
        try f.v.inject(.{ .pointer_down = .{ .x = c0[0], .y = c0[1], .mods = mods } });
        try f.frame();
        for (1..9) |s| {
            const k = @as(f32, @floatFromInt(s)) / 8;
            try f.v.inject(.{ .pointer_move = .{ .x = c0[0] + (c1[0] - c0[0]) * k, .y = c0[1] + (c1[1] - c0[1]) * k, .mods = mods } });
            try f.frame();
        }
        try f.v.inject(.{ .pointer_up = .{ .x = c1[0], .y = c1[1], .mods = mods } });
        try f.frame();
    }
    /// A drag whose modifiers change after the press (`late`: the moves and the release).
    fn dragM(f: *F, a: view.Target, b: view.Target, down: T.Mods, late: T.Mods) !void {
        const c0 = try f.center(a);
        const c1 = try f.center(b);
        try f.v.inject(.{ .pointer_down = .{ .x = c0[0], .y = c0[1], .mods = down } });
        try f.frame();
        for (1..9) |s| {
            const k = @as(f32, @floatFromInt(s)) / 8;
            try f.v.inject(.{ .pointer_move = .{ .x = c0[0] + (c1[0] - c0[0]) * k, .y = c0[1] + (c1[1] - c0[1]) * k, .mods = late } });
            try f.frame();
        }
        try testing.expectEqual(if (late.alt) T.Cursor.copy else T.Cursor.pointing_hand, f.v.cursor());
        try f.v.inject(.{ .pointer_up = .{ .x = c1[0], .y = c1[1], .mods = late } });
        try f.frame();
    }
    fn last(f: *F) T.SessionReq {
        return f.reqs.items[f.reqs.items.len - 1];
    }
};

const slot = sui.pack;

test "session view: grid, launch press/release, stop and record buttons, scenes, header" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    // every slot, launch button, stop, scene and control is drawn and has an MCP id
    var idb: [96]u8 = undefined;
    for (0..2) |ti| for (0..3) |si| {
        try testing.expect(f.v.findNode(.{ .sess_slot = slot(ti, si) }) != null);
        try testing.expect(states.treeId(&f.v, .{ .sess_launch = slot(ti, si) }, &idb).len > 0);
    };
    for (0..3) |si| try testing.expect(states.treeId(&f.v, .{ .sess_scene = @intCast(si) }, &idb).len > 0);
    try testing.expectEqual(states.Kind.button, states.kind(.{ .sess_launch = 0 }));

    // a clip's launch button: press launches, release releases (gate / repeat)
    const c = try f.center(.{ .sess_launch = slot(0, 0) });
    try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.frame();
    try testing.expectEqual(f.clip_k, f.last().launch.clip);
    try testing.expect(!f.last().launch.release);
    try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
    try f.frame();
    try testing.expect(f.last().launch.release);
    try testing.expectEqual(f.clip_k, f.v.sess.sel); // selected: the inspector shows it
    try testing.expect(f.v.findNode(.{ .sess_ctl = @intFromEnum(sui.Ctl.mode) }) != null);

    // an empty slot's button: stop on an unarmed track, record on an armed one
    try f.click(.{ .sess_launch = slot(1, 0) }, .{});
    try testing.expectEqual(f.vox, f.last().stop_track);
    _ = try f.p.apply(f.gpa, .{ .set_track_arm = .{ .track = f.vox, .on = true } });
    try f.frame();
    try f.click(.{ .sess_launch = slot(1, 2) }, .{});
    try testing.expectEqual(f.vox, f.last().slot_record.track);
    try testing.expectEqual(f.scenes[2], f.last().slot_record.scene);

    // scene launcher, track stop, stop all, capture, back to arrangement
    try f.click(.{ .sess_scene = 1 }, .{});
    try testing.expectEqual(f.scenes[1], f.last().scene);
    try f.click(.{ .sess_stop = 0 }, .{});
    try testing.expectEqual(f.keys, f.last().stop_track);
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.stop_all) }, .{});
    try testing.expect(f.last() == .stop_all);
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.capture) }, .{});
    try testing.expect(f.last().capture);
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.back) }, .{});
    try testing.expect(f.last() == .back_to_arrangement);

    // global quantisation cycles; + Scene adds a row
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.quant) }, .{});
    try testing.expectEqual(S.Quant.half, f.p.launch_quant);
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.add_scene) }, .{});
    try testing.expectEqual(@as(usize, 4), f.p.scenes.items.len);
}

test "session view: new MIDI clip by double-click, drag to move / ⌥ copy, inspector, keys" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    // double-click an empty MIDI slot: a one-bar clip
    try f.dblClick(.{ .sess_slot = slot(0, 1) });
    const nc = S.slotClipId(&f.p, 0, f.scenes[1]);
    try testing.expect(nc != core.project.none);
    try testing.expectEqual(4 * tpq, f.p.tracks.items[0].midi_clips.items[core.project.findMidiClip(&f.p, nc).?.index].length);
    // drag Chords from scene 1 to scene 3 (move), then ⌥-drag back (copy)
    try f.drag(.{ .sess_slot = slot(0, 0) }, .{ .sess_slot = slot(0, 2) }, .{});
    try testing.expectEqual(f.clip_k, S.slotClipId(&f.p, 0, f.scenes[2]));
    try testing.expectEqual(core.project.none, S.slotClipId(&f.p, 0, f.scenes[0]));
    try f.drag(.{ .sess_slot = slot(0, 2) }, .{ .sess_slot = slot(0, 0) }, .{ .alt = true });
    try testing.expect(S.slotClipId(&f.p, 0, f.scenes[0]) != core.project.none);
    try testing.expectEqual(f.clip_k, S.slotClipId(&f.p, 0, f.scenes[2]));
    // a MIDI clip cannot go onto the audio track
    try f.drag(.{ .sess_slot = slot(0, 2) }, .{ .sess_slot = slot(1, 0) }, .{});
    try testing.expectEqual(f.clip_k, S.slotClipId(&f.p, 0, f.scenes[2]));

    // inspector: select Hook, cycle the mode, toggle legato, follow on
    try f.click(.{ .sess_slot = slot(1, 1) }, .{});
    try testing.expectEqual(f.clip_v, f.v.sess.sel);
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.mode) }, .{});
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.legato) }, .{});
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.follow) }, .{});
    try f.click(.{ .sess_ctl = @intFromEnum(sui.Ctl.after) }, .{});
    const l = S.launchOf(&f.p, f.clip_v).?;
    try testing.expectEqual(S.LaunchMode.gate, l.mode);
    try testing.expect(l.legato and l.follow.on);
    try testing.expectEqual(@as(u16, 2), l.follow.count);

    // keys: ⏎ launches the selection, ⌘D duplicates its scene, ⌫ deletes it
    try f.key(.enter, .{});
    try testing.expectEqual(f.clip_v, f.last().launch.clip);
    try f.key(.d, .{ .cmd = true });
    try testing.expectEqual(@as(usize, 4), f.p.scenes.items.len);
    try f.key(.backspace, .{});
    try testing.expect(core.project.findAnyClip(&f.p, f.clip_v) == null);
}

test "session view: engine state shows (playing, queued, on session); scroll; MCP tree" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    f.meters[0].sess = .{ .clip = f.clip_k, .phase = 0.5, .on = true };
    f.meters[1].sess = .{ .queued = f.clip_v, .on = true };
    try f.frame();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const tree = aw.written();
    var b: [96]u8 = undefined;
    const want = try std.fmt.bufPrint(&b, "session.track.{d}.slot.{d}", .{ f.keys, f.scenes[0] });
    try testing.expect(std.mem.indexOf(u8, tree, want) != null);
    try testing.expect(std.mem.indexOf(u8, tree, "\\\"playing\\\":true") != null or std.mem.indexOf(u8, tree, "\"playing\":true") != null);
    try testing.expect(std.mem.indexOf(u8, tree, "session.ctl.back") != null);
    // many scenes: the wheel scrolls rows
    for (0..60) |_| _ = try f.p.apply(f.gpa, .{ .add_scene = .{} });
    try f.frame();
    const r0 = f.v.sess.first_row;
    const c = try f.center(.{ .sess_slot = slot(0, 0) });
    try f.v.inject(.{ .scroll = .{ .x = c[0], .y = c[1], .dx = 0, .dy = 5 * sui.slot_h } });
    try f.frame();
    try testing.expect(f.v.sess.first_row > r0);
}

test "session view: right-click a slot with a clip opens that clip's menu (Live), Loop included" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const c = try f.center(.{ .sess_slot = slot(1, 1) });
    try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .button = .right } });
    try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
    try f.frame();
    try testing.expect(f.v.ctx.open);
    try testing.expectEqual(@import("ctx_menu.zig").Panel.clip, f.v.ctx.panel);
    try testing.expectEqual(f.clip_v, f.v.ctx.clip);
    var loop = false;
    for (f.v.ctx.items[0..f.v.ctx.n]) |*it| loop = loop or std.mem.eql(u8, it.text(), "Loop");
    try testing.expect(loop);
}

test "session view: ⌥ pressed or let go during a clip drag switches move ⇄ copy (Live), with the copy cursor" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    // ⌥ at the press, let go during the drag: a move
    try f.dragM(.{ .sess_slot = slot(0, 0) }, .{ .sess_slot = slot(0, 1) }, .{ .alt = true }, .{});
    try testing.expectEqual(core.project.none, S.slotClipId(&f.p, 0, f.scenes[0]));
    try testing.expectEqual(f.clip_k, S.slotClipId(&f.p, 0, f.scenes[1]));
    // pressed plain, ⌥ during the drag: a copy (the original stays)
    try f.dragM(.{ .sess_slot = slot(0, 1) }, .{ .sess_slot = slot(0, 2) }, .{}, .{ .alt = true });
    try testing.expectEqual(f.clip_k, S.slotClipId(&f.p, 0, f.scenes[1]));
    const cp = S.slotClipId(&f.p, 0, f.scenes[2]);
    try testing.expect(cp != core.project.none and cp != f.clip_k);
}

test "session view by keys (Live): with the panel focused (⌥1, no click) the arrows walk the slots and ⏎ launches" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try testing.expect(!f.v.sess.focus);
    try f.key(.digit1, .{ .alt = true }); // focus the Session view
    try f.key(.down, .{}); // from no selection: the first slot (Keys, scene 1)
    try testing.expectEqual(f.clip_k, f.v.sess.sel);
    try f.key(.right, .{}); // Vox, scene 1: empty
    try testing.expectEqual(core.project.none, f.v.sess.sel);
    try testing.expectEqual(f.vox, f.v.sel_track.?);
    try f.key(.down, .{}); // Vox, scene 2: Hook
    try testing.expectEqual(f.clip_v, f.v.sess.sel);
    try f.key(.right, .{}); // the last column: stays
    try testing.expectEqual(f.clip_v, f.v.sess.sel);
    try f.key(.enter, .{});
    try testing.expectEqual(f.clip_v, f.last().launch.clip);
}
