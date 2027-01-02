#!/bin/bash
# Run with bash scripts/check-capture-recovery.sh on macOS. Exercises display recovery
# without recording a screen. Missing displays, lookup errors and permission denial are simulated.
set -euo pipefail
cd "$(dirname "$0")/.."

src=Sources/XRealDesk/ScreenCapturer.swift
tests=Tests/CaptureRecovery
build="$PWD/.build/capture-recovery"
export TMPDIR="$build/tmp/"
mkdir -p "$TMPDIR" "$build/modules"

# Check against the actual frameworks first, then substitute only external services.
# Compiling the fixture in the same file gives it access to the private lifecycle state.
swiftc -module-cache-path "$build/modules" -typecheck "$src" "$tests/stubs.swift"
{
    perl -pe 's/\b(CGDisplayIs\w+|CGPreflightScreenCaptureAccess|CACurrentMediaTime|MTLDevice|SCStream|SCStreamOutput|SCStreamDelegate|SCContentFilter|SCShareableContent|SCDisplay)\b/Fake$1/g' "$src"
    printf '\n'
    cat "$tests/stubs.swift"
    printf '\n#sourceLocation(file: "Tests/CaptureRecovery/fixtures.swift", line: 1)\n'
    cat "$tests/fixtures.swift"
} | swiftc -parse-as-library -module-cache-path "$build/modules" -o "$build/check" -
"$build/check"
