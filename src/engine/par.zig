//! Parallel track rendering (docs/perf/2026-12.md). A pool of realtime worker threads (joined to
//! the device's audio workgroup on macOS) plus the audio thread itself render the tracks of one
//! segment in dependency order (`sched.zig`). Output is bit-identical to the single-thread loop:
//! tracks write private buffers that are summed into buses / the master in the single-thread order.
//!
//! Audio thread, per segment (RT-safe: no allocation, no locks, one non-blocking futex wake):
//!   publish the job (generation-tagged), queue the nodes without dependencies, wake the workers,
//!   then help: claim and run ready nodes until all are done, then sum the master in order.
//! Workers: sleep on the futex; on wake, claim and run ready nodes of the current generation.
//! A claim is a CAS on a generation-tagged counter, so a late worker can never touch a later
//! segment's state with a stale view.
//!
//! Deadline-aware fallback: when the audio thread waits idle for workers (all remaining nodes are
//! running elsewhere) longer than a quarter of the segment in 3 segments running, the renderer
//! goes single-thread for ~2 s, then tries again. Output is identical either way.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const render = @import("render.zig");
const graph = @import("graph.zig");

/// Largest segment rendered in parallel (realtime device buffers); larger ones run single-thread.
pub const max_block = 1024;
pub const max_send_slots = 256;
/// Sends per track handled in parallel mode.
pub const max_track_sends = 32;
pub const max_workers = 15;

pub const supported = builtin.os.tag == .macos;

// ---- Darwin: futex, realtime policy, audio workgroup, timebase
extern "c" fn __ulock_wait(op: u32, addr: ?*anyopaque, value: u64, timeout_us: u32) c_int;
extern "c" fn __ulock_wake(op: u32, addr: ?*anyopaque, wake_value: u64) c_int;
const UL_COMPARE_AND_WAIT: u32 = 1;
const ULF_WAKE_ALL: u32 = 0x100;
const ULF_NO_ERRNO: u32 = 0x1000000;
extern "c" fn mach_absolute_time() u64;
extern "c" fn mach_thread_self() u32;
extern "c" fn mach_port_deallocate(task: u32, name: u32) c_int;
extern "c" var mach_task_self_: u32;
extern "c" fn thread_policy_set(thread: u32, flavor: u32, policy: *const anyopaque, count: u32) c_int;
const THREAD_TIME_CONSTRAINT_POLICY: u32 = 2;
const TimeConstraint = extern struct { period: u32, computation: u32, constraint: u32, preemptible: u32 };
const Timebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *Timebase) c_int;
pub const JoinToken = extern struct { sig: u32 = 0, opaque_: [36]u8 = @splat(0) };
extern "c" fn os_workgroup_join(wg: *anyopaque, token: *JoinToken) c_int;
extern "c" fn os_workgroup_leave(wg: *anyopaque, token: *JoinToken) void;
extern "c" fn os_workgroup_max_parallel_threads(wg: *anyopaque, attr: ?*anyopaque) c_int;

/// Performance cores (Apple Silicon `hw.perflevel0.physicalcpu`; else all logical CPUs).
pub fn perfCores() u32 {
    if (!supported) return 1;
    var v: c_int = 0;
    var len: usize = @sizeOf(c_int);
    if (std.c.sysctlbyname("hw.perflevel0.physicalcpu", &v, &len, null, 0) == 0 and v > 0) return @intCast(v);
    len = @sizeOf(c_int);
    if (std.c.sysctlbyname("hw.logicalcpu", &v, &len, null, 0) == 0 and v > 0) return @intCast(v);
    return 1;
}

