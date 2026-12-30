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
//! - D130: a plug-in imported from a set is written as the device element Live stored
//!   (`PluginRef.origin`: identity, preset, parameter list, window, browser source as they were),
//!   with fresh pointee ids, the current on/off, and the current state when it changed here; a
//!   VST2 loaded as its VST3/AU twin goes back as the VST2 while its settings are unchanged, a
//!   plug-in that is not installed here goes back unchanged. Its automation lanes become track
//!   envelopes on Live's parameter ids (`ParameterList`, entries added for parameters Live did
//!   not list) and on/off (`On`, BoolEvents); envelopes the import could not make lanes of are
//!   written back as they were.
//! - D130: a frozen track goes unfrozen (its devices, clips and plug-in automation: Live plays
//!   it live) with its frozen audio on a take lane "3DAW freeze", so the rendered audio travels
//!   with the set without playing over it. Live's own frozen-track layout is not written: no
//!   set Live saved with a frozen track was available to learn it from, and a guessed one
//!   (`Freeze` on + a freeze-sequencer clip) crashed Live 12.2.7 while loading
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
const auto_takes = core.project.auto_takes;

/// Live's envelope "default" event time (the value before the first breakpoint).
const default_event = "-63072000";

/// D130: one track automation envelope (Live's `AutomationEnvelope`).
const envelope_xml =
    "<AutomationEnvelope Id=\"{{ID}}\">\n" ++
    "\t<EnvelopeTarget>\n" ++
    "\t\t<PointeeId Value=\"{{TARGET}}\" />\n" ++
    "\t</EnvelopeTarget>\n" ++
    "\t<Automation>\n" ++
    "\t\t<Events>\n" ++
    "\t\t\t{{*EVENTS}}\n" ++
    "\t\t</Events>\n" ++
    "\t\t<AutomationTransformViewState>\n" ++
    "\t\t\t<IsTransformPending Value=\"false\" />\n" ++
    "\t\t\t<TimeAndValueTransforms />\n" ++
    "\t\t</AutomationTransformViewState>\n" ++
    "\t</Automation>\n" ++
    "</AutomationEnvelope>\n" ++
    "";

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
    /// D130: plug-ins written from the device element they were imported from.
    kept_devices: usize = 0,
    /// D130: plug-in automation lanes written as envelopes (parameters and on/off).
    plugin_envelopes: usize = 0,
    /// D130: envelopes the import kept as they were (not lanes), written back.
    kept_envelopes: usize = 0,
    /// D130: frozen tracks written unfrozen with their frozen audio on a take lane.
    frozen_tracks: usize = 0,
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
    /// D100/D130: the automation envelopes of the track being written (its devices' and its
    /// mixer's) and how many.
    envs: std.ArrayList(u8) = .empty,
    n_envs: usize = 0,
    /// Automation lanes written as envelopes (the rest are reported by `lossy`).
    lanes_done: std.AutoHashMapUnmanaged(core.Id, void) = .empty,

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
        const devs = try w.devices(t);
        var clips: []const u8 = "";
        var lanes: []const u8 = "";
        var take_counter: usize = 1;
        switch (role) {
            .normal => {
                const r = try w.trackClips(t, &take_counter);
                clips = r[0];
                lanes = r[1];
                // D130: the frozen audio as one more take lane
                const fz = try w.freezeClip(t, take_counter);
                if (fz.len > 0) {
                    take_counter += 1;
                    const lane = try w.inst(tmpl.take_lane, &.{
                        .{ "ID", try w.str("{d}", .{t.playlists.items.len}) },
                        .{ "NAME", "3DAW freeze" },
                    }, &.{.{ "CLIPS", fz }});
                    lanes = if (lanes.len > 0) try std.mem.concat(w.ar, u8, &.{ lanes, "\n", lane }) else lane;
                    w.report.counts.take_lanes += 1;
                }
            },
            .group, .ret => {
                const n = t.clips.items.len + t.midi_clips.items.len;
                if (n > 0) {
                    c.clips_dropped += n;
                    try w.line("\"{s}\": {d} clips on a {s} track not exported (Live's group and return tracks hold no clips)", .{ t.name.slice(), n, if (role == .group) "group" else "return" });
                }
            },
            .fx_layer => {
                try w.line("\"{s}\": exported Effect Layer device chain as an audio track (Live has no Effect Layer regions)", .{t.name.slice()});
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
            .{ "FREEZE", "false" },
            .{ "REFREEZE", "true" },
        }, &.{
            .{ "FREEZE_CLIPS", "" },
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
        var lost: usize = 0;
        for (t.auto_lanes.items) |l| lost += @intFromBool(!w.lanes_done.contains(l.id));
        if (lost > 0) {
            c.automation_lanes += lost;
            try w.line("\"{s}\": {d} automation lanes not exported (only plug-in automation is)", .{ t.name.slice(), lost });
        }
        // D155: Live's mixer has no stereo width (3DAW-only; Live users put a Utility device in)
        if (t.width != 1) try w.line("\"{s}\": Width {d:.0}% not exported (Live's mixer has no width)", .{ t.name.slice(), t.width * 100 });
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
            .shaper, .tune, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => {
                const name = switch (d.kind) {
                    .shaper => "3DAW Shaper (not exported)",
                    .tune => "3DAW Tune (not exported)",
                    .utility => "3DAW Utility (not exported)",
                    .modfx => "3DAW Modulation (not exported)",
                    .autofilter => "3DAW Auto-Filter (not exported)",
                    .deesser => "3DAW De-Esser (not exported)",
                    .gate_trans => "3DAW Gate / Transient (not exported)",
                    .lofi => "3DAW Lo-Fi (not exported)",
                    .arpeggiator => "3DAW Arpeggiator (not exported)",
                    .chord => "3DAW Chord (not exported)",
                    .scale_lock => "3DAW Scale Lock (not exported)",
                    .sampler => "3DAW Sampler (not exported)",
                    .drums => "3DAW Drum Rack (not exported)",
                    .specimen => "3DAW Specimen (not exported)",
                    .fm => "3DAW FM (not exported)",
                    .station => "3DAW Synth Station (not exported)",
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
        };
        if (r.format == .live) {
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
        }
        // D130: the device element the plug-in was imported from, written back
        if (r.origin.len > 0 and (r.format == .vst3 or r.format == .au)) if (w.in.state) |f| {
            if (f(w.in.ctx, r.origin.slice())) |bytes| {
                if (try plug.parseKept(w.ar, bytes)) |k| {
                    if (try w.fromKept(t, d, ids, k, state)) |xml| return xml;
                } else try w.line("\"{s}\": {s}'s Live device ({s}) is unreadable; written from its settings", .{ t.name.slice(), name, r.origin.slice() });
            } else try w.line("\"{s}\": {s}'s Live device ({s}) is missing; written from its settings", .{ t.name.slice(), name, r.origin.slice() });
        };
        if (r.state_path.len > 0 and state == null and w.in.state != null) {
            c.plugin_state_errors += 1;
            try w.line("\"{s}\": state of {s} not found ({s}); written with its defaults", .{ t.name.slice(), name, r.state_path.slice() });
        }
        if (r.format == .clap) {
            try w.line("\"{s}\": CLAP {s} written as a Utility (Live hosts VST3 and AU)", .{ t.name.slice(), name });
            return w.placeholder(ids, try w.str("CLAP: {s} (not exported)", .{name}));
        }
        const t_src = if (r.format == .vst3) tmpl.vst3 else tmpl.au;
        // ids: the parameter list's targets first, then the template's range
        const lanes = try w.deviceLanes(t, d.id);
        var plist: std.ArrayList(u8) = .empty;
        const targets = try w.ar.alloc(u64, lanes.len);
        var k: usize = 0;
        for (lanes, targets) |l, *tg| {
            if (l.addr.param == P.params.device_on) continue;
            tg.* = w.next_id;
            if (plist.items.len > 0) try plist.append(w.ar, '\n');
            try plist.appendSlice(w.ar, try w.paramEntry(k, l.addr.param, firstValue(t, l.id)));
            k += 1;
        }
        const rng = idRange(t_src) orelse return error.BadTemplate;
        const on_id = (onTargetId(t_src) orelse return error.BadTemplate) - rng[0] + w.next_id;
        for (lanes, targets) |l, *tg| if (l.addr.param == P.params.device_on) {
            tg.* = on_id;
        };
        const xml = switch (r.format) {
            .vst3 => blk: {
                const f = vst3Fields(r.uid.slice()) orelse {
                    try w.line("\"{s}\": VST3 {s} has no class id; written as a Utility", .{ t.name.slice(), name });
                    return w.placeholder(ids, try w.str("VST3: {s}", .{name}));
                };
                var comp: []const u8 = "";
                var ctrl: []const u8 = "";
                if (state) |st_bytes| {
                    if (plug.splitVst3State(w.ar, st_bytes)) |st| {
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
                break :blk try w.inst(tmpl.vst3, &.{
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
                    .{ "PARAMETER_LIST", plist.items },
                });
            },
            .au => blk: {
                const codes = auCodes(r.uid.slice()) orelse {
                    try w.line("\"{s}\": AU {s} has no component id; written as a Utility", .{ t.name.slice(), name });
                    return w.placeholder(ids, try w.str("AU: {s}", .{name}));
                };
                if (state != null) c.plugin_states += 1;
                const instrument = inst_dev or codes[0] == 0x61756d75 or codes[0] == 0x61756d66;
                break :blk try w.inst(tmpl.au, &.{
                    .{ "ID", ids },
                    .{ "ON", boolean(!d.bypass) },
                    .{ "USER_NAME", "" },
                    .{ "AUDIO_INS", if (instrument) "0" else "1" },
                    .{ "PLUGIN_NAME", name },
                    .{ "AU_TYPE", try w.str("{d}", .{@as(i32, @bitCast(codes[0]))}) },
                    .{ "AU_SUBTYPE", try w.str("{d}", .{@as(i32, @bitCast(codes[1]))}) },
                    .{ "AU_MANUFACTURER", try w.str("{d}", .{@as(i32, @bitCast(codes[2]))}) },
                    .{ "AU_MANUFACTURER_NAME", "" },
                }, &.{ .{ "BUFFER", try hexLines(w.ar, state orelse "") }, .{ "PARAMETER_LIST", plist.items } });
            },
            .clap, .live => unreachable,
        };
        c.plugins += 1;
        for (lanes, targets) |l, tg| try w.pluginEnvelope(t, l, tg);
        return xml;
    }

    /// D130: the automation lanes of device `dev` on track `t` (lanes switched off are reported
    /// and left out: Live has no envelope that is off).
    fn deviceLanes(w: *W, t: *const P.Track, dev: core.Id) ![]const P.AutoLane {
        var out: std.ArrayList(P.AutoLane) = .empty;
        for (t.auto_lanes.items) |l| {
            if (l.addr.owner != dev) continue;
            if (!l.on) {
                try w.line("\"{s}\": an automation lane that is switched off is not exported", .{t.name.slice()});
                continue;
            }
            try out.append(w.ar, l);
        }
        return out.items;
    }

    /// One `ParameterList` entry for plug-in parameter `pid` (Live's ParameterId: the plug-in's
    /// own id, written signed), automated through the target at `w.next_id`.
    fn paramEntry(w: *W, index: usize, pid: u32, value: f32) ![]const u8 {
        const at = w.next_id;
        w.next_id += 2;
        return w.str(
            "<PluginFloatParameter Id=\"{d}\">\n" ++
            "\t<ParameterName Value=\"\" />\n" ++
            "\t<ParameterId Value=\"{d}\" />\n" ++
            "\t<ParameterIdFlankBool Value=\"false\" />\n" ++
            "\t<VisualIndex Value=\"{d}\" />\n" ++
            "\t<ParameterValue>\n" ++
            "\t\t<LomId Value=\"0\" />\n" ++
            "\t\t<Manual Value=\"{s}\" />\n" ++
            "\t\t<MidiControllerRange>\n" ++
            "\t\t\t<Min Value=\"0\" />\n" ++
            "\t\t\t<Max Value=\"1\" />\n" ++
            "\t\t</MidiControllerRange>\n" ++
            "\t\t<AutomationTarget Id=\"{d}\">\n" ++
            "\t\t\t<LockEnvelope Value=\"0\" />\n" ++
            "\t\t</AutomationTarget>\n" ++
            "\t\t<ModulationTarget Id=\"{d}\">\n" ++
            "\t\t\t<LockEnvelope Value=\"0\" />\n" ++
            "\t\t</ModulationTarget>\n" ++
            "\t</ParameterValue>\n" ++
            "\t<LastUserRange>\n" ++
            "\t\t<First Value=\"0\" />\n" ++
            "\t\t<Last Value=\"1\" />\n" ++
            "\t</LastUserRange>\n" ++
            "\t<LastInternalRange>\n" ++
            "\t\t<First Value=\"0\" />\n" ++
            "\t\t<Last Value=\"1\" />\n" ++
            "\t</LastInternalRange>\n" ++
            "</PluginFloatParameter>"
        , .{ index, @as(i32, @bitCast(pid)), index, try w.fnum(value), at, at + 1 });
    }

    /// D130: plug-in device `d` from the element it was imported from (`k`), or null when that
    /// element no longer describes it (another plug-in now; a VST2 whose twin's settings changed).
    fn fromKept(w: *W, t: *const P.Track, d: *const P.Device, ids: []const u8, k: plug.Kept, state: ?[]const u8) ExportError!?[]const u8 {
        const c = &w.report.counts;
        const r = &d.plugin;
        const name = r.name.slice();
        const kd = parseDev(w.ar, k.device) orelse {
            try w.line("\"{s}\": {s}'s Live device is unreadable; written from its settings", .{ t.name.slice(), name });
            return null;
        };
        const unchanged = std.mem.eql(u8, k.state, r.state_path.slice());
        var ub: [64]u8 = undefined;
        switch (kd.format) {
            .vst3, .au => {
                const same = (kd.format == .vst3) == (r.format == .vst3) and std.mem.eql(u8, plug.uid(&kd, &ub), r.uid.slice());
                if (!same) return null; // the device holds another plug-in now
            },
            .vst2 => if (!unchanged) {
                try w.line("\"{s}\": {s} (a VST2 in the set, played by its {t}) changed here: written as the {t}; its VST2 automation is not exported", .{ t.name.slice(), name, r.format, r.format });
                return null;
            },
            .none => return null,
        }
        var x = k.device;
        // the state, when it changed here
        if (!unchanged and kd.format != .vst2) {
            if (state) |st_bytes| switch (kd.format) {
                .vst3 => if (plug.splitVst3State(w.ar, st_bytes)) |st| {
                    x = try setInner(w.ar, x, "ProcessorState", try hexLines(w.ar, st.comp));
                    x = try setInner(w.ar, x, "ControllerState", try hexLines(w.ar, st.ctrl));
                } else |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        c.plugin_state_errors += 1;
                        try w.line("\"{s}\": {s}'s saved state is not a JUCE VST3 state; written with the settings of the set it came from", .{ t.name.slice(), name });
                    },
                },
                .au => x = try setInner(w.ar, x, "Buffer", try hexLines(w.ar, st_bytes)),
                else => {},
            } else if (r.state_path.len > 0) {
                c.plugin_state_errors += 1;
                try w.line("\"{s}\": state of {s} not found ({s}); written with the settings of the set it came from", .{ t.name.slice(), name, r.state_path.slice() });
            }
        }
        if (kd.format != .vst2 and (kd.proc_hex.len > 0 or kd.ctrl_hex.len > 0 or kd.buffer_hex.len > 0 or state != null)) c.plugin_states += 1;
        // fresh pointee ids, the device's index, its on/off
        var map: std.StringHashMapUnmanaged(u64) = .empty;
        x = try w.renumber(x, &map);
        x = try setRootId(w.ar, x, ids);
        // lanes → envelopes on the parameter list's targets (entries added where Live had none)
        const lanes = try w.deviceLanes(t, d.id);
        // an automated switch: the envelope decides (the import kept the device on), the stored
        // switch stays as Live had it
        var on_lane = false;
        for (lanes) |l| on_lane = on_lane or l.addr.param == P.params.device_on;
        if (!on_lane) x = try setOn(w.ar, x, !d.bypass);
        var extra: std.ArrayList(u8) = .empty;
        var n_list = kd.params.items.len;
        for (lanes) |l| {
            var target: ?u64 = null;
            if (l.addr.param == P.params.device_on) {
                target = map.get(kd.on_target);
            } else for (kd.params.items) |pp| if (pp.id == l.addr.param and pp.target.len > 0) {
                target = map.get(pp.target);
                break;
            };
            if (target == null and l.addr.param != P.params.device_on) {
                target = w.next_id;
                try extra.append(w.ar, '\n');
                try extra.appendSlice(w.ar, try w.paramEntry(n_list, l.addr.param, firstValue(t, l.id)));
                n_list += 1;
            }
            if (target) |tg| try w.pluginEnvelope(t, l, tg) else try w.line("\"{s}\": {s}'s on/off automation has no target in its Live device; not exported", .{ t.name.slice(), name });
        }
        if (extra.items.len > 0) x = try appendParams(w.ar, x, extra.items);
        // envelopes the import kept as they were
        for (k.envs) |e| {
            const pid = attrAfter(e, "<PointeeId Value=\"") orelse continue;
            const tg = map.get(pid) orelse continue;
            var ex = try replaceFirst(w.ar, e, try w.str("<PointeeId Value=\"{s}\"", .{pid}), try w.str("<PointeeId Value=\"{d}\"", .{tg}));
            ex = try setRootId(w.ar, ex, try w.str("{d}", .{w.n_envs}));
            try w.addEnvelope(ex);
            c.kept_envelopes += 1;
        }
        c.plugins += 1;
        c.kept_devices += 1;
        return x;
    }

    /// Every pointee id in `x` (automation/modulation targets, pointees) → a fresh one, `map` =
    /// old id text → new id; `PointeeId` references inside follow.
    fn renumber(w: *W, x: []const u8, map: *std.StringHashMapUnmanaged(u64)) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(w.ar, x.len + 64);
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, x, i, '<')) |lt| {
            var e = lt + 1;
            while (e < x.len and x[e] != ' ' and x[e] != '>' and x[e] != '/' and x[e] != '\t' and x[e] != '\n') e += 1;
            const tag = x[lt + 1 .. e];
            const gt = std.mem.indexOfScalarPos(u8, x, e, '>') orelse break;
            if (isPointee(tag)) if (std.mem.indexOf(u8, x[e..gt], " Id=\"")) |rel| {
                const vs = e + rel + 5;
                if (std.mem.indexOfScalarPos(u8, x, vs, '"')) |ve| if (ve < gt) {
                    const old = x[vs..ve];
                    const gop = try map.getOrPut(w.ar, old);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = w.next_id;
                        w.next_id += 1;
                    }
                    try out.appendSlice(w.ar, x[i..vs]);
                    try out.print(w.ar, "{d}", .{gop.value_ptr.*});
                    i = ve;
                    continue;
                };
            };
            try out.appendSlice(w.ar, x[i .. gt + 1]);
            i = gt + 1;
        }
        try out.appendSlice(w.ar, x[i..]);
        // references to the device's own pointees
        var y: std.ArrayList(u8) = .empty;
        const key = "<PointeeId Value=\"";
        i = 0;
        while (std.mem.indexOfPos(u8, out.items, i, key)) |a| {
            const vs = a + key.len;
            const ve = std.mem.indexOfScalarPos(u8, out.items, vs, '"') orelse break;
            try y.appendSlice(w.ar, out.items[i..vs]);
            if (map.get(out.items[vs..ve])) |n| try y.print(w.ar, "{d}", .{n}) else try y.appendSlice(w.ar, out.items[vs..ve]);
            i = ve;
        }
        try y.appendSlice(w.ar, out.items[i..]);
        return y.items;
    }

    fn addEnvelope(w: *W, xml: []const u8) !void {
        if (w.envs.items.len > 0) try w.envs.append(w.ar, '\n');
        try w.envs.appendSlice(w.ar, xml);
        w.n_envs += 1;
    }

    /// D130: automation lane `l` of track `t` as a Live envelope on pointee `target`. Values are
    /// normalised (as Live stores plug-in parameters); on/off is BoolEvents (≥ 0.5 = on). The
    /// first point's value is the default event; points one tick apart (how the import keeps
    /// Live's steps, two events at one time, in order) are written at one time again. Curved and
    /// stepped segments become straight events that follow them.
    fn pluginEnvelope(w: *W, t: *const P.Track, l: P.AutoLane, target: u64) ExportError!void {
        const pts = try sortedPoints(w.ar, t, l.id);
        if (pts.len == 0) return;
        try w.lanes_done.put(w.ar, l.id, {});
        w.report.counts.plugin_envelopes += 1;
        var ev: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        const on = l.addr.param == P.params.device_on;
        if (on) {
            var cur = pts[0].value >= 0.5;
            try ev.print(w.ar, "<BoolEvent Id=\"0\" Time=\"" ++ default_event ++ "\" Value=\"{s}\" />", .{boolean(cur)});
            n = 1;
            for (pts[1..]) |pt| {
                const v = pt.value >= 0.5;
                if (v == cur) continue;
                cur = v;
                try ev.print(w.ar, "\n<BoolEvent Id=\"{d}\" Time=\"{s}\" Value=\"{s}\" />", .{ n, try w.num(@as(f64, @floatFromInt(pt.tick)) / tpq), boolean(v) });
                n += 1;
            }
        } else {
            try ev.print(w.ar, "<FloatEvent Id=\"0\" Time=\"" ++ default_event ++ "\" Value=\"{s}\" />", .{try w.fnum(pts[0].value)});
            n = 1;
            var prev_tick = pts[0].tick;
            var prev_beat = @as(f64, @floatFromInt(@max(pts[0].tick, 0))) / tpq;
            try ev.print(w.ar, "\n<FloatEvent Id=\"{d}\" Time=\"{s}\" Value=\"{s}\" />", .{ n, try w.num(prev_beat), try w.fnum(pts[0].value) });
            n += 1;
            var prev_v = pts[0].value;
            for (pts[1..]) |pt| {
                const beat = if (pt.tick - prev_tick == 1) prev_beat else @as(f64, @floatFromInt(pt.tick)) / tpq;
                // the segment ending at this point, when it is not a straight line
                const straight = pt.shape == .curve and pt.bend == 0;
                if (!straight and beat > prev_beat) {
                    const steps: usize = 16;
                    for (1..steps) |si| {
                        const u: f32 = @as(f32, @floatFromInt(si)) / @as(f32, @floatFromInt(steps));
                        const v = auto_takes.segment(prev_v, pt.value, u, pt.bend, pt.shape);
                        const b = prev_beat + (beat - prev_beat) * u;
                        if (pt.shape == .hold or pt.shape == .step) {
                            // a jump: hold the value, then jump at the same time
                            const before = auto_takes.segment(prev_v, pt.value, u - 1.0 / @as(f32, @floatFromInt(steps)), pt.bend, pt.shape);
                            if (before == v) continue;
                            try ev.print(w.ar, "\n<FloatEvent Id=\"{d}\" Time=\"{s}\" Value=\"{s}\" />", .{ n, try w.num(b), try w.fnum(before) });
                            n += 1;
                        }
                        try ev.print(w.ar, "\n<FloatEvent Id=\"{d}\" Time=\"{s}\" Value=\"{s}\" />", .{ n, try w.num(b), try w.fnum(v) });
                        n += 1;
                    }
                    if (pt.shape == .hold or pt.shape == .step) {
                        const before = auto_takes.segment(prev_v, pt.value, 1.0 - 1.0 / @as(f32, @floatFromInt(steps)), pt.bend, pt.shape);
                        if (before != pt.value) {
                            try ev.print(w.ar, "\n<FloatEvent Id=\"{d}\" Time=\"{s}\" Value=\"{s}\" />", .{ n, try w.num(beat), try w.fnum(before) });
                            n += 1;
                        }
                    }
                }
                try ev.print(w.ar, "\n<FloatEvent Id=\"{d}\" Time=\"{s}\" Value=\"{s}\" />", .{ n, try w.num(beat), try w.fnum(pt.value) });
                n += 1;
                prev_tick = pt.tick;
                prev_beat = beat;
                prev_v = pt.value;
            }
        }
        try w.addEnvelope(try fill(w.ar, envelope_xml, &.{
            .{ "ID", try w.str("{d}", .{w.n_envs}) },
            .{ "TARGET", try w.str("{d}", .{target}) },
        }, &.{.{ "EVENTS", ev.items }}, 0));
    }

    /// A normalised value as Live writes it (the f32's shortest decimal).
    fn fnum(w: *W, v: f32) ![]const u8 {
        const x = std.math.clamp(v, 0, 1);
        if (x == @round(x)) return w.str("{d}", .{@as(i64, @intFromFloat(x))});
        return w.str("{d}", .{x});
    }

    /// D130: a frozen track's frozen audio as a take-lane clip ("" = not frozen, or a MIDI track,
    /// whose lanes hold MIDI). The media starts at `freeze.start` (before 0: the clip starts at
    /// 0, further into the file).
    fn freezeClip(w: *W, t: *const P.Track, take: usize) ExportError![]const u8 {
        const fz = t.freeze;
        if (fz.media == 0) return "";
        if (t.kind != .audio) {
            try w.line("\"{s}\": frozen MIDI track written unfrozen (Live plays its instrument); its frozen audio is not in the set", .{t.name.slice()});
            return "";
        }
        const m = w.p.findMedia(fz.media) orelse {
            try w.line("\"{s}\": frozen, but its frozen audio is not in the project; written unfrozen", .{t.name.slice()});
            return "";
        };
        const rate = if (m.sample_rate > 0) m.sample_rate else 48_000;
        const k = std.math.clamp(w.p.tempo_bpm, 20, 999) / 60.0;
        var start = fz.start;
        var offset: u64 = 0;
        if (start < 0) {
            offset = @intFromFloat(@round(@as(f64, @floatFromInt(-start)) / tpq / k * rate));
            start = 0;
        }
        if (offset >= m.frames) return "";
        const secs = @as(f64, @floatFromInt(m.frames - offset)) / rate;
        const cl: P.Clip = .{ .id = 0, .name = t.name, .media = fz.media, .start = start, .length = @max(1, time.quarters(secs * k)), .offset = offset };
        const xml = try w.audioClip(t, &cl, 0, take);
        if (xml.len == 0) return "";
        w.report.counts.audio_clips -= 1;
        w.report.counts.frozen_tracks += 1;
        try w.line("\"{s}\": frozen here; written unfrozen (Live plays its devices), its frozen audio on the take lane \"3DAW freeze\"", .{t.name.slice()});
        return xml;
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
            try w.lanes_done.put(w.ar, l.id, {});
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
            try w.lanes_done.put(w.ar, l.id, {});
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

// ---------------------------------------------------------------- D130 helpers

/// Elements whose `Id` is in the set-wide pointee space (as `scripts/als_templates.py` decides).
fn isPointee(tag: []const u8) bool {
    return std.mem.endsWith(u8, tag, "Target") or std.mem.eql(u8, tag, "Pointee") or std.mem.startsWith(u8, tag, "ControllerTargets.");
}

/// The template id N of the device's own `On/AutomationTarget Id="{{@N}}"`.
fn onTargetId(t: []const u8) ?u64 {
    const on = std.mem.indexOf(u8, t, "<On>") orelse return null;
    const key = "<AutomationTarget Id=\"{{@";
    const a = (std.mem.indexOfPos(u8, t, on, key) orelse return null) + key.len;
    const b = std.mem.indexOfPos(u8, t, a, "}}") orelse return null;
    return std.fmt.parseInt(u64, t[a..b], 10) catch null;
}

/// The device element `x` (a kept one) parsed as the import parses devices; null if malformed.
fn parseDev(ar: std.mem.Allocator, x: []const u8) ?plug.DevX {
    var xml: als.Xml = .{ .src = x };
    var stack: std.ArrayList([]const u8) = .empty;
    var d: plug.DevX = .{ .tag = "" };
    while (true) {
        const ev = xml.next() catch return null;
        switch (ev) {
            .eof => break,
            .open => |t| {
                stack.append(ar, t.name) catch return null;
                if (stack.items.len == 1) {
                    d = .{ .tag = t.name, .raw = x };
                    continue;
                }
                const rel = stack.items[1..];
                plug.field(&d, rel, t.attr("Value"), xml.text());
                plug.paramField(ar, &d, rel, t.attr("Value"), t.attr("Id")) catch return null;
            },
            .close => {
                if (stack.items.len == 0) return null;
                _ = stack.pop();
            },
        }
    }
    return if (d.tag.len > 0) d else null;
}

/// The value of the first `key…"` in `x` (`key` ends with the opening quote).
fn attrAfter(x: []const u8, key: []const u8) ?[]const u8 {
    const a = (std.mem.indexOf(u8, x, key) orelse return null) + key.len;
    const b = std.mem.indexOfScalarPos(u8, x, a, '"') orelse return null;
    return x[a..b];
}

fn replaceFirst(a: std.mem.Allocator, x: []const u8, old: []const u8, new: []const u8) ![]const u8 {
    const i = std.mem.indexOf(u8, x, old) orelse return x;
    return std.mem.concat(a, u8, &.{ x[0..i], new, x[i + old.len ..] });
}

/// The root element's `Id` attribute set to `id`.
fn setRootId(a: std.mem.Allocator, x: []const u8, id: []const u8) ![]const u8 {
    const gt = std.mem.indexOfScalar(u8, x, '>') orelse return x;
    const at = std.mem.indexOf(u8, x[0..gt], " Id=\"") orelse return x;
    const vs = at + 5;
    const ve = std.mem.indexOfScalarPos(u8, x, vs, '"') orelse return x;
    return std.mem.concat(a, u8, &.{ x[0..vs], id, x[ve..] });
}

/// The device's own on/off (`On/Manual`, the first `On` element: it comes before the
/// plug-in description).
fn setOn(a: std.mem.Allocator, x: []const u8, on: bool) ![]const u8 {
    const o = std.mem.indexOf(u8, x, "<On>") orelse return x;
    const key = "<Manual Value=\"";
    const vs = (std.mem.indexOfPos(u8, x, o, key) orelse return x) + key.len;
    const ve = std.mem.indexOfScalarPos(u8, x, vs, '"') orelse return x;
    return std.mem.concat(a, u8, &.{ x[0..vs], if (on) "true" else "false", x[ve..] });
}

/// The text inside the first `<tag>…</tag>` (or `<tag />`) replaced by `inner` (hex lines).
fn setInner(a: std.mem.Allocator, x: []const u8, comptime tag: []const u8, inner: []const u8) ![]const u8 {
    const open = "<" ++ tag ++ ">";
    if (std.mem.indexOf(u8, x, open)) |s| {
        const e = std.mem.indexOfPos(u8, x, s, "</" ++ tag ++ ">") orelse return x;
        return std.mem.concat(a, u8, &.{ x[0 .. s + open.len], "\n", inner, "\n", x[e..] });
    }
    const empty = "<" ++ tag ++ " />";
    const s = std.mem.indexOf(u8, x, empty) orelse return x;
    return std.mem.concat(a, u8, &.{ x[0..s], open, "\n", inner, "\n</" ++ tag ++ ">", x[s + empty.len ..] });
}

/// `entries` added at the end of the device's `ParameterList`.
fn appendParams(a: std.mem.Allocator, x: []const u8, entries: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, x, "</ParameterList>")) |e| return std.mem.concat(a, u8, &.{ x[0..e], entries[1..], "\n", x[e..] });
    if (std.mem.indexOf(u8, x, "<ParameterList />")) |s| return std.mem.concat(a, u8, &.{ x[0..s], "<ParameterList>\n", entries[1..], "\n</ParameterList>", x[s + "<ParameterList />".len ..] });
    return x;
}

