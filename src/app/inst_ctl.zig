//! Native instruments in the app (docs/instruments.md): adding samples (one copy per project),
//! factory and user presets, live readouts. MCP: instrument_sample_add / _preset_list /
//! _preset_load / _preset_save / _readout (mcp.InstRequest).
//!
//! Preset file (JSON, user presets in `<user dir>/instrument-presets/<kind>/<name>.json`):
//!   {"format":"3daw-instrument","version":1,"kind":"drums","name":"…","category":"…",
//!    "params":[{"name":"Volume","value":-3}, …],            // by param name (fx specs)
//!    "zones":[{"sample":"factory:kick"} | {"file":"/abs.wav"}, root, lo_key, …, "pad":0],
//!    "pads":[{"index":0,"note":36,"name":"Kick","choke":0,"params":[…]}]}
//! Factory presets are the same structure in code; their samples are generated (no sample files
//! ship), written once into the project's media folder when a preset first uses them.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const mcp = @import("mcp");
const app_mod = @import("app.zig");

const App = app_mod.App;
const F = core.fx;
const P = core.project;
const Stringify = std.json.Stringify;
const Io = std.Io;

// The preset format, factory samples and factory presets are shared with the plugin builds
// (src/fxplug, D71) and live in io.inst_preset.
const ip = io_mod.inst_preset;
pub const Pv = ip.Pv;
pub const ZoneP = ip.ZoneP;
pub const PadP = ip.PadP;
pub const Preset = ip.Preset;
pub const factory = ip.factory;
pub const genSample = ip.genSample;
const genLength = ip.genLength;
const fs_gen = ip.fs_gen;
const kindOf = ip.kindOf;
const valueOf = ip.valueOf;

// ------------------------------------------------------------------ handling

fn userDir(app: *const App, buf: []u8) ![]const u8 {
    if (app.panels_dir) |pd| return std.fmt.bufPrint(buf, "{s}/../instrument-presets", .{pd});
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return error.NoHome;
    return std.fmt.bufPrint(buf, "{s}/Library/Application Support/3DAW/instrument-presets", .{home});
}

