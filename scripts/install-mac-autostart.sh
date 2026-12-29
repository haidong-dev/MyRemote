#!/bin/bash
set -euo pipefail

# MyRemote Mac Agent Auto-Start Installer (Native .app Bundle + launchd)
# Packaging into /Applications/MyRemoteAgent.app gives macOS TCC a real signed bundle
# so Screen Recording & Accessibility (Triple-ESC) permissions persist across reboots.
#
# Usage:
#   ./scripts/install-mac-autostart.sh <SERVER_URL> <PASSWORD> [DEVICE_ID] [DEVICE_NAME]
# Example:
#   ./scripts/install-mac-autostart.sh https://remote.example.com your-pass mac-main "My Mac"

if [ $# -lt 2 ]; then
  echo "Usage: $0 <SERVER_URL> <PASSWORD> [DEVICE_ID] [DEVICE_NAME]"
  exit 1
fi

SERVER_URL="$1"
PASSWORD="$2"
DEVICE_ID="${3:-$(scutil --get LocalHostName 2>/dev/null || hostname -s)}"
DEVICE_NAME="${4:-$(scutil --get ComputerName 2>/dev/null || hostname -s)}"

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
AGENT_BIN="$REPO_DIR/bin/myremote-agent"
HELPER_BIN="$REPO_DIR/bin/capture-helper"
APP_DIR="/Applications/MyRemoteAgent.app"
PLIST_PATH="$HOME/Library/LaunchAgents/com.myremote.agent.plist"
LOG_OUT="/tmp/myremote-agent.log"

if [ ! -x "$AGENT_BIN" ] || [ ! -x "$HELPER_BIN" ]; then
  echo "Error: $AGENT_BIN or $HELPER_BIN not found. Build the Mac agent first."
  exit 1
fi

# 1. Stop any existing agent instances
launchctl bootout "gui/$(id -u)/com.myremote.agent" >/dev/null 2>&1 || true
pkill -f "myremote-agent" >/dev/null 2>&1 || true
pkill -f "capture-helper" >/dev/null 2>&1 || true
sleep 0.5

# 2. Assemble standard background .app bundle (/Applications/MyRemoteAgent.app)
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
cp "$AGENT_BIN" "$APP_DIR/Contents/MacOS/myremote-agent"
cp "$HELPER_BIN" "$APP_DIR/Contents/MacOS/capture-helper"
chmod +x "$APP_DIR/Contents/MacOS/myremote-agent" "$APP_DIR/Contents/MacOS/capture-helper"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>myremote-agent</string>
  <key>CFBundleIdentifier</key>
  <string>com.myremote.agent</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>MyRemoteAgent</string>
  <key>CFBundleDisplayName</key>
  <string>MyRemoteAgent</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.3.0</string>
  <key>CFBundleVersion</key>
  <string>3</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
PLIST

# 3. Code-sign the .app bundle (use local signing identity if available, else ad-hoc)
SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/1\)/ {print $2; exit}')
if [ -n "${SIGN_ID:-}" ]; then
  codesign --force --deep --sign "$SIGN_ID" "$APP_DIR"
  echo "Signed $APP_DIR with: $SIGN_ID"
else
  codesign --force --deep --sign - "$APP_DIR"
  echo "Signed $APP_DIR with ad-hoc signature"
fi

# 4. Install LaunchAgent pointing directly to the .app Mach-O executable
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.myremote.agent</string>
  <key>ProgramArguments</key>
  <array>
    <string>$APP_DIR/Contents/MacOS/myremote-agent</string>
    <string>-server</string>
    <string>$SERVER_URL</string>
    <string>-pass</string>
    <string>$PASSWORD</string>
    <string>-id</string>
    <string>$DEVICE_ID</string>
    <string>-name</string>
    <string>$DEVICE_NAME</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
    <key>Crashed</key>
    <true/>
  </dict>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>StandardOutPath</key>
  <string>$LOG_OUT</string>
  <key>StandardErrorPath</key>
  <string>$LOG_OUT</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
launchctl kickstart -k "gui/$(id -u)/com.myremote.agent"
sleep 1.2

echo "✅ MyRemoteAgent.app installed & running via launchd"
echo "   App:   $APP_DIR"
echo "   Plist: $PLIST_PATH"
echo "   Log:   $LOG_OUT"
tail -n 5 "$LOG_OUT" 2>/dev/null || true
