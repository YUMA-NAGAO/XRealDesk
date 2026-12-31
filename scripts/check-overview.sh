#!/bin/bash
# Run in a logged-in macOS session. Shows a small temporary Metal test window.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product XRealDesk
bin="$(swift build -c release --show-bin-path)"
files=()
for f in Sources/XRealDesk/*.swift; do
    case "$f" in
        Sources/XRealDesk/main.swift|Sources/XRealDesk/Log.swift) continue ;;
    esac
    files+=("$f")
done
swiftc -target "$(uname -m)-apple-macosx14.0" -module-name XROverviewTest \
    -I "$bin/Modules" -I Sources/CVirtualDisplay/include \
    "$bin"/XRCore.build/*.o "$bin"/CVirtualDisplay.build/*.o -lz \
    "${files[@]}" Tests/OverviewRendering/main.swift -o "$bin/overview-check"
"$bin/overview-check"
