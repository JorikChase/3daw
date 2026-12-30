//! D166 interactive workflow guides: a guide is a list of steps over the real UI. Each step
//! outlines one real control (by its UI-tree id, the same ids MCP uses), says in one short
//! sentence what to do, and moves on when the user actually does it (a click on that control, a
//! key chord, or a state the UI tree shows: a node appears, a value changes, a count grows).
//! "Show me" does it for them through the normal input queue (the same path as a user's click or
//! MCP's ui_click). Every step has Back, Skip, Show me and Exit; Exit keeps the place, and the ?
//! menu then offers "Resume …" (saved in <prefs>/guides.zon, so it survives a restart).
//!
//! Guides are data: one ZON file each in design/guides/ (embedded by design/guides/lib.zig),
//! schema `Guide` below, format notes in design/guides/README.md.
//!
//! The card is an inline strip next to the outlined control, like the D157 report strip: no
//! popup window (D112), the rest of the window stays live. Motion (D36, D104): everything is
//! instant; the card's fade uses motion.duration.fast (0 today) and is skipped when motion is off
//! (OS Reduce Motion, the in-app setting) or headless. The outline does not pulse.
//!
//! MCP ids: guide (the card; value: guide, step, of, target, status, outcomes), guide.say,
//! guide.back, guide.skip, guide.show, guide.exit, guide.close (on the last card), guide.target
//! (the outlined control's bounds).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const vw = @import("view.zig");
const av = @import("areas_view.zig");
const lib = @import("guide_lib");

const View = vw.View;
const Rect = draw.Rect;

// ------------------------------------------------------------------ schema (design/guides/*.zon)

/// When a step counts as done. A step lists several; any one is enough.
pub const Cond = union(enum) {
    /// A press on a visible node matching the pattern (the user's or Show me's).
    click: []const u8,
    /// A key chord: "cmd+l", "shift+cmd+r", "space".
    key: []const u8,
    /// A visible node matching the pattern exists.
    node: []const u8,
    /// No visible node matches (a menu closed, a dialog went away).
    gone: []const u8,
    /// A node matching `id` whose JSON contains `text` (e.g. "\"checked\":true").
    has: struct { id: []const u8, text: []const u8 },
    /// More nodes match than when the step began (a clip, a track was added).
    grows: []const u8,
    /// The first matching node's value differs from when the step began (a fader moved).
    changes: []const u8,
};

/// What "Show me" does, in order, through the normal input queue.
pub const Act = union(enum) {
    click: []const u8,
    dclick: []const u8,
    rclick: []const u8,
    /// A key chord, as in `Cond.key`.
    key: []const u8,
    /// Text typed into the focused field.
    text: []const u8,
    /// Press on `from`, move to `to` (a pattern; empty = `from` moved by dx, dy), release;
    /// `mods` held ("alt", "shift+alt").
    drag: struct { from: []const u8, to: []const u8 = "", dx: f32 = 0, dy: f32 = 0, mods: []const u8 = "" },
};

pub const Step = struct {
    /// The control to outline: a UI-tree id pattern (see `match`). Empty = no outline.
    target: []const u8 = "",
    /// One short sentence: what to do.
    say: []const u8,
    done: []const Cond = &.{},
    show: []const Act = &.{},
};

pub const Guide = struct {
    format: []const u8 = "3daw-guide",
    version: u32 = 1,
    id: []const u8,
    title: []const u8,
    /// The ? menu label (short).
    menu: []const u8 = "",
    about: []const u8 = "",
    order: u32 = 100,
    steps: []const Step,
};

pub const max_steps = 64;

pub const Outcome = enum(u8) { open, done, shown, skipped };

/// <prefs>/guides.zon
pub const Prefs = struct {
    schema: []const u8 = "3daw.guides/1",
    /// The guide left with Exit (resumable) and its step.
    resume_id: []const u8 = "",
    resume_step: u32 = 0,
    /// Guides finished at least once (a check in the ? menu).
    finished: []const []const u8 = &.{},
};

// ------------------------------------------------------------------ state

pub const Ref = struct { id: []const u8, name: []const u8, rect: Rect, visible: bool, raw: []const u8 };

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    guides: []Guide = &.{},
    load_error: [160]u8 = undefined,
    load_error_len: u8 = 0,

    active: bool = false,
    g: u8 = 0,
    step: u16 = 0,
    finished: bool = false,
    outcomes: [max_steps]Outcome = @splat(.open),
    /// Frames until the step's baseline (counts, values) is taken: the effects of the click that
    /// finished the last step land first (the app applies edits after the frame).
    base_wait: u8 = 0,
    base_count: [8]u32 = @splat(0),
    base_value: [8]u64 = @splat(0),
    /// A click / key condition of this step was met (seen in `observeDown` / `observeKey`).
    hit: bool = false,
    /// D190: this step's own Esc was pressed (the next Esc leaves the guide).
    esc_used: bool = false,
    /// Show me is running action `show_i`, phase `show_phase` (drags take several frames).
    showing: bool = false,
    shown: bool = false,
    show_i: u8 = 0,
    show_phase: u8 = 0,
    show_wait: u8 = 0,
    show_a: [2]f32 = .{ 0, 0 },
    show_b: [2]f32 = .{ 0, 0 },
    status: [120]u8 = undefined,
    status_len: u8 = 0,

    resume_id: [32]u8 = undefined,
    resume_len: u8 = 0,
    resume_step: u16 = 0,
    /// Bit k: guide k finished at least once.
    finished_mask: u64 = 0,
    prefs_path: ?[]u8 = null,
    saved_key: u64 = 0,

    // the last tree scan
    buf: std.ArrayList(u8) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    frame: u32 = 0,
    target: ?Rect = null,
    target_visible: bool = false,
    opened_ns: u64 = 0,
};

fn st(v: *View) *State {
    return &v.guide;
}

// ------------------------------------------------------------------ loading

