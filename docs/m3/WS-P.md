# WS-P (M3): plugin parameters (`src/plugins/`)

Scope (M3 plan, PLUGIN_PANELS §1, §2, §4, D51–D54): capture edits from native editors, timed
parameter and modulation events, normalised params with value↔text, a per-thread crash marker,
and docked editors. Status 2026-12-06: done. `zig build test-plugins`: 16 pass, 2 opt-in skips.
The opt-in editor test (open, close and dock in all 3 formats) was run once by hand and passes.
Nothing is committed.

## API changes (`@import("plugins")`)
| what | API |
|---|---|
| Timed events | `inst.processEvents(in, out, frames, .{ .params = []const ParamEvent{offset, param, value}, .mods = []const ModEvent{offset, param, amount} })`. Events sorted by offset, values normalised; `amount` is -1..1 and holds until the next ModEvent for that param. `process(in, out, frames)` still works (no events). |
| Editor capture | `inst.drainTouches(buf: []ParamTouch) usize`, main thread, each frame after `idle()`. `ParamTouch{param, value 0..1, phase: .begin/.change/.end}`. Works in process and sandboxed. |
| Normalised params | `Param.value` and `Param.default` are 0..1 for every format; `min`/`max` are now always 0..1. New fields: `plain_min`/`plain_max` (CLAP and AU ranges; VST3 is 0..1), `automatable`. `setParam(id, v)` now takes a normalised value (it clamps). |
| Text | `inst.valueToText(id, norm, buf) ?[]const u8`, `inst.textToValue(id, text) ?f64` (normalised). |
| Crash marker | `plugins.lastPluginOnThread() ?*const Marker{format, nameSlice(), uidSlice()}`. Non-null only while this thread runs code of an in-process plugin (process, idle, state, params, editor, deinit). Safe to read in a signal handler on the faulting thread. |
| Docking (D54) | `inst.openEditorInView(parent: *anyopaque NSView, Rect{x, y, w, h})` (top-left origin points, flipped or not); sandboxed instances return `error.Sandboxed`. Plus `setEditorRect(rect)` and `setEditorSize(w, h)` (host-initiated resize; return the size the editor took) and `takeEditorResize() ?[2]u32` (plugin-initiated resize, already applied to our view or window). |
| Shim | ABI v3: `tdaw_plugin_process_events` (splits the block at event frames), touch callback (JUCE parameter listener + gesture begin/end), `param_from_text`, `editor_set_size` / `editor_take_resize`, AU plain range in `tdaw_param_info`. **Rebuild needed:** `src/plugins/fetch-deps.sh` (or `cmake --build src/plugins/deps/build`). A v2 dylib is refused, so VST3/AU stay unavailable until it is rebuilt. |

## Integrator / other workstreams
- **Engine (WS-F):** to deliver automation and modulation, call `inst.processEvents(&ins, &outs, n, .{ .params, .mods })` in `render.zig`, offsets relative to the call. Today's `inst.process(…)` keeps compiling unchanged.
- **App (`plugin_ctl.zig`):**
  - `setParam` still works, because `p.min`/`p.max` are 0..1, so `lo + (hi - lo) * v` passes the value through. It can simply pass `value`.
  - The `display` field should use `inst.valueToText(p.id, p.value, &buf)` instead of `{d:.3}` of the value.
  - Drain `inst.drainTouches` after `idle()` and turn the edits into commands and recording. Touches with no begin/end are plugin-side changes (for example Surge rewriting its params after an "FX Type" change).
  - The crash breadcrumb can read `plugins.lastPluginOnThread()` in its signal handler, so only the plugin that crashed gets marked.
- **UI (WS-D):** for the docked editor area, use `openEditorInView(contentNSView, rect)`, then `setEditorRect` on every layout change. Each frame after `idle`, read `takeEditorResize` to grow or shrink the area.

## How
- **CLAP:**
  - Param values are sent as plain `PARAM_VALUE` events at the given time; mods become `PARAM_MOD` with amount × range.
  - Plugin output events (`PARAM_VALUE`, `GESTURE_BEGIN/END`) become touches, from `process` and from `params.flush`.
  - The host now honours `request_flush`: when nothing has been processed for 100 ms, `idle()` calls `params.flush` with any queued host sets. A short handshake keeps flush and process from both being inside the plugin at once.
  - **This fixes the M2 gap where edits made in a CLAP editor were dropped.**
- **VST3/AU (JUCE):**
  - Host sets, automation and mods become timed shim events; the shim splits `processBlock` at the event frames, without allocating.
  - Mods are sent as clamp(base + amount); the base is tracked per parameter, and editor edits update it.
  - Touches come from JUCE's parameter listener and gesture callbacks, which receive VST3 performEdit/beginEdit/endEdit and AU parameter events. Our own sets are not reported: a thread-local flag in the shim, plus a filter against the last value we sent (AU notifies asynchronously).
  - AU text→value works around JUCE parsing a plain number, using the AU's min/max.
- **Sandbox:**
  - Shared memory now also carries per-block param and mod events (512 each) and a ring of touches from child to parent.
  - New control requests: value↔text and set_editor_size.

## Tests (new)
- **Golden, CLAP test plugin:**
  - A level-automation ramp (64 events, one every 32 samples, across 4 `max_block` chunks) matches out[t] = 0.5 × level(t) bit-exactly, in process and sandboxed.
  - `PARAM_MOD` offsets at 100/300/700 are exact, clamp at 0, and leave the base value at 0.5.
- **Touches:**
  - A CLAP gesture is captured during process, through `params.flush` when no audio runs, and from a sandboxed instance.
  - Host sets produce no touches.
- **VST3/AU timed events:** Apple AUDelay (AU) and Surge XT Effects (VST3): an event at offset 300 renders bit-identically to splitting the call by hand at 300.
- **VST3/AU touches:** echoes are filtered; an edit through the editor's listener path is captured as begin/change/end.
- **Text:**
  - CLAP: "0.500x" ↔ 0.25.
  - AU: 0.5 → "50" → 0.5.
  - Surge VST3: 0.3 → "30.00 %".
- **Crash marker:** the test plugin calls back into the host from inside `process`, and the marker names exactly that plugin; outside plugin calls it is null.
- **Opt-in `TDAW_TEST_EDITOR=1`:** Surge docked in a host window as CLAP, VST3 and AU, then host-resized (CLAP/VST3 to 833×680, keeping the aspect; the AU editor kept 600×490). Sandboxed: `openEditorInView` → `error.Sandboxed`, floating windows still work.
- **Engine suite:** still green with the changes (24 pass).

## Gaps
- Plugin-initiated editor resize is wired for all 3 formats (CLAP `request_resize`, JUCE component listener) but was not exercised at runtime: Surge did not resize itself during the test.
- Edits from real VST3/AU editors are tested through JUCE's listener path (`simulateEditorEdit`), not by turning a real knob. CLAP's out-event path is tested end to end.
- VST3 has no plain range (JUCE only exposes normalised values); use `valueToText` for display.
- Each block takes at most 1024 events per CLAP/JUCE instance and 512 param plus 512 mod events per sandboxed block; extra events are dropped.
- The shim splits blocks at every distinct event frame. Dense VST3/AU automation costs one `processBlock` per event; the engine should thin events to the parameter's resolution (PLUGIN_PANELS §2).
- MIDI or note input to instruments is still missing.
