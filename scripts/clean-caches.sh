#!/bin/sh
# Frees disk: removes regenerable build output (.zig-cache, zig-out, collab target) from thread
# worktrees whose branch is already merged into main. Source files and commits are never touched.
# Usage: scripts/clean-caches.sh [--all]   (--all: every worktree, merged or not)
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
ALL=${1:-}
for wt in "$REPO"/.claude/worktrees/*/; do
  b=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")
  if [ "$ALL" != "--all" ]; then
    head=$(git -C "$wt" rev-parse HEAD 2>/dev/null || echo "")
    # skip unmerged work, freshly branched (active) threads, and dirty trees
    git -C "$REPO" merge-base --is-ancestor "$head" main 2>/dev/null || continue
    [ "$head" = "$(git -C "$REPO" rev-parse main)" ] && continue
    [ -n "$(git -C "$wt" status --porcelain 2>/dev/null | head -1)" ] && continue
    # skip anything touched in the last 3 hours
    [ -n "$(find "$wt/.zig-cache" -maxdepth 1 -mmin -180 2>/dev/null | head -1)" ] && continue
  fi
  rm -rf "$wt/.zig-cache" "$wt/zig-out" "$wt/src/collab/target"
  echo "cleaned $b"
done
df -h "$REPO" | tail -1
