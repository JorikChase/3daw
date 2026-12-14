//! Out-of-process plugins (D46, R5 §2.5). The parent's `Client` looks like any other backend to
//! `Instance`; the plugin itself runs in a `3daw-plughost --sandbox` child.
//!
//! * Audio: one shared-memory block per instance (header + param ring + in/out channels).
//!   Parent writes inputs, bumps `req_seq`, posts the named semaphore only if the child went to
//!   sleep; the child spins briefly, then sleeps on the semaphore, processes, sets `done_seq`.
//!   The parent spins until `done_seq` or the deadline: a miss or a crash outputs silence for the
//!   block. The parent never blocks on the child.
//! * Control (main thread): length-prefixed request/reply over a socketpair (child fd 3).
//! * Crash: a monitor thread sits in waitpid(); when the child dies `crashed` is set and the
//!   instance keeps outputting silence. Nothing propagates to the host process.
const std = @import("std");
const sys = @import("sys.zig");
const T = @import("types.zig");

pub const max_ch = 16;
pub const magic: u32 = 0x3DA0_5B10; // M4: note events in the header

pub const Item = extern struct { id: u32, _pad: u32 = 0, value: f64 };
pub const ring_cap = 512;
pub const ev_cap = 512;
pub const touch_cap = 512;

/// Lives at the start of the shared mapping. Fields are accessed with @atomicLoad/@atomicStore.
pub const Header = extern struct {
    magic: u32,
    max_block: u32,
    n_in: u32 = 0,
    n_out: u32 = 0,
    req_seq: u32 = 0,
    done_seq: u32 = 0,
    frames: u32 = 0,
    child_waiting: u32 = 0,
    quit: u32 = 0,
    latency: u32 = 0,
    q_head: u32 = 0,
    q_tail: u32 = 0,
    n_pev: u32 = 0,
    n_mev: u32 = 0,
    n_nev: u32 = 0,
    /// D128: this block's transport (has_tr 0 = none).
    has_tr: u32 = 0,
    tr_playing: u32 = 0,
    tr_bpb: u32 = 4,
    tr_bpm: f64 = 120,
    tr_beats: f64 = 0,
    /// Child → parent ring of editor edits (touches).
    t_head: u32 = 0,
    t_tail: u32 = 0,
    q: [ring_cap]Item = undefined,
    pev: [ev_cap]T.ParamEvent = undefined,
    mev: [ev_cap]T.ModEvent = undefined,
    nev: [ev_cap]T.NoteEvent = undefined,
    touches: [touch_cap]T.ParamTouch = undefined,
};

/// Child main thread → parent main thread.
pub fn touchPush(h: *Header, t: T.ParamTouch) bool {
    const tl = @atomicLoad(u32, &h.t_tail, .monotonic);
    if (tl -% ld(&h.t_head) >= touch_cap) return false;
    h.touches[tl % touch_cap] = t;
    st(&h.t_tail, tl +% 1);
    return true;
}
pub fn touchPop(h: *Header) ?T.ParamTouch {
    const hd = @atomicLoad(u32, &h.t_head, .monotonic);
    if (hd == ld(&h.t_tail)) return null;
    const t = h.touches[hd % touch_cap];
    st(&h.t_head, hd +% 1);
    return t;
}

pub fn shmSize(max_block: u32) usize {
    const hdr = std.mem.alignForward(usize, @sizeOf(Header), 64);
    return hdr + 2 * max_ch * @as(usize, max_block) * @sizeOf(f32);
}

pub const Shm = struct {
    base: [*]align(16384) u8,
    size: usize,

    pub fn hdr(s: Shm) *Header {
        return @ptrCast(s.base);
    }
    pub fn chan(s: Shm, out: bool, c: usize) [*]f32 {
        const h = std.mem.alignForward(usize, @sizeOf(Header), 64);
        const mb: usize = s.hdr().max_block;
        const idx = @as(usize, if (out) max_ch else 0) + c;
        return @ptrCast(@alignCast(s.base + h + idx * mb * @sizeOf(f32)));
    }

    pub fn map(fd: c_int, size: usize) !Shm {
        const addr = sys.mmap(null, size, sys.PROT_READ | sys.PROT_WRITE, sys.MAP_SHARED, fd, 0);
        if (addr == sys.MAP_FAILED) return error.MapFailed;
        return .{ .base = @ptrFromInt(addr), .size = size };
    }
    pub fn unmap(s: Shm) void {
        _ = sys.munmap(@ptrCast(s.base), s.size);
    }
};

