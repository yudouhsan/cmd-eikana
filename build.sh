#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
DIST_DIR="$SCRIPT_DIR/dist"
APP_NAME="CmdEikana"
APP_DIR="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
TMP_ICONSET="/tmp/CmdEikana.iconset"

echo "==> Cleaning previous build..."
rm -rf "$APP_DIR" "$TMP_ICONSET"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> Generating app icon..."
swift "$SCRIPT_DIR/scripts/generate_icon.swift" "$TMP_ICONSET"
iconutil -c icns "$TMP_ICONSET" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$TMP_ICONSET"

echo "==> Compiling Swift sources (Release, arm64)..."
swiftc \
    -O \
    -swift-version 5 \
    -target arm64-apple-macos13.0 \
    "$SCRIPT_DIR/Sources/CmdEikana/Settings.swift" \
    "$SCRIPT_DIR/Sources/CmdEikana/InputSwitcher.swift" \
    "$SCRIPT_DIR/Sources/CmdEikana/EventTapManager.swift" \
    "$SCRIPT_DIR/Sources/CmdEikana/LoginItemManager.swift" \
    "$SCRIPT_DIR/Sources/CmdEikana/AppDelegate.swift" \
    "$SCRIPT_DIR/Sources/CmdEikana/main.swift" \
    -framework Cocoa \
    -framework Carbon \
    -framework ApplicationServices \
    -framework ServiceManagement \
    -o "$MACOS_DIR/$APP_NAME"

echo "==> Copying Info.plist & signing bundle..."
cp "$SCRIPT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
codesign --force --deep --sign - --identifier "com.local.cmdeikana" "$APP_DIR"

echo "==> Build succeeded: $APP_DIR"

if [[ "${1:-}" == "--install" ]]; then
    echo "==> Installing to /Applications/$APP_NAME.app ..."
    pkill -x "$APP_NAME" 2>/dev/null || true
    sleep 0.3
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP_DIR" "/Applications/$APP_NAME.app"
    echo "==> Installed to /Applications/$APP_NAME.app"
fi
