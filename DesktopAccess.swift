import AppKit
import ApplicationServices

// Scoped accessibility probe. Do not change focus, navigate, synthesize input or prompt for access.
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
        case controls = "无法在同一卡片内核对选项、顺序或发送控件"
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
        guard apps.count == 1, let app = apps.first else { throw Issue.unavailable }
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
        for win in windows {
            guard read(win, kAXMinimizedAttribute) as? Bool == false,
                read(win, kAXModalAttribute) as? Bool != true
            else { continue }
            if let title = choice.windowTitle, text(win, kAXTitleAttribute) != title { continue }
            let nodes = try tree(win, webOnly: webOnly)
            let titles = nodes.indices.filter {
                nodes[$0].role == "AXStaticText" && nodes[$0].label == choice.title
            }
            for title in titles {
                var parent = nodes[title].parent
                for _ in 0..<10 where parent >= 0 {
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
                        !rows.contains(where: { $0.role == "AXTextArea" || $0.role == "AXSecureTextField" })
                    else { throw Issue.controls }
                    let options = buttons.filter {
                        !["发送", "Send", "跳过", "Skip", "关闭", "Close", "Dismiss"].contains($0.label)
                    }
                    guard options.count == choice.labels.count else { throw Issue.controls }
                    for (index, option) in options.enumerated() {
                        let label = choice.labels[index]
                        guard [label, "\(index+1) \(label)", "\(index+1)\n\(label)"].contains(option.label)
                        else { throw Issue.controls }
                    }
                    let fields = rows.filter { $0.role == "AXTextField" }
                    let draft = fields.contains { (read($0.element, kAXValueAttribute) as? String) != "" }
                    matches.append(
                        Controls(
                            window: win, options: options.map(\.element), send: sends[0].element,
                            selected: options.indices.filter { selected(options[$0].element) },
                            writable: options.allSatisfy { pressable($0.element) && enabled($0.element) },
                            draft: draft))
                    break
                }
            }
        }
        guard matches.count == 1 else { throw Issue.ambiguous }
        return matches[0]
    }
}
