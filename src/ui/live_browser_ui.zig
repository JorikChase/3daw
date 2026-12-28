//! D117: the browser of the Arrange + Session workspace, laid out as Live's (Live 12 manual,
//! "Managing Files and Sets" / the browser): a top bar (back / forward, search, filter switch,
//! view menu), a sidebar (Collections, Library, Places), the content-type chips, the Name column
//! with its optional Type / Date Modified / Size columns (sortable, the "…" column menu) over a
//! tree of items, and a footer (the selected item's collections and Add…, the preview switch,
//! "n items selected").
//!
//! The items are the browser's own (editors_ui.Browser: ⌘K's local sources); this module sorts
//! them into Live's categories. Rows keep `Target.browser_row`, so a click selects, a double-click
//! loads onto the selected track and a drag drops onto the arrangement as before.
//!
//! **Collections** (Live: Favorites plus six colours, number keys 1–7 tag the selected item, 0
//! clears): tags work on devices, plug-ins, presets, samples, clips and Places files, and are kept
//! per user in `<prefs>/browser.zon` with the Places folders and the column setup, so they last
//! across launches. Items are named by section and title (files by path), not by the provider's
//! keys, which change between searches.
//!
//! **Places**: Packs, User Library, Current Project, the user's folders and Add Folder… (the app
//! asks for a folder, indexes it, `places_ctl.zig`): a folder is a real tree (subfolders open with
//! their triangles), files load like samples (audio, MIDI; sets open), right-click removes it.
//!
//! What 3DAW has no source for (MIDI effects, grooves, tunings, templates, packs) shows an empty
//! category that says so; Live's Max for Live entry is 3DAW's **Panels** (docs/PLUGIN_PANELS.md).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const av = @import("areas_view.zig");
const eds = @import("editors_ui.zig");
const ctx = @import("ctx_menu.zig");

const View = vw.View;
const Rect = draw.Rect;

pub const Cat = enum(u8) {
    favorites,
    orange,
    yellow,
    green,
    blue,
    purple,
    gray,
    all,
    sounds,
    drums,
    instruments,
    audio_effects,
    midi_effects,
    modulators,
    panels,
    plugins,
    clips,
    samples,
    grooves,
    tunings,
    templates,
    packs,
    user_library,
    current_project,
    /// One of the user's folders (`State.place` says which).
    folder,
    add_folder,
};

/// Live's seven collections, in its order (number keys 1–7).
pub const n_coll = 7;

pub const cat_labels = std.EnumArray(Cat, []const u8).init(.{
    .favorites = "Favorites",
    .orange = "Orange",
    .yellow = "Yellow",
    .green = "Green",
    .blue = "Blue",
    .purple = "Purple",
    .gray = "Gray",
    .all = "All",
    .sounds = "Sounds",
    .drums = "Drums",
    .instruments = "Instruments",
    .audio_effects = "Audio Effects",
    .midi_effects = "MIDI Effects",
    .modulators = "Modulators",
    .panels = "Panels",
    .plugins = "Plug-Ins",
    .clips = "Clips",
    .samples = "Samples",
    .grooves = "Grooves",
    .tunings = "Tunings",
    .templates = "Templates",
    .packs = "Packs",
    .user_library = "User Library",
    .current_project = "Current Project",
    .folder = "Folder",
    .add_folder = "Add Folder\u{2026}",
});

/// The collections' swatches (Favorites is Live's red; the rest by name).
pub const coll_colors = [n_coll]tk.Rgba{
    tk.rgba(238, 64, 52, 255),
    tk.rgba(255, 148, 48, 255),
    tk.rgba(240, 210, 60, 255),
    tk.rgba(90, 200, 90, 255),
    tk.rgba(64, 140, 255, 255),
    tk.rgba(170, 100, 230, 255),
    tk.rgba(150, 150, 150, 255),
};

/// Sidebar sections: (title, first category, last category).
pub const sections = [_]struct { title: []const u8, first: Cat, last: Cat }{
    .{ .title = "Collections", .first = .favorites, .last = .gray },
    .{ .title = "Library", .first = .all, .last = .templates },
    .{ .title = "Places", .first = .packs, .last = .add_folder },
};

pub const Chip = enum(u8) { device, groove, image, midi_clip, midi_file, midi_tool, preset, sample, set, tuning, video };
pub const chip_labels = [_][]const u8{ "Device", "Groove", "Image", "MIDI Clip", "MIDI File", "MIDI Tool", "Preset", "Sample", "Set", "Tuning", "Video" };

/// D156: the Plug-Ins category grouped by format (VST3 / AU / CLAP), by maker, or by type
/// (instruments / audio effects / MIDI effects, then the subcategory from the plug-in's own
/// metadata). The palette writes a plug-in item's detail as "maker · format · type · sub".
pub const PlugGroup = enum(u8) {
    format,
    maker,
    kind,

    pub fn label(g: PlugGroup) []const u8 {
        return switch (g) {
            .format => "By format",
            .maker => "By maker",
            .kind => "By type",
        };
    }
    pub fn id(g: PlugGroup) []const u8 {
        return switch (g) {
            .format => "format",
            .maker => "maker",
            .kind => "type",
        };
    }
};

/// Field `k` of a plug-in item's detail (0 maker, 1 format, 2 type, 3 subcategory).
pub fn plugField(it: eds.Browser.Item, k: usize) []const u8 {
    var parts = std.mem.splitSequence(u8, it.detail, " \u{00b7} ");
    var i: usize = 0;
    while (parts.next()) |p| : (i += 1) if (i == k) return std.mem.trim(u8, p, " ");
    return "";
}

/// The group (level 0) / subgroup (level 1, By type only) label of a plug-in item.
pub fn plugGroupOf(g: PlugGroup, it: eds.Browser.Item, level: u1) []const u8 {
    const f = switch (g) {
        .format => plugField(it, 1),
        .maker => plugField(it, 0),
        .kind => if (level == 0) plugField(it, 2) else plugField(it, 3),
    };
    if (f.len > 0) return f;
    return switch (g) {
        .format => "Other",
        .maker => "Unknown maker",
        .kind => if (level == 0) "Audio Effects" else "Other",
    };
}

fn groupRank(g: PlugGroup, level: u1, label: []const u8) u8 {
    const order: []const []const u8 = switch (g) {
        .format => &.{ "VST3", "AU", "CLAP" },
        .maker => &.{},
        .kind => if (level == 0) &.{ "Instruments", "Audio Effects", "MIDI Effects" } else &.{},
    };
    for (order, 0..) |o, i| if (std.mem.eql(u8, o, label)) return @intCast(i);
    if (std.mem.eql(u8, label, "Other") or std.mem.eql(u8, label, "Unknown maker")) return 250;
    return 100;
}

fn groupLess(g: PlugGroup, level: u1, a: []const u8, b: []const u8) bool {
    const ra = groupRank(g, level, a);
    const rb = groupRank(g, level, b);
    if (ra != rb) return ra < rb;
    return std.ascii.orderIgnoreCase(a, b) == .lt;
}

pub fn groupKey(g: PlugGroup, label: []const u8, sub: []const u8) u64 {
    var h = std.hash.Wyhash.init(0xd156);
    h.update(g.id());
    h.update("\x00");
    h.update(label);
    h.update("\x00");
    h.update(sub);
    return h.final();
}

/// The Name column's companions (Live's column menu); Name is always shown.
pub const Col = enum(u8) { name, kind, date, size };
pub const col_labels = [_][]const u8{ "Name", "Type", "Date Modified", "Size" };
const col_w = [_]f32{ 0, 54, 74, 50 };

/// One collection tag. `id` names the item (section + title, or the file's path); `name` and
/// `path` are kept so the prefs file reads plainly.
pub const Tag = struct { coll: u8, id: u64, section: []u8, name: []u8 };

pub const State = struct {
    cat: Cat = .all,
    /// With `cat == .folder`: which of `folders`.
    place: u16 = 0,
    hist: [16]Cat = undefined,
    hist_n: u8 = 0,
    fwd: [16]Cat = undefined,
    fwd_n: u8 = 0,
    chips: u16 = 0,
    filter_on: bool = true,
    /// Sort column and direction; `cols` = shown columns besides Name (bit per Col).
    sort: Col = .name,
    desc: bool = false,
    cols: u8 = 0,
    /// D156: how Plug-Ins are grouped (remembered in browser.zon).
    plug_group: PlugGroup = .format,
    /// Per frame: the group folder rows drawn (Hit.k of `.group` indexes this).
    grp_keys: [256]u64 = undefined,
    grp_rows: [256]Group = undefined,
    grp_n: u16 = 0,
    preview: bool = false,
    /// Collections: tags (gpa-owned strings), and the user's Places folders (absolute paths).
    tags: std.ArrayList(Tag) = .empty,
    folders: std.ArrayList([]u8) = .empty,
    /// Bumped when the folder list changes (the app re-indexes on it).
    folders_rev: u32 = 0,
    search: [40]u8 = undefined,
    search_len: u8 = 0,
    searching: bool = false,
    /// In "All", which category folders are open; in a Place, the open subfolders (path hash).
    open: u32 = 0,
    open_dirs: std.AutoHashMapUnmanaged(u64, void) = .empty,
    scroll: f32 = 0,
    /// The menu opened from the browser (live_ui Panel.choice routes here) and its subject.
    menu_place: u16 = 0,
    /// `<prefs>/browser.zon` (null: nothing read or written, tests).
    prefs_path: ?[]u8 = null,
    saved_key: u64 = 0,
    saved_ns: u64 = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        for (s.tags.items) |t| {
            gpa.free(t.section);
            gpa.free(t.name);
        }
        s.tags.deinit(gpa);
        for (s.folders.items) |f| gpa.free(f);
        s.folders.deinit(gpa);
        s.open_dirs.deinit(gpa);
        if (s.prefs_path) |p| gpa.free(p);
    }
};

