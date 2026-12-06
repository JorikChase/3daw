# M2 phase B, part 3: plugins, ⌘K D50, status line, ui_type

Status 2026-12-06: `zig build test` green (177 pass, 5 opt-in skips); `zig build test-app-ui`: all
scenario steps pass, but the run reports one leak inside `src/ui/objc.zig` (event queue `push`,
see Asks). Nothing committed.

## Plugins (WS-P → engine + app)
- Engine (`graph.zig`): `PluginPool` (in `SlotMap`) holds one `plugins.Instance` per plugin device,
  loaded through a `PluginLoader` the app installs (`Engine.setPluginLoader`); kept across graph
  swaps, replaced when format/uid/sandbox change, failed loads remembered (pass-through).
  `.plugin` links run `Instance.process` in chain order (bypass = skipped).
- PDC: graph-wide longest path (tracks sum into the master): track latency = Σ non-bypassed plugin
  latencies; every other track gets a persistent delay line (`DelayPool`) of (max − own).
  `Graph.latency` / `Engine.latency()`. Offline renders are aligned to song time (latency rendered
  ahead and dropped).
- `engine.Offline.prepare/render/destroy`: graph + plugin instances prepared on the main thread
  (plugin main-thread rules), rendered on the worker; the app's render job uses it.
- App (`plugin_ctl.zig`): catalog via `plugins.Host` (+ `Options.extra`), background `Scanner.scan`
  at startup (cached), reload when done; loader restores `state_path` blobs; `idle()` every frame
  (true → republish); generic params for the device panel (`ui.PluginParams`, normalized ↔ plugin
  range); `plugin_param` → `setParam`; `open_plugin_editor` → `openEditor`. On save: every instance's
  state → `plugins/<wyhash>.bin` in the target folder + `set_plugin_state` when the path changed.
- D46 crash markers: `crashed-plugins.json` (App Support) lists in-process plugin uids while they
  are loaded (written before first load); a clean exit deletes it. Next launch: those uids load
  sandboxed and `set_plugin_sandbox(true)` is applied (warn message). Sandboxed crash → silence (WS-P)
  + error on the status line.
- ⌘K Devices & Plugins scope lists the catalog (name, vendor · format); run = `add_plugin` on the
  selected track. MCP: `plugin_add` (reflection) etc.
- `3daw-plughost` + `libtdaw_pluginhost.dylib` are installed next to `3daw` in `zig-out/bin` by
  WS-P's build part (lookup "next to the running executable").
- Tests: engine golden — a 64-sample CLAP test-plugin track + a dry track: offline output vs aligned
  dry×2 reference **exact** (−6000 dBFS); realtime (odd blocks) == offline shifted by the latency;
  instance kept across republish. App — `plugin_add` over MCP, render nulls (PDC), params provider,
  param change, save writes the state file, reopen restores identical state, ⌘K plugin row (Devices
  and All), crash marker → sandboxed + command, sandboxed crash → error message, finite output.

## ⌘K D50
`query_scoped(text, scope, sink)`: actions · devices + plugins · tracks + clips · local samples ·
online sounds (only for `.online`). Scores (exact 1, prefix 0.8, word start 0.6, substring 0.4) pick
the top hit. `.clip` run = `win.revealTrack` + locate to the clip; `.track` run = `win.revealTrack`.
Local samples = `sounds.Local` over `~/Music/3DAW Samples` (created if missing;
`Options.samples_folder` overrides) and the project's `media/`, searched on a worker like sounds;
`.sample` run/drop imports like a sound (sidecar or "your own"). The old unscoped `query` remains.

## Status line
`ui.Status.message/severity` from `App.say/sayWarn/sayErr`: .als import summary, render done (+
credits warning), preview/download/import errors, collaborator joined/left, media received, plugin
sandboxed after a crash marker, sandboxed plugin crash.

## MCP
`ui_type{text}` (→ `Window.inject(.text)`); `ui_key` accepts digits 0–9 (⌘1–⌘6 scopes). Windowed test:
Cmd+K, `o:kick` → scope `online` with "kick" in the field, Esc → `all`, backspace ×4, "many" → results,
Esc closes (`docs/m1/shots/06-palette-online.png`).

## Asks
- **WS-D**: `test-app-ui` reports a leak from `objc.zig` `push` (event queue `ArrayList` appended
  from Cocoa callbacks, not freed at window deinit) — appeared with the mouseMoved/text events.
- **WS-P**: an in-process crash still kills the app (only the next launch reacts); per-thread
  "current plugin" markers would let the crash report name the culprit instead of every loaded uid.
- Plugin MIDI/notes, automation from plugin editors, and sandbox `os_workgroup` remain WS-P gaps.
