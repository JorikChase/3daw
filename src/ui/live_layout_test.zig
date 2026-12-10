//! Live-style arrangement headers (live_hdr_ui.zig, docs/tests/live-layout): Returns + Main
//! docked at the bottom, view switches, header controls, fold, 17 pt heights, header
//! selection and the clip bar's gain slider, driven like a user (pointer + keys).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const live = @import("live_hdr_ui.zig");
const mixer = @import("mixer_ui.zig");

const testing = std.testing;
const View = view.View;
const Name = core.Name;
const Id = core.Id;
const tpq = core.time.ticks_per_quarter;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    status: T.Status = .{},
    tracks: [12]Id = undefined,
    ret: Id = 0,
    main: Id = 0,

    fn init(gpa: std.mem.Allocator, n: usize) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        var f: F = .{ .gpa = gpa, .p = undefined, .v = undefined };
        f.main = try core.project.ensureMain(&p, gpa);
        for (0..n) |i| {
            var b: [8]u8 = undefined;
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})), .index = mixer.newTrackIndex(&p) } })).created;
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq } });
            f.tracks[i] = t;
        }
        f.ret = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A-Rev"), .index = @intCast(p.tracks.items.len - 1) } })).created;
        _ = try p.apply(gpa, .{ .set_track_role = .{ .track = f.ret, .role = .ret } });
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        v.lh.on = true; // the Arrange + Session layout's headers
        v.arr.body_selects = true;
        f.p = p;
        f.v = v;
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, f.status, .{});
        const out = try f.gpa.dupe(T.Request, reqs);
        defer f.gpa.free(out);
        f.v.requests.clearRetainingCapacity();
        for (out) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => {},
        };
    }
    fn idx(f: *F, id: Id) usize {
        return f.p.trackIndex(id).?;
    }
    fn centre(f: *F, t: view.Target) ?[2]f32 {
        const n = f.v.findNode(t) orelse return null;
        const r = n.rect.intersect(n.clip);
        if (r.w <= 0 or r.h <= 0) return null;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
    fn click(f: *F, t: view.Target, mods: T.Mods) !void {
        try f.frame();
        const c = f.centre(t) orelse return error.NoNode;
        try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.frame();
    }
    fn drag(f: *F, t: view.Target, dx: f32, dy: f32, mods: T.Mods) !void {
        try f.frame();
        const c = f.centre(t) orelse return error.NoNode;
        try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.v.inject(.{ .pointer_move = .{ .x = c[0] + dx / 2, .y = c[1] + dy / 2, .mods = mods } });
        try f.v.inject(.{ .pointer_move = .{ .x = c[0] + dx, .y = c[1] + dy, .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = c[0] + dx, .y = c[1] + dy, .mods = mods } });
        try f.frame();
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
};

test "live layout: Returns and Main docked at the bottom, tracks scroll above them" {
    const gpa = testing.allocator;
    var f = try F.init(gpa, 12);
    defer f.deinit();
    try f.frame();
    try f.frame();
    const L = f.v.layout();
    const main_row = f.v.trackRow(L, f.idx(f.main));
    const ret_row = f.v.trackRow(L, f.idx(f.ret));
    // Main is the last row, flush with the view switches at the bottom; the return sits above it
    try testing.expectApproxEqAbs(L.arr.y + L.arr.h - live.bar_h, main_row.y + main_row.h, 0.5);
    try testing.expectApproxEqAbs(main_row.y, ret_row.y + ret_row.h, 0.5);
    // "+ Track" is after the last plain track, not under Main
    const add = f.v.addRow(L, f.p.tracks.items.len);
    const last = f.v.trackRow(L, f.idx(f.tracks[11]));
    try testing.expect(add.y >= last.y + last.h - 1);
    try testing.expect(f.v.findNode(.add_track) == null); // scrolled out of the visible part (12 tracks)
    // scrolling moves the tracks, not the dock
    f.v.scroll_y = 10_000;
    try f.frame();
    try testing.expect(f.v.scroll_y > 0);
    const main2 = f.v.trackRow(L, f.idx(f.main));
    try testing.expectEqual(main_row.y, main2.y);
    try testing.expect(f.v.trackRow(L, f.idx(f.tracks[0])).y < main_row.y - 100);
    // the last track and "+ Track" end above the dock once scrolled to the end
    const add2 = f.v.findNode(.add_track).?.rect;
    try testing.expect(add2.y + add2.h <= ret_row.y + 1);
    // a click on the Main header selects Main (hit-testing goes to the dock, not a track behind it)
    try f.click(.{ .track_header = f.main }, .{});
    try testing.expectEqual(f.main, f.v.sel_track.?);
    try testing.expectEqual(f.idx(f.main), f.v.trackAtY(L, &f.p, main_row.y + 5).?);
}

test "live layout: header controls follow Live (activator number, no arm on returns, none on Main)" {
    const gpa = testing.allocator;
    var f = try F.init(gpa, 3);
    defer f.deinit();
    try f.frame();
    try testing.expect(f.v.findNode(.{ .mute = f.tracks[0] }) != null);
    try testing.expect(f.v.findNode(.{ .arm = f.tracks[0] }) != null);
    try testing.expect(f.v.findNode(.{ .lane_fold = f.tracks[0] }) != null);
    try testing.expect(f.v.findNode(.{ .mute = f.ret }) != null);
    try testing.expect(f.v.findNode(.{ .solo = f.ret }) != null);
    try testing.expect(f.v.findNode(.{ .arm = f.ret }) == null);
    try testing.expect(f.v.findNode(.{ .mute = f.main }) == null);
    try testing.expect(f.v.findNode(.{ .solo = f.main }) == null);
    try testing.expect(f.v.findNode(.{ .arm = f.main }) == null);
    var b: [8]u8 = undefined;
    try testing.expectEqualStrings("2", live.activatorLabel(&f.p, &f.p.tracks.items[f.idx(f.tracks[1])], &b));
    try testing.expectEqualStrings("A", live.activatorLabel(&f.p, &f.p.tracks.items[f.idx(f.ret)], &b));
    // the activator switches the track off (lit = playing)
    try f.click(.{ .mute = f.tracks[1] }, .{});
    try testing.expect(f.p.tracks.items[f.idx(f.tracks[1])].mute);
    // elsewhere (3DAW Default) the header keeps M / S / R on every track
    f.v.lh.on = false;
    try f.frame();
    try f.frame();
    try testing.expect(f.v.findNode(.{ .arm = f.main }) != null);
    try testing.expect(f.v.findNode(.{ .lane_fold = f.tracks[0] }) == null);
}

test "live layout: view switches (I/O, Sends, Returns, Mixer) and their keys" {
    const gpa = testing.allocator;
    var f = try F.init(gpa, 3);
    defer f.deinit();
    try f.v.track_hs.put(gpa, f.tracks[0], 68); // the send row needs Live's 68 pt lanes
    try f.frame();
    try testing.expect(f.v.findNode(.{ .gain = f.tracks[0] }) != null);
    try testing.expect(f.v.findNode(.{ .send = .{ .track = f.tracks[0], .ret = f.ret } }) != null);
    // D117: the I/O column starts shown (Jorik's screenshots): input type, channel, monitor, output
    const io_out: view.Target = .{ .live = .{ .kind = .out, .id = f.tracks[0] } };
    try testing.expect(f.v.findNode(io_out) != null);
    try testing.expect(f.v.findNode(.{ .live = .{ .kind = .monitor, .id = f.tracks[0], .k = 1 } }) != null);
    // Returns off: the return track leaves the dock
    try f.click(.{ .view_switch = @intFromEnum(live.Switch.returns) }, .{});
    try testing.expect(f.v.findNode(.{ .track_header = f.ret }) == null);
    try testing.expect(mixer.hidden(&f.v, &f.p, f.idx(f.ret)));
    try f.click(.{ .view_switch = @intFromEnum(live.Switch.returns) }, .{});
    try testing.expect(f.v.findNode(.{ .track_header = f.ret }) != null);
    // Mixer off: no volume / pan in the headers; Sends off: no send row; I/O off: no I/O column
    try testing.expect(live.toggleAction(&f.v, "view.mixer"));
    try testing.expect(live.toggleAction(&f.v, "view.sends"));
    try testing.expect(live.toggleAction(&f.v, "view.io"));
    try f.frame();
    try testing.expect(f.v.findNode(.{ .gain = f.tracks[0] }) == null);
    try testing.expect(f.v.findNode(.{ .send = .{ .track = f.tracks[0], .ret = f.ret } }) == null);
    try testing.expect(f.v.findNode(io_out) == null);
    try testing.expectEqualStrings("Main", live.outputName(&f.p, &f.p.tracks.items[f.idx(f.tracks[0])]));
}

test "live layout: fold, 17 pt heights, Option-drag sizes every track" {
    const gpa = testing.allocator;
    var f = try F.init(gpa, 3);
    defer f.deinit();
    try f.frame();
    const t0 = f.tracks[0];
    const h0 = f.v.trackH(t0);
    try f.click(.{ .lane_fold = t0 }, .{});
    try testing.expectEqual(f.v.tok.track_h_min, f.v.trackH(t0));
    try f.click(.{ .lane_fold = t0 }, .{});
    try testing.expectEqual(h0, f.v.trackH(t0));
    // U folds the selected track
    try f.click(.{ .track_header = t0 }, .{});
    try f.key(.u, .{});
    try testing.expect(live.isFolded(&f.v, t0));
    try f.key(.u, .{});
    try testing.expect(!live.isFolded(&f.v, t0));
    // lower edge: 17 pt steps
    try f.drag(.{ .track_resize = t0 }, 0, 30, .{});
    try testing.expectEqual(@as(f32, 0), @mod(f.v.trackH(t0), live.quantum));
    try testing.expect(f.v.trackH(t0) > h0);
    // Option-drag: every track the same height
    try f.drag(.{ .track_resize = f.tracks[1] }, 0, -20, .{ .alt = true });
    const h = f.v.trackH(f.tracks[1]);
    for (f.p.tracks.items) |tr| try testing.expectEqual(h, f.v.trackH(tr.id));
}

test "live layout: header selection (shift range, cmd toggle) drives solo / activator" {
    const gpa = testing.allocator;
    var f = try F.init(gpa, 4);
    defer f.deinit();
    try f.frame();
    try f.click(.{ .track_header = f.tracks[0] }, .{});
    try f.click(.{ .track_header = f.tracks[2] }, .{ .shift = true });
    try testing.expectEqual(@as(u8, 3), f.v.lh.sel_n);
    try f.click(.{ .track_header = f.tracks[1] }, .{ .cmd = true });
    try testing.expectEqual(@as(u8, 2), f.v.lh.sel_n);
    try testing.expect(live.isSelected(&f.v, f.tracks[0]) and !live.isSelected(&f.v, f.tracks[1]) and live.isSelected(&f.v, f.tracks[2]));
    // S solos every selected track
    try f.key(.s, .{});
    try testing.expect(f.p.tracks.items[f.idx(f.tracks[0])].solo);
    try testing.expect(!f.p.tracks.items[f.idx(f.tracks[1])].solo);
    try testing.expect(f.p.tracks.items[f.idx(f.tracks[2])].solo);
    // the activator of a selected track switches them all
    try f.click(.{ .mute = f.tracks[2] }, .{});
    try testing.expect(f.p.tracks.items[f.idx(f.tracks[0])].mute and f.p.tracks.items[f.idx(f.tracks[2])].mute);
    try testing.expect(!f.p.tracks.items[f.idx(f.tracks[1])].mute);
    // a plain click starts over
    try f.click(.{ .track_header = f.tracks[3] }, .{});
    try testing.expectEqual(@as(u8, 1), f.v.lh.sel_n);
}

test "live layout: clip gain slider drags, types a value, double-click resets" {
    const gpa = testing.allocator;
    var f = try F.init(gpa, 1);
    defer f.deinit();
    const cid = f.p.tracks.items[f.idx(f.tracks[0])].clips.items[0].id;
    f.v.sel_clip = cid;
    f.v.sel_track = f.tracks[0];
    f.v.bottom = .devices;
    try f.frame();
    try f.frame();
    // drag right: louder
    try f.drag(.{ .clip_gain_bar = cid }, 12, 0, .{});
    const g1 = f.p.tracks.items[f.idx(f.tracks[0])].clips.items[0].gain_db;
    try testing.expect(g1 > 4 and g1 < 8);
    // click without moving: type −7.5, Return
    try f.click(.{ .clip_gain_bar = cid }, .{});
    try testing.expect(live.gainEditing(&f.v));
    try f.v.inject(.{ .text = .{ .text = "-7,5" } });
    try f.key(.enter, .{});
    try testing.expectApproxEqAbs(@as(f32, -7.5), f.p.tracks.items[f.idx(f.tracks[0])].clips.items[0].gain_db, 0.01);
    // Esc cancels a typed value
    try f.click(.{ .clip_gain_bar = cid }, .{});
    try f.v.inject(.{ .text = .{ .text = "3" } });
    try f.key(.escape, .{});
    try testing.expectApproxEqAbs(@as(f32, -7.5), f.p.tracks.items[f.idx(f.tracks[0])].clips.items[0].gain_db, 0.01);
    // double-click: 0 dB
    try f.frame();
    const c = f.centre(.{ .clip_gain_bar = cid }).?;
    try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .clicks = 2 } });
    try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
    try f.frame();
    try testing.expectEqual(@as(f32, 0), f.p.tracks.items[f.idx(f.tracks[0])].clips.items[0].gain_db);
    // the parser clamps and refuses junk
    try testing.expectEqual(@as(?f32, 24), live.parseGain("+99"));
    try testing.expectEqual(@as(?f32, null), live.parseGain(""));
    try testing.expectEqual(@as(?f32, -70), live.parseGain("-200"));
}
