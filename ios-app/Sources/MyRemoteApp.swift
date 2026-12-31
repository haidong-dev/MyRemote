import SwiftUI
import UIKit

// MARK: - Orientation Controller (Portrait Home / Auto-Rotate Landscape Mac)

final class OrientationManager {
    static let shared = OrientationManager()
    var mask: UIInterfaceOrientationMask = .portrait

    func setAllowRotation(_ allow: Bool) {
        let target: UIInterfaceOrientationMask = allow ? .allButUpsideDown : .portrait
        guard mask != target else { return }
        mask = target
        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
            if !allow {
                let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: .portrait)
                scene.requestGeometryUpdate(prefs) { _ in }
            }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }

    func toggleManualRotation() {
        mask = .allButUpsideDown
        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
            let currentlyLandscape = scene.interfaceOrientation.isLandscape
            let next: UIInterfaceOrientationMask = currentlyLandscape ? .portrait : .landscapeRight
            let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: next)
            scene.requestGeometryUpdate(prefs) { _ in }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }
}

// MARK: - Tactile Haptics

enum HapticManager {
    static func trigger(_ style: String) {
        DispatchQueue.main.async {
            switch style {
            case "success":
                let gen = UINotificationFeedbackGenerator()
                gen.prepare()
                gen.notificationOccurred(.success)
            case "warning":
                let gen = UINotificationFeedbackGenerator()
                gen.prepare()
                gen.notificationOccurred(.warning)
            case "heavy":
                let gen = UIImpactFeedbackGenerator(style: .heavy)
                gen.prepare()
                gen.impactOccurred()
            case "medium":
                let gen = UIImpactFeedbackGenerator(style: .medium)
                gen.prepare()
                gen.impactOccurred()
            default:
                let gen = UIImpactFeedbackGenerator(style: .light)
                gen.prepare()
                gen.impactOccurred()
            }
        }
    }
}

// MARK: - Shared Design Tokens & Micro Components

enum HubTheme {
    static let canvasLight = Color(red: 250/255, green: 248/255, blue: 244/255)
    static let surfaceLight = Color.white
    static let surfaceElevatedLight = Color(red: 244/255, green: 241/255, blue: 234/255)

    static let canvasDark = Color(red: 30/255, green: 30/255, blue: 46/255)
    static let surfaceDark = Color(red: 24/255, green: 24/255, blue: 37/255)

    static let inkPrimary = Color(red: 15/255, green: 23/255, blue: 42/255)
    static let inkSecondary = Color(red: 100/255, green: 116/255, blue: 139/255)
    static let inkMuted = Color(red: 148/255, green: 163/255, blue: 184/255)
    static let hairlineLight = Color.black.opacity(0.06)
    static let hairlineDark = Color.white.opacity(0.08)

    static let statusOnline = Color(red: 16/255, green: 185/255, blue: 129/255)
    static let statusWarning = Color(red: 245/255, green: 158/255, blue: 11/255)
    static let statusDanger = Color(red: 239/255, green: 68/255, blue: 68/255)

    static let topBarHeight: CGFloat = 50
    static let pagePadding: CGFloat = 16
    static let cardRadius: CGFloat = 18
}

struct HubStatusDot: View {
    let isOnline: Bool
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(isOnline ? HubTheme.statusOnline : HubTheme.statusWarning)
            .frame(width: size, height: size)
    }
}

struct HubTopBarDivider: View {
    var isDark: Bool = false

    var body: some View {
        Rectangle()
            .fill(isDark ? HubTheme.hairlineDark : HubTheme.hairlineLight)
            .frame(height: 0.5)
    }
}

struct HubToastOverlay: View {
    let text: String
    var topPadding: CGFloat = 12

    var body: some View {
        if !text.isEmpty {
            VStack {
                Text(text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9.5)
                    .background(HubTheme.inkPrimary.opacity(0.92), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.1), lineWidth: 0.6))
                    .shadow(color: Color.black.opacity(0.18), radius: 12, y: 5)
                    .padding(.top, topPadding)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .transition(.move(edge: .top).combined(with: .opacity))
            .allowsHitTesting(false)
        }
    }
}

