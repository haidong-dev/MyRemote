import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 100% Pure Native SwiftUI + WebRTC + Metal Remote Mac Workspace.
/// Zero WKWebView — minimalist pre-connect home + native 4-button remote control dock!
struct NativeRemoteWorkspace: View {
    let baseURL: URL
    @ObservedObject var client: NativeRemoteClient
    var isPrivacyLockEnabled: Bool = false
    var biometryLabel: String = "Face ID"
    var onOpenSettings: () -> Void
    var onLock: () -> Void = {}
    var onOpenQuickPair: (() -> Void)? = nil

    @State private var keyboardOpen: Bool = false
    @State private var dockCollapsed: Bool = false
    @State private var showUUSheet: Bool = false
    @State private var showAppsSheet: Bool = false
    @State private var showTipsSheet: Bool = false
    @State private var appSearchText: String = ""
    @State private var showFileImporter: Bool = false
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var shareFileURL: URL? = nil
    @State private var unlockPasswordDraft: String = ""

    private let accent = Color(red: 37/255, green: 99/255, blue: 235/255)

    var body: some View {
        ZStack {
            if client.needsAuth {
                remoteAuthGate
            } else if client.isSessionActive {
                liveRemoteCanvas
            } else {
                remotePreConnectHome
            }

            // Floating Native Toast
            HubToastOverlay(text: client.toastText, topPadding: 52)
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: client.toastText)
        .onAppear {
            client.configure(baseURL: baseURL)
        }
        .onChange(of: baseURL) { newURL in
            client.configure(baseURL: newURL)
        }
        .onChange(of: client.keyboardRequestedToken) { _ in
            if client.isSessionActive && !client.isLocalTakeover {
                keyboardOpen = true
            }
        }
        .onChange(of: client.isSessionActive) { active in
            OrientationManager.shared.setAllowRotation(active && !client.isPortraitMode)
        }
        .onChange(of: client.isPortraitMode) { portrait in
            OrientationManager.shared.setAllowRotation(client.isSessionActive && !portrait)
        }
        .onDisappear {
            OrientationManager.shared.setAllowRotation(false)
        }
        .onChange(of: selectedPhoto) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    await MainActor.run {
                        client.sendImageData(data)
                        selectedPhoto = nil
                    }
                }
            }
        }
        .sheet(isPresented: $showUUSheet) {
            uuControlCenterSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showAppsSheet) {
            NavigationStack {
                ScrollView(showsIndicators: false) {
                    uuAppsTab.padding(16)
                }
                .background(Color(red: 245/255, green: 247/255, blue: 251/255).ignoresSafeArea())
                .navigationTitle("切换应用")
                .navigationBarTitleDisplayMode(.inline)
                .onAppear { appSearchText = "" }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showAppsSheet = false }
                            .fontWeight(.semibold)
                    }
                }
                .edgeSwipeBack(label: "收起") {
                    showAppsSheet = false
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showTipsSheet) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 14) {
                    heroTip(key: "单指滑", text: "上下左右滚动页面内容")
                    heroTip(key: "长按", text: "松手弹出右键菜单，按住拖动即划选复制")
                    heroTip(key: "右滑", text: "从屏幕最左边缘向右滑返回")
                    heroTip(key: "下滑底栏", text: "隐藏底部控制栏，专注全屏")
                    heroTip(key: "长按设备", text: "在首页长按设备卡片可选择横屏原屏连接")
                    Spacer()
                    Text("MyRemote · 开源原生远程桌面")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .padding(20)
                .background(Color(red: 248/255, green: 250/255, blue: 252/255).ignoresSafeArea())
                .navigationTitle("使用技巧")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("好") { showTipsSheet = false }
                            .fontWeight(.semibold)
                    }
                }
            }
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.light)
        }
        .sheet(isPresented: Binding(get: { shareFileURL != nil }, set: { if !$0 { shareFileURL = nil } })) {
            if let url = shareFileURL {
                RemoteFileShareSheet(items: [url])
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                client.sendFile(url: url)
            }
        }
    }

    // MARK: - 1. Pre-Connect Minimalist Home

    private var remotePreConnectHome: some View {
        ZStack {
            HubTheme.canvasLight
                .ignoresSafeArea()

            Circle()
                .fill(accent.opacity(0.09))
                .frame(width: 280, height: 280)
                .blur(radius: 80)
                .offset(x: 120, y: -220)
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 8) {
                    HStack(spacing: 8) {
                        HubBrandLogo(size: 28)
                        Text("MyRemote")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(HubTheme.inkPrimary)
                        HubStatusDot(isOnline: client.signalingConnected)
                    }

                    Spacer()

                    if let onPair = onOpenQuickPair {
                        Button {
                            HapticManager.trigger("light")
                            onPair()
                        } label: {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(accent)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if isPrivacyLockEnabled {
                        Button {
                            HapticManager.trigger("light")
                            onLock()
                        } label: {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(HubTheme.inkSecondary)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Menu {
                        Button {
                            HapticManager.trigger("light")
                            client.connectSignaling()
                        } label: {
                            Label("刷新在线设备", systemImage: "arrow.clockwise")
                        }
                        Button {
                            showTipsSheet = true
                        } label: {
                            Label("使用技巧", systemImage: "sparkles")
                        }
                        Button {
                            onOpenSettings()
                        } label: {
                            Label("服务器设置", systemImage: "server.rack")
                        }
                        Divider()
                        Button(role: .destructive) {
                            client.logout()
                        } label: {
                            Label("退出远程密码", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(HubTheme.inkSecondary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, HubTheme.pagePadding)
                .frame(height: HubTheme.topBarHeight)
                .background(HubTheme.surfaceLight.ignoresSafeArea(edges: .top))
                .overlay(alignment: .bottom) {
                    HubTopBarDivider()
                }

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        // Hero (same slogan as desktop home)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("私有远程桌面 · PRIVATE REMOTE DESKTOP")
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(1.2)
                            .foregroundColor(Color(red: 37/255, green: 99/255, blue: 235/255))
                            .padding(.bottom, 14)
                        Text("远在千里，")
                            .font(.system(size: 42, weight: .heavy))
                            .tracking(-1)
                            .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                        Text("如在眼前。")
                            .font(.system(size: 42, weight: .heavy))
                            .tracking(-1)
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [Color(red: 37/255, green: 99/255, blue: 235/255), Color(red: 124/255, green: 58/255, blue: 237/255), Color(red: 234/255, green: 88/255, blue: 12/255)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                        Text("打开手机，就是你的工位。\n点对点直连，画面、声音、文字与图片，如同坐在那台 Mac 前。")
                            .font(.system(size: 14.5))
                            .lineSpacing(5)
                            .foregroundColor(Color(red: 71/255, green: 85/255, blue: 105/255))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 16)
                        HStack(alignment: .top, spacing: 30) {
                            heroStat(value: "60", unit: "fps", label: "丝滑画面")
                            heroStat(value: "H.265", unit: nil, label: "硬件编码")
                            heroStat(value: "P2P", unit: nil, label: "端到端加密")
                        }
                        .padding(.top, 22)
                    }
                    .padding(.horizontal, 2)
                    .padding(.top, 14)
                    .padding(.bottom, 8)

                    // Direct Floating Device Cards (no redundant outer box!)
                    if client.devices.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "laptopcomputer.slash")
                                .font(.system(size: 26))
                                .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                            Text("暂无在线 Mac 设备")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.black.opacity(0.05), lineWidth: 1))
                        .shadow(color: Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.06), radius: 20, y: 8)
                    } else {
                        VStack(spacing: 12) {
                            ForEach(client.devices) { dev in
                                deviceCard(dev)
                            }
                        }
                    }
                }
                .padding(.horizontal, HubTheme.pagePadding)
                .padding(.top, 16)
                .padding(.bottom, 24)
            }
            .refreshable {
                client.connectSignaling()
            }
            }
        }
    }

    private func heroStat(value: String, unit: String?, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                if let unit {
                    Text(unit)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
                }
            }
            Text(label)
                .font(.system(size: 11.5))
                .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
        }
    }

    private func heroTip(key: String, text: String) -> some View {
        HStack(spacing: 9) {
            Text(key)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.black.opacity(0.12), lineWidth: 1))
            Text(text)
                .font(.system(size: 12.5))
                .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
        }
    }

    private func isHomeDevice(_ dev: RemoteDeviceItem) -> Bool {
        let s = "\(dev.id) \(dev.displayName)".lowercased()
        return s.contains("home") || s.contains("家")
    }

    private func deviceCard(_ dev: RemoteDeviceItem) -> some View {
        let isHome = isHomeDevice(dev)
        let themeColor = isHome ? Color(red: 234/255, green: 88/255, blue: 12/255) : Color(red: 37/255, green: 99/255, blue: 235/255)
        let iconName = isHome ? "house.fill" : "building.2.fill"
        let badgeLabel = isHome ? "家里" : "公司"
        return Button {
            HapticManager.trigger("medium")
            client.startSession(device: dev, portrait: true)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(themeColor)
                        .frame(width: 42, height: 42)
                    Image(systemName: iconName)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.white)
                }
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text(dev.displayName)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                            .lineLimit(1)
                        Text(badgeLabel)
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(themeColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(themeColor.opacity(0.12), in: Capsule())
                    }
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color(red: 22/255, green: 163/255, blue: 74/255))
                            .frame(width: 6, height: 6)
                        Text(dev.statusMetaText)
                            .font(.system(size: 12))
                            .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
            }
            .padding(16)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.black.opacity(0.05), lineWidth: 1))
            .shadow(color: Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.07), radius: 18, y: 8)
        }
        .buttonStyle(CardPressScaleStyle())
        .contextMenu {
            Button {
                HapticManager.trigger("medium")
                client.startSession(device: dev, portrait: true)
            } label: {
                Label("竖屏连接", systemImage: "iphone")
            }
            Button {
                HapticManager.trigger("light")
                client.startSession(device: dev, portrait: false)
            } label: {
                Label("横屏原屏连接", systemImage: "rectangle.landscape")
            }
        }
    }

    // MARK: - 2. Live 100% Pure Native Metal Remote Session + UU 4-Button Dock

    private var liveRemoteCanvas: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Hidden direct native keyboard proxy (LCP-diff zero-duplicate dictation!)
            NativeRemoteKeyboardProxy(client: client, isFocused: $keyboardOpen)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)

            // Real VStack(spacing: 0) guarantees the bottom dock NEVER overlaps the Mac screen or input box by even 1px!
            VStack(spacing: 0) {
                // 1. Full-width 120Hz Metal Video Layer (100% clear top screen, zero floating bars)
                ZStack(alignment: .trailing) {
                    NativeRemoteMetalCanvas(
                        client: client,
                        onRequestKeyboard: {
                            keyboardOpen = true
                        },
                        onEdgeSwipeBack: {
                            keyboardOpen = false
                            showUUSheet = false
                            client.disconnectSession(returnHome: true)
                        }
                    )
                    // Respect top safe area (status bar & Dynamic Island) so Mac menu bar & top buttons are NEVER obscured!
                    // Keep bottom container bounds CONSTANT when keyboard opens/closes (zero downward layout lurch before keyboard rises!).
                    .ignoresSafeArea(.container, edges: dockCollapsed ? .bottom : [])
                    .ignoresSafeArea(.keyboard, edges: .bottom)

                    // Subtle multi-display switcher pill (ONLY shown when remote Mac has 2+ monitors)
                    if client.displays.count > 1 && !client.isLocalTakeover && !keyboardOpen {
                        VStack {
                            HStack(spacing: 3) {
                                ForEach(client.displays) { d in
                                    Button {
                                        HapticManager.trigger("light")
                                        client.switchDisplay(id: d.id)
                                    } label: {
                                        Text(d.isMain ? "主屏" : "屏\(d.index)")
                                            .font(.system(size: 11, weight: d.isActive ? .bold : .medium))
                                            .foregroundColor(d.isActive ? .white : Color.white.opacity(0.75))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(d.isActive ? accent : Color.clear, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(3)
                            .background(Color.black.opacity(0.58), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.7))
                            .padding(.top, 8)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    // Slim right-edge grabber handle when dock is collapsed (never covers bottom-right send buttons!)
                    if !keyboardOpen && !client.isLocalTakeover && dockCollapsed {
                        Button {
                            HapticManager.trigger("light")
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                dockCollapsed = false
                            }
                        } label: {
                            Capsule()
                                .fill(Color(red: 148/255, green: 163/255, blue: 184/255))
                                .frame(width: 5.5, height: 52)
                                .padding(.vertical, 16)
                                .padding(.horizontal, 10)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .gesture(
                            DragGesture(minimumDistance: 10)
                                .onEnded { val in
                                    if val.translation.width < -16 {
                                        HapticManager.trigger("light")
                                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                            dockCollapsed = false
                                        }
                                    }
                                }
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // #4 Mac -> iPhone Live File Sync Progress Pill
                if !client.receivingFileProgressText.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.8)
                            .tint(accent)
                        Text(client.receivingFileProgressText)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.94), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                    .padding(.bottom, 6)
                    .transition(.opacity)
                }

                // #4 Mac -> iPhone Received File / Image Quick Banner (Auto-Clipboard + 1-tap Send to WeChat!)
                if let file = client.incomingRemoteFile {
                    HStack(spacing: 9) {
                        Image(systemName: file.isImage ? "photo.fill" : "doc.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(file.copiedToClipboard ? Color(red: 7/255, green: 193/255, blue: 96/255) : accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(file.name) (\(file.formattedSize))")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                                .lineLimit(1)
                            Text(file.copiedToClipboard
                                ? (file.isImage ? "已存剪贴板 · 可直接去微信粘贴" : "已存剪贴板 · 点右侧发微信")
                                : "已接收 Mac \(file.isImage ? "图片" : "文件")")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(file.copiedToClipboard ? Color(red: 5/255, green: 150/255, blue: 105/255) : .secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Button {
                            client.recopyIncomingFileToPasteboard()
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(Color(red: 51/255, green: 65/255, blue: 85/255))
                                .padding(7)
                                .background(Color.black.opacity(0.06), in: Circle())
                        }
                        if file.isImage {
                            Button("存相册") {
                                client.saveIncomingImageToPhotos()
                            }
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(accent, in: Capsule())
                        }
                        Button("发微信") {
                            shareFileURL = file.url
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color(red: 7/255, green: 193/255, blue: 96/255), in: Capsule())

                        Button {
                            client.incomingRemoteFile = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.secondary)
                                .padding(6)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.black.opacity(0.08), lineWidth: 1))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(red: 15/255, green: 23/255, blue: 42/255))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // 2. Single-Row Solid Charcoal Bottom Dock (stays mounted behind rising keyboard so canvas height NEVER jumps!)
                if !client.isLocalTakeover && !dockCollapsed {
                    uuBottomFourButtonDock
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .padding(.bottom, 4)
                        .background(Color(red: 11/255, green: 17/255, blue: 32/255).ignoresSafeArea(edges: .bottom))
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(Color(red: 51/255, green: 65/255, blue: 85/255))
                                .frame(height: 0.8)
                        }
                        .allowsHitTesting(!keyboardOpen)
                }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)

            // Sleek Connecting Progress Overlay (fades out smoothly on first frame)
            if client.videoSize == .zero && !client.isLocalTakeover {
                connectingOverlay
                    .transition(.opacity)
            }

            // Mac Lock Screen Quick-Unlock Overlay (prevents confusing black screen when Mac is locked!)
            if client.isMacScreenLocked && !client.isLocalTakeover {
                macLockedOverlay
                    .transition(.opacity)
            }

            // Local Takeover / Disconnected Overlay Card
            if client.isLocalTakeover {
                localTakeoverOverlay
            }
        }
        .animation(.easeOut(duration: 0.24), value: client.videoSize == .zero)
    }

    /// Minimalist 3-button solid charcoal dock: 应用 · 键盘 · 抽屉 (swipe down to collapse)
    private var uuBottomFourButtonDock: some View {
        HStack(spacing: 10) {
            dockButton(icon: "square.grid.2x2.fill", title: "应用", tint: Color(red: 56/255, green: 189/255, blue: 248/255)) {
                HapticManager.trigger("light")
                client.refreshApps()
                showAppsSheet = true
            }
            PhotosPicker(selection: $selectedPhoto, matching: .images) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(Color(red: 96/255, green: 165/255, blue: 250/255))
                    .frame(width: 48, height: 44)
                    .background(Color(red: 30/255, green: 41/255, blue: 59/255), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(red: 51/255, green: 65/255, blue: 85/255), lineWidth: 0.8))
            }
            .buttonStyle(CardPressScaleStyle())
            dockButton(
                icon: "slider.horizontal.3",
                title: "抽屉",
                tint: Color(red: 167/255, green: 139/255, blue: 250/255),
                statusDot: client.isConnected ? (client.isRelay ? Color.orange : Color(red: 52/255, green: 211/255, blue: 153/255)) : Color.yellow
            ) {
                HapticManager.trigger("light")
                client.refreshDisplays()
                showUUSheet = true
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 18)
                .onEnded { val in
                    if val.translation.height > 26 && abs(val.translation.height) > abs(val.translation.width) {
                        HapticManager.trigger("light")
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            dockCollapsed = true
                        }
                    }
                }
        )
    }

    private func dockButton(icon: String, title: String, tint: Color, statusDot: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(tint)
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(Color(red: 30/255, green: 41/255, blue: 59/255), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(red: 51/255, green: 65/255, blue: 85/255), lineWidth: 0.8))

                if let dot = statusDot {
                    Circle()
                        .fill(dot)
                        .frame(width: 7, height: 7)
                        .padding(6)
                }
            }
        }
        .buttonStyle(CardPressScaleStyle())
    }

    private func screenModeButton(title: String, icon: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button {
            guard !active else { return }
            HapticManager.trigger("light")
            action()
            showUUSheet = false
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .bold))
            }
            .foregroundColor(active ? .white : Color(red: 15/255, green: 23/255, blue: 42/255))
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(active ? tint : Color(red: 241/255, green: 245/255, blue: 249/255), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. Control Center Style Drawer (桌面极简 · 抽屉丰富)

    private var uuControlCenterSheet: some View {
        let ink = Color(red: 15/255, green: 23/255, blue: 42/255)
        let muted = Color(red: 100/255, green: 116/255, blue: 139/255)
        let surface = Color(red: 245/255, green: 247/255, blue: 250/255)
        let hairline = Color.black.opacity(0.06)

        return NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    // 1. Hero Full-Width Segmented Screen Mode Bar (竖屏 / 横屏)
                    HStack(spacing: 4) {
                        minimalSegment(title: "竖屏", icon: "iphone", active: client.isPortraitMode) {
                            guard !client.isPortraitMode else { return }
                            HapticManager.trigger("light")
                            client.setDisplayMode(portrait: true)
                            showUUSheet = false
                        }
                        minimalSegment(title: "横屏", icon: "rectangle.landscape", active: !client.isPortraitMode) {
                            guard client.isPortraitMode else { return }
                            HapticManager.trigger("light")
                            client.setDisplayMode(portrait: false)
                            showUUSheet = false
                        }
                    }
                    .padding(4)
                    .background(Color(red: 232/255, green: 237/255, blue: 244/255), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    // 2. Three Symmetrical Quick Toggles (identical height, calm monochrome + single accent)
                    HStack(spacing: 10) {
                        minimalQuickTile(
                            icon: "eye.slash.fill",
                            title: "防窥屏",
                            active: client.privacyScreenEnabled,
                            activeFill: ink
                        ) {
                            client.setPrivacyScreen(!client.privacyScreenEnabled)
                        }
                        minimalQuickTile(
                            icon: client.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                            title: "声音",
                            active: client.audioEnabled,
                            activeFill: accent
                        ) {
                            client.setAudioEnabled(!client.audioEnabled)
                        }
                        let isUltra = client.qualityPreset != "low"
                        minimalQuickTile(
                            icon: "sparkles.tv",
                            title: isUltra ? "原画" : "省流",
                            active: isUltra,
                            activeFill: accent
                        ) {
                            if isUltra {
                                client.autoNetworkQuality = false
                                client.setQuality("low")
                            } else {
                                client.autoNetworkQuality = true
                                client.setQuality("ultra")
                            }
                        }
                    }

                    // 3. Single Unified White Settings Card (generous breathing room, crisp hairlines)
                    VStack(spacing: 0) {
                        // Inline Font Size Stepper
                        HStack(spacing: 12) {
                            minimalRowIcon("textformat.size")
                            VStack(alignment: .leading, spacing: 1) {
                                Text("应用字号")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(ink)
                                if client.savedAppZoomSteps != 0 {
                                    Button {
                                        HapticManager.trigger("light")
                                        client.sendAppZoom("reset")
                                    } label: {
                                        Text("\(client.currentFontScaleLabel) · 点击还原")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundColor(accent)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            Spacer()
                            HStack(spacing: 6) {
                                Button {
                                    HapticManager.trigger("light")
                                    client.sendAppZoom("out")
                                } label: {
                                    Text("A-")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(ink)
                                        .frame(width: 44, height: 30)
                                        .background(surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    HapticManager.trigger("light")
                                    client.sendAppZoom("in")
                                } label: {
                                    Text("A+")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(.white)
                                        .frame(width: 44, height: 30)
                                        .background(accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)

                        Divider().padding(.leading, 54)

                        Button {
                            HapticManager.trigger("light")
                            showUUSheet = false
                            client.requestManualKeyboardFocus()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                keyboardOpen = true
                            }
                        } label: {
                            HStack(spacing: 12) {
                                minimalRowIcon("keyboard")
                                Text("呼出键盘")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(ink)
                                Spacer()
                                Text("点输入框已自动弹出")
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, 54)

                        NavigationLink {
                            ScrollView(showsIndicators: false) {
                                drawerFilesPage.padding(16)
                            }
                            .background(surface.ignoresSafeArea())
                            .navigationTitle("文件与图片")
                            .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            minimalNavRow(icon: "photo.on.rectangle.angled", title: "文件与图片", trailing: "互传 / 截图")
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, 54)

                        NavigationLink {
                            ScrollView(showsIndicators: false) {
                                drawerLockPage.padding(16)
                            }
                            .background(surface.ignoresSafeArea())
                            .navigationTitle("解锁与锁屏")
                            .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            minimalNavRow(icon: "lock.open", title: "解锁与锁屏", trailing: client.savedMacUnlockPassword.isEmpty ? "锁屏" : "一键解锁")
                        }
                        .buttonStyle(.plain)

                        if !client.isPortraitMode {
                            Divider().padding(.leading, 54)
                            Button {
                                HapticManager.trigger("light")
                                OrientationManager.shared.toggleManualRotation()
                            } label: {
                                minimalNavRow(icon: "rotate.right", title: "旋转横屏方向", trailing: "横 / 竖", showChevron: false)
                            }
                            .buttonStyle(.plain)
                        }

                        if client.displays.count > 1 {
                            Divider().padding(.leading, 54)
                            NavigationLink {
                                ScrollView(showsIndicators: false) {
                                    uuSection("选择显示器") {
                                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                                            ForEach(client.displays) { d in
                                                uuChoiceButton("\(d.isMain ? "主屏" : "副屏 \(d.index)")", active: d.isActive && !client.isPortraitMode) {
                                                    client.switchDisplay(id: d.id)
                                                    showUUSheet = false
                                                }
                                            }
                                        }
                                    }
                                    .padding(16)
                                }
                                .background(surface.ignoresSafeArea())
                                .navigationTitle("多显示器")
                                .navigationBarTitleDisplayMode(.inline)
                            } label: {
                                minimalNavRow(icon: "display.2", title: "多显示器", trailing: "\(client.displays.count) 块")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(hairline, lineWidth: 1))

                    // 4. Optional Switch Mac Card
                    if client.devices.count > 1 {
                        VStack(spacing: 0) {
                            ForEach(Array(client.devices.enumerated()), id: \.element.id) { idx, dev in
                                let isCurrent = (dev.id == client.activeDevice?.id)
                                let isHome = isHomeDevice(dev)
                                Button {
                                    guard !isCurrent else { return }
                                    HapticManager.trigger("medium")
                                    showUUSheet = false
                                    client.startSession(device: dev, portrait: client.isPortraitMode)
                                } label: {
                                    HStack(spacing: 12) {
                                        minimalRowIcon(isHome ? "house" : "building.2", highlighted: isCurrent)
                                        Text(dev.displayName)
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundColor(ink)
                                        Spacer()
                                        Text(isCurrent ? "当前" : "切换")
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundColor(isCurrent ? muted : accent)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if idx < client.devices.count - 1 {
                                    Divider().padding(.leading, 54)
                                }
                            }
                        }
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(hairline, lineWidth: 1))
                    }

                    // 5. Quiet, Restrained Disconnect Button
                    Button {
                        HapticManager.trigger("medium")
                        showUUSheet = false
                        client.disconnectSession(returnHome: true)
                    } label: {
                        Text("断开连接")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Color(red: 220/255, green: 38/255, blue: 38/255))
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(hairline, lineWidth: 1))
                    }
                    .buttonStyle(CardPressScaleStyle())
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .background(surface.ignoresSafeArea())
            .navigationTitle(client.activeDevice?.displayName ?? "控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(client.isConnected ? (client.isRelay ? Color.orange : Color(red: 16/255, green: 185/255, blue: 129/255)) : Color.yellow)
                            .frame(width: 6.5, height: 6.5)
                        Text(client.rttMs.map { "\($0)ms" } ?? client.connectionStatusText)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundColor(muted)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showUUSheet = false }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(accent)
                }
            }
            .edgeSwipeBack(label: "收起") {
                showUUSheet = false
            }
        }
    }

    private func minimalSegment(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundColor(active ? Color(red: 15/255, green: 23/255, blue: 42/255) : Color(red: 100/255, green: 116/255, blue: 139/255))
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(
                active ? Color.white : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .shadow(color: active ? Color.black.opacity(0.06) : .clear, radius: 4, y: 1)
        }
        .buttonStyle(.plain)
    }

    private func minimalQuickTile(icon: String, title: String, active: Bool, activeFill: Color, action: @escaping () -> Void) -> some View {
        Button {
            HapticManager.trigger("light")
            withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
                action()
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(active ? .white : Color(red: 51/255, green: 65/255, blue: 85/255))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(active ? .white : Color(red: 15/255, green: 23/255, blue: 42/255))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .background(active ? activeFill : Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(active ? Color.clear : Color.black.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(CardPressScaleStyle())
    }

    private func minimalRowIcon(_ systemName: String, highlighted: Bool = false) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(highlighted ? accent.opacity(0.12) : Color(red: 241/255, green: 245/255, blue: 249/255))
                .frame(width: 30, height: 30)
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(highlighted ? accent : Color(red: 51/255, green: 65/255, blue: 85/255))
        }
    }

    private func minimalNavRow(icon: String, title: String, trailing: String, showChevron: Bool = true) -> some View {
        HStack(spacing: 12) {
            minimalRowIcon(icon)
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
            Spacer()
            Text(trailing)
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(red: 203/255, green: 213/255, blue: 225/255))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private func drawerTile(icon: String, title: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button {
            HapticManager.trigger("light")
            withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                action()
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(active ? .white : tint)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(active ? .white : Color(red: 15/255, green: 23/255, blue: 42/255))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 68)
            .background(active ? tint : Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(active ? tint : Color.black.opacity(0.06), lineWidth: 1))
            .shadow(color: active ? tint.opacity(0.28) : .clear, radius: 10, y: 4)
        }
        .buttonStyle(CardPressScaleStyle())
    }

    private func uuMenuRow(icon: String, color: Color, title: String, summary: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(color.opacity(0.14))
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(color)
            }
            Text(title)
                .font(.system(size: 15.5, weight: .medium))
                .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
            Spacer()
            Text(summary)
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 3)
    }

    private var uuAppsTab: some View {
        let query = appSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchedAllApps = query.isEmpty ? [] : client.allApps.filter { $0.name.lowercased().contains(query) }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                uuChoiceButton("🖥️ 桌面", active: false) {
                    client.sendQuickAction("desktop")
                    showAppsSheet = false
                }
                uuChoiceButton("📂 访达", active: false) {
                    client.sendQuickAction("finder")
                    showAppsSheet = false
                }
                uuChoiceButton("🔍 聚焦", active: false) {
                    client.sendQuickAction("spotlight")
                    showAppsSheet = false
                }
                uuChoiceButton("👻 终端", active: false) {
                    client.openApp(path: "/Applications/Ghostty.app", name: "Ghostty")
                    showAppsSheet = false
                }
            }

            // Search box to launch any installed Mac app on demand (no giant clutter list!)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.secondary)
                TextField("搜索打开 Mac 里的其他应用…", text: $appSearchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 14))
                if !appSearchText.isEmpty {
                    Button {
                        appSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.07), lineWidth: 1))

            if !query.isEmpty {
                uuSection("搜索结果 (\(matchedAllApps.count))") {
                    if matchedAllApps.isEmpty {
                        Text("未找到匹配应用")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            ForEach(matchedAllApps.prefix(16)) { app in
                                uuChoiceButton(app.name, active: false) {
                                    if let path = app.path {
                                        client.openApp(path: path, name: app.name)
                                        showAppsSheet = false
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                uuSection("正在运行 (\(client.runningApps.count))") {
                    if client.runningApps.isEmpty {
                        Text("正在读取运行中的应用…")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            ForEach(client.runningApps) { app in
                                uuChoiceButton(app.name, active: app.active) {
                                    if let pid = app.pid {
                                        client.activateApp(pid: pid, name: app.name)
                                        showAppsSheet = false
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var drawerFilesPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            uuSection("发送到 Mac") {
                HStack(spacing: 8) {
                    PhotosPicker(selection: $selectedPhoto, matching: .images) {
                        Text("🖼️ 传照片")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    uuChoiceButton("📁 传文件", active: true) {
                        showUUSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            showFileImporter = true
                        }
                    }
                }
            }

            uuSection("从 Mac 获取") {
                VStack(spacing: 8) {
                    uuChoiceButton("📥 拉取 Mac 刚复制的文件 / 图片", active: false) {
                        client.pullMacFileOrImage()
                        showUUSheet = false
                    }
                    uuChoiceButton("📸 截取当前远程画面存相册", active: false) {
                        client.requestRemoteSnapshot()
                        showUUSheet = false
                    }
                }
            }

            if !client.recentTransfers.isEmpty {
                uuSection("最近已传（Mac 桌面）") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(client.recentTransfers.prefix(4), id: \.self) { name in
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundColor(.green)
                                Text(name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(Color(red: 30/255, green: 41/255, blue: 59/255))
                                    .lineLimit(1)
                                Spacer()
                            }
                        }
                    }
                    .padding(11)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.06), lineWidth: 0.8))
                }
            }
        }
    }

    private var drawerLockPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            uuSection("远程解锁") {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        SecureField("输入 Mac 锁屏密码", text: $unlockPasswordDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.black.opacity(0.08), lineWidth: 0.8))
                        Button("🔓 解锁") {
                            let pwd = unlockPasswordDraft.isEmpty ? client.savedMacUnlockPassword : unlockPasswordDraft
                            guard !pwd.isEmpty else {
                                client.showToast("请先输入 Mac 锁屏密码")
                                return
                            }
                            client.savedMacUnlockPassword = pwd
                            client.unlockMacScreen(password: pwd)
                            showUUSheet = false
                        }
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    if !client.savedMacUnlockPassword.isEmpty {
                        HStack {
                            Text("已记住密码，点「🔓 解锁」一键进桌面")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                            Spacer()
                            Button("清除") {
                                client.savedMacUnlockPassword = ""
                                unlockPasswordDraft = ""
                            }
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.red)
                        }
                    }
                }
            }

            uuSection("远程锁屏") {
                uuChoiceButton("🔒 立即锁定 Mac", active: false) {
                    client.sendQuickAction("lock_screen", label: "已锁定 Mac")
                    showUUSheet = false
                }
            }
        }
    }

    private func uuSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
            content()
        }
    }

    private func uuChoiceButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(active ? accent : Color(red: 30/255, green: 41/255, blue: 59/255))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .padding(.horizontal, 8)
                .background(active ? accent.opacity(0.12) : Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(active ? accent : Color.black.opacity(0.07), lineWidth: active ? 1.2 : 0.8)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Connecting Overlay

    private var connectingOverlay: some View {
        let isHome = client.activeDevice.map { isHomeDevice($0) } ?? false
        let devColor = isHome ? Color(red: 234/255, green: 88/255, blue: 12/255) : accent
        return ZStack {
            Color(red: 11/255, green: 17/255, blue: 32/255).opacity(0.84).ignoresSafeArea()
            VStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(devColor)
                        .frame(width: 56, height: 56)
                        .shadow(color: devColor.opacity(0.45), radius: 14, y: 6)
                    Image(systemName: isHome ? "house.fill" : "building.2.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundColor(.white)
                }
                Text(client.activeDevice?.displayName ?? "正在连接 Mac")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.85)
                    Text(client.connectionStatusText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.78))
                }
                Button {
                    client.disconnectSession(returnHome: true)
                } label: {
                    Text("取消")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .padding(.horizontal, 22)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            .padding(28)
            .background(Color(red: 30/255, green: 41/255, blue: 59/255), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.white.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
        }
        .edgeSwipeBack(label: "取消") {
            client.disconnectSession(returnHome: true)
        }
    }

    // MARK: - 4. Local Takeover Card & Password Gate

    private var macLockedOverlay: some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()
            VStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.14))
                        .frame(width: 58, height: 58)
                    Image(systemName: "lock.fill")
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundColor(accent)
                }
                Text("Mac 当前处于锁屏状态")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                Text("macOS 隐私保护下锁屏画面不输出视频，解锁后自动恢复桌面")
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
                    .multilineTextAlignment(.center)

                if !client.savedMacUnlockPassword.isEmpty {
                    Button {
                        client.unlockMacScreen(password: client.savedMacUnlockPassword)
                    } label: {
                        Label("一键解锁 Mac", systemImage: "lock.open.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color(red: 16/255, green: 185/255, blue: 129/255), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(CardPressScaleStyle())
                }

                HStack(spacing: 8) {
                    SecureField(client.savedMacUnlockPassword.isEmpty ? "输入 Mac 登录密码解锁" : "或手动输入密码", text: $unlockPasswordDraft)
                        .font(.system(size: 14))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(red: 241/255, green: 245/255, blue: 249/255), in: RoundedRectangle(cornerRadius: 11))
                        .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                        .submitLabel(.go)
                        .onSubmit {
                            guard !unlockPasswordDraft.isEmpty else { return }
                            client.unlockMacScreen(password: unlockPasswordDraft)
                            unlockPasswordDraft = ""
                        }
                    Button("解锁") {
                        guard !unlockPasswordDraft.isEmpty else { return }
                        client.unlockMacScreen(password: unlockPasswordDraft)
                        unlockPasswordDraft = ""
                    }
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(accent, in: RoundedRectangle(cornerRadius: 11))
                    .disabled(unlockPasswordDraft.isEmpty)
                }
            }
            .padding(22)
            .frame(maxWidth: 320)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.28), radius: 24, y: 12)
            .preferredColorScheme(.light)
        }
    }

    private var localTakeoverOverlay: some View {
        ZStack {
            Color(red: 245/255, green: 247/255, blue: 251/255).opacity(0.96).ignoresSafeArea()

            VStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill((client.disconnectReason == "network" ? Color.orange : accent).opacity(0.12))
                        .frame(width: 68, height: 68)
                    Image(systemName: client.disconnectReason == "network" ? "wifi.exclamationmark" : (client.disconnectReason == "paused" ? "pause.circle.fill" : "checkmark.circle.fill"))
                        .font(.system(size: 32))
                        .foregroundColor(client.disconnectReason == "network" ? .orange : (client.disconnectReason == "paused" ? .orange : Color(red: 16/255, green: 185/255, blue: 129/255)))
                }

                Text(client.disconnectReason == "network" ? "网络连接已中断" : (client.disconnectReason == "paused" ? "被控端已暂停连接" : "已切回电脑端控制"))
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))

                Text(client.disconnectReason == "network" ? "多次自动重连未能恢复，请确认网络后点击下方按钮重试" : (client.disconnectReason == "paused" ? "Mac 菜单栏已暂停远程控制，恢复后点击下方即可重连" : "远程会话已安全结束，Mac 已恢复原屏幕"))
                    .font(.system(size: 13.5))
                    .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
                    .multilineTextAlignment(.center)

                VStack(spacing: 10) {
                    if let dev = client.activeDevice {
                        Button {
                            client.startSession(device: dev, portrait: client.isPortraitMode)
                        } label: {
                            Text("重新连接 Mac")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        client.disconnectSession(returnHome: true)
                    } label: {
                        Text("返回设备列表")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(Color(red: 30/255, green: 41/255, blue: 59/255))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color(red: 241/255, green: 245/255, blue: 249/255), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 6)
            }
            .padding(24)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .shadow(color: .black.opacity(0.08), radius: 24, y: 10)
            .padding(.horizontal, 28)
        }
        .edgeSwipeBack(label: "返回") {
            client.disconnectSession(returnHome: true)
        }
    }

    @State private var passDraft: String = ""
    @State private var loggingIn: Bool = false

    private var remoteAuthGate: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: [Color(red: 251/255, green: 250/255, blue: 248/255), Color(red: 242/255, green: 245/255, blue: 251/255)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 9) {
                    Image(systemName: "display")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                        .background(Color(red: 15/255, green: 23/255, blue: 42/255), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    Text("MyRemote")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                    Spacer()
                    Button {
                        onOpenSettings()
                    } label: {
                        Label("切换服务器", systemImage: "server.rack")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(accent)
                    }
                }
                .padding(.top, 12)

                VStack(alignment: .leading, spacing: 2) {
                    Text("远在千里，")
                        .font(.system(size: 36, weight: .heavy))
                        .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                    Text("如在眼前。")
                        .font(.system(size: 36, weight: .heavy))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [accent, Color(red: 124/255, green: 58/255, blue: 237/255), Color(red: 234/255, green: 88/255, blue: 12/255)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                }

                Text("输入访问密码，验证一次本机永久记住。")
                    .font(.system(size: 13.5))
                    .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))

                SecureField("输入访问密码", text: $passDraft)
                    .font(.system(size: 16))
                    .padding(14)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.black.opacity(0.08), lineWidth: 1))

                Button {
                    loggingIn = true
                    Task {
                        _ = await client.authenticateAndConnect(password: passDraft)
                        loggingIn = false
                    }
                } label: {
                    Text(loggingIn ? "验证中…" : "进入设备列表")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(CardPressScaleStyle())
                .disabled(passDraft.isEmpty || loggingIn)

                if !client.authError.isEmpty {
                    Text(client.authError)
                        .font(.system(size: 12.5))
                        .foregroundColor(.red)
                }
            }
            .padding(28)
        }
    }
}

private struct CardPressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

private struct RemoteFileShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
