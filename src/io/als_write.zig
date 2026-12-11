//! Ableton Live `.als` export (D20, D71; R10, R18): a 3DAW project → a Live 12 set.
//!
//! Clean-room (D2, D25): every element we write is a template cut from sets Live itself saved
//! (`src/io/als_tmpl/*.xml`, built by `scripts/als_templates.py` from Jorik's own sets), filled
//! with the project's values. Nothing of Live's program is inspected.
//!
//! Templates use three placeholders (see the script): `{{KEY}}` / `{{KEY=default}}` values,
//! `{{*KEY}}` blocks of child elements, `{{@N}}` pointee-space ids. Each inserted template gets
//! a fresh id range (its ids shifted past everything written so far), and `NextPointeeId` is set
//! above the highest id, as Live requires.
//!
//! What is written (the reverse of `als.zig`'s import):
//! - tempo and meter; audio, MIDI, group and return tracks, the main track; names, colours,
//!   volume, pan, mute (Speaker), solo, group membership (TrackGroupId + output to the group),
//!   sends (one slot per return, pre/post per return in `SendsPre`)
//! - arrangement audio clips (position, length, start offset, gain, warp on/off + mode, warp
//!   markers, transpose/detune, the sample's path, rate and length) and MIDI clips (notes with
//!   velocity and mute, clip mute = Live's "deactivated"); take lanes (D69 playlists)
//! - VST3 and AU plug-ins with their saved state (VST3: our JUCE blob split back into Live's
//!   ProcessorState / ControllerState; AU: the ClassInfo property list as Live's Buffer)
//! - native devices as Live stand-ins: EQ → EQ Eight (bands 1–8), compressor → Compressor,
//!   limiter → Limiter, saturator → Saturator, delay → Delay, reverb → Reverb, multiband →
//!   Multiband Dynamics (main parameters mapped, see `standIn`); shaper, Tune and CLAP plug-ins
//!   become a neutral Utility named after them so the chain position survives
//! - D100: automation of track gain/pan and of the devices above (as Live envelopes on the
//!   matching parameter; curves, holds and steps as the straight breakpoints they play), and the
//!   Live devices an import kept as placeholders, MIDI effects in front of the instrument, with
//!   their own envelopes
//! Everything else (other automation lanes, modulators, shaper lanes, clip fades and gain
//! envelopes, linked clips as links, EQ bands 9–24 / dynamics / M-S placement, compressor
//! sidechains) is listed in `Report.lines`.
//!
//! Not for the audio thread.
const std = @import("std");
const core = @import("core");
const plug = @import("als_plugins.zig");
const als = @import("als.zig");
const Io = std.Io;
const P = core.project;
const S = core.project.session;
const time = core.time;
const Name = core.Name;

const tpq: f64 = @floatFromInt(time.ticks_per_quarter);

/// Live's mixer limits (the templates' MidiControllerRange): −70 dB .. +6 dB.
const live_vol_min: f64 = 0.0003162277571;
const live_vol_max: f64 = 1.99526238;

const tmpl = struct {
    const set = @embedFile("als_tmpl/set.xml");
    const audio_track = @embedFile("als_tmpl/audio_track.xml");
    const midi_track = @embedFile("als_tmpl/midi_track.xml");
    const group_track = @embedFile("als_tmpl/group_track.xml");
    const return_track = @embedFile("als_tmpl/return_track.xml");
    const send = @embedFile("als_tmpl/send.xml");
    const take_lane = @embedFile("als_tmpl/take_lane.xml");
    // D75 Session view
    const clip_slot = @embedFile("als_tmpl/clip_slot.xml");
    const group_slot = @embedFile("als_tmpl/group_slot.xml");
    const scene = @embedFile("als_tmpl/scene.xml");
    /// D117: one arrangement locator (Live's LiveSet/Locators/Locators/Locator).
    const locator = @embedFile("als_tmpl/locator.xml");
    const audio_clip = @embedFile("als_tmpl/audio_clip.xml");
    const midi_clip = @embedFile("als_tmpl/midi_clip.xml");
    const eq8 = @embedFile("als_tmpl/dev_eq8.xml");
    const compressor = @embedFile("als_tmpl/dev_compressor.xml");
    const limiter = @embedFile("als_tmpl/dev_limiter.xml");
    const saturator = @embedFile("als_tmpl/dev_saturator.xml");
    const delay = @embedFile("als_tmpl/dev_delay.xml");
    const reverb = @embedFile("als_tmpl/dev_reverb.xml");
    const multiband = @embedFile("als_tmpl/dev_multiband.xml");
    const utility = @embedFile("als_tmpl/dev_utility.xml");
    const vst3 = @embedFile("als_tmpl/dev_vst3.xml");
    const au = @embedFile("als_tmpl/dev_au.xml");
};

// ---------------------------------------------------------------- report

pub const Counts = struct {
    tracks: usize = 0,
    groups: usize = 0,
    returns: usize = 0,
    sends: usize = 0,
    audio_clips: usize = 0,
    warped_clips: usize = 0,
    warp_markers: usize = 0,
    midi_clips: usize = 0,
    notes: usize = 0,
    take_lanes: usize = 0,
    plugins: usize = 0,
    plugin_states: usize = 0,
    /// Plug-in states we could not read or split (plug-in written with its defaults).
    plugin_state_errors: usize = 0,
    eq_devices: usize = 0,
    /// Native devices written as the matching Live device with mapped parameters.
    stand_ins: usize = 0,
    /// Devices written as a named neutral Utility (shaper, Tune, CLAP).
    placeholders: usize = 0,
    /// D100: Live devices kept as `live` placeholders, written back as Live's own XML.
    live_devices: usize = 0,
    /// Clips that cannot live where they are in Live (clips on group/return/main tracks).
    clips_dropped: usize = 0,
    automation_lanes: usize = 0,
    modulators: usize = 0,
    shaper_lanes: usize = 0,
    clips_with_fades: usize = 0,
    clips_with_gain_envelopes: usize = 0,
    linked_clips: usize = 0,
    media_missing: usize = 0,
    // D75 Session view
    scenes: usize = 0,
    session_clips: usize = 0,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    counts: Counts = .{},
    lines: []const []const u8 = &.{},

    pub fn deinit(r: *Report) void {
        r.arena.deinit();
        r.* = undefined;
    }
};

/// Where a media file is and what it is, as the set refers to it.
pub const MediaRef = struct {
    /// Absolute path written to `FileRef/Path`.
    abs: []const u8 = "",
    /// Path relative to the `.als`'s folder written to `FileRef/RelativePath` (empty = none).
    rel: []const u8 = "",
    size: u64 = 0,
    /// Unix seconds.
    mtime: i64 = 0,
    exists: bool = false,
};

/// What the writer needs from outside the project model: media locations and plug-in states.
pub const Inputs = struct {
    /// Parallel to `project.media.items`.
    media: []const MediaRef = &.{},
    ctx: ?*anyopaque = null,
    /// Plug-in state bytes for a `PluginRef.state_path` (null: none / unreadable).
    state: ?*const fn (ctx: ?*anyopaque, path: []const u8) ?[]const u8 = null,
    creator: []const u8 = "3DAW",
};

// ---------------------------------------------------------------- export to a file

pub const ExportError = error{ TemplateKey, BadTemplate, NoMain } || std.mem.Allocator.Error;

/// Write `project` (whose folder is `project_dir`) as a gzipped Live set at `als_path`.
/// Media is referenced where it is (absolute path + path relative to the set); nothing is
/// copied. Caller owns the report.
pub fn exportAls(gpa: std.mem.Allocator, io: Io, project: *const core.Project, project_dir: []const u8, als_path: []const u8) !Report {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const out_dir = std.fs.path.dirname(als_path) orelse ".";
    try Io.Dir.cwd().createDirPath(io, out_dir);
    const out_abs = try Io.Dir.cwd().realPathFileAlloc(io, out_dir, sa);
    const proj_abs = Io.Dir.cwd().realPathFileAlloc(io, project_dir, sa) catch try sa.dupe(u8, project_dir);

    const refs = try sa.alloc(MediaRef, project.media.items.len);
    for (project.media.items, refs) |m, *r| {
        const abs = try std.fs.path.join(sa, &.{ proj_abs, m.path.slice() });
        r.* = .{ .abs = abs, .rel = try std.fs.path.relativePosix(sa, "/", out_abs, abs) };
        if (Io.Dir.cwd().statFile(io, abs, .{})) |st| {
            r.size = st.size;
            r.mtime = st.mtime.toSeconds();
            r.exists = true;
        } else |_| {}
    }
    const Ctx = struct {
        io: Io,
        dir: []const u8,
        a: std.mem.Allocator,
        fn state(c: ?*anyopaque, path: []const u8) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(c.?));
            const full = std.fs.path.join(self.a, &.{ self.dir, path }) catch return null;
            return Io.Dir.cwd().readFileAlloc(self.io, full, self.a, .limited(256 << 20)) catch null;
        }
    };
    var ctx: Ctx = .{ .io = io, .dir = proj_abs, .a = sa };
    var res = try render(gpa, project, .{ .media = refs, .ctx = &ctx, .state = Ctx.state });
    defer gpa.free(res.xml);
    errdefer res.report.deinit();
    const gz = try gzip(gpa, res.xml);
    defer gpa.free(gz);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = als_path, .data = gz });
    return res.report;
}

pub fn gzip(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    var aw = try Io.Writer.Allocating.initCapacity(gpa, data.len / 8 + 256);
    errdefer aw.deinit();
    var buf: [std.compress.flate.max_window_len]u8 = undefined;
    var c = try std.compress.flate.Compress.init(&aw.writer, &buf, .gzip, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------- render to XML

pub const Rendered = struct { xml: []u8, report: Report };

/// The set as XML text (not gzipped). Pure apart from `in.state`.
pub fn render(gpa: std.mem.Allocator, p: *const core.Project, in: Inputs) ExportError!Rendered {
    var report: Report = .{ .arena = .init(gpa) };
    errdefer report.deinit();
    var w: W = .{ .ar = report.arena.allocator(), .p = p, .in = in, .report = &report };
    const set_ids = idRange(tmpl.set) orelse return error.BadTemplate;
    w.next_id = set_ids[1] + 1;
    const xml = try w.set();
    report.lines = w.lines.items;
    return .{ .xml = try gpa.dupe(u8, xml), .report = report };
}

const Val = struct { []const u8, []const u8 };

/// Lowest and highest `{{@N}}` in a template.
/// D100: a Live device's saved XML as a template for `W.inst`: the device's own `Id` becomes
/// {{ID}}, and every global id inside it — `…Target Id="n"`, `Pointee Id="n"` and the
/// `PointeeId Value="n"` that refer to them — becomes {{@n+1}}, so `inst` moves them into a
/// fresh range (the +1 keeps an id of 0 inside the range). Braces in the XML itself are
/// escaped Live would never write, so the template syntax cannot clash.
fn liveTemplate(a: std.mem.Allocator, xml: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, xml.len + 64);
    // the opening tag's Id
    const gt = std.mem.indexOfScalar(u8, xml, '>') orelse return error.BadTemplate;
    var i: usize = 0;
    if (std.mem.indexOf(u8, xml[0..gt], " Id=\"")) |p| {
        const v0 = p + 5;
        const v1 = std.mem.indexOfScalarPos(u8, xml, v0, '"') orelse return error.BadTemplate;
        try out.appendSlice(a, xml[0..v0]);
        try out.appendSlice(a, "{{ID}}");
        i = v1;
    }
    while (i < xml.len) {
        // next `Id="` or `PointeeId Value="` whose element is a target, a pointee or a pointee id
        const nx = std.mem.indexOfPos(u8, xml, i, "Id=\"") orelse break;
        const v0 = nx + 4;
        const v1 = std.mem.indexOfScalarPos(u8, xml, v0, '"') orelse break;
        var ts = nx;
        while (ts > 0 and xml[ts - 1] != '<') ts -= 1;
        const head = xml[ts..nx];
        const tag_end = std.mem.indexOfAny(u8, head, " \t\n") orelse head.len;
        const tag = head[0..tag_end];
        const global = std.mem.endsWith(u8, tag, "Target") or std.mem.eql(u8, tag, "Pointee");
        const n = std.fmt.parseInt(u64, xml[v0..v1], 10) catch null;
        if (global and n != null and std.mem.eql(u8, std.mem.trim(u8, head[tag_end..], " \t\n"), "")) {
            try out.appendSlice(a, xml[i..v0]);
            try out.print(a, "{{{{@{d}}}}}", .{n.? + 1});
        } else {
            try out.appendSlice(a, xml[i..v1]);
        }
        i = v1;
    }
    try out.appendSlice(a, xml[i..]);
    // references: <PointeeId Value="n" />
    var res: std.ArrayList(u8) = .empty;
    var j: usize = 0;
    const key = "<PointeeId Value=\"";
    while (std.mem.indexOfPos(u8, out.items, j, key)) |p| {
        const v0 = p + key.len;
        const v1 = std.mem.indexOfScalarPos(u8, out.items, v0, '"') orelse break;
        try res.appendSlice(a, out.items[j..v0]);
        if (std.fmt.parseInt(u64, out.items[v0..v1], 10)) |n| {
            try res.print(a, "{{{{@{d}}}}}", .{n + 1});
        } else |_| try res.appendSlice(a, out.items[v0..v1]);
        j = v1;
    }
    try res.appendSlice(a, out.items[j..]);
    return res.items;
}

/// D100: the shift `W.inst` will give template `t`'s `{{@N}}` ids when `next_id` is the next
/// free id (call right before that `inst`).
fn templateOffset(t: []const u8, next_id: u64) i64 {
    const r = idRange(t) orelse return 0;
    if (r[1] == 0) return 0;
    return @as(i64, @intCast(next_id)) - @as(i64, @intCast(r[0]));
}

/// D100: the `{{@N}}` of the first `AutomationTarget` after the elements `path` (each found
/// after the previous one; the leading tabs/newline pin the depth). Null if missing.
fn templateTarget(t: []const u8, path: []const []const u8) ?u64 {
    var pos: usize = 0;
    for (path) |e| pos = (std.mem.indexOfPos(u8, t, pos, e) orelse return null) + e.len;
    const key = "<AutomationTarget Id=\"{{@";
    const a = (std.mem.indexOfPos(u8, t, pos, key) orelse return null) + key.len;
    const b = std.mem.indexOfPos(u8, t, a, "}}") orelse return null;
    return std.fmt.parseInt(u64, t[a..b], 10) catch null;
}

fn idRange(t: []const u8) ?[2]u64 {
    var lo: u64 = std.math.maxInt(u64);
    var hi: u64 = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, t, i, "{{@")) |a| {
        const b = std.mem.indexOfPos(u8, t, a, "}}") orelse return null;
        const n = std.fmt.parseInt(u64, t[a + 3 .. b], 10) catch return null;
        lo = @min(lo, n);
        hi = @max(hi, n);
        i = b + 2;
    }
    return if (hi == 0) .{ 0, 0 } else .{ lo, hi };
}