struct HubBrandLogo: View {
    var size: CGFloat = 28

    var body: some View {
        let cornerR = size * 0.225
        Image("BrandIcon")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerR, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                    .stroke(Color.black.opacity(0.08), lineWidth: 0.6)
            )
    }
}

// MARK: - Full-Screen Left-Edge Swipe Back Gesture

private struct EdgeSwipeBackModifier: ViewModifier {
    let label: String
    let action: () -> Void

    @State private var dragX: CGFloat = 0
    @State private var dragY: CGFloat = 0
    @State private var isTracking: Bool = false
    @State private var armed: Bool = false

    private let edgeWidth: CGFloat = 34
    private let threshold: CGFloat = 72

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .leading) {
                if isTracking && dragX > 10 {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .bold))
                        Text(armed ? "松手\(label)" : "右滑\(label)")
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8.5)
                    .background(
                        (armed
                            ? Color(red: 37/255, green: 99/255, blue: 235/255).opacity(0.94)
                            : Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.86)),
                        in: Capsule()
                    )
                    .overlay(Capsule().stroke(Color.white.opacity(0.3), lineWidth: 0.9))
                    .shadow(color: .black.opacity(0.24), radius: 8, y: 3)
                    .offset(x: min(18, -60 + dragX * 0.85))
                    .position(x: 62, y: max(90, dragY))
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .onChanged { val in
                        guard val.startLocation.x <= edgeWidth else {
                            if isTracking { resetState() }
                            return
                        }
                        let dx = val.translation.width
                        let dy = val.translation.height
                        if !isTracking {
                            guard dx > 12, dx > abs(dy) * 1.4 else { return }
                            isTracking = true
                        }
                        dragX = max(0, dx)
                        dragY = val.location.y
                        let nowArmed = dragX >= threshold
                        if nowArmed != armed {
                            armed = nowArmed
                            if nowArmed {
                                HapticManager.trigger("medium")
                            }
                        }
                    }
                    .onEnded { val in
                        guard isTracking else { return }
                        let shouldTrigger = val.translation.width >= threshold || val.predictedEndTranslation.width >= 150
                        resetState()
                        if shouldTrigger {
                            HapticManager.trigger("light")
                            action()
                        }
                    }
            )
    }

    private func resetState() {
        withAnimation(.easeOut(duration: 0.16)) {
            isTracking = false
            dragX = 0
            armed = false
        }
    }
}

extension View {
    func edgeSwipeBack(label: String = "返回", action: @escaping () -> Void) -> some View {
        modifier(EdgeSwipeBackModifier(label: label, action: action))
    }
}

// MARK: - App Delegate & Standalone Entry Point

final class MyRemoteAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationManager.shared.mask
    }
}

@main
struct MyRemoteApp: App {
    @UIApplicationDelegateAdaptor(MyRemoteAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var remoteClient = NativeRemoteClient()

    @AppStorage("myremote_server_url_v1") private var savedServerURL: String = ""
    @State private var showServerSettings: Bool = false
    @State private var showQuickPairSheet: Bool = false
    @State private var isDemoMode: Bool = false

    private var parsedServerURL: URL? {
        let trimmed = savedServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) ? trimmed : "https://\(trimmed)"
        return URL(string: normalized)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if isDemoMode {
                    MyRemoteInteractiveDemoView {
                        isDemoMode = false
                    }
                } else if let url = parsedServerURL {
                    NativeRemoteWorkspace(
                        baseURL: url,
                        client: remoteClient,
                        isPrivacyLockEnabled: false,
                        biometryLabel: "Face ID",
                        onOpenSettings: {
                            showServerSettings = true
                        },
                        onLock: {},
                        onOpenQuickPair: {
                            showQuickPairSheet = true
                        }
                    )
                } else {
                    MyRemoteOnboardingView(
                        initialServerURL: savedServerURL,
                        client: remoteClient,
                        onConfigured: { newURL in
                            savedServerURL = newURL
                        },
                        onEnterDemo: {
                            HapticManager.trigger("light")
                            isDemoMode = true
                        }
                    )
                }
            }
            .preferredColorScheme(remoteClient.isSessionActive ? .dark : .light)
            .sheet(isPresented: $showServerSettings) {
                MyRemoteServerSettingsSheet(
                    serverURL: $savedServerURL,
                    client: remoteClient
                )
            }
            .sheet(isPresented: $showQuickPairSheet) {
                QuickPairMacSheet(client: remoteClient) { newURL in
                    savedServerURL = newURL
                }
            }
            .onOpenURL { url in
                if let payload = ParsedPairingPayload.parse(from: url.absoluteString) {
                    Task {
                        if let connectedURL = await remoteClient.connectSmartPairing(
                            lanURL: payload.lanURL,
                            cloudURL: payload.cloudURL,
                            deviceID: payload.deviceID,
                            password: payload.password
                        ) {
                            savedServerURL = connectedURL.absoluteString
                        }
                    }
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    remoteClient.handleAppDidBecomeActive()
                } else if phase == .background {
                    remoteClient.handleAppDidEnterBackground()
                }
            }
        }
    }
}

