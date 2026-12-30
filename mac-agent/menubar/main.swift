import AppKit
import ApplicationServices
import CoreImage
import Foundation
import SwiftUI

// MARK: - Shared Host Config & Live Status Models

struct HostConfigModel: Codable, Equatable {
    var device_id: String
    var device_name: String
    var pair_password: String
    var lan_port: Int
    var signal_server: String
    var server_password: String
    var ai_api_key: String
    var ai_base_url: String
    var ai_model: String
    var ai_workdir: String

    static func generateNineDigits() -> String {
        let num = Int.random(in: 100_000_000...999_999_999)
        return String(num)
    }

    static func generatePassword(length: Int = 8) -> String {
        let chars = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
        return String((0..<length).map { _ in chars.randomElement()! })
    }

    static func defaultDeviceName() -> String {
        let h = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return h.replacingOccurrences(of: ".local", with: "")
    }

    static func createDefault() -> HostConfigModel {
        HostConfigModel(
            device_id: generateNineDigits(),
            device_name: defaultDeviceName(),
            pair_password: generatePassword(),
            lan_port: 19765,
            signal_server: "",
            server_password: "",
            ai_api_key: "",
            ai_base_url: "",
            ai_model: "",
            ai_workdir: ""
        )
    }

    var formattedDeviceID: String {
        let digits = device_id.filter { !$0.isWhitespace && $0 != "-" }
        guard digits.count == 9 else { return digits }
        let a = digits.prefix(3)
        let b = digits.dropFirst(3).prefix(3)
        let c = digits.dropFirst(6)
        return "\(a) \(b) \(c)"
    }
}

final class HostStateStore: ObservableObject {
    @Published var config: HostConfigModel = .createDefault()
    @Published var cloudOnline: Bool = false
    @Published var inSession: Bool = false
    @Published var paused: Bool = false
    @Published var stale: Bool = false
    @Published var codec: String = ""
    @Published var version: String = "v2.1.0"
    @Published var lanIP: String = ""
    @Published var lanPort: Int = 19765
    @Published var antigravityInstalled: Bool = false
    @Published var hasScreenRecording: Bool = false
    @Published var hasAccessibility: Bool = false
    @Published var toastText: String = ""

    @Published var selectedTab: Int = 0
    @Published var draftName: String = ""
    @Published var draftServer: String = ""
    @Published var draftServerPass: String = ""
    @Published var draftAIKey: String = ""
    @Published var draftAIBase: String = ""
    @Published var showAdvancedSelfHost: Bool = false

    func syncDrafts() {
        draftName = config.device_name
        draftServer = config.signal_server
        draftServerPass = config.server_password
        draftAIKey = config.ai_api_key
        draftAIBase = config.ai_base_url
    }

    var onConfigSaved: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onRestartAgent: (() -> Void)?

    var pairingURLString: String {
        var comps = URLComponents()
        comps.scheme = "myremote"
        comps.host = "pair"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "id", value: config.device_id),
            URLQueryItem(name: "pass", value: config.pair_password),
            URLQueryItem(name: "name", value: config.device_name),
        ]
        if !lanIP.isEmpty && lanPort > 0 {
            items.append(URLQueryItem(name: "lan", value: "\(lanIP):\(lanPort)"))
        }
        let srv = config.signal_server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !srv.isEmpty {
            items.append(URLQueryItem(name: "server", value: srv))
        }
        comps.queryItems = items
        return comps.string ?? "myremote://pair?id=\(config.device_id)&pass=\(config.pair_password)"
    }

    func showToast(_ msg: String) {
        toastText = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            if self?.toastText == msg {
                self?.toastText = ""
            }
        }
    }

    func refreshPermissions() {
        hasScreenRecording = CGPreflightScreenCaptureAccess()
        hasAccessibility = AXIsProcessTrusted()
    }
}

// MARK: - Crisp Native QR Code Generator

enum QRCodeBuilder {
    static func makeImage(from text: String, size: CGFloat = 220) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ciImg = filter.outputImage else { return nil }
        let scaleX = size / ciImg.extent.width
        let scaleY = size / ciImg.extent.height
        let scaled = ciImg.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        let rep = NSCIImageRep(ciImage: scaled)
        let nsImg = NSImage(size: rep.size)
        nsImg.addRepresentation(rep)
        return nsImg
    }
}

