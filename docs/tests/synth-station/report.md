# Synth Station: report (steps 1 to 5, the presets, and the LFO editors)

Engine, embedding, presets, the modular panel with its patch view, three designs and saved layouts.
The HUD look has its own study: [docs/ux/hud-look-study.md](../../ux/hud-look-study.md). Guide:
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

24 of 24 checks pass (`results.json`), among them: no knobs or modules overlap; a typed "1.5 kHz"
arrives, double-click resets, copy and paste work; switching designs leaves the project untouched; a
cable is made by dragging in Page and in Patch; an effect is added and carried to the front of its
chain; the pad moves two macros; a named layout is still there after quitting and starting again.

| | |
|---|---|
| ![page](shots/06-playing.png) Page, playing | ![patch](shots/17-patch-edited.png) Patch |
| ![play](shots/18-play.png) Play | ![own layout](shots/20-layout-own.png) A layout of one's own |
| ![light patch](shots/21-look-studio-light.png) Patch in a light look | ![black page](shots/22-look-terminal.png) Page in a black look |
| ![rack patch](shots/24-rack-patch.png) Patch in the rack | ![rack play](shots/25-rack-play.png) Play in the rack |
| ![presets](shots/03-presets.png) Presets | ![no engine](shots/26-engine-missing.png) A build without the engine (older panel) |

The panel's own tests (`src/ui/station_test.zig`) draw every design at three sizes with every fifth
preset, and check that each patch edit is one undo step.

## HUD look (`scripts/usertest_hud_look.py`, offscreen, no sound)

7 of 7 checks pass: the look is listed, has no contrast warnings, moves none of the app's controls, and
is still when nothing changes; the look and Motion ▸ Off are still there after a restart.

| | |
|---|---|
| ![page](../hud-look/shots/07-station-page.png) Page | ![patch](../hud-look/shots/08-station-patch.png) Patch |
| ![play](../hud-look/shots/09-station-play.png) Play | ![app](../hud-look/shots/01-arrangement-devices.png) The whole app |
| ![one panel](../hud-look/shots/06-one-panel-in-classic.png) One panel, the app in Classic | ![light](../hud-look/shots/11-station-light-colours.png) The look in light colours |

## Steps and Drawn LFOs (`scripts/usertest_station_lfo.py`, offscreen, no sound)

18 of 18 checks pass (`lfo/results.json`): one stroke sets all steps and is one undo step; count, glide,
random; points added, moved, bent; one line's type; a ready-made shape; the same edit in Patch and over
MCP; a drawn gate on the volume moves the level. The engine's output is compared with the curve:

| What | Result |
|---|---|
| Drawn LFO against its curve | within 0.011 of ±1 (the engine's rate table drifts slightly in phase) |
| Stepped LFO against its steps | exact, except within 0.3 % of a cycle at a jump |
| Realtime = offline with both, allocations on the audio thread | bit-identical, none |

| | |
|---|---|
| ![steps](lfo/shots/03-steps-big.png) Steps, expanded | ![drawn](lfo/shots/06-drawn-big.png) Drawn, expanded |
| ![shapes](lfo/shots/05-shapes.png) Ready-made shapes | ![page](lfo/shots/08-playing.png) On the Page, playing |
| ![patch](lfo/shots/10-hud-patch.png) On a Patch module, HUD look | ![hud](lfo/shots/12-hud-steps.png) Steps, HUD look |

## Tests

Full suite with `main` merged in (`zig build test`): exit 0, 118/118 steps, 1252 of 1273 tests passed,
21 skipped, none failed. The run before it had one failure, the Link test "alone, Play starts at once",
which needs to be the only one on the network; another session was running tests at the time.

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

- Any curve on the timeline lost its line types (Hold, Smooth …) while one of its points was dragged,
  and after an undo that changed only points (`overlay` in `src/core/schema.zig`; an older bug, fixed
  here with a test).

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
- **The three designs are three ways of working**, not recolours: all controls, the signal's way, and
  performing. All take the app's look or the panel's own (D196).
- **Patch view places are computed**, not free: it stays tidy, needs nothing saved, and collaborators
  see the same picture. Only what is on is shown.
- **An effect with automation or a 3DAW modulator on it cannot be moved**, because both address the
  slot. Moving those along would need a new kind of edit.
- **Layouts are per user**, in the workspace's preferences, not in the project; the rack keeps its own
  choice of design.
- **The HUD look is a look of the app**, not a fourth design of the station: it works everywhere and on
  any panel, and the three designs keep their targets.
- **Violet is its main colour**, since red already means record and yellow and cyan are the usual
  choice for this style.
- **No interface sounds and no glitch effects**: both would be taken for faults in an audio tool.
- **Motion is a setting for the whole app** (Layouts ▸ Motion), so it also covers Alien Studio.
- **A drawn LFO is stored as one of the timeline's curves**, hosted by the station, not as parameters: undo,
  sync, saving and `curve_edit` came with it, and no parameter was used up.
- **One cycle of a Steps LFO is the whole pattern**, so Rate sets the pattern's length, not a step's.
- **At most 31 steps**: a curve holds 32 points.
- **Steps and Drawn share one curve per LFO.** Drawn shows the steps as they are; Steps plays a drawn curve
  as 16 steps, and changes it only when you edit.
- **Presets hold no curves**, and loading one leaves yours alone.
- **Filter cables follow a measurement of the engine**: in the serial routings "Both" sounds the same
  as "Filter 1", so no cable past filter 1 is drawn. A test holds this.

## Not finished

- The HUD look was not tried with colour-blind viewers or by people using it. Four of the eight
  sources for its study could not be opened.
- The formula LFO is not offered: it needs the engine's script language, which is not in the build.
- The step sequencer has no per-step retrigger or shuffle, which the engine's own has.
- Drawn curves cannot be saved as one's own shapes from the station; the timeline's curve bar can.
- The oscillator with audio input, and the effects for Airwindows, convolution and audio input, are
  not offered.
- The web build has no engine.
- After a stop in realtime, the noise inside the tape and spring effects does not start over, so a
  second playback can differ from an export in that noise.
- Notes start on a grid of 32 samples (0.7 ms at 48 kHz).
- The presets were judged by measurements only; nobody has listened to them.
- In the low rack the patch view needs scrolling to reach the modulation sources.

## Seen, not changed

- With an area maximised, the dividers of the hidden areas are still drawn: a vertical line crosses
  the full-size panel (`emitChrome` in `src/ui/areas_view.zig`).
- `zig build ports` is broken on `main`, see above.