// MARK: - First-Launch Self-Hosted Server Onboarding

private struct MyRemoteOnboardingView: View {
    let initialServerURL: String
    @ObservedObject var client: NativeRemoteClient
    let onConfigured: (String) -> Void
    let onEnterDemo: () -> Void

    @State private var urlDraft: String = ""
    @State private var passDraft: String = ""
    @State private var connecting: Bool = false
    @State private var errorMessage: String = ""
    @State private var showQuickPair: Bool = false
    @State private var showSelfHostedForm: Bool = false

    private let accent = Color(red: 10/255, green: 132/255, blue: 255/255)

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: [Color(red: 251/255, green: 250/255, blue: 248/255), Color(red: 242/255, green: 245/255, blue: 251/255)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 9) {
                        HubBrandLogo(size: 32)
                        Text("MyRemote")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(HubTheme.inkPrimary)
                        Text("MIT 开源")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(accent.opacity(0.10), in: Capsule())
                    }
                    .padding(.top, 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("远在千里，")
                            .font(.system(size: 38, weight: .heavy))
                            .foregroundColor(HubTheme.inkPrimary)
                        Text("如在眼前。")
                            .font(.system(size: 38, weight: .heavy))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [accent, Color(red: 124/255, green: 58/255, blue: 237/255), Color(red: 234/255, green: 88/255, blue: 12/255)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                    }

                    Text("在 Mac 或 Windows 打开「MyRemote 被控端」，同 Wi-Fi 下无需配置任何服务器，扫一扫二维码或自动发现即可秒连。")
                        .font(.system(size: 13.5))
                        .foregroundColor(HubTheme.inkSecondary)
                        .lineSpacing(3)

                    // Primary Zero-Friction CTA: QR Scan + LAN Auto-Discovery
                    Button {
                        HapticManager.trigger("medium")
                        showQuickPair = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 19, weight: .bold))
                            Text("扫一扫 / 局域网配对我的电脑")
                                .font(.system(size: 16, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(
                            LinearGradient(
                                colors: [Color(red: 38/255, green: 153/255, blue: 255/255), Color(red: 0/255, green: 85/255, blue: 212/255)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                        )
                        .shadow(color: accent.opacity(0.28), radius: 12, y: 6)
                    }
                    .buttonStyle(.plain)

                    Button {
                        onEnterDemo()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "play.rectangle.fill")
                                .font(.system(size: 13.5))
                            Text("体验交互演示 (无需电脑)")
                                .font(.system(size: 14.5, weight: .semibold))
                        }
                        .foregroundColor(HubTheme.inkPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.black.opacity(0.09), lineWidth: 1))
                    }

