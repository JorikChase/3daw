//! D117: the Arrange + Session workspace as in Jorik's Live screenshots (docs/live-layout-target.md),
//! driven like a user (pointer, keys, menus): headers on the right with Live's three columns,
//! returns then Main at the bottom, the control row in Live's order, locators (Set, ← →, rename,
//! drag, Delete), the min:sec ruler with H / W, and the Live browser. The other workspaces keep
//! their layout.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const lu = @import("live_ui.zig");
const lb = @import("live_browser_ui.zig");
const lh = @import("live_hdr_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const Rect = @import("draw.zig").Rect;
const Id = core.Id;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    st: T.Status = .{},
    tracks: [4]Id = undefined,
    ret: Id = 0,
    main: Id = 0,
    other: std.ArrayList(T.Request) = .empty,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        var f: F = .{ .gpa = gpa, .p = undefined, .v = undefined };
        f.main = try core.project.ensureMain(&p, gpa);
        for (0..3) |i| {
            var b: [16]u8 = undefined;
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})), .color = 0xf2a33a, .index = @intCast(i) } })).created;
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 8 * tpq, .name = core.Name.from("Audio") } });
            f.tracks[i] = t;
        }
        f.tracks[3] = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi, .index = 3 } })).created;
        f.ret = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A Reverb"), .index = 4 } })).created;
        _ = try p.apply(gpa, .{ .set_track_role = .{ .track = f.ret, .role = .ret } });
        _ = try p.apply(gpa, .{ .set_send = .{ .track = f.tracks[0], .target = f.ret, .db = -12 } });
        var v = try View.init(gpa, tk.defaults());
        v.resize(1512, 982, 2);
        av.setDirs(&v, presetsDir(), null);
        av.openShipped(&v);
        _ = try av.openPreset(&v, "arrange_session");
        f.p = p;
        f.v = v;
        f.st.loop_start = 0;
        f.st.loop_end = 16 * tpq;
        return f;
    }
    fn deinit(f: *F) void {
        f.other.deinit(f.gpa);
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, f.st, .{});
        const out = try f.gpa.dupe(T.Request, reqs);
        defer f.gpa.free(out);
        f.v.requests.clearRetainingCapacity();
        for (out) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            .transport => |t| switch (t) {
                .locate => |at| f.st.playhead = at,
                .set_loop => |l| {
                    f.st.loop_start = l.start;
                    f.st.loop_end = l.end;
                },
                else => try f.other.append(f.gpa, r),
            },
            else => try f.other.append(f.gpa, r),
        };
    }
    fn centre(f: *F, t: view.Target) ?[2]f32 {
        const n = f.v.findNode(t) orelse return null;
        const r = n.rect.intersect(n.clip);
        if (r.w <= 0 or r.h <= 0) return null;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
    fn rect(f: *F, t: view.Target) !Rect {
        return (f.v.findNode(t) orelse return error.NoNode).rect;
    }
    fn clickN(f: *F, t: view.Target, n: u8) !void {
        try f.frame();
        const c = f.centre(t) orelse return error.NoNode;
        for (0..n) |k| {
            try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .clicks = @intCast(k + 1) } });
            try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
        }
        try f.frame();
    }
    fn click(f: *F, t: view.Target) !void {
        return f.clickN(t, 1);
    }
    fn live(kind: lu.Kind, id: Id, k: u16) view.Target {
        return .{ .live = .{ .kind = kind, .id = id, .k = k } };
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn typeText(f: *F, s: []const u8) !void {
        try f.v.inject(.{ .text = .{ .text = s } });
        try f.frame();
    }
    fn menuItem(f: *F, label: []const u8) !void {
        const s = &f.v.ctx;
        try testing.expect(s.open);
        for (s.items[0..s.n], 0..) |*it, k| if (std.mem.eql(u8, it.text(), label)) {
            const c = f.centre(.{ .ctx_item = @intCast(k) }) orelse return error.NotDrawn;
            try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
            try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
            try f.frame();
            return;
        };
        return error.NoItem;
    }
    fn idx(f: *F, id: Id) usize {
        return f.p.trackIndex(id).?;
    }
};

fn presetsDir() []const u8 {
    const P = struct {
        var buf: [512]u8 = undefined;
    };
    for ([_][]const u8{ "design/presets", "../../design/presets" }) |d| {
        const z = std.fmt.bufPrintZ(&P.buf, "{s}/3daw-default.zon", .{d}) catch continue;
        if (av.readFileZ(testing.allocator, z)) |src| {
            testing.allocator.free(src);
            return d;
        } else |_| {}
    }
    return "design/presets";
}