fn escape(out: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\n' => try out.appendSlice(a, "&#x0A;"),
        '\r' => try out.appendSlice(a, "&#x0D;"),
        '\t' => try out.appendSlice(a, "&#x09;"),
        else => try out.append(a, c),
    };
}

/// Fill template `t`: `vals` for `{{KEY}}` (escaped), `blocks` for `{{*KEY}}` (inserted as is,
/// every line after the first indented like the marker), `{{@N}}` → N + `off`.
fn fill(a: std.mem.Allocator, t: []const u8, vals: []const Val, blocks: []const Val, off: i64) ExportError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, t.len + 256);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, t, i, "{{")) |s| {
        try out.appendSlice(a, t[i..s]);
        const e = std.mem.indexOfPos(u8, t, s, "}}") orelse return error.BadTemplate;
        const key = t[s + 2 .. e];
        i = e + 2;
        if (key.len > 0 and key[0] == '@') {
            const n = std.fmt.parseInt(i64, key[1..], 10) catch return error.BadTemplate;
            try out.print(a, "{d}", .{n + off});
        } else if (key.len > 0 and key[0] == '*') {
            const v = lookup(blocks, key[1..]) orelse {
                std.log.err("als_write: no block {s}", .{key});
                return error.TemplateKey;
            };
            // indentation of the marker's line
            var ls = s;
            while (ls > 0 and t[ls - 1] != '\n') ls -= 1;
            const indent = t[ls..s];
            var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, v, "\n"), '\n');
            var first = true;
            while (lines.next()) |l| {
                if (!first) {
                    try out.append(a, '\n');
                    try out.appendSlice(a, indent);
                }
                try out.appendSlice(a, l);
                first = false;
            }
        } else {
            const eqi = std.mem.indexOfScalar(u8, key, '=');
            const name = if (eqi) |q| key[0..q] else key;
            if (lookup(vals, name)) |v| {
                try escape(&out, a, v);
            } else if (eqi) |q| {
                try out.appendSlice(a, key[q + 1 ..]);
            } else {
                std.log.err("als_write: no value {s}", .{key});
                return error.TemplateKey;
            }
        }
    }
    try out.appendSlice(a, t[i..]);
    return out.items;
}

fn lookup(list: []const Val, k: []const u8) ?[]const u8 {
    // later entries win, so callers can override a default set earlier
    var i = list.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, list[i][0], k)) return list[i][1];
    }
    return null;
}

// ---------------------------------------------------------------- the writer

