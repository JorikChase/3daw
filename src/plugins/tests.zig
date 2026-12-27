//! WS-P tests. Offline (no audio device). The CLAP test plugin (testplug.zig) always runs;
//! installed third-party plugins are used when present and skipped otherwise:
//! Surge XT Effects (VST3/AU/CLAP), Apple AUDelay (AU), Ozone 12 Maximizer (VST3, 810 smp PDC).
//! VST3/AU need src/plugins/fetch-deps.sh (the JUCE shim); without it those parts skip.
//! TDAW_TEST_EDITOR=1 also opens and closes real editor windows for a second.
const std = @import("std");
const core = @import("core");
const opts = @import("plugins_build");
const T = @import("types.zig");
const host_m = @import("host.zig");
const scanner = @import("scanner.zig");
const juce = @import("juce.zig");
const sys = @import("sys.zig");
const editor = @import("editor.zig");
const testing = std.testing;

const SR: f64 = 48000;
const BLOCK: u32 = 512;
const LEN: u32 = 48000; // 1 s

extern "c" fn dup(fd: c_int) c_int;
extern "c" fn dup2(a: c_int, b: c_int) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;

/// Third-party plugins print to stdout (Surge does), which is the build runner's protocol pipe
/// for `zig build test`. Point fd 1 at /dev/null for the duration of a test body.
const Quiet = struct {
    saved: c_int,
    fn begin() Quiet {
        const s = dup(1);
        const n = open("/dev/null", 1);
        _ = dup2(n, 1);
        _ = sys.close(n);
        return .{ .saved = s };
    }
    fn end(q: Quiet) void {
        _ = dup2(q.saved, 1);
        _ = sys.close(q.saved);
    }
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn testplugInfo() T.Info {
    return .{ .format = .clap, .uid = "com.3daw.test.delay-gain", .name = "3DAW Test Delay-Gain", .path = opts.testplug };
}

/// Impulse at 0, 1 kHz sine at -12 dBFS from 0.25 s, silence after 0.75 s.
fn signal(i: usize) f32 {
    if (i == 0) return 0.5;
    if (i >= 12000 and i < 36000) return @floatCast(0.25 * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i - 12000)) / SR));
    return 0;
}

const Render = struct {
    l: []f32,
    r: []f32,
    fn deinit(x: Render, gpa: std.mem.Allocator) void {
        gpa.free(x.l);
        gpa.free(x.r);
    }
    fn firstAbove(x: Render, thr: f32) ?usize {
        for (x.l, 0..) |s, i| if (@abs(s) > thr) return i;
        return null;
    }
    fn peak(x: Render) f32 {
        var m: f32 = 0;
        for (x.l) |s| m = @max(m, @abs(s));
        return m;
    }
};

/// Renders the test signal through `inst` in uneven chunks (exercises the max_block split).
fn render(gpa: std.mem.Allocator, inst: *host_m.Instance, len: usize) !Render {
    const inl = try gpa.alloc(f32, len);
    defer gpa.free(inl);
    for (inl, 0..) |*s, i| s.* = signal(i);
    const out: Render = .{ .l = try gpa.alloc(f32, len), .r = try gpa.alloc(f32, len) };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < len) : (k += 1) {
        const n = @min(len - pos, if (k % 3 == 0) @as(usize, 700) else 300);
        const ins = [_][]const f32{ inl[pos..][0..n], inl[pos..][0..n] };
        const outs = [_][]f32{ out.l[pos..][0..n], out.r[pos..][0..n] };
        inst.process(&ins, &outs, @intCast(n));
        pos += n;
    }
    return out;
}

fn expectSame(a: []const f32, b: []const f32, from: usize) !void {
    var diff: usize = 0;
    for (a[from..], b[from..]) |x, y| {
        if (x != y) diff += 1;
    }
    if (diff != 0) std.debug.print("  {d} of {d} samples differ\n", .{ diff, a.len - from });
    try testing.expectEqual(@as(usize, 0), diff);
}

// ------------------------------------------------------------------ CLAP test plugin

test "clap: test plugin in process — latency, params, state" {
    const gpa = testing.allocator;
    var inst = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true });
    defer inst.deinit();
    try testing.expectEqual(@as(u32, 64), inst.latency());
    try testing.expectEqual(@as(u32, 2), inst.n_in);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ps = try inst.params(arena.allocator());
    try testing.expectEqual(@as(usize, 6), ps.len);
    try testing.expectEqualStrings("Gain", ps[0].name);
    // normalised for every format, plain range alongside
    try testing.expectEqual(@as(f64, 1), ps[0].max);
    try testing.expectEqual(@as(f64, 0.5), ps[0].value);
    try testing.expectEqual(@as(f64, 2), ps[0].plain_max);

    const a = try render(gpa, inst, LEN);
    defer a.deinit(gpa);
    try testing.expectEqual(@as(?usize, 64), a.firstAbove(0.001)); // latency == measured delay
    try testing.expectEqual(@as(f32, 0.5), a.l[64]);

    try testing.expect(!inst.edited); // D130: as loaded
    try testing.expect(inst.setParam(1, 0.25)); // normalised: gain 0.5
    try testing.expect(inst.edited); // a host edit: its state must be read again on save
    const b = try render(gpa, inst, 1024);
    defer b.deinit(gpa);
    // the 64-sample ring still holds the previous render's tail (silence), then gain 0.5
    try testing.expectEqual(@as(f32, 0.25), b.l[64]);
    const ps2 = try inst.params(arena.allocator());
    try testing.expectEqual(@as(f64, 0.25), ps2[0].value);
    var tb: [64]u8 = undefined;
    try testing.expectEqualStrings("0.500x", inst.valueToText(1, 0.25, &tb).?);
    try testing.expectEqual(@as(?f64, 0.75), inst.textToValue(1, "1.5x"));

    // state round trip, into a fresh instance
    const st = try inst.getState(gpa);
    defer gpa.free(st);
    try testing.expectEqual(@as(usize, 12), st.len);
    var inst2 = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true });
    defer inst2.deinit();
    try inst2.setState(st);
    try testing.expect(inst2.edited); // a new state (the app clears it after the initial restore)
    const st2 = try inst2.getState(gpa);
    defer gpa.free(st2);
    try testing.expectEqualSlices(u8, st, st2);
    const c2 = try render(gpa, inst2, 1024);
    defer c2.deinit(gpa);
    try expectSame(b.l, c2.l, 0);
}

