#!/usr/bin/env bash
set -euo pipefail

# Packages a local Jync.app bundle directly from SwiftPM without needing XcodeGen.
# Note: Bundling & activating the CoreMediaIO system extension (CMIOExtension)
# still requires signing with an Apple Developer Team ID in Xcode via project.yml.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG="${1:-release}"
APP_DIR="$SCRIPT_DIR/dist/Jync.app"

cd "$SCRIPT_DIR"
echo "Building JyncApp ($CONFIG)..."
swift build -c "$CONFIG" --product JyncApp

BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/JyncApp"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/JyncApp"

if [ -f "$SCRIPT_DIR/../assets/AppIcon.icns" ]; then
    cp "$SCRIPT_DIR/../assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

if command -v go >/dev/null 2>&1 && [ -d "$SCRIPT_DIR/../server" ]; then
    echo "Building Go jyncd daemon..."
    (cd "$SCRIPT_DIR/../server" && go build -buildvcs=false -ldflags "-X main.Version=v${JYNC_VERSION:-0.1.0}" -o "$APP_DIR/Contents/Resources/jyncd" ./cmd/jyncd)
fi

cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Jync</string>
    <key>CFBundleExecutable</key>
    <string>JyncApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>dev.jync.macos.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Jync</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${JYNC_VERSION:-0.1.0}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Jync discovers Android devices running Wireless Debugging on your local network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_adb-tls-pairing._tcp</string>
        <string>_adb-tls-connect._tcp</string>
    </array>
</dict>
</plist>
EOF

SIGN_ID="${JYNC_SIGN_IDENTITY:-Jync Local Dev}"
if [ "$SIGN_ID" != "-" ] && security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$SIGN_ID\""; then
    echo "Signing $APP_DIR with persistent certificate \"$SIGN_ID\" (preserves Accessibility & Screen Recording permissions)..."
    codesign --force --deep --sign "$SIGN_ID" \
        --requirements "=designated => identifier \"dev.jync.macos.app\" and certificate leaf[subject.CN] = \"$SIGN_ID\"" \
        "$APP_DIR"
else
    echo "Ad-hoc signing $APP_DIR (run ./app/setup-codesign.sh once to persist macOS permissions across rebuilds)..."
    codesign --force --deep --sign - "$APP_DIR"
fi

echo "Done! Launch with: open \"$APP_DIR\""
