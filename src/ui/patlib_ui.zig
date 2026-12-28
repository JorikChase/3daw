//! D94 genre pattern library: the togglable list beside the step sequencer (closed by default,
//! the "Patterns" chip opens it). Browse by genre (‹ genre ›, wheel scrolls the list), click a
//! pattern to audition it on the clip's track (looping; click again or pick another to stop),
//! double-click to apply it to the current MIDI clip (no clip: a new one on the selected MIDI
//! track), or drag it onto the step grid, an arrangement MIDI clip, an empty spot of a MIDI
//! track's lane (a new clip there) or a Sampler Rack panel. On a track with a Sampler Rack each
//! drum role plays the pad that names it (`patterns.padMap`). Import… reads `.zon` pattern files
//! (also dropped on the list), Export writes the current clip as one.
//!
//! The format, the shipped files and rendering live in `src/io/patterns.zig` (module
//! `patterns`, shared with io); this file is the list, the apply step and the audition player.
const std = @import("std");
const core = @import("core");
const pf = @import("patterns");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const piano = @import("piano_ui.zig");
const pat = @import("pattern_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const M = core.project;
const Tick = core.Tick;
const tpq = core.time.ticks_per_quarter;

/// List controls (Target `.pat_ctl`).
pub const Ctl = enum(u8) { genre_prev, genre_next, import, export_ };

fn ctlLabel(c: Ctl) []const u8 {
    return switch (c) {
        .genre_prev => "<",
        .genre_next => ">",
        .import => "Import…",
        .export_ => "Export",
    };
}

/// Row height of a pattern (name + mini step preview), in pt.
pub const row_h: f32 = 40;
/// Most lanes the mini preview shows.
const preview_lanes = 4;
/// An audition loops at most this long (a forgotten preview stops by itself).
const audition_max_s: f64 = 30;

const Off = struct { key: u8, at: f64 };

pub const Audition = struct {
    index: u16,
    track: Id,
    /// Host time of its start (ns); 0 = starts on the next tick.
    t0: u64 = 0,
    hits: []pf.Hit,
    /// Pattern length in seconds at the song tempo.
    loop_s: f64,
    tick_s: f64,
    /// Next hit to play and the pass it belongs to.
    next: usize = 0,
    pass: u32 = 0,
    offs: [64]Off = undefined,
    n_offs: usize = 0,
};

/// A clip created by a drop / double-click, waiting to exist so the pattern can go into it.
pub const Pending = struct { track: Id, start: Tick, index: u16, group: u64, frames: u8 = 0 };

pub const LibState = struct {
    lib: ?pf.Library = null,
    failed: bool = false,
    /// Files compiled into the build (the rest were imported).
    shipped: usize = 0,
    genre: u16 = 0,
    sel: ?u16 = null,
    scroll: u16 = 0,
    aud: ?Audition = null,
    pending: ?Pending = null,
    /// Where the list was drawn (wheel scrolls it, .zon drops import into it).
    panel: Rect = .{},
    msg_buf: [160]u8 = undefined,
    msg_len: u8 = 0,
    /// Applies done (MCP / tests read it back).
    applied: u32 = 0,
    /// Notes the last audition step sent (tests).
    aud_notes: u32 = 0,

    pub fn deinit(s: *LibState, gpa: std.mem.Allocator) void {
        if (s.aud) |a| gpa.free(a.hits);
        s.aud = null;
        if (s.lib) |*l| l.deinit();
        s.lib = null;
    }

    pub fn msg(s: *const LibState) []const u8 {
        return s.msg_buf[0..s.msg_len];
    }

    fn say(s: *LibState, comptime fmt: []const u8, args: anytype) void {
        const m = std.fmt.bufPrint(&s.msg_buf, fmt, args) catch s.msg_buf[0..];
        s.msg_len = @intCast(m.len);
    }
};

// ------------------------------------------------------------------ the library

/// The library, parsed on first use (shipped files embedded in the build).
pub fn lib(v: *View) ?*pf.Library {
    const s = &v.pr.pat;
    if (s.lib == null and !s.failed) {
        s.lib = pf.loadLibrary(v.gpa) catch {
            s.failed = true;
            return null;
        };
        s.shipped = s.lib.?.files.len;
    }
    return if (s.lib) |*l| l else null;
}

/// Flat index of the first pattern of genre (file) `g`.
pub fn genreStart(l: *const pf.Library, g: usize) usize {
    var n: usize = 0;
    for (l.files[0..@min(g, l.files.len)]) |f| n += f.patterns.len;
    return n;
}

/// Genre (file) index of flat pattern index `i`.
pub fn genreOf(l: *const pf.Library, i: usize) usize {
    var k = i;
    for (l.files, 0..) |f, g| {
        if (k < f.patterns.len) return g;
        k -= f.patterns.len;
    }
    return 0;
}

/// Parse `src` (a pattern file's text) into the library and show its genre. Errors name the
/// problem for the user (the caller reports them).
pub fn importText(v: *View, name: []const u8, src: []const u8) !void {
    const l = lib(v) orelse return error.NoLibrary;
    const a = l.arena.allocator();
    const z = try a.dupeZ(u8, src);
    const f = try pf.parse(a, z, null);
    if (f.patterns.len == 0) return error.EmptyPatternFile;
    try l.add(f);
    const s = &v.pr.pat;
    s.genre = @intCast(l.files.len - 1);
    s.scroll = 0;
    s.sel = @intCast(genreStart(l, s.genre));
    v.pr.pat_lib = true;
    s.say("Imported {d} pattern(s) from {s}", .{ f.patterns.len, std.fs.path.basename(name) });
}

/// Report an import failure in the list.
pub fn importFailed(v: *View, name: []const u8, err: anyerror) void {
    v.pr.pat.say("{s}: not a pattern file ({t})", .{ std.fs.path.basename(name), err });
}

// ------------------------------------------------------------------ targets of a pattern

/// The track's Sampler Rack (native drum rack instrument), if any.
fn rackOf(tr: *const core.Track) ?Id {
    return pat.drumRack(tr);
}

/// Role → key for `tr`: its Sampler Rack's pads (by name, GM key, free pads), else GM.
pub fn keysFor(tr: *const core.Track, buf: []M.Pad) pf.KeyMap {
    const dev = rackOf(tr) orelse return pf.gmMap();
    var n: usize = 0;
    for (tr.pads.items) |pd| if (pd.device == dev and n < buf.len) {
        buf[n] = pd;
        n += 1;
    };
    return pf.padMap(buf[0..n]);
}

/// What of a pattern goes onto `tr`: a drum rack (or no tonal instrument) gets the drums; a
/// track with a pitched instrument gets the bass / chords when the pattern has them.
pub fn optsFor(tr: *const core.Track, pt: *const pf.Pattern, buf: []M.Pad) pf.RenderOpts {
    if (rackOf(tr) != null) return .{ .keys = keysFor(tr, buf), .bass = false, .chords = false };
    var tonal_inst = false;
    for (tr.devices.items) |d| if (d.instrument and d.kind != .drums) {
        tonal_inst = true;
    };
    if (tonal_inst and (pt.bass != null or pt.chords != null)) return .{ .drums = false };
    return .{};
}

/// Put pattern `index` into clip `c`: the clip's notes in its window are replaced by the pattern,
/// repeated over the clip (a clip shorter than the pattern grows to it). One undo step.
pub fn applyTo(v: *View, p: *const core.Project, c: Id, index: usize) bool {
    return applyGrouped(v, p, c, index, null);
}

/// `applyTo` in undo group `g` (the new clip's group: clip + pattern = one undo step).
fn applyGrouped(v: *View, p: *const core.Project, c: Id, index: usize, g: ?u64) bool {
    const l = lib(v) orelse return false;
    const e = l.at(index) orelse return false;
    const cl = piano.clipOf(p, c) orelse return false;
    const pt = e.pattern;
    var pads: [128]M.Pad = undefined;
    const o = optsFor(cl.tr, pt, &pads);
    const a = v.batch.allocator();
    const hits = pf.render(a, pt, o) catch return false;
    const plen = pt.ticks();
    if (plen <= 0) return false;
    const group = g orelse newGroup(v);
    var win = cl.clip.length;
    if (win < plen) {
        v.edit(.{ .trim_midi_clip = .{ .clip = c, .start = cl.clip.start, .length = plen, .offset = cl.clip.offset } }, group);
        win = plen;
    }
    const off = cl.clip.offset;
    // the clip's notes in its window go
    var ids: std.ArrayList(Id) = .empty;
    for (cl.nt.notes.items) |n| if (n.clip == cl.key and n.tick >= off and n.tick < off + win) ids.append(a, n.id) catch return false;
    if (ids.items.len > 0) v.edit(.{ .remove_notes = .{ .notes = ids.items } }, group);
    // the pattern, repeated over the window (only whole hits inside it)
    var news: std.ArrayList(M.NewNote) = .empty;
    var rep: Tick = 0;
    while (rep * plen < win) : (rep += 1) for (hits) |h| {
        const t = rep * plen + h.tick;
        if (t >= win) continue;
        news.append(a, .{ .tick = off + t, .length = @min(h.length, win - t), .key = h.key, .velocity = std.math.clamp(h.velocity, 1.0 / 127.0, 1) }) catch return false;
    };
    if (news.items.len > 0) v.edit(.{ .add_notes = .{ .clip = c, .notes = news.items } }, group);
    if (cl.clip.name.len == 0) v.edit(.{ .rename_midi_clip = .{ .clip = c, .name = core.Name.from(pt.name) } }, group);
    const s = &v.pr.pat;
    s.applied +%= 1;
    s.sel = @intCast(index);
    var mb: [96]u8 = undefined;
    s.say("{s} → {s}{s}", .{ pt.name, cl.clip.name.slice(), if (rackOf(cl.tr) != null) mapLine(&o.keys, cl.tr, &mb) else "" });
    return true;
}

fn newGroup(v: *View) u64 {
    v.drag_serial +%= 1;
    return 0x5041_5400_0000_0000 | @as(u64, v.drag_serial);
}

/// " (kick C1, snare D1 …)": the pads the pattern's roles landed on.
fn mapLine(keys: *const pf.KeyMap, tr: *const core.Track, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(" · ") catch {};
    for ([_]pf.Role{ .kick, .snare, .clap, .hat, .open_hat }, 0..) |r, i| {
        const k = keys.get(r);
        var nb: [8]u8 = undefined;
        w.print("{s}{t} {s}", .{ if (i > 0) ", " else "", r, pat.padName(tr, k) orelse piano.keyName(k, &nb) }) catch break;
    }
    return w.buffered();
}

/// Pattern `index` onto track `ti`: into the MIDI clip `clip` if given, else a new clip at
/// `at` (applied once it exists).
fn applyToTrack(v: *View, p: *const core.Project, ti: usize, clip: ?Id, at: Tick, index: usize) void {
    const tr = &p.tracks.items[ti];
    if (tr.kind != .midi) {
        v.pr.pat.say("Patterns go on MIDI tracks", .{});
        return;
    }
    if (clip) |c| {
        if (applyTo(v, p, c, index)) {
            v.pr.clip = c;
            v.pr.sel_clip = c;
        }
        return;
    }
    const l = lib(v) orelse return;
    const e = l.at(index) orelse return;
    const bar: Tick = 4 * tpq;
    const len = @max(e.pattern.ticks(), bar);
    const g = newGroup(v);
    v.edit(.{ .add_midi_clip = .{ .track = tr.id, .start = at, .length = len, .name = core.Name.from(e.pattern.name) } }, g);
    v.pr.pat.pending = .{ .track = tr.id, .start = at, .index = @intCast(index), .group = g };
}

/// Where a new clip for a double-clicked pattern goes on track `ti`: after its last MIDI clip
/// (on a bar line), else at 0.
fn freeSpot(p: *const core.Project, ti: usize) Tick {
    var end: Tick = 0;
    for (p.tracks.items[ti].midi_clips.items) |c| end = @max(end, c.start + c.length);
    const bar: Tick = 4 * tpq;
    return @divFloor(end + bar - 1, bar) * bar;
}

/// Double-click / Enter: onto the current clip, else a new clip on the selected MIDI track.
pub fn applyHere(v: *View, p: *const core.Project, index: usize) void {
    if (pat.currentClip(v, p)) |c| {
        _ = applyTo(v, p, c, index);
        return;
    }
    const ti = p.trackIndex(v.sel_track orelse {
        v.pr.pat.say("Select a MIDI track or clip first", .{});
        return;
    }) orelse return;
    applyToTrack(v, p, ti, null, freeSpot(p, ti), index);
}

// ------------------------------------------------------------------ audition

fn stopAudition(v: *View) void {
    const s = &v.pr.pat;
    const a = &(s.aud orelse return);
    for (a.offs[0..a.n_offs]) |o| v.req(.{ .audition = .{ .track = a.track, .key = o.key, .on = false } });
    v.gpa.free(a.hits);
    s.aud = null;
}

/// The track an audition plays on: the current clip's, else the selected MIDI track.
fn auditionTrack(v: *const View, p: *const core.Project) ?usize {
    if (pat.currentClip(v, p)) |c| if (M.findMidiClip(p, c)) |loc| return loc.track;
    const ti = p.trackIndex(v.sel_track orelse return null) orelse return null;
    return if (p.tracks.items[ti].kind == .midi) ti else null;
}

/// Start (or, for the one playing, stop) the audition of pattern `index`.
pub fn audition(v: *View, p: *const core.Project, index: usize) void {
    const s = &v.pr.pat;
    const same = if (s.aud) |a| a.index == index else false;
    stopAudition(v);
    if (same) return;
    const l = lib(v) orelse return;
    const e = l.at(index) orelse return;
    const ti = auditionTrack(v, p) orelse {
        s.say("Select a MIDI track to hear patterns", .{});
        return;
    };
    const tr = &p.tracks.items[ti];
    var pads: [128]M.Pad = undefined;
    const hits = pf.render(v.gpa, e.pattern, optsFor(tr, e.pattern, &pads)) catch return;
    const tick_s = 60.0 / @max(20.0, p.tempo_bpm) / @as(f64, @floatFromInt(tpq));
    s.aud = .{ .index = @intCast(index), .track = tr.id, .hits = hits, .tick_s = tick_s, .loop_s = @as(f64, @floatFromInt(e.pattern.ticks())) * tick_s };
    s.sel = @intCast(index);
}

/// Per frame: the audition player (note on / off at their times, looping) and pending applies.
pub fn tick(v: *View, p: *const core.Project) void {
    tickAt(v, p, v.anim.now_ns);
}

pub fn tickAt(v: *View, p: *const core.Project, now: u64) void {
    const s = &v.pr.pat;
    if (s.pending) |*pd| {
        pd.frames +|= 1;
        if (p.trackIndex(pd.track)) |ti| for (p.tracks.items[ti].midi_clips.items) |c| if (c.start == pd.start) {
            const index = pd.index;
            const g = pd.group;
            s.pending = null;
            if (applyGrouped(v, p, c.id, index, g)) {
                v.pr.clip = c.id;
                v.pr.sel_clip = c.id;
                v.sel_track = p.tracks.items[ti].id;
            }
            break;
        };
        if (s.pending) |pp| if (pp.frames > 30) {
            s.pending = null;
        };
    }
    const a = &(s.aud orelse return);
    if (now == 0) return; // headless: no clock (tests drive tickAt)
    if (p.trackIndex(a.track) == null) return stopAudition(v);
    if (a.t0 == 0) a.t0 = now;
    const t = @as(f64, @floatFromInt(now - a.t0)) / 1e9;
    if (t > audition_max_s) return stopAudition(v);
    // note offs due
    var k: usize = 0;
    while (k < a.n_offs) {
        if (a.offs[k].at <= t) {
            v.req(.{ .audition = .{ .track = a.track, .key = a.offs[k].key, .on = false } });
            a.offs[k] = a.offs[a.n_offs - 1];
            a.n_offs -= 1;
        } else k += 1;
    }
    // hits due (catch up at most one pass)
    var sent: u32 = 0;
    while (a.hits.len > 0) {
        const h = a.hits[a.next];
        const at = @as(f64, @floatFromInt(a.pass)) * a.loop_s + @as(f64, @floatFromInt(h.tick)) * a.tick_s;
        if (at > t) break;
        if (t - at < a.loop_s) {
            // retrigger: a key still sounding is released first
            for (a.offs[0..a.n_offs]) |*o| if (o.key == h.key) {
                v.req(.{ .audition = .{ .track = a.track, .key = o.key, .on = false } });
                o.at = std.math.inf(f64);
            };
            v.req(.{ .audition = .{ .track = a.track, .key = h.key, .velocity = h.velocity, .on = true } });
            sent += 1;
            if (a.n_offs < a.offs.len) {
                a.offs[a.n_offs] = .{ .key = h.key, .at = at + @min(@as(f64, @floatFromInt(h.length)) * a.tick_s, 0.5) };
                a.n_offs += 1;
            }
        }
        a.next += 1;
        if (a.next == a.hits.len) {
            a.next = 0;
            a.pass += 1;
        }
    }
    // offs already released by a retrigger
    k = 0;
    while (k < a.n_offs) {
        if (std.math.isInf(a.offs[k].at)) {
            a.offs[k] = a.offs[a.n_offs - 1];
            a.n_offs -= 1;
        } else k += 1;
    }
    s.aud_notes +%= sent;
}

// ------------------------------------------------------------------ export

/// The current clip as a pattern file (ZON), on the batch arena; null if there is no clip.
pub fn exportZon(v: *View, p: *const core.Project) ?struct { name: []const u8, zon: []const u8 } {
    const c = pat.currentClip(v, p) orelse return null;
    const cl = piano.clipOf(p, c) orelse return null;
    const a = v.batch.allocator();
    var notes: std.ArrayList(pf.ExportNote) = .empty;
    const off = cl.clip.offset;
    for (cl.nt.notes.items) |n| if (n.clip == cl.key and n.tick >= off and n.tick < off + cl.clip.length)
        notes.append(a, .{ .tick = n.tick - off, .length = n.length, .key = n.key, .velocity = n.velocity }) catch return null;
    var pads: [128]M.Pad = undefined;
    const name = if (cl.clip.name.len > 0) cl.clip.name.slice() else "Pattern";
    const pt = pf.fromNotes(a, notes.items, cl.clip.length, name, keysFor(cl.tr, &pads), 4, .{ 4, 4 }) catch return null;
    const one = a.alloc(pf.Pattern, 1) catch return null;
    one[0] = pt;
    const f: pf.File = .{ .genre = "My patterns", .about = "Exported from 3DAW", .patterns = one };
    const zon = pf.write(a, &f) catch return null;
    const fname = std.fmt.allocPrint(a, "{s}.zon", .{name}) catch return null;
    return .{ .name = fname, .zon = zon };
}

// ------------------------------------------------------------------ drawing

fn ctlRect(x: f32, y: f32, w: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = pat.min_hit };
}

