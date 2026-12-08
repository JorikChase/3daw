# Tune: production pitch correction (D82–D88)

Status: built on branch `claude/tune` (from `main` at the D82–D89 decisions). Research behind it:
[research/R21-pitch-ml.md](research/R21-pitch-ml.md) (branch `claude/r21-pitch-ml-9926e2`). The
M5 Tune ([m5/pitch.md](m5/pitch.md)) is the base this replaces.

## 1. What Jorik decided

| | decision | where it lives |
|---|---|---|
| D82 | Architecture B: two detectors by mode; Live = calibrated pYIN, Mix = SwiftF0 in Zig, graph = full SwiftF0 + Segmenter; TD-PSOLA stays the shifter | `dsp/tune.zig`, `dsp/swiftf0.zig`, `dsp/segment.zig` |
| D83 | Live latency under 15 ms | Live = **12.0 ms** (576 samples at 48 kHz) |
| D84 | Recorded tracks default to Mix quality; armed tracks switch to the fast detector automatically | Mode param Auto / Live / Mix; engine resolves Auto from the track's arm state |
| D85 | In noise, leave uncertain frames dry | calibrated voicing below Sensitivity → dry; 2-frame debounce (Live); a frame is voiced only between two voiced SwiftF0 frames (Mix) |
| D86 | MIT weights are enough; training-data caveat in the credits | § 9 Credits |
| D87 | Per-singer voicing calibration, stored in the project, shared in collab | `dsp/calib.zig`; the curve is 16 hidden device params |
| D88 | Our own neural detector later | not built |

## 2. Signal path

```
input ─┬─ Live: pYIN (5.3 ms hop) ── calibrated P(voiced) ≥ Sensitivity, debounced ──┐
       └─ Mix:  SwiftF0 (16 ms hop, 176 ms look-ahead) decides voicing + region;     │
                pYIN's candidate within 35 c refines the pitch (5.3 ms records) ─────┤
                                                                                     ▼
        graph note edits (song time) ─► Corrector: key/scale or note target, retune speed,
                                        humanize, vibrato keep, added vibrato, per-note amount
                                                                                     ▼
                                     TD-PSOLA: pitch ratio, formant preserve 0..1, formant shift
                                     ±12 st; unvoiced / uncertain → 5 ms crossfade to dry
```

- **Live.** pYIN as in M5, but its voicing goes through the calibration curve (§ 4), not
  `P(voiced) > 0.5`. When pYIN calls a frame unvoiced, the frame still carries its best pitch
  candidate (`pyin.Frame.cand_f0`). The device runs 12 ms after its input while pYIN's frames
  are about 17 ms old, so the shifter uses the newest pitch ("hold"). R21 E2 measured that
  predicting the pitch instead gains only about 1.5 c. Grains longer than the latency are read
  from past periods.
- **Mix.** SwiftF0 is exact streaming inference (column-cached; ONNX Runtime parity 0.22 c).
  Its 16 ms frames say *whether* and *roughly where*. pYIN, run alongside, gives the fine pitch
  every 5.3 ms when it agrees within 35 c, which combines pYIN's precision on clean voice with
  SwiftF0's robustness in noise. Records are interpolated in log frequency between SwiftF0 frames.
- **Graph.** `tune_analyse` runs SwiftF0 offline over a clip (the same streaming code, so
  offline == realtime), caches the pitch curve and segments it into notes. Edited notes are
  compiled to song samples and applied by the device in either mode.

## 3. Latency (48 kHz)

| mode | device latency | of which |
|---|---|---|
| Live | **576 smp = 12.0 ms** | fixed (D83 < 15 ms) |
| Mix | **10 078 smp = 210 ms** | SwiftF0 look-ahead 2816 smp at 16 kHz (176 ms) + resampler (49 smp) + the PSOLA grain margin (1580 smp, 33 ms) |

The engine reports exactly this to PDC (test: "Tune (D84) … reported latency = PDC").
Arming a track recompiles the graph: Auto flips between the two latencies, and the device
resets cleanly on the audio thread (no allocation; RT tripwire test). **Mix is 30 ms above
D84's 65–180 ms range** (§ 10, Q1).

## 4. Voicing calibration (D85, D87)

- pYIN's realtime P(voiced) is well ordered but log-scaled on noisy voice: voiced frames at 10 dB
  SNR score about 1e-3. The curve maps log10 P(voiced) (1e-6 … 1, 16 points) to a calibrated
  probability.
- The fit is isotonic regression (pool-adjacent-violators, the estimator of the new Freenet's
  router, R21 § 3). Unvoiced examples are weighted 4×: tuning a breath costs four misses (D85).
- **Default curve:** fitted on the synthetic singer (male/female; clean, 20, 15 and 10 dB) plus
  noise-only material (white at three levels, breath-like band noise). Regenerated and checked
  by the test "calib: default curve reproduces".
