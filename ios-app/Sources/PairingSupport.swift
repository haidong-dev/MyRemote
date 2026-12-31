import AVFoundation
import Foundation
import SwiftUI
import UIKit

// MARK: - Parsed Pairing QR Payload (myremote://pair?id=...&pass=...&name=...&lan=...&server=...)

struct ParsedPairingPayload: Equatable {
    let deviceID: String
    let password: String
    let deviceName: String
    let lanHostPort: String
    let cloudServer: String

    var lanURL: URL? {
        let trimmed = lanHostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        return URL(string: "http://\(trimmed)")
    }

    var cloudURL: URL? {
        let trimmed = cloudServer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        return URL(string: "https://\(trimmed)")
    }

    static func parse(from raw: String) -> ParsedPairingPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "myremote",
              comps.host?.lowercased() == "pair",
              let items = comps.queryItems else {
            return nil
        }
        var dict: [String: String] = [:]
        for it in items {
            if let v = it.value, !v.isEmpty {
                dict[it.name.lowercased()] = v
            }
        }
        guard let id = dict["id"], !id.isEmpty,
              let pass = dict["pass"], !pass.isEmpty else {
            return nil
        }
        return ParsedPairingPayload(
            deviceID: id.filter { !$0.isWhitespace && $0 != "-" },
            password: pass,
            deviceName: dict["name"] ?? "Mac",
            lanHostPort: dict["lan"] ?? "",
            cloudServer: dict["server"] ?? ""
        )
    }
}

// MARK: - Bonjour (_myremote._tcp) Zero-Server LAN Mac Auto-Discovery

struct DiscoveredLANMac: Identifiable, Equatable {
    let id: String // deviceID or service name
    let deviceID: String
    let name: String
    let host: String
    let port: Int

    var baseURL: URL? {
        URL(string: "http://\(host):\(port)")
    }
}

final class LANMacBrowser: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published var macs: [DiscoveredLANMac] = []
    @Published var isSearching: Bool = false

    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    private var discoveredByKey: [String: DiscoveredLANMac] = [:]

    override init() {
        super.init()
        browser.delegate = self
    }

    func start() {
        stop()
        isSearching = true
        browser.searchForServices(ofType: "_myremote._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.stop()
        for svc in resolving {
            svc.stop()
            svc.delegate = nil
        }
        resolving.removeAll()
        isSearching = false
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        service.delegate = self
        resolving.append(service)
        service.resolve(withTimeout: 6.0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        discoveredByKey.removeValue(forKey: service.name)
        publishSorted()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender.port > 0 else { return }
        let ip = extractIPv4(from: sender.addresses ?? []) ?? sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
        guard !ip.isEmpty else { return }

        var devID = ""
        var displayName = sender.name
        if let txtData = sender.txtRecordData() {
            let dict = NetService.dictionary(fromTXTRecord: txtData)
            if let idData = dict["id"], let s = String(data: idData, encoding: .utf8), !s.isEmpty {
                devID = s
            }
            if let nameData = dict["name"], let s = String(data: nameData, encoding: .utf8), !s.isEmpty {
                displayName = s
            }
        }
        let item = DiscoveredLANMac(
            id: devID.isEmpty ? sender.name : devID,
            deviceID: devID,
            name: displayName,
            host: ip,
            port: sender.port
        )
        discoveredByKey[sender.name] = item
        publishSorted()
    }

    private func publishSorted() {
        let sorted = discoveredByKey.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        DispatchQueue.main.async {
            self.macs = sorted
        }
    }

    private func extractIPv4(from addresses: [Data]) -> String? {
        for data in addresses {
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = data.withUnsafeBytes { ptr -> Int32 in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return -1 }
                guard base.pointee.sa_family == UInt8(AF_INET) else { return -1 }
                return getnameinfo(base, socklen_t(data.count), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            }
            if result == 0 {
                let ip = String(cString: hostname)
                if !ip.isEmpty && !ip.hasPrefix("127.") {
                    return ip
                }
            }
        }
        return nil
    }
}

// MARK: - Native AVFoundation QR Code Scanner

struct QRCodeScannerSheet: View {
    let onScanned: (ParsedPairingPayload) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var cameraStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var errorTip: String = ""
    @State private var torchOn: Bool = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if cameraStatus == .authorized {
                QRScannerRepresentable(torchOn: $torchOn) { raw in
                    if let payload = ParsedPairingPayload.parse(from: raw) {
                        HapticManager.trigger("success")
                        onScanned(payload)
                        dismiss()
                    } else {
                        errorTip = "请扫描 Mac 端「MyRemote」显示的配对二维码"
                    }
                }
                .ignoresSafeArea()

                // Viewfinder Overlay
                VStack {
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 38, height: 38)
                                .background(Color.black.opacity(0.55), in: Circle())
                        }
                        Spacer()
                        Button {
                            torchOn.toggle()
                        } label: {
                            Image(systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(torchOn ? .yellow : .white)
                                .frame(width: 38, height: 38)
                                .background(Color.black.opacity(0.55), in: Circle())
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)

                    Spacer()

                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.white.opacity(0.88), lineWidth: 2.5)
                        .frame(width: 240, height: 240)
                        .shadow(color: .black.opacity(0.4), radius: 10)

                    Text(errorTip.isEmpty ? "对准 Mac 屏幕上的配对二维码" : errorTip)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Color.black.opacity(0.62), in: Capsule())
                        .padding(.top, 22)

                    Spacer()
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 46))
                        .foregroundColor(.white.opacity(0.85))
                    Text("需要相机权限以扫描 Mac 配对二维码")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                    Button("前往系统设置开启相机") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("取消") { dismiss() }
                        .foregroundColor(.white.opacity(0.75))
                }
                .padding(28)
            }
        }
        .onAppear {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            cameraStatus = status
            if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    DispatchQueue.main.async {
                        cameraStatus = granted ? .authorized : .denied
                    }
                }
            }
        }
    }
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    @Binding var torchOn: Bool
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onCode = onCode
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        uiViewController.setTorch(torchOn)
    }
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didEmit = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.startRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        setTorch(false)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.stopRunning()
        }
    }

    func setTorch(_ on: Bool) {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        try? device.lockForConfiguration()
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !didEmit,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let str = obj.stringValue, !str.isEmpty else { return }
        didEmit = true
        onCode?(str)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.didEmit = false
        }
    }
}

