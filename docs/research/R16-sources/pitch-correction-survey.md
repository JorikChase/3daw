# R16 — Pitch-correction ("autotune") state-of-the-art fact sheet

Compiled 2026-12-07. Every claim carries a URL. "unverified" = I could not confirm from a primary or reputable secondary source.
Licence column legend: **OK** = AGPL-3.0-compatible as far as the stated licence goes (MIT, BSD, ISC, Apache-2.0, LGPL-3.0, GPL-2.0-or-later, AGPL-3.0). **NC** = non-commercial (CC BY-NC*), which is *not* compatible with shipping inside an AGPL product used commercially. **?** = unclear/unstated.

Note on licence compatibility (general, not legal advice): Apache-2.0 and LGPL-3.0 are one-way compatible into (A)GPL-3.0; GPL-2.0-**only** is not compatible with GPLv3/AGPLv3, but "GPL-2.0-or-later" is (you take it under v3). Code licence ≠ weights licence: check weights separately (several projects below put MIT code next to CC BY-NC-SA weights).

---

## Part 1 — Commercial tools

### Antares Auto-Tune line (2025-2026 line-up)
Current Antares range: **AutoTune** ("AutoTune 2026", simplified), **AutoTune Advanced** (real-time flagship, launched ~Sept 2026), **AutoTune Pro 11** (graph editing), **AutoTune Unlimited** (subscription) — https://antarestech.com/products/auto-tune/at2026

**Auto-Tune Pro 11** (page shows v11.6) — https://www.antarestech.com/products/auto-tune/pro
- Two workflows: **Auto Mode** (real-time; basic + advanced view with scale editing and vibrato controls) and **Graph Mode** (manual note-by-note editing; retune speed, vibrato and formant adjustable per note). https://www.antarestech.com/products/auto-tune/pro
- Core Auto controls: **Retune Speed, Flex-Tune, Natural Vibrato, Humanize**. Flex-Tune = how far a note may deviate before correction is applied; Humanize = keeps sustained notes natural while short notes are corrected fast. https://www.sweetwater.com/store/detail/AutoTunePro11--antares-auto-tune-pro-11-pitch-correction-and-vocal-effects-plug-in , https://www.antarestech.com/products/auto-tune/pro
- **ARA2** in Logic, Studio One, Cubase/Nuendo: Graph Mode reads audio straight from the timeline, no separate "track pitch" pass. At launch only Studio One's ARA was supported (SOS). https://www.antarestech.com/products/auto-tune/pro , https://www.soundonsound.com/reviews/antares-auto-tune-pro-11
- **Harmony Player** (new in 11): 4 generated harmony voices, per-voice formant/pan/level, MIDI-triggerable pads (latching or momentary). https://www.antarestech.com/products/auto-tune/pro
- MIDI: "Smart MIDI Mapping" — right-click any control → Learn (CC). https://www.antarestech.com/products/auto-tune/pro
- MIDI note input: **Target Notes via MIDI** (incoming MIDI notes become the correction targets) and **Learn Scale from MIDI** (play notes to define the scale) — functions listed in the Pro manual; detailed description comes from Auto-Tune 5 manual / Antares help, so treat Pro 11 details as partially unverified. https://help.antarestech.com/hc/en-us/articles/41109159792788 , https://www.scribd.com/document/500660388/Auto-Tune-Pro-Manual
- Key/scale detection: separate **Auto-Key 2** plug-in detects key/scale (and tempo) and pushes it to Auto-Tune instances. https://www.antarestech.com/products/auto-tune/pro , https://antarestech.com/products/auto-tune/at2026
- Latency: no published figure for Pro 11 on the product page. https://www.antarestech.com/products/auto-tune/pro
- MIDI **out** of detected notes: not documented for Pro 11 (unverified / apparently absent).
- Formats: AAX/VST3/AU, macOS 14+, Win 10/11. https://www.antarestech.com/products/auto-tune/pro

**AutoTune (2026)** — https://antarestech.com/products/auto-tune/at2026
- "Modern" vs "Classic" modes (Classic emulates Auto-Tune 5 hard-tune; Modern unlocks Flex-Tune and HQ). Retune Speed, Humanize, Flex-Tune, Vocal Range, Key & Scale, per-note "Edit Notes". Switchable **Low Latency** vs **HQ** processing. https://antarestech.com/products/auto-tune/at2026
- Published latency: Antares blog says "Low Latency Mode processes at a core latency of 2.5ms (175 samples at 44.1kHz)" — note 175 samples at 44.1 kHz is ~4.0 ms, so the two numbers are internally inconsistent; another Antares blog page says "2.5 ms core latency (112 samples at 44.1kHz)" (also inconsistent: 112 samples ≈ 2.54 ms, which matches). https://www.antarestech.com/blog/real-time-pitch-correction-for-live-performance-with-autotune-2026 , https://www.antarestech.com/blog/best-pitch-correction-plugins-2026
- Antares help: "Incorrect latency numbers reported" — correct latency only reported with input monitoring on. https://help.antarestech.com/hc/en-us/articles/47422439594132-Incorrect-Latency-Numbers-Reported-in-AutoTune-2026

**AutoTune Advanced** (launch reported 2026-09) — https://www.production-expert.com/production-expert-1/antares-autotune-advanced-new-pitch-correction-plugin-with-vibrato-engine
- Modes: **Live** (0.84 ms plugin latency at 44.1 kHz, per Antares), Low Latency, High Quality, plus Classic/Modern. https://www.production-expert.com/production-expert-1/antares-autotune-advanced-new-pitch-correction-plugin-with-vibrato-engine , https://www.antarestech.com/blog/best-pitch-correction-plugins-2026
- Patent-pending vibrato engine ("DVA") detects singer vibrato and leaves it uncorrected even at hard-tune settings; Vibrato FX adds synthetic vibrato (sine/square/saw/triangle, rate, cut/boost). Same source.

