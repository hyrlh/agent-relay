import AppKit
import ApplicationServices

// Only the Desktop question widget is eligible. Never use the composer, screen coordinates,
// simulated Return or a global keyboard event. Discovery itself is read-only.
enum DesktopAccess {
    struct Choice {
        let title: String
        let labels: [String]
        var windowTitle: String? = nil
    }

    struct Controls {
        let window: AXUIElement
        let options: [AXUIElement]
        let send: AXUIElement
        let selected: [Int]
        let writable: Bool
        let draft: Bool
    }

    enum Issue: String, Error {
        case privacy = "当前进程没有辅助功能权限"
        case unavailable = "未找到唯一的 Codex Desktop 进程"
        case window = "未找到可检查的窗口"
        case incomplete = "无法完整读取窗口控件"
        case ambiguous = "没有唯一匹配的可见问题卡片"
        case absent = "当前窗口没有目标问题卡片"
        case controls = "无法在同一卡片内核对选项、顺序或发送控件"
        case inactive = "等待目标会话在 Codex 前台显示"
        case takeover = "题目已选中或有草稿，已交还用户"
        case identity = "同名或未命名会话，无法唯一定位"
        case changed = "题目或焦点已变化，未发送"
        case unreadable = "等待读取会话"
        case busy = "正在使用键鼠，稍后复查"
    }

    private struct Node {
        let element: AXUIElement
        let parent: Int
        let role: String
        let label: String
    }

    private static func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func text(_ element: AXUIElement, _ key: String) -> String {
        read(element, key) as? String ?? ""
    }

    static func enabled(_ element: AXUIElement) -> Bool {
        read(element, kAXEnabledAttribute) as? Bool == true
    }

    private static func pressable(_ element: AXUIElement) -> Bool {
        var values: CFArray?
        guard AXUIElementCopyActionNames(element, &values) == .success else { return false }
        return (values as? [String])?.contains(kAXPressAction) == true
    }

    private static func selected(_ element: AXUIElement) -> Bool {
        if read(element, kAXSelectedAttribute) as? Bool == true { return true }
        return (read(element, kAXValueAttribute) as? NSNumber)?.intValue == 1
    }

    static var trusted: Bool { AXIsProcessTrusted() }

