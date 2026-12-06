//! `3daw-plughost`: the helper process for crash-isolated work (R5 §2.5, D46).
//!   3daw-plughost --scan                         scan items from stdin, results on fd 3
//!   3daw-plughost --list-au                      AU identifiers on fd 3
//!   3daw-plughost --sandbox <shm> <sem> <size>   host one plugin; control on fd 3
const std = @import("std");
const plugins = @import("plugins");
const sys = plugins.sys;
const sandbox = plugins.sandbox;
const T = plugins.types;

/// Plugins crash in here on purpose sometimes: die with the real signal so the parent sees it
/// (Zig's handler would turn a SIGSEGV into an abort).
pub const std_options: std.Options = .{ .enable_segfault_handler = false };

pub fn main(init: std.process.Init.Minimal) !void {
    var it = init.args.iterate();
    _ = it.next();
    const mode = it.next() orelse return usage();
    if (std.mem.eql(u8, mode, "--scan")) return plugins.scanner.childScan(3);
    if (std.mem.eql(u8, mode, "--list-au")) return plugins.scanner.childListAu(3);
    if (std.mem.eql(u8, mode, "--sandbox")) {
        const shm = it.next() orelse return usage();
        const sem = it.next() orelse return usage();
        const size = std.fmt.parseInt(usize, it.next() orelse return usage(), 10) catch return usage();
        return serve(shm, sem, size);
    }
    return usage();
}

fn usage() void {
    std.debug.print("3daw-plughost: helper process of 3DAW (plugin scanning and sandboxing); not meant to be run by hand\n", .{});
}

