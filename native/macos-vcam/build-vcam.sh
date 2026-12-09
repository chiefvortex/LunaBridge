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

bundle_helpers() {
  local app_path="$1"
  mkdir -p "${app_path}/Contents/Helpers"
  for bin in lunabridge-daemon luna-vt-decode luna-ble-macos; do
    if [ -f "${REPO_ROOT}/build/${bin}" ]; then
      cp -f "${REPO_ROOT}/build/${bin}" "${app_path}/Contents/Helpers/${bin}"
      chmod +x "${app_path}/Contents/Helpers/${bin}"
    fi
  done
}

if [ -n "${TEAM_ID}" ]; then
  HOST_BUNDLE_ID="${LUNABRIDGE_HOST_BUNDLE_ID:-com.${TEAM_ID}.lunabridgevcam}"
  HOST_BUNDLE_ID="$(printf '%s' "${HOST_BUNDLE_ID}" | tr '[:upper:]' '[:lower:]')"
  echo "[lunabridge] Building & signing LunaBridge.app (Team=${TEAM_ID}, BundleID=${HOST_BUNDLE_ID})..."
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
  bundle_helpers "${APP_PATH}"
  # Re-sign inside-out after bundling Contents/Helpers
  SIGN_ID="$(security find-identity -v -p codesigning | grep "${TEAM_ID}" | head -n 1 | awk -F'"' '{print $2}')"
  if [ -n "${SIGN_ID}" ]; then
    codesign --force --options runtime --sign "${SIGN_ID}" "${APP_PATH}/Contents/Helpers/"*
    codesign --force --preserve-metadata=entitlements --options runtime --sign "${SIGN_ID}" "${APP_PATH}"
  fi
else
  echo "[lunabridge] No Apple Development cert in Keychain -> building self-contained unsigned LunaBridge.app (preview + menu bar works; CMIOExtension requires an Apple Development cert)."
  xcodebuild \
    -project "${PROJ}" \
    -scheme LunaBridgeVirtualCamera \
    -configuration Release \
    -derivedDataPath "${DERIVED}" \
    CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
    build
  APP_PATH="${DERIVED}/Build/Products/Release/LunaBridge Virtual Camera.app"
  bundle_helpers "${APP_PATH}"
  codesign --force --deep --sign - "${APP_PATH}"
fi

DEST_APP="/Applications/LunaBridge.app"
rm -rf "${DEST_APP}"
cp -R "${APP_PATH}" "${DEST_APP}"
echo "[lunabridge] Installed: ${DEST_APP}"
open "${DEST_APP}"
