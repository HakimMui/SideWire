#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG="${1:-release}"

cd "$PROJECT_DIR"

echo "==> Building SideWireMac ($CONFIG)..."
swift build -c "$CONFIG"

BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/SideWireMac"
APP_DIR="$PROJECT_DIR/build/SideWire.app"
CONTENTS_DIR="$APP_DIR/Contents"

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"

cp "$BIN_PATH" "$CONTENTS_DIR/MacOS/SideWireMac"
cp "$PROJECT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

# Bundle local adb binary if available so the app is self-contained
if command -v adb >/dev/null 2>&1; then
    cp "$(command -v adb)" "$CONTENTS_DIR/Resources/adb"
    chmod +x "$CONTENTS_DIR/Resources/adb"
    echo "==> Bundled adb from $(command -v adb)"
fi

SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')"
if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "==> Signing SideWire.app with '$SIGN_IDENTITY'..."
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
else
    echo "==> Ad-hoc signing SideWire.app..."
    codesign --force --deep --sign - "$APP_DIR"
fi

echo "==> Done! App bundle created at:"
echo "    $APP_DIR"
