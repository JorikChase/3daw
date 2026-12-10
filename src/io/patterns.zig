//! D94: the genre pattern library — drum (and bass/chord rhythm) patterns as ZON files.
//! Format: docs/patterns.md. Shipped files: design/patterns/*.zon (embedded via `pattern_lib`).
//!
//! A file is one genre with several patterns; a pattern is a step grid of drum lanes, each lane
//! a *role* (kick, snare, hat, …) mapped to a Drum Rack pad by its name (or to the General MIDI
//! key), plus optional bass / chord rhythms. Steps are a string, one character per step:
//!   `.` rest   `x` hit (velocity 100)   `X` accent (127)   `o` soft (72)   `g` ghost (40)
//!   `?` hit with the lane's `chance` (velocity 100)   `-` tie: the previous hit lasts one more step
//!   `|` and spaces are separators for the eye and do not count as steps.
//! Microtiming: `swing` (0..1, 1 = triplet feel) delays every second step of an even grid; a
//! lane's `nudge` and per-step `micro` shift hits by fractions of a step.
const std = @import("std");
const core = @import("core");
const P = core.project;
const Tick = core.Tick;
const tpq = core.time.ticks_per_quarter;

pub const format_name = "3daw-patterns";
pub const format_version: u32 = 1;

pub const Role = enum {
    kick,
    snare,
    clap,
    rim,
    hat,
    open_hat,
    pedal_hat,
    tom_low,
    tom_mid,
    tom_high,
    ride,
    ride_bell,
    crash,
    perc,
    shaker,
    cowbell,
    conga,

    /// General MIDI drum key (channel 10 map).
    pub fn gmKey(r: Role) u8 {
        return switch (r) {
            .kick => 36,
            .rim => 37,
            .snare => 38,
            .clap => 39,
            .tom_low => 41,
            .hat => 42,
            .pedal_hat => 44,
            .tom_mid => 45,
            .open_hat => 46,
            .tom_high => 48,
            .crash => 49,
            .ride => 51,
            .ride_bell => 53,
            .cowbell => 56,
            .conga => 63,
            .shaker => 70,
            .perc => 75, // claves
        };
    }

    /// Pad-name fragments that mean this role (lower case; checked in `roles_by_specificity`
    /// order; fragments of ≤ 3 letters must be whole words).
    fn aliases(r: Role) []const []const u8 {
        return switch (r) {
            .kick => &.{ "kick", "bd", "bass drum", "808" },
            .snare => &.{ "snare", "sd", "snr" },
            .clap => &.{ "clap", "cp" },
            .rim => &.{ "rim", "stick", "rs" },
            .hat => &.{ "closed", "hat", "hh", "ch" },
            .open_hat => &.{ "open", "oh" },
            .pedal_hat => &.{ "pedal", "foot" },
            .tom_low => &.{ "low tom", "lo tom", "floor", "tom" },
            .tom_mid => &.{ "mid tom", "tom 2" },
            .tom_high => &.{ "high tom", "hi tom", "tom 3" },
            .ride => &.{"ride"},
            .ride_bell => &.{ "ride bell", "bell" },
            .crash => &.{ "crash", "cymbal", "splash" },
            .perc => &.{ "perc", "clave", "wood", "block", "fx" },
            .shaker => &.{ "shak", "maraca", "tamb", "cabasa" },
            .cowbell => &.{"cowbell"},
            .conga => &.{ "conga", "bongo", "timbale" },
        };
    }
};

/// Most specific names first ("open hat" before "hat", "ride bell" before "ride", "cowbell"
/// before "bell", the named toms before the bare "tom").
const roles_by_specificity = [_]Role{ .cowbell, .ride_bell, .open_hat, .pedal_hat, .tom_high, .tom_mid, .tom_low, .kick, .snare, .clap, .rim, .hat, .ride, .crash, .shaker, .conga, .perc };

pub const Variation = enum { a, b, fill };