pub fn handle(app: *App, r: mcp.InstRequest, a: std.mem.Allocator, s: *Stringify) !void {
    switch (r.op) {
        .sample_add => {
            const z = try sampleAdd(app, r);
            try s.write(.{ .zone = z.zone, .media = z.media, .pad = z.pad });
        },
        .preset_list => {
            try s.beginArray();
            for (factory) |pr| if (r.kind.len == 0 or std.mem.eql(u8, r.kind, pr.kind)) try s.write(.{ .name = pr.name, .kind = pr.kind, .factory = true, .category = pr.category });
            for (try userPresets(app, a, r.kind)) |pr| try s.write(.{ .name = pr.name, .kind = pr.kind, .factory = false, .category = pr.category });
            try s.endArray();
        },
        .preset_load => {
            const n = try presetLoad(app, a, r.device, r.name);
            try s.write(.{ .ok = true, .name = r.name, .zones = n.zones, .pads = n.pads, .missing = n.missing });
        },
        .preset_save => {
            const path = try presetSave(app, a, r.device, r.name);
            try s.write(.{ .ok = true, .path = path });
        },
        .advance => {
            if (app.audio_running) return error.Unsupported;
            try app.syncEngine();
            const n = @min(r.samples, 480_000);
            var l: [512]f32 = undefined;
            var rr: [512]f32 = undefined;
            var done: u32 = 0;
            while (done < n) {
                const m = @min(512, n - done);
                app.engine.processCycle(&.{}, l[0..m], rr[0..m]);
                done += m;
            }
            try s.write(.{ .ok = true, .samples = done, .playhead = app.engine.playheadTick() });
        },
        .readout => {
            const loc = app.project.findDevice(r.device) orelse return error.NotFound;
            const d = app.project.tracks.items[loc.track].devices.items[loc.device];
            const g: [3]f32 = if (app.engine.slots.fxs.find(r.device)) |b| b.grDb() else .{ 0, 0, 0 };
            switch (d.kind) {
                .sampler => try s.write(.{ .kind = "sampler", .level = g[0], .voices = g[1], .last_key = g[2] }),
                .drums => try s.write(.{ .kind = "drums", .level = g[0], .last_pad = g[1] }),
                .specimen => try s.write(.{ .kind = "specimen", .level = g[0], .centroid_hz = g[1], .lfo = g[2] }),
                .fm => try s.write(.{ .kind = "fm", .level = g[0], .voices = g[1] }),
                .station => try s.write(.{ .kind = "station", .available = @import("engine").graph.fx.station.available, .level = g[0], .voices = g[1], .last_key = g[2] }),
                else => return error.BadValue,
            }
        },
        .station_params => {
            const loc = app.project.findDevice(r.device) orelse return error.NotFound;
            const d = &app.project.tracks.items[loc.track].devices.items[loc.device];
            if (d.kind != .station) return error.BadValue;
            const S = core.station;
            const Row = struct { i: usize, name: []const u8, value: f32, text: []const u8, min: f32, max: f32, automatable: bool, choices: []const []const u8 };
            var out: std.ArrayList(Row) = .empty;
            for (S.specs, 0..) |sp, i| {
                const nm = S.label(&d.fx, i, try a.alloc(u8, 96));
                if (r.name.len > 0) {
                    if (std.ascii.indexOfIgnoreCase(nm, r.name) == null and std.ascii.indexOfIgnoreCase(sp.name, r.name) == null) continue;
                } else if (!S.inUse(&d.fx, i)) continue;
                const ch = S.choicesOf(&d.fx, i);
                try out.append(a, .{ .i = i, .name = nm, .value = d.fx[i], .text = S.text(&d.fx, i, d.fx[i], try a.alloc(u8, 64)), .min = sp.min, .max = sp.max, .automatable = sp.automatable, .choices = if (i >= S.route0 and i < S.wt0) &.{} else ch });
                if (out.items.len >= 400) break;
            }
            try s.write(.{ .available = @import("engine").graph.fx.station.available, .total = S.n, .params = out.items });
        },
        .rack_load, .rack_swap, .rack_pad_set, .rack_state => return @import("rack_ctl.zig").handle(app, r, a, s),
    }
}

pub const Added = struct { zone: core.Id, media: core.MediaId, pad: ?u8 };

pub fn sampleAdd(app: *App, r: mcp.InstRequest) !Added {
    const loc = app.project.findDevice(r.device) orelse return error.NotFound;
    const kind = app.project.tracks.items[loc.track].devices.items[loc.device].kind;
    if (kind != .sampler and kind != .drums) return error.BadValue;
    const media = try app.mediaForFile(r.path);
    // the project may have changed (import publishes): look the device up again
    const loc2 = app.project.findDevice(r.device) orelse return error.NotFound;
    const t = &app.project.tracks.items[loc2.track];
    var pad: ?u8 = null;
    if (kind == .drums) pad = r.pad orelse blk: {
        // the first pad (lowest index) without a sample
        var best: ?u8 = null;
        for (t.pads.items) |pd| if (pd.device == r.device) {
            var used = false;
            for (t.zones.items) |z| used = used or (z.device == r.device and z.pad == pd.index);
            if (!used and (best == null or pd.index < best.?)) best = pd.index;
        };
        break :blk best orelse return error.BadValue; // every pad has a sample: give `pad`
    };
    const m = app.project.findMedia(media) orelse return error.NotFound;
    const xf: u32 = @intFromFloat(@min(@as(f64, r.xfade_ms) * 0.001 * m.sample_rate, @as(f64, @floatFromInt(m.frames / 3))));
    const c: core.Command = .{ .add_zone = .{
        .device = r.device,
        .media = media,
        .pad = pad,
        .root = r.root orelse 60,
        .lo_key = r.lo_key orelse 0,
        .hi_key = r.hi_key orelse 127,
        .lo_vel = r.lo_vel orelse 1,
        .hi_vel = r.hi_vel orelse 127,
        .rr = r.rr,
        .loop = r.loop,
        .loop_start = if (r.loop) xf else 0,
        .loop_end = if (r.loop) m.frames else 0,
        .xfade = if (r.loop) xf else 0,
    } };
    const res = try app.applyCommand(c);
    return .{ .zone = res.created, .media = media, .pad = pad };
}

