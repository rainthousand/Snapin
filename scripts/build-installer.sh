#!/bin/bash
# Finder owns the real draggable app and Applications shortcut; artwork is decoration only.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
payload="${1:?Pass the allowlisted payload folder}"
destination="${2:?Pass a new output DMG path}"
command -v create-dmg >/dev/null || {
  echo 'Missing packaging dependency: create-dmg (brew install create-dmg).' >&2
  exit 1
}
[[ "$payload" = /* && "$destination" = /* && ! -e "$destination" ]] || exit 1
[[ -d "$payload/Snapin.app" && ! -e "$payload/Applications" ]] || exit 1
artwork=$(mktemp -d "${TMPDIR:-/tmp}/snapin-installer.XXXXXX")
cleanup() {
  result=$?
  # Finder's cosmetic pass can register the app on its temporary mounted volume.
  # Unregister only mount paths printed by this invocation, never reset the user
  # database or unregister an independently mounted/downloaded application.
  lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  if [ -x "$lsregister" ] && [ -f "$artwork/create-dmg.log" ]; then
    while IFS= read -r line; do
      if [[ "$line" =~ ^Mount\ dir:\ +(/Volumes/dmg\.[[:alnum:]]+)$ ]]; then
        "$lsregister" -u "${BASH_REMATCH[1]}/Snapin.app" >/dev/null 2>&1 || true
      fi
    done < "$artwork/create-dmg.log"
  fi
  # Only generated artwork in our validated temporary directory is disposable.
  rm -f "$artwork/installer-1x.png" "$artwork/installer-2x.png" "$artwork/background.tiff" "$artwork/create-dmg.log" "$artwork/hdiutil-attach.log" "$artwork/bin/hdiutil"
  rmdir "$artwork/bin" 2>/dev/null || true
  rmdir "$artwork" 2>/dev/null || true
  return "$result"
}
trap cleanup EXIT
swift "$root/scripts/render-installer.swift" "$artwork"
tiffutil -cathidpicheck "$artwork/installer-1x.png" "$artwork/installer-2x.png" \
  -out "$artwork/background.tiff"
mkdir "$artwork/bin"
cp "$root/scripts/packaging-hdiutil.sh" "$artwork/bin/hdiutil"
chmod 700 "$artwork/bin/hdiutil"
env SNAPIN_DMG_TRACE_DIR="$artwork" PATH="$artwork/bin:$PATH" create-dmg --volname Snapin --volicon "$root/Resources/AppIcon.icns" \
  --background "$artwork/background.tiff" \
  --window-pos 240 160 --window-size 720 440 \
  --icon-size 96 --text-size 13 \
  --icon Snapin.app 180 226 --hide-extension Snapin.app \
  --app-drop-link 540 226 --format UDZO --filesystem HFS+ \
  "$destination" "$payload" | tee "$artwork/create-dmg.log"