pub fn draw_(v: *View, e: *draw.Emitter, p: *const core.Project, lr: Rect, clip: Rect) void {
    const t = &v.tok;
    const s = &v.pr.pat;
    s.panel = lr;
    e.rect(lr, t.surface_inset, t.radius_sm, clip);
    const l = lib(v) orelse {
        e.text(.micro, "The pattern library did not load", lr.x + 8, lr.y + 16, t.text_dim, lr);
        return;
    };
    if (l.files.len == 0) return;
    s.genre = @min(s.genre, @as(u16, @intCast(l.files.len - 1)));
    const f = l.files[s.genre];
    const pad: f32 = 4;
    // row 1: Import… / Export
    var y = lr.y + pad;
    {
        var x = lr.x + pad;
        for ([_]Ctl{ .import, .export_ }) |c| {
            const lab = ctlLabel(c);
            const w = @max(pat.min_hit, e.measure(.micro, lab) + 14);
            const r = ctlRect(x, y, w);
            const hov = v.hover == .pat_ctl and v.hover.pat_ctl == @intFromEnum(c);
            e.rect(r, if (hov) t.surface_hover else t.surface_raised, @min(6, r.h / 3), lr);
            e.text(.micro, lab, r.x + (r.w - e.measure(.micro, lab)) / 2, r.y + r.h / 2 + 3.5, t.text_primary, r);
            v.node(.{ .pat_ctl = @intFromEnum(c) }, r, lr);
            x += w + 3;
        }
        var cb: [24]u8 = undefined;
        const cnt = std.fmt.bufPrint(&cb, "{d}", .{l.count()}) catch "";
        e.text(.micro, cnt, lr.x + lr.w - pad - e.measure(.micro, cnt) - 2, y + pat.min_hit / 2 + 3.5, t.text_dim, lr);
    }
    // row 2: ‹ genre (n) ›
    y += pat.min_hit + 3;
    {
        const wbtn = pat.min_hit;
        const rp = ctlRect(lr.x + pad, y, wbtn);
        const rn = ctlRect(lr.x + lr.w - pad - wbtn, y, wbtn);
        for ([_]struct { Ctl, Rect }{ .{ .genre_prev, rp }, .{ .genre_next, rn } }) |cr| {
            const hov = v.hover == .pat_ctl and v.hover.pat_ctl == @intFromEnum(cr[0]);
            e.rect(cr[1], if (hov) t.surface_hover else t.surface_raised, @min(6, cr[1].h / 3), lr);
            const lab = ctlLabel(cr[0]);
            e.text(.xs_medium, lab, cr[1].x + (cr[1].w - e.measure(.xs_medium, lab)) / 2, cr[1].y + cr[1].h / 2 + 4, t.text_primary, cr[1]);
            v.node(.{ .pat_ctl = @intFromEnum(cr[0]) }, cr[1], lr);
        }
        var gb: [80]u8 = undefined;
        const imported = s.genre >= s.shipped;
        const g = std.fmt.bufPrint(&gb, "{s}{s} · {d}", .{ f.genre, if (imported) " (imported)" else "", f.patterns.len }) catch f.genre;
        const gx0 = rp.x + rp.w + 4;
        const gw = rn.x - 4 - gx0;
        const gr = Rect{ .x = gx0, .y = y, .w = gw, .h = pat.min_hit };
        e.text(.xs_medium, g, gx0 + @max(0, (gw - e.measure(.xs_medium, g)) / 2), y + pat.min_hit / 2 + 4, t.text_primary, gr);
    }
    y += pat.min_hit + 4;
    // footer: the last message (applied / imported / why not)
    const foot_h: f32 = if (s.msg_len > 0) 18 else 0;
    const list = Rect{ .x = lr.x, .y = y, .w = lr.w, .h = @max(0, lr.y + lr.h - y - foot_h - pad) };
    const rh = row_h;
    const vis: usize = @intFromFloat(@max(1, @floor(list.h / rh)));
    const n = f.patterns.len;
    s.scroll = @min(s.scroll, @as(u16, @intCast(n -| vis)));
    const g0 = genreStart(l, s.genre);
    for (f.patterns[s.scroll..], s.scroll..) |*pt, k| {
        const ry = list.y + @as(f32, @floatFromInt(k - s.scroll)) * rh;
        if (ry + rh > list.y + list.h + 0.5) break;
        const idx: u16 = @intCast(g0 + k);
        drawRow(v, e, pt, idx, .{ .x = lr.x + pad, .y = ry, .w = lr.w - 2 * pad, .h = rh - 3 }, list);
    }
    if (n > vis) {
        // scroll position: a thin bar at the right edge
        const frac_h = list.h * @as(f32, @floatFromInt(vis)) / @as(f32, @floatFromInt(n));
        const fy = list.y + (list.h - frac_h) * @as(f32, @floatFromInt(s.scroll)) / @as(f32, @floatFromInt(n - vis));
        e.rect(.{ .x = lr.x + lr.w - 3, .y = fy, .w = 2, .h = frac_h }, t.text_dim, 1, lr);
    }
    if (foot_h > 0) e.text(.micro, s.msg(), lr.x + pad + 2, lr.y + lr.h - pad - 5, t.text_secondary, lr);
    _ = p;
}

