# Synth Station

A native, modular synth (D194). It is a normal 3DAW instrument: put it on a MIDI track with ⌘K
"Synth Station" or from the browser, or over MCP with `instrument_set {kind: "station"}`.

The sound engine is the open-source engine of Surge XT 1.4.1 (GPL-3.0-or-later), built without its
GUI, patches or wavetables; why this one is in
[research/R38-synth-engine.md](research/R38-synth-engine.md). The panel, the wavetables, the
presets and the modulation cables' storage are 3DAW's own. Licences: `THIRD_PARTY_NOTICES.md`.

## Getting the engine

The engine's source is not in the repository. Fetch it once, then build as usual:

```bash
src/synth/fetch-deps.sh
```

Without it 3DAW still builds and runs. The device is there, says so in its panel, keeps every
setting in the project, and is silent. The web build has no engine either.

## The sound

- Two **scenes** (A, B), alone, split over the keyboard or layered (Voice: scene mode). Each has
  three oscillators, noise, ring modulation, a waveshaper, two filters, two envelopes, and 6 voice
  LFOs + 6 scene LFOs.
- **Oscillators**: Classic, Sine, Wavetable, S&H Noise, FM2, FM3, Window, Modern, String, Twist,
  Alias. Wavetable and Window play 3DAW's own 12 tables.
- **Effects**: 16 slots: four inserts per scene, four sends, four on the output.
- **Cables** (48): any of the engine's sources (LFOs, envelopes, velocity, key, wheel, pressure,
  random, 8 macros …) to any parameter that can be modulated.
- Around that, everything 3DAW has: automation lanes, 3DAW's modulators and macros, MCP parameter
  tools, undo, collab.

## The panel

The panel is in the device rack, and as an area of its own: set any area's editor to **Synth
Station** (maximise it for the full screen). Given room it shows every section; low, it shows as
many as fit, with tabs for the rest.

| Do | How |
|---|---|
| Change a value | Drag a knob (Shift = fine), scroll, double-click = default, ⌘-click = automation lane |
| See all of a section | The corner button on its title; again to go back |
| Make a cable | Drag a source chip (LFO 1, Amp Env, Velocity, M1 …) onto a knob |
| Set a cable's depth | Drag the dot at the knob, or the row in Modulation. Double-click the dot removes it |
| See where a source goes | Click its chip: every knob it can move shows a dot, filled where a cable is |
| Shape the filter | Drag in its display: left/right cutoff, up/down resonance |
| Shape an envelope | Drag its points |
| Try presets | The name at the top; pick a category, press a sound to load it and hold to hear it. A round of browsing is one undo step |

The ring outside a knob is the cables' depth, the bright dot on it the value right now. The filter
display shows the ideal curve of the filter type over the live spectrum; it is a picture of the
setting, not a measurement of the engine's filter.

## Presets

46 original sounds in 8 categories (bass, lead, pad, keys, pluck, drums, texture, FX), in
`src/core/station_presets.zig`. Their macros agree: M1 opens the sound, M2 moves it, M3 makes it
rougher, M4 adds space. A test renders each one and fails on silence, clipping, DC, a loudness out
of range or a sound that does not end. None of the engine's factory content is included.

## For developers

| Part | Where |
|---|---|
| Parameters (965), names, types, cables | `src/core/station.zig`, `station_table.zig` (made by `scripts/gen_station_table.py`) |
| Wavetables, presets | `src/core/station_waves.zig`, `station_presets.zig` |
| C ABI around the engine, patches, fetch script | `src/synth/` |
| Device: engine lifecycle, notes, live readout | `src/engine/station.zig` |
| Panel | `src/ui/station_ui.zig` |
| Tests | `src/engine/station_tests.zig`, `src/ui/station_test.zig`, `scripts/usertest_synth_station.py` |

- Parameter indices are saved in projects: only ever append.
- A change of structure (an oscillator, filter or effect type, a wavetable) builds a new engine on
  the control thread; the audio thread cross-fades to it. Everything else is applied per block.
- The engine works in blocks of 32 samples. The device reports 32 samples of latency, which 3DAW
  compensates; a note's start is placed to that grid.
- Random parts draw from a generator of the engine's own, seeded per note from its place in the song
  (never the process's `rand`, which the engine would seed with the time), so realtime and offline
  renders from the same start are bit-identical. Exception: after a stop in realtime, the noise inside
  the tape and spring effects goes on from where it was instead of starting over.
