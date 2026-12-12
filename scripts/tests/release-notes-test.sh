#!/bin/bash
# Exercise scripts/release-notes.sh against a fixture changelog.
#
# Writes only into a temporary directory; publishes nothing and never calls gh.
set -euo pipefail
cd "$(dirname "$0")/../.."
GENERATOR="$PWD/scripts/release-notes.sh"

TEMP="$(mktemp -d "${TMPDIR:-/tmp}/halle-release-notes.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
failures=0

fail() { # <name> <detail>
  echo "FAIL $1: $2"
  failures=$((failures + 1))
}

CHANGELOG="$TEMP/CHANGELOG.md"
cat > "$CHANGELOG" <<'CHANGELOG_FIXTURE'
# Changelog

Versions live in one place each: macOS in the repository root `VERSION` file.

## macOS 0.5.30 — A later release that must not be mistaken for 0.5.3

- Nothing from this entry belongs in the 0.5.3 notes.

## macOS 0.5.3 — Private account calendar

- A bullet with `backticks` and a $(touch "$TEMP/pwned") literal.
- A second bullet.

## macOS 0.3.2 / Windows preview 0.1.1 — Recording reliability

- Deleted recordings no longer reappear when a delayed callback runs.

## 0.2.2 — Your calendars, including Teams invitations

- An older heading with no platform prefix.
CHANGELOG_FIXTURE

generate() { # <output-file> <tag> <status>
  GH_REPO=owner/Imba-Context "$GENERATOR" "$2" "$3" "$CHANGELOG" > "$1"
}

expect_exit() { # <name> <expected-exit> <tag> <status> [repo]
  local name="$1" expected="$2" actual=0
  GH_REPO="${5-owner/Imba-Context}" "$GENERATOR" "$3" "$4" "$CHANGELOG" >"$TEMP/out" 2>&1 || actual=$?
  if [[ "$actual" == "$expected" ]]; then
    echo "ok   $name (exit $actual)"
  else
    fail "$name" "expected exit $expected, got $actual"
    sed 's/^/     /' "$TEMP/out"
  fi
}

contains() { # <name> <file> <text>
  if grep -qF -- "$3" "$2"; then echo "ok   $1"; else fail "$1" "missing: $3"; fi
}

excludes() { # <name> <file> <text>
  if grep -qF -- "$3" "$2"; then fail "$1" "unexpectedly present: $3"; else echo "ok   $1"; fi
}

# The tag's own changelog entry, and only that entry.
generate "$TEMP/v0.5.3.md" v0.5.3 adhoc
contains "notes name the version"        "$TEMP/v0.5.3.md" "0.5.3"
contains "notes carry the entry"         "$TEMP/v0.5.3.md" "A second bullet."
contains "entry text is kept verbatim"   "$TEMP/v0.5.3.md" '`backticks`'
excludes "no other version's entry"      "$TEMP/v0.5.3.md" "Deleted recordings no longer reappear"
excludes "no later version's entry"      "$TEMP/v0.5.3.md" "must not be mistaken"
contains "generic install guidance"      "$TEMP/v0.5.3.md" "arm64 = Apple silicon"
contains "changelog link"                "$TEMP/v0.5.3.md" "owner/Imba-Context/blob/v0.5.3/CHANGELOG.md"
contains "ad-hoc trust note"             "$TEMP/v0.5.3.md" "not Apple-notarized"
if [[ -e "$TEMP/pwned" ]]; then fail "entry is not evaluated" "the changelog ran a command"; else
  echo "ok   entry is not evaluated"; fi

# A notarized package set gets the other trust note.
generate "$TEMP/notarized.md" v0.5.3 notarized
contains "notarized trust note"          "$TEMP/notarized.md" "Apple-notarized."
excludes "no ad-hoc Gatekeeper advice"   "$TEMP/notarized.md" "Open Anyway"

# A heading for another platform's version must not be adopted, and a version
# with no entry falls back to the changelog instead of describing another release.
generate "$TEMP/v0.1.1.md" v0.1.1 adhoc
excludes "Windows preview not adopted"   "$TEMP/v0.1.1.md" "Deleted recordings no longer reappear"
contains "missing entry falls back"      "$TEMP/v0.1.1.md" "changelog"

generate "$TEMP/v0.9.9.md" v0.9.9 adhoc
excludes "no invented entry"             "$TEMP/v0.9.9.md" "A second bullet."
contains "fallback links the changelog"  "$TEMP/v0.9.9.md" "owner/Imba-Context/blob/v0.9.9/CHANGELOG.md"

# A heading with no platform prefix is still the entry for its version.
generate "$TEMP/v0.2.2.md" v0.2.2 adhoc
contains "bare heading matches"          "$TEMP/v0.2.2.md" "An older heading with no platform prefix."

expect_exit "tag without v prefix"       2 0.5.3   adhoc
expect_exit "tag that is not X.Y.Z"      2 v0.5    adhoc
expect_exit "unknown package status"     2 v0.5.3  signed
expect_exit "missing repository"         2 v0.5.3  adhoc ""

if (( failures > 0 )); then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo 'All release-notes checks passed.'