fn drawRow(v: *View, e: *draw.Emitter, pt: *const pf.Pattern, idx: u16, r: Rect, clip: Rect) void {
    const t = &v.tok;
    const s = &v.pr.pat;
    const sel = s.sel != null and s.sel.? == idx;
    const playing = if (s.aud) |a| a.index == idx else false;
    const hov = v.hover == .pattern_preset and v.hover.pattern_preset == idx;
    const pressed = v.pressed == .pattern_preset and v.pressed.pattern_preset == idx;
    // D93: button-like rows (raised, hover lift, press squash)
    const rr = if (pressed) Rect{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = r.h - 2 } else r;
    e.rect(rr, if (sel) tk.mix(t.surface_raised, t.accent, 0.3) else if (hov) t.surface_hover else t.surface_raised, @min(7, rr.h / 4), clip);
    v.node(.{ .pattern_preset = idx }, rr, clip);
    // play / stop button at the right
    const pb = Rect{ .x = rr.x + rr.w - pat.min_hit - 3, .y = rr.y + (rr.h - pat.min_hit) / 2, .w = pat.min_hit, .h = pat.min_hit };
    const phov = v.hover == .pat_play and v.hover.pat_play == idx;
    e.rect(pb, if (playing) t.accent else if (phov) t.surface_hover else tk.mix(t.surface_raised, 0xff000000, 0.15), pb.h / 2, clip);
    const gc = if (playing) vw.inkOn(t, t.accent) else t.text_primary;
    if (playing) e.rect(.{ .x = pb.x + 8, .y = pb.y + 8, .w = pb.w - 16, .h = pb.h - 16 }, gc, 1.5, clip) else e.triangle(.{ .x = pb.x + 9, .y = pb.y + 7, .w = pb.w - 16, .h = pb.h - 14 }, gc, clip);
    v.node(.{ .pat_play = idx }, pb, clip);
    // name + variation
    const tx = rr.x + 7;
    const name_r = Rect{ .x = rr.x, .y = rr.y, .w = pb.x - rr.x - 4, .h = rr.h };
    e.text(.xs_medium, pt.name, tx, rr.y + 14, t.text_primary, name_r);
    // mini step preview: up to four lanes, one tick per step (velocity = brightness)
    const px0 = tx;
    const pw = pb.x - 6 - px0;
    const py0 = rr.y + 19;
    const lh: f32 = 3;
    var buf: [1024]u8 = undefined;
    var lane_n: usize = 0;
    const col = tk.fromRgb24(0x9b7bff);
    for (pt.lanes) |ln| {
        if (lane_n == preview_lanes) break;
        var n: usize = 0;
        for (ln.steps) |ch| if (ch != '|' and ch != ' ') {
            if (n < buf.len) buf[n] = ch;
            n += 1;
        };
        if (n == 0) continue;
        const sw = pw / @as(f32, @floatFromInt(n));
        const ly = py0 + @as(f32, @floatFromInt(lane_n)) * (lh + 1);
        for (buf[0..@min(n, buf.len)], 0..) |ch, i| {
            const a: f32 = switch (ch) {
                'X' => 1,
                'x', '?' => 0.8,
                'o' => 0.55,
                'g' => 0.3,
                '-' => 0.2,
                else => 0,
            };
            if (a == 0) continue;
            e.rect(.{ .x = px0 + @as(f32, @floatFromInt(i)) * sw, .y = ly, .w = @max(1, sw - 1), .h = lh }, tk.withAlpha(if (sel) t.accent else col, @intFromFloat(255 * a)), 0.5, name_r);
        }
        lane_n += 1;
    }
    const tag: []const u8 = switch (pt.variation) {
        .a => "",
        .b => "B",
        .fill => "Fill",
    };
    if (tag.len > 0) e.text(.micro, tag, pb.x - 6 - e.measure(.micro, tag), rr.y + 13, t.text_dim, name_r);
}

