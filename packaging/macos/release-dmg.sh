#!/usr/bin/env bash
set -euo pipefail

# Build, Developer-ID sign, package, and optionally notarize LunaBridge-macOS.dmg
# for public GitHub Releases so end users do NOT need an Apple Developer account.
#
# Usage:
#   DEVELOPMENT_TEAM="TEAMID" \
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   [HOST_PROVISION_PROFILE="/path/to/profile.provisionprofile"] \
#   [NOTARY_PROFILE="lunabridge-notary"] \
#   bash packaging/macos/release-dmg.sh

export PATH="${HOME}/.local/bin:${PATH}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PROJ="${REPO_ROOT}/native/macos-vcam/LunaBridgeVCam.xcodeproj"
DERIVED="${REPO_ROOT}/build/release-derived"
STAGE_DIR="${REPO_ROOT}/build/dmg-stage"
OUT_DMG="${REPO_ROOT}/build/LunaBridge-macOS.dmg"

TEAM_ID="${DEVELOPMENT_TEAM:-}"
SIGN_ID="${SIGN_IDENTITY:-}"
HOST_BUNDLE_ID="${LUNABRIDGE_HOST_BUNDLE_ID:-org.lunabridge.vcam}"
HOST_PROFILE="${HOST_PROVISION_PROFILE:-}"
ARCH_NAME="$(uname -m)"

if [ -z "${TEAM_ID}" ] || [ -z "${SIGN_ID}" ]; then
  echo "Usage: DEVELOPMENT_TEAM=<TEAM_ID> SIGN_IDENTITY=\"Developer ID Application: ...\" [HOST_PROVISION_PROFILE=<path>] [NOTARY_PROFILE=<profile>] bash $0" >&2
  exit 1
fi

if [ -z "${HOST_PROFILE}" ]; then
  HOST_PROFILE="$(python3 - "${TEAM_ID}" "${HOST_BUNDLE_ID}" <<'PY'
