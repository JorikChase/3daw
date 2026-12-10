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
