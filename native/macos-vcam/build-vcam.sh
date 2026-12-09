#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PROJ="${SCRIPT_DIR}/LunaBridgeVCam.xcodeproj"
DERIVED="${REPO_ROOT}/build/vcam-derived"

SIGN_HASH="${SIGN_IDENTITY:-}"
TEAM_ID="${DEVELOPMENT_TEAM:-}"

if [ -z "${SIGN_HASH}" ]; then
  SIGN_HASH="$(security find-identity -p codesigning 2>/dev/null \
    | sed -n 's/^[[:space:]]*[0-9]*) \([0-9A-F]\{40\}\) "Apple Development: .*/\1/p' \
    | head -n 1 || true)"
fi

if [ -z "${TEAM_ID}" ] && [ -n "${SIGN_HASH}" ]; then
  TEAM_ID="$(security find-certificate -c "Apple Development" -p 2>/dev/null \
    | openssl x509 -noout -subject 2>/dev/null \
    | sed -n 's/.*OU=\([A-Z0-9]\{10\}\).*/\1/p' \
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

build_unsigned() {
  echo "[lunabridge] Building self-contained ad-hoc LunaBridge.app (no CMIOExtension signing)..."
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
}

SIGNED_OK=0
if [ "${LUNA_DEV_SIGN:-1}" != "0" ] && [ -n "${TEAM_ID}" ] && [ -n "${SIGN_HASH}" ]; then
  HOST_BUNDLE_ID="${LUNABRIDGE_HOST_BUNDLE_ID:-com.${TEAM_ID}.lunabridgevcam}"
  HOST_BUNDLE_ID="$(printf '%s' "${HOST_BUNDLE_ID}" | tr '[:upper:]' '[:lower:]')"
  echo "[lunabridge] Building & signing LunaBridge.app (Team=${TEAM_ID}, Cert=${SIGN_HASH}, BundleID=${HOST_BUNDLE_ID})..."
  if xcodebuild \
    -project "${PROJ}" \
    -scheme LunaBridgeVirtualCamera \
    -configuration Release \
    -derivedDataPath "${DERIVED}" \
    DEVELOPMENT_TEAM="${TEAM_ID}" \
    CODE_SIGN_IDENTITY="Apple Development" \
    LUNABRIDGE_HOST_BUNDLE_ID="${HOST_BUNDLE_ID}" \
    -allowProvisioningUpdates \
    build; then
    APP_PATH="${DERIVED}/Build/Products/Release/LunaBridge Virtual Camera.app"
    bundle_helpers "${APP_PATH}"
    for bin in "${APP_PATH}/Contents/Helpers/"*; do
      codesign --force --options runtime --sign "${SIGN_HASH}" "${bin}"
    done
    SYSX="$(find "${APP_PATH}/Contents/Library/SystemExtensions" -maxdepth 1 -name '*.systemextension' | head -n 1 || true)"
    if [ -n "${SYSX}" ]; then
      codesign --force --preserve-metadata=entitlements --options runtime --sign "${SIGN_HASH}" "${SYSX}"
    fi
    codesign --force --preserve-metadata=entitlements --options runtime --sign "${SIGN_HASH}" "${APP_PATH}"
    SIGNED_OK=1
  else
    echo "[lunabridge] Signed CMIOExtension provisioning failed (e.g. Apple still sees Team ${TEAM_ID} as a Personal Team). Falling back to ad-hoc LunaBridge.app without System Extension..."
  fi
fi

if [ "${SIGNED_OK}" -eq 0 ]; then
  build_unsigned
fi

DEST_APP="/Applications/LunaBridge.app"
rm -rf "${DEST_APP}"
cp -R "${APP_PATH}" "${DEST_APP}"
echo "[lunabridge] Installed: ${DEST_APP}"
open "${DEST_APP}" "$@"
