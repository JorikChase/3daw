//! D53 panel files for MCP (`panel_get` / `panel_set` / `panel_suggest`).
//!
//! Files: `<project>/panels/<uid>.zon` (project override, synced with the project) wins over
//! `~/Library/Application Support/3DAW/panels/<uid>.zon` (user). `panel_set` validates the text
//! with `std.zon` against the v1 schema below (errors carry line:column) before writing.
//! Validation is the UI's own (`ui.panels.Store.set` → same parser, same "line:col: message"),
//! so MCP and the hot-reloading renderer agree; the v1 schema here mirrors `ui.panels` for tests.
const std = @import("std");
const core = @import("core");
const plugins = @import("plugins");
const ui = @import("ui");

const Io = std.Io;

// ---- schema v1 (same as the UI's)
pub const Knob = struct { param: u32, label: []const u8 = "" };
pub const Xy = struct { x: u32, y: u32, label: []const u8 = "" };
pub const Adsr = struct { attack: u32, decay: u32, sustain: u32, release: u32, label: []const u8 = "" };
pub const Meter = struct { param: u32, label: []const u8 = "" };
pub const Label = struct { text: []const u8 };
pub const Group = struct { title: []const u8 = "", widgets: []const Widget };
pub const Spacer = struct { w: f32 = 12 };
pub const Widget = union(enum) {
    knob: Knob,
    slider: Knob,
    toggle: Knob,
    menu: Knob,
    xy: Xy,
    curve: Adsr,
    meter: Meter,
    label: Label,
    group: Group,
    spacer: Spacer,
};
pub const Section = struct { title: []const u8 = "", widgets: []const Widget };
pub const Panel = struct {
    plugin: []const u8,
    version: u32 = 1,
    size: [2]f32 = .{ 640, 320 },
    sections: []const Section,
};

pub const Scope = enum { user, project };

/// File name for a plugin uid: `<uid>.zon` (the UI's `Store` reads the uid back from the stem,
/// so the uid is kept as is; only '/' is not allowed in a file name).
pub fn fileName(buf: []u8, uid: []const u8) ![]const u8 {
    if (uid.len == 0 or uid.len + 4 > buf.len or std.mem.indexOfScalar(u8, uid, '/') != null) return error.BadUid;
    @memcpy(buf[0..uid.len], uid);
    @memcpy(buf[uid.len..][0..4], ".zon");
    return buf[0 .. uid.len + 4];
}

pub fn userDir(buf: []u8, override: ?[]const u8) ![]const u8 {
    if (override) |o| return o;
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return error.NoHome;
    return std.fmt.bufPrint(buf, "{s}/Library/Application Support/3DAW/panels", .{home});
}

pub const Validation = union(enum) {
    ok: void,
    /// "line:col: message" lines.
    err: []const u8,
};

/// Parse `src` as a v1 panel. On failure returns the diagnostics text (allocated in `a`).
pub fn validate(a: std.mem.Allocator, src: []const u8, uid: []const u8) !Validation {
    const z = try a.dupeZ(u8, src);
    // the renderer's own parser + error format
    var store = ui.panels.Store.init(std.heap.page_allocator);
    defer store.deinit();
    try store.set(uid, z);
    const msg = store.errorOf(uid);
    if (msg.len > 0) return .{ .err = try a.dupe(u8, msg) };
    const panel = store.get(uid) orelse return .{ .err = try a.dupe(u8, "1:1: not a panel") };
    if (!std.mem.eql(u8, panel.plugin, uid)) return .{ .err = try std.fmt.allocPrint(a, "1:1: .plugin = \"{s}\" does not match uid \"{s}\"", .{ panel.plugin, uid }) };
    if (!(panel.size[0] >= 80 and panel.size[0] <= 4000 and panel.size[1] >= 60 and panel.size[1] <= 4000)) return .{ .err = try a.dupe(u8, "1:1: .size must be 80..4000 × 60..4000 pt") };
    return .ok;
}

pub const Found = struct { text: []const u8, scope: Scope, path: []const u8 };

/// Project override first, then the user's file. Null if neither exists.
pub fn get(a: std.mem.Allocator, io: Io, project_dir: []const u8, user_override: ?[]const u8, uid: []const u8) !?Found {
    var nb: [256]u8 = undefined;
    const name = try fileName(&nb, uid);
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    const candidates = [_]struct { Scope, []const u8 }{
        .{ .project, try std.fmt.allocPrint(a, "{s}/panels/{s}", .{ project_dir, name }) },
        .{ .user, try std.fmt.allocPrint(a, "{s}/{s}", .{ try userDir(&ub, user_override), name }) },
    };
    for (candidates) |c| {
        const text = Io.Dir.cwd().readFileAlloc(io, c[1], a, .limited(1 << 20)) catch continue;
        return .{ .text = text, .scope = c[0], .path = c[1] };
    }
    return null;
}

/// Validate then write. Returns the path written, or the validation error text.
pub fn set(a: std.mem.Allocator, io: Io, project_dir: []const u8, user_override: ?[]const u8, uid: []const u8, src: []const u8, scope: Scope) !union(enum) { path: []const u8, err: []const u8 } {
    switch (try validate(a, src, uid)) {
        .err => |e| return .{ .err = e },
        .ok => {},
    }
    var nb: [256]u8 = undefined;
    const name = try fileName(&nb, uid);
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    const dir = switch (scope) {
        .project => try std.fmt.allocPrint(a, "{s}/panels", .{project_dir}),
        .user => try a.dupe(u8, try userDir(&ub, user_override)),
    };
    try Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = src });
    return .{ .path = path };
}

