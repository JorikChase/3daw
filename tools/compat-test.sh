#!/bin/sh
# R32 two-build multiplayer test (`zig build test-compat`, part of `zig build test`).
# Builds peers from two git revisions and runs them against each other over iroh on this
# machine (local addresses only, no relays):
#   (a) OLD = the last commit before the version handshake (or $COMPAT_OLD_REF) vs this tree:
#       new host + old guest  -> the guest is refused (it gets an "update 3DAW" notice), the
#                                host's project is untouched;
#       old host + new guest  -> the guest refuses the host before sending anything.
#   (b) this tree vs this tree built as a simulated newer build (new field, enum value, device
#       kind, entity kind, project blob; src/collab/compat_kit.zig), both directions:
#       they co-edit, nothing either wrote is lost, edits merge, no update is rejected, and both
#       end with byte-identical canonical projects.
# Saved-file round trips of unknown data are unit tests (src/io/project_file.zig "R32").
# Cache: $COMPAT_CACHE (default .zig-cache/compat): the old worktree, its cargo target, peers.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
cache="${COMPAT_CACHE:-$root/.zig-cache/compat}"
old_ref="${COMPAT_OLD_REF:-4c96dea}" # main just before the handshake (R32)
mkdir -p "$cache"
cd "$root"

if ! git rev-parse --verify -q "$old_ref^{commit}" >/dev/null 2>&1; then
  echo "SKIP compat: $old_ref is not in this repository"; exit 0
fi

link_flags="-lc -framework SystemConfiguration -framework CoreFoundation -framework Foundation -framework Security -liconv -lobjc"

# ---- old peer (pre-handshake main), built once per ref
old_sha="$(git rev-parse --short "$old_ref^{commit}")"
old_wt="$cache/old-$old_sha"
old_peer="$cache/peer-old-$old_sha"
if [ ! -x "$old_peer" ]; then
  if [ ! -d "$old_wt/src" ]; then
    git worktree add --force --detach "$old_wt" "$old_sha" >/dev/null 2>&1
  fi
  # warm the old crate's cargo cache from ours (APFS clone; dependencies are identical)
  if [ ! -d "$cache/old-target" ] && [ -d "$root/src/collab/target" ]; then cp -cR "$root/src/collab/target" "$cache/old-target" 2>/dev/null || true; fi
  (cd "$old_wt/src/collab" && CARGO_TARGET_DIR="$cache/old-target" cargo build --release --quiet)
  (cd "$old_wt" && zig build-exe -O ReleaseSafe $link_flags \
    --dep collab --dep core -Mroot=src/collab/tools/peer.zig \
    --dep core -Mcollab=src/collab/root.zig -Mcore=src/core/root.zig \
    "$cache/old-target/release/libcollab.a" --name peer -femit-bin="$old_peer")
fi

# ---- this tree: a normal and a simulated newer peer
(cd src/collab && cargo build --release --quiet)
for v in new future; do
  if [ "$v" = future ]; then f=true; else f=false; fi
  printf 'pub const future = %s;\n' "$f" > "$cache/opts-$v.zig"
  zig build-exe -O ReleaseSafe $link_flags \
    --dep collab --dep core --dep compat_opts -Mroot=src/collab/tools/compat_peer.zig \
    --dep core -Mcollab=src/collab/root.zig -Mcore=src/core/root.zig -Mcompat_opts="$cache/opts-$v.zig" \
    src/collab/target/release/libcollab.a --name "peer-$v" -femit-bin="$cache/peer-$v" \
    --cache-dir "$root/.zig-cache" --global-cache-dir "${ZIG_GLOBAL_CACHE_DIR:-$HOME/.cache/zig}"
done

fail=0
scen() { echo "== $1"; d="$cache/run/$1"; rm -rf "$d"; mkdir -p "$d/A" "$d/B"; }

# (a1) new host, old guest
scen a1-new-host-old-guest
ROLE=host EXPECT=refuse-old DIR="$d/A" TICKET="$d/ticket" OUT="$d/A.txt" USER_ID=ana OTHER=ben "$cache/peer-new" & ph=$!
ROLE=B DIR="$d/B" TICKET="$d/ticket" OUT="$d/B.txt" "$old_peer" >"$d/old.log" 2>&1 & po=$!
wait $ph || fail=1
wait $po && { echo "FAIL old guest finished a session it should never have got"; fail=1; } || echo "  old guest stopped (expected): $(tail -1 "$d/old.log")"

# (a2) old host, new guest
scen a2-old-host-new-guest
ROLE=A DIR="$d/A" TICKET="$d/ticket" OUT="$d/A.txt" "$old_peer" >"$d/old.log" 2>&1 & po=$!
ROLE=guest EXPECT=host-old DIR="$d/B" TICKET="$d/ticket" OUT="$d/B.txt" USER_ID=ben OTHER=ana "$cache/peer-new" || fail=1
kill $po 2>/dev/null || true; wait $po 2>/dev/null || true

# (b) this tree vs a simulated newer build, both directions
for pair in "future new" "new future"; do
  set -- $pair
  scen "b-$1-host-$2-guest"
  ROLE=host DIR="$d/A" TICKET="$d/ticket" OUT="$d/A.txt" USER_ID=ana OTHER=ben "$cache/peer-$1" & ph=$!
  ROLE=guest DIR="$d/B" TICKET="$d/ticket" OUT="$d/B.txt" USER_ID=ben OTHER=ana "$cache/peer-$2" & pg=$!
  wait $ph || fail=1
  wait $pg || fail=1
  if cmp -s "$d/A.txt" "$d/B.txt"; then echo "  PASS converged ($(wc -c < "$d/A.txt") bytes canonical)"; else echo "FAIL canonical projects differ"; fail=1; fi
done

if [ $fail -ne 0 ]; then echo "compat: FAILED"; exit 1; fi
echo "compat: all PASS (override COMPAT_OLD_REF or set COMPAT_R32_REF=a683270 to test real older R32 tags)"
