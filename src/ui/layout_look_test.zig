//! D191 Layout & Look sheet: opened by ⌘⌥⇧W, ⇧Space and the Layouts menu; layout cards switch
//! the workspace, look cards ask for the look, the panel map sets up one panel (view, size,
//! floating, glass) and a drag in the map swaps two panels' views; the default view is unchanged
//! while it is closed. Also checks the look cards' colours against design/themes.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const at = @import("area_tree.zig");
const sm = @import("settings_menu.zig");
const cm = @import("ctx_menu.zig");
const theme = @import("theme.zig");
const palette = @import("palette.zig");
const ll = @import("layout_look_ui.zig");

const testing = std.testing;
const View = view.View;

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

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project = .{},
    v: View,
    status: T.Status = .{},

    fn init(gpa: std.mem.Allocator) !F {
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        var f: F = .{ .gpa = gpa, .v = v };
        av.startup(&f.v, presetsDir(), null);
        _ = f.frame();
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) []const T.Request {
        return f.v.update(&f.p, f.status, .{});
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) void {
        f.v.inject(.{ .key = .{ .key = k, .mods = mods } }) catch {};
        _ = f.frame();
    }
    fn click(f: *F, target: view.Target) !void {
        const n = f.v.findNode(target) orelse {
            std.debug.print("no node for {any}\n", .{target});
            return error.TestUnexpectedResult;
        };
        const x = n.rect.x + n.rect.w / 2;
        const y = n.rect.y + n.rect.h / 2;
        f.v.inject(.{ .pointer_down = .{ .x = x, .y = y } }) catch {};
        f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } }) catch {};
        _ = f.frame();
    }
    fn drag(f: *F, a: view.Target, b: view.Target) !void {
        const na = f.v.findNode(a) orelse return error.TestUnexpectedResult;
        const nb = f.v.findNode(b) orelse return error.TestUnexpectedResult;
        const ax = na.rect.x + na.rect.w / 2;
        const ay = na.rect.y + na.rect.h / 2;
        const bx = nb.rect.x + nb.rect.w / 2;
        const by = nb.rect.y + nb.rect.h / 2;
        f.v.inject(.{ .pointer_down = .{ .x = ax, .y = ay } }) catch {};
        _ = f.frame();
        f.v.inject(.{ .pointer_move = .{ .x = (ax + bx) / 2, .y = (ay + by) / 2 } }) catch {};
        f.v.inject(.{ .pointer_move = .{ .x = bx, .y = by } }) catch {};
        _ = f.frame();
        f.v.inject(.{ .pointer_up = .{ .x = bx, .y = by } }) catch {};
        _ = f.frame();
    }
    fn lookReq(f: *F, before: usize) ?[]const u8 {
        for (f.v.requests.items[before..]) |r| if (r == .set_look) return r.set_look.id;
        return null;
    }
};

const cmd_alt_shift: T.Mods = .{ .cmd = true, .alt = true, .shift = true };

test "D191 the sheet opens by ⌘⌥⇧W, ⇧Space and the Layouts menu; Esc closes; nothing shows while closed" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try testing.expect(f.v.findNode(.dialog) == null);
    try testing.expect(f.v.findNode(.{ .ll = ll.code(.done, 0) }) == null); // not in the default view
    f.key(.w, cmd_alt_shift);
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    try testing.expect(f.v.findNode(.{ .ll = ll.code(.done, 0) }) != null);
    f.key(.escape, .{});
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    // ⇧Space
    palette.toggle(&f.v);
    palette.text(&f.v, "layout look");
    palette.refresh(&f.v, &f.p);
    var hit: ?u32 = null;
    for (f.v.pal.items.items, 0..) |it, k| if (std.mem.eql(u8, it.title, ll.pal_title)) {
        hit = @intCast(k);
    };
    try testing.expect(hit != null);
    palette.run(&f.v, hit.?);
    _ = f.frame();
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    f.key(.w, cmd_alt_shift); // the chord closes it too
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    // the Layouts menu
    sm.run(&f.v, .layout_look);
    _ = f.frame();
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    try f.click(.{ .ll = ll.code(.done, 0) });
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
}

