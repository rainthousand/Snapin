#!/bin/bash
# Reuse the existing identity. Never create/rotate keys or reset privacy permissions.
set -euo pipefail
cd "$(dirname "$0")/.."
signing_dir="${SCREENPIN_SIGNING_DIR:-$HOME/Library/Application Support/ScreenPin/Signing}"
certificate="$signing_dir/certificate.pem"
if [ ! -f "$certificate" ]; then
    echo 'Missing existing ScreenPin/Snapin certificate. Do not silently generate a replacement.' >&2
    exit 1
fi
export SCREENPIN_SIGNING_MODE=local
export SCREENPIN_SIGNING_IDENTITY
SCREENPIN_SIGNING_IDENTITY=$(/usr/bin/openssl x509 -in "$certificate" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')
export SCREENPIN_SIGNING_KEYCHAIN="${SCREENPIN_SIGNING_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
# Normal upgrades compare against the current branded app, or the legacy ScreenPin path
# during the one-time rename. Both use the same bundle identifier and certificate.
if [ "${SCREENPIN_FIRST_SIGNED_RELEASE:-0}" != 1 ]; then
    if [ -z "${SCREENPIN_PREVIOUS_APP:-}" ]; then
        if [ -e /Applications/Snapin.app ]; then
            SCREENPIN_PREVIOUS_APP=/Applications/Snapin.app
        else
            SCREENPIN_PREVIOUS_APP=/Applications/ScreenPin.app
        fi
    fi
    export SCREENPIN_PREVIOUS_APP
fi
exec bash scripts/package.sh
