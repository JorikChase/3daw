//! Headless tests for the developer panels (devtools/panels.zig): Layouts › Tools opens them as
//! areas; Inspector hit-testing (pick, pin, source), live token edits, the command line (parse,
//! autocomplete, history → dt_call), the system log filter, and Share (dt_share with content).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const Rect = @import("draw.zig").Rect;
const av = @import("areas_view.zig");
const sm = @import("settings_menu.zig");
const dt = @import("devtools/panels.zig");
const cmdline = @import("devtools/cmdline.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    reqs: std.ArrayList(T.Request) = .empty,
    arena: std.heap.ArenaAllocator,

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
        return .{ .gpa = gpa, .p = p, .v = v, .arena = std.heap.ArenaAllocator.init(gpa) };
    }
    fn deinit(f: *F) void {
        f.reqs.deinit(f.gpa);
        f.v.deinit();
        f.p.deinit(f.gpa);
        f.arena.deinit();
    }
    /// Requests are copied (their strings live in the view's frame arena only until the next frame).
    fn frame(f: *F) !void {
        f.reqs.clearRetainingCapacity();
        const a = f.arena.allocator();
        const reqs = f.v.update(&f.p, .{}, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            .dt_call => |c| try f.reqs.append(f.gpa, .{ .dt_call = .{ .tool = try a.dupe(u8, c.tool), .args_json = try a.dupe(u8, c.args_json) } }),
            .dt_theme => |c| try f.reqs.append(f.gpa, .{ .dt_theme = .{ .json = try a.dupe(u8, c.json), .save = c.save } }),
            .dt_share => |c| try f.reqs.append(f.gpa, .{ .dt_share = .{ .panel = c.panel, .note = try a.dupe(u8, c.note), .content = try a.dupe(u8, c.content) } }),
            .dt_report => |c| try f.reqs.append(f.gpa, .{ .dt_report = .{ .panel = try a.dupe(u8, c.panel), .note = try a.dupe(u8, c.note), .content = try a.dupe(u8, c.content), .shot = c.shot, .crop = c.crop } }),
            else => try f.reqs.append(f.gpa, r),
        };
    }
    fn rectOf(f: *F, id: []const u8) ?Rect {
        const el = f.v.lk.byId(id, null) orelse return null;
        return view.LK.rectOf(el);
    }
    fn clickAt(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_move = .{ .x = x, .y = y } });
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn click(f: *F, id: []const u8) !void {
        const r = f.rectOf(id) orelse {
            std.debug.print("no element {s}\n", .{id});
            return error.NoElement;
        };
        try f.clickAt(r.x + r.w / 2, r.y + r.h / 2);
    }
    fn move(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_move = .{ .x = x, .y = y } });
        try f.frame();
        try f.frame(); // the pick resolves after the frame that saw the move
    }
    fn typeText(f: *F, s: []const u8) !void {
        try f.v.inject(.{ .text = .{ .text = s } });
        try f.frame();
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn req(f: *F, comptime tag: std.meta.Tag(T.Request)) ?@FieldType(T.Request, @tagName(tag)) {
        for (f.reqs.items) |r| if (r == tag) return @field(r, @tagName(tag));
        return null;
    }
    fn open(f: *F, e: @import("area_tree.zig").Editor) !void {
        sm.showTool(&f.v, e);
        try f.frame();
        try f.frame();
    }
};

fn setup(f: *F) !void {
    av.startup(&f.v, "design/presets", null);
    try f.frame();
}

test "devtools: Layouts › Tools opens each panel as an area, once" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    for (sm.tool_editors) |e| try f.open(e);
    try testing.expect(f.rectOf("devtools.inspector") != null);
    try testing.expect(f.rectOf("devtools.cmd") != null);
    try testing.expect(f.rectOf("devtools.log") != null);
    const n_before = av.tree(&f.v).n_nodes;
    try f.open(.inspector); // already shown: focused, not split again
    try testing.expectEqual(n_before, av.tree(&f.v).n_nodes);
    try testing.expectEqual(@as(usize, 0), f.v.lk.duplicates);
}