fn ld(p: *const u32) u32 {
    return @atomicLoad(u32, p, .acquire);
}
fn st(p: *u32, v: u32) void {
    @atomicStore(u32, p, v, .release);
}

/// Producer side of the shared param ring.
pub fn ringPush(h: *Header, it: Item) bool {
    const t = @atomicLoad(u32, &h.q_tail, .monotonic);
    if (t -% ld(&h.q_head) >= ring_cap) return false;
    h.q[t % ring_cap] = it;
    st(&h.q_tail, t +% 1);
    return true;
}
pub fn ringPop(h: *Header) ?Item {
    const hd = @atomicLoad(u32, &h.q_head, .monotonic);
    if (hd == ld(&h.q_tail)) return null;
    const it = h.q[hd % ring_cap];
    st(&h.q_head, hd +% 1);
    return it;
}

// ------------------------------------------------------------------ control protocol
pub const Op = enum(u8) { load = 1, get_state, set_state, params, open_editor, close_editor, quit, has_editor, value_to_text, text_to_value, set_editor_size, set_param_now, get_param };

pub fn sendMsg(fd: c_int, tag: u8, payload: []const u8) !void {
    var h: [5]u8 = undefined;
    std.mem.writeInt(u32, h[0..4], @intCast(payload.len), .little);
    h[4] = tag;
    try sys.writeAll(fd, &h);
    try sys.writeAll(fd, payload);
}

/// Reads one message; `timeout_ms` < 0 waits forever. Payload allocated in `gpa`.
pub fn recvMsg(gpa: std.mem.Allocator, fd: c_int, timeout_ms: c_int) !struct { tag: u8, data: []u8 } {
    var pfd = [1]sys.pollfd{.{ .fd = fd, .events = sys.POLLIN, .revents = 0 }};
    if (sys.poll(&pfd, 1, timeout_ms) <= 0) return error.Timeout;
    var h: [5]u8 = undefined;
    try sys.readAll(fd, &h);
    const n = std.mem.readInt(u32, h[0..4], .little);
    if (n > 256 << 20) return error.BadMessage;
    const data = try gpa.alloc(u8, n);
    errdefer gpa.free(data);
    try sys.readAll(fd, data);
    return .{ .tag = h[4], .data = data };
}

pub const LoadMsg = struct {
    info: T.Info,
    sample_rate: f64,
    max_block: u32,
    offline: bool,
};
pub const LoadReply = struct { n_in: u32, n_out: u32, latency: u32, has_editor: bool };

extern "c" fn posix_spawn_file_actions_addopen(fa: *sys.posix_spawn_file_actions_t, fd: c_int, path: [*:0]const u8, oflag: c_int, mode: c_uint) c_int;
const addopen = posix_spawn_file_actions_addopen;

// ------------------------------------------------------------------ parent side
var name_counter = std.atomic.Value(u32).init(0);