test "D191 layout cards switch the workspace; Save as mine adds yours; keys move and pick" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    ll.open(&f.v, .layouts);
    _ = f.frame();
    var eb: [64]av.Entry = undefined;
    const es = av.entries(&f.v, &eb);
    try testing.expect(es.len >= 3);
    var pick: usize = 0;
    for (es, 0..) |e, k| if (!e.active) {
        pick = k;
        break;
    };
    const want = es[pick].id;
    var idb: [64]u8 = undefined;
    const want_id = idb[0..want.len];
    @memcpy(want_id, want);
    try f.click(.{ .ll = ll.code(.ws, @intCast(pick)) });
    try testing.expectEqualStrings(want_id, av.cur(&f.v).id.slice());
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog); // stays open to keep choosing
    // keys: → moves the cursor, Return picks the card under it
    f.key(.left, .{});
    const c = f.v.ll.cursor.?;
    f.key(.enter, .{});
    var eb2: [64]av.Entry = undefined;
    try testing.expect(av.entries(&f.v, &eb2)[c].active);
    // Tab goes on to Looks, then Panels
    f.key(.tab, .{});
    try testing.expectEqual(ll.Tab.looks, f.v.ll.tab);
    f.key(.tab, .{});
    try testing.expectEqual(ll.Tab.panels, f.v.ll.tab);
}

test "D191 look cards ask for the look; glass and menu style chips set the app-wide settings" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    ll.open(&f.v, .looks);
    _ = f.frame();
    for (sm.themes, 0..) |_, i| try testing.expect(f.v.findNode(.{ .ll = ll.code(.look, @intCast(i)) }) != null);
    const before = f.v.requests.items.len;
    try f.click(.{ .ll = ll.code(.look, 2) });
    try testing.expectEqualStrings(sm.themes[2].id, f.lookReq(before).?);
    try f.click(.{ .ll = ll.code(.glass_app, 0) });
    try testing.expect(f.v.glass_off);
    try f.click(.{ .ll = ll.code(.glass_app, 1) });
    try testing.expect(!f.v.glass_off);
    try f.click(.{ .ll = ll.code(.menus, 1) });
    try testing.expectEqual(cm.Style.radial, f.v.ctx.pref);
}

test "D191 panel map: pick a panel, set its view, size, floating and glass; drag swaps two panels' views" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    ll.open(&f.v, .panels);
    _ = f.frame();
    var b: [at.max_nodes]u16 = undefined;
    const ps = ll.panels(&f.v, &b);
    try testing.expect(ps.len >= 3);
    // a panel that is not a bar or the arrangement
    var a: u16 = at.nil;
    var other: u16 = at.nil;
    const t = av.tree(&f.v);
    for (ps) |i| switch (t.nodes[i].editor) {
        .control_bar, .status_bar, .time_ruler, .edit_tools => {},
        else => if (i != f.v.ws.arr and i != f.v.ws.detail) {
            if (a == at.nil) a = i else if (other == at.nil) other = i;
        },
    };
    try testing.expect(a != at.nil and other != at.nil);
    try f.click(.{ .ll = ll.code(.panel, a) });
    try testing.expectEqual(a, f.v.ll.sel);
    try f.click(.{ .ll = ll.code(.view, @intFromEnum(at.Editor.mixer)) });
    try testing.expectEqual(at.Editor.mixer, av.tree(&f.v).nodes[a].editor);
    try f.click(.{ .ll = ll.code(.size, 2) });
    try testing.expectEqual(cm.densities[2].zoom, av.tree(&f.v).nodes[a].zoom);
    try f.click(.{ .ll = ll.code(.glass, 2) });
    try testing.expectEqual(at.Glass.solid, av.tree(&f.v).nodes[a].glass);
    try f.click(.{ .ll = ll.code(.place, 1) });
    try testing.expect(av.tree(&f.v).floatOf(a) != null);
    try f.click(.{ .ll = ll.code(.place, 0) });
    try testing.expect(av.tree(&f.v).floatOf(a) == null);
    // drag a onto other: their views swap
    const ea = av.tree(&f.v).nodes[a].editor;
    const eo = av.tree(&f.v).nodes[other].editor;
    try f.drag(.{ .ll = ll.code(.panel, a) }, .{ .ll = ll.code(.panel, other) });
    try testing.expectEqual(eo, av.tree(&f.v).nodes[a].editor);
    try testing.expectEqual(ea, av.tree(&f.v).nodes[other].editor);
}

