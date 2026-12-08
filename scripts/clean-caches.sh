#!/bin/sh
# Frees disk: removes regenerable build output (.zig-cache, zig-out, collab target) from thread
# worktrees whose branch is already merged into main. Source files and commits are never touched.
# Usage: scripts/clean-caches.sh [--all]   (--all: every worktree, merged or not)
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
ALL=${1:-}
for wt in "$REPO"/.claude/worktrees/*/; do
  b=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")
  if [ "$ALL" != "--all" ] && ! git -C "$REPO" merge-base --is-ancestor "$(git -C "$wt" rev-parse HEAD)" main 2>/dev/null; then continue; fi
  rm -rf "$wt/.zig-cache" "$wt/zig-out" "$wt/src/collab/target"
  echo "cleaned $b"
done
df -h "$REPO" | tail -1
