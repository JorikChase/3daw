# WS-D — UI (src/ui), M2

Status 2026-12-06: all six items built in `src/ui/`; `zig build test-ui` 20/20; `bench-ui` 120 Hz
holds with M2 content. Nothing committed. `src/app` must handle the new `ui.Request` variants
(it has an exhaustive switch, see "Integrator wiring").

## New files
| File | What |
|---|---|
| `shaper_ui.zig` | shaper lanes (track lanes over the row, clip-pinned lanes over the clip body), shared point editor, target/rate/on chips, fades (handles + curves), tree nodes |
| `devices_ui.zig` | device tabs with bypass dots, `+ EQ` / `+ Shaper`, shaper device editor, plugin panel, device-panel tree |
| `palette.zig` | ⌘K overlay, provider sink, keyboard nav, sound preview, drag-to-import, tree |
| `presence_ui.zig` | peer cursors + name chips + selection outlines, avatars, Share/Join dialogs, local presence, tree |

## API changes (integrator wiring)
- `win.frameWith(&project, status, presence: ui.types.Presence)`: the new per-frame call. `frame(&p, status)`
  still works (no peers).
- `ui.Options` adds `.palette: PaletteProvider`, `.plugin_params: PluginParams`, and `.shape_eval: ShapeEval`.
  Pass a wrapper of `dsp.shaper.evalCurve` (no phase) so drawn curves match WS-S's bend law. The built-in
  fallback is a power curve, not R7's exponential.
