#!/bin/bash
# Builds XRealDesk.app (release) into ./build.
# Usage: scripts/build-app.sh [--install] [--dmg] [--zip]
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
APP="$ROOT/build/XRealDesk.app"
VERSION=1.2.3

# macOS 27 (Golden Gate) / Swift 6.4 fix: SwiftUI @State macros require full Xcode when installed.
# If xcode-select points to Command Line Tools, prefer /Applications/Xcode.app for this build only.
ACTIVE_DEV=$(xcode-select -p 2>/dev/null || true)
if [[ "$ACTIVE_DEV" == *"CommandLineTools"* ]] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  echo "Using $DEVELOPER_DIR (macOS 27 SwiftUI macro toolchain fix)"
fi

swift build -c release --product XRealDesk
BIN=$(swift build -c release --product XRealDesk --show-bin-path)/XRealDesk

# Stage and sign outside iCloud Desktop/Documents so fileproviderd does not inject com.apple.FinderInfo
# xattrs that break strict codesign verification.
STAGE_ROOT=$(mktemp -d /tmp/xrealdesk-stage.XXXXXX)
trap 'rm -rf "$STAGE_ROOT"' EXIT
STAGED_APP="$STAGE_ROOT/XRealDesk.app"

mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"
cp "$BIN" "$STAGED_APP/Contents/MacOS/XRealDesk"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$STAGED_APP/Contents/Resources/"

cat > "$STAGED_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.xrealdesk.app</string>
  <key>CFBundleName</key><string>XRealDesk</string>
  <key>CFBundleDisplayName</key><string>XRealDesk</string>
  <key>CFBundleExecutable</key><string>XRealDesk</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key><string>XRealDesk shows your virtual screens inside your XREAL glasses.</string>
</dict>
</plist>
PLIST

xattr -cr "$STAGED_APP" 2>/dev/null || true

IDENTITY="XRealDesk Local Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  codesign --force --deep --options runtime --sign "$IDENTITY" "$STAGED_APP" 2>&1 | grep -v "replacing existing signature" || true
  echo "Signed with '$IDENTITY'"
else
  codesign --force --deep --sign - "$STAGED_APP"
  echo "Ad-hoc signed (run scripts/make-signing-cert.sh once so permissions survive rebuilds)"
fi

codesign --verify --deep --strict "$STAGED_APP"
echo "Verified signature on staged bundle"

mkdir -p "$ROOT/build"
rm -rf "$APP"
ditto --norsrc "$STAGED_APP" "$APP"

prepare_kit() {
  local dest="$1"
  mkdir -p "$dest"
  ditto --norsrc "$STAGED_APP" "$dest/XRealDesk.app"
  if [ -d "$ROOT/scripts/kit" ]; then
    for f in "$ROOT/scripts/kit"/*; do
      cp "$f" "$dest/"
    done
    chmod +x "$dest"/*.command 2>/dev/null || true
    xattr -cr "$dest" 2>/dev/null || true
  fi
}

for arg in "$@"; do
  case "$arg" in
    --install)
      pkill -f 'MacOS/XRealDesk$' 2>/dev/null && sleep 1 || true   # the app only: the display host keeps the screens
      rm -rf /Applications/XRealDesk.app
      ditto --norsrc "$STAGED_APP" /Applications/XRealDesk.app
      echo "Installed to /Applications/XRealDesk.app"
      ;;
    --dmg)
      DMG="$ROOT/build/XRealDesk-${VERSION}-macOS-arm64.dmg"
      DMG_STAGE="$STAGE_ROOT/dmg"
      prepare_kit "$DMG_STAGE"
      ln -s /Applications "$DMG_STAGE/Applications"
      rm -f "$DMG"
      hdiutil create -volname "XRealDesk ${VERSION} (M1 Air)" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG" >/dev/null
      echo "Packaged $DMG"
      ;;
    --zip)
      ZIP="$ROOT/build/XRealDesk-${VERSION}-M1-Air-Kit.zip"
      ZIP_STAGE="$STAGE_ROOT/XRealDesk-${VERSION}-M1-Air-Kit"
      prepare_kit "$ZIP_STAGE"
      rm -f "$ZIP"
      ditto -c -k --norsrc --keepParent "$ZIP_STAGE" "$ZIP"
      echo "Packaged $ZIP"
      ;;
  esac
done
echo "Built $APP"
