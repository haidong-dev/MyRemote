#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SIGN_ID="${MYREMOTE_SIGN_ID:--}"

echo "==> Generating Xcode project via xcodegen..."
(cd "$ROOT" && xcodegen generate)

echo "==> Building Release MyRemote.app (macOS)..."
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" xcodebuild \
  -project "$ROOT/MyRemoteDesktop.xcodeproj" \
  -scheme MyRemoteDesktop \
  -configuration Release \
  -derivedDataPath "$ROOT/build" \
  build

APP_BUILT="$ROOT/build/Build/Products/Release/MyRemote.app"
echo "==> Signing MyRemote.app with identity: $SIGN_ID"
codesign --force --deep --sign "$SIGN_ID" "$APP_BUILT"
codesign --verify --deep --strict "$APP_BUILT"

echo "✅ Built: $APP_BUILT"