pub fn on(v: *const View) bool {
    return @import("live_hdr_ui.zig").on(v);
}

// ------------------------------------------------------------------ classification

fn lower(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    for (s[0..n], 0..) |c, k| buf[k] = std.ascii.toLower(c);
    return buf[0..n];
}

fn has(hay: []const u8, needles: []const []const u8) bool {
    var b: [128]u8 = undefined;
    const l = lower(&b, hay);
    for (needles) |nd| if (std.mem.indexOf(u8, l, nd) != null) return true;
    return false;
}

const drum_words = [_][]const u8{ "kick", "snare", "hat", "clap", "drum", "perc", "tom", "cymbal", "rim", "808", "break" };

pub fn isPlace(it: eds.Browser.Item) bool {
    return it.key >= T.place_key;
}

fn isPreset(it: eds.Browser.Item) bool {
    return it.section == .device and std.mem.startsWith(u8, it.detail, "Preset");
}

/// The Library category of a browser item (collections are tags, Places are separate).
pub fn catOf(it: eds.Browser.Item) ?Cat {
    if (isPlace(it)) return null;
    if (isPreset(it)) return .sounds;
    return switch (it.section) {
        .device => if (has(it.detail, &.{"instrument"}) or has(it.title, &.{ "sampler", "drum rack", "synth", "specimen" })) .instruments else .audio_effects,
        .plugin => .plugins,
        .sample => .samples,
        .clip => .clips,
        .track => null,
        .action, .sound => null,
    };
}

/// A stable name for an item, for its tags: files by path, everything else by section + title.
pub fn itemId(it: eds.Browser.Item) u64 {
    var h = std.hash.Wyhash.init(0x3da3);
    if (isPlace(it)) {
        h.update("file:");
        h.update(it.detail);
    } else {
        h.update(@tagName(it.section));
        h.update(":");
        h.update(it.title);
    }
    return h.final();
}

pub fn tagged(s: *const State, coll: usize, id: u64) bool {
    for (s.tags.items) |t| if (t.coll == coll and t.id == id) return true;
    return false;
}

fn ext(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    return base[dot + 1 ..];
}

const audio_exts = [_][]const u8{ "wav", "aif", "aiff", "flac", "mp3", "ogg", "m4a", "caf" };
fn extIn(e: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(e, x)) return true;
    return false;
}

/// Content type of an item, for the chips.
fn chipOf(it: eds.Browser.Item) ?Chip {
    if (isPlace(it)) {
        if (it.is_dir) return null;
        const e = ext(it.detail);
        if (extIn(e, &audio_exts)) return .sample;
        if (extIn(e, &.{ "mid", "midi", "smf" })) return .midi_file;
        if (extIn(e, &.{ "3daw", "als" })) return .set;
        if (extIn(e, &.{ "zon", "adg", "adv" })) return .preset;
        if (extIn(e, &.{ "png", "jpg", "jpeg", "gif" })) return .image;
        if (extIn(e, &.{ "mov", "mp4" })) return .video;
        return null;
    }
    if (isPreset(it)) return .preset;
    return switch (it.section) {
        .device, .plugin => .device,
        .sample, .sound => .sample,
        .clip => .midi_clip,
        else => null,
    };
}

/// The Type column: what kind of thing a row is.
pub fn typeText(it: eds.Browser.Item, buf: []u8) []const u8 {
    if (isPlace(it)) {
        if (it.is_dir) return "Folder";
        const e = ext(it.detail);
        if (e.len == 0) return "File";
        const n = @min(buf.len, e.len);
        for (e[0..n], 0..) |c, k| buf[k] = std.ascii.toUpper(c);
        return buf[0..n];
    }
    if (isPreset(it)) return "Preset";
    return switch (it.section) {
        .device => if (catOf(it) == .instruments) "Instrument" else "Audio Effect",
        .plugin => "Plug-In",
        .sample, .sound => "Sample",
        .clip => "Clip",
        .track => "Track",
        .action => "Action",
    };
}

/// The folder (Place) a Places item lives in, or null.
fn underFolder(path: []const u8, root: []const u8) bool {
    return path.len > root.len + 1 and std.mem.startsWith(u8, path, root) and path[root.len] == '/';
}

/// Does item `it` belong in category `c` (then: chips, search)?
pub fn shows(v: *const View, c: Cat, it: eds.Browser.Item) bool {
    const s = &v.lv_br;
    const in_cat = switch (c) {
        .favorites, .orange, .yellow, .green, .blue, .purple, .gray => tagged(s, @intFromEnum(c), itemId(it)),
        .all => catOf(it) != null,
        .drums => !isPlace(it) and (it.section == .sample and has(it.title, &drum_words) or (it.section == .device and (has(it.title, &.{"drum"}) or has(it.detail, &.{"drums"})))),
        .current_project => it.section == .track or it.section == .clip,
        .user_library => !isPlace(it) and it.section == .sample,
        .folder => isPlace(it) and s.place < s.folders.items.len and underFolder(it.detail, s.folders.items[s.place]),
        else => catOf(it) == c,
    };
    if (!in_cat) return false;
    if (s.filter_on and s.chips != 0 and !it.is_dir) {
        const ch = chipOf(it) orelse return false;
        if (s.chips & (@as(u16, 1) << @as(u4, @intCast(@intFromEnum(ch)))) == 0) return false;
    }
    if (s.search_len > 0) {
        if (it.is_dir) return false; // a search lists matching files flat (Live)
        var b: [40]u8 = undefined;
        const q = lower(&b, s.search[0..s.search_len]);
        if (!has(it.title, &.{q})) return false;
    }
    return true;
}

/// What an empty category says.
pub fn emptyNote(c: Cat) []const u8 {
    return switch (c) {
        .favorites, .orange, .yellow, .green, .blue, .purple, .gray => "Tag an item: select it, then Add\u{2026} in the footer (or press 1\u{2013}7).",
        .sounds => "No instrument presets found.",
        .midi_effects => "3DAW has no MIDI effect devices (note tools are in the piano roll).",
        .modulators => "Modulators live on each device (A, then + Mod).",
        .panels => "Plug-in panels: docs/PLUGIN_PANELS.md (the panel SDK).",
        .grooves => "3DAW has no groove model (swing is in the piano roll's quantize).",
        .tunings => "3DAW has no tuning files (Tune works in 12-TET scales).",
        .templates => "3DAW has no set templates yet.",
        .packs => "No packs: 3DAW has no pack format.",
        .folder => "This folder has no files 3DAW can use.",
        .add_folder => "Pick a folder to add it under Places.",
        else => "Nothing here.",
    };
}

// ------------------------------------------------------------------ geometry

pub const G = struct { bar: Rect, back: Rect, fwd: Rect, search: Rect, filter: Rect, view: Rect, side: Rect, content: Rect, chips: Rect, name: Rect, list: Rect, tags: Rect, foot: Rect };

/// Height of the content chips block for a content column `w` wide (they wrap as in Live).
pub fn chipsH(e: *const draw.Emitter, w: f32) f32 {
    var x: f32 = 6;
    var rows_n: f32 = 1;
    for (chip_labels) |lab| {
        const cw = e.measure(.micro, lab) + 10;
        if (x + cw > w - 4 and x > 6) {
            x = 6;
            rows_n += 1;
        }
        x += cw + 3;
    }
    return 18 + rows_n * 16 + 2;
}

pub fn contentW(body: Rect) f32 {
    const side_w = std.math.clamp(@round(body.w * 0.36), 96, 150);
    return @max(0, body.w - side_w - 1);
}

pub fn geo(body: Rect, chips_h: f32) G {
    const bar_h: f32 = 22;
    const side_w = std.math.clamp(@round(body.w * 0.36), 96, 150);
    const bar = Rect{ .x = body.x, .y = body.y, .w = body.w, .h = bar_h };
    const below = Rect{ .x = body.x, .y = body.y + bar_h, .w = body.w, .h = @max(0, body.h - bar_h) };
    const side = Rect{ .x = below.x, .y = below.y, .w = side_w, .h = below.h };
    const cx = side.x + side.w + 1;
    const content = Rect{ .x = cx, .y = below.y, .w = @max(0, body.x + body.w - cx), .h = below.h };
    const foot_h: f32 = 20;
    const tags_h: f32 = 20;
    const chips = Rect{ .x = content.x, .y = content.y, .w = content.w, .h = chips_h };
    const name = Rect{ .x = content.x, .y = content.y + chips_h, .w = content.w, .h = 18 };
    const list_y = name.y + name.h;
    const foot = Rect{ .x = body.x, .y = body.y + body.h - foot_h, .w = body.w, .h = foot_h };
    const tags = Rect{ .x = content.x, .y = foot.y - tags_h, .w = content.w, .h = tags_h };
    const list = Rect{ .x = content.x, .y = list_y, .w = content.w, .h = @max(0, tags.y - list_y) };
    return .{
        .bar = bar,
        .back = .{ .x = bar.x + 4, .y = bar.y + 3, .w = 16, .h = 16 },
        .fwd = .{ .x = bar.x + 21, .y = bar.y + 3, .w = 16, .h = 16 },
        .search = .{ .x = bar.x + 41, .y = bar.y + 3, .w = @max(40, bar.w - 41 - 44), .h = 16 },
        .filter = .{ .x = bar.x + bar.w - 40, .y = bar.y + 3, .w = 18, .h = 16 },
        .view = .{ .x = bar.x + bar.w - 20, .y = bar.y + 3, .w = 16, .h = 16 },
        .side = .{ .x = side.x, .y = side.y, .w = side.w, .h = @max(0, foot.y - side.y) },
        .content = content,
        .chips = chips,
        .name = name,
        .list = list,
        .tags = tags,
        .foot = foot,
    };
}

/// The shown columns right of Name, right to left as drawn: (column, its x range).
pub const ColRect = struct { col: Col, r: Rect };

