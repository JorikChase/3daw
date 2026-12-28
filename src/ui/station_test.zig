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
