# Rendering workflows: export, stems, freeze, flatten, bounce in place

Branch `claude/bounce-freeze`. Code: `src/engine/export.zig` (rendering and encoding),
`src/core/render_cmd.zig` (the model commands), `src/app/app.zig` (Long jobs),
`src/mcp/{host,server}.zig` (tools), `src/app/palette.zig` and `src/web/main.zig` (⌘K).

## What you can do

| | What it does | MCP | ⌘K (desktop) | ⌘K (web) |
|---|---|---|---|---|
| **Mixdown** | The song (or a range) as one stereo WAV | `export_mixdown` | `export mix [opts] /path/song.wav` | Export mixdown → download |
| **Stems** | One WAV per track / group / return, in one pass | `export_stems` | `stems [opts] /path/folder` | Export stems → zip download |
| **Freeze** | The track plays its rendered audio. Plug-ins stay loaded and are bypassed. | `track_freeze` | Freeze selected track | Freeze selected track |
| **Unfreeze** | Back to clips + devices | `track_unfreeze` | Unfreeze selected track | Unfreeze selected track |
| **Flatten** | A frozen track becomes plain audio for good | `track_flatten` | Flatten selected track | Flatten selected track |
| **Bounce in place** | Clips or a whole track replaced by their render. The original stays hidden and restorable. | `bounce_in_place` | Bounce selected track / clip in place | Bounce selected track in place |
| **Cancel** | Stop the running render | `job_cancel` | Cancel the running render / export | Cancel the running export |

The track header's right-click menu has Live's **Freeze Track**, and on a frozen track **Unfreeze
Track** and **Flatten** (D130). A frozen track's lane is drawn iced over the frozen audio, as in
Live (UI tree: `arrangement.track.<id>.frozen`).

### Third-party plug-ins (D130)

- A freeze is **kept as media**, never rendered again: a third-party plug-in may not render the same
  twice. The file is in the project's `media/`, saved with the project, and stays through undo and
  redo (media is never pruned), so undoing an unfreeze brings back the same audio.
- A track whose switched-on plug-in **did not load** (not installed, crashed, or refused its saved
  settings) is not frozen (`PluginNotLoaded`): the freeze would bake in a pass-through and be kept
  for good. A switched-off (bypassed) plug-in does not block it.
- A plug-in that loads but **refuses its saved settings** stays a placeholder (passes audio, its
  settings kept, a warning), instead of playing with its defaults.
- **.als import** (`src/io/als.zig`, `als_plugins.zig`): each VST3/AU device's saved state is
  restored; its automation envelopes become lanes of the plug-in's own parameters (Live stores
  the plug-in's parameter id in `ParameterList/*/ParameterId` and normalised values, as 3DAW
  does); the device's on/off envelope becomes a `params.device_on` lane (steps), which the engine
  applies per 32-sample grid chunk. A VST2 loaded as its installed VST3/AU twin keeps its on/off
  automation; its parameter envelopes are reported, not mapped (VST2 indices are not the twin's
  ids). Live's curved segments import as straight ones.

### Export options

These apply to mixdown and to every stem.

| Option | MCP field | typed in ⌘K | Default |
|---|---|---|---|
| Format | `format`: `wav16`, `wav24`, `wav32f` | `16`, `24`, `32f` | 24-bit |
| Sample rate | `sample_rate` (Hz) | `44.1k`, `48000`, `96k` | the project's |
| Dither | `dither` (TPDF, ±1 LSB, 16/24-bit only) | `nodither` turns it off | on |
| Loudness target | `loudness_lufs` (integrated, BS.1770) | `-14 lufs` | none |
| Peak normalisation | `normalize_db` (sample peak, dBFS) | `norm -1` | none |
| Tail | `tail_s` (seconds) or `tail_auto` (until −90 dBFS, ≤ `tail_s` or 10 s) | `tail`, `tail 4` | none |
| Range | `start`, `end` (ticks; `end` 0 = end of song) | — (whole song) | whole song |
| Stems: what | `fx` false = the clips / bus input only; `post_fader` false = after the devices, before the fader | `dry`, `prefader` | post-fader |
| Stems: which | `tracks` (ids; empty = every track but the main) | — | all |
| Stems: the mix too | `include_mix` (`00 Mix.wav`) | `mix` | off |

- **Loudness and peak together.** The loudness gain is applied, and the peak target then works as
  a ceiling: the gain is lowered if the peak would go over it. The result reports the measured
  peak / LUFS before and after.
