//! Developer panels as area editors (Layouts › Tools): Inspector, Command line, System log.
//! Each has an inline Share strip (note + Share, no popup: D112) that files a ticket through the
//! app (scrubbed of the home path and user name, ticket API at 3die). Pure UI: the app runs MCP
//! calls, patches the theme, tails the log and sends tickets (T.Request.dt_*), and reports back
//! through `cmdOutput`, `shareResult`, `logFeed`, `setTools`.
//!
//! MCP ids: devtools.inspector.{pick,unpin,open,id,role,bounds,states,source,excerpt},
//! devtools.token.<name>.{value,minus,plus}, devtools.tokens.{apply,reset,save},
//! devtools.cmd.{input,run,output,complete.<k>}, devtools.log.{search,level.<l>,cat.<c>,lines,line.<k>},
//! devtools.<panel>.share.{note,send,status}.
const std = @import("std");
const draw = @import("../draw.zig");
const tk = @import("../tokens.zig");
const T = @import("../types.zig");
const vw = @import("../view.zig");
const wg = @import("../layout/widgets.zig");
pub const cmdline = @import("cmdline.zig");
pub const logfilter = @import("logfilter.zig");
pub const srcmap = @import("srcmap.zig");
pub const scrub = @import("scrub.zig");
pub const report = @import("report.zig"); // D157

const View = vw.View;
const Rect = draw.Rect;

pub const Panel = T.DtPanel;

pub const Field = enum(u8) { none, cmd, log_search, note_inspector, note_cmd, note_log, token, report, report_key };

pub const Btn = enum(u8) {
    pick,
    unpin,
    open_source,
    run,
    complete,
    tok_apply,
    tok_reset,
    tok_save,
    share_inspector,
    share_cmd,
    share_log,
    lvl_debug,
    lvl_info,
    lvl_warn,
    lvl_err,
    cat_all,
    cat_audio,
    cat_dropout,
    cat_timing,
    cat_plugin,
    clear_cmd,
    shot_inspector,
    shot_cmd,
    shot_log,
    tab_element,
    tab_tokens,
    // D157 report strip
    rep_panel,
    rep_window,
    rep_shot,
    rep_send,
    rep_cancel,
    rep_key_toggle,
    rep_key_save,
};

pub fn Buf(comptime n: usize) type {
    return struct {
        b: [n]u8 = undefined,
        len: usize = 0,
        pub fn s(x: *const @This()) []const u8 {
            return x.b[0..x.len];
        }
        pub fn set(x: *@This(), str: []const u8) void {
            x.len = @min(n, str.len);
            @memcpy(x.b[0..x.len], str[0..x.len]);
        }
        pub fn append(x: *@This(), str: []const u8) void {
            for (str) |c| {
                if (x.len == n) return;
                x.b[x.len] = c;
                x.len += 1;
            }
        }
        pub fn back(x: *@This(), all: bool) void {
            if (all) {
                x.len = 0;
                return;
            }
            if (x.len == 0) return;
            x.len -= 1;
            while (x.len > 0 and (x.b[x.len] & 0xc0) == 0x80) x.len -= 1;
        }
    };
}

/// One UI-tree node, copied (the tree is rebuilt every frame).
pub const NodeInfo = struct {
    id: Buf(160) = .{},
    role: Buf(32) = .{},
    name: Buf(80) = .{},
    states: Buf(240) = .{},
    bounds: [4]f32 = .{ 0, 0, 0, 0 },
    set: bool = false,
};

/// Tokens the Inspector edits live (theme patch keys; see theme.applyFile). Sizes and fonts are
/// locked per look (theme.lockLayout), so only colours and corner radii are live.
pub const Tok = struct { key: []const u8, group: enum { color, radius } };
pub const tokens = [_]Tok{
    .{ .key = "accent", .group = .color },          .{ .key = "bg.app", .group = .color },
    .{ .key = "surface.panel", .group = .color },   .{ .key = "surface.raised", .group = .color },
    .{ .key = "text.primary", .group = .color },    .{ .key = "text.secondary", .group = .color },
    .{ .key = "line.divider", .group = .color },    .{ .key = "state.play", .group = .color },
    .{ .key = "state.record", .group = .color },    .{ .key = "automation", .group = .color },
    .{ .key = "sm", .group = .radius },             .{ .key = "md", .group = .radius },
};

pub fn tokenValue(t: *const tk.Tokens, i: usize, buf: []u8) []const u8 {
    const k = tokens[i].key;
    if (tokens[i].group == .radius)
        return std.fmt.bufPrint(buf, "{d}", .{if (std.mem.eql(u8, k, "sm")) t.radius_sm else t.radius_md}) catch "";
    const c: tk.Rgba = if (std.mem.eql(u8, k, "accent")) t.accent else if (std.mem.eql(u8, k, "bg.app")) t.bg_app else if (std.mem.eql(u8, k, "surface.panel")) t.surface_panel else if (std.mem.eql(u8, k, "surface.raised")) t.surface_raised else if (std.mem.eql(u8, k, "text.primary")) t.text_primary else if (std.mem.eql(u8, k, "text.secondary")) t.text_secondary else if (std.mem.eql(u8, k, "line.divider")) t.line_divider else if (std.mem.eql(u8, k, "state.play")) t.state_play else if (std.mem.eql(u8, k, "state.record")) t.state_record else t.automation;
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ c & 0xff, (c >> 8) & 0xff, (c >> 16) & 0xff }) catch "";
}

pub const ShareState = struct {
    note: Buf(400) = .{},
    /// D98: everything on by default; the screenshot can be unticked (it is pixels: not scrubbable)
    screenshot: bool = true,
    status: Buf(160) = .{},
    ok: ?bool = null,
    sending: bool = false,
};

pub const State = struct {
    focus: Field = .none,
    // inspector
    picking: bool = false,
    hover: NodeInfo = .{},
    pinned: NodeInfo = .{},
    /// Inspector tabs: the element (info + source) or the live tokens
    tokens_tab: bool = false,
    pick_at: [2]f32 = .{ -9, -9 },
    pick_serial: u64 = 0,
    tok_sel: usize = 0,
    tok_edit: Buf(16) = .{},
    /// live patch: per token, the edited value (empty = untouched)
    patch: [tokens.len]Buf(16) = [_]Buf(16){.{}} ** tokens.len,
    tok_msg: Buf(120) = .{},
    // command line
    cmd: Buf(256) = .{},
    hist: cmdline.History = .{},
    out: logfilter.Ring(160, 240) = .{},
    tools: []const cmdline.Tool = &.{},
    hits: [8][]const u8 = undefined,
    n_hits: usize = 0,
    // system log
    log: logfilter.Ring(1024, 240) = .{},
    search: Buf(64) = .{},
    filter_min: logfilter.Level = .info,
    filter_cat: ?logfilter.Category = null,
    // share strips
    share: [3]ShareState = [_]ShareState{.{}} ** 3,
    /// D157: the "Report an issue…" strip.
    report: report.State = .{},
};

