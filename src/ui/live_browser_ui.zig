//! D117: the browser of the Arrange + Session workspace, laid out as Live's (Live 12 manual,
//! "Managing Files and Sets" / the browser): a top bar (back / forward, search, filter switch,
//! view menu), a sidebar (Collections, Library, Places), the content-type chips, a Name column
//! (sortable, its "…" menu) with a tree of items, and a footer (tags of the selected item, the
//! preview switch, "n items selected").
//!
//! The items are the browser's own (editors_ui.Browser: ⌘K's local sources); this module only
//! sorts them into Live's categories. Rows keep `Target.browser_row`, so a click selects, a
//! double-click loads onto the selected track and a drag drops onto the arrangement as before.
//! What 3DAW has no source for yet (sound presets, MIDI effects, grooves, tunings, templates,
//! packs) shows an empty category that says so; Live's Max for Live entry is 3DAW's **Panels**
//! (the panel SDK, docs/PLUGIN_PANELS.md).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const av = @import("areas_view.zig");
const eds = @import("editors_ui.zig");

const View = vw.View;
const Rect = draw.Rect;

pub const Cat = enum(u8) {
    favorites,
    blue,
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
    add_folder,
};

pub const cat_labels = std.EnumArray(Cat, []const u8).init(.{
    .favorites = "Favorites",
    .blue = "Blue",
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
    .add_folder = "Add Folder\u{2026}",
});

/// Sidebar sections: (title, first category, last category).
pub const sections = [_]struct { title: []const u8, first: Cat, last: Cat }{
    .{ .title = "Collections", .first = .favorites, .last = .blue },
    .{ .title = "Library", .first = .all, .last = .templates },
    .{ .title = "Places", .first = .packs, .last = .add_folder },
};

pub const Chip = enum(u8) { device, groove, image, midi_clip, midi_file, midi_tool, preset, sample, set, tuning, video };
pub const chip_labels = [_][]const u8{ "Device", "Groove", "Image", "MIDI Clip", "MIDI File", "MIDI Tool", "Preset", "Sample", "Set", "Tuning", "Video" };

