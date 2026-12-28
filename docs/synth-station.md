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
Station** (maximise it for the full screen). Three designs show the same sound, one click apart at
the top; switching never changes a parameter. Each works in any look, and the rack and the area each
remember their own.

| Design | For |
|---|---|
| **Page** | Everything at once, in sections you can resize and rearrange. In the low rack it shows as many as fit, with tabs for the rest |
| **Patch** | The sound as boxes and cables: what plays into what, and what moves what. The chosen box opens in full at the side |
| **Play** | Sounds, a pad over two macros, eight large macros with what they move, the main tone controls, a big keyboard |

### In every design

| Do | How |
|---|---|
| Change a value | Drag a knob (Shift = fine), scroll, ⌘-click = automation lane |
| Reset, copy, paste, type | Double-click; ⌘C and ⌘V over the control; Return or a digit, then for example `1.2 kHz`, `250 ms`, `-6 dB` |
| Set a cable's depth | Drag the dot at the knob, or the row in Modulation; it can be typed too. Double-click the dot removes the cable |
| Shape the filter, an envelope | Drag in its display |
| Try presets | The name at the top; pick a category, press a sound to load it and hold to hear it. A round of browsing is one undo step |

### Page

| Do | How |
|---|---|
| See all of a section | The corner button on its title; again to go back |
| Resize | Drag the gap between sections; double-click it to put it back |
| Rearrange | Drag a section's title onto another: they swap |
| Make a cable | Drag a source chip (LFO 1, Amp Env, Velocity, M1 …) onto a knob |
| See where a source goes | Click its chip: every knob it can move shows a dot, filled where a cable is |

### Patch

Only what is on is shown; the places follow the signal, so there is nothing to tidy up.

| Do | How |
|---|---|
| Add a module | **+ Add module**, or **+ Effect** where the effect should go |
| Remove one | The × on its title |
| Move an effect | Drag its title onto another effect, or onto **+ Effect** of another chain. The rest close up; its cables follow |
| Modulate | Drag a blue plug onto any control. The number on the cable is its depth: drag it up or down, double-click to unplug |
| Choose an oscillator's filter | Drag its orange plug onto a filter or Voice; × on a cable takes that end off |

An effect that has automation, or that a 3DAW modulator moves, stays where it is: those point at the
slot, and would otherwise move something else.

### Your own layouts

The list beside the designs saves the design, sizes and places under a name (up to 8). It never holds
the sound. Layouts, the chosen scene and the tabs belong to you, not to the project, and are kept
between sessions.

### The HUD look

**Layouts ▸ Looks ▸ Vantage HUD** puts the whole app in a near-future look; a panel can also wear it
alone. In the station it adds brackets around the section under the pointer, a line under Envelopes,
LFOs and Output that fills with what they do, square cables in Patch, and a sight with numbers on
Play's pad. Nothing changes place. **Layouts ▸ Motion** turns its two short movements down or off.
Why it looks so: [ux/hud-look-study.md](ux/hud-look-study.md).

### What the pictures mean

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
| Panel, page design | `src/ui/station_ui.zig` |
| Patch and Play designs, saved layouts | `src/ui/station_patch.zig`, `station_play.zig`, `station_layout.zig` |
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
