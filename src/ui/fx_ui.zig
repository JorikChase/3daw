//! M5 FX device panel (D16): one generic editor for every native FX kind, built from the
//! `core.fx` param tables on the D55 layout kit. Columns of "name · bar · value" rows; click sets,
//! drag adjusts (Shift = fine), wheel nudges, double-click resets to the default. Every edit is a
//! `set_fx_param` command (coalesced per drag, so one gesture = one undo step). A gain-reduction
//! meter (per band for the multiband) reads `Status.fx_gr`. The compressor has a "Key" chip that
//! cycles its sidechain through the other tracks (`set_sidechain`). D36: no animation; D6: our look.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const pui = @import("params_ui.zig");
const skin = @import("skin.zig");
const cfx = @import("console_fx.zig");
const delay_ui = @import("delay_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Id = core.Id;
const F = core.fx;
const LK = vw.LK;

pub const col_w: f32 = 232;
pub const row_h: f32 = 18;
/// Narrowest parameter column that still shows name, bar and value (UX audit F2).
pub const col_min: f32 = 160;

/// Height of the parameter grid in a device column `panel_h` tall (title row included).
/// Height from which a Tune device shows its graph editor (the D67 tool area).
pub const tune_graph_min_h: f32 = 300;

pub fn gridH(panel_h: f32) f32 {
    return @max(0, panel_h - Layout.panel_title_h - 44);
}

/// Parameter columns a device of `kind` needs at this height.
pub fn columns(kind: core.fx.Kind, panel_h: f32) usize {
    const n = F.panelCount(kind);
    const rows: usize = @max(1, @as(usize, @intFromFloat(gridH(panel_h) / row_h)));
    return (n + rows - 1) / rows;
}

/// Minimum width reserved for the inline visualizer beside parameter columns.
fn vizMinW(kind: core.fx.Kind) f32 {
    return switch (kind) {
        .delay => 200,
        .compressor, .limiter, .saturator, .autofilter, .lofi, .modfx, .deesser, .gate_trans, .utility => 140,
        else => 0,
    };
}

/// Width that fits every parameter column at `col_min` (devices_ui raises its minimum to it,
/// so a crowded rack scrolls instead of clipping a column to a stub).
pub fn fitWidth(kind: core.fx.Kind, panel_h: f32) f32 {
    return 24 + @as(f32, @floatFromInt(columns(kind, panel_h))) * col_min + vizMinW(kind);
}

pub fn kindName(k: core.project.DeviceKind) []const u8 {
    return switch (k) {
        .compressor => "Compressor",
        .delay => "Delay",
        .saturator => "Saturator",
        .limiter => "Limiter",
        .multiband => "Multiband",
        .tune => "Tune",
        .reverb => "Reverb",
        .utility => "Utility",
        .modfx => "Modulation",
        .autofilter => "Auto-Filter",
        .deesser => "De-Esser",
        .gate_trans => "Gate / Transient",
        .lofi => "Lo-Fi",
        .arpeggiator => "Arpeggiator",
        .chord => "Chord",
        .scale_lock => "Scale Lock",
        .scope => "Vectorscope",
        .correlation => "Correlation",
        .spectrum => "Spectrum",
        .loudness => "Loudness",
        .width => "Stereo Width",
        .sampler => "Sampler",
        .drums => "Sampler Rack",
        .specimen => "Specimen",
        .fm => "FM Synth",
        .station => "Synth Station",
        else => "?",
    };
}

const MeterCtx = struct { t: *const tk.Tokens, db: f32, color: ?tk.Rgba = null };

/// Gain reduction bar: grows from the left by |dB| over a 24 dB scale (expansion in another tone).
fn drawGr(ctx: ?*const anyopaque, e: *draw.Emitter, r: draw.Rect, clip: draw.Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    if (skin.framed(c.t)) return skin.grLed(e, c.t, r, c.db, 24, if (c.db > 0) c.t.state_warn else (c.color orelse c.t.accent), clip);
    e.rect(r, c.t.surface_inset, c.t.radius_sm, clip);
    const u = std.math.clamp(@abs(c.db) / 24, 0, 1);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w * u, .h = r.h }, if (c.db > 0) c.t.state_warn else c.t.accent, c.t.radius_sm, clip);
}

fn grOf(v: *const View, dev: Id) [3]f32 {
    for (v.status.fx_gr) |g| if (g.dev == dev) return g.gr;
    return .{ 0, 0, 0 };
}