// MARK: - Native Pairing & Settings Window UI

struct MyRemoteHostWindowView: View {
    @ObservedObject var store: HostStateStore

    private let accent = Color(red: 10/255, green: 132/255, blue: 255/255)

    var body: some View {
        VStack(spacing: 0) {
            // Top Header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 38/255, green: 153/255, blue: 255/255), Color(red: 0/255, green: 85/255, blue: 212/255)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 42, height: 42)
                    Image(systemName: "waveform")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("声控远程 · Mac 被控端")
                        .font(.system(size: 15.5, weight: .bold))
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.paused ? Color.orange : (store.lanPort > 0 || store.cloudOnline ? Color.green : Color.gray))
                            .frame(width: 7, height: 7)
                        Text(statusSummary)
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                Picker("", selection: $store.selectedTab) {
                    Text("扫码配对").tag(0)
                    Text("网络与 AI").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Color(NSColor.controlBackgroundColor))

            Divider()

            if store.selectedTab == 0 {
                pairingTab
            } else {
                settingsTab
            }
        }
        .frame(width: 520, height: 480)
        .overlay(alignment: .bottom) {
            if !store.toastText.isEmpty {
                Text(store.toastText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.84), in: Capsule())
                    .padding(.bottom, 14)
            }
        }
        .onAppear {
            store.syncDrafts()
            store.refreshPermissions()
        }
    }

    private var statusSummary: String {
        if store.paused { return "已暂停被控连接" }
        if store.inSession { return "远程连接中 \(store.codec.isEmpty ? "" : "(\(store.codec))")" }
        if store.cloudOnline && store.lanPort > 0 {
            return "局域网直连 + 云端在线 (\(store.lanIP):\(store.lanPort))"
        }
        if store.lanPort > 0 {
            return "局域网零服务器直连就绪 (\(store.lanIP.isEmpty ? "本机" : store.lanIP):\(store.lanPort))"
        }
        return "正在启动本地服务…"
    }

    private var pairingTab: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 20) {
                // QR Code Card
                VStack(spacing: 8) {
                    if let qr = QRCodeBuilder.makeImage(from: store.pairingURLString, size: 184) {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 184, height: 184)
                            .padding(10)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.black.opacity(0.08), lineWidth: 1))
                    }
                    Text("手机打开「声控远程」扫一扫")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.secondary)
                }

                // Credentials & Quick Actions
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("本机 9 位设备码")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.secondary)
                        Text(store.config.formattedDeviceID)
                            .font(.system(size: 24, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("配对密码")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.secondary)
                        HStack(spacing: 8) {
                            Text(store.config.pair_password)
                                .font(.system(size: 20, weight: .bold, design: .monospaced))
                                .foregroundColor(accent)
                                .textSelection(.enabled)
                            Button {
                                store.config.pair_password = HostConfigModel.generatePassword()
                                store.onConfigSaved?()
                                store.showToast("已生成新配对密码并重启服务")
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                            .help("更换随机配对密码")
                        }
                    }

                    HStack(spacing: 8) {
                        Button("复制设备码与密码") {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString("设备码：\(store.config.formattedDeviceID)\n配对密码：\(store.config.pair_password)", forType: .string)
                            store.showToast("已复制到剪贴板")
                        }
                        .buttonStyle(.borderedProminent)

                        Button(store.paused ? "恢复连接" : "暂停连接") {
                            store.onTogglePause?()
                        }
                        .buttonStyle(.bordered)
                    }

                    Text("同 Wi-Fi 下无需配置服务器，手机会自动发现本机或扫码秒连；如需 5G 外网远程，可在「网络与 AI」填写信令服务器地址。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, 6)

            Divider()

            // System Permissions Checklist
            VStack(alignment: .leading, spacing: 8) {
                Text("系统权限自检（首次运行需勾选以下两项）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)

                HStack(spacing: 12) {
                    permissionBadge(
                        title: "录屏与系统录音",
                        granted: store.hasScreenRecording,
                        actionTitle: "去授权",
                        action: {
                            CGRequestScreenCaptureAccess()
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    )
                    permissionBadge(
                        title: "辅助功能（键鼠与声控）",
                        granted: store.hasAccessibility,
                        actionTitle: "去授权",
                        action: {
                            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                            AXIsProcessTrustedWithOptions(opts)
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    )
                }
            }

            Spacer(minLength: 0)
        }
        .padding(20)
    }

    private func permissionBadge(title: String, granted: Bool, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(granted ? .green : .orange)
            Text(title)
                .font(.system(size: 12, weight: .medium))
            Spacer()
            if !granted {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                Text("已就绪")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.green)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private var settingsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("设备与外网远程") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("电脑名称")
                                .frame(width: 90, alignment: .leading)
                            TextField("例如：我的 MacBook Pro", text: $store.draftName)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack {
                            Text("信令服务器")
                                .frame(width: 90, alignment: .leading)
                            TextField("选填，留空即纯局域网/Tailscale 零服务器直连", text: $store.draftServer)
                                .textFieldStyle(.roundedBorder)
                        }
                        DisclosureGroup("自建单密码私服设置（可选）", isExpanded: $store.showAdvancedSelfHost) {
                            HStack {
                                Text("服务器密码")
                                    .frame(width: 90, alignment: .leading)
                                SecureField("留空则使用设备码公共 P2P 配对模式", text: $store.draftServerPass)
                                    .textFieldStyle(.roundedBorder)
                            }
                            .padding(.top, 6)
                        }
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    }
                    .padding(6)
                }

                GroupBox("声控 AI 引擎") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "bolt.fill").foregroundColor(.blue)
                            Text("0ms 极速规则（打开应用、搜网页、滚动、快捷键）：内置免 Key")
                                .font(.system(size: 12))
                        }
                        HStack {
                            Image(systemName: store.antigravityInstalled ? "checkmark.circle.fill" : "sparkles")
                                .foregroundColor(store.antigravityInstalled ? .green : .secondary)
                            Text(store.antigravityInstalled
                                 ? "本地智能体（谷歌反重力 agy）：已自动检测并启用"
                                 : "本地智能体（谷歌反重力 agy）：未安装（安装后自动识别启用）")
                                .font(.system(size: 12))
                        }
                        Divider()
                        Text("视觉代理 API Key（选填，用于手机语音看屏点击）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.secondary)
                        HStack {
                            Text("API Key")
                                .frame(width: 90, alignment: .leading)
                            SecureField("支持硅基流动 / OpenAI 兼容 Key（sk-...）", text: $store.draftAIKey)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack {
                            Text("API 地址")
                                .frame(width: 90, alignment: .leading)
                            TextField("选填，默认 https://api.siliconflow.cn/v1", text: $store.draftAIBase)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    .padding(6)
                }

                HStack {
                    Spacer()
                    Button("保存并应用设置") {
                        store.config.device_name = store.draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? HostConfigModel.defaultDeviceName()
                            : store.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.config.signal_server = store.draftServer.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.config.server_password = store.draftServerPass.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.config.ai_api_key = store.draftAIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.config.ai_base_url = store.draftAIBase.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.onConfigSaved?()
                        store.showToast("设置已保存，正在应用并重启服务…")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(18)
        }
    }
}

// MARK: - Skydive-Style On-Screen AI Cursor & Target Ring Overlay

private final class AIOverlayRingView: NSView {
    var labelText: String = ""
    var accentColor: NSColor = NSColor(calibratedRed: 0.04, green: 0.52, blue: 1.0, alpha: 1.0)

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        let center = NSPoint(x: bounds.midX, y: bounds.midY + 14)

        // Outer soft halo
        let outerRect = NSRect(x: center.x - 28, y: center.y - 28, width: 56, height: 56)
        accentColor.withAlphaComponent(0.18).setFill()
        NSBezierPath(ovalIn: outerRect).fill()

        // Crisp glowing ring
        let ringRect = NSRect(x: center.x - 19, y: center.y - 19, width: 38, height: 38)
        let ring = NSBezierPath(ovalIn: ringRect)
        ring.lineWidth = 3.0
        accentColor.setStroke()
        ring.stroke()

        // Inner precision dot
        let dotRect = NSRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        accentColor.setStroke()
        let dotStroke = NSBezierPath(ovalIn: dotRect)
        dotStroke.lineWidth = 1.6
        dotStroke.stroke()

        // Floating pill label underneath the ring
        if !labelText.isEmpty {
            let text = "✦ \(labelText)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let sz = text.size(withAttributes: attrs)
            let pillW = min(bounds.width - 8, sz.width + 18)
            let pillH: CGFloat = 22
            let pillRect = NSRect(x: center.x - pillW / 2, y: 4, width: pillW, height: pillH)
            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
            NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.88).setFill()
            pillPath.fill()
            accentColor.withAlphaComponent(0.65).setStroke()
            pillPath.lineWidth = 1.0
            pillPath.stroke()
            text.draw(at: NSPoint(x: pillRect.minX + (pillW - sz.width) / 2, y: pillRect.minY + 3.5), withAttributes: attrs)
        }
    }
}

