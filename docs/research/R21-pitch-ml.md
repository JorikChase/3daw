# R21 — Neural and state-of-the-art pitch algorithms, efficiency, and "the Freenet thing"

Research + experiments for D72 (Tune's algorithm is chosen after this pass, then designed in a discussion with Jorik). Builds on D56, M5 Tune (`src/dsp/pyin.zig`, `src/dsp/tune.zig`, `docs/m5/pitch.md`) and R16 (`claude/r16-tune-shaper-5bd656`: `docs/research/R16-tune-shaper.md` Part A, `experiments/R16-autotune/`, proposal A28).

**No product code was changed.** The experiment lives in `experiments/R21-pitch-ml/` (README, `results.md`). Cited fact sheets with a URL for every claim:
- [`R21/neural-pitch-survey.md`](R21/neural-pitch-survey.md): detectors, voicing, note segmentation, singing benchmarks, datasets.
- [`R21/resynth-runtime-survey.md`](R21/resynth-runtime-survey.md): neural and classical shifting/resynthesis, inference runtimes, CPU/GPU budgets.
- [`R21/freenet.md`](R21/freenet.md): the new Freenet's routing and what transfers.

This document summarises them; the citations are in the fact sheets.

---

## 0. Summary

1. **Detection is where neural methods pay off; resynthesis is not.**
   - **Detection:** a 14 k-parameter CNN (SwiftF0 0.3, MIT) runs in hand-written Zig at **0.72 % of one M3 core** per voice, about the cost of our pYIN (0.65–0.76 %). It fixes pYIN's two measured failures:
     - voicing collapse in noise: pYIN finds 33 % of voiced frames at 10 dB SNR, SwiftF0 100 %;
     - fast runs: pYIN 92 %, SwiftF0 100 %.
   - **The catch is latency.** The shortest look-ahead SwiftF0 allows is **65 ms**; the full model needs 177 ms. pYIN needs 17 ms. So SwiftF0 is a mix/PDC-mode and graph-editor detector, not a live-monitoring one.
   - **Resynthesis:** no open neural pitch-shifter is within 30× of our budget with shippable weights. The best one, SiFi-GAN, costs RTF 0.74 on one core. TD-PSOLA stays the shifter.
2. **pYIN's failure in noise is a voicing-calibration problem, not a pitch problem.**
   - When pYIN calls a frame voiced, the pitch is right: GPE 0 % in every case, RPA ≈ VR.
   - The failing step is the P(voiced) > 0.5 decision. Fixed-lag smoothing (+10–43 ms) does not fix it.
   - Isotonic calibration does: VR goes from 33–49 % to 93–95 %, at the cost of 7–17 % false alarms, but only when it is fitted at a similar noise level.
3. **Predictive pitch continuation buys little.** Extrapolating the pitch to hide 17 ms of detector latency improves the median error only from 11.3 c to 9.7 c (damped trend vs hold). Vibrato and jitter are not predictable enough at these horizons. A low-latency mode should not rely on prediction.
4. **"The Freenet thing" is not neural.**
   - Jorik most likely means the new Freenet (Ian Clarke). Its router predicts peer response time, failure and throughput with **isotonic regression on ring distance plus hierarchical empirical-Bayes per-peer corrections**. Fitting costs O(n) and a prediction takes microseconds. A k-NN predictor ("Renegade", pitched in a July 2026 talk as "like a CPU's branch predictor") was tried and removed in October 2026.
   - What carries over: isotonic calibration (tested in E3, it works), the record-and-score-forecasts evaluation method, and the per-peer transfer-cost model for 3DAW's blob sync. Nothing carries over for pitch prediction.
5. **Running inference from the audio thread:**
   - Hand-written Zig (or BNNSGraph on macOS) beats generic runtimes. ONNX Runtime matches our cost in batch (0.78 %), but naive per-hop streaming through it costs **20 %** of a core, and it allocates and locks per call.
   - The GPU is not viable at 2.67 ms buffers: a Metal launch alone takes about 0.13 ms.
   - int8 or f16 weights cost no accuracy on this model, but the model is already tiny, so the speed gain does not matter.

### Measured comparison (E1, synthetic singer with exact ground truth, 48 kHz, M3 Pro, one thread)

RPA % / VDE % (raw pitch accuracy at 50 c / voicing decision error). Look-ahead = median ms from a frame's centre until its result exists. CPU = % of one core per voice.

| case | pYIN RT (M5) | pYIN fixed-lag L=4 | pYIN offline | SwiftF0 full | SwiftF0 k=0 | hybrid* |
|---|---|---|---|---|---|---|
| male, clean | 99.4 / 0.5 | 100 / 0.0 | 100 / 0.0 | 100 / 0.0 | 100 / 0.0 | 99.9 / 0.0 |
| male, 20 dB noise | 99.1 / 0.7 | 100 / 0.0 | 100 / 0.0 | 100 / 0.0 | 100 / 0.0 | 99.9 / 0.1 |
| female, clean | 99.5 / 0.4 | 99.9 / 0.0 | 99.9 / 0.0 | 100 / 0.2 | 100 / 0.0 | 100 / 0.0 |
| female, 10 dB noise | **32.9 / 55.2** | 33.5 / 54.7 | 33.8 / 54.4 | 100 / 0.9 | 100 / 0.4 | 99.9 / 0.2 |
| female runs, clean | **92.1 / 6.9** | 92.8 / 6.2 | 92.8 / 6.2 | 100 / 0.0 | 100 / 0.0 | 99.9 / 0.0 |
| female runs, 10 dB | **47.2 / 45.5** | 48.1 / 44.7 | 51.5 / 41.8 | 100 / 0.0 | 100 / 0.3 | 99.3 / 0.2 |
| **look-ahead** | **16.6–18.6 ms** | 38–40 ms | offline | 177 ms | 65 ms | 66–67 ms |
| **CPU, one voice** | **0.65–0.76 %** | +0.9–1.3 % | — | 0.72 %† | ≈ 0.72 % (streamed) | sum of both |
| p95 error of correct frames | 6.8–25 c | 6.8–25 c | — | 9.2–11.5 c | 10.2–14.1 c | 6.8–22.6 c |

\* hybrid = SwiftF0 k=0 decides voicing and the region; the fine pitch is the pYIN candidate nearest to it. It improves the p95 error on clean voice (6.8 c vs 9.9 c) and is worse in noise (22.6 c).
† Zig, features + network, 115 µs per 16 ms frame. The E1 CPU column (0.80–0.92 %) also includes an unoptimised 97-tap decimator.

Validation: the Zig SwiftF0 matches ONNX Runtime to within **0.22 cents** and a confidence difference of 0.0005, with 238/238 identical voicing decisions. f16 and int8 (per-channel) weights change no RPA or VDE figure by more than 0.1 %.

**Caveats.**
- The singer is synthetic (R16's source-filter voice with jitter, drift, shimmer, scoops, vibrato, consonants and breaths), and the noise is white.
- SwiftF0 was trained with noise augmentation. Real singing in real rooms will be harder for every detector, and the gap could shrink or grow.
- On local TTS voices (E4, no ground truth), SwiftF0 agrees with offline pYIN on 94–99.5 % of frames, pYIN realtime on 94–99 %. No detector clearly wins there.
- Real-voice ground truth needs Vocadito (§7).

---

## 1. Survey (details and URLs in the R21/ fact sheets)

### 1.1 Monophonic pitch detection

| Method | Params | Singing accuracy (RPA) | Look-ahead / speed | Code / weights licence | Shippable? |
|---|---|---|---|---|---|
| YIN / **pYIN (ours)** | — | MIR-1K 90.5 (HarmoF0 table) | 17 ms; 0.7 % core | our code | yes (ours) |
| SWIPE | — | MIR-1K 96.4 | window ≈ 2–4 periods | algorithm (SPTK Apache-2.0) | yes |
| CREPE full / tiny | 22.2 M / 487 k | MIR-1K 97.9; Vocadito 97.35 | 32 ms (1024 at 16 kHz); tiny ≈ 35 M MAC/frame (our estimate) | MIT / MIT | yes |
| SPICE | 180 k–2.4 M | MIR-1K 90.6 | 32 ms frames | weights licence unverified | ? |
| **PESTO v2** (TISMIR 2025) | ≈ 131 k | MIR-1K 97.7, MDB 94.8, PTDB 87.7 | streaming VQT; lag ≈ hop/2 + compute with mirroring; ONNX ≈ 0.7 ms/chunk | **LGPL-3.0 code + weights in repo** | yes |
| RMVPE | 90 M | MIR-1K 97.8 (also from polyphonic mixtures) | offline-ish | Apache code; MIT weights via RVC (provenance unverified) | maybe |
| FCPE | 10.6 M | MIR-1K 96.8 | RTF 0.006 on a GPU | MIT code; paper weights **CC BY-NC-SA** | no (paper weights) |
| HarmoF0 | 377 k | MIR-1K 98.3 | 4× real time per core | MIT | yes |
| DeepF0 | ≈ 5 M | MIR-1K 97.8 | dilated TCN | no official code | — |
| **SwiftF0 0.3** | **14.4 k** (the paper's 95.8 k is the old 0.1 net) | Vocadito F1 0.847 (pitch-benchmark); **our E1: 100 %** | 177 ms full / 65 ms min (E1); 180× real time on one Ryzen core | **MIT code + weights** (training data partly NC, see Q7) | yes |
| **libopus PitchDNN** (ICASSP 2024) | 69 k | speech only (PTDB RCA 92) | **causal, 10 ms delay** | BSD (in libopus) | yes; singing range untested |
| Basic Pitch | 16.8 k | polyphonic notes + bends | 11 ms hop, offline | Apache-2.0 | yes (other use) |
| Low-rank FrCN (2026 report) | 11.4 k | MIR-1K ≈ 93 | 3.8× faster than ORT | no code | — |

Under noise (FCPE paper, MIR-1K at 20 / 0 / −20 dB): RMVPE 97.6 / 97.4 / 43.6, PESTO 98.4 / 95.5 / 17.8, CREPE 97.9 / 94.1 / 1.1, Harvest (classical) 95.0 / 62.0 / 0.2. The neural models' lead is robustness, not clean accuracy. Our E1 shows the same.

Classical state of the art: SWIPE′ and YAAPT (spectral + temporal fusion) beat YIN in noise. pYIN improvements are HMM decoding (Viterbi / fixed-lag, measured in E1) and voicing calibration (E3). **No classical method in the literature matches the neural ones below 10 dB SNR.**

### 1.2 Voicing and note segmentation

- **Neural note extractors** (SOME, GAME, ROSVOT, STARS) all have MIT code but **NC or unstated weights**, or were trained on NC data (M4Singer, GTSinger, Opencpop). None of them can ship.
- **The shippable route** is our own f0 + confidence followed by a note layer: the pYIN note HMM / Tony approach (R16's built-in Segmenter), or SwiftF0's `segment_notes`, an exact dynamic program over notes and gaps using pitch deviation, confidence and loudness dips (MIT).
- **Voicing** = the detector's own confidence, calibrated (E3).

### 1.3 Resynthesis for pitch shifting with formant control

- **Neural vocoders:**
  - HiFi-GAN V1 runs 1.43× real time on a CPU; V3 13.4×.
  - Vocos is fast only when batched (frame hop 10.7 ms).
  - BigVGAN runs 0.4× real time on a CPU.
  - **SiFi-GAN** is pitch-controllable and tested on singing: MOS 3.29 / 3.90 / 3.05 at ×0.5 / ×1 / ×2, against WORLD's 2.63 / 2.98 / 2.74. It costs RTF 0.74 on one core, about 100× our budget.
  - openvpi **NSF-HiFiGAN / PC-NSF-HiFiGAN** weights are **CC BY-NC-SA**. RVC, DDSP-SVC and so-vits-svc pipelines inherit that problem.
  - **FARGAN** (Opus, BSD) is the only one near our cost: 0.8 % of a core and 2.5 ms subframes, but it is 16 kHz speech-only and would need retraining.
- **Realtime voice conversion:**
  - LLVC: 19.7 ms latency, ≈ 36 % of a core.
  - StreamVC: 70.8 ms.
  - RT-VC: 61 ms; 14 ms per chunk on an M3.
  - RAVE: NC weights.
  - BRAVE: ≈ 10 ms, but 29 % of a core.
  - None is a pitch corrector, and none fits a per-voice budget.
- **Closest product precedent:** iZotope's DAFx23 realtime singing conversion is a **classical pitch-synchronous shifter plus a 2.19 M-param neural filter**, at < 60 ms latency. A 2025 comparison found **TD-PSOLA had the lowest pitch error at moderate shifts** and matched HiFi-GAN and Vocos in listening tests.
- **Classical:**
  - TD-PSOLA (ours) with better pitch marks (SEDREAMS / YAGA glottal closure instants);
  - true-envelope formant handling (Röbel & Rodet), which beats LPC on high voices;
  - Rubber Band R3 (GPL-2.0-or-later; 1280–2048 samples of start delay);
  - signalsmith-stretch (MIT, 120 ms window; its README says its formants are "not as sharp as" PSOLA);
  - Bungee (MPL-2.0);
  - WORLD (BSD) for the offline path.

**Conclusion:** the shifter stays TD-PSOLA (R16 T4: glottal-closure marks, true-envelope formant warp). A neural element would be a small post-filter or a formant/timbre model, not a waveform generator.

---

## 2. Efficiency: running small models inside the Zig engine

**Budget.** At 48 kHz / 128-sample buffers the deadline is **2.667 ms**; 1 % of a core is 26.7 µs per buffer. Today's Tune costs ≈ 0.7 % (≈ 19 µs per buffer). The resynth/runtime fact sheet proposes, as its own estimate from DAFx26 data, **≤ 2–5 % average and ≤ 20 % at p99 per instance**, so 8–16 tuned voices fit.

| Option | Evidence | Fit for 3DAW |
|---|---|---|
| **Hand-written Zig** (this R21) | SwiftF0 at 115 µs per 16 ms frame = 0.72 %, `@Vector(8,f32)` FMA along the frequency axis, no allocation, deterministic, validated to 0.22 c against ORT | **Best fit.** Zig everywhere (D66); RT-safe by construction; streaming = one new column per layer per hop. Needs per-model code (≈ 400 lines for SwiftF0). |
| Apple BNNSGraph | DAFx26: a 94 k TCN at RTF 0.022, < 20 % of the deadline at p99 with 36 tracks, no allocations or locks | Good macOS fallback for bigger models; macOS only |
| RTNeural (BSD) | wins for small LSTMs; 158 % of the deadline at p99 under real Core Audio load in DAFx26 | C++ dependency; only for recurrent models |
| ONNX Runtime | **batch 0.78 %, naive streaming 20 % (measured, E-CPU)**; allocates and locks per call | Fine for **offline/graph-mode analysis on worker threads**, not for the audio thread |
| anira | inference on another thread; ≥ 1 buffer of extra latency; silence on underrun | No: underruns are audible |
| WebGPU / Metal compute | M2 Metal launch ≈ 0.13 ms median; ANE is shared and queues | **No** for the audio path; possible for offline clip analysis |
| int8 / f16 | E1: no accuracy change for SwiftF0. Literature: int8 is 2–2.5× faster with custom kernels (LPCNet), but dynamic int8 can be slower | Only worth it for models ≥ 1 M params; M3 has DotProd/I8MM and FP16 (no SME) |

**Scheduling note.** A frame-based model at a 16 ms hop runs once every 6 buffers, so its 115 µs lands on one callback. That is 4.3 % of that buffer's deadline, average 0.7 %. To flatten the peaks, a streamed implementation can spread the 14 layers over the 6 buffers (layer-pipelined), or run the network on the engine's worker pool with one buffer of slack.

**Causality.** Making a model causal after training costs latency. The cached_conv literature reports ≈ 653 ms for a post-hoc causal model vs ≈ 52 ms for one trained causal. A low-latency neural detector has to be **trained** causal (PitchDNN is, with 10 ms delay). SwiftF0's symmetric time kernels cannot be made causal without retraining. E1's look-ahead truncation (k = 0) is the best available, at 65 ms.

---

## 3. "The Freenet thing"

**What Jorik saw (most likely).**
- Ian Clarke's 2026-07-17 talk on the new Freenet (formerly Locutus; the old Freenet is now Hyphanet) has a slide "Routing That Learns", presenting a predictive model that "predicts who will answer, and how fast", like a CPU's branch predictor.
- The router (`freenet-core`, `crates/core/src/router.rs`):
  - logs, per request, the peer, its ring distance d to the key, time to first byte, transfer rate and success;
  - fits **failure probability, response time and throughput as monotone (isotonic, PAV) functions of d** over the last 10 k events;
  - corrects each peer with **hierarchical empirical-Bayes residuals** (network → peer → peer × ring arc, shrinkage B = P/(P+V)) and with several forgetting rates, choosing the one that scored best on forecasts made before each event;
  - picks, among the 25 closest neighbours, the lowest expected cost τ̂ + size/b̂ + 3·τ̂·p̂.
- Fitting is O(n) and a prediction takes microseconds; that is the "ultra performant" part.
- It is **not neural**. A k-NN learner ("Renegade") was blended in from March 2026 and **removed in October 2026**. No published benchmark isolates the gain.
- Other candidates for "decentralised IP" are Yggdrasil and cjdns (addresses derived from keys, no ML). iroh, which we already use, picks paths by lowest RTT with hysteresis.

**Evaluation, honestly:**

| Idea | Pitch tracking | 3DAW collaboration (D14/D15/D37) |
|---|---|---|
| Isotonic regression of an outcome on a score | **Works: E3.** Calibrating pYIN's P(voiced) lifts voiced recall from 33–49 % to 93–95 % in 10 dB noise. It is a lookup table on the audio thread. Only valid at a matched noise level: fitted on 20 dB it barely helps at 10 dB (VR 34 → 52 %). | Predict blob transfer time per peer from RTT / relay vs direct |
| Hierarchical empirical-Bayes shrinkage (global → group → individual) | The fix for E3's weakness: a global calibration curve plus per-noise-level and per-singer corrections, each weighted by how much evidence it has | Per-peer throughput estimates that do not over-trust two samples |
| Score forecasts before learning from each event | The right offline test for any online estimator (E2 is built this way) | Same |
| Predict "who answers fastest", then route | — | Choose which peer to fetch a missing audio blob from, when several hold it |
| Time-series prediction / latency hiding | **Not in Freenet.** Tested with standard predictors (E2): ≈ 1.5 c median gain at 17 ms. Not worth a mode. | — |
| Small-world / Kleinberg topology | — | Pointless for 2–20 peers; iroh already does path selection |
| Summary/delta sync, anti-entropy, leased subscriptions | — | Maps almost 1:1 onto Loro sync + blob interest; worth a look in R6's successor |

**In two lines:** the new Freenet's "predictive routing" is isotonic regression plus empirical-Bayes shrinkage over peer statistics, not a neural net, and its learned k-NN was removed. The calibration idea transfers well to Tune's voicing decision (measured) and to blob-peer choice in collaboration; nothing in it predicts pitch.

---

## 4. Experiments (`experiments/R21-pitch-ml/`)

### E0 SwiftF0 in Zig
- The pip package's ONNX graph (14 k params, MIT) was decoded and re-implemented in Zig (`src/swiftf0.zig`):
  - front end: three STFTs (1024 / 2048 / 512) → 128 log bands;
  - network: 2-D conv over [frequency × time], 12 channels, residual pairs with **harmonic frequency dilations 17 / 27 / 40 / 48 bands (≈ harmonics 2 / 3 / 5 / 7)**;
  - heads: a 95-bin pitch head and a voicing head.
- `tools/export_swiftf0.py` writes the weights and an ONNX Runtime reference.
- Match: 0.22 c, confidence difference 0.0005.

### E1 Detection
Table in §0; full per-case tables in `results.md`. Findings:
- pYIN's errors are **voicing**, not pitch (GPE 0 % everywhere). In 10 dB noise P(voiced) stays below 0.5. Fixed-lag smoothing (L = 2/4/8 frames, +10.7/21/43 ms) and whole-file posterior smoothing do not change that. R16's Viterbi did (93.7 %) because a max-path decoder is not thresholded per frame.
- Fixed-lag smoothing removes pYIN's residual clean-voice errors: 99.4 → 100 % for the male voice, VDE 0.5 → 0 %. The cost is +21 ms and ≈ +1 % CPU (the backward pass is unoptimised).
- On the fast runs (≈ 100 ms notes, legato) pYIN loses ≈ 7 % of voiced frames even clean; SwiftF0 loses none.
- SwiftF0 look-ahead truncation (later frames replaced by copies of the newest) costs almost nothing: k = 0 (65 ms) matches full (177 ms) in RPA, with a slightly worse p95 (10–14 c vs 9–11.5 c).
- f16 and int8 per-channel weights: no measurable change.
- pYIN's precision on correct frames (p95 6.8 c on the male voice) beats SwiftF0's (9.9 c). The hybrid gets both on clean voice and loses in noise.

### E2 Predictive continuation (latency hiding)
- Setup: predict the pitch h ms after the newest frame. Error = the hard-tune residual of a device running h ms ahead of its detector.
- Results at h = 17 ms (pYIN's look-ahead), median / p95 cents:
  - hold 11.3 / 49;
  - linear fit over 3 frames 12.5 / 47;
  - damped trend 9.7 / 42.
- At 5 ms all methods give ≈ 5 c. At 64 ms all give ≈ 30 c median.
- **Conclusion:** jitter and vibrato are not extrapolable. A Live mode gets its latency from a causal detector and causal PSOLA (R16 A4.4), not from prediction.

### E3 Isotonic voicing calibration (Freenet's estimator)
pYIN L=4 P(voiced), VDE raw → calibrated:

| trained on | tested on | VDE % | VR % | VFA % |
|---|---|---|---|---|
| female 10 dB | runs 10 dB | 44.7 → **7.0** | 48.5 → 93.0 | 0 → 7.2 |
| runs 10 dB | female 10 dB | 54.7 → **7.0** | 33.5 → 95.1 | 0 → 16.9 |
| male 20 dB | female 10 dB | 54.7 → 39.8 | 33.5 → 51.7 | 0 → 0.4 |

SwiftF0 is already calibrated (VDE ≤ 1 % raw); calibration changes ±1 %.

### E4 TTS voices
Agreement with offline pYIN: SwiftF0 94–99.5 %, pYIN RT 94–99 %, fixed-lag L=4 97.9–99.9 %. Octave glitches are rare for all (≤ 5 per minute).

### CPU (per voice, one M3 Pro core)

| | pYIN RT | + fixed-lag L=4 | SwiftF0 Zig | SwiftF0 ORT batch | SwiftF0 ORT per-hop streaming |
|---|---|---|---|---|---|
| % of a core | 0.65–0.76 | +0.9–1.3 | 0.72 (0.80–0.92 incl. naive decimator) | 0.78 | 19.95 |

### Not built (time), next in line
- **PESTO v2** (LGPL, 131 k params, streaming VQT; the only open neural detector with ≈ hop/2 latency). Its checkpoint hyper-parameters must be printed from the `.ckpt` before porting (see the neural survey).
- **libopus PitchDNN** (BSD, causal, 10 ms): test on singing.
- **CREPE tiny** (MIT): ≈ 35 M MAC/frame; likely 5–15 % of a core.

---

## 5. Candidate architectures for the production Tune (design inputs, A28 extension points)

All three keep **TD-PSOLA as the Shifter**, with R16 T4's glottal-closure marks and true-envelope formants, and keep R16's split (Detector → TargetEngine → Shifter; Segmenter for the graph path). They differ in the Detector, and so in latency modes.

**A. "Classical core, calibrated"** (smallest step)
- Realtime Detector: pYIN plus an isotonic voicing curve plus fixed-lag L = 2–4 (≈ 27–38 ms), with a noise-level estimate choosing between a few stored curves (the Freenet-style hierarchy).
- Live mode: causal YIN + causal PSOLA (R16 A4.4).
- Graph path: Viterbi pYIN + note HMM.
- Trade-offs:
  - zero ML licences;
  - latency unchanged (33 ms device);
  - noise robustness depends on the calibration matching the take: estimated VFA 7–17 % in heavy noise, which audibly tunes breaths;
  - runs and melisma stay ≈ 93 %.

**B. "Two detectors by mode"** (recommended to discuss first)
- *Track / Live mode:* calibrated pYIN as in A, ≤ 33 ms (≤ 5 ms with the causal Live variant).
- *Mix mode* (PDC-compensated playback, the default on recorded tracks): SwiftF0 k = 0 in Zig, 65 ms + shifter, ≈ 1 % CPU. It does the voicing and region; optionally pYIN candidates refine the pitch on clean takes (hybrid).
- *Graph / ARA-style path:* SwiftF0 full (177 ms, or offline) feeding the Segmenter (SwiftF0-style note DP).
- Trade-offs:
  - best measured accuracy where latency is free;
  - two code paths, and a mode switch the user sees ("monitoring" vs "mix" quality, as Auto-Tune's Low-Latency / HQ);
  - MIT weights, but trained partly on NC data (Q7).

**C. "Neural-first, causal model of our own"** (longest road)
- Detector: a PitchDNN- or PESTO-style causal net (≤ 100 k params, ≤ 10 ms delay), trained by us on permissive and synthetic data (VocalSet resynthesised with exact f0, Vocadito, PTDB, our synthetic singer), in Zig, used in every mode.
- Optional later: a small neural formant/timbre post-filter after PSOLA (the iZotope pattern), offline first.
- Trade-offs:
  - one detector everywhere, live-capable, robust;
  - needs a training pipeline and compute, a licence-clean dataset story, and weeks of work;
  - risk: our own model underperforms the published ones.

Common to all three:
- **Extension points per A28.** `Detector` reports look-ahead and supports {realtime, offline}. Mode → detector mapping is a TargetEngine-level setting. The calibration curve is a Detector-owned table, serialisable, and could be per-singer (presence/user state).
- **SDK.** Neural detectors from third parties go through `com.3daw.pitch-detector` with a weights-licence field the host shows, given A27.

---

## 6. Questions for Jorik (the discussion)

1. **Latency modes.** Is a visible "monitor / mix" quality switch acceptable (B), or must one detector serve live monitoring and mix (A or C)? What latency do you and your collaborator tolerate when tracking through Tune: ≤ 5, ≤ 15 or ≤ 35 ms?
2. **Default on recorded tracks.** May Tune on a recorded (not armed) track add 65–180 ms of PDC latency for better detection?
3. **Breath and noise behaviour.** In heavy noise, prefer missing pitch (dry passes through, pYIN today) or tuning some breaths and noise (calibrated pYIN: 7–17 % false voicing)?
4. **Training our own model (C).** Worth weeks of work plus GPU time? If yes: training locally on the M3 Pro, or rented GPUs?
5. **Neural resynthesis.** Confirm we drop neural vocoders for the realtime shifter; offline "HQ render" via WORLD/neural only as SDK plug-ins later?
6. **Calibration per singer.** Should Tune learn per-singer voicing curves from takes (stored in the project, so collaborators share them), or stay stateless?
7. **Weights trained on NC data.** SwiftF0's weights are MIT, but part of its training data was CC BY-NC (MDB-stem-synth; its prepared benchmark set is CC BY-NC-SA). Is "weights licence says MIT" enough for us to ship, or do we require training data to be permissive too (affects B; C avoids it)?
8. **Freenet ideas for collaboration.** Should the per-peer transfer-time estimator go into the `libcollab` backlog (blob sync peer choice), or not until we have more than two peers?
9. **Evaluation data.** OK to download Vocadito (CC BY 4.0) for a real-singing ground-truth test? (§7)

---

## 7. Downloads

**Done (small, permissive, untracked under `experiments/R21-pitch-ml/models/dl_swiftf0/`):**
- `swift_f0-0.3.0-py3-none-any.whl`, from PyPI `swift-f0` 0.3.0. MIT (Lars Nieradzik), 116 kB (model.onnx 135 kB).
- Tooling in uv's cache, not in the repo: `onnx`, `onnxruntime` 1.32 and `numpy`, used only to export weights and time ORT.

**Requested (need Jorik's OK):**

| Name | Source | Licence | Size | Why |
|---|---|---|---|---|
| Vocadito | https://zenodo.org/records/5578807 | CC BY 4.0 | 58.5 MB | the only permissively licensed real-singing set with f0 ground truth; replaces the synthetic-singer caveat |
| PESTO v2 weights (`mir-1k_g7.ckpt`, in the pip package `pesto-pitch`) | https://github.com/SonyCSLParis/pesto | LGPL-3.0 | ≈ 0.5 MB | the streaming, low-lag neural detector; next Zig port |
| libopus source (PitchDNN model data) | https://opus-codec.org/downloads/ (or github.com/xiph/opus) | BSD-3 | ≈ 10–40 MB (model data fetched by the build, unverified) | causal 10 ms neural detector to test on singing |
| CREPE tiny weights (`model-tiny.h5`) | https://github.com/marl/crepe | MIT | ≈ 2 MB | classic baseline; CPU cost data point |
| *(NC, local evaluation only, never committed)* MDB-stem-synth | https://zenodo.org/records/1481172 | CC BY-NC 4.0 | 1.85 GB | standard benchmark for comparing with papers |

---

## 8. Follow-ups (not done here)

- Port PESTO v2 and test PitchDNN on singing (E1 rows), once the downloads are approved.
- Real-voice evaluation on Vocadito (and MDB-stem-synth locally).
- A streamed, layer-pipelined SwiftF0 (cost spread over 6 buffers) and a polyphase decimator; measure p99 per callback inside the engine, not offline.
- Calibration hierarchy (global + per-noise-level + per-singer) evaluated with forecast scoring on recorded takes.
- R16 T4 shifter work (glottal-closure marks, true envelope) is unaffected by this research and stays the shifter plan.
