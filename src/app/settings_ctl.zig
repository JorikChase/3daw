//! Settings (R25, docs/research/R25-live-preferences.md), desktop side: Settings > Audio (devices,
//! rate, buffer, channels, driver error compensation, test tone, CPU simulator), Settings ▸
//! Record and Settings > MIDI, saved to `<prefs>/settings.zon`; the microphone permission check
//! and the one-line input problem the Audio panel and the status bar show.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const engine = @import("engine");
const ui = @import("ui");
const App = @import("app.zig").App;
const mcp = @import("mcp");
const appcore = @import("appcore");

const T = ui.types;
const IoSetup = engine.io_setup;
const is_mac = builtin.os.tag == .macos;

/// What settings.zon holds. Missing fields keep their defaults; unknown ones are ignored.
pub const File = struct {
    audio: IoSetup.File = .{},
    count_in: u8 = 0,
    rec_quant: u8 = 0,
    warp_mode: core.project.WarpMode = .beats,
    exclusive_arm: bool = true,
    exclusive_solo: bool = true,
    /// MIDI input ports switched off (by name).
    midi_off: []const []const u8 = &.{},
    /// D112 Settings ▸ Updates ▸ Check automatically
    update_auto: bool = true,
    /// D199 Settings ▸ Updates ▸ Live updates (3die.fr fast tester channel)
    update_live: bool = true,
    /// D139 Settings ▸ Link: Link on, Start Stop Sync.
    link: bool = false,
    link_start_stop: bool = false,
};

const max_midi_off = 16;

pub const Settings = struct {
    path: ?[]u8 = null,
    setup: IoSetup.Setup = .{},
    /// Chosen rate (0 = the output device's own); applies at the next start.
    sample_rate: f64 = 0,
    midi_off: [max_midi_off][64]u8 = undefined,
    midi_off_len: [max_midi_off]u8 = @splat(0),
    n_midi_off: usize = 0,
    // status buffers (main thread)
    devices: [IoSetup.max_devices]IoSetup.DeviceInfo = undefined,
    n_devices: usize = 0,
    ui_devices: [IoSetup.max_devices]T.AudioDevice = undefined,
    list_frame: u32 = 0,
    in_name: [128]u8 = undefined,
    out_name: [128]u8 = undefined,
    ui_ports: [32]T.MidiPort = undefined,
    port_names: [32][64]u8 = undefined,
    mic: T.MicAccess = .unknown,
    /// Status frames in a row with an open input that is exactly zero (permission blocks
    /// macOS input as digital silence, not as an error).
    zero_frames: u32 = 0,
    problem_buf: [240]u8 = undefined,
    problem_len: usize = 0,
    logged_problem: [240]u8 = undefined,
    logged_len: usize = 0,
    peak_db: [T.max_audio_inputs]f32 = undefined,
    update_auto: bool = true,
    update_live: bool = true,
    link_on: bool = false,
    link_start_stop: bool = false,
};

// ------------------------------------------------------------------ file

/// Reads `<dir>/settings.zon` (missing or broken = defaults). Called before the engine exists.
fn fakeEnv() bool {
    const v = std.c.getenv("TDAW_FAKE_INPUT") orelse return false;
    return std.mem.span(v).len > 0 and v[0] == '1';
}

pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: ?[]const u8) Settings {
    var s: Settings = .{};
    s.setup.fake_input = fakeEnv();
    if (std.c.getenv("TDAW_HQ_BANDS")) |v| { // usertest A/B only: R26's two-band Complex Pro HQ
        engine.graph.hq_bands = std.fmt.parseInt(u8, std.mem.span(v), 10) catch 4;
    }
    if (std.c.getenv("TDAW_BEATS_LEGACY")) |v| engine.graph.beats_legacy = v[0] == '1'; // usertest A/B only: the pre-fix Beats
    const d = dir orelse return s;
    s.path = std.fmt.allocPrint(gpa, "{s}/settings.zon", .{d}) catch return s;
    const src = std.Io.Dir.cwd().readFileAllocOptions(io, s.path.?, gpa, .limited(1 << 20), .of(u8), 0) catch return s;
    defer gpa.free(src);
    const f = std.zon.parse.fromSliceAlloc(File, gpa, src, null, .{ .ignore_unknown_fields = true }) catch {
        std.log.warn("settings: {s} did not parse; using defaults", .{s.path.?});
        return s;
    };
    defer std.zon.parse.free(gpa, f);
    s.setup = IoSetup.fromFile(f.audio);
    s.setup.fake_input = fakeEnv();
    if (std.c.getenv("TDAW_HQ_BANDS")) |v| { // usertest A/B only: R26's two-band Complex Pro HQ
        engine.graph.hq_bands = std.fmt.parseInt(u8, std.mem.span(v), 10) catch 4;
    }
    if (std.c.getenv("TDAW_BEATS_LEGACY")) |v| engine.graph.beats_legacy = v[0] == '1'; // usertest A/B only: the pre-fix Beats
    s.sample_rate = f.audio.sample_rate;
    for (f.midi_off) |n| addMidiOff(&s, n);
    s.update_auto = f.update_auto;
    s.update_live = f.update_live;
    s.link_on = f.link;
    s.link_start_stop = f.link_start_stop;
    return s;
}

/// The record prefs settings.zon holds (core keeps them).
pub fn loadRecordPrefs(gpa: std.mem.Allocator, io: std.Io, s: *const Settings) T.RecordPrefs {
    const path = s.path orelse return .{};
    const src = std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(1 << 20), .of(u8), 0) catch return .{};
    defer gpa.free(src);
    const f = std.zon.parse.fromSliceAlloc(File, gpa, src, null, .{ .ignore_unknown_fields = true }) catch return .{};
    defer std.zon.parse.free(gpa, f);
    return .{ .count_in = @min(f.count_in, 8), .rec_quant = @min(f.rec_quant, T.rec_quant_labels.len - 1), .warp_mode = f.warp_mode, .exclusive_arm = f.exclusive_arm, .exclusive_solo = f.exclusive_solo };
}

pub fn save(app: *App) void {
    const s = &app.settings;
    const path = s.path orelse return;
    var names: [max_midi_off][]const u8 = undefined;
    for (0..s.n_midi_off) |i| names[i] = s.midi_off[i][0..s.midi_off_len[i]];
    const rp = app.core.rec_prefs;
    const f: File = .{ .audio = IoSetup.toFile(&s.setup, s.sample_rate), .count_in = rp.count_in, .rec_quant = rp.rec_quant, .warp_mode = rp.warp_mode, .exclusive_arm = rp.exclusive_arm, .exclusive_solo = rp.exclusive_solo, .midi_off = names[0..s.n_midi_off], .update_auto = app.upd.auto, .update_live = app.upd.live, .link = app.lk.on, .link_start_stop = app.lk.start_stop };
    var aw: std.Io.Writer.Allocating = .init(app.gpa);
    defer aw.deinit();
    std.zon.stringify.serialize(f, .{}, &aw.writer) catch return;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |d| cwd.createDirPath(app.io, d) catch {};
    cwd.writeFile(app.io, .{ .sub_path = path, .data = aw.written() }) catch |e| std.log.warn("settings not saved: {t}", .{e});
}

fn addMidiOff(s: *Settings, name: []const u8) void {
    if (isMidiOff(s, name) or s.n_midi_off == max_midi_off) return;
    const n = @min(name.len, 64);
    @memcpy(s.midi_off[s.n_midi_off][0..n], name[0..n]);
    s.midi_off_len[s.n_midi_off] = @intCast(n);
    s.n_midi_off += 1;
}

fn isMidiOff(s: *const Settings, name: []const u8) bool {
    for (0..s.n_midi_off) |i| if (std.mem.eql(u8, s.midi_off[i][0..s.midi_off_len[i]], name[0..@min(name.len, 64)])) return true;
    return false;
}

fn removeMidiOff(s: *Settings, name: []const u8) void {
    var i: usize = 0;
    while (i < s.n_midi_off) {
        if (std.mem.eql(u8, s.midi_off[i][0..s.midi_off_len[i]], name[0..@min(name.len, 64)])) {
            s.n_midi_off -= 1;
            s.midi_off[i] = s.midi_off[s.n_midi_off];
            s.midi_off_len[i] = s.midi_off_len[s.n_midi_off];
        } else i += 1;
    }
}

