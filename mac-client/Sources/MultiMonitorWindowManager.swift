import AppKit
import SwiftUI

/// Manages independent macOS windows for True 1:1 Multi-Monitor Remote Sessions (Home Dual-Screen <-> Office Dual-Screen).
@MainActor
final class MultiMonitorWindowManager: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = MultiMonitorWindowManager()

    @Published private(set) var hasOpenWindows: Bool = false

    private struct AuxSlot {
        let displayID: Int
        let client: MacRemoteClient
        let window: NSWindow
    }

    private var slots: [AuxSlot] = []

    func toggleSecondaryWindows(primary: MacRemoteClient) {
        if !slots.isEmpty {
            closeAll()
            primary.showToast("已关闭分屏副窗")
            return
        }
        openSecondaryWindows(primary: primary)
    }

    func openSecondaryWindows(primary: MacRemoteClient) {
        guard let device = primary.connectedDevice else { return }
        let extraDisplays = primary.displays.filter { !$0.active }.prefix(3)
        guard !extraDisplays.isEmpty else {
            primary.showToast("当前被控电脑只有 1 块显示器")
            return
        }

        // Collect secondary local physical screens so each remote display auto-lands on a matching desk monitor!
        let mainWinScreen = NSApp.keyWindow?.screen ?? NSScreen.main
        let otherScreens = NSScreen.screens.filter { $0 != mainWinScreen }

        for (idx, disp) in extraDisplays.enumerated() {
            let auxClient = MacRemoteClient()
            let view = AuxRemoteDisplayWindowView(client: auxClient, title: "\(device.name) · \(disp.label)") { [weak self] in
                self?.closeWindow(forDisplayID: disp.id)
            }
            let hosting = NSHostingController(rootView: view)

            let targetScreen = idx < otherScreens.count ? otherScreens[idx] : mainWinScreen
            let frame: NSRect
            if idx < otherScreens.count, let scr = targetScreen {
                frame = scr.visibleFrame
            } else {
                let base = (targetScreen?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1280, height: 800))
                let w = min(1160, base.width * 0.78)
                let h = min(740, base.height * 0.78)
                frame = NSRect(
                    x: base.minX + 48 + CGFloat(idx) * 32,
                    y: base.midY - h / 2,
                    width: w,
                    height: h
                )
            }

            let win = NSWindow(
                contentRect: frame,
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.title = "MyRemote · \(device.name)（\(disp.label)）"
            win.titlebarAppearsTransparent = true
            win.backgroundColor = .black
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.contentViewController = hosting
            win.setFrame(frame, display: true)
            win.makeKeyAndOrderFront(nil)

            auxClient.connectAsAuxDisplay(device: device, display: disp, from: primary)
            slots.append(AuxSlot(displayID: disp.id, client: auxClient, window: win))
        }

        hasOpenWindows = !slots.isEmpty
        if !otherScreens.isEmpty {
            primary.showToast("已开启分屏多窗，并自动铺放到你的副显示器")
        } else {
            primary.showToast("已开启 \(slots.count) 个远程副屏独立窗口")
        }
    }

    func closeWindow(forDisplayID id: Int) {
        if let idx = slots.firstIndex(where: { $0.displayID == id }) {
            let slot = slots.remove(at: idx)
            slot.client.disconnectRemote(manual: true)
            slot.window.delegate = nil
            slot.window.close()
        }
        hasOpenWindows = !slots.isEmpty
    }

    func closeAll() {
        let current = slots
        slots.removeAll()
        for slot in current {
            slot.client.disconnectRemote(manual: true)
            slot.window.delegate = nil
            slot.window.close()
        }
        hasOpenWindows = false
    }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if let idx = slots.firstIndex(where: { $0.window === win }) {
            let slot = slots.remove(at: idx)
            slot.client.disconnectRemote(manual: true)
        }
        hasOpenWindows = !slots.isEmpty
    }
}

private struct AuxRemoteDisplayWindowView: View {
    @ObservedObject var client: MacRemoteClient
    let title: String
    let onClose: () -> Void
    @State private var showMiniHUD: Bool = true

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            RemoteMetalCanvasView(client: client, onTopEdgeHover: {
                withAnimation(.easeOut(duration: 0.16)) { showMiniHUD = true }
            })
            .ignoresSafeArea()

            if showMiniHUD {
                HStack(spacing: 10) {
                    Circle()
                        .fill(client.hasReceivedVideo ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                    if client.hasReceivedVideo {
                        Text("\(client.rttMs)ms · \(client.fps)fps")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundColor(.white.opacity(0.7))
                    } else {
                        Text(client.connectionStateText)
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.7))
                    }
                    Divider().frame(height: 11)
                    Button("全屏") {
                        NSApp.keyWindow?.toggleFullScreen(nil)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    Button("关闭") {
                        onClose()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.red.opacity(0.9))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 10)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: client.hasReceivedVideo) { ready in
            if ready {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    withAnimation(.easeOut(duration: 0.2)) { showMiniHUD = false }
                }
            }
        }
    }
}
