# Live layout target (D117)

Jorik, 2026-12-10: "these ableton layouts in each of the captured images should be honored … and also main at the bottom". This file is the checklist for the **Arrange + Session** workspace. Jorik's screenshots are kept outside the repo, in `~/Desktop/code/3DAW-refs/live-layout-2026-12-10/`: they are reference only and are never committed. Live's behaviour comes from its manual (clean-room).

Status key: **todo**, **partial**, **done**. Update a row when a thread changes it.

## 1. Control bar (top, one row)

| Item, left to right | Status |
|---|---|
| Link toggle · Tap · tempo field · tempo nudge down/up · time signature (4 / 4) · metronome with its menu · global quantize (1 Bar ▾) | **partial**: all drawn in Live's order and working (signature and quantize menus, metronome on/off + count-in and level menu); Link is a switch with no Link session behind it yet; Nudge moves the song position by a 32nd note instead of bending the tempo |
| Key and scale picker: key ▾ and scale ▾, with the scale-awareness badge on its left | **done** (drives the piano roll's root and scale; the badge toggles scale awareness) |
| Follow (the orange "→" left of the position; Live 12's Follow switch, not Arrangement Record, which is the ● after Stop) | **done** |
| Song position (bars. beats. sixteenths) | **done** |
| Play · Stop · Record | done |
| MIDI Arrangement Overdub (+) · Automation Arm · Back to Arrangement (←) · Capture MIDI · Session Record (○) | **partial**: all present and wired (Session Record records into the armed track's first empty slot); Overdub is a switch the recorder does not read yet |
| Loop start position · Punch-In · Loop switch · Punch-Out · loop length | **done** (start / length fields drag by bars, ⇧ by beats; double-click the length = 4 bars) |
| Project name centred above the bar | **done** (a title row over the control row; D122: no workspace tabs share it, they are in the workspace menu by the gear) |

## 2. Arrangement, top to bottom

| Item | Status |
|---|---|
| Song **overview** strip: the whole song in miniature with the visible region outlined; click or drag to scroll | **done** (editors_ui overview) |
| Bar ruler (1, 9, 17 …) with the loop brace and the start and end markers | **done** |
| **Locator** row: named locators as triangles with labels; "Set" button and previous/next locator arrows (← →) at the right end | **done**: project data (`Project.locators`, `locator_*` MCP tools), saved in project.json, synced in collab, read from and written to .als; click jumps, drag moves, double-click renames, Delete removes, Set adds at the playhead or deletes the one there, double-click the empty row adds one |
| Track lanes with coloured clips, waveforms in the clip colour, clip names in the title bar | partial (unchanged by D117; the view mode decides the waveform colour) |
| Return tracks below the regular tracks | **done** |
| **Main** at the very bottom, always | **done** (docked with the returns; stays on screen with any number of tracks) |
| Time ruler in minutes:seconds (0:00, 0:20 …) along the bottom edge | **done** (click locates) |
| Bottom-right: grid readout (2/1), the **H** and **W** zoom buttons (fit height / fit width), arrangement zoom (1.00x) | **done** (the I/O · S · R · M view switches sit there too) |

## 3. Track headers: on the right of the lanes

Each track's header sits to the right of its lane, in three columns:

| Column | Contents | Status |
|---|---|---|
| Name strip | The whole strip is in the track colour: fold triangle, track name, group/menu handle | **done** (the A / T toggles sit at its right end) |
| I/O | Audio/MIDI From (Ext. In ▾) · input channel (1 ▾) · Monitor In / Auto / Off · Audio To (output ▾) | **done**: MIDI input port and channel, audio input channel, Monitor (new `Track.monitor`; the engine plays MIDI input through the instrument for In, while armed for Auto, never for Off), output = Main or a group. Audio input monitoring is not in the engine yet |
| Mixer | Track number and volume field · Solo (S) · Arm (●) · pan field (0 / C) · one send field per return (−∞) | **done** |

- Return tracks show their letter (A, B) in the number field, plus S and a Post/Pre toggle. **done** (Post/Pre sets every send into that return)
- **Main** shows the cue output and the main output ("1/2 ▾" twice), main volume and pan, and the main meter on the far right. **done** (the main output picks the device's output pair; the cue bus is not in 3DAW yet, so the cue output follows Main)

## 4. Browser (left)

| Item | Status |
|---|---|
| Back and forward arrows · search field (⌘F) · filter toggle · view menu | **done** (typed search filters by name, Esc clears) |
| Collections: Favorites, coloured tags (Blue …) | **partial**: tagging works (footer Add…), tags last for the session only |
| Library: All, Sounds, Drums, Instruments, Audio Effects, MIDI Effects, Modulators, Plug-Ins, Clips, Samples, Grooves, Tunings, Templates. Max for Live is Live-only, so 3DAW shows its own panel SDK here instead | **partial**: every entry (Panels in place of Max for Live); Instruments, Audio Effects, Plug-Ins, Clips, Samples, Drums list items; Sounds, MIDI Effects, Grooves, Tunings, Templates have no source yet and say so; no per-category icons yet |
| Places: Packs, User Library, Current Project, user folders, Add Folder… | **partial**: entries present; Current Project lists its tracks and clips; Add Folder… is not wired yet |
| Content filter chips: Device, Groove, Image, MIDI Clip, MIDI File, MIDI Tool, Preset, Sample, Set, Tuning, Video | **done** (they wrap with the browser's width) |
| Name column: a tree with expand arrows, sortable, and a "…" column menu | **partial**: "All" is a tree of category folders; ▲/▼ sorts; "…" only reports the columns (Name is the only one) |
| Footer: tags of the selected item (Add…), the preview toggle, "1 item selected" | **done** (preview plays a selected sample) |

## 5. Rules

- Honour each screenshot's layout as it is shown. If a 3DAW feature has no equivalent in Live, it goes where Live would put the closest thing, never in place of a Live element.
- **Main stays at the bottom** of the arrangement, below the returns, in every zoom and fold state.
- The Clip View (D-series, the clip-view thread) owns the bottom detail area. This layout must leave it intact.

## Where it lives (D117 thread, 2026-12-10)

`src/ui/live_ui.zig` (control row, locators, bottom strip, I/O column, dropdown menus),
`src/ui/live_hdr_ui.zig` (right-hand headers, dock), `src/ui/live_browser_ui.zig` (browser),
`Layout.fromAreasLive` / `Layout.hdr_right` in `src/ui/view.zig`. Model: `Project.locators`,
`Track.monitor`, `set_signature`. Tests: `src/ui/live_layout2_test.zig`; user test:
`scripts/usertest_live_layout2.py` → `docs/tests/live-layout-2/`.