const W = struct {
    ar: std.mem.Allocator,
    p: *const core.Project,
    in: Inputs,
    report: *Report,
    next_id: u64 = 0,
    lines: std.ArrayList([]const u8) = .empty,
    /// D75: the clip being written sits in a session slot with these launch settings.
    sess: ?S.Launch = null,
    /// D100: the automation envelopes of the track being written (its devices' and its
    /// mixer's), and how many of its lanes they cover.
    envs: std.ArrayList(u8) = .empty,
    n_envs: usize = 0,
    lanes_done: usize = 0,

    fn line(w: *W, comptime fmt: []const u8, args: anytype) !void {
        try w.lines.append(w.ar, try std.fmt.allocPrint(w.ar, fmt, args));
    }

    fn str(w: *W, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(w.ar, fmt, args);
    }

    fn num(w: *W, x: f64) ![]const u8 {
        if (!std.math.isFinite(x)) return "0";
        if (x == @round(x) and @abs(x) < 1e15) return w.str("{d}", .{@as(i64, @intFromFloat(x))});
        return w.str("{d}", .{x});
    }

    fn boolean(b: bool) []const u8 {
        return if (b) "true" else "false";
    }

    /// One template instance with fresh pointee ids.
    fn inst(w: *W, t: []const u8, vals: []const Val, blocks: []const Val) ExportError![]u8 {
        const r = idRange(t) orelse return error.BadTemplate;
        const off: i64 = if (r[1] == 0) 0 else @as(i64, @intCast(w.next_id)) - @as(i64, @intCast(r[0]));
        if (r[1] != 0) w.next_id += r[1] - r[0] + 1;
        return fill(w.ar, t, vals, blocks, off);
    }

    // ---- set

    fn set(w: *W) ExportError![]u8 {
        const p = w.p;
        const c = &w.report.counts;
        const main_i = P.mainIndex(p);

        // returns in project order; Live lists them after every other track
        var rets: std.ArrayList(core.Id) = .empty;
        for (p.tracks.items) |t| if (t.role == .ret) try rets.append(w.ar, t.id);

        // Live track ids: 10 + position in our output order
        var order: std.ArrayList(usize) = .empty;
        for (p.tracks.items, 0..) |t, i| if (t.role != .ret and t.role != .main and (t.parent == P.none or p.trackIndex(t.parent) == null)) try w.dfs(&order, i);
        for (p.tracks.items, 0..) |t, i| if (t.role == .ret) try order.append(w.ar, i);
        const live_id = try w.ar.alloc(i64, p.tracks.items.len);
        @memset(live_id, -1);
        for (order.items, 0..) |ti, k| live_id[ti] = @intCast(10 + k);

        var tracks: std.ArrayList(u8) = .empty;
        for (order.items) |ti| {
            const xml = try w.track(ti, live_id, rets.items);
            if (tracks.items.len > 0) try tracks.append(w.ar, '\n');
            try tracks.appendSlice(w.ar, xml);
            c.tracks += 1;
        }

        var pre: std.ArrayList(u8) = .empty;
        for (rets.items, 0..) |rid, k| {
            if (k > 0) try pre.append(w.ar, '\n');
            try pre.print(w.ar, "<SendPreBool Id=\"{d}\" Value=\"{s}\" />", .{ k, boolean(w.returnIsPre(rid)) });
        }

        var main_vol: f64 = 1;
        var main_pan: f64 = 0;
        var main_devs: []const u8 = "";
        w.envs = .empty;
        w.n_envs = 0;
        w.lanes_done = 0;
        if (main_i) |mi| {
            const mt = &p.tracks.items[mi];
            main_vol = try w.volume(mt);
            main_pan = std.math.clamp(mt.pan, -1, 1);
            main_devs = try w.devices(mt);
            if (mt.clips.items.len + mt.midi_clips.items.len > 0) {
                c.clips_dropped += mt.clips.items.len + mt.midi_clips.items.len;
                try w.line("Main track: {d} clips not exported (Live's Main has no clips)", .{mt.clips.items.len + mt.midi_clips.items.len});
            }
            // the set's own ids are written as they are (offset 0)
            try w.mixerEnvelopes(mt, templateTarget(tmpl.set, &.{ "\t\t<MainTrack ", "\t\t\t\t<Mixer>", "\n\t\t\t\t\t<Volume>" }), templateTarget(tmpl.set, &.{ "\t\t<MainTrack ", "\t\t\t\t<Mixer>", "\n\t\t\t\t\t<Pan>" }), 0);
            try w.lossy(mt);
        }
        const main_envs = w.envs.items;

        const tempo = std.math.clamp(p.tempo_bpm, 20, 999);
        const bpb = @max(p.beats_per_bar, 1);
        const ts_enum: i64 = @as(i64, bpb) - 1 + 99 * 2; // n/4 (core counts bars in quarter notes)
        try w.summarize();
        // the set's own ids stay as they are; NEXT_POINTEE_ID is above every id written
        const body = try fill(w.ar, tmpl.set, &.{
            .{ "CREATOR", w.in.creator },
            .{ "NEXT_POINTEE_ID", try w.str("{d}", .{w.next_id + 1}) },
            .{ "TEMPO", try w.num(tempo) },
            .{ "TIME_SIG", try w.str("{d}", .{ts_enum}) },
            .{ "MAIN_VOLUME", try w.num(main_vol) },
            .{ "MAIN_PAN", try w.num(main_pan) },
            .{ "GLOBAL_QUANT", try w.str("{d}", .{liveLaunchQuant(p.launch_quant) - 1}) },
        }, &.{
            .{ "SCENES", try w.sceneList() },
            .{ "LOCATORS", try w.locatorList() },
            .{ "TRACKS", tracks.items },
            .{ "SENDS_PRE", pre.items },
            .{ "MAIN_DEVICES", main_devs },
            .{ "MAIN_ENVELOPES", main_envs },
        }, 0);
        return body;
    }

    fn dfs(w: *W, order: *std.ArrayList(usize), i: usize) !void {
        const p = w.p;
        try order.append(w.ar, i);
        if (p.tracks.items[i].role != .group) return;
        const gid = p.tracks.items[i].id;
        for (p.tracks.items, 0..) |t, j| if (t.parent == gid and t.role != .ret and t.role != .main) try w.dfs(order, j);
    }

    /// Live's pre/post switch is per return: pre when every active send to it is pre.
    fn returnIsPre(w: *W, rid: core.Id) bool {
        var any = false;
        var all_pre = true;
        for (w.p.tracks.items) |t| for (t.sends) |s| if (s.target == rid) {
            any = true;
            all_pre = all_pre and s.pre;
        };
        return any and all_pre;
    }

    fn volume(w: *W, t: *const P.Track) !f64 {
        const lin = std.math.pow(f64, 10, @as(f64, t.gain_db) / 20);
        if (lin > live_vol_max * 1.0001) try w.line("\"{s}\": {d:.1} dB is above Live's +6 dB; written as +6 dB", .{ t.name.slice(), t.gain_db });
        return std.math.clamp(lin, live_vol_min, live_vol_max);
    }

    // ---- tracks

    fn track(w: *W, ti: usize, live_id: []const i64, rets: []const core.Id) ExportError![]u8 {
        const p = w.p;
        const t = &p.tracks.items[ti];
        const c = &w.report.counts;
        const role = t.role;
        const group_live: i64 = if (t.parent != P.none and role != .ret) if (p.trackIndex(t.parent)) |gi| live_id[gi] else -1 else -1;
        const to_group = group_live >= 0;

        // sends: one slot per return
        var sends: std.ArrayList(u8) = .empty;
        for (rets, 0..) |rid, k| {
            var amount: f64 = live_vol_min;
            if (role != .ret) for (t.sends) |s| if (s.target == rid) {
                amount = std.math.clamp(std.math.pow(f64, 10, @as(f64, s.gain_db) / 20), live_vol_min, 1);
                c.sends += 1;
            };
            if (k > 0) try sends.append(w.ar, '\n');
            try sends.appendSlice(w.ar, try w.inst(tmpl.send, &.{
                .{ "ID", try w.str("{d}", .{k}) },
                .{ "AMOUNT", try w.num(amount) },
                .{ "ENABLED", boolean(role != .ret) },
            }, &.{}));
        }

        w.envs = .empty;
        w.n_envs = 0;
        w.lanes_done = 0;
        const devs = try w.devices(t);
        var clips: []const u8 = "";
        var lanes: []const u8 = "";
        var take_counter: usize = 1;
        switch (role) {
            .normal => {
                const r = try w.trackClips(t, &take_counter);
                clips = r[0];
                lanes = r[1];
            },
            .group, .ret => {
                const n = t.clips.items.len + t.midi_clips.items.len;
                if (n > 0) {
                    c.clips_dropped += n;
                    try w.line("\"{s}\": {d} clips on a {s} track not exported (Live's group and return tracks hold no clips)", .{ t.name.slice(), n, if (role == .group) "group" else "return" });
                }
            },
            .main => unreachable,
        }
        if (role == .group) c.groups += 1;
        if (role == .ret) c.returns += 1;

        const t_src = switch (role) {
            .group => tmpl.group_track,
            .ret => tmpl.return_track,
            else => if (t.kind == .midi) tmpl.midi_track else tmpl.audio_track,
        };
        // D75: one slot per scene (Live needs the same count on every track)
        var slots: []const u8 = "";
        var freeze: []const u8 = "";
        var gslots: []const u8 = "";
        switch (role) {
            .normal => {
                slots = try w.slotList(ti, true);
                freeze = try w.slotList(ti, false);
            },
            .group => gslots = try w.groupSlots(),
            else => {},
        }
        // D100: mixer envelopes, their targets where this `inst` will put them
        const off = templateOffset(t_src, w.next_id);
        try w.mixerEnvelopes(t, templateTarget(t_src, &.{ "\t\t<Mixer>", "\n\t\t\t<Volume>" }), templateTarget(t_src, &.{ "\t\t<Mixer>", "\n\t\t\t<Pan>" }), off);
        try w.lossy(t);
        return w.inst(t_src, &.{
            .{ "ID", try w.str("{d}", .{live_id[ti]}) },
            .{ "NAME", t.name.slice() },
            .{ "COLOR", try w.str("{d}", .{colorIndex(t.color)}) },
            .{ "GROUP_ID", try w.str("{d}", .{group_live}) },
            .{ "OUT_TARGET", if (to_group) "AudioOut/GroupTrack" else "AudioOut/Main" },
            .{ "OUT_UPPER", if (to_group) "Group" else "Main" },
            .{ "VOLUME", try w.num(try w.volume(t)) },
            .{ "PAN", try w.num(std.math.clamp(t.pan, -1, 1)) },
            .{ "SPEAKER", boolean(!t.mute) },
            .{ "SOLO", boolean(t.solo) },
            .{ "LANES_FOLDED", boolean(!t.show_lanes) },
            .{ "TAKE_COUNTER", try w.str("{d}", .{take_counter}) },
        }, &.{
            .{ "SENDS", sends.items },
            .{ "DEVICES", devs },
            .{ "CLIPS", clips },
            .{ "TAKE_LANES", lanes },
            .{ "SLOTS", slots },
            .{ "FREEZE_SLOTS", freeze },
            .{ "GROUP_SLOTS", gslots },
            .{ "ENVELOPES", w.envs.items },
        });
    }

    // ---- D75 Session view: scenes, clip slots, launch settings

    fn nScenes(w: *const W) usize {
        return if (w.p.scenes.items.len > 0) w.p.scenes.items.len else 8; // Live's empty set has 8
    }

    /// The track's clip slots (`clips`: with the session clips; the freeze sequencer's are empty).
    fn slotList(w: *W, ti: usize, clips: bool) ExportError![]const u8 {
        const p = w.p;
        const t = &p.tracks.items[ti];
        var out: std.ArrayList(u8) = .empty;
        for (0..w.nScenes()) |si| {
            var value: []const u8 = "<Value />";
            if (clips and si < p.scenes.items.len) if (S.slotClip(p, ti, p.scenes.items[si].id)) |any| {
                const xml = switch (any) {
                    .audio => |l| if (t.kind == .audio) try w.sessionClip(t, &p.tracks.items[l.track].clips.items[l.clip], null) else "",
                    .midi => |l| if (t.kind == .midi) try w.sessionClip(t, null, &p.tracks.items[l.track].midi_clips.items[l.index]) else "",
                };
                if (xml.len > 0) {
                    var v: std.ArrayList(u8) = .empty;
                    try v.appendSlice(w.ar, "<Value>");
                    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, xml, "\n"), '\n');
                    while (it.next()) |ln| try v.print(w.ar, "\n\t{s}", .{ln});
                    try v.appendSlice(w.ar, "\n</Value>");
                    value = v.items;
                    w.report.counts.session_clips += 1;
                } else {
                    w.report.counts.clips_dropped += 1;
                    try w.line("\"{s}\": a session clip of the other kind not exported", .{t.name.slice()});
                }
            };
            if (si > 0) try out.append(w.ar, '\n');
            try out.appendSlice(w.ar, try w.inst(tmpl.clip_slot, &.{.{ "ID", try w.str("{d}", .{si}) }}, &.{.{ "VALUE", value }}));
        }
        return out.items;
    }

    fn sessionClip(w: *W, t: *const P.Track, a: ?*const P.Clip, m: ?*const P.MidiClip) ExportError![]const u8 {
        w.sess = if (a) |x| x.launch else m.?.launch;
        defer w.sess = null;
        return if (a) |x| w.audioClip(t, x, 0, 0) else w.midiClip(t, m.?, 0, 0);
    }

    fn groupSlots(w: *W) ExportError![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (0..w.nScenes()) |si| {
            if (si > 0) try out.append(w.ar, '\n');
            try out.appendSlice(w.ar, try w.inst(tmpl.group_slot, &.{.{ "ID", try w.str("{d}", .{si}) }}, &.{}));
        }
        return out.items;
    }

    /// D117: the arrangement locators (time in beats).
    fn locatorList(w: *W) ExportError![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (w.p.locators.items, 0..) |l, k| {
            if (k > 0) try out.append(w.ar, '\n');
            const beats = @as(f64, @floatFromInt(l.tick)) / @as(f64, @floatFromInt(core.time.ticks_per_quarter));
            try out.appendSlice(w.ar, try w.inst(tmpl.locator, &.{
                .{ "ID", try w.str("{d}", .{k}) },
                .{ "TIME", try w.num(beats) },
                .{ "NAME", l.name.slice() },
            }, &.{}));
        }
        return out.items;
    }

    fn sceneList(w: *W) ExportError![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (0..w.nScenes()) |si| {
            const sc: S.Scene = if (si < w.p.scenes.items.len) w.p.scenes.items[si] else .{ .id = 0 };
            if (si > 0) try out.append(w.ar, '\n');
            try out.appendSlice(w.ar, try w.inst(tmpl.scene, &.{
                .{ "ID", try w.str("{d}", .{si}) },
                .{ "NAME", sc.name.slice() },
                .{ "COLOR", if (sc.color == 0) "-1" else try w.str("{d}", .{colorIndex(sc.color)}) },
            }, &.{}));
        }
        if (w.p.scenes.items.len > 0) w.report.counts.scenes = w.p.scenes.items.len;
        return out.items;
    }

    /// The launch fields of a clip's XML (Live's defaults for an arrangement clip).
    fn launchVals(w: *W) ExportError![13]Val {
        const l = w.sess orelse S.Launch{};
        const f = l.follow;
        return .{
            .{ "LAUNCH_MODE", try w.str("{d}", .{@intFromEnum(l.mode)}) },
            .{ "LAUNCH_QUANT", try w.str("{d}", .{liveLaunchQuant(l.quant)}) },
            .{ "LEGATO", boolean(l.legato) },
            .{ "FOLLOW_TIME", try w.num(@as(f64, @floatFromInt(f.time)) / tpq) },
            .{ "FOLLOW_LINKED", boolean(f.linked) },
            .{ "FOLLOW_COUNT", try w.str("{d}", .{f.count}) },
            .{ "FOLLOW_A", try w.str("{d}", .{@intFromEnum(f.a)}) },
            .{ "FOLLOW_B", try w.str("{d}", .{@intFromEnum(f.b)}) },
            .{ "CHANCE_A", try w.str("{d}", .{f.chance_a}) },
            .{ "CHANCE_B", try w.str("{d}", .{100 - @as(u32, @min(f.chance_a, 100))}) },
            .{ "JUMP_A", try w.str("{d}", .{@as(u32, f.jump_a) + 1}) },
            .{ "JUMP_B", try w.str("{d}", .{@as(u32, f.jump_b) + 1}) },
            .{ "FOLLOW_ON", boolean(f.on) },
        };
    }

    /// Things a track has that the set cannot carry (reported, once per kind and track).
    fn lossy(w: *W, t: *const P.Track) !void {
        const c = &w.report.counts;
        const left = t.auto_lanes.items.len -| w.lanes_done;
        if (left > 0) {
            c.automation_lanes += left;
            try w.line("\"{s}\": {d} automation lanes not exported", .{ t.name.slice(), left });
        }
        if (t.modulators.items.len > 0) {
            c.modulators += t.modulators.items.len;
            try w.line("\"{s}\": {d} modulators not exported", .{ t.name.slice(), t.modulators.items.len });
        }
        var timeline_lanes: usize = 0;
        for (t.lanes.items) |l| if (l.host == P.none) {
            timeline_lanes += 1;
        };
        if (timeline_lanes > 0) {
            c.shaper_lanes += timeline_lanes;
            try w.line("\"{s}\": {d} shaper lanes not exported", .{ t.name.slice(), timeline_lanes });
        }
    }

    /// Arrangement clips (main playlist) and take lanes (the other playlists).
    fn trackClips(w: *W, t: *const P.Track, take: *usize) ExportError![2][]const u8 {
        var main: std.ArrayList(u8) = .empty;
        var n_main: usize = 0;
        try w.clipsOn(t, P.none, &main, &n_main, take);
        var lanes: std.ArrayList(u8) = .empty;
        for (t.playlists.items, 0..) |pl, k| {
            var lc: std.ArrayList(u8) = .empty;
            var n: usize = 0;
            try w.clipsOn(t, pl.id, &lc, &n, take);
            if (k > 0) try lanes.append(w.ar, '\n');
            try lanes.appendSlice(w.ar, try w.inst(tmpl.take_lane, &.{
                .{ "ID", try w.str("{d}", .{k}) },
                .{ "NAME", pl.name.slice() },
            }, &.{.{ "CLIPS", lc.items }}));
            w.report.counts.take_lanes += 1;
        }
        return .{ main.items, lanes.items };
    }

    fn clipsOn(w: *W, t: *const P.Track, lane: core.Id, out: *std.ArrayList(u8), n: *usize, take: *usize) !void {
        // Live keeps a lane's clips in time order
        const Item = struct { start: core.Tick, audio: ?usize, midi: ?usize };
        var items: std.ArrayList(Item) = .empty;
        if (t.kind == .audio) {
            for (t.clips.items, 0..) |cl, i| if (cl.lane == lane) try items.append(w.ar, .{ .start = cl.start, .audio = i, .midi = null });
        } else {
            for (t.midi_clips.items, 0..) |cl, i| if (cl.lane == lane) try items.append(w.ar, .{ .start = cl.start, .audio = null, .midi = i });
        }
        // a track of the other kind keeps no clips of the wrong kind in Live
        const wrong = if (t.kind == .audio) countLane(P.MidiClip, t.midi_clips.items, lane) else countLane(P.Clip, t.clips.items, lane);
        if (wrong > 0) {
            w.report.counts.clips_dropped += wrong;
            try w.line("\"{s}\": {d} {s} clips on a {s} track not exported", .{ t.name.slice(), wrong, if (t.kind == .audio) "MIDI" else "audio", if (t.kind == .audio) "audio" else "MIDI" });
        }
        std.mem.sort(Item, items.items, {}, struct {
            fn lt(_: void, a: Item, b: Item) bool {
                return a.start < b.start;
            }
        }.lt);
        for (items.items) |it| {
            const xml = if (it.audio) |i| try w.audioClip(t, &t.clips.items[i], n.*, take.*) else try w.midiClip(t, &t.midi_clips.items[it.midi.?], n.*, take.*);
            if (xml.len == 0) continue;
            if (out.items.len > 0) try out.append(w.ar, '\n');
            try out.appendSlice(w.ar, xml);
            n.* += 1;
            take.* += 1;
        }
    }

    fn countLane(comptime C: type, cs: []const C, lane: core.Id) usize {
        var k: usize = 0;
        for (cs) |c| if (c.lane == lane) {
            k += 1;
        };
        return k;
    }

    fn clipColor(t: *const P.Track, color: u32) u32 {
        return if (color == 0) t.color else color;
    }

    fn audioClip(w: *W, t: *const P.Track, cl: *const P.Clip, id: usize, take: usize) ExportError![]const u8 {
        const p = w.p;
        const c = &w.report.counts;
        const m = p.findMedia(cl.media) orelse return "";
        const mi: usize = @intCast(cl.media - 1);
        const ref: MediaRef = if (mi < w.in.media.len) w.in.media[mi] else .{ .abs = m.path.slice(), .rel = m.path.slice() };
        if (!ref.exists) c.media_missing += 1;
        const rate = if (m.sample_rate > 0) m.sample_rate else 48_000;
        const k = std.math.clamp(p.tempo_bpm, 20, 999) / 60.0; // beats per second
        const start_b = @as(f64, @floatFromInt(cl.start)) / tpq;
        const len_b = @as(f64, @floatFromInt(cl.length)) / tpq;
        const key = P.contentKey(cl.link, cl.id);
        if (cl.link != P.none) c.linked_clips += 1;
        if (cl.fade_in != 0 or cl.fade_out != 0) c.clips_with_fades += 1;
        for (t.gain_points.items) |g| if (g.clip == key) {
            c.clips_with_gain_envelopes += 1;
            break;
        };

        const mk = P.clipMarkers(w.ar, t, key) catch return error.OutOfMemory;
        const warped = cl.warp.on and mk.len >= 2;
        var loop_start: f64 = undefined;
        var loop_end: f64 = undefined;
        var markers: std.ArrayList(u8) = .empty;
        if (warped) {
            // content beats: the clip starts at the beat its offset frame sits on
            loop_start = P.warpTickAt(mk, @floatFromInt(cl.offset)) / tpq;
            loop_end = loop_start + len_b;
            for (mk, 0..) |mm, i| {
                if (i > 0) try markers.append(w.ar, '\n');
                try markers.print(w.ar, "<WarpMarker Id=\"{d}\" SecTime=\"{s}\" BeatTime=\"{s}\" />", .{ i, try w.num(@as(f64, @floatFromInt(mm.frame)) / rate), try w.num(@as(f64, @floatFromInt(mm.tick)) / tpq) });
            }
            c.warped_clips += 1;
            c.warp_markers += mk.len;
        } else {
            // unwarped: content positions are seconds in the sample
            loop_start = @as(f64, @floatFromInt(cl.offset)) / rate;
            loop_end = loop_start + len_b / k;
            const dur = @as(f64, @floatFromInt(m.frames)) / rate;
            try markers.print(w.ar, "<WarpMarker Id=\"0\" SecTime=\"0\" BeatTime=\"0\" />\n<WarpMarker Id=\"1\" SecTime=\"{s}\" BeatTime=\"{s}\" />", .{ try w.num(dur), try w.num(dur * k) });
        }
        c.audio_clips += 1;
        const sl = w.sess;
        const lv = try w.launchVals();
        return w.inst(tmpl.audio_clip, &(lv ++ [_]Val{
            .{ "ID", try w.str("{d}", .{id}) },
            .{ "TIME", if (sl != null) "0" else try w.num(start_b) },
            .{ "START", try w.num(if (sl != null) (if (warped) loop_start else 0) else start_b) },
            .{ "END", try w.num(if (sl != null) (if (warped) loop_end else len_b) else start_b + len_b) },
            .{ "LOOP_START", try w.num(loop_start) },
            .{ "LOOP_END", try w.num(loop_end) },
            .{ "START_REL", "0" },
            .{ "LOOP_ON", if (sl) |l| boolean(l.loop) else "false" },
            .{ "OUT_MARKER", try w.num(loop_end) },
            .{ "NAME", cl.name.slice() },
            .{ "COLOR", try w.str("{d}", .{colorIndex(clipColor(t, cl.color))}) },
            .{ "DISABLED", "false" },
            .{ "WARPED", boolean(warped) },
            .{ "TAKE_ID", try w.str("{d}", .{take}) },
            .{ "TS_NUM", try w.str("{d}", .{@max(p.beats_per_bar, 1)}) },
            .{ "TS_DEN", "4" },
            .{ "REL_TYPE", if (ref.rel.len > 0) "1" else "0" },
            .{ "REL_PATH", ref.rel },
            .{ "ABS_PATH", ref.abs },
            .{ "FILE_SIZE", try w.str("{d}", .{ref.size}) },
            .{ "MOD_DATE", try w.str("{d}", .{ref.mtime}) },
            .{ "FRAMES", try w.str("{d}", .{m.frames}) },
            .{ "RATE", try w.num(rate) },
            .{ "WARP_MODE", try w.str("{d}", .{liveWarpMode(cl.warp.mode)}) },
            .{ "TRANSIENT_RES", try w.str("{d}", .{@intFromEnum(cl.warp.preserve)}) },
            .{ "TRANSIENT_LOOP", try w.str("{d}", .{@intFromEnum(cl.warp.transient_loop)}) },
            .{ "TRANSIENT_ENV", try w.num(cl.warp.transient_env) },
            .{ "FADE_IN", "0" },
            .{ "FADE_OUT", "0" },
            .{ "PITCH_COARSE", try w.str("{d}", .{if (warped) cl.warp.transpose else 0}) },
            .{ "PITCH_FINE", try w.num(if (warped) cl.warp.detune else 0) },
            .{ "GAIN", try w.num(std.math.pow(f64, 10, @as(f64, cl.gain_db) / 20)) },
        }), &.{.{ "WARP_MARKERS", markers.items }});
    }

    fn midiClip(w: *W, t: *const P.Track, cl: *const P.MidiClip, id: usize, take: usize) ExportError![]const u8 {
        const c = &w.report.counts;
        const start_b = @as(f64, @floatFromInt(cl.start)) / tpq;
        const len_b = @as(f64, @floatFromInt(cl.length)) / tpq;
        const loop_start = @as(f64, @floatFromInt(cl.offset)) / tpq;
        const key = P.contentKey(cl.link, cl.id);
        if (cl.link != P.none) c.linked_clips += 1;

        // Live groups notes by key (KeyTrack per pitch, in order of first appearance)
        var keys: std.ArrayList(u8) = .empty;
        for (t.notes.items) |n| if (n.clip == key and std.mem.indexOfScalar(u8, keys.items, n.key) == null) try keys.append(w.ar, n.key);
        std.mem.sort(u8, keys.items, {}, std.sort.asc(u8));
        var kt: std.ArrayList(u8) = .empty;
        var note_id: usize = 1;
        for (keys.items, 0..) |key_no, ki| {
            if (ki > 0) try kt.append(w.ar, '\n');
            try kt.print(w.ar, "<KeyTrack Id=\"{d}\">\n\t<Notes>", .{ki});
            // notes of this key, in time order
            var ns: std.ArrayList(P.Note) = .empty;
            for (t.notes.items) |n| if (n.clip == key and n.key == key_no) try ns.append(w.ar, n);
            std.mem.sort(P.Note, ns.items, {}, struct {
                fn lt(_: void, a: P.Note, b: P.Note) bool {
                    return a.tick < b.tick;
                }
            }.lt);
            for (ns.items) |n| {
                const vel = std.math.clamp(@round(n.velocity * 127), 1, 127);
                try kt.print(w.ar, "\n\t\t<MidiNoteEvent Time=\"{s}\" Duration=\"{s}\" Velocity=\"{s}\" OffVelocity=\"64\" NoteId=\"{d}\"{s} />", .{
                    try w.num(@as(f64, @floatFromInt(n.tick)) / tpq),
                    try w.num(@as(f64, @floatFromInt(n.length)) / tpq),
                    try w.num(vel),
                    note_id,
                    if (n.mute) " IsEnabled=\"false\"" else "",
                });
                note_id += 1;
                c.notes += 1;
            }
            try kt.print(w.ar, "\n\t</Notes>\n\t<MidiKey Value=\"{d}\" />\n</KeyTrack>", .{key_no});
        }
        c.midi_clips += 1;
        const sl = w.sess;
        const lv = try w.launchVals();
        return w.inst(tmpl.midi_clip, &(lv ++ [_]Val{
            .{ "ID", try w.str("{d}", .{id}) },
            .{ "TIME", if (sl != null) "0" else try w.num(start_b) },
            .{ "START", try w.num(if (sl != null) loop_start else start_b) },
            .{ "END", try w.num(if (sl != null) loop_start + len_b else start_b + len_b) },
            .{ "LOOP_START", try w.num(loop_start) },
            .{ "LOOP_END", try w.num(loop_start + len_b) },
            .{ "START_REL", "0" },
            .{ "LOOP_ON", if (sl) |l| boolean(l.loop) else "false" },
            .{ "OUT_MARKER", try w.num(loop_start + len_b) },
            .{ "NAME", cl.name.slice() },
            .{ "COLOR", try w.str("{d}", .{colorIndex(clipColor(t, cl.color))}) },
            .{ "DISABLED", boolean(cl.mute) },
            .{ "WARPED", "true" },
            .{ "TAKE_ID", try w.str("{d}", .{take}) },
            .{ "TS_NUM", try w.str("{d}", .{@max(w.p.beats_per_bar, 1)}) },
            .{ "TS_DEN", "4" },
            .{ "NEXT_NOTE_ID", try w.str("{d}", .{note_id}) },
        }), &.{.{ "KEY_TRACKS", kt.items }});
    }

    // ---- devices

    fn devices(w: *W, t: *const P.Track) ExportError![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var id: usize = 0;
        // A MIDI track without an instrument: Live (and our import) treat the first device that is
        // not a MIDI effect as the instrument, so an effect plug-in there would become one. A
        // neutral Utility in front keeps the chain meaning what it means here.
        // D100: Live MIDI effects kept from an imported set sit after our instrument slot; Live
        // runs them in front of the instrument, so they are written first
        const midi_fx = struct {
            fn f(d: *const P.Device) bool {
                return d.kind == .plugin and d.plugin.format == .live and !d.instrument and als.isMidiEffectTag(d.plugin.uid.slice());
            }
        }.f;
        if (t.kind == .midi) for (t.devices.items) |*d| if (midi_fx(d)) {
            const xml = try w.device(t, d, id);
            if (xml.len == 0) continue;
            if (out.items.len > 0) try out.append(w.ar, '\n');
            try out.appendSlice(w.ar, xml);
            id += 1;
        };
        if (t.kind == .midi and t.role == .normal and t.devices.items.len > 0) {
            var has_inst = false;
            var others = false;
            for (t.devices.items) |*d| {
                has_inst = has_inst or d.instrument;
                others = others or !midi_fx(d);
            }
            if (!has_inst and others) {
                if (out.items.len > 0) try out.append(w.ar, '\n');
                try out.appendSlice(w.ar, try w.placeholder(try w.str("{d}", .{id}), "3DAW: no instrument"));
                id += 1;
            }
        }
        for (t.devices.items) |*d| {
            if (t.kind == .midi and midi_fx(d)) continue;
            const xml = try w.device(t, d, id);
            if (xml.len == 0) continue;
            if (out.items.len > 0) try out.append(w.ar, '\n');
            try out.appendSlice(w.ar, xml);
            id += 1;
        }
        // shaper modules hosted by a shaper device are part of it (one placeholder)
        return out.items;
    }

    fn device(w: *W, t: *const P.Track, d: *const P.Device, id: usize) ExportError![]const u8 {
        const c = &w.report.counts;
        const ids = try w.str("{d}", .{id});
        const on = boolean(!d.bypass);
        switch (d.kind) {
            .plugin => return w.plugin(t, d, ids),
            .eq => {
                c.eq_devices += 1;
                return w.eq8(t, d, ids);
            },
            .compressor, .limiter, .saturator, .delay, .reverb, .multiband => {
                c.stand_ins += 1;
                const ps = try w.standIn(d);
                var vals: std.ArrayList(Val) = .empty;
                try vals.appendSlice(w.ar, &.{ .{ "ID", ids }, .{ "ON", on }, .{ "USER_NAME", "" } });
                try vals.appendSlice(w.ar, ps);
                const src = switch (d.kind) {
                    .compressor => tmpl.compressor,
                    .limiter => tmpl.limiter,
                    .saturator => tmpl.saturator,
                    .delay => tmpl.delay,
                    .reverb => tmpl.reverb,
                    else => tmpl.multiband,
                };
                try w.deviceEnvelopes(t, d, src);
                return w.inst(src, vals.items, &.{});
            },
            .shaper, .tune, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen => {
                const name = switch (d.kind) {
                    .shaper => "3DAW Shaper (not exported)",
                    .tune => "3DAW Tune (not exported)",
                    .sampler => "3DAW Sampler (not exported)",
                    .drums => "3DAW Drum Rack (not exported)",
                    .specimen => "3DAW Specimen (not exported)",
                    else => "3DAW Meter (not exported)", // D79 analysis devices: pass-through
                };
                try w.line("\"{s}\": {s} written as a neutral Utility", .{ t.name.slice(), name[0 .. name.len - 15] });
                return w.placeholder(ids, name);
            },
        }
    }

    /// A neutral Utility (unity gain, no width/phase/mute change) holding a device's place.
    fn placeholder(w: *W, ids: []const u8, name: []const u8) ExportError![]const u8 {
        w.report.counts.placeholders += 1;
        return w.inst(tmpl.utility, &.{
            .{ "ID", ids },                    .{ "ON", "true" },              .{ "USER_NAME", name },
            .{ "P.PhaseInvertL", "false" },    .{ "P.PhaseInvertR", "false" }, .{ "P.ChannelMode", "1" },
            .{ "P.StereoWidth", "1" },         .{ "P.MidSideBalance", "1" },   .{ "P.Mono", "false" },
            .{ "P.BassMono", "false" },        .{ "P.Balance", "0" },          .{ "P.Gain", "1" },
            .{ "P.LegacyGain", "0" },          .{ "P.Mute", "false" },         .{ "P.DcFilter", "false" },
            .{ "P.BassMonoFrequency", "120" },
        }, &.{});
    }

    fn eq8(w: *W, t: *const P.Track, d: *const P.Device, ids: []const u8) ExportError![]const u8 {
        var vals: std.ArrayList(Val) = .empty;
        try vals.appendSlice(w.ar, &.{ .{ "ID", ids }, .{ "ON", boolean(!d.bypass) }, .{ "USER_NAME", "" }, .{ "P.Scale", "1" } });
        try vals.append(w.ar, .{ "P.GlobalGain", try w.num(std.math.clamp(d.eq_cfg.out_gain_db, -12, 12)) });
        var lost_bands: usize = 0;
        var lost_kinds: usize = 0;
        var lost_extra: usize = 0;
        for (d.eq, 0..) |b, i| {
            if (i >= 8) {
                if (b.on) lost_bands += 1;
                continue;
            }
            const mode: u8 = switch (b.kind) {
                .low_cut => if (b.slope_db >= 30) 0 else 1,
                .low_shelf => 2,
                .bell => 3,
                .notch => 4,
                .high_shelf => 5,
                .high_cut => if (b.slope_db >= 30) 7 else 6,
                .band_pass, .tilt_shelf, .flat_tilt => blk: {
                    if (b.on) lost_kinds += 1;
                    break :blk 3;
                },
            };
            if (b.on and (b.place != .stereo or b.dyn or b.bypass)) lost_extra += 1;
            const pre = try w.str("P.Bands.{d}.ParameterA.", .{i});
            try vals.appendSlice(w.ar, &.{
                .{ try w.str("{s}IsOn", .{pre}), boolean(b.on and !b.bypass) },
                .{ try w.str("{s}Mode", .{pre}), try w.str("{d}", .{mode}) },
                .{ try w.str("{s}Freq", .{pre}), try w.num(std.math.clamp(b.freq_hz, 10, 22050)) },
                .{ try w.str("{s}Gain", .{pre}), try w.num(std.math.clamp(b.gain_db, -15, 15)) },
                .{ try w.str("{s}Q", .{pre}), try w.num(std.math.clamp(b.q, 0.1, 18)) },
            });
        }
        if (lost_bands > 0) try w.line("\"{s}\": EQ bands 9–24 ({d} in use) not exported (EQ Eight has 8)", .{ t.name.slice(), lost_bands });
        if (lost_kinds > 0) try w.line("\"{s}\": {d} EQ bands (band-pass / tilt) written as bells", .{ t.name.slice(), lost_kinds });
        if (lost_extra > 0) try w.line("\"{s}\": {d} EQ bands lose their L/R/M/S placement, dynamics or band bypass", .{ t.name.slice(), lost_extra });
        try w.deviceEnvelopes(t, d, tmpl.eq8);
        return w.inst(tmpl.eq8, vals.items, &.{});
    }

    /// Main parameters of a native FX device in the matching Live device's units.
    fn standIn(w: *W, d: *const P.Device) ![]const Val {
        const f = d.fx;
        var v: std.ArrayList(Val) = .empty;
        switch (d.kind) {
            .compressor => try v.appendSlice(w.ar, &.{
                .{ "P.Threshold", try w.num(std.math.clamp(std.math.pow(f64, 10, @as(f64, f[0]) / 20), live_vol_min, live_vol_max)) },
                .{ "P.Ratio", try w.num(@max(f[1], 1)) },
                .{ "P.Knee", try w.num(std.math.clamp(f[2], 0, 18)) },
                .{ "P.Attack", try w.num(std.math.clamp(f[3], 0.01, 1000)) },
                .{ "P.Release", try w.num(std.math.clamp(f[4], 1, 3000)) },
                .{ "P.Model", if (f[5] >= 0.5) "1" else "0" },
                .{ "P.Gain", try w.num(std.math.clamp(f[7], -36, 36)) },
                .{ "P.DryWet", try w.num(std.math.clamp(f[8], 0, 1)) },
                .{ "P.AutoReleaseControlOnOff", "false" },
                .{ "P.GainCompensation", "false" },
                .{ "P.LookAhead", if (f[6] >= 5) "2" else if (f[6] > 0) "1" else "0" },
            }),
            .limiter => try v.appendSlice(w.ar, &.{
                .{ "P.Gain", try w.num(std.math.clamp(f[0], -24, 24)) },
                .{ "P.Ceiling", try w.num(std.math.clamp(f[1], -24, 0)) },
                .{ "P.Release", try w.num(std.math.clamp(f[2], 0.01, 3000)) },
                .{ "P.AutoRelease", "false" },
                .{ "P.Lookahead", if (f[3] >= 4.5) "2" else if (f[3] >= 2.25) "1" else "0" },
                .{ "P.Maximize", "false" },
            }),
            .saturator => try v.appendSlice(w.ar, &.{
                .{ "P.PreDrive", try w.num(std.math.clamp(f[0], -36, 36)) },
                // Soft → Soft Sine, Hard → Digital Clip, Tube → Analog Clip, Fold → Sinoid Fold
                .{ "P.Type", switch (@as(u32, @intFromFloat(std.math.clamp(@round(f[1]), 0, 3)))) {
                    0 => "1",
                    1 => "5",
                    2 => "0",
                    else => "4",
                } },
                .{ "P.PostDrive", try w.num(std.math.clamp(f[2], -36, 0)) },
                .{ "P.DryWet", try w.num(std.math.clamp(f[3], 0, 1)) },
                .{ "P.ColorOn", "false" },
            }),
            .delay => {
                const hp = std.math.clamp(@as(f64, f[5]), 20, 2000);
                const lp = std.math.clamp(@as(f64, f[6]), 500, 20000);
                const center = std.math.sqrt(hp * @max(lp, hp));
                const bw = std.math.clamp(std.math.log2(@max(lp, hp) / hp), 0.5, 9);
                const sync = f[0] >= 0.5;
                const sixteenths = syncedSixteenth(@intFromFloat(std.math.clamp(@round(f[1]), 0, 20)), w.p.beats_per_bar);
                try v.appendSlice(w.ar, &.{
                    .{ "P.DelayLine_SyncL", boolean(sync) },
                    .{ "P.DelayLine_SyncR", boolean(sync) },
                    .{ "P.DelayLine_Link", "true" },
                    .{ "P.DelayLine_TimeL", try w.num(std.math.clamp(f[2] / 1000, 0.001, 5)) },
                    .{ "P.DelayLine_TimeR", try w.num(std.math.clamp(f[2] / 1000, 0.001, 5)) },
                    .{ "P.DelayLine_SyncedSixteenthL", try w.str("{d}", .{sixteenths}) },
                    .{ "P.DelayLine_SyncedSixteenthR", try w.str("{d}", .{sixteenths}) },
                    .{ "P.DelayLine_OffsetL", "0" },
                    .{ "P.DelayLine_OffsetR", "0" },
                    .{ "P.DelayLine_PingPong", boolean(f[4] >= 0.5) },
                    .{ "P.Feedback", try w.num(std.math.clamp(f[3], 0, 0.95)) },
                    .{ "P.Freeze", "false" },
                    .{ "P.Filter_On", "true" },
                    .{ "P.Filter_Frequency", try w.num(std.math.clamp(center, 50, 18000)) },
                    .{ "P.Filter_Bandwidth", try w.num(bw) },
                    .{ "P.Modulation_AmountTime", "0" },
                    .{ "P.Modulation_AmountFilter", "0" },
                    .{ "P.DryWet", try w.num(std.math.clamp(f[7], 0, 1)) },
                });
            },
            .reverb => try v.appendSlice(w.ar, &.{
                .{ "P.DecayTime", try w.num(std.math.clamp(f[0] * 1000, 200, 60000)) },
                .{ "P.PreDelay", try w.num(std.math.clamp(f[3], 0.5, 250)) },
                .{ "P.FreezeOn", "false" },
                .{ "P.MixDirect", try w.num(std.math.clamp(f[15], 0, 1)) },
                .{ "P.StereoSeparation", try w.num(std.math.clamp(f[10] * 100, 0, 120)) },
            }),
            .multiband => try v.appendSlice(w.ar, &.{}),
            else => {},
        }
        return v.items;
    }

    fn plugin(w: *W, t: *const P.Track, d: *const P.Device, ids: []const u8) ExportError![]const u8 {
        const c = &w.report.counts;
        const r = &d.plugin;
        const name = r.name.slice();
        const inst_dev = d.instrument;
        var state: ?[]const u8 = null;
        if (r.state_path.len > 0) if (w.in.state) |f| {
            state = f(w.in.ctx, r.state_path.slice());
            if (state == null) {
                c.plugin_state_errors += 1;
                try w.line("\"{s}\": state of {s} not found ({s}); written with its defaults", .{ t.name.slice(), name, r.state_path.slice() });
            }
        };
        switch (r.format) {
            .vst3 => {
                const f = vst3Fields(r.uid.slice()) orelse {
                    try w.line("\"{s}\": VST3 {s} has no class id; written as a Utility", .{ t.name.slice(), name });
                    return w.placeholder(ids, try w.str("VST3: {s}", .{name}));
                };
                var comp: []const u8 = "";
                var ctrl: []const u8 = "";
                if (state) |s| {
                    if (plug.splitVst3State(w.ar, s)) |st| {
                        comp = st.comp;
                        ctrl = st.ctrl;
                        c.plugin_states += 1;
                    } else |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            c.plugin_state_errors += 1;
                            try w.line("\"{s}\": {s}'s saved state is not a JUCE VST3 state; written with its defaults", .{ t.name.slice(), name });
                        },
                    }
                }
                c.plugins += 1;
                return w.inst(tmpl.vst3, &.{
                    .{ "ID", ids },
                    .{ "ON", boolean(!d.bypass) },
                    .{ "USER_NAME", "" },
                    .{ "AUDIO_INS", if (inst_dev) "0" else "1" },
                    .{ "DEVICE_TYPE", if (inst_dev) "1" else "2" },
                    .{ "PLUGIN_NAME", name },
                    .{ "UID0", try w.str("{d}", .{@as(i32, @bitCast(f[0]))}) },
                    .{ "UID1", try w.str("{d}", .{@as(i32, @bitCast(f[1]))}) },
                    .{ "UID2", try w.str("{d}", .{@as(i32, @bitCast(f[2]))}) },
                    .{ "UID3", try w.str("{d}", .{@as(i32, @bitCast(f[3]))}) },
                }, &.{
                    .{ "PROCESSOR_STATE", try hexLines(w.ar, comp) },
                    .{ "CONTROLLER_STATE", try hexLines(w.ar, ctrl) },
                });
            },
            .au => {
                const codes = auCodes(r.uid.slice()) orelse {
                    try w.line("\"{s}\": AU {s} has no component id; written as a Utility", .{ t.name.slice(), name });
                    return w.placeholder(ids, try w.str("AU: {s}", .{name}));
                };
                if (state != null) c.plugin_states += 1;
                c.plugins += 1;
                const instrument = inst_dev or codes[0] == 0x61756d75 or codes[0] == 0x61756d66;
                return w.inst(tmpl.au, &.{
                    .{ "ID", ids },
                    .{ "ON", boolean(!d.bypass) },
                    .{ "USER_NAME", "" },
                    .{ "AUDIO_INS", if (instrument) "0" else "1" },
                    .{ "PLUGIN_NAME", name },
                    .{ "AU_TYPE", try w.str("{d}", .{@as(i32, @bitCast(codes[0]))}) },
                    .{ "AU_SUBTYPE", try w.str("{d}", .{@as(i32, @bitCast(codes[1]))}) },
                    .{ "AU_MANUFACTURER", try w.str("{d}", .{@as(i32, @bitCast(codes[2]))}) },
                    .{ "AU_MANUFACTURER_NAME", "" },
                }, &.{.{ "BUFFER", try hexLines(w.ar, state orelse "") }});
            },
            .clap => {
                try w.line("\"{s}\": CLAP {s} written as a Utility (Live hosts VST3 and AU)", .{ t.name.slice(), name });
                return w.placeholder(ids, try w.str("CLAP: {s} (not exported)", .{name}));
            },
            .live => {
                // D100: a Live device kept from an imported set: its own XML, its automation
                // target ids moved into a fresh range so they stay unique in this set
                const xml = state orelse {
                    try w.line("\"{s}\": Live device {s} has no saved XML; written as a Utility", .{ t.name.slice(), name });
                    return w.placeholder(ids, try w.str("Live: {s}", .{name}));
                };
                const t_ = try liveTemplate(w.ar, xml);
                c.live_devices += 1;
                const filled = try w.inst(t_, &.{.{ "ID", ids }}, &.{});
                // D100: the device's own envelopes (kept at import) go to the track, their
                // targets renumbered together with the device's
                const mark = std.mem.indexOf(u8, filled, als.live_envelopes_mark) orelse return filled;
                try w.keptEnvelopes(filled[mark + als.live_envelopes_mark.len ..]);
                return std.mem.trimEnd(u8, filled[0..mark], " \t\r\n");
            },
        }
    }

    // ---- D100 automation envelopes

    /// One exported breakpoint: time in beats, value in the Live parameter's units.
    const Ev = struct { beats: f64, v: f64 };

    /// A lane's points in time order (`t.auto_points` of that lane).
    fn lanePoints(w: *W, t: *const P.Track, lane: core.Id) ![]P.AutoPoint {
        var out: std.ArrayList(P.AutoPoint) = .empty;
        for (t.auto_points.items) |pt| if (pt.lane == lane) try out.append(w.ar, pt);
        std.mem.sort(P.AutoPoint, out.items, {}, struct {
            fn lt(_: void, a: P.AutoPoint, b: P.AutoPoint) bool {
                return a.tick < b.tick;
            }
        }.lt);
        return out.items;
    }

    /// A lane → Live breakpoints (`conv` = normalised value → the Live parameter's value).
    /// Live's envelopes are straight lines between breakpoints, so a 3DAW segment that is not
    /// one is written as what it plays: a hold or the four stairs of a step as steps (two
    /// breakpoints at one time), a curve or S-curve as 16 straight pieces.
    fn laneEvents(w: *W, pts: []const P.AutoPoint, ctx: anytype, comptime conv: fn (@TypeOf(ctx), f32) f64) ![]Ev {
        var out: std.ArrayList(Ev) = .empty;
        for (pts, 0..) |pt, i| {
            const beats = @as(f64, @floatFromInt(pt.tick)) / tpq;
            if (i > 0) {
                const a = pts[i - 1];
                const t0 = @as(f64, @floatFromInt(a.tick)) / tpq;
                const span = beats - t0;
                switch (pt.shape) {
                    .hold => try out.append(w.ar, .{ .beats = beats, .v = conv(ctx, a.value) }),
                    .step => for (1..4) |k| {
                        const u = @as(f64, @floatFromInt(k)) / 4;
                        const v0 = core.project.auto_takes.segment(a.value, pt.value, @floatCast(u - 1e-6), pt.bend, .step);
                        const v1 = core.project.auto_takes.segment(a.value, pt.value, @floatCast(u), pt.bend, .step);
                        try out.append(w.ar, .{ .beats = t0 + span * u, .v = conv(ctx, v0) });
                        try out.append(w.ar, .{ .beats = t0 + span * u, .v = conv(ctx, v1) });
                    },
                    .curve, .s_curve => if (pt.shape == .s_curve or @abs(pt.bend) > 1e-6) for (1..16) |k| {
                        const u: f32 = @as(f32, @floatFromInt(k)) / 16;
                        try out.append(w.ar, .{ .beats = t0 + span * u, .v = conv(ctx, core.project.auto_takes.segment(a.value, pt.value, u, pt.bend, pt.shape)) });
                    },
                }
            }
            try out.append(w.ar, .{ .beats = beats, .v = conv(ctx, pt.value) });
        }
        return out.items;
    }

    /// One `AutomationEnvelope` on target `id` into the track's envelope block. The first
    /// breakpoint's value is also Live's default event (the value before it).
    fn envelope(w: *W, id: u64, evs: []const Ev, ev: plug.builtin.Event) !void {
        if (evs.len == 0) return;
        const tag = if (ev == .boolean) "BoolEvent" else "FloatEvent";
        const o = &w.envs;
        if (o.items.len > 0) try o.append(w.ar, '\n');
        try o.print(w.ar, "<AutomationEnvelope Id=\"{d}\">\n\t<EnvelopeTarget>\n\t\t<PointeeId Value=\"{d}\" />\n\t</EnvelopeTarget>\n\t<Automation>\n\t\t<Events>\n", .{ w.n_envs, id });
        try w.event(tag, 0, .{ .beats = -63072000, .v = evs[0].v });
        for (evs, 1..) |e, k| try w.event(tag, k, e);
        try o.appendSlice(w.ar, "\t\t</Events>\n\t\t<AutomationTransformViewState>\n\t\t\t<IsTransformPending Value=\"false\" />\n\t\t\t<TimeAndValueTransforms />\n\t\t</AutomationTransformViewState>\n\t</Automation>\n</AutomationEnvelope>");
        w.n_envs += 1;
    }

    fn event(w: *W, tag: []const u8, k: usize, e: Ev) !void {
        const v = if (std.mem.eql(u8, tag, "BoolEvent")) boolean(e.v >= 0.5) else try w.num(e.v);
        try w.envs.print(w.ar, "\t\t\t<{s} Id=\"{d}\" Time=\"{s}\" Value=\"{s}\" />\n", .{ tag, k, try w.num(e.beats), v });
    }

    /// Track gain / pan lanes → Live's Volume / Pan envelopes (`vol`, `pan`: the template's
    /// target ids, `off`: the shift `inst` gives them).
    fn mixerEnvelopes(w: *W, t: *const P.Track, vol: ?u64, pan: ?u64, off: i64) !void {
        const conv = struct {
            fn gain(_: void, v: f32) f64 {
                if (v <= 0) return live_vol_min;
                return std.math.clamp(std.math.pow(f64, 10, (-60 + 66 * @as(f64, v)) / 20), live_vol_min, live_vol_max);
            }
            fn panv(_: void, v: f32) f64 {
                return std.math.clamp(-1 + 2 * @as(f64, v), -1, 1);
            }
        };
        for (t.auto_lanes.items) |l| {
            if (l.addr.owner != t.id or !l.on) continue;
            const is_gain = l.addr.param == P.params.track_gain;
            if (!is_gain and l.addr.param != P.params.track_pan) continue;
            const base = (if (is_gain) vol else pan) orelse continue;
            const pts = try w.lanePoints(t, l.id);
            const evs = if (is_gain) try w.laneEvents(pts, {}, conv.gain) else try w.laneEvents(pts, {}, conv.panv);
            if (evs.len == 0) continue;
            try w.envelope(@intCast(@as(i64, @intCast(base)) + off), evs, .float);
            w.lanes_done += 1;
        }
    }

    /// Lanes on device `d`'s parameters → envelopes on the Live device it is written as (`src`,
    /// about to be `inst`ed). Parameters Live's device lacks stay in the "not exported" count.
    fn deviceEnvelopes(w: *W, t: *const P.Track, d: *const P.Device, src: []const u8) !void {
        const B = plug.builtin;
        const off = templateOffset(src, w.next_id);
        for (t.auto_lanes.items) |l| {
            if (l.addr.owner != d.id or !l.on) continue;
            const real0 = B.fromNorm(d.kind, l.addr.param, 0) orelse continue;
            const lp = B.liveParam(d.kind, l.addr.param, real0) orelse continue;
            var buf: [3][]const u8 = undefined;
            var path: []const []const u8 = undefined;
            if (lp.band) |band| {
                buf = .{ try w.str("\n\t<Bands.{d}>", .{band}), "\n\t\t<ParameterA>", try w.str("\n\t\t\t<{s}>", .{lp.name}) };
                path = &buf;
            } else {
                buf[0] = try w.str("\n\t<{s}>", .{lp.name});
                path = buf[0..1];
            }
            const base = templateTarget(src, path) orelse continue;
            const Ctx = struct { kind: P.DeviceKind, param: u32 };
            const conv = struct {
                fn f(c: Ctx, v: f32) f64 {
                    const real = B.fromNorm(c.kind, c.param, v) orelse return 0;
                    return (B.liveParam(c.kind, c.param, real) orelse return 0).v;
                }
            }.f;
            const evs = try w.laneEvents(try w.lanePoints(t, l.id), Ctx{ .kind = d.kind, .param = l.addr.param }, conv);
            if (evs.len == 0) continue;
            try w.envelope(@intCast(@as(i64, @intCast(base)) + off), evs, lp.ev);
            w.lanes_done += 1;
        }
    }

    /// A Live placeholder's kept envelopes (already renumbered) → the track's block, each with
    /// the next envelope id.
    fn keptEnvelopes(w: *W, xml: []const u8) !void {
        const open = "<AutomationEnvelope Id=\"";
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, xml, i, open)) |a| {
            const v0 = a + open.len;
            const v1 = std.mem.indexOfScalarPos(u8, xml, v0, '"') orelse break;
            const close = "</AutomationEnvelope>";
            const e = (std.mem.indexOfPos(u8, xml, v1, close) orelse break) + close.len;
            if (w.envs.items.len > 0) try w.envs.append(w.ar, '\n');
            try w.envs.print(w.ar, "{s}{d}{s}", .{ xml[a..v0], w.n_envs, xml[v1..e] });
            w.n_envs += 1;
            i = e;
        }
    }

    fn summarize(w: *W) !void {
        const c = w.report.counts;
        if (c.linked_clips > 0) try w.line("{d} linked clips written as independent clips", .{c.linked_clips});
        if (c.clips_with_fades > 0) try w.line("{d} clip fades not exported", .{c.clips_with_fades});
        if (c.clips_with_gain_envelopes > 0) try w.line("{d} clip gain envelopes not exported", .{c.clips_with_gain_envelopes});
        if (c.media_missing > 0) try w.line("{d} clips point at media files that are not in the project folder", .{c.media_missing});
        if (c.stand_ins > 0) try w.line("{d} native devices written as Live's matching device (main settings mapped)", .{c.stand_ins});
    }
};