// ------------------------------------------------------------------ input

pub fn ctl(v: *View, p: *const core.Project, c: Ctl) void {
    const s = &v.pr.pat;
    const l = lib(v) orelse return;
    switch (c) {
        .genre_prev, .genre_next => {
            const n: u16 = @intCast(l.files.len);
            if (n == 0) return;
            s.genre = if (c == .genre_next) (s.genre + 1) % n else (s.genre + n - 1) % n;
            s.scroll = 0;
        },
        .import => v.req(.{ .pattern_file = .{ .import = &.{} } }),
        .export_ => if (exportZon(v, p)) |x| {
            v.req(.{ .pattern_file = .{ .export_zon = .{ .name = x.name, .zon = x.zon } } });
        } else s.say("Select a MIDI clip to export", .{}),
    }
}

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32, y: f32, clicks: u8) void {
    switch (target) {
        .pat_ctl => |c| ctl(v, p, @enumFromInt(c)),
        .pat_play => |k| audition(v, p, k),
        .pattern_preset => |k| {
            if (clicks >= 2) {
                stopAudition(v);
                applyHere(v, p, k);
                return;
            }
            // Live's browser: a click previews (again = stop); a drag carries the pattern
            audition(v, p, k);
            v.pr.pat.sel = k;
            v.drag = .{ .patlib_drag = .{ .index = k, .x0 = x, .y0 = y, .dragging = false } };
        },
        else => {},
    }
}

