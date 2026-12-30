//! R25 settings menus and the Audio panel, driven like a user (clicks on the top bar, menu
//! items, the panel's buttons) against a fake status: no device, no microphone.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const cm = @import("ctx_menu.zig");
const sm = @import("settings_menu.zig");
const presence = @import("presence_ui.zig");
const av = @import("areas_view.zig");

const testing = std.testing;
const View = view.View;

const devices = [_]T.AudioDevice{
    .{ .uid = "mic-uid", .name = "Built-in Mic", .in_ch = 1, .out_ch = 0 },
    .{ .uid = "spk-uid", .name = "Built-in Speakers", .in_ch = 0, .out_ch = 2 },
    .{ .uid = "box-uid", .name = "Interface", .in_ch = 4, .out_ch = 4 },
};

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project = .{},
    v: View,
    status: T.Status = .{},

    fn init(gpa: std.mem.Allocator) !F {
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        var f: F = .{ .gpa = gpa, .v = v };
        f.status.audio = .{ .running = true, .devices = &devices, .in_uid = "box-uid", .in_name = "Interface", .out_name = "Built-in Speakers", .in_channels = 4, .out_channels = 2, .sample_rate = 48_000, .buffer = 128, .in_latency_ms = 3.2, .out_latency_ms = 4.1, .overall_ms = 7.3, .n_inputs = 4 };
        f.status.audio.in_peaks[0] = 0.5;
        f.status.midi_ports = &.{ .{ .name = "Keys", .on = true }, .{ .name = "Pads", .on = false } };
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) []const T.Request {
        return f.v.update(&f.p, f.status, .{});
    }
    fn find(f: *const F, parent: u8, label: []const u8) ?u8 {
        for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (it.parent == parent and std.mem.eql(u8, it.text(), label)) return @intCast(k);
        return null;
    }
    /// Choose item `path` (labels, outermost first) in the open menu; returns the requests.
    fn choose(f: *F, path: []const []const u8) ![]const T.Request {
        var parent: u8 = cm.nil;
        for (path) |l| parent = f.find(parent, l) orelse {
            std.debug.print("menu item not found: {s}\n", .{l});
            return error.TestUnexpectedResult;
        };
        const before = f.v.requests.items.len;
        cm.choose(&f.v, parent);
        return f.v.requests.items[before..];
    }
};

test "Settings ▸ Audio: devices split by direction, rate, buffer, channels, compensation, tone, CPU; choices become settings requests" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    _ = f.frame();
    presence.pointerDown(&f.v, .settings_button);
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .settings and f.v.ctx.style == .list);
    const audio = f.find(cm.nil, "Audio").?;
    const in = f.find(audio, "Input device").?;
    // inputs only list devices with inputs; outputs only devices with outputs
    try testing.expect(f.find(in, "Built-in Mic (1 in)") != null);
    try testing.expect(f.find(in, "Built-in Speakers (2 out)") == null);
    try testing.expect(f.v.ctx.items[f.find(in, "Interface (4 in)").?].checked == true);
    const out = f.find(audio, "Output device").?;
    try testing.expect(f.find(out, "Built-in Speakers (2 out)") != null);
    try testing.expect(f.v.ctx.items[f.find(out, "System default").?].checked == true);
    for ([_][]const u8{ "Sample rate", "Buffer size", "Input channels", "Main output", "Driver error compensation", "Test tone", "CPU usage simulator", "Audio panel: meters, latency" }) |l|
        try testing.expect(f.find(audio, l) != null);
    try testing.expect(f.find(f.find(audio, "Input channels").?, "In 4") != null);

    var r = try f.choose(&.{ "Audio", "Input device", "Built-in Mic (1 in)" });
    try testing.expectEqualStrings("mic-uid", r[0].settings.in_device);
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Audio", "Input device", "No input" });
    try testing.expect(r[0].settings == .input_off);
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Audio", "Buffer size", "512 samples (10.7 ms)" });
    try testing.expectEqual(@as(u32, 512), r[0].settings.buffer);
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Audio", "Input channels", "In 2" });
    try testing.expect(r[0].settings.in_channel.ch == 1 and !r[0].settings.in_channel.on); // enabled → off
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Audio", "Driver error compensation", "+2 ms" });
    try testing.expectEqual(@as(f32, 2), r[0].settings.driver_comp_ms);
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Audio", "Test tone", "On" });
    try testing.expect(r[0].settings.test_tone);
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Audio", "Sample rate", "44.1 kHz" });
    try testing.expectEqual(@as(f64, 44_100), r[0].settings.sample_rate);
}

test "Settings ▸ Record and MIDI inputs: count-in, record quantisation, warp mode, exclusive arm/solo, ports" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    _ = f.frame();
    presence.pointerDown(&f.v, .settings_button);
    var r = try f.choose(&.{ "Record", "Count-in", "2 bars" });
    try testing.expectEqual(@as(u8, 2), r[0].settings.count_in);
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Record", "Record quantisation", "1/16" });
    try testing.expectEqualStrings("1/16", T.rec_quant_labels[r[0].settings.rec_quant]);
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Record", "Default warp mode", "Complex Pro" });
    try testing.expectEqual(core.project.WarpMode.complex_pro, r[0].settings.warp_mode);
    presence.pointerDown(&f.v, .settings_button);
    r = try f.choose(&.{ "Record", "Exclusive arm" });
    try testing.expect(!r[0].settings.exclusive_arm); // on by default → off
    presence.pointerDown(&f.v, .settings_button);
    const midi = f.find(cm.nil, "MIDI inputs").?;
    try testing.expect(f.v.ctx.items[f.find(midi, "Pads").?].checked == false);
    r = try f.choose(&.{ "MIDI inputs", "Pads" });
    try testing.expect(r[0].settings.midi_port.index == 1 and r[0].settings.midi_port.on);
}