fn st(v: *View) *State {
    return &v.dt;
}

// ------------------------------------------------------------------ app -> view

pub fn setTools(v: *View, tools: []const cmdline.Tool) void {
    st(v).tools = tools;
}

/// A command's result (or an error), shown under the command line; one line per text line.
pub fn cmdOutput(v: *View, txt: []const u8) void {
    var it = std.mem.splitScalar(u8, txt, '\n');
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) {
        if (n == 60) {
            st(v).out.push("  … (cut; the full result is in the ticket when shared)");
            break;
        }
        st(v).out.push(l);
    }
}

pub fn logFeed(v: *View, bytes: []const u8) void {
    st(v).log.feed(bytes);
}

pub fn shareResult(v: *View, panel: Panel, ok: bool, msg: []const u8) void {
    const s = &st(v).share[@intFromEnum(panel)];
    s.sending = false;
    s.ok = ok;
    s.status.set(msg);
    if (ok) s.note.len = 0;
}

pub fn tokenMessage(v: *View, msg: []const u8) void {
    st(v).tok_msg.set(msg);
}

// ------------------------------------------------------------------ input

pub fn hasFocus(v: *const View) bool {
    return v.dt.focus != .none;
}

pub fn text(v: *View, str: []const u8) void {
    const s = st(v);
    switch (s.focus) {
        .none => {},
        .cmd => {
            s.cmd.append(str);
            refreshHits(v);
        },
        .log_search => s.search.append(str),
        .note_inspector => s.share[0].note.append(str),
        .note_cmd => s.share[1].note.append(str),
        .note_log => s.share[2].note.append(str),
        .token => s.tok_edit.append(str),
        .report => s.report.note.append(str),
        .report_key => for (str) |ch| {
            if (ch <= 0x20 or ch == 0x7f) continue; // keys have no whitespace; pasted newlines drop
            s.report.key_input.append(&.{ch});
        },
    }
}

/// Keys while a devtools field has focus. True = used.
pub fn key(v: *View, k: T.Key, mods: T.Mods) bool {
    const s = st(v);
    if (k == .escape) {
        if (s.focus == .report_key) {
            s.report.key_open = false;
            s.focus = .report;
            return true;
        }
        if (s.focus == .report) report.close(v); // D157: Esc cancels the report
        s.focus = .none;
        if (s.picking) s.picking = false;
        return true;
    }
    switch (s.focus) {
        .none => return false,
        .cmd => switch (k) {
            .enter => runCmd(v),
            .tab => completeCmd(v),
            .up => if (s.hist.up()) |l| s.cmd.set(l),
            .down => if (s.hist.down()) |l| s.cmd.set(l),
            .backspace, .delete => {
                s.cmd.back(mods.cmd or mods.alt);
                refreshHits(v);
            },
            else => {},
        },
        .token => switch (k) {
            .enter => applyTokenEdit(v),
            .backspace, .delete => s.tok_edit.back(mods.cmd),
            else => {},
        },
        .report => switch (k) {
            .enter => if (mods.cmd) report.send(v) else text(v, "\n"),
            .backspace, .delete => s.report.note.back(mods.cmd),
            else => {},
        },
        .report_key => switch (k) {
            .enter => report.saveKey(v),
            .backspace, .delete => s.report.key_input.back(mods.cmd or mods.alt),
            else => {},
        },
        else => switch (k) {
            .enter => if (mods.cmd) share(v, focusPanel(s.focus)) else text(v, "\n"),
            .backspace, .delete => if (s.focus == .log_search) s.search.back(mods.cmd) else s.share[@intFromEnum(focusPanel(s.focus))].note.back(mods.cmd),
            else => {},
        },
    }
    return true;
}

fn focusPanel(f: Field) Panel {
    return switch (f) {
        .note_cmd, .cmd => .cmdline,
        .note_log, .log_search => .syslog,
        else => .inspector,
    };
}

fn refreshHits(v: *View) void {
    const s = st(v);
    s.n_hits = cmdline.complete(s.tools, s.cmd.s(), &s.hits);
}

fn completeCmd(v: *View) void {
    const s = st(v);
    refreshHits(v);
    if (s.n_hits == 0) return;
    const pre = cmdline.commonPrefix(s.hits[0..s.n_hits]);
    const line = s.cmd.s();
    const sp = std.mem.lastIndexOfScalar(u8, line, ' ');
    const word_start = if (sp) |i| i + 1 else 0;
    const typed = line.len - word_start;
    if (pre.len > typed) s.cmd.append(pre[typed..]);
    if (s.n_hits == 1) s.cmd.append(if (sp == null) " " else "=");
    refreshHits(v);
}

fn arena(v: *View) std.mem.Allocator {
    return v.arenas[v.arena_in].allocator();
}

fn runCmd(v: *View) void {
    const s = st(v);
    const line = std.mem.trim(u8, s.cmd.s(), " ");
    if (line.len == 0) return;
    s.hist.push(line);
    var b: [300]u8 = undefined;
    s.out.push(std.fmt.bufPrint(&b, "> {s}", .{line}) catch "> …");
    if (std.mem.eql(u8, line, "help") or std.mem.eql(u8, line, "?")) {
        var n: usize = 0;
        var row: [240]u8 = undefined;
        var rl: usize = 0;
        for (s.tools) |t| {
            if (rl + t.name.len + 2 > row.len) {
                s.out.push(row[0..rl]);
                rl = 0;
            }
            @memcpy(row[rl..][0..t.name.len], t.name);
            rl += t.name.len;
            row[rl] = ' ';
            row[rl + 1] = ' ';
            rl += 2;
            n += 1;
        }
        if (rl > 0) s.out.push(row[0..rl]);
        s.out.push(std.fmt.bufPrint(&b, "{d} tools. Tab completes names and arguments; ↑/↓ history.", .{n}) catch "");
    } else if (cmdline.parse(arena(v), line)) |p| {
        v.req(.{ .dt_call = .{ .tool = arena(v).dupe(u8, p.tool) catch return, .args_json = p.args_json } });
    } else |e| {
        s.out.push(std.fmt.bufPrint(&b, "  parse error: {s} (syntax: tool key=value … or tool {{json}})", .{@errorName(e)}) catch "  parse error");
    }
    s.cmd.len = 0;
    s.n_hits = 0;
}