/// Lane `lane`'s points in time order.
fn sortedPoints(a: std.mem.Allocator, t: *const P.Track, lane: core.Id) ![]P.AutoPoint {
    var out: std.ArrayList(P.AutoPoint) = .empty;
    for (t.auto_points.items) |pt| if (pt.lane == lane) try out.append(a, pt);
    std.mem.sort(P.AutoPoint, out.items, {}, struct {
        fn lt(_: void, x: P.AutoPoint, y: P.AutoPoint) bool {
            return x.tick < y.tick;
        }
    }.lt);
    return out.items;
}

/// The value of lane `lane` before its first point moves (Live's parameter value).
fn firstValue(t: *const P.Track, lane: core.Id) f32 {
    var best: ?P.AutoPoint = null;
    for (t.auto_points.items) |pt| if (pt.lane == lane and (best == null or pt.tick < best.?.tick)) {
        best = pt;
    };
    return if (best) |b| b.value else 0;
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

// ---------------------------------------------------------------- D130 tests

/// Every `<tag …>…</tag>` element (top-level occurrences, in order) of `xml`.
fn elementsOf(a: std.mem.Allocator, xml: []const u8, comptime tag: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    const open = "<" ++ tag ++ " ";
    const close = "</" ++ tag ++ ">";
    while (std.mem.indexOfPos(u8, xml, i, open)) |s| {
        const e = std.mem.indexOfPos(u8, xml, s, close) orelse break;
        try out.append(a, xml[s .. e + close.len]);
        i = e + close.len;
    }
    return out.items;
}

/// A device / envelope element as comparable text: one line per element (path, attributes,
/// trimmed text), pointee ids replaced by their order of first appearance in `ids` (shared, so
/// envelopes name the device targets they automate), event and list ids dropped, event values
/// compared as f32 (Live's precision).
fn canon(a: std.mem.Allocator, x: []const u8, ids: *std.StringHashMapUnmanaged(usize)) ![]const u8 {
    var xml: als.Xml = .{ .src = x };
    var out: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    var skip: usize = 0; // inside an envelope's view state (Live's editor, not the automation)
    // an envelope's default event (the value before its first breakpoint) is dropped when a
    // breakpoint at or before beat 0 follows: Live never plays it (the import drops it too)
    var held: ?[]const u8 = null;
    while (true) switch (try xml.next()) {
        .eof => break,
        .close => {
            if (skip == depth) skip = 0;
            depth -= 1;
        },
        .open => |t| {
            depth += 1;
            if (skip == 0 and std.mem.eql(u8, t.name, "AutomationTransformViewState")) skip = depth;
            if (skip != 0) continue;
            for (0..depth) |_| try out.append(a, ' ');
            try out.appendSlice(a, t.name);
            const ev = std.mem.endsWith(u8, t.name, "Event");
            inline for (.{ "Id", "Value", "Time" }) |k| if (t.attr(k)) |v| {
                if (std.mem.eql(u8, k, "Id")) {
                    if (isPointee(t.name)) {
                        const g = try ids.getOrPut(a, v);
                        if (!g.found_existing) g.value_ptr.* = ids.count() - 1;
                        try out.print(a, " Id=#{d}", .{g.value_ptr.*});
                    } // other Ids: list positions Live renumbers
                } else if (std.mem.eql(u8, t.name, "PointeeId")) {
                    if (ids.get(v)) |n| try out.print(a, " ->#{d}", .{n}) else try out.print(a, " ->?{s}", .{v});
                } else if (ev) {
                    const f = std.fmt.parseFloat(f64, v) catch 0;
                    if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "false")) try out.print(a, " {s}={s}", .{ k, v }) else try out.print(a, " {s}={d}", .{ k, @as(f32, @floatCast(f)) });
                } else try out.print(a, " {s}={s}", .{ k, v });
            };
            const txt = std.mem.trim(u8, xml.text(), " \t\r\n");
            if (txt.len > 0) {
                try out.append(a, ' ');
                for (txt) |ch| if (!std.ascii.isWhitespace(ch)) try out.append(a, ch);
            }
            try out.append(a, '\n');
            if (ev) {
                const tm = std.fmt.parseFloat(f64, t.attr("Time") orelse "0") catch 0;
                const line_start = std.mem.lastIndexOfScalar(u8, out.items[0 .. out.items.len - 1], '\n').? + 1;
                if (tm < -1e7) {
                    // kept: it is the value at the start
                    held = try std.mem.replaceOwned(u8, a, out.items[line_start..], "Time=-63072000", "Time=0");
                    out.shrinkRetainingCapacity(line_start);
                } else if (held) |h| {
                    if (tm > 0) {
                        const this = try a.dupe(u8, out.items[line_start..]);
                        out.shrinkRetainingCapacity(line_start);
                        try out.appendSlice(a, h);
                        try out.appendSlice(a, this);
                    }
                    held = null;
                }
            } else if (held) |h| {
                try out.appendSlice(a, h); // a default event with nothing after it
                held = null;
            }
        },
    };
    return out.items;
}