/// D117 browser Sounds: the factory presets, then the user's (index = the browser key's offset).
pub fn allPresets(app: *const App, a: std.mem.Allocator) ![]const Preset {
    var out: std.ArrayList(Preset) = .empty;
    try out.appendSlice(a, &factory);
    try out.appendSlice(a, try userPresets(app, a, ""));
    return out.items;
}

fn userPresets(app: *const App, a: std.mem.Allocator, kind: []const u8) ![]Preset {
    var out: std.ArrayList(Preset) = .empty;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const base = userDir(app, &db) catch return out.items;
    for ([_][]const u8{ "sampler", "drums", "specimen", "station" }) |k| {
        if (kind.len > 0 and !std.mem.eql(u8, kind, k)) continue;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = std.fmt.bufPrint(&pb, "{s}/{s}", .{ base, k }) catch continue;
        var dir = Io.Dir.cwd().openDir(app.io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(app.io);
        var it = dir.iterate();
        while (it.next(app.io) catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
            const text = dir.readFileAlloc(app.io, e.name, a, .limited(4 << 20)) catch continue;
            const pr = std.json.parseFromSliceLeaky(Preset, a, text, .{ .ignore_unknown_fields = true }) catch continue;
            if (!std.mem.eql(u8, pr.format, "3daw-instrument")) continue;
            try out.append(a, pr);
        }
    }
    return out.items;
}

fn findPreset(app: *const App, a: std.mem.Allocator, name: []const u8) !Preset {
    for (try userPresets(app, a, "")) |pr| if (std.mem.eql(u8, pr.name, name)) return pr; // user presets shadow factory ones
    for (factory) |pr| if (std.mem.eql(u8, pr.name, name)) return pr;
    return error.NotFound;
}

pub const Loaded = struct { zones: usize, pads: usize, missing: usize };

pub fn presetLoad(app: *App, a: std.mem.Allocator, device: core.Id, name: []const u8) !Loaded {
    const pr = try findPreset(app, a, name);
    const loc0 = app.project.findDevice(device) orelse return error.NotFound;
    const d0 = app.project.tracks.items[loc0.track].devices.items[loc0.device];
    const want = kindOf(pr.kind) orelse return error.BadValue;
    if (d0.kind != want) return error.BadValue;
    const fk = P.fxKind(want).?;
    const key: u64 = std.hash.Wyhash.hash(device, name) | 1;
    var out: Loaded = .{ .zones = 0, .pads = 0, .missing = 0 };
    // samples first (imports publish and must not split the undo step)
    const media = try a.alloc(?core.MediaId, pr.zones.len);
    for (pr.zones, media) |zp, *mo| {
        mo.* = null;
        if (std.mem.startsWith(u8, zp.sample, "factory:")) {
            const nm = zp.sample["factory:".len..];
            const n = genLength(nm);
            if (n == 0) {
                out.missing += 1;
                continue;
            }
            const l = try a.alloc(f32, n);
            const r = try a.alloc(f32, n);
            if (!genSample(nm, l, r)) {
                out.missing += 1;
                continue;
            }
            var nb: [64]u8 = undefined;
            const fname = try std.fmt.bufPrint(&nb, "factory-{s}", .{nm});
            mo.* = try app.generatedMedia(fname, &.{ l, r }, fs_gen);
        } else if (zp.file.len > 0) {
            mo.* = app.mediaForFile(zp.file) catch blk: {
                out.missing += 1;
                break :blk null;
            };
        }
    }
    // params: every param to the preset's value or its default
    const loc = app.project.findDevice(device) orelse return error.NotFound;
    for (F.specs(fk), 0..) |sp, i| {
        // read again each time: a station's type change resets what depends on it
        const cur = &app.project.tracks.items[loc.track].devices.items[loc.device].fx;
        const def = if (want == .station) (if (core.station.dynOf(cur, i)) |y| y.def else sp.def) else sp.def;
        const v = F.clampReal(sp, valueOf(pr.params, sp.name) orelse def);
        if (v != cur[i]) _ = try app.applyGrouped(.{ .set_fx_param = .{ .device = device, .param = @intCast(i), .value = v } }, key, false);
    }
    // zones: the old ones go
    while (true) {
        const t = &app.project.tracks.items[(app.project.findDevice(device) orelse return error.NotFound).track];
        const old = for (t.zones.items) |z| {
            if (z.device == device) break z.id;
        } else break;
        _ = try app.applyGrouped(.{ .remove_zone = .{ .zone = old } }, key, false);
    }
    // pads (drums): every preset pad set; pads the preset does not name return to defaults
    if (want == .drums) {
        for (pr.pads) |pp| {
            var pid = padId(app, device, pp.index);
            while (pid == null) {
                _ = try app.applyGrouped(.{ .add_pad = .{ .device = device } }, key, false);
                pid = padId(app, device, pp.index);
                if (pid == null and padCount(app, device) >= P.max_pads) return error.BadValue;
            }
            _ = try app.applyGrouped(.{ .set_pad = .{ .pad = pid.?, .note = pp.note, .name = core.Name.from(pp.name), .choke = pp.choke, .mute = pp.mute, .solo = pp.solo } }, key, false);
            try setPadParams(app, pid.?, pp.params, key);
            out.pads += 1;
        }
        const t = &app.project.tracks.items[(app.project.findDevice(device) orelse return error.NotFound).track];
        var ids: std.ArrayList(core.Id) = .empty;
        for (t.pads.items) |pd| if (pd.device == device) {
            var named = false;
            for (pr.pads) |pp| named = named or pp.index == pd.index;
            if (!named) try ids.append(a, pd.id);
        };
        for (ids.items) |pid| try setPadParams(app, pid, &.{}, key);
    }
    for (pr.zones, media) |zp, mo| {
        const m = mo orelse continue;
        _ = app.applyGrouped(.{ .add_zone = .{ .device = device, .media = m, .pad = zp.pad, .root = zp.root, .lo_key = zp.lo_key, .hi_key = zp.hi_key, .lo_vel = zp.lo_vel, .hi_vel = zp.hi_vel, .rr = zp.rr, .gain_db = zp.gain_db, .tune = zp.tune, .loop = zp.loop, .loop_start = zp.loop_start, .loop_end = zp.loop_end, .xfade = zp.xfade, .start = zp.start, .end = zp.end } }, key, false) catch {
            out.missing += 1;
            continue;
        };
        out.zones += 1;
    }
    try app.syncEngine();
    return out;
}

fn padId(app: *const App, device: core.Id, index: u8) ?core.Id {
    for (app.project.tracks.items) |t| for (t.pads.items) |pd| if (pd.device == device and pd.index == index) return pd.id;
    return null;
}
fn padCount(app: *const App, device: core.Id) usize {
    var n: usize = 0;
    for (app.project.tracks.items) |t| for (t.pads.items) |pd| {
        n += @intFromBool(pd.device == device);
    };
    return n;
}

fn setPadParams(app: *App, pid: core.Id, pvs: []const Pv, key: u64) !void {
    const pl = P.findPad(&app.project, pid) orelse return error.NotFound;
    const cur = app.project.tracks.items[pl.track].pads.items[pl.index].p;
    for (F.pad_specs, 0..) |sp, i| {
        const v = F.clampReal(sp, valueOf(pvs, sp.name) orelse sp.def);
        if (v != cur[i]) _ = try app.applyGrouped(.{ .set_pad_param = .{ .pad = pid, .param = @intCast(i), .value = v } }, key, false);
    }
}

/// The device as a preset (params by name; zones reference the media file's absolute path).
pub fn presetOf(app: *const App, a: std.mem.Allocator, device: core.Id, name: []const u8) !Preset {
    const loc = app.project.findDevice(device) orelse return error.NotFound;
    const t = &app.project.tracks.items[loc.track];
    const d = t.devices.items[loc.device];
    const fk = P.fxKind(d.kind) orelse return error.BadValue;
    if (!F.isInstrument(fk)) return error.BadValue;
    var params: std.ArrayList(Pv) = .empty;
    for (F.specs(fk), 0..) |sp, i| try params.append(a, .{ .name = sp.name, .value = d.fx[i] });
    var zones: std.ArrayList(ZoneP) = .empty;
    for (t.zones.items) |z| if (z.device == device) {
        const m = app.project.findMedia(z.media) orelse continue;
        const base = std.fs.path.basename(m.path.slice());
        // factory samples stay generated; anything else by absolute path (no copy)
        var zp: ZoneP = .{ .pad = if (z.pad == P.no_pad) null else z.pad, .root = z.root, .lo_key = z.lo_key, .hi_key = z.hi_key, .lo_vel = z.lo_vel, .hi_vel = z.hi_vel, .rr = z.rr, .gain_db = z.gain_db, .tune = z.tune, .loop = z.loop, .loop_start = z.loop_start, .loop_end = z.loop_end, .xfade = z.xfade, .start = z.start, .end = z.end };
        if (std.mem.indexOf(u8, base, "-factory-")) |fi| {
            zp.sample = try std.fmt.allocPrint(a, "factory:{s}", .{base[fi + "-factory-".len .. base.len - 4]});
        } else {
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const rel = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ app.folder, m.path.slice() });
            zp.file = Io.Dir.cwd().realPathFileAlloc(app.io, rel, a) catch try a.dupe(u8, rel);
        }
        try zones.append(a, zp);
    };
    var pads: std.ArrayList(PadP) = .empty;
    for (t.pads.items) |pd| if (pd.device == device) {
        var pv: std.ArrayList(Pv) = .empty;
        for (F.pad_specs, 0..) |sp, i| if (pd.p[i] != sp.def) try pv.append(a, .{ .name = sp.name, .value = pd.p[i] });
        try pads.append(a, .{ .index = pd.index, .note = pd.note, .name = try a.dupe(u8, pd.name.slice()), .choke = pd.choke, .params = pv.items, .mute = pd.mute, .solo = pd.solo });
    };
    return .{ .kind = @tagName(d.kind), .name = name, .category = "User", .params = params.items, .zones = zones.items, .pads = pads.items };
}

