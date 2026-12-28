//! 3DAW layout kit (D55): a small immediate-mode flex layout in pure Zig.
//!
//! Ideas credited to Clay (nicbarker/clay, zlib) and studied in R12: a per-frame element tree,
//! two-pass sizing (fit bottom-up, then grow/percent distribution top-down), padding/child gap/
//! alignment, row/column direction, floating elements anchored to a parent or the root with a
//! z order and pointer capture, clip containers whose scroll offset is owned by the caller, and
//! text measured through the host's font. Everything here is our own code; there is no C.
//!
//! Frame:   k.reset()  →  k.begin(region)  … k.box(.{…}); defer k.end(); …  →  k.finish()
//!          →  k.emit(root, emitter, sink)   (draw list + hit nodes, in paint order)
//!          k.treeNodes() lists every element with an id for the MCP tree (R8).
//! Ids are required for anything interactive or inspectable: a string, or a string + index
//! ("palette.item" + 3 → "palette.item.3"). Duplicate ids in one frame are a debug assertion.
//! D36: nothing animates; scroll offsets are plain values the caller owns (no momentum).
const std = @import("std");
const core = @import("core");
const draw = @import("../draw.zig");
const tk = @import("../tokens.zig");

pub const Rect = draw.Rect;
pub const none: u32 = std.math.maxInt(u32);

pub const Sizing = enum { fit, grow, fixed, percent };
pub const Dir = enum { row, column };
pub const Align = enum { start, center, end };
/// Anchor point as fractions of width/height (0,0 = top-left, 0.5,0 = top-centre …).
pub const Anchor = [2]f32;
pub const top_left: Anchor = .{ 0, 0 };
pub const top_center: Anchor = .{ 0.5, 0 };
pub const center: Anchor = .{ 0.5, 0.5 };

pub const Pad = struct {
    l: f32 = 0,
    r: f32 = 0,
    t: f32 = 0,
    b: f32 = 0,
    pub fn all(v: f32) Pad {
        return .{ .l = v, .r = v, .t = v, .b = v };
    }
    pub fn xy(x: f32, y: f32) Pad {
        return .{ .l = x, .r = x, .t = y, .b = y };
    }
};

pub const Floating = struct {
    /// Attach to the parent element (default) or to the layout root.
    to_root: bool = false,
    parent_anchor: Anchor = top_left,
    self_anchor: Anchor = top_left,
    offset: [2]f32 = .{ 0, 0 },
    z: i16 = 1,
    /// Blocks hits on whatever it covers (overlays).
    capture: bool = false,
};

pub const TextStyle = struct {
    face: draw.Face = .sm,
    color: tk.Rgba = 0xffffffff,
    wrap: bool = false,
};

/// Host callbacks: text width (points) and line height per face.
pub const Measure = struct {
    ctx: ?*const anyopaque = null,
    width: *const fn (ctx: ?*const anyopaque, face: draw.Face, s: []const u8) f32,
    line_h: *const fn (ctx: ?*const anyopaque, face: draw.Face) f32,
};