**Auto-Tune Artist** (real-time, live-oriented; older line) — https://www.musictech.com/reviews/plug-ins/antares-auto-tune-efx-auto-tune-artist/
- Retune Speed, Flex-Tune, Humanize, **Throat Length**, Vibrato — all real-time MIDI-controllable; Throat only active when Formant is on. Basic vs Advanced view (Advanced exposes MIDI, scale edit, vibrato). https://www.musictech.com/reviews/plug-ins/antares-auto-tune-efx-auto-tune-artist/ , https://www.barryrudolph.com/recall/manuals/auto-tune_artist.pdf
- Target Notes via MIDI from Advanced view. https://help.antarestech.com/hc/en-us/articles/41109159792788

**Auto-Tune EFX+** — https://www.soundonsound.com/reviews/antares-auto-tune-efx
- Simplified Auto-Tune core + **Auto-Motion** (pattern generator that sets retune targets) + **Auto-EFX** multi-FX rack; X/Y pad; "Pitch and Throat" effect maps X = throat length, Y = pitch shift. https://www.soundonsound.com/reviews/antares-auto-tune-efx , https://musicradar.com/news/auto-tune-efx-is-more-than-just-a-pitchshifting-plugin
- Low Latency toggle exists (default on in EFX+ 9, off in EFX+ 10). https://help.antarestech.com/hc/en-us/articles/47201781644948-Low-Latency-Mode-Not-Working

**Antares Throat (Evo / Throat 4.x)** — throat modelling
- Physically-modelled vocal tract: first neutralises the singer's own vocal tract, then re-synthesises through a user-specified tract; graphical tract display with **5 control points** (position + width) from glottis to lips; global stretch/shorten/widen/constrict; glottal-waveform modification; breathiness noise; ±1 octave pitch. Sources are retailer/KVR pages, not Antares docs. https://kvraudio.com/marketplace/throat-by-antares-audio-technologies , https://www.bhphotovideo.com/c/product/643924-REG/Antares_Audio_Technologies_35102E_THROAT_Evo_Physical.html , https://www.pluginboutique.com/products/2209-Throat
- Algorithmic details (glottal model type): unverified.

### Celemony Melodyne 5 — graphical / offline
- Four editions (essential, assistant, editor, studio) sharing the same algorithms; **DNA Direct Note Access** (polyphonic) only in editor and studio; multitrack only in studio; ARA/AU/VST3/AAX in all. https://www.celemony.com/en/melodyne/melodyne-5-editions
- Tools by edition (assistant+): pitch drift, formants, amplitude, fades, sibilants; Macros for pitch/timing/leveling in all editions; extended scale functions (extract scale from audio) and tempo functions in editor+. https://www.celemony.com/en/melodyne/melodyne-5-editions
- **Pitch Modulation Tool** (fast, intentional deviation: vibrato/trills) and **Pitch Drift Tool** (slow, unintentional drift) are sub-tools of the Pitch Tool; values 100% = original, 0% = straight line, −100% = inverted. https://helpcenter.celemony.com/M5/doc/melodyneStudio5/en/M5tour_ToolModulationDrift_2
- New in 5: **Fade Tool** (drag at blob start/end), automatic **sibilant detection** in Melodic/Percussive algorithms + **Sibilant Balance Tool**, **Leveling Macro** (offline compression-like), Chord Track / chord recognition, "musically weighted" pitch-centre algorithm used by double-click / Correct Pitch macro, Percussive Pitch algorithm. https://www.soundonsound.com/reviews/celemony-melodyne-5
- UI conventions: notes shown as **"blobs"** (amplitude-envelope shaped) on a piano-roll pitch grid with the continuous pitch curve drawn through them; separate **Note Assignment Mode** to fix detection (split/join notes, activate "potential" notes) without altering audio. https://helpcenter.celemony.com/M5/doc/melodyneEditor5/en/M5tour_NA_Mode_1?env=live , https://helpcenter.celemony.com/M5/doc/melodyneEssential5/en/M5tour_NA_Mode_Tools?env=live
- **MIDI export** (Audio-to-MIDI): one MIDI note per detected note, velocity from note amplitude (assistant+). https://helpcenter.celemony.com/M5/doc/melodyneAssistant5/en/M5tour_ExportMIDI_otherDAWs
- Not real-time (requires a transfer/analysis pass or ARA). https://www.antarestech.com/blog/best-pitch-correction-plugins-2026
- **ARA SDK is Apache-2.0** (Celemony/ARA_SDK, ARA_API, ARA_Library on GitHub) — usable from an AGPL host. https://github.com/Celemony/ARA_API , https://www.kvraudio.com/news/celemony-releases-ara-sdk-under-open-source-license-51704
- DNA background: Neubäcker / Celemony patent US 8,022,286 "Sound-object oriented analysis and note-object oriented processing of polyphonic sound recordings" (filed 2009, granted 2011-09-20); link to DNA is inferred from inventor/assignee. https://patents.google.com/patent/US8022286

### Waves Tune Real-Time
- Reports **0 latency** to host; actual processing latency **0–4 ms depending on note frequency**. https://www.soundonsound.com/reviews/waves-tune-real-time
- Controls: **Speed** (onset correction speed; 0 = hard tune; 40–60 ms "fairly aggressive"), **Note Transition** (speed between notes), **Correction** amount (%), **Cents + Time** tolerance before correcting (drift tolerance), vibrato dampen/exaggerate (cannot add), formant correction on/off; per-note legal/illegal/bypass/forced-up/forced-down; Group Octaves. https://www.soundonsound.com/reviews/waves-tune-real-time
- Speed & Note Transition range 0.1–800 ms (Bonedo). https://www.bonedo.de/?p=1408023
- MIDI input sets target notes (MIDI keyboard panel); parameters MIDI-controllable; MIDI out not mentioned. https://www.soundonsound.com/reviews/waves-tune-real-time
- UI: arc-shaped correction meter on top, keyboard strip showing detected notes and note range (voice-type preset). Same source.

