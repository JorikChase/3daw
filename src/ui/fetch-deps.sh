#!/bin/sh
# Fetches the Dawn SDK (D40) and Inter fonts into src/ui/deps/ (git-ignored). Needs the gh CLI.
# Pinned to the versions R4 measured.
set -e
cd "$(dirname "$0")"
DAWN_TAG=v20261204.172925   # google/dawn prebuilt, BSD-3-Clause (+ Abseil, SPIR-V tools: Apache-2.0)
INTER_TAG=v4.1              # rsms/inter, SIL OFL 1.1
mkdir -p deps/dawn deps/fonts
if [ ! -f deps/dawn/sdk/lib/libwebgpu_dawn.a ]; then
  gh release download "$DAWN_TAG" -R google/dawn -p 'Dawn-*-macos-latest-Release.tar.gz' -D deps/dawn --clobber
  (cd deps/dawn && tar xzf Dawn-*.tar.gz && rm -rf sdk && mv Dawn-*-Release sdk && rm Dawn-*.tar.gz)
fi
if [ ! -f deps/fonts/Inter-Regular.ttf ]; then
  TMP=$(mktemp -d)
  gh release download "$INTER_TAG" -R rsms/inter -p Inter-4.1.zip -D "$TMP"
  (cd "$TMP" && unzip -q Inter-4.1.zip)
  cp "$TMP/extras/ttf/Inter-Regular.ttf" "$TMP/extras/ttf/Inter-Medium.ttf" deps/fonts/
  cp "$TMP/LICENSE.txt" deps/fonts/Inter-LICENSE.txt
  rm -rf "$TMP"
fi
echo "src/ui/deps ready"
