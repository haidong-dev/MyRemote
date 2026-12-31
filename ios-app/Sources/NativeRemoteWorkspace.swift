import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 100% Pure Native SwiftUI + WebRTC + Metal Standalone Voice-Driven Remote Mac App.
struct NativeRemoteWorkspace: View {
    let baseURL: URL
    @ObservedObject var client: NativeRemoteClient
    var isPrivacyLockEnabled: Bool = false
    var biometryLabel: String = "Face ID"
    var onOpenSettings: () -> Void
    var onLock: () -> Void
    var onOpenQuickPair: (() -> Void)? = nil

    @Environment(\.verticalSizeClass) private var verticalSizeClass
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
    @State private var showVoiceCommandBar: Bool = false
    @State private var isManualControlMode: Bool = false
    @State private var voiceCommandDraft: String = ""
    @State private var showAIDetailSheet: Bool = false
    @State private var showAIHistorySheet: Bool = false
    @State private var pendingQuickCommand: String? = nil
    @FocusState private var voiceInputFocused: Bool
    @StateObject private var voiceSpeech = VoiceSpeechController()
    @State private var isPressingVoiceButton: Bool = false
    @State private var holdCancelArmed: Bool = false
    @State private var holdRecordWorkItem: DispatchWorkItem? = nil
    @State private var isPointToSpeakArmed: Bool = false
    @State private var isShowingDesktop: Bool = false

    private struct DesktopVoiceShortcut: Identifiable {
        let id: String
        let icon: String
        let title: String
        let command: String
        let tint: Color
    }

    private static let desktopVoiceShortcuts: [DesktopVoiceShortcut] = [
        DesktopVoiceShortcut(id: "send_latest_file", icon: "doc.badge.arrow.up", title: "传桌面最新文件", command: "把桌面最新文件传到我手机", tint: Color(red: 56/255, green: 189/255, blue: 248/255)),
        DesktopVoiceShortcut(id: "copy_all_to_phone", icon: "doc.on.clipboard", title: "全选复制到手机", command: "全选复制当前内容到手机", tint: Color(red: 52/255, green: 211/255, blue: 153/255)),
        DesktopVoiceShortcut(id: "paste_phone_clip", icon: "arrow.down.doc.fill", title: "粘贴手机剪贴板", command: "把手机剪贴板粘贴到电脑", tint: Color(red: 129/255, green: 140/255, blue: 248/255)),
        DesktopVoiceShortcut(id: "screenshot_to_phone", icon: "camera.viewfinder", title: "截电脑屏发手机", command: "把电脑当前画面截个图发我手机", tint: Color(red: 251/255, green: 191/255, blue: 36/255)),
        DesktopVoiceShortcut(id: "copy_url", icon: "link", title: "复制当前网址", command: "复制当前浏览器网址给我", tint: Color(red: 34/255, green: 211/255, blue: 238/255)),
        DesktopVoiceShortcut(id: "drop_img_wechat", icon: "paperplane.fill", title: "最新图粘到微信", command: "把桌面最新图片粘到微信", tint: Color(red: 34/255, green: 197/255, blue: 94/255)),
        DesktopVoiceShortcut(id: "split_window", icon: "rectangle.split.2x1.fill", title: "微信浏览器分屏", command: "把微信和浏览器左右分屏", tint: Color(red: 192/255, green: 132/255, blue: 252/255)),
        DesktopVoiceShortcut(id: "save_doc", icon: "square.and.arrow.down.fill", title: "保存当前文档", command: "保存当前文档", tint: Color(red: 96/255, green: 165/255, blue: 250/255))
    ]

