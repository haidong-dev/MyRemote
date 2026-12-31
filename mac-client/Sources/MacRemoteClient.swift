import Foundation
import AppKit
@preconcurrency import WebRTC
import Combine

struct DesktopRemoteDevice: Identifiable, Hashable, Codable {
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

    var metaText: String {
        var parts: [String] = []
        if let w = width, let h = height, w > 0, h > 0 {
            parts.append("\(w)×\(h)")
        } else {
            parts.append(os ?? "macOS")
        }
        if let b = battery, b > 0 {
            parts.append("\(charging == true ? "⚡" : "🔋")\(b)%")
        }
        if let v = version, !v.isEmpty {
            parts.append(v)
        }
        return parts.joined(separator: " · ")
    }
}

struct RemoteDisplayInfo: Identifiable, Hashable {
    let id: Int
    let index: Int
    let width: Int
    let height: Int
    let main: Bool
    let active: Bool

    var label: String {
        main ? "主屏" : "屏 \(index)"
    }
}

private struct AuthAPIResponse: Decodable {
    struct IceServerItem: Decodable {
        let urls: [String]
        let username: String?
        let credential: String?

        enum CodingKeys: String, CodingKey { case urls, username, credential }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let arr = try? c.decode([String].self, forKey: .urls) {
                urls = arr
            } else if let single = try? c.decode(String.self, forKey: .urls) {
                urls = [single]
            } else {
                urls = []
            }
            username = try? c.decode(String.self, forKey: .username)
            credential = try? c.decode(String.self, forKey: .credential)
        }
    }
    let ice_servers: [IceServerItem]?
    let ice_expires_at: Double?
    let ws_token: String?
    let ws_token_expires_at: Double?
}

@MainActor
final class MacRemoteClient: NSObject, ObservableObject {
    @Published var serverURL: String
    @Published var deviceCode: String
    @Published var password: String
    @Published var isAuthenticated: Bool = false
    @Published var wsOnline: Bool = false
    @Published var authError: String = ""
    @Published var isLoggingIn: Bool = false
    @Published var devices: [DesktopRemoteDevice] = []

    @Published var connectedDevice: DesktopRemoteDevice? = nil
    @Published var isInSession: Bool = false
    @Published var isConnectionFailed: Bool = false
    @Published var isReconnecting: Bool = false
    @Published var hasReceivedVideo: Bool = false
    @Published var connectionStateText: String = "连接中..."
    @Published var pairType: String = "" // "p2p" | "relay"
    @Published var rttMs: Int = 0
    @Published var fps: Int = 0
    @Published var mbps: String = "--"
    @Published var toastText: String = ""
    @Published var videoTrack: RTCVideoTrack? = nil
    @Published var videoSize: CGSize = CGSize(width: 2940, height: 1912)
    @Published var selectedQuality: String = "ultra" // "ultra" | "balanced" | "low"
    @Published var hideRemoteCursor: Bool = true
    @Published var isScreenLocked: Bool = false
    @Published var displays: [RemoteDisplayInfo] = []

    @Published var isAuxStream: Bool = false
    @Published var targetDisplayID: Int = 0
    @Published var auxWindowLabel: String = ""

    let localAgentId: String?

    private static let serverKey = "myremote.desktop.server"
    private static let deviceCodeKey = "myremote.desktop.deviceCode"
    private static let passKey = "myremote.desktop.password"
    private static let lastDeviceKey = "myremote.desktop.lastDevice"
    private static let relayMaxKbps = 4200

    private let controllerId: String
    private var iceServers: [RTCIceServer] = []
    private var iceFetchedAt: Date = .distantPast
    private var iceExpiresAt: Date = .distantPast
    private var wsToken: String = ""
    private var wsTokenExpiresAt: Date = .distantPast
    private var lastRateLimitedAt: Date = .distantPast
    private var isRefreshingCredentials: Bool = false
    private var wsSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var wsPingTimer: Timer?
    private var wsReconnectTimer: Timer?
    private var wsReconnectAttempts: Int = 0
    private var signalingGen: Int = 0
    private var lastPongAt: Date = .distantPast
    private var pendingSignalQueue: [[String: Any]] = []
    private var wakeObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    private let factory: RTCPeerConnectionFactory
    private var pc: RTCPeerConnection?
    private var inputDC: RTCDataChannel?
    private var pointerDC: RTCDataChannel?
    private var fileDC: RTCDataChannel?
    private var activeTargetId: String?
    private var activeSessionId: String = ""
    private var sessionGen: Int = 0
    private var manualDisconnect: Bool = false
    private var autoReconnectTimer: Timer?
    private var autoReconnectAttempts: Int = 0
    private var pendingLocalCandidates: [[String: Any]] = []
    private var offerSentForCurrentPC: Bool = false
    private var pendingRemoteCandidates: [RTCIceCandidate] = []
    private var remoteDescSet: Bool = false
    private var pointerSeq: UInt64 = 0

    // Stats & Adaptive tracking
    private var statsTimer: Timer?
    private var lastBytesReceived: UInt64 = 0
    private var lastBytesTime: CFTimeInterval = 0
    private var lastFreezeCount: UInt64 = 0
    private var lastAutoKeyframeAt: CFTimeInterval = 0
    private var lastAdaptiveMode: String = ""
    private var manualQualityPicked: Bool = false
    private var currentBitrateKbps: Int = 4000

    // Native Zero-Delay Clipboard Sync
    private var clipboardTimer: Timer?
    private var lastLocalChangeCount: Int = NSPasteboard.general.changeCount
    private var incomingRemoteFileName: String = ""
    private var incomingRemoteFileIsImage: Bool = false
    private var incomingRemoteFileChunks: [String] = []
    private var toastTimer: Timer?

