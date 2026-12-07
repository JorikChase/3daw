# M4 stretch: clip time-stretch and pitch-shift

2026-12-07 · branch `claude/m4-stretch-856c38` · research: `docs/research/R13-stretch.md` · every edit is a `core.Command`

Goal: imported Ableton sets play in time. Warped clips follow their warp markers and the set's tempo, and transpose and detune work independently of tempo.

## Plan and status

| # | Step | Where | Status |
|---|---|---|---|
| 1 | Pick the algorithm, write it down | `docs/research/R13-stretch.md` | done |
| 2 | DSP: PV with heap phase integration and onset anchoring, Beats, Re-Pitch, FFT; tests and bench | `src/dsp/stretch.zig`, `src/dsp/fft.zig` | done |
| 3 | Core: `Clip.warp`, `Track.warp_markers`, 5 commands; project file v4; collab `warp_marker` entity | `src/core/project.zig` (`// ---- M4 stretch` block), `src/io/project_file.zig`, `src/collab/schema.zig`, `src/collab/src/{lib,validate}.rs` | done |
| 4 | Engine: warp map per clip, PV voices in the renderer, onset cache, natural-speed fast path | `src/engine/graph.zig`, `src/engine/render.zig` | done |
| 5 | `.als`: markers, mode, transpose/detune; sweep | `src/io/als.zig` (clip/warp paths only) | done |
| 6 | UI: clip warp bar (warp, mode, transpose), markers drawn, waveform and left trim follow markers | `src/ui/devices_ui.zig`, `src/ui/view.zig` | done (no marker editing yet) |

## Model

- `Clip.warp: Warp{ on, mode: WarpMode, transpose: i8 (−48..48), detune: f32 cents (−50..50) }`
- `WarpMode = { beats, tones, texture, repitch, complex, complex_pro }`. These are Live's `WarpMode` 0, 1, 2, 3, 4 and 6; 5 also maps to complex_pro.
- `Track.warp_markers: ArrayList(WarpMarker{ id, clip, frame: i64, tick: Tick })`. `frame` is the source frame at media rate. `tick` is the content tick, counted from the media's beat 0, so it does not depend on where the clip sits on the timeline. A clip's markers are strictly increasing in both.
- The clip's `offset` stays "source frame at the left edge". For a warped clip, the content tick at the left edge is `warpTickAt(markers, offset)`. Timeline position of marker i = `clip.start + (tick_i − tick_at_left_edge)`.
- Commands:
  - `set_clip_warp{clip, on, mode}`: turning warp on with fewer than 2 markers adds two markers (0 ↔ 0 and the media end ↔ its length at the set tempo), so nothing moves.
  - `set_clip_pitch{clip, transpose, detune}`
  - `add_warp_marker{clip, frame, tick}`, `move_warp_marker{marker, frame, tick}`: rejected unless the markers stay strictly monotonic.
  - `remove_warp_marker{marker}`
  - `remove_clip` drops a clip's markers. `move_clip` across tracks carries them along.
- MCP: the codec is generic, so the 5 commands are MCP tools automatically.

## Integrator notes (merging with other sessions)

- `core/project.zig` outside the M4 block:
  - one field on `Clip` (`warp`) and one list on `Track` (`warp_markers`), plus their `deinitLists`/`cloneLists` lines;
  - `remove_clip` and `move_clip` each gain a few lines;
  - one dispatch line in `apply` (`.set_clip_warp, … => out = try applyStretch(…)`).
- Project file `format_version` goes 3 → 4. If another session also bumps it, take the higher number and keep both sets of fields. Every new field has a default.
- Collab:
  - `Kind` gains `warp_marker`, placed before `blob`. Rust `KINDS`/`SUBS` and `validate.rs`'s order-list whitelist gain the same names, in the same order.
  - New limit rows: `clip.warp.transpose`, `clip.warp.detune`, `warp_marker.clip`.
  - The fuzz test now runs 100 rounds, so the 5 new variants are all hit.
- `als.zig`:
  - changes stay in `ClipX`, `clipField`, `Counts`, `audioTrack`'s clip loop, `emit`/`warpClip` and the report lines;
  - `unitToBeats` is now 1 for every warped clip, because warped clips import warped;
  - the synthetic-set test's expected project includes the warp commands.
- Renderer: `Renderer.create` now allocates 48 PV voices (~15 MiB). `destroy` frees them.
- UI: new `Target` variants `clip_warp`, `clip_warp_mode`, `clip_transpose`. The device panel shows a 22 pt clip bar under the device tabs while a clip is selected.

## How to hear it

1. Run the app with `zig build run`. Then either drop `~/Desktop/sound/aishteru Project/aishteru.als` onto the arrangement, or open ⌘K and type `als ~/Desktop/sound/aishteru Project/aishteru.als`.
2. The report says "31 warped clips stretched to the set's tempo (67 warp markers; 31 with bent warps)". The 140 bpm loops now sit on the 120 bpm grid.
3. Select a clip. The bar above the devices shows WARP, the mode (Complex) and transpose. Click WARP off to hear the old, out-of-time playback. Click + to transpose; the length stays the same.
4. Headless A/B without the app:

   ```
   TDAW_ALS_RENDER="$HOME/Desktop/sound/aishteru Project/aishteru.als" TDAW_ALS_OUT=/tmp/aish zig build test-engine -Doptimize=ReleaseFast
   ```

   This writes `warped.wav`, `unwarped.wav` and `track2-*.wav` (perc only) into `TDAW_ALS_OUT`. That directory must exist.

## Assumptions (proposed A13+)

- **A13** Warp markers are content ticks plus source frames per clip, and the clip's `offset` stays in source frames. Looped Live clips unroll into one core clip per pass, each with its own copy of the markers.
- **A14** An imported warped clip is always imported warped, even when its warp is straight at the set tempo. It then follows later tempo changes, as in Live. Natural-speed clips with no pitch change play through the plain path, so nothing changes sonically.
- **A15** Re-Pitch ignores transpose (as in Live). Transpose on *unwarped* clips is still dropped on import and counted. Live repitches those.
- **A16** At most 48 phase-vocoder clips sound at once. Beats and Re-Pitch have no limit. A 49th PV clip is silent and counted (`Renderer.pv_overflow`).
- **A17** Concurrent edits that cross markers are allowed in the CRDT. The engine skips non-monotonic markers when it compiles; `core` validation only applies to local commands.
- **A18** Seeking or looping into the middle of a PV clip restarts its phase vocoder at the frame grid point, which costs 4–8 frames of warm-up in that block. Bit-exact equality of realtime and offline holds for the same start point, not across different seek histories.