- `win.localPresence() → LocalPresence{cursor{track, tick, y_frac}, selected_clips, selected_track}`: send it to peers.
- `win.copyToClipboard(text)` for `.copy_text`.
- New `ui.Request` variants (they are not core.Commands because they aren't model edits):
  `palette_run{section,key,track}` · `palette_drop{section,key,track?,at}` · `preview{key}` · `preview_stop` ·
  `plugin_param{device,param,value,gesture begin/change/end}` · `open_plugin_editor{device}` · `share` ·
  `join{ticket}` · `leave_session` · `copy_text{text}`. Slices stay valid until the next frame.
- New `ui.Event.text{text}`: typing and Cmd+V paste. Only used while ⌘K or Join has focus.
- Every model edit is still `.edit{cmd, coalesce}`: `set_clip_fades`, `set_shape` (lanes + shaper devices),
  `add_shaper_lane` (clip-pinned when a clip is selected), `set_lane_on`, `add_device{.shaper}`,
  `set_plugin_sandbox`, `set_device_bypass`. Point drags, including a point added then dragged, are one
  coalesce key per gesture.

## Behaviour
- **⌘K**: Cmd+K toggles. Typing is text input; ↑/↓, ⏎ runs, Esc closes. Sections are kept in provider
  order with headers. The UI re-queries when the text changes or `revision()` changes, so async sound
  results appear as they arrive. Selecting a sound row emits `preview`; leaving it emits `preview_stop`.
  Clicking a row runs it; dragging a row onto the timeline drops it (track under the pointer, or null =
  new track; tick snapped). The ⏎ `track` is the selected track. Licence badges: CC0 → `state.play`,
  CC BY/BY-SA → `accent`, BY-NC/unknown → `state.warn`. tokens.json has no `licence.*` group; R9 could add one.
- **Shaper lanes**: Cmd+Shift+L adds a lane to the selected clip (pinned) or the selected track. Chip
  `~` activates the lane (only then are its points editable and hit-testable over clips). Click the
  empty curve area to add a point and drag it straight away. Drag moves a point (endpoints keep x;
  Shift = fine). Alt+drag bends the segment ending at it. Double-click or Delete removes it (endpoints
  stay). Chips: target (VOL/PAN/FILT/TIME), rate (click next, Shift+click previous), on/off. Handles
  show in every cycle that is at least 24 pt wide.
- **Shaper device**: same editor in the panel (one cycle across the graph), plus depth and phase sliders.
- **Fades**: handles sit at the top corners of the clip body, at least 6 pt inside the clip. Drag sets
  length, bounded so fade_in + fade_out ≤ length. Double-click cycles linear → equal power → S-curve.
  The curve and the shading under it are drawn on the clip. The UI's equal-power curve is sin(πt/2);
  check it against `dsp.fade.curve`.
- **Plugin panel**: name, format, uid, "state saved", Sandbox toggle, "Open editor". Generic parameters
  from `PluginParams` show as a grid of bars: click sets the value, drag adjusts it (Shift = fine), each
  gesture emits begin/change/end, and scrolling pages through them.
- **Presence**: peers come in model coordinates (track id + tick), so cursors land on the same spot at
  any scroll or zoom. Each peer draws a cursor, a name chip and outlines on their selected clips and
  track, using `presence.n` colours (`presence.outline` thickness). Idle peers draw at 40 %. Avatars
  sit in the transport bar; clicking one reveals that peer's cursor. Share dialog: Start sharing →
  `share`; once the app passes `Presence.ticket`, the ticket (wrapped), "Copy link" and "Stop sharing"
  appear. Join dialog: paste or type, ⏎ or Join → `join{ticket}` (whitespace stripped).
- D36: nothing animates. D26: only ⌘K, dialogs and the drag ghost are glass, and panels stay flat.
  There is no backdrop blur in WebGPU yet, so glass is drawn at ≥ 96 % opacity for legibility
  (the token's 72 % assumes blur).

## Tree additions (R8 schema)
`palette`, `palette.field` (value = query), `palette.item.{i}` (section, key, licence, duration, selected) ·
`…track.{t}.lane.{laneId}` (target, rate, depth, phase, points[[x,y,bend]], checked, selected) + `.point.{i}` ·
`…clip.{c}.fade_in|fade_out` (ticks, shape) · `device_panel.tab.{dev}`, `device_panel.add_shaper`,
`device_panel.device.{dev}` (kind) with `.bypass`; shaper adds `.target .rate .depth .phase .curve .point.{i}`;
plugin adds `.sandbox .open_editor .param.{paramId}` (all params, visible = on page) ·
`transport.share`, `transport.join`, `presence.peer.{id}` (colour, cursor, selection, idle) ·
`dialog.share` (`.ticket .start|.copy .stop .close`), `dialog.join` (`.field .join .close`).
The full tree of the bench project (200 tracks + 1,286 lanes) is 31k nodes and 9.5 MB: use `visible_only`/`root`.

## Tests (headless, 20; 7 new)
Fades (drag in/out, bounds, shape cycle) · track lane (add via key, chips, add+drag point = one
undo step, alt-bend, delete, endpoint protection, on/off, evaluator) · clip-pinned lane editing ·
device tabs + shaper device (depth, add point, bypass) · plugin panel (sandbox, editor request,
begin/change/end gestures, paging, 80 params in tree) · ⌘K (query text, nav, preview, async
revision re-query keeping selection, run with track, preview_stop, drag-drop onto track 3 at bar 3,
tree with licences, Esc) · presence (cursor/outline instances, tree nodes, local presence, Share
start/copy, Join paste+⏎). All edits are applied to a real `core.Project` (core validates them).

## Bench (`zig build bench-ui`, 200 tracks / 8,525 clips + 1,286 lanes + fades on every clip + 3 peers)

| run | fps | missed | interval p99 | CPU p50 / p99 | GPU | instances |
|---|---|---|---|---|---|---|
| rainbow 120 Hz | 119.7 | 4/1286 | 9.49 ms | 0.94 / 1.65 ms | 0.95 ms | ~22k |
| spectrogram 120 Hz | 118.8 | 7/1278 | 9.33 | 0.79 / 1.57 | 0.92 | ~22k |
| mixed 120 Hz | 119.9 | 1/1290 | 9.34 | 0.65 / 1.70 | 0.94 | ~22k |
| rainbow + ⌘K open | 119.6 | 3/1285 | 8.94 | 0.36 / 1.65 | 1.01 | ~22k |
| rainbow 60 Hz | 60.0 | 0/631 | 17.54 | 0.39 / 1.47 | 0.91 | ~22k |

Lane curves are drawn per point column, which is why instances rose from about 3.3k. A GPU-side curve
(the lane shape in a storage buffer, like the D49 summaries) is the follow-up if many lanes show at once.

## Gaps
- `src/app` needs the new Request cases and `frameWith`. Until then `zig build` fails at app.zig:374.
- No text caret movement or selection in fields (append/backspace only). No IME.
- Lane editing: no multi-point select or box select; one clip lane drawn per clip.
- Plugin parameters only through the generic grid; native editors open via request (R5).
- Real mouse and keyboard on the new features not tried by hand (agent); headless tests and injected events only.

## Fix: whole UI offset inside the window (M1 bug from Jorik's run)
Cause: `objc.zig` created the Metal view and its container with the window's content rect, *including
its screen origin (120, 120)*, as their frames. Subview frames are in superview coordinates, so the
view sat 120 pt right and 120 pt up. The result: blank header column, transport bar cut off at the
top, an empty band under the device panel. Offscreen test screenshots could not show it because
they read back the drawable, not the window. Fix: both frames start at (0, 0). Backing-scale changes
(moving between displays) were already handled: `contentsScale` and the drawable size are
re-read every frame.
Tests:
- `zig build bench-ui -- --check-layout` (windowed) resizes one live window through 1440×900,
  2000×1260, 900×600, 2560×1440 and 1280×800. It checks view origin (0,0), view == content,
  layer == view bounds, drawable == content × scale, and tree bounds for the transport (0,0, full
  width) and the first track header (x = 0). With the old code it fails "view origin" at every
  size; now it passes. Sizes above the screen are clamped by macOS (accepted).
- Headless test 21: tree bounds at 5 sizes and scales (transport at y = 0, header at x = 0, device
  panel flush with the bottom, background instance = window in px).
Not tested: a second display with a different backing scale (one display here).

## Phase B1 asks (2026-12-06)
- `ui.Status.message` (+ `severity: .info|.warn|.err`): one line in the transport bar between the
  view-mode label and Share/Join, with a coloured dot (info: text, warn: `state.warn`, err:
  `state.record`). It is copied each frame; tree node `transport.status` has
  value `{current, severity}`.
- `win.revealTrack(id) bool` (also `View.revealTrack(p, id)`): selects the track (the device panel
  follows), clears clip/shape selection, centres the row vertically if it is off-screen and brings
  its first clip into view. Uses the project from the last frame. Use it for ⌘K `.track` rows.
- Text over MCP: `win.inject(.{ .text = .{ .text = "…" } })` already works (copied on inject,
  same queue as OS input). A `ui_type` tool sends Cmd+K as `.key{.k, cmd}`, then `.text` events.
  Backspace/Enter/arrows are `.key` events. Covered by headless test 22.

## D50: Spotlight-style ⌘K (2026-12-06)
- Scopes `ui.types.PaletteScope`: `all` (local only: actions, devices, plugins, tracks, clips,
  samples), `actions`, `devices` (+plugins), `tracks` (+clips), `samples` (local), `online`.
  `PaletteScope.admits(section)` is enforced by the UI on every result, so online sounds never
  appear in All, even from a provider that returns them.
- New sections `.clip` and `.sample` (local samples); `.sound` = online libraries only.
- Provider: `query_scoped(ctx, text, scope, sink)`. The text arrives with the prefix stripped. The
  old `query(ctx, text, sink)` is optional and deprecated: the UI calls it only when `query_scoped`
  is null and then filters by section. `PaletteItem.score` picks the TOP HIT in All (ties: first item).
- Display: All = TOP HIT, then sections in a fixed order (actions, tracks, clips, devices,
  plugins, samples). Online keeps licence badges, duration and preview-on-select.
- Chips (All · Actions · Devices & Plugins · Tracks · Samples · Online sounds) are hidden while the
  user only types. They appear on a mouse move over the palette, or a click in it or on a ⌘-digit,
  and stay until close. The active scope is also a token inside the field. ⌘1–⌘6 pick the scopes in
  chip order, ⌘0 = All. Prefixes `>` `@`/`＠` `#` `s:` `o:` apply only at the start while on All and
  are consumed. Esc: first back to All when scoped, then close. Backspace on an empty field → All.
  New `ui.Key.digit0…digit6`; Cocoa now sends `mouseMoved` as `pointer_move`.
- Tree: `palette` states `scope`, `chips_visible`, `top_hit`; `palette.chip.{scope}` (role tab, selected).
- Tests (25 total): default excludes online + grouping + top hit; all six prefixes (incl. full-width
  @), consumed text, no prefix mid-text; Backspace-on-empty → All; ⌘1–⌘6/⌘0; hover outside vs over
  the palette; chip click filters; click-in-field reveals; tree states; Esc twice.

## Fix: OS event queue leak on window close (2026-12-06)
`objc.zig`'s Cocoa event queue and its text/drop arena are module globals. They were never freed,
and a second `Window.create` re-initialised the arena over the old one. Now `objc.shutdown()`
frees both. `Window.deinit` calls it after a last event pump; `create` calls it first, which makes
repeated open/close safe. An `active` flag drops events AppKit delivers outside a window's lifetime
instead of allocating them. Check: `zig build bench-ui -- --open-close` runs 3 create → events (both
queues, some left pending) → close rounds under a leak-tracking DebugAllocator. It reports 2 leaks
without the fix and none with it. `zig build test-app-ui` exits 0.

## D55 layout kit (2026-12-06)

Our own box-flow layout in pure Zig (`src/ui/layout/`). It takes Clay's ideas (credited in
`kit.zig`'s header) without the dependency.

- **`kit.zig`** (generic `Kit(Tag)`, ~800 lines with tests):
  - The element tree is built per frame; strings and callback contexts live in a frame arena (`k.fmt`, `k.keep`).
  - Sizing: fixed, fit, grow and percent, with min/max. Padding, gap, row/column direction, main/cross alignment.
  - Two passes: fit sizes bottom-up (text measured with our glyph atlas, wrapped at final widths), then grow/shrink and positions top-down.
  - Floating elements attach to a parent or the root, with anchors, offset, z and pointer capture.
  - Clip/scroll containers use an offset we own (no momentum, D36). Clip containers never inflate or floor their parent.
  - Ids are required for anything in the tree: a compile-time string or id + index. Duplicates are counted and panic in safe builds.
  - `hidden` elements stay in the tree with visible=false but are not drawn or hit.
  - Output, all from the same elements: the existing draw list, hit nodes in paint order (into `View.nodes`) and MCP tree nodes (`View.writeKitTree`). Custom-draw leaves get a callback with their rect.
- **Authoring** is plain Zig:

  ```zig
  k.box(.{ .id = ..., .dir = .column, .gap = 4, .w = .grow });
  defer k.end();
  ```

  It also has `k.leaf`, `k.text` and `k.textOpts`. `widgets.zig` adds button and custom draws for slider, bar, knob, handle and dot, all on tokens.
- **Ported:**
  - The device panel (`devices_ui.emitPanel`): tabs, bypass, the + buttons, the EQ graph with floating band handles and band chips, the shaper with chips, sliders, curve and floating points, and the plugin with sandbox, editor and a clipped param grid scrolled by columns.
  - ⌘K (`palette.emit`): the backdrop root, a floating glass palette with capture, a field with scope token and caret, and floating chips. Rows outside the window stay in the tree hidden. The drag ghost stays hand-drawn.
  - Share/Join (`presence_ui.emitDialog`).
  - The arrangement, ruler, lanes, transport and peer chips stay hand-laid.
  - `deviceParts`, `shaperParts`, `pluginParts` and `bandHandle` stay the canonical geometry for drags. The kit layouts reproduce them exactly, asserted at three widths.
  - The old per-screen tree writers are gone (`writeEqTree`, `devices.writeTree`, `palette.writeTree`, the dialog half of `presence.writeTree`).
- **MCP:** ids, roles, states and values are unchanged.
  - Differences:
    - The bypass toggle's parent is now its tab.
    - Band toggles' parent is the device.
    - Off-page plugin params and scrolled-out ⌘K items now carry their laid-out or zero rects (still visible=false).
  - New ids:
    - `device_panel.device.N.select` (shaper "~" chip);
    - `dialog.join.cancel`;
    - `…panel.*` (ZON widgets).
- **ZON panels (D53), `panels.zig`:**
  - Schema v1: knob, slider, toggle, menu, xy, curve (ADSR with A/D/S/R knobs), meter, label, group, spacer.
  - `Store`: `set(uid, zon)` from memory (for MCP `panel_set`), and `watch(io, dir)` + `poll` for hot reload by mtime, at most every 250 ms, called from `View.emit`.
  - A bad edit keeps the previous panel and records "line:col: message" (`errorOf`).
  - Reflow is ours: sections pack into rows by natural width, and a section wider than the panel wraps its widgets.
  - New targets `panel_param{dev,param,kind}` and `panel_xy`:
    - knob and slider drag, plus scroll;
    - toggle and menu click;
    - xy click+drag sets both params;
    - all emit `plugin_param` begin/change/end.
  - `suggest()` writes a starter ZON from a parameter list.
  - **App hookup (integrator):** call `view.panels.watch(io, dir)` with `~/Library/Application Support/3DAW/panels` (the project dir later). Nothing watches a folder until then.
- **Rule learned:** a floating element nested inside another floating one needs a higher `z` (z is global). The ⌘K chips use 21 over the palette's 20.
- **Tests:** test-ui 34/34, with 2 new view tests and 7 kit/panel unit tests. The new tests cover:
  - parity with `deviceParts`/`shaperParts`/`pluginParts` at 1440, 1100 and 760;
  - a ZON panel replacing the grid;
  - reflow 1 → 2 → 3 rows at 1440, 760 and 400;
  - knob, toggle and xy gestures;
  - tree values;
  - a bad edit;
  - hot reload of new and edited files in a temp dir.

  `test-app-ui` exits 0, unchanged. `bench-ui --open-close`: no leaks. `--check-layout`: all pass.
- **Bench** (`zig build bench-ui -Doptimize=ReleaseFast -- --layout`, M3 Pro, kit `finish()` only, 300 runs):

  | Screen | Kit layout mean / p99 | Elements | Clay R12 |
  |---|---|---|---|
  | EQ device panel | 0.0023 / 0.0035 ms | 66 | 0.009 ms (with transport) |
  | Shaper | 0.0013 / 0.0020 ms | 39 | — |
  | Plugin grid, 120 params | 0.025 / 0.032 ms | 651 | — |
  | ZON panel | 0.0048 / 0.0054 ms | 96 | 0.002 ms |
  | EQ + ⌘K | 0.0049 / 0.0054 ms | 128 | 0.018 ms |
  | EQ + Share | 0.0031 / 0.0034 ms | 81 | — |
  | Synthetic 250×20, 6,502 elements, ¼ text | **0.30 / 0.38 ms** (+0.18 ms declare) | 6,502 | 0.68 / 0.82 ms |

  - Within the 120 Hz budget, and under the Clay numbers except the ZON panel. Ours has about 2.5× more widgets than R12's example (curve knobs, group, meter).
  - Window run (`--seconds 6 --hz 120 --palette`, 200 tracks): 119.5 fps, 2/807 missed, CPU p50 0.87 / p99 1.71 ms.
