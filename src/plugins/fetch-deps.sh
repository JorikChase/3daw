#!/bin/sh
# WS-P: fetches JUCE 9.0.6 into src/plugins/deps/ (git-ignored) and builds the VST3/AU shim
# deps/build/libtdaw_pluginhost.dylib (C ABI over JUCE headless hosting + editor embedding).
# Licences: JUCE AGPL-3.0-only/commercial (D42), bundled VST3 SDK 3.8 MIT. CLAP needs nothing:
# its ABI is declared by hand in clap_abi.zig.
# Needs git + cmake + Apple clang (Command Line Tools are enough).
set -e
cd "$(dirname "$0")"
JUCE_REV=654bdbc7a9db0dae90849b44abe91f339e9f0768   # JUCE 9.0.6 (as measured in R5)
mkdir -p deps
if [ ! -d deps/JUCE ]; then
  LOCAL=../../experiments/R5-plugin-hosting/vendor/JUCE
  if [ -d "$LOCAL/.git" ]; then git clone -q "$LOCAL" deps/JUCE; else git clone -q https://github.com/juce-framework/JUCE.git deps/JUCE; fi
fi
git -C deps/JUCE checkout -q "$JUCE_REV" 2>/dev/null || { git -C deps/JUCE fetch -q https://github.com/juce-framework/JUCE.git && git -C deps/JUCE checkout -q "$JUCE_REV"; }
cmake -S shim -B deps/build -DCMAKE_BUILD_TYPE=Release -DTDAW_WITH_EDITOR=ON >/dev/null
cmake --build deps/build -j 8
echo "src/plugins/deps ready: deps/build/libtdaw_pluginhost.dylib"
