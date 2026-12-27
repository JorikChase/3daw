//! plugspec (D180, the observer step of the clean-room split): per installed plug-in, with no
//! user data, load it in a sandboxed child, read its default state through the format's normal
//! get-state call, set each parameter to several values through the public parameter API, read
//! the state each time, and infer where and how each parameter is written (`blob.zig`). Each
//! finding is checked by a round trip: a value written into the default state using only the
//! finding, loaded into the plug-in, read back through the API.
//!
//! Writes `<out>/specs/<vendor>-<plugin>-<format>.json` + `.md`. The implementer step (3DAW
//! reading and writing these formats natively) works from these files only.
const std = @import("std");
const Io = std.Io;
const plugins = @import("plugins");
const common = @import("common.zig");
const blob = @import("blob.zig");
const harvest = @import("harvest.zig");
const T = plugins.types;

pub const Options = struct {
    out: []const u8,
    plugin_dirs: []const []const u8 = &.{},
    /// Explicit plug-ins (--au / --vst3 / --clap); empty = every installed VST3 and AU.
    explicit: []const T.Info = &.{},
    only: []const u8 = "",
    /// Include Apple's own AUs in the installed list.
    apple: bool = false,
    /// plugcheck's index.tsv: plug-ins used in the sets are studied first.
    used_index: []const u8 = "",
    force: bool = false,
    allow_licence: bool = false,
    dry_run: bool = false,
    /// Values per parameter (besides the default).
    values: u32 = 4,
    max_params: u32 = 4096,
    /// Per plug-in time budget; parameters past it are listed as not studied.
    budget_s: u32 = 20 * 60,
    /// Run one block of silence after every set (always done for VST3 and CLAP).
    process_all: bool = false,
    verbose: bool = false,
};

pub const Evidence = struct { set_to: f64, read_back: f64, display: []const u8, stored: []const u8 };

pub const RoundTrip = struct { target: f64, wrote: f64, read_back: f64, pass: bool };

pub const ParamSpec = struct {
    id: u32,
    name: []const u8,
    steps: u32,
    plain_min: f64,
    plain_max: f64,
    units: []const u8,
    default: f64,
    /// "located" / "changes bytes, encoding not found" / "not in the state" / "crashed…" / …
    result: []const u8,
    leaf: []const u8 = "",
    location: []const u8 = "",
    type: []const u8 = "",
    unit: []const u8 = "",
    confidence: []const u8 = "none",
    other_fits: u32 = 0,
    evidence: []const Evidence = &.{},
    round_trip: ?RoundTrip = null,
};

pub const Spec = struct {
    plugin: struct { name: []const u8, vendor: []const u8, format: []const u8, uid: []const u8, version: []const u8, path: []const u8 },
    method: []const u8 = "D180 black-box study: the public parameter API and the format's get/set-state calls only; no binary was read, decompiled or disassembled.",
    status: []const u8 = "ok",
    complete: bool = false,
    default_state_bytes: usize = 0,
    containers: []const []const u8 = &.{},
    /// Leaves whose bytes differ between two reads of an unchanged plug-in (timestamps, ids).
    volatile_leaves: []const []const u8 = &.{},
    params: []const ParamSpec = &.{},
    not_studied: u32 = 0,
    summary: struct { params: usize = 0, high: usize = 0, medium: usize = 0, opaque_bytes: usize = 0, not_in_state: usize = 0, crashed: usize = 0, round_trip_pass: usize = 0, round_trip_fail: usize = 0 } = .{},
};

fn fmtName(f: T.Format) []const u8 {
    return switch (f) {
        .vst3 => "vst3",
        .au => "au",
        .clap => "clap",
        else => "other",
    };
}

pub fn specBase(ar: std.mem.Allocator, out: []const u8, info: T.Info) ![]const u8 {
    const name = try std.fmt.allocPrint(ar, "{s}-{s}-{s}", .{ if (info.vendor.len > 0) info.vendor else "unknown", info.name, fmtName(info.format) });
    return std.fmt.allocPrint(ar, "{s}/specs/{s}", .{ out, try common.slug(ar, name) });
}

