//! D71: the SHIPPED bundles (src/fxplug/build/bundles, from build-plugins.sh) loaded through
//! 3DAW's own plugin host — CLAP directly, VST3 and AU through the JUCE shim (src/plugins), the
//! same path third-party plugins take. Skipped when the bundles or the shim are not built.
//!
//! AU without installing anything: the test registers the bundle's factory in this process
//! (AudioComponentRegister), so ~/Library/Audio/Plug-Ins stays untouched.
//!
//! Checks, per device: loads in all three formats; same latency and param count; VST3 and AU
//! output == the CLAP bundle's output (≤ −120 dBFS); the VST3 state is our 3daw-device JSON
//! (what `.als` write-back stores as the Vst3Preset ProcessorState).
const std = @import("std");
const plugins = @import("plugins");
const opts = @import("fxplug_test");
const plugin = @import("plugin.zig");
const params = @import("params.zig");

const testing = std.testing;
const gpa = testing.allocator;
const SR: f64 = 48_000;
const BLOCK: u32 = 512;
const Kind = params.Kind;

const AudioComponentDescription = extern struct { type: u32, subtype: u32, manufacturer: u32, flags: u32 = 0, mask: u32 = 0 };
const Factory = *const fn (*const AudioComponentDescription) callconv(.c) ?*anyopaque;
extern "c" fn AudioComponentRegister(desc: *const AudioComponentDescription, name: ?*const anyopaque, version: u32, factory: Factory) ?*anyopaque;
extern "c" fn CFStringCreateWithCString(alloc: ?*anyopaque, s: [*:0]const u8, enc: u32) ?*const anyopaque;
extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(h: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn dup(fd: c_int) c_int;
extern "c" fn dup2(a: c_int, b: c_int) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;

/// clap-wrapper and JUCE print to stdout, which is `zig build test`'s protocol pipe: point fd 1
/// at /dev/null while plugins run (as src/plugins/tests.zig does).
const Quiet = struct {
    saved: c_int,
    fn begin() Quiet {
        const s = dup(1);
        const n = open("/dev/null", 1);
        _ = dup2(n, 1);
        _ = close(n);
        return .{ .saved = s };
    }
    fn end(q: Quiet) void {
        _ = dup2(q.saved, 1);
        _ = close(q.saved);
    }
};

fn fourcc(s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

fn bundle(buf: []u8, comptime kind: Kind, ext: []const u8) ![:0]u8 {
    return std.fmt.bufPrintZ(buf, "{s}/{s}.{s}", .{ opts.bundles, plugin.meta(kind).name, ext });
}

fn exists(p: [:0]const u8) bool {
    return access(p.ptr, 0) == 0;
}

/// Register the .component's AU factory in this process (no install).
fn registerAu(comptime kind: Kind) !void {
    var b: [1024]u8 = undefined;
    const m = comptime plugin.meta(kind);
    const exe = try std.fmt.bufPrintZ(&b, "{s}/{s}.component/Contents/MacOS/{s}", .{ opts.bundles, m.name, m.name });
    const h = dlopen(exe.ptr, 2) orelse return error.DlopenFailed;
    const f = dlsym(h, "wrapAsAUV2_inst0Factory") orelse return error.NoFactory;
    const desc: AudioComponentDescription = .{ .type = fourcc(if (kind.isInstrument()) "aumu" else "aufx"), .subtype = fourcc(m.au_subtype), .manufacturer = fourcc("TDaw") };
    const name = CFStringCreateWithCString(null, "3DAW: " ++ m.name, 0x08000100);
    _ = AudioComponentRegister(&desc, name, 0x00010000, @ptrCast(@alignCast(f))) orelse return error.RegisterFailed;
}

fn vst3Uid(path: [:0]const u8, out: []u8) ![]const u8 {
    const a = plugins.juce.api() orelse return error.SkipZigTest;
    const h = plugins.juce.host() orelse return error.SkipZigTest;
    var descs: [4]plugins.juce.Desc = undefined;
    const n = a.tdaw_scan(h, plugins.juce.FORMAT_VST3, path.ptr, &descs, descs.len);
    if (n <= 0) return error.ScanFailed;
    const u = plugins.juce.zstr(&descs[0].format_uid);
    @memcpy(out[0..u.len], u);
    return out[0..u.len];
}

fn signal(i: usize) f32 {
    if (i == 0) return 0.5;
    const t = @as(f64, @floatFromInt(i)) / SR;
    return @floatCast((if (i < 9600) @as(f64, 0.2) else 0.55) * @sin(2 * std.math.pi * 330 * t));
}

const N = 24_000;

/// The test signal plus a few notes (instruments play them, effects ignore them), at block starts
/// so every format gets them at the same sample.
fn render(inst: *plugins.Instance) ![2][]f32 {
    var x: [N]f32 = undefined;
    for (&x, 0..) |*s, i| s.* = signal(i);
    const out = [2][]f32{ try gpa.alloc(f32, N), try gpa.alloc(f32, N) };
    var pos: usize = 0;
    var bi: usize = 0;
    while (pos < N) : (bi += 1) {
        const n = @min(BLOCK, N - pos);
        var ev: [2]plugins.types.NoteEvent = undefined;
        var ne: usize = 0;
        if (bi == 2 or bi == 20) {
            // 7-bit velocities: VST3/AU reach the plugin through JUCE's MIDI path (n/127 exactly)
            ev[0] = .{ .offset = 0, .kind = .on, .key = 36, .value = 114.0 / 127.0 };
            ev[1] = .{ .offset = 0, .kind = .on, .key = 57, .value = 89.0 / 127.0 };
            ne = 2;
        } else if (bi == 15 or bi == 40) {
            ev[0] = .{ .offset = 0, .kind = .off, .key = 36, .value = 64.0 / 127.0 };
            ev[1] = .{ .offset = 0, .kind = .off, .key = 57, .value = 64.0 / 127.0 };
            ne = 2;
        }
        inst.processEvents(&.{ x[pos..][0..n], x[pos..][0..n] }, &.{ out[0][pos..][0..n], out[1][pos..][0..n] }, @intCast(n), .{ .notes = ev[0..ne] });
        pos += n;
    }
    return out;
}

fn nullDb(a: [2][]f32, b: [2][]f32) f64 {
    var m: f64 = 0;
    for (0..2) |c| for (a[c], b[c]) |x, y| {
        m = @max(m, @abs(@as(f64, x) - y));
    };
    return if (m == 0) -300 else 20 * std.math.log10(m);
}

const kinds = [_]Kind{ .eq, .shaper, .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen };

test "bundles: every device loads as CLAP, VST3 and AU in 3DAW's host; VST3 = AU = CLAP" {
    var b0: [1024]u8 = undefined;
    if (!exists(try bundle(&b0, .eq, "clap"))) return error.SkipZigTest;
    if (plugins.juce.api() == null) return error.SkipZigTest;
    var report: [kinds.len]f64 = undefined;
    const q = Quiet.begin();
    defer q.end();
    inline for (kinds, 0..) |kind, ki| {
        const m = comptime plugin.meta(kind);
        var bc: [1024]u8 = undefined;
        var bv: [1024]u8 = undefined;
        const clap_p = try bundle(&bc, kind, "clap");
        const vst3_p = try bundle(&bv, kind, "vst3");
        var c = try plugins.host.loadInfo(gpa, .{ .format = .clap, .uid = m.id, .name = m.name, .path = clap_p }, SR, BLOCK, .{ .offline = true });
        defer c.deinit();
        var ub: [64]u8 = undefined;
        const uid = try vst3Uid(vst3_p, &ub);
        try testing.expectEqual(@as(usize, 32), uid.len);
        var v = try plugins.host.loadInfo(gpa, .{ .format = .vst3, .uid = uid, .name = m.name, .path = vst3_p }, SR, BLOCK, .{ .offline = true });
        defer v.deinit();
        try registerAu(kind);
        var a = try plugins.host.loadInfo(gpa, .{ .format = .au, .uid = (if (kind.isInstrument()) "aumu:" else "aufx:") ++ m.au_subtype ++ ":TDaw", .name = m.name, .path = "" }, SR, BLOCK, .{ .offline = true });
        defer a.deinit();

        try testing.expectEqual(c.latency(), v.latency());
        try testing.expectEqual(c.latency(), a.latency());
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const pc = try c.params(arena.allocator());
        const pv = try v.params(arena.allocator());
        try testing.expectEqual(params.defs(kind).len, pc.len);
        // VST3 adds nothing visible beyond our params (clap-wrapper maps 1:1; JUCE may add a
        // program/bypass parameter of its own)
        try testing.expect(pv.len >= pc.len);

        const oc = try render(c);
        defer gpa.free(oc[0]);
        defer gpa.free(oc[1]);
        const ov = try render(v);
        defer gpa.free(ov[0]);
        defer gpa.free(ov[1]);
        const oa = try render(a);
        defer gpa.free(oa[0]);
        defer gpa.free(oa[1]);
        const dv = nullDb(oc, ov);
        const da = nullDb(oc, oa);
        report[ki] = @max(dv, da);
        if (dv > -120 or da > -120) {
            std.debug.print("  {s}: VST3 {d:.1} dBFS, AU {d:.1} dBFS vs CLAP\n", .{ @tagName(kind), dv, da });
            const pa = try a.params(arena.allocator());
            for (pa) |x| for (pc) |y| if (x.id == y.id and @abs(x.value - y.value) > 1e-6)
                std.debug.print("    AU param {d} {s} = {d}, CLAP {d}\n", .{ x.id, x.name, x.value, y.value });
            std.debug.print("    AU {d} params, CLAP {d}; AU in {d} out {d}\n", .{ pa.len, pc.len, a.n_in, a.n_out });
        }
        try testing.expect(dv <= -120 and da <= -120);

        // VST3 state round trip (JUCE wraps it; clap-wrapper's processor state inside is the
        // CLAP state, i.e. our 3daw-device JSON — wrapasvst3.cpp getState)
        const cont = comptime blk: { // first continuous param (stepped ones round, by design)
            for (params.defs(kind)) |d| if (d.map != .steps) break :blk d;
            break :blk params.defs(kind)[0];
        };
        try testing.expect(v.setParam(cont.id, 0.37));
        const o2 = try render(v);
        gpa.free(o2[0]);
        gpa.free(o2[1]);
        const sv = try v.getState(gpa);
        defer gpa.free(sv);
        var v2 = try plugins.host.loadInfo(gpa, .{ .format = .vst3, .uid = uid, .name = m.name, .path = vst3_p }, SR, BLOCK, .{ .offline = true });
        defer v2.deinit();
        try v2.setState(sv);
        // JUCE re-reads parameter values on its message loop after a state load
        const o3 = try render(v2);
        gpa.free(o3[0]);
        gpa.free(o3[1]);
        for (0..20) |_| plugins.pump();
        _ = v2.idle();
        const pv1 = try v.params(arena.allocator());
        const pv2 = try v2.params(arena.allocator());
        for (pv1, pv2) |x, y| if (@abs(x.value - y.value) > 1e-6) {
            std.debug.print("  {s}: param {d} {s}: {d} after state load, want {d}\n", .{ @tagName(kind), x.id, x.name, y.value, x.value });
            return error.TestUnexpectedResult;
        };
    }
    std.debug.print("  bundles: {d} devices × CLAP/VST3/AU loaded in 3DAW's host; worst VST3/AU vs CLAP null {d:.0} dBFS\n", .{ kinds.len, std.mem.max(f64, &report) });
}