    override init() {
        let savedServer = UserDefaults.standard.string(forKey: Self.serverKey) ?? ""
        let savedCode = UserDefaults.standard.string(forKey: Self.deviceCodeKey) ?? ""
        let savedPass = UserDefaults.standard.string(forKey: Self.passKey) ?? ""
        self.serverURL = savedServer
        self.deviceCode = savedCode
        self.password = savedPass
        self.controllerId = "mac-desk-" + String(UUID().uuidString.prefix(8)).lowercased()
        self.localAgentId = Self.detectLocalAgentId()

        RTCInitializeSSL()
        let encFactory = RTCDefaultVideoEncoderFactory()
        let decFactory = RTCDefaultVideoDecoderFactory()
        self.factory = RTCPeerConnectionFactory(encoderFactory: encFactory, decoderFactory: decFactory)

        super.init()

        self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleSystemWakeOrActivate(isWake: true)
            }
        }
        self.activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleSystemWakeOrActivate(isWake: false)
            }
        }

        if !self.password.isEmpty {
            Task { await self.login(auto: true) }
        }
    }

    deinit {
        if let obs = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        if let obs = activeObserver { NotificationCenter.default.removeObserver(obs) }
        wsPingTimer?.invalidate()
        wsReconnectTimer?.invalidate()
        autoReconnectTimer?.invalidate()
        statsTimer?.invalidate()
        clipboardTimer?.invalidate()
    }

    nonisolated private static func detectLocalAgentId() -> String? {
        let plistPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/com.myremote.agent.plist")
        guard let data = FileManager.default.contents(atPath: plistPath),
              let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let args = obj["ProgramArguments"] as? [String] else {
            return nil
        }
        if let idx = args.firstIndex(of: "-id"), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }

    func isLocalDevice(_ device: DesktopRemoteDevice) -> Bool {
        guard let localAgentId, !localAgentId.isEmpty else { return false }
        return device.id == localAgentId
    }

    func reconnectCurrentDevice() {
        guard let dev = connectedDevice else { return }
        connectToDevice(dev)
    }

    func showToast(_ msg: String) {
        toastText = msg
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.toastText = "" }
        }
    }

    private func normalizedBaseURL() -> String {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            let lower = s.lowercased()
            let isLocal = lower.hasPrefix("192.168.") || lower.hasPrefix("10.") || lower.hasPrefix("172.") ||
                lower.hasPrefix("127.") || lower.hasPrefix("localhost") || lower.contains(".local")
            s = (isLocal ? "http://" : "https://") + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    func login(auto: Bool = false) async {
        let base = normalizedBaseURL()
        let pass = password.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = deviceCode
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pass.isEmpty else {
            if !auto { authError = "请输入访问密码或配对密码" }
            return
        }
        isLoggingIn = true
        authError = ""
        defer { isLoggingIn = false }

        let usePairAuth = !cleanCode.isEmpty
        let endpoint = usePairAuth ? "\(base)/api/pair/auth" : "\(base)/api/auth"
        guard let url = URL(string: endpoint) else {
            authError = "服务器或局域网地址格式无效"
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 12
        let bodyObj: [String: Any] = usePairAuth
            ? ["device_id": cleanCode, "password": pass]
            : ["password": pass]
        req.httpBody = try? JSONSerialization.data(withJSONObject: bodyObj)

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                authError = "网络无响应"
                return
            }
            if http.statusCode == 429 {
                authError = "尝试次数过多，请稍后再试"
                return
            }
            guard http.statusCode == 200 else {
                authError = usePairAuth ? "设备码或配对密码错误 (\(http.statusCode))" : "密码错误 (\(http.statusCode))"
                return
            }
            let decoded = try JSONDecoder().decode(AuthAPIResponse.self, from: data)
            self.applyAuthResponse(decoded)
            UserDefaults.standard.set(base, forKey: Self.serverKey)
            UserDefaults.standard.set(cleanCode, forKey: Self.deviceCodeKey)
            UserDefaults.standard.set(pass, forKey: Self.passKey)
            self.isAuthenticated = true
            self.connectSignaling()
        } catch {
            authError = "连接失败：\(error.localizedDescription)"
        }
    }

    private func applyAuthResponse(_ decoded: AuthAPIResponse) {
        let servers = (decoded.ice_servers ?? []).map { item -> RTCIceServer in
            if let u = item.username, let c = item.credential, !u.isEmpty {
                return RTCIceServer(urlStrings: item.urls, username: u, credential: c)
            }
            return RTCIceServer(urlStrings: item.urls)
        }
        if !servers.isEmpty {
            self.iceServers = servers
            self.iceFetchedAt = Date()
        }
        if let exp = decoded.ice_expires_at, exp > 0 {
            self.iceExpiresAt = Date(timeIntervalSince1970: exp)
        } else {
            self.iceExpiresAt = Date().addingTimeInterval(20 * 3600)
        }
        if let tok = decoded.ws_token, !tok.isEmpty {
            self.wsToken = tok
        }
        if let tokExp = decoded.ws_token_expires_at, tokExp > 0 {
            self.wsTokenExpiresAt = Date(timeIntervalSince1970: tokExp)
        } else {
            self.wsTokenExpiresAt = Date().addingTimeInterval(10 * 3600)
        }
    }

    @discardableResult
    func refreshCredentialsIfNeeded(force: Bool = false) async -> Bool {
        let pass = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pass.isEmpty else { return false }

        let now = Date()
        let tokenExpiring = wsToken.isEmpty || now > wsTokenExpiresAt.addingTimeInterval(-1800)
        let iceExpiring = iceServers.isEmpty || now > iceExpiresAt.addingTimeInterval(-7200) || now.timeIntervalSince(iceFetchedAt) > 10 * 3600
        guard force || tokenExpiring || iceExpiring else { return true }

        // Respect server 429 cooldown so we never trigger an IP rate-limit storm
        if now.timeIntervalSince(lastRateLimitedAt) < 35 {
            return false
        }
        if isRefreshingCredentials { return !wsToken.isEmpty && !tokenExpiring }
        isRefreshingCredentials = true
        defer { isRefreshingCredentials = false }

        let base = normalizedBaseURL()
        guard let url = URL(string: "\(base)/api/auth") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 12
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["password": pass])

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            if http.statusCode == 429 {
                self.lastRateLimitedAt = Date()
                return false
            }
            if http.statusCode == 401 {
                self.wsToken = ""
                self.wsTokenExpiresAt = .distantPast
                self.authError = "访问密码已变更，请重新登录"
                self.isAuthenticated = false
                self.wsOnline = false
                return false
            }
            guard http.statusCode == 200 else { return false }
            let decoded = try JSONDecoder().decode(AuthAPIResponse.self, from: data)
            self.applyAuthResponse(decoded)
            return true
        } catch {
            return false
        }
    }

    private func handleSystemWakeOrActivate(isWake: Bool) async {
        guard isAuthenticated, !password.isEmpty else { return }
        let tokenExpiring = wsToken.isEmpty || Date() > wsTokenExpiresAt.addingTimeInterval(-1800)
        if isWake || !wsOnline || tokenExpiring {
            if tokenExpiring {
                _ = await refreshCredentialsIfNeeded(force: true)
            }
            if isWake || !wsOnline {
                wsReconnectAttempts = 0
                connectSignaling()
            }
            return
        }
        // Quick liveness ping when app becomes active to catch silently dropped sockets after standby
        if let task = wsTask {
            let alive = await pingWebSocketWithTimeout(task: task, timeoutNs: 2_500_000_000)
            if !alive && wsTask === task {
                wsOnline = false
                wsReconnectAttempts = 0
                _ = await refreshCredentialsIfNeeded(force: Date() > wsTokenExpiresAt.addingTimeInterval(-1800))
                connectSignaling()
            }
        }
    }

    private func pingWebSocketWithTimeout(task: URLSessionWebSocketTask, timeoutNs: UInt64) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { cont in
                    task.sendPing { err in
                        cont.resume(returning: err == nil)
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

    func logout() {
        disconnectRemote(manual: true)
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        wsSession?.invalidateAndCancel()
        wsSession = nil
        wsPingTimer?.invalidate()
        wsReconnectTimer?.invalidate()
        pendingSignalQueue.removeAll()
        wsToken = ""
        wsTokenExpiresAt = .distantPast
        iceExpiresAt = .distantPast
        iceFetchedAt = .distantPast
        wsOnline = false
        isAuthenticated = false
        devices = []
        UserDefaults.standard.removeObject(forKey: Self.passKey)
        password = ""
    }

    // MARK: - WebSocket Signaling

    func connectSignaling() {
        guard isAuthenticated, !password.isEmpty else { return }
        signalingGen += 1
        let myGen = signalingGen
        wsReconnectTimer?.invalidate()
        wsReconnectTimer = nil
        wsPingTimer?.invalidate()
        wsPingTimer = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        wsOnline = false

        Task { @MainActor [weak self] in
            guard let self, self.signalingGen == myGen, self.isAuthenticated else { return }
            let tokenExpired = self.wsToken.isEmpty || Date() > self.wsTokenExpiresAt.addingTimeInterval(-1800)
            if tokenExpired {
                let ok = await self.refreshCredentialsIfNeeded(force: true)
                guard self.signalingGen == myGen, self.isAuthenticated else { return }
                if !ok && self.wsToken.isEmpty {
                    self.scheduleWSReconnect(gen: myGen, forceRefreshOnRetry: true)
                    return
                }
            }
            // If wsToken is STILL expired (e.g. refresh failed due to transient offline/429), do NOT send expired token!
            if !self.wsToken.isEmpty && Date() >= self.wsTokenExpiresAt {
                self.scheduleWSReconnect(gen: myGen, forceRefreshOnRetry: true)
                return
            }

            let base = self.normalizedBaseURL()
            let wsBase = base.replacingOccurrences(of: "https://", with: "wss://")
                .replacingOccurrences(of: "http://", with: "ws://")
            let authParam = !self.wsToken.isEmpty
                ? "token=\(self.wsToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? self.wsToken)"
                : "pass=\(self.password.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? self.password)"
            guard let url = URL(string: "\(wsBase)/ws?role=controller&id=\(self.controllerId)&\(authParam)") else { return }

            var req = URLRequest(url: url, timeoutInterval: 12)
            if !self.wsToken.isEmpty {
                req.setValue(self.wsToken, forHTTPHeaderField: "X-Remote-Token")
            } else {
                req.setValue(self.password, forHTTPHeaderField: "X-Remote-Pass")
            }

            if self.wsSession == nil {
                self.wsSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            }
            guard let task = self.wsSession?.webSocketTask(with: req) else { return }
            self.wsTask = task
            self.lastPongAt = Date()
            task.resume()

            self.wsPingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.signalingGen == myGen, let curTask = self.wsTask else { return }
                    if self.wsOnline {
                        if Date().timeIntervalSince(self.lastPongAt) > 55 {
                            self.handleWSFailure(task: curTask, gen: myGen, forceRefresh: false)
                            return
                        }
                        self.sendSignal(["type": "ping"])
                    }
                }
            }

            self.receiveNextWSMessage(task: task, gen: myGen)
        }
    }

    private func flushPendingSignals() {
        guard wsOnline, !pendingSignalQueue.isEmpty else { return }
        let batch = pendingSignalQueue
        pendingSignalQueue.removeAll()
        for item in batch {
            sendSignal(item)
        }
    }

    private func handleWSFailure(task: URLSessionWebSocketTask, gen: Int, forceRefresh: Bool) {
        guard self.signalingGen == gen, self.wsTask === task else { return }
        self.wsOnline = false
        self.wsPingTimer?.invalidate()
        self.wsPingTimer = nil
        task.cancel(with: .goingAway, reason: nil)
        self.wsTask = nil
        scheduleWSReconnect(gen: gen, forceRefreshOnRetry: forceRefresh || self.wsReconnectAttempts >= 0)
    }

    private func scheduleWSReconnect(gen: Int, forceRefreshOnRetry: Bool) {
        guard self.signalingGen == gen, self.isAuthenticated else { return }
        wsReconnectTimer?.invalidate()
        let attempt = min(6, wsReconnectAttempts)
        wsReconnectAttempts += 1
        var delay = min(20.0, 1.8 * pow(1.65, Double(attempt)))
        let sinceRateLimit = Date().timeIntervalSince(lastRateLimitedAt)
        if sinceRateLimit < 40 {
            delay = max(delay, 42.0 - sinceRateLimit)
        }
        wsReconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.signalingGen == gen, self.isAuthenticated else { return }
                let tokenExpiring = self.wsToken.isEmpty || Date() > self.wsTokenExpiresAt.addingTimeInterval(-1800)
                if forceRefreshOnRetry || tokenExpiring {
                    _ = await self.refreshCredentialsIfNeeded(force: true)
                }
                guard self.signalingGen == gen, self.isAuthenticated else { return }
                self.connectSignaling()
            }
        }
    }

    private func receiveNextWSMessage(task: URLSessionWebSocketTask, gen: Int) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.signalingGen == gen, self.wsTask === task else { return }
                switch result {
                case .success(let message):
                    self.lastPongAt = Date()
                    if !self.wsOnline {
                        self.wsOnline = true
                        self.wsReconnectAttempts = 0
                        self.flushPendingSignals()
                    }
                    switch message {
                    case .string(let text):
                        self.handleSignalText(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.handleSignalText(text)
                        }
                    @unknown default:
                        break
                    }
                    self.receiveNextWSMessage(task: task, gen: gen)
                case .failure(let err):
                    let httpStatus = (task.response as? HTTPURLResponse)?.statusCode ?? 0
                    if httpStatus == 429 {
                        self.lastRateLimitedAt = Date()
                    } else if httpStatus == 401 {
                        self.wsToken = ""
                        self.wsTokenExpiresAt = .distantPast
                    }
                    _ = err
                    self.handleWSFailure(task: task, gen: gen, forceRefresh: httpStatus == 401 || !self.wsOnline)
                }
            }
        }
    }

    private func sendSignal(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else { return }
        guard let wsTask, wsOnline else {
            if (dict["type"] as? String) != "ping" {
                pendingSignalQueue.append(dict)
                if pendingSignalQueue.count > 48 {
                    pendingSignalQueue.removeFirst(pendingSignalQueue.count - 48)
                }
            }
            return
        }
        wsTask.send(.string(text)) { _ in }
    }

    private func handleSignalText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        switch type {
        case "pong":
            lastPongAt = Date()
        case "devices":
            if let payload = obj["payload"],
               let pData = try? JSONSerialization.data(withJSONObject: payload),
               let list = try? JSONDecoder().decode([DesktopRemoteDevice].self, from: pData) {
                self.devices = list.sorted { a, b in
                    let aLocal = self.isLocalDevice(a)
                    let bLocal = self.isLocalDevice(b)
                    if aLocal != bLocal { return !aLocal }
                    if a.id == "mac-main" && b.id != "mac-main" { return true }
                    if b.id == "mac-main" && a.id != "mac-main" { return false }
                    return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
                }
                // If waiting to auto-reconnect and our target device just came back online (e.g. agent restarted), reconnect immediately!
                if self.isInSession && !self.manualDisconnect && (self.isReconnecting || self.isConnectionFailed),
                   let cur = self.connectedDevice,
                   list.contains(where: { $0.id == cur.id }) {
                    self.scheduleAutoReconnect(delay: 0.35, reason: "目标 Mac 已恢复在线，正在重连...")
                }
            }
        case "answer":
            guard let sId = obj["session_id"] as? String, sId == activeSessionId,
                  let payload = obj["payload"] as? [String: Any],
                  let sdp = payload["sdp"] as? String else { return }
            let desc = RTCSessionDescription(type: .answer, sdp: sdp)
            pc?.setRemoteDescription(desc) { [weak self] err in
                Task { @MainActor in
                    guard let self, err == nil else { return }
                    self.remoteDescSet = true
                    let queued = self.pendingRemoteCandidates
                    self.pendingRemoteCandidates.removeAll()
                    for c in queued {
                        try? await self.pc?.add(c)
                    }
                }
            }
        case "ice":
            guard let sId = obj["session_id"] as? String, sId == activeSessionId,
                  let payload = obj["payload"] as? [String: Any],
                  let candStr = payload["candidate"] as? String, !candStr.isEmpty else { return }
            if isBlockedOverlayCandidate(candStr) { return }
            let sdpMid = payload["sdpMid"] as? String
            let sdpMLineIndex = (payload["sdpMLineIndex"] as? NSNumber)?.int32Value ?? 0
            let cand = RTCIceCandidate(sdp: candStr, sdpMLineIndex: sdpMLineIndex, sdpMid: sdpMid)
            if remoteDescSet {
                Task { try? await pc?.add(cand) }
            } else {
                pendingRemoteCandidates.append(cand)
            }
        case "takeover":
            manualDisconnect = true
            disconnectRemote(manual: true)
            showToast("远程会话已被另一台设备接管")
        case "target_offline":
            if isInSession {
                connectionStateText = "目标离线"
                showToast("目标 Mac 已离线")
            }
        default:
            break
        }
    }

    private func isBlockedOverlayCandidate(_ cand: String) -> Bool {
        let parts = cand.split(separator: " ")
        guard parts.count >= 5 else { return false }
        let ip = String(parts[4])
        if ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") || ip.hasPrefix("fd7a:115c:a1e0:") {
            return true
        }
        let octets = ip.split(separator: ".")
        if octets.count == 4, octets[0] == "100", let second = Int(octets[1]), second >= 64 && second <= 127 {
            return true
        }
        return false
    }

    // MARK: - Remote Session Lifecycle

    func connectToDevice(_ device: DesktopRemoteDevice) {
        disconnectRemote(manual: false)
        manualDisconnect = false
        sessionGen += 1
        let myGen = sessionGen
        activeTargetId = device.id
        activeSessionId = "ms-\(Int(Date().timeIntervalSince1970 * 1000))-\(String(UUID().uuidString.prefix(6)).lowercased())"
        connectedDevice = device
        isInSession = true
        isConnectionFailed = false
        isReconnecting = false
        hasReceivedVideo = false
        autoReconnectTimer?.invalidate()
        autoReconnectTimer = nil
        connectionStateText = "正在建立 Metal 直连..."
        pairType = ""
        rttMs = 0
        fps = 0
        mbps = "--"
        lastAdaptiveMode = ""
        manualQualityPicked = false
        offerSentForCurrentPC = false
        remoteDescSet = false
        pendingLocalCandidates.removeAll()
        pendingRemoteCandidates.removeAll()
        lastBytesReceived = 0
        lastBytesTime = 0
        lastFreezeCount = 0
        pointerSeq = 0
        UserDefaults.standard.set(device.id, forKey: Self.lastDeviceKey)

        // Ensure TURN/ICE credentials are fresh before building PeerConnection (important after >24h uptime)
        let needsICERefresh = iceServers.isEmpty || Date() > iceExpiresAt.addingTimeInterval(-7200)
        if needsICERefresh {
            Task { @MainActor [weak self] in
                guard let self, self.sessionGen == myGen else { return }
                _ = await self.refreshCredentialsIfNeeded(force: true)
                guard self.sessionGen == myGen else { return }
                self.startPeerConnection(device: device, myGen: myGen)
            }
        } else {
            startPeerConnection(device: device, myGen: myGen)
        }
    }

    private func startPeerConnection(device: DesktopRemoteDevice, myGen: Int) {
        if !wsOnline && wsTask == nil {
            connectSignaling()
        }
        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["DtlsSrtpKeyAgreement": "true"])
        guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            showToast("初始化 WebRTC 失败")
            disconnectRemote(manual: true)
            return
        }
        self.pc = peer

        // Receive-only video + audio transceivers
        let videoInit = RTCRtpTransceiverInit()
        videoInit.direction = .recvOnly
        let videoTransceiver = peer.addTransceiver(of: .video, init: videoInit)
        // Prefer H.265/HEVC hardware decoding, fallback to H.264
        var chosenCodec = "h264"
        if let vt = videoTransceiver {
            let caps = factory.rtpReceiverCapabilities(forKind: "video")
            let hevcCodecs = caps.codecs.filter { $0.name.uppercased() == "H265" }
            let h264Codecs = caps.codecs.filter { $0.name.uppercased() == "H264" }
            let otherCodecs = caps.codecs.filter { $0.name.uppercased() != "H265" && $0.name.uppercased() != "H264" }
            let ordered = hevcCodecs + h264Codecs + otherCodecs
            if !ordered.isEmpty {
                try? vt.setCodecPreferences(ordered)
                if !hevcCodecs.isEmpty { chosenCodec = "hevc" }
            }
        }
        let audioInit = RTCRtpTransceiverInit()
        audioInit.direction = .recvOnly
        peer.addTransceiver(of: .audio, init: audioInit)

        // 3 DataChannels matching web/app.js & go-agent
        let inputCfg = RTCDataChannelConfiguration()
        inputCfg.isOrdered = true
        self.inputDC = peer.dataChannel(forLabel: "input", configuration: inputCfg)
        self.inputDC?.delegate = self

        let ptrCfg = RTCDataChannelConfiguration()
        ptrCfg.isOrdered = false
        ptrCfg.maxRetransmits = 0
        self.pointerDC = peer.dataChannel(forLabel: "pointer", configuration: ptrCfg)
        self.pointerDC?.delegate = self

        let fileCfg = RTCDataChannelConfiguration()
        fileCfg.isOrdered = true
        self.fileDC = peer.dataChannel(forLabel: "file", configuration: fileCfg)
        self.fileDC?.delegate = self

        let offerConstraints = RTCMediaConstraints(
            mandatoryConstraints: ["OfferToReceiveVideo": "true", "OfferToReceiveAudio": "true"],
            optionalConstraints: nil
        )
        peer.offer(for: offerConstraints) { [weak self] sdp, err in
            Task { @MainActor in
                guard let self, self.sessionGen == myGen, let sdp, err == nil else { return }
                peer.setLocalDescription(sdp) { [weak self] err2 in
                    Task { @MainActor in
                        guard let self, self.sessionGen == myGen, err2 == nil else { return }
                        var offerMsg: [String: Any] = [
                            "type": "offer",
                            "target_id": device.id,
                            "session_id": self.activeSessionId,
                            "portrait": false,
                            "codec": chosenCodec,
                            "payload": [
                                "type": "offer",
                                "sdp": sdp.sdp
                            ]
                        ]
                        if self.targetDisplayID > 0 {
                            offerMsg["display_id"] = self.targetDisplayID
                        }
                        if self.isAuxStream {
                            offerMsg["aux_stream"] = true
                        }
                        self.sendSignal(offerMsg)
                        self.offerSentForCurrentPC = true
                        for c in self.pendingLocalCandidates {
                            self.sendSignal([
                                "type": "ice",
                                "target_id": device.id,
                                "session_id": self.activeSessionId,
                                "payload": c
                            ])
                        }
                        self.pendingLocalCandidates.removeAll()
                    }
                }
            }
        }

        startStatsLoop()
        startClipboardSyncLoop()
    }

    func disconnectRemote(manual: Bool) {
        if manual {
            manualDisconnect = true
            autoReconnectAttempts = 0
        }
        autoReconnectTimer?.invalidate()
        autoReconnectTimer = nil
        statsTimer?.invalidate()
        statsTimer = nil
        clipboardTimer?.invalidate()
        clipboardTimer = nil

        if let tid = activeTargetId, !activeSessionId.isEmpty {
            sendSignal(["type": "disconnect", "target_id": tid, "session_id": activeSessionId])
        }
        inputDC?.close(); inputDC = nil
        pointerDC?.close(); pointerDC = nil
        fileDC?.close(); fileDC = nil
        pc?.close(); pc = nil
        videoTrack = nil
        activeTargetId = nil
        activeSessionId = ""
        if manual {
            isInSession = false
            isConnectionFailed = false
            isReconnecting = false
            hasReceivedVideo = false
            displays = []
            connectedDevice = nil
            pairType = ""
            isScreenLocked = false
        }
    }

    private func scheduleAutoReconnect(delay: TimeInterval? = nil, reason: String = "连接已中断，正在自动重连...") {
        guard isInSession, !manualDisconnect, connectedDevice != nil else { return }
        isReconnecting = true
        connectionStateText = reason
        autoReconnectTimer?.invalidate()
        let wait = delay ?? min(8.0, 1.5 * pow(1.45, Double(autoReconnectAttempts)))
        autoReconnectAttempts += 1
        let expectedGen = sessionGen
        autoReconnectTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.isInSession,
                      !self.manualDisconnect,
                      self.sessionGen == expectedGen,
                      let dev = self.connectedDevice else { return }
                self.connectToDevice(dev)
            }
        }
    }

    // MARK: - Input & Control Channel

    func sendInput(_ dict: [String: Any]) {
        guard let t = dict["type"] as? String else { return }
        var payload = dict
        let isDraggingMove = (t == "mouse_move") && ((dict["drag"] as? Bool) == true)
        // Route only non-drag hover mouse_move over unordered pointerDC; keep drags & coalesced wheel on ordered inputDC
        // so dragging and scrolling NEVER reorder or jump erratically!
        if t == "mouse_move" && !isDraggingMove {
            pointerSeq &+= 1
            payload["seq"] = pointerSeq
            if let pdc = pointerDC, pdc.readyState == .open,
               let data = try? JSONSerialization.data(withJSONObject: payload) {
                pdc.sendData(RTCDataBuffer(data: data, isBinary: false))
                return
            }
        }
        guard let dc = inputDC, dc.readyState == .open else { return }
        if t == "wheel" && dc.bufferedAmount > 16384 { return }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        dc.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func setQualityPreset(_ preset: String) {
        selectedQuality = preset
        manualQualityPicked = true
        let map = ["low": Self.relayMaxKbps, "balanced": 16000, "ultra": 24000]
        var kbps = map[preset] ?? 24000
        if pairType == "relay" { kbps = min(kbps, Self.relayMaxKbps) }
        currentBitrateKbps = kbps
        sendInput(["type": "quality", "kbps": kbps])
        showToast("已切换画质：\(preset == "ultra" ? "原画" : (preset == "balanced" ? "均衡" : "流畅"))")
    }

    func setHideRemoteCursor(_ hide: Bool) {
        hideRemoteCursor = hide
        sendInput(["type": "set_cursor", "show": !hide])
    }

    func refreshDisplays() {
        sendInput(["type": "list_displays"])
    }

    func switchDisplay(id: Int) {
        sendInput(["type": "switch_display", "id": id])
        if let d = displays.first(where: { $0.id == id }) {
            showToast("已切换至 \(d.label)（\(d.width)×\(d.height)）")
        }
    }

    func connectAsAuxDisplay(device: DesktopRemoteDevice, display: RemoteDisplayInfo, from primary: MacRemoteClient) {
        self.isAuxStream = true
        self.targetDisplayID = display.id
        self.auxWindowLabel = display.label
        self.serverURL = primary.serverURL
        self.password = primary.password
        self.iceServers = primary.iceServers
        self.iceFetchedAt = primary.iceFetchedAt
        self.iceExpiresAt = primary.iceExpiresAt
        self.wsToken = primary.wsToken
        self.wsTokenExpiresAt = primary.wsTokenExpiresAt
        self.isAuthenticated = true
        connectSignaling()
        connectToDevice(device)
    }

    func switchDisplayByIndex(_ oneBasedIndex: Int) {
        guard oneBasedIndex >= 1 && oneBasedIndex <= displays.count else { return }
        switchDisplay(id: displays[oneBasedIndex - 1].id)
    }

    @discardableResult
    func switchAdjacentDisplay(delta: Int) -> Bool {
        guard displays.count > 1 else { return false }
        let curIdx = displays.firstIndex(where: { $0.active }) ?? 0
        let nextIdx = curIdx + delta
        guard nextIdx >= 0 && nextIdx < displays.count else { return false }
        switchDisplay(id: displays[nextIdx].id)
        return true
    }

    func switchSpaceLeft() {
        sendInput(["type": "quick_action", "action": "space_left"])
    }

    func switchSpaceRight() {
        sendInput(["type": "quick_action", "action": "space_right"])
    }

    func triggerMissionControl() {
        sendInput(["type": "quick_action", "action": "mission_control"])
    }

    func triggerAppExpose() {
        sendInput(["type": "quick_action", "action": "app_expose"])
    }

    func requestKeyframe() {
        sendInput(["type": "keyframe"])
        showToast("已请求刷新画面")
    }

    func sendUnlockPassword(_ pwd: String) {
        guard !pwd.isEmpty else { return }
        sendInput(["type": "unlock", "password": pwd])
    }

    // MARK: - Zero-Delay Native Two-Way Clipboard Sync (iPhone Universal Clipboard -> Home Mac -> Company Mac)

    private func startClipboardSyncLoop() {
        clipboardTimer?.invalidate()
        lastLocalChangeCount = NSPasteboard.general.changeCount
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncLocalClipboardIfChanged(force: false)
            }
        }
    }

    /// Detects ANY local NSPasteboard update (including iPhone Universal Clipboard!) and pushes immediately to remote Mac.
    func syncLocalClipboardIfChanged(force: Bool = false) {
        guard isInSession, inputDC?.readyState == .open else { return }
        let pb = NSPasteboard.general
        let currentCount = pb.changeCount
        if !force && currentCount == lastLocalChangeCount { return }
        lastLocalChangeCount = currentCount

        if let text = pb.string(forType: .string), !text.isEmpty {
            let trimmed = text.count > 30_000 ? String(text.prefix(30_000)) : text
            sendInput(["type": "clipboard", "text": trimmed])
            if force { showToast("已同步本机剪贴板到远程 Mac") }
            return
        }
        if let img = NSImage(pasteboard: pb),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            sendImageToRemote(data: jpeg, clipboardOnly: true)
            if force { showToast("已同步剪贴板图片到远程 Mac") }
        }
    }

    func pullRemoteClipboard() {
        sendInput(["type": "get_clipboard"])
    }

    func sendImageToRemote(data: Data, clipboardOnly: Bool) {
        guard data.count <= 20 * 1024 * 1024 else { return }
        let ch = (fileDC?.readyState == .open ? fileDC : inputDC)
        guard let ch, ch.readyState == .open else { return }
        let b64 = data.base64EncodedString()
        let chunkSize = 12000
        sendJSON(on: ch, ["type": "image_start"])
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: chunkSize, limitedBy: b64.endIndex) ?? b64.endIndex
            sendJSON(on: ch, ["type": "image_chunk", "data": String(b64[idx..<end])])
            idx = end
        }
        sendJSON(on: ch, ["type": "image_end", "clipboardOnly": clipboardOnly])
    }

    func sendFileToRemote(url: URL) {
        guard let data = try? Data(contentsOf: url), data.count <= 25 * 1024 * 1024 else {
            showToast("文件过大或无法读取（上限 25MB）")
            return
        }
        let ch = (fileDC?.readyState == .open ? fileDC : inputDC)
        guard let ch, ch.readyState == .open else { return }
        let name = url.lastPathComponent
        showToast("正在发送：\(name)")
        let b64 = data.base64EncodedString()
        let chunkSize = 12000
        sendJSON(on: ch, ["type": "file_start", "name": name])
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: chunkSize, limitedBy: b64.endIndex) ?? b64.endIndex
            sendJSON(on: ch, ["type": "file_chunk", "data": String(b64[idx..<end])])
            idx = end
        }
        sendJSON(on: ch, ["type": "file_end", "autoPaste": true])
    }

    private func sendJSON(on ch: RTCDataChannel, _ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        ch.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    // MARK: - Stats Polling + RTT Net Metrics Reporting

    private func startStatsLoop() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollStats() }
        }
    }

    private func pollStats() {
        guard let peer = pc else { return }
        peer.statistics { [weak self] report in
            Task { @MainActor in
                guard let self, self.pc === peer else { return }
                var selectedPairId: String?
                var localCands: [String: [String: Any]] = [:]
                var remoteCands: [String: [String: Any]] = [:]
                var candPairs: [String: [String: Any]] = [:]
                var curFps: Int?
                var curBytes: UInt64 = 0
                var curFreeze: UInt64 = 0

                for (id, stat) in report.statistics {
                    let vals = stat.values
                    switch stat.type {
                    case "local-candidate":
                        localCands[id] = vals
                    case "remote-candidate":
                        remoteCands[id] = vals
                    case "transport":
                        if let sp = vals["selectedCandidatePairId"] as? String { selectedPairId = sp }
                    case "candidate-pair":
                        candPairs[id] = vals
                    case "inbound-rtp":
                        if (vals["kind"] as? String) == "video" || (vals["mediaType"] as? String) == "video" {
                            if let f = (vals["framesPerSecond"] as? NSNumber)?.doubleValue { curFps = Int(f.rounded()) }
                            if let b = (vals["bytesReceived"] as? NSNumber)?.uint64Value { curBytes = b }
                            if let fr = (vals["freezeCount"] as? NSNumber)?.uint64Value { curFreeze = fr }
                        }
                    default:
                        break
                    }
                }

                let activePair = selectedPairId.flatMap { candPairs[$0] }
                    ?? candPairs.values.first(where: { ($0["nominated"] as? Bool) == true && (($0["bytesReceived"] as? NSNumber)?.uint64Value ?? 0) > 0 })

                if let pair = activePair {
                    if let rttSec = (pair["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                        let ms = Int((rttSec * 1000.0).rounded())
                        self.rttMs = ms
                        if ms > 0 {
                            self.sendInput(["type": "net_metrics", "rttMs": ms])
                        }
                    }
                    let lc = (pair["localCandidateId"] as? String).flatMap { localCands[$0] }
                    let rc = (pair["remoteCandidateId"] as? String).flatMap { remoteCands[$0] }
                    let isRelay = (lc?["candidateType"] as? String) == "relay" || (rc?["candidateType"] as? String) == "relay"
                    let pt = isRelay ? "relay" : "p2p"
                    self.pairType = pt
                    self.connectionStateText = isRelay ? "上海中继" : "P2P 直连"

                    if self.lastAdaptiveMode != pt && self.inputDC?.readyState == .open {
                        self.lastAdaptiveMode = pt
                        let map = ["low": Self.relayMaxKbps, "balanced": 16000, "ultra": 24000]
                        var targetKbps = self.manualQualityPicked ? (map[self.selectedQuality] ?? 24000) : (isRelay ? Self.relayMaxKbps : 24000)
                        if isRelay { targetKbps = min(targetKbps, Self.relayMaxKbps) }
                        if !self.manualQualityPicked {
                            self.selectedQuality = isRelay ? "low" : "ultra"
                        }
                        self.currentBitrateKbps = targetKbps
                        self.sendInput(["type": "quality", "kbps": targetKbps])
                    }
                }

                if let f = curFps {
                    self.fps = f
                    if f > 0 { self.hasReceivedVideo = true }
                }
                let now = CACurrentMediaTime()
                if self.lastBytesReceived > 0 && now > self.lastBytesTime && curBytes >= self.lastBytesReceived {
                    let delta = curBytes - self.lastBytesReceived
                    let mbpsVal = Double(delta * 8) / (now - self.lastBytesTime) / 1_000_000.0
                    self.mbps = String(format: "%.1f", mbpsVal)
                }
                self.lastBytesReceived = curBytes
                self.lastBytesTime = now

                if curFreeze > self.lastFreezeCount && now - self.lastAutoKeyframeAt > 3.0 {
                    self.lastAutoKeyframeAt = now
                    self.sendInput(["type": "keyframe"])
                }
                self.lastFreezeCount = curFreeze
            }
        }
    }

    private func handleIncomingControlJSON(_ text: String) {
        guard let data = text.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["type"] as? String else { return }

        switch type {
        case "clipboard_data":
            let txt = msg["text"] as? String ?? ""
            let isAuto = (msg["auto"] as? Bool) ?? false
            if !txt.isEmpty {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(txt, forType: .string)
                lastLocalChangeCount = pb.changeCount
                if !isAuto { showToast("已同步远程 Mac 剪贴板") }
            }
        case "remote_file_start":
            incomingRemoteFileName = msg["name"] as? String ?? "remote-image.png"
            incomingRemoteFileIsImage = (msg["isImage"] as? Bool) ?? true
            incomingRemoteFileChunks.removeAll()
        case "remote_file_chunk":
            if let chunk = msg["data"] as? String {
                incomingRemoteFileChunks.append(chunk)
            }
        case "remote_file_end":
            let joined = incomingRemoteFileChunks.joined()
            incomingRemoteFileChunks.removeAll()
            if incomingRemoteFileIsImage, let imgData = Data(base64Encoded: joined), let img = NSImage(data: imgData) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([img])
                lastLocalChangeCount = pb.changeCount
                showToast("🖼️ 远程图片已同步到本机剪贴板")
            }
        case "screen_locked":
            isScreenLocked = (msg["locked"] as? Bool) ?? false
        case "display_list":
            if let arr = msg["displays"] as? [[String: Any]] {
                self.displays = arr.compactMap { d in
                    guard let id = (d["id"] as? NSNumber)?.intValue else { return nil }
                    return RemoteDisplayInfo(
                        id: id,
                        index: (d["index"] as? NSNumber)?.intValue ?? 1,
                        width: (d["width"] as? NSNumber)?.intValue ?? 0,
                        height: (d["height"] as? NSNumber)?.intValue ?? 0,
                        main: (d["main"] as? Bool) ?? false,
                        active: (d["active"] as? Bool) ?? false
                    )
                }
            }
        case "file_saved":
            let name = msg["name"] as? String ?? "文件"
            showToast("✅ 已传到远程 Mac：\(name)")
        default:
            break
        }
    }
}

