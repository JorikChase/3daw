//! Headless tests for the ⌘? shortcuts overlay (help_ui.zig, docs/guide).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const wsp = @import("workspace.zig");
const help = @import("help_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    reqs: std.ArrayList(T.Request) = .empty,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        for (0..2) |i| {
            var b: [16]u8 = undefined;
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})), .color = 0x4c9bff } })).created;
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq, .name = core.Name.from("a") } });
        }
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        return .{ .gpa = gpa, .p = p, .v = v };
    }
    fn deinit(f: *F) void {
        f.reqs.deinit(f.gpa);
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        f.reqs.clearRetainingCapacity();
        const reqs = f.v.update(&f.p, .{}, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => try f.reqs.append(f.gpa, r),
        };
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn hover(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_move = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn tree(f: *F, buf: []u8) ![]const u8 {
        var w = std.Io.Writer.fixed(buf);
        try f.v.writeTree(&w, &f.p, .{});
        return w.buffered();
    }
    fn entries(f: *F, out: *[help.max_entries]help.Entry, chords: *[help.max_entries][24]u8) []const help.Entry {
        return out[0..help.build(&f.v, f.v.help.panel, out, chords)];
    }
};

const chord: T.Mods = .{ .cmd = true, .shift = true };

fn has(es: []const help.Entry, what: []const u8) bool {
    for (es) |e| if (e.title == null and std.mem.eql(u8, e.what, what)) return true;
    return false;
}

test "help: ⌘? opens the shortcuts for the panel under the pointer; Esc and ⌘? close it" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    const L = f.v.layout();
    // over the arrangement lanes
    try f.hover(L.lanes.x + 200, L.lanes.y + 10);
    try f.key(.slash, chord);
    try testing.expect(f.v.help.open);
    try testing.expectEqual(help.State{ .open = true, .panel = .arrangement, .opened_ns = 0 }, f.v.help);
    var buf: [256 * 1024]u8 = undefined;
    const tr = try f.tree(&buf);
    try testing.expect(std.mem.indexOf(u8, tr, "\"id\":\"help\"") != null);
    try testing.expect(std.mem.indexOf(u8, tr, "Zoom to the selection") != null);
    // D115: F1–F8 are the activators, ⌘R renames, ⇧⌘R is the render dialog (as in Live)
    try testing.expect(std.mem.indexOf(u8, tr, "Activator of track 1–8") != null);
    try testing.expect(std.mem.indexOf(u8, tr, "Rename the selected track or clip") != null);
    try testing.expect(std.mem.indexOf(u8, tr, "Render dialog (Export Audio) on the current selection") != null);
    try f.key(.escape, .{});
    try testing.expect(!f.v.help.open);
    // over the track headers: the track keys
    try f.hover(L.lanes.x - 20, L.lanes.y + 10);
    try f.key(.slash, chord);
    try testing.expectEqual(@as(@TypeOf(f.v.help.panel), .headers), f.v.help.panel);
    try f.key(.slash, chord); // the chord again closes
    try testing.expect(!f.v.help.open);
    // ⌘/ (no Shift) works too, for keyboards where "?" is elsewhere
    try f.key(.slash, .{ .cmd = true });
    try testing.expect(f.v.help.open);
}

test "help: non-modal — another key closes it and still works; the closing click does nothing else" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    try f.key(.slash, chord);
    try f.key(.space, .{});
    try testing.expect(!f.v.help.open);
    var play = false;
    for (f.reqs.items) |r| if (r == .transport and r.transport == .toggle_play) {
        play = true;
    };
    try testing.expect(play);
    // a click on a clip while open: closes, selects nothing
    try f.key(.slash, chord);
    const L = f.v.layout();
    const cr = f.v.clipRect(L, 0, &f.p.tracks.items[0].clips.items[0]);
    try f.v.inject(.{ .pointer_down = .{ .x = cr.x + 4, .y = cr.y + cr.h / 2 } });
    try f.v.inject(.{ .pointer_up = .{ .x = cr.x + 4, .y = cr.y + cr.h / 2 } });
    try f.frame();
    try testing.expect(!f.v.help.open);
    try testing.expect(f.v.sel_clip == null);
}

