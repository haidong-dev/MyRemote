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

    private var parsedServerURL: URL? {
        let trimmed = savedServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) ? trimmed : "https://\(trimmed)"
        return URL(string: normalized)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let url = parsedServerURL {
                    NativeRemoteWorkspace(
                        baseURL: url,
                        client: remoteClient,
                        onOpenServerSettings: {
                            showServerSettings = true
                        }
                    )
                } else {
                    MyRemoteOnboardingView(
                        initialServerURL: savedServerURL,
                        client: remoteClient
                    ) { newURL in
                        savedServerURL = newURL
                    }
                }
            }
            .preferredColorScheme(.light)
            .sheet(isPresented: $showServerSettings) {
                MyRemoteServerSettingsSheet(
                    serverURL: $savedServerURL,
                    client: remoteClient
                )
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

    @State private var urlDraft: String = ""
    @State private var passDraft: String = ""
    @State private var connecting: Bool = false
    @State private var errorMessage: String = ""

    private let accent = Color(red: 37/255, green: 99/255, blue: 235/255)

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
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(HubTheme.inkPrimary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        Text("MyRemote")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(HubTheme.inkPrimary)
                        Text("MIT Open Source")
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

                    Text("输入你自建的 MyRemote 信令服务器地址与访问密码，验证一次即安全保存在系统钥匙串。")
                        .font(.system(size: 13.5))
                        .foregroundColor(HubTheme.inkSecondary)
                        .lineSpacing(3)

                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("服务器地址")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(HubTheme.inkSecondary)
                            TextField("https://remote.example.com", text: $urlDraft)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .font(.system(size: 15.5))
                                .padding(14)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.black.opacity(0.08), lineWidth: 1))
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("访问密码")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(HubTheme.inkSecondary)
                            SecureField("输入 REMOTE_PASS 密码", text: $passDraft)
                                .font(.system(size: 15.5))
                                .padding(14)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.black.opacity(0.08), lineWidth: 1))
                        }
                    }

                    Button {
                        Task { await connectNow() }
                    } label: {
                        HStack(spacing: 8) {
                            if connecting {
                                ProgressView().tint(.white)
                            }
                            Text(connecting ? "正在连接…" : "连接我的服务器")
                                .font(.system(size: 15.5, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14.5)
                        .background(accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .disabled(urlDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passDraft.isEmpty || connecting)
                    .opacity((urlDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passDraft.isEmpty) ? 0.55 : 1)

                    if !errorMessage.isEmpty {
                        Text(errorMessage)
                            .font(.system(size: 12.5))
                            .foregroundColor(.red)
                    }

                    Spacer(minLength: 24)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("还没有部署服务端？")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(HubTheme.inkPrimary)
                        Text("在 GitHub 仓库查看 3 分钟 Docker + Go 自建部署教程（完全开源 · 无广告 · 不限速）。")
                            .font(.system(size: 12))
                            .foregroundColor(HubTheme.inkSecondary)
                        if let gh = URL(string: "https://github.com/haidong-dev/MyRemote") {
                            Link("github.com/haidong-dev/MyRemote →", destination: gh)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(accent)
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
