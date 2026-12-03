#!/bin/bash
# Exercise scripts/check-install-version.sh against fake app bundles.
#
# Builds Info.plist files in a temporary directory; installs nothing and never
# touches /Applications.
set -euo pipefail
cd "$(dirname "$0")/../.."
GUARD="$PWD/scripts/check-install-version.sh"

TEMP="$(mktemp -d "${TMPDIR:-/tmp}/halle-version-guard.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
failures=0

make_app() { # <dir> <short-version> <build>
  mkdir -p "$1/Contents"
  cat > "$1/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleShortVersionString</key>
	<string>$2</string>
	<key>CFBundleVersion</key>
	<string>$3</string>
</dict>
</plist>
PLIST
}

expect() { # <name> <expected-exit> <force> <new-app> <installed-app>
  local name="$1" expected="$2" force="$3" new_app="$4" installed_app="$5" actual=0
  FORCE="$force" "$GUARD" "$new_app" "$installed_app" >"$TEMP/out" 2>&1 || actual=$?
  if [[ "$actual" == "$expected" ]]; then
    echo "ok   $name (exit $actual)"
  else
    echo "FAIL $name: expected exit $expected, got $actual"
    sed 's/^/     /' "$TEMP/out"
    failures=$((failures + 1))
  fi
}

make_app "$TEMP/installed.app" 0.5.3 2026120201
make_app "$TEMP/older.app" 0.5.2 2026120201
make_app "$TEMP/equal.app" 0.5.3 2026120201
make_app "$TEMP/newer.app" 0.5.4 1795794715
make_app "$TEMP/older-build.app" 0.5.3 1795794715
make_app "$TEMP/newer-build.app" 0.5.3 2026120202
make_app "$TEMP/double-digit.app" 0.5.10 2026120201
make_app "$TEMP/bad-letter.app" 0.5.x 2026120201
make_app "$TEMP/bad-two-part.app" 0.5 2026120201
make_app "$TEMP/bad-suffix.app" 0.5.4-beta 2026120201
make_app "$TEMP/bad-huge.app" 0.5.99999999999999999999 2026120201
make_app "$TEMP/leading-zero.app" 0.05.3 2026120201
make_app "$TEMP/commit-installed.app" 0.5.3 1795794715
make_app "$TEMP/commit-same.app" 0.5.3 1795794715
make_app "$TEMP/commit-newer.app" 0.5.3 1795794716
make_app "$TEMP/date-fallback.app" 0.5.3 202612020100
make_app "$TEMP/custom-build.app" 0.5.3 7
make_app "$TEMP/custom-older.app" 0.5.3 5
mkdir -p "$TEMP/no-plist.app/Contents"

# Marketing version decides first.
expect "older version refused"          1 0 "$TEMP/older.app"       "$TEMP/installed.app"
expect "older version with FORCE=1"     0 1 "$TEMP/older.app"       "$TEMP/installed.app"
expect "equal version and build"        0 0 "$TEMP/equal.app"       "$TEMP/installed.app"
expect "newer version"                  0 0 "$TEMP/newer.app"       "$TEMP/installed.app"
expect "0.5.10 is newer than 0.5.3"     0 0 "$TEMP/double-digit.app" "$TEMP/installed.app"
expect "leading zeros compare numeric"  0 0 "$TEMP/leading-zero.app" "$TEMP/installed.app"

# Equal marketing version: the build number decides, but only within one scheme.
# A commit-timestamp build (1795794715) is numerically smaller than a date-style
# one (2026120201), the other scheme in circulation, so this must be refused,
# not silently installed.
expect "older build refused"            1 0 "$TEMP/older-build.app" "$TEMP/installed.app"
expect "older build with FORCE=1"       0 1 "$TEMP/older-build.app" "$TEMP/installed.app"
expect "newer build"                    0 0 "$TEMP/newer-build.app" "$TEMP/installed.app"
expect "newer commit-timestamp build"   0 0 "$TEMP/commit-newer.app" "$TEMP/commit-installed.app"
expect "same commit-timestamp build"    0 0 "$TEMP/commit-same.app"  "$TEMP/commit-installed.app"

# The reverse direction of the same mismatch: a rebuild from a source tree with
# no .git falls back to a date-style build number, which is numerically larger
# than every commit timestamp without being newer. It must not pass as an
# upgrade over an installed git-built app of the same marketing version.
expect "date rebuild over commit build" 1 0 "$TEMP/date-fallback.app" "$TEMP/commit-installed.app"
expect "date rebuild with FORCE=1"      0 1 "$TEMP/date-fallback.app" "$TEMP/commit-installed.app"

# An explicit BUILD_NUM belongs to neither scheme; those still compare
# numerically with each other, as the release documentation promises.
expect "explicit build numbers compare" 0 0 "$TEMP/custom-build.app"  "$TEMP/custom-older.app"
expect "older explicit build refused"   1 0 "$TEMP/custom-older.app"  "$TEMP/custom-build.app"

# Nothing installed, or an installed bundle we cannot read.
expect "no installed app"               0 0 "$TEMP/equal.app"       "$TEMP/absent.app"
expect "unreadable installed plist"     1 0 "$TEMP/equal.app"       "$TEMP/no-plist.app"
expect "unreadable with FORCE=1"        0 1 "$TEMP/equal.app"       "$TEMP/no-plist.app"
expect "unreadable new plist"           2 0 "$TEMP/no-plist.app"    "$TEMP/installed.app"
# A malformed NEW version must fail closed (exit 2), never be read as equal, and
# not even FORCE=1 may override an unprovable comparison of this kind.
expect "new version has a letter"       2 0 "$TEMP/bad-letter.app"   "$TEMP/installed.app"
expect "new version has two parts"      2 0 "$TEMP/bad-two-part.app" "$TEMP/installed.app"
expect "new version has a suffix"       2 0 "$TEMP/bad-suffix.app"   "$TEMP/installed.app"
expect "new version overflows"          2 0 "$TEMP/bad-huge.app"     "$TEMP/installed.app"
expect "malformed new version, FORCE=1" 2 1 "$TEMP/bad-letter.app"   "$TEMP/installed.app"
expect "invalid FORCE"                  2 2 "$TEMP/equal.app"       "$TEMP/installed.app"

if (( failures > 0 )); then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo 'All install-version guard checks passed.'
