#!/usr/bin/env bash
set -euo pipefail

export PATH="${HOME}/.local/bin:${PATH}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PROJ="${SCRIPT_DIR}/LunaBridgeVCam.xcodeproj"
DERIVED="${REPO_ROOT}/build/vcam-derived"

if ! command -v xcodebuild >/dev/null 2>&1 || ! xcodebuild -version >/dev/null 2>&1; then
  echo "[lunabridge] Error: full Xcode is required (install Xcode and run sudo xcode-select -s /Applications/Xcode.app/Contents/Developer)." >&2
  exit 1
fi

NEED_BUILD=0
for bin in lunabridge-daemon luna-vt-decode luna-ble-macos luna-wifi-macos; do
  if [ ! -x "${REPO_ROOT}/build/${bin}" ]; then
    NEED_BUILD=1
  fi
done
if [ "${NEED_BUILD}" -eq 1 ]; then
  if ! command -v clever >/dev/null 2>&1; then
    echo "[lunabridge] Error: CleverLang ('clever') was not found in PATH or ~/.local/bin. Install CleverLang >= 0.2.1 from https://cleverlang.org/" >&2
    exit 1
  fi
  echo "[lunabridge] Building helper binaries..."
  make -C "${REPO_ROOT}" build vt-macos ble-macos wifi-macos
fi

SIGN_HASH="${SIGN_IDENTITY:-}"
TEAM_ID="${DEVELOPMENT_TEAM:-}"
HOST_PROVISION_PROFILE="${HOST_PROVISION_PROFILE:-}"
XCODE_TEAM_INFO="$(python3 - <<'PY'
import os, plistlib
p = os.path.expanduser("~/Library/Preferences/com.apple.dt.Xcode.plist")
paid = []
free = []
if os.path.exists(p):
    try:
        with open(p, "rb") as f:
            pl = plistlib.load(f)
        by_id = pl.get("IDEProvisioningTeamByIdentifier", {})
        for _, entries in by_id.items():
            if not isinstance(entries, list):
                continue
            for item in entries:
                tid = str(item.get("teamID", "")).strip()
                tname = str(item.get("teamName", "")).strip()
                is_free = bool(item.get("isFreeProvisioningTeam", True))
                if tid:
                    (free if is_free else paid).append((tid, tname, is_free))
    except Exception:
        pass
if paid:
    tid, tname, _ = paid[0]
    print(f"0|{tid}|{tname}")
elif free:
    tid, tname, _ = free[0]
    print(f"1|{tid}|{tname}")
else:
    print("0||")
PY
)"
IS_FREE_TEAM="${XCODE_TEAM_INFO%%|*}"
REST_INFO="${XCODE_TEAM_INFO#*|}"
XCODE_TEAM_ID="${REST_INFO%%|*}"
XCODE_TEAM_NAME="${REST_INFO#*|}"

if [ -z "${TEAM_ID}" ]; then
  DEV_ID_LINE="$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application:" | head -n 1 || true)"
  if [ -n "${DEV_ID_LINE}" ]; then
    TEAM_ID="$(printf '%s' "${DEV_ID_LINE}" | sed -n 's/.*(\([A-Z0-9]\{10\}\)).*/\1/p')"
  fi
fi

if [ -z "${TEAM_ID}" ] && [ -n "${XCODE_TEAM_ID}" ]; then
  TEAM_ID="${XCODE_TEAM_ID}"
fi

if [ -z "${TEAM_ID}" ]; then
  TEAM_ID="$(security find-certificate -c "Apple Development" -p 2>/dev/null \
    | openssl x509 -noout -subject 2>/dev/null \
    | sed -n 's/.*OU=\([A-Z0-9]\{10\}\).*/\1/p' \
    | head -n 1 || true)"
fi

if [ -z "${SIGN_HASH}" ] && [ -n "${HOST_PROVISION_PROFILE}" ] && [ -f "${HOST_PROVISION_PROFILE}" ]; then
  SIGN_HASH="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -v tid="${TEAM_ID}" '/Developer ID Application:/ && (tid == "" || index($0, "(" tid ")") > 0) {print $2; exit}' || true)"
fi

if [ -z "${SIGN_HASH}" ]; then
  if [ -n "${TEAM_ID}" ]; then
    SIGN_HASH="$(security find-certificate -a -c "Apple Development" -Z -p 2>/dev/null \
      | awk -v tid="${TEAM_ID}" '/SHA-1 hash:/{h=$3} /BEGIN CERT/,/END CERT/{c=c $0 "\n"} /END CERT/{cmd="printf %s \"" c "\" | openssl x509 -noout -subject 2>/dev/null"; cmd | getline subj; close(cmd); if (index(subj, "OU=" tid) > 0) {print h; exit}; c=""}' || true)"
  fi
  if [ -z "${SIGN_HASH}" ]; then
    SIGN_HASH="$(security find-identity -p codesigning 2>/dev/null \
      | sed -n 's/^[[:space:]]*[0-9]*) \([0-9A-F]\{40\}\) "Apple Development: .*/\1/p' \
      | head -n 1 || true)"
  fi
