# Workspaces: area tree, floating/detached areas, presets

D27 (Blender area model), D60/D70 (Live-style layout as the engineering baseline, neutral
names), D64, D67 (tool UIs as full areas), D68 (floating + detached areas), D75 (Session view
later), D36 (everything instant). Research: R18 (`docs/research/R18-ableton.md` on
`claude/r18-ableton-06e25c`), R19/R20 notes on floating windows.

Code: `src/ui/area_tree.zig` (model), `src/ui/workspace.zig` (preset schema, load/save),
`src/ui/areas_view.zig` (workspaces, hosts, chrome, input, ⌘K, MCP, prefs), `src/ui/settings_menu.zig`
(the workspace menu, D122), `src/ui/editors_ui.zig`
(browser, info, overview, status bar, Session placeholder, mixer, tool editor). OS windows for
detached areas: `src/ui/window.zig` + `objc.zig` (`AuxWindow`) + `gpu.zig` (`Surface`).
Tests: `src/ui/area_tree.zig`, `src/ui/workspace.zig`, `src/ui/areas_test.zig`,
`src/ui/live_default_test.zig` (`zig build test-ui`).

## Default and switching (D122)

A fresh install, a new window without saved workspaces, and **Workspace ▸ Reset all to the
default setup** open **Arrange + Session** (D117) in the **Classic** look (the look closest to
Live's default dark grey: measured in `docs/tests/live-default/report.md`). There is no tab strip
and no look toggle in the top bar: the **grid button right of the Settings gear** opens one menu
with every workspace (built-in and yours, the shown one checked) at the top level, **Look:
<current> ▸** with every look (the current one checked), **Workspace ▸** Save as a new workspace,
Rename …, Delete (yours only; the file is kept as `<id>.zon.deleted`), Reset to its preset, Reset
all to the default setup, then Window, Tools and Right-click menus. Keyboard: Tab to the button,
Return, arrows, Return. ⇧Space: `Workspace: <name>` and `Look: <name>` rows, fuzzy (`edmx`,
`pat play`, `clsc`), and `rename workspace <name>`.

Upgrade: `workspaces.zon` carries `default_rev = 122`. A file written before D122 whose shown
workspace is the old default (3DAW Default) opens in Arrange + Session once; any other saved
choice, and every choice saved since, is kept.

## Workflow presets (D160)

Six layouts for one kind of work each, right under Arrange + Session in the menu and the sheet, and
on ⌃⌥2–7 (⌃⌥1 = Arrange + Session). They keep Live's track headers, control row, gestures and
shortcuts (`.headers = "live"`).

| | Preset | Panels | Its own keys |
|---|---|---|---|
| ⌃⌥2 | Production | browser, patterns, arrangement, step sequencer, clip / devices | ⌘⌥L patterns, ⌘⌥T steps |
| ⌃⌥3 | Mixing | arrangement (small), mixer, devices, one device's big editor | ⌘⌥M mixer, ⌘⌥T editor |
| ⌃⌥4 | Mastering | arrives on Main: big editor, its devices, mixer, Min:Sec ruler | ⌘⌥T editor, ⌘⌥N ruler |
| ⌃⌥5 | Sound design | browser, sample orbs, Organism / Specimen Lab, devices | ⌘⌥Y the other synth view, ⌘⌥L orbs, ⌘⌥T big editor (Synth Station too) |
| ⌃⌥6 | Recording | tall tracks with inputs, mixer, Min:Sec ruler | ⌘⌥M mixer |
| ⌃⌥7 | Editing | edit modes, rulers, wide arrangement, clip, clip list | F1 / F2 / F4 modes, ⌘⌥L clip list |

In all of them ⌘⌥B shows the browser, Tab swaps Arrangement and Session, ⇧Tab devices and clip.
Change one freely: it is remembered; **Reset layout** brings the preset back, **Save as mine**
keeps a copy. Preset fields for this: `order`, `about`, `headers`, `select` (`workspace.zig`).
In a small window a `hide` panel that would fall below its `min` is left out until there is room.

## Screenshots (taken over MCP, `ui_screenshot`, 1440 × 900 window at 2×)

| File | What |
|---|---|
| `3daw-default.png` | **3DAW Default**: the M1–M5 layout (taken before D122, with the workspace tabs that are now the workspace menu) |
| `arrange-session.png` | **Arrange + Session**: Live 12 topology with R18's sizes |
| `arrange-session-clip-focus.png` | ⌥3: the detail area switches to the clip editor (piano roll) and takes focus (outline) |
| `arrange-session-session-view.png` | Tab: the main area swaps to Session (placeholder, D75) |
| `arrange-session-browser-hidden.png` | ⌘⌥B hides the left column; the arrangement takes its width |
| `arrange-session-tool-float.png` | an area split off as a **tool editor** (Reverb at full size, D67; the rack shows a summary), Info **floating** over the window |
| `detached-mixer-window.png` | a mixer area **detached** into its own OS window (rendered from its region over MCP) |

**D117 (2026-12-10):** Arrange + Session now follows Jorik's Live screenshots: track headers on
the right of the lanes (name strip, I/O, mixer columns), returns then Main at the bottom, Live's
control row under a title row (the control bar area is 56 pt), a locator row, a min:sec ruler with
H / W, and the Live browser. Checklist: `docs/live-layout-target.md`. The screenshots above predate
it. Other workspaces are unchanged.

## Model

The window is a tree: `row` (side by side) and `column` (stacked) splits, `area` leaves that
show one editor, and `bar`s (fixed chrome: control bar, overview, status bar). A child is sized
in pt (`size`), as a fraction of its parent (`ratio`, what area splits create) or takes the rest
(`size = 0`); `min`/`max` clamp. Fixed children take precedence; grow children keep their
`min`. Siblings are 1 pt apart (the hairline), bars 0. Collapse: `hide` (gone, toggled by its
key) or `strip` (22 pt header strip). Editors: `arrangement`, `session`, `device_chain`,
`clip` (piano roll), `mixer`, `browser`, `info`, `overview`, `groove_pool`, `status_bar`,
`control_bar`, `tool`, `empty` (R18 registry names; `devices`, `piano_roll` … are aliases).

The arrangement, the bottom area (devices ⇄ piano roll) and the control bar keep their code
and every M5 behaviour (dividers, per-editor bottom heights, collapse to the strip, Shift+Tab,
time zoom, rack scroll …). Each is drawn into the rect of **one** area that hosts it; a second
area with the same editor shows "shown in another area — Show it here". The legacy divider
between the arrangement and the bottom area stays `area.divider.bottom`.

Floating areas live outside the tree with a window-point rect and a 20 pt header (Dock /
Window / ×). **Detached** areas get their own NSWindow (titled, resizable, any monitor) with its
own Dawn surface on the shared device (pipeline, glyph atlas and waveform buffers shared). The
view lays a detached area out in a virtual region (x = 20000 × (k + 1)); the OS window's input
is offset into that region and its draw list is the instances clipped there, moved to the origin
(rescaled when that monitor's backing scale differs). So hit testing, hover, MCP ids and
`ui_click` work unchanged in detached windows.

## Gestures (all instant, D36)

| Gesture | Effect |
|---|---|
| Drag an area's corner (three dots, top-left / top-right) **into** the area | split there (direction = the drag's main axis) |
| … **onto a neighbour** | join: the neighbour goes, the dragged area takes its space |
| Click a corner, right-click an area header, click the editor chip | area menu: editor, split, join, maximise, float, own window, close, save/reset workspace |
| Shift-drag a corner, or drag a 3DAW editor's header out of its area | float it under the pointer |
| Drag a float's header | move it; over the outer 28 % of an area it docks to that side (preview); off the window = own OS window |
| Drag a detached window's header back over the main window | dock (edge band) or float there |
| Close a detached window (red button), or **Dock** | docks back next to where it came from |
| Drag a generic divider | resize (double-click = equal halves) |
| ⌘ + wheel over a 3DAW editor | per-area zoom (0.75–2; row heights, font steps); timeline editors keep their time zoom (unchanged) |
| Workspace menu (grid button by the gear, D122), ⌘⌥← / ⌘⌥→ | switch workspace or look; Workspace ▸ Save as a new workspace saves the current one as a user preset |
| ⌘K: "Area: …", "Workspace: …" | the same operations on the area under the pointer |

## Presets

ZON files in `design/presets/` (shipped, copied into the .app by `scripts/package.sh`) and
`~/Library/Application Support/3DAW/workspaces/` (user presets). Schema = R18's
`workspace_schema.zig` (shared with R19/R20) plus optional fields: node `ratio`, `collapsed`,
`zoom`, `time_zoom`, `tool_device`; workspace `floating` (D68), `view` (header width, bottom
heights, track height, time zoom), `theme` optional. Unknown fields are ignored, so R18's
`live12.zon` loads as is.

- **3DAW Default** (`3daw-default.zon`, also built in): control bar 40, arrangement, bottom area.
- **Arrange + Session** (`arrange-session.zon`, from R18's `live12.zon`, D70 name): control bar
  30, left column 260 (browser, groove pool hidden, info 120), right column (overview 16, main
  view arrangement ⇄ session, detail 230 devices ⇄ clip, collapses to its strip), status bar 20.
  Lane height 68 (measured). Keys from the preset's `toggles`: ⌥0–⌥8 focus (⌥1 Session, ⌥2
  Arrangement, ⌥3 clip, ⌥4 devices, ⌥5 browser …), ⌘⌥B browser column, ⌘⌥O overview, ⌘⌥6
  groove pool, `?` info, Tab main view swap, Shift+Tab / F12 detail swap. A preset's keys win over
  the defaults (Tab = focus walk, Shift+Tab = collapse) only while that workspace is active.

Each open workspace keeps its own tree and sizes; switching back restores them. Prefs:
`~/Library/Application Support/3DAW/workspaces.zon` (every tab, the active one, floats, detached
windows with their screen position), written at most once a second when something changed and
at exit. Per user, never in the project, never synced.

## MCP

`ui_get_tree`: `workspace` (value: active id and label), `workspace.tab.<id>` (one per workspace
in the menu, `selected` = shown, `user`, `open`; D122: not drawn, the menu is `transport.layouts`); `area.<name>` per node (role
`split` / `area` / `toolbar`, value `{editor, size, ratio, zoom, floating, detached, hosts}`,
states `focused`, `maximized`, `collapsed`); `area.<name>.corner.{0,1}`,
`area.<a>.divider.<b>`, `area.<name>.float_header`, `area_menu.item.<k>`; editor nodes
`browser.folder.<k>`, `browser.item.<k>`, `info`, `overview`, `session`, `mixer.track.<id>`,
`area.<name>.tool`. Tools: `area_list`, `area_split`, `area_join`, `area_set` (editor, visible,
size, zoom, device, action focus/maximize/swap/toggle), `area_float` (float / detach / dock),
`area_close`, `workspace_list`, `workspace_switch`, `workspace_save`, `workspace_reset`.
`ui_screenshot` with a node id inside a detached window renders that window.

## Manual check notes (detached windows)

Checked on macOS 26.6 with the running app over MCP (port 7631, scratch HOME):
- `area_float {mode: detach}` opens a titled 3DAW window ("3DAW — Mixer") of the requested size
  (CGWindowList shows it next to the main window); `area_float {mode: dock}` closes it and the
  area is back in the tree; detaching again opens a new one.
- After quitting and relaunching, prefs reopen the detached window and the floating Info area.
- `ui_screenshot {id: "area.mixer"}` of the detached window shows the mixer drawn by its own
  surface's draw list.
- Not checked by hand (needs Jorik at the machine): dragging the OS window to a second monitor
  with a different backing scale, keyboard focus in the detached window, the red close button
  re-docking, and dragging a detached header back over the main window (covered by a unit test
  of the coordinate mapping only).

## Gaps / next

- One host per legacy editor: two arrangements or devices + piano roll side by side need the
  arrangement/bottom-area code to take a per-area state (scroll, zoom, rack). Live's stacked
  "Clip + Device" detail (⌥-click) is therefore not there yet.
- Per-area zoom scales the 3DAW editors' rows (and font step); the legacy editors and the global
  UI zoom (D35, 75–200 %) are not scaled per area.
- The preset's `theme` block is parsed and kept for the theme system (R14/D76), not applied here.
  Editor `sections` applied: arrangement `track_height` only (mixer sections, take lanes,
  header side, clip panels wait for those features).
- Browser v1 lists ⌘K's local sources (no tags/filters/collections, no preview); Info shows the
  MCP label, role, id and actions (no user info text yet); Session and groove pool are
  placeholders (D75; no groove model); the mixer is a strip view, not Live's mixer sections.
- A floating area whose editor is the arrangement or bottom area is painted in the legacy pass,
  so it can sit under a tree area that is drawn later; detached windows have no menu bar.
- Detached windows are per workspace tab: switching tabs closes them, switching back reopens them.
