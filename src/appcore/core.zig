//! The 3DAW app core shared by the desktop app (src/app) and the browser build (src/web)
//! (docs/arch/app-core.md). It holds the glue between the UI and the model/engine that does not
//! depend on the platform:
//!
//!   * the one exhaustive switch over `ui.Request` (`handle`): a new request variant fails to
//!     compile here, once, instead of compiling on one shell and breaking the other;
//!   * the UI status (`status`): meters with session state, live parameter values (rings),
//!     modulator values, gain reduction, reverb and analysis views, automation-record state;
//!   * transport + loop, groups / returns, automation recording (M3 touch/latch), recorded audio
//!     and MIDI takes, MIDI file import, parameter names / value text, the Session view (D75);
//!   * the EQ v2 analyzer controller (`eq_ctl.zig`) and automation recorder (`autorec.zig`).
//!
//! The shell (desktop `App`, web entry) owns the project, history, media store and engine and
//! gives the core pointers to them plus a `Host`: how an edit is applied (the desktop's is
//! collab-aware), how the engine is republished, messages, the clock, and every request only a
//! platform can answer (file import, ⌘K, sound previews, plugins, collaboration, clipboard,
//! looks, starting a recording). Each is a field of `Host.VTable`, so both shells must provide
//! all of them: a missing one is a compile error in that shell.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io_mod = @import("io");
const engine = @import("engine");
const ui = @import("ui");

pub const autorec = @import("autorec.zig");
pub const eq_ctl = @import("eq_ctl.zig");
pub const tune_ctl = @import("tune_ctl.zig");
pub const session = @import("session.zig");
pub const capture = @import("capture.zig");

const T = ui.types;
const P = core.project;
const Io = std.Io;

test {
    _ = autorec;
    _ = session;
    _ = capture;
}

const LiveTake = struct {
    track: core.Id,
    take: u32,
    /// Timeline sample of peak[0].
    start: i64,
    peak: std.ArrayList(f32) = .empty,
    rms: std.ArrayList(f32) = .empty,
    acc_n: u32 = 0,
    acc_peak: f32 = 0,
    acc_sq: f32 = 0,

    /// One engine block (any size: the device buffer, ≤ chunk_frames). The UI gets exactly one
    /// value per `chunk_frames` input frames, so the live clip grows at the transport's rate
    /// whatever the buffer (counting 128-frame blocks as 256 made it grow twice as fast).
    fn add(l: *LiveTake, gpa: std.mem.Allocator, b: engine.LivePeak) !void {
        if (b.pos < 0) { // compensation before the song start: those frames are dropped
            l.start = b.pos + b.n;
            return;
        }
        l.acc_n += b.n;
        l.acc_peak = @max(l.acc_peak, b.peak);
        l.acc_sq += b.sum_sq;
        if (l.acc_n >= engine.record.chunk_frames) {
            try l.peak.append(gpa, l.acc_peak);
            try l.rms.append(gpa, @sqrt(l.acc_sq / @as(f32, @floatFromInt(l.acc_n))));
            l.acc_n -= engine.record.chunk_frames;
            l.acc_peak = 0;
            l.acc_sq = 0;
        }
    }

    /// `sr` is the ENGINE's rate (the positions are engine samples), not the project's.
    fn view(l: *const LiveTake, bpm: f64, sr: f64) T.RecLive {
        return .{
            .track = l.track,
            .start = core.time.sampleToTick(@floatFromInt(@max(l.start, 0)), bpm, sr),
            .block_ticks = @as(f64, @floatFromInt(engine.record.chunk_frames)) / sr * bpm / 60.0 * @as(f64, @floatFromInt(core.time.ticks_per_quarter)),
            .peak = l.peak.items,
            .rms = l.rms.items,
        };
    }

    /// Right edge of the live clip (what the UI draws).
    fn end(l: *const LiveTake, bpm: f64, sr: f64) core.Tick {
        const v = l.view(bpm, sr);
        return v.start + @as(core.Tick, @intFromFloat(@as(f64, @floatFromInt(v.peak.len)) * v.block_ticks));
    }

    fn deinit(l: *LiveTake, gpa: std.mem.Allocator) void {
        l.peak.deinit(gpa);
        l.rms.deinit(gpa);
    }
};

pub const Host = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        // ---- model + engine
        /// One command as an undo step (`coalesce` 0 = new step, same key = merged), engine
        /// synced. The desktop's is collab-aware (shared session ops, drags streamed to peers).
        apply: *const fn (ctx: *anyopaque, cmd: core.Command, coalesce: u64) anyerror!P.Applied,
        /// A command in a group (one undo step per `group`); `sync` publishes to the engine now.
        applyGrouped: *const fn (ctx: *anyopaque, cmd: core.Command, group: u64, sync: bool) anyerror!P.Applied,
        /// Undo (`redo` false) or redo. Local shells use `Core.localHistoryStep`; the desktop's
        /// shared session undoes its own ops instead.
        history: *const fn (ctx: *anyopaque, redo: bool) anyerror!bool,
        /// Publish the project to the engine (`force`: even if the revision did not change).
        publish: *const fn (ctx: *anyopaque, force: bool) void,
        /// Status line (and log).
        say: *const fn (ctx: *anyopaque, sev: T.Severity, msg: []const u8) void,
        /// Monotonic clock, ns.
        now: *const fn (ctx: *anyopaque) i96,
        /// A recorded take's media, before its clip is added (desktop: shared with peers).
        takeMedia: *const fn (ctx: *anyopaque, media: *core.MediaId) anyerror!void,
        /// A take could not be committed (counted by the shell for tests / status).
        takeError: *const fn (ctx: *anyopaque) void,
        // ---- plugin parameters (desktop: the hosted instance; web: none)
        pluginDesc: *const fn (ctx: *anyopaque, device: core.Id, param: u32) ?T.ParamDesc,
        pluginText: *const fn (ctx: *anyopaque, device: core.Id, param: u32, value: f32, buf: []u8) ?[]const u8,
        pluginValue: *const fn (ctx: *anyopaque, device: core.Id, param: u32) ?f32,
        // ---- requests only the platform can answer
        /// R: reverse audio clips (desktop: a background render, then `Core.reverseClip`).
        reverse: *const fn (ctx: *anyopaque, clips: []const core.Id) anyerror!void,
        /// D173 ⌘J with audio in the range: render each audio track's clips over `range`
        /// (desktop: a background render), then `Core.consolidateApply`.
        consolidate: *const fn (ctx: *anyopaque, tracks: []const core.Id, range: core.arrange.Range) anyerror!void,
        /// Files dropped / injected (`ui.Request.import`).
        import: *const fn (ctx: *anyopaque, paths: []const []const u8, track: ?core.Id, at: core.Tick) anyerror!void,
        /// Native instruments: files dropped on a zone map / drum pad (`ui.Request.inst_sample`).
        instSample: *const fn (ctx: *anyopaque, device: core.Id, pad: ?u8, note: ?u8, start: ?u8, paths: []const []const u8) anyerror!void,
        /// ⌘K run (at = null) or drop onto the timeline.
        paletteRun: *const fn (ctx: *anyopaque, section: T.PaletteSection, key: u64, track: ?core.Id, at: ?core.Tick) anyerror!void,
        preview: *const fn (ctx: *anyopaque, key: ?u64) anyerror!void,
        /// plugin_param, open_plugin_editor, save_panel, dock_editor.
        plugin: *const fn (ctx: *anyopaque, req: T.Request) anyerror!void,
        /// share, join, leave_session.
        collab: *const fn (ctx: *anyopaque, req: T.Request) anyerror!void,
        copyText: *const fn (ctx: *anyopaque, text: []const u8) void,
        /// toggle_theme (id = null) or set_look.
        look: *const fn (ctx: *anyopaque, id: ?[]const u8) anyerror!void,
        /// Transport Record: the desktop starts the device recording, the web connects the input.
        record: *const fn (ctx: *anyopaque) anyerror!void,
        /// Developer panels (src/ui/devtools): dt_call, dt_theme, dt_share, dt_open_source.
        devtools: *const fn (ctx: *anyopaque, req: T.Request) anyerror!void,
    };
};