/// MIDI ports saved as off are switched off as they appear (start-up and hot-plug).
pub fn syncMidiPorts(app: *App) void {
    const m = app.midi_in orelse return;
    var nb: [128]u8 = undefined;
    for (0..m.n) |i| if (isMidiOff(&app.settings, m.sourceName(i, &nb))) m.setEnabled(i, false);
}

// ------------------------------------------------------------------ requests

/// Applies a Settings request (Audio / MIDI here; Record prefs in the core) and saves.
pub fn apply(app: *App, r: T.SettingsReq) !void {
    const s = &app.settings;
    var st = s.setup;
    switch (r) {
        .in_device => |uid| {
            st.in_dev = .from(uid);
            st.input = true;
        },
        .input_off => st.input = false,
        .out_device => |uid| st.out_dev = .from(uid),
        .sample_rate => |hz| {
            s.sample_rate = hz;
            if (hz != app.engine.sample_rate) app.say("Sample rate {d:.1} kHz applies when 3DAW restarts (now {d:.1} kHz)", .{ hz / 1000, app.engine.sample_rate / 1000 });
        },
        .buffer_offer_no => return app.dt.drops.dismiss(),
        .buffer => |n| st.buffer_frames = std.math.clamp(n, 16, 4096),
        .in_channel => |c| if (c.ch < 32) {
            const bit = @as(u32, 1) << @intCast(c.ch);
            st.in_mask = if (c.on) st.in_mask | bit else st.in_mask & ~bit;
        },
        .out_pair => |p| st.out_pair = p,
        .driver_comp_ms => |ms| st.driver_comp_ms = std.math.clamp(ms, -500, 500),
        .test_tone => |on| st.test_tone = on,
        .tone_db => |db| st.tone_db = std.math.clamp(db, -60, 0),
        .tone_hz => |hz| st.tone_hz = std.math.clamp(hz, 20, 20_000),
        .cpu_sim => |p| st.cpu_sim = @min(p, 95),
        .midi_port => |p| if (app.midi_in) |m| if (p.index < m.n) {
            m.setEnabled(p.index, p.on);
            var nb: [128]u8 = undefined;
            const name = m.sourceName(p.index, &nb);
            if (p.on) removeMidiOff(s, name) else addMidiOff(s, name);
        },
        else => {}, // Record prefs: the core
    }
    const restart = !st.in_dev.eql(s.setup.in_dev.slice()) or !st.out_dev.eql(s.setup.out_dev.slice()) or st.input != s.setup.input or st.buffer_frames != s.setup.buffer_frames;
    s.setup = st;
    app.engine.applySetup(st) catch |e| {
        app.say("Audio device did not start ({t}); pick another device in Settings > Audio", .{e});
        app.audio_running = false;
    };
    if (restart) {
        s.zero_frames = 0;
        if (app.engine.device != null) {
            app.audio_running = true;
            logDevices(app);
        }
    }
}

/// One line in the log: what is open (start-up and every device change).
pub fn logDevices(app: *App) void {
    var ib: [128]u8 = undefined;
    var ob: [128]u8 = undefined;
    const in = app.engine.inputName(&ib);
    const st = app.engine.snapshot();
    std.log.info("audio: output {s}, input {s} at {d} Hz, buffer {?d}; latency in {d} / out {d} frames", .{ app.engine.outputName(&ob), if (in.len > 0) in else "none", app.engine.sample_rate, app.engine.deviceBuffer(), st.in_latency, st.out_latency });
    if (app.engine.input_problem.len > 0) std.log.warn("audio: no input: {s}", .{app.engine.input_problem});
    if (app.engine.inputOpen()) std.log.info("audio: microphone access {t} (for {s})", .{ micAccess(), launcher() });
}

// ------------------------------------------------------------------ status

