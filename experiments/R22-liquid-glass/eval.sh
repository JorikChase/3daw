#!/bin/sh
# R22 evaluation: renders 3DAW's glass (zig build r22-glass) and Lens's GLASS look (its own
# `--still` mode, run read-only from ~/Desktop/code/lens) over the exact captured backdrops, and
# scores both against Apple's capture (tools/metricstool: CIEDE2000 ΔE, SSIM inside the glass).
#
#   eval.sh <capture root> <work dir> <subject> <profile> <w> <h> <radius> <backdrop dir> <spec>...
# <capture root>/<backdrop dir>/<spec>.png is the backdrop alone; <capture root>/<subject>/<spec>.png
# is Apple's glass over it. Prints a table and writes heatmaps to <work dir>.
set -eu
cd "$(dirname "$0")"
ROOT=$1; WORK=$2; SUBJ=$3; PROF=$4; SW=$5; SH=$6; RAD=$7; BGD=$8; shift 8
REPO=$(cd ../.. && pwd)
LENS=${LENS:-$HOME/Desktop/code/lens}
mkdir -p "$WORK"
CASES="$WORK/cases_$SUBJ.txt"; : > "$CASES"
for spec in "$@"; do
  ./tools/rawtool "$ROOT/$BGD/$spec.png" "$WORK/bg_$spec.rgba" >/dev/null
  echo "$WORK/bg_$spec.rgba $WORK/ours_${SUBJ}_$spec.rgba $PROF 200 120 $SW $SH $RAD" >> "$CASES"
done
(cd "$REPO" && zig build r22-glass -- "$CASES" 2>&1 | grep "r22:" || true)
# Lens: one frame at the same place (its state format: centre, half size, radius in points)
printf '{"version":2,"mode":"GLASS","lenses":[[200,120,%s,%s,%s]],"strokes":[]}' "$(echo "$SW/2" | bc -l)" "$(echo "$SH/2" | bc -l)" "$RAD" > "$WORK/lens_state.json"
PATCH="$(pwd)/lens-patch/Shaders.metal"
SETS="--set thickness=51 --set bevel=20 --set magnify=0 --set saturation=1 --set tint=0 --set shadow=0 --set dispersion=0 --set frost=0.6 --set rim=1"
printf "%-14s %22s   %22s   %22s\n" "backdrop" "3DAW  dE mean/p95  SSIM" "Lens  dE mean/p95  SSIM" "Lens+R22 dE mean/p95 SSIM"
for spec in "$@"; do
  ./tools/rawtool --png "$WORK/ours_${SUBJ}_$spec.rgba" 800 480 "$WORK/ours_${SUBJ}_$spec.png"
  o=$(./tools/metricstool "$ROOT/$SUBJ/$spec.png" "$WORK/ours_${SUBJ}_$spec.png" "$SW" "$SH" "$RAD" "$WORK/heat_ours_${SUBJ}_$spec.png")
  l="-"
  if [ -x "$LENS/Lens" ]; then
    (cd "$LENS" && ./Lens --still "$ROOT/$BGD/$spec.png" --out "$WORK/lens_${SUBJ}_$spec.png" --mode glass --state "$WORK/lens_state.json" --shaders "$LENS/Shaders.metal" >/dev/null 2>&1) && \
      l=$(./tools/metricstool "$ROOT/$SUBJ/$spec.png" "$WORK/lens_${SUBJ}_$spec.png" "$SW" "$SH" "$RAD" "$WORK/heat_lens_${SUBJ}_$spec.png")
  fi
  p="-"
  if [ -x "$LENS/Lens" ]; then
    (cd "$LENS" && ./Lens --still "$ROOT/$BGD/$spec.png" --out "$WORK/lensp_${SUBJ}_$spec.png" --mode glass --state "$WORK/lens_state.json" --shaders "$PATCH" $SETS >/dev/null 2>&1) && \
      p=$(./tools/metricstool "$ROOT/$SUBJ/$spec.png" "$WORK/lensp_${SUBJ}_$spec.png" "$SW" "$SH" "$RAD")
  fi
  f() { echo $1 | awk '{if (NF>1) printf "%5.2f %6.2f  %.3f", $1, $2, $4; else print "-"}'; }
  printf "%-14s %22s   %22s   %22s\n" "$spec" "$(f "$o")" "$(f "$l")" "$(f "$p")"
done
