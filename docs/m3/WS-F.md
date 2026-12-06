# M3 WS-F — engine / app / MCP (automation, modulation, recording, panels)

Status 2026-12-06: all my suites green (engine 24, io 21, mcp 18+2, app-flow 11, app-unit 8). The
whole `zig build test` stops only at `src/collab/tests.zig:114` (WS-M, new commands not in its fuzz yet). Verified in a
scratch copy with the committed WS-P/UI trees (the live tree had WS-P mid-edit). Nothing committed.

## MCP names (codec)
`auto_lane_add/set_on/remove`, `auto_point_add/move/remove`, `auto_set_bend`,
`modulator_add/remove/set_shape/set_on/set_source`, `macro_set`, `route_add/set/remove`
(nouns `modulator`, `route` + overrides). New hand tools: `automation_record{on, mode touch|latch}`,
`panel_get{uid}`, `panel_set{uid, zon, scope user|project}`, `panel_suggest{uid}`; `status_get.auto_record`.

## Project file v3
Per track `auto_lanes`, `auto_points`, `modulators` (shape as used points), `routes`; v1/v2 load with
none; round-trip test byte-stable.

## Engine (`src/engine/automation.zig`, graph `compileTargets`, render)
- value = clamp(automation(x) + Σ route·modulator(x), 0, 1), normalised; `toReal/fromReal` map per
  built-in param (gain: 0 → −150 dB, else −60 + 66·v dB; pan −1..1; EQ freq 10·3000^v, gain ±30, q
  0.1·400^v, on ≥ 0.5; shaper depth/phase as is). UI/MCP must use the same functions.
- Automation: points → samples, segment curve = `dsp.shaper.bendCurve` (bend of the ending point),
  equal ticks = step. Gain/pan: evaluated **per sample** (exact at every point). EQ bands and shaper
  depth/phase: value at each absolute 32-sample grid start; EQ goes through the M2 glide.
- Modulators on the 32-sample grid (each grid point evaluated once, in order → block-size
  independent), linear between grid points: LFO = `evalShape(shape, x/cycle)`; random S&H = SplitMix
  hash of (modulator id, cycle index), one-pole over `smooth_ms` stepped on the grid; macro = knob;
  envelope follower = source track's post-fader RMS of the previous segment (one block latency ⇒
  realtime ≠ offline for this kind only).
- Plugins: targets resolve to the plugin's chain slot; **delivery is stubbed** until WS-P's timed
  event / `PARAM_MOD` API lands (no audio-thread `setParam`: its queue is main-thread-only).
- Tests: gain ramp + step + bent segment vs analytic **−126 dBFS** (step on its exact sample);
  LFO→EQ band gain + S&H→pan + macro→shaper depth, realtime (odd blocks) == offline **bit-exact**.
  Modulation on the CLAP test plugin waits for WS-P.

## Recording (`src/app/autorec.zig`)
Armed + playing: a UI drag (`edit` with a coalesce key) or `App.paramTouch(addr, v, begin|change|end)`
(hook for WS-P's ParamTouch) writes points at the playhead into the param's lane (created on the
first point), ≤ 1 point / 10 ms per lane, final value always, all with the gesture's key → one undo
step. Gesture end = key change or 150 ms idle; latch keeps writing the last value until stop.
⌘K "Automation record on/off". Test: 50 drag values in 250 ms → 26 points, monotonic, one undo.
Shared sessions commit each point (per-user undo per point).

## Panels (`src/app/panels.zig`)
Validation = the UI's `ui.panels.Store.set` (same parser and "line:col: message"), plus uid/size
checks. Files `<uid>.zon` (uid kept as is) in `~/Library/Application Support/3DAW/panels/`
(watched by the window's store) and `<project>/panels/` (loaded on open; overrides win).
`panel_set` also pushes into the live store. `panel_suggest` groups the loaded plugin's params by
name prefix and returns a starter ZON (valid). Test: bad ZON → "3:38: unexpected field 'dial'".

## Plugin side + WS-M/WS-D follow-ups (later 2026-12-06)
- Engine → plugins: `processEvents` with normalised param events (automation) and mod events
  (non-destructive), only on 32-sample grid points and only when the value moved > 1/4096.
  Golden: CLAP test plugin Level automation + LFO mod, realtime (odd blocks) == offline, sandboxed
  == in-process, bit-exact.
- App: param text via `valueToText`; `drainTouches` after `idle()` → begin/change/end gestures
  record (touch/latch); a change outside a gesture only refreshes the display. Crash handler writes
  only `lastPluginOnThread()`'s uid to `crashed-plugins.json` (no more marking every loaded plugin).
- Docking: `App.dockEditor/setDockedRect/dockedResize/undockEditor`; `dock_editor{device, rect?}`
  request wired; needs `ui.Window.contentView()` (comptime-detected; until then a warning).
- New UI requests: `param_gesture` → recording, `automation_record` → toggle, `save_panel` →
  validated user panel + live store. Status: `param_values` (base + modulated at the playhead),
  `mod_values`, `auto_record`; Options `param_info` (names/units/text for any ParamAddr).
- WS-M: status line / `session_status` use `connInfo(endpoint)` (direct|relay · RTT; app ping
  off), `rejected` count logged + warned; plugin states while shared → `Session.addBlob`, applied
  to live instances when the blob arrives. Fades are clamped at graph compile (test with 3 q of
  fades on a 2 q clip) and in the sanitizer.
