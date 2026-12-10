//! Command line panel: parse `tool_name key=value ...` into an MCP tool call, autocomplete tool
//! and argument names, and keep a history. Pure (no app state): the panel feeds it text and the
//! tool list, the app runs the call in-process.
//!
//! Syntax (one line):
//!   tool_name                          no arguments
//!   tool_name {"json": "object"}       the arguments as one JSON object
//!   tool_name a=1 b=-2.5 c=true d=null e="two words" f=bare g=[1,2] h={"x":1}
//! Values: JSON literals (numbers, true/false/null, quoted strings, arrays, objects) pass through;
//! anything else is a string. `help` / `?` list tools; `help tool` shows its arguments.
const std = @import("std");

pub const Parsed = struct {
    tool: []const u8,
    /// a JSON object, allocated
    args_json: []u8,
};

pub const Error = error{ Empty, BadName, BadArgument, UnterminatedString, OutOfMemory };

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-';
}

pub fn parse(a: std.mem.Allocator, line_in: []const u8) Error!Parsed {
    const line = std.mem.trim(u8, line_in, " \t\r\n");
    if (line.len == 0) return error.Empty;
    var i: usize = 0;
    while (i < line.len and isNameChar(line[i])) i += 1;
    if (i == 0) return error.BadName;
    const tool = line[0..i];
    var rest = std.mem.trim(u8, line[i..], " \t");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (rest.len > 0 and rest[0] == '{') {
        // one JSON object: validated so the error is ours, not a confusing tool error
        if (!(std.json.validate(a, rest) catch false)) return error.BadArgument;
        try out.appendSlice(a, rest);
        return .{ .tool = tool, .args_json = try out.toOwnedSlice(a) };
    }
    try out.append(a, '{');
    var first = true;
    while (rest.len > 0) {
        var k: usize = 0;
        while (k < rest.len and isNameChar(rest[k])) k += 1;
        if (k == 0 or k >= rest.len or rest[k] != '=') return error.BadArgument;
        const key = rest[0..k];
        rest = rest[k + 1 ..];
        const v = try valueEnd(rest);
        const raw = rest[0..v];
        rest = std.mem.trimStart(u8, rest[v..], " \t");
        if (!first) try out.append(a, ',');
        first = false;
        try appendJsonString(a, &out, key);
        try out.append(a, ':');
        try appendValue(a, &out, raw);
    }
    try out.append(a, '}');
    return .{ .tool = tool, .args_json = try out.toOwnedSlice(a) };
}

fn appendJsonString(a: std.mem.Allocator, out: *std.ArrayList(u8), str: []const u8) Error!void {
    const enc = std.json.Stringify.valueAlloc(a, str, .{}) catch return error.OutOfMemory;
    defer a.free(enc);
    try out.appendSlice(a, enc);
}

/// Length of the next value: a quoted string, a bracketed JSON value, or up to whitespace.
fn valueEnd(s: []const u8) Error!usize {
    if (s.len == 0) return 0;
    if (s[0] == '"') {
        var j: usize = 1;
        while (j < s.len) : (j += 1) {
            if (s[j] == '\\') {
                j += 1;
                continue;
            }
            if (s[j] == '"') return j + 1;
        }
        return error.UnterminatedString;
    }
    if (s[0] == '[' or s[0] == '{') {
        var depth: i32 = 0;
        var in_str = false;
        var j: usize = 0;
        while (j < s.len) : (j += 1) {
            const c = s[j];
            if (in_str) {
                if (c == '\\') j += 1 else if (c == '"') in_str = false;
                continue;
            }
            switch (c) {
                '"' => in_str = true,
                '[', '{' => depth += 1,
                ']', '}' => {
                    depth -= 1;
                    if (depth == 0) return j + 1;
                },
                else => {},
            }
        }
        return error.BadArgument;
    }
    var j: usize = 0;
    while (j < s.len and s[j] != ' ' and s[j] != '\t') j += 1;
    return j;
}

