//! D194 the Synth Station's panel, driven like a user (headless): it really draws, at several sizes,
//! and its gestures end as the right edits, one undo step each.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const st = @import("station_ui.zig");
const View = view.View;
const S = core.station;
const testing = std.testing;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    h: core.History = .{},
    v: View,
    dev_id: core.Id = 0,
    notes_on: usize = 0,
    notes_off: usize = 0,

    fn init(gpa: std.mem.Allocator, w: f32, h: f32) !F {
        var f: F = .{ .gpa = gpa, .p = .{}, .v = try View.init(gpa, tk.defaults()) };
        const track = (try f.h.do(gpa, &f.p, .{ .add_track = .{ .name = core.Name.from("Station"), .kind = .midi } }, 0)).created;
        f.dev_id = (try f.h.do(gpa, &f.p, .{ .set_instrument = .{ .track = track, .kind = .station } }, 0)).created;
        f.v.resize(w, h, 2);
        av.setDirs(&f.v, @import("lab_test.zig").presetsDir(), null);
        av.openShipped(&f.v);
        _ = try av.openPreset(&f.v, "alien_studio");
        _ = try av.apply(&f.v, av.tree(&f.v).find("organism").?, .{ .set_editor = .synth_station });
        f.v.sel_track = track;
        try f.frame();
        try f.frame();
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        for (f.v.update(&f.p, .{}, .{})) |r| switch (r) {
            .edit => |e| _ = try f.h.do(f.gpa, &f.p, e.cmd, e.coalesce),
            .audition => |a| if (a.on) {
                f.notes_on += 1;
            } else {
                f.notes_off += 1;
            },
            else => {},
        };
    }
    fn fx(f: *F) *const [core.fx.max_params]f32 {
        const l = f.p.findDevice(f.dev_id).?;
        return &f.p.tracks.items[l.track].devices.items[l.device].fx;
    }
    fn at(f: *F, h: st.Hit, i: usize) ![2]f32 {
        const r = (f.v.findNode(.{ .station = .{ .dev = f.dev_id, .code = st.code(h, i) } }) orelse return error.NoSuchNode).rect;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
    fn knob(f: *F, i: usize) ![2]f32 {
        const r = (f.v.findNode(.{ .fx_param = .{ .dev = f.dev_id, .param = @intCast(i) } }) orelse return error.NoSuchNode).rect;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
    fn drag(f: *F, a: [2]f32, b: [2]f32) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = a[0], .y = a[1] } });
        try f.frame();
        for (1..5) |k| {
            const u = @as(f32, @floatFromInt(k)) / 4;
            try f.v.inject(.{ .pointer_move = .{ .x = a[0] + (b[0] - a[0]) * u, .y = a[1] + (b[1] - a[1]) * u } });
            try f.frame();
        }
        try f.v.inject(.{ .pointer_up = .{ .x = b[0], .y = b[1] } });
        try f.frame();
        try f.frame();
    }
    fn click(f: *F, h: st.Hit, i: usize) !void {
        const m = try f.at(h, i);
        try f.drag(m, m);
    }
    fn cables(f: *F) usize {
        var n: usize = 0;
        for (0..S.n_routes) |k| n += @intFromBool(S.routeOf(f.fx(), k) != null);
        return n;
    }
};

test "station panel: draws every section, every size, every preset" {
    for ([_][2]f32{ .{ 1440, 900 }, .{ 2200, 1300 }, .{ 900, 560 } }) |wh| {
        var f = try F.init(testing.allocator, wh[0], wh[1]);
        defer f.deinit();
        try testing.expect(f.v.station.n_rec[0] > 20);
        for (std.enums.values(st.Section)) |sec| {
            f.v.station.big = sec;
            for (0..3) |k| {
                f.v.station.osc = @intCast(k);
                f.v.station.flt = @intCast(k);
                f.v.station.env = @intCast(k % 2);
                f.v.station.lfo = @intCast(k * 4);
                f.v.station.scene = @intCast(k % 2);
                try f.frame();
            }
            try testing.expect(f.v.station.n_rec[0] < f.v.station.rec[0].len);
        }
    }
}

