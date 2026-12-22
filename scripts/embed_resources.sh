#!/bin/bash
# Xcode "Embed SideHub Resources" build phase for the SideHub (LiveContainer) app target.
# Copies StikDebug's JIT scripts (SwiftPM resource bundle of the SideHubJIT package) into the app.
set -euo pipefail

APP="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"

if [ -d "${BUILT_PRODUCTS_DIR}/SideHubJIT_SideHubJIT.bundle" ]; then
  rm -rf "${APP}/SideHubJIT_SideHubJIT.bundle"
  ditto "${BUILT_PRODUCTS_DIR}/SideHubJIT_SideHubJIT.bundle" "${APP}/SideHubJIT_SideHubJIT.bundle"
else
  echo "warning: SideHubJIT resource bundle not found; built-in JIT scripts will be unavailable"
fi

# SideHub has its own Apple ID sign-in now; make sure no SideStore copy from older builds is left behind.
rm -rf "${APP}/Frameworks/SideStoreApp.framework"

# Leftover Siri/App Shortcuts metadata from the old embedded SideStore points at intents that no
# longer exist. SideHub's own shortcuts ("Refresh my apps") live in LaunchAppExtension.
rm -rf "${APP}/Metadata.appintents"