/// Envelopes as canonical text, sorted (Live does not care about their order).
fn canonEnvs(a: std.mem.Allocator, xml: []const u8, ids: *std.StringHashMapUnmanaged(usize)) ![][]const u8 {
    const es = try elementsOf(a, xml, "AutomationEnvelope");
    const out = try a.alloc([]const u8, es.len);
    for (es, out) |e, *o| o.* = try canon(a, e, ids);
    std.mem.sort([]const u8, out, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out;
}

/// The plug-in devices and envelopes of `x` and `y` are equivalent (`canon`).
fn expectSamePlugins(a: std.mem.Allocator, x: []const u8, y: []const u8) !void {
    var ix: std.StringHashMapUnmanaged(usize) = .empty;
    var iy: std.StringHashMapUnmanaged(usize) = .empty;
    inline for (.{ "PluginDevice", "AuPluginDevice" }) |tag| {
        const dx = try elementsOf(a, x, tag);
        const dy = try elementsOf(a, y, tag);
        try testing.expectEqual(dx.len, dy.len);
        for (dx, dy) |ex, ey| try testing.expectEqualStrings(try canon(a, ex, &ix), try canon(a, ey, &iy));
    }
    const ex = try canonEnvs(a, x, &ix);
    const ey = try canonEnvs(a, y, &iy);
    try testing.expectEqual(ex.len, ey.len);
    for (ex, ey) |p, q| try testing.expectEqualStrings(p, q);
}

const d130_set =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<Ableton Creator="t"><LiveSet><NextPointeeId Value="100"/><Tracks><AudioTrack Id="1"><Name><EffectiveName Value="Fx"/></Name><DeviceChain><DeviceChain><Devices>
    \\<PluginDevice Id="0"><LomId Value="0"/><IsExpanded Value="true"/><On><LomId Value="0"/><Manual Value="false"/><AutomationTarget Id="40"><LockEnvelope Value="0"/></AutomationTarget></On><Pointee Id="39"/><UserName Value="My Shaper"/>
    \\  <PluginDesc><Vst3PluginInfo Id="0"><WinPosX Value="253"/><Preset><Vst3Preset Id="0"><Uid><Fields.0 Value="1"/><Fields.1 Value="2"/><Fields.2 Value="3"/><Fields.3 Value="-4"/></Uid><DeviceType Value="2"/>
    \\  <ProcessorState>0A0B0C</ProcessorState><ControllerState>0D</ControllerState><Name Value="My Preset"/></Vst3Preset></Preset><Name Value="Shaper"/><DeviceType Value="2"/></Vst3PluginInfo></PluginDesc>
    \\  <ParameterList>
    \\    <PluginFloatParameter Id="0"><ParameterName Value="Cutoff"/><ParameterId Value="1982"/><VisualIndex Value="0"/><ParameterValue><Manual Value="0.3"/><AutomationTarget Id="41"><LockEnvelope Value="0"/></AutomationTarget><ModulationTarget Id="91"/></ParameterValue></PluginFloatParameter>
    \\    <PluginEnumParameter Id="1"><ParameterName Value="Mode"/><ParameterId Value="7"/><ParameterValue><Manual Value="1"/><AutomationTarget Id="42"/></ParameterValue></PluginEnumParameter>
    \\    <PluginFloatParameter Id="2"><ParameterName Value=""/><ParameterId Value="-1"/><ParameterValue><Manual Value="0"/><AutomationTarget Id="47"/></ParameterValue></PluginFloatParameter>
    \\  </ParameterList></PluginDevice>
    \\<AuPluginDevice Id="1"><On><Manual Value="true"/><AutomationTarget Id="46"/></On><PluginDesc><AuPluginInfo><Name Value="Box"/><Manufacturer Value="Acme"/>
    \\  <ComponentType Value="1635083896"/><ComponentSubType Value="1684368505"/><ComponentManufacturer Value="1634758764"/><Preset><AuPreset><Buffer>3C706C6973742F3E</Buffer></AuPreset></Preset></AuPluginInfo></PluginDesc>
    \\  <ParameterList><PluginFloatParameter Id="0"><ParameterName Value="Mix"/><ParameterId Value="-2"/><ParameterValue><Manual Value="1"/><AutomationTarget Id="43"/></ParameterValue></PluginFloatParameter></ParameterList></AuPluginDevice>
    \\<PluginDevice Id="2"><On><Manual Value="true"/><AutomationTarget Id="45"/></On><PluginDesc><VstPluginInfo><PlugName Value="Twin"/><Preset><VstPreset><ParameterCount Value="2"/><Buffer>68656C6C6F</Buffer></VstPreset></Preset></VstPluginInfo></PluginDesc>
    \\  <ParameterList><PluginFloatParameter Id="0"><ParameterName Value="Width"/><ParameterId Value="3"/><ParameterValue><Manual Value="1"/><AutomationTarget Id="44"/></ParameterValue></PluginFloatParameter></ParameterList></PluginDevice>
    \\</Devices></DeviceChain></DeviceChain>
    \\<AutomationEnvelopes><Envelopes>
    \\<AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="40"/></EnvelopeTarget><Automation><Events>
    \\<BoolEvent Id="1" Time="-63072000" Value="false"/><BoolEvent Id="2" Time="4" Value="true"/><BoolEvent Id="3" Time="8" Value="false"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="1"><EnvelopeTarget><PointeeId Value="41"/></EnvelopeTarget><Automation><Events>
    \\<FloatEvent Id="1" Time="-63072000" Value="0.5"/><FloatEvent Id="2" Time="0" Value="0.2"/><FloatEvent Id="3" Time="4" Value="0.9"/><FloatEvent Id="4" Time="4" Value="0.2089552283"/><FloatEvent Id="5" Time="5.5" Value="1"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="2"><EnvelopeTarget><PointeeId Value="43"/></EnvelopeTarget><Automation><Events>
    \\<FloatEvent Id="1" Time="-63072000" Value="1"/><FloatEvent Id="2" Time="2" Value="0.25"/><FloatEvent Id="3" Time="2" Value="0.75"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="3"><EnvelopeTarget><PointeeId Value="44"/></EnvelopeTarget><Automation><Events>
    \\<FloatEvent Id="1" Time="-63072000" Value="0"/><FloatEvent Id="2" Time="1" Value="1"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="4"><EnvelopeTarget><PointeeId Value="45"/></EnvelopeTarget><Automation><Events>
    \\<BoolEvent Id="1" Time="-63072000" Value="true"/><BoolEvent Id="2" Time="16" Value="false"/></Events></Automation></AutomationEnvelope>
    \\</Envelopes></AutomationEnvelopes></AudioTrack></Tracks>
    \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/><AutomationTarget Id="77"/></Tempo></Mixer>
    \\<DeviceChain><Devices><AuPluginDevice Id="3"><On><Manual Value="true"/><AutomationTarget Id="51"/></On><PluginDesc><AuPluginInfo><Name Value="Lim"/>
    \\  <ComponentType Value="1635083896"/><ComponentSubType Value="1819112562"/><ComponentManufacturer Value="1634758764"/></AuPluginInfo></PluginDesc>
    \\  <ParameterList><PluginFloatParameter Id="0"><ParameterName Value="Ceiling"/><ParameterId Value="0"/><ParameterValue><Manual Value="0.5"/><AutomationTarget Id="50"/></ParameterValue></PluginFloatParameter></ParameterList></AuPluginDevice>
    \\</Devices></DeviceChain></DeviceChain>
    \\<AutomationEnvelopes><Envelopes><AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="50"/></EnvelopeTarget><Automation><Events>
    \\<FloatEvent Id="1" Time="-63072000" Value="0.5"/><FloatEvent Id="2" Time="8" Value="0.1"/></Events></Automation></AutomationEnvelope></Envelopes></AutomationEnvelopes>
    \\</MainTrack></LiveSet></Ableton>
;
const d130_twin = [_]als.Installed{.{ .format = .vst3, .uid = "0000000A0000000B0000000C0000000D", .name = "Twin" }};

/// Import `xml` (keeping states and kept devices in memory) and render it back.
fn d130RoundTrip(a: std.mem.Allocator, xml: []const u8) !struct { als.Result, Rendered } {
    var r = try als.importAlsBytes(testing.allocator, testing.io, xml, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only, .installed = &d130_twin, .keep_states = true });
    errdefer r.deinit(testing.allocator);
    const ms = try a.create(MemStates);
    ms.* = .{ .items = r.report.states };
    const out = try render(testing.allocator, &r.project, .{ .ctx = ms, .state = MemStates.get });
    return .{ r, out };
}

