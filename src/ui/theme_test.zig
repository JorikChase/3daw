//! D59 rule "a theme cannot change layout, ids or hit sizes", tested: the same project and
//! UI state drawn with Studio Dark and with each instrument look (Console, Terminal, Field,
//! Minimal) must give the same MCP
//! tree (ids, roles, bounds, states, values) and the same hit nodes, for the workspace and for
//! every tool editor. Also: every Console frame draws (no instance overflow) and the new
//! primitives appear where the look says.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const theme = @import("theme.zig");
const view = @import("view.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const Name = core.Name;

const kinds = [_]core.project.DeviceKind{ .eq, .compressor, .limiter, .multiband, .saturator, .delay, .reverb, .tune, .shaper };

fn project(gpa: std.mem.Allocator) !core.Project {
    var p: core.Project = .{};
    errdefer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
    for (0..3) |i| {
        var b: [16]u8 = undefined;
        const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})), .color = 0x4c9bff } })).created;
        _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq, .name = Name.from("a") } });
        _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 8 * tpq, .length = 8 * tpq, .name = Name.from("b") } });
        if (i == 0) for (kinds) |k| {
            _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = k } });
        };
    }
    return p;
}

/// Console tokens without touching the disk layout of the repo: resolve the shipped file if the
/// test runs from the repo root, else a minimal framed stand-in with the same keys.
fn consoleTokens(gpa: std.mem.Allocator) !tk.Tokens {
    var s = theme.Store.init(gpa, "design/tokens.json", "design/themes");
    defer s.deinit();
    if (s.load("console")) |t| return t else |_| {}
    const Files = struct {
        fn read(_: ?*const anyopaque, a: std.mem.Allocator, id: []const u8) ?[]u8 {
            if (!std.mem.eql(u8, id, "console")) return null;
            return a.dupe(u8,
                \\{"$theme":{"name":"Console","extends":"studio-dark"},
                \\ "shape":{"device":{"corner":"chamfer","size":10,"frame":"rim","stroke":2,"screws":true}},
                \\ "control":{"knob":"dial","meter":"led","handle":"diamond"},"type":{"case":"upper","numerals":"seg7"},
                \\ "viz":{"spectrum":"cells","waveform":"dots","curve":"dots"},"glow":1}
            ) catch null;
        }
    };
    return (try theme.resolve(gpa, "", .{ .read = Files.read }, "console")).tokens;
}

/// The R14 instrument looks that ship as files (null when the test runs away from the repo).
const skinned_looks = [_][]const u8{ "console", "terminal", "field", "minimal", "vantage" };

fn shippedTokens(gpa: std.mem.Allocator, id: []const u8) !?tk.Tokens {
    if (std.mem.eql(u8, id, "console")) return try consoleTokens(gpa);
    var s = theme.Store.init(gpa, "design/tokens.json", "design/themes");
    defer s.deinit();
    return s.load(id) catch null;
}

const Frame = struct { tree: []u8, nodes: []view.Node, n_instances: usize, kinds_seen: [16]usize };

fn render(gpa: std.mem.Allocator, p: *core.Project, tok: tk.Tokens, select: ?struct { track: core.Id, device: core.Id }, bottom_h: ?f32) !Frame {
    var v = try View.init(gpa, tok);
    defer v.deinit();
    v.resize(1440, 900, 2);
    if (bottom_h) |h| v.bottom_h[0] = h;
    if (select) |s| {
        v.sel_track = s.track;
        v.sel_device = s.device;
    }
    const st: T.Status = .{ .playhead = 2 * tpq, .meters = &.{ .{ .peak = .{ 0.5, 0.4 } }, .{}, .{} }, .master = .{ .peak = .{ 0.6, 0.6 } }, .fx_gr = &.{} };
    _ = v.update(p, st, .{});
    _ = v.update(p, st, .{}); // second frame: hover/reveal settle the same way in both looks
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try v.writeTree(&aw.writer, p, .{});
    var seen: [16]usize = @splat(0);
    for (v.drawList()) |i| seen[@min(15, i.kind & 0xff)] += 1;
    return .{ .tree = try aw.toOwnedSlice(), .nodes = try gpa.dupe(view.Node, v.nodes.items), .n_instances = v.n_instances, .kinds_seen = seen };
}

/// The look toggle reports which look is on (D77): the one node allowed to differ, in state
/// only. Returns the tree with that node's states cut out (allocated).
fn normalise(gpa: std.mem.Allocator, tree: []const u8) ![]u8 {
    const at = std.mem.indexOf(u8, tree, "\"id\":\"transport.theme\"") orelse return gpa.dupe(u8, tree);
    const st = std.mem.indexOfPos(u8, tree, at, "\"states\"") orelse return gpa.dupe(u8, tree);
    const end = std.mem.indexOfPos(u8, tree, st, "}") orelse return gpa.dupe(u8, tree);
    return std.mem.concat(gpa, u8, &.{ tree[0..st], tree[end + 1 ..] });
}

