# MyRemote App Store 上架提审材料包（iOS + macOS 通用版）

> **统一 Bundle ID（通用购买 / 同一应用记录）**：`com.haidong.myremote.standalone`（已在 Apple Developer Portal 注册，支持 iOS + iPadOS + macOS）。  
> **说明**：App Store 上架的是 **iPhone / iPad 客户端** 与 **Mac 主控端**（均开启完整沙盒与合规权限）；**Mac 被控端**（因需要全局辅助功能与录屏权限，不受 Mac App Store 沙盒允许）与 **Windows 被控端** 通过 GitHub Releases 免费分发 Apple 公证 DMG 与 Windows ZIP 安装包。

---

## 一、App Store Connect 首次建档信息（只需在网页点一次）

打开 https://appstoreconnect.apple.com/apps → 点击左上角 **`+` → `新建 App`**：
- **平台**：勾选 **iOS** 和 **macOS**
- **名称（App Name）**：`MyRemote - 原生远程桌面`（如重名可用 `MyRemote: 极简远程桌面`）
- **主要语言**：简体中文（或 English (U.S.)）
- **套装 ID（Bundle ID）**：选择已注册的 **`com.haidong.myremote.standalone`**
- **SKU**：`myremote-universal-2026`
- **用户访问权限**：完全访问权限

创建完成后，在终端运行一条命令即可把 **iOS + macOS 两个平台的正式包** 同时上传到 App Store Connect / TestFlight：

```bash
./scripts/release-appstore.sh --team <YOUR_TEAM_ID> --platform all --mode testflight
```

---

## 二、商店元数据（可直接复制粘贴）

### 简体中文（zh-Hans）
- **副标题（≤30字）**：`原生极速远程控制 Mac 与 Windows`
- **宣传文本**：`无需服务器即可局域网扫码秒连，支持多屏 1:1 分窗、Metal 硬件零拷贝渲染与端到端加密。`
- **关键词（≤100字符）**：`远程桌面,远程控制,Mac远程,Windows远程,投屏,多屏办公,WebRTC,局域网远程,跨屏协同,远程办公`
- **应用描述**：
  > MyRemote 是一款基于开源协议打造的原生极简远程桌面客户端，专为 Mac、Windows 与 iPhone / iPad 跨设备办公设计。
  >
  > 【核心特性】
  > • 原生 Apple Metal 硬件零拷贝渲染：告别网页卡顿，支持 60fps 丝滑画面与 H.265/H.264 硬件解码，文字锐利清晰。
  > • 局域网免服务器直连：在 Mac 或 Windows 上打开免费的 MyRemote Host 被控端，同 Wi-Fi 下扫一扫二维码或自动发现即可秒连，无需购买云服务器。
  > • 全场景远程多屏办公：Mac 客户端支持一键将远程多块显示器 1:1 映射为独立窗口铺放到本地副屏，支持快捷键与鼠标推边缘无感切屏；iPhone 支持顶部一键切换主副屏。
  > • 手机竖屏原生优化：独创原生主屏裁切模式与顺手手势（单指滚动、长按划选复制、左边缘右滑返回），出门在外也能高效处理电脑工作。
  > • 双向剪贴板与文件直传：端到端 DTLS/SRTP 加密传输，零广告、零追踪、不限速。
  > • 内置离线交互演示：无需搭建服务器即可直接在演示沙盒中体验手势、键盘与多窗口控制。
- **技术支持网址（Support URL）**：`https://github.com/haidong-dev/MyRemote/issues`
- **营销网址（Marketing URL）**：`https://github.com/haidong-dev/MyRemote`
- **隐私政策网址（Privacy Policy URL）**：`https://github.com/haidong-dev/MyRemote/blob/main/PRIVACY.md`
- **类别**：效率（Productivity） / 工具（Utilities）

### English (en-US)
- **Subtitle**: `Native Remote Desktop for Mac & PC`
- **Keywords**: `remote desktop,remote control,mac remote,windows remote,webrtc,multi monitor,lan remote,screen share`
- **Description**:
  > MyRemote is an open-source, ultra-low-latency native remote desktop client for iPhone, iPad, and Mac.
  >
  > • Pure Native Apple Metal Rendering: Zero WebView overhead with crisp H.265/H.264 hardware decoding up to 60 FPS.
  > • Zero-Server LAN Direct Pairing: Launch the free open-source MyRemote Host on your Mac or Windows PC and connect on the same Wi-Fi via QR code or Bonjour auto-discovery — no cloud account or subscription required.
  > • Multi-Monitor Workstation: Map remote multi-display setups 1:1 into independent native Metal windows on macOS, or switch displays with one tap on iPhone.
  > • End-to-End Encrypted WebRTC P2P: DTLS/SRTP encryption, bidirectional clipboard & file transfer, zero ads, and zero tracking.
  > • Built-In Interactive Demo Mode: Explore the full interface and gestures offline without connecting to a host.

---

## 三、App 审核备注（App Review Notes · 强烈建议粘贴，防 2.1 拒审）

```text
Thank you for reviewing MyRemote!

MyRemote is a self-hosted / LAN-direct open-source remote desktop client (companion host for macOS & Windows is freely available at https://github.com/haidong-dev/MyRemote/releases).

How to test without setting up a remote host computer:
1. Launch the app.
2. Tap "体验交互演示 (无需电脑)" / "Try Interactive Demo" on the welcome screen.
3. You can test the interactive simulated desktop workspace, touch/trackpad gestures, multi-window focus, zoom, and keyboard input directly offline.

To test with a real computer on the same Wi-Fi (zero server required):
- Download and open the free MyRemote Host on macOS or Windows from GitHub Releases; it displays a local QR code and 9-digit pairing code for instant LAN P2P connection.

Privacy & Encryption:
- No user accounts or sign-in required.
- Uses standard HTTPS/TLS and WebRTC DTLS/SRTP (exempt standard encryption, ITSAppUsesNonExemptEncryption = false).
- Local Network & Camera permissions are used solely for Bonjour LAN host discovery and scanning the host's pairing QR code.
```

---

## 四、App 隐私问卷填写（App Privacy）
- **是否收集数据**：选择 **「否，我们不从此 App 收集数据」（Data Not Collected）**（与 `PrivacyInfo.xcprivacy` 中 `NSPrivacyCollectedDataTypes = []`、`NSPrivacyTracking = false` 100% 一致）。
- **出口合规（Export Compliance）**：`ITSAppUsesNonExemptEncryption = false` 已写入 `Info.plist`，自动免填。
