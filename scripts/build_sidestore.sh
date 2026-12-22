#!/bin/bash
# Build LiveContainer's SideStore fork (unsigned) from upstream/SideStore-LC into build/SideStore.xcarchive.
# The Xcode "Embed SideStore" phase picks it up. Run once, and again after updating upstream.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
[ -d upstream/SideStore-LC ] || ./scripts/sync_upstream.sh
cd upstream/SideStore-LC
xcodebuild archive -archivePath "$ROOT/build/SideStore" \
  -project AltStore.xcodeproj -scheme SideStore -sdk iphoneos -configuration Release \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  DEVELOPMENT_TEAM=XYZ0123456 ORG_IDENTIFIER=com.SideStore | tail -5
echo "Built: $ROOT/build/SideStore.xcarchive"