/// Custom-draw leaf: called with the element's rect and clip after the box is laid out.
pub const CustomFn = *const fn (ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void;

pub fn Kit(comptime Tag: type) type {
    return struct {
        const Self = @This();

        pub const Opts = struct {
            /// MCP id (required for anything hit-testable or listed in the tree).
            id: ?[]const u8 = null,
            /// With `id`: "id.idx" (no formatting until the tree is written).
            idx: ?u32 = null,
            tag: ?Tag = null,
            /// D193: this text is the number of that control (drawn beside its bar): the pointer
            /// over it acts on the control.
            value_of: ?Tag = null,
            /// D193: a number that is only shown (a level, a loudness): ⌘C over it copies it.
            readout: bool = false,
            role: []const u8 = "group",
            name: []const u8 = "",
            /// Tree extras: `,"k":v` pairs inside `states`, a JSON `value`, a JSON `actions` list.
            states: []const u8 = "",
            value: []const u8 = "",
            actions: []const u8 = "[]",
            w: Sizing = .fit,
            h: Sizing = .fit,
            /// fixed: the size; percent: 0..1 of the parent's inner size.
            wv: f32 = 0,
            hv: f32 = 0,
            min_w: f32 = 0,
            max_w: f32 = std.math.inf(f32),
            min_h: f32 = 0,
            max_h: f32 = std.math.inf(f32),
            pad: Pad = .{},
            gap: f32 = 0,
            dir: Dir = .row,
            main: Align = .start,
            cross: Align = .start,
            bg: ?tk.Rgba = null,
            radius: f32 = 0,
            border: ?tk.Rgba = null,
            border_w: f32 = 1,
            clip: bool = false,
            /// Scroll offset of a clip container (caller-owned, instant).
            scroll: [2]f32 = .{ 0, 0 },
            floating: ?Floating = null,
            custom: ?CustomFn = null,
            custom_ctx: ?*const anyopaque = null,
            /// Laid out and listed in the tree (visible = false), but neither drawn nor hit.
            hidden: bool = false,
        };

        pub const Elem = struct {
            o: Opts,
            parent: u32 = none,
            first: u32 = none,
            last: u32 = none,
            next: u32 = none,
            text: ?[]const u8 = null,
            style: TextStyle = .{},
            x: f32 = 0,
            y: f32 = 0,
            w: f32 = 0,
            h: f32 = 0,
            min_cw: f32 = 0, // minimum content width (shrink floor)
            clip: Rect = .{},
            hash: u64 = 0,
        };

        pub const Sink = struct {
            ctx: *anyopaque,
            node: *const fn (ctx: *anyopaque, tag: Tag, r: Rect, clip: Rect) void,
            /// Where the texts with `value_of` are (null: not wanted).
            label: ?*const fn (ctx: *anyopaque, tag: Tag, r: Rect, clip: Rect) void = null,
        };

        pub const TreeNode = struct { elem: u32, parent_elem: u32 };

        gpa: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        elems: std.ArrayList(Elem) = .empty,
        stack: std.ArrayList(u32) = .empty,
        floats: std.ArrayList(u32) = .empty,
        ids: std.AutoHashMapUnmanaged(u64, u32) = .empty,
        measure: Measure,
        root: u32 = none,
        root_clip: Rect = .{},
        duplicates: u32 = 0,
        /// Time spent in `finish` (both passes, all regions) since `reset`, for benches.
        layout_ns: u64 = 0,
        panic_on_duplicate: bool = std.debug.runtime_safety,

        pub fn init(gpa: std.mem.Allocator, m: Measure) Self {
            return .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa), .measure = m };
        }

        pub fn deinit(k: *Self) void {
            k.elems.deinit(k.gpa);
            k.stack.deinit(k.gpa);
            k.floats.deinit(k.gpa);
            k.ids.deinit(k.gpa);
            k.arena.deinit();
        }

        /// New frame: drops every element of the previous frame.
        pub fn reset(k: *Self) void {
            k.elems.clearRetainingCapacity();
            k.stack.clearRetainingCapacity();
            k.floats.clearRetainingCapacity();
            k.ids.clearRetainingCapacity();
            _ = k.arena.reset(.retain_capacity);
            k.duplicates = 0;
            k.layout_ns = 0;
            k.root = none;
        }

        /// Copies `v` into the frame arena (context for custom-draw callbacks).
        pub fn keep(k: *Self, comptime V: type, v: V) *const V {
            const p = k.arena.allocator().create(V) catch unreachable;
            p.* = v;
            return p;
        }

        /// Frame-arena formatting for labels, ids and tree JSON.
        pub fn fmt(k: *Self, comptime f: []const u8, args: anytype) []const u8 {
            return std.fmt.allocPrint(k.arena.allocator(), f, args) catch "";
        }

        // ---------------------------------------------------------------- authoring

        /// Starts a layout region (a fixed rect, e.g. the device panel or the whole window).
        pub fn begin(k: *Self, region: Rect, clip: Rect) u32 {
            k.root_clip = clip;
            k.floats.clearRetainingCapacity();
            const r = k.push(.{ .w = .fixed, .wv = region.w, .h = .fixed, .hv = region.h }, none);
            k.elems.items[r].x = region.x;
            k.elems.items[r].y = region.y;
            k.root = r;
            k.stack.append(k.gpa, r) catch {};
            return r;
        }

        fn idHash(o: *const Opts) u64 {
            const s = o.id orelse return 0;
            var h = std.hash.Wyhash.hash(0x3da3, s);
            if (o.idx) |i| h = std.hash.Wyhash.hash(h, std.mem.asBytes(&i));
            return h | 1;
        }

        fn push(k: *Self, o: Opts, parent: u32) u32 {
            const i: u32 = @intCast(k.elems.items.len);
            var e = Elem{ .o = o, .parent = parent };
            e.hash = idHash(&o);
            if (e.hash != 0) {
                const gop = k.ids.getOrPut(k.gpa, e.hash) catch unreachable;
                if (gop.found_existing) {
                    k.duplicates += 1;
                    if (k.panic_on_duplicate) std.debug.panic("layout kit: duplicate id {s}{s}", .{ o.id.?, if (o.idx != null) ".<idx>" else "" });
                } else gop.value_ptr.* = i;
            }
            k.elems.append(k.gpa, e) catch return none;
            if (parent != none) {
                const p = &k.elems.items[parent];
                if (p.last == none) p.first = i else k.elems.items[p.last].next = i;
                p.last = i;
            }
            if (o.floating != null) k.floats.append(k.gpa, i) catch {};
            return i;
        }

        fn top(k: *Self) u32 {
            return if (k.stack.items.len > 0) k.stack.items[k.stack.items.len - 1] else none;
        }

        /// Opens a container; close it with `end()` (usually `defer k.end()`).
        pub fn box(k: *Self, o: Opts) void {
            const i = k.push(o, k.top());
            k.stack.append(k.gpa, i) catch {};
        }
        pub fn end(k: *Self) void {
            _ = k.stack.pop();
        }
        /// Childless element (spacer, custom-draw leaf, chip).
        pub fn leaf(k: *Self, o: Opts) void {
            _ = k.push(o, k.top());
        }
        /// Text leaf. `s` must live until `emit` (literals, or `k.fmt`).
        pub fn text(k: *Self, s: []const u8, st: TextStyle) void {
            k.textOpts(s, st, .{});
        }
        pub fn textOpts(k: *Self, s: []const u8, st: TextStyle, o: Opts) void {
            const i = k.push(o, k.top());
            if (i == none) return;
            k.elems.items[i].text = s;
            k.elems.items[i].style = st;
        }

        // ---------------------------------------------------------------- layout

        fn axisSize(e: *const Elem, x: bool) f32 {
            return if (x) e.w else e.h;
        }
        fn setAxis(e: *Elem, x: bool, v: f32) void {
            if (x) e.w = v else e.h = v;
        }
        fn sizing(e: *const Elem, x: bool) Sizing {
            return if (x) e.o.w else e.o.h;
        }
        fn minMax(e: *const Elem, x: bool) [2]f32 {
            return if (x) .{ e.o.min_w, e.o.max_w } else .{ e.o.min_h, e.o.max_h };
        }
        fn padSum(e: *const Elem, x: bool) f32 {
            return if (x) e.o.pad.l + e.o.pad.r else e.o.pad.t + e.o.pad.b;
        }
        fn floating(e: *const Elem) bool {
            return e.o.floating != null;
        }

        /// Words for wrapping: widest word is the shrink floor.
        fn widestWord(k: *const Self, s: []const u8, face: draw.Face) f32 {
            var m: f32 = 0;
            var it = std.mem.tokenizeScalar(u8, s, ' ');
            while (it.next()) |wd| m = @max(m, k.measure.width(k.measure.ctx, face, wd));
            return m;
        }

        /// Greedy wrap; calls `line(i, slice)` for each line; returns the line count.
        pub fn wrapLines(k: *const Self, s: []const u8, face: draw.Face, width: f32, ctx: anytype, comptime line: fn (@TypeOf(ctx), usize, []const u8) void) usize {
            var n: usize = 0;
            var start: usize = 0;
            var last_fit: usize = 0;
            var i: usize = 0;
            while (i <= s.len) : (i += 1) {
                if (i == s.len or s[i] == ' ') {
                    const w = k.measure.width(k.measure.ctx, face, s[start..i]);
                    if (w > width and last_fit > start) {
                        line(ctx, n, s[start..last_fit]);
                        n += 1;
                        start = last_fit + 1;
                        // re-check the remainder from the new start
                        i = start;
                        last_fit = start;
                        continue;
                    }
                    last_fit = i;
                }
            }
            if (start < s.len) {
                line(ctx, n, s[start..]);
                n += 1;
            }
            return @max(n, 1);
        }

        fn noLine(_: void, _: usize, _: []const u8) void {}

        /// Bottom-up: fit sizes along one axis (post-order, children before parents).
        fn fitPass(k: *Self, i: u32, x: bool) void {
            const e = &k.elems.items[i];
            var c = e.first;
            while (c != none) : (c = k.elems.items[c].next) k.fitPass(c, x);
            const el = &k.elems.items[i];
            var content: f32 = 0;
            var min_c: f32 = 0;
            if (el.text) |s| {
                const lh = k.measure.line_h(k.measure.ctx, el.style.face);
                if (x) {
                    content = k.measure.width(k.measure.ctx, el.style.face, s);
                    min_c = if (el.style.wrap) k.widestWord(s, el.style.face) else content;
                } else {
                    const lines = if (el.style.wrap) k.wrapLines(s, el.style.face, el.w, {}, noLine) else 1;
                    content = lh * @as(f32, @floatFromInt(lines));
                    min_c = content;
                }
            } else {
                const along = (el.o.dir == .row) == x;
                var n: usize = 0;
                c = el.first;
                while (c != none) : (c = k.elems.items[c].next) {
                    const ch = &k.elems.items[c];
                    if (floating(ch)) continue;
                    const s = axisSize(ch, x);
                    const cm = if (x) ch.min_cw else s;
                    if (along) {
                        content += s;
                        min_c += cm;
                    } else {
                        content = @max(content, s);
                        min_c = @max(min_c, cm);
                    }
                    n += 1;
                }
                if (along and n > 1) {
                    content += el.o.gap * @as(f32, @floatFromInt(n - 1));
                    min_c += el.o.gap * @as(f32, @floatFromInt(n - 1));
                }
                content += padSum(el, x);
                min_c += padSum(el, x);
            }
            const mm = minMax(el, x);
            if (el.o.clip) { // clip/scroll containers: content never inflates or floors them
                min_c = 0;
                if (sizing(el, x) == .grow) content = 0;
            }
            const v: f32 = switch (sizing(el, x)) {
                .fixed => if (x) el.o.wv else el.o.hv,
                .fit, .grow => std.math.clamp(content, mm[0], mm[1]),
                .percent => 0,
            };
            setAxis(el, x, v);
            if (x) el.min_cw = switch (sizing(el, x)) {
                .fixed => v,
                .percent => 0,
                else => std.math.clamp(min_c, mm[0], mm[1]),
            };
        }

        /// Top-down: distribute the parent's inner size to children along one axis.
        fn sizePass(k: *Self, i: u32, x: bool) void {
            const el = &k.elems.items[i];
            const inner = axisSize(el, x) - padSum(el, x);
            const along = (el.o.dir == .row) == x;
            var n: usize = 0;
            var c = el.first;
            while (c != none) : (c = k.elems.items[c].next) {
                if (!floating(&k.elems.items[c])) n += 1;
            }
            const gaps = if (along and n > 1) el.o.gap * @as(f32, @floatFromInt(n - 1)) else 0;
            // percent + cross-axis grow first
            c = el.first;
            while (c != none) : (c = k.elems.items[c].next) {
                const ch = &k.elems.items[c];
                if (floating(ch)) continue;
                const mm = minMax(ch, x);
                switch (sizing(ch, x)) {
                    .percent => setAxis(ch, x, std.math.clamp((if (x) ch.o.wv else ch.o.hv) * (inner - gaps), mm[0], mm[1])),
                    .grow => if (!along) setAxis(ch, x, std.math.clamp(inner, mm[0], mm[1])),
                    else => {},
                }
                if (!along and sizing(ch, x) != .fixed and axisSize(ch, x) > inner)
                    setAxis(ch, x, @max(if (x) ch.min_cw else 0, inner)); // shrink to the parent
            }
            if (along) {
                var used: f32 = gaps;
                c = el.first;
                while (c != none) : (c = k.elems.items[c].next) {
                    if (!floating(&k.elems.items[c])) used += axisSize(&k.elems.items[c], x);
                }
                var rem = inner - used;
                // grow: share the remainder evenly, respecting max (repeat while some saturate)
                var guard: usize = 0;
                while (rem > 0.01 and guard < 8) : (guard += 1) {
                    var growable: usize = 0;
                    c = el.first;
                    while (c != none) : (c = k.elems.items[c].next) {
                        const ch = &k.elems.items[c];
                        if (!floating(ch) and sizing(ch, x) == .grow and axisSize(ch, x) < minMax(ch, x)[1]) growable += 1;
                    }
                    if (growable == 0) break;
                    const share = rem / @as(f32, @floatFromInt(growable));
                    c = el.first;
                    while (c != none) : (c = k.elems.items[c].next) {
                        const ch = &k.elems.items[c];
                        if (floating(ch) or sizing(ch, x) != .grow) continue;
                        const cur = axisSize(ch, x);
                        const nv = @min(cur + share, minMax(ch, x)[1]);
                        rem -= nv - cur;
                        setAxis(ch, x, nv);
                    }
                }
                // shrink: take from the largest shrinkable child first, down to its floor
                guard = 0;
                while (rem < -0.01 and guard < 64) : (guard += 1) {
                    var big: u32 = none;
                    var second: f32 = 0;
                    c = el.first;
                    while (c != none) : (c = k.elems.items[c].next) {
                        const ch = &k.elems.items[c];
                        if (floating(ch) or sizing(ch, x) == .fixed) continue;
                        const floor = if (x) ch.min_cw else minMax(ch, x)[0];
                        if (axisSize(ch, x) <= floor + 0.01) continue;
                        if (big == none or axisSize(ch, x) > axisSize(&k.elems.items[big], x)) {
                            if (big != none) second = @max(second, axisSize(&k.elems.items[big], x));
                            big = c;
                        } else second = @max(second, axisSize(ch, x));
                    }
                    if (big == none) break;
                    const b = &k.elems.items[big];
                    const floor = if (x) b.min_cw else minMax(b, x)[0];
                    const target = @max(floor, @max(second, axisSize(b, x) + rem));
                    rem += axisSize(b, x) - target;
                    setAxis(b, x, target);
                }
            }
            c = el.first;
            while (c != none) : (c = k.elems.items[c].next) {
                if (!floating(&k.elems.items[c])) k.sizePass(c, x);
            }
        }

        /// A floating element sizes against its attach parent, then lays out its own subtree.
        fn sizeFloating(k: *Self, i: u32, x: bool) void {
            const el = &k.elems.items[i];
            const p = if (el.o.floating.?.to_root or el.parent == none) k.root else el.parent;
            const pe = &k.elems.items[p];
            const inner = axisSize(pe, x) - padSum(pe, x);
            const mm = minMax(el, x);
            switch (sizing(el, x)) {
                .grow => setAxis(el, x, std.math.clamp(inner, mm[0], mm[1])),
                .percent => setAxis(el, x, std.math.clamp((if (x) el.o.wv else el.o.hv) * inner, mm[0], mm[1])),
                else => {},
            }
            k.sizePass(i, x);
        }

        fn placePass(k: *Self, i: u32) void {
            const el = &k.elems.items[i];
            const row = el.o.dir == .row;
            const inner_w = el.w - el.o.pad.l - el.o.pad.r;
            const inner_h = el.h - el.o.pad.t - el.o.pad.b;
            var content: f32 = 0;
            var n: usize = 0;
            var c = el.first;
            while (c != none) : (c = k.elems.items[c].next) {
                const ch = &k.elems.items[c];
                if (floating(ch)) continue;
                content += if (row) ch.w else ch.h;
                n += 1;
            }
            if (n > 1) content += el.o.gap * @as(f32, @floatFromInt(n - 1));
            const free = (if (row) inner_w else inner_h) - content;
            const lead: f32 = switch (el.o.main) {
                .start => 0,
                .center => @max(0, free) / 2,
                .end => @max(0, free),
            };
            var cur = (if (row) el.x + el.o.pad.l else el.y + el.o.pad.t) + lead - (if (row) el.o.scroll[0] else el.o.scroll[1]);
            c = el.first;
            while (c != none) : (c = k.elems.items[c].next) {
                const ch = &k.elems.items[c];
                if (floating(ch)) continue;
                const cross_free = if (row) inner_h - ch.h else inner_w - ch.w;
                const co: f32 = switch (el.o.cross) {
                    .start => 0,
                    .center => cross_free / 2,
                    .end => cross_free,
                };
                if (row) {
                    ch.x = cur;
                    ch.y = el.y + el.o.pad.t + co - el.o.scroll[1];
                    cur += ch.w + el.o.gap;
                } else {
                    ch.x = el.x + el.o.pad.l + co - el.o.scroll[0];
                    ch.y = cur;
                    cur += ch.h + el.o.gap;
                }
                k.placePass(c);
            }
        }

        fn placeFloating(k: *Self, i: u32) void {
            const el = &k.elems.items[i];
            const f = el.o.floating.?;
            const p = if (f.to_root or el.parent == none) k.root else el.parent;
            const pe = k.elems.items[p];
            el.x = pe.x + pe.w * f.parent_anchor[0] + f.offset[0] - el.w * f.self_anchor[0];
            el.y = pe.y + pe.h * f.parent_anchor[1] + f.offset[1] - el.h * f.self_anchor[1];
            k.placePass(i);
        }

        /// Runs both passes for the region opened by `begin`.
        pub fn finish(k: *Self) void {
            const r = k.root;
            if (r == none) return;
            const t0 = core.rt.clockNs(8);
            defer k.layout_ns += core.rt.clockNs(8) - t0;
            k.stack.clearRetainingCapacity();
            // widths: fit bottom-up, distribute top-down (main tree, then floating subtrees)
            k.fitPass(r, true);
            k.sizePass(r, true);
            for (k.floats.items) |f| k.sizeFloating(f, true);
            // heights: text wraps at the final widths
            k.fitPass(r, false);
            k.sizePass(r, false);
            for (k.floats.items) |f| k.sizeFloating(f, false);
            k.placePass(r);
            for (k.floats.items) |f| k.placeFloating(f);
        }

        // ---------------------------------------------------------------- output

        pub fn rectOf(e: *const Elem) Rect {
            return .{ .x = e.x, .y = e.y, .w = e.w, .h = e.h };
        }

        fn emitElem(k: *Self, i: u32, e: *draw.Emitter, sink: ?Sink, clip: Rect, skip_floating: bool) void {
            const el = &k.elems.items[i];
            const r = rectOf(el);
            el.clip = clip;
            // a hidden element hides its whole subtree: its children are neither drawn nor hit,
            // and an empty clip makes `visible` false for them in the tree (UX audit F4: the
            // hidden ⌘K scope chips still drew their labels over the TOP HIT header)
            if (el.o.hidden) return k.hideSubtree(i);
            {
                if (el.o.bg) |bg| e.rect(r, bg, el.o.radius, clip);
                if (el.o.border) |bc| {
                    const bw = el.o.border_w;
                    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = bw }, bc, 0, clip);
                    e.rect(.{ .x = r.x, .y = r.y + r.h - bw, .w = r.w, .h = bw }, bc, 0, clip);
                    e.rect(.{ .x = r.x, .y = r.y + bw, .w = bw, .h = r.h - 2 * bw }, bc, 0, clip);
                    e.rect(.{ .x = r.x + r.w - bw, .y = r.y + bw, .w = bw, .h = r.h - 2 * bw }, bc, 0, clip);
                }
                if (el.text) |s| k.emitText(e, el, s, clip);
                if (el.o.custom) |f| f(el.o.custom_ctx, e, r, clip);
                if (sink) |sk| if (el.o.tag) |tg| sk.node(sk.ctx, tg, r, clip);
                if (sink) |sk| if (sk.label) |lf| if (el.o.value_of) |tg| lf(sk.ctx, tg, r, clip);
            }
            const child_clip = if (el.o.clip) r.intersect(clip) else clip;
            var c = el.first;
            while (c != none) : (c = k.elems.items[c].next) {
                if (skip_floating and floating(&k.elems.items[c])) continue;
                k.emitElem(c, e, sink, child_clip, true);
            }
        }

        fn hideSubtree(k: *Self, i: u32) void {
            var c = k.elems.items[i].first;
            while (c != none) : (c = k.elems.items[c].next) {
                k.elems.items[c].clip = .{};
                k.hideSubtree(c);
            }
        }

        fn emitText(k: *Self, e: *draw.Emitter, el: *const Elem, s: []const u8, clip: Rect) void {
            const lh = k.measure.line_h(k.measure.ctx, el.style.face);
            const pt = e.face_pt[@intFromEnum(el.style.face)];
            const Ctx = struct { e: *draw.Emitter, el: *const Elem, lh: f32, pt: f32, clip: Rect };
            const ctx = Ctx{ .e = e, .el = el, .lh = lh, .pt = pt, .clip = clip };
            const L = struct {
                fn line(c: Ctx, n: usize, ln: []const u8) void {
                    const y = c.el.y + @as(f32, @floatFromInt(n)) * c.lh + c.lh / 2 + c.pt * 0.36;
                    c.e.text(c.el.style.face, ln, c.el.x, y, c.el.style.color, c.clip);
                }
            };
            if (el.style.wrap) {
                _ = k.wrapLines(s, el.style.face, el.w + 0.5, ctx, L.line);
            } else L.line(ctx, 0, s);
        }

        /// Draw list + hit nodes for the region, in paint order: the flow tree first, then
        /// floating subtrees by z (stable), each clipped to the region's clip.
        pub fn emit(k: *Self, e: *draw.Emitter, sink: ?Sink) void {
            if (k.root == none) return;
            k.emitElem(k.root, e, sink, k.root_clip, true);
            const fl = k.floats.items;
            std.sort.insertion(u32, fl, k, struct {
                fn lt(kk: *Self, a: u32, b: u32) bool {
                    return kk.elems.items[a].o.floating.?.z < kk.elems.items[b].o.floating.?.z;
                }
            }.lt);
            for (fl) |f| {
                // capture: a floating element with a tag is emitted (and hit-registered) before its
                // children and after everything below it, so its own node blocks what it covers.
                k.emitElem(f, e, sink, k.root_clip, true);
            }
        }

        /// Topmost tagged element under (x, y) among the emitted ones (headless hit-testing).
        pub fn hit(k: *const Self, x: f32, y: f32) ?u32 {
            var best: ?u32 = null;
            var best_order: i64 = -1;
            for (k.elems.items, 0..) |el, i| {
                if (el.o.tag == null or el.o.hidden) continue;
                const r = rectOf(&el);
                if (!(r.contains(x, y) and el.clip.contains(x, y))) continue;
                const order = k.paintOrder(@intCast(i));
                if (order >= best_order) {
                    best = @intCast(i);
                    best_order = order;
                }
            }
            return best;
        }

        /// Paint order key: floating z dominates, then declaration order.
        fn paintOrder(k: *const Self, i: u32) i64 {
            var z: i64 = 0;
            var p = i;
            while (p != none) : (p = k.elems.items[p].parent) {
                if (k.elems.items[p].o.floating) |f| {
                    z = f.z;
                    break;
                }
            }
            return z * (1 << 32) + i;
        }

        pub fn byId(k: *const Self, id: []const u8, idx: ?u32) ?*const Elem {
            var h = std.hash.Wyhash.hash(0x3da3, id);
            if (idx) |ii| h = std.hash.Wyhash.hash(h, std.mem.asBytes(&ii));
            const i = k.ids.get(h | 1) orelse return null;
            return &k.elems.items[i];
        }

        /// Full MCP id of an element ("id" or "id.idx"), in the frame arena.
        pub fn idString(k: *Self, e: *const Elem) []const u8 {
            const s = e.o.id orelse return "";
            return if (e.o.idx) |i| k.fmt("{s}.{d}", .{ s, i }) else s;
        }

        /// Nearest ancestor with an id (its MCP id), or "" at the top.
        pub fn parentId(k: *Self, i: u32) []const u8 {
            var p = k.elems.items[i].parent;
            while (p != none) : (p = k.elems.items[p].parent) {
                if (k.elems.items[p].o.id != null) return k.idString(&k.elems.items[p]);
            }
            return "";
        }

        /// Whether an element can be seen: not hidden, and inside its clip.
        pub fn visible(_: *const Self, e: *const Elem) bool {
            if (e.o.hidden) return false;
            const v = rectOf(e).intersect(e.clip);
            return v.w > 0 and v.h > 0;
        }
    };
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const K = Kit(u32);

