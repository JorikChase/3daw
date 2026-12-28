//! D142 Specimen Lab, driven like a user (headless): the Alien Studio's synth area swapped to the
//! Lab, edits through the R27 history (one undo step per drag / click / breed).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const lab = @import("lab_ui.zig");
const View = view.View;
const G = core.genome;
const S = core.fx.specimen;
const testing = std.testing;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    h: core.History = .{},
    v: View,
    dev_id: core.Id = 0,
    track: core.Id = 0,
    other: std.ArrayList(T.Request) = .empty,

    fn init(gpa: std.mem.Allocator) !F {
        var f: F = .{ .gpa = gpa, .p = .{}, .v = try View.init(gpa, tk.defaults()) };
        f.track = (try f.h.do(gpa, &f.p, .{ .add_track = .{ .name = core.Name.from("Alien"), .kind = .midi } }, 0)).created;
        f.dev_id = (try f.h.do(gpa, &f.p, .{ .set_instrument = .{ .track = f.track, .kind = .specimen } }, 0)).created;
        f.v.resize(1440, 900, 2);
        av.setDirs(&f.v, presetsDir(), null);
        av.openShipped(&f.v);
        _ = try av.openPreset(&f.v, "alien_studio");
        _ = try av.apply(&f.v, av.tree(&f.v).find("organism").?, .{ .set_editor = .specimen_lab });
        f.v.sel_track = f.track;
        try f.frame();
        return f;
    }
    fn deinit(f: *F) void {
        f.other.deinit(f.gpa);
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, .{}, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.h.do(f.gpa, &f.p, e.cmd, e.coalesce),
            .label_step => |x| f.h.labelLast(x.key, x.label),
            else => try f.other.append(f.gpa, r),
        };
    }
    fn dev(f: *F) *const core.Device {
        const l = f.p.findDevice(f.dev_id).?;
        return &f.p.tracks.items[l.track].devices.items[l.device];
    }
    fn rect(f: *F, h: lab.Hit, i: usize) @import("draw.zig").Rect {
        return (f.v.findNode(.{ .lab = lab.code(h, i) }) orelse @panic("no such Lab node")).rect;
    }
    fn mid(r: @import("draw.zig").Rect) [2]f32 {
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
    fn click(f: *F, x: f32, y: f32, mods: T.Mods) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .mods = mods } });
        try f.frame();
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y, .mods = mods } });
        try f.frame();
    }
    fn clickOn(f: *F, h: lab.Hit, i: usize, mods: T.Mods) !void {
        const m = mid(f.rect(h, i));
        try f.click(m[0], m[1], mods);
    }
    fn drag(f: *F, x0: f32, y0: f32, x1: f32, y1: f32) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x0, .y = y0 } });
        try f.frame();
        for (1..9) |s| {
            const k = @as(f32, @floatFromInt(s)) / 8;
            try f.v.inject(.{ .pointer_move = .{ .x = x0 + (x1 - x0) * k, .y = y0 + (y1 - y0) * k } });
            try f.frame();
        }
        try f.v.inject(.{ .pointer_up = .{ .x = x1, .y = y1 } });
        try f.frame();
    }
    fn head(f: *F) []const u8 {
        const t = f.h.tree.?;
        return t.nodes.items[t.head].labelSlice();
    }
    fn steps(f: *F) usize {
        return f.h.undo_stack.items.len;
    }
};

pub fn presetsDir() []const u8 {
    const P = struct {
        var buf: [512]u8 = undefined;
    };
    for ([_][]const u8{ "design/presets", "../../design/presets" }) |d| {
        const z = std.fmt.bufPrintZ(&P.buf, "{s}/3daw-default.zon", .{d}) catch continue;
        std.Io.Dir.cwd().access(std.testing.io, z, .{}) catch continue;
        return d;
    }
    return "design/presets";
}