pub fn presetSave(app: *App, a: std.mem.Allocator, device: core.Id, name: []const u8) ![]const u8 {
    if (name.len == 0 or name.len > 64 or std.mem.indexOfAny(u8, name, "/\\:") != null or name[0] == '.') return error.BadValue;
    const pr = try presetOf(app, a, device, name);
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const base = try userDir(app, &db);
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, pr.kind });
    try Io.Dir.cwd().createDirPath(app.io, dir);
    const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ dir, name });
    const text = try std.json.Stringify.valueAlloc(a, pr, .{ .whitespace = .indent_2 });
    try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = text });
    return path;
}

// ------------------------------------------------------------------ tests

test "factory samples: every preset sample generates, is finite and not silent" {
    const gpa = std.testing.allocator;
    for (factory) |pr| for (pr.zones) |z| {
        const nm = z.sample["factory:".len..];
        const n = genLength(nm);
        try std.testing.expect(n > 0);
        const l = try gpa.alloc(f32, n);
        defer gpa.free(l);
        const r = try gpa.alloc(f32, n);
        defer gpa.free(r);
        try std.testing.expect(genSample(nm, l, r));
        var pk: f32 = 0;
        for (l) |x| {
            try std.testing.expect(std.math.isFinite(x));
            pk = @max(pk, @abs(x));
        }
        try std.testing.expect(pk > 0.05 and pk < 1.5);
    };
    // every factory param name exists in its kind's table
    for (factory) |pr| {
        const fk = P.fxKind(kindOf(pr.kind).?).?;
        for (pr.params) |pv| {
            var ok = false;
            for (F.specs(fk)) |sp| ok = ok or std.ascii.eqlIgnoreCase(sp.name, pv.name);
            if (!ok) std.debug.print("unknown param {s} in {s}\n", .{ pv.name, pr.name });
            try std.testing.expect(ok);
        }
        for (pr.pads) |pp| for (pp.params) |pv| {
            var ok = false;
            for (F.pad_specs) |sp| ok = ok or std.ascii.eqlIgnoreCase(sp.name, pv.name);
            try std.testing.expect(ok);
        };
    }
}