/// Delay's `Division` choice → Live's synced-16ths choice index (the buttons 1, 2, 3, 4, 5, 6,
/// 8, 16 sixteenths in Live's manual), nearest in length.
fn syncedSixteenth(div: u32, beats_per_bar: u8) u32 {
    const want = core.project.fx.divisionQuarters(div, beats_per_bar) * 4;
    const opts = [_]f64{ 1, 2, 3, 4, 5, 6, 8, 16 };
    var best: u32 = 0;
    for (opts, 0..) |o, i| if (@abs(o - want) < @abs(opts[best] - want)) {
        best = @intCast(i);
    };
    return best;
}

/// The `clip_palette` index nearest to `rgb` (exact for colours that came from Live).
/// D75: Live's clip launch quantisation (0 = Global, 1 = None, 2 = 8 bars … 14 = 1/32; the
/// triplet steps in between are not used). The set's global value is this minus one.
pub fn liveLaunchQuant(q: S.Quant) u32 {
    return switch (q) {
        .global => 0,
        .none => 1,
        .bars_8 => 2,
        .bars_4 => 3,
        .bars_2 => 4,
        .bar_1 => 5,
        .half => 6,
        .quarter => 8,
        .eighth => 10,
        .sixteenth => 12,
        .thirtysecond => 14,
    };
}

