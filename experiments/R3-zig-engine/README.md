# R3 — Zig realtime audio engine experiment

Zig 0.16, macOS (Apple Silicon). No dependencies beyond the system's CoreAudio and CoreFoundation
frameworks; the bindings are hand-written in `src/ca.zig`, so there is no `@cImport`.
Report: [`docs/research/R3-zig-engine.md`](../../docs/research/R3-zig-engine.md).

All output is hard-capped at **-30 dBFS** in the engine (`engine.safety_peak`). Sine and clip play
at -36 dBFS, and passthrough uses -30 dB gain.

```sh
zig build test --summary all     # 9 tests: SPSC queue (incl. cross-thread), graph slot, PDC,
                                 # sample-accurate events, block-size independence, -30 dBFS cap, WAV
zig build                        # ReleaseFast by default -> zig-out/bin/r3
./zig-out/bin/r3 info            # default devices, buffer range, reported latency breakdown
./zig-out/bin/r3 run --mode sine --buffer 64 --seconds 5 --swap-ms 10   # + realtime==offline check
./zig-out/bin/r3 run --mode clip --wav path/to.wav                       # WAV clip (16/24/32/f32)
./zig-out/bin/r3 run --mode thru --buffer 64                             # mic -> speakers at -30 dB
./zig-out/bin/r3 run --mode all --buffer 64 --load 0.8 --swap-ms 10      # stress: 80% synthetic DSP load
./zig-out/bin/r3 latency --buffer 64      # acoustic loop: chirps out the speaker, matched filter on the mic
./zig-out/bin/r3 offline --seconds 60     # offline render -> out/offline.wav, speed factor
scripts/bench.sh                          # the whole matrix (~3 min), RESULT lines
```

`latency` needs microphone permission for the process that runs it. In Terminal.app, approve the
prompt. In a host app without that permission, the input is all zeros and the program prints a warning.

Files: `src/ca.zig` (CoreAudio/CF bindings and private aggregate device), `src/rt.zig` (SPSC ring and
graph publish/retire slot), `src/engine.zig` (immutable graph, persistent node state, sample-accurate
events, PDC, offline render), `src/wav.zig`, `src/main.zig` (IOProc, xrun detectors, measurements).
