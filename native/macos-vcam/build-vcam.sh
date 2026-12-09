#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PROJ="${SCRIPT_DIR}/LunaBridgeVCam.xcodeproj"
DERIVED="${REPO_ROOT}/build/vcam-derived"

TEAM_ID="${DEVELOPMENT_TEAM:-}"
if [ -z "${TEAM_ID}" ]; then
  TEAM_ID="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*Apple Development: .* (\([A-Z0-9]\{10\}\)).*/\1/p' \
    | head -n 1 || true)"
fi

if [ -z "${TEAM_ID}" ]; then
  echo "[lunabridge] No Apple Development signing identity found in Keychain." >&2
  echo "[lunabridge] Sign into Xcode -> Settings -> Accounts with your Apple Developer account, then re-run:" >&2
  echo "  bash native/macos-vcam/build-vcam.sh" >&2
  echo "  # or pass explicit team/bundle prefix:" >&2
  echo "  DEVELOPMENT_TEAM=YOURTEAMID LUNABRIDGE_HOST_BUNDLE_ID=com.yourorg.lunabridgevcam bash native/macos-vcam/build-vcam.sh" >&2
  exit 1
fi

HOST_BUNDLE_ID="${LUNABRIDGE_HOST_BUNDLE_ID:-com.${TEAM_ID}.lunabridgevcam}"
HOST_BUNDLE_ID="$(printf '%s' "${HOST_BUNDLE_ID}" | tr '[:upper:]' '[:lower:]')"

echo "[lunabridge] Building & signing LunaBridge Virtual Camera (Team=${TEAM_ID}, BundleID=${HOST_BUNDLE_ID})..."

xcodebuild \
  -project "${PROJ}" \
  -scheme LunaBridgeVirtualCamera \
  -configuration Release \
  -derivedDataPath "${DERIVED}" \
  DEVELOPMENT_TEAM="${TEAM_ID}" \
  LUNABRIDGE_HOST_BUNDLE_ID="${HOST_BUNDLE_ID}" \
  -allowProvisioningUpdates \
  build

APP_PATH="${DERIVED}/Build/Products/Release/LunaBridge Virtual Camera.app"
if [ ! -d "${APP_PATH}" ]; then
  echo "[lunabridge] Expected app not found at ${APP_PATH}" >&2
  exit 1
fi

mkdir -p /Applications >/dev/null 2>&1 || true
DEST_APP="/Applications/LunaBridge Virtual Camera.app"
rm -rf "${DEST_APP}"
cp -R "${APP_PATH}" "${DEST_APP}"

echo "[lunabridge] Installed: ${DEST_APP}"
echo "[lunabridge] Launching host app to register CoreMediaIO Camera Extension..."
open "${DEST_APP}"