pub fn colorIndex(rgb: u32) u32 {
    var best: u32 = 0;
    var bd: i64 = std.math.maxInt(i64);
    for (als.clip_palette, 0..) |c, i| {
        var d: i64 = 0;
        inline for (.{ 16, 8, 0 }) |sh| {
            const x: i64 = @intCast((c >> sh) & 0xff);
            const y: i64 = @intCast((rgb >> sh) & 0xff);
            d += (x - y) * (x - y);
        }
        if (d < bd) {
            bd = d;
            best = @intCast(i);
        }
    }
    return best;
}

/// core warp mode → Live `WarpMode` (0 beats, 1 tones, 2 texture, 3 re-pitch, 4 complex, 6 complex pro).
fn liveWarpMode(m: P.WarpMode) u8 {
    return switch (m) {
        .beats => 0,
        .tones => 1,
        .texture => 2,
        .repitch => 3,
        .complex => 4,
        .complex_pro => 6,
        // R26's Complex Pro HQ is 3DAW's own: Live's nearest mode is Complex Pro
        .complex_pro_hq => 6,
    };
}

/// VST3 class id (32 hex chars) → the four `Uid/Fields.N` words.
fn vst3Fields(uid: []const u8) ?[4]u32 {
    if (uid.len != 32) return null;
    var f: [4]u32 = undefined;
    for (0..4) |i| f[i] = std.fmt.parseInt(u32, uid[i * 8 .. i * 8 + 8], 16) catch return null;
    return f;
}