// MARK: - Reusable Pairing Modal (QR Scan + LAN Auto-Discovery + 9-Digit Device Code)

struct QuickPairMacSheet: View {
    @ObservedObject var client: NativeRemoteClient
    let onPaired: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var lanBrowser = LANMacBrowser()

    @State private var showQRScanner: Bool = false
    @State private var selectedLANMac: DiscoveredLANMac? = nil
    @State private var deviceCodeDraft: String = ""
    @State private var pairPassDraft: String = ""
    @State private var serverDraft: String = ""
    @State private var connecting: Bool = false
    @State private var errorMsg: String = ""

    private let accent = Color(red: 10/255, green: 132/255, blue: 255/255)

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    // 1. Primary CTA: Scan Mac QR Code
                    Button {
                        HapticManager.trigger("medium")
                        showQRScanner = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 22, weight: .bold))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("扫一扫 Mac 配对二维码")
                                    .font(.system(size: 15.5, weight: .bold))
                                Text("自动识别局域网直连或外网 P2P，免填一切地址")
                                    .font(.system(size: 11.5))
                                    .opacity(0.85)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(16)
                        .background(
                            LinearGradient(colors: [Color(red: 38/255, green: 153/255, blue: 255/255), Color(red: 0/255, green: 85/255, blue: 212/255)], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)

                    // 2. Nearby LAN Macs (Bonjour auto-discovery, 0 cloud server)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("附近局域网 Mac（0 服务器直连）")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(HubTheme.inkPrimary)
                            Spacer()
                            if lanBrowser.isSearching {
                                ProgressView().scaleEffect(0.75)
                            }
                        }

                        if lanBrowser.macs.isEmpty {
                            HStack(spacing: 10) {
                                Image(systemName: "wifi")
                                    .foregroundColor(accent)
                                Text("正在自动搜寻同一 Wi-Fi 下运行「MyRemote Mac 被控端」的电脑…")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(HubTheme.inkSecondary)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        } else {
                            ForEach(lanBrowser.macs) { mac in
                                Button {
                                    HapticManager.trigger("light")
                                    selectedLANMac = mac
                                    deviceCodeDraft = mac.deviceID
                                    serverDraft = "http://\(mac.host):\(mac.port)"
                                    errorMsg = ""
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "desktopcomputer")
                                            .font(.system(size: 18, weight: .semibold))
                                            .foregroundColor(accent)
                                            .frame(width: 38, height: 38)
                                            .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(mac.name)
                                                .font(.system(size: 15, weight: .bold))
                                                .foregroundColor(HubTheme.inkPrimary)
                                            Text("局域网直连 · \(mac.host):\(mac.port)")
                                                .font(.system(size: 11.5))
                                                .foregroundColor(HubTheme.statusOnline)
                                        }
                                        Spacer()
                                        Text(selectedLANMac?.id == mac.id ? "已选" : "配对")
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundColor(selectedLANMac?.id == mac.id ? .white : accent)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(selectedLANMac?.id == mac.id ? accent : accent.opacity(0.12), in: Capsule())
                                    }
                                    .padding(13)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(selectedLANMac?.id == mac.id ? accent : Color.black.opacity(0.06), lineWidth: selectedLANMac?.id == mac.id ? 1.5 : 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // 3. Manual Device Code + Pairing Password Form
                    VStack(alignment: .leading, spacing: 10) {
                        Text(selectedLANMac != nil ? "输入「\(selectedLANMac!.name)」屏幕上的配对密码" : "或手动输入 Mac 设备码与配对密码")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(HubTheme.inkPrimary)

                        if selectedLANMac == nil {
                            TextField("9 位设备码（例如 842 917 305）", text: $deviceCodeDraft)
                                .keyboardType(.asciiCapable)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(13)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                            TextField("信令地址（局域网 IP:端口 或 https://信令域名）", text: $serverDraft)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(13)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        SecureField("输入 Mac 上的 8 位配对密码", text: $pairPassDraft)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .padding(13)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        Button {
                            Task { await connectManualPair() }
                        } label: {
                            HStack(spacing: 8) {
                                if connecting { ProgressView().tint(.white) }
                                Text(connecting ? "正在配对连接…" : "立即配对并连接")
                                    .font(.system(size: 15, weight: .bold))
                            }
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13.5)
                            .background(accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(pairPassDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || serverDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connecting)

                        if !errorMsg.isEmpty {
                            Text(errorMsg)
                                .font(.system(size: 12.5))
                                .foregroundColor(.red)
                        }
                    }
                }
                .padding(18)
            }
            .background(Color(red: 245/255, green: 247/255, blue: 252/255).ignoresSafeArea())
            .navigationTitle("配对新 Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showQRScanner) {
                QRCodeScannerSheet { payload in
                    Task { await connectFromQR(payload) }
                }
            }
            .onAppear { lanBrowser.start() }
            .onDisappear { lanBrowser.stop() }
        }
    }

    private func connectFromQR(_ payload: ParsedPairingPayload) async {
        connecting = true
        errorMsg = ""
        if let connectedURL = await client.connectSmartPairing(
            lanURL: payload.lanURL,
            cloudURL: payload.cloudURL,
            deviceID: payload.deviceID,
            password: payload.password
        ) {
            connecting = false
            HapticManager.trigger("success")
            onPaired(connectedURL.absoluteString)
            dismiss()
        } else {
            connecting = false
            HapticManager.trigger("warning")
            errorMsg = client.authError.isEmpty ? "无法连接该 Mac，请确认手机与 Mac 在同一 Wi-Fi 或已配置信令服务器" : client.authError
        }
    }

    private func connectManualPair() async {
        let rawSrv = serverDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (rawSrv.hasPrefix("http://") || rawSrv.hasPrefix("https://")) ? rawSrv : "http://\(rawSrv)"
        guard let url = URL(string: normalized), url.host != nil else {
            errorMsg = "请输入有效的局域网地址或信令服务器地址"
            return
        }
        connecting = true
        errorMsg = ""
        let ok = await client.authenticateWithPairCode(
            baseURL: url,
            deviceID: deviceCodeDraft,
            password: pairPassDraft
        )
        connecting = false
        if ok {
            HapticManager.trigger("success")
            onPaired(normalized)
            dismiss()
        } else {
            HapticManager.trigger("warning")
            errorMsg = client.authError.isEmpty ? "配对失败，请核对设备码与密码" : client.authError
        }
    }
}
