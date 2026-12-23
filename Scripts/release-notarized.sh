#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-v1.0.1}"
PROFILE="${NOTARY_PROFILE:-recall-notary}"
ASC_KEY_PATH="${ASC_KEY_PATH:-}"
ASC_KEY_ID="${ASC_KEY_ID:-}"
ASC_ISSUER_ID="${ASC_ISSUER_ID:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/Recall.app"
STAGE_DIR="/tmp/recall-dmg-stage"
DMG_PATH="/tmp/Recall-arm64.dmg"

DEV_ID="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application:/{print $2; exit}')"
if [ -z "$DEV_ID" ]; then
    echo "ERROR: No 'Developer ID Application' certificate found in Keychain."
    echo "Open Xcode -> Settings -> Accounts -> Manage Certificates -> '+' -> Developer ID Application."
    exit 1
fi

echo "1) Building Recall.app..."
cd "$ROOT"
CODESIGN_IDENTITY="$DEV_ID" ./Scripts/build-app.sh

echo "2) Signing Recall.app with Hardened Runtime ($DEV_ID)..."
codesign --force --deep --options runtime --timestamp --sign "$DEV_ID" "$APP_DIR"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "3) Packaging Recall-arm64.dmg..."
rm -rf "$STAGE_DIR" "$DMG_PATH"
mkdir -p "$STAGE_DIR"
cp -R "$APP_DIR" "$STAGE_DIR/Recall.app"
ln -s /Applications "$STAGE_DIR/Applications"
hdiutil create -volname "Recall" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG_PATH"
codesign --force --timestamp --sign "$DEV_ID" "$DMG_PATH"

echo "4) Submitting to Apple Notary Service..."
if [ -n "$ASC_KEY_PATH" ] && [ -n "$ASC_KEY_ID" ] && [ -n "$ASC_ISSUER_ID" ]; then
    xcrun notarytool submit "$DMG_PATH" \
      --key "$ASC_KEY_PATH" \
      --key-id "$ASC_KEY_ID" \
      --issuer "$ASC_ISSUER_ID" \
      --wait
else
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$PROFILE" --wait
fi

echo "5) Stapling notarization ticket..."
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

echo "6) Publishing GitHub Release $VERSION..."
gh release create "$VERSION" "$DMG_PATH" \
  --repo MohammedSafwan10/Recall \
  --title "Recall $VERSION" \
  --notes "Apple-signed and notarized release of Recall for macOS 14+ (Apple Silicon). Zero Gatekeeper warnings.

### Install
1. Download \`Recall-arm64.dmg\`, open it, and drag **Recall** to **Applications**.
2. Open Recall and press **Option + V** anywhere.
3. For instant auto-paste, allow Recall in **System Settings > Privacy & Security > Accessibility**."

echo "Done! Certified release $VERSION is live and served automatically on https://recall.nexdark.com"