const Server = struct {
    gpa: std.mem.Allocator,
    shm: sandbox.Shm,
    sem: *sys.sem_t,
    inst: ?*plugins.Instance = null,
    audio: ?std.Thread = null,
    /// Pause handshake for main-thread work that must not overlap `process` (CLAP restart).
    paused: std.atomic.Value(u32) = .init(0),
    busy: std.atomic.Value(u32) = .init(0),

    fn audioMain(s: *Server) void {
        _ = sys.pthread_set_qos_class_self_np(sys.QOS_CLASS_USER_INTERACTIVE, 0);
        const h = s.shm.hdr();
        const inst = s.inst.?;
        var ins: [sandbox.max_ch][]const f32 = undefined;
        var outs: [sandbox.max_ch][]f32 = undefined;
        var last = @atomicLoad(u32, &h.req_seq, .acquire);
        while (sandbox.childWait(h, s.sem, last)) {
            last = @atomicLoad(u32, &h.req_seq, .acquire);
            const frames = @min(@atomicLoad(u32, &h.frames, .acquire), h.max_block);
            while (sandbox.ringPop(h)) |p| _ = inst.setParam(p.id, p.value);
            for (0..inst.n_in) |c| ins[c] = s.shm.chan(false, c)[0..frames];
            for (0..inst.n_out) |c| outs[c] = s.shm.chan(true, c)[0..frames];
            s.busy.store(1, .seq_cst);
            if (s.paused.load(.seq_cst) == 0) {
                inst.process(ins[0..@min(inst.n_in, sandbox.max_ch)], outs[0..@min(inst.n_out, sandbox.max_ch)], frames);
            } else for (outs[0..@min(inst.n_out, sandbox.max_ch)]) |o| @memset(o, 0);
            s.busy.store(0, .seq_cst);
            @atomicStore(u32, &h.done_seq, last, .release);
        }
    }

    fn idle(s: *Server) void {
        const inst = s.inst orelse return;
        if (inst.needsRestart()) {
            // Pause the audio thread: a CLAP restart deactivates/reactivates the plugin.
            s.paused.store(1, .seq_cst);
            while (s.busy.load(.seq_cst) != 0) std.atomic.spinLoopHint();
            _ = inst.idle();
            s.paused.store(0, .seq_cst);
        } else _ = inst.idle();
        @atomicStore(u32, &s.shm.hdr().latency, inst.latency(), .release);
        plugins.editor.pumpEvents();
    }

    fn handle(s: *Server, tag: u8, data: []const u8) !void {
        const fd = 3;
        if (tag < 1 or tag > @intFromEnum(sandbox.Op.has_editor)) return sandbox.sendMsg(fd, 1, "bad op");
        const op: sandbox.Op = @enumFromInt(tag);
        switch (op) {
            .load => {
                const m = try std.json.parseFromSlice(sandbox.LoadMsg, s.gpa, data, .{ .allocate = .alloc_always });
                // keep m alive: Info strings are referenced only during load
                defer m.deinit();
                const inst = plugins.loadInfo(s.gpa, m.value.info, m.value.sample_rate, m.value.max_block, .{ .offline = m.value.offline }) catch |e| {
                    return sandbox.sendMsg(fd, 1, @errorName(e));
                };
                s.inst = inst;
                const h = s.shm.hdr();
                h.n_in = inst.n_in;
                h.n_out = inst.n_out;
                @atomicStore(u32, &h.latency, inst.latency(), .release);
                const js = try std.json.Stringify.valueAlloc(s.gpa, sandbox.LoadReply{ .n_in = inst.n_in, .n_out = inst.n_out, .latency = inst.latency(), .has_editor = inst.hasEditor() }, .{});
                defer s.gpa.free(js);
                s.audio = try std.Thread.spawn(.{}, audioMain, .{s});
                try sandbox.sendMsg(fd, 0, js);
            },
            .get_state => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                const st = inst.getState(s.gpa) catch |e| return sandbox.sendMsg(fd, 1, @errorName(e));
                defer s.gpa.free(st);
                try sandbox.sendMsg(fd, 0, st);
            },
            .set_state => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                inst.setState(data) catch |e| return sandbox.sendMsg(fd, 1, @errorName(e));
                @atomicStore(u32, &s.shm.hdr().latency, inst.latency(), .release);
                try sandbox.sendMsg(fd, 0, "");
            },
            .params => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                var arena = std.heap.ArenaAllocator.init(s.gpa);
                defer arena.deinit();
                const ps = inst.params(arena.allocator()) catch |e| return sandbox.sendMsg(fd, 1, @errorName(e));
                const js = try std.json.Stringify.valueAlloc(arena.allocator(), ps, .{});
                try sandbox.sendMsg(fd, 0, js);
            },
            .has_editor => try sandbox.sendMsg(fd, 0, if (s.inst != null and s.inst.?.hasEditor()) "1" else "0"),
            .open_editor => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                plugins.editor.ensureApp(true);
                inst.openEditor() catch |e| return sandbox.sendMsg(fd, 1, @errorName(e));
                try sandbox.sendMsg(fd, 0, "");
            },
            .close_editor => {
                if (s.inst) |inst| inst.closeEditor();
                try sandbox.sendMsg(fd, 0, "");
            },
            .quit => return error.Quit,
        }
    }
};

fn serve(shm_name: []const u8, sem_name: []const u8, size: usize) void {
    const gpa = std.heap.c_allocator;
    var nb: [64]u8 = undefined;
    const sz = std.fmt.bufPrintZ(&nb, "{s}", .{shm_name}) catch return;
    const fd = sys.shm_open(sz.ptr, sys.O_RDWR);
    if (fd < 0) return;
    const shm = sandbox.Shm.map(fd, size) catch return;
    _ = sys.close(fd);
    if (shm.hdr().magic != sandbox.magic) return;
    var sb: [64]u8 = undefined;
    const semz = std.fmt.bufPrintZ(&sb, "{s}", .{sem_name}) catch return;
    const sem_raw = sys.sem_open(semz.ptr, 0);
    if (sem_raw == null or @intFromPtr(sem_raw) == sys.SEM_FAILED) return;
    var s: Server = .{ .gpa = gpa, .shm = shm, .sem = sem_raw.? };

    while (true) {
        const m = sandbox.recvMsg(gpa, 3, 5) catch |e| switch (e) {
            error.Timeout => {
                s.idle();
                continue;
            },
            else => break, // parent gone
        };
        defer gpa.free(m.data);
        s.handle(m.tag, m.data) catch break;
        s.idle();
    }
    @atomicStore(u32, &shm.hdr().quit, 1, .release);
    _ = sys.sem_post(s.sem);
    if (s.audio) |t| t.join();
    if (s.inst) |inst| inst.deinit();
}