### Synchro Arts RePitch / VocAlign
- RePitch Elements / Standard; Standard has ARA2. Tools: Draw, Shaper, Warp Points on pitch curve; Tuning Macros; formant shifting; time editing with Smooth Join / Split; Multi-region/multitrack editing; SmartAttack timing detection; SynchroLink to VocAlign. https://www.synchroarts.com/products/repitch-standard/overview
- RePitch edits pitch, timing, vibrato, formants and sibilance (retailer/review summaries). https://www.soundonsound.com/reviews/synchro-arts-repitch?amp , https://musicradar.com/reviews/synchro-arts-repitch
- Logic on Apple Silicon does not load ARA plug-ins per vendor page (status may have changed — unverified). https://www.synchroarts.com/products/repitch-standard/overview
- **VocAlign Ultra**: Match Timing, Match Pitch, Formant Shift processors; ARA mode in supported DAWs. https://www.musicradar.com/reviews/synchro-arts-vocalign-ultra , https://www.soundonsound.com/reviews/synchro-arts-vocalign-ultra
- Latency figures / MIDI export: not published (unverified).

### Soundtoys Little AlterBoy
- Modes: **Transpose**, **Quantize** (snap to nearest chromatic semitone, as fast as possible), **Robot** (lock to single note set by Pitch knob; 0.0 = one octave above middle C). Formant knob shifts formants independently (gender/size). https://r2.gear4music.com/media/70/702833/download_702833.pdf
- MIDI: Pitch control mappable to MIDI; in Robot mode playing MIDI notes gives vocoder-like melody lock. Same manual; https://producelikeapro.com/blog/little-alterboy-review/
- No scale/key logic, no retune-speed control beyond mode (manual lists none — treat as unverified).

### Image-Line Newtone (vendor = **Image-Line**, makers of FL Studio — not Waves/MathWorks)
- Pitch-correction and time-manipulation editor (offline, note-based); siblings Pitcher (real-time correction) and PitchHiker (real-time + harmonies). https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/plugins/Newtone.htm , https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/plugins/Pitcher.htm
- Per-note controls (centre, variation, transition, formant, cut/slice) and MIDI export — in the manual linked above; I did not extract the details, so unverified here.

### Apple Logic Pro — Flex Pitch
- Per-note **hotspots** on each note in the Audio Track Editor: pitch drift, fine pitch, gain, vibrato, formant shift (hotspot positions differ between Logic versions). https://www.soundonsound.com/techniques/flex-appeal , https://help.apple.com/logicpro/mac/10.4/en.lproj/lgcpc53e6bef.html
- Formant shift 0 = formants move with pitch; Reset Pitch Curve clears drift and vibrato but not gain/formant. https://www.soundonsound.com/techniques/flex-appeal
- **Create MIDI track from Flex Pitch data** (Edit menu); monophonic only. https://www.soundonsound.com/techniques/flex-appeal
- Pitch quantize of regions (Pitch Correction amount / scale quantize) is documented in the Logic guide "Quantize the pitch of audio regions". https://support.apple.com/guide/logicpro/flex-pitch-overview-lgcp9f1a6dd5/mac

### Steinberg Cubase — VariAudio 3
- Segment-based editor in Sample Editor; Inspector functions **Quantize Pitch**, **Straighten Pitch/Curve**, **Shift Formant**; Extract MIDI. https://steinberg.help/cubase_pro_artist/v10/en/cubase_nuendo/topics/sample_editor_variaudio/variaudio_section_r.html
- Scale Assistant snaps segments to a selected scale (newer versions). https://steinberg.help/nuendo/v12/en/cubase_nuendo/topics/sample_editor_variaudio/sample_editor_variaudio_section_r.html
- On-segment **Smart Controls** (handles on each segment, e.g. formant bottom-left, quantize at bottom). https://www.soundonsound.com/techniques/cubase-pro-using-variaudio-3-pitch-correction , https://www.musicradar.com/how-to/how-to-get-your-head-around-cubase-10s-variaudio-3
- Function → Extract MIDI exports segment pitches to a MIDI part. https://www.soundonsound.com/techniques/variaudio-extracting-midi-audio-files

### Slate Digital MetaTune
- Speed (ms; 200→20 natural, 20→0 robotic), Amount %, **Sustain** (speed scaled by note length), **Note Stabilizer** (ignores notes <40/80/200 ms — Short/Mid/Long), Low Latency mode, Doubler, Chromatic toggle, A440 reference ±1 semitone. https://docs.slatedigital.com/MetaTune/MetaTune.html
- Note Stabilizer adds 280 ms latency and is disabled in Low Latency mode; SOS measured ~3 ms nominal plug-in latency. https://docs.slatedigital.com/MetaTune/MetaTune.html , https://www.soundonsound.com/reviews/slate-digital-metatune
- No automatic key detection; "Detected Notes" indicator over keyboard to help pick key manually. https://docs.slatedigital.com/MetaTune/MetaTune.html

### iZotope Nectar (pitch module)
- Pitch module Speed control (fast = robotic); in Nectar 2 "Mixing Mode" the pitch module uses lookahead → latency. https://help.izotope.com/nectar2/content/nectar%202%20help%20documentation/pitch%20correction%20module.htm , https://s3.amazonaws.com/izotopedownloads/docs/nectar300/en/pitch/index.html
- Whether Nectar 4's pitch module has a dedicated low-latency mode: unverified.