pub fn colRects(s: *const State, name: Rect, out: *[3]ColRect) usize {
    var n: usize = 0;
    var x = name.x + name.w - 22; // the "…" button sits at the far right
    for ([_]Col{ .size, .date, .kind }) |c| {
        if (s.cols & (@as(u8, 1) << @as(u3, @intCast(@intFromEnum(c)))) == 0) continue;
        const w = col_w[@intFromEnum(c)];
        if (x - w < name.x + 70) break; // too narrow: Name keeps its room
        x -= w;
        out[n] = .{ .col = c, .r = .{ .x = x, .y = name.y, .w = w, .h = name.h } };
        n += 1;
    }
    return n;
}

fn hit(v: *View, kind: Kind, k: u16, r: Rect, clip: Rect) void {
    const in = r.intersect(clip);
    if (in.h < r.h and in.h < 12) return; // a row cut to a sliver by the list's edge
    v.node(.{ .live_br = .{ .kind = kind, .k = k } }, in, clip);
}

pub const Kind = enum(u8) { back, fwd, search, filter, view, cat, chip, fold, sort, cols, tag_add, preview, place, group, group_by };

/// D156: plug-ins are on screen (the Plug-Ins category, or All with its Plug-Ins folder open).
pub fn plugsShown(v: *const View) bool {
    const s = &v.lv_br;
    if (s.search_len > 0) return false;
    return s.cat == .plugins or (s.cat == .all and s.open & (@as(u32, 1) << @as(u5, @intCast(@intFromEnum(Cat.plugins)))) != 0);
}
pub const Hit = struct { kind: Kind, k: u16 = 0 };

// ------------------------------------------------------------------ rows

pub const Row = struct { item: ?u32 = null, fold: ?Cat = null, y: f32, depth: u8 = 0, group: ?Group = null };

/// D156: a plug-in group folder row (`key` names its open state in `open_dirs`).
pub const Group = struct { label: []const u8, key: u64, count: u32, level: u1 };

/// Plug-ins `idx` (sorted) as group folders, their items under the open ones.
fn plugRows(v: *const View, idx: []const u32, depth: u8, n: *usize, y: *f32, rh: f32, out: []Row) void {
    const s = &v.lv_br;
    const g = s.plug_group;
    const items = v.ws.browser.items.items;
    var labels: [128][]const u8 = undefined;
    const nl = distinct(g, 0, items, idx, "", &labels);
    for (labels[0..nl]) |lab| {
        if (n.* == out.len) return;
        var cnt: u32 = 0;
        for (idx) |k| cnt += @intFromBool(std.mem.eql(u8, plugGroupOf(g, items[k], 0), lab));
        const key = groupKey(g, lab, "");
        out[n.*] = .{ .group = .{ .label = lab, .key = key, .count = cnt, .level = 0 }, .y = y.*, .depth = depth };
        n.* += 1;
        y.* += rh;
        if (!s.open_dirs.contains(key)) continue;
        if (g == .kind) {
            var subs: [64][]const u8 = undefined;
            const ns = distinct(g, 1, items, idx, lab, &subs);
            for (subs[0..ns]) |sub| {
                if (n.* == out.len) return;
                var sc: u32 = 0;
                for (idx) |k| sc += @intFromBool(std.mem.eql(u8, plugGroupOf(g, items[k], 0), lab) and std.mem.eql(u8, plugGroupOf(g, items[k], 1), sub));
                const sk = groupKey(g, lab, sub);
                out[n.*] = .{ .group = .{ .label = sub, .key = sk, .count = sc, .level = 1 }, .y = y.*, .depth = depth + 1 };
                n.* += 1;
                y.* += rh;
                if (!s.open_dirs.contains(sk)) continue;
                for (idx) |k| {
                    if (n.* == out.len) return;
                    if (!std.mem.eql(u8, plugGroupOf(g, items[k], 0), lab) or !std.mem.eql(u8, plugGroupOf(g, items[k], 1), sub)) continue;
                    out[n.*] = .{ .item = k, .y = y.*, .depth = depth + 2 };
                    n.* += 1;
                    y.* += rh;
                }
            }
            continue;
        }
        for (idx) |k| {
            if (n.* == out.len) return;
            if (!std.mem.eql(u8, plugGroupOf(g, items[k], 0), lab)) continue;
            out[n.*] = .{ .item = k, .y = y.*, .depth = depth + 1 };
            n.* += 1;
            y.* += rh;
        }
    }
}

/// The distinct group labels (level 0) or subgroup labels under `parent` (level 1), ordered.
fn distinct(g: PlugGroup, level: u1, items: []const eds.Browser.Item, idx: []const u32, parent: []const u8, out: anytype) usize {
    var n: usize = 0;
    for (idx) |k| {
        if (level == 1 and !std.mem.eql(u8, plugGroupOf(g, items[k], 0), parent)) continue;
        const lab = plugGroupOf(g, items[k], level);
        var dup = false;
        for (out[0..n]) |o| dup = dup or std.mem.eql(u8, o, lab);
        if (dup or n == out.len) continue;
        out[n] = lab;
        n += 1;
    }
    const Ctx = struct { g: PlugGroup, level: u1 };
    std.mem.sort([]const u8, out[0..n], Ctx{ .g = g, .level = level }, struct {
        fn lt(c: Ctx, a: []const u8, b: []const u8) bool {
            return groupLess(c.g, c.level, a, b);
        }
    }.lt);
    return n;
}

fn dirKey(path: []const u8) u64 {
    return std.hash.Wyhash.hash(0x0d1, path);
}

pub fn dirOpen(s: *const State, path: []const u8) bool {
    return s.open_dirs.contains(dirKey(path));
}

pub fn toggleDir(v: *View, path: []const u8) void {
    const s = &v.lv_br;
    const k = dirKey(path);
    if (s.open_dirs.remove(k)) return;
    s.open_dirs.put(v.gpa, k, {}) catch {};
}

/// The Name column's rows for the selected category: a flat sorted list, in "All" one folder
/// per category with its items under it when open, in a Place the folder's tree.
pub fn rows(v: *const View, list: Rect, rh: f32, out: []Row) []Row {
    const s = &v.lv_br;
    var n: usize = 0;
    var y = list.y + 2 - s.scroll;
    var idx: [4096]u32 = undefined;
    if (s.cat == .all and s.search_len == 0) {
        for ([_]Cat{ .sounds, .instruments, .audio_effects, .plugins, .clips, .samples }) |c| {
            if (n == out.len) break;
            if (c == .sounds and count(v, c) == 0) continue;
            out[n] = .{ .fold = c, .y = y };
            n += 1;
            y += rh;
            if (s.open & (@as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)))) == 0) continue;
            const m = collect(v, c, &idx);
            if (c == .plugins) { // D156: grouped as in the Plug-Ins category
                plugRows(v, idx[0..m], 1, &n, &y, rh, out);
                continue;
            }
            for (idx[0..m]) |k| {
                if (n == out.len) break;
                out[n] = .{ .item = k, .y = y, .depth = 1 };
                n += 1;
                y += rh;
            }
        }
        return out[0..n];
    }
    const m = collect(v, s.cat, &idx);
    if (s.cat == .folder and s.search_len == 0 and s.place < s.folders.items.len) {
        // a real tree: the folder's own entries, each open subfolder's under it
        tree(v, idx[0..m], s.folders.items[s.place], 0, &n, &y, rh, out);
        return out[0..n];
    }
    if (s.cat == .plugins and s.search_len == 0) { // D156 (a search lists matches flat, Live)
        plugRows(v, idx[0..m], 0, &n, &y, rh, out);
        return out[0..n];
    }
    for (idx[0..m]) |k| {
        if (n == out.len) break;
        out[n] = .{ .item = k, .y = y };
        n += 1;
        y += rh;
    }
    return out[0..n];
}

fn tree(v: *const View, all: []const u32, dir: []const u8, depth: u8, n: *usize, y: *f32, rh: f32, out: []Row) void {
    const items = v.ws.browser.items.items;
    for (all) |k| { // `all` is sorted: folders first, then the sort column
        if (n.* == out.len) return;
        const it = items[k];
        const parent = std.fs.path.dirname(it.detail) orelse continue;
        if (!std.mem.eql(u8, parent, dir)) continue;
        out[n.*] = .{ .item = k, .y = y.*, .depth = depth };
        n.* += 1;
        y.* += rh;
        if (it.is_dir and depth < 12 and dirOpen(&v.lv_br, it.detail)) tree(v, all, it.detail, depth + 1, n, y, rh, out);
    }
}

fn collect(v: *const View, c: Cat, idx: []u32) usize {
    const b = &v.ws.browser;
    var m: usize = 0;
    for (b.items.items, 0..) |it, k| {
        if (m == idx.len) break;
        if (!shows(v, c, it)) continue;
        idx[m] = @intCast(k);
        m += 1;
    }
    const Ctx = struct {
        items: []const eds.Browser.Item,
        desc: bool,
        col: Col,
        fn lt(cx: @This(), a: u32, bb: u32) bool {
            const x = cx.items[a];
            const y = cx.items[bb];
            if (x.is_dir != y.is_dir) return x.is_dir; // folders first, as in Live
            const o: std.math.Order = switch (cx.col) {
                .name => std.ascii.orderIgnoreCase(x.title, y.title),
                .kind => blk: {
                    var b1: [16]u8 = undefined;
                    var b2: [16]u8 = undefined;
                    break :blk std.ascii.orderIgnoreCase(typeText(x, &b1), typeText(y, &b2));
                },
                .date => std.math.order(x.mtime_s, y.mtime_s),
                .size => std.math.order(x.size, y.size),
            };
            const oo = if (o == .eq) std.ascii.orderIgnoreCase(x.title, y.title) else o;
            return if (cx.desc) oo == .gt else oo == .lt;
        }
    };
    std.mem.sort(u32, idx[0..m], Ctx{ .items = b.items.items, .desc = v.lv_br.desc, .col = v.lv_br.sort }, Ctx.lt);
    return m;
}

