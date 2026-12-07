# M4 part 1 — MIDI

Started 2026-12-07 (overnight session, branch `claude/m4-midi-bf890b`). Same rules as M1–M3: every
edit is a `core.Command` with snapshot undo; core additions live in the `// ---- M4 MIDI` block of
`src/core/project.zig`. Decisions that apply: D11, D12, D27, D30, D36, D41, D46, D48, D51, D52.

## Done means
1. A track can be a MIDI track: MIDI clips with notes (tick, length, key, velocity + per-note
   expression), an instrument slot hosting any instrument plugin (CLAP, VST3, AU), undo, save/load,
   collab.
2. The engine turns MIDI clips into note events delivered sample-accurately to the instrument:
   CLAP note + note-expression events natively, VST3/AU as timed MIDI through the JUCE shim (MPE
   when the track asks for it). Offline render == realtime render. Golden test with the CLAP test
   synth (always) and Surge XT (when installed).
3. MIDI input: CoreMIDI sources, an armed MIDI track monitors live through its instrument, and
   recording writes notes into a new MIDI clip.
4. UI: MIDI clips drawn in the arrangement; a piano-roll editor (an area editor, D27) with draw /
   select / move / resize / velocity, other tracks' notes semi-transparent, ghost notes, scale
   highlight and chord stamp. Reachable via MCP (`ui_get_tree` ids) and ⌘K.
5. MCP: every new command is a tool (codec); a flow test drives it end to end.

## Model (core)
- `Track.kind`: `audio` | `midi` (default audio; `add_track` takes `kind`).
- `Track.midi_clips: ArrayList(MidiClip)` — `{id, name, color, start, length, offset, mute}`.
  `start`/`length` on the timeline (ticks); `offset` = ticks into the clip's note content shown at
  `start` (left-trim without moving notes).
- `Track.notes: ArrayList(Note)` — flat, parent = clip (same pattern as `auto_points`):
  `{id, clip, tick, length, key, velocity, bend, pressure, timbre, pan, mute}`; `tick` is relative to
  the clip content origin. Velocity 0..1 (sent as 1..127 / CLAP 0..1).
- **Per-note expression (A13)**: one static value per note for `bend` (semitones, −48..48),
  `pressure` (0..1), `timbre` (0..1, rest 0.5) and `pan` (−1..1). Output: CLAP
  `NOTE_EXPRESSION` (tuning, pressure, brightness, pan) sent with the note-on; MIDI/MPE: each
  note gets its own member channel (2..16, round robin, lower zone) carrying pitch bend (±48 st),
  channel pressure, CC74 and CC10, sent just before its note-on. Expression curves over time
  (D30 "lanes") come later on the same fields.
- `Track.mpe: bool` — off: every note on channel 1 and only velocity is sent (works with any
  synth); on: MPE lower zone as above. CLAP always gets note ids + expressions (they are
  per-note by design).
- Instrument slot = a plugin `Device` with `instrument = true`, always at chain index 0 of a MIDI
  track. `set_instrument` replaces it (or removes it with an empty uid). Automation, modulation,
  editors, state and sandboxing work unchanged because it is a device.

Commands: `add_midi_clip`, `move_midi_clip`, `trim_midi_clip`, `remove_midi_clip`,
`rename_midi_clip`, `add_note`, `move_note`, `resize_note`, `set_note_velocity`,
`set_note_expression`, `remove_note`, `set_instrument`, `set_track_mpe`, `set_track_kind`.
Multi-note edits (drag of a selection, chord stamp) are several commands with one coalesce key =
one undo step.

## Engine
- `graph.Track.notes`: every unmuted note of every unmuted MIDI clip, cut to the clip window,
  in engine samples, sorted by start; `instrument` = chain index of the instrument plugin.
- The renderer computes note-on/off events for each chunk from absolute positions (pure function
  of the song position), so any block size gives the same events. Active notes are tracked per
  track; stop, seek, loop wrap and graph changes that remove a note send note-offs.
- `plugins.types.Events.notes: []const NoteEvent` (`offset, kind (on/off/expr/midi), key,
  channel, note_id, value, expr`). CLAP: note-on/off/expression events merged with param events by
  time. JUCE: converted to `tdaw_midi_event` in the existing ABI (`tdaw_plugin_process_events`
  already takes timed MIDI; no ABI bump). Sandbox: notes travel in the shared header.
- Live input: a lock-free queue from the CoreMIDI thread; events are delivered at the start of the
  next block to every armed MIDI track's instrument (monitoring).

## MIDI input / record
- `src/engine/midi_in.zig`: CoreMIDI client + input port connected to every source; SPSC ring of
  `{host_time, bytes}`.
- Recording: while transport records, note-ons/offs on armed MIDI tracks are timestamped with the
  transport position and collected on the control thread; on stop one `add_midi_clip` + `add_note`s
  are applied with one coalesce key (one undo step).

## UI
- Arrangement: MIDI clips drawn with mini note bars.
- Piano roll: an area editor; keys column, grid, notes, velocity lane. Tools: draw (click),
  select (click/box), move (drag), resize (drag right edge), velocity (drag in lane). Other MIDI
  tracks' notes drawn semi-transparent behind (D30); ghost notes = the clip's notes one bar earlier
  / other clips of the same track, dimmed. Scale highlight (root + mode) tints rows; chord stamp
  (triad/7th/…) adds a chord on click. ⌘K actions: "Open piano roll", "Scale: …", "Chord stamp: …".

## Assumptions (to confirm)
- A13 Per-note expression = one static value per note (bend/pressure/timbre/pan), mapped to CLAP
  note expressions and MPE on output; time-varying expression lanes later on the same fields.
- A14 Instrument = a flagged plugin device at chain index 0, not a separate slot type.
- A15 MIDI tracks record from all CoreMIDI sources, omni (no per-track source/channel yet).
- A16 Non-MPE output (default) uses channel 1 and ignores expression for VST3/AU.

## Status
(kept current below)
