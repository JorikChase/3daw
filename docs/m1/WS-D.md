# WS-D — UI (src/ui) + summaries (src/io/summary.zig)

Status 2026-12-05: library + headless tests + 200-track bench working on macOS (Dawn, D40).
Not yet driven by `src/app` (integrator step 3).

## Build

| Command | What |
|---|---|
| `zig build test-ui` | 13 headless tests (root `src/ui/headless.zig`; no GPU/SDK needed) |
| `zig test src/io/summary.zig` | 4 summary tests (std only; also run by `test-io` once `io/root.zig` exports it) |
| `src/ui/fetch-deps.sh` | Dawn `v20261204.172925` + Inter 4.1 → `src/ui/deps/` (git-ignored, needs `gh`) |
| `zig build bench-ui -- --seconds 10 --hz 120 --mode rainbow\|clip\|3band\|spectrogram\|mixed [--selftest] [--screenshot f.png] [--tree f.json] [--out f.json]` | 200 tracks / 8.5k clips at display rate |

Without `src/ui/deps/`, the `ui` module still compiles; `Window.create` returns `error.GpuUnavailable`.
stb_truetype is vendored in `src/ui/vendor/` (MIT/public domain).

## API (`@import("ui")`)

```zig
var win = try ui.Window.create(gpa, "design/tokens.json", .{
    .summaries = .{ .ctx = store, .info = infoFn, .level = levelFn },   // per MediaId, from io.summary
    .response  = .{ .ctx = null, .call = curveFn },                     // wraps dsp.eq.curveDb
    // .float_panel = true for CI/bench, .assets_dir = "src/ui/deps", .transparent, .width/.height
});
defer win.deinit();
while (!win.shouldClose()) {
    win.waitFrame();                          // CVDisplayLink-paced (waitFrameHz(60) for 60 Hz)
    for (win.frame(&project, status)) |r| switch (r) {
        .edit      => |e| _ = try history.do(gpa, &project, e.cmd, e.coalesce),
        .transport => |t| engine.transport(t),        // play/stop/toggle_play/record/toggle_loop/locate/set_loop
        .undo, .redo => …,
        .import    => |i| …,                          // i.paths (valid until next frame), i.track (null = new track), i.at
    };
}
win.inject(ev)                      // ui.Event, same queue as OS input (pointer/scroll/key/file_drop)
win.tree(writer) / win.treeFiltered(writer, .{ .visible_only = true, .root = "arrangement.track.7" })
win.screenshot(gpa, null|rect_pt)   // PNG bytes of the last presented frame (offscreen re-render)
```

* **Deviation from the brief:** `frame` returns `[]const ui.Request`, not `[]const core.Command`, because
  transport, undo/redo and import are not `core.Command`s and drags need a coalesce key.
  Every model edit is `Request.edit{ cmd: core.Command, coalesce: u64 }`.
* `ui.Status`: `playhead`, `playing`, `recording`, `loop_on/start/end`, `meters: []const Meter` (track
  order, linear peak L/R), `master`, `cpu` (0..1). The loop is not in `core.Project`, so the loop brace
  reads `Status` and edits it with `Transport.set_loop`.
* `ui.SummaryProvider` returns `SummaryInfo{sample_rate, hop, levels}` and `SummaryLevel{words, spectrum}`.
  These are exactly `io.summary.Summary.levels[k].{words,spectrum}`. ui does **not** import io, which
  keeps summary.zig in one module.
* Selection, scroll and zoom are UI-only state (not in the project).

## Screens (fixed M1 workspace)
Transport bar (play/stop/record/loop, BBS position, tempo drag, view-mode label, CPU, master meter) ·
ruler (bar numbers, click to locate, loop brace drag body/edges, playhead marker) · track headers
(name, colour, M/S/R, gain fader −60..+6 dB, pan, stereo meter, track view-mode chip) · lanes (grid,
loop tint, clips with D49 modes, override badges, selection, move/trim drags with snapping (Cmd = free),
playhead, "+ Track") · device panel (selected track's EQ: bypass, ±18 dB response curve from
`response`, 8 band handles: drag = freq/gain, scroll = Q, double-click on the curve = new band,
band list with on/off chips; "+ EQ" when the track has none).

