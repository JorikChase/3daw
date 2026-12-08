//! EQ v2 (D61) on the app side: the UI's `EqProvider` (band curves, analyzer frames, meters)
//! and the MCP `eq_*` hand tools. Runs on the UI/control thread; reads the engine's `EqBox`es
//! (pooled per device id) and the lock-free analyzer rings they own. FFTs run here, never on
//! the audio thread.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const engine = @import("engine");
const ui = @import("ui");

const P = core.project;
const A = dsp.analyzer;
const T = ui.types;
const nb = P.eq_bands;

/// Per-device analyzer state (spectra with ballistics and peak hold, last update time).
const Ana = struct {
    pre: A.Spectrum = .{},
    post: A.Spectrum = .{},
    other: A.Spectrum = .{},
    last_ns: i128 = 0,
    used: u64 = 0,
};

pub const EqCtl = struct {
    gpa: std.mem.Allocator,
    eng: *engine.Engine,
    scratch: ?*A.Scratch = null,
    ana: std.AutoHashMapUnmanaged(core.Id, *Ana) = .empty,
    io: std.Io,

    pub fn deinit(c: *EqCtl) void {
        if (c.scratch) |s| {
            s.deinit(c.gpa);
            c.gpa.destroy(s);
        }
        var it = c.ana.valueIterator();
        while (it.next()) |a| c.gpa.destroy(a.*);
        c.ana.deinit(c.gpa);
    }

    pub fn provider(c: *EqCtl) T.EqProvider {
        return .{ .ctx = c, .curve = curve, .frame = frameCb };
    }

    fn scratchOf(c: *EqCtl) ?*A.Scratch {
        if (c.scratch) |s| return s;
        const s = c.gpa.create(A.Scratch) catch return null;
        s.* = .{};
        s.init(c.gpa) catch {
            c.gpa.destroy(s);
            return null;
        };
        c.scratch = s;
        return s;
    }

    fn anaOf(c: *EqCtl, dev: core.Id) ?*Ana {
        if (c.ana.get(dev)) |a| return a;
        const a = c.gpa.create(Ana) catch return null;
        a.* = .{};
        c.ana.put(c.gpa, dev, a) catch {
            c.gpa.destroy(a);
            return null;
        };
        return a;
    }

    fn curve(_: ?*anyopaque, bands: *const [nb]P.EqBand, scale: f32, fs: f64, freqs: []const f64, total: []f64, per: []f64) void {
        dsp.eq.curveDb(bands, scale, fs, freqs, total);
        const n = freqs.len;
        for (bands, 0..) |b, i| {
            const out = per[i * n ..][0..n];
            if (!b.on) {
                @memset(out, 0);
                continue;
            }
            dsp.eq.bandCurveDb(b, scale, fs, freqs, out);
        }
    }

    fn speedOf(s: P.EqAnaSpeed) A.Speed {
        return @enumFromInt(@intFromEnum(s));
    }

    /// Analyse the box's rings into `out` (also used by MCP `eq_analyzer`).
    pub fn frame(c: *EqCtl, dev: core.Id, cfg: *const P.EqConfig, cols: u16, freeze: bool, out: *T.EqFrame) bool {
        const box = c.eng.slots.eqs.find(dev) orelse return false;
        const sc = c.scratchOf() orelse return false;
        const a = c.anaOf(dev) orelse return false;
        const now: i128 = std.Io.Timestamp.now(c.io, .awake).nanoseconds;
        const dt: f32 = if (a.last_ns == 0) 0 else @floatCast(@as(f64, @floatFromInt(now - a.last_ns)) * 1e-9);
        a.last_ns = now;
        const n: usize = @min(cols, A.max_cols);
        const set: A.Settings = .{ .speed = speedOf(cfg.ana_speed), .tilt = cfg.ana_tilt, .freeze = freeze };
        const fs = box.fs;
        const keep: u64 = @intFromFloat(fs); // keep the writer going for a second
        for ([_]*A.Spectrum{ &a.pre, &a.post, &a.other }) |s| if (s.cols != n) {
            s.* = .{ .cols = n };
        };
        out.cols = @intCast(n);
        if (cfg.ana_pre) {
            box.pre.keepAlive(keep);
            _ = a.pre.update(sc, box.pre, fs, dt, set);
        }
        if (cfg.ana_post) {
            box.post.keepAlive(keep);
            _ = a.post.update(sc, box.post, fs, dt, set);
        }
        out.has_pre = cfg.ana_pre and a.pre.valid;
        out.has_post = cfg.ana_post and a.post.valid;
        if (out.has_pre) @memcpy(out.pre[0..n], a.pre.db[0..n]);
        if (out.has_post) {
            @memcpy(out.post[0..n], a.post.db[0..n]);
            @memcpy(out.peak[0..n], a.post.peak[0..n]);
        }
        out.has_other = false;
        if (cfg.collide != P.none) {
            box.other.keepAlive(keep);
            _ = a.other.update(sc, box.other, fs, dt, set);
            if (a.other.valid) {
                out.has_other = true;
                @memcpy(out.other[0..n], a.other.db[0..n]);
                A.collisions(if (out.has_post) a.post.db[0..n] else a.pre.db[0..n], a.other.db[0..n], out.collide[0..n]);
            }
        }
        for (&out.dyn_db, 0..) |*d, i| d.* = box.dynDb(i);
        out.out_peak = box.peakTake();
        return true;
    }

    fn frameCb(ctx: ?*anyopaque, dev: core.Id, cfg: *const P.EqConfig, cols: u16, freeze: bool, out: *T.EqFrame) bool {
        const c: *EqCtl = @ptrCast(@alignCast(ctx.?));
        return c.frame(dev, cfg, cols, freeze, out);
    }

    /// Band solo (listen): band index or null. Not an edit (Pro-Q's solo is momentary).
    pub fn solo(c: *EqCtl, dev: core.Id, band: ?u8) bool {
        const box = c.eng.slots.eqs.find(dev) orelse return false;
        box.solo.store(if (band) |b| @as(u32, b) + 1 else 0, .monotonic);
        return true;
    }

    /// Peak hold reset.
    pub fn clearPeaks(c: *EqCtl, dev: core.Id) void {
        if (c.ana.get(dev)) |a| a.post.clearPeaks();
    }
};
