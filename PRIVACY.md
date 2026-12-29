# Privacy Policy — MyRemote

*Last updated: December 30, 2026*

**MyRemote** is an open-source, self-hosted native remote desktop client for iOS, iPadOS, and macOS (MIT License). Your privacy is built into the architecture by default.

## 1. Zero Data Collection & Zero Telemetry
- MyRemote **does not** collect, store, track, or sell any personal data, analytics, crash logs, usage metrics, or advertising identifiers.
- MyRemote contains **no** third-party advertising SDKs or analytics SDKs.

## 2. Self-Hosted & End-to-End Encrypted
- All remote desktop sessions connect directly to the signaling server and Mac host that **you** configure and control.
- Video, audio, input events, clipboard text, and file transfers travel over **WebRTC DTLS/SRTP end-to-end encryption**.
- Your server URL and access credentials are stored exclusively on your device (UserDefaults / Apple Keychain) and are never transmitted to the developer or any third party.

## 3. Permissions Used
- **Local Network (`NSLocalNetworkUsageDescription`)**: Used solely to establish direct low-latency P2P WebRTC connections with Macs on your local network.
- **Photo Library (`NSPhotoLibraryUsageDescription` / `NSPhotoLibraryAddUsageDescription`)**: Used only when you explicitly choose a photo/video to transfer to your Mac or save a remote screenshot/image to your device.
- **Microphone (`NSMicrophoneUsageDescription`)**: Requested by the WebRTC audio session engine on iOS for low-latency audio playback; MyRemote does not record or upload your voice.

## 4. Open Source & Contact
- Full source code is publicly auditable at: [https://github.com/haidong-dev/MyRemote](https://github.com/haidong-dev/MyRemote)
- For privacy inquiries or support, please open an issue at [https://github.com/haidong-dev/MyRemote/issues](https://github.com/haidong-dev/MyRemote/issues).

---

# 隐私政策 — MyRemote（简体中文）

**MyRemote** 是一款完全开源（MIT 协议）、支持自建服务端的原生远程桌面客户端（iOS / iPadOS / macOS）。

1. **零数据收集与零追踪**：MyRemote 不收集、不存储、不追踪、不出售任何个人数据、行为分析或广告标识，不含任何第三方广告或统计 SDK。
2. **自建服务与端到端加密**：所有远程桌面画面、音频、键鼠操控、剪贴板与文件传输均通过 **WebRTC DTLS/SRTP 端到端加密**，仅连接您自行配置的服务端与 Mac 设备。服务器地址与密码仅保存在您的本地设备（系统钥匙串 / UserDefaults），绝不回传开发者。
3. **系统权限说明**：
   - **本地网络**：仅用于与局域网内的 Mac 建立低延迟 P2P 直连；
   - **相册读写**：仅在您主动选择图片/视频发往远程 Mac，或将远程截图/图片保存到相册时使用；
   - **麦克风**：仅用于 iOS WebRTC 音频会话初始化与远程声音播放，不会录制或上传您的语音。
4. **开源审计与联系**：全部源码公开在 [GitHub 仓库](https://github.com/haidong-dev/MyRemote)，如有任何隐私或支持问题请提交 [GitHub Issues](https://github.com/haidong-dev/MyRemote/issues)。