test "station panel: a preset loads as one undo step and plays while held" {
    var f = try F.init(testing.allocator, 1600, 1000);
    defer f.deinit();
    const before = f.fx().*;
    try f.click(.preset, 0);
    try f.click(.preset_cat, 1);
    const row = for (&S.presets.all, 0..) |*p, i| {
        if (@intFromEnum(p.cat) == 1) break i;
    } else unreachable;
    try f.click(.preset_row, row);
    var want: [core.fx.max_params]f32 = undefined;
    S.presets.all[row].params(&want);
    try testing.expectEqualSlices(f32, want[0..S.n], f.fx()[0..S.n]);
    try testing.expectEqual(@as(usize, 1), f.notes_on);
    try testing.expectEqual(@as(usize, 1), f.notes_off);
    _ = try f.h.undo(f.gpa, &f.p);
    try testing.expectEqualSlices(f32, before[0..S.n], f.fx()[0..S.n]);
}

test "station panel: a source dragged onto a knob is a cable, one undo step" {
    var f = try F.init(testing.allocator, 1600, 1000);
    defer f.deinit();
    const n0 = f.cables();
    const cut = S.at(0, S.s.cutoff1);
    const src: usize = 17; // LFO 1
    try f.drag(try f.at(.src, src), try f.knob(cut));
    try testing.expectEqual(n0 + 1, f.cables());
    const k = S.findRoute(f.fx(), src, cut).?;
    try testing.expectApproxEqAbs(@as(f32, 0.25), f.fx()[S.routeDepth(k)], 1e-6);
    // its handle changes the depth
    const d = try f.at(.dot, cut);
    try f.drag(d, .{ d[0], d[1] - 30 });
    try testing.expect(f.fx()[S.routeDepth(k)] > 0.4);
    _ = try f.h.undo(f.gpa, &f.p);
    try testing.expectApproxEqAbs(@as(f32, 0.25), f.fx()[S.routeDepth(k)], 1e-6);
    _ = try f.h.undo(f.gpa, &f.p);
    try testing.expectEqual(n0, f.cables());
}

test "station panel: a type picked from its list brings that type's own controls" {
    var f = try F.init(testing.allocator, 1600, 1000);
    defer f.deinit();
    const ty = S.oscType(0, 0);
    try f.click(.pick, ty);
    const want: usize = if (f.fx()[ty] == 2) 1 else 2;
    try f.click(.choose, want);
    try testing.expectEqual(@as(f32, @floatFromInt(want)), f.fx()[ty]);
    try testing.expect(f.v.station.pop == .none);
}

fn key(f: *F, k: T.Key, mods: T.Mods) !void {
    try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
    try f.frame();
}
fn hover(f: *F, a: [2]f32) !void {
    try f.v.inject(.{ .pointer_move = .{ .x = a[0], .y = a[1] } });
    try f.frame();
}
fn doubleClick(f: *F, a: [2]f32) !void {
    for ([_]u8{ 1, 2 }) |n| {
        try f.v.inject(.{ .pointer_down = .{ .x = a[0], .y = a[1], .clicks = n } });
        try f.frame();
        try f.v.inject(.{ .pointer_up = .{ .x = a[0], .y = a[1] } });
        try f.frame();
    }
}
fn typed(f: *F, a: [2]f32, s: []const u8) !void {
    try hover(f, a);
    try key(f, .enter, .{});
    try f.v.inject(.{ .text = .{ .text = s } });
    try f.frame();
    try key(f, .enter, .{});
    try f.frame();
}

