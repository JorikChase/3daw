//! M4 UI (D27, D30, D36): MIDI clips in the arrangement and the piano roll.
//!
//! - Arrangement: MIDI clips draw as a colour strip + mini note bars; drag moves (also to another
//!   track), edges trim (left trim keeps the notes in place: offset follows), double-click opens
//!   the clip in the piano roll, double-click on an empty MIDI-track lane does nothing (D177 J8, as in Live; ⇧⌘M inserts a clip).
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
/// MIDI depth: the tools strip under the title (fold, note tools, lane picker, steps).
pub const tools_h: f32 = 28; // D93: 24 pt chips

/// MIDI depth: what the lane under the grid shows and edits.
/// `param`: track automation of any parameter (`State.param`: mixer, a device), drawn and edited
/// in the clip's window (the MIDI Clip View's Envelopes box picks it).
pub const LaneKind = enum { velocity, release, pitch, pressure, slide, cc, param };
/// The CC lanes the lane chip cycles through (any 0..127 via ⌘K "piano lane cc N" / MCP).
pub const cc_cycle = [_]u7{ 1, 11, 64, 74 };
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

pub const note_names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

/// UI-only piano-roll state (not in the project, not shared).
pub const State = struct {
    clip: ?Id = null,
    /// MIDI clip selected in the arrangement.
    sel_clip: ?Id = null,
    tool: vw.PrTool = .draw,
    ppq: f32 = 72,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    /// D93: 16 pt rows by default, so notes read (and hit) as buttons.
    key_h: f32 = 16,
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
    // MIDI depth (docs/ux/midi-depth.md)
    /// Fold: rows show only in-scale keys (scale set) or only the clip's keys (no scale).
    fold: bool = false,
    /// Row table, top to bottom (`n_rows` used); identity 127..0 when not folded.
    rows: [128]u8 = blk: {
        var r: [128]u8 = undefined;
        for (&r, 0..) |*x, i| x.* = 127 - @as(u8, @intCast(i));
        break :blk r;
    },
    n_rows: u8 = 128,
    lane: LaneKind = .velocity,
    /// Pitch lane range ± semitones, fitted to the clip's curves each frame (2, 5, 12, 24, 48).
    pitch_span: f32 = 2,
    /// Fold state the view was last centred for (toggling fold recentres).
    centred_fold: bool = false,
    cc: u7 = 1,
    /// `lane == .param`: the parameter shown (MIDI Clip View ▸ Envelopes).
    param: M.ParamAddr = .{ .owner = 0, .param = 0 },
    /// Swing for the tools-strip / ⇧⌘U quantise, 0..1.
    swing: f32 = 0,
    arp: M.ArpStyle = .up,
    // ---- D93 playful notes (docs/ux/playful-notes.md)
    color_mode: @import("note_btn.zig").ColorMode = .pitch,
    /// Notes placed here, for the landing pop: (content tick, key) waiting for its id, then ids
    /// with the clock time they landed.
    pop_wait: ?struct { clip: Id, tick: Tick, key: u8 } = null,
    born: [8]struct { id: Id = 0, t: f32 = 0 } = @splat(.{}),
    born_i: u8 = 0,
    /// ⌘4: snap to the grid (Live: snap toggle).
    snap: bool = true,
    // D93 step sequencer: page (in pages of the visible step count), first row shown, the row
    // pattern actions apply to, the pattern-library list (D94 hook) open.
    step_page: u8 = 0,
    step_row0: u8 = 0,
    step_row: ?u8 = null,
    pat_lib: bool = false,
    /// D94: the pattern library list (parsed on first open), its genre, scroll, audition.
    pat: @import("patlib_ui.zig").LibState = .{},
    /// A CC point waiting for its lane to exist (the lane is created by the first click).
    cc_pending: ?struct { track: Id, tick: Tick, value: f32 } = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.sel.deinit(gpa);
        s.orig.deinit(gpa);
        s.clipboard.deinit(gpa);
        s.known.deinit(gpa);
        s.pat.deinit(gpa);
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

pub fn modeLabel(m: ScaleMode) []const u8 {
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

pub fn noteOf(p: *const core.Project, id: Id) ?*const M.Note {
    const loc = M.findNote(p, id) orelse return null;
    return &p.tracks.items[loc.track].notes.items[loc.index];
}

/// Open `clip` in the piano roll (bottom area switches to it).
pub fn open(v: *View, p: *const core.Project, clip: Id) void {
    v.bottom = .piano;
    v.cv.clip = null; // the Clip slot shows this MIDI clip, not an audio clip (clip_view_ui)
    if (v.pr.clip == null or v.pr.clip.? != clip) v.pr.sel.clearRetainingCapacity();
    v.pr.clip = clip;
    v.pr.sel_clip = clip;
    if (clipOf(p, clip)) |c| {
        v.sel_track = c.tr.id;
        if (isKit(c.tr)) v.pr.fold = true; // D177 J1: a kit's clip opens folded to its pads
    }
    // Live: opening a clip shows it in the detail view and gives that view the keys
    const t = @import("areas_view.zig").tree(v);
    if (v.ws.detail != @import("area_tree.zig").nil) t.focus = v.ws.detail;
}

// ------------------------------------------------------------------ geometry

pub const Parts = struct { title: Rect, tools: Rect, ruler: Rect, keys: Rect, grid: Rect, vel_keys: Rect, vel: Rect, loopbar: Rect = .{} };

/// MIDI Clip View: the loop bar (start / end markers, loop brace) over the ruler.
pub const loopbar_h: f32 = 12;

/// The piano roll's rect: the detail area, less the MIDI Clip View's boxes (`Layout.pr_inset`).
pub fn area(L: Layout) Rect {
    const a = L.panel;
    const i = std.math.clamp(L.pr_inset, 0, a.w);
    return .{ .x = a.x + i, .y = a.y, .w = a.w - i, .h = a.h };
}

pub fn parts(L: Layout) Parts {
    const a = area(L);
    // D93 responsive: the tools strip folds away below 220 pt, the lane below 260 pt
    const th: f32 = if (a.h < 220) 0 else std.math.clamp(a.h - title_h, 0, tools_h);
    const lb: f32 = if (L.pr_embed and a.h >= 140) loopbar_h else 0;
    const r_y = a.y + title_h + th + lb;
    const rh = std.math.clamp(a.h - title_h - th - lb, 0, ruler_h);
    const top = r_y + rh;
    const vh: f32 = if (a.h < 260) 0 else std.math.clamp((a.h - title_h - th - lb - rh) / 3, 0, vel_h); // small areas: smaller lane
    const vel_y = a.y + a.h - vh;
    return .{
        .loopbar = .{ .x = a.x + key_w, .y = a.y + title_h + th, .w = @max(0, a.w - key_w), .h = lb },
        .title = .{ .x = a.x, .y = a.y, .w = a.w, .h = title_h },
        .tools = .{ .x = a.x, .y = a.y + title_h, .w = a.w, .h = th },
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
/// Row of `key` in the (possibly folded) row table: a key that is folded away sits on the row
/// of the nearest shown key below it.
pub fn rowOf(s: *const State, key: u8) usize {
    if (!s.fold) return 127 - @as(usize, key);
    for (s.rows[0..s.n_rows], 0..) |k, i| if (k <= key) return i;
    return @as(usize, s.n_rows) -| 1;
}
pub fn keyY(v: *const View, P: Parts, key: u8) f32 {
    return P.grid.y + @as(f32, @floatFromInt(rowOf(&v.pr, key))) * v.pr.key_h - v.pr.scroll_y;
}
pub fn yKey(v: *const View, P: Parts, y: f32) i32 {
    const row = @as(i32, @intFromFloat(@floor((y - P.grid.y + v.pr.scroll_y) / v.pr.key_h)));
    if (!v.pr.fold) return 127 - row;
    if (row < 0) return @as(i32, v.pr.rows[0]) + 1;
    if (row >= v.pr.n_rows) return -1;
    return v.pr.rows[@intCast(row)];
}

/// D177 J1: the clip's track plays a kit (a Sampler Rack's pads).
pub fn isKit(tr: *const core.Track) bool {
    return tr.pads.items.len > 0;
}

/// D177 J1: the kit pad a key plays on `tr` (its name for the key column), if any.
pub fn padName(tr: *const core.Track, key: u8) ?[]const u8 {
    for (tr.pads.items) |*pd| if (pd.note == key) return if (pd.name.len > 0) pd.name.slice() else null; // by pointer: the name lives in the pad
    return null;
}

/// Rebuild the row table for the open clip (fold on: on a kit track the pads' keys, else
/// in-scale keys; and the clip's own keys).
pub fn updateRows(s: *State, cl: ?ClipLoc) void {
    var n: u8 = 0;
    if (s.fold) {
        var used: [128]bool = @splat(false);
        var any = false;
        if (cl) |c| for (c.nt.notes.items) |nt| if (nt.clip == c.key) {
            used[nt.key] = true;
            any = true;
        };
        // D177 J1: a kit folds to its pads (Live's Drum Rack clip: one row per pad)
        if (cl) |c| if (isKit(c.tr)) {
            for (c.tr.pads.items) |pd| used[@min(pd.note, 127)] = true;
            var k: i32 = 127;
            while (k >= 0) : (k -= 1) if (used[@intCast(k)]) {
                s.rows[n] = @intCast(k);
                n += 1;
            };
            s.n_rows = n;
            return;
        };
        var k: i32 = 127;
        while (k >= 0) : (k -= 1) {
            const kk: u8 = @intCast(k);
            const show = if (s.mode != .off) inScale(s, kk) or used[kk] else (!any or used[kk]);
            if (show) {
                s.rows[n] = kk;
                n += 1;
            }
        }
    }
    if (n == 0) {
        for (&s.rows, 0..) |*x, i| x.* = 127 - @as(u8, @intCast(i));
        n = 128;
    }
    s.n_rows = n;
}
fn floorT(v: *const View, t: Tick, mods: T.Mods) Tick {
    if (mods.cmd or !v.pr.snap) return t;
    return @divFloor(t, v.pr.grid) * v.pr.grid;
}

pub fn tickXPub(v: *const View, P: Parts, t: Tick) f32 {
    return tickX(v, P, t);
}

pub fn noteRect(v: *const View, P: Parts, n: *const M.Note) Rect {
    const x0 = tickX(v, P, n.tick);
    const x1 = tickX(v, P, n.tick + n.length);
    return .{ .x = x0, .y = keyY(v, P, n.key) + 0.5, .w = @max(2, x1 - x0 - 0.5), .h = v.pr.key_h - 1 };
}

fn velStem(v: *const View, P: Parts, n: *const M.Note) Rect {
    const x = tickX(v, P, n.tick);
    const h = (P.vel.h - 8) * (if (v.pr.lane == .release) n.release else n.velocity);
    return .{ .x = x - 3, .y = P.vel.y + P.vel.h - 4 - h, .w = 7, .h = @max(3, h) };
}

/// Scroll so the clip's notes (or C3..C5) are in view, once per opened clip.
fn centre(v: *View, P: Parts, p: *const core.Project) void {
    const id = v.pr.clip orelse return;
    if (v.pr.centred_for != null and v.pr.centred_for.? == id and v.pr.centred_fold == v.pr.fold) return;
    const only_rows = v.pr.centred_for != null and v.pr.centred_for.? == id; // fold toggled: keys only
    v.pr.centred_for = id;
    v.pr.centred_fold = v.pr.fold;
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
    v.pr.scroll_y = @max(0, @as(f32, @floatFromInt(rowOf(&v.pr, @intFromFloat(@round(mid))))) * v.pr.key_h - P.grid.h / 2);
    // D177 J1: a kit opens at C1 (its first pad on the bottom row in view)
    if (isKit(c.tr)) v.pr.scroll_y = @max(0, @as(f32, @floatFromInt(rowOf(&v.pr, 36) + 1)) * v.pr.key_h - P.grid.h);
    if (only_rows) return;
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
    // D203: live preview while double-click-dragging a new MIDI clip
    if (v.drag == .midi_create and v.drag.midi_create.track == tr.id) {
        const d = v.drag.midi_create;
        const a = @min(d.t0, d.t1);
        const b = @max(d.t0, d.t1);
        const row = v.trackRow(L, i);
        const x0 = v.tickToX(L, a);
        const x1 = v.tickToX(L, b);
        const lc = L.lanes;
        const col = @import("skin.zig").trackColor(&v.tok, tr.color);
        const pr = Rect{ .x = x0, .y = row.y + 1, .w = @max(4, x1 - x0), .h = @max(8, row.h - 2) };
        e.rect(pr.intersect(lc), tk.withAlpha(col, 72), v.tok.radius_sm, lc);
        e.rect((Rect{ .x = pr.x, .y = pr.y, .w = pr.w, .h = 13 }).intersect(lc), tk.withAlpha(col, 190), v.tok.radius_sm, lc);
        const bars = @as(f64, @floatFromInt(b - a)) / @as(f64, @floatFromInt(tpq * @as(Tick, @max(1, p.beats_per_bar))));
        var lb: [24]u8 = undefined;
        const lab = std.fmt.bufPrint(&lb, "MIDI \u{00b7} {d:.1} bars", .{bars}) catch "MIDI";
        if (pr.w > 24) vw.textFit(e, .micro, lab, @max(pr.x + 4, lc.x + 4), pr.y + 10, @import("theme.zig").titleInk(col), pr.w - 8, pr.intersect(lc));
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
        e.text(.xs_medium, if (c.name.len > 0) c.name.slice() else "MIDI", @max(r.x, lc.x) + 4, r.y + 10, @import("theme.zig").titleInk(col), nc.intersect(lc));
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
                // Live's clip loop: each pass shows its own window of the notes
                var pb: [256]M.LoopPass = undefined;
                const passes = M.midiPasses(&pb, c);
                for (passes) |ps| {
                    if (v.tickToX(L, ps.start) > lc.x + lc.w or v.tickToX(L, ps.start + ps.length) < lc.x) continue;
                    for (nk.nt.notes.items) |n| if (n.clip == nk.key) {
                        const t0 = ps.start + (n.tick - ps.offset);
                        if (t0 >= ps.start + ps.length or t0 + n.length <= ps.start) continue;
                        const x0 = v.tickToX(L, @max(t0, ps.start));
                        const x1 = v.tickToX(L, @min(t0 + n.length, ps.start + ps.length));
                        const yf = if (span <= 1) 0.5 else @as(f32, @floatFromInt(hi - n.key)) / (span - 1);
                        e.rect(.{ .x = x0, .y = body.y + yf * (body.h - nh), .w = @max(1, x1 - x0 - 0.5), .h = nh }, if (n.mute) tk.withAlpha(col, 90) else tk.mix(col, 0xffffffff, 0.25), 0, bc);
                    };
                }
            }
            {
                var pb: [256]M.LoopPass = undefined;
                vw.View.loopSeams(v, e, L, M.midiPasses(&pb, c), r, col);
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

/// D93: a 24 pt-high chip (tools strip, step sequencer): the minimum hit size at any window size.
fn chip24(v: *View, id: []const u8, tag: vw.Target, name: []const u8, label: []const u8, on: bool, w: f32) void {
    const k = &v.lk;
    const t = &v.tok;
    wg.button(k, t, LK.Opts{ .id = id, .tag = tag, .role = "button", .name = name, .states = k.fmt(",\"checked\":{}", .{on}), .actions = "[\"click\"]", .w = .fixed, .wv = @max(24, w), .h = .fixed, .hv = 24 }, label, on, t.accent);
}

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
    if (L.pr_embed) return; // the MIDI Clip View's title row carries the editor's tools
    const t = &v.tok;
    const k = &v.lk;
    _ = k.begin(parts(L).title, L.panel);
    {
        k.box(.{ .id = "piano_roll.toolbar", .role = "toolbar", .name = "Piano roll", .w = .grow, .h = .grow, .bg = t.area_header, .pad = .{ .l = 8, .r = 12 }, .gap = 4, .cross = .center });
        defer k.end();
        editorChips(v, true);
        if (c != null) @import("clip_view_midi.zig").boxesChip(v, false); // show the MIDI Clip View's boxes
        k.leaf(.{ .w = .fixed, .wv = 8 });
        toolbarItems(v, area(L).w, c, false);
    }
    k.finish();
}

/// The editor's tools (Draw / Select, scale, chord, ghosts) into an open kit row; `embedded`: the
/// MIDI Clip View's title row (its boxes show the clip's name and loop).
pub fn toolbarItems(v: *View, w: f32, c: ?ClipLoc, embedded: bool) void {
    const t = &v.tok;
    const k = &v.lk;
    const s = &v.pr;
    // D93 responsive: below 900 pt Chord and Other tracks go (still in ⌘K / the menu), below
    // 620 pt Ghosts and the scale name shorten; Draw/Select and the scale root always stay
    chip(v, "piano_roll.tool.draw", .{ .pr_tool = .draw }, "Draw", "Draw", s.tool == .draw, 40);
    chip(v, "piano_roll.tool.select", .{ .pr_tool = .select }, "Select", "Select", s.tool == .select, 44);
    k.leaf(.{ .w = .fixed, .wv = 8 });
    chip(v, "piano_roll.scale_root", .pr_root, "Scale root", note_names[s.root % 12], s.mode != .off, 26);
    if (w >= 620) chip(v, "piano_roll.scale_mode", .pr_mode, "Scale", modeLabel(s.mode), s.mode != .off, 76);
    if (w >= 900) chip(v, "piano_roll.chord", .pr_chord, "Chord stamp", chordLabel(s.chord), s.chord != .off, 70);
    k.leaf(.{ .w = .fixed, .wv = 8 });
    if (w >= 620) chip(v, "piano_roll.ghosts", .pr_ghosts, "Ghost notes", "Ghosts", s.ghosts, 48);
    if (w >= 900) chip(v, "piano_roll.others", .pr_others, "Other tracks", "Other tracks", s.others, 74);
    k.leaf(.{ .w = .grow });
    if (embedded) return;
    if (c) |cl| {
        if (w >= 1180) if (v.project) |pp| @import("devices_ui.zig").loopControls(v, pp, cl.clip.id); // Live's Clip View loop
        k.leaf(.{ .w = .fixed, .wv = 8 });
        k.text(cl.tr.name.slice(), .{ .face = .sm, .color = t.text_dim });
        k.leaf(.{ .w = .fixed, .wv = 6 });
        k.text(if (cl.clip.name.len > 0) cl.clip.name.slice() else "MIDI clip", .{ .face = .sm, .color = t.text_secondary });
    } else k.text(if (w >= 680) "Double-click a MIDI clip to edit it" else "No clip", .{ .face = .sm, .color = t.text_dim });
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    const P = parts(L);
    const A = area(L);
    if (!L.pr_embed) { // embedded: the MIDI Clip View drew the area and its title row
        e.rect(.{ .x = A.x, .y = A.y - 1, .w = A.w, .h = 1 }, t.line_divider, 0, .{ .x = A.x, .y = A.y - 1, .w = A.w, .h = 1 });
        e.rect(A, t.surface_panel, 0, A);
    }
    if (v.pr.clip) |id| if (clipOf(p, id) == null) {
        v.pr.clip = null;
    };
    const c = if (v.pr.clip) |id| clipOf(p, id) else null;
    v.node(.piano_area, A, A);
    updateRows(&v.pr, c);
    const kit_tr: ?*const core.Track = if (c) |cl| (if (isKit(cl.tr)) cl.tr else null) else null; // D177 J1
    toolbar(v, L, c);
    if (!L.pr_embed) v.lk.emit(e, v.kitSink()); // embedded: the Clip View's kit holds the title row
    if (!L.pr_embed or P.tools.h > 0) {
        toolsStrip(v, L);
        v.lk.emit(e, v.kitSink());
    }
    if (v.bottom_collapsed) return; // header strip only
    const cl = c orelse return;
    flushCcPending(v, p);
    if (v.drag != .pr_curve) fitPitchSpan(&v.pr, cl); // not mid-drag: the lane would rescale under the pointer
    pitch_span = v.pr.pitch_span;
    emitRuler(v, e, P, p, cl);
    if (P.loopbar.h > 0) @import("clip_view_midi.zig").emitLoopBar(v, e, P, cl);
    centre(v, P, p);
    adoptPending(v, cl);
    const s = &v.pr;
    const G = P.grid;
    // rows
    e.rect(G, t.surface_inset, 0, G);
    const r0: usize = @intFromFloat(@max(0, @floor(s.scroll_y / s.key_h)));
    const r1: usize = @min(@as(usize, s.n_rows), @as(usize, @intFromFloat(@max(0, @ceil((s.scroll_y + G.h) / s.key_h)))) + 1);
    for (r0..@max(r0, r1)) |row| {
        const kk: u8 = s.rows[row];
        const y = G.y + @as(f32, @floatFromInt(row)) * s.key_h - s.scroll_y;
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
        if ((kk % 12 == 0 or (s.fold and s.n_rows < 128)) and s.key_h >= 8) { // folded: every row is named
            var nb: [8]u8 = undefined;
            // D177 J1: a kit's rows carry their pads' names
            const label = if (kit_tr) |ktr| padName(ktr, kk) orelse keyName(kk, &nb) else keyName(kk, &nb);
            e.text(.micro, label, kr.x + 3 + (if (t.look.skinned()) @as(f32, 2) else 0), y + s.key_h - 1.5, if (t.look.skinned()) t.text_secondary else t.surface_inset, (Rect{ .x = kr.x, .y = y, .w = kr.w, .h = s.key_h }).intersect(P.keys));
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
    // this clip's notes: D93 buttons (colour by pitch class / velocity / track, velocity as fill,
    // hover lift, press squash, landing pop when motion is allowed)
    const ccol = tk.fromRgb24(cl.clip.color);
    const nb = @import("note_btn.zig");
    const motion = v.anim.springs(true);
    for (cl.nt.notes.items) |*n| {
        if (n.clip != cl.key) continue;
        const r = noteRect(v, P, n);
        if (r.x > G.x + G.w or r.x + r.w < G.x or r.y > G.y + G.h or r.y + r.h < G.y) continue;
        const sel = s.sel.contains(n.id);
        // a note placed here just appeared: it lands now
        if (s.pop_wait) |pw| if (pw.clip == cl.clip.id and pw.tick == n.tick and pw.key == n.key) {
            s.born[s.born_i % s.born.len] = .{ .id = n.id, .t = v.anim.t };
            s.born_i +%= 1;
            s.pop_wait = null;
        };
        var pop: f32 = 0;
        for (s.born) |b| if (b.id == n.id) {
            pop = nb.popOf(v.anim.t - b.t, motion);
        };
        const hover = switch (v.hover) {
            .piano_note, .piano_note_r => |id| id == n.id,
            else => false,
        };
        const pressed = switch (v.drag) {
            .pr_move => |d| d.anchor == n.id and d.last_dt == 0 and d.last_dk == 0,
            .pr_resize => |d| d.anchor == n.id and d.last == 0,
            else => false,
        };
        const skinned = t.look.skinned();
        var shp: ?@import("prim.zig").ShapeStyle = null;
        if (skinned) {
            var st = t.look.shapeOf(.clip).style();
            st.stroke = 0;
            shp = st;
        }
        const track_col = if (skinned) @import("skin.zig").trackColor(t, cl.clip.color) else tk.mix(ccol, 0xffffffff, 0.15);
        nb.draw_(e, r, .{
            .color = nb.colorOf(s.color_mode, n.key, n.velocity, track_col),
            .velocity = n.velocity,
            .selected = sel,
            .hover = hover,
            .pressed = pressed,
            .muted = n.mute,
            .pop = pop,
            .focus = t.focus_ring,
            .shape = shp,
            .fill = r.w > 10 and s.key_h >= 7,
        }, G);
        if (t.look.isDie() and r.w > 26 and s.key_h >= 9) {
            var kb: [8]u8 = undefined;
            e.text(.micro, keyName(n.key, &kb), r.x + 3, r.y + r.h - 1.5, t.text_primary, r.intersect(G));
        }
        if (n.hasExpression()) e.rect(.{ .x = r.x + 1, .y = r.y + r.h / 2 - 0.5, .w = @min(6, r.w - 2), .h = 1 }, t.modulation, 0, G);
        v.node(.{ .piano_note = n.id }, r, G);
        const ew = @min(6, r.w / 3);
        v.node(.{ .piano_note_r = n.id }, .{ .x = r.x + r.w - ew, .y = r.y, .w = ew + 1, .h = r.h }, G);
    }
    // D93: alt-drag duplicate preview (ghost copies of the selection at the drop offset)
    if (v.drag == .pr_dup) {
        const d = v.drag.pr_dup;
        for (s.orig.items) |o| {
            const k = @as(i32, o.key) + d.dk;
            if (k < 0 or k > 127) continue;
            const gn: M.Note = .{ .id = 0, .clip = cl.key, .tick = o.tick + d.dt, .length = o.length, .key = @intCast(k), .velocity = o.vel };
            const gr = noteRect(v, P, &gn);
            nb.draw_(e, gr, .{ .color = tk.withAlpha(nb.colorOf(s.color_mode, gn.key, o.vel, ccol), 120), .velocity = o.vel, .focus = t.focus_ring, .fill = false }, G);
        }
    }
    // collab polish: peers' selected notes and playheads in this clip
    @import("collab_ui.zig").emitPiano(v, e, P, cl, G);
    // playhead inside this clip
    const ph = v.status.playhead;
    if (ph >= cl.clip.start and ph < cl.clip.start + cl.clip.length) {
        const x = tickX(v, P, ph - cl.clip.start + cl.clip.offset);
        e.rect(.{ .x = x, .y = G.y, .w = 1, .h = G.h + P.vel.h }, if (v.status.recording) t.state_record else t.accent, 0, .{ .x = G.x, .y = G.y, .w = G.w, .h = G.h + P.vel.h });
    }
    // the lane (velocity, release, MPE curves or a CC automation lane)
    e.rect(P.vel_keys, t.area_header, 0, P.vel_keys);
    var lb: [16]u8 = undefined;
    e.text(.micro, laneLabel(s, &lb), P.vel_keys.x + 6, P.vel_keys.y + 14, t.text_dim, P.vel_keys);
    e.rect(P.vel, t.surface_inset, 0, P.vel);
    e.rect(.{ .x = P.vel.x, .y = P.vel.y, .w = P.vel.w, .h = 1 / v.scale }, t.line_divider, 0, P.vel);
    v.node(.piano_vel_lane, P.vel, P.vel);
    switch (s.lane) {
        .velocity, .release => {},
        .pitch, .pressure, .slide => emitCurves(v, e, P, cl, ccol),
        .cc, .param => emitCc(v, e, P, p, cl),
    }
    if (s.lane == .velocity or s.lane == .release) for (cl.nt.notes.items) |*n| {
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
    };
    // box selection
    if (v.drag == .pr_box) {
        const b = v.drag.pr_box;
        const r = Rect{ .x = @min(b.x0, b.x1), .y = @min(b.y0, b.y1), .w = @abs(b.x1 - b.x0), .h = @abs(b.y1 - b.y0) };
        e.rect(r, tk.withAlpha(t.accent, 40), 0, G);
    }
}

// ------------------------------------------------------------------ MIDI depth: tools strip + lanes

fn arpLabel(a: M.ArpStyle) []const u8 {
    return switch (a) {
        .up => "Arp up",
        .down => "Arp down",
        .up_down => "Arp up-down",
        .played => "Arp played",
    };
}

pub fn laneLabel(s: *const State, buf: []u8) []const u8 {
    return switch (s.lane) {
        .velocity => "Vel",
        .release => "Rel",
        .pitch => "Pitch",
        .pressure => "Press",
        .slide => "Slide",
        .cc => std.fmt.bufPrint(buf, "CC {d}", .{s.cc}) catch "CC",
        .param => "Env",
    };
}

/// Next lane in the chip's cycle: velocity, release, pitch, pressure, slide, CC 1/11/64/74.
pub fn nextLane(s: *State) void {
    switch (s.lane) {
        .velocity => s.lane = .release,
        .release => s.lane = .pitch,
        .pitch => s.lane = .pressure,
        .pressure => s.lane = .slide,
        .slide => {
            s.lane = .cc;
            s.cc = cc_cycle[0];
        },
        .cc => {
            for (cc_cycle, 0..) |c, i| if (c == s.cc and i + 1 < cc_cycle.len) {
                s.cc = cc_cycle[i + 1];
                return;
            };
            s.lane = .velocity;
        },
        .param => s.lane = .velocity,
    }
}

fn toolsStrip(v: *View, L: Layout) void {
    const t = &v.tok;
    const k = &v.lk;
    const s = &v.pr;
    const P = parts(L);
    if (P.tools.h <= 0) return;
    _ = k.begin(P.tools, area(L));
    {
        k.box(.{ .id = "piano_roll.tools", .role = "toolbar", .name = "Note tools", .w = .grow, .h = .grow, .bg = t.surface_panel, .pad = .{ .l = 8, .r = 12 }, .gap = 3, .cross = .center });
        defer k.end();
        // D93: 24 pt chips; below 900 pt the per-selection tools go to the radial note menu
        // (right-click a note) and ⌥ keys, below 560 pt only Fold, Quantize, Colour and Lane stay
        const w = area(L).w;
        chip24(v, "piano_roll.fold", .pr_fold, "Fold", "Fold", s.fold, 34);
        k.leaf(.{ .w = .fixed, .wv = 6 });
        chip24(v, "piano_roll.act.quantize", .{ .pr_act = .quantize }, "Quantize", "Quantize", false, 58);
        if (w >= 900) {
            chip24(v, "piano_roll.act.swing", .{ .pr_act = .swing }, "Swing", k.fmt("Swing {d:.0}%", .{s.swing * 100}), s.swing > 0, 62);
            chip24(v, "piano_roll.act.humanize", .{ .pr_act = .humanize }, "Humanize", "Humanize", false, 58);
            chip24(v, "piano_roll.act.legato", .{ .pr_act = .legato }, "Legato", "Legato", false, 44);
            chip24(v, "piano_roll.act.glue", .{ .pr_act = .glue }, "Glue", "Glue", false, 34);
            chip24(v, "piano_roll.act.split", .{ .pr_act = .split }, "Split", "Split", false, 34);
            chip24(v, "piano_roll.act.strum", .{ .pr_act = .strum }, "Strum", "Strum", false, 40);
            chip24(v, "piano_roll.act.arp", .{ .pr_act = .arp }, "Arpeggiate", "Arp", false, 30);
            chip24(v, "piano_roll.act.arp_style", .{ .pr_act = .arp_style }, "Arpeggio order", arpLabel(s.arp), false, 70);
        }
        k.leaf(.{ .w = .fixed, .wv = 6 });
        chip24(v, "piano_roll.color", .{ .pr_act = .color }, "Note colour", if (w >= 560) s.color_mode.label() else "Colour", s.color_mode != .pitch, if (w >= 560) 96 else 48);
        var lb: [16]u8 = undefined;
        if (s.lane != .velocity or w >= 400) chip24(v, "piano_roll.lane", .{ .pr_act = .lane }, "Lane", k.fmt("{s}", .{laneLabel(s, &lb)}), s.lane != .velocity, 50);
        k.leaf(.{ .w = .grow });
        if (w >= 400) chip24(v, "piano_roll.steps", .{ .pr_act = .steps }, "Step sequencer", "Steps", false, 44);
    }
    k.finish();
}

/// y of an expression value in the lane (pitch: ±pitch_span st, pressure/slide 0..1).
var pitch_span: f32 = 2; // set by emit from State.pitch_span (lane drawing + input, UI thread)

fn fitPitchSpan(s: *State, cl: ClipLoc) void {
    var m: f32 = 0;
    for (cl.nt.notes.items) |*n| if (n.clip == cl.key) {
        for (0..n.pitch_curve.n) |i| m = @max(m, @abs(n.pitch_curve.point(.pitch, i).v));
        m = @max(m, @abs(n.bend));
    };
    s.pitch_span = for ([_]f32{ 2, 5, 12, 24, 48 }) |sp| {
        if (m <= sp) break sp;
    } else 48;
}

fn curveY(lane: Rect, kind: M.CurveKind, val: f32) f32 {
    const u = switch (kind) {
        .pitch => std.math.clamp((val + pitch_span) / (2 * pitch_span), 0, 1),
        else => std.math.clamp(val, 0, 1),
    };
    return lane.y + 4 + (1 - u) * (lane.h - 8);
}
fn curveVal(lane: Rect, kind: M.CurveKind, y: f32) f32 {
    const u = std.math.clamp(1 - (y - lane.y - 4) / @max(1, lane.h - 8), 0, 1);
    return switch (kind) {
        .pitch => @round((u * 2 * pitch_span - pitch_span) * 4) / 4, // quarter-tone steps
        else => @round(u * 100) / 100,
    };
}

fn laneCurveKind(s: *const State) ?M.CurveKind {
    return switch (s.lane) {
        .pitch => .pitch,
        .pressure => .pressure,
        .slide => .slide,
        else => null,
    };
}

pub fn curvePointRect(v: *const View, P: Parts, n: *const M.Note, kind: M.CurveKind, i: usize) Rect {
    const pt = n.curve(kind).point(kind, i);
    const x = tickX(v, P, n.tick) + pt.t * (tickX(v, P, n.tick + n.length) - tickX(v, P, n.tick));
    const y = curveY(P.vel, kind, pt.v);
    return .{ .x = x - 3.5, .y = y - 3.5, .w = 7, .h = 7 };
}

fn emitCurves(v: *View, e: *draw.Emitter, P: Parts, cl: ClipLoc, ccol: tk.Rgba) void {
    const t = &v.tok;
    const s = &v.pr;
    const kind = laneCurveKind(s) orelse return;
    const lane = P.vel;
    // centre line (0 st / rest)
    const rest: f32 = switch (kind) {
        .pitch => 0,
        .pressure => 0,
        .slide => 0.5,
    };
    e.rect(.{ .x = lane.x, .y = curveY(lane, kind, rest), .w = lane.w, .h = 1 / v.scale }, t.line_grid, 0, lane);
    for (cl.nt.notes.items) |*n| {
        if (n.clip != cl.key) continue;
        const x0 = tickX(v, P, n.tick);
        const x1 = tickX(v, P, n.tick + n.length);
        if (x1 < lane.x or x0 > lane.x + lane.w) continue;
        const sel = s.sel.contains(n.id);
        const col = if (sel) t.modulation else tk.withAlpha(ccol, 150);
        const c = n.curve(kind);
        // the curve (or the static value) across the note
        const steps: usize = 24;
        var px = x0;
        var py = curveY(lane, kind, n.exprAt(kind, 0));
        for (1..steps + 1) |i| {
            const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const nx = x0 + u * (x1 - x0);
            const ny = curveY(lane, kind, n.exprAt(kind, u));
            e.segment(px, py, nx, ny, if (sel) 1.5 else 1, col, lane);
            px = nx;
            py = ny;
        }
        e.rect(.{ .x = x0, .y = lane.y + 2, .w = 1, .h = lane.h - 4 }, tk.withAlpha(col, 90), 0, lane);
        for (0..c.n) |i| {
            const r = curvePointRect(v, P, n, kind, i);
            e.rect(r, if (sel) t.modulation else ccol, if (t.look.skinned()) 0 else 3.5, lane);
            v.node(.{ .pr_curve_pt = .{ .note = n.id, .idx = @intCast(i) } }, r, lane);
        }
    }
}

/// The automation lane behind the CC lane (on any track: lanes are per parameter).
pub fn ccLane(p: *const core.Project, track: Id, cc: u7) ?*const M.AutoLane {
    return laneOf(p, .{ .owner = track, .param = M.params.midiCc(cc) });
}

pub fn laneOf(p: *const core.Project, addr: M.ParamAddr) ?*const M.AutoLane {
    for (p.tracks.items) |*tr| for (tr.auto_lanes.items) |*l| if (l.addr.eql(addr)) return l;
    return null;
}

/// The automation parameter the lane edits (CC N of the clip's track, or the picked parameter).
pub fn laneAddr(s: *const State, track: Id) ?M.ParamAddr {
    return switch (s.lane) {
        .cc => .{ .owner = track, .param = M.params.midiCc(s.cc) },
        .param => s.param,
        else => null,
    };
}

/// The track an automation lane for `addr` lives on (a device's track, else `track`).
fn laneTrack(p: *const core.Project, addr: M.ParamAddr, track: Id) Id {
    return @import("params_ui.zig").trackOf(p, addr) orelse track;
}

fn ccPointRect(v: *const View, P: Parts, cl: ClipLoc, pt: *const M.AutoPoint) Rect {
    const x = tickX(v, P, pt.tick - cl.clip.start + cl.clip.offset);
    const y = P.vel.y + 4 + (1 - pt.value) * (P.vel.h - 8);
    return .{ .x = x - 3.5, .y = y - 3.5, .w = 7, .h = 7 };
}

fn emitCc(v: *View, e: *draw.Emitter, P: Parts, p: *const core.Project, cl: ClipLoc) void {
    const t = &v.tok;
    const s = &v.pr;
    const lane = P.vel;
    const al = laneOf(p, laneAddr(s, cl.tr.id) orelse return) orelse {
        e.text(.micro, if (s.lane == .cc) "click to draw (adds the CC automation lane)" else "click to draw (adds the automation lane)", lane.x + 8, lane.y + lane.h / 2 + 3, t.text_dim, lane);
        return;
    };
    // the lane's points, in time order (song ticks → this clip's content ticks)
    var buf: [512]*const M.AutoPoint = undefined;
    var n: usize = 0;
    for (p.tracks.items) |*tr| for (tr.auto_points.items) |*pt| if (pt.lane == al.id and n < buf.len) {
        buf[n] = pt;
        n += 1;
    };
    std.mem.sort(*const M.AutoPoint, buf[0..n], {}, struct {
        fn lt(_: void, a: *const M.AutoPoint, b: *const M.AutoPoint) bool {
            return a.tick < b.tick;
        }
    }.lt);
    var prev: ?Rect = null;
    for (buf[0..n]) |pt| {
        const r = ccPointRect(v, P, cl, pt);
        if (prev) |q| e.segment(q.x + 3.5, q.y + 3.5, r.x + 3.5, r.y + 3.5, 1.5, t.automation, lane);
        prev = r;
        e.rect(r, t.automation, if (t.look.skinned()) 0 else 3.5, lane);
        v.node(.{ .pr_cc_pt = pt.id }, r, lane);
    }
}

/// The note whose span covers content tick `tick` (a selected one first).
fn noteAtTick(v: *const View, cl: ClipLoc, tick: Tick) ?*const M.Note {
    var any: ?*const M.Note = null;
    for (cl.nt.notes.items) |*n| {
        if (n.clip != cl.key or tick < n.tick or tick >= n.tick + n.length) continue;
        if (v.pr.sel.contains(n.id)) return n;
        if (any == null) any = n;
    }
    return any;
}

/// `n`'s curve of `kind` as command points, with point `skip` left out (none = keep all).
fn curvePoints(v: *View, n: *const M.Note, kind: M.CurveKind, extra: usize) ?[]M.CurvePoint {
    const c = n.curve(kind);
    const out = batch(v, M.CurvePoint, @as(usize, c.n) + extra) orelse return null;
    for (0..c.n) |i| out[i] = c.point(kind, i);
    return out;
}

fn laneDown(v: *View, P: Parts, p: *const core.Project, x: f32, y: f32) void {
    const s = &v.pr;
    const cl = clipOf(p, s.clip orelse return) orelse return;
    if (laneCurveKind(s)) |kind| {
        const n = noteAtTick(v, cl, xTick(v, P, x)) orelse return;
        if (n.curve(kind).n >= M.max_curve_points) return;
        const u = std.math.clamp(@as(f32, @floatFromInt(xTick(v, P, x) - n.tick)) / @as(f32, @floatFromInt(n.length)), 0, 1);
        const pts = curvePoints(v, n, kind, 1) orelse return;
        // insert in t order
        var at = pts.len - 1;
        while (at > 0 and pts[at - 1].t > u) : (at -= 1) pts[at] = pts[at - 1];
        pts[at] = .{ .t = u, .v = curveVal(P.vel, kind, y) };
        v.edit(.{ .set_note_curve = .{ .note = n.id, .kind = kind, .points = pts } }, 0);
        v.drag = .{ .pr_curve = .{ .note = n.id, .idx = @intCast(at), .lane = P.vel } };
        v.drag_serial +%= 1;
        return;
    }
    if (laneAddr(s, cl.tr.id)) |addr| {
        const tick = cl.clip.start + @max(0, floorT(v, xTick(v, P, x), .{})) - cl.clip.offset;
        const val = std.math.clamp(1 - (y - P.vel.y - 4) / @max(1, P.vel.h - 8), 0, 1);
        if (laneOf(p, addr)) |l| {
            v.edit(.{ .add_auto_point = .{ .lane = l.id, .tick = @max(0, tick), .value = @round(val * 127) / 127 } }, 0);
        } else {
            v.edit(.{ .add_auto_lane = .{ .track = laneTrack(p, addr, cl.tr.id), .addr = addr } }, 0);
            s.cc_pending = .{ .track = cl.tr.id, .tick = @max(0, tick), .value = @round(val * 127) / 127 };
        }
    }
}

/// A CC point clicked before its lane existed lands once the lane is there.
fn flushCcPending(v: *View, p: *const core.Project) void {
    const pend = v.pr.cc_pending orelse return;
    if (laneOf(p, laneAddr(&v.pr, pend.track) orelse return)) |l| {
        v.edit(.{ .add_auto_point = .{ .lane = l.id, .tick = pend.tick, .value = pend.value } }, 0);
        v.pr.cc_pending = null;
    }
}

fn act(v: *View, L: Layout, p: *const core.Project, a: vw.PrAct, mods: T.Mods) void {
    const s = &v.pr;
    const al = v.batch.allocator();
    switch (a) {
        .swing => s.swing = if (s.swing >= 0.75) 0 else s.swing + 0.25,
        .arp_style => s.arp = @enumFromInt((@intFromEnum(s.arp) + 1) % @typeInfo(M.ArpStyle).@"enum".fields.len),
        .lane => nextLane(s),
        .color => s.color_mode = s.color_mode.next(),
        .steps => openSteps(v),
        else => if (toolCmd(v, p, al, a, mods)) |c| v.edit(c, 0),
    }
    _ = L;
}

/// "Steps": the area showing the piano roll switches to the step sequencer (same clip, A53).
pub fn openSteps(v: *View) void {
    const avw = @import("areas_view.zig");
    if (v.ws.detail != @import("area_tree.zig").nil) _ = avw.apply(v, v.ws.detail, .{ .set_editor = .step_seq }) catch {};
}

/// The command a note tool makes for the selection (or the whole clip).
pub fn toolCmd(v: *View, p: *const core.Project, a: std.mem.Allocator, which: vw.PrAct, mods: T.Mods) ?core.Command {
    const s = &v.pr;
    const ids = targetIds(v, p, a) orelse return null;
    return switch (which) {
        .quantize => .{ .quantize_notes = .{ .notes = ids, .grid = s.grid, .strength = std.math.clamp(s.q_strength, 0, 1), .swing = if (mods.shift or s.swing > 0) s.swing else 0 } },
        .humanize => .{ .humanize_notes = .{ .notes = ids, .timing = @divTrunc(s.grid, 4), .velocity = 0.08, .seed = (@as(u64, v.drag_serial) << 20) ^ ids[0] } },
        .legato => .{ .legato_notes = .{ .notes = ids } },
        .glue => .{ .glue_notes = .{ .notes = ids } },
        .split => blk: {
            // at the playhead when it crosses a target note, else chop at the grid
            const cl = clipOf(p, s.clip orelse return null) orelse return null;
            const ph = v.status.playhead - cl.clip.start + cl.clip.offset;
            for (ids) |id| if (noteOf(p, id)) |n| if (ph > n.tick and ph < n.tick + n.length) break :blk .{ .split_notes = .{ .notes = ids, .at = ph } };
            break :blk .{ .split_notes = .{ .notes = ids, .every = s.grid } };
        },
        .strum => .{ .strum_notes = .{ .notes = ids, .step = @divTrunc(tpq, 8), .down = mods.shift } },
        .arp => .{ .arpeggiate_notes = .{ .notes = ids, .rate = s.grid, .style = s.arp, .gate = 0.9 } },
        else => null,
    };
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
    // D203: double-click & drag on an empty MIDI lane creates a clip of any length (4 bars if released without dragging).
    if (!v.right_down and clicks >= 2 and target == .lane) {
        const tid = target.lane;
        if (p.trackIndex(tid)) |ti| {
            const tr = &p.tracks.items[ti];
            if (tr.role == .normal and tr.kind == .midi and x >= L.lanes.x) {
                const t0 = @max(0, v.snap(v.xToTick(L, x), mods));
                const def_len: Tick = tpq * @as(Tick, @max(1, p.beats_per_bar)) * 4;
                v.sel_track = tid;
                v.sel_clip = null;
                v.drag = .{ .midi_create = .{ .track = tid, .x0 = x, .t0 = t0, .t1 = t0 + def_len, .dragged = false } };
                return true;
            }
        }
    }
    _ = y;
    return false;
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) void {
    const s = &v.pr;
    const P = parts(L);
    switch (target) {
        .add_midi_track => @import("arrsel_ui.zig").addMidiTrack(v, p),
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
            // the second press of a double-click on the note the first one just placed (not drawn
            // yet): one note, not two stacked (click-through test 2026-12-18)
            if (clicks >= 2) if (s.pop_wait) |pw| if (pw.clip == cl.clip.id and pw.tick == tick and pw.key == k) return;
            var keys: [4]u8 = undefined;
            const ks = chordKeys(s, k, &keys);
            const key = v.dragKey(60, cl.clip.id);
            s.sel.clearRetainingCapacity();
            const news = batch(v, M.NewNote, ks.len) orelse return;
            for (news, ks) |*nn, kk| nn.* = .{ .tick = tick, .length = s.note_len, .key = kk, .velocity = 100.0 / 127.0 };
            v.edit(.{ .add_notes = .{ .clip = cl.clip.id, .notes = news } }, key);
            v.drag_serial +%= 1;
            s.pop_wait = .{ .clip = cl.clip.id, .tick = tick, .key = ks[0] };
            // D93: keep dragging right to stretch the note just placed (Live/FL: draw-and-drag)
            v.drag = .{ .pr_place = .{ .clip = cl.clip.id, .tick = tick, .x0 = x, .len0 = s.note_len, .keys = keys, .n_keys = @intCast(ks.len), .last = s.note_len } };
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
            if (mods.alt and target == .piano_note) {
                v.drag = .{ .pr_dup = .{ .x0 = x, .y0 = y } };
                return;
            }
            if (target == .piano_note_r) {
                s.note_len = n.length;
                v.drag = .{ .pr_resize = .{ .x0 = x, .last = 0, .anchor = id } };
            } else v.drag = .{ .pr_move = .{ .x0 = x, .y0 = y, .last_dt = 0, .last_dk = 0, .anchor = id } };
        },
        .pr_fold => s.fold = !s.fold,
        .pr_act => |a| act(v, L, p, a, mods),
        .piano_vel_lane => laneDown(v, P, p, x, y),
        .pr_curve_pt => |cp| {
            const n = noteOf(p, cp.note) orelse return;
            const kind = laneCurveKind(s) orelse return;
            if (clicks >= 2) { // double-click removes the point
                const c = n.curve(kind);
                const pts = batch(v, M.CurvePoint, @max(1, c.n)) orelse return;
                var m: usize = 0;
                for (0..c.n) |i| if (i != cp.idx) {
                    pts[m] = c.point(kind, i);
                    m += 1;
                };
                v.edit(.{ .set_note_curve = .{ .note = n.id, .kind = kind, .points = pts[0..m] } }, 0);
                return;
            }
            v.drag = .{ .pr_curve = .{ .note = n.id, .idx = cp.idx, .lane = P.vel } };
        },
        .pr_cc_pt => |id| {
            if (clicks >= 2) return v.edit(.{ .remove_auto_point = .{ .point = id } }, 0);
            v.drag = .{ .pr_cc = .{ .point = id, .lane = P.vel } };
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
            // ⌥ during the drag: copy instead (Live); take-lane clips keep ⌥-drag = move (takes_ui)
            if (mods.alt) if (core.project.findMidiClip(p, d.clip)) |l| if (p.tracks.items[l.track].midi_clips.items[l.index].lane == core.project.none)
                return @import("seldrag_ui.zig").fromLive(v, L, p, d.clip, true, d.x0, d.start0, d.track0, d.last_start, d.last_track, v.dragKey(50, d.clip), x, y, mods);
            const start = @max(0, v.snap(d.start0 + v.dxToTicks(x - d.x0), mods));
            const track = if (v.trackAtY(L, p, y)) |i| p.tracks.items[i].id else d.last_track;
            d.below = v.belowTracks(L, p, y); // draft B.16: dropped there = a new MIDI track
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
        .midi_create => |*d| {
            if (!d.dragged and @abs(x - d.x0) >= 6) d.dragged = true;
            if (d.dragged) {
                const grid = vw.arrsel.gridTicks(v, @max(1, p.beats_per_bar));
                var t1: Tick = @max(@as(Tick, 0), v.snap(v.xToTick(L, x), mods));
                if (t1 == d.t0) t1 = d.t0 + grid;
                d.t1 = t1;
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
            for (ed) |*e| {
                if (s.lane == .release) e.release = @round(vel * 127) / 127 else e.velocity = q;
            }
            v.edit(.{ .edit_notes = .{ .edits = ed } }, key);
        },
        .pr_curve => |d| {
            const n = noteOf(p, d.note) orelse return;
            const kind = laneCurveKind(s) orelse return;
            const pts = curvePoints(v, n, kind, 0) orelse return;
            if (d.idx >= pts.len) return;
            const lo: f32 = if (d.idx > 0) pts[d.idx - 1].t else 0;
            const hi: f32 = if (d.idx + 1 < pts.len) pts[d.idx + 1].t else 1;
            const u = @as(f32, @floatFromInt(xTick(v, P, x) - n.tick)) / @as(f32, @floatFromInt(n.length));
            pts[d.idx] = .{ .t = std.math.clamp(u, lo, hi), .v = curveVal(d.lane, kind, y) };
            v.edit(.{ .set_note_curve = .{ .note = n.id, .kind = kind, .points = pts } }, v.dragKey(58, d.note));
        },
        .pr_cc => |d| {
            const cl = clipOf(p, s.clip orelse return) orelse return;
            const tick = cl.clip.start + @max(0, floorT(v, xTick(v, P, x), mods)) - cl.clip.offset;
            const val = std.math.clamp(1 - (y - d.lane.y - 4) / @max(1, d.lane.h - 8), 0, 1);
            v.edit(.{ .move_auto_point = .{ .point = d.point, .tick = @max(0, tick), .value = @round(val * 127) / 127 } }, v.dragKey(59, d.point));
        },
        .pr_place => |*d| {
            const cl = clipOf(p, d.clip) orelse return;
            const end = floorT(v, xTick(v, P, x), mods) + (if (mods.cmd or !s.snap) 0 else s.grid);
            const len = @max(min_len, if (x > d.x0 + 3) end - d.tick else d.len0);
            if (len == d.last) return;
            d.last = len;
            var n: usize = 0;
            for (cl.nt.notes.items) |nn| if (nn.clip == cl.key and nn.tick == d.tick) {
                for (d.keys[0..d.n_keys]) |k| n += @intFromBool(k == nn.key);
            };
            const ed = batch(v, M.NoteEdit, n) orelse return;
            var i: usize = 0;
            for (cl.nt.notes.items) |nn| if (nn.clip == cl.key and nn.tick == d.tick and i < n) {
                for (d.keys[0..d.n_keys]) |k| if (k == nn.key and i < n) {
                    ed[i] = .{ .note = nn.id, .tick = nn.tick, .length = len, .key = nn.key, .velocity = nn.velocity };
                    i += 1;
                };
            };
            s.note_len = len; // the next click places this length
            v.edit(.{ .edit_notes = .{ .edits = ed[0..i] } }, v.dragKey(60, d.clip));
        },
        .pr_dup => |*d| {
            d.dt = snapDelta(v, dxTicks(v, x - d.x0), mods);
            d.dk = @intFromFloat(@round(-(y - d.y0) / s.key_h));
        },
        .pr_box => |*d| {
            d.x1 = x;
            d.y1 = y;
        },
        else => {},
    }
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
        .midi_create => |d| {
            const start = @min(d.t0, d.t1);
            const grid = vw.arrsel.gridTicks(v, @max(1, p.beats_per_bar));
            const len: Tick = @max(grid, @max(d.t0, d.t1) - start);
            var top: Id = 0;
            for (p.tracks.items) |*t| for (t.midi_clips.items) |c| {
                top = @max(top, c.id);
            };
            v.new_midi_after = top;
            v.sel_track = d.track;
            v.sel_clip = null;
            v.edit(.{ .add_midi_clip = .{ .track = d.track, .start = start, .length = len } }, 0);
        },
        .pr_dup => |d| {
            if (d.dt == 0 and d.dk == 0) return;
            const cid = v.pr.clip orelse return;
            const news = batch(v, M.NewNote, v.pr.orig.items.len) orelse return;
            var n: usize = 0;
            for (v.pr.orig.items) |o| {
                const k = @as(i32, o.key) + d.dk;
                if (k < 0 or k > 127) continue;
                news[n] = .{ .tick = @max(0, o.tick + d.dt), .length = o.length, .key = @intCast(k), .velocity = o.vel };
                n += 1;
            }
            if (n > 0) v.edit(.{ .add_notes = .{ .clip = cid, .notes = news[0..n] } }, 0);
        },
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
pub fn batch(v: *View, comptime E: type, n: usize) ?[]E {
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
pub fn targetIds(v: *View, p: *const core.Project, a: std.mem.Allocator) ?[]Id {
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
    // Live: keys go to the focused panel; the arrangement (or browser, Session) keeps ⌘D, ⌘C …
    switch (@import("arrsel_ui.zig").keyPanel(v)) {
        .arrangement => return clipKey(v, key),
        .browser, .session => return false,
        .detail, .other => {},
    }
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
            // D93 / Live: ⌘J joins the selected notes (legato moved to ⌥J)
            .j => {
                if (toolCmd(v, p, a, .glue, mods)) |c| v.edit(c, 0);
                return true;
            },
            .up, .down => {
                noteAction(v, p, if (key == .up) .octave_up else .octave_down);
                return true;
            },
            .digit4 => {
                s.snap = !s.snap;
                return true;
            },
            // MIDI depth: ⌘E split, ⌘G glue, ⌘H humanise, ⌘R strum, ⇧⌘U quantise with swing,
            // ⌘1 / ⌘2 grid finer / coarser (focused piano roll only: ⌘G groups tracks elsewhere)
            .e, .g, .h, .r => if (focused(v)) {
                const which: vw.PrAct = switch (key) {
                    .e => .split,
                    .g => .glue,
                    .h => .humanize,
                    else => .strum,
                };
                if (toolCmd(v, p, a, which, mods)) |c| v.edit(c, 0);
                return true;
            },
            .digit1 => if (focused(v)) {
                s.grid = @max(@divTrunc(tpq, 32), @divTrunc(s.grid, 2));
                return true;
            },
            .digit2 => if (focused(v)) {
                s.grid = @min(tpq * 4, s.grid * 2);
                return true;
            },
            else => {},
        }
    };
    // D93 quick actions on ⌥ (selection, else clip)
    if (v.bottom == .piano and s.clip != null and mods.alt and !mods.cmd and !mods.shift) {
        const na: ?NoteAct = switch (key) {
            .equal => .double,
            .minus => .halve,
            .r => .reverse,
            .i => .invert,
            .v => .rand_velocity,
            .j => .legato,
            else => null,
        };
        if (na) |x| {
            noteAction(v, p, x);
            return true;
        }
    }
    if (focused(v) and !mods.cmd) switch (key) {
        .b => {
            s.tool = if (s.tool == .draw) .select else .draw;
            return true;
        },
        .f => {
            s.fold = !s.fold;
            return true;
        },
        .digit0 => if (s.sel.count() > 0) {
            const ids = batch(v, Id, s.sel.count()) orelse return true;
            var all_muted = true;
            for (s.sel.keys(), ids) |id, *o| {
                o.* = id;
                if (noteOf(p, id)) |n| all_muted = all_muted and n.mute;
            }
            v.edit(.{ .set_notes_mute = .{ .notes = ids, .on = !all_muted } }, 0);
            return true;
        },
        .tab => if (s.clip) |cid| if (clipOf(p, cid)) |cl| {
            selectNext(v, cl, mods.shift);
            return true;
        },
        else => {},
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
                const fine = @max(1, @divTrunc(s.grid, 4));
                for (ed) |*e| {
                    var nk: i32 = e.key;
                    if (mods.alt) switch (key) { // ⌥: length and velocity
                        .left => e.length = @max(min_len, e.length - s.grid),
                        .right => e.length += s.grid,
                        .up => e.velocity = @min(1, e.velocity + 8.0 / 127.0),
                        .down => e.velocity = @max(1.0 / 127.0, e.velocity - 8.0 / 127.0),
                        else => {},
                    } else switch (key) {
                        .up => nk = if (mods.shift) nk + 12 else if (s.mode != .off) stepScale(s, e.key, 1) else nk + 1,
                        .down => nk = if (mods.shift) nk - 12 else if (s.mode != .off) stepScale(s, e.key, -1) else nk - 1,
                        .left => e.tick = @max(0, e.tick - (if (mods.shift) fine else s.grid)),
                        .right => e.tick += if (mods.shift) fine else s.grid,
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
    return clipKey(v, key);
}

/// ⌫ on the selected arrangement MIDI clip (the arrangement's key, kept here with the clip).
fn clipKey(v: *View, key: T.Key) bool {
    const s = &v.pr;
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

// ------------------------------------------------------------------ D93 quick note actions

pub const NoteAct = enum { up, down, octave_up, octave_down, double, halve, reverse, invert, humanize, legato, chop, strum, rand_velocity, glue };

pub fn noteActLabel(a: NoteAct) []const u8 {
    return switch (a) {
        .up => "Transpose +1",
        .down => "Transpose −1",
        .octave_up => "Octave up",
        .octave_down => "Octave down",
        .double => "Double",
        .halve => "Halve",
        .reverse => "Reverse",
        .invert => "Invert",
        .humanize => "Humanise",
        .legato => "Legato",
        .chop => "Chop",
        .strum => "Strum",
        .rand_velocity => "Random velocity",
        .glue => "Join",
    };
}

/// One quick action on the selected notes, else the whole clip: one command, one undo step.
pub fn noteAction(v: *View, p: *const core.Project, a: NoteAct) void {
    const al = v.batch.allocator();
    switch (a) {
        .up, .down, .octave_up, .octave_down => {
            const ids = targetIds(v, p, al) orelse return;
            const ed = batch(v, M.NoteEdit, ids.len) orelse return;
            const d: i32 = switch (a) {
                .up => 1,
                .down => -1,
                .octave_up => 12,
                else => -12,
            };
            var n: usize = 0;
            for (ids) |id| if (noteOf(p, id)) |nt| {
                const k = @as(i32, nt.key) + d;
                if (k < 0 or k > 127) return; // the whole selection moves or nothing does
                ed[n] = .{ .note = id, .tick = nt.tick, .length = nt.length, .key = @intCast(k), .velocity = nt.velocity };
                n += 1;
            };
            if (n > 0) v.edit(.{ .edit_notes = .{ .edits = ed[0..n] } }, 0);
        },
        .double, .halve, .reverse, .invert, .rand_velocity => {
            const ids = targetIds(v, p, al) orelse return;
            const op: M.NoteOp = switch (a) {
                .double => .double,
                .halve => .halve,
                .reverse => .reverse,
                .invert => .invert,
                else => .rand_velocity,
            };
            v.drag_serial +%= 1;
            v.edit(.{ .transform_notes = .{ .notes = ids, .op = op, .amount = 0.6, .seed = (@as(u64, v.drag_serial) << 24) ^ ids[0] } }, 0);
        },
        .humanize, .legato, .chop, .strum, .glue => {
            const which: vw.PrAct = switch (a) {
                .humanize => .humanize,
                .legato => .legato,
                .chop => .split,
                .strum => .strum,
                else => .glue,
            };
            if (toolCmd(v, p, al, which, .{})) |c| v.edit(c, 0);
        },
    }
}

/// The piano roll has the keyboard: notes selected, or the pointer over it.
fn focused(v: *const View) bool {
    if (v.bottom != .piano or v.pr.clip == null or v.cv.clip != null) return false;
    if (v.pr.sel.count() > 0) return true;
    return area(v.layout()).contains(v.pointer[0], v.pointer[1]);
}

/// The next in-scale key above (dir 1) or below (-1) `key`.
pub fn stepScale(s: *const State, key: u8, dir: i32) i32 {
    var k: i32 = key;
    while (true) {
        k += dir;
        if (k < 0 or k > 127) return std.math.clamp(k, 0, 127);
        if (inScale(s, @intCast(k))) return k;
    }
}

/// Tab / ⇧Tab: select the note after (before) the current one in time (ties by key).
fn selectNext(v: *View, cl: ClipLoc, back: bool) void {
    const s = &v.pr;
    const cur: ?*const M.Note = blk: {
        if (s.sel.count() == 0) break :blk null;
        for (cl.nt.notes.items) |*n| if (n.id == s.sel.keys()[s.sel.count() - 1]) break :blk n;
        break :blk null;
    };
    const before = struct {
        fn f(a: *const M.Note, b: *const M.Note) bool {
            return if (a.tick != b.tick) a.tick < b.tick else if (a.key != b.key) a.key < b.key else a.id < b.id;
        }
    }.f;
    var best: ?*const M.Note = null;
    for (cl.nt.notes.items) |*n| {
        if (n.clip != cl.key) continue;
        if (cur) |c| {
            if (n.id == c.id) continue;
            if (back and !before(n, c)) continue;
            if (!back and !before(c, n)) continue;
        }
        if (best == null or (if (back) before(best.?, n) else before(n, best.?))) best = n;
    }
    const b = best orelse return;
    s.sel.clearRetainingCapacity();
    s.sel.put(v.gpa, b.id, {}) catch {};
}

fn wheelVelocity(v: *View, p: *const core.Project, id: Id, dy: f32, fine: bool) bool {
    const n = noteOf(p, id) orelse return false;
    const step: f32 = (if (fine) @as(f32, 1) else 4) / 127.0 * (if (dy > 0) @as(f32, -1) else 1);
    if (dy == 0) return false;
    if (v.pr.sel.contains(id)) {
        snapshot(v, p);
        const ed = liveOrig(v, p) orelse return true;
        for (ed) |*e| e.velocity = std.math.clamp(@round((e.velocity + step) * 127) / 127, 1.0 / 127.0, 1);
        v.edit(.{ .edit_notes = .{ .edits = ed } }, v.dragKey(61, id ^ 0x77));
    } else {
        const ed = batch(v, M.NoteEdit, 1) orelse return true;
        ed[0] = .{ .note = id, .tick = n.tick, .length = n.length, .key = n.key, .velocity = std.math.clamp(@round((n.velocity + step) * 127) / 127, 1.0 / 127.0, 1) };
        v.edit(.{ .edit_notes = .{ .edits = ed } }, v.dragKey(61, id ^ 0x77));
    }
    return true;
}

/// Wheel over the piano roll (true = handled).
pub fn scrolled(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, dx: f32, dy: f32, mods: T.Mods) bool {
    if (v.bottom != .piano or v.cv.clip != null or !area(L).contains(x, y)) return false;
    const s = &v.pr;
    const P = parts(L);
    // D93: the wheel over a note sets its velocity (the selection's, if the note is selected);
    // Shift = fine. One undo step per wheel gesture.
    if (!mods.alt and !mods.cmd) switch (v.hitTest(x, y)) {
        .piano_note, .piano_note_r => |id| if (wheelVelocity(v, p, id, dy, mods.shift)) return true,
        else => {},
    };
    if (mods.alt or mods.cmd) {
        @import("zoom_ui.zig").prZoomAt(v, P, @max(x, P.grid.x), @exp(-dy * 0.01));
        return true;
    }
    if (mods.shift) {
        s.scroll_x = @max(0, s.scroll_x + dy + dx);
        return true;
    }
    s.scroll_x = @max(0, s.scroll_x + dx);
    s.scroll_y = std.math.clamp(s.scroll_y + dy, 0, @max(0, @as(f32, @floatFromInt(s.n_rows)) * s.key_h - P.grid.h));
    return true;
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    const F = std.fmt.bufPrint;
    var b1: [256]u8 = undefined;
    var b2: [640]u8 = undefined;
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
                .rect = if (L.hdr_right) vw.hclip(r, L.lanes) else r, // D117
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

    if (v.bottom != .piano or v.cv.clip != null) return; // the Clip View shows an audio clip
    const s = &v.pr;
    const P = parts(L);
    const c = if (s.clip) |id| clipOf(p, id) else null;
    try View.put(w, first, filter, .{
        .id = "piano_roll",
        .parent = "app",
        .role = "panel",
        .name = "Piano roll",
        .rect = area(L),
        .visible = true,
        .value = try F(&b2, "{{\"clip\":{d},\"tool\":\"{s}\",\"root\":\"{s}\",\"scale\":\"{s}\",\"chord\":\"{s}\",\"ghosts\":{},\"others\":{},\"selected\":{d},\"ppq\":{d:.2},\"key_h\":{d:.2},\"x_of_tick0\":{d:.1},\"y_of_key127\":{d:.1},\"fold\":{},\"rows\":{d},\"top_key\":{d},\"lane\":\"{s}\",\"cc\":{d},\"swing\":{d:.2},\"arp\":\"{s}\",\"grid\":{d}}}", .{
            if (s.clip) |id| id else 0, @tagName(s.tool), note_names[s.root % 12], @tagName(s.mode), @tagName(s.chord), s.ghosts, s.others, s.sel.count(), s.ppq, s.key_h, tickX(v, P, 0), keyY(v, P, 127), s.fold, s.n_rows, s.rows[0], @tagName(s.lane), s.cc, s.swing, @tagName(s.arp), s.grid,
        }),
    });
    const cl = c orelse return;
    try View.put(w, first, filter, .{ .id = "piano_roll.ruler", .parent = "piano_roll", .role = "ruler", .name = "Ruler", .rect = P.ruler, .visible = !v.bottom_collapsed and P.ruler.h > 0, .value = try F(&b2, "{{\"ppq\":{d:.4},\"scroll_x\":{d:.1}}}", .{ s.ppq, s.scroll_x }), .actions = "[\"drag\",\"double_click\"]" });
    try View.put(w, first, filter, .{ .id = "piano_roll.grid", .parent = "piano_roll", .role = "grid", .name = "Notes", .rect = P.grid, .visible = true, .actions = "[\"click\",\"drag\"]" });
    try View.put(w, first, filter, .{ .id = "piano_roll.keys", .parent = "piano_roll", .role = "keyboard", .name = "Keys", .rect = P.keys, .visible = true });
    var lnb: [16]u8 = undefined;
    try View.put(w, first, filter, .{ .id = "piano_roll.velocity", .parent = "piano_roll", .role = "lane", .name = laneLabel(s, &lnb), .rect = P.vel, .visible = true, .value = try F(&b2, "{{\"kind\":\"{s}\",\"cc\":{d}}}", .{ @tagName(s.lane), s.cc }), .actions = "[\"click\",\"drag\"]" });
    if (laneCurveKind(s)) |kind| for (cl.nt.notes.items) |*n| {
        if (n.clip != cl.key) continue;
        for (0..n.curve(kind).n) |i| {
            const r = curvePointRect(v, P, n, kind, i);
            const pt = n.curve(kind).point(kind, i);
            var cb: [96]u8 = undefined;
            try View.put(w, first, filter, .{ .id = try F(&cb, "piano_roll.curve.{d}.{d}", .{ n.id, i }), .parent = "piano_roll.velocity", .role = "handle", .name = @tagName(kind), .rect = r, .visible = View.vis(r, P.vel), .value = try F(&b2, "{{\"t\":{d:.4},\"v\":{d:.3}}}", .{ pt.t, pt.v }), .actions = "[\"drag\",\"double_click\"]" });
        }
    };
    if (laneAddr(s, cl.tr.id)) |la| if (laneOf(p, la)) |al| for (p.tracks.items) |*tr| for (tr.auto_points.items) |*pt| if (pt.lane == al.id) {
        const r = ccPointRect(v, P, cl, pt);
        var cb: [96]u8 = undefined;
        try View.put(w, first, filter, .{ .id = try F(&cb, "piano_roll.cc.{d}", .{pt.id}), .parent = "piano_roll.velocity", .role = "handle", .name = "CC point", .rect = r, .visible = View.vis(r, P.vel), .value = try F(&b2, "{{\"tick\":{d},\"value\":{d:.3}}}", .{ pt.tick, pt.value }), .actions = "[\"drag\",\"double_click\"]" });
    };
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
            .value = try F(&b2, "{{\"tick\":{d},\"length\":{d},\"key\":{d},\"velocity\":{d:.3},\"bend\":{d:.2},\"pressure\":{d:.2},\"timbre\":{d:.2},\"pan\":{d:.2},\"release\":{d:.3},\"curves\":[{d},{d},{d}],\"unit\":\"tick\"}}", .{ n.tick, n.length, n.key, n.velocity, n.bend, n.pressure, n.timbre, n.pan, n.release, n.pitch_curve.n, n.pressure_curve.n, n.slide_curve.n }),
            .actions = "[\"click\",\"double_click\",\"drag\"]",
        });
        var eb: [128]u8 = undefined;
        const ew = @min(6, r.w / 3);
        const er = Rect{ .x = r.x + r.w - ew, .y = r.y, .w = ew + 1, .h = r.h };
        try View.put(w, first, filter, .{ .id = try F(&eb, "{s}.end", .{nid}), .parent = nid, .role = "handle", .name = "Note end", .rect = er, .visible = View.vis(er, P.grid), .actions = "[\"drag\"]" });
        const vr = velStem(v, P, n);
        if (s.lane == .velocity or s.lane == .release) try View.put(w, first, filter, .{ .id = try F(&eb, "piano_roll.velocity.{d}", .{n.id}), .parent = "piano_roll.velocity", .role = "slider", .name = "Velocity", .rect = vr, .visible = View.vis(vr, P.vel), .value = try F(&b2, "{{\"current\":{d:.3},\"min\":0,\"max\":1}}", .{n.velocity}), .actions = "[\"drag\"]" });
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
