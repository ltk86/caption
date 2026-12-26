#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
APP_NAME="CaptionOverlay"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

SDK_PATH="$(xcrun --show-sdk-path)"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$SCRIPT_DIR/Info.plist" "$CONTENTS_DIR/Info.plist"
if [ -f "$SCRIPT_DIR/AppIcon.icns" ]; then
  cp "$SCRIPT_DIR/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

SOURCES=(
  "$SCRIPT_DIR/Sources/Settings.swift"
  "$SCRIPT_DIR/Sources/CaptionStore.swift"
  "$SCRIPT_DIR/Sources/WebSocketClient.swift"
  "$SCRIPT_DIR/Sources/SystemAudioCapture.swift"
  "$SCRIPT_DIR/Sources/OverlayWindow.swift"
  "$SCRIPT_DIR/Sources/SettingsWindowController.swift"
  "$SCRIPT_DIR/Sources/AppDelegate.swift"
  "$SCRIPT_DIR/Sources/main.swift"
)

swiftc \
  -swift-version 5 \
  -O \
  -target arm64-apple-macos14.0 \
  -sdk "$SDK_PATH" \
  -framework AppKit \
  -framework Foundation \
  -framework ScreenCaptureKit \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework CoreGraphics \
  -o "$MACOS_DIR/$APP_NAME" \
  "${SOURCES[@]}"

if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$CODESIGN_IDENTITY"
  SIGN_DESC="CODESIGN_IDENTITY"
else
  FOUND_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk '/"Apple Development/ { print $2; exit }' || true)"
  if [ -n "$FOUND_IDENTITY" ]; then
    SIGN_IDENTITY="$FOUND_IDENTITY"
    SIGN_DESC="Apple Development"
  else
    SIGN_IDENTITY="-"
    SIGN_DESC="ad-hoc (-)"
  fi
fi

codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE"

echo "Built $APP_BUNDLE (signed: $SIGN_DESC)"