    private var isPhoneLandscape: Bool {
        verticalSizeClass == .compact
    }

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
        .onChange(of: client.isConnected) { connected in
            if connected, let cmd = pendingQuickCommand, !cmd.isEmpty {
                pendingQuickCommand = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    client.sendAICommand(cmd)
                }
            }
        }
        .onChange(of: client.keyboardRequestedToken) { _ in
            if client.isSessionActive && !client.isLocalTakeover && !showVoiceCommandBar && !client.isAIRunningOrPending && isManualControlMode {
                keyboardOpen = true
            }
        }
        .onAppear {
            voiceSpeech.onLiveUtteranceCommitted = { spoken in
                let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                if client.isAIRunningOrPending {
                    client.sendAISteer(trimmed)
                } else {
                    client.sendAICommand(trimmed)
                }
            }
            voiceSpeech.onEmergencyStopSpoken = {
                HapticManager.trigger("warning")
                client.cancelAICommand()
                client.showToast("🛑 已通过口令急停")
            }
        }
        .onChange(of: client.lastVoiceAnnouncementToken) { _ in
            if client.isSessionActive && !client.lastVoiceAnnouncementText.isEmpty {
                voiceSpeech.speakResult(client.lastVoiceAnnouncementText)
            }
        }
        .onChange(of: client.lastVoiceMilestoneToken) { _ in
            if client.isSessionActive && !client.lastVoiceMilestoneText.isEmpty {
                voiceSpeech.speakMilestone(client.lastVoiceMilestoneText)
            }
        }
        .onChange(of: client.isSessionActive) { active in
            OrientationManager.shared.setAllowRotation(active && !client.isPortraitMode)
            if !active {
                voiceSpeech.stopLiveVoiceMode()
                showVoiceCommandBar = false
                voiceInputFocused = false
                isManualControlMode = false
                isPointToSpeakArmed = false
                isShowingDesktop = false
                showAIHistorySheet = false
                pendingQuickCommand = nil
            }
        }
        .onChange(of: client.aiState) { newState in
            if newState == "done" {
                let cmd = client.aiLastCommand
                if cmd.contains("看桌面") || cmd.contains("显示桌面") || cmd.contains("切到桌面") || cmd.contains("切换到桌面") || cmd.contains("回到桌面") || cmd.contains("查看桌面") {
                    isShowingDesktop = true
                } else if cmd.contains("切回窗口") || cmd.contains("恢复窗口") || cmd.contains("回到窗口") || cmd.contains("隐藏桌面") || cmd.contains("打开") || cmd.contains("分屏") {
                    isShowingDesktop = false
                }
            }
        }
        .onChange(of: client.isPortraitMode) { portrait in
            OrientationManager.shared.setAllowRotation(client.isSessionActive && !portrait)
        }
        .onChange(of: voiceSpeech.errorMessage) { msg in
            if !msg.isEmpty {
                client.showToast(msg)
            }
        }
        .onDisappear {
            voiceSpeech.stopLiveVoiceMode()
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
        .sheet(isPresented: $showAIHistorySheet) {
            aiCommandStudioCanvas
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showAIDetailSheet) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !client.aiLastCommand.isEmpty {
                            Text("指令：\(client.aiLastCommand)")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                        Text(client.aiResultDetail.isEmpty ? client.aiStatusMessage : client.aiResultDetail)
                            .font(.system(size: 14.5))
                            .foregroundColor(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(18)
                }
                .background(Color(red: 248/255, green: 250/255, blue: 252/255).ignoresSafeArea())
                .navigationTitle(client.aiEngine == "antigravity" ? "谷歌反重力执行结果" : "AI 执行结果")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("复制") {
                            let content = client.aiResultDetail.isEmpty ? client.aiStatusMessage : client.aiResultDetail
                            UIPasteboard.general.string = content
                            HapticManager.trigger("success")
                            client.showToast("已复制到剪贴板")
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showAIDetailSheet = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showTipsSheet) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 14) {
                    heroTip(key: "传文件", text: "说「把桌面最新文件/PDF/截图发我手机」或「把桌面最新图粘到微信」，替代手机难拖拽")
                    heroTip(key: "复制粘贴", text: "说「全选复制到手机」「复制当前网址」「把手机剪贴板粘贴到电脑」，跨端秒同步")
                    heroTip(key: "窗口分屏", text: "说「把微信和浏览器左右分屏」「最大化当前窗口」「保存当前文档」，省去小屏点按")
                    heroTip(key: "按住说话", text: "按住底部按钮说话松手即发；复杂任务自动交由本机反重力或视觉代理完成")
                    heroTip(key: "手动模式", text: "点右下角「手动」随时查看实时桌面，单指滚动、长按右键、边缘右滑返回")
                    Spacer()
                    Text("声控远程 · MyRemote 开源项目")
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

    // MARK: - 1. Standalone Flagship Home Screen (AI Voice-Driven Remote Mac)

    private var remotePreConnectHome: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 245/255, green: 247/255, blue: 252/255), Color(red: 235/255, green: 240/255, blue: 249/255)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            Circle()
                .fill(Color(red: 59/255, green: 130/255, blue: 246/255).opacity(0.11))
                .frame(width: 300, height: 300)
                .blur(radius: 90)
                .offset(x: 130, y: -260)
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                // Clean Standalone Masthead
                HStack(alignment: .center, spacing: 10) {
                    HubBrandLogo(size: 32)
                        .shadow(color: Color(red: 37/255, green: 99/255, blue: 235/255).opacity(0.24), radius: 8, y: 3)

                    VStack(alignment: .leading, spacing: 1) {
                        Text("声控远程")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(HubTheme.inkPrimary)
                        HStack(spacing: 5) {
                            HubStatusDot(isOnline: client.signalingConnected, size: 6)
                            Text(client.signalingConnected ? "云端信令在线" : "正在连接信令…")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(HubTheme.inkSecondary)
                        }
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        if let onPair = onOpenQuickPair {
                            Button {
                                HapticManager.trigger("light")
                                onPair()
                            } label: {
                                Image(systemName: "qrcode.viewfinder")
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundColor(accent)
                                    .frame(width: 34, height: 34)
                                    .background(Color.white.opacity(0.9), in: Circle())
                                    .overlay(Circle().stroke(accent.opacity(0.22), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            HapticManager.trigger("light")
                            showTipsSheet = true
                        } label: {
                            Image(systemName: "questionmark.circle")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundColor(HubTheme.inkSecondary)
                                .frame(width: 34, height: 34)
                                .background(Color.white.opacity(0.85), in: Circle())
                                .overlay(Circle().stroke(Color.black.opacity(0.06), lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)

                        if isPrivacyLockEnabled {
                            Button {
                                HapticManager.trigger("light")
                                onLock()
                            } label: {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(HubTheme.inkSecondary)
                                    .frame(width: 34, height: 34)
                                    .background(Color.white.opacity(0.85), in: Circle())
                                    .overlay(Circle().stroke(Color.black.opacity(0.06), lineWidth: 0.7))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            HapticManager.trigger("light")
                            onOpenSettings()
                        } label: {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(HubTheme.inkSecondary)
                                .frame(width: 34, height: 34)
                                .background(Color.white.opacity(0.85), in: Circle())
                                .overlay(Circle().stroke(Color.black.opacity(0.06), lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, HubTheme.pagePadding)
                .padding(.top, 10)
                .padding(.bottom, 12)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        // 1. Flagship Obsidian Editorial Hero Card
                        ZStack(alignment: .topTrailing) {
                            LinearGradient(
                                colors: [
                                    Color(red: 13/255, green: 20/255, blue: 38/255),
                                    Color(red: 23/255, green: 32/255, blue: 62/255),
                                    Color(red: 30/255, green: 27/255, blue: 75/255)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )

                            Circle()
                                .fill(Color(red: 59/255, green: 130/255, blue: 246/255).opacity(0.32))
                                .frame(width: 180, height: 180)
                                .blur(radius: 48)
                                .offset(x: 40, y: -50)

                            VStack(alignment: .leading, spacing: 14) {
                                HStack(spacing: 6) {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 10.5, weight: .bold))
                                        .foregroundColor(Color(red: 96/255, green: 165/255, blue: 250/255))
                                    Text("AI VOICE-DRIVEN REMOTE MAC")
                                        .font(.system(size: 10, weight: .bold))
                                        .tracking(1.1)
                                        .foregroundColor(Color(red: 147/255, green: 197/255, blue: 253/255))
                                    Spacer()
                                    Text("P2P 加密")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundColor(Color(red: 167/255, green: 243/255, blue: 208/255))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color(red: 16/255, green: 185/255, blue: 129/255).opacity(0.18), in: Capsule())
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("远在千里，")
                                        .font(.system(size: 32, weight: .heavy))
                                        .tracking(-0.6)
                                        .foregroundColor(.white)
                                    Text("开口即控。")
                                        .font(.system(size: 32, weight: .heavy))
                                        .tracking(-0.6)
                                        .foregroundStyle(
                                            LinearGradient(
                                                colors: [
                                                    Color(red: 96/255, green: 165/255, blue: 250/255),
                                                    Color(red: 196/255, green: 181/255, blue: 253/255),
                                                    Color(red: 251/255, green: 191/255, blue: 36/255)
                                                ],
                                                startPoint: .leading,
                                                endPoint: .trailing
                                            )
                                        )
                                }

                                Text("看着电脑实时桌面开口声控！手机难拖拽、难划选、难找文件，说一句话或点一下快捷栏，Mac 毫秒代劳传文件、跨端复制粘贴、截屏回传与窗口分屏。")
                                    .font(.system(size: 13))
                                    .lineSpacing(4)
                                    .foregroundColor(Color(red: 203/255, green: 213/255, blue: 225/255))
                                    .fixedSize(horizontal: false, vertical: true)

                                HStack(spacing: 8) {
                                    heroEngineChip(icon: "doc.on.doc.fill", title: "文件/剪贴板", tint: Color(red: 56/255, green: 189/255, blue: 248/255))
                                    heroEngineChip(icon: "rectangle.split.2x1.fill", title: "截屏/分屏", tint: Color(red: 52/255, green: 211/255, blue: 153/255))
                                    heroEngineChip(icon: "cpu.fill", title: "反重力代理", tint: Color(red: 196/255, green: 181/255, blue: 253/255))
                                }
                                .padding(.top, 2)
                            }
                            .padding(20)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(Color.white.opacity(0.12), lineWidth: 0.9)
                        )
                        .shadow(color: Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.18), radius: 22, y: 10)

                        // 2. Online Mac Devices Section
                        VStack(alignment: .leading, spacing: 11) {
                            HStack(alignment: .center) {
                                Text("我的电脑")
                                    .font(.system(size: 15.5, weight: .bold))
                                    .foregroundColor(HubTheme.inkPrimary)

                                Text(client.devices.isEmpty ? "离线" : "\(client.devices.count) 台在线")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundColor(client.devices.isEmpty ? HubTheme.inkSecondary : Color(red: 4/255, green: 120/255, blue: 87/255))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        (client.devices.isEmpty ? Color.black.opacity(0.06) : Color(red: 16/255, green: 185/255, blue: 129/255).opacity(0.12)),
                                        in: Capsule()
                                    )

                                Spacer()

                                Button {
                                    HapticManager.trigger("light")
                                    client.connectSignaling()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 11, weight: .semibold))
                                        Text("刷新")
                                            .font(.system(size: 12, weight: .semibold))
                                    }
                                    .foregroundColor(accent)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 2)

                            if client.devices.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: "laptopcomputer.slash")
                                        .font(.system(size: 28))
                                        .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                    Text("暂无在线 Mac 设备")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundColor(HubTheme.inkPrimary)
                                    Text("请确认 Mac 上的 MyRemoteAgent 正在运行，下拉或点刷新重试")
                                        .font(.system(size: 12))
                                        .foregroundColor(HubTheme.inkSecondary)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 32)
                                .padding(.horizontal, 20)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.black.opacity(0.05), lineWidth: 1))
                                .shadow(color: Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.05), radius: 16, y: 6)
                            } else {
                                VStack(spacing: 12) {
                                    ForEach(client.devices) { dev in
                                        deviceCard(dev)
                                    }
                                }
                            }
                        }

                        // 3. One-Tap Quick Voice Command Launch (when at least 1 Mac is online & history exists)
                        if let primaryDev = client.devices.first, !client.aiRecentCommands.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("常用指令 · 一键直达 \(primaryDev.displayName)")
                                        .font(.system(size: 13.5, weight: .bold))
                                        .foregroundColor(HubTheme.inkPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 2)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(client.aiRecentCommands, id: \.self) { recent in
                                            Button {
                                                HapticManager.trigger("medium")
                                                isManualControlMode = false
                                                pendingQuickCommand = recent
                                                client.startSession(device: primaryDev, portrait: false)
                                            } label: {
                                                HStack(spacing: 6) {
                                                    Image(systemName: "mic.fill")
                                                        .font(.system(size: 11, weight: .bold))
                                                        .foregroundColor(accent)
                                                    Text(recent)
                                                        .font(.system(size: 13, weight: .semibold))
                                                        .foregroundColor(HubTheme.inkPrimary)
                                                        .lineLimit(1)
                                                }
                                                .padding(.horizontal, 13)
                                                .padding(.vertical, 9.5)
                                                .background(Color.white, in: Capsule())
                                                .overlay(Capsule().stroke(Color.black.opacity(0.06), lineWidth: 0.9))
                                                .shadow(color: Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.05), radius: 8, y: 3)
                                            }
                                            .buttonStyle(CardPressScaleStyle())
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }

                        // Subtle Footer
                        Text("声控远程 · MyRemote 开源语音直控 Mac · 端到端加密")
                            .font(.system(size: 11.5))
                            .foregroundColor(HubTheme.inkMuted)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 10)
                            .padding(.bottom, 16)
                    }
                    .padding(.horizontal, HubTheme.pagePadding)
                    .padding(.top, 6)
                    .padding(.bottom, 24)
                }
                .refreshable {
                    client.connectSignaling()
                }
            }
        }
    }

    private func heroEngineChip(icon: String, title: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundColor(tint)
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.92))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.08), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 0.7))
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
            isManualControlMode = false
            client.startSession(device: dev, portrait: false)
        } label: {
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(themeColor)
                        .frame(width: 46, height: 46)
                    Image(systemName: iconName)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(.white)
                }
                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(spacing: 6) {
                        Text(dev.displayName)
                            .font(.system(size: 16, weight: .bold))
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
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("声控")
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(
                    LinearGradient(
                        colors: [Color(red: 37/255, green: 99/255, blue: 235/255), Color(red: 79/255, green: 70/255, blue: 229/255)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    in: Capsule()
                )
            }
            .padding(16)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.black.opacity(0.05), lineWidth: 1))
            .shadow(color: Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.07), radius: 18, y: 8)
        }
        .buttonStyle(CardPressScaleStyle())
        .contextMenu {
            Button {
                HapticManager.trigger("medium")
                isManualControlMode = false
                client.startSession(device: dev, portrait: false)
            } label: {
                Label("横屏桌面声控连接", systemImage: "mic.fill")
            }
            Button {
                HapticManager.trigger("light")
                isManualControlMode = true
                client.startSession(device: dev, portrait: true)
            } label: {
                Label("直接打开竖屏手动画面", systemImage: "hand.tap")
            }
            Button {
                HapticManager.trigger("light")
                isManualControlMode = true
                client.startSession(device: dev, portrait: false)
            } label: {
                Label("横屏原屏手动连接", systemImage: "rectangle.landscape")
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
                    // Respect top safe area (status bar & Dynamic Island) so Mac menu bar & Antigravity top buttons are NEVER obscured!
                    // Keep bottom container bounds CONSTANT when keyboard opens/closes (zero downward layout lurch before keyboard rises!).
                    .ignoresSafeArea(.container, edges: dockCollapsed ? .bottom : [])
                    .ignoresSafeArea(.keyboard, edges: .bottom)

                    // Top subtle floating toolbar over LIVE Mac desktop (auto-hides when AI status banner or keyboard is active)
                    if !client.isLocalTakeover && !keyboardOpen && client.aiState == "idle" {
                        VStack(spacing: 6) {
                            HStack(spacing: 6) {
                                Button {
                                    HapticManager.trigger("light")
                                    keyboardOpen = false
                                    voiceInputFocused = false
                                    showVoiceCommandBar = false
                                    client.disconnectSession(returnHome: true)
                                } label: {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 12.5, weight: .bold))
                                        .foregroundColor(.white.opacity(0.92))
                                        .frame(width: 30, height: 30)
                                        .background(Color.black.opacity(0.56), in: Circle())
                                        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.7))
                                }
                                .buttonStyle(.plain)

                                // 1-Tap Show Desktop / Restore Windows Toggle ("桌面" <-> "回窗口")
                                Button {
                                    withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                        isShowingDesktop.toggle()
                                    }
                                    client.sendQuickAction("desktop", label: isShowingDesktop ? "🖥 已切到 Mac 桌面（再点恢复窗口）" : "🪟 已切回应用窗口")
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: isShowingDesktop ? "macwindow.on.rectangle" : "desktopcomputer")
                                            .font(.system(size: 11, weight: .bold))
                                        Text(isShowingDesktop ? "回窗口" : "桌面")
                                            .font(.system(size: 11, weight: .bold))
                                            .lineLimit(1)
                                            .fixedSize()
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 9.5)
                                    .padding(.vertical, 6)
                                    .background(
                                        isShowingDesktop
                                        ? Color(red: 37/255, green: 99/255, blue: 235/255)
                                        : Color.black.opacity(0.58),
                                        in: Capsule()
                                    )
                                    .overlay(Capsule().stroke(Color.white.opacity(isShowingDesktop ? 0.35 : 0.20), lineWidth: 0.7))
                                }
                                .buttonStyle(.plain)

                                if client.displays.count > 1 {
                                    HStack(spacing: 3) {
                                        ForEach(client.displays) { d in
                                            Button {
                                                HapticManager.trigger("light")
                                                client.switchDisplay(id: d.id)
                                            } label: {
                                                Text(d.isMain ? "主屏" : "屏\(d.index)")
                                                    .font(.system(size: 11, weight: d.isActive ? .bold : .medium))
                                                    .foregroundColor(d.isActive ? .white : Color.white.opacity(0.75))
                                                    .padding(.horizontal, 9)
                                                    .padding(.vertical, 5)
                                                    .background(
                                                        d.isActive ? accent : Color.clear,
                                                        in: Capsule()
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(3)
                                    .background(Color.black.opacity(0.58), in: Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.7))
                                }

                                Spacer(minLength: 4)

                                Button {
                                    HapticManager.trigger("light")
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                        isPointToSpeakArmed.toggle()
                                        if !isPointToSpeakArmed {
                                            client.aiAnchorPoint = nil
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: isPointToSpeakArmed || client.aiAnchorPoint != nil ? "scope" : "target")
                                            .font(.system(size: 11, weight: .bold))
                                        Text(isPointToSpeakArmed ? "点画面落靶" : (client.aiAnchorPoint != nil ? "已落靶" : "指哪打哪"))
                                            .font(.system(size: 11, weight: .bold))
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 9.5)
                                    .padding(.vertical, 6)
                                    .background(
                                        (isPointToSpeakArmed || client.aiAnchorPoint != nil
                                         ? Color(red: 14/255, green: 165/255, blue: 233/255)
                                         : Color.black.opacity(0.58)),
                                        in: Capsule()
                                    )
                                    .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.7))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    HapticManager.trigger("light")
                                    showAIHistorySheet = true
                                } label: {
                                    ZStack(alignment: .topTrailing) {
                                        if isPhoneLandscape {
                                            HStack(spacing: 4) {
                                                Image(systemName: "text.bubble")
                                                    .font(.system(size: 11, weight: .bold))
                                                Text(client.aiTaskHistory.isEmpty ? "记录" : "记录(\(client.aiTaskHistory.count))")
                                                    .font(.system(size: 11, weight: .semibold))
                                            }
                                            .foregroundColor(.white.opacity(0.92))
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 6)
                                            .background(Color.black.opacity(0.58), in: Capsule())
                                            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.7))
                                        } else {
                                            Image(systemName: "text.bubble")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundColor(.white.opacity(0.92))
                                                .frame(width: 30, height: 30)
                                                .background(Color.black.opacity(0.58), in: Circle())
                                                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.7))
                                            if !client.aiTaskHistory.isEmpty {
                                                Circle()
                                                    .fill(Color(red: 56/255, green: 189/255, blue: 248/255))
                                                    .frame(width: 7, height: 7)
                                                    .offset(x: 1, y: -1)
                                            }
                                        }
                                    }
                                }
                                .buttonStyle(.plain)

                                if !client.isPortraitMode {
                                    Button {
                                        HapticManager.trigger("light")
                                        OrientationManager.shared.toggleManualRotation()
                                    } label: {
                                        Image(systemName: isPhoneLandscape ? "iphone" : "iphone.landscape")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(.white.opacity(0.92))
                                            .frame(width: 30, height: 30)
                                            .background(Color.black.opacity(0.58), in: Circle())
                                            .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.7))
                                    }
                                    .buttonStyle(.plain)
                                }

                                Button {
                                    HapticManager.trigger("light")
                                    voiceSpeech.voiceReplyEnabled.toggle()
                                    client.showToast(voiceSpeech.voiceReplyEnabled ? "已开启语音播报结果" : "已关闭语音播报")
                                } label: {
                                    Image(systemName: voiceSpeech.voiceReplyEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(voiceSpeech.voiceReplyEnabled ? Color(red: 56/255, green: 189/255, blue: 248/255) : .white.opacity(0.75))
                                        .frame(width: 30, height: 30)
                                        .background(Color.black.opacity(0.58), in: Circle())
                                        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.7))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 6)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(true)
                    }

                    // Tap capture overlay when user arms "指哪打哪" (Point-and-Speak) directly on the live desktop
                    if isPointToSpeakArmed && !client.isLocalTakeover {
                        GeometryReader { geo in
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onEnded { val in
                                            let nx = max(0.0, min(1.0, val.location.x / max(1, geo.size.width)))
                                            let ny = max(0.0, min(1.0, val.location.y / max(1, geo.size.height)))
                                            client.aiAnchorPoint = CGPoint(x: nx, y: ny)
                                            client.aiAnchorCropped = client.isPortraitMode
                                            isPointToSpeakArmed = false
                                            HapticManager.trigger("medium")
                                            client.showToast("🎯 已锁定画面落点，按住底部说话即可操作此处")
                                        }
                                )
                        }
                    }

                    // Pinned user anchor target marker directly on the live desktop
                    if let anchor = client.aiAnchorPoint {
                        GeometryReader { geo in
                            ZStack {
                                Circle()
                                    .stroke(Color(red: 14/255, green: 165/255, blue: 233/255), lineWidth: 2.2)
                                    .frame(width: 34, height: 34)
                                Circle()
                                    .fill(Color(red: 14/255, green: 165/255, blue: 233/255).opacity(0.28))
                                    .frame(width: 14, height: 14)
                            }
                            .position(x: geo.size.width * anchor.x, y: geo.size.height * anchor.y)
                        }
                        .allowsHitTesting(false)
                    }

                    // Live glowing AI visual target ring & action bubble directly over Mac desktop!
                    if (!client.isPortraitMode || client.aiClickCropped), let pt = client.aiClickPoint {
                        let ringColor = client.aiClickIsHighRisk
                            ? Color(red: 239/255, green: 68/255, blue: 68/255)
                            : Color(red: 56/255, green: 189/255, blue: 248/255)
                        GeometryReader { geo in
                            VStack(spacing: 4) {
                                if !client.aiClickLabel.isEmpty {
                                    Text(client.aiClickIsHighRisk ? "⚠️ \(client.aiClickLabel)" : client.aiClickLabel)
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(.white)
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(ringColor.opacity(0.92), in: Capsule())
                                        .shadow(color: Color.black.opacity(0.35), radius: 6, y: 2)
                                }
                                ZStack {
                                    Circle()
                                        .stroke(ringColor.opacity(0.55), lineWidth: client.aiClickIsHighRisk ? 2.2 : 1.5)
                                        .frame(width: client.aiClickIsHighRisk ? 54 : 44, height: client.aiClickIsHighRisk ? 54 : 44)
                                    Circle()
                                        .stroke(ringColor, lineWidth: 2.6)
                                        .background(Circle().fill(ringColor.opacity(0.26)))
                                        .frame(width: 28, height: 28)
                                }
                            }
                            .position(
                                x: max(56, min(geo.size.width - 56, geo.size.width * pt.x)),
                                y: max(48, min(geo.size.height - 40, geo.size.height * pt.y))
                            )
                            .id(client.aiClickToken)
                            .transition(.scale(scale: 0.45).combined(with: .opacity))
                        }
                        .allowsHitTesting(false)
                        .animation(.easeOut(duration: 0.22), value: client.aiClickToken)
                    }

                    // Slim right-edge grabber handle when dock is collapsed in Manual Desktop view
                    if isManualControlMode && !keyboardOpen && !client.isLocalTakeover && dockCollapsed {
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

                // Voice-to-Text AI Command Composer (floats cleanly above dock, manual touch remains 100% active)
                if showVoiceCommandBar && !client.isLocalTakeover {
                    voiceAICommandBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // 2. Command-First Two-Entry Bottom Bar (Live Mac Desktop always stays visible above!)
                //    Includes a 1-row hard-on-phone quick shortcut strip right above the voice bar.
                if !client.isLocalTakeover && !dockCollapsed && !showVoiceCommandBar {
                    VStack(spacing: 0) {
                        if !isManualControlMode && !keyboardOpen && !isPhoneLandscape {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 7) {
                                    ForEach(Self.desktopVoiceShortcuts) { item in
                                        Button {
                                            client.sendAICommand(item.command)
                                        } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: item.icon)
                                                    .font(.system(size: 11, weight: .bold))
                                                    .foregroundColor(item.tint)
                                                Text(item.title)
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundColor(Color(red: 226/255, green: 232/255, blue: 240/255))
                                                    .lineLimit(1)
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(Color.white.opacity(0.07), in: Capsule())
                                            .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 0.7))
                                        }
                                        .buttonStyle(CardPressScaleStyle())
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, 7)
                                .padding(.bottom, 2)
                            }
                        }

                        Group {
                            if isManualControlMode {
                                uuBottomFourButtonDock
                            } else {
                                commandFirstBottomBar
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, isManualControlMode ? 8 : 6)
                        .padding(.bottom, 4)
                    }
                    .background(Color(red: 11/255, green: 17/255, blue: 32/255).ignoresSafeArea(edges: .bottom))
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(Color(red: 51/255, green: 65/255, blue: 85/255).opacity(isManualControlMode ? 1.0 : 0.65))
                            .frame(height: 0.8)
                    }
                    .allowsHitTesting(!keyboardOpen)
                }
            }
            .ignoresSafeArea(.keyboard, edges: showVoiceCommandBar ? [] : .bottom)

            // Floating AI Operator Live Status Banner (always shown over the live desktop while AI is working or finished!)
            if client.aiState != "idle" && !client.isLocalTakeover {
                VStack {
                    aiOperatorStatusBanner
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Sleek Connecting Progress Overlay (waits cleanly for first live Mac desktop frame!)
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
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: showVoiceCommandBar)
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: isManualControlMode)
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: client.aiState)
    }

    /// Dedicated Command-First Thought & Execution Console (hides raw remote video so user focuses on instructions, thinking & steps)
    private var aiCommandStudioCanvas: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 10/255, green: 15/255, blue: 28/255),
                    Color(red: 15/255, green: 23/255, blue: 42/255),
                    Color(red: 11/255, green: 17/255, blue: 32/255)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                // Clean Top Header (respects Dynamic Island via standard safe area)
                HStack(spacing: 10) {
                    Button {
                        HapticManager.trigger("light")
                        showAIHistorySheet = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(Color(red: 203/255, green: 213/255, blue: 225/255))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.07), in: Circle())
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(client.activeDevice?.displayName ?? "远程 Mac")
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(client.isConnected ? Color(red: 52/255, green: 211/255, blue: 153/255) : Color.orange)
                                .frame(width: 6, height: 6)
                            Text(
                                client.isConnected
                                ? (client.isRelay ? "已就绪 · 中继通道" : "已就绪 · P2P 直连")
                                : "正在连接 Mac…"
                            )
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                        }
                    }

                    Spacer()

                    if client.displays.count > 1 {
                        Menu {
                            ForEach(client.displays) { d in
                                Button {
                                    HapticManager.trigger("light")
                                    client.switchDisplay(id: d.id)
                                } label: {
                                    Label(d.isMain ? "屏 \(d.index) · 主屏" : "屏 \(d.index) · 副屏", systemImage: d.isActive ? "checkmark.circle.fill" : "display")
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "display.2")
                                    .font(.system(size: 12, weight: .semibold))
                                if let cur = client.displays.first(where: { $0.isActive }) {
                                    Text(cur.isMain ? "主屏" : "屏\(cur.index)")
                                        .font(.system(size: 11.5, weight: .semibold))
                                }
                            }
                            .foregroundColor(Color(red: 125/255, green: 211/255, blue: 252/255))
                            .padding(.horizontal, 9)
                            .frame(height: 34)
                            .background(Color.white.opacity(0.07), in: Capsule())
                        }
                    }

                    Button {
                        HapticManager.trigger("light")
                        voiceSpeech.voiceReplyEnabled.toggle()
                        client.showToast(voiceSpeech.voiceReplyEnabled ? "已开启语音播报结果" : "已关闭语音播报")
                    } label: {
                        Image(systemName: voiceSpeech.voiceReplyEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(voiceSpeech.voiceReplyEnabled ? Color(red: 56/255, green: 189/255, blue: 248/255) : Color(red: 148/255, green: 163/255, blue: 184/255))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.plain)

                    if !client.aiTaskHistory.isEmpty {
                        Button {
                            HapticManager.trigger("light")
                            withAnimation(.easeInOut(duration: 0.2)) {
                                client.aiTaskHistory.removeAll()
                            }
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                .frame(width: 34, height: 34)
                                .background(Color.white.opacity(0.06), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(Color.white.opacity(0.07))
                        .frame(height: 0.7)
                }

                // Main Content: Empty Welcome State OR Live Thought & Step Timeline
                if client.aiTaskHistory.isEmpty {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 22) {
                            Spacer(minLength: 36)

                            // Atmospheric AI Command Emblem
                            ZStack {
                                Circle()
                                    .fill(
                                        RadialGradient(
                                            colors: [
                                                Color(red: 59/255, green: 130/255, blue: 246/255).opacity(0.28),
                                                Color(red: 124/255, green: 58/255, blue: 237/255).opacity(0.10),
                                                Color.clear
                                            ],
                                            center: .center,
                                            startRadius: 8,
                                            endRadius: 68
                                        )
                                    )
                                    .frame(width: 124, height: 124)

                                Circle()
                                    .fill(
                                        LinearGradient(
                                            colors: [Color(red: 37/255, green: 99/255, blue: 235/255), Color(red: 109/255, green: 40/255, blue: 217/255)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .frame(width: 64, height: 64)
                                    .shadow(color: Color(red: 59/255, green: 130/255, blue: 246/255).opacity(0.42), radius: 18, y: 6)

                                Image(systemName: "sparkles")
                                    .font(.system(size: 26, weight: .semibold))
                                    .foregroundColor(.white)
                            }

                            VStack(spacing: 8) {
                                Text("手机难操作的，开口交给电脑")
                                    .font(.system(size: 20.5, weight: .bold))
                                    .foregroundColor(.white)
                                Text("传文件、跨端复制粘贴、拖图进微信、截屏与窗口分屏——说一句或点一下，Mac 毫秒直达完成")
                                    .font(.system(size: 12.8))
                                    .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(3)
                                    .padding(.horizontal, 22)
                            }

                            // 2-Column High-Frequency "Hard-on-Phone" One-Tap Desktop Shortcuts
                            VStack(alignment: .leading, spacing: 9) {
                                HStack {
                                    Text("高频手机难操作 · 点一下或开口说")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                    Spacer()
                                    Text("0ms 直达")
                                        .font(.system(size: 10.5, weight: .bold))
                                        .foregroundColor(Color(red: 56/255, green: 189/255, blue: 248/255))
                                }
                                .padding(.horizontal, 2)

                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 9), GridItem(.flexible(), spacing: 9)], spacing: 9) {
                                    ForEach(Self.desktopVoiceShortcuts) { item in
                                        Button {
                                            client.sendAICommand(item.command)
                                        } label: {
                                            HStack(spacing: 8) {
                                                Image(systemName: item.icon)
                                                    .font(.system(size: 13.5, weight: .bold))
                                                    .foregroundColor(item.tint)
                                                    .frame(width: 28, height: 28)
                                                    .background(item.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                Text(item.title)
                                                    .font(.system(size: 13, weight: .semibold))
                                                    .foregroundColor(.white)
                                                    .lineLimit(1)
                                                    .minimumScaleFactor(0.86)
                                                Spacer(minLength: 0)
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 10)
                                            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color.white.opacity(0.09), lineWidth: 0.7))
                                        }
                                        .buttonStyle(CardPressScaleStyle())
                                    }
                                }
                            }
                            .padding(.horizontal, 18)

                            // Compact natural-speech hint strip
                            HStack(spacing: 8) {
                                Image(systemName: "waveform.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundColor(Color(red: 167/255, green: 139/255, blue: 250/255))
                                Text("也可自由开口：如「把下载里的报价单发我手机」「把下载最新文件移到桌面」「页内搜索合同」")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.06), lineWidth: 0.6))
                            .padding(.horizontal, 18)

                            // One-tap recent commands if available
                            if !client.aiRecentCommands.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("最近指令 · 点一下直接执行")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                        .padding(.horizontal, 20)

                                    VStack(spacing: 7) {
                                        ForEach(client.aiRecentCommands.prefix(4), id: \.self) { recent in
                                            Button {
                                                client.sendAICommand(recent)
                                            } label: {
                                                HStack(spacing: 10) {
                                                    Image(systemName: "clock.arrow.circlepath")
                                                        .font(.system(size: 12.5, weight: .semibold))
                                                        .foregroundColor(Color(red: 96/255, green: 165/255, blue: 250/255))
                                                    Text(recent)
                                                        .font(.system(size: 13.5, weight: .medium))
                                                        .foregroundColor(Color(red: 226/255, green: 232/255, blue: 240/255))
                                                        .lineLimit(1)
                                                    Spacer()
                                                    Image(systemName: "arrow.up.right")
                                                        .font(.system(size: 11, weight: .semibold))
                                                        .foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255))
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 11)
                                                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08), lineWidth: 0.7))
                                            }
                                            .buttonStyle(CardPressScaleStyle())
                                        }
                                    }
                                    .padding(.horizontal, 18)
                                }
                            }

                            Spacer(minLength: 24)
                        }
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(spacing: 14) {
                                ForEach(client.aiTaskHistory) { task in
                                    aiTaskCardView(task)
                                        .id(task.id)
                                }
                                Color.clear.frame(height: 12).id("ai_timeline_bottom")
                            }
                            .padding(.horizontal, 14)
                            .padding(.top, 14)
                            .padding(.bottom, 12)
                        }
                        .onChange(of: client.aiTaskHistory.count) { _ in
                            withAnimation(.easeOut(duration: 0.25)) {
                                proxy.scrollTo("ai_timeline_bottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: client.aiStep) { _ in
                            withAnimation(.easeOut(duration: 0.22)) {
                                proxy.scrollTo("ai_timeline_bottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: client.aiState) { _ in
                            withAnimation(.easeOut(duration: 0.22)) {
                                proxy.scrollTo("ai_timeline_bottom", anchor: .bottom)
                            }
                        }
                    }

                    // Ultra-slim 1-row quick desktop shortcuts strip right above the bottom bar
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 7) {
                            ForEach(Self.desktopVoiceShortcuts) { item in
                                Button {
                                    client.sendAICommand(item.command)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: item.icon)
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundColor(item.tint)
                                        Text(item.title)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(Color(red: 226/255, green: 232/255, blue: 240/255))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6.5)
                                    .background(Color.white.opacity(0.065), in: Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 0.7))
                                }
                                .buttonStyle(CardPressScaleStyle())
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                    }
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                            .frame(height: 0.6)
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if voiceInputFocused {
                voiceInputFocused = false
            }
        }
    }

    private func aiCapabilityRow(icon: String, tint: Color, title: String, desc: String) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                Text(desc)
                    .font(.system(size: 12))
                    .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.07), lineWidth: 0.7))
    }

    private func aiEngineBadge(_ engine: String) -> (String, Color) {
        switch engine {
        case "antigravity":
            return ("谷歌反重力", Color(red: 167/255, green: 139/255, blue: 250/255))
        case "fast":
            return ("极速直达", Color(red: 56/255, green: 189/255, blue: 248/255))
        default:
            return ("视觉代理", Color(red: 52/255, green: 211/255, blue: 153/255))
        }
    }

    private func aiTaskCardView(_ task: AIOperatorTaskRecord) -> some View {
        let (engineLabel, engineColor) = aiEngineBadge(task.engine)
        let isRunning = (task.state == "running" || task.state == "confirm")

        return VStack(alignment: .leading, spacing: 12) {
            // 1. User Instruction Header + Engine Badge + Elapsed Timer / Stop Button
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.command)
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor(.white)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Text(engineLabel)
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(engineColor)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 2.5)
                            .background(engineColor.opacity(0.15), in: Capsule())

                        if isRunning {
                            TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                                let sec = max(0, Int(ctx.date.timeIntervalSince(task.startedAt)))
                                Text("执行中 · \(sec)s")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                            }
                        } else if let fin = task.finishedAt {
                            let elapsed = max(0.1, fin.timeIntervalSince(task.startedAt))
                            let durStr = elapsed < 10 ? String(format: "%.1fs", elapsed) : "\(Int(elapsed))s"
                            Text(task.state == "done" ? "已完成 · \(durStr)" : (task.state == "cancelled" ? "已停止 · \(durStr)" : "异常 · \(durStr)"))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundColor(
                                    task.state == "done"
                                    ? Color(red: 52/255, green: 211/255, blue: 153/255)
                                    : (task.state == "error" ? Color(red: 248/255, green: 113/255, blue: 113/255) : Color(red: 148/255, green: 163/255, blue: 184/255))
                                )
                        }
                    }
                }

                Spacer(minLength: 4)

                if task.state == "running" {
                    Button {
                        client.cancelAICommand()
                    } label: {
                        Text("停止")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5.5)
                            .background(Color(red: 220/255, green: 38/255, blue: 38/255), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else if task.state == "error" {
                    Button {
                        client.sendAICommand(task.command)
                    } label: {
                        Text("重试")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5.5)
                            .background(Color(red: 37/255, green: 99/255, blue: 235/255), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            // 2. Live Vertical Thought & Step Timeline
            if !task.steps.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(task.steps.enumerated()), id: \.element.id) { idx, item in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(spacing: 3) {
                                Group {
                                    switch item.state {
                                    case "running":
                                        ProgressView()
                                            .scaleEffect(0.62)
                                            .tint(engineColor)
                                            .frame(width: 16, height: 16)
                                    case "confirm":
                                        Image(systemName: "exclamationmark.shield.fill")
                                            .font(.system(size: 13))
                                            .foregroundColor(Color(red: 251/255, green: 191/255, blue: 36/255))
                                            .frame(width: 16, height: 16)
                                    case "error":
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 13))
                                            .foregroundColor(Color(red: 248/255, green: 113/255, blue: 113/255))
                                            .frame(width: 16, height: 16)
                                    case "cancelled":
                                        Image(systemName: "stop.circle.fill")
                                            .font(.system(size: 13))
                                            .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                            .frame(width: 16, height: 16)
                                    default:
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 13))
                                            .foregroundColor(Color(red: 52/255, green: 211/255, blue: 153/255))
                                            .frame(width: 16, height: 16)
                                    }
                                }
                                if idx < task.steps.count - 1 {
                                    Rectangle()
                                        .fill(Color.white.opacity(0.12))
                                        .frame(width: 1.2)
                                        .frame(minHeight: 14)
                                }
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.status)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(item.state == "running" ? .white : Color(red: 226/255, green: 232/255, blue: 240/255))
                                    .fixedSize(horizontal: false, vertical: true)

                                if !item.thought.isEmpty {
                                    Text(item.thought)
                                        .font(.system(size: 11.8))
                                        .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                        .lineSpacing(2.5)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(11)
                .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            // 3. Inline High-Risk Confirmation Card (when waiting for user approval)
            if task.state == "confirm" && !task.confirmID.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundColor(Color(red: 251/255, green: 191/255, blue: 36/255))
                        Text("高风险操作确认：\(task.riskReason.isEmpty ? task.summary : task.riskReason)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(Color(red: 254/255, green: 240/255, blue: 138/255))
                    }
                    HStack(spacing: 8) {
                        Button {
                            client.respondAIConfirm(approved: false)
                        } label: {
                            Text("取消")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color(red: 51/255, green: 65/255, blue: 85/255), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)

                        Button {
                            client.respondAIConfirm(approved: true)
                        } label: {
                            Text("确认执行")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color(red: 251/255, green: 191/255, blue: 36/255), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(11)
                .background(Color(red: 251/255, green: 191/255, blue: 36/255).opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(red: 251/255, green: 191/255, blue: 36/255).opacity(0.45), lineWidth: 0.9))
            }

            // 4. Final Result / Full Detail Block + Quick Peek Remote Screen
            if !isRunning && (!task.summary.isEmpty || !task.detail.isEmpty) {
                VStack(alignment: .leading, spacing: 8) {
                    if !task.detail.isEmpty {
                        Text(task.detail)
                            .font(.system(size: 13))
                            .foregroundColor(Color(red: 226/255, green: 232/255, blue: 240/255))
                            .lineSpacing(3.5)
                            .lineLimit(8)
                            .textSelection(.enabled)
                    } else if !task.summary.isEmpty {
                        Text(task.summary)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(task.state == "error" ? Color(red: 252/255, green: 165/255, blue: 165/255) : Color(red: 167/255, green: 243/255, blue: 208/255))
                    }

                    HStack(spacing: 10) {
                        if !task.detail.isEmpty {
                            Button {
                                UIPasteboard.general.string = task.detail
                                HapticManager.trigger("success")
                                client.showToast("已复制结果")
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(Color(red: 203/255, green: 213/255, blue: 225/255))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                client.aiResultDetail = task.detail
                                client.aiLastCommand = task.command
                                client.aiEngine = task.engine
                                showAIDetailSheet = true
                            } label: {
                                Label("展开全文", systemImage: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(Color(red: 196/255, green: 181/255, blue: 253/255))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color(red: 124/255, green: 58/255, blue: 237/255).opacity(0.22), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer()

                        Button {
                            HapticManager.trigger("light")
                            showAIHistorySheet = false
                        } label: {
                            HStack(spacing: 3) {
                                Text("回到电脑画面")
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .bold))
                            }
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    isRunning ? engineColor.opacity(0.45) : Color.white.opacity(0.09),
                    lineWidth: isRunning ? 1.1 : 0.8
                )
        )
    }

    /// Default Command-First Remote Entry Bar (Skydive-style Hold-to-Talk + Mid-Task Interrupt & Steer):
    /// Strictly 2 entries — (1) Prominent Voice primary CTA (Hold to speak / Steer mid-task, Tap for keyboard),
    /// (2) Subtle low-key Manual entry beside it.
    private var commandFirstBottomBar: some View {
        let isRunning = client.aiState == "running"
        let isLive = voiceSpeech.isLiveVoiceMode
        let isRecording = voiceSpeech.isListening || isPressingVoiceButton
        let barHeight: CGFloat = isPhoneLandscape ? 42 : 52
        return VStack(spacing: isPhoneLandscape ? 6 : 10) {
            if let anchor = client.aiAnchorPoint {
                HStack(spacing: 6) {
                    Image(systemName: "scope")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(Color(red: 56/255, green: 189/255, blue: 248/255))
                    Text("已锁定屏幕靶点 (\(Int(anchor.x * 100))%, \(Int(anchor.y * 100))%) · 直接说话即操作该处")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)
                    Spacer()
                    Button {
                        client.aiAnchorPoint = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.6))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color(red: 14/255, green: 165/255, blue: 233/255).opacity(0.22), in: Capsule())
                .overlay(Capsule().stroke(Color(red: 56/255, green: 189/255, blue: 248/255).opacity(0.45), lineWidth: 0.8))
            }

            if voiceSpeech.isListening || isLive {
                liveHoldToTalkHUD(isSteer: isRunning)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(spacing: 8) {
                // 1. Prominent Primary Entry: Hold to Speak (or Interrupt & Steer mid-task) / Tap to Type
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(isRecording || isLive ? 0.28 : 0.18))
                            .frame(width: 32, height: 32)
                        if voiceSpeech.isListening || isLive {
                            Image(systemName: holdCancelArmed ? "xmark" : "waveform")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.white)
                        } else if isRunning {
                            ProgressView()
                                .scaleEffect(0.75)
                                .tint(.white)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 14.5, weight: .bold))
                                .foregroundColor(.white)
                        }
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(
                            isLive
                            ? (isRunning ? "Live 实时监听 · 随时张嘴纠偏" : "Live 免按手声控中…")
                            : (voiceSpeech.isListening
                               ? (holdCancelArmed ? "松手取消本次语音" : (isRunning ? "正在听你插话纠偏…" : "正在聆听，松手即发…"))
                               : (isRunning
                                  ? (client.aiEngine == "antigravity" ? "反重力执行中 · 按住插话" : "AI 操控中 · 按住插话纠偏")
                                  : "按住说话"))
                        )
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)

                        if !isPhoneLandscape {
                            Text(
                                isLive
                                ? "说完停顿 1 秒自动执行 · 说「停」立刻刹车"
                                : (voiceSpeech.isListening
                                   ? (holdCancelArmed ? "已进入取消区" : "上滑取消 · 松手立刻发送给 Mac")
                                   : (isRunning ? "随时按住改方向，轻点可打字补充" : "松手直控 Mac · 轻点也可打字"))
                            )
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.82))
                            .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 2)
                }
                .padding(.horizontal, 13)
                .frame(maxWidth: .infinity)
                .frame(height: barHeight)
                .background(
                    LinearGradient(
                        colors: holdCancelArmed
                            ? [Color(red: 220/255, green: 38/255, blue: 38/255), Color(red: 185/255, green: 28/255, blue: 28/255)]
                            : (isLive
                               ? [Color(red: 6/255, green: 182/255, blue: 212/255), Color(red: 14/255, green: 165/255, blue: 233/255)]
                               : (voiceSpeech.isListening
                                  ? [Color(red: 14/255, green: 165/255, blue: 233/255), Color(red: 37/255, green: 99/255, blue: 235/255)]
                                  : (client.aiEngine == "antigravity" && isRunning
                                     ? [Color(red: 109/255, green: 40/255, blue: 217/255), Color(red: 79/255, green: 70/255, blue: 229/255)]
                                     : [Color(red: 37/255, green: 99/255, blue: 235/255), Color(red: 79/255, green: 70/255, blue: 229/255)]))),
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.white.opacity(voiceSpeech.isListening || isLive ? 0.55 : 0.22), lineWidth: voiceSpeech.isListening || isLive ? 1.4 : 0.9)
                )
                .shadow(color: (holdCancelArmed ? Color.red : Color(red: 37/255, green: 99/255, blue: 235/255)).opacity(0.36), radius: voiceSpeech.isListening || isLive ? 16 : 10, y: 3)
                .scaleEffect(isRecording ? 0.985 : 1.0)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            if isLive { return }
                            if !isPressingVoiceButton {
                                isPressingVoiceButton = true
                                holdCancelArmed = false
                                let work = DispatchWorkItem {
                                    guard isPressingVoiceButton else { return }
                                    HapticManager.trigger("heavy")
                                    keyboardOpen = false
                                    voiceInputFocused = false
                                    showVoiceCommandBar = false
                                    voiceSpeech.startListening()
                                }
                                holdRecordWorkItem?.cancel()
                                holdRecordWorkItem = work
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
                            }
                            if voiceSpeech.isListening {
                                let shouldCancel = val.translation.height < -62
                                if shouldCancel != holdCancelArmed {
                                    holdCancelArmed = shouldCancel
                                    HapticManager.trigger(shouldCancel ? "warning" : "light")
                                }
                            }
                        }
                        .onEnded { val in
                            if isLive {
                                if abs(val.translation.height) < 20 && abs(val.translation.width) < 20 {
                                    HapticManager.trigger("light")
                                    voiceSpeech.stopLiveVoiceMode()
                                    client.showToast("已关闭 Live 免按手声控")
                                }
                                return
                            }
                            let wasListening = voiceSpeech.isListening
                            let cancelled = holdCancelArmed
                            holdRecordWorkItem?.cancel()
                            holdRecordWorkItem = nil
                            isPressingVoiceButton = false
                            holdCancelArmed = false

                            if wasListening {
                                let spoken = voiceSpeech.finishListening(cancelled: cancelled)
                                if cancelled {
                                    client.showToast("已取消语音指令")
                                } else if !spoken.isEmpty {
                                    if client.isAIRunningOrPending {
                                        client.sendAISteer(spoken)
                                    } else {
                                        client.sendAICommand(spoken)
                                    }
                                } else if !voiceSpeech.errorMessage.isEmpty {
                                    client.showToast(voiceSpeech.errorMessage)
                                } else {
                                    client.showToast("未识别到语音，请按住稍长一点再说")
                                }
                            } else if abs(val.translation.height) < 20 && abs(val.translation.width) < 20 {
                                // Quick tap -> open keyboard/text composer
                                HapticManager.trigger("medium")
                                keyboardOpen = false
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                    showVoiceCommandBar = true
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                    voiceInputFocused = true
                                }
                            }
                        }
                )

                // 1.5 Compact Quick Shortcuts Menu in Landscape (saves vertical space for full Mac screen!)
                if isPhoneLandscape {
                    Menu {
                        ForEach(Self.desktopVoiceShortcuts) { item in
                            Button {
                                client.sendAICommand(item.command)
                            } label: {
                                Label(item.title, systemImage: item.icon)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundColor(Color(red: 251/255, green: 191/255, blue: 36/255))
                            Text("快捷")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white.opacity(0.92))
                        }
                        .padding(.horizontal, 11)
                        .frame(height: barHeight)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                    }
                }

                // 2. Hands-Free Live Voice Mode toggle (Skydive continuous conversation)
                Button {
                    HapticManager.trigger("medium")
                    keyboardOpen = false
                    voiceInputFocused = false
                    showVoiceCommandBar = false
                    voiceSpeech.toggleLiveVoiceMode()
                    client.showToast(voiceSpeech.isLiveVoiceMode ? "🎙️ Live 免按手声控已开启，直接说话即可" : "已关闭 Live 声控")
                } label: {
                    VStack(spacing: isPhoneLandscape ? 1 : 3) {
                        Image(systemName: isLive ? "waveform.circle.fill" : "waveform")
                            .font(.system(size: isPhoneLandscape ? 13 : 14.5, weight: .bold))
                            .foregroundColor(isLive ? .white : Color(red: 125/255, green: 211/255, blue: 252/255))
                        Text(isLive ? "Live中" : "Live")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(isLive ? .white : Color(red: 125/255, green: 211/255, blue: 252/255))
                    }
                    .frame(width: 52, height: barHeight)
                    .background(
                        isLive
                        ? Color(red: 6/255, green: 182/255, blue: 212/255)
                        : Color(red: 14/255, green: 165/255, blue: 233/255).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color(red: 56/255, green: 189/255, blue: 248/255).opacity(isLive ? 0.85 : 0.32), lineWidth: 0.9)
                    )
                }
                .buttonStyle(CardPressScaleStyle())

                // 3. Low-Key Secondary Entry: Subtle Manual Control toggle
                Button {
                    HapticManager.trigger("light")
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        isManualControlMode = true
                    }
                } label: {
                    VStack(spacing: isPhoneLandscape ? 1 : 3) {
                        Image(systemName: "hand.tap")
                            .font(.system(size: isPhoneLandscape ? 12.5 : 13.5, weight: .medium))
                            .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255).opacity(0.72))
                        Text("手动")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255).opacity(0.68))
                    }
                    .frame(width: 52, height: barHeight)
                    .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.white.opacity(0.075), lineWidth: 0.7)
                    )
                }
                .buttonStyle(CardPressScaleStyle())
            }
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.86), value: voiceSpeech.isListening)
        .animation(.spring(response: 0.25, dampingFraction: 0.86), value: voiceSpeech.isLiveVoiceMode)
    }

    private func liveHoldToTalkHUD(isSteer: Bool) -> some View {
        let isLive = voiceSpeech.isLiveVoiceMode
        let lvl = max(0.12, voiceSpeech.audioLevel)
        let weights: [CGFloat] = [0.45, 0.82, 1.0, 0.78, 0.50]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    ForEach(0..<weights.count, id: \.self) { i in
                        Capsule()
                            .fill(holdCancelArmed ? Color.red : Color(red: 56/255, green: 189/255, blue: 248/255))
                            .frame(width: 3.5, height: max(6, 22 * lvl * weights[i]))
                    }
                }
                .frame(height: 22)

                Text(
                    isLive
                    ? (isSteer ? "Live 实时纠偏 · 说「停」即刹车" : "Live 免按手声控 · 说完自动发")
                    : (holdCancelArmed ? "松手取消" : (isSteer ? "插话纠偏 · 实时转写" : "语音直控 · 实时转写"))
                )
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(holdCancelArmed ? Color(red: 252/255, green: 165/255, blue: 165/255) : Color(red: 125/255, green: 211/255, blue: 252/255))

                Spacer()

                Text(isLive ? "点按钮关闭" : "上滑取消")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.55))
            }

            Text(voiceSpeech.liveTranscript.isEmpty ? (isLive ? "直接开口说出你的指令…" : "请说出你想让 Mac 做的事…") : voiceSpeech.liveTranscript)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(voiceSpeech.liveTranscript.isEmpty ? Color.white.opacity(0.45) : .white)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .background(Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.95), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke((holdCancelArmed ? Color.red : Color(red: 56/255, green: 189/255, blue: 248/255)).opacity(0.55), lineWidth: 1.1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 14, y: 6)
    }

    /// Expanded Manual Control Dock (opened via the subtle "手动" button): 返回指令 · 应用 · 相册 · 抽屉
    private var uuBottomFourButtonDock: some View {
        HStack(spacing: 8) {
            // Return to Command-First mode
            Button {
                HapticManager.trigger("light")
                if client.isPortraitMode {
                    client.setDisplayMode(portrait: false)
                }
                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                    isManualControlMode = false
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                    Text("指令")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(
                    LinearGradient(
                        colors: [Color(red: 37/255, green: 99/255, blue: 235/255), Color(red: 79/255, green: 70/255, blue: 229/255)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
            }
            .buttonStyle(CardPressScaleStyle())

            dockButton(icon: "square.grid.2x2.fill", title: "应用", tint: Color(red: 56/255, green: 189/255, blue: 248/255)) {
                HapticManager.trigger("light")
                client.refreshApps()
                showAppsSheet = true
            }

            PhotosPicker(selection: $selectedPhoto, matching: .images) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(Color(red: 96/255, green: 165/255, blue: 250/255))
                    .frame(width: 46, height: 44)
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

    // MARK: - AI Command Composer (uses user's own IME voice-to-text / keyboard directly)

    private func submitVoiceAICommand() {
        let text = voiceCommandDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            client.showToast("请先输入或用输入法语音转出指令")
            return
        }
        voiceInputFocused = false
        showVoiceCommandBar = false
        voiceCommandDraft = ""
        if client.isAIRunningOrPending {
            client.sendAISteer(text)
        } else {
            client.sendAICommand(text)
        }
    }

    private var voiceAICommandBar: some View {
        let trimmed = voiceCommandDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(Color(red: 56/255, green: 189/255, blue: 248/255))
                Text("输入法语音转文字或打字，回车/点「执行」自动操机")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !trimmed.isEmpty {
                    Button("清空") {
                        HapticManager.trigger("light")
                        voiceCommandDraft = ""
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                }
                Button {
                    HapticManager.trigger("light")
                    voiceInputFocused = false
                    showVoiceCommandBar = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                }
            }

            // Recent command chips (shown cleanly only when draft is empty; 1 tap executes immediately!)
            if trimmed.isEmpty && !client.aiRecentCommands.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(client.aiRecentCommands, id: \.self) { recent in
                            Button {
                                voiceCommandDraft = recent
                                submitVoiceAICommand()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundColor(Color(red: 96/255, green: 165/255, blue: 250/255))
                                    Text(recent)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundColor(Color(red: 226/255, green: 232/255, blue: 240/255))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5.5)
                                .background(Color(red: 30/255, green: 41/255, blue: 59/255), in: Capsule())
                                .overlay(Capsule().stroke(Color(red: 71/255, green: 85/255, blue: 105/255).opacity(0.75), lineWidth: 0.7))
                            }
                            .buttonStyle(CardPressScaleStyle())
                        }
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    "",
                    text: $voiceCommandDraft,
                    prompt: Text("例如：把桌面最新文件发我手机 / 粘贴手机剪贴板 / 分屏…").foregroundColor(Color(red: 100/255, green: 116/255, blue: 139/255)),
                    axis: .vertical
                )
                .lineLimit(1...4)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.white)
                .tint(Color(red: 56/255, green: 189/255, blue: 248/255))
                .focused($voiceInputFocused)
                .submitLabel(.send)
                .onSubmit { submitVoiceAICommand() }
                .onChange(of: voiceCommandDraft) { newVal in
                    // SwiftUI vertical TextField inserts '\n' on keyboard Send/Return; submit cleanly when user hits Return!
                    if newVal.hasSuffix("\n") && !newVal.dropLast().contains("\n") {
                        let cleaned = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty {
                            voiceCommandDraft = cleaned
                            submitVoiceAICommand()
                        } else {
                            voiceCommandDraft = ""
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(red: 30/255, green: 41/255, blue: 59/255), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color(red: 71/255, green: 85/255, blue: 105/255), lineWidth: 0.9)
                )

                Button {
                    submitVoiceAICommand()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 15, weight: .bold))
                        Text("执行")
                            .font(.system(size: 13.5, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(
                        trimmed.isEmpty
                        ? AnyShapeStyle(Color(red: 51/255, green: 65/255, blue: 85/255))
                        : AnyShapeStyle(LinearGradient(
                            colors: [Color(red: 37/255, green: 99/255, blue: 235/255), Color(red: 79/255, green: 70/255, blue: 229/255)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )),
                        in: Capsule()
                    )
                }
                .disabled(trimmed.isEmpty)
                .buttonStyle(CardPressScaleStyle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.97))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(red: 56/255, green: 189/255, blue: 248/255).opacity(0.28))
                .frame(height: 1)
        }
    }

    private var aiOperatorStatusBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                switch client.aiState {
                case "running":
                    ProgressView()
                        .scaleEffect(0.78)
                        .tint(Color(red: 56/255, green: 189/255, blue: 248/255))
                case "confirm":
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(Color(red: 251/255, green: 191/255, blue: 36/255))
                case "done":
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(Color(red: 52/255, green: 211/255, blue: 153/255))
                case "error":
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Color(red: 248/255, green: 113/255, blue: 113/255))
                default:
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    if client.aiState == "running" {
                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            let sec = max(0, Int(context.date.timeIntervalSince(client.aiStartedAt ?? context.date)))
                            let stepTag = client.aiStep > 0 ? "第 \(client.aiStep) 步 · \(sec)s" : "\(sec)s"
                            let titlePrefix = client.aiEngine == "antigravity"
                                ? "谷歌反重力执行中 · \(stepTag)（不占鼠标）"
                                : "AI 操作中 · \(stepTag)（碰屏幕可随时接管）"
                            Text(titlePrefix)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(client.aiEngine == "antigravity"
                                    ? Color(red: 196/255, green: 181/255, blue: 253/255)
                                    : Color(red: 148/255, green: 163/255, blue: 184/255))
                        }
                    } else if client.aiState == "confirm" {
                        Text("需确认高风险操作")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(Color(red: 251/255, green: 191/255, blue: 36/255))
                    } else if client.aiState == "done" && client.aiEngine == "antigravity" {
                        Text("谷歌反重力已完成")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(Color(red: 167/255, green: 139/255, blue: 250/255))
                    }
                    Text(client.aiState == "confirm" && !client.aiRiskReason.isEmpty ? client.aiRiskReason : client.aiStatusMessage)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                if client.aiState == "running" {
                    Button {
                        client.cancelAICommand()
                    } label: {
                        Text("停止")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color(red: 220/255, green: 38/255, blue: 38/255), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else if client.aiState != "confirm" {
                    HStack(spacing: 4) {
                        if !client.aiResultDetail.isEmpty {
                            Button {
                                HapticManager.trigger("light")
                                showAIDetailSheet = true
                            } label: {
                                Text("看详情")
                                    .font(.system(size: 11.5, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color(red: 124/255, green: 58/255, blue: 237/255), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        if client.aiState == "error" && !client.aiLastCommand.isEmpty {
                            Button {
                                client.sendAICommand(client.aiLastCommand)
                            } label: {
                                Text("重试")
                                    .font(.system(size: 11.5, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color(red: 37/255, green: 99/255, blue: 235/255), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        Button {
                            client.dismissAIStatus()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(Color(red: 148/255, green: 163/255, blue: 184/255))
                                .padding(6)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if client.aiState == "confirm" {
                HStack(spacing: 8) {
                    Button {
                        client.respondAIConfirm(approved: false)
                    } label: {
                        Text("取消")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Color(red: 51/255, green: 65/255, blue: 85/255), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        client.respondAIConfirm(approved: true)
                    } label: {
                        Text("确认执行")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Color(red: 251/255, green: 191/255, blue: 36/255), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(Color(red: 15/255, green: 23/255, blue: 42/255).opacity(0.94), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(
                    client.aiState == "confirm"
                    ? Color(red: 251/255, green: 191/255, blue: 36/255).opacity(0.55)
                    : Color.white.opacity(0.14),
                    lineWidth: 0.9
                )
        )
        .shadow(color: Color.black.opacity(0.32), radius: 14, y: 6)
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
                HStack(spacing: 10) {
                    HubBrandLogo(size: 32)
                    Text("声控远程")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                    Spacer()
                    Button("服务器设置") {
                        onOpenSettings()
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(accent)
                }
                .padding(.top, 12)

                VStack(alignment: .leading, spacing: 2) {
                    Text("远在千里，")
                        .font(.system(size: 36, weight: .heavy))
                        .foregroundColor(Color(red: 15/255, green: 23/255, blue: 42/255))
                    Text("开口即控。")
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
