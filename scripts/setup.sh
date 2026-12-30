#!/bin/sh
# One-shot setup for a tester or contributor: installs build tools (Homebrew), fetches deps, builds
# 3DAW for THIS Mac's macOS version and installs ~/Applications/3DAW.app. Re-run to update.
# Never uses sudo. Apple Silicon (Intel untested), macOS 13+. On macOS < 26 the first run builds
# Dawn (WebGPU) from source: 20-60 min once, cached after that.
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO"
command -v brew >/dev/null || { echo "Install Homebrew first: https://brew.sh"; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "Run: xcode-select --install  (Command Line Tools), then re-run"; exit 1; }
for f in cmake rustup; do command -v $f >/dev/null || brew install $f; done
# 3DAW pins Zig 0.16 (0.17 changed std.Build); Homebrew's plain `zig` is now 0.17, so use the keg.
zig version 2>/dev/null | grep -q '^0\.16' || { brew list zig@0.16 >/dev/null 2>&1 || brew install zig@0.16; }
export PATH="$(brew --prefix zig@0.16 2>/dev/null)/bin:$HOME/.cargo/bin:$(brew --prefix rustup)/bin:$PATH"
command -v cargo >/dev/null || rustup default stable
# macOS 27's SDK breaks Zig 0.16's bundled libc++ (INFINITY undeclared). If a 26.x SDK is installed,
# answer Zig's `xcrun --show-sdk-path` with it through tools/macos-sdk-shim.
if [ -z "${TDAW_MACOS_SDK:-}" ] && [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ]; then
  for d in /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk; do [ -d "$d" ] && TDAW_MACOS_SDK=$d; done
fi
[ -n "${TDAW_MACOS_SDK:-}" ] && { export TDAW_MACOS_SDK; export PATH="$REPO/tools/macos-sdk-shim:$PATH"; echo "Building against $TDAW_MACOS_SDK"; }
zig version | grep -q '^0\.16' || { echo "Need Zig 0.16 (found $(zig version)); try: brew install zig@0.16"; exit 1; }
git pull --ff-only || echo "(could not pull; building the current checkout)"
sh src/ui/fetch-deps.sh
sh src/plugins/fetch-deps.sh
sh src/link/fetch-deps.sh   # D139 Ableton Link SDK (GPL-2.0-or-later)
[ -n "${TDAW_NO_SYNTH:-}" ] || sh src/synth/fetch-deps.sh   # D194 Synth Station engine
# D199: build IN-PLACE with dynamic deps so .zig-cache and src/collab/target stay warm on updates.
MINOS=$(sw_vers -productVersion | cut -d. -f1-2)
MACOSX_DEPLOYMENT_TARGET=$MINOS zig build app -Doptimize=ReleaseFast -Ddynamic_deps=true -Dminos="$MINOS"
APP="$HOME/Applications/3DAW.app"
mkdir -p "$HOME/Applications"
if [ -d "$APP" ]; then mv "$APP" "$HOME/.Trash/3DAW-old-$(date +%Y%m%d%H%M%S).app"; fi
ditto zig-out/3DAW.app "$APP"
echo "Installed $(defaults read "$APP/Contents/Info.plist" CFBundleVersion) at $APP"
open "$APP"
