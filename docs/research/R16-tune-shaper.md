# R16: production pitch correction (D56) and shaper v2 UI/UX

Thread R16 · 2026-12-07 · branch `claude/r16-tune-shaper-5bd656` · decisions D6, D10, D16, D17, D18, D27, D30, D31, D36, D41, D51, D52, D56, D57, D58, D59 · research only, no product code changed.

**Deliverables**

| What | Where |
|---|---|
| This document | `docs/research/R16-tune-shaper.md` |
| Cited fact sheets (sources for §A1–A3 and §B1) | `docs/research/R16-sources/pitch-correction-survey.md`, `docs/research/R16-sources/shaper-survey.md` |
| Offline experiment (Zig, reuses `src/dsp`), raw results | `experiments/R16-autotune/` (`results.md`) |
| Concept boards: pitch correction | `design/concepts/R16-tune-lens.html` (A), `design/concepts/R16-tune-workbench.html` (B) |
| Concept boards: shaper v2 | `design/concepts/R16-shaper-stack.html` (A), `design/concepts/R16-shaper-focus.html` (B) |
| Shared D58 base skin + D59 theme demo for the boards | `design/concepts/r16-base.css` |

D6: product names appear only in this research text, as the record of what we studied. The boards and any future UI say "pitch correction", "hard-tune", "shaper" and never copy names, layouts or art.

---

## 0. Answer in brief

**Pitch correction (D56).** Keep the M5 core. Our realtime pYIN and TD-PSOLA came out best or level with every alternative we measured, at about 0.7 % of one core. We grow the core into one engine with **two paths that share a data model**:

- The **realtime path** has three stages, each a plug-in point: detector → target engine → shifter.
- The **graphical path** runs analysis → note segmentation → a `PitchEdit` layer of notes on the clip → offline render at higher quality.

Detectors, shifters, segmenters and target/scale engines are **extension points**. Each is a Zig interface in-tree and a `com.3daw.pitch-*` CLAP extension in the D41 SDK, so outside developers can ship a neural detector or a vocoder resynthesiser without touching core. All ML weights must carry a licence the AGPL allows; several popular ones do not (§A3).

**Shaper v2.** Keep the shape engine: `dsp/shaper.zig`, clip-pinned lanes, the same clock for lanes and device. Around it, add:
- a multi-module device: more targets, and one pattern bank of 12 slots shared by all modules;
- point corner kinds and segment types;
- stamps, a step brush and a random brush;
- a rhythm layer that decides where the drawn cycle plays;
- triggers: transport, MIDI, audio transient, envelope follow;
- per-module bands, an offset/lookahead control, and in/out scopes behind the curve.

There are two UI alternatives:
- **Lane Stack**: every module visible as a lane. It matches the clip lanes one to one.
- **Focus Canvas**: one big canvas with a colourful module rail.

---

# Part A: pitch correction

## A1. The field: commercial tools

Full cited notes are in `R16-sources/pitch-correction-survey.md`. The feature sets in short:

| Tool (vendor) | Workflow | Distinctive controls / ideas | Latency (published) |
|---|---|---|---|
| Auto-Tune Pro 11 / 2026 / Advanced (Antares) | realtime "Auto" + graphical "Graph" mode, ARA2 | Retune Speed, **Flex-Tune** (only correct notes that are already close), **Humanize** (sustained notes slower), Natural Vibrato; Classic (old hard-tune) vs Modern modes; Advanced detects the singer's vibrato and leaves it alone even at hard-tune; MIDI target notes, learn scale from MIDI; key detection is a separate plug-in that pushes key and scale | Advanced "Live" 0.84 ms at 44.1 kHz; AutoTune 2026 low-latency "2.5 ms" (Antares' own sample counts disagree) |
| Auto-Tune Artist / EFX+ | realtime | **Throat length** (formant/tract scaling), pattern generator that sets the targets, XY pad over pitch × throat | low-latency toggle |
| Throat (Antares) | realtime | physically modelled vocal tract: neutralise the singer's tract, resynthesise through a 5-point user tract; glottal waveform, breathiness | — |
| Melodyne 5 (Celemony) | graphical, ARA | amplitude-shaped **note blobs** with the pitch curve drawn through them; separate tools for pitch centre, **modulation** (vibrato) and **drift**, each 100 % = original, 0 % = straight, −100 % = inverted; formant, amplitude, fade, sibilant tools; note-assignment mode to fix the detection without touching audio; polyphonic (DNA); MIDI export | offline |
| Waves Tune Real-Time | realtime | Speed vs **Note Transition** (separate), Correction %, **tolerance in cents + time** before correcting, vibrato dampen/exaggerate, per-note legal/illegal/forced up/down | reports 0, actually 0–4 ms depending on note |
| RePitch / VocAlign (Synchro Arts) | graphical, ARA2 | draw, shaper and warp points on the pitch curve; macros; multitrack; VocAlign matches the timing and pitch of a double to a guide | — |
| Little AlterBoy (Soundtoys) | realtime | transpose / quantize / robot (one note); formant knob; MIDI melody in robot mode | — |
| Newtone / Pitcher (Image-Line) | graphical / realtime | per-note centre, variation, transition, formant, slicing; MIDI export | — |
| Logic Flex Pitch | graphical | **on-note hotspots** for drift, fine pitch, gain, vibrato, formant; create a MIDI track from the pitch data | offline |
| Cubase VariAudio 3 | graphical | segments with **smart controls on the segment** (quantize, straighten, formant handles); scale assistant; extract MIDI | offline |
| MetaTune (Slate) | realtime | Speed, Amount, Sustain, **note stabiliser** (ignores notes shorter than 40/80/200 ms, +280 ms latency), chromatic toggle, A4 ref | about 3 ms |
| RipX (Hit'n'Mix) | graphical, polyphonic after source separation | blobs on separated stems, pitch to scale | offline |
| ACE Studio, Kits.ai | neural resynthesis | edits re-synthesise the voice (AI vocoder) instead of DSP shifting; two-layer pitch (generated + user) | offline |

