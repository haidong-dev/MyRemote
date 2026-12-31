# MyRemote · 声控远程 — 专为 Mac + iPhone 打造的原生开源声控远程软件

[English Documentation (README.md)](./README.md) · [GitHub 主仓库](https://github.com/haidong-dev/MyRemote) · [Gitee 国内镜像](https://gitee.com/xu-haidong2026/MyRemote) · [独立安装包下载](https://github.com/haidong-dev/MyRemote/releases) · [隐私政策](./PRIVACY.md) · [MIT 开源协议](./LICENSE) · [安全说明](./SECURITY.md)

---

> 受够了商业远程软件的限速、弹窗广告、开 VIP 才给高帧率，以及闭源后台驻留的隐私焦虑？
> **MyRemote（中文名：声控远程）** 是一套 100% 开源、可完全私有化部署的原生远程套件，基于 **语音指令 + 本地智能体（谷歌反重力 / 视觉代理）+ macOS ScreenCaptureKit + VideoToolbox（H.265/H.264 硬件编码）+ WebRTC P2P 直连 + Apple Metal 零拷贝渲染**，覆盖 **iOS 原生端、macOS 原生端、Mac 被控端、Web 浏览器端与 Go 自建信令服务**。

## 独立客户端下载

- **macOS 桌面主控端（`MyRemote.app`）**：前往 [GitHub Releases](https://github.com/haidong-dev/MyRemote/releases) 下载苹果公证双架构安装包（`MyRemote-Desktop-Universal.dmg`，支持 Apple Silicon 与 Intel；Mac App Store 上架准备中）。
- **macOS 被控端（`MyRemoteAgent.app`）**：前往 [GitHub Releases](https://github.com/haidong-dev/MyRemote/releases) 下载苹果公证双架构安装包（`MyRemote-Host-Universal.dmg`）。
- **iPhone / iPad 客户端（`MyRemote`）**：App Store 通用版上架准备中，也可在 `ios-app/` 目录用 Xcode 一键编译安装。

---

## 核心特性

- **语音代劳手机难操作的电脑工作（`v2.4` 核心重构 · 0ms 零延迟 · 无需大模型 Key）**
  - **解决手机远程真实痛点**：电脑控电脑时，复制粘贴、全选、跨窗口拖拽文件、分屏整理都很轻松；但换成手机触屏远程时极其难用。`v2.4` 新增原生桌面语音代劳引擎，**不花一分钱 API 额度、无需大模型密钥、0.3 秒内直接完成**：
    - **语音找文件 & 直传手机 / 拖进微信**：说「把桌面最新文件传到我手机」「把下载里的报价单发我手机」直接定位并回传手机一键存相册/发微信；说「把桌面最新图片粘到微信」「把下载最新 PDF 拖到邮件」直接用 macOS 文件对象剪贴板粘贴进目标应用（替代跨窗口拖拽，安全不自动发送）。
    - **跨端全选复制 & 手机剪贴板回粘**：说「全选复制当前内容到手机」「复制当前浏览器网址给我」自动执行 `⌘A/⌘L + ⌘C` 并写入 iPhone 剪贴板；说「把手机剪贴板粘贴到电脑」按需读取手机剪贴板并精准注入 Mac 焦点输入框（配合屏幕点选支持“指哪贴哪”）。
    - **一键截屏回传 & 窗口分屏整理**：说「把电脑当前画面截个图发我手机」直传高清截屏；说「把微信和浏览器左右分屏」「最大化当前窗口」「左半屏/右半屏」通过原生 `AXUIElement` 毫秒排布窗口；同时支持保存文档（`⌘S`）、页内搜索（`⌘F`）、下载移到桌面等高频快捷键。
  - **手机端高频代劳直达栏**：语音思考台内置 8 个手机端最难操作的 0ms 一键/语音快捷卡片（传桌面最新文件、全选复制到手机、粘贴手机剪贴板、截电脑屏发手机、复制当前网址、最新图粘到微信、微信浏览器分屏、保存当前文档）。
- **全场景远程多屏办公（`v2.3` 全新升级 · 单窗秒切 + 真多屏 1:1 分窗同显）**
  - **真·多屏分窗 1:1 映射（Mac 客户端）**：在顶部悬浮条或抽屉点击 **「分屏多窗」**，自动为远程 Mac 的所有副屏打开独立 Metal 硬件解码窗口；如果你本地桌面上也有多块显示器，副窗会**自动铺放到你的本地副显示器**，一套键鼠自由跨屏操作，彻底告别切屏！
  - **键鼠无缝切屏（Mac & 网页端）**：支持 **`⌃⌥1~4`** 直达第 1~4 块屏、**`⌃⌥← / →`** 左右切屏、三指横划切屏，以及 **鼠标推到屏幕左右边缘自动无感切屏**。
  - **声控 & 手机端一键多屏**：手机直接说 **「切到副屏 / 切回主屏 / 下一个屏幕」** 0ms 秒切（AI 视觉引擎也感知全部多屏，可自主切屏查看副屏内容）；检测到多屏时，iPhone 画面顶部与指令台顶栏直接显示快捷切屏胶囊。
- **开源版「类 Skydive」实时声控体验（`v2.2` 全新升级）**
  - **原生按住说话 + 结果语音播报**：内置苹果 `SFSpeechRecognizer` 实时流式语音转写（按住直接说、上滑取消、松手即发，彻底告别调起输入法），配合 `AVSpeechSynthesizer` 自动语音播报执行结果与高风险确认提醒，真正做到“揣兜里/不盯屏也能声控 Mac”。
  - **执行中随时「插话纠偏」（Interrupt & Steer）**：AI 操作到一半时直接按住说话补充或改方向（如“别点那个，点右边第二个”），引擎立刻热注入新方向转向，无需停掉重来。
  - **macOS 控件树（`AXUIElement`）精准坐标加速 + 屏幕 AI 高亮光圈**：Mac 被控端抓帧时同步提取前台窗口按钮/输入框精确坐标喂给视觉模型大幅提速提准，同时在 Mac 屏幕上绘制实时蓝色高亮目标光圈与操作标签，一眼看清 AI 正在点哪里。
- **零门槛扫码 & 局域网免服务器直连（`v2.1` 全新升级）**
  - **双击即用 · 0 服务器局域网直连**：Mac 下载公证版 `MyRemote Host` 双击打开，自动弹出原生**配对二维码 + 9 位设备码 + 随机配对密码**，并自动开启内置局域网信令服务与苹果 **Bonjour（`_myremote._tcp`）** 局域网广播；同 Wi-Fi 下手机打开「声控远程」**自动发现附近 Mac 或扫一扫秒连**，完全无需买服务器、不用配域名！
  - **多租户设备码隔离 · 公共信令 P2P**：服务端新增 `/api/pair/auth` 多租户设备码隔离模式，不同用户互不可见、零带宽转发（仅 P2P STUN 打洞），同时 100% 兼容原有自建 `REMOTE_PASS` 私有部署与自定义 TURN 中继。
  - **智能局域网优先**：一张二维码同时携带局域网地址与可选外网信令地址，在家秒走局域网直连、出门 5G 自动切外网 P2P。
- **声控优先 · 独立指令与思考过程台（`v2.0` 重磅升级）**
  手机进远程默认进入干净的**指令与思考过程界面**（不强迫盯着小屏看桌面）：底部只保留醒目的「语音指令」主入口与低调的「手动」切换入口；实时展示 AI 思考过程、每一步执行时间轴、高风险操作内联确认卡片与最终结果，随时一键切回实时桌面画面或手动接管。
- **三层智能路由执行引擎（`mac-agent/go-agent/ai_operator.go`）**
  1. **0ms 本地极速直达**：打开常用 App、浏览器直搜、滚动、返回、刷新、撤销等常用动作零延迟秒执行；
  2. **优先接入本地智能体（谷歌反重力 `agy` CLI）**：查文件、写代码、跑脚本、信息整理等复杂任务自动派给 Mac 本机智能体执行（支持 `MYREMOTE_AI_WORKDIR` 自定义工作目录，默认 `$HOME`），并实时流式回传思考与执行结果；
  3. **GUI 视觉代理兜底**：支持兼容 OpenAI 接口的视觉大模型（配置 `MYREMOTE_AI_API_KEY`），基于聚焦窗口截图自动完成点击、安全中文输入与快捷键操作，并内置防回声与高风险确认护栏。
- **纯原生 SwiftUI + WebRTC + Metal iOS 客户端（`ios-app/`）**
  告别 WebView 卡顿，采用 `RTCMTLVideoView` 硬件零拷贝渲染、120Hz 惯性滚屏、双指锚点缩放、全屏左边缘右滑返回，以及中英文自动适配显示名（中文系统显示「声控远程」，英文系统显示「MyRemote」）。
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
