# R21: Pitch-shift / resynthesis with formant control and real-time neural inference on CPU (fact sheet)

Compiled 2026-12-07 for the pitch-correction device (current: pYIN + TD-PSOLA + formant control, ~0.7 % of one M3 core).
Engine reference: 48 kHz, 128-sample buffer = **2.667 ms deadline**. 1 % of one core is about **26.7 µs per buffer**. The current device's 0.7 % is about **19 µs per buffer**.

Conventions:
- RTF = compute time / audio time (lower is better). "x RT" = 1/RTF.
- **unverified** = no primary source confirmed it, or it is my own arithmetic or extrapolation.
- Licence columns: **code** and **weights** are listed separately. AGPL-OK = MIT/BSD/Apache-2.0/LGPL/GPL-2.0-or-later/GPL-3/AGPL/MPL-2.0. **NC** = not shippable.
- Licences marked "LICENSE file" were read from the repo's LICENSE on GitHub (raw.githubusercontent.com) on 2026-12-07.

---

## 0. Summary for decision-making

1. **None of the open neural pitch-controllable vocoders fits a ~1 %-of-a-core, under-10 ms insert at 48 kHz.**
   - SiFi-GAN: RTF 0.74 on one CPU at 24 kHz.
   - HiFi-GAN V1: about 1.4x RT.
   - LLVC: 2.8x RT on an i9 at 16 kHz, with about 20 ms latency.
   - BRAVE: RTF 0.29 on an M1 Pro, with about 10 ms latency.
   - Mel/hop-based vocoders (NSF-HiFiGAN, Vocos, BigVGAN) carry at least one hop (10–12 ms) plus window look-ahead by construction.
2. **The only neural vocoder with a cost near our PSOLA is FARGAN** (Valin et al. 2024, Opus, BSD).
   - 0.6 GFLOPS, 820k params, 0.8 % of an i7-8565U core, 2.5 ms subframes, explicit pitch-period input.
   - Limits: 16 kHz speech only. It would need retraining for 48 kHz singing (cost about 3x, **unverified extrapolation**).
3. **The industry precedent for real-time singing timbre/formant work is a classical pitch shifter plus a small neural filter.**
   - iZotope DAFx23: Lent pitch-synchronous shifter, a 2.19M-param neural filter, under 60 ms latency (45 ms of it is CheapTrick/STFT windowing), 20x RT on a laptop CPU.
   - A 2025 vocoder study (Pseudo-cepstrum, arXiv 2512.16519) found TD-PSOLA had the lowest pitch errors at moderate shifts and tied the best neural vocoders on MOS.
   - **Keep PSOLA as the core. Spend neural budget on optional detection or formant refinement, not on waveform generation.**
4. **Licence traps.**
   - openvpi NSF-HiFiGAN and PC-NSF-HiFiGAN **weights are CC BY-NC-SA 4.0 (NC)**, although the SingingVocoders code is MIT.
   - DDSP-SVC, RVC and so-vits-svc pipelines usually depend on those weights.
   - RAVE code is **CC BY-NC 4.0**.
   - Rubber Band is GPL-2.0-or-later (AGPL-OK).
   - signalsmith-stretch is MIT. Bungee is MPL-2.0.
5. **Runtime.**
   - On Apple Silicon, **BNNSGraph** (Accelerate, closed source but RTSan-clean) beats RTNeural by 5–25x on conv models. It holds p99 below 20 % of a 128-sample deadline under a 36-track contention load with zero xruns.
   - RTNeural-XSIMD has an isolated RTF of 0.21 for a 94k-param TCN, yet reaches **158 % p99 with 355 xruns** under a real Core Audio callback.
   - ONNX Runtime, LibTorch and TFLite all allocate or lock per call (RadSan). Use them only off-thread (anira-style), which adds one or more buffers of latency.
   - The GPU is not viable at 2.67 ms: M2 Metal kernel launch alone has a median of 0.13 ms and p95 of 0.17 ms before any sync or copy.

---

## Part A: Pitch shifting and resynthesis with formant control

### A1. Neural and differentiable vocoders and voice-conversion (VC/SVC) systems

