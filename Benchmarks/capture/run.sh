#!/bin/bash
set -euo pipefail
if [[ $# -ne 3 || -z "${3:-}" ]]; then
    echo "Usage: bash $0 BASE_CHECKOUT CAPTURE_CHECKOUT OUTPUT_DIR" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
base="$1/Sources/XRealDesk"
candidate="$2/Sources/XRealDesk"
if ! grep -Fq 'texCache: [IOSurfaceID: MTLTexture]' "$base/ScreenCapturer.swift" ||
   ! grep -Fq 'switchSampleSource(to stream: SCStream?, control: inout Control)' "$candidate/ScreenCapturer.swift"; then
    echo "Expected v1.2.4 first and the capture-cache change second." >&2
    exit 2
fi

mkdir -p "$3/tmp" "$3/modules"
out=$(cd "$3" && pwd)
export TMPDIR="$out/tmp" CLANG_MODULE_CACHE_PATH="$out/modules"

# Swift permits file-private access from an extension in the same file.
build_capture() {
    local src="$1" name="$2"
    {
        cat "$src/ScreenCapturer.swift"
        echo
        cat "$here/Benchmark.swift"
    } > "$out/$name.swift"
    swiftc -O -whole-module-optimization -parse-as-library -D "$name" \
        -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$out/modules" \
        "$out/$name.swift" "$src/TypingLatency.swift" -o "$out/$name"
}
build_capture "$base" BASE
build_capture "$candidate" CANDIDATE
{
    echo "variant,stage,slots,retained_bytes,footprint_delta_bytes,hits,samples"
    "$out/BASE"
    "$out/CANDIDATE"
} | tee "$out/results.csv"
