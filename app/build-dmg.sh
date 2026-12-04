#!/usr/bin/env bash
set -euo pipefail

# Packages dist/Jync.app into a clean drag-to-Applications macOS .dmg installer.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$SCRIPT_DIR/dist/Jync.app"
VERSION="${1:-${JYNC_VERSION:-0.1.0}}"
ARCH="$(uname -m)"
OUT_DMG="${2:-$SCRIPT_DIR/dist/Jync-${VERSION}-macos-${ARCH}.dmg}"

if [ ! -d "$APP_DIR" ]; then
    echo "Jync.app not found at $APP_DIR — run ./app/build-app.sh first." >&2
    exit 1
fi

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -R "$APP_DIR" "$STAGE_DIR/Jync.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$OUT_DMG"
echo "Creating macOS DMG at $OUT_DMG..."
hdiutil create \
    -volname "Jync ${VERSION}" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$OUT_DMG"

echo "Done: $OUT_DMG"
