//! M4 UI (D27, D30, D36): MIDI clips in the arrangement and the piano roll.
//!
//! - Arrangement: MIDI clips draw as a colour strip + mini note bars; drag moves (also to another
//!   track), edges trim (left trim keeps the notes in place: offset follows), double-click opens
//!   the clip in the piano roll, double-click on an empty MIDI-track lane adds a one-bar clip.
//!   "+ MIDI" next to "+ Track" adds a MIDI track.
//! - The bottom area picks its editor (D27): Devices or Piano roll (chips in the area header).
//!   Until areas split/join (A17), the piano roll lives there and takes ~45 % of the window.
//! - Piano roll: keys column, grid (clip window lit, outside dimmed), notes, velocity lane.
//!   Draw tool: click adds a note (or a chord with the chord stamp) of the last used length;
//!   Select tool / Shift-drag on empty grid: box select. Click selects (Shift adds), drag moves
//!   (time snaps to 1/16, Cmd = free), right edge resizes, double-click deletes, velocity lane
//!   drag sets velocity of the selected notes. Keys: Delete, ↑/↓ (Shift = octave), ←/→ nudge,
//!   Esc. Scroll: wheel = keys, Shift = time, Cmd/Alt = zoom (per area, D27).
//! - D30: notes of every other MIDI track show semi-transparent in their track colour; ghost
//!   notes = the other clips of the same track, dimmed. Scale (root + mode) tints in-scale rows
//!   and locks drawn/moved keys to the scale; the chord stamp builds chords from the scale
//!   (triad / seventh) or fixed shapes.
//! Every edit is a core.Command (multi-note edits share one coalesce key = one undo step).
//! M5 MIDI: multi-note edits are ONE batch command each (`add_notes`, `edit_notes`,
//! `remove_notes`, `quantize_notes`, `legato_notes`), so a drag of a selection is one op in a
//! shared session too. Keys: ⌘A select all, ⌘C copy, ⌘V paste (at the playhead when it is
//! inside the clip, else after the selection), ⌘D duplicate after the selection, ⌘U quantise to
//! the grid, ⌘J legato (selection, or every note of the clip). Clicking a note, a key or drawing
//! auditions it through the track's instrument until the pointer is released.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");

const View = vw.View;
const Layout = vw.Layout;
const LK = vw.LK;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const M = core.project;
const tpq = core.time.ticks_per_quarter;

pub const key_w: f32 = 44;
pub const vel_h: f32 = 56;
/// M5: the piano roll's own ruler (drag = zoom/scroll, double-click = fit the clip).
pub const ruler_h: f32 = 16;
pub const title_h: f32 = Layout.panel_title_h;
const min_len: Tick = @divTrunc(tpq, 16);

pub const ScaleMode = enum { off, major, minor, dorian, mixolydian, harmonic_minor, pentatonic_major, pentatonic_minor, blues };
pub const Chord = enum { off, scale_triad, scale_seventh, major, minor, dim, aug, sus2, sus4, maj7, min7, dom7 };

const scale_steps = std.EnumArray(ScaleMode, []const u8).init(.{
    .off = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
    .major = &.{ 0, 2, 4, 5, 7, 9, 11 },
    .minor = &.{ 0, 2, 3, 5, 7, 8, 10 },
    .dorian = &.{ 0, 2, 3, 5, 7, 9, 10 },
    .mixolydian = &.{ 0, 2, 4, 5, 7, 9, 10 },
    .harmonic_minor = &.{ 0, 2, 3, 5, 7, 8, 11 },
    .pentatonic_major = &.{ 0, 2, 4, 7, 9 },
    .pentatonic_minor = &.{ 0, 3, 5, 7, 10 },
    .blues = &.{ 0, 3, 5, 6, 7, 10 },
});

const note_names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

/// UI-only piano-roll state (not in the project, not shared).
pub const State = struct {
    clip: ?Id = null,
    /// MIDI clip selected in the arrangement.
    sel_clip: ?Id = null,
    tool: vw.PrTool = .draw,
    ppq: f32 = 72,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    key_h: f32 = 10,
    root: u8 = 0,
    mode: ScaleMode = .off,
    chord: Chord = .off,
    ghosts: bool = true,
    others: bool = true,
    sel: std.AutoArrayHashMapUnmanaged(Id, void) = .empty,
    note_len: Tick = @divTrunc(tpq, 4),
    grid: Tick = @divTrunc(tpq, 4),
    centred_for: ?Id = null,
    orig: std.ArrayList(Orig) = .empty,
    // M5 MIDI
    /// Copied notes, ticks relative to the first one.
    clipboard: std.ArrayList(M.NewNote) = .empty,
    /// Length of the copied range (duplicate step), at least one grid step.
    clip_span: Tick = 0,
    /// After a paste/duplicate: select the notes of `pending` that are not in `known`.
    pending: ?Id = null,
    pending_frames: u16 = 0,
    known: std.AutoArrayHashMapUnmanaged(Id, void) = .empty,
    /// Note sounding for audition (released on pointer up).
    audition: ?struct { track: Id, key: u8 } = null,
    /// ⌘U quantise strength 0..1.
    q_strength: f32 = 1,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.sel.deinit(gpa);
        s.orig.deinit(gpa);
        s.clipboard.deinit(gpa);
        s.known.deinit(gpa);
    }
};

pub const Orig = struct { id: Id, tick: Tick, key: u8, length: Tick, vel: f32 };

// ------------------------------------------------------------------ scale + chords

pub fn inScale(s: *const State, key: u8) bool {
    if (s.mode == .off) return true;
    const pc = (@as(u16, key) + 12 - s.root % 12) % 12;
    for (scale_steps.get(s.mode)) |st| if (st == pc) return true;
    return false;
}

/// Nearest in-scale key (ties go down); unchanged with no scale.
pub fn lockKey(s: *const State, key: i32) u8 {
    const k: i32 = std.math.clamp(key, 0, 127);
    if (s.mode == .off) return @intCast(k);
    var d: i32 = 0;
    while (d < 12) : (d += 1) {
        if (k - d >= 0 and inScale(s, @intCast(k - d))) return @intCast(k - d);
        if (k + d <= 127 and inScale(s, @intCast(k + d))) return @intCast(k + d);
    }
    return @intCast(k);
}

/// Scale degree `n` steps above `key` (key must be in the scale).
fn scaleUp(s: *const State, key: u8, n: usize) ?u8 {
    var k: i32 = key;
    var left = n;
    while (left > 0) {
        k += 1;
        if (k > 127) return null;
        if (inScale(s, @intCast(k))) left -= 1;
    }
    return @intCast(k);
}

/// Keys of the chord stamped at `root_key` (1 key when the stamp is off).
pub fn chordKeys(s: *const State, root_key: u8, out: *[4]u8) []u8 {
    const fixed: []const u8 = switch (s.chord) {
        .off => &.{0},
        .major => &.{ 0, 4, 7 },
        .minor => &.{ 0, 3, 7 },
        .dim => &.{ 0, 3, 6 },
        .aug => &.{ 0, 4, 8 },
        .sus2 => &.{ 0, 2, 7 },
        .sus4 => &.{ 0, 5, 7 },
        .maj7 => &.{ 0, 4, 7, 11 },
        .min7 => &.{ 0, 3, 7, 10 },
        .dom7 => &.{ 0, 4, 7, 10 },
        .scale_triad, .scale_seventh => {
            // stack scale thirds (every other scale step); without a scale: major/dom shapes
            const n: usize = if (s.chord == .scale_triad) 3 else 4;
            if (s.mode == .off) {
                const shape = [_]u8{ 0, 4, 7, 10 };
                var m: usize = 0;
                for (shape[0..n]) |iv| if (@as(u16, root_key) + iv <= 127) {
                    out[m] = root_key + iv;
                    m += 1;
                };
                return out[0..m];
            }
            var m: usize = 0;
            out[0] = root_key;
            m = 1;
            while (m < n) : (m += 1) out[m] = scaleUp(s, root_key, 2 * m) orelse break;
            return out[0..m];
        },
    };
    var m: usize = 0;
    for (fixed) |iv| if (@as(u16, root_key) + iv <= 127) {
        out[m] = root_key + iv;
        m += 1;
    };
    return out[0..m];
}