pub fn count(v: *const View, c: Cat) usize {
    var n: usize = 0;
    for (v.ws.browser.items.items) |it| n += @intFromBool(shows(v, c, it));
    return n;
}

/// Sidebar: Favorites and Blue always (Live's default pair), the other colours once used.
fn collShown(v: *const View, c: Cat) bool {
    if (c == .favorites or c == .blue) return true;
    for (v.lv_br.tags.items) |t| if (t.coll == @intFromEnum(c)) return true;
    return false;
}

// ------------------------------------------------------------------ text helpers

pub fn sizeText(buf: []u8, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return if (n < 1024) std.fmt.bufPrint(buf, "{d} B", .{n}) catch "" else if (n < 1024 * 1024) std.fmt.bufPrint(buf, "{d:.0} KB", .{f / 1024}) catch "" else if (n < 1024 * 1024 * 1024) std.fmt.bufPrint(buf, "{d:.1} MB", .{f / (1024 * 1024)}) catch "" else std.fmt.bufPrint(buf, "{d:.1} GB", .{f / (1024 * 1024 * 1024)}) catch "";
}

pub fn dateText(buf: []u8, secs: i64) []const u8 {
    if (secs <= 0) return "";
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 }) catch "";
}

// ------------------------------------------------------------------ drawing

pub fn draw_(v: *View, e: *draw.Emitter, body: Rect) void {
    const t = &v.tok;
    const s = &v.lv_br;
    const g = geo(body, chipsH(e, contentW(body)));
    e.rect(body, t.surface_panel, 0, body);
    // top bar
    e.rect(g.bar, t.surface_raised, 0, body);
    v.button(e, g.back, "<", false, t.accent, body);
    hit(v, .back, 0, g.back, body);
    v.button(e, g.fwd, ">", false, t.accent, body);
    hit(v, .fwd, 0, g.fwd, body);
    e.rect(g.search, if (s.searching) t.surface_inset else t.surface_hover, t.radius_sm, body);
    if (s.search_len > 0 or s.searching) {
        var sb: [48]u8 = undefined;
        const q = std.fmt.bufPrint(&sb, "{s}{s}", .{ s.search[0..s.search_len], if (s.searching) "\u{2502}" else "" }) catch "";
        vw.textFit(e, .micro, q, g.search.x + 5, g.search.y + 11.5, t.text_primary, g.search.w - 8, g.search);
    } else vw.textFit(e, .micro, "Search (\u{2318}F)", g.search.x + 5, g.search.y + 11.5, t.text_dim, g.search.w - 8, g.search);
    hit(v, .search, 0, g.search, body);
    v.button(e, g.filter, "", s.filter_on, t.accent, body);
    for (0..3) |k| {
        const kf: f32 = @floatFromInt(k);
        e.rect(.{ .x = g.filter.x + 4 + kf * 1.5, .y = g.filter.y + 5 + kf * 3, .w = 10 - kf * 3, .h = 1.2 }, if (s.filter_on) vw.inkOn(t, t.accent) else t.text_secondary, 0, body);
    }
    hit(v, .filter, 0, g.filter, body);
    v.button(e, g.view, "", false, t.accent, body);
    e.triangle(.{ .x = g.view.x + 5, .y = g.view.y + 5, .w = 6, .h = 6 }, t.text_secondary, body);
    hit(v, .view, 0, g.view, body);
    // sidebar
    e.rect(g.side, t.surface_panel, 0, body);
    e.rect(.{ .x = g.side.x + g.side.w, .y = g.side.y, .w = 1, .h = g.side.h }, t.line_divider, 0, body);
    var y = g.side.y + 6;
    const rh: f32 = 17;
    const bottom = g.side.y + g.side.h;
    for (sections, 0..) |sec, si| {
        if (si > 0) y += 8;
        e.text(.micro, sec.title, g.side.x + 6, y + 11, t.text_dim, g.side);
        y += rh;
        var c = @intFromEnum(sec.first);
        while (c <= @intFromEnum(sec.last)) : (c += 1) {
            const cat: Cat = @enumFromInt(c);
            if (c < n_coll and !collShown(v, cat)) continue;
            if (cat == .folder) { // one row per user folder
                for (s.folders.items, 0..) |f, fi| {
                    const r = Rect{ .x = g.side.x, .y = y, .w = g.side.w, .h = rh };
                    if (r.y + r.h > bottom) break;
                    if (s.cat == .folder and s.place == fi) e.rect(r, tk.withAlpha(t.accent, 70), 0, g.side);
                    catIcon(e, .folder, r.x + 6, r.y + 3, t.text_secondary, g.side);
                    vw.textFit(e, .xs_medium, std.fs.path.basename(f), r.x + 22, r.y + 12.5, t.text_primary, r.w - 24, r.intersect(g.side));
                    hit(v, .place, @intCast(fi), r, g.side);
                    y += rh;
                }
                continue;
            }
            const r = Rect{ .x = g.side.x, .y = y, .w = g.side.w, .h = rh };
            if (r.y + r.h > bottom) break; // a short browser: the rest scrolls off
            if (s.cat == cat) e.rect(r, tk.withAlpha(t.accent, 70), 0, g.side);
            if (c < n_coll) {
                e.rect(.{ .x = r.x + 8, .y = r.y + 5, .w = 7, .h = 7 }, coll_colors[c], 1, g.side);
            } else catIcon(e, cat, r.x + 6, r.y + 3, t.text_secondary, g.side);
            vw.textFit(e, .xs_medium, cat_labels.get(cat), r.x + 22, r.y + 12.5, t.text_primary, r.w - 24, r.intersect(g.side));
            hit(v, .cat, c, r, g.side);
            y += rh;
        }
    }
    // content chips
    e.text(.micro, "Content", g.chips.x + 6, g.chips.y + 12, t.text_secondary, body);
    {
        var x = g.chips.x + 6;
        var cy = g.chips.y + 17;
        for (chip_labels, 0..) |lab, k| {
            const w = e.measure(.micro, lab) + 10;
            if (x + w > g.chips.x + g.chips.w - 4) {
                x = g.chips.x + 6;
                cy += 16;
            }
            const r = Rect{ .x = x, .y = cy, .w = w, .h = 14 };
            if (r.y + r.h > g.chips.y + g.chips.h - 2) break;
            v.button(e, r, lab, s.chips & (@as(u16, 1) << @intCast(k)) != 0, t.accent, g.chips);
            hit(v, .chip, @intCast(k), r, g.chips);
            x += w + 3;
        }
    }
    e.rect(.{ .x = g.chips.x, .y = g.chips.y + g.chips.h - 1, .w = g.chips.w, .h = 1 }, t.line_divider, 0, body);
    // column header: Name, the shown columns, the "…" menu; a header click sorts by it
    e.rect(g.name, t.surface_raised, 0, body);
    var cr: [3]ColRect = undefined;
    const ncol = colRects(s, g.name, &cr);
    const name_end = if (ncol > 0) cr[ncol - 1].r.x else g.name.x + g.name.w - 22;
    const name_r = Rect{ .x = g.name.x, .y = g.name.y, .w = name_end - g.name.x, .h = g.name.h };
    header(v, e, name_r, .name, g.name);
    for (cr[0..ncol]) |c| header(v, e, c.r, c.col, g.name);
    const cols = Rect{ .x = g.name.x + g.name.w - 20, .y = g.name.y + 2, .w = 16, .h = 14 };
    e.rect(cols, t.surface_hover, 7, g.name);
    e.text(.micro, "\u{2026}", cols.x + 4, cols.y + 10, t.text_primary, g.name);
    hit(v, .cols, 0, cols, g.name);
    // D156: the plug-in grouping menu, in the column header while plug-ins are listed
    if (plugsShown(v)) {
        const gr = Rect{ .x = name_end - 72, .y = g.name.y + 2, .w = 68, .h = 14 };
        if (gr.x > g.name.x + 48) {
            v.button(e, gr, s.plug_group.label(), false, t.accent, g.name);
            e.triangle(.{ .x = gr.x + gr.w - 9, .y = gr.y + 5, .w = 5, .h = 4 }, t.text_secondary, g.name);
            hit(v, .group_by, 0, gr, g.name);
        }
    }
    s.grp_n = 0;
    // rows
    const b = &v.ws.browser;
    var rb: [1024]Row = undefined;
    const rs = rows(v, g.list, 18, &rb);
    for (rs) |row| {
        if (row.y + 18 < g.list.y or row.y > g.list.y + g.list.h) continue;
        const rr = Rect{ .x = g.list.x, .y = row.y, .w = g.list.w, .h = 18 };
        const indent: f32 = 6 + @as(f32, @floatFromInt(row.depth)) * 12;
        const name_w = name_end - rr.x;
        if (row.group) |gp| { // D156: a plug-in group folder
            const open = s.open_dirs.contains(gp.key);
            foldTri(e, rr.x + indent, rr.y, open, t.text_dim, g.list);
            catIcon(e, .folder, rr.x + indent + 10, rr.y + 3, t.text_secondary, g.list);
            var lb: [96]u8 = undefined;
            const lab = std.fmt.bufPrint(&lb, "{s}  {d}", .{ gp.label, gp.count }) catch gp.label;
            vw.textFit(e, .xs_medium, lab, rr.x + indent + 26, rr.y + 12.5, t.text_secondary, name_w - indent - 28, rr.intersect(g.list));
            if (s.grp_n < s.grp_keys.len) {
                s.grp_keys[s.grp_n] = gp.key;
                s.grp_rows[s.grp_n] = gp;
                hit(v, .group, s.grp_n, rr, g.list);
                s.grp_n += 1;
            }
            continue;
        }
        if (row.fold) |c| {
            const open = s.open & (@as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)))) != 0;
            foldTri(e, rr.x + indent, rr.y, open, t.text_dim, g.list);
            catIcon(e, c, rr.x + indent + 10, rr.y + 3, t.text_secondary, g.list);
            var lb: [48]u8 = undefined;
            const lab = std.fmt.bufPrint(&lb, "{s}  {d}", .{ cat_labels.get(c), count(v, c) }) catch "";
            vw.textFit(e, .xs_medium, lab, rr.x + indent + 26, rr.y + 12.5, t.text_secondary, name_w - indent - 28, rr.intersect(g.list));
            hit(v, .fold, @intFromEnum(c), rr, g.list);
            continue;
        }
        const k = row.item.?;
        const it = b.items.items[k];
        if (b.sel != null and b.sel.? == k) e.rect(rr, tk.withAlpha(t.accent, 60), 0, g.list);
        if (it.is_dir) {
            foldTri(e, rr.x + indent, rr.y, dirOpen(s, it.detail), t.text_dim, g.list);
            catIcon(e, .folder, rr.x + indent + 10, rr.y + 3, t.text_secondary, g.list);
        } else icon(v, e, it, rr.x + indent + 10, rr.y + 4, g.list);
        // the item's collection dots before its name (Live shows its colour tag there)
        var nx = rr.x + indent + 26;
        const id = itemId(it);
        for (0..n_coll) |ci| if (tagged(s, ci, id)) {
            e.rect(.{ .x = nx, .y = rr.y + 6, .w = 5, .h = 5 }, coll_colors[ci], 2.5, g.list);
            nx += 6;
        };
        if (nx > rr.x + indent + 26) nx += 2;
        vw.textFit(e, .xs_medium, it.title, nx, rr.y + 12.5, t.text_primary, @max(0, name_end - nx - 4), rr.intersect(g.list));
        for (cr[0..ncol]) |c| {
            var cb: [24]u8 = undefined;
            const txt: []const u8 = switch (c.col) {
                .kind => typeText(it, &cb),
                .date => dateText(&cb, it.mtime_s),
                .size => if (it.is_dir or it.size == 0) "\u{2014}" else sizeText(&cb, it.size),
                .name => "",
            };
            vw.textFit(e, .micro, txt, c.r.x + 4, rr.y + 12.5, t.text_secondary, c.r.w - 6, rr.intersect(g.list));
        }
        v.node(.{ .browser_row = k }, rr, g.list);
    }
    if (rs.len == 0) {
        vw.textFit(e, .micro, emptyNote(s.cat), g.list.x + 8, g.list.y + 16, t.text_dim, g.list.w - 12, g.list);
    }
    // tags row + footer
    e.rect(g.tags, t.surface_raised, 0, body);
    e.text(.micro, "Tags:", g.tags.x + 6, g.tags.y + 13, t.text_secondary, g.tags);
    var tx = g.tags.x + 36;
    if (b.sel) |k| if (k < b.items.items.len) {
        const id = itemId(b.items.items[k]);
        for (0..n_coll) |ci| if (tagged(s, ci, id)) {
            const lab = cat_labels.get(@enumFromInt(ci));
            const w = e.measure(.micro, lab) + 10;
            const r = Rect{ .x = tx, .y = g.tags.y + 3, .w = w, .h = 14 };
            v.button(e, r, lab, true, coll_colors[ci], g.tags);
            tx += w + 4;
        };
    };
    const add = Rect{ .x = tx, .y = g.tags.y + 3, .w = 40, .h = 14 };
    e.text(.micro, "Add\u{2026}", add.x + 4, add.y + 10.5, t.text_dim, g.tags);
    hit(v, .tag_add, 0, add, g.tags);
    e.rect(g.foot, t.surface_panel, 0, body);
    e.rect(.{ .x = g.foot.x, .y = g.foot.y, .w = g.foot.w, .h = 1 }, t.line_divider, 0, body);
    const pv = Rect{ .x = g.foot.x + 6, .y = g.foot.y + 3, .w = 14, .h = 14 };
    e.rect(pv, if (s.preview) t.accent else t.surface_hover, 7, body);
    e.rect(.{ .x = pv.x + 4, .y = pv.y + 4, .w = 6, .h = 6 }, if (s.preview) vw.inkOn(t, t.accent) else t.text_secondary, 3, body);
    hit(v, .preview, 0, pv, body);
    const nsel: usize = if (b.sel != null) 1 else 0;
    var fb: [32]u8 = undefined;
    const ft = std.fmt.bufPrint(&fb, "{d} item{s} selected", .{ nsel, if (nsel == 1) "" else "s" }) catch "";
    const fw = e.measure(.micro, ft);
    e.text(.micro, ft, g.foot.x + (g.foot.w - fw) / 2, g.foot.y + 13.5, t.text_secondary, g.foot);
}