### Hit'n'Mix RipX
- Melodyne-like **note blobs** detected across separated stems; drag pitch with scale snapping; "Pitch to Scale"; Draw Pitch tool. https://www.soundonsound.com/reviews/hitnmix-ripx-deepcreate , https://www.pluginboutique.com/products/13040-RipX-DAW-Pro

### Neural / resynthesis-based tools
- **ACE Studio** (AI singing synthesis): two-layer pitch model — an AI-generated pitch curve (from notes, lyrics, voice) plus a user-drawn pitch layer. https://docs.acestudio.ai/ai-vocal-synth/creating-ai-vocals/editing-pitch , https://www.soundonsound.com/reviews/ace-studio-2
- **Kits.ai Pitch Editor**: browser piano-roll; edits are realised by **AI re-synthesis of the voice** rather than DSP shifting (vendor claim). https://www.kits.ai/blog/kits-ai-pitch-editing
- Open-source analogue: **openvpi PC-NSF-HiFiGAN** — a neural vocoder trained to pitch-shift while preserving formants "like WORLD". https://github.com/openvpi/vocoders/releases (weights NC — see Part 2).

---

## Part 2 — Literature

### 2a. Monophonic f0 estimators

| Method | Citation | Method (1 line) | Reported accuracy / size / speed | Code + weights licence |
|---|---|---|---|---|
| **YIN** | A. de Cheveigné & H. Kawahara, "YIN, a fundamental frequency estimator for speech and music", JASA 111(4):1917–1930, 2002. https://doi.org/10.1121/1.1458024 | Cumulative-mean-normalised difference function + absolute threshold + parabolic interpolation. | Error rates ~3× lower than best competitors on laryngograph speech DB; low-latency, few params. https://www.citedrive.com/en/discovery/yin-a-fundamental-frequency-estimator-for-speech-and-music/ | Algorithm (no weights). Implementations: librosa (ISC, **OK**) https://github.com/librosa/librosa |
| **pYIN** | M. Mauch & S. Dixon, "pYIN: A fundamental frequency estimator using probabilistic threshold distributions", ICASSP 2014, pp. 659–663. DOI 10.1109/ICASSP.2014.6853678 https://api.crossref.org/works/10.1109%2FICASSP.2014.6853678 | YIN with a prior distribution over thresholds → multiple f0 candidates with probabilities → HMM/Viterbi pitch tracking; separate note-tracking HMM. https://github.com/c4dm/pyin | CREPE paper: RPA@50c 0.990 (RWC-synth), 0.919 (MDB-stem-synth); @10c 0.908 / 0.826. (see CREPE row) | Vamp plugin **GPL-2.0-or-later** (**OK** under v3) https://github.com/c4dm/pyin ; librosa.pyin ISC (**OK**) |
| **SWIPE** | A. Camacho & J. G. Harris, "A sawtooth waveform inspired pitch estimator for speech and music", JASA 124(3):1638–1652, 2008. https://doi.org/10.1121/1.2951592 | f0 = fundamental of the sawtooth whose spectrum best matches the input (loudness-weighted spectral kernel). | CREPE paper: RPA@50c 0.963 (RWC-synth), 0.925 (MDB); SPICE paper: 86.6 % (MIR-1K), 90.7 % (MDB). | Reference impl. in SPTK (Apache-2.0, **OK**) https://github.com/sp-nitech/SPTK (SWIPE presence in SPTK: unverified in this pass) |
| **CREPE** | J. W. Kim, J. Salamon, P. Li, J. P. Bello, "CREPE: A Convolutional Representation for Pitch Estimation", ICASSP 2018. arXiv:1802.06182 https://arxiv.org/abs/1802.06182 | 6-layer CNN on raw 1024-sample frames at 16 kHz → 360-bin (20-cent) pitch posterior; weighted-average or Viterbi decoding. https://arxiv.org/pdf/1802.06182 | RPA@50c 0.999 (RWC-synth), 0.967 (MDB-stem-synth); @10c 0.995 / 0.909. https://arxiv.org/pdf/1802.06182 . Params: **tiny 487 k, full 22.2 M** (SPICE paper Table) https://arxiv.org/pdf/1910.11664 ; small 1,629,192 (third-party conversion page, unverified) | Code+weights repo MIT (**OK**) https://github.com/marl/crepe ; no separate weights licence stated |
| **torchcrepe** | M. Morrison, PyTorch port. https://github.com/maxrmorrison/torchcrepe | Same model; Viterbi (default), weighted_argmax, argmax decoders; "tiny" and "full" weights converted with MMdnn. | as CREPE | MIT (**OK**) https://github.com/maxrmorrison/torchcrepe |
| **SPICE** | B. Gfeller, C. Frank, D. Roblek, M. Sharifi, M. Tagliasacchi, M. Velimirović, "SPICE: Self-supervised Pitch Estimation", IEEE/ACM TASLP 28, 2020. arXiv:1910.11664 https://arxiv.org/abs/1910.11664 | Self-supervised: pitch shift = translation in CQT; encoder trained so output difference ∝ shift; confidence head. | RPA MIR-1K 90.6 % (2.38 M params), 90.4 % (180 k params); MDB 89.1 % / 87.9 %. 16 kHz mono input; one CQT frame / 32 ms. https://arxiv.org/pdf/1910.11664 , https://www.tensorflow.org/hub/tutorials/spice | TF-Hub model `google/spice/2`; licence of weights not shown in fetched pages (TF-Hub models are usually Apache-2.0 — **unverified**, "?") |
| **PESTO** (2023) | A. Riou, S. Lattner, G. Hadjeres, G. Peeters, "PESTO: Pitch Estimation with Self-supervised Transposition-equivariant Objective", ISMIR 2023. arXiv:2309.02265 https://arxiv.org/abs/2309.02265 | Self-supervised Siamese training on CQT frames with transposition-equivariance loss; Toeplitz final layer. | < 30 k params; RPA cross-dataset 93.5 % / 94.6 %; within ~1.7 % of CREPE (CREPE has ~750× more params). https://arxiv.org/pdf/2309.02265 | **LGPL-3.0** code, weights shipped in repo (**OK**) https://github.com/SonyCSLParis/pesto |
| **PESTO v2 (real-time)** | A. Riou, B. Torres, B. Hayes, S. Lattner, G. Hadjeres, G. Richard, G. Peeters, "PESTO: Real-Time Pitch Estimation with Self-supervised Transposition-equivariant Objective", TISMIR 8(1):334–352, 2025. arXiv:2508.01488 https://arxiv.org/abs/2508.01488 | Adds streamable VQT via cached convolutions, "buffer refilling" to cut lag, frequency-domain Toeplitz layer. | ~130 k params; forward pass < 10 ms; RPA MIR-1K 97.7 % (vs CREPE 97.5 %), PTDB 89.7 % (vs 87.1 %), MDB 97.0 % (vs 97.3 %). Lag without refilling ~70 ms (γ=7, 8192-sample max kernel @48 kHz); with max refilling lag = hop/2 + compute. ONNX ≈ 0.7 ms/inference (README). https://arxiv.org/pdf/2508.01488 , https://github.com/SonyCSLParis/pesto | LGPL-3.0 (**OK**) |
| **RMVPE** | H. Wei, X. Cao, T. Dan, Y. Chen, "RMVPE: A Robust Model for Vocal Pitch Estimation in Polyphonic Music", Interspeech 2023. arXiv:2306.15412 https://arxiv.org/abs/2306.15412 | Deep U-Net + BiGRU on mel spectrogram; estimates vocal f0 directly from mixtures (no separation step). | RPA MIR-1K 95.42 %, MIR-ST500 89.32 %, (CREPE 91.05 / 81.61; HarmoF0 88.63 / 83.00; pYIN 77.29 / 63.85) on polyphonic inputs. https://arxiv.org/pdf/2306.15412 . Params 90.42 M (per FCPE paper) https://arxiv.org/pdf/2509.15140 | Code Apache-2.0 (**OK**) https://github.com/Dream-High/RMVPE ; widely used weights `rmvpe.pt` in HF `lj1995/VoiceConversionWebUI` tagged **MIT** https://huggingface.co/lj1995/VoiceConversionWebUI (provenance of those weights vs. paper authors: unverified) |
| **FCPE** | Y. Luo, R. Zhang, L.-C. Liu, T. Li, H. Liu, "FCPE: A Fast Context-based Pitch Estimation Model", arXiv:2509.15140, 2025. https://arxiv.org/abs/2509.15140 | Lynx-Net (depthwise-separable conv + context) on log-mel. | RPA MIR-1K 96.79 %; RTF 0.0062 on RTX 4090 (PESTO 0.0164, RMVPE 0.0329, CREPE 0.4775); 10.64 M params; 1.06 GFLOPs/s audio. https://arxiv.org/pdf/2509.15140 | Code + `torchfcpe` PyPI: MIT (**OK**) https://github.com/CNChTu/FCPE , https://pypi.org/project/torchfcpe/ . **Paper model "DDSP-200K" weights on HF are CC BY-NC-SA 4.0 (NC)** https://huggingface.co/ChiTu/FCPE ; older bundled `fcpe_c_v001.pt` in repo — presumably MIT as part of repo (**?** unverified) |
| **HarmoF0** | W. Wei, P. Li, Y. Yu, W. Li, "HarmoF0: Logarithmic Scale Dilated Convolution for Pitch Estimation", IEEE ICME 2022 (not ICASSP). DOI 10.1109/ICME52920.2022.9858935, arXiv:2205.01019 https://arxiv.org/abs/2205.01019 | Multi-rate dilated convs on log-frequency (CQT-like) spectrogram, harmonic-aware receptive fields. | ~0.377 M params; RPA/RCA > (high-90s) on MIR-1K & MDB; PTDB RPA 93.56 %. https://arxiv.org/pdf/2205.01019 | MIT (**OK**) https://github.com/WX-Wei/HarmoF0 |
| **PENN / FCNF0++** | M. Morrison, C. Hsieh, N. Pruyne, B. Pardo, "Cross-domain Neural Pitch and Periodicity Estimation", arXiv:2301.12258, 2023. https://arxiv.org/abs/2301.12258 | Pitch + periodicity network trained cross-domain (speech + music). | see paper (not extracted) | MIT (**OK**) https://github.com/interactiveaudiolab/penn |
| **SwiftF0** | L. Nieradzik, "SwiftF0: Fast and Accurate Monophonic Pitch Detection", arXiv:2508.18440, 2025. https://arxiv.org/abs/2508.18440 | Small CNN on STFT, trained on speech + music + synthetic. | ~95.8 k params; ~42× faster than CREPE on CPU; 91.80 % harmonic-mean at 10 dB SNR (author benchmark). https://arxiv.org/abs/2508.18440 | MIT (PyPI `swift-f0`) (**OK**) https://pypi.org/project/swift-f0/ , https://github.com/lars76/swift-f0 |
| **Basic Pitch** (polyphonic, note + bend) | R. M. Bittner, J. J. Bosch, D. Rubinstein, G. Meseguer-Brocal, S. Ewert, "A Lightweight Instrument-Agnostic Model for Polyphonic Note Transcription and Multipitch Estimation", ICASSP 2022. arXiv:2203.09893 https://arxiv.org/abs/2203.09893 | Harmonic-CQT (3 bins/semitone, ~11 ms hop) → shallow CNN predicting onset, multipitch and note posteriorgrams; MIDI with pitch bends. | **16,782 parameters**. https://arxiv.org/pdf/2203.09893 ; 22.05 kHz mono input. https://github.com/spotify/basic-pitch | Apache-2.0 code + weights (**OK**) https://github.com/spotify/basic-pitch , https://huggingface.co/spotify/basic-pitch |

