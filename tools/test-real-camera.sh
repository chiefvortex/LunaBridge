#!/usr/bin/env bash
set -euo pipefail

# One-shot launcher for a real Insta360 Luna Ultra on macOS or Linux.
# On macOS, automatically wakes the camera and reads its Wi-Fi credentials over
# encrypted BLE (`BE80`) if `en0` is not already connected to `192.168.42.x`.

CAMERA_IP="${CAMERA_IP:-192.168.42.1}"
CAMERA_PORT="${CAMERA_PORT:-6666}"
HTTP_PORT="${HTTP_PORT:-8421}"
SHM_NAME="${SHM_NAME:-LunaBridgeFrames}"
WIFI_IF="${WIFI_IF:-en0}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if [ ! -x ./build/lunabridge-daemon ] || { [ "$(uname -s)" = "Darwin" ] && { [ ! -x ./build/luna-vt-decode ] || [ ! -x ./build/luna-ble-macos ]; }; }; then
  echo "Building LunaBridge binaries..."
  make build
  if [ "$(uname -s)" = "Darwin" ]; then
    make vt-macos ble-macos
  fi
fi

IF_INDEX="0"
if [ "$(uname -s)" = "Darwin" ]; then
  if ! ifconfig "$WIFI_IF" 2>/dev/null | grep -q "inet 192\.168\.42\."; then
    CREDS_FILE="$(mktemp /tmp/luna_wifi_creds.XXXXXX)"
    chmod 600 "$CREDS_FILE"
    trap 'rm -f "$CREDS_FILE"' EXIT
    echo "Waking Luna Ultra and reading Wi-Fi credentials over encrypted BLE..."
    ./build/lunabridge-probe --ble-pair ./build/luna-ble-macos --creds-out "$CREDS_FILE"
    if [ -s "$CREDS_FILE" ]; then
      SSID=$(sed -n '1p' "$CREDS_FILE")
      PASS=$(sed -n '2p' "$CREDS_FILE")
      echo "Joining $WIFI_IF to $SSID..."
      networksetup -setairportnetwork "$WIFI_IF" "$SSID" "$PASS" || true
      unset PASS
      rm -f "$CREDS_FILE"
      sleep 3
    fi
  fi
  IF_INDEX=$(./build/lunabridge-probe --wifi | awk -v dev="$WIFI_IF" '$2==dev{print $1; exit}')
  IF_INDEX="${IF_INDEX:-0}"
fi

echo "Active network adapters:"
./build/lunabridge-probe --wifi || true
echo ""
echo "Connecting to Luna Ultra at $CAMERA_IP:$CAMERA_PORT (ifIndex=$IF_INDEX, decoder=auto)..."
echo "Web UI: http://127.0.0.1:$HTTP_PORT  |  Live stream: http://127.0.0.1:$HTTP_PORT/mjpeg"

(sleep 2 && if command -v open >/dev/null 2>&1; then open "http://127.0.0.1:$HTTP_PORT"; fi) &

exec ./build/lunabridge-daemon \
  --ip "$CAMERA_IP" \
  --port "$CAMERA_PORT" \
  --if-index "$IF_INDEX" \
  --http-port "$HTTP_PORT" \
  --decoder=auto \
  --shm "$SHM_NAME" \
  --ndi "Luna Ultra"
