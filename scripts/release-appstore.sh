#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# MyRemote — Dual-Platform (iOS/iPadOS + macOS) App Store & TestFlight Release
#
# Usage:
#   ./scripts/release-appstore.sh --team <TEAM_ID> --platform all --mode archive-only
#   ./scripts/release-appstore.sh --team <TEAM_ID> --platform all --mode testflight --bump
#   ./scripts/release-appstore.sh --team <TEAM_ID> --platform ios --mode testflight
#   ./scripts/release-appstore.sh --team <TEAM_ID> --platform macos --mode testflight
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$ROOT/appstore/build"

TEAM_ID="${MYREMOTE_TEAM_ID:-}"
PLATFORM="all"     # ios | macos | all
MODE="archive-only" # archive-only | export-only | testflight
BUMP_BUILD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --team) TEAM_ID="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --bump) BUMP_BUILD=1; shift ;;
    -h|--help)
      echo "Usage: $0 --team <TEAM_ID> [--platform ios|macos|all] [--mode archive-only|export-only|testflight] [--bump]"
      exit 0
      ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

if [[ -z "$TEAM_ID" ]]; then
  echo "❌ Please specify --team <APPLE_TEAM_ID> or set MYREMOTE_TEAM_ID"
  exit 1
fi

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p "$BUILD_DIR"

AUTH_ARGS=()
if [[ -f "$HOME/.appstoreconnect/api-key.env" ]]; then
  # shellcheck disable=SC1091
  source "$HOME/.appstoreconnect/api-key.env"
  if [[ -n "${ASC_API_KEY_PATH:-}" && -f "${ASC_API_KEY_PATH}" && -n "${ASC_API_KEY_ID:-}" && -n "${ASC_API_ISSUER_ID:-}" ]]; then
    AUTH_ARGS=(
      -authenticationKeyPath "$ASC_API_KEY_PATH"
      -authenticationKeyID "$ASC_API_KEY_ID"
      -authenticationKeyIssuerID "$ASC_API_ISSUER_ID"
    )
    echo "🔑 Using App Store Connect API Key: $ASC_API_KEY_ID"
  fi
fi

if [[ "$BUMP_BUILD" -eq 1 ]]; then
  CURR=$(grep -E 'CURRENT_PROJECT_VERSION:' "$ROOT/ios-app/project.yml" | head -n1 | sed -E 's/.*"([0-9]+)".*/\1/')
  NEXT=$((CURR + 1))
  echo "🔢 Bumping CURRENT_PROJECT_VERSION: $CURR -> $NEXT"
  sed -i '' -E "s/CURRENT_PROJECT_VERSION: \"[0-9]+\"/CURRENT_PROJECT_VERSION: \"$NEXT\"/g" "$ROOT/ios-app/project.yml"
  sed -i '' -E "s/CURRENT_PROJECT_VERSION: \"[0-9]+\"/CURRENT_PROJECT_VERSION: \"$NEXT\"/g" "$ROOT/mac-client/project.yml"
fi

DEST_KEY="upload"
[[ "$MODE" == "export-only" ]] && DEST_KEY="export"

EXPORT_PLIST="$BUILD_DIR/ExportOptions.plist"
cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>${DEST_KEY}</string>
  <key>teamID</key>
  <string>${TEAM_ID}</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>uploadSymbols</key>
  <true/>
  <key>manageAppVersionAndBuildNumber</key>
  <false/>
</dict>
</plist>
EOF

release_target() {
  local proj_dir="$1"
  local proj_name="$2"
  local scheme="$3"
  local dest="$4"
  local tag="$5"
  local archive="$BUILD_DIR/MyRemote-${tag}.xcarchive"
  local export_out="$BUILD_DIR/export-${tag}"

  echo "⚙️  Generating ${proj_name} via xcodegen..."
  (cd "$proj_dir" && xcodegen generate)

  echo "📦 Archiving ${scheme} (${tag} · Team: ${TEAM_ID})..."
  rm -rf "$archive" "$export_out"
  xcodebuild \
    -project "$proj_dir/${proj_name}" \
    -scheme "$scheme" \
    -configuration Release \
    -destination "$dest" \
    -archivePath "$archive" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    CODE_SIGN_STYLE=Automatic \
    -skipPackagePluginValidation \
    -allowProvisioningUpdates \
    "${AUTH_ARGS[@]}" \
    archive

  echo "✅ Archive ready: $archive"

  if [[ "$MODE" == "archive-only" ]]; then
    return 0
  fi

  echo "🚀 Exporting / Uploading ${scheme} (${MODE})..."
  xcodebuild \
    -exportArchive \
    -archivePath "$archive" \
    -exportOptionsPlist "$EXPORT_PLIST" \
    -exportPath "$export_out" \
    -allowProvisioningUpdates \
    "${AUTH_ARGS[@]}"

  echo "✅ Finished ${scheme} (${tag})!"
}

if [[ "$PLATFORM" == "ios" || "$PLATFORM" == "all" ]]; then
  release_target "$ROOT/ios-app" "MyRemote.xcodeproj" "MyRemote" "generic/platform=iOS" "iOS"
fi

if [[ "$PLATFORM" == "macos" || "$PLATFORM" == "all" ]]; then
  release_target "$ROOT/mac-client" "MyRemoteDesktop.xcodeproj" "MyRemoteDesktop" "generic/platform=macOS" "macOS"
fi

echo "🎉 All requested MyRemote builds completed!"