### 2b. Note segmentation / singing transcription

- **pYIN note HMM**: note estimator is a post-process on the pYIN pitch track using Viterbi decoding of an HMM. GPL-2.0-or-later. https://github.com/c4dm/pyin
- **Tony**: M. Mauch, C. Cannam, R. Bittner, G. Fazekas, J. Salamon, J. Dai, J. Bello, S. Dixon, "Computer-aided Melody Note Transcription Using the Tony Software: Accuracy and Efficiency", Proc. TENOR 2015. https://www.sonicvisualiser.org/tony/ — pitch track + note layer, alternative-candidate selection, octave shift, note split/merge/delete, CSV export; GPL-2.0-or-later (**OK**). https://github.com/sonic-visualiser/tony
- **VOCANO**: J.-Y. Hsu & L. Su, "VOCANO: A Note Transcription Framework for Singing Voice in Polyphonic Music", ISMIR 2021 — Patch-CNN pitch extraction + PyramidNet-110/ShakeDrop note segmentation, semi-supervised. Code MIT (**OK**); weights licence not stated separately (**?**). https://github.com/B05901022/VOCANO , Zenodo record (CC-BY-4.0) https://zenodo.org/records/5624383
- **ROSVOT**: R. Li et al., "Robust Singing Voice Transcription Serves Synthesis", ACL 2024 (Long), pp. 9751–9766. https://aclanthology.org/2024.acl-long.526 , arXiv:2405.09940 — reports 17 % relative improvement on pitch transcription and 23 % on noisy input over prior best. Code MIT (**OK**) https://github.com/RickyL-2000/ROSVOT ; checkpoints via Google Drive, trained on Mandarin datasets, **weights licence unstated (?)** — and training sets like M4Singer/GTSinger are NC (see Part 3), so treat weights as **NC-risk**.
- **Evaluation framework**: E. Molina, A. M. Barbancho, L. J. Tardón, I. Barbancho, "Evaluation framework for automatic singing transcription", ISMIR 2014 — cross-annotated dataset + Matlab toolbox with extended MIREX-style note metrics. https://archives.ismir.net/ismir2014/paper/000298.pdf
- **Melodyne-style blob segmentation**: the only primary description found is Celemony's patent US 8,022,286 (note objects with per-note spectral proportion factors). https://patents.google.com/patent/US8022286 . No peer-reviewed paper describing Melodyne's segmentation was found (unverified that one exists).
- **MIR-ST500 benchmark** (note-level singing transcription in polyphonic pop): J.-Y. Wang & J.-S. R. Jang, ICASSP 2021, pp. 276–280. https://github.com/york135/singing_transcription_ICASSP2021

