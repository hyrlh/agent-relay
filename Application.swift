import AppKit
import Darwin
import SwiftUI

@main @MainActor
final class Application: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let monitor = Monitor()
    private let popup = NSPopover()
    private var anchorPanel: NSPanel?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var lockFile: Int32 = -1

    static func main() {
        if CommandLine.arguments.contains("--scan") {
            let snapshot = Reader().scan()
            for c in Client.allCases {
                let sessions = snapshot.sessions.filter { $0.client == c }
                print(
                    c.rawValue, snapshot.issues[c]?.message ?? "OK", sessions.count,
                    Dictionary(grouping: sessions, by: { $0.phase.rawValue }).mapValues(\.count))
            }
            exit(snapshot.issues.isEmpty ? 0 : 1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = Application()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let path = ProcessInfo.processInfo.environment["AGENT_RELAY_PREVIEW"],
            CommandLine.arguments.contains("--preview")
        {
            preview(path)
            return
        }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Agent Relay")
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            NSApp.terminate(nil)
            return
        }
        lockFile = Darwin.open(
            dir.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFile >= 0, flock(lockFile, LOCK_EX | LOCK_NB) == 0 else {
            NSApp.terminate(nil)
            return
        }
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.imagePosition = .imageLeading
        popup.behavior = .transient
        popup.delegate = self
        monitor.refreshBadge = { [weak self] badge in
            guard let b = self?.item.button else { return }
            let icon = NSImage(systemSymbolName: badge.symbol, accessibilityDescription: badge.tooltip)
            if badge.warning,
                let warning = icon?.withSymbolConfiguration(.init(paletteColors: [.black, .systemOrange]))
            {
                warning.isTemplate = false
                b.image = warning
            } else {
                b.image = icon
            }
            b.title = badge.title
            b.toolTip = badge.tooltip + (DesktopAccess.trusted ? "\n桌面单选：辅助功能已开启" : "\n桌面单选：需要辅助功能权限")
            b.setAccessibilityHelp(b.toolTip)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(wake),
            name: NSWorkspace.didWakeNotification, object: nil)
        monitor.start()
    }
    @objc func wake() { monitor.refresh() }
    @objc func toggle() {
        if popup.isShown {
            popup.performClose(nil)
            return
        }
        let mouseClick = NSApp.currentEvent?.type == .leftMouseUp
        showPopup(at: mouseClick ? NSEvent.mouseLocation : nil)
    }
    private func showPopup(at click: NSPoint?) {
        guard let b = item.button else { return }
        monitor.refresh()
        var screen = b.window?.screen ?? NSScreen.main
        var anchor: NSView = b
        if let click, let window = b.window {
            let button = window.convertToScreen(b.convert(b.bounds, to: nil))
            for display in NSScreen.screens {
                guard
                    let rect = PopupAnchor.fallback(
                        click: click, button: button, screen: display.frame, visible: display.visibleFrame,
                        barHeight: NSStatusBar.system.thickness)
                else { continue }
                // The status button's proxy window can still be at the screen edge
                // when its click arrives. Keep a stable anchor until the popover closes.
                let panel = NSPanel(
                    contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered, defer: false)
                panel.backgroundColor = .clear
                panel.isOpaque = false
                panel.hasShadow = false
                panel.ignoresMouseEvents = true
                panel.level = .statusBar
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
                panel.orderFront(nil)
                anchorPanel = panel
                anchor = panel.contentView ?? b
                screen = display
                break
            }
        }
        let size = PanelSize(availableHeight: screen?.visibleFrame.height ?? 720)
        popup.contentViewController = NSHostingController(rootView: Panel(monitor: monitor, size: size))
        popup.contentSize = size.dimensions
        NSApp.activate(ignoringOtherApps: true)
        popup.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        if !popup.isShown { releaseAnchor() }
    }
    func popoverDidClose(_ notification: Notification) {
        releaseAnchor()
    }
    private func releaseAnchor() {
        anchorPanel?.orderOut(nil)
        anchorPanel = nil
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !popup.isShown { showPopup(at: nil) }
        return true
    }
    func preview(_ path: String) {
        let date = Date()
        var snap = Snapshot()
        snap.counts = [.codex: 7, .dsh: 1]
        let examples: [(Client, Phase, String)] = [
            (.codex, .ready, "检查单元测试结果"),
            (.codex, .approval, "测试环境资源申请"),
            (.codex, .projectCheck, "核对工作区变更"),
            (.codex, .choice, "选择应用图标配色"), (.dsh, .question, "选择分析报告格式"),
            (.codex, .running, "多端测试"), (.codex, .running, "检查模拟样本"), (.codex, .running, "本地验证"),
        ]
        for (n, e) in examples.enumerated() {
            snap.sessions.append(
                Session(
                    client: e.0, key: "demo-00\(4801+n)", turn: "1", title: e.2, phase: e.1,
                    changed: date.addingTimeInterval(n == 1 ? -180 : -482 - Double(n)),
                    cwd: n == 2 ? "/tmp" : "", revision: ""))
        }
        let confirmation = ConfirmationRequest(expiresAt: date.addingTimeInterval(420), reason: "连接器要求确认写入操作。")
        snap.sessions[1].evidence = Evidence(
            reason: confirmation.reason, askedAt: date.addingTimeInterval(-180),
            requestKey: "demo-expiry", confirmation: confirmation)
        snap.sessions[2].evidence = Evidence(
            reason: "完整匹配单项 Git 只读请求「git status」。", askedAt: date.addingTimeInterval(-484),
            requestKey: "demo-git", check: .status)
        let sample: [(offset: Int, element: Any)] = [(0, ["title": "请选择图标配色", "options": ["亮色", "暗色（推荐）"]])]
        if let reply = ChatReply.structured(sample) {
            snap.sessions[3].evidence = Evidence(
                reason: "结构化问题带有可选项。", askedAt: date.addingTimeInterval(-780), questionCount: 1,
                requestKey: "demo-choice", chat: reply,
                desktop: DesktopQuestion(item: "preview", ordinal: "1", pending: sample, reply: reply))
        }
        snap.sessions[4].evidence = Evidence(
            reason: "末轮文字正在等待答复。", askedAt: date.addingTimeInterval(-360),
            requestKey: "demo-question", chat: ChatReply.text("回复「同意」即可采用推荐的报告格式。"))
        monitor.snapshot = snap
        monitor.lastScan = date
        _ = monitor.state.process(Snapshot(), now: date.addingTimeInterval(-3600))
        _ = monitor.state.process(snap, now: date)
        if CommandLine.arguments.contains("--warning") {
            monitor.snapshot.issues[.codex] = ReadFailure(store: .state, reason: .busy, code: 5)
            monitor.snapshot.verifiedAt[.codex] = date.addingTimeInterval(-90)
        }
        let size = PanelSize(availableHeight: CommandLine.arguments.contains("--compact") ? 540 : 900)
        let detail = CommandLine.arguments.contains("--details") ? snap.sessions[1].event : nil
        let view = NSHostingView(
            rootView: Panel(
                monitor: monitor, size: size, detail: detail,
                previewSettings: CommandLine.arguments.contains("--settings")))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size.dimensions), styleMask: .borderless, backing: .buffered,
            defer: false)
        window.contentView = view
        window.appearance = NSAppearance(named: .aqua)
        window.layoutIfNeeded()
        window.displayIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            window.displayIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            do {
                try bitmap.representation(using: .png, properties: [:])!.write(
                    to: URL(fileURLWithPath: path), options: .atomic)
            } catch { exit(1) }
            NSApp.terminate(nil)
        }
    }
}
