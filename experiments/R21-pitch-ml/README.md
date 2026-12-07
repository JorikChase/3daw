# R21 pitch-ML experiment

Offline comparison of 3DAW's M5 realtime pYIN with neural and improved-classical alternatives.
Write-up: `docs/research/R21-pitch-ml.md` §4. Raw numbers: `results.md`.

Setup (weights are not committed; `models/dl_*` and `fixtures/` are gitignored):

    mkdir -p models/dl_swiftf0 && cd models/dl_swiftf0
    pip3 download --no-deps swift-f0==0.3.0 -d .        # 116 kB wheel, MIT (Lars Nieradzik)
    mkdir x && cd x && unzip ../swift_f0-0.3.0-py3-none-any.whl && cd ../../..
    uv run --with onnx --with onnxruntime --with numpy python -I tools/export_swiftf0.py \
        models/dl_swiftf0/x/swift_f0/model.onnx models/dl_swiftf0
    ./gen_fixtures.sh                      # optional: macOS `say` voices → fixtures/
    zig build run -Doptimize=ReleaseFast   # rewrites results.md

(`zig build run` may print "failed command" after the run because of the test runner's output
protocol; the test itself passes and `results.md` is written. Running the built test binary
directly reports "All 1 tests passed".)

- `src/swiftf0.zig`: SwiftF0 0.3.0 inference written in Zig from the ONNX graph (features: 3 STFTs
  + band matrices; 2-D conv net with harmonic dilations; pitch + voicing heads), batch and
  truncated look-ahead, f16/int8 fake-quantised weights. Validated against ONNX Runtime.
- `src/main.zig`: E1 detection, E2 predictive continuation, E3 isotonic voicing calibration,
  E4 TTS agreement, CPU.
- `src/singer.zig`: R16's synthetic singer (exact ground truth), unchanged apart from `pub`.
- `tools/export_swiftf0.py`: ONNX → flat float32 + ORT reference + ORT timing.

Nothing under `src/` of the repo is changed; the harness imports `src/dsp` read-only.