test "D117 headers on the right: name strip, I/O and mixer columns; returns then Main at the bottom" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    const L = f.v.layout();
    try testing.expect(L.hdr_right);
    try testing.expectEqual(L.lanes.x + L.lanes.w, L.headers.x);
    try testing.expectEqual(@as(f32, 1512), L.headers.x + L.headers.w);
    // a normal track: name strip left, then I/O, then the mixer column, meter at the far right
    const t0 = f.tracks[0];
    const name = try f.rect(.{ .track_header = t0 });
    const io = try f.rect(F.live(.in_type, t0, 0));
    const act = try f.rect(.{ .mute = t0 });
    const meter = try f.rect(.{ .track_meter = t0 });
    try testing.expect(name.x >= L.headers.x and name.x + name.w <= io.x);
    try testing.expect(io.x + io.w <= act.x and act.x + act.w <= meter.x);
    for ([_]view.Target{ F.live(.in_ch, t0, 0), F.live(.monitor, t0, 0), F.live(.monitor, t0, 1), F.live(.monitor, t0, 2), F.live(.out, t0, 0), .{ .solo = t0 }, .{ .arm = t0 }, .{ .gain = t0 }, .{ .pan = t0 }, .{ .send = .{ .track = t0, .ret = f.ret } } }) |tg|
        try testing.expect(f.v.findNode(tg) != null);
    // D155: Width right under Pan (same column and size), clear of the sends
    if (f.v.findNode(.{ .width = t0 })) |wn| {
        const pr = try f.rect(.{ .pan = t0 });
        try testing.expectEqual(pr.x, wn.rect.x);
        try testing.expectEqual(pr.w, wn.rect.w);
        try testing.expect(wn.rect.y >= pr.y + pr.h);
        const sr = try f.rect(.{ .send = .{ .track = t0, .ret = f.ret } });
        try testing.expect(sr.x + sr.w <= wn.rect.x or sr.y >= wn.rect.y + wn.rect.h);
    }
    // the return: letter, S, Post / Pre, no arm; Main: cue and main outputs, volume, pan only
    try testing.expect(f.v.findNode(.{ .arm = f.ret }) == null);
    try testing.expect(f.v.findNode(F.live(.ret_prepost, f.ret, 0)) != null);
    try testing.expect(f.v.findNode(.{ .mute = f.main }) == null and f.v.findNode(.{ .solo = f.main }) == null);
    try testing.expect(f.v.findNode(F.live(.cue_out, f.main, 0)) != null and f.v.findNode(F.live(.out, f.main, 0)) != null);
    try testing.expect(f.v.findNode(.{ .gain = f.main }) != null);
    // Main at the very bottom of the track area, the return right above it
    const rm = f.v.trackRow(L, f.idx(f.main));
    const rr = f.v.trackRow(L, f.idx(f.ret));
    try testing.expect(rr.y + rr.h <= rm.y + 0.5);
    for (f.tracks) |t| try testing.expect(f.v.trackRow(L, f.idx(t)).y < rr.y);
    try testing.expectApproxEqAbs(L.arr.y + L.arr.h - lh.bar_h, rm.y + rm.h, 0.5);
    // the I/O switch hides the I/O column, the header gets narrower
    const w0 = L.headers.w;
    try f.click(.{ .view_switch = @intFromEnum(lh.Switch.io) });
    try testing.expect(f.v.findNode(F.live(.in_type, t0, 0)) == null);
    try testing.expectEqual(w0 - lh.io_w, f.v.layout().headers.w);
    // dragging the header divider to the left widens the name strip (the column grows leftwards)
    const hw0 = f.v.header_w;
    const d = try f.rect(.{ .divider = .headers });
    try f.v.inject(.{ .pointer_down = .{ .x = d.x + d.w / 2, .y = d.y + 100 } });
    try f.frame();
    try f.v.inject(.{ .pointer_move = .{ .x = d.x + d.w / 2 - 40, .y = d.y + 100 } });
    try f.frame();
    try f.v.inject(.{ .pointer_up = .{ .x = d.x + d.w / 2 - 40, .y = d.y + 100 } });
    try f.frame();
    try testing.expectEqual(hw0 + 40, f.v.header_w);
}

