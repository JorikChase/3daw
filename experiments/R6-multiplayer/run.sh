#!/bin/sh
# Two local processes co-edit a toy project over iroh, then compare their final documents.
# MODE=0 (default): local-only, relays and address lookup off -> no traffic leaves this machine.
# MODE=1: iroh N0 preset (contacts n0's DNS/pkarr server and public relays). Opt-in only.
set -e
cd "$(dirname "$0")"
OUT=${OUT_DIR:-out}; mkdir -p "$OUT"; rm -f "$OUT"/* ticket.txt ticket.tmp
MODE=${MODE:-0}
ROLE=A TICKET=ticket.txt OUT="$OUT/state_A.json" MODE=$MODE ./peer > "$OUT/A.log" 2>&1 &
PA=$!
ROLE=B TICKET=ticket.txt OUT="$OUT/state_B.json" MODE=$MODE ./peer > "$OUT/B.log" 2>&1 &
PB=$!
wait $PA; wait $PB
cat "$OUT/A.log" "$OUT/B.log"
rm -f ticket.txt
if cmp -s "$OUT/state_A.json" "$OUT/state_B.json"; then
  echo "CONVERGED: identical documents ($(wc -c < "$OUT/state_A.json") bytes)"
else
  echo "DIVERGED"; exit 1
fi
grep -q "failures=0" "$OUT/A.log" && grep -q "failures=0" "$OUT/B.log" && echo "ALL CHECKS PASS"
