#!/usr/bin/env bash
set -euo pipefail

# Build self-contained Windows x64 release package for MyRemote Host:
#   dist-release/MyRemote-Windows-<version>-x64.zip
# Includes:
#   - MyRemoteHost.exe (pure Go Win32 + WebRTC H.264 + built-in LAN signaling & QR pairing dashboard)
#   - web/             (built-in browser client so a second Windows PC controls via Chrome/Edge with zero install)
#   - ffmpeg.exe       (optional bundled Windows static build when --bundle-ffmpeg is passed)
#   - 启动MyRemote被控端.bat
#   - 使用说明.txt

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="2.5.0"
BUNDLE_FFMPEG=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --bundle-ffmpeg) BUNDLE_FFMPEG=1; shift ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

STAGE="$ROOT/dist-release/MyRemote-Windows-${VERSION}-x64"
ZIP_OUT="$ROOT/dist-release/MyRemote-Windows-${VERSION}-x64.zip"
rm -rf "$STAGE" "$ZIP_OUT"
mkdir -p "$STAGE"

echo "🔨 Cross-compiling MyRemoteHost.exe (windows/amd64)..."
(
  cd "$ROOT/windows-agent"
  go test ./...
  CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -ldflags="-s -w" -o "$STAGE/MyRemoteHost.exe" .
)

echo "📦 Copying built-in Web client (web/)..."
cp -R "$ROOT/web" "$STAGE/web"

if [[ "$BUNDLE_FFMPEG" -eq 1 ]]; then
  CACHE_FF="/tmp/myremote-win-ffmpeg-cache/ffmpeg.exe"
  if [[ ! -f "$CACHE_FF" ]]; then
    echo "⬇️  Fetching official static Windows ffmpeg.exe (gyan.dev essentials)..."
    mkdir -p /tmp/myremote-win-ffmpeg-cache
    FF_ZIP="/tmp/myremote-win-ffmpeg-cache/ffmpeg-essentials.zip"
    curl -fL --retry 2 --connect-timeout 15 -o "$FF_ZIP" \
      "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip"
    FF_ENTRY=$(unzip -Z1 "$FF_ZIP" | grep '/bin/ffmpeg\.exe$' | head -n 1)
    unzip -p "$FF_ZIP" "$FF_ENTRY" > "$CACHE_FF"
    rm -f "$FF_ZIP"
  fi
  cp "$CACHE_FF" "$STAGE/ffmpeg.exe"
  echo "✅ Bundled ffmpeg.exe ($(du -h "$STAGE/ffmpeg.exe" | awk '{print $1}'))"
fi

cat > "$STAGE/启动MyRemote被控端.bat" <<'EOF'
@echo off
chcp 65001 >nul
cd /d "%~dp0"
title MyRemote Windows 被控端

if not exist "%~dp0ffmpeg.exe" (
  where ffmpeg.exe >nul 2>&1
  if errorlevel 1 (
    echo [MyRemote] 首次启动未检测到 ffmpeg.exe，正在自动通过 winget 安装 FFmpeg Essentials...
    where winget >nul 2>&1
    if not errorlevel 1 (
      winget install --id Gyan.FFmpeg.Essentials -e --accept-package-agreements --accept-source-agreements
    ) else (
      echo [提示] 请下载 Windows 版 ffmpeg.exe 放到本目录后重新双击运行。
      echo 下载地址: https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip
      pause
      exit /b 1
    )
  )
)

echo [MyRemote] 正在启动 Windows 被控端，浏览器将自动打开配对二维码与直连网址...
"%~dp0MyRemoteHost.exe"
pause
EOF

cat > "$STAGE/使用说明.txt" <<'EOF'
============================================================
  MyRemote Windows 被控端 · 快速上手（v2.5.0）
============================================================

一、本机（要被远程控制的 Windows 电脑）
1. 将本压缩包完整解压到任意目录（例如 D:\MyRemote）。
2. 双击「启动MyRemote被控端.bat」（或直接运行 MyRemoteHost.exe）。
   - 如果 Windows 防火墙弹窗，请勾选「专用网络」并点击「允许访问」。
3. 程序启动后会自动在浏览器打开本机配对面板（http://127.0.0.1:19765/pair），
   显示：
   • 本机 9 位设备码 & 配对密码
   • iPhone 扫码配对二维码
   • 同 Wi-Fi 下另一台电脑直接打开的网页控端网址（例如 http://192.168.1.x:19765/）

二、另一台 Windows 电脑如何控制本机？（免安装！）
• 同局域网（同 Wi-Fi）：
  直接用 Chrome / Edge 浏览器打开配对面板里显示的局域网网址，输入配对密码即可 60fps 远程控制！
  （如果两台电脑需要互相远程，另一台也解压运行本程序即可。）

三、iPhone 手机如何控制本机？
• 同局域网：打开 MyRemote iOS App 扫二维码，或用 iPhone Safari 打开上方局域网网址（可「添加到主屏幕」）。

四、跨网远程（家里连公司 / 手机 5G 连电脑）
• 在本机配对面板（http://127.0.0.1:19765/pair）底部的「跨网远程设置」填入你的 MyRemote 信令服务器地址（如 https://remote.example.com），保存后即可自动上线。

开源地址：https://github.com/haidong-dev/MyRemote
国内镜像：https://gitee.com/xu-haidong2026/MyRemote
============================================================
EOF

echo "🗜️  Creating $ZIP_OUT..."
(
  cd "$ROOT/dist-release"
  zip -rq "$(basename "$ZIP_OUT")" "$(basename "$STAGE")"
)
rm -rf "$STAGE"
ls -lh "$ZIP_OUT"
echo "✅ Windows release ready: $ZIP_OUT"