| System | Algorithmic latency / look-ahead | CPU speed | Params | Quality (singing where available) | Licence: code / weights |
|---|---|---|---|---|---|
| **DDSP** (Engel 2020) | Frame-based (hop-conditioned). The realtime DDSP-VST exists, but no published latency figure (**unverified**). | No published CPU RTF found | Baseline about 6M, Tiny about 240k (whole model, per Magenta examples page) | Harmonic plus filtered noise. Pitch is explicit, so pitch control is exact by construction. | Apache-2.0 (LICENSE file) / weights: not checked (**unverified**) |
| **DDSP-SVC** (yxlllc) | Uses an external F0 extractor (RMVPE), a content encoder (HuBERT/ContentVec) and an NSF-HiFiGAN enhancer. No measured latency published. | Project claims lower hardware need than so-vits-svc (self-claim) | n/a | n/a | **MIT** (LICENSE file) / relies on NSF-HiFiGAN weights (**CC BY-NC-SA**) and encoder weights (**unverified**) |
| **NSF** (Wang & Yamagishi 2019) | Non-autoregressive. Sine source plus dilated-conv filter. | Reported "at least 100x faster than WaveNet" (GPU); no CPU number | n/a | Speech | BSD-3 (project-NN-Pytorch-scripts LICENSE file) |
| **NSF-HiFiGAN / PC-NSF-HiFiGAN** (openvpi) | 44.1 kHz, **hop 512 (11.6 ms), window 2048 (46 ms)**, so it is block-based with at least 1 hop of latency | No published CPU RTF. hifisampler-go ONNX claims 2.75x faster than PyTorch CPU (**unverified**). | n/a | Trained on about 93 h of singing. PC variant "shifts pitch while preserving formants (like WORLD)". | Code **MIT** (SingingVocoders); `openvpi/vocoders` repo **AGPL-3.0**; weights **CC BY-NC-SA 4.0 (NC)** |
| **SiFi-GAN** (Yoneyama 2023) | Mel/WORLD-feature frame based | **RTF 0.74** on one AMD EPYC 7542 at 24 kHz (HiFi-GAN V1: 0.84; hn-uSFGAN: 3.97) | 11.3M | Singing (Namine Ritsu, 24 kHz). MOS at F0 x0.5/x1/x2: 3.29 / 3.90 / 3.05 (GT 3.99). WORLD: 2.63 / 2.98 / 2.74. log-F0 RMSE 0.08 / 0.06 / 0.13. | MIT (LICENSE file) / weights not checked |
| **FIRNet** (Ohtani, ICASSP 2024) | Frame based; F0-independent features mapped to time-variant FIR filters | ASRU 2025 follow-up: RTF about 0.085 (resynthesis) on one i7-1255U | n/a | Speech | Code licence not found (**unverified**) |
| **HiFi-GAN** (Kong 2020) | Mel hop (256 at 22 kHz, about 11.6 ms) | V1 1.43x RT, V2 9.74x, V3 13.44x on CPU (threads unstated) | V1 13.92M, V2 0.92M, V3 1.46M | LJSpeech MOS: V1 4.36, V2 4.23, V3 4.05 (GT 4.45). Vanilla HiFi-GAN "could not produce reasonable singing with transformed F0" (SiFi-GAN paper). | MIT / MIT (repo) |
| **iSTFTNet** | Mel hop | 14.44x RT CPU (Vocos paper, EPYC 7542, batched) | 13.3M | Speech | Apache-2.0 (rishikksh20 implementation) |
| **Vocos** | Hop 256 at 24 kHz (10.7 ms). Causality and streaming not addressed. | **169.6x RT CPU** (EPYC 7542, batch of 16 one-second clips, threads unstated) | 13.5M (mel) | Speech/general | MIT / MIT (model card) |
| **BigVGAN / v2** | Mel hop | 0.40x RT on CPU (Vocos paper, v1 14M); v2 not benchmarked on CPU | v2: 112M (122M for 44k/512x) | Universal | MIT / MIT |
| **HiFTNet** | Harmonic-plus-noise source with iSTFT | Claimed 4x faster than BigVGAN with 1/6 of the params (GPU) | n/a | Speech | Code MIT (StyleTTS2 author repo; **verify**) |
| **MB-iSTFT-VITS** | TTS (not streaming VC) | RTF 0.066 on one i7 thread at 2.7 GHz (whole TTS) | n/a | Speech | Apache-2.0 |
| **WORLD** (Morise) | Frame analysis (CheapTrick/D4C windows); a sequential real-time synthesiser exists (APSIPA 2020) | Fast classical | n/a | SiFi-GAN paper: WORLD singing MOS 2.98 at x1 | **Modified BSD**, no patent (FAQ) |
| **LLVC** (Koe AI 2023) | **19.7 ms end-to-end** (16 kHz; look-ahead 16 samples in the generator) | **2.77x RT** on an i9-10850K (threads unstated), i.e. about 36 % of a core (**derived**) | Not stated | Speech MOS 3.78 (GT 3.70) | Original repo now 404; forks report MIT (ishine/LLVC, 9exa/LLVC) / weights **unverified** |
| **StreamVC** (Google 2024) | 60 ms architectural (2-frame look-ahead at 20 ms frames); **70.8 ms** end-to-end on a Pixel 7 | 10.8 ms per 20 ms chunk on 1 Pixel 7 core (TFLite/XNNPACK) | About 20M (poster) | Speech; whitened Yin F0; F0 PCC 0.842 | Paper only; no code or weights |
| **RT-VC** (Berkeley 2025) | 61.4 ms = 32 look-ahead + 15 chunk + 14.4 processing on an **Apple M3** CPU | n/a | n/a | MOS 3.87; uses a DDSP harmonic-plus-noise vocoder | Checkpoints "will not be made open source" |
| **RVC realtime** | Block size about 250 ms default; 2–2.5 s extra context. LLVC paper measured no-F0 RVC streaming at **189.8 ms**, RTF 1.11. | GPU recommended | n/a | n/a | Code **MIT**; pretrained weights **unverified** |
| **so-vits-svc 4.1** | Chunked, GPU | n/a | n/a | n/a | **AGPL-3.0** (LICENSE file) / base weights **unverified** |
| **w-okada voice-changer** | Wraps RVC and others; chunked | GPU | n/a | n/a | MIT (LICENSE file) |
| **Seed-VC** | About 300 ms algorithmic plus about 100 ms device (README); block 0.18 s | RTX 3060 laptop GPU; 150 ms inference per chunk | 25M (realtime "tiny"), diffusion 4–10 steps | n/a | **GPL-3.0** code / weights **unverified** |
| **RAVE** (IRCAM) | Non-causal v1: 4096-sample buffering; measured **245–440 ms**; post-training causal reconfiguration adds about 653 ms vs about 52 ms if trained causal | RTF 0.16 at 2048 block on an M1 Pro | 17.6M | Timbre transfer, not pitch correction | **CC BY-NC 4.0 code (NC)** (LICENSE file) |
| **BRAVE** (2025 RAVE successor) | **about 10 ms** latency, about 3 ms jitter | RTF 1.18 at block 128 (libtorch, i.e. not real time); **0.29 with RTNeural** on an M1 Pro | 4.9M | Timbre transfer | Paper CC BY 4.0; code licence **unverified** |
| **FARGAN** (Valin 2024, Opus) | 10 ms frames, 2.5 ms subframes; delay target under 20 ms (exact look-ahead not stated) | **0.8 % of one i7-8565U core** (small variant 0.5 %); 0.6 GFLOPS | **820k** (small 500k) | 16 kHz speech; MOS tied with HiFi-GAN v1 and CARGAN; uses the pitch period for long-term prediction | Opus code BSD-3 (paper says "open-source"; Opus licence BSD; **verify file**) |
| **iZotope RT-SVC** (DAFx23) | **under 60 ms** (45 ms CheapTrick/STFT, under 15 ms pitch detection/shift) | **20x RT** on a laptop CPU | 2.19M | MOS 3.37–4.20 depending on shifter (Lent vs phase vocoder) | Proprietary |
| **RT-PAD-VC** (DAFx25) | 64-frame chunks, **0.75 s** delay | n/a | n/a | Lists formant-preserving pitch shift as a use | n/a |
| **Pseudo-cepstrum** (arXiv 2512.16519) | Per-frame mel edit, "essentially no" added cost (unmeasured) | n/a | none (no training) | Speech, ±12 st. TD-PSOLA lowest GPE/VDE at moderate shifts; HiFi-GAN and Vocos with the method about equal to TD-PSOLA in MOS; BigVGAN worst | Not stated |
| **Shallow-diffusion pitch-shift restoration** (arXiv 2601.10345) | Offline (no streaming claim) | n/a | "lightweight" | Singing; reduces pitch-shift artefacts (no numbers in abstract) | Not stated |

