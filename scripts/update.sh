#!/bin/sh
# D199: Fast incremental update for any Mac already set up with 3DAW.
# Pulls latest commits, rebuilds ONLY changed parts in-place (reusing .zig-cache,
# src/collab/target and dynamic deps), swaps ~/Applications/3DAW.app, and launches it.
#
# Usage:
#   sh scripts/update.sh            # pull + ReleaseFast incremental update + install
#   sh scripts/update.sh --dev      # hybrid dev build (audio ReleaseFast, UI Debug — fastest!)
#   sh scripts/update.sh --no-pull  # rebuild current checkout without git pull
#   sh scripts/update.sh --no-open  # install without launching
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO"

DEV=0
PULL=1
OPEN=1
for arg in "$@"; do
  case "$arg" in
    --dev) DEV=1 ;;
    --no-pull) PULL=0 ;;
    --no-open) OPEN=0 ;;
    *) echo "update.sh: unknown option $arg" >&2; exit 2 ;;
  esac
done

export PATH="$(brew --prefix zig@0.16 2>/dev/null)/bin:$HOME/.cargo/bin:$(brew --prefix rustup 2>/dev/null)/bin:$PATH"
if [ -z "${TDAW_MACOS_SDK:-}" ] && [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ]; then
  for d in /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk; do [ -d "$d" ] && TDAW_MACOS_SDK=$d; done
fi
[ -n "${TDAW_MACOS_SDK:-}" ] && { export TDAW_MACOS_SDK; export PATH="$REPO/tools/macos-sdk-shim:$PATH"; }

zig version | grep -q '^0\.16' || { echo "Need Zig 0.16; run sh scripts/setup.sh first" >&2; exit 1; }

if [ "$PULL" = "1" ]; then
  git pull --ff-only || echo "(could not pull; building current checkout)"
fi

MINOS=$(sw_vers -productVersion | cut -d. -f1-2)
if [ "$DEV" = "1" ]; then
  echo "Building 3DAW (hybrid -Ddev: ReleaseFast audio + Debug UI + dynamic deps)..."
  MACOSX_DEPLOYMENT_TARGET=$MINOS zig build app -Ddev=true -Dminos="$MINOS"
else
  echo "Building 3DAW (incremental ReleaseFast + dynamic deps)..."
  MACOSX_DEPLOYMENT_TARGET=$MINOS zig build app -Doptimize=ReleaseFast -Ddynamic_deps=true -Dminos="$MINOS"
fi

APP="$HOME/Applications/3DAW.app"
mkdir -p "$HOME/Applications"
TMP_APP="$HOME/Applications/.3DAW-new-$$.app"
rm -rf "$TMP_APP"
ditto zig-out/3DAW.app "$TMP_APP"
if [ -d "$APP" ]; then
  OLD_APP="$HOME/Applications/.3DAW-old-$$.app"
  rm -rf "$OLD_APP"
  mv "$APP" "$OLD_APP"
  mv "$TMP_APP" "$APP"
  rm -rf "$OLD_APP"
else
  mv "$TMP_APP" "$APP"
fi

echo "Updated 3DAW -> $(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString) (build $(defaults read "$APP/Contents/Info.plist" CFBundleVersion))"
[ "$OPEN" = "1" ] && open "$APP"
