# UX review, December 2026: the workflows behind the D166 guides

Written while writing the four guides (`design/guides/`) by walking each workflow in a fresh
3DAW (offscreen, 1440 × 900, the default Arrange + Session workspace in Classic, D122), then
again by script (`scripts/usertest_help_guides.py` → `docs/tests/help-guides/`). Every step
of every guide was done three ways: by hand, skipped, and with Show me.

Each finding says what happened, what was fixed here, or what needs Jorik's call.

## Fixed here

| # | Workflow | What happened | Fix |
|---|---|---|---|
| F1 | Beat | **A track you add is not selected.** After **+ MIDI** (or + Track, ⌘T, the menus), double-clicking a kit in the browser answered "Select a track first". Live selects the new track. | `View.edit(.add_track)` remembers the highest track id; the first newer track that arrives is selected (`View.new_track_after`). Collab peers' tracks are not taken, except one that lands in the same frame. |
| F2 | Beat | **⇧⌘M (Insert MIDI Clip) left the Clip View empty** ("Double-click a MIDI clip to edit it"). Live opens the new clip. | arrsel's `insert_midi_clip` remembers the highest MIDI clip id; the new clip opens in the Clip View (`piano.open`) when it arrives. |
| F3 | Audio | **The first track of a new set was called "Track 3"** (Main and the MIDI track counted). | "Track N" counts only normal and group tracks, as Live numbers them: the first audio track in a new set is "Track 1" (after a MIDI track: "Track 2"). |
| F4 | All | **No way to start learning from inside the app.** The ⌘? overlay lists keys but no workflow. | D166: the ? button, the guides, Report a problem in the same menu. |
| F5 | Report | **The ? button's glyph was a faint, small "?"** next to the bold gear and grid icons (Jorik, 2026-12-13). | A bold ? drawn in 3.5 pt strokes that fills the button like the gear and grid do. |
| F6 | Guides | A guide step could advance in the middle of a drag (the selection changed on the first move), and the rest of the drag landed on the next step. | Steps advance only once the gesture is released and Show me has finished. |

## Needs Jorik's call

| # | Workflow | Finding | Suggestion |
|---|---|---|---|
| J1 | Beat | **The piano roll on a kit track opens on keys that play nothing.** On a Sampler Rack track the note editor shows G#2 and up; the kit's pads are C1–B1, so the first notes a user draws are silent and the rows have no pad names. **Fold** only folds to rows that already have notes. The step sequencer (**Steps**) has the pad names, which is why the guide uses it. Live shows a Drum Rack clip with one row per pad, named. | Open a kit track's clip folded to its pads, with pad names on the keys, and scroll to C1. Medium change in `piano_ui` (fold source: the rack's pads). |
| J2 | Save a Copy | **Save, Save As and Save a Copy are only in the ⇧Space palette** (and ⌘S). There is no File menu, and the top bar has no entry for them. Live has File ▸ Save a Copy. | A small File menu (D112: a menu, not a window), say left of Collab or inside the workspace menu: New, Open, Save, Save As, Save a Copy, Export Audio, Export .als. Or add them to the ? menu's neighbour, Workspaces. Needs a placement decision. |
| J3 | Sharing | **"Leave" is the host's way to stop sharing.** For the person who started sharing, "Leave" reads as leaving someone else's session. | "Stop sharing" for the host, "Leave" for a guest. One-line change once agreed. |
| J4 | Status | **Status messages stay after they stop being true.** "Select a track first" stayed in the status line after a track was selected and the kit had loaded. | Clear a hint like this one when the selection changes, or give hints a lifetime (a few seconds, D36: no fade, just gone). |
| J5 | Specimen | **The Organism and the Lab need a selected instrument track, but say so only after a click.** In a new set, Grow breeds a demo; the Lab's **Add a Specimen** then answers "Select a MIDI track first". | Disable Add a Specimen (with the reason in its tooltip) when no MIDI track is selected, or let it create a MIDI track with the Specimen. Leave to the Specimen redesign thread (D164/D165). |
| J6 | Workflow presets | **D160's presets (Production, Mixing, Mastering, Sound design, Recording, Editing) are not in the workspace menu yet**; the menu has Arrange + Session, 3DAW Default, 3MAGIC, Alien Studio, Edit + Mix, Patterns + Playlist. The Specimen guide therefore goes through Alien Studio. | When D160 lands, point the Specimen guide at the Sound design preset (one `.target` / `.show` line). |
| J7 | Beat | **No shipped audio samples.** The browser's Samples place is empty in a new install; the factory drum sounds exist only inside the kits. "Record or drop audio" therefore needs the user's own file or a microphone. | Ship a few CC0 loops / one-shots (clean-room, ours) in Samples so the audio part of the default workflow works out of the box. |
| J8 | Arrange | **Double-clicking an empty MIDI lane makes a one-grid-step clip** (D151/D154 work). Live does nothing there in the Arrangement (it uses ⇧⌘M on a selection), so a stray double-click leaves tiny clips. | Keep (it is quick) or match Live. Low priority. |

## Notes from the walk (no change needed)

- **Track headers in the Live layout:** the centre of a header is the I/O column (Monitor In),
  so a click "on the header" there does not select the track; the name does. Same as Live.
- **Recording** in a new set: arm + Record + Stop gives a take clip where playback last stopped
  (Stop keeps the position, as Live's first Stop does).
- **⌥-drag** of a clip's title bar copies it (D154); the body of a clip selects time (Live).
- **Render selected area, per track:** select time across the tracks, ⇧⌘R, Time Selection,
  Selected Tracks Only (or All Individual Tracks), Export. The dialog keeps the selection.
- **Collab** runs fine loopback-only in tests (`TDAW_COLLAB_NETWORK=local`). "Copy code" writes the
  real clipboard; tests set `TDAW_NO_CLIPBOARD=1` (new) so they never touch it.

## The guides

| Guide | Steps | Covers |
|---|---|---|
| Make a track: beat to render (`default`) | 27 | + MIDI, a kit, a 2-bar clip (⇧⌘M), Steps, the pattern library, play / stop, + Track, arm, record, stop, select the beat, ⌘L loop, → range move, ⌥-drag copy, volume / pan / Width, select an area, ⇧⌘R, Time Selection, per-track files, Export |
| Grow a sound: Specimen and Alchemy (`specimen`) | 8 | the workspace menu, Alien Studio, Grow, pick, Keep, ⌥⌘Y to the Specimen Lab, Add a Specimen, back (stable ids only: `organism.act.*`, `organism.specimen.*`, `lab`, `lab.add`) |
| Share, collaborate, save a copy (`share`) | 9 | Collaborate, Start sharing, Copy code, close, Leave, Save a copy (⇧Space), History (⇧⌘H) |
| Report a problem (`report`) | 8 | ?, Report a problem…, the description, panel / window / no screenshot, Send, close, right-click ▸ Report an issue… |