/// Fills the shell's half of Settings > Audio / MIDI into the UI status; may replace the
/// status line with the input problem while recording.
pub fn fillStatus(app: *App, out: *T.Status) void {
    const s = &app.settings;
    if (s.list_frame % 120 == 0) {
        s.n_devices = IoSetup.listDevices(&s.devices).len;
        for (s.devices[0..s.n_devices], 0..) |*d, i| s.ui_devices[i] = .{ .uid = d.uid.slice(), .name = d.name(), .in_ch = d.in_ch, .out_ch = d.out_ch };
        s.mic = micAccess();
    }
    s.list_frame +%= 1;
    const a = &out.audio;
    a.devices = s.ui_devices[0..s.n_devices];
    a.in_uid = s.setup.in_dev.slice();
    a.out_uid = s.setup.out_dev.slice();
    a.input_on = s.setup.input;
    a.in_name = app.engine.inputName(&s.in_name);
    a.out_name = app.engine.outputName(&s.out_name);
    for (a.devices) |d| {
        if (a.in_name.len > 0 and std.mem.eql(u8, d.name, a.in_name)) a.in_channels = d.in_ch;
        if (a.out_name.len > 0 and std.mem.eql(u8, d.name, a.out_name)) a.out_channels = d.out_ch;
    }
    a.pending_rate = if (s.sample_rate > 0 and s.sample_rate != app.engine.sample_rate) s.sample_rate else 0;
    a.buffer = app.engine.deviceBuffer() orelse s.setup.buffer_frames;
    if (!out.recording) { // changing it restarts the device: not in the middle of a take
        a.offer_buffer = app.dt.drops.offer();
        a.offer_count = app.dt.drops.count;
    }
    a.driver_comp_ms = s.setup.driver_comp_ms;
    a.in_mask = s.setup.in_mask;
    a.out_pair = s.setup.out_pair;
    a.test_tone = s.setup.test_tone;
    a.tone_db = s.setup.tone_db;
    a.tone_hz = s.setup.tone_hz;
    a.cpu_sim = s.setup.cpu_sim;
    a.mic = s.mic;
    a.fake_input = s.setup.fake_input;
    a.problem = problem(app, a);
    if (a.problem.len > 0 and !std.mem.eql(u8, a.problem, s.logged_problem[0..s.logged_len])) {
        std.log.warn("audio input: {s}", .{a.problem});
        s.logged_len = @min(a.problem.len, s.logged_problem.len);
        @memcpy(s.logged_problem[0..s.logged_len], a.problem[0..s.logged_len]);
    }
    if (a.problem.len > 0 and out.recording and anyArmedAudio(app)) {
        out.message = a.problem;
        out.severity = .warn;
    }
    // MIDI ports
    if (app.midi_in) |m| {
        const n = @min(m.n, s.ui_ports.len);
        for (0..n) |i| s.ui_ports[i] = .{ .name = m.sourceName(i, &s.port_names[i]), .on = m.enabled(i) };
        out.midi_ports = s.ui_ports[0..n];
    }
}

/// `status_get`'s audio object (MCP; tests and remote checks that input arrives).
pub fn mcpStatus(app: *App, snap: *const engine.Status) mcp.AudioStatus {
    var ts: T.Status = .{ .audio = appcore.Core.audioView(snap), .recording = snap.recording };
    fillStatus(app, &ts);
    const a = &ts.audio;
    const s = &app.settings;
    for (0..a.n_inputs) |k| s.peak_db[k] = @max(-150, @import("dsp").linToDb(a.in_peaks[k]));
    return .{ .output = a.out_name, .input = a.in_name, .sample_rate = a.sample_rate, .buffer = a.buffer, .in_latency_ms = a.in_latency_ms, .out_latency_ms = a.out_latency_ms, .overall_ms = a.overall_ms, .input_peak_db = s.peak_db[0..a.n_inputs], .microphone = @tagName(a.mic), .problem = a.problem, .xruns = snap.xruns, .rec_dropped_frames = snap.rec_dropped_frames };
}

fn anyArmedAudio(app: *const App) bool {
    for (app.project.tracks.items) |t| if (t.arm and t.kind == .audio) return true;
    return false;
}

/// The launching app's name for the privacy instructions (a terminal shares its permission
/// with what it starts).
fn launcher() []const u8 {
    const tp = if (std.c.getenv("TERM_PROGRAM")) |v| std.mem.span(v) else "";
    if (std.mem.eql(u8, tp, "Apple_Terminal")) return "Terminal";
    if (std.mem.eql(u8, tp, "iTerm.app")) return "iTerm";
    if (tp.len > 0) return tp;
    // the .app bundle has its own entry; a bare binary is listed under the app that started it
    const xpc = if (std.c.getenv("XPC_SERVICE_NAME")) |v| std.mem.span(v) else "";
    return if (std.mem.indexOf(u8, xpc, "3daw") != null) "3DAW" else "the app you started 3DAW from";
}

