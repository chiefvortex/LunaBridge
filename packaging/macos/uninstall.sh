#!/usr/bin/env bash
set -euo pipefail

PREFIX="${PREFIX:-/usr/local}"
LAUNCH_AGENTS="$HOME/Library/LaunchAgents"

launchctl unload "$LAUNCH_AGENTS/com.lunabridge.daemon.plist" 2>/dev/null || true
rm -f "$LAUNCH_AGENTS/com.lunabridge.daemon.plist"
sudo rm -f "$PREFIX/bin/lunabridge-daemon" \
           "$PREFIX/bin/lunabridge-ctl" \
           "$PREFIX/bin/lunabridge-probe" \
           "$PREFIX/bin/lunabridge-mock" \
           "$PREFIX/bin/luna-ble-macos"
sudo rm -rf "$PREFIX/share/lunabridge"
echo "Uninstalled LunaBridge from macOS."
