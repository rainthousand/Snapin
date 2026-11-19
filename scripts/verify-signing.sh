#!/bin/bash
# Read-only release gate. Never changes signatures, trust settings or TCC.
set -euo pipefail
app="${1:?Usage: verify-signing.sh APP [PREVIOUS_APP]}"
codesign --verify --deep --strict "$app"
details=$(codesign -d --verbose=4 "$app" 2>&1)
if [ "${SCREENPIN_SIGNING_MODE:-developer-id}" = local ]; then
    identity="${SCREENPIN_SIGNING_IDENTITY:-}"
    if ! [[ "$identity" =~ ^[[:xdigit:]]{40}$ ]] || [[ "$details" == *'Signature=adhoc'* ]]; then
        echo 'Release blocked: certificate-backed local signature required.' >&2
        exit 1
    fi
    codesign --verify --strict -R "=identifier \"local.screenpin.app\" and certificate leaf = H\"$identity\"" "$app"
elif ! [[ "$details" == *'Authority=Developer ID Application:'* ]] ||
   [[ "$details" == *'Signature=adhoc'* ]] ||
   [[ "$details" == *'TeamIdentifier=not set'* ]]; then
    echo "Release blocked: Developer ID Application signature required: $app" >&2
    exit 1
fi
requirement=$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p;s/^# designated => //p')
if [ -z "$requirement" ] || [[ "$requirement" == *cdhash* ]]; then
    echo 'Release blocked: missing or build-hash-bound designated requirement.' >&2
    exit 1
fi
if [ "${SCREENPIN_SIGNING_MODE:-developer-id}" = local ]; then
    expected="identifier \"local.screenpin.app\" and certificate leaf = H\"$identity\""
    if [ "$(printf '%s' "$requirement" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')" ]; then
        echo 'Release blocked: local designated requirement must pin exactly the bundle ID and signing certificate.' >&2
        exit 1
    fi
fi
if [ -n "${2:-}" ]; then
    # Check the previous artifact too: an ad-hoc -> signed migration needs fresh consent.
    bash "$0" "$2" >/dev/null
    previous=$(codesign -d -r- "$2" 2>&1 | sed -n 's/^designated => //p;s/^# designated => //p')
    codesign --verify --strict -R "=$previous" "$app"
    codesign --verify --strict -R "=$requirement" "$2"
fi
printf '%s\n' "$requirement"