test "sandbox: test plugin matches in-process, state and params cross the boundary" {
    const gpa = testing.allocator;
    var local = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true });
    defer local.deinit();
    var sb = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .sandbox = true, .offline = true });
    defer sb.deinit();
    try testing.expect(sb.isSandboxed());
    try testing.expectEqual(@as(u32, 64), sb.latency());

    _ = local.setParam(1, 0.75);
    _ = sb.setParam(1, 0.75);
    const a = try render(gpa, local, LEN);
    defer a.deinit(gpa);
    const b = try render(gpa, sb, LEN);
    defer b.deinit(gpa);
    try expectSame(a.l, b.l, 0);
    try expectSame(a.r, b.r, 0);
    try testing.expectEqual(@as(?usize, 64), b.firstAbove(0.001));

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ps = try sb.params(arena.allocator());
    try testing.expectEqual(@as(f64, 0.75), ps[0].value);
    var tb: [64]u8 = undefined;
    try testing.expectEqualStrings("1.500x", sb.valueToText(1, 0.75, &tb).?);
    try testing.expectEqual(@as(?f64, 0.25), sb.textToValue(1, "0.5"));
    const st = try sb.getState(gpa);
    defer gpa.free(st);
    const st_local = try local.getState(gpa);
    defer gpa.free(st_local);
    try testing.expectEqualSlices(u8, st_local, st);
    try sb.setState(st);
    try testing.expect(!sb.crashed());
    try testing.expectEqual(@as(u32, 0), sb.missedBlocks());
}

test "sandbox: a crashing plugin is reported, outputs silence, host survives" {
    const gpa = testing.allocator;
    var sb = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .sandbox = true });
    defer sb.deinit();
    sb.max_block = BLOCK;
    var inb: [BLOCK]f32 = @splat(0.5);
    var outl: [BLOCK]f32 = undefined;
    var outr: [BLOCK]f32 = undefined;
    const ins = [_][]const f32{ &inb, &inb };
    const outs = [_][]f32{ &outl, &outr };
    // Both waits below are on a condition with a wall-clock deadline, never a count of sleeps:
    // under a full parallel `zig build test` the child is scheduled late (its audio thread can
    // even start after the first block was posted: plughost.audioMain starts from `done_seq`
    // for that), and the crash is noticed only once the monitor thread has reaped the child.
    const deadline_ns: u64 = 30 * std.time.ns_per_s;
    // warm up (realtime deadline: retry blocks until one comes back while the child's thread wakes)
    const w0 = sys.nowNs();
    var got = false;
    while (!got and sys.nowNs() - w0 < deadline_ns) {
        sb.process(&ins, &outs, BLOCK);
        got = outl[BLOCK - 1] == 0.5;
        if (!got) _ = sys.usleep(2000);
    }
    try testing.expect(got);

    _ = sb.setParam(2, 1); // crash param: the plugin segfaults inside process()
    const t0 = sys.nowNs();
    // keep feeding blocks (the param reaches the child with the next block it takes) until the
    // monitor thread has reaped the child
    while (!sb.crashed() and sys.nowNs() - t0 < deadline_ns) {
        sb.process(&ins, &outs, BLOCK);
        _ = sys.usleep(1000);
    }
    try testing.expect(sb.crashed());
    try testing.expect(sb.crashSignal() == 11 or sb.crashSignal() == 10); // SIGSEGV / SIGBUS
    sb.process(&ins, &outs, BLOCK);
    for (outl) |s| try testing.expectEqual(@as(f32, 0), s);
    try testing.expectError(error.Crashed, sb.getState(gpa));
    std.debug.print("  sandbox warm-up {d:.1} ms, crash detected after {d:.1} ms\n", .{ @as(f64, @floatFromInt(t0 - w0)) / 1e6, @as(f64, @floatFromInt(sys.nowNs() - t0)) / 1e6 });
}

test "sandbox: a block posted before the child's audio thread starts is still taken (no lost first request)" {
    const sandbox = @import("sandbox.zig");
    const h = try testing.allocator.create(sandbox.Header);
    defer testing.allocator.destroy(h);
    h.* = .{ .magic = sandbox.magic, .max_block = BLOCK };
    // the parent asked for block 1 while no child thread was waiting (so it did not post)
    @atomicStore(u32, &h.req_seq, 1, .seq_cst);
    var nb: [32]u8 = undefined;
    const name = try std.fmt.bufPrintZ(&nb, "/tdaws.t.{d}", .{sys.getpid()});
    _ = sys.sem_unlink(name.ptr);
    const raw = sys.sem_open(name.ptr, sys.O_CREAT | sys.O_EXCL, @as(c_uint, 0o600), @as(c_uint, 0));
    try testing.expect(raw != null and @intFromPtr(raw) != sys.SEM_FAILED);
    defer _ = sys.sem_close(raw.?);
    defer _ = sys.sem_unlink(name.ptr);
    // the thread starts now: it must see block 1 as pending and return at once, not sleep
    try testing.expect(sandbox.childWait(h, raw.?, sandbox.startSeq(h)));
    try testing.expectEqual(@as(u32, 0), sandbox.startSeq(h));
}