/// AU "type:subtype:manufacturer" four-char codes → integers.
fn auCodes(uid: []const u8) ?[3]u32 {
    var it = std.mem.splitScalar(u8, uid, ':');
    var out: [3]u32 = undefined;
    for (0..3) |i| {
        const s = it.next() orelse return null;
        if (s.len != 4) return null;
        out[i] = std.mem.readInt(u32, s[0..4], .big);
    }
    if (it.next() != null) return null;
    return out;
}

/// Bytes as Live writes blobs: upper-case hex, 40 bytes (80 chars) per line.
fn hexLines(a: std.mem.Allocator, b: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, b.len * 2 + b.len / 40 + 1);
    for (b, 0..) |x, i| {
        if (i > 0 and i % 40 == 0) out.appendAssumeCapacity('\n');
        out.appendAssumeCapacity("0123456789ABCDEF"[x >> 4]);
        out.appendAssumeCapacity("0123456789ABCDEF"[x & 15]);
    }
    return out.items;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// In-memory plug-in states for `Inputs.state` in tests: (path, bytes) pairs.
const MemStates = struct {
    items: []const als.KeptState,
    fn get(ctx: ?*anyopaque, path: []const u8) ?[]const u8 {
        const self: *const MemStates = @ptrCast(@alignCast(ctx.?));
        for (self.items) |s| if (std.mem.eql(u8, s.path, path)) return s.bytes;
        return null;
    }
};

/// Render `p` to a set and import that set again (read-only, plug-in states kept in memory).
fn exportImport(gpa: std.mem.Allocator, p: *const core.Project, states: []const als.KeptState) !struct { als.Result, Report } {
    const refs = try gpa.alloc(MediaRef, p.media.items.len);
    defer gpa.free(refs);
    for (p.media.items, refs) |*m, *r| r.* = .{ .abs = m.path.slice(), .rel = m.path.slice() };
    var ms: MemStates = .{ .items = states };
    var res = try render(gpa, p, .{ .media = refs, .ctx = &ms, .state = MemStates.get });
    defer gpa.free(res.xml);
    if (std.c.getenv("TDAW_ALS_DUMP")) |d| if (p.tracks.items.len > 0 and std.mem.eql(u8, p.tracks.items[0].name.slice(), "Bus")) Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = std.mem.span(d), .data = res.xml }) catch {};
    errdefer res.report.deinit();
    const back = try als.importAlsBytes(gpa, testing.io, res.xml, "/nonexistent-3daw-test/Set.als", "/nonexistent-3daw-test/out", .{ .media = .locate_only, .keep_states = true });
    return .{ back, res.report };
}

/// The core model after als → 3daw → als → 3daw equals the first import: tracks, roles,
/// groups, sends, mixer, clips (position, length, offset, gain, warp + markers), MIDI clips and
/// the notes they play, take lanes, EQs and plug-ins (with their state bytes). Ids, links and
/// media file names are not compared.
fn expectSameModel(a: *const core.Project, sa: []const als.KeptState, b: *const core.Project, sb: []const als.KeptState) !void {
    try testing.expectApproxEqAbs(a.tempo_bpm, b.tempo_bpm, 1e-9);
    try testing.expectEqual(a.beats_per_bar, b.beats_per_bar);
    try testing.expectEqual(a.tracks.items.len, b.tracks.items.len);
    for (a.tracks.items, b.tracks.items) |*x, *y| {
        errdefer std.debug.print("track \"{s}\" differs\n", .{x.name.slice()});
        try testing.expectEqualStrings(x.name.slice(), y.name.slice());
        try testing.expectEqual(x.role, y.role);
        try testing.expectEqual(x.kind, y.kind);
        try testing.expectEqual(x.color, y.color);
        try testing.expectApproxEqAbs(x.gain_db, y.gain_db, 0.01);
        try testing.expectApproxEqAbs(x.pan, y.pan, 1e-6);
        try testing.expectEqual(x.mute, y.mute);
        try testing.expectEqual(x.solo, y.solo);
        try testing.expectEqual(a.trackIndex(x.parent), b.trackIndex(y.parent));
        for (x.sends, y.sends) |s, t| {
            try testing.expectEqual(a.trackIndex(s.target), b.trackIndex(t.target));
            if (s.target != P.none) try testing.expectApproxEqAbs(s.gain_db, t.gain_db, 0.01);
        }
        // playlists (take lanes)
        try testing.expectEqual(x.playlists.items.len, y.playlists.items.len);
        for (x.playlists.items, y.playlists.items) |pa, pb| try testing.expectEqualStrings(pa.name.slice(), pb.name.slice());
        if (x.playlists.items.len > 0) try testing.expectEqual(x.show_lanes, y.show_lanes);
        // devices Live can carry back: EQ and plug-ins
        var da: std.ArrayList(*const P.Device) = .empty;
        defer da.deinit(testing.allocator);
        var db: std.ArrayList(*const P.Device) = .empty;
        defer db.deinit(testing.allocator);
        for (x.devices.items) |*d| if (d.kind == .eq or (d.kind == .plugin and d.plugin.format != .clap)) try da.append(testing.allocator, d);
        for (y.devices.items) |*d| if (d.kind == .eq or d.kind == .plugin) try db.append(testing.allocator, d);
        try testing.expectEqual(da.items.len, db.items.len);
        for (da.items, db.items) |d, e| {
            errdefer std.debug.print("device {t} \"{s}\" bypass {} {} inst {} {} state \"{s}\" \"{s}\"\n", .{ d.kind, d.plugin.name.slice(), d.bypass, e.bypass, d.instrument, e.instrument, d.plugin.state_path.slice(), e.plugin.state_path.slice() });
            try testing.expectEqual(d.kind, e.kind);
            try testing.expectEqual(d.bypass, e.bypass);
            if (d.kind == .plugin) {
                try testing.expectEqual(d.plugin.format, e.plugin.format);
                try testing.expectEqualStrings(d.plugin.uid.slice(), e.plugin.uid.slice());
                try testing.expectEqualStrings(d.plugin.name.slice(), e.plugin.name.slice());
                try testing.expectEqual(d.instrument, e.instrument);
                const ba = findState(sa, d.plugin.state_path.slice());
                const bb = findState(sb, e.plugin.state_path.slice());
                try testing.expectEqual(ba != null, bb != null);
                if (ba) |bytes| try testing.expectEqualSlices(u8, bytes, bb.?);
            } else for (d.eq[0..8], e.eq[0..8]) |u, v| {
                try testing.expectEqual(u.on and !u.bypass, v.on);
                if (!u.on) continue;
                try testing.expectEqual(u.kind, v.kind);
                try testing.expectApproxEqRel(u.freq_hz, v.freq_hz, 1e-5);
                try testing.expectApproxEqAbs(u.gain_db, v.gain_db, 1e-4);
                try testing.expectApproxEqRel(u.q, v.q, 1e-5);
            }
        }
        // audio clips, by lane and time
        try testing.expectEqual(x.clips.items.len, y.clips.items.len);
        const ca = try sortedClips(P.Clip, x.clips.items);
        defer testing.allocator.free(ca);
        const cb = try sortedClips(P.Clip, y.clips.items);
        defer testing.allocator.free(cb);
        for (ca, cb) |u, v| {
            try testing.expectEqualStrings(u.name.slice(), v.name.slice());
            try testing.expectEqual(u.start, v.start);
            try testing.expectEqual(u.length, v.length);
            errdefer std.debug.print("clip \"{s}\": offset {d} vs {d}, start {d}\n", .{ u.name.slice(), u.offset, v.offset, u.start });
            try testing.expect(@abs(@as(i64, @intCast(u.offset)) - @as(i64, @intCast(v.offset))) <= 1);
            try testing.expectEqual(u.color, v.color);
            try testing.expectApproxEqAbs(u.gain_db, v.gain_db, 0.01);
            try testing.expectEqual(u.warp, v.warp);
            try testing.expectEqual(laneIndex(x, u.lane), laneIndex(y, v.lane));
            const ma = a.findMedia(u.media).?;
            const mb = b.findMedia(v.media).?;
            try testing.expectEqual(ma.sample_rate, mb.sample_rate);
            try testing.expectEqual(ma.frames, mb.frames);
            if (u.warp.on) {
                const ka = try P.clipMarkers(testing.allocator, x, P.contentKey(u.link, u.id));
                defer testing.allocator.free(ka);
                const kb = try P.clipMarkers(testing.allocator, y, P.contentKey(v.link, v.id));
                defer testing.allocator.free(kb);
                try testing.expectEqual(ka.len, kb.len);
                for (ka, kb) |m, n| {
                    try testing.expectEqual(m.frame, n.frame);
                    try testing.expectEqual(m.tick, n.tick);
                }
            }
        }
        // MIDI clips and the notes each plays (those starting inside its window)
        try testing.expectEqual(x.midi_clips.items.len, y.midi_clips.items.len);
        const ma = try sortedClips(P.MidiClip, x.midi_clips.items);
        defer testing.allocator.free(ma);
        const mb = try sortedClips(P.MidiClip, y.midi_clips.items);
        defer testing.allocator.free(mb);
        for (ma, mb) |u, v| {
            errdefer std.debug.print("MIDI clip \"{s}\" at {d}: mute {} vs {}\n", .{ u.name.slice(), u.start, u.mute, v.mute });
            try testing.expectEqualStrings(u.name.slice(), v.name.slice());
            try testing.expectEqual(u.start, v.start);
            try testing.expectEqual(u.length, v.length);
            try testing.expectEqual(u.offset, v.offset);
            try testing.expectEqual(u.mute, v.mute);
            try testing.expectEqual(laneIndex(x, u.lane), laneIndex(y, v.lane));
            const na = try windowNotes(x, u);
            defer testing.allocator.free(na);
            const nb = try windowNotes(y, v);
            defer testing.allocator.free(nb);
            try testing.expectEqual(na.len, nb.len);
            for (na, nb) |n, o| {
                try testing.expectEqual(n.tick, o.tick);
                try testing.expectEqual(n.length, o.length);
                try testing.expectEqual(n.key, o.key);
                try testing.expectEqual(n.mute, o.mute);
                try testing.expectApproxEqAbs(n.velocity, o.velocity, 0.5 / 127.0);
            }
        }
    }
}

