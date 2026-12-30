//! Headless tests for the D166 ? menu and workflow guides (guide_ui.zig, design/guides).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const guide = @import("guide_ui.zig");
const lib = @import("guide_lib");
const View = view.View;
const testing = std.testing;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T1"), .color = 0x4c9bff } });
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        return .{ .gpa = gpa, .p = p, .v = v };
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
    fn click(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn clickRect(f: *F, r: @import("draw.zig").Rect) !void {
        try f.click(r.x + r.w / 2, r.y + r.h / 2);
    }
    fn item(f: *F, prefix: []const u8) ?u8 {
        const s = &f.v.ctx;
        for (s.items[0..s.n], 0..) |*it, k| if (std.mem.startsWith(u8, it.text(), prefix)) return @intCast(k);
        return null;
    }
};

test "guides: every shipped guide parses, has steps that can finish and can be shown" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const gs = guide.guides(&f.v);
    try testing.expectEqual(lib.files.len, gs.len);
    try testing.expectEqual(@as(u8, 0), f.v.guide.load_error_len);
    var ids: [8][]const u8 = undefined;
    for (gs, 0..) |g, k| {
        ids[k] = g.id;
        for (ids[0..k]) |o| try testing.expect(!std.mem.eql(u8, o, g.id)); // ids are unique
        try testing.expect(g.menu.len > 0 and g.menu.len <= 30); // fits the menu (40 with "Guide: ")
        for (g.steps) |s| {
            try testing.expect(s.say.len > 0 and s.say.len <= 100); // one short sentence
            try testing.expect(s.done.len > 0); // it can be done …
            try testing.expect(s.show.len > 0); // … and shown
            for (s.done) |c| if (c == .key) try testing.expect(guide.parseChord(c.key) != null);
            for (s.show) |a| if (a == .key) try testing.expect(guide.parseChord(a.key) != null);
        }
    }
    // the default workflow (D122) comes first
    try testing.expectEqualStrings("default", gs[0].id);
}

test "guides: target patterns, chords" {
    try testing.expect(guide.match("arrangement.track.*.midi_clip.*", "arrangement.track.2.midi_clip.29", ""));
    try testing.expect(!guide.match("arrangement.track.*.midi_clip.*", "arrangement.track.2.clip.29", ""));
    try testing.expect(guide.match("ctx_menu.item*|Alien", "ctx_menu.item.3", "Alien Studio"));
    try testing.expect(!guide.match("ctx_menu.item*|Alien", "ctx_menu.item.3", "3MAGIC"));
    try testing.expect(guide.match("transport.play", "transport.play", ""));
    try testing.expect(!guide.match("transport.play", "transport.player", ""));
    const c = guide.parseChord("shift+cmd+m").?;
    try testing.expectEqual(T.Key.m, c.key);
    try testing.expect(c.mods.cmd and c.mods.shift and !c.mods.alt);
    try testing.expectEqual(T.Key.enter, guide.parseChord("return").?.key);
    try testing.expectEqual(T.Key.slash, guide.parseChord("cmd+?").?.key);
    try testing.expect(guide.parseChord("cmd+nokey") == null);
}

test "guides: ? opens a menu (not a popup): Report a problem, the guides, shortcuts" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    try f.clickRect(guide.helpRect(f.v.layout()));
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .help and f.v.ctx.style == .list);
    try testing.expect(f.item("Report a problem") != null);
    try testing.expect(f.item("Guide: ") != null);
    try testing.expect(f.item("Keyboard shortcuts") != null);
    try testing.expect(f.item("Report an issue") == null); // the right-click entry is not repeated
    // Report a problem: the D157 strip, nothing sent yet, clean clearance below the top bar
    @import("ctx_menu.zig").choose(&f.v, f.item("Report a problem").?);
    try f.frame();
    try testing.expect(f.v.dt.report.open);
    const L = f.v.layout();
    try testing.expect(@import("devtools/report.zig").geo(&f.v).box.y >= L.top.y + L.top.h + 4);
}

test "guides: a step moves on when the real control is used; Skip, Back, Exit and Resume" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    guide.start(&f.v, guide.indexOf(&f.v, "report").?, 0); // step 1: click ? in the top bar
    try f.frame();
    try f.frame();
    try f.frame(); // the baseline
    try testing.expect(f.v.guide.active);
    try testing.expectEqual(@as(u16, 0), f.v.guide.step);
    try testing.expect(f.v.guide.target_visible);
    // the user clicks the outlined ? button: the menu opens, the step is done
    try f.clickRect(guide.helpRect(f.v.layout()));
    try f.frame();
    try testing.expectEqual(@as(u16, 1), f.v.guide.step);
    try testing.expectEqual(guide.Outcome.done, f.v.guide.outcomes[0]);
    // Skip, Back
    guide.skip(&f.v);
    try testing.expectEqual(@as(u16, 2), f.v.guide.step);
    try testing.expectEqual(guide.Outcome.skipped, f.v.guide.outcomes[1]);
    guide.back(&f.v);
    try testing.expectEqual(@as(u16, 1), f.v.guide.step);
    // Exit keeps the place; the ? menu offers Resume
    guide.exit(&f.v);
    try testing.expect(!f.v.guide.active);
    @import("ctx_menu.zig").close(&f.v);
    try f.frame();
    try f.clickRect(guide.helpRect(f.v.layout()));
    try testing.expect(f.item("Resume: ") != null);
    @import("ctx_menu.zig").choose(&f.v, f.item("Resume: ").?);
    try testing.expect(f.v.guide.active);
    try testing.expectEqual(@as(u16, 1), f.v.guide.step);
}

test "guides: the card's buttons take the click, and Show me clicks the control itself" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    guide.start(&f.v, guide.indexOf(&f.v, "report").?, 0);
    for (0..3) |_| try f.frame();
    const g = guide.geo(&f.v);
    try testing.expect(!g.box.contains(guide.helpRect(f.v.layout()).x + 5, guide.helpRect(f.v.layout()).y + 5)); // never on the control
    try f.clickRect(g.btns[@intFromEnum(guide.Btn.show)]);
    for (0..6) |_| try f.frame();
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .help); // Show me opened the ? menu
    try testing.expectEqual(@as(u16, 1), f.v.guide.step);
    try testing.expectEqual(guide.Outcome.shown, f.v.guide.outcomes[0]);
}
