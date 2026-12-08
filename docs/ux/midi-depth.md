# Piano roll and MIDI editing depth

Branch `claude/midi-depth` from origin/main (2026-12-08). Clean-room (D2/D6): Live 12 / FL Studio
are references for **workflow and feature set only**; drawing, names and layout are ours.
Builds on docs/m4/midi.md (A13–A20) and docs/m5/midi2.md (batch note commands, quantise, legato,
copy/paste, audition, step sequencer A53). Every edit is a `core.Command` (one undo step, one
shared-session op); core additions sit in the `// ---- MIDI depth` block of `src/core/project.zig`.

## What already existed (main @ 75d9d14)
Scale highlight + lock, chord stamp, ghost notes and other tracks' notes, velocity lane, batch
add/edit/remove, quantise (grid + strength), legato, ⌘A/C/V/D/U/J, audition, step sequencer on any
MIDI clip (`pattern_ui.zig`, Patterns + Playlist preset).

## Plan
| area | what | model / command |
|---|---|---|
| Scale + key | highlight (exists) + **fold**: rows show only in-scale keys (scale set) or only the keys the clip uses (no scale); key + scale chips, ⌘K "scale D dorian" | UI only (row table) |
| Note tools | quantise **with swing**; **humanise** (timing, velocity; seeded, deterministic); **legato** (exists); **glue** (same-key notes that touch/overlap become one); **split** at a tick or **chop** every N ticks; **strum** (chord notes offset by a step, up/down); **arpeggiate** (chord → up/down/up-down/played order at a rate, gate) | `quantize_notes.swing`, `humanize_notes`, `glue_notes`, `split_notes`, `strum_notes`, `arpeggiate_notes` |
| Lanes | lane strip under the grid, picked per piano roll: **Velocity**, **Release** (note-off velocity), MPE **Pitch / Pressure / Slide** per-note curves, **CC** lanes (mod wheel 1, expression 11, sustain 64, CC74, any 0–127) that **are automation lanes** of the track (`ParamAddr{track, midi_cc(n)}`), so they also show in the arrangement and are sent to the instrument as MIDI CC | `Note.release`, `Note.pitch/pressure_curve/slide_curve` (≤ 8 points each, packed), `set_note_curve`, `edit_notes` optional release/expression fields; CC = existing automation commands |
| Ghost notes | other clips of the same track (outlines) and other MIDI tracks (tinted), toggles (exist) | — |
| Step sequencer | exists in Patterns + Playlist; reachable from the piano roll in every preset ("Steps" chip switches the area to it and back) | — |
| Keyboard | full keyboard editing (table below) | — |
| Looks | every new element drawn from tokens + `t.look` (Classic … 3die); screenshots in Classic and 3die | — |

## Keyboard (piano roll focused, i.e. open in an area)
| keys | action |
|---|---|
| ← / → | nudge selection by the grid; ⇧ = 1/4 grid |
| ↑ / ↓ | transpose a semitone; ⇧ = octave; with a scale: next scale degree |
| ⌥ ← / ⌥ → | shorten / lengthen by the grid |
| ⌥ ↑ / ⌥ ↓ | velocity ± 8 |
| Tab / ⇧Tab | select the next / previous note in time |
| B | toggle Draw / Select tool |
| F | fold on/off |
| 0 | mute / unmute selected notes |
| ⌘E | split selected notes at the playhead (inside the clip), else in half |
| ⌘G | glue selected |
| ⌘U / ⇧⌘U | quantise / quantise with the piano roll's swing |
| ⌘H | humanise selected |
| ⌘J | legato |
| ⌘R | strum selected chords (step 1/32, up) |
| ⌘1 / ⌘2 | grid finer / coarser |
| Esc | clear selection |
| existing | Delete, ⌘A, ⌘C, ⌘V, ⌘D |

## Status
(kept current below)

