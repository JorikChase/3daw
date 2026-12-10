//! D94 pattern library list (patlib_ui.zig), headless: closed by default, the Patterns chip
//! opens it, genres step, a double-click applies to the current clip (role → Sampler Rack pad
//! by name), a drag onto an empty lane spot makes a new clip with the pattern, the audition
//! player sends note on / off at the pattern's times, export → import round-trips a clip.
const std = @import("std");
const core = @import("core");
const pf = @import("patterns");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const pat = @import("pattern_ui.zig");
const lib = @import("patlib_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const M = core.project;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    midi: core.Id = 0,
    mclip: core.Id = 0,
    /// Requests of the last frame other than edits.
    other: std.ArrayList(T.Request) = .empty,

    fn init(gpa: std.mem.Allocator) !F {
        var f: F = .{ .gpa = gpa, .p = .{}, .v = undefined };
        f.midi = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Beat"), .color = 0x9b7bff, .kind = .midi } })).created;
        f.mclip = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = f.midi, .start = 0, .length = 8 * tpq, .name = core.Name.from("Beat 1") } })).created;
        f.v = try View.init(gpa, tk.defaults());
        f.v.resize(1440, 900, 2);
        av.setDirs(&f.v, presetsDir(), null);
        _ = try av.openPreset(&f.v, "patterns_playlist");
        try f.frame();
        return f;
    }
    fn deinit(f: *F) void {
        f.other.deinit(f.gpa);
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, .{}, .{});
        f.other.clearRetainingCapacity();
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => try f.other.append(f.gpa, r),
        };
    }
    /// Apply the edits a direct call queued (outside `update`).
    fn direct(f: *F) !void {
        for (f.v.requests.items) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => {},
        };
        f.v.requests.clearRetainingCapacity();
    }
    fn press(f: *F, target: view.Target, clicks: u8) !void {
        const n = f.v.findNode(target) orelse return error.NotDrawn;
        const x = n.rect.x + n.rect.w / 2;
        const y = n.rect.y + n.rect.h / 2;
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .clicks = clicks } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn notesOf(f: *F, clip: core.Id) usize {
        const cl = @import("piano_ui.zig").clipOf(&f.p, clip) orelse return 0;
        var n: usize = 0;
        for (cl.nt.notes.items) |x| if (x.clip == cl.key) {
            n += 1;
        };
        return n;
    }
    fn hasKey(f: *F, clip: core.Id, key: u8) bool {
        const cl = @import("piano_ui.zig").clipOf(&f.p, clip) orelse return false;
        for (cl.nt.notes.items) |x| if (x.clip == cl.key and x.key == key) return true;
        return false;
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

/// Rendered hit count of library pattern `i` repeated over `win` ticks.
fn expected(l: *const pf.Library, i: usize, o: pf.RenderOpts, win: core.Tick) !usize {
    const e = l.at(i).?;
    const hits = try pf.render(testing.allocator, e.pattern, o);
    defer testing.allocator.free(hits);
    var n: usize = 0;
    var rep: core.Tick = 0;
    const plen = e.pattern.ticks();
    while (rep * plen < win) : (rep += 1) for (hits) |h| {
        if (rep * plen + h.tick < win) n += 1;
    };
    return n;
}

test "D94 pattern list: closed by default, opens from the chip, genres step, double-click fills the clip" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    f.v.pr.sel_clip = f.mclip;
    try f.frame();
    try testing.expect(!f.v.pr.pat_lib);
    try testing.expect(f.v.findNode(.{ .pattern_preset = 0 }) == null); // out of the way
    try f.press(.{ .step_act = @intFromEnum(pat.StepAct.patterns) }, 1);
    try f.frame();
    try testing.expect(f.v.pr.pat_lib);
    const l = f.v.pr.pat.lib orelse return error.NoLibrary;
    try testing.expectEqual(pf.lib.files.len, l.files.len);
    // the first genre's patterns are drawn as ≥ 24 pt rows with an audition button
    const n0 = f.v.findNode(.{ .pattern_preset = 0 }) orelse return error.NotDrawn;
    try testing.expect(n0.rect.h >= pat.min_hit and n0.rect.w >= 120);
    try testing.expect(f.v.findNode(.{ .pat_play = 0 }) != null);
    // › / ‹ step the genre (wrapping)
    try f.press(.{ .pat_ctl = @intFromEnum(lib.Ctl.genre_next) }, 1);
    try testing.expectEqual(@as(u16, 1), f.v.pr.pat.genre);
    const g1 = lib.genreStart(&l, 1);
    try testing.expect(f.v.findNode(.{ .pattern_preset = @intCast(g1) }) != null);
    try f.press(.{ .pat_ctl = @intFromEnum(lib.Ctl.genre_prev) }, 1);
    try f.press(.{ .pat_ctl = @intFromEnum(lib.Ctl.genre_prev) }, 1);
    try testing.expectEqual(@as(u16, @intCast(l.files.len - 1)), f.v.pr.pat.genre);
    try f.press(.{ .pat_ctl = @intFromEnum(lib.Ctl.genre_next) }, 1);
    // double-click: the pattern fills the 2-bar clip (1-bar pattern, twice), GM keys
    try f.press(.{ .pattern_preset = 0 }, 2);
    try f.frame();
    try testing.expectEqual(try expected(&l, 0, .{}, 8 * tpq), f.notesOf(f.mclip));
    try testing.expect(f.hasKey(f.mclip, 36));
    try testing.expectEqual(@as(u32, 1), f.v.pr.pat.applied);
    // again with another pattern: replaces, does not add
    try f.press(.{ .pattern_preset = 1 }, 2);
    try f.frame();
    try testing.expectEqual(try expected(&l, 1, .{}, 8 * tpq), f.notesOf(f.mclip));
    // closing the chip hides the list again
    try f.press(.{ .step_act = @intFromEnum(pat.StepAct.patterns) }, 1);
    try f.frame();
    try testing.expect(f.v.findNode(.{ .pattern_preset = 0 }) == null);
}