/// Group key of a parameter name: the text before the first separator or digit run
/// ("Filter 1 Cutoff" → "Filter", "Osc A: Level" → "Osc A", "amp_env_attack" → "amp").
pub fn groupKey(name: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, name, ':')) |c| return std.mem.trim(u8, name[0..c], " ");
    var i: usize = 0;
    while (i < name.len) : (i += 1) {
        const ch = name[i];
        if (ch == ' ' or ch == '_' or ch == '-' or ch == '.' or std.ascii.isDigit(ch)) break;
    }
    const k = std.mem.trim(u8, name[0..i], " ");
    return if (k.len == 0) "Other" else k;
}

/// `panel_suggest`: params grouped by name prefix (JSON) + a starter ZON with a section per group.
pub fn suggest(a: std.mem.Allocator, uid: []const u8, ps: []const plugins.Param, s: *std.json.Stringify) !void {
    const G = struct { key: []const u8, items: std.ArrayList(plugins.Param) };
    var groups: std.ArrayList(G) = .empty;
    for (ps) |p| {
        const k = groupKey(p.name);
        const g = for (groups.items) |*x| {
            if (std.ascii.eqlIgnoreCase(x.key, k)) break x;
        } else blk: {
            try groups.append(a, .{ .key = k, .items = .empty });
            break :blk &groups.items[groups.items.len - 1];
        };
        try g.items.append(a, p);
    }
    var zon: Io.Writer.Allocating = .init(a);
    const w = &zon.writer;
    try w.print(".{{\n    .plugin = \"{s}\",\n    .version = 1,\n    .size = .{{ 640, 320 }},\n    .sections = .{{\n", .{uid});
    for (groups.items) |g| {
        try w.print("        .{{ .title = \"{s}\", .widgets = .{{\n", .{g.key});
        for (g.items.items) |p| {
            const kind: []const u8 = if (p.steps == 1) "toggle" else if (p.steps > 1 and p.steps <= 16) "menu" else "knob";
            try w.print("            .{{ .{s} = .{{ .param = {d}, .label = \"{s}\" }} }},\n", .{ kind, p.id, p.name });
        }
        try w.writeAll("        } },\n");
    }
    try w.writeAll("    },\n}\n");

    try s.beginObject();
    try s.objectField("uid");
    try s.write(uid);
    try s.objectField("groups");
    try s.beginArray();
    for (groups.items) |g| {
        try s.beginObject();
        try s.objectField("name");
        try s.write(g.key);
        try s.objectField("params");
        try s.beginArray();
        for (g.items.items) |p| try s.write(.{ .id = p.id, .name = p.name, .min = p.min, .max = p.max, .default = p.default, .steps = p.steps, .value = p.value });
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("zon");
    try s.write(zon.written());
    try s.endObject();
}

const testing = std.testing;

test "panels: validate with line numbers, set/get with project override, suggest groups" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    const user = try std.fmt.allocPrint(a, "{s}/user", .{base});
    const proj = try std.fmt.allocPrint(a, "{s}/P.3daw", .{base});

    const good =
        \\.{
        \\    .plugin = "com.3daw.test.delay-gain",
        \\    .sections = .{ .{ .title = "Main", .widgets = .{ .{ .knob = .{ .param = 1, .label = "Gain" } } } } },
        \\}
    ;
    const bad =
        \\.{
        \\    .plugin = "com.3daw.test.delay-gain",
        \\    .sections = .{ .{ .title = "Main", .widgets = .{
        \\        .{ .dial = .{ .param = 1 } },
        \\    } } },
        \\}
    ;
    const uid = "com.3daw.test.delay-gain";
    try testing.expect((try validate(a, good, uid)) == .ok);
    const v = try validate(a, bad, uid);
    try testing.expect(v == .err);
    try testing.expect(std.mem.startsWith(u8, v.err, "4:")); // the line of the unknown widget
    try testing.expect((try validate(a, good, "other.uid")) == .err);

    try testing.expect(try get(a, io, proj, user, uid) == null);
    const w1 = try set(a, io, proj, user, uid, good, .user);
    try testing.expect(w1 == .path);
    try testing.expectEqual(Scope.user, (try get(a, io, proj, user, uid)).?.scope);
    _ = try set(a, io, proj, user, uid, good, .project);
    try testing.expectEqual(Scope.project, (try get(a, io, proj, user, uid)).?.scope);
    try testing.expect((try set(a, io, proj, user, uid, bad, .user)) == .err);

    try testing.expectEqualStrings("Filter", groupKey("Filter 1 Cutoff"));
    try testing.expectEqualStrings("Osc A", groupKey("Osc A: Level"));
    try testing.expectEqualStrings("amp", groupKey("amp_env_attack"));
    const ps = [_]plugins.Param{ .{ .id = 1, .name = "Filter Cutoff" }, .{ .id = 2, .name = "Filter Res" }, .{ .id = 3, .name = "Bypass", .steps = 1 } };
    var aw: Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    try suggest(a, uid, &ps, &s);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, aw.written(), .{});
    try testing.expectEqual(@as(usize, 2), parsed.object.get("groups").?.array.items.len);
    // the starter ZON is itself a valid panel
    try testing.expect((try validate(a, parsed.object.get("zon").?.string, uid)) == .ok);
}