test "D117 I/O column: monitor In / Auto / Off, input channel and output menus, Post / Pre" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    const k = f.tracks[3];
    try f.click(F.live(.monitor, k, 0));
    try testing.expectEqual(core.project.Monitor.in, f.p.tracks.items[f.idx(k)].monitor);
    try f.click(F.live(.monitor, k, 2));
    try testing.expectEqual(core.project.Monitor.off, f.p.tracks.items[f.idx(k)].monitor);
    // MIDI input channel menu
    try f.click(F.live(.in_ch, k, 0));
    try f.menuItem("Ch. 5");
    try testing.expectEqual(@as(u8, 5), f.p.tracks.items[f.idx(k)].midi_in_channel);
    // audio input channel menu
    const a = f.tracks[1];
    try f.click(F.live(.in_ch, a, 0));
    try f.menuItem("2");
    try testing.expectEqual(@as(u8, 1), f.p.tracks.items[f.idx(a)].input);
    // output: into a group, then back to Main
    const g = (try f.p.apply(f.gpa, .{ .add_track = .{ .name = core.Name.from("Bus"), .index = 0 } })).created;
    _ = try f.p.apply(f.gpa, .{ .set_track_role = .{ .track = g, .role = .group } });
    try f.click(F.live(.out, a, 0));
    try f.menuItem("Bus");
    try testing.expectEqual(g, f.p.tracks.items[f.idx(a)].parent);
    try f.click(F.live(.out, a, 0));
    try f.menuItem("Main");
    try testing.expectEqual(core.project.none, f.p.tracks.items[f.idx(a)].parent);
    // the return's Post / Pre switch flips every send into it
    try f.click(F.live(.ret_prepost, f.ret, 0));
    try testing.expect(lu.retPre(&f.p, f.ret));
    try f.click(F.live(.ret_prepost, f.ret, 0));
    try testing.expect(!lu.retPre(&f.p, f.ret));
}

test "D117 control row: Live's order, and the new controls act" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    const L = f.v.layout();
    try testing.expect(L.live_bar.h > 0);
    try testing.expect(L.live_bar.y >= L.top.y + L.top.h);
    const R = lu.barRects(L);
    const order = [_]Rect{ R.link, R.tap, R.tempo, R.nudge_down, R.nudge_up, R.signature, R.metronome, R.metro_menu, R.quant, R.key_badge, R.key, R.scale, R.follow, R.position, R.play, R.stop, R.record, R.overdub, R.auto, R.back, R.capture, R.session_rec, R.loop_start, R.punch_in, R.loop, R.punch_out, R.loop_len };
    for (order[0 .. order.len - 1], order[1..]) |a, b| {
        try testing.expect(a.w > 0);
        try testing.expect(a.x + a.w <= b.x);
    }
    try testing.expect(R.loop_len.x + R.loop_len.w <= L.live_bar.x + L.live_bar.w);
    // the transport targets sit in the control row (the MCP ids are the same as elsewhere)
    try testing.expectEqual(R.play, view.transportRects(L).play);
    try testing.expectEqual(R.play, (try f.rect(.play)));
    // signature, quantisation, key and scale menus
    try f.click(F.live(.signature, 0, 0));
    try f.menuItem("3 / 4");
    try testing.expectEqual(@as(u8, 3), f.p.beats_per_bar);
    try f.click(F.live(.quant, 0, 0));
    try f.menuItem("1/4");
    try testing.expectEqual(core.project.session.Quant.quarter, f.p.launch_quant);
    try f.click(F.live(.key, 0, 0));
    try f.menuItem("D#/Eb");
    try testing.expectEqual(@as(u8, 3), f.v.pr.root);
    try f.click(F.live(.scale, 0, 0));
    try f.menuItem("Minor");
    try testing.expect(f.v.pr.mode == .minor);
    // follow, overdub, metronome, back to arrangement
    const fol = f.v.arr.follow;
    try f.click(F.live(.follow, 0, 0));
    try testing.expect(f.v.arr.follow != fol);
    f.other.clearRetainingCapacity();
    try f.click(F.live(.overdub, 0, 0)); // the recorder's switch (appcore), toggled
    try testing.expect(for (f.other.items) |r| {
        if (r == .transport and r.transport == .overdub and r.transport.overdub == null) break true;
    } else false);
    f.other.clearRetainingCapacity();
    try f.click(.{ .live = .{ .kind = .metronome } });
    try f.click(F.live(.back_to_arr, 0, 0));
    var met = false;
    var back = false;
    for (f.other.items) |r| switch (r) {
        .transport => |t| if (t == .metronome) {
            met = true;
        },
        .session => |s| if (s == .back_to_arrangement) {
            back = true;
        },
        else => {},
    };
    try testing.expect(met and back);
    // Nudge bends the tempo while held: +1 on press, 0 on release (Live's manual)
    f.other.clearRetainingCapacity();
    const nu = f.centre(F.live(.nudge_up, 0, 0)).?;
    try f.v.inject(.{ .pointer_down = .{ .x = nu[0], .y = nu[1] } });
    try f.frame();
    try testing.expect(f.other.items.len > 0 and f.other.items[f.other.items.len - 1].transport.nudge == 1);
    try f.v.inject(.{ .pointer_up = .{ .x = nu[0], .y = nu[1] } });
    try f.frame();
    try testing.expectEqual(@as(i8, 0), f.other.items[f.other.items.len - 1].transport.nudge);
    f.st.nudge = 1; // lit while the app reports it held
    try f.frame();
    try testing.expect(f.v.findNode(F.live(.nudge_up, 0, 0)) != null);
    f.st.nudge = 0;
    // loop length: drag up a bar
    const ll = try f.rect(F.live(.loop_len, 0, 0));
    try f.v.inject(.{ .pointer_down = .{ .x = ll.x + 10, .y = ll.y + 10 } });
    try f.frame();
    try f.v.inject(.{ .pointer_move = .{ .x = ll.x + 10, .y = ll.y + 4 } });
    try f.frame();
    try f.v.inject(.{ .pointer_up = .{ .x = ll.x + 10, .y = ll.y + 4 } });
    try f.frame();
    try testing.expectEqual(16 * tpq + 3 * tpq, f.st.loop_end); // 3/4 now: one bar = 3 beats
}