pub const Summary = struct { plugins: usize = 0, studied: usize = 0, already: usize = 0, skipped: usize = 0, failed: usize = 0, params: usize = 0, located: usize = 0, round_trip_pass: usize = 0, round_trip_fail: usize = 0 };

pub fn run(gpa: std.mem.Allocator, ar: std.mem.Allocator, io: Io, o: Options) !Summary {
    try common.checkOutDir(ar, io, o.out);
    var targets: std.ArrayList(T.Info) = .empty;
    if (o.explicit.len > 0) {
        try targets.appendSlice(ar, o.explicit);
    } else {
        const inst = try common.Installed.read(ar, io, o.plugin_dirs);
        for (inst.vst3) |x| try targets.append(ar, common.vst3InfoOf(ar, x));
        for (inst.au) |x| if (o.apple or !std.mem.endsWith(u8, x.uid, ":appl")) try targets.append(ar, x);
    }
    // used in the sets first
    var used: std.StringHashMapUnmanaged(void) = .empty;
    if (o.used_index.len > 0) if (harvest.readIndex(ar, io, std.fs.path.dirname(o.used_index) orelse ".")) |rows| {
        for (rows) |r| try used.put(ar, try std.ascii.allocUpperString(ar, r.id), {});
    } else |_| {};
    var ordered: std.ArrayList(T.Info) = .empty;
    for ([_]bool{ true, false }) |want| for (targets.items) |t| {
        if (o.only.len > 0 and std.ascii.indexOfIgnoreCase(t.name, o.only) == null and std.ascii.indexOfIgnoreCase(t.vendor, o.only) == null and std.ascii.indexOfIgnoreCase(t.uid, o.only) == null) continue;
        const u = used.contains(try std.ascii.allocUpperString(ar, t.uid));
        if (u == want) try ordered.append(ar, t);
    };

    var sum: Summary = .{ .plugins = ordered.items.len };
    var prog: common.Progress = .{ .total = ordered.items.len };
    if (!o.dry_run) common.startSandbox();
    for (ordered.items) |info| {
        const what = try std.fmt.allocPrint(ar, "{s} {s} ({s})", .{ fmtName(info.format), info.name, info.vendor });
        prog.begin(what);
        const b = try specBase(ar, o.out, info);
        const jp = try std.fmt.allocPrint(ar, "{s}.json", .{b});
        if (!o.force and specComplete(ar, io, jp)) {
            common.say("    already studied\n", .{});
            sum.already += 1;
            prog.end(false);
            continue;
        }
        const sk = common.skipFor(info.name, info.vendor, info.path, "", o.allow_licence);
        if (sk != .none) {
            common.say("    {s}\n", .{sk.label()});
            sum.skipped += 1;
            prog.end(false);
            continue;
        }
        if (o.dry_run) {
            common.say("    would study {s}\n", .{info.path});
            prog.end(false);
            continue;
        }
        var pa = std.heap.ArenaAllocator.init(gpa);
        defer pa.deinit();
        const spec = study(gpa, pa.allocator(), o, info) catch |e| switch (e) {
            error.OutOfMemory => return e,
            // one plug-in's failure is its result, not the end of the run
            else => Spec{
                .plugin = .{ .name = info.name, .vendor = info.vendor, .format = fmtName(info.format), .uid = info.uid, .version = info.version, .path = info.path },
                .status = try std.fmt.allocPrint(pa.allocator(), "error: {s}", .{@errorName(e)}),
            },
        };
        try writeSpec(pa.allocator(), io, b, spec);
        common.say("    {s}: {d} parameters, {d} located ({d} high), round trip {d} pass / {d} fail\n", .{ spec.status, spec.summary.params, spec.summary.high + spec.summary.medium, spec.summary.high, spec.summary.round_trip_pass, spec.summary.round_trip_fail });
        if (std.mem.eql(u8, spec.status, "ok")) sum.studied += 1 else sum.failed += 1;
        sum.params += spec.summary.params;
        sum.located += spec.summary.high + spec.summary.medium;
        sum.round_trip_pass += spec.summary.round_trip_pass;
        sum.round_trip_fail += spec.summary.round_trip_fail;
        prog.end(true);
    }
    return sum;
}

