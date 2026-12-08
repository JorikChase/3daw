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
