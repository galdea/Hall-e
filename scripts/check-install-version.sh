#!/bin/bash
# Refuse to replace an installed app with an older build.
#
# Usage: scripts/check-install-version.sh <new-app> <installed-app>
#
# Compares CFBundleShortVersionString first and CFBundleVersion only when the
# marketing versions are equal. Exits 0 when the new bundle may be installed,
# 1 when installing it would downgrade the installed app. FORCE=1 downgrades
# anyway. This script never copies, moves or deletes anything.
set -euo pipefail

NEW_APP="${1:?Usage: check-install-version.sh <new-app> <installed-app>}"
INSTALLED_APP="${2:?Usage: check-install-version.sh <new-app> <installed-app>}"
FORCE="${FORCE:-0}"
case "$FORCE" in 0|1) ;; *) echo 'FORCE must be 0 or 1' >&2; exit 2 ;; esac

plist_value() { # <plist> <key>
  /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null
}

forced_or_refuse() { # <message>
  if [[ "$FORCE" == 1 ]]; then
    echo "$1" >&2
    echo 'FORCE=1: installing anyway.' >&2
    exit 0
  fi
  echo "$1" >&2
  echo 'Refusing to install. Set FORCE=1 to override.' >&2
  exit 1
}

# Nothing installed yet: any build is an upgrade.
if [[ ! -d "$INSTALLED_APP" ]]; then
  echo "Nothing installed at $INSTALLED_APP; installing."
  exit 0
fi

NEW_PLIST="$NEW_APP/Contents/Info.plist"
INSTALLED_PLIST="$INSTALLED_APP/Contents/Info.plist"

[[ -f "$NEW_PLIST" ]] || { echo "Built app has no Info.plist: $NEW_PLIST" >&2; exit 2; }
NEW_VERSION="$(plist_value "$NEW_PLIST" CFBundleShortVersionString || true)"
NEW_BUILD="$(plist_value "$NEW_PLIST" CFBundleVersion || true)"
[[ -n "$NEW_VERSION" && -n "$NEW_BUILD" ]] || {
  echo "Cannot read version and build from $NEW_PLIST" >&2; exit 2;
}
# The comparison below is arithmetic; a malformed new version must fail closed
# here instead of being read as 0 or aborting inside an `if` condition.
[[ "$NEW_VERSION" =~ ^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}$ ]] || {
  echo "Built app reports an unrecognized version '$NEW_VERSION' ($NEW_PLIST); expected X.Y.Z with each part at most nine digits." >&2; exit 2;
}

if [[ ! -f "$INSTALLED_PLIST" ]]; then
  forced_or_refuse "Installed app $INSTALLED_APP has no readable Info.plist; cannot prove $NEW_VERSION build $NEW_BUILD is not a downgrade."
fi
INSTALLED_VERSION="$(plist_value "$INSTALLED_PLIST" CFBundleShortVersionString || true)"
INSTALLED_BUILD="$(plist_value "$INSTALLED_PLIST" CFBundleVersion || true)"
if [[ -z "$INSTALLED_VERSION" || -z "$INSTALLED_BUILD" ]]; then
  forced_or_refuse "Cannot read version and build from $INSTALLED_PLIST; cannot prove $NEW_VERSION build $NEW_BUILD is not a downgrade."
fi

# -1 older, 0 same, 1 newer. Both arguments are X.Y.Z, validated by the caller
# for the new bundle and read from the installed bundle for comparison only.
compare_versions() { # <a> <b>
  local a="$1" b="$2" i a_part b_part
  local a_parts b_parts
  IFS=. read -r -a a_parts <<< "$a"
  IFS=. read -r -a b_parts <<< "$b"
  for i in 0 1 2; do
    a_part="${a_parts[$i]:-0}"
    b_part="${b_parts[$i]:-0}"
    if (( 10#$a_part > 10#$b_part )); then echo 1; return; fi
    if (( 10#$a_part < 10#$b_part )); then echo -1; return; fi
  done
  echo 0
}

describe() { echo "new $NEW_VERSION build $NEW_BUILD, installed $INSTALLED_VERSION build $INSTALLED_BUILD"; }

if [[ ! "$INSTALLED_VERSION" =~ ^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}$ ]]; then
  forced_or_refuse "Installed app reports an unrecognized version '$INSTALLED_VERSION'; cannot compare with $NEW_VERSION."
fi

case "$(compare_versions "$NEW_VERSION" "$INSTALLED_VERSION")" in
  1)
    echo "Upgrading: $(describe)."
    exit 0
    ;;
  -1)
    forced_or_refuse "Downgrade blocked: $(describe)."
    ;;
esac

# Which scheme produced a build number. Two are in circulation: a commit
# timestamp (Unix seconds, below 2e9) and a date-style YYYYMMDDHH(MM) number,
# which is always numerically larger without being newer. Numbers from
# different schemes therefore say nothing about recency and must not be
# compared; an explicit BUILD_NUM belongs to neither and compares with its own
# kind only.
build_scheme() { # <build>
  local value="$1"
  if [[ "$value" =~ ^1[0-9]{9}$ ]]; then echo commit; return; fi
  if [[ "$value" =~ ^20[0-9]{2}(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])([01][0-9]|2[0-3])([0-5][0-9])?$ ]]; then
    echo date; return
  fi
  echo explicit
}

# Same marketing version: the build number decides, within one scheme.
if [[ "$NEW_BUILD" =~ ^[0-9]{1,18}$ && "$INSTALLED_BUILD" =~ ^[0-9]{1,18}$ ]]; then
  NEW_SCHEME="$(build_scheme "$NEW_BUILD")"
  INSTALLED_SCHEME="$(build_scheme "$INSTALLED_BUILD")"
  if [[ "$NEW_SCHEME" != "$INSTALLED_SCHEME" ]]; then
    forced_or_refuse "Build numbers use different schemes ($NEW_SCHEME and $INSTALLED_SCHEME); cannot prove this is not a downgrade: $(describe)."
  fi
  if (( 10#$NEW_BUILD < 10#$INSTALLED_BUILD )); then
    forced_or_refuse "Downgrade blocked: $(describe)."
  fi
  echo "Reinstalling or upgrading the same version: $(describe)."
  exit 0
fi

if [[ "$NEW_BUILD" == "$INSTALLED_BUILD" ]]; then
  echo "Reinstalling the same build: $(describe)."
  exit 0
fi
forced_or_refuse "Build numbers are not comparable: $(describe)."
