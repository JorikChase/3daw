# M3 — WS-D (UI): automation, modulation, panels, docked editors

2026-12-06 · D51–D55 · `src/ui` only · every edit is a `core.Command` · D36 (instant, no easing).

## What's there

| Area | Where | How it works |
|---|---|---|
| Parameter targets | `params_ui.zig` | `ofTarget(target) → ParamAddr` covers gain and pan, EQ band handle (gain) and toggle (on), shaper device depth and phase, plugin grid rows, ZON widgets (`panel_param`, and `panel_xy` → its x param). It also gives names, value text and the current normalised value. The normalised ↔ real mapping mirrors `engine/automation.zig` `toReal`/`fromReal`, because the UI can't import the engine; moving it to core would remove the copy. The app's `ParamInfo{describe, format}` provider wins over the built-in names and text. |
| Automation lanes | `automation_ui.zig` | Each track header has an **A** toggle ("show automated params"). A dot means the track has lanes or modulators. When open, the track grows a modulator strip (66 pt) plus one 40 pt lane per `AutoLane`. Rows become variable-height through `View.row_top` prefix sums; `trackRow`, `trackAtY`, scrolling, `revealTrack` and culling use them, and the uniform fast path applies when nothing is open. Lane header: name, live or current value text, on/off, ×. Lane body: click adds a point (snapped), drag moves it (one coalesce key per drag), Alt-drag bends the segment that ends at the point, double-click or Delete removes it. The curve uses the shapes' bend maths, evaluated incrementally per pixel column. |
| Lane creation | `intercept` | Cmd-click any parameter control → `add_auto_lane` for that addr on its owner track, and opens the track. The control itself doesn't change. |
| Modulator strip | `automation_ui.zig` | Header buttons: +LFO, +Rnd, +Env, +Mac. Each card has on/off, a name, ×, and a **route handle**. LFO and Random cards hold the **shaper editor** (one cycle; `shaper_ui` now edits modulators through `set_modulator_shape`), plus a rate chip. Env follow has a source picker that cycles through this track and the others. Macro is a slider (`set_macro_value`). A live bar shows `Status.mod_values`. |
| Drag-to-route | `mod_route` drag | Drag the handle onto any control in the arrangement, device panel or ZON panel → `add_route` (once per modulator + param). While dragging, the routable control under the pointer is outlined and a dotted trail follows the pointer. |
| Rings | `emitRings` | Every drawn control with routes or a `Status.param_values` entry gets a 3 pt bar: the modulation range (base ± Σ\|depth\|, unipolar 0..depth) and a marker at the live value. **Alt-drag** on a ringed control sets the depth of the selected modulator's route, else the first route (`set_route`, coalesced). |
| Record | transport **AUTO** | Sends `automation_record{on}`; its state comes back as `Status.auto_record`. Built-in control drags (gain, pan, EQ band gain) now also send `param_gesture{addr, value, begin/change/end}`. Plugin params already carry gestures in `plugin_param`. |
| ZON panels | `layout/panels.zig` (D55 kit) | Widgets are bound to `ParamAddr{device, param}`, so they get rings, drag-to-route and Cmd-click → lane like any control. The generic grid has a "Save as panel" button that sends `save_panel{device, uid, zon}` with a starter ZON (`panels.suggest`: sections by name prefix, knob, toggle or menu by steps). The app writes the file and hot reload picks it up. |
| Docked editor (D54) | `devices_ui.zig` | "Open editor" docks an in-process plugin: the grid area becomes an `editor` element, and `dock_editor{device, rect}` (window pt, top-left) is sent when it appears, moves or resizes, then `rect = null` when it closes or the device goes away. Sandboxed plugins still float through `open_plugin_editor`. |

## API changes (integrator)
- **`ui.Request`** (the app's switch must handle these):
  - `param_gesture`;
  - `automation_record`;
  - `save_panel`;
  - `dock_editor` (with `types.Rect4`).
- **`Status`:** `param_values: []ParamValue{addr, base, value}`, `mod_values: []ModValue{modulator, value}`, `auto_record`. All three are copied by the view each frame.
- **`Options`:** `param_info: ?ParamInfo`.
- **`core.ParamAddr`** is not re-exported from `core/root.zig`, so the UI uses `core.project.ParamAddr`.

## MCP tree additions
- `arrangement.track.T.header.automation` (toggle).
- `arrangement.track.T.mod.M`:
  - role modulator; value has `kind`, `value`, `rate`, `smooth_ms`, `source` and, when the app reports it, `live`;
  - children `.handle`, `.on`, `.value` (macro), and `.route.R` (role route; value has `owner`, `param`, `depth`, `bipolar`).
- `arrangement.track.T.auto.L`: role lane with `automation:true`; value has `owner`, `param` and `points` as `[[tick, value, bend], …]`; children `.point.P`.
- `transport.auto_record`.
- `device_panel.device.N.save_panel` and `.editor`.
- Modulators and lanes are listed even when the track is closed (visible=false), so MCP can reach them.

## Tests (`zig build test-ui`: 38/38, 3 new M3 view tests + 1 mapping unit test)
1. Lanes:
   - Cmd-click gain adds the lane without moving the fader.
   - Rows below shift by strip + lane; hit-testing follows.
   - Click adds a point at tick/value; a drag uses one coalesce key; Alt-drag bends 0.5; double-click deletes.
   - Lane on/off, the tree subtree, and closing restores uniform rows.
2. Modulators:
   - Add LFO, macro and env.
   - The LFO editor adds a point (`set_modulator_shape`); the rate chip steps the rate.
   - Macro click sets 0.8; env source cycles to the other track.
   - Dragging the handle onto another track's pan routes once, even when repeated, and doesn't move the pan.
   - Alt-drag gives depth 0.5; rings add instances; tree routes and `live` value; removing the modulator purges its routes.
3. Record, gestures, panel, editor:
   - AUTO toggle; gain drag gives begin/change/end gestures.
   - Save as panel: the ZON parses, with 80 widgets.
   - Docked editor: rect sent once, resent on resize, null when closed.

Existing tests changed only where M3 adds requests or tree nodes: gain drag skips the gesture, and the track subtree count is +1.

## Bench (M3 Pro, ReleaseFast)
- **Headless** (`bench-ui -- --layout`): 3 tracks open, 24 lanes × 200 points, 12 modulators, 24 routes with rings → frame p50 **0.23 ms** / p99 0.27 ms (29.7k instances). It was 0.73 ms before the incremental lane eval.
- **Window, 120 Hz** (200 tracks, ⌘K open): 119.8 fps, 1/807 missed, CPU p50 1.0 ms. Measured at load average 19 from other builds. `--open-close`: no leaks.

## Gaps / next
- A new automation point is drawn from the next frame, once its id exists, so add-then-drag in one gesture isn't supported. Click, then drag.
- The EQ band handle maps to its gain only. Freq and Q lanes come from MCP or ⌘K, not a handle gesture.
- Lane value readout and rings rely on the app's `param_values`. Without it they show the project value.
- Dock rect is in window points with a top-left origin. The app flips it for `NSView` and owns resizing the plugin view (WS-P `openEditorInView`).