test "D130: plug-ins imported from a set go back as Live stored them, with their automation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt = try d130RoundTrip(a, d130_set);
    defer rt[0].deinit(testing.allocator);
    defer testing.allocator.free(rt[1].xml);
    defer rt[1].report.deinit();
    const c = rt[1].report.counts;
    try testing.expectEqual(@as(usize, 4), c.kept_devices); // Shaper, Box, Twin (as the VST2), Lim
    try testing.expectEqual(@as(usize, 5), c.plugin_envelopes); // Shaper on/off + Cutoff, Box Mix, Twin on/off, Lim Ceiling
    try testing.expectEqual(@as(usize, 1), c.kept_envelopes); // Twin's Width (a VST2 index)
    try testing.expectEqual(@as(usize, 0), c.automation_lanes); // nothing reported lost
    // the same devices (identity, preset, parameter list, switch) and envelopes, ids aside
    try expectSamePlugins(a, d130_set, rt[1].xml);
    // ids are fresh and below NextPointeeId
    try testing.expect(std.mem.indexOf(u8, rt[1].xml, "<AutomationTarget Id=\"41\"") == null);
    // and the set imports again to the same lanes
    var back = try als.importAlsBytes(testing.allocator, testing.io, rt[1].xml, "/nope/b.als", "/nope/b.3daw", .{ .media = .locate_only, .installed = &d130_twin, .keep_states = true });
    defer back.deinit(testing.allocator);
    const t0 = &rt[0].project.tracks.items[0];
    const t1 = &back.project.tracks.items[0];
    try testing.expectEqual(t0.auto_lanes.items.len, t1.auto_lanes.items.len);
    for (t0.auto_lanes.items, t1.auto_lanes.items) |l0, l1| {
        try testing.expectEqual(l0.addr.param, l1.addr.param);
        const p0 = try sortedPoints(a, t0, l0.id);
        const p1 = try sortedPoints(a, t1, l1.id);
        try testing.expectEqual(p0.len, p1.len);
        for (p0, p1) |x, y| {
            try testing.expectEqual(x.tick, y.tick);
            try testing.expectApproxEqAbs(x.value, y.value, 1e-6);
        }
    }
    // a second trip changes nothing
    var ms2: MemStates = .{ .items = back.report.states };
    var again = try render(testing.allocator, &back.project, .{ .ctx = &ms2, .state = MemStates.get });
    defer testing.allocator.free(again.xml);
    defer again.report.deinit();
    try expectSamePlugins(a, rt[1].xml, again.xml);
}