/// Parse the shipped guides once (first use). A guide that does not parse is left out and its
/// error kept for the test and the log.
pub fn ensureLoaded(v: *View) void {
    const s = st(v);
    if (s.arena != null) return;
    s.arena = std.heap.ArenaAllocator.init(v.gpa);
    const a = s.arena.?.allocator();
    var list: std.ArrayList(Guide) = .empty;
    for (lib.files) |f| {
        var diag: std.zon.parse.Diagnostics = .{};
        const g = std.zon.parse.fromSliceAlloc(Guide, a, f.src, &diag, .{ .ignore_unknown_fields = true }) catch {
            const m = std.fmt.bufPrint(&s.load_error, "{s} did not parse", .{f.name}) catch "";
            s.load_error_len = @intCast(m.len);
            std.log.warn("ui: guide {s} did not parse", .{f.name});
            continue;
        };
        if (g.steps.len == 0 or g.steps.len > max_steps) continue;
        list.append(a, g) catch {};
    }
    std.mem.sort(Guide, list.items, {}, struct {
        fn lt(_: void, x: Guide, y: Guide) bool {
            return x.order < y.order;
        }
    }.lt);
    s.guides = list.items;
}

pub fn deinit(v: *View) void {
    const s = st(v);
    if (s.arena) |*a| a.deinit();
    s.arena = null;
    s.buf.deinit(v.gpa);
    s.refs.deinit(v.gpa);
    if (s.prefs_path) |pp| v.gpa.free(pp);
    s.prefs_path = null;
}

pub fn guides(v: *View) []const Guide {
    ensureLoaded(v);
    return v.guide.guides;
}

pub fn indexOf(v: *View, id: []const u8) ?u8 {
    for (guides(v), 0..) |g, k| if (std.mem.eql(u8, g.id, id)) return @intCast(k);
    return null;
}

// ------------------------------------------------------------------ prefs (resume)

pub fn loadPrefs(v: *View, prefs_dir: ?[]const u8) void {
    const s = st(v);
    const d = prefs_dir orelse return;
    ensureLoaded(v);
    s.prefs_path = std.fmt.allocPrint(v.gpa, "{s}/guides.zon", .{d}) catch return;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (av.readFileZ(a, s.prefs_path.?)) |src| {
        if (std.zon.parse.fromSliceAlloc(Prefs, a, src, null, .{ .ignore_unknown_fields = true })) |pf| {
            if (indexOf(v, pf.resume_id) != null) setResume(s, pf.resume_id, @intCast(@min(pf.resume_step, max_steps - 1)));
            for (pf.finished) |id| if (indexOf(v, id)) |k| {
                s.finished_mask |= @as(u64, 1) << @intCast(k);
            };
        } else |_| std.log.warn("ui: {s} did not parse; guides start fresh", .{s.prefs_path.?});
    } else |_| {}
    s.saved_key = prefsKey(s);
}

fn setResume(s: *State, id: []const u8, step: u16) void {
    const n = @min(id.len, s.resume_id.len);
    @memcpy(s.resume_id[0..n], id[0..n]);
    s.resume_len = @intCast(n);
    s.resume_step = step;
}

pub fn resumeId(s: *const State) []const u8 {
    return s.resume_id[0..s.resume_len];
}

fn prefsKey(s: *const State) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(resumeId(s));
    h.update(std.mem.asBytes(&s.resume_step));
    h.update(std.mem.asBytes(&s.finished_mask));
    return h.final();
}

fn savePrefs(v: *View) void {
    const s = st(v);
    const path = s.prefs_path orelse return;
    const key = prefsKey(s);
    if (key == s.saved_key) return;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var fin: std.ArrayList([]const u8) = .empty;
    for (s.guides, 0..) |g, k| if (s.finished_mask & (@as(u64, 1) << @intCast(k)) != 0) fin.append(a, g.id) catch return;
    const pf: Prefs = .{ .resume_id = resumeId(s), .resume_step = s.resume_step, .finished = fin.items };
    var aw: std.Io.Writer.Allocating = .init(a);
    aw.writer.writeAll("// 3DAW guides (D166): the guide to resume and the ones finished. Written by 3DAW.\n") catch return;
    std.zon.stringify.serializeArbitraryDepth(pf, .{}, &aw.writer) catch return;
    av.writePrefsFile(a, path, aw.written()) catch |e| {
        std.log.warn("ui: guide prefs not saved: {t}", .{e});
        return;
    };
    s.saved_key = key;
}

// ------------------------------------------------------------------ running

pub fn current(v: *View) ?*const Guide {
    const s = st(v);
    if (!s.active or s.g >= s.guides.len) return null;
    return &s.guides[s.g];
}

fn curStep(v: *View) ?*const Step {
    const g = current(v) orelse return null;
    const s = st(v);
    if (s.finished or s.step >= g.steps.len) return null;
    return &g.steps[s.step];
}

/// Start guide `k` at `step` (0 = the beginning; resume passes the saved step).
pub fn start(v: *View, k: u8, step: u16) void {
    const s = st(v);
    ensureLoaded(v);
    if (k >= s.guides.len) return;
    s.active = true;
    s.g = k;
    s.finished = false;
    s.outcomes = @splat(.open);
    s.opened_ns = v.anim.now_ns;
    @import("help_ui.zig").close(v);
    goTo(v, @min(step, @as(u16, @intCast(s.guides[k].steps.len - 1))));
    setResume(s, s.guides[k].id, s.step);
    savePrefs(v);
}

fn goTo(v: *View, step: u16) void {
    const s = st(v);
    s.step = step;
    s.hit = false;
    s.esc_used = false;
    s.showing = false;
    s.shown = false;
    s.show_i = 0;
    s.show_phase = 0;
    s.status_len = 0;
    s.base_wait = 2;
    s.target = null;
}

fn say(s: *State, comptime f: []const u8, args: anytype) void {
    const m = std.fmt.bufPrint(&s.status, f, args) catch return;
    s.status_len = @intCast(m.len);
}

/// The current step is done (`how`): on to the next, or the end card.
fn complete(v: *View, how: Outcome) void {
    const s = st(v);
    const g = current(v) orelse return;
    if (s.finished) return;
    s.outcomes[s.step] = how;
    if (s.step + 1 >= g.steps.len) {
        s.finished = true;
        s.showing = false;
        s.finished_mask |= @as(u64, 1) << @intCast(s.g);
        s.resume_len = 0; // nothing left to resume
        s.resume_step = 0;
        savePrefs(v);
        return;
    }
    goTo(v, s.step + 1);
    setResume(s, g.id, s.step);
    savePrefs(v);
}

