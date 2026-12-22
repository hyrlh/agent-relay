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
    @Published private(set) var diagnosticProblem = false
    @Published private(set) var deliveryProblem = false
    @Published private(set) var desktopWait = [String: String]()
    var refreshBadge: ((MenuBadge) -> Void)?
    private var timer: Timer?
    private let storage: Storage
    private let reader: Reader
    init(
        reader: Reader = Reader(),
        storage: Storage = Storage(
        file: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Agent Relay/state.json"))
    ) {
        self.reader = reader
        self.storage = storage
    }
    private var saved: Data?
    private lazy var diagnostics = storage.diagnostics
    var journalURL: URL { storage.journal.file }
    var diagnosticsURL: URL { storage.diagnostics.file }
    private var notificationCenter: UNUserNotificationCenter { .current() }

    var visible: [Session] {
        let now = Date()
        func activeExpiry(_ s: Session) -> Date {
            guard snapshot.issues[s.client] == nil, let limit = s.evidence?.expiresAt, limit > now else {
                return .distantFuture
            }
            return limit
        }
        return snapshot.sessions.filter {
            $0.phase != .done && $0.phase != .stopped && !state.hidden.contains($0.event)
        }.sorted { a, b in
            let aLimit = activeExpiry(a)
            let bLimit = activeExpiry(b)
            if aLimit != bLimit { return aLimit < bLimit }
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
        badge()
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
    var menuBadge: MenuBadge {
        let pending = snapshot.sessions.filter {
            $0.phase.needsAttention && !state.hidden.contains($0.event) && snapshot.issues[$0.client] == nil
        }
        var warnings = [String]()
        if !problem.isEmpty { warnings.append(problem) }
        for client in Client.allCases {
            if let issue = snapshot.issues[client] { warnings.append(client.rawValue + " · " + issue.message) }
        }
        if journalProblem { warnings.append("代发记录读取失败") }
        if diagnosticProblem { warnings.append("诊断日志写入失败") }
        if deliveryProblem { warnings.append("代发异常，请查看记录") }
        if !notificationHint.isEmpty { warnings.append(notificationHint) }
        if pending.contains(where: { $0.phase == .failed }) { warnings.append("有会话运行出错") }
        if pending.contains(where: { $0.hasCodexCard && state.scheduledAutomatically.contains($0.ticket) })
            && !DesktopAccess.trusted
        {
            warnings.append("桌面单选需要辅助功能权限，请查看设置")
        }
        return MenuBadge(
            count: pending.count, paused: state.paused, warnings: warnings,
            confirmation: confirmationNotice(pending, now: Date()))
    }

    // Notifications and status bar help must not expose titles, message bodies or identifiers.
    func confirmationNotice(_ sessions: [Session], now: Date) -> String? {
        let windows = sessions.compactMap { state.confirmation(for: $0, now: now) }
        guard !windows.isEmpty else { return nil }
        let active = windows.filter { !$0.expired }
        var parts = [String]()
        if let next = active.min(by: { $0.expiresAt < $1.expiresAt }) {
            let time = next.expiresAt.formatted(
                date: Calendar.current.isDate(next.expiresAt, inSameDayAs: now)
                    ? .omitted : .abbreviated, time: .standard)
            parts.append("\(next.status) · \(time) 截止")
        }
        if active.count < windows.count { parts.append("\(windows.count - active.count) 个确认已过期") }
        return parts.joined(separator: "；")
    }
    func badge() {
        refreshBadge?(menuBadge)
    }
    func acknowledgeDeliveryProblem() {
        deliveryProblem = false
        badge()
    }
    private func recordReads(_ snap: Snapshot) {
        do {
            try diagnostics.record(snap.reads)
            diagnosticProblem = false
        } catch {
            diagnosticProblem = true
        }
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
            let reader = self.reader
            let snap = await Task.detached(priority: .utility) { reader.scan(knownIssues: knownIssues) }.value
            guard !state.paused else { return }
            let now = Date()
            if journalProblem { loadHistory() }
            recordReads(snap)
            snapshot = snap.forDisplay(previous: snapshot, now: now)
            lastScan = now
            // Never schedule work from display-only cached rows.
            let changes = state.process(snap, now: now)
            desktopWait = desktopWait.filter { state.scheduledAutomatically.contains($0.key) }
            guard save() else { return }
            if !changes.alerts.isEmpty {
                let message = confirmationNotice(changes.alerts, now: now) ?? "请从菜单栏打开 Agent Relay。"
                notify("有 \(changes.alerts.count) 个会话需要查看", message)
            }
            for session in changes.eligible {
                guard !state.paused, problem.isEmpty else { return }
                guard state.scheduledAutomatically.contains(session.ticket) else { continue }
                let desktop = DesktopDelivery(session, reader: reader)
                if let desktop,
                    let issue = await Task.detached(priority: .utility, operation: { desktop.readiness() })
                        .value
                {
                    if issue == .takeover {
                        state.skip(session)
                        save()
                    } else {
                        desktopWait[session.ticket] = issue.rawValue
                        badge()
                    }
                    continue
                }
                desktopWait[session.ticket] = nil
                let fresh = await Task.detached(priority: .utility) { reader.recheck(session) }.value
                guard !state.paused, problem.isEmpty else { return }
                recordReads(fresh)
                if let issue = fresh.issues[session.client] {
                    snapshot.issues[session.client] = issue
                    badge()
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
                let disk = storage
                // Dispatch independently. A busy DSH profile must not block monitoring of other sessions.
                Task {
                    let result = await Task.detached(priority: .utility) {
                        if let desktop {
                            return desktop.run {
                                guard let saved = try? disk.read() else { return false }
                                return saved.automatic && !saved.paused
                                    && saved.spent.contains(session.ticket)
                            }
                        }
                        return command.run()
                    }.value
                    decision.finishedAt = Date()
                    decision.result = result.message
                    guard logDecision(decision) else { return }
                    if !result.succeeded {
                        deliveryProblem = true
                        badge()
                    }
                    notify(session.client.rawValue + " · 续跑结果", result.message)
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
            badge()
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
