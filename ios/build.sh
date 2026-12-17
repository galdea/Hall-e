#!/usr/bin/env bash
set -euo pipefail

IOS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$IOS_DIR/.." && pwd)"
DESTINATION="${1:-device}"
APP_NAME="Imba"
BUNDLE_ID="cl.gabriel.hall-e.ios"
APP_DIR="$REPO_DIR/dist/ios/Imba.app"
IPA_PATH="$REPO_DIR/dist/ios/Imba.ipa"
SDK_NAME="iphoneos"
TARGET="arm64-apple-ios17.0"

case "$DESTINATION" in
  device)
    SDK_NAME="iphoneos"
    TARGET="arm64-apple-ios17.0"
    ;;
  simulator)
    SDK_NAME="iphonesimulator"
    case "$(uname -m)" in
      arm64) TARGET="arm64-apple-ios17.0-simulator" ;;
      x86_64) TARGET="x86_64-apple-ios17.0-simulator" ;;
      *) echo "Unsupported simulator host architecture: $(uname -m)" >&2; exit 2 ;;
    esac
    ;;
  *)
    echo "Usage: $0 [device|simulator]" >&2
    exit 2
    ;;
esac

if [[ "$DESTINATION" == "simulator" && ( -n "${PROFILE:-}" || -n "${SIGN_ID:-}" ) ]]; then
  echo "PROFILE and SIGN_ID signing is supported only for device builds." >&2
  exit 2
fi
if [[ -n "${PROFILE:-}" && -z "${SIGN_ID:-}" ]] || [[ -z "${PROFILE:-}" && -n "${SIGN_ID:-}" ]]; then
  echo "Set both PROFILE and SIGN_ID to sign a device build." >&2
  exit 2
fi

if [[ -z "${HALLE_ACCOUNT_ORIGIN:-}" ]]; then
  echo "Set HALLE_ACCOUNT_ORIGIN to the HTTPS account service origin." >&2
  exit 2
fi
python3 - "$HALLE_ACCOUNT_ORIGIN" <<'PYCODE'
import sys
from urllib.parse import urlsplit
u = urlsplit(sys.argv[1])
if u.scheme != 'https' or not u.hostname or u.username or u.password or u.query or u.fragment or u.path not in ('', '/'):
    raise SystemExit('HALLE_ACCOUNT_ORIGIN must be an HTTPS origin without credentials or a path.')
PYCODE