extern "c" fn clock_gettime_nsec_np(clock: c_int) u64;
/// This thread's CPU time (CLOCK_THREAD_CPUTIME_ID): not advanced while the thread is preempted.
fn threadCpuNs() u64 {
    return clock_gettime_nsec_np(16);
}

test "sandbox: a hanging plugin misses deadlines without blocking the caller" {
    const gpa = testing.allocator;
    var sb = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .sandbox = true });
    defer sb.deinit(); // kills the spinning child
    var inb: [BLOCK]f32 = @splat(0.5);
    var outl: [BLOCK]f32 = undefined;
    var outr: [BLOCK]f32 = undefined;
    const ins = [_][]const f32{ &inb, &inb };
    const outs = [_][]f32{ &outl, &outr };
    _ = sb.setParam(3, 1);
    // What "holding the audio thread" costs is the caller's own CPU time: its thread's CPU clock
    // does not run while the OS has it preempted, so other suites loading the machine cannot
    // inflate it (wall time, which they can, only gets a generous cap: the call never blocks).
    var worst_cpu: u64 = 0;
    var worst_wall: u64 = 0;
    for (0..20) |_| {
        const c0 = threadCpuNs();
        const t0 = sys.nowNs();
        sb.process(&ins, &outs, BLOCK);
        worst_cpu = @max(worst_cpu, threadCpuNs() - c0);
        worst_wall = @max(worst_wall, sys.nowNs() - t0);
        for (outl) |s| try testing.expectEqual(@as(f32, 0), s);
    }
    // budget = 0.8 × 10.67 ms; a stuck child must never hold the audio thread longer
    try testing.expect(worst_cpu < 10 * std.time.ns_per_ms);
    try testing.expect(worst_wall < 2 * std.time.ns_per_s);
    try testing.expect(sb.missedBlocks() >= 19);
    try testing.expect(!sb.crashed());
}

// ------------------------------------------------------------------ M3: timed events, mods, touches, marker

const DC: f32 = 0.5;

/// DC 0.5 through `inst` with `ev`, one call of `frames` (chunked internally by max_block).
fn renderDc(gpa: std.mem.Allocator, inst: *host_m.Instance, frames: u32, ev: T.Events) ![]f32 {
    const in = try gpa.alloc(f32, frames);
    defer gpa.free(in);
    @memset(in, DC);
    const l = try gpa.alloc(f32, frames);
    const r = try gpa.alloc(f32, frames);
    defer gpa.free(r);
    const ins = [_][]const f32{ in, in };
    const outs = [_][]f32{ l, r };
    inst.processEvents(&ins, &outs, frames, ev);
    return l;
}

/// Level automation: a ramp of 64 events, one every 32 samples, across 4 max_block chunks.
fn rampEvents(buf: []T.ParamEvent) []T.ParamEvent {
    for (buf, 0..) |*e, k| e.* = .{ .offset = @intCast(k * 32), .param = 4, .value = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(buf.len - 1)) };
    return buf;
}

/// Analytic reference: out[t] = DC (once the 64-sample delay is full) × gain 1 × level(t).
fn expectRamp(out: []const f32, ev: []const T.ParamEvent) !void {
    var k: usize = 0;
    for (out, 0..) |s, t| {
        while (k + 1 < ev.len and ev[k + 1].offset <= t) k += 1;
        const want: f32 = if (t < 64) 0 else DC * @as(f32, @floatCast(@as(f64, ev[k].value)));
        if (s != want) {
            std.debug.print("  t={d}: got {d}, want {d}\n", .{ t, s, want });
            return error.TestExpectedEqual;
        }
    }
}

test "timed param events: CLAP automation ramp is sample-accurate (in process and sandboxed)" {
    const gpa = testing.allocator;
    var evb: [64]T.ParamEvent = undefined;
    const ev = rampEvents(&evb);
    for ([_]bool{ false, true }) |sandboxed| {
        var inst = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true, .sandbox = sandboxed });
        defer inst.deinit();
        const out = try renderDc(gpa, inst, 2048, .{ .params = ev });
        defer gpa.free(out);
        try expectRamp(out, ev);
        // automation is a real value change: the plugin reports it as its value
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        for (try inst.params(arena.allocator())) |p| if (p.id == 4) try testing.expectEqual(@as(f64, 1), p.value);
    }
}

test "mod events: CLAP PARAM_MOD offsets are sample-accurate and non-destructive" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |sandboxed| {
        var inst = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true, .sandbox = sandboxed });
        defer inst.deinit();
        const pev = [_]T.ParamEvent{.{ .offset = 0, .param = 4, .value = 0.5 }};
        const mev = [_]T.ModEvent{
            .{ .offset = 100, .param = 4, .amount = 0.25 },
            .{ .offset = 300, .param = 4, .amount = -0.75 }, // clamps at 0
            .{ .offset = 700, .param = 4, .amount = 0 },
        };
        const out = try renderDc(gpa, inst, 1024, .{ .params = &pev, .mods = &mev });
        defer gpa.free(out);
        for (out, 0..) |s, t| {
            const lvl: f32 = if (t < 100) 0.5 else if (t < 300) 0.75 else if (t < 700) 0 else 0.5;
            try testing.expectEqual(if (t < 64) @as(f32, 0) else DC * lvl, s);
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        for (try inst.params(arena.allocator())) |p| if (p.id == 4) try testing.expectEqual(@as(f64, 0.5), p.value); // base kept
    }
}