test "D94 pattern list: Sampler Rack pads by name, drag onto an empty lane spot makes a clip" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const gpa = testing.allocator;
    const dev = (try f.p.apply(gpa, .{ .set_instrument = .{ .track = f.midi, .kind = .drums } })).created;
    // a kit whose pads sit away from GM keys, named by sound
    for ([_]struct { u8, []const u8 }{ .{ 60, "808 Kick" }, .{ 61, "Snare tight" }, .{ 62, "Clap" }, .{ 63, "Closed hat" }, .{ 64, "Open hat" } }) |pd|
        _ = try f.p.apply(gpa, .{ .add_pad = .{ .device = dev, .note = pd[0], .name = core.Name.from(pd[1]) } });
    f.v.pr.sel_clip = f.mclip;
    f.v.pr.pat_lib = true;
    try f.frame();
    try f.frame();
    try f.press(.{ .pattern_preset = 0 }, 2); // House "Four on the floor": kick, clap, open hat, hat
    try f.frame();
    try testing.expect(f.hasKey(f.mclip, 60)); // kick → "808 Kick"
    try testing.expect(f.hasKey(f.mclip, 62)); // clap → "Clap"
    try testing.expect(f.hasKey(f.mclip, 64)); // open hat → "Open hat"
    try testing.expect(f.hasKey(f.mclip, 63)); // hat → "Closed hat"
    try testing.expect(!f.hasKey(f.mclip, 36) and !f.hasKey(f.mclip, 39));
    // the bass of the pattern does not go onto the rack
    try testing.expect(!f.hasKey(f.mclip, 48));
    try testing.expect(std.mem.indexOf(u8, f.v.pr.pat.msg(), "kick") != null);
    // drag pattern 2 onto the lane, 4 bars in, past the clip: a new clip with the pattern
    const L = f.v.layout();
    const ti = f.p.trackIndex(f.midi).?;
    var y: f32 = -1;
    var yy = L.lanes.y + 2;
    while (yy < L.lanes.y + L.lanes.h) : (yy += 2) if (f.v.trackAtY(L, &f.p, yy) == ti) {
        y = yy + 6;
        break;
    };
    try testing.expect(y > 0);
    const x = f.v.tickToX(L, 16 * tpq) + 2;
    const src = f.v.findNode(.{ .pattern_preset = 2 }).?.rect;
    try f.v.inject(.{ .pointer_down = .{ .x = src.x + 20, .y = src.y + src.h / 2 } });
    try f.frame();
    for (1..7) |s| {
        const k = @as(f32, @floatFromInt(s)) / 6;
        try f.v.inject(.{ .pointer_move = .{ .x = src.x + 20 + (x - src.x - 20) * k, .y = src.y + (y - src.y) * k } });
        try f.frame();
    }
    try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
    try f.frame(); // the clip is added
    try f.frame(); // the pattern goes into it
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[ti].midi_clips.items.len);
    const nc = f.p.tracks.items[ti].midi_clips.items[1];
    try testing.expectEqual(@as(core.Tick, 16 * tpq), nc.start);
    try testing.expect(f.notesOf(nc.id) > 0);
    try testing.expect(f.hasKey(nc.id, 60));
}