fn panelContent(v: *View, panel: Panel) []const u8 {
    const s = st(v);
    var w: std.Io.Writer.Allocating = .init(arena(v));
    const o = &w.writer;
    switch (panel) {
        .inspector => {
            const n = if (s.pinned.set) &s.pinned else &s.hover;
            o.print("element: {s}\nrole: {s}\nname: {s}\nbounds: {d:.0} {d:.0} {d:.0} {d:.0}\nstates: {s}\nlook: {s}\n", .{ n.id.s(), n.role.s(), n.name.s(), n.bounds[0], n.bounds[1], n.bounds[2], n.bounds[3], n.states.s(), v.tok.look.id.slice() }) catch {};
            if (srcmap.lookup(n.id.s())) |e| o.print("source: {s}:{d}\n{s}", .{ e.file, e.line, e.excerpt }) catch {};
            var any = false;
            for (s.patch, 0..) |p, i| if (p.len > 0) {
                if (!any) o.writeAll("live token edits:\n") catch {};
                any = true;
                o.print("  {s} = {s}\n", .{ tokens[i].key, p.s() }) catch {};
            };
        },
        .cmdline => for (0..s.out.n) |i| o.print("{s}\n", .{s.out.get(i)}) catch {},
        .syslog => {
            var idx: [400]u32 = undefined;
            const n = s.log.select(curFilter(v), &idx);
            o.print("filter: level>={s} category={s} search=\"{s}\"\n", .{ s.filter_min.label(), if (s.filter_cat) |c| c.label() else "all", s.search.s() }) catch {};
            for (idx[0..n]) |i| o.print("{s}\n", .{s.log.get(i)}) catch {};
        },
    }
    return w.written();
}

fn share(v: *View, panel: Panel) void {
    const sh = &st(v).share[@intFromEnum(panel)];
    if (sh.sending) return;
    sh.sending = true;
    sh.ok = null;
    sh.status.set("Sending… (home path and user name removed first)");
    v.req(.{ .dt_share = .{ .panel = panel, .note = arena(v).dupe(u8, sh.note.s()) catch return, .content = panelContent(v, panel), .screenshot = sh.screenshot } });
}

fn curFilter(v: *const View) logfilter.Filter {
    return .{ .min = v.dt.filter_min, .cat = v.dt.filter_cat, .query = v.dt.search.s() };
}

fn patchJson(v: *View) []const u8 {
    const s = st(v);
    var w: std.Io.Writer.Allocating = .init(arena(v));
    const o = &w.writer;
    o.writeAll("{\"color\":{") catch {};
    var first = true;
    for (s.patch, 0..) |p, i| if (p.len > 0 and tokens[i].group == .color) {
        o.print("{s}\"{s}\":\"{s}\"", .{ if (first) "" else ",", tokens[i].key, p.s() }) catch {};
        first = false;
    };
    o.writeAll("},\"radius\":{") catch {};
    first = true;
    for (s.patch, 0..) |p, i| if (p.len > 0 and tokens[i].group == .radius) {
        o.print("{s}\"{s}\":{s}", .{ if (first) "" else ",", tokens[i].key, p.s() }) catch {};
        first = false;
    };
    o.writeAll("}}") catch {};
    return w.written();
}

/// The value typed for the selected token: "#rrggbb" (or "rrggbb") for colours, a number for radii.
pub fn validTokenValue(i: usize, val: []const u8) bool {
    if (tokens[i].group == .radius) {
        const x = std.fmt.parseFloat(f32, val) catch return false;
        return x >= 0 and x <= 40;
    }
    const h = if (val.len > 0 and val[0] == '#') val[1..] else val;
    if (h.len != 6 and h.len != 8) return false;
    for (h) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn applyTokenEdit(v: *View) void {
    const s = st(v);
    const val = std.mem.trim(u8, s.tok_edit.s(), " ");
    if (!validTokenValue(s.tok_sel, val)) {
        s.tok_msg.set(if (tokens[s.tok_sel].group == .radius) "A radius is a number 0-40." else "A colour is #rrggbb.");
        return;
    }
    var b: [16]u8 = undefined;
    const norm = if (tokens[s.tok_sel].group == .color and val[0] != '#') (std.fmt.bufPrint(&b, "#{s}", .{val}) catch val) else val;
    s.patch[s.tok_sel].set(norm);
    s.focus = .none;
    v.req(.{ .dt_theme = .{ .json = patchJson(v), .save = false } });
    s.tok_msg.set("Applied live (this look only, until reset or saved).");
}

/// Brightness / size nudge for the token row `i` (± buttons).
fn nudge(v: *View, i: usize, dir: f32) void {
    const s = st(v);
    var b: [16]u8 = undefined;
    const cur = if (s.patch[i].len > 0) s.patch[i].s() else tokenValue(&v.tok, i, &b);
    var out: [16]u8 = undefined;
    const next = if (tokens[i].group == .radius)
        std.fmt.bufPrint(&out, "{d}", .{std.math.clamp((std.fmt.parseFloat(f32, cur) catch 2) + dir, 0, 40)}) catch return
    else blk: {
        const c = tk.parseHex(cur);
        const f = 1 + 0.12 * dir;
        const ch = struct {
            fn g(x: u32, k: f32) u8 {
                return @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(x & 0xff)) * k + @as(f32, if (k > 1) 6 else 0), 0, 255));
            }
        }.g;
        break :blk std.fmt.bufPrint(&out, "#{x:0>2}{x:0>2}{x:0>2}", .{ ch(c, f), ch(c >> 8, f), ch(c >> 16, f) }) catch return;
    };
    s.patch[i].set(next);
    s.tok_sel = i;
    v.req(.{ .dt_theme = .{ .json = patchJson(v), .save = false } });
}

