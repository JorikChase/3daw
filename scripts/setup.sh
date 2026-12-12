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
for f in zig cmake rustup; do command -v $f >/dev/null || brew install $f; done
export PATH="$HOME/.cargo/bin:$(brew --prefix rustup)/bin:$PATH"
command -v cargo >/dev/null || rustup default stable
zig version | grep -q '^0\.16' || { echo "Need Zig 0.16 (found $(zig version)); try: brew upgrade zig"; exit 1; }
git pull --ff-only || echo "(could not pull; building the current checkout)"
sh src/ui/fetch-deps.sh
sh src/plugins/fetch-deps.sh
sh src/link/fetch-deps.sh   # D139 Ableton Link SDK (GPL-2.0-or-later)
TDAW_MINOS=$(sw_vers -productVersion | cut -d. -f1-2) sh scripts/package.sh HEAD
APP="$HOME/Applications/3DAW.app"
mkdir -p "$HOME/Applications"
if [ -d "$APP" ]; then mv "$APP" "$HOME/.Trash/3DAW-old-$(date +%Y%m%d%H%M%S).app"; fi
cp -R dist/3DAW.app "$APP"
echo "Installed $(defaults read "$APP/Contents/Info.plist" CFBundleVersion) at $APP"
open "$APP"