Patterns that matter for us:
1. **Every serious tool has both paths**: realtime with a few macro controls, plus a note editor. They share key/scale and formant concepts.
2. **Vibrato and drift are first-class.** The modern idea is to decompose pitch into *centre + slow drift + vibrato*, correct the centre, and scale the other two independently. The newest realtime tools do this live too.
3. **Tolerance gates** (Flex-Tune, cents + time tolerance, note stabiliser) are what makes correction sound natural. Speed alone is not enough.
4. **MIDI in both directions**: MIDI notes as targets, and detected notes exported as MIDI.
5. **Formant/throat** is a separate axis from pitch, and the creative effects (gender, size) live there.
6. **Latency:** live-oriented tools sit at **1–4 ms**. A singer on in-ears wants ≤ 5 ms (Shure guidance). Studies put the tolerable range at 1.4–42 ms depending on instrument and monitoring (Lester & Boley, AES 2007), and the mean just-noticeable latency at 49 ms (Schmid et al., ACM AM 2024). **Our 33 ms is fine for mixing and for wedge monitoring, but not for in-ear live vocals.** A low-latency mode is a real requirement (§A4.4).

## A2. The field: research literature

Citations, numbers and licences are in the fact sheet. What we take from it:

**Pitch detection.**
- YIN (de Cheveigné & Kawahara 2002) and pYIN (Mauch & Dixon 2014) remain the classical baseline. pYIN's probabilistic thresholds and HMM give the voicing decision and remove octave jumps. CREPE measured pYIN at RPA 0.990 on synthetic RWC and 0.919 on MDB-stem-synth.
- Neural monophonic trackers:

  | Model | Size | Accuracy / speed |
  |---|---|---|
  | CREPE (2018) | 487 k (tiny) – 22 M | RPA 0.967 on MDB |
  | SPICE (2020) | 180 k – 2.4 M | self-supervised |
  | **PESTO v2** (Riou et al., TISMIR 2025) | **≈ 130 k** | streaming, RPA 97.7 % on MIR-1K vs CREPE 97.5 %; < 10 ms per frame; lag ≈ 70 ms without its "buffer refilling", about hop/2 with it |
  | SwiftF0 (2025) | 96 k | — |
  | HarmoF0 (2022) | 377 k | — |
  | PENN (2023) | — | — |
- For **vocals inside a mix**: RMVPE (Interspeech 2023, 90 M params, 95.4 % on MIR-1K mixtures vs pYIN 77 %) and FCPE (2025, 10.6 M, fastest on GPU).
- Polyphonic notes with bends: Basic Pitch (16.8 k params, Apache-2.0).

**Note segmentation.**
- pYIN's note HMM and Tony (Mauch et al., TENOR 2015) cover monophonic voice, including split/merge and alternative candidates.
- VOCANO (ISMIR 2021) and ROSVOT (ACL 2024) transcribe singing in mixtures.
- Melodyne's segmentation is described only in its patent (US 8,022,286).

**Shifting and resynthesis.**
- TD-PSOLA (Moulines & Charpentier 1990) is formant-preserving by construction for one voice.
- A phase vocoder with phase locking (Laroche & Dolson 1999) plus envelope correction (cepstral; true envelope by Röbel & Rodet, DAFx 2005; LPC) works for any material but needs explicit formant handling and smears on fast ratio changes.
- Source-filter vocoders such as WORLD (Morise 2016, BSD-3) separate f0, envelope and aperiodicity. This makes pitch, formant and breathiness independent and suits big shifts and *editing*, at some "vocoded" colour.
- Neural:
  - DDSP (Engel 2020), NSF (Wang 2019), SiFi-GAN (2023) are f0-controllable vocoders.
  - The PC-NSF-HiFiGAN family does formant-preserving pitch shifts, but its weights are non-commercial.
  - Vocos (MIT) is fast but not f0-conditioned.
- Neural resynthesis is where commercial "AI pitch editing" is heading. Today it is offline-path material.

## A3. Licences: what the AGPL-3.0 build may ship

| Usable (code and weights) | Trap |
|---|---|
| pYIN / Tony (GPL-2.0+), WORLD (BSD-3), Rubber Band (GPL-2.0+), Signalsmith Stretch (MIT), **PESTO (LGPL-3.0, weights in repo)**, CREPE / torchcrepe (MIT), SwiftF0, HarmoF0, PENN (MIT), Basic Pitch (Apache-2.0), RMVPE (Apache code; the commonly used weights are tagged MIT on the RVC hub, provenance unverified), DDSP (Apache), HiFi-GAN, SiFi-GAN, Vocos (MIT), Celemony's **ARA SDK (Apache-2.0)** | **FCPE's paper weights: CC BY-NC-SA.** **openvpi NSF-HiFiGAN / PC-NSF-HiFiGAN weights: CC BY-NC-SA.** These drag in DiffSinger, DDSP-SVC and RVC setups that use them. ROSVOT weights: licence unstated and trained on NC data. SPICE TF-Hub weights: licence not confirmed. |

**Datasets for tests:**
- In the repo: **Vocadito** and **VocalSet / Annotated VocalSet** (CC BY 4.0), PTDB-TUG (ODbL, speech).
- Evaluate locally only, never vendor: MDB-stem-synth, the choral sets, CSD, GTSinger, M4Singer (all NC), and MIR-1K / NUS-48E / MIR-ST500 (no licence).

Rule proposed (A27 below): the plug-in manifest of every model-based extension declares the code *and* weights licence. The bundled set must be AGPL-compatible. Third-party plug-ins load whatever the user installs.

## A4. Experiments: our Tune against alternatives

`experiments/R16-autotune/`: a standalone `build.zig` imports the repo's `src/dsp` (pYIN, Tune, FFT, the stretch resampler) and `src/io/wav.zig`. All the comparison code is written in the experiment from the papers. Run it with `zig build run -Doptimize=ReleaseFast`. Full tables are in `results.md`, and listening files are written to `zig-out/listen/` (not committed).

