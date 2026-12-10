#!/usr/bin/env bash
# Install / update the 3DAW feedback relay ON THE VPS (run as root from the uploaded folder).
# Idempotent. Does not create or print any token: /etc/3daw-feedback.env is created from the
# example only when missing, and the service is enabled but not started until a token is in it.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 missing (apt install python3)" >&2; exit 1; }

id 3daw-feedback &>/dev/null || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin 3daw-feedback
install -d -m 0755 -o root -g root /opt/3daw-feedback
install -m 0644 -o root -g root "$HERE/../relay.py" /opt/3daw-feedback/relay.py
install -d -m 0750 -o 3daw-feedback -g 3daw-feedback /var/www/3daw-feedback
if [ ! -f /etc/3daw-feedback.env ]; then
    install -m 0600 -o root -g root "$HERE/feedback.env.example" /etc/3daw-feedback.env
    echo "created /etc/3daw-feedback.env from the example: put the fine-grained token in it (docs/feedback.md)"
fi
chmod 600 /etc/3daw-feedback.env
install -m 0644 -o root -g root "$HERE/3daw-feedback.service" /etc/systemd/system/3daw-feedback.service
systemctl daemon-reload
systemctl enable 3daw-feedback >/dev/null
if grep -q '^FEEDBACK_GITHUB_TOKEN=.\+' /etc/3daw-feedback.env; then
    systemctl restart 3daw-feedback
    sleep 1
    curl -fsS http://127.0.0.1:3011/3daw/feedback/health && echo
    echo "3daw-feedback running on 127.0.0.1:3011"
else
    echo "token not set yet: service enabled, not started (systemctl restart 3daw-feedback after editing the env file)"
fi
echo "Caddy: add deploy/Caddyfile.snippet to the 3die.fr block (above the /3daw/* file server), then reload Caddy"