test "D142 Lab: a range-ring drag resizes the star's ring (one undo step), a star drag moves it" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const r0 = f.dev().fx[S.star(0, S.star_range)];
    const n0 = f.steps();
    const h = F.mid(f.rect(.ring, 0));
    const L = &f.v.lab.L;
    try f.drag(h[0], h[1], h[0] + 0.6 * L.scale, h[1]);
    const r1 = f.dev().fx[S.star(0, S.star_range)];
    try testing.expectApproxEqAbs(r0 + 0.6, r1, 0.05);
    try testing.expectEqual(n0 + 1, f.steps());
    // the ring's handle followed the ring
    try testing.expectApproxEqAbs(h[0] + 0.6 * L.scale, F.mid(f.rect(.ring, 0))[0], 2);
    // never below the floor
    const h2 = F.mid(f.rect(.ring, 0));
    const sc = F.mid(f.rect(.star, 0));
    try f.drag(h2[0], h2[1], sc[0] + 1, sc[1]);
    try testing.expectEqual(@as(f32, 0.35), f.dev().fx[S.star(0, S.star_range)]);
    // undo brings the ring back
    _ = try f.h.undo(f.gpa, &f.p);
    try testing.expectApproxEqAbs(r1, f.dev().fx[S.star(0, S.star_range)], 1e-6);
    // drag the star itself to the top of the ring
    const s = F.mid(f.rect(.star, 1));
    try f.drag(s[0], s[1], L.cx, L.cy - 1.0 * L.scale);
    try testing.expectApproxEqAbs(@as(f32, 90), f.dev().fx[S.star(1, S.star_angle)], 1);
    try testing.expectApproxEqAbs(@as(f32, 1), f.dev().fx[S.star(1, S.star_dist)], 0.02);
}

test "D142 Lab: bands open one at a time (progressive disclosure); gene sliders and locks edit the DNA" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    // band 0 is open: its genes have sliders, band 2's do not
    try testing.expect(f.v.findNode(.{ .lab = lab.code(.gene, 0) }) != null);
    try testing.expect(f.v.findNode(.{ .lab = lab.code(.gene, 10) }) == null);
    try f.clickOn(.band, 2, .{});
    try testing.expect(f.v.findNode(.{ .lab = lab.code(.gene, 0) }) == null);
    const g = f.rect(.gene, 10);
    // drag the Cutoff gene to +0.5
    const n0 = f.steps();
    try f.drag(g.x + g.w / 2, g.y + g.h / 2, g.x + g.w * 0.75, g.y + g.h / 2);
    try testing.expectApproxEqAbs(@as(f32, 0.5), f.dev().fx[S.dna0 + 10], 0.02);
    try testing.expectEqual(n0 + 1, f.steps());
    // the sounding genome moved by it
    const base = G.toDna(&G.Genome.fromSeed(1));
    const now = G.toDna(&G.genomeOf(&f.dev().fx, 0));
    try testing.expectApproxEqAbs(@min(1, base[10] + f.dev().fx[S.dna0 + 10]), now[10], 1e-3);
    // a double-click puts it back
    const gm = F.mid(f.rect(.gene, 10));
    try f.v.inject(.{ .pointer_down = .{ .x = gm[0], .y = gm[1], .clicks = 2 } });
    try f.frame();
    try f.v.inject(.{ .pointer_up = .{ .x = gm[0], .y = gm[1] } });
    try f.frame();
    try testing.expectEqual(@as(f32, 0), f.dev().fx[S.dna0 + 10]);
    // lock Resonance
    try f.clickOn(.lock, 11, .{});
    try testing.expect(G.locked(G.locksOf(&f.dev().fx), 11));
    try f.clickOn(.lock, 11, .{});
    try testing.expect(!G.locked(G.locksOf(&f.dev().fx), 11));
    // clicking the open band folds it
    try f.clickOn(.band, 2, .{});
    try testing.expect(f.v.lab.open_band == null);
}

