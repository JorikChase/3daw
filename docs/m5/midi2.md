# M5 — MIDI part 2

Branch `claude/m5-midi2-c6f633`, cut from `fcade39` (2026-12-07). Builds on docs/m4/midi.md (part 1,
A13–A20). Same rules: every edit is a `core.Command` with snapshot undo; core additions sit in the
`// ---- M5 MIDI` block of `src/core/project.zig`. Decisions that apply: D2/D25 (clean-room: only
the XML Live writes), D20 (Ableton + MIDI formats), D27, D30, D41.

## Done means
1. **`.als` MIDI**: MIDI tracks import with their mixer, sends and group membership; arrangement
   MIDI clips with notes (velocity, deactivated notes muted), loops unrolled like audio clips (one
   core clip per pass); the first VST3/AU instrument goes into the instrument slot with its saved
   state, audio-effect plug-ins / EQ Eight / Utility after it as on audio tracks. Note chance,
   velocity range and per-note expression are reported. Hand-built XML test + corpus sweep.
2. **Standard MIDI File** import/export (`src/io/smf.zig`): type 0 and 1, PPQ any, tempo map
   (first tempo sets the project tempo; later changes reported), time signature, per-track names,
   running status, note-on velocity 0 = note-off, overlapping same-key notes. Import = new MIDI
   track(s) with one clip each; drop a `.mid` on the arrangement or ⌘K "Import MIDI file…".
   Export = a clip or the whole song (type 1, one track per MIDI track, tempo + time signature in
   track 0); ⌘K and MCP (`midi_import`, `midi_export`). Round-trip test.
3. **Piano-roll editing basics**: ⌘C / ⌘V / ⌘D (copy, paste at the playhead or after the
   selection, duplicate after the selection), ⌘A select all (`a` in the UI key enum), quantise
   (grid, strength 0..1) and legato as single commands, note audition on click through the
   instrument, and a batch command (`edit_notes`) so a multi-note drag is one op in shared
   sessions.
4. **Live MIDI timing**: CoreMIDI timestamps → sample offset inside the block (monitoring and
   recording); per-track MIDI input (device + channel, or all).

## Status
### Step 1 — `.als` MIDI (done)
- `als_plugins.DevX.vst3_type` (`Vst3PluginInfo/DeviceType`: 1 instrument, 2 effect) and
  `isInstrument()` (VST3 type 1; AU `aumu` / `aumf`).
- `ClipX` reads `Notes/KeyTracks/KeyTrack/{Notes/MidiNoteEvent, MidiKey}` (the key comes after
  its notes) and counts `PerNoteEventStore/EventLists/*`.
- `Builder.midiTrack`: `add_track{kind=midi}` + mixer, `devices()` picks the instrument (first
  device that is not a MIDI effect; a Live instrument is reported and the chain goes on),
  `midiPass` per loop pass: `add_midi_clip` + `trim_midi_clip` (offset = content beat at the
  clip's start) + `add_note` for the notes that *start* inside the window (Live does not play a
  note whose start is outside the clip), deactivated notes muted.
- Sends from MIDI tracks import now (they used to be dropped with the track).
- Sweep (330 sets, 0 failed): 359 MIDI tracks; 2 793 arrangement MIDI clips → 8 979 clips
  (loops unrolled), 52 668 notes; 67 VST3/AU instruments, all with state; 215 tracks on a Live
  instrument (Simpler ×152, racks, Drum Rack, Operator…), 77 with none; 0 notes with chance
  < 100 % or a velocity range, 0 MPE clips; sends 38/38 (was 15/38); 70 session clips skipped.

### Step 2 — Standard MIDI Files (done)
- `src/io/smf.zig`: `parse` (type 0/1, any PPQ, running status, velocity-0 note-off, FIFO
  pairing of overlapping same-key notes, open notes closed at track end, type 0 split per
  channel, first tempo + count of later changes, time signature at tick 0, CC/bend/SysEx
  counted and skipped; SMPTE division rejected), `write` (type 1, 960 PPQ = core ticks / 735,
  conductor track with name/tempo/time signature, one named track per MIDI track, offs before
  ons at the same tick), `fromProject` (song or one clip; muted clips/notes left out, notes cut to
  the clip window), `importSong` (through any command applier: new MIDI tracks, or one clip on a
  given track; clips rounded up to whole bars).