test "station panel: every design draws at every size, in the area and the rack, and changes no parameter" {
    for ([_][2]f32{ .{ 1440, 900 }, .{ 2560, 1400 }, .{ 900, 560 } }) |wh| {
        var f = try F.init(testing.allocator, wh[0], wh[1]);
        defer f.deinit();
        const before = f.fx().*;
        for (std.enums.values(st.lay.Design)) |d| {
            f.v.station.arr.design = @intFromEnum(d);
            f.v.station.rack_design = d;
            for (&S.presets.all, 0..) |*p, i| {
                if (i % 5 != 0) continue;
                const l = f.p.findDevice(f.dev_id).?;
                p.params(&f.p.tracks.items[l.track].devices.items[l.device].fx);
                for (0..2) |sc| {
                    f.v.station.scene = @intCast(sc);
                    try f.frame();
                    try testing.expect(f.v.station.n_rec[0] > 15);
                    try testing.expect(f.v.station.n_rec[0] < f.v.station.rec[0].len);
                }
            }
            const l = f.p.findDevice(f.dev_id).?;
            f.p.tracks.items[l.track].devices.items[l.device].fx = before;
            try f.frame();
        }
        if (wh[0] < 1000) continue;
        for ([_]usize{ 1, 2, 0 }) |d| try f.click(.design, d);
        try testing.expectEqualSlices(f32, &before, f.fx());
    }
}

test "station panel D193: values reset, copy, paste and type in their own units" {
    var f = try F.init(testing.allocator, 1600, 1000);
    defer f.deinit();
    const cut = S.at(0, S.s.cutoff1);
    const at = try f.knob(cut);
    const def = f.fx()[cut];
    try typed(&f, at, "1.2 kHz");
    try testing.expectApproxEqRel(@as(f32, 1200), f.fx()[cut], 0.01);
    try typed(&f, at, "80");
    try testing.expectApproxEqRel(@as(f32, 80), f.fx()[cut], 0.01);
    try typed(&f, at, "3 st"); // the wrong unit changes nothing
    try testing.expectApproxEqRel(@as(f32, 80), f.fx()[cut], 0.01);
    // copy, reset, paste
    try hover(&f, at);
    try key(&f, .c, .{ .cmd = true });
    try testing.expect(f.v.val.copied.len > 0);
    try doubleClick(&f, at);
    try testing.expectApproxEqRel(def, f.fx()[cut], 0.001);
    try hover(&f, at);
    try key(&f, .v, .{ .cmd = true });
    for (0..4) |_| try f.frame();
    try testing.expectApproxEqRel(@as(f32, 80), f.fx()[cut], 0.02);
    // a time, typed in either unit; a percentage; a type's own parameter resets to the type's value
    const att = S.at(0, S.s.amp);
    try typed(&f, try f.knob(att), "250 ms");
    try testing.expectApproxEqRel(@as(f32, 0.25), f.fx()[att], 0.02);
    try typed(&f, try f.knob(att), "1.5 s");
    try testing.expectApproxEqRel(@as(f32, 1.5), f.fx()[att], 0.02);
    const osc = S.oscParam(0, 0, 0);
    try typed(&f, try f.knob(osc), "35 %");
    var b: [48]u8 = undefined;
    try testing.expectEqualStrings("35 %", S.text(f.fx(), osc, f.fx()[osc], &b));
    try doubleClick(&f, try f.knob(osc));
    try testing.expectApproxEqAbs(S.dynOf(f.fx(), osc).?.def, f.fx()[osc], 1e-4);
    // a cable's depth is a value too, and its double-click still removes the cable
    try f.drag(try f.at(.src, 17), try f.knob(cut));
    const k = S.findRoute(f.fx(), 17, cut).?;
    try typed(&f, try f.at(.dot, cut), "-40");
    try testing.expectApproxEqAbs(@as(f32, -0.4), f.fx()[S.routeDepth(k)], 0.005);
    try doubleClick(&f, try f.at(.dot, cut));
    try testing.expect(S.findRoute(f.fx(), 17, cut) == null);
}

