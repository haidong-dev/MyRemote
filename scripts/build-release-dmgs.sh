#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# MyRemote macOS Release Packager — Universal (arm64 + x86_64)
# Builds:
#   1. MyRemote-Desktop-<version>-Universal.dmg (Native macOS Client / Viewer)
#   2. MyRemote-Host-<version>-Universal.dmg    (Native macOS Host / Be-Controlled)
#
# Usage:
#   ./scripts/build-release-dmgs.sh [--version 1.0.0] [--sign-identity "Developer ID Application: ..."] [--notarize]
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$ROOT/dist-release"
VERSION="1.0.0"
SIGN_ID="${MYREMOTE_DEV_ID_SIGN:-}"
DO_NOTARIZE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --sign-identity) SIGN_ID="$2"; shift 2 ;;
    --notarize) DO_NOTARIZE=1; shift ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p "$DIST_DIR"

if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID=$(security find-identity -v -p codesigning | grep "Developer ID Application:" | head -n1 | sed -E 's/.*"([^"]+)".*/\1/' || true)
  if [[ -z "$SIGN_ID" ]]; then
    SIGN_ID="-"
  fi
fi

echo "🔏 Using macOS signing identity: $SIGN_ID"

sign_app() {
  local target="$1"
  local entitlements="${2:-}"
  local args=(--force --deep --sign "$SIGN_ID")
  if [[ "$SIGN_ID" == Developer\ ID\ Application:* ]]; then
    args+=(--options runtime --timestamp)
  fi
  if [[ -n "$entitlements" && -f "$entitlements" ]]; then
    args+=(--entitlements "$entitlements")
  fi
  codesign "${args[@]}" "$target"
  codesign --verify --deep --strict "$target"
}

notarize_dmg() {
  local dmg="$1"
  if [[ "$DO_NOTARIZE" -ne 1 ]]; then
    return 0
  fi
  if [[ ! -f "$HOME/.appstoreconnect/api-key.env" ]]; then
    echo "⚠️  ~/.appstoreconnect/api-key.env not found; skipping notarization for $dmg"
    return 0
  fi
  # shellcheck disable=SC1091
  source "$HOME/.appstoreconnect/api-key.env"
  echo "☁️  Submitting $(basename "$dmg") to Apple Notarization service..."
  xcrun notarytool submit "$dmg" \
    --key "$ASC_API_KEY_PATH" \
    --key-id "$ASC_API_KEY_ID" \
    --issuer "$ASC_API_ISSUER_ID" \
    --wait
  xcrun stapler staple "$dmg"
  echo "✅ Notarized & Stapled: $dmg"
}

make_dmg() {
  local app_path="$1"
  local vol_name="$2"
  local dmg_path="$3"
  local stage="$DIST_DIR/stage-$(basename "$dmg_path" .dmg)"
  rm -rf "$stage" "$dmg_path"
  mkdir -p "$stage"
  cp -R "$app_path" "$stage/"
  ln -s /Applications "$stage/Applications"
  hdiutil create -volname "$vol_name" -srcfolder "$stage" -ov -format UDZO "$dmg_path"
  rm -rf "$stage"
  if [[ "$SIGN_ID" == Developer\ ID\ Application:* ]]; then
    codesign --force --timestamp --sign "$SIGN_ID" "$dmg_path"
  fi
}

# ==============================================================================
# 1. Build Universal MyRemote Desktop Client (MyRemote.app)
# ==============================================================================
echo "🔨 [1/2] Building Universal MyRemote Desktop Client (arm64 + x86_64)..."
(cd "$ROOT/mac-client" && xcodegen generate)

DD_CLIENT="/tmp/myremote-oss-client-release-dd"
rm -rf "$DD_CLIENT"
xcodebuild \
  -project "$ROOT/mac-client/MyRemoteDesktop.xcodeproj" \
  -scheme MyRemoteDesktop \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$DD_CLIENT" \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="$VERSION" \
  CODE_SIGNING_ALLOWED=NO \
  build | tail -n 15

DESKTOP_APP="$DIST_DIR/MyRemote.app"
rm -rf "$DESKTOP_APP"
cp -R "$DD_CLIENT/Build/Products/Release/MyRemote.app" "$DESKTOP_APP"
# Sign embedded WebRTC.framework first if present
if [[ -d "$DESKTOP_APP/Contents/Frameworks/WebRTC.framework" ]]; then
  sign_app "$DESKTOP_APP/Contents/Frameworks/WebRTC.framework"
fi
sign_app "$DESKTOP_APP" "$ROOT/mac-client/Sources/MyRemoteDesktop.entitlements"

DESKTOP_DMG="$DIST_DIR/MyRemote-Desktop-${VERSION}-Universal.dmg"
make_dmg "$DESKTOP_APP" "MyRemote Desktop" "$DESKTOP_DMG"
notarize_dmg "$DESKTOP_DMG"