pub const Client = struct {
    gpa: std.mem.Allocator,
    shm: Shm,
    sem: *sys.sem_t,
    ctl: c_int,
    pid: sys.pid_t,
    monitor: ?std.Thread = null,
    n_in: u32 = 0,
    n_out: u32 = 0,
    sr: f64,
    offline: bool,
    in_ptrs: [max_ch][*]f32 = undefined,
    out_ptrs: [max_ch][*]f32 = undefined,
    crashed: std.atomic.Value(bool) = .init(false),
    exited: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    /// Raw wait status of the dead child (signal in the low 7 bits).
    status: std.atomic.Value(u32) = .init(0),
    misses: std.atomic.Value(u32) = .init(0),
    has_editor: bool = false,
    /// Realtime deadline as a fraction of the block's duration.
    deadline_frac: f64 = 0.8,

    pub fn create(gpa: std.mem.Allocator, helper: [:0]const u8, info: T.Info, sr: f64, max_block: u32, offline: bool) !*Client {
        const n = name_counter.fetchAdd(1, .monotonic);
        var shm_name_b: [32]u8 = undefined;
        var sem_name_b: [32]u8 = undefined;
        const shm_name = try std.fmt.bufPrintZ(&shm_name_b, "/tdaw.{d}.{d}", .{ sys.getpid(), n });
        const sem_name = try std.fmt.bufPrintZ(&sem_name_b, "/tdaws.{d}.{d}", .{ sys.getpid(), n });
        const size = shmSize(max_block);

        const fd = sys.shm_open(shm_name.ptr, sys.O_CREAT | sys.O_EXCL | sys.O_RDWR, @as(c_uint, 0o600));
        if (fd < 0) return error.ShmFailed;
        defer _ = sys.close(fd);
        defer _ = sys.shm_unlink(shm_name.ptr); // the child maps it before we return
        if (sys.ftruncate(fd, @intCast(size)) != 0) return error.ShmFailed;
        const shm = try Shm.map(fd, size);
        errdefer shm.unmap();
        shm.hdr().* = .{ .magic = magic, .max_block = max_block };

        const sem_raw = sys.sem_open(sem_name.ptr, sys.O_CREAT | sys.O_EXCL, @as(c_uint, 0o600), @as(c_uint, 0));
        if (@intFromPtr(sem_raw) == sys.SEM_FAILED or sem_raw == null) return error.SemFailed;
        const sem = sem_raw.?;
        defer _ = sys.sem_unlink(sem_name.ptr);
        errdefer _ = sys.sem_close(sem);

        var sv: [2]c_int = undefined;
        if (sys.socketpair(sys.AF_UNIX, sys.SOCK_STREAM, 0, &sv) != 0) return error.SpawnFailed;
        const one: c_int = 1;
        sys.ignoreSigpipe();
        _ = sys.setsockopt(sv[0], sys.SOL_SOCKET, sys.SO_NOSIGPIPE, &one, @sizeOf(c_int));
        _ = sys.setsockopt(sv[1], sys.SOL_SOCKET, sys.SO_NOSIGPIPE, &one, @sizeOf(c_int));
        var size_b: [24]u8 = undefined;
        const size_z = try std.fmt.bufPrintZ(&size_b, "{d}", .{size});
        var fa: sys.posix_spawn_file_actions_t = undefined;
        _ = sys.posix_spawn_file_actions_init(&fa);
        defer _ = sys.posix_spawn_file_actions_destroy(&fa);
        _ = sys.posix_spawn_file_actions_adddup2(&fa, sv[1], 3);
        _ = sys.posix_spawn_file_actions_addclose(&fa, sv[0]);
        // Plugins print to stdout (Surge does): keep it off the host's stdout (and off a test
        // runner's protocol pipe). stdin is never read.
        _ = addopen(&fa, 0, "/dev/null", 0, 0);
        _ = sys.posix_spawn_file_actions_adddup2(&fa, 2, 1);
        const argv = [_:null]?[*:0]const u8{ helper.ptr, "--sandbox", shm_name.ptr, sem_name.ptr, size_z.ptr };
        var pid: sys.pid_t = 0;
        const rc = sys.posix_spawn(&pid, helper.ptr, &fa, null, &argv, @ptrCast(sys.environ));
        _ = sys.close(sv[1]);
        if (rc != 0) {
            _ = sys.close(sv[0]);
            return error.SpawnFailed;
        }

        const self = try gpa.create(Client);
        self.* = .{ .gpa = gpa, .shm = shm, .sem = sem, .ctl = sv[0], .pid = pid, .sr = sr, .offline = offline };
        self.monitor = std.Thread.spawn(.{}, monitorMain, .{self}) catch null;
        errdefer self.destroy();

        const msg = try std.json.Stringify.valueAlloc(gpa, LoadMsg{ .info = info, .sample_rate = sr, .max_block = max_block, .offline = offline }, .{});
        defer gpa.free(msg);
        const reply = try self.request(.load, msg, 60_000);
        defer gpa.free(reply);
        const r = try std.json.parseFromSlice(LoadReply, gpa, reply, .{});
        defer r.deinit();
        self.n_in = @min(r.value.n_in, max_ch);
        self.n_out = @min(r.value.n_out, max_ch);
        self.has_editor = r.value.has_editor;
        for (0..max_ch) |c| {
            self.in_ptrs[c] = shm.chan(false, c);
            self.out_ptrs[c] = shm.chan(true, c);
        }
        return self;
    }

    fn monitorMain(self: *Client) void {
        var status: c_int = 0;
        while (sys.waitpid(self.pid, &status, 0) < 0) {}
        self.status.store(@bitCast(status), .release);
        self.exited.store(true, .release);
        if (!self.stopping.load(.acquire)) self.crashed.store(true, .release);
    }

    /// Main thread: one control round trip. Child gone or silent past `timeout_ms` → Crashed.
    pub fn request(self: *Client, op: Op, payload: []const u8, timeout_ms: c_int) ![]u8 {
        if (self.crashed.load(.acquire)) return error.Crashed;
        sendMsg(self.ctl, @intFromEnum(op), payload) catch return self.fail();
        const m = recvMsg(self.gpa, self.ctl, timeout_ms) catch return self.fail();
        if (m.tag != 0) {
            self.gpa.free(m.data);
            return error.RequestFailed;
        }
        return m.data;
    }

    fn fail(self: *Client) error{Crashed} {
        if (!self.exited.load(.acquire)) _ = sys.kill(self.pid, sys.SIGKILL); // hung: put it down
        self.crashed.store(true, .release);
        return error.Crashed;
    }

    pub fn inputs(self: *Client) [][*]f32 {
        return self.in_ptrs[0..self.n_in];
    }
    pub fn outputs(self: *Client) [][*]f32 {
        return self.out_ptrs[0..self.n_out];
    }

    /// Audio thread. Returns false (caller outputs silence) on a crash or a missed deadline.
    pub fn run(self: *Client, frames: u32, q: *T.ParamQueue, pev: []const T.ParamEvent, mev: []const T.ModEvent, nev: []const T.NoteEvent, base: u32, tr: ?T.Transport) bool {
        if (self.crashed.load(.acquire)) {
            while (q.pop()) |_| {}
            return false;
        }
        const h = self.shm.hdr();
        const seq = ld(&h.req_seq);
        if (ld(&h.done_seq) != seq) { // still busy with a block we gave up on
            _ = self.misses.fetchAdd(1, .monotonic);
            return false;
        }
        while (q.pop()) |it| _ = ringPush(h, .{ .id = it.id, .value = it.value });
        const np = @min(pev.len, ev_cap);
        const nm = @min(mev.len, ev_cap);
        for (pev[0..np], h.pev[0..np]) |e, *d| d.* = .{ .offset = e.offset -| base, .param = e.param, .value = e.value };
        for (mev[0..nm], h.mev[0..nm]) |e, *d| d.* = .{ .offset = e.offset -| base, .param = e.param, .amount = e.amount };
        st(&h.n_pev, @intCast(np));
        st(&h.n_mev, @intCast(nm));
        const nn = @min(nev.len, ev_cap);
        for (nev[0..nn], h.nev[0..nn]) |e, *d| {
            d.* = e;
            d.offset = e.offset -| base;
        }
        st(&h.n_nev, @intCast(nn));
        if (tr) |t| {
            h.tr_bpm = t.bpm;
            h.tr_beats = t.beats;
            st(&h.tr_playing, @intFromBool(t.playing));
            st(&h.tr_bpb, t.beats_per_bar);
        }
        st(&h.has_tr, @intFromBool(tr != null));
        st(&h.frames, frames);
        // seq_cst on both sides of the sleep handshake (childWait): with acquire / release only,
        // the child's load of `req_seq` may pass its store of `child_waiting` (Apple silicon's
        // LDAPR), both sides miss each other, nobody posts and the child sleeps for good.
        @atomicStore(u32, &h.req_seq, seq +% 1, .seq_cst);
        if (@atomicRmw(u32, &h.child_waiting, .Xchg, 0, .seq_cst) == 1) _ = sys.sem_post(self.sem);

        const t0 = sys.nowNs();
        const budget: u64 = if (self.offline)
            10 * std.time.ns_per_s
        else
            @intFromFloat(@as(f64, @floatFromInt(frames)) / self.sr * 1e9 * self.deadline_frac);
        var spins: u32 = 0;
        while (ld(&h.done_seq) != seq +% 1) {
            if (self.crashed.load(.acquire)) return false;
            spins +%= 1;
            if (spins & 63 == 0) {
                const el = sys.nowNs() - t0;
                if (el > budget) {
                    _ = self.misses.fetchAdd(1, .monotonic);
                    return false;
                }
                if (self.offline and el > std.time.ns_per_ms) _ = sys.sched_yield();
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }

    /// Main thread: editor edits forwarded by the child.
    pub fn drainTouches(self: *Client, out: []T.ParamTouch) usize {
        var n: usize = 0;
        while (n < out.len) : (n += 1) out[n] = touchPop(self.shm.hdr()) orelse break;
        return n;
    }

    pub fn latency(self: *Client) u32 {
        return ld(&self.shm.hdr().latency);
    }

    pub fn destroy(self: *Client) void {
        self.stopping.store(true, .release);
        if (!self.exited.load(.acquire)) {
            sendMsg(self.ctl, @intFromEnum(Op.quit), "") catch {};
            st(&self.shm.hdr().quit, 1);
            _ = sys.sem_post(self.sem);
            var waited: u32 = 0;
            while (!self.exited.load(.acquire) and waited < 2000) : (waited += 5) _ = sys.usleep(5000);
            if (!self.exited.load(.acquire)) _ = sys.kill(self.pid, sys.SIGKILL);
        }
        if (self.monitor) |t| t.join() else {
            var s: c_int = 0;
            _ = sys.waitpid(self.pid, &s, 0);
        }
        _ = sys.close(self.ctl);
        _ = sys.sem_close(self.sem);
        self.shm.unmap();
        self.gpa.destroy(self);
    }
};

// ------------------------------------------------------------------ child side (3daw-plughost --sandbox)
/// Where the child's audio thread starts counting: the last block done, not the last one asked
/// for. Under load the thread can start after the parent posted its first request (no one was
/// waiting, so no sem_post); counting from `req_seq` would take that request as handled and
/// sleep until a next one that never comes, while the parent waits for this one (silence for
/// good: the full-suite flake of "sandbox: a crashing plugin …").
pub fn startSeq(h: *const Header) u32 {
    return @atomicLoad(u32, &h.done_seq, .acquire);
}

/// Waits for the next request (bounded spin, then the semaphore). Returns false on quit.
pub fn childWait(h: *Header, sem: *sys.sem_t, last: u32) bool {
    var i: u32 = 0;
    while (true) {
        if (ld(&h.quit) != 0) return false;
        if (ld(&h.req_seq) != last) return true;
        i += 1;
        if (i < 4000) {
            std.atomic.spinLoopHint();
            continue;
        }
        // Dekker handshake with Client.run: announce the sleep, then look again. Both must be
        // seq_cst (a release store then an acquire load may be reordered: a lost wakeup).
        @atomicStore(u32, &h.child_waiting, 1, .seq_cst);
        if (@atomicLoad(u32, &h.req_seq, .seq_cst) != last or ld(&h.quit) != 0) {
            // Parent may already have consumed the flag and posted: eat that post.
            if (@atomicRmw(u32, &h.child_waiting, .Xchg, 0, .seq_cst) == 0) _ = sys.sem_wait(sem);
            continue;
        }
        _ = sys.sem_wait(sem);
        i = 0;
    }
}
