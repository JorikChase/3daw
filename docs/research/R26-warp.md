# R26 — A smoother warp that keeps harmonics intact and handles microtonal material

Thread R26 · follows R13 (M4 stretch) · decisions D2/D25 (clean room), D18 (Rubber Band only for pitch correction v1) · 2026-12-10 · branch `claude/r26-warp`

Survey with citations: [`R26/survey.md`](R26/survey.md). A/B: [`docs/tests/r26-warp/report.md`](../tests/r26-warp/report.md).

## 1. Answer in 6 lines

1. **What damages microtonal material is frequency resolution, not a tuning grid.** No engine surveyed (Rubber Band, Signalsmith, Bungee, PV variants, WSOLA, HPSS hybrids, sinusoidal models) snaps to 12-TET. 3DAW's 4096-point PV has 11.7 Hz bins. A 19-TET step is 63 ¢, only about 9 Hz at 150 Hz. Close partials share bins, so their beating gets stretched, levels wobble, and some partials vanish: Complex Pro loses 5 of 66 partials of a 19-TET chord and is off by up to 14 ¢.
2. **Prototype `hq` (clean-room, `src/dsp/stretch.zig`):** a two-resolution PGHI phase vocoder.
   - Below ~1.9 kHz an 8192-point window resolves close partials.
   - Above, the existing anchored Complex Pro voice keeps transients sharp.
   - The bands use complementary raised-cosine masks on the same input, so they sum exactly.
   - The long band is onset-anchored only where the low band itself has an attack (`lowOnsets`: kicks yes, hats over a pad no).
3. **A/B against Complex Pro**, means over 0.5×, 0.8×, 1.25×, 2×:
   - 19-TET chord: 0 of 66 partials lost; error 0.19 ¢ mean / 0.9 ¢ max (analysis floor 0.18 ¢); level error 0.10 dB; spectral convergence −29 %.
   - 12-TET pad: spectral convergence −63 %.
   - Pad under drums: 3.8 ¢ vs 11.8 ¢.
   - Drum pre-echo: unchanged.
   - Worse on vibrato voice (SC 0.10 vs 0.05) and slightly worse on drum-loop SC (+10 %).
   - About 2.2× Complex Pro's CPU: 1.7 % of a core, mono.
4. **The textbook HPSS hybrid** (Driedger, Müller & Ewert 2014) was built and measured worse. Soft masks split a partial between two voices whose phases disagree, giving 2.7 dB level error. The code stays behind `HqParams.hpss` for comparison.
5. **Recommendation:** ship `hq` as a sixth PV mode, "Complex Pro HQ", for sustained harmonic, microtonal and pad material. Keep Complex Pro as the default for vocals and full mixes, and Beats for drum loops. The next step that would let one mode cover everything is choosing the window per band adaptively, as in the NSGT phase vocoders (§5).
6. **Licences:**
   - Rubber Band (GPL-2.0-or-later) can legally be combined with 3DAW's AGPL-3.0-or-later. Its R3 design is unpublished, so a clean-room re-implementation is not possible, and D18 limits it to pitch correction anyway.
   - Signalsmith Stretch (MIT), Bungee (MPL-2.0), sms-tools (AGPL-3.0) and pvx (MIT) could be used as code.
   - Nothing was copied here. The prototype is our own code, built from published ideas: multi-resolution analysis, a band split, PGHI and onset anchoring.

## 2. Survey (summary; details and URLs in `R26/survey.md`)

"AGPL ok?" asks whether the code could legally go into 3DAW's AGPL-3.0-or-later. Ideas can be re-implemented clean-room in every case. Fraunhofer holds US patents on TSM transient handling; this has not been reviewed.

