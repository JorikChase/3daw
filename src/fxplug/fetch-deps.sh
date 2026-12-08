#!/bin/sh
# D71: fetches the SDKs clap-wrapper needs into src/fxplug/deps/ (git-ignored), pinned.
# Licences: CLAP MIT, clap-wrapper MIT, VST3 SDK 3.8+ MIT, AudioUnitSDK Apache-2.0 (all AGPL-3 OK).
set -e
cd "$(dirname "$0")"
mkdir -p deps
get() { # dir url rev
  [ -d "deps/$1/.git" ] || git clone -q "$2" "deps/$1"
  git -C "deps/$1" fetch -q origin && git -C "deps/$1" checkout -q "$3"
}
# the SDK versions clap-wrapper itself pins (cmake/base_sdks.cmake)
get clap https://github.com/free-audio/clap.git 1.2.10
get clap-wrapper https://github.com/free-audio/clap-wrapper.git c3a2531
get AudioUnitSDK https://github.com/apple/AudioUnitSDK.git AudioUnitSDK-1.1.0
get vst3sdk https://github.com/steinbergmedia/vst3sdk.git v3.8.0_build_66
git -C deps/vst3sdk submodule update --init -q base pluginterfaces public.sdk cmake
echo "src/fxplug/deps ready"
