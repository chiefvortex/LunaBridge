#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_SRC="$SCRIPT_DIR/com.lunabridge.control.sdPlugin"
SD_PLUGINS="$HOME/Library/Application Support/com.elgato.StreamDeck/Plugins"

mkdir -p "$SD_PLUGINS"
rm -rf "$SD_PLUGINS/com.lunabridge.control.sdPlugin"
cp -R "$PLUGIN_SRC" "$SD_PLUGINS/com.lunabridge.control.sdPlugin"
echo "Installed Stream Deck plugin to $SD_PLUGINS/com.lunabridge.control.sdPlugin"
echo "Restart the Elgato Stream Deck app to load LunaBridge."