fn expectGainTouch(got: []const T.ParamTouch) !void {
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(T.TouchPhase.begin, got[0].phase);
    try testing.expectEqual(T.TouchPhase.change, got[1].phase);
    try testing.expectEqual(T.TouchPhase.end, got[2].phase);
    for (got) |t| try testing.expectEqual(@as(u32, 1), t.param);
    try testing.expectEqual(@as(f32, 0.75), got[1].value); // 1.5 of 0..2, normalised
    try testing.expectEqual(@as(f32, 0.75), got[2].value);
}

test "touches: CLAP editor edits are captured (process, params.flush, sandbox)" {
    const gpa = testing.allocator;
    var buf: [16]T.ParamTouch = undefined;
    // 1. while processing: out events of process()
    {
        var inst = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true });
        defer inst.deinit();
        const out = try renderDc(gpa, inst, 256, .{});
        gpa.free(out);
        try testing.expectEqual(@as(usize, 0), inst.drainTouches(&buf)); // host sets are not touches
        _ = inst.setParam(5, 1);
        const o2 = try renderDc(gpa, inst, 256, .{});
        gpa.free(o2);
        try expectGainTouch(buf[0..inst.drainTouches(&buf)]);
    }
    // 2. no audio running: idle() flushes (CLAP params.flush) and collects the edit
    {
        var inst = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true });
        defer inst.deinit();
        _ = inst.setParam(5, 1);
        _ = inst.idle();
        try expectGainTouch(buf[0..inst.drainTouches(&buf)]);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try testing.expectEqual(@as(f64, 0.75), (try inst.params(arena.allocator()))[0].value);
    }
    // 3. sandboxed: forwarded by the child through shared memory
    {
        var inst = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true, .sandbox = true });
        defer inst.deinit();
        _ = inst.setParam(5, 1);
        const o = try renderDc(gpa, inst, 256, .{});
        gpa.free(o);
        var n: usize = 0;
        var waited: u32 = 0;
        while (n < 3 and waited < 1000) : (waited += 5) {
            n += inst.drainTouches(buf[n..]);
            _ = sys.usleep(5000);
        }
        try expectGainTouch(buf[0..n]);
    }
}

test "crash marker: names the plugin only while its code runs on this thread" {
    const gpa = testing.allocator;
    const clap_m = @import("clap.zig");
    var inst = try host_m.loadInfo(gpa, testplugInfo(), SR, BLOCK, .{ .offline = true });
    defer inst.deinit();
    try testing.expect(host_m.lastPluginOnThread() == null);
    clap_m.test_marker_seen = null;
    _ = inst.setParam(6, 1); // probe: the plugin calls back into the host from process()
    const o = try renderDc(gpa, inst, 128, .{});
    gpa.free(o);
    const m = clap_m.test_marker_seen orelse return error.NoMarker;
    try testing.expectEqualStrings("3DAW Test Delay-Gain", m.nameSlice());
    try testing.expectEqualStrings("com.3daw.test.delay-gain", m.uidSlice());
    try testing.expect(host_m.lastPluginOnThread() == null);
}

// ------------------------------------------------------------------ scanner

test "scanner: child processes, crash → blocklist, cache reused" {
    const gpa = testing.allocator;
    var tb: [256]u8 = undefined;
    const cache = try std.fmt.bufPrint(&tb, "/tmp/3daw-wsp-test-{d}/plugins.json", .{sys.getpid()});
    _ = setenv("TDAW_TEST_SCAN_CRASH", "crash-me", 1);
    defer _ = unsetenv("TDAW_TEST_SCAN_CRASH");
    const extra = [_]scanner.Extra{
        .{ .format = .clap, .path = "/nonexistent/crash-me.clap" },
        .{ .format = .clap, .path = opts.testplug },
        .{ .format = .clap, .path = "/nonexistent/missing.clap" },
    };
    const none: []const []const u8 = &.{};
    var cat = try scanner.Scanner.scan(gpa, .{ .cache_path = cache, .vst3_dirs = none, .clap_dirs = none, .au = false, .extra = &extra, .timeout_ms = 10_000 });
    defer cat.deinit();
    try testing.expectEqual(@as(usize, 2), cat.plugins.items.len); // delay-gain + the M4 test synth
    const p = cat.plugins.items[0];
    try testing.expectEqualStrings("com.3daw.test.delay-gain", p.uid);
    try testing.expectEqual(@as(u32, 2), p.n_in);
    try testing.expect(!p.is_instrument);
    const syn = cat.plugins.items[1];
    try testing.expectEqualStrings("com.3daw.test.synth", syn.uid);
    try testing.expect(syn.is_instrument);
    try testing.expectEqual(@as(u32, 0), syn.n_in);
    try testing.expectEqual(@as(usize, 2), cat.blocked.items.len);
    var saw_crash = false;
    for (cat.blocked.items) |b| if (std.mem.indexOf(u8, b.path, "crash-me") != null) {
        saw_crash = std.mem.indexOf(u8, b.reason, "signal 11") != null or std.mem.indexOf(u8, b.reason, "signal 10") != null;
    };
    try testing.expect(saw_crash);

    // the cache drives Host.load without rescanning
    var h = host_m.Host.init(gpa, cache);
    defer h.deinit();
    const ref: core.project.PluginRef = .{ .format = .clap, .uid = core.Name.from("com.3daw.test.delay-gain"), .name = core.Name.from("x") };
    var inst = try h.load(gpa, ref, SR, BLOCK);
    defer inst.deinit();
    try testing.expectEqual(@as(u32, 64), inst.latency());
}