test "D130: a changed plug-in writes its new state; a changed VST2 twin goes as the twin; switch and new lanes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try als.importAlsBytes(testing.allocator, testing.io, d130_set, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only, .installed = &d130_twin, .keep_states = true });
    defer r.deinit(testing.allocator);
    const p = &r.project;
    const t = &p.tracks.items[0];
    const sh = t.devices.items[0].id;
    const box = t.devices.items[1].id;
    const tw = t.devices.items[2].id;
    // new settings for Shaper and Twin (as the host saves them), Box switched off, a new lane on Box
    const new_v3 = try plug.juceVst3State(a, "NEW", "C");
    var states: std.ArrayList(als.KeptState) = .empty;
    try states.appendSlice(a, r.report.states);
    try states.append(a, .{ .path = "plugins/new.bin", .bytes = new_v3 });
    _ = try p.apply(testing.allocator, .{ .set_plugin_state = .{ .device = sh, .state_path = Name.from("plugins/new.bin") } });
    _ = try p.apply(testing.allocator, .{ .set_plugin_state = .{ .device = tw, .state_path = Name.from("plugins/new.bin") } });
    _ = try p.apply(testing.allocator, .{ .set_device_bypass = .{ .device = box, .on = true } });
    const lane = (try p.apply(testing.allocator, .{ .add_auto_lane = .{ .track = t.id, .addr = .{ .owner = box, .param = 99 } } })).created;
    const q = time.ticks_per_quarter;
    _ = try p.apply(testing.allocator, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 0.25 } });
    _ = try p.apply(testing.allocator, .{ .add_auto_point = .{ .lane = lane, .tick = 4 * q, .value = 0.75 } });
    var ms: MemStates = .{ .items = states.items };
    var out = try render(testing.allocator, p, .{ .ctx = &ms, .state = MemStates.get });
    defer testing.allocator.free(out.xml);
    defer out.report.deinit();
    const x = out.xml;
    try testing.expectEqual(@as(usize, 3), out.report.counts.kept_devices); // Twin now goes as the twin
    // Shaper: the new state, the rest as Live stored it (its preset name, window, user name)
    const devs = try elementsOf(a, x, "PluginDevice");
    try testing.expectEqual(@as(usize, 2), devs.len);
    try testing.expect(std.mem.indexOf(u8, devs[0], "4E4557") != null); // "NEW"
    try testing.expect(std.mem.indexOf(u8, devs[0], "0A0B0C") == null);
    try testing.expect(std.mem.indexOf(u8, devs[0], "<Name Value=\"My Preset\"") != null);
    try testing.expect(std.mem.indexOf(u8, devs[0], "<WinPosX Value=\"253\"") != null);
    // Twin: the VST3 it plays (class 0000000A…), its on/off envelope kept, the VST2 envelope not
    try testing.expect(std.mem.indexOf(u8, devs[1], "<Vst3PluginInfo") != null);
    try testing.expect(std.mem.indexOf(u8, devs[1], "<Fields.0 Value=\"10\"") != null);
    try testing.expect(std.mem.indexOf(u8, x, "Time=\"1\" Value=\"1\"") == null); // Width's envelope
    var found_line = false;
    for (out.report.lines) |l| found_line = found_line or std.mem.indexOf(u8, l, "VST2 automation is not exported") != null;
    try testing.expect(found_line);
    // Box: off, and parameter 99 added to its list, automated
    const box_x = (try elementsOf(a, x, "AuPluginDevice"))[0];
    try testing.expect(std.mem.indexOf(u8, box_x, "<Manual Value=\"false\"") != null);
    const pid = std.mem.indexOf(u8, box_x, "<ParameterId Value=\"99\"").?;
    const tgt = attrAfter(box_x[pid..], "<AutomationTarget Id=\"").?;
    const env_key = try std.fmt.allocPrint(a, "<PointeeId Value=\"{s}\"", .{tgt});
    try testing.expect(std.mem.indexOf(u8, x, env_key) != null);
    // re-import: the new lane is back on parameter 99, the switch is off
    var back = try als.importAlsBytes(testing.allocator, testing.io, x, "/nope/b.als", "/nope/b.3daw", .{ .media = .locate_only, .installed = &d130_twin });
    defer back.deinit(testing.allocator);
    const bt = &back.project.tracks.items[0];
    try testing.expect(bt.devices.items[1].bypass);
    var has99 = false;
    for (bt.auto_lanes.items) |l| has99 = has99 or (l.addr.owner == bt.devices.items[1].id and l.addr.param == 99);
    try testing.expect(has99);
}