test "devtools: Inspector picks the element under the pointer, pins on click, shows its source" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    try f.open(.inspector);
    try f.click("devtools.inspector.pick");
    try testing.expect(f.v.dt.picking);
    // hover the transport's Play button
    var buf: [1 << 20]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try f.v.writeTree(&w, &f.p, .{ .visible_only = true });
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var play: dt.NodeInfo = .{};
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), w.buffered(), .{});
    for (parsed.object.get("nodes").?.array.items) |n| if (std.mem.eql(u8, n.object.get("id").?.string, "transport.play")) {
        const b = n.object.get("bounds").?.array.items;
        const num = struct {
            fn g(x: std.json.Value) f32 {
                return switch (x) {
                    .float => |v| @floatCast(v),
                    .integer => |v| @floatFromInt(v),
                    else => 0,
                };
            }
        }.g;
        play.bounds = .{ num(b[0]), num(b[1]), num(b[2]), num(b[3]) };
    };
    try testing.expect(play.bounds[2] > 0);
    const cx = play.bounds[0] + play.bounds[2] / 2;
    const cy = play.bounds[1] + play.bounds[3] / 2;
    try f.move(cx, cy);
    try testing.expectEqualStrings("transport.play", f.v.dt.hover.id.s());
    try testing.expectEqualStrings("toggle", f.v.dt.hover.role.s());
    // the click pins it and does NOT press Play
    try f.clickAt(cx, cy);
    try testing.expect(!f.v.dt.picking);
    try testing.expect(f.v.dt.pinned.set);
    try testing.expectEqualStrings("transport.play", f.v.dt.pinned.id.s());
    try testing.expect(f.req(.transport) == null);
    // source location from the build-time map, shown in the panel
    const src = dt.srcmap.lookup("transport.play").?;
    try testing.expect(std.mem.startsWith(u8, src.file, "src/ui/"));
    try testing.expect(f.rectOf("devtools.inspector.source") != null);
    try testing.expect(f.rectOf("devtools.inspector.excerpt") != null);
    try f.click("devtools.inspector.open");
    const o = f.req(.dt_open_source).?;
    try testing.expectEqualStrings(src.file, o.file);
    // the panel itself is never picked
    try f.click("devtools.inspector.pick");
    const ir = f.rectOf("devtools.inspector").?;
    try f.move(ir.x + 20, ir.y + ir.h / 2);
    try testing.expect(!std.mem.startsWith(u8, f.v.dt.hover.id.s(), "devtools"));
    try f.key(.escape, .{});
    try testing.expect(!f.v.dt.picking);
}

test "devtools: token edits patch the theme live, reset and save" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    try f.open(.inspector);
    try f.click("devtools.inspector.tab.tokens");
    try f.click("devtools.token.accent.plus");
    const p1 = f.req(.dt_theme).?;
    try testing.expect(!p1.save);
    try testing.expect(std.mem.indexOf(u8, p1.json, "\"accent\":\"#") != null);
    // type a colour
    try f.click("devtools.token.surface.panel.value");
    try testing.expectEqual(dt.Field.token, f.v.dt.focus);
    try f.key(.backspace, .{ .cmd = true });
    try f.typeText("#123456");
    try f.key(.enter, .{});
    const p2 = f.req(.dt_theme).?;
    try testing.expect(std.mem.indexOf(u8, p2.json, "\"surface.panel\":\"#123456\"") != null);
    try testing.expect(std.mem.indexOf(u8, p2.json, "\"accent\"") != null); // earlier edit kept
    // invalid values are refused with a message, no request
    try f.click("devtools.token.text.primary.value");
    try f.key(.backspace, .{ .cmd = true });
    try f.typeText("orange");
    try f.key(.enter, .{});
    try testing.expect(f.req(.dt_theme) == null);
    try testing.expect(std.mem.indexOf(u8, f.v.dt.tok_msg.s(), "#rrggbb") != null);
    try f.key(.escape, .{});
    // radius
    try f.click("devtools.token.radius.md.plus");
    try testing.expect(std.mem.indexOf(u8, f.req(.dt_theme).?.json, "\"radius\":{\"md\":") != null);
    try f.click("devtools.tokens.save");
    try testing.expect(f.req(.dt_theme).?.save);
    try f.click("devtools.tokens.reset");
    try testing.expectEqualStrings("{}", f.req(.dt_theme).?.json);
}

