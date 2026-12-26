#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$ROOT_DIR/DaisyApp"
APP_BUNDLE="$ROOT_DIR/Daisy.app"

echo "▶ Building Daisy (Release, arm64)..."
cd "$PKG_DIR"
swift build -c release

BIN_PATH="$PKG_DIR/.build/release/Daisy"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "✖ Build binary not found at $BIN_PATH"
    exit 1
fi

echo "▶ Packaging $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Daisy"
chmod +x "$APP_BUNDLE/Contents/MacOS/Daisy"

ICON_SRC="$PKG_DIR/Resources/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Daisy</string>
    <key>CFBundleIdentifier</key>
    <string>com.vormir.daisy</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Daisy</string>
    <key>CFBundleDisplayName</key>
    <string>Daisy</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.4.0</string>
    <key>CFBundleVersion</key>
    <string>4</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Daisy needs microphone access when summoned or when offline 'Hey Daisy' wake word is enabled.</string>
    <key>NSCameraUsageDescription</key>
    <string>Daisy uses the webcam strictly in memory for 1 second max only when voice confidence needs face verification.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Daisy uses Apple on-device speech recognition strictly offline to detect the 'Hey Daisy' wake word.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Daisy captures temporary in-memory screenshots only when you ask about what is on your screen.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Daisy uses Apple Events to automate macOS apps and system controls on your command.</string>
    <key>DaisyProjectRoot</key>
    <string>__ROOT_DIR__</string>
</dict>
</plist>
PLIST

sed -i '' "s|__ROOT_DIR__|$ROOT_DIR|g" "$APP_BUNDLE/Contents/Info.plist"

# Sign consistently with our persistent local certificate so TCC permissions survive future rebuilds
SIGN_ID="Daisy Local Signer"
if security find-identity -v -p codesigning | grep -q "$SIGN_ID"; then
    echo "▶ Signing with persistent identity: $SIGN_ID"
    codesign --force --deep --sign "$SIGN_ID" "$APP_BUNDLE"
else
    echo "▶ Warning: '$SIGN_ID' not found; falling back to ad-hoc sign"
    codesign --force --deep --sign - "$APP_BUNDLE"
fi

codesign -dv --verbose=2 "$APP_BUNDLE" 2>&1 | grep -E "Identifier=|Authority=|CDHash=" || true
touch "$APP_BUNDLE"
echo "✔ Packaged: $APP_BUNDLE"
du -sh "$APP_BUNDLE"