pub fn keyName(key: u8, buf: []u8) []const u8 {
    // Live's convention: middle C (60) = C3
    return std.fmt.bufPrint(buf, "{s}{d}", .{ note_names[key % 12], @as(i32, key / 12) - 2 }) catch "";
}

fn modeLabel(m: ScaleMode) []const u8 {
    return switch (m) {
        .off => "No scale",
        .major => "Major",
        .minor => "Minor",
        .dorian => "Dorian",
        .mixolydian => "Mixolydian",
        .harmonic_minor => "Harm. minor",
        .pentatonic_major => "Penta major",
        .pentatonic_minor => "Penta minor",
        .blues => "Blues",
    };
}

fn chordLabel(c: Chord) []const u8 {
    return switch (c) {
        .off => "Chord: off",
        .scale_triad => "Scale triad",
        .scale_seventh => "Scale 7th",
        .major => "Major",
        .minor => "Minor",
        .dim => "Dim",
        .aug => "Aug",
        .sus2 => "Sus2",
        .sus4 => "Sus4",
        .maj7 => "Maj7",
        .min7 => "Min7",
        .dom7 => "Dom7",
    };
}

fn cycle(comptime E: type, x: E) E {
    const n = @typeInfo(E).@"enum".fields.len;
    return @enumFromInt((@intFromEnum(x) + 1) % n);
}

// ------------------------------------------------------------------ model lookups

/// `nt`/`key`: where the clip's notes live and the key they carry (D69: a linked clip's notes are
/// its group's, on the group's home track).
pub const ClipLoc = struct { ti: usize, tr: *const core.Track, clip: *const M.MidiClip, nt: *const core.Track, key: Id };

pub fn clipOf(p: *const core.Project, id: Id) ?ClipLoc {
    const loc = M.findMidiClip(p, id) orelse return null;
    const tr = &p.tracks.items[loc.track];
    const c = &tr.midi_clips.items[loc.index];
    const nk = notesOf(p, tr, c);
    return .{ .ti = loc.track, .tr = tr, .clip = c, .nt = nk.nt, .key = nk.key };
}

/// The track holding MIDI clip `c`'s notes and their key.
pub fn notesOf(p: *const core.Project, tr: *const core.Track, c: *const M.MidiClip) struct { nt: *const core.Track, key: Id } {
    const key = M.contentKey(c.link, c.id);
    if (c.link == M.none) return .{ .nt = tr, .key = key };
    const hi = M.homeTrack(p, key) orelse return .{ .nt = tr, .key = key };
    return .{ .nt = &p.tracks.items[hi], .key = key };
}

fn noteOf(p: *const core.Project, id: Id) ?*const M.Note {
    const loc = M.findNote(p, id) orelse return null;
    return &p.tracks.items[loc.track].notes.items[loc.index];
}

/// Open `clip` in the piano roll (bottom area switches to it).
pub fn open(v: *View, p: *const core.Project, clip: Id) void {
    v.bottom = .piano;
    if (v.pr.clip == null or v.pr.clip.? != clip) v.pr.sel.clearRetainingCapacity();
    v.pr.clip = clip;
    v.pr.sel_clip = clip;
    if (clipOf(p, clip)) |c| v.sel_track = c.tr.id;
}

// ------------------------------------------------------------------ geometry

pub const Parts = struct { title: Rect, ruler: Rect, keys: Rect, grid: Rect, vel_keys: Rect, vel: Rect };

pub fn parts(L: Layout) Parts {
    const a = L.panel;
    const r_y = a.y + title_h;
    const rh = std.math.clamp(a.h - title_h, 0, ruler_h);
    const top = r_y + rh;
    const vh = std.math.clamp((a.h - title_h - rh) / 3, 0, vel_h); // small areas: smaller lane
    const vel_y = a.y + a.h - vh;
    return .{
        .title = .{ .x = a.x, .y = a.y, .w = a.w, .h = title_h },
        .ruler = .{ .x = a.x + key_w, .y = r_y, .w = @max(0, a.w - key_w), .h = rh },
        .keys = .{ .x = a.x, .y = top, .w = key_w, .h = @max(0, vel_y - top) },
        .grid = .{ .x = a.x + key_w, .y = top, .w = @max(0, a.w - key_w), .h = @max(0, vel_y - top) },
        .vel_keys = .{ .x = a.x, .y = vel_y, .w = key_w, .h = vh },
        .vel = .{ .x = a.x + key_w, .y = vel_y, .w = @max(0, a.w - key_w), .h = vh },
    };
}

/// x of content tick `t` (ticks from the clip's content origin).
pub fn tickX(v: *const View, P: Parts, t: Tick) f32 {
    return P.grid.x + @as(f32, @floatCast(@as(f64, @floatFromInt(t)) / @as(f64, @floatFromInt(tpq)))) * v.pr.ppq - v.pr.scroll_x;
}
pub fn xTick(v: *const View, P: Parts, x: f32) Tick {
    return core.time.quarters(@as(f64, (x - P.grid.x + v.pr.scroll_x) / v.pr.ppq));
}
pub fn keyY(v: *const View, P: Parts, key: u8) f32 {
    return P.grid.y + @as(f32, @floatFromInt(127 - @as(i32, key))) * v.pr.key_h - v.pr.scroll_y;
}
pub fn yKey(v: *const View, P: Parts, y: f32) i32 {
    return 127 - @as(i32, @intFromFloat(@floor((y - P.grid.y + v.pr.scroll_y) / v.pr.key_h)));
}
fn floorT(v: *const View, t: Tick, mods: T.Mods) Tick {
    if (mods.cmd) return t;
    return @divFloor(t, v.pr.grid) * v.pr.grid;
}

pub fn noteRect(v: *const View, P: Parts, n: *const M.Note) Rect {
    const x0 = tickX(v, P, n.tick);
    const x1 = tickX(v, P, n.tick + n.length);
    return .{ .x = x0, .y = keyY(v, P, n.key) + 0.5, .w = @max(2, x1 - x0 - 0.5), .h = v.pr.key_h - 1 };
}

fn velStem(v: *const View, P: Parts, n: *const M.Note) Rect {
    const x = tickX(v, P, n.tick);
    const h = (P.vel.h - 8) * n.velocity;
    return .{ .x = x - 3, .y = P.vel.y + P.vel.h - 4 - h, .w = 7, .h = @max(3, h) };
}

/// Scroll so the clip's notes (or C3..C5) are in view, once per opened clip.
fn centre(v: *View, P: Parts, p: *const core.Project) void {
    const id = v.pr.clip orelse return;
    if (v.pr.centred_for != null and v.pr.centred_for.? == id) return;
    v.pr.centred_for = id;
    const c = clipOf(p, id) orelse return;
    var lo: u8 = 127;
    var hi: u8 = 0;
    for (c.nt.notes.items) |n| if (n.clip == c.key) {
        lo = @min(lo, n.key);
        hi = @max(hi, n.key);
    };
    if (lo > hi) {
        lo = 48;
        hi = 72;
    }
    const mid: f32 = (@as(f32, @floatFromInt(lo)) + @as(f32, @floatFromInt(hi))) / 2;
    v.pr.scroll_y = @max(0, (127 - mid) * v.pr.key_h - P.grid.h / 2);
    // fit the clip window horizontally
    const quarters = @as(f32, @floatFromInt(c.clip.length)) / @as(f32, @floatFromInt(tpq));
    if (quarters > 0 and P.grid.w > 40) v.pr.ppq = std.math.clamp((P.grid.w - 24) / quarters, 6, 400);
    v.pr.scroll_x = @as(f32, @floatFromInt(c.clip.offset)) / @as(f32, @floatFromInt(tpq)) * v.pr.ppq;
}

// ------------------------------------------------------------------ arrangement

pub fn midiClipRect(v: *const View, L: Layout, i: usize, c: *const M.MidiClip) Rect {
    const row = v.trackRow(L, i);
    const x0 = v.tickToX(L, c.start);
    const x1 = v.tickToX(L, c.start + c.length);
    return .{ .x = x0, .y = row.y + 1, .w = @max(1, x1 - x0), .h = row.h - 2 };
}