test "D117 locators: Set adds and removes, ← → jump, double-click renames, drag moves, Delete removes" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    const bar = 4 * tpq;
    f.st.playhead = 8 * bar;
    try f.click(F.live(.loc_set, 0, 0));
    try testing.expectEqual(@as(usize, 1), f.p.locators.items.len);
    try testing.expectEqual(8 * bar, f.p.locators.items[0].tick);
    f.st.playhead = 2 * bar;
    try f.click(F.live(.loc_set, 0, 0));
    try testing.expectEqual(@as(usize, 2), f.p.locators.items.len);
    try testing.expectEqual(2 * bar, f.p.locators.items[0].tick); // kept in time order
    // Set on a locator deletes it (Live's Set button)
    try f.click(F.live(.loc_set, 0, 0));
    try testing.expectEqual(@as(usize, 1), f.p.locators.items.len);
    _ = try f.p.apply(f.gpa, .{ .add_locator = .{ .tick = 4 * bar, .name = core.Name.from("verse") } });
    // previous / next
    f.st.playhead = 0;
    try f.click(F.live(.loc_next, 0, 0));
    try testing.expectEqual(4 * bar, f.st.playhead);
    try f.click(F.live(.loc_next, 0, 0));
    try testing.expectEqual(8 * bar, f.st.playhead);
    try f.click(F.live(.loc_prev, 0, 0));
    try testing.expectEqual(4 * bar, f.st.playhead);
    // a click on a locator jumps there; a double-click renames it
    const verse = f.p.locators.items[0].id;
    f.st.playhead = 0;
    try f.click(F.live(.locator, verse, 0));
    try testing.expectEqual(4 * bar, f.st.playhead);
    try f.clickN(F.live(.locator, verse, 0), 2);
    try testing.expect(lu.editing(&f.v));
    for (0..5) |_| try f.key(.backspace, .{});
    try f.typeText("hook");
    try f.key(.enter, .{});
    try testing.expectEqualStrings("hook", f.p.locators.items[0].name.slice());
    // drag it one bar later
    const r = try f.rect(F.live(.locator, verse, 0));
    const L = f.v.layout();
    const dx = f.v.tickToX(L, 5 * bar) - f.v.tickToX(L, 4 * bar);
    try f.v.inject(.{ .pointer_down = .{ .x = r.x + 3, .y = r.y + r.h / 2 } });
    try f.frame();
    try f.v.inject(.{ .pointer_move = .{ .x = r.x + 3 + dx, .y = r.y + r.h / 2 } });
    try f.frame();
    try f.v.inject(.{ .pointer_up = .{ .x = r.x + 3 + dx, .y = r.y + r.h / 2 } });
    try f.frame();
    try testing.expectEqual(5 * bar, f.p.locators.items[0].tick);
    // selected locator + Delete
    try f.click(F.live(.locator, verse, 0));
    try f.key(.delete, .{});
    try testing.expect(f.p.locatorIndex(verse) == null);
    // double-click in the empty locator row adds one there
    const n0 = f.p.locators.items.len;
    const row = try f.rect(F.live(.loc_row, 0, 0));
    try f.v.inject(.{ .pointer_down = .{ .x = row.x + 40, .y = row.y + 9 } });
    try f.v.inject(.{ .pointer_up = .{ .x = row.x + 40, .y = row.y + 9 } });
    try f.v.inject(.{ .pointer_down = .{ .x = row.x + 40, .y = row.y + 9, .clicks = 2 } });
    try f.v.inject(.{ .pointer_up = .{ .x = row.x + 40, .y = row.y + 9 } });
    try f.frame();
    try testing.expectEqual(n0 + 1, f.p.locators.items.len);
}

test "D117 bottom strip: min:sec ruler, grid readout, H / W" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    var b: [16]u8 = undefined;
    try testing.expectEqualStrings("0:00", lu.mmss(&b, 0));
    try testing.expectEqualStrings("1:05", lu.mmss(&b, 65.2));
    try testing.expectEqual(@as(f64, 5), lu.timeStep(12, 56));
    try testing.expect(f.v.findNode(F.live(.time_ruler, 0, 0)) != null);
    try testing.expect(f.v.findNode(F.live(.grid, 0, 0)) != null);
    // the ruler locates; W fits the song's width
    const tr = try f.rect(F.live(.time_ruler, 0, 0));
    try f.v.inject(.{ .pointer_down = .{ .x = tr.x + 200, .y = tr.y + 8 } });
    try f.v.inject(.{ .pointer_up = .{ .x = tr.x + 200, .y = tr.y + 8 } });
    try f.frame();
    try testing.expect(f.st.playhead > 0);
    const ppq0 = f.v.ppq;
    try f.click(F.live(.fit_w, 0, 0));
    try testing.expect(f.v.ppq != ppq0);
    try f.click(F.live(.fit_h, 0, 0));
}

