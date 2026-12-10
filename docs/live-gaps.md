# Live workflow gaps: punch, warp markers, tap tempo, Capture MIDI, crossfader, Complex Pro HQ

Five Ableton Live workflows 3DAW lacked, plus R26's HQ stretch as a sixth warp mode. Clean-room:
the behaviour comes from Live's public manual and our research (R1, R18, R25, R26); no Live code,
files or UI art. User test and A/B: [`docs/tests/live-gaps/report.md`](tests/live-gaps/report.md).

## Punch-In / Punch-Out

- Two switches flank LOOP in the control bar. The loop brace is the punch range, whether or not
  the Loop switch is on.
- **Punch-In:** recording starts only at the brace start. Record pressed earlier plays the
  pre-roll and arms (the record button lights); record pressed inside the brace starts at once.
- **Punch-Out:** recording ends at the brace end; playback goes on.
- Both are in the engine (`TransportCmd.set_punch`), so every way of recording obeys them (F9,
  the record button, `transport_record`, count-in), sample-accurate inside a block. The start and
  end are moved by the input compensation, so the take lands exactly on the brace.
- A switch turned on with no brace gets the 4-bar default brace, as LOOP does.
- Like the loop, the switches are app state (not saved in the project yet).
- With Loop on and Punch-Out, recording stops at the brace end (one take per press); Live's
  take-per-pass loop recording with punch is a later step.
- MCP: `transport_punch {in, out}`; `status_get.punch`.

## Warp markers

A warped audio clip shows its markers on the arrangement clip, as handles at the top of the
waveform (`src/ui/warp_ui.zig`).

| Action | What happens |
|---|---|
| Double-click the waveform | A marker there: it pins the source frame under the pointer to that beat; nothing moves yet. |
| Drag a handle | The pinned frame moves in time; the audio on either side stretches between the neighbouring markers (snaps to the grid, ⌘ = free). One undo step. It cannot pass a neighbour. |
| Double-click a handle, or click it + Delete | The marker goes. A warped clip keeps at least two. |
| Esc | Deselects the marker. |

The engine already stretched between markers (`graph.compileWarp`, R13); this adds the editing.
MCP: `warp_marker_add`, `warp_marker_move`, `warp_marker_remove`; tree ids
`arrangement.warp_marker.<id>`.

## Complex Pro HQ (sixth warp mode)

- `WarpMode.complex_pro_hq` runs R26's phase vocoder with a window per band (`dsp.stretch`
  `.hq`: 32768 points below ~300 Hz, 16384 to ~600 Hz, 8192 to ~1.9 kHz, the Complex Pro voice
  above; docs/tests/complexpro-bands). For sustained harmonic, microtonal and pad material.
- Picked per clip in the clip bar (the mode button cycles to "Complex Pro HQ") or with
  `clip_set_warp {mode: "complex_pro_hq"}`; also offered as Settings ▸ Record ▸ Default warp mode.
- Saved in `project.json` (an older 3DAW cannot read a project that uses it).
- `.als`: import never picks it (Live has no such mode); export writes it as Complex Pro (6).
- Defaults are unchanged (Complex for new warps, Settings ▸ Record's default for recordings).
- Limit found while wiring it: HQ resolves partials about 3 bins of its 8192 window apart
  (≈ 19 Hz at 48 kHz) and keeps their levels where Complex Pro smears them (220 + 247 Hz at 1.5×:
  HQ ±0.1 dB, Complex Pro −9 dB; a 19-TET cluster on 300 Hz: 0.01 dB against 2.6 dB mean
  error). A pair 13 Hz apart (220 + 233 Hz) merges: the weaker partial is lost (Complex Pro
  keeps both, about 6 dB down); on a 19-TET cluster on 150 Hz HQ loses 2 of 9 partials,
  Complex Pro 4. Choosing the window per band (R26 §5) is the next step.
- Engine: 8 HQ voices per renderer (~1.3 MiB each, preallocated); the low-band onsets
  (`lowOnsets`) are cached next to the plain onsets. About 2.2× Complex Pro's CPU (R26).

## Tap Tempo

- A TAP button left of the tempo field, and the **T** key (Live leaves it unbound by default).
- From the second tap the tempo is 60 s over the average of the last (up to four) intervals; a
  pause over 2 s starts over. A run of taps is one undo step.
- MCP: `transport_tap_tempo {at_ms}` (scripted taps pass their own times).

## Capture MIDI

- The engine reports every live MIDI input message, recording or not, to a ring
  (`midi.CapMsg`: a free-running frame clock, the song tick, whether the transport ran). The app
  keeps the last 10 minutes (at most 8192 messages).
- The Capture button (right of Record) turns the last phrase into a looping MIDI clip, one undo
  step, on the selected MIDI track, else the first armed MIDI track, else the first MIDI track.
  The last phrase reaches back to the first silence over 8 s, in one transport state.
- **Transport running:** notes keep their song positions; the clip spans whole bars around them.
- **Transport stopped:** the tempo is guessed and set. Onsets (chords merged) give the most common
  interval, which is folded into 80–160 BPM and refined by a least-squares fit to a sixteenth
  grid. The first note lands on the clip start at the playhead's bar, and the loop is a power of
  two bars.
- What was captured is used up.
- MCP: `midi_capture {track}`; `midi_input_send {events, tail_ms}` plays messages into the live
  input (headless, the engine runs between them).

## Crossfader

- Each mixer strip has **A** and **B** keys (Live's crossfader assign). Click again to clear.
- Main's strip has the crossfader: drag it, Shift for fine, double-click to centre.
- An assigned track's output to Main follows the crossfader, post-fader. Sends are not
  affected, and Main itself never is.
- Curves (`XfadeCurve`):
  - `dipless` (the default): both sides at full in the centre;
  - `constant_power`: −3 dB each in the centre;
  - `linear`: −6 dB each in the centre.
  Live has seven curves.
- Saved in the project (`Track.xfade`, `crossfader`, `xfade_curve`). Not automatable yet; not
  read from or written to `.als` yet.
- MCP: `track_set_xfade {track, side}`, `crossfader_set {value, curve}`.

## Control bar on narrow windows

Below 1180 pt the control bar keeps its old layout: Capture, Punch-In/Out and TAP give way so
the workspace tabs keep their room (D96). They stay on T, ⌘K and MCP.