- App: `importMidi` / `exportMidi` (one undo group per import, `applyGrouped`); `importAt`
  (file drop) routes `.mid/.midi/.smf` there — dropped on a MIDI track with a one-track file =
  a clip on that track, else new tracks after it. ⌘K: "Import MIDI file", "Export song as MIDI
  file", "Export MIDI clip" (the piano roll's clip) from `import|export [clip] /path/x.mid`.
- MCP: `midi_import {path, track?, at?}` → {tracks, clips, notes, clip}; `midi_export {path,
  clip?}` → {notes}.
- Tests: `smf.zig` (hand-built type-0 bytes, garbage/SMPTE/truncated, project → .mid → project
  round trip incl. trim offset, cut at clip end, overlaps, one-clip export, import into a track);
  `tests/app/flow.zig` "app M5" (MCP export/import, one undo step each, drop path).
- The file's tempo is not applied (the song keeps its own; logged). Tempo maps and CC/pitch
  bend import are gaps.

### Step 3 — piano-roll editing basics (done)
- Core (`// ---- M5 MIDI` in project.zig): `add_notes {clip, notes[]}` (consecutive ids, `created`
  = first), `edit_notes {edits[]}` (absolute tick/length/key/velocity), `remove_notes {notes[]}`,
  `quantize_notes {notes[], grid, strength, ends}` (song-time grid, so clips whose content origin
  is off the grid still land on it), `legato_notes {notes[]}` (until the next later start in the
  same clip; the last keeps its length). All-or-nothing validation. Payloads are slices that
  borrow from the caller until applied; `CommandStore` copies them for anything that keeps a
  command (the App's shared-session drag).
- MCP: `notes_add`, `notes_edit`, `notes_remove`, `notes_quantize`, `notes_legato` (codec decodes
  list fields into the request's JSON arena: `Diag.arena`; schema `array` with
  `maxItems` = 65536; round-trip test covers them).
- Collab: one batch command = one `Session.apply` / `drag` diff = one op, so a multi-note drag
  previews whole for peers and releases as one LWW write (fuzz covers the new variants; rounds
  140 → 175 and two bias lines so `set_send` / `set_track_role` still get hit).
- UI: drawing (incl. chord stamp), multi-note move/resize/velocity drags, arrows, Delete and
  double-click delete each emit ONE batch command (payload in the View's per-frame `batch`
  arena). New keys (`a c d u j` in `types.Key`, macOS key codes 0/8/2/32/38): ⌘A select all,
  ⌘C copy, ⌘V paste (at the playhead if it is inside the clip, else one copied span after the
  selection, else at the clip's left edge), ⌘D duplicate right after the selection, ⌘U quantise
  to the piano-roll grid (selection, else the whole clip), ⌘J legato. Pasted/duplicated notes
  become the selection once they exist. ⌘K: quantise / quantise 50 % / legato / duplicate /
  select all.
- Audition: clicking a note, a key of the keys column, or drawing plays it through the track's
  instrument (`Request.audition` → `Engine.audition` → a UI→audio ring, delivered to that track
  only, armed or not, never recorded); released on pointer up; moving the anchor note re-pitches.

### Step 4 — live MIDI timing + per-track input (done)
- `midi.Msg` carries `src` (source id = `sourceId(display name)`), `host_time` (CoreMIDI packet
  time, or `mach_absolute_time()` when the sender left 0) and `track` (audition target).
- `ioProc` passes CoreAudio's output host time (`kAudioTimeStampHostTimeValid`) to the renderer;
  each ≤ max_block chunk gets its own start time. `midi.liveOffset` places a message that arrived
  while the previous block played at the same distance into this one: a constant one-buffer
  latency with no jitter (before: quantised to the block start). Late messages clamp to 0.
  Live events are kept for the whole block and delivered to the segment they fall in (a loop
  wrap no longer drops them onto the first segment); recording stamps each at its own sample.
- Per track: `Track.midi_in_device` (source display name, empty = all) and `midi_in_channel`
  (1..16, 0 = all); command `set_track_midi_input` (MCP `track_set_midi_input`); saved in the
  project file (absent = all), collab limit 0..16. ⌘K "midi in Keystep" / "midi in all",
  "midi channel 2" / "midi channel all" on the selected track (partial, case-insensitive match
  against the connected sources; an absent device's name is kept and filters once it appears).
- Tests: `midi.zig` (offsets, filters), engine "M5 MIDI" (audition unarmed, timestamped note-on
  lands on sample 100 exactly, device/channel filter), project-file round trip.