// MARK: - RTCPeerConnectionDelegate & RTCDataChannelDelegate

extension MacRemoteClient: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let vt = stream.videoTracks.first {
            Task { @MainActor in
                guard self.pc === peerConnection else { return }
                self.videoTrack = vt
            }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Task { @MainActor in
            guard self.pc === peerConnection else { return }
            switch newState {
            case .connected, .completed:
                self.isConnectionFailed = false
                self.isReconnecting = false
                self.autoReconnectAttempts = 0
                self.autoReconnectTimer?.invalidate()
                self.autoReconnectTimer = nil
                if self.pairType.isEmpty { self.connectionStateText = "已连接" }
            case .disconnected:
                self.connectionStateText = "网络波动，准备重连..."
                self.scheduleAutoReconnect(delay: 3.5, reason: "网络波动，正在重连...")
            case .failed, .closed:
                self.isConnectionFailed = true
                self.statsTimer?.invalidate()
                self.statsTimer = nil
                self.pc?.close()
                self.pc = nil
                self.scheduleAutoReconnect(delay: 1.5, reason: "连接已中断，正在自动重连...")
            default:
                break
            }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        Task { @MainActor in
            guard self.pc === peerConnection, let tid = self.activeTargetId else { return }
            if self.isBlockedOverlayCandidate(candidate.sdp) { return }
            let payload: [String: Any] = [
                "candidate": candidate.sdp,
                "sdpMid": candidate.sdpMid ?? "",
                "sdpMLineIndex": candidate.sdpMLineIndex
            ]
            if self.offerSentForCurrentPC {
                self.sendSignal([
                    "type": "ice",
                    "target_id": tid,
                    "session_id": self.activeSessionId,
                    "payload": payload
                ])
            } else {
                self.pendingLocalCandidates.append(payload)
            }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let vt = rtpReceiver.track as? RTCVideoTrack {
            Task { @MainActor in
                guard self.pc === peerConnection else { return }
                self.videoTrack = vt
            }
        }
    }
}

extension MacRemoteClient: RTCDataChannelDelegate {
    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        Task { @MainActor in
            if dataChannel === self.inputDC {
                if dataChannel.readyState == .open {
                    self.isReconnecting = false
                    self.isConnectionFailed = false
                    self.autoReconnectAttempts = 0
                    self.sendInput(["type": "set_cursor", "show": !self.hideRemoteCursor])
                    let map = ["low": Self.relayMaxKbps, "balanced": 16000, "ultra": 24000]
                    let desired = map[self.selectedQuality] ?? 24000
                    self.currentBitrateKbps = self.pairType == "relay" ? min(desired, Self.relayMaxKbps) : desired
                    self.sendInput(["type": "quality", "kbps": self.currentBitrateKbps])
                    self.refreshDisplays()
                    // Immediately push current local clipboard on connect if user already copied something
                    self.syncLocalClipboardIfChanged(force: false)
                } else if dataChannel.readyState == .closed && self.isInSession && !self.manualDisconnect {
                    self.isConnectionFailed = true
                    self.scheduleAutoReconnect(delay: 1.5, reason: "被控端重启或断线，正在自动重连...")
                }
            }
        }
    }
    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, let text = String(data: buffer.data, encoding: .utf8) else { return }
        Task { @MainActor in
            self.handleIncomingControlJSON(text)
        }
    }
}

extension MacRemoteClient: URLSessionWebSocketDelegate {
    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        Task { @MainActor [weak self] in
            guard let self, self.wsTask === webSocketTask else { return }
            self.wsOnline = true
            self.wsReconnectAttempts = 0
            self.lastPongAt = Date()
            self.flushPendingSignals()
        }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { @MainActor [weak self] in
            guard let self, self.wsTask === webSocketTask else { return }
            let gen = self.signalingGen
            self.handleWSFailure(task: webSocketTask, gen: gen, forceRefresh: false)
        }
    }
}
