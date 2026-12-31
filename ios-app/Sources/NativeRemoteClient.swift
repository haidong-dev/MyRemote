import Foundation
import SwiftUI
import UIKit
import WebRTC
import Network
import Photos
import ActivityKit
import AVFoundation
import Security
import UniformTypeIdentifiers

private enum RemoteKeychainStore {
    private static let service = "com.myremote.ios.secrets"

    static func load(account: String, migrateDefaultsKey: String? = nil) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let val = String(data: data, encoding: .utf8), !val.isEmpty {
            if let legacyKey = migrateDefaultsKey, UserDefaults.standard.object(forKey: legacyKey) != nil {
                UserDefaults.standard.removeObject(forKey: legacyKey)
            }
            return val
        }
        // Seamless one-time migration from legacy UserDefaults plaintext storage into Keychain
        if let legacyKey = migrateDefaultsKey,
           let legacyVal = UserDefaults.standard.string(forKey: legacyKey), !legacyVal.isEmpty {
            save(account: account, value: legacyVal)
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return legacyVal
        }
        return ""
    }

    static func save(account: String, value: String) {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(baseQuery as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var attrs = baseQuery
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attrs as CFDictionary, nil)
    }
}

// MARK: - Live Activity Attributes (Dynamic Island 0.5s return)

@available(iOS 16.1, *)
struct RemoteSessionAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var rttMs: Int
        var isCellular: Bool
        var statusText: String
    }
    var deviceName: String
}

// MARK: - Data Models for Pure-Native Remote Mac

struct RemoteDeviceItem: Identifiable, Hashable, Codable {
    let id: String
    let name: String?
    let os: String?
    let width: Int?
    let height: Int?
    let version: String?
    let battery: Int?
    let charging: Bool?

    var displayName: String {
        let n = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? id : n
    }

    var resolutionText: String {
        if let w = width, let h = height, w > 0, h > 0 {
            return "\(w)×\(h)"
        }
        return os ?? "macOS"
    }

    var statusMetaText: String {
        var parts: [String] = [resolutionText]
        if let b = battery, b > 0 {
            parts.append("\(charging == true ? "⚡" : "🔋")\(b)%")
        }
        if let v = version, !v.isEmpty {
            parts.append(v)
        }
        parts.append("在线")
        return parts.joined(separator: " · ")
    }
}

struct IncomingRemoteFile: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
    let size: Int
    let isImage: Bool
    let copiedToClipboard: Bool

    var formattedSize: String {
        if size >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(size) / (1024 * 1024))
        }
        return "\(max(1, size / 1024)) KB"
    }
}

struct RemoteAppItem: Identifiable, Hashable {
    let id: String
    let pid: Int?
    let name: String
    let path: String?
    let active: Bool
}

struct RemoteDisplayItem: Identifiable, Hashable {
    let id: Int
    let index: Int
    let width: Int
    let height: Int
    let isMain: Bool
    let isActive: Bool
}

struct RemoteResolutionItem: Identifiable, Hashable {
    let id: String
    let label: String
    let width: Int
    let height: Int
    let isActive: Bool
}

struct AIOperatorStepItem: Identifiable, Equatable {
    let id: String
    var step: Int
    var action: String
    var status: String
    var thought: String
    var state: String // running | done | confirm | error | cancelled
    let timestamp: Date
}

struct AIOperatorTaskRecord: Identifiable {
    let id: String
    let command: String
    var engine: String // gui | antigravity | fast
    var state: String // running | confirm | done | cancelled | error
    let startedAt: Date
    var finishedAt: Date?
    var steps: [AIOperatorStepItem]
    var summary: String
    var detail: String
    var confirmID: String
    var riskReason: String
}

// MARK: - Pure Native WebRTC & Signaling Engine (Zero WKWebView)

@MainActor
final class NativeRemoteClient: NSObject, ObservableObject {
    @Published var devices: [RemoteDeviceItem] = []
    @Published var signalingConnected: Bool = false
    @Published var needsAuth: Bool = false
    @Published var authError: String = ""

    @Published var activeDevice: RemoteDeviceItem? = nil
    @Published var isSessionActive: Bool = false
    @Published var isConnected: Bool = false
    @Published var isLocalTakeover: Bool = false
    @Published var disconnectReason: String = "" // "takeover" | "network" | "paused"
    @Published var isBackgroundRenderingPaused: Bool = false
    @Published var isMacScreenLocked: Bool = false
    @Published var connectionStatusText: String = "连接中…"
    @Published var isRelay: Bool = false
    @Published var rttMs: Int? = nil
    @Published var fps: Int? = nil
    @Published var mbps: Double? = nil

    @Published var remoteVideoTrack: RTCVideoTrack? = nil
    @Published var videoSize: CGSize = .zero
    @Published var isPortraitMode: Bool = true
    @Published var qualityPreset: String = "ultra"
    @Published var targetFps: Int = 60
    @Published var targetMaxWidth: Int = 2940
    @Published var showRemoteCursor: Bool = true
    var currentCursorPos: CGPoint = CGPoint(x: 0.5, y: 0.5) // Non-published: avoids 120Hz global SwiftUI diff storm!

    @Published var runningApps: [RemoteAppItem] = []
    @Published var allApps: [RemoteAppItem] = []
    @Published var displays: [RemoteDisplayItem] = []
    @Published var displayResolutions: [RemoteResolutionItem] = []
    @Published var recentTransfers: [String] = []
    @Published var requestedZoomScale: CGFloat = 1.0
    @Published var toastText: String = ""
    @Published var keyboardRequestedToken: Int = 0
    @Published var snapshotRequestedToken: Int = 0
    @Published var isCellularNetwork: Bool = false
    @Published var incomingRemoteFile: IncomingRemoteFile? = nil
    @Published var receivingFileProgressText: String = ""
    @Published var activeCodecName: String = "H.264"
    @Published var privacyScreenEnabled: Bool = false
    @Published var audioEnabled: Bool = false
    var suppressAutoKeyboardUntil: Date = .distantPast

    // Voice-to-Text AI Operator state (manual touch always stays active & overrides AI immediately)
    @Published var aiState: String = "idle" // idle | running | confirm | done | cancelled | error
    @Published var aiEngine: String = "gui" // gui | antigravity
    @Published var aiStatusMessage: String = ""
    @Published var aiResultDetail: String = ""
    @Published var aiStep: Int = 0
    @Published var aiMaxSteps: Int = 14
    @Published var aiConfirmID: String = ""
    @Published var aiRiskReason: String = ""
    @Published var aiLastCommand: String = ""
    @Published var aiClickPoint: CGPoint? = nil
    @Published var aiClickCropped: Bool = false
    @Published var aiClickLabel: String = ""
    @Published var aiClickIsHighRisk: Bool = false
    @Published var aiClickToken: Int = 0
    @Published var aiAnchorPoint: CGPoint? = nil
    @Published var aiAnchorCropped: Bool = false
    @Published var queuedPreConnectCommand: String? = nil
    @Published var lastVoiceAnnouncementToken: Int = 0
    @Published var lastVoiceAnnouncementText: String = ""
    @Published var lastVoiceMilestoneToken: Int = 0
    @Published var lastVoiceMilestoneText: String = ""
    @Published var aiStartedAt: Date? = nil
    @Published var aiRecentCommands: [String] = UserDefaults.standard.stringArray(forKey: "myremote_ai_recent_cmds_v1") ?? []
    @Published var aiTaskHistory: [AIOperatorTaskRecord] = []
    @Published var aiActiveTaskID: String = ""
    private var aiAutoDismissTask: Task<Void, Never>? = nil
    private var aiClickClearTask: Task<Void, Never>? = nil

    @Published var savedPassword: String = RemoteKeychainStore.load(account: "myremote_pass", migrateDefaultsKey: "myremote_pass") {
        didSet { RemoteKeychainStore.save(account: "myremote_pass", value: savedPassword) }
    }
    @AppStorage("myremote_portrait_res_id") var savedPortraitResID: String = "portrait_560"
    @AppStorage("myremote_landscape_res_id") var savedLandscapeResID: String = ""
    @AppStorage("myremote_fps") var savedTargetFps: Int = 60
    @AppStorage("myremote_quality") var savedQualityPreset: String = "ultra"
    @AppStorage("myremote_app_zoom_steps") var savedAppZoomSteps: Int = 0
    @AppStorage("myremote_auto_net_quality") var autoNetworkQuality: Bool = true
    @AppStorage("myremote_prefer_hevc") var preferHEVC: Bool = true
    @Published var savedMacUnlockPassword: String = RemoteKeychainStore.load(account: "myremote_mac_unlock_pwd", migrateDefaultsKey: "myremote_mac_unlock_pwd") {
        didSet { RemoteKeychainStore.save(account: "myremote_mac_unlock_pwd", value: savedMacUnlockPassword) }
    }

    private var incomingFileName: String = ""
    private var incomingFileSize: Int = 0
    private var incomingFileIsImage: Bool = false
    private var incomingFileChunks: [String] = []
    private var incomingTransferID: Int = 0
    private var incomingExpectedB64Len: Int = 0
    private var incomingReceivedB64Len: Int = 0
    private var incomingLastProgressPct: Int = -1
    private var incomingTempFiles: [URL] = []

    private let stableControllerID: String = "ios-" + String(UUID().uuidString.prefix(12))
    private var baseURL: URL?
    private var wsSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var wsToken: String = ""
    private var wsTokenExpiresAt: Date = .distantPast
    @Published var activePairedDeviceID: String = UserDefaults.standard.string(forKey: "myremote_paired_device_id") ?? ""
    private var wsPingTask: Task<Void, Never>?
    private var wsReconnectTask: Task<Void, Never>?
    private var wsReconnectScheduledForTask: ObjectIdentifier?
    private var wsReconnectAttempts: Int = 0
    private var pendingSignalQueue: [[String: Any]] = []
    private var statsTask: Task<Void, Never>?
    private var connectWatchdogTask: Task<Void, Never>?
    private var iceRestartWatchdogTask: Task<Void, Never>?
    private var iceDisconnectTask: Task<Void, Never>?
    private var targetOfflineRetryTask: Task<Void, Never>?
    private var displayResTask: Task<Void, Never>?
    private var pathDebounceTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0
    private var activeSessionID: String = ""
    private var sessionStartedAt: Date = .distantPast
    private var offerSentForCurrentPC: Bool = false
    private var pendingLocalCandidates: [[String: Any]] = []
    private var autoRetryCount: Int = 0
    private var pathMonitor: NWPathMonitor?
    private var lastPathSummary: String = ""
    private var liveActivityID: String?
    private var lastLiveActivityUpdateAt: CFTimeInterval = 0