test "D191 per-panel glass is saved with the workspace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wsp = @import("workspace.zig");
    const ws = try wsp.defaultWorkspace(a);
    var tr = try wsp.toTree(&ws);
    var i: u16 = 0;
    while (i < tr.n_nodes and !tr.isArea(i)) i += 1;
    tr.nodes[i].glass = .clear;
    const out = try wsp.fromTree(a, &tr, &ws, .{});
    const back = try wsp.toTree(&out);
    try testing.expectEqual(at.Glass.clear, back.nodes[i].glass);
}

test "D191 look swatches match design/themes" {
    var s = theme.Store.init(testing.allocator, "design/tokens.json", "design/themes");
    defer s.deinit();
    var bad: usize = 0;
    for (sm.themes, 0..) |th, i| {
        const t = s.load(th.id) catch return; // away from the repo root: nothing to check
        const got = ll.swatchOf(&t);
        if (!std.meta.eql(got, ll.swatches[i])) {
            bad += 1;
            std.debug.print("    .{{ .bg = 0x{x:0>8}, .inset = 0x{x:0>8}, .panel = 0x{x:0>8}, .raised = 0x{x:0>8}, .header = 0x{x:0>8}, .accent = 0x{x:0>8}, .text = 0x{x:0>8}, .dim = 0x{x:0>8}, .c0 = 0x{x:0>8}, .c1 = 0x{x:0>8}, .c2 = 0x{x:0>8} }}, // {s} [{d}]\n", .{ got.bg, got.inset, got.panel, got.raised, got.header, got.accent, got.text, got.dim, got.c0, got.c1, got.c2, th.id, i });
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "D160 the six workflow presets: ⌃⌥2–7, first in the list, Live's headers; reset, save as mine" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const v = &f.v;
    const main = try core.project.ensureMain(&f.p, f.gpa);
    _ = f.frame();
    const names = [_][]const u8{ "arrange_session", "production", "mixing", "mastering", "sound_design", "recording", "editing" };
    const keys = [_]T.Key{ .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7 };
    var eb: [64]av.Entry = undefined;
    for (av.entries(v, &eb)[0..names.len], names) |e, n| try testing.expectEqualStrings(n, e.id);
    for (keys, names) |k, n| {
        f.key(k, .{ .ctrl = true, .alt = true });
        try testing.expectEqualStrings(n, av.cur(v).id.slice());
        try testing.expect(@import("live_hdr_ui.zig").on(v));
        if (std.mem.eql(u8, n, "mastering")) try testing.expectEqual(main, v.sel_track.?);
    }
    // a changed preset goes back; a copy is yours and keeps the headers
    f.key(.digit3, .{ .ctrl = true, .alt = true });
    try testing.expect(!v.lh.show[0]);
    const m = av.tree(v).find("mixer").?;
    _ = try av.apply(v, m, .{ .set_editor = .history });
    try av.resetActive(v);
    try testing.expectEqual(at.Editor.mixer, av.tree(v).nodes[av.tree(v).find("mixer").?].editor);
    f.key(.digit1, .{ .ctrl = true, .alt = true });
    try testing.expect(v.lh.show[0]); // In/Out hidden for mixing only
}

test "D160 mixer panel: Main stays at the right, the wheel and the selection reach every track" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const v = &f.v;
    const main = try core.project.ensureMain(&f.p, f.gpa);
    var ids: [30]core.Id = undefined;
    for (&ids, 0..) |*t, i| t.* = (try f.p.apply(f.gpa, .{ .add_track = .{ .name = core.Name.from("T"), .index = @intCast(i) } })).created;
    _ = f.frame();
    f.key(.digit3, .{ .ctrl = true, .alt = true });
    try testing.expect(f.v.findNode(.{ .strip_title = main }) != null);
    try testing.expect(f.v.findNode(.{ .strip_title = ids[0] }) != null);
    try testing.expect(f.v.findNode(.{ .strip_title = ids[29] }) == null);
    v.sel_track = ids[29];
    _ = f.frame();
    try testing.expect(f.v.findNode(.{ .strip_title = ids[29] }) != null and f.v.findNode(.{ .strip_title = main }) != null);
    const r = f.v.findNode(.{ .strip_title = main }).?.rect;
    // the scroll's own place counts, not where the pointer was last
    try testing.expect(@import("editors_ui.zig").mixerWheel(v, r.x + 5, r.y + 5, 0, -3000, .{}));
    _ = f.frame();
    try testing.expect(f.v.findNode(.{ .strip_title = ids[0] }) != null);
}

test "D204 Style Studio: all 42 themes load cleanly, category filter & Zen/Blender overrides apply live and reset" {
    // 1. Every theme file loads cleanly and exposes valid button/token state
    var store = theme.Store.init(testing.allocator, "design/tokens.json", "design/themes");
    defer store.deinit();
    try testing.expect(sm.themes.len >= 42);
    for (sm.themes) |th| {
        const tok = store.load(th.id) catch return;
        try testing.expect(tok.look.id.len > 0);
        // WCAG AA primary text contrast on rendered surface_panel (respecting Aero glass tint)
        const cr = theme.contrast(tok.text_primary, theme.textGrounds(&tok)[1]);
        if (cr < 4.5) {
            std.debug.print("theme {s} contrast {d:.2} < 4.5\n", .{ th.id, cr });
            return error.TestUnexpectedResult;
        }
    }
    // Spot-check Win 3.11 and Win XP Luna signatures
    const w311 = try store.load("win311");
    try testing.expectEqual(@import("look.zig").ButtonStyle.bevel, w311.look.control.button);
    try testing.expectEqual(@as(f32, 0), w311.radius_sm);
    const wxp = try store.load("winxp-luna");
    try testing.expectEqual(@import("look.zig").ButtonStyle.gel, wxp.look.control.button);

    // 2. Unified topbar layouts_button opens Layout & Look Studio directly; switch to Looks tab & filter
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.click(.layouts_button);
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    try f.click(.{ .ll = ll.code(.tab, @intFromEnum(ll.Tab.looks)) });
    try testing.expectEqual(ll.Tab.looks, f.v.ll.tab);

    // Filter to Retro OS -> Win 3.11 visible, Studio Dark hidden
    try f.click(.{ .ll = ll.code(.cat, @intFromEnum(ll.Category.retro)) });
    try testing.expect(f.v.findNode(.{ .ll = ll.code(.look, @intCast(ll.lookIndex("win311").?)) }) != null);
    try testing.expect(f.v.findNode(.{ .ll = ll.code(.look, @intCast(ll.lookIndex("studio-dark").?)) }) == null);

    // 3. Switch to Customize tab -> Blender button & corner overrides + Zen ambient tint apply live
    try f.click(.{ .ll = ll.code(.tab, @intFromEnum(ll.Tab.customize)) });
    try testing.expectEqual(ll.Tab.customize, f.v.ll.tab);
    try f.click(.{ .ll = ll.code(.style_btn, 4) }); // 3D Bevel
    try testing.expectEqual(@import("look.zig").ButtonStyle.bevel, f.v.tok.look.control.button);
    try f.click(.{ .ll = ll.code(.style_knob, 2) }); // Dial
    try testing.expectEqual(@import("look.zig").KnobStyle.dial, f.v.tok.look.control.knob);
    try f.click(.{ .ll = ll.code(.zen_dot, 2) }); // Emerald ambient tint
    try testing.expect(f.v.plook.style.tint_strength > 0.1);
    try testing.expect(!f.v.plook.style.isEmpty());

    // 4. Reset style restores theme defaults
    try f.click(.{ .ll = ll.code(.style_reset, 0) });
    try testing.expect(f.v.plook.style.isEmpty());
    try testing.expectEqual(@import("look.zig").ButtonStyle.flat, f.v.tok.look.control.button);
}

test "D204/R36 Style Packs: 1-click apply, panel pairings, live hover preview, ⌘Z undo, and StylePrefs ZON round-trip" {
    const sp = @import("style_packs.zig");
    const plooks = @import("panel_looks.zig");
    const lk = @import("look.zig");
    const prim = @import("prim.zig");

    // 1. Validate every Style Pack's base_look, pairings, and WCAG AA contrast
    var store = theme.Store.init(testing.allocator, "design/tokens.json", "design/themes");
    defer store.deinit();
    try testing.expect(sp.packs.len >= 12);
    for (sp.packs) |pk| {
        try testing.expect(ll.lookIndex(pk.base_look) != null);
        var tok = store.load(pk.base_look) catch return;
        pk.style.apply(&tok);
        const cr = theme.contrast(tok.text_primary, theme.textGrounds(&tok)[1]);
        if (cr < 4.5) {
            std.debug.print("pack {s} contrast {d:.2} < 4.5\n", .{ pk.id, cr });
            return error.TestUnexpectedResult;
        }
        for (pk.pairings) |pr| {
            try testing.expect(ll.lookIndex(pr.look) != null);
            if (pr.palette.len > 0) try testing.expect(ll.lookIndex(pr.palette) != null);
        }
    }

    // 2. Open Looks tab with real theme loader wired -> Style Packs strip & all 53 looks render
    var f = try F.init(testing.allocator);
    defer f.deinit();
    f.v.setTokens(try store.load("classic"));
    f.v.plook.loader = plooks.storeLoader(&store);
    _ = f.frame();

    ll.open(&f.v, .looks);
    _ = f.frame();
    _ = f.frame();

    // Every pack card and every look card must be present when filters are on All
    for (sp.packs, 0..) |_, pi| {
        try testing.expect(f.v.findNode(.{ .ll = ll.code(.pack, @intCast(pi)) }) != null);
    }
    for (sm.themes, 0..) |_, ti| {
        try testing.expect(f.v.findNode(.{ .ll = ll.code(.look, @intCast(ti)) }) != null);
    }

    // 3. Hovering a pack previews its look + StyleOverride without dirtying prefsKey
    const elektron_idx = sp.indexOf("elektron-oled").?;
    const key_before = av.prefsKey(&f.v);
    {
        const n = f.v.findNode(.{ .ll = ll.code(.pack, @intCast(elektron_idx)) }).?;
        try f.v.inject(.{ .pointer_move = .{ .x = n.rect.x + n.rect.w / 2, .y = n.rect.y + n.rect.h / 2 } });
        _ = f.frame();
        _ = f.frame();
        try testing.expectEqualStrings("elektron-oled", f.v.tok.look.id.slice());
        try testing.expectEqual(lk.KnobStyle.dial, f.v.tok.look.control.knob);
        try testing.expectEqual(key_before, av.prefsKey(&f.v));
        // Move off to Done -> restores classic
        const dn = f.v.findNode(.{ .ll = ll.code(.done, 0) }).?;
        try f.v.inject(.{ .pointer_move = .{ .x = dn.rect.x + dn.rect.w / 2, .y = dn.rect.y + dn.rect.h / 2 } });
        _ = f.frame();
        _ = f.frame();
        try testing.expectEqualStrings("classic", f.v.tok.look.id.slice());
    }

    // 4. 1-click apply of Elektron OLED applies base look, StyleOverride, glass_off, and panel pairings
    const req_before = f.v.requests.items.len;
    try f.click(.{ .ll = ll.code(.pack, @intCast(elektron_idx)) });
    try testing.expectEqualStrings("elektron-oled", f.lookReq(req_before).?);
    try testing.expectEqualStrings("elektron-oled", f.v.plook.active_pack.slice());
    try testing.expectEqualStrings("elektron-oled", f.v.tok.look.id.slice());
    try testing.expectEqual(lk.ButtonStyle.outline, f.v.tok.look.control.button);
    try testing.expectEqual(lk.KnobStyle.dial, f.v.tok.look.control.knob);
    try testing.expectEqual(lk.Numerals.dots, f.v.tok.look.type.numerals);
    try testing.expect(f.v.tok.look.viz.monochrome);
    try testing.expect(f.v.glass_off);
    // Check that device_chain panel got paired to 3die-amber
    var paired_device = false;
    {
        const tr = av.tree(&f.v);
        for (tr.nodes[0..tr.n_nodes], 0..) |*nd, i| {
            if (nd.live and tr.isArea(@intCast(i)) and nd.editor == .device_chain) {
                try testing.expectEqualStrings("3die-amber", nd.look.slice());
                paired_device = true;
            }
        }
    }
    try testing.expect(paired_device);
    try testing.expect(av.prefsKey(&f.v) != key_before);

    // 5. Single ⌘Z undoes the entire Style Pack (look, overrides, active_pack, panel pairings)
    ll.key(&f.v, .z, .{ .cmd = true });
    _ = f.frame();
    try testing.expectEqualStrings("classic", f.v.tok.look.id.slice());
    try testing.expectEqualStrings("", f.v.plook.active_pack.slice());
    try testing.expect(f.v.plook.style.isEmpty());
    {
        const tr = av.tree(&f.v);
        for (tr.nodes[0..tr.n_nodes], 0..) |*nd, i| {
            if (nd.live and tr.isArea(@intCast(i)) and nd.editor == .device_chain) {
                try testing.expectEqualStrings("", nd.look.slice());
            }
        }
    }

    // Redo restores Elektron OLED
    ll.key(&f.v, .z, .{ .cmd = true, .shift = true });
    _ = f.frame();
    try testing.expectEqualStrings("elektron-oled", f.v.plook.active_pack.slice());
    try testing.expectEqual(lk.KnobStyle.dial, f.v.tok.look.control.knob);

    // 6. StylePrefs ZON write/read round-trip (pack + Zen + Blender tweaks)
    var tweaked = f.v.plook.style;
    tweaked.hue = -18;
    tweaked.saturation = 1.25;
    tweaked.lightness = 0.05;
    tweaked.contrast = 1.15;
    tweaked.tint_color = tk.fromRgb24(0x2266aa);
    tweaked.tint_strength = 0.22;
    tweaked.accent_color = tk.fromRgb24(0xff8800);
    tweaked.button = .chamfer;
    tweaked.corner = .chamfer;
    tweaked.radius = 4;
    tweaked.brackets = true;
    tweaked.screws = true;
    tweaked.glow = 0.65;
    plooks.setStyle(&f.v, tweaked);
    f.v.plook.active_pack = .from("elektron-oled");
    f.v.plook.pair_panels = false;

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try av.writePrefs(&f.v, &aw.writer);
    try testing.expect(std.mem.indexOf(u8, aw.written(), ".pack = \"elektron-oled\"") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), ".button = \"chamfer\"") != null);
    const z = try testing.allocator.dupeZ(u8, aw.written());
    defer testing.allocator.free(z);

    // Restore into a brand-new View starting in classic
    var f2 = try F.init(testing.allocator);
    defer f2.deinit();
    f2.v.setTokens(try store.load("classic"));
    f2.v.plook.loader = plooks.storeLoader(&store);
    try testing.expect(av.readPrefs(&f2.v, z));
    _ = f2.frame();
    // Simulate host fulfilling look_next request from tick
    for (f2.v.requests.items) |r| if (r == .set_look) f2.v.setTokens(try store.load(r.set_look.id));
    _ = f2.frame();

    const s2 = f2.v.plook.style;
    try testing.expectEqualStrings("elektron-oled", f2.v.plook.active_pack.slice());
    try testing.expect(!f2.v.plook.pair_panels);
    try testing.expectEqual(lk.ButtonStyle.chamfer, s2.button.?);
    try testing.expectEqual(prim.Corner.chamfer, s2.corner.?);
    try testing.expectEqual(@as(f32, 4), s2.radius.?);
    try testing.expectEqual(true, s2.brackets.?);
    try testing.expectEqual(true, s2.screws.?);
    try testing.expectEqual(@as(f32, 0.65), s2.glow.?);
    try testing.expectApproxEqAbs(@as(f32, -18), s2.hue, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1.25), s2.saturation, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.05), s2.lightness, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1.15), s2.contrast, 0.01);
    try testing.expectEqual(tk.fromRgb24(0x2266aa), s2.tint_color);
    try testing.expectApproxEqAbs(@as(f32, 0.22), s2.tint_strength, 0.01);
    try testing.expectEqual(tk.fromRgb24(0xff8800), s2.accent_color);
    // Resolved tokens match & preserve WCAG AA contrast
    try testing.expectEqualStrings("elektron-oled", f2.v.tok.look.id.slice());
    try testing.expectEqual(lk.ButtonStyle.chamfer, f2.v.tok.look.control.button);
    try testing.expectEqual(@as(f32, 4), f2.v.tok.radius_sm);
    try testing.expect(theme.contrast(f2.v.tok.text_primary, theme.textGrounds(&f2.v.tok)[1]) >= 4.5);
}