/// One column header: its label, the sort arrow when it is the sort column, a click target.
fn header(v: *View, e: *draw.Emitter, r: Rect, c: Col, clip: Rect) void {
    const t = &v.tok;
    const s = &v.lv_br;
    if (c != .name) e.rect(.{ .x = r.x, .y = r.y + 3, .w = 1, .h = r.h - 6 }, t.line_divider, 0, clip);
    vw.textFit(e, .micro, col_labels[@intFromEnum(c)], r.x + 6, r.y + 12.5, t.text_secondary, r.w - 18, r.intersect(clip));
    if (s.sort == c) e.text(.micro, if (s.desc) "\u{25bc}" else "\u{25b2}", r.x + r.w - 13, r.y + 12.5, t.text_dim, r.intersect(clip));
    hit(v, .sort, @intFromEnum(c), r, clip);
}

fn foldTri(e: *draw.Emitter, x: f32, y: f32, open: bool, col: tk.Rgba, clip: Rect) void {
    if (open) {
        var k: f32 = 0;
        while (k < 3) : (k += 1) e.rect(.{ .x = x + k, .y = y + 7 + k, .w = 7 - 2 * k, .h = 1 }, col, 0, clip);
    } else e.triangle(.{ .x = x + 1, .y = y + 5, .w = 5, .h = 8 }, col, clip);
}

/// Live's sidebar glyphs, drawn from rectangles (12 × 11 pt).
pub fn catIcon(e: *draw.Emitter, c: Cat, x: f32, y: f32, col: tk.Rgba, clip: Rect) void {
    const R = struct {
        fn r(ee: *draw.Emitter, xx: f32, yy: f32, w: f32, h: f32, co: tk.Rgba, cl: Rect) void {
            ee.rect(.{ .x = xx, .y = yy, .w = w, .h = h }, co, 0, cl);
        }
        fn box(ee: *draw.Emitter, xx: f32, yy: f32, w: f32, h: f32, co: tk.Rgba, cl: Rect) void {
            r(ee, xx, yy, w, 1, co, cl);
            r(ee, xx, yy + h - 1, w, 1, co, cl);
            r(ee, xx, yy, 1, h, co, cl);
            r(ee, xx + w - 1, yy, 1, h, co, cl);
        }
    };
    switch (c) {
        .all => for (0..4) |k| R.r(e, x + 1 + @as(f32, @floatFromInt(k)) * 3, y + 1, 1.2, 9, col, clip),
        .sounds => { // a note
            R.r(e, x + 8, y, 1.2, 8, col, clip);
            R.r(e, x + 8, y, 3, 1.2, col, clip);
            e.rect(.{ .x = x + 4, .y = y + 6, .w = 5, .h = 4 }, col, 2, clip);
        },
        .drums => for (0..2) |i| for (0..2) |j| R.box(e, x + 1 + @as(f32, @floatFromInt(i)) * 6, y + 1 + @as(f32, @floatFromInt(j)) * 5, 4, 4, col, clip),
        .instruments => {
            e.rect(.{ .x = x + 1, .y = y, .w = 10, .h = 10 }, tk.withAlpha(col, 60), 5, clip);
            R.r(e, x + 5.5, y + 1, 1, 4, col, clip);
        },
        .audio_effects => for ([_]f32{ 2, 6, 9, 5, 7, 3 }, 0..) |h, k| R.r(e, x + 1 + @as(f32, @floatFromInt(k)) * 2, y + 5 - h / 2, 1, h, col, clip),
        .midi_effects => for (0..3) |k| R.r(e, x + 1 + @as(f32, @floatFromInt(k)) * 2, y + 2 + @as(f32, @floatFromInt(k)) * 3, 9 - @as(f32, @floatFromInt(k)) * 2, 1.2, col, clip),
        .modulators => for (0..4) |k| R.r(e, x + 1 + @as(f32, @floatFromInt(k)) * 3, y + 2 + @as(f32, @floatFromInt(k % 2)) * 5, 2, 1.2, col, clip),
        .panels, .plugins => {
            R.box(e, x + 2, y + 2, 8, 7, col, clip);
            R.r(e, x, y + 5, 2, 1, col, clip);
            R.r(e, x + 10, y + 5, 2, 1, col, clip);
        },
        .clips => {
            R.box(e, x + 1, y + 1, 10, 9, col, clip);
            e.triangle(.{ .x = x + 4, .y = y + 3, .w = 4, .h = 5 }, col, clip);
        },
        .samples => {
            R.box(e, x, y + 1, 12, 9, col, clip);
            for ([_]f32{ 2, 5, 3, 6, 2 }, 0..) |h, k| R.r(e, x + 2 + @as(f32, @floatFromInt(k)) * 2, y + 5.5 - h / 2, 1, h, col, clip);
        },
        .grooves => for (0..2) |k| R.r(e, x + 1, y + 3 + @as(f32, @floatFromInt(k)) * 4, 10, 1.2, col, clip),
        .tunings => for (0..3) |k| R.r(e, x + 1 + @as(f32, @floatFromInt(k % 2)) * 3, y + 1 + @as(f32, @floatFromInt(k)) * 4, 8, 1.2, col, clip),
        .templates => {
            R.box(e, x, y + 1, 12, 9, col, clip);
            R.r(e, x, y + 4, 12, 1, col, clip);
        },
        .packs => {
            R.box(e, x, y + 3, 9, 8, col, clip);
            R.r(e, x + 3, y, 9, 1, col, clip);
            R.r(e, x + 11, y, 1, 8, col, clip);
        },
        .user_library => {
            e.rect(.{ .x = x + 3.5, .y = y, .w = 5, .h = 5 }, col, 2.5, clip);
            e.rect(.{ .x = x + 1, .y = y + 6, .w = 10, .h = 5 }, tk.withAlpha(col, 140), 2, clip);
        },
        .current_project => {
            R.box(e, x, y + 1, 12, 10, col, clip);
            for (0..2) |k| R.r(e, x + 3, y + 4 + @as(f32, @floatFromInt(k)) * 3, 6, 1, col, clip);
        },
        .folder, .add_folder => {
            R.r(e, x, y + 1, 5, 1.2, col, clip);
            R.box(e, x, y + 2, 12, 9, col, clip);
            if (c == .add_folder) {
                R.r(e, x + 4, y + 6, 4, 1, col, clip);
                R.r(e, x + 5.5, y + 4.5, 1, 4, col, clip);
            }
        },
        else => {},
    }
}

