# MyRemote · 声控远程

**Voice-first, AI-agent-powered, ultra-low-latency open-source remote control built specifically for Mac + iPhone.**

[中文文档 (README_CN.md)](./README_CN.md) · [Gitee Mirror (国内镜像)](https://gitee.com/xu-haidong2026/MyRemote) · [Releases / Downloads](https://github.com/haidong-dev/MyRemote/releases) · [Privacy](./PRIVACY.md) · [License (MIT)](./LICENSE) · [Security](./SECURITY.md)

---

> Tired of remote desktop apps with bandwidth throttling, pop-up ads, paywalled 60 FPS, and closed-source background daemons?
> **MyRemote (声控远程)** is a 100% open-source, self-hosted, native Apple remote suite powered by **Voice-First AI Command Studio + Local AI Agent (`Antigravity` / Vision Agent) + ScreenCaptureKit + VideoToolbox (H.265/H.264) + WebRTC P2P + Apple Metal**.

## Prebuilt Standalone Apps

- **macOS Desktop Client (`MyRemote.app`)**: Download the Apple-Notarized Universal DMG (`arm64 + x86_64`) from [GitHub Releases](https://github.com/haidong-dev/MyRemote/releases) (Mac App Store submission in progress).
- **macOS Host (`MyRemoteAgent.app`)**: Download the Apple-Notarized Universal DMG (`arm64 + x86_64`) from [GitHub Releases](https://github.com/haidong-dev/MyRemote/releases).
- **iOS / iPadOS App (`MyRemote`)**: App Store & TestFlight release in progress (or build directly from `ios-app/` with Xcode).

## Highlights

- **Voice Shortcuts for Hard-on-Phone Desktop Operations (`v2.4` — 0ms Native Engine, Zero LLM API Key Required)**:
  - **Built for Real Mobile-to-Mac Pain Points**: Copying/pasting, selecting all, dragging files into WeChat/Mail, grabbing screenshots, and arranging windows are effortless Mac-to-Mac, yet painful on a phone touchscreen. `v2.4` introduces a zero-latency native macOS desktop voice engine (`voice_desktop_ops.go` + `swift-helper`):
    - **Find, Send & Drop Files by Voice**: Say *"send the latest Desktop file to my phone"* to stream files straight to iPhone (1-tap Save / Forward to WeChat), or *"paste the latest Desktop image into WeChat"* to drop real macOS file objects into WeChat/Mail/Lark without auto-sending (replaces cross-window drag-and-drop).
    - **Bidirectional Clipboard & Select-All Sync**: Say *"select all and copy to phone"* or *"copy current browser URL"* to push text directly into your iPhone clipboard; say *"paste phone clipboard to Mac"* to attach your iPhone clipboard on demand and type it straight into the focused Mac field.
    - **Instant Screenshot-to-Phone & Native Window Split**: Say *"screenshot Mac to my phone"* for a crisp JPEG transfer, or *"split WeChat and Chrome side-by-side"* / *"maximize window"* / *"save document"* / *"find in page"* for native `AXUIElement` window tiling and desktop hotkeys.
  - **One-Tap Mobile Shortcut Grid**: 8 built-in 0ms quick-action tiles right inside the iOS Voice Command Studio for the most frequent desktop chores.
- **Full Multi-Monitor Workstation Support (`v2.3` — Single-Window Seamless Switch + True 1:1 Multi-Window)**:
  - **True 1:1 Multi-Window Display Mapping (macOS Client)**: Click **Split Multi-Window (`分屏多窗`)** to spawn independent native Metal windows for every secondary display on your remote Mac (auto-placed onto your local secondary monitors if connected) — glide your mouse and share one keyboard across both remote screens with zero manual switching!
  - **Keyboard Shortcuts & Edge-Crossing Auto-Switch**: Press `Ctrl+Option+1..4` to jump directly to Display 1–4, `Ctrl+Option+←/→` to cycle screens, or push your cursor to the left/right screen edge to glide across remote monitors automatically.
  - **Voice & Mobile Multi-Screen Switching**: Say *"switch to second display"* / *"切到副屏"* / *"切回主屏"* for 0ms display switching, or tap the top-bar `主屏 | 屏2` pill on iPhone.
- **Open-Source Skydive-Style Live Voice Control (`v2.2` — Hands-Free + Interrupt & Steer)**:
  - **Hold-to-Talk & Hands-Free Voice Readout**: Native Apple `SFSpeechRecognizer` streams your words live as you hold the voice button (slide up to cancel, release to execute) and `AVSpeechSynthesizer` reads concise results & high-risk confirmation prompts aloud.
  - **Real-Time Mid-Task Interrupt & Steer (`ai_steer`)**: Speak mid-task (e.g. *"don't click that, click the second one"*) to redirect the running AI loop instantly without starting over.
  - **macOS Accessibility UI Tree Acceleration + Glowing On-Screen AI Target Ring**: `capture-helper` extracts exact interactive `AXUIElement` coordinates alongside every snapshot to boost clicking precision, while `myremote-menubar` animates a Skydive-style glowing target ring & label right on the Mac screen.
- **Zero-Friction Pairing (`v2.1` — No Cloud Server Needed on Same Wi-Fi!)**:
  - **Built-in LAN Signaling + Apple Bonjour (`_myremote._tcp`)**: Double-click `MyRemoteAgent.app` on Mac to immediately display a scannable QR Code, 9-digit Device Code, and Pairing Password. Open **MyRemote** on iPhone to auto-discover nearby Macs or scan the QR code and connect in seconds — **zero VPS, zero domain, zero config**.
  - **Multi-Tenant Public Signaling P2P Mode**: Optional public or self-hosted signaling server (`POST /api/pair/auth`) isolates every user strictly by 9-digit Device Code + per-device password hash, using free STUN P2P punch-through so video stays end-to-end encrypted with near-zero server bandwidth cost.
  - **Smart LAN → Cloud Fallback**: One QR code encodes both LAN address and optional signaling URL; iPhone probes LAN in <0.9s for direct local speed and seamlessly falls back to internet P2P on 5G.
- **Voice-First Command & Thought Console (`v2.0`)** — Speak a single sentence from your iPhone to control your Mac without squinting at a tiny desktop screen. Displays live AI reasoning, step timelines, inline high-risk confirmation, and results, with a low-key **Manual** toggle to reveal live desktop & full touch/keyboard controls anytime.
- **3-Tier Local AI Execution Engine (`mac-agent/go-agent/ai_operator.go`)**:
  1. **0ms Fast-Path Rules** — Instant app launch, common web/search shortcuts, scroll, refresh, back, close, and undo with zero LLM latency.
  2. **Local AI Agent Routing (Google Antigravity `agy` CLI)** — Complex file, code, shell, research, and automation tasks automatically delegate to your Mac's local `agy` agent (`MYREMOTE_AI_WORKDIR` configurable, defaults to `$HOME`) with live thought/tool streaming.
  3. **Vision GUI Agent Fallback** — OpenAI-compatible Vision LLM (`Qwen3-VL` / custom `MYREMOTE_AI_API_KEY`) sees your focused Mac window and performs atomic clicks, CJK-safe typing, and hotkeys with safety guards.
- **Pure Native iOS Client (`ios-app/`)** — SwiftUI + `RTCMTLVideoView` zero-copy Metal rendering (zero WebView), 120Hz inertial scrolling, pinch-to-zoom, left-edge swipe back, and redesigned minimalist flagship UI (`声控远程` in Chinese / `MyRemote` in English).
- **Native macOS Client (`mac-client/`)** — Control Mac from Mac with Apple Metal hardware decoding, low-latency trackpad/keyboard passthrough, and instant clipboard sync.
- **Native Portrait Slice Mode for iPhone** — Automatically crops a crisp portrait strip (`>=1440px` wide) directly from your Mac's main display with zero virtual-display flicker, and restores all windows automatically on disconnect.
- **Hardware Encoding & Adaptive Bitrate (`mac-agent/`)** — macOS `ScreenCaptureKit` + `VideoToolbox` H.265/H.264 hardware encoder paired with a Go `pion/webrtc/v4` agent (supports up to 60–144 FPS P2P, AIMD congestion control, freeze recovery, and seamless Wi-Fi ⇄ 5G ICE Restart).
- **Bidirectional Clipboard & File Transfer** — Long-press drag selects text on Mac and auto-syncs to iPhone clipboard in ~0.35s; long-press in place opens Mac right-click menu; SCTP DataChannel file & image transfers with backpressure protection.
- **Zero-Install Web/PWA Client (`web/`)** — Connect from any browser or iPhone Safari without installing a native app.
- **Privacy First** — End-to-end encrypted WebRTC DTLS/SRTP, Keychain password storage, privacy curtain mode, and zero third-party telemetry.

## Architecture

```text
┌───────────────────────────────┐        WebRTC P2P (DTLS/SRTP)         ┌─────────────────────────────────┐
│        mac-agent (Host)       │ ◄═══════════════════════════════════► │  iOS Native App (Swift + Metal) │
│  • ScreenCaptureKit + VT H265 │                                       │  macOS Client  (Swift + Metal)  │
│  • Go pion/webrtc/v4          │          Signaling / TURN             │  Web / PWA     (Zero-Framework) │
│  • Native MenuBar App         │ ◄───► [ server/ (Go + coturn) ] ◄───► └─────────────────────────────────┘
└───────────────────────────────┘
```

## Repository Structure

| Directory | Stack | Description |
| :--- | :--- | :--- |
| `mac-agent/` | Swift + Go | macOS host daemon (`ScreenCaptureKit`, `VideoToolbox`, `CGEvent`, `pion/webrtc`, MenuBar app) |
| `ios-app/` | SwiftUI + Metal | Pure native iPhone / iPad remote desktop client (XcodeGen + SPM `stasel/WebRTC`) |
| `mac-client/` | SwiftUI + Metal | Pure native macOS-to-macOS desktop viewer (XcodeGen + SPM `stasel/WebRTC`) |
| `web/` | HTML / JS / CSS | Zero-framework Web & PWA browser client |
| `server/` | Go | Lightweight signaling server, password auth, dynamic TURN credentials, and static Web hosting |
| `deploy/` | Docker + Nginx | Self-hosted `coturn` Docker Compose and Nginx HTTPS reverse proxy templates |
| `scripts/` | Bash | macOS `.app` bundle + `launchd` auto-start installer |

## Quick Start

### 1. Deploy the Signaling & TURN Server (Linux VPS with HTTPS)

WebRTC requires HTTPS. Open `TCP 443`, `TCP/UDP 3478`, and `UDP 49152-49252` on your server firewall.

```bash
# 1) Configure TURN & server password
cp deploy/.env.example deploy/.env
# Edit deploy/.env with your public IP, TURN_SECRET, and REMOTE_PASS

# 2) Start coturn
cd deploy && docker compose up -d && cd ..

# 3) Build & run the Go signaling server
cd server && go build -o ../bin/myremote-server . && cd ..
LISTEN_ADDR=127.0.0.1:9765 \
REMOTE_PASS="your-strong-password" \
TURN_HOST="your.public.ip" \
TURN_SECRET="your-turn-secret" \
WEB_DIR=./web \
./bin/myremote-server
```

Put Nginx + Let's Encrypt HTTPS in front of `127.0.0.1:9765` using [`deploy/nginx-myremote.conf`](./deploy/nginx-myremote.conf).

### 2. Build & Install the Mac Host (`mac-agent`)

Requires macOS 14+ (Apple Silicon or Intel), Go 1.22+, and Xcode Command Line Tools.

```bash
./build.sh
./scripts/install-mac-autostart.sh https://remote.example.com "your-strong-password" mac-main "My Mac"
```

Grant **Screen Recording** and **Accessibility** permissions to `MyRemoteAgent.app` in *System Settings → Privacy & Security*.
*(Safety hotkey: press `ESC` 3 times within 1.2s on the host Mac to disconnect immediately and restore screen resolution.)*

### 3. Build the Native iOS Client (`ios-app`)

Requires Xcode 15+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
cd ios-app
xcodegen generate
open MyRemote.xcodeproj
```

Select your own Apple ID team under *Signing & Capabilities*, connect your iPhone, and press **Run**. On first launch, enter your self-hosted server URL (`https://remote.example.com`) and access password.

### 4. Build the Native macOS Viewer (`mac-client`)

```bash
cd mac-client
./build-mac-client.sh
```

Or open `https://remote.example.com` directly in any browser to use the zero-install Web/PWA client!

## Maintenance & Scope

- Licensed under the **MIT License** — feel free to fork, self-host, customize, and open PRs.
- Built and actively tuned for the **Mac + iPhone** ecosystem. Due to limited solo-maintainer bandwidth, Windows/Android ports and free 1-on-1 deployment support are not guaranteed.

## More by the Author

If you use **Claude Code, Codex, Antigravity, OpenCode, or WorkBuddy** on your Mac and want to orchestrate your local AI agents from iPhone without managing servers, check out my App Store app **[Mailcode (放风)](https://apps.apple.com/app/id6849674967)**.

## License

[MIT License](./LICENSE)
