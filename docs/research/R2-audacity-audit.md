# R2 — Audacity codebase audit

Thread R2 · fills SPEC §3 · decisions D3, D4, D7, D8, D14, D18, D22 · 2026-12-05
Experiment: `experiments/R2-audacity-audit/` (clones are git-ignored)

## 1. Answer in 5 lines

1. Fork the **core libraries, not the app**. Audacity is ~80 small CMake libraries (`lib-*`) plus a wxWidgets app. We take a handful of DSP libraries and the codec dependency set. We skip the app, its UI, its track/undo/project model and its audio I/O.
2. The extracted pieces **build with Zig's own build and are called from Zig through a C ABI** (no CMake, no Conan, no wx). The experiment runs Audacity's compressor at ~1800× realtime and StaffPad time-stretch/pitch-shift at ~370× realtime, with correct output.
3. Codecs: don't wrap Audacity's import/export layer. It writes straight into Audacity's `WaveTrack`. Call the C codec libraries it uses directly from Zig (libsndfile, FLAC, Ogg/Vorbis, Opus, mpg123, LAME, WavPack, later FFmpeg). All are GPL-compatible.
4. **License: OK.** Audacity is GPL-2.0-or-later per file (415 SPDX tags, no GPL-2-only file found) and GPL-3 as a whole. One vendored piece (SimpleCompressor) is GPL-3.0-only. All of this can be combined with AGPL-3.0 under GPL-3 §13 (D4 holds).
5. Build: the full 3.7.9 app **builds and runs on this M3 Pro (arm64) with Command Line Tools only**. That needed one workaround: VST3 off, because the VST3 SDK demands Xcode. Total time 13.6 min (10.4 min configure incl. Conan deps, 3.2 min compile). Upstream has moved on: Audacity **4.0.2** (Nov 2026) is a Qt/QML app on the MuseScore framework that wraps the same libraries (`au3/libraries/au3-*`). Its `src/au3wrap` layer does what our shim does.

## 2. Findings with sources

All paths are relative to the clones in `experiments/R2-audacity-audit/`:
`audacity-3.7/` = tag `Audacity-3.7.9` (commit `86d74c7`, last wxWidgets line),
`audacity/` = tag `Audacity-4.0.2` (commit `7472497`, 2026-11-02, current upstream).

### 2.1 Upstream state (affects what "the fork" is)

- Upstream branches run `release-3.5.1 … release-3.7.9`, then `release-4.0.0 … release-4.0.2` (`git ls-remote`). 3.7.x is the end of the wxWidgets line.
- **Audacity 4** (`audacity/`): `BUILDING.md` says "large parts of Audacity 4 are based on MuseScore Studio". It needs Qt 6.10 and Xcode 15+, plus the git submodules `muse` (muse_framework) and `muse_deps`. The old libraries live on, renamed, in `au3/libraries/au3-*` (same set as 3.7 minus a few). The Qt app reaches them through `src/au3wrap` and a set of `src/*` modules (playback, trackedit, spectrogram, effects, importexport…).
- The core libraries changed a lot between 3.7.9 and 4.0.2 (diff of `lib-X` against `au3-X`): wave-track 16k changed lines, builtin-effects 14k, project-file-io 8k, fft 3.5k. **Pick one tree and stay on it.** Recommendation in §3.
- AU4 still uses **wxBase** (the GUI-less part of wxWidgets) inside the core libraries: `au3/au3defs.cmake` "Expose only the GUI-less subset of full wxWidgets", with `wxUSE_GUI=0`. So "Audacity without wx" doesn't exist upstream either. Only the pieces we lift by hand are wx-free.

### 2.2 Module map (3.7.9 `libraries/`, 80 libs + 6 module groups + 14 vendored libs)

Dependencies come from each library's `set(LIBRARIES …)` in its `CMakeLists.txt`. "wx files" = files that include `<wx/…>` or use `wxString` / `wxFileName`.