fn specComplete(ar: std.mem.Allocator, io: Io, path: []const u8) bool {
    const d = Io.Dir.cwd().readFileAlloc(io, path, ar, .limited(256 << 20)) catch return false;
    const v = std.json.parseFromSliceLeaky(struct { complete: bool }, ar, d, .{ .ignore_unknown_fields = true }) catch return false;
    return v.complete;
}

const Session = struct {
    gpa: std.mem.Allocator,
    info: T.Info,
    inst: ?*plugins.Instance = null,
    kills: u32 = 0,
    /// States in a row that never showed the value expected of them.
    misses: u32 = 0,
    /// How long after a change the state is read: raised once a plug-in proves to need it.
    wait_ms: u32 = 0,
    /// Parameter names that stayed out of the state even after a wait ("X (Reserved)" × 2,000).
    absent: std.StringHashMapUnmanaged(u32) = .empty,
    /// The plug-in crashed on its first silent blocks (some need a song position, which VST3/AU
    /// do not get from this host): studied without running audio.
    no_audio: bool = false,

    fn block(s: *Session, in: *plugins.Instance) void {
        if (!s.no_audio) common.processBlock(in);
    }

    fn ensure(s: *Session, ar: std.mem.Allocator) ![]const u8 {
        if (s.inst) |x| if (!x.crashed()) return "";
        if (s.inst != null) common.say("      the plug-in crashed: starting a fresh instance\n", .{});
        if (s.inst) |x| x.deinit();
        s.inst = null;
        s.kills = common.windowKills();
        return switch (common.loadFirst(s.gpa, ar, &.{s.info})) {
            .ok => |x| blk: {
                s.inst = x.inst;
                break :blk "";
            },
            .failed => |why| why,
        };
    }
    fn deinit(s: *Session) void {
        if (s.inst) |x| x.deinit();
    }
};