pub fn pointerDown(v: *View, target: vw.Target) void {
    const s = st(v);
    switch (target) {
        .dt_field => |f| {
            s.focus = @enumFromInt(f);
            if (s.focus == .cmd) refreshHits(v);
        },
        .dt_token => |packed_i| {
            const i: usize = packed_i & 0xff;
            const op = packed_i >> 8; // 0 = select/edit, 1 = minus, 2 = plus
            if (i >= tokens.len) return;
            s.tokens_tab = true;
            switch (op) {
                1 => nudge(v, i, -1),
                2 => nudge(v, i, 1),
                else => {
                    s.tok_sel = i;
                    var b: [16]u8 = undefined;
                    s.tok_edit.set(if (s.patch[i].len > 0) s.patch[i].s() else tokenValue(&v.tok, i, &b));
                    s.focus = .token;
                },
            }
        },
        .dt_hit => |k| if (k < s.n_hits) {
            const line = s.cmd.s();
            const sp = std.mem.lastIndexOfScalar(u8, line, ' ');
            s.cmd.len = if (sp) |p| p + 1 else 0;
            s.cmd.append(s.hits[k]);
            s.cmd.append(if (sp == null) " " else "=");
            s.focus = .cmd;
            refreshHits(v);
        },
        .dt_btn => |b| switch (@as(Btn, @enumFromInt(b))) {
            .pick => {
                s.picking = !s.picking;
                s.focus = .none;
            },
            .unpin => s.pinned = .{},
            .open_source => {
                const n = if (s.pinned.set) &s.pinned else &s.hover;
                if (srcmap.lookup(n.id.s())) |e| v.req(.{ .dt_open_source = .{ .file = e.file, .line = e.line } });
            },
            .run => runCmd(v),
            .complete => completeCmd(v),
            .clear_cmd => s.out = .{},
            .tab_element => s.tokens_tab = false,
            .tab_tokens => s.tokens_tab = true,
            .shot_inspector => s.share[0].screenshot = !s.share[0].screenshot,
            .shot_cmd => s.share[1].screenshot = !s.share[1].screenshot,
            .shot_log => s.share[2].screenshot = !s.share[2].screenshot,
            .tok_apply => {
                if (s.focus == .token) applyTokenEdit(v) else v.req(.{ .dt_theme = .{ .json = patchJson(v), .save = false } });
            },
            .tok_reset => {
                for (&s.patch) |*p| p.len = 0;
                v.req(.{ .dt_theme = .{ .json = "{}", .save = false } });
                s.tok_msg.set("Back to the look's own values.");
            },
            .tok_save => v.req(.{ .dt_theme = .{ .json = patchJson(v), .save = true } }),
            .share_inspector => share(v, .inspector),
            .share_cmd => share(v, .cmdline),
            .share_log => share(v, .syslog),
            .lvl_debug => s.filter_min = .debug,
            .lvl_info => s.filter_min = .info,
            .lvl_warn => s.filter_min = .warn,
            .lvl_err => s.filter_min = .err,
            .cat_all => s.filter_cat = null,
            .cat_audio => s.filter_cat = .audio,
            .cat_dropout => s.filter_cat = .dropout,
            .cat_timing => s.filter_cat = .timing,
            .cat_plugin => s.filter_cat = .plugin,
            .rep_panel, .rep_window, .rep_shot, .rep_send, .rep_cancel, .rep_key_toggle, .rep_key_save => |rb| report.button(v, rb),
        },
        else => {},
    }
}

/// A click while picking (anywhere outside the devtools panels) pins the hovered element and is
/// not passed on. True = consumed.
pub fn pickClick(v: *View, target: vw.Target) bool {
    const s = st(v);
    if (!s.picking) return false;
    switch (target) {
        .dt_field, .dt_btn, .dt_token, .dt_hit => return false,
        else => {},
    }
    if (s.hover.set) s.pinned = s.hover;
    s.picking = false;
    return true;
}

// ------------------------------------------------------------------ picking

fn copyNode(n: *NodeInfo, obj: std.json.ObjectMap, a: std.mem.Allocator) void {
    n.* = .{ .set = true };
    if (obj.get("id")) |x| if (x == .string) n.id.set(x.string);
    if (obj.get("role")) |x| if (x == .string) n.role.set(x.string);
    if (obj.get("name")) |x| if (x == .string) n.name.set(x.string);
    if (obj.get("bounds")) |b| if (b == .array and b.array.items.len == 4) {
        for (b.array.items, 0..) |x, i| n.bounds[i] = switch (x) {
            .float => |f| @floatCast(f),
            .integer => |k| @floatFromInt(k),
            else => 0,
        };
    };
    if (obj.get("states")) |x| {
        const enc = std.json.Stringify.valueAlloc(a, x, .{}) catch return;
        n.states.set(enc);
    }
}

/// The smallest visible tree node under `pt` (deepest wins ties), excluding the devtools panels
/// themselves. Pure, for tests: `tree_json` is ui_get_tree's JSON.
pub fn pickFrom(a: std.mem.Allocator, tree_json: []const u8, pt: [2]f32, out: *NodeInfo) bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, tree_json, .{}) catch return false;
    if (parsed != .object) return false;
    const nodes_v = parsed.object.get("nodes") orelse return false;
    if (nodes_v != .array) return false;
    var best: ?std.json.ObjectMap = null;
    var best_area: f32 = std.math.floatMax(f32);
    for (nodes_v.array.items) |nv| {
        if (nv != .object) continue;
        const o = nv.object;
        const id = (o.get("id") orelse continue).string;
        if (std.mem.startsWith(u8, id, "devtools") or std.mem.eql(u8, id, "app")) continue;
        if (o.get("states")) |sv| if (sv == .object) if (sv.object.get("visible")) |vis| if (vis == .bool and !vis.bool) continue;
        const b = o.get("bounds") orelse continue;
        if (b != .array or b.array.items.len != 4) continue;
        var r: [4]f32 = undefined;
        for (b.array.items, 0..) |x, i| r[i] = switch (x) {
            .float => |f| @floatCast(f),
            .integer => |k| @floatFromInt(k),
            else => 0,
        };
        if (r[2] <= 0 or r[3] <= 0) continue;
        if (pt[0] < r[0] or pt[1] < r[1] or pt[0] >= r[0] + r[2] or pt[1] >= r[1] + r[3]) continue;
        const area = r[2] * r[3];
        if (area <= best_area) {
            best_area = area;
            best = o;
        }
    }
    const o = best orelse return false;
    copyNode(out, o, a);
    return true;
}