test "D117 browser: Collections, Library, Places; chips, search, back / forward, tags" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    // categories in Live's order down the sidebar
    var prev: f32 = 0;
    for ([_]lb.Cat{ .favorites, .blue, .all, .sounds, .drums, .instruments, .audio_effects, .midi_effects, .modulators, .panels, .plugins, .clips, .samples, .grooves, .tunings, .templates, .packs, .user_library, .current_project, .add_folder }) |c| {
        const r = try f.rect(.{ .live_br = .{ .kind = .cat, .k = @intFromEnum(c) } });
        try testing.expect(r.y > prev);
        prev = r.y;
    }
    for (0..lb.chip_labels.len) |k| try testing.expect(f.v.findNode(.{ .live_br = .{ .kind = .chip, .k = @intCast(k) } }) != null);
    // the browser has items only through a palette provider; feed two by hand
    const b = &f.v.ws.browser;
    b.key = std.math.maxInt(u64) - 1; // keep them (refresh keys on the provider + project)
    try b.items.append(f.gpa, .{ .folder = 1, .section = .device, .key = 11, .title = "Reverb", .detail = "algorithmic" });
    try b.items.append(f.gpa, .{ .folder = 3, .section = .sample, .key = 12, .title = "Kick 01", .detail = "" });
    b.key = 0;
    _ = &b;
    // item classification and filters (pure: refresh would drop hand-fed items)
    const rev = b.items.items[b.items.items.len - 2];
    const kick = b.items.items[b.items.items.len - 1];
    try testing.expectEqual(lb.Cat.audio_effects, lb.catOf(rev).?);
    try testing.expect(lb.shows(&f.v, .drums, kick));
    try testing.expect(!lb.shows(&f.v, .drums, rev));
    f.v.lv_br.chips = @as(u16, 1) << @intFromEnum(lb.Chip.sample);
    try testing.expect(!lb.shows(&f.v, .all, rev) and lb.shows(&f.v, .all, kick));
    f.v.lv_br.chips = 0;
    // Plug-Ins, then Samples; Back returns to Plug-Ins, Forward to Samples
    try f.click(.{ .live_br = .{ .kind = .cat, .k = @intFromEnum(lb.Cat.plugins) } });
    try f.click(.{ .live_br = .{ .kind = .cat, .k = @intFromEnum(lb.Cat.samples) } });
    try f.click(.{ .live_br = .{ .kind = .back } });
    try testing.expectEqual(lb.Cat.plugins, f.v.lv_br.cat);
    try f.click(.{ .live_br = .{ .kind = .fwd } });
    try testing.expectEqual(lb.Cat.samples, f.v.lv_br.cat);
    // a chip toggles; typing in the search field filters by name
    try f.click(.{ .live_br = .{ .kind = .chip, .k = @intFromEnum(lb.Chip.device) } });
    try testing.expect(f.v.lv_br.chips != 0);
    try f.click(.{ .live_br = .{ .kind = .search } });
    try f.typeText("kic");
    try testing.expectEqualStrings("kic", f.v.lv_br.search[0..f.v.lv_br.search_len]);
    try testing.expect(lb.shows(&f.v, .samples, kick) == false); // the Device chip is on
    try f.click(.{ .live_br = .{ .kind = .chip, .k = @intFromEnum(lb.Chip.device) } });
    try testing.expect(lb.shows(&f.v, .samples, kick));
    try f.click(.{ .live_br = .{ .kind = .search } }); // back into the field: Esc clears it
    try f.key(.escape, .{});
    try testing.expectEqual(@as(u8, 0), f.v.lv_br.search_len);
    // empty categories say why
    try testing.expect(lb.emptyNote(.grooves).len > 0);
}