fn fakeWidth(_: ?*const anyopaque, face: draw.Face, s: []const u8) f32 {
    _ = face;
    return @as(f32, @floatFromInt(s.len)) * 6;
}
fn fakeLine(_: ?*const anyopaque, _: draw.Face) f32 {
    return 15;
}
fn kit() K {
    return K.init(testing.allocator, .{ .width = fakeWidth, .line_h = fakeLine });
}

test "fit, fixed, grow, percent, padding, gap, alignment" {
    var k = kit();
    defer k.deinit();
    k.reset();
    _ = k.begin(.{ .x = 10, .y = 20, .w = 400, .h = 100 }, .{ .w = 1000, .h = 1000 });
    {
        k.box(.{ .id = "row", .w = .grow, .h = .fit, .pad = Pad.all(5), .gap = 10, .cross = .center });
        defer k.end();
        k.leaf(.{ .id = "a", .w = .fixed, .wv = 50, .h = .fixed, .hv = 20 });
        k.leaf(.{ .id = "b", .w = .grow, .h = .fixed, .hv = 10 });
        k.leaf(.{ .id = "c", .w = .percent, .wv = 0.25, .h = .fixed, .hv = 30 });
        k.textOpts("hello", .{}, .{ .id = "t" });
    }
    k.finish();
    const row = k.byId("row", null).?;
    try testing.expectEqual(Rect{ .x = 10, .y = 20, .w = 400, .h = 40 }, K.rectOf(row));
    const a = K.rectOf(k.byId("a", null).?);
    const b = K.rectOf(k.byId("b", null).?);
    const c = K.rectOf(k.byId("c", null).?);
    const t = K.rectOf(k.byId("t", null).?);
    // inner 390, gaps 30 → percent 0.25*360 = 90; text 30; b grows to 390-30-50-90-30 = 190
    try testing.expectEqual(@as(f32, 90), c.w);
    try testing.expectEqual(@as(f32, 30), t.w);
    try testing.expectEqual(@as(f32, 190), b.w);
    try testing.expectEqual(@as(f32, 15), a.x);
    try testing.expectEqual(a.x + 50 + 10, b.x);
    try testing.expectEqual(@as(f32, 25 + 5), a.y); // centred: (30-20)/2 + pad
    try testing.expectEqual(t.x + t.w, 400 + 10 - 5); // ends flush with the padding
}