// ------------------------------------------------------------------ installed plugins

const Installed = struct {
    var cat: ?scanner.Catalog = null;
    var tried = false;
    var cache_buf: [256]u8 = undefined;
    var cache: []const u8 = "";

    const surge_vst3 = "/Library/Audio/Plug-Ins/VST3/Surge XT Effects.vst3";
    const surge_clap = "/Library/Audio/Plug-Ins/CLAP/Surge XT Effects.clap";
    const ozone = "/Library/Audio/Plug-Ins/VST3/Ozone 12 Maximizer.vst3";
    const surge_synth_vst3 = "/Library/Audio/Plug-Ins/VST3/Surge XT.vst3";
    const surge_synth_clap = "/Library/Audio/Plug-Ins/CLAP/Surge XT.clap";

    /// One crash-safe scan of the handful of plugins the tests use.
    fn get() ?*scanner.Catalog {
        if (tried) return if (cat) |*c| c else null;
        tried = true;
        cache = std.fmt.bufPrint(&cache_buf, "/tmp/3daw-wsp-test-{d}/installed.json", .{sys.getpid()}) catch return null;
        const none: []const []const u8 = &.{};
        var extra: [5]scanner.Extra = undefined;
        var n: usize = 0;
        for ([_]struct { T.Format, []const u8 }{ .{ .vst3, surge_vst3 }, .{ .clap, surge_clap }, .{ .vst3, ozone }, .{ .vst3, surge_synth_vst3 }, .{ .clap, surge_synth_clap } }) |x| if (sys.exists(x[1])) {
            extra[n] = .{ .format = x[0], .path = x[1] };
            n += 1;
        };
        const au_ids = [_][]const u8{ "aufx:SFXT:VmbA", "aufx:dely:appl", "aumu:SgXT:VmbA" };
        cat = scanner.Scanner.scan(std.heap.c_allocator, .{ .cache_path = cache, .vst3_dirs = none, .clap_dirs = none, .au = juce.api() != null, .au_filter = &au_ids, .extra = extra[0..n] }) catch return null;
        return &cat.?;
    }

    fn find(format: T.Format, name: []const u8) ?T.Info {
        const c = get() orelse return null;
        for (c.plugins.items) |p| if (p.format == format and std.mem.eql(u8, p.name, name)) return p;
        return null;
    }
};

fn checkPlugin(gpa: std.mem.Allocator, info: T.Info, sandboxed: bool) !Render {
    var inst = try host_m.loadInfo(gpa, info, SR, BLOCK, .{ .offline = true, .sandbox = sandboxed });
    defer inst.deinit();
    const lat = inst.latency();
    // warm-up block (R5: first block allocates inside some plugins), then reset by reloading
    // is not needed for the delay measurement; render the full signal
    const r = try render(gpa, inst, LEN + lat);
    errdefer r.deinit(gpa);
    try testing.expect(r.peak() > 0.01);
    const measured = r.firstAbove(0.001) orelse return error.NoOutput;
    std.debug.print("  {s} [{s}{s}] io {d}->{d} latency {d} measured {d}\n", .{ info.name, @tagName(info.format), if (sandboxed) ", sandbox" else "", inst.n_in, inst.n_out, lat, measured });
    try testing.expectEqual(@as(usize, lat), measured);

    // state round trip: get → set → get
    const s1 = try inst.getState(gpa);
    defer gpa.free(s1);
    try inst.setState(s1);
    const s2 = try inst.getState(gpa);
    defer gpa.free(s2);
    try testing.expect(s1.len > 0);
    try testing.expectEqualSlices(u8, s1, s2);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ps = try inst.params(arena.allocator());
    try testing.expect(ps.len > 0);
    return r;
}

test "installed: Surge XT Effects VST3 = AU (bit-identical), CLAP from block 2, sandbox = in-process" {
    const quiet = Quiet.begin();
    defer quiet.end();
    const gpa = testing.allocator;
    const clap_i = Installed.find(.clap, "Surge XT Effects") orelse return error.SkipZigTest;
    const c = try checkPlugin(gpa, clap_i, false);
    defer c.deinit(gpa);
    const cs = try checkPlugin(gpa, clap_i, true);
    defer cs.deinit(gpa);
    try expectSame(c.l, cs.l, 0);

    const v_i = Installed.find(.vst3, "Surge XT Effects") orelse return error.SkipZigTest;
    const a_i = Installed.find(.au, "Surge XT Effects") orelse return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 32), v_i.uid.len); // full VST3 class id
    try testing.expectEqualStrings("aufx:SFXT:VmbA", a_i.uid);
    const v = try checkPlugin(gpa, v_i, false);
    defer v.deinit(gpa);
    const a = try checkPlugin(gpa, a_i, false);
    defer a.deinit(gpa);
    try expectSame(v.l, a.l, 0);
    try expectSame(v.l, c.l, BLOCK); // R5: Surge's CLAP wrapper differs at sample 0 only
    const as = try checkPlugin(gpa, a_i, true);
    defer as.deinit(gpa);
    try expectSame(a.l, as.l, 0);
}