Keys: Space play/stop · Enter/Home locate 0 · V / Shift+V / Alt+V view modes · Cmd+Z / Cmd+Shift+Z ·
Cmd+T add track · Delete removes the selected clip (Cmd+Delete the selected track) · Cmd+L loop · Esc.

Multiple events in one frame (MCP bursts) toggle and cycle from the pending edits of that frame,
not from the stale model.

## Tree (R8 `3daw.ui-tree/1`, flat with parent ids)
Ids: `transport.{play,stop,record,loop,position,tempo,meter}`, `arrangement`, `arrangement.ruler`,
`arrangement.loop`, `arrangement.playhead`, `arrangement.track.{trackId}` (`.header`, `.header.{mute,solo,arm,gain,pan,meter}`),
`arrangement.track.{trackId}.clip.{clipId}`, `arrangement.add_track`, `device_panel`, `device_panel.add_eq`,
`device_panel.device.{devId}` (`.bypass`, `.curve`, `.band.{n}`, `.band.{n}.toggle`).
Each node has role, name, bounds (window pt), states (visible, selected, checked, muted/soloed/armed,
view_mode/view_override), value (sliders, clips, bands) and actions. Off-screen tracks and clips are
included. 200 tracks: 10,159 nodes, 3.5 MB, 10 ms. Use `visible_only` or `root` for MCP.

## Tests (headless, 13)
layout regions · hit-testing every clip/button/trim edge · header toggles + transport buttons/keys +
ruler locate · clip move (snap, cross-track, one coalesce key per drag) · trim left/right with offset
and media limits · V/Shift+V/Alt+V · gain/pan drags + reset + delete · device panel (add EQ, enable,
drag, Q scroll, response callback) · file drop → import · tree (valid JSON, unique ids, states,
filters) · 200-track headless frame cost. Every emitted edit is applied to a real `core.Project`
(rejections fail the test). Summary: 1 kHz/80 Hz/8 kHz sines (peak/RMS/centroid/bands/bin), silence,
pyramid, stereo mixdown, threaded = serial.

## Bench (M3 Pro, 2880×1800, 10 s auto-scroll, visible window, ReleaseFast)

| mode | fps | missed | interval p99 | CPU p50 / p99 | GPU (offscreen) |
|---|---|---|---|---|---|
| clip | 119.9 | 1/1290 | 8.82 ms | 0.34 / 0.63 ms | 0.87 ms |
| rainbow | 120.0 | 0/1291 | 9.31 | 0.35 / 0.66 | 0.87 |
| 3-band | 120.0 | 0/1290 | 9.29 | 0.35 / 0.67 | 0.88 |
| spectrogram | 120.0 | 0/1291 | 9.31 | 0.35 / 0.71 | 0.86 |
| mixed overrides | 120.0 | 0/1288 | 8.82 | 0.35 / 0.60 | 0.87 |
| rainbow @ 60 Hz | 60.0 | 0/631 | 17.60 | 0.37 / 0.80 | 0.89 |

About 3,250 instances per frame. Summaries for 36 × 16 s media: 370 ms on 11 threads, 15.6 MB.
`--selftest` drives inject (click Play, V, Cmd+T, file drop) through the real window: 4/4.

## Gaps / asks
- **Integrator:** wire `Window` in `src/app`; map `Request.transport` onto `engine.transport`; give the
  UI `dsp.eq.curveDb` via `ResponseFn`; export `summary` from `io/root.zig` (WS-A).
- No text input yet (rename track or clip, type a tempo): MCP or commands only. No context menus, no
  EQ band kind picker in the UI (MCP `set_eq_band` covers it), no clip gain handle, no track reorder
  drag, no per-track heights.
- CADisplayLink still does not fire for us (R4 open item). Pacing uses CVDisplayLink (deprecated in macOS 15).
- Real keystrokes, mouse and drag-and-drop from Finder were not tested by hand (the agent cannot
  type into the window). The headless tests and the injected-event self-test cover the same paths.
- Text is ASCII only (stb_truetype); names with non-ASCII characters show gaps.
- Meter colours are stepped, not a smooth gradient. No peak hold yet (tokens `meter.peakHoldMs`).
