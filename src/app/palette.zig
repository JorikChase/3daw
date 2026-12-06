//! ⌘K provider (D32): actions, devices, tracks and library sounds for `ui.PaletteProvider`, and
//! what running or dropping an item does (`run`). Sections come in display order.
//!
//! Actions that need a path or a number take it from the typed text: "open ~/Music/Song.3daw",
//! "als ~/Sets/x.als", "import ~/kick.wav", "save as /tmp/New.3daw", "render /tmp/mix.wav",
//! "tempo 128". Everything else is a fixed list filtered by the words typed.
const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const App = @import("app.zig").App;
const SoundCtl = @import("sounds_ctl.zig").SoundCtl;

pub const Action = enum(u32) {
    play,
    stop,
    record,
    toggle_loop,
    undo,
    redo,
    add_track,
    remove_track,
    mute_track,
    solo_track,
    arm_track,
    add_lane,
    save,
    new_project,
    render,
    // with an argument from the text
    open_path,
    open_als,
    import_audio,
    save_as,
    render_to,
    set_tempo,

    pub fn title(a: Action) []const u8 {
        return switch (a) {
            .play => "Play",
            .stop => "Stop",
            .record => "Record",
            .toggle_loop => "Loop on/off",
            .undo => "Undo",
            .redo => "Redo",
            .add_track => "New track",
            .remove_track => "Delete selected track",
            .mute_track => "Mute selected track",
            .solo_track => "Solo selected track",
            .arm_track => "Arm selected track",
            .add_lane => "Add shaper lane to selected track",
            .save => "Save project",
            .new_project => "New project",
            .render => "Render song to render.wav",
            .open_path => "Open project",
            .open_als => "Import Ableton set (.als)",
            .import_audio => "Import audio",
            .save_as => "Save project as",
            .render_to => "Render song to",
            .set_tempo => "Set tempo",
        };
    }

    pub fn hint(a: Action) []const u8 {
        return switch (a) {
            .play, .stop => "Space",
            .record => "R",
            .toggle_loop => "L",
            .undo => "⌘Z",
            .redo => "⇧⌘Z",
            .add_track => "⌘T",
            .open_path => "type: open /path/Song.3daw",
            .open_als => "type: als /path/Set.als",
            .import_audio => "type: import /path/file.wav",
            .save_as => "type: save as /path/New.3daw",
            .render_to => "type: render /path/mix.wav",
            .set_tempo => "type: tempo 128",
            else => "",
        };
    }

    const fixed = [_]Action{ .play, .stop, .record, .toggle_loop, .undo, .redo, .add_track, .remove_track, .mute_track, .solo_track, .arm_track, .add_lane, .save, .new_project, .render, .open_path, .open_als, .import_audio, .save_as, .render_to, .set_tempo };
};

pub const Device = enum(u32) { eq = 1, shaper = 2 };

/// Every typed word appears in `hay` (case-insensitive). Empty text matches everything.
pub fn matches(text: []const u8, hay: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " \t");
    while (it.next()) |w| {
        if (std.ascii.indexOfIgnoreCase(hay, w) == null) return false;
    }
    return true;
}

/// The path argument of "verb /path" (absolute or ~/...), if the text has one.
pub fn pathArg(text: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, text, " \t");
    const i = std.mem.indexOfAny(u8, t, "/~") orelse return null;
    if (i > 0 and t[i - 1] != ' ') return null;
    return std.mem.trim(u8, t[i..], " \t");
}

fn hasExt(p: []const u8, exts: []const []const u8) bool {
    for (exts) |e| if (std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, p, "/"), e)) return true;
    return false;
}

pub const audio_exts = [_][]const u8{ ".wav", ".wave", ".mp3", ".aif", ".aiff", ".flac", ".m4a", ".caf", ".ogg" };

