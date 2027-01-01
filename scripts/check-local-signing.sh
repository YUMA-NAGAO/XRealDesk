#!/bin/bash
# Regression check for a locally signed build. Uses only scratch app bundles.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/kit/signing.sh
xr_find_identity
[[ -n "$xr_identity" ]] || { echo "Set up local signing first." >&2; exit 1; }
base="${1:-build/XRealDesk.app}"
scratch=$(mktemp -d /tmp/xrealdesk-check.XXXXXX)
trap 'xr_trash "$scratch"' EXIT
xr_target="$scratch/XRealDesk.app"
# A missing name must be distinct from a keychain access error.
(
    xr_name="XRealDesk Local Signing - no match $$"
    xr_find_identity
    [[ -z "$xr_identity" ]]
)
xr_verify_update "$base"
xr_install "$base"
initial=$(xr_requirement "$xr_target")
# Simulate a failure after staging. Nothing should have been replaced.
(
    count=0
    xr_verify_update() { count=$((count + 1)); [[ $count == 1 ]]; }
    if xr_install "$base"; then exit 1; fi
)
if compgen -G "$scratch/.XRealDesk-install.*" >/dev/null; then
    echo "Leaked an installation stage" >&2; exit 1
fi
[[ $(xr_requirement "$xr_target") == "$initial" ]]
ditto --norsrc "$base" "$scratch/next.app"
plutil -replace CFBundleVersion -string 9999.0 "$scratch/next.app/Contents/Info.plist"
xr_sign_build "$scratch/next.app"
[[ $(xr_requirement "$scratch/next.app") == "$initial" ]]
# A failed cleanup must not turn a successful install into a reported failure.
(
    xr_trash() { return 1; }
    xr_install "$scratch/next.app"
) 2>"$scratch/cleanup.log"
grep -Fq "Update succeeded" "$scratch/cleanup.log"
[[ $(plutil -extract CFBundleVersion raw "$xr_target/Contents/Info.plist") == 9999.0 ]]

# Tampering and an explicit signer mismatch must both be rejected.
plutil -replace CFBundleVersion -string 9999.1 "$scratch/next.app/Contents/Info.plist"
if xr_verify_update "$scratch/next.app" 2>/dev/null; then
    echo "Unexpectedly accepted a modified bundle" >&2; exit 1
fi
if (xr_identity=0000000000000000000000000000000000000000; xr_verify_update "$base") 2>/dev/null; then
    echo "Unexpectedly accepted a signer mismatch" >&2; exit 1
fi
ditto --norsrc "$base" "$scratch/adhoc.app"
codesign --force --sign - "$scratch/adhoc.app"
if xr_install "$scratch/adhoc.app" 2>/dev/null; then
    echo "Unexpectedly accepted an ad-hoc replacement" >&2; exit 1
fi
# An isolated ad-hoc build may be verified, but cannot replace a signed app.
xr_identity=""
xr_verify_build "$scratch/adhoc.app"
if xr_verify_update "$scratch/adhoc.app" 2>/dev/null; then
    echo "Unexpectedly accepted a missing local identity" >&2; exit 1
fi
[[ $(xr_requirement "$xr_target") == "$initial" ]]
[[ $(plutil -extract CFBundleVersion raw "$xr_target/Contents/Info.plist") == 9999.0 ]]
echo "PASS: same-key update installed, ad-hoc fallback and signer change rejected."
