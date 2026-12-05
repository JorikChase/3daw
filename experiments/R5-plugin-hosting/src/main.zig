//! R5 experiment — Zig program that loads one VST3, one AU and one CLAP plugin installed on this
//! Mac and runs a test buffer through each, OFFLINE (no audio device is opened).
//!   VST3 + AU  → libtdaw_pluginhost.dylib (C ABI shim over JUCE 9 headless hosting)
//!   CLAP       → native Zig host (src/clap_host.zig), no JUCE involved
//! Scanning runs in a child process per plugin (crash isolation demo).
//! SPDX-License-Identifier: AGPL-3.0-or-later
const std = @import("std");
const c = @import("c");
const clap = @import("clap_host.zig");
const sys = @import("sys.zig");
const k = @import("clap_c");

const SR: f64 = 48000.0;
const BLOCK: u32 = 512;
const LEN: u32 = 2 * 48000; // 2 s test buffer
const SINE_START: u32 = 12000; // 0.25 s
const SINE_END: u32 = 60000; // 1.25 s

const Format = enum { vst3, au, clap };

const Target = struct {
    label: []const u8,
    fmt: Format,
    path: [:0]const u8,
    au_codes: ?[3][:0]const u8 = null, // AU by four-char codes instead of a path
};

const Result = struct {
    ok: bool = false,
    err: [256]u8 = @splat(0),
    name: [128]u8 = @splat(0),
    vendor: [128]u8 = @splat(0),
    version: [64]u8 = @splat(0),
    num_in: i32 = 0,
    num_out: i32 = 0,
    latency: i64 = 0,
    tail_s: f64 = 0,
    num_params: i64 = 0,
    state_bytes: i64 = -1,
    load_ms: f64 = 0,
    avg_us: f64 = 0,
    max_us: f64 = 0,
    in_rms: f64 = 0,
    out_rms: f64 = 0,
    out_peak: f64 = 0,
    impulse_at: i64 = -1, // first output sample above -60 dBFS
    out: ?[]f32 = null, // left channel, for cross-format comparison
};

