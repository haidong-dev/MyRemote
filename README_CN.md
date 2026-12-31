# MyRemote — 专为 Mac + Windows + iPhone 打造的原生开源远程桌面

[English Documentation (README.md)](./README.md) · [GitHub 主仓库](https://github.com/haidong-dev/MyRemote) · [Gitee 国内镜像](https://gitee.com/xu-haidong2026/MyRemote) · [独立安装包下载](https://github.com/haidong-dev/MyRemote/releases) · [隐私政策](./PRIVACY.md) · [MIT 开源协议](./LICENSE) · [安全说明](./SECURITY.md)

---

> 受够了商业远程软件的限速、弹窗广告、开 VIP 才给高帧率，以及闭源后台驻留的隐私焦虑？
> **MyRemote** 是一套 100% 开源、可完全私有化部署的极简远程桌面套件，基于 **WebRTC P2P 直连 + 硬件视频编码（macOS VideoToolbox / Windows NVENC·QSV·AMF）+ Apple Metal 零拷贝渲染**，覆盖 **Windows 被控端、Mac 被控端、macOS 原生主控端、iOS 原生端、Web 浏览器端与 Go 自建信令服务**。

## 独立客户端下载

- **Windows 10/11 被控端 + 内置网页主控端（`MyRemote-Windows-x64.zip`）**：前往 [GitHub Releases](https://github.com/haidong-dev/MyRemote/releases) 下载解压，双击 `启动MyRemote被控端.bat` 即用；自动弹出配对二维码与局域网直连网址，另一台 Windows 电脑用浏览器打开即可免安装 60fps 远程控制！
- **macOS 桌面主控端（`MyRemote-Desktop-Universal.dmg`）**：前往 [GitHub Releases](https://github.com/haidong-dev/MyRemote/releases) 下载苹果公证双架构安装包（支持 Apple Silicon 与 Intel）。
- **macOS 被控端（`MyRemote-Host-Universal.dmg`）**：前往 [GitHub Releases](https://github.com/haidong-dev/MyRemote/releases) 下载苹果公证双架构安装包。
- **iPhone / iPad 客户端（`MyRemote`）**：可在 `ios-app/` 目录用 Xcode 一键编译安装，或用 Safari 打开网页端添加到主屏幕。

---

## 核心特性

- **全场景远程多屏办公（单窗秒切 + 真多屏 1:1 分窗同显）**
  - **真·多屏分窗 1:1 映射（Mac 客户端）**：在顶部悬浮条或抽屉点击 **「分屏多窗」**，自动为远程 Mac 的所有副屏打开独立 Metal 硬件解码窗口；如果你本地桌面上也有多块显示器，副窗会**自动铺放到你的本地副显示器**，一套键鼠自由跨屏操作，彻底告别切屏！
  - **键鼠无缝切屏（Mac & 网页端）**：支持 **`⌃⌥1~4`** 直达第 1~4 块屏、**`⌃⌥← / →`** 左右切屏、三指横划切屏，以及 **鼠标推到屏幕左右边缘自动无感切屏**。
  - **手机端一键多屏**：检测到远程 Mac 多屏时，iPhone 顶部自动显示简洁的 `主屏 | 屏2` 切换胶囊。
- **零门槛扫码 & 局域网免服务器直连**
  - **双击即用 · 0 服务器局域网直连**：Mac 下载公证版 `MyRemote Host` 双击打开，自动弹出原生**配对二维码 + 9 位设备码 + 随机配对密码**，并自动开启内置局域网信令服务与苹果 **Bonjour（`_myremote._tcp`）** 局域网广播；同 Wi-Fi 下手机打开 MyRemote **自动发现附近 Mac 或扫一扫秒连**，完全无需买服务器、不用配域名！
  - **多租户设备码隔离 · 公共信令 P2P**：服务端新增 `/api/pair/auth` 多租户设备码隔离模式，不同用户互不可见、零带宽转发（仅 P2P STUN 打洞），同时 100% 兼容原有自建 `REMOTE_PASS` 私有部署与自定义 TURN 中继。
  - **智能局域网优先**：一张二维码同时携带局域网地址与可选外网信令地址，在家秒走局域网直连、出门 5G 自动切外网 P2P。
- **纯原生 SwiftUI + WebRTC + Metal iOS 客户端（`ios-app/`）**
  告别 WebView 卡顿，采用零拷贝 Metal 渲染、120Hz 惯性滚屏、双指锚点缩放、全屏左边缘右滑返回，以及极简无干扰的「应用 · 相册 · 抽屉」底栏。
- **纯原生 Mac 桌面控制端（`mac-client/`）**
  Mac 控 Mac 原生 Metal 硬件解码客户端，极低延迟键鼠透传与剪贴板即时同步。
- **iPhone 竖屏原生主屏裁切（0 虚拟屏 · 0 闪屏）**
  手机竖屏模式直接裁切主屏高清竖条（`≥1440px` 宽），无需安装第三方虚拟显示器驱动，横竖屏秒切，断连自动还原窗口（多屏安全不误拽副屏）。
- **硬件编码 + 自适应码率 + 无感切网（`mac-agent/`）**
  macOS 原生 `ScreenCaptureKit` + `VideoToolbox` H.265/H.264 硬编，搭配 Go `pion/webrtc/v4` 传输引擎，支持 P2P 最高 60–144 FPS、AIMD 闭环自适应码率、冻帧自动恢复，以及 Wi-Fi ⇄ 5G 无感 ICE Restart。
- **顺手手势与双向剪贴板 / 文件直传**
  长按拖动划选文字，松手自动 `⌘C` 并在 0.35 秒同步到 iPhone 剪贴板；原地长按松手呼出 Mac 右键菜单；带背压保护的 WebRTC DataChannel 文件与图片互传。
- **零安装 Web / PWA 客户端（`web/`）**
  任意电脑浏览器或 iPhone Safari 打开自建域名即可直连控制。
- **隐私与安全**
  全链路 WebRTC DTLS/SRTP 端到端加密、iOS 密码存系统 Keychain、隐私防窥黑屏（含被控端连按 3 次 `ESC` 瞬间断开兜底）、零追踪、零广告。

---

## 仓库目录结构

| 目录 | 技术栈 | 说明 |
| :--- | :--- | :--- |
| `windows-agent/` | Go + Win32 | Windows 10/11 被控端（DXGI/GDI 抓屏、NVENC/QSV/AMF/x264 硬编、Win32 DPI 感知键鼠与中文输入、双向剪贴板、多屏切换、内置局域网信令与二维码配对面板） |
| `mac-agent/` | Swift + Go | Mac 被控端（ScreenCaptureKit 抓屏、VideoToolbox 硬件编码、CGEvent 键鼠注入、Go WebRTC、状态栏小工具） |
| `ios-app/` | SwiftUI + Metal | 纯原生 iPhone / iPad 客户端（XcodeGen + SPM `stasel/WebRTC`，支持免费 Apple ID 真机编译安装） |
| `mac-client/` | SwiftUI + Metal | 纯原生 macOS 桌面控制端（XcodeGen + SPM `stasel/WebRTC`） |
| `web/` | HTML / JS / CSS | 零框架浏览器 / PWA 主控端 |
| `server/` | Go | 轻量信令服、密码鉴权、动态 TURN 凭证签发与 Web 静态托管 |
| `deploy/` | Docker + Nginx | 自建 `coturn` 中继 Docker Compose 与 Nginx HTTPS 反代配置模板 |
| `scripts/` | Bash | macOS `.app` 打包与 `launchd` 开机自启安装脚本 |

---

## 3 分钟快速开始

### 1. 部署自建服务端（Linux 云服务器 + HTTPS 域名）

WebRTC 与 iOS 均强制要求 HTTPS。云服务器防火墙需放行：`TCP 443`、`TCP/UDP 3478`、`UDP 49152-49252`。

```bash
# 1) 配置 TURN 密钥与访问密码
cp deploy/.env.example deploy/.env
# 编辑 deploy/.env，填入公网 IP、随机 TURN_SECRET 与访问密码 REMOTE_PASS

# 2) 启动 coturn 中继
cd deploy && docker compose up -d && cd ..

# 3) 编译并启动 Go 信令服务
cd server && go build -o ../bin/myremote-server . && cd ..
LISTEN_ADDR=127.0.0.1:9765 \
REMOTE_PASS="你的访问密码" \
TURN_HOST="你的公网IP" \
TURN_SECRET="你的TURN密钥" \
WEB_DIR=./web \
./bin/myremote-server
```

参考 [`deploy/nginx-myremote.conf`](./deploy/nginx-myremote.conf) 配置 Nginx + Certbot HTTPS 证书即可。

### 2. 编译并安装 Mac 被控端（Apple Silicon & Intel 均支持）

需 macOS 14+、Go 1.22+、Xcode Command Line Tools：

```bash
./build.sh
./scripts/install-mac-autostart.sh https://remote.example.com "你的访问密码" mac-main "我的 Mac"
```

首次运行请在被控 Mac 的 **系统设置 → 隐私与安全性** 中为 `MyRemoteAgent.app` 勾选 **录屏与系统录音** 与 **辅助功能** 权限。
*（安全快捷键：在被控 Mac 键盘 1.2 秒内连按 3 次 `ESC`，立即强制断开并还原分辨率。）*

### 3. 编译安装 iOS 原生客户端（`ios-app`）

需安装 Xcode 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）：

```bash
cd ios-app
xcodegen generate
open MyRemote.xcodeproj
```

在 Xcode 的 *Signing & Capabilities* 中选择你自己的 Apple ID 签名即可连线装到 iPhone（首次启动输入你的服务器地址和密码，验证一次即安全保存在钥匙串）。

### 4. 编译 Mac 控制端（`mac-client`）或直接用网页端

```bash
cd mac-client
./build-mac-client.sh
```

不想编译客户端的话，直接用任意浏览器打开 `https://你的域名` 即可免安装使用 Web / PWA 版。

---

## 维护边界与开源说明

- 本项目以 **[MIT License](./LICENSE)** 完全开源，欢迎 Star、Fork、私有化部署、二次开发或提交 PR。
- 项目由独立开发者围绕个人主力 **Mac + iPhone** 场景持续打磨后开源分享；精力有限，暂不承诺免费适配 Windows / Android 或提供一对一部署排障售后，感谢理解。

---

## 作者其他作品

如果你平时在 Mac 上使用 **Claude Code、Codex、Antigravity、OpenCode、WorkBuddy** 等本地 AI 智能体，想在手机上免自建服务器随时指挥电脑干活，也欢迎试试我的另一款 App Store 应用：**[放风 · Mailcode](https://apps.apple.com/app/id6849674967)**。

## 开源协议

[MIT License](./LICENSE)
