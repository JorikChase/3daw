#!/bin/bash
# One-command plug-in harvest for the old M3 Mac, where the paid plug-ins are installed
# (docs/m3-harvest.md, R29 §4.4, D180):
#   1. check the machine (macOS, Zig 0.16, the SDK shim on macOS 27, the JUCE host library);
#   2. git pull and build;
#   3. plugcheck (this Mac's sets and installed plug-ins; skipped if it already ran here),
#      plugharvest (every backed-up state → its parameters), plugspec (state formats);
#   4. summary, then copy the results to the IORI SSD so they reach the M1.
# Idempotent and resumable: run it again after a stop or an activation; finished devices and
# finished plug-ins are skipped.
#
#   scripts/m3-harvest.sh                 # the whole thing
#   scripts/m3-harvest.sh --dry-run       # checks and plan only: loads nothing, writes nothing
#   options: --no-pull --no-copy --allow-licence-prompting --recheck --out <dir> --ssd <dir>
set -u
cd "$(dirname "$0")/.." || exit 1
REPO=$PWD

OUT="$HOME/Documents/3DAW plugin check"
SSD="/Volumes/IORI/3DAW plugin check"
DRY=0; PULL=1; COPY=1; RECHECK=0; LIC=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --no-pull) PULL=0 ;;
    --no-copy) COPY=0 ;;
    --recheck) RECHECK=1 ;;
    --allow-licence-prompting) LIC=(--allow-licence-prompting) ;;
    --out) shift; OUT="$1" ;;
    --ssd) shift; SSD="$1" ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "unknown option: $1 (see --help)"; exit 2 ;;
  esac
  shift
done

T0=$(date +%s)
step() { printf '\n== %s  [%s, %d min in]\n' "$1" "$(date +%H:%M)" $((($(date +%s) - T0) / 60)); }
die() { printf '\nSTOP: %s\n' "$1"; exit 1; }
run() { if [ $DRY = 1 ]; then printf '  (dry run) would run: %s\n' "$*"; else "$@"; fi; }

# ------------------------------------------------------------------ 1. the machine
step "Checking this Mac"
MACOS=$(sw_vers -productVersion); MAJOR=${MACOS%%.*}
echo "  macOS $MACOS on $(uname -m)"
command -v zig >/dev/null || die "Zig is not installed. Install Zig 0.16 (brew install zig@0.16) and run this again."
ZV=$(zig version); echo "  Zig $ZV"
case "$ZV" in 0.16.*) ;; *) die "3DAW needs Zig 0.16.x (found $ZV)." ;; esac
if [ "$MAJOR" -ge 27 ]; then
  SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk 2>/dev/null | sort -V | tail -1)
  [ -n "$SDK" ] || die "macOS $MACOS needs the macOS 26 SDK for Zig 0.16 (Command Line Tools: /Library/Developer/CommandLineTools/SDKs/MacOSX26.x.sdk)."
  export PATH="$REPO/tools/macos-sdk-shim:$PATH" TDAW_MACOS_SDK="$SDK"
  echo "  SDK shim on: $SDK"
fi
for d in /opt/homebrew/opt/rustup/bin "$HOME/.cargo/bin"; do [ -d "$d" ] && PATH="$d:$PATH"; done
export PATH

# ------------------------------------------------------------------ 2. pull + build
step "Updating 3DAW"
if [ $PULL = 1 ] && [ $DRY = 0 ]; then
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "  local changes in the checkout: not pulling (the build uses them as they are)"
  else
    git pull --ff-only || echo "  git pull failed (offline?): building what is here"
  fi
else echo "  not pulling"; fi
if [ ! -f src/plugins/deps/build/libtdaw_pluginhost.dylib ]; then
  echo "  The VST3/AU host library is not built yet: building it (clones JUCE 9 once, needs cmake)."
  run sh src/plugins/fetch-deps.sh || die "building the plug-in host library failed (see above)."
fi
step "Building (a few minutes the first time)"
OPT=-Doptimize=ReleaseFast
zig build plugharvest-install plugspec-install $OPT || die "the build failed (see above)."
echo "  built"

# ------------------------------------------------------------------ 3. the three tools
mkdir -p "$OUT" 2>/dev/null || true
INDEX="$OUT/state-backup/index.tsv"
DRYF=(); [ $DRY = 1 ] && DRYF=(--dry-run)

step "1/3 plugcheck: your sets and this Mac's plug-ins (read-only)"
if [ -f "$INDEX" ] && [ $RECHECK = 0 ]; then
  echo "  already ran here ($(($(wc -l < "$INDEX") - 1)) backed-up states); --recheck to run it again"
else
  [ -d /Volumes/IORI ] || echo "  note: the IORI SSD is not mounted; only ~/Desktop/sound is read"
  run zig build plugcheck $OPT -- --out "$OUT" || die "plugcheck failed."
fi

step "2/3 plugharvest: every saved state → its parameters (sandboxed, offline, no windows)"
if [ -f "$INDEX" ]; then
  zig build plugharvest $OPT -- --out "$OUT" ${LIC[@]+"${LIC[@]}"} ${DRYF[@]+"${DRYF[@]}"} || echo "  plugharvest stopped with an error; run this script again to continue"
else echo "  no state backup yet (plugcheck has not run): nothing to harvest"; fi

step "3/3 plugspec: how each plug-in writes its parameters (no user data)"
zig build plugspec $OPT -- --out "$OUT" ${LIC[@]+"${LIC[@]}"} ${DRYF[@]+"${DRYF[@]}"} || echo "  plugspec stopped with an error; run this script again to continue"

# ------------------------------------------------------------------ 4. summary + copy
step "Summary"
if [ -f "$OUT/harvest/index.tsv" ]; then
  echo "  harvest (devices by status):"
  tail -n +2 "$OUT/harvest/index.tsv" | cut -f5 | sed 's/ (.*//' | sort | uniq -c | sort -rn | sed 's/^/    /'
  ACT=$(tail -n +2 "$OUT/harvest/index.tsv" | cut -f3,5 | grep -i activation | cut -f1 | sort -u)
  [ -n "$ACT" ] && printf '  needs activation (activate it in its own app or in Live, then run this again):\n%s\n' "$(echo "$ACT" | sed 's/^/    /')"
fi
NS=$(ls "$OUT/specs/"*.json 2>/dev/null | wc -l | tr -d ' ')
echo "  specs: $NS plug-ins in $OUT/specs/"

if [ $COPY = 1 ]; then
  step "Copying the results to the SSD"
  if [ -d "$(dirname "$SSD")" ]; then
    run mkdir -p "$SSD"
    run rsync -a "$OUT/" "$SSD/" && echo "  copied to $SSD"
  else
    echo "  the IORI SSD is not mounted: plug it in and run this again (finished work is not redone)"
  fi
fi
printf '\nDone in %d min. Results (private: they name your songs): %s\n' $((($(date +%s) - T0) / 60)) "$OUT"