test "station panel D195: sections resize and swap, a layout is saved, named, recalled and kept in prefs" {
    var f = try F.init(testing.allocator, 1700, 1000);
    defer f.deinit();
    const s = &f.v.station;
    const a = try f.at(.divide, 0);
    try f.drag(a, .{ a[0] + 90, a[1] });
    try testing.expect(s.arr.cols[0] > 0.3);
    const b = try f.at(.divide, 6);
    try f.drag(b, .{ b[0] + 40, b[1] - 60 });
    try testing.expect(s.arr.rows < 0.48);
    try f.drag(try f.at(.grab, 0), try f.at(.grab, 5));
    try testing.expectEqual(@as(u8, 5), s.arr.order[0]);
    try testing.expectEqual(@as(u8, 0), s.arr.order[5]);
    const mine = s.arr;
    try f.click(.arrs, 0);
    try f.click(.arr_save, 0);
    try key(&f, .backspace, .{ .cmd = true });
    try f.v.inject(.{ .text = .{ .text = "Bass work" } });
    try f.frame();
    try key(&f, .enter, .{});
    try testing.expectEqualStrings("Bass work", s.saved[0].nameOf());
    try f.click(.arr_reset, 0);
    try testing.expect(s.arr.eql(&.{}));
    try f.click(.arrs, 0);
    try f.click(.arr_row, 0);
    try testing.expect(s.arr.eql(&mine));
    s.scene = 1;
    s.lfo = 7;
    // through the prefs file and back
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const h0 = av.prefsKey(&f.v);
    try av.writePrefs(&f.v, &aw.writer);
    const src = try testing.allocator.dupeZ(u8, aw.written());
    defer testing.allocator.free(src);
    s.* = .{};
    try testing.expect(av.prefsKey(&f.v) != h0);
    try testing.expect(av.readPrefs(&f.v, src));
    try testing.expect(s.arr.eql(&mine));
    try testing.expectEqualStrings("Bass work", s.saved[0].nameOf());
    try testing.expectEqual([2]u8{ 1, 7 }, .{ s.scene, s.lfo });
    // a double-click puts a divider back, and a saved layout can go
    s.arr = .{ .rows = 0.7 };
    try f.frame();
    try f.frame();
    try doubleClick(&f, try f.at(.divide, 6));
    try testing.expectEqual(@as(f32, 0.5), s.arr.rows);
    try f.click(.arrs, 0);
    try f.click(.arr_del, 0);
    try testing.expectEqual(@as(u8, 0), s.n_saved);
}