test "column: cross-axis grow, main-axis end alignment, min/max clamps" {
    var k = kit();
    defer k.deinit();
    k.reset();
    _ = k.begin(.{ .w = 200, .h = 300 }, .{ .w = 1000, .h = 1000 });
    {
        k.box(.{ .id = "col", .dir = .column, .w = .grow, .h = .grow, .main = .end, .gap = 4 });
        defer k.end();
        k.leaf(.{ .id = "x", .w = .grow, .max_w = 120, .h = .fixed, .hv = 10 });
        k.leaf(.{ .id = "y", .w = .fit, .min_w = 30, .h = .grow, .max_h = 50 });
    }
    k.finish();
    const x = K.rectOf(k.byId("x", null).?);
    const y = K.rectOf(k.byId("y", null).?);
    try testing.expectEqual(@as(f32, 120), x.w);
    try testing.expectEqual(@as(f32, 30), y.w);
    try testing.expectEqual(@as(f32, 50), y.h);
    try testing.expectEqual(@as(f32, 300), y.y + y.h); // end-aligned
}

test "shrink: overflowing row shrinks the largest child to its floor; wrapped text gets taller" {
    var k = kit();
    defer k.deinit();
    k.reset();
    _ = k.begin(.{ .w = 120, .h = 200 }, .{ .w = 1000, .h = 1000 });
    {
        k.box(.{ .id = "r", .w = .grow, .h = .fit });
        defer k.end();
        k.leaf(.{ .id = "fixed", .w = .fixed, .wv = 40, .h = .fixed, .hv = 10 });
        k.textOpts("aaaa bbbb cccc dddd", .{ .wrap = true }, .{ .id = "wrap" }); // 114 wide natural
    }
    k.finish();
    const t = K.rectOf(k.byId("wrap", null).?);
    try testing.expectEqual(@as(f32, 80), t.w);
    try testing.expectEqual(@as(f32, 30), t.h); // "aaaa bbbb" / "cccc dddd"
    try testing.expectEqual(@as(f32, 30), K.rectOf(k.byId("r", null).?).h);
}

