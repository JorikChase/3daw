#!/bin/sh
# One command: fetch SDKs/fonts if missing, build (Dawn, ReleaseFast), open the timeline.
#   ./run.sh                       interactive, Rainbow view (D28 default)
#   ./run.sh --mode spectrogram    any other flag from README.md is passed through
#   ./run.sh --audio ~/Music/loops use your own WAVs instead of synthesised material
set -e
cd "$(dirname "$0")"
[ -f deps/dawn/sdk/lib/libwebgpu_dawn.a ] && [ -f deps/fonts/Inter-Regular.ttf ] && [ -f deps/stb/stb_truetype.h ] || ./fetch-deps.sh
zig build -Dbackend=dawn --release=fast
exec ./zig-out/bin/r4-timeline-dawn "$@"