pub const Core = struct {
    gpa: std.mem.Allocator,
    io: Io,
    project: *core.Project,
    history: *core.History,
    /// The current media store (the shell swaps it on open).
    media: **io_mod.MediaStore,
    eng: *engine.Engine,
    host: Host,

    loop: engine.render.Loop = .{},
    /// Live's Punch-In / Punch-Out switches (the loop brace is the punch range; the engine
    /// applies them sample-accurately to every recording).
    punch_in: bool = false,
    punch_out: bool = false,
    /// Live's Tap Tempo and Capture MIDI (capture.zig): the taps so far, the recent live input.
    tapper: capture.Tapper = .{},
    tap_group: u64 = 0,
    cap: capture.Buffer = .{},
    /// M3 automation recording (touch/latch).
    rec: autorec.Recorder = .{},
    /// EQ v2: analyzer frames, curves, solo (the UI's `EqProvider`).
    eqc: eq_ctl.EqCtl,
    /// Tune (D82/D87): clip analysis (graph notes, pitch curves) and voicing calibration.
    tunec: tune_ctl.TuneCtl,
    tune_ops: u32 = 0,
    arrange_ops: u32 = 0,
    /// Metronome (Live's O), view-independent app state.
    /// Settings ▸ Record (R25): count-in, record quantisation, default warp mode, exclusive arm/solo.
    rec_prefs: T.RecordPrefs = .{},
    metro_on: bool = false,
    metro_db: f32 = -6,
    /// Live's MIDI Arrangement Overdub (control bar "+") and the held tempo Nudge.
    overdub: bool = false,
    nudge: i8 = 0,
    /// D75 Session view: capture to the arrangement, recording into a slot.
    sess: session.State = .{},
    midi_takes: u32 = 0,
    // status buffers
    ui_meters: std.ArrayList(T.Meter) = .empty,
    /// Takes being recorded: live peaks from the engine, until the finished take replaces them.
    live: std.ArrayList(LiveTake) = .empty,
    ui_live: std.ArrayList(T.RecLive) = .empty,
    live_params: std.ArrayList(T.ParamValue) = .empty,
    /// D194: composed parameter names (`stationDesc`).
    name_ring: [256][64]u8 = undefined,
    name_at: u32 = 0,
    /// D110: live note-ons drained from the engine this frame (`status().live_notes`).
    live_notes: [64]T.LiveNote = undefined,
    live_mods: std.ArrayList(T.ModValue) = .empty,
    fx_gr: std.ArrayList(T.FxGr) = .empty,
    reverb_views: std.ArrayList(T.ReverbView) = .empty,
    reverb_state: std.ArrayList(struct { dev: core.Id, st: dsp.reverb.ViewState }) = .empty,
    analysis_views: std.ArrayList(T.AnalysisView) = .empty,
    analysis_state: std.ArrayList(struct { dev: core.Id, st: *dsp.analysis.State }) = .empty,
    analysis_ns: i96 = 0,
    /// R27 H3: the History panel's graph (rebuilt when the history changed).
    hist_graph: ?core.history.graph.Graph = null,
    /// R27 H4: the open compare view and merge / pick plan (History panel, MCP).
    hist_cmp: ?core.history.merge.Diff = null,
    hist_plan: ?core.history.merge.Plan = null,

    pub fn init(gpa: std.mem.Allocator, io: Io, project: *core.Project, history: *core.History, media: **io_mod.MediaStore, eng: *engine.Engine, host: Host) Core {
        return .{ .gpa = gpa, .io = io, .project = project, .history = history, .media = media, .eng = eng, .host = host, .eqc = .{ .gpa = gpa, .eng = eng, .io = io }, .tunec = .{ .gpa = gpa } };
    }

    pub fn deinit(c: *Core) void {
        const gpa = c.gpa;
        if (c.hist_graph) |*g| g.deinit();
        c.closeCompare();
        c.eqc.deinit();
        c.tunec.deinit();
        c.sess.deinit(gpa);
        c.cap.deinit(gpa);
        c.ui_meters.deinit(gpa);
        for (c.live.items) |*l| l.deinit(gpa);
        c.live.deinit(gpa);
        c.ui_live.deinit(gpa);
        c.live_params.deinit(gpa);
        c.live_mods.deinit(gpa);
        c.fx_gr.deinit(gpa);
        c.reverb_views.deinit(gpa);
        c.reverb_state.deinit(gpa);
        c.analysis_views.deinit(gpa);
        for (c.analysis_state.items) |x| gpa.destroy(x.st);
        c.analysis_state.deinit(gpa);
    }

    pub fn say(c: *Core, sev: T.Severity, comptime fmt: []const u8, args: anytype) void {
        var buf: [240]u8 = undefined;
        const m = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        c.host.vt.say(c.host.ctx, sev, m);
    }
    pub fn apply(c: *Core, cmd: core.Command, coalesce: u64) !P.Applied {
        return c.host.vt.apply(c.host.ctx, cmd, coalesce);
    }
    pub fn applyGrouped(c: *Core, cmd: core.Command, group: u64, sync: bool) !P.Applied {
        return c.host.vt.applyGrouped(c.host.ctx, cmd, group, sync);
    }
    fn publish(c: *Core, force: bool) void {
        c.host.vt.publish(c.host.ctx, force);
    }
    pub fn now(c: *Core) i96 {
        return c.host.vt.now(c.host.ctx);
    }
    pub fn sampleRate(c: *const Core) f64 {
        return c.eng.sample_rate;
    }

    // ------------------------------------------------------------------ requests

    /// Apply one UI request. Exhaustive: every `ui.Request` variant is decided here.
    pub fn handle(c: *Core, r: T.Request) !void {
        const h = c.host;
        switch (r) {
            .edit => |e| _ = try c.edit(e.cmd, e.coalesce),
            .label_step => |x| c.history.labelLast(x.key, x.label),
            .audition => |a| _ = c.eng.audition(a.track, a.key, a.velocity, a.on), // M5 MIDI
            .undo => _ = try h.vt.history(h.ctx, false),
            .redo => _ = try h.vt.history(h.ctx, true),
            .import => |i| try h.vt.import(h.ctx, i.paths, i.track, i.at),
            .inst_sample => |i| try h.vt.instSample(h.ctx, i.device, i.pad, i.note, i.start, i.paths),
            .session => |sr| try c.sessionRequest(sr),
            .arrange => |a| if (a.op == .consolidate) try c.consolidate(a) else {
                _ = try c.arrange(a);
            },
            .reverse => |x| try c.reverse(x.clips, x.tracks, x.range),
            .transport => |t| try c.transport(t),
            .settings => |x| c.recordPref(x), // the desktop shell applies the Audio / MIDI ones first
            .palette_run => |x| try h.vt.paletteRun(h.ctx, x.section, x.key, x.track, null),
            .palette_drop => |x| try h.vt.paletteRun(h.ctx, x.section, x.key, x.track, x.at),
            .preview => |x| try h.vt.preview(h.ctx, x.key),
            .preview_stop => try h.vt.preview(h.ctx, null),
            .copy_text => |x| h.vt.copyText(h.ctx, x.text),
            .toggle_theme => try h.vt.look(h.ctx, null),
            .set_look => |x| try h.vt.look(h.ctx, x.id),
            .param_gesture => |x| c.paramTouch(x.addr, x.value, x.gesture),
            .group_track => |x| try c.groupTracks(if (x.tracks.len > 0) x.tracks else &.{x.track}),
            .add_return => try c.addReturn(),
            .eq_solo => |x| _ = c.eqc.solo(x.device, x.band),
            .tune_analyse => |x| _ = try c.tuneAnalyse(x.device, x.clip),
            .tune_learn => |x| _ = try c.tuneLearn(x.device),
            .tune_forget => |x| try c.tuneForget(x.device),
            .automation_record => |x| c.autoRecord(x.on, if (c.rec.mode == .latch) .latch else .touch),
            .save_panel, .pattern_file, .dock_editor, .plugin_param, .open_plugin_editor, .rack_pick, .rack_item, .browser_add_folder, .inst_preset, .specimen_file, .file_action, .sonify_helix, .render_dialog, .track_render, .recovery, .missing_media, .history, .slot_drop, .drag_peek => try h.vt.plugin(h.ctx, r),
            .share, .join, .leave_session, .chat_send, .notes_set, .chat_seen, .go_offline => try h.vt.collab(h.ctx, r),
            .dt_call, .dt_theme, .dt_share, .dt_report, .dt_open_source => try h.vt.devtools(h.ctx, r),
            .window_snap => {},
        }
    }

    // ------------------------------------------------------------------ Tune (D82, D87)

    /// Applies Tune's batch edits as one undo step.
    const TuneApplier = struct {
        c: *Core,
        group: u64,
        pub fn apply(s: @This(), cmd: core.Command) !P.Applied {
            return s.c.applyGrouped(cmd, s.group, false);
        }
    };
    fn tuneGroup(c: *Core) TuneApplier {
        c.tune_ops += 1;
        return .{ .c = c, .group = 0x54_554E_0000_0000 | @as(u64, c.tune_ops) }; // "TUN" + counter
    }

    /// Analyse a Tune device's clips (or one) into graph notes; one undo step.
    pub fn tuneAnalyse(c: *Core, dev: core.Id, clip: core.Id) !tune_ctl.AnalyseResult {
        const r = try tune_ctl.analyse(&c.tunec, c.project, c.media.*, dev, clip, c.tuneGroup());
        c.publish(true);
        c.say(.info, "Tune: {d} notes from {d} clip(s)", .{ r.notes, r.clips });
        return r;
    }

    /// Learn the singer's voicing curve from the device's clips (D87); one undo step.
    pub fn tuneLearn(c: *Core, dev: core.Id) !?dsp.calib.Curve {
        const r = try tune_ctl.learn(&c.tunec, c.project, c.media.*, dev, c.tuneGroup());
        c.publish(true);
        if (r == null) c.say(.warn, "Tune: not enough voiced and unvoiced audio on this track to learn from", .{}) else c.say(.info, "Tune: voicing learned for this singer", .{});
        return r;
    }

    pub fn tuneForget(c: *Core, dev: core.Id) !void {
        try tune_ctl.forget(dev, c.tuneGroup());
        c.publish(true);
    }

    /// Live-style arrangement edits (core.arrange): one grouped undo step (also in a shared
    /// session), the model is read back between the commands.
    const ArrangeApplier = struct {
        c: *Core,
        group: u64,
        pub fn apply(s: @This(), cmd: core.Command) !P.Applied {
            return s.c.applyGrouped(cmd, s.group, false);
        }
        pub fn project(s: @This()) *const core.Project {
            return s.c.project;
        }
    };
    /// R: swap clip `id` to `media` (its sample reversed, `frames` long); one undo step.
    pub fn reverseClip(c: *Core, id: core.Id, media: core.MediaId, frames: u64) !core.Id {
        c.arrange_ops += 1;
        const a: ArrangeApplier = .{ .c = c, .group = 0x5245_5600_0000_0000 | @as(u64, c.arrange_ops) }; // "REV"
        defer c.publish(true);
        return core.arrange.reverseClip(a, c.gpa, id, media, frames);
    }

    /// R (D118): `clips`, or with a valid `range` the audio inside it on `tracks` (cut at its
    /// edges first, as Live does). A range holding MIDI clips is not reversed (Live 12 manual
    /// §6.9). The shell renders the reversed samples and swaps them in.
    pub fn reverse(c: *Core, clips: []const core.Id, tracks: []const core.Id, range: core.arrange.Range) !void {
        const h = c.host;
        if (!range.valid()) return h.vt.reverse(h.ctx, clips);
        var midi = false;
        const probe = try core.arrange.audioInside(c.gpa, c.project, tracks, range, &midi);
        c.gpa.free(probe);
        if (midi) {
            c.say(.warn, "A selection that contains MIDI clips can't be reversed (as in Live)", .{});
            return;
        }
        _ = try c.arrange(.{ .op = .split, .tracks = tracks, .range = range });
        const ids = try core.arrange.audioInside(c.gpa, c.project, tracks, range, &midi);
        defer c.gpa.free(ids);
        if (ids.len > 0) try h.vt.reverse(h.ctx, ids);
    }

    /// D173 ⌘J (Live's Consolidate): a time range on `tracks`, or `clips` (their tracks, from the
    /// earliest start to the latest end). MIDI alone joins at once; with audio in it the shell
    /// renders first and `consolidateApply` makes the whole join one undo step.
    pub fn consolidate(c: *Core, r: core.arrange.Request) !void {
        var tracks: std.ArrayList(core.Id) = .empty;
        defer tracks.deinit(c.gpa);
        var range = r.range;
        if (range.valid()) {
            try tracks.appendSlice(c.gpa, r.tracks);
        } else {
            range = .{ .start = std.math.maxInt(core.Tick), .end = 0 };
            for (r.clips) |id| {
                const any = P.findAnyClip(c.project, id) orelse continue;
                const ti, const s, const e = switch (any) {
                    .audio => |l| .{ l.track, c.project.tracks.items[l.track].clips.items[l.clip].start, c.project.tracks.items[l.track].clips.items[l.clip].start + c.project.tracks.items[l.track].clips.items[l.clip].length },
                    .midi => |l| .{ l.track, c.project.tracks.items[l.track].midi_clips.items[l.index].start, c.project.tracks.items[l.track].midi_clips.items[l.index].start + c.project.tracks.items[l.track].midi_clips.items[l.index].length },
                };
                range.start = @min(range.start, s);
                range.end = @max(range.end, e);
                const tid = c.project.tracks.items[ti].id;
                if (std.mem.indexOfScalar(core.Id, tracks.items, tid) == null) try tracks.append(c.gpa, tid);
            }
            if (!range.valid()) return;
        }
        var audio = false;
        for (tracks.items) |tid| if (c.project.trackIndex(tid)) |ti| {
            const t = &c.project.tracks.items[ti];
            if (t.kind == .midi) continue;
            for (t.clips.items) |cl| audio = audio or (cl.lane == P.none and cl.start < range.end and cl.start + cl.length > range.start);
        };
        if (!audio) {
            _ = try c.arrange(.{ .op = .consolidate, .tracks = tracks.items, .range = range });
            return;
        }
        try c.host.vt.consolidate(c.host.ctx, tracks.items, range);
    }

    /// D173: the shell's renders are in (`audio`, project media): join everything as one undo
    /// step named "consolidate".
    pub fn consolidateApply(c: *Core, tracks: []const core.Id, range: core.arrange.Range, audio: []const core.arrange.Rendered) !usize {
        c.arrange_ops += 1;
        const group: u64 = 0x434f_4e00_0000_0000 | @as(u64, c.arrange_ops); // "CON"
        const a: ArrangeApplier = .{ .c = c, .group = group };
        defer c.publish(true);
        const n = try core.arrange.consolidate(a, c.gpa, tracks, range, audio);
        c.history.labelLast(group, "consolidate");
        return n;
    }

    pub fn arrange(c: *Core, r: core.arrange.Request) !core.arrange.Outcome {
        c.arrange_ops += 1;
        // "ARR" + counter; a drag that already made a step (⌥ pressed mid-drag) folds into it
        const group = if (r.group != 0) r.group else 0x4152_5200_0000_0000 | @as(u64, c.arrange_ops);
        const a: ArrangeApplier = .{ .c = c, .group = group };
        defer c.publish(true);
        const out = try core.arrange.run(a, c.gpa, r);
        if (core.arrange.stepLabel(r.op)) |l| c.history.labelLast(group, l);
        return out;
    }

    /// A UI edit: automation-record it (touched params), then apply it.
    pub fn edit(c: *Core, cmd: core.Command, coalesce: u64) !P.Applied {
        if (c.rec.armed and coalesce != 0) c.recordEdit(cmd, coalesce);
        return c.apply(cmd, coalesce);
    }

    /// R27 H3: the History panel's graph, rebuilt only when the history changed (`History.gen`).
    pub fn historyGraph(c: *Core) ?*const core.history.graph.Graph {
        if (c.history.tree == null) return null;
        if (c.hist_graph) |*g| if (g.gen == c.history.gen and g.nodes.len == c.history.nodeCount()) return g;
        const g = core.history.graph.build(c.gpa, c.history) catch |e| {
            std.log.warn("history graph: {t}", .{e});
            return if (c.hist_graph) |*o| o else null;
        };
        if (c.hist_graph) |*o| o.deinit();
        c.hist_graph = g;
        return &c.hist_graph.?;
    }

    /// R27 H4: the open compare view (null when closed).
    pub fn historyCompare(c: *Core) ?*const core.history.merge.Diff {
        return if (c.hist_cmp) |*d| d else null;
    }

    /// R27 H4: the open merge / pick plan; dropped once the head moved (it was made for the old one).
    pub fn historyPlan(c: *Core) ?*const core.history.merge.Plan {
        const pl = if (c.hist_plan) |*x| x else return null;
        if (pl.ours != c.history.headNode()) {
            pl.deinit();
            c.hist_plan = null;
            return null;
        }
        return pl;
    }

    pub fn closeCompare(c: *Core) void {
        if (c.hist_cmp) |*d| d.deinit();
        c.hist_cmp = null;
        if (c.hist_plan) |*x| x.deinit();
        c.hist_plan = null;
    }

    fn setPlan(c: *Core, pl: core.history.merge.Plan) void {
        if (c.hist_plan) |*x| x.deinit();
        c.hist_plan = pl;
    }

    /// R27 H3: a History panel action on the local history (the shell refuses it while sharing).
    /// Media is append-only and outside undo: entries the target state lacks are carried along.
    pub fn historyNav(c: *Core, r: T.HistoryReq) !void {
        const nil32 = std.math.maxInt(u32);
        const h = c.history;
        const gpa = c.gpa;
        var media = try c.project.media.clone(gpa);
        defer media.deinit(gpa);
        switch (r.op) {
            .jump => try h.jumpTo(gpa, c.project, r.node),
            .chrono_back => if (!try h.chrono(gpa, c.project, true)) return error.NothingThere,
            .chrono_fwd => if (!try h.chrono(gpa, c.project, false)) return error.NothingThere,
            .switch_branch => try h.switchBranch(gpa, c.project, r.branch),
            .fork => _ = try h.forkAt(gpa, c.project, if (r.node == std.math.maxInt(u32)) h.headNode() else r.node, r.name),
            .name => try h.nameNode(gpa, c.project, if (r.node == std.math.maxInt(u32)) h.headNode() else r.node, r.name),
            .rename_branch => try h.renameBranch(gpa, r.branch, r.name),
            .open_link, .locate_link, .search_link => return error.Unsupported, // the shell's (links_ctl)
            .compare => {
                const a = if (r.node == nil32) h.headNode() else r.node;
                const d = try h.compare(gpa, c.project, a, r.node_b);
                if (c.hist_cmp) |*o| o.deinit();
                c.hist_cmp = d;
                return; // nothing moved
            },
            .merge_plan => {
                c.setPlan(try h.mergePlan(gpa, c.project, r.node_b));
                return;
            },
            .pick_plan => {
                const from = if (r.node == nil32) h.parentOf(r.node_b) else r.node;
                c.setPlan(try h.pickPlan(gpa, c.project, from, r.node_b));
                return;
            },
            .apply_plan => {
                const pl = c.historyPlan() orelse return error.NoPlan;
                const take = try gpa.alloc(bool, pl.conflicts.len);
                defer gpa.free(take);
                for (take, 0..) |*x, i| x.* = i < r.choices.len and r.choices[i] == 't';
                _ = try h.applyPlan(gpa, c.project, pl, take);
                c.closeCompare();
            },
            .close_compare => {
                c.closeCompare();
                return;
            },
            .ab_render, .ab_select, .ab_play, .ab_stop => return error.Unsupported, // the shell's
        }
        if (c.project.media.items.len < media.items.len)
            try c.project.media.appendSlice(gpa, media.items[c.project.media.items.len..]);
        c.publish(false);
    }

    /// Undo / redo on the local history. Media is append-only and outside undo: entries the
    /// snapshot lacks are carried forward.
    pub fn localHistoryStep(c: *Core, redo: bool) !bool {
        var media = try c.project.media.clone(c.gpa);
        defer media.deinit(c.gpa);
        const ok = if (redo) try c.history.redo(c.gpa, c.project) else try c.history.undo(c.gpa, c.project);
        if (ok and c.project.media.items.len < media.items.len)
            try c.project.media.appendSlice(c.gpa, media.items[c.project.media.items.len..]);
        c.publish(false);
        return ok;
    }

    pub fn transport(c: *Core, t: T.Transport) !void {
        const e = c.eng;
        switch (t) {
            .play => try e.transport(.play),
            .stop => try e.transport(.stop),
            .record => try c.record(),
            .locate => |tick| try e.transport(.{ .locate = tick }),
            .toggle_play => try e.transport(if (e.snapshot().playing) .stop else .play),
            .toggle_loop => {
                c.syncLoop();
                if (!c.loop.on and c.loop.end <= c.loop.start) {
                    try c.setLoopKeyed(true, 0, core.time.bars(4, c.project.beats_per_bar), 0);
                } else try c.setLoop(!c.loop.on, null, null);
            },
            .set_loop => |l| {
                c.syncLoop();
                try c.setLoopKeyed(l.on orelse c.loop.on, l.start, l.end, l.coalesce);
            },
            .metronome => |on| c.setMetronome(on orelse !c.metro_on, null),
            .metronome_level => |db| c.setMetronome(c.metro_on, db),
            .punch_in => |on| try c.setPunch(on orelse !c.punch_in, c.punch_out),
            .punch_out => |on| try c.setPunch(c.punch_in, on orelse !c.punch_out),
            .tap_tempo => _ = try c.tapTempo(c.now()),
            .nudge => |d| {
                // Live: Nudge bends the tempo while held (we use 5 %), the tempo field keeps
                // the project tempo; release goes back exactly.
                const dir = std.math.clamp(d, -1, 1);
                if (dir == c.nudge) return;
                c.nudge = dir;
                c.eng.tempo_scale = 1 + 0.05 * @as(f64, @floatFromInt(dir));
                c.publish(true);
            },
            .overdub => |on| {
                c.overdub = on orelse !c.overdub;
                c.say(.info, "MIDI Arrangement Overdub {s}", .{if (c.overdub) "on: new notes merge into the clip there" else "off"});
            },
            .capture_midi => |track| _ = c.captureMidi(track) catch |err| switch (err) {
                error.NothingPlayed => c.say(.warn, "Capture MIDI: nothing played on the MIDI input yet", .{}),
                error.NoMidiTrack => c.say(.warn, "Capture MIDI: add or arm a MIDI track first", .{}),
                else => return err,
            },
        }
    }

    /// Live's punch switches; the brace (`loop`) is the range. A switch turned on with no
    /// brace gets the default 4-bar one, as the Loop switch does.
    pub fn setPunch(c: *Core, in: bool, out: bool) !void {
        c.syncLoop();
        if ((in or out) and c.loop.end <= c.loop.start) try c.setLoop(c.loop.on, 0, core.time.bars(4, c.project.beats_per_bar));
        c.punch_in = in;
        c.punch_out = out;
        try c.eng.transport(.{ .set_punch = .{ .in = in, .out = out } });
    }

    /// A Tap Tempo tap at `now_ns` (monotonic): from the second tap the song tempo follows. Taps
    /// in a row are one undo step. Returns the tempo set, if any.
    pub fn tapTempo(c: *Core, now_ns: i96) !?f64 {
        if (c.tapper.n == 0 or now_ns - c.tapper.times[c.tapper.n - 1] > capture.Tapper.reset_ns)
            c.tap_group = 0x5441_5000_0000_0000 | (@as(u64, @truncate(@as(u96, @bitCast(now_ns)))) & 0xffff_ffff_ffff);
        const bpm = c.tapper.tap(now_ns) orelse {
            c.say(.info, "Tap Tempo: keep tapping", .{});
            return null;
        };
        _ = try c.apply(.{ .set_tempo = .{ .bpm = bpm } }, c.tap_group);
        c.say(.info, "Tap Tempo: {d:.2} BPM", .{bpm});
        return bpm;
    }

    pub const Captured = struct { clip: core.Id, track: core.Id, notes: usize, tempo: ?f64, start: core.Tick, length: core.Tick };

    /// Live's Capture MIDI: the phrase just played on the MIDI input becomes a looping MIDI
    /// clip on `track` (else the first armed MIDI track, else the first MIDI track), one undo
    /// step. Stopped transport: the tempo is guessed and set, the clip goes to the playhead's
    /// bar. The captured input is used up.
    pub fn captureMidi(c: *Core, track: ?core.Id) !Captured {
        c.pollCapture();
        const tid = track orelse blk: {
            var first: ?core.Id = null;
            for (c.project.tracks.items) |t| if (t.kind == .midi) {
                if (t.arm) break :blk t.id;
                if (first == null) first = t.id;
            };
            break :blk first orelse return error.NoMidiTrack;
        };
        const ti = c.project.trackIndex(tid) orelse return error.NotFound;
        if (c.project.tracks.items[ti].kind != .midi) return error.NoMidiTrack;
        const ns = try capture.notes(c.gpa, c.cap.msgs.items);
        defer c.gpa.free(ns);
        const ph = capture.lastPhrase(ns, c.sampleRate(), 8);
        if (ph.len == 0) return error.NothingPlayed;
        var clip = try capture.makeClip(c.gpa, ph, c.sampleRate(), c.project.tempo_bpm, c.project.beats_per_bar, c.eng.snapshot().playhead);
        defer clip.deinit(c.gpa);
        c.midi_takes +%= 1;
        const group = 0x4341_5054_0000_0000 | @as(u64, c.midi_takes); // "CAPT" + counter
        if (clip.tempo) |bpm| _ = try c.applyGrouped(.{ .set_tempo = .{ .bpm = bpm } }, group, false);
        const id = (try c.applyGrouped(.{ .add_midi_clip = .{ .track = tid, .start = clip.start, .length = clip.length, .name = core.Name.from("Captured") } }, group, false)).created;
        for (clip.notes) |n| _ = try c.applyGrouped(.{ .add_note = .{ .clip = id, .tick = n.tick, .length = n.length, .key = n.key, .velocity = @max(n.velocity, 1.0 / 127.0) } }, group, false);
        _ = try c.applyGrouped(.{ .set_clip_loop = .{ .clip = id, .on = true, .start = 0, .end = clip.length } }, group, false);
        c.publish(false);
        c.cap.clear();
        if (clip.tempo) |bpm|
            c.say(.info, "Captured {d} note(s) at {d:.2} BPM, {d} bar(s)", .{ clip.notes.len, bpm, @divExact(clip.length, core.time.bars(1, c.project.beats_per_bar)) })
        else
            c.say(.info, "Captured {d} note(s), {d} bar(s)", .{ clip.notes.len, @divExact(clip.length, core.time.bars(1, c.project.beats_per_bar)) });
        return .{ .clip = id, .track = tid, .notes = clip.notes.len, .tempo = clip.tempo, .start = clip.start, .length = clip.length };
    }

    /// Capture MIDI: keep the live input the engine reported since the last frame.
    fn pollCapture(c: *Core) void {
        var buf: [256]engine.midi.CapMsg = undefined;
        while (true) {
            const n = c.eng.drainCapture(&buf);
            c.cap.add(c.gpa, buf[0..n], c.sampleRate()) catch {};
            if (n < buf.len) break;
        }
    }

    /// Record from the playhead; with a count-in (Settings ▸ Record) play that many bars first
    /// and start recording when the playhead gets back to where it was.
    pub fn record(c: *Core) !void {
        const e = c.eng;
        const s = e.snapshot();
        if (c.rec_prefs.count_in == 0 or s.playing or s.recording) return c.host.vt.record(c.host.ctx);
        const at = s.playhead;
        try e.transport(.{ .locate = at - core.time.bars(@floatFromInt(c.rec_prefs.count_in), c.project.beats_per_bar) });
        try e.transport(.{ .record_at = at });
        c.say(.info, "Count-in: {d} bar{s}", .{ c.rec_prefs.count_in, if (c.rec_prefs.count_in == 1) "" else "s" });
    }

    /// Settings ▸ Record prefs (the rest of `SettingsReq` is the shell's: devices, MIDI ports).
    pub fn recordPref(c: *Core, x: T.SettingsReq) void {
        const p = &c.rec_prefs;
        switch (x) {
            .count_in => |n| p.count_in = @min(n, 8),
            .rec_quant => |q| p.rec_quant = @min(q, T.rec_quant_labels.len - 1),
            .warp_mode => |m| p.warp_mode = m,
            .exclusive_arm => |on| p.exclusive_arm = on,
            .exclusive_solo => |on| p.exclusive_solo = on,
            else => {},
        }
    }

    /// The record-quantisation grid in ticks (0 = off).
    pub fn recQuantTicks(q: u8) core.Tick {
        const qt = core.time.ticks_per_quarter;
        return switch (q) {
            1 => qt,
            2 => @divExact(qt, 2),
            3 => @divExact(qt, 3),
            4 => @divExact(qt, 4),
            5 => @divExact(qt, 6),
            6 => @divExact(qt, 8),
            else => 0,
        };
    }

    /// Metronome on/off and level (dB, −60…+6).
    pub fn setMetronome(c: *Core, on: bool, level_db: ?f32) void {
        c.metro_on = on;
        if (level_db) |db| c.metro_db = std.math.clamp(db, -60, 6);
        c.eng.setMetronome(on, @floatCast(std.math.pow(f64, 10, c.metro_db / 20)));
        c.say(.info, "Metronome {s} ({d:.0} dB)", .{ if (on) "on" else "off", c.metro_db });
    }

    /// D162: the loop brace and switch are song state (`Project.loop_*`, one undo step each:
    /// `set_loop`); `c.loop` mirrors them for the engine and the transport.
    pub fn setLoop(c: *Core, on: bool, start: ?core.Tick, end: ?core.Tick) !void {
        c.syncLoop();
        return c.setLoopKeyed(on, start orelse c.loop.start, end orelse c.loop.end, 0);
    }

    fn setLoopKeyed(c: *Core, on: bool, start: core.Tick, end: core.Tick, coalesce: u64) !void {
        if (start < 0 or end < start or (on and end <= start)) return error.BadValue;
        if (on == c.project.loop_on and start == c.project.loop_start and end == c.project.loop_end) return;
        _ = try c.apply(.{ .set_loop = .{ .start = start, .end = end, .on = on } }, coalesce);
        c.syncLoop();
    }

    /// The engine's loop follows the project's (after an edit, undo, redo, a peer's change or
    /// opening a project). Cheap: called for every status.
    pub fn syncLoop(c: *Core) void {
        const want: engine.render.Loop = .{ .on = c.project.loop_on, .start = c.project.loop_start, .end = c.project.loop_end };
        if (std.meta.eql(want, c.loop)) return;
        c.loop = want;
        c.eng.transport(.{ .set_loop = c.loop }) catch |e| std.log.warn("loop: {t}", .{e});
    }

    fn sessionRequest(c: *Core, sr: T.SessionReq) !void {
        switch (sr) {
            .launch => |l| try session.launch(c, l.clip, l.release),
            .stop_track => |t| try session.stopTrack(c, t),
            .scene => |sc| try session.sceneLaunch(c, sc),
            .stop_all => try session.cmd(c, .stop_all),
            .back_to_arrangement => try session.cmd(c, .back_to_arrangement),
            .capture => |on| try session.setCapture(c, on),
            .slot_record => |x| try session.slotRecord(c, x.track, x.scene),
            .session_record => |x| try session.sessionRecord(c, if (x.scene != 0) x.scene else null),
        }
    }

    // ------------------------------------------------------------------ groups and returns

    /// D121 ⌘G: a new group track holding `tracks` (core.tracks.group), one undo step.
    pub fn groupTracks(c: *Core, tracks: []const core.Id) !void {
        const mk: u64 = 0x4d34_0000_0000_0000 | (c.project.revision & 0xffff_ffff);
        const A = struct {
            c: *Core,
            mk: u64,
            pub fn apply(s: @This(), cmd: core.Command) !P.Applied {
                return s.c.applyGrouped(cmd, s.mk, true);
            }
            pub fn project(s: @This()) *const core.Project {
                return s.c.project;
            }
        };
        if ((try core.tracks.group(A{ .c = c, .mk = mk }, c.gpa, tracks)) == null) return error.BadValue;
    }

    pub fn groupTrack(c: *Core, track: core.Id) !void {
        return c.groupTracks(&.{track});
    }

    pub fn addReturn(c: *Core) !void {
        var n: u8 = 0;
        for (c.project.tracks.items) |t| n += @intFromBool(t.role == .ret);
        var nb: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&nb, "{c} Return", .{@as(u8, 'A') + @min(n, 25)}) catch "Return";
        const mk: u64 = 0x4d35_0000_0000_0000 | (c.project.revision & 0xffff_ffff);
        const r = (try c.applyGrouped(.{ .add_track = .{ .name = core.Name.from(name), .color = 0x6f7f8f } }, mk, true)).created;
        _ = try c.applyGrouped(.{ .set_track_role = .{ .track = r, .role = .ret } }, mk, true);
    }

    // ------------------------------------------------------------------ automation recording (M3)

    pub fn autoRecord(c: *Core, on: bool, mode: autorec.Mode) void {
        c.finishGesture();
        c.rec.reset();
        c.rec.armed = on;
        c.rec.mode = mode;
        if (on) c.say(.info, "Automation record on ({s})", .{@tagName(mode)}) else c.say(.info, "Automation record off", .{});
    }

    /// A control gesture on `addr` (UI drags of built-ins, plugin editor touches).
    pub fn paramTouch(c: *Core, addr: P.ParamAddr, value: f32, gesture: T.Gesture) void {
        const gkey = std.hash.Wyhash.hash(0xA070, std.mem.asBytes(&addr)) | 1;
        switch (gesture) {
            .begin, .change => c.touchParam(addr, value, gkey),
            .end => {
                c.touchParam(addr, value, gkey);
                c.finishGesture();
                if (c.rec.mode == .touch) c.rec.reset();
            },
        }
    }

    pub fn recordEdit(c: *Core, cmd: core.Command, gkey: u64) void {
        var buf: [8]autorec.Touch = undefined;
        for (autorec.touches(c.project, cmd, &buf)) |t| c.touchParam(t.addr, t.value, gkey);
    }

    pub fn touchParam(c: *Core, addr: P.ParamAddr, value: f32, gkey: u64) void {
        if (!c.rec.armed) return;
        if (c.rec.key != gkey) {
            c.finishGesture();
            c.rec.n_live = 0;
            c.rec.latched = false;
            c.rec.key = gkey;
        }
        c.rec.last_ns = c.now();
        const live = c.rec.track(addr, value) orelse return;
        c.writePoint(live, false);
    }

    fn pollRecord(c: *Core) void {
        if (!c.rec.armed or c.rec.n_live == 0) return;
        if (!c.eng.snapshot().playing) return c.rec.reset();
        if (!c.rec.latched and c.now() - c.rec.last_ns > 150 * std.time.ns_per_ms) {
            c.finishGesture();
            if (c.rec.mode == .latch) c.rec.latched = true else c.rec.reset();
        }
        if (c.rec.latched) for (c.rec.live[0..c.rec.n_live]) |*l| c.writePoint(l, false);
    }

    pub fn finishGesture(c: *Core) void {
        for (c.rec.live[0..c.rec.n_live]) |*l| c.writePoint(l, true);
    }

    fn writePoint(c: *Core, live: *autorec.Recorder.Live, force: bool) void {
        const st = c.eng.snapshot();
        if (!st.playing) return;
        const min_gap: i64 = @intFromFloat(c.sampleRate() * 0.01); // ≤ 1 point / 10 ms
        if (!force and live.last_x != std.math.minInt(i64) and st.playhead_sample - live.last_x < min_gap) return;
        if (force and live.written == live.value) return;
        const gkey = c.rec.key;
        const lane = autorec.laneOf(c.project, live.addr) orelse blk: {
            const tr = autorec.ownerTrack(c.project, live.addr) orelse return;
            const r = c.applyGrouped(.{ .add_auto_lane = .{ .track = tr, .addr = live.addr } }, gkey, true) catch return;
            break :blk r.created;
        };
        _ = c.applyGrouped(.{ .add_auto_point = .{ .lane = lane, .tick = @max(st.playhead, 0), .value = std.math.clamp(live.value, 0, 1) } }, gkey, true) catch return;
        live.last_x = st.playhead_sample;
        live.written = live.value;
    }

    // ------------------------------------------------------------------ background work

    /// Every frame: automation latch, finished audio/MIDI takes, session capture and slot
    /// recordings. (The shell drains its own recorder thread / ring first.)
    pub fn poll(c: *Core) void {
        c.pollCapture();
        c.pollLive();
        c.pollRecord();
        c.pollRecorded();
        c.pollMidiRecorded();
        session.poll(c);
    }

    /// Live waveform: append the engine's peak blocks to the take being recorded on each track.
    fn pollLive(c: *Core) void {
        var buf: [512]engine.LivePeak = undefined;
        while (true) {
            const n = c.eng.drainLivePeaks(&buf);
            for (buf[0..n]) |b| c.addLivePeak(b) catch {};
            if (n < buf.len) break;
        }
    }

    fn addLivePeak(c: *Core, b: engine.LivePeak) !void {
        const l = for (c.live.items) |*x| {
            if (x.track == b.track and x.take == b.take) break x;
        } else blk: {
            // a new take on this track replaces what an older one left
            var i: usize = 0;
            while (i < c.live.items.len) {
                if (c.live.items[i].track == b.track) {
                    c.live.items[i].deinit(c.gpa);
                    _ = c.live.swapRemove(i);
                } else i += 1;
            }
            try c.live.append(c.gpa, .{ .track = b.track, .take = b.take, .start = b.pos });
            break :blk &c.live.items[c.live.items.len - 1];
        };
        try l.add(c.gpa, b);
    }

    fn dropLive(c: *Core, track: core.Id) void {
        var i: usize = 0;
        while (i < c.live.items.len) {
            if (c.live.items[i].track == track) {
                c.live.items[i].deinit(c.gpa);
                _ = c.live.swapRemove(i);
            } else i += 1;
        }
    }

    fn liveViews(c: *Core, sr: f64) []const T.RecLive {
        c.ui_live.clearRetainingCapacity();
        const bpm = c.project.tempo_bpm;
        for (c.live.items) |*l| c.ui_live.append(c.gpa, l.view(bpm, sr)) catch break;
        return c.ui_live.items;
    }

    /// Finished audio takes → media table + store → a clip (or a slot clip / loop takes).
    pub fn pollRecorded(c: *Core) void {
        const takes = c.eng.drainRecorded(c.gpa) catch return;
        defer c.gpa.free(takes);
        for (takes) |*t| {
            c.dropLive(t.track); // the real clip replaces the live one
            var cmd = t.commit(c.gpa, c.project, c.media.*) catch |e| {
                std.log.err("recorded take for track {d} could not be registered: {t}", .{ t.track, e });
                t.deinit(c.gpa);
                c.host.vt.takeError(c.host.ctx);
                continue;
            };
            // D75: a take recorded into a session slot becomes that slot's clip
            const to_slot = session.slotTake(c, &cmd);
            // Loop recording (D69/D75): a take that ran past the loop end becomes one clip per
            // pass, earlier passes on take lanes, the last on the main playlist.
            if (!to_slot and c.loop.on and c.loop.end > c.loop.start) {
                const ac = cmd.add_clip;
                if (ac.start < c.loop.end and ac.start + ac.length > c.loop.end)
                    cmd = .{ .add_loop_takes = .{ .track = ac.track, .media = ac.media, .start = ac.start, .length = ac.length, .loop_start = c.loop.start, .loop_end = c.loop.end, .name = ac.name } };
            }
            const mref = switch (cmd) {
                .add_loop_takes => &cmd.add_loop_takes.media,
                .add_session_clip => &cmd.add_session_clip.media,
                else => &cmd.add_clip.media,
            };
            c.host.vt.takeMedia(c.host.ctx, mref) catch |e| {
                std.log.err("recorded take not shared: {t}", .{e});
                c.host.vt.takeError(c.host.ctx);
                continue;
            };
            // an arrangement take wins over what it covers, in the take's own undo step (Live)
            c.arrange_ops += 1;
            const a: ArrangeApplier = .{ .c = c, .group = 0x5441_4B00_0000_0000 | @as(u64, c.arrange_ops) }; // "TAK"
            const r = (if (cmd == .add_clip) a.apply(cmd) else c.apply(cmd, 0)) catch |e| {
                // e.g. the track was removed while recording: media stays registered.
                std.log.err("recorded take clip not added: {t}", .{e});
                c.host.vt.takeError(c.host.ctx);
                continue;
            };
            if (cmd == .add_clip) core.arrange.landTake(a, c.gpa, r.created) catch |e| std.log.warn("recorded take: covered clips not cut ({t})", .{e});
            if (to_slot) session.launchRecorded(c, cmd.add_session_clip.track, r.created);
        }
        if (takes.len > 0) c.publish(true);
    }

    fn pollMidiRecorded(c: *Core) void {
        const takes = c.eng.drainMidiTakes(c.gpa) catch return;
        defer {
            for (takes) |*t| t.deinit(c.gpa);
            c.gpa.free(takes);
        }
        for (takes) |t| {
            if (session.slotMidiTake(c, t)) continue;
            c.midi_takes +%= 1;
            const group = 0x4D49_4449_0000_0000 | @as(u64, c.midi_takes); // "MIDI" + take number
            if (c.overdub) if (c.overdubTake(t, group)) continue;
            const r = c.applyGrouped(.{ .add_midi_clip = .{ .track = t.track, .start = t.start, .length = t.end - t.start, .name = core.Name.from("Recorded") } }, group, false) catch |e| {
                std.log.err("recorded MIDI take not added: {t}", .{e});
                continue;
            };
            core.arrange.landTake(ArrangeApplier{ .c = c, .group = group }, c.gpa, r.created) catch |e| std.log.warn("recorded MIDI take: covered clips not cut ({t})", .{e});
            const grid = recQuantTicks(c.rec_prefs.rec_quant);
            for (t.notes) |n| {
                // Record quantisation: note starts snap to the grid (in song time), ends keep their length
                const tick = if (grid > 0) @max(0, quantise(t.start + n.tick, grid) - t.start) else n.tick;
                _ = c.applyGrouped(.{ .add_note = .{ .clip = r.created, .tick = tick, .length = n.length, .key = n.key, .velocity = @max(n.velocity, 1.0 / 127.0) } }, group, false) catch {};
            }
            c.publish(false);
            c.say(.info, "Recorded {d} note(s)", .{t.notes.len});
        }
    }

    /// Live's MIDI Arrangement Overdub: the notes of a take go into the arrangement MIDI clip
    /// already under them on the take's track (positions in song time, the clip's offset
    /// respected); notes past every clip make a new clip as without Overdub. False: no clip
    /// overlaps the take, record as usual.
    fn overdubTake(c: *Core, t: anytype, group: u64) bool {
        const p = c.project;
        const ti = p.trackIndex(t.track) orelse return false;
        const grid = recQuantTicks(c.rec_prefs.rec_quant);
        const Hit = struct { id: core.Id, start: core.Tick, end: core.Tick, offset: core.Tick };
        var hits: [16]Hit = undefined;
        var n: usize = 0;
        for (p.tracks.items[ti].midi_clips.items) |mc| {
            if (mc.lane != core.project.none or n == hits.len) continue; // arrangement clips only
            if (mc.start < t.end and mc.start + mc.length > t.start) {
                hits[n] = .{ .id = mc.id, .start = mc.start, .end = mc.start + mc.length, .offset = mc.offset };
                n += 1;
            }
        }
        if (n == 0) return false;
        var merged: usize = 0;
        var rest: std.ArrayList(@TypeOf(t.notes[0])) = .empty;
        defer rest.deinit(c.gpa);
        for (t.notes) |nt| {
            const song = if (grid > 0) quantise(t.start + nt.tick, grid) else t.start + nt.tick;
            const into = for (hits[0..n]) |h| {
                if (song >= h.start and song < h.end) break h;
            } else null;
            if (into) |h| {
                _ = c.applyGrouped(.{ .add_note = .{ .clip = h.id, .tick = song - h.start + h.offset, .length = nt.length, .key = nt.key, .velocity = @max(nt.velocity, 1.0 / 127.0) } }, group, false) catch continue;
                merged += 1;
            } else rest.append(c.gpa, nt) catch {};
        }
        if (rest.items.len > 0) { // the part of the take outside the clips: a clip of its own
            var lo: core.Tick = t.end;
            for (rest.items) |nt| lo = @min(lo, t.start + nt.tick);
            if (lo < t.end) if (c.applyGrouped(.{ .add_midi_clip = .{ .track = t.track, .start = lo, .length = t.end - lo, .name = core.Name.from("Recorded") } }, group, false)) |r| {
                for (rest.items) |nt| _ = c.applyGrouped(.{ .add_note = .{ .clip = r.created, .tick = t.start + nt.tick - lo, .length = nt.length, .key = nt.key, .velocity = @max(nt.velocity, 1.0 / 127.0) } }, group, false) catch {};
            } else |_| {};
        }
        c.publish(false);
        c.say(.info, "Overdub: {d} note(s) merged, {d} in a new clip", .{ merged, rest.items.len });
        return true;
    }

    fn quantise(t: core.Tick, grid: core.Tick) core.Tick {
        return @divFloor(t + @divFloor(grid, 2), grid) * grid;
    }

    // ------------------------------------------------------------------ MIDI files (M5)

    pub fn isMidiPath(path: []const u8) bool {
        return std.ascii.endsWithIgnoreCase(path, ".mid") or std.ascii.endsWithIgnoreCase(path, ".midi") or std.ascii.endsWithIgnoreCase(path, ".smf");
    }

    pub const MidiImported = io_mod.smf.Imported;

    /// A MIDI file (`path` in the shell's Io) as clips: one undo step.
    pub fn importMidi(c: *Core, path: []const u8, track: ?core.Id, at: core.Tick) !MidiImported {
        const bytes = try Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(64 << 20));
        defer c.gpa.free(bytes);
        var song = try io_mod.smf.parse(c.gpa, bytes);
        defer song.deinit();
        if (song.tracks.len == 0) return error.NoNotes;
        const stem = std.fs.path.stem(path);
        var target: io_mod.smf.Target = .{ .at = @max(at, 0), .name = stem };
        if (track) |id| if (c.project.trackIndex(id)) |i| {
            if (c.project.tracks.items[i].kind == .midi and song.tracks.len == 1) target.track = id else target.index = @intCast(i + 1);
        };
        c.midi_takes +%= 1;
        const Applier = struct {
            c: *Core,
            group: u64,
            pub fn apply(s: @This(), cmd: core.Command) !P.Applied {
                return s.c.applyGrouped(cmd, s.group, false);
            }
        };
        const group = 0x4D35_4D49_0000_0000 | @as(u64, c.midi_takes); // "M5MI" + counter
        const r = try io_mod.smf.importSong(&song, Applier{ .c = c, .group = group }, target, c.project.beats_per_bar, &io_mod.als.clip_palette);
        c.publish(false);
        if (song.tempo_changes > 0 or @abs(song.tempo_bpm - c.project.tempo_bpm) > 1e-6)
            std.log.info("MIDI file {s}: tempo {d:.2} BPM ({d} changes) not applied; song stays at {d:.2}", .{ stem, song.tempo_bpm, song.tempo_changes, c.project.tempo_bpm });
        return r;
    }

    // ------------------------------------------------------------------ UI status

    /// The engine's half of Settings ▸ Audio (the shell adds devices, names and permission).
    pub fn audioView(s: *const engine.Status) T.AudioView {
        var a: T.AudioView = .{ .running = s.running, .sample_rate = s.sample_rate, .n_inputs = @min(s.n_inputs, T.max_audio_inputs) };
        for (0..a.n_inputs) |k| a.in_peaks[k] = s.in_peaks[k];
        const ms: f32 = if (s.sample_rate > 0) @floatCast(1000 / s.sample_rate) else 0;
        a.in_latency_ms = @as(f32, @floatFromInt(s.in_latency)) * ms;
        a.out_latency_ms = @as(f32, @floatFromInt(s.out_latency)) * ms;
        a.overall_ms = @as(f32, @floatFromInt(s.rec_comp)) * ms;
        return a;
    }

    /// The UI status for this frame; `message` / `severity` are the shell's status line.
    pub fn status(c: *Core, message: []const u8, severity: T.Severity) T.Status {
        c.syncLoop();
        const s = c.eng.snapshot();
        const tracks = c.project.tracks.items;
        c.ui_meters.resize(c.gpa, tracks.len) catch c.ui_meters.clearRetainingCapacity();
        for (c.ui_meters.items, 0..) |*m, i| {
            m.* = .{};
            for (s.trackMeters()) |tm| if (tm.id == tracks[i].id) {
                m.peak = tm.peak;
                m.sess = .{ .clip = tm.sess.clip, .queued = tm.sess.queued, .queued_stop = tm.sess.queued_stop, .phase = tm.sess.phase, .on = tm.sess.override };
                break;
            };
        }
        return .{
            .playhead = s.playhead,
            .playing = s.playing,
            .recording = s.recording,
            .loop_on = c.loop.on,
            .punch_in = c.punch_in,
            .punch_out = c.punch_out,
            .metronome = c.metro_on,
            .metronome_db = c.metro_db,
            .overdub = c.overdub,
            .nudge = c.nudge,
            .loop_start = c.loop.start,
            .loop_end = c.loop.end,
            .meters = c.ui_meters.items,
            .master = .{ .peak = s.master_peak, .rms = s.master_rms },
            .param_values = c.liveParams(),
            .mod_values = c.liveMods(),
            .fx_gr = c.fxGr(),
            .reverb = c.reverbViews(),
            .analysis = c.analysisViews(),
            .auto_record = c.rec.armed,
            .session_capture = c.sess.capture,
            .slot_rec_track = if (c.sess.first()) |r| r.track else 0,
            .slot_rec_scene = if (c.sess.first()) |r| r.scene else 0,
            .rec_prefs = c.rec_prefs,
            .rec_live = c.liveViews(s.sample_rate),
            .live_notes = c.liveNotes(),
            .audio = audioView(&s),
            .message = message,
            .severity = severity,
        };
    }

    /// D110: note-ons played into armed MIDI tracks since the last status (the 3MAGIC grid turns
    /// those on a source track into balls).
    fn liveNotes(c: *Core) []const T.LiveNote {
        var buf: [64]engine.graph.midi.RecMsg = undefined;
        const n = c.eng.drainNoteTap(&buf);
        for (buf[0..n], 0..) |m, i| c.live_notes[i] = .{ .track = m.track, .tick = m.tick, .key = m.msg.bytes[1] & 0x7f, .velocity = @as(f32, @floatFromInt(m.msg.bytes[2] & 0x7f)) / 127 };
        return c.live_notes[0..n];
    }

    /// Normalised current value of a parameter (automation base).
    pub fn baseOf(c: *Core, addr: P.ParamAddr) ?f32 {
        const A = engine.automation;
        if (c.project.trackIndex(addr.owner)) |ti| {
            const t = &c.project.tracks.items[ti];
            return switch (addr.param) {
                P.params.track_gain => A.fromReal(.gain_db, t.gain_db),
                P.params.track_pan => A.fromReal(.pan, t.pan),
                P.params.track_width => A.fromReal(.width, t.width),
                else => null,
            };
        }
        const loc = c.project.findDevice(addr.owner) orelse return null;
        const d = &c.project.tracks.items[loc.track].devices.items[loc.device];
        return switch (d.kind) {
            .eq => blk: {
                const b = d.eq[@min(addr.param / 8, P.eq_bands - 1)];
                const f = A.eqField(addr.param);
                break :blk A.fromReal(f, switch (f) {
                    .eq_on => @as(f32, if (b.on) 1 else 0),
                    .eq_freq => b.freq_hz,
                    .eq_gain => b.gain_db,
                    else => b.q,
                });
            },
            .shaper => if (addr.param == P.params.shaper_phase) d.shape.phase else d.shape.depth,
            .plugin => c.host.vt.pluginValue(c.host.ctx, d.id, addr.param),
            // ---- M5 FX
            .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => blk: {
                const ss = core.fx.specs(P.fxKind(d.kind).?);
                if (addr.param >= ss.len) break :blk null;
                break :blk core.fx.toNorm(ss[addr.param], d.fx[addr.param]);
            },
        };
    }

    fn liveParams(c: *Core) []const T.ParamValue {
        c.live_params.clearRetainingCapacity();
        const x = c.eng.snapshot().playhead_sample;
        for (c.project.tracks.items) |t| {
            for (t.auto_lanes.items) |l| c.addLive(l.addr, x);
            for (t.routes.items) |r| c.addLive(r.addr, x);
        }
        return c.live_params.items;
    }

    fn addLive(c: *Core, addr: P.ParamAddr, x: i64) void {
        for (c.live_params.items) |v| if (v.addr.eql(addr)) return;
        const base = c.baseOf(addr) orelse return;
        const lv = engine.automation.liveValue(c.project, addr, base, x, c.sampleRate());
        c.live_params.append(c.gpa, .{ .addr = addr, .base = lv.base, .value = lv.value }) catch {};
    }

    fn liveMods(c: *Core) []const T.ModValue {
        c.live_mods.clearRetainingCapacity();
        const s = c.eng.snapshot();
        const x = s.playhead_sample;
        for (c.project.tracks.items) |t| for (t.modulators.items) |*m| {
            // Envelope followers depend on the rendered signal: only the audio thread knows them.
            const v = if (m.kind == .envelope_follower)
                (if (m.on) s.modValue(m.id) orelse 0 else 0)
            else
                engine.automation.modulatorAt(m, x, c.project.tempo_bpm, c.sampleRate(), c.project.beats_per_bar);
            c.live_mods.append(c.gpa, .{ .modulator = m.id, .value = v }) catch {};
        };
        return c.live_mods.items;
    }

    fn fxGr(c: *Core) []const T.FxGr {
        c.fx_gr.clearRetainingCapacity();
        for (c.project.tracks.items) |t| for (t.devices.items) |d| switch (d.kind) {
            // M5 pitch: a tune device's three slots carry detected Hz, corrected Hz, target note
            // native instruments: level + per-kind values (engine.fx.processInst)
            .compressor, .limiter, .multiband, .tune, .reverb, .deesser, .gate_trans, .sampler, .drums, .specimen, .fm, .station => if (c.eng.slots.fxs.find(d.id)) |b| {
                c.fx_gr.append(c.gpa, .{ .dev = d.id, .gr = b.grDb() }) catch {};
            },
            else => {},
        };
        return c.fx_gr.items;
    }

    fn reverbViews(c: *Core) []const T.ReverbView {
        comptime std.debug.assert(T.reverb_bins == dsp.reverb.view_bins);
        c.reverb_views.clearRetainingCapacity();
        const fs = c.sampleRate();
        for (c.project.tracks.items) |t| for (t.devices.items) |d| {
            if (d.kind != .reverb) continue;
            const prm = dsp.reverb.paramsOf(&d.fx, c.project.tempo_bpm, c.project.beats_per_bar, fs);
            var rv: T.ReverbView = .{ .dev = d.id };
            dsp.reverb.viewCurves(&prm, fs, &rv.decay_eq, &rv.decay_eff, &rv.post_db);
            rv.t60_1k = @floatCast(dsp.reverb.decayTime(&prm, 1000));
            if (c.eng.slots.fxs.find(d.id)) |b| switch (b.st) {
                .reverb => |z| {
                    const st = blk: {
                        for (c.reverb_state.items) |*x| if (x.dev == d.id) break :blk &x.st;
                        c.reverb_state.append(c.gpa, .{ .dev = d.id, .st = .{} }) catch break :blk null;
                        break :blk &c.reverb_state.items[c.reverb_state.items.len - 1].st;
                    };
                    if (st) |sv| {
                        dsp.reverb.analyze(&z.scope, fs, &prm, sv);
                        rv.spec_db = sv.spec_db;
                        rv.trail_db = sv.trail_db;
                        rv.live = true;
                    }
                },
                else => {},
            };
            c.reverb_views.append(c.gpa, rv) catch {};
        };
        return c.reverb_views.items;
    }

    /// D79: scope / correlation / spectrum / loudness / width data for the panels: the engine's
    /// pass-through taps, analysed on this thread.
    pub fn analysisViews(c: *Core) []const T.AnalysisView {
        comptime {
            std.debug.assert(T.analysis_bins == dsp.analysis.bins);
            std.debug.assert(T.analysis_pts == dsp.analysis.scope_pts);
            std.debug.assert(T.analysis_rows == dsp.analysis.spectro_rows);
            std.debug.assert(T.analysis_hist == dsp.analysis.hist_len);
        }
        c.analysis_views.clearRetainingCapacity();
        const now_ns = c.now();
        const dt: f32 = if (c.analysis_ns == 0) 1.0 / 60.0 else std.math.clamp(@as(f32, @floatFromInt(now_ns - c.analysis_ns)) * 1e-9, 0.001, 0.5);
        c.analysis_ns = now_ns;
        const fs: f32 = @floatCast(c.sampleRate());
        for (c.project.tracks.items) |t| for (t.devices.items) |d| {
            const kind = dsp.analysis.kindOf(d.kind) orelse continue;
            var av: T.AnalysisView = .{ .dev = d.id };
            const box = c.eng.slots.fxs.find(d.id) orelse {
                c.analysis_views.append(c.gpa, av) catch {};
                continue;
            };
            const tap: *const dsp.analysis.Tap = switch (box.st) {
                .tap => |z| z,
                else => continue,
            };
            const st = blk: {
                for (c.analysis_state.items) |x| if (x.dev == d.id) break :blk x.st;
                const z = c.gpa.create(dsp.analysis.State) catch continue;
                z.* = .{};
                c.analysis_state.append(c.gpa, .{ .dev = d.id, .st = z }) catch {
                    c.gpa.destroy(z);
                    continue;
                };
                break :blk z;
            };
            var fr: dsp.analysis.Frame = undefined;
            fr = .{};
            dsp.analysis.analyze(tap, kind, fs, dsp.analysis.paramsOf(kind, &d.fx), dt, st, &fr);
            dsp.analysis.fill(T.AnalysisView, &av, &fr, st);
            c.analysis_views.append(c.gpa, av) catch {};
        };
        return c.analysis_views.items;
    }

    // ------------------------------------------------------------------ parameter names / text

    /// `ui.ParamInfo` for the view (rings, lanes, tooltips).
    pub fn paramInfo(c: *Core) T.ParamInfo {
        return .{ .ctx = c, .describe = describeParam, .format = formatParam };
    }

    fn describeParam(ctx: ?*anyopaque, addr: P.ParamAddr) ?T.ParamDesc {
        const c: *Core = @ptrCast(@alignCast(ctx.?));
        if (c.project.trackIndex(addr.owner) != null) return switch (addr.param) {
            P.params.track_gain => .{ .name = "Gain", .unit = "dB", .default = engine.automation.fromReal(.gain_db, 0) },
            P.params.track_pan => .{ .name = "Pan", .default = 0.5 },
            P.params.track_width => .{ .name = "Width", .unit = "%", .default = 0.5 },
            else => null,
        };
        const loc = c.project.findDevice(addr.owner) orelse return null;
        const d = &c.project.tracks.items[loc.track].devices.items[loc.device];
        return switch (d.kind) {
            .eq => switch (addr.param % 8) {
                P.params.eq_on => .{ .name = "Band on", .steps = 1 },
                P.params.eq_freq => .{ .name = "Frequency", .unit = "Hz" },
                P.params.eq_gain => .{ .name = "Gain", .unit = "dB", .default = 0.5 },
                else => .{ .name = "Q" },
            },
            .shaper => .{ .name = if (addr.param == P.params.shaper_phase) "Phase" else "Depth", .default = if (addr.param == P.params.shaper_phase) 0 else 1 },
            .plugin => c.host.vt.pluginDesc(c.host.ctx, d.id, addr.param),
            // ---- M5 FX
            .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => blk: {
                const ss = core.fx.specs(P.fxKind(d.kind).?);
                if (addr.param >= ss.len) break :blk null;
                const sp = ss[addr.param];
                if (d.kind == .station) break :blk c.stationDesc(d, addr.param);
                const steps: u32 = switch (sp.scale) {
                    .choice => @intCast(sp.choices.len - 1),
                    .toggle => 1,
                    else => 0,
                };
                break :blk .{ .name = sp.name, .unit = sp.unit, .steps = steps, .default = core.fx.toNorm(sp, sp.def) };
            },
        };
    }

    /// D194: a station param's name depends on the types chosen ("Send 1 Delay Feedback"), so it is
    /// composed into a ring of buffers that outlives a frame's worth of names.
    fn stationDesc(c: *Core, d: *const core.Device, i: u32) T.ParamDesc {
        const S = core.station;
        const sp = S.specs[i];
        const b = &c.name_ring[c.name_at % c.name_ring.len];
        c.name_at +%= 1;
        var out: T.ParamDesc = .{ .name = S.label(&d.fx, i, b), .unit = "", .default = core.fx.toNorm(sp, sp.def) };
        if (S.dynOf(&d.fx, i)) |y| {
            out.default = y.def;
            if (y.kind == .int or y.kind == .sw) out.steps = @intFromFloat(@max(1, y.max - y.min));
        } else switch (sp.scale) {
            .choice, .step => out.steps = @intFromFloat(sp.max - sp.min),
            .toggle => out.steps = 1,
            else => {},
        }
        return out;
    }

    fn formatParam(ctx: ?*anyopaque, addr: P.ParamAddr, value: f32, buf: []u8) []const u8 {
        const c: *Core = @ptrCast(@alignCast(ctx.?));
        const A = engine.automation;
        if (c.project.trackIndex(addr.owner) != null) {
            return switch (addr.param) {
                P.params.track_gain => if (value <= 0) "-inf dB" else std.fmt.bufPrint(buf, "{d:.1} dB", .{A.toReal(.gain_db, value)}) catch "",
                P.params.track_width => std.fmt.bufPrint(buf, "{d:.0} %", .{A.toReal(.width, value) * 100}) catch "",
                else => std.fmt.bufPrint(buf, "{d:.2}", .{A.toReal(.pan, value)}) catch "",
            };
        }
        const loc = c.project.findDevice(addr.owner) orelse return "";
        const d = &c.project.tracks.items[loc.track].devices.items[loc.device];
        return switch (d.kind) {
            .eq => switch (A.eqField(addr.param)) {
                .eq_on => if (value >= 0.5) "on" else "off",
                .eq_freq => std.fmt.bufPrint(buf, "{d:.0} Hz", .{A.toReal(.eq_freq, value)}) catch "",
                .eq_gain => std.fmt.bufPrint(buf, "{d:.1} dB", .{A.toReal(.eq_gain, value)}) catch "",
                else => std.fmt.bufPrint(buf, "{d:.2}", .{A.toReal(.eq_q, value)}) catch "",
            },
            .shaper => std.fmt.bufPrint(buf, "{d:.0} %", .{value * 100}) catch "",
            .plugin => c.host.vt.pluginText(c.host.ctx, d.id, addr.param, value, buf) orelse (std.fmt.bufPrint(buf, "{d:.3}", .{value}) catch ""),
            // ---- M5 FX
            .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => blk: {
                const k = P.fxKind(d.kind).?;
                const ss = core.fx.specs(k);
                if (addr.param >= ss.len) break :blk "";
                if (k == .station) break :blk core.station.text(&d.fx, addr.param, core.fx.fromNorm(ss[addr.param], value), buf);
                break :blk core.fx.format(k, addr.param, core.fx.fromNorm(ss[addr.param], value), buf);
            },
        };
    }

    // ------------------------------------------------------------------ UI callbacks without state

    pub fn eqResponse(_: ?*anyopaque, bands: *const [P.eq_bands]core.EqBand, sample_rate: f64, freqs: []const f64, out_db: []f64) void {
        dsp.eq.curveDb(bands, 1, sample_rate, freqs, out_db);
    }
    pub fn shapeEval(_: ?*anyopaque, shape: *const P.Shape, u: f32) f32 {
        return @floatCast(dsp.shaper.evalCurve(shape, u));
    }
    pub fn stationLive(ctx: ?*anyopaque, id: core.Id, out: *[T.StationLive.scope_len]f32, src: *[2][T.StationLive.n_src]f32) bool {
        const c: *Core = @ptrCast(@alignCast(ctx.?));
        return c.eng.stationLive(id, out, src);
    }
    pub const station_available = engine.graph.fx.station.available;
    pub fn shaperScope(ctx: ?*anyopaque, id: core.Id, out: *[2][T.shaper_scope_bins]f32) bool {
        const c: *Core = @ptrCast(@alignCast(ctx.?));
        comptime std.debug.assert(T.shaper_scope_bins == dsp.shaper.scope_bins);
        return c.eng.shaperScope(id, out);
    }
};