| Method | Quality | Algorithmic latency | CPU | Licence (AGPL ok?) | Non-12-TET |
|---|---|---|---|---|---|
| Rubber Band R3 "finer" | High on mixes, vocals, bass (vendor) | 2048 (1280 short) samples start delay | "much more" than R2, unpublished | GPL-2.0+ / commercial (yes) | No grid. Internals unpublished; multi-resolution is reported second-hand (unverified). |
| Signalsmith Stretch | Strong tonal and pitch; best around 0.75–1.5×; smears big stretches | Block + interval, configurable | Medium | MIT (yes) | No grid. Continuous frequency map, 1:1 around strong peaks. |
| Bungee | "Adaptive PV", good | Granular, low | Not published | MPL-2.0 (yes) | No grid |
| Classic PV + Laroche–Dolson locking | Good tonal, phasey, smears | One window | Low | Paper (ideas) | No grid; resolution-limited |
| PGHI (3DAW today) | Close to élastique / IRCAM in published tests | One window + one frame | Low–medium | Paper (ideas) | No grid; resolution-limited |
| NSGT / multi-resolution PV (Ottosen & Dörfler 2017; SELEBI 2026) | Less phasiness and smear than PV | Longest window | Medium–high (~3× redundancy) | Papers (ideas) | Best fit for close bass partials |
| Transient PV (Röbel 2003, Duxbury 2002, Bonada 2000) | Sharp attacks | Detector look-ahead | +small | Papers (ideas) | No grid |
| WSOLA (SoundTouch) | Speech and mono fine; chords warble | ~100 ms | Very low | LGPL-2.1+ (yes) | No grid; polyphony suffers |
| TD-PSOLA | Excellent on mono pitched sources | Pitch periods | Very low | Papers; PyTSMod GPL-3 | Assumes one f0 |
| HPSS hybrid (Driedger et al. 2014) | Good on mixes in the paper | Median look-ahead | ~4–6× locked PV | TSM Toolbox MIT/GPL (statements conflict) | No grid. Here it was measured worse (§4). |
| Sinusoidal models (sms-tools, Loris, SBSMS) | Very clean tonal; weak attacks and noise | Window + tracking | Medium–high | sms-tools AGPL-3.0 (yes), Loris GPL | Tracks any tuning exactly (the plain sine model, not the harmonic model) |
| Neural TSM (2022–2025) | Speech and environmental sound; unproven on polyphonic music | Model | High | Various | Learned: may be biased toward its training tunings |
| Paulstretch | Extreme stretch only | Large | Low | GPL (yes) | Random phase |

**What Live does** (from the manual): Complex and Complex Pro are for full mixes; Pro adds Formants and Envelope controls. Beats keeps transients and loops or fades the gaps. Whether these modes use élastique is unverified.

**"The open-source harmonic/microtonal-friendly warping project"** Jorik mentioned: nothing found advertises 19-TET or Scala support *for stretching*. Closest matches:
- **pvx** (MIT, 2026): microtonal FAQ, cents and `--scale-cents` controls, `pvx warp` and `pvx conform` timeline maps, multi-resolution fusion.
- **@audio/stretch** (MIT): ten algorithms including an SMS mode, with "chord retention" metrics.
- **Signalsmith Stretch** (MIT).
- **Bungee** (MPL-2.0), which Ableton may have forked (unverified).

See the questions in §7.

**Objective measures used in the literature:**
- Roberts & Paliwal's OMOQ (JASA 2021): PEAQ features plus TSM features, fed to a network that predicts MOS.
- Spectral convergence.
- Bungee's tonal error in cents and onset displacement.

We use spectral convergence against an exact synthetic reference, cents error per partial, and pre-echo and rise for transients.

## 3. 3DAW today (R13, `src/dsp/stretch.zig`)

- **PV modes** (Tones, Texture, Complex, Complex Pro): PGHI with the bucket-queue heap, one 4096 window (2048 for Tones), and phase from the mid channel.
- **Complex and Complex Pro** also use Bonada-style onset anchoring: frames whose window holds an onset analyse the source at natural speed with a phase reset.
- **Beats**: segment playback cut at onsets.
- **Re-Pitch**: resampling along the warp map.

Against R26's goals:

| Goal | Today | Why |
|---|---|---|
| Harmonics intact | Mostly. Partial levels within ~0.5 dB on a 12-TET pad, but up to 1.5 dB and lost partials on dense chords. | One window size; partials closer than ~2–4 bins (23–47 Hz) merge |
| Microtonal | Partials 3–30 Hz apart merge. Up to 14 ¢ error; 5–6 of 66 partials of the 19-TET chord unmeasurable. | Same |
| Smooth through drums | Every onset anchors and phase-resets the whole frame, so a pad under hats is disturbed at every hit (11.8 ¢ mean error, 1.8 dB level error in `mix`). | Anchoring is per frame, not per band or per bin |
| Transients | Very good: −50 dB HF pre-echo; Beats is exact | Onset anchoring |

## 4. The prototype

All of this lives in `src/dsp/stretch.zig`, in the `// R26: hq mode` block and in `PvParams` / `HqParams`.

- **`PvOf(cap)`.** The PV voice is now generic over its FFT capacity. `Pv = PvOf(4096)` is unchanged, byte for byte in behaviour; `fft.max_n` went from 8192 to 16384.
- **`PvParams.band` / `split` / `split_oct`.** A voice can keep only the low or the high side of a crossover. The weight is a raised cosine over ±¼ octave, applied to the phase rotation before the inverse FFT. Phases do not depend on the band, so `low + high == full` to float precision (tested).
- **`Hq`.** Two voices on the same input:
  - `lo`: `PvOf(8192)`, 8192/8, band low at 0.08 × Nyquist (~1.9 kHz at 48 kHz). It is anchored at `Source.lo_onsets` only.
  - `hi`: 4096/8 with Complex Pro anchoring, band high.
  - Size: ~1.3 MiB per stereo `Hq`. It never allocates, and output is block-size independent (tested).