test "floating: anchored to parent and root, z order, capture by paint order; clip + scroll" {
    var k = kit();
    defer k.deinit();
    k.reset();
    _ = k.begin(.{ .w = 400, .h = 300 }, .{ .w = 400, .h = 300 });
    {
        k.box(.{ .id = "list", .tag = 1, .dir = .column, .w = .fixed, .wv = 100, .h = .fixed, .hv = 50, .clip = true, .scroll = .{ 0, 30 } });
        defer k.end();
        for (0..6) |i| k.leaf(.{ .id = "item", .idx = @intCast(i), .tag = 10 + @as(u32, @intCast(i)), .w = .grow, .h = .fixed, .hv = 20 });
        k.leaf(.{ .id = "pop", .tag = 99, .w = .fixed, .wv = 40, .h = .fixed, .hv = 40, .floating = .{ .parent_anchor = .{ 1, 0 }, .offset = .{ 5, 0 }, .z = 5 } });
    }
    k.leaf(.{ .id = "ovl", .tag = 7, .w = .fixed, .wv = 200, .h = .fixed, .hv = 100, .floating = .{ .to_root = true, .parent_anchor = top_center, .self_anchor = top_center, .offset = .{ 0, 10 }, .z = 10, .capture = true } });
    k.finish();
    var e = draw.Emitter{ .out = &.{}, .s = 2 };
    k.emit(&e, null);
    const pop = K.rectOf(k.byId("pop", null).?);
    try testing.expectEqual(Rect{ .x = 105, .y = 0, .w = 40, .h = 40 }, pop);
    const ovl = K.rectOf(k.byId("ovl", null).?);
    try testing.expectEqual(Rect{ .x = 100, .y = 10, .w = 200, .h = 100 }, ovl);
    // scrolled by 30: item 1 at y = 20-30 = -10 (partly clipped), item 2 at 10
    try testing.expectEqual(@as(f32, 10), K.rectOf(k.byId("item", 2).?).y);
    try testing.expect(k.visible(k.byId("item", 1).?));
    try testing.expect(!k.visible(k.byId("item", 5).?)); // below the clip
    try testing.expectEqual(@as(u32, 13), k.elems.items[k.hit(50, 45).?].o.tag.?); // item 3 spans 30..50 after scrolling
    // the overlay captures: a point inside it hits the overlay, not the item underneath
    const h = k.hit(150, 60).?;
    try testing.expectEqual(@as(u32, 7), k.elems.items[h].o.tag.?);
    // the floating pop (z 5) beats the list (z 0)
    try testing.expectEqual(@as(u32, 99), k.elems.items[k.hit(110, 5).?].o.tag.?);
}