**Root fact:** `lib-strings` and `lib-string-utils` link `wxBase`. Almost every library depends on them, directly or indirectly, so almost all of Audacity pulls in wxBase. The only fully wx-free libraries are `lib-utility`, `lib-uuid`, `lib-concurrency`, `lib-crypto`, `lib-screen-geometry`. Individual DSP sources are often wx-free even when their library is not: `lib-time-and-pitch` (0/30 files), `lib-dynamic-range-processor` (0/22), `lib-music-information-retrieval` (0/23), `lib-stretching-sequence` (0/40). That's why we lift **sources** and not whole libraries.

| Area | Audacity module(s) | LOC* | Verdict for 3DAW prototype |
|---|---|---|---|
| **Dynamics** | `lib-dynamic-range-processor` (CompressorProcessor, limiter, meters; vendored `SimpleCompressor`, D. Rudrich) | 2.1k | **KEEP (now)**: the compressor in D16 until Zig replaces it. Wrapped in the experiment. |
| **Time-stretch / pitch-shift** | `lib-time-and-pitch` (StaffPad phase-locked vocoder + FormantShifter), `lib-src/pffft` | 3.3k | **KEEP (now)**: clip warping (time-stretch) in M1/M2, and a fallback/A-B for Rubber Band in D18. Wrapped in the experiment. |
| **Tempo / meter detection** | `lib-music-information-retrieval` | 2.9k | **KEEP (later)**: auto-tempo on import (Live-like "warp"). wx-free, depends on `lib-fft`. |
| **FFT / spectral** | `lib-fft` (RealFFTf, SpectrumAnalyst, SpectrumTransformer), `lib-src/pffft` | 2.7k | **REFERENCE only**: write it in Zig from the start (R7 needs it for the EQ). pffft itself (BSD-like) can stay as the FFT kernel until Zig's is faster. |
| **Spectrogram** | settings: `lib-wave-track-settings/SpectrogramSettings`; compute and paint: `src/tracks/playabletrack/wavetrack/ui/SpectrumCache.*`, `SpectrumView.*` (wx UI); AU4: `src/spectrogram` (Qt) | — | **REFERENCE only**: the compute part is small (window → FFT → scale) and tied to WaveClip and wx. Copy the *feature list* (window types, zero-padding, linear/log/mel/bark/ERB/period scales, reassignment) into SPEC §7.2. Write it in Zig on WebGPU. |
| **Offline effects** | `lib-builtin-effects` (Amplify, BassTreble, ChangePitch/Speed/Tempo via SoundTouch/SBSMS, ClickRemoval, Distortion, Echo, Equalization (FIR), Loudness (LUFS normalize), NoiseReduction, Normalize, Paulstretch, Phaser, Reverb (libSoX freeverb), ScienFilter, TruncSilence, WahWah …) | 16.6k | **KEEP selectively, later**: Loudness/Normalize (export targets, D20), NoiseReduction, Paulstretch, ClickRemoval are cheap wins as offline clip operations. 13/88 files use wx, mostly for settings strings; each needs a small hand port. Realtime-capable today: BassTreble, Compressor, Distortion, Phaser, Reverb, WahWah. |
| **Nyquist** | `lib-nyquist-effects`, `lib-src/libnyquist`, `nyquist/`, `plug-ins/*.ny` | 3.6k + lib | **SKIP**: a Lisp scripting runtime. Our scripting surface is MCP (D13). |
| **Codecs (import/export)** | `lib-import-export` (plugin registry), `modules/import-export/mod-{pcm,flac,ogg,opus,mp3,mp2,mpg123,wavpack,ffmpeg,cl,aup,lof}` | 3.8k + mods | **KEEP the dependency set, SKIP the C++ layer**: `ImportPlugin::Open` produces `WaveTrack`s into a `TrackList`. That's Audacity's project model, not a codec boundary. The libraries underneath are already C. Call them from Zig (§4.3). mod-ffmpeg loads the user's FFmpeg at runtime (dlopen). Copy that pattern for AAC/ALAC/WMA etc. so we never ship FFmpeg. |
| **Sample-rate conversion** | `lib-math` (Resample.cpp → `lib-src/libsoxr`, LGPL-2.1+) | 3.7k | **KEEP libsoxr** (C) directly. Not `lib-math`, which links wx and prefs. |
| **Undo** | `lib-project-history` (UndoManager, ProjectHistory), `lib-transactions` | 0.9k | **SKIP the code, KEEP one idea.** UndoManager stores whole-project snapshots of `TrackList` per step, and undo is global. D14 (CRDT live co-editing) needs per-user undo over operations. What carries over: sample data lives in **immutable, shared sample blocks**, so a snapshot only copies references. Our audio-asset layer should work the same way (content-addressed, never mutated), which also suits iroh-blobs media sync (R6). |
| **Project format** | `lib-project-file-io` (`.aup3` = SQLite: `project(dict, doc)` binary-XML blob, `autosave`, `sampleblocks(blockid, sampleformat, summin/max/rms, summary256, summary64k, samples)`), `lib-sqlite-helpers`, `lib-xml` | 6.2k + 2.6k | **SKIP as our format, KEEP one idea + maybe interop.** Our project model is a CRDT document (R6/D14). Worth copying: **pre-computed multi-resolution waveform summaries** (256 and 64k samples per point) stored next to the audio. That's what makes zoomed-out waveform drawing cheap (R4's 200-track budget). `.aup3` import can be a later interop feature (it's just SQLite + a documented XML dialect, GPL source available). |
| **Track / clip model** | `lib-track`, `lib-wave-track` (WaveTrack/WaveClip/Sequence, 12k), `lib-stretching-sequence`, `lib-channel`, `lib-sample-track`, `lib-label-track`, `lib-note-track`, `lib-time-track` | ~20k | **SKIP**: a single-timeline, mostly destructive model (effects are rendered into the samples). Since 3.4 it has per-clip stretch rendered on the fly. Our model is Ableton-like (session + arrangement, non-destructive device chains, D10/D12). |
| **Audio I/O, mixing, realtime FX host** | `lib-audio-io`, `lib-audio-devices` (PortAudio), `lib-mixer`, `lib-audio-graph`, `lib-realtime-effects` | ~13k | **SKIP**: replaced by the Zig engine (D7, R3). |
| **Plugin hosting** | `lib-vst` (VST2), `lib-vst3`, `lib-audio-unit`, `lib-lv2`, `lib-ladspa`, `lib-module-manager` | ~17k | **SKIP**: JUCE hosts plugins (D8). VST2/LV2 are out of scope (D11). |
| **UI** | `src/` (≈ the whole wx app), `lib-theme*`, `lib-shuttlegui`, `lib-wx-*`, `lib-menus`, `lib-preference-pages`, `lib-wave-track-paint`, `lib-viewport`, `lib-snapping`, `modules/track-ui` | most of the codebase | **SKIP**: Zig + WebGPU UI (D9). |
| **Cloud / telemetry** | `lib-cloud-audiocom`, `lib-musehub`, `lib-network-manager`, `lib-sentry-reporting`, `lib-*-configurer` (crash reporting) | ~17k | **SKIP**. |
| **Scripting** | `modules/scripting/mod-script-pipe` | — | **SKIP**: MCP replaces it (D13). |

\* LOC = lines in `.cpp`/`.h` of that library, 3.7.9.

### 2.3 Licenses (D4)

| Item | License | With AGPL-3? |
|---|---|---|
| Audacity as a whole (`LICENSE.txt`) | GPL-3; files default to GPL-2.0-or-later | ✔ GPL-3 §13 allows combining with AGPL-3. Combined work is under AGPL terms for our parts. |
| Library sources (`SPDX-License-Identifier`) | 415 × GPL-2.0-or-later, 1 × zlib; no GPL-2-only text found | ✔ |
| `lib-dynamic-range-processor/SimpleCompressor/*` | **GPL-3.0-only** ("version 3") | ✔ with AGPL-3.0, but it caps those files at v3. If 3DAW ever wants "AGPL-3.0-**or-later**" to really mean later versions, this file is the one to replace first. It's also the smallest (≈300 LOC), so cheap. |
| StaffPad TimeAndPitch | No separate license, so Audacity default GPL-2.0-or-later | ✔ |
| pffft | FFTPACK-derived BSD-like | ✔ |
| libsoxr, SoundTouch, twolame, libsndfile, LAME, mpg123 | LGPL-2.1(+) | ✔ |
| libsbsms | GPL-2 (COPYING) / GPL-3 (LICENSE) | ✔ |
| FLAC, Ogg, Vorbis, Opus, opusfile, WavPack, libuuid | BSD-3 | ✔ |
| expat, rapidjson, portaudio, portmidi, portsmf, portmixer | MIT-style | ✔ |
| zlib, libpng, threadpool | zlib/libpng | ✔ |
| libjpeg-turbo, breakpad, catch2 | BSD / IJG / BSL-1.0 | ✔ |
| libid3tag | GPL-2.0-or-later | ✔ |
| SQLite | public domain | ✔ |
| wxWidgets 3.1.3 (Audacity's patched build) | wxWindows Library Licence (LGPL-2+ with binary exception) | ✔ (and we don't ship it) |
| VST3 SDK 3.7.7 (Audacity's pin) | dual GPL-3 / Steinberg proprietary | ✔ under GPL-3, irrelevant: JUCE hosts (D8) |
| FFmpeg (dlopen at runtime, user-supplied) | LGPL or GPL depending on build | ✔, not shipped |
| Audacity name, logo, icons, theme images | trademark (Muse Group) / CC-BY-3.0 for docs | ✘ **Never ship them** (D6). The fork must not be called or look like "Audacity". Only code. |

Mac App Store: GPL/AGPL code can't ship there (same note as R7 §6.2). Distribution channel is a separate decision.

### 2.4 Code-quality findings that matter for the engine

- `CompressorProcessor::Process` allocates two `std::vector`s per call. It isn't realtime-safe as written. Many "Base" effects allocate in `ProcessBlock`. Rule for the prototype: **Audacity code runs on offline/render/preview threads only, never on the R3 realtime thread**, unless a golden-audio-tested wrapper proves it allocation-free (e.g. with a malloc hook in tests).
- `CompressorProcessor`'s constructor stores settings without pushing them into its gain computer. Audacity always calls `ApplySettingsIfNeeded()` after it. We hit this bug in the experiment (output -5 dBFS instead of -14). Implicit call-order rules like this are why every wrapped class needs a golden-audio test (D22).
- StaffPad latency is 3075 samples at 48 kHz (FFT 4096). That's fine for clip warping and offline pitch, too much for a live pitch-correction insert. R7's choice of Rubber Band realtime + pYIN stands. StaffPad is the warp engine.

## 3. Options compared + recommendation

**A. What to fork**

| Option | For | Against |
|---|---|---|
| A1. Fork the whole app (3.7.9 wx or 4.x Qt) and hollow it out | Runs on day one | We'd carry wx or Qt+muse, a destructive model, PortAudio I/O and global undo. All of it conflicts with D7/D9/D14. Removing it costs more than writing it. |
| A2. **Lift selected sources behind a C ABI, build them with `zig build`** | No CMake/Conan/wx/Qt. Each piece is small and testable. The C ABI is the replacement seam, as D3 intends. | Hand work per piece (defines, header stubs). We don't get Audacity bug fixes automatically. |
| A3. Link Audacity's CMake-built shared libraries | Least hand work per library | Drags in wxBase, prefs, registries, exceptions, `AudacityProject`. A C ABI over `AudacityProject` objects would be a monster. |

**Recommendation: A2.** "Fork Audacity" (D3) becomes: a vendored, pinned subset of Audacity sources in `third_party/audacity/` (whitelisted files only), compiled by our `build.zig`, exposed via `au3shim.h`-style C headers. Plus the C codec libraries Audacity depends on, also compiled by `build.zig` or linked as system/static libraries.

**B. Which upstream tree to lift from**

- 3.7.9: proven, tested here, wx-free DSP sources compile as is.
- 4.0.2: maintained (Muse Group's active line), same libraries with ongoing fixes. Same wxBase constraint.
- **Recommendation:** start from **4.0.2's `au3/libraries/au3-*`** for anything we vendor from now on, because it gets upstream fixes. Keep the 3.7.9 experiment as the baseline that proved the approach. Re-run the shim against 4.0.2 sources as the first task of the fork (expected: renamed include paths `au3-*`, same classes). Record the upstream commit in `third_party/audacity/UPSTREAM` and diff on each bump.

## 4. Experiment

### 4.1 Build Audacity 3.7.9 on this Mac (official CMake + Conan path)

Machine: Apple M3 Pro, 11 cores, 18 GB, macOS 26.6.2, **Command Line Tools only (no Xcode.app)**, CMake 4.2.3, Python 3.14, Homebrew.

```bash
cd experiments/R2-audacity-audit
git clone --depth 1 --branch Audacity-3.7.9 https://github.com/audacity/audacity.git audacity-3.7
cmake -S audacity-3.7 -B build-3.7 -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release -Daudacity_has_vst3=Off
cmake --build build-3.7 -j11
build-3.7/Release/Audacity.app/Contents/MacOS/Audacity --version   # -> Audacity v3.7.9-alpha-20261205
```

| Step | Result |
|---|---|
| Configure, try 1 (`-DCMAKE_BUILD_TYPE=Release`, no other options) | **Failed** after 2:13. Audacity's CMake bootstraps Conan 2 into `build-3.7/conan/env` by itself (no manual install needed) and starts building dependencies. `vst3sdk/3.7.7` failed in its own CMake: `[SMTG] XCode 9 or newer is required` (`SMTG_DetectPlatform.cmake:55`). Steinberg's SDK checks for Xcode.app and won't accept Command Line Tools. |
| Configure, try 2 (`+ -Daudacity_has_vst3=Off`) | **OK**, 10:24 wall clock. Most of that is Conan compiling wxWidgets 3.1.3 (Audacity fork) and the codecs from source, **once per configuration** (Debug, Release, RelWithDebInfo, MinSizeRel), because Audacity requests all four profiles even for a single-config generator. |
| Build (`-j11`, Unix Makefiles) | **OK**, 3:11 wall clock, 3497 compiler warnings, 0 errors. |
| Output | `build-3.7/Release/Audacity.app`, arm64 Mach-O, 70 MB, 60+ `lib-*.dylib` in `Contents/Frameworks` plus `modules/mod-*.so`. `--version` prints `Audacity v3.7.9-alpha-20261205`. The GUI was not opened (that would be a window on the user's desktop); a full UI smoke test is not needed for our use. |
| Not attempted: Audacity 4.0.2 | Needs Qt 6.10 desktop kit with extra modules (Qt online installer, account), Xcode 15+ (`BUILDING.md`), and the `muse`/`muse_deps` submodules. Blocked by the same missing Xcode, and irrelevant to plan A2: we compile the libraries ourselves. |

Lessons for 3DAW's own build: (1) keep everything buildable with **Command Line Tools + `zig build`**, with no Xcode-only steps (the VST3 SDK check is the trap for R5/JUCE); (2) don't use Conan. It doubled or quadrupled dependency build time here. Vendor C sources into `build.zig` instead.

### 4.2 Audacity DSP from Zig via C ABI (`experiments/R2-audacity-audit/shim/`)

`build.zig` compiles 5 Audacity C++ sources + pffft + `au3shim.cpp` into `libau3shim.a` with Zig 0.16's bundled clang/libc++. No Audacity CMake, no Conan, no wx. `main.zig` calls it through `@cImport("au3shim.h")`.

```bash
cd experiments/R2-audacity-audit/shim && zig build --release=fast run
```

Measured (3 runs, identical to ±0.3 ms):

| Test | Expectation | Result |
|---|---|---|
| Compressor, 10 s stereo 440 Hz at -1 dBFS, thr -20 dB, 4:1, knee 0, 5/50 ms, 1 ms lookahead | ≈ -15.25 dBFS (static curve) | **-14.04 dBFS** peak (the remaining 1.2 dB is peak-vs-smoothed-envelope ripple), **5.5 ms → ~1800× realtime** |
| StaffPad time-stretch ×2, mono 10 s 440 Hz | 960000 samples out, 440 Hz | **960000 samples, 440.0 Hz**, latency 3075 smp, ~54 ms → ~370× realtime |
| StaffPad pitch ×2 (one octave), mono 10 s | 880 Hz | **880.0 Hz**, ~27 ms → ~370× realtime |

C ABI shape (from `au3shim.h`): opaque handle + `create(sample_rate, channels, max_block, params*)` / `process(in**, out**, frames)` / `destroy`. Plain `float* const*` channel arrays, `int` return codes. C++ exceptions are caught at every entry point. Proposed to R5 as the shared convention for the JUCE shim too (D8), so Zig sees one shim style.

### 4.3 C ABI boundaries for each kept piece

| Kept piece | Boundary (what Zig calls) | Deps to vendor | License |
|---|---|---|---|
| Compressor/limiter | `au3_compressor_*` (done); add `au3_limiter_*` via `LimiterSettings` (same class) | lib-utility headers only | GPL-2+ / GPL-3-only (SimpleCompressor) |
| Time-stretch / pitch-shift (clip warp) | `au3_timepitch_*` (done); add formant flag (`FormantShifter`) and the `TimeAndPitchInterface` pull API for clip playback | pffft | GPL-2+, BSD-like |
| Tempo/meter detection | `au3_mir_detect(const float* mono, size_t n, int sr, au3_mir_result* out)` → bpm, meter, confidence | lib-fft (wx in 3/12 files, needs a stub) | GPL-2+ |
| Loudness normalize (export) | `au3_loudness_*` from `LoudnessBase` (EBU R128) | lib-math EBUR128 (check wx) | GPL-2+ |
| Noise reduction, Paulstretch, click removal (offline clip ops) | `au3_offline_<fx>(params*, in**, out**, frames)` | lib-fft, wx settings strings → stub | GPL-2+ |
| Codecs | **no Audacity layer.** Zig calls C directly: `sf_open/sf_readf_float` (libsndfile: WAV/AIFF/FLAC/Ogg/Opus), `mpg123_*` (MP3 decode), `lame_*` (MP3 encode), `WavpackOpenFileInput*`, `op_open_*` (opusfile); FFmpeg via `dlopen` like `mod-ffmpeg` | each C lib | LGPL/BSD (§2.3) |
| Resampling | `soxr_create/soxr_process` directly | libsoxr | LGPL-2.1+ |

### 4.4 Replacement order into Zig (D3 "one by one")

Each step: write the Zig version → golden-audio test against the Audacity version through the shim (same input, compare within a tolerance R7/R8 define) → switch the default → delete the C++ source from `third_party/audacity/`.

1. **FFT kernel + spectrogram.** Write them in Zig first, not in Audacity: R7's EQ needs them anyway and the Audacity spectrogram is UI-bound. pffft remains the oracle in tests.
2. **Compressor/limiter.** Small (~2k LOC incl. SimpleCompressor), the D16 compressor is a v1 device and must be realtime-safe (Audacity's isn't), and it removes the only GPL-3.0-only file.
3. **Offline utilities** (normalize, loudness, fade, reverse, invert, silence). Trivial DSP, needed for export (D20).
4. **Codec calls.** Keep the C libraries (they are not Audacity code and are fine long-term). Replace only what has a clean Zig equivalent: WAV/AIFF read/write in Zig early, so M1 doesn't need libsndfile. Keep FLAC/Ogg/Opus/MP3/WavPack as C dependencies indefinitely.
5. **Resampler.** Keep libsoxr until a Zig polyphase resampler passes quality tests (THD+N, aliasing). Low priority.
6. **Tempo detection (MIR).** Replace when warping UX (R1/R7) is specified. Until then the shim is fine.
7. **Offline restoration effects** (noise reduction, click removal, Paulstretch). Low priority; keep as shim.
8. **Time-stretch/pitch (StaffPad).** Last: the hardest DSP, high quality already, offline/clip-thread only. Replace when our own phase vocoder or PSOLA (R7 / D18 follow-up) beats it in listening tests.

## 5. Proposed SPEC text — §3 "Audacity fork & replacement map"

> ## 3. Audacity fork & replacement map  ← R2
>
> ### Behaviour
> 3DAW uses Audacity **source code, not the Audacity application** (D3). A pinned, whitelisted subset of Audacity's DSP sources is vendored in `third_party/audacity/` (upstream: `audacity/audacity`, tree `au3/libraries/au3-*`, commit recorded in `third_party/audacity/UPSTREAM`). The subset is built by `build.zig` and reached only through C headers (`au3shim.h`). Nothing from Audacity's UI, track model, undo, project format, audio I/O, plugin hosting, Nyquist, cloud or telemetry code is used. No Audacity name, logo, icon or theme art ships (D6).
>
> ### Kept for the prototype (C ABI shims)
> | Shim | Source | Thread | Replaced in order |
> |---|---|---|---|
> | `au3_compressor_*`, `au3_limiter_*` | dynamic-range-processor | offline/preview only (allocates) | 2 |
> | offline utilities (normalize, loudness, fade, …) | builtin-effects | offline | 3 |
> | `au3_mir_*` tempo/meter | music-information-retrieval | background | 6 |
> | noise reduction, click removal, Paulstretch | builtin-effects | offline | 7 |
> | `au3_timepitch_*` clip warp, pitch, formant | time-and-pitch (StaffPad) | clip/render thread | 8 |
>
> Codecs and resampling call C libraries directly from Zig (libsndfile, FLAC, Ogg/Vorbis, Opus, mpg123, LAME, WavPack, libsoxr; FFmpeg only via runtime `dlopen` of a user-installed copy, never shipped). WAV/AIFF I/O is Zig from M1. FFT and spectrogram are Zig from the start (step 1).
>
> ### Rules
> - Shim ABI: opaque handle; `create(sample_rate, channels, max_block, const params*)`, `process(const float* const* in, float* const* out, int frames) → int`, `destroy`. No C++ types or exceptions cross the boundary. Same conventions as the JUCE shim (§8).
> - Audacity code never runs on the realtime audio thread unless a test proves the wrapper allocation- and lock-free.
> - Every shim has a golden-audio test. The Zig replacement must pass the same test against the shim before the C++ is deleted.
> - Vendoring a new Audacity file requires a license check (§3 table in R2). GPL-3.0-only files are flagged.
>
> ### Data model
> No Audacity data structures enter the project. Two ideas carry over: audio lives in **immutable, content-addressed sample blocks** (shared by all undo/CRDT states and by iroh-blobs sync, §9), and each block stores **pre-computed waveform summaries** (min/max/RMS at 256 and 65536 samples per point) for fast zoomed-out drawing (§4).
>
> ### MCP
> Shims are not exposed directly. Devices and offline operations that use them appear through the normal device/clip-operation tools (§10). `engine.get_info` lists which implementation backs each device (`zig` | `au3`), so tests can assert the migration state.
>
> ### Tests
> `zig build test-au3`: one golden-audio test per shim (fixed input, stored reference WAV, tolerance per device), plus a malloc-counting test that proves which shims are not realtime-safe.
>
> ### Experiment
> `experiments/R2-audacity-audit/shim/`: Audacity compressor and StaffPad time/pitch called from Zig. Compressor ~1800× realtime, StaffPad ~370× realtime, outputs correct (see R2 §4).
>
> ### License
> Audacity sources are GPL-2.0-or-later (SimpleCompressor: GPL-3.0-only). Both combine with 3DAW's AGPL-3.0-or-later under GPL-3 §13 (D4).

## 6. Open questions / new decisions needed

1. **Upstream tree for the vendored subset: 4.0.2 `au3/` (recommended) or 3.7.9?** Recommendation in §3B. Proposed as Assumed A4, unless Jorik objects.
2. **Is "fork Audacity" (D3) satisfied by vendoring a whitelisted source subset instead of forking the repository/app?** This audit recommends that reading. If D3 meant "start from the running Audacity app", that path costs more than it saves (A1). **Needs a yes from Jorik**, or a superseding decision.
3. **"AGPL-3.0-or-later" vs GPL-3.0-only SimpleCompressor**: harmless now. Becomes relevant only if an AGPL-4 ever appears. It goes away at replacement step 2.
4. **Xcode**: the full Audacity build and the JUCE/VST3 work (R5) assume Xcode.app. This Mac has Command Line Tools only. Install Xcode, or keep everything on `zig build` + CLT? (Our shim needs neither.)
5. **`.aup3` import** as an interop feature (open Audacity projects): later, a new decision if wanted. Format is SQLite + binary XML. The GPL source is the spec, so no reverse engineering is involved.
6. For R6: the "immutable sample blocks + summaries" idea is offered as input to the media-sync and CRDT asset design.
