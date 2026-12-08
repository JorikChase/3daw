# R21: neural and state-of-the-art monophonic pitch, voicing and note segmentation for singing (fact sheet)

Compiled 2026-12-07 for the pitch-correction device. The research used the web and GitHub source code only. No model weights or datasets were downloaded.

This sheet adds to the earlier pass (YIN, pYIN, SWIPE, CREPE, SPICE, PESTO, RMVPE, FCPE, HarmoF0, PENN, SwiftF0, Basic Pitch, VOCANO, ROSVOT, Tony) and does not repeat it. Every claim has a URL. "unverified" means I could not confirm the claim from a primary source. "derived" means I computed the value from constants in the source code.

---

## 0. Important: the SwiftF0 that ships today is not the network in the paper

- The arXiv paper (2508.18440) describes **SwiftF0 0.1.x**. That model has 95,842 parameters, one 1024-point STFT, five 5x5 conv layers and 200 output bins. https://arxiv.org/html/2508.18440
- **SwiftF0 0.2.0 (2026-09-19) replaced that network** with a "learned harmonic comb" model: 14,386 parameters, a 135 KB ONNX file, about twice as fast and more accurate. https://github.com/lars76/swift-f0/blob/main/CHANGELOG.md
- The training-repo README states it directly: "The paper describes SwiftF0 0.1.x. Version 0.2.0 replaced its network with the learned harmonic comb." https://github.com/lars76/swift-f0-training
- **The current release is 0.3.0 (2026-09-25), with the same weights as 0.2.0.** It adds pitch-band masking and new note segmentation. https://pypi.org/pypi/swift-f0/json , https://github.com/lars76/swift-f0/blob/main/CHANGELOG.md
- If we implement inference by hand, we should implement 0.3.0 (section 1A). Section 1B summarises the paper model only for reference.

---

## 1A. SwiftF0 0.2/0.3: exact architecture, from source

Sources: `model.py` and `config.py` in https://github.com/lars76/swift-f0-training (MIT), and `swift_f0/core.py` in https://github.com/lars76/swift-f0 (MIT).

**Constants**
- Sample rate: 16,000 Hz.
- Hop: 256 samples (16 ms).
- Frame k is centred on sample k*256.
- Number of frames: T = samples // 256, with a minimum of 1.
- Pitch range: FMIN 46.875 Hz to FMAX 2093.75 Hz.
- Pitch bins: N_BINS = 95.
- Bins per octave: eff_bpo = 94 / log2(2093.75/46.875) = **17.14976** (about **69.97 cents per bin**). Derived.
- Log-frequency grid: n_log = ceil(eff_bpo * log2(8000/46.875)) = **128** bins. Centres are c_i = 46.875 * 2^(i/eff_bpo) for i = 0..127, so the top centre is about 7946 Hz. Derived.
- Pitch bin centres are c_0..c_94, and c_94 = 2093.75 Hz.

**Front end: three STFTs, all with hop 256**
- n_fft = win_length = **1024, 2048 and 512**, in that channel order.
- Window: `torch.hann_window(w)`, which is periodic.
- Padding: the signal is zero-padded by w/2 on each side, then the STFT runs with `center=False`.
- Magnitude: |X|, not power.
- Linear-to-log mapping: for each window size, a triangular filterbank matrix of shape [128, w/2+1] maps the linear bins to the 128 log bins.
  - Triangle i rises from c_{i-1} to c_i and falls from c_i to c_{i+1}.
  - The edge triangles use c_0^2/c_1 and c_127^2/c_126 as their outer edges.
  - Each row is normalised to sum to 1.
  - If a row would be empty (sum below 1e-6), it becomes a one-hot on the nearest linear bin.
- Log compression: feature = ln(filtered + 1e-8).
- Frames are truncated to T.
- Result: a feature tensor of shape [B, 3, 128 freq, T].

**Network (12 channels; conv kernels are written freq x time)**
- All "TimeSym" convolutions tie time tap +t to tap -t. At inference you just expand the taps (`expand_time_symmetry`). The exporter also folds BatchNorm into the convolutions. https://github.com/lars76/swift-f0-training/blob/main/export_onnx.py

