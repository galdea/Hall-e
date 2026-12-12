#!/bin/bash
# Build a relocatable macOS 14+ app. Ad-hoc signing needs no certificate.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${TOOLCHAIN_WORKAROUND:-0}" == 1 ]]; then
  ./scripts/fix-toolchain.sh
  export SWIFTPM_CUSTOM_LIBS_DIR="$PWD/.toolchain-fix"
fi
VERSION="$(./scripts/version.sh)"
if [[ -z "${BUILD_NUM:-}" ]]; then
  # A commit timestamp is numeric, monotonic in normal release history, and
  # stable across architectures and reruns of the same source revision.
  BUILD_NUM="$(git show -s --format=%ct HEAD 2>/dev/null || date -u +%Y%m%d%H%M)"
fi
SIGN_ID="${SIGN_ID:--}"
SIGNING_MODE="${SIGNING_MODE:-adhoc}"
CONFIG="${CONFIG:-release}"
ARCH="${ARCH:-$(uname -m)}"
staging="${HALLE_STAGING:-0}"
case "$staging" in 0|1) ;; *) echo 'HALLE_STAGING must be 0 or 1' >&2; exit 1 ;; esac
bundle_id="cl.gabriel.hall-e"
app_name="Imba-Context"
if [[ "$staging" == 1 ]]; then
  bundle_id="cl.gabriel.hall-e.staging"
  app_name="Imba-Context Staging"
fi
# This optional public address is embedded in the signed bundle. Validate before building.
account_origin="${HALLE_ACCOUNT_ORIGIN:-}"
if [[ -n "$account_origin" ]]; then
  origin_pattern='^https://(([a-zA-Z0-9-]+\.)*[a-zA-Z0-9-]+|\[[a-fA-F0-9:]+\])(:([0-9]{1,5}))?(/account/v1)?/?$'
  if [[ ! "$account_origin" =~ $origin_pattern ]]; then
    echo 'HALLE_ACCOUNT_ORIGIN must be an HTTPS origin without credentials, query or fragment' >&2
    exit 1
  fi
  host="${BASH_REMATCH[1]}"
  port="${BASH_REMATCH[4]}"
  account_origin="https://$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"
  if [[ -n "$port" ]]; then
    port=$((10#$port))
    (( port > 0 && port <= 65535 )) || { echo 'Invalid port in HALLE_ACCOUNT_ORIGIN' >&2; exit 1; }
    [[ "$port" == 443 ]] || account_origin+=":$port"
  fi
fi
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'VERSION must be X.Y.Z' >&2; exit 1; }
[[ "$BUILD_NUM" =~ ^[0-9]+$ ]] || { echo 'BUILD_NUM must be numeric' >&2; exit 1; }
case "$ARCH" in arm64|x86_64) ;; *) echo 'ARCH must be arm64 or x86_64' >&2; exit 1;; esac
# The local self-signed identity scripts/make-cert.sh creates. A stable
# signature is what keeps Screen Recording, Keychain and other grants valid
# across rebuilds: ad-hoc signing changes the designated requirement every
# build, so macOS treats each build as a different app and asks again.
LOCAL_CERT_NAME="${LOCAL_CERT_NAME:-Hall-e Dev}"
case "$SIGNING_MODE" in
  adhoc) [[ "$SIGN_ID" == - ]] || { echo 'Use SIGNING_MODE=developer-id for a certificate' >&2; exit 1; } ;;
  local-cert)
    if [[ "$SIGN_ID" == - ]]; then SIGN_ID="$LOCAL_CERT_NAME"; fi
    # Capture first, then match. `security … | grep -q` can be killed by SIGPIPE
    # under `set -o pipefail`, and `find-identity -v` lists only *valid*
    # identities, which hides an untrusted — but perfectly usable — self-signed
    # certificate. This script never creates or imports anything.
    identities="$(security find-identity -p codesigning 2>/dev/null || true)"
    # Match the quoted name, so 'Hall-e Dev' is not satisfied by 'Hall-e Dev 2'.
    if [[ "$identities" != *"\"$SIGN_ID\""* ]]; then
      echo "SIGNING_MODE=local-cert needs a code-signing identity named '$SIGN_ID' in your keychain." >&2
      echo "Create it once with ./scripts/make-cert.sh (or: make cert), then run this again." >&2
      exit 1
    fi
    ;;
  developer-id) [[ "$SIGN_ID" == 'Developer ID Application: '* ]] || { echo 'Set SIGN_ID to a Developer ID Application identity' >&2; exit 1; } ;;
  *) echo 'Invalid SIGNING_MODE (expected adhoc, local-cert or developer-id)' >&2; exit 1;;