fn expectSameLayout(a: Frame, b: Frame) !void {
    const na = try normalise(testing.allocator, a.tree);
    defer testing.allocator.free(na);
    const nb = try normalise(testing.allocator, b.tree);
    defer testing.allocator.free(nb);
    try testing.expectEqualStrings(na, nb);
    try testing.expectEqual(a.nodes.len, b.nodes.len);
    for (a.nodes, b.nodes) |x, y| {
        try testing.expect(std.meta.eql(x.target, y.target));
        try testing.expectEqual(x.rect, y.rect);
        try testing.expectEqual(x.clip, y.clip);
    }
}

test "themes cannot change layout, ids or hit sizes: Studio vs every instrument look, workspace and every editor" {
    const gpa = testing.allocator;
    var p = try project(gpa);
    defer p.deinit(gpa);
    const studio = tk.defaults();
    const t0 = p.tracks.items[0].id;
    // workspace (default bottom height) and each tool editor in a tall area (D67)
    var cases: [kinds.len + 1]?struct { track: core.Id, device: core.Id } = undefined;
    cases[0] = null;
    for (p.tracks.items[0].devices.items, 0..) |d, i| cases[i + 1] = .{ .track = t0, .device = d.id };
    for (skinned_looks) |id| {
        const look = (try shippedTokens(gpa, id)) orelse continue;
        try testing.expect(look.look.skinned());
        for (cases, 0..) |sel, ci| {
            const bh: ?f32 = if (ci == 0) null else 520;
            const a = try render(gpa, &p, studio, if (sel) |s| .{ .track = s.track, .device = s.device } else null, bh);
            defer {
                gpa.free(a.tree);
                gpa.free(a.nodes);
            }
            const b = try render(gpa, &p, look, if (sel) |s| .{ .track = s.track, .device = s.device } else null, bh);
            defer {
                gpa.free(b.tree);
                gpa.free(b.nodes);
            }
            expectSameLayout(a, b) catch |e| {
                std.debug.print("layout differs: look {s}, case {d}\n", .{ id, ci });
                return e;
            };
            try testing.expect(b.n_instances < View.max_instances);
            // the instrument looks draw with the R14 primitives; Studio uses them only for crisp topbar icons (<= 6)
            const studio_prim = a.kinds_seen[@intFromEnum(draw.Kind.shape)] + a.kinds_seen[@intFromEnum(draw.Kind.arc)];
            try testing.expect(studio_prim <= 6);
            try testing.expect(b.kinds_seen[@intFromEnum(draw.Kind.shape)] > a.kinds_seen[@intFromEnum(draw.Kind.shape)]);
        }
    }
}

test "switching theme on a live view keeps the tree and bumps the theme generation" {
    const gpa = testing.allocator;
    var p = try project(gpa);
    defer p.deinit(gpa);
    var v = try View.init(gpa, tk.defaults());
    defer v.deinit();
    v.resize(1280, 800, 2);
    _ = v.update(&p, .{}, .{});
    var a: std.Io.Writer.Allocating = .init(gpa);
    defer a.deinit();
    try v.writeTree(&a.writer, &p, .{});
    const g0 = v.theme_gen;
    v.setTokens(try consoleTokens(gpa));
    try testing.expect(v.theme_gen != g0);
    _ = v.update(&p, .{}, .{});
    var b: std.Io.Writer.Allocating = .init(gpa);
    defer b.deinit();
    try v.writeTree(&b.writer, &p, .{});
    const na = try normalise(gpa, a.written());
    defer gpa.free(na);
    const nb = try normalise(gpa, b.written());
    defer gpa.free(nb);
    try testing.expectEqualStrings(na, nb);
    try testing.expectEqualStrings("console", v.tok.look.id.slice()); // (D122: no top-bar toggle node any more)
}