                    // Collapsible Self-Hosted Server Login (for advanced / private VPS users)
                    DisclosureGroup(isExpanded: $showSelfHostedForm) {
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("服务器地址")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(HubTheme.inkSecondary)
                                TextField("https://remote.example.com", text: $urlDraft)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                                    .font(.system(size: 15))
                                    .padding(13)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.08), lineWidth: 1))
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                Text("访问密码")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(HubTheme.inkSecondary)
                                SecureField("输入 REMOTE_PASS 密码", text: $passDraft)
                                    .font(.system(size: 15))
                                    .padding(13)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.08), lineWidth: 1))
                            }

                            Button {
                                Task { await connectNow() }
                            } label: {
                                HStack(spacing: 8) {
                                    if connecting {
                                        ProgressView().tint(.white)
                                    }
                                    Text(connecting ? "正在连接…" : "连接自建服务器")
                                        .font(.system(size: 14.5, weight: .semibold))
                                }
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12.5)
                                .background(HubTheme.inkPrimary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .disabled(urlDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passDraft.isEmpty || connecting)

                            if !errorMessage.isEmpty {
                                Text(errorMessage)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(.red)
                            }
                        }
                        .padding(.top, 10)
                    } label: {
                        Text("使用自建服务器登录（极客 / 私有部署）")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(HubTheme.inkSecondary)
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.black.opacity(0.06), lineWidth: 1))

                    Spacer(minLength: 10)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("还没有安装电脑被控端（Mac / Windows）？")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(HubTheme.inkPrimary)
                        Text("前往 GitHub 下载免费的 MyRemote Host 安装包（支持 macOS 公证版与 Windows 10/11），双击打开即可生成配对二维码。")
                            .font(.system(size: 12))
                            .foregroundColor(HubTheme.inkSecondary)
                        HStack(spacing: 16) {
                            if let gh = URL(string: "https://github.com/haidong-dev/MyRemote/releases") {
                                Link("下载电脑被控端 →", destination: gh)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(accent)
                            }
                            if let privacy = URL(string: "https://github.com/haidong-dev/MyRemote/blob/main/PRIVACY.md") {
                                Link("隐私政策", destination: privacy)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(HubTheme.inkSecondary)
                            }
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.black.opacity(0.06), lineWidth: 1))
                }
                .padding(24)
            }
        }
        .sheet(isPresented: $showQuickPair) {
            QuickPairMacSheet(client: client) { newURL in
                onConfigured(newURL)
            }
        }
        .onAppear {
            urlDraft = initialServerURL
        }
    }

    private func connectNow() async {
        let trimmed = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) ? trimmed : "https://\(trimmed)"
        guard let parsed = URL(string: normalized), parsed.host != nil else {
            errorMessage = "请输入有效的服务器地址，例如 https://remote.example.com"
            return
        }
        errorMessage = ""
        connecting = true
        client.configure(baseURL: parsed)
        let ok = await client.authenticateAndConnect(password: passDraft)
        connecting = false
        if ok {
            HapticManager.trigger("success")
            onConfigured(normalized)
        } else {
            HapticManager.trigger("warning")
            errorMessage = client.authError.isEmpty ? "无法连接服务器，请检查地址与密码" : client.authError
        }
    }
}

// MARK: - Server Settings Sheet

private struct MyRemoteServerSettingsSheet: View {
    @Binding var serverURL: String
    @ObservedObject var client: NativeRemoteClient
    @Environment(\.dismiss) private var dismiss

    @State private var draftURL: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("自建信令服务器") {
                    TextField("https://remote.example.com", text: $draftURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                Section("开源项目") {
                    if let repo = URL(string: "https://github.com/haidong-dev/MyRemote") {
                        Link("GitHub 仓库 (MIT 开源)", destination: repo)
                    }
                    if let privacy = URL(string: "https://github.com/haidong-dev/MyRemote/blob/main/PRIVACY.md") {
                        Link("隐私政策 (Privacy Policy)", destination: privacy)
                    }
                    HStack {
                        Text("渲染与传输")
                        Spacer()
                        Text("Metal + WebRTC P2P")
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("服务器设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let trimmed = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        let normalized = (trimmed.isEmpty || trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"))
                            ? trimmed
                            : "https://\(trimmed)"
                        serverURL = normalized
                        if let parsed = URL(string: normalized), parsed.host != nil {
                            client.configure(baseURL: parsed)
                            client.connectSignaling()
                        }
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                draftURL = serverURL
            }
        }
    }
}

// MARK: - Interactive Demo Workspace (Offline Preview & App Review Sandbox)

