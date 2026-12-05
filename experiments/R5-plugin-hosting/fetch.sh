#!/bin/sh
# Fetch pinned third-party sources into vendor/ (git-ignored). Licences: JUCE AGPL-3.0-only/commercial,
# bundled VST3 SDK 3.8 MIT, CLAP SDK MIT.
set -e
cd "$(dirname "$0")"
mkdir -p vendor
[ -d vendor/JUCE ] || git clone https://github.com/juce-framework/JUCE.git vendor/JUCE
git -C vendor/JUCE checkout -q 654bdbc7a9db0dae90849b44abe91f339e9f0768   # JUCE 9.0.6
[ -d vendor/clap ] || git clone https://github.com/free-audio/clap.git vendor/clap
git -C vendor/clap checkout -q a47f6ba                                     # CLAP 1.2.x