Sources for A1:
- DDSP: https://arxiv.org/abs/2001.04643 · https://g.co/magenta/ddsp-examples · https://magenta.tensorflow.org/ddsp-vst-blog · https://github.com/magenta/ddsp
- DDSP-SVC: https://github.com/yxlllc/DDSP-SVC
- NSF: https://arxiv.org/abs/1904.12088 · https://github.com/nii-yamagishilab/project-NN-Pytorch-scripts
- openvpi vocoders, releases and licence: https://github.com/openvpi/vocoders/releases · https://github.com/openvpi/SingingVocoders · https://huggingface.co/choihkk/nsf-hifigan/blob/main/NOTICE.txt
- SiFi-GAN: https://arxiv.org/abs/2210.15533 (ar5iv: https://ar5iv.labs.arxiv.org/html/2210.15533) · https://github.com/nnsvs/SiFiGAN
- FIRNet: https://ast-astrec.nict.go.jp/release/preprints/preprint_icassp_2024_ohtani.pdf (site in maintenance on 2026-12-07) · https://ast-astrec.nict.go.jp/release/preprints/preprint_asru_2025_ohtani.pdf
- HiFi-GAN: https://arxiv.org/abs/2010.05646
- Vocos and its CPU speed table: https://arxiv.org/html/2306.00814v3 · https://github.com/gemelo-ai/vocos
- BigVGAN: https://github.com/NVIDIA/BigVGAN · https://arxiv.org/abs/2206.04658
- HiFTNet: https://arxiv.org/abs/2309.09493 · https://github.com/yl4579/HiFTNet
- MB-iSTFT-VITS: https://arxiv.org/abs/2210.15975 · https://github.com/MasayaKawamura/MB-iSTFT-VITS
- iSTFTNet2 (HiFi-GAN V2 RTF 0.053): https://arxiv.org/pdf/2308.07117
- WORLD: https://github.com/mmorise/World · https://www.isc.meiji.ac.jp/~mmorise/world/english/faq.html
- LLVC: https://arxiv.org/html/2311.00873 · https://github.com/ishine/LLVC
- StreamVC: https://arxiv.org/html/2401.03078v1 · https://google-research.github.io/seanet/stream_vc/poster/streamvc_poster.pdf
- RT-VC: https://arxiv.org/html/2506.10289v1
- RVC: https://github.com/RVC-Project/Retrieval-based-Voice-Conversion-WebUI · https://mintlify.wiki/IAHispano/Applio/features/realtime
- so-vits-svc: https://github.com/svc-develop-team/so-vits-svc
- w-okada: https://github.com/w-okada/voice-changer
- Seed-VC: https://raw.githubusercontent.com/Plachtaa/seed-vc/main/README.md
- RAVE: https://github.com/acids-ircam/RAVE · https://arxiv.org/abs/2204.07064 · https://ar5iv.labs.arxiv.org/html/2204.07064
- BRAVE: https://arxiv.org/html/2503.11562v2
- FARGAN: https://arxiv.org/html/2405.21069v2 · https://jmvalin.ca/papers/valin_fargan.pdf
- iZotope RT-SVC: https://www.dafx.de/paper-archive/2023/DAFx23_paper_21.pdf
- RT-PAD-VC: https://dafx25.dii.univpm.it/wp-content/uploads/2025/07/DAFx25_paper_85.pdf
- Pseudo-cepstrum: https://arxiv.org/html/2512.16519v1
- Diffusion restoration: https://arxiv.org/abs/2601.10345
- Other DDSP singing vocoders. SawSing (subtractive sawtooth with LTV-FIR; authors suggest lighter convs "for real-time"): https://arxiv.org/abs/2208.04756. GOLF (glottal wavetable plus LPC; "an order of magnitude faster on CPU than other DDSP vocoders", no RTF number found): https://arxiv.org/html/2306.17252v3

