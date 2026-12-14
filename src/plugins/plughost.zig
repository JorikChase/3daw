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
        sys.setQos(sys.QOS_CLASS_USER_INTERACTIVE);
        const h = s.shm.hdr();
        const inst = s.inst.?;
        var ins: [sandbox.max_ch][]const f32 = undefined;
        var outs: [sandbox.max_ch][]f32 = undefined;
        var last = sandbox.startSeq(h); // a request posted before this thread ran is still taken
        while (sandbox.childWait(h, s.sem, last)) {
            last = @atomicLoad(u32, &h.req_seq, .acquire);
            const frames = @min(@atomicLoad(u32, &h.frames, .acquire), h.max_block);
            while (sandbox.ringPop(h)) |p| _ = inst.setParam(p.id, p.value);
            const np = @min(@atomicLoad(u32, &h.n_pev, .acquire), sandbox.ev_cap);
            const nm = @min(@atomicLoad(u32, &h.n_mev, .acquire), sandbox.ev_cap);
            const nn = @min(@atomicLoad(u32, &h.n_nev, .acquire), sandbox.ev_cap);
            for (0..inst.n_in) |c| ins[c] = s.shm.chan(false, c)[0..frames];
            for (0..inst.n_out) |c| outs[c] = s.shm.chan(true, c)[0..frames];
            s.busy.store(1, .seq_cst);
            if (s.paused.load(.seq_cst) == 0) {
                inst.processEvents(ins[0..@min(inst.n_in, sandbox.max_ch)], outs[0..@min(inst.n_out, sandbox.max_ch)], frames, .{ .params = h.pev[0..np], .mods = h.mev[0..nm], .notes = h.nev[0..nn], .transport = if (@atomicLoad(u32, &h.has_tr, .acquire) != 0) .{ .playing = @atomicLoad(u32, &h.tr_playing, .acquire) != 0, .bpm = h.tr_bpm, .beats = h.tr_beats, .beats_per_bar = @intCast(@atomicLoad(u32, &h.tr_bpb, .acquire)) } else null });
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
        var tb: [64]T.ParamTouch = undefined;
        while (true) {
            const n = inst.drainTouches(&tb);
            for (tb[0..n]) |t| _ = sandbox.touchPush(s.shm.hdr(), t);
            if (n < tb.len) break;
        }
    }

    fn handle(s: *Server, tag: u8, data: []const u8) !void {
        const fd = 3;
        if (tag < 1 or tag > @intFromEnum(sandbox.Op.get_param)) return sandbox.sendMsg(fd, 1, "bad op");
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
                if (background) plugins.editor.backgroundOnly(); // again: the plug-in may have made NSApp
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
                if (background) return sandbox.sendMsg(fd, 1, "editor disabled (background child)");
                plugins.editor.ensureApp(true);
                inst.openEditor() catch |e| return sandbox.sendMsg(fd, 1, @errorName(e));
                try sandbox.sendMsg(fd, 0, "");
            },
            .close_editor => {
                if (s.inst) |inst| inst.closeEditor();
                try sandbox.sendMsg(fd, 0, "");
            },
            .value_to_text => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                if (data.len < 12) return sandbox.sendMsg(fd, 1, "bad args");
                var buf: [256]u8 = undefined;
                const id = std.mem.readInt(u32, data[0..4], .little);
                const v: f64 = @bitCast(std.mem.readInt(u64, data[4..12], .little));
                const t = inst.valueToText(id, v, &buf) orelse return sandbox.sendMsg(fd, 1, "no text");
                try sandbox.sendMsg(fd, 0, t);
            },
            .text_to_value => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                if (data.len < 4) return sandbox.sendMsg(fd, 1, "bad args");
                const v = inst.textToValue(std.mem.readInt(u32, data[0..4], .little), data[4..]) orelse return sandbox.sendMsg(fd, 1, "not a value");
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, @bitCast(v), .little);
                try sandbox.sendMsg(fd, 0, &b);
            },
            .set_editor_size => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                if (data.len < 8) return sandbox.sendMsg(fd, 1, "bad args");
                const sz = inst.setEditorSize(std.mem.readInt(u32, data[0..4], .little), std.mem.readInt(u32, data[4..8], .little));
                var b: [8]u8 = undefined;
                std.mem.writeInt(u32, b[0..4], sz[0], .little);
                std.mem.writeInt(u32, b[4..8], sz[1], .little);
                try sandbox.sendMsg(fd, 0, &b);
            },
            .set_param_now => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                if (data.len < 12) return sandbox.sendMsg(fd, 1, "bad args");
                const id = std.mem.readInt(u32, data[0..4], .little);
                const v: f64 = @bitCast(std.mem.readInt(u64, data[4..12], .little));
                if (!inst.setParamNow(id, v)) return sandbox.sendMsg(fd, 1, "no such parameter");
                try sandbox.sendMsg(fd, 0, "");
            },
            .get_param => {
                const inst = s.inst orelse return sandbox.sendMsg(fd, 1, "not loaded");
                if (data.len < 4) return sandbox.sendMsg(fd, 1, "bad args");
                const v = inst.getParamNow(std.mem.readInt(u32, data[0..4], .little)) orelse return sandbox.sendMsg(fd, 1, "no such parameter");
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, @bitCast(v), .little);
                try sandbox.sendMsg(fd, 0, &b);
            },
            .quit => return error.Quit,
        }
    }
};

/// TDAW_PLUGHOST_BACKGROUND=1 (plugharvest / plugspec): the child may never come to the front
/// or open an editor, so a plug-in's dialog cannot take focus from the user.
var background = false;

fn serve(shm_name: []const u8, sem_name: []const u8, size: usize) void {
    const gpa = std.heap.c_allocator;
    if (sys.getenv("TDAW_PLUGHOST_BACKGROUND")) |e| background = e[0] == '1';
    if (background) plugins.editor.backgroundOnly();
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
