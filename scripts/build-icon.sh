#!/bin/bash
# Convert the checked-in artwork into macOS icon sizes; no user data enters the asset pipeline.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source_image="$root/Resources/AppIcon.png"
test -f "$source_image"
stage=$(mktemp -d "${TMPDIR:-/tmp}/snapin-icon.XXXXXX")
iconset="$stage/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$source_image" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  retina=$((size * 2))
  sips -z "$retina" "$retina" "$source_image" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil --convert icns "$iconset" --output "$root/Resources/AppIcon.icns"
# Only generated files in this invocation's unique staging directory are removed.
for size in 16 32 128 256 512; do
  rm "$iconset/icon_${size}x${size}.png" "$iconset/icon_${size}x${size}@2x.png"
done
rmdir "$iconset" "$stage"
