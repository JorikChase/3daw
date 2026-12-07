# M5 pitch: hard-tune pitch correction device

2026-12-07 · branch `claude/m5-pitch-63eca5` · decisions D6, D16, D18, D36, D51, D52 · every edit is a `core.Command`

Goal: a realtime pitch-correction device in the rack. It detects the pitch of a vocal, pulls it to the nearest note of a key and scale, and gives the classic hard-tune sound at retune speed 0. It is a 3DAW device, not a clone (D6): we match the feature set and never copy names or looks.

## Plan and status

| # | Step | Where | Status |
|---|---|---|---|
| 1 | Detection: pYIN from the papers, realtime, with a voiced/unvoiced decision | `src/dsp/pyin.zig` | done |
| 2 | Correction (key/scale/chromatic/forced note, speed, humanize) and shifting (PSOLA with formant control); compare against `dsp.stretch` | `src/dsp/tune.zig` | done |
| 3 | Device: an M5 FX kind (`DeviceKind.tune`, param table `core.fx.tune`, `set_fx_param`), run by `engine/fx.zig` (FxBox, latency for PDC, automation/modulation), live readout through the FX meter slots, generic FX panel + readout row, ⌘K | `core/fx.zig`, `core/project.zig`, `engine/fx.zig`, `ui/{fx_ui,tune_ui}.zig`, `app/palette.zig` | done (rebased onto the FX suite's model 2026-12-07) |
| 4 | Golden tests: +30 c sine on pitch at speed 0, vibrato flattened, unvoiced input unchanged | `src/dsp/tune.zig`, `src/engine/tests.zig` | done |
| — | MIDI-note target from a sidechain / MIDI track | `Params.target_note` exists in the DSP | not wired (gap) |

## How it works

### Detection (`dsp.pyin.Detector`)

Built from the published papers. No code was copied.
- de Cheveigné & Kawahara 2002 (YIN): difference function, cumulative-mean-normalised d′(τ), parabolic refinement.
- Mauch & Dixon 2014 (pYIN): a Beta(2, 18) prior over 100 thresholds (mean 0.1) turns each frame into (period, probability) candidates. The global minimum gets probability × 0.01 for thresholds with no dip below them. An HMM over 5 bins per semitone (70–1600 Hz, 272 bins) × voiced/unvoiced uses the paper's values: triangular pitch transitions ±25 bins, voicing switch probability 0.01, and yin-trust 0.5.

Changes for realtime use:
- The HMM runs as a forward filter, not offline Viterbi. The pitch is the candidate nearest the most probable voiced bin, and a frame is voiced when P(voiced) > 0.5.
- d(τ) is computed as one cross-correlation through `dsp.fft` plus prefix sums of energy: three FFTs per frame of 2048 samples at 48 kHz.
- Frames: W = 512 samples (scaled with the rate), lags up to fs/70 Hz, hop 256 (5.3 ms at 48 kHz).
- Frames below −80 dBFS RMS carry no pitch evidence.
- Every sample goes through `push`, so the result never depends on block size.

### Correction (`dsp.tune.Corrector`, once per frame)

- Target note:
  - Detected pitch → MIDI note number (A4 = 440 Hz).
  - The nearest note allowed by key + scale. Scales: chromatic, major, minor, harmonic minor, dorian, mixolydian, major/minor pentatonic, blues.
  - Or a forced note (`target_note`, meant for MIDI input later).
  - Hysteresis: a held note lets go only when another allowed note is closer by 0.15 semitones, so a pitch sitting between two notes does not flip.
- Retune speed: the correction (target − detected, in semitones) follows its target through a one-pole filter with time constant `speed_ms`.
  - 0 = instant, the classic hard-tune sound.
  - A new phrase (unvoiced → voiced) snaps to its note at once.
- Humanize: on sustained notes only, the time constant grows by up to `humanize` × 300 ms over 300 ms of holding. Short notes stay hard-tuned.
- The correction is clamped to ±4 semitones. The shifter's overlap and the latency are sized for that.

### Shifting (`dsp.tune.Tune`): pitch-synchronous overlap-add (TD-PSOLA)

- Grains:
  - Each grain is two periods long, Hann windowed, read around analysis marks spaced one period apart.
  - Grains are overlap-added at synthesis marks spaced period / ratio apart.
  - The output is normalised by the summed window, so ratio 1 reconstructs the input.
  - Grain reads use 4-point Hermite interpolation.
- Formant (0..1):
  - A grain read at speed 1 keeps the spectral envelope: formants preserved, `formant` = 1.
  - At `formant` < 1, grains are read at ratio^(1 − formant), which moves the formants with the pitch. 0 sounds like resampling.
- Unvoiced input bypasses the shifter. A 5 ms linear crossfade goes to the dry signal, delayed by the same latency. Settled on "unvoiced", the output is the input, bit for bit.
- Stereo: one detection on the mid signal, and the same marks for both channels, so the image stays coherent.
- Detection results are kept per frame with their analysis-centre time (a ring of 64). Grains and the voicing crossfade look up the frame that describes their own position in time, so pitch and audio stay aligned.

### Latency and PDC

`latency()` = ceil(2.3 · fs / 70) + 2 samples: **1580 samples at 48 kHz (32.9 ms)**, 1451 at 44.1 kHz. It covers one grain half-length at the lowest ratio plus one period of lookahead. The engine adds it to the track's latency, exactly like a plugin's. A bypassed device adds none, and the graph recomputes PDC.

## Model, engine, UI, files

The device uses the M5 FX suite's model end to end. There is one way to store, address, run and draw built-in device params.

**Core.**
- `DeviceKind.tune`, and `fxKind(.tune) = .tune`.
- The params live in `Device.fx` as real values. Indices are in `core.fx.tune`:

| # | Param | Range |
|---|---|---|
| 0 | Key | choice C … B |
| 1 | Scale | choice: Chromatic, Major, Minor, Harmonic minor, Dorian, Mixolydian, Major pentatonic, Minor pentatonic, Blues |
| 2 | Retune speed | 0–400 ms, linear |
| 3 | Humanize | 0–1 |
| 4 | Mix | 0–1 |
| 5 | Formant | 0–1 |

- Edits go through `set_fx_param`. Defaults, clamping, normalised ↔ real and display text all come from the spec table, so automation, modulators, MCP and collaborators address `ParamAddr{ device, i }` like every FX param (D51/D52).

**Engine** (`engine/fx.zig`):
- `FxBox.st = .tune`: a heap `dsp.tune.Tune`, pooled per device id.
- `latencyOf(.tune)` = `dsp.tune.Tune.latencyFor(fs)`, which feeds the FX chain latency and PDC.
- `process` runs `Tune.process(dsp.tune.paramsOf(params))` with automated or modulated values per chunk.
- The audio thread writes the readout into the box's three meter slots: detected Hz, corrected Hz, target note. `FxBox.tuneReadout()` decodes them.

**UI:**
- The generic FX panel (`ui/fx_ui.zig`) draws the six param rows (click, drag, wheel, double-click reset; choices cycle).
- `ui/tune_ui.zig` adds the header readout: detected Hz with note and cents, a ±100-cent meter, and corrected Hz. It reads `Status.fx_gr`, which the app fills for tune devices too. D36: nothing is animated.
- ⌘K finds "Tune" ("autotune", "pitch", "vocal" …).

**MCP.** `device_add {kind:"tune"}` and `fx_set_param {device, param, value}`. The param list is in `core.fx.mcp_doc`, which is generated from the table.

**Project file and collab.** No changes beyond the FX suite's: `devices[].fx` carries the values and core clamps them on edit and load.

## Measurements

All numbers are at 48 kHz, from the tests (Debug build). The comparison uses ReleaseFast (`TDAW_BENCH=1 zig build test-dsp -Doptimize=ReleaseFast`).

**Detection:**

| Case | Result |
|---|---|
| Sines and harmonic tones, 82–1318 Hz, at 44.1/48/96 kHz | every frame voiced, error < 2 cents |
| Vibrato ±100 c at 5.5 Hz around 220 Hz | max error 1.23 c, mean 0.57 c |
| White noise at 0.5 / 0.05 / 0.001, and silence | 0 of 558 frames voiced |
| Tone → noise → tone | voicing correct on every frame outside the boundary guard |

**Golden tests:**

| Test | Result |
|---|---|
| Sine at A3 + 30 c, speed 0 | 219.999 Hz = −0.008 c. Per period, worst 0.016 c |
| Vibrato ±40 c at 5.5 Hz, speed 0 | in: 28.1 c rms, 39.9 c max → out: 1.55 c rms, 4.99 c max |
| White noise (unvoiced), stereo, 100-sample blocks | output = input delayed by 1580 samples, bit-exact |
| Block sizes 1 / 97 / 512 | identical output (offline == realtime) |
| +3 st on a vowel (formant at 900 Hz) | spectral centroid moves 22 c at formant 1, 265 c at formant 0 |
| Engine, offline render with mix automated 0 → 1 | mix 0 part = input exactly (PDC aligned). Mix 1 part = −0.008 c |
| Engine realtime, odd blocks (61, 1, 97, 128, 1024, 333) | equals the offline render delayed by the latency. Readout 223.85 Hz → 220.00 Hz, note 57 (A3) |
| Noise on a tune track + the same noise on a dry track | aligned sum, error below −120 dBFS (exact) |

### PSOLA vs `dsp.stretch` re-pitch (D18 refinement)

The same material went through both. The PV got the exact ratio ("oracle"), because it cannot follow a detector.

| | PSOLA + pYIN (ours, chosen) | stretch.Pv n = 4096 | stretch.Pv n = 1024 |
|---|---|---|---|
| Latency / lookahead | 1580 smp (32.9 ms), fixed | 3543 smp (73.8 ms) | 884 smp (18.4 ms) |
| Ratio can change every frame (needed to flatten vibrato) | yes (per grain) | no: a ratio change resets the voice (new key) | no |
| Formants on +3 st (centroid shift) | 22 c (preserved), adjustable to 265 c | 298 c (move with pitch) | 291 c |
| Accuracy on +30 c sine | −0.008 c (with detection) | 0.000 c (oracle ratio) | 0.001 c |
| CPU, one core, 10 s | 1.1–1.3 % stereo, detection included (varies run to run, up to 2 %) | 0.58 % mono | 0.84 % mono |
| Unvoiced material | bit-exact pass-through | always phase-vocoded (phasiness on breaths and consonants) | same |

The PV is the better tool for clips at a fixed transpose, where it stays. For correction it would need these three things:
- a streaming variant that follows a time-varying ratio;
- a formant step: cepstral envelope, divide out, shift, multiply back;
- a bypass for unvoiced frames.

PSOLA already does all three, in the time domain, with no phase artifacts on a single voice. Its known weakness is polyphonic or noisy input: grains repeat or drop whole periods. Hard-tune on a solo vocal is exactly where PSOLA is at home.

Rubber Band was not vendored. D18 asked for it only as a starting point, and our own code meets the goal. See A21.

## How to try it in the app

1. `zig build run`, select an audio track, then import a vocal: ⌘K → `import /path/to/vocal.wav` (lands at the playhead).
2. Select the track and press ⌘K, type "tune", Enter (adds the device to the selected track).
3. The default is chromatic at speed 0, which gives the hard-tune sound at once. Set **Key** and **Scale** to the song's key (for example A, Minor).
4. Play. The panel shows the detected pitch with its note and cents, and the corrected pitch, live.
5. For a natural sound: Speed 30–80 ms, Humanize 0.3–0.6. **Formant** at 0 gives the "chipmunk" colour on large corrections.
6. To automate, Cmd-click a param row for a lane, or arm AUTO and drag while playing. Over MCP: `device_add {"track":…, "kind":"tune"}`, then `fx_set_param {"device":…, "param":1, "value":2}` (Scale = Minor) and `{"param":0, "value":9}` (Key = A).
7. Live input: arm the track and monitor. The device runs while the transport is stopped, with 32.9 ms of added latency.

## Integrator notes

- Merged with main at e9f2d4d (FX suite, MIDI part 2, main track). On merge, the first version's parallel system was dropped: `Device.tune`, `set_tune`, `tune_params`, its own TuneBox/pool, automation fields, project file v5, collab rows and the `tune_set` tool. Tune is now one more FX kind.
- Changes in FX-suite code:
  - `core/fx.zig`: `Kind.tune`, the `tune` index struct, `key_names`, `scale_names`, `tune_specs`, one `specs` arm.
  - `engine/fx.zig`: `State.tune` (create, free), `latencyOf` and `process` arms, `FxBox.tuneReadout`, a doc line on the meter slots.
  - `ui/fx_ui.zig`: `kindName` arm, and one line in the header that calls `tune_ui.readout`.
  - `.tune` was added to the FX kind lists in `graph.zig`, `params_ui.zig`, `devices_ui.zig`, `app.zig` (including `fxGr`), `project_file.zig` and `collab/tests.zig`.
  - `palette.zig`: `Device.tune = 9`, plus an entry.
- No new commands and no file-format bump.

## Gaps

- **MIDI target input is not wired.** `Params.target_note` works in the DSP and is tested, but no route from a MIDI track or sidechain feeds it yet (needs the rack's sidechain/MIDI edges, R7 §6).
- The detector range is fixed at 70–1600 Hz. A "voice range" setting (low/high) would cut latency for high voices: 2.3·fs/fmin.
- No pitch graph over time in the panel: only the live value, by design for v1 (D36).
- Correction is limited to ±4 semitones. It is not a general pitch shifter.
- Not yet tested on real vocal recordings in CI. No vocal fixture is in the repo, and the synthetic vowel, vibrato and noise tests stand in.
- No `.als` mapping (Live has no built-in device of this kind).

## Assumptions (proposed, for DECISIONS.md)

- **A21** D18 is refined: the pitch-correction device uses our own Zig DSP from the start: realtime pYIN detection and TD-PSOLA shifting with formant control. Rubber Band is not vendored. Our own code measures better for this job: 33 ms latency against 74 ms; ratio changes per frame; formants preserved; unvoiced pass-through. `dsp.stretch`'s phase vocoder stays for clip transpose.
- **A22** The device is named "Tune" in the UI and ⌘K ("hard-tune pitch correction" in descriptions, D6).
- **A23** Latency is fixed at ceil(2.3·fs/70 Hz)+2 samples (32.9 ms at 48 kHz) and reported for PDC. A voice-range setting that trades low-note coverage for latency is a later option.
- **A24** Parameters (an FX param table): Key (choice C…B), Scale (9 choices: chromatic, major, minor, harmonic minor, dorian, mixolydian, major/minor pentatonic, blues), Retune speed 0–400 ms (linear), Humanize 0–1 (up to +300 ms on held notes), Mix 0–1, Formant 0–1. Note hysteresis is 0.15 st. Correction is clamped to ±4 st.
- **A25** The device runs while the transport is stopped, so armed live input is corrected while monitoring, like EQ (shapers stop with the transport).
- **A26** The device is an M5 FX kind: no own command, no file-format change. Its live readout reuses the FX meter slots (detected Hz, corrected Hz, note).