Observations:
- **Mel-conditioned vocoders inherit at least one hop of latency** (256–512 samples, i.e. 5–12 ms) plus the analysis window centre. Pitch-controllable variants (NSF, SiFi-GAN, PC-NSF) also need an F0 tracker upstream. None was evaluated in a causal 128-sample streaming setting.
- **CPU cost:** at 24 kHz, SiFi-GAN-class models use about 74 % of a server core. Scaling to 48 kHz roughly doubles that (**unverified**). That is 100x over the current budget.
- **Singing-specific pitch-shift quality:** only SiFi-GAN reports singing MOS under F0 scaling, and it degrades to about 3.0–3.3 at ±1 octave. PSOLA-class methods at moderate shifts (±6 st) are competitive in the 2025 pseudo-cepstrum study (speech).

### A2. Classical state of the art

| Method | Latency | CPU | Formant / quality notes | Licence |
|---|---|---|---|---|
| **TD-PSOLA** (Moulines & Charpentier 1990) | About 1–2 pitch periods of look-ahead (2-period Hann grains); for a 100 Hz voice about 10–20 ms (**derived**) | Very low (our device: 0.7 % of an M3 core) | Formants preserved inherently when grains are not resampled; degrades with large shifts and irregular voicing; needs good pitch marks | Algorithm (patents expired, **unverified**) |
| **Lent (1989)** pitch-synchronous shifter | Low (used by iZotope as the "real-time pitch shifter" in its under-15 ms detection plus shift budget) | Low | Pitch-synchronous, like PSOLA | Algorithm |
| **GCI / epoch detection** for PSOLA marks | SEDREAMS needs a mean-pitch estimate and a window; ZFR uses long trend removal (high latency; **unverified**) | n/a | Speech review: **SEDREAMS and YAGA best on clean speech**; ZFR and SEDREAMS most robust to noise and reverb; DYPSA outperformed. A singing-specific comparison exists (Babacan 2013). | Algorithms |
| **WSOLA** | Window plus search range (typically 20–40 ms, **unverified**) | Low | Time-stretch; pitch shift by resampling shifts formants unless corrected | Algorithm |
| **Phase vocoder plus phase locking / PGHI** (Průša) | One STFT frame plus optionally one look-ahead frame (RTPGHI) | Moderate (FFT per hop) | PGHI reduces "phasiness" at extreme stretch; the Gaussian-window assumption is relaxed in practice | Algorithm (LTFAT reference GPL) |
| **True-envelope / cepstral envelope preservation** (Röbel & Rodet 2005) | Adds no window beyond the PV frame | Iterative cepstrum; the real-time version is 2–9x faster than the original | Better than LPC on high-pitched voices (LPC peaks lock onto harmonics) | Algorithm |
| **HNM** (Stylianou 2001) | Pitch-synchronous analysis | Moderate | High-quality copy synthesis and prosody modification; phase correction needed | Algorithm |
| **Rubber Band R2 / R3** | Start delay at 44.1/48 kHz: R2 512 / 1024 / 2048 samples; **R3 1280 (short) / 2048 (default)** | R3 "much more CPU" than R2; R3 short window is "far lower CPU" | `OptionFormantPreserved`; R3 best on vocals with smooth pitch changes | **GPL-2.0-or-later** (AGPL-OK); commercial licence available |
| **signalsmith-stretch** | Default preset block 120 ms, interval 30 ms; Cheaper 100/40 ms; latency reported as input + output halves; `splitComputation` adds one interval | Spiky unless `splitComputation` is used | Formant shift/compensation via `setFormantFactor`/`setFormantBase`; README: "not as sharp as monophonic algorithms (such as PSOLA)" | **MIT** |
| **Bungee** | Grain-based; one user reported about 0.5 s apparent delay in a realtime playback setup (anecdotal) | "Very low CPU" (vendor claim) | General stretch; no formant mode documented (**unverified**) | **MPL-2.0** (Pro is closed) |
| **élastique** (zplane) | n/a | n/a | Commercial SDK | Commercial (**unverified details**) |
| **SMS / sinusoidal modelling** (Serra) | Analysis-window bound (typically 2–3 periods) | Moderate to high | Basis of DDSP's harmonic-plus-noise model | Algorithm |

