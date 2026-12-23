#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-v1.2.1}"
SHORT_VERSION="${VERSION#v}"
BUILD_NUMBER="${2:-4}"
PROFILE="${NOTARY_PROFILE:-recall-notary}"
ASC_KEY_PATH="${ASC_KEY_PATH:-}"
ASC_KEY_ID="${ASC_KEY_ID:-}"
ASC_ISSUER_ID="${ASC_ISSUER_ID:-}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-recall}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/Recall.app"
STAGE_DIR="/tmp/recall-dmg-stage"
APP_ZIP="/tmp/Recall-${VERSION}-arm64.zip"
DMG_PATH="/tmp/Recall-arm64.dmg"
SIGN_UPDATE="$ROOT/.build/artifacts/sparkle/Sparkle/bin/sign_update"
APPCAST_OUT="${APPCAST_OUT:-$ROOT/../recall-web/public/appcast.xml}"

DEV_ID="$({ security find-identity -v -p codesigning 2>/dev/null || true; } | awk -F'"' '/Developer ID Application:/{print $2; exit}')"
if [ -z "$DEV_ID" ]; then
    echo "ERROR: No 'Developer ID Application' certificate found in Keychain."
    exit 1
fi
if [ ! -x "$SIGN_UPDATE" ]; then
    echo "ERROR: Sparkle sign_update binary not found at $SIGN_UPDATE"
    exit 1
fi

notarize_file() {
    local file="$1"
    if [ -n "$ASC_KEY_PATH" ] && [ -n "$ASC_KEY_ID" ] && [ -n "$ASC_ISSUER_ID" ]; then
        xcrun notarytool submit "$file" \
          --key "$ASC_KEY_PATH" \
          --key-id "$ASC_KEY_ID" \
          --issuer "$ASC_ISSUER_ID" \
          --wait
    else
        xcrun notarytool submit "$file" --keychain-profile "$PROFILE" --wait
    fi
}

echo "1) Building & signing Recall.app v${SHORT_VERSION} (build ${BUILD_NUMBER}) with Hardened Runtime..."
cd "$ROOT"
RECALL_VERSION="$SHORT_VERSION" RECALL_BUILD="$BUILD_NUMBER" CODESIGN_IDENTITY="$DEV_ID" ./Scripts/build-app.sh
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "2) Notarizing & stapling Recall.app itself (so offline Gatekeeper & Sparkle ZIP updates pass)..."
rm -f "$APP_ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$APP_ZIP"
notarize_file "$APP_ZIP"
xcrun stapler staple "$APP_DIR"
xcrun stapler validate "$APP_DIR"

echo "3) Re-packing stapled Recall.app into Sparkle ZIP and DMG..."
rm -rf "$STAGE_DIR" "$DMG_PATH" "$APP_ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$APP_ZIP"
mkdir -p "$STAGE_DIR"
ditto "$APP_DIR" "$STAGE_DIR/Recall.app"
ln -s /Applications "$STAGE_DIR/Applications"
hdiutil create -volname "Recall" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG_PATH"
codesign --force --timestamp --sign "$DEV_ID" "$DMG_PATH"
notarize_file "$DMG_PATH"
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

echo "4) Signing Sparkle ZIP with EdDSA..."
SIGN_OUT="$("$SIGN_UPDATE" --account "$SPARKLE_ACCOUNT" "$APP_ZIP")"
echo "Sparkle sign_update: $SIGN_OUT"
ED_SIG="$(echo "$SIGN_OUT" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
LENGTH="$(echo "$SIGN_OUT" | sed -n 's/.*length="\([^"]*\)".*/\1/p')"
if [ -z "$ED_SIG" ] || [ -z "$LENGTH" ]; then
    echo "ERROR: Failed to parse EdDSA signature or length from sign_update."
    exit 1
fi

echo "5) Publishing GitHub Release $VERSION (.dmg for direct downloads + .zip for Sparkle updates)..."
gh release create "$VERSION" "$DMG_PATH" "$APP_ZIP" \
  --repo MohammedSafwan10/Recall \
  --title "Recall $VERSION" \
  --notes "Apple-signed, notarized release of Recall for macOS 14+ (Apple Silicon) with Sparkle automatic in-app updates and Auto-Copy Screenshots.

### Install
1. Download \`Recall-arm64.dmg\`, open it, and drag **Recall** to **Applications**.
2. Open Recall and press **Option + V** anywhere.
3. For instant auto-paste, allow Recall in **System Settings > Privacy & Security > Accessibility**."

echo "6) Writing appcast.xml to $APPCAST_OUT..."
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
cat > "$APPCAST_OUT" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Recall Updates</title>
    <link>https://recall.nexdark.com</link>
    <description>Updates for Recall for macOS</description>
    <language>en</language>
    <item>
      <title>Recall ${SHORT_VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD_NUMBER}</sparkle:version>
      <sparkle:shortVersionString>${SHORT_VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>https://github.com/MohammedSafwan10/Recall/releases/tag/${VERSION}</sparkle:releaseNotesLink>
      <enclosure
        url="https://github.com/MohammedSafwan10/Recall/releases/download/${VERSION}/Recall-${VERSION}-arm64.zip"
        sparkle:edSignature="${ED_SIG}"
        length="${LENGTH}"
        type="application/octet-stream"
      />
    </item>
  </channel>
</rss>
EOF

echo "Done! Remember to commit & push recall-web/public/appcast.xml to publish the Sparkle feed."