1. **Stem:** Conv2d 3->12, kernel 3x3, padding 1, no bias, then BatchNorm, then ReLU.
2. **Six residual blocks.** Each block is conv, BatchNorm, ReLU, conv, BatchNorm, then h = ReLU(h + block(h)). Every block conv is 12->12 with no bias, and both convs in a block use the same kernel and dilation.

   | # | kind | kernel (f x t) | freq dilation | padding (f, t) |
   |---|---|---|---|---|
   | 1 | local | 7x3 | 1 | (3, 1) |
   | 2 | harmonic, ratio 2 | 7x1 | **17** | (51, 0) |
   | 3 | harmonic, ratio 3 | 5x1 | **27** | (54, 0) |
   | 4 | harmonic, ratio 5 | 3x1 | **40** | (40, 0) |
   | 5 | harmonic, ratio 7 | 3x1 | **48** | (48, 0) |
   | 6 | local | 7x3 | 2 | (6, 1) |

   - Harmonic dilation = round(eff_bpo * log2(ratio)), so dilations of 17, 27, 40 and 48 bins correspond to harmonic intervals of x2, x3, x5 and x7. Derived.
3. **Projection:** Conv2d 12->4, kernel 3x3, padding 1, no bias, then BatchNorm, then ReLU. Then slice frequency bins 0..94.
   - The export computes this on bins 0..95, so bin 95 is real context for bin 94, not zero padding.
4. **Pitch head:** Conv2d 4->1, 1x1, with bias. This gives logits of shape [B, T, 95].
5. **Confidence head**
   - `correctness_proj`: Conv2d 4->4, kernel (5,1), padding (2,0), with bias, applied to the 95-bin map.
   - Take the max over frequency, giving [B, 4, T].
   - Concatenate the per-frame mean of the input features over the 3 channels and 128 bins, giving [B, 5, T].
   - Conv1d 5->16, k=3, padding 1, with bias (time-symmetric), then BatchNorm1d, then ReLU.
   - Conv1d 16->1, k=1.
   - Sigmoid. **Voiced if the result is at least 0.5.** The model was trained against a 50-cent correctness tolerance (`CORRECTNESS_TOL_CENTS = 50`).
- **Parameter count: 14,386.** I recomputed this from the layer list above and it matches the README. Derived plus README.
- **Time receptive field:** ±7 frames from the convolutions, plus ±1024 samples from the 2048-point window. The source says the field reaches 2,815 samples each way. https://github.com/lars76/swift-f0/blob/main/swift_f0/core.py

**Decoding (inside the ONNX graph)**
1. Mask the logits outside [fmin, fmax] to -inf.
2. Take the argmax b*.
3. Take the 3-bin window b*-1..b*+1. Logits outside the 95 bins count as -inf.
4. Apply a softmax over those 3 logits (in float64).
5. pitch = exp( Σ softmax_j * ln(c_{clip(b*+j)}) ).
6. Confidence is set to 0 when the *unmasked* argmax falls outside the band.
7. The Python package also sets confidence to 0 for any frame whose hop peaks below 1e-3 (about -60 dBFS).

Sources: https://github.com/lars76/swift-f0-training/blob/main/export_onnx.py , https://github.com/lars76/swift-f0/blob/main/swift_f0/core.py

**Streaming**
- A frame is final once 10 later frames exist. The README states this as 176 ms of lookahead.
- Recomputing a frame needs 11 earlier frames of context.
- Throughput: 20 ms chunks run at about 16x real time and 100 ms chunks at about 60x.
- https://github.com/lars76/swift-f0 (README)

**Weights and files**
- `swift_f0/model.onnx`: 135,090 bytes, ONNX opset 18.
  - Inputs: `audio` [1, samples] float32, plus scalars `fmin` and `fmax`.
  - Outputs: `pitch` (float64 Hz) and `confidence` (float32).
  - https://github.com/lars76/swift-f0/tree/main/swift_f0
- PyTorch weights: `runs/seed1/weights.pt` (85,120 bytes). The repo also holds `model.onnx`, `export.json` (with sha256 hashes) and `train_log.jsonl`. https://github.com/lars76/swift-f0-training/tree/main/runs/seed1
- **Licence:** both repos are MIT, including the shipped weights. https://github.com/lars76/swift-f0/blob/main/LICENSE
- **Caveat on training data**
  - SwiftF0 0.3 was trained on MDB-stem-synth 0.35, NSynth 0.15, and PTDB, MOCHA and CMU Arctic at 0.1667 each. https://github.com/lars76/swift-f0-training/blob/main/config.py
  - It used the prepared Hugging Face dataset, which is "CC BY-NC-SA 4.0, research use". MDB-stem-synth on its own is CC BY-NC 4.0.
  - The MIT weight licence is what the author grants, but some of the training data is NC. This is a provenance point for our legal review, not a licence conflict in the code.