test "D142 Lab: Branches mode, Atonality and Grow All; a branch click auditions that branch" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.clickOn(.mode, 2, .{}); // Velocity
    try testing.expectEqual(@as(f32, 2), f.dev().fx[S.branch_mode]);
    const m = f.rect(.macro, 0);
    try f.drag(m.x + 1, m.y + m.h / 2, m.x + m.w * 0.6, m.y + m.h / 2);
    try testing.expectApproxEqAbs(@as(f32, 0.6), f.dev().fx[S.atonality], 0.02);
    f.other.clearRetainingCapacity();
    try f.clickOn(.branch, 4, .{});
    var on: ?T.Request = null;
    var off = false;
    for (f.other.items) |r| if (r == .audition) {
        if (r.audition.on) on = r else off = true;
    };
    try testing.expect(on != null and off);
    var out: [4]u8 = undefined;
    _ = G.pickBranches(.velocity, on.?.audition.key, on.?.audition.velocity, &out);
    try testing.expectEqual(@as(u8, 4), out[0]);
    try testing.expectEqual(f.track, on.?.audition.track);
}

test "D142 Lab: six slots store, recall (shift-click overwrites) and clear; breeding is one undo step" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.clickOn(.slot, 0, .{}); // empty: store
    try testing.expect(f.dev().slots[0].used);
    const stored = f.dev().fx;
    // breed: one step, a new sound
    const n0 = f.steps();
    try f.clickOn(.act, 0, .{});
    try testing.expectEqual(n0 + 1, f.steps());
    try testing.expectEqualStrings("breed_specimen", f.head());
    try testing.expect(!std.mem.eql(f32, &stored, &f.dev().fx));
    try testing.expectEqualSlices(f32, &lab.breedParams(&stored), &f.dev().fx);
    // recall slot 1: the stored sound is back
    try f.clickOn(.slot, 0, .{});
    try testing.expectEqualSlices(f32, &stored, &f.dev().fx);
    try testing.expectEqualStrings("recall_specimen", f.head());
    // breed again, shift-click: overwrite
    try f.clickOn(.act, 0, .{});
    const bred = f.dev().fx;
    try f.clickOn(.slot, 0, .{ .shift = true });
    try testing.expectEqualSlices(f32, bred[0..core.fx.common_params], &f.dev().slots[0].fx);
    // clear it
    try f.clickOn(.slot_clear, 0, .{});
    try testing.expect(!f.dev().slots[0].used);
    try testing.expect(f.v.findNode(.{ .lab = lab.code(.slot_clear, 0) }) == null);
    // Export / Import / Render ask the app
    f.other.clearRetainingCapacity();
    try f.clickOn(.act, 1, .{});
    try f.clickOn(.act, 2, .{});
    try f.clickOn(.act, 4, .{});
    try testing.expectEqual(@as(usize, 3), f.other.items.len);
    try testing.expect(f.other.items[0] == .specimen_file and f.other.items[0].specimen_file.op == .save);
    try testing.expect(f.other.items[1] == .specimen_file and f.other.items[1].specimen_file.op == .open);
    try testing.expect(f.other.items[2] == .render_dialog);
    // two presses in a row are two steps (every press gets its own undo key)
    const n1 = f.steps();
    try f.clickOn(.star_on, 1, .{});
    try f.clickOn(.star_on, 1, .{});
    try f.clickOn(.mode, 1, .{});
    try testing.expectEqual(n1 + 3, f.steps());
    // REC arms the Specimen's track and records
    f.other.clearRetainingCapacity();
    try f.clickOn(.act, 3, .{});
    try testing.expect(f.p.tracks.items[0].arm);
    try testing.expect(f.other.items[0] == .transport and f.other.items[0].transport == .record);
}

