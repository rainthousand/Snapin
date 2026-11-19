#!/bin/bash
# Private PATH shim used only by build-installer.sh's create-dmg child process.
# Forget that child's mounted app while it still exists, before real detach.
set -u
scope="${SNAPIN_DMG_TRACE_DIR:-}"
if [ -z "$scope" ] || [[ "$scope" != /* ]] || [ ! -d "$scope" ] || [ -L "$scope" ]; then
  exec /usr/bin/hdiutil "$@"
fi
trace="$scope/hdiutil-attach.log"
if [ "${1:-}" = attach ]; then
  /usr/bin/hdiutil "$@" | /usr/bin/tee "$trace"
  exit "${PIPESTATUS[0]}"
fi
if [ "${1:-}" = detach ] && [[ "${2:-}" =~ ^/dev/disk[0-9]+(s[0-9]+)?$ ]] && [ -f "$trace" ] && [ ! -L "$trace" ]; then
  device="$2"
  lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  while IFS= read -r line; do
    if [[ "$line" =~ ^(/dev/disk[0-9]+(s[0-9]+)?)[[:space:]]+.*(/Volumes/dmg\.[[:alnum:]]+)$ ]]; then
      attached="${BASH_REMATCH[1]}"; mounted="${BASH_REMATCH[3]}"
      if [[ "$attached" = "$device" || "$attached" = "$device"s[0-9]* ]]; then
        app="$mounted/Snapin.app"
        if [ -d "$app" ] && [ ! -L "$app" ] && [ -x "$lsregister" ]; then
          identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)
          if [ "$identifier" = local.screenpin.app ]; then
            "$lsregister" -u "$app" >/dev/null 2>&1 || true
          fi
        fi
      fi
    fi
  done < "$trace"
fi
# Registration cleanup is best effort; preserve detach's arguments and result.
exec /usr/bin/hdiutil "$@"