/// While picking: re-resolve the element under the pointer when the pointer moved. Called after
/// a frame is emitted (the tree is current). The pointer over a devtools area does not change it.
pub fn updatePick(v: *View, p: anytype, inside_devtools: bool) void {
    const s = st(v);
    if (!s.picking or inside_devtools) return;
    if (s.pick_at[0] == v.pointer[0] and s.pick_at[1] == v.pointer[1] and s.hover.set) return;
    s.pick_at = v.pointer;
    const a = arena(v);
    var w: std.Io.Writer.Allocating = .init(a);
    v.writeTree(&w.writer, p, .{ .visible_only = true }) catch return;
    var n: NodeInfo = .{};
    if (pickFrom(a, w.written(), v.pointer, &n)) s.hover = n;
}

/// Outline of the hovered (picking) or pinned element, over everything.
pub fn emitOutline(v: *View, e: *draw.Emitter, full: Rect) void {
    const s = &v.dt;
    const t = &v.tok;
    const n = if (s.picking and s.hover.set) &s.hover else if (s.pinned.set and inspectorShown(v)) &s.pinned else return;
    const r = Rect{ .x = n.bounds[0], .y = n.bounds[1], .w = n.bounds[2], .h = n.bounds[3] };
    const c = if (s.picking) t.accent else t.state_play;
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1.5 }, c, 0, full);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1.5, .w = r.w, .h = 1.5 }, c, 0, full);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1.5, .h = r.h }, c, 0, full);
    e.rect(.{ .x = r.x + r.w - 1.5, .y = r.y, .w = 1.5, .h = r.h }, c, 0, full);
    e.rect(r, tk.withAlpha(c, 28), 0, full);
    // id tag above (or inside, at the top edge)
    var b: [200]u8 = undefined;
    const tag = std.fmt.bufPrint(&b, "{s}  {d:.0}×{d:.0}", .{ n.id.s(), r.w, r.h }) catch n.id.s();
    const tw = e.measure(.micro, tag) + 10;
    const ty = if (r.y > 18) r.y - 16 else r.y + 2;
    const tx = std.math.clamp(r.x, 0, @max(0, full.w - tw));
    e.rect(.{ .x = tx, .y = ty, .w = tw, .h = 14 }, c, 3, full);
    e.text(.micro, tag, tx + 5, ty + 10.5, tk.parseHex("#101010"), full);
}

pub var inspector_visible: bool = false; // set by the frame that draws an Inspector area

fn inspectorShown(v: *const View) bool {
    _ = v;
    return inspector_visible;
}

// ------------------------------------------------------------------ drawing

const FieldCtx = struct { v: *const View, f: Field, placeholder: []const u8, multiline: bool };

fn fieldText(v: *const View, f: Field) []const u8 {
    const s = &v.dt;
    return switch (f) {
        .none => "",
        .cmd => s.cmd.s(),
        .log_search => s.search.s(),
        .note_inspector => s.share[0].note.s(),
        .note_cmd => s.share[1].note.s(),
        .note_log => s.share[2].note.s(),
        .token => s.tok_edit.s(),
        .report => s.report.note.s(),
        .report_key => s.report.key_input.s(),
    };
}

fn drawField(ctx: ?*const anyopaque, e: *draw.Emitter, f: Rect, _: Rect) void {
    const c: *const FieldCtx = @ptrCast(@alignCast(ctx));
    const v = c.v;
    const t = &v.tok;
    const focused = v.dt.focus == c.f;
    e.rect(f, tk.withAlpha(t.surface_inset, 220), t.radius_sm, f);
    if (focused) {
        e.rect(.{ .x = f.x, .y = f.y + f.h - 1.5, .w = f.w, .h = 1.5 }, t.accent, 0, f);
    }
    const s = fieldText(v, c.f);
    if (s.len == 0 and !focused) {
        e.text(.micro, c.placeholder, f.x + 6, f.y + f.h / 2 + 4, t.text_dim, f);
        return;
    }
    // last line only (notes are short; the whole note goes in the ticket)
    const last = if (std.mem.lastIndexOfScalar(u8, s, '\n')) |i| s[i + 1 ..] else s;
    const per: usize = @max(1, @as(usize, @intFromFloat((f.w - 16) / (t.font_micro * 0.6))));
    const tail = if (last.len > per) last[last.len - per ..] else last;
    const face: draw.Face = if (c.f == .cmd) .xs_medium else .micro;
    e.text(face, tail, f.x + 6, f.y + f.h / 2 + 4, t.text_primary, f);
    if (focused) e.rect(.{ .x = f.x + 7 + e.measure(face, tail), .y = f.y + 4, .w = 1.5, .h = f.h - 8 }, t.accent, 0, f);
}

fn fieldBox(k: *vw.LK, v: *View, id: []const u8, f: Field, placeholder: []const u8, w: f32) void {
    const val = blk: {
        var aw: std.Io.Writer.Allocating = .init(k.arena.allocator());
        aw.writer.writeAll("{\"current\":") catch {};
        std.json.Stringify.value(fieldText(v, f), .{}, &aw.writer) catch {};
        aw.writer.writeAll("}") catch {};
        break :blk aw.written();
    };
    k.leaf(.{ .id = id, .tag = .{ .dt_field = @intFromEnum(f) }, .role = "textfield", .name = placeholder, .states = k.fmt(",\"focused\":{}", .{v.dt.focus == f}), .value = val, .actions = "[\"click\",\"type\"]", .w = if (w > 0) .fixed else .grow, .wv = w, .h = .fixed, .hv = 22, .custom = drawField, .custom_ctx = k.keep(FieldCtx, .{ .v = v, .f = f, .placeholder = placeholder, .multiline = false }) });
}

fn btn(k: *vw.LK, t: *const tk.Tokens, id: []const u8, b: Btn, label: []const u8, on: bool, w: f32) void {
    wg.button(k, t, vw.LK.Opts{ .id = id, .tag = .{ .dt_btn = @intFromEnum(b) }, .role = "button", .name = label, .states = k.fmt(",\"checked\":{}", .{on}), .actions = "[\"click\"]", .w = .fixed, .wv = w, .h = .fixed, .hv = 20 }, label, on, t.accent);
}

fn textRow(k: *vw.LK, t: *const tk.Tokens, s: []const u8, col: tk.Rgba) void {
    _ = t;
    k.box(.{ .w = .grow, .h = .fixed, .hv = 15, .cross = .center });
    k.text(s, .{ .face = .micro, .color = col });
    k.end();
}