Sources for A2:
- PSOLA: https://www.fon.hum.uva.nl/praat/manual/Moulines___Charpentier__1990_.html · https://www.isca-archive.org/eurospeech_1989/charpentier89_eurospeech.html
- Lent in a real-time SVC: https://www.dafx.de/paper-archive/2023/DAFx23_paper_21.pdf
- GCI review: https://arxiv.org/abs/2001.00473 · singing comparison: https://hal.archives-ouvertes.fr/hal-00923964
- PGHI / phase vocoder: https://arxiv.org/abs/2202.07382 · https://dafx.de/paper-archive/details/KyhYU44R13wwkkqNs3bgPw · look-ahead discussion: https://arxiv.org/pdf/2211.08246
- True envelope: https://dafx.de/paper-archive/details/EDSTSaO17Gd_0LV03iwDfw · https://hal.archives-ouvertes.fr/hal-01161347
- HNM: https://ee.columbia.edu/~dpwe/classes/e6820-2007-05/papers/Styl01-hnm.pdf
- Rubber Band: https://breakfastquay.com/rubberband/integration.html · https://raw.githubusercontent.com/breakfastquay/rubberband/default/CHANGELOG · https://github.com/breakfastquay/rubberband (header: "version 2 ... or any later version")
- signalsmith-stretch: https://github.com/Signalsmith-Audio/signalsmith-stretch (README; presets in `signalsmith-stretch.h`)
- Bungee: https://github.com/kupix/bungee · https://forum.juce.com/t/a-delay-of-about-0-5-seconds-occurs-when-using-bungee-for-playback/68706 · https://bungee.parabolaresearch.com/
- Real-time PV formant preservation: https://www.isca-archive.org/interspeech_2017/lenarczyk17_interspeech.pdf