pub const Config = struct {
    /// Worker threads besides the audio thread.
    workers: u32,
    sample_rate: f64,
    /// Device buffer (frames) for the realtime policy's period.
    buffer_frames: u32 = 128,
    /// The device IO thread's workgroup (`kAudioDevicePropertyIOThreadOSWorkgroup`), or null.
    workgroup: ?*anyopaque = null,
    /// Time-constraint (realtime) policy for the workers. Off for offline renders (export.zig):
    /// they must never compete with the device's realtime threads.
    realtime: bool = true,
    /// The deadline-aware fallback to single thread (realtime only). Tests that count parallel
    /// segments turn it off: it reacts to wall-clock waits, which a loaded machine stretches.
    deadline_fallback: bool = true,
};

pub const Stats = struct {
    parallel_segments: u64 = 0,
    single_segments: u64 = 0,
    /// Nodes run by workers (the rest ran on the audio thread).
    worker_nodes: u64 = 0,
    total_nodes: u64 = 0,
    fallbacks: u64 = 0,
    /// Longest idle wait of the audio thread for workers in one segment (ns).
    max_wait_ns: u64 = 0,
    workgroup_joined: u32 = 0,
    rt_policy_ok: u32 = 0,
};

const A64 = std.atomic.Value(u64);
const A32 = std.atomic.Value(u32);
const A16 = std.atomic.Value(u16);

const Job = struct {
    r: *render.Renderer = undefined,
    g: *const graph.Graph = undefined,
    n: usize = 0,
    out_l: []f32 = &.{},
    out_r: []f32 = &.{},
};

const Worker = struct {
    par: *Par,
    index: u32,
    thread: ?std.Thread = null,
    scratch: *render.Scratch,
};

/// The pool on macOS; elsewhere (wasm: the AudioWorklet is single-threaded) a stub that never
/// renders in parallel.
pub const Par = if (supported) ParImpl else ParStub;

const ParStub = struct {
    workers: []const u8 = &.{},
    pub fn create(_: std.mem.Allocator, _: Config) !*Par {
        return error.Unsupported;
    }
    pub fn destroy(_: *Par) void {}
    pub fn stats(_: *const Par) Stats {
        return .{};
    }
    pub fn segment(_: *Par, _: *render.Renderer, _: *const graph.Graph, _: []f32, _: []f32) bool {
        return false;
    }
};