test "devtools: command line runs tools, completes names, keeps history" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    const tools = [_]cmdline.Tool{
        .{ .name = "track_add", .args = &.{ "name", "color", "kind" } },
        .{ .name = "transport_play" },
        .{ .name = "status_get" },
    };
    dt.setTools(&f.v, &tools);
    try f.open(.cmdline);
    try f.click("devtools.cmd.input");
    try testing.expectEqual(dt.Field.cmd, f.v.dt.focus);
    try f.typeText("track_a");
    try f.key(.tab, .{});
    try testing.expectEqualStrings("track_add ", f.v.dt.cmd.s());
    try f.typeText("na");
    try f.key(.tab, .{});
    try testing.expectEqualStrings("track_add name=", f.v.dt.cmd.s());
    try f.typeText("\"Lead vox\"");
    try f.key(.enter, .{});
    const c = f.req(.dt_call).?;
    try testing.expectEqualStrings("track_add", c.tool);
    try testing.expectEqualStrings("{\"name\":\"Lead vox\"}", c.args_json);
    dt.cmdOutput(&f.v, "{\"created\":7}");
    try f.frame();
    try testing.expectEqualStrings("{\"created\":7}", f.v.dt.out.get(f.v.dt.out.n - 1));
    // a parse error stays local
    try f.typeText("track_add name=\"open");
    try f.key(.enter, .{});
    try testing.expect(f.req(.dt_call) == null);
    try testing.expect(std.mem.indexOf(u8, f.v.dt.out.get(f.v.dt.out.n - 1), "parse error") != null);
    // history
    try f.key(.up, .{});
    try testing.expectEqualStrings("track_add name=\"open", f.v.dt.cmd.s());
    try f.key(.up, .{});
    try testing.expectEqualStrings("track_add name=\"Lead vox\"", f.v.dt.cmd.s());
    // help lists the tools; Space while typing is text, not transport
    try f.key(.backspace, .{ .cmd = true });
    try f.typeText("help");
    try f.key(.enter, .{});
    try testing.expect(f.req(.dt_call) == null);
    try testing.expect(std.mem.indexOf(u8, f.v.dt.out.get(f.v.dt.out.n - 1), "3 tools") != null);
    try f.key(.space, .{});
    try testing.expect(f.req(.transport) == null);
}

test "devtools: system log filters by level, category and search" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    try f.open(.syslog);
    dt.logFeed(&f.v, "10:00:00 info 3DAW starting\n10:00:01 info audio: device running at 48000 Hz, buffer 128\n10:00:02 warning xrun: 2 dropouts\n10:00:03 error could not import x.wav\n10:00:04 debug tick\n");
    try f.frame();
    const shown = struct {
        fn n(ff: *F) !u64 {
            const el = ff.v.lk.byId("devtools.log.lines", null).?;
            const val = el.o.value;
            const i = std.mem.indexOf(u8, val, "\"shown\":").? + 8;
            var j = i;
            while (j < val.len and std.ascii.isDigit(val[j])) j += 1;
            return std.fmt.parseInt(u64, val[i..j], 10);
        }
    }.n;
    try testing.expectEqual(@as(u64, 4), try shown(&f));
    try f.click("devtools.log.level.warn");
    try testing.expectEqual(@as(u64, 2), try shown(&f));
    try f.click("devtools.log.level.debug");
    try f.click("devtools.log.cat.dropout");
    try testing.expectEqual(@as(u64, 1), try shown(&f));
    try f.click("devtools.log.cat.all");
    try f.click("devtools.log.search");
    try f.typeText("IMPORT");
    try testing.expectEqual(@as(u64, 1), try shown(&f));
}

test "devtools: Share sends the panel content and the note" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    try f.open(.syslog);
    dt.logFeed(&f.v, "10:00:03 error could not import /Users/someone/x.wav\n");
    try f.frame();
    try f.click("devtools.syslog.share.note");
    try f.typeText("import fails");
    try f.click("devtools.syslog.share.send");
    const s = f.req(.dt_share).?;
    try testing.expectEqual(T.DtPanel.syslog, s.panel);
    try testing.expectEqualStrings("import fails", s.note);
    try testing.expect(s.screenshot); // on by default (D98)
    try testing.expect(std.mem.indexOf(u8, s.content, "could not import") != null);
    try testing.expect(f.v.dt.share[2].sending);
    dt.shareResult(&f.v, .syslog, true, "Ticket #12 filed");
    try f.frame();
    try testing.expect(f.rectOf("devtools.syslog.share.status") != null);
    try testing.expectEqual(@as(usize, 0), f.v.dt.share[2].note.len); // cleared after a sent ticket
}

fn nodeCentre(f: *F, t: view.Target) ![2]f32 {
    const n = f.v.findNode(t) orelse return error.NoNode;
    return .{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
}

fn rightClick(f: *F, x: f32, y: f32) !void {
    try f.v.inject(.{ .pointer_move = .{ .x = x, .y = y } });
    try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .button = .right } });
    try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
    try f.frame();
}

const ctxm = @import("ctx_menu.zig");
const rep = dt.report;