pub fn body(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, did: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    // ---- Reverb: its own Pro-R-style panel (D61)
    if (dev.kind == .reverb) return @import("reverb_ui.zig").body(v, L, p, tr, dev, did);
    // ---- D79 analysis devices: their own displays (scope, correlation, spectrum, loudness, width)
    if (core.project.fxKind(dev.kind)) |fk| if (F.isAnalysis(fk)) return @import("analysis_ui.zig").body(v, L, p, tr, dev, did);
    if (dev.kind == .station) return vw.station.rackBody(v, dev, did);
    const kind = core.project.fxKind(dev.kind) orelse return;
    // hidden state params (Tune's voicing curve) trail the visible ones
    const ss = F.specs(kind)[0..F.panelCount(kind)];
    const framed = skin.framed(t);
    const neon = t.look.neon(skin.toolNamed(@tagName(dev.kind)));
    // header row: name, sidechain key (compressor), gain reduction
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .gap = 8, .cross = .center });
        defer k.end();
        // Console: the module tab ("01 COMPRESSOR") carries the name; the text keeps its width. The
        // tab is wider than the name, so the Key button starts clear of it, in every look alike (a
        // look never moves a control)
        k.text(kindName(dev.kind), .{ .face = .sm, .color = if (framed) 0 else t.text_primary });
        if (dev.kind == .compressor) k.leaf(.{ .w = .fixed, .wv = 24 });
        if (dev.kind == .compressor) {
            const key_name = if (dev.sidechain != core.project.none)
                (if (p.trackIndex(dev.sidechain)) |ki| p.tracks.items[ki].name.slice() else "?")
            else
                "own input";
            wg.button(k, t, LK.Opts{
                .id = k.fmt("{s}.sidechain", .{did}),
                .tag = .{ .fx_key = dev.id },
                .role = "button",
                .name = "Sidechain",
                .value = k.fmt("{{\"track\":{d},\"name\":\"{s}\"}}", .{ dev.sidechain, key_name }),
                .actions = "[\"click\"]",
                .w = .fixed,
                .wv = 150,
                .h = .fixed,
                .hv = 16,
            }, k.fmt("Key: {s}", .{key_name}), dev.sidechain != core.project.none, t.accent);
        }
        k.leaf(.{ .w = .grow });
        if (dev.kind == .tune) @import("tune_ui.zig").readout(v, dev, did, grOf(v, dev.id));
        if (dev.kind == .compressor or dev.kind == .limiter or dev.kind == .multiband or dev.kind == .deesser or dev.kind == .gate_trans) {
            const gr = grOf(v, dev.id);
            const nb: usize = if (dev.kind == .multiband) 3 else 1;
            for (0..nb) |b| {
                k.leaf(.{
                    .id = k.fmt("{s}.gr.{d}", .{ did, b }),
                    .role = "meter",
                    .name = "Gain reduction",
                    .value = k.fmt("{{\"db\":{d:.2}}}", .{gr[b]}),
                    .w = .fixed,
                    .wv = if (nb == 1) 120 else 46,
                    .h = .fixed,
                    .hv = 10,
                    .custom = drawGr,
                    .custom_ctx = k.keep(MeterCtx, .{ .t = t, .db = gr[b], .color = neon }),
                });
            }
            k.textOpts(k.fmt("{d:.1} dB", .{gr[0]}), .{ .face = .micro, .color = t.text_dim }, .{ .readout = true });
        }
    }
    // Tune in a tall area (the D67 editor): four rows of params, the graph editor below
    const tune_graph = dev.kind == .tune and L.panel.h >= tune_graph_min_h;
    // with the graph below, enough rows (at least four) that every column keeps col_min: in a
    // narrow tool area three squeezed columns ran their values into the next column's names
    // ("ChromFormant"; polish-3)
    const fit_cols: usize = @max(1, @as(usize, @intFromFloat((L.panel.w - 24) / col_min)));
    const tune_rows: usize = @max(4, (ss.len + fit_cols - 1) / fit_cols);
    // a tool area (D67) insets the device 12 pt more than the rack: without it the last row was
    // cut to a 10 pt sliver by the area's bottom edge (polish-3)
    const grid_h = if (tune_graph) @as(f32, @floatFromInt(tune_rows)) * row_h + 2 else @max(0, gridH(L.panel.h) - if (v.tool_emit) @as(f32, 12) else 0);
    const rows: usize = @max(1, @as(usize, @intFromFloat(grid_h / row_h)));
    const cols = (ss.len + rows - 1) / rows;
    // M5 layout: columns share the device's width (at most col_w each), leaving room for the
    // inline Echo / Dynamics / Saturator visualizer whenever the panel is wide enough so columns
    // never drop below col_min.
    const want_viz = vizMinW(kind);
    const cols_f: f32 = @floatFromInt(@max(cols, 1));
    const inner_w = @max(1, L.panel.w - 24);
    const viz_reserve: f32 = if (want_viz > 0 and inner_w >= cols_f * col_min + 110)
        @min(want_viz, inner_w - cols_f * col_min)
    else
        0;
    const cw = @max(1, @min(col_w, (inner_w - viz_reserve) / cols_f));
    const name_w = @round(cw * 96 / col_w);
    const bar_w = @round(cw * 70 / col_w);
    k.box(.{ .w = .grow, .h = .fixed, .hv = grid_h, .clip = true });
    var grid_open = true;
    defer if (grid_open) k.end();
    var i: usize = 0;
    for (0..cols) |_| {
        k.box(.{ .w = .fixed, .wv = cw, .h = .grow, .dir = .column, .clip = true }); // nothing spills into the next column
        defer k.end();
        var r: usize = 0;
        while (r < rows and i < ss.len) : ({
            r += 1;
            i += 1;
        }) {
            const s = ss[i];
            const x = dev.fx[i];
            const addr: core.ParamAddr = .{ .owner = dev.id, .param = @intCast(i) };
            const u = if (pui.live(v, addr)) |lv| lv.value else F.toNorm(s, x);
            var buf: [32]u8 = undefined;
            const disp = F.format(kind, i, x, &buf);
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 4, .cross = .center });
            defer k.end();
            k.box(.{ .w = .fixed, .wv = name_w, .h = .fixed, .hv = row_h - 3, .clip = true, .cross = .center });
            k.text(s.name, .{ .face = .micro, .color = t.text_secondary });
            k.end();
            k.leaf(.{
                .id = k.fmt("{s}.param.{d}", .{ did, i }),
                .tag = .{ .fx_param = .{ .dev = dev.id, .param = @intCast(i) } },
                .role = "slider",
                .name = s.name,
                .value = k.fmt("{{\"current\":{d:.4},\"real\":{d:.4},\"min\":{d},\"max\":{d},\"unit\":\"{s}\",\"display\":\"{s}\"}}", .{ u, x, s.min, s.max, s.unit, disp }),
                .actions = "[\"click\",\"drag\",\"scroll\",\"double_click\"]",
                .w = .fixed,
                .wv = bar_w,
                .h = .fixed,
                .hv = row_h - 6,
                .custom = wg.drawBar,
                .custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = u, .color = neon }),
            });
            k.textOpts(k.fmt("{s}", .{disp}), .{ .face = .micro, .color = t.text_dim }, .{ .value_of = .{ .fx_param = .{ .dev = dev.id, .param = @intCast(i) } } });
        }
    }
    if (tune_graph) {
        k.end();
        grid_open = false;
        // header 18 + two 12 px gaps + the device box padding and its 12 px inset in the area
        const gh = L.panel.h - Layout.panel_title_h - 18 - grid_h - 56;
        @import("tune_ui.zig").graph(v, p, tr, dev, did, L.panel.w - 24, gh);
        return;
    }
    // native instruments: zone map / pads / specimen orbs in the width the columns leave
    if (F.isInstrument(kind)) {
        @import("inst_ui.zig").display(v, p, tr, dev, did);
        return;
    }
    // Bespoke Echo v2 visualization panel beside the Delay parameter columns (all 42 themes)
    if (dev.kind == .delay) {
        var dc: delay_ui.Ctx = .{
            .t = t,
            .fx = undefined,
            .n_fx = @min(dev.fx.len, 24),
            .gr = grOf(v, dev.id),
            .bpm = p.tempo_bpm,
            .bpb = p.beats_per_bar,
            .color = neon,
            .bypass = dev.bypass,
        };
        for (0..dc.n_fx) |j| dc.fx[j] = dev.fx[j];
        k.leaf(.{ .w = .grow, .h = .grow, .custom = delay_ui.draw_, .custom_ctx = k.keep(delay_ui.Ctx, dc) });
        return;
    }
    // Live bespoke displays for Dynamics, Saturator & all 6 Wave 3 FX in ALL themes
    // (Studio Dark/Light + Console/Terminal/Field/Minimal/3die), and Tune pitch grid in framed skins.
    if (framed or dev.kind == .compressor or dev.kind == .limiter or dev.kind == .multiband or dev.kind == .saturator or dev.kind == .autofilter or dev.kind == .lofi or dev.kind == .modfx or dev.kind == .deesser or dev.kind == .gate_trans or dev.kind == .utility) {
        var c: cfx.Ctx = .{ .t = t, .kind = dev.kind, .fx = undefined, .n_fx = @min(dev.fx.len, 32), .gr = grOf(v, dev.id), .hist = undefined, .n_hist = 0, .color = neon, .bypass = dev.bypass };
        for (0..c.n_fx) |j| c.fx[j] = dev.fx[j];
        const h = v.console_hist.push(dev.id, c.gr);
        @memcpy(c.hist[0..h.len], h);
        c.n_hist = h.len;
        if (dev.kind == .tune) {
            var nb: [8]u8 = undefined;
            const nc = @import("tune_ui.zig").noteAndCents(c.gr, &nb);
            c.note_len = @min(nc.name.len, c.note_buf.len);
            @memcpy(c.note_buf[0..c.note_len], nc.name[0..c.note_len]);
            c.cents = nc.cents;
        }
        k.leaf(.{ .w = .grow, .h = .grow, .custom = cfx.draw_, .custom_ctx = k.keep(cfx.Ctx, c) });
    }
}