test "record quantisation: grids in ticks, note starts snap to the nearest line" {
    const qt = core.time.ticks_per_quarter;
    try std.testing.expectEqual(@as(core.Tick, 0), Core.recQuantTicks(0));
    try std.testing.expectEqual(qt, Core.recQuantTicks(1)); // 1/4
    try std.testing.expectEqual(@divExact(qt, 4), Core.recQuantTicks(4)); // 1/16
    try std.testing.expectEqual(@divExact(qt, 6), Core.recQuantTicks(5)); // 1/16T
    try std.testing.expectEqual(T.rec_quant_labels.len, 7);
    const g = Core.recQuantTicks(4);
    try std.testing.expectEqual(g, Core.quantise(g + @divExact(g, 3), g));
    try std.testing.expectEqual(2 * g, Core.quantise(g + @divExact(2 * g, 3), g));
    try std.testing.expectEqual(@as(core.Tick, 0), Core.quantise(@divExact(g, 4), g));
}

test "live recording clip: its edge tracks the transport and the take's length is the recorded time (stereo 48 kHz input, 44.1 and 48 kHz projects, buffers 128 and 512)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]f64{ 44_100, 48_000 }) |proj_sr| for ([_]usize{ 128, 512 }) |block| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = proj_sr };
        defer p.deinit(gpa);
        var store = io_mod.MediaStore.init(gpa, io);
        defer store.deinit();
        var tracks: [4]core.Id = undefined;
        for (&tracks, 0..) |*t, k| {
            t.* = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("In") } })).created;
            _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t.*, .on = true } });
            _ = try p.apply(gpa, .{ .set_track_input = .{ .track = t.*, .input = @intCast(k % 2) } });
        }
        const e = try engine.Engine.create(gpa, .{ .io = io, .device = .none, .sample_rate = 48_000 });
        defer e.destroy();
        try e.setProjectDir(tmp.dir, "Rec.3daw");
        try e.publish(&p, &store);
        try e.transport(.{ .locate = core.time.quarters(4) });
        try e.transport(.record);
        const sr = e.sample_rate;
        var live: std.ArrayList(LiveTake) = .empty;
        defer {
            for (live.items) |*l| l.deinit(gpa);
            live.deinit(gpa);
        }
        var in_l: [512]f32 = undefined;
        var in_r: [512]f32 = undefined;
        var ol: [512]f32 = undefined;
        var or_: [512]f32 = undefined;
        const seconds = 3;
        const total = 48_000 * seconds;
        const frame_ticks = core.time.sampleToTick(48_000.0 / 60.0, p.tempo_bpm, sr); // one UI frame
        var pos: usize = 0;
        var buf: [256]engine.LivePeak = undefined;
        while (pos < total) : (pos += block) {
            for (in_l[0..block], in_r[0..block], 0..) |*a, *b, i| {
                const x: f32 = @floatCast(0.3 * @sin(@as(f64, @floatFromInt(pos + i)) * 0.05));
                a.* = x;
                b.* = -x;
            }
            e.processCycle(&.{ in_l[0..block], in_r[0..block] }, ol[0..block], or_[0..block]);
            while (true) {
                const n = e.drainLivePeaks(&buf);
                for (buf[0..n]) |b| {
                    const l = for (live.items) |*x| {
                        if (x.track == b.track) break x;
                    } else blk: {
                        try live.append(gpa, .{ .track = b.track, .take = b.take, .start = b.pos });
                        break :blk &live.items[live.items.len - 1];
                    };
                    try l.add(gpa, b);
                }
                if (n < buf.len) break;
            }
            // every frame: each live edge is within one UI frame of the transport
            const ph = e.snapshot().playhead;
            try std.testing.expectEqual(@as(usize, 4), live.items.len);
            for (live.items) |*l| try std.testing.expect(@abs(ph - l.end(p.tempo_bpm, sr)) <= frame_ticks);
        }
        try e.transport(.stop);
        e.processCycle(&.{}, ol[0..64], or_[0..64]);
        var takes: []engine.Take = &.{};
        var waited: usize = 0;
        while (takes.len < 4 and waited < 4000) : (waited += 5) {
            const more = try e.drainRecorded(gpa);
            defer gpa.free(more);
            const all = try gpa.alloc(engine.Take, takes.len + more.len);
            @memcpy(all[0..takes.len], takes);
            @memcpy(all[takes.len..], more);
            gpa.free(takes);
            takes = all;
            if (takes.len < 4) try io.sleep(.fromMilliseconds(5), .awake);
        }
        defer {
            for (takes) |*t| t.deinit(gpa);
            gpa.free(takes);
        }
        try std.testing.expectEqual(@as(usize, 4), takes.len);
        // the length is the time fed (≈3 s: whole blocks), whatever the project's rate
        const want_len = core.time.sampleToTick(@floatFromInt(pos), p.tempo_bpm, sr);
        for (takes) |*t| {
            try std.testing.expectEqual(@as(u64, pos), t.frames);
            const cmd = try t.commit(gpa, &p, &store);
            try std.testing.expect(@abs(cmd.add_clip.length - want_len) <= 1);
            try std.testing.expectEqual(core.time.quarters(4), cmd.add_clip.start);
        }
    };
}