test "browser by keys (Live): ⌘F searches, ↓ goes to the results, Return loads onto the selected track" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    const b = &f.v.ws.browser;
    f.v.sel_track = f.tracks[1];
    try f.click(.{ .live_br = .{ .kind = .cat, .k = @intFromEnum(lb.Cat.samples) } });
    try f.key(.digit2, .{ .alt = true }); // ⌥2: the arrangement has the keys
    const A = @import("arrsel_ui.zig");
    try testing.expectEqual(A.Panel.arrangement, A.keyPanel(&f.v));
    try f.key(.f, .{ .cmd = true });
    try testing.expect(lb.typing(&f.v));
    try testing.expectEqual(A.Panel.browser, A.keyPanel(&f.v));
    try f.typeText("kic");
    try testing.expectEqualStrings("kic", f.v.lv_br.search[0..f.v.lv_br.search_len]);
    // the browser has items only through a palette provider: feed two, kept while the refresh
    // key (provider + project revision) stays the same
    try b.items.append(f.gpa, .{ .folder = 1, .section = .device, .key = 11, .title = "Reverb", .detail = "algorithmic" });
    try b.items.append(f.gpa, .{ .folder = 3, .section = .sample, .key = 12, .title = "Kick 01", .detail = "" });
    b.key = f.p.revision +% 1;
    try f.key(.down, .{});
    try testing.expect(!lb.typing(&f.v));
    const sel = b.sel orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Kick 01", b.items.items[sel].title);
    f.other.clearRetainingCapacity();
    try f.key(.enter, .{});
    try testing.expect(for (f.other.items) |r| {
        if (r == .palette_run and r.palette_run.key == 12 and r.palette_run.track == f.tracks[1]) break true;
    } else false);
}

test "↑ / ↓ with only a track selected (no insert marker) select the track above / below (Live)" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    try f.key(.digit2, .{ .alt = true });
    lh.selectHeader(&f.v, &f.p, f.tracks[1], .{});
    f.v.arr.on = false;
    try f.key(.up, .{});
    try testing.expectEqual(f.tracks[0], f.v.sel_track.?);
    try f.key(.up, .{}); // the top: stays
    try testing.expectEqual(f.tracks[0], f.v.sel_track.?);
    try f.key(.down, .{});
    try f.key(.down, .{});
    try testing.expectEqual(f.tracks[2], f.v.sel_track.?);
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(f.gpa);
    try lh.selected(&f.v, &ids, f.gpa);
    try testing.expectEqualSlices(Id, &.{f.tracks[2]}, ids.items); // the header selection follows
    // ⇧↑ extends it (Live), as ⇧-click does
    try f.key(.up, .{ .shift = true });
    ids.clearRetainingCapacity();
    try lh.selected(&f.v, &ids, f.gpa);
    std.mem.sort(Id, ids.items, {}, std.sort.asc(Id));
    var want = [_]Id{ f.tracks[1], f.tracks[2] };
    std.mem.sort(Id, &want, {}, std.sort.asc(Id));
    try testing.expectEqualSlices(Id, &want, ids.items);
    // a track selected without a header selection (a click on its volume field): ⇧↓ grows from it
    f.v.lh.sel_n = 0;
    f.v.lh.anchor = core.project.none;
    f.v.sel_track = f.tracks[0];
    f.v.arr.on = false;
    try f.key(.down, .{ .shift = true });
    ids.clearRetainingCapacity();
    try lh.selected(&f.v, &ids, f.gpa);
    try testing.expectEqual(@as(usize, 2), ids.items.len);
    // with an insert marker on T0 (a click on its lane), ⇧↓ takes T1's header along too, so ⌘G
    // groups both
    lh.selectHeader(&f.v, &f.p, f.tracks[0], .{});
    f.v.arr.on = true;
    f.v.arr.t0 = 2 * tpq;
    f.v.arr.t1 = 2 * tpq;
    f.v.arr.tr_anchor = f.tracks[0];
    f.v.arr.tr_end = f.tracks[0];
    try f.key(.down, .{ .shift = true });
    ids.clearRetainingCapacity();
    try lh.selected(&f.v, &ids, f.gpa);
    std.mem.sort(Id, ids.items, {}, std.sort.asc(Id));
    var want2 = [_]Id{ f.tracks[0], f.tracks[1] };
    std.mem.sort(Id, &want2, {}, std.sort.asc(Id));
    try testing.expectEqualSlices(Id, &want2, ids.items);
}

test "D117 other workspaces keep their layout (headers left, one control row)" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    for (f.v.ws.list.items, 0..) |w, k| if (!w.id.eql("arrange_session") and w.base.order == 0) { // the workflow presets (D160) have Live's
        av.switchTo(&f.v, k);
        try f.frame();
        const L = f.v.layout();
        try testing.expect(!L.hdr_right);
        try testing.expectEqual(@as(f32, 0), L.live_bar.h);
        try testing.expectEqual(@as(f32, 0), L.locators.h);
        try testing.expect(f.v.findNode(.{ .live = .{ .kind = .loc_set } }) == null);
    };
}