test "station patch view: add, cable, route, reorder and remove, each one undo step" {
    const P = st.patch;
    var f = try F.init(testing.allocator, 2300, 1300);
    defer f.deinit();
    try f.click(.design, 1);
    const kind = struct {
        fn at(q: *F, k: usize) f32 {
            return q.fx()[S.fxType(S.fx_order[k])];
        }
    }.at;
    // three effects at the end of the chain
    for (12..16) |k| if (kind(&f, k) != 0) try f.click(.mod_del, P.fx + k);
    const start = f.fx().*;
    for ([_]usize{ 1, 9, 11 }) |ty| {
        try f.click(.add, 2);
        try f.click(.add_row, 32 + ty);
    }
    try testing.expectEqual([3]f32{ 1, 9, 11 }, .{ kind(&f, 12), kind(&f, 13), kind(&f, 14) });
    // the first carried onto the last: the others close up
    try f.drag(try f.at(.mod, P.fx + 12), try f.at(.mod, P.fx + 14));
    try testing.expectEqual([3]f32{ 9, 11, 1 }, .{ kind(&f, 12), kind(&f, 13), kind(&f, 14) });
    _ = try f.h.undo(f.gpa, &f.p);
    try testing.expectEqual([3]f32{ 1, 9, 11 }, .{ kind(&f, 12), kind(&f, 13), kind(&f, 14) });
    try f.frame();
    // over to the sends
    try f.drag(try f.at(.mod, P.fx + 13), try f.at(.add, 1));
    try testing.expectEqual(@as(f32, 9), kind(&f, 8));
    _ = try f.h.undo(f.gpa, &f.p);
    // an LFO: shown, cabled by its plug, bead = depth, double-click = gone
    try f.click(.add, 2);
    try f.click(.add_row, 6);
    try testing.expectEqual(@as(u16, 1), @popCount(f.v.station.shown));
    const l: usize = @ctz(f.v.station.shown);
    const vol = S.at(0, S.s.volume);
    try f.drag(try f.at(.src, S.src_lfo1 + l), try f.knob(vol));
    const k = S.findRoute(f.fx(), S.src_lfo1 + l, vol).?;
    const bead = try f.at(.wire, k);
    try f.drag(bead, .{ bead[0], bead[1] - 36 });
    try testing.expectApproxEqAbs(@as(f32, 0.55), f.fx()[S.routeDepth(k)], 0.01);
    try doubleClick(&f, try f.at(.wire, k));
    try testing.expect(S.findRoute(f.fx(), S.src_lfo1 + l, vol) == null);
    // filters side by side: an oscillator plays into both, then one end comes off
    const ed = struct {
        fn set(q: *F, i: usize, x: f32) !void {
            _ = try q.h.do(q.gpa, &q.p, .{ .set_fx_param = .{ .device = q.dev_id, .param = @intCast(i), .value = x } }, 0);
        }
    }.set;
    try ed(&f, S.at(0, S.s.type1), 2);
    try ed(&f, S.at(0, S.s.type2), 5);
    try ed(&f, S.at(0, S.s.config), 3);
    try ed(&f, S.at(0, S.s.mix + 1), 0);
    try ed(&f, S.at(0, S.s.mix + 3), 0);
    try f.frame();
    try f.frame();
    const f2 = f.v.station.pv[0].box[P.filter + 1].?;
    try f.drag(try f.at(.jack, 0), .{ f2.x + 6, f2.y + f2.h - 4 });
    try testing.expectEqual(@as(f32, 1), f.fx()[S.at(0, S.s.mix + 3)]);
    try f.click(.unroute, 0);
    try testing.expectEqual(@as(f32, 2), f.fx()[S.at(0, S.s.mix + 3)]);
    // an automated effect stays where it is, so its lane keeps its meaning
    const loc = f.p.findDevice(f.dev_id).?;
    _ = try f.h.do(f.gpa, &f.p, .{ .add_auto_lane = .{ .track = f.p.tracks.items[loc.track].id, .addr = .{ .owner = f.dev_id, .param = @intCast(S.fxParam(S.fx_order[12], 0)) } } }, 0);
    try f.drag(try f.at(.mod, P.fx + 12), try f.at(.mod, P.fx + 13));
    try testing.expectEqual([2]f32{ 1, 9 }, .{ kind(&f, 12), kind(&f, 13) });
    try f.click(.mod_del, P.filter + 1);
    try testing.expectEqual(@as(f32, 0), f.fx()[S.at(0, S.s.type2)]);
    _ = start;
}

test "station playing view: the pad moves two macros in one undo step, a sound loads from the open list" {
    var f = try F.init(testing.allocator, 1700, 1000);
    defer f.deinit();
    try f.click(.design, 2);
    const m = try f.at(.pad, 0);
    try f.drag(m, .{ m[0] + 60, m[1] - 60 });
    try testing.expect(f.fx()[S.macro0] > 0.55 and f.fx()[S.macro0 + 1] > 0.55);
    _ = try f.h.undo(f.gpa, &f.p);
    try testing.expectEqual(@as(f32, 0), f.fx()[S.macro0]);
    try testing.expectEqual(@as(f32, 0), f.fx()[S.macro0 + 1]);
    try f.click(.pad_axis, 1);
    try testing.expectEqual(@as(u8, 2), f.v.station.arr.xy[1]);
    try f.click(.preset_cat, 0);
    try f.click(.preset_row, 0);
    try testing.expectEqual(@as(usize, 1), f.notes_on);
}

test "station panel: text on filled buttons reaches 4.5:1 on any colour" {
    const th = @import("theme.zig");
    var t: @import("tokens.zig").Tokens = .{};
    for ([_]u32{ 0, 0xff202020, 0xfff0f0f0 }) |own| {
        t.text_on_accent = own;
        var i: u32 = 0;
        while (i < 4096) : (i += 1) {
            const bg = 0xff000000 | (i & 15) * 17 | ((i >> 4) & 15) * 17 << 8 | (i >> 8) * 17 << 16;
            try testing.expect(th.contrast(st.onColor(&t, bg), bg) >= 4.5);
        }
    }
}