fn findState(s: []const als.KeptState, path: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    for (s) |k| if (std.mem.eql(u8, k.path, path)) return k.bytes;
    return null;
}

fn laneIndex(t: *const P.Track, lane: core.Id) ?usize {
    for (t.playlists.items, 0..) |pl, i| if (pl.id == lane) return i;
    return null;
}

fn sortedClips(comptime C: type, cs: []const C) ![]C {
    const out = try testing.allocator.dupe(C, cs);
    std.mem.sort(C, out, {}, struct {
        fn lt(_: void, a: C, b: C) bool {
            return a.start < b.start or (a.start == b.start and a.length < b.length);
        }
    }.lt);
    return out;
}

fn windowNotes(t: *const P.Track, c: P.MidiClip) ![]P.Note {
    var out: std.ArrayList(P.Note) = .empty;
    errdefer out.deinit(testing.allocator);
    const key = P.contentKey(c.link, c.id);
    for (t.notes.items) |n| if (n.clip == key and n.tick >= c.offset and n.tick < c.offset + c.length) try out.append(testing.allocator, n);
    std.mem.sort(P.Note, out.items, {}, struct {
        fn lt(_: void, a: P.Note, b: P.Note) bool {
            return a.tick < b.tick or (a.tick == b.tick and a.key < b.key);
        }
    }.lt);
    return out.toOwnedSlice(testing.allocator);
}

test "templates: every placeholder is filled, ids are unique, the XML is well formed" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 44100, 2, 441000);
    const a = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A & \"B\" <c>") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = a, .media = 1, .start = 0, .length = time.quarters(4) } });
    inline for (.{ .eq, .compressor, .limiter, .saturator, .delay, .reverb, .multiband, .shaper, .tune }) |k|
        _ = try p.apply(gpa, .{ .add_device = .{ .track = a, .kind = k } });
    _ = try P.ensureMain(&p, gpa);
    var res = try render(gpa, &p, .{});
    defer gpa.free(res.xml);
    defer res.report.deinit();
    try testing.expect(std.mem.indexOf(u8, res.xml, "{{") == null);
    try testing.expect(std.mem.indexOf(u8, res.xml, "A &amp; &quot;B&quot; &lt;c&gt;") != null);
    // well formed (our reader checks nesting) and the pointee-space ids are unique, below NextPointeeId
    var x: als.Xml = .{ .src = res.xml };
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(gpa);
    var next: u64 = 0;
    var depth: usize = 0;
    while (true) switch (try x.next()) {
        .eof => break,
        .open => |t| {
            depth += 1;
            if (std.mem.eql(u8, t.name, "NextPointeeId")) next = try std.fmt.parseInt(u64, t.attr("Value").?, 10);
            const pointee = std.mem.endsWith(u8, t.name, "Target") or std.mem.eql(u8, t.name, "Pointee") or std.mem.startsWith(u8, t.name, "ControllerTargets.");
            if (pointee) if (t.attr("Id")) |s| {
                const id = try std.fmt.parseInt(u64, s, 10);
                const gop = try seen.getOrPut(gpa, id);
                try testing.expect(!gop.found_existing);
            };
        },
        .close => depth -= 1,
    };
    try testing.expectEqual(@as(usize, 0), depth);
    var it = seen.keyIterator();
    while (it.next()) |id| try testing.expect(id.* < next);
    try testing.expectEqual(@as(usize, 6), res.report.counts.stand_ins);
    try testing.expectEqual(@as(usize, 2), res.report.counts.placeholders);
}

test "synthetic project: 3daw → als → 3daw keeps the core model" {
    const gpa = testing.allocator;
    var p: core.Project = .{ .beats_per_bar = 3 };
    defer p.deinit(gpa);
    _ = try p.apply(gpa, .{ .set_tempo = .{ .bpm = 128 } });
    _ = try p.addMedia(gpa, "media/0001-a.wav", 44100, 2, 441000);
    _ = try p.addMedia(gpa, "media/0002-b.wav", 48000, 1, 96000);
    const q = time.ticks_per_quarter;
    const pal = als.clip_palette;

    const g = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Bus"), .color = pal[2] } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = g, .role = .group } });
    _ = try p.apply(gpa, .{ .set_track_gain = .{ .track = g, .db = -3 } });
    const a = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Drums"), .color = pal[5] } })).created;
    _ = try p.apply(gpa, .{ .set_track_pan = .{ .track = a, .pan = 0.3 } });
    _ = try p.apply(gpa, .{ .set_track_solo = .{ .track = a, .on = true } });
    _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = a, .parent = g } });
    // unwarped clip, then a warped one with markers, mode and pitch
    const c1 = (try p.apply(gpa, .{ .add_clip = .{ .track = a, .media = 1, .start = 2 * q, .length = 4 * q, .offset = 4410, .name = Name.from("loop"), .color = pal[7] } })).created;
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = c1, .db = -6 } });
    const c2 = (try p.apply(gpa, .{ .add_clip = .{ .track = a, .media = 2, .start = 8 * q, .length = 4 * q, .offset = 24000, .name = Name.from("warp") } })).created;
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c2, .frame = 0, .tick = 0 } });
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c2, .frame = 48000, .tick = 2 * q } });
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c2, .frame = 96000, .tick = 3 * q } });
    _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c2, .on = true, .mode = .complex_pro } });
    _ = try p.apply(gpa, .{ .set_clip_pitch = .{ .clip = c2, .transpose = 3, .detune = -12.5 } });
    _ = try p.apply(gpa, .{ .set_clip_beats = .{ .clip = c2, .preserve = .sixteenth, .loop = .forward, .envelope = 37 } });
    // EQ, an AU with state, a compressor (stand-in: not read back)
    const eq = (try p.apply(gpa, .{ .add_device = .{ .track = a, .kind = .eq } })).created;
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = 0, .value = .{ .on = true, .kind = .low_cut, .freq_hz = 40, .slope_db = 48 } } });
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = 3, .value = .{ .on = true, .kind = .bell, .freq_hz = 2000, .gain_db = 4, .q = 1.5 } } });
    const au = (try p.apply(gpa, .{ .add_plugin = .{ .track = a, .format = .au, .uid = Name.from("aufx:dely:appl"), .name = Name.from("AUDelay") } })).created;
    _ = try p.apply(gpa, .{ .set_plugin_state = .{ .device = au, .state_path = Name.from("plugins/au.bin") } });
    _ = try p.apply(gpa, .{ .set_device_bypass = .{ .device = au, .on = true } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = a, .kind = .compressor } });

    // MIDI: a VST3 instrument with state, notes (one muted), a muted clip, a take lane
    const m = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .color = pal[9], .kind = .midi } })).created;
    const inst = (try p.apply(gpa, .{ .set_instrument = .{ .track = m, .format = .vst3, .uid = Name.from("ABCDEF019182FAEB4361626C43474C33"), .name = Name.from("Synth") } })).created;
    _ = try p.apply(gpa, .{ .set_plugin_state = .{ .device = inst, .state_path = Name.from("plugins/v3.bin") } });
    const mc = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = m, .start = 4 * q, .length = 4 * q, .name = Name.from("riff") } })).created;
    const n1 = (try p.apply(gpa, .{ .add_note = .{ .clip = mc, .tick = 0, .length = q, .key = 60, .velocity = 100.0 / 127.0 } })).created;
    _ = n1;
    const n2 = (try p.apply(gpa, .{ .add_note = .{ .clip = mc, .tick = q / 2, .length = q / 3, .key = 67, .velocity = 1 } })).created;
    _ = try p.apply(gpa, .{ .set_note_mute = .{ .note = n2, .on = true } });
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = mc, .tick = 3 * q, .length = q, .key = 48, .velocity = 0.5 } });
    const muted = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = m, .start = 12 * q, .length = 2 * q, .name = Name.from("off") } })).created;
    _ = try p.apply(gpa, .{ .set_midi_clip_mute = .{ .clip = muted, .on = true } });
    const pl = (try p.apply(gpa, .{ .add_playlist = .{ .track = m, .name = Name.from("Take 2") } })).created;
    const tk = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = m, .start = 4 * q, .length = 2 * q, .name = Name.from("alt") } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = tk, .tick = q, .length = q, .key = 72 } });
    _ = try p.apply(gpa, .{ .set_clip_lane = .{ .clip = tk, .lane = pl } });
    _ = try p.apply(gpa, .{ .set_track_lanes_shown = .{ .track = m, .on = true } });

    // return with a reverb stand-in; sends (one pre)
    const r = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Verb"), .color = pal[11] } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = r, .kind = .reverb } });
    _ = try p.apply(gpa, .{ .set_send = .{ .track = a, .target = r, .db = -12 } });
    _ = try p.apply(gpa, .{ .set_send = .{ .track = m, .target = r, .db = 0 } });
    const main = try P.ensureMain(&p, gpa);
    _ = try p.apply(gpa, .{ .set_track_gain = .{ .track = main, .db = -1.5 } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = main, .kind = .limiter } });
    // D117: arrangement locators
    _ = try p.apply(gpa, .{ .add_locator = .{ .tick = 16 * q, .name = Name.from("verse & hook") } });
    _ = try p.apply(gpa, .{ .add_locator = .{ .tick = 0, .name = Name.from("intro") } });

    const v3 = try plug.juceVst3State(gpa, "component-state", "controller-state");
    defer gpa.free(v3);
    const states = [_]als.KeptState{ .{ .path = "plugins/au.bin", .bytes = "<?xml version=\"1.0\"?><plist/>" }, .{ .path = "plugins/v3.bin", .bytes = v3 } };

    var res = try exportImport(gpa, &p, &states);
    defer res[0].deinit(gpa);
    defer res[1].deinit();
    const c = res[1].counts;
    try testing.expectEqual(@as(usize, 2), c.plugins);
    try testing.expectEqual(@as(usize, 2), c.plugin_states);
    try testing.expectEqual(@as(usize, 1), c.eq_devices);
    try testing.expectEqual(@as(usize, 3), c.stand_ins); // compressor, reverb, limiter
    try testing.expectEqual(@as(usize, 1), c.take_lanes);
    try testing.expectEqual(@as(usize, 2), c.sends);
    try expectSameModel(&p, &states, &res[0].project, res[0].report.states);
    // the main track's level comes back
    const mi = P.mainIndex(&res[0].project).?;
    try testing.expectApproxEqAbs(@as(f32, -1.5), res[0].project.tracks.items[mi].gain_db, 0.01);
    try testing.expectEqual(@as(u8, 3), res[0].project.beats_per_bar);
    // Beats settings (Live's TransientResolution / TransientLoopMode / TransientEnvelope)
    var beats_back = false;
    for (res[0].project.tracks.items) |t| for (t.clips.items) |cl| if (std.mem.eql(u8, cl.name.slice(), "warp")) {
        try testing.expectEqual(P.BeatsPreserve.sixteenth, cl.warp.preserve);
        try testing.expectEqual(P.TransientLoop.forward, cl.warp.transient_loop);
        try testing.expectEqual(@as(f32, 37), cl.warp.transient_env);
        beats_back = true;
    };
    try testing.expect(beats_back);
    // D117: locators come back in order, with their names and times
    const lo = res[0].project.locators.items;
    try testing.expectEqual(@as(usize, 2), lo.len);
    try testing.expectEqualStrings("intro", lo[0].name.slice());
    try testing.expectEqual(@as(core.Tick, 0), lo[0].tick);
    try testing.expectEqualStrings("verse & hook", lo[1].name.slice());
    try testing.expectEqual(16 * q, lo[1].tick);
}

/// als → 3daw → als → 3daw for one set; returns false (and prints) on a mismatch.
fn roundTripSet(gpa: std.mem.Allocator, path: []const u8) !void {
    var r1 = try als.importAlsOpts(gpa, testing.io, path, "/nonexistent-3daw-test/out", .{ .media = .locate_only, .keep_states = true });
    defer r1.deinit(gpa);
    var res = try exportImport(gpa, &r1.project, r1.report.states);
    defer res[0].deinit(gpa);
    defer res[1].deinit();
    try expectSameModel(&r1.project, r1.report.states, &res[0].project, res[0].report.states);
}

test "R10 fixture: als → 3daw → als → 3daw keeps the core model" {
    const path = "experiments/R10-formats/fixtures/taigidechted.als";
    Io.Dir.cwd().access(testing.io, path, .{}) catch return error.SkipZigTest;
    try roundTripSet(testing.allocator, path);
}

test "opt-in sweep: every .als in $TDAW_ALS_SWEEP survives als → 3daw → als → 3daw" {
    const io = testing.io;
    const gpa = testing.allocator;
    const list_path = std.mem.span(std.c.getenv("TDAW_ALS_SWEEP") orelse return error.SkipZigTest);
    const list = try Io.Dir.cwd().readFileAlloc(io, list_path, gpa, .limited(16 << 20));
    defer gpa.free(list);
    var ok: usize = 0;
    var failed: usize = 0;
    var unreadable: usize = 0;
    var it = std.mem.tokenizeScalar(u8, list, '\n');
    while (it.next()) |p| {
        // sets our importer cannot read are the import sweep's business, not this one's
        var probe = als.importAlsOpts(gpa, io, p, "/nonexistent", .{ .media = .locate_only }) catch {
            unreadable += 1;
            continue;
        };
        probe.deinit(gpa);
        roundTripSet(gpa, p) catch |e| {
            std.debug.print("  ROUND TRIP FAIL {s}: {t}\n", .{ p, e });
            failed += 1;
            continue;
        };
        ok += 1;
    }
    std.debug.print("\n.als write-back sweep: {d} sets round-trip, {d} differ, {d} not importable\n", .{ ok, failed, unreadable });
    try testing.expectEqual(@as(usize, 0), failed);
}

