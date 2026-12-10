# Sampler Rack

A pad sampler for "drag in or pick some files, reorganise them or leave them, play with MIDI".
It is the native drum rack (`drums` device kind, [instruments.md](instruments.md)) with a
simpler, Live-style workflow on top. It is clean-room work: built from public descriptions of
how a drum rack behaves. Screenshots are in [ux/sampler-rack](ux/sampler-rack/README.md).

## Pads

- A 4 × 4 grid shows one bank of 16 notes. There are 8 banks; bank *b* starts at note 4 + 16*b*.
  Bank 3 (C1–D#2) is shown by default, with C1 = 36 at the bottom left, as in Live. Notes 0–3
  are reachable only over MCP.
- Each pad shows its name, its note, a mini waveform of the part it plays, and tags: G = gate,
  R = reversed, C*n* = choke group.
- A note can have no pad yet. Dropping, copying or loading onto it creates one, up to 128 pads.
  The pad indices behind the notes never show in the UI.

## Loading

- **Drop on a pad** replaces that pad. Any further files fill the empty pads above it.
- **Drop on the strip** (banks, Keys, Pick files…) or on an empty cell fills the empty pads in
  order, starting at the visible bank (or at that cell).
- **Pick files…** opens the file dialog ([file-dialogs.md](file-dialogs.md)). You can select
  several files and folders.
- **Folders** add their audio files, subfolders included, sorted by name. Files whose names
  start with "." are skipped.
- **Formats:** WAV, AIFF, FLAC, MP3, M4A and CAF, everything the I/O layer decodes. Other files
  are skipped.
- **Browser:** a local sample row from the browser can be dragged onto a pad. Online sounds have
  to be downloaded to a track first.
- **New rack from files:** audio dropped on a MIDI track that has no instrument (or already has
  a rack) creates the rack with the files loaded.
- **Device browser and ⌘K:** "Sampler Rack" puts a rack on the selected track, replacing another
  instrument if there is one.
- A whole load is one undo step. Each file is imported into the project's `media/` once (the
  project's collect-and-save), and a pad is named after its file.

## Reorganising

- **Drag a pad onto another pad** to swap their content: samples, name, choke group, mute/solo
  and every pad param. The notes stay where they are.
- **⌥-drag** copies the pad instead of swapping.
- **Right-click a pad** for Rename (inline; Enter commits), Clear, Duplicate (onto the next empty
  pad above it), Reverse, Gate, and Choke group (None, 1–8; the editor goes to 16).
- If you never drag, the pads keep the order they were loaded in.
- Commands: `swap_pads {device, a, b, copy}` and `clear_pad {pad}`. Each is one undo step and
  syncs over collab (as entity diffs).

## Playing

- Pads play from MIDI input, MIDI clips, a mouse click and the computer MIDI keyboard.
- A mouse click plays the pad with a velocity set by where you hit it: higher on the pad is
  louder.
- **Computer MIDI keyboard:** M (or the Keys button) toggles it. A W S E D F T G Y H U J K O L P
  ; ' play notes; Z and X shift the octave; C and V change the velocity by 20. It plays the
  selected track; on a rack, A plays the visible bank's first pad. While it is on, those letters
  do not reach other shortcuts. The macOS window sends key-up events; other platforms do not yet,
  so there one-shot pads work but gate pads hang.
- **Per-pad controls:** Gain, Pan, Transpose, Fine (ct), Start, End, Mode (One-shot or Gate),
  Attack, Decay, Release, Reverse, Vel > Amp, Choke, then the tone chain (filter, drive, crush,
  sends A and B).
- **One-shot** pads ignore note-off. **Gate** pads hold while the key is down and release on
  note-off. A Decay at its maximum holds the sample.
- **Choke groups:** a pad cuts every other sounding pad in the same group.
- Fine, End and Mode are pad params 16, 17 and 18. A project file written before they existed
  loads them as their defaults.

## MCP

| Tool | Does |
|---|---|
| `rack_load {paths, device \| track, note?, replace?}` | Loads files and folders. Returns `{device, loaded: [{note, path}], skipped}`. |
| `rack_swap {device, a, b, copy?}` | Swaps (or copies) pads by note. |
| `rack_pad_set {device, note, name?, clear?, choke?, gain_db?, pan?, transpose?, fine?, start?, end?, attack_ms?, decay_ms?, release_ms?, mode?, reverse?}` | Sets one pad; one undo step. |
| `rack_state {device}` | Lists the pads that have a sample or a name, with their settings. |

`ui_drag` gained `hold`, which keeps the button down so a gesture can be screenshotted.

## Tests

- **core:** the note → pad map, swap, copy onto a note without a pad, clear, undo.
- **dsp:** 4 pads rendered offline are non-silent and at the right pitch after transpose and
  fine; one-shot vs gate; End; choke groups.
- **io:** save/load round trip with the new params and a pad past 16; older 16-param files.
- **app:** multi-file drop order (unit test) and an MCP flow: a folder in name order, file fill,
  replace, swap/copy, pad settings, undo, render, save/reopen, and a drop on a MIDI track
  (versus an audio track).

## Gaps

- No drag of the start/end markers on the waveform yet (use the sliders).
- No ghost image under the pointer while you drag a pad. The source and target are highlighted
  instead.
- The pad menu offers choke groups 1–8; the editor and MCP go to 16.
- On Linux the picker takes one file at a time (zenity); Windows has none yet.