- **`lowOnsets`** (control thread, like the onset cache). It keeps the onsets whose energy below the crossover rises by ≥ 6 dB, comparing 40 ms before to 25 ms after, measured with two one-pole low-passes. Kicks and bass plucks pass; hats and snares over a pad do not. Without this, the long band re-anchors the pad at every hat. With anchoring at every onset, mix error is 10 ¢ instead of 3.8 ¢.
- **`hpss` + `HqParams.hpss`.** Median-filter HPSS (Fitzgerald 2010) with soft masks and an optional margin β. The parts always sum back to the input (tested). Off by default (see below).
- **Latency.** For clip playback the PV reads the source ahead, so no latency is added. As a live effect the long band would need 4096 samples (85 ms) of look-ahead.
- **CPU.** About 1.7 % of a core mono (stereo about 2.5–3 %), against 0.75 % for Complex Pro.
- **Engine.** Not wired yet. `warpAlgo` never selects `.hq`. A sixth `WarpMode` needs a `core` enum value, project-file and collab limits, the `.als` mapping (Live has no such mode; import never produces it), an `Hq` voice pool in the renderer, and `lowOnsets` in `OnsetCache`. That is engine work for an M-milestone, not research.

**Negative result: the HPSS hybrid.** The first prototype followed Driedger et al.:
- harmonic part through the two-resolution PV, unanchored;
- percussive part through the anchored 4096/4 PV.

It reached 0 lost partials, but had 2.7 dB partial-level error and −33 dB pre-echo. Soft masks split a stationary partial between the two streams. Each stream integrates its own phase, so the copies interfere. The paper's design uses OLA for the percussive part. There the same problem shows up as the percussive stream's tonal leakage being OLA-garbled, and binary masks would trade it for musical-noise artefacts. The plain band split avoids the issue: only partials inside the ±¼-octave transition see two phase estimates.

## 5. What is still wrong, and the next steps

- **Done (2026-12-10): a window per band.** `HqParams.bands = 4`, the default: 32768 below ~300 Hz, 16384 to ~600 Hz, 8192 to ~1.9 kHz, 4096 above, each band anchored like `lo`. Around a low-band attack the two longest bands fade out and `lo` plays their range (`duckGain`: one long frame cannot place two attacks closer than its window). The narrow bands integrate phases only over their own bins (`PvParams.trim`). Two sines 8 Hz apart now survive a stretch; transients are unchanged; vibrato below 600 Hz gets worse, and CPU is about 1.7× the two-band voice. A/B and numbers: `docs/tests/complexpro-bands/`. Per-frame window choice (next bullet) is still open.
- **Vibrato and fast glides in the low band.** An 85 ms half-window averages a 5.5 Hz vibrato, so the voice gets worse: SC 0.05 → 0.10, f0 error 9 → 10 ¢. A long window is right for stable partials and wrong for moving ones. Next step: choose the window per band and per frame, e.g. from the frame-to-frame instantaneous-frequency change already computed in the PV, or adopt an NSGT design (Ottosen & Dörfler 2017; SELEBI, Akaishi, Holighaus & Yatabe 2026). Either would let `hq` replace Complex Pro instead of sitting beside it.
- **Snare tone and other non-kick low-band attacks** are not anchored, so drum-loop SC is 10 % worse than Complex Pro. Beats is still the right mode for drum loops, as in Live.
- **Partials inside the crossover band** (1.6–2.3 kHz) still see two phase estimates. Phase-aligning the `hi` voice to `lo` across the transition (reuse `lo`'s phase where both are strong) would remove this.
- **Per-bin transient handling** (Röbel 2003) instead of whole-frame anchoring would let Complex and Complex Pro keep pads continuous under hats without a second voice. This is the cheaper alternative to `hq` for full mixes.
- **A sinusoidal "Tones+" mode** (partial tracking with an oscillator bank) is the only design that is exact for any tuning by construction. It is worth an experiment for solo xenharmonic lines; sms-tools (AGPL-3.0) is a licence-compatible reference.

## 6. Tests

`zig build test-dsp`:
- `pv: low + high bands of a crossover sum to the full band`
- `hpss: parts sum to the input; tones go harmonic, clicks percussive`
- `hq: tones keep their frequency, clicks stay sharp, block size independent`
- `lowOnsets: kicks are low-band attacks, hats are not`
- every R13 test, unchanged

The A/B runs as an opt-in test: `TDAW_R26_OUT=<dir>`; see the report.

## 7. Questions for Jorik

1. Which project did you see? A link would help. Best guesses: **pvx** (microtonal FAQ, `pvx warp`), **@audio/stretch**, **Signalsmith Stretch** or **Bungee**.
2. Is "Complex Pro HQ" as a separate mode right, or should Complex Pro itself become `hq` once the vibrato issue is solved? Live has no such mode, so `.als` import would never choose it.
3. What do your microtonal clips sound like: sustained chords and pads (where `hq` wins clearly) or solo lines with vibrato (where it does not yet)?