pub fn emitArrangeClips(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, i: usize) void {
    for (tr.midi_clips.items) |*c| {
        if (c.lane != M.none) continue; // D69: take-lane clips draw in their lane
        emitArrangeClip(v, e, L, p, tr, c, midiClipRect(v, L, i, c));
    }
}

/// One MIDI clip in the arrangement at `r` (main row or a take lane).
pub fn emitArrangeClip(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, c: *const M.MidiClip, r: Rect) void {
    const t = &v.tok;
    const lc = L.lanes;
    const nk = notesOf(p, tr, c);
    {
        if (r.x > lc.x + lc.w or r.x + r.w < lc.x) return;
        const col = tk.fromRgb24(c.color);
        const sel = v.pr.sel_clip != null and v.pr.sel_clip.? == c.id;
        if (sel) e.rect(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, t.focus_ring, t.radius_sm + 1, lc);
        e.rect(r, tk.mix(col, t.waveform_body, if (c.mute) 0.9 else 0.8), t.radius_sm, lc);
        const strip_h: f32 = 13;
        e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = strip_h }, if (c.mute) tk.mix(col, t.waveform_body, 0.6) else col, t.radius_sm, lc);
        const nc = Rect{ .x = r.x + 3, .y = r.y, .w = r.w - 6, .h = strip_h };
        e.text(.xs_medium, if (c.name.len > 0) c.name.slice() else "MIDI", @max(r.x, lc.x) + 4, r.y + 10, tk.mix(col, 0xff000000, 0.82), nc.intersect(lc));
        // mini notes: the clip's key range fills the body
        const body = Rect{ .x = r.x, .y = r.y + strip_h + 2, .w = r.w, .h = r.h - strip_h - 4 };
        if (body.h >= 4) {
            var lo: u8 = 127;
            var hi: u8 = 0;
            for (nk.nt.notes.items) |n| if (n.clip == nk.key) {
                lo = @min(lo, n.key);
                hi = @max(hi, n.key);
            };
            if (lo <= hi) {
                const span: f32 = @floatFromInt(@as(u16, hi - lo) + 1);
                const nh = @max(1, @min(4, body.h / span));
                const bc = body.intersect(lc);
                for (nk.nt.notes.items) |n| if (n.clip == nk.key) {
                    const t0 = c.start + (n.tick - c.offset);
                    if (t0 >= c.start + c.length or t0 + n.length <= c.start) continue;
                    const x0 = v.tickToX(L, @max(t0, c.start));
                    const x1 = v.tickToX(L, @min(t0 + n.length, c.start + c.length));
                    const yf = if (span <= 1) 0.5 else @as(f32, @floatFromInt(hi - n.key)) / (span - 1);
                    e.rect(.{ .x = x0, .y = body.y + yf * (body.h - nh), .w = @max(1, x1 - x0 - 0.5), .h = nh }, if (n.mute) tk.withAlpha(col, 90) else tk.mix(col, 0xffffffff, 0.25), 0, bc);
                };
            }
        }
        v.node(.{ .midi_clip = c.id }, r, lc);
        const edge = t.hit_edge;
        if (r.w > edge * 3) {
            v.node(.{ .midi_clip_l = c.id }, .{ .x = r.x - edge / 2, .y = r.y, .w = edge, .h = r.h }, lc);
            v.node(.{ .midi_clip_r = c.id }, .{ .x = r.x + r.w - edge / 2, .y = r.y, .w = edge, .h = r.h }, lc);
        }
        @import("takes_ui.zig").emitBadge(v, e, p, c.id, r, lc); // D69 linked clips
    }
}

pub fn addMidiRect(add: Rect) Rect {
    return .{ .x = add.x + add.w + 6, .y = add.y, .w = 56, .h = add.h };
}

// ------------------------------------------------------------------ the editor

fn chip(v: *View, id: []const u8, tag: vw.Target, name: []const u8, label: []const u8, on: bool, w: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    wg.button(k, t, LK.Opts{ .id = id, .tag = tag, .role = "button", .name = name, .states = k.fmt(",\"checked\":{}", .{on}), .actions = "[\"click\"]", .w = .fixed, .wv = w, .h = .fixed, .hv = 16 }, label, on, t.accent);
}

/// Editor switch chips for the bottom area (also drawn by the device panel's header).
pub fn editorChips(v: *View, has_piano: bool) void {
    chip(v, "area.editor.devices", .{ .area_editor = .devices }, "Devices", "Devices", v.bottom == .devices, 54);
    if (has_piano) chip(v, "area.editor.piano", .{ .area_editor = .piano }, "Piano roll", "Piano roll", v.bottom == .piano, 62);
}

