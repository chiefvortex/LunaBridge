#!/usr/bin/env bash
set -euo pipefail

PREFIX="${PREFIX:-/usr/local}"
SYSTEMD_USER="$HOME/.config/systemd/user"

if command -v systemctl >/dev/null 2>&1; then
  systemctl --user disable --now lunabridge.service || true
fi
rm -f "$SYSTEMD_USER/lunabridge.service"
sudo rm -f "$PREFIX/bin/lunabridge-daemon" \
           "$PREFIX/bin/lunabridge-ctl" \
           "$PREFIX/bin/lunabridge-probe" \
           "$PREFIX/bin/lunabridge-mock" \
           "$PREFIX/bin/luna-ble-bluez"
sudo rm -rf "$PREFIX/share/lunabridge"
sudo rm -f /etc/modprobe.d/lunabridge-v4l2loopback.conf
echo "Uninstalled LunaBridge from Linux."
