#!/usr/bin/env bash
set -euo pipefail

# Build, Developer-ID sign, package, and optionally notarize LunaBridge-macOS.dmg
# for public GitHub Releases so end users do NOT need an Apple Developer account.
#
# Usage:
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   DEVELOPMENT_TEAM="TEAMID" \
#   [NOTARY_PROFILE="AC_PASSWORD_PROFILE"] \
#   bash packaging/macos/release-dmg.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PROJ="${REPO_ROOT}/native/macos-vcam/LunaBridgeVCam.xcodeproj"
DERIVED="${REPO_ROOT}/build/release-derived"
STAGE_DIR="${REPO_ROOT}/build/dmg-stage"
OUT_DMG="${REPO_ROOT}/build/LunaBridge-macOS.dmg"

TEAM_ID="${DEVELOPMENT_TEAM:-}"
SIGN_ID="${SIGN_IDENTITY:-}"

if [ -z "${TEAM_ID}" ] || [ -z "${SIGN_ID}" ]; then
  echo "Usage: DEVELOPMENT_TEAM=<TEAM_ID> SIGN_IDENTITY=\"Developer ID Application: ...\" [NOTARY_PROFILE=<keychain-profile>] bash $0" >&2
  exit 1
fi

echo "[release-dmg] Building CleverLang & Swift native binaries..."
cd "${REPO_ROOT}"
make build vt-macos ble-macos

HOST_BUNDLE_ID="${LUNABRIDGE_HOST_BUNDLE_ID:-org.lunabridge.vcam}"
echo "[release-dmg] Archiving & signing LunaBridge.app (Team=${TEAM_ID}, BundleID=${HOST_BUNDLE_ID})..."
xcodebuild \
  -project "${PROJ}" \
  -scheme LunaBridgeVirtualCamera \
  -configuration Release \
  -derivedDataPath "${DERIVED}" \
  DEVELOPMENT_TEAM="${TEAM_ID}" \
  CODE_SIGN_IDENTITY="${SIGN_ID}" \
  LUNABRIDGE_HOST_BUNDLE_ID="${HOST_BUNDLE_ID}" \
  -allowProvisioningUpdates \
  build

APP_SRC="${DERIVED}/Build/Products/Release/LunaBridge Virtual Camera.app"
rm -rf "${STAGE_DIR}" "${OUT_DMG}"
mkdir -p "${STAGE_DIR}"
cp -R "${APP_SRC}" "${STAGE_DIR}/LunaBridge.app"
ln -s /Applications "${STAGE_DIR}/Applications"

mkdir -p "${STAGE_DIR}/LunaBridge.app/Contents/Helpers"
for bin in lunabridge-daemon luna-vt-decode luna-ble-macos; do
  cp -f "${REPO_ROOT}/build/${bin}" "${STAGE_DIR}/LunaBridge.app/Contents/Helpers/${bin}"
  chmod +x "${STAGE_DIR}/LunaBridge.app/Contents/Helpers/${bin}"
  codesign --force --timestamp --options runtime --sign "${SIGN_ID}" "${STAGE_DIR}/LunaBridge.app/Contents/Helpers/${bin}"
done

SYSX="$(find "${STAGE_DIR}/LunaBridge.app/Contents/Library/SystemExtensions" -maxdepth 1 -name '*.systemextension' | head -n 1 || true)"
if [ -n "${SYSX}" ]; then
  codesign --force --timestamp --preserve-metadata=entitlements --options runtime --sign "${SIGN_ID}" "${SYSX}"
fi
codesign --force --timestamp --preserve-metadata=entitlements --options runtime --sign "${SIGN_ID}" "${STAGE_DIR}/LunaBridge.app"

hdiutil create -volname "LunaBridge" -srcfolder "${STAGE_DIR}" -ov -format UDZO "${OUT_DMG}"

if [ -n "${NOTARY_PROFILE:-}" ]; then
  echo "[release-dmg] Submitting ${OUT_DMG} for Apple notarization (profile=${NOTARY_PROFILE})..."
  xcrun notarytool submit "${OUT_DMG}" --keychain-profile "${NOTARY_PROFILE}" --wait
  xcrun stapler staple "${OUT_DMG}"
  echo "[release-dmg] Stapled notarization ticket cleanly."
else
  echo "[release-dmg] Built ${OUT_DMG} (pass NOTARY_PROFILE=<profile> to notarize & staple before uploading to GitHub Releases)."
fi
