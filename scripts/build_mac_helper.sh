#!/bin/bash
# Builds "SideHub Helper.app" (menu bar companion) and installs it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
cd Mac/SideHubHelper
BUILD_LOG="$(mktemp -t sidehub-helper-build)"
if ! swift build -c release >"$BUILD_LOG" 2>&1; then
    grep -E "error" "$BUILD_LOG" || tail -n 30 "$BUILD_LOG"
    echo "Helper build failed (full log: $BUILD_LOG)"
    exit 1
fi
grep -E "Build complete" "$BUILD_LOG" || true
rm -f "$BUILD_LOG"
BIN="$(swift build -c release --show-bin-path)/SideHubHelper"
[ -x "$BIN" ] || { echo "Helper build failed: $BIN missing"; exit 1; }

APP="$ROOT/build/SideHub Helper.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SideHubHelper"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>SideHubHelper</string>
  <key>CFBundleIdentifier</key><string>app.sidehub.helper</string>
  <key>CFBundleName</key><string>SideHub Helper</string>
  <key>CFBundleDisplayName</key><string>SideHub Helper</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Shows SideHub expiry notifications.</string>
  <key>SHProjectRoot</key><string>$ROOT</string>
</dict></plist>
PLIST
codesign --force --deep --sign - "$APP"

DEST="$HOME/Applications/SideHub Helper.app"
mkdir -p "$HOME/Applications"
pkill -x SideHubHelper 2>/dev/null || true
rm -rf "$DEST"
ditto "$APP" "$DEST"
echo "Installed: $DEST"