fn toolbar(v: *View, L: Layout, c: ?ClipLoc) void {
    const t = &v.tok;
    const k = &v.lk;
    const s = &v.pr;
    _ = k.begin(parts(L).title, L.panel);
    {
        k.box(.{ .id = "piano_roll.toolbar", .role = "toolbar", .name = "Piano roll", .w = .grow, .h = .grow, .bg = t.area_header, .pad = .{ .l = 8, .r = 12 }, .gap = 4, .cross = .center });
        defer k.end();
        editorChips(v, true);
        k.leaf(.{ .w = .fixed, .wv = 8 });
        chip(v, "piano_roll.tool.draw", .{ .pr_tool = .draw }, "Draw", "Draw", s.tool == .draw, 40);
        chip(v, "piano_roll.tool.select", .{ .pr_tool = .select }, "Select", "Select", s.tool == .select, 44);
        k.leaf(.{ .w = .fixed, .wv = 8 });
        var rb: [8]u8 = undefined;
        chip(v, "piano_roll.scale_root", .pr_root, "Scale root", std.fmt.bufPrint(&rb, "{s}", .{note_names[s.root % 12]}) catch "C", s.mode != .off, 26);
        chip(v, "piano_roll.scale_mode", .pr_mode, "Scale", modeLabel(s.mode), s.mode != .off, 76);
        chip(v, "piano_roll.chord", .pr_chord, "Chord stamp", chordLabel(s.chord), s.chord != .off, 70);
        k.leaf(.{ .w = .fixed, .wv = 8 });
        chip(v, "piano_roll.ghosts", .pr_ghosts, "Ghost notes", "Ghosts", s.ghosts, 48);
        chip(v, "piano_roll.others", .pr_others, "Other tracks", "Other tracks", s.others, 74);
        k.leaf(.{ .w = .grow });
        if (c) |cl| {
            k.text(cl.tr.name.slice(), .{ .face = .sm, .color = t.text_dim });
            k.leaf(.{ .w = .fixed, .wv = 6 });
            k.text(if (cl.clip.name.len > 0) cl.clip.name.slice() else "MIDI clip", .{ .face = .sm, .color = t.text_secondary });
        } else k.text("Double-click a MIDI clip to edit it", .{ .face = .sm, .color = t.text_dim });
    }
    k.finish();
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    const P = parts(L);
    e.rect(.{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 }, t.line_divider, 0, .{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 });
    e.rect(L.panel, t.surface_panel, 0, L.panel);
    if (v.pr.clip) |id| if (clipOf(p, id) == null) {
        v.pr.clip = null;
    };
    const c = if (v.pr.clip) |id| clipOf(p, id) else null;
    v.node(.piano_area, L.panel, L.panel);
    toolbar(v, L, c);
    v.lk.emit(e, v.kitSink());
    if (v.bottom_collapsed) return; // header strip only
    const cl = c orelse return;
    emitRuler(v, e, P, p, cl);
    centre(v, P, p);
    adoptPending(v, cl);
    const s = &v.pr;
    const G = P.grid;
    // rows
    e.rect(G, t.surface_inset, 0, G);
    const k_top: i32 = std.math.clamp(yKey(v, P, G.y), 0, 127);
    const k_bot: i32 = std.math.clamp(yKey(v, P, G.y + G.h), 0, 127);
    var key: i32 = k_bot;
    while (key <= k_top) : (key += 1) {
        const kk: u8 = @intCast(key);
        const y = keyY(v, P, kk);
        const black = isBlack(kk);
        var col: tk.Rgba = if (black) t.surface_inset else tk.mix(t.surface_inset, t.surface_panel, 0.45);
        if (s.mode != .off) {
            if (inScale(s, kk)) col = tk.mix(col, t.surface_hover, 0.5) else col = tk.mix(col, 0xff000000, 0.25);
            if ((kk + 12 - s.root % 12) % 12 == 0) col = tk.mix(col, t.accent, 0.12);
        }
        e.rect(.{ .x = G.x, .y = y, .w = G.w, .h = s.key_h }, col, 0, G);
        if (kk % 12 == 0) e.rect(.{ .x = G.x, .y = y + s.key_h - 1 / v.scale, .w = G.w, .h = 1 / v.scale }, t.line_grid_bar, 0, G);
        // keys column
        const kr = Rect{ .x = P.keys.x, .y = y, .w = P.keys.w - 1, .h = s.key_h };
        if (t.look.skinned()) { // instrument looks: plate keys, black keys as wells, C keys get a neon spine
            e.rect(kr, if (black) t.look.display_well else t.look.track_plate, 0, P.keys);
            if (kk % 12 == 0) e.rect(.{ .x = kr.x, .y = y, .w = 2, .h = s.key_h }, t.accent, 0, P.keys);
        } else e.rect(kr, if (black) tk.mix(t.surface_inset, 0xff000000, 0.4) else tk.mix(t.text_primary, t.surface_panel, 0.35), 0, P.keys);
        e.rect(.{ .x = kr.x, .y = y + s.key_h - 1 / v.scale, .w = kr.w, .h = 1 / v.scale }, t.line_divider, 0, P.keys);
        if (kk % 12 == 0 and s.key_h >= 8) {
            var nb: [8]u8 = undefined;
            e.text(.micro, keyName(kk, &nb), kr.x + 3 + (if (t.look.skinned()) @as(f32, 2) else 0), y + s.key_h - 1.5, if (t.look.skinned()) t.text_secondary else t.surface_inset, P.keys);
        }
    }
    // beat / grid lines
    const step: Tick = if (s.ppq >= 48) s.grid else if (s.ppq >= 12) tpq else tpq * 4;
    var g: i64 = @divFloor(xTick(v, P, G.x), step);
    while (true) : (g += 1) {
        const x = tickX(v, P, g * step);
        if (x > G.x + G.w) break;
        const tick = g * step;
        const bar = @mod(tick, tpq * @as(Tick, p.beats_per_bar)) == 0;
        const beat = @mod(tick, tpq) == 0;
        e.rect(.{ .x = x, .y = G.y, .w = 1 / v.scale, .h = G.h }, if (bar) t.line_grid_bar else if (beat) t.line_grid else tk.withAlpha(t.line_grid, 120), 0, G);
    }
    // the clip window is lit; outside dimmed
    const w0 = tickX(v, P, cl.clip.offset);
    const w1 = tickX(v, P, cl.clip.offset + cl.clip.length);
    if (w0 > G.x) e.rect(.{ .x = G.x, .y = G.y, .w = w0 - G.x, .h = G.h }, tk.withAlpha(0xff000000, 90), 0, G);
    if (w1 < G.x + G.w) e.rect(.{ .x = w1, .y = G.y, .w = G.x + G.w - w1, .h = G.h }, tk.withAlpha(0xff000000, 90), 0, G);
    v.node(.piano_grid, G, G);
    v.node(.piano_keys, P.keys, P.keys);
    // other tracks (D30) and ghost notes (other clips of this track), behind; not interactive
    for (p.tracks.items) |*ot| {
        if (ot.midi_clips.items.len == 0) continue;
        const same = ot.id == cl.tr.id;
        if (same and !s.ghosts) continue;
        if (!same and !s.others) continue;
        const col = if (same) tk.withAlpha(t.text_dim, 110) else tk.withAlpha(tk.fromRgb24(ot.color), 80);
        for (ot.midi_clips.items) |*oc| {
            if (oc.id == cl.clip.id or oc.mute or oc.lane != M.none) continue;
            const on = notesOf(p, ot, oc);
            for (on.nt.notes.items) |*n| {
                if (n.clip != on.key or n.mute) continue;
                const t0 = oc.start + (n.tick - oc.offset); // timeline
                if (t0 < oc.start or t0 >= oc.start + oc.length) continue;
                const t1 = @min(t0 + n.length, oc.start + oc.length);
                const c0 = t0 - cl.clip.start + cl.clip.offset; // this clip's content ticks
                const c1 = t1 - cl.clip.start + cl.clip.offset;
                const x0 = tickX(v, P, c0);
                const x1 = tickX(v, P, c1);
                if (x1 < G.x or x0 > G.x + G.w) continue;
                const r = Rect{ .x = x0, .y = keyY(v, P, n.key) + 1, .w = @max(2, x1 - x0 - 0.5), .h = s.key_h - 2 };
                if (same) {
                    // ghost: outline only
                    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, col, 0, G);
                    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, col, 0, G);
                    e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, col, 0, G);
                } else e.rect(r, col, 1, G);
            }
        }
    }
    // this clip's notes
    const ccol = tk.fromRgb24(cl.clip.color);
    for (cl.nt.notes.items) |*n| {
        if (n.clip != cl.key) continue;
        const r = noteRect(v, P, n);
        if (r.x > G.x + G.w or r.x + r.w < G.x or r.y > G.y + G.h or r.y + r.h < G.y) continue;
        const sel = s.sel.contains(n.id);
        const a: u8 = @intFromFloat(110 + 145 * std.math.clamp(n.velocity, 0, 1));
        var col = tk.withAlpha(tk.mix(ccol, 0xffffffff, 0.15), a);
        if (n.mute) col = tk.withAlpha(t.text_dim, 120);
        if (t.look.skinned()) { // instrument looks: velocity-weighted fill + a hairline in the clip colour
            const sk = @import("skin.zig");
            const nc = if (n.mute) t.text_dim else sk.trackColor(t, cl.clip.color);
            const fa: u8 = @intFromFloat(50 + 120 * std.math.clamp(n.velocity, 0, 1));
            const prim = @import("prim.zig");
            prim.shape(e, r, tk.withAlpha(nc, if (sel) 220 else fa), t.look.shapeOf(.clip).style(), G);
            var st = t.look.shapeOf(.clip).style();
            st.stroke = if (sel) 1.5 else 1;
            prim.shape(e, r, if (sel) t.focus_ring else nc, st, G);
            if (t.look.isDie() and r.w > 26 and s.key_h >= 9) {
                var nb: [8]u8 = undefined;
                e.text(.micro, keyName(n.key, &nb), r.x + 3, r.y + r.h - 1.5, if (sel) sk.onColor(nc) else t.text_primary, r.intersect(G));
            }
        } else {
            if (sel) e.rect(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, t.focus_ring, 2, G);
            e.rect(r, if (sel) tk.mix(col, 0xffffffff, 0.35) else col, 1.5, G);
        }
        if (n.hasExpression()) e.rect(.{ .x = r.x + 1, .y = r.y + r.h / 2 - 0.5, .w = @min(6, r.w - 2), .h = 1 }, t.modulation, 0, G);
        v.node(.{ .piano_note = n.id }, r, G);
        const ew = @min(6, r.w / 3);
        v.node(.{ .piano_note_r = n.id }, .{ .x = r.x + r.w - ew, .y = r.y, .w = ew + 1, .h = r.h }, G);
    }
    // playhead inside this clip
    const ph = v.status.playhead;
    if (ph >= cl.clip.start and ph < cl.clip.start + cl.clip.length) {
        const x = tickX(v, P, ph - cl.clip.start + cl.clip.offset);
        e.rect(.{ .x = x, .y = G.y, .w = 1, .h = G.h + P.vel.h }, if (v.status.recording) t.state_record else t.accent, 0, .{ .x = G.x, .y = G.y, .w = G.w, .h = G.h + P.vel.h });
    }
    // velocity lane
    e.rect(P.vel_keys, t.area_header, 0, P.vel_keys);
    e.text(.micro, "Vel", P.vel_keys.x + 6, P.vel_keys.y + 14, t.text_dim, P.vel_keys);
    e.rect(P.vel, t.surface_inset, 0, P.vel);
    e.rect(.{ .x = P.vel.x, .y = P.vel.y, .w = P.vel.w, .h = 1 / v.scale }, t.line_divider, 0, P.vel);
    v.node(.piano_vel_lane, P.vel, P.vel);
    for (cl.nt.notes.items) |*n| {
        if (n.clip != cl.key) continue;
        const r = velStem(v, P, n);
        if (r.x > P.vel.x + P.vel.w or r.x + r.w < P.vel.x) continue;
        const sel = s.sel.contains(n.id);
        if (t.look.skinned() and t.look.control.meter == .led) { // LED cell stems
            @import("prim.zig").ledBar(e, .{ .x = r.x + 1, .y = r.y, .w = 5, .h = r.h }, 1, if (sel) t.accent else ccol, .{ .cell = @max(1.5, t.look.control.segment), .gap = t.look.control.gap, .vertical = true }, P.vel, null);
        } else {
            e.rect(.{ .x = r.x + 3, .y = r.y, .w = 1, .h = r.h }, if (sel) t.accent else ccol, 0, P.vel);
            e.rect(.{ .x = r.x + 1, .y = r.y, .w = 5, .h = 3 }, if (sel) t.accent else ccol, 1, P.vel);
        }
        v.node(.{ .piano_vel = n.id }, r, P.vel);
    }
    // box selection
    if (v.drag == .pr_box) {
        const b = v.drag.pr_box;
        const r = Rect{ .x = @min(b.x0, b.x1), .y = @min(b.y0, b.y1), .w = @abs(b.x1 - b.x0), .h = @abs(b.y1 - b.y0) };
        e.rect(r, tk.withAlpha(t.accent, 40), 0, G);
    }
}