pub fn pointerDrag(v: *View, x: f32, y: f32) void {
    switch (v.drag) {
        .patlib_drag => |*d| if (@abs(x - d.x0) + @abs(y - d.y0) > 4) {
            d.dragging = true;
        },
        else => {},
    }
}

/// Drop a dragged pattern: on the step grid (the current clip), an arrangement MIDI clip, a
/// MIDI track's lane (a new clip at the snapped drop point), a Sampler Rack panel (its track's
/// current clip, else a new clip).
pub fn pointerUp(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32) void {
    const d = switch (v.drag) {
        .patlib_drag => |d| d,
        else => return,
    };
    if (!d.dragging) return;
    if (v.pr.pat.panel.contains(x, y)) return; // dropped back on the list
    stopAudition(v);
    const target = v.hitTest(x, y);
    switch (target) {
        .step_cell, .step_row => if (pat.currentClip(v, p)) |c| {
            _ = applyTo(v, p, c, d.index);
            return;
        },
        .midi_clip => |c| if (M.findMidiClip(p, c)) |loc| return applyToTrack(v, p, loc.track, c, 0, d.index),
        else => {},
    }
    if (@import("inst_ui.zig").dropTarget(target)) |dt| {
        for (p.tracks.items, 0..) |*tr, ti| for (tr.devices.items) |dv| if (dv.id == dt.dev) {
            const cur = pat.currentClip(v, p);
            const on_track = if (cur) |c| (if (M.findMidiClip(p, c)) |loc| loc.track == ti else false) else false;
            if (on_track) return applyToTrack(v, p, ti, cur, 0, d.index);
            if (tr.midi_clips.items.len > 0) return applyToTrack(v, p, ti, tr.midi_clips.items[0].id, 0, d.index);
            return applyToTrack(v, p, ti, null, 0, d.index);
        };
    }
    if (L.lanes.contains(x, y)) {
        const ti = v.trackAtY(L, p, y) orelse return;
        const at = @max(0, v.snap(v.xToTick(L, x), .{}));
        // onto a MIDI clip of the lane
        for (p.tracks.items[ti].midi_clips.items) |c| if (at >= c.start and at < c.start + c.length) return applyToTrack(v, p, ti, c.id, 0, d.index);
        applyToTrack(v, p, ti, null, at, d.index);
    }
}