- **Processing order:** render at the project rate → sample-rate conversion (the engine's
  Kaiser-windowed sinc: ±32 zero crossings, stopband ≥ 95 dB) → loudness / peak gain → dither →
  encode.
- **Stem names:** `NN Track name.wav` (`/ \ :` replaced). The order is the project's track order.

## Guarantees

- **Bit-exact.** Freezing a track, unfreezing it, flattening it, or bouncing it in place (clips
  pre-FX, or the track with its devices) leaves the song's output byte-identical, signs of zero
  included. This holds for offline render and for realtime playback, single-thread and with
  parallel workers (tests below).
- **Exports match the engine.** An export at 32-bit float and the project rate is the same samples
  as `render_offline`. Stems sum to the mix: `|Σ stems − mix| = 0` for the main track's inputs
  in the test project.
- **Parallel and deterministic.** Exports render in fixed 1,024-frame blocks, with the
  parallel-render workers (normal priority, never realtime: they must not compete with the
  device) or single-threaded. The output is identical either way.
- **Undo and collab.** Every model change is one undo step and one shared-session op. Rendered
  audio is added as project media first; in a session it is shared with peers by hash like a
  recorded take. Rendering never blocks the UI: on the desktop it runs on a Long-job worker with
  progress in `status_get`; on the web, a few blocks per frame.

## How it works

### Model (`core/render_cmd.zig`)

- `Track.freeze = { media, start }`. A media id of 0 means not frozen. It is saved in the project
  file and synced by the collab schema (scalars are reflected).
- `set_track_freeze`, `unfreeze_track`, `flatten_track`, `apply_bounce` (MCP `bounce_apply`) are
  low-level: their media must exist. The `track_freeze` and `bounce_in_place` tools render first,
  then apply them.
- **Bounce:**
  - The main-lane clips inside the range move to the track's **Bounced** playlist (created once).
    Playlist clips are silent and hidden unless the take lanes are shown, and comping brings them
    back.
  - A clip that only partly overlaps the range is refused (`BadValue`). The tools grow the range
    until no clip is cut.
  - With FX, the devices are bypassed and the track's shaper lanes turned off: they are baked into
    the audio, and stay in the project for undo.
- **Flatten** removes the main-lane clips (audio and MIDI), the devices and the track lanes, and
  adds the frozen audio as one clip. A MIDI track becomes an audio track.
- **Limits:**
  - Freeze, bounce and flatten work on normal tracks; groups, returns and the main track are
    refused.
  - Bounce needs an audio track; freeze a MIDI track instead.
  - A frozen track must be unfrozen before it is frozen or bounced again.

### Engine

- **Frozen tracks.** The compiled track keeps its devices, so plug-in instances and FX state stay
  loaded. The renderer skips the clips, session clips, notes, lanes and chain, and plays the frozen
  audio. Taps, sends, the delay compensation and the fader still run.
- **A frozen track keeps its chain's latency.** Its audio starts that much early and is played
  that much late. So everything downstream sees the same timing as unfrozen: sends, sidechain keys,
  bus inputs, the graph latency, and effects with free-running modulation such as the reverb's
  LFO. This is what makes freeze bit-exact.
- **Capture taps** (`render.Capture`), per track:
  - `pre_fx`: the clip / bus sum before the lanes and devices;
  - `post_fx`: after the devices and their compensation delay, before the fader;
  - `post_fader`: the track's contribution to its destination.

  Each tap is shifted to song time by that track's own alignment (`graph.Track.in_align` /
  `out_align`), not by the whole graph's latency.
- **Pre-roll and lead.**
  - Freeze and bounce render from the song start (`Spec.render_from`). Devices, sidechain keys and
    returns therefore carry their history into the range.
  - Their capture starts one chain latency early (`Stem.lead`), because a linear-phase device (the
    saturator's 4× oversampling FIR) rings *before* the aligned onset. The media is placed that
    much earlier, which can be a few samples before 0.
- **Tails.** `.seconds` is fixed. `.auto` runs until every stream is below −90 dBFS for 0.25 s.
  `.exact` (freeze / bounce) runs until the output is exactly 0, so nothing is cut. All of them are
  capped at their limit.
- **Automation is latency-compensated.** Fader and pan automation is read at song time
  (`x − out_align`), and device automation at `x − in_align`. A plug-in's latency (or freezing,
  which changes the latency layout) no longer shifts automation against its audio. This changes
  behaviour from before this branch: automated tracks with plugin latency now hit their points on
  time. Modulators are free-running and unchanged.