pub fn back(v: *View) void {
    const s = st(v);
    if (!s.active) return;
    if (s.finished) {
        s.finished = false;
        return goTo(v, s.step);
    }
    if (s.step > 0) goTo(v, s.step - 1);
    s.outcomes[s.step] = .open;
    setResume(s, current(v).?.id, s.step);
    savePrefs(v);
}

pub fn skip(v: *View) void {
    if (curStep(v) == null) return;
    complete(v, .skipped);
}

/// Exit: the card goes, the place is kept (the ? menu offers Resume).
pub fn exit(v: *View) void {
    const s = st(v);
    s.active = false;
    s.showing = false;
    savePrefs(v);
}

pub fn showMe(v: *View) void {
    const s = st(v);
    const step = curStep(v) orelse return;
    if (step.show.len == 0) return say(s, "Nothing to show here: do it, or Skip.", .{});
    s.showing = true;
    s.shown = true;
    s.show_i = 0;
    s.show_phase = 0;
    s.show_wait = 0;
    s.status_len = 0;
}

/// D190: the current step uses Esc itself (a `done` or `show` chord "esc") and that Esc has not
/// been pressed yet. Then the step's Esc comes first; otherwise Esc leaves the guide.
pub fn stepTakesEsc(v: *View) bool {
    const step = curStep(v) orelse return false;
    if (v.guide.hit or v.guide.esc_used) return false;
    for (step.done) |c| if (c == .key) if (parseChord(c.key)) |ch| if (ch.key == .escape) return true;
    for (step.show) |a| if (a == .key) if (parseChord(a.key)) |ch| if (ch.key == .escape) return true;
    return false;
}

/// D190: Esc pressed while the guide runs and nothing else took it: true = it left the guide.
/// A step that uses Esc gets its first Esc (false: the key goes on); the next one leaves.
pub fn escape(v: *View, took_esc: bool) bool {
    if (!v.guide.active) return false;
    if (took_esc) {
        v.guide.esc_used = true;
        return false;
    }
    exit(v);
    return true;
}

pub fn isActive(v: *const View) bool {
    return v.guide.active;
}

// ------------------------------------------------------------------ the UI tree, as data

/// Write the tree (as MCP sees it) and index its nodes. Guide nodes are left out.
fn scan(v: *View, p: *const core.Project) void {
    const s = st(v);
    s.buf.clearRetainingCapacity();
    s.refs.clearRetainingCapacity();
    var aw: std.Io.Writer.Allocating = .fromArrayList(v.gpa, &s.buf);
    const was = s.active;
    s.active = false; // the guide's own nodes are not part of the search
    v.writeTree(&aw.writer, p, .{}) catch {};
    s.active = was;
    s.buf = aw.toArrayList();
    const j = s.buf.items;
    const key = "{\"id\":\"";
    var i: usize = 0;
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(v.gpa);
    while (std.mem.indexOfPos(u8, j, i, key)) |at| {
        // a node starts the list or follows the previous one's closing brace
        if (at > 0 and (j[at - 1] == ',' or j[at - 1] == '[')) starts.append(v.gpa, at) catch return;
        i = at + key.len;
    }
    for (starts.items, 0..) |at, k| {
        const end = if (k + 1 < starts.items.len) starts.items[k + 1] - 1 else j.len;
        const raw = j[at..end];
        const id = strAt(raw, "\"id\":\"") orelse continue;
        s.refs.append(v.gpa, .{
            .id = id,
            .name = strAt(raw, "\"name\":\"") orelse "",
            .rect = boundsOf(raw),
            .visible = std.mem.indexOf(u8, raw, "\"visible\":true") != null,
            .raw = raw,
        }) catch return;
    }
}

fn strAt(raw: []const u8, key: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, raw, key) orelse return null;
    const b = at + key.len;
    var e = b;
    while (e < raw.len and raw[e] != '"') : (e += 1) {
        if (raw[e] == '\\') e += 1;
    }
    return raw[b..@min(e, raw.len)];
}

fn boundsOf(raw: []const u8) Rect {
    const key = "\"bounds\":[";
    const at = std.mem.indexOf(u8, raw, key) orelse return .{};
    const e = std.mem.indexOfScalarPos(u8, raw, at, ']') orelse return .{};
    var it = std.mem.tokenizeScalar(u8, raw[at + key.len .. e], ',');
    var f: [4]f32 = @splat(0);
    for (&f) |*x| x.* = std.fmt.parseFloat(f32, it.next() orelse break) catch 0;
    return .{ .x = f[0], .y = f[1], .w = f[2], .h = f[3] };
}

/// Glob over ids: `*` is any run of characters (dots too). A pattern may end in `|Name`: the
/// node's name must then start with Name (menu items: `ctx_menu.item*|Report a problem`).
/// `{sel}` is the selected track's id.
pub fn match(pattern: []const u8, id: []const u8, name: []const u8) bool {
    var pat = pattern;
    if (std.mem.indexOfScalar(u8, pattern, '|')) |bar| {
        if (!std.mem.startsWith(u8, name, pattern[bar + 1 ..])) return false;
        pat = pattern[0..bar];
    }
    return glob(pat, id);
}