const ParImpl = struct {
    gpa: std.mem.Allocator,
    cfg: Config,
    workers: []Worker,
    running: std.atomic.Value(bool) = .init(true),
    /// Futex word: bumped by the audio thread once per parallel segment.
    wake: A32 = .init(0),
    gen: u32 = 0,
    job: Job = .{},
    /// (generation << 32) | count: queued nodes / claimed nodes.
    push: A64 align(128) = .init(0),
    pop: A64 align(128) = .init(0),
    done: A32 align(128) = .init(0),
    /// Nodes of the current segment.
    nodes: A32 = .init(0),
    /// Queue slot k: (generation & 0xffff) << 16 | order position.
    ready: [graph.max_tracks]A32 = @splat(.init(0)),
    pending: [graph.max_tracks]A16 = @splat(.init(0)),
    /// Private post-fader outputs (by order position) and send signals (by send slot).
    tout: *[graph.max_tracks][2][max_block]f32,
    sends: *[max_send_slots][2][max_block]f32,
    // audio-thread-only fallback state
    ticks_ns: f64 = 1,
    strikes: u32 = 0,
    single_until: u64 = 0,
    // stats (written by the audio thread / workers, read by the control thread)
    st_par: A64 = .init(0),
    st_single: A64 = .init(0),
    st_worker_nodes: A64 = .init(0),
    st_total_nodes: A64 = .init(0),
    st_fallbacks: A64 = .init(0),
    st_max_wait: A64 = .init(0),
    st_joined: A32 = .init(0),
    st_rt: A32 = .init(0),

    /// Control thread. Spawns `cfg.workers` realtime threads (none on unsupported targets).
    pub fn create(gpa: std.mem.Allocator, cfg: Config) !*Par {
        const p = try gpa.create(Par);
        errdefer gpa.destroy(p);
        const nw = if (supported) @min(cfg.workers, max_workers) else 0;
        p.* = .{ .gpa = gpa, .cfg = cfg, .workers = &.{}, .tout = undefined, .sends = undefined };
        p.tout = try gpa.create([graph.max_tracks][2][max_block]f32);
        errdefer gpa.destroy(p.tout);
        p.sends = try gpa.create([max_send_slots][2][max_block]f32);
        errdefer gpa.destroy(p.sends);
        @memset(std.mem.asBytes(p.tout), 0); // touch the pages now
        @memset(std.mem.asBytes(p.sends), 0);
        var tb: Timebase = .{ .numer = 1, .denom = 1 };
        if (supported) _ = mach_timebase_info(&tb);
        p.ticks_ns = @as(f64, @floatFromInt(tb.numer)) / @as(f64, @floatFromInt(tb.denom));
        p.workers = try gpa.alloc(Worker, nw);
        errdefer gpa.free(p.workers);
        var made: usize = 0;
        errdefer for (p.workers[0..made]) |w| gpa.destroy(w.scratch);
        for (p.workers, 0..) |*w, i| {
            w.* = .{ .par = p, .index = @intCast(i), .scratch = try gpa.create(render.Scratch) };
            w.scratch.init();
            made += 1;
        }
        var started: usize = 0;
        errdefer {
            p.running.store(false, .release);
            p.wakeAll();
            for (p.workers[0..started]) |*w| w.thread.?.join();
        }
        for (p.workers) |*w| {
            w.thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, workerMain, .{w});
            started += 1;
        }
        return p;
    }

    /// Control thread, with the audio thread stopped (no segment in flight).
    pub fn destroy(p: *Par) void {
        p.running.store(false, .release);
        p.wakeAll();
        for (p.workers) |*w| if (w.thread) |t| t.join();
        for (p.workers) |w| p.gpa.destroy(w.scratch);
        p.gpa.free(p.workers);
        p.gpa.destroy(p.tout);
        p.gpa.destroy(p.sends);
        p.gpa.destroy(p);
    }

    pub fn stats(p: *const Par) Stats {
        return .{
            .parallel_segments = p.st_par.load(.monotonic),
            .single_segments = p.st_single.load(.monotonic),
            .worker_nodes = p.st_worker_nodes.load(.monotonic),
            .total_nodes = p.st_total_nodes.load(.monotonic),
            .fallbacks = p.st_fallbacks.load(.monotonic),
            .max_wait_ns = p.st_max_wait.load(.monotonic),
            .workgroup_joined = p.st_joined.load(.monotonic),
            .rt_policy_ok = p.st_rt.load(.monotonic),
        };
    }

    fn wakeAll(p: *Par) void {
        _ = p.wake.fetchAdd(1, .release);
        if (supported) _ = __ulock_wake(UL_COMPARE_AND_WAIT | ULF_WAKE_ALL | ULF_NO_ERRNO, @ptrCast(&p.wake.raw), 0);
    }

    fn eligible(p: *Par, g: *const graph.Graph, n: usize) bool {
        const s = &g.sched;
        if (p.workers.len == 0 or n > max_block or s.n < 2 or s.n_send_slots > max_send_slots) return false;
        if (s.depth >= s.n) return false; // a pure chain: nothing to share
        for (g.tracks) |t| if (t.sends.len > max_track_sends) return false;
        return true;
    }

    /// Audio thread: render the tracks of one segment (after `segment` zeroed the outputs and
    /// buses and evaluated the modulators). False: not eligible, caller renders single-thread.
    pub fn segment(p: *Par, r: *render.Renderer, g: *const graph.Graph, out_l: []f32, out_r: []f32) bool {
        const n = out_l.len;
        if (!p.eligible(g, n)) return false;
        const now = mach_absolute_time();
        if (now < p.single_until) {
            _ = p.st_single.fetchAdd(1, .monotonic);
            return false;
        }
        const s = &g.sched;
        p.gen +%= 1;
        if (p.gen & 0xffff == 0) p.gen +%= 1; // slot tags are 16-bit; never 0
        const gen = p.gen;
        p.job = .{ .r = r, .g = g, .n = n, .out_l = out_l, .out_r = out_r };
        for (0..s.n) |i| p.pending[i].store(s.ndeps[i], .monotonic);
        p.done.store(0, .monotonic);
        p.nodes.store(s.n, .monotonic);
        const tag = @as(u64, gen) << 32;
        p.pop.store(tag, .release);
        p.push.store(tag, .release);
        var initial: u32 = 0;
        for (0..s.n) |i| if (s.ndeps[i] == 0) {
            p.enqueue(gen, @intCast(i));
            initial += 1;
        };
        if (initial > 1) p.wakeAll();

        // help until every node is done
        var waited: u64 = 0;
        while (p.done.load(.acquire) < s.n) {
            if (p.tryRun(&r.sc, false)) continue;
            const w0 = mach_absolute_time();
            while (p.done.load(.acquire) < s.n and !p.claimable()) std.atomic.spinLoopHint();
            waited += mach_absolute_time() - w0;
        }
        // master: the tracks without a destination, in the single-thread order
        for (s.master) |m| {
            const src = &p.tout[m.pos];
            for (out_l, src[0][0..n]) |*o, x| o.* += x;
            for (out_r, src[1][0..n]) |*o, x| o.* += x;
        }
        // deadline-aware fallback
        const wait_ns: u64 = @intFromFloat(@as(f64, @floatFromInt(waited)) * p.ticks_ns);
        const seg_ns: u64 = @intFromFloat(@as(f64, @floatFromInt(n)) / p.cfg.sample_rate * 1e9);
        if (wait_ns > p.st_max_wait.load(.monotonic)) p.st_max_wait.store(wait_ns, .monotonic);
        if (p.cfg.realtime and p.cfg.deadline_fallback and wait_ns * 4 > seg_ns) { // offline renders have no deadline
            p.strikes += 1;
            if (p.strikes >= 3) {
                p.strikes = 0;
                p.single_until = now + @as(u64, @intFromFloat(2e9 / p.ticks_ns));
                _ = p.st_fallbacks.fetchAdd(1, .monotonic);
            }
        } else p.strikes = 0;
        _ = p.st_par.fetchAdd(1, .monotonic);
        _ = p.st_total_nodes.fetchAdd(s.n, .monotonic);
        return true;
    }

    fn enqueue(p: *Par, gen: u32, pos: u16) void {
        const k: usize = @intCast(p.push.fetchAdd(1, .acq_rel) & 0xffff_ffff);
        p.ready[k].store((gen & 0xffff) << 16 | pos, .release);
    }

    fn claimable(p: *Par) bool {
        const pc = p.pop.load(.acquire);
        const ph = p.push.load(.acquire);
        return pc >> 32 == ph >> 32 and (pc & 0xffff_ffff) < (ph & 0xffff_ffff);
    }

    /// Claim and run one ready node of the current generation. False: nothing claimable now.
    fn tryRun(p: *Par, w: *render.Scratch, is_worker: bool) bool {
        const pc = p.pop.load(.acquire);
        const ph = p.push.load(.acquire);
        if (pc >> 32 != ph >> 32 or (pc & 0xffff_ffff) >= (ph & 0xffff_ffff)) return false;
        if (p.pop.cmpxchgWeak(pc, pc + 1, .acq_rel, .monotonic) != null) return true; // raced: retry
        const gen: u32 = @intCast(pc >> 32);
        const k: usize = @intCast(pc & 0xffff_ffff);
        const want = (gen & 0xffff) << 16;
        var v = p.ready[k].load(.acquire);
        while (v & 0xffff_0000 != want) : (v = p.ready[k].load(.acquire)) std.atomic.spinLoopHint();
        p.runNode(w, gen, @intCast(v & 0xffff));
        if (is_worker) _ = p.st_worker_nodes.fetchAdd(1, .monotonic);
        return true;
    }

    fn runNode(p: *Par, w: *render.Scratch, gen: u32, pos: u16) void {
        const j = p.job; // valid: this segment cannot end before this node is done
        const g = j.g;
        const s = &g.sched;
        const n = j.n;
        const t = &g.tracks[if (g.order.len > 0) g.order[pos] else pos];
        // bus input: earlier contributions in the single-thread order
        if (t.bus) |b| for (s.mixOf(pos)) |m| {
            const src = if (m.send_slot) |sl| &p.sends[sl] else &p.tout[m.pos];
            for (j.r.bus[b][0][0..n], src[0][0..n]) |*o, x| o.* += x;
            for (j.r.bus[b][1][0..n], src[1][0..n]) |*o, x| o.* += x;
        };
        var sl: [max_track_sends][2][]f32 = undefined;
        for (0..t.sends.len) |i| {
            const slot = &p.sends[s.send_base[pos] + i];
            sl[i] = .{ slot[0][0..n], slot[1][0..n] };
        }
        const out = &p.tout[pos];
        j.r.renderTrack(w, g, t, n, j.out_l, j.out_r, .{ .out = .{ out[0][0..n], out[1][0..n] }, .assign = true, .sends = sl[0..t.sends.len] });
        for (s.succOf(pos)) |nx| if (p.pending[nx].fetchSub(1, .acq_rel) == 1) p.enqueue(gen, nx);
        _ = p.done.fetchAdd(1, .acq_rel);
    }
};