/// Bar numbers of the clip's content (bar 1 = content tick 0), beat ticks when zoomed in.
fn emitRuler(v: *View, e: *draw.Emitter, P: Parts, p: *const core.Project, cl: ClipLoc) void {
    const t = &v.tok;
    const R = P.ruler;
    if (R.h <= 0) return;
    e.rect(.{ .x = P.keys.x, .y = R.y, .w = key_w + R.w, .h = R.h }, t.area_header, 0, .{ .x = P.keys.x, .y = R.y, .w = key_w + R.w, .h = R.h });
    e.rect(.{ .x = R.x, .y = R.y + R.h - 1, .w = R.w, .h = 1 }, t.line_divider, 0, R);
    v.node(.pr_ruler, R, R);
    const bpb: Tick = @max(1, p.beats_per_bar);
    const bar_ticks = tpq * bpb;
    const every = @import("zoom_ui.zig").labelEvery(v.pr.ppq, p.beats_per_bar);
    if (v.pr.ppq >= 12) {
        var b: i64 = @divFloor(xTick(v, P, R.x), tpq);
        while (true) : (b += 1) {
            const x = tickX(v, P, b * tpq);
            if (x > R.x + R.w) break;
            if (@mod(b, bpb) != 0) e.rect(.{ .x = x, .y = R.y + R.h - 5, .w = 1, .h = 4 }, t.line_grid_bar, 0, R);
        }
    }
    var bar: i64 = @divFloor(xTick(v, P, R.x), bar_ticks);
    bar -= @mod(bar, every);
    var buf: [16]u8 = undefined;
    while (true) : (bar += every) {
        const x = tickX(v, P, bar * bar_ticks);
        if (x > R.x + R.w) break;
        e.rect(.{ .x = x, .y = R.y + 5, .w = 1, .h = R.h - 6 }, t.text_dim, 0, R);
        e.text(.micro, std.fmt.bufPrint(&buf, "{d}", .{bar + 1}) catch "", x + 3, R.y + 11, t.text_secondary, R);
    }
    // the clip's window on the ruler
    const w0 = tickX(v, P, cl.clip.offset);
    const w1 = tickX(v, P, cl.clip.offset + cl.clip.length);
    e.rect(.{ .x = w0, .y = R.y + 1, .w = @max(1, w1 - w0), .h = 2 }, tk.withAlpha(tk.fromRgb24(cl.clip.color), 200), 0, R);
}

fn isBlack(key: u8) bool {
    return switch (key % 12) {
        1, 3, 6, 8, 10 => true,
        else => false,
    };
}

// ------------------------------------------------------------------ input

/// Called first in `View.pointerDown`; true = handled.
pub fn intercept(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    switch (target) {
        .arrangement, .clip, .clip_l, .clip_r => v.pr.sel_clip = null,
        else => {},
    }
    switch (target) {
        // double-click an empty lane of a MIDI track: a one-bar clip there
        .lane => |id| if (clicks >= 2) if (p.trackIndex(id)) |ti| {
            if (p.tracks.items[ti].kind != .midi) return false;
            const bar = tpq * @as(Tick, p.beats_per_bar);
            const at = @max(0, @divFloor(v.xToTick(L, x), bar) * bar);
            v.edit(.{ .add_midi_clip = .{ .track = id, .start = at, .length = bar } }, 0);
            v.sel_track = id;
            return true;
        },
        else => {},
    }
    _ = y;
    _ = mods;
    return false;
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) void {
    const s = &v.pr;
    const P = parts(L);
    switch (target) {
        .add_midi_track => v.edit(.{ .add_track = .{ .name = core.Name.from("MIDI"), .color = 0x9b7bff, .kind = .midi } }, 0),
        .area_editor => |ed| v.bottom = ed,
        .pr_tool => |tl| s.tool = tl,
        .pr_root => s.root = (s.root + if (mods.shift) @as(u8, 11) else 1) % 12,
        .pr_mode => s.mode = cycle(ScaleMode, s.mode),
        .pr_chord => s.chord = cycle(Chord, s.chord),
        .pr_ghosts => s.ghosts = !s.ghosts,
        .pr_others => s.others = !s.others,
        .midi_clip => |id| if (clipOf(p, id)) |c| {
            s.sel_clip = id;
            v.sel_clip = null;
            v.sel_track = c.tr.id;
            if (clicks >= 2) return open(v, p, id);
            if (v.bottom == .piano) open(v, p, id);
            v.drag = .{ .midi_move = .{ .clip = id, .x0 = x, .start0 = c.clip.start, .track0 = c.tr.id, .last_start = c.clip.start, .last_track = c.tr.id } };
        },
        .midi_clip_l, .midi_clip_r => |id| if (clipOf(p, id)) |c| {
            s.sel_clip = id;
            v.sel_track = c.tr.id;
            if (target == .midi_clip_l) {
                v.drag = .{ .midi_trim_l = .{ .clip = id, .x0 = x, .start0 = c.clip.start, .len0 = c.clip.length, .off0 = c.clip.offset, .last = c.clip.start } };
            } else v.drag = .{ .midi_trim_r = .{ .clip = id, .x0 = x, .start0 = c.clip.start, .len0 = c.clip.length, .off0 = c.clip.offset, .last = c.clip.length } };
        },
        .piano_grid => {
            const cl = clipOf(p, s.clip orelse return) orelse return;
            if (s.tool == .select or mods.shift) {
                if (!mods.shift) s.sel.clearRetainingCapacity();
                v.drag = .{ .pr_box = .{ .x0 = x, .y0 = y, .x1 = x, .y1 = y } };
                return;
            }
            const tick = @max(0, floorT(v, xTick(v, P, x), mods));
            const k = lockKey(s, yKey(v, P, y));
            var keys: [4]u8 = undefined;
            const ks = chordKeys(s, k, &keys);
            const key = v.dragKey(60, cl.clip.id);
            s.sel.clearRetainingCapacity();
            const news = batch(v, M.NewNote, ks.len) orelse return;
            for (news, ks) |*nn, kk| nn.* = .{ .tick = tick, .length = s.note_len, .key = kk, .velocity = 100.0 / 127.0 };
            v.edit(.{ .add_notes = .{ .clip = cl.clip.id, .notes = news } }, key);
            v.drag_serial +%= 1;
            audition(v, cl.tr.id, k, 100.0 / 127.0);
        },
        .piano_keys => {
            const cl = clipOf(p, s.clip orelse return) orelse return;
            audition(v, cl.tr.id, @intCast(std.math.clamp(yKey(v, P, y), 0, 127)), 100.0 / 127.0);
        },
        .piano_note, .piano_note_r => |id| {
            const n = noteOf(p, id) orelse return;
            if (clicks >= 2 and target == .piano_note) {
                const key = v.dragKey(61, id);
                if (s.sel.contains(id)) {
                    removeSel(v, p, key);
                } else v.edit(.{ .remove_note = .{ .note = id } }, key);
                return;
            }
            if (clipOf(p, n.clip)) |nc| audition(v, nc.tr.id, n.key, n.velocity);
            if (mods.shift) {
                if (s.sel.contains(id)) _ = s.sel.swapRemove(id) else s.sel.put(v.gpa, id, {}) catch {};
            } else if (!s.sel.contains(id)) {
                s.sel.clearRetainingCapacity();
                s.sel.put(v.gpa, id, {}) catch {};
            }
            snapshot(v, p);
            if (target == .piano_note_r) {
                s.note_len = n.length;
                v.drag = .{ .pr_resize = .{ .x0 = x, .last = 0, .anchor = id } };
            } else v.drag = .{ .pr_move = .{ .x0 = x, .y0 = y, .last_dt = 0, .last_dk = 0, .anchor = id } };
        },
        .piano_vel => |id| {
            if (!s.sel.contains(id)) {
                s.sel.clearRetainingCapacity();
                s.sel.put(v.gpa, id, {}) catch {};
            }
            snapshot(v, p);
            v.drag = .{ .pr_vel = .{ .lane = P.vel, .anchor = id, .last = -1 } };
            pointerDrag(v, L, p, x, y, mods);
        },
        else => {},
    }
}