fn isJsonLiteral(raw: []const u8) bool {
    if (raw.len == 0) return false;
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "null")) return true;
    if (raw[0] == '"' or raw[0] == '[' or raw[0] == '{') return true;
    _ = std.fmt.parseFloat(f64, raw) catch return false;
    return raw[0] == '-' or std.ascii.isDigit(raw[0]); // not "inf"/"nan"
}

fn appendValue(a: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) Error!void {
    if (isJsonLiteral(raw)) {
        if (!(std.json.validate(a, raw) catch false)) return error.BadArgument;
        return out.appendSlice(a, raw);
    }
    try appendJsonString(a, out, raw);
}

// ------------------------------------------------------------------ autocomplete

pub const Tool = struct { name: []const u8, args: []const []const u8 = &.{} };

/// Completions for the word under the caret (the end of `line`): tool names while the first word
/// is typed, then `name=` for the tool's arguments not used yet. Writes up to `out.len`; returns
/// the count. The common prefix of all hits is what Tab inserts.
pub fn complete(tools: []const Tool, line: []const u8, out: [][]const u8) usize {
    const sp = std.mem.indexOfScalar(u8, line, ' ');
    var n: usize = 0;
    if (sp == null) {
        for (tools) |t| if (std.mem.startsWith(u8, t.name, line)) {
            if (n == out.len) break;
            out[n] = t.name;
            n += 1;
        };
        return n;
    }
    const name = line[0..sp.?];
    const tool = for (tools) |t| {
        if (std.mem.eql(u8, t.name, name)) break t;
    } else return 0;
    const last_sp = std.mem.lastIndexOfScalar(u8, line, ' ').?;
    const word = line[last_sp + 1 ..];
    if (std.mem.indexOfScalar(u8, word, '=') != null) return 0; // typing a value
    for (tool.args) |arg| {
        if (!std.mem.startsWith(u8, arg, word)) continue;
        // skip arguments already given
        var used = false;
        var it = std.mem.tokenizeScalar(u8, line[sp.?..], ' ');
        while (it.next()) |tok| if (std.mem.startsWith(u8, tok, arg) and tok.len > arg.len and tok[arg.len] == '=') {
            used = true;
        };
        if (used) continue;
        if (n == out.len) break;
        out[n] = arg;
        n += 1;
    }
    return n;
}

pub fn commonPrefix(hits: []const []const u8) []const u8 {
    if (hits.len == 0) return "";
    var len = hits[0].len;
    for (hits[1..]) |h| {
        var j: usize = 0;
        while (j < len and j < h.len and h[j] == hits[0][j]) j += 1;
        len = j;
    }
    return hits[0][0..len];
}

// ------------------------------------------------------------------ history

pub const History = struct {
    pub const cap = 64;
    lines: [cap][256]u8 = undefined,
    lens: [cap]u16 = [_]u16{0} ** cap,
    n: usize = 0,
    head: usize = 0,
    /// browsing position (0 = not browsing, 1 = newest)
    pos: usize = 0,

    pub fn push(h: *History, line: []const u8) void {
        if (line.len == 0) return;
        if (h.n > 0 and std.mem.eql(u8, h.get(1).?, line)) { // no duplicate of the last
            h.pos = 0;
            return;
        }
        const slot = h.head;
        const l = @min(line.len, 256);
        @memcpy(h.lines[slot][0..l], line[0..l]);
        h.lens[slot] = @intCast(l);
        h.head = (h.head + 1) % cap;
        h.n = @min(h.n + 1, cap);
        h.pos = 0;
    }

    /// i = 1 newest .. n oldest
    pub fn get(h: *const History, i: usize) ?[]const u8 {
        if (i == 0 or i > h.n) return null;
        const slot = (h.head + cap - i) % cap;
        return h.lines[slot][0..h.lens[slot]];
    }

    pub fn up(h: *History) ?[]const u8 {
        if (h.pos < h.n) h.pos += 1;
        return h.get(h.pos);
    }

    pub fn down(h: *History) ?[]const u8 {
        if (h.pos > 0) h.pos -= 1;
        return if (h.pos == 0) "" else h.get(h.pos);
    }
};

