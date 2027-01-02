#!/bin/bash
set -euo pipefail
if [[ $# -lt 3 || $# -gt 4 || -z "${3:-}" ]]; then
    echo "Usage: bash $0 BASE_CHECKOUT STILL_CHECKOUT OUTPUT_DIR [XRCORE_RELEASE_DIR]" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
base="$1/Sources/XRealDesk/Compositor.swift"
src="$2/Sources/XRealDesk"
still="$src/Compositor.swift"
bin="${4:-$2/.build/release}"
if [[ ! -r "$bin/Modules/XRCore.swiftmodule" ]]; then
    echo "Build XRCore first: swift build --package-path \"$2\" -c release --target XRCore" >&2
    exit 2
fi
if ! grep -q 'let viewMoved = lastDrawnView.map' "$base" ||
   ! grep -q 'let stillNoise = viewMoved' "$still" ||
   ! grep -q 'static func canReuseStillView' "$still"; then
    echo "Expected v1.2.4 first and the still-view change second." >&2
    exit 2
fi
mkdir -p "$3/tmp" "$3/modules"
out=$(cd "$3" && pwd)
export TMPDIR="$out/tmp" CLANG_MODULE_CACHE_PATH="$out/modules"

# Keep the production expressions intact. The replay supplies pose, key and view history.
{
    printf '%s\n' 'import Foundation' 'import simd' 'import XRCore'
    sed -n '/^enum TrackingMode:/,/^}$/p' "$src/Settings.swift"
    echo 'enum Renderer {'
    sed -n '/^    struct Style {/,/^    }$/p' "$src/Renderer.swift"
    echo '}'
    echo 'extension Replay {'
    sed -n '/^    struct Config {/,/^    }$/p; /^    static func canReuseStillView(/,/^    }$/p' "$still"
    echo '    func baseline(_ viewRot: simd_quatf, _ keyNow: [Double]) -> Bool {'
    sed -n '/^        let viewMoved =/p; /^        let unchanged =/p' "$base"
    echo '        return unchanged'
    echo '    }'
    echo '    func candidate(_ viewRot: simd_quatf, _ keyNow: [Double], _ hid: Sample) -> Bool {'
    sed -n '/^        let nominal =/p; /^        var headSpeed:/p; /^        var stillRotation:/p
        /^        if let pose = hid.pose,/,/^            headRate =/ { /headRate =/d; p; }' "$still"
    echo '        }'
    sed -n '/^        let viewDelta =/,/^        let viewMoved =/p
        /^        let stillNoise =/,/^        let unchanged =/p' "$still"
    echo '        return unchanged'
    echo '    }'
    echo '}'
} > "$out/decisions.swift"

swiftc -O -whole-module-optimization -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$out/modules" -I "$bin/Modules" "$bin"/XRCore.build/*.o \
    -lz -framework IOKit "$out/decisions.swift" "$here/main.swift" -o "$out/replay"
"$out/replay" | tee "$out/results.txt"