esac
export MACOSX_DEPLOYMENT_TARGET=14.0
BUILD_DIR="${BUILD_DIR:-$PWD/.build}"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd "$BUILD_DIR" && pwd -P)"
args=(--disable-build-manifest-caching --scratch-path "$BUILD_DIR" --arch "$ARCH" -c "$CONFIG" -j "${JOBS:-4}")
[[ -z "${SWIFTPM_CACHE_PATH:-}" ]] || args+=(--cache-path "$SWIFTPM_CACHE_PATH")
[[ -z "${SWIFTPM_CONFIG_PATH:-}" ]] || args+=(--config-path "$SWIFTPM_CONFIG_PATH")
[[ -z "${SWIFTPM_SECURITY_PATH:-}" ]] || args+=(--security-path "$SWIFTPM_SECURITY_PATH")
[[ "${SWIFTPM_DISABLE_SANDBOX:-0}" != 1 ]] || args+=(--disable-sandbox)
EDITION="${EDITION:-direct}"
case "$EDITION" in
  direct) ;;
  mac-app-store) args+=(-Xswiftc -D -Xswiftc MAC_APP_STORE) ;;
  *) echo 'EDITION must be direct or mac-app-store' >&2; exit 1 ;;
esac
include_native_host=0
if [[ "$EDITION" == direct && "$staging" == 0 ]]; then include_native_host=1; fi
swift build "${args[@]}" --product HallE
if [[ "$include_native_host" == 1 ]]; then
  swift build "${args[@]}" --product CallCaptureNativeHost
fi
BIN_DIR="$(swift build "${args[@]}" --show-bin-path)"

APP="dist/$app_name.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/HallE" "$APP/Contents/MacOS/Imba-Context"
if [[ "$include_native_host" == 1 ]]; then
  cp "$BIN_DIR/CallCaptureNativeHost" "$APP/Contents/MacOS/CallCaptureNativeHost"
fi
# Include all SwiftPM bundles, including dependency privacy/resources bundles.
shopt -s nullglob
for bundle in "$BIN_DIR/"*.bundle; do
  ditto "$bundle" "$APP/Contents/Resources/$(basename "$bundle")"
done
RES="$APP/Contents/Resources/HallE_HallE.bundle"
for resource in en.lproj/Localizable.strings es.lproj/Localizable.strings GentleRing.wav CallCaptureExtension/manifest.json CallCaptureExtension/service-worker.js CallCaptureExtension/options.html CallCaptureExtension/options.js; do
  [[ -f "$RES/$resource" ]] || { echo "Missing bundled resource: $resource" >&2; exit 1; }
done
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
# System permission dialogs read InfoPlist.strings from the main bundle's
# Contents/Resources/<locale>.lproj — never from the SwiftPM resource bundle —
# so the two localizations are staged here, before signing.
for locale in en es; do
  src="BundleResources/$locale.lproj/InfoPlist.strings"
  [[ -f "$src" ]] || { echo "Missing bundled resource: $locale.lproj/InfoPlist.strings" >&2; exit 1; }
  plutil -lint "$src"
  mkdir -p "$APP/Contents/Resources/$locale.lproj"
  cp "$src" "$APP/Contents/Resources/$locale.lproj/InfoPlist.strings"
done
# Notification sounds also resolve from the main bundle.
cp "$RES/GentleRing.wav" "$APP/Contents/Resources/"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUM/" BundleResources/Info.plist > "$APP/Contents/Info.plist"
if [[ "$staging" == 1 ]]; then
  plutil -replace CFBundleIdentifier -string "$bundle_id" "$APP/Contents/Info.plist"
  plutil -replace CFBundleName -string "$app_name" "$APP/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "$app_name" "$APP/Contents/Info.plist"
  plutil -remove CFBundleURLTypes "$APP/Contents/Info.plist"
fi
if [[ -n "$account_origin" ]]; then
  plutil -insert HallEAccountOrigin -string "$account_origin" "$APP/Contents/Info.plist"
fi
if [[ -n "${HALLE_GOOGLE_DESKTOP_CLIENT_ID:-}" ]]; then
  [[ "$HALLE_GOOGLE_DESKTOP_CLIENT_ID" =~ ^[a-zA-Z0-9._-]+\.apps\.googleusercontent\.com$ ]] || { echo 'Invalid Google desktop client ID' >&2; exit 1; }
  plutil -insert HallEGoogleDesktopClientID -string "$HALLE_GOOGLE_DESKTOP_CLIENT_ID" "$APP/Contents/Info.plist"
fi
plutil -lint "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
if [[ -f BundleResources/AppIcon.icns ]]; then
  cp BundleResources/AppIcon.icns "$APP/Contents/Resources/"
  /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string AppIcon' "$APP/Contents/Info.plist"
fi
sign_args=(--force --sign "$SIGN_ID")
if [[ "$SIGNING_MODE" == developer-id ]]; then
  sign_args+=(--options runtime --timestamp)
fi
if [[ "$include_native_host" == 1 ]]; then
  codesign "${sign_args[@]}" --identifier cl.gabriel.hall-e.callcapture "$APP/Contents/MacOS/CallCaptureNativeHost"
fi
codesign "${sign_args[@]}" --entitlements BundleResources/Release.entitlements --identifier "$bundle_id" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
binaries=(Imba-Context)
[[ "$include_native_host" != 1 ]] || binaries+=(CallCaptureNativeHost)
for binary in "${binaries[@]}"; do
  [[ "$(lipo -archs "$APP/Contents/MacOS/$binary")" == "$ARCH" ]] || { echo 'Unexpected binary architecture' >&2; exit 1; }
done
echo "Built $APP ($VERSION build $BUILD_NUM, $ARCH, $SIGNING_MODE; not notarized)"
