//! D196: any panel in any look. Text reads at 4.5:1 in every look + palette mix; one panel's look
//! touches only that panel, leaves the app's tokens as they were and is saved with the layout; the
//! sheet, the panel's own menu and MCP all set it.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const at = @import("area_tree.zig");
const sm = @import("settings_menu.zig");
const theme = @import("theme.zig");
const ll = @import("layout_look_ui.zig");
const pl = @import("panel_looks.zig");

const testing = std.testing;
const View = view.View;

fn dir(comptime sub: []const u8, comptime probe: []const u8) []const u8 {
    for ([_][:0]const u8{ "design/" ++ sub ++ probe, "../../design/" ++ sub ++ probe }, [_][]const u8{ "design/" ++ sub, "../../design/" ++ sub }) |z, d| {
        if (av.readFileZ(testing.allocator, z)) |src| {
            testing.allocator.free(src);
            return d;
        } else |_| {}
    }
    return "design/" ++ sub;
}

fn store() theme.Store {
    const d = dir("themes", "/classic.json");
    return theme.Store.init(testing.allocator, if (d[0] == '.') "../../design/tokens.json" else "design/tokens.json", d);
}

fn worst(t: *const tk.Tokens, c: tk.Rgba) f32 {
    var m: f32 = 99;
    for (theme.textGrounds(t)[0..theme.n_core]) |b| m = @min(m, theme.contrast(theme.over(c, b), b));
    return m;
}

test "D196: text reads at 4.5:1 in every look and palette mix" {
    var s = store();
    defer s.deinit();
    var all: [sm.themes.len]*tk.Tokens = undefined;
    for (sm.themes, 0..) |x, i| {
        all[i] = try testing.allocator.create(tk.Tokens);
        all[i].* = s.mixOf(x.id, "") catch |e| {
            std.debug.print("{s}: {t}\n", .{ x.id, e });
            return e;
        };
    }
    defer for (all) |x| testing.allocator.destroy(x);
    var bad: usize = 0;
    for (all, sm.themes) |lk, a| for (all, sm.themes) |pal, b| {
        var t = lk.*;
        if (lk != pal) theme.applyPalette(&t, pal);
        for ([_]tk.Rgba{ t.text_primary, t.text_secondary, t.text_dim }, [_][]const u8{ "primary", "secondary", "dim" }) |c, n| {
            const w = worst(&t, c);
            if (w < 4.5) {
                bad += 1;
                if (bad < 20) std.debug.print("{s} in {s}: text.{s} {d:.2}:1\n", .{ a.id, b.id, n, w });
            }
        }
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

const F = struct {
    p: core.Project = .{},
    v: View,
    st: theme.Store,

    fn init(f: *F) !void {
        f.* = .{ .v = undefined, .st = store() };
        f.v = try View.init(testing.allocator, try f.st.load("classic"));
        f.v.resize(1440, 900, 2);
        f.v.plook.loader = pl.storeLoader(&f.st);
        av.startup(&f.v, dir("presets", "/3daw-default.zon"), null);
        _ = f.v.update(&f.p, .{}, .{});
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(testing.allocator);
        f.st.deinit();
    }
    fn frame(f: *F) void {
        _ = f.v.update(&f.p, .{}, .{});
    }
    /// How many filled rects inside `r` have exactly colour `c`.
    fn count(f: *F, r: draw.Rect, c: tk.Rgba) usize {
        var n: usize = 0;
        for (f.v.drawList()) |in| {
            const x = in.rect[0] / f.v.scale;
            const y = in.rect[1] / f.v.scale;
            if (in.color == c and x >= r.x - 0.5 and y >= r.y - 0.5 and x < r.x + r.w and y < r.y + r.h) n += 1;
        }
        return n;
    }
};

test "D196: one panel's look and palette stay in that panel, and are saved with the layout" {
    const f = try testing.allocator.create(F);
    defer testing.allocator.destroy(f);
    try f.init();
    defer f.deinit();
    const v = &f.v;
    const t = av.tree(v);
    var pb: [at.max_nodes]u16 = undefined;
    const ps = ll.panels(v, &pb);
    try testing.expect(ps.len >= 3);
    const app_id = v.tok.look.id;
    const app_text = v.tok.text_primary;
    for (ps) |i| {
        const nodes_before = v.nodes.items.len;
        pl.set(v, i, "terminal", null);
        f.frame();
        // the app's own tokens are back after the frame; hit areas did not move
        try testing.expect(std.mem.eql(u8, v.tok.look.id.slice(), app_id.slice()) and v.tok.text_primary == app_text and !v.plook.on);
        if (nodes_before != v.nodes.items.len) std.debug.print("{s} ({t}): {d} -> {d}\n", .{ t.nodes[i].name.slice(), t.nodes[i].editor, nodes_before, v.nodes.items.len });
        try testing.expectEqual(nodes_before, v.nodes.items.len);
        var s: at.Solution = .{};
        av.solve(v, &s);
        const own_tok = pl.of(v, i);
        try testing.expect(std.mem.eql(u8, own_tok.look.id.slice(), "terminal"));
        try testing.expect(f.count(s.rect[i], own_tok.bg_app | 0xff000000) > 0);
        // a palette on top: Terminal's shapes, Warm Paper's colours
        pl.set(v, i, null, "warm-paper");
        f.frame();
        try testing.expect(pl.of(v, i).look.skin == .terminal and pl.of(v, i).look.light);
        pl.set(v, i, "", "");
        f.frame();
        try testing.expectEqual(&v.tok, pl.of(v, i));
    }
    // saved with the layout
    pl.set(v, ps[0], "console", "nocturne");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try av.writePrefs(v, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), ".look = \"console\"") != null);
    const z = try testing.allocator.dupeZ(u8, out.written());
    defer testing.allocator.free(z);
    pl.set(v, ps[0], "", "");
    const nm = t.nodes[ps[0]].name;
    try testing.expect(av.readPrefs(v, z));
    const t2 = av.tree(v);
    const j = t2.find(nm.slice()).?;
    try testing.expect(t2.nodes[j].look.eql("console") and t2.nodes[j].palette.eql("nocturne"));
}

test "D196: the sheet and MCP set a panel's look; a missing theme is refused and changes nothing" {
    const f = try testing.allocator.create(F);
    defer testing.allocator.destroy(f);
    try f.init();
    defer f.deinit();
    const v = &f.v;
    ll.open(v, .panels);
    f.frame();
    const i = v.ll.sel;
    const k = ll.lookIndex("console").?;
    ll.run(v, ll.code(.panel_look, @intCast(k + 1)));
    ll.run(v, ll.code(.panel_pal, @intCast(ll.lookIndex("arcade").? + 1)));
    f.frame();
    const n = &av.tree(v).nodes[i];
    try testing.expect(n.look.eql("console") and n.palette.eql("arcade"));
    try testing.expect(v.findNode(.{ .ll = ll.code(.panel_look, 0) }) != null);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.ThemeNotFound, av.mcp(v, .{ .op = "panel_look", .area = n.name.slice(), .name = "no-such-look" }, &w));
    try testing.expect(n.look.eql("console"));
    try av.mcp(v, .{ .op = "panel_look", .area = n.name.slice(), .name = "app", .dir = "look" }, &w);
    try testing.expect(!pl.own(n));
}
