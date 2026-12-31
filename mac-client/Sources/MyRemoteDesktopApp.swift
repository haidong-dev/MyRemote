import SwiftUI
import AppKit

@main
struct MyRemoteDesktopApp: App {
    @StateObject private var client = MacRemoteClient()

    var body: some Scene {
        WindowGroup {
            RootContentView(client: client)
                .frame(minWidth: 1020, minHeight: 680)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

private enum LightTheme {
    static let pageBg = Color(red: 0.982, green: 0.986, blue: 0.994)
    static let cardBg = Color.white
    static let subtleBg = Color(red: 0.945, green: 0.955, blue: 0.972)
    static let border = Color.black.opacity(0.075)
    static let borderHover = Color(red: 0.0, green: 0.478, blue: 1.0).opacity(0.32)
    static let textPrimary = Color(red: 0.08, green: 0.095, blue: 0.13)
    static let textSecondary = Color(red: 0.35, green: 0.39, blue: 0.46)
    static let textMuted = Color(red: 0.52, green: 0.56, blue: 0.63)
    static let accentBlue = Color(red: 0.0, green: 0.478, blue: 1.0)
    static let accentCyan = Color(red: 0.0, green: 0.64, blue: 0.85)
}

struct RootContentView: View {
    @ObservedObject var client: MacRemoteClient
    @State private var isDemoMode: Bool = false

    var body: some View {
        ZStack {
            if isDemoMode {
                Color(red: 0.043, green: 0.055, blue: 0.082).ignoresSafeArea()
                MacInteractiveDemoView {
                    isDemoMode = false
                }
                .preferredColorScheme(.dark)
            } else if client.isInSession {
                Color(red: 0.043, green: 0.055, blue: 0.082).ignoresSafeArea()
                RemoteSessionView(client: client)
                    .preferredColorScheme(.dark)
            } else {
                ZStack {
                    LightTheme.pageBg
                    RadialGradient(
                        colors: [LightTheme.accentBlue.opacity(0.065), LightTheme.accentCyan.opacity(0.025), Color.clear],
                        center: .topLeading,
                        startRadius: 30,
                        endRadius: 680
                    )
                    RadialGradient(
                        colors: [Color.indigo.opacity(0.04), Color.clear],
                        center: .bottomTrailing,
                        startRadius: 20,
                        endRadius: 520
                    )
                }
                .ignoresSafeArea()

                if !client.isAuthenticated {
                    LoginView(client: client) {
                        isDemoMode = true
                    }
                    .preferredColorScheme(.light)
                } else {
                    DeviceLauncherView(client: client)
                        .preferredColorScheme(.light)
                }
            }

            if !client.toastText.isEmpty {
                VStack {
                    Spacer()
                    Text(client.toastText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Color.black.opacity(0.82), in: Capsule())
                        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
                        .padding(.bottom, 28)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: client.toastText)
    }
}

// MARK: - App Icon Helper

private struct AppIconBadge: View {
    let size: CGFloat

    var body: some View {
        Group {
            if let img = NSApp.applicationIconImage {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: size * 0.55, weight: .light))
                    .foregroundStyle(LinearGradient(colors: [LightTheme.accentCyan, LightTheme.accentBlue], startPoint: .topLeading, endPoint: .bottomTrailing))
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Login View (Clean White)

private struct LoginView: View {
    @ObservedObject var client: MacRemoteClient
    let onEnterDemo: () -> Void

    var body: some View {
        VStack(spacing: 26) {
            Spacer()

            VStack(spacing: 12) {
                AppIconBadge(size: 78)
                    .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
                Text("MyRemote")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(LightTheme.textPrimary)
                Text("远在千里，如在眼前。原生 Metal 低延迟远程桌面")
                    .font(.system(size: 13.5))
                    .foregroundColor(LightTheme.textSecondary)
            }

            VStack(spacing: 12) {
                TextField("局域网或服务器地址（如 192.168.1.50:19765）", text: $client.serverURL)
                    .textFieldStyle(.plain)
                    .foregroundColor(LightTheme.textPrimary)
                    .padding(12)
                    .background(LightTheme.subtleBg, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(LightTheme.border, lineWidth: 1))

                TextField("9 位设备码（扫码/多租户配对必填，自建服可留空）", text: $client.deviceCode)
                    .textFieldStyle(.plain)
                    .foregroundColor(LightTheme.textPrimary)
                    .padding(12)
                    .background(LightTheme.subtleBg, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(LightTheme.border, lineWidth: 1))

                SecureField("配对密码 / 访问密码", text: $client.password)
                    .textFieldStyle(.plain)
                    .foregroundColor(LightTheme.textPrimary)
                    .padding(12)
                    .background(LightTheme.subtleBg, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(LightTheme.border, lineWidth: 1))
                    .onSubmit { Task { await client.login() } }

                if !client.authError.isEmpty {
                    Text(client.authError)
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button {
                    Task { await client.login() }
                } label: {
                    HStack(spacing: 8) {
                        if client.isLoggingIn {
                            ProgressView().controlSize(.small)
                        }
                        Text(client.isLoggingIn ? "连接中..." : "进入工作台")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(
                        LinearGradient(colors: [LightTheme.accentBlue, Color(red: 0.0, green: 0.40, blue: 0.90)], startPoint: .leading, endPoint: .trailing),
                        in: RoundedRectangle(cornerRadius: 10)
                    )
                    .foregroundColor(.white)
                }
                .buttonStyle(.plain)
                .disabled(client.isLoggingIn)

                Button {
                    onEnterDemo()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: 12.5))
                        Text("体验交互演示 (无需服务器)")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9.5)
                    .background(LightTheme.subtleBg, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(LightTheme.border, lineWidth: 1))
                    .foregroundColor(LightTheme.textPrimary)
                }
                .buttonStyle(.plain)
            }
            .padding(22)
            .frame(width: 360)
            .background(LightTheme.cardBg, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(LightTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.055), radius: 18, y: 6)

            Spacer()

            HStack(spacing: 14) {
                Text("MyRemote · MIT 开源 · P2P 端到端加密 · 零广告")
                    .font(.system(size: 11.5))
                    .foregroundColor(LightTheme.textMuted)
                if let dl = URL(string: "https://github.com/haidong-dev/MyRemote/releases") {
                    Link("下载 Mac/Win 被控端", destination: dl)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(LightTheme.accentBlue)
                }
                if let pv = URL(string: "https://github.com/haidong-dev/MyRemote/blob/main/PRIVACY.md") {
                    Link("隐私政策", destination: pv)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(LightTheme.textSecondary)
                }
            }
            .padding(.bottom, 22)
        }
    }
}

// MARK: - App Store-Ready White Home / Device Launcher View

private struct DeviceLauncherView: View {
    @ObservedObject var client: MacRemoteClient
    @State private var showAboutSheet = false

    var body: some View {
        VStack(spacing: 0) {
            // Top Navigation Bar
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    AppIconBadge(size: 28)
                    Text("MyRemote")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundColor(LightTheme.textPrimary)
                    Text("v1.0")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(LightTheme.accentBlue)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(LightTheme.accentBlue.opacity(0.10), in: Capsule())
                }

                Spacer()

                HStack(spacing: 6) {
                    Circle()
                        .fill(client.wsOnline ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(client.wsOnline ? "信令已在线" : "重连信令中...")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(LightTheme.textSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(LightTheme.cardBg, in: Capsule())
                .overlay(Capsule().stroke(LightTheme.border, lineWidth: 1))

                Button("关于与开发者") { showAboutSheet = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(LightTheme.textPrimary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(LightTheme.cardBg, in: Capsule())
                    .overlay(Capsule().stroke(LightTheme.border, lineWidth: 1))

                Button("退出登录") { client.logout() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(LightTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(LightTheme.subtleBg, in: Capsule())
            }
            .padding(.horizontal, 32)
            .padding(.top, 26)
            .padding(.bottom, 14)

            Divider().background(LightTheme.border)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 28) {
                    // 1. Signature Two-Column Split Hero
                    HStack(alignment: .top, spacing: 32) {
                        // Left: Product Hero & Stats
                        VStack(alignment: .leading, spacing: 16) {
                            Text("原生 METAL 远程桌面 · PRIVATE REMOTE DESKTOP")
                                .font(.system(size: 11, weight: .semibold))
                                .tracking(1.1)
                                .foregroundColor(LightTheme.accentBlue)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("远在千里，")
                                    .font(.system(size: 40, weight: .bold, design: .rounded))
                                    .foregroundColor(LightTheme.textPrimary)
                                Text("如在眼前。")
                                    .font(.system(size: 40, weight: .bold, design: .rounded))
                                    .foregroundStyle(
                                        LinearGradient(
                                            colors: [LightTheme.accentBlue, LightTheme.accentCyan],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                            }

                            Text("无论身在何处，主力 Mac 始终在手边。\n点对点加密直连，原生 Metal 零拷贝渲染，画面、声音、触控板手势与剪贴板，如同坐在那台 Mac 前。")
                                .font(.system(size: 14))
                                .lineSpacing(5)
                                .foregroundColor(LightTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 24) {
                                heroStat(value: "60", unit: "fps", label: "丝滑画面")
                                heroStat(value: "H.265", unit: "", label: "硬件编解码")
                                heroStat(value: "Metal", unit: "", label: "零拷贝渲染")
                                heroStat(value: "P2P", unit: "", label: "端到端加密")
                            }
                            .padding(.top, 8)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        // Right: Online Devices Card
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("在线设备")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(LightTheme.textPrimary)
                                Spacer()
                                Text("\(client.devices.count) 台在线")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(client.devices.isEmpty ? LightTheme.textMuted : Color(red: 0.08, green: 0.58, blue: 0.28))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3)
                                    .background((client.devices.isEmpty ? Color.gray : Color.green).opacity(0.12), in: Capsule())
                            }

                            if client.devices.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: "laptopcomputer.slash")
                                        .font(.system(size: 30))
                                        .foregroundColor(LightTheme.textMuted.opacity(0.55))
                                    Text("暂无在线 Mac 设备")
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundColor(LightTheme.textSecondary)
                                    Text("请在被控端启动 MyRemoteAgent")
                                        .font(.system(size: 12))
                                        .foregroundColor(LightTheme.textMuted)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 44)
                            } else {
                                VStack(spacing: 10) {
                                    ForEach(client.devices) { dev in
                                        DeviceCard(device: dev) {
                                            client.connectToDevice(dev)
                                        }
                                    }
                                }
                            }

                            Divider().background(LightTheme.border)

                            HStack(spacing: 12) {
                                shortcutChip("⌘V", "剪贴板秒同步")
                                shortcutChip("三指滑动", "切屏/多桌面")
                                shortcutChip("拖拽", "文件直达")
                            }
                        }
                        .padding(20)
                        .frame(width: 410)
                        .background(LightTheme.cardBg, in: RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(LightTheme.border, lineWidth: 1))
                        .shadow(color: .black.opacity(0.05), radius: 16, y: 5)
                    }

                    // 2. Core Product Pillars
                    VStack(alignment: .leading, spacing: 14) {
                        Text("为什么选择 MyRemote")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(LightTheme.textPrimary)

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                            featureCard(
                                icon: "bolt.horizontal.fill",
                                tint: LightTheme.accentBlue,
                                title: "原生 Metal 零拷贝 + 弱网自适应",
                                desc: "绕开浏览器缓冲层，H.265/HEVC 硬件直解；弱信号时自动触发 RTT 延迟预警与无黑屏分辨率降档，流畅不发飘。"
                            )
                            featureCard(
                                icon: "rectangle.on.rectangle.angled",
                                tint: LightTheme.accentCyan,
                                title: "多屏与多桌面，原生触控板手感",
                                desc: "支持三指左右滑切换多桌面与外接物理屏幕、三指上滑呼出调度中心，双屏边缘推边即可跨屏，如在本机。"
                            )
                            featureCard(
                                icon: "doc.on.clipboard.fill",
                                tint: Color(red: 0.06, green: 0.62, blue: 0.44),
                                title: "跨设备剪贴板 0 延迟双向同步",
                                desc: "自动感知苹果通用剪贴板与本机复制内容，手机复制、电脑粘贴，文字与图片静默直达，告别弹窗与超时。"
                            )
                            featureCard(
                                icon: "lock.shield.fill",
                                tint: Color(red: 0.34, green: 0.32, blue: 0.86),
                                title: "端到端加密 · 零广告零套路",
                                desc: "全链路 WebRTC DTLS/SRTP 端到端加密，默认 P2P 点对点直连；不限速、无广告、不留存画面，你的桌面只属于你。"
                            )
                        }
                    }

                    // 3. Developer & Release Statement Card
                    HStack(alignment: .center, spacing: 20) {
                        ZStack {
                            Circle()
                                .fill(LinearGradient(colors: [LightTheme.accentBlue.opacity(0.14), LightTheme.accentCyan.opacity(0.16)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 52, height: 52)
                            Text("海")
                                .font(.system(size: 22, weight: .bold, design: .rounded))
                                .foregroundColor(LightTheme.accentBlue)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text("开发者寄语 · 海东")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(LightTheme.textPrimary)
                                Text("独立开发 · macOS / iOS 原生打造")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(LightTheme.textSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(LightTheme.subtleBg, in: Capsule())
                            }
                            Text("最初为了让自己无论在公司、家里还是路上，都能像坐在工位前一样流畅操控主力 Mac 而独立打磨。拒绝臃肿弹窗与限速套路，坚持用原生 Metal、硬件编解码与极简交互，把每一毫秒延迟都压到极致。")
                                .font(.system(size: 12.5))
                                .lineSpacing(4)
                                .foregroundColor(LightTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)

                        VStack(alignment: .trailing, spacing: 6) {
                            Text("MyRemote Desktop")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(LightTheme.textPrimary)
                            Text("v1.0.0 · Universal (Apple Silicon + Intel)")
                                .font(.system(size: 11))
                                .foregroundColor(LightTheme.textMuted)
                            Button("GitHub 开源仓库") {
                                if let url = URL(string: "https://github.com/haidong-dev/MyRemote") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(LightTheme.accentBlue)
                        }
                    }
                    .padding(20)
                    .background(LightTheme.cardBg, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(LightTheme.border, lineWidth: 1))
                    .shadow(color: .black.opacity(0.035), radius: 12, y: 4)

                    // Bottom Copyright Line
                    HStack {
                        Text("MyRemote · 你的桌面只属于你")
                        Spacer()
                        Text("© 2026 MyRemote Contributors · MIT Open Source · 无追踪 · 无广告")
                    }
                    .font(.system(size: 11.5))
                    .foregroundColor(LightTheme.textMuted)
                    .padding(.bottom, 8)
                }
                .padding(.horizontal, 36)
                .padding(.vertical, 28)
            }
        }
        .sheet(isPresented: $showAboutSheet) {
            AboutDeveloperSheet()
        }
    }

    private func heroStat(value: String, unit: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundColor(LightTheme.textPrimary)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(LightTheme.accentBlue)
                }
            }
            Text(label)
                .font(.system(size: 11.5))
                .foregroundColor(LightTheme.textMuted)
        }
    }

    private func shortcutChip(_ key: String, _ desc: String) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundColor(LightTheme.textPrimary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(LightTheme.subtleBg, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(LightTheme.border, lineWidth: 0.8))
            Text(desc)
                .font(.system(size: 11))
                .foregroundColor(LightTheme.textSecondary)
        }
    }

    private func featureCard(icon: String, tint: Color, title: String, desc: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(tint.opacity(0.11))
                    .frame(width: 38, height: 38)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(tint)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(LightTheme.textPrimary)
                Text(desc)
                    .font(.system(size: 12))
                    .lineSpacing(3.5)
                    .foregroundColor(LightTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LightTheme.cardBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(LightTheme.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.035), radius: 10, y: 3)
    }
}

private struct AboutDeveloperSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            AppIconBadge(size: 68)
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
            VStack(spacing: 4) {
                Text("MyRemote Desktop")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundColor(LightTheme.textPrimary)
                Text("版本 1.0.0 · Universal（Apple Silicon & Intel）")
                    .font(.system(size: 12))
                    .foregroundColor(LightTheme.textSecondary)
            }

            Text("由独立开发者海东设计并开发。致力于为 Mac 用户提供零广告、端到端加密、原生 Metal 渲染的超低延迟远程桌面体验，让远程办公如在本机般丝滑自然。")
                .font(.system(size: 13))
                .lineSpacing(4)
                .multilineTextAlignment(.center)
                .foregroundColor(LightTheme.textSecondary)
                .padding(.horizontal, 12)

            VStack(spacing: 8) {
                infoRow("渲染引擎", "Apple Metal 零拷贝 + VideoToolbox H.265/H.264")
                infoRow("传输安全", "WebRTC DTLS/SRTP 端到端加密 · 优先 P2P 直连")
                infoRow("开源仓库", "github.com/haidong-dev/MyRemote (MIT)")
            }
            .padding(14)
            .background(LightTheme.subtleBg, in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 12) {
                Button("打开 GitHub") {
                    if let url = URL(string: "https://github.com/haidong-dev/MyRemote") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)

                Button("关闭") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(26)
        .frame(width: 420)
        .background(Color.white)
        .preferredColorScheme(.light)
    }

    private func infoRow(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.system(size: 12)).foregroundColor(LightTheme.textSecondary)
            Spacer()
            Text(v).font(.system(size: 12, weight: .medium)).foregroundColor(LightTheme.textPrimary)
        }
    }
}

private struct DeviceCard: View {
    let device: DesktopRemoteDevice
    let onConnect: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: onConnect) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(LightTheme.accentBlue.opacity(0.10))
                        .frame(width: 44, height: 44)
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 19))
                        .foregroundColor(LightTheme.accentBlue)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(device.displayName)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(LightTheme.textPrimary)
                    Text(device.metaText)
                        .font(.system(size: 11.5))
                        .foregroundColor(LightTheme.textSecondary)
                        .lineLimit(1)
                }

                Spacer()

                Text("连接")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(LightTheme.accentBlue, in: Capsule())
            }
            .padding(14)
            .background(hovered ? LightTheme.subtleBg : LightTheme.pageBg, in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(hovered ? LightTheme.borderHover : LightTheme.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct RemoteSessionView: View {
    @ObservedObject var client: MacRemoteClient
    @ObservedObject private var multiWin = MultiMonitorWindowManager.shared
    @State private var showHUD = true
    @State private var showDrawer = false
    @State private var unlockPwd = ""

    var body: some View {
        ZStack(alignment: .top) {
            RemoteMetalCanvasView(client: client, onTopEdgeHover: {
                if !showHUD {
                    withAnimation(.easeOut(duration: 0.16)) { showHUD = true }
                }
            })
            .ignoresSafeArea()

            if showHUD {
                HStack(spacing: 10) {
                    Circle()
                        .fill(client.pairType == "p2p" ? Color.green : (client.pairType == "relay" ? Color.orange : Color.gray))
                        .frame(width: 7, height: 7)
                    Text(client.connectionStateText)
                        .font(.system(size: 12, weight: .semibold))
                    Text("\(client.rttMs) ms · \(client.fps) fps · \(client.mbps)M")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundColor(.white.opacity(0.75))

                    if client.displays.count > 1 {
                        Divider().frame(height: 12)
                        HStack(spacing: 4) {
                            ForEach(client.displays) { d in
                                Button(d.label) {
                                    client.switchDisplay(id: d.id)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: d.active ? .semibold : .regular))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(d.active ? Color.blue : Color.white.opacity(0.08), in: Capsule())
                            }
                            Button(multiWin.hasOpenWindows ? "关闭副窗" : "分屏多窗") {
                                multiWin.toggleSecondaryWindows(primary: client)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                multiWin.hasOpenWindows
                                    ? Color.orange.opacity(0.85)
                                    : Color.purple.opacity(0.75),
                                in: Capsule()
                            )
                        }
                    }

                    Divider().frame(height: 12)

                    Button("全屏") {
                        NSApp.keyWindow?.toggleFullScreen(nil)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))

                    Button("抽屉") {
                        withAnimation(.easeInOut(duration: 0.18)) { showDrawer.toggle() }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))

                    Button("断开") {
                        MultiMonitorWindowManager.shared.closeAll()
                        client.disconnectRemote(manual: true)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.red.opacity(0.9))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                .padding(.top, 10)
                .onHover { hovering in
                    if !hovering && !showDrawer {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                            withAnimation(.easeOut(duration: 0.25)) { showHUD = false }
                        }
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            if client.isReconnecting || client.isConnectionFailed {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(client.connectionStateText)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                    HStack(spacing: 10) {
                        Button("立即重连") {
                            client.reconnectCurrentDevice()
                        }
                        .buttonStyle(.borderedProminent)
                        Button("返回设备列表") {
                            client.disconnectRemote(manual: true)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.16), lineWidth: 1))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if client.isScreenLocked {
                VStack(spacing: 14) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 28))
                        .foregroundColor(.cyan)
                    Text("远程 Mac 已锁屏")
                        .font(.system(size: 16, weight: .semibold))
                    SecureField("输入 Mac 登录密码解锁", text: $unlockPwd)
                        .textFieldStyle(.plain)
                        .padding(10)
                        .frame(width: 240)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .onSubmit {
                            client.sendUnlockPassword(unlockPwd)
                            unlockPwd = ""
                        }
                    Button("解锁") {
                        client.sendUnlockPassword(unlockPwd)
                        unlockPwd = ""
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if showDrawer {
                HStack {
                    Spacer()
                    VStack(alignment: .leading, spacing: 18) {
                        HStack {
                            Text("控制抽屉")
                                .font(.system(size: 15, weight: .bold))
                            Spacer()
                            Button("✕") {
                                withAnimation(.easeInOut(duration: 0.18)) { showDrawer = false }
                            }
                            .buttonStyle(.plain)
                        }

                        if client.displays.count > 1 {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("远程多屏（⌃⌥1~4 直达 · ⌃⌥←→ / 贴边切屏）").font(.system(size: 12)).foregroundColor(.white.opacity(0.55))
                                HStack(spacing: 8) {
                                    ForEach(client.displays) { d in
                                        drawerChip(d.label, active: d.active) { client.switchDisplay(id: d.id) }
                                    }
                                }
                                drawerAction(multiWin.hasOpenWindows ? "关闭所有分屏副窗" : "开启分屏多窗（1:1 同步显示所有远程屏）") {
                                    multiWin.toggleSecondaryWindows(primary: client)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("多桌面 / 调度中心（三指左右/上滑 · ⌃← ⌃→ ⌃↑）").font(.system(size: 12)).foregroundColor(.white.opacity(0.55))
                            HStack(spacing: 8) {
                                drawerAction("← 左桌面") { client.switchSpaceLeft() }
                                drawerAction("调度中心") { client.triggerMissionControl() }
                                drawerAction("右桌面 →") { client.switchSpaceRight() }
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("画质偏好").font(.system(size: 12)).foregroundColor(.white.opacity(0.55))
                            HStack(spacing: 8) {
                                drawerChip("流畅 4M", active: client.selectedQuality == "low") { client.setQualityPreset("low") }
                                drawerChip("均衡 16M", active: client.selectedQuality == "balanced") { client.setQualityPreset("balanced") }
                                drawerChip("原画 24M", active: client.selectedQuality == "ultra") { client.setQualityPreset("ultra") }
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("远程光标").font(.system(size: 12)).foregroundColor(.white.opacity(0.55))
                            HStack(spacing: 8) {
                                drawerChip("隐藏（0延迟）", active: client.hideRemoteCursor) { client.setHideRemoteCursor(true) }
                                drawerChip("显示远程光标", active: !client.hideRemoteCursor) { client.setHideRemoteCursor(false) }
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("剪贴板（已开启双向自动同步）").font(.system(size: 12)).foregroundColor(.white.opacity(0.55))
                            HStack(spacing: 8) {
                                drawerAction("推送本机剪贴板") { client.syncLocalClipboardIfChanged(force: true) }
                                drawerAction("拉取远程剪贴板") { client.pullRemoteClipboard() }
                            }
                        }

                        drawerAction("强制刷新画面（IDR）") { client.requestKeyframe() }

                        Spacer()
                        Text("提示：⌘⇧Q 退出本软件，其他快捷键直通远程 Mac")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.4))
                    }
                    .padding(20)
                    .frame(width: 280)
                    .background(.ultraThinMaterial)
                    .overlay(Rectangle().frame(width: 1).foregroundColor(Color.white.opacity(0.1)), alignment: .leading)
                }
                .transition(.move(edge: .trailing))
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                if !showDrawer {
                    withAnimation(.easeOut(duration: 0.25)) { showHUD = false }
                }
            }
        }
    }

    private func drawerChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: active ? .semibold : .regular))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(active ? Color.blue : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func drawerAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Interactive Demo View (Offline Preview & Mac App Store Review Sandbox)

private struct MacInteractiveDemoView: View {
    let onExit: () -> Void

    @State private var activeWindow: String = "Terminal"
    @State private var commandInput: String = ""
    @State private var terminalLines: [String] = [
        "$ uname -a",
        "Darwin Mac-Studio.local arm64 · ScreenCaptureKit + VideoToolbox H.265",
        "$ myremote status",
        "● P2P Direct (DTLS/SRTP) · 2940x1912 Retina · 60 FPS · 9ms RTT"
    ]
    @State private var statusMessage: String = "演示模式 · 无需自建服务器即可体验 MyRemote 工作台"

    var body: some View {
        VStack(spacing: 0) {
            // Top Session HUD
            HStack(spacing: 14) {
                Button(action: onExit) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                        Text("退出交互演示")
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)

                HStack(spacing: 6) {
                    Circle().fill(Color.green).frame(width: 8, height: 8)
                    Text("Demo MacBook Pro · H.265 · 60 FPS · 9ms · Metal")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(0.9))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.08), in: Capsule())

                Spacer()

                Text(statusMessage)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.75))

                Button("同步演示剪贴板") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("MyRemote macOS Demo Clipboard Synced", forType: .string)
                    statusMessage = "已同步远程剪贴板到本机"
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.blue.opacity(0.85), in: Capsule())
            }
            .padding(.horizontal, 20)
            .padding(.top, 30)
            .padding(.bottom, 12)
            .background(Color.black.opacity(0.5))

            // Simulated Remote macOS Desktop
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.11, green: 0.16, blue: 0.29),
                        Color(red: 0.18, green: 0.14, blue: 0.34),
                        Color(red: 0.08, green: 0.11, blue: 0.20)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                HStack(spacing: 24) {
                    // Simulated Terminal Window
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 7) {
                            Circle().fill(Color.red.opacity(0.9)).frame(width: 10, height: 10)
                            Circle().fill(Color.yellow.opacity(0.9)).frame(width: 10, height: 10)
                            Circle().fill(Color.green.opacity(0.9)).frame(width: 10, height: 10)
                            Spacer()
                            Text("Terminal — zsh (Remote Demo)")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.white.opacity(0.75))
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.07))

                        ScrollView {
                            VStack(alignment: .leading, spacing: 7) {
                                ForEach(terminalLines.indices, id: \.self) { idx in
                                    Text(terminalLines[idx])
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .foregroundColor(terminalLines[idx].hasPrefix("$") ? .cyan : .green.opacity(0.92))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(16)
                        }

                        Divider().background(Color.white.opacity(0.1))

                        HStack(spacing: 8) {
                            Text("$").font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundColor(.cyan)
                            TextField("输入命令体验远程键入…", text: $commandInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundColor(.white)
                                .onSubmit { runDemoCommand() }
                            Button("发送") { runDemoCommand() }
                                .buttonStyle(.plain)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .padding(12)
                        .background(Color.black.opacity(0.25))
                    }
                    .frame(maxWidth: .infinity, maxHeight: 420)
                    .background(Color(red: 0.07, green: 0.09, blue: 0.13).opacity(0.95), in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(activeWindow == "Terminal" ? Color.blue.opacity(0.8) : Color.white.opacity(0.14), lineWidth: 1.5))
                    .onTapGesture { activeWindow = "Terminal"; statusMessage = "已聚焦远程 Terminal 窗口" }

                    // Simulated Specs / Architecture Card
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 7) {
                            Circle().fill(Color.red.opacity(0.9)).frame(width: 10, height: 10)
                            Circle().fill(Color.yellow.opacity(0.9)).frame(width: 10, height: 10)
                            Circle().fill(Color.green.opacity(0.9)).frame(width: 10, height: 10)
                            Spacer()
                            Text("MyRemote Architecture")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(LightTheme.textSecondary)
                            Spacer()
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 10) {
                            demoBullet("ScreenCaptureKit + VideoToolbox H.265/H.264 硬件编码")
                            demoBullet("Apple Metal 零拷贝渲染，2x Retina 原生像素清晰度")
                            demoBullet("WebRTC P2P DTLS/SRTP 端到端加密，无带宽限速")
                            demoBullet("双向剪贴板同步与 SCTP DataChannel 文件传输")
                            demoBullet("完全开源 (MIT)，支持自建信令服务器，零广告")
                        }

                        Spacer()

                        Button("连接我的自建服务器 →") { onExit() }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(LightTheme.accentBlue, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .padding(18)
                    .frame(width: 340, height: 420)
                    .background(Color.white.opacity(0.96), in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(activeWindow == "Notes" ? Color.blue : Color.black.opacity(0.1), lineWidth: 1.5))
                    .onTapGesture { activeWindow = "Notes"; statusMessage = "已聚焦远程介绍窗口" }
                }
                .padding(32)
            }
        }
    }

    private func demoBullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundColor(LightTheme.accentBlue)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(LightTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func runDemoCommand() {
        let cmd = commandInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        terminalLines.append("$ \(cmd)")
        terminalLines.append("✓ Executed in Demo Sandbox")
        commandInput = ""
        statusMessage = "已向演示终端发送：\(cmd)"
    }
}
