# M5 layout: zoom, resizable areas, device rack, reactive states

Jorik, 2026-12-07: "ableton zoom in and out on the timeline … make the panels on the rack
visible … resize each of the screen open panels to any scale like blender … the buttons
should be more interactive/hoverable and active". Built on D27 (areas, per-area zoom),
D29 (tokens), D35, D36 (no animation: every change below is instant), D53–D55.

Code: `src/ui/zoom_ui.zig`, `src/ui/areas_ui.zig`, `src/ui/states_ui.zig`, rack in
`src/ui/devices_ui.zig`. Tests: the `M5 zoom`, `M5 layout`, `M5 rack`, `M5 piano roll: its own
ruler` and `M5 reactive UI` tests in `src/ui/view_test.zig`.

## Time zoom (arrangement and piano roll, each its own zoom)

| Gesture | Effect |
|---|---|
| Press on the ruler, drag down / up | zoom in / out around the pressed time; it stays under the pointer |
| … drag sideways while pressed | scrolls (the pressed time follows the pointer) |
| Click the ruler (no drag) | locate the playhead (now on release; arrangement only) |
| Double-click the ruler | fit the song (≥ 8 bars) / fit the open clip (piano roll) |
| Trackpad pinch | zoom around the pointer |
| Cmd/Alt + wheel | zoom around the pointer (unchanged) |
| `+` / `=`, `-` | zoom ×1.5 around the selection centre, else the playhead (kept in place, centred if off-screen) |
| `Z` | fit the selected clip (audio or MIDI), else the loop; in the piano roll: selected notes, else the clip |

Keys act on the piano roll while the pointer is over it. `ppq` is clamped to 0.25 … 1600
(arrangement) and 2 … 3200 (piano roll). Grid and snapping follow the zoom: 1/64 … beat zoomed
in, then whole bars in powers of two (≥ 16 pt apart); ruler labels every 2^n bars (≥ 40 pt),
beat ticks from 12 pt per beat. The piano roll gained a 16 pt ruler (bar numbers of the clip
content, the clip window marked).

## Resizable layout

Dividers are the existing 1 pt `line.divider` hairlines. Their grab zone is `hit.edge` (6 pt),
invisible until hovered: then the line turns accent and the cursor becomes a resize cursor.
Double-click any divider = default size.

| What | Drag | Range |
|---|---|---|
| Arrangement ↔ bottom area | the hairline above the bottom area | header strip (22 pt) … up to the ruler (arrangement can reach 0) |
| Track-header column | the hairline right of the headers | 150 … 600 pt (lanes keep 120 pt) |
| One track's height | its bottom edge in the header column | `track.height.min` … 400 pt |
| All track heights | Option + wheel over the headers | scales the default and every own height |
| One device's width | its right edge in the rack | the device's minimum … 4000 pt |

Bottom area: below 72 pt it collapses to its header strip (tabs / editor chips stay usable).
Click the strip's divider, drag it up, or press **Shift+Tab** to restore the size it had before.
Sizes are kept per editor (devices / piano roll). All sizes are per-user view state, not in the
project and not synced. There is no prefs/view-state file yet, so they last for the session
(`View.bottom_h`, `header_w`, `track_scale`, `track_hs`, `dev_w`).

## Device rack

Every device of the selected track is shown side by side (the tab row above stays as the
navigator). A device is *auto* until you drag its width: auto devices share the rack in
proportion to their default widths (EQ 680, Shaper 460, plugin 520/560, FX 488) and never go
below their minimum (EQ 430, Shaper 400, plugin 360, FX 260). When the chain is wider than the
area the rack scrolls horizontally: wheel or trackpad anywhere in the rack that is not a
control, or drag empty space inside a device (that also selects it). No scrollbar: an accent
hairline marks a clipped edge. Selecting a device (its tab, a click in it, or MCP) scrolls it
into view; another track starts at the left. Bodies reflow to their width: EQ graph, shaper
graph, ZON panels (D53), the generic param grid (pages by visible columns) and FX columns
(160 … 232 pt each).

## Reactive states (hover, pressed, focus, cursor)

`View.hover` is the topmost hit target under the pointer, updated on every pointer move and
after each layout; `View.hover_serial` changes only when it does (a redraw hint; the app still
renders every frame). `View.pressed` is the target under a press until release. One generic
overlay draws `state.hover` / `state.pressed` (new tokens, both themes) over any button, chip,
toggle, tab, track header, param row, knob, slider, palette item, clip or note, and the
`focus.ring` outline for keyboard focus. Cursors: pointing hand over buttons and value
controls, open hand over movable things (clips, notes, handles, loop) and closed hand while
moving them, left-right / up-down arrows over edges and dividers.

Keyboard focus: **Tab** walks the on-screen buttons in paint order, **Return** clicks the
focused one (otherwise Return still locates to the start), **Esc** drops it. The ring only shows
after Tab, never after a mouse click.

## MCP (`ui_get_tree`)

- Header: `scroll` = `{x, y, ppq, piano_ppq, rack_x}`; new `layout` =
  `{bottom_h, bottom_editor, bottom_collapsed, header_w, track_h}`.
- `area.divider.bottom` (role `separator`, value `{size,min,max,collapse_below,editor}`,
  state `collapsed`, actions drag / double_click / click), `area.divider.headers`,
  `arrangement.track.<id>.header.resize`, `device_panel.device.<id>.resize`
  (value `{size,min,max,auto}`) — all work with `ui_drag` / `ui_double_click`.
- `device_panel.rack` (role `scroll_area`, value `{scroll_x,content_w,view_w}`);
  `ui_click`/`ui_drag` on an off-screen `device_panel.device.*` node scroll the rack first.
- `piano_roll.ruler` (value `{ppq,scroll_x}`).
- States `hovered`, `pressed`, `focused` on the matching node (hand-laid nodes by a
  target→id map, kit nodes by tag).
- `ui_key`: `+` / `=` / `plus`, `-`, `tab` added.

## Gaps / next

- Area split/join, workspace tabs, floating/detached areas and presets: done, see
  `docs/workspaces/README.md` (the dividers above keep working inside the area tree).
- Sizes are saved per workspace tab in `~/Library/Application Support/3DAW/workspaces.zon`.
- No time selection yet, so `Z` uses the selected clip or the loop.
- Hover overlays are generic rectangles over the hit rect; widgets with their own hover look
  (⌘K rows) get both. Nodes without a tree id (e.g. some automation/modulator parts) do not
  report `hovered` in the tree, though they still draw it.
- The app renders every frame; `hover_serial` is there for a future idle-skip.
- Pointer leaving the window is only seen when a move arrives outside it (no tracking area).
