#!/bin/bash
# Builds a signed, notarized DMG that installs on any Mac without warnings.
#
# One-time setup (needs an Apple Developer account):
#   1. Create a "Developer ID Application" certificate in Xcode → Settings → Accounts.
#   2. Save notarization credentials:
#        xcrun notarytool store-credentials httpdebugger-notary \
#          --apple-id you@example.com --team-id TEAMID --password <app-specific-password>
#
# Then for each release:
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" VERSION=0.1.0 ./scripts/release.sh
#
set -euo pipefail
cd "$(dirname "$0")/.."

: "${SIGN_IDENTITY:?Set SIGN_IDENTITY to your Developer ID Application identity}"
NOTARY_PROFILE="${NOTARY_PROFILE:-httpdebugger-notary}"
VERSION="${VERSION:-0.1.0}"
DMG="build/HTTPDebugger-${VERSION}.dmg"

SIGN_IDENTITY="$SIGN_IDENTITY" VERSION="$VERSION" UNIVERSAL=1 ./scripts/build-app.sh

echo "→ Creating $DMG"
rm -rf build/dmg "$DMG"
mkdir -p build/dmg
cp -R "build/HTTP Debugger.app" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -volname "HTTP Debugger" -srcfolder build/dmg -ov -format UDZO "$DMG"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"

echo "→ Notarizing (usually a few minutes)…"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"

spctl --assess --type open --context context:primary-signature -v "$DMG"
echo "✓ Ready to share: $DMG"
