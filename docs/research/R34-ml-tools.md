# R34: On-Device ML Tools — Architecture, Model Catalog, Runtimes & Build Spec

Thread R34 · 2026-12-18 · pure research & engineering spec (no code modified, no models downloaded) · prepared for both **Antigravity** and **Claude** to build upon · follows [R21](R21-pitch-ml.md), [R30](R30-open-source-daws.md), [R31](R31-distribution-lyrics-pages.md), [R33](R33-sota-oss-specs-and-reuse.md) · binding decisions: `D4`, `D22`, `D42`, `D82`–`D88`, `D182` (*all AI models ship inside the app — offline from first launch, nothing fetched on first use*), `D183`.

---

## 1. Executive Summary & Hard Engineering Constraints

1. **Two-tier inference architecture** (grounded in R21 benchmarks and 3DAW's cross-target build graph):
   - **Tier 1 — Hand-written Zig SIMD in `src/dsp/`** (proven by `src/dsp/swiftf0.zig` at 115 µs/hop = 0.72% of one M3 core): for tiny models (≤ ~10 MB) that may run realtime or in the **WASM web build** (`src/web/` compiles `src/dsp/` directly to `wasm32-wasi`).
   - **Tier 2 — Dedicated `src/ml/` module (`ONNX Runtime C API`, MIT, `dlopen`'d `libonnxruntime.dylib`)**: for heavy offline models (Demucs, Qwen3-ForcedAligner, Beat This!, optional Whisper). **Must live outside `src/dsp/`** (with `unavailable.zig` stub for WASM/cross-targets, mirroring `src/plugins/` & `src/collab/`), and **must never run on the audio thread** (`zig build test-rt` enforces zero alloc/lock/syscall).
2. **Critical `D182` bundle-size discovery (`src/app/update.zig:31`):**
   - `update.zig` enforces a hard **`pub const max_zip_bytes: u64 = 1 << 30;` (1 GiB)** self-updater cap, and GitHub Releases caps single assets at 2 GiB.
   - Shipping unquantized FP32 models (`htdemucs_ft` 1.26 GB + `Qwen3-ForcedAligner` 1.2 GB) would blow past both limits.
   - **Solution:** Target quantized/compact checkpoints (**~500–650 MB total compressed models**) so the entire `3DAW-<version>.zip` stays **under 1 GiB** (or explicitly raise `max_zip_bytes` if the owner chooses larger weights — flagged in §7).
3. **Critical resource-path gap (`src/app/main.zig:171`):**
   - `main.zig` resolves `root = resourcesRoot(...)` (`3DAW.app/Contents/Resources` when packaged, `.` in dev) for UI tokens/assets, **but does not pass `root` into `App.Options`**. Adding `resources_dir: ?[]const u8 = null` to `App.Options` is a prerequisite so headless/MCP and ML workers locate `Contents/Resources/models/<id>/`.
4. **Zero-race execution via existing `App.Long` + `mcp.Job.isLong()`:**
   - All heavy ML tools plug into `App.long` / `App.long_queue` (`src/app/app.zig`), sharing one worker queue with export/open/save so `MediaStore` never frees out from under a worker, `status_get.job` reports progress, `job_cancel` cancels cleanly, UI and MCP share one path (`startUiLong`), and results commit as one undoable `core.Command` batch + `addMediaWav` + `shareMediaPub` (Loro CRDT + iroh sync intact).

---

## 2. Model & Tool Evaluation Matrix (Size, M1/Apple Silicon Speed, Licence, Runtime)

All weights checked against **AGPL-3.0-or-later (`D4`/`D42`)** and **`D86`/`D182`/`D183`**. **CC-BY-NC weights are excluded** (blocks Meta `MMS_FA`, FCPE paper weights, openvpi NSF-HiFiGAN, SOME/ROSVOT).

| Tool | Model / Algorithm | Licence (Code / Weights) | Uncompressed → Shipped Target Size | Apple Silicon (M1/M3) Speed & RAM | Runtime Tier | Status / Build Priority |
|---|---|---|---|---|---|---|
| **1. Pitch Detection** | **SwiftF0 0.3.0** | MIT / MIT *(D86 NC-data caveat noted)* | 101 KiB (`swiftf0.bin`, `@embedFile`) | **115 µs / 16 ms hop** (~180× RT), ~900 KiB RAM | **Tier 1** (Zig SIMD in `src/dsp/swiftf0.zig`) | **SHIPPED** (`Tune` Mix/Graph mode + `calib` teacher) |
| **2. Loop Tempo Detect** | **Audacity MIR `loop-tempo-estimator`** | GPL-2.0-or-later / none (DSP) | **0 MB** | < 10 ms per loop, negligible RAM | **Tier 0** (C++ shim `D39` or Zig port, see [R35](R35-engine-and-oss-reuse-specs.md)) | **Phase 1** (fastest win; zero bundle bloat) |
| **3. Mastering & Resonance Helpers** | **Matchering** + **Auto-EQ** (openDAW) + **Spectral Compressor** (nih-plug) | GPL-3 / AGPL-3 / GPL-3 (0 MB weights) | **0 MB** | Matchering ~1–3 s/song; Auto-EQ < 0.2 s; Spectral Comp RT-capable | **Tier 0** (Pure Zig in `src/dsp/`, see [R35](R35-engine-and-oss-reuse-specs.md)) | **Phase 1** (zero bundle bloat, works on WASM too) |
| **4. Audio-to-MIDI** | **Spotify Basic Pitch** (`nmp.onnx` / CoreML) | **Apache-2.0** / **Apache-2.0** | ~3–5 MB FP32 → **~1.5–2.5 MB FP16** (or ~230 KB–1.5 MB stripped) | **~0.5–2 s** for 3-min track on M1; < 60 MB RAM | **Tier 1 (Zig port in `src/dsp/`)** *or* Tier 2 ONNX first | **Phase 2** (tiny CNN; pure Zig port runs in WASM too) |
| **5. Full-Song Beat / Tempo / Downbeat** | **CPJKU `Beat This!`** (`small0` or `final0`) | **MIT** / **MIT** | `small0`: **8.1 MB** FP32 → **~4 MB FP16** (`final0`: 78 MB → ~39 MB FP16) | ~1–4 s for 3-min track on M1 (ONNX/CoreML EP); ~150 MB RAM | **Tier 2** (`src/ml/` ONNX + CoreML EP) | **Phase 3** (feeds R35 Tempo Map + warp grid) |
| **6. Stem Splitting (4-stem)** | **HTDemucs v4** (single `htdemucs` model, NOT 4-model `htdemucs_ft` bag) | **MIT** / **MIT** | ~160–316 MB FP32 → **~80–85 MB FP16** (or ~75 MB quantized) | M1 ONNX CPU: ~0.6–1.2× RT (2–4 min/song); ONNX **CoreML EP**: **~3–8× RT** (~25–60 s/song) after cached compile; ~600 MB–1.2 GB peak RAM | **Tier 2** (`src/ml/` ONNX + CoreML EP) | **Phase 4** (core creative feature + feeds Lyric Alignment vocal stem) |
| **7. Lyric Forced Alignment** | **Qwen3-ForcedAligner-0.6B** *(primary)* | **Apache-2.0** / **Apache-2.0** | ~1.2 GB FP16 → **~350–450 MB INT4/Q4** (or ~600 MB INT8) | M1: ~5–20 s for 3-min vocal stem; ~1.0–1.5 GB peak RAM | **Tier 2** (`src/ml/` ONNX or `ggml`/CoreML — verify in spike) | **Phase 5** (pairs with R31 Lyrics Page; **needs M1 accuracy + quant spike first**) |
| *(Alt / Rejected)* | Meta `MMS_FA` (`wav2vec2-300m`) | CC-BY-NC 4.0 weights | ~340 MB INT8 ONNX | Fast on M1 ANE/CPU | Blocked | **REJECTED** (non-commercial weights violate AGPL-3 ecosystem hygiene) |
| *(Optional Draft)* | **Whisper `base` / `small` (Q5)** | **MIT** / **MIT** | ~55 MB (`base` Q5) / ~180 MB (`small` Q5) | ~5–15 s on M1 | Tier 2 (only if user wants auto-transcribe draft) | **Deferred** (R31: tap-sync + forced aligner first; never auto-submit draft lyrics) |

### Bundle Size Accounting (`D182`)

| Component | Shipped Size (Compressed) | Notes |
|---|---:|---|
| Current `3DAW.app` (binary + Dawn + JUCE shim + fonts) | ~60–90 MB | Baseline |
| `libonnxruntime.dylib` (macOS arm64, CoreML + CPU EPs, stripped) | ~15–25 MB | MIT; installed in `Contents/MacOS/` |
| `Basic Pitch` (FP16) | ~2 MB | Apache-2.0 |
| `Beat This! small0` (FP16) | ~4 MB | MIT |
| `htdemucs` v4 single 4-stem (FP16) | ~85 MB | MIT |
| `Qwen3-ForcedAligner-0.6B` (Q4/INT4 quantized) | ~360–420 MB | Apache-2.0 *(confirm accuracy in spike; INT8 would be ~600 MB)* |
| **Total `3DAW-<version>.zip` (all 5 ML models bundled)** | **~530–630 MB** | **Fits comfortably under `update.zig`'s 1 GiB (`1 << 30`) cap!** |

---

## 3. Runtime Selection: Native Zig vs. ONNX Runtime C API vs. CoreML vs. MLX / ggml

| Runtime | Licence | Binary Size | Cross-Platform (macOS/Linux/Win/WASM) | Apple Silicon Speed (ANE/GPU) | RT-Safe? | Verdict for 3DAW |
|---|---|---|---|---|---|---|
| **Hand-written Zig SIMD (`src/dsp/`)** | Our code (AGPL-3+) | ~10–50 KB | **All 4** (incl. WASM SIMD128) | CPU NEON (fast for ≤1M params) | **Yes** | **Use for tiny models** (`SwiftF0`, `Basic Pitch`, optionally `Beat This! small0`) |
| **ONNX Runtime C API (`libonnxruntime`)** | **MIT** | ~15–25 MB `.dylib` | macOS + Linux + Windows (stub on WASM) | **CoreML EP** → ANE/GPU + CPU fallback | **No** (allocs/locks — worker thread only!) | **Primary Tier-2 runtime** (`src/ml/`). Single unified C API (`onnxruntime_c_api.h`) across Demucs, Beat This!, Basic Pitch, and ONNX aligners |
| **Apple CoreML direct (`CoreML.framework`)** | OS framework | 0 MB | **macOS only** | Best ANE/GPU; precompiled `.mlmodelc` has 0 s compile lag | No (queued ANE) | **Use indirectly via ORT CoreML EP** (persistent cache in `~/Library/Caches/3DAW/ort-coreml/` avoids the 30–60 s cold-compile penalty). Direct `.mlmodelc` fallback only if a model hits unsupported ORT-CoreML ops |
| **Apple BNNSGraph (`Accelerate`)** | OS framework | 0 MB | **macOS only** | Fast CPU/AMX | **Yes** (R21 DAFx26) | Reserve for future medium RT models (~100k–1M params); not needed for offline R34 tools |
| **Apple MLX** | MIT | Heavy C++/Metal | **macOS arm64 only** | Fastest for Demucs & LLMs on M-series | No | Avoid as primary runtime (breaks Linux/Windows `D66`); keep as optional benchmark comparison in experiments |
| **`ggml` / `llama.cpp`** | MIT | ~3–5 MB | macOS (Metal) + Linux + Windows | Very fast for Q4 Transformer/LLM models | No | **Strong secondary option ONLY if** `Qwen3-ForcedAligner-0.6B` Q4 fails to export cleanly to ONNX (non-standard LLM attention/timestamp ops) |

### CoreML EP Cold-Compile Mitigation (Mandatory!)
ONNX Runtime's CoreML Execution Provider compiles subgraphs on first run (30–60 s on M1 for `htdemucs`). In `src/ml/ort.zig`:
- Pass `ModelCacheDirectory = ~/Library/Caches/3DAW/ort-coreml/<model_sha256_prefix>/` via CoreML EP options (`OrtSessionOptionsAppendExecutionProvider_CoreML` / V2 provider options).
- Never write caches inside `3DAW.app/Contents/Resources/` (read-only sealed by `codesign --verify --deep --strict`).
- Set `MLComputeUnits = ALL` (CPU + GPU + ANE) with automatic graceful fallback to CPU EP if CoreML fails on a subgraph.

---

## 4. Build-Ready Module Architecture (`src/ml/`)

Follows `src/plugins/build_part.zig` (Pattern B: `dlopen` dylib) and `src/collab/build_part.zig` (`unavailable.zig` stub on WASM/cross-targets) so **`zig build web` and `zig build ports` never break**.

### 4.1 Directory & File Layout
```
src/ml/
├── build_part.zig          # registers c.ml + zig build test-ml; detects deps via haveDeps()
├── fetch-deps.sh           # pinned SHA-256 fetcher for libonnxruntime + quantized models (git-ignored deps/)
├── root.zig                # public API: Runtime, ModelId, ModelStatus, stemSplit, audioToMidi, detectBeats, alignLyrics
├── ort.zig                 # C ABI bindings to onnxruntime_c_api.h loaded via platform/dl.zig
├── models.zig              # model manifest (id, filename, sha256, license, expected_bytes) + path resolver
├── demucs.zig              # STFT/ISTFT (reuses dsp/fft.zig) + chunked overlap-add (7.8 s chunks, 25% overlap) + ORT runner
├── basic_pitch.zig         # 22.05 kHz resample + CQT/frames + note/onset/contour decoding → core.Note[]
├── beat_this.zig           # mel spectrogram + Beat This! inference + peak-picking → beats/downbeats/BPM
├── aligner.zig             # 16 kHz resample + Qwen3-ForcedAligner inference + ±30 ms transient snap → LyricSpan[]
├── unavailable.zig         # clean stub (available = false, returns error.MlUnavailable) for WASM / cross-builds
└── deps/                   # GIT-IGNORED (symlinked in scripts/package.sh like src/plugins/deps)
    ├── libonnxruntime.dylib
    ├── include/onnxruntime_c_api.h
    └── models/
        ├── htdemucs_fp16.onnx
        ├── basic_pitch_fp16.onnx
        ├── beat_this_small0_fp16.onnx
        ├── qwen3_forced_aligner_q4.onnx  (or .gguf if spike picks ggml)
        └── LICENSES/                     (copied into 3DAW.app/Contents/Resources/licenses/)
```

### 4.2 Exact Build & Bundle Wiring Touchpoints
1. **`buildcfg/ctx.zig` & `build.zig`**: Add `ml: *std.Build.Module` to `Ctx`, insert `@import("src/ml/build_part.zig").add(b, &c);` right after `dsp` (and before `appcore`/`app`). **Do NOT import `c.ml` from `c.dsp` or `c.engine` or `c.web`**!
2. **`src/app/main.zig:171` & `src/app/app.zig`**: Add `resources_dir: ?[]const u8 = null` to `App.Options`, pass `root` from `main.zig`. `ml.models.resolve(resources_dir, id)` checks:
   1. `TDAW_MODELS_DIR` env override (tests/dev),
   2. `<resources_dir>/models/<filename>` (packaged `3DAW.app/Contents/Resources/models/`),
   3. `src/ml/deps/models/<filename>` (dev checkout).
3. **`scripts/bundle.sh` & `scripts/package.sh`**:
   - Symlink `src/ml/deps` into the clean package worktree (just like `src/ui/deps`, `src/plugins/deps`, `src/link/deps`).
   - Copy `libonnxruntime.dylib` into `3DAW.app/Contents/MacOS/` and codesign it inside-out before signing the `.app`.
   - Copy `src/ml/deps/models/*` into `3DAW.app/Contents/Resources/models/` and `LICENSES/*` into `3DAW.app/Contents/Resources/licenses/`.
   - Add SHA-256 verification step during packaging so corrupted weights can never ship.

### 4.3 `App.Long` Worker + MCP + Collab Contract
Every ML operation executes asynchronously on `App`'s `Long` worker thread (`src/app/app.zig:854-1060`) — **never synchronously on the UI thread** (unlike `tune_ctl.zig`) and **never on the audio thread**:

1. **New `mcp.Request` variants** (all returning `true` from `mcp.Job.isLong()` in `src/mcp/host.zig`):
   - `ml_status` (sync, non-long): reports `{ available, runtime, ep, models: [{ id, present, bytes, cached }] }`.
   - `ml_separate_stems { clip_id, stems?: ["vocals","drums","bass","other"], create_tracks?: bool }`
   - `ml_audio_to_midi { clip_id, target_track_id?: Id, onset_thresh?: f32, frame_thresh?: f32, min_note_ms?: f32 }`
   - `ml_detect_tempo { clip_id, apply_warp?: bool, apply_project_tempo?: bool }`
   - `ml_align_lyrics { clip_id, lyrics_text, use_stem_split?: bool }` *(once R31 Lyric track lands)*
2. **Progress & cancellation**:
   - Worker updates `l.render_progress.done` / `total` (e.g. per chunk for Demucs, per stage for aligner) and checks `l.render_progress.cancel.load(.acquire)` between chunks, returning `error.Canceled`.
   - Extend `host.JobStatus` (`src/mcp/host.zig`) with optional `stage: []const u8 = ""` (e.g. `"separating stems (chunk 4/12)"`, `"compiling CoreML cache"`) so UI & MCP show clear feedback.
3. **Commit & Collab safety (`App.finishLong`)**:
   - New audio stems are written to `project_dir/media/` via `io_mod.project_file.addMediaWav(...)` and published via `app.shareMediaPub(media_id)` when `app.session != null` (so collaborators receive stems over `iroh-blobs`).
   - New tracks, clips, MIDI notes, warp markers, or lyric spans are applied via `core.Command` inside **one undo group** (`History`), so a single `⌘Z` cleanly undoes the entire ML action!

---

## 5. Phased Build Order & Verification Plan (`D22`)

Every phase requires an experiment in `experiments/R34-ml/` and automated tests before merging:

| Phase | Deliverable | Effort (est.) | Test & Pass Criteria (`D22`) |
|---|---|---|---|
| **Phase 0** | Plumb `resources_dir` into `App.Options`, scaffold `src/ml/` + `ort.zig` (`dlopen`) + `ml_status` MCP tool + `unavailable.zig` WASM/port check | 2–3 d | `zig build test-ml`, `zig build web`, `zig build ports`, `zig build test-rt` all pass; `ml_status` verified in `tests/app/flow.zig` |
| **Phase 1** | **Audio-to-MIDI (`Basic Pitch`)**: experiment comparing Zig vs ORT parity → `ml_audio_to_midi` + clip context menu `"Convert to MIDI"` | 3–4 d | Synthetic polyphonic chord + melody WAV → note onset F1 ≥ 0.90, pitch within ±1 st; deterministic output; undoable in 1 step |
| **Phase 2** | **Beat/Tempo Detection (`Beat This! small0`)** *(pairs with R35 Audacity loop-tempo)* → `ml_detect_tempo` + auto-warp on import | 2–3 d | Fixture drums/loops at 92, 120, 128, 140 BPM → BPM within ±0.5 BPM, beat phase within ±25 ms |
| **Phase 3** | **Stem Splitting (`htdemucs` FP16)** → `ml_separate_stems` + clip menu `"Separate into Stems"` (creates 4 tracks or group) + CoreML EP cache | 4–6 d | Known 4-stem synthetic mix → SDR > 8 dB per stem; chunk overlap-add has zero click/boundary discontinuity; cancel mid-chunk exits < 2 s; M1 speed logged |
| **Phase 4** | **Lyric Forced Alignment Spike (`experiments/R34-align/`)**: benchmark `Qwen3-ForcedAligner-0.6B` (ONNX Q4 vs `ggml` Q4) on singing vocals + Demucs stem; measure M1 speed, RAM, word MAE, and zip impact | 3–4 d | Decision memo before shipping into R31 Lyrics Page |

---

## 6. Agent Build-On Handoff Notes (For Both Antigravity & Claude)

- **Do not touch `src/dsp/` for native ML runtimes** — `src/dsp/` compiles to WASM. Only pure-Zig, zero-dep inference (like `swiftf0.zig` or a future pure-Zig `basic_pitch.zig`) goes in `src/dsp/`.
- **Do not download `libonnxruntime` or model weights without owner OK** (HANDOFF Rule 5).
- **Never commit model weights or `src/ml/deps/`** — pin every download by URL + SHA-256 in `src/ml/fetch-deps.sh` and symlink in `scripts/package.sh`.
- **Keep `docs/DECISIONS.md` append-only** — record answers to §7 as new `D`-lines before starting Phase 0.

## 7. Open Questions for the Owner

1. **Bundle size vs. `update.zig` 1 GiB cap**: Keeping all 4–5 models under ~550 MB compressed keeps `3DAW-<version>.zip` under `update.zig`'s 1 GiB limit. If `Qwen3-ForcedAligner-0.6B` needs INT8 (~600 MB) for good singing accuracy (putting the total zip around ~850–950 MB, or >1 GiB with Whisper), should we **(a)** keep quantized Q4 under 1 GiB, or **(b)** raise `update.zig`'s `max_zip_bytes` (e.g. to 1.8 GiB, staying under GitHub's 2 GiB release limit)?
2. **Basic Pitch implementation**: Start on the shared ONNX Runtime (`src/ml/`, 2 days) or invest 1–2 extra days to write pure Zig SIMD (`src/dsp/basic_pitch.zig`, like `swiftf0.zig`) so Audio-to-MIDI also works in the WASM web build?
3. **Permission to fetch deps for Phase 0/1**: OK to download pinned `libonnxruntime` (MIT) and Apache-2.0/MIT model weights into git-ignored `src/ml/deps/` when starting Phase 0?
