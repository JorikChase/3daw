#!/bin/sh
# Runs the R4 benchmark matrix for both backends; writes results/*.json (+ screenshots, UI tree).
# The window floats above other apps while it runs (NSPanel, see src/objc.zig) — leave it uncovered.
set -e
cd "$(dirname "$0")"
zig build -Dbackend=wgpu --release=fast
zig build -Dbackend=dawn --release=fast
S=${BENCH_SECONDS:-10}
for be in wgpu dawn; do
  bin=./zig-out/bin/r4-timeline-$be
  $bin --bench $S --hz 120 --out results/$be-120hz.json
  $bin --bench $S --hz 60  --out results/$be-60hz.json
  # zoomed out to 4 pt/beat: whole song width in view → more clips + glyphs per frame
  $bin --bench $S --hz 120 --beat-w 4 --out results/$be-120hz-zoomout.json
  # "immediate" present is still compositor-paced on macOS (windowed) — kept to show that
  $bin --bench $S --loop spin --present immediate --out results/$be-spin-immediate.json
  # GPU throughput without the compositor (offscreen, same frame N times)
  $bin --gpu-bench 1000 --out results/$be-gpu-offscreen.json
  $bin --gpu-bench 1000 --beat-w 1 --out results/$be-gpu-offscreen-zoomout.json
  $bin --bench 3 --hz 120 --transparent --out results/$be-120hz-transparent.json --screenshot results/$be-transparent.png
  $bin --bench 3 --hz 120 --screenshot results/$be.png --out /dev/null
done
./zig-out/bin/r4-timeline-wgpu --bench 3 --hz 120 --dump-tree results/ui-tree.json --out /dev/null