/// Wheel over the list scrolls it.
pub fn scrolled(v: *View, x: f32, y: f32, dy: f32) bool {
    if (!v.pr.pat_lib) return false;
    const s = &v.pr.pat;
    if (!s.panel.contains(x, y) or s.panel.w <= 0) return false;
    if (dy > 0) s.scroll +|= 1 else if (dy < 0) s.scroll -|= 1;
    return true;
}

/// `.zon` files dropped on the open list import into it.
pub fn dropFiles(v: *View, x: f32, y: f32, paths: []const []const u8) bool {
    if (!v.pr.pat_lib or !v.pr.pat.panel.contains(x, y) or v.pr.pat.panel.w <= 0) return false;
    for (paths) |pth| if (!std.ascii.endsWithIgnoreCase(pth, ".zon")) return false;
    v.req(.{ .pattern_file = .{ .import = paths } });
    return true;
}

/// Closing the list stops its audition.
pub fn closed(v: *View) void {
    stopAudition(v);
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    if (!v.pr.pat_lib) return;
    const put = View.put;
    const F = std.fmt.bufPrint;
    const s = &v.pr.pat;
    const l = if (s.lib) |*x| x else return;
    if (l.files.len == 0) return;
    var idb: [96]u8 = undefined;
    var vb: [400]u8 = undefined;
    const g = l.files[@min(s.genre, l.files.len - 1)];
    var gl: std.Io.Writer = .fixed(&vb);
    try gl.print("{{\"genre\":\"{s}\",\"genres\":[", .{g.genre});
    for (l.files, 0..) |f, i| try gl.print("{s}\"{s}\"", .{ if (i > 0) "," else "", f.genre });
    try gl.print("],\"patterns\":{d},\"applied\":{d},\"auditioning\":", .{ l.count(), s.applied });
    if (s.aud) |a| try gl.print("{d}", .{a.index}) else try gl.writeAll("null");
    try gl.print(",\"audition_notes\":{d},\"message\":", .{s.aud_notes});
    try std.json.Stringify.value(s.msg(), .{}, &gl);
    try gl.writeAll("}");
    try put(w, first, filter, .{ .id = "patlib", .parent = "step_seq", .role = "list", .name = "Pattern library", .rect = s.panel, .visible = s.panel.w > 0, .value = gl.buffered() });
    for (std.enums.values(Ctl)) |c| {
        const n = v.findNode(.{ .pat_ctl = @intFromEnum(c) }) orelse continue;
        try put(w, first, filter, .{ .id = try F(&idb, "patlib.{s}", .{@tagName(c)}), .parent = "patlib", .role = "button", .name = ctlLabel(c), .rect = n.rect, .visible = true, .actions = "[\"click\"]" });
    }
    const g0 = genreStart(l, s.genre);
    for (g.patterns, 0..) |pt, k| {
        const idx: u16 = @intCast(g0 + k);
        const n = v.findNode(.{ .pattern_preset = idx }) orelse continue;
        var xb: [320]u8 = undefined;
        var xw: std.Io.Writer = .fixed(&xb);
        try xw.print("{{\"index\":{d},\"variation\":\"{t}\",\"steps\":{d},\"steps_per_beat\":{d},\"lanes\":{d},\"bars\":{d:.2},\"meter\":[{d},{d}],\"tempo\":[{d},{d}],\"tonal\":{},\"name\":", .{ idx, pt.variation, pt.length, pt.steps_per_beat, pt.lanes.len, pt.bars(), pt.meter[0], pt.meter[1], pt.tempo[0], pt.tempo[1], pt.bass != null or pt.chords != null });
        try std.json.Stringify.value(pt.name, .{}, &xw);
        try xw.writeAll("}");
        const sel = s.sel != null and s.sel.? == idx;
        try put(w, first, filter, .{ .id = try F(&idb, "patlib.item.{d}", .{idx}), .parent = "patlib", .role = "option", .name = pt.name, .rect = n.rect, .visible = true, .extra = if (sel) ",\"selected\":true" else "", .value = xw.buffered(), .actions = "[\"click\",\"double_click\",\"drag\"]" });
        if (v.findNode(.{ .pat_play = idx })) |pn| try put(w, first, filter, .{ .id = try F(&idb, "patlib.play.{d}", .{idx}), .parent = "patlib", .role = "button", .name = "Audition", .rect = pn.rect, .visible = true, .actions = "[\"click\"]" });
    }
}