/// Originals of the selected notes, for drags.
fn snapshot(v: *View, p: *const core.Project) void {
    v.pr.orig.clearRetainingCapacity();
    for (v.pr.sel.keys()) |id| if (noteOf(p, id)) |n| {
        v.pr.orig.append(v.gpa, .{ .id = id, .tick = n.tick, .key = n.key, .length = n.length, .vel = n.velocity }) catch {};
    };
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    const s = &v.pr;
    const P = parts(L);
    switch (v.drag) {
        .midi_move => |*d| {
            const start = @max(0, v.snap(d.start0 + v.dxToTicks(x - d.x0), mods));
            const track = if (v.trackAtY(L, p, y)) |i| p.tracks.items[i].id else d.last_track;
            if (start != d.last_start or track != d.last_track) {
                d.last_start = start;
                d.last_track = track;
                v.edit(.{ .move_midi_clip = .{ .clip = d.clip, .track = track, .start = start } }, v.dragKey(50, d.clip));
            }
        },
        .midi_trim_l => |*d| {
            const end = d.start0 + d.len0;
            const start = std.math.clamp(v.snap(d.start0 + v.dxToTicks(x - d.x0), mods), @max(0, d.start0 - d.off0), end - min_len);
            if (start != d.last) {
                d.last = start;
                v.edit(.{ .trim_midi_clip = .{ .clip = d.clip, .start = start, .length = end - start, .offset = d.off0 + (start - d.start0) } }, v.dragKey(51, d.clip));
            }
        },
        .midi_trim_r => |*d| {
            const end = v.snap(d.start0 + d.len0 + v.dxToTicks(x - d.x0), mods);
            const len = @max(min_len, end - d.start0);
            if (len != d.last) {
                d.last = len;
                v.edit(.{ .trim_midi_clip = .{ .clip = d.clip, .start = d.start0, .length = len, .offset = d.off0 } }, v.dragKey(52, d.clip));
            }
        },
        .pr_move => |*d| {
            const dt = snapDelta(v, dxTicks(v, x - d.x0), mods);
            const dk: i32 = @intFromFloat(@round(-(y - d.y0) / s.key_h));
            if (dt == d.last_dt and dk == d.last_dk) return;
            d.last_dt = dt;
            d.last_dk = dk;
            const key = v.dragKey(53, d.anchor);
            const ed = liveOrig(v, p) orelse return;
            for (ed) |*e| {
                const k = if (s.mode != .off) lockKey(s, @as(i32, e.key) + dk) else @as(u8, @intCast(std.math.clamp(@as(i32, e.key) + dk, 0, 127)));
                if (e.note == d.anchor) if (s.audition) |au| if (au.key != k) audition(v, au.track, k, e.velocity);
                e.tick = @max(0, e.tick + dt);
                e.key = k;
            }
            v.edit(.{ .edit_notes = .{ .edits = ed } }, key);
        },
        .pr_resize => |*d| {
            const dl = snapDelta(v, dxTicks(v, x - d.x0), mods);
            if (dl == d.last) return;
            d.last = dl;
            const key = v.dragKey(54, d.anchor);
            const ed = liveOrig(v, p) orelse return;
            for (ed) |*e| {
                e.length = @max(min_len, e.length + dl);
                if (e.note == d.anchor) s.note_len = e.length;
            }
            v.edit(.{ .edit_notes = .{ .edits = ed } }, key);
        },
        .pr_vel => |*d| {
            const vel = std.math.clamp((d.lane.y + d.lane.h - 4 - y) / (d.lane.h - 8), 1.0 / 127.0, 1);
            const q = @round(vel * 127) / 127;
            if (q == d.last) return;
            d.last = q;
            const key = v.dragKey(55, d.anchor);
            const ed = liveOrig(v, p) orelse return;
            for (ed) |*e| e.velocity = q;
            v.edit(.{ .edit_notes = .{ .edits = ed } }, key);
        },
        .pr_box => |*d| {
            d.x1 = x;
            d.y1 = y;
        },
        else => {},
    }
    _ = P;
}

fn dxTicks(v: *const View, dx: f32) Tick {
    return core.time.quarters(@as(f64, dx / v.pr.ppq));
}

/// Time delta snapped to the grid (Cmd = free).
fn snapDelta(v: *const View, dt: Tick, mods: T.Mods) Tick {
    if (mods.cmd) return dt;
    const g = v.pr.grid;
    return @divFloor(dt + @divFloor(g, 2), g) * g;
}

pub fn pointerUp(v: *View, L: Layout, p: *const core.Project) void {
    switch (v.drag) {
        .pr_box => |d| {
            const P = parts(L);
            const r = Rect{ .x = @min(d.x0, d.x1), .y = @min(d.y0, d.y1), .w = @abs(d.x1 - d.x0), .h = @abs(d.y1 - d.y0) };
            const cl = clipOf(p, v.pr.clip orelse return) orelse return;
            for (cl.nt.notes.items) |*n| {
                if (n.clip != cl.key) continue;
                const nr = noteRect(v, P, n);
                if (nr.x < r.x + r.w and nr.x + nr.w > r.x and nr.y < r.y + r.h and nr.y + nr.h > r.y) v.pr.sel.put(v.gpa, n.id, {}) catch {};
            }
        },
        else => {},
    }
}

// ------------------------------------------------------------------ M5 MIDI: batch edits

/// `n` items from the frame's batch arena (valid until the requests are applied).
fn batch(v: *View, comptime E: type, n: usize) ?[]E {
    if (n == 0) return null;
    return v.batch.allocator().alloc(E, n) catch null;
}

/// The drag originals that still exist (a peer may have removed some), as edits to fill in.
fn liveOrig(v: *View, p: *const core.Project) ?[]M.NoteEdit {
    var n: usize = 0;
    for (v.pr.orig.items) |o| n += @intFromBool(noteOf(p, o.id) != null);
    const ed = batch(v, M.NoteEdit, n) orelse return null;
    var i: usize = 0;
    for (v.pr.orig.items) |o| if (noteOf(p, o.id) != null) {
        ed[i] = .{ .note = o.id, .tick = o.tick, .length = o.length, .key = o.key, .velocity = o.vel };
        i += 1;
    };
    return ed;
}

fn removeSel(v: *View, p: *const core.Project, coalesce: u64) void {
    const s = &v.pr;
    var n: usize = 0;
    for (s.sel.keys()) |id| n += @intFromBool(noteOf(p, id) != null);
    if (batch(v, Id, n)) |ids| {
        var i: usize = 0;
        for (s.sel.keys()) |id| if (noteOf(p, id) != null) {
            ids[i] = id;
            i += 1;
        };
        v.edit(.{ .remove_notes = .{ .notes = ids } }, coalesce);
    }
    s.sel.clearRetainingCapacity();
}

