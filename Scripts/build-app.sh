#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/Recall.app"
SHORT_VERSION="${RECALL_VERSION:-1.2.0}"
BUILD_NUMBER="${RECALL_BUILD:-3}"

cd "$ROOT"
swift build -c release --arch arm64

BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/Recall"
SPARKLE_FW="$ROOT/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"

if [ ! -d "$SPARKLE_FW" ]; then
    echo "ERROR: Sparkle.framework not found at $SPARKLE_FW"
    exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$APP_DIR/Contents/Frameworks"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/Recall"
ditto --norsrc "$SPARKLE_FW" "$APP_DIR/Contents/Frameworks/Sparkle.framework"

if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
    cp "$ROOT/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Recall</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.recall.clipboard</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Recall</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${SHORT_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSDesktopFolderUsageDescription</key>
    <string>Recall watches your Screenshots folder so new macOS screenshots are automatically copied to your clipboard.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>Recall watches your Screenshots folder if you save screenshots in Documents.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>Recall watches your Screenshots folder if you save screenshots in Downloads.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>SUFeedURL</key>
    <string>https://recall.nexdark.com/appcast.xml</string>
    <key>SUPublicEDKey</key>
    <string>2oAzhwy9Be8C0t8JSs4ZKKTYn6kpJws1xphs20xYgJo=</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
</dict>
</plist>
EOF

SIGN_ID="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$({ security find-identity -v -p codesigning 2>/dev/null || true; } | awk -F'"' '/Apple Development:/{print $2; exit}')"
fi
SIGN_ID="${SIGN_ID:--}"

SIGN_FLAGS=(--force --sign "$SIGN_ID")
if [ "$SIGN_ID" != "-" ]; then
    SIGN_FLAGS+=(--options runtime --timestamp)
fi

echo "Signing with: $SIGN_ID"
xattr -cr "$APP_DIR"

# Sign Sparkle nested components inside-out for Hardened Runtime & Apple Notarization
FW="$APP_DIR/Contents/Frameworks/Sparkle.framework"
if [ -d "$FW" ]; then
    for xpc in "$FW/Versions/B/XPCServices/"*.xpc; do
        [ -d "$xpc" ] && codesign "${SIGN_FLAGS[@]}" "$xpc"
    done
    [ -f "$FW/Versions/B/Autoupdate" ] && codesign "${SIGN_FLAGS[@]}" "$FW/Versions/B/Autoupdate"
    [ -d "$FW/Versions/B/Updater.app" ] && codesign "${SIGN_FLAGS[@]}" "$FW/Versions/B/Updater.app"
    codesign "${SIGN_FLAGS[@]}" "$FW"
fi

codesign "${SIGN_FLAGS[@]}" "$APP_DIR"
du -sh "$APP_DIR"
echo "Built: $APP_DIR (v${SHORT_VERSION} build ${BUILD_NUMBER})"
