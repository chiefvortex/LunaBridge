#!/usr/bin/env bash
set -euo pipefail

PREFIX="${PREFIX:-/usr/local}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SYSTEMD_USER="$HOME/.config/systemd/user"
SHARE_DIR="$PREFIX/share/lunabridge"

sudo install -d "$PREFIX/bin" "$SHARE_DIR"
sudo install -m 755 "$REPO_ROOT/build/lunabridge-daemon" "$PREFIX/bin/lunabridge-daemon"
sudo install -m 755 "$REPO_ROOT/build/lunabridge-ctl" "$PREFIX/bin/lunabridge-ctl"
sudo install -m 755 "$REPO_ROOT/build/lunabridge-probe" "$PREFIX/bin/lunabridge-probe"
sudo install -m 755 "$REPO_ROOT/build/lunabridge-mock" "$PREFIX/bin/lunabridge-mock"
sudo install -m 755 "$REPO_ROOT/native/ble-linux/luna_ble_bluez.py" "$PREFIX/bin/luna-ble-bluez"
sudo install -m 644 "$REPO_ROOT/webui/index.html" "$SHARE_DIR/index.html"

if [ -d /etc/modprobe.d ]; then
  sudo install -m 644 "$SCRIPT_DIR/v4l2loopback.conf" /etc/modprobe.d/lunabridge-v4l2loopback.conf
fi

mkdir -p "$SYSTEMD_USER"
sed "s|/usr/local/bin/lunabridge-daemon|$PREFIX/bin/lunabridge-daemon|g; s|/usr/local/share/lunabridge|$SHARE_DIR|g" \
  "$SCRIPT_DIR/lunabridge.service" > "$SYSTEMD_USER/lunabridge.service"

if command -v systemctl >/dev/null 2>&1; then
  systemctl --user daemon-reload || true
  systemctl --user enable --now lunabridge.service || true
fi
echo "Installed LunaBridge for Linux. Ensure v4l2loopback kernel module is loaded for /dev/video10."