fn glob(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (si < s.len) {
        if (pi < p.len and p[pi] == '*') {
            star = pi;
            pi += 1;
            mark = si;
        } else if (pi < p.len and p[pi] == s[si]) {
            pi += 1;
            si += 1;
        } else if (star) |sp| {
            pi = sp + 1;
            mark += 1;
            si = mark;
        } else return false;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

/// `{sel}` → the selected track's id (else the first track's).
fn expand(v: *const View, pattern: []const u8, buf: []u8) []const u8 {
    const at = std.mem.indexOf(u8, pattern, "{sel}") orelse return pattern;
    var tid: core.Id = 0;
    if (v.sel_track) |t| tid = t else if (v.project) |p| {
        if (p.tracks.items.len > 0) tid = p.tracks.items[0].id;
    }
    return std.fmt.bufPrint(buf, "{s}{d}{s}", .{ pattern[0..at], tid, pattern[at + 5 ..] }) catch pattern;
}

/// The first visible node matching (else the first matching at all, `visible` false).
fn find(v: *View, pattern: []const u8) ?Ref {
    var b: [160]u8 = undefined;
    const pat = expand(v, pattern, &b);
    var any: ?Ref = null;
    for (v.guide.refs.items) |r| if (match(pat, r.id, r.name)) {
        if (r.visible and r.rect.w > 0 and r.rect.h > 0) return r;
        if (any == null) any = r;
    };
    return any;
}

fn count(v: *View, pattern: []const u8) u32 {
    var b: [160]u8 = undefined;
    const pat = expand(v, pattern, &b);
    var n: u32 = 0;
    for (v.guide.refs.items) |r| n += @intFromBool(match(pat, r.id, r.name));
    return n;
}

fn valueHash(r: ?Ref) u64 {
    const x = r orelse return 0;
    const at = std.mem.indexOf(u8, x.raw, ",\"value\":") orelse return 1;
    const end = std.mem.lastIndexOf(u8, x.raw, ",\"actions\":") orelse x.raw.len;
    return std.hash.Wyhash.hash(0, x.raw[at..@max(at, end)]);
}

// ------------------------------------------------------------------ chords

pub const Chord = struct { key: T.Key, mods: T.Mods };

/// "cmd+l", "shift+cmd+r", "alt+space", "delete".
pub fn parseChord(s: []const u8) ?Chord {
    var m: T.Mods = .{};
    var key: ?T.Key = null;
    var it = std.mem.tokenizeScalar(u8, s, '+');
    while (it.next()) |part| {
        var lb: [16]u8 = undefined;
        if (part.len > lb.len) return null;
        const w = std.ascii.lowerString(&lb, part);
        if (std.mem.eql(u8, w, "cmd")) m.cmd = true else if (std.mem.eql(u8, w, "shift")) m.shift = true else if (std.mem.eql(u8, w, "alt") or std.mem.eql(u8, w, "opt")) m.alt = true else if (std.mem.eql(u8, w, "ctrl")) m.ctrl = true else {
            const aliases = .{ .{ "return", T.Key.enter }, .{ "esc", T.Key.escape }, .{ "del", T.Key.delete }, .{ "=", T.Key.equal }, .{ "-", T.Key.minus }, .{ "/", T.Key.slash }, .{ "?", T.Key.slash } };
            inline for (aliases) |a| if (std.mem.eql(u8, w, a[0])) {
                key = a[1];
            };
            if (key == null) {
                if (w.len == 1 and w[0] >= '0' and w[0] <= '9') {
                    var db: [8]u8 = undefined;
                    key = std.meta.stringToEnum(T.Key, std.fmt.bufPrint(&db, "digit{c}", .{w[0]}) catch return null);
                } else key = std.meta.stringToEnum(T.Key, w);
            }
        }
    }
    return .{ .key = key orelse return null, .mods = m };
}

fn modsOf(s: []const u8) T.Mods {
    var m: T.Mods = .{};
    var it = std.mem.tokenizeScalar(u8, s, '+');
    while (it.next()) |w| {
        if (std.ascii.eqlIgnoreCase(w, "cmd")) m.cmd = true;
        if (std.ascii.eqlIgnoreCase(w, "shift")) m.shift = true;
        if (std.ascii.eqlIgnoreCase(w, "alt") or std.ascii.eqlIgnoreCase(w, "opt")) m.alt = true;
        if (std.ascii.eqlIgnoreCase(w, "ctrl")) m.ctrl = true;
    }
    return m;
}

// ------------------------------------------------------------------ input (view.handle)

/// A press anywhere. The card's own buttons take it (true = used); otherwise a click
/// condition of the step is checked against what was on screen, and the press goes on.
pub fn observeDown(v: *View, p: *const core.Project, x: f32, y: f32) bool {
    const s = st(v);
    if (!s.active) return false;
    const g = geo(v);
    if (g.box.contains(x, y)) {
        for (g.btns, 0..) |r, k| if (r.w > 0 and r.contains(x, y)) {
            button(v, @intCast(k));
            return true;
        };
        return true; // the card body: nothing behind it
    }
    const step = curStep(v) orelse return false;
    var wants = false;
    for (step.done) |c| wants = wants or c == .click;
    if (!wants) return false;
    scan(v, p);
    var b: [160]u8 = undefined;
    for (step.done) |c| if (c == .click) {
        const pat = expand(v, c.click, &b);
        for (s.refs.items) |r| if (r.visible and r.rect.contains(x, y) and match(pat, r.id, r.name)) {
            s.hit = true;
        };
    };
    return false;
}

pub fn observeKey(v: *View, key: T.Key, mods: T.Mods) void {
    const step = curStep(v) orelse return;
    for (step.done) |c| if (c == .key) if (parseChord(c.key)) |ch| {
        if (ch.key == key and ch.mods.cmd == mods.cmd and ch.mods.shift == mods.shift and ch.mods.alt == mods.alt and ch.mods.ctrl == mods.ctrl) v.guide.hit = true;
    };
}

pub const Btn = enum(u8) { back, skip, show, exit, close };

pub fn button(v: *View, k: u8) void {
    switch (@as(Btn, @enumFromInt(@min(k, 4)))) {
        .back => back(v),
        .skip => skip(v),
        .show => showMe(v),
        .exit, .close => exit(v),
    }
}

// ------------------------------------------------------------------ per frame (view.emit)

/// Called once a frame while a guide runs, before the card is drawn: index the tree, take the
/// baseline, check the step's conditions, run Show me.
pub fn tick(v: *View, p: *const core.Project) void {
    const s = st(v);
    if (!s.active) return;
    s.frame +%= 1;
    scan(v, p);
    const step = curStep(v) orelse {
        s.target = null;
        return;
    };
    if (step.target.len > 0) {
        if (find(v, step.target)) |r| {
            s.target = r.rect;
            s.target_visible = r.visible and r.rect.w > 0 and r.rect.h > 0;
            // a control's opened options (its child nodes: a chooser's list) count as the
            // target, so the card never lands on them (D168 Export choosers)
            if (s.target_visible and std.mem.indexOfScalar(u8, step.target, '*') == null) {
                var b: [160]u8 = undefined;
                const base = expand(v, step.target, &b);
                for (v.guide.refs.items) |c| if (c.visible and c.rect.w > 0 and c.id.len > base.len + 1 and std.mem.startsWith(u8, c.id, base) and c.id[base.len] == '.') {
                    const t0 = s.target.?;
                    const x0 = @min(t0.x, c.rect.x);
                    const y0 = @min(t0.y, c.rect.y);
                    s.target = .{ .x = x0, .y = y0, .w = @max(t0.x + t0.w, c.rect.x + c.rect.w) - x0, .h = @max(t0.y + t0.h, c.rect.y + c.rect.h) - y0 };
                };
            }
        } else {
            s.target = null;
            s.target_visible = false;
        }
    } else s.target = null;
    if (s.showing) runShow(v, step);
    if (s.base_wait > 0) {
        s.base_wait -= 1;
        if (s.base_wait == 0) for (step.done, 0..) |c, k| if (k < s.base_count.len) switch (c) {
            .grows => |pat| s.base_count[k] = count(v, pat),
            .changes => |pat| s.base_value[k] = valueHash(find(v, pat)),
            else => {},
        };
        s.hit = false; // a press seen before the baseline belongs to the last step
        return;
    }
    // not in the middle of a gesture: a drag that already changed the selection finishes first
    // (Show me's own release, the user's button still down)
    if (s.showing or v.pressed != .none or v.drag != .none) return;
    if (met(v, step)) complete(v, if (s.shown) .shown else .done);
}

fn met(v: *View, step: *const Step) bool {
    const s = st(v);
    for (step.done, 0..) |c, k| {
        const ok = switch (c) {
            .click, .key => s.hit,
            .node => |pat| if (find(v, pat)) |r| r.visible else false,
            .gone => |pat| if (find(v, pat)) |r| !r.visible else true,
            .has => |h| blk: {
                var b: [160]u8 = undefined;
                const pat = expand(v, h.id, &b);
                for (s.refs.items) |r| if (match(pat, r.id, r.name) and std.mem.indexOf(u8, r.raw, h.text) != null) break :blk true;
                break :blk false;
            },
            .grows => |pat| k < s.base_count.len and count(v, pat) > s.base_count[k],
            .changes => |pat| k < s.base_value.len and valueHash(find(v, pat)) != s.base_value[k],
        };
        if (ok) return true;
    }
    return false;
}

fn centre(r: Rect) [2]f32 {
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

/// A point on screen from a spec: `PATTERN` is the centre of the first visible node matching;
/// `PATTERN:left+40` / `:right-8` / `:top+5` / `:bottom-3` moves to an edge (plus an offset);
/// `XSPEC @ YSPEC` takes x from one node and y from another (a spot in a track's lane: the lanes'
/// left edge for x, the track header for y).
pub fn pointOf(v: *View, spec: []const u8) ?[2]f32 {
    if (std.mem.indexOf(u8, spec, " @ ")) |at| {
        const x = pointOf(v, spec[0..at]) orelse return null;
        const y = pointOf(v, spec[at + 3 ..]) orelse return null;
        return .{ x[0], y[1] };
    }
    var pat = spec;
    var anchor: []const u8 = "";
    var off: f32 = 0;
    const bar = std.mem.indexOfScalar(u8, spec, '|') orelse spec.len;
    if (std.mem.lastIndexOfScalar(u8, spec[0..bar], ':')) |c| {
        const tail = spec[c + 1 .. bar];
        const sign = std.mem.indexOfAny(u8, tail, "+-") orelse tail.len;
        anchor = tail[0..sign];
        if (sign < tail.len) off = std.fmt.parseFloat(f32, tail[sign..]) catch 0;
        pat = if (bar < spec.len) std.mem.concat(v.arenas[v.arena_in].allocator(), u8, &.{ spec[0..c], spec[bar..] }) catch spec else spec[0..c];
    }
    const r = find(v, pat) orelse return null;
    if (!r.visible or r.rect.w <= 0) return null;
    var p = centre(r.rect);
    const R = r.rect;
    if (std.mem.eql(u8, anchor, "left")) p[0] = R.x + off else if (std.mem.eql(u8, anchor, "right")) p[0] = R.x + R.w + off else if (std.mem.eql(u8, anchor, "top")) p[1] = R.y + off else if (std.mem.eql(u8, anchor, "bottom")) p[1] = R.y + R.h + off else if (anchor.len > 0) return null;
    return p;
}

/// One step of Show me per frame: each action resolves its target in this frame's tree and
/// sends the same events a user's hand would.
fn runShow(v: *View, step: *const Step) void {
    const s = st(v);
    if (s.show_wait > 0) {
        s.show_wait -= 1;
        return;
    }
    if (s.show_i >= step.show.len) {
        s.showing = false;
        return;
    }
    const a = step.show[s.show_i];
    const pt = pointOf;
    const next = struct {
        fn go(ss: *State, wait: u8) void {
            ss.show_i += 1;
            ss.show_phase = 0;
            ss.show_wait = wait;
        }
    }.go;
    switch (a) {
        .click, .dclick, .rclick => |pat| {
            const c = pt(v, pat) orelse return unreachable_(v, pat);
            v.inject(.{ .pointer_move = .{ .x = c[0], .y = c[1] } }) catch {};
            v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .button = if (a == .rclick) .right else .left } }) catch {};
            v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } }) catch {};
            if (a == .dclick) {
                v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .clicks = 2 } }) catch {};
                v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } }) catch {};
            }
            next(s, 2);
        },
        .key => |k| {
            const ch = parseChord(k) orelse return next(s, 0);
            v.inject(.{ .key = .{ .key = ch.key, .mods = ch.mods } }) catch {};
            next(s, 2);
        },
        .text => |t| {
            v.inject(.{ .text = .{ .text = t } }) catch {};
            next(s, 1);
        },
        .drag => |d| {
            const m = modsOf(d.mods);
            const steps: u8 = 8;
            if (s.show_phase == 0) {
                const from = pt(v, d.from) orelse return unreachable_(v, d.from);
                var to = [2]f32{ from[0] + d.dx, from[1] + d.dy };
                if (d.to.len > 0) {
                    const t2 = pt(v, d.to) orelse return unreachable_(v, d.to);
                    to = .{ t2[0] + d.dx, t2[1] + d.dy };
                }
                s.show_a = from;
                s.show_b = to;
                v.inject(.{ .pointer_move = .{ .x = from[0], .y = from[1], .mods = m } }) catch {};
                v.inject(.{ .pointer_down = .{ .x = from[0], .y = from[1], .mods = m } }) catch {};
                s.show_phase = 1;
            } else if (s.show_phase <= steps) {
                const f = @as(f32, @floatFromInt(s.show_phase)) / @as(f32, @floatFromInt(steps));
                v.inject(.{ .pointer_move = .{ .x = s.show_a[0] + (s.show_b[0] - s.show_a[0]) * f, .y = s.show_a[1] + (s.show_b[1] - s.show_a[1]) * f, .mods = m } }) catch {};
                s.show_phase += 1;
            } else {
                v.inject(.{ .pointer_up = .{ .x = s.show_b[0], .y = s.show_b[1], .mods = m } }) catch {};
                next(s, 2);
            }
        },
    }
}