**Material**
- **Synthetic singer with exact ground truth**:
  - a harmonic source with an analytic envelope (source tilt × 4 parallel formant resonances, 5 vowels, legato formant glides);
  - scoops into notes, legato glides, vibrato with a delayed onset, slow drift and jitter (~12 c and ~5 c rms), shimmer;
  - aspiration noise, fricative bursts, breaths;
  - a 7.6 s A-minor phrase, A2–E4, with notes sung −30 … +25 c off, and one note at 87 Hz.
  - Female variant: +12 st, formants ×1.17. Noisy variants: 20 dB and 10 dB SNR white noise.
- **Local TTS voices** (`gen_fixtures.sh`, macOS `say`, generated on the machine and not committed): three speech voices and two "singing" novelty voices. They have no ground truth, so they are used for agreement and behaviour only.
- **Not done:** real recorded vocals. Downloading datasets needs Jorik's OK (A27, Q7). Vocadito and VocalSet are the candidates.

### A4.1 Detection (E1)

Frames within 15 ms of a voicing change are skipped. RPA = raw pitch accuracy (±50 c).

| Material | Detector | look-ahead | VR % | VFA % | RPA % | median / p95 err |
|---|---|---|---|---|---|---|
| male, clean | **pYIN realtime (M5)** | 16.6 ms | 99.4 | 0.0 | 99.4 | 2.3 / 6.8 c |
| | pYIN offline Viterbi | offline | 100.0 | 0.0 | 100.0 | 2.3 / 6.8 c |
| | plain YIN (thr 0.15) | 16.6 ms | 99.9 | 0.0 | 99.5 | 2.0 / 6.7 c |
| | low-latency YIN (fmin 100 Hz, W 384) | 11.0 ms | 93.0 | 0.0 | 90.7 | 2.0 / 6.3 c |
| female, white noise **10 dB SNR** | pYIN realtime (M5) | 18.1 ms | **32.9** | 0.0 | **32.9** | 3.3 / 11.5 c |
| | pYIN offline Viterbi | offline | **93.7** | 0.0 | **93.3** | 5.8 / 30.1 c |
| | plain YIN | 12.5 ms | 34.4 | 0.0 | 33.6 | 3.3 / 11.6 c |
| | low-latency YIN | 9.0 ms | 35.1 | 0.0 | 34.4 | 3.5 / 12.0 c |

The male voice at 20 dB SNR and the clean female voice behave like the clean male voice (RPA 99.1–99.8 % for every detector except low-latency YIN).

On the **TTS voices** (E4, with offline Viterbi as the reference):

| file | RT voicing agree | RT pitch agree | YIN pitch agree | octave glitches/min RT / Viterbi / YIN |
|---|---|---|---|---|
| speech ×3 | 87–94 % | 84–93 % | 85–93 % | 0 / 0 / 0 |
| sung "cellos" | 90.2 % | 89.0 % | 90.2 % | **0 / 0 / 54** |
| sung "good news" | 97.7 % | 97.4 % | 97.3 % | **2.8 / 0 / 14** |

What this tells us:
- **The realtime voicing decision collapses in heavy noise, and the offline path does not.** At 10 dB SNR our realtime pYIN marks only 33 % of the sung frames voiced. Offline Viterbi over the *same candidates* keeps 93.7 %. The forward filter's "P(voiced) > 0.5" threshold is the weak point: unvoiced frames pass the input through uncorrected, so a noisy live vocal would go largely untuned. The fixes for T3 are a voicing threshold or hysteresis tuned on a noise sweep, a short fixed-lag smoother (a few frames of look-ahead, which the shifter's 33 ms already covers), or an SNR-adaptive yin-trust. This is the most important finding of E1.
- On clean synthetic voice **every detector is within ~1 %**, and fine accuracy (~2–3 c median) is set by vibrato and jitter inside the analysis window, not by the algorithm.
- The **HMM earns its keep on harder material.** Plain YIN produces octave jumps (54/min on the cello-like voice) that the HMM removes. A hard-tune engine turns each octave jump into an audible glitch.
- **Low-latency YIN loses the 87 Hz note** (VR 93 %). Latency is set by the lowest pitch: 2.3·fs/fmin for the shifter, ≈ (W + τmax − (W+τ)/2) for the detector. So a **voice-range control is the cheapest latency lever** (A23 already proposed it).
- Realtime vs offline differ by 0.6 % RPA here and by 3–16 % voicing agreement on speech, where onsets are short. That is the gap the graphical path's Viterbi re-analysis closes.
- pYIN realtime costs **0.68–0.74 % of one core** (mono, 48 kHz, ReleaseFast).

### A4.2 Correction (E2)

Tune in A minor. Output pitch is measured with offline pYIN against the intended note, from 120 ms after the note starts to 50 ms before it ends.

| Case | in rms | out rms | out ≤ 5 c | out ≤ 10 c |
|---|---|---|---|---|
| male, speed 0 | 30.2 c | 24.5 c | **90.1 %** | 92.3 % |
| female, speed 0 | 28.5 c | 20.8 c | 85.0 % | 92.3 % |
| male, 20 dB SNR, speed 0 | 30.2 c | 24.1 c | 88.6 % | 93.2 % |
| male, speed 40 ms + humanize 0.5 | 30.2 c | 27.6 c | 24.7 % | 45.5 % |

- At speed 0, 9 in 10 frames land within 5 c of the right note (input: 21 % within 10 c). The hard-tune core works.
- The **tail is the work item:** p95 is 41–97 c. These are frames where the corrector held or picked the neighbouring note, during vibrato swings or glides near a scale midpoint. Hysteresis (0.15 st) and the per-frame note choice are the suspects.
- The v2 target engine should pick notes on **segments** (centre over the note), not frames, and gate with a Flex-style tolerance. Next experiment: a per-note error breakdown (Q8).
- At 40 ms + humanize the output keeps vibrato and drift, as intended. A natural-mode metric has to score the *centre* of each note, not every frame. The harness needs that metric before the natural mode can be judged.