### A3. Commercial real-time tuners (context only)

| Product | Reported latency | Source |
|---|---|---|
| AutoTune Advanced, Live mode | **0.84 ms** at 44.1 kHz (review) | https://www.recordingmag.com/?p=20532 |
| AutoTune 2026, Low Latency mode | **2.5 ms core = 175 samples** at 44.1 kHz (vendor) | https://www.antarestech.com/blog/real-time-pitch-correction-for-live-performance-with-autotune-2026 |
| Auto-Tune Realtime (UAD), Classic | About 1–2 ms (50–100 samples at 44.1 kHz); not delay-compensated | https://help.uaudio.com/hc/en-us/articles/43460658366612 |
| Auto-Tune Artist (replaced Auto-Tune Live) | "under 1 ms" in classic mode (retailer) | https://www.adorama.com/ANT28002EL.html · https://www.musictech.com/news/gear/antares-auto-tune-artist-live-vocal-processing-plug-in/ |
| Waves Tune Real-Time | **0–4 ms depending on note frequency**; reports 0 to the host | https://www.soundonsound.com/reviews/waves-tune-real-time |

Interpretation: a pitch-dependent latency of a few milliseconds is consistent with pitch-synchronous (PSOLA-like) processing, where look-ahead is about one period (**inference, unverified**).

---

## Part B: Running small neural models in real time on CPU in a native engine

### B1. Inference libraries