fn unreachable_(v: *View, pat: []const u8) void {
    const s = st(v);
    s.showing = false;
    say(s, "Can't reach it on screen ({s}): do it by hand, or Skip.", .{pat[0..@min(pat.len, 48)]});
}

// ------------------------------------------------------------------ geometry + drawing

pub const card_w: f32 = 320;
pub const card_h: f32 = 86;

pub const G = struct { box: Rect, head: Rect, say: Rect, status: Rect, btns: [5]Rect };

fn layoutCard(L: anytype, target: ?Rect) Rect {
    const w = card_w;
    const h = card_h;
    var x: f32 = L.w - w - 12;
    var y: f32 = L.h - h - 34;
    if (target) |r| {
        // under the control if there is room, else over it; never on it
        x = std.math.clamp(r.x, 8, @max(8, L.w - w - 8));
        if (r.y + r.h + 10 + h < L.h - 4) {
            y = r.y + r.h + 10;
        } else if (r.y - 10 - h > 4) {
            y = r.y - 10 - h;
        } else {
            // a tall control: beside it
            y = std.math.clamp(r.y, 8, @max(8, L.h - h - 8));
            x = if (r.x + r.w + 10 + w < L.w) r.x + r.w + 10 else @max(8, r.x - 10 - w);
        }
    }
    return .{ .x = x, .y = y, .w = w, .h = h };
}

