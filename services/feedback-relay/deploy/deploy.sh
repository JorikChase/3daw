#!/usr/bin/env bash
# Upload + install the relay on the VPS from a dev machine (docs/feedback.md). Asks before
# touching the server. Usage: services/feedback-relay/deploy/deploy.sh [ssh-host, default iori-vps]
set -euo pipefail
HOST="${1:-iori-vps}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I "$HERE/test_relay.py" >/dev/null 2>&1 || { echo "relay tests fail: python3 -I $HERE/test_relay.py" >&2; exit 1; }
read -r -p "Deploy the 3DAW feedback relay to $HOST (installs a systemd service)? [y/N] " ok
[ "$ok" = y ] || exit 1
ssh "$HOST" 'mkdir -p /tmp/3daw-feedback-deploy'
rsync -a --delete --exclude __pycache__ --exclude 'test_*' "$HERE/" "$HOST:/tmp/3daw-feedback-deploy/"
ssh -t "$HOST" 'sudo bash /tmp/3daw-feedback-deploy/deploy/install.sh && rm -rf /tmp/3daw-feedback-deploy'
