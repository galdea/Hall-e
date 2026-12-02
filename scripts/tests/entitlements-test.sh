#!/bin/bash
# Check that the entitlements plists scripts/build.sh signs with are ones
# codesign will actually accept, and that they still declare the keys the app
# depends on.
#
# This exists because codesign does not read these files with the forgiving
# property-list parser the rest of the build uses. `plutil -lint` reports OK on
# a file AMFI then refuses outright, and build.sh runs under `set -e`, so the
# build fails at the signing step with "AMFIUnserializeXML: syntax error" and
# the app is left with no entitlements at all — not even the ones that were
# already working. The way this happened here: a comment was added explaining
# the calendar entitlement, and it named the `--options runtime` flag. A double
# hyphen is illegal inside an XML comment, which the strict parser enforces and
# the lenient one does not. Hence a real codesign run rather than a lint.
#
# Signs a throwaway copy of a system binary in a temporary directory; touches
# nothing in the repository and installs nothing.
set -euo pipefail
cd "$(dirname "$0")/../.."

TEMP="$(mktemp -d "${TMPDIR:-/tmp}/halle-entitlements.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
failures=0

fail() { # <name> <detail>
  echo "FAIL $1: $2"
  failures=$((failures + 1))
}

ok() { echo "ok   $1"; }

# Signs a scratch binary with <plist> and echoes the entitlements that ended up
# embedded. Hardened Runtime is requested because that is the mode the calendar
# entitlement exists for, and it is the stricter of the two.
embedded_entitlements() { # <plist>
  local probe="$TEMP/probe.$RANDOM"
  cp /bin/echo "$probe"
  codesign --force --sign - --options runtime --entitlements "$1" "$probe" >/dev/null 2>&1 || return 1
  codesign --display --entitlements - --xml "$probe" 2>/dev/null
}

check_file() { # <name> <plist> <required key>...
  local name="$1" plist="$2"; shift 2
  local embedded
  if ! embedded="$(embedded_entitlements "$plist")"; then
    fail "$name" "codesign rejected $plist; run codesign by hand to see the parser error (a '--' inside an XML comment is the usual cause, and plutil will not report it)"
    return
  fi
  ok "$name signs"
  local key
  for key in "$@"; do
    case "$embedded" in
      *"$key"*) ok "$name declares $key" ;;
      *) fail "$name" "$key is missing from the embedded entitlements" ;;
    esac
  done
}

check_file "Release.entitlements" BundleResources/Release.entitlements \
  com.apple.security.device.audio-input \
  com.apple.security.personal-information.calendars

if [[ -f BundleResources/MacAppStore.entitlements ]]; then
  check_file "MacAppStore.entitlements" BundleResources/MacAppStore.entitlements \
    com.apple.security.app-sandbox \
    com.apple.security.device.audio-input \
    com.apple.security.personal-information.calendars
fi

# The reverse case, so a green run above means something: the exact file that
# broke the build must still be reported as a failure here. `plutil -lint` says
# OK on it, which is why that is not the check this script makes.
cat > "$TEMP/commented.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.device.audio-input</key><true/>
  <!-- A comment naming the --options runtime flag is what broke the build. -->
</dict></plist>
PLIST
if embedded_entitlements "$TEMP/commented.entitlements" >/dev/null; then
  fail "rejects the plist that broke the build" "codesign accepted it, so a green run above proves nothing"
else
  ok "rejects the plist that broke the build"
fi
if plutil -lint "$TEMP/commented.entitlements" >/dev/null 2>&1; then
  ok "plutil alone would have missed it"
else
  echo "note: plutil now rejects it too; a lint would be enough on this macOS"
fi

if (( failures )); then
  echo "$failures entitlements check(s) failed."
  exit 1
fi
echo "All entitlements checks passed."
