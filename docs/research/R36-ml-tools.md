# R36: Machine-learning tools 3DAW should ship, and how to run them

Thread R36 (ML tools; started as R33, renumbered on merge because Antigravity's R33–R35 landed first) · 2026-12-18 · research only, no product code changed · builds on [R21](R21-pitch-ml.md) (SwiftF0 in Zig, runtime survey in `R21/resynth-runtime-survey.md`), [R30](R30-open-source-daws.md) (openDAW's ONNX tasks, Matchering, Auto-EQ) and [R31](R31-distribution-lyrics-pages.md) (lyric alignment) · binding decisions: **D182** (models ship inside the app, nothing fetched on first use), **D183** (GPL-3-compatible code may be reused with credit), D2/D25 (licences), D7 (Zig engine).

> Naming note: the main checkout has an *untracked* `docs/research/R33-sota-oss-specs-and-reuse.md` from another agent. It is not on any branch. This file is the ML-tools R33 the handoff queued (`HANDOFF.md` §6); one of the two will need renumbering when both land.

Measured on this Mac (**Apple M1, 8 GB**): scripts and raw numbers in [`R36/`](R33/) (`gen_clip.py`, `bench.py`, `results.json`). Everything not measured here is cited, or labelled **estimate** or **unverified**.

---

## 0. Summary

1. **Ship a small core set first, all with clean licences:**
   - beat/downbeat/tempo: **beat_this** (MIT code and weights);
   - stems: **htdemucs** (MIT);
   - audio-to-MIDI: **Basic Pitch** (Apache-2.0);
   - pitch: SwiftF0 (MIT, already in Zig);
   - lyric alignment: **Qwen3-ForcedAligner-0.6B** (Apache-2.0);
   - sample search: the **CLAP** audio encoder (Apache-2.0 on the HF card);
   - voice denoise: **DeepFilterNet3** (MIT/Apache-2.0).
   
   Mastering helpers (Matchering, Auto-EQ), key detection and de-clicking are DSP and need no model.
2. **Measured on the M1 (3-minute, self-generated 44.1 kHz clip):**
   - **htdemucs, 4 stems:** 108 s on the CPU (RTF 0.60), **35 s on the GPU** through PyTorch MPS (RTF 0.20).
   - **Basic Pitch network pass:** 3.7 s, from a 230 KB ONNX file.
   - **Drum microtiming:** onsets taken from the separated drums stem had about **half the median timing error** of onsets taken from the full mix (1.27 ms vs 2.54 ms). They also had **56 % fewer false onsets** (1,221 vs 2,782; the true count is 719). This supports the "stems first, then per-hit offsets" plan.
3. **Runtime recommendation: two tiers.**
   - **Tiny models** (under ~2 M parameters, may run live or in the web build) are hand-written in Zig, as SwiftF0 already is: Basic Pitch, SwiftF0, DeepFilterNet3.
   - **Large offline models** (Demucs, beat_this, the aligner, CLAP) run through **ONNX Runtime's C API** (MIT), on a worker thread. On macOS, add its **Core ML execution provider** to use the GPU/ANE; that the EP covers these graphs is **unverified**, see §3.3. The web build runs the same `.onnx` files through **onnxruntime-web** (WebGPU, with a wasm fallback).
   - Not chosen: MLX (Apple-only, no web), direct Core ML (a second model format), GGML (only worth it if Whisper transcription ships).
   - The longer-term alternative is Zig + WebGPU compute shaders on the Dawn device 3DAW already ships (§3.6).
4. **Size budget:** today's app is 57 MB.
   - **Core** (runtime + core models in fp16/int8): **≈ 255 MB**.
   - **With the lyric aligner** (int4–int8): **≈ 600–850 MB**.
   - **Everything** (HQ RoFormer stems, dereverb, Whisper): **≈ 1.6–2 GB**.
5. **Licence traps found:**
   - madmom's model files are **CC BY-NC-SA**;
   - MMS (wav2vec2 multilingual) weights are **CC BY-NC**;
   - RAVE's code is **CC BY-NC**;
   - several community RoFormer and dereverb checkpoints are **CC BY-NC-SA**;
   - no open drum-transcription model has a verified shippable licence.
   
   There is also a grey zone. Almost every separation model, htdemucs included, was trained partly on **MUSDB18-HQ**, whose audio is licensed for research only. That question is Jorik's (Q4).

---

## 1. Tool-by-tool

The columns are:
- **best model:** the best *shippable* choice first; stronger but unshippable models are noted.
- **licence (code / weights):** and whether it can ship in AGPL-3.0-or-later 3DAW.
- **size:** download size → fp16 / int8 where it applies.
- **quality:** from the paper or a public benchmark.
- **M1 speed, 3-min song:** measured (**M**) or estimate (**E**).

