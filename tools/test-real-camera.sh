#!/usr/bin/env bash
set -euo pipefail

# Quick launch helper for testing LunaBridge against a physical Insta360 Luna Ultra on macOS/Linux.
# 1. Power on your Luna Ultra and join its Wi-Fi hotspot on this machine (camera listens on 192.168.42.1:6666),
#    OR pass CAMERA_IP=<ip> ./tools/test-real-camera.sh
# 2. This starts lunabridge-daemon with native hardware VideoToolbox decoding + local Web UI + NDI (if installed).

CAMERA_IP="${CAMERA_IP:-192.168.42.1}"
CAMERA_PORT="${CAMERA_PORT:-6666}"
HTTP_PORT="${HTTP_PORT:-8421}"
SHM_NAME="${SHM_NAME:-LunaBridgeFrames}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if [ ! -x ./build/lunabridge-daemon ] || { [ "$(uname -s)" = "Darwin" ] && [ ! -x ./build/luna-vt-decode ]; }; then
  echo "Building binaries..."
  make build
  if [ "$(uname -s)" = "Darwin" ]; then
    make vt-macos ble-macos
  fi
fi

echo "Active network adapters:"
./build/lunabridge-probe --wifi || true
echo ""
echo "Connecting to Luna Ultra at $CAMERA_IP:$CAMERA_PORT (decoder=auto)..."
echo "Web UI will open at http://127.0.0.1:$HTTP_PORT  |  Live stream: http://127.0.0.1:$HTTP_PORT/mjpeg"

(sleep 2 && if command -v open >/dev/null 2>&1; then open "http://127.0.0.1:$HTTP_PORT"; fi) &

exec ./build/lunabridge-daemon \
  --ip "$CAMERA_IP" \
  --port "$CAMERA_PORT" \
  --http-port "$HTTP_PORT" \
  --decoder=auto \
  --shm "$SHM_NAME" \
  --ndi "Luna Ultra"
