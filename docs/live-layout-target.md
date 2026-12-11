# Live layout target (D117)

Jorik, 2026-12-10: "these ableton layouts in each of the captured images should be honored … and also main at the bottom". This file is the checklist for the **Arrange + Session** workspace. Jorik's screenshots are kept outside the repo, in `~/Desktop/code/3DAW-refs/live-layout-2026-12-10/`: they are reference only and are never committed. Live's behaviour comes from its manual (clean-room).

Status key: **todo**, **partial**, **done**. Update a row when a thread changes it.

## 1. Control bar (top, one row)

| Item, left to right | Status |
|---|---|
| Link toggle · Tap · tempo field · tempo nudge down/up · time signature (4 / 4) · metronome with its menu · global quantize (1 Bar ▾) | **done** except the Link session (see below): all drawn in Live's order and working (signature and quantize menus, metronome on/off + count-in and level menu). Nudge Down / Up bend the tempo 5 % while held (the engine plays the song slower / faster, the tempo field and the project tempo stay; release goes back exactly; MCP `transport_nudge`). **Link cannot be done:** Ableton Link is Ableton's own network protocol and SDK; Live's manual says what Link does but not its protocol, so a clean-room peer is impossible, and the SDK may not be downloaded. The switch stays and says so; the tempo stays local |
| Key and scale picker: key ▾ and scale ▾, with the scale-awareness badge on its left | **done** (drives the piano roll's root and scale; the badge toggles scale awareness) |
| Follow (the orange "→" left of the position; Live 12's Follow switch, not Arrangement Record, which is the ● after Stop) | **done** |
| Song position (bars. beats. sixteenths) | **done** |
| Play · Stop · Record | done |
| MIDI Arrangement Overdub (+) · Automation Arm · Back to Arrangement (←) · Capture MIDI · Session Record (○) | **done**: Overdub is the recorder's switch (appcore `Core.overdub`, MCP `transport_overdub`): on, a recorded MIDI take merges into the arrangement clip under it (notes past it get a clip of their own); off, the take lays its own clip. Automation Arm arms automation recording. Back to Arrangement lights while any track plays the session and returns them all. Capture MIDI as before. Session Record (MCP `session_record`) records every armed track into the selected scene, or the next scene down whose slots are all free, or a new scene; the second press ends on the next quantisation line and the new clips play on |
| Loop start position · Punch-In · Loop switch · Punch-Out · loop length | **done** (start / length fields drag by bars, ⇧ by beats; double-click the length = 4 bars) |
| Project name centred above the bar | **done** (a title row over the control row; D122: no workspace tabs share it, they are in the workspace menu by the gear) |

## 2. Arrangement, top to bottom

| Item | Status |
|---|---|
| Song **overview** strip: the whole song in miniature with the visible region outlined; click or drag to scroll | **done** (editors_ui overview) |
| Bar ruler (1, 9, 17 …) with the loop brace and the start and end markers | **done** |
| **Locator** row: named locators as triangles with labels; "Set" button and previous/next locator arrows (← →) at the right end | **done**: project data (`Project.locators`, `locator_*` MCP tools), saved in project.json, synced in collab, read from and written to .als; click jumps, drag moves, double-click renames, Delete removes, Set adds at the playhead or deletes the one there, double-click the empty row adds one |
| Track lanes with coloured clips, waveforms in the clip colour, clip names in the title bar | **done**: this workspace has its own view mode (`live_ui.State.view_mode`, default clip colour, V cycles it); track and clip overrides still win, and the project-wide mode of the other workspaces is left alone |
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
| Collections: Favorites, coloured tags (Blue …) | **done**: Favorites plus Orange, Yellow, Green, Blue, Purple, Gray (Favorites and Blue always shown, the others once used); keys 1–7 tag the selected item (again: untag), 0 clears; footer Add… opens the same list. Works on devices, plug-ins, presets, samples, clips and Places files (named by section + title, files by path). Saved per user in `<prefs>/browser.zon` (with the Places folders and the columns), so they come back on the next launch |
| Library: All, Sounds, Drums, Instruments, Audio Effects, MIDI Effects, Modulators, Plug-Ins, Clips, Samples, Grooves, Tunings, Templates. Max for Live is Live-only, so 3DAW shows its own panel SDK here instead | **done** for everything 3DAW has: each entry has its icon; Sounds lists the instrument presets (factory and user; double-click loads the preset, adding its instrument when the track has none), Instruments lists Sampler, Drum Sampler and Specimen besides instrument plug-ins, Drums includes the kit presets. **Cannot be filled:** MIDI Effects, Grooves, Tunings and Templates have no 3DAW model (no MIDI effect devices, no groove pool, no tuning files, no set templates); each says so |
| Places: Packs, User Library, Current Project, user folders, Add Folder… | **done**: Add Folder… asks for a folder (open panel), the app indexes it (`src/app/places_ctl.zig`: files and subfolders with size and date, hidden ones skipped) and it appears under Places as a tree; files load with a double-click or a drag (audio, MIDI; .als / .aaf open), WAV files preview; right-click ▸ Remove from Sidebar / Index Again. Packs stays empty: 3DAW has no pack format |
| Content filter chips: Device, Groove, Image, MIDI Clip, MIDI File, MIDI Tool, Preset, Sample, Set, Tuning, Video | **done** (they wrap with the browser's width) |
| Name column: a tree with expand arrows, sortable, and a "…" column menu | **done**: "All" is a tree of category folders, a Place is its folder tree (subfolders open with their triangles, → / ← too); the "…" menu shows or hides Type, Date Modified and Size next to Name; a click on a column header sorts by it (again: descending), folders first |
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

Leftovers thread (2026-12-11): Nudge = `Engine.tempo_scale` (a held nudge bends the published
graph's tempo), Overdub and Session Record in appcore (`Core.overdub`, `session.sessionRecord`),
the workspace view mode `live_ui.State.view_mode`; browser collections, Places and columns in
`live_browser_ui.zig` (saved in `<prefs>/browser.zon`), Places indexing in
`src/app/places_ctl.zig`, Sounds / instruments in `src/app/palette.zig`. Tests:
`src/ui/live_layout_leftovers_test.zig`; user test `scripts/usertest_layout_leftovers.py` →
`docs/tests/layout-leftovers/` (with a relaunch on the same prefs folder).