fn audition(v: *View, track: Id, key: u8, vel: f32) void {
    releaseAudition(v);
    v.req(.{ .audition = .{ .track = track, .key = key, .velocity = vel, .on = true } });
    v.pr.audition = .{ .track = track, .key = key };
}

/// Note-off for the auditioned note (pointer up).
pub fn releaseAudition(v: *View) void {
    const a = v.pr.audition orelse return;
    v.req(.{ .audition = .{ .track = a.track, .key = a.key, .on = false } });
    v.pr.audition = null;
}

/// The selected notes of the open clip, or all of its notes when nothing is selected.
fn targetIds(v: *View, p: *const core.Project, a: std.mem.Allocator) ?[]Id {
    const s = &v.pr;
    const cl = clipOf(p, s.clip orelse return null) orelse return null;
    var out: std.ArrayList(Id) = .empty;
    for (cl.nt.notes.items) |n| if (n.clip == cl.key and (s.sel.count() == 0 or s.sel.contains(n.id))) out.append(a, n.id) catch return null;
    return if (out.items.len == 0) null else out.items;
}

/// ⌘U / ⌘K: quantise the selection (or the whole clip) to the piano-roll grid.
pub fn quantizeCmd(v: *View, p: *const core.Project, a: std.mem.Allocator, strength: f32) ?core.Command {
    const ids = targetIds(v, p, a) orelse return null;
    return .{ .quantize_notes = .{ .notes = ids, .grid = v.pr.grid, .strength = std.math.clamp(strength, 0, 1) } };
}

/// ⌘J / ⌘K: legato over the selection (or the whole clip).
pub fn legatoCmd(v: *View, p: *const core.Project, a: std.mem.Allocator) ?core.Command {
    const ids = targetIds(v, p, a) orelse return null;
    return .{ .legato_notes = .{ .notes = ids } };
}

/// ⌘C: the selected notes of the open clip → clipboard (ticks from the first note).
pub fn copySel(v: *View, p: *const core.Project) void {
    const s = &v.pr;
    const cl = clipOf(p, s.clip orelse return) orelse return;
    var lo: Tick = std.math.maxInt(Tick);
    var hi: Tick = 0;
    var any = false;
    for (cl.nt.notes.items) |n| if (n.clip == cl.key and s.sel.contains(n.id)) {
        lo = @min(lo, n.tick);
        hi = @max(hi, n.tick + n.length);
        any = true;
    };
    if (!any) return;
    s.clipboard.clearRetainingCapacity();
    for (cl.nt.notes.items) |n| if (n.clip == cl.key and s.sel.contains(n.id)) {
        s.clipboard.append(v.gpa, .{ .tick = n.tick - lo, .length = n.length, .key = n.key, .velocity = n.velocity }) catch {};
    };
    const g = @max(s.grid, 1);
    s.clip_span = @max(g, @divFloor(hi - lo + g - 1, g) * g);
}

/// ⌘V (at the playhead inside the clip, else after the selection, else at the clip's left edge)
/// or ⌘D (right after the selection, one copied span later). The new notes get selected.
pub fn pasteCmd(v: *View, p: *const core.Project, a: std.mem.Allocator, how: enum { paste, duplicate }) ?core.Command {
    const s = &v.pr;
    if (s.clipboard.items.len == 0) return null;
    const cl = clipOf(p, s.clip orelse return null) orelse return null;
    var sel_lo: ?Tick = null;
    for (cl.nt.notes.items) |n| if (n.clip == cl.key and s.sel.contains(n.id)) {
        sel_lo = @min(sel_lo orelse n.tick, n.tick);
    };
    const ph = v.status.playhead - cl.clip.start + cl.clip.offset; // playhead as a content tick
    const in_clip = v.status.playhead >= cl.clip.start and v.status.playhead < cl.clip.start + cl.clip.length;
    const at: Tick = switch (how) {
        .duplicate => (sel_lo orelse return null) + s.clip_span,
        .paste => if (in_clip) ph else if (sel_lo) |lo| lo + s.clip_span else cl.clip.offset,
    };
    const news = a.alloc(M.NewNote, s.clipboard.items.len) catch return null;
    for (news, s.clipboard.items) |*o, n| {
        o.* = n;
        o.tick = @max(0, n.tick + at);
    }
    s.known.clearRetainingCapacity();
    for (cl.nt.notes.items) |n| if (n.clip == cl.key) s.known.put(v.gpa, n.id, {}) catch {};
    s.pending = cl.clip.id;
    s.pending_frames = 0;
    return .{ .add_notes = .{ .clip = cl.clip.id, .notes = news } };
}

/// Once the pasted notes exist, select them (called every frame).
fn adoptPending(v: *View, cl: ClipLoc) void {
    const s = &v.pr;
    const id = s.pending orelse return;
    s.pending_frames += 1;
    if (id != cl.clip.id or s.pending_frames > 120) {
        s.pending = null;
        return;
    }
    var found = false;
    for (cl.nt.notes.items) |n| if (n.clip == cl.key and !s.known.contains(n.id)) {
        if (!found) s.sel.clearRetainingCapacity();
        found = true;
        s.sel.put(v.gpa, n.id, {}) catch {};
    };
    if (found) s.pending = null;
}

/// Piano-roll keys while it is open (true = handled).
pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    const s = &v.pr;
    if (v.bottom == .piano and mods.cmd) if (s.clip) |cid| if (clipOf(p, cid)) |cl| {
        const a = v.batch.allocator();
        switch (key) {
            .a => {
                s.sel.clearRetainingCapacity();
                for (cl.nt.notes.items) |n| if (n.clip == cl.key) s.sel.put(v.gpa, n.id, {}) catch {};
                return true;
            },
            .c => {
                copySel(v, p);
                return true;
            },
            .v => {
                if (pasteCmd(v, p, a, .paste)) |c| v.edit(c, 0);
                return true;
            },
            .d => {
                copySel(v, p);
                if (pasteCmd(v, p, a, .duplicate)) |c| v.edit(c, 0);
                return true;
            },
            .u => {
                if (quantizeCmd(v, p, a, s.q_strength)) |c| v.edit(c, 0);
                return true;
            },
            .j => {
                if (legatoCmd(v, p, a)) |c| v.edit(c, 0);
                return true;
            },
            else => {},
        }
    };
    if (v.bottom == .piano and s.sel.count() > 0) {
        switch (key) {
            .delete, .backspace => {
                removeSel(v, p, v.dragKey(56, s.sel.keys()[0]));
                v.drag_serial +%= 1;
                return true;
            },
            .up, .down, .left, .right => {
                const k = v.dragKey(57, s.sel.keys()[0]);
                snapshot(v, p);
                const ed = liveOrig(v, p) orelse return true;
                for (ed) |*e| {
                    var nk: i32 = e.key;
                    switch (key) {
                        .up => nk += if (mods.shift) 12 else 1,
                        .down => nk -= if (mods.shift) 12 else 1,
                        .left => e.tick = @max(0, e.tick - s.grid),
                        .right => e.tick += s.grid,
                        else => {},
                    }
                    e.key = @intCast(std.math.clamp(nk, 0, 127));
                }
                v.edit(.{ .edit_notes = .{ .edits = ed } }, k);
                v.drag_serial +%= 1;
                return true;
            },
            .escape => {
                s.sel.clearRetainingCapacity();
                return true;
            },
            else => {},
        }
    }
    if (s.sel_clip) |id| switch (key) {
        .delete, .backspace => if (v.sel_clip == null) {
            v.edit(.{ .remove_midi_clip = .{ .clip = id } }, 0);
            s.sel_clip = null;
            if (s.clip != null and s.clip.? == id) s.clip = null;
            return true;
        },
        else => {},
    };
    return false;
}