pub const Palette = struct {
    app: *App,
    /// The text of the last query (path/number arguments for actions).
    text: std.ArrayList(u8) = .empty,
    scratch: std.heap.ArenaAllocator,

    pub fn init(app: *App) Palette {
        return .{ .app = app, .scratch = .init(app.gpa) };
    }

    pub fn deinit(p: *Palette) void {
        p.text.deinit(p.app.gpa);
        p.scratch.deinit();
    }

    pub fn provider(p: *Palette) ui.types.PaletteProvider {
        return .{ .ctx = p, .query = queryFn, .revision = revisionFn };
    }

    fn queryFn(ctx: ?*anyopaque, text: []const u8, sink: *const ui.types.PaletteSink) void {
        const p: *Palette = @ptrCast(@alignCast(ctx.?));
        p.query(text, sink);
    }

    fn revisionFn(ctx: ?*anyopaque) u64 {
        const p: *Palette = @ptrCast(@alignCast(ctx.?));
        return (p.app.sounds.rev.load(.acquire) << 40) ^ p.app.project.revision;
    }

    /// Which actions the current text offers with an argument (path or number).
    fn argActions(text: []const u8, buf: *[4]Action) []const Action {
        var n: usize = 0;
        if (pathArg(text)) |path| {
            if (hasExt(path, &.{".als"})) {
                buf[n] = .open_als;
                n += 1;
            } else if (hasExt(path, &.{".3daw"})) {
                buf[n] = .open_path;
                buf[n + 1] = .save_as;
                n += 2;
            } else if (hasExt(path, &audio_exts)) {
                buf[n] = .import_audio;
                n += 1;
                if (hasExt(path, &.{".wav"})) {
                    buf[n] = .render_to;
                    n += 1;
                }
            }
        } else if (tempoArg(text) != null) {
            buf[n] = .set_tempo;
            n += 1;
        }
        return buf[0..n];
    }

    pub fn tempoArg(text: []const u8) ?f64 {
        var it = std.mem.tokenizeAny(u8, text, " \t");
        var saw_word = false;
        while (it.next()) |w| {
            if (std.ascii.eqlIgnoreCase(w, "tempo") or std.ascii.eqlIgnoreCase(w, "bpm")) {
                saw_word = true;
                continue;
            }
            const v = std.fmt.parseFloat(f64, w) catch continue;
            if (saw_word or std.mem.indexOf(u8, text, "bpm") != null) return if (v >= 20 and v <= 999) v else null;
        }
        return null;
    }

    pub fn query(p: *Palette, text: []const u8, sink: *const ui.types.PaletteSink) void {
        const app = p.app;
        p.text.clearRetainingCapacity();
        p.text.appendSlice(app.gpa, text) catch {};
        _ = p.scratch.reset(.retain_capacity);
        const a = p.scratch.allocator();

        // actions: argument-bearing ones first when the text has a path or number
        var abuf: [4]Action = undefined;
        const args = argActions(text, &abuf);
        for (args) |act| sink.add(.{ .section = .action, .key = @intFromEnum(act), .title = act.title(), .detail = pathArg(text) orelse text });
        if (args.len == 0) for (Action.fixed) |act| {
            if (act == .open_path or act == .open_als or act == .import_audio or act == .save_as or act == .render_to or act == .set_tempo) {
                if (text.len == 0 or !matches(text, act.title())) continue;
            } else if (!matches(text, act.title())) continue;
            sink.add(.{ .section = .action, .key = @intFromEnum(act), .title = act.title(), .detail = act.hint() });
        };
        // devices
        if (matches(text, "EQ equalizer device")) sink.add(.{ .section = .device, .key = @intFromEnum(Device.eq), .title = "EQ", .detail = "8-band equalizer" });
        if (matches(text, "Shaper device lfo volume pan filter time")) sink.add(.{ .section = .device, .key = @intFromEnum(Device.shaper), .title = "Shaper", .detail = "volume / pan / filter / time shapes" });
        // tracks
        for (app.project.tracks.items) |*t| {
            if (text.len > 0 and !matches(text, t.name.slice())) continue;
            sink.add(.{ .section = .track, .key = t.id, .title = t.name.slice(), .detail = std.fmt.allocPrint(a, "{d} clips", .{t.clips.items.len}) catch "" });
        }
        // sounds (streamed; the UI re-queries when the revision changes)
        if (args.len == 0) {
            app.sounds.request(text);
            var rows: std.ArrayList(SoundCtl.Row) = .empty;
            app.sounds.rows(&rows, a) catch {};
            for (rows.items) |r| sink.add(.{ .section = .sound, .key = r.key, .title = r.title, .detail = r.author, .licence = r.licence, .duration_s = r.duration_s });
        }
    }

    /// palette_run (track = selected track) / palette_drop (track under the pointer, `at` given).
    pub fn run(p: *Palette, section: ui.types.PaletteSection, key: u64, track: ?core.Id, at: ?core.Tick) !void {
        const app = p.app;
        switch (section) {
            .action => try p.runAction(@enumFromInt(@as(u32, @intCast(key))), track),
            .device => {
                const t = track orelse return app.say("Select a track first", .{});
                const kind: core.project.DeviceKind = switch (@as(Device, @enumFromInt(@as(u32, @intCast(key))))) {
                    .eq => .eq,
                    .shaper => .shaper,
                };
                _ = try app.applyCommand(.{ .add_device = .{ .track = t, .kind = kind } });
            },
            .track => {
                // No selection API into the UI yet: reveal by moving the playhead to its first clip.
                const ti = app.project.trackIndex(key) orelse return error.NotFound;
                const tr = &app.project.tracks.items[ti];
                if (tr.clips.items.len > 0) try app.transport(.{ .locate = tr.clips.items[0].start });
                app.say("Track {s}", .{tr.name.slice()});
            },
            .sound => {
                const where = at orelse app.engine.snapshot().playhead;
                try app.dropSound(key, track, where);
            },
            .plugin => app.say("Plugins arrive with the plugin host (not yet)", .{}),
        }
    }

    fn runAction(p: *Palette, act: Action, track: ?core.Id) !void {
        const app = p.app;
        const text = p.text.items;
        switch (act) {
            .play => try app.transport(.play),
            .stop => try app.transport(.stop),
            .record => try app.transport(.{ .record = true }),
            .toggle_loop => {
                if (!app.loop.on and app.loop.end <= app.loop.start) {
                    app.loop.start = 0;
                    app.loop.end = core.time.bars(4, app.project.beats_per_bar);
                }
                try app.transport(.{ .loop = .{ .on = !app.loop.on } });
            },
            .undo => _ = try app.undo(),
            .redo => _ = try app.redo(),
            .add_track => _ = try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Track") } }),
            .remove_track => _ = try app.applyCommand(.{ .remove_track = .{ .track = track orelse return app.say("Select a track first", .{}) } }),
            .mute_track, .solo_track, .arm_track => {
                const id = track orelse return app.say("Select a track first", .{});
                const t = app.project.findTrack(id) orelse return error.NotFound;
                _ = try app.applyCommand(switch (act) {
                    .mute_track => .{ .set_track_mute = .{ .track = id, .on = !t.mute } },
                    .solo_track => .{ .set_track_solo = .{ .track = id, .on = !t.solo } },
                    else => .{ .set_track_arm = .{ .track = id, .on = !t.arm } },
                });
            },
            .add_lane => _ = try app.applyCommand(.{ .add_shaper_lane = .{ .track = track orelse return app.say("Select a track first", .{}) } }),
            .save => try app.startUiLong(.{ .save = app.folder }),
            .new_project => {
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                const f = try app.newProject(null, arena.allocator());
                app.say("New project {s}", .{f});
            },
            .render => {
                const out = try std.fmt.allocPrint(p.scratch.allocator(), "{s}/render.wav", .{app.folder});
                try app.startUiLong(.{ .render_offline = .{ .range = .{ .start = 0, .end = @import("engine").engine.projectEnd(&app.project) }, .path = out } });
            },
            .open_path => try app.startUiLong(.{ .open = try p.needPath(text) }),
            .open_als => try app.startUiLong(.{ .open_als = .{ .path = try p.needPath(text) } }),
            .save_as => try app.startUiLong(.{ .save = try p.needPath(text) }),
            .render_to => try app.startUiLong(.{ .render_offline = .{ .range = .{ .start = 0, .end = @import("engine").engine.projectEnd(&app.project) }, .path = try p.needPath(text) } }),
            .import_audio => try app.importAt(try p.needPath(text), track, app.engine.snapshot().playhead),
            .set_tempo => _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = tempoArg(text) orelse return error.BadValue } }),
        }
    }

    /// Path argument with `~` expanded (into the scratch arena).
    fn needPath(p: *Palette, text: []const u8) ![]const u8 {
        const path = pathArg(text) orelse return error.NoPath;
        if (path[0] == '~') {
            const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return error.NoPath;
            return std.fmt.allocPrint(p.scratch.allocator(), "{s}{s}", .{ home, path[1..] });
        }
        return path;
    }
};

test "palette text helpers" {
    try std.testing.expect(matches("new tr", "New track"));
    try std.testing.expect(!matches("new x", "New track"));
    try std.testing.expectEqualStrings("/a b/Song.3daw", pathArg("open /a b/Song.3daw").?);
    try std.testing.expectEqualStrings("~/x.als", pathArg("als ~/x.als").?);
    try std.testing.expect(pathArg("a/b") == null);
    try std.testing.expectEqual(@as(?f64, 128), Palette.tempoArg("tempo 128"));
    try std.testing.expectEqual(@as(?f64, 90.5), Palette.tempoArg("90.5 bpm"));
    try std.testing.expect(Palette.tempoArg("track 2") == null);
}
