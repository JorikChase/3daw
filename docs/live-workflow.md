# Live workflow: Ableton Live 12 editing and mixing in 3DAW

Branch `claude/live-workflow`, from `origin/main` 2d1d477 (2026-12-09). Goal: Jorik edits and mixes
in 3DAW the way he does in Live 12, using the same hands, in the **Classic** look with the
**Arrange + Session** layout. Clean-room (D2/D25): the behaviour comes from Live 12's manual
(Keyboard Shortcuts §42, Arrangement View, Editing). Our own code; no Live artwork.

**Status key:**

- **works**: same chord and same result as Live.
- **partial**: the result is there, but the chord, place or scope differs (see the note).
- **missing**: not in 3DAW yet.
- **differs**: works, but on purpose not like Live.
- **notes**: piano roll and Drum Rack editing belong to the `claude/playful-notes` thread. Those rows are listed here but not changed by this branch.

## What this branch adds

| Piece | Where |
|---|---|
| Arrangement edits composed of existing commands, each one undo step (also when shared). Covers split, crop, clear, delete/insert/duplicate time, duplicate, clipboard by value (cut→paste works after the source is gone), paste, nudge, fades, MIDI consolidate | `src/core/arrange.zig` |
| `Request.arrange` → appcore `Core.arrange` (grouped undo), MCP tool `arrange_edit` | `src/ui/types.zig`, `src/appcore/core.zig`, `src/mcp/{server,host}.zig`, `src/app/app.zig` |
| Arrangement UI: time selection and insert marker, multi-select, the Live clip grammar (title bar moves the clip, its body selects time), clipboard, grid ⌘1–⌘5, Follow, ⌘R / double-click inline rename, the ⇧⌘R render dialog (`src/ui/render_ui.zig`, `src/app/render_ctl.zig`), exclusive solo/arm, the Live key map | `src/ui/arrsel_ui.zig` (hooked into `view.zig`, `areas_view.zig`) |
| Tests: core (9), UI (7 + the Share/Join guard), collab convergence + per-user undo, e2e MCP cases `live_keys` and `live_arrange_edit` | `src/core/arrange.zig`, `src/ui/live_workflow_test.zig`, `src/collab/tests.zig`, `tests/e2e/cases/live_workflow.py` |

**Key map.** Every chord below is a workspace action (`arr.*`, `grid.*`, `track.*`,
`transport.*`) with Live's chord as the default (`arrsel_ui.defaults`).

- A preset's `toggles` can bind an action to another chord. That replaces the default.
- A preset can also bind a default chord to something else. The default then yields.

Defaults apply in every layout. The keys act only when the pointer is over the arrangement (or
the keyboard focus is there). The Session view, the piano roll, the device rack and an automation
point selection keep their own keys. The ⌘? overlay lists the new keys.

**Live clip grammar** (clip body selects time, the title bar moves the clip; exclusive solo/arm)
is on in the **Arrange + Session** layout. The other layouts keep 3DAW's earlier behaviour: the
whole clip moves, solo and arm toggle per track.

**No new core commands.** An arrangement edit is a sequence of existing commands in one undo
group. The CRDT schema and the existing collab fuzzers are unchanged. A dedicated collab test
checks that concurrent arrange edits converge and that undo removes one edit per user.

**Top bar: Collab and Settings (D103, D106).** Share and Join were two buttons next to each other.
They are now **one Collab button** (`transport.collab`). It shows a two-people icon; once
connected, it shows the peers' colours. It opens **one Collaborate dialog**:

- **not connected:** *Share this project* (Start sharing) and *Join a project* (paste a code, Join);
- **connected:** the code with Copy, who is here, Chat and Leave.

Next to it is a **Settings** gear (`transport.settings`). It is a dropdown that is always drawn as
a list, and it holds app-wide toggles. The first is *Right-click menus: List / Radial*, moved out of
Customize ▸ Look. More settings are one line each in `ctx_menu.buildSettings`.