// ---- D142 Specimen Lab: `.specimen.json` export / import (io.specimen_file)

const sf = io_mod.specimen_file;

/// Write the Specimen `device` to `path`.
pub fn specimenExport(app: *App, a: std.mem.Allocator, device: core.Id, path: []const u8) !void {
    const loc = app.project.findDevice(device) orelse return error.NotFound;
    const d = &app.project.tracks.items[loc.track].devices.items[loc.device];
    if (d.kind != .specimen) return error.BadValue;
    const text = try sf.toJson(a, d);
    try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = text });
}

/// Load `path` onto the Specimen `device`: its slots, then its params, as one undo step.
pub fn specimenImport(app: *App, a: std.mem.Allocator, device: core.Id, path: []const u8) !sf.Patch {
    const loc = app.project.findDevice(device) orelse return error.NotFound;
    if (app.project.tracks.items[loc.track].devices.items[loc.device].kind != .specimen) return error.BadValue;
    const text = try Io.Dir.cwd().readFileAlloc(app.io, path, a, .limited(4 << 20));
    const pt = try sf.fromJson(a, text);
    const key: u64 = std.hash.Wyhash.hash(device ^ 0xD142, path) | 1;
    const n = F.specs(.specimen).len;
    const Cur = struct {
        fn fx(ap: *App, dev: core.Id) *const [F.max_params]f32 {
            const l = ap.project.findDevice(dev).?;
            return &ap.project.tracks.items[l.track].devices.items[l.device].fx;
        }
        fn setAll(ap: *App, dev: core.Id, want: []const f32, k: u64, count: usize) !void {
            for (0..count) |i| if (fx(ap, dev)[i] != want[i]) {
                _ = try ap.applyGrouped(.{ .set_fx_param = .{ .device = dev, .param = @intCast(i), .value = want[i] } }, k, false);
            };
        }
    };
    for (pt.slots, 0..) |sl, k| {
        if (sl.used) {
            try Cur.setAll(app, device, &sl.fx, key, n);
            _ = try app.applyGrouped(.{ .specimen_slot = .{ .device = device, .slot = @intCast(k), .op = .store } }, key, false);
        } else {
            const l = app.project.findDevice(device).?;
            if (app.project.tracks.items[l.track].devices.items[l.device].slots[k].used)
                _ = try app.applyGrouped(.{ .specimen_slot = .{ .device = device, .slot = @intCast(k), .op = .clear } }, key, false);
        }
    }
    try Cur.setAll(app, device, &pt.fx, key, n);
    app.history.labelLast(key, "import_specimen");
    try app.syncEngine();
    return pt;
}