pub fn geo(v: *View) G {
    const s = st(v);
    const L = v.layout();
    const box = layoutCard(L, if (s.target_visible) s.target else null);
    const x = box.x;
    const y = box.y;
    const by = y + box.h - 26;
    var btns: [5]Rect = @splat(Rect{});
    if (s.finished) {
        btns[@intFromEnum(Btn.back)] = .{ .x = x + 10, .y = by, .w = 54, .h = 20 };
        btns[@intFromEnum(Btn.close)] = .{ .x = x + box.w - 10 - 70, .y = by, .w = 70, .h = 20 };
    } else {
        if (s.step > 0) btns[@intFromEnum(Btn.back)] = .{ .x = x + 10, .y = by, .w = 54, .h = 20 }; // nothing before step 1
        btns[@intFromEnum(Btn.skip)] = .{ .x = x + 68, .y = by, .w = 54, .h = 20 };
        btns[@intFromEnum(Btn.show)] = .{ .x = x + 126, .y = by, .w = 76, .h = 20 };
        btns[@intFromEnum(Btn.exit)] = .{ .x = x + box.w - 10 - 54, .y = by, .w = 54, .h = 20 };
    }
    return .{
        .box = box,
        .head = .{ .x = x + 10, .y = y + 6, .w = box.w - 20, .h = 14 },
        .say = .{ .x = x + 10, .y = y + 22, .w = box.w - 20, .h = 30 },
        .status = .{ .x = x + 10, .y = y + 46, .w = box.w - 20, .h = 14 },
        .btns = btns,
    };
}

/// Up to two lines of `text` that fit `w` (word wrap), the rest cut.
fn wrap2(e: *const draw.Emitter, face: draw.Face, text: []const u8, w: f32) [2][]const u8 {
    var out: [2][]const u8 = .{ text, "" };
    if (e.measure(face, text) <= w) return out;
    var cut: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, ' ')) |sp| {
        if (e.measure(face, text[0..sp]) > w) break;
        cut = sp;
        i = sp + 1;
    }
    if (cut == 0) return out;
    out[0] = text[0..cut];
    out[1] = text[cut + 1 ..];
    return out;
}

fn opacity(v: *const View) f32 {
    const dur_ms = v.tok.motion_fast_ms;
    if (dur_ms <= 0 or v.guide.opened_ns == 0 or v.anim.now_ns == 0 or v.anim.motion() == .off) return 1;
    const dt: f32 = @floatCast(@as(f64, @floatFromInt(v.anim.now_ns -| v.guide.opened_ns)) / 1e6);
    return std.math.clamp(dt / dur_ms, 0, 1);
}

fn fade(c: tk.Rgba, a: f32) tk.Rgba {
    const orig: f32 = @floatFromInt(c >> 24);
    return tk.withAlpha(c, @intFromFloat(@round(orig * a)));
}

fn outline(e: *draw.Emitter, r: Rect, c: tk.Rgba, th: f32, clip: Rect) void {
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = th }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h - th, .w = r.w, .h = th }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = th, .h = r.h }, c, 0, clip);
    e.rect(.{ .x = r.x + r.w - th, .y = r.y, .w = th, .h = r.h }, c, 0, clip);
}