fn setNorm(v: *View, dev: *const core.Device, param: u32, u: f32, key: u64) void {
    const kind = core.project.fxKind(dev.kind) orelse return;
    const ss = F.specs(kind);
    if (param >= ss.len) return;
    v.edit(.{ .set_fx_param = .{ .device = dev.id, .param = param, .value = F.fromNorm(ss[param], u) } }, key);
}

fn devOf(p: *const core.Project, id: Id) ?*const core.Device {
    const loc = p.findDevice(id) orelse return null;
    return &p.tracks.items[loc.track].devices.items[loc.device];
}

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32, y: f32) void {
    switch (target) {
        .fx_param => |fp| {
            const d = devOf(p, fp.dev) orelse return;
            const kind = core.project.fxKind(d.kind) orelse return;
            const ss = F.specs(kind);
            if (fp.param >= ss.len) return;
            const s = ss[fp.param];
            switch (s.scale) {
                .toggle => return setNorm(v, d, fp.param, if (d.fx[fp.param] >= 0.5) 0 else 1, 0),
                .choice => {
                    const n: f32 = @floatFromInt(s.choices.len);
                    const nx = @mod(d.fx[fp.param] + 1, n);
                    return v.edit(.{ .set_fx_param = .{ .device = d.id, .param = fp.param, .value = nx } }, 0);
                },
                else => {},
            }
            const r = (v.findNode(target) orelse return).rect;
            // UX audit F13: a press never changes the value (it used to jump to the pointer, so
            // a stray click moved a threshold); the drag is relative from the current value and
            // reads both axes like every other value control (A4: Live drags numbers vertically)
            const u = if (pui.live(v, .{ .owner = d.id, .param = fp.param })) |lv| lv.value else F.toNorm(s, d.fx[fp.param]);
            const key = v.dragKey(11, fp.dev ^ (@as(u64, fp.param) << 48));
            v.drag = .{ .fx_param = .{ .dev = fp.dev, .param = fp.param, .x0 = x, .y0 = y, .v0 = u, .w = @max(r.w, 60), .key = key } };
        },
        .fx_key => |id| {
            // cycle: own input → each other track → own input
            const d = devOf(p, id) orelse return;
            const own = (p.findDevice(id) orelse return).track;
            var next: Id = core.project.none;
            var take = d.sidechain == core.project.none;
            for (p.tracks.items, 0..) |*t, i| {
                if (i == own) continue;
                if (take) {
                    next = t.id;
                    break;
                }
                if (t.id == d.sidechain) take = true;
            }
            v.edit(.{ .set_sidechain = .{ .device = id, .track = next } }, 0);
        },
        .loud_apply => |id| @import("analysis_ui.zig").applyLoudnessGain(v, p, id),
        else => {},
    }
}

pub fn pointerDrag(v: *View, p: *const core.Project, x: f32, y: f32, shift: bool) void {
    const d = switch (v.drag) {
        .fx_param => |d| d,
        else => return,
    };
    const dev = devOf(p, d.dev) orelse return;
    const k: f32 = if (shift) 0.1 else 1;
    setNorm(v, dev, d.param, std.math.clamp(d.v0 + v.valueDelta(d.x0, d.y0, x, y) / d.w * k, 0, 1), d.key);
}

pub fn wheel(v: *View, p: *const core.Project, fp: anytype, dy: f32, shift: bool) void {
    const d = devOf(p, fp.dev) orelse return;
    const kind = core.project.fxKind(d.kind) orelse return;
    const ss = F.specs(kind);
    if (fp.param >= ss.len) return;
    const u = F.toNorm(ss[fp.param], d.fx[fp.param]);
    setNorm(v, d, fp.param, std.math.clamp(u - dy * (if (shift) @as(f32, 0.001) else 0.005), 0, 1), v.dragKey(12, fp.dev ^ (@as(u64, fp.param) << 48)));
}
