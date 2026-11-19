#!/bin/bash
# Explicit local replacement/rollback. Preserve old apps as non-indexable archives.
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/.." && pwd)"
source_input="${1:?Usage: install-local.sh /absolute/path/Snapin.app[.zip] [--check]}"
if [[ "$source_input" != /* ]] || { [[ "$(basename "$source_input")" != Snapin.app ]] && [[ "$(basename "$source_input")" != Snapin.app.zip ]]; }; then
  echo 'Provide an absolute path to Snapin.app or Snapin.app.zip.' >&2
  exit 1
fi
input_stage=''
cleanup_input() {
  if [ -n "$input_stage" ] && [ -d "$input_stage" ]; then rm -rf -- "$input_stage"; fi
}
trap cleanup_input EXIT
source_app="$source_input"
if [[ "$source_input" = *.zip ]]; then
  input_stage=$(mktemp -d "${TMPDIR:-/tmp}/snapin-install.XXXXXX")
  mv "$input_stage" "$input_stage.noindex"
  input_stage="$input_stage.noindex"
  source_app=$(/usr/bin/ruby "$root/scripts/app-archive.rb" extract "$source_input" "$input_stage")
  if [ "$(basename "$source_app")" != Snapin.app ]; then echo 'Archive must contain Snapin.app.' >&2; exit 1; fi
fi
installed=/Applications/Snapin.app
legacy=/Applications/ScreenPin.app
if [ "$source_app" = "$installed" ] || [ "$source_app" = "$legacy" ] || [ "$source_app" -ef "$installed" ] || [ "$source_app" -ef "$legacy" ]; then
  echo 'Source must not be the installed app.' >&2
  exit 1
fi
export SCREENPIN_SIGNING_MODE=local
export SCREENPIN_SIGNING_IDENTITY=D89EF3ED7B2E3181EFEE64E4365DBD9A6D46046A
previous=''
if [ -e "$installed" ]; then
  previous="$installed"
elif [ -e "$legacy" ]; then
  previous="$legacy"
fi
if [ -n "$previous" ]; then
  bash "$root/scripts/verify-signing.sh" "$source_app" "$previous"
else
  bash "$root/scripts/verify-signing.sh" "$source_app"
fi
# If both names exist, require both to have the same signing identity before moving either.
if [ -e "$installed" ] && [ -e "$legacy" ]; then
  bash "$root/scripts/verify-signing.sh" "$source_app" "$legacy" >/dev/null
fi
if [ "${2:-}" = --check ]; then exit 0; fi
if [ -n "${2:-}" ]; then echo 'Unknown option.' >&2; exit 1; fi
stage=$(mktemp -d /Applications/.snapin-update.XXXXXX)
mv "$stage" "$stage.noindex"
stage="$stage.noindex"
backup=''
backup_app=''
legacy_backup=''
replaced=0
new_installed=0
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
rename_exact() {
  # Unlike mv, never interpret an existing directory as a container and create
  # a nested Snapin.app. A nonempty concurrent destination fails closed.
  /usr/bin/ruby -e 'File.rename(ARGV[0], ARGV[1])' "$1" "$2"
}
finish() {
  result=$?
  if [ "$result" -ne 0 ] && [ "$replaced" = 1 ]; then
    restoration_failed=0
    if [ "$new_installed" = 1 ] && [ -e "$installed" ]; then
      rename_exact "$installed" "$stage/failed-Snapin.app" || restoration_failed=1
    fi
    if [ -n "$backup_app" ] && [ -e "$backup_app" ]; then
      if [ -e "$installed" ] || [ -L "$installed" ]; then restoration_failed=1
      else rename_exact "$backup_app" "$installed" || restoration_failed=1; fi
    fi
    if [ -n "$legacy_backup" ] && [ -e "$legacy_backup" ]; then
      if [ -e "$legacy" ] || [ -L "$legacy" ]; then restoration_failed=1
      else rename_exact "$legacy_backup" "$legacy" || restoration_failed=1; fi
    fi
    if [ -x "$lsregister" ]; then
      if [ -e "$installed" ]; then "$lsregister" -f "$installed" >/dev/null 2>&1 || true; fi
      if [ -e "$legacy" ]; then "$lsregister" -f "$legacy" >/dev/null 2>&1 || true; fi
    fi
    if [ "$restoration_failed" = 1 ]; then
      echo "Install failed; destination changed concurrently. Previous app(s) and diagnostics preserved: $stage" >&2
    else
      echo "Install failed; previous app(s) restored. Diagnostic files preserved: $stage" >&2
    fi
  fi
  # Remove only an empty staging directory; never recursively delete application data.
  rmdir "$stage" 2>/dev/null || true
  cleanup_input
}
trap finish EXIT
ditto "$source_app" "$stage/Snapin.app"
if [ -n "$previous" ]; then
  bash "$root/scripts/verify-signing.sh" "$stage/Snapin.app" "$previous" >/dev/null
else
  bash "$root/scripts/verify-signing.sh" "$stage/Snapin.app" >/dev/null
fi
running=$(pgrep -f '^/Applications/(Snapin|ScreenPin)\.app/Contents/MacOS/ScreenPin([[:space:]]|$)' || true)
if [ -n "$running" ]; then
  if [ "${SCREENPIN_RESTART:-0}" != 1 ]; then
    echo 'Save any pins and quit Snapin/ScreenPin first. Explicit SCREENPIN_RESTART=1 permits restart.' >&2
    exit 1
  fi
  for pid in $running; do
    if ps -p "$pid" -o command= | grep -Eq '^/Applications/(Snapin|ScreenPin)\.app/Contents/MacOS/ScreenPin'; then
      kill -TERM "$pid"
    fi
  done
  for attempt in {1..30}; do
    if ! pgrep -f '^/Applications/(Snapin|ScreenPin)\.app/Contents/MacOS/ScreenPin([[:space:]]|$)' >/dev/null; then break; fi
    sleep 0.1
  done
  if pgrep -f '^/Applications/(Snapin|ScreenPin)\.app/Contents/MacOS/ScreenPin([[:space:]]|$)' >/dev/null; then
    echo 'Snapin/ScreenPin has not exited; installed apps were not changed.' >&2
    exit 1
  fi
fi
mkdir -p "$root/dist"
backup=$(mktemp -d "$root/dist/installed-backup.XXXXXX")
mv "$backup" "$backup.noindex"
backup="$backup.noindex"
# A renamed .rollback still has Info.plist and can remain a registered bundle.
# Archive before moving anything; if this fails the current installation remains.
if [ -e "$installed" ]; then
  /usr/bin/ruby "$root/scripts/app-archive.rb" create "$installed" "$backup/Snapin.app.zip"
fi
if [ -e "$legacy" ]; then
  /usr/bin/ruby "$root/scripts/app-archive.rb" create "$legacy" "$backup/ScreenPin.app.zip"
fi
replaced=1
if [ -e "$installed" ]; then
  rename_exact "$installed" "$stage/Snapin.previous"
  backup_app="$stage/Snapin.previous"
fi
if [ -e "$legacy" ]; then
  rename_exact "$legacy" "$stage/ScreenPin.previous"
  legacy_backup="$stage/ScreenPin.previous"
fi
rename_exact "$stage/Snapin.app" "$installed"
new_installed=1
continuity_backup=''
if [ "$previous" = "$installed" ]; then
  continuity_backup="$backup_app"
elif [ "$previous" = "$legacy" ]; then
  continuity_backup="$legacy_backup"
fi
if [ -n "$continuity_backup" ]; then
  bash "$root/scripts/verify-signing.sh" "$installed" "$continuity_backup"
else
  bash "$root/scripts/verify-signing.sh" "$installed"
fi
if [ "${SCREENPIN_RESTART:-0}" = 1 ]; then
  # LaunchServices can briefly retain the just-terminated instance and ignore a plain `open`.
  # Force a new launch, then keep rollback armed until the replacement is demonstrably alive.
  # Immediately after an atomic swap, Launch Services can return procNotFound
  # for the old instance. Retry once against the exact installed bundle; if a
  # process appeared despite the error, continue directly to the health check.
  if ! open -na "$installed"; then
    sleep 0.5
    if ! pgrep -f '^/Applications/Snapin\.app/Contents/MacOS/ScreenPin([[:space:]]|$)' >/dev/null; then
      if [ -x "$lsregister" ]; then "$lsregister" -f "$installed" >/dev/null 2>&1 || true; fi
      open -n "$installed"
    fi
  fi
  started=''
  for attempt in {1..30}; do
    started=$(pgrep -f '^/Applications/Snapin\.app/Contents/MacOS/ScreenPin([[:space:]]|$)' | head -n 1 || true)
    if [ -n "$started" ]; then break; fi
    sleep 0.1
  done
  if [ -z "$started" ]; then
    echo 'Replacement installed but did not start; restoring the previous app.' >&2
    exit 1
  fi
  sleep 0.5
  if ! ps -p "$started" -o command= | grep -q '^/Applications/Snapin\.app/Contents/MacOS/ScreenPin'; then
    echo 'Replacement exited during startup; restoring the previous app.' >&2
    exit 1
  fi
fi
replaced=0
# Only obsolete executable bundles owned by this completed transaction are
# removed; their validated ZIP backups remain available for explicit rollback.
for obsolete in "$backup_app" "$legacy_backup"; do
  if [ -n "$obsolete" ] && [ -e "$obsolete" ]; then
    # A pre-upgrade stdio helper can still be running from this exact Mach-O
    # inode. Unlinking it invalidates SecCodeCheckValiditySelf and prevents its
    # authenticated upgrade relay. Keep that inode via rename, not a copy, as
    # a plain executable with no surrounding application bundle to index.
    old_helper="$obsolete/Contents/Helpers/snapin-mcp"
    if [ -e "$old_helper" ] || [ -L "$old_helper" ]; then
      retained="$backup/retained-helper"
      if [ "$obsolete" = "$legacy_backup" ]; then retained="$retained/legacy"; fi
      if [ ! -f "$old_helper" ] || [ -L "$old_helper" ] || ! mkdir -p "$retained" || ! rename_exact "$old_helper" "$retained/snapin-mcp"; then
        # Do not delete a loaded executable when an unusual filesystem layout
        # cannot preserve its inode. The original stays in our hidden .noindex
        # transaction directory; the new canonical installation is already live.
        if [ -x "$lsregister" ]; then "$lsregister" -u "$obsolete" >/dev/null 2>&1 || true; fi
        echo "Old helper could not be retained; previous body preserved: $obsolete" >&2
        continue
      fi
    fi
    if [ -x "$lsregister" ]; then "$lsregister" -u "$obsolete" >/dev/null 2>&1 || true; fi
    rm -rf -- "$obsolete"
  fi
done
if [ -x "$lsregister" ]; then "$lsregister" -f "$installed" >/dev/null 2>&1 || true; fi
printf 'Installed version: '
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$installed/Contents/Info.plist"
if [ -f "$backup/Snapin.app.zip" ]; then printf 'Rollback archive Snapin: %s\n' "$backup/Snapin.app.zip"; fi
if [ -f "$backup/ScreenPin.app.zip" ]; then printf 'Rollback archive ScreenPin: %s\n' "$backup/ScreenPin.app.zip"; fi
if [ -n "${started:-}" ]; then printf 'Started PID: %s\n' "$started"; fi
