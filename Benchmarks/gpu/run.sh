#!/bin/bash
set -euo pipefail
if [[ $# -lt 3 || $# -gt 4 || -z "${3:-}" || ( $# -eq 4 && "$4" != --smoke ) ]]; then
    echo "Usage: bash $0 BASE_CHECKOUT CANDIDATE_CHECKOUT OUTPUT_DIR [--smoke]" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
base="$1/Sources/XRCore/RendererShaders.swift"
candidate="$2/Sources/XRCore/RendererShaders.swift"
if ! grep -q 'half3 k \[\[user(k), flat\]\]' "$base" || grep -q 'struct EcoPipelines' "$base"; then
    echo "Expected the v1.2.4 Eco shader as the baseline." >&2
    exit 2
fi
if grep -q 'struct EcoPipelines' "$candidate"; then
    if grep -q 'half3 kg = half3(pow' "$candidate"; then
        echo "Candidate contains both Eco patches. Compare one patch at a time." >&2
        exit 2
    fi
    mode=SHARPEN
elif grep -q 'half3 kg = half3(pow' "$candidate"; then
    mode=COLOR
else
    echo "Expected an Eco color or sharpening patch as the candidate." >&2
    exit 2
fi
mkdir -p "$3/tmp" "$3/modules"
out=$(cd "$3" && pwd)
export TMPDIR="$out/tmp" CLANG_MODULE_CACHE_PATH="$out/modules"

# Keep both Metal sources intact. Only the baseline Swift namespace needs a new name.
sed 's/public enum RendererShaders/public enum BaselineShaders/' "$base" > "$out/BaselineShaders.swift"
{ echo 'import Foundation'; sed -n '/^struct SplitMix {/,/^}$/p' "$1/Sources/xrcheck/main.swift"; } > "$out/SplitMix.swift"
swiftc -O -whole-module-optimization -D "$mode" -module-cache-path "$out/modules" \
    "$here/main.swift" "$out/BaselineShaders.swift" "$candidate" "$1/Sources/XRCore/SpatialMath.swift" \
    "$out/SplitMix.swift" -o "$out/eco"
"$out/eco" "${@:4}" | tee "$out/results.txt"