pub fn emit(v: *View, e: *draw.Emitter, p: *const core.Project) void {
    const s = st(v);
    if (!s.active) return;
    tick(v, p);
    const g0 = current(v) orelse return;
    const t = &v.tok;
    const a = opacity(v);
    const full = Rect{ .w = v.w, .h = v.h };
    // the outline round the real control (3 pt out, so the control itself stays readable)
    if (s.target_visible and !s.finished) if (s.target) |r| {
        const o = Rect{ .x = r.x - 3, .y = r.y - 3, .w = r.w + 6, .h = r.h + 6 };
        outline(e, .{ .x = o.x - 1, .y = o.y - 1, .w = o.w + 2, .h = o.h + 2 }, fade(tk.withAlpha(tk.rgba(0, 0, 0, 255), 140), a), 1, full);
        outline(e, o, fade(t.accent, a), 2, full);
    };
    const g = geo(v);
    e.rect(.{ .x = g.box.x + 2, .y = g.box.y + 3, .w = g.box.w, .h = g.box.h }, fade(tk.withAlpha(tk.rgba(0, 0, 0, 255), 110), a), t.radius_md, full);
    e.rect(g.box, fade(t.surface_raised, a), t.radius_md, full);
    e.rect(.{ .x = g.box.x, .y = g.box.y, .w = g.box.w, .h = 2 }, fade(t.accent, a), 0, g.box);
    var hb: [120]u8 = undefined;
    const n = g0.steps.len;
    const head = if (s.finished) std.fmt.bufPrint(&hb, "{s} \u{00b7} done", .{g0.title}) catch g0.title else std.fmt.bufPrint(&hb, "{s} \u{00b7} step {d} of {d}", .{ g0.title, s.step + 1, n }) catch g0.title;
    vw.textFit(e, .micro, head, g.head.x, g.head.y + 10, fade(t.text_secondary, a), g.head.w, g.box);
    const text = if (s.finished) "That's the whole workflow. Back revisits the last step; the ? menu has the other guides." else curStep(v).?.say;
    const lines = wrap2(e, .xs_medium, text, g.say.w);
    for (lines, 0..) |l, k| vw.textFit(e, .xs_medium, l, g.say.x, g.say.y + 11 + @as(f32, @floatFromInt(k)) * 15, fade(t.text_primary, a), g.say.w, g.box);
    var sb: [140]u8 = undefined;
    const status = if (s.status_len > 0) s.status[0..s.status_len] else if (!s.finished and curStep(v).?.target.len > 0 and !s.target_visible) "The control is not on screen yet: Show me, or Skip." else if (s.showing) (std.fmt.bufPrint(&sb, "Showing\u{2026}", .{}) catch "") else "";
    if (status.len > 0) vw.textFit(e, .micro, status, g.status.x, g.status.y + 10, fade(t.text_dim, a), g.status.w, g.box);
    const labels = [_][]const u8{ "Back", "Skip", "Show me", "Exit", "Close" };
    for (g.btns, 0..) |r, k| if (r.w > 0) {
        const on = k == @intFromEnum(Btn.show) or k == @intFromEnum(Btn.close);
        const off = (k == @intFromEnum(Btn.back) and s.step == 0 and !s.finished) or (k == @intFromEnum(Btn.show) and curStep(v) != null and curStep(v).?.show.len == 0);
        v.button(e, r, labels[k], on and !off, t.accent, g.box);
    };
    v.node(.guide_card, g.box, full);
    for (g.btns, 0..) |r, k| if (r.w > 0) v.node(.{ .guide_btn = @intCast(k) }, r, g.box);
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    const s = &v.guide;
    if (!s.active) return;
    const g0 = current(v) orelse return;
    const g = geo(v);
    const put = View.put;
    var vb: [4096]u8 = undefined;
    var vw_: std.Io.Writer = .fixed(&vb);
    try vw_.writeAll("{\"guide\":");
    try View.jsonStrPub(&vw_, g0.id);
    try vw_.print(",\"step\":{d},\"of\":{d},\"finished\":{},\"showing\":{},\"target\":", .{ s.step, g0.steps.len, s.finished, s.showing });
    try View.jsonStrPub(&vw_, if (curStep(v)) |st_| st_.target else "");
    try vw_.print(",\"target_visible\":{},\"status\":", .{s.target_visible});
    try View.jsonStrPub(&vw_, s.status[0..s.status_len]);
    try vw_.writeAll(",\"outcomes\":[");
    for (s.outcomes[0..g0.steps.len], 0..) |o, k| try vw_.print("{s}\"{s}\"", .{ if (k == 0) "" else ",", @tagName(o) });
    try vw_.writeAll("],\"show\":[");
    if (curStep(v)) |stp| for (stp.show, 0..) |act, k| {
        if (k > 0) try vw_.writeAll(",");
        switch (act) {
            .drag => |d| {
                try vw_.writeAll("{\"drag\":{\"from\":");
                try View.jsonStrPub(&vw_, d.from);
                try vw_.writeAll(",\"to\":");
                try View.jsonStrPub(&vw_, d.to);
                try vw_.print(",\"dx\":{d},\"dy\":{d},\"mods\":", .{ d.dx, d.dy });
                try View.jsonStrPub(&vw_, d.mods);
                try vw_.writeAll("}}");
            },
            inline else => |x, tag| {
                try vw_.print("{{\"{s}\":", .{@tagName(tag)});
                try View.jsonStrPub(&vw_, x);
                try vw_.writeAll("}");
            },
        }
    };
    try vw_.writeAll("]}");
    try put(w, first, filter, .{ .id = "guide", .parent = "app", .role = "group", .name = g0.title, .rect = g.box, .visible = true, .value = vw_.buffered() });
    const text = if (s.finished) "Done" else curStep(v).?.say;
    try put(w, first, filter, .{ .id = "guide.say", .parent = "guide", .role = "text", .name = text, .rect = g.say, .visible = true });
    if (s.target) |r| try put(w, first, filter, .{ .id = "guide.target", .parent = "guide", .role = "region", .name = "Outlined control", .rect = r, .visible = s.target_visible and !s.finished });
    const names = [_][]const u8{ "Back", "Skip", "Show me", "Exit", "Close" };
    const ids = [_][]const u8{ "guide.back", "guide.skip", "guide.show", "guide.exit", "guide.close" };
    for (g.btns, 0..) |r, k| if (r.w > 0) try put(w, first, filter, .{ .id = ids[k], .parent = "guide", .role = "button", .name = names[k], .rect = r, .visible = true, .actions = "[\"click\"]" });
}