### 2c. Shifting / resynthesis

| Technique | Citation | Notes | Licence of reference code |
|---|---|---|---|
| **TD-PSOLA** | E. Moulines & F. Charpentier, "Pitch-synchronous waveform processing techniques for text-to-speech synthesis using diphones", Speech Communication 9(5–6):453–467, 1990. https://www.fon.hum.uva.nl/praat/manual/Moulines___Charpentier__1990_.html | Pitch-mark-synchronous windowed grains re-spaced at new period → implicitly formant-preserving for monophonic voice. https://courses.grainger.illinois.edu/ece420/5_PSOLA.pdf | algorithm |
| **Phase vocoder w/ phase locking** | J. Laroche & M. Dolson, "Improved phase vocoder time-scale modification of audio", IEEE Trans. Speech Audio Process. 7(3):323–332, 1999. https://www.ee.columbia.edu/~dpwe/papers/LaroD99-pvoc.pdf | Peak-picking + identity / scaled phase locking around spectral peaks to reduce phasiness. | algorithm |
| **True-envelope formant preservation** | A. Röbel & X. Rodet, "Efficient spectral envelope estimation and its application to pitch shifting and envelope preservation", DAFx-05, Madrid, 2005. https://dafx.de/paper-archive/details/EDSTSaO17Gd_0LV03iwDfw | Iterative cepstral "true envelope" (Hamming-smoothed); applied to phase-vocoder pitch shifting with envelope preservation. | algorithm |
| **LPC** | (classic; no single citation fetched) | All-pole envelope; cheaper than true envelope (Röbel & Rodet compare against LPC). https://dafx.de/paper-archive/details/EDSTSaO17Gd_0LV03iwDfw | — |
| **WORLD vocoder** | M. Morise, F. Yokomori, K. Ozawa, "WORLD: A Vocoder-Based High-Quality Speech Synthesis System for Real-Time Applications", IEICE Trans. Inf. & Syst. E99-D(7):1877–1884, 2016. https://doi.org/10.1587/transinf.2015EDP7457 | DIO/Harvest f0, CheapTrick envelope, D4C aperiodicity; >10× faster than conventional systems, real-time capable. | **Modified BSD (3-clause)** (**OK**) https://github.com/mmorise/World |
| **Rubber Band R3** | Breakfast Quay | R3 "Finer" engine: better on vocals/smooth pitch changes, more CPU; `RubberBandLiveShifter` API for block-based pitch shifting. https://github.com/breakfastquay/rubberband | **GPL-2.0-or-later** or commercial (**OK** for AGPL) https://github.com/breakfastquay/rubberband |
| **Signalsmith Stretch** | Signalsmith Audio (ADC22 "Four Ways To Write A Pitch-Shifter") | C++11 header lib; multi-octave pitch shift; `setFormantFactor`, `compensatePitch`, tonality limit; explicit `inputLatency()/outputLatency()`. https://github.com/Signalsmith-Audio/signalsmith-stretch | **MIT** (**OK**) |
| **DDSP** | J. Engel, L. Hantrakul, C. Gu, A. Roberts, "DDSP: Differentiable Digital Signal Processing", ICLR 2020. arXiv:2001.04643 https://arxiv.org/abs/2001.04643 | Neural net predicts harmonic-plus-noise synth params from f0/loudness. | Apache-2.0 (**OK**) https://github.com/magenta/ddsp |
| **NSF (neural source-filter)** | X. Wang, S. Takaki, J. Yamagishi, "Neural source-filter-based waveform model for statistical parametric speech synthesis", ICASSP 2019, pp. 5916–5920. arXiv:1810.11946 https://arxiv.org/abs/1810.11946 | Sine-based excitation from f0 + neural filter → explicit f0 control. | BSD-3-Clause (**OK**) https://github.com/nii-yamagishilab/project-NN-Pytorch-scripts |
| **HiFi-GAN** | J. Kong, J. Kim, J. Bae, "HiFi-GAN…", NeurIPS 2020. arXiv:2010.05646 https://arxiv.org/abs/2010.05646 | GAN vocoder w/ multi-period & multi-scale discriminators. | MIT (**OK**) https://github.com/jik876/hifi-gan |
| **NSF-HiFiGAN / PC-NSF-HiFiGAN (openvpi)** | used by DiffSinger, DDSP-SVC, OpenUTAU | NSF source + HiFi-GAN; **PC-NSF-HiFiGAN can pitch-shift while preserving formants**; MiniNSF variant. https://github.com/openvpi/vocoders/releases | Code repo: AGPL-3.0 per GitHub API (**OK**); **pretrained weights CC BY-NC-SA 4.0 (NC)** https://github.com/openvpi/vocoders/releases |
| **DiffSinger** | J. Liu, C. Li, Y. Ren, F. Chen, Z. Zhao, "DiffSinger: Singing Voice Synthesis via Shallow Diffusion Mechanism", AAAI 2022. arXiv:2105.02446 https://arxiv.org/abs/2105.02446 | Shallow diffusion acoustic model + NSF-HiFiGAN vocoder. | Original MIT https://github.com/MoonInTheRiver/DiffSinger ; openvpi fork Apache-2.0 https://github.com/openvpi/DiffSinger (**OK**; vocoder weights NC as above) |
| **RVC** | RVC-Project | Retrieval-based voice conversion; uses RMVPE/FCPE/CREPE f0 + NSF-HiFiGAN. | MIT (**OK**); weights on HF tagged MIT https://github.com/RVC-Project/Retrieval-based-Voice-Conversion-WebUI , https://huggingface.co/lj1995/VoiceConversionWebUI |
| **DDSP-SVC** | yxlllc | Real-time VC front-end uses sliding window, cross-fading, SOLA splicing; resource use below So-VITS-SVC, ~RVC. Uses RMVPE + PC-NSF-HiFiGAN. https://github.com/yxlllc/DDSP-SVC | MIT code (**OK**) but depends on NC vocoder weights |
| **SiFi-GAN** | R. Yoneyama, Y.-C. Wu, T. Toda, "Source-Filter HiFi-GAN: Fast and Pitch Controllable High-Fidelity Neural Vocoder", arXiv:2210.15533 (ICASSP 2023 — venue unverified from fetched text). https://arxiv.org/abs/2210.15533 | Source-filter structure inside HiFi-GAN → F0 controllability comparable to uSFGAN, faster than HiFi-GAN with fewer params. https://arxiv.org/pdf/2210.15533 | MIT (**OK**) https://github.com/chomeyama/SiFiGAN |
| **Vocos** | H. Siuzdak, "Vocos: Closing the gap between time-domain and Fourier-based neural vocoders…", ICLR 2024. arXiv:2306.00814 https://arxiv.org/abs/2306.00814 | Predicts STFT magnitude/phase, synthesises via iSTFT; ~13× faster than HiFi-GAN, ~70× than BigVGAN; 13.5 M params. Not f0-conditioned (pitch shift only via input features). https://arxiv.org/pdf/2306.00814 | MIT code + MIT weights (**OK**) https://github.com/gemelo-ai/vocos , https://huggingface.co/charactr/vocos-mel-24khz |
| **DDSP singing vocoders** | YatingMusic | DDSP-based singing vocoders (SawSing etc.). | AGPL-3.0 (**OK**) https://github.com/YatingMusic/ddsp-singing-vocoders |
| "FastSAG" | — | Not found as a real-time pitch-shifting method in this pass (unverified/likely unrelated). | — |