test "installed: Apple AUDelay (AU) by PluginRef without catalog path" {
    const quiet = Quiet.begin();
    defer quiet.end();
    const gpa = testing.allocator;
    if (juce.api() == null) return error.SkipZigTest;
    _ = Installed.find(.au, "AUDelay") orelse return error.SkipZigTest;
    var h = host_m.Host.init(gpa, ""); // empty catalog: AU resolves by type:subtype:manufacturer
    defer h.deinit();
    const ref: core.project.PluginRef = .{ .format = .au, .uid = core.Name.from("aufx:dely:appl"), .name = core.Name.from("AUDelay") };
    var inst = try h.load(gpa, ref, SR, BLOCK);
    defer inst.deinit();
    const r = try render(gpa, inst, LEN);
    defer r.deinit(gpa);
    try testing.expectEqual(@as(?usize, inst.latency()), r.firstAbove(0.001));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ps = try inst.params(arena.allocator());
    try testing.expect(ps.len >= 4);
    try testing.expect(inst.setParam(ps[0].id, ps[0].value));

    // M3: text ↔ value, timed events = split blocks, touches via the editor's listener path
    var tb: [64]u8 = undefined;
    const txt = inst.valueToText(ps[0].id, 0.5, &tb) orelse return error.NoText;
    try testing.expect(txt.len > 0);
    const back = inst.textToValue(ps[0].id, txt) orelse return error.NoValue;
    std.debug.print("  AUDelay {s}: 0.5 -> \"{s}\" -> {d}\n", .{ ps[0].name, txt, back });
    try testing.expect(@abs(back - 0.5) < 0.01);

    var a = try h.load(gpa, ref, SR, BLOCK);
    defer a.deinit();
    var b = try h.load(gpa, ref, SR, BLOCK);
    defer b.deinit();
    try timedAndTouch(gpa, a, b, ps[0].id, 0, 0.25);
}

/// VST3/AU (JUCE shim v3): an event at offset 300 in one call renders exactly like splitting the
/// call by hand at 300; host sets are not reported as touches; an editor-path edit is.
fn timedAndTouch(gpa: std.mem.Allocator, a: *host_m.Instance, b: *host_m.Instance, pid: u32, v_event: f32, v_touch: f32) !void {
    const n = 1024;
    const sig = try gpa.alloc(f32, n);
    defer gpa.free(sig);
    for (sig, 0..) |*x, i| x.* = signal(i + 12000); // sine
    const la = try gpa.alloc(f32, n);
    defer gpa.free(la);
    const lb = try gpa.alloc(f32, n);
    defer gpa.free(lb);
    const scratch = try gpa.alloc(f32, n);
    defer gpa.free(scratch);
    const ev = [_]T.ParamEvent{.{ .offset = 300, .param = pid, .value = v_event }};
    a.processEvents(&.{ sig, sig }, &.{ la, scratch }, n, .{ .params = &ev });
    b.process(&.{ sig[0..300], sig[0..300] }, &.{ lb[0..300], scratch[0..300] }, 300);
    _ = b.setParam(pid, v_event);
    b.process(&.{ sig[300..], sig[300..] }, &.{ lb[300..], scratch[300..] }, n - 300);
    try expectSame(la, lb, 0);

    var touches: [64]T.ParamTouch = undefined;
    for (0..5) |_| _ = a.idle();
    const echoes = a.drainTouches(&touches);
    for (touches[0..echoes]) |t| std.debug.print("  unexpected touch {d} {t} {d}\n", .{ t.param, t.phase, t.value });
    try testing.expectEqual(@as(usize, 0), echoes); // our own sets are not touches
    a.simulateEditorEdit(pid, v_touch);
    for (0..5) |_| _ = a.idle();
    const got = touches[0..a.drainTouches(&touches)];
    try testing.expect(got.len >= 3);
    try testing.expectEqual(T.TouchPhase.begin, got[0].phase);
    try testing.expectEqual(T.TouchPhase.end, got[got.len - 1].phase);
    var saw = false;
    for (got) |t| saw = saw or (t.phase == .change and @abs(t.value - v_touch) < 1e-6 and t.param == pid);
    try testing.expect(saw);
}

test "installed: Surge XT Effects VST3 — timed events, touches, text" {
    const quiet = Quiet.begin();
    defer quiet.end();
    const gpa = testing.allocator;
    const info = Installed.find(.vst3, "Surge XT Effects") orelse return error.SkipZigTest;
    var a = try host_m.loadInfo(gpa, info, SR, BLOCK, .{ .offline = true });
    defer a.deinit();
    var b = try host_m.loadInfo(gpa, info, SR, BLOCK, .{ .offline = true });
    defer b.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ps = try a.params(arena.allocator());
    // "Output Mix" (not "FX Type": switching the effect makes Surge rewrite its other params,
    // which are then — correctly — reported as plugin-side changes)
    var pid: ?u32 = null;
    for (ps) |p| if (std.mem.eql(u8, p.name, "Output Mix")) {
        pid = p.id;
    };
    if (pid == null) return error.SkipZigTest;
    var tb: [64]u8 = undefined;
    const txt = a.valueToText(pid.?, 0.3, &tb) orelse return error.NoText;
    std.debug.print("  Surge VST3 param {d}: 0.3 -> \"{s}\"\n", .{ pid.?, txt });
    try timedAndTouch(gpa, a, b, pid.?, 0.9, 0.2);
}

test "installed: Ozone 12 Maximizer VST3 — reported PDC equals measured impulse delay" {
    const quiet = Quiet.begin();
    defer quiet.end();
    const gpa = testing.allocator;
    const info = Installed.find(.vst3, "Ozone 12 Maximizer") orelse return error.SkipZigTest;
    const r = try checkPlugin(gpa, info, false);
    defer r.deinit(gpa);
}

