# R38: Which open-source engine for the synth station

Thread T3 · 2026-12-28 · decides the open part of D194 · repository facts read from the GitHub API on 2026-12-28.

**Choice: Surge XT 1.4.1's engine, without its GUI, plus 3DAW's own modular layer on top.**

## What the engine has to do

1. Sound quality at the level of current commercial synths, in more than one synthesis style.
2. Modular: several sources, several filters, routable modulation, an effects chain.
3. A licence that combines with AGPL-3.0-or-later (D183).
4. DSP that builds without the plugin framework and without the GUI.
5. Small enough to compile with `zig c++` in our own build, and realtime safe or close to it.

## Comparison

| Engine | Licence | State | Synthesis | Without its GUI? | Fit |
|---|---|---|---|---|---|
| **Surge XT** | GPL-3.0-or-later | v1.4.1, 2026-12-26; active | 12 oscillator types (classic, modern, wavetable, window, sine/FM2/FM3, string, twist, alias, S&H, audio in), 3 per scene × 2 scenes; two filters in 8 routings; waveshaper; 12 LFOs per scene; 16 effect slots | **Yes.** `src/common` has no JUCE or UI code; the project itself builds it for other hosts | **Chosen** |
| Vital | GPL-3.0 (name is a trademark) | Last push 2023-05-25 | Spectral wavetable, 3 oscillators, sampler | DSP is tied to JUCE types; one large codebase | Good sound, but unmaintained and costly to separate |
| Odin 2 | GPL-3.0 per R33; the API reports no recognised licence | Active | 3 oscillators (analog, wavetable, chip, FM, vector), mod matrix | DSP sits inside a JUCE plugin project | Smaller range than Surge |
| Dexed | GPL-3.0 | Active | 6-operator FM only | Its FM core is separable | One style; a later source for FM patches |
| ZynAddSubFX | GPL-2.0 (API) | Active | Additive, subtractive, pad | Engine separable, but large and its own message bus | "Or later" would need checking file by file |
| Cardinal / VCV-style | GPL-3.0 | Active | Hundreds of modules | A whole host with its own patch format | Better as an external CLAP plugin (R33) |
| sst-filters, sst-effects, sst-waveshapers, sst-basic-blocks | GPL-3.0 | Active | Building blocks, no voice engine | Header libraries | Surge uses them, so we get them too |

Not measured: we did not build or listen to the other engines side by side. The sound column is
their documented feature set; the choice rests on scope, maintenance, licence and how cleanly the
DSP separates. Surge's own numbers (tuning, aliasing, level, CPU) are measured in
`docs/tests/synth-station/report.md`.

## What we take, and what we leave

- Fetched as source by `src/synth/fetch-deps.sh` at a pinned commit, never committed. A build
  without it still compiles and shows the device as unavailable.
- Left out: the GUI, JUCE, SQLite patch database, Lua scripting, Airwindows ports, and all factory
  patches and wavetables. We found no clear licence statement for the factory and third-party
  content, so none of it is included; our presets and wavetables are our own.
- Changed by our patches in `src/synth/patches/` (GPL-3.0-or-later, like the engine): locks and
  list allocations on the audio path removed, random generators given fixed seeds.

## Consequences

- The engine renders in blocks of 32 frames. 3DAW's automation grid is also 32 samples, so the
  station runs on that grid with a fixed 32-sample latency, compensated like any other device.
- The combined program is under AGPL-3.0-or-later with GPL-3.0-or-later parts, as D183 allows.
  Notices are in `THIRD_PARTY_NOTICES.md`.