fn study(gpa: std.mem.Allocator, ar: std.mem.Allocator, o: Options, info: T.Info) !Spec {
    var spec: Spec = .{ .plugin = .{ .name = info.name, .vendor = info.vendor, .format = fmtName(info.format), .uid = info.uid, .version = info.version, .path = info.path } };
    var s: Session = .{ .gpa = gpa, .info = info };
    defer s.deinit();
    const why = try s.ensure(ar);
    if (why.len > 0) {
        spec.status = why;
        spec.complete = std.mem.indexOf(u8, why, "activation") == null; // try again once activated
        return spec;
    }
    const t_start = plugins.sys.nowNs();
    const process = o.process_all or info.format != .au;

    const def = s.inst.?.getState(ar) catch |e| {
        spec.status = try std.fmt.allocPrint(ar, "default state unreadable: {s}", .{@errorName(e)});
        return spec;
    };
    const def2 = s.inst.?.getState(ar) catch def;
    spec.default_state_bytes = def.len;
    const t0 = try blob.unwrap(ar, def);
    spec.containers = t0.containers;
    var volatile_mask: ?blob.Tree = null;
    if (!std.mem.eql(u8, def, def2)) {
        const t2 = try blob.unwrap(ar, def2);
        volatile_mask = t2;
        var vl: std.ArrayList([]const u8) = .empty;
        for (t0.leaves) |l| if (t2.find(l.path)) |j| if (!std.mem.eql(u8, t2.leaves[j].bytes, l.bytes)) try vl.append(ar, l.path);
        spec.volatile_leaves = vl.items;
    }
    // through the same load as before every parameter: some plug-ins report other values until then
    for (0..2) |_| {
        s.inst.?.setState(def) catch {};
        for (0..4) |_| s.block(s.inst.?);
        if (s.inst.?.crashed()) {
            s.no_audio = true;
            const again = try s.ensure(ar);
            if (again.len > 0) {
                spec.status = again;
                return spec;
            }
        }
    }
    const params = try s.inst.?.params(ar);
    var out: std.ArrayList(ParamSpec) = .empty;
    for (params, 0..) |p, pi| {
        if (pi >= o.max_params or plugins.sys.nowNs() - t_start > @as(u64, o.budget_s) * std.time.ns_per_s) {
            spec.not_studied = @intCast(params.len - pi);
            break;
        }
        if (o.verbose) common.say("      param {d}/{d} {s}\n", .{ pi + 1, params.len, p.name });
        var ps: ParamSpec = .{ .id = p.id, .name = p.name, .steps = p.steps, .plain_min = p.plain_min, .plain_max = p.plain_max, .units = p.units, .default = p.default, .result = "" };
        const reload = try s.ensure(ar);
        if (reload.len > 0) {
            ps.result = reload;
            try out.append(ar, ps);
            spec.status = reload;
            break;
        }
        studyParam(ar, &s, p, def, volatile_mask, process, o.values, &ps) catch |e| {
            var d = if (s.inst) |x| common.deathReason(x, s.kills) else "";
            if (e == error.Hung) {
                d = "hung (stopped answering in process)";
                if (s.inst) |x| x.deinit(); // quit, then SIGKILL after 2 s
                s.inst = null;
            }
            ps.result = if (d.len > 0) try std.fmt.allocPrint(ar, "{s} while studying this parameter", .{d}) else try std.fmt.allocPrint(ar, "error: {s}", .{@errorName(e)});
            if (std.mem.indexOf(u8, d, "activation") != null) {
                try out.append(ar, ps);
                spec.status = d;
                break;
            }
        };
        try out.append(ar, ps);
        // back to the default state for the next parameter
        if (s.inst) |x| if (!x.crashed()) {
            load(&s, x, def, p.id, p.value, 1e-3) catch {};
        };
    }
    spec.params = out.items;
    for (out.items) |ps| {
        spec.summary.params += 1;
        if (std.mem.eql(u8, ps.confidence, "high")) spec.summary.high += 1;
        if (std.mem.eql(u8, ps.confidence, "medium")) spec.summary.medium += 1;
        if (std.mem.eql(u8, ps.confidence, "low")) spec.summary.opaque_bytes += 1;
        if (std.mem.eql(u8, ps.result, "not in the state")) spec.summary.not_in_state += 1;
        if (std.mem.indexOf(u8, ps.result, "crashed") != null or std.mem.indexOf(u8, ps.result, "hung") != null) spec.summary.crashed += 1;
        if (ps.round_trip) |rt| {
            if (rt.pass) spec.summary.round_trip_pass += 1 else spec.summary.round_trip_fail += 1;
        }
    }
    spec.complete = std.mem.eql(u8, spec.status, "ok");
    return spec;
}

/// Sets a state and waits until `id` reads `want`. Some plug-ins queue the state once audio runs
/// and load it a few blocks later; the host's copy of the values is then only refreshed by the
/// next set-state, so a miss sets the same state once more. A plug-in that keeps missing (it does
/// not take the state) stops getting the long wait.
fn load(s: *Session, in: *plugins.Instance, state: []const u8, id: u32, want: f64, tol: f64) !void {
    for (0..2) |_| {
        try in.setState(state);
        const tries: usize = if (s.misses < 40) 16 else 4;
        for (0..tries) |i| {
            if (in.crashed()) return error.Crashed;
            if (in.getParamNow(id)) |v| if (@abs(v - want) <= tol) {
                s.misses = 0;
                return;
            };
            s.block(in);
            if (i > 1) _ = plugins.sys.usleep(4000);
        }
    }
    s.misses += 1;
}