### 2d. Latency budgets

- **Lester & Boley 2007**: M. Lester & J. Boley, "The Effects of Latency on Live Sound Monitoring", AES 123rd Convention, Paper 7198. Acceptable latency varies by instrument and monitoring: ~**1.4 ms to 42 ms**; performers tolerate more on wedges than in-ears. https://aes2.org/publications/elibrary-page/?id=14256 ; figures as summarised in Schmid et al. 2024 (below). Vocalist-specific numbers: paywalled, unverified.
- **Schmid, Ambros, Bogon, Wimmer (Univ. Regensburg), "Measuring the Just Noticeable Difference for Audio Latency", ACM AM '24, DOI 10.1145/3678299.3678331**: n=37, PEST method; mean JND **49 ms at 0 ms base latency**, 27 ms at 64 ms base, 77 ms at 512 ms; lower JND for musically sophisticated participants. Reviews: Jack et al. (0 and 10 ms rated equal, better than 20 ms), Lago & Kon (≤30 ms common/acceptable), Hämäläinen (theremin, ≥30 ms reliably perceived). https://epub.uni-regensburg.de/59003/3/3678299.3678331.pdf
- **Shure (vendor guidance)**: ≤5 ms recommended for in-ear monitoring especially for vocalists; below ~5 ms comb filtering with bone-conducted own voice can colour tone. https://www.shure.com/en-US/insights/shure-whiteboard-digital-wireless-latency-explained
- **Published plug-in latencies**: AutoTune Advanced Live mode 0.84 ms @44.1 kHz; AutoTune 2026 Low Latency "2.5 ms core" (sample count inconsistent across Antares pages); Waves Tune RT 0–4 ms (reports 0); MetaTune ~3 ms nominal, +280 ms with Note Stabilizer; PESTO v2 forward pass <10 ms but algorithmic lag up to ~70 ms without buffer refilling. URLs above.