- Both are icon-only, with a D96 dwell tooltip (`presence_ui.emitDwell`).
- The MCP ops (`session_share`, `session_join`, `session_leave`) and the MCP ids `dialog.share.*` / `dialog.join.*` are unchanged.
- ⌘K has *Collaborate: share this project* and *Collaborate: join a project by code*.
- The guard test checks every shipped look × layout, connected or not: exactly one Collab control and one Settings control, and no `transport.share` / `transport.join` left (`live_workflow_test.zig`).

## Inventory

### Selection

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Insert marker | click in a lane or a clip body | works | On that track only, at the snapped time. A click with no drag also moves the playhead while stopped (Live's start marker); Space plays from there and ⌘E splits there. The marker is a steady line, not a blinking one: D36 (no motion) would need its own decision for a blink. |
| Time selection | drag in empty lane space | works | Across tracks: drag up or down. Snaps to the grid; ⌘ bypasses snapping. |
| Time selection inside a clip | drag in the clip body | works | Arrange + Session layout. Other layouts move the clip (differs). |
| Extend the selection | ⇧-click / ⇧-drag | works | Extends in time and over tracks. ⇧-click on a clip covers that clip. |
| Move the selection's edge | ⇧← / ⇧→ | works | By the grid. From an insert marker this opens a range. |
| Add / drop a track | ⇧↑ / ⇧↓ | works | |
| Move the selection to the next track | ↑ / ↓ | works | The time range stays; with the loop brace selected, ↑/↓ move the loop instead. |
| Select a clip | click its title bar | works | The clip and its time span are selected. Delete, ⌘D, ⌘C act on the clip. |
| Add / remove clips | ⌘-click | works | Audio and MIDI clips, across tracks. |
| Select all | ⌘A | works | Every track, from 0 to the last clip end. In the piano roll ⌘A selects notes. |
| Select loop contents | ⌘⇧L | works | |
| Deselect | Esc, a click on empty space under the tracks | works | Esc also drops the clip selections. |

### Panel focus

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Focus a panel | click in it | works | One panel has the keys at a time: arrangement, Session, browser, detail (clip / devices), mixer. A thin accent outline marks it. The click keeps that panel's selection, and the other panels keep theirs. |
| Keys follow the focus | | works | ⌘D, ⌘C, ⌫, the arrows … act on the focused panel, wherever the pointer is. The arrows move the time selection in the arrangement and the highlight in the browser (→ opens a folder, ← closes it). An open MIDI clip in the detail view has the note keys. Before the first click, the panel under the pointer has them. |
| Focus by key | ⌥0 – ⌥8 | works | Preset keymap. |
| Arrangement ↔ Session | Tab | works | |
| Clip ↔ Device detail | ⇧Tab | works | |
| Continue from the stop point | ⇧Space | differs | ⇧Space opens the command palette (D80). Continue is ⌥Space; 3DAW's stop never rewinds, so Space also continues when no insert marker is set. |

### Loop brace, markers, punch

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Loop the selection | ⌘L | works | Sets the loop to the selection and switches it on. Without a selection, ⌘L toggles the loop. |
| Loop on/off | Loop switch | works | LOOP in the control bar. |
| Drag the loop brace | ruler | works | Body, left and right edges. |
| Start / loop start / loop end / end markers | ⌘F9 / ⌘F10 / ⌘F11 / ⌘F12 | works | At the insert marker (or the playhead). A click in the arrangement also sets the start marker, and Space plays from it, as in Live. Both markers show as triangles in the ruler. The end marker limits exports: the render dialog ends there when there is no selection or loop, and the ⌘K mixdown / stems / render end there too. |
| Nudge the loop / halve or double it | click the brace, then ← → / ↑ ↓ / ⌘↑ ⌘↓ / ⌘← ⌘→ | works | With the loop brace selected: nudge by the grid, move by its own length, double / halve, lengthen / shorten by the grid. A click elsewhere gives the arrows back to clips. |
| Punch in / out | switches | missing | |

### Editing

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Undo / redo | ⌘Z / ⇧⌘Z | works | Each arrangement edit is one step, also in a shared session (per user). |
| Cut / copy / paste | ⌘X / ⌘C / ⌘V | works | Clips or a time range, kept by value. Paste goes at the insert marker on the selected track (several tracks keep their spacing) and replaces what is there. Audio onto audio, MIDI onto MIDI. |
| Duplicate | ⌘D | works | A time range: the copy goes right after it, overwriting, and the selection moves onto the copy. Clips: copies after the selection. |
| Delete | ⌫ | works | A time range: its material, the gap stays. Clips: the clips. A single clip keeps the old path (Shuffle edit mode closes the gap). |
| Split | ⌘E | works | At the edges of the time selection, or at the insert marker. Audio keeps its warp/offset. The outer fades stay. MIDI keeps every note. |
| Consolidate | ⌘J | partial | MIDI: the clips in the range become one clip. Audio needs a render (bounce in place exists through ⌘K/MCP). |
| Consolidate time to new track | (menu) | missing | Live has no default key for it; ⌘⇧J stays Crop as in Live. |
| Deactivate clips | ⌘0 | partial | A time range splits at its edges and its MIDI clips switch off (again: on). Selected MIDI clips toggle. Audio clips have no activator yet (the status line says so). |
| Insert MIDI clip | ⌘⇧M | works | An empty MIDI clip over the selection on each selected MIDI track with no clip there. (⌥⌘M stays the mixer toggle, as in Live.) |
| Crop | ⇧⌘J | works | Keeps what is inside the selection. |
| Insert silence | ⌘I | works | Moves clips and automation on the selected tracks. |
| Delete time | ⇧⌘⌫ | works | |
| Cut / copy / paste / duplicate time | ⇧⌘X / ⇧⌘C / ⇧⌘V / ⇧⌘D | works | Paste time opens a gap on every track first. |
| Move the selection (D118) | ← / → · ↑ / ↓ | works | Live 12 manual §6.9, §42.26.1. A time selection moves its material: every clip on its tracks is cut at the range edges and the parts inside move by the grid (automation in the range goes with them); ↑/↓ move it to the track(s) above / below of the same kind. Selected clips move as they are. What the material lands on is replaced. The selection follows; one undo step per press. Nothing selected: ←/→ move the insert marker, ↑/↓ change its track. |
| Fine move / marker to edges (D118) | ⌘← ⌘→ · ⌥← ⌥→ | works | ⌘: one screen point, irrespective of the grid (§6.10); with the loop brace selected ⌘←/⌘→ still lengthen / shorten it. ⌥: the insert marker jumps to the previous / next clip edge on its tracks or locator (§6.9). |
| Stretch clips (D118) | ⇧-drag near a clip edge | works | §42.16 "Stretch Warped Clip". The clip (or every selected clip, as one block) stretches or shrinks from the dragged edge; audio is warped (Warp switches on if it was off) and its markers scaled, MIDI notes scale. Snaps to the grid, ⇧⌘ drags freely; the pointer shows the left-right arrows, the new extent is outlined with its ratio. One undo step. |
| Ignore the grid while dragging | ⌘ | works | |
| Reverse | R | works | D118: a time selection is cut at its edges and the audio inside reversed in place (Live 12 manual §6.9); a selection containing MIDI clips is not reversed (as in Live; notes reverse in the clip's note editor, §10.5.9.8). Selected audio clips (or the clip menu). A reversed copy of the sample (`<name>-R.wav`) is rendered off the UI thread, then swapped in, one undo step per clip. The window is mirrored, fades swap ends, warp markers and gain points mirror. Reversing again reuses the original sample. MCP `clip_reverse`. Web build: not available (needs the media folder). |

### Clip loop

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Loop switch per clip | Clip View Loop | works | In the clip bar of the detail view (audio) and the piano roll toolbar (MIDI, at 1180 pt wide and up), and in the clip context menu. Command `set_clip_loop` (MCP `clip_set_loop`); saved with the project, synced in shared sessions. |
| Loop start / end and position | Clip View | works | Separate from the clip's start and end: Start (the start marker), Loop and End, each − / + one beat. Audio keeps them in media frames, MIDI in content ticks. |
| Defaults | | works | New MIDI clips loop over their own length. Audio clips loop once warped (over the clip as it stands) and stop looping when unwarped. Recorded clips follow the same rules. R18 has no counts of these defaults; they follow the Live manual. |
| Extend a looped clip | drag its right edge | works | The clip repeats its loop (audio past the end of its file too). A notch in the title bar and a faint line mark each new pass. Playback, renders and exports play every pass. |
| Session clips | | differs | A Session slot still loops its whole length (its launch loop setting); its loop region is not used yet. |
| `.als` import | | partial | Looped Live clips still come in unrolled into one clip per pass, as before. |

### Right-click

| Where | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| A clip, anywhere on it | clip menu | works | Title bar, waveform or notes body, fade handles, and anything drawn on the clip (gain line, clip lanes, seams). Loop, Rename, Colour, Duplicate, Split here, Reverse / Warp (audio), Consolidate (MIDI), Delete. |
| Control-click | = right-click | works | macOS. |
| A Session slot with a clip | clip menu | works | |
| The detail view | clip menu | works | Right-click the audio clip bar, or the piano roll's toolbar: that clip's menu. In the piano roll grid, the panel menu has the clip's items under Clip ▸. |
| An empty lane | lane menu | works | Cut, Copy, Paste, Duplicate, Delete, Split, Select all, Time ▸ (Duplicate time, Delete time, Insert silence, Loop selection, Consolidate, Insert MIDI clip), Customize. Outside the selection the click first moves the insert marker there. |
| Inside a time selection | selection menu | works | The same menu, and the selection stays. Over a clip, the clip's items are under Clip ▸. |
| Empty space under the tracks | | differs | The arrangement panel menu (add tracks, fit song, Customize), D81. |

### Fades, clip gain, volume

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Clip fade handles | drag the corners | works | Double-click a handle cycles linear / equal power / S-curve (3DAW extra). |
| Create fades / crossfade | ⌥⌘F | partial | From a time selection, a clip starting in it fades in and a clip ending in it fades out. Two adjacent clips get a pair of fades, not an overlapping crossfade. Without a selection, the selected clips get short fades. |
| Delete fades | ⌥⌘⌫ | works | |
| Show fade handles for a moment | F | differs | The handles are always available. |
| Clip gain | Clip View gain | works | Shown in the clip's title bar when it is not 0 dB, and the waveform is drawn scaled by it. Edit it in the clip bar of the detail view (Gain − / +, 1 dB steps; double-click resets to 0 dB), with the gain line on clips (Edit + Mix layout, or right-click › Customize › Show) or MCP `clip_set_gain`. |
| Waveform follows the fades | | works | The waveform under a fade is drawn through the fade curve (linear, equal power or S-curve), live while a fade handle is dragged. |
| Track volume / pan | mixer, track header | works | Drag; click and type; double-click resets; ⌘C / ⌘V over it copies / pastes the value (D193). |

### Warping

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Warp on/off, warp mode | Clip View | partial | Chips on the clip bar in the device panel (`clip_bar.mode`). |
| Transpose / detune | Clip View | partial | Clip bar ± (warped clips). |
| Follow the song tempo | warped clips | works | M4 stretch. |
| Warp markers: insert / move / delete | ⌘I, drag, ⌫ in the sample editor | missing | Markers import from `.als` and work over MCP. There is no sample editor yet. |
| Stretch a warped clip | ⇧-drag in its title bar | missing | |
| Quantise audio | ⌘U | missing | MIDI quantise exists in the piano roll. |

### Grid, zoom, follow

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Narrower / wider grid | ⌘1 / ⌘2 | works | The status line names the grid (e.g. "Grid 1/8"). Drawing and snapping follow it. |
| Triplet grid | ⌘3 | works | |
| Snap on/off | ⌘4 | works | |
| Fixed / zoom-adaptive grid | ⌘5 | works | |
| Zoom | + / − / ⌘-scroll / pinch / ruler drag | works | |
| Zoom to selection | Z | works | |
| Zoom back | X | works | Back to the view before the last Z. Z zooms to the time selection first (Live), else the selected clip, else the loop. |
| Optimise height / width | H / W | works | H: every visible track fits the view height. W: the whole song across the view. |
| Follow | ⌥⇧F | works | Pages when the playhead leaves the view. A manual scroll pauses it until stop (Live). |

### Draw and automation

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Automation mode | A | works | Shows or hides every track's automation lanes. Each header's A button does one track. |
| Draw mode | B | partial | The automation pencil (D31). For notes, see the piano roll. |
| Breakpoints: add / move / curve | click, drag, ⌥-drag | works | D31, with segment shapes (S). |
| Lock envelopes | switch | partial | Envelopes move with their clips (unlocked, Live's default). There is no lock switch. |
| Delete envelope | ⌘⌫ | partial | ⌫ deletes the selected points. |

### Tracks

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Solo selected | S | works | Exclusive in Arrange + Session (Live's default). ⌘-click on a solo button adds to the others. |
| Arm selected | C | works | Exclusive in Arrange + Session. ⌘-click adds. |
| Activator (mute) | 0, F1–F8 | same | F1–F8 toggle tracks 1–8 (D115). User test: `docs/tests/f2-clash/`. |
| Fold / unfold group | U | works | Group tracks; the group lane shows its members' clips in summary, folded or open (§18.3). Folded members also leave the mixer. |
| Group / ungroup | ⌘G / ⇧⌘G | works | D121: ⌘G groups every selected track (§18.3): the group takes the topmost one's place, the others close up under it; groups nest. ⇧⌘G removes the selected group tracks, members stay one level up. A group holding a soloed track shows its Solo half lit. |
| Reorder tracks | drag title bars | works | D121 (§6.1, §18.2): drag one or several selected headers (any layout, the mixer's strip titles, Session column titles); a drop line shows where, indented into a group; onto a group's title = into it (outlined). Non-adjacent tracks close up. Near the edge the arrangement scrolls. Returns stay among returns, Main last. One undo step. User test: `docs/tests/tracks-groups/`. |
| Move non-adjacent tracks without collapsing | ⌘↑ / ⌘↓ | missing | §42.19. |
| Rename | ⌘R | same | ⌘R, or double-click a track name (D115; the render dialog is ⇧⌘R). Inline field over the name. The selected clip is renamed first, else the selected track. Tab goes on to the next track, Return commits, Esc cancels. Right-click a clip ▸ Rename too. |
| Export Audio | ⌘R / ⇧⌘R | works | D111. One sheet under the top bar (no stack of windows). It opens on the current selection: a time selection's start and length, else the loop brace when it is on, else the song start to the end marker. A selection over two or more tracks preselects Selected Tracks Only. Options: Rendered Track (Main / All Individual Tracks / Selected Tracks Only), Render Start and Length (bars.beats.sixteenths, ‹ › a beat, « » a bar), Include Return and Main Effects, Render as Loop, Convert to Mono, Normalize, Create Analysis File, Sample Rate, Encode PCM with WAV / AIFF / FLAC at 16, 24 or 32-bit float (default, D112), Dither. Encode MP3 writes an `.mp3` beside each file (or only the MP3 with Encode PCM off) with our own MPEG-1 Layer III encoder (`src/io/mp3.zig`): CBR 128–320 kbps (320 default, as in Live), 32 / 44.1 / 48 kHz (other render rates go to 44.1 or 48), joint stereo, the file name as the ID3 title. Export… opens the save window in the last folder; individual tracks land beside the chosen name as `<Name> <Track>.wav`, every return its own file, plus `<Name> Main` for All. A progress bar and Cancel show while it renders offline. The settings are saved per project (`render.json`). |
| New audio / MIDI / return track | ⌘T / ⇧⌘T / ⌥⌘T | works | |
| Delete track | ⌫ on its title bar | differs | ⌘⌫ with the track selected. |
| Freeze / unfreeze | ⌥⇧⌘F | partial | ⌘K "Freeze selected track" and MCP `track_freeze`. No key yet. |
| Colours | colour chooser | works | Right-click a track header ▸ Track colour (16), or a clip ▸ Colour. |

### Mixer

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Sends | send knobs | works | Send bars in the headers and mixer. Pre/post per send. |
| Returns | ⌥⌘R show/hide, ⌥⌘T add | works | |
| Mixer in Arrangement / Session | ⌥⌘M | works | Mixer area editor. |
| I/O section | ⌥⌘I | partial | MIDI input over ⌘K. Audio input choice is not in the UI. |
| Crossfader | ⌥⌘? | missing | |
| Track delay, performance impact | mixer sections | missing | |

### Clip context menu, record, tempo

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Clip context menu | right-click a clip | works | A list by default (D172; it was the radial, D89), the radial via Settings ▸ Right-click menus. It holds Rename, Colour (16), Duplicate, Split here, Reverse (audio), Warp on/off (audio), Consolidate (MIDI) and Delete, and selects the clip. New command `set_clip_color` (MCP `clip_set_color`, collab fuzz generator). |
| Record | F9 | works | Global record; armed tracks record. |
| Arm Arrangement recording | ⇧F9 | missing | |
| MIDI overdub | switch | missing | |
| Capture MIDI | button | missing | Session capture exists (Session → Arrangement). |
| Tap tempo | Tap button | missing | Drag the tempo field instead. |
| Metronome | O | works | A click on every beat while playing; the bar's first beat is higher. It is beat-accurate across loop wraps and never in renders or exports. On/off and level (−18 / −12 / −6 / 0 dB) are in Settings ▸ Metronome; MCP has `transport_metronome`. |
| Back to Arrangement | F10 | partial | The Session button works. F10 is not in the key enum. |

### Session view (D75: after devices, fades, takes, automation)

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Launch the selected clip / scene | ↩ | works | |
| Delete the selected clip | ⌫ | works | |
| Duplicate scene | ⌘D | works | |
| Copy a clip | ⌥-drag | works | |
| Insert scene / captured scene | ⌘I / ⇧⌘I | missing | |
| Stop clips in the track | ⌘↩ | missing | The stop buttons work. |
| Follow actions | ⇧↩ | missing | |

### Piano roll and Drum Rack (owned by `claude/playful-notes`, not changed here)

| Action | Live (macOS) | 3DAW | Note |
|---|---|---|---|
| Select all notes | ⌘A | works | |
| Copy / paste / duplicate notes | ⌘C ⌘V ⌘D | works | |
| Quantise | ⌘U | works | |
| Chop / split notes | ⌘E / hold E | notes | Split exists (⌘K). |
| Join notes | ⌘J | differs | ⌘J is legato in 3DAW (glue exists in ⌘K). |
| Move notes | arrows | works | |
| Velocity in the editor | ⌘-drag, ⌘↑↓ | notes | |
| Fold / fold to scale / highlight scale | F / G / K | notes | |
| Draw mode | B | notes | |
| Split an arrangement MIDI clip at the time selection | ⇧⌘E | notes | ⌘E in the arrangement does it. |

## How to test it (MCP)

```sh
zig build test-core && zig build test-ui                      # arrange core + UI flows
zig build test-collab                                         # convergence, per-user undo
python3 -I tests/e2e/run.py --only live_keys,live_arrange_edit,live_selection,live_clip_loop  # real app over MCP (windowed)
```

MCP tool `arrange_edit {op, tracks, start, end, clips, delta, track, at}`:

- ops: split, crop, clear, delete_time, insert_silence, duplicate_time, duplicate, paste_range, nudge, fades, delete_fades, consolidate, deactivate, insert_midi_clip;
- each call is one undo step;
- the result gives `count` and the range to select next.

`ui_get_tree` has an `arrangement.selection` node holding the time selection, its tracks, the
selected clips, the clipboard size and the grid.

Screenshots of the live-selection pass (from the `live_selection` e2e case) are in
`docs/ux/live-selection/`: the insert marker, a split at it, a time selection over two tracks before
and after ⌘D, clip gain on a clip, fades shaping the waveform (case `live_selection`), a looped MIDI clip
extended to four passes, the clip menu from a right-click on the waveform, and the lane menu (case
`live_clip_loop`).

## Manual test script for Jorik (about 30 steps, 15 minutes)

Launch with `zig-out/bin/3daw --no-plugin-scan`. Pick **Arrange + Session** in the workspace tabs
and the Classic look. Keep Live open next to it if you want to compare.

**Set up**

1. Drop two of your WAV stems onto the arrangement. Each lands on its own track. Drop a MIDI file too.
2. Press ⌘T, ⇧⌘T and ⌥⌘T: you get a new audio track, a MIDI track and a return.

**Select and split**

3. Click in empty lane space. The insert marker appears and the playhead jumps there. Press Space: playback starts from the marker. Press Space again to stop.
4. Drag in the body (lower part) of a clip from bar 2 to bar 4. A time selection appears; the clip does not move.
5. Drag a clip by its title bar. It moves, snapping to the grid. Hold ⌘ while dragging: it moves freely.
6. Select time across both stems: drag down over the second track. Press ⌘E. Both clips split at both edges.
7. ⌘Z: the split goes away in one step. ⇧⌘Z brings it back.

**Copy, paste, duplicate**

8. With the time selection still there, press ⌘D. A copy appears right after it and the selection moves onto it. Press ⌘D again to make a 3-bar chain.
9. Click a clip's title bar, ⌘C. Click in an empty spot further right, ⌘V. The copy lands at that point.
10. ⌘X a clip, click somewhere else, ⌘V. It moves there (cut is kept by value).
11. ⌘-click two clips on different tracks. Press → twice: both nudge by the grid. Press ←.
12. With those two still selected, press ⌫. Both are gone.

**Time edits**

13. Select bars 5–6 over all tracks (drag, then ⇧-click on the bottom track). Press ⌘I: two empty bars open and everything after them moves right.
14. ⇧⌘⌫ on the same selection: the gap closes again.
15. Select bars 1–2, then ⇧⌘D: the two bars are duplicated in time and the rest of the song is pushed right.
16. ⇧⌘J on a selection inside one clip: only that part of the clip stays.
17. On the MIDI track, split a clip with ⌘E. Select over both pieces and press ⌘J: they become one clip again with every note.

**Insert marker, selection keys, focus (live-selection pass)**

17a. Click inside a clip body on one track. A steady line marks the insert marker on that track only. Press ⌘E: only that clip splits, at the marker. ⌘Z.
17b. Click in a clip body at bar 2, then press Space: playback starts at bar 2. Press Space to stop.
17c. Drag from bar 2 on track 1 down to bar 3 on track 2. Press ⇧→ twice: the end grows by two grid steps. ⇧← once. ⇧↓: a third track joins. ↑: the selection moves up a track. Press ⌘D: both tracks get the copy and the selection moves onto it.
17d. Click in the browser. Its outline lights up and the arrangement selection stays. Press ↓ / ↑: the highlight moves; → opens a folder. Press ⌘D: nothing happens in the arrangement. Click empty space under the tracks: the arrangement has the keys again. Press Esc: the selection is gone.
17e. On a MIDI track, select a bar and press ⌘0: that part of the clip is split off and switched off. Select an empty bar on a MIDI track and press ⌘⇧M: an empty MIDI clip appears.
17f. Click a clip's title bar. In the detail view's clip bar, press Gain − a few times. The clip's title shows the dB and its waveform shrinks. Double-click − or +: back to 0 dB.
17g. Drag a clip's fade-in handle (top-left corner) to the right. The waveform under the fade follows the curve while you drag. Double-click the handle: the curve changes and so does the waveform.

**Clip loop and right-click**

17h. Make a MIDI track, double-click a lane for a clip and draw a few notes. Drag the clip's right edge out by a few bars: the notes repeat, with a notch in the title bar at each new pass. Play it.
17i. Right-click the clip's notes body: the clip menu opens. Choose Loop: the clip stops repeating (the extra length is now silent). Choose Loop again.
17j. Open the clip in the piano roll (a wide window). In its toolbar press End + twice: the loop grows by two beats, and so do the passes in the arrangement. Press Start + once: playback starts a beat later in the clip, the loop stays.
17k. Right-click an audio clip's waveform and choose Warp. Its loop is now on (Live's default for warped audio). Drag its right edge past the end of the file: the clip repeats.
17l. Control-click (or right-click) an empty part of a lane: Live's lane menu, with the insert marker moved there. Select two bars, right-click inside the selection, choose Time ▸ Duplicate time. Press Tab for the Session view and right-click a slot with a clip: its clip menu.

**Fades and loop**

18. Select from 1 beat before to 1 beat after the boundary of two neighbouring clips. Press ⌥⌘F: one clip fades out and the other fades in.
19. Select a clip, ⌥⌘⌫: its fades are gone. Drag a fade handle at the clip's top corner. Double-click the handle to change the curve.
20. Select 4 bars and press ⌘L. The loop takes the selection and switches on; play it. Press ⌘L with no selection: the loop toggles off.

**Grid, zoom, follow**

21. ⌘1, ⌘1: the grid gets finer (the status line names it). ⌘2 makes it coarser, ⌘3 makes it triplet, ⌘4 turns snapping off, ⌘5 fixes it. Zoom with + and −: a fixed grid stays put.
22. Play a long section: the view pages along (Follow). Scroll by hand: following pauses until you stop. ⌥⇧F turns Follow off and on.

**Tracks**

23. Click the solo button on track 1, then on track 2: only track 2 is soloed (exclusive). ⌘-click track 1's solo: both are soloed.
24. Select a track and press S, C and 0: solo, arm and activator. Press F1 and F3: tracks 1 and 3 switch off and on.
25. Select a track and press ⌘R (or double-click its name). Type a name and press Tab: the next track's name opens; type it and press Return. Click a clip title, ⌘R, rename the clip. Drag a time selection over two tracks and press ⇧⌘R: the Export Audio sheet shows that start and length with Selected Tracks Only; press Export… and pick a folder.
26. Select a track and press ⌘G: it goes into a new group. U folds and unfolds it. ⇧⌘G takes a track out again.
27. Press A: every track's automation lanes open. Draw a few points on a volume lane, press A again.

**Mix, record, wrap up**

28. Drag a send bar toward the return, put a device on the return, and listen.
29. Arm a track (C), press F9, play a few bars, press F9 again. A take lands as one undo step.
30. Press O and play: the metronome clicks (Settings ▸ Metronome sets the level). Right-click a clip: try Colour, Split here, Reverse (R) and Warp. Click the loop brace and press ↑, ⌘↑ and ⌘↓. Press Z on a selection, then X, then W and H.
31. Press ⌘?. The help overlay lists these keys. Anything that felt different from Live, report with the Report action (D97), naming the step number.

Known not there yet (pressing them says so, or nothing happens):

- punch;
- tap tempo;
- capture MIDI;
- the crossfader;
- warp-marker editing in a sample editor.
