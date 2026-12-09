#!/bin/sh
# Fetches the Dawn SDK (D40) and Inter fonts into src/ui/deps/ (git-ignored). Needs curl + python3 (no GitHub login).
# Pinned to the versions R4 measured.
set -e
cd "$(dirname "$0")"
DAWN_TAG=v20261204.172925   # google/dawn prebuilt, BSD-3-Clause (+ Abseil, SPIR-V tools: Apache-2.0)
INTER_TAG=v4.1              # rsms/inter, SIL OFL 1.1
# Download a release asset from a public GitHub repo (no login): gh_dl OWNER/REPO TAG GLOB DIR
gh_dl() {
  url=$(curl -fsSL "https://api.github.com/repos/$1/releases/tags/$2" | python3 -c "import json,sys,fnmatch; a=json.load(sys.stdin)['assets']; print(next(x['browser_download_url'] for x in a if fnmatch.fnmatch(x['name'], sys.argv[1])))" "$3")
  (cd "$4" && curl -fsSLO "$url")
}
mkdir -p deps/dawn deps/fonts
# Google's prebuilt is compiled for macOS 26+. On an older macOS (or TDAW_DAWN_FROM_SOURCE=1) Dawn is
# built from source at the same tag for this Mac's version: needs cmake + git, ~1-2 GB, 20-60 min.
HOST_MAJOR=$(sw_vers -productVersion | cut -d. -f1)
if [ ! -f deps/dawn/sdk/lib/libwebgpu_dawn.a ]; then
  if [ "$HOST_MAJOR" -ge 26 ] && [ -z "${TDAW_DAWN_FROM_SOURCE:-}" ]; then
    gh_dl google/dawn "$DAWN_TAG" 'Dawn-*-macos-latest-Release.tar.gz' deps/dawn
    (cd deps/dawn && tar xzf Dawn-*.tar.gz && rm -rf sdk && mv Dawn-*-Release sdk && rm Dawn-*.tar.gz)
  else
    MINOS=$(sw_vers -productVersion | cut -d. -f1-2)
    echo "Building Dawn $DAWN_TAG from source for macOS $MINOS (takes a while)"
    [ -d deps/dawn/src/.git ] || git clone --filter=blob:none https://github.com/google/dawn.git deps/dawn/src
    git -C deps/dawn/src fetch -q --tags origin && git -C deps/dawn/src checkout -q "$DAWN_TAG"
    cmake -S deps/dawn/src -B deps/dawn/build -G "Unix Makefiles" \
      -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET="$MINOS" \
      -DDAWN_FETCH_DEPENDENCIES=ON -DDAWN_ENABLE_INSTALL=ON -DDAWN_BUILD_MONOLITHIC_LIBRARY=STATIC \
      -DDAWN_BUILD_SAMPLES=OFF -DDAWN_BUILD_TESTS=OFF -DTINT_BUILD_TESTS=OFF -DTINT_BUILD_CMD_TOOLS=OFF \
      -DDAWN_USE_GLFW=OFF -DDAWN_ENABLE_OPENGLES=OFF -DDAWN_ENABLE_DESKTOP_GL=OFF -DDAWN_ENABLE_VULKAN=OFF
    cmake --build deps/dawn/build -j "$(sysctl -n hw.ncpu)"
    cmake --install deps/dawn/build --prefix deps/dawn/sdk
  fi
fi
if [ ! -f deps/fonts/Inter-Regular.ttf ]; then
  TMP=$(mktemp -d)
  gh_dl rsms/inter "$INTER_TAG" Inter-4.1.zip "$TMP"
  (cd "$TMP" && unzip -q Inter-4.1.zip)
  cp "$TMP/extras/ttf/Inter-Regular.ttf" "$TMP/extras/ttf/Inter-Medium.ttf" deps/fonts/
  cp "$TMP/LICENSE.txt" deps/fonts/Inter-LICENSE.txt
  rm -rf "$TMP"
fi
echo "src/ui/deps ready"
