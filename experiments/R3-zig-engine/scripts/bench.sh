#!/bin/sh
# R3 benchmark matrix. Output is capped at -30 dBFS by the engine. ~3 minutes.
# Usage: scripts/bench.sh [seconds-per-run]   (run from experiments/R3-zig-engine)

S=${1:-15}
zig build
BIN=./zig-out/bin/r3
$BIN info 2>&1
for B in 64 128 256; do
  $BIN run --mode sine --buffer $B --seconds 5 --swap-ms 10 2>&1 | grep RESULT
  for L in 0 0.5 0.8; do
    $BIN run --mode all --buffer $B --seconds $S --load $L --swap-ms 10 2>&1 | grep RESULT
  done
  $BIN latency --buffer $B 2>&1 | grep -E "RESULT|WARNING|measured RTL"
done
$BIN offline --seconds 60 2>&1 | grep RESULT
