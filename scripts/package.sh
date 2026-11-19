#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
command -v create-dmg >/dev/null || {
    echo 'Release blocked: install packaging dependency create-dmg first.' >&2
    exit 1
}
# Fail before building: ad-hoc signatures bind consent to a single binary hash.
identity="${SCREENPIN_SIGNING_IDENTITY:-}"
mode="${SCREENPIN_SIGNING_MODE:-developer-id}"
if ! [[ "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo 'Release blocked: set SCREENPIN_SIGNING_IDENTITY to the SHA-1 of an existing Developer ID Application identity. No ad-hoc fallback.' >&2
    exit 1
fi
sign_args=(--timestamp)
helper_sign_args=(--timestamp)
if [ "$mode" = local ]; then
    keychain="${SCREENPIN_SIGNING_KEYCHAIN:?Local signing requires an explicit keychain}"
    identities=$(security find-identity -p codesigning "$keychain")
    if ! printf '%s\n' "$identities" | grep -iF "$identity" | grep -q '"ScreenPin Local Signing"'; then
        echo 'Release blocked: local signing identity not valid or available in the selected keychain.' >&2
        exit 1
    fi
    sign_args=(--timestamp=none --keychain "$keychain" --requirements "=designated => identifier \"local.screenpin.app\" and certificate leaf = H\"$identity\"")
    # The standalone helper has its own code identifier. Keep the app's stable designated
    # requirement on the outer bundle, while signing nested code with the same certificate.
    helper_sign_args=(--timestamp=none --keychain "$keychain")
elif [ "$mode" = developer-id ]; then
    identities=$(security find-identity -v -p codesigning)
    if ! printf '%s\n' "$identities" | grep -iF "$identity" | grep -q '"Developer ID Application:'; then
    echo 'Release blocked: the selected Developer ID Application identity is not valid or available.' >&2
    exit 1
    fi
else
    echo 'Release blocked: unsupported signing mode.' >&2
    exit 1
fi
previous="${SCREENPIN_PREVIOUS_APP:-}"
if [ -n "$previous" ]; then
    bash scripts/verify-signing.sh "$previous" >/dev/null
elif [ "${SCREENPIN_FIRST_SIGNED_RELEASE:-0}" != 1 ]; then
    echo 'Release blocked: provide SCREENPIN_PREVIOUS_APP for identity continuity verification; use SCREENPIN_FIRST_SIGNED_RELEASE=1 only for the initial migration (fresh consent required).' >&2
    exit 1
fi
# Explicit, same-platform synthetic baseline only. This benchmark never captures screens,
# changes clipboard/history or writes into the app payload. Node is a build-machine tool.
if [ -n "${SNAPIN_PERFORMANCE_BASELINE:-}" ]; then
    if [[ "$SNAPIN_PERFORMANCE_BASELINE" != /* ]] || [ ! -f "$SNAPIN_PERFORMANCE_BASELINE" ]; then
        echo 'Release blocked: SNAPIN_PERFORMANCE_BASELINE must name an existing absolute baseline file.' >&2
        exit 1
    fi
    command -v node >/dev/null || { echo 'Release blocked: Node is required for the requested performance gate.' >&2; exit 1; }
    node scripts/check-ocr-performance.mjs --baseline "$SNAPIN_PERFORMANCE_BASELINE"
fi
bash scripts/build-icon.sh
swift build -c release
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)
out="$root/dist"
release="$out/Snapin-$version"
if [ -e "$release" ]; then
    echo "Release already exists; preserve it and increment the version before packaging: $release" >&2
    exit 1
fi
mkdir -p "$out"
stage=$(mktemp -d "$out/.package.XXXXXX")
mv "$stage" "$stage.noindex"
stage="$stage.noindex"
cleanup() {
    case "$stage" in "$out"/.package.*) rm -rf -- "$stage" ;; esac
}
trap cleanup EXIT
app="$stage/payload/Snapin.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources" "$stage/delivery"
cp .build/release/ScreenPin "$app/Contents/MacOS/ScreenPin"
cp .build/release/SnapinMCP "$app/Contents/Helpers/snapin-mcp"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
# Ship only the reviewed integration instructions, never the user's installed skill/config tree.
skill_source="$root/integrations/codex/skills/snapin-screenshot"
skill_destination="$app/Contents/Resources/CodexSkill"
mkdir -p "$skill_destination/agents" "$skill_destination/references"
cp "$skill_source/SKILL.md" "$skill_destination/SKILL.md"
cp "$skill_source/agents/openai.yaml" "$skill_destination/agents/openai.yaml"
cp "$skill_source/references/setup.md" "$skill_destination/references/setup.md"
# Swift's linker may add its builder-only toolchain runtime fallback to LC_RPATH.
# Keep system/@loader_path searches, but do not ship an Xcode installation path.
# Modify only unsigned staged executables; never patch the installed app or a
# previously delivered artifact. The strict compatibility gate below checks that
# every remaining dependency still resolves to the OS or the reviewed bundle.
for binary in "$app/Contents/MacOS/ScreenPin" "$app/Contents/Helpers/snapin-mcp"; do
    while IFS= read -r runtime_path; do
        case "$runtime_path" in
            /Applications/Xcode*.app/Contents/Developer/Toolchains/*.xctoolchain/usr/lib/swift*/macosx|\
            /Library/Developer/CommandLineTools/usr/lib/swift*/macosx)
                /usr/bin/install_name_tool -delete_rpath "$runtime_path" "$binary"
                ;;
        esac
    done < <(/usr/bin/otool -l "$binary" | /usr/bin/awk '
        /cmd LC_RPATH/ { waiting = 1; next }
        waiting && /path .* \(offset [0-9]+\)/ {
            sub(/^[[:space:]]*path /, ""); sub(/ \(offset [0-9]+\).*$/, "")
            print; waiting = 0
        }')
done
codesign --force "${helper_sign_args[@]}" --identifier local.screenpin.mcp --options runtime --sign "$identity" "$app/Contents/Helpers/snapin-mcp"
codesign --force "${sign_args[@]}" --options runtime --sign "$identity" "$app"
bash scripts/verify-signing.sh "$app" "$previous" > "$stage/delivery/designated-requirement.txt"
# Privacy invariant: the distributable payload is built from an explicit allowlist. If a future
# packaging change accidentally copies history, preferences, caches, logs, signing material, or
# any other file, fail closed before the DMG is created. Add intentional resources here explicitly.
expected_payload=$(printf '%s\n' \
    'Snapin.app/Contents/Info.plist' \
    'Snapin.app/Contents/Helpers/snapin-mcp' \
    'Snapin.app/Contents/MacOS/ScreenPin' \
    'Snapin.app/Contents/Resources/AppIcon.icns' \
    'Snapin.app/Contents/Resources/CodexSkill/SKILL.md' \
    'Snapin.app/Contents/Resources/CodexSkill/agents/openai.yaml' \
    'Snapin.app/Contents/Resources/CodexSkill/references/setup.md' \
    'Snapin.app/Contents/_CodeSignature/CodeResources' | LC_ALL=C sort)
actual_payload=$(find "$stage/payload" -type f -print | while IFS= read -r file; do
    printf '%s\n' "${file#"$stage/payload/"}"
done | LC_ALL=C sort)
if [ "$actual_payload" != "$expected_payload" ]; then
    printf 'Release blocked: unexpected file in DMG payload.\nExpected:\n%s\nActual:\n%s\n' \
        "$expected_payload" "$actual_payload" >&2
    exit 1
fi
bash scripts/check-release-compatibility.sh "$app"
# Release binaries must not disclose this builder's user or workspace path.
if strings "$app/Contents/MacOS/ScreenPin" "$app/Contents/Helpers/snapin-mcp" | grep -Fq "$HOME/"; then
    echo 'Release blocked: an executable contains the current user home path.' >&2
    exit 1
fi
echo 'Signed build only: not notarized. Local self-signed packages are for this Mac, not trusted public distribution.' >&2
bash scripts/build-installer.sh "$stage/payload" "$stage/delivery/Snapin.dmg"
hdiutil verify "$stage/delivery/Snapin.dmg"
# Keep historical releases recoverable without exposing another runnable bundle
# to Launch Services / application pickers each time we package a version.
/usr/bin/ruby scripts/app-archive.rb create "$app" "$stage/delivery/Snapin.app.zip"
mv "$stage/delivery" "$release"
echo "$release/Snapin.dmg"
