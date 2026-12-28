# Synth Station: report (first part)

Steps 1 and 2 of the plan (engine choice, embedding), a basic usable panel and the presets. The
panel's other designs and the HUD look are not started. Guide:
[docs/synth-station.md](../../synth-station.md).

## Sound (measured in code, `src/engine/station_tests.zig`)

| What | Result |
|---|---|
| Realtime = offline, 1 and 4 workers, odd block sizes, with automation and a 3DAW LFO | bit-identical |
| Every oscillator, effect and shaper type, rendered again over a second later beside another station | bit-identical |
| Allocations on the audio thread, every oscillator and effect type | none |
| Tuning, three octaves; also 44.1, 88.2 and 96 kHz | within 2 cents |
| Pitch bend, per-note tuning, MPE bend on one channel only | within 5 cents |
| Worst alias of a C7 saw below 16 kHz | −133 dB under the fundamental |
| CPU per voice (saw + filter, 48 kHz) | 0.25 to 0.35 % of one core (busy machine) |
| Building an engine (off the audio thread) | 4.5 to 9 ms |
| 46 presets | none silent, none clips (highest peak −3.7 dB), DC under 0.003, all end |

`TDAW_PRESETS=1 zig build test-engine -Dtest-filter="every preset"` prints each preset's level.

## Panel (`scripts/usertest_synth_station.py`, offscreen, no sound)

All checks pass (`results.json`): the panel in the rack (72 controls) and as an area (225), no knobs
overlapping, a preset loads and is one undo step, a cable is made by dragging, a clip plays and the
scope, spectrum and live dots move.

| | |
|---|---|
| ![rack](shots/01-rack.png) In the device rack | ![playing](shots/06-playing.png) Full panel, playing |
| ![presets](shots/03-presets.png) Presets | ![no engine](shots/20-engine-missing.png) A build without the engine |

## Tests

Full suite with `main` merged in (`zig build test`): exit 0, 118/118 steps, 1187 of 1208 tests passed,
21 skipped, none failed.

- Built from a clean copy without the engine's source: 3DAW compiles, the device is silent and
  says so. The web build compiles.
- `zig build ports` fails with the same five errors on `main` without this work (`ui_srcmap`, and
  Zig's `c.zig` on Windows).

## Bugs found on the way

- **Renders were not repeatable.** The engine seeds C's `rand` with the time when it is built, and
  every oscillator uses it: two engines built in different seconds sounded slightly different, so an
  export would not have matched playback. The first tests missed it because they finished within one
  second; the full suite caught it. Each engine has its own fixed-seed generator now, and a test
  renders every oscillator, effect and shaper type twice, more than a second apart, with a second
  station playing in between.
- The engine loaded its default wavetables in the first audio block (13 allocations, and 3DAW's own
  tables were overwritten). Loaded at creation now.
- Presets with a mono mode were silent when a note came right after loading.
- A live or preview note pressed and released within one audio block hung, on **every** instrument
  (`src/engine/render.zig`; an older bug, fixed here with a test).

## Choices I made

- **Surge XT 1.4.1's engine**, without GUI, patches or wavetables (R38). Patched for realtime use;
  the patches are in `src/synth/patches`.
- **965 parameters on the native-FX path**, so `max_params` grew from 128 to 1024. Only the Synth
  Station writes the keys above 128 in projects and collab.
- **48 cables of our own** instead of the engine's lists: that makes a cable ordinary parameters,
  with undo, sync and automation of its depth.
- **32 samples of latency**, compensated: the engine works in blocks of 32.
- **Type changes rebuild the engine** off the audio thread with a cross-fade, rather than switching
  types while playing.
- **Drums may be louder** (limit −8 dB instead of −11): a held 808-style boom, "Long Boom", is
  −9.3 dB, about 6 dB above the next loudest preset.
- **No factory content** of the engine: own wavetables and presets only.
- The panel takes the app's theme, and any section can fill it, instead of nested pages.

## Not finished

- Steps 3 to 5: the full modular panel with a patch view, at least three switchable designs, the
  HUD study and look.
- No editor for the step-sequencer, drawn (MSEG) and formula LFO shapes; they are hidden from the
  list. The oscillator with audio input, and the effects for Airwindows, convolution and audio
  input, are not offered.
- The web build has no engine.
- After a stop in realtime, the noise inside the tape and spring effects does not start over, so a
  second playback can differ from an export in that noise.
- Notes start on a grid of 32 samples (0.7 ms at 48 kHz).
- The presets were judged by measurements only; nobody has listened to them.
- The chosen section, scene and tabs of the panel are not saved between sessions.

## Seen, not changed

- With an area maximised, the dividers of the hidden areas are still drawn: a vertical line crosses
  the full-size panel (`emitChrome` in `src/ui/areas_view.zig`).
- `zig build ports` is broken on `main`, see above.
