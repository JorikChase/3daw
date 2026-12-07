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

### Step 1 — core (done)
Model, 16 commands, undo (multi-note drags coalesce), project file v4, collab schema (`midi_clip`,
`note` kinds; libcollab KINDS/SUBS/order lists), fuzz covers every new variant, MCP names
(`midi_clip_*`, `note_*`, `instrument_set`, `track_set_kind`, `track_set_mpe`).

### Step 2 — engine (done)
- `plugins.types.NoteEvent` + `Events.notes`; `toMidi` (MPE mapping). CLAP host merges note /
  note-expression / MIDI events with param events by time. JUCE: notes become timed MIDI in the
  existing `tdaw_plugin_process_events` (no ABI change); a note's MPE expression goes out before its
  note-on. Sandbox: notes in the shared header (magic bumped).
- `src/engine/midi.zig`: `compileNotes`, `schedule` (pure function of song position + sounding
  notes), live-input `Ring`. Renderer sends the segment's events to the instrument (chain index of
  the flagged device) and slices them per automation chunk.
- Test synth `com.3daw.test.synth` in `libtdaw_testplug.dylib` (cosine-phase sine voices, exact
  note-off, tuning/pan expressions, raw MIDI).
- Goldens: engine render vs analytic reference ≤ −120 dBFS (it is bit-exact), realtime odd blocks ==
  offline, sandbox == in-process; stop / live-input monitoring test; plugins: test synth onsets +
  chunking + sandbox bit-exact; **Surge XT** instrument plays through CLAP, VST3 and AU (tolerant:
  its init patch has random drift, so level within 1 dB, onset < 128 samples, release).
- Note: in this overnight session `zig build test` reports engine/plugins/app-flow as failed
  without a message while the same binaries pass when run directly; untouched `main` shows the
  same, so it is this session's environment (stdout noise from plugin child processes under
  macOS privacy limits), not the change.

### Step 3 — MIDI input + record (done)
- `src/engine/coremidi.zig`: CoreMIDI client + input port on every source (`refresh` picks up new
  devices; the app calls it every ~2 s), running-status parser, pushes to the engine's live ring.
  Opened by `App.startAudio` (not in device-less tests).
- Armed MIDI tracks monitor live input through their instrument whether or not the transport runs
  (armed MIDI tracks never record audio). While recording, each armed MIDI track's input goes to
  `Engine.drainMidiTakes` → `App.pollMidiRecorded` → one `add_midi_clip` + `add_note`s per take,
  one undo step. Live timing is the block start (≤ one buffer of jitter; host timestamps later).
- ⌘K: choosing an instrument plugin puts it in the track's instrument slot (`set_instrument`).

### Step 4 — UI (done)
- `src/ui/piano_ui.zig` (+ hooks in `view.zig`): MIDI clips in the arrangement (mini notes;
  move across tracks, trim both edges — left trim keeps notes in place via `offset`; double-click
  opens; double-click an empty MIDI-track lane makes a 1-bar clip; "+ MIDI" adds a MIDI track).
- Bottom area editor switch (Devices | Piano roll, A17) — the piano roll takes ~45 % height.
- Piano roll: keys (C3 = 60, Live's naming), grid with the clip window lit, draw/select tools,
  click-to-draw at the last length, chord stamp (scale triad/7th or fixed shapes), scale
  highlight + scale lock, select / Shift-select / box select, move (1/16 snap, Cmd free), resize
  from the right edge, velocity lane, Delete / arrows / Esc, wheel scroll and zoom per area.
  Other MIDI tracks' notes semi-transparent in their colour, ghost notes (other clips of the same
  track) as outlines, notes with expression marked with a small modulation tick.
- MCP tree: `arrangement.track.<t>.midi_clip.<c>`, `.kind`, `arrangement.add_midi_track`,
  `piano_roll` (value has clip, tool, scale, chord, `x_of_tick0`, `y_of_key127`, `ppq`, `key_h`
  so clients can aim clicks), `piano_roll.grid|keys|velocity`, `piano_roll.note.<n>` (+ `.end`),
  `piano_roll.velocity.<n>`, toolbar chips (`piano_roll.tool.draw`, `.scale_root`, `.scale_mode`,
  `.chord`, `.ghosts`, `.others`) and `area.editor.devices|piano`.
- ⌘K: New MIDI track, Insert MIDI clip at the playhead, Open piano roll, next scale / chord
  stamp, "scale D dorian", MPE on/off.

### Step 5 — MCP + flow tests (done)
Tools come from the codec: `track_add {kind}`, `track_set_kind`, `track_set_mpe`, `instrument_set`,
`midi_clip_add|move|trim|rename|set_mute|remove`, `note_add|move|resize|set_velocity|
set_expression|set_mute|remove`. `tests/app/flow.zig` "app M4": builds a MIDI song over MCP with
the test synth, renders it (first sound exactly at the note's sample, expression pan honoured),
`project_undo`, save/open round trip, ⌘K puts an instrument in the slot; a second test records
live MIDI on an armed track into a clip through the App frame path (one undo step).

## Assumptions added while building
- A17 The piano roll is an editor of the bottom area (Devices | Piano roll switch) until areas
  split/join (D27); it takes ~45 % of the window height while shown.
- A18 Ghost notes = the other clips of the same track (outlines); notes of other MIDI tracks are
  drawn semi-transparent in their track colour (D30). Both toggle in the toolbar.
- A19 Scale lock is on whenever a scale is set (drawn and moved notes snap to it); key names
  follow Live (middle C = C3). New notes get velocity 100/127 and the last used length (1/16
  snap, Cmd = free).
- A20 Surge XT golden is tolerant (A8): its init patch drifts randomly, so bit-exact holds only
  for our test synth.

## Open gaps (next)
- MPE zone setup message (MCM) is not sent: synths must be in MPE mode themselves (Surge: setting).
- Live MIDI timing is quantised to the audio block start (CoreMIDI timestamps not used yet); no
  input device/channel choice per track (A15); no MIDI thru/clock; no note audition on click.
- Expression is one value per note; expression lanes over time and an expression editor in the
  piano roll are not built (MCP `note_set_expression` sets them).
- Collab: multi-note drags use one coalesce key; in a shared session drags stream one command at a
  time (only the last note of a multi-note drag previews until release). Needs a batch drag op.
- Piano-roll colours are mixed from existing tokens; dedicated `piano.*` tokens (D29) not added.
- No MIDI file import/export (D20), no quantise/legato/humanise, no copy/paste of notes, no
  ⌘A select-all (the UI key enum has no `a`).
- `zig build test` in this overnight session reports engine/plugins/app-flow failed without a
  message while their binaries pass; same on untouched `main` (session environment).