test "D139: the Link switch asks the app with the SDK and shows the apps connected; without it it explains" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    // no Link SDK (the web build): the switch only flips its own flag and says why
    try f.click(F.live(.link, 0, 0));
    try testing.expect(f.v.lv.link);
    for (f.other.items) |r| try testing.expect(r != .settings);
    // with Link: a click is Settings ▸ Link on, the switch shows the session's state
    f.v.lv.link = false;
    f.st.link = .{ .available = true };
    f.other.clearRetainingCapacity();
    try f.click(F.live(.link, 0, 0));
    try testing.expect(!f.v.lv.link);
    try testing.expect(for (f.other.items) |r| {
        if (r == .settings and r.settings == .link and r.settings.link) break true;
    } else false);
    var b: [16]u8 = undefined;
    try testing.expectEqualStrings("Link", lu.linkLabel(&f.v, &b)); // on, nobody else yet
    f.st.link = .{ .available = true, .on = true, .peers = 1 };
    try f.frame();
    try testing.expect(lu.linkOn(&f.v));
    try testing.expectEqualStrings("1 Link", lu.linkLabel(&f.v, &b)); // as Live's switch
    f.st.link.peers = 2;
    try f.frame();
    try testing.expectEqualStrings("2 Links", lu.linkLabel(&f.v, &b));
    f.other.clearRetainingCapacity();
    try f.click(F.live(.link, 0, 0)); // off again
    try testing.expect(for (f.other.items) |r| {
        if (r == .settings and r.settings == .link and !r.settings.link) break true;
    } else false);
}

test "D156 browser: plug-ins grouped by format, maker or type (subcategories); the choice is a menu and is saved" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    try f.click(.{ .live_br = .{ .kind = .cat, .k = @intFromEnum(lb.Cat.plugins) } });
    try f.frame();
    // the grouping menu sits in the column header while plug-ins are listed
    try testing.expect(f.v.findNode(.{ .live_br = .{ .kind = .group_by } }) != null);
    try testing.expectEqual(lb.PlugGroup.format, f.v.lv_br.plug_group);
    // rows are pure over the items (a frame's refresh would drop hand-fed ones)
    const b = &f.v.ws.browser;
    b.items.clearRetainingCapacity();
    const it = [_]struct { []const u8, []const u8 }{
        .{ "Pro Q", "Maker A · VST3 · Audio Effects · EQ" },
        .{ "Glue", "Maker B · AU · Audio Effects · Dynamics" },
        .{ "Big Synth", "Maker A · CLAP · Instruments · Synth" },
        .{ "Room", "Maker B · VST3 · Audio Effects · Reverb" },
        .{ "Arp", "Maker C · AU · MIDI Effects · Other" },
    };
    for (it, 0..) |x, k| try b.items.append(f.gpa, .{ .folder = 1, .section = .plugin, .key = k, .title = x[0], .detail = x[1] });
    try testing.expectEqualStrings("EQ", lb.plugField(b.items.items[0], 3));
    const list = Rect{ .x = 0, .y = 0, .w = 300, .h = 2000 };
    var out: [64]lb.Row = undefined;
    const labels = struct {
        fn of(rs: []const lb.Row, buf: *[16][]const u8) [][]const u8 {
            var n: usize = 0;
            for (rs) |r| if (r.group) |g| {
                buf[n] = g.label;
                n += 1;
            };
            return buf[0..n];
        }
    };
    var lab: [16][]const u8 = undefined;
    // By format: VST3, AU, CLAP folders (closed)
    var rs = lb.rows(&f.v, list, 18, &out);
    const fmts = labels.of(rs, &lab);
    try testing.expectEqual(@as(usize, 3), rs.len);
    try testing.expectEqualStrings("VST3", fmts[0]);
    try testing.expectEqualStrings("AU", fmts[1]);
    try testing.expectEqualStrings("CLAP", fmts[2]);
    try testing.expectEqual(@as(u32, 2), rs[0].group.?.count);
    // opening VST3 lists its two plug-ins under it, sorted by name
    try f.v.lv_br.open_dirs.put(f.gpa, rs[0].group.?.key, {});
    rs = lb.rows(&f.v, list, 18, &out);
    try testing.expectEqual(@as(usize, 5), rs.len);
    try testing.expectEqualStrings("Pro Q", b.items.items[rs[1].item.?].title);
    try testing.expectEqualStrings("Room", b.items.items[rs[2].item.?].title);
    try testing.expectEqual(@as(u8, 1), rs[1].depth);
    // By maker
    lb.setPlugGroup(&f.v, .maker);
    rs = lb.rows(&f.v, list, 18, &out);
    const makers = labels.of(rs, &lab);
    try testing.expectEqual(@as(usize, 3), makers.len);
    try testing.expectEqualStrings("Maker A", makers[0]);
    try testing.expectEqualStrings("Maker C", makers[2]);
    // By type: Instruments, Audio Effects, MIDI Effects; Audio Effects opens on its subcategories
    lb.setPlugGroup(&f.v, .kind);
    rs = lb.rows(&f.v, list, 18, &out);
    const kinds = labels.of(rs, &lab);
    try testing.expectEqualStrings("Instruments", kinds[0]);
    try testing.expectEqualStrings("Audio Effects", kinds[1]);
    try testing.expectEqualStrings("MIDI Effects", kinds[2]);
    try f.v.lv_br.open_dirs.put(f.gpa, rs[1].group.?.key, {});
    rs = lb.rows(&f.v, list, 18, &out);
    const subs = labels.of(rs, &lab);
    try testing.expectEqual(@as(usize, 6), subs.len); // 3 types + Dynamics, EQ, Reverb
    try testing.expectEqualStrings("Dynamics", subs[2]);
    try testing.expectEqualStrings("EQ", subs[3]);
    try testing.expectEqual(@as(u1, 1), rs[2].group.?.level);
    // a search lists matches flat (Live)
    f.v.lv_br.search_len = 1;
    f.v.lv_br.search[0] = 'o';
    rs = lb.rows(&f.v, list, 18, &out);
    for (rs) |r| try testing.expect(r.group == null);
    f.v.lv_br.search_len = 0;
    // the header menu offers the three, the current one checked; choosing sets it
    lb.buildChoice(&f.v, &f.v.ctx, .br_group);
    try testing.expectEqual(@as(u8, 3), f.v.ctx.n);
    try testing.expect(f.v.ctx.items[2].checked.?);
    lb.choose(&f.v, .br_group, 1);
    try testing.expectEqual(lb.PlugGroup.maker, f.v.lv_br.plug_group);
}