### A4.3 Shifting and formants (E3)

A sustained clean vowel at a constant shift.
- **formant err** = RMS dB between the output harmonics below 5 kHz and the *exact* source envelope at the new harmonic frequencies. Lower means formants are better preserved; ≈ 5–6.5 dB is "formants moved with pitch".
- **resid** = energy that is not at the output harmonics (artefacts).

| Input, shift | PSOLA formant 1 (ours) | PSOLA formant 0 | PV + resample | PV + cepstral env | PV + true envelope |
|---|---|---|---|---|---|
| male /a/ −4 st | **3.6 dB**, −28 dB | 5.7, −54 | 5.7, −74 | 4.0, −25 | 3.9, −37 |
| male /a/ +2 st | 3.1, −37 | 4.7, −39 | 4.7, −75 | 3.7, −25 | **2.6**, −45 |
| male /a/ +4 st | 3.5, −35 | 6.2, −37 | 6.2, −74 | 4.2, −19 | **3.2**, −37 |
| female /i/ −4 st | **2.7**, **−15** | 6.5, −68 | 6.5, −82 | 5.9, −40 | (6.5, invalid) |
| female /i/ +2 st | **2.3**, −29 | 5.1, −51 | 5.1, −84 | 3.9, −42 | (6.4, invalid) |
| female /i/ +4 st | **3.1**, −30 | 5.0, −50 | 5.0, −97 | 6.5, −35 | (7.6, invalid) |
| CPU, % of one core, mono | **0.67–0.74** (incl. detection) | same | 0.84–0.98 | 1.2–1.3 | 12.4–13.8 (40 iterations, unoptimised) |

Pitch accuracy was 0.00 c for every shifter on this material.

What this tells us:
- **Our TD-PSOLA is the best formant-preserving shifter we measured at the lowest CPU.** Only the true-envelope PV beats it, slightly, on the male voice, at 18× the CPU. The plain cepstrum is worse than PSOLA in every case: the cepstrum is a log-average of peaks and valleys, so it under-reads the envelope. This confirms A21 and D18's direction.
- **PSOLA's known weakness shows in the residual.** −15 dB on the female /i/ −4 st is grain doubling/omission noise. It is worst for high voices shifted down, where the grains overlap least. Two v2 items follow:
  1. pitch marks at glottal closure instants instead of a period grid;
  2. grain length adaptive to the *output* period, with a 3-period window on downward shifts.
- PV without envelope correction moves the formants exactly as resampling does (= PSOLA formant 0). The formant knob's "0" end is therefore already exactly "chipmunk".
- The **true-envelope rows for the female voice are invalid.** The residual estimate fell below the floor (−192 … −201 dB), which means that implementation misbehaves at a lifter of 72 quefrency samples. It is left in `results.md` and flagged, not fixed: it does not change the conclusion, and a real implementation would follow Röbel's published order selection.

### A4.4 Latency budget

Today's numbers at 48 kHz:

| Mode | Detector look-ahead | Shifter | Total |
|---|---|---|---|
| Standard (fmin 70 Hz), today | ≈ 17 ms | 32.9 ms reported (covers both) | **32.9 ms** |
| Voice range "Mid" (fmin 110 Hz), est. | ≈ 11 ms | 2.3·fs/110 ≈ 21 ms | ≈ 21 ms |
| Voice range "High" (fmin 160 Hz), est. | ≈ 8 ms | ≈ 14 ms | ≈ 14 ms |
| **Live mode target** | **≤ 5 ms** | | **≤ 5 ms** |

A **Live mode** can reach ≤ 5 ms with:
- a causal detector: YIN on the last 1–2 periods with a short-memory HMM, or PESTO-style streaming;
- PSOLA that synthesises from *past* periods only: no look-ahead, extrapolate the last mark;
- the vibrato engine off.

The cost is accuracy at note onsets. This is the documented trade-off of the low-latency modes in commercial tools. Shipping it needs its own experiment (E5 in the roadmap).

## A5. Recommended architecture

### A5.1 Shape

```
                 ┌──────────── shared model: core.project ──────────────────────────────┐
                 │ Tune device params (fx table)  ·  PitchEdit layer on a clip (notes)  │
                 └──────────────────────────────────────────────────────────────────────┘
REALTIME PATH (audio thread, per device)                GRAPHICAL PATH (worker threads, per clip)
 input ─► Detector ─► TargetEngine ─► Shifter ─► out     clip audio ─► Detector(offline) ─► Segmenter
          (stream)    (scale/MIDI/                         (Viterbi /       (notes: start, end,
                       flex/humanize/                       neural, GPU      centre, drift, vibrato,
                       vibrato split)                       allowed)          level, formant)
                          ▲                                       │
                     MIDI targets                                 ▼
                                                 PitchEdit (user edits, CRDT) ─► target f0(t),
                                                 formant(t), level(t) curves ─► Shifter(offline,
                                                 HQ) ─► rendered cache ─► played as the clip
```

**Three stage interfaces.** The same contracts serve the realtime and offline paths; a capability flag says which paths an implementation supports.

1. **`Detector`**
   - `prepare(fs, fmin, fmax, mode)`
   - `push(samples) → frames` with `{t_center, f0, p_voiced, candidates[], latency}`; realtime implementations report their look-ahead.
   - `analyse(clip) → frames`, offline, may use the GPU.
2. **`TargetEngine`** (pure, no audio)
   - frames + params (key, scale mask or tuning table, MIDI targets, speed, humanize, flex tolerance, vibrato keep %, drift keep %) → per-frame `{target_ratio, formant_ratio, note_id}`.
   - Microtonal tunings (Scala-like tables) and harmony generation plug in here.
3. **`Shifter`**
   - `prepare(fs, max_ratio_range)`
   - `process(in, ratio_curve, formant_curve, voicing_curve) → out`
   - `latency()`, `realtime: bool`, `quality_modes`.
   - TD-PSOLA is the built-in. A source-filter vocoder (WORLD-class, BSD) is the second built-in for the offline path (big shifts, breath/aperiodicity editing). Neural resynthesis comes as SDK plug-ins.