fi

if [ "${IS_FREE_TEAM}" = "1" ] && [ -n "${TEAM_ID}" ]; then
  echo "[lunabridge] Note: Xcode currently caches Team ${TEAM_ID} (${XCODE_TEAM_NAME}) as isFreeProvisioningTeam=1 (Personal Team)."
fi

bundle_helpers() {
  local app_path="$1"
  mkdir -p "${app_path}/Contents/Helpers"
  for bin in lunabridge-daemon luna-vt-decode luna-ble-macos luna-wifi-macos; do
    if [ ! -x "${REPO_ROOT}/build/${bin}" ]; then
      echo "[lunabridge] Error: missing required helper binary ${REPO_ROOT}/build/${bin}" >&2
      exit 1
    fi
    cp -f "${REPO_ROOT}/build/${bin}" "${app_path}/Contents/Helpers/${bin}"
    chmod +x "${app_path}/Contents/Helpers/${bin}"
  done
}

build_unsigned() {
  echo "[lunabridge] Building self-contained LunaBridge.app (host stage + MJPEG/OBS bridge, no CMIOExtension provisioning)..."
  xcodebuild \
    -project "${PROJ}" \
    -scheme LunaBridgeVirtualCamera \
    -configuration Release \
    -derivedDataPath "${DERIVED}" \
    CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
    build
  APP_PATH="${DERIVED}/Build/Products/Release/LunaBridge Virtual Camera.app"
  rm -rf "${APP_PATH}/Contents/Library/SystemExtensions"
  bundle_helpers "${APP_PATH}"
  if [ "${LUNA_DEV_SIGN:-1}" != "0" ] && [ -n "${SIGN_HASH}" ]; then
    echo "[lunabridge] Signing host LunaBridge.app + helpers with stable Apple Development identity (${SIGN_HASH}) for persistent macOS Bluetooth TCC..."
    for bin in "${APP_PATH}/Contents/Helpers/"*; do
      codesign --force --options runtime --sign "${SIGN_HASH}" "${bin}"
    done
    codesign --force --options runtime --identifier org.lunabridge.vcam --sign "${SIGN_HASH}" "${APP_PATH}"
  else
    codesign --force --deep --identifier org.lunabridge.vcam --sign - "${APP_PATH}"
  fi
}

SIGNED_OK=0
if [ "${LUNA_DEV_SIGN:-1}" != "0" ] && [ -n "${TEAM_ID}" ] && [ -n "${SIGN_HASH}" ]; then
  HOST_BUNDLE_ID="${LUNABRIDGE_HOST_BUNDLE_ID:-org.lunabridge.vcam}"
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
    LUNA_TEAM_PREFIX="${TEAM_ID}." \
    -allowProvisioningUpdates \
    build; then
    APP_PATH="${DERIVED}/Build/Products/Release/LunaBridge Virtual Camera.app"
    codesign -d --entitlements "${DERIVED}/host-signed.entitlements" --xml "${APP_PATH}"
    bundle_helpers "${APP_PATH}"
    for bin in "${APP_PATH}/Contents/Helpers/"*; do
      codesign --force --options runtime --sign "${SIGN_HASH}" "${bin}"
    done
    codesign --force --entitlements "${DERIVED}/host-signed.entitlements" --options runtime --sign "${SIGN_HASH}" "${APP_PATH}"
    SIGNED_OK=1
  else
    echo "[lunabridge] Signed CMIOExtension provisioning failed for Team ${TEAM_ID} (Personal Team lacks System Extension capability). Refresh Xcode -> Settings -> Apple Accounts -> Download Manual Profiles after Apple confirms paid activation, then re-run: bash native/macos-vcam/build-vcam.sh --args --activate"
  fi
fi

if [ "${SIGNED_OK}" -eq 0 ]; then
  build_unsigned
fi

DEST_APP="${DEST_APP:-/Applications/LunaBridge.app}"
pkill -f "LunaBridge.app/Contents/MacOS/LunaBridge" >/dev/null 2>&1 || true
pkill -f "lunabridge-daemon" >/dev/null 2>&1 || true
sleep 0.5
rm -rf "${DEST_APP}"
cp -R "${APP_PATH}" "${DEST_APP}"
echo "[lunabridge] Installed: ${DEST_APP}"
open "${DEST_APP}" "$@"
