#!/bin/sh
# D194: fetches Surge XT's open-source engine (GPL-3.0-or-later,
# https://github.com/surge-synthesizer/surge) into src/synth/deps/ (git-ignored), pinned to a
# release tag + commit, shallow, with only the source submodules the engine needs: no JUCE, no
# GUI, no LuaJIT, no Python. src/synth/build_part.zig compiles it when present; without it 3DAW
# builds with the Synth Station's engine unavailable. Needs git (no GitHub login). About 1 GB on disk.
# The clone is then patched (patches/*.patch): realtime-safe lists and locks, fixed random seeds,
# LFO curves drawn in 3DAW. Run it again after an update that adds a patch: it applies what is new.
set -e
cd "$(dirname "$0")"
SURGE_TAG=v1.4.1
SURGE_REV=0e34802f99ecba745c374294f853ed0a860a510c
SUBS="libs/fmt libs/simde libs/tuning-library libs/oddsound-mts/MTS-ESP libs/pffft
libs/eurorack/eurorack libs/r8brain-free-src libs/zstd
libs/sst/sst-basic-blocks libs/sst/sst-cpputils libs/sst/sst-effects libs/sst/sst-filters
libs/sst/sst-plugininfra libs/sst/sst-waveshapers"
mkdir -p deps
if [ ! -d deps/surge/.git ]; then
  git clone -q --depth 1 --branch "$SURGE_TAG" https://github.com/surge-synthesizer/surge.git deps/surge
fi
[ "$(git -C deps/surge rev-parse HEAD)" = "$SURGE_REV" ] || { echo "Surge: wrong commit"; exit 1; }
# shellcheck disable=SC2086
git -C deps/surge submodule update -q --init --depth 1 $SUBS
# apply NAME DIR: apply patches/NAME.patch to deps/DIR once
apply() {
  P="$PWD/patches/$1.patch"
  if git -C "deps/$2" apply -R --check "$P" 2>/dev/null; then return; fi
  git -C "deps/$2" apply "$P" || { echo "Surge: patch $1 does not apply; delete src/synth/deps and run again"; exit 1; }
}
apply surge-1.4.1-3daw surge
apply surge-1.4.1-drawn-lfo surge
apply sst-basic-blocks-3daw surge/libs/sst/sst-basic-blocks
apply eurorack-3daw surge/libs/eurorack/eurorack
touch deps/.ready # last: build_part.zig takes a half-fetched folder as not there
echo "src/synth/deps ready: Surge XT $SURGE_TAG ($SURGE_REV)"