/// The Lab's Export / Import buttons: a file dialog, then the file.
pub fn specimenFile(app: *App, device: core.Id, op: @FieldType(@FieldType(app_mod.ui.Request, "specimen_file"), "op")) !void {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    switch (op) {
        .save => {
            const loc = app.project.findDevice(device) orelse return error.NotFound;
            const seed: u32 = @intFromFloat(app.project.tracks.items[loc.track].devices.items[loc.device].fx[F.specimen.seed_a]);
            const name = try std.fmt.allocPrint(a, "Specimen-{d}.{s}", .{ seed, sf.ext });
            const dest = (try app.saveFile(a, .{ .kind = .other, .title = "Export Specimen", .name = name, .ext = sf.ext })) orelse return app.say("No file chosen", .{});
            try specimenExport(app, a, device, dest);
            app.say("Specimen exported: {s}", .{dest});
        },
        .open => {
            const paths = try app.openFiles(a, .{ .kind = .other, .title = "Import Specimen", .exts = &.{"json"} });
            if (paths.len == 0) return app.say("No file chosen", .{});
            const pt = try specimenImport(app, a, device, paths[0]);
            if (pt.from_prototype)
                app.say("Specimen imported from a browser-prototype patch ({d} settings had no counterpart)", .{pt.dropped})
            else
                app.say("Specimen imported: {s}", .{paths[0]});
        },
    }
}
