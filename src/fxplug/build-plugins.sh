#!/bin/sh
# D71: builds every 3DAW device as "3DAW <Device>.clap/.vst3/.component" into
# src/fxplug/build/bundles/. Nothing is installed: copying into ~/Library/Audio/Plug-Ins is a
# separate, deliberate step (see docs/plugins/fx-as-plugins.md).
set -e
cd "$(dirname "$0")"
[ -d deps/clap-wrapper ] || ./fetch-deps.sh
# baseline CPU (the zig default "native" could use this Mac's newer-chip instructions); the
# bundles' minimum macOS (13.0) is set by the final clang link (CMAKE_OSX_DEPLOYMENT_TARGET)
(cd ../.. && zig build fxplug -Dcpu=apple_m1)
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build build --target tdaw-fx-all -j 8
# ad-hoc signature (Apple Silicon hosts refuse unsigned bundles); a Developer ID signature +
# notarisation is the release step (outward-facing: Jorik's call)
for b in build/bundles/*.clap build/bundles/*.vst3 build/bundles/*.component; do
  codesign --force --sign - --timestamp=none "$b" >/dev/null
done
ls build/bundles
