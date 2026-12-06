# M2 phase B, part 1: integration (shaper, ⌘K + sounds, .als, credits)

Status 2026-12-06: `zig build test` green (150 pass, 3 opt-in skips), `zig build test-app-ui` green.
Nothing committed. Plugins (WS-P) and collab (WS-M) are not wired: `.plugin` devices pass audio
through, and share/join/leave and plugin requests answer "not yet" on the status line.

## Engine (`src/engine`)
- **Shapers** (`dsp.shaper.Shaper`): shaper devices run in chain order with the EQs; track lanes run
  on the song clock over the clip sum (before the chain); clip-pinned lanes run on the clip's own audio,
  on a clock starting at the clip's first sample, only while the clip plays. All only while playing.
- State lives in `graph.ShaperPool` (in `SlotMap`), one `ShaperBox` per device/lane id, prepared on
  the control thread (`prepare` = the only allocation; a time-remap ring of one cycle, rounded up to a
  power of two seconds, max 64 s). Graphs ref-count boxes, so a box is freed only when no graph
  (active, pending or retired) points at it. Shape edits ramp (5 ms, WS-S).
- **Preview voice**: `Engine.preview(l, r, gain_db)` / `previewStop()` / `previewLeft()`, a
  one-shot buffer published through `core.rt.Slot`, mixed after the project, outside meters, recording
  and offline render.
- Tests: volume lane == `dsp.Shaper` reference (exact); volume + time lanes + shaper device,
  realtime (blocks 1–1024, odd sizes) == offline (4096) bit-exact across a republish; the time
  lane changes the waveform (peak diff 0.70 vs dry); preview mixing, replace, stop.

## App (`src/app`)
- `audiofile.zig`: AudioToolbox ExtAudioFile decode (C ABI externs, no ObjC): MP3/AAC/AIFF/FLAC/WAV…
  to float at a chosen rate. Tests: WAV identity, 44.1→48 k, AAC (made with afconvert).
- `sounds_ctl.zig`: debounced (250 ms) streaming search on a worker (`sounds.Search` over
  `sounds.Library` from the environment, or fixed sources in tests), rows keyed by search
  generation, preview and download tasks on workers; the UI thread applies results in `pollSounds`.
- `palette.zig` (`ui.PaletteProvider`): actions (transport, undo/redo, new track, delete/mute/solo/arm
  selected track, add lane, save, new project, render; with an argument from the text: `open
  /x/Song.3daw`, `als /x/Set.als`, `import /x/a.mp3`, `save as …`, `render /x/mix.wav`, `tempo 128`),
  devices (EQ, Shaper), tracks, sounds (licence badges from the terms). Run/drop: actions run, devices
  go on the target track, a sound downloads (sidecar `.licence.json`), converts to WAV if needed, is
  imported into media (sidecar copied next to it) and becomes a clip at the drop tick (null track → new
  track named after the sound). Track rows locate the playhead to the track's first clip (no UI
  selection API yet).
- `Options.shape_eval` = `dsp.shaper.evalCurve` (no phase); `Options.palette` = the provider.
- `copy_text` → `Window.copyToClipboard`. Status-line text: `App.say` → `status_get.message` (and
  the log); the UI has no field to show it yet (ask below).
- Long jobs (worker + completion) now also cover `.als` import and UI-started save/open/render.
- `render_offline` writes `CREDITS.txt` next to the WAV when used media have licence sidecars and
  returns `credits{file, sounds, worst, needs_confirmation, warnings[{title, author, licence,
  severity, reasons}]}`.

## MCP
- `project_open_als{path, folder?}`: import into a new folder (default: next to the current project,
  named after the set, " 2"… if taken), open it, return the report (creator, tempo, time_sig, tracks,
  clips, counts, skipped lines, missing samples). Dropping an `.als` on the window does the same.
- `status_get` has `message`.

## Tests added (`tests/app/flow.zig`)
- ⌘K with a fake local library (no network): debounced search, revision bump, licence badges (BY-NC
  sidecar, own recording = CC0 class), preview through the engine at −12 dB, drop on a track and on
  empty space, sidecar next to the media, render → CREDITS.txt + NC warning, device/action/tempo/track
  rows, copy_text/share "not yet".
- `.als`: the R10 fixture through the MCP job (report, folder, tracks), then the window drop path
  (second folder " 2", UI-owned job freed). On this Mac the set's sample is found and copied; in a
  clean checkout it is reported missing (the test accepts both).

## Asks
- **WS-D / ui**: a status-line field (e.g. `ui.Status.message`) to show `App.say` text (the .als
  report summary, sound-drop result, "not yet" notices); a way for the app to select/reveal a track
  (⌘K track rows); an MCP-reachable way to type text (`Event.text`) so a windowed test can drive ⌘K.
- **WS-S / core**: pan lanes default to y = 1 (hard right); the app does not seed y = 0.5 because
  `add_shaper_lane` creates the shape in core (seed there, or the UI sends a `set_shape` after add).
- Ogg Vorbis previews (some Wikimedia files) cannot be decoded by AudioToolbox; they fail with a
  status message.
