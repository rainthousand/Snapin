#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
expect_rejection() {
    local label="$1" expected="$2" output
    shift 2
    if output=$("$@" 2>&1); then
        echo "FAIL: $label unexpectedly accepted" >&2
        exit 1
    fi
    if [[ "$output" != *"$expected"* ]]; then
        printf 'FAIL: %s: %s\n' "$label" "$output" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "$label"
}
expect_rejection 'missing identity' 'No ad-hoc fallback' env -u SCREENPIN_SIGNING_IDENTITY bash scripts/package.sh
expect_rejection 'explicit ad-hoc identity' 'No ad-hoc fallback' env SCREENPIN_SIGNING_IDENTITY=- bash scripts/package.sh
expect_rejection 'unavailable certificate' 'not valid or available' env SCREENPIN_SIGNING_IDENTITY=0000000000000000000000000000000000000000 bash scripts/package.sh
if [ -n "${1:-}" ]; then
    expect_rejection 'existing ad-hoc artifact' 'Developer ID Application signature required' bash scripts/verify-signing.sh "$1"
fi
