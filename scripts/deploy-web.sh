#!/bin/sh
# Builds the web version from a clean checkout of a ref (default: origin/main) and publishes it to
# https://3die.fr/3daw/ (VPS iori-vps, /var/www/3daw; Caddy route + COOP/COEP headers live in the
# iori repo's server_setup.sh). Run after every green push to main.
# Usage: scripts/deploy-web.sh [git-ref]
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
REF=${1:-origin/main}
git -C "$REPO" fetch -q origin
SHA=$(git -C "$REPO" rev-parse --short "$REF")
WORK=${TMPDIR:-/tmp}/3daw-web-$$
git -C "$REPO" worktree add --detach "$WORK" "$REF" >/dev/null
trap 'git -C "$REPO" worktree remove --force "$WORK" >/dev/null 2>&1 || true' EXIT
for d in src/ui/deps src/plugins/deps; do [ -e "$REPO/$d" ] && ln -s "$REPO/$d" "$WORK/$d"; done
(cd "$WORK" && zig build web)
OUT="$WORK/zig-out/web"
printf '{"commit":"%s","built":"%s"}\n' "$SHA" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$OUT/version.json"
# Cache-bust the entry points per commit (Caddy also sends no-cache).
sed -i '' "s/3daw\.js\"/3daw.js?v=$SHA\"/; s/<title>\([^<]*\)<\/title>/<title>\1 ($SHA)<\/title>/" "$OUT/index.html"
ssh iori-vps 'mkdir -p /var/www/3daw'
rsync -az --delete --exclude '__shots/' --exclude 'updates/' "$OUT/" iori-vps:/var/www/3daw/
echo "deployed $SHA → https://3die.fr/3daw/"
