# R5 — Plugin hosting experiment

A Zig program loads one VST3, one AU and one CLAP plugin installed on this Mac. It runs a 2 s test
buffer through each one **offline** (no audio device is opened), measures them, and nulls the same
plugin across the three formats. Report: [`docs/research/R5-plugin-hosting.md`](../../docs/research/R5-plugin-hosting.md).

```
src/main.zig          experiment driver (scan in child processes, render, measure, null test, WAV out)
src/clap_host.zig     native CLAP host in Zig (no JUCE): dlopen + clap_entry + factory
src/sys.zig           the few libc calls used (declared by hand; macOS mach headers don't translate-c)
src/c.h               what translate-c sees: the shim ABI only
src/clap_inc.h        CLAP SDK, flattened by `clang -E` in build.zig (translate-c pragma-once bug)
src/ipc_bench.c       out-of-process cost: shared-memory block hand-off, pipe vs spin wake-up
src/tdaw_native_api.zig  SKETCH of the native 3DAW plugin API (ast-check only)
shim/tdaw_pluginhost.h   the C ABI (26 functions) Zig calls for VST3 + AU
shim/tdaw_pluginhost.cpp JUCE 9 implementation (juce_audio_processors_headless, no JUCE GUI)
shim/CMakeLists.txt      builds libtdaw_pluginhost.dylib (-DTDAW_WITH_EDITOR=ON adds editor embedding)
```

## Run

```sh
./fetch.sh                                   # JUCE 9.0.6 + CLAP SDK into vendor/ (git-ignored, pinned)
cmake -S shim -B build/shim -DCMAKE_BUILD_TYPE=Release && cmake --build build/shim -j
zig build --release=fast                     # Zig 0.16
./zig-out/bin/r5host                         # full experiment → stderr; WAVs in out/
./zig-out/bin/r5host --one vst3 "/Library/Audio/Plug-Ins/VST3/Some.vst3"   # any single plugin
clang -O2 src/ipc_bench.c -o zig-out/bin/ipc_bench && ./zig-out/bin/ipc_bench
```

Needs (on the 2026-12-05 dev Mac): Surge XT Effects (VST3/AU/CLAP, GPL-3, free) and Polyverse Wider (VST3, free).
Apple AUDelay ships with macOS. Logs from the reference run: `out/run.log`, `out/pdc.log`, `out/ipc_bench.log`.