test "D174 Main's wide header meter: L/R peak + RMS, a hold readout that latches an over, its limiter's gain reduction; a click resets the hold" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    var main: Id = 0;
    for (f.p.tracks.items) |t| if (t.role == .main) {
        main = t.id;
    };
    if (main == 0) {
        main = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Main") } })).created;
        _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = main, .role = .main } });
    }
    const lim = (try f.p.apply(gpa, .{ .add_device = .{ .track = main, .kind = .limiter } })).created;
    const gr = [_]T.FxGr{.{ .dev = lim, .gr = .{ -4.5, 0, 0 } }};
    f.st.master = .{ .peak = .{ 1.2, 0.5 }, .rms = .{ 0.4, 0.2 } };
    f.st.fx_gr = &gr;
    for (0..30) |_| try f.frame(); // RMS / GR ballistics settle
    const node = f.v.findNode(.{ .main_meter = main }) orelse return error.TestUnexpectedResult;
    try testing.expect(node.rect.w >= 25); // clearly wider than the 4 pt slim meter
    // in the meter column (its right edge), clear of Main's volume / pan / width on the left
    const pn = f.v.findNode(.{ .pan = main }) orelse return error.TestUnexpectedResult;
    try testing.expect(pn.rect.x + pn.rect.w < node.rect.x);
    const L = f.v.layout();
    try testing.expect(@abs(node.rect.x + node.rect.w - (L.headers.x + L.headers.w - 3)) < 2);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    var ib: [96]u8 = undefined;
    const id = try std.fmt.bufPrint(&ib, "\"arrangement.track.{d}.header.main_meter\"", .{main});
    const at = std.mem.indexOf(u8, aw.written(), id) orelse return error.TestUnexpectedResult;
    const val = aw.written()[at..][0 .. std.mem.indexOf(u8, aw.written()[at..], "\"actions\"").?];
    try testing.expect(std.mem.indexOf(u8, val, "\"over\":true") != null);
    try testing.expect(std.mem.indexOf(u8, val, "\"hold_db\":1.58") != null); // 20·log10(1.2)
    try testing.expect(std.mem.indexOf(u8, val, "\"gr_db\":-4.50") != null);
    try testing.expect(std.mem.indexOf(u8, val, "\"rms_db\":[-8.") != null); // 0.4 → −7.96 dB, settled to within a fraction
    // the hold and the over stay after the signal drops; a click resets them
    f.st.master = .{ .peak = .{ 0.1, 0.1 }, .rms = .{ 0.05, 0.05 } };
    try f.frame();
    try testing.expect(f.v.main_meter.over and f.v.main_meter.hold >= 1.2);
    const c = [2]f32{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
    try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
    try f.frame();
    try testing.expect(!f.v.main_meter.over);
    try testing.expect(f.v.main_meter.hold < 0.2);
}

test "header send: an upward drag raises it, as the volume and pan beside it (Live drags sends vertically)" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    const t0 = f.tracks[0];
    const c = f.centre(.{ .send = .{ .track = t0, .ret = f.ret } }) orelse return error.NoNode;
    try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    for (1..6) |k| try f.v.inject(.{ .pointer_move = .{ .x = c[0], .y = c[1] - @as(f32, @floatFromInt(k)) * 6 } });
    try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] - 30 } });
    try f.frame();
    const ti = f.p.trackIndex(t0).?;
    var db1: f32 = -999;
    for (f.p.tracks.items[ti].sends) |s| if (s.target == f.ret) {
        db1 = s.gain_db;
    };
    try testing.expect(db1 > -12 + 1); // the fixture's send is at -12 dB
}