test "D130: plug-ins made here get a parameter list for their automation; curves and holds become events" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const q = time.ticks_per_quarter;
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Synth bus") } })).created;
    const v3 = (try p.apply(gpa, .{ .add_plugin = .{ .track = t, .format = .vst3, .uid = Name.from("ABCDEF019182FAEB4361626C43474C33"), .name = Name.from("Shaper") } })).created;
    const au = (try p.apply(gpa, .{ .add_plugin = .{ .track = t, .format = .au, .uid = Name.from("aufx:dely:appl"), .name = Name.from("AUDelay") } })).created;
    const l1 = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = v3, .param = 0x80000001 } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = l1, .tick = q, .value = 0.1 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = l1, .tick = 2 * q, .value = 0.9 } });
    const hold = (try p.apply(gpa, .{ .add_auto_point = .{ .lane = l1, .tick = 4 * q, .value = 0.3 } })).created;
    _ = try p.apply(gpa, .{ .set_auto_shape = .{ .point = hold, .shape = .hold } });
    const l2 = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = au, .param = P.params.device_on } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = l2, .tick = 0, .value = 1 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = l2, .tick = 3 * q - 1, .value = 1 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = l2, .tick = 3 * q, .value = 0 } });
    var out = try render(gpa, &p, .{});
    defer gpa.free(out.xml);
    defer out.report.deinit();
    const x = out.xml;
    try testing.expectEqual(@as(usize, 2), out.report.counts.plugin_envelopes);
    try testing.expectEqual(@as(usize, 0), out.report.counts.automation_lanes);
    // the VST3's list holds parameter 0x80000001 (Live writes ids signed), its envelope aims at it
    const dev = (try elementsOf(a, x, "PluginDevice"))[0];
    const pid = std.mem.indexOf(u8, dev, "<ParameterId Value=\"-2147483647\"").?;
    const tgt = attrAfter(dev[pid..], "<AutomationTarget Id=\"").?;
    try testing.expectEqualStrings("0.1", attrAfter(dev[pid..], "<Manual Value=\"").?);
    const envs = try elementsOf(a, x, "AutomationEnvelope");
    try testing.expectEqual(@as(usize, 2), envs.len);
    try testing.expectEqualStrings(tgt, attrAfter(envs[0], "<PointeeId Value=\"").?);
    // default 0.1, 0.1 at beat 1, 0.9 at beat 2, held until beat 4, then 0.3
    try testing.expect(std.mem.indexOf(u8, envs[0], "Time=\"-63072000\" Value=\"0.1\"") != null);
    try testing.expect(std.mem.indexOf(u8, envs[0], "Time=\"1\" Value=\"0.1\"") != null);
    try testing.expect(std.mem.indexOf(u8, envs[0], "Time=\"2\" Value=\"0.9\"") != null);
    try testing.expect(std.mem.indexOf(u8, envs[0], "Time=\"4\" Value=\"0.9\"") != null);
    try testing.expect(std.mem.indexOf(u8, envs[0], "Time=\"4\" Value=\"0.3\"") != null);
    // the AU's switch: on, off at beat 3 (the point one tick before is the step's hold)
    const au_x = (try elementsOf(a, x, "AuPluginDevice"))[0];
    const on_t = attrAfter(au_x[std.mem.indexOf(u8, au_x, "<On>").?..], "<AutomationTarget Id=\"").?;
    try testing.expectEqualStrings(on_t, attrAfter(envs[1], "<PointeeId Value=\"").?);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, envs[1], "<BoolEvent "));
    try testing.expect(std.mem.indexOf(u8, envs[1], "Time=\"3\" Value=\"false\"") != null);
    // every pointee id is unique and below NextPointeeId
    const next = try std.fmt.parseInt(u64, attrAfter(x, "<NextPointeeId Value=\"").?, 10);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, x, i, "Target Id=\"")) |s| {
        const v = attrAfter(x[s..], "Target Id=\"").?;
        const n = try std.fmt.parseInt(u64, v, 10);
        try testing.expect(n < next);
        try testing.expect(!(try seen.getOrPut(a, n)).found_existing);
        i = s + 10;
    }
    // and it imports back to the same lanes
    var back = try als.importAlsBytes(gpa, testing.io, x, "/nope/b.als", "/nope/b.3daw", .{ .media = .locate_only });
    defer back.deinit(gpa);
    const bt = &back.project.tracks.items[0];
    try testing.expectEqual(@as(usize, 2), bt.auto_lanes.items.len);
    try testing.expectEqual(@as(u32, 0x80000001), bt.auto_lanes.items[0].addr.param);
}