**Accuracy and speed (pitch-benchmark v2.1, 10 corpora, 8 degraded conditions, F1@50c)**
- Source: https://github.com/lars76/pitch-benchmark/blob/main/BENCHMARK.md (MIT; the eval data is CC BY-NC-SA)
- Overall F1: SwiftF0 0.781, RMVPE 0.768, FCPE 0.728, CREPE 0.689, PESTO 0.680, pYIN 0.506.
- **Vocadito (singing):** SwiftF0 0.847, RMVPE 0.862, FCPE 0.786, TorchCREPE 0.789, PESTO 0.759, pYIN 0.653.
- Bach10-synth: SwiftF0 0.905, RMVPE 0.841.
- URMP: SwiftF0 0.838, RMVPE 0.689.
- Clean condition, averaged over corpora: SwiftF0 0.949, RMVPE 0.943, FCPE 0.935, CREPE 0.914, PESTO 0.868.
- Fine accuracy (share of frames within 10 cents): SwiftF0 67.7 %, RMVPE 68.5 %, CREPE 63.9 %, PESTO 38.3 %. Octave-up errors: SwiftF0 0.34 %, PESTO 3.39 %.
- **Speed on one core of a Ryzen 9 8945HS:** SwiftF0 **179.6x real time**, PESTO 20x, FCPE 27.8x, RMVPE 13.6x, CREPE 0.4x.
- The benchmark does not include MIR-1K or MDB as test sets. Vocadito is the only singing test set.

**SwiftF0 note segmentation, `segment_notes` (0.3.0)**
- It is an exact dynamic program over notes and gaps. Each note has one pitch μ, chosen from the observed pitches rounded to 1 cent.
- Cost: J = Σ_notes [β + Σ_frames (c·min(|m−μ|, 2 st) − ln(c/(1−c)) + quiet_dB)].
  - c is the frame confidence, clipped to [0.01, 0.99] in the log term.
  - quiet_dB is how far the frame sits more than 3 dB below the loudest frames within 64 ms on both sides. This is what splits repeated notes.
- β = pitch_hold_ms / 16 ms, with a default of 80 ms.
- Cost: O(T·|μ|). One hour of audio takes about 3.5 s.
- It is offline, or sliding-window when streaming; notes near the window edges can still change.
- https://github.com/lars76/swift-f0/blob/main/swift_f0/music.py

## 1B. SwiftF0 0.1.x (paper), for reference only

https://arxiv.org/html/2508.18440

- Input: 16 kHz, STFT 1024 Hann, hop 256.
- Uses linear bins k = 3..134 (132 bins, 46.875 to 2093.75 Hz), with log(X + 1e-8).
- Five Conv2d 5x5 layers with 8, 16, 32, 64 and 1 channels, each with BatchNorm and ReLU.
- A 1D conv maps the 132 linear bins to 200 log bins (about 33.1 cents per bin).
- Decoding: argmax, then a local weighted average over ±9 bins. Confidence is the softmax mass in that window, with a threshold of about 0.9.
- 95,842 parameters.
- CPU: 132.6 ms per 5 s of audio, 42x faster than CREPE (hardware not specified).
- Results averaged over Bach10-synth, Vocadito and SpeechSynth:
  - Clean: HM 94.07, RPA 90.07.
  - 10 dB SNR: RPA 89.90, against 72.27 for CREPE.

---

## 2. PESTO v2 (real-time): exact architecture, from source

Sources: https://github.com/SonyCSLParis/pesto (master, pushed 2025-10-15, **LGPL-3.0**), the PyPI package `pesto-pitch` 2.0.1 ( https://pypi.org/pypi/pesto-pitch/json ), and the paper https://arxiv.org/html/2508.01488 .

**Checkpoints (inside the pip package, `pesto/weights/`)**
- `mir-1k_g7.ckpt`: 534,664 bytes. This is the v2 model (γ = 7, about 130k parameters) and the default `model_name`.
- `mir-1k.ckpt`: 123,538 bytes. This is the v1 model (under 30k parameters).
- Both are covered by the repo's LGPL-3.0 licence. `pyproject.toml` ships them as package data.
- Both were trained on MIR-1K only.
- https://github.com/SonyCSLParis/pesto/tree/master/pesto/weights , https://github.com/SonyCSLParis/pesto/blob/master/pyproject.toml