/// A small type icon: device (a box with a top bar), sample (a waveform), clip (a play box).
fn icon(v: *View, e: *draw.Emitter, it: eds.Browser.Item, x: f32, y: f32, clip: Rect) void {
    const t = &v.tok;
    const c = t.text_secondary;
    if (isPlace(it) and chipOf(it) != .sample) {
        e.rect(.{ .x = x + 1, .y = y, .w = 9, .h = 11 }, tk.withAlpha(c, 60), 1, clip);
        e.rect(.{ .x = x + 1, .y = y, .w = 9, .h = 2 }, c, 1, clip);
        return;
    }
    switch (it.section) {
        .device, .plugin => {
            e.rect(.{ .x = x, .y = y + 1, .w = 12, .h = 9 }, tk.withAlpha(c, 60), 1, clip);
            e.rect(.{ .x = x, .y = y + 1, .w = 12, .h = 2 }, c, 1, clip);
        },
        .sample, .sound => for ([_]f32{ 3, 7, 4, 9, 5, 2 }, 0..) |h, k| {
            e.rect(.{ .x = x + @as(f32, @floatFromInt(k)) * 2, .y = y + 6 - h / 2, .w = 1, .h = h }, c, 0, clip);
        },
        else => {
            e.rect(.{ .x = x, .y = y + 1, .w = 12, .h = 9 }, tk.withAlpha(c, 60), 1, clip);
            e.triangle(.{ .x = x + 4, .y = y + 3, .w = 4, .h = 5 }, c, clip);
        },
    }
}

// ------------------------------------------------------------------ input

fn go(v: *View, c: Cat) void {
    const s = &v.lv_br;
    if (c == .add_folder) return v.req(.browser_add_folder);
    if (c == s.cat and c != .folder) return;
    if (s.hist_n == s.hist.len) {
        std.mem.copyForwards(Cat, s.hist[0 .. s.hist.len - 1], s.hist[1..]);
        s.hist_n -= 1;
    }
    s.hist[s.hist_n] = s.cat;
    s.hist_n += 1;
    s.fwd_n = 0;
    s.cat = c;
    s.scroll = 0;
}

pub fn pointerDown(v: *View, h: Hit) void {
    const s = &v.lv_br;
    if (h.kind != .search) s.searching = false;
    switch (h.kind) {
        .back => if (s.hist_n > 0) {
            if (s.fwd_n < s.fwd.len) {
                s.fwd[s.fwd_n] = s.cat;
                s.fwd_n += 1;
            }
            s.hist_n -= 1;
            s.cat = s.hist[s.hist_n];
        },
        .fwd => if (s.fwd_n > 0) {
            s.fwd_n -= 1;
            if (s.hist_n < s.hist.len) {
                s.hist[s.hist_n] = s.cat;
                s.hist_n += 1;
            }
            s.cat = s.fwd[s.fwd_n];
        },
        .search => s.searching = true,
        .filter => s.filter_on = !s.filter_on,
        .view => {
            for (&v.ws.browser.open) |*o| o.* = true;
            s.open = if (s.open == 0) 0xffff_ffff else 0;
            av.say(v, "Browser: all folders {s}", .{if (s.open != 0) "expanded" else "collapsed"});
        },
        .cat => go(v, @enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))),
        .place => if (h.k < s.folders.items.len) {
            s.place = h.k;
            go(v, .folder);
        },
        .chip => s.chips ^= @as(u16, 1) << @intCast(@min(h.k, 15)),
        .fold => s.open ^= @as(u32, 1) << @intCast(@min(h.k, 31)),
        .group => if (h.k < s.grp_n) {
            const key = s.grp_keys[h.k];
            if (!s.open_dirs.remove(key)) s.open_dirs.put(v.gpa, key, {}) catch {};
        },
        .group_by => openMenu(v, .br_group, h),
        .sort => { // Live: a header click sorts by that column; again flips the order
            const c: Col = @enumFromInt(@min(h.k, 3));
            if (s.sort == c) s.desc = !s.desc else {
                s.sort = c;
                s.desc = false;
            }
        },
        .cols => openMenu(v, .br_cols, h),
        .tag_add => {
            const b = &v.ws.browser;
            if (b.sel == null) return av.say(v, "Select an item first", .{});
            openMenu(v, .br_tags, h);
        },
        .preview => {
            s.preview = !s.preview;
            if (!s.preview) v.req(.preview_stop);
        },
    }
}

fn openMenu(v: *View, kind: @import("live_ui.zig").Kind, h: Hit) void {
    const r = for (v.nodes.items) |n| switch (n.target) {
        .live_br => |x| if (x.kind == h.kind and x.k == h.k) break n.rect,
        else => {},
    } else Rect{ .x = v.pointer[0], .y = v.pointer[1] };
    @import("live_ui.zig").openMenu(v, kind, 0, r);
}

/// D156: group the plug-ins by format / maker / type (saved with the browser prefs).
pub fn setPlugGroup(v: *View, g: PlugGroup) void {
    v.lv_br.plug_group = g;
    v.lv_br.scroll = 0;
    av.say(v, "Plug-ins: {s}", .{g.label()});
}

/// Right-click on a Place: its menu (Remove from Sidebar, Re-index). True when handled.
pub fn rightClick(v: *View, h: Hit) bool {
    if (h.kind != .place or h.k >= v.lv_br.folders.items.len) return false;
    v.lv_br.menu_place = h.k;
    openMenu(v, .br_place, h);
    return true;
}

/// The items of the browser's choice menus (live_ui routes `.br_*` here).
pub fn buildChoice(v: *View, s: *ctx.State, kind: @import("live_ui.zig").Kind) void {
    const st = &v.lv_br;
    const top = ctx.nil;
    switch (kind) {
        .br_cols => for (col_labels, 0..) |lab, k| {
            const shown = k == 0 or st.cols & (@as(u8, 1) << @intCast(k)) != 0;
            _ = ctx.add(s, top, lab, .{ .live = @intCast(k) }, shown);
        },
        .br_tags => {
            const b = &v.ws.browser;
            const k = b.sel orelse return;
            if (k >= b.items.items.len) return;
            const id = itemId(b.items.items[k]);
            var buf: [32]u8 = undefined;
            for (0..n_coll) |ci| _ = ctx.add(s, top, std.fmt.bufPrint(&buf, "{s}  ({d})", .{ cat_labels.get(@enumFromInt(ci)), ci + 1 }) catch "", .{ .live = @intCast(ci) }, tagged(st, ci, id));
            _ = ctx.add(s, top, "No Collection  (0)", .{ .live = 100 }, null);
        },
        .br_group => for (std.enums.values(PlugGroup)) |pg| {
            _ = ctx.add(s, top, pg.label(), .{ .live = @intFromEnum(pg) }, st.plug_group == pg);
        },
        .br_place => {
            _ = ctx.add(s, top, "Remove from Sidebar", .{ .live = 0 }, null);
            _ = ctx.add(s, top, "Index Again", .{ .live = 1 }, null);
        },
        else => {},
    }
}

pub fn choose(v: *View, kind: @import("live_ui.zig").Kind, k: u16) void {
    const st = &v.lv_br;
    switch (kind) {
        .br_cols => if (k > 0 and k < 4) {
            st.cols ^= @as(u8, 1) << @intCast(k);
            if (st.cols & (@as(u8, 1) << @intCast(@intFromEnum(st.sort))) == 0 and st.sort != .name) st.sort = .name;
        },
        .br_tags => {
            const b = &v.ws.browser;
            const sel = b.sel orelse return;
            if (sel >= b.items.items.len) return;
            if (k == 100) return clearTags(v, b.items.items[sel]);
            toggleTag(v, b.items.items[sel], @intCast(@min(k, n_coll - 1)));
        },
        .br_group => setPlugGroup(v, @enumFromInt(@min(k, 2))),
        .br_place => switch (k) {
            0 => removeFolder(v, st.menu_place),
            else => st.folders_rev +%= 1, // the app indexes the folders again
        },
        else => {},
    }
}

