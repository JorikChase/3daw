# Clip View (audio clips)

A Live-style Clip View in the detail area, clean-room from Live's manual ("Clip View", "Audio
Clips, Tempo, and Warping"). Code: `src/ui/clip_view_ui.zig`, tests `src/ui/clip_view_test.zig`,
user test `scripts/usertest_clip_view.py` → `docs/tests/clip-view/`.

## Where it lives

The detail area has two slots, Devices and Clip (`View.bottom`: `.devices` / `.piano`). The Clip
slot shows the selected clip: an audio clip in the Clip View, a MIDI clip in the piano roll. It
opens by:

- double-clicking an audio clip's title strip (or an unwarped body; a warped body's double-click
  still adds an arrangement warp marker),
- the **Clip** button at the left of the device view's clip bar,
- once open, selecting another audio clip shows that clip; opening a MIDI clip hands the slot to
  the piano roll. **Devices** in its title row goes back.

## Left: the clip boxes

Built on the device panels' layout (D55 kit): the same title row, each box a column with an 18 pt
header and "name · control · value" rows like an FX device's parameter grid, 1 pt hairlines
between boxes, the Console look's module plate. Click a box header to fold it to a 22 pt strip;
a detail area too narrow for the editor (≥ 380 pt) folds the rightmost boxes itself.

| Box | Rows |
|---|---|
| Clip | Name (click: rename, Enter / Esc), Colour (the clip colour menu), Signature, Groove (the project's; no per-clip signature or groove yet), Loop, Start, Loop start / end (± a beat), Length |
| Sample | File, rate and duration, Warp + warp mode (the clip bar's ids), Seg. BPM (drag: rescales the markers' beats around the first), Transpose, Detune (drag, double-click resets), Gain (the clip bar's slider and steps), Rev., Fade (4 ms declick fades), HiQ (always on, shown), Edit (no external editor yet, shown disabled) |
| Envelopes | None / Clip Gain / Transpose. Clip Gain draws the A54 gain envelope over the waveform; Transpose shows the static value (no clip transpose envelope in the engine yet) |
| Launch | Session clips only: Mode, Quantize, Legato, Loop (`set_clip_launch`) |

## Right: the sample editor

Its own zoom and scroll (not the arrangement's): wheel scrolls, ⌘ / ⌥ + wheel zooms at the
pointer, drag the waveform to pan, drag the ruler vertically to zoom, header −, +, Fit. Units are
content ticks through the warp markers while warped (the waveform is drawn piecewise between
markers, so it is exact), source frames while not.

From the top: header (Waveform / Spectrogram, zoom, counts), the loop bar (start flag S, end flag
E, loop brace; drag them, beats snap while warped, ⌘ = free), the ruler (bars.beats or seconds)
holding the warp markers, the transient strip, the waveform.

- **Waveform / Spectrogram**: the D49 spectrogram renderer (log-frequency heat map from the
  import summaries). Remembered per clip while the app runs (view state, not the project: the
  arrangement's D49 view mode of the clip is not changed).
- **Warp markers** (warp on): double-click the waveform or ruler adds one pinning the frame under
  the pointer where it plays now; drag a handle (1/16 snap, ⌘ = free) moves its beat position;
  double-click or Delete removes it (a clip keeps two). Same commands as the arrangement's markers.
- **Transients** ("edit peaks"): detected ones (the engine's Beats detector, run on the summary
  worker) in grey, inserted ones in the accent tint. Double-click the strip or ⌘I inserts one, drag
  moves one, select + Delete deletes one, double-click a transient puts a warp marker exactly on it.
  Edits are project commands (`add_transient`, `move_transient`, `remove_transient`; a deleted
  detected transient is a mark with `on = false`), undoable, saved, synced, and Beats mode slices
  at the edited set.
- **Beats controls** (Sample box and clip bar, Beats mode only): Preserve (Transients, 1 Bar,
  1/2 … 1/32: where slices start), Transient Loop Mode (Loop Off / Loop Fwd / Back-Forth: what a
  slice does when slowed down past its end) and Transient Envelope (0–100, a fade over each
  slice; drag, double-click = 100). Command `set_clip_beats`, saved per clip, synced, and read
  from / written to `.als` (`TransientResolution`, `TransientLoopMode`, `TransientEnvelope`).
- **Clip gain envelope** (Envelopes ▸ Clip Gain): click adds a point (dB from the height), drag
  moves, double-click or Delete removes.
- **Right-click**: Warp From Here (markers on every transient after the pointer, each on the
  nearest 1/16 of the local tempo grid), Warp From Here (Straight) (the rest of the sample at the
  local tempo), Insert Warp Marker, Insert / Delete Transient, Set 1.1.1 Here (every marker
  shifts so the pointer's beat is 1.1.1), Clear Warp Markers (keeps the first and last),
  Spectrogram, Show Clip Gain Envelope. A menu action is one undo step.

## Model

`Track.transients: []Transient{ id, clip (content key), frame, on }`, kept like the gain points
(linked clips share them; copied with clips, mirrored by reverse; collab entity `transient`;
project file field `transients`, absent in older files). `project.mergeTransients(detected,
marks, out)` is the engine's rule; the editor applies the same rule and keeps the marks' ids.
