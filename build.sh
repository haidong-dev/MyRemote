#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$ROOT/bin"

echo "==> 1/4 Building signaling server (macOS local)..."
(cd "$ROOT/server" && go mod tidy && go build -o "$ROOT/bin/myremote-server" .)

echo "==> 2/4 Building Swift native ScreenCaptureKit + VideoToolbox helper..."
swiftc -O -parse-as-library \
  -import-objc-header "$ROOT/mac-agent/swift-helper/CGVirtualDisplayPrivate.h" \
  "$ROOT/mac-agent/swift-helper/main.swift" \
  -framework ScreenCaptureKit \
  -framework VideoToolbox \
  -framework AudioToolbox \
  -framework CoreAudio \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework CoreGraphics \
  -framework AppKit \
  -o "$ROOT/bin/capture-helper"
cp -f "$ROOT/bin/capture-helper" "$ROOT/mac-agent/capture-helper"

echo "==> 3/4 Building Swift native MenuBar helper..."
swiftc -O -parse-as-library \
  "$ROOT/mac-agent/menubar/main.swift" \
  -framework AppKit \
  -o "$ROOT/bin/myremote-menubar"
cp -f "$ROOT/bin/myremote-menubar" "$ROOT/mac-agent/myremote-menubar"

echo "==> 4/4 Building Go WebRTC mac-agent..."
(cd "$ROOT/mac-agent/go-agent" && go mod tidy && go build -o "$ROOT/bin/myremote-agent" .)
cp -f "$ROOT/bin/myremote-agent" "$ROOT/mac-agent/myremote-agent"

echo ""
echo "✅ Build succeeded! Binaries in $ROOT/bin and $ROOT/mac-agent:"
ls -lh "$ROOT/bin"
