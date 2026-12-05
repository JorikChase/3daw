#!/bin/sh
# D49 view-mode benchmark: 120 Hz auto-scroll per mode + mixed overrides, offscreen GPU cost per
# mode (default zoom and zoomed out), wgpu-native fallback check. Writes results/modes-*.json.
set -e
cd "$(dirname "$0")"
zig build -Dbackend=dawn --release=fast
zig build -Dbackend=wgpu --release=fast
S=${BENCH_SECONDS:-10}
bin=./zig-out/bin/r4-timeline-dawn
for m in clip rainbow 3band spectrogram; do
  $bin --mode $m --bench $S --hz 120 --out results/modes-$m-120hz.json
  $bin --mode $m --gpu-bench 1000 --out results/modes-$m-gpu.json
  $bin --mode $m --gpu-bench 1000 --beat-w 1 --out results/modes-$m-gpu-zoomout.json
done
$bin --mode rainbow --mixed --bench $S --hz 120 --out results/modes-mixed-120hz.json
$bin --mode spectrogram --bench $S --hz 120 --beat-w 4 --out results/modes-spectrogram-120hz-zoomout.json
$bin --mode rainbow --bench $S --hz 60 --out results/modes-rainbow-60hz.json
./zig-out/bin/r4-timeline-wgpu --mode spectrogram --bench $S --hz 120 --out results/modes-spectrogram-120hz-wgpu.json
./zig-out/bin/r4-timeline-wgpu --mode rainbow --gpu-bench 1000 --out results/modes-rainbow-gpu-wgpu.json
# screenshots (fixed scroll), mixed-override tree for MCP
for m in clip rainbow 3band spectrogram; do
  $bin --mode $m --scroll 1600,2400 --screenshot results/modes-$m.png
done
$bin --mode rainbow --mixed --scroll 1600,2400 --screenshot results/modes-mixed.png --dump-tree results/ui-tree-mixed.json
$bin --selftest-keys --scroll 1600,2400 --screenshot /dev/null