fn problem(app: *App, a: *const T.AudioView) []const u8 {
    const s = &app.settings;
    const set = struct {
        fn f(st: *Settings, comptime fmt: []const u8, args: anytype) []const u8 {
            const t = std.fmt.bufPrint(&st.problem_buf, fmt, args) catch st.problem_buf[0..0];
            st.problem_len = t.len;
            return t;
        }
    }.f;
    if (!a.running) return "";
    if (!a.input_on) return if (anyArmedAudio(app)) "Input is off: Settings > Audio > Input device" else "";
    if (app.engine.input_problem.len > 0) return set(s, "No audio input: {s}. Pick one in Settings > Audio > Input device", .{app.engine.input_problem});
    if (a.mic == .denied) return set(s, "Microphone access is off for {s}: System Settings > Privacy & Security > Microphone, switch it on, then restart 3DAW", .{launcher()});
    // digital silence on every channel for ~3 s: what a blocked input looks like
    var all_zero = a.n_inputs > 0;
    for (a.in_peaks[0..a.n_inputs]) |p| all_zero = all_zero and p == 0;
    s.zero_frames = if (all_zero) s.zero_frames +| 1 else 0;
    if (s.zero_frames > 180) return set(s, "Input is digital silence: allow {s} in System Settings > Privacy & Security > Microphone (then restart 3DAW), or check the input device", .{launcher()});
    return "";
}

// ------------------------------------------------------------------ microphone permission (macOS)

extern "c" fn objc_getClass(name: [*:0]const u8) ?*anyopaque;
extern "c" fn sel_registerName(name: [*:0]const u8) ?*anyopaque;
extern "c" fn objc_msgSend() void;
extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;

/// AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio for this process (macOS
/// attributes a terminal-launched binary to its terminal). AVFoundation is loaded on demand.
pub fn micAccess() T.MicAccess {
    if (comptime !is_mac) return .unknown;
    if (std.c.getenv("TDAW_TEST_MIC")) |v| { // tests: force a state
        const t = std.mem.span(v);
        return std.meta.stringToEnum(T.MicAccess, t) orelse .unknown;
    }
    _ = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", 1) orelse return .unknown;
    const cls = objc_getClass("AVCaptureDevice") orelse return .unknown;
    const ns = objc_getClass("NSString") orelse return .unknown;
    const mk: *const fn (?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque = @ptrCast(&objc_msgSend);
    const soun = mk(ns, sel_registerName("stringWithUTF8String:"), "soun") orelse return .unknown; // AVMediaTypeAudio
    const st: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) isize = @ptrCast(&objc_msgSend);
    return switch (st(cls, sel_registerName("authorizationStatusForMediaType:"), soun)) {
        0 => .not_asked,
        1, 2 => .denied, // restricted, denied
        3 => .granted,
        else => .unknown,
    };
}

test "settings.zon: record prefs and MIDI ports round-trip next to the audio setup" {
    const gpa = std.testing.allocator;
    const f: File = .{ .audio = .{ .in_dev = "X", .buffer_frames = 512 }, .count_in = 2, .rec_quant = 4, .warp_mode = .complex_pro, .exclusive_arm = false, .midi_off = &.{"Keys"} };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.zon.stringify.serialize(f, .{}, &aw.writer);
    const src = try gpa.dupeZ(u8, aw.written());
    defer gpa.free(src);
    const g = try std.zon.parse.fromSliceAlloc(File, gpa, src, null, .{ .ignore_unknown_fields = true });
    defer std.zon.parse.free(gpa, g);
    try std.testing.expectEqualStrings("X", g.audio.in_dev);
    try std.testing.expectEqual(@as(u32, 512), g.audio.buffer_frames);
    try std.testing.expectEqual(@as(u8, 2), g.count_in);
    try std.testing.expectEqual(core.project.WarpMode.complex_pro, g.warp_mode);
    try std.testing.expect(!g.exclusive_arm);
    try std.testing.expectEqualStrings("Keys", g.midi_off[0]);
}