fn shareStrip(k: *vw.LK, v: *View, panel: Panel) void {
    const t = &v.tok;
    const pn = @tagName(panel);
    const sh = &v.dt.share[@intFromEnum(panel)];
    const note_field: Field = switch (panel) {
        .inspector => .note_inspector,
        .cmdline => .note_cmd,
        .syslog => .note_log,
    };
    const b: Btn = switch (panel) {
        .inspector => .share_inspector,
        .cmdline => .share_cmd,
        .syslog => .share_log,
    };
    k.box(.{ .id = k.fmt("devtools.{s}.share", .{pn}), .role = "group", .name = "Share", .w = .grow, .h = .fixed, .hv = 24, .gap = 6, .cross = .center });
    fieldBox(k, v, k.fmt("devtools.{s}.share.note", .{pn}), note_field, "Note for the ticket (what's wrong / what you want)", 0);
    const sb: Btn = switch (panel) {
        .inspector => .shot_inspector,
        .cmdline => .shot_cmd,
        .syslog => .shot_log,
    };
    btn(k, t, k.fmt("devtools.{s}.share.screenshot", .{pn}), sb, if (sh.screenshot) "[x] screenshot" else "[ ] screenshot", sh.screenshot, 104);
    btn(k, t, k.fmt("devtools.{s}.share.send", .{pn}), b, if (sh.sending) "Sending…" else "Share", false, 74);
    k.end();
    if (sh.status.len > 0) {
        k.box(.{ .id = k.fmt("devtools.{s}.share.status", .{pn}), .role = "status", .name = "Share status", .value = k.fmt("{{\"ok\":{s},\"sending\":{}}}", .{ if (sh.ok) |o| (if (o) "true" else "false") else "null", sh.sending }), .w = .grow, .h = .fixed, .hv = 15, .cross = .center });
        k.text(sh.status.s(), .{ .face = .micro, .color = if (sh.ok) |o| (if (o) t.state_play else t.state_record) else t.text_secondary });
        k.end();
    }
}

pub fn drawInspector(v: *View, e: *draw.Emitter, b: Rect) void {
    inspector_visible = true;
    const s = &v.dt;
    const t = &v.tok;
    const k = &v.lk;
    _ = k.begin(b, b);
    {
        k.box(.{ .id = "devtools.inspector", .role = "group", .name = "Inspector", .states = k.fmt(",\"picking\":{},\"pinned\":{}", .{ s.picking, s.pinned.set }), .dir = .column, .pad = .{ .l = 10, .r = 10, .t = 8, .b = 8 }, .gap = 4, .w = .grow, .h = .grow, .clip = true });
        defer k.end();
        k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 6, .cross = .center });
        btn(k, t, "devtools.inspector.tab.element", .tab_element, "Element", !s.tokens_tab, 70);
        btn(k, t, "devtools.inspector.tab.tokens", .tab_tokens, "Tokens", s.tokens_tab, 70);
        k.leaf(.{ .w = .fixed, .wv = 8 });
        btn(k, t, "devtools.inspector.pick", .pick, if (s.picking) "Picking… (click to pin, Esc)" else "Pick element", s.picking, 190);
        if (s.pinned.set) btn(k, t, "devtools.inspector.unpin", .unpin, "Unpin", false, 60);
        k.end();
        const n = if (s.pinned.set) &s.pinned else &s.hover;
        if (s.tokens_tab) {} else if (!n.set) {
            textRow(k, t, "Pick, then hover any element: its id, role, bounds and states show here.", t.text_secondary);
        } else {
            const row = struct {
                fn f(kk: *vw.LK, tt: *const tk.Tokens, id: []const u8, label: []const u8, val: []const u8) void {
                    kk.box(.{ .id = id, .role = "text", .name = label, .value = blk: {
                        var aw: std.Io.Writer.Allocating = .init(kk.arena.allocator());
                        std.json.Stringify.value(val, .{}, &aw.writer) catch {};
                        break :blk aw.written();
                    }, .w = .grow, .h = .fixed, .hv = 15, .gap = 6, .cross = .center });
                    kk.box(.{ .w = .fixed, .wv = 56, .h = .grow, .cross = .center });
                    kk.text(label, .{ .face = .micro, .color = tt.text_dim });
                    kk.end();
                    kk.text(val, .{ .face = .micro, .color = tt.text_primary });
                    kk.end();
                }
            }.f;
            row(k, t, "devtools.inspector.id", if (s.pinned.set) "pinned" else "hover", n.id.s());
            row(k, t, "devtools.inspector.role", "role", k.fmt("{s}  \"{s}\"", .{ n.role.s(), n.name.s() }));
            row(k, t, "devtools.inspector.bounds", "bounds", k.fmt("x {d:.0}  y {d:.0}  w {d:.0}  h {d:.0}", .{ n.bounds[0], n.bounds[1], n.bounds[2], n.bounds[3] }));
            row(k, t, "devtools.inspector.states", "states", n.states.s());
            if (srcmap.lookup(n.id.s())) |src| {
                k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .gap = 6, .cross = .center });
                row(k, t, "devtools.inspector.source", "source", k.fmt("{s}:{d}{s}", .{ src.file, src.line, if (std.mem.eql(u8, src.pattern, n.id.s())) "" else k.fmt("  (pattern {s})", .{src.pattern}) }));
                btn(k, t, "devtools.inspector.open", .open_source, "Open in editor", false, 104);
                k.end();
                k.box(.{ .id = "devtools.inspector.excerpt", .role = "code", .name = "Source excerpt", .dir = .column, .w = .grow, .h = .grow, .pad = .{ .l = 6, .r = 6, .t = 4, .b = 4 }, .clip = true, .custom = drawCodeBg, .custom_ctx = k.keep(CodeBg, .{ .c = tk.withAlpha(t.surface_inset, 230) }) });
                var it = std.mem.splitScalar(u8, src.excerpt, '\n');
                while (it.next()) |l| if (l.len > 0) {
                    k.box(.{ .w = .grow, .h = .fixed, .hv = 12, .cross = .center });
                    k.text(l, .{ .face = .micro, .color = if (std.mem.indexOfScalar(u8, l[0..@min(l.len, 7)], '>') != null) t.text_primary else t.text_secondary });
                    k.end();
                };
                k.end();
            } else textRow(k, t, "No source location recorded for this id (built at run time from parts).", t.text_dim);
        }
        if (!s.tokens_tab) textRow(k, t, "Read-only code: Zig is compiled, so a code change needs an edit + rebuild. Live edits: the Tokens tab.", t.text_dim);
        // tokens
        if (s.tokens_tab) textRow(k, t, "Live: colours and corner radius (sizes and fonts are fixed per look). Zig code can't be hot-reloaded.", t.text_dim);
        // two tokens per row (half the height: the Inspector often shares a column)
        if (s.tokens_tab) for (tokens, 0..) |tok, i| {
            if (i % 2 == 0) k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .gap = 14, .cross = .center });
            defer if (i % 2 == 1 or i == tokens.len - 1) k.end();
            var vb: [16]u8 = undefined;
            // copied into the frame arena: the kit keeps the slice until emit
            const val = k.fmt("{s}", .{if (s.patch[i].len > 0) s.patch[i].s() else tokenValue(t, i, &vb)});
            const name = if (tok.group == .radius) k.fmt("radius.{s}", .{tok.key}) else tok.key;
            k.box(.{ .id = k.fmt("devtools.token.{s}", .{name}), .role = "row", .name = name, .value = k.fmt("{{\"value\":\"{s}\",\"edited\":{}}}", .{ val, s.patch[i].len > 0 }), .w = .grow, .h = .fixed, .hv = 17, .gap = 5, .cross = .center });
            k.box(.{ .w = .fixed, .wv = 96, .h = .grow, .cross = .center });
            k.text(name, .{ .face = .micro, .color = if (s.patch[i].len > 0) t.accent else t.text_secondary });
            k.end();
            if (tok.group == .color) k.leaf(.{ .w = .fixed, .wv = 14, .h = .fixed, .hv = 14, .custom = drawCodeBg, .custom_ctx = k.keep(CodeBg, .{ .c = tk.parseHex(val) }) });
            if (s.focus == .token and s.tok_sel == i)
                fieldBox(k, v, k.fmt("devtools.token.{s}.value", .{name}), .token, "#rrggbb", 76)
            else
                wg.button(k, t, vw.LK.Opts{ .id = k.fmt("devtools.token.{s}.value", .{name}), .tag = .{ .dt_token = @intCast(i) }, .role = "button", .name = "Edit value", .actions = "[\"click\"]", .w = .fixed, .wv = 76, .h = .fixed, .hv = 16 }, val, false, t.accent);
            wg.button(k, t, vw.LK.Opts{ .id = k.fmt("devtools.token.{s}.minus", .{name}), .tag = .{ .dt_token = @intCast(i | (1 << 8)) }, .role = "button", .name = if (tok.group == .radius) "Smaller" else "Darker", .actions = "[\"click\"]", .w = .fixed, .wv = 20, .h = .fixed, .hv = 16 }, "-", false, t.accent);
            wg.button(k, t, vw.LK.Opts{ .id = k.fmt("devtools.token.{s}.plus", .{name}), .tag = .{ .dt_token = @intCast(i | (2 << 8)) }, .role = "button", .name = if (tok.group == .radius) "Larger" else "Lighter", .actions = "[\"click\"]", .w = .fixed, .wv = 20, .h = .fixed, .hv = 16 }, "+", false, t.accent);
            k.end();
        };
        if (s.tokens_tab) {
            k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 6, .cross = .center });
            btn(k, t, "devtools.tokens.apply", .tok_apply, "Apply", false, 60);
            btn(k, t, "devtools.tokens.reset", .tok_reset, "Reset", false, 60);
            btn(k, t, "devtools.tokens.save", .tok_save, "Save to theme", false, 100);
            k.end();
            if (s.tok_msg.len > 0) textRow(k, t, s.tok_msg.s(), t.text_secondary);
        }
        // the excerpt (Element tab) takes the spare height; else a spacer keeps Share at the bottom
        if (s.tokens_tab or !n.set or srcmap.lookup(n.id.s()) == null) k.leaf(.{ .h = .grow });
        shareStrip(k, v, .inspector);
    }
    k.finish();
    k.emit(e, v.kitSink());
}

