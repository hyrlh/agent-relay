import AppKit
import SwiftUI
import UserNotifications

@MainActor
final class Monitor: ObservableObject {
    @Published var state = RelayState()
    @Published var snapshot = Snapshot()
    @Published var lastScan: Date?
    @Published var busy = false
    @Published var problem = ""
    @Published var notificationHint = ""
    @Published private(set) var decisions = [Decision]()
    @Published private(set) var journalProblem = false
    var refreshBadge: ((Int, Bool) -> Void)?
    private var timer: Timer?
    private let storage = Storage(
        file: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Agent Relay/state.json"))
    private var saved: Data?
    var journalURL: URL { storage.journal.file }
    private var notificationCenter: UNUserNotificationCenter { .current() }

    var visible: [Session] {
        snapshot.sessions.filter { $0.phase != .done && $0.phase != .stopped && !state.hidden.contains($0.event) }
            .sorted { a, b in
                let p = { (s: Session) in
                    self.state.scheduledAutomatically.contains(s.ticket) ? 0 : (s.phase.needsAttention ? 1 : 2)
                }
                return p(a) == p(b) ? a.changed > b.changed : p(a) < p(b)
            }
    }
    func start() {
        do { state = try storage.read() } catch {
            problem = "无法读取本地记录，已停止。请检查状态文件。"
            state.pause()
        }
        loadHistory()
        refresh()
    }
    private func scheduleNextScan() {
        guard problem.isEmpty, !state.paused else { return }
        let delay = state.scanInterval(for: snapshot, now: Date())
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }
    @discardableResult func save() -> Bool {
        badge()
        guard problem.isEmpty else { return false }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(state)
            if saved != data {
                try storage.save(state)
                saved = data
            }
            return true
        } catch {
            state.pause()
            problem = "状态保存失败，已停止监控和续跑。"
            badge()
            return false
        }
    }
    func badge() {
        refreshBadge?(visible.filter { $0.phase.needsAttention }.count, state.paused)
    }
    func pauseOrResume() {
        if state.paused {
            state.paused = false
            state.automaticFrom = Date()
        } else {
            state.pause()
        }
        save()
        refresh()
    }
    func refresh() {
        timer?.invalidate()
        timer = nil
        guard problem.isEmpty, !busy, !state.paused else {
            badge()
            return
        }
        busy = true
        Task {
            defer {
                busy = false
                scheduleNextScan()
            }
            let knownIssues = Set(snapshot.issues.keys)
            let snap = await Task.detached(priority: .utility) { Reader().scan(knownIssues: knownIssues) }.value
            guard !state.paused else { return }
            snapshot = snap
            let now = Date()
            lastScan = now
            let changes = state.process(snap, now: now)
            guard save() else { return }
            if !changes.alerts.isEmpty {
                notify("有 \(changes.alerts.count) 个会话需要查看", "请从菜单栏打开 Agent Relay。")
            }
            for session in changes.eligible {
                guard !state.paused, problem.isEmpty else { return }
                guard state.scheduledAutomatically.contains(session.ticket) else { continue }
                let fresh = await Task.detached(priority: .utility) { Reader().recheck(session) }.value
                guard !state.paused, problem.isEmpty else { return }
                if let issue = fresh.issues[session.client] {
                    snapshot.issues[session.client] = issue
                    continue
                }
                guard let command = Delivery(session, policy: state),
                    let deadline = state.deadlines[session.event],
                    state.claim(session, current: fresh, now: Date())
                else {
                    save()
                    continue
                }
                guard save() else { return }
                var decision = Decision(
                    session, delivery: command, deadline: deadline, now: Date())
                guard logDecision(decision) else { return }
                // Dispatch independently. A busy DSH profile must not block monitoring of other sessions.
                Task {
                    let result = await Task.detached(priority: .utility) { command.run() }.value
                    decision.finishedAt = Date()
                    decision.result = result
                    guard logDecision(decision) else { return }
                    notify(session.client.rawValue + " · 续跑结果", result)
                }
            }
        }
    }
    func loadHistory() {
        do {
            decisions = try storage.journal.recent()
            journalProblem = false
        } catch {
            journalProblem = true
        }
    }
    private func logDecision(_ decision: Decision) -> Bool {
        do {
            try storage.journal.append(decision)
            decisions.removeAll { $0.id == decision.id }
            decisions.insert(decision, at: 0)
            decisions = Array(decisions.prefix(60))
            return true
        } catch {
            state.pause()
            save()
            problem =
                decision.result == nil
                ? "无法写入代发记录，未发送。已暂停。"
                : "结果保存失败，已暂停。请在原会话核实。"
            notify("记录异常", problem)
            return false
        }
    }
    func toggleNotifications(_ on: Bool) {
        notificationHint = ""
        if !on {
            state.notify = false
            save()
            return
        }
        notificationCenter.requestAuthorization(options: [.alert, .sound]) { approved, _ in
            Task { @MainActor in
                self.state.notify = approved
                if !approved { self.notificationHint = "请在系统设置中允许通知" }
                self.save()
            }
        }
    }
    func notify(_ title: String, _ body: String) {
        guard state.notify else { return }
        let item = UNMutableNotificationContent()
        item.title = title
        item.body = body
        item.sound = .default
        notificationCenter.add(UNNotificationRequest(identifier: UUID().uuidString, content: item, trigger: nil)) {
            _ in
        }
    }
    func open(_ s: Session) {
        if s.client == .codex, Signal.uuid(s.key), let url = URL(string: "codex://threads/" + s.key) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: "/Applications/DeepSeek Harness.app"),
                configuration: NSWorkspace.OpenConfiguration())
        }
    }
    func copyID(_ s: Session) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s.key, forType: .string)
    }
}