pub const Lane = struct {
    role: Role,
    steps: []const u8,
    /// Play this MIDI key instead of the role's pad / GM key.
    key: ?u8 = null,
    /// Whole-lane shift in steps (−0.5..0.5): a lazy snare is ~0.08.
    nudge: f32 = 0,
    /// Per-step shift in steps, cycled over the steps (empty = none).
    micro: []const f32 = &.{},
    /// Play chance of `?` steps (0..1).
    chance: f32 = 0.5,
};

/// A pitched rhythm: each hit plays the next entry of `notes` (semitones above `root`; several
/// = a chord), cycling.
pub const Tonal = struct {
    steps: []const u8,
    notes: []const []const i8 = &.{&.{0}},
    root: u8 = 36,
};

pub const Pattern = struct {
    name: []const u8,
    /// Patterns of one groove (A, B, fill) share a group name.
    group: []const u8 = "",
    variation: Variation = .a,
    /// Suggested tempo range (BPM); previews play at the song's tempo.
    tempo: [2]f32 = .{ 80, 140 },
    /// Time signature (numerator, denominator).
    meter: [2]u8 = .{ 4, 4 },
    /// Grid steps per quarter note: 4 = 16ths, 3 = eighth-note triplets, 8 = 32nds.
    steps_per_beat: u8 = 4,
    /// Number of steps (every lane has exactly this many).
    length: u16 = 16,
    /// 0 = straight … 1 = full triplet swing of every second step (even grids only).
    swing: f32 = 0,
    tags: []const []const u8 = &.{},
    lanes: []const Lane = &.{},
    bass: ?Tonal = null,
    chords: ?Tonal = null,

    pub fn stepTicks(pt: *const Pattern) Tick {
        return @divTrunc(tpq, @as(Tick, @max(pt.steps_per_beat, 1)));
    }

    pub fn ticks(pt: *const Pattern) Tick {
        return pt.stepTicks() * @as(Tick, pt.length);
    }

    /// Length in bars of its meter (fractional for odd lengths).
    pub fn bars(pt: *const Pattern) f64 {
        const bar_q = @as(f64, @floatFromInt(pt.meter[0])) * 4 / @as(f64, @floatFromInt(@max(pt.meter[1], 1)));
        return @as(f64, @floatFromInt(pt.ticks())) / @as(f64, @floatFromInt(tpq)) / bar_q;
    }
};

pub const File = struct {
    format: []const u8 = format_name,
    version: u32 = format_version,
    genre: []const u8,
    about: []const u8 = "",
    patterns: []const Pattern,
};

pub const Error = error{ BadPatternFile, UnsupportedVersion, BadSteps, BadPattern } || std.mem.Allocator.Error;

/// Parse + validate a pattern file (strings live in `arena`).
pub fn parse(arena: std.mem.Allocator, src: [:0]const u8, diag: ?*std.zon.parse.Diagnostics) Error!File {
    const f = std.zon.parse.fromSliceAlloc(File, arena, src, diag, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadPatternFile,
    };
    if (!std.mem.eql(u8, f.format, format_name)) return error.BadPatternFile;
    if (f.version > format_version) return error.UnsupportedVersion;
    for (f.patterns) |*pt| try validate(pt);
    return f;
}

/// Steps of a step string without separators.
pub fn stepCount(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| n += @intFromBool(c != '|' and c != ' ');
    return n;
}

fn validSteps(s: []const u8, len: u16) bool {
    if (stepCount(s) != len) return false;
    for (s) |c| if (std.mem.indexOfScalar(u8, ".xXog?-| ", c) == null) return false;
    return true;
}