test "duplicate ids are detected (debug assertion; counted when panics are off)" {
    var k = kit();
    defer k.deinit();
    k.panic_on_duplicate = false;
    k.reset();
    _ = k.begin(.{ .w = 100, .h = 100 }, .{ .w = 100, .h = 100 });
    k.leaf(.{ .id = "same" });
    k.leaf(.{ .id = "same" });
    k.leaf(.{ .id = "same", .idx = 1 });
    k.leaf(.{ .id = "same", .idx = 2 });
    k.finish();
    try testing.expectEqual(@as(u32, 1), k.duplicates);
}

test "hidden: the whole subtree is neither drawn, hit nor visible (UX audit F4)" {
    var k = kit();
    defer k.deinit();
    k.reset();
    _ = k.begin(.{ .w = 400, .h = 300 }, .{ .w = 400, .h = 300 });
    {
        k.box(.{ .id = "chip", .tag = 1, .hidden = true, .w = .fixed, .wv = 60, .h = .fixed, .hv = 20, .bg = tk.rgba(255, 0, 0, 255) });
        defer k.end();
        k.leaf(.{ .id = "inner", .tag = 2, .w = .fixed, .wv = 20, .h = .fixed, .hv = 10, .bg = tk.rgba(0, 255, 0, 255) });
    }
    k.finish();
    var buf: [8]draw.Instance = undefined;
    var e = draw.Emitter{ .out = &buf, .s = 2 };
    k.emit(&e, null);
    try testing.expectEqual(@as(usize, 0), e.n);
    try testing.expect(!k.visible(k.byId("chip", null).?));
    try testing.expect(!k.visible(k.byId("inner", null).?));
    try testing.expect(k.hit(5, 5) == null);
}
