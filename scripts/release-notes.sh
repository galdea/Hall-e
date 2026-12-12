#!/bin/bash
# Write the GitHub release notes for one tag to stdout.
#
# Usage: scripts/release-notes.sh <vX.Y.Z> <adhoc|notarized> [changelog-file]
# Env:   GH_REPO=<owner>/<name>
#
# The installation guidance is evergreen; what the release contains comes from
# the tag's own CHANGELOG.md entry, so notes can never describe another
# release. A version with no entry links to the changelog instead of
# describing one. Changelog text is copied verbatim and never evaluated.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:-}"
STATUS="${2:-}"
CHANGELOG="${3:-CHANGELOG.md}"
REPO="${GH_REPO:-}"

usage() { # <message>
  echo "$1" >&2
  echo 'Usage: GH_REPO=<owner>/<name> scripts/release-notes.sh <vX.Y.Z> <adhoc|notarized> [changelog-file]' >&2
  exit 2
}

[[ "$TAG" =~ ^v[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}$ ]] || usage "Release tag must be vX.Y.Z, not '$TAG'."
case "$STATUS" in adhoc|notarized) ;; *) usage "Package status must be adhoc or notarized, not '$STATUS'." ;; esac
[[ "$REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || usage "GH_REPO must be <owner>/<name>."
[[ -f "$CHANGELOG" ]] || usage "No changelog at $CHANGELOG."
VERSION="${TAG#v}"

# The entry for this version: a '## ' heading that names it first, either as
# 'macOS X.Y.Z' or bare. A heading naming another platform's version later on
# the same line (macOS 0.3.2 / Windows preview 0.1.1) belongs to the macOS
# version only, and 0.5.3 never matches 0.5.30.
# Leading blank lines are dropped by sed; trailing ones by the substitution.
entry="$(awk -v version="$VERSION" '
  function heading_matches(line,   text, rest) {
    text = substr(line, 4)
    sub(/^macOS /, "", text)
    if (substr(text, 1, length(version)) != version) return 0
    rest = substr(text, length(version) + 1)
    return rest == "" || rest ~ /^[ \t]/
  }
  /^## / { collecting = heading_matches($0); next }
  collecting { print }
' "$CHANGELOG" | sed -e '/./,$!d')"

changelog_link="https://github.com/$REPO/blob/$TAG/CHANGELOG.md"

printf '## Download and start\n\n'
printf 'Download the **DMG** matching your Mac: **arm64 = Apple silicon**, **x86_64 = Intel**. Open it, drag Imba-Context to Applications, eject the disk image, and open Imba-Context. ZIP alternatives and SHA-256 checksums are included. Requires macOS 14+; meeting-app audio requires 14.2+.\n\n'
if [[ "$STATUS" == notarized ]]; then
  printf 'These downloads are Developer ID signed and Apple-notarized.\n\n'
else
  printf 'These downloads are ad-hoc signed and are not Apple-notarized. After verifying the download source, try to open Imba-Context once. If macOS blocks it, close the warning, open System Settings → Privacy & Security, scroll to Security, click Open Anyway beside Imba-Context, authenticate with Touch ID or your Mac login password, then click Open. This approves Imba-Context specifically; do not disable Gatekeeper globally. Managed Macs may require IT approval.\n\n'
fi

printf '## What changed in %s\n\n' "$VERSION"
if [[ -n "$entry" ]]; then
  printf '%s\n\n' "$entry"
  printf 'Full history: [CHANGELOG.md](%s).\n\n' "$changelog_link"
else
  printf 'This tag has no changelog entry yet. See the [changelog](%s) for the recorded history.\n\n' "$changelog_link"
fi

printf '## Your first meeting\n\n'
printf 'Follow the guided setup steps, allow the microphone, and choose your meeting language. For cloud transcription, connect your own Deepgram or Speechmatics key with **Save & test**, then allow audio processing. Speechmatics also requires a processing region and confirmation that Model Training is off. The connection check sends no audio and creates no paid transcription job; provider credit and model access still depend on your account. Supported local transcription instead needs Speech Recognition permission and an on-device language model, with no account or API key.\n\n'
printf 'Choose **Start recording**, name your meeting, and select **Microphone + your meeting app** for online calls. Join the call first and tell participants before recording. If app audio is unavailable, Imba-Context shows a microphone-only warning and a retry action. Notes save automatically on your Mac; export your notes and transcript together as Markdown.\n\n'
printf 'Existing recordings and provider choices are preserved. CI tests and fresh-profile startup checks run separately for Apple silicon and Intel. Real microphone permissions and live calls still need an interactive check on each Mac; automatic AI summaries are optional integrations, not part of local transcription.\n\n'
printf '[Installation, updating, and troubleshooting](https://github.com/%s/blob/%s/docs/release.md)\n' "$REPO" "$TAG"