- **Per singer (Learn voicing / MCP `tune_learn`):**
  - SwiftF0 labels the track's clips (≤ 3 min) as the teacher, and pYIN's score is fitted to
    those labels.
  - Needs ≥ 0.5 s of both voiced and unvoiced audio; otherwise nothing changes and the app says so.
  - The curve is written to the device's hidden params 16–31 plus the "learned" flag (15), so it
    is saved (project v8), undone, and synced in collab with no extra schema (test: "Tune (D87):
    a learned voicing curve … reach the other peer").
  - A learned curve is used by Live. Mix uses SwiftF0's own confidence, which R21 found already
    calibrated.
- **Sensitivity** (default 50 %) is the calibrated probability below which a frame stays dry.

## 5. Device params (`core.fx.tune`)

| # | param | range | notes |
|---|---|---|---|
| 0 | Key | C … B | |
| 1 | Scale | 9 scales | |
| 2 | Retune speed | 0–400 ms | 0 = hard tune |
| 3 | Humanize | 0–100 % | slows correction on held notes |
| 4 | Mix | 0–100 % | |
| 5 | Formant | 0–100 % | 100 % = preserved, 0 % = moves with the pitch |
| 6 | Mode | Auto / Live / Mix | not automatable (changes latency) |
| 7 | Formant shift | ±12 st | throat length, independent of pitch |
| 8 | Vibrato keep | 0–100 % | how much of the singer's own vibrato/drift survives (correction follows a 2 Hz centre) |
| 9 | Vibrato depth | 0–100 c | added vibrato, fades in over 250 ms of a held note |
| 10 | Vibrato rate | 3–9 Hz | |
| 11 | Sensitivity | 5–95 % | D85 |
| 12–14 | reserved | | hidden |
| 15 | Voicing curve learned | 0/1 | hidden |
| 16–31 | Voicing curve 1–16 | 0–1 | hidden |

Hidden params (`Spec.hidden`) are state, not controls: generic panels, automation targets and
MCP param docs skip them. Every visible param is automatable except Mode (D51).

**Factory presets** (`core.fx.tune_presets`; editor chips, MCP `tune_preset`, one undo step):
Hard tune, Natural, Gentle, Robot, Vibrato voice, Chipmunk. A preset leaves key, scale, mode
and the voicing curve alone.

## 6. Graph editor (D82 graph path, D67 tool area)

![Tune in Classic](tune/shots/01-tune-classic-graph.png)

![Tune in Alien Studio](tune/shots/02-tune-alien-studio.png)

- **Where it shows:** Tune opens in a tool editor area (D67). In an area at least 300 pt tall it
  shows four rows of params and the graph; the rack shows the compact panel.
- **What it draws:**
  - The analysed pitch curve (grey).
  - Notes as blobs at their detected pitch, in-scale rows tinted.
  - Each note's correction as an outline at the pitch it ends up on (its target or the
    key/scale, times its retune amount), joined by a stem. Edited notes have a solid outline.
  - A note's amount shows in it when below 100 %.
- **Edits** (each is a project command, so it has undo and syncs in collab):

  | gesture | command |
  |---|---|
  | drag a blob up/down | target, whole semitones (Shift = cents) → `set_tune_note` |
  | drag its left/right edge | span |
  | double-click | split at the pointer → `split_tune_note` |
  | scroll on a blob | per-note retune amount, 5 % steps (Shift 1 %) |
  | Delete / Backspace | remove the selected note |
  | drag on empty space | draw a note at that pitch → `add_tune_note` |

- **Buttons:**
  - Analyse = SwiftF0 + segmenter over the clip, replacing its notes in one undo step.
  - Learn voicing and Default voicing (§ 4).
  - The preset chips.
- **Status line:** mode, resolved detector, latency, voicing (default / learned).
- **Data model:**
  - `Track.tune_notes` holds `TuneNote{device, clip, start, end (source frames), centre, target
    (−1 = key/scale), amount, speed_ms (−1 = device), keep (−1 = device)}`.
  - Because notes are tied to the clip's media, they move with the clip.
  - Removing the device removes its notes.
  - Project format v8; collab entity `tune_note` (Zig schema + libcollab kind lists), grouped on
    the device's track.
  - The concurrent-edit fuzz covers all five commands.
- **Segmenter** (`dsp/segment.zig`): voiced runs → split where the (lightly smoothed) pitch leaves
  the note centre by > 0.6 st for ≥ 30 ms → merge vibrato swings between two pieces of the same
  pitch → bridge short gaps at the same pitch → merge notes < 70 ms. On the synthetic singer it
  finds 12/12 notes with the right semitone, start error 17 ms on average.

## 7. MCP

| tool | what |
|---|---|
| `fx_set_param` | every param (doc lists the visible ones) |
| `tune_note_add` / `tune_note_set` / `tune_note_split` / `tune_note_remove` / `tune_notes_clear` | graph notes (from the Command reflection) |
| `tune_analyse {device, clip=0}` | analyse clips into notes; returns {clips, notes} |
| `tune_curve {device, clip, max_points}` | the analysed pitch curve (frames, MIDI, confidence) and the clip's notes |
| `tune_learn {device}` / `tune_forget {device}` | per-singer voicing curve / back to default |
| `tune_preset {device, name}` | factory preset |

