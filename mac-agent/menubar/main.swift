import AppKit
import Foundation

final class MyRemoteMenuBarDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusTitleItem: NSMenuItem!
    private var pauseItem: NSMenuItem!
    private var timer: Timer?
    private var lastIconKey: String?
    private var lastIconState: (online: Bool, inSession: Bool, paused: Bool)?

    private var supportDirURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("MyRemote", isDirectory: true)
    }

    private var statusFileURL: URL {
        supportDirURL.appendingPathComponent("status.json")
    }

    private var pausedFileURL: URL {
        supportDirURL.appendingPathComponent("paused")
    }

    private func ensureSupportDir() {
        let fm = FileManager.default
        try? fm.createDirectory(at: supportDirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDirURL.path)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ensureSupportDir()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon(online: true, inSession: false, paused: false)

        let menu = NSMenu()
        statusTitleItem = NSMenuItem(title: "MyRemote v0.7.0 · 正在检测…", action: nil, keyEquivalent: "")
        statusTitleItem.isEnabled = false
        menu.addItem(statusTitleItem)
        menu.addItem(.separator())

        pauseItem = NSMenuItem(title: "暂停被控连接", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let restartItem = NSMenuItem(title: "重启被控服务", action: #selector(restartAgent), keyEquivalent: "")
        restartItem.target = self
        menu.addItem(restartItem)

        let updateItem = NSMenuItem(title: "检查并更新到最新版", action: #selector(selfUpdate), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(.separator())

        let siteItem = NSMenuItem(title: "打开 MyRemote 官网", action: #selector(openWebsite), keyEquivalent: "")
        siteItem.target = self
        menu.addItem(siteItem)

        let quitItem = NSMenuItem(title: "隐藏菜单栏图标", action: #selector(quitMenuBar), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        refreshStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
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
        var version = "v0.7.0"
        var codec = ""
        var stale = false
        if let data = try? Data(contentsOf: statusFileURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            online = (obj["online"] as? Bool) ?? false
            inSession = (obj["in_session"] as? Bool) ?? false
            version = (obj["version"] as? String) ?? "v0.7.0"
            codec = (obj["codec"] as? String) ?? ""
            if let updatedAt = obj["updated_at"] as? TimeInterval {
                stale = Date().timeIntervalSince1970 - updatedAt > 150
            }
        }
        if stale {
            online = false
            inSession = false
        }
        updateIcon(online: online, inSession: inSession, paused: paused)
        if paused {
            statusTitleItem.title = "🟠 MyRemote \(version) · 已暂停被控"
        } else if inSession {
            let tag = codec.isEmpty ? "" : " · \(codec)"
            statusTitleItem.title = "🟢 MyRemote \(version) · 远程控制中\(tag)"
        } else if online {
            statusTitleItem.title = "🔵 MyRemote \(version) · 云端在线待命"
        } else if stale {
            statusTitleItem.title = "⚪ MyRemote \(version) · 后台服务未响应"
        } else {
            statusTitleItem.title = "⚪ MyRemote \(version) · 正在重连云端…"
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
        let uid = getuid()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "-k", "gui/\(uid)/com.myremote.agent"]
        try? p.run()
    }

    @objc private func selfUpdate() {
        // Open GitHub Releases so users can inspect & download signed/self-built updates transparently
        if let url = URL(string: "https://github.com/haidong-dev/MyRemote/releases") {
            NSWorkspace.shared.open(url)
        }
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