private final class AIOverlayHUDController {
    private var panel: NSPanel?
    private var ringView: AIOverlayRingView?
    private var hideWorkItem: DispatchWorkItem?

    func showCue(cgX: Double, cgY: Double, label: String, kind: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let panelW: CGFloat = 220
            let panelH: CGFloat = 96
            let primaryH = NSScreen.screens.first?.frame.height ?? 900
            let appKitY = primaryH - CGFloat(cgY)
            // Ring center is at (panelW/2, panelH/2 + 14)
            let origin = NSPoint(x: CGFloat(cgX) - panelW / 2, y: appKitY - (panelH / 2 + 14))

            if self.panel == nil {
                let p = NSPanel(
                    contentRect: NSRect(origin: origin, size: NSSize(width: panelW, height: panelH)),
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                p.isOpaque = false
                p.backgroundColor = .clear
                p.hasShadow = false
                p.ignoresMouseEvents = true
                p.level = .statusBar
                p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
                let rv = AIOverlayRingView(frame: NSRect(x: 0, y: 0, width: panelW, height: panelH))
                p.contentView = rv
                self.panel = p
                self.ringView = rv
            }

            guard let p = self.panel, let rv = self.ringView else { return }
            rv.labelText = label
            if kind == "type" {
                rv.accentColor = NSColor(calibratedRed: 0.48, green: 0.36, blue: 0.96, alpha: 1.0)
            } else {
                rv.accentColor = NSColor(calibratedRed: 0.04, green: 0.52, blue: 1.0, alpha: 1.0)
            }
            rv.needsDisplay = true
            p.setFrameOrigin(origin)
            p.alphaValue = 0.0
            p.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                p.animator().alphaValue = 1.0
            }

            self.hideWorkItem?.cancel()
            let item = DispatchWorkItem { [weak p] in
                guard let p else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.35
                    p.animator().alphaValue = 0.0
                }, completionHandler: {
                    if p.alphaValue <= 0.05 {
                        p.orderOut(nil)
                    }
                })
            }
            self.hideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.15, execute: item)
        }
    }
}