fn vantage() ?@import("tokens.zig").Tokens {
    var x = @import("theme.zig").Store.init(testing.allocator, "design/tokens.json", "design/themes");
    defer x.deinit();
    return x.load("vantage") catch null; // away from the repo root: nothing to check
}

test "station HUD look: same targets in the same places as in every other look, except the cables' beads" {
    const tok = vantage() orelse return error.SkipZigTest;
    for ([_][2]f32{ .{ 1700, 1000 }, .{ 900, 560 } }) |wh| {
        var f = try F.init(testing.allocator, wh[0], wh[1]);
        defer f.deinit();
        const plain = f.v.tok;
        const l = f.p.findDevice(f.dev_id).?;
        S.presets.all[7].params(&f.p.tracks.items[l.track].devices.items[l.device].fx);
        for (std.enums.values(st.lay.Design)) |d| {
            f.v.station.arr.design = @intFromEnum(d);
            f.v.station.rack_design = d;
            f.v.setTokens(plain);
            try f.frame();
            try f.frame();
            const n = f.v.station.n_rec[0];
            const was = f.v.station.rec[0];
            f.v.setTokens(tok);
            try testing.expect(st.hud.on(&f.v.tok));
            try f.frame();
            try f.frame();
            try testing.expectEqual(n, f.v.station.n_rec[0]);
            for (was[0..n], f.v.station.rec[0][0..n]) |a, b| {
                try testing.expectEqual(a.code, b.code);
                if (!a.param and st.hitOf(a.code) == .wire) continue;
                try testing.expectEqual(a.r, b.r);
            }
        }
    }
}

test "station HUD look: motion is short, ends, and is off when the user or the system says so" {
    const tok = vantage() orelse return error.SkipZigTest;
    var f = try F.init(testing.allocator, 1700, 1000);
    defer f.deinit();
    f.v.setTokens(tok);
    var now: u64 = 1_000_000_000;
    f.v.anim.tick(now);
    try f.frame();
    const h = struct {
        /// Instances drawn `ms` after changing the scene.
        fn after(q: *F, t: *u64, ms: u64) !usize {
            q.v.station.scene ^= 1;
            try q.frame();
            t.* += ms * 1_000_000;
            q.v.anim.tick(t.*);
            try q.frame();
            return q.v.drawList().len;
        }
    };
    for ([_]?@import("anim.zig").Motion{ .on, .calm, .off, null }) |m| {
        f.v.anim.user = m;
        f.v.anim.os_reduce = m == null;
        for (0..4) |_| _ = try h.after(&f, &now, 90); // the clock's steps are at most 100 ms
        const moving = try h.after(&f, &now, 60);
        for (0..5) |_| {
            now += 90_000_000;
            f.v.anim.tick(now);
            try f.frame();
        }
        const rest = f.v.drawList().len;
        // one passing line in each of the two places on screen (rack and area)
        try testing.expectEqual(@as(usize, if (m == .on or m == .calm) 2 else 0), moving - rest);
    }
}

const C = core.project.station_curves;
const curves = core.project.curves;
fn curveRect(f: *F, h: st.Hit, i: usize) !@import("draw.zig").Rect {
    return (f.v.findNode(.{ .station = .{ .dev = f.dev_id, .code = st.code(h, i) } }) orelse return error.NoSuchNode).rect;
}
fn lfoShape(f: *F, slot: u8) ?core.project.Shape {
    const l = C.laneOf(&f.p.tracks.items[0], f.dev_id, slot) orelse return null;
    return l.shape;
}
fn setType(f: *F, lfo: usize, t: usize) !void {
    _ = try f.h.do(f.gpa, &f.p, .{ .set_fx_param = .{ .device = f.dev_id, .param = @intCast(S.lfoAt(0, lfo, 0)), .value = @floatFromInt(t) } }, 0);
    f.v.station.lfo = @intCast(lfo);
    f.v.station.big = .lfo;
    try f.frame();
    try f.frame();
}