    static var available: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
            session["CGSSessionScreenIsLocked"] as? Bool != true
        else { return false }
        let events: [CGEventType] = [
            .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .leftMouseDragged,
        ]
        return events.allSatisfy {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) >= 1
        }
    }

    // Ignore the in-app browser, spreadsheets, menu bar and settings dialogs. Never search for
    // a global "Send" button: the normal composer can coexist with an unanswered card.
    private static func tree(_ window: AXUIElement, webOnly: Bool) throws -> [Node] {
        var nodes = [Node]()
        let start = ProcessInfo.processInfo.systemUptime
        func visit(_ e: AXUIElement, _ parent: Int, _ depth: Int, _ web: Bool) throws {
            guard depth < 90, nodes.count < 6000, ProcessInfo.processInfo.systemUptime - start < 5 else {
                throw Issue.incomplete
            }
            let role = text(e, kAXRoleAttribute)
            guard !role.isEmpty else { throw Issue.incomplete }
            if ["AXSheet", "AXDialog", "AXTable", "AXRow", "AXColumn", "AXCell", "AXToolbar", "AXMenu"]
                .contains(role)
            {
                return
            }
            if role == "AXWebArea" {
                guard !web, (read(e, kAXURLAttribute) as? URL)?.scheme == "app" else { return }
            }
            let inside = web || role == "AXWebArea"
            var label = ""
            if inside || !webOnly {
                if role == "AXStaticText" {
                    label = text(e, kAXValueAttribute)
                } else if ["AXButton", "AXRadioButton", "AXCheckBox"].contains(role) {
                    label = text(e, kAXTitleAttribute)
                    if label.isEmpty { label = text(e, kAXDescriptionAttribute) }
                }
            }
            let here = nodes.count
            nodes.append(Node(element: e, parent: parent, role: role, label: label))
            if ["AXStaticText", "AXTextArea", "AXTextField", "AXImage", "AXLink"].contains(role) { return }
            for child in read(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                try visit(child, here, depth + 1, inside)
            }
        }
        try visit(window, -1, 0, false)
        return nodes
    }

    static func inspect(_ choice: Choice) throws -> Controls {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
        guard apps.count == 1, let app = apps.first, app.bundleURL?.lastPathComponent == "ChatGPT.app"
        else { throw Issue.unavailable }
        return try inspect(choice, pid: app.processIdentifier, webOnly: true)
    }

    static func inspect(_ choice: Choice, pid: pid_t, webOnly: Bool) throws -> Controls {
        guard AXIsProcessTrusted() else { throw Issue.privacy }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let windows = read(app, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else {
            throw Issue.window
        }
        guard !choice.title.isEmpty, !choice.labels.isEmpty,
            !choice.labels.contains(""), Set(choice.labels).count == choice.labels.count
        else {
            throw Issue.ambiguous
        }
        var matches = [Controls]()
        var inspectedWindow = false
        for win in windows {
            guard read(win, kAXMinimizedAttribute) as? Bool == false,
                read(win, kAXModalAttribute) as? Bool != true
            else { continue }
            if let title = choice.windowTitle, text(win, kAXTitleAttribute) != title { continue }
            let nodes = try tree(win, webOnly: webOnly)
            if !webOnly || nodes.contains(where: { $0.role == "AXWebArea" }) { inspectedWindow = true }
            let titles = nodes.indices.filter {
                nodes[$0].role == "AXStaticText" && nodes[$0].label == choice.title
            }
            for title in titles {
                var parent = nodes[title].parent
                for _ in 0..<(webOnly ? 3 : 10) where parent >= 0 {
                    defer { parent = nodes[parent].parent }
                    // In depth-first order, a subtree ends at the first sibling or ancestor's sibling.
                    let indices = nodes.indices.dropFirst(parent + 1).prefix { nodes[$0].parent >= parent }
                    if indices.count > 128 { break }
                    let rows = indices.map { nodes[$0] }
                    let buttons = rows.filter {
                        ["AXButton", "AXRadioButton", "AXCheckBox"].contains($0.role)
                    }
                    let sends = buttons.filter { ["发送", "Send"].contains($0.label) }
                    let skips = buttons.filter { ["跳过", "Skip"].contains($0.label) }
                    guard !sends.isEmpty, !skips.isEmpty else { continue }
                    guard sends.count == 1, skips.count == 1,
                        !rows.contains(where: { $0.role == "AXSecureTextField" })
                    else { throw Issue.controls }
                    let options = buttons.filter { $0.role == "AXRadioButton" }
                    let fields = rows.filter { $0.role == "AXTextField" || $0.role == "AXTextArea" }
                    if webOnly {
                        let groups = indices.filter { nodes[$0].role == "AXRadioGroup" }
                        guard groups.count == 1, options.allSatisfy({ $0.parent == groups.first }),
                            fields.count == 1, fields[0].role == "AXTextArea",
                            ["或自行撰写回复", "或自行输入回复", "Or write your own reply", "Or write your own response"]
                                .contains(text(fields[0].element, kAXTitleAttribute)),
                            rows.contains(where: {
                                $0.role == "AXStaticText" && ["问题", "Question"].contains($0.label)
                            }),
                            buttons.allSatisfy({
                                $0.role == "AXRadioButton"
                                    || ["发送", "Send", "跳过", "Skip", "关闭", "忽略", "Close", "Dismiss"].contains(
                                        $0.label)
                            })
                        else { throw Issue.controls }
                    }
                    guard options.count == choice.labels.count else { throw Issue.controls }
                    for (index, option) in options.enumerated() {
                        let label = choice.labels[index]
                        guard [label, "\(index+1) \(label)", "\(index+1)\n\(label)"].contains(option.label)
                        else { throw Issue.controls }
                    }
                    let draft = fields.contains {
                        (read($0.element, kAXValueAttribute) as? String)?.trimmingCharacters(in: .newlines)
                            != ""
                    }
                    matches.append(
                        Controls(
                            window: win, options: options.map(\.element), send: sends[0].element,
                            selected: options.indices.filter { selected(options[$0].element) },
                            writable: options.allSatisfy {
                                (webOnly || pressable($0.element)) && enabled($0.element)
                            },
                            draft: draft))
                    break
                }
            }
        }
        guard inspectedWindow else { throw Issue.inactive }
        if matches.isEmpty { throw Issue.absent }
        guard matches.count == 1 else { throw Issue.ambiguous }
        return matches[0]
    }

    private static func owner(_ element: AXUIElement) throws -> pid_t {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { throw Issue.changed }
        return pid
    }

    static func ready(_ choice: Choice) throws -> Controls {
        guard trusted else { throw Issue.privacy }
        guard let title = choice.windowTitle, !title.isEmpty else { throw Issue.identity }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex" else {
            throw Issue.inactive
        }
        guard available else { throw Issue.busy }
        let controls = try inspect(choice)
        guard controls.writable else { throw Issue.controls }
        guard controls.selected.isEmpty, !controls.draft,
            read(controls.send, kAXEnabledAttribute) as? Bool == false
        else { throw Issue.takeover }
        return controls
    }

    // This version of the Chromium card does not advertise AXPress for its radio buttons.
    // Selecting with Space can submit immediately. Never follow it with an unconditional Send.
    static func choose(_ choice: Choice, index: Int, controls: Controls, recheck: () -> Bool) throws {
        guard let title = choice.windowTitle, controls.options.indices.contains(index) else {
            throw Issue.controls
        }
        let radio = controls.options[index]
        let pid = try owner(radio)
        let app = AXUIElementCreateApplication(pid)
        func focusedWindow() -> Bool {
            guard available, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                let front = read(app, kAXFocusedWindowAttribute), CFEqual(front, controls.window),
                text(controls.window, kAXTitleAttribute) == title,
                text(radio, kAXRoleAttribute) == "AXRadioButton", enabled(radio),
                read(controls.send, kAXEnabledAttribute) as? Bool == false
            else { return false }
            return true
        }
        guard focusedWindow(),
            AXUIElementSetAttributeValue(radio, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        else { throw Issue.changed }
        Thread.sleep(forTimeInterval: 0.15)
        let fresh = try ready(choice)
        guard CFEqual(fresh.window, controls.window), CFEqual(fresh.options[index], radio),
            CFEqual(controls.send, fresh.send), recheck(), focusedWindow(),
            let focused = read(app, kAXFocusedUIElementAttribute), CFEqual(focused, radio),
            let down = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true),
            let up = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: false)
        else { throw Issue.changed }
        down.flags = []; up.flags = []
        down.postToPid(pid)
        up.postToPid(pid)
    }
}