// ------------------------------------------------------------------ tests

fn expectParse(line: []const u8, tool: []const u8, json: []const u8) !void {
    const a = std.testing.allocator;
    const p = try parse(a, line);
    defer a.free(p.args_json);
    try std.testing.expectEqualStrings(tool, p.tool);
    try std.testing.expectEqualStrings(json, p.args_json);
}

test "parse" {
    try expectParse("status_get", "status_get", "{}");
    try expectParse("  transport_locate tick=705600 ", "transport_locate", "{\"tick\":705600}");
    try expectParse("track_add name=\"Lead vox\" color=16711680", "track_add", "{\"name\":\"Lead vox\",\"color\":16711680}");
    try expectParse("ui_theme_set id=console", "ui_theme_set", "{\"id\":\"console\"}");
    try expectParse("track_set_mute track=3 on=true", "track_set_mute", "{\"track\":3,\"on\":true}");
    try expectParse("track_set_gain track=3 db=-6.5", "track_set_gain", "{\"track\":3,\"db\":-6.5}");
    try expectParse("auto_points_add lane=4 points=[{\"tick\":0,\"value\":0.5}]", "auto_points_add", "{\"lane\":4,\"points\":[{\"tick\":0,\"value\":0.5}]}");
    try expectParse("ui_drag {\"from\":\"a\",\"to\":{\"x\":1,\"y\":2}}", "ui_drag", "{\"from\":\"a\",\"to\":{\"x\":1,\"y\":2}}");
    try expectParse("ui_type text=\"say \\\"hi\\\"\"", "ui_type", "{\"text\":\"say \\\"hi\\\"\"}");
    try expectParse("x v=nan", "x", "{\"v\":\"nan\"}"); // not a JSON number: a string
}

test "parse errors" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.Empty, parse(a, "   "));
    try std.testing.expectError(error.BadName, parse(a, "=x"));
    try std.testing.expectError(error.BadArgument, parse(a, "tool novalue"));
    try std.testing.expectError(error.UnterminatedString, parse(a, "tool a=\"open"));
    try std.testing.expectError(error.BadArgument, parse(a, "tool {not json"));
    try std.testing.expectError(error.BadArgument, parse(a, "tool a=[1,2"));
}

test "complete" {
    const tools = [_]Tool{
        .{ .name = "track_add", .args = &.{ "name", "color", "kind" } },
        .{ .name = "track_set_mute", .args = &.{ "track", "on" } },
        .{ .name = "transport_play" },
    };
    var out: [8][]const u8 = undefined;
    var n = complete(&tools, "tra", &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("tra", commonPrefix(out[0..n]));
    n = complete(&tools, "track_", &out);
    try std.testing.expectEqualStrings("track_", commonPrefix(out[0..n]));
    n = complete(&tools, "track_set", &out);
    try std.testing.expectEqualStrings("track_set_mute", out[0]);
    n = complete(&tools, "track_add name=x ", &out);
    try std.testing.expectEqual(@as(usize, 2), n); // color, kind (name is used)
    n = complete(&tools, "track_add co", &out);
    try std.testing.expectEqualStrings("color", out[0]);
    try std.testing.expectEqual(@as(usize, 0), complete(&tools, "nope ", &out));
}

test "history" {
    var h: History = .{};
    h.push("a");
    h.push("b");
    h.push("b");
    try std.testing.expectEqual(@as(usize, 2), h.n);
    try std.testing.expectEqualStrings("b", h.up().?);
    try std.testing.expectEqualStrings("a", h.up().?);
    try std.testing.expectEqualStrings("a", h.up().?); // stays at the oldest
    try std.testing.expectEqualStrings("b", h.down().?);
    try std.testing.expectEqualStrings("", h.down().?);
}