test "editor windows (opt-in: TDAW_TEST_EDITOR=1)" {
    const quiet = Quiet.begin();
    defer quiet.end();
    if (sys.getenv("TDAW_TEST_EDITOR") == null) return error.SkipZigTest;
    const gpa = testing.allocator;
    editor.ensureApp(true);
    for ([_]T.Format{ .clap, .vst3, .au }) |f| {
        const info = Installed.find(f, "Surge XT Effects") orelse continue;
        for ([_]bool{ false, true }) |sandboxed| {
            var inst = try host_m.loadInfo(gpa, info, SR, BLOCK, .{ .sandbox = sandboxed });
            defer inst.deinit();
            try testing.expect(inst.hasEditor());
            try inst.openEditor();
            for (0..60) |_| {
                editor.pumpEvents();
                _ = inst.idle();
                _ = sys.usleep(16_000);
            }
            inst.closeEditor();
            std.debug.print("  editor opened/closed: {s} [{s}{s}]\n", .{ info.name, @tagName(f), if (sandboxed) ", sandbox" else "" });

            // docked (D54): in-process into a host view; sandboxed refuses (stays floating)
            const host_win = editor.Window.create("3DAW dock test", 1000, 760);
            defer host_win.destroy();
            host_win.show();
            const parent = host_win.contentView().?;
            if (sandboxed) {
                try testing.expectError(error.Sandboxed, inst.openEditorInView(parent, .{ .x = 20, .y = 20, .w = 500, .h = 400 }));
                continue;
            }
            try inst.openEditorInView(parent, .{ .x = 20, .y = 20, .w = 500, .h = 400 });
            for (0..30) |_| {
                editor.pumpEvents();
                _ = inst.idle();
                _ = sys.usleep(16_000);
            }
            const s1 = inst.setEditorRect(.{ .x = 40, .y = 60, .w = 900, .h = 680 });
            for (0..30) |_| {
                editor.pumpEvents();
                _ = inst.idle();
                _ = sys.usleep(16_000);
            }
            const req = inst.takeEditorResize();
            std.debug.print("  docked: {s} [{s}] host-resize → {d}x{d}, plugin request {?any}\n", .{ info.name, @tagName(f), s1[0], s1[1], req });
            try testing.expect(s1[0] > 0 and s1[1] > 0);
            inst.closeEditor();
        }
    }
}

test "full scan of the standard locations (opt-in: TDAW_TEST_FULL_SCAN=1)" {
    if (sys.getenv("TDAW_TEST_FULL_SCAN") == null) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tb: [256]u8 = undefined;
    const cache = try std.fmt.bufPrint(&tb, "/tmp/3daw-wsp-test-{d}/full.json", .{sys.getpid()});
    for (0..2) |pass| {
        const t0 = sys.nowNs();
        var cat = try scanner.Scanner.scan(gpa, .{ .cache_path = cache });
        defer cat.deinit();
        var counts: [3]usize = @splat(0);
        for (cat.plugins.items) |p| counts[@intFromEnum(p.format)] += 1;
        std.debug.print("  pass {d}: {d:.1} s, vst3 {d} / au {d} / clap {d}, blocked {d} → {s}\n", .{ pass, @as(f64, @floatFromInt(sys.nowNs() - t0)) / 1e9, counts[0], counts[1], counts[2], cat.blocked.items.len, cache });
        for (cat.blocked.items) |b| std.debug.print("    blocked [{s}] {s}: {s}\n", .{ @tagName(b.format), b.path, b.reason });
        try testing.expect(cat.plugins.items.len > 0);
    }
}

// ------------------------------------------------------------------ M4: instruments + notes

fn synthInfo() T.Info {
    return .{ .format = .clap, .uid = "com.3daw.test.synth", .name = "3DAW Test Synth", .path = opts.testplug, .is_instrument = true, .n_in = 0 };
}

/// Renders `len` frames of an instrument (no input) with note events at absolute offsets, in
/// chunks of `chunk` frames (0 = uneven 700/300 like `render`).
fn renderNotes(gpa: std.mem.Allocator, inst: *host_m.Instance, notes: []const T.NoteEvent, len: usize, chunk: usize) !Render {
    const out: Render = .{ .l = try gpa.alloc(f32, len), .r = try gpa.alloc(f32, len) };
    var pos: usize = 0;
    var k: usize = 0;
    var buf: [64]T.NoteEvent = undefined;
    while (pos < len) : (k += 1) {
        const n = @min(len - pos, if (chunk > 0) chunk else if (k % 3 == 0) @as(usize, 700) else 300);
        var m: usize = 0;
        for (notes) |e| if (e.offset >= pos and e.offset < pos + n) {
            buf[m] = e;
            buf[m].offset = @intCast(e.offset - pos);
            m += 1;
        };
        const outs = [_][]f32{ out.l[pos..][0..n], out.r[pos..][0..n] };
        inst.processEvents(&.{}, &outs, @intCast(n), .{ .notes = buf[0..m] });
        pos += n;
    }
    return out;
}

const test_notes = [_]T.NoteEvent{
    .{ .offset = 1000, .kind = .on, .key = 69, .note_id = 1, .value = 1 },
    .{ .offset = 3000, .kind = .on, .key = 60, .note_id = 2, .value = 0.5 },
    .{ .offset = 3000, .kind = .expr, .key = 60, .note_id = 2, .expr = @intFromEnum(T.NoteExpr.tuning), .value = 12 },
    .{ .offset = 5000, .kind = .off, .key = 69, .note_id = 1 },
    .{ .offset = 9000, .kind = .off, .key = 60, .note_id = 2 },
};