private struct MyRemoteInteractiveDemoView: View {
    let onExit: () -> Void

    @State private var demoScale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var demoOffset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var cursorPos: CGPoint = CGPoint(x: 180, y: 240)
    @State private var activeWindow: String = "Terminal"
    @State private var showKeyboardBar: Bool = false
    @State private var draftInput: String = ""
    @State private var terminalLines: [String] = [
        "$ uname -a",
        "Darwin MacBook-Pro.local arm64 · ScreenCaptureKit + H.265",
        "$ myremote status",
        "● P2P Direct (DTLS/SRTP) · 60 FPS · 11ms RTT · Metal Zero-Copy"
    ]
    @State private var toast: String = "演示模式：单指轻点移动光标，双指缩放画面"

    var body: some View {
        ZStack {
            Color(red: 13/255, green: 17/255, blue: 26/255).ignoresSafeArea()

            VStack(spacing: 0) {
                // Top Telemetry Bar
                HStack(spacing: 10) {
                    Button(action: onExit) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .bold))
                            Text("退出演示")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.14), in: Capsule())
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        Circle().fill(HubTheme.statusOnline).frame(width: 7, height: 7)
                        Text("Demo Mac · H.265 60fps · 11ms")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.9))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.10), in: Capsule())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.55))

                // Interactive Simulated macOS Desktop Canvas
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        LinearGradient(
                            colors: [
                                Color(red: 28/255, green: 42/255, blue: 74/255),
                                Color(red: 49/255, green: 36/255, blue: 86/255),
                                Color(red: 20/255, green: 29/255, blue: 52/255)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )

                        // Simulated macOS Menu Bar
                        HStack(spacing: 12) {
                            Image(systemName: "apple.logo").font(.system(size: 11))
                            Text(activeWindow).font(.system(size: 11, weight: .bold))
                            Text("File  Edit  View  Window").font(.system(size: 10.5)).opacity(0.75)
                            Spacer()
                            Text("100%  Wi-Fi  Demo").font(.system(size: 10.5, design: .monospaced)).opacity(0.85)
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 24)
                        .background(Color.black.opacity(0.35))

                        // Simulated macOS Windows
                        VStack(spacing: 14) {
                            // Window 1: Terminal
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 6) {
                                    Circle().fill(Color.red.opacity(0.9)).frame(width: 9, height: 9)
                                    Circle().fill(Color.yellow.opacity(0.9)).frame(width: 9, height: 9)
                                    Circle().fill(Color.green.opacity(0.9)).frame(width: 9, height: 9)
                                    Spacer()
                                    Text("Terminal — zsh (Demo)")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(.white.opacity(0.75))
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.08))

                                VStack(alignment: .leading, spacing: 5) {
                                    ForEach(terminalLines.indices, id: \.self) { idx in
                                        Text(terminalLines[idx])
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(terminalLines[idx].hasPrefix("$") ? Color.cyan : Color.green.opacity(0.92))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(12)
                            }
                            .background(Color(red: 18/255, green: 22/255, blue: 32/255).opacity(0.94), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(activeWindow == "Terminal" ? Color.blue.opacity(0.75) : Color.white.opacity(0.14), lineWidth: 1.2))
                            .onTapGesture {
                                activeWindow = "Terminal"
                                HapticManager.trigger("light")
                                showToast("已聚焦 Terminal 窗口")
                            }

                            // Window 2: Notes / Clipboard Demo
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Circle().fill(Color.red.opacity(0.9)).frame(width: 9, height: 9)
                                    Circle().fill(Color.yellow.opacity(0.9)).frame(width: 9, height: 9)
                                    Circle().fill(Color.green.opacity(0.9)).frame(width: 9, height: 9)
                                    Spacer()
                                    Text("Notes — MyRemote Architecture")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(HubTheme.inkSecondary)
                                    Spacer()
                                }
                                Text("• ScreenCaptureKit + VideoToolbox H.265\n• Native Metal Zero-Copy Rendering\n• Native Portrait Slice Mode (≥1440px)\n• Bidirectional Clipboard & File Transfer")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(HubTheme.inkPrimary)
                                    .lineSpacing(3)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white.opacity(0.95), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(activeWindow == "Notes" ? Color.blue : Color.black.opacity(0.1), lineWidth: 1.2))
                            .onTapGesture {
                                activeWindow = "Notes"
                                HapticManager.trigger("light")
                                showToast("已聚焦 Notes 窗口")
                            }
                        }
                        .padding(.top, 42)
                        .padding(.horizontal, 16)

                        // Simulated macOS Cursor
                        Image(systemName: "cursorarrow")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                            .position(cursorPos)
                            .allowsHitTesting(false)
                    }
                    .scaleEffect(demoScale)
                    .offset(demoOffset)
                    .clipped()
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture()
                            .onEnded { val in
                                cursorPos = val.location
                                HapticManager.trigger("light")
                            }
                    )
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { val in
                                demoScale = min(2.5, max(1.0, lastScale * val))
                            }
                            .onEnded { _ in
                                lastScale = demoScale
                                if demoScale <= 1.02 {
                                    withAnimation(.spring()) {
                                        demoScale = 1.0
                                        demoOffset = .zero
                                    }
                                    lastScale = 1.0
                                    lastOffset = .zero
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { val in
                                if demoScale > 1.02 {
                                    demoOffset = CGSize(
                                        width: lastOffset.width + val.translation.width,
                                        height: lastOffset.height + val.translation.height
                                    )
                                } else {
                                    cursorPos = val.location
                                }
                            }
                            .onEnded { _ in
                                lastOffset = demoOffset
                            }
                    )
                    .onAppear {
                        cursorPos = CGPoint(x: geo.size.width * 0.55, y: geo.size.height * 0.42)
                    }
                }

                // Optional Quick Keyboard Bar
                if showKeyboardBar {
                    HStack(spacing: 8) {
                        TextField("输入命令发送到演示终端…", text: $draftInput)
                            .textFieldStyle(.roundedBorder)
                            .submitLabel(.send)
                            .onSubmit { sendDemoCommand() }
                        Button("发送") { sendDemoCommand() }
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(red: 22/255, green: 26/255, blue: 38/255))
                }

                // Bottom 4-Button Floating Dock (Matches Real Workspace)
                HStack(spacing: 14) {
                    demoDockButton(icon: "keyboard", label: "键盘", active: showKeyboardBar) {
                        withAnimation(.easeInOut(duration: 0.18)) { showKeyboardBar.toggle() }
                    }
                    demoDockButton(icon: "doc.on.clipboard", label: "剪贴板", active: false) {
                        UIPasteboard.general.string = "MyRemote Demo Clipboard Synced"
                        HapticManager.trigger("success")
                        showToast("已模拟同步 Mac 剪贴板到本机")
                    }
                    demoDockButton(icon: "arrow.up.left.and.arrow.down.right", label: "重置缩放", active: false) {
                        withAnimation(.spring()) {
                            demoScale = 1.0
                            demoOffset = .zero
                            lastScale = 1.0
                            lastOffset = .zero
                        }
                        showToast("画面已重置为 100%")
                    }
                    demoDockButton(icon: "server.rack", label: "连真机", active: false) {
                        onExit()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.75))
            }

            HubToastOverlay(text: toast, topPadding: 58)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
                if toast.hasPrefix("演示模式") { toast = "" }
            }
        }
    }

    private func demoDockButton(icon: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundColor(active ? .cyan : .white.opacity(0.9))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(active ? Color.white.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func sendDemoCommand() {
        let cmd = draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        terminalLines.append("$ \(cmd)")
        terminalLines.append("✓ Executed in Demo Sandbox (\(activeWindow))")
        if terminalLines.count > 8 {
            terminalLines.removeFirst(terminalLines.count - 8)
        }
        draftInput = ""
        HapticManager.trigger("success")
        showToast("已发送指令：\(cmd)")
    }

    private func showToast(_ msg: String) {
        withAnimation(.easeInOut(duration: 0.18)) { toast = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toast == msg {
                withAnimation(.easeInOut(duration: 0.2)) { toast = "" }
            }
        }
    }
}
