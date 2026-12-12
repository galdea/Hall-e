#!/bin/bash
# Build and package locally; never publishes a GitHub release.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${HALLE_STAGING:-0}" != 0 ]]; then
  echo 'Use scripts/build.sh to package the private staging app.' >&2
  exit 1
fi
if [[ -n "${HALLE_ACCOUNT_ORIGIN:-}" ]]; then
  account_origin_lower="$(printf '%s' "$HALLE_ACCOUNT_ORIGIN" | tr '[:upper:]' '[:lower:]')"
  if [[ "$account_origin_lower" == *staging* ]]; then
    echo 'Refusing to embed a staging HALLE_ACCOUNT_ORIGIN in a release package.' >&2
    exit 1
  fi
  if [[ "${ALLOW_PACKAGED_ACCOUNT_ORIGIN:-0}" != 1 ]]; then
    echo 'Refusing to embed HALLE_ACCOUNT_ORIGIN in a release package without ALLOW_PACKAGED_ACCOUNT_ORIGIN=1.' >&2
    exit 1
  fi
fi
# Assign first, then export: `export VAR="$(cmd)"` would mask a failing
# resolver from `set -e` and package an empty version.
VERSION="$(./scripts/version.sh)"
export VERSION
export ARCH="${ARCH:-$(uname -m)}"
export SIGNING_MODE="${SIGNING_MODE:-adhoc}"
# local-cert is a developer convenience (a stable self-signed identity that
# keeps TCC and Keychain grants across rebuilds). Nobody else trusts it, so it
# must never leave this machine inside a package.
if [[ "$SIGNING_MODE" == local-cert ]]; then
  echo 'SIGNING_MODE=local-cert is for local builds only. Package with adhoc or developer-id.' >&2
  exit 1
fi
if [[ -z "${BUILD_NUM:-}" ]]; then
  export BUILD_NUM="$(git show -s --format=%ct HEAD 2>/dev/null || date -u +%Y%m%d%H%M)"
else
  export BUILD_NUM
fi
NOTARIZE="${NOTARIZE:-0}"
python3 scripts/check-account-release.py mac
case "$NOTARIZE" in 0|1) ;; *) echo 'NOTARIZE must be 0 or 1' >&2; exit 1;; esac
if [[ "$NOTARIZE" == 1 ]]; then
  [[ "$SIGNING_MODE" == developer-id ]] || { echo 'Notarization requires Developer ID signing' >&2; exit 1; }
  : "${APPLE_ID:?Set APPLE_ID}" "${APPLE_TEAM_ID:?Set APPLE_TEAM_ID}" "${APPLE_APP_PASSWORD:?Set APPLE_APP_PASSWORD}"
fi
./scripts/build.sh
APP=dist/Imba-Context.app
STATUS="$SIGNING_MODE"
if [[ "$NOTARIZE" == 1 ]]; then
  SUBMISSION="$(mktemp -d "${TMPDIR:-/tmp}/halle-notary.XXXXXX")"
  trap 'rm -rf "$SUBMISSION"' EXIT
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$SUBMISSION/submit.zip"
  xcrun notarytool submit "$SUBMISSION/submit.zip" --apple-id "$APPLE_ID" \
    --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait --output-format plist > "$SUBMISSION/result.plist"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :status' "$SUBMISSION/result.plist")" == Accepted ]] || {
    cat "$SUBMISSION/result.plist" >&2; exit 1;
  }
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
  STATUS=notarized
fi

ZIP="Imba-Context-${VERSION}-macOS14-${ARCH}-${STATUS}.zip"
DMG="Imba-Context-${VERSION}-macOS14-${ARCH}-${STATUS}.dmg"
rm -f "dist/$ZIP" "dist/$ZIP.sha256" "dist/$DMG" "dist/$DMG.sha256"

# Recreate the final ZIP after stapling; never ship the notarization submission.
ditto -c -k --sequesterRsrc --keepParent "$APP" "dist/$ZIP"
./scripts/package-dmg.sh "$APP" "dist/$DMG"

if [[ "$SIGNING_MODE" == developer-id ]]; then
  codesign --force --sign "$SIGN_ID" --timestamp "dist/$DMG"
fi

if [[ "$NOTARIZE" == 1 ]]; then
  # The app is notarized above so the ZIP contains a stapled app. Notarize and
  # staple the DMG itself as well for the smoothest drag-to-Applications path.
  xcrun notarytool submit "dist/$DMG" --apple-id "$APPLE_ID" \
    --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait --output-format plist > "$SUBMISSION/dmg-result.plist"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :status' "$SUBMISSION/dmg-result.plist")" == Accepted ]] || {
    cat "$SUBMISSION/dmg-result.plist" >&2; exit 1;
  }
  xcrun stapler staple "dist/$DMG"
  xcrun stapler validate "dist/$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "dist/$DMG"
fi

export PACKAGE_STATUS="$STATUS"
./scripts/verify-release.sh "dist/$ZIP"
./scripts/verify-release.sh "dist/$DMG"
for package in "$ZIP" "$DMG"; do
  (cd dist && shasum -a 256 "$package" > "$package.sha256" && shasum -a 256 -c "$package.sha256")
done
echo "Packaged dist/$ZIP and dist/$DMG"
