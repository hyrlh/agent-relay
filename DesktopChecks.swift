import AppKit
import ApplicationServices

// Only the explicit --accept-desktop mode can interact with a dedicated Desktop test thread.
enum DesktopChecks {
    static let demo = DesktopAccess.Choice(title: "Relay 验收：请选择展示方式", labels: ["表格", "列表（推荐）"])
    static let three = DesktopAccess.Choice(
        title: "Relay 验收：请选择统计粒度", labels: ["按项目和版本", "按项目", "按项目、版本和系统"])

    @MainActor
    static func accept(thread: String) throws -> Bool {
        guard Signal.uuid(thread), DesktopAccess.trusted else { return false }
        let reader = Reader(
            acceptanceThread: thread,
            acceptanceFilter: { session in
                guard session.title.hasPrefix("Relay 桌面验收 "), let question = session.evidence?.desktop else {
                    return false
                }
                return [demo, three].contains { question.title == $0.title && question.labels == $0.labels }
            })
        let db = try DB(.state, in: reader.codex)
        guard
            try db.rows(
                "SELECT 1 FROM threads WHERE id=? AND archived=0 AND thread_source='agent_created_thread' AND name LIKE 'Relay 桌面验收 %'",
                [thread]
            ).count == 1
        else { return false }
        try db.validate()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "relay-accept-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let disk = Storage(
            file: home.appendingPathComponent("Library/Application Support/Agent Relay/state.json"))
        var initial = RelayState()
        initial.minutes = 1
        try disk.save(initial)
        let monitor = Monitor(reader: reader, storage: disk)
        monitor.start()
        let started = Date()
        var previous = ""
        var completed = 0
        var firstTurn: String?
        var verifiedAt: Date?
        print("Ready for two new questions in the isolated Desktop conversation.")
        fflush(stdout)
        while Date().timeIntervalSince(started) < 400 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            guard monitor.problem.isEmpty, !monitor.journalProblem, !monitor.deliveryProblem else {
                print("Acceptance stopped:", monitor.decisions.first?.result ?? "monitor or storage error")
                return false
            }
            let records = monitor.decisions
            let snap = monitor.snapshot.sessions.first
            let status =
                "planned:\(monitor.state.scheduledAutomatically.count) attempts:\(records.count) "
                + (monitor.desktopWait.values.first ?? snap?.phase.rawValue ?? "waiting")
            if previous != status {
                print(status, Date())
                previous = status
                fflush(stdout)
            }
            guard records.count <= 2 else { return false }
            if records.count > completed, let job = records.first, job.finishedAt != nil {
                guard job.session == thread, job.at >= job.deadline, job.result == "已验证：原题已关闭，同轮答案匹配",
                    job.action == (completed == 0 ? "选择第 2 项" : "选择第 1 项"),
                    firstTurn == nil || firstTurn == job.turn,
                    try audit(home: home, suffix: String(thread.suffix(6)), codex: reader.codex)
                else {
                    print("Desktop receipt, timing or question order failed.")
                    return false
                }
                firstTurn = job.turn
                completed += 1
                print("Verified question", completed, job.action, job.at, "deadline", job.deadline)
                fflush(stdout)
                if completed == 2 { verifiedAt = Date() }
            }
            if let verifiedAt, Date().timeIntervalSince(verifiedAt) > 10, let turn = firstTurn {
                let history = try DB(.history, in: reader.codex)
                let latest = try history.rows(
                    "SELECT turn_id,status FROM thread_turns WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1",
                    [thread]
                ).first
                try history.validate()
                guard latest?.first == turn else { return false }
                if latest?.last == "completed" {
                    return try audit(home: home, suffix: String(thread.suffix(6)), codex: reader.codex)
                        && monitor.state.spent.count == 2
                }
            }
        }
        print("Timed out waiting for both Desktop receipts.")
        return false
    }

    static func inspect() -> Bool {
        do {
            let reader = Reader()
            let index = try DB(.state, in: reader.codex)
            let history = try DB(.history, in: reader.codex)
            let threads = try index.rows(
                """
                SELECT id,name,thread_source FROM threads WHERE archived=0 AND thread_source IN ('user','agent_created_thread')
                AND updated_at>=? ORDER BY updated_at DESC LIMIT 100
                """, [String(Int(Date().timeIntervalSince1970 - 3 * 86400))])
            let candidates = try threads.filter { row in
                try !history.rows(
                    """
                    SELECT 1 FROM thread_items i
                    WHERE i.thread_id=? AND i.turn_id=(
                       SELECT turn_id FROM thread_turns WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1
                    ) AND i.item_type='agentMessage'
                      AND json_extract(i.item_json,'$.questions[0].title')=?
                      AND json_extract(i.item_json,'$.questions[0].options[0]')=?
                      AND json_extract(i.item_json,'$.questions[0].options[1]')=?
                      AND json_array_length(i.item_json,'$.questions[0].options')=2
                      AND json_array_length(i.item_json,'$.questions')=1
                      AND NOT EXISTS (SELECT 1 FROM thread_items r WHERE r.thread_id=i.thread_id
                         AND r.turn_id=i.turn_id AND r.rollout_ordinal>i.rollout_ordinal AND r.item_type='userMessage')
                    LIMIT 1
                    """, [row[0], row[0], demo.title, demo.labels[0], demo.labels[1]]
                ).isEmpty
            }
            try index.validate()
            try history.validate()
            guard candidates.count == 1, let row = candidates.first, !row[1].isEmpty,
                try index.rows("SELECT count(*) FROM threads WHERE archived=0 AND name=?", [row[1]]).first?
                    .first == "1"
            else {
                print("No unique pending acceptance card; keep the dedicated Desktop test conversation open.")
                return false
            }
            let target = Session(
                client: .codex, key: row[0], turn: "", title: "", phase: .choice, changed: Date(), cwd: "",
                revision: "")
            let current = Reader(acceptanceThread: row[2] == "agent_created_thread" ? row[0] : nil).recheck(
                target)
            guard current.issues.isEmpty, let active = current.sessions.first,
                active.phase == .choice, active.evidence?.chat?.message == "选择第 2 项"
            else {
                print("Card not actionable: check newer input, queued messages or approval state.")
                return false
            }
            var choice = demo
            choice.windowTitle = row[1]
            let controls = try DesktopAccess.inspect(choice)
            print(
                "Desktop test card matched:", controls.options.count, "pressable:", controls.writable,
                "has selection:", !controls.selected.isEmpty, "draft:", controls.draft,
                "send enabled:", DesktopAccess.enabled(controls.send))
            return controls.writable && controls.selected.isEmpty && !controls.draft
        } catch let issue as DesktopAccess.Issue {
            print(issue.rawValue)
        } catch { print("Desktop inspection failed.") }
        return false
    }

    // This press test is on a private AppKit fixture created by this test process.
    // It cannot target Codex, a user-supplied PID or any pre-existing window.
    static func checkNativeFixture() throws -> Bool {
        guard AXIsProcessTrusted() else {
            print("macOS Accessibility unavailable for the native fixture.")
            return false
        }
        let child = Process()
        child.executableURL = Bundle.main.executableURL!
        child.arguments = ["--desktop-test-window"]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let pid = child.processIdentifier
        func lookup() -> DesktopAccess.Controls? {
            guard child.isRunning else { return nil }
            return try? DesktopAccess.inspect(demo, pid: pid, webOnly: false)
        }
        func press(_ element: AXUIElement) -> Bool {
            var owner: pid_t = 0
            guard child.isRunning, AXUIElementGetPid(element, &owner) == .success, owner == pid,
                DesktopAccess.enabled(element)
            else { return false }
            let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
            // A window may close during the call. Inspect the next state, never repeat the press.
            return result == .success || result == .cannotComplete
        }
        for _ in 0..<40 where child.isRunning {
            if lookup() != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let controls = lookup(), controls.writable, controls.options.count == 2,
            controls.selected.isEmpty,
            !controls.draft, !DesktopAccess.enabled(controls.send)
        else {
            print("Fixture did not expose clean, unique controls.")
            return false
        }
        let wrong = DesktopAccess.Choice(title: demo.title, labels: Array(demo.labels.reversed()))
        guard (try? DesktopAccess.inspect(wrong, pid: pid, webOnly: false)) == nil else { return false }
        let fixture: [String: Any] = ["title": demo.title, "options": demo.labels]
        guard let proposal = ChatReply.structured([(0, fixture)]),
            let chosen = demo.labels.indices.first(where: { proposal.message == "选择第 \($0+1) 项" }),
            press(controls.options[chosen])
        else {
            print("Fixture option press failed.")
            return false
        }
        for _ in 0..<20 {
            if let next = lookup(), next.selected == [chosen], DesktopAccess.enabled(next.send) { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard let fresh = lookup() else {
            print("Lost the fixture card.")
            return false
        }
        guard fresh.selected == [chosen], CFEqual(controls.window, fresh.window), !fresh.draft,
            press(fresh.send)
        else {
            print(
                "Fixture option or submit check failed:", fresh.selected,
                CFEqual(controls.window, fresh.window),
                DesktopAccess.enabled(fresh.send))
            return false
        }
        for _ in 0..<30 where child.isRunning { Thread.sleep(forTimeInterval: 0.1) }
        guard !child.isRunning, child.terminationReason == .exit, child.terminationStatus == 0 else {
            return false
        }
        print("Native AppKit fixture: selected recommended option and submitted once. Not Codex E2E.")
        return true
    }

    static func audit(home: URL, suffix: String, report: Bool = true, codex: URL? = nil) throws -> Bool {
        guard suffix.count == 6, suffix.allSatisfy(\.isHexDigit) else {
            print("Expected the six-character Codex session suffix.")
            return false
        }
        let storage = Storage(
            file: home.appendingPathComponent("Library/Application Support/Agent Relay/state.json"))
        let jobs = try storage.journal.recent(limit: 1000).filter {
            $0.client == .codex && $0.session.hasSuffix(suffix) && $0.reason == Phase.choice.rawValue
        }
        guard Set(jobs.map(\.session)).count == 1, let job = jobs.first else {
            print("No unambiguous choice attempt.")
            return false
        }
        let directory = codex ?? home.appendingPathComponent(".codex")
        let db = try DB(.history, in: directory)
        let queue = try DB(.queue, in: directory)
        // Legacy journal times have whole-second precision. Never infer success from the CLI exit code.
        let startMS = String(Int64(job.at.timeIntervalSince1970 * 1000))
        let rows = try db.rows(
            """
            SELECT item_id, rollout_ordinal, json_extract(item_json, '$.questions')
            FROM thread_items WHERE thread_id=? AND turn_id=? AND item_type='agentMessage'
              AND json_array_length(item_json, '$.questions')>0 AND created_at_ms<=?
            ORDER BY rollout_ordinal DESC LIMIT 1
            """, [job.session, job.turn, startMS])
        guard let row = rows.first,
            let questions = try? JSONSerialization.jsonObject(with: Data(row[2].utf8)) as? [[String: Any]],
            questions.count == 1, let title = questions[0]["title"] as? String,
            let options = questions[0]["options"] as? [String],
            let index = options.indices.first(where: { job.action == "选择第 \($0+1) 项" })
        else {
            print("Could not correlate this attempt to a single Desktop choice.")
            return false
        }
        let receipt = DesktopReceipt(item: row[0], index: 0, question: title, answer: options[index])
        let (result, date) = try receipt.lookup(in: db, session: job.session, turn: job.turn, after: row[1])
        let pending = try !queue.rows(
            """
            SELECT 1 FROM queued_items WHERE thread_id=? AND created_at_ms>=?
              AND json_extract(payload_json,'$.UserInput.content[0].text')=? LIMIT 1
            """, [job.session, startMS, job.action]
        ).isEmpty
        // A queue entry may disappear because it started *another* turn. Check the first
        // follow-up turn only, not every future occurrence of a short, generic reply.
        let leaked = try !db.rows(
            """
            SELECT 1 FROM thread_items AS i
            WHERE i.thread_id=? AND i.turn_id=(
              SELECT next.turn_id FROM thread_turns AS current JOIN thread_turns AS next
                ON next.thread_id=current.thread_id AND next.rollout_ordinal>current.rollout_ordinal
              WHERE current.thread_id=? AND current.turn_id=?
              ORDER BY next.rollout_ordinal LIMIT 1
            ) AND i.item_type='userMessage' AND i.created_at_ms>=?
              AND json_extract(i.item_json, '$.content[0].text')=? LIMIT 1
            """, [job.session, job.session, job.turn, startMS, job.action]
        ).isEmpty
        try db.validate()
        try queue.validate()
        let elapsed = date?.timeIntervalSince(job.at)
        let timely = elapsed.map { (0...30).contains($0) } == true
        if report {
            print(
                "same-turn receipt:", result, "delay(s):", elapsed.map { String(Int($0)) } ?? "-",
                "pending plain message:", pending, "same text in next turn:", leaked)
        }
        return result == .exact && timely && !pending && !leaked && job.finishedAt != nil
    }
}

@MainActor
final class DesktopTestWindow: NSObject {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 340, height: 184),
        styleMask: [.borderless], backing: .buffered, defer: false)
    private var options = [NSButton]()
    private let send = NSButton(title: "发送", target: nil, action: nil)

    @objc func pick(_ source: NSButton) {
        for b in options { b.state = b === source ? .on : .off }
        send.isEnabled = true
    }
    @objc func submit() {
        let correct = options.map(\.state) == [.off, .on]
        send.isEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { exit(correct ? 0 : 2) }
    }
    func run() {
        let choice = DesktopChecks.demo
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 12, y: 12, width: 316, height: 160)
        stack.addArrangedSubview(NSTextField(labelWithString: choice.title))
        for label in choice.labels {
            let b = NSButton(radioButtonWithTitle: label, target: self, action: #selector(pick(_:)))
            b.state = .off
            options.append(b)
            stack.addArrangedSubview(b)
        }
        stack.addArrangedSubview(NSButton(title: "跳过", target: nil, action: nil))
        send.isEnabled = false
        send.target = self
        send.action = #selector(submit)
        stack.addArrangedSubview(send)
        window.contentView?.addSubview(stack)
        window.orderBack(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { exit(3) }
        withExtendedLifetime(self) { NSApp.run() }
    }
}