/// Live: 1–7 put the selected item into that collection (again: out of it), 0 clears.
pub fn focusKey(v: *View, key: T.Key) bool {
    const b = &v.ws.browser;
    const coll: ?u8 = switch (key) {
        .digit1 => 0,
        .digit2 => 1,
        .digit3 => 2,
        .digit4 => 3,
        .digit5 => 4,
        .digit6 => 5,
        .digit7 => 6,
        .digit0 => 100,
        else => null,
    };
    if (coll) |c| {
        const k = b.sel orelse return true;
        if (k >= b.items.items.len) return true;
        if (c == 100) clearTags(v, b.items.items[k]) else toggleTag(v, b.items.items[k], c);
        return true;
    }
    // ↑ / ↓ walk the visible rows, → / ← open / close the folder (Places tree, "All")
    var rb: [1024]Row = undefined;
    var rs = rows(v, .{ .w = 100, .h = 100 }, 18, &rb);
    // only closed category folders ("All"): ↓ opens the first one, as → would
    if (key == .down and b.sel == null) if (for (rs) |r| {
        if (r.item != null) break false;
    } else rs.len > 0) if (rs[0].fold) |c| {
        v.lv_br.open |= @as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)));
        rs = rows(v, .{ .w = 100, .h = 100 }, 18, &rb);
    };
    var cur: ?usize = null;
    for (rs, 0..) |r, i| if (r.item != null and b.sel != null and r.item.? == b.sel.?) {
        cur = i;
    };
    switch (key) {
        .up, .down => {
            var i: isize = if (cur) |c| @intCast(c) else -1;
            while (true) {
                i += if (key == .down) 1 else -1;
                if (i < 0 or i >= rs.len) return true;
                if (rs[@intCast(i)].item) |it| {
                    b.sel = it;
                    selected(v, it);
                    return true;
                }
            }
        },
        .left, .right => {
            const c = cur orelse return true;
            const it = b.items.items[rs[c].item.?];
            if (it.is_dir and dirOpen(&v.lv_br, it.detail) != (key == .right)) toggleDir(v, it.detail);
            return true;
        },
        // Return loads the highlighted item as a double-click does: onto the selected track
        // (a folder opens or closes). Click-through test 2026-12-18: Return did nothing.
        .enter => {
            const c = cur orelse return true;
            const it = b.items.items[rs[c].item.?];
            if (it.is_dir) {
                toggleDir(v, it.detail);
            } else if (it.section == .track) {
                if (v.project) |p| _ = v.revealTrack(p, it.track);
            } else v.req(.{ .palette_run = .{ .section = it.section, .key = it.key, .track = v.sel_track } });
            return true;
        },
        else => return false,
    }
}

pub fn toggleTag(v: *View, it: eds.Browser.Item, coll: u8) void {
    const s = &v.lv_br;
    const id = itemId(it);
    for (s.tags.items, 0..) |t, i| if (t.coll == coll and t.id == id) {
        v.gpa.free(t.section);
        v.gpa.free(t.name);
        _ = s.tags.orderedRemove(i);
        return;
    };
    const sec = v.gpa.dupe(u8, if (isPlace(it)) "file" else @tagName(it.section)) catch return;
    const name = v.gpa.dupe(u8, if (isPlace(it)) it.detail else it.title) catch {
        v.gpa.free(sec);
        return;
    };
    s.tags.append(v.gpa, .{ .coll = coll, .id = id, .section = sec, .name = name }) catch {
        v.gpa.free(sec);
        v.gpa.free(name);
    };
}

fn clearTags(v: *View, it: eds.Browser.Item) void {
    const s = &v.lv_br;
    const id = itemId(it);
    var i: usize = 0;
    while (i < s.tags.items.len) {
        const t = s.tags.items[i];
        if (t.id == id) {
            v.gpa.free(t.section);
            v.gpa.free(t.name);
            _ = s.tags.orderedRemove(i);
        } else i += 1;
    }
}

// ------------------------------------------------------------------ Places

/// The user's Places folders (the app indexes them).
pub fn folders(v: *const View) []const []const u8 {
    return v.lv_br.folders.items;
}

/// Add Folder… answered (or MCP): add `path` under Places (once) and show it.
pub fn addFolder(v: *View, path_in: []const u8) void {
    const s = &v.lv_br;
    const path = std.mem.trimEnd(u8, path_in, "/");
    if (path.len == 0) return;
    for (s.folders.items, 0..) |f, i| if (std.mem.eql(u8, f, path)) {
        s.place = @intCast(i);
        return go(v, .folder);
    };
    const own = v.gpa.dupe(u8, path) catch return;
    s.folders.append(v.gpa, own) catch return v.gpa.free(own);
    s.folders_rev +%= 1;
    s.place = @intCast(s.folders.items.len - 1);
    go(v, .folder);
    av.say(v, "Places: added {s}", .{std.fs.path.basename(path)});
}

pub fn removeFolder(v: *View, i: u16) void {
    const s = &v.lv_br;
    if (i >= s.folders.items.len) return;
    const f = s.folders.orderedRemove(i);
    av.say(v, "Places: removed {s}", .{std.fs.path.basename(f)});
    v.gpa.free(f);
    s.folders_rev +%= 1;
    if (s.cat == .folder) {
        if (s.place == i) s.cat = .all else if (s.place > i) s.place -= 1;
    }
    // history entries pointing at folders may now name another one: drop them
    s.hist_n = 0;
    s.fwd_n = 0;
}

/// A row was selected (editors_ui): with Preview on, a sample plays (Live's preview).
pub fn selected(v: *View, k: u32) void {
    if (!v.lv_br.preview) return;
    const b = &v.ws.browser;
    if (k >= b.items.items.len) return;
    const it = b.items.items[k];
    if (it.is_dir) return;
    if (it.section == .sample or it.section == .sound) v.req(.{ .preview = .{ .key = it.key } });
}

pub fn typing(v: *const View) bool {
    return v.lv_br.searching;
}

/// ⌘F (Live): the browser takes the key focus and its search field starts a new search.
/// Click-through test 2026-12-18: the field said "Cmd+F" but nothing was bound to it.
pub fn focusSearch(v: *View) bool {
    if (!on(v)) return false;
    const t = av.tree(v);
    const i = for (t.nodes[0..t.n_nodes], 0..) |*n, k| {
        if (n.live and n.kind == .area and n.editor == .browser) break @as(u16, @intCast(k));
    } else return false;
    _ = av.apply(v, i, .focus) catch return false;
    v.lv_br.searching = true;
    v.lv_br.search_len = 0;
    v.lv_br.scroll = 0;
    return true;
}

pub fn keyDown(v: *View, k: T.Key) void {
    const s = &v.lv_br;
    switch (k) {
        .escape => {
            s.searching = false;
            s.search_len = 0;
        },
        .enter, .tab => s.searching = false,
        // ↓ leaves the field for the results (Live), highlighting the first one
        .down => {
            s.searching = false;
            v.ws.browser.sel = null;
            _ = focusKey(v, .down);
            return;
        },
        .backspace, .delete => {
            if (s.search_len > 0) s.search_len -= 1;
        },
        else => {},
    }
    s.scroll = 0;
}

pub fn text(v: *View, str: []const u8) void {
    const s = &v.lv_br;
    for (str) |ch| {
        if (ch < 0x20 or s.search_len >= s.search.len) continue;
        s.search[s.search_len] = ch;
        s.search_len += 1;
    }
    s.scroll = 0;
}

// ------------------------------------------------------------------ prefs (per user)

const PTag = struct { collection: []const u8, kind: []const u8, name: []const u8 };
const Prefs = struct {
    version: u32 = 1,
    collections: []const PTag = &.{},
    folders: []const []const u8 = &.{},
    columns: []const []const u8 = &.{},
    sort: []const u8 = "name",
    descending: bool = false,
    /// D156: "format", "maker" or "type".
    plugins_by: []const u8 = "format",
};

fn prefsKey(s: *const State) u64 {
    var h = std.hash.Wyhash.init(7);
    for (s.tags.items) |t| {
        h.update(std.mem.asBytes(&t.coll));
        h.update(std.mem.asBytes(&t.id));
    }
    for (s.folders.items) |f| {
        h.update(f);
        h.update("\x00");
    }
    h.update(std.mem.asBytes(&s.cols));
    h.update(std.mem.asBytes(&s.sort));
    h.update(std.mem.asBytes(&s.desc));
    h.update(std.mem.asBytes(&s.plug_group));
    return h.final();
}

/// The id a saved tag names (as `itemId` computes it for the live item).
fn savedId(kind: []const u8, name: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x3da3);
    if (std.mem.eql(u8, kind, "file")) {
        h.update("file:");
        h.update(name);
    } else {
        h.update(kind);
        h.update(":");
        h.update(name);
    }
    return h.final();
}

/// App start: read `<prefs_dir>/browser.zon` (collections, Places folders, columns).
pub fn loadPrefs(v: *View, prefs_dir: ?[]const u8) void {
    const s = &v.lv_br;
    const d = prefs_dir orelse return;
    s.prefs_path = std.fmt.allocPrint(v.gpa, "{s}/browser.zon", .{d}) catch return;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (av.readFileZ(a, s.prefs_path.?)) |src| {
        if (std.zon.parse.fromSliceAlloc(Prefs, a, src, null, .{ .ignore_unknown_fields = true })) |pf| {
            applyPrefs(v, pf);
        } else |_| std.log.warn("ui: {s} did not parse; browser collections start empty", .{s.prefs_path.?});
    } else |_| {}
    s.saved_key = prefsKey(s);
}

fn applyPrefs(v: *View, pf: Prefs) void {
    const s = &v.lv_br;
    for (pf.collections) |t| {
        const ci: u8 = for (0..n_coll) |k| {
            if (std.ascii.eqlIgnoreCase(t.collection, cat_labels.get(@enumFromInt(k)))) break @intCast(k);
        } else continue;
        const sec = v.gpa.dupe(u8, t.kind) catch continue;
        const name = v.gpa.dupe(u8, t.name) catch {
            v.gpa.free(sec);
            continue;
        };
        s.tags.append(v.gpa, .{ .coll = ci, .id = savedId(t.kind, t.name), .section = sec, .name = name }) catch {
            v.gpa.free(sec);
            v.gpa.free(name);
        };
    }
    for (pf.folders) |f| {
        const own = v.gpa.dupe(u8, f) catch continue;
        s.folders.append(v.gpa, own) catch v.gpa.free(own);
    }
    s.folders_rev +%= 1;
    for (pf.columns) |c| for (col_labels, 0..) |lab, k| if (k > 0 and std.ascii.eqlIgnoreCase(c, lab)) {
        s.cols |= @as(u8, 1) << @intCast(k);
    };
    for (col_labels, 0..) |lab, k| if (std.ascii.eqlIgnoreCase(pf.sort, lab)) {
        s.sort = @enumFromInt(k);
    };
    s.desc = pf.descending;
    for (std.enums.values(PlugGroup)) |pg| if (std.ascii.eqlIgnoreCase(pf.plugins_by, pg.id())) {
        s.plug_group = pg;
    };
}