SDK_PATH="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
SWIFT_SOURCES=("$IOS_DIR"/*.swift)
if [[ ! -e "${SWIFT_SOURCES[0]}" ]]; then
  echo "No Swift sources found in $IOS_DIR" >&2
  exit 1
fi

rm -rf "$APP_DIR"
rm -f "$IPA_PATH"
mkdir -p "$APP_DIR"
cp "$IOS_DIR/Info.plist" "$APP_DIR/Info.plist"
python3 - "$APP_DIR/Info.plist" "$HALLE_ACCOUNT_ORIGIN" <<'PYCODE'
import plistlib, sys
with open(sys.argv[1], 'rb') as f: info = plistlib.load(f)
info['HALLEAccountOrigin'] = sys.argv[2]
with open(sys.argv[1], 'wb') as f: plistlib.dump(info, f)
PYCODE

EXTRA_SWIFT_FLAGS=()
if [[ "${IMBA_SYNTHETIC_QA:-0}" == "1" ]]; then
  EXTRA_SWIFT_FLAGS+=(-D IMBA_SYNTHETIC_QA)
fi

xcrun --sdk "$SDK_NAME" swiftc \
  -sdk "$SDK_PATH" \
  -target "$TARGET" \
  -swift-version 5 \
  -parse-as-library \
  ${EXTRA_SWIFT_FLAGS[@]+"${EXTRA_SWIFT_FLAGS[@]}"} \
  "${SWIFT_SOURCES[@]}" \
  -framework SwiftUI \
  -framework AVFoundation \
  -framework EventKit \
  -framework Security \
  -o "$APP_DIR/$APP_NAME"

ICON_SOURCE="$REPO_DIR/docs/store/android/imba-context-play-icon-512.png"
FONT_SOURCE="$REPO_DIR/Sources/HallE/Resources/Grafito/ImbaContextSans.ttf"
FONT_LICENSE="$REPO_DIR/Sources/HallE/Resources/Grafito/OFL.txt"
for required in "$ICON_SOURCE" "$FONT_SOURCE" "$FONT_LICENSE"; do
  if [[ ! -f "$required" ]]; then
    echo "Required app resource is missing: $required" >&2
    exit 1
  fi
done
sips -s format png -z 1024 1024 --out "$APP_DIR/AppIcon.png" "$ICON_SOURCE" >/dev/null
mkdir -p "$APP_DIR/Fonts"
cp "$FONT_SOURCE" "$APP_DIR/Fonts/ImbaContextSans.ttf"
cp "$FONT_LICENSE" "$APP_DIR/Fonts/OFL.txt"

if [[ -n "${PROFILE:-}" ]]; then
  if [[ ! -f "$PROFILE" ]]; then
    echo "Provisioning profile not found: $PROFILE" >&2
    exit 1
  fi
  cp "$PROFILE" "$APP_DIR/embedded.mobileprovision"
  DECODED_PROFILE="$(mktemp)"
  PROFILE_ENTITLEMENTS="$(mktemp)"
  trap 'rm -f "$DECODED_PROFILE" "$PROFILE_ENTITLEMENTS"' EXIT
  security cms -D -i "$PROFILE" > "$DECODED_PROFILE"
  python3 - "$DECODED_PROFILE" "$PROFILE_ENTITLEMENTS" "$BUNDLE_ID" <<'PY'
import fnmatch
import plistlib
import sys

profile_path, output_path, bundle_id = sys.argv[1:]
with open(profile_path, "rb") as source:
    profile = plistlib.load(source)
source_entitlements = profile.get("Entitlements", {})
team_ids = profile.get("TeamIdentifier", [])
app_prefixes = profile.get("ApplicationIdentifierPrefix", [])
if not team_ids or not app_prefixes:
    raise SystemExit("Provisioning profile is missing its team or application identifier prefix.")

profile_app_id = source_entitlements.get("application-identifier")
if not isinstance(profile_app_id, str):
    raise SystemExit("Provisioning profile has no application-identifier entitlement.")
app_id = app_prefixes[0] + "." + bundle_id
if not fnmatch.fnmatchcase(app_id, profile_app_id):
    raise SystemExit("Provisioning profile does not authorize this app.")
if not any(fnmatch.fnmatchcase(app_id, group) for group in source_entitlements.get("keychain-access-groups", [])):
    raise SystemExit("Keychain access is not authorized for this app.")
groups = [app_id]

entitlements = {
    "application-identifier": app_id,
    "com.apple.developer.team-identifier": team_ids[0],
    "keychain-access-groups": groups,
    "get-task-allow": bool(source_entitlements.get("get-task-allow", False)),
}
with open(output_path, "wb") as destination:
    plistlib.dump(entitlements, destination, fmt=plistlib.FMT_XML, sort_keys=True)
PY
  codesign --force --sign "$SIGN_ID" --entitlements "$PROFILE_ENTITLEMENTS" \
    --generate-entitlement-der "$APP_DIR"
  codesign --verify --strict --verbose=2 "$APP_DIR"

  IPA_DIR="$REPO_DIR/dist/ios/ipa-work/Payload"
  rm -rf "${IPA_DIR%/Payload}"
  mkdir -p "$IPA_DIR"
  /usr/bin/ditto "$APP_DIR" "$IPA_DIR/Imba.app"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$IPA_DIR" "$IPA_PATH"
  rm -rf "${IPA_DIR%/Payload}"
  echo "Built signed app and IPA: $APP_DIR, $IPA_PATH"
else
  echo "Built unsigned $DESTINATION app: $APP_DIR"
fi