const CodeBg = struct { c: tk.Rgba };
fn drawCodeBg(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const CodeBg = @ptrCast(@alignCast(ctx));
    e.rect(r, c.c, 3, clip);
}

pub fn drawCmdline(v: *View, e: *draw.Emitter, b: Rect) void {
    const s = &v.dt;
    const t = &v.tok;
    const k = &v.lk;
    _ = k.begin(b, b);
    {
        k.box(.{ .id = "devtools.cmd", .role = "group", .name = "Command line", .dir = .column, .pad = .{ .l = 10, .r = 10, .t = 8, .b = 8 }, .gap = 4, .w = .grow, .h = .grow, .clip = true });
        defer k.end();
        k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 6, .cross = .center });
        fieldBox(k, v, "devtools.cmd.input", .cmd, "MCP tool and arguments, e.g. track_add name=Vox  (help, Tab, ↑↓)", 0);
        btn(k, t, "devtools.cmd.run", .run, "Run", false, 46);
        btn(k, t, "devtools.cmd.clear", .clear_cmd, "Clear", false, 50);
        k.end();
        if (s.focus == .cmd and s.n_hits > 0) {
            k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .gap = 4, .cross = .center });
            for (s.hits[0..s.n_hits], 0..) |h, i| wg.button(k, t, vw.LK.Opts{ .id = k.fmt("devtools.cmd.complete.{d}", .{i}), .tag = .{ .dt_hit = @intCast(i) }, .role = "option", .name = h, .actions = "[\"click\"]", .w = .fixed, .wv = @min(160, 12 + @as(f32, @floatFromInt(h.len)) * 6), .h = .fixed, .hv = 16 }, h, false, t.accent);
            k.end();
        }
        k.box(.{ .id = "devtools.cmd.output", .role = "log", .name = "Output", .value = k.fmt("{{\"lines\":{d}}}", .{s.out.n}), .dir = .column, .w = .grow, .h = .grow, .pad = .{ .l = 6, .r = 6, .t = 4, .b = 4 }, .clip = true, .custom = drawCodeBg, .custom_ctx = k.keep(CodeBg, .{ .c = tk.withAlpha(t.surface_inset, 230) }) });
        const fit: usize = @intFromFloat(@max(1, (b.h - 120) / 13));
        const first = s.out.n -| fit;
        for (first..s.out.n) |i| {
            const l = s.out.get(i);
            k.box(.{ .id = k.fmt("devtools.cmd.line.{d}", .{i}), .role = "text", .name = "", .value = blk: {
                var aw: std.Io.Writer.Allocating = .init(k.arena.allocator());
                std.json.Stringify.value(l, .{}, &aw.writer) catch {};
                break :blk aw.written();
            }, .w = .grow, .h = .fixed, .hv = 13, .cross = .center });
            k.text(l, .{ .face = .micro, .color = if (std.mem.startsWith(u8, l, ">")) t.accent else if (std.mem.indexOf(u8, l, "error") != null) t.state_record else t.text_primary });
            k.end();
        }
        k.end();
        shareStrip(k, v, .cmdline);
    }
    k.finish();
    k.emit(e, v.kitSink());
}