test "M4 clap: test synth plays notes sample-accurately; sandbox and any chunking are bit-identical" {
    const gpa = testing.allocator;
    var inst = try host_m.loadInfo(gpa, synthInfo(), SR, BLOCK, .{ .offline = true });
    defer inst.deinit();
    try testing.expectEqual(@as(u32, 0), inst.n_in);
    const a = try renderNotes(gpa, inst, &test_notes, 12000, 0);
    defer a.deinit(gpa);
    try testing.expectEqual(@as(?usize, 1000), a.firstAbove(0));
    try testing.expectEqual(@as(f32, 0.25), a.l[1000]); // cosine start × velocity 1 × 0.25
    for (a.l[9000..]) |x| try testing.expectEqual(@as(f32, 0), x);
    // the tuned note (+12 st on key 60 = 523.25 Hz) — count zero crossings over 5000..9000
    var zc: usize = 0;
    for (a.l[5001..9000], a.l[5000..8999]) |x, y| zc += @intFromBool((x >= 0) != (y >= 0));
    const hz = @as(f64, @floatFromInt(zc)) / 2 / (4000.0 / SR);
    try testing.expect(@abs(hz - 523.25) < 15);

    var inst2 = try host_m.loadInfo(gpa, synthInfo(), SR, BLOCK, .{ .offline = true });
    defer inst2.deinit();
    const b = try renderNotes(gpa, inst2, &test_notes, 12000, 4096);
    defer b.deinit(gpa);
    try expectSame(a.l, b.l, 0);
    try expectSame(a.r, b.r, 0);

    var sb = try host_m.loadInfo(gpa, synthInfo(), SR, BLOCK, .{ .offline = true, .sandbox = true });
    defer sb.deinit();
    const c = try renderNotes(gpa, sb, &test_notes, 12000, 0);
    defer c.deinit(gpa);
    try expectSame(a.l, c.l, 0);
}

/// RMS of x[a..b].
fn rms(x: []const f32, a: usize, b: usize) f64 {
    var acc: f64 = 0;
    for (x[a..b]) |v| acc += @as(f64, v) * v;
    return @sqrt(acc / @as(f64, @floatFromInt(b - a)));
}

// Surge XT's init patch has per-voice analog drift (random), so two renders never match bit for
// bit, whatever the chunking. Tolerant golden (A8: a device may set its own threshold): the note
// starts within a few Surge blocks of its event, sustains, and is gone after release; the level
// over 0.1..0.5 s agrees within 1 dB across chunkings.
test "M4 installed: Surge XT (instrument) plays notes as CLAP, VST3 and AU; chunking does not change the sound" {
    const quiet = Quiet.begin();
    defer quiet.end();
    const gpa = testing.allocator;
    const notes = [_]T.NoteEvent{
        .{ .offset = 0, .kind = .on, .key = 60, .note_id = 1, .value = 0.9 },
        .{ .offset = 2048, .kind = .on, .key = 67, .note_id = 2, .value = 0.7 },
        .{ .offset = 24000, .kind = .off, .key = 60, .note_id = 1 },
        .{ .offset = 30000, .kind = .off, .key = 67, .note_id = 2 },
    };
    var found: usize = 0;
    for ([_]T.Format{ .clap, .vst3, .au }) |f| {
        const info = Installed.find(f, "Surge XT") orelse continue;
        found += 1;
        try testing.expect(info.is_instrument);
        var x = try host_m.loadInfo(gpa, info, SR, BLOCK, .{ .offline = true });
        defer x.deinit();
        const r1 = try renderNotes(gpa, x, &notes, 48000, BLOCK);
        defer r1.deinit(gpa);
        var y = try host_m.loadInfo(gpa, info, SR, BLOCK, .{ .offline = true });
        defer y.deinit();
        const r2 = try renderNotes(gpa, y, &notes, 48000, 0);
        defer r2.deinit(gpa);
        const l1 = 20 * @log10(rms(r1.l, 4800, 24000));
        const l2 = 20 * @log10(rms(r2.l, 4800, 24000));
        const first = r1.firstAbove(0.0001) orelse return error.NoOutput;
        std.debug.print("  Surge XT [{s}] io {d}->{d} peak {d:.3}, first sound at {d}, level {d:.2} / {d:.2} dB (block {d} / uneven)\n", .{ @tagName(f), x.n_in, x.n_out, r1.peak(), first, l1, l2, BLOCK });
        try testing.expect(r1.peak() > 0.01);
        try testing.expect(first < 128);
        try testing.expect(@abs(l1 - l2) < 1);
        try testing.expect(rms(r1.l, 46000, 48000) < 0.01 * rms(r1.l, 4800, 24000)); // released
    }
    if (found == 0) return error.SkipZigTest;
}

/// A plug-in whose state is another length at every call: +1 mostly, one jump past the slack.
const Restless = struct {
    var calls: i32 = 0;
    fn get(_: *juce.PluginH, buf: ?[*]u8, cap: i32) callconv(.c) i32 {
        calls += 1;
        const n: i32 = if (calls == 2) 20_000 else 100 + calls;
        const b = buf orelse return n;
        if (n > cap) return -3;
        @memset(b[0..@intCast(n)], 'x');
        return n;
    }
};

test "a state whose length changes between the size and the bytes is read whole" {
    var dummy: u8 = 0;
    Restless.calls = 0;
    const st = try juce.readState(testing.allocator, Restless.get, @ptrCast(&dummy));
    defer testing.allocator.free(st);
    try testing.expectEqual(@as(usize, 104), st.len); // 2nd call jumped: asked again, 4th call's bytes
    for (st) |c| try testing.expectEqual(@as(u8, 'x'), c);
}