fn workerMain(w: *Worker) void {
    const p = w.par;
    if (supported and p.cfg.realtime) {
        // realtime policy (period = buffer), then the device workgroup (realtime threads only)
        const period_ns = @as(f64, @floatFromInt(p.cfg.buffer_frames)) / p.cfg.sample_rate * 1e9;
        const per: u32 = @intFromFloat(period_ns / p.ticks_ns);
        const pol: TimeConstraint = .{ .period = per, .computation = per / 2, .constraint = per, .preemptible = 1 };
        const me = mach_thread_self();
        if (thread_policy_set(me, THREAD_TIME_CONSTRAINT_POLICY, &pol, 4) == 0) _ = p.st_rt.fetchAdd(1, .monotonic);
        _ = mach_port_deallocate(mach_task_self_, me);
    }
    var token: JoinToken = .{};
    const joined = if (supported) if (p.cfg.workgroup) |wg| os_workgroup_join(wg, &token) == 0 else false else false;
    if (joined) _ = p.st_joined.fetchAdd(1, .monotonic);
    defer if (joined) os_workgroup_leave(p.cfg.workgroup.?, &token);

    var seen = p.wake.load(.acquire);
    while (p.running.load(.acquire)) {
        // sleep until the audio thread bumps `wake` (spurious wake-ups just loop)
        while (p.wake.load(.acquire) == seen and p.running.load(.acquire)) {
            _ = __ulock_wait(UL_COMPARE_AND_WAIT | ULF_NO_ERRNO, @ptrCast(&p.wake.raw), seen, 0);
        }
        seen = p.wake.load(.acquire);
        if (!p.running.load(.acquire)) break;
        core.rt.tripwire.enter();
        // help until this segment is done (successors become ready as nodes finish), then sleep
        const g0 = p.pop.load(.acquire) >> 32;
        while (true) {
            if (p.tryRun(w.scratch, true)) continue;
            if (p.pop.load(.acquire) >> 32 != g0) break; // a newer segment: its wake is pending
            if (p.done.load(.acquire) >= p.nodes.load(.acquire)) break;
            std.atomic.spinLoopHint();
        }
        core.rt.tripwire.leave();
    }
}