// MARK: - App Delegate (MenuBar + Bonjour Advertising + Agent Supervision)

final class MyRemoteMenuBarDelegate: NSObject, NSApplicationDelegate, NetServiceDelegate {
    private var statusItem: NSStatusItem!
    private var statusTitleItem: NSMenuItem!
    private var pauseItem: NSMenuItem!
    private var timer: Timer?
    private var lastIconState: (online: Bool, inSession: Bool, paused: Bool)?

    private let store = HostStateStore()
    private let overlayHUD = AIOverlayHUDController()
    private var pairingWindow: NSWindow?
    private var managedAgentProcess: Process?
    private var bonjourService: NetService?
    private var publishedBonjourKey: String = ""

    private var supportDirURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("MyRemote", isDirectory: true)
    }

    private var statusFileURL: URL { supportDirURL.appendingPathComponent("status.json") }
    private var configFileURL: URL { supportDirURL.appendingPathComponent("host-config.json") }
    private var pausedFileURL: URL { supportDirURL.appendingPathComponent("paused") }

    private func ensureSupportDir() {
        let fm = FileManager.default
        try? fm.createDirectory(at: supportDirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDirURL.path)
    }

    private func loadOrCreateConfig() -> HostConfigModel {
        ensureSupportDir()
        if let raw = try? Data(contentsOf: configFileURL),
           let cfg = try? JSONDecoder().decode(HostConfigModel.self, from: raw),
           !cfg.device_id.isEmpty, !cfg.pair_password.isEmpty {
            return cfg
        }
        let fresh = HostConfigModel.createDefault()
        saveConfig(fresh)
        return fresh
    }

    private func saveConfig(_ cfg: HostConfigModel) {
        ensureSupportDir()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let raw = try? enc.encode(cfg) {
            try? raw.write(to: configFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFileURL.path)
        }
    }

    private func isAgentProcessRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-u", "\(getuid())", "-x", "myremote-agent"]
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private func ensureManagedAgentRunning(forceRestart: Bool = false) {
        if forceRestart {
            if let proc = managedAgentProcess, proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
                managedAgentProcess = nil
            } else {
                // If managed by launchd, kickstart it
                let uid = getuid()
                let kick = Process()
                kick.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                kick.arguments = ["kickstart", "-k", "gui/\(uid)/com.myremote.agent"]
                try? kick.run()
                kick.waitUntilExit()
                if kick.terminationStatus == 0 {
                    return
                }
            }
        }

        if isAgentProcessRunning() {
            return
        }

        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let agentURL = exeURL.appendingPathComponent("myremote-agent")
        guard FileManager.default.isExecutableFile(atPath: agentURL.path) else { return }

        let proc = Process()
        proc.executableURL = agentURL
        proc.arguments = ["-managed"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            managedAgentProcess = proc
        } catch {
            NSLog("[menubar] failed to start bundled myremote-agent: \(error)")
        }
    }

    private func updateBonjourService(name: String, deviceID: String, port: Int) {
        guard port > 0 else { return }
        let key = "\(name)|\(deviceID)|\(port)"
        if key == publishedBonjourKey && bonjourService != nil { return }
        publishedBonjourKey = key
        bonjourService?.stop()
        let svc = NetService(domain: "local.", type: "_myremote._tcp.", name: name, port: Int32(port))
        let txtDict: [String: Data] = [
            "id": Data(deviceID.utf8),
            "name": Data(name.utf8),
            "v": Data("2.1.0".utf8),
        ]
        svc.setTXTRecord(NetService.data(fromTXTRecord: txtDict))
        svc.delegate = self
        svc.publish()
        bonjourService = svc
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ensureSupportDir()
        store.config = loadOrCreateConfig()

        store.onConfigSaved = { [weak self] in
            guard let self else { return }
            self.saveConfig(self.store.config)
            self.ensureManagedAgentRunning(forceRestart: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.refreshStatus()
            }
        }
        store.onTogglePause = { [weak self] in self?.togglePause() }
        store.onRestartAgent = { [weak self] in self?.restartAgent() }

        let launchedInBackground = CommandLine.arguments.contains("--background")
        if !launchedInBackground {
            ensureManagedAgentRunning(forceRestart: false)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon(online: true, inSession: false, paused: false)

        let menu = NSMenu()
        statusTitleItem = NSMenuItem(title: "声控远程 · 正在检测…", action: nil, keyEquivalent: "")
        statusTitleItem.isEnabled = false
        menu.addItem(statusTitleItem)
        menu.addItem(.separator())

        let pairItem = NSMenuItem(title: "📱 配对二维码与设置…", action: #selector(openPairingWindow), keyEquivalent: ",")
        pairItem.target = self
        menu.addItem(pairItem)

        pauseItem = NSMenuItem(title: "暂停被控连接", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let restartItem = NSMenuItem(title: "重启被控服务", action: #selector(restartAgent), keyEquivalent: "")
        restartItem.target = self
        menu.addItem(restartItem)

        menu.addItem(.separator())

        let siteItem = NSMenuItem(title: "开源项目主页 (GitHub)", action: #selector(openWebsite), keyEquivalent: "")
        siteItem.target = self
        menu.addItem(siteItem)

        let quitItem = NSMenuItem(title: "退出声控远程被控端", action: #selector(quitMenuBar), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        refreshStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }

        if !launchedInBackground {
            openPairingWindow()
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleAIOverlayNotification(_:)),
            name: Notification.Name("com.myremote.ai.overlay"),
            object: nil
        )
    }

    @objc private func handleAIOverlayNotification(_ note: Notification) {
        guard let info = note.userInfo,
              let x = (info["x"] as? NSNumber)?.doubleValue,
              let y = (info["y"] as? NSNumber)?.doubleValue else { return }
        let label = (info["label"] as? String) ?? ""
        let kind = (info["kind"] as? String) ?? "click"
        overlayHUD.showCue(cgX: x, cgY: y, label: label, kind: kind)
    }

    func applicationWillTerminate(_ notification: Notification) {
        bonjourService?.stop()
        if let proc = managedAgentProcess, proc.isRunning {
            proc.terminate()
        }
    }

    @objc private func openPairingWindow() {
        store.config = loadOrCreateConfig()
        store.refreshPermissions()
        refreshStatus()

        if let win = pairingWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(rootView: MyRemoteHostWindowView(store: store))
        let win = NSWindow(contentViewController: hosting)
        win.title = "声控远程 · MyRemote Host"
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.isReleasedWhenClosed = false
        win.center()
        pairingWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func updateIcon(online: Bool, inSession: Bool, paused: Bool) {
        if let prev = lastIconState,
           prev.online == online, prev.inSession == inSession, prev.paused == paused {
            return
        }
        lastIconState = (online, inSession, paused)
        guard let btn = statusItem.button else { return }
        let symbolName = paused ? "pause.circle.fill" : (inSession ? "display.2" : "desktopcomputer")
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MyRemote") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
            btn.image = img.withSymbolConfiguration(cfg)
            btn.image?.isTemplate = !inSession && !paused
            btn.contentTintColor = paused ? .systemOrange : (inSession ? .systemGreen : nil)
        }
    }

    private func refreshStatus() {
        let paused = FileManager.default.fileExists(atPath: pausedFileURL.path)
        pauseItem.title = paused ? "▶ 恢复被控连接" : "⏸ 暂停被控连接"

        var online = false
        var inSession = false
        var version = "v2.1.0"
        var codec = ""
        var stale = false
        var lanPort = 0
        var lanIP = ""
        var agyInstalled = false

        if let data = try? Data(contentsOf: statusFileURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            online = (obj["online"] as? Bool) ?? false
            inSession = (obj["in_session"] as? Bool) ?? false
            version = (obj["version"] as? String) ?? "v2.1.0"
            codec = (obj["codec"] as? String) ?? ""
            lanPort = (obj["lan_port"] as? Int) ?? 0
            lanIP = (obj["lan_ip"] as? String) ?? ""
            agyInstalled = (obj["antigravity_installed"] as? Bool) ?? false
            if let updatedAt = obj["updated_at"] as? TimeInterval {
                stale = Date().timeIntervalSince1970 - updatedAt > 150
            }
        }
        if stale {
            online = false
            inSession = false
            lanPort = 0
        }

        store.cloudOnline = online
        store.inSession = inSession
        store.paused = paused
        store.stale = stale
        store.version = version
        store.codec = codec
        store.lanPort = lanPort
        store.lanIP = lanIP
        store.antigravityInstalled = agyInstalled
        store.refreshPermissions()

        if lanPort > 0 && !paused {
            updateBonjourService(name: store.config.device_name, deviceID: store.config.device_id, port: lanPort)
        }

        let isReady = online || lanPort > 0
        updateIcon(online: isReady, inSession: inSession, paused: paused)

        if paused {
            statusTitleItem.title = "🟠 声控远程 \(version) · 已暂停被控"
        } else if inSession {
            let tag = codec.isEmpty ? "" : " · \(codec)"
            statusTitleItem.title = "🟢 声控远程 \(version) · 远程控制中\(tag)"
        } else if online && lanPort > 0 {
            statusTitleItem.title = "🔵 声控远程 \(version) · 局域网 + 云端在线"
        } else if lanPort > 0 {
            statusTitleItem.title = "🟢 声控远程 \(version) · 局域网直连就绪"
        } else if stale {
            statusTitleItem.title = "⚪ 声控远程 \(version) · 服务未启动"
        } else {
            statusTitleItem.title = "⚪ 声控远程 \(version) · 正在启动…"
        }
    }

    @objc private func togglePause() {
        ensureSupportDir()
        let path = pausedFileURL.path
        if FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.removeItem(atPath: path)
        } else {
            FileManager.default.createFile(atPath: path, contents: Data("1".utf8), attributes: [.posixPermissions: 0o600])
        }
        refreshStatus()
    }

    @objc private func restartAgent() {
        ensureManagedAgentRunning(forceRestart: true)
    }

    @objc private func openWebsite() {
        if let url = URL(string: "https://github.com/haidong-dev/MyRemote") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitMenuBar() {
        NSApp.terminate(nil)
    }
}

@main
struct MyRemoteMenuBarMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = MyRemoteMenuBarDelegate()
        app.delegate = delegate
        app.run()
    }
}
