#!/bin/bash
# Xcode "Embed SideStore" build phase for the SideHub (LiveContainer) app target.
# Port of LiveContainer's .github/build_github.sh "+SideStore" packaging, done at build time
# so a plain Xcode Run installs the complete hub. Build SideStore first with scripts/build_sidestore.sh.
set -euo pipefail

ROOT="${PROJECT_DIR}/.."
APP="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
PB=/usr/libexec/PlistBuddy
SRC_APP="${ROOT}/build/SideStore.xcarchive/Products/Applications/SideStore.app"
DYLIBIFY="${ROOT}/build/tools/dylibify"

# StikDebug's JIT scripts (SwiftPM resource bundle of the SideHubJIT package) -> app resources
if [ -d "${BUILT_PRODUCTS_DIR}/SideHubJIT_SideHubJIT.bundle" ]; then
  rm -rf "${APP}/SideHubJIT_SideHubJIT.bundle"
  ditto "${BUILT_PRODUCTS_DIR}/SideHubJIT_SideHubJIT.bundle" "${APP}/SideHubJIT_SideHubJIT.bundle"
else
  echo "warning: SideHubJIT resource bundle not found; built-in JIT scripts will be unavailable"
fi

if [ "${PLATFORM_NAME}" != "iphoneos" ]; then
  echo "note: Skipping SideStore embed for ${PLATFORM_NAME}"; exit 0
fi
if [ ! -d "${SRC_APP}" ]; then
  echo "warning: SideStore not built yet - run scripts/build_sidestore.sh. SideHub will build without on-device Apple ID signing/refresh."
  exit 0
fi
if [ ! -x "${DYLIBIFY}" ]; then
  mkdir -p "$(dirname "${DYLIBIFY}")"
  # build a macOS tool even though this phase runs inside an iOS build environment
  env -u SDKROOT -u IPHONEOS_DEPLOYMENT_TARGET xcrun --sdk macosx clang -target "$(uname -m)-apple-macos13" \
    "${ROOT}/tools/dylibify/main.m" -framework Foundation -fobjc-arc -o "${DYLIBIFY}"
fi

FW="${APP}/Frameworks/SideStoreApp.framework"
rm -rf "${FW}"
ditto "${SRC_APP}" "${FW}"
rm -rf "${FW}/PlugIns" "${FW}/_CodeSignature" "${FW}/embedded.mobileprovision"   # widget appex can't be provisioned from Xcode

# SideStore's executable -> dylib so LiveContainer can load it as a built-in guest
"${DYLIBIFY}" "${FW}/SideStore" "${FW}/SideStore.dylib"
mv -f "${FW}/SideStore.dylib" "${FW}/SideStore"
cp "${PROJECT_DIR}/.github/sidelc/LCAppInfo.plist" "${FW}/"

# Siri / Shortcuts "Refresh All Apps" intents, re-pointed at SideStoreSupport
for f in Intents.intentdefinition ViewApp.intentdefinition; do
  [ -f "${FW}/${f}" ] && cp "${FW}/${f}" "${APP}/"
done
if [ -d "${FW}/Metadata.appintents" ]; then
  rm -rf "${APP}/Metadata.appintents"
  cp -R "${FW}/Metadata.appintents" "${APP}/Metadata.appintents"
  sed -i '' 's/9SideStore20RefreshAllAppsIntentV/16SideStoreSupport20RefreshAllAppsIntentV/g; s/9SideStore26RefreshAllAppsWidgetIntentV/16SideStoreSupport26RefreshAllAppsWidgetIntentV/g' \
    "${APP}/Metadata.appintents/extract.actionsdata"
fi

# Info.plist keys SideStore expects on its host
PL="${APP}/Info.plist"
$PB -c 'Delete :ALTAppGroups' "$PL" 2>/dev/null || true
$PB -c 'Add :ALTAppGroups array' "$PL"
$PB -c "Add :ALTAppGroups: string ${APP_GROUP_SIDESTORE}" "$PL"
n=$($PB -c 'Print :CFBundleURLTypes' "$PL" 2>/dev/null | grep -c 'CFBundleURLName' || true)
if ! $PB -c 'Print :CFBundleURLTypes' "$PL" 2>/dev/null | grep -q 'sidestoreurlscheme'; then
  $PB -c "Add :CFBundleURLTypes:${n} dict" "$PL"
  $PB -c "Add :CFBundleURLTypes:${n}:CFBundleURLName string ${PRODUCT_BUNDLE_IDENTIFIER}.sidestoreurlscheme" "$PL"
  $PB -c "Add :CFBundleURLTypes:${n}:CFBundleURLSchemes array" "$PL"
  $PB -c "Add :CFBundleURLTypes:${n}:CFBundleURLSchemes:0 string sidestore" "$PL"
  $PB -c "Add :CFBundleURLTypes:${n}:CFBundleURLSchemes:1 string sidestore-${PRODUCT_BUNDLE_IDENTIFIER}" "$PL"
fi
for k in INIntentsSupported NSUserActivityTypes; do
  $PB -c "Delete :${k}" "$PL" 2>/dev/null || true
  $PB -c "Add :${k} array" "$PL"
  $PB -c "Add :${k}:0 string RefreshAllIntent" "$PL"
  $PB -c "Add :${k}:1 string ViewAppIntent" "$PL"
done

# Settings.app toggle to open the built-in SideStore directly
SB="${APP}/Settings.bundle/Root.plist"
if [ -f "$SB" ] && ! grep -q LCOpenSideStore "$SB"; then
  i=$($PB -c 'Print :PreferenceSpecifiers' "$SB" | grep -c 'Type =' || true)
  $PB -c "Add :PreferenceSpecifiers:${i} dict" "$SB"
  $PB -c "Add :PreferenceSpecifiers:${i}:Type string PSToggleSwitchSpecifier" "$SB"
  $PB -c "Add :PreferenceSpecifiers:${i}:Title string Open SideStore" "$SB"
  $PB -c "Add :PreferenceSpecifiers:${i}:Key string LCOpenSideStore" "$SB"
  $PB -c "Add :PreferenceSpecifiers:${i}:DefaultValue bool false" "$SB"
fi

# Sign nested code with the same identity Xcode uses for the app (Xcode seals the app afterwards)
if [ "${CODE_SIGNING_ALLOWED:-NO}" = "YES" ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  find "${FW}" -depth \( -name "*.framework" -o -name "*.dylib" \) -not -path "${FW}" | while read -r item; do
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY}" --preserve-metadata=identifier --timestamp=none "$item"
  done
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY}" --timestamp=none "${FW}/SideStore"
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY}" --timestamp=none "${FW}"
fi
echo "note: Embedded SideStore into ${WRAPPER_NAME}"