/// Wheel over the piano roll (true = handled).
pub fn scrolled(v: *View, L: Layout, x: f32, y: f32, dx: f32, dy: f32, mods: T.Mods) bool {
    if (v.bottom != .piano or !L.panel.contains(x, y)) return false;
    const s = &v.pr;
    const P = parts(L);
    if (mods.alt or mods.cmd) {
        @import("zoom_ui.zig").prZoomAt(v, P, @max(x, P.grid.x), @exp(-dy * 0.01));
        return true;
    }
    if (mods.shift) {
        s.scroll_x = @max(0, s.scroll_x + dy + dx);
        return true;
    }
    s.scroll_x = @max(0, s.scroll_x + dx);
    s.scroll_y = std.math.clamp(s.scroll_y + dy, 0, @max(0, 128 * s.key_h - P.grid.h));
    return true;
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    const F = std.fmt.bufPrint;
    var b1: [256]u8 = undefined;
    var b2: [320]u8 = undefined;
    var idb: [128]u8 = undefined;
    var pid: [96]u8 = undefined;
    for (p.tracks.items, 0..) |*tr, i| {
        const tid = try F(&pid, "arrangement.track.{d}", .{tr.id});
        for (tr.midi_clips.items) |*c| {
            const r = midiClipRect(v, L, i, c);
            var nn: usize = 0;
            const nk = notesOf(p, tr, c);
            for (nk.nt.notes.items) |n| nn += @intFromBool(n.clip == nk.key);
            try View.put(w, first, filter, .{
                .id = try F(&idb, "{s}.midi_clip.{d}", .{ tid, c.id }),
                .parent = tid,
                .role = "midi_clip",
                .name = if (c.name.len > 0) c.name.slice() else "MIDI clip",
                .rect = r,
                .visible = View.vis(r, L.lanes),
                .extra = try F(&b1, ",\"selected\":{},\"open\":{},\"muted\":{}", .{ v.pr.sel_clip != null and v.pr.sel_clip.? == c.id, v.pr.clip != null and v.pr.clip.? == c.id, c.mute }),
                .value = try F(&b2, "{{\"start\":{d},\"length\":{d},\"offset\":{d},\"notes\":{d},\"unit\":\"tick\"}}", .{ c.start, c.length, c.offset, nn }),
                .actions = "[\"click\",\"double_click\",\"drag\",\"trim_start\",\"trim_end\"]",
            });
        }
        try View.put(w, first, filter, .{ .id = try F(&idb, "{s}.kind", .{tid}), .parent = tid, .role = "label", .name = @tagName(tr.kind), .rect = v.trackRow(L, i), .visible = false, .value = try F(&b2, "{{\"kind\":\"{s}\",\"mpe\":{},\"instrument\":{}}}", .{ @tagName(tr.kind), tr.mpe, M.instrumentIndex(tr) != null }) });
    }
    const add = addMidiRect(v.addRow(L, p.tracks.items.len));
    try View.put(w, first, filter, .{ .id = "arrangement.add_midi_track", .parent = "arrangement", .role = "button", .name = "Add MIDI track", .rect = add, .visible = View.vis(add, L.arr), .actions = "[\"click\"]" });

    if (v.bottom != .piano) return;
    const s = &v.pr;
    const P = parts(L);
    const c = if (s.clip) |id| clipOf(p, id) else null;
    try View.put(w, first, filter, .{
        .id = "piano_roll",
        .parent = "app",
        .role = "panel",
        .name = "Piano roll",
        .rect = L.panel,
        .visible = true,
        .value = try F(&b2, "{{\"clip\":{d},\"tool\":\"{s}\",\"root\":\"{s}\",\"scale\":\"{s}\",\"chord\":\"{s}\",\"ghosts\":{},\"others\":{},\"selected\":{d},\"ppq\":{d:.2},\"key_h\":{d:.2},\"x_of_tick0\":{d:.1},\"y_of_key127\":{d:.1}}}", .{
            if (s.clip) |id| id else 0, @tagName(s.tool), note_names[s.root % 12], @tagName(s.mode), @tagName(s.chord), s.ghosts, s.others, s.sel.count(), s.ppq, s.key_h, tickX(v, P, 0), keyY(v, P, 127),
        }),
    });
    const cl = c orelse return;
    try View.put(w, first, filter, .{ .id = "piano_roll.ruler", .parent = "piano_roll", .role = "ruler", .name = "Ruler", .rect = P.ruler, .visible = !v.bottom_collapsed and P.ruler.h > 0, .value = try F(&b2, "{{\"ppq\":{d:.4},\"scroll_x\":{d:.1}}}", .{ s.ppq, s.scroll_x }), .actions = "[\"drag\",\"double_click\"]" });
    try View.put(w, first, filter, .{ .id = "piano_roll.grid", .parent = "piano_roll", .role = "grid", .name = "Notes", .rect = P.grid, .visible = true, .actions = "[\"click\",\"drag\"]" });
    try View.put(w, first, filter, .{ .id = "piano_roll.keys", .parent = "piano_roll", .role = "keyboard", .name = "Keys", .rect = P.keys, .visible = true });
    try View.put(w, first, filter, .{ .id = "piano_roll.velocity", .parent = "piano_roll", .role = "lane", .name = "Velocity", .rect = P.vel, .visible = true, .actions = "[\"drag\"]" });
    for (cl.nt.notes.items) |*n| {
        if (n.clip != cl.key) continue;
        const r = noteRect(v, P, n);
        const nid = try F(&idb, "piano_roll.note.{d}", .{n.id});
        var kb: [8]u8 = undefined;
        try View.put(w, first, filter, .{
            .id = nid,
            .parent = "piano_roll.grid",
            .role = "note",
            .name = keyName(n.key, &kb),
            .rect = r,
            .visible = View.vis(r, P.grid),
            .extra = try F(&b1, ",\"selected\":{},\"muted\":{}", .{ s.sel.contains(n.id), n.mute }),
            .value = try F(&b2, "{{\"tick\":{d},\"length\":{d},\"key\":{d},\"velocity\":{d:.3},\"bend\":{d:.2},\"pressure\":{d:.2},\"timbre\":{d:.2},\"pan\":{d:.2},\"unit\":\"tick\"}}", .{ n.tick, n.length, n.key, n.velocity, n.bend, n.pressure, n.timbre, n.pan }),
            .actions = "[\"click\",\"double_click\",\"drag\"]",
        });
        var eb: [128]u8 = undefined;
        const ew = @min(6, r.w / 3);
        const er = Rect{ .x = r.x + r.w - ew, .y = r.y, .w = ew + 1, .h = r.h };
        try View.put(w, first, filter, .{ .id = try F(&eb, "{s}.end", .{nid}), .parent = nid, .role = "handle", .name = "Note end", .rect = er, .visible = View.vis(er, P.grid), .actions = "[\"drag\"]" });
        const vr = velStem(v, P, n);
        try View.put(w, first, filter, .{ .id = try F(&eb, "piano_roll.velocity.{d}", .{n.id}), .parent = "piano_roll.velocity", .role = "slider", .name = "Velocity", .rect = vr, .visible = View.vis(vr, P.vel), .value = try F(&b2, "{{\"current\":{d:.3},\"min\":0,\"max\":1}}", .{n.velocity}), .actions = "[\"drag\"]" });
    }
}

// ------------------------------------------------------------------ tests

test "scale lock and chord stamps" {
    var s: State = .{ .mode = .major, .root = 0 };
    try std.testing.expect(inScale(&s, 60) and !inScale(&s, 61));
    try std.testing.expectEqual(@as(u8, 60), lockKey(&s, 61)); // ties go down
    try std.testing.expectEqual(@as(u8, 65), lockKey(&s, 66) - 0); // F# → F
    var b: [4]u8 = undefined;
    s.chord = .scale_triad;
    try std.testing.expectEqualSlices(u8, &.{ 62, 65, 69 }, chordKeys(&s, 62, &b)); // D minor in C major
    s.chord = .scale_seventh;
    try std.testing.expectEqualSlices(u8, &.{ 67, 71, 74, 77 }, chordKeys(&s, 67, &b)); // G7
    s.chord = .maj7;
    try std.testing.expectEqualSlices(u8, &.{ 60, 64, 67, 71 }, chordKeys(&s, 60, &b));
    s.chord = .off;
    try std.testing.expectEqualSlices(u8, &.{60}, chordKeys(&s, 60, &b));
    s.mode = .pentatonic_minor;
    s.root = 9; // A minor pentatonic: A C D E G
    try std.testing.expect(inScale(&s, 57) and inScale(&s, 60) and !inScale(&s, 59));
    var nb: [8]u8 = undefined;
    try std.testing.expectEqualStrings("C3", keyName(60, &nb));
}
