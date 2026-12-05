# au3shim — Audacity DSP called from Zig through a C ABI (R2 experiment)

Proves the D3 boundary: Zig's own build compiles selected Audacity 3.7.9 C++ sources
(no CMake, no Conan, no wxWidgets) into a static lib with a plain C header, and a Zig
program calls it.

Wrapped today:

| C ABI (`au3shim.h`)   | Audacity source                                   | License |
|-----------------------|---------------------------------------------------|---------|
| `au3_compressor_*`    | `lib-dynamic-range-processor/CompressorProcessor` + `SimpleCompressor/*` (D. Rudrich) | GPL-2.0-or-later + GPL-3.0-only |
| `au3_timepitch_*`     | `lib-time-and-pitch/StaffPad/TimeAndPitch` + `lib-src/pffft` | GPL-2.0-or-later, pffft BSD-like |

Header-only pieces pulled from `lib-utility` (`MathApprox.h`, `LockFreeQueue.h`, `MemoryX.h`).

## Run

```bash
# needs the git-ignored clone at ../audacity-3.7 (tag Audacity-3.7.9)
zig build --release=fast run      # Zig 0.16.0 (its bundled clang + libc++)
```

## Result (M3 Pro, macOS 26.6.2, 2026-12-05)

```
compressor: in peak -1.00 dBFS -> out peak (last 1 s) -14.04 dBFS (static curve predicts -15.25); 5.5 ms for 10 s stereo = ~1800x realtime
timepitch stretch=2 pitch=1: in 480000 -> out 960000 samples, freq 440.0 Hz (from 440), latency 3075 smp, ~54 ms = ~370x realtime
timepitch stretch=1 pitch=2: in 480000 -> out 480000 samples, freq 880.0 Hz (from 440), latency 3075 smp, ~27 ms = ~370x realtime
```

The 1.2 dB gap on the compressor is peak-vs-envelope ripple on a 440 Hz sine with 5/50 ms
attack/release; the static curve is a smoothed-level prediction, not a peak one.

## Findings while wrapping

- `CompressorProcessor`'s constructor stores settings but does **not** push them into the gain
  computer. Audacity builds a default processor, calls `ApplySettingsIfNeeded()`, then `Init()`.
  The first shim version skipped that and got -5 dBFS instead of -14. Golden-audio tests must
  cover every wrapped class (D22).
- `CompressorProcessor::Process` allocates two `std::vector`s per call — **not realtime-safe**.
  Fine for the prototype's offline/preview path; must not run on the R3 audio thread as is.
- Every C entry point catches C++ exceptions; none may cross into Zig.
- Defines needed to compile outside Audacity's CMake: `-DUTILITY_API= -DDYNAMIC_RANGE_PROCESSOR_API= -DTIME_AND_PITCH_API=`.

## Full Audacity build (same folder)

See `docs/research/R2-audacity-audit.md` §4.1. Short version: Audacity 3.7.9 builds on this
M3 Pro with Command Line Tools only, once VST3 is turned off (`-Daudacity_has_vst3=Off`):
10:24 configure (Conan builds all deps) + 3:11 compile.
