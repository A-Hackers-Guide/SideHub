#!/bin/bash
# One-time SideHub setup on your Mac:
#   1. finds your Apple Development Team ID (free Apple ID works)
#   2. fetches the pinned upstream sources if missing
#   3. builds SideStore (embedded into SideHub at build time)
#   4. builds + installs SideHub Helper (menu bar, opens at login)
#   5. opens the Xcode project so you can press Run with your iPhone selected
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

bold() { printf "\033[1m%s\033[0m\n" "$*"; }

xcodebuild -version >/dev/null 2>&1 || { echo "Install Xcode from the App Store first."; exit 1; }

# 1. Team ID
TEAM=""
if [ -f SideHub.local.xcconfig ]; then
  TEAM=$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' SideHub.local.xcconfig | tr -d ' ')
fi
if [ -z "$TEAM" ]; then
  # Xcode creates an "Apple Development" certificate once you've added your Apple ID; its OU is the Team ID.
  TEAM=$(security find-certificate -a -c "Apple Development" -p 2>/dev/null \
         | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p' | head -1 || true)
fi
if [ -z "$TEAM" ]; then
  bold "Your Apple Team ID is needed."
  echo "In Xcode: Settings ▸ Accounts ▸ + ▸ Apple ID (a free one is fine)."
  echo "Then select your team ▸ Manage Certificates ▸ + ▸ Apple Development, and run this script again,"
  read -r -p "or type your 10-character Team ID now: " TEAM
fi
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "That doesn't look like a Team ID."; exit 1; }
printf 'DEVELOPMENT_TEAM = %s\n' "$TEAM" > SideHub.local.xcconfig
bold "Team ID: $TEAM  →  SideHub bundle ID: com.sidehub.app.$TEAM"

# 2. Sources
if [ ! -d upstream/SideStore-LC ]; then
  bold "Fetching upstream sources (pinned)…"
  ./scripts/sync_upstream.sh --pinned
fi

# 3. SideStore
if [ ! -d build/SideStore.xcarchive ]; then
  bold "Building SideStore (first time takes a few minutes)…"
  ./scripts/build_sidestore.sh
fi

# 4. Mac helper
bold "Building SideHub Helper…"
./scripts/build_mac_helper.sh
open "$HOME/Applications/SideHub Helper.app"

# 5. Xcode
bold "Opening SideHub in Xcode."
cat <<EOF

  In Xcode:
    • Scheme: LiveContainer (that's SideHub)   • Destination: your iPhone
    • Press Run (⌘R). First time: on the iPhone, Settings ▸ General ▸ VPN & Device Management ▸ trust your Apple ID,
      and Settings ▸ Privacy & Security ▸ Developer Mode ▸ On.
    • SideHub opens its setup: Apple ID (SideStore) → VPN + pairing → Mac helper → auto-refresh.

  Or let the helper do it: menu bar ▸ "Install SideHub on iPhone".
EOF
open App/LiveContainer.xcodeproj
