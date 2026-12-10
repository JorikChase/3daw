#!/bin/sh
# Waits until the window server renders real Liquid Glass (it falls back to a frosted slab at
# times, see R22 §Capture), then captures the measurement sets; re-checks each set afterwards.
# usage: watch.sh <out dir> <subjects,comma,separated> [max minutes]
set -u
cd "$(dirname "$0")"
OUT=$1; SUBJ=$2; MAX=${3:-60}
probe() { rm -rf "$OUT/.probe"; GT_ONSCREEN=1 ./gt "$OUT/.probe" lines10__capClear >/dev/null 2>&1
  ./tools/sharpness "$OUT/.probe/lines10__capClear@2x.png" | cut -f1; }
end=$(( $(date +%s) + MAX * 60 ))
for s in $(echo "$SUBJ" | tr , ' '); do
  while :; do
    v=$(probe); echo "$(date +%H:%M:%S) probe $v ($s)"
    if [ "$(echo "$v > 0.08" | bc)" = 1 ]; then
      GT_ONSCREEN=1 GT_APPEARANCE=light ./gt "$OUT" --measure "$s" >/dev/null 2>&1
      v2=$(probe); echo "$(date +%H:%M:%S) after $s: $v2"
      if [ "$(echo "$v2 > 0.08" | bc)" = 1 ]; then echo "OK $s"; break; fi
      echo "glass fell back during $s, retrying"
    fi
    [ "$(date +%s)" -gt "$end" ] && { echo "TIMEOUT at $s"; exit 1; }
    sleep 60
  done
done
echo "ALL DONE"