test "D130: a frozen track goes unfrozen with its devices, its frozen audio on a take lane" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const q = time.ticks_per_quarter;
    _ = try p.addMedia(gpa, "media/0001-take.wav", 48000, 2, 480000);
    _ = try p.addMedia(gpa, "media/0002-Synth freeze.wav", 48000, 2, 96000 * 4);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Synth") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 8 * q } });
    _ = try p.apply(gpa, .{ .add_plugin = .{ .track = t, .format = .au, .uid = Name.from("aufx:dely:appl"), .name = Name.from("AUDelay") } });
    _ = try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Dry") } });
    _ = try p.apply(gpa, .{ .set_track_freeze = .{ .track = t, .media = 2, .start = 4 * q } });
    const refs = [_]MediaRef{ .{ .abs = "/p/media/0001-take.wav", .rel = "media/0001-take.wav", .exists = true }, .{ .abs = "/p/media/0002-Synth freeze.wav", .rel = "media/0002-Synth freeze.wav", .exists = true } };
    var out = try render(gpa, &p, .{ .media = &refs });
    defer gpa.free(out.xml);
    defer out.report.deinit();
    const x = out.xml;
    try testing.expectEqual(@as(usize, 1), out.report.counts.frozen_tracks);
    try testing.expectEqual(@as(usize, 1), out.report.counts.audio_clips); // the take, not the freeze
    const tracks = try elementsOf(a, x, "AudioTrack");
    try testing.expectEqual(@as(usize, 2), tracks.len);
    const fz = tracks[0];
    // never Live's frozen layout (a guessed one crashed Live): unfrozen, freeze sequencer empty
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, x, "<Freeze Value=\"true\""));
    const seq = fz[std.mem.indexOf(u8, fz, "<FreezeSequencer>").?..std.mem.indexOf(u8, fz, "</FreezeSequencer>").?];
    try testing.expect(std.mem.indexOf(u8, seq, "<AudioClip ") == null);
    // the devices and the main clip play; the frozen file sits on the take lane "3DAW freeze"
    try testing.expect(std.mem.indexOf(u8, fz, "<AuPluginDevice") != null);
    const lanes = fz[std.mem.indexOf(u8, fz, "<TakeLanes>").?..std.mem.lastIndexOf(u8, fz, "</TakeLanes>").?];
    try testing.expect(std.mem.indexOf(u8, lanes, "<Name Value=\"3DAW freeze\"") != null);
    const clip = (try elementsOf(a, lanes, "AudioClip"))[0];
    try testing.expect(std.mem.indexOf(u8, clip, "0002-Synth freeze.wav") != null);
    try testing.expectEqualStrings("4", attrAfter(clip, "<CurrentStart Value=\"").?);
    try testing.expectEqualStrings("20", attrAfter(clip, "<CurrentEnd Value=\"").?); // 8 s at 120 BPM
    // Live 12.2 refuses a sample's SourceContext with a <Value /> wrapper (the set is "corrupt")
    try testing.expect(std.mem.indexOf(u8, clip, "<SourceContext />") != null);
    var found = false;
    for (out.report.lines) |l| found = found or std.mem.indexOf(u8, l, "written unfrozen") != null;
    try testing.expect(found);
    // the set imports again: the take plays, the frozen audio comes back as a playlist
    var back = try als.importAlsBytes(gpa, testing.io, x, "/nope/b.als", "/nope/b.3daw", .{ .media = .locate_only });
    defer back.deinit(gpa);
    const bt = &back.project.tracks.items[0];
    try testing.expectEqual(@as(usize, 1), bt.playlists.items.len);
    var main_clips: usize = 0;
    for (bt.clips.items) |c| main_clips += @intFromBool(c.lane == P.none);
    try testing.expectEqual(@as(usize, 1), main_clips);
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

test "D155: track Width is 3DAW-only: reported as not exported, 100 % says nothing" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Wide") } })).created;
    _ = try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Plain") } });
    _ = try p.apply(gpa, .{ .set_track_width = .{ .track = t, .width = 1.5 } });
    var out = try render(gpa, &p, .{});
    defer gpa.free(out.xml);
    defer out.report.deinit();
    var n: usize = 0;
    for (out.report.lines) |l| if (std.mem.indexOf(u8, l, "Width") != null) {
        n += 1;
        try testing.expect(std.mem.indexOf(u8, l, "\"Wide\": Width 150% not exported") != null);
    };
    try testing.expectEqual(@as(usize, 1), n);
}
