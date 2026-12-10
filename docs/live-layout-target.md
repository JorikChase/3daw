# Live layout target (D117)

Jorik, 2026-12-10: "these ableton layouts in each of the captured images should be honored … and also main at the bottom". This file is the checklist for the **Arrange + Session** workspace. Jorik's screenshots are kept outside the repo, in `~/Desktop/code/3DAW-refs/live-layout-2026-12-10/`: they are reference only and are never committed. Live's behaviour comes from its manual (clean-room).

Status key: **todo**, **partial**, **done**. Update a row when a thread changes it.

## 1. Control bar (top, one row)

| Item, left to right | Status |
|---|---|
| Link toggle · Tap · tempo field · tempo nudge down/up · time signature (4 / 4) · metronome with its menu · global quantize (1 Bar ▾) | todo |
| Key and scale picker: key ▾ and scale ▾, with the scale-awareness badge on its left | todo |
| Arrangement Record (the red "→" button) | todo |
| Song position (bars. beats. sixteenths) | partial |
| Play · Stop · Record | done |
| MIDI Arrangement Overdub (+) · Automation Arm · Back to Arrangement (←) · Capture MIDI · Session Record (○) | partial |
| Loop start position · Punch-In · Loop switch · Punch-Out · loop length | partial |
| Project name centred above the bar | todo |

## 2. Arrangement, top to bottom

| Item | Status |
|---|---|
| Song **overview** strip: the whole song in miniature with the visible region outlined; click or drag to scroll | todo |
| Bar ruler (1, 9, 17 …) with the loop brace and the start and end markers | partial |
| **Locator** row: named locators (intro, verse 1, hook, …) as triangles with labels; "Set" button and previous/next locator arrows (← →) at the right end | todo |
| Track lanes with coloured clips, waveforms in the clip colour, clip names in the title bar | partial |
| Return tracks (A Reverb, B Delay) below the regular tracks | partial |
| **Main** at the very bottom, always | partial |
| Time ruler in minutes:seconds (0:00, 0:20 …) along the bottom edge | todo |
| Bottom-right: grid readout (2/1), the **H** and **W** zoom buttons (fit height / fit width), arrangement zoom (1.00x) | todo |

## 3. Track headers: on the right of the lanes

Each track's header sits to the right of its lane, in three columns:

| Column | Contents | Status |
|---|---|---|
| Name strip | The whole strip is in the track colour: fold triangle, track name, group/menu handle | todo |
| I/O | Audio/MIDI From (Ext. In ▾) · input channel (1 ▾) · Monitor In / Auto / Off · Audio To (output ▾) | partial |
| Mixer | Track number and volume field · Solo (S) · Arm (●) · pan field (0 / C) · one send field per return (−∞) | partial |

- Return tracks show their letter (A, B) in the number field, plus S and a Post/Pre toggle.
- **Main** shows the cue output and the main output ("1/2 ▾" twice), main volume and pan, and the main meter on the far right.

## 4. Browser (left)

| Item | Status |
|---|---|
| Back and forward arrows · search field (⌘F) · filter toggle · view menu | partial |
| Collections: Favorites, coloured tags (Blue …) | todo |
| Library: All, Sounds, Drums, Instruments, Audio Effects, MIDI Effects, Modulators, Plug-Ins, Clips, Samples, Grooves, Tunings, Templates. Max for Live is Live-only, so 3DAW shows its own panel SDK here instead | todo |
| Places: Packs, User Library, Current Project, user folders, Add Folder… | todo |
| Content filter chips: Device, Groove, Image, MIDI Clip, MIDI File, MIDI Tool, Preset, Sample, Set, Tuning, Video | todo |
| Name column: a tree with expand arrows, sortable, and a "…" column menu | todo |
| Footer: tags of the selected item (Add…), the preview toggle, "1 item selected" | todo |

## 5. Rules

- Honour each screenshot's layout as it is shown. If a 3DAW feature has no equivalent in Live, it goes where Live would put the closest thing, never in place of a Live element.
- **Main stays at the bottom** of the arrangement, below the returns, in every zoom and fold state.
- The Clip View (D-series, the clip-view thread) owns the bottom detail area. This layout must leave it intact.