test "help: lists only workspace keys that work; Tab rows give way to the preset's" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\.{ .id = "x", .label = "Test WS", .root = .{ .id = "window", .kind = .column, .children = .{
        \\  .{ .id = "control_bar", .kind = .bar, .size = 40, .editor = "control_bar" },
        \\  .{ .id = "main", .kind = .area, .editor = "arrangement", .alts = .{ "arrangement", "session" } } } },
        \\  .toggles = .{
        \\    .{ .action = "view.main.swap", .mac = "Tab", .kind = .swap, .target = "main" },
        \\    .{ .action = "area.maximize", .mac = "Cmd+Shift+M", .kind = .mode },
        \\    .{ .action = "mode.automation", .mac = "A", .kind = .mode },
        \\    .{ .action = "view.video", .mac = "Cmd+Opt+V" } } }
    ;
    const ws = try wsp.parse(arena.allocator(), src, null);
    const w = try av.newWs(testing.allocator, &ws, true);
    try f.v.ws.list.append(testing.allocator, w);
    av.switchTo(&f.v, f.v.ws.list.items.len - 1);
    try f.frame();
    try f.key(.slash, chord);
    var out: [help.max_entries]help.Entry = undefined;
    var chords: [help.max_entries][24]u8 = undefined;
    const es = f.entries(&out, &chords);
    try testing.expect(has(es, "Swap the main view (Session / Arrangement)"));
    try testing.expect(has(es, "Maximise / restore the area"));
    try testing.expect(!has(es, "mode.automation")); // falls through in runBinding: not listed
    try testing.expect(!has(es, "view.video")); // no target: not listed
    try testing.expect(!has(es, "Next control (Return presses it)")); // Tab belongs to the preset here
    try testing.expect(has(es, "Hide / show the bottom area")); // Shift+Tab does not
    var titled = false;
    for (es) |e| if (e.title) |ti| if (std.mem.eql(u8, ti, "Test WS")) {
        titled = true;
    };
    try testing.expect(titled);
    // the chords as macOS writes them
    var cb: [24]u8 = undefined;
    try testing.expectEqualStrings("⇧⌘M", help.chordText(&cb, .m, .{ .cmd = true, .shift = true }));
    try testing.expectEqualStrings("⌥⌘B", help.chordText(&cb, .b, .{ .cmd = true, .alt = true }));
    try testing.expectEqualStrings("⌘?", help.chordText(&cb, .slash, chord));
    try testing.expectEqualStrings("F5", help.chordText(&cb, .f5, .{}));
}

test "help: D36 — instant unless motion.duration.fast is set; reduce motion and headless stay instant" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    try f.key(.slash, chord);
    try testing.expectEqual(@as(f32, 1), help.opacity(&f.v)); // token 0 (today)
    // a decision raising the token: fades in over 80 ms on a running clock
    f.v.tok.motion_fast_ms = 80;
    f.v.anim.tick(1_000_000_000);
    f.v.help.opened_ns = f.v.anim.now_ns;
    f.v.anim.tick(1_040_000_000);
    try testing.expectApproxEqAbs(@as(f32, 0.5), help.opacity(&f.v), 1e-3);
    f.v.anim.os_reduce = true; // macOS Reduce motion
    try testing.expectEqual(@as(f32, 1), help.opacity(&f.v));
    // tokens.json drives it
    const t = try tk.parse(testing.allocator, "{\"motion\":{\"duration\":{\"fast\":{\"value\":0}}}}", "dark");
    try testing.expectEqual(@as(f32, 0), t.motion_fast_ms);
    const t2 = try tk.parse(testing.allocator, "{\"motion\":{\"duration\":{\"fast\":{\"value\":120}}}}", "dark");
    try testing.expectEqual(@as(f32, 120), t2.motion_fast_ms);
}