**Hyperparameters**
- The checkpoint stores `hparams`, `hcqt_params` and `state_dict`. `loader.py` builds the model from them. https://github.com/SonyCSLParis/pesto/blob/master/pesto/loader.py
- I could not read the v2 checkpoint because no models could be downloaded. The values below combine the paper, `pesto/config.py`, the pesto-full Hydra configs and a parameter-count check.
- **At implementation time, confirm by printing `ckpt["hcqt_params"]` and `ckpt["hparams"]`.**

**Front end: a VQT (nnAudio-style time-domain kernels, implemented as a Conv1d)**
- Source: https://github.com/SonyCSLParis/pesto/blob/master/pesto/utils/hcqt.py
- Harmonics: [1], so only one CQT.
  - From the pesto-full data config: https://github.com/SonyCSLParis/pesto-full/blob/master/configs/data/default.yaml . Unverified for g7.
- bins_per_semitone B = 3, so 36 bins per octave.
- fmin = 27.5 Hz (A0), adjusted by `center_bins`: 27.5 / 2^((B−1)/(24B)) = **26.976 Hz**. Derived from hcqt.py.
  - `config.py` uses a different exponent, /(12B), but `HarmonicCQT` applies the /(24B) form.
- n_bins = 99·B − 1 = **296** in the pesto-full config. The paper says F = 99B = 297. The top bin is about 7.9 kHz, so 16 kHz is the design sample rate.
- **γ = 7** (VQT).
- Q = 1/(2^(1/36) − 1) = 51.44.
- Kernel length l_k = ceil(Q·fs / (f_k + γ/α)), where α = 2^(1/36) − 1 and γ/α = 360.06 Hz.
- Kernel width = next power of 2 above max l_k:
  - 4096 at 16 kHz (max l = 2127)
  - 8192 at 44.1 or 48 kHz (max l = 5861 or 6380)
  - Derived. The paper states 8192 samples (171 ms) at 48 kHz.