# ==============================================================================
# 2. Build Universal MyRemote Host (MyRemoteAgent.app)
# ==============================================================================
echo "🔨 [2/2] Building Universal MyRemote Host (arm64 + x86_64)..."
HOST_APP="$DIST_DIR/MyRemoteAgent.app"
rm -rf "$HOST_APP"
mkdir -p "$HOST_APP/Contents/MacOS" "$HOST_APP/Contents/Resources"

# 2a. Go WebRTC Host Agent (Universal)
(
  cd "$ROOT/mac-agent/go-agent"
  CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "$DIST_DIR/myremote-agent-arm64" .
  CGO_ENABLED=0 GOOS=darwin GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o "$DIST_DIR/myremote-agent-amd64" .
  lipo -create -output "$HOST_APP/Contents/MacOS/myremote-agent" "$DIST_DIR/myremote-agent-arm64" "$DIST_DIR/myremote-agent-amd64"
  rm -f "$DIST_DIR/myremote-agent-arm64" "$DIST_DIR/myremote-agent-amd64"
)

# 2b. Swift ScreenCaptureKit + VideoToolbox Capture Helper (Universal)
swiftc -O -parse-as-library \
  -target arm64-apple-macos14.0 \
  -import-objc-header "$ROOT/mac-agent/swift-helper/CGVirtualDisplayPrivate.h" \
  "$ROOT/mac-agent/swift-helper/main.swift" \
  -framework ScreenCaptureKit -framework VideoToolbox -framework AudioToolbox \
  -framework CoreAudio -framework CoreMedia -framework CoreVideo \
  -framework CoreGraphics -framework AppKit \
  -o "$DIST_DIR/capture-helper-arm64"

swiftc -O -parse-as-library \
  -target x86_64-apple-macos14.0 \
  -import-objc-header "$ROOT/mac-agent/swift-helper/CGVirtualDisplayPrivate.h" \
  "$ROOT/mac-agent/swift-helper/main.swift" \
  -framework ScreenCaptureKit -framework VideoToolbox -framework AudioToolbox \
  -framework CoreAudio -framework CoreMedia -framework CoreVideo \
  -framework CoreGraphics -framework AppKit \
  -o "$DIST_DIR/capture-helper-x86_64"

lipo -create -output "$HOST_APP/Contents/MacOS/capture-helper" "$DIST_DIR/capture-helper-arm64" "$DIST_DIR/capture-helper-x86_64"
rm -f "$DIST_DIR/capture-helper-arm64" "$DIST_DIR/capture-helper-x86_64"

# 2c. Swift MenuBar & Native Pairing Window App (Universal)
swiftc -O -parse-as-library \
  -target arm64-apple-macos14.0 \
  "$ROOT/mac-agent/menubar/main.swift" \
  -framework AppKit -framework SwiftUI -framework CoreImage -framework ApplicationServices \
  -o "$DIST_DIR/myremote-menubar-arm64"

swiftc -O -parse-as-library \
  -target x86_64-apple-macos14.0 \
  "$ROOT/mac-agent/menubar/main.swift" \
  -framework AppKit -framework SwiftUI -framework CoreImage -framework ApplicationServices \
  -o "$DIST_DIR/myremote-menubar-x86_64"

lipo -create -output "$HOST_APP/Contents/MacOS/myremote-menubar" "$DIST_DIR/myremote-menubar-arm64" "$DIST_DIR/myremote-menubar-x86_64"
rm -f "$DIST_DIR/myremote-menubar-arm64" "$DIST_DIR/myremote-menubar-x86_64"

cp -f "$ROOT/mac-client/Sources/AppIcon.icns" "$HOST_APP/Contents/Resources/AppIcon.icns"

cat > "$HOST_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key>
  <string>MyRemote Host</string>
  <key>CFBundleExecutable</key>
  <string>myremote-menubar</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.haidong.myremote.host</string>
  <key>CFBundleName</key>
  <string>MyRemote Host</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>MyRemote Host captures your Mac screen to stream to your authorized iPhone, iPad, or Mac.</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>MyRemote Host advertises itself on your local Wi-Fi so your iPhone can discover and connect directly with zero cloud server.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_myremote._tcp</string>
  </array>
</dict>
</plist>
EOF

# Sign inner executables first, then bundle
sign_app "$HOST_APP/Contents/MacOS/myremote-agent"
sign_app "$HOST_APP/Contents/MacOS/capture-helper"
sign_app "$HOST_APP"

HOST_DMG="$DIST_DIR/MyRemote-Host-${VERSION}-Universal.dmg"
make_dmg "$HOST_APP" "MyRemote Host" "$HOST_DMG"
notarize_dmg "$HOST_DMG"

echo ""
echo "🎉 macOS Universal Release artifacts ready in $DIST_DIR:"
ls -lh "$DESKTOP_DMG" "$HOST_DMG"