pub const State = struct {
    cat: Cat = .all,
    hist: [16]Cat = undefined,
    hist_n: u8 = 0,
    fwd: [16]Cat = undefined,
    fwd_n: u8 = 0,
    chips: u16 = 0,
    filter_on: bool = true,
    desc: bool = false,
    preview: bool = false,
    /// Collections (this session's tags): item keys tagged Favorites / Blue.
    tagged: [2][64]u64 = undefined,
    tagged_n: [2]u8 = .{ 0, 0 },
    search: [40]u8 = undefined,
    search_len: u8 = 0,
    searching: bool = false,
    /// In "All", which category folders are open.
    open: u32 = 0,
    scroll: f32 = 0,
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

/// The Library category of a browser item (Favorites / Blue are tags, Places are separate).
pub fn catOf(it: eds.Browser.Item) ?Cat {
    return switch (it.section) {
        .device => if (has(it.detail, &.{"instrument"}) or has(it.title, &.{ "sampler", "drum rack", "synth" })) .instruments else .audio_effects,
        .plugin => .plugins,
        .sample => .samples,
        .clip => .clips,
        .track => null,
        .action, .sound => null,
    };
}

fn tagged(s: *const State, slot: usize, key: u64) bool {
    return std.mem.indexOfScalar(u64, s.tagged[slot][0..s.tagged_n[slot]], key) != null;
}

/// Content type of an item, for the chips.
fn chipOf(it: eds.Browser.Item) ?Chip {
    return switch (it.section) {
        .device, .plugin => .device,
        .sample, .sound => .sample,
        .clip => .midi_clip,
        else => null,
    };
}

/// Does item `it` belong in category `c` (then: chips, search)?
pub fn shows(v: *const View, c: Cat, it: eds.Browser.Item) bool {
    const s = &v.lv_br;
    const in_cat = switch (c) {
        .favorites => tagged(s, 0, it.key),
        .blue => tagged(s, 1, it.key),
        .all => catOf(it) != null,
        .drums => it.section == .sample and has(it.title, &drum_words) or (it.section == .device and has(it.title, &.{"drum"})),
        .current_project => it.section == .track or it.section == .clip,
        .user_library => it.section == .sample,
        else => catOf(it) == c,
    };
    if (!in_cat) return false;
    if (s.filter_on and s.chips != 0) {
        const ch = chipOf(it) orelse return false;
        if (s.chips & (@as(u16, 1) << @as(u4, @intCast(@intFromEnum(ch)))) == 0) return false;
    }
    if (s.search_len > 0) {
        var b: [40]u8 = undefined;
        const q = lower(&b, s.search[0..s.search_len]);
        if (!has(it.title, &.{q})) return false;
    }
    return true;
}

/// What an empty category says.
pub fn emptyNote(c: Cat) []const u8 {
    return switch (c) {
        .favorites, .blue => "Tag an item: select it, then Add\u{2026} in the footer.",
        .sounds => "No instrument presets yet (3MAGIC presets load from the device).",
        .midi_effects => "No MIDI effect devices in 3DAW yet.",
        .modulators => "Modulators live on each device (A, then + Mod).",
        .panels => "Plug-in panels: docs/PLUGIN_PANELS.md (the panel SDK).",
        .grooves => "No groove model yet.",
        .tunings => "No tuning files yet.",
        .templates => "No set templates yet.",
        .packs => "No packs installed.",
        .add_folder => "Folders: drop audio files on the window (adding folders comes later).",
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

/// The Blue collection's swatch (3DAW's own blue; tags are UI colours, not track colours).
const blue: tk.Rgba = tk.rgba(64, 140, 255, 255);

fn hit(v: *View, kind: Kind, k: u16, r: Rect, clip: Rect) void {
    v.node(.{ .live_br = .{ .kind = kind, .k = k } }, r, clip);
}

pub const Kind = enum(u8) { back, fwd, search, filter, view, cat, chip, fold, sort, cols, tag_add, preview };
pub const Hit = struct { kind: Kind, k: u16 = 0 };

// ------------------------------------------------------------------ rows

pub const Row = struct { item: ?u32 = null, fold: ?Cat = null, y: f32, depth: u8 = 0 };

fn lessName(desc: bool, a: []const u8, b: []const u8) bool {
    const o = std.ascii.orderIgnoreCase(a, b);
    return if (desc) o == .gt else o == .lt;
}

/// The Name column's rows for the selected category: a flat sorted list, or in "All" one
/// folder per category with its items under it when open.
pub fn rows(v: *const View, list: Rect, rh: f32, out: []Row) []Row {
    const s = &v.lv_br;
    const b = &v.ws.browser;
    var n: usize = 0;
    var y = list.y + 2 - s.scroll;
    var idx: [1024]u32 = undefined;
    if (s.cat == .all and s.search_len == 0) {
        for ([_]Cat{ .instruments, .audio_effects, .plugins, .clips, .samples }) |c| {
            if (n == out.len) break;
            out[n] = .{ .fold = c, .y = y };
            n += 1;
            y += rh;
            if (s.open & (@as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)))) == 0) continue;
            const m = collect(v, c, &idx);
            for (idx[0..m]) |k| {
                if (n == out.len) break;
                out[n] = .{ .item = k, .y = y, .depth = 1 };
                n += 1;
                y += rh;
            }
        }
        return out[0..n];
    }
    _ = b;
    const m = collect(v, s.cat, &idx);
    for (idx[0..m]) |k| {
        if (n == out.len) break;
        out[n] = .{ .item = k, .y = y };
        n += 1;
        y += rh;
    }
    return out[0..n];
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
        fn lt(cx: @This(), a: u32, bb: u32) bool {
            return lessName(cx.desc, cx.items[a].title, cx.items[bb].title);
        }
    };
    std.mem.sort(u32, idx[0..m], Ctx{ .items = b.items.items, .desc = v.lv_br.desc }, Ctx.lt);
    return m;
}