test "D157: every right-click menu ends with Report an issue…; a right-click on an item with no menu offers only it" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    // an empty lane (the selection menu), a track header (the tracks menu)
    const L = f.v.layout();
    const lane = [2]f32{ L.lanes.x + L.lanes.w * 0.7, f.v.trackRow(L, 0).y + 10 };
    for ([_][2]f32{ lane, try nodeCentre(&f, .{ .track_header = f.p.tracks.items[0].id }) }) |pt| {
        try rightClick(&f, pt[0], pt[1]);
        try testing.expect(f.v.ctx.open);
        try testing.expectEqualStrings(ctxm.report_label, f.v.ctx.items[f.v.ctx.n - 1].text());
        try testing.expectEqual(ctxm.nil, f.v.ctx.items[f.v.ctx.n - 1].parent); // top level
        ctxm.close(&f.v);
        try f.frame();
    }
    // the clip menu too
    try rightClick(&f, (try nodeCentre(&f, .{ .clip = f.p.tracks.items[0].clips.items[0].id }))[0], (try nodeCentre(&f, .{ .clip = f.p.tracks.items[0].clips.items[0].id }))[1]);
    try testing.expectEqual(ctxm.Panel.clip, f.v.ctx.panel);
    try testing.expectEqualStrings(ctxm.report_label, f.v.ctx.items[f.v.ctx.n - 1].text());
    ctxm.close(&f.v);
    try f.frame();
    // the Play button has no menu of its own: right-click there offers Report alone (and does not play)
    const play = try nodeCentre(&f, .play);
    try rightClick(&f, play[0], play[1]);
    try testing.expect(f.v.ctx.open);
    try testing.expectEqual(ctxm.Panel.report_only, f.v.ctx.panel);
    try testing.expectEqual(@as(u8, 1), f.v.ctx.n);
    try testing.expect(f.req(.transport) == null);
    // the top bar's left-click dropdowns are not right-click menus: no Report there
    ctxm.close(&f.v);
    ctxm.open(&f.v, .settings, @import("area_tree.zig").nil, 10, 10);
    for (f.v.ctx.items[0..f.v.ctx.n]) |it| try testing.expect(!std.mem.eql(u8, it.text(), ctxm.report_label));
    ctxm.close(&f.v);
}

test "D157: Report opens an inline strip in place; panel / window / no screenshot; nothing sent before Send" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    const L = f.v.layout();
    const x = L.lanes.x + L.lanes.w * 0.6;
    const y = f.v.trackRow(L, 1).y + 12;
    try rightClick(&f, x, y);
    ctxm.choose(&f.v, f.v.ctx.n - 1);
    try f.frame();
    const s = &f.v.dt.report;
    try testing.expect(s.open and !f.v.ctx.open);
    try testing.expectEqual(dt.Field.report, f.v.dt.focus); // typing goes straight in
    try testing.expect(std.mem.startsWith(u8, s.panel.s(), "arrangement"));
    try testing.expect(s.bounds.w > 100 and s.bounds.contains(x, y)); // the panel's own bounds
    try testing.expectEqual(T.ReportShot.panel, rep.shotMode(s)); // Just this panel by default
    // in place: the strip is where the menu was (kept inside the window)
    const g = rep.geo(&f.v);
    try testing.expect(@abs(g.box.x - x) < rep.w_strip and @abs(g.box.y - y) < rep.h_strip);
    try testing.expect(g.box.x >= 0 and g.box.x + g.box.w <= L.w and g.box.y + g.box.h <= L.h);
    // typing: nothing is requested until Send
    try f.typeText("Clip vanished");
    try f.key(.enter, .{});
    try f.typeText("after undo");
    try testing.expectEqualStrings("Clip vanished\nafter undo", s.note.s());
    try testing.expect(f.req(.dt_report) == null);
    // Whole window, then Send (⌘↩)
    const win = try nodeCentre(&f, .{ .dt_btn = @intFromEnum(dt.Btn.rep_window) });
    try f.clickAt(win[0], win[1]);
    try testing.expectEqual(T.ReportShot.window, rep.shotMode(s));
    const fld = try nodeCentre(&f, .{ .dt_field = @intFromEnum(dt.Field.report) });
    try f.clickAt(fld[0], fld[1]);
    try f.key(.enter, .{ .cmd = true });
    const r = f.req(.dt_report).?;
    try testing.expectEqualStrings("Clip vanished\nafter undo", r.note);
    try testing.expectEqual(T.ReportShot.window, r.shot);
    try testing.expect(std.mem.startsWith(u8, r.panel, "arrangement"));
    try testing.expectEqual(s.bounds.w, r.crop[2]);
    try testing.expect(std.mem.indexOf(u8, r.content, "panel: arrangement") != null);
    try testing.expect(s.sending);
    rep.result(&f.v, false, "Saved, not sent: no ticket key yet.");
    try f.frame();
    try testing.expect(!s.sending and s.open);
    try testing.expectEqualStrings("Clip vanished\nafter undo", s.note.s()); // kept: it was not sent
    // the screenshot switch off: no screenshot (D98); Just this panel turns it back on
    const sh = try nodeCentre(&f, .{ .dt_btn = @intFromEnum(dt.Btn.rep_shot) });
    try f.clickAt(sh[0], sh[1]);
    try testing.expectEqual(T.ReportShot.none, rep.shotMode(s));
    const send = try nodeCentre(&f, .{ .dt_btn = @intFromEnum(dt.Btn.rep_send) });
    try f.clickAt(send[0], send[1]);
    try testing.expectEqual(T.ReportShot.none, f.req(.dt_report).?.shot);
    rep.result(&f.v, true, "Ticket #7 filed");
    try f.frame();
    try testing.expectEqual(@as(usize, 0), s.note.len);
    const pn = try nodeCentre(&f, .{ .dt_btn = @intFromEnum(dt.Btn.rep_panel) });
    try f.clickAt(pn[0], pn[1]);
    try testing.expectEqual(T.ReportShot.panel, rep.shotMode(s));
    // an empty note is not sent; Esc cancels the strip
    try f.clickAt(send[0], send[1]);
    try testing.expect(f.req(.dt_report) == null);
    try f.clickAt(fld[0], fld[1]);
    try f.key(.escape, .{});
    try testing.expect(!s.open);
}

