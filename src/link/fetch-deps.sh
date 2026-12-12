#!/bin/sh
# D139: fetches Ableton's open-source Link SDK (GPL-2.0-or-later, https://github.com/Ableton/link)
# into src/link/deps/ (git-ignored), pinned to a release tag + commit, with its asio-standalone
# submodule. Header-only C++: build.zig compiles the abl_link C binding from it when present;
# without it 3DAW builds with Link unavailable. Needs git (no GitHub login).
set -e
cd "$(dirname "$0")"
LINK_TAG=Link-4.1.1
LINK_REV=5ba907ae027a8c2ec8824463e37296dcefc5e9be   # Link-4.1.1
mkdir -p deps
if [ ! -d deps/link/.git ]; then
  git clone -q --branch "$LINK_TAG" https://github.com/Ableton/link.git deps/link
fi
git -C deps/link fetch -q --tags origin 2>/dev/null || true
git -C deps/link -c advice.detachedHead=false checkout -q "$LINK_REV"
[ "$(git -C deps/link rev-parse HEAD)" = "$LINK_REV" ] || { echo "Link: wrong commit"; exit 1; }
git -C deps/link submodule update -q --init --recursive modules/asio-standalone
echo "src/link/deps ready: Link $LINK_TAG ($LINK_REV), asio $(git -C deps/link/modules/asio-standalone rev-parse --short HEAD)"