Plus **`Segmenter`** (frames → notes) for the graphical path. The built-in is the pYIN note HMM / Tony approach on Viterbi frames.

**Why this split:**
- The experiments show detection, target logic and shifting fail in *different* ways: octave jumps, wrong-note tails, grain noise. Each can be improved, swapped and golden-tested on its own.
- It is also the natural seam for outside developers.

### A5.2 The shared note model (`PitchEdit`)

A layer on an audio clip, like clip-pinned shaper lanes. It holds a map of notes by id, so concurrent edits merge in Loro (D38, R7 §7.5's "points are a map").

```
PitchNote { id, t0, t1 (source frames), centre_target (midi, cents), centre_amount 0..1,
            drift_keep 0..1, vibrato_keep −1..2, vibrato_rate_scale, transition_in/out ms,
            formant_st, level_db, bypass }
PitchCurve (optional, drawn) { id, points… }  // overrides notes where present
```

- **Rendering**:
  - target f0(t) = centre + drift_keep·drift(t) + vibrato_keep·vib(t);
  - drift and vibrato come from decomposing the detected curve: a low-pass below ~3 Hz gives the drift; a 3–9 Hz band-pass gives the vibrato;
  - transitions are raised-cosine glides between neighbouring centres.
- The result is rendered offline by the chosen shifter into a cache, keyed like the stretch cache (R13). It plays as the clip's audio.
- **Edits are `core.Command`s**: undo, MCP and collaboration come for free (D13, D14).
- **MIDI:**
  - **Notes → MIDI clip** exports the segmentation.
  - **MIDI → targets** is the device's *Target: MIDI* source. This also closes the M5 gap where `target_note` is not wired.

### A5.3 Extension points via the SDK (D41)

The CLAP + `com.3daw.*` extension set gains four interfaces. These interfaces are themselves a proposal (A28).

| Extension | Host calls | Plug-in provides |
|---|---|---|
| `com.3daw.pitch-detector` | prepare / push / analyse | frames, latency, realtime/offline flags, licence manifest |
| `com.3daw.pitch-target` | map(frames, params) | target and formant ratios, extra per-note properties |
| `com.3daw.pitch-shifter` | prepare / process with control curves | audio, latency, quality modes, licence manifest |
| `com.3daw.note-segmenter` | segment(frames, audio) | notes |

Rules:
- A plug-in's **extra per-note properties** (say "breath" or "growl" from a neural resynthesiser) are declared in the manifest. The editor shows them as inspector rows and blob handles with no UI code: ZON panels (D53) and parameter addresses (D51).
- Built-ins implement the same interfaces in Zig (vtables), so they are the reference implementations, and the **golden tests are interface tests**: any detector must pass the synthetic suite within tolerance (A4 harness → `tests/`).
- **ML runtime:** small models (PESTO 130 k, SwiftF0 96 k, Basic Pitch 17 k) are small enough to run as hand-written Zig inference on the CPU. Larger ones (RMVPE, vocoders) need a runtime, either ONNX Runtime (MIT) or WebGPU compute through Dawn (D40). Built-ins stay ML-free until Jorik picks (Q3).

### A5.4 CPU and GPU budgets (proposed)

| Path | Budget | Today |
|---|---|---|
| Realtime, per instance (stereo, 48 kHz) | ≤ 2 % of one core at Standard, ≤ 3 % at Live | 0.7–1.3 % (M5 docs, E2/E3) |
| Realtime: no GPU | the audio thread never waits on the GPU | — |
| Offline analysis per clip | ≤ 0.05× realtime CPU (a 3-min vocal in < 10 s); GPU allowed for neural detectors, on a worker thread | Viterbi pYIN ≈ 0.01× |
| Offline render | ≤ 0.2× realtime per edited clip, incremental (only changed notes re-render, crossfaded at note boundaries) | PSOLA ≈ 0.007× |

### A5.5 Roadmap for the D56 focus track

| Step | Content | Proves |
|---|---|---|
| T1 | Stage interfaces in-tree (`dsp/pitch/{detector,target,shifter,segmenter}.zig`); M5 Tune re-expressed on them, bit-exact against today | the split costs nothing |
| T2 | Test corpus: synthetic suite from the R16 harness + Vocadito/VocalSet (after Jorik's OK), golden metrics: RPA, octave glitches, on-note error, formant err, residual | numbers before features |
| T3 | Noise-robust voicing (fixed-lag smoother, tuned threshold; E1 10 dB case) + target engine v2: note-level choice, Flex tolerance, vibrato/drift split (keep %), MIDI targets wired, custom scale mask, key detection from note histogram | noisy vocals stay corrected; the wrong-note tail (A4.2) gone |
| T4 | Shifter v2: glottal-closure pitch marks, adaptive grains, explicit formant/throat warp | the −15 dB residual case improved |
| T5 | Graphical path: offline Viterbi + segmenter, `PitchEdit` layer, render cache, the chosen editor UI (§A6), MIDI export | the D56 "rich" workflow |
| T6 | Live mode (≤ 5 ms) and voice-range selector | in-ear live use |
| T7 | SDK extensions published (`com.3daw.pitch-*`), example plug-in (e.g. PESTO detector, LGPL weights) | "extendable so people can develop it" |
| T8 | Source-filter offline shifter (WORLD-class); neural resynthesis as third-party plug-in | big edits, breath, timbre |

## A6. UI: two alternatives

Both use the D58 base skin (see "UI base" below) and a proposed **12-hue pitch-class ring**: C red → B pink. The same note has the same colour on the device, in the editor and in the piano roll, and a scale reads as a colour chord. The ring is provisional until R14 (the shared identity) settles its palette rules (Q5).

The boards follow D36: live curves are data and scroll with the audio; the chrome never animates. They follow D57: hover/pressed/focus states and cursors on every handle.

**Alternative A, "Pitch Lens"** (`design/concepts/R16-tune-lens.html`)

One canvas serves both paths:
- **Live view:**
  - a keyboard axis with scale rows tinted;
  - the sung curve (thin grey) and the corrected curve (thick, coloured by pitch class);
  - the correction drawn as an amber **gap fill** between them;
  - a fixed "now" line.
- **Capture:** freezes the take into blobs on the same grid.
- **Blob handles:** body = pitch, top bar = drift kept %, wave handle = vibrato depth, end diamonds = transitions.
- **Side panel:** a **scale ring** (key/scale picker and live note readout) and grouped knobs (Correction: Speed, Humanize, Flex, Vibrato; Voice: Formant, Preserve, Range, Mix).
- **Header:** detector and shifter pickers that list SDK plug-ins.
- Strength: one mental model.
- Cost: a big device panel, and still single-track.

**Alternative B, "Workbench"** (`design/concepts/R16-tune-workbench.html`)

A small dense rack device, with a strip view, a scale keyboard that doubles as the note filter, and generic FX rows. Graphical editing goes in a separate **Pitch area editor** (D27):
- all vocal tracks at once, the lead editable and harmonies as ghosts (D30);
- one tool per property (centre, drift, vibrato, transition, formant, level, split, draw);
- macro sliders on the selection;
- a time-per-note histogram on the keyboard edge, which feeds key detection;
- "Notes → MIDI clip".
- Strength: scales to real sessions with comping and harmonies.
- Cost: two surfaces to build.

Both alternatives combine well: A's live view could be B's device in an enlarged state. That choice is Jorik's (Q4).


## UI base: D58 aesthetic and D59 themes (applies to A6 and B4)

On 2026-12-07 Jorik set the base design direction after the first board drafts. All four boards now sit inside it. They share one skin, `design/concepts/r16-base.css`, and each board carries a small inline helper script.

**What the boards use, by element**

| Element | Treatment |
|---|---|
| Base | near-black, hard edges (radius 0), hairline frames |
| Panels | read as **sci-fi instrument modules**: corner brackets on each device and editor panel |
| Labels and readouts | monospaced, upper-case |
| Telemetry row | under each main canvas, raw numbers: detected Hz, P(voiced), shift in cents, latency, CPU, cycle phase, gain reduction, cutoff, hits per bar, offset |
| Data | **data-first**: pitch curves, shapes, scopes and blobs are the brightest things on screen |
| Neon glow | only on data strokes; chrome never glows. A static SVG filter, not animation (D36). Toggleable. |
| Colour | dark grey chrome; colour lives in the data (12-hue pitch ring, per-module shaper colours) and in one neon accent for active state |

**Theme demo (D59).** A bar on top of each board switches instantly between three themes. All three change only custom properties, so they are tokens a theme file could set:
- **Base · brutal**
- **Phosphor**: monochrome green CRT, with the data hues remapped
- **Alien desk**: chamfered panels, 2 px violet frames, large magenta brackets, acid-green accent, shifted data palette

**What a theme may restyle**

- **Panels (per panel, D59 "per-panel styles")**
  - chamfer size
  - outline weight and colour
  - corner-bracket size and colour
  - material (fill)
  - header density
- **Palettes**
  - the pitch-class ring
  - the per-module shaper colours
  - the accent and neon colours
  - a per-tool palette shift
- **Data line styles**
  - stroke widths
  - glow on/off and strength
  - gap-fill and scope opacity
  - scope drawing style (bars, line, dots)
- **Instrument faces**
  - scale ring as ring, polygon or strip
  - knobs as arc, bar or numeric
  - rhythm steps as blocks, LEDs or ticks
  - keyboard axis as slab, bar or tick
  - blob style: filled envelope, outline or bar
- **Type**
  - data font
  - label case

**What a theme may not change.** These are kept so every theme stays usable and testable over MCP:
- axes, grids, units and values;
- hit-target sizes and the D57 hover/pressed/focus states;
- the distinct shapes of the point corner kinds (□ ◇ ○);
- the *meaning* of the danger colour, e.g. the time module's "buffer not filled" wedge.

Each board lists its own restylable elements in a "D58 base · D59 themeable" card.

These tokens are proposals for R14. Theme geometry, meaning chamfers, brackets and materials as tokens, is the part D59 adds beyond D29's colour tokens. It needs support in the layout kit and the renderer: `src/ui/layout` panels drawing a clip path and brackets. That is engineering for the identity track, not for R16.

---

# Part B: shaper v2

## B1. The field

Cited fact sheet: `R16-sources/shaper-survey.md`, from vendor manuals for ShaperBox 3, Gatekeeper, Effectrix 2 and Tremolator, plus Image-Line, Ableton and Bitwig docs. Kilohearts Trance Gate, Kickstart 2, Duck and LFO Tool have thinner sources, marked there.

**What everyone has**
- A breakpoint editor: click to add, drag, bend a segment, box-select and scale.
- Grid and snap with triplets and dotted values, and a snap-override modifier.
- Synced rate plus free Hz.
- Retrigger modes and one-shot.
- One declick "smooth" control.
- Shape presets (basic waves and musical categories).
- Flip/invert/randomise/double.
- A live playhead.
- Depth and offset.
- Sidechain as a driver.

**Distinctive ideas worth adopting** (described generically)
1. **Point corner kinds** (hard, soft, smooth): a local declick instead of a global smooth knob.
2. **Repeating stamps:** each click drops the next line, arc, S or a brush after the previous one, and any selection becomes a brush. This is D31's "shape stamps".
3. **Segment types** beyond tension: hold, stairs, pulse, half-sine, S.
4. **Output trace and scopes:**
   - the effective post-smoothing value drawn behind the curve;
   - input (grey) and output (coloured) oscilloscopes over one cycle;
   - a sidechain overlay.
5. **Time semantics:**
   - y = "how far back";
   - reverse-speed diagonals;
   - a "buffer not filled" safety zone;
   - a step micro-fade instead of generic smoothing.
6. **Pattern banks switched by MIDI** (8–36 slots), with one key reserved for retrigger and slots linked across modules.
7. **Audio transient trigger:**
   - band-limited detector, threshold, algorithm choice;
   - **listen to what the detector hears**;
   - ±ms nudge;
   - emit MIDI per hit;
   - cost: 14–24 ms + 6 ms lookahead in one product.
8. **One offset control** spanning lookahead (negative) to delay (positive).
9. **Envelope tracing:** build a shape from a file's loudness or the live sidechain.
10. **Rhythm layer above the shape:** steps that place whole cycles, with per-step length. Shapes and rhythms are saved separately.
11. **Per-module multiband** with polymetric loop lengths.
12. **Clip envelopes that are relative and can be unlinked** from the clip loop (own length). A sample-offset envelope is a mini time-remap.
13. Groove / feel / accent as separate macros.
14. Velocity, key, random or alternate per trigger driving depth or time-scale.

## B2. What 3DAW has today

- `dsp/shaper.zig` (M2 WS-S):
  - one `Shaper` per lane or device;
  - targets volume, pan, filter cutoff (2-pole SVF) and time;
  - clocked by absolute song position, so lane and device stay in phase; clip lanes anchor at clip start;
  - R7 exponential bend per segment;
  - live edits ramp over 5 ms, and time jumps crossfade.
- `core.project.Shape`:
  - target, rate (13 values incl. triplet/dotted/free), free_hz, depth, phase;
  - up to **32 points** `{x, y, bend}`.
- `Lane {id, clip, on, shape}`.
- Commands `set_shape`, `add_shaper_lane`, `set_lane_on`.
- `ui/shaper_ui.zig`: lanes over track rows and clip bodies, a point editor, target/rate chips. Modulators (LFO, random) reuse the same editor (M3).

## B3. Proposed v2 feature set

Grouped by what it touches. ★ = in both UI alternatives' first cut.

**Shape (core model)**
- ★ `ShapePoint.corner: {hard, soft, smooth}`.
- ★ Segment type on the segment's end point: `{curve, hold, stairs(n), pulse(n), s_curve, half_sine}`. `n` reuses `bend`'s range, so the struct stays small.
- Raise `max_shape_points` from 32 to 128. The struct is copied per command, so this needs a decision, or a move to a slice in the CRDT (Q10).
- ★ Shape operations as commands: invert, mirror, ×2/÷2, randomise (vertical only / grid snapped / keep edges), quantise to grid, simplify.

**Device (multi-module)**
- `ShaperDevice { modules[≤ 8], patterns[12], active_pattern, trigger, offset_ms, mix }`. `Module { target, shape per pattern slot, depth, rate (own, polymetric), band, smooth_ms, on/solo }`.
- ★ New targets:
  - drive (tanh, 2× OS, reusing `dsp/sat.zig`);
  - width (M/S);
  - crush (bit/rate);
  - noise (gated noise layer);
  - **any parameter**: the module becomes a modulator with a D52 route, which already exists for LFOs.
- Bands per module: full / low / mid / high / M / S, through `dsp/xover.zig`.
- ★ **Pattern bank (12 slots)**: one slot stores all modules. Switching comes from MIDI notes (C1–B1, C0 = retrigger), an automatable *Pattern* parameter, or a click.
- **Rhythm layer**: 16–32 steps `{play | rest | tie, probability}` deciding where cycles play. It is stored apart from the shape, so shapes and rhythms are browsed separately in ⌘K.

**Triggers**
- ★ Transport (today; song-position locked).
- ★ MIDI note: restart; legato = no restart; sustain loop between two points while the note is held.
- ★ Audio transient on the sidechain (R7 §6 sidechain edges):
  - band-pass, threshold, hold, nudge;
  - **listen** routes the detector signal to cue;
  - **emit MIDI** per hit;
  - can reuse `stretch.detectOnsets`'s spectral flux, made causal.
- Follow: a continuous envelope drives the value, which turns the shaper into a dynamics tool, as in ducking.
- One signed **offset** control: negative = lookahead (added to PDC), positive = delay.

**Feedback (visual)**
- ★ Input/output scopes behind the curve, folded over the last N cycles.
- ★ Effective-value trace.
- Sidechain overlay on hover.
- Time module: diagonals plus the buffer-not-filled wedge (device only; clip lanes render from the file and may read ahead, R7 §7.5).

**Timeline**
- ★ Device stacks and clip lanes are the same object. A clip can carry a whole module stack.
- **Unroll to automation** (R7 §7.5).
- **Unlink from clip loop** (own length).
- Insert a shape into an automation selection (D31).

**Library**
- Shapes, rhythms and full presets as three browsable kinds.
- **Envelope trace from audio**: pick a clip and generate the shape from its loudness.

## B4. Shaper UI: two alternatives

Module colours are proposed:

| Module | Colour |
|---|---|
| volume | amber `#f2a33a` (= accent) |
| pan | teal |
| filter | violet |
| time | magenta |
| drive | red-orange |
| noise | slate |
| width | green |
| crush | yellow |

They are provisional until R14 (Q5).

**Alternative A, "Lane Stack"** (`design/concepts/R16-shaper-stack.html`)
- Each module is a lane drawn over the audio it shapes: grey input, coloured output with Before/After on, and a white effective trace.
- The header has rate/depth/band; the right column has readouts.
- A pattern bank row sits on top, with 12 thumbnails.
- The second panel shows the **same stack pinned under a clip** in the arrangement, with ghost cycles and "Unroll".
- Strength: module interplay is visible, and device and timeline look the same.
- Cost: lanes are short, so precise drawing needs a zoom (double-click a lane = full height).

**Alternative B, "Focus Canvas"** (`design/concepts/R16-shaper-focus.html`)
- A **colourful module rail** with live thumbnails on the left.
- A tool rail: select, pen, stamp, step, random, erase, mirror, invert, ×2.
- **One tall canvas** with scopes, effective trace and corner-kind glyphs (□ hard, ◇ soft, ○ smooth).
- A **rhythm layer** under the canvas.
- A side panel with the segment-type picker, output (depth, smooth, offset, band) and the stamp palette.
- Below: the **Time** view (y = seconds back, diagonals, unfilled wedge) and the **Audio trigger** view (band-limited sidechain, threshold, detected hits, Listen, Emit MIDI).
- Strength: drawing precision and sound design.
- Cost: the device looks unlike the clip lanes.

A hybrid is likely: A as the device's default view and B as its "expand" view. The same split could apply to the clip lane editor.

## B5. Engineering notes

- **Engine:** v2 is additive.
  - `Shaper.processAt` stays the per-module kernel. A `ShaperDevice` runs ≤ 8 kernels in series (module order = rack order) plus band splits.
  - The `change_ms` ramp already makes pattern switches click-free. A pattern switch is a `setShape` per module.
- **Corner kinds** become a per-point smoothing time (hard 0, soft ≈ 1.5 ms, smooth ≈ 8 ms), applied as a short raised-cosine blend around the point. It is cheap and keeps `evalCurve` closed-form.
- **Scopes:**
  - the audio thread writes decimated min/max (128 bins per cycle) for input and output into a lock-free ring per module;
  - the UI folds the last N cycles;
  - this is the same pattern as the FX meter slots, wider. It is data, not animation (D36).
- **Transient trigger latency:** budget ≤ 6 ms lookahead (reported for PDC) for a sample-exact restart. With "offset" ≥ 0 it runs with zero added latency and up to one detector hop late.
- **File format and CRDT:**
  - points, modules and patterns as maps by id (R7 §7.5) instead of fixed arrays;
  - a format bump, so v1 `Shape` loads as a one-module device with one pattern;
  - collab rows per point (D38).
- **Tests:**
  - extend the R7 golden (bit-exact volume/pan/time) to corner kinds, segment types and pattern switching (click energy < −90 dBFS at a switch);
  - transient trigger timing within ±1 ms on a click track.

---

## Open questions for Jorik

1. **Q1 — Two paths, one device?** Should the graphical note editor be part of Tune (Alternative A), or a separate Pitch area editor (Alternative B), or both (A's view as an expanded device, B for multitrack)?
2. **Q2 — Live mode.** Is ≤ 5 ms in-ear live vocal correction a goal for the focus track (T6), knowing it trades onset accuracy? Or is 14–33 ms with a voice-range selector enough for now?
3. **Q3 — ML in the built-ins.** Should the bundled Tune include any neural model (for example the PESTO detector, LGPL weights), or stay classical DSP with ML only through SDK plug-ins? If ML is in, which runtime: hand-written Zig inference for tiny models, ONNX Runtime, or WebGPU compute?
4. **Q4 — Board picks.** Which tune board (Lens / Workbench / hybrid) and which shaper board (Lane Stack / Focus Canvas / hybrid)?
5. **Q5 — Colour and theme systems.** Do the D58 base skin and the three demo themes (Base, Phosphor, Alien desk) match your intent? Are the restylable / fixed lists ("UI base" section) the right split? Should the 12-hue pitch-class ring and the per-module shaper colours be adopted? They need to fit R14's shared identity: one ring shared by Tune, piano roll and scale tools?
6. **Q6 — Formant vs throat.** Is a "throat length" (tract scaling) control wanted as its own creative axis, beyond formant shift? It is a different DSP: an envelope warp vs a tract model.
7. **Q7 — Test data.** May we download Vocadito and VocalSet (CC BY 4.0, a few hundred MB) for local evaluation, and commit a small attributed subset as golden fixtures?
8. **Q8 — Natural-mode target.** What is "rich, production-quality correction" for you: Melodyne-style transparent editing, hard-tune character, or both equally? It decides whether T3 (target engine) or T5 (graphical path) goes first.
9. **Q9 — Shaper v2 scope.** Should the first cut include all new targets (drive, width, crush, noise, any-param), or only multi-module + patterns + triggers?
10. **Q10 — Shape size.** May `Shape` grow to 128 points as a map in the CRDT, which means a project-file bump?

## Assumptions (proposed, for DECISIONS.md)

- **A27** Bundled models and test fixtures must have AGPL-compatible licences for code *and* weights or data. Every model-based extension declares both in its manifest. NC datasets are used only for local evaluation, never committed.
- **A28** The pitch-correction engine is split into four interfaces (Detector, TargetEngine, Shifter, Segmenter). The built-ins implement them in Zig, and the D41 SDK exposes them as `com.3daw.pitch-detector` / `-target` / `-shifter` / `note-segmenter`.
- **A29** The graphical path stores edits as a `PitchEdit` note layer on the clip (a map by id, Commands, CRDT) and plays a rendered cache. The audio is never destructively replaced.
- **A30** TD-PSOLA stays the default realtime shifter (R16 E3: best formant fidelity per CPU). A source-filter vocoder is the planned second built-in, for the offline path only.
- **A31** Shaper v2 keeps `dsp/shaper.zig` as the per-module kernel. Device and clip lanes stay one object model; a v1 `Shape` loads as a one-module, one-pattern device.

## Engineering notes for the experiment

- The harness is a Zig *test* (`zig build run`), because that gives `std.testing.io` for timing and files under 0.16. It imports `src/dsp` and `src/io/wav.zig` directly through a standalone `build.zig`. It does not touch the repo build.
- pYIN offline Viterbi reads the realtime detector's per-frame candidates (`Detector.cands`) and re-decodes them with the same HMM parameters. This is exactly what the graphical path would do on a clip.
- PV shifter: Hann 2048, analysis hop 256, identity phase locking, band-limited resample through `stretch.interp`. Envelope correction multiplies each stretched frame by E(k·r)/E(k).
- The harmonic analysis uses a 1 s Hann window. f0 is refined ±25 c by harmonic energy. The residual = total power − Σ harmonic powers.
- Known limits:
  - one synthetic voice model;
  - TTS voices are not singers;
  - constant shifts only in E3;
  - the true-envelope implementation is naïve and invalid on the female case.
