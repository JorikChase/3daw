# Clip View (audio and MIDI clips)

A Live-style Clip View in the detail area, clean-room from Live's manual ("Clip View", "Audio
Clips, Tempo, and Warping"). Code: `src/ui/clip_view_ui.zig`, tests `src/ui/clip_view_test.zig`,
user test `scripts/usertest_clip_view.py` → `docs/tests/clip-view/`.

## Where it lives

The detail area has two slots, Devices and Clip (`View.bottom`: `.devices` / `.piano`). The Clip
slot shows the selected clip: an audio clip in the Clip View, a MIDI clip in the MIDI Clip View
(the boxes and the embedded piano roll, below). It opens by:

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

# MIDI Clip View

Live's MIDI Clip View, clean-room from Live's manual ("Clip View", "Editing MIDI"). Code:
`src/ui/clip_view_midi.zig` (boxes, loop bar, input), the piano roll embedded from
`src/ui/piano_ui.zig`; tests `src/ui/clip_view_midi_test.zig`, the `clip_view_midi` state of
`src/ui/responsive_test.zig`; user test `scripts/usertest_clip_view_midi.py` →
`docs/tests/clip-view-midi/`.

A MIDI clip opened in the Clip slot (double-click it, or select it while the slot shows) gets the
clip boxes on the left, built exactly like the audio Clip View's (the device panels' header, rows
and hairlines; a header click folds a box; a narrow detail area folds the rightmost boxes so the
note editor keeps 380 pt), and the piano roll on the right as the note editor: D93's button-like
notes, the tools strip, the lane. Its toolbar (Draw / Select, scale, chord, ghosts) moves into the
Clip View's title row. The **Boxes** chip in the title row hides the boxes: the plain piano roll as it
was (its toolbar gets the same chip to bring them back). `Layout.pr_inset` / `pr_embed` carry the
boxes' width to everything that places the piano roll (`piano.area(L)`).

| Box | Rows |
|---|---|
| Clip | Name (click: rename), Colour (the clip colour menu), Signature, Groove (the project's), Scale (root + mode: the control bar's key / scale, shared), Fold, Loop, Start, Loop start / end (± a beat), Length |
| Notes | the target (selected notes, else all), Transpose −8va / −1 / +1 / +8va (scale degrees while a scale is set), Fit to Scale (Live 12; nearest scale key, ties down), Invert, Rev., Legato, ÷2, ×2, Dupl. Loop. **»** opens the expanded view: Velocity, Vel. range, Chance, Release of the selected notes (drag, double-click resets; * = the notes differ), MPE (the track's MPE output) and the count of notes with expression |
| Envelopes | Device: Note Expression / MIDI Ctrl / Mixer / each device on the track; Control: Velocity, Release Vel., Pitch Bend, Pressure, Slide (per-note MPE curves) · CC n (± and a cycle of common CCs) · Volume, Pan · the device's parameters. The lane under the notes edits the choice; Points + Clear for automation inside the clip |
| Launch | Session clips only: Mode, Quantize, Legato, Loop (`set_clip_launch`) |

Every Notes action is one command (`edit_notes`, `transform_notes`, `legato_notes`; Dupl. Loop is
`add_notes` + `set_clip_loop` (+ a trim) under one coalesce key), so one undo step.

**Loop bar** (over the note editor's ruler, as in the sample editor): start marker **S** (the
clip's offset: loop off it trims from the left, the clip stays put; loop on it moves the start
inside the loop), end marker **E** (loop off), the loop brace (drag an end or the whole brace).
Positions snap to the piano roll's grid (⌘ = free); the loop region is tinted through the grid.

**Model:** `Note.chance` (0..1, default 1) and `Note.vel_range` (−1..1, default 0), edited with
`edit_notes` (`chance`, `vel_range`), saved (absent in older files = the defaults), synced (collab
limits) and named for MCP. The engine (`engine/midi.zig`) rolls both per note and per pass from a
hash of the note id and the pass's song tick: a note with chance c plays on about c of its passes,
at a velocity between `velocity` and `velocity + vel_range`; the same in realtime and offline
renders (Live rolls them live).

**Not yet (as Live):** clip-owned envelopes that move with the clip and loop on their own (the
Envelopes box edits the track's automation inside the clip's window and the per-note MPE curves),
a per-clip signature, groove or scale (the project's / the control bar's are shown).
