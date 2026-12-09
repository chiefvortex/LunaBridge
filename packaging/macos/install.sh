#!/usr/bin/env bash
set -euo pipefail

PREFIX="${PREFIX:-/usr/local}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
LAUNCH_AGENTS="$HOME/Library/LaunchAgents"
SHARE_DIR="$PREFIX/share/lunabridge"

echo "Installing LunaBridge binaries to $PREFIX/bin ..."
sudo install -d "$PREFIX/bin"
sudo install -m 755 "$REPO_ROOT/build/lunabridge-daemon" "$PREFIX/bin/lunabridge-daemon"
sudo install -m 755 "$REPO_ROOT/build/lunabridge-probe" "$PREFIX/bin/lunabridge-probe"
if [ -f "$REPO_ROOT/build/luna-ble-macos" ]; then
  sudo install -m 755 "$REPO_ROOT/build/luna-ble-macos" "$PREFIX/bin/luna-ble-macos"
fi
if [ -f "$REPO_ROOT/build/luna-vt-decode" ]; then
  sudo install -m 755 "$REPO_ROOT/build/luna-vt-decode" "$PREFIX/bin/luna-vt-decode"
fi

mkdir -p "$LAUNCH_AGENTS"
sed "s|/usr/local/bin/lunabridge-daemon|$PREFIX/bin/lunabridge-daemon|g" \
  "$SCRIPT_DIR/com.lunabridge.daemon.plist" > "$LAUNCH_AGENTS/com.lunabridge.daemon.plist"

launchctl unload "$LAUNCH_AGENTS/com.lunabridge.daemon.plist" 2>/dev/null || true
launchctl load "$LAUNCH_AGENTS/com.lunabridge.daemon.plist"
echo "Installed and started com.lunabridge.daemon. Open http://127.0.0.1:8421"