pub fn validate(pt: *const Pattern) Error!void {
    if (pt.name.len == 0 or pt.length == 0 or pt.length > 1024) return error.BadPattern;
    if (pt.steps_per_beat == 0 or pt.steps_per_beat > 16 or @mod(tpq, @as(Tick, pt.steps_per_beat)) != 0) return error.BadPattern;
    if (pt.meter[0] == 0 or pt.meter[0] > 32 or pt.meter[1] == 0 or pt.meter[1] > 32 or !std.math.isPowerOfTwo(pt.meter[1])) return error.BadPattern;
    if (!(pt.swing >= 0 and pt.swing <= 1)) return error.BadPattern;
    if (!(pt.tempo[0] > 0 and pt.tempo[1] >= pt.tempo[0] and pt.tempo[1] <= 999)) return error.BadPattern;
    if (pt.lanes.len == 0 and pt.bass == null and pt.chords == null) return error.BadPattern;
    for (pt.lanes) |l| {
        if (!validSteps(l.steps, pt.length)) return error.BadSteps;
        if (!(@abs(l.nudge) <= 0.5 and l.chance >= 0 and l.chance <= 1)) return error.BadPattern;
        for (l.micro) |m| if (!(@abs(m) <= 0.5)) return error.BadPattern;
        if (l.key) |k| if (k > 127) return error.BadPattern;
    }
    for ([_]?Tonal{ pt.bass, pt.chords }) |ot| if (ot) |tn| {
        if (!validSteps(tn.steps, pt.length) or tn.notes.len == 0 or tn.root > 127) return error.BadSteps;
        for (tn.notes) |ch| {
            if (ch.len == 0 or ch.len > 8) return error.BadPattern;
            for (ch) |st| if (@as(i32, tn.root) + st < 0 or @as(i32, tn.root) + st > 127) return error.BadPattern;
        }
    };
}

// ---------------------------------------------------------------- rendering

pub const Hit = struct {
    /// Core ticks from the pattern start (≥ 0).
    tick: Tick,
    length: Tick,
    key: u8,
    velocity: f32,
    /// Drum role (null = bass / chord note).
    role: ?Role = null,
};

/// Role → MIDI key for a pattern target.
pub const KeyMap = std.EnumArray(Role, u8);

pub fn gmMap() KeyMap {
    var m = KeyMap.initUndefined();
    for (std.enums.values(Role)) |r| m.set(r, r.gmKey());
    return m;
}

/// Role of a pad name (case-insensitive), if it names one.
pub fn roleOfName(name: []const u8) ?Role {
    var lb: [64]u8 = undefined;
    const n = @min(name.len, lb.len);
    const l = std.ascii.lowerString(lb[0..n], name[0..n]);
    for (roles_by_specificity) |r| for (r.aliases()) |a| {
        if (a.len <= 3) { // short tags (bd, oh, 808) must be whole words
            var it = std.mem.tokenizeAny(u8, l, " _-.:/");
            while (it.next()) |w| if (std.mem.eql(u8, std.mem.trimEnd(u8, w, "0123456789"), a) or std.mem.eql(u8, w, a)) return r;
        } else if (std.mem.indexOf(u8, l, a) != null) return r;
    };
    return null;
}

/// Drum Rack mapping (D94): each role plays the pad whose name names it; else the unnamed pad
/// sitting on the role's GM key; else a free unnamed pad, in role order; else the GM key.
pub fn padMap(pads: []const P.Pad) KeyMap {
    var m = gmMap();
    if (pads.len == 0) return m;
    var taken: [128]bool = @splat(false);
    var have: std.EnumArray(Role, bool) = .initFill(false);
    for (pads) |pd| if (pd.name.len > 0) if (roleOfName(pd.name.slice())) |r| if (!have.get(r)) {
        m.set(r, pd.note);
        have.set(r, true);
        taken[pd.note & 0x7f] = true;
    };
    const free = struct {
        fn f(pd: P.Pad) bool {
            return pd.name.len == 0 or roleOfName(pd.name.slice()) == null;
        }
    }.f;
    for (std.enums.values(Role)) |r| if (!have.get(r)) {
        for (pads) |pd| if (pd.note == r.gmKey() and !taken[pd.note & 0x7f] and free(pd)) {
            m.set(r, pd.note);
            have.set(r, true);
            taken[pd.note & 0x7f] = true;
            break;
        };
    };
    for (std.enums.values(Role)) |r| if (!have.get(r)) {
        for (pads) |pd| if (!taken[pd.note & 0x7f] and free(pd)) {
            m.set(r, pd.note);
            taken[pd.note & 0x7f] = true;
            break;
        };
    };
    return m;
}