import glob, os, plistlib, subprocess, sys
team_id, bundle_id = sys.argv[1], sys.argv[2]
want_app_id = f"{team_id}.{bundle_id}"
search_dirs = [
    os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles"),
    os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles"),
]
for d in search_dirs:
    for path in sorted(glob.glob(os.path.join(d, "*.provisionprofile")), key=os.path.getmtime, reverse=True):
        try:
            raw = subprocess.check_output(["security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL)
            pl = plistlib.loads(raw)
        except Exception:
            continue
        teams = pl.get("TeamIdentifier") or []
        ents = pl.get("Entitlements") or {}
        if (team_id in teams
                and pl.get("ProvisionsAllDevices") is True
                and ents.get("com.apple.application-identifier") == want_app_id
                and ents.get("com.apple.developer.system-extension.install") is True):
            print(path)
            sys.exit(0)
PY
)"
fi

if [ -z "${HOST_PROFILE}" ] || [ ! -f "${HOST_PROFILE}" ]; then
  echo "[release-dmg] Error: Developer ID provisioning profile with system-extension.install for ${TEAM_ID}.${HOST_BUNDLE_ID} not found." >&2
  echo "[release-dmg] Pass HOST_PROVISION_PROFILE=/path/to/LunaBridge_Developer_ID.provisionprofile" >&2
  exit 1
fi

echo "[release-dmg] Building CleverLang & Swift native binaries..."
cd "${REPO_ROOT}"
make build vt-macos ble-macos wifi-macos

echo "[release-dmg] Building Release LunaBridge.app (Arch=${ARCH_NAME}, Team=${TEAM_ID}, BundleID=${HOST_BUNDLE_ID})..."
xcodebuild \
  -project "${PROJ}" \
  -scheme LunaBridgeVirtualCamera \
  -configuration Release \
  -derivedDataPath "${DERIVED}" \
  ARCHS="${ARCH_NAME}" \
  ONLY_ACTIVE_ARCH=YES \
  DEVELOPMENT_TEAM="${TEAM_ID}" \
  LUNABRIDGE_HOST_BUNDLE_ID="${HOST_BUNDLE_ID}" \
  LUNA_TEAM_PREFIX="${TEAM_ID}." \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  clean build

APP_SRC="${DERIVED}/Build/Products/Release/LunaBridge Virtual Camera.app"
rm -rf "${STAGE_DIR}" "${OUT_DMG}"
mkdir -p "${STAGE_DIR}"
cp -R "${APP_SRC}" "${STAGE_DIR}/LunaBridge.app"
ln -s /Applications "${STAGE_DIR}/Applications"

mkdir -p "${STAGE_DIR}/LunaBridge.app/Contents/Helpers"
for bin in lunabridge-daemon luna-vt-decode luna-ble-macos luna-wifi-macos; do
  cp -f "${REPO_ROOT}/build/${bin}" "${STAGE_DIR}/LunaBridge.app/Contents/Helpers/${bin}"
  chmod +x "${STAGE_DIR}/LunaBridge.app/Contents/Helpers/${bin}"
  codesign --force --timestamp --options runtime --sign "${SIGN_ID}" "${STAGE_DIR}/LunaBridge.app/Contents/Helpers/${bin}"
done

EXT_ENT="${DERIVED}/ext-devid.entitlements"
cat > "${EXT_ENT}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
	<key>com.apple.security.network.client</key>
	<true/>
</dict>
</plist>
EOF

HOST_ENT="${DERIVED}/host-devid.entitlements"
cat > "${HOST_ENT}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.application-identifier</key>
	<string>${TEAM_ID}.${HOST_BUNDLE_ID}</string>
	<key>com.apple.developer.team-identifier</key>
	<string>${TEAM_ID}</string>
	<key>com.apple.developer.system-extension.install</key>
	<true/>
</dict>
</plist>
EOF

SYSX="$(find "${STAGE_DIR}/LunaBridge.app/Contents/Library/SystemExtensions" -maxdepth 1 -name '*.systemextension' | head -n 1 || true)"
if [ -n "${SYSX}" ]; then
  rm -f "${SYSX}/Contents/embedded.provisionprofile"
  codesign --force --timestamp --entitlements "${EXT_ENT}" --options runtime --sign "${SIGN_ID}" "${SYSX}"
fi

cp -f "${HOST_PROFILE}" "${STAGE_DIR}/LunaBridge.app/Contents/embedded.provisionprofile"
codesign --force --timestamp --entitlements "${HOST_ENT}" --options runtime --sign "${SIGN_ID}" "${STAGE_DIR}/LunaBridge.app"
codesign --verify --deep --strict --verbose=2 "${STAGE_DIR}/LunaBridge.app"

NOTARY_ARGS=()
if [ -n "${NOTARY_PROFILE:-}" ]; then
  NOTARY_ARGS=(--keychain-profile "${NOTARY_PROFILE}")
elif [ -n "${NOTARY_KEY:-}" ] && [ -n "${NOTARY_KEY_ID:-}" ] && [ -n "${NOTARY_ISSUER:-}" ]; then
  NOTARY_ARGS=(--key "${NOTARY_KEY}" --key-id "${NOTARY_KEY_ID}" --issuer "${NOTARY_ISSUER}")
fi

if [ "${#NOTARY_ARGS[@]}" -gt 0 ]; then
  APP_ZIP="${DERIVED}/LunaBridge-app.zip"
  rm -f "${APP_ZIP}"
  ditto -c -k --keepParent "${STAGE_DIR}/LunaBridge.app" "${APP_ZIP}"
  echo "[release-dmg] Notarizing LunaBridge.app..."
  xcrun notarytool submit "${APP_ZIP}" "${NOTARY_ARGS[@]}" --wait
  xcrun stapler staple "${STAGE_DIR}/LunaBridge.app"
  rm -f "${APP_ZIP}"
fi

hdiutil create -volname "LunaBridge" -srcfolder "${STAGE_DIR}" -ov -format UDZO "${OUT_DMG}"
codesign --force --timestamp --sign "${SIGN_ID}" "${OUT_DMG}"

if [ "${#NOTARY_ARGS[@]}" -gt 0 ]; then
  echo "[release-dmg] Submitting ${OUT_DMG} for Apple notarization..."
  xcrun notarytool submit "${OUT_DMG}" "${NOTARY_ARGS[@]}" --wait
  xcrun stapler staple "${OUT_DMG}"
  spctl -a -vvv -t exec "${STAGE_DIR}/LunaBridge.app"
  spctl -a -vvv -t open --context context:primary-signature "${OUT_DMG}"
  echo "[release-dmg] Stapled & Gatekeeper-verified ${OUT_DMG}."
else
  echo "[release-dmg] Built ${OUT_DMG} (pass NOTARY_PROFILE=<profile> or NOTARY_KEY/NOTARY_KEY_ID/NOTARY_ISSUER to notarize & staple)."
fi