| Library | Licence | RT safety evidence | Speed evidence |
|---|---|---|---|
| **RTNeural** | BSD-3 | Compile-time API allocates statically; designed RT-safe | Faster than LibTorch for small layers (paper/README, Intel i7-9750H, figures only). DAFx26 (M3, buf 128): LSTM-L (38k params) RTF 0.078 (Eigen) / 0.089 (XSIMD); TCN-L (94k) 0.222 / 0.211; WaveNet-L (42k) 0.092 / 0.085. **Under a real Core Audio callback, TCN-L p99 = 158.5 % of the deadline, 355 xruns at zero contention.** |
| **BNNSGraph** (Apple Accelerate, macOS 15+) | Proprietary OS framework (linking is fine) | Apple claims no allocation, no locks, single-thread option (WWDC24 10211). DAFx26 confirmed with RTSan: 0 violations over 100 calls. Uses AMX. | DAFx26, M3, buf 128: RTF LSTM-L 0.053, **TCN-L 0.022**, WaveNet-L 0.021. **p99 stays below 20 % under 36-track contention, 0 xruns.** 5x / 19x / 25x faster than RTNeural for TCN S / M / L. RTNeural-Eigen wins for small LSTMs (154x vs 149x RT). macOS only. |
| **ONNX Runtime** | MIT | RadSan (anira paper): malloc/free/posix_memalign per inference; default intra-op pool = physical cores; docs warn of latency variance from the thread pool | DAFx26: TCN-L 0.31 ms per inference (anira-ONNX), RTF 0.115; LSTM-L 0.100. NEON only (no AMX observed). No published per-`Run()` fixed overhead in µs found (**unverified**; must be measured). |
| **LibTorch** | BSD-style | Worst: malloc/free/calloc plus pthread_mutex/rwlock per call; CNN model even did sleep/fopen | LSTM-L RTF 0.346 (slowest); TCN-L 0.61 ms per inference. Uses AMX. |
| **TFLite / LiteRT plus XNNPACK** | Apache-2.0 | RadSan: memory-op violations only (malloc/free/aligned_alloc) | StreamVC: 10.8 ms per 20 ms chunk on 1 Pixel 7 core |
| **anira** | **Apache-2.0** | Moves inference to a static thread pool; audio thread lock-free (0 violations). Adds at least 1 buffer of latency; outputs **zeros on underrun**. | DAFx26: at 16 instances, 14,022 (TCN-L) / 44,324 (LSTM-L) underruns with LibTorch; 0 with ONNX RT |
| **ggml** | MIT | Built around a worker thread pool and graph allocator; no audio RT-safety study found (**unverified**) | n/a for audio-rate small models |
| **Core ML / ANE** | Proprietary | ANE is shared system-wide, so calls can queue behind other processes (Apple forum); no callback-safe NPU path known | DAFx26: GPU/NPU offload is "incompatible with the real-time callback model" |
| **NAM core** | MIT | Hand-written Eigen WaveNet/LSTM | MOD Dwarf (ARM A35): nano about 36 %, feather about 66 % CPU at 128 frames (forum, anecdotal) |

Sources for B1:
- DAFx26 Apple Silicon benchmark (M3 MacBook Air, macOS 26.4, LibTorch 2.4.1, ORT 1.19.2): https://www.dafx.de/paper-archive/2026/papers/DAFx26_paper_16.pdf · https://dafx.de/paper-archive/details/rBxXewYH3YxRTiGXqSabwQ
- anira: https://arxiv.org/abs/2506.12665 · https://github.com/anira-project/anira
- RTNeural: https://arxiv.org/abs/2106.03037 · https://github.com/jatinchowdhury18/RTNeural
- BNNSGraph: https://developer.apple.com/videos/play/wwdc2024/10211/
- ORT threading: https://onnxruntime.ai/docs/performance/tune-performance/threading.html · https://onnxruntime.ai/docs/performance/tune-performance/troubleshooting.html
- ANE sharing: https://developer.apple.com/forums/thread/817111
- ggml: https://github.com/ggml-org/ggml
- NAM: https://github.com/sdatkinson/NeuralAmpModelerCore · https://forum.mod.audio/t/neural-amp-modeler/10112
- Android ORT vs RTNeural: https://dafx.de/paper-archive/2024/papers/DAFx24_paper_78.pdf

### B2. Hand-written inference, quantisation, SIMD, GPU

- **Streaming convs ("cached_conv", Caillon & Esling 2022).**
  - Cached left-padding gives output identical to offline, with only about 180 KiB extra memory, and is faster than 25 % or 50 % overlap-add.
  - Non-causal-to-causal reconfiguration after training costs latency: about 653 ms for RAVE vs about 52 ms when trained causal.
  - **Train causal if latency matters.**
  - https://arxiv.org/abs/2204.07064 · https://pypi.org/project/cached-conv
- **Wright et al. DAFx19.** A hand-written C++ LSTM runs faster than real time up to hidden size 160 (GRU larger) at 44.1 kHz, single sample, on a 2.8 GHz i5 iMac.
  - https://acris.aalto.fi/ws/portalfiles/portal/36768418/ELEC_Wright_Real_time_black_box_DAFx2019.pdf
