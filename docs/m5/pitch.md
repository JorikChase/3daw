# M5 pitch: hard-tune pitch correction device

2026-12-07 · branch `claude/m5-pitch-63eca5` · decisions D6, D16, D18, D36, D51, D52 · every edit is a `core.Command`

Goal: a realtime pitch-correction device in the rack. It detects the pitch of a vocal, pulls it to the nearest note of a key and scale, and gives the classic hard-tune sound at retune speed 0. It is a 3DAW device, not a clone (D6): we match the feature set and never copy names or looks.

## Plan and status

| # | Step | Where | Status |
|---|---|---|---|
| 1 | Detection: pYIN from the papers, realtime, with a voiced/unvoiced decision | `src/dsp/pyin.zig` | done |
| 2 | Correction (key/scale/chromatic/forced note, speed, humanize) and shifting (PSOLA with formant control); compare against `dsp.stretch` | `src/dsp/tune.zig` | done |
| 3 | Device: model + `set_tune`, automation/modulation addresses, engine (state pool, PDC latency, overrides), live readout, panel, ⌘K, MCP, project file v5, collab rules | `core/project.zig` (`// ---- M5 pitch`), `engine/{graph,render,automation,engine}.zig`, `ui/tune_ui.zig`, `app/{app,palette}.zig`, `mcp/codec.zig`, `io/project_file.zig`, `collab/{schema,tests}.zig` | done |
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

**Core.** The M5 pitch block holds these:
- `DeviceKind.tune` and `Device.tune: Tune{ key u8 0..11, scale TuneScale, speed_ms 0..400, humanize 0..1, mix 0..1, formant 0..1 }`.
- Command `set_tune{ device, value }`, validated by `Tune.valid()`.

**Parameters.** `tune_params` numbers the device's parameters 0..5 (key, scale, speed, humanize, mix, formant), so `ParamAddr{ device, n }` works for automation, modulators, MCP and collaborators (D51/D52).
- `tune_params.toReal/fromReal/format/steps` is the single mapping. Key and scale are steps, and speed uses a square law (400·v² ms).
- The engine, the UI and the app all call that mapping.

**Engine:**
- `graph.TuneBox` holds the persistent `dsp.tune.Tune` per device id. `TunePool` sits in `SlotMap`, like shaper boxes.
- `Link.tune` and `Track.tunes` carry the device in the graph.
- The renderer runs the device inside `runChain`, also while the transport is stopped, so live input is monitored.
- Automated or modulated settings are applied on the 32-sample grid through `TrackState.tune_ovr`.
- The audio thread publishes the readout (detected Hz, corrected Hz, target note) as atomics. `Engine.tuneReadout(device)` reads them.

**UI** (`ui/tune_ui.zig`):
- A "+ Tune" button on the device bar.
- Six sliders, which record automation through the usual gesture path.
- A live readout: detected Hz with note and cents, corrected Hz, and the latency.
- A ±100-cent meter with a detected and a corrected marker. The values are redrawn every frame and nothing is animated (D36).
- ⌘K finds "Tune" (also when you type "autotune", "pitch", "vocal" …).

**MCP.** The codec is generic. `device_add {kind:"tune"}` and `tune_set {device, value:{…}}` are tools, and the parameters automate through `auto_lane_add`.

**Project file.** v5 adds `devices[].tune`. Older files load without it.

**Collab.** Tune fields sync by reflection as `tune.key`, `tune.scale`, …. Range rules cover `tune.key/speed_ms/humanize/mix/formant`. The fuzz generates `set_tune` (160 rounds now).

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
2. Select the track. In the device panel, click **+ Tune**, or press ⌘K and type "tune".
3. The default is chromatic at speed 0, which gives the hard-tune sound at once. Set **Key** and **Scale** to the song's key (for example A, Minor).
4. Play. The panel shows the detected pitch with its note and cents, and the corrected pitch, live.
5. For a natural sound: Speed 30–80 ms, Humanize 0.3–0.6. **Formant** at 0 gives the "chipmunk" colour on large corrections.
6. To automate, Cmd-click a slider for a lane, or arm AUTO and drag while playing. Over MCP: `device_add {"track":…, "kind":"tune"}`, then `tune_set {"device":…, "value":{"key":9, "scale":"minor", "speed_ms":0}}`.
7. Live input: arm the track and monitor. The device runs while the transport is stopped, with 32.9 ms of added latency.

## Integrator notes (merging with FX suite / MIDI part 2)

These touch shared files outside the M5 block:

| File | What changed |
|---|---|
| `core/project.zig` | `DeviceKind` gains `tune`; `Device.tune`; `Command.set_tune`; one dispatch line; one `paramExists` arm |
| `io/project_file.zig` | `format_version` 4 → **5**. If another branch also bumps it, take the higher number and keep both sets of fields (all have defaults). The "unsupported version" test uses version 6 |
| `engine/graph.zig` | `Link.tune`; `Track.tunes`; `Graph.tune_boxes`; `SlotMap.tunes`; chain compile arm; PDC loop; `resolve` arm; the M5 block after `CompileError` |
| `engine/automation.zig` | six `Field` values plus `Kind.tune` |
| `engine/render.zig` | `tune_ovr`; one `runChain` arm; two lines in `refreshOverrides` |
| `ui` | `params_ui.Field` gains the same six values; `view.Target` gains `tune_param`/`add_tune`; `Drag.tune_param`; `Status.tunes` + `TuneReadout`; `devices_ui` arms and the "+ Tune" button |
| `app` | `liveTunes`; describe/format/base arms; palette `Device.tune` |
| `mcp/codec.zig` | name override `set_tune → tune_set` |
| `collab` | five schema `Limit` rows; the fuzz `set_tune` generator; fuzz rounds 140 → 160 (a new variant shifted seeds so `set_send` went unapplied on one seed at 140) |

Any new `DeviceKind` from another branch needs an arm in the same switch sites. The compiler lists them all.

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
- **A24** Parameters and ranges: key 0–11; scale ∈ {chromatic, major, minor, harmonic minor, dorian, mixolydian, major pentatonic, minor pentatonic, blues}; speed 0–400 ms (square-law normalisation); humanize 0–1 (up to +300 ms on held notes); mix 0–1; formant 0–1. Note hysteresis is 0.15 st. Correction is clamped to ±4 st.
- **A25** The device runs while the transport is stopped, so armed live input is corrected while monitoring, like EQ (shapers stop with the transport).
- **A26** Project file v5 carries `Device.tune`.
