#!/bin/sh
# Two OS processes co-edit over iroh on this machine (NET=0: no relays; NET=1: n0 preset, A11)
# and must converge to byte-identical projects; the joiner fetches a 17 MB take by BLAKE3 hash.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
root="$here/../../.."
out="$here/out"; rm -rf "$out"; mkdir -p "$out/A" "$out/B"
(cd "$here/.." && cargo build --release --quiet)
cd "$root"
zig build-exe -O ReleaseSafe -lc \
  -framework SystemConfiguration -framework CoreFoundation -framework Foundation -framework Security \
  -liconv -lobjc \
  --dep collab --dep core -Mroot=src/collab/tools/peer.zig \
  --dep core -Mcollab=src/collab/root.zig -Mcore=src/core/root.zig \
  src/collab/target/release/libcollab.a --name peer -femit-bin="$out/peer"
NET=${NET:-0}
ROLE=A DIR="$out/A" TICKET="$out/ticket.txt" OUT="$out/A.txt" NET=$NET "$out/peer" & pa=$!
ROLE=B DIR="$out/B" TICKET="$out/ticket.txt" OUT="$out/B.txt" NET=$NET "$out/peer" & pb=$!
wait $pa; wait $pb
cmp "$out/A.txt" "$out/B.txt" && echo "PASS converged ($(wc -c < "$out/A.txt") bytes canonical)"
cmp "$out/A/media/take.wav" "$out/B/media/take.wav" && echo "PASS media identical"
ls -l "$out/peer" | awk '{print "peer binary:", $5, "bytes"}'