test "exclusive arm follows Settings ▸ Record (Live layout): off = arming keeps the other tracks armed" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const gpa = testing.allocator;
    const a = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A") } })).created;
    const b = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("B") } })).created;
    _ = try f.p.apply(gpa, .{ .set_track_arm = .{ .track = a, .on = true } });
    f.v.arr.body_selects = true;
    _ = f.frame();
    const arrsel = @import("arrsel_ui.zig");
    f.v.requests.clearRetainingCapacity();
    arrsel.exclusive(&f.v, &f.p, .arm, b, true, .{});
    try testing.expectEqual(@as(usize, 2), f.v.requests.items.len); // A off, B on
    f.status.rec_prefs.exclusive_arm = false;
    _ = f.frame();
    f.v.requests.clearRetainingCapacity();
    arrsel.exclusive(&f.v, &f.p, .arm, b, true, .{});
    try testing.expectEqual(@as(usize, 1), f.v.requests.items.len); // B on only
}

test "Workspace menu (R25, D122): every workspace, every look, the window actions" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.startup(&f.v, "design/presets", null);
    _ = f.frame();
    av.openWorkspaceMenu(&f.v);
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .layouts and f.v.ctx.style == .list);
    for (f.v.ws.list.items) |w| try testing.expect(f.find(cm.nil, w.label.slice()) != null);
    try testing.expect(f.v.ws.library.items.len >= 5);
    for (f.v.ws.library.items) |l| try testing.expect(f.find(cm.nil, l.label) != null);
    var lk: u8 = cm.nil;
    for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (it.parent == cm.nil and std.mem.startsWith(u8, it.text(), "Look: ")) {
        lk = @intCast(k);
    };
    const ll = @import("layout_look_ui.zig");
    for (sm.themes) |t| {
        const cat = f.find(lk, ll.categoryOf(t.id).label()) orelse return error.CategoryMissing;
        try testing.expect(f.find(cat, t.label) != null);
    }
    const win = f.find(cm.nil, "Window").?;
    for ([_][]const u8{ "Split right", "Split below", "Maximize / restore", "Float", "Open in its own window", "Density" }) |l|
        try testing.expect(f.find(win, l) != null);
    try testing.expect(f.find(f.find(cm.nil, "Workspace").?, "Save as a new workspace") != null);
    // choosing a look asks the shell; choosing a workspace switches
    for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (std.mem.eql(u8, it.text(), "Console") and it.parent != cm.nil and f.v.ctx.items[it.parent].parent == lk) {
        const before = f.v.requests.items.len;
        cm.choose(&f.v, @intCast(k));
        try testing.expectEqualStrings("console", f.v.requests.items[before..][0].set_look.id);
    };
    av.openWorkspaceMenu(&f.v);
    const last = f.v.ws.list.items[f.v.ws.list.items.len - 1].label.slice();
    _ = try f.choose(&.{last});
    try testing.expectEqual(f.v.ws.list.items.len - 1, f.v.ws.active);
}

test "Audio panel: opens from Settings ▸ Audio, shows the meters and latencies, test tone and Change" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    _ = f.frame();
    presence.pointerDown(&f.v, .settings_button);
    _ = try f.choose(&.{ "Audio", "Audio panel: meters, latency" });
    try testing.expectEqual(view.Dialog.audio, f.v.dialog);
    _ = f.frame();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const tree = aw.written();
    for ([_][]const u8{ "dialog.audio.meter.1", "dialog.audio.meter.4", "dialog.audio.in_latency", "dialog.audio.overall", "dialog.audio.tone", "Interface (4 in)" }) |id| {
        if (std.mem.indexOf(u8, tree, id) == null) std.debug.print("missing {s}\n", .{id});
        try testing.expect(std.mem.indexOf(u8, tree, id) != null);
    }
    try testing.expect(std.mem.indexOf(u8, tree, "dialog.audio.problem") == null);
    f.status.audio.problem = "Microphone access is off";
    _ = f.frame();
    aw.clearRetainingCapacity();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    try testing.expect(std.mem.indexOf(u8, aw.written(), "dialog.audio.problem") != null);
    f.v.requests.clearRetainingCapacity();
    @import("audio_prefs_ui.zig").pointerDown(&f.v, .audio_tone);
    try testing.expect(f.v.requests.items[0].settings.test_tone);
    @import("audio_prefs_ui.zig").pointerDown(&f.v, .audio_menu);
    try testing.expect(f.v.dialog == .none and f.v.ctx.open and f.v.ctx.depth == 1);
}

test "dropouts: the card offers the larger buffer, one click takes it, Not now sends it away" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    _ = f.frame();
    try testing.expect(f.v.lk.byId("dropouts", null) == null);
    f.status.audio.offer_buffer = 256;
    f.status.audio.offer_count = 5;
    _ = f.frame();
    for ([_][]const u8{ "dropouts.use", "dropouts.no" }, 0..) |id, i| {
        const r = view.LK.rectOf(f.v.lk.byId(id, null) orelse return error.TestUnexpectedResult);
        const x = r.x + r.w / 2;
        const y = r.y + r.h / 2;
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        const q = f.frame();
        try testing.expect(q.len == 1 and q[0] == .settings);
        if (i == 0) try testing.expectEqual(@as(u32, 256), q[0].settings.buffer) else try testing.expect(q[0].settings == .buffer_offer_no);
    }
}