fn sampleValues(ar: std.mem.Allocator, p: T.Param, n: u32) ![]f64 {
    var l: std.ArrayList(f64) = .empty;
    if (p.steps > 0) {
        const st: f64 = @floatFromInt(p.steps);
        const k = @min(p.steps + 1, n + 1);
        var i: u32 = 0;
        while (i < k) : (i += 1) {
            const step = @round(@as(f64, @floatFromInt(i)) * st / @as(f64, @floatFromInt(@max(1, k - 1))));
            const v = step / st;
            if (@abs(v - p.value) > 1e-6) try l.append(ar, v);
        }
    } else {
        const base = [_]f64{ 0, 1, 0.25, 0.75, 0.5, 0.1, 0.9, 0.33 };
        for (base) |v| if (l.items.len < n and @abs(v - p.value) > 1e-3) try l.append(ar, v);
    }
    return l.items;
}

const slow_ms = 80;

fn studyParam(ar: std.mem.Allocator, s: *Session, p: T.Param, def: []const u8, vm: ?blob.Tree, process: bool, nvals: u32, ps: *ParamSpec) !void {
    const in = s.inst.?;
    // a state can be several hundred kB, read once per value: only the findings outlive this
    var scratch = std.heap.ArenaAllocator.init(s.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var samples: std.ArrayList(blob.Sample) = .empty;
    var tb: [256]u8 = undefined;
    const d0 = try ar.dupe(u8, in.valueToText(p.id, p.value, &tb) orelse "");
    try samples.append(ar, .{ .norm = p.value, .display = d0, .blob = def });
    var sets: std.ArrayList(f64) = .empty;
    try sets.append(ar, p.value);
    const values = try sampleValues(ar, p, nvals);
    const m: blob.ParamMeta = .{ .steps = p.steps, .plain_min = p.plain_min, .plain_max = p.plain_max };
    var f: blob.Finding = .{};
    // some plug-ins copy a change into their state a little later, on a thread of their own: a
    // value that moved but is nowhere in the state gets a second look after a wait
    const known_absent = (s.absent.get(p.name) orelse 0) >= 2;
    for ([_]u32{ if (known_absent) 0 else s.wait_ms, slow_ms }, 0..) |wait_ms, pass| {
        if (pass == 1) {
            if (f.where != .none or s.wait_ms > 0) break;
            const moved = for (samples.items[1..]) |smp| {
                if (smp.norm != samples.items[0].norm) break true;
            } else false;
            if (!moved or known_absent) break;
            samples.shrinkRetainingCapacity(1);
            sets.shrinkRetainingCapacity(1);
        }
        // one change thrown away: right after a load, the first state read can still be the old one
        if (values.len > 1) {
            if (!in.setParamNow(p.id, values[values.len - 1])) return error.SetFailed;
            if (process) s.block(in);
            _ = try in.getState(sa);
        }
        for (values) |v| {
            if (!in.setParamNow(p.id, v)) return error.SetFailed;
            if (process) {
                const m0 = in.missedBlocks();
                s.block(in);
                if (in.missedBlocks() != m0) return error.Hung; // stuck in process: replaced below
            }
            if (in.crashed()) return error.Crashed;
            const got = in.getParamNow(p.id) orelse return error.Crashed;
            const disp = try ar.dupe(u8, in.valueToText(p.id, got, &tb) orelse "");
            if (wait_ms > 0) {
                s.block(in);
                _ = plugins.sys.usleep(wait_ms * 1000);
            }
            const b = try in.getState(sa);
            try samples.append(ar, .{ .norm = got, .display = disp, .blob = b });
            try sets.append(ar, v);
        }
        f = try blob.infer(sa, def, samples.items, m, vm);
        if (pass == 1 or s.wait_ms > 0) {
            if (f.where == .none) {
                const n = try s.absent.getOrPutValue(ar, p.name, 0);
                n.value_ptr.* += 1;
            } else s.wait_ms = slow_ms;
        }
    }
    ps.confidence = @tagName(f.confidence);
    ps.leaf = try ar.dupe(u8, f.leaf);
    ps.other_fits = f.also;
    var ev: std.ArrayList(Evidence) = .empty;
    for (samples.items, sets.items) |smp, v| try ev.append(ar, .{ .set_to = v, .read_back = smp.norm, .display = smp.display, .stored = try ar.dupe(u8, try storedAt(sa, smp.blob, f)) });
    ps.evidence = ev.items;
    switch (f.where) {
        .none => {
            var moved = false;
            for (samples.items[1..]) |smp| if (smp.norm != samples.items[0].norm) {
                moved = true;
            };
            ps.result = if (moved) "not in the state" else "value did not change through the API (read-only or fixed)";
            return;
        },
        .opaque_bytes => |w| {
            ps.result = "changes bytes, encoding not found";
            ps.location = try std.fmt.allocPrint(ar, "bytes {d}..{d}{s}", .{ w.first, w.last, if (w.length_changes) " (the length changes)" else "" });
            return;
        },
        .binary => |w| {
            ps.location = try std.fmt.allocPrint(ar, "offset {d} (0x{x})", .{ w.offset, w.offset });
            ps.type = w.enc.label();
        },
        .text => |w| {
            ps.location = try std.fmt.allocPrint(ar, "key {s}", .{w.key});
            ps.type = if (w.enc != .text) w.enc.label() else if (w.boolean) "text boolean (true/false)" else if (w.decimals) |d| try std.fmt.allocPrint(ar, "text decimal number ({d} decimals as written by default)", .{d}) else "text integer";
        },
    }
    ps.result = "located";
    ps.unit = f.unit.label();

    // round trip: write a fresh value into the default state using only the finding
    var target: f64 = if (p.steps > 0) (if (p.value < 0.5) 1.0 else 0.0) else (if (@abs(p.value - 0.3) < 0.05) 0.7 else 0.3);
    if (p.steps > 1) target = @round(target * @as(f64, @floatFromInt(p.steps))) / @as(f64, @floatFromInt(p.steps));
    // written as a whole number in normalised units: a switch, only its ends mean anything
    if (f.where == .text and f.where.text.decimals == null and f.where.text.enc == .text and f.unit == .normalized) target = if (p.value < 0.5) 1 else 0;
    const stored: ?f64 = switch (f.unit) {
        .normalized => target,
        .plain => p.plain_min + target * (p.plain_max - p.plain_min),
        .step => @round(target * @as(f64, @floatFromInt(p.steps))),
        .display => blob.displayNumber(in.valueToText(p.id, target, &tb) orelse ""),
        // no formula: write what the sample furthest from the default stored, expect its value back
        .sampled => blk: {
            const base = (try numberAt(sa, def, f)) orelse break :blk null;
            var best: ?f64 = null;
            for (samples.items[1..]) |smp| {
                const x = (try numberAt(sa, smp.blob, f)) orelse continue;
                if (x == base or (best != null and @abs(smp.norm - p.value) <= @abs(target - p.value))) continue;
                best = x;
                target = smp.norm;
            }
            break :blk best;
        },
    };
    const sv = stored orelse return;
    // from the default, so that a state the plug-in ignores cannot pass on the last sample's value
    load(s, in, def, p.id, p.value, 1e-3) catch return;
    const before = in.getParamNow(p.id) orelse return;
    if (@abs(before - target) <= 1e-3) {
        ps.result = "located; not round-trip checked (the plug-in kept the value after its default state was set)";
        return;
    }
    const nb = blob.write(sa, def, f, sv) catch |e| {
        ps.round_trip = .{ .target = target, .wrote = sv, .read_back = -1, .pass = false };
        ps.result = try std.fmt.allocPrint(ar, "located; round trip could not write: {s}", .{@errorName(e)});
        return;
    };
    const tol: f64 = if (p.steps > 0) 0.5 / @as(f64, @floatFromInt(p.steps)) else if (f.unit == .display) 0.02 else 2e-3;
    load(s, in, nb, p.id, target, tol) catch {
        ps.round_trip = .{ .target = target, .wrote = sv, .read_back = -1, .pass = false };
        return;
    };
    const back = in.getParamNow(p.id) orelse -1;
    // or the same setting by name: a stepped parameter may report the middle of its step (0.995 for 1)
    var bufs: [3][256]u8 = undefined;
    const shown = in.valueToText(p.id, back, &bufs[0]) orelse "";
    const same_text = shown.len > 0 and @abs(back - target) < 0.05 and std.mem.eql(u8, shown, in.valueToText(p.id, target, &bufs[1]) orelse "") and !std.mem.eql(u8, shown, in.valueToText(p.id, p.value, &bufs[2]) orelse "");
    ps.round_trip = .{ .target = target, .wrote = sv, .read_back = back, .pass = @abs(back - target) <= tol or same_text };
    if (!ps.round_trip.?.pass) {
        // the value fitted the samples but does not drive the plug-in: a coincidence, or a copy
        ps.confidence = "low";
        ps.result = "located, but the round trip failed (a coincidence or a derived copy?)";
    }
}

/// The number a named-value finding reads in `b`.
fn numberAt(ar: std.mem.Allocator, b: []const u8, f: blob.Finding) !?f64 {
    if (f.where != .text) return null;
    const t = try blob.unwrap(ar, b);
    const L = t.leaves[t.find(f.leaf) orelse return null];
    for (try blob.fieldsOf(ar, L.kind, L.bytes)) |x| if (std.mem.eql(u8, x.key, f.where.text.key)) return blob.fieldNumber(x.enc, L.bytes[x.off..][0..x.len]);
    return null;
}

/// The stored value at the finding's location in `b`, as text (hex for binary).
fn storedAt(ar: std.mem.Allocator, b: []const u8, f: blob.Finding) ![]const u8 {
    if (f.leaf.len == 0) return "";
    const t = try blob.unwrap(ar, b);
    const li = t.find(f.leaf) orelse return "";
    const L = t.leaves[li].bytes;
    switch (f.where) {
        .binary => |w| {
            if (w.offset + w.enc.size() > L.len) return "";
            return std.fmt.allocPrint(ar, "{x} = {d}", .{ L[w.offset..][0..w.enc.size()], w.enc.decode(L[w.offset..][0..w.enc.size()]) });
        },
        .text => |w| {
            const fs = try blob.fieldsOf(ar, t.leaves[li].kind, L);
            for (fs) |x| if (std.mem.eql(u8, x.key, w.key)) {
                const v = L[x.off..][0..x.len];
                return if (x.enc == .text) v else std.fmt.allocPrint(ar, "{x} = {d}", .{ v, blob.fieldNumber(x.enc, v) orelse 0 });
            };
            return "";
        },
        .opaque_bytes => |w| {
            if (w.first >= L.len) return "";
            return std.fmt.allocPrint(ar, "{x}", .{L[w.first..@min(L.len, w.last + 1, w.first + 32)]});
        },
        .none => return "",
    }
}

fn writeSpec(ar: std.mem.Allocator, io: Io, base: []const u8, spec: Spec) !void {
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(base).?);
    const js = try std.json.Stringify.valueAlloc(ar, spec, .{ .whitespace = .indent_2 });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(ar, "{s}.json", .{base}), .data = js });

    var md: std.ArrayList(u8) = .empty;
    const p = spec.plugin;
    try md.print(ar, "# {s} — {s} ({s}) state format\n\n", .{ p.name, p.vendor, p.format });
    try md.print(ar, "- Id: `{s}`, version {s}\n- Status: {s}{s}\n- {s}\n- Default state: {d} bytes\n\n", .{ p.uid, if (p.version.len > 0) p.version else "?", spec.status, if (spec.complete) "" else " (incomplete)", spec.method, spec.default_state_bytes });
    try md.appendSlice(ar, "## Containers\n\n");
    if (spec.containers.len == 0) try md.appendSlice(ar, "- none recognised: one opaque blob\n");
    for (spec.containers) |c| try md.print(ar, "- {s}\n", .{c});
    if (spec.volatile_leaves.len > 0) {
        try md.appendSlice(ar, "\nChanges between two reads with nothing changed (ignored in the diffs): ");
        for (spec.volatile_leaves) |v| try md.print(ar, "`{s}` ", .{v});
        try md.appendSlice(ar, "\n");
    }
    const s = spec.summary;
    try md.print(ar, "\n## Summary\n\n{d} parameters studied{s}: {d} located with high confidence, {d} medium, {d} change bytes in an unknown encoding, {d} not in the state, {d} crashed or hung the plug-in. Round trip: {d} pass, {d} fail.\n\n", .{ s.params, if (spec.not_studied > 0) try std.fmt.allocPrint(ar, " ({d} not studied: time budget or --max-params)", .{spec.not_studied}) else "", s.high, s.medium, s.opaque_bytes, s.not_in_state, s.crashed, s.round_trip_pass, s.round_trip_fail });
    try md.appendSlice(ar, "## Parameters\n\n| id | name | leaf | location | type | unit | confidence | round trip |\n|---|---|---|---|---|---|---|---|\n");
    for (spec.params) |q| {
        const rt = if (q.round_trip) |r| try std.fmt.allocPrint(ar, "{s} ({d:.4} → {d:.4})", .{ if (r.pass) "pass" else "FAIL", r.target, r.read_back }) else "";
        try md.print(ar, "| {d} | {s} | `{s}` | {s} | {s} | {s} | {s} | {s} |\n", .{ q.id, q.name, q.leaf, if (q.location.len > 0) q.location else q.result, q.type, q.unit, q.confidence, rt });
    }
    try md.appendSlice(ar, "\n## Evidence\n\nPer parameter: value set through the API → value read back, display string, stored value at the location.\n\n");
    for (spec.params) |q| {
        if (q.evidence.len == 0) continue;
        try md.print(ar, "- **{s}** ({s})", .{ q.name, q.result });
        for (q.evidence) |e| try md.print(ar, "; {d:.4}→{d:.4} \"{s}\" `{s}`", .{ e.set_to, e.read_back, e.display, e.stored });
        try md.appendSlice(ar, "\n");
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(ar, "{s}.md", .{base}), .data = md.items });
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const build_opts = @import("harvest_test");