pub const RenderOpts = struct {
    keys: KeyMap = gmMap(),
    /// Seed for `?` steps (same seed = same result).
    seed: u64 = 0x3da94,
    drums: bool = true,
    bass: bool = true,
    chords: bool = true,
};

fn velOf(c: u8) ?f32 {
    return switch (c) {
        'X' => 1,
        'x', '?' => 100.0 / 127.0,
        'o' => 72.0 / 127.0,
        'g' => 40.0 / 127.0,
        else => null,
    };
}

/// Shift of step `i` in steps: swing + nudge + micro.
fn shift(pt: *const Pattern, i: usize, nudge: f32, micro: []const f32) f64 {
    var s: f64 = nudge;
    if (micro.len > 0) s += micro[i % micro.len];
    if (pt.steps_per_beat % 2 == 0 and i % 2 == 1) s += pt.swing / 3.0;
    return s;
}

/// Steps without separators.
fn clean(steps: []const u8, buf: *[1024]u8) []u8 {
    var n: usize = 0;
    for (steps) |c| {
        if (c == '|' or c == ' ') continue;
        if (n == buf.len) break;
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

fn hitAt(pt: *const Pattern, i: usize, nudge: f32, micro: []const f32) Tick {
    const st = pt.stepTicks();
    return @max(0, @as(Tick, @intFromFloat(@round((@as(f64, @floatFromInt(i)) + shift(pt, i, nudge, micro)) * @as(f64, @floatFromInt(st))))));
}

/// Ties after step `i`: how many steps the hit at `i` lasts.
fn span(s: []const u8, i: usize) usize {
    var q = i + 1;
    while (q < s.len and s[q] == '-') q += 1;
    return q - i;
}

/// The notes of `pt` (sorted by tick, then key); caller frees.
pub fn render(gpa: std.mem.Allocator, pt: *const Pattern, o: RenderOpts) ![]Hit {
    var out: std.ArrayList(Hit) = .empty;
    errdefer out.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(o.seed ^ std.hash.Wyhash.hash(0, pt.name));
    const rng = prng.random();
    const st = pt.stepTicks();
    var buf: [1024]u8 = undefined;
    if (o.drums) for (pt.lanes) |l| {
        const k = l.key orelse o.keys.get(l.role);
        const s = clean(l.steps, &buf);
        for (s, 0..) |c, i| {
            const vel = velOf(c) orelse continue;
            if (c == '?' and !(rng.float(f32) < l.chance)) continue;
            try out.append(gpa, .{ .tick = hitAt(pt, i, l.nudge, l.micro), .length = st * @as(Tick, @intCast(span(s, i))), .key = k, .velocity = vel, .role = l.role });
        }
    };
    for ([_]struct { ?Tonal, bool }{ .{ pt.bass, o.bass }, .{ pt.chords, o.chords } }) |x| if (x[1]) if (x[0]) |tn| {
        const s = clean(tn.steps, &buf);
        var hits: usize = 0;
        for (s, 0..) |c, i| {
            const vel = velOf(c) orelse continue;
            if (c == '?' and !(rng.float(f32) < 0.5)) continue;
            const ch = tn.notes[hits % tn.notes.len];
            hits += 1;
            for (ch) |semi| try out.append(gpa, .{ .tick = hitAt(pt, i, 0, &.{}), .length = st * @as(Tick, @intCast(span(s, i))), .key = @intCast(@as(i32, tn.root) + semi), .velocity = vel });
        }
    };
    std.mem.sort(Hit, out.items, {}, struct {
        fn lt(_: void, a: Hit, b: Hit) bool {
            return if (a.tick != b.tick) a.tick < b.tick else a.key < b.key;
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

/// As a batch-note payload for `add_notes`, `at` ticks into the clip content.
pub fn toNewNotes(gpa: std.mem.Allocator, hits: []const Hit, at: Tick) ![]P.NewNote {
    const out = try gpa.alloc(P.NewNote, hits.len);
    for (hits, out) |h, *n| n.* = .{ .tick = h.tick + at, .length = h.length, .key = h.key, .velocity = std.math.clamp(h.velocity, 1.0 / 127.0, 1) };
    return out;
}

// ---------------------------------------------------------------- export (notes → pattern)

pub const ExportNote = struct { tick: Tick, length: Tick, key: u8, velocity: f32 };

fn charOf(v: f32) u8 {
    if (v >= 0.89) return 'X';
    if (v >= 0.68) return 'x';
    if (v >= 0.44) return 'o';
    return 'g';
}

/// Notes (ticks from the clip start) → one pattern of drum lanes on a grid of `spb` steps per
/// quarter. Keys become roles through `keys` (a pad map), else GM, else a `perc` lane with an
/// explicit key. Off-grid hits keep their offset as per-step `micro`; long notes become ties.
pub fn fromNotes(arena: std.mem.Allocator, notes: []const ExportNote, length: Tick, name: []const u8, keys: KeyMap, spb: u8, meter: [2]u8) !Pattern {
    const st = @divTrunc(tpq, @as(Tick, @max(spb, 1)));
    const n_steps: usize = @intCast(@max(1, @divFloor(length + st - 1, st)));
    if (n_steps > 1024) return error.BadPattern;
    var lane_keys: std.ArrayList(u8) = .empty;
    for (notes) |n| if (std.mem.indexOfScalar(u8, lane_keys.items, n.key) == null) try lane_keys.append(arena, n.key);
    std.mem.sort(u8, lane_keys.items, {}, std.sort.asc(u8));
    var lanes: std.ArrayList(Lane) = .empty;
    for (lane_keys.items) |k| {
        const steps = try arena.alloc(u8, n_steps);
        @memset(steps, '.');
        const micro = try arena.alloc(f32, n_steps);
        @memset(micro, 0);
        var any_micro = false;
        for (notes) |n| if (n.key == k and n.tick >= 0) {
            const fi = @as(f64, @floatFromInt(n.tick)) / @as(f64, @floatFromInt(st));
            const i: usize = @intFromFloat(@round(fi));
            if (i >= n_steps) continue;
            steps[i] = charOf(n.velocity);
            const d: f32 = @floatCast(fi - @round(fi));
            if (@abs(d) > 0.01) {
                micro[i] = d;
                any_micro = true;
            }
        };
        // ties for notes longer than a step, where the following steps are free
        for (notes) |n| if (n.key == k and n.tick >= 0) {
            const i: usize = @intFromFloat(@round(@as(f64, @floatFromInt(n.tick)) / @as(f64, @floatFromInt(st))));
            const len: usize = @intCast(@max(1, @divFloor(n.length + @divTrunc(st, 2), st)));
            var q = i + 1;
            while (q < @min(n_steps, i + len) and steps[q] == '.') : (q += 1) steps[q] = '-';
        };
        var role: Role = .perc;
        var explicit: ?u8 = k;
        for (std.enums.values(Role)) |r| if (keys.get(r) == k) {
            role = r;
            explicit = null;
            break;
        };
        if (explicit != null) for (std.enums.values(Role)) |r| if (r.gmKey() == k) {
            role = r;
            break;
        };
        try lanes.append(arena, .{ .role = role, .key = explicit, .steps = steps, .micro = if (any_micro) micro else &.{} });
    }
    return .{ .name = try arena.dupe(u8, name), .steps_per_beat = spb, .length = @intCast(n_steps), .meter = meter, .lanes = lanes.items };
}

/// ZON text of `f` (caller frees).
pub fn write(gpa: std.mem.Allocator, f: *const File) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try aw.writer.writeAll("// 3DAW pattern file (docs/patterns.md)\n");
    // `.format` / `.version` always written (they have defaults, which ZON would leave out):
    // the file says what it is.
    const Out = struct { format: []const u8, version: u32, genre: []const u8, about: []const u8 = "", patterns: []const Pattern };
    const o: Out = .{ .format = f.format, .version = f.version, .genre = f.genre, .about = f.about, .patterns = f.patterns };
    try std.zon.stringify.serialize(o, .{ .emit_default_optional_fields = false }, &aw.writer);
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------- the shipped library

pub const lib = @import("pattern_lib");

pub const Library = struct {
    arena: std.heap.ArenaAllocator,
    files: []File,

    pub fn deinit(l: *Library) void {
        l.arena.deinit();
    }

    pub fn count(l: *const Library) usize {
        var n: usize = 0;
        for (l.files) |f| n += f.patterns.len;
        return n;
    }

    pub const Entry = struct { genre: []const u8, pattern: *const Pattern };

    /// Pattern by flat index (file order, then pattern order).
    pub fn at(l: *const Library, i: usize) ?Entry {
        var k = i;
        for (l.files) |f| {
            if (k < f.patterns.len) return .{ .genre = f.genre, .pattern = &f.patterns[k] };
            k -= f.patterns.len;
        }
        return null;
    }

    /// Flat index of the pattern named `query` ("name" or "genre/name", case-insensitive).
    pub fn find(l: *const Library, query: []const u8) ?usize {
        var i: usize = 0;
        for (l.files) |f| for (f.patterns) |pt| {
            defer i += 1;
            if (std.ascii.eqlIgnoreCase(pt.name, query)) return i;
            if (std.mem.indexOfScalar(u8, query, '/')) |s| {
                if (std.ascii.eqlIgnoreCase(query[0..s], f.genre) and std.ascii.eqlIgnoreCase(query[s + 1 ..], pt.name)) return i;
            }
        };
        return null;
    }

    /// Adds a parsed file (user import); its memory must live in `l.arena`.
    pub fn add(l: *Library, f: File) !void {
        const a = l.arena.allocator();
        const nf = try a.alloc(File, l.files.len + 1);
        @memcpy(nf[0..l.files.len], l.files);
        nf[l.files.len] = f;
        l.files = nf;
    }
};

/// Parse every shipped file.
pub fn loadLibrary(gpa: std.mem.Allocator) !Library {
    var l: Library = .{ .arena = .init(gpa), .files = &.{} };
    errdefer l.arena.deinit();
    const a = l.arena.allocator();
    const files = try a.alloc(File, lib.files.len);
    for (lib.files, files) |src, *f| f.* = parse(a, src.src, null) catch |e| {
        std.log.err("pattern file {s}: {t}", .{ src.name, e });
        return e;
    };
    l.files = files;
    return l;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const demo =
    \\.{
    \\    .format = "3daw-patterns",
    \\    .version = 1,
    \\    .genre = "Test",
    \\    .patterns = .{
    \\        .{
    \\            .name = "Beat",
    \\            .swing = 0.5,
    \\            .lanes = .{
    \\                .{ .role = .kick, .steps = "X...|x...|x...|x..." },
    \\                .{ .role = .snare, .steps = "....|x...|....|x--.", .nudge = 0.1 },
    \\                .{ .role = .hat, .steps = "?.?.?.?.?.?.?.?.", .chance = 1 },
    \\                .{ .role = .perc, .steps = "g...............", .key = 80, .micro = .{0.25} },
    \\            },
    \\            .bass = .{ .steps = "x-..x...x...x...", .notes = .{ .{0}, .{7} }, .root = 36 },
    \\            .chords = .{ .steps = "x---............", .notes = .{.{ 0, 3, 7 }}, .root = 60 },
    \\        },
    \\    },
    \\}
;

test "parse + render: velocities, ties, swing, nudge, micro, chance, bass and chords" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try parse(arena.allocator(), demo, null);
    const pt = &f.patterns[0];
    const hits = try render(testing.allocator, pt, .{});
    defer testing.allocator.free(hits);
    const s = pt.stepTicks();
    const nudge: Tick = @intFromFloat(@round(0.1 * @as(f64, @floatFromInt(s))));
    var kicks: usize = 0;
    var hats: usize = 0;
    var snares: usize = 0;
    for (hits) |h| {
        if (h.role == .kick) {
            kicks += 1;
            if (h.tick == 0) try testing.expectEqual(@as(f32, 1), h.velocity);
        }
        if (h.role == .hat) {
            hats += 1;
            try testing.expect(@mod(h.tick, 2 * s) == 0); // even steps: no swing
        }
        if (h.role == .snare) {
            snares += 1;
            try testing.expectEqual(@as(Tick, 0), @mod(h.tick - nudge, 4 * s));
            if (h.tick > 8 * s) try testing.expectEqual(3 * s, h.length); // x--
        }
        if (h.role == .perc) {
            try testing.expectEqual(@as(u8, 80), h.key);
            try testing.expectEqual(@divTrunc(s, 4), h.tick);
            try testing.expectEqual(@as(f32, 40.0 / 127.0), h.velocity);
        }
    }
    try testing.expectEqual(@as(usize, 4), kicks);
    try testing.expectEqual(@as(usize, 8), hats);
    try testing.expectEqual(@as(usize, 2), snares);
    // bass: C2 for 2 steps, G2, C2, G2; chord: C minor triad 4 steps long
    var bass: [4]u8 = undefined;
    var nb: usize = 0;
    var chord: usize = 0;
    for (hits) |h| if (h.role == null) {
        if (h.key < 60) {
            bass[nb] = h.key;
            if (nb == 0) try testing.expectEqual(2 * s, h.length);
            nb += 1;
        } else {
            chord += 1;
            try testing.expectEqual(4 * s, h.length);
        }
    };
    try testing.expectEqualSlices(u8, &.{ 36, 43, 36, 43 }, bass[0..nb]);
    try testing.expectEqual(@as(usize, 3), chord);
    // swing 1: an odd step moves by a third of a step
    const sw: File = .{ .genre = "t", .patterns = &.{.{ .name = "s", .swing = 1, .lanes = &.{.{ .role = .hat, .steps = ".x.............." }} }} };
    const sh = try render(testing.allocator, &sw.patterns[0], .{});
    defer testing.allocator.free(sh);
    try testing.expectEqual(s + @divTrunc(s, 3), sh[0].tick);
    // a `?` with chance 0 never plays; same seed = same result
    const ch: File = .{ .genre = "t", .patterns = &.{.{ .name = "c", .lanes = &.{.{ .role = .hat, .steps = "????????????????", .chance = 0 }} }} };
    const none = try render(testing.allocator, &ch.patterns[0], .{});
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "validation rejects bad steps, lengths and values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.BadSteps, parse(a, ".{ .genre = \"g\", .patterns = .{ .{ .name = \"n\", .lanes = .{ .{ .role = .kick, .steps = \"x...\" } } } } }", null));
    try testing.expectError(error.BadSteps, parse(a, ".{ .genre = \"g\", .patterns = .{ .{ .name = \"n\", .lanes = .{ .{ .role = .kick, .steps = \"x..z............\" } } } } }", null));
    try testing.expectError(error.BadPattern, parse(a, ".{ .genre = \"g\", .patterns = .{ .{ .name = \"n\", .swing = 2, .lanes = .{ .{ .role = .kick, .steps = \"x...............\" } } } } }", null));
    try testing.expectError(error.BadPatternFile, parse(a, ".{ .genre = \"g\", .patterns = .{ .{ .name = \"n\", .lanes = .{ .{ .role = .gong, .steps = \"x\" } } } } }", null));
    try testing.expectError(error.BadPatternFile, parse(a, ".{ .format = \"other\", .genre = \"g\", .patterns = .{} }", null));
    try testing.expectError(error.UnsupportedVersion, parse(a, ".{ .version = 9, .genre = \"g\", .patterns = .{} }", null));
}

test "pad names map roles; GM keys and free pads fill the rest" {
    var pads: [6]P.Pad = undefined;
    const names = [_][]const u8{ "Kick", "Snare", "Clap", "Hat", "Open Hat", "" };
    for (&pads, names, 0..) |*pd, n, i| pd.* = .{ .id = i + 1, .index = @intCast(i), .note = @intCast(60 + i), .name = core.Name.from(n) };
    const m = padMap(&pads);
    try testing.expectEqual(@as(u8, 60), m.get(.kick));
    try testing.expectEqual(@as(u8, 61), m.get(.snare));
    try testing.expectEqual(@as(u8, 62), m.get(.clap));
    try testing.expectEqual(@as(u8, 63), m.get(.hat));
    try testing.expectEqual(@as(u8, 64), m.get(.open_hat));
    try testing.expectEqual(@as(u8, 65), m.get(.rim)); // the first unnamed free pad, in role order
    try testing.expectEqual(Role.gmKey(.ride), m.get(.ride)); // no pad left: GM key
    try testing.expectEqual(Role.open_hat, roleOfName("OH 2").?);
    try testing.expectEqual(Role.ride_bell, roleOfName("Ride Bell").?);
    try testing.expectEqual(Role.cowbell, roleOfName("cowbell").?);
    try testing.expectEqual(Role.kick, roleOfName("808 BD").?);
    try testing.expectEqual(Role.hat, roleOfName("HH1").?);
    try testing.expect(roleOfName("Vox chop") == null);
    // default (unnamed) pads on 36..51: GM keys land on themselves
    var def: [16]P.Pad = undefined;
    for (&def, 0..) |*pd, i| pd.* = .{ .id = i + 1, .index = @intCast(i), .note = @intCast(36 + i) };
    const d = padMap(&def);
    try testing.expectEqual(@as(u8, 36), d.get(.kick));
    try testing.expectEqual(@as(u8, 42), d.get(.hat));
    try testing.expectEqual(@as(u8, 51), d.get(.ride));
}

test "export → write → parse → render round trip keeps every hit" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try parse(a, demo, null);
    var pt = f.patterns[0];
    pt.bass = null;
    pt.chords = null;
    pt.swing = 0;
    const hits = try render(gpa, &pt, .{});
    defer gpa.free(hits);
    var ns: std.ArrayList(ExportNote) = .empty;
    for (hits) |h| try ns.append(a, .{ .tick = h.tick, .length = h.length, .key = h.key, .velocity = h.velocity });
    const back = try fromNotes(a, ns.items, pt.ticks(), "Beat", gmMap(), 4, .{ 4, 4 });
    const out: File = .{ .genre = "Mine", .patterns = &.{back} };
    const text = try write(gpa, &out);
    defer gpa.free(text);
    const z = try a.dupeZ(u8, text);
    const f2 = try parse(a, z, null);
    const hits2 = try render(gpa, &f2.patterns[0], .{});
    defer gpa.free(hits2);
    try testing.expectEqual(hits.len, hits2.len);
    for (hits, hits2) |x, y| {
        try testing.expectEqual(x.tick, y.tick);
        try testing.expectEqual(x.key, y.key);
        try testing.expectEqual(x.length, y.length);
        try testing.expectApproxEqAbs(x.velocity, y.velocity, 1e-6);
    }
}

test "every shipped pattern file parses and renders inside its length; names unique" {
    var l = try loadLibrary(testing.allocator);
    defer l.deinit();
    try testing.expect(l.files.len >= 10);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(testing.allocator);
    for (l.files) |f| {
        try testing.expect(f.patterns.len >= 3);
        for (f.patterns) |*pt| {
            const key = try std.fmt.allocPrint(l.arena.allocator(), "{s}/{s}", .{ f.genre, pt.name });
            if ((try seen.getOrPut(testing.allocator, key)).found_existing) {
                std.debug.print("duplicate pattern name {s}\n", .{key});
                return error.DuplicateName;
            }
            const hits = try render(testing.allocator, pt, .{});
            defer testing.allocator.free(hits);
            try testing.expect(hits.len > 0);
            for (hits) |h| try testing.expect(h.tick < pt.ticks() + pt.stepTicks());
            // a whole number of bars
            const b = pt.bars();
            if (@abs(b - @round(b)) > 1e-9) {
                std.debug.print("{s}: {d} bars\n", .{ key, b });
                return error.NotWholeBars;
            }
        }
    }
    try testing.expect(l.find("house/four on the floor") != null);
}