- **Quantisation.**
  - LPCNet int8 recurrent weights: about 2.5x on x86, 2.2x on Neoverse N1, 1.6–1.9x on Cortex-A (https://arxiv.org/abs/2202.11169).
  - An earlier 8-bit vocoder work gave about 4x but needs QAT and integer kernels (https://arxiv.org/pdf/2211.00898).
  - Counterexample: dynamic int8 on a TTS decoder was **8.1x slower (Intel) / 4.8x slower (Apple)** than fp32 (https://arxiv.org/pdf/2610.14056).
  - **For under-1M-param models, fp32/fp16 NEON is the safe default.**
- **Apple M-series SIMD.**
  - NEON fp32 per P-core: M1 theoretical **102.4 GFLOPS** (4x128-bit FMA at 3.2 GHz); M4 measured **about 107 GFLOPS** FMLA.
  - M4 SME/AMX FMOPA: about **2,000 GFLOPS fp32 measured from one P-core** (the SME unit is shared per cluster, **unverified**); Accelerate GEMM 1,825 GFLOPS. SSVE (streaming-mode NEON) is only about 31 GFLOPS.
  - https://scalable.uni-jena.de/opt/sme/micro.html · https://scalable.uni-jena.de/opt/sme/gemm.html · https://scalable.uni-jena.de/opt/sme/intro.html · https://raw.githubusercontent.com/tzakharko/m4-sme-exploration/main/reports/02-sme-outer-product.md
  - The local M3 Pro (`sysctl hw.optional.arm`, measured 2026-12-07 on the dev machine) reports FEAT_DotProd=1, FEAT_I8MM=1, FEAT_BF16=1, FEAT_FP16=1, FEAT_FHM=1, FEAT_SME=0. So **SDOT/SMMLA and fp16 FMLA are available on M3**. SME is M4-only; AMX on M1–M3 is reachable only via Accelerate/BNNS.
  - Rule of thumb (**derived**): 1 % of one P-core is about 1 GFLOP/s at NEON peak. Expect 25–50 % efficiency for small convs (**unverified**). A FARGAN-class model (0.6 GFLOPS at 16 kHz, about 1.8 at 48 kHz) would be about 3–7 % of a core in NEON fp32, or below 1 % via BNNSGraph/AMX if DAFx26-like speedups hold (**unverified**).
- **GPU for audio-rate work.**
  - Skare DAFx24, kernel launch: **M2 Metal median 0.13 ms, p95 0.17 ms**; RTX 4070 CUDA 0.01 / 0.03 ms.
  - Unified memory avoids copies (tail latency down at least 90 % in-place).
  - DAFx26: round-trip overhead "can exceed the deadline itself" at 64–128 samples; GPU Audio Inc. demonstrated larger buffers only.
  - Renney et al. (NIME 2020): baseline overhead of about 0.1 ms.
  - **Not viable for a 2.67 ms per-insert deadline unless pipelined with an extra buffer of latency.**
  - https://dafx.de/paper-archive/2024/papers/DAFx24_paper_56.pdf · https://www.nime.org/proc/nime20_39

### B3. Budget guidance at 48 kHz / 128 samples

- Deadline 2.667 ms. DAFx26 counts a backend as "comfortable" at p99 below 50 %, and shows that **isolated RTF is not a proxy**: an isolated RTF of 0.21 became 158 % p99 under Core Audio. Budget by p99 under contention, not by mean.
- Reference points (per instance, one core):
  - current PSOLA device: 0.7 %
  - FARGAN: 0.8 % (16 kHz, i7)
  - BNNSGraph TCN-L (94k params): RTF 0.022 (2.2 %)
  - RTNeural LSTM-L (38k): about 8–9 %
  - BRAVE + RTNeural (4.9M): 29 %
  - LLVC: about 36 %
  - SiFi-GAN: 74 % (24 kHz)
- Practical target for an always-on vocal insert that may be instanced 8–16x: **at most about 2–5 % mean and at most 20 % p99 per instance** (**guidance, derived from DAFx26 contention data; not a published standard**).
