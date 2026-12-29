# MyRemote (v1.0.0) — App Store Connect 双语上架材料包

> 适用于 **MyRemote (`com.haidong.myremote.standalone`)** 通用 App（**iPhone + iPad + Mac App Store** 三端合一，MIT 开源原生远程桌面）。

---

## 一、App Store Connect 基础信息（新建 App 时填写）

- **平台（Platforms）**：勾选 **iOS** 和 **macOS**（Universal 通用 App）
- **名称（Name）**：`MyRemote: Native Remote Mac`（若中文主语言可用 `MyRemote - 原生开源远程桌面`）
- **主要语言（Primary Language）**：简体中文（或 English (U.S.)）
- **套装 ID（Bundle ID）**：`com.haidong.myremote.standalone`（已在 Apple Developer Portal 注册为 Universal 套装 ID）
- **SKU**：`myremote-oss-universal-2026`
- **用户访问权限**：完全访问权限
- **类别（Category）**：主要 `效率 (Productivity)`，次要 `工具 (Utilities)`
- **定价**：免费（开源无广告、无内购）
- **隐私政策网址（Privacy Policy URL）**：`https://github.com/haidong-dev/MyRemote/blob/main/PRIVACY.md`
- **技术支持网址（Support URL）**：`https://github.com/haidong-dev/MyRemote/issues`
- **营销网址（Marketing URL）**：`https://github.com/haidong-dev/MyRemote`
- **App 隐私（App Privacy）**：选择 **“不收集数据 (Data Not Collected)”**
- **年龄分级**：4+
- **加密合规**：已在 `Info.plist` 中声明 `ITSAppUsesNonExemptEncryption = false`（仅使用标准 HTTPS / WebRTC DTLS 加密）

---

## 二、简体中文（`zh-Hans`）上架文案

- **App 名称**：`MyRemote - 原生远程桌面`
- **副标题（≤15字）**：`开源无广告 · Metal 60fps 控 Mac`
- **宣传文本（≤170字）**：
  > 远在千里，如在眼前。完全开源（MIT）、零广告、不限速的原生苹果生态远程桌面。ScreenCaptureKit + H.265 硬件编码 + WebRTC P2P 直连 + Apple Metal 零拷贝渲染，iPhone / iPad / Mac 三端原生流畅操控你的主力 Mac。
- **关键词（≤100字符）**：
  `远程桌面,远程控制,Mac远程,开源,WebRTC,Metal,串流,远程办公,P2P,MyRemote`

### 完整中文简介（Description）
```text
厌倦了限速、弹窗广告、把 60 FPS 藏在付费墙后面的闭源远程桌面软件？
MyRemote 是一款 100% 开源（MIT 协议）、支持自建服务的纯原生苹果生态远程桌面套件。

核心特性：
• 纯原生 Metal 零拷贝渲染（零 WebView）：专为 iPhone、iPad 与 Mac 打造，支持 120Hz 惯性滚屏、双指缩放、左边缘右滑返回与 Retina 2x 像素级清晰度。
• iPhone 原生竖屏裁切模式：无需虚拟屏、零闪屏秒切，直接在 Mac 主屏裁切高分竖条（≥1440px），手机竖持也能像原生 App 一样清晰操作，断连自动恢复窗口位置。
• 硬件编解码 & 超低延迟 P2P：Mac 被控端采用 ScreenCaptureKit + VideoToolbox H.265/H.264 硬件编码，结合 WebRTC P2P 端到端加密（DTLS/SRTP），Wi-Fi ⇄ 5G 无缝重连。
• 双向剪贴板与文件传输：长按划选 Mac 文字自动同步到手机剪贴板；支持通过 SCTP DataChannel 高速互传文件与相册图片。
• 完全隐私与开源可审计：零广告、零追踪、零数据收集；支持 3 分钟部署私有信令服务端，全部源码公开在 GitHub (haidong-dev/MyRemote)。
• 内置离线交互演示：首次打开可点击「体验交互演示」，无需自建服务器即可提前体验工作台与手势交互。

配套 Mac 被控端（MyRemote Host）与开源服务端请访问：
https://github.com/haidong-dev/MyRemote
```

---

## 三、English（`en-US`）Listing Copy

- **Name**：`MyRemote: Native Remote Mac`
- **Subtitle (≤30 chars)**：`Open-Source Metal Remote Mac` (28 chars)
- **Promotional Text (≤170 chars)**：
  > 100% open-source (MIT), zero-ad, native Apple remote desktop powered by ScreenCaptureKit, VideoToolbox H.265, WebRTC P2P, and Apple Metal zero-copy rendering.
- **Keywords (≤100 chars)**：
  `remote desktop,remote mac,open source,webrtc,metal,vnc,screen sharing,self hosted,myremote`

### English Description
```text
Tired of remote desktop apps with bandwidth throttling, pop-up ads, paywalled 60 FPS, and closed-source background daemons?
MyRemote is a 100% open-source (MIT), self-hosted, native remote desktop client crafted specifically for iPhone, iPad, and Mac.

Highlights:
• Pure Native Metal Rendering: Zero WebView overhead. Enjoy 120Hz inertial scrolling, pinch-to-zoom, 2x Retina sharpness, and hardware-accelerated H.265/H.264 decoding.
• Native Portrait Slice Mode for iPhone: Crops a razor-sharp portrait strip (≥1440px wide) directly from your Mac's main display with zero virtual-display flicker, automatically restoring windows on disconnect.
• Ultra-Low-Latency WebRTC P2P: End-to-end encrypted (DTLS/SRTP) direct connections with adaptive bitrate and seamless Wi-Fi ⇄ 5G ICE Restart.
• Bidirectional Clipboard & File Transfer: Sync clipboard seamlessly and transfer photos or files over encrypted WebRTC DataChannels.
• Privacy First & Auditable: Zero ads, zero tracking, zero telemetry. Credentials stay strictly in your device Keychain.
• Built-in Interactive Demo: Tap "Try Interactive Demo" on the launch screen to explore the workspace and controls without setting up a server first.

Open-source Mac Host & self-hosted server:
https://github.com/haidong-dev/MyRemote
```

---

## 四、App Review 审核备注（App Review Notes — 直接粘贴）

```text
MyRemote is a 100% open-source (MIT) self-hosted remote desktop client for connecting to a user's own Mac running the open-source MyRemote Host & signaling server (https://github.com/haidong-dev/MyRemote).

How to test without setting up a server:
1. Launch MyRemote on iPhone, iPad, or Mac.
2. On the welcome/login screen, tap "体验交互演示 (无需服务器)" (Interactive Demo).
3. You can immediately explore the interactive simulated remote macOS desktop canvas, tap to focus windows, pinch-to-zoom, type commands in the simulated terminal, and test clipboard sync.
4. Tap "退出演示" (Exit Demo) to return to the self-hosted server login screen.

No user account or subscription is required, and no user data is collected.
```
