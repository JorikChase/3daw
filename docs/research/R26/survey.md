# R26 survey: time-stretch / TSM methods for 3DAW (clean-room, web-only)

Date: 2026-12-10. This draws only on public web pages, docs, abstracts and READMEs. No source code was read.
Anything marked **(unverified)** comes from memory and was not confirmed on a page during this survey.

Baseline for comparison: 3DAW's current engine is a PGHI phase vocoder (Průša & Holighaus) with identity phase locking in the frequency direction, Bonada-style onset anchoring, a 4096-pt FFT, overlap 4 or 8, plus Beats and Re-Pitch modes.

AGPL-3.0 compatibility rules used in the tables:
- **MIT, ISC, BSD**: code can be incorporated.
- **MPL-2.0**: compatible. The MPL files stay MPL and the larger work can be AGPL, unless the files carry an "Incompatible With Secondary Licenses" notice.
- **LGPL-2.1+, GPL-2.0-or-later, GPL-3.0**: compatible with an AGPL-3.0 combined work through GPLv3 §13 and AGPLv3 §13.
- **GPL-2.0-only**: not compatible.
- **Proprietary**: no.

Published algorithms can always be re-implemented clean-room. Copyright does not cover ideas, but patents may: Fraunhofer holds US patents on transient handling in TSM (e.g. [US9230558](https://image-ppubs.uspto.gov/dirsearch-public/print/downloadPdf/9230558), [US9240196](https://image-ppubs.uspto.gov/dirsearch-public/print/downloadPdf/9240196)). Neither the licence statements nor the patent status has had legal review.

---

## (a) Summary table

| Method | Quality (tonal / transients / mixes) | Algorithmic latency | CPU | Licence | AGPL-compatible code? | Non-12-TET handling |
|---|---|---|---|---|---|---|
| **Rubber Band R3 "Finer"** | High on all three. Vendor names complex mixes, vocals, soft onsets, smooth pitch changes and bass as its strengths. | Start delay 2048 samples (Default) or 1280 (Short) at 44.1/48k | "Much more" than R2; no published figures | GPL-2.0-or-later, or commercial | **Yes** (via GPLv3) | Tuning-agnostic. Ratio is continuous; no grid. |
| **Rubber Band R2 "Faster"** | Good on percussion; phasier on mixes | 512 / 1024 / 2048 samples | Low to medium | same | Yes | Tuning-agnostic |
| **Signalsmith Stretch** | Strong on tonal and pitch shifting. Best for stretch ratios of about 0.75–1.5x; transients smear ("juddery smudge") at large stretches. | `inputLatency()` + `outputLatency()`, set by `blockSamples` and `intervalSamples`; no fixed figure published | Medium; "cheaper" preset available | **MIT** | **Yes** | Tuning-agnostic. Custom input-to-output frequency map; peak-locked map is 1:1 around strong partials. |
| **Bungee (open)** | Good ("adaptive phase vocoder"); Pro claims better transients | Granular API is the lowest-latency mode; no figure published | Not published | **MPL-2.0** | **Yes** | Ratio-based; nothing about grids |
| **élastique Pro (zplane)** | Industry reference. Best objective score on solo instruments and voice in Roberts & Paliwal. | Not public | Low to medium (unverified) | Proprietary | No | Unknown (closed) |
| **Classic PV + identity / scaled phase locking (Laroche & Dolson)** | Good tonal, phasey, smeared transients. Best objective score on *music* in Roberts & Paliwal. | About one window (e.g. 4096 samples) | Low (1 FFT + 1 IFFT per hop) | Paper; many MIT implementations | Ideas yes | Tuning-agnostic, but closely spaced partials need a window long enough to resolve them |
| **PGHI / "PV done right" (Průša & Holighaus)** | No peak picking. Close to élastique, Melodyne and IRCAM in listening tests. Transients are stretched unless detected. | RTPGHI needs 1 future frame (+ window) | Low to medium (heap per frame) | Paper; LTFAT is GPL-3 (unverified) | Ideas yes | Tuning-agnostic |
| **NSGT / multi-resolution PV (Ottosen & Dörfler; SELEBI 2026)** | Less phasiness and transient smearing than classic PV, at about 3x redundancy | Longest window + adaptivity look-ahead | Medium to high | Papers (no code found) | Ideas yes | Tuning-agnostic. Constant-Q options give better low-frequency resolution for closely spaced bass partials. |
| **Transient-preserving PV (Röbel 2003, Duxbury 2002, Bonada 2000)** | Sharp attacks with no limit on the stretch factor (Röbel) | Detector look-ahead (a few frames) | Low extra cost | Papers | Ideas yes | Tuning-agnostic |
| **WSOLA / SoundTouch** | Good on speech and monophonic sources; poor on chords and mixes | About 100 ms (SoundTouch docs) | Very low | LGPL-2.1(+), or commercial | Yes | Tuning-agnostic (time domain), but polyphonic material collapses |
| **TD-PSOLA** | Excellent on monophonic pitched sources; mangles chords | Pitch-period look-ahead | Very low | Paper; PyTSMod is GPL-3.0 | Yes (GPL-3) / ideas | Needs an f0 tracker, which assumes one fundamental. Tuning-agnostic, but monophonic only. |
| **HPSS hybrid (Driedger, Müller & Ewert 2014)** | PV with long frames on the harmonic part, OLA with short frames on the percussive part. Good on mixes. | Median-filter look-ahead (several frames) | about 4–6x pvoc-lock (audiojs figure) | Paper; TSM Toolbox MIT (or GPL per the 2014 paper) | Yes (MIT version) | Tuning-agnostic |
| **Sinusoidal modelling (SMS / sms-tools, Loris, SBSMS, ATS)** | Very clean on tonal content with no phasiness; residual and noise need separate handling; transients are weak unless modelled | Window + track look-ahead | Medium to high (oscillator bank) | sms-tools **AGPL-3.0**; Loris GPL (version unverified); SBSMS licence unverified | sms-tools: **yes, same licence** | **Best fit.** Partials are tracked at arbitrary frequencies. Harmonic-model variants assume f0 multiples; use the plain sine model for xenharmonic material. |
| **Paulstretch / PaulXStretch** | Extreme stretch only (random phase); smears rhythm | Large window | Low to medium | GPL | Yes | Tuning-agnostic, but the phase is randomised |
| **Neural TSM (TCN 2023, Fierro et al. 2022/23, STSM-FiLM 2025)** | Promising on speech and environmental sounds; not proven on polyphonic music | Model-dependent | High (GPU or large CPU) | Research code / various | Varies | Learned from training data; may bias toward the pitch distributions it was trained on |
| **pvx (TheColby/pvx)** | Alpha; PV with identity locking, hybrid/WSOLA transient modes, "multires-fusion" | Offline / chunked | Python, so slow | **MIT** | Yes | **Explicitly microtonal**: cents and ratio controls, `pvx retune --scale-cents`, `pvx warp` / `conform` maps |
| **@audio/stretch (audiojs)** | 10 algorithms in one package, incl. SMS, HPSS, Röbel transient PV, PGHI | Streaming | JS | **MIT** | Yes | SMS mode is tuning-agnostic; no microtonal claims |

---

## (b) Per-method notes

### 1. Rubber Band Library R3 ("Finer")

**How it works.** R3 is "an entirely new processing engine," selected with `OptionEngineFiner`. R2 stays the default in the library and the `rubberband` CLI, while `rubberband-r3` defaults to R3 ([LAD announcement](https://lists.linuxaudio.org/hyperkitty/list/linux-audio-dev@lists.linuxaudio.org/message/3WWQY4T5IW3N6AVLQCANPA3VISYY6TLF); [README](https://raw.githubusercontent.com/breakfastquay/rubberband/default/README.md)).

Breakfast Quay has not published an R3 internals write-up; the [technical notes](https://breakfastquay.com/rubberband/technical.html) describe R2 only. R2 is a phase vocoder with phase resets on transients, adaptive stretch ratios and "lamination" for vertical phase coherence.

A third-party document describes R3 as using "multi-resolution analysis bands (long/mid/short FFT ranges)" ([timestretch crate RESEARCH.md](https://docs.rs/crate/timestretch/latest/source/RESEARCH.md)). That document labels this as inference, so treat it as **(unverified)**.

Recollection, also **(unverified)**: R3 runs several FFT sizes in parallel, uses a "guide" stage that picks per-band resolution and phase-reset regions per frame, and does peak-locked phase propagation.

The integration guide says the ratio is a *long-term average*: the local rate varies around detected percussive transients, as in Bonada/Duxbury onset anchoring ([integration](https://breakfastquay.com/rubberband/integration.html)).

**Quality.** Better than R2 for "most material," especially complex mixes, vocals, soft onsets, smooth pitch changes and bass-heavy music ([README](https://raw.githubusercontent.com/breakfastquay/rubberband/default/README.md)). Bungee's comparison page includes R3 4.0.0 in tonal-error (cents), noise and onset-displacement tests ([Bungee compare](https://bungee.parabolaresearch.com/compare-audio-stretch-tempo-pitch-change)).

**Latency.** Start delay at 44.1/48k ([integration](https://breakfastquay.com/rubberband/integration.html)):
- R3: Short 1280, Default 2048 samples.
- R2: 512 / 1024 / 2048 samples.

In real-time mode the caller pads input by `getPreferredStartPad` and drops `getStartDelay` samples. Offline mode with a `study` pass gives the best quality.

**CPU.** "Much more CPU" than R2; no figures published ([README](https://raw.githubusercontent.com/breakfastquay/rubberband/default/README.md)).

**Licence.** GPL "version 2 … or (at your option) any later version," with a commercial licence also offered ([README](https://raw.githubusercontent.com/breakfastquay/rubberband/default/README.md)). This is AGPL-3.0-compatible: take it as GPLv3 and combine under §13. Ardour already ships it ([Ardour discourse](https://discourse.ardour.org/t/comparing-rubberband-in-ardour-to-elastiquepro-in-tracktion-waveform/109743)). Clean-room re-implementation of R3 is hard because R3 has no public design document.

**Non-12-TET.** Ratios are arbitrary floats. `OptionPitchHighConsistency` and `OptionPitchHighQuality` are pitch-mode options with no grid. There is no evidence of 12-TET snapping.

### 2. Signalsmith Stretch (Geraint Luff)

**How it works.** From the [design write-up](https://signalsmith-audio.co.uk/writing/2023/stretch-design/), building on ADC22 "Four Ways To Write A Pitch-Shifter" ([code page](https://signalsmith-audio.co.uk/code/stretch/), [example code](https://github.com/Signalsmith-Audio/pitch-time-example-code)):
- Output magnitudes come from an STFT analysis of the input, sampled through a *frequency map*.
- Output phases are *predicted* from already-decided neighbours: the previous output block (time) and lower or higher bins (frequency).
- Each prediction is a complex value: the measured input phase difference multiplied by the already-decided output. Summing them gives a magnitude-weighted average, so strong partials dominate.
- Assembly runs in two passes: an upward sweep using time predictions only, then a downward sweep using both directions, so bins below a strong tone lock to it.
- Vertical phase differences are scaled by measuring over a larger input distance. Horizontal scaling is skipped; an extra "previous" input spectrum one interval earlier is used instead.
- A peak heuristic builds a *non-linear* frequency map that is locally 1:1 around strong harmonics.
- Stereo: the loudest channel is processed first, and the input inter-channel phase difference is copied to the others.
- "Tonality limit": below a corner frequency the map scales by the pitch factor; above it the map is 1:1. This preserves timbre and HF transient character.
- A fully custom input-to-output frequency map is supported ([code page](https://signalsmith-audio.co.uk/code/stretch/)).

**Quality.** Strong for pitch shifting over several octaves. Time-stretch "sounds best" between about 0.75x and 1.5x ([GitHub](https://github.com/Signalsmith-Audio/signalsmith-stretch)). The author says the transient handling is "still wrong": large stretches produce time-aliased copies, mitigated by capping vertical scaling at 2x and adding randomisation. A non-linear time map around transients is planned but not built ([write-up](https://signalsmith-audio.co.uk/writing/2023/stretch-design/)). Qt Multimedia ([Qt attribution](https://doc.qt.io/qt-6.9/qtmultimedia-attribution-signalsmith-stretch.html)) and Audiomentations use it.

**Latency.** `inputLatency()` + `outputLatency()`, set by `configure(blockSamples, intervalSamples)`. Split computation adds one interval. Pre-roll is `outputLatency + inputLatency*stretch` ([code page](https://signalsmith-audio.co.uk/code/stretch/)).

**CPU.** `presetDefault` and `presetCheaper` presets; about 10x slower without optimisation; Accelerate, IPP and PFFFT backends available ([GitHub](https://github.com/Signalsmith-Audio/signalsmith-stretch)).

**Licence.** MIT. Code can go straight into 3DAW, or be ported to Zig with attribution.

**Non-12-TET.** Tuning-agnostic. The frequency map is continuous, and peak locking follows *detected* peaks, not a grid. Closely spaced partials are not addressed in the write-up.

### 3. Phase-vocoder variants

- **Laroche & Dolson 1999, "Improved phase vocoder time-scale modification of audio"** (IEEE TSAP 7(3)) ([PDF](https://www.ee.columbia.edu/~dpwe/papers/LaroD99-pvoc.pdf)). Peak picking, then *identity* phase locking: non-peak bins keep their analysis phase offset relative to the peak in their region of influence. *Scaled* locking also scales the propagated peak phase and handles peak switching between frames. This is the basis of "phasiness" reduction; see also [LaroD97 phasiness](https://www.ee.columbia.edu/~dpwe/papers/LaroD97-phasiness.pdf). Cost is roughly classic PV plus peak picking.
- **PGHI / "Phase Vocoder Done Right"** (Průša & Holighaus; EUSIPCO 2017 (unverified venue)) ([ar5iv](https://ar5iv.arxiv.org/html/2202.07382)).
  - Integrates the time *and* frequency phase gradients using a magnitude-ordered max-heap (RTPGHI), so no peak picking is needed. Each bin's phase is computed once.
  - Needs one future frame.
  - Listening tests at α = 1.5 and 2: classic PV scored about −2 CCR, while élastique Pro, IRCAM TS and Melodyne scored close to PVDR. IRCAM was slightly better on complex mixes, attributed to its transient preservation.
  - Transients are not sharpened unless detected; the authors suggest Röbel-style detection using the frequency-direction derivative.
  - This is what 3DAW already uses.
- **Transient preservation.**
  - Röbel, "A new approach to transient processing in the phase vocoder," DAFx-03 ([DAFx](https://dafx.de/paper-archive/details/svqqbE0vLRFuz4BsmGhoDg), [HAL](https://hal.archives-ouvertes.fr/hal-01161124)). Per-*bin* transient detection and phase reinitialisation with no restriction on the stretch factor, so stationary partials next to an attack are left alone.
  - Duxbury, Davies & Sandler, AES 112 (2002), paper 5530 ([AES](https://aes2.org/publications/elibrary-page/?id=11324)). Separates transient and steady-state regions, stretches only the steady-state ones, and locks phase at transients. Low CPU.
  - Bonada, "Automatic technique in frequency domain for near-lossless time-scale modification of audio," ICMC 2000 ([cited on HAL](https://hal.archives-ouvertes.fr/hal-00467531v1/html_references); thesis at [MTG](https://mtg.upf.edu/node/2240)). Keeps transient frames at natural speed (as in 3DAW today).
  - PVSOLA (Moinet & Dutoit, DAFx 2011) resets PV frames to the input waveform where it fits (via [audiojs](https://github.com/audiojs/stretch)).
- **Multi-resolution / constant-Q PVs.**
  - Ottosen & Dörfler, "A Phase Vocoder based on Nonstationary Gabor Frames," IEEE/ACM TASLP 2017 ([arXiv 1612.05156](https://arxiv.org/abs/1612.05156)). Adaptive time-frequency resolution: short windows at attacks, long windows on sinusoids. Adaptive phase locking at peaks, with the stretch held at 1 during attacks. About 3x redundancy; less phasiness and transient smearing than classic PV.
  - **SELEBI** (Akaishi, Holighaus & Yatabe, arXiv Feb 2026) ([arXiv 2602.16421](https://arxiv.org/abs/2602.16421)). NSGT-based PV that shortens windows only around high-energy percussive moments, so the magnitude matches the newly generated phase. Perfect reconstruction, with no HPSS and no heuristics. No code linked. A natural next step from 3DAW's PGHI engine.
  - Constant-Q PV: Ingle & Sethares 2012 ([PDF](https://sethares.engr.wisc.edu/paperspdf/Ingle2012.pdf)); CQ-NSGT pitch shifting ([Interspeech 2015](https://www.isca-archive.org/interspeech_2015/huang15f_interspeech.pdf)).
  - SBSMS: octave subbands (typically 6), each decimated by 2, so HF gets time resolution and LF gets frequency resolution, with sinusoidal track resynthesis ([SBSMS](https://sbsms.sourceforge.net)).
  - **Relevance to microtonal material:** a 4096-pt FFT at 48 kHz has 11.7 Hz bin spacing. A 19-TET step near 100 Hz is about 3.7 Hz (63 cents). Resolving close microtonal intervals in the bass needs longer low-frequency windows (multi-resolution or constant-Q). This is the strongest argument for adding multi-resolution analysis to 3DAW.
- **Bernsee-style PV** (smbPitchShift, DSPDimension). A classic textbook PV with true-frequency estimation per bin and no phase locking. Licence is the "WOL" licence **(unverified)**. Phasier than locked variants and now superseded.

### 4. OLA / WSOLA / PSOLA

- **WSOLA:** cross-correlation alignment of time-domain segments. Good on speech and monophonic material; polyphony degrades ([Driedger & Müller review, Appl. Sci. 6(2):57, 2016](https://mdpi.com/2076-3417/6/2/57)).
- **SoundTouch:** "WSOLA-like," LGPL-2.1 (Debian lists LGPL-2.1+), commercial licence available, about 100 ms processing latency ([SoundTouch mirror](https://www.github.com/RPCS3/soundtouch); [Debian copyright](https://metadata.ftp-master.debian.org/changelogs/main/s/soundtouch/stable_copyright)). Audacity used SoundTouch (WSOLA) for fast changes and SBSMS for high quality before 3.4 ([Audacity discussion #1524](https://github.com/audacity/audacity/discussions/1524)).
- **TD-PSOLA:** pitch-synchronous grains that need f0 marks. PyTSMod implements OLA, WSOLA, TD-PSOLA and PV and is **GPL-3.0** ([PyTSMod](https://github.com/KAIST-MACLab/PyTSMod)). audiotsm (OLA/WSOLA/PV, real-time) is **MIT** ([PyPI](https://pypi.org/project/audiotsm/)).
- **Non-12-TET:** time-domain methods do not touch frequency content, so tuning is preserved on monophonic material. PSOLA's f0 tracker assumes a single periodic source.

### 5. Harmonic-percussive hybrids

- **Driedger, Müller & Ewert**, "Improving Time-Scale Modification of Music Signals using Harmonic-Percussive Separation," IEEE SPL 21(1):105–109, 2014 ([author PDF](https://sebewert.github.io/publications_pdf/2014_DriedgerEM_TimeScaleModification_IEEE-SPL_AuthorVersion.pdf); [Fraunhofer](https://publica.fraunhofer.de/handle/publica/236969)). Median-filter HPSS, then PV with large frames on the harmonic part and OLA with short frames on the percussive part, then sum.
- **TSM Toolbox** (MATLAB, Driedger & Müller, DAFx-14) ([AudioLabs](https://audiolabs-erlangen.de/resources/MIR/TSMtoolbox); [DAFx-14 PDF](https://dafx14.fau.de/papers/dafx14_jonathan_driedger_tsm_toolbox_matlab_imple.pdf)). The licence statements conflict: the DAFx-14 paper says GNU GPL, while the current AudioLabs page (v2.03, 2021) says **MIT**. Check the zip before reuse.
- **librosa:** `effects.time_stretch` is a plain PV with no phase locking; licence ISC **(unverified; docs page 404'd)**.
- **pyrubberband:** **ISC**; shells out to the Rubber Band CLI through files on disk ([GitHub](https://github.com/bmcfee/pyrubberband)).
- **CPU:** the audiojs README puts its HPSS hybrid at about 4–6x the CPU of a phase-locked PV ([audiojs/stretch](https://github.com/audiojs/stretch)).
- **Non-12-TET:** HPSS median filtering is tuning-agnostic. Horizontal stability is what defines "harmonic," not a pitch grid.

### 6. Neural / ML, other engines, and DAW choices

- **Neural TSM.**
  - Chu, Cheng & Chen, "Audio Time-Scale Modification with Temporal Compressing Networks," ACM MM 2023 ([arXiv 2210.17152](https://arxiv.org/abs/2210.17152)). Autoencoder whose latent is stretched, trained with adversarial loss.
  - Fierro, Wright, Välimäki & Hämäläinen, "Extreme Audio Time Stretching Using Neural Synthesis" ([arXiv 2211.16992](https://arxiv.org/abs/2211.16992)). Sines + transients + noise, with only the noise resynthesised by WaveNet; aimed at environmental sounds.
  - STSM-FiLM (Oct 2025, speech; trained on WSOLA targets) ([arXiv 2510.02672](https://arxiv.org/abs/2510.02672)).
  - Shallow-diffusion restoration of singing voice degraded by pitch shifting ([arXiv 2601.10345](https://arxiv.org/pdf/2601.10345)).
  - No diffusion-based polyphonic music TSM and no microtonal-aware neural TSM turned up. Neural methods are learned, so tuning behaviour depends on the training data: a risk for xenharmonic material, untested.
- **Keyframe extrema OLA** (Nielsen, DAFx26): content-adaptive OLA about 10x cheaper than PV/WSOLA, aimed at embedded and creative use ([DAFx26 paper 21](https://www.dafx.de/paper-archive/2026/papers/DAFx26_paper_21.pdf)).
- **Paulstretch / PaulXStretch:** random-phase PV for 8x–1000x stretches; GPL ([PaulXStretch](https://github.com/essej/paulxstretch/blob/main/README.md); [KVR](https://www.kvraudio.com/product/paulxstretch-by-sonosaurus)). Unsuitable for compression or rhythm ([audiojs](https://github.com/audiojs/stretch)).
- **Bungee** (Parabola Research):
  - Open version is **MPL-2.0** ([GitHub kupix/bungee](https://github.com/kupix/bungee)): an "adaptive phase vocoder," about 100 grains/s, with position, speed and pitch set per grain. The granular API is the lowest-latency option. Reverse and zero-speed playback are supported.
  - Bungee Pro is proprietary and "AI-enhanced" ([site](https://bungee.parabolaresearch.com/)).
  - An Ableton fork appeared in search results ([github.com/Ableton/bungee](https://github.com/Ableton/bungee)); the fetch failed, so its contents are unverified.
  - The comparison page measures tonal error in cents, noise, chirp response and aubio onset displacement across Audacity 3.4, Bungee, élastique 3.4.5 Pro, PaulStretch, Rubber Band R3, Serato, Signalsmith, Sonic, SoundTouch and Superpowered ([compare](https://bungee.parabolaresearch.com/compare-audio-stretch-tempo-pitch-change)). That methodology is reusable for 3DAW's own tests.
- **élastique (zplane):** proprietary; licensed into Studio One, Cubase and others ([zplane news](https://licensing.zplane.de/company/news)). Roberts & Paliwal found it best on solo instruments and voice ([arXiv 2006.06153](https://arxiv.org/abs/2006.06153)).
- **Ableton Live:**
  - Complex suits mixed material; it has *Formants* and *Envelope* (default 128) controls and is CPU-heavy.
  - Complex Pro is "a variation of the Complex algorithm" and may give higher quality.
  - Beats has *Preserve* (transients or grid), *Transient Loop Mode* and *Transient Envelope* settings.
  - Source: [Live manual](https://www.ableton.com/en/manual/audio-clips-tempo-and-warping/).
  - That Complex/Complex Pro are based on élastique technology is **(unverified)**. zplane says élastique is in "Ableton Live," but no page ties it to Complex Pro.
- **Audacity 3.4+:** clip stretching uses `lib-time-and-pitch`, a StaffPad-originated algorithm described as a phase vocoder ([changelog](https://support.audacityteam.org/additional-resources/changelog/older-versions/audacity-3.4); [discussion](https://github.com/audacity/audacity/discussions/1524)).
- **Ardour:** Rubber Band ([discourse](https://discourse.ardour.org/t/comparing-rubberband-in-ardour-to-elastiquepro-in-tracktion-waveform/109743)).
- **Stargate DAW:** modes not confirmed. Recalled as Rubber Band + SBSMS + Paulstretch **(unverified)**.

### 7. Sinusoidal-modelling tools (tuning-agnostic by construction)

- **sms-tools** (MTG, Serra): **AGPL-3.0**, Python with optional Cython ([GitHub](https://github.com/MTG/sms-tools)).
  - Models: sine, harmonic, stochastic, SPR, SPS, HPR, HPS.
  - Transformation scripts include sine and HPS time scaling **(unverified; not listed on the README page)**.
  - The licence matches 3DAW, so code can be incorporated directly.
  - The `harmonicModel` constrains peaks to multiples of a detected f0 (inherent in the model; README not explicit). For xenharmonic or inharmonic material, use `sineModel` / SPR.
- **Loris** (Fitz & Haken): reassigned bandwidth-enhanced partials with time- and frequency-scale modification and morphing; GPL, last updated 2012 ([CERL](https://www.cerlsoundgroup.org/Loris)).
  - GPL version: "2 or later" **(unverified)**.
  - Channelisation/distillation uses a reference-frequency envelope (a harmonic labelling assumption) for morphing **(unverified)**. Plain analysis and resynthesis are tuning-agnostic.
- **SBSMS:** subband sinusoidal tracking with a phase-preserving oscillator bank ([site](https://sbsms.sourceforge.net)); licence not stated on the page **(GPL-2, unverified)**.
- **Other tools:**
  - Metamorph / libsms / ATS are mentioned in Glover's thesis ([Maynooth](https://mural.maynoothuniversity.ie/id/eprint/4523/1/thesis.pdf)).
  - MATLAB SM ([marcelo-caetano/sinusoidal-model](https://github.com/marcelo-caetano/sinusoidal-model)).
  - Raspaud, Marchand & Girin, DAFx-05 order-2 polynomial partials for time stretching ([PDF](http://www.sylvain-marchand.info/Publications/dafx05-1.pdf)).
  - SPEAR is closed freeware **(unverified)**.
- **Microtonal tradeoff:** sinusoidal models track partials at their measured frequencies, so 19-TET intervals, stretched tunings and inharmonic spectra are preserved exactly when resynthesised at a new time scale. Weaknesses:
  - Attacks need a transient model.
  - Noise needs a stochastic residual.
  - Dense mixes produce many tracks, so CPU is high and tracking errors occur.

---

## (c) Candidates for "the open-source harmonic/microtonal-friendly warping project"

Most likely first:
1. **pvx** (TheColby/pvx, Colby Leider, MIT, 2026, alpha) ([GitHub](https://github.com/TheColby/pvx)).
   - Has a FAQ entry "Does pvx support microtonal workflows?" answered yes.
   - Pitch can be set in cents or ratios; `pvx retune` takes `--scale-cents`, a custom A4 and a root.
   - Timeline maps via `pvx warp` and `pvx conform` (CSV/JSON).
   - Engine: identity phase locking, hybrid/WSOLA transient modes, `--multires-fusion`.
   - Benchmarks against Rubber Band and librosa use LSD, SI-SDR and F0 RMSE in cents.
   - "Warp" + microtonal + harmonic metrics + open source is the closest literal match.
2. **@audio/stretch** (audiojs, MIT, 2026) ([GitHub](https://github.com/audiojs/stretch)). One package with 10 algorithms: WSOLA, PSOLA, pvoc, pvoc-lock, pvsola, PGHI, Röbel transient PV, HPSS hybrid, Paulstretch and **SMS**. SMS is pitched for "harmonic and tonal material," and the companion `@audio/quality` metrics include "chord retention." No microtonal claim.
3. **Signalsmith Stretch** (MIT). Arbitrary frequency map plus peak-locked, harmonic-preserving maps make it tuning-agnostic. Often described as "harmonic-friendly" in pitch-shifting contexts.
4. **Bungee** (MPL-2.0), which Ableton has apparently forked ([github.com/Ableton/bungee](https://github.com/Ableton/bungee), unverified contents).
5. **sms-tools** (AGPL-3.0) or **Loris** (GPL): partial-tracking stretchers that are inherently microtonal-safe.
6. **Adjacent, not stretchers:**
   - Sethares' Spectral Tools map partials to n-TET scale steps ([PDF](https://sethares.engr.wisc.edu/software/SpectralTools.pdf)); Lyon, "Spectral Tuning" ([PDF](https://disis.music.vt.edu/eric/LyonPapers/Spectral_Tuning.pdf)).
   - SInES Spectral Warper, harmonic to inharmonic ([site](https://sinestools.univie.ac.at/spectral_warper.htm)).
   - Overtonium, an AGPLv3 additive synth with partial tuning ([Dubspot](https://blog.dubspot.com/overtonium-2026)).
   - MTS-ESP, the tuning-sharing standard.

No project was found that advertises 19-TET, EDO or Scala support *for time-stretching*. Ask the user for a URL or name to confirm.

---

## (d) Objective TSM quality measures

- **Roberts & Paliwal**, "An Objective Measure of Quality for Time-Scale Modification of Audio," JASA 149, 1843 (2021) ([arXiv 2006.06153](https://arxiv.org/abs/2006.06153); [PDF](https://maxwell.ict.griffith.edu.au/spl/publications/papers/jasa21_roberts.pdf)). Called OMOQ.
  - Features: PEAQ basic and advanced features plus 9 TSM-specific features, fed to a fully connected network that predicts MOS.
  - Accuracy: RMSE 0.487, Pearson 0.865.
  - Best alignment: interpolate the reference magnitude spectrum to the test length.
  - Code: [zygurt/TSM](https://github.com/zygurt/TSM) (MATLAB + PyTorch; licence not shown).
- **Roberts & Paliwal**, subjective-labelled TSM dataset (TSMDB), IEEE Dataport [doi:10.21227/ny9p-rv41](https://github.com/zygurt/TSM).
- **Roberts et al.**, "Deep Learning-Based Single-Ended Objective Quality Measures for Time-Scale Modified Audio" (no reference needed) ([arXiv 2009.02940](https://arxiv.org/pdf/2009.02940)).
- **PEAQ / ODG:** ITU-R BS.1387 **(citation from memory)**. Designed for codecs, so it needs time alignment for TSM, hence the extended features above.
- **Spectral convergence / consistency:** Průša & Holighaus and the PGHI papers report it for phase reconstruction. It is commonly defined as ‖|STFT(re-analysed y)| − target magnitude‖ / ‖target‖, e.g. Sturmel & Daudet, DAFx 2011 **(unverified citation)**. For TSM, the target is the time-scaled magnitude of the input.
- **Driedger & Müller 2016 review** discusses TSM evaluation and artefacts (phasiness, transient doubling and smearing) ([MDPI](https://mdpi.com/2076-3417/6/2/57)).
- **Practical metric sets:**
  - Bungee's comparison: tonal frequency error in **cents**, tone amplitude, noise floor, chirp response, aubio onset displacement ([compare](https://bungee.parabolaresearch.com/compare-audio-stretch-tempo-pitch-change)). The cents error on synthetic tones is directly usable for 19-TET checks.
  - pvx benchmarks: LSD, SI-SDR, PESQ, STOI, F0 RMSE (cents), HNR drift ([pvx](https://github.com/TheColby/pvx)).
  - audiojs `@audio/quality`: LSD, spectral similarity, chord balance and retention, modulation depth ([audiojs](https://github.com/audiojs/stretch)).
- **Suggested microtonal test for 3DAW (our proposal, not from a source):**
  - Render a 19-TET chord of stacked partials, including intervals of 1 or 2 steps (63 or 126 cents) in the bass.
  - Stretch it.
  - Measure per-partial frequency error in cents and partial-resolution loss by peak-picking the long-window spectrum.
  - Add a transient metric (onset displacement) and OMOQ when MATLAB/PyTorch is available.

---

## Implications for 3DAW (brief)

- **Smoother stretch with harmonics intact:**
  - Add multi-resolution analysis, such as SELEBI / Ottosen-Dörfler NSGT, an SBSMS-style subband split, or multi-FFT. This sharpens transients *and* resolves closely spaced bass partials, which matters for microtonal material.
  - Add Röbel per-bin transient reinit using PGHI's frequency-direction derivative.
- **Code that can be legally adopted or consulted:**
  - Signalsmith Stretch (MIT)
  - Bungee (MPL-2.0)
  - sms-tools (AGPL-3.0)
  - audiojs (MIT)
  - pvx (MIT)
  - Rubber Band (GPL-2+) is compatible but has no public R3 design; clean-room study is limited to its behaviour.
- **Tuning:** none of the surveyed classical engines snap to 12-TET. Microtonal damage comes from *frequency resolution*, which can merge closely spaced partials, and from *phase-locking regions of influence*, which can capture a weak neighbouring partial. It does not come from grids. A sinusoidal-model "Tones-style" mode is the safest option for xenharmonic tonal material.