    private var iceServers: [RTCIceServer] = []
    private var iceFetchedAt: Date = .distantPast
    private var iceExpiresAt: Date = .distantPast
    private var pc: RTCPeerConnection?
    private var dc: RTCDataChannel?
    private var fileDC: RTCDataChannel?
    private weak var remoteAudioTrack: RTCAudioTrack?
    private var pendingRemoteCandidates: [RTCIceCandidate] = []
    private var hasAppliedRemoteDesc: Bool = false
    private var lastBytesReceived: UInt64 = 0
    private var lastPairBytesMap: [String: UInt64] = [:]
    private var lastStatsTime: TimeInterval = 0
    private var lastPacketsLost: Int64 = 0
    private var lastPacketsReceived: Int64 = 0
    private var lastFreezeCount: Int64 = 0
    private var zeroFpsStreak: Int = 0
    private var lastAutoKeyframeAt: CFTimeInterval = 0
    private static let relayMaxKbps = 4200
    private static let cellularMaxKbps = 4500
    private var badNetStreak: Int = 0
    private var goodNetStreak: Int = 0
    private var baselineRttMs: Double = 0
    private var congestionCeilingKbps: Int = 0
    private var currentBitrateKbps: Int = 3200
    private var lastAppliedRelayState: Bool? = nil
    private var pendingMouseUpWork: DispatchWorkItem?
    private var pendingMouseUpAction: (() -> Void)?

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        // Prevent WebRTC from hijacking AVAudioSession (.playAndRecord) — otherwise iOS keyboard voice dictation/recording gets interrupted!
        let rtcAudio = RTCAudioSession.sharedInstance()
        rtcAudio.useManualAudio = true
        rtcAudio.isAudioEnabled = false
        let encoderFactory = RTCDefaultVideoEncoderFactory()
        let decoderFactory = RTCDefaultVideoDecoderFactory()
        return RTCPeerConnectionFactory(encoderFactory: encoderFactory, decoderFactory: decoderFactory)
    }()

    func configure(baseURL: URL) {
        startNetworkMonitorIfNeeded()
        if self.baseURL != baseURL {
            self.baseURL = baseURL
            if savedPassword.isEmpty {
                needsAuth = true
            } else {
                Task { await authenticateAndConnect(password: savedPassword) }
            }
        } else if !signalingConnected && !savedPassword.isEmpty && !needsAuth {
            connectSignaling()
        }
    }

    private func startNetworkMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let cellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            let satisfied = (path.status == .satisfied)
            let summary = "\(satisfied)-\(path.usesInterfaceType(.wifi))-\(cellular)"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let cellularChanged = (self.isCellularNetwork != cellular)
                let pathChanged = (!self.lastPathSummary.isEmpty && self.lastPathSummary != summary)
                self.isCellularNetwork = cellular
                self.lastPathSummary = summary

                if cellularChanged && self.isConnected && self.autoNetworkQuality {
                    self.applyAutoNetworkQuality(announce: true)
                }
                // Debounced seamless handoff when switching Wi-Fi <-> 5G while in an active remote session
                if pathChanged && satisfied && self.isSessionActive && !self.isLocalTakeover {
                    self.pathDebounceTask?.cancel()
                    self.pathDebounceTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        guard let self, !Task.isCancelled, self.isSessionActive, !self.isLocalTakeover else { return }
                        if !self.signalingConnected {
                            self.connectSignaling()
                        }
                        if self.pc != nil {
                            self.attemptICERestartOrRebuild()
                        }
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "myremote.net.monitor", qos: .utility))
        pathMonitor = monitor
    }

    private func maxBitrateForCurrentLink() -> Int {
        // Guardrail: Shanghai Relay physical egress is ~4.89Mbps -> cap 4200kbps; cellular cap 4500kbps; LAN/broadband P2P 24000kbps
        if isRelay { return Self.relayMaxKbps }
        if isCellularNetwork { return Self.cellularMaxKbps }
        return 24000
    }

    private func sendBitrateCapped(_ requestedKbps: Int) {
        let cap = maxBitrateForCurrentLink()
        let finalKbps = max(800, min(cap, requestedKbps))
        currentBitrateKbps = finalKbps
        sendInput(["type": "quality", "kbps": finalKbps])
    }

    func applyAutoNetworkQuality(announce: Bool) {
        guard autoNetworkQuality else { return }
        if isRelay {
            qualityPreset = "low"
            let fpsVal = isCellularNetwork ? 30 : min(60, max(30, savedTargetFps))
            targetFps = fpsVal
            sendBitrateCapped(Self.relayMaxKbps)
            sendInput(["type": "set_fps", "fps": fpsVal])
            if announce { showToast("上海中继自动限速 4.2M · \(fpsVal)fps 保流畅") }
        } else if isCellularNetwork {
            qualityPreset = "low"
            targetFps = 30
            sendBitrateCapped(min(currentBitrateKbps > 0 ? currentBitrateKbps : 2800, Self.cellularMaxKbps))
            sendInput(["type": "set_fps", "fps": 30])
            if announce { showToast("已切 5G 省流画质 (30fps)") }
        } else {
            let q = savedQualityPreset.isEmpty ? "ultra" : savedQualityPreset
            let f = savedTargetFps >= 30 ? savedTargetFps : 60
            qualityPreset = q
            targetFps = f
            let map: [String: Int] = ["fast": 3000, "low": Self.relayMaxKbps, "balanced": 16000, "ultra": 24000]
            sendBitrateCapped(map[q] ?? 24000)
            sendInput(["type": "set_fps", "fps": f])
            if announce { showToast("Wi-Fi 已切回原画 (\(f)fps)") }
        }
    }

    // MARK: - Dynamic Island Live Activity

    func startLiveActivity(deviceName: String) {
        if #available(iOS 16.2, *) {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            endLiveActivity()
            let attrs = RemoteSessionAttributes(deviceName: deviceName)
            let state = RemoteSessionAttributes.ContentState(rttMs: rttMs ?? 15, isCellular: isCellularNetwork, statusText: "已连接")
            do {
                let activity = try Activity.request(
                    attributes: attrs,
                    content: .init(state: state, staleDate: nil),
                    pushType: nil
                )
                liveActivityID = activity.id
            } catch {}
        }
    }

    func updateLiveActivity() {
        if #available(iOS 16.2, *) {
            guard let id = liveActivityID else { return }
            let state = RemoteSessionAttributes.ContentState(
                rttMs: rttMs ?? 15,
                isCellular: isCellularNetwork,
                statusText: isConnected ? "已连接" : "重连中"
            )
            Task {
                for act in Activity<RemoteSessionAttributes>.activities where act.id == id {
                    await act.update(.init(state: state, staleDate: nil))
                }
            }
        }
    }

    func endLiveActivity() {
        if #available(iOS 16.2, *) {
            liveActivityID = nil
            Task {
                for act in Activity<RemoteSessionAttributes>.activities {
                    await act.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
    }

    // MARK: - Quick Actions: Latest Photo & Remote Screenshot

    func requestRemoteSnapshot() {
        HapticManager.trigger("medium")
        snapshotRequestedToken += 1
    }

    func sendLatestPhotoFromLibrary() {
        HapticManager.trigger("light")
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] newStatus in
                Task { @MainActor [weak self] in
                    if newStatus == .authorized || newStatus == .limited {
                        self?.fetchAndSendLatestPhoto()
                    } else {
                        self?.showToast("请先在系统设置允许访问相册")
                    }
                }
            }
        } else if status == .authorized || status == .limited {
            fetchAndSendLatestPhoto()
        } else {
            showToast("请先在系统设置允许访问相册")
        }
    }

    private func fetchAndSendLatestPhoto() {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = 1
        let result = PHAsset.fetchAssets(with: .image, options: opts)
        guard let asset = result.firstObject else {
            showToast("相册里还没有图片")
            return
        }
        let reqOpts = PHImageRequestOptions()
        reqOpts.isNetworkAccessAllowed = true
        reqOpts.deliveryMode = .highQualityFormat
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 1600, height: 1600),
            contentMode: .aspectFit,
            options: reqOpts
        ) { [weak self] image, _ in
            guard let img = image, let data = img.jpegData(compressionQuality: 0.85) else { return }
            Task { @MainActor [weak self] in
                self?.sendImageData(data)
            }
        }
    }

    func showToast(_ msg: String) {
        toastText = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            if self?.toastText == msg { self?.toastText = "" }
        }
    }

    // MARK: - Auth & ICE (Auto-Refreshing TURN Credentials)

    @discardableResult
    func refreshICEConfigIfNeeded(force: Bool = false) async -> Bool {
        guard let base = baseURL, !savedPassword.isEmpty else { return false }
        let now = Date()
        let expiringSoon = iceExpiresAt != .distantPast && now > iceExpiresAt.addingTimeInterval(-2 * 3600)
        let stale = now.timeIntervalSince(iceFetchedAt) > 12 * 3600
        guard force || iceServers.isEmpty || expiringSoon || stale else { return true }

        if !activePairedDeviceID.isEmpty {
            return await requestPairAuth(baseURL: base, deviceID: activePairedDeviceID, password: savedPassword, updateErrors: false)
        }

        guard let url = URL(string: base.appendingPathComponent("api/ice").absoluteString) else { return false }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(savedPassword, forHTTPHeaderField: "X-Remote-Pass")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if (resp as? HTTPURLResponse)?.statusCode == 200 {
                parseICEServers(from: data)
                return true
            }
        } catch {}
        return !iceServers.isEmpty
    }

    private func requestPairAuth(baseURL base: URL, deviceID: String, password: String, updateErrors: Bool) async -> Bool {
        let cleanID = deviceID.filter { !$0.isWhitespace && $0 != "-" }
        let trimmedPass = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPass.isEmpty else {
            if updateErrors { authError = "请输入配对密码" }
            return false
        }
        guard let url = URL(string: base.appendingPathComponent("api/pair/auth").absoluteString) else { return false }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: String] = ["device_id": cleanID, "password": trimmedPass]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 429 {
                if updateErrors { authError = "尝试次数过多，请 1 分钟后再试" }
                return false
            }
            if code == 404 {
                if updateErrors { authError = "未找到在线的该 Mac（请确认电脑已打开声控远程被控端）" }
                return false
            }
            if code != 200 {
                if updateErrors { authError = "配对密码错误（\(code)），请核对 Mac 屏幕上的密码" }
                return false
            }
            parseICEServers(from: data)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let returnedID = json["device_id"] as? String, !returnedID.isEmpty {
                activePairedDeviceID = returnedID
            } else {
                activePairedDeviceID = cleanID.isEmpty ? "lan-mac" : cleanID
            }
            UserDefaults.standard.set(activePairedDeviceID, forKey: "myremote_paired_device_id")
            return true
        } catch {
            if updateErrors { authError = "无法连接到 Mac：\(error.localizedDescription)" }
            return false
        }
    }

    func authenticateWithPairCode(baseURL base: URL, deviceID: String, password: String) async -> Bool {
        configure(baseURL: base)
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = await requestPairAuth(baseURL: base, deviceID: deviceID, password: trimmed, updateErrors: true)
        guard ok else {
            needsAuth = true
            return false
        }
        savedPassword = trimmed
        authError = ""
        needsAuth = false
        connectSignaling()
        return true
    }

    func connectSmartPairing(lanURL: URL?, cloudURL: URL?, deviceID: String, password: String) async -> URL? {
        if let lan = lanURL {
            let healthURL = lan.appendingPathComponent("api/health")
            var probe = URLRequest(url: healthURL, timeoutInterval: 0.9)
            probe.cachePolicy = .reloadIgnoringLocalCacheData
            if let (_, resp) = try? await URLSession.shared.data(for: probe),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                if await authenticateWithPairCode(baseURL: lan, deviceID: deviceID, password: password) {
                    return lan
                }
            }
        }
        if let cloud = cloudURL {
            if await authenticateWithPairCode(baseURL: cloud, deviceID: deviceID, password: password) {
                return cloud
            }
        }
        if let lan = lanURL, cloudURL == nil {
            if await authenticateWithPairCode(baseURL: lan, deviceID: deviceID, password: password) {
                return lan
            }
        }
        return nil
    }

    func authenticateAndConnect(password: String) async -> Bool {
        guard let base = baseURL else { return false }
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            authError = "请输入访问密码"
            return false
        }
        guard let url = URL(string: base.appendingPathComponent("api/ice").absoluteString) else { return false }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(trimmed, forHTTPHeaderField: "X-Remote-Pass")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 429 {
                authError = "尝试次数过多，请 1 分钟后再试"
                needsAuth = true
                return false
            }
            if code != 200 {
                authError = "密码错误或服务器拒绝（\(code)）"
                needsAuth = true
                return false
            }
            parseICEServers(from: data)
            activePairedDeviceID = ""
            UserDefaults.standard.removeObject(forKey: "myremote_paired_device_id")
            savedPassword = trimmed
            authError = ""
            needsAuth = false
            connectSignaling()
            return true
        } catch {
            authError = "网络错误：\(error.localizedDescription)"
            return false
        }
    }

    func logout() {
        disconnectSession(returnHome: true)
        savedPassword = ""
        wsToken = ""
        wsTokenExpiresAt = .distantPast
        activePairedDeviceID = ""
        UserDefaults.standard.removeObject(forKey: "myremote_paired_device_id")
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        wsSession?.invalidateAndCancel()
        wsSession = nil
        wsPingTask?.cancel()
        wsReconnectTask?.cancel()
        pendingSignalQueue.removeAll()
        signalingConnected = false
        devices = []
        needsAuth = true
    }

    private func parseICEServers(from data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["ice_servers"] as? [[String: Any]] else { return }
        var servers: [RTCIceServer] = []
        for item in list {
            var urls: [String] = []
            if let arr = item["urls"] as? [String] {
                urls = arr
            } else if let s = item["urls"] as? String {
                urls = [s]
            }
            guard !urls.isEmpty else { continue }
            let user = item["username"] as? String
            let cred = item["credential"] as? String
            servers.append(RTCIceServer(urlStrings: urls, username: user, credential: cred))
        }
        if !servers.isEmpty {
            self.iceServers = servers
            self.iceFetchedAt = Date()
        }
        if let exp = (json["ice_expires_at"] as? NSNumber)?.doubleValue, exp > 0 {
            self.iceExpiresAt = Date(timeIntervalSince1970: exp)
        } else {
            self.iceExpiresAt = Date().addingTimeInterval(20 * 3600)
        }
        if let tok = json["ws_token"] as? String, !tok.isEmpty {
            self.wsToken = tok
        }
        if let tokExp = (json["ws_token_expires_at"] as? NSNumber)?.doubleValue, tokExp > 0 {
            self.wsTokenExpiresAt = Date(timeIntervalSince1970: tokExp)
        } else {
            self.wsTokenExpiresAt = Date().addingTimeInterval(10 * 3600)
        }
    }

    // MARK: - Signaling WebSocket (True Open Callback + Queued Flush, Zero Blind Sleep!)

    func connectSignaling() {
        guard let base = baseURL, !savedPassword.isEmpty else { return }
        wsReconnectTask?.cancel()
        wsPingTask?.cancel()
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsReconnectScheduledForTask = nil
        signalingConnected = false

        var comps = URLComponents(url: base.appendingPathComponent("ws"), resolvingAgainstBaseURL: false)
        comps?.scheme = (base.scheme == "https") ? "wss" : "ws"
        var queryItems = [
            URLQueryItem(name: "role", value: "controller"),
            URLQueryItem(name: "id", value: stableControllerID)
        ]
        if !wsToken.isEmpty {
            queryItems.append(URLQueryItem(name: "token", value: wsToken))
        } else {
            queryItems.append(URLQueryItem(name: "pass", value: savedPassword))
        }
        comps?.queryItems = queryItems
        guard let wsURL = comps?.url else { return }

        var req = URLRequest(url: wsURL, timeoutInterval: 10)
        if !wsToken.isEmpty {
            req.setValue(wsToken, forHTTPHeaderField: "X-Remote-Token")
        } else {
            req.setValue(savedPassword, forHTTPHeaderField: "X-Remote-Pass")
        }

        if wsSession == nil {
            wsSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        }
        guard let task = wsSession?.webSocketTask(with: req) else { return }
        wsTask = task
        task.resume()

        receiveNextWSMessage(task)
        wsPingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                if self?.signalingConnected == true {
                    self?.sendSignal(["type": "ping"])
                }
            }
        }
    }

    private func flushPendingSignals() {
        guard signalingConnected, !pendingSignalQueue.isEmpty else { return }
        let batch = pendingSignalQueue
        pendingSignalQueue.removeAll()
        for item in batch {
            sendSignal(item)
        }
    }

    private func receiveNextWSMessage(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.wsTask === task else { return }
                switch result {
                case .success(let message):
                    if !self.signalingConnected {
                        self.signalingConnected = true
                        self.wsReconnectAttempts = 0
                        self.flushPendingSignals()
                    }
                    if case .string(let text) = message,
                       let data = text.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        self.handleSignalMessage(obj)
                    }
                    self.receiveNextWSMessage(task)
                case .failure:
                    self.signalingConnected = false
                    self.scheduleWSReconnect(for: task)
                }
            }
        }
    }

    private func scheduleWSReconnect(for failedTask: URLSessionWebSocketTask? = nil) {
        if let t = failedTask {
            let tid = ObjectIdentifier(t)
            if wsReconnectScheduledForTask == tid { return }
            wsReconnectScheduledForTask = tid
        }
        wsReconnectTask?.cancel()
        let attempt = min(5, wsReconnectAttempts)
        wsReconnectAttempts += 1
        let delaySec = min(12.0, 1.2 * pow(1.6, Double(attempt)))
        wsReconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            let tokenExpiring = Date() > self.wsTokenExpiresAt.addingTimeInterval(-1800)
            _ = await self.refreshICEConfigIfNeeded(force: attempt >= 1 || tokenExpiring)
            self.connectSignaling()
        }
    }

    func handleAppDidEnterBackground() {
        // Detach Metal renderer & pause stats polling in background to prevent iOS Background GPU SIGKILL!
        isBackgroundRenderingPaused = true
        statsTask?.cancel()
        statsTask = nil
    }

    func setTabVisible(_ visible: Bool) {
        if visible {
            if isBackgroundRenderingPaused {
                isBackgroundRenderingPaused = false
                if isSessionActive && isConnected {
                    startStatsPolling()
                    sendInput(["type": "keyframe"])
                }
            }
        } else {
            if !isBackgroundRenderingPaused {
                isBackgroundRenderingPaused = true
                statsTask?.cancel()
                statsTask = nil
            }
        }
    }

    func handleAppDidBecomeActive() {
        isBackgroundRenderingPaused = false
        guard !savedPassword.isEmpty, !needsAuth else { return }
        if isSessionActive && isConnected {
            startStatsPolling()
            sendInput(["type": "keyframe"])
        }
        if let task = wsTask {
            // Race sendPing against a 2.0s deadline so half-open TCP sockets after lock-screen NEVER freeze recovery for 10-60s!
            Task { @MainActor [weak self] in
                guard let self else { return }
                let pingOK = await self.pingWebSocketWithTimeout(task: task, timeoutNs: 2_000_000_000)
                guard self.wsTask === task else { return }
                // Never interrupt a brand-new WebRTC handshake (< 4s old) that is already connecting cleanly
                let isFreshHandshake = self.isSessionActive && !self.isConnected && Date().timeIntervalSince(self.sessionStartedAt) < 4.0
                if !pingOK {
                    self.signalingConnected = false
                    _ = await self.refreshICEConfigIfNeeded(force: Date() > self.wsTokenExpiresAt.addingTimeInterval(-1800))
                    self.connectSignaling()
                    if self.isSessionActive, !self.isConnected, !self.isLocalTakeover, !isFreshHandshake, let dev = self.activeDevice {
                        self.startSession(device: dev, portrait: self.isPortraitMode)
                    }
                } else if self.isSessionActive && !self.isConnected && !self.isLocalTakeover && !isFreshHandshake, let dev = self.activeDevice {
                    self.attemptICERestartOrRebuild(fallbackDevice: dev)
                }
            }
        } else {
            connectSignaling()
        }
    }

    private func pingWebSocketWithTimeout(task: URLSessionWebSocketTask, timeoutNs: UInt64) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { cont in
                    task.sendPing { error in
                        cont.resume(returning: error == nil)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNs)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func sendSignal(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else { return }
        guard let task = wsTask, signalingConnected else {
            // Queue offer/ice briefly until WS didOpen fires instead of blind sleeping or spawning reconnect storms
            if (dict["type"] as? String) != "ping" {
                pendingSignalQueue.append(dict)
                if pendingSignalQueue.count > 48 {
                    pendingSignalQueue.removeFirst(pendingSignalQueue.count - 48)
                }
            }
            if wsTask == nil && !savedPassword.isEmpty {
                connectSignaling()
            }
            return
        }
        task.send(.string(text)) { [weak self] error in
            if error != nil {
                Task { @MainActor [weak self] in
                    guard let self, self.wsTask === task else { return }
                    self.signalingConnected = false
                    self.scheduleWSReconnect(for: task)
                }
            }
        }
    }

    private func flushPendingLocalCandidates() {
        let batch = pendingLocalCandidates
        pendingLocalCandidates.removeAll()
        for item in batch {
            sendSignal(item)
        }
    }

    private func handleSignalMessage(_ msg: [String: Any]) {
        guard let type = msg["type"] as? String else { return }
        let msgSessionID = msg["session_id"] as? String ?? ""
        switch type {
        case "devices":
            if let payload = msg["payload"],
               let data = try? JSONSerialization.data(withJSONObject: payload),
               let decoded = try? JSONDecoder().decode([RemoteDeviceItem].self, from: data) {
                self.devices = decoded
            }
        case "answer":
            if !msgSessionID.isEmpty && !activeSessionID.isEmpty && msgSessionID != activeSessionID { return }
            if let payload = msg["payload"] as? [String: Any],
               let sdp = payload["sdp"] as? String,
               let peer = self.pc {
                let gen = self.sessionGeneration
                let desc = RTCSessionDescription(type: .answer, sdp: sdp)
                // Reflect actual negotiated codec from Answer SDP
                let negotiatedCodec = sdp.contains("H265/90000") ? "H.265" : "H.264"
                if self.activeCodecName != negotiatedCodec {
                    self.activeCodecName = negotiatedCodec
                }
                peer.setRemoteDescription(desc) { [weak self] err in
                    Task { @MainActor [weak self] in
                        guard let self, self.pc === peer, self.sessionGeneration == gen else { return }
                        if let err {
                            NSLog("[MyRemote] setRemoteDescription error: %@", err.localizedDescription)
                            if self.isSessionActive, !self.isLocalTakeover, let dev = self.activeDevice {
                                self.showToast("协商异常，正在自动重建…")
                                self.startSession(device: dev, portrait: self.isPortraitMode)
                            }
                            return
                        }
                        self.iceRestartWatchdogTask?.cancel()
                        self.iceRestartWatchdogTask = nil
                        self.hasAppliedRemoteDesc = true
                        let queued = self.pendingRemoteCandidates
                        self.pendingRemoteCandidates.removeAll()
                        for cand in queued {
                            peer.add(cand) { _ in }
                        }
                    }
                }
            }
        case "ice":
            if !msgSessionID.isEmpty && !activeSessionID.isEmpty && msgSessionID != activeSessionID { return }
            if let payload = msg["payload"] as? [String: Any],
               let candidate = payload["candidate"] as? String,
               !Self.isBlockedOverlayCandidate(candidate),
               let peer = self.pc {
                let sdpMid = payload["sdpMid"] as? String
                let sdpMLineIndex = (payload["sdpMLineIndex"] as? NSNumber)?.int32Value ?? 0
                let cand = RTCIceCandidate(sdp: candidate, sdpMLineIndex: sdpMLineIndex, sdpMid: sdpMid)
                if !hasAppliedRemoteDesc || peer.signalingState == .haveLocalOffer {
                    pendingRemoteCandidates.append(cand)
                } else {
                    peer.add(cand) { _ in }
                }
            }
        case "ice_restart_rejected":
            if !msgSessionID.isEmpty && !activeSessionID.isEmpty && msgSessionID != activeSessionID { return }
            iceRestartWatchdogTask?.cancel()
            iceRestartWatchdogTask = nil
            if isSessionActive, !isLocalTakeover, let dev = activeDevice {
                connectionStatusText = "快速重建连接中…"
                startSession(device: dev, portrait: isPortraitMode)
            }
        case "takeover":
            if !msgSessionID.isEmpty && !activeSessionID.isEmpty && msgSessionID != activeSessionID { return }
            disconnectReason = "takeover"
            isLocalTakeover = true
            disconnectSession(returnHome: false, sendDisconnectSignal: false)
            showToast("另一台设备已接管控制")
        case "error":
            let errText = (msg["payload"] as? [String: Any])?["error"] as? String ?? "设备离线"
            if errText == "target_offline", isSessionActive, !isLocalTakeover, !isConnected, let dev = activeDevice {
                connectionStatusText = "等待被控端重连…"
                let gen = self.sessionGeneration
                targetOfflineRetryTask?.cancel()
                targetOfflineRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                    guard let self, !Task.isCancelled, self.sessionGeneration == gen, self.isSessionActive, !self.isLocalTakeover, !self.isConnected else { return }
                    self.startSession(device: dev, portrait: self.isPortraitMode)
                }
            } else if errText != "target_offline" {
                showToast("连接失败：\(errText)")
                disconnectSession(returnHome: true, sendDisconnectSignal: false)
            }
        default:
            break
        }
    }

    // MARK: - WebRTC Session Lifecycle & Seamless ICE Restart

    func attemptICERestartOrRebuild(fallbackDevice: RemoteDeviceItem? = nil) {
        guard isSessionActive, !isLocalTakeover, let dev = fallbackDevice ?? activeDevice else { return }
        if let peer = pc, peer.signalingState == .stable,
           peer.connectionState != .closed && peer.connectionState != .failed {
            let gen = self.sessionGeneration
            connectionStatusText = "网络切换，快速恢复中…"
            hasAppliedRemoteDesc = false
            offerSentForCurrentPC = false
            pendingLocalCandidates.removeAll()
            lastAppliedRelayState = nil
            lastBytesReceived = 0
            lastPairBytesMap.removeAll()
            let constraints = RTCMediaConstraints(
                mandatoryConstraints: [
                    "OfferToReceiveVideo": "true",
                    "OfferToReceiveAudio": "true",
                    "IceRestart": "true"
                ],
                optionalConstraints: nil
            )
            peer.offer(for: constraints) { [weak self] sdp, error in
                Task { @MainActor [weak self] in
                    guard let self, self.pc === peer, self.sessionGeneration == gen else { return }
                    guard let sdp, error == nil else {
                        self.startSession(device: dev, portrait: self.isPortraitMode)
                        return
                    }
                    // Always advertise full 25Mbps SDP ceiling so switching 5G -> Wi-Fi never locks quality!
                    let boosted = Self.boostOfferSDP(sdp.sdp, preferHEVC: self.preferHEVC, maxKbps: 25000)
                    let hasHEVC = self.preferHEVC && boosted.contains("H265/90000")
                    let finalDesc = RTCSessionDescription(type: .offer, sdp: boosted)
                    peer.setLocalDescription(finalDesc) { [weak self] setErr in
                        Task { @MainActor [weak self] in
                            guard let self, self.pc === peer, self.sessionGeneration == gen else { return }
                            if let setErr {
                                NSLog("[MyRemote] ICE restart setLocalDescription failed: %@", setErr.localizedDescription)
                                self.startSession(device: dev, portrait: self.isPortraitMode)
                                return
                            }
                            self.sendSignal([
                                "type": "offer",
                                "target_id": dev.id,
                                "session_id": self.activeSessionID,
                                "portrait": self.isPortraitMode,
                                "codec": hasHEVC ? "hevc" : "h264",
                                "ice_restart": true,
                                "payload": [
                                    "type": "offer",
                                    "sdp": boosted
                                ]
                            ])
                            self.offerSentForCurrentPC = true
                            self.flushPendingLocalCandidates()
                            // 3.5s watchdog: if ICE restart doesn't recover, rebuild a fresh PeerConnection automatically
                            self.iceRestartWatchdogTask?.cancel()
                            self.iceRestartWatchdogTask = Task { @MainActor [weak self] in
                                try? await Task.sleep(nanoseconds: 3_500_000_000)
                                guard let self, !Task.isCancelled, self.sessionGeneration == gen, self.pc === peer,
                                      self.isSessionActive, !self.isConnected, !self.isLocalTakeover else { return }
                                NSLog("[MyRemote] ICE restart watchdog expired -> rebuilding fresh PeerConnection")
                                self.startSession(device: dev, portrait: self.isPortraitMode)
                            }
                        }
                    }
                }
            }
            return
        }
        startSession(device: dev, portrait: isPortraitMode)
    }

    func startSession(device: RemoteDeviceItem, portrait: Bool) {
        disconnectSession(returnHome: false, sendDisconnectSignal: false)
        sessionGeneration &+= 1
        let gen = sessionGeneration
        activeSessionID = "ios-\(Int(Date().timeIntervalSince1970))-\(gen)"
        sessionStartedAt = Date()
        offerSentForCurrentPC = false
        pendingLocalCandidates.removeAll()
        isBackgroundRenderingPaused = false
        activeDevice = device
        isPortraitMode = portrait
        isSessionActive = true
        isConnected = false
        isLocalTakeover = false
        disconnectReason = ""
        isMacScreenLocked = false
        videoSize = .zero
        showRemoteCursor = portrait
        connectionStatusText = "P2P 打洞中…"
        rttMs = nil
        fps = nil
        mbps = nil
        lastBytesReceived = 0
        lastPairBytesMap.removeAll()
        lastStatsTime = 0
        lastPacketsLost = 0
        lastPacketsReceived = 0
        lastFreezeCount = 0
        zeroFpsStreak = 0
        badNetStreak = 0
        goodNetStreak = 0
        baselineRttMs = 0
        congestionCeilingKbps = 0
        currentBitrateKbps = portrait ? 2400 : 3200
        lastAppliedRelayState = nil
        pendingRemoteCandidates.removeAll()
        hasAppliedRemoteDesc = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.refreshICEConfigIfNeeded()
            guard self.sessionGeneration == gen, self.isSessionActive, self.activeDevice?.id == device.id, !self.isLocalTakeover else { return }
            self.beginPeerConnection(device: device, portrait: portrait, gen: gen)
        }
    }

    private func beginPeerConnection(device: RemoteDeviceItem, portrait: Bool, gen: UInt64) {
        guard self.sessionGeneration == gen else { return }
        // Defensive cleanup: never leak a zombie RTCPeerConnection if called concurrently
        if let oldDC = self.dc { oldDC.delegate = nil; oldDC.close(); self.dc = nil }
        if let oldFileDC = self.fileDC { oldFileDC.delegate = nil; oldFileDC.close(); self.fileDC = nil }
        if let oldPC = self.pc { oldPC.delegate = nil; oldPC.close(); self.pc = nil }

        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        config.iceCandidatePoolSize = 4
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.disableLinkLocalNetworks = true
        config.shouldPruneTurnPorts = true
        config.audioJitterBufferFastAccelerate = true
        config.audioJitterBufferMaxPackets = 20

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            showToast("无法创建 WebRTC 连接")
            disconnectSession(returnHome: true)
            return
        }
        self.pc = peer

        let transInit = RTCRtpTransceiverInit()
        transInit.direction = .recvOnly
        peer.addTransceiver(of: .video, init: transInit)

        let audioTransInit = RTCRtpTransceiverInit()
        audioTransInit.direction = .recvOnly
        peer.addTransceiver(of: .audio, init: audioTransInit)

        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        if let channel = peer.dataChannel(forLabel: "input", configuration: dcConfig) {
            channel.delegate = self
            self.dc = channel
        }
        let fileDCConfig = RTCDataChannelConfiguration()
        fileDCConfig.isOrdered = true
        if let fChannel = peer.dataChannel(forLabel: "file", configuration: fileDCConfig) {
            fChannel.delegate = self
            self.fileDC = fChannel
        }

        let offerConstraints = RTCMediaConstraints(
            mandatoryConstraints: [
                "OfferToReceiveVideo": "true",
                "OfferToReceiveAudio": "true"
            ],
            optionalConstraints: nil
        )
        peer.offer(for: offerConstraints) { [weak self] sdp, error in
            Task { @MainActor [weak self] in
                guard let self, self.pc === peer, self.sessionGeneration == gen else { return }
                guard let sdp, error == nil else {
                    if self.isSessionActive && !self.isLocalTakeover {
                        self.startSession(device: device, portrait: portrait)
                    }
                    return
                }
                // Always set SDP ceiling to 25Mbps so switching 5G/Relay -> Wi-Fi never permanently caps BWE!
                let boosted = Self.boostOfferSDP(sdp.sdp, preferHEVC: self.preferHEVC, maxKbps: 25000)
                let hasHEVC = self.preferHEVC && boosted.contains("H265/90000")
                self.activeCodecName = hasHEVC ? "H.265" : "H.264"
                let finalDesc = RTCSessionDescription(type: .offer, sdp: boosted)
                peer.setLocalDescription(finalDesc) { [weak self] setErr in
                    Task { @MainActor [weak self] in
                        guard let self, self.pc === peer, self.sessionGeneration == gen else { return }
                        if let setErr {
                            NSLog("[MyRemote] setLocalDescription failed: %@", setErr.localizedDescription)
                            if self.isSessionActive && !self.isLocalTakeover {
                                self.startSession(device: device, portrait: portrait)
                            }
                            return
                        }
                        self.sendSignal([
                            "type": "offer",
                            "target_id": device.id,
                            "session_id": self.activeSessionID,
                            "portrait": portrait,
                            "codec": hasHEVC ? "hevc" : "h264",
                            "payload": [
                                "type": "offer",
                                "sdp": boosted
                            ]
                        ])
                        self.offerSentForCurrentPC = true
                        self.flushPendingLocalCandidates()
                    }
                }
            }
        }

        startStatsPolling()

        // Watchdog: if P2P/ICE hasn't connected within 7.0s, refresh ICE/WS and retry cleanly (re-checking state AFTER await!)
        connectWatchdogTask?.cancel()
        connectWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            guard let self, !Task.isCancelled, self.sessionGeneration == gen, self.isSessionActive, !self.isConnected, !self.isLocalTakeover, let dev = self.activeDevice else { return }
            if self.autoRetryCount < 2 {
                self.autoRetryCount += 1
                self.connectionStatusText = "网络波动，正在自动重连(\(self.autoRetryCount))…"
                _ = await self.refreshICEConfigIfNeeded(force: true)
                // Re-verify after async refresh so a session that JUST connected at 7.1s is NEVER torn down!
                guard !Task.isCancelled, self.sessionGeneration == gen, self.isSessionActive, !self.isConnected, !self.isLocalTakeover else { return }
                self.connectSignaling()
                self.startSession(device: dev, portrait: self.isPortraitMode)
            } else {
                self.disconnectReason = "network"
                self.isLocalTakeover = true
                self.disconnectSession(returnHome: false, sendDisconnectSignal: false)
            }
        }
    }

    func disconnectSession(returnHome: Bool, sendDisconnectSignal: Bool = true) {
        sessionGeneration &+= 1
        resetAIState()
        statsTask?.cancel()
        statsTask = nil
        connectWatchdogTask?.cancel()
        connectWatchdogTask = nil
        iceRestartWatchdogTask?.cancel()
        iceRestartWatchdogTask = nil
        iceDisconnectTask?.cancel()
        iceDisconnectTask = nil
        targetOfflineRetryTask?.cancel()
        targetOfflineRetryTask = nil
        displayResTask?.cancel()
        displayResTask = nil
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        pendingMouseUpWork?.cancel()
        pendingMouseUpWork = nil
        pendingMouseUpAction = nil
        pendingRemoteCandidates.removeAll()
        pendingLocalCandidates.removeAll()
        offerSentForCurrentPC = false
        hasAppliedRemoteDesc = false
        incomingFileChunks.removeAll()
        receivingFileProgressText = ""
        // Purge stale queued offer/ice signals from previous session so WS reconnect never pollutes a fresh session!
        pendingSignalQueue.removeAll { item in
            let t = item["type"] as? String ?? ""
            return t == "offer" || t == "ice" || t == "disconnect"
        }

        if returnHome {
            autoRetryCount = 0
            privacyScreenEnabled = false
            audioEnabled = false
            RTCAudioSession.sharedInstance().isAudioEnabled = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            endLiveActivity()
            cleanupTempIncomingFiles()
        }
        if sendDisconnectSignal, let dev = activeDevice {
            sendSignal(["type": "disconnect", "target_id": dev.id, "session_id": activeSessionID])
        }
        dc?.delegate = nil
        dc?.close()
        dc = nil
        fileDC?.delegate = nil
        fileDC?.close()
        fileDC = nil
        pc?.delegate = nil
        pc?.close()
        pc = nil
        remoteAudioTrack = nil
        remoteVideoTrack = nil
        videoSize = .zero
        isConnected = false
        if returnHome {
            isSessionActive = false
            isLocalTakeover = false
            disconnectReason = ""
            activeDevice = nil
        }
    }

    private func cleanupTempIncomingFiles() {
        for url in incomingTempFiles {
            try? FileManager.default.removeItem(at: url)
        }
        incomingTempFiles.removeAll()
    }

    private static func boostOfferSDP(_ sdp: String, preferHEVC: Bool = true, maxKbps: Int = 25000) -> String {
        var lines = sdp.components(separatedBy: "\r\n")
        var h265PTs: [String] = []
        for line in lines where line.hasPrefix("a=rtpmap:") && line.contains("H265/90000") {
            let parts = line.dropFirst("a=rtpmap:".count).split(separator: " ")
            if let pt = parts.first { h265PTs.append(String(pt)) }
        }
        if preferHEVC, let pt = h265PTs.first {
            // Also move matching RTX payload type right after H265 PT
            var rtxPT: String? = nil
            for line in lines where line.hasPrefix("a=fmtp:") && line.contains("apt=\(pt)") {
                let p = line.dropFirst("a=fmtp:".count).split(separator: " ")
                if let r = p.first { rtxPT = String(r); break }
            }
            for i in 0..<lines.count where lines[i].hasPrefix("m=video ") {
                var comps = lines[i].split(separator: " ").map(String.init)
                if comps.count > 4, let idx = comps[3...].firstIndex(of: pt) {
                    comps.remove(at: idx)
                    comps.insert(pt, at: 3)
                    if let rtx = rtxPT, let rIdx = comps[4...].firstIndex(of: rtx) {
                        comps.remove(at: rIdx)
                        comps.insert(rtx, at: 4)
                    }
                    lines[i] = comps.joined(separator: " ")
                }
            }
        }
        let startKbps = min(maxKbps, 4000)
        let bitrateParams = "x-google-min-bitrate=800;x-google-start-bitrate=\(startKbps);x-google-max-bitrate=\(maxKbps)"
        var h265WithFmtp = Set<String>()
        for i in 0..<lines.count where lines[i].hasPrefix("a=fmtp:") {
            if lines[i].contains("packetization-mode=1") && !lines[i].contains("x-google-max-bitrate") {
                lines[i] += ";" + bitrateParams
            } else {
                for pt in h265PTs where lines[i].hasPrefix("a=fmtp:\(pt) ") {
                    h265WithFmtp.insert(pt)
                    if !lines[i].contains("x-google-max-bitrate") {
                        lines[i] += ";" + bitrateParams
                    }
                }
            }
        }
        if !h265PTs.isEmpty {
            var expanded: [String] = []
            expanded.reserveCapacity(lines.count + h265PTs.count)
            for line in lines {
                expanded.append(line)
                for pt in h265PTs where !h265WithFmtp.contains(pt) && line.hasPrefix("a=rtpmap:\(pt) ") {
                    expanded.append("a=fmtp:\(pt) \(bitrateParams)")
                    h265WithFmtp.insert(pt)
                }
            }
            lines = expanded
        }
        // RFC 4566 compliant b=AS placement: deduplicate inside m=video and insert strictly AFTER c= line
        if let videoIdx = lines.firstIndex(where: { $0.hasPrefix("m=video ") }) {
            var nextMediaIdx = lines.count
            for i in (videoIdx + 1)..<lines.count {
                if lines[i].hasPrefix("m=") { nextMediaIdx = i; break }
            }
            for i in stride(from: nextMediaIdx - 1, through: videoIdx + 1, by: -1) {
                if lines[i].hasPrefix("b=AS:") || lines[i].hasPrefix("b=TIAS:") {
                    lines.remove(at: i)
                    nextMediaIdx -= 1
                }
            }
            var insertIdx = videoIdx + 1
            for i in (videoIdx + 1)..<nextMediaIdx {
                if lines[i].hasPrefix("c=") { insertIdx = i + 1; break }
            }
            lines.insert("b=AS:\(maxKbps)", at: insertIdx)
        }
        return lines.joined(separator: "\r\n")
    }

    private func startStatsPolling() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                guard let self, !self.isBackgroundRenderingPaused, let peer = self.pc else { continue }
                let report = await peer.statistics()
                self.processStatsReport(report)
            }
        }
    }

    private func processStatsReport(_ report: RTCStatisticsReport) {
        var localTypes: [String: String] = [:]
        var remoteTypes: [String: String] = [:]
        var candPairs: [String: RTCStatistics] = [:]
        var selectedPairId: String?
        var fallbackPair: RTCStatistics?
        var fallbackPairDelta: UInt64 = 0
        var fallbackPairNominated: Bool = false
        var pktsLost: Int64?
        var pktsRecv: Int64?
        var freezeCount: Int64?
        var latestFps: Int?
        var deltaBytesThisTick: UInt64 = 0

        for (_, stat) in report.statistics {
            if stat.type == "local-candidate", let ct = stat.values["candidateType"] as? String {
                localTypes[stat.id] = ct
            } else if stat.type == "remote-candidate", let ct = stat.values["candidateType"] as? String {
                remoteTypes[stat.id] = ct
            } else if stat.type == "transport", let spid = stat.values["selectedCandidatePairId"] as? String, !spid.isEmpty {
                selectedPairId = spid
            } else if stat.type == "candidate-pair" {
                candPairs[stat.id] = stat
                let nominated = (stat.values["nominated"] as? Bool) ?? false
                let state = (stat.values["state"] as? String) ?? ""
                let bytes = (stat.values["bytesReceived"] as? NSNumber)?.uint64Value ?? 0
                let prev = lastPairBytesMap[stat.id] ?? 0
                let delta = bytes >= prev ? (bytes - prev) : bytes
                lastPairBytesMap[stat.id] = bytes
                if (nominated || state == "succeeded") && (delta > 0 || bytes > 0) {
                    if fallbackPair == nil || delta > fallbackPairDelta || (delta == fallbackPairDelta && nominated && !fallbackPairNominated) {
                        fallbackPair = stat
                        fallbackPairDelta = delta
                        fallbackPairNominated = nominated
                    }
                }
            } else if stat.type == "inbound-rtp", (stat.values["kind"] as? String) == "video" {
                if let f = (stat.values["framesPerSecond"] as? NSNumber)?.doubleValue {
                    latestFps = Int(round(f))
                    if self.fps != latestFps { self.fps = latestFps }
                }
                if let lost = (stat.values["packetsLost"] as? NSNumber)?.int64Value {
                    pktsLost = lost
                }
                if let recv = (stat.values["packetsReceived"] as? NSNumber)?.int64Value {
                    pktsRecv = recv
                }
                if let frz = (stat.values["freezeCount"] as? NSNumber)?.int64Value {
                    freezeCount = frz
                }
                if let bytes = (stat.values["bytesReceived"] as? NSNumber)?.uint64Value {
                    let now = CACurrentMediaTime()
                    if lastBytesReceived > 0 && now > lastStatsTime && bytes >= lastBytesReceived {
                        deltaBytesThisTick = bytes - lastBytesReceived
                        let deltaBits = Double(deltaBytesThisTick) * 8.0
                        let deltaSec = now - lastStatsTime
                        let nextMbps = (deltaBits / deltaSec / 1_000_000.0 * 10).rounded() / 10
                        if self.mbps != nextMbps { self.mbps = nextMbps }
                    }
                    lastBytesReceived = bytes
                    lastStatsTime = now
                }
            }
        }

        let activePair: RTCStatistics? = (selectedPairId.flatMap { candPairs[$0] }) ?? fallbackPair

        if let pair = activePair {
            if let rtt = (pair.values["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                let rttVal = Int(round(rtt * 1000.0))
                if self.rttMs != rttVal { self.rttMs = rttVal }
                if baselineRttMs == 0 {
                    baselineRttMs = Double(rttVal)
                } else if Double(rttVal) < baselineRttMs {
                    baselineRttMs = Double(rttVal)
                } else {
                    baselineRttMs = baselineRttMs * 0.97 + Double(rttVal) * 0.03
                }
            }
            let lcId = pair.values["localCandidateId"] as? String ?? ""
            let rcId = pair.values["remoteCandidateId"] as? String ?? ""
            let relay = (localTypes[lcId] == "relay" || remoteTypes[rcId] == "relay")
            if self.isRelay != relay { self.isRelay = relay }
            let nextStatus = relay ? "上海中继" : "P2P 直连"
            if self.connectionStatusText != nextStatus { self.connectionStatusText = nextStatus }

            // Strictly enforce Relay 4200kbps / Cellular 4500kbps / Wi-Fi P2P 24000kbps guardrail as soon as active path is known
            if lastAppliedRelayState != relay {
                lastAppliedRelayState = relay
                if relay {
                    sendBitrateCapped(min(currentBitrateKbps, Self.relayMaxKbps))
                    if isCellularNetwork && targetFps > 30 {
                        targetFps = 30
                        sendInput(["type": "set_fps", "fps": 30])
                    }
                } else if autoNetworkQuality && !isCellularNetwork {
                    let map: [String: Int] = ["fast": 3000, "low": Self.relayMaxKbps, "balanced": 16000, "ultra": 24000]
                    sendBitrateCapped(map[savedQualityPreset] ?? 24000)
                }
            } else if relay && currentBitrateKbps > Self.relayMaxKbps {
                sendBitrateCapped(Self.relayMaxKbps)
            }
        }

        // Fast closed-loop AIMD bitrate adaptation + freeze auto-recovery
        if isConnected {
            var lossRatio = 0.0
            if let lost = pktsLost, let recv = pktsRecv {
                let dLost = max(0, lost - lastPacketsLost)
                let dRecv = max(0, recv - lastPacketsReceived)
                lastPacketsLost = lost
                lastPacketsReceived = recv
                if dLost + dRecv >= 15 {
                    lossRatio = Double(dLost) / Double(dLost + dRecv)
                }
            }
            let rttDelta = (rttMs != nil && baselineRttMs > 0) ? (Double(rttMs!) - baselineRttMs) : 0.0
            let presetMap: [String: Int] = ["fast": 3000, "low": Self.relayMaxKbps, "balanced": 16000, "ultra": 24000]
            let presetCap = presetMap[savedQualityPreset] ?? 24000
            let baseCap = min(maxBitrateForCurrentLink(), presetCap)
            // Defer primary congestion control to mac-agent's authoritative RTCP NACK/RR ABR;
            // only intervene from iOS on sustained severe packet loss (>10%) or genuine Relay congestion so brief scroll RTT blips never double-penalize text sharpness!
            let severeLoss = lossRatio > 0.10 || (isRelay && rttDelta > 180.0 && lossRatio > 0.03)

            if severeLoss {
                badNetStreak += 1
                goodNetStreak = 0
                if badNetStreak >= 2 {
                    let nextKbps = max(1200, Int(Double(currentBitrateKbps) * 0.78))
                    congestionCeilingKbps = max(1600, Int(Double(currentBitrateKbps) * 0.90))
                    if nextKbps < currentBitrateKbps {
                        sendBitrateCapped(nextKbps)
                    }
                    badNetStreak = 0
                }
            } else {
                badNetStreak = 0
                goodNetStreak += 1
                if goodNetStreak >= 3 && autoNetworkQuality {
                    if congestionCeilingKbps > 0 && congestionCeilingKbps < baseCap {
                        congestionCeilingKbps = min(baseCap, congestionCeilingKbps + (congestionCeilingKbps < 5000 ? 800 : 2000))
                    }
                    let effectiveCap = congestionCeilingKbps > 0 ? min(baseCap, congestionCeilingKbps) : baseCap
                    if currentBitrateKbps < effectiveCap {
                        let step = currentBitrateKbps < 6000 ? 1200 : 3000
                        sendBitrateCapped(min(effectiveCap, currentBitrateKbps + step))
                    }
                    goodNetStreak = 0
                }
            }

            let nowMono = CACurrentMediaTime()
            let froze = (freezeCount != nil && freezeCount! > lastFreezeCount)
            if let frz = freezeCount { lastFreezeCount = frz }
            // Only count 0fps as stalled when video bytes actually arrived this tick (never spam IDR on static screens!)
            if latestFps == 0 && deltaBytesThisTick > 4096 { zeroFpsStreak += 1 } else { zeroFpsStreak = 0 }
            if (froze || zeroFpsStreak >= 2) && nowMono - lastAutoKeyframeAt > 3.0 {
                lastAutoKeyframeAt = nowMono
                zeroFpsStreak = 0
                sendInput(["type": "keyframe"])
            }

            // Refresh Dynamic Island Live Activity (throttled every 8s)
            if nowMono - lastLiveActivityUpdateAt >= 8.0 {
                lastLiveActivityUpdateAt = nowMono
                updateLiveActivity()
            }
        }
    }

    // MARK: - DataChannel Input & UU Remote Commands

    func sendInput(_ obj: [String: Any]) {
        guard let channel = dc, channel.readyState == .open,
              let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        let buf = RTCDataBuffer(data: data, isBinary: false)
        channel.sendData(buf)
    }

    func sendMouseMove(x: Double, y: Double) {
        currentCursorPos = CGPoint(x: x, y: y)
        sendInput(["type": "mouse_move", "x": x, "y": y])
    }

    func sendMouseDown(button: Int = 0, x: Double, y: Double) {
        markManualOverrideIfAIRunning()
        sendInput(["type": "mouse_down", "button": button, "x": x, "y": y])
    }

    func sendMouseUp(button: Int = 0, x: Double, y: Double) {
        sendInput(["type": "mouse_up", "button": button, "x": x, "y": y])
    }

    func sendClick(button: Int = 0, x: Double, y: Double) {
        // Flush any pending mouse_up immediately so rapid double-clicks NEVER interleave down-down-up-up!
        if let pending = pendingMouseUpWork {
            pending.cancel()
            pendingMouseUpWork = nil
            pendingMouseUpAction?()
            pendingMouseUpAction = nil
        }
        sendMouseDown(button: button, x: x, y: y)
        let releaseAction: () -> Void = { [weak self] in
            self?.sendMouseUp(button: button, x: x, y: y)
        }
        pendingMouseUpAction = releaseAction
        let work = DispatchWorkItem { [weak self] in
            self?.pendingMouseUpWork = nil
            self?.pendingMouseUpAction = nil
            releaseAction()
        }
        pendingMouseUpWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.032, execute: work)
    }

    func sendWheel(dx: Int, dy: Int) {
        guard dx != 0 || dy != 0 else { return }
        markManualOverrideIfAIRunning()
        sendInput(["type": "wheel", "dx": dx, "dy": dy])
    }

    func sendText(_ text: String, backspaces: Int = 0) {
        if backspaces > 0 {
            // Atomic delete (+ optional insert) on Mac side prevents concurrent key_down/key_up race!
            sendInput(["type": "text", "text": text, "backspaces": min(backspaces, 128)])
            return
        }
        guard !text.isEmpty else { return }
        sendInput(["type": "text", "text": text])
    }

    func pasteTextToMac(_ text: String) {
        guard !text.isEmpty else { return }
        sendText(text)
        HapticManager.trigger("success")
        showToast("已粘贴到 Mac")
    }

    func sendKeyTap(code: String, key: String, meta: Bool = false, shift: Bool = false) {
        markManualOverrideIfAIRunning()
        var down: [String: Any] = ["type": "key_down", "code": code, "key": key]
        var up: [String: Any] = ["type": "key_up", "code": code, "key": key]
        if meta {
            down["meta"] = true
            up["meta"] = true
        }
        if shift {
            down["shift"] = true
            up["shift"] = true
        }
        sendInput(down)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.032) { [weak self] in
            self?.sendInput(up)
        }
    }

    func sendBackspace() { sendKeyTap(code: "Backspace", key: "Backspace") }
    func sendEnter() { sendKeyTap(code: "Enter", key: "Enter") }
    func sendShiftEnter() { sendKeyTap(code: "Enter", key: "Enter", shift: true) }
    func sendTab() { sendKeyTap(code: "Tab", key: "Tab") }
    func sendArrow(_ dir: String) {
        switch dir {
        case "left": sendKeyTap(code: "ArrowLeft", key: "ArrowLeft")
        case "right": sendKeyTap(code: "ArrowRight", key: "ArrowRight")
        case "up": sendKeyTap(code: "ArrowUp", key: "ArrowUp")
        case "down": sendKeyTap(code: "ArrowDown", key: "ArrowDown")
        default: break
        }
    }
    func setViewportZoom(_ scale: CGFloat) {
        requestedZoomScale = max(1.0, min(3.0, scale))
    }
    func sendBack() {
        HapticManager.trigger("medium")
        sendKeyTap(code: "BracketLeft", key: "[", meta: true)
        showToast("已返回上一页 (⌘[)")
    }

    func sendQuickAction(_ action: String, label: String? = nil) {
        markManualOverrideIfAIRunning()
        HapticManager.trigger("light")
        sendInput(["type": "quick_action", "action": action])
        if let label { showToast(label) }
    }

    func setDisplayMode(portrait: Bool) {
        isPortraitMode = portrait
        showRemoteCursor = portrait
        sendInput(["type": "display_mode", "mode": portrait ? "portrait" : "landscape"])
        showToast(portrait ? "已切换为原生竖屏模式" : "已切换为 Mac 横屏原屏（双指可缩放）")
        displayResTask?.cancel()
        displayResTask = nil
        if !portrait && !savedLandscapeResID.isEmpty {
            let gen = sessionGeneration
            displayResTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard let self, !Task.isCancelled, self.sessionGeneration == gen, self.isConnected, !self.isPortraitMode else { return }
                self.sendInput(["type": "set_display_resolution", "id": self.savedLandscapeResID])
            }
        }
    }

    func setQuality(_ preset: String) {
        qualityPreset = preset
        savedQualityPreset = preset
        congestionCeilingKbps = 0
        let map: [String: Int] = ["fast": 3000, "low": Self.relayMaxKbps, "balanced": 16000, "ultra": 24000]
        sendBitrateCapped(map[preset] ?? 24000)
    }

    func setFps(_ fps: Int) {
        targetFps = fps
        savedTargetFps = fps
        sendInput(["type": "set_fps", "fps": fps])
        showToast("已切换帧率上限：\(fps) FPS")
    }

    func setResolution(maxWidth: Int) {
        targetMaxWidth = maxWidth
        sendInput(["type": "set_res", "max_width": maxWidth])
    }

    func setCursorVisible(_ show: Bool) {
        showRemoteCursor = show
        sendInput(["type": "set_cursor", "show": show])
    }

    func refreshDisplays() {
        sendInput(["type": "list_displays"])
        sendInput(["type": "list_resolutions"])
    }
    func switchDisplay(id: Int) {
        isPortraitMode = false
        sendInput(["type": "switch_display", "id": id])
    }
    func setDisplayResolution(id: String, label: String) {
        HapticManager.trigger("light")
        if id.hasPrefix("portrait_") {
            savedPortraitResID = id
        } else {
            savedLandscapeResID = id
        }
        sendInput(["type": "set_display_resolution", "id": id])
        showToast("已切换并记住：\(label)")
    }

    func refreshApps() {
        sendInput(["type": "list_apps"])
        sendInput(["type": "list_all_apps"])
    }

    func activateApp(pid: Int, name: String) {
        HapticManager.trigger("light")
        sendInput(["type": "activate_app", "pid": pid])
        showToast("正在切换到 \(name)")
    }

    func openApp(path: String, name: String) {
        HapticManager.trigger("light")
        sendInput(["type": "open_app", "path": path])
        showToast("正在打开 \(name)")
    }

    var currentFontScaleLabel: String {
        if savedAppZoomSteps == 0 { return "100% 还原" }
        return savedAppZoomSteps > 0 ? "字号 +\(savedAppZoomSteps)档" : "字号 \(savedAppZoomSteps)档"
    }

    func sendAppZoom(_ action: String) {
        HapticManager.trigger("light")
        switch action {
        case "in": savedAppZoomSteps = min(8, savedAppZoomSteps + 1)
        case "out": savedAppZoomSteps = max(-4, savedAppZoomSteps - 1)
        default: savedAppZoomSteps = 0
        }
        sendInput(["type": "app_zoom", "action": action])
        showToast(savedAppZoomSteps == 0 ? "已还原应用默认字号 (⌘0)" : "已调整并记住应用字号：\(currentFontScaleLabel)")
    }

    func sendSlicePan(dx: Double) {
        sendInput(["type": "slice_pan", "dx": dx])
    }

    func sendSliceReset() {
        sendInput(["type": "slice_reset"])
    }

    func requestManualKeyboardFocus() {
        sendInput(["type": "focus_input"])
    }

    func pushClipboard() {
        if let text = UIPasteboard.general.string, !text.isEmpty {
            pasteTextToMac(text)
        } else if let img = UIPasteboard.general.image, let jpeg = img.jpegData(compressionQuality: 0.9) {
            sendImageData(jpeg)
        } else {
            showToast("手机剪贴板为空")
        }
    }

    func pullClipboard() {
        sendInput(["type": "get_clipboard"])
    }

    func pullMacFileOrImage() {
        HapticManager.trigger("light")
        sendInput(["type": "pull_file"])
        showToast("正在拉取 Mac 剪贴板文件/图片…")
    }

    func unlockMacScreen(password: String) {
        let pwd = password.trimmingCharacters(in: .newlines)
        guard !pwd.isEmpty else { return }
        HapticManager.trigger("medium")
        sendInput(["type": "unlock_screen", "password": pwd])
        showToast("已发送唤醒与解锁指令到 Mac")
    }

    func setPrivacyScreen(_ enabled: Bool) {
        privacyScreenEnabled = enabled
        HapticManager.trigger("medium")
        sendInput(["type": "privacy_screen", "enabled": enabled])
        showToast(enabled ? "🛡️ 隐私防窥已开启（Mac 屏幕已熄灭）" : "已关闭隐私防窥（Mac 屏幕已亮起）")
    }

    func setAudioEnabled(_ enabled: Bool) {
        audioEnabled = enabled
        HapticManager.trigger("light")
        remoteAudioTrack?.isEnabled = enabled
        let rtcAudio = RTCAudioSession.sharedInstance()
        if enabled {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
            rtcAudio.isAudioEnabled = true
        } else {
            rtcAudio.isAudioEnabled = false
        }
        sendInput(["type": "audio_enabled", "enabled": enabled])
        showToast(enabled ? "🔊 已开启 Mac 声音同步" : "🔇 已静音 Mac 声音")
    }

    func saveIncomingImageToPhotos() {
        guard let file = incomingRemoteFile,
              let data = try? Data(contentsOf: file.url),
              let img = UIImage(data: data) else { return }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: img)
        }) { [weak self] success, err in
            Task { @MainActor [weak self] in
                if success {
                    HapticManager.trigger("success")
                    self?.showToast("已保存 Mac 图片到手机相册")
                    self?.incomingRemoteFile = nil
                } else {
                    HapticManager.trigger("warning")
                    self?.showToast("保存失败，请检查相册权限：\(err?.localizedDescription ?? "")")
                }
            }
        }
    }

    @discardableResult
    private func copyDataToSystemPasteboard(data: Data, name: String, isImage: Bool) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        if isImage {
            if ext == "gif" {
                UIPasteboard.general.setItems([[UTType.gif.identifier: data]], options: [:])
                return true
            }
            if ext == "png" {
                UIPasteboard.general.setItems([[UTType.png.identifier: data]], options: [:])
                return true
            }
            if ext == "jpg" || ext == "jpeg" {
                UIPasteboard.general.setItems([[UTType.jpeg.identifier: data]], options: [:])
                return true
            }
            if let img = UIImage(data: data) {
                UIPasteboard.general.image = img
                return true
            }
            return false
        }
        let utType = UTType(filenameExtension: ext) ?? .data
        UIPasteboard.general.setItems([[utType.identifier: data]], options: [:])
        return true
    }

    func recopyIncomingFileToPasteboard() {
        guard let file = incomingRemoteFile,
              let data = try? Data(contentsOf: file.url), !data.isEmpty else {
            showToast("文件已过期，请在 Mac 上重新复制")
            return
        }
        let ok = copyDataToSystemPasteboard(data: data, name: file.name, isImage: file.isImage)
        if ok {
            HapticManager.trigger("success")
            showToast(file.isImage ? "图片已重新写入剪贴板，去微信粘贴即可发送" : "文件已重新写入剪贴板，点「发微信」可直接发给好友")
        } else {
            HapticManager.trigger("warning")
            showToast("写入剪贴板失败")
        }
    }

    private func activeBulkChannel() -> RTCDataChannel? {
        if let f = fileDC, f.readyState == .open { return f }
        if let c = dc, c.readyState == .open { return c }
        return nil
    }

    private func sendBulk(_ obj: [String: Any]) {
        guard let channel = activeBulkChannel(),
              let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    private func waitForDataChannelBackpressure(limit: UInt64? = nil) async -> Bool {
        let cap = limit ?? (isRelay ? 64_000 : 128_000)
        while let ch = activeBulkChannel(), ch.readyState == .open {
            if ch.bufferedAmount < cap { return true }
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
        return false
    }

    func sendImageData(_ data: Data) {
        showToast("正在传图到 Mac…")
        Task { [weak self] in
            guard let self else { return }
            let b64: String = await Task.detached(priority: .userInitiated) {
                var finalData = data
                if let img = UIImage(data: data), let jpg = img.jpegData(compressionQuality: 0.85) {
                    finalData = jpg
                }
                return finalData.base64EncodedString()
            }.value
            guard await self.waitForDataChannelBackpressure() else { return }
            self.sendBulk(["type": "image_start"])
            let chunkSize = 24000
            var idx = b64.startIndex
            while idx < b64.endIndex {
                guard await self.waitForDataChannelBackpressure() else { return }
                let end = b64.index(idx, offsetBy: chunkSize, limitedBy: b64.endIndex) ?? b64.endIndex
                self.sendBulk(["type": "image_chunk", "data": String(b64[idx..<end])])
                idx = end
            }
            guard await self.waitForDataChannelBackpressure() else { return }
            self.sendBulk(["type": "image_end"])
        }
    }

    func sendFile(url: URL) {
        let name = url.lastPathComponent
        showToast("正在读取：\(name)…")
        Task { [weak self] in
            guard let self else { return }
            let result: (String?, String?) = await Task.detached(priority: .userInitiated) {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let vals = try? url.resourceValues(forKeys: [.fileSizeKey]),
                   let fsize = vals.fileSize, fsize > 30 * 1024 * 1024 {
                    return (nil, "文件超过 30MB 上限")
                }
                guard let data = try? Data(contentsOf: url) else {
                    return (nil, "读取文件失败")
                }
                if data.count > 30 * 1024 * 1024 {
                    return (nil, "文件超过 30MB 上限")
                }
                return (data.base64EncodedString(), nil)
            }.value

            if let errMsg = result.1 {
                self.showToast(errMsg)
                return
            }
            guard let b64 = result.0, await self.waitForDataChannelBackpressure() else { return }
            self.showToast("正在传输：\(name)…")
            self.sendBulk(["type": "file_start", "name": name])
            let chunkSize = 24000
            let totalLen = max(1, b64.count)
            var sentLen = 0
            var lastPct = 0
            var idx = b64.startIndex
            while idx < b64.endIndex {
                guard await self.waitForDataChannelBackpressure() else { return }
                let end = b64.index(idx, offsetBy: chunkSize, limitedBy: b64.endIndex) ?? b64.endIndex
                let piece = String(b64[idx..<end])
                self.sendBulk(["type": "file_chunk", "data": piece])
                sentLen += piece.count
                let pct = min(99, (sentLen * 100) / totalLen)
                if pct - lastPct >= 25 {
                    lastPct = pct
                    self.showToast("正在传输 \(name) (\(pct)%)…")
                }
                idx = end
            }
            guard await self.waitForDataChannelBackpressure() else { return }
            self.sendBulk(["type": "file_end"])
        }
    }

    private func handleDataChannelMessage(_ data: Data) {
        guard let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["type"] as? String else { return }
        switch type {
        case "app_list":
            if let arr = msg["apps"] as? [[String: Any]] {
                runningApps = arr.map {
                    RemoteAppItem(
                        id: "pid-\(($0["pid"] as? Int) ?? 0)",
                        pid: $0["pid"] as? Int,
                        name: ($0["name"] as? String) ?? "App",
                        path: nil,
                        active: ($0["active"] as? Bool) ?? false
                    )
                }
            }
        case "all_apps":
            if let arr = msg["apps"] as? [[String: Any]] {
                allApps = arr.map {
                    RemoteAppItem(
                        id: "path-\(($0["path"] as? String) ?? UUID().uuidString)",
                        pid: nil,
                        name: ($0["name"] as? String) ?? "App",
                        path: $0["path"] as? String,
                        active: false
                    )
                }
            }
        case "display_list":
            if let arr = msg["displays"] as? [[String: Any]] {
                displays = arr.map {
                    RemoteDisplayItem(
                        id: ($0["id"] as? Int) ?? 0,
                        index: ($0["index"] as? Int) ?? 1,
                        width: ($0["width"] as? Int) ?? 0,
                        height: ($0["height"] as? Int) ?? 0,
                        isMain: ($0["main"] as? Bool) ?? false,
                        isActive: ($0["active"] as? Bool) ?? false
                    )
                }
            }
        case "resolution_list":
            if let arr = msg["items"] as? [[String: Any]] {
                displayResolutions = arr.map {
                    RemoteResolutionItem(
                        id: ($0["id"] as? String) ?? "",
                        label: ($0["label"] as? String) ?? "",
                        width: ($0["width"] as? Int) ?? 0,
                        height: ($0["height"] as? Int) ?? 0,
                        isActive: ($0["active"] as? Bool) ?? false
                    )
                }
            }
        case "focus_text":
            if Date() >= suppressAutoKeyboardUntil {
                keyboardRequestedToken += 1
            }
        case "image_pasted":
            HapticManager.trigger("success")
            showToast("图片已传到 Mac 并粘贴")
        case "file_saved":
            let ok = (msg["ok"] as? Bool) ?? false
            let name = (msg["name"] as? String) ?? "文件"
            HapticManager.trigger(ok ? "success" : "warning")
            if ok {
                recentTransfers.insert(name, at: 0)
                if recentTransfers.count > 10 { recentTransfers.removeLast() }
            }
            showToast(ok ? "已传到 Mac 桌面：\(name)" : "文件保存失败：\(name)")
        case "clipboard_data":
            let text = (msg["text"] as? String) ?? ""
            let isAuto = (msg["auto"] as? Bool) ?? false
            if text.isEmpty {
                if !isAuto { showToast("Mac 剪贴板为空") }
            } else {
                UIPasteboard.general.string = text
                if !isAuto {
                    HapticManager.trigger("success")
                    showToast("已同步 Mac 剪贴板到手机")
                }
            }
        case "remote_file_start":
            incomingFileChunks.removeAll()
            let rawName = (msg["name"] as? String) ?? "Mac文件"
            let safeName = URL(fileURLWithPath: rawName).lastPathComponent
            incomingFileName = safeName.isEmpty ? "Mac文件" : safeName
            incomingFileSize = (msg["size"] as? Int) ?? 0
            incomingFileIsImage = (msg["is_image"] as? Bool) ?? false
            incomingTransferID = (msg["transfer_id"] as? Int) ?? 0
            incomingExpectedB64Len = max(1, ((incomingFileSize + 2) / 3) * 4)
            incomingReceivedB64Len = 0
            incomingLastProgressPct = 0
            receivingFileProgressText = "正在同步：\(incomingFileName)…"
        case "remote_file_chunk":
            if let tid = msg["transfer_id"] as? Int, tid != incomingTransferID {
                break
            }
            if let chunk = msg["data"] as? String {
                // Guard against unbounded memory growth (>42MB base64 ≈ >30MB raw)
                if incomingFileChunks.count < 3500 {
                    incomingFileChunks.append(chunk)
                    incomingReceivedB64Len += chunk.count
                    let pct = min(99, (incomingReceivedB64Len * 100) / max(1, incomingExpectedB64Len))
                    if pct - incomingLastProgressPct >= 10 {
                        incomingLastProgressPct = pct
                        receivingFileProgressText = "正在同步：\(incomingFileName) (\(pct)%)"
                    }
                }
            }
        case "remote_file_end":
            if let tid = msg["transfer_id"] as? Int, tid != incomingTransferID {
                break
            }
            let chunks = incomingFileChunks
            incomingFileChunks.removeAll()
            receivingFileProgressText = ""
            let safeName = incomingFileName
            let isImg = incomingFileIsImage
            Task.detached(priority: .userInitiated) { [weak self] in
                let joined = chunks.joined()
                guard let data = Data(base64Encoded: joined), !data.isEmpty, data.count <= 32 * 1024 * 1024 else { return }
                let subDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("myremote-\(UUID().uuidString.prefix(8))", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
                    let dst = subDir.appendingPathComponent(safeName)
                    try data.write(to: dst)
                    let size = data.count
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.incomingTempFiles.append(subDir)
                        let copied = self.copyDataToSystemPasteboard(data: data, name: safeName, isImage: isImg)
                        HapticManager.trigger("success")
                        self.incomingRemoteFile = IncomingRemoteFile(
                            name: safeName,
                            url: dst,
                            size: size,
                            isImage: isImg,
                            copiedToClipboard: copied
                        )
                        if copied {
                            self.showToast(isImg
                                ? "已存入剪贴板，切微信直接粘贴即可发送"
                                : "已存入剪贴板，点底部「发微信」可发送给好友")
                        }
                    }
                } catch {
                    try? FileManager.default.removeItem(at: subDir)
                }
            }
        case "remote_file_notice":
            receivingFileProgressText = ""
            if let notice = msg["message"] as? String, !notice.isEmpty {
                HapticManager.trigger("warning")
                showToast(notice)
            }
        case "remote_file_empty":
            receivingFileProgressText = ""
            showToast("请先在 Mac 上对文件或图片按 ⌘C 复制")
        case "screen_locked":
            isMacScreenLocked = (msg["locked"] as? Bool) ?? false
        case "ai_status":
            handleAIStatusMessage(msg)
        case "local_takeover":
            let reason = (msg["reason"] as? String) ?? "takeover"
            disconnectReason = (reason == "paused") ? "paused" : "takeover"
            isLocalTakeover = true
            isMacScreenLocked = false
            disconnectSession(returnHome: false, sendDisconnectSignal: false)
        default:
            break
        }
    }

    // MARK: - Voice-Driven AI Operator Control

    var isAIRunningOrPending: Bool {
        aiState == "running" || aiState == "confirm"
    }

    private func shouldAttachPhoneClipboard(for text: String) -> Bool {
        let keywords = ["粘贴", "剪贴板", "刚复制", "手机复制", "粘到", "粘进", "贴到", "贴进", "贴过来"]
        return keywords.contains { text.contains($0) }
    }

    private func readPhoneClipboardIfRequested(for text: String) -> String? {
        guard shouldAttachPhoneClipboard(for: text) else { return nil }
        guard let str = UIPasteboard.general.string, !str.isEmpty else { return nil }
        return String(str.prefix(20000))
    }

    func sendAICommand(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !isConnected || dc?.readyState != .open {
            if isSessionActive {
                queuedPreConnectCommand = text
                HapticManager.trigger("light")
                showToast("⏳ 已记住指令，连上 Mac 立即执行：\(text)")
            } else {
                HapticManager.trigger("warning")
                showToast("远程连接尚未就绪")
            }
            return
        }
        queuedPreConnectCommand = nil
        let taskID = UUID().uuidString
        aiAutoDismissTask?.cancel()
        aiActiveTaskID = taskID
        aiLastCommand = text
        aiState = "running"
        aiEngine = "gui"
        aiStep = 0
        aiConfirmID = ""
        aiRiskReason = ""
        aiResultDetail = ""
        aiStatusMessage = "正在分析指令…"
        aiStartedAt = Date()
        aiClickPoint = nil
        aiClickLabel = ""
        aiClickIsHighRisk = false
        recordRecentAICommand(text)

        let pinnedAnchor = aiAnchorPoint
        let pinnedCropped = aiAnchorCropped
        aiAnchorPoint = nil

        let newTask = AIOperatorTaskRecord(
            id: taskID,
            command: pinnedAnchor != nil ? "🎯 \(text)" : text,
            engine: "gui",
            state: "running",
            startedAt: Date(),
            finishedAt: nil,
            steps: [
                AIOperatorStepItem(
                    id: "\(taskID)_init",
                    step: 0,
                    action: "observe",
                    status: pinnedAnchor != nil ? "已携带屏幕落点，正在执行…" : "已下发给 Mac，正在分析指令…",
                    thought: "",
                    state: "running",
                    timestamp: Date()
                )
            ],
            summary: "",
            detail: "",
            confirmID: "",
            riskReason: ""
        )
        aiTaskHistory.append(newTask)
        if aiTaskHistory.count > 20 {
            aiTaskHistory.removeFirst(aiTaskHistory.count - 20)
        }

        HapticManager.trigger("medium")
        var payload: [String: Any] = [
            "type": "ai_command",
            "id": taskID,
            "text": text
        ]
        if let clip = readPhoneClipboardIfRequested(for: text) {
            payload["phone_clipboard"] = clip
        }
        if let pt = pinnedAnchor {
            payload["anchor_x"] = Double(pt.x)
            payload["anchor_y"] = Double(pt.y)
            payload["anchor_cropped"] = pinnedCropped
        }
        sendInput(payload)
    }

    /// Flushes any voice instruction spoken while the connection was still handshaking.
    func flushQueuedPreConnectCommand() {
        guard let cmd = queuedPreConnectCommand, !cmd.isEmpty, isConnected, dc?.readyState == .open else { return }
        queuedPreConnectCommand = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.sendAICommand(cmd)
        }
    }

    /// Skydive-style mid-task interrupt & steer: injects a live voice/text correction without restarting from scratch.
    func sendAISteer(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard isAIRunningOrPending else {
            sendAICommand(text)
            return
        }
        guard isConnected, dc?.readyState == .open else {
            HapticManager.trigger("warning")
            showToast("远程连接尚未就绪")
            return
        }
        aiAutoDismissTask?.cancel()
        aiStatusMessage = "收到插话纠偏：\(text)"
        recordRecentAICommand(text)

        let pinnedAnchor = aiAnchorPoint
        aiAnchorPoint = nil

        if let idx = aiTaskHistory.lastIndex(where: { $0.id == aiActiveTaskID || $0.state == "running" || $0.state == "confirm" }) {
            aiTaskHistory[idx].steps.append(
                AIOperatorStepItem(
                    id: "\(aiActiveTaskID)_steer_\(Int(Date().timeIntervalSince1970 * 1000))",
                    step: max(1, aiStep),
                    action: "steer",
                    status: pinnedAnchor != nil ? "你插话纠偏（含靶点）：\(text)" : "你插话纠偏：\(text)",
                    thought: "已实时注入当前任务，AI 正在立即转向…",
                    state: "running",
                    timestamp: Date()
                )
            )
        }

        HapticManager.trigger("medium")
        var payload: [String: Any] = [
            "type": "ai_steer",
            "text": text
        ]
        if let clip = readPhoneClipboardIfRequested(for: text) {
            payload["phone_clipboard"] = clip
        }
        if let pt = pinnedAnchor {
            payload["anchor_x"] = Double(pt.x)
            payload["anchor_y"] = Double(pt.y)
        }
        sendInput(payload)
    }

    private func recordRecentAICommand(_ text: String) {
        var list = aiRecentCommands.filter { $0 != text }
        list.insert(text, at: 0)
        if list.count > 5 { list = Array(list.prefix(5)) }
        aiRecentCommands = list
        UserDefaults.standard.set(list, forKey: "myremote_ai_recent_cmds_v1")
    }

    func cancelAICommand() {
        aiAutoDismissTask?.cancel()
        sendInput(["type": "ai_cancel"])
        if isAIRunningOrPending {
            aiState = "cancelled"
            aiConfirmID = ""
            aiRiskReason = ""
            aiStatusMessage = "已停止 AI 操控"
            if let idx = aiTaskHistory.lastIndex(where: { $0.id == aiActiveTaskID || $0.state == "running" || $0.state == "confirm" }) {
                aiTaskHistory[idx].state = "cancelled"
                aiTaskHistory[idx].finishedAt = Date()
                aiTaskHistory[idx].summary = "已手动停止"
                for sIdx in aiTaskHistory[idx].steps.indices where aiTaskHistory[idx].steps[sIdx].state == "running" || aiTaskHistory[idx].steps[sIdx].state == "confirm" {
                    aiTaskHistory[idx].steps[sIdx].state = "cancelled"
                }
            }
            HapticManager.trigger("light")
            scheduleAIAutoDismiss(after: 2.5)
        }
    }

    func respondAIConfirm(approved: Bool) {
        guard !aiConfirmID.isEmpty else { return }
        let cid = aiConfirmID
        aiConfirmID = ""
        aiRiskReason = ""
        sendInput([
            "type": "ai_confirm",
            "confirm_id": cid,
            "approved": approved
        ])
        if approved {
            aiState = "running"
            aiStatusMessage = "已确认，继续执行…"
            HapticManager.trigger("medium")
        } else {
            aiState = "cancelled"
            aiStatusMessage = "已取消该操作"
            HapticManager.trigger("light")
            scheduleAIAutoDismiss(after: 2.5)
        }
    }

    func dismissAIStatus() {
        aiAutoDismissTask?.cancel()
        aiState = "idle"
        aiStatusMessage = ""
        aiConfirmID = ""
        aiRiskReason = ""
    }

    private func resetAIState() {
        aiAutoDismissTask?.cancel()
        aiClickClearTask?.cancel()
        aiState = "idle"
        aiEngine = "gui"
        aiStatusMessage = ""
        aiResultDetail = ""
        aiStep = 0
        aiConfirmID = ""
        aiRiskReason = ""
        aiStartedAt = nil
        aiClickPoint = nil
        aiClickLabel = ""
        aiClickIsHighRisk = false
        aiAnchorPoint = nil
        queuedPreConnectCommand = nil
    }

    private func markManualOverrideIfAIRunning() {
        // Only yield control on manual screen touch when GUI visual mode is driving the mouse;
        // let local Google Antigravity continue running cleanly in the background until user taps "停止".
        guard isAIRunningOrPending && aiEngine != "antigravity" else { return }
        aiAutoDismissTask?.cancel()
        aiClickClearTask?.cancel()
        aiState = "cancelled"
        aiConfirmID = ""
        aiRiskReason = ""
        aiClickPoint = nil
        aiClickIsHighRisk = false
        aiStatusMessage = "已切换为手动操作"
        HapticManager.trigger("light")
        showToast("🖐️ 已交回手动控制")
        scheduleAIAutoDismiss(after: 2.2)
    }

    private func scheduleAIAutoDismiss(after seconds: Double) {
        aiAutoDismissTask?.cancel()
        aiAutoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if !self.isAIRunningOrPending {
                self.aiState = "idle"
                self.aiStatusMessage = ""
            }
        }
    }

    private func handleAIStatusMessage(_ msg: [String: Any]) {
        let taskID = (msg["task_id"] as? String) ?? aiActiveTaskID
        let state = (msg["state"] as? String) ?? "running"
        let engine = (msg["engine"] as? String) ?? aiEngine
        let action = (msg["action"] as? String) ?? ""
        let message = (msg["message"] as? String) ?? ""
        let detail = (msg["detail"] as? String) ?? ""
        let thought = (msg["thought"] as? String) ?? ""
        let step = (msg["step"] as? NSNumber)?.intValue ?? aiStep
        let maxSteps = (msg["max_steps"] as? NSNumber)?.intValue ?? aiMaxSteps
        let confirmID = (msg["confirm_id"] as? String) ?? ""
        let riskReason = (msg["risk_reason"] as? String) ?? ""

        aiAutoDismissTask?.cancel()
        aiState = state
        aiEngine = engine
        aiStep = step
        aiMaxSteps = max(1, maxSteps)
        if !message.isEmpty {
            aiStatusMessage = message
        }
        if !detail.isEmpty {
            aiResultDetail = detail
        } else if state == "running" {
            aiResultDetail = ""
        }
        aiConfirmID = confirmID
        aiRiskReason = riskReason

        // Update structured command timeline for the dedicated Voice Command & Thought Console
        if let idx = aiTaskHistory.lastIndex(where: { $0.id == taskID }) ?? aiTaskHistory.indices.last {
            aiTaskHistory[idx].engine = engine
            aiTaskHistory[idx].state = state
            aiTaskHistory[idx].confirmID = confirmID
            aiTaskHistory[idx].riskReason = riskReason
            if !detail.isEmpty {
                aiTaskHistory[idx].detail = detail
            }
            if state == "done" || state == "error" || state == "cancelled" {
                aiTaskHistory[idx].finishedAt = Date()
                if !message.isEmpty {
                    aiTaskHistory[idx].summary = message
                }
                for sIdx in aiTaskHistory[idx].steps.indices where aiTaskHistory[idx].steps[sIdx].state == "running" || aiTaskHistory[idx].steps[sIdx].state == "confirm" {
                    aiTaskHistory[idx].steps[sIdx].state = (state == "done") ? "done" : state
                }
                if !thought.isEmpty {
                    let finalStepID = "\(taskID)_final_\(step)"
                    if !aiTaskHistory[idx].steps.contains(where: { $0.id == finalStepID }) {
                        aiTaskHistory[idx].steps.append(
                            AIOperatorStepItem(
                                id: finalStepID,
                                step: max(step, 1),
                                action: action.isEmpty ? state : action,
                                status: message.isEmpty ? "任务结束" : message,
                                thought: thought,
                                state: state,
                                timestamp: Date()
                            )
                        )
                    }
                }
            } else {
                // Remove initial placeholder once real step arrives
                if aiTaskHistory[idx].steps.count == 1 && aiTaskHistory[idx].steps[0].id.hasSuffix("_init") && step > 0 {
                    aiTaskHistory[idx].steps.removeAll()
                }
                // Mark previous running steps as completed before adding/updating current step
                let stepKey = "\(taskID)_s\(step)_\(action)"
                if let existingIdx = aiTaskHistory[idx].steps.lastIndex(where: { $0.id == stepKey }) {
                    if !message.isEmpty { aiTaskHistory[idx].steps[existingIdx].status = message }
                    if !thought.isEmpty { aiTaskHistory[idx].steps[existingIdx].thought = thought }
                    aiTaskHistory[idx].steps[existingIdx].state = state
                } else {
                    for sIdx in aiTaskHistory[idx].steps.indices where aiTaskHistory[idx].steps[sIdx].state == "running" {
                        aiTaskHistory[idx].steps[sIdx].state = "done"
                    }
                    aiTaskHistory[idx].steps.append(
                        AIOperatorStepItem(
                            id: stepKey,
                            step: step,
                            action: action,
                            status: message.isEmpty ? "正在执行…" : message,
                            thought: thought,
                            state: state,
                            timestamp: Date()
                        )
                    )
                }
            }
        }

        if let nx = (msg["x"] as? NSNumber)?.doubleValue,
           let ny = (msg["y"] as? NSNumber)?.doubleValue,
           nx >= 0, nx <= 1, ny >= 0, ny <= 1 {
            aiClickCropped = (msg["cropped"] as? Bool) ?? false
            aiClickPoint = CGPoint(x: nx, y: ny)
            aiClickIsHighRisk = (state == "confirm")
            aiClickLabel = state == "confirm"
                ? (riskReason.isEmpty ? "待确认操作" : riskReason)
                : message
            aiClickToken &+= 1
            aiClickClearTask?.cancel()
            if state != "confirm" {
                aiClickClearTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    guard !Task.isCancelled else { return }
                    self?.aiClickPoint = nil
                    self?.aiClickLabel = ""
                }
            }
        } else if state != "confirm" && aiClickIsHighRisk {
            aiClickPoint = nil
            aiClickLabel = ""
            aiClickIsHighRisk = false
        }

        if state != "running" && state != "confirm" {
            aiStartedAt = nil
        }

        switch state {
        case "running":
            // Skydive-style natural short voice milestone feedback on key transitions
            if ["open_app", "open_url", "switch_display", "steer"].contains(action), !message.isEmpty {
                let shortMsg = message.count > 16 ? String(message.prefix(16)) : message
                lastVoiceMilestoneText = shortMsg
                lastVoiceMilestoneToken &+= 1
            }
        case "confirm":
            HapticManager.trigger("warning")
            let alertSpeak = riskReason.isEmpty ? "需要你确认是否继续执行" : "需要你确认：\(riskReason)"
            lastVoiceAnnouncementText = alertSpeak
            lastVoiceAnnouncementToken &+= 1
        case "done":
            HapticManager.trigger("success")
            let doneSpeak = message.isEmpty ? "已完成" : message
            lastVoiceAnnouncementText = doneSpeak
            lastVoiceAnnouncementToken &+= 1
            scheduleAIAutoDismiss(after: aiResultDetail.count > 48 ? 10.0 : 4.5)
        case "cancelled":
            scheduleAIAutoDismiss(after: 2.5)
        case "error":
            if !message.isEmpty {
                lastVoiceAnnouncementText = message
                lastVoiceAnnouncementToken &+= 1
            }
            HapticManager.trigger("warning")
            scheduleAIAutoDismiss(after: 6.0)
        default:
            break
        }
    }
}

