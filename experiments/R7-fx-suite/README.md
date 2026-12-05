# R7 experiment — EQ + shaper DSP in Zig with golden-audio tests

```
python3 -I ref/reference.py        # (re)generate fixtures/ — only when the algorithm or preset changes on purpose
zig build test                     # unit tests + golden tests (Debug)
zig build test -Doptimize=ReleaseFast --summary all   # same, prints throughput
```

| File | What |
|---|---|
| `src/eq.zig` | Parametric EQ, zero-latency (min-phase IIR) mode: bell, shelves, notch, low/high cut 6–48 dB/oct (Butterworth), per-band placement stereo/L/R/M/S, response curve for the UI |
| `src/curve.zig` | Looping breakpoint curve in beats with per-segment tension (shared by shaper lanes and the shaper device, D17) |
| `src/shaper.zig` | Shaper engine: volume, pan, time-remap (causal ring buffer); tempo-synced, sample-accurate from transport position |
| `src/wav.zig` | float32 WAV read/write |
| `src/golden_test.zig` | Renders `fixtures/input.wav` in 512-frame blocks, compares with goldens, negative control, throughput |
| `ref/reference.py` | Independent pure-Python (float64, stdlib only) implementation that writes the goldens |

Rendered output lands in `zig-out/render/` for listening. Tolerance is −120 dBFS peak
(1e-6); on macOS arm64 the result is bit-exact.
