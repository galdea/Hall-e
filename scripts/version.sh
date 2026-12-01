#!/bin/bash
# Single source of truth for the macOS app version.
#
# Prints the version every build script, the Makefile and the release workflow
# must use. A non-empty VERSION in the environment still wins, so the documented
# `VERSION=x.y.z make release` override keeps working; otherwise the repository
# root VERSION file decides. Either way the value is validated as X.Y.Z here, so
# callers do not have to repeat that check.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
version="${VERSION:-}"
if [[ -z "$version" ]]; then
  [[ -f "$root/VERSION" ]] || { echo "Missing version file: $root/VERSION" >&2; exit 1; }
  version="$(tr -d '[:space:]' < "$root/VERSION")"
fi
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "VERSION must be X.Y.Z (got '$version')" >&2; exit 1; }
printf '%s\n' "$version"