/// Write `browser.zon` when the collections, folders or columns changed (once a second at most
/// unless `force`).
pub fn autosave(v: *View, force: bool) void {
    const s = &v.lv_br;
    const path = s.prefs_path orelse return;
    const key = prefsKey(s);
    if (key == s.saved_key) return;
    const now = core.rt.clockNs(8);
    if (!force and now -% s.saved_ns < std.time.ns_per_s) return;
    s.saved_ns = now;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tags: std.ArrayList(PTag) = .empty;
    for (s.tags.items) |t| tags.append(a, .{ .collection = cat_labels.get(@enumFromInt(t.coll)), .kind = t.section, .name = t.name }) catch return;
    var cols: std.ArrayList([]const u8) = .empty;
    for (col_labels, 0..) |lab, k| if (k > 0 and s.cols & (@as(u8, 1) << @intCast(k)) != 0) cols.append(a, lab) catch return;
    var fl: std.ArrayList([]const u8) = .empty;
    for (s.folders.items) |f| fl.append(a, f) catch return;
    const pf: Prefs = .{ .collections = tags.items, .folders = fl.items, .columns = cols.items, .sort = col_labels[@intFromEnum(s.sort)], .descending = s.desc, .plugins_by = s.plug_group.id() };
    var aw: std.Io.Writer.Allocating = .init(a);
    std.zon.stringify.serializeArbitraryDepth(pf, .{}, &aw.writer) catch return;
    av.writePrefsFile(a, path, aw.written()) catch |e| {
        std.log.warn("ui: browser prefs not saved: {t}", .{e});
        return;
    };
    s.saved_key = key;
}

// ------------------------------------------------------------------ MCP tree

const kind_names = std.EnumArray(Kind, []const u8).init(.{ .back = "Back", .fwd = "Forward", .search = "Search (Cmd+F)", .filter = "Filter", .view = "View options", .cat = "", .chip = "", .fold = "", .sort = "", .cols = "Column options", .tag_add = "Add tag", .preview = "Preview", .place = "", .group = "", .group_by = "Group plug-ins" });

pub fn treeId(buf: []u8, h: Hit) []const u8 {
    const F = std.fmt.bufPrint;
    return switch (h.kind) {
        .cat => F(buf, "browser.place.{s}", .{@tagName(@as(Cat, @enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))))}) catch "",
        .place => F(buf, "browser.place.folder.{d}", .{h.k}) catch "",
        .chip => F(buf, "browser.chip.{s}", .{@tagName(@as(Chip, @enumFromInt(@min(h.k, 10))))}) catch "",
        .fold => F(buf, "browser.folder.{s}", .{@tagName(@as(Cat, @enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))))}) catch "",
        .sort => F(buf, "browser.column.{s}", .{@tagName(@as(Col, @enumFromInt(@min(h.k, 3))))}) catch "",
        .group => F(buf, "browser.group.{d}", .{h.k}) catch "",
        .group_by => "browser.group_by",
        else => F(buf, "browser.{s}", .{@tagName(h.kind)}) catch "",
    };
}

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    const s = &v.lv_br;
    const b = &v.ws.browser;
    var idb: [96]u8 = undefined;
    var b1: [96]u8 = undefined;
    var vb: [1024]u8 = undefined;
    const F = std.fmt.bufPrint;
    for (v.nodes.items) |n| switch (n.target) {
        .live_br => |h| {
            const id = treeId(&idb, h);
            const name: []const u8 = switch (h.kind) {
                .cat, .fold => cat_labels.get(@enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))),
                .place => if (h.k < s.folders.items.len) std.fs.path.basename(s.folders.items[h.k]) else "",
                .chip => chip_labels[@min(h.k, 10)],
                .sort => col_labels[@min(h.k, 3)],
                .group => if (h.k < s.grp_n) s.grp_rows[h.k].label else "",
                else => kind_names.get(h.kind),
            };
            const checked: ?bool = switch (h.kind) {
                .cat => s.cat == @as(Cat, @enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))),
                .place => s.cat == .folder and s.place == h.k,
                .chip => s.chips & (@as(u16, 1) << @intCast(@min(h.k, 15))) != 0,
                .fold => s.open & (@as(u32, 1) << @intCast(@min(h.k, 31))) != 0,
                .filter => s.filter_on,
                .preview => s.preview,
                .sort => s.sort == @as(Col, @enumFromInt(@min(h.k, 3))),
                .group => h.k < s.grp_n and s.open_dirs.contains(s.grp_keys[h.k]),
                else => null,
            };
            const extra: []const u8 = if (checked) |c| (F(&b1, ",\"{s}\":{}", .{ if (h.kind == .fold or h.kind == .group) "expanded" else "checked", c }) catch "") else "";
            const value: []const u8 = switch (h.kind) {
                .search => blk: {
                    var sw: std.Io.Writer = .fixed(&vb);
                    sw.writeAll("{\"current\":") catch break :blk "";
                    View.jsonStrPub(&sw, s.search[0..s.search_len]) catch break :blk "";
                    sw.writeAll("}") catch break :blk "";
                    break :blk sw.buffered();
                },
                .place => blk: {
                    if (h.k >= s.folders.items.len) break :blk "";
                    var sw: std.Io.Writer = .fixed(&vb);
                    sw.writeAll("{\"path\":") catch break :blk "";
                    View.jsonStrPub(&sw, s.folders.items[h.k]) catch break :blk "";
                    sw.writeAll("}") catch break :blk "";
                    break :blk sw.buffered();
                },
                .sort => F(&vb, "{{\"descending\":{}}}", .{s.desc}) catch "",
                .group => if (h.k < s.grp_n) (F(&vb, "{{\"by\":\"{s}\",\"level\":{d},\"count\":{d}}}", .{ s.plug_group.id(), s.grp_rows[h.k].level, s.grp_rows[h.k].count }) catch "") else "",
                .group_by => F(&vb, "{{\"current\":\"{s}\"}}", .{s.plug_group.id()}) catch "",
                else => "",
            };
            try View.put(w, first, filter, .{ .id = id, .parent = "browser", .role = if (h.kind == .search) "textfield" else if (h.kind == .sort) "columnheader" else if (checked != null) "toggle" else "button", .name = name, .rect = n.rect, .visible = View.vis(n.rect, n.clip), .extra = extra, .value = value, .actions = if (h.kind == .place) "[\"click\",\"right_click\"]" else "[\"click\"]" });
        },
        .browser_row => |k| if (k < b.items.items.len) {
            const it = b.items.items[k];
            var sw: std.Io.Writer = .fixed(&vb);
            var tb: [16]u8 = undefined;
            sw.print("{{\"section\":\"{s}\",\"key\":{d},\"category\":\"{s}\",\"type\":", .{ @tagName(it.section), it.key, if (catOf(it)) |c| @tagName(c) else if (isPlace(it)) "place" else "project" }) catch {};
            View.jsonStrPub(&sw, typeText(it, &tb)) catch {};
            sw.print(",\"size\":{d},\"mtime\":{d},\"folder\":{}", .{ it.size, it.mtime_s, it.is_dir }) catch {};
            if (it.is_dir) sw.print(",\"expanded\":{}", .{dirOpen(s, it.detail)}) catch {};
            if (isPlace(it)) {
                sw.writeAll(",\"path\":") catch {};
                View.jsonStrPub(&sw, it.detail) catch {};
            }
            sw.writeAll(",\"collections\":[") catch {};
            var any = false;
            const iid = itemId(it);
            for (0..n_coll) |ci| if (tagged(s, ci, iid)) {
                sw.print("{s}\"{s}\"", .{ if (any) "," else "", cat_labels.get(@enumFromInt(ci)) }) catch {};
                any = true;
            };
            sw.writeAll("]}") catch {};
            try View.put(w, first, filter, .{ .id = F(&idb, "browser.item.{d}", .{k}) catch "", .parent = "browser", .role = "treeitem", .name = it.title, .rect = n.rect, .visible = View.vis(n.rect, n.clip), .extra = if (b.sel != null and b.sel.? == k) ",\"selected\":true" else "", .value = sw.buffered(), .actions = "[\"click\",\"double_click\",\"drag\"]" });
        },
        else => {},
    };
    var cb: [48]u8 = undefined;
    var cw: std.Io.Writer = .fixed(&cb);
    cw.writeAll("[\"Name\"") catch {};
    for (col_labels, 0..) |lab, k| if (k > 0 and s.cols & (@as(u8, 1) << @intCast(k)) != 0) cw.print(",\"{s}\"", .{lab}) catch {};
    cw.writeAll("]") catch {};
    try View.put(w, first, filter, .{ .id = "browser.status", .parent = "browser", .role = "status", .name = cat_labels.get(s.cat), .rect = .{}, .visible = false, .value = F(&vb, "{{\"category\":\"{s}\",\"items\":{d},\"chips\":{d},\"selected\":{d},\"sort\":\"{s}\",\"descending\":{},\"columns\":{s},\"tags\":{d},\"folders\":{d},\"place\":{d},\"plugins_by\":\"{s}\"}}", .{ @tagName(s.cat), count(v, s.cat), s.chips, @intFromBool(b.sel != null), @tagName(s.sort), s.desc, cw.buffered(), s.tags.items.len, s.folders.items.len, s.place, s.plug_group.id() }) catch "" });
}