test "D75: scenes, session clips and their launch settings survive 3daw → als → 3daw → als → 3daw" {
    const gpa = testing.allocator;
    const S_ = core.project.session;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-loop.wav", 48000, 1, 480000);
    const q = time.ticks_per_quarter;
    const au = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Loops") } })).created;
    const mi = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } })).created;
    const s0 = (try p.apply(gpa, .{ .add_scene = .{ .name = Name.from("Intro") } })).created;
    _ = try p.apply(gpa, .{ .add_scene = .{ .name = Name.from("Verse") } });
    const s2 = (try p.apply(gpa, .{ .add_scene = .{ .name = Name.from("Drop") } })).created;
    _ = try p.apply(gpa, .{ .set_scene = .{ .scene = s2, .color = als.clip_palette[3] } });
    const a = (try p.apply(gpa, .{ .add_session_clip = .{ .track = au, .scene = s0, .media = 1, .length = 4 * q, .offset = 24000, .name = Name.from("beat") } })).created;
    const m = (try p.apply(gpa, .{ .add_session_clip = .{ .track = mi, .scene = s2, .length = 8 * q, .name = Name.from("pad") } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = m, .tick = q, .length = 2 * q, .key = 60 } });
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = m, .tick = 5 * q, .length = q, .key = 67 } });
    const la: S_.Launch = .{ .mode = .gate, .quant = .quarter, .legato = true, .loop = false, .follow = .{ .on = true, .linked = false, .time = 6 * q, .a = .other, .b = .stop, .chance_a = 70, .jump_a = 2 } };
    const lb: S_.Launch = .{ .mode = .toggle, .quant = .bars_2, .follow = .{ .on = true, .count = 3, .a = .next } };
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = a, .launch = la } });
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = m, .launch = lb } });
    _ = try p.apply(gpa, .{ .set_launch_quant = .{ .quant = .half } });

    var r1 = try exportImport(gpa, &p, &.{});
    defer r1[0].deinit(gpa);
    defer r1[1].deinit();
    try testing.expectEqual(@as(usize, 3), r1[1].counts.scenes);
    try testing.expectEqual(@as(usize, 2), r1[1].counts.session_clips);
    var r2 = try exportImport(gpa, &r1[0].project, &.{});
    defer r2[0].deinit(gpa);
    defer r2[1].deinit();
    for ([_]*const core.Project{ &r1[0].project, &r2[0].project }) |b| {
        try testing.expectEqual(S_.Quant.half, b.launch_quant);
        try testing.expectEqual(@as(usize, 3), b.scenes.items.len);
        for (p.scenes.items, b.scenes.items) |x, y| {
            try testing.expectEqualStrings(x.name.slice(), y.name.slice());
            try testing.expectEqual(x.color, y.color);
        }
        // the audio clip: slot, loop length, start in the sample, launch settings
        const ba = S_.slotClipId(b, 0, b.scenes.items[0].id);
        try testing.expect(ba != P.none);
        const ca = b.tracks.items[0].clips.items[b.findClip(ba).?.clip];
        try testing.expectEqual(4 * q, ca.length);
        try testing.expectEqual(@as(u64, 24000), ca.offset);
        try testing.expectEqualStrings("beat", ca.name.slice());
        try testing.expectEqual(la, ca.launch);
        // the MIDI clip and its notes
        const bm = S_.slotClipId(b, 1, b.scenes.items[2].id);
        try testing.expect(bm != P.none);
        const cm = b.tracks.items[1].midi_clips.items[P.findMidiClip(b, bm).?.index];
        try testing.expectEqual(8 * q, cm.length);
        try testing.expectEqual(lb, cm.launch);
        var ticks: [4]core.Tick = undefined;
        var n: usize = 0;
        for (b.tracks.items[1].notes.items) |nt| if (nt.clip == P.contentKey(cm.link, cm.id)) {
            ticks[n] = nt.tick - cm.offset;
            n += 1;
        };
        std.mem.sort(core.Tick, ticks[0..n], {}, std.sort.asc(core.Tick));
        try testing.expectEqualSlices(core.Tick, &.{ q, 5 * q }, ticks[0..n]);
        // nothing leaked into the arrangement
        for (b.tracks.items) |t| {
            for (t.clips.items) |c| try testing.expect(c.lane != P.none);
            for (t.midi_clips.items) |c| try testing.expect(c.lane != P.none);
        }
    }
}

test "D100: a Live device 3DAW lacks survives als → 3daw → als as Live's own XML, ids renumbered" {
    const gpa = testing.allocator;
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks>
        \\<AudioTrack Id="1"><Name><EffectiveName Value="A"/></Name>
        \\  <DeviceChain><Mixer><Volume><Manual Value="1"/></Volume></Mixer>
        \\  <DeviceChain><Devices><Corpus Id="4"><On><Manual Value="true"/><AutomationTarget Id="70001"><LockEnvelope Value="0"/></AutomationTarget></On><Decay><Manual Value="0.75"/><AutomationTarget Id="70002"><LockEnvelope Value="0"/></AutomationTarget><ModulationTarget Id="70003"><LockEnvelope Value="0"/></ModulationTarget></Decay></Corpus></Devices></DeviceChain>
        \\  </DeviceChain></AudioTrack></Tracks>
        \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
    ;
    var r1 = try als.importAlsBytes(gpa, testing.io, xml, "/nonexistent-3daw-test/Set.als", "/nonexistent-3daw-test/out", .{ .media = .locate_only, .keep_states = true });
    defer r1.deinit(gpa);
    const d = r1.project.tracks.items[0].devices.items[0];
    try testing.expectEqual(P.PluginFormat.live, d.plugin.format);
    try testing.expectEqualStrings("Corpus", d.plugin.uid.slice());
    try testing.expectEqual(@as(usize, 1), r1.report.counts.live_placeholders);
    var ms: MemStates = .{ .items = r1.report.states };
    var res = try render(gpa, &r1.project, .{ .media = &.{}, .ctx = &ms, .state = MemStates.get });
    defer gpa.free(res.xml);
    defer res.report.deinit();
    try testing.expectEqual(@as(usize, 1), res.report.counts.live_devices);
    // the device is back with its setting, under a new id and new target ids
    try testing.expect(std.mem.indexOf(u8, res.xml, "<Decay><Manual Value=\"0.75\"/>") != null);
    try testing.expect(std.mem.indexOf(u8, res.xml, "<Corpus Id=\"") != null);
    try testing.expect(std.mem.indexOf(u8, res.xml, "70001") == null);
    try testing.expect(std.mem.indexOf(u8, res.xml, "{{") == null);
    // and imports again as the same placeholder
    var r2 = try als.importAlsBytes(gpa, testing.io, res.xml, "/nonexistent-3daw-test/Set.als", "/nonexistent-3daw-test/out", .{ .media = .locate_only });
    defer r2.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r2.report.counts.live_placeholders);
}

test "D100: device-parameter and mixer automation survive als → 3daw → als → 3daw" {
    const gpa = testing.allocator;
    var r1 = try als.importAlsBytes(gpa, testing.io, als.test_device_automation_set, "/nonexistent-3daw-test/Set.als", "/nonexistent-3daw-test/out", .{ .media = .locate_only, .keep_states = true });
    defer r1.deinit(gpa);
    var ms: MemStates = .{ .items = r1.report.states };
    var res = try render(gpa, &r1.project, .{ .media = &.{}, .ctx = &ms, .state = MemStates.get });
    defer gpa.free(res.xml);
    defer res.report.deinit();
    try testing.expect(std.mem.indexOf(u8, res.xml, "{{") == null);
    try testing.expectEqual(@as(usize, 0), res.report.counts.automation_lanes); // every lane exported
    // Corpus's envelope points at Corpus's renumbered Decay target
    const dec = std.mem.indexOf(u8, res.xml, "<Decay><Manual Value=\"0.75\"/><AutomationTarget Id=\"").? + "<Decay><Manual Value=\"0.75\"/><AutomationTarget Id=\"".len;
    const dec_id = res.xml[dec..std.mem.indexOfScalarPos(u8, res.xml, dec, '"').?];
    try testing.expect(!std.mem.eql(u8, dec_id, "401"));
    const ref = try std.fmt.allocPrint(gpa, "<PointeeId Value=\"{s}\"/>", .{dec_id});
    defer gpa.free(ref);
    try testing.expect(std.mem.indexOf(u8, res.xml, ref) != null);

    var r2 = try als.importAlsBytes(gpa, testing.io, res.xml, "/nonexistent-3daw-test/Set.als", "/nonexistent-3daw-test/out", .{ .media = .locate_only, .keep_states = true });
    defer r2.deinit(gpa);
    const c2 = r2.report.counts;
    try testing.expectEqual(@as(usize, 3), c2.device_automation_imported); // EQ gain, EQ on, threshold (now a Compressor)
    try testing.expectEqual(@as(usize, 1), c2.device_automation_kept);
    try testing.expectEqual(@as(usize, 1), c2.automation_imported); // the combined fader lane
    try testing.expectEqual(@as(usize, 0), c2.automated_params);
    const a = &r1.project.tracks.items[0];
    const b = &r2.project.tracks.items[0];
    try testing.expectEqual(a.auto_lanes.items.len, b.auto_lanes.items.len);
    for (a.auto_lanes.items) |la| {
        // the lane on the same parameter of the device at the same chain position
        const owner_i = for (a.devices.items, 0..) |d, i| {
            if (d.id == la.addr.owner) break i;
        } else null;
        const owner_b = if (owner_i) |i| b.devices.items[i].id else b.id;
        const lb = for (b.auto_lanes.items) |l| {
            if (l.addr.eql(.{ .owner = owner_b, .param = la.addr.param })) break l;
        } else return error.TestLaneMissing;
        var pa: std.ArrayList(P.AutoPoint) = .empty;
        defer pa.deinit(gpa);
        var pb: std.ArrayList(P.AutoPoint) = .empty;
        defer pb.deinit(gpa);
        for (a.auto_points.items) |p| if (p.lane == la.id) try pa.append(gpa, p);
        for (b.auto_points.items) |p| if (p.lane == lb.id) try pb.append(gpa, p);
        try testing.expectEqual(pa.items.len, pb.items.len);
        for (pa.items, pb.items) |x, y| {
            try testing.expectEqual(x.tick, y.tick);
            try testing.expectApproxEqAbs(x.value, y.value, 1e-4);
        }
    }
}

test "D100: curved, held and stepped automation segments export as what they play" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = t, .param = P.params.track_pan } } })).created;
    const q = time.quarters;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 0 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(4), .value = 1, .bend = 0.5 } });
    var res = try render(gpa, &p, .{ .media = &.{} });
    defer gpa.free(res.xml);
    defer res.report.deinit();
    var r = try als.importAlsBytes(gpa, testing.io, res.xml, "/nonexistent-3daw-test/Set.als", "/nonexistent-3daw-test/out", .{ .media = .locate_only });
    defer r.deinit(gpa);
    const pts = r.project.tracks.items[0].auto_points.items;
    try testing.expectEqual(@as(usize, 17), pts.len); // start, 15 inner, end
    // the middle breakpoint sits on 3DAW's curve, not on the straight line
    const mid = core.project.auto_takes.segment(0, 1, 0.5, 0.5, .curve);
    try testing.expectApproxEqAbs(mid, pts[8].value, 1e-4);
    try testing.expect(@abs(mid - 0.5) > 0.05);
}

test "D100: Live MIDI effects are kept and go back in front of the instrument" {
    const gpa = testing.allocator;
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks>
        \\<MidiTrack Id="1"><Name><EffectiveName Value="M"/></Name>
        \\  <DeviceChain><Mixer><Volume><Manual Value="1"/></Volume></Mixer>
        \\  <DeviceChain><Devices>
        \\  <MidiPitcher Id="0"><On><Manual Value="true"/><AutomationTarget Id="500"/></On><Pitch><Manual Value="12"/><AutomationTarget Id="501"/></Pitch></MidiPitcher>
        \\  <MidiVelocity Id="1"><On><Manual Value="true"/><AutomationTarget Id="510"/></On><Drive><Manual Value="0"/><AutomationTarget Id="511"/></Drive></MidiVelocity>
        \\  <OriginalSimpler Id="2"><On><Manual Value="true"/><AutomationTarget Id="520"/></On></OriginalSimpler>
        \\  <Corpus Id="3"><On><Manual Value="true"/><AutomationTarget Id="530"/></On></Corpus>
        \\  </Devices></DeviceChain></DeviceChain>
        \\<AutomationEnvelopes><Envelopes>
        \\<AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="501"/></EnvelopeTarget><Automation><Events><FloatEvent Id="1" Time="-63072000" Value="12"/><FloatEvent Id="2" Time="4" Value="-12"/></Events></Automation></AutomationEnvelope>
        \\</Envelopes></AutomationEnvelopes></MidiTrack></Tracks>
        \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
    ;
    var r1 = try als.importAlsBytes(gpa, testing.io, xml, "/nonexistent-3daw-test/Set.als", "/nonexistent-3daw-test/out", .{ .media = .locate_only, .keep_states = true });
    defer r1.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), r1.report.counts.midi_effects_kept);
    try testing.expectEqual(@as(usize, 1), r1.report.counts.device_automation_kept);
    const devs = r1.project.tracks.items[0].devices.items;
    try testing.expectEqual(@as(usize, 4), devs.len);
    try testing.expect(devs[0].instrument);
    try testing.expectEqualStrings("OriginalSimpler", devs[0].plugin.uid.slice());
    try testing.expectEqualStrings("MidiPitcher", devs[1].plugin.uid.slice());
    try testing.expectEqualStrings("MidiVelocity", devs[2].plugin.uid.slice());
    // Pitch is played: its settings are on the placeholder
    try testing.expectEqual(@as(f32, 12), devs[1].fx[core.fx.live_pitch.pitch]);
    try testing.expectEqual(@as(f32, 127), devs[1].fx[core.fx.live_pitch.range]);
    try testing.expectEqual(@as(f32, 1), devs[1].fx[core.fx.live_pitch.played]);
    try testing.expectEqual(@as(usize, 1), r1.report.counts.midi_effects_played);
    var ms: MemStates = .{ .items = r1.report.states };
    var res = try render(gpa, &r1.project, .{ .media = &.{}, .ctx = &ms, .state = MemStates.get });
    defer gpa.free(res.xml);
    defer res.report.deinit();
    // Live's order: MIDI effects, instrument, audio effects
    const a = std.mem.indexOf(u8, res.xml, "<MidiPitcher Id=").?;
    const b = std.mem.indexOf(u8, res.xml, "<MidiVelocity Id=").?;
    const c = std.mem.indexOf(u8, res.xml, "<OriginalSimpler Id=").?;
    const d = std.mem.indexOf(u8, res.xml, "<Corpus Id=").?;
    try testing.expect(a < b and b < c and c < d);
    var r2 = try als.importAlsBytes(gpa, testing.io, res.xml, "/nonexistent-3daw-test/Set.als", "/nonexistent-3daw-test/out", .{ .media = .locate_only, .keep_states = true });
    defer r2.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), r2.report.counts.midi_effects_kept);
    try testing.expectEqual(@as(usize, 1), r2.report.counts.device_automation_kept);
    try testing.expectEqual(@as(usize, 0), r2.report.counts.automated_params);
    try testing.expectEqualStrings("OriginalSimpler", r2.project.tracks.items[0].devices.items[0].plugin.uid.slice());
}