fn count(v: *const View, c: Cat) usize {
    var n: usize = 0;
    for (v.ws.browser.items.items) |it| n += @intFromBool(shows(v, c, it));
    return n;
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
    for (sections, 0..) |sec, si| {
        if (si > 0) y += 8;
        e.text(.micro, sec.title, g.side.x + 6, y + 11, t.text_dim, g.side);
        y += rh;
        var c = @intFromEnum(sec.first);
        while (c <= @intFromEnum(sec.last)) : (c += 1) {
            const cat: Cat = @enumFromInt(c);
            const r = Rect{ .x = g.side.x, .y = y, .w = g.side.w, .h = rh };
            if (r.y + r.h > g.side.y + g.side.h) break; // a short browser: the rest scrolls off
            if (s.cat == cat) e.rect(r, tk.withAlpha(t.accent, 70), 0, g.side);
            switch (cat) { // Collections: a coloured tag square
                .favorites => e.rect(.{ .x = r.x + 8, .y = r.y + 5, .w = 7, .h = 7 }, t.state_record, 1, g.side),
                .blue => e.rect(.{ .x = r.x + 8, .y = r.y + 5, .w = 7, .h = 7 }, blue, 1, g.side),
                else => {},
            }
            vw.textFit(e, .xs_medium, cat_labels.get(cat), r.x + 20, r.y + 12.5, t.text_primary, r.w - 22, r.intersect(g.side));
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
    // Name column header
    e.rect(g.name, t.surface_raised, 0, body);
    e.text(.micro, "Name", g.name.x + 6, g.name.y + 12.5, t.text_secondary, g.name);
    const sort = Rect{ .x = g.name.x + g.name.w - 36, .y = g.name.y + 2, .w = 14, .h = 14 };
    e.text(.micro, if (s.desc) "\u{25bc}" else "\u{25b2}", sort.x + 3, sort.y + 10.5, t.text_dim, g.name);
    hit(v, .sort, 0, sort, g.name);
    const cols = Rect{ .x = g.name.x + g.name.w - 20, .y = g.name.y + 2, .w = 16, .h = 14 };
    e.rect(cols, t.surface_hover, 7, g.name);
    e.text(.micro, "\u{2026}", cols.x + 4, cols.y + 10, t.text_primary, g.name);
    hit(v, .cols, 0, cols, g.name);
    // rows
    const b = &v.ws.browser;
    var rb: [768]Row = undefined;
    const rs = rows(v, g.list, 18, &rb);
    for (rs) |row| {
        if (row.y + 18 < g.list.y or row.y > g.list.y + g.list.h) continue;
        const rr = Rect{ .x = g.list.x, .y = row.y, .w = g.list.w, .h = 18 };
        const indent: f32 = 6 + @as(f32, @floatFromInt(row.depth)) * 12;
        if (row.fold) |c| {
            const open = s.open & (@as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)))) != 0;
            foldTri(e, rr.x + indent, rr.y, open, t.text_dim, g.list);
            var lb: [48]u8 = undefined;
            const lab = std.fmt.bufPrint(&lb, "{s}  {d}", .{ cat_labels.get(c), count(v, c) }) catch "";
            vw.textFit(e, .xs_medium, lab, rr.x + indent + 12, rr.y + 12.5, t.text_secondary, rr.w - indent - 14, rr.intersect(g.list));
            hit(v, .fold, @intFromEnum(c), rr, g.list);
            continue;
        }
        const k = row.item.?;
        const it = b.items.items[k];
        if (b.sel != null and b.sel.? == k) e.rect(rr, tk.withAlpha(t.accent, 60), 0, g.list);
        icon(v, e, it, rr.x + indent + 10, rr.y + 4, g.list);
        vw.textFit(e, .xs_medium, it.title, rr.x + indent + 26, rr.y + 12.5, t.text_primary, rr.w - indent - 30, rr.intersect(g.list));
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
        const key = b.items.items[k].key;
        for (0..2) |slot| if (tagged(s, slot, key)) {
            const lab = if (slot == 0) "Favorites" else "Blue";
            const w = e.measure(.micro, lab) + 10;
            const r = Rect{ .x = tx, .y = g.tags.y + 3, .w = w, .h = 14 };
            v.button(e, r, lab, true, if (slot == 0) t.state_record else blue, g.tags);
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

fn foldTri(e: *draw.Emitter, x: f32, y: f32, open: bool, col: tk.Rgba, clip: Rect) void {
    if (open) {
        var k: f32 = 0;
        while (k < 3) : (k += 1) e.rect(.{ .x = x + k, .y = y + 7 + k, .w = 7 - 2 * k, .h = 1 }, col, 0, clip);
    } else e.triangle(.{ .x = x + 1, .y = y + 5, .w = 5, .h = 8 }, col, clip);
}

/// A small type icon: device (a box with a top bar), sample (a waveform), clip (a play box).
fn icon(v: *View, e: *draw.Emitter, it: eds.Browser.Item, x: f32, y: f32, clip: Rect) void {
    const t = &v.tok;
    const c = t.text_secondary;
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
    if (c == s.cat) return;
    if (c == .add_folder) return av.say(v, "{s}", .{emptyNote(.add_folder)});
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
        .chip => s.chips ^= @as(u16, 1) << @intCast(@min(h.k, 15)),
        .fold => s.open ^= @as(u32, 1) << @intCast(@min(h.k, 31)),
        .sort => s.desc = !s.desc,
        .cols => av.say(v, "Columns: Name (sorted {s}); more columns come with file metadata", .{if (s.desc) "Z\u{2013}A" else "A\u{2013}Z"}),
        .tag_add => {
            const b = &v.ws.browser;
            const k = b.sel orelse return av.say(v, "Select an item first", .{});
            if (k >= b.items.items.len) return;
            const key = b.items.items[k].key;
            // Add… tags Favorites; a second Add… moves it to Blue; a third removes the tag
            if (untag(s, 0, key)) {
                tag(s, 1, key);
            } else if (!untag(s, 1, key)) tag(s, 0, key);
        },
        .preview => {
            s.preview = !s.preview;
            if (!s.preview) v.req(.preview_stop);
        },
    }
}

fn tag(s: *State, slot: usize, key: u64) void {
    if (s.tagged_n[slot] == s.tagged[slot].len) return;
    s.tagged[slot][s.tagged_n[slot]] = key;
    s.tagged_n[slot] += 1;
}

fn untag(s: *State, slot: usize, key: u64) bool {
    const n = s.tagged_n[slot];
    const k = std.mem.indexOfScalar(u64, s.tagged[slot][0..n], key) orelse return false;
    s.tagged[slot][k] = s.tagged[slot][n - 1];
    s.tagged_n[slot] -= 1;
    return true;
}

/// A row was selected (editors_ui): with Preview on, a sample plays (Live's preview).
pub fn selected(v: *View, k: u32) void {
    if (!v.lv_br.preview) return;
    const b = &v.ws.browser;
    if (k >= b.items.items.len) return;
    const it = b.items.items[k];
    if (it.section == .sample or it.section == .sound) v.req(.{ .preview = .{ .key = it.key } });
}

pub fn typing(v: *const View) bool {
    return v.lv_br.searching;
}

pub fn keyDown(v: *View, k: T.Key) void {
    const s = &v.lv_br;
    switch (k) {
        .escape => {
            s.searching = false;
            s.search_len = 0;
        },
        .enter, .tab => s.searching = false,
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

// ------------------------------------------------------------------ MCP tree

const kind_names = std.EnumArray(Kind, []const u8).init(.{ .back = "Back", .fwd = "Forward", .search = "Search (Cmd+F)", .filter = "Filter", .view = "View options", .cat = "", .chip = "", .fold = "", .sort = "Sort by name", .cols = "Column options", .tag_add = "Add tag", .preview = "Preview" });

pub fn treeId(buf: []u8, h: Hit) []const u8 {
    const F = std.fmt.bufPrint;
    return switch (h.kind) {
        .cat => F(buf, "browser.place.{s}", .{@tagName(@as(Cat, @enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))))}) catch "",
        .chip => F(buf, "browser.chip.{s}", .{@tagName(@as(Chip, @enumFromInt(@min(h.k, 10))))}) catch "",
        .fold => F(buf, "browser.folder.{s}", .{@tagName(@as(Cat, @enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))))}) catch "",
        else => F(buf, "browser.{s}", .{@tagName(h.kind)}) catch "",
    };
}

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    const s = &v.lv_br;
    const b = &v.ws.browser;
    var idb: [96]u8 = undefined;
    var b1: [96]u8 = undefined;
    var vb: [160]u8 = undefined;
    const F = std.fmt.bufPrint;
    for (v.nodes.items) |n| switch (n.target) {
        .live_br => |h| {
            const id = treeId(&idb, h);
            const name: []const u8 = switch (h.kind) {
                .cat, .fold => cat_labels.get(@enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))),
                .chip => chip_labels[@min(h.k, 10)],
                else => kind_names.get(h.kind),
            };
            const checked: ?bool = switch (h.kind) {
                .cat => s.cat == @as(Cat, @enumFromInt(@min(h.k, @intFromEnum(Cat.add_folder)))),
                .chip => s.chips & (@as(u16, 1) << @intCast(@min(h.k, 15))) != 0,
                .fold => s.open & (@as(u32, 1) << @intCast(@min(h.k, 31))) != 0,
                .filter => s.filter_on,
                .preview => s.preview,
                .sort => s.desc,
                else => null,
            };
            const extra: []const u8 = if (checked) |c| (F(&b1, ",\"{s}\":{}", .{ if (h.kind == .fold) "expanded" else "checked", c }) catch "") else "";
            const value: []const u8 = if (h.kind == .search) blk: {
                var sw: std.Io.Writer = .fixed(&vb);
                sw.writeAll("{\"current\":") catch break :blk "";
                View.jsonStrPub(&sw, s.search[0..s.search_len]) catch break :blk "";
                sw.writeAll("}") catch break :blk "";
                break :blk sw.buffered();
            } else "";
            try View.put(w, first, filter, .{ .id = id, .parent = "browser", .role = if (h.kind == .search) "textfield" else if (checked != null) "toggle" else "button", .name = name, .rect = n.rect, .visible = View.vis(n.rect, n.clip), .extra = extra, .value = value, .actions = "[\"click\"]" });
        },
        .browser_row => |k| if (k < b.items.items.len) {
            const it = b.items.items[k];
            try View.put(w, first, filter, .{ .id = F(&idb, "browser.item.{d}", .{k}) catch "", .parent = "browser", .role = "treeitem", .name = it.title, .rect = n.rect, .visible = View.vis(n.rect, n.clip), .extra = if (b.sel != null and b.sel.? == k) ",\"selected\":true" else "", .value = F(&vb, "{{\"section\":\"{s}\",\"key\":{d},\"category\":\"{s}\"}}", .{ @tagName(it.section), it.key, if (catOf(it)) |c| @tagName(c) else "project" }) catch "", .actions = "[\"click\",\"double_click\",\"drag\"]" });
        },
        else => {},
    };
    try View.put(w, first, filter, .{ .id = "browser.status", .parent = "browser", .role = "status", .name = cat_labels.get(s.cat), .rect = .{}, .visible = false, .value = F(&vb, "{{\"category\":\"{s}\",\"items\":{d},\"chips\":{d},\"selected\":{d}}}", .{ @tagName(s.cat), count(v, s.cat), s.chips, @intFromBool(b.sel != null) }) catch "" });
}
