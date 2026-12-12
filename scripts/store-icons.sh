#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/Grafito.iconset"
node --input-type=module -e '
import { TRACES, LAUNCHER, markBox, GRID } from "./android/mobile-ui/src/brand-mark.mjs";
console.log(JSON.stringify({colors:LAUNCHER,traces:TRACES,...markBox(),...GRID}))' |
swift scripts/store-icons.swift "$tmp/Grafito.iconset" "$tmp/play.png"
iconutil --convert icns "$tmp/Grafito.iconset" -o "$tmp/AppIcon.icns"
cp "$tmp/AppIcon.icns" BundleResources/AppIcon.icns
cp "$tmp/play.png" docs/store/android/imba-context-play-icon-512.png