test "D122 looks live in the workspace menu: no top-bar toggle in any look; the menu switches" {
    const gpa = testing.allocator;
    var p = try project(gpa);
    defer p.deinit(gpa);
    var looks: [skinned_looks.len + 1]tk.Tokens = undefined;
    var nl: usize = 0;
    looks[nl] = tk.defaults();
    nl += 1;
    for (skinned_looks) |id| if (try shippedTokens(gpa, id)) |t| {
        looks[nl] = t;
        nl += 1;
    };
    const cm = @import("ctx_menu.zig");
    for (looks[0..nl]) |tok| {
        var v = try View.init(gpa, tok);
        defer v.deinit();
        v.resize(1440, 900, 2);
        _ = v.update(&p, .{}, .{});
        // the workspace menu button (D122: where the Console toggle and the tabs went)
        const n = v.findNode(.layouts_button) orelse return error.NoMenuButton;
        const R = view.transportRects(v.layout());
        try testing.expect(n.rect.x + n.rect.w <= R.meter.x); // clear of the master meter
        try v.inject(.{ .pointer_down = .{ .x = n.rect.x + 5, .y = n.rect.y + 5, .button = .right } });
        try v.inject(.{ .pointer_up = .{ .x = n.rect.x + 5, .y = n.rect.y + 5 } });
        _ = v.update(&p, .{}, .{});
        try testing.expect(v.ctx.open);
        // Look ▸ Console asks the app for it
        var lk: u8 = cm.nil;
        for (v.ctx.items[0..v.ctx.n], 0..) |it, k| if (it.parent == cm.nil and std.mem.startsWith(u8, it.text(), "Look: ")) {
            lk = @intCast(k);
        };
        try testing.expect(lk != cm.nil);
        var con: u8 = cm.nil;
        for (v.ctx.items[0..v.ctx.n], 0..) |it, k| if (std.mem.eql(u8, it.text(), "Console")) {
            if (it.parent == lk or (it.parent != cm.nil and v.ctx.items[it.parent].parent == lk)) con = @intCast(k);
        };
        try testing.expect(con != cm.nil);
        cm.choose(&v, con);
        var saw = false;
        for (v.requests.items) |r| saw = saw or (r == .set_look and std.mem.eql(u8, r.set_look.id, "console"));
        try testing.expect(saw);
    }
}

test "D78 Alien Studio theme: same layout as Studio, backdrop + glass drawn, life frozen headless" {
    const gpa = testing.allocator;
    var s = theme.Store.init(gpa, "design/tokens.json", "design/themes");
    defer s.deinit();
    const alien = s.load("alien-studio") catch return error.SkipZigTest; // runs from the repo root
    try testing.expect(alien.look.aeroOn());
    try testing.expect(alien.look.aero.motion);
    var p = try project(gpa);
    defer p.deinit(gpa);
    const t0 = p.tracks.items[0].id;
    const sels = [_]?struct { track: core.Id, device: core.Id }{ null, .{ .track = t0, .device = p.tracks.items[0].devices.items[7].id } };
    for (sels) |sel| {
        const a = try render(gpa, &p, tk.defaults(), if (sel) |x| .{ .track = x.track, .device = x.device } else null, if (sel == null) null else 520);
        defer {
            gpa.free(a.tree);
            gpa.free(a.nodes);
        }
        const b = try render(gpa, &p, alien, if (sel) |x| .{ .track = x.track, .device = x.device } else null, if (sel == null) null else 520);
        defer {
            gpa.free(b.tree);
            gpa.free(b.nodes);
        }
        try expectSameLayout(a, b);
        try testing.expect(b.n_instances < View.max_instances);
        try testing.expect(b.kinds_seen[@intFromEnum(draw.Kind.shape)] > 10); // glass panels, floaters, gel keys
    }
    // the moods resolve and keep their kind of backdrop / orb
    const abyss = try s.load("alien-studio-abyss");
    try testing.expectEqual(@import("look.zig").Backdrop.abyss, abyss.look.aero.backdrop);
    try testing.expectEqual(@import("prim.zig").OrbLook.alien, abyss.look.aero.orb);
    _ = try s.load("alien-studio-daylight");
}

test "macOS window buttons: nothing in the control bar under them, in every look; fullscreen gives the ident back" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const gpa = testing.allocator;
    var p = try project(gpa);
    defer p.deinit(gpa);
    var v = try View.init(gpa, tk.defaults());
    defer v.deinit();
    v.resize(1440, 900, 2);
    _ = v.update(&p, .{}, .{});
    const play0 = view.transportRects(v.layout()).play.x;
    try testing.expectEqual(view.Layout.traffic_inset, v.layout().lead);
    v.setTokens(try consoleTokens(gpa));
    _ = v.update(&p, .{}, .{});
    const L = v.layout();
    try testing.expectEqual(view.Layout.traffic_inset, L.lead);
    try testing.expectEqual(play0, view.transportRects(L).play.x); // same in every look
    try testing.expect(play0 >= view.Layout.traffic_inset);
    v.fullscreen = true;
    _ = v.update(&p, .{}, .{});
    try testing.expectEqual(@as(f32, 0), v.layout().lead);
    try testing.expectEqual(play0, view.transportRects(v.layout()).play.x);
}