pub fn drawSyslog(v: *View, e: *draw.Emitter, b: Rect) void {
    const s = &v.dt;
    const t = &v.tok;
    const k = &v.lk;
    _ = k.begin(b, b);
    {
        k.box(.{ .id = "devtools.log", .role = "group", .name = "System log", .dir = .column, .pad = .{ .l = 10, .r = 10, .t = 8, .b = 8 }, .gap = 4, .w = .grow, .h = .grow, .clip = true });
        defer k.end();
        k.box(.{ .w = .grow, .h = .fixed, .hv = 22, .gap = 4, .cross = .center });
        fieldBox(k, v, "devtools.log.search", .log_search, "Search the log", 180);
        inline for (.{ .{ "debug", Btn.lvl_debug, logfilter.Level.debug }, .{ "info", Btn.lvl_info, logfilter.Level.info }, .{ "warn", Btn.lvl_warn, logfilter.Level.warn }, .{ "error", Btn.lvl_err, logfilter.Level.err } }) |x|
            btn(k, t, "devtools.log.level." ++ x[0], x[1], x[0], s.filter_min == x[2], 46);
        k.end();
        k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .gap = 4, .cross = .center });
        btn(k, t, "devtools.log.cat.all", .cat_all, "all", s.filter_cat == null, 40);
        inline for (.{ .{ "audio", Btn.cat_audio, logfilter.Category.audio, "audio device" }, .{ "dropout", Btn.cat_dropout, logfilter.Category.dropout, "dropouts" }, .{ "timing", Btn.cat_timing, logfilter.Category.timing, "timing" }, .{ "plugin", Btn.cat_plugin, logfilter.Category.plugin, "plug-ins" } }) |x|
            btn(k, t, "devtools.log.cat." ++ x[0], x[1], x[3], s.filter_cat == x[2], 84);
        k.end();
        var idx: [400]u32 = undefined;
        const n = s.log.select(curFilter(v), &idx);
        k.box(.{ .id = "devtools.log.lines", .role = "log", .name = "Log", .value = k.fmt("{{\"shown\":{d},\"total\":{d}}}", .{ n, s.log.n }), .dir = .column, .w = .grow, .h = .grow, .pad = .{ .l = 6, .r = 6, .t = 4, .b = 4 }, .clip = true, .custom = drawCodeBg, .custom_ctx = k.keep(CodeBg, .{ .c = tk.withAlpha(t.surface_inset, 230) }) });
        const fit: usize = @intFromFloat(@max(1, (b.h - 110) / 13));
        const first = n -| fit;
        for (idx[first..n], first..) |li, j| {
            const l = s.log.get(li);
            const pl = logfilter.parse(l);
            k.box(.{ .id = k.fmt("devtools.log.line.{d}", .{j}), .role = "text", .name = pl.level.label(), .value = blk: {
                var aw: std.Io.Writer.Allocating = .init(k.arena.allocator());
                std.json.Stringify.value(l, .{}, &aw.writer) catch {};
                break :blk aw.written();
            }, .w = .grow, .h = .fixed, .hv = 13, .cross = .center });
            k.text(l, .{ .face = .micro, .color = switch (pl.level) {
                .err => t.state_record,
                .warn => t.state_warn,
                .debug => t.text_dim,
                .info => t.text_primary,
            } });
            k.end();
        }
        if (n == 0) textRow(k, t, if (s.log.n == 0) "No log lines yet." else "Nothing matches the filter.", t.text_dim);
        k.end();
        shareStrip(k, v, .syslog);
    }
    k.finish();
    k.emit(e, v.kitSink());
}

test {
    _ = cmdline;
    _ = logfilter;
    _ = srcmap;
    _ = @import("scrub.zig");
}

test "pick: smallest visible node under the point, devtools excluded" {
    const a = std.testing.allocator;
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tree =
        \\{"schema":"3daw.ui-tree/1","nodes":[
        \\ {"id":"app","parent":"","role":"window","bounds":[0,0,1440,900],"states":{"visible":true}},
        \\ {"id":"transport","parent":"app","role":"toolbar","bounds":[0,0,1440,40],"states":{"visible":true}},
        \\ {"id":"transport.play","parent":"transport","role":"toggle","name":"Play","bounds":[84,8,30,24],"states":{"visible":true,"checked":false}},
        \\ {"id":"hidden.thing","parent":"transport","role":"button","bounds":[80,0,60,40],"states":{"visible":false}},
        \\ {"id":"devtools.inspector","parent":"app","role":"group","bounds":[0,0,2000,2000],"states":{"visible":true}}
        \\]}
    ;
    var n: NodeInfo = .{};
    try std.testing.expect(pickFrom(ar.allocator(), tree, .{ 90, 20 }, &n));
    try std.testing.expectEqualStrings("transport.play", n.id.s());
    try std.testing.expectEqualStrings("toggle", n.role.s());
    try std.testing.expectEqual(@as(f32, 30), n.bounds[2]);
    try std.testing.expect(std.mem.indexOf(u8, n.states.s(), "\"checked\":false") != null);
    try std.testing.expect(pickFrom(ar.allocator(), tree, .{ 500, 20 }, &n));
    try std.testing.expectEqualStrings("transport", n.id.s());
    try std.testing.expect(!pickFrom(ar.allocator(), tree, .{ 1500, 950 }, &n)); // only devtools there
}

test "token values" {
    try std.testing.expect(validTokenValue(0, "#ff8800"));
    try std.testing.expect(validTokenValue(0, "FF8800"));
    try std.testing.expect(!validTokenValue(0, "#ff88"));
    try std.testing.expect(!validTokenValue(0, "orange"));
    try std.testing.expect(validTokenValue(tokens.len - 1, "6"));
    try std.testing.expect(!validTokenValue(tokens.len - 1, "99"));
    var b: [16]u8 = undefined;
    const t = tk.defaults();
    try std.testing.expectEqual(@as(usize, 7), tokenValue(&t, 0, &b).len);
}
