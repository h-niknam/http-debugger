#!/bin/bash
# Builds "HTTP Debugger.app" into ./build.
#
#   ./scripts/build-app.sh                     # release build, ad-hoc signed (for your own Macs)
#   UNIVERSAL=1 ZIP=1 ./scripts/build-app.sh   # Apple Silicon + Intel, zipped for a GitHub release
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/build-app.sh
#
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
BUNDLE_ID="${BUNDLE_ID:-com.nikmark.httpdebugger}"
APP="build/HTTP Debugger.app"

echo "→ Building (release)…"
ARCH_FLAGS=()
if [ "${UNIVERSAL:-0}" = 1 ]; then ARCH_FLAGS=(--arch arm64 --arch x86_64); fi
swift build -c release --product HTTPDebugger ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

echo "→ Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/HTTPDebugger" "$APP/Contents/MacOS/HTTPDebugger"

# Copy any resource bundles produced by dependencies.
shopt -s nullglob
for bundle in "$BIN_DIR"/*.bundle; do
  cp -R "$bundle" "$APP/Contents/Resources/"
done
shopt -u nullglob

if [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>HTTP Debugger</string>
  <key>CFBundleDisplayName</key><string>HTTP Debugger</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>HTTPDebugger</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>HTTP Debugger lets phones on your Wi-Fi send their traffic through this Mac so you can inspect and mock it.</string>
</dict>
</plist>
PLIST

if [ -n "${SIGN_IDENTITY:-}" ]; then
  echo "→ Signing with: $SIGN_IDENTITY (hardened runtime)"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
  echo "→ Ad-hoc signing (fine for your own Macs; use SIGN_IDENTITY for sharing)"
  codesign --force --sign - "$APP"
fi

codesign --verify --strict "$APP"
echo "✓ Built $APP"

if [ "${ZIP:-0}" = 1 ]; then
  ZIP_PATH="build/HTTP-Debugger-${VERSION}.zip"
  rm -f "$ZIP_PATH"
  # ditto keeps the app's signature and permissions intact.
  ditto -c -k --keepParent "$APP" "$ZIP_PATH"
  echo "✓ Zipped $ZIP_PATH"
fi