UI ids: `….tune.graph` (value: clip, notes, analysed, pitch range), `….tune.note.<id>` (value:
start, end, centre, target, amount, final, selected), `….tune.note.<id>.start|end`,
`….tune.analyse|learn|forget|preset.<n>`.

## 8. VST3 / AU / CLAP

Tune ships in the D71 plugin builds as `org.3daw.tune` / AU `tTun`, the same entry as M5, now
with the new params:
- **Mode:** Auto resolves to **Mix** in a host (a plugin cannot see the arm state). Live and Mix
  can be forced. Changing Mode asks the host to restart, because the latency changes.
- **Hidden params:** exported as non-automatable state, so a learned curve travels with the
  plugin state (the `3daw-device` JSON).
- **Graph notes:** stay in 3DAW projects. Hosts have no 3DAW timeline (`song0 = null`), so a
  plugin instance does key/scale correction only.

## 9. Credits

- **SwiftF0 0.3.0**, © 2025–2026 Lars Nieradzik, MIT licence (`src/dsp/models/SWIFTF0-LICENSE`).
  Weights packed from the pip package's ONNX graph by `tools/swiftf0_pack.py`; inference
  re-implemented in Zig (`src/dsp/swiftf0.zig`).
  - **Training-data caveat (D86):** SwiftF0's weights are MIT, but part of the data it was
    trained on is non-commercial (MDB-stem-synth, CC BY-NC 4.0; the pitch-benchmark set,
    CC BY-NC-SA 4.0). 3DAW ships the weights under their MIT licence (D86). Whether a model
    trained on NC data is fully clear for every use is not settled law; D88 (our own model) is
    the way out.
- **pYIN, TD-PSOLA, isotonic calibration:** our code from the papers (Mauch & Dixon 2014;
  Moulines & Charpentier 1990; pool-adjacent-violators).

## 10. Measured (tests; 48 kHz, Apple M3 Pro, ReleaseFast)

| test | result |
|---|---|
| detection, synthetic singer, male clean | Mix VR 100 / VFA 0 / RPA 100 %; Live 100 / 1.2 / 100 % |
| female clean | Mix 100 / 0 / 100; Live 100 / 0 / 99.9 |
| male 20 dB noise | Mix 100 / 0 / 100; Live 100 / 1.6 / 100 |
| female 10 dB noise | **Mix 100 / 3.3 / 100; Live 81 / 0.8 / 80** (M5 realtime pYIN: VR 33 %) |
| vibrato ±40 c at 5.5 Hz, hard tune | Mix out 1.9 c rms (M5: ≈ 3.5 c); Live 11 c rms (the 12 ms trade-off) |
| +30 c sine, hard tune | −0.008 c |
| CPU per mono voice | Live 0.83 %, Mix 1.61 % of one core |
| offline == realtime | bit-identical across block sizes 1 / 97 / 512 in both modes |
| graph edit through the engine | before 0.0 c, inside +300.0 c (target), after 0.0 c |
| reported latency = PDC | Auto/armed, Auto/recorded, both overrides |
| RT tripwire (Live, Mix, graph edits, mode switch while playing) | 0 allocations / locks / waits / syscalls |
| noise through a Mix Tune + dry track | bit-exact (−6000 dBFS): pure noise stays dry |
| calibration learned on one noisy take, tested on another | voiced recall 0.85+ vs raw < 0.6 |
| SwiftF0 streaming vs ONNX Runtime | 0.22 c, confidence 0.0005 (except the last 8 frames at end of stream) |
| collab | fuzz with tune-note commands converges; learned curve + concurrent drag/split round-trip |

## 11. Limits and open questions

- **Q1 (D84):** Mix latency is 210 ms, not ≤ 180 ms. Two ways down, both needing a decision:
  - truncate SwiftF0's look-ahead to k = 0 frames (65 ms detector, R21 showed almost no accuracy
    loss) at about 5× the network cost;
  - or a shorter PSOLA margin in Mix.
- **Q2:** Live's 12 ms costs vibrato flattening (11 c rms vs 1.9 c in Mix). It meets D83; is that
  enough for tracking, or should Live default to a 20 ms option?
- **Warped clips:** notes are placed by the clip's unwarped timing.
- **Linked clips:** notes belong to one clip id, not to the shared content.
- **Learn voicing** needs ≥ 0.5 s each of voiced and unvoiced audio on the track; the synthetic
  demo vocal has too little silence, so the screenshot shows "default".
- Formant shift and preservation are still the M5 grain-rate method; R16 T4 (glottal-closure
  marks, true envelope) is the next shifter step.
- **CPU** (test "cpu: Tune per voice", whole device, mono, 128-sample blocks): **Live 0.83 %, Mix
  1.61 %** of one M3 Pro core per voice. Mix's SwiftF0 work lands on one buffer in six (≈ 115 µs);
  spreading its layers over the six buffers is a follow-up.
- Pre-existing, not from this branch:
  - `zig build test-rt`'s heavy-song tripwire fails on clean `main` too;
  - the web build needs `src/ui/deps` fonts.