- Kernel shape: Hann (scipy, periodic) × e^{j2πf n/fs} / l, then L1-normalised, centred in the fftLen frame. The output is multiplied by sqrt(l_k), which is the "librosa" normalisation.
- Hop = round(step_ms·fs/1000). The default step is 10 ms; MIR-1K training used 20 ms.
- Log magnitude: 20·log10(max(|X|, eps_f32)).
- **Crop:** bins [16 : −16] (max_steps = 3·11//2 = 16) leave **264 = 88·B** bins. The paper says F' = F − 2·16. https://github.com/SonyCSLParis/pesto/blob/master/pesto/utils/crop_cqt.py , https://github.com/SonyCSLParis/pesto-full/blob/master/configs/model/default.yaml

**Streaming VQT**
- Uses `CachedConv1d` with a left cache of (kernel_width − hop − mirrored) samples.
- `mirror` m sets mirrored = int(m·(kernel_width − hop)/2), and those samples are padded on the right.
  - The code's default `mirror_fn` is **zeros**. The paper describes "refilling".
- Lag:
  - Without mirroring: w/(2fs) + τ (about 85 ms at 48 kHz).
  - With full mirroring (m = 0.5 in the paper): h/(2fs) + τ.
  - The ONNX export uses `mirror=1.0`.
- https://github.com/SonyCSLParis/pesto/blob/master/pesto/utils/cached_conv.py , https://github.com/SonyCSLParis/pesto/blob/master/realtime/export_onnx.py , https://arxiv.org/html/2508.01488
- Effect on accuracy: MIR-1K RPA goes from 97.7 with no refilling to 97.4 with full refilling (paper).

**Encoder (`Resnet1d`), operating per frame (time is the batch dimension; no temporal context)**
- Source: https://github.com/SonyCSLParis/pesto/blob/master/pesto/model.py
1. LayerNorm over [1, 264], with affine parameters.
2. conv1: Conv1d 1->40, k = **39** (= 13B, per the paper), padding 19. Then LeakyReLU(0.3). Dropout is inactive at inference.
3. Prefilter layers: Conv1d 40->40, k = 39, padding 19, LeakyReLU(0.3), with a **residual** connection (x = f(x) + x). The count is n_prefilt_layers − 1.
4. 1x1 Conv1d chain 40->30->30->10->3, each followed by LeakyReLU(0.3). Channel counts come from `config.py` and the pesto-full model config.
5. Flatten to 3·264 = 792. Channel-major order is implied by PyTorch's `Flatten`.
6. **ToeplitzLinear:** a Conv1d with 1 input channel, 1 output channel, kernel 792 + 384 − 1 = **1175**, padding 383, no bias. This gives 384 outputs (= 128·B).
7. Softmax over the 384 outputs.

- **Inferred** v2 values: prefilter kernel 39 and n_prefilt_layers = 3 (conv1 plus 2 residual layers). These give **130,686 encoder parameters**, plus 113 in the confidence head, for **about 130.8k** in total. That matches the paper's "~130k" and the checkpoint size (534,664 bytes ≈ 130.8k float32 values plus overhead).
  - With n_prefilt_layers = 2, the total would be 68k.
  - The v1 configuration (k = 15, n_prefilt_layers = 2) gives about 28.9k, which matches "<30k" and the 123 KB checkpoint.
  - The paper says "seven 1D convolutions, three with skip connections". Treat the exact layer split as **unverified** until the checkpoint is read.

**Output decoding**
- First, roll the activations by −round(shift·B), where `shift` is a calibrated buffer stored in the checkpoint.
- Bin i corresponds to pitch i/B in MIDI semitones, over 0..127.67.
- **ALWA** (the default): take the argmax a, then the window a−(B−1)..a+(B−1), which is **±2 bins**. Pitch = Σ p_i·(i/B) / Σ p_i.
  - The code's window is `arange(1, 2B) − B`. https://github.com/SonyCSLParis/pesto/blob/master/pesto/utils/reduce_activations.py
- Hz = 440·2^((midi − 69)/12).

**Confidence head (`ConfidenceClassifier`, added in v2.0.0)**
1. energy = 10^(dB/10), the power spectrum of the **uncropped** CQT.
2. flatness = geometric mean / arithmetic mean of the energy.
3. Conv1d 1->1, k = 39, stride 3, then ReLU.
4. Concatenate the flatness value.
5. Linear(72 -> 1), then sigmoid.

- `Linear(72)` implies 71 conv outputs, which means about 249–251 input bins. That does not match 296.
- **Unverified / inconsistent:** check the checkpoint's `hcqt_params` (n_bins or fmax) before hand-porting.
- Volume = Σ energy.
- https://github.com/SonyCSLParis/pesto/blob/master/pesto/model.py , https://github.com/SonyCSLParis/pesto/blob/master/CHANGELOG.md

**Speed**
- README: ONNX inference takes about **0.7 ± 0.03 ms per chunk** (stateless graph with an explicit cache input/output; example file `mir-1k_g7_44100_1024.onnx`, i.e. 1024-sample hop at 44.1 kHz). https://github.com/SonyCSLParis/pesto
- Paper: CPU real-time factor 0.0354 (5 s of audio at 16 kHz with a 10 ms hop), against 0.1706 for PENN. https://arxiv.org/html/2508.01488
- Paper latency claims: under 10 ms (abstract) and under 5 ms (conclusion).

**Accuracy (paper, RPA/RCA %)**
- Trained on MIR-1K: MIR-1K 97.7/98.0, MDB-stem-synth 94.8/95.9, PTDB 87.7/90.3.
- Trained on all three: 95.6/96.7, 97.1/97.3, 88.5/90.0.
- CREPE (22.2M parameters): 97.5/98.0, 97.3/97.4, 87.1/89.9.
- Noise: MIR-1K at 0 dB SNR (with music augmentation) is about 79–83 RPA, against 85.8 for CREPE. https://arxiv.org/html/2508.01488

---

## 3. Other work, 2021–2026 (not in the earlier list)

| Model | Year / venue | Params | Singing accuracy | Latency / speed | Code licence | Weights licence |
|---|---|---|---|---|---|---|
| **libopus PitchDNN** (Subramani, Valin et al., "Noise-robust DSP-assisted neural pitch estimation with very low complexity") https://arxiv.org/abs/2309.14507 | ICASSP 2024 | 47k (IF features), 55k (xcorr), **69k (joint)** | Speech only. PTDB RCA: 92.02 (joint) vs 92.31 for CREPE | **10 ms algorithmic delay, causal GRU**, 0.059 GFLOPS vs 282 for CREPE | C code in libopus `dnn/pitchdnn.c` https://github.com/xiph/opus/blob/main/dnn/pitchdnn.c , BSD-style (GitHub reports NOASSERTION) | Fetched by `dnn/download_model.sh` (hash in `autogen.sh`). Licence of the weight tarball **unverified** |
| DeepF0 (Singh, Wang, Qiu) https://arxiv.org/abs/2102.06306 | ICASSP 2021 | 5M (as quoted in the HarmoF0 paper) | MIR-1K RPA 97.82, MDB 98.38, PTDB 93.14 (HarmoF0 Table 2) | Dilated TCN, kernel 64, dilations 1–16 | No official code found (unverified) | n/a |
| HarmoF0 (known; numbers added) https://arxiv.org/abs/2205.01019 | ICASSP 2022 | 0.377M | MIR-1K 98.34/98.46, MDB 98.40/98.46, PTDB 93.56/94.59 (RPA/RCA) | 4.1x real time on one core (pitch-benchmark) | see earlier pass | |
| Deep Salience / HCQT (Bittner) https://github.com/rabitt/ismir2017-deepsalience | ISMIR 2017 | n/a | melody / multi-f0 | offline | MIT | in repo, MIT (unverified) |
| DJCM (joint separation + vocal pitch) https://arxiv.org/abs/2401.03856 | ICASSP 2024 | unverified | +2.86 % OA over prior work on polyphonic vocals | offline (separator front end) | Apache-2.0 https://github.com/Dream-High/DJCM | unverified |
| MAJL (model-agnostic joint separation + pitch) https://arxiv.org/pdf/2501.03689 | 2025 | n/a | polyphonic vocals | offline | unverified | unverified |
| SLASH (self-supervised, DSP prior) https://www.isca-archive.org/interspeech_2025/terashima25_interspeech.pdf | Interspeech 2025 | unverified | speech | unverified | unverified | unverified |
| Voting-based ensemble with alignment (Koguchi, Koriyama) https://arxiv.org/abs/2602.01727 | ICASSP 2026 | ensemble | speech, singing and music (no numbers in abstract) | costs as much as the sum of its member estimators | none linked | n/a |
| Wave-U-Net fundamental-waveform IF pitch (Koguchi, Koriyama) https://arxiv.org/abs/2606.14324 | Interspeech 2026 | unverified | claims gains on singing and degraded speech | unverified | none linked | n/a |
| Low-rank FrCN on edge devices (Bitra, Beigi) https://arxiv.org/abs/2609.23340 | tech report, submitted to ICASSP 2027 | **11,397** (down from 17,787) | MIR-1K RPA50 about 93 | 83 kB C kernel, 3.8x faster than ONNX Runtime | none linked | n/a |
| Relative-interval pitch smoothing (Yu, Peng, Su, Fazekas) https://arxiv.org/abs/2609.39852 | submitted to ICASSP 2027 | post-processing (VQT cross-correlation + LP) | claims to match or beat Viterbi | cost similar to Viterbi | none linked | n/a |

- **Clearest new candidate:** libopus PitchDNN. It is causal, has a 10 ms delay, about 69k parameters, and production C code under a BSD-style licence.
  - Its output is 180 bins at 1/60 octave per bin, decoded with a ±2-bin softmax (`pitchdnn.c`), so it covers 3 octaves. The exact Hz range is unverified.
  - It was trained on speech only, with CREPE pseudo-labels, so it is **not tuned for singing** above roughly 500 Hz (unverified).
- **Searched for, nothing found:** "TinyF0" and "NeuralF0". Music2Latent is not a pitch tracker. I found no Meta or Google f0 model newer than SPICE.

## 4. Neural voicing and note segmentation for singing

| System | Type | Online? | Code licence | Weights licence |
|---|---|---|---|---|
| SwiftF0 `segment_notes` | exact DP on f0 + confidence + loudness (section 1A) | sliding window, ≥176 ms lag plus note settling | MIT | none needed |
| SOME (openvpi) https://github.com/openvpi/SOME | neural MIDI extractor; 9x real time on an i5-12400 | offline | MIT | **CC BY-NC-SA 4.0**: v1.0.0-baseline release, 435 MB zip https://github.com/openvpi/SOME/releases |
| **GAME** (openvpi, 2026; successor to SOME) https://github.com/openvpi/GAME | D3PM generative boundary model plus note pitches. small 12M, medium 50M, large 100M; ONNX opset 17 available | offline | MIT | **CC BY-NC-SA 4.0**; trained on about 32 h of private data https://github.com/openvpi/GAME/releases/tag/v1.0.0 |
| ROSVOT https://github.com/RickyL-2000/ROSVOT | neural note transcription | offline | MIT | checkpoints on Google Drive, trained on **M4Singer (CC BY-NC-SA)**; no weight licence stated |
| STARS (2025) https://arxiv.org/abs/2507.06670 , https://github.com/gwx314/STARS | transcription, alignment and technique labels (builds on ROSVOT, uses RMVPE) | offline | MIT | HF `verstar/STARS`, no licence tag (unverified) |
| MusicYOLO https://github.com/xk-wang/MusicYOLO | YOLOX note boxes on a spectrogram | offline | Apache-2.0 | unverified |
| CREPE Notes (Riley & Dixon, SMC 2023) https://pypi.org/project/crepe-notes/ | post-processing of CREPE f0 + confidence (with madmom onsets) | offline | MIT, but madmom restricts commercial use | n/a |
| pYIN note HMM (Tony) | HMM | online with a short delay is possible | GPL (see earlier pass) | n/a |

- No neural note segmenter here has permissively licensed singing weights.
- For our device, the realistic route is an f0 model plus a DSP or DP note layer (as in SwiftF0 `segment_notes`), or our own HMM.

## 5. Singing-voice accuracy: comparison tables

**A. FCPE paper, clean RPA %** https://arxiv.org/html/2509.15140
- MIR-1K is in the training data of RMVPE, CREPE and PESTO.

| Method | MIR-1K | THCHS30-Synth | Vocadito | TONAS |
|---|---|---|---|---|
| FCPE (10.64M) | 96.79 | 97.56 | 95.80 | 96.03 |
| RMVPE (90.42M) | 97.77 | 96.37 | 95.83 | 95.64 |
| CREPE (22.24M) | 97.90 | 89.67 | **97.35** | 95.20 |
| PESTO (0.13M) | **98.47** | 89.72 | 95.50 | 91.30 |
| Harvest | 95.11 | 87.93 | 94.17 | 93.98 |

**B. FCPE paper, MIR-1K with white noise, RPA %** (clean / 20 / 0 / −20 dB)

| Method | Clean | 20 dB | 0 dB | −20 dB |
|---|---|---|---|---|
| FCPE | 96.79 | 97.06 | 97.09 | 29.75 |
| RMVPE | 97.77 | 97.57 | 97.39 | 43.63 |
| CREPE | 97.90 | 97.89 | 94.07 | 1.09 |
| PESTO | 98.47 | 98.38 | 95.48 | 17.78 |
| Harvest | 95.11 | 95.03 | 62.02 | 0.17 |

- FCPE GPU speed (RTX 4090): FCPE RTF 0.0062 at 1.06 GFLOPS, PESTO 0.0164 at 2.82 GFLOPS, RMVPE 0.0329 at 4.91 GFLOPS, CREPE 0.4775 at 141 GFLOPS.

**C. HarmoF0 paper, clean RPA/RCA %** https://arxiv.org/abs/2205.01019

| Method | MIR-1K | MDB-stem-synth | PTDB-TUG |
|---|---|---|---|
| pYIN | 90.47/91.06 | 90.12/90.71 | 50.51/51.30 |
| SWIPE | 96.36/96.73 | 92.50/93.34 | 67.45/69.50 |
| CREPE | 96.41/96.72 | 96.34/96.74 | 81.44/84.26 |
| DeepF0 | 97.82/98.28 | 98.38/98.44 | 93.14/93.47 |
| HarmoF0 | 98.34/98.46 | 98.40/98.46 | 93.56/94.59 |

**D. PESTO v2 paper:** see section 2. **E. pitch-benchmark (F1, degraded audio, includes Vocadito):** see section 1A.

- **Takeaways**
  - On clean singing, every modern model scores 95–98 % RPA. The differences that matter are noise and reverb robustness, fine (<10 cent) accuracy, octave errors, and CPU cost.
  - On those measures, SwiftF0 0.3 and RMVPE lead, and SwiftF0 is about 13x cheaper than RMVPE.
- **No source reported VDE for these singing sets.**

## 6. Singing (and f0) datasets usable for evaluation

- None of these get bundled into an AGPL repo unless they are CC BY or ODbL.
- NC datasets are fine for private evaluation but cannot ship as test fixtures.

| Dataset | f0 GT | Licence | Size | URL | Bundle with AGPL? |
|---|---|---|---|---|---|
| **Vocadito** | yes (f0, notes, lyrics) | **CC BY 4.0** | 58.5 MB zip | https://zenodo.org/records/5578807 | **yes** (attribution) |
| NSynth | per-note pitch label only, no f0 contour | **CC BY 4.0** | 305,979 notes; size unverified | https://magenta.tensorflow.org/datasets/nsynth | yes |
| PTDB-TUG (speech) | yes (laryngograph-derived) | **ODbL 1.0 / DbCL 1.0** | 20 speakers, 4,720 sentences, 48 kHz | https://www.spsc.tugraz.at/databases-and-tools/ptdb-tug-pitch-tracking-database-from-graz-university-of-technology.html | yes (share-alike on the database) |
| VocalSet | **no f0 GT** | CC BY 4.0 | 8.07 GB | https://zenodo.org/records/1442513 | yes; could be analysed and resynthesised to get exact f0 GT, as MDB-stem-synth was made |
| MDB-stem-synth | yes (exact, resynthesised) | CC BY-NC 4.0 | 1.85 GB | https://zenodo.org/records/1481172 | no (NC) |
| MDB-melody-synth | yes | CC BY-NC 4.0 | 2.23 GB | https://zenodo.org/records/1481168 | no |
| Bach10-mf0-synth | yes (exact) | CC BY-NC 4.0 | 127 MB | https://zenodo.org/records/1481156 | no |
| Choral Singing Dataset | yes (per-singer f0) | CC BY-NC 4.0 | 1.07 GB | https://zenodo.org/records/2649950 | no |
| ESMUC Choir Dataset | yes (unverified) | CC BY-NC 4.0 | 2.34 GB | https://zenodo.org/records/5848990 | no |
| Dagstuhl ChoirSet | yes (f0 from larynx and headset mics) | CC BY-NC-SA 4.0 | 5.13 GB | https://zenodo.org/records/3897182 | no |
| Cantoría | yes | CC BY-NC 4.0 | 863 MB | https://zenodo.org/records/5878677 | no |
| Choral pitch-content annotations (Rosenzweig et al.?) | annotations (unverified) | CC BY 4.0 | 53.7 MB | https://zenodo.org/records/6389643 | yes, if the audio is separate (unverified) |
| Erkomaishvili (Georgian vocal) | yes (f0) | other-NC | 1.06 GB | https://zenodo.org/records/6900514 | no |
| KEELE + MOCHA-TIMIT bundle (speech) | laryngograph | other-NC | 15.8 GB bundle | https://zenodo.org/records/3921794 | no |
| MIR-1K | yes (semitone f0, 1,000 clips) | **no licence stated**; the Zenodo record is restricted | unverified | https://zenodo.org/records/3532216 , http://mirlab.org/dataset/public/MIR-1K.zip | no (unclear) |
| M4Singer | notes, no f0 | CC BY-NC-SA 4.0 | unverified | https://github.com/M4Singer/M4Singer/blob/master/dataset_license.md | no |
| GTSinger | notes and techniques | CC BY-NC-SA 4.0 | 80.59 h singing | https://github.com/AaronZ345/GTSinger | no |
| Opencpop | notes, no f0 | **CC BY-NC-ND 4.0** | 5.2 h | https://wenet-e2e.github.io/opencpop/liscense/ | no |
| NUS-48E | phonemes, no f0 (unverified) | research-only (unverified) | unverified | (smcnus page returned 404) | no |
| pitch-benchmark prepared set | consensus f0 | CC BY-NC-SA 4.0 | train 4.7 GB | https://huggingface.co/datasets/lars1234/pitch-benchmark | no |

- **Bottom line:** Vocadito is the only permissive *singing* set with real f0 ground truth.
- To get a shippable singing evaluation set, analyse and resynthesise CC BY VocalSet (or our own recordings) with WORLD or a harmonic synth, so the f0 ground truth is exact.