test "D142 Lab: MCP tree names every control; without a Specimen it offers to add one" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    try f.v.writeTree(&buf.writer, &f.p, .{});
    const s = buf.written();
    for ([_][]const u8{ "\"lab\"", "lab.ring.0", "lab.ring.1", "lab.star.0", "lab.branch.11", "lab.mode.4", "lab.macro.1", "lab.band.2", "lab.gene.00", "lab.lock.04", "lab.slot.5", "lab.act.breed", "lab.act.rec" }) |id|
        if (std.mem.indexOf(u8, s, id) == null) {
            std.debug.print("missing {s}\n", .{id});
            return error.Missing;
        };
    // a project without one
    var g = try F.init(testing.allocator);
    defer g.deinit();
    _ = try g.h.do(g.gpa, &g.p, .{ .remove_device = .{ .device = g.dev_id } }, 0);
    try g.frame();
    const add = F.mid(g.rect(.add, 0));
    try g.click(add[0], add[1], .{});
    try testing.expect(g.p.tracks.items[0].devices.items.len == 1 and g.p.tracks.items[0].devices.items[0].kind == .specimen);
}

test "D149 Lab from 3MAGIC: the Lab chip opens the same Lab for the selected Specimen; undo spans both; non-Specimen gives a hint" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const magic = @import("magic_ui.zig");
    // an edit in the Alien Studio's Lab
    try f.clickOn(.mode, 2, .{}); // Velocity
    const label_alien = try testing.allocator.dupe(u8, f.head());
    defer testing.allocator.free(label_alien);
    const n0 = f.steps();
    // the 3MAGIC workspace; an EQ on the same track selected: the chip only hints
    _ = try av.openPreset(&f.v, "3magic");
    const eq = (try f.h.do(f.gpa, &f.p, .{ .add_device = .{ .track = f.track, .kind = .eq } }, 0)).created;
    f.v.sel_device = eq;
    try f.frame();
    const grid = av.tree(&f.v).find("grid").?;
    try testing.expectEqual(@import("area_tree.zig").Editor.magic, av.tree(&f.v).nodes[grid].editor);
    const chip = F.mid((f.v.findNode(.{ .magic_tool = 102 }) orelse return error.NoChip).rect);
    try f.click(chip[0], chip[1], .{});
    try testing.expectEqual(@import("area_tree.zig").Editor.magic, av.tree(&f.v).nodes[grid].editor);
    try testing.expect(magic.labHint(&f.v) != null);
    try testing.expect(std.mem.indexOf(u8, magic.labHint(&f.v).?, "Not a Specimen") != null);
    // the hint goes with the selection
    f.v.sel_device = null;
    try f.frame();
    try testing.expect(magic.labHint(&f.v) == null);
    // the Specimen selected: the chip opens the Lab in the grid area, on that device
    f.v.sel_device = f.dev_id;
    try f.frame();
    try f.click(chip[0], chip[1], .{});
    try testing.expectEqual(@import("area_tree.zig").Editor.specimen_lab, av.tree(&f.v).nodes[grid].editor);
    try testing.expectEqual(f.dev_id, f.v.lab.dev);
    try testing.expectEqual(@as(f32, 2), f.dev().fx[S.branch_mode]); // the Alien Studio's edit is here
    try f.clickOn(.mode, 3, .{});
    try testing.expectEqual(@as(f32, 3), f.dev().fx[S.branch_mode]);
    // the same History name as from the Alien Studio, and one undo stack across both
    try testing.expectEqualStrings(label_alien, f.head());
    try testing.expectEqual(n0 + 2, f.steps()); // EQ added + the mode click
    try testing.expect(try f.h.undo(f.gpa, &f.p)); // mode (3MAGIC Lab)
    try testing.expectEqual(@as(f32, 2), f.dev().fx[S.branch_mode]);
    try testing.expect(try f.h.undo(f.gpa, &f.p)); // the EQ
    try testing.expect(try f.h.undo(f.gpa, &f.p)); // mode (Alien Studio Lab)
    try testing.expectEqual(@as(f32, 0), f.dev().fx[S.branch_mode]);
    // ⌘⌥Y's view switch takes the grid back to 3MAGIC
    _ = try av.apply(&f.v, grid, .swap);
    try testing.expectEqual(@import("area_tree.zig").Editor.magic, av.tree(&f.v).nodes[grid].editor);
}