test "D157: Report clears topbar, word-wraps multi-line notes & status, and inline Set key saves + retries" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    const L = f.v.layout();

    // 1. Opening at y = 0 (from topbar) keeps clean clearance below L.top
    rep.open(&f.v, "window", "Help", .{ .x = 0, .y = 0, .w = L.w, .h = L.h }, L.w - rep.w_strip, 8);
    try f.frame();
    const g0 = rep.geo(&f.v);
    try testing.expect(g0.box.y >= L.top.y + L.top.h + 4);
    try testing.expectEqual(@as(f32, 420), g0.box.w);

    // 2. Multi-line word wrapping splits long sentences cleanly on word boundaries without horizontal clipping
    const em = f.v.emitter(&.{});
    const long_note = "The EQ analyzer freezes briefly when switching presets while audio playback is looping at 128 samples buffer size.";
    const w = rep.wrapText(&em, .micro, long_note, g0.note.w - 14);
    try testing.expect(w.n >= 2);
    for (w.lines[0..w.n]) |line| {
        try testing.expect(em.measure(.micro, line) <= g0.note.w - 14 + 0.01);
    }

    // 3. Missing-key result auto-expands inline Set key field; saving key sends tickets_config and retries queued report
    try f.typeText("Audio glitches on preset swap");
    const send_pt = try nodeCentre(&f, .{ .dt_btn = @intFromEnum(dt.Btn.rep_send) });
    try f.clickAt(send_pt[0], send_pt[1]);
    try testing.expect(f.req(.dt_report) != null);

    rep.result(&f.v, false, "Saved locally \u{2014} click Set key to add your tester key and send.");
    try f.frame();
    try testing.expect(f.v.dt.report.needs_key and f.v.dt.report.key_open);

    const kfld = try nodeCentre(&f, .{ .dt_field = @intFromEnum(dt.Field.report_key) });
    try f.clickAt(kfld[0], kfld[1]);
    try testing.expectEqual(dt.Field.report_key, f.v.dt.focus);
    try f.typeText("3daw_tester_secret_123");
    const ksave = try nodeCentre(&f, .{ .dt_btn = @intFromEnum(dt.Btn.rep_key_save) });
    try f.clickAt(ksave[0], ksave[1]);

    const cfg = f.req(.dt_call).?;
    try testing.expectEqualStrings("tickets_config", cfg.tool);
    try testing.expectEqualStrings("{\"key\":\"3daw_tester_secret_123\"}", cfg.args_json);
    try testing.expect(!f.v.dt.report.key_open);
    try testing.expect(f.v.dt.report.sending);
    // Does not emit a duplicate dt_report since the queued report is retried on disk by tickets_config
    try testing.expect(f.req(.dt_report) == null);
}