test "station LFO steps: a stroke draws across them in one undo step; count, glide, flip, reverse, random" {
    var f = try F.init(testing.allocator, 1600, 1000);
    defer f.deinit();
    try setType(&f, 1, C.type_steps);
    const slot = C.slotOf(0, 1);
    try testing.expect(lfoShape(&f, slot) == null); // looking at it changes nothing
    const r = try curveRect(&f, .curve, 1 << 8);
    // from the first step's bottom to the last one's top
    try f.drag(.{ r.x + r.w / 16, r.y + r.h - 1 }, .{ r.x + r.w * 15 / 16, r.y + 1 });
    var s = lfoShape(&f, slot).?;
    try testing.expectEqual(@as(?usize, 8), C.stepCount(&s));
    try testing.expectEqual(@as(f32, 0), s.points[0].y);
    try testing.expectEqual(@as(f32, 1), s.points[7].y);
    for (0..7) |i| try testing.expect(s.points[i + 1].y >= s.points[i].y); // none jumped over
    try testing.expect(s.points[3].y > 0.2 and s.points[3].y < 0.7);
    _ = try f.h.undo(f.gpa, &f.p); // one step back: as before the stroke
    try testing.expect(lfoShape(&f, slot) == null);
    _ = try f.h.redo(f.gpa, &f.p);
    try f.frame();
    try f.click(.curve_tool, 1 << 8 | 1); // more
    try testing.expectEqual(@as(?usize, 9), C.stepCount(&lfoShape(&f, slot).?));
    try f.click(.curve_tool, 1 << 8 | 0);
    try testing.expectEqual(s.points, lfoShape(&f, slot).?.points);
    try f.click(.curve_tool, 1 << 8 | 2); // glide
    s = lfoShape(&f, slot).?;
    try testing.expect(C.isGlide(&s) and C.stepCount(&s) == @as(?usize, 8));
    try f.click(.curve_tool, 1 << 8 | 10); // flip
    try testing.expectEqual(@as(f32, 1), lfoShape(&f, slot).?.points[0].y);
    try f.click(.curve_tool, 1 << 8 | 11); // reverse
    try testing.expectEqual(@as(f32, 0), lfoShape(&f, slot).?.points[0].y);
    try f.click(.curve_tool, 1 << 8 | 3); // random
    const x = lfoShape(&f, slot).?;
    try testing.expect(C.stepCount(&x) == @as(?usize, 8) and C.isGlide(&x) and !std.meta.eql(x.points, s.points));
    // the other LFOs have no curve, and nothing shows up as a tool on the timeline
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[0].lanes.items.len);
    var it: usize = 0;
    for (f.v.nodes.items) |n| it += @intFromBool(n.target == .row);
    try testing.expectEqual(@as(usize, 0), it);
}