---

## Part 3 — Datasets for evaluating singing-voice pitch trackers

| Dataset | Content | Licence | Flag | URL |
|---|---|---|---|---|
| **Vocadito** | Solo vocals with f0, note and lyric annotations (Bittner et al.) | **CC BY 4.0** | **OK** | https://zenodo.org/records/5578807 |
| **VocalSet** | Singing-technique dataset (Wilkins et al., ISMIR 2018) | **CC BY 4.0** (also Annotated-VocalSet CC BY 4.0) | **OK** (no f0 GT in original; annotated variant exists) | https://zenodo.org/records/1442513 , https://zenodo.org/records/7061507 |
| **PTDB-TUG** | 20 speakers, 4720 TIMIT sentences, laryngograph f0 (speech, not singing) | **ODbL + DbCL** | **OK** (share-alike for DB) | https://www.spsc.tugraz.at/databases-and-tools/ptdb-tug-pitch-tracking-database-from-graz-university-of-technology.html |
| **MDB-stem-synth** | 230 re-synthesised MedleyDB stems with perfect f0 (Salamon et al. 2017) | **CC BY-NC 4.0** | **NC** | https://zenodo.org/records/1481172 |
| **MIR-1K** | 1000 karaoke clips (110 Chinese songs), 16 kHz, voice/accompaniment on L/R, semitone pitch labels (Hsu & Jang, IEEE TASLP 18(2):310–319, 2010) | No licence found; Zenodo mirror restricted ("contact original author") | **?** | http://mirlab.org/dataset/public/MIR-1K.rar , https://zenodo.org/records/3532216 |
| **NUS-48E** | 48 sung + spoken English songs, 12 singers, phone-level annotation (Duan et al. 2013) | Original terms not found; a 2026 Zenodo re-upload claims CC BY 4.0 (uploader unknown) | **?** | https://smcnus.github.io/archive/pdf/2012-2013/2013_05-Pub-NUS-48E.pdf , https://zenodo.org/records/19595152 |
| **Bach10** | Bach chorales, 4 instruments (not singing) | Derivatives on Zenodo: Bach10-mf0-synth CC BY-NC 4.0; Sibelius CC BY-SA 4.0; original licence not found | **NC/?** | https://zenodo.org/records/1481156 , https://zenodo.org/records/321361 |
| **MIR-ST500** | 500 pop songs (mostly Chinese), ~30 h, 162,438 note labels; only annotations + YouTube URLs released | No licence stated; audio subject to YouTube/rights holders | **?** | https://github.com/york135/singing_transcription_ICASSP2021 , https://york135.github.io/dataset |
| **ISMIR2014 singing transcription set** (Molina et al.) | 38 melodies, adults + children, cross-annotated notes | "freely available" — licence not stated | **?** | https://archives.ismir.net/ismir2014/paper/000298.pdf |
| **TONAS** | Flamenco a-cappella with transcriptions | No licence on Zenodo record | **?** | https://zenodo.org/records/1290722 |
| **Choral Singing Dataset** | SATB individual tracks with f0 | **CC BY-NC 4.0** | **NC** | https://zenodo.org/records/2649950 |
| **Dagstuhl ChoirSet** | Choir multitrack with f0 | **CC BY-NC-SA 4.0** | **NC** | https://zenodo.org/records/4618287 |
| **CSD (Children's Song Dataset)** | Korean/English children's songs with note annotations | **CC BY-NC-SA 4.0** | **NC** | https://zenodo.org/records/4916302 |
| **GTSinger** | Multi-technique global singing corpus | **CC BY-NC-SA 4.0** | **NC** | https://arxiv.org/abs/2409.13832 , https://huggingface.co/datasets/YGGYY/GTSinger/blob/main/README.md |
| **M4Singer** | Mandarin multi-singer | **CC BY-NC-SA 4.0** (per Codec-SUPERB table) | **NC** | https://arxiv.org/pdf/2402.13071 |
| Public-domain (CC0) singing recordings | — | No curated CC0 singing f0 set found in this pass | unverified | — |

Practical take for an AGPL project's *test suite*: **Vocadito (CC BY)** and **VocalSet / Annotated-VocalSet (CC BY)** can be redistributed with attribution; **PTDB-TUG (ODbL)** for speech; MDB-stem-synth and choral sets are NC (fine to *evaluate* locally, but do not vendor them into the repo).

---

## Quick AGPL-compatibility summary of candidate components

- **Safe (code + weights):** PESTO (LGPL-3.0, 130 k params, streaming), Basic Pitch (Apache-2.0), CREPE/torchcrepe (MIT), SwiftF0 (MIT), HarmoF0 (MIT), PENN (MIT), RMVPE (Apache code; MIT-tagged RVC weights), Vocos (MIT), HiFi-GAN (MIT code), SiFi-GAN (MIT), DDSP (Apache), WORLD (BSD-3), Rubber Band (GPL-2+), Signalsmith Stretch (MIT), pYIN/Tony (GPL-2+), ARA SDK (Apache-2.0).
- **Trap:** FCPE paper weights (CC BY-NC-SA), openvpi NSF-HiFiGAN / PC-NSF-HiFiGAN weights (CC BY-NC-SA), ROSVOT weights (unstated, NC-trained), SPICE TF-Hub weights (licence not confirmed).
