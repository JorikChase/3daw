//! D49 media summaries for the window, per MediaId, built with `io.summary.build` on worker
//! threads (a 2-minute stereo file takes far more than the 5 ms a frame can spare) and served to
//! the UI through `ui.SummaryProvider`. The provider answers null until a summary is ready; the
//! window asks again next frame.
//!
//! Threading: `sync`, `provider` callbacks, `reset` and `deinit` run on the UI thread. A worker
//! touches only its own Entry and publishes it with `ready` (release/acquire).
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const dsp = @import("dsp");
const ui = @import("ui");

const summary = io_mod.summary;

const Entry = struct {
    ready: std.atomic.Value(bool) = .init(false),
    failed: bool = false,
    sum: summary.Summary = undefined,
    /// Clip view: detected transients (source frames; `dsp.stretch.detectOnsets`), or empty.
    onsets: []f64 = &.{},
    thread: ?std.Thread = null,
};

pub const Summaries = struct {
    gpa: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(core.MediaId, *Entry) = .empty,
    threads_per_build: u32 = 4,

    pub fn init(gpa: std.mem.Allocator) Summaries {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Summaries) void {
        s.reset();
        s.map.deinit(s.gpa);
    }

    /// Forget every summary (project replaced: MediaIds are reused by the next project).
    /// Waits for running builds.
    pub fn reset(s: *Summaries) void {
        var it = s.map.valueIterator();
        while (it.next()) |pe| {
            const e = pe.*;
            if (e.thread) |t| t.join();
            if (!e.failed) e.sum.deinit(s.gpa);
            s.gpa.free(e.onsets);
            s.gpa.destroy(e);
        }
        s.map.clearRetainingCapacity();
    }

    /// D120: drop one media's summary (its file was relinked or replaced); rebuilt by `sync`.
    pub fn forget(s: *Summaries, id: core.MediaId) void {
        const kv = s.map.fetchRemove(id) orelse return;
        const e = kv.value;
        if (e.thread) |t| t.join();
        if (!e.failed) e.sum.deinit(s.gpa);
        s.gpa.free(e.onsets);
        s.gpa.destroy(e);
    }

    /// Start builds for media the project has and the cache does not (import, open, takes).
    /// Buffers in a MediaStore are immutable and outlive the build (stores are freed only after
    /// `reset`/`deinit`).
    pub fn sync(s: *Summaries, p: *const core.Project, store: *const io_mod.MediaStore) void {
        for (p.media.items) |m| {
            if (s.map.get(m.id)) |e| {
                if (e.thread != null and e.ready.load(.acquire)) {
                    e.thread.?.join();
                    e.thread = null;
                }
                continue;
            }
            const buf = store.get(m.id) orelse continue; // not loaded (missing file)
            const e = s.gpa.create(Entry) catch return;
            e.* = .{};
            s.map.put(s.gpa, m.id, e) catch {
                s.gpa.destroy(e);
                return;
            };
            e.thread = std.Thread.spawn(.{}, work, .{ s.gpa, e, buf, s.threads_per_build }) catch blk: {
                work(s.gpa, e, buf, 1);
                break :blk null;
            };
        }
    }

    fn work(gpa: std.mem.Allocator, e: *Entry, buf: *const io_mod.Buffer, threads: u32) void {
        if (summary.build(gpa, buf.channels, buf.sample_rate, .{ .threads = threads })) |sum| {
            e.sum = sum;
            const l = buf.channels[0];
            const r = buf.channels[if (buf.channels.len > 1) 1 else 0];
            e.onsets = dsp.stretch.detectOnsets(gpa, l, r, buf.sample_rate) catch &.{};
        } else |err| {
            std.log.err("summary build failed for media {d}: {t}", .{ buf.id, err });
            e.failed = true;
        }
        e.ready.store(true, .release);
    }

    /// True when every media of `p` that is loaded has a finished summary (tests, screenshots).
    pub fn allReady(s: *Summaries, p: *const core.Project) bool {
        for (p.media.items) |m| {
            const e = s.map.get(m.id) orelse return false;
            if (!e.ready.load(.acquire)) return false;
        }
        return true;
    }

    fn ready(s: *Summaries, id: core.MediaId) ?*const summary.Summary {
        const e = s.map.get(id) orelse return null;
        if (!e.ready.load(.acquire) or e.failed) return null;
        return &e.sum;
    }

    pub fn onsetProvider(s: *Summaries) ui.types.OnsetProvider {
        return .{ .ctx = s, .get = onsetsOf };
    }

    fn onsetsOf(ctx: ?*anyopaque, id: core.MediaId) ?[]const f64 {
        const s: *Summaries = @ptrCast(@alignCast(ctx.?));
        const e = s.map.get(id) orelse return null;
        if (!e.ready.load(.acquire) or e.failed) return null;
        return e.onsets;
    }

    pub fn provider(s: *Summaries) ui.SummaryProvider {
        return .{ .ctx = s, .info = info, .level = level };
    }

    fn info(ctx: ?*anyopaque, id: core.MediaId) ?ui.SummaryInfo {
        const s: *Summaries = @ptrCast(@alignCast(ctx.?));
        const sum = s.ready(id) orelse return null;
        return .{ .sample_rate = sum.sample_rate, .hop = sum.hop, .levels = @intCast(sum.levels.len) };
    }

    fn level(ctx: ?*anyopaque, id: core.MediaId, k: u32) ?ui.SummaryLevel {
        const s: *Summaries = @ptrCast(@alignCast(ctx.?));
        const sum = s.ready(id) orelse return null;
        if (k >= sum.levels.len) return null;
        const l = sum.levels[k];
        return .{ .words = l.words, .spectrum = l.spectrum };
    }
};
