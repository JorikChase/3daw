#!/bin/sh
# Fetches the prebuilt WebGPU SDKs, Inter font and stb_truetype into deps/ (gitignored).
# Versions pinned here are the ones the R4 report measured.
set -e
cd "$(dirname "$0")"
WGPU_TAG=v29.0.1.1                 # gfx-rs/wgpu-native, MIT OR Apache-2.0
DAWN_TAG=v20261204.172925          # google/dawn nightly, BSD-3-Clause
mkdir -p deps/wgpu deps/dawn deps/fonts deps/stb
gh release download "$WGPU_TAG" -R gfx-rs/wgpu-native -p wgpu-macos-aarch64-release.zip -D deps/wgpu --clobber
(cd deps/wgpu && unzip -oq wgpu-macos-aarch64-release.zip && rm wgpu-macos-aarch64-release.zip)
gh release download "$DAWN_TAG" -R google/dawn -p 'Dawn-*-macos-latest-Release.tar.gz' -D deps/dawn --clobber
(cd deps/dawn && tar xzf Dawn-*.tar.gz && rm -rf sdk && mv Dawn-*-Release sdk && rm Dawn-*.tar.gz)
TMP=$(mktemp -d)
gh release download v4.1 -R rsms/inter -p Inter-4.1.zip -D "$TMP"   # SIL OFL 1.1
(cd "$TMP" && unzip -q Inter-4.1.zip)
cp "$TMP/extras/ttf/Inter-Regular.ttf" "$TMP/extras/ttf/Inter-Medium.ttf" deps/fonts/
cp "$TMP/LICENSE.txt" deps/fonts/Inter-LICENSE.txt
rm -rf "$TMP"
curl -sSL -o deps/stb/stb_truetype.h https://raw.githubusercontent.com/nothings/stb/master/stb_truetype.h  # MIT / public domain
echo "deps ready"