pub fn treeId(t: vw.Target, buf: []u8) []const u8 {
    _ = buf;
    return switch (t) {
        .guide_btn => |k| switch (@as(Btn, @enumFromInt(@min(k, 4)))) {
            .back => "guide.back",
            .skip => "guide.skip",
            .show => "guide.show",
            .exit => "guide.exit",
            .close => "guide.close",
        },
        .guide_card => "guide",
        .help_button => "transport.help",
        else => "",
    };
}

// ------------------------------------------------------------------ the ? menu (ctx_menu .help)

/// Items of the top bar's ? menu: Report a problem…, Resume, every guide, Keyboard shortcuts.
pub fn buildMenu(v: *View, s: *@import("ctx_menu.zig").State) void {
    const cm = @import("ctx_menu.zig");
    const gs = &v.guide;
    ensureLoaded(v);
    _ = cm.add(s, cm.nil, report_label, .{ .help = act_report }, null);
    if (gs.resume_len > 0 and !gs.active) if (indexOf(v, resumeId(gs))) |k| {
        var b: [64]u8 = undefined;
        const g = gs.guides[k];
        const lab = std.fmt.bufPrint(&b, "Resume: {s} ({d}/{d})", .{ g.menu, gs.resume_step + 1, g.steps.len }) catch "Resume guide";
        _ = cm.add(s, cm.nil, lab, .{ .help = act_resume }, null);
    };
    for (gs.guides, 0..) |g, k| {
        var b: [64]u8 = undefined;
        const lab = std.fmt.bufPrint(&b, "Guide: {s}", .{if (g.menu.len > 0) g.menu else g.title}) catch g.title;
        const done = gs.finished_mask & (@as(u64, 1) << @intCast(k)) != 0;
        _ = cm.add(s, cm.nil, lab, .{ .help = act_guide0 + @as(u8, @intCast(k)) }, if (done) true else null);
    }
    _ = cm.add(s, cm.nil, "Keyboard shortcuts  \u{2318}?", .{ .help = act_keys }, null);
}

pub const report_label = "Report a problem\u{2026}";
pub const act_report: u8 = 0;
pub const act_keys: u8 = 1;
pub const act_resume: u8 = 2;
pub const act_guide0: u8 = 10;

pub fn menuAct(v: *View, k: u8) void {
    const gs = &v.guide;
    switch (k) {
        act_report => {
            // the panel last clicked (the focused area) is "this panel"; the strip opens cleanly below the top bar
            const L = v.layout();
            const r = helpRect(L);
            const area = av.tree(v).focus;
            const y = @max(r.y + r.h + 4, L.top.y + L.top.h + 4);
            @import("ctx_menu.zig").reportAt(v, area, .area, null, r.x + r.w - @import("devtools/report.zig").w_strip, y);
        },
        act_keys => @import("help_ui.zig").open(v),
        act_resume => if (indexOf(v, resumeId(gs))) |g| start(v, g, gs.resume_step),
        else => if (k >= act_guide0) start(v, k - act_guide0, 0),
    }
}

// ------------------------------------------------------------------ the ? button (top bar)

/// D166: the ? button, right of the workspace menu: the last of the top bar's right-hand
/// controls (the master meter fills the corner itself).
pub fn helpRect(L: vw.Layout) Rect {
    const l = @import("presence_ui.zig").layoutsRect(L);
    return .{ .x = l.x + l.w + 4, .y = l.y, .w = 30, .h = 24 };
}

pub fn emitButton(v: *View, e: *draw.Emitter, L: vw.Layout) void {
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    const r = helpRect(L);
    const open = v.ctx.open and v.ctx.panel == .help;
    const on = open or v.guide.active;
    v.button(e, r, "", on, t.accent, full);
    // Crisp, optically centered 14 × 14 pt circle-"?" icon (5 pt top/bottom inset inside 30 × 24 button)
    const c: tk.Rgba = if (on) vw.inkOn(t, t.accent) else (if (t.control_text != 0) t.control_text else t.text_secondary);
    questionMark(e, r.x + r.w / 2, r.y + r.h / 2, c, full);
    v.node(.help_button, r, full);
}

/// Crisp, optically centered 14 × 14 pt circle-"?" icon round (cx, cy), matching the weight and
/// ≥ 5 pt inset of the Gear, 2×2 Grid, and Collab icons.
pub fn questionMark(e: *draw.Emitter, cx: f32, cy: f32, c: tk.Rgba, clip: Rect) void {
    // Clean 14 × 14 pt outer ring (1.3 pt anti-aliased SDF stroke)
    prim.shape(e, .{ .x = cx - 7, .y = cy - 7, .w = 14, .h = 14 }, c, .{ .corner = @splat(.round), .size = @splat(7), .stroke = 1.3 }, clip);
    // Optically centered "?" inside the 11.4 pt inner diameter (1.55 pt top/bottom breathing room)
    prim.arc(e, cx, cy - 1.7, 2.45, -0.52 * std.math.pi, 0.68 * std.math.pi, c, .{ .thickness = 1.3, .round_caps = true }, clip);
    e.segment(cx + 1.52, cy - 0.74, cx, cy + 0.25, 1.3, c, clip);
    e.segment(cx, cy + 0.25, cx, cy + 1.15, 1.3, c, clip);
    e.rect(.{ .x = cx - 0.8, .y = cy + 2.55, .w = 1.6, .h = 1.6 }, c, 0.8, clip);
}

pub fn pressButton(v: *View) void {
    const cm = @import("ctx_menu.zig");
    if (v.ctx.open and v.ctx.panel == .help) return cm.close(v);
    const r = helpRect(v.layout());
    // right-aligned under the button (the menu would run off the window otherwise)
    cm.open(v, .help, @import("area_tree.zig").nil, @max(4, r.x + r.w - cm.list_w), r.y + r.h + 2);
}