test "plugspec: the CLAP test plug-in's gain is a float64 LE in plain units at offset 4" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const io = testing.io;
    const info: T.Info = .{ .format = .clap, .uid = "com.3daw.test.delay-gain", .name = "3DAW Test Delay-Gain", .vendor = "3DAW", .path = build_opts.testplug };
    common.startSandbox();
    const spec = try study(gpa, ar, .{ .out = "/nonexistent" }, info);
    try testing.expectEqualStrings("ok", spec.status);
    var gain: ?ParamSpec = null;
    for (spec.params) |q| if (std.mem.eql(u8, q.name, "Gain")) {
        gain = q;
    };
    const g = gain.?;
    try testing.expectEqualStrings("high", g.confidence);
    try testing.expectEqualStrings("offset 4 (0x4)", g.location);
    try testing.expectEqualStrings("float64 little-endian", g.type);
    try testing.expect(std.mem.startsWith(u8, g.unit, "plain"));
    try testing.expect(g.round_trip.?.pass);
    try testing.expect(spec.containers.len > 0); // the "TDTP" tag
    _ = io;
}

test "plugspec: Apple AUDelay through JUCE (ClassInfo plist), round trips pass" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    if (plugins.juce.api() == null) return error.SkipZigTest;
    common.startSandbox();
    const info: T.Info = .{ .format = .au, .uid = "aufx:dely:appl", .name = "AUDelay", .vendor = "Apple", .path = "AudioUnit:Effects/aufx,dely,appl" };
    const spec = try study(gpa, ar, .{ .out = "/nonexistent", .values = 3 }, info);
    try testing.expectEqualStrings("ok", spec.status);
    try testing.expect(spec.summary.params >= 3);
    try testing.expect(spec.summary.high >= 1);
    try testing.expectEqual(@as(usize, 0), spec.summary.round_trip_fail);
    try testing.expect(spec.summary.round_trip_pass >= 1);
}