test "D94 pattern list: audition plays the pattern's hits on time, loops, stops on a second click" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    f.v.pr.sel_clip = f.mclip;
    f.v.pr.pat_lib = true;
    try f.frame();
    try f.press(.{ .pat_play = 0 }, 1);
    try testing.expect(f.v.pr.pat.aud != null);
    const a = f.v.pr.pat.aud.?;
    // 120 BPM: a 16-step bar lasts 2 s; at t = 0 the step-0 hits go, by 1.01 s half the bar
    const t0: u64 = 1_000_000_000;
    lib.tickAt(&f.v, &f.p, t0);
    var on0: usize = 0;
    for (a.hits) |h| {
        if (h.tick == 0) on0 += 1;
    }
    try testing.expectEqual(@as(u32, @intCast(on0)), f.v.pr.pat.aud_notes);
    lib.tickAt(&f.v, &f.p, t0 + 1_010_000_000);
    var half: usize = 0;
    for (a.hits) |h| {
        if (@as(f64, @floatFromInt(h.tick)) * a.tick_s <= 1.01) half += 1;
    }
    try testing.expectEqual(@as(u32, @intCast(half)), f.v.pr.pat.aud_notes);
    // the second pass starts at 2 s
    lib.tickAt(&f.v, &f.p, t0 + 2_000_000_000);
    try testing.expectEqual(@as(u32, @intCast(a.hits.len + on0)), f.v.pr.pat.aud_notes);
    try testing.expectEqual(@as(u32, 1), f.v.pr.pat.aud.?.pass);
    // the requests were note on / off on the clip's track
    var ons: usize = 0;
    for (f.v.requests.items) |r| switch (r) {
        .audition => |x| {
            try testing.expectEqual(f.midi, x.track);
            if (x.on) ons += 1;
        },
        else => {},
    };
    try testing.expect(ons > 0);
    // click again: stopped (every sounding key released)
    try f.press(.{ .pat_play = 0 }, 1);
    try testing.expect(f.v.pr.pat.aud == null);
}

test "D94 pattern list: export the clip, import the file, apply it: the same notes" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    f.v.pr.sel_clip = f.mclip;
    f.v.pr.pat_lib = true;
    try f.frame();
    const l = f.v.pr.pat.lib.?;
    // a 32nd-grid trap pattern exported on a 16th grid loses detail, so use a 16th one
    const idx = l.find("Four on the floor").?;
    try testing.expect(lib.applyTo(&f.v, &f.p, f.mclip, idx));
    try f.direct();
    const before = f.notesOf(f.mclip);
    try testing.expect(before > 0);
    try f.press(.{ .pat_ctl = @intFromEnum(lib.Ctl.export_) }, 1);
    var zon: []const u8 = "";
    for (f.other.items) |r| switch (r) {
        .pattern_file => |pfr| switch (pfr) {
            .export_zon => |x| {
                zon = try testing.allocator.dupe(u8, x.zon);
                try testing.expect(std.mem.endsWith(u8, x.name, ".zon"));
            },
            else => {},
        },
        else => {},
    };
    defer testing.allocator.free(zon);
    try testing.expect(zon.len > 0);
    try lib.importText(&f.v, "/tmp/Beat 1.zon", zon);
    const l2 = f.v.pr.pat.lib.?;
    try testing.expectEqual(pf.lib.files.len + 1, l2.files.len);
    try testing.expectEqualStrings("My patterns", l2.files[l2.files.len - 1].genre);
    try testing.expect(std.mem.indexOf(u8, f.v.pr.pat.msg(), "Imported 1") != null);
    // into a second clip: the same notes
    const c2 = (try f.p.apply(testing.allocator, .{ .add_midi_clip = .{ .track = f.midi, .start = 16 * tpq, .length = 8 * tpq } })).created;
    try f.frame();
    try testing.expect(lib.applyTo(&f.v, &f.p, c2, l2.count() - 1));
    try f.direct();
    try testing.expectEqual(before, f.notesOf(c2));
    // a broken file is refused with a message, the library is unchanged
    try testing.expectError(error.BadPatternFile, lib.importText(&f.v, "x.zon", ".{ .format = \"other\", .version = 1, .genre = \"x\", .patterns = .{} }"));
    try testing.expectEqual(pf.lib.files.len + 1, f.v.pr.pat.lib.?.files.len);
    // .zon files dropped on the open list ask the app to import them
    const pr = f.v.pr.pat.panel;
    try f.v.inject(.{ .file_drop = .{ .x = pr.x + pr.w / 2, .y = pr.y + pr.h / 2, .paths = &.{"/tmp/a.zon"} } });
    try f.frame();
    var asked = false;
    for (f.other.items) |r| switch (r) {
        .pattern_file => |pfr| switch (pfr) {
            .import => |ps| asked = ps.len == 1,
            else => {},
        },
        else => {},
    };
    try testing.expect(asked);
}