// MARK: - URLSessionWebSocketDelegate (Exact Open Detection)

extension NativeRemoteClient: URLSessionWebSocketDelegate {
    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        Task { @MainActor [weak self] in
            guard let self, self.wsTask === webSocketTask else { return }
            self.signalingConnected = true
            self.wsReconnectAttempts = 0
            self.flushPendingSignals()
        }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { @MainActor [weak self] in
            guard let self, self.wsTask === webSocketTask else { return }
            self.signalingConnected = false
            self.scheduleWSReconnect(for: webSocketTask)
        }
    }
}

// MARK: - RTCPeerConnectionDelegate & RTCDataChannelDelegate

extension NativeRemoteClient: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let track = stream.videoTracks.first {
            Task { @MainActor [weak self] in
                guard let self, self.pc === peerConnection else { return }
                self.remoteVideoTrack = track
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Task { @MainActor [weak self] in
            guard let self, self.pc === peerConnection else { return }
            if newState == .connected || newState == .completed {
                self.iceDisconnectTask?.cancel()
                self.connectWatchdogTask?.cancel()
                self.autoRetryCount = 0
                self.isConnected = true
                if self.connectionStatusText.contains("打洞") || self.connectionStatusText.contains("重连") || self.connectionStatusText.contains("恢复") {
                    self.connectionStatusText = "已连接"
                }
                self.updateLiveActivity()
            } else if newState == .disconnected {
                // Network handoff (Wi-Fi <-> 5G): wait 1.5s then try seamless ICE restart first!
                self.isConnected = false
                self.connectionStatusText = "网络切换，正在自动恢复…"
                self.updateLiveActivity()
                self.iceDisconnectTask?.cancel()
                self.iceDisconnectTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard let self, !Task.isCancelled, self.pc === peerConnection, self.isSessionActive, !self.isConnected, !self.isLocalTakeover, let dev = self.activeDevice else { return }
                    self.attemptICERestartOrRebuild(fallbackDevice: dev)
                }
            } else if newState == .failed {
                self.isConnected = false
                self.updateLiveActivity()
                let gen = self.sessionGeneration
                if self.isSessionActive && !self.isLocalTakeover, let dev = self.activeDevice, self.autoRetryCount < 2 {
                    self.autoRetryCount += 1
                    self.connectionStatusText = "连接中断，正在自动重连…"
                    _ = await self.refreshICEConfigIfNeeded(force: true)
                    guard self.sessionGeneration == gen, self.pc === peerConnection, self.isSessionActive, !self.isLocalTakeover else { return }
                    self.connectSignaling()
                    self.startSession(device: dev, portrait: self.isPortraitMode)
                } else if self.isSessionActive && !self.isLocalTakeover {
                    self.disconnectReason = "network"
                    self.isLocalTakeover = true
                    self.disconnectSession(returnHome: false, sendDisconnectSignal: false)
                }
            } else if newState == .closed {
                self.isConnected = false
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    nonisolated private static func isBlockedOverlayCandidate(_ sdp: String) -> Bool {
        if sdp.contains(" 169.254.") || sdp.contains(" fe80:") || sdp.contains(" fd7a:115c:a1e0:") {
            return true
        }
        let parts = sdp.split(separator: " ")
        if parts.count >= 5 {
            let ipParts = parts[4].split(separator: ".")
            if ipParts.count == 4, let a = Int(ipParts[0]), let b = Int(ipParts[1]) {
                // Always block Clash Fake-IP (198.18.0.0/15)
                if a == 198 && (b == 18 || b == 19) { return true }
                // For 100.64.0.0/10, only filter local Tailscale host candidates (preserve ISP CGNAT srflx/prflx!)
                if a == 100 && b >= 64 && b <= 127 && sdp.contains(" typ host") {
                    return true
                }
            }
        }
        return false
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        if Self.isBlockedOverlayCandidate(candidate.sdp) {
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.pc === peerConnection, let dev = self.activeDevice else { return }
            let msg: [String: Any] = [
                "type": "ice",
                "target_id": dev.id,
                "session_id": self.activeSessionID,
                "payload": [
                    "candidate": candidate.sdp,
                    "sdpMid": candidate.sdpMid ?? "",
                    "sdpMLineIndex": candidate.sdpMLineIndex
                ]
            ]
            if !self.offerSentForCurrentPC {
                self.pendingLocalCandidates.append(msg)
            } else {
                self.sendSignal(msg)
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        Task { @MainActor [weak self] in
            guard let self, self.pc === peerConnection else { return }
            if dataChannel.label == "file" {
                self.fileDC = dataChannel
            } else {
                self.dc = dataChannel
            }
            dataChannel.delegate = self
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
        if let track = transceiver.receiver.track as? RTCVideoTrack {
            Task { @MainActor [weak self] in
                guard let self, self.pc === peerConnection else { return }
                self.remoteVideoTrack = track
            }
        } else if let audioTrack = transceiver.receiver.track as? RTCAudioTrack {
            Task { @MainActor [weak self] in
                guard let self, self.pc === peerConnection else { return }
                self.remoteAudioTrack = audioTrack
                audioTrack.isEnabled = self.audioEnabled
            }
        }
    }
}

extension NativeRemoteClient: RTCDataChannelDelegate {
    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        Task { @MainActor [weak self] in
            guard let self, self.dc === dataChannel else { return }
            if dataChannel.readyState == .open {
                self.isConnected = true
                if let dev = self.activeDevice {
                    self.startLiveActivity(deviceName: dev.displayName)
                }
                self.flushQueuedPreConnectCommand()
                // Probe active ICE path BEFORE picking initial bitrate so Relay never gets blasted with 24Mbps on frame 1!
                if let peer = self.pc {
                    let report = await peer.statistics()
                    self.processStatsReport(report)
                }
                guard self.dc === dataChannel, self.isConnected else { return }
                if self.autoNetworkQuality && self.isCellularNetwork {
                    self.qualityPreset = "low"
                    self.targetFps = 30
                    self.sendBitrateCapped(self.isPortraitMode ? 2400 : 2800)
                    self.sendInput(["type": "set_fps", "fps": 30])
                    self.showToast("已启用 5G 流畅自适应 (30fps)")
                } else if self.autoNetworkQuality && self.isRelay {
                    self.applyAutoNetworkQuality(announce: true)
                } else {
                    let q = self.savedQualityPreset.isEmpty ? "ultra" : self.savedQualityPreset
                    let map: [String: Int] = ["fast": 3000, "low": Self.relayMaxKbps, "balanced": 16000, "ultra": 24000]
                    self.qualityPreset = q
                    self.sendBitrateCapped(map[q] ?? 24000)
                    let desiredFps = self.savedTargetFps >= 30 ? self.savedTargetFps : 60
                    self.targetFps = desiredFps
                    self.sendInput(["type": "set_fps", "fps": desiredFps])
                }
                self.sendInput(["type": "display_mode", "mode": self.isPortraitMode ? "portrait" : "landscape"])
                if self.savedAppZoomSteps != 0 {
                    self.sendInput(["type": "app_zoom_set", "steps": self.savedAppZoomSteps])
                }
                self.refreshDisplays()

                // Apply persisted Landscape resolution if needed
                if !self.isPortraitMode && !self.savedLandscapeResID.isEmpty {
                    let gen = self.sessionGeneration
                    self.displayResTask?.cancel()
                    self.displayResTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 650_000_000)
                        guard let self, !Task.isCancelled, self.sessionGeneration == gen, self.isConnected, !self.isPortraitMode else { return }
                        self.sendInput(["type": "set_display_resolution", "id": self.savedLandscapeResID])
                    }
                }
            }
        }
    }

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data
        Task { @MainActor [weak self] in
            guard let self, (self.dc === dataChannel || self.fileDC === dataChannel) else { return }
            self.handleDataChannelMessage(data)
        }
    }
}
