#!/bin/bash
# Makes a folder to carry SideHub to another Mac:
#   SideHub/                      the Xcode project with everything it needs to build
#   Install SideHub Helper.pkg    installs the menu bar helper into /Applications
#   Read Me.txt
# Usage: [TEAM=ABCDE12345] scripts/make_mac_bundle.sh [output folder]   (default: ~/Desktop/SideHub for Another Mac)
# TEAM picks the Apple team the copy signs with (default: the one in SideHub.local.xcconfig).
set -euo pipefail
export COPYFILE_DISABLE=1
cd "$(dirname "$0")/.."
ROOT="$PWD"
OUT="${1:-$HOME/Desktop/SideHub for Another Mac}"
WORK="$(mktemp -d -t sidehub-bundle)"
trap 'rm -rf "$WORK"' EXIT

echo "• Building SideHub Helper (Apple silicon + Intel)…"
cd Mac/SideHubHelper
swift build -c release --arch arm64 --arch x86_64 >"$WORK/helper-build.log" 2>&1 \
  || { grep -E "error" "$WORK/helper-build.log" || tail -n 30 "$WORK/helper-build.log"; exit 1; }
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/SideHubHelper"
cd "$ROOT"

APP="$WORK/root/Applications/SideHub Helper.app"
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
</dict></plist>
PLIST
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
xattr -cr "$APP"; find "$APP" -name "._*" -delete

# After install: point the helper at the SideHub folder sitting next to the .pkg, then open it.
mkdir -p "$WORK/scripts"
cat > "$WORK/scripts/postinstall" <<'POST'
#!/bin/bash
PKG_DIR="$(dirname "$1")"
USER_NAME="$(stat -f %Su /dev/console)"
[ -n "$USER_NAME" ] && [ "$USER_NAME" != "root" ] || exit 0
USER_ID="$(id -u "$USER_NAME")"
if [ -d "$PKG_DIR/SideHub/App/LiveContainer.xcodeproj" ]; then
  launchctl asuser "$USER_ID" sudo -u "$USER_NAME" defaults write app.sidehub.helper projectRoot "$PKG_DIR/SideHub"
fi
pkill -x SideHubHelper 2>/dev/null || true
launchctl asuser "$USER_ID" sudo -u "$USER_NAME" open "/Applications/SideHub Helper.app" || true
exit 0
POST
chmod +x "$WORK/scripts/postinstall"

echo "• Copying the project…"
rm -rf "$OUT"
mkdir -p "$OUT/SideHub"
rsync -a \
  --exclude '/build/' --exclude '/upstream/' --exclude '.git/' --exclude '.build/' \
  --exclude 'xcuserdata/' --exclude 'DerivedData/' --exclude '.DS_Store' \
  "$ROOT/" "$OUT/SideHub/"

# One team for every part: drop any team Xcode wrote into single targets, and set the copy's team.
sed -E -i '' 's/DEVELOPMENT_TEAM = [A-Z0-9]{10};/DEVELOPMENT_TEAM = "$(DEVELOPMENT_TEAM)";/' "$OUT/SideHub/App/LiveContainer.xcodeproj/project.pbxproj"
if [ -n "${TEAM:-}" ]; then
  [[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "TEAM must be a 10-character Team ID"; exit 1; }
  printf 'DEVELOPMENT_TEAM = %s\n' "$TEAM" > "$OUT/SideHub/SideHub.local.xcconfig"
fi
echo "• Team: $(sed -n 's/^DEVELOPMENT_TEAM *= *//p' "$OUT/SideHub/SideHub.local.xcconfig")"

echo "• Making the installer…"
pkgbuild --root "$WORK/root" --scripts "$WORK/scripts" \
  --identifier app.sidehub.helper.pkg --version 1.0 --install-location / \
  "$OUT/Install SideHub Helper.pkg" >/dev/null

cat > "$OUT/Read Me.txt" <<'TXT'
SideHub for another Mac
=======================

Keep this folder together: the installer finds the SideHub folder next to it.
Move it first (for example to Documents) if you want it somewhere else.

1. Install Xcode from the App Store and open it once.
   Xcode ▸ Settings ▸ Accounts ▸ + ▸ Apple ID: sign in with the SAME Apple ID you use for SideHub now.
   (A different Apple ID makes a separate SideHub without your apps and saves.)

2. Double-click "Install SideHub Helper.pkg".
   If macOS says it can't check it: System Settings ▸ Privacy & Security ▸ "Open Anyway".
   SideHub Helper appears in the menu bar and opens at login.

3. Build SideHub: open SideHub/App/LiveContainer.xcodeproj (or menu bar ▸ "Open SideHub Project in Xcode").
   Scheme: LiveContainer (that's SideHub). Destination: your iPhone. Press Run (⌘R).
   Or let the helper do it: menu bar ▸ "Install SideHub on iPhone" / "Reinstall SideHub Now".
   The first build downloads a few Swift packages, so it needs internet and takes several minutes.

If the helper says it can't find the project, use menu bar ▸ "Choose SideHub Folder…" and pick the SideHub folder.
TXT

TEAM_USED="$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' "$OUT/SideHub/SideHub.local.xcconfig")"
cat >> "$OUT/Read Me.txt" <<TXT

This copy signs with Apple team $TEAM_USED, so it builds the SideHub with bundle ID com.sidehub.app.$TEAM_USED.
Sign Xcode in with the Apple ID that owns team $TEAM_USED. A SideHub built with a different team is a
separate app on the iPhone with its own apps and saves.
TXT

echo "Done: $OUT"
du -sh "$OUT"/* | sed 's/^/  /'
