#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SERVER_URL="${1:?Usage: ./install-autostart.sh <https://remote.example.com> <password> [device-id] [device-name]}"
PASS="${2:?Usage: ./install-autostart.sh <https://remote.example.com> <password> [device-id] [device-name]}"
DEVICE_ID="${3:-$(hostname -s)}"
DEVICE_NAME="${4:-$(hostname -s)}"
PLIST="$HOME/Library/LaunchAgents/com.myremote.agent.plist"

mkdir -p "$HOME/Library/LaunchAgents"

cat << EOF > "$PLIST"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.myremote.agent</string>
  <key>ProgramArguments</key>
  <array>
    <string>$ROOT/bin/myremote-agent</string>
    <string>-server</string>
    <string>$SERVER_URL</string>
    <string>-pass</string>
    <string>$PASS</string>
    <string>-id</string>
    <string>$DEVICE_ID</string>
    <string>-name</string>
    <string>$DEVICE_NAME</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>/tmp/myremote-agent.log</string>
  <key>StandardErrorPath</key>
  <string>/tmp/myremote-agent.log</string>
</dict>
</plist>
EOF

launchctl unload "$PLIST" 2>/dev/null || true
launchctl load -w "$PLIST"
echo "✅ 已配置开机自启: $PLIST ($DEVICE_NAME)"
echo "⚠️ 首次自启后若连上黑屏，请在 系统设置 -> 隐私与安全性 中给 myremote-agent / capture-helper 勾选「录屏」与「辅助功能」。"