fn nowNs() u64 {
    var ts: sys.timespec = undefined;
    _ = sys.clock_gettime(sys.CLOCK_MONOTONIC_RAW, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

fn zstr(buf: []const u8) []const u8 {
    return std.mem.sliceTo(buf, 0);
}

fn setZ(dst: []u8, s: []const u8) void {
    const n = @min(dst.len - 1, s.len);
    @memcpy(dst[0..n], s[0..n]);
    dst[n] = 0;
}

/// Test signal: impulse (0.5) at sample 0, 1 kHz sine at -12 dBFS from 0.25 s to 1.25 s, then silence (tail).
fn testSignal(i: u32) f32 {
    if (i == 0) return 0.5;
    if (i >= SINE_START and i < SINE_END) {
        const t = @as(f64, @floatFromInt(i - SINE_START)) / SR;
        return @floatCast(0.25 * @sin(2.0 * std.math.pi * 1000.0 * t));
    }
    return 0;
}

fn analyse(r: *Result, outL: []const f32, block_ns: []const u64) void {
    var sum_in: f64 = 0;
    var sum_out: f64 = 0;
    var peak: f64 = 0;
    for (outL, 0..) |s, i| {
        const x = testSignal(@intCast(i));
        sum_in += x * x;
        sum_out += @as(f64, s) * s;
        peak = @max(peak, @abs(@as(f64, s)));
        if (r.impulse_at < 0 and @abs(s) > 0.001) r.impulse_at = @intCast(i);
    }
    r.in_rms = @sqrt(sum_in / @as(f64, @floatFromInt(outL.len)));
    r.out_rms = @sqrt(sum_out / @as(f64, @floatFromInt(outL.len)));
    r.out_peak = peak;
    var tot: u64 = 0;
    var mx: u64 = 0;
    for (block_ns) |ns| {
        tot += ns;
        mx = @max(mx, ns);
    }
    r.avg_us = @as(f64, @floatFromInt(tot)) / @as(f64, @floatFromInt(block_ns.len)) / 1000.0;
    r.max_us = @as(f64, @floatFromInt(mx)) / 1000.0;
}

// ------------------------------------------------------------------ JUCE shim path (VST3, AU)
var latency_events: u32 = 0;
fn onChange(_: ?*anyopaque, _: ?*c.tdaw_plugin, kind: i32) callconv(.c) void {
    if (kind == 1) latency_events += 1;
}

fn runShim(host: *c.tdaw_host, t: Target, alloc: std.mem.Allocator) Result {
    var r = Result{};
    const t0 = nowNs();
    var desc: c.tdaw_plugin_desc = undefined;
    const fmt: c.tdaw_format = if (t.fmt == .vst3) c.TDAW_FORMAT_VST3 else c.TDAW_FORMAT_AU;
    const n = if (t.au_codes) |a|
        c.tdaw_find_au(host, a[0].ptr, a[1].ptr, a[2].ptr, &desc)
    else
        c.tdaw_scan(host, fmt, t.path.ptr, &desc, 1);
    if (n <= 0) {
        _ = std.fmt.bufPrint(&r.err, "scan failed ({d})", .{n}) catch {};
        return r;
    }
    var err: [256]u8 = @splat(0);
    const p = c.tdaw_plugin_create(host, &desc, SR, BLOCK, &err, err.len) orelse {
        _ = std.fmt.bufPrint(&r.err, "create failed: {s}", .{zstr(&err)}) catch {};
        return r;
    };
    defer c.tdaw_plugin_destroy(p);
    c.tdaw_plugin_set_change_callback(p, onChange, null);
    _ = c.tdaw_plugin_prepare(p, SR, BLOCK, 2, 2, 1);
    r.load_ms = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;

    setZ(&r.name, zstr(&desc.name));
    setZ(&r.vendor, zstr(&desc.vendor));
    setZ(&r.version, zstr(&desc.version));
    r.num_in = c.tdaw_plugin_num_inputs(p);
    r.num_out = c.tdaw_plugin_num_outputs(p);
    r.latency = c.tdaw_plugin_latency_samples(p);
    r.tail_s = c.tdaw_plugin_tail_seconds(p);
    r.num_params = c.tdaw_plugin_num_params(p);

    // state round trip (what the project / CRDT will store as an opaque blob)
    const sz = c.tdaw_plugin_get_state(p, null, 0);
    if (sz > 0) {
        const blob = alloc.alloc(u8, @intCast(sz)) catch unreachable;
        defer alloc.free(blob);
        r.state_bytes = c.tdaw_plugin_get_state(p, blob.ptr, sz);
        _ = c.tdaw_plugin_set_state(p, blob.ptr, sz);
    } else r.state_bytes = sz;

    const nch: usize = @intCast(@max(2, @max(r.num_in, r.num_out)));
    const bufs = alloc.alloc([BLOCK]f32, nch) catch unreachable;
    defer alloc.free(bufs);
    var ptrs: [32][*]f32 = undefined;
    for (bufs, 0..) |*b, i| ptrs[i] = b;

    const outL = alloc.alloc(f32, LEN) catch unreachable;
    const nblocks = (LEN + BLOCK - 1) / BLOCK;
    const block_ns = alloc.alloc(u64, nblocks) catch unreachable;
    defer alloc.free(block_ns);

    var pos: u32 = 0;
    var bi: usize = 0;
    while (pos < LEN) : (bi += 1) {
        const frames = @min(BLOCK, LEN - pos);
        // signal on the main bus (ch 0-1) only; sidechain / extra bus channels get silence
        for (bufs, 0..) |*b, ci| for (0..frames) |f| {
            b[f] = if (ci < 2) testSignal(pos + @as(u32, @intCast(f))) else 0;
        };
        const s = nowNs();
        c.tdaw_plugin_process(p, @ptrCast(&ptrs), @intCast(nch), @intCast(frames), null, 0);
        block_ns[bi] = nowNs() - s;
        @memcpy(outL[pos .. pos + frames], bufs[0][0..frames]);
        pos += frames;
    }
    c.tdaw_host_pump(host, 0); // deliver any latency-change notifications
    analyse(&r, outL, block_ns);
    r.out = outL;
    r.ok = true;
    return r;
}

// ------------------------------------------------------------------ native CLAP path
fn runClap(t: Target, alloc: std.mem.Allocator) Result {
    var r = Result{};
    const t0 = nowNs();
    var p = clap.Plugin.load(t.path, null) catch |e| {
        _ = std.fmt.bufPrint(&r.err, "clap load: {s}", .{@errorName(e)}) catch {};
        return r;
    };
    defer p.deinit();
    p.activate(SR, BLOCK) catch |e| {
        _ = std.fmt.bufPrint(&r.err, "clap activate: {s}", .{@errorName(e)}) catch {};
        return r;
    };
    r.load_ms = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
    setZ(&r.name, zstr(&p.name));
    setZ(&r.vendor, zstr(&p.vendor));
    setZ(&r.version, zstr(&p.version));
    r.num_in = @intCast(p.num_in);
    r.num_out = @intCast(p.num_out);
    r.latency = p.latencySamples();
    r.tail_s = @as(f64, @floatFromInt(p.tailSamples())) / SR;
    r.num_params = p.numParams();
    r.state_bytes = p.stateSize();

    const ni: usize = p.num_in;
    const no: usize = p.num_out;
    const ib = alloc.alloc([BLOCK]f32, ni) catch unreachable;
    const ob = alloc.alloc([BLOCK]f32, no) catch unreachable;
    var ip: [32][*]f32 = undefined;
    var op: [32][*]f32 = undefined;
    for (ib, 0..) |*b, i| ip[i] = b;
    for (ob, 0..) |*b, i| op[i] = b;

    const outL = alloc.alloc(f32, LEN) catch unreachable;
    const nblocks = (LEN + BLOCK - 1) / BLOCK;
    const block_ns = alloc.alloc(u64, nblocks) catch unreachable;

    p.startProcessing();
    var pos: u32 = 0;
    var bi: usize = 0;
    while (pos < LEN) : (bi += 1) {
        const frames = @min(BLOCK, LEN - pos);
        for (ib) |*b| for (0..frames) |f| {
            b[f] = testSignal(pos + @as(u32, @intCast(f)));
        };
        const s = nowNs();
        _ = p.process(ip[0..ni], op[0..no], frames);
        block_ns[bi] = nowNs() - s;
        @memcpy(outL[pos .. pos + frames], ob[0][0..frames]);
        pos += frames;
    }
    p.stopProcessing();
    if (clap.latency_changed.load(.acquire)) latency_events += 1;
    analyse(&r, outL, block_ns);
    r.out = outL;
    r.ok = true;
    return r;
}

// ------------------------------------------------------------------ crash-isolated scanning
/// Child mode: `r5host --probe <vst3|au|clap> <path>` loads the plugin and prints one line.
fn probe(fmt: []const u8, path: [:0]const u8) void {
    if (std.mem.eql(u8, fmt, "crash")) {
        const bad: *allowzero volatile u8 = @ptrFromInt(0);
        bad.* = 1; // simulate a plugin that segfaults during scan
    }
    var line: [512]u8 = undefined;
    var msg: []const u8 = undefined;
    if (std.mem.eql(u8, fmt, "clap")) {
        var p = clap.Plugin.load(path, null) catch |e| {
            msg = std.fmt.bufPrint(&line, "ERR {s}\n", .{@errorName(e)}) catch "ERR\n";
            _ = sys.write(1, msg.ptr, msg.len);
            return;
        };
        p.activate(SR, BLOCK) catch {};
        msg = std.fmt.bufPrint(&line, "OK {s} | {s} | latency={d} params={d}\n", .{ zstr(&p.name), zstr(&p.vendor), p.latencySamples(), p.numParams() }) catch "OK\n";
        p.deinit();
    } else {
        const host = c.tdaw_host_create().?;
        defer c.tdaw_host_destroy(host);
        var d: c.tdaw_plugin_desc = undefined;
        const f: c.tdaw_format = if (std.mem.eql(u8, fmt, "vst3")) c.TDAW_FORMAT_VST3 else c.TDAW_FORMAT_AU;
        const n = c.tdaw_scan(host, f, path.ptr, &d, 1);
        msg = if (n > 0)
            std.fmt.bufPrint(&line, "OK {s} | {s} | {s} | in={d} out={d}\n", .{ zstr(&d.name), zstr(&d.vendor), zstr(&d.version), d.num_inputs, d.num_outputs }) catch "OK\n"
        else
            std.fmt.bufPrint(&line, "ERR scan {d}\n", .{n}) catch "ERR\n";
    }
    _ = sys.write(1, msg.ptr, msg.len);
}


/// Parent: spawn `self --probe fmt path`, read its stdout, survive its crash.
fn scanIsolated(self_exe: [*:0]const u8, fmt: [:0]const u8, path: [:0]const u8) void {
    var fds: [2]c_int = undefined;
    _ = sys.pipe(&fds);
    var fa: sys.posix_spawn_file_actions_t = undefined;
    _ = sys.posix_spawn_file_actions_init(&fa);
    _ = sys.posix_spawn_file_actions_adddup2(&fa, fds[1], 1);
    _ = sys.posix_spawn_file_actions_addclose(&fa, fds[0]);
    var argv = [_:null]?[*:0]const u8{ self_exe, "--probe", fmt.ptr, path.ptr };
    var pid: sys.pid_t = 0;
    const t0 = nowNs();
    const rc = sys.posix_spawn(&pid, self_exe, &fa, null, @ptrCast(&argv), @ptrCast(sys.environ));
    _ = sys.close(fds[1]);
    if (rc != 0) {
        std.debug.print("  spawn failed rc={d}\n", .{rc});
        return;
    }
    var out: [1024]u8 = undefined;
    var len: usize = 0;
    while (len < out.len) {
        const got = sys.read(fds[0], out[len..].ptr, out.len - len);
        if (got <= 0) break;
        len += @intCast(got);
    }
    _ = sys.close(fds[0]);
    var status: c_int = 0;
    _ = sys.waitpid(pid, &status, 0);
    const ms = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
    const st: u32 = @bitCast(status);
    const sig = st & 0x7f;
    const base = std.fs.path.basename(path);
    if (sig != 0) {
        std.debug.print("  [{s:<5}] {s:<34} CRASHED (signal {d}) in child after {d:.0} ms -> blocklisted, host unaffected\n", .{ fmt, base, sig, ms });
    } else {
        std.debug.print("  [{s:<5}] {s:<34} {d:>6.0} ms  {s}", .{ fmt, base, ms, out[0..len] });
    }
}

// ------------------------------------------------------------------ WAV out (float32) for golden-audio diffing
fn writeWav(path: [:0]const u8, data: []const f32) void {
    const f = sys.fopen(path.ptr, "wb") orelse return;
    defer _ = sys.fclose(f);
    const bytes: u32 = @intCast(data.len * 4);
    var h: [44]u8 = undefined;
    @memcpy(h[0..4], "RIFF");
    std.mem.writeInt(u32, h[4..8], 36 + bytes, .little);
    @memcpy(h[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, h[16..20], 16, .little);
    std.mem.writeInt(u16, h[20..22], 3, .little); // IEEE float
    std.mem.writeInt(u16, h[22..24], 1, .little);
    std.mem.writeInt(u32, h[24..28], 48000, .little);
    std.mem.writeInt(u32, h[28..32], 48000 * 4, .little);
    std.mem.writeInt(u16, h[32..34], 4, .little);
    std.mem.writeInt(u16, h[34..36], 32, .little);
    @memcpy(h[36..40], "data");
    std.mem.writeInt(u32, h[40..44], bytes, .little);
    _ = sys.fwrite(&h, 1, 44, f);
    _ = sys.fwrite(data.ptr, 4, data.len, f);
}

fn report(t: Target, r: *const Result) void {
    std.debug.print("\n== {s} [{s}]\n", .{ t.label, @tagName(t.fmt) });
    if (!r.ok) {
        std.debug.print("   FAILED: {s}\n", .{zstr(&r.err)});
        return;
    }
    std.debug.print("   plugin      {s} — {s} {s}\n", .{ zstr(&r.name), zstr(&r.vendor), zstr(&r.version) });
    std.debug.print("   io          {d} in / {d} out, {d} params, state {d} bytes\n", .{ r.num_in, r.num_out, r.num_params, r.state_bytes });
    std.debug.print("   PDC         reported latency {d} smp, tail {d:.3} s, first output > -60 dBFS at smp {d}\n", .{ r.latency, r.tail_s, r.impulse_at });
    std.debug.print("   load        {d:.1} ms (instantiate + prepare)\n", .{r.load_ms});
    std.debug.print("   process     avg {d:.1} us / max {d:.1} us per {d}-frame block (budget {d:.0} us) -> {d:.0}x realtime\n", .{ r.avg_us, r.max_us, BLOCK, @as(f64, BLOCK) / SR * 1e6, (@as(f64, BLOCK) / SR * 1e6) / r.avg_us });
    std.debug.print("   level       in RMS {d:.4}  out RMS {d:.4}  out peak {d:.4}\n", .{ r.in_rms, r.out_rms, r.out_peak });
}

const Diff = struct { max: f64, count: usize, first: i64 };

fn maxDiff(a: []const f32, la: i64, b: []const f32, lb: i64) Diff {
    // align by reported latency (PDC) before comparing
    const sa: usize = @intCast(la);
    const sb: usize = @intCast(lb);
    const n = @min(a.len - sa, b.len - sb);
    var r = Diff{ .max = 0, .count = 0, .first = -1 };
    for (0..n) |i| {
        const d = @abs(@as(f64, a[sa + i]) - b[sb + i]);
        if (d > 0) {
            r.count += 1;
            if (r.first < 0) r.first = @intCast(i);
        }
        r.max = @max(r.max, d);
    }
    return r;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const alloc = std.heap.page_allocator;
    var it = init.args.iterate();
    const self_exe = it.next().?;
    if (it.next()) |a| {
        if (std.mem.eql(u8, a, "--probe")) {
            const fmt = it.next() orelse "crash";
            probe(fmt, it.next() orelse "");
            return;
        }
        if (std.mem.eql(u8, a, "--one")) { // r5host --one <vst3|au|clap> <path>: render one plugin
            const fs = it.next() orelse return;
            const t = Target{ .label = "single", .fmt = std.meta.stringToEnum(Format, fs) orelse return, .path = it.next() orelse return };
            var r: Result = undefined;
            if (t.fmt == .clap) {
                r = runClap(t, alloc);
            } else {
                const h = c.tdaw_host_create() orelse return;
                defer c.tdaw_host_destroy(h);
                r = runShim(h, t, alloc);
            }
            report(t, &r);
            std.debug.print("   latency-change notifications: {d}\n", .{latency_events});
            return;
        }
    }

    const P = "/Library/Audio/Plug-Ins/";
    const targets = [_]Target{
        .{ .label = "Surge XT Effects", .fmt = .vst3, .path = P ++ "VST3/Surge XT Effects.vst3" },
        .{ .label = "Surge XT Effects", .fmt = .au, .path = P ++ "Components/Surge XT Effects.component" },
        .{ .label = "Surge XT Effects", .fmt = .clap, .path = P ++ "CLAP/Surge XT Effects.clap" },
        .{ .label = "Apple AUDelay (system AU)", .fmt = .au, .path = "", .au_codes = .{ "aufx", "dely", "appl" } },
        .{ .label = "Wider (3rd-party VST3)", .fmt = .vst3, .path = P ++ "VST3/Wider.vst3" },
    };

    std.debug.print("R5 plugin hosting experiment — offline, {d:.0} Hz, {d}-frame blocks, {d} frames, no audio device\n", .{ SR, BLOCK, LEN });
    std.debug.print("shim ABI v{d}\n", .{c.tdaw_abi_version()});

    // 1. crash-isolated scan: each plugin probed in its own child process
    std.debug.print("\n-- sandboxed scan (one child process per plugin) --\n", .{});
    for (targets) |t| if (t.au_codes == null) scanIsolated(self_exe.ptr, @tagName(t.fmt), t.path);
    scanIsolated(self_exe.ptr, "crash", "deliberately-crashing-plugin");

    // 2. in-process offline render through each plugin
    const host = c.tdaw_host_create() orelse return error.HostInit;
    defer c.tdaw_host_destroy(host);
    var results: [targets.len]Result = undefined;
    for (targets, 0..) |t, i| {
        results[i] = switch (t.fmt) {
            .vst3, .au => runShim(host, t, alloc),
            .clap => runClap(t, alloc),
        };
        report(t, &results[i]);
        if (results[i].out) |o| {
            var nb: [256]u8 = undefined;
            var lb: [128]u8 = undefined;
            const slug: []u8 = std.fmt.bufPrint(&lb, "{s}", .{t.label}) catch continue;
            for (slug) |*ch| if (!std.ascii.isAlphanumeric(ch.*)) {
                ch.* = '_';
            };
            const name = std.fmt.bufPrintZ(&nb, "out/{s}.{s}.wav", .{ slug, @tagName(t.fmt) }) catch continue;
            writeWav(name, o);
        }
    }

    // 3. cross-format null test: same plugin as VST3 vs AU vs CLAP
    std.debug.print("\n-- cross-format null test (Surge XT Effects, latency-aligned) --\n", .{});
    const pairs = [_][2]usize{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 } };
    for (pairs) |pr| {
        const a = &results[pr[0]];
        const b = &results[pr[1]];
        if (a.out == null or b.out == null) continue;
        const d = maxDiff(a.out.?, a.latency, b.out.?, b.latency);
        std.debug.print("   {s:<4} vs {s:<4}: {d} of {d} samples differ (first at {d}), max |diff| = {d:.4} ({d:.1} dBFS)\n", .{ @tagName(targets[pr[0]].fmt), @tagName(targets[pr[1]].fmt), d.count, LEN, d.first, d.max, 20.0 * std.math.log10(@max(d.max, 1e-12)) });
    }
    std.debug.print("\nlatency-change notifications received: {d}\nWAV outputs written to out/\n", .{latency_events});
}