### 1.1 Stem separation

| model | licence (code / weights) | AGPL ship? | size (fp32 → fp16/int8) | quality (MUSDB18-HQ SDR, dB) | M1, 3-min song |
|---|---|---|---|---|---|
| **htdemucs** (Hybrid Transformer Demucs v4) | MIT / MIT (Meta) | **yes** | 41.98 M params (**M**) → 168 MB → **84 MB** fp16 / ≈ 42 MB int8 | 9.00 avg ([Demucs README](https://cdn.jsdelivr.net/gh/facebookresearch/demucs@main/README.md)); trained on MUSDB + 800 extra songs ([paper](https://export.arxiv.org/pdf/2211.08553)) | **CPU 108 s, GPU (MPS) 35 s (M)** |
| htdemucs_ft (4 fine-tuned models, one per stem) | MIT / MIT | yes | 4 × ≈ 84 MB fp16 ([mirror sizes](https://huggingface.co/StemSplitio/htdemucs-ft-pytorch)) | 9.20 avg; drums ≈ 10.1, vocals ≈ 9.2 ([paper](https://export.arxiv.org/pdf/2211.08553), [model card](https://huggingface.co/StemSplitio/htdemucs-ft-pytorch)) | ≈ 4× htdemucs: CPU ≈ 7 min, GPU ≈ 2.3 min (**E**) |
| htdemucs_6s (+ guitar, piano) | MIT / MIT | yes | ≈ 55 MB ([mirror](https://huggingface.co/StemSplitio/htdemucs-6s-onnx)) | vocals ≈ 8.5; piano stem known weak | ≈ htdemucs (**E**) |
| **SCNet** (sparse compression) | MIT / MIT per the author in issue #35, as quoted by mirrors (**unverified** at the repo) | yes if confirmed | ≈ 10 M params (**unverified**); int8 ONNX ports exist ([audiojs/scnet](https://huggingface.co/audiojs/scnet)) | **9.0** without extra data; CPU time **48 % of HT Demucs** ([paper](https://arxiv.org/abs/2401.13276)) | CPU ≈ 52 s (**E**, from the paper's ratio) |
| **BS-RoFormer** (ByteDance, SDX'23 winner) | arch MIT (lucidrains); ZFTurbo-trained weights reported MIT ([mirror](https://huggingface.co/AEmotionStudio/roformer-models/blob/main/README.md)) | yes **per checkpoint**: some community ones are CC BY-NC-SA | ≈ 70–95 M params per model (SDX'23: 3 × 93.4 M) → ≈ 350 MB fp32 / ≈ 180 MB fp16 (**E**) | **9.80** (MUSDB only); **11.99** avg with 500 extra songs (vocals 12.72, drums 12.91) ([paper](https://arxiv.org/abs/2309.02612v2)) | ≈ 3–8× htdemucs (**E**): GPU ≈ 2–5 min, CPU ≈ 6–15 min |
| **Mel-RoFormer** (vocals) | Kimberley Jensen's vocal model: MIT per its repo ([mirror](https://huggingface.co/audiojs/mel-roformer)); other checkpoints vary | yes per checkpoint | similar to BS-RoFormer (**E**) | best public vocals family on MVSEP ([paper](https://arxiv.org/html/2409.04702v1), [MVSEP](https://mvsep.com/quality_checker/entry/7762)) | as above (**E**) |
| DrumSep (MDX23C, kick/snare/toms/hh/ride/crash) | weights from jarredou/aufr33; **licence not stated** ([mdxnet-infer](https://pypi.org/project/mdxnet-infer/)) | **no** until stated | — | community model | — |

**Pick:** ship **htdemucs** (fp16, ≈ 84 MB) as the default. Then add one "HQ" model once its licence is confirmed on the upstream repo: **SCNet** if size and speed matter, a **RoFormer** if quality matters. Separation is the input to tempo, drum microtiming, audio-to-MIDI, lyric alignment and key, so it comes first after the runtime (§4).

### 1.2 Audio-to-MIDI

| model | licence | AGPL ship? | size | quality | M1, 3-min song |
|---|---|---|---|---|---|
| **Basic Pitch** (Spotify, ICASSP 2022) | Apache-2.0 / Apache-2.0 ([repo](https://github.com/spotify/basic-pitch), [HF](https://huggingface.co/spotify/basic-pitch)) | **yes** | **230 KB** ONNX (**M**); ≈ 17 k params, peak memory below 20 MB ([Spotify](https://engineering.atspotify.com/meet-basic-pitch/)) | instrument-agnostic polyphonic notes + pitch bends; Slakh note-F (no offset) ≈ 0.43 per a leaderboard (**unverified**; [paper](https://arxiv.org/pdf/2203.09893)) | **3.7 s** network pass, CPU, incl. load + resample (**M**) |
| **YourMT3+** (MT3 family, multi-instrument) | Apache-2.0 code headers ([HF](https://huggingface.co/mimbres/YourMT3)); weights' licence not stated | **no** until stated | ≈ 536 MB per model ([mt3-infer](https://pypi.org/project/mt3-infer/)); repo 2.77 GB | Slakh non-drum onset F1 **84.6** vs MT3 76; multi-instrument onset-offset F1 74.8 vs 62 ([paper](https://arxiv.org/pdf/2407.04822)) | autoregressive transformer: minutes on the CPU (**E**) |
| MT3 (Google) | Apache-2.0 code; weights' licence **unverified** | maybe | ≈ 200–500 MB (**unverified**) | Slakh multi-instrument ≈ 0.62 ([paper](https://arxiv.org/pdf/2111.03017)) | slow (**E**) |

**Pick:** **Basic Pitch**, hand-written in Zig like SwiftF0. Run it on **stems**, not the full mix: stems + Basic Pitch gives most of what MT3 offers, at 1/2000 of the size. Keep YourMT3 as a later option only if its weights get a stated licence.

### 1.3 Drum transcription (kick / snare / hats per hit)

The Live beat-reconstruction session found the use case: full-mix drum-to-MIDI gets the timing right but cannot tell kick from bass.

| route | licence | notes |
|---|---|---|
| **htdemucs drums stem → onsets → band-energy / small classifier (our own)** | ours (AGPL) + MIT weights | **Measured:** on the separated drums stem, median timing error 1.27 ms vs 2.54 ms on the mix; false onsets 1,221 vs 2,782 (true 719); recall 99.7 % for both (**M**, synthetic clip, so an easy case). The stem removes the bass, which is exactly the kick/bass confusion. |
| ADTOF (Zehren et al.) | code licence and pretrained weights **not found** ([repo](https://github.com/MZehren/ADTOF)) | state of the art, 5 classes; dataset on request |
| madmom drum models | code BSD; **model files CC BY-NC-SA 4.0** (licence section of the [madmom README](https://github.com/CPJKU/madmom); from memory, **re-check**) | **no** |
| Magenta OaF Drums | Apache-2.0 code ([page](https://magenta.tensorflow.org/oaf-drums)) | E-GMD; TF1 era; weights' licence **unverified** |

**Pick:** use our own pipeline. Run the drums stem through the existing `OnsetCache`/spectral-flux code (`src/engine/graph.zig`), then classify hits with a 3-band energy rule (sub-100 Hz kick, 150–400 Hz + noise snare, > 6 kHz hats). Later, add a tiny classifier trained on CC0 one-shots. The output is a per-hit offset from the grid in ms, which needs no model licence at all. A proper ADT model is a follow-up if a clearly licensed one appears.

### 1.4 Lyric / forced alignment

| model | licence | AGPL ship? | size | quality | M1, 3-min song |
|---|---|---|---|---|---|
| **Qwen3-ForcedAligner-0.6B** | **Apache-2.0** ([tech report](https://arxiv.org/abs/2601.21337), [GitHub](https://github.com/QwenLM/Qwen3-ASR)) | **yes** | 0.6 B params → ≈ 1.2 GB bf16 / ≈ 0.6 GB int8 / ≈ 0.35–0.4 GB 4-bit (**E**) | **AAS 42.9 ms** vs WhisperX 133 ms and NeMo NFA 130 ms; 32.4 ms on human-labelled data ([report](https://arxiv.org/html/2601.21337)); 11 languages, ≤ 5 min per call | non-autoregressive, one pass: CPU ≈ 10–30 s, GPU a few s (**E**) |
| wav2vec2 CTC + CTC segmentation (the WhisperX recipe) | WhisperX BSD-2; English wav2vec2-base-960h (fairseq) MIT | yes (English) | ≈ 95 M params → ≈ 190 MB fp16 | WhisperX AAS ≈ 87–133 ms on speech ([SwanVoice table](https://arxiv.org/pdf/2605.30993)) | ≈ 5–10 s CPU (**E**) |
| MMS / torchaudio MMS_FA | **CC BY-NC** weights (as reported in R31) | **no** | — | — | — |
| Whisper large-v3-turbo (transcription draft, R31 step 4) | MIT / MIT | yes | 1.5 GiB f16 → **547 MiB q5_0** ([whisper.cpp models](https://huggingface.co/datasets/echodict/whisper.cpp/blob/main/models/README.md)) | strong multilingual ASR; sung lyrics weaker (**unverified**) | ≈ 30–90 s with Metal (**E**) |

**Pick:** **Qwen3-ForcedAligner** on the separated vocal (R31 §3.4), quantised to int8, through ONNX Runtime. The aligner is speech-trained, so singing accuracy must be measured: this is R31's prototype item 2. Whisper is optional (Q6).

### 1.5 Detection: pitch, tempo, beat, downbeat, key

| task | model | licence | size | quality | M1, 3-min song |
|---|---|---|---|---|---|
| beat + downbeat (+ tempo, meter) | **beat_this** (CPJKU, ISMIR 2024) | **MIT code + weights** ([PyPI](https://pypi.org/project/beat-this/)) | final0 20.3 M params, ≈ 80 MB fp32 ([ONNX port](https://huggingface.co/musetric/beat-this-onnx)) → ≈ 40 MB fp16; a "small" variant exists | downbeat F1: Ballroom 95.3, Beatles 88.8, Harmonix 90.7, GTZAN 78.3; **no DBN post-processing needed** ([paper](https://arxiv.org/html/2407.21658v1); figures from an aggregator, **check against the paper**) | ≈ 5–15 s CPU (**E**) |
| beat (classic) | madmom RNN+DBN | code BSD, **models CC BY-NC-SA** ([madmom](https://github.com/CPJKU/madmom), re-check) | — | was SOTA | **no** |
| loop tempo (short clips) | Audacity loop-tempo estimator | GPL-2.0-or-later (R30, D39) | DSP | — | ms |
| pitch (mono) | **SwiftF0** (already in Zig) | MIT | 101 KB | see R21 | 0.72 % of a core live |
| key | classical: chroma on the harmonic stems + key profiles (Krumhansl / Temperley / EDMA-style), ours | ours | — | CNN SOTA ≈ 74 % exact on GiantSteps ([Korzeniowski](https://arxiv.org/pdf/1706.02921.pdf)); Keysh ≈ 78 % but trained on Hooktheory data with use restrictions ([card](https://huggingface.co/dmckean44/keysh)) | ms |

**Pick:**
- **beat_this** for beats, downbeats and tempo on import (it replaces R30's tempo item for full songs; Audacity's estimator stays for loops);
- a **classical key detector** run on the stems, since no neural key model with clean weights was found;
- SwiftF0 is already done.

### 1.6 Mastering helpers

| tool | what | licence | ML? |
|---|---|---|---|
| **Matchering 2** reference matching | match RMS, frequency response, peak and stereo width to a reference ([repo](https://www.github.com/sergree/matchering)) | **GPL-3.0** → allowed under D183 with credit; openDAW's Rust port is GPL-3 too (R30) | no (DSP) |
| **Auto-EQ** | 1/6-octave spectrum vs a pink or reference target, with tilt (openDAW `AutoEq.ts`) | AGPL-3.0 (R30) | no |
| loudness targets | BS.1770 already in `dsp/loudness.zig` | ours | no |

No model is needed. Port both (R30 item 5, 3–4 d).

### 1.7 Other tools worth shipping

| tool | best shippable | licence | size | quality / notes | M1, 3-min song |
|---|---|---|---|---|---|
| **denoise (voice / dialogue)** | **DeepFilterNet3** | MIT or Apache-2.0 ([ONNX port](https://huggingface.co/moonbox-dev/DeepFilterNet3-ONNX)) | 2.1 M params, **8 MB** ([MLX port](https://huggingface.co/moonbox-dev/DeepFilterNet3-MLX)) | speech-trained 48 kHz full band; PESQ ≈ 2.9–3.2 on conversions; DFN2 RTF 0.04 on a laptop i5 ([paper](https://arxiv.org/pdf/2205.05474.pdf)) | ≈ 5–10 s (**E**); real time possible |
| denoise (music) | classical spectral subtraction / Audacity Noise Reduction | GPL-2+ (D39/D183) | — | no good open music denoiser found | ms |
| **declick / decrackle** | classical: Audacity Click Removal + Repair (AR interpolation) | GPL-2+ | — | no ML needed | ms |
| **dereverb (vocals)** | anvuew dereverb Mel-/BS-RoFormer | **GPL-3.0** on anvuew's repos ([HF](https://huggingface.co/anvuew/dereverb_bs_roformer)), MIT per a mirror; others' (Sucial) CC BY-NC-SA | ≈ 100–200 MB fp16 (**E**) | SDR 19.17 on its own test set ([mirror](https://huggingface.co/AEmotionStudio/roformer-models/blob/main/README.md)) | as RoFormer (**E**) |
| **sound similarity (find matching kit one-shots)** | **LAION CLAP** audio encoder (HTSAT) | Apache-2.0 on the HF card ([clap-htsat-fused](https://huggingface.co/laion/clap-htsat-fused)) | audio tower **60.6 MB fp16 / 30.4 MB int8** ([Core ML port](https://huggingface.co/FinDIT-Studio/clapkit-coreml)) | text **and** audio queries ("punchy 808") in one space | ≈ 5–10 ms per one-shot; 10 k samples ≈ 1–2 min to index (**E**) |
| vocal-to-instrument timbre transfer | **DDSP** (Magenta) | Apache-2.0 code ([repo](https://github.com/magenta/ddsp)); per-instrument checkpoints, licence **unverified** | a few MB per instrument (**unverified**) | monophonic; "voice → violin" ([DDSP-VST](https://magenta.tensorflow.org/ddsp-vst)); needs SwiftF0 + loudness, both of which we have | real time |
| timbre transfer (RAVE) | RAVE | **CC BY-NC** code (R21); community models NC ([example](https://huggingface.co/Intelligent-Instruments-Lab/rave-models/raw/main/README.md)) | — | — | **no** |

---

## 2. Measured on this M1

[`R36/bench.py`](R33/bench.py) uses a self-generated 3-minute clip ([`R36/gen_clip.py`](R33/gen_clip.py)): 120 BPM, synth kick/snare/hats, saw bass, pad and sine lead, with exact ground truth. No third-party or personal audio was used. It ran on PyTorch 2.16, demucs 4.1.0 and onnxruntime 1.32 in a uv venv (Python 3.12) that was deleted afterwards. The htdemucs weights were already in the local Hugging Face cache.

| test | result |
|---|---|
| htdemucs, 4 stems, CPU (PyTorch, default threads) | **108.4 s** · RTF 0.60 · 41.98 M params |
| htdemucs, 4 stems, GPU (PyTorch MPS) | **35.2 s** · RTF 0.20 (3.1× the CPU) |
| Basic Pitch network pass (ONNX Runtime CPU, incl. load + resample) | **3.67 s** · 230,444-byte model |
| onsets vs. truth (kick + snare, ±50 ms) | full mix: recall 99.7 %, 2,782 detections, median \|err\| 2.54 ms, p95 28.6 ms · **separated drums**: 99.7 %, 1,221, **1.27 ms**, 28.8 ms · true drums: 99.7 %, 719, 0.73 ms, 1.5 ms |
| ONNX Runtime 1.32 macOS arm64 dylib | **35.3 MB** (the wheel's `libonnxruntime.1.32.0.dylib`) |

Reading the onset numbers:
- The detector is a deliberately naive spectral-flux picker. Its p95 is dominated by hat and bass onsets matched to the wrong hit, so only the median and the false-onset count are meaningful.
- Real mixes (bleed, reverb, sidechain) will be harder.
- The test answers whether the stem helps (yes, about 2× on both measures). It does not show how good the final tool will be.

---

## 3. Runtime options

| option | covers | pros | cons | verdict |
|---|---|---|---|---|
| **(a) hand-written Zig** (as SwiftF0: `src/dsp/swiftf0.zig`, weights in `src/dsp/models/`) | any model, but effort grows with size | no dependency; RT-safe; same code native and wasm; tiny binary; R21 matched ONNX to 0.22 cents | each architecture is hand work; transformers and attention need careful kernels; no GPU unless written | **yes for tiny models** (Basic Pitch 17 k, SwiftF0 14 k, DeepFilterNet3 2 M; later beat_this-small) |
| **(b) ONNX Runtime** (C API, MIT) | everything in §1 has ONNX exports (htdemucs, SCNet, RoFormers, beat_this, Qwen3 aligner, CLAP, DFN3, Basic Pitch) | one format on desktop **and** web (onnxruntime-web); CPU + Core ML EP on macOS, DirectML/CUDA on Windows, CPU on Linux; openDAW already ships htdemucs/Basic Pitch this way (R30) | 35 MB dylib (a minimal build with only the needed operators is smaller, [docs](https://onnxruntime.ai/docs/build/custom.html)); allocates and locks per call (R21), so offline worker threads only; a C++ build dependency in a Zig app | **yes for large offline models** |
| **(c) Core ML / MLX** | macOS only | ANE/GPU; MLX is fast on Apple silicon | two code paths (no Linux, Windows or web); Core ML needs model conversion; MLX is C++/Python only; the ANE queues behind other processes (R21) | use **Core ML only as an ORT execution provider**, not directly; **no MLX** |
| **(d) GGML** (ggml / whisper.cpp, MIT) | transformers / LLM-shaped models; GGUF ports exist for beat_this, Basic Pitch, DFN3 | quantisation (q4/q5), Metal; whisper.cpp is mature | audio conv/STFT models are second-class; a third format next to ONNX | **only if Whisper transcription ships** (Q6) |
| (e) Zig + WebGPU compute (via the Dawn device the UI already has) | anything we write kernels for | one GPU path for desktop **and** web; no new dependency; the MPS run shows the GPU is 3× the CPU for Demucs | large effort (conv, attention, STFT kernels); GPU shared with the 120 fps UI | **later**, if ORT's size or web story disappoints |

### 3.1 Recommendation

1. **Two tiers.** Zig for the tiny, real-time-capable models; **ONNX Runtime C API** for the large offline ones. Large models run in a job system off the audio and UI threads (pattern: openDAW's `lib-inference`, R30) with progress, cancel and SHA-256-pinned model files read from the app bundle (D182).
2. **macOS GPU through ORT's Core ML EP**, falling back to the CPU.
   - Whether the Core ML EP runs htdemucs and the RoFormers fully on the GPU/ANE, or splits the graph, is **unverified**. It is the first thing to measure in the runtime build step. Exports usually keep the STFT/iSTFT outside the graph, which helps.
   - If the EP falls short, use the MPS result (3.1×) as the target, and use option (e) or a direct Core ML model for Demucs only.
3. **One model format (`.onnx`, or ORT's `.ort` for minimal builds), one copy on disk**, quantised per model: fp16 for separation, int8 for the aligner and CLAP. R21 found int8 and f16 cost nothing on SwiftF0. Larger models must be re-checked.

### 3.2 The wasm web build

- **Memory:** wasm32 has a **4 GB cap**, and ONNX Runtime Web cannot run models larger than that. A single ArrayBuffer is capped at about 2 GB in Chrome, and `.onnx` files over 2 GB need external data ([ORT large models](https://onnxruntime.ai/docs/tutorials/web/large-models.html), [V8](https://v8.dev/blog/4gb-wasm-memory)). htdemucs at fp16 (84 MB) and beat_this fit easily. The 0.6 B aligner fits at int8 but is heavy.
- **Speed:** use the WebGPU EP where available ([ORT WebGPU](https://opensource.microsoft.com/blog/2024/02/29/onnx-runtime-web-unleashes-generative-ai-in-the-browser-using-webgpu/)) and wasm-SIMD otherwise. Expect the CPU path to be 2–4× slower than native (**E**).
- **D182 can't fully hold on the web:** a page that "ships" 250–850 MB of models makes that the first load. Options:
  - the web build carries only the Zig-tier models (< 1 MB: SwiftF0, Basic Pitch) and offers big models as SHA-pinned, cached downloads (openDAW's model);
  - or the web build shows these tools as desktop-only.
  
  This is **Q3**.
- The Zig-tier models compile to wasm with the rest of the engine. That is a strong reason to keep tiny models in Zig.

### 3.3 Threading and real-time

All the large models are **offline** (render to a new clip or to analysis data), never on the audio thread. R21 already measured that ORT allocates per call. Only SwiftF0 (Tune), DeepFilterNet3 (optional live denoise) and a future live Basic Pitch could ever sit in the callback, and they are the Zig tier.

---

## 4. Size budget (app bundle)

| item | fp32 | shipped as | MB |
|---|---|---|---|
| 3DAW.app today (`zig-out/3DAW.app`, measured) | — | — | **57** |
| ONNX Runtime dylib (measured; minimal build smaller) | — | — | 35 |
| htdemucs | 168 | fp16 | 84 |
| beat_this final0 | 80 | fp16 | 40 |
| CLAP HTSAT audio encoder | ≈ 120 | int8 | 30 |
| DeepFilterNet3 | 8 | fp32 | 8 |
| Basic Pitch + SwiftF0 | 0.33 | fp32 | 0.3 |
| **Core total** | | | **≈ 255** |
| Qwen3-ForcedAligner-0.6B (+ tokenizer) | ≈ 2,400 | int8 / 4-bit | **+ 600 / + 350** |
| **Core + lyrics** | | | **≈ 600–850** |
| HQ separation (one RoFormer or SCNet) | 40–350 | fp16 | + 20–180 |
| vocal dereverb RoFormer | | fp16 | + 100–200 (**E**) |
| Whisper large-v3-turbo (GGML) | 1,600 | q5_0 | + 575 (547 MiB) |
| **Everything** | | | **≈ 1.6–2 GB** |

For scale: openDAW's htdemucs alone is 304 MB as fp32 ONNX (R30). Model files compress poorly (fp16/int8 about 5–10 % with zstd), so the download is about the bundle size.

---

## 5. Build order (ranked)

Effort is in focused days for one agent, including tests. "Area" is where the tool touches 3DAW.

| # | item | model(s) | 3DAW area it touches | effort |
|---|---|---|---|---|
| 1 | **ML runtime layer**: `src/ml/` with an ORT C-API binding (Zig `@cImport`), worker job queue, progress and cancel, model registry (bundle path + SHA-256), Core ML EP switch, MCP hooks for usertests; measure Core ML EP coverage for htdemucs/beat_this | — | `build.zig` (vendored ORT dylib in the app bundle, like JUCE), `engine` job threads, app packaging (`app-package`), MCP | 3–4 d |
| 2 | **Beats, downbeats and tempo on import** | beat_this (ORT) | browser import and "Analyse" on any clip → **warp markers** on detected beats (`Track.warp_markers`, R13/R26), downbeat → bar 1, suggested project tempo; feeds `OnsetCache` | 2–3 d |
| 3 | **Split to stems** | htdemucs (ORT) | clip right-click "Split to stems" → **new audio tracks in a group under the source**. Each stem clip copies the source clip's **warp markers, warp mode, region, loop and fades**, so the stems stay locked to the arrangement; the source clip is muted, not deleted. Stems are stored as new samples (blob sync R6); one undo step (R27). Stems in multiplayer are local renders shared as blobs | 4–6 d |
| 4 | **Drum microtiming and groove** | drums stem + our onsets + a band classifier | on a drums stem: **per-hit onset with offset from the grid in ms** (hit list in Clip View, ± ms labels, a histogram per 16th step); "Extract groove" → groove pool (R30 groove item); "Drums to MIDI" kick/snare/hat lanes on a kit track (D177 J1) with the microtiming kept as note offsets | 3–5 d |
| 5 | **Convert to MIDI** (melody / harmony) | Basic Pitch in **Zig** | clip right-click → new MIDI track; pitch bends → MPE curves (existing per-note curves); best on stems | 2–3 d |
| 6 | **Lyric auto-align** | Qwen3-ForcedAligner int8 (ORT) on the vocal stem | R31 Lyrics page: words → spans in **ticks**, snap to transients ±30 ms, confidence colour; first R31's prototype (`experiments/R31-align/`) measures singing accuracy | 4–6 d (+ R31 page 4–6 d) |
| 7 | **Reference mastering + Auto-EQ** | none (Matchering GPL-3 + openDAW AGPL ports) | Main strip "Master to reference", EQ v2 bands, limiter; Mastering preset (D160) | 3–4 d |
| 8 | **Key and scale detection** | none (chroma + profiles on the harmonic stems) | clip/project key display, Piano Roll scale (existing), Tune key default | 1–2 d |
| 9 | **Find similar sounds** | CLAP audio encoder int8 (ORT) | browser: "similar to this" on a one-shot or a selected hit; text search over the user's library; index built in the background, stored next to the browser cache; with #4: "find a kick like this hit" | 3–4 d |
| 10 | **Repair set** | DeepFilterNet3 in Zig (voice); Audacity click/noise ports (DSP) | Clip FX (D184) / offline Clip "Repair" menu; spectral selection later | 4–6 d |
| 11 | **HQ stems** | SCNet or a RoFormer (licence-checked) | a "Quality: Fast / High" switch in Split to stems | 1–2 d once #1 and #3 exist |
| 12 | **Vocal dereverb** | anvuew RoFormer (GPL-3, D183) | Clip "Repair" / vocal tools | 1–2 d |
| — | later / not now | YourMT3 (weights licence), DDSP timbre transfer (research spike, 3–5 d), Whisper draft (Q6), RAVE (**never**, NC), madmom/MMS models (**never**, NC) | | |

The critical path is **1 → 3 → 4**: runtime, stems, then drum microtiming, which is the use case that prompted this thread. Item 2 can run in parallel with 3 once 1 exists. Item 5 has no dependency on 1 because it is Zig.

---

## 6. Questions for Jorik

1. **Runtime:** OK to vendor **ONNX Runtime** (MIT, about 35 MB) for the large models and keep tiny models in hand-written Zig? Or do you want everything in Zig, accepting weeks of kernel work per model (option e, via WebGPU)?
2. **Download size under D182:**
   - one installer with everything (≈ 0.9–2 GB);
   - or a **core** download (≈ 255 MB) plus "packs" (Lyrics ≈ 350–600 MB, HQ stems, Whisper), as separate *offline installers*, still never fetched on first use?
3. **Web build:** may the browser build fetch large models on demand (SHA-pinned, cached), as an exception to D182? Or are stems, lyrics and similarity desktop-only on the web?
4. **Training-data grey zone:** htdemucs, SCNet and the RoFormers carry MIT weights but were trained partly on **MUSDB18-HQ**, which is licensed for research. openDAW, UVR and most DAWs ship them anyway. Accept that, or ship only models whose training data is cleared (which today leaves almost no separation model)?
5. **Drum transcription:** build our own (stem + onsets + band classifier, later a tiny model trained on CC0 kits)? Or wait for a drum-transcription model with a stated licence?
6. **Whisper transcription** of lyrics (R31 step 4): in the app (+ 550 MB and GGML as a third runtime), in a pack, or not at all?
7. **GPU use:** run separation on the GPU by default (3× faster here), sharing it with the UI's Dawn device while the job runs? Or CPU by default with a "Use GPU" switch?
8. **GPL-3 *weights*** (anvuew dereverb): treat them like GPL-3 code under D183 (ship with notice)?

---

## 7. Sources

Separation:
- Demucs: [README](https://cdn.jsdelivr.net/gh/facebookresearch/demucs@main/README.md), [HT Demucs paper](https://export.arxiv.org/pdf/2211.08553), [htdemucs_ft card](https://huggingface.co/StemSplitio/htdemucs-ft-pytorch), [6s ONNX](https://huggingface.co/StemSplitio/htdemucs-6s-onnx).
- SCNet: [paper](https://arxiv.org/abs/2401.13276), [int8 ONNX](https://huggingface.co/audiojs/scnet).
- RoFormers: [BS-RoFormer paper](https://arxiv.org/abs/2309.02612v2), [SDX'23 abstract](https://sdx-workshop.github.io/papers/Wang.pdf), [Mel-RoFormer paper](https://arxiv.org/html/2409.04702v1), [RoFormer licence notes](https://huggingface.co/AEmotionStudio/roformer-models/blob/main/README.md), [Mel-RoFormer ONNX](https://huggingface.co/audiojs/mel-roformer), [MVSEP](https://mvsep.com/quality_checker/entry/7762).
- Drum separation: [MDX23C DrumSep](https://pypi.org/project/mdxnet-infer/).

Transcription:
- Basic Pitch: [repo](https://github.com/spotify/basic-pitch), [HF](https://huggingface.co/spotify/basic-pitch), [Spotify blog](https://engineering.atspotify.com/meet-basic-pitch/), [paper](https://arxiv.org/pdf/2203.09893).
- MT3 family: [YourMT3+ paper](https://arxiv.org/pdf/2407.04822), [YourMT3 HF](https://huggingface.co/mimbres/YourMT3), [mt3-infer](https://pypi.org/project/mt3-infer/), [MT3 paper](https://arxiv.org/pdf/2111.03017).
- Drums: [ADTOF](https://github.com/MZehren/ADTOF), [OaF Drums](https://magenta.tensorflow.org/oaf-drums).

Alignment:
- [Qwen3-ASR report](https://arxiv.org/abs/2601.21337), [Qwen3-ASR GitHub](https://github.com/QwenLM/Qwen3-ASR), [SwanVoice aligner table](https://arxiv.org/pdf/2605.30993), [whisper.cpp models](https://huggingface.co/datasets/echodict/whisper.cpp/blob/main/models/README.md).

Detection:
- beat_this: [paper](https://arxiv.org/html/2407.21658v1), [PyPI](https://pypi.org/project/beat-this/), [ONNX](https://huggingface.co/musetric/beat-this-onnx).
- Key: [Korzeniowski key CNN](https://arxiv.org/pdf/1706.02921.pdf), [Keysh](https://huggingface.co/dmckean44/keysh).

Mastering and other tools:
- Mastering: [Matchering](https://www.github.com/sergree/matchering).
- DeepFilterNet: [DFN3 ONNX](https://huggingface.co/moonbox-dev/DeepFilterNet3-ONNX), [DFN3 MLX](https://huggingface.co/moonbox-dev/DeepFilterNet3-MLX), [DFN2 paper](https://arxiv.org/pdf/2205.05474.pdf).
- Dereverb: [anvuew dereverb](https://huggingface.co/anvuew/dereverb_bs_roformer).
- Similarity: [CLAP fused card](https://huggingface.co/laion/clap-htsat-fused), [CLAP Core ML sizes](https://huggingface.co/FinDIT-Studio/clapkit-coreml).
- Timbre transfer: [DDSP](https://github.com/magenta/ddsp), [DDSP-VST](https://magenta.tensorflow.org/ddsp-vst), [RAVE community models](https://huggingface.co/Intelligent-Instruments-Lab/rave-models/raw/main/README.md).

Runtimes:
- ONNX Runtime: [custom builds](https://onnxruntime.ai/docs/build/custom.html), [large models on the web](https://onnxruntime.ai/docs/tutorials/web/large-models.html), [WebGPU](https://opensource.microsoft.com/blog/2024/02/29/onnx-runtime-web-unleashes-generative-ai-in-the-browser-using-webgpu/).
- wasm memory: [V8 4 GB wasm](https://v8.dev/blog/4gb-wasm-memory).
- Earlier threads: R21 runtime survey (BNNSGraph, ORT, ggml, Core ML) in [`R21/resynth-runtime-survey.md`](R21/resynth-runtime-survey.md).

**Not verified here and worth checking before shipping:**
- the upstream LICENSE files of SCNet (issue #35), the ZFTurbo and Kimberley Jensen RoFormer weights, and anvuew's dereverb model page;
- ADTOF's licence;
- the DDSP checkpoint licence;
- beat_this's downbeat figures against the paper's own table;
- the coverage of ORT's Core ML EP on these graphs.