test "station LFO drawn: add, move, bend, remove a point, line types, a ready-made shape; Steps keeps the curve" {
    var f = try F.init(testing.allocator, 1600, 1000);
    defer f.deinit();
    try setType(&f, 0, C.type_drawn);
    const n0 = C.default(C.type_drawn).n;
    const r = try curveRect(&f, .curve, 0);
    // a click in the open adds a point, and the same press moves it: one undo step
    try f.drag(.{ r.x + r.w * 0.8, r.y + r.h * 0.3 }, .{ r.x + r.w * 0.75, r.y + r.h * 0.1 });
    var s = lfoShape(&f, 1).?;
    try testing.expectEqual(n0 + 1, s.n);
    try testing.expectApproxEqAbs(@as(f32, 0.75), s.points[3].x, 1e-4); // on the sixteenth
    try testing.expectApproxEqAbs(@as(f32, 0.9), s.points[3].y, 0.02);
    try testing.expectEqual(@as(?u8, 3), f.v.station.curve_pt);
    _ = try f.h.undo(f.gpa, &f.p);
    try testing.expect(lfoShape(&f, 1) == null);
    _ = try f.h.redo(f.gpa, &f.p);
    try f.frame();
    // the point again, from its own handle; the neighbours stop it
    const p = try f.at(.curve_pt, 3);
    try f.drag(p, .{ r.x + 2, p[1] });
    s = lfoShape(&f, 1).?;
    try testing.expectEqual(s.points[2].x, s.points[3].x);
    try testing.expect(s.valid());
    // the first and the last point only go up and down
    const e = try f.at(.curve_pt, 0);
    try f.drag(e, .{ e[0] + 60, r.y + r.h / 2 });
    s = lfoShape(&f, 1).?;
    try testing.expectEqual(@as(f32, 0), s.points[0].x);
    try testing.expectEqual(@as(f32, 0.5), s.points[0].y); // at rest, on the middle line
    // Option bends the line under the pointer
    const b0 = s.points[1].bend;
    try f.v.inject(.{ .pointer_down = .{ .x = r.x + r.w * 0.1, .y = r.y + 4, .mods = .{ .alt = true } } });
    try f.frame();
    try f.v.inject(.{ .pointer_move = .{ .x = r.x + r.w * 0.1, .y = r.y + 24, .mods = .{ .alt = true } } });
    try f.frame();
    try f.v.inject(.{ .pointer_up = .{ .x = r.x + r.w * 0.1, .y = r.y + 24 } });
    try f.frame();
    try f.frame();
    s = lfoShape(&f, 1).?;
    try testing.expect(s.points[1].bend != b0);
    try testing.expectEqual(n0 + 1, s.n);
    // the picked line's type (Hold), only that one
    try f.click(.curve_tool, 8);
    s = lfoShape(&f, 1).?;
    try testing.expectEqual(curves.Seg.hold, s.points[1].seg);
    try testing.expectEqual(curves.Seg.curve, s.points[2].seg);
    // Delete removes the picked point; after a click elsewhere the key is not ours
    f.v.station.curve_pt = 2;
    try key(&f, .delete, .{});
    try f.frame();
    try testing.expectEqual(n0, lfoShape(&f, 1).?.n);
    try testing.expect(f.v.station.curve_pt == null);
    // a double-click too
    try doubleClick(&f, try f.at(.curve_pt, 1));
    try testing.expectEqual(n0 - 1, lfoShape(&f, 1).?.n);
    // a ready-made shape
    try f.click(.curve_tool, 12);
    const k = core.project.curvePresetIndex("Trance gate 3-3-2").?;
    try f.click(.curve_shape, k);
    s = lfoShape(&f, 1).?;
    try testing.expectEqual(core.project.curve_presets[k].pts.len, s.n);
    // as steps it becomes 16 of them; the stored curve waits until the steps are changed
    try setType(&f, 0, C.type_steps);
    try testing.expectEqual(s, lfoShape(&f, 1).?);
    try f.click(.curve_tool, 0);
    try testing.expectEqual(@as(?usize, 15), C.stepCount(&lfoShape(&f, 1).?));
}

test "station LFO curves: the patch view's small picture draws them too, at every size" {
    var f = try F.init(testing.allocator, 1600, 1000);
    defer f.deinit();
    for ([_]usize{ C.type_steps, C.type_drawn }) |t| for ([_]usize{ 0, 7 }) |l| {
        try setType(&f, l, t);
        for (std.enums.values(@TypeOf(f.v.station.rack_design))) |d| for ([_]?st.Section{ null, .lfo }) |big| {
            f.v.station.arr.design = @intFromEnum(d);
            f.v.station.big = big;
            try f.frame();
            try f.frame();
            try testing.expect(f.v.station.n_rec[0] < f.v.station.rec[0].len);
        };
    };
    // drawn in the patch view: the same edit, and its module is picked
    f.v.station.arr.design = 1;
    f.v.station.big = null;
    f.v.station.shown = 1;
    f.v.station.insp = .osc;
    try setType(&f, 0, C.type_steps);
    f.v.station.big = null;
    f.v.station.insp = .osc;
    try f.frame();
    const r = try curveRect(&f, .curve, 0);
    try f.drag(.{ r.x + 3, r.y + 2 }, .{ r.x + 3, r.y + r.h - 2 });
    try testing.expect(lfoShape(&f, 1).?.points[0].y < 0.15);
    try testing.expectEqual(st.Section.lfo, f.v.station.insp);
}