### Shells

- **Desktop.** `Long` jobs.
  - Prepare on the main thread (plug-in instances load there).
  - Render on the worker.
  - Stems stream to raw temp files (`<dir>/.3daw-stems-tmp`) and are encoded one at a time, so
    memory holds one stem, not all of them.
  - Freeze / bounce finish on the main thread: the media is added (and shared in a session), then
    one command applies it.
  - `job_cancel` / ⌘K cancel. A canceled job applies nothing.
- **Web.** The same renderer, single-threaded (the AudioWorklet stays as it was).
  - Six blocks per frame, with progress on the status line.
  - Mixdown → WAV download; stems → a zip of the WAVs (unzips to a folder).
  - Freeze / bounce add the media to the project folder in MemFs and apply the same commands.

## Tests

| Test | Where |
|---|---|
| Mix via `Render` (single thread, 3 workers) == `render_offline`, byte for byte | `src/engine/export_tests.zig` |
| Freeze: offline and realtime (3 workers, odd blocks) byte-identical; devices still compiled; unfreeze round-trips | same |
| Flatten: one clip, no devices, byte-identical | same |
| Bounce: clips pre-FX and track with FX (compressor keyed by another track, shaper lane) byte-identical; originals in "Bounced"; a cutting bounce is refused | same |
| Stems: post-fader stems of the main track's inputs sum to the mix exactly; a pre-FX stem is the raw clips | same |
| Auto tail follows a reverb to silence; encode: dither reproducible, peak and LUFS targets, SRC length | same |
| Over MCP in the real App: mixdown 32f == render_offline; 16-bit / 44.1 kHz / −16 LUFS; stems + mix files; freeze render identical, undo / redo, save / open keeps it, unfreeze; bounce identical, original in "Bounced"; `job_cancel` when idle | `tests/app/flow.zig` ("app export: …") |
| Collab fuzz: every new command generated, concurrent rounds converge byte-identically (both fuzzers) | `src/collab/tests.zig`, `tests_polish.zig` |
| Project file keeps `Track.freeze` | `src/io/project_file.zig` |
| Tool names (`track_set_freeze`, `track_unfreeze`, `track_flatten`, `bounce_apply`) | `src/mcp/codec.zig` |
| Typed options (both shells) | `src/engine/export.zig`, `src/app/palette.zig` |
| D130: a plug-in track with parameter and on/off automation freezes byte-identically (with and without the plug-in loaded), survives save/reopen, unfreezes; an unloaded plug-in refuses the freeze | `src/engine/tests.zig` ("D130: …") |
| D130: .als plug-in parameter / on/off / Main-track envelopes → lanes; VST2 twin reported | `src/io/als.zig` ("D130: …") |
| D130: track header menu Freeze Track / Unfreeze Track / Flatten; frozen lane drawn, not hit | `src/ui/ctx_menu_test.zig` ("D130: …") |
| D130 user test on a real Live set with installed plug-ins (headless) | `scripts/usertest_plugin_freeze.py` → `docs/tests/plugin-freeze/` |
| Web: rendered audio through MemFs is exact; a stems folder zips and unzips | `src/web/tests.zig` |

## Not done / known limits

- **Bounce with FX and flatten remove the track's plugin latency.** The graph's latency layout can
  change, and effects with free-running modulation downstream (the reverb's LFO) then differ in
  phase by those samples. This is inaudible, but not byte-identical (the tests pass with the
  project used). Freeze keeps the latency and is exact.
- **Session-view clips on a frozen track don't play**: freeze covers the arrangement. Bounce
  covers main-lane audio clips only.
- **Edits to a frozen track** are accepted but only heard after unfreezing (Live greys them out;
  the UI doesn't yet).
- A freeze / bounce renders the project **as it was when the job started**. Edits made during a
  long render are not in its audio.
- **Exports cover the arrangement only.** Session launches are not scripted, and MIDI files
  remain `export_midi`.
- **Web:** no plug-ins (as everywhere on the web), so renders are single-threaded and use built-in
  devices only. Range and stem selection use the defaults (whole song, all tracks); the typed
  options work.
- **The UI has no export dialog or frozen-track indicator** in the track header yet. ⌘K and MCP are
  the entry points.