### Done (2026-12-08)
- **Core** (`f43a7e2`): `Note.release`, `Note.pitch_curve / pressure_curve / slide_curve`
  (`ExprCurve`: ≤ 8 points, 4 bytes each; project file writes `[[t, v], …]`; collab carries one
  33-byte value per curve under the existing `Rule::Bytes`, no libcollab change); commands
  `humanize_notes`, `glue_notes`, `split_notes`, `strum_notes`, `arpeggiate_notes`,
  `set_note_curve`, `set_notes_mute`; `quantize_notes.swing`; `edit_notes` optional
  release/bend/pressure/timbre; `params.midiCc(n)` on any track. Two-peer fuzz covers every new
  variant (175 → 205 rounds). MCP: `notes_humanize|glue|split|strum|arpeggiate|set_mute`,
  `note_set_curve`.
- **Engine** (`1e09b74`): note-offs carry release velocity; curves sampled on a 64-sample song
  grid (same events for any block size); CC lanes (automation of `midiCc(n)`) go to the instrument
  as MIDI CC on the automation grid when the 7-bit value changes. Test synth honours CC 7.
- **UI** (`1593e88`, `3d33ec6`): tools strip (Fold, Quantize, Swing 0/25/50/75 %, Humanize, Legato,
  Glue, Split, Strum, Arp + order, Lane, Steps); row table with Fold (scale + used keys, or used
  keys) that recentres; lane picker Velocity → Release → Pitch → Pressure → Slide → CC 1/11/64/74
  (any CC via ⌘K "lane cc 21"); MPE lanes draw each note's curve, click adds a point inside a note
  (selected notes first), drag moves (t between neighbours), double-click removes; the pitch lane
  fits ±2/5/12/24/48 st; CC lane = the track's automation lane in clip time (first click creates
  the lane, the point follows next frame). Keyboard per the table above (the roll has the keyboard
  while notes are selected or the pointer is over it; otherwise Tab/⌘G keep their global
  meaning). Every element draws from tokens/`t.look`: shots in Classic and 3die in
  `docs/ux/shots/midi-depth/`.
- **⌘K + MCP** (`f1aa542`): ⌘K rows for every tool, Fold, next lane, "lane …", Steps; MCP tree adds
  `piano_roll.tools`, `piano_roll.act.*`, `piano_roll.fold`, `piano_roll.lane`, `piano_roll.steps`,
  lane points `piano_roll.curve.<note>.<i>` / `piano_roll.cc.<point>`, and `fold, rows, top_key,
  lane, cc, swing, arp, grid` in `piano_roll`'s value; notes report release and curve counts.
- **Tests**: core (seeded humanise, glue, split/chop, strum, arpeggiate, curves, swing, mute,
  undo; curve JSON), collab fuzz, engine (curves chunking-independent + release; CC 7 lane
  realtime == offline), UI (fold rows, each tool = one command, release/pitch/CC lanes,
  keyboard), app flow over MCP (every new tool, curve validation, CC lane render, undo).

## Assumptions (to confirm)
- A-MD1 MPE curves are per note and relative to its length (they stretch with it), ≤ 8 points;
  a curve replaces the note's static value of that kind.
- A-MD2 CC lanes are automation lanes on `ParamAddr{track, 0x4D00 + cc}`, valid on any track (the
  engine sends them only to an instrument), so they show in the arrangement and use the
  automation tools.
- A-MD3 ⌘E splits at the playhead when it crosses a target note, else chops at the grid; ⌘R strums
  by 1/32 (⇧ = down); humanise from the strip = ±¼ grid, ±8 % velocity.
- A-MD4 "Steps" switches the piano roll's area to the existing step sequencer (A53); the area's
  editor menu switches back.

## Open gaps
- Curves don't follow copy/paste (`NewNote` has no curve fields) and the arpeggiator copies the
  chord notes' curves as they are.
- No "fold to drum names" or key-name maps; CC lanes show straight segments (no bend editing
  there, use the arrangement's automation lane).
- Pressure/slide lanes have no per-lane zoom; pitch lane range is automatic only.
