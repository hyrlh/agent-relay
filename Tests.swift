import AppKit
import Foundation
import SQLite3

@main
enum RelayTests {
    // Opt-in check on a real Mac. Click the installed app's icon and keep the pointer still.
    // Only inspect window bounds; do not synthesize clicks or request screen capture.
    static func checkPopup() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "local.agentrelay.mac")
        precondition(apps.count == 1, "Launch one copy of Agent Relay first")
        let pid = apps[0].processIdentifier
        func frame() -> CGRect? {
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            for row in windows ?? [] where row[kCGWindowOwnerPID as String] as? pid_t == pid {
                if let data = row[kCGWindowBounds as String] as? [String: Any],
                    let rect = CGRect(dictionaryRepresentation: data as CFDictionary), rect.height > 250
                {
                    return rect
                }
            }
            return nil
        }
        precondition(frame() == nil, "Close the panel before starting")
        print("Click the Agent Relay icon on the test display and keep the pointer over it.")
        let timeout = ProcessInfo.processInfo.systemUptime + 20
        while frame() == nil && ProcessInfo.processInfo.systemUptime < timeout {
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let click = CGEvent(source: nil)?.location, frame() != nil else { fatalError("No popup") }
        Thread.sleep(forTimeInterval: 0.7)
        var display = CGDirectDisplayID()
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(click, 1, &display, &count) == .success, count == 1,
            let panel = frame()
        else { fatalError("No popup or display at click") }
        let screen = CGDisplayBounds(display)
        let x = min(max(click.x, screen.minX + panel.width / 2), screen.maxX - panel.width / 2)
        precondition(
            abs(panel.midX - x) < 36 && abs(panel.minY - click.y) < 55,
            "Popup is not below the clicked menu bar icon")
        print("Popup aligned with the clicked icon.")
    }

    static func main() throws {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--accept-desktop" {
            do {
                if try !DesktopChecks.accept(thread: CommandLine.arguments[2]) { exit(1) }
                print("PASS: Desktop answered two choices in the original turn without queueing.")
            } catch {
                print("Unable to complete the isolated Desktop acceptance run.")
                exit(2)
            }
            return
        }
        if CommandLine.arguments.contains("--desktop-test-window") {
            NSApplication.shared.setActivationPolicy(.accessory)
            DesktopTestWindow().run()
            return
        }
        if CommandLine.arguments.contains("--check-native-fixture") {
            if try !DesktopChecks.checkNativeFixture() { exit(1) }
            return
        }
        if CommandLine.arguments.contains("--inspect-desktop") {
            if !DesktopChecks.inspect() { exit(1) }
            return
        }
        if CommandLine.arguments.contains("--check-desktop-receipt") {
            let suffix = CommandLine.arguments.last ?? ""
            do {
                let home = FileManager.default.homeDirectoryForCurrentUser
                if try !DesktopChecks.audit(home: home, suffix: suffix) { exit(1) }
            } catch {
                print("Unable to verify the Desktop receipt.")
                exit(2)
            }
            return
        }
        if CommandLine.arguments.contains("--check-popup") {
            checkPopup()
            return
        }
        var count = 0
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
            count += 1
        }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // Only parse synthetic local receipts. This is never sent to a client.
        let receipt = DesktopReceipt(item: "ask-2", index: 0, question: "布局", answer: "列表")
        let exact =
            #"<send_user_message_question_reply>[{"questionItemId":"[\"demo\",\"ask-2\",0]","question":"布局","answer":"列表"}]</send_user_message_question_reply>"#
        check(receipt.match(exact) == .exact, "exact Desktop question receipt")
        check(receipt.match("选择第 2 项") == .absent, "queued text is not a receipt")
        check(
            receipt.match(exact.replacingOccurrences(of: "ask-2", with: "ask-1")) == .absent,
            "an earlier question in the same turn is not an acknowledgement")
        check(
            receipt.match(exact.replacingOccurrences(of: ",0]", with: ",1]")) == .absent,
            "a different index in the same card does not match")
        check(
            receipt.match(exact.replacingOccurrences(of: ",0]", with: ",false]")) == .absent,
            "a boolean is not a question number")
        check(
            receipt.match(exact.replacingOccurrences(of: "列表", with: "表格")) == .different,
            "a different answer is not a successful delivery")
        check(
            receipt.match(exact.replacingOccurrences(of: "布局", with: "颜色")) == .different,
            "changed question text must be reviewed")
        check(receipt.match("example: " + exact) == .absent, "quoted example is not a receipt")
        check(receipt.match(String(exact.dropLast())) == .absent, "truncated receipt")
        check(
            !Signal.distinctInput(exact), "a Desktop receipt does not authorize another generated chat turn")
        let deadline = start.addingTimeInterval(3600)
        let uuid = UUID().uuidString
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relay-tests-" + uuid)
        let reader = Reader(home: folder)
        try FileManager.default.createDirectory(at: reader.codex, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: reader.dsh, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func fixture(_ phase: Phase, _ turn: String = "one", _ revision: String = "r") -> Session {
            Session(
                client: .codex, key: uuid, turn: turn, title: "private-title-sample", phase: phase, changed: start,
                cwd: "/tmp", revision: revision)
        }
        let running = fixture(.running)
        let ready = fixture(.ready)
        let snapshot = Snapshot(sessions: [ready])
        func schedule() -> RelayState {
            var state = RelayState()
            _ = state.process(Snapshot(sessions: [running]), now: start.addingTimeInterval(-800))
            _ = state.process(snapshot, now: start)
            return state
        }
        var base = schedule()
        check(base.minutes == 60, "defaults")
        check(base.deadlines[ready.event] == deadline, "wait begins at prompt")
        var outage = base
        let busyIssue = ReadFailure(store: .state, reason: .busy, code: Int(SQLITE_BUSY))
        let unavailable = Snapshot(issues: [.codex: busyIssue])
        check(outage.process(unavailable, now: deadline).eligible.isEmpty, "no reply while source is unavailable")
        check(
            outage.scheduledAutomatically.contains(ready.ticket) && outage.deadlines[ready.event] == deadline,
            "temporarily unreadable source keeps its countdown")
        check(outage.process(snapshot, now: deadline).eligible.count == 1, "resume original timer on recovery")
        check(!outage.claim(ready, current: unavailable, now: deadline), "never use stale data to send")
        check(outage.claim(ready, current: snapshot, now: deadline), "recover a deferred verification once")
        check(!outage.claim(ready, current: snapshot, now: deadline), "no repeat after recovery")
        var recovered = base
        let cached = Snapshot(sessions: [ready], issues: [.codex: busyIssue])
        let duringFailure = recovered.process(cached, now: deadline)
        check(duringFailure.alerts.isEmpty && duringFailure.eligible.isEmpty, "do not trust a cached row")
        _ = recovered.process(Snapshot(sessions: [running]), now: deadline)
        check(recovered.scheduledAutomatically.isEmpty, "user takeover during outage cancels the old timer")
        check(base.scanInterval(for: snapshot, now: start) == 15, "pending task interval")
        check(base.scanInterval(for: snapshot, now: deadline.addingTimeInterval(-61)) == 15, "before last minute")
        check(base.scanInterval(for: snapshot, now: deadline.addingTimeInterval(-60)) == 5, "last minute")
        check(base.scanInterval(for: snapshot, now: deadline.addingTimeInterval(-2)) == 2, "wake at deadline")
        check(base.scanInterval(for: snapshot, now: deadline) == 15, "no polling spin for overdue replies")
        check(base.scanInterval(for: unavailable, now: deadline) == 15, "suspended timer is not idle")
        let empty = RelayState()
        check(empty.scanInterval(for: Snapshot(), now: start) == 60, "idle scan interval")
        let inactive = Snapshot(sessions: [fixture(.done), fixture(.stopped)])
        check(empty.scanInterval(for: inactive, now: start) == 60, "completed and interrupted sessions are idle")
        check(empty.scanInterval(for: Snapshot(sessions: [running]), now: start) == 20, "running scan interval")
        let mixed = Snapshot(sessions: [running, fixture(.pendingApproval, "manual")])
        check(empty.scanInterval(for: mixed, now: start) == 15, "waiting takes precedence over running")
        var ignoredTasks = empty
        ignoredTasks.dismiss(mixed.sessions[1])
        check(ignoredTasks.scanInterval(for: mixed, now: start) == 20, "ignored requests do not speed up polling")
        check(base.process(snapshot, now: deadline.addingTimeInterval(-1)).eligible.isEmpty, "59:59")
        check(base.process(snapshot, now: deadline).eligible.count == 1, "60:00")
        let storage = Storage(file: folder.appendingPathComponent("state.json"))
        let view = snapshot.forDisplay(previous: Snapshot(), now: start)
        let stale = unavailable.forDisplay(previous: view, now: deadline)
        let stillStale = unavailable.forDisplay(previous: stale, now: deadline.addingTimeInterval(15))
        check(
            stillStale.sessions.map(\.id) == [ready.id] && stillStale.verifiedAt[.codex] == start,
            "keep last good display without moving its timestamp")
        let freshEmpty = Snapshot().forDisplay(previous: stale, now: deadline)
        check(freshEmpty.sessions.isEmpty && freshEmpty.issues.isEmpty, "confirmed disappearance clears cache")
        var noCachedSends = base
        check(
            noCachedSends.process(stale, now: deadline).eligible.isEmpty
                && !noCachedSends.claim(ready, current: stale, now: deadline), "no stale delivery")
        let monitor = Monitor()
        monitor.snapshot = view
        check(
            monitor.menuBadge.symbol == "timer.circle.fill" && monitor.menuBadge.title == " 1",
            "normal pending indicator")
        monitor.snapshot = stale
        check(
            monitor.menuBadge.symbol == "exclamationmark.triangle.fill" && monitor.menuBadge.title.isEmpty
                && monitor.menuBadge.tooltip.contains("Codex") && monitor.menuBadge.tooltip.contains("数据库正忙"),
            "visible source warning instead of a stale task count")
        check(
            NSImage(systemSymbolName: monitor.menuBadge.symbol, accessibilityDescription: nil) != nil,
            "status symbol exists on this Mac")
        monitor.snapshot = freshEmpty
        check(!monitor.menuBadge.warning && monitor.menuBadge.symbol == "timer", "clear warning on recovery")
        monitor.snapshot = Snapshot(sessions: [fixture(.failed)])
        check(monitor.menuBadge.warning, "failed task has warning")
        monitor.state.pause()
        monitor.snapshot = freshEmpty
        check(monitor.menuBadge.symbol == "pause.circle", "manual pause is not a fault")
        monitor.problem = "状态保存失败"
        check(
            monitor.menuBadge.warning && monitor.menuBadge.tooltip.contains("状态保存失败"),
            "storage fault takes priority over pause")
        var diagnostics = storage.diagnostics
        let failedRead = ReadSample(client: .codex, failure: busyIssue, at: start)
        let recoveredRead = ReadSample(client: .codex, failure: nil, at: deadline)
        try diagnostics.record([recoveredRead, failedRead, failedRead, recoveredRead, recoveredRead])
        let diagnosticText = try String(contentsOf: diagnostics.file, encoding: .utf8)
        let diagnosticRows = diagnosticText.split(separator: "\n")
        check(
            diagnosticRows.count == 2 && diagnosticRows[0].contains("failed")
                && diagnosticRows[1].contains("recovered"), "one entry per failure and recovery transition")
        check(
            diagnosticText.contains("state_5.sqlite") && !diagnosticText.contains(uuid)
                && !diagnosticText.contains(folder.path) && !diagnosticText.contains(ready.title),
            "diagnostics never include private session data")
        let permissions = try FileManager.default.attributesOfItem(atPath: diagnostics.file.path)
        check(
            permissions[.posixPermissions] as? Int == 0o600
                && !FileManager.default.fileExists(atPath: storage.journal.file.path),
            "private diagnostics separate from delivery records")
        let lateDirectory = folder.appendingPathComponent("log-recovery")
        var deferredLog = DiagnosticLog(file: lateDirectory.appendingPathComponent("events.jsonl"))
        do {
            try deferredLog.record([failedRead])
            check(false, "cannot write to an absent diagnostic directory")
        } catch {}
        try FileManager.default.createDirectory(at: lateDirectory, withIntermediateDirectories: false)
        try deferredLog.record([recoveredRead])
        let replayed = try String(contentsOf: deferredLog.file, encoding: .utf8)
        check(replayed == diagnosticText, "retain failure and recovery during a temporary diagnostic write error")
        // Older versions persisted manual and automatic reservations together.
        var legacyManual = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
        legacyManual["armed"] = [ready.ticket]
        legacyManual["autoTickets"] = []
        var upgraded = try JSONDecoder().decode(
            RelayState.self, from: JSONSerialization.data(withJSONObject: legacyManual))
        check(
            upgraded.process(snapshot, now: deadline).eligible.isEmpty, "obsolete manual reservation must not send"
        )
        try storage.save(base)
        var restored = try storage.read()
        check(restored.deadlines[ready.event] == deadline, "deadline restored")
        check(restored.claim(ready, current: snapshot, now: deadline), "claim restored")
        try storage.save(restored)
        var later = try storage.read()
        check(later.process(snapshot, now: deadline.addingTimeInterval(60)).eligible.isEmpty, "no repeat")
        check(later.scheduledAutomatically.isEmpty, "spent ticket cannot be scheduled again")
        let stored = try String(contentsOf: storage.file, encoding: .utf8)
        check(!stored.contains("private-title-sample") && !stored.contains("tmp"), "no title or path in history")
        var paused = schedule()
        paused.pause()
        check(!paused.claim(ready, current: snapshot, now: deadline), "paused")
        var dismissed = schedule()
        dismissed.dismiss(ready)
        check(!dismissed.claim(ready, current: snapshot, now: deadline), "dismiss")
        var r = schedule()
        check(
            !r.claim(ready, current: Snapshot(sessions: [fixture(.ready, "one", "changed")]), now: deadline),
            "race")
        r = schedule()
        check(!r.claim(ready, current: Snapshot(sessions: [fixture(.ready, "two")]), now: deadline), "new turn")
        r = schedule()
        check(
            !r.claim(ready, current: Snapshot(sessions: [ready], issues: [.codex: busyIssue]), now: deadline),
            "unreadable state")
        r = schedule()
        _ = r.process(Snapshot(sessions: [fixture(.running, "two")]), now: start)
        check(r.scheduledAutomatically.isEmpty, "manual takeover")
        var old = RelayState()
        _ = old.process(snapshot, now: deadline)
        check(old.process(snapshot, now: deadline).eligible.isEmpty, "no instant replay")
        for phase in [Phase.approval, .question, .failed, .stopped, .stalled, .done] {
            var s = schedule()
            let next = Snapshot(sessions: [fixture(phase)])
            check(
                s.process(next, now: deadline).eligible.isEmpty && s.scheduledAutomatically.isEmpty,
                "blocked phase")
            check(Delivery(fixture(phase)) == nil, "disallow dispatch")
        }
        check(Signal.classify("是否继续？") == .ready, "simple continuation")
        check(Signal.classify("Should I continue?") == .ready, "english")
        check(Signal.classify("是否继续？", hasQuestion: true) == .question, "interactive cards")
        check(Signal.classify("是否同意注册并启用参数，然后继续创建实验？") == .approval, "approval")
        check(Signal.classify("确认后会发布。是否继续？") == .approval, "dangerous context")
        check(Signal.classify("选 A 还是 B？") == .question, "business choice")
        check(Signal.classify("Markdown 还是 JSON？") == .format, "optional rendering format")
        check(
            Signal.classify("Markdown 还是 JSON？", hasQuestion: true) == .question,
            "never auto-fill structured questions")
        check(Signal.classify("是否授权？\nMarkdown 还是 JSON？") == .approval, "no partial approval")
        check(Delivery(fixture(.format))?.arguments.last == "Markdown", "plain format payload")
        check(
            Signal.distinctInput("继续") == false && !Signal.distinctInput("Markdown"),
            "prevent relay feedback loops")
        check(Signal.distinctInput("please inspect the logs"), "new independent prompt")
        var defaults = RelayState()
        _ = defaults.process(snapshot, now: start)
        check(defaults.scheduledAutomatically.isEmpty, "upgrade excludes existing questions")
        func fresh(_ phase: Phase, _ tag: String, _ at: Date, distinct: Bool = false) -> Session {
            Session(
                client: .codex, key: uuid, turn: tag, title: "test", phase: phase, changed: at, cwd: "/tmp",
                revision: "v", hasDistinctInput: distinct)
        }
        let asked = start.addingTimeInterval(1)
        let request = fresh(.ready, "next", asked)
        let current = Snapshot(sessions: [request])
        _ = defaults.process(current, now: asked)
        check(defaults.scheduledAutomatically == [request.ticket], "automatic scheduling for new requests")
        check(defaults.process(current, now: deadline).eligible.isEmpty, "wait full 60 minutes")
        let other = Session(
            client: .dsh, key: "session-" + uuid, turn: "two", title: "other", phase: .format, changed: asked,
            cwd: "/tmp", revision: "v")
        let both = Snapshot(sessions: [request, other])
        var multi = defaults
        _ = multi.process(both, now: asked)
        check(
            multi.scheduledAutomatically == [request.ticket, other.ticket],
            "all eligible clients scheduled without manual setup")
        var interruptedRead = multi
        let onlyDSH = Snapshot(sessions: [other], issues: [.codex: busyIssue])
        let whenDue = asked.addingTimeInterval(3600)
        let partial = interruptedRead.process(onlyDSH, now: whenDue)
        check(partial.eligible.map(\.ticket) == [other.ticket], "one failure cannot block the healthy source")
        check(interruptedRead.claim(other, current: onlyDSH, now: whenDue), "healthy source can proceed")
        try storage.save(interruptedRead)
        interruptedRead = try storage.read()
        check(
            interruptedRead.process(both, now: whenDue).eligible.map(\.ticket) == [request.ticket],
            "only deferred source resumes after restart")
        interruptedRead.skip(request)
        check(interruptedRead.process(both, now: whenDue).eligible.isEmpty, "skip still wins after recovery")
        multi.skip(request)
        try storage.save(multi)
        multi = try storage.read()
        let onlyOther = multi.process(both, now: asked.addingTimeInterval(3600))
        check(
            onlyOther.eligible.map(\.ticket) == [other.ticket] && multi.deadlines[request.event] == nil,
            "skip survives restart and does not affect other clients")
        check(
            !multi.claim(request, current: both, now: asked.addingTimeInterval(3600)), "cannot dispatch after skip"
        )
        check(
            multi.claim(other, current: both, now: asked.addingTimeInterval(3600)), "unskipped client still sends")
        var disabled = defaults
        disabled.setAutomatic(false, now: deadline)
        check(disabled.scheduledAutomatically.isEmpty, "disable cancels automatic tickets")
        check(
            !disabled.claim(request, current: current, now: asked.addingTimeInterval(3600)),
            "global disable blocks dispatch")
        disabled.setAutomatic(true, now: deadline)
        check(
            disabled.process(current, now: asked.addingTimeInterval(3600)).eligible.isEmpty,
            "no stale work after re-enable")
        var takenOver = defaults
        let answered = Snapshot(sessions: [fresh(.running, "new", deadline)])
        check(
            takenOver.process(answered, now: deadline).eligible.isEmpty
                && takenOver.scheduledAutomatically.isEmpty,
            "reply cancels scheduled delivery")
        let due = asked.addingTimeInterval(3600)
        try storage.save(defaults)
        var pending = try storage.read()
        check(pending.process(current, now: due).eligible.count == 1, "restored automatic schedule")
        check(pending.claim(request, current: current, now: due), "one automatic decision")
        _ = pending.process(Snapshot(sessions: [fresh(.ready, "again", due)]), now: due)
        check(pending.scheduledAutomatically.isEmpty, "prevent repeated automatic replies")
        _ = pending.process(Snapshot(sessions: [fresh(.format, "later", due, distinct: true)]), now: due)
        check(pending.scheduledAutomatically.count == 1, "new independent input unlocks another turn")
        for phase in [
            Phase.approval, .pendingApproval, .question, .choice, .followUp, .failed, .stopped, .stalled, .running,
        ] {
            var v = RelayState()
            _ = v.process(Snapshot(), now: start)
            let snap = Snapshot(sessions: [fresh(phase, "blocked", asked)])
            _ = v.process(snap, now: asked)
            check(
                v.process(snap, now: due).eligible.isEmpty && v.scheduledAutomatically.isEmpty,
                "a phase alone cannot authorize a reply: \(phase)")
        }
        var logItem = Decision(request, delivery: Delivery(request)!, deadline: due, now: due)
        let log = storage.journal
        var userState = schedule()
        userState.skip(ready)
        userState.dismiss(ready)
        _ = userState.process(Snapshot(sessions: [fixture(.approval)]), now: deadline)
        let emptyHistory = try log.recent()
        check(emptyHistory.isEmpty, "manual actions and reminders never become delivery history")
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(userState)) as! [String: Any]
        legacy["notices"] = [["message": "ignored manual action"]]
        let migrated = try JSONDecoder().decode(
            RelayState.self, from: JSONSerialization.data(withJSONObject: legacy))
        let savedState = try JSONEncoder().encode(migrated)
        check(!String(decoding: savedState, as: UTF8.self).contains("notices"), "do not retain legacy activity")
        try log.append(logItem)
        let inFlight = try log.recent()
        check(inFlight.count == 1 && inFlight.first?.result == nil, "in-flight intent is not marked successful")
        logItem.finishedAt = due
        logItem.result = "模拟结果"
        try log.append(logItem)
        let merged = try log.recent()
        check(
            merged.count == 1 && merged.first?.id == logItem.id && merged.first?.result == "模拟结果",
            "single row per delegated action")
        for _ in 0..<62 {
            try log.append(
                Decision(request, delivery: Delivery(request)!, deadline: due, now: due))
        }
        let lines = try String(contentsOf: log.file, encoding: .utf8).split(separator: "\n")
        check(lines.count == 64, "journal survives activity ring limit")
        let page = try log.recent()
        let all = try log.recent(limit: 100)
        check(page.count == 60 && all.count == 63 && all.last?.id == logItem.id, "only activity view is bounded")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let first = try decoder.decode(Decision.self, from: Data(lines[0].utf8))
        let last = try decoder.decode(Decision.self, from: Data(lines[1].utf8))
        check(first.id == last.id && first.result == nil && last.result == "模拟结果", "link delivery and outcome")
        check(
            first.action == "继续" && first.deadline == due && first.session == uuid && first.turn == "next",
            "decision metadata")
        let attr = try FileManager.default.attributesOfItem(atPath: log.file.path)
        check(attr[.posixPermissions] as? Int == 0o600, "private audit file")
        var wouldSend = false
        do {
            try DecisionLog(file: folder).append(logItem)
            wouldSend = true
        } catch {}
        check(!wouldSend, "fail closed on unwritable log")
        let frame = PanelSize(availableHeight: 540).dimensions
        check(frame.height < 540, "compact screen height")
        // External display above the laptop: the proxy reports the far-right
        // edge while the actual status item is more than 1,500 points away.
        let external = CGRect(x: -857, y: 982, width: 3440, height: 1440)
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let proxy = CGRect(x: 2551, y: 2389, width: 32, height: 29)
        let click = CGPoint(x: 1022, y: 2407)
        func anchor(_ at: CGPoint, on screen: CGRect, button: CGRect = .zero, inset: CGFloat = 0) -> CGRect? {
            var visible = screen
            visible.size.height -= inset
            return PopupAnchor.fallback(click: at, button: button, screen: screen, visible: visible, barHeight: 22)
        }
        let corrected = anchor(click, on: external, button: proxy, inset: 31)
        check(corrected?.midX == click.x && corrected?.minY == external.maxY - 31, "anchor at physical click")
        check(anchor(click, on: external, button: proxy)?.minY == external.maxY - 29, "inactive menu bar")
        check(anchor(click, on: laptop, button: proxy) == nil, "ignore a different display")
        let actual = CGRect(x: 1006, y: 2394, width: 32, height: 29)
        check(anchor(click, on: external, button: actual) == nil, "prefer correct native anchor")
        check(anchor(CGPoint(x: 1022, y: 2100), on: external) == nil, "ignore pointer outside menu bar")
        let top = CGPoint(x: 1022, y: laptop.maxY)
        check(anchor(top, on: laptop, button: proxy, inset: 34)?.midX == top.x, "top pixel of lower display")
        check(anchor(top, on: external, button: proxy) == nil, "shared edge belongs to the lower menu bar")
        let left = CGPoint(x: external.minX, y: external.maxY)
        check(anchor(left, on: external, button: proxy)?.minX == external.minX, "negative origin left edge")
        let right = CGPoint(x: external.maxX - 0.5, y: external.maxY)
        check(anchor(right, on: external)?.maxX == external.maxX, "right edge stays inside the screen")
        let pages = PageLayout(total: 8, requested: 0)
        check(pages.range == 0..<6 && pages.pages == 2, "six sessions per page")
        check(PageLayout(total: 4, requested: 0).range == 0..<4, "four sessions fit on one page")
        check(PageLayout(total: 6, requested: 0).pages == 1, "six sessions on one page")
        check(PageLayout(total: 7, requested: 1).range == 6..<7, "seventh session starts page two")
        check(PageLayout(total: 22, requested: 3).range == 18..<22, "fourth page for 22 sessions")
        check(PageLayout(total: 8, requested: 99).range == 6..<8, "last page is reachable")
        check(PageLayout(total: 1, requested: 3).range == 0..<1, "reset after filtering")
        check(Signal.classify("任务已完成") == .done, "normal completion")
        check(Signal.classify("代码已整理。是否继续？") != .ready, "refuse arbitrary suffix")
        check(Delivery(ready)?.arguments.last == "继续", "send just the action")
        check(
            Delivery(ready)?.arguments == [
                "queue", "--thread", uuid, "--resume", "--message", "继续",
            ], "Codex fixed payload")

        func sql(_ file: String, _ text: String) {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            precondition(sqlite3_open(reader.codex.appendingPathComponent(file).path, &db) == SQLITE_OK)
            // Keep the isolated writer's close policy consistent across macOS versions:
            // switching out of WAL mode can otherwise leave an orphaned -shm file.
            var persist: Int32 = 0
            precondition(sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist) == SQLITE_OK)
            precondition(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK)
        }
        sql(
            "state_5.sqlite",
            """
            CREATE TABLE threads(id TEXT,cwd TEXT,name TEXT,archived INTEGER,thread_source TEXT,updated_at INTEGER);
            INSERT INTO threads VALUES('\(uuid)','/tmp','Demo',0,'user',1800000000);
            """)
        sql(
            "thread_history_1.sqlite",
            """
            CREATE TABLE thread_turns(thread_id TEXT,turn_id TEXT,status TEXT,started_at INTEGER,completed_at INTEGER,final_agent_item_id TEXT,rollout_ordinal INTEGER);
            CREATE TABLE thread_items(thread_id TEXT,turn_id TEXT,item_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER,created_at_ms INTEGER,completed_at_ms INTEGER,updated_at_ordinal INTEGER);
            INSERT INTO thread_turns VALUES('\(uuid)','turn1','completed',1799999900,1800000000,'a',3);
            INSERT INTO thread_items VALUES('\(uuid)','turn1','a','agentMessage','{"text":"需要我继续吗？"}',5,1800000000000,1800000000000,5);
            """)
        sql("queue_1.sqlite", "CREATE TABLE queued_items(thread_id TEXT);")
        let id = "session-" + uuid
        func writeDSH(
            active: Bool, open: Bool = false, kind: String = "end",
            cards: [[String: Any]] = [], queued: Bool = false
        ) throws {
            let values: [String: Any] = [
                "approvalState": ["turnOpen": open],
                "turnBoundary": ["lastTurn": 1, "lastStepBoundary": ["kind": kind]],
                "userQuestions": ["questions": ["active": active ? ["q"] as [Any] : cards]],
                "turnOutline": ["turns": [["seq": 8, "turn": 1, "response": "是否继续？"]]],
                "goal": ["current": NSNull()], "sessionStats": ["pendingCalls": [String: Int]()],
                "actionCards": ["pendingStatus": [String: Int]()],
                "inbox": ["queues": ["0": queued ? ["reply"] : []], "claim": ["pending": []]]
            ]
            let root: [String: Any] = [
                "record": ["identity": ["cwd": "/tmp"], "rows": values.mapValues { ["val": $0] }]
            ]
            let path = reader.dsh.appendingPathComponent(id + ".json")
            try JSONSerialization.data(withJSONObject: root).write(to: path)
            try FileManager.default.setAttributes([.modificationDate: start], ofItemAtPath: path.path)
        }
        try writeDSH(active: false)
        let a = reader.scan(at: start)
        check(
            a.issues.isEmpty && a.sessions.count == 2 && a.sessions.allSatisfy { $0.phase == .ready },
            "read both fixtures")
        let dsh = a.sessions.first { $0.client == .dsh }!
        let codex = a.sessions.first { $0.client == .codex }!
        for job in [codex, dsh] {
            let one = reader.recheck(job, at: start)
            check(
                one.issues.isEmpty && one.counts == [job.client: 1] && one.sessions.map(\.event) == [job.event],
                "preflight rechecks just the target in its own client")
            var dispatch = RelayState()
            _ = dispatch.process(Snapshot(), now: start.addingTimeInterval(-1))
            _ = dispatch.process(a, now: start)
            check(dispatch.claim(job, current: one, now: deadline), "one matching session suffices to revalidate")
        }
        let dshFile = reader.dsh.appendingPathComponent(id + ".json")
        let secondFile = reader.dsh.appendingPathComponent("session-" + UUID().uuidString + ".json")
        try FileManager.default.moveItem(at: dshFile, to: secondFile)
        let disappeared = reader.recheck(dsh, at: start)
        check(disappeared.issues.isEmpty && disappeared.sessions.isEmpty, "removed target is not a read outage")
        try FileManager.default.copyItem(at: secondFile, to: dshFile)
        check(reader.recheck(dsh, at: start).sessions.map(\.key) == [id], "ignore other DSH sessions")
        try FileManager.default.moveItem(at: secondFile, to: folder.appendingPathComponent("other.json"))
        // Exercise the actual --scan entry point with a transient writer lock, never the user's databases.
        if let executable = ProcessInfo.processInfo.environment["AGENT_RELAY_TEST_BIN"] {
            var writer: OpaquePointer?
            check(
                sqlite3_open(reader.codex.appendingPathComponent("state_5.sqlite").path, &writer) == SQLITE_OK,
                "open isolated writer")
            defer { sqlite3_close(writer) }
            check(sqlite3_exec(writer, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK, "hold writer lock")
            let isolated = reader.recheck(dsh, at: start)
            check(
                isolated.issues.isEmpty && isolated.sessions.first?.key == id,
                "DSH recheck never needs the locked Codex database")
            let repeated = reader.scan(at: start, knownIssues: [.codex])
            check(
                repeated.issues[.codex] != nil && repeated.sessions.map(\.key) == [id],
                "persistent Codex issue does not discard healthy DSH sessions")
            check(
                repeated.issues[.codex]?.reason == .busy && repeated.issues[.codex]?.store == .state,
                "lock contention identifies the affected database")
            let scan = Process()
            scan.executableURL = URL(fileURLWithPath: executable)
            scan.arguments = ["--scan"]
            scan.environment = ["HOME": folder.path, "CFFIXED_USER_HOME": folder.path]
            let output = Pipe()
            scan.standardOutput = output
            try scan.run()
            Thread.sleep(forTimeInterval: 1)
            let waitingToRetry = scan.isRunning
            check(sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK, "release writer lock")
            scan.waitUntilExit()
            let report = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            check(
                scan.terminationStatus == 0 && report.contains("Codex OK") && report.contains("DSH OK"),
                "transient SQLite contention must recover before an alert")
            check(waitingToRetry, "scan does not return a failure after the first busy timeout")
            let restored = reader.scan(at: start, knownIssues: [.codex])
            check(restored.issues.isEmpty && restored.sessions.count == 2, "successful read clears source warning")
        }
        // Close the last writer normally, without deleting or modifying any WAL files.
        // The installed app must still read a clean checkpoint via its production --scan entry point.
        if let executable = ProcessInfo.processInfo.environment["AGENT_RELAY_TEST_BIN"] {
            let files = ["state_5.sqlite", "thread_history_1.sqlite", "queue_1.sqlite"]
            let wall = Int(Date().timeIntervalSince1970)
            sql(files[0], "UPDATE threads SET updated_at=\(wall);")
            sql(files[1], "UPDATE thread_turns SET completed_at=\(wall);")
            for name in files {
                sql(name, "PRAGMA journal_mode=WAL;")
                let url = reader.codex.appendingPathComponent(name)
                let before = try Data(contentsOf: url)
                check(before[18] == 2 && before[19] == 2, "writer switched to WAL")
                check(!FileManager.default.fileExists(atPath: url.path + "-wal"), "last writer closed cleanly")
                let scan = Process()
                scan.executableURL = URL(fileURLWithPath: executable)
                scan.arguments = ["--scan"]
                scan.environment = ["HOME": folder.path, "CFFIXED_USER_HOME": folder.path]
                let output = Pipe()
                scan.standardOutput = output
                try scan.run()
                scan.waitUntilExit()
                let report = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                check(
                    scan.terminationStatus == 0 && report.contains("Codex OK 1 ") && report.contains("DSH OK"),
                    "clean closed WAL must remain readable: \(name)")
                let after = try Data(contentsOf: url)
                check(
                    before == after
                        && ["-wal", "-shm", "-journal"].allSatisfy {
                            !FileManager.default.fileExists(atPath: url.path + $0)
                        }, "no original database or sidecar modifications")
                sql(name, "PRAGMA journal_mode=DELETE;")
            }
            sql(files[0], "UPDATE threads SET updated_at=1800000000;")
            sql(files[1], "UPDATE thread_turns SET completed_at=1800000000;")
        }
        let databases = ["state_5.sqlite", "thread_history_1.sqlite", "queue_1.sqlite"]
        for file in databases {
            sql(file, "PRAGMA journal_mode=WAL; SELECT count(*) FROM sqlite_master;")
            check(
                ["-wal", "-shm"].allSatisfy {
                    !FileManager.default.fileExists(atPath: reader.codex.appendingPathComponent(file + $0).path)
                }, "all WAL writers closed without sidecars")
        }
        let offline = reader.recheck(codex, at: start)
        check(
            offline.issues.isEmpty && offline.sessions.first?.event == codex.event,
            "preflight works with all three clean checkpoints")
        do {
            let prior = try DB(.queue, in: reader.codex)
            var writer: OpaquePointer?
            check(
                sqlite3_open(reader.codex.appendingPathComponent("queue_1.sqlite").path, &writer) == SQLITE_OK,
                "reopen the queue while reading a checkpoint")
            defer { sqlite3_close(writer) }
            check(
                sqlite3_exec(writer, "INSERT INTO queued_items VALUES('\(uuid)');", nil, nil, nil) == SQLITE_OK,
                "real queued input in live WAL")
            do {
                try prior.validate()
                check(false, "reject the previous checkpoint after a writer appears")
            } catch let issue as ReadFailure {
                check(issue.reason == .changing, "checkpoint invalidated by writer")
            }
            let queued = reader.recheck(codex, at: start)
            check(queued.issues.isEmpty && queued.sessions.isEmpty, "never ignore user input in an active WAL")
        }
        sql("queue_1.sqlite", "DELETE FROM queued_items;")
        for file in databases { sql(file, "PRAGMA journal_mode=DELETE;") }
        let isolatedReader = Reader(home: folder.appendingPathComponent("absent"))
        let missingSources = isolatedReader.scan(at: start, knownIssues: Set(Client.allCases))
        check(
            missingSources.issues[.codex]?.reason == .missing && missingSources.issues[.dsh]?.reason == .missing,
            "missing stores are not WAL recovery cases")
        check(ReadFailure.file(.history, EACCES).reason == .permission, "permission error classification")
        let codexReadError = ReadFailure.from(.state, NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)))
        check(
            codexReadError.store == Store.state && codexReadError.reason == ReadFailure.Reason.permission,
            "preserve Codex error source")
        let fakeApps = folder.appendingPathComponent("Applications")
        let fakeChatGPT = fakeApps.appendingPathComponent("ChatGPT.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: fakeChatGPT, withIntermediateDirectories: true)
        let fakeDSH = fakeApps.appendingPathComponent("DeepSeek Harness.app")
        try FileManager.default.createDirectory(at: fakeDSH, withIntermediateDirectories: true)
        let fakeCodex = fakeChatGPT.appendingPathComponent("codex")
        try Data().write(to: fakeCodex)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)
        let resolvedCodex = ClientPath.resolveExecutable(
            "ChatGPT", relativePath: "Contents/MacOS/codex", roots: [fakeApps])
        check(resolvedCodex == fakeCodex.path, "prefer an installed user Applications client")
        check(
            ClientPath.resolveApplication("DeepSeek Harness", roots: [fakeApps]).path == fakeDSH.path,
            "open the installed user Applications client")
        let fallbackRoot = folder.appendingPathComponent("empty-Applications")
        try FileManager.default.createDirectory(at: fallbackRoot, withIntermediateDirectories: true)
        check(
            ClientPath.resolveExecutable("ChatGPT", relativePath: "Contents/MacOS/codex", roots: [fallbackRoot])
                == fallbackRoot.appendingPathComponent("ChatGPT.app/Contents/MacOS/codex").path,
            "retain a deterministic client path when not installed")
        let replaced = folder.appendingPathComponent("replacement")
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: true)
        let source = reader.codex.appendingPathComponent("state_5.sqlite")
        let destination = replaced.appendingPathComponent("state_5.sqlite")
        try FileManager.default.copyItem(at: source, to: destination)
        let oldDB = try DB(.state, in: replaced)
        try FileManager.default.moveItem(at: destination, to: replaced.appendingPathComponent("old.sqlite"))
        try FileManager.default.copyItem(at: source, to: destination)
        do {
            try oldDB.validate()
            check(false, "replacement at the same path is not the original database")
        } catch let issue as ReadFailure {
            check(issue.reason == .changing, "detect database replacement even when contents match")
        }
        let incompatible = try DB(.state, in: reader.codex)
        do {
            _ = try incompatible.rows("SELECT non_existent_column FROM threads")
            check(false, "invalid schema must not be accepted")
        } catch let issue as ReadFailure {
            check(issue.reason == .schema && issue.store == .state, "distinguish schema errors")
        }
        let name = String(repeating: "多任务长标题", count: 11)
        let payload: [String: Any] = [
            "record": [
                "identity": ["cwd": "/tmp"],
                "rows": [
                    "title": ["val": name],
                    "turnOutline": ["val": ["turns": [["seq": 1, "response": "是否继续？"]]]],
                ],
            ]
        ]
        let fullName = try reader.parseDSH(
            id: id, data: JSONSerialization.data(withJSONObject: payload), date: start, now: start)
        check(fullName?.title == name, "long titles reach the panel intact")
        check(
            Delivery(dsh)?.arguments.contains("read-only") == true
                && Delivery(dsh)?.arguments.contains("ask") == true
                && Delivery(dsh)?.arguments.last == "继续", "DSH mode")
        try writeDSH(active: true)
        sql("queue_1.sqlite", "INSERT INTO queued_items VALUES('\(uuid)');")
        let b = reader.scan(at: start)
        check(b.sessions.count == 1 && b.sessions[0].phase == .question, "queued Codex and pending DSH")
        check(reader.recheck(codex, at: start).sessions.isEmpty, "targeted check respects the Codex input queue")
        check(reader.recheck(dsh, at: start).sessions.first?.phase == .question, "recheck sees a new DSH question")
        try writeDSH(active: false, open: true)
        check(reader.scan(at: start).sessions.first?.phase == .running, "active DSH")
        check(reader.scan(at: deadline).sessions.first?.phase == .stalled, "stalled DSH")
        try writeDSH(active: false, kind: "interrupted")
        check(reader.scan(at: start).sessions.isEmpty, "ignore closed interrupted DSH turn")
        let shadow = UUID().uuidString
        let independent = UUID().uuidString
        sql(
            "state_5.sqlite",
            """
            ALTER TABLE threads ADD COLUMN attached_thread_parent_id TEXT;
            INSERT INTO threads VALUES('\(shadow)','/tmp','Demo',0,'user',1800000000,'\(uuid)');
            INSERT INTO threads VALUES('\(independent)','/tmp','Demo',0,'user',1800000000,NULL);
            """)
        sql("queue_1.sqlite", "DELETE FROM queued_items;")
        sql(
            "thread_history_1.sqlite",
            """
            INSERT INTO thread_turns VALUES('\(shadow)','turn1','completed',1799999900,1800000000,NULL,1);
            INSERT INTO thread_turns VALUES('\(independent)','other','completed',1799999900,1800000000,NULL,1);
            """)
        func codexKeys() -> Set<String> {
            Set(reader.scan(at: start).sessions.filter { $0.client == .codex }.map(\.key))
        }
        check(
            codexKeys() == [uuid, independent],
            "suppress shared attached turn, keep independent same-title conversations")
        check(reader.recheck(codex, at: start).sessions.map(\.key) == [uuid], "exclude other Codex threads")
        let mirror = Session(
            client: .codex, key: shadow, turn: "turn1", title: "", phase: .ready,
            changed: start, cwd: "/tmp", revision: "")
        check(reader.recheck(mirror, at: start).sessions.isEmpty, "no preflight for an attached mirror")
        sql("state_5.sqlite", "UPDATE threads SET archived=1 WHERE id='\(uuid)';")
        check(reader.recheck(codex, at: start).sessions.isEmpty, "targeted check excludes archived threads")
        sql("state_5.sqlite", "UPDATE threads SET archived=0 WHERE id='\(uuid)';")
        sql(
            "thread_history_1.sqlite",
            """
            INSERT INTO thread_turns VALUES('\(uuid)','main-next','interrupted',1799999900,1800000000,NULL,4);
            INSERT INTO thread_turns VALUES('\(independent)','failure','failed',1799999900,1800000000,NULL,2);
            """)
        check(codexKeys() == [independent], "ignore interrupted parent and its historical mirror, retain failures")
        check(reader.recheck(codex, at: start).sessions.isEmpty, "targeted check respects interruption")
        sql(
            "thread_history_1.sqlite",
            """
            INSERT INTO thread_turns VALUES('\(shadow)','independent-turn','inProgress',1800000000,NULL,NULL,3);
            """)
        check(
            codexKeys() == [independent, shadow], "attached conversation with an independent final turn survives")
        var stopped = schedule()
        let interrupted = fixture(.stopped)
        let ignored = stopped.process(Snapshot(sessions: [interrupted]), now: deadline)
        check(
            ignored.alerts.isEmpty && stopped.scheduledAutomatically.isEmpty && stopped.deadlines.isEmpty,
            "no alerts or timers for user stop")
        func latest() -> Session {
            reader.scan(at: start.addingTimeInterval(300)).sessions.first { $0.key == uuid }!
        }
        let historyFile = "thread_history_1.sqlite"
        sql(
            historyFile,
            """
            INSERT INTO thread_turns VALUES('\(uuid)','qa','inProgress',1799999999,NULL,'ask1',10);
            INSERT INTO thread_items VALUES('\(uuid)','qa','ask1','agentMessage',
              '{"phase":"final_answer","text":"请确认是否同意本次豁免？","questions":[{"title":"是否同意本次豁免？","options":["是","否"]}]}',
              11,1800000000000,1800000000000,11);
            INSERT INTO thread_items VALUES('\(uuid)','qa','tool','commandExecution',
              '{"status":"completed"}',12,1800000060000,1800000060000,12);
            """)
        let pendingQuestion = latest()
        check(
            pendingQuestion.phase == .approval, "direct consent question remains visible during independent work")
        check(
            pendingQuestion.evidence?.laterTools == 1 && pendingQuestion.evidence?.askedAt == start,
            "record question time separately from background work")
        var timeline = RelayState()
        _ = timeline.process(Snapshot(sessions: [pendingQuestion]), now: start.addingTimeInterval(70))
        check(timeline.deadlines[pendingQuestion.event] == deadline, "background activity must not move deadline")
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','qa','reply','userMessage','{"content":[{"text":"已处理"}]}',
              13,1800000090000,1800000090000,13);
            INSERT INTO thread_items VALUES('\(uuid)','qa','next','commandExecution',
              '{"status":"completed"}',14,1800000120000,1800000120000,14);
            """)
        check(latest().phase == .running, "a stale prompt cannot override later user input and resumed work")
        let resumed = latest()
        check(
            resumed.evidence?.inputAt == start.addingTimeInterval(90) && resumed.evidence?.laterTools == 2,
            "keep evidence that the user has written back")
        _ = timeline.process(Snapshot(sessions: [resumed]), now: start.addingTimeInterval(120))
        check(timeline.deadlines.isEmpty && timeline.seen.isEmpty, "clear obsolete timers")
        check(
            Signal.classify("采用哪种方式？\n- 提供已获授权的资源", hasQuestion: true) != .approval,
            "resource description is not an authorization request")
        check(Signal.classify("请选择使用哪种已经授权的账号？") == .question, "prior consent is context")
        check(Signal.classify("是否需要我总结本次提交？") == .question, "a commit mention is not consent")
        check(Signal.classify("我已经完成提交，是否继续分析？") == .followUp, "contextual continuation needs review")
        check(Signal.classify("当前没有权限问题，是否继续？") == .followUp, "absence of permissions problem")
        check(Signal.classify("是否允许我删除这些文件？") == .approval, "approval intent")
        check(
            Signal.classify("是否允许我执行 git status？").rawValue == "只读请求",
            "recognize a single read-only project request separately")
        check(Signal.classify("请选择需要分析的发布版本？") == .question, "version question")
        check(
            Delivery(fixture(.choice)) == nil && Delivery(fixture(.pendingApproval)) == nil
                && Delivery(fixture(.followUp)) == nil,
            "no reply to an unverified question or native approval")
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','qa','ask2','agentMessage',
              '{"phase":"final_answer","text":"发送方式？ 请授权。","questions":[{"title":"需要哪种发送方式？","options":["本机","已授权的中继"]}]}',
              15,1800000150000,1800000150000,15);
            """)
        let choice = latest()
        check(
            choice.phase == .choice && choice.evidence?.questionCount == 1,
            "structured title outranks options and body")
        _ = timeline.process(Snapshot(sessions: [choice]), now: start.addingTimeInterval(160))
        timeline.dismiss(choice)
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','qa','ask3','agentMessage',
              '{"phase":"final_answer","text":"请选择","questions":[{"title":"新的偏好？","options":["A","B"]}]}',
              16,1800000180000,1800000180000,16);
            """)
        let secondChoice = latest()
        check(
            secondChoice.phase == .choice && choice.event != secondChoice.event,
            "same-turn questions have separate identities")
        let update = timeline.process(Snapshot(sessions: [secondChoice]), now: start.addingTimeInterval(185))
        check(
            update.alerts.count == 1 && timeline.deadlines[secondChoice.event] == deadline.addingTimeInterval(180),
            "new question is not hidden and gets its own deadline")
        check(
            timeline.deadlines[choice.event] == nil && !secondChoice.event.contains("新的偏好"),
            "only opaque active event persisted")
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','qa','action','commandExecution',
              '{"status":"waitingForApproval"}',17,1800000190000,NULL,17);
            """)
        check(latest().phase == .pendingApproval, "direct tool request overrides heuristic")
        sql("queue_1.sqlite", "INSERT INTO queued_items VALUES('\(uuid)');")
        check(
            reader.scan(at: start.addingTimeInterval(300)).sessions.contains {
                $0.key == uuid && $0.phase == .pendingApproval
            }, "a queued message does not resolve a pending tool approval")
        sql("queue_1.sqlite", "DELETE FROM queued_items;")
        sql(historyFile, "UPDATE thread_items SET completed_at_ms=1800000195000 WHERE item_id='action';")
        check(latest().phase == .choice, "a completed request does not block")
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','qa','ask4','agentMessage',
              '{"phase":"final_answer","text":"请授权","questions":[{"title":"是否批准？","status":"cancelled"}]}',
              18,1800000210000,1800000210000,18);
            """)
        check(latest().phase == .running, "cancelled question does not reappear from message text")
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','qa','final','agentMessage',
              '{"phase":"final_answer","text":"已完成"}',19,1800000220000,1800000220000,19);
            UPDATE thread_turns SET status='completed',completed_at=1800000220 WHERE turn_id='qa';
            """)
        check(latest().phase == .done, "newer final response replaces stale question pointer")
        var upgrade = RelayState()
        var migratedReady = ready
        migratedReady.evidence = Evidence(reason: "test", askedAt: start, requestKey: "p2")
        upgrade.seen.insert(ready.event)
        upgrade.deadlines[ready.event] = deadline
        upgrade.automaticFrom = start.addingTimeInterval(-10)
        let migratedUpdate = upgrade.process(Snapshot(sessions: [migratedReady]), now: deadline)
        check(
            migratedUpdate.eligible.isEmpty && upgrade.deadlines[migratedReady.event] == deadline,
            "migration never re-arms a cancelled old action")
        var exactPrompt = RelayState()
        _ = exactPrompt.process(Snapshot(), now: start.addingTimeInterval(-1))
        _ = exactPrompt.process(Snapshot(sessions: [migratedReady]), now: start)
        check(
            !exactPrompt.claim(migratedReady, current: snapshot, now: deadline),
            "the exact prompt must still match before sending")
        func dshStatus(_ pending: Any, _ active: [Any]) throws -> Session? {
            let rows: [String: Any] = [
                "approvalState": ["val": ["pending": pending, "turnOpen": true]],
                "turnOutline": ["val": ["turns": [["seq": 1, "response": ""]]]],
                "userQuestions": ["val": ["questions": ["active": active]]],
            ]
            let data = try JSONSerialization.data(withJSONObject: [
                "record": ["identity": ["cwd": "/tmp"], "rows": rows]
            ])
            return try reader.parseDSH(id: id, data: data, date: start, now: start)
        }
        for disabled in [false, NSNull(), [String: Any](), [Any](), ["status": "resolved"]] as [Any] {
            let status = try dshStatus(disabled, [])
            check(status?.phase == .running, "empty DSH fields must not imply approval")
        }
        let waiting = try dshStatus(["id": "p1", "createdAtMs": 1_799_999_980_000], ["q"])
        check(
            waiting?.phase == .pendingApproval && waiting?.timerOrigin == start.addingTimeInterval(-20),
            "prioritize native DSH request")
        let selecting = try dshStatus(false, [["id": "a", "options": ["one", "two"]]])
        check(selecting?.phase == .choice, "active DSH options")
        let project = folder.appendingPathComponent("sample-project")
        let second = folder.appendingPathComponent("other-project")
        for dir in [project, second] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let scope = ProjectScope(client: .codex, directory: project.path)!
        let dshScope = ProjectScope(client: .dsh, directory: project.path)!
        check(
            ProjectScope(client: .codex, directory: "/tmp") != nil
                && ProjectScope(client: .codex, directory: "/tmp")
                    == ProjectScope(client: .codex, directory: "/private/tmp"),
            "macOS directory aliases resolve to the same scope")
        let alias = folder.appendingPathComponent("sample-link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
        check(
            ProjectScope(client: .codex, directory: alias.path) == scope, "project link targets the same directory"
        )
        try FileManager.default.moveItem(at: alias, to: folder.appendingPathComponent("old-link"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
        check(
            ProjectScope(client: .codex, directory: alias.path) != scope,
            "retargeting a link changes the countdown scope")
        check(ProjectScope(client: .codex, directory: project.path + "\u{0}suffix") == nil, "reject embedded NUL")
        check(scope != dshScope, "separate clients")
        check(
            ProjectScope(client: .codex, directory: "/") == nil
                && ProjectScope(client: .codex, directory: "relative") == nil, "no unscoped Git replies")
        for kind in ProjectCheck.allCases {
            let q = "是否允许我执行 \(kind.rawValue)？"
            check(ProjectCheck.match(q) == kind, "exact prompt")
            check(ProjectCheck.match("May I run \u{60}\(kind.rawValue)\u{60}?") == kind, "quoted single command")
            check(!Signal.distinctInput(kind.reply), "avoid automated input loop")
            check(ProjectCheck.match("是否允许我执行 \(kind.rawValue) && echo other？") == nil, "compound action")
            check(ProjectCheck.match("是否允许我执行 \(kind.rawValue) --help？") == nil, "extra arguments")
            check(ProjectCheck.match("附加说明\n" + q) == nil, "no arbitrary context")
            check(Signal.classify(q, hasQuestion: true) != .projectCheck, "do not accept a structured approval")
        }
        func projectPrompt(
            _ kind: ProjectCheck = .status, client: Client = .codex, dir: URL? = nil,
            time: Date? = nil, request: String = "q1"
        ) -> Session {
            let stamp = time ?? start
            return Session(
                client: client, key: client == .codex ? uuid : id, turn: "git", title: "test",
                phase: .projectCheck, changed: stamp, cwd: (dir ?? project).path, revision: "r1",
                evidence: Evidence(
                    reason: "test", askedAt: stamp, requestKey: request, check: kind, turnStart: stamp))
        }
        let prompt = projectPrompt()
        let projectSnapshot = Snapshot(sessions: [prompt])
        var rules = RelayState()
        let before = start.addingTimeInterval(-10)
        _ = rules.process(Snapshot(), now: before)
        for client in Client.allCases {
            for kind in ProjectCheck.allCases {
                for dir in [project, second] {
                    let job = projectPrompt(kind, client: client, dir: dir)
                    let current = Snapshot(sessions: [job])
                    var state = rules
                    _ = state.process(current, now: start)
                    check(
                        state.scheduledAutomatically == [job.ticket],
                        "new Git check schedules without project setup")
                    check(
                        state.process(current, now: deadline.addingTimeInterval(-1)).eligible.isEmpty, "Git 59:59")
                    check(state.process(current, now: deadline).eligible.map(\.event) == [job.event], "Git 60:00")
                    check(
                        Delivery(job, policy: state)?.reply == kind.reply, "reply only for the requested Git check"
                    )
                    check(state.claim(job, current: current, now: deadline), "claim from either project or client")
                }
            }
        }
        check(Delivery(prompt) == nil, "no Git replies before initial scan")
        check(rules.reply(for: projectPrompt(time: before)) == nil, "no retroactive Git replies")
        check(rules.reply(for: fixture(.projectCheck)) == nil, "no reply without evidence")
        check(
            rules.reply(for: projectPrompt(dir: folder.appendingPathComponent("missing"))) == nil,
            "missing directory")
        check(
            rules.reply(for: fixture(.pendingApproval)) == nil && rules.reply(for: fixture(.approval)) == nil,
            "no native or generic approvals")
        let dshCommand = Delivery(projectPrompt(.diff, client: .dsh), policy: rules)
        check(
            dshCommand?.arguments.last == ProjectCheck.diff.reply
                && dshCommand?.arguments.contains("read-only") == true
                && dshCommand?.arguments.contains("ask") == true, "DSH limited action")

        // A v1.5 state can contain both an ordinary timer and an old project-specific timer.
        let legacyCheck = projectPrompt(client: .dsh)
        let oldID = UUID().uuidString
        var previous = base
        previous.minutes = 15
        previous.notify = true
        previous.autoTickets?.insert(legacyCheck.ticket)
        previous.seen.insert(legacyCheck.event)
        previous.deadlines[legacyCheck.event] = deadline
        var v15 = try JSONSerialization.jsonObject(with: JSONEncoder().encode(previous)) as! [String: Any]
        v15.removeValue(forKey: "checksFrom")
        v15.removeValue(forKey: "scheduledScopes")
        v15["projectGrants"] = [
            [
                "id": oldID, "scope": ["client": "DSH", "digest": dshScope.digest],
                "check": "git status", "enabledAt": before.timeIntervalSinceReferenceDate,
            ]
        ]
        v15["scheduledGrants"] = [legacyCheck.ticket: oldID]
        try JSONSerialization.data(withJSONObject: v15).write(to: storage.file)
        var upgradedChecks = try storage.read()
        let atUpgrade = upgradedChecks.process(Snapshot(sessions: [ready, legacyCheck]), now: deadline)
        check(atUpgrade.eligible.map(\.ticket) == [ready.ticket], "upgrade keeps non-Git timers only")
        check(upgradedChecks.minutes == 15 && upgradedChecks.notify, "upgrade preserves settings")
        try storage.save(upgradedChecks)
        let cleanState = try String(contentsOf: storage.file, encoding: .utf8)
        check(!cleanState.contains("projectGrants") && !cleanState.contains("scheduledGrants"), "drop old grants")
        upgradedChecks = try storage.read()
        check(
            upgradedChecks.process(projectSnapshot, now: deadline).eligible.isEmpty,
            "no unseen pre-upgrade Git reply")
        let afterUpgrade = projectPrompt(time: deadline.addingTimeInterval(1), request: "new")
        _ = upgradedChecks.process(Snapshot(sessions: [afterUpgrade]), now: afterUpgrade.changed)
        check(
            upgradedChecks.scheduledAutomatically == [afterUpgrade.ticket]
                && upgradedChecks.deadlines[afterUpgrade.event] == afterUpgrade.changed.addingTimeInterval(900),
            "new Git question uses existing waiting time after upgrade")

        _ = rules.process(projectSnapshot, now: start)
        var deferredCheck = rules
        _ = deferredCheck.process(unavailable, now: deadline)
        check(
            !deferredCheck.claim(prompt, current: unavailable, now: deadline)
                && deferredCheck.scheduledScopes?[prompt.ticket] == scope,
            "retain Git directory during read errors")
        check(
            deferredCheck.claim(prompt, current: projectSnapshot, now: deadline),
            "verify original Git directory on recovery")
        check(
            rules.process(projectSnapshot, now: deadline.addingTimeInterval(-1)).eligible.isEmpty,
            "do not act before deadline")
        try storage.save(rules)
        let serialized = try String(contentsOf: storage.file, encoding: .utf8)
        check(!serialized.contains("sample-project"), "no directory saved in countdown")
        var authorized = try storage.read()
        check(
            authorized.process(projectSnapshot, now: deadline).eligible.count == 1,
            "Git countdown survives restart")
        let command = Delivery(prompt, policy: authorized)!
        var swapped = rules
        let movedPrompt = projectPrompt(dir: second)
        let movedSnapshot = Snapshot(sessions: [movedPrompt])
        check(
            swapped.process(movedSnapshot, now: deadline).eligible.isEmpty,
            "countdown cannot transfer to another directory")
        check(
            !swapped.claim(movedPrompt, current: movedSnapshot, now: deadline),
            "reject cross-project countdown reuse")
        check(command.arguments.last == "同意仅执行 git status。", "delivery limited to one check")
        let logEntry = Decision(prompt, delivery: command, deadline: deadline, now: deadline)
        check(logEntry.trigger == "默认到时" && logEntry.action == ProjectCheck.status.reply, "audit global Git reply")
        var oldLog = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as! [String: Any]
        oldLog["grantID"] = oldID
        oldLog["trigger"] = "项目预授权"
        let oldEntry = try decoder.decode(Decision.self, from: JSONSerialization.data(withJSONObject: oldLog))
        check(oldEntry.trigger == "项目预授权", "historical trigger remains readable")
        check(authorized.claim(prompt, current: projectSnapshot, now: deadline), "valid Git check")
        check(authorized.scheduledScopes?.isEmpty == true, "do not retain the directory after sending")
        check(!authorized.claim(prompt, current: projectSnapshot, now: deadline), "cannot deliver twice")
        var cancelled = rules
        cancelled.skip(prompt)
        try storage.save(cancelled)
        cancelled = try storage.read()
        check(
            cancelled.process(projectSnapshot, now: deadline).eligible.isEmpty
                && cancelled.scheduledAutomatically.isEmpty && cancelled.scheduledScopes?.isEmpty == true,
            "skip Git reply survives restart")
        cancelled = rules
        cancelled.setAutomatic(false, now: start)
        check(cancelled.scheduledAutomatically.isEmpty && cancelled.reply(for: prompt) == nil, "global disable")
        cancelled.setAutomatic(true, now: deadline)
        check(
            cancelled.process(projectSnapshot, now: deadline).eligible.isEmpty
                && !cancelled.claim(prompt, current: projectSnapshot, now: deadline),
            "re-enabling cannot revive an old request")
        var pausedChecks = rules
        pausedChecks.pause()
        check(!pausedChecks.claim(prompt, current: projectSnapshot, now: deadline), "pause cancels Git check")
        var changed = rules
        check(
            !changed.claim(prompt, current: Snapshot(sessions: [projectPrompt(.diff)]), now: deadline),
            "changed action")
        changed = rules
        check(
            !changed.claim(prompt, current: Snapshot(sessions: [projectPrompt(request: "q2")]), now: deadline),
            "changed prompt")
        var takeover = rules
        _ = takeover.process(Snapshot(sessions: [running]), now: deadline)
        check(takeover.scheduledAutomatically.isEmpty, "manual reply cancels Git timer")
        sql("state_5.sqlite", "UPDATE threads SET cwd='\(project.path)' WHERE id='\(uuid)';")
        sql(
            historyFile,
            """
            INSERT INTO thread_turns VALUES('\(uuid)','policy','completed',1799999999,1800000000,'policy1',20);
            INSERT INTO thread_items VALUES('\(uuid)','policy','policy1','agentMessage',
              '{"phase":"final_answer","text":"是否允许我执行 git status？"}',21,1800000000000,1800000000000,21);
            """)
        let scanned = latest()
        check(
            scanned.phase == .projectCheck && rules.reply(for: scanned) == ProjectCheck.status.reply,
            "match completed Codex turn")
        sql(historyFile, "UPDATE thread_turns SET status='inProgress',completed_at=NULL WHERE turn_id='policy';")
        check(Delivery(latest(), policy: rules) == nil, "never reply to in-progress turn")
        sql(
            historyFile,
            "UPDATE thread_turns SET status='completed', completed_at=1800000000 WHERE turn_id='policy';")
        sql(
            historyFile,
            "UPDATE thread_items SET item_json=json_set(item_json,'$.questions',json('[{\"title\":\"是否允许我执行 git status？\"}]')) WHERE item_id='policy1';"
        )
        check(Delivery(latest(), policy: rules) == nil, "structured permission excluded from Git replies")
        func readDSHCheck(startMS: Int64?, text: String, busy: Bool = false) throws -> Session {
            var rows: [String: Any] = [
                "approvalState": ["val": ["turnOpen": false]],
                "turnBoundary": ["val": ["lastTurn": 2, "lastStepBoundary": ["kind": "end"]]],
                "turnOutline": ["val": ["turns": [["seq": 11, "turn": 2, "response": text]]]],
                "userQuestions": ["val": ["questions": ["active": []]]],
                "goal": ["val": ["current": NSNull()]],
                "inbox": ["val": ["queues": ["0": []], "claim": ["pending": []]]],
                "sessionStats": ["val": ["pendingCalls": busy ? ["pending": 1] : [:]]],
                "actionCards": ["val": ["pendingStatus": [String: Int]()]],
            ]
            if let startMS { rows["sessionListMetadata"] = ["val": ["lastPromptAt": startMS]] }
            let data = try JSONSerialization.data(withJSONObject: [
                "record": ["identity": ["cwd": project.path], "rows": rows]
            ])
            return try reader.parseDSH(id: id, data: data, date: start, now: start)!
        }
        let askDiff = "是否允许我执行 git diff？"
        let matched = try readDSHCheck(startMS: 1_799_999_995_000, text: askDiff)
        check(rules.reply(for: matched) == ProjectCheck.diff.reply, "DSH complete turn matches Git check")
        for rejected in [
            try readDSHCheck(startMS: nil, text: askDiff),
            try readDSHCheck(startMS: 1_799_999_980_000, text: askDiff),
            try readDSHCheck(startMS: 1_799_999_995_000, text: askDiff, busy: true),
            try readDSHCheck(startMS: 1_799_999_995_000, text: askDiff + " 并发布"),
        ] {
            check(Delivery(rejected, policy: rules) == nil, "no DSH stale, uncertain, busy or composite reply")
        }
        // Exercise the actual scanner, persisted countdown, preflight and CLI arguments, not a live client.
        func chat(_ body: [String: Any], open: Bool = false, item: String = "ask") throws -> Session {
            let json = String(
                decoding: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
                as: UTF8.self
            ).replacingOccurrences(of: "'", with: "''")
            sql(
                historyFile,
                """
                DELETE FROM thread_items WHERE turn_id='chat';
                DELETE FROM thread_turns WHERE turn_id='chat';
                INSERT INTO thread_turns VALUES('\(uuid)','chat','\(open ? "inProgress" : "completed")',
                  1799999999,\(open ? "NULL" : "1800000000"),'\(item)',30);
                INSERT INTO thread_items VALUES('\(uuid)','chat','\(item)','agentMessage','\(json)',
                  31,1800000000000,1800000000000,31);
                """)
            return latest()
        }
        func countdown(_ job: Session) -> RelayState {
            var state = RelayState()
            _ = state.process(Snapshot(), now: before)
            _ = state.process(Snapshot(sessions: [job]), now: start)
            return state
        }
        func answer(_ job: Session) -> String? { Delivery(job, policy: countdown(job))?.reply }
        func card(_ options: [Any], title: String = "选择一种布局？") throws -> Session {
            try chat(["questions": [["title": title, "options": options]]], open: true)
        }
        // 2.1: a completed action or a permission mentioned in a report isn't a new approval.
        let requested = "回复「同意」即可采用推荐的报告格式。"
        let limited = "本次确认有效至北京时间 **2027 年 1 月 15 日 16:10:00**。请回复「同意」以提交申请。"
        check(Signal.classify("机器申请确认已完成。") == .done, "a completed application isn't a new question")
        check(
            try chat(["text": "已经更新确认有效期提醒和使用文档。"]).phase == .done,
            "describing reminders is not an active confirmation")
        check(
            try readDSHCheck(startMS: nil, text: "已解释审批截止时间的含义。").phase == .done,
            "describing the deadline field is not an approval")
        let ordinary = [
            ("已完成代码推送，是否继续分析？", "继续"),
            ("不需要额外权限，是否继续测试？", "继续"),
            ("已经获得授权，是否继续读取日志？", "继续"),
            ("报告中包含审批流程，请选择展示格式", "继续"),
            ("报告中包含审批流程，请选择展示格式：\n1. 表格\n2. 列表（推荐）", "选择第 2 项"),
            ("推送已完成。\n是否继续分析？", "继续"),
            ("回复「继续」即可继续分析", "继续"),
            ("请回复 **“确定”** 即可采用这个展示方式。", "确定"),
            (requested, "同意"), ("回复 **开始** 即可进行已有数据分析", "开始"),
            ("请选择方案 A 或方案 B", "选择第 1 项"),
        ]
        for (body, expected) in ordinary {
            let row = try chat(["text": body])
            check(answer(row) == expected, "ordinary context: \(body)")
            check(answer(try readDSHCheck(startMS: nil, text: body)) == expected, "DSH context: \(body)")
            check(!Signal.distinctInput(expected), "never chain a generated reply")
        }
        for unsafe in [
            "先让我推送。回复「继续」即可继续分析", "请回复「同意」即可申请测试资源。",
            "请回复「同意」。", "请回复「确定」即可采用这个展示方式并提交。",
            "请回复「运行脚本」即可继续分析。", "确认后将提交。已完成代码推送，是否继续分析？",
            "已完成代码推送，是否继续部署？", "不需要额外权限，是否继续删除文件？",
            "报告中包含审批流程，请选择展示格式：\n1. 表格\n2. 授权上传（推荐）",
            "请确认是否申请一台测试机？",
            "请回复「开始」即可进行已有数据分析。另请提供密码。",
            "WRITE_CONFIRMATION_REQUIRED\n" + String(repeating: "…", count: 410) + "\n是否继续？",
            "确认有效期：日期待定。是否继续？", limited,
        ] {
            check(answer(try chat(["text": unsafe])) == nil, "do not infer consent from mixed text")
            check(answer(try readDSHCheck(startMS: nil, text: unsafe)) == nil, "no DSH consent inferred")
        }
        let contextual = try chat(["text": requested])
        let padded = try chat(["text": String(repeating: " ", count: 4100) + "请" + requested])
        check(padded.evidence?.chat?.contextual == true, "trimming must not lose the upgrade guard")
        let explicitPolicy = countdown(contextual)
        let explicitAction = Delivery(contextual, policy: explicitPolicy)!
        check(explicitAction.arguments.suffix(2) == ["--message", "同意"], "send only the fixed phrase")
        let actualRecord = Decision(contextual, delivery: explicitAction, deadline: deadline, now: deadline)
        check(actualRecord.action == "同意" && !actualRecord.reason.contains("报告"), "no prompt in decision")
        check(!Signal.distinctInput("第 2 题：确定"), "numbered generated confirmation is not user input")
        check(
            answer(try chat(["text": requested, "requiresApproval": true])) == nil,
            "message-level approval overrides a requested short reply")
        check(
            answer(try chat(["text": requested, "sensitive": true])) == nil,
            "message-level sensitivity overrides a requested short reply")
        check(
            answer(
                try chat([
                    "text": requested,
                    "questions": [
                        ["title": "请选择展示格式", "requiresConfirmation": true, "options": ["表格", "列表"]]
                    ],
                ])) == nil, "confirmation metadata takes priority over a safe body")
        check(
            answer(try chat(["text": "请先授权。", "questions": [["title": requested]]])) == nil,
            "ordinary title cannot override context")
        check(
            answer(try chat(["questions": [["title": requested, "description": "还将提交资源申请"]]])) == nil,
            "a second instruction in a field is not a single preference")
        var oldPolicy = RelayState()
        oldPolicy.automaticFrom = before
        oldPolicy.chatFrom = before
        oldPolicy.routineFrom = before
        _ = oldPolicy.process(Snapshot(sessions: [contextual]), now: deadline)
        check(oldPolicy.scheduledAutomatically.isEmpty, "no new reply to pre-upgrade messages")
        var scheduledReply = countdown(contextual)
        check(scheduledReply.scheduledAutomatically.contains(contextual.ticket), "schedule explicit phrase")
        let timeBound = try chat(["text": limited])
        let expires = start.addingTimeInterval(600)
        check(timeBound.phase == .approval && timeBound.evidence?.expiresAt == expires, "explicit Beijing time")
        for body in [
            "确认有效期：北京时间 **2027 年 1 月 15 日 16:10:00**",
            "确认有效至北京时间2027年1月15日16:10:00。",
            "WRITE_CONFIRMATION_REQUIRED\n有效期至：2027-01-15 08:10 UTC",
            "确认有效至北京时间 1 月 15 日 16:10:00。", "审批截止时间：2027/01/15 08:10 UTC",
            "Confirmation expires at 2027-01-15T08:10:00Z", "审批有效至 2027-01-15T09:10:00+01:00",
            "本次确认将于 2027-01-15 03:10:00 UTC-5 过期。", "确认有效至 2027-1-15 16:10 (UTC+08:00)",
        ] {
            check(ConfirmationRequest.detect([body], askedAt: start)?.expiresAt == expires, "parse \(body)")
        }
        let newYear = ISO8601DateFormatter().date(from: "2027-01-01T00:00:00Z")!
        let local = Calendar(identifier: .gregorian).date(
            from: DateComponents(
                year: 2027, month: 1, day: 15, hour: 9, minute: 30))
        check(
            ConfirmationRequest.detect(["确认截止：2027-01-15 09:30"], askedAt: start)?.expiresAt == local,
            "an unzoned deadline uses the local timezone")
        check(
            ConfirmationRequest.detect(
                ["确认有效至 1月1日 00:00 UTC"],
                askedAt: newYear.addingTimeInterval(-300))?.expiresAt == newYear, "year rollover")
        for body in [
            "报告有效至 2027-01-15 08:10:00 UTC。", "确认有效期：10:20:00",
            "确认有效至 2027-02-29 09:30 UTC", "确认有效期：2027-03-31 25:00",
            "审批截止时间：2027-01-15T08:10:00+15:00", "确认有效至 2027-01-15 08:10 PST",
            "确认有效至 2027-01-15 08:10 UTC，确认有效至 2027-01-15 09:20 UTC",
        ] {
            check(
                ConfirmationRequest.detect([body], askedAt: start)?.expiresAt == nil, "no guessed date: \(body)"
            )
        }
        check(try readDSHCheck(startMS: nil, text: limited).evidence?.expiresAt == expires, "DSH expiry")
        let nativeExpiry = try dshStatus(["message": limited], [])
        check(
            nativeExpiry?.phase == .pendingApproval && nativeExpiry?.evidence?.expiresAt == expires,
            "DSH native expiry keeps its original priority")
        try writeDSH(
            active: false, open: true, cards: [["title": "版式", "description": limited, "options": ["a", "b"]]])
        let dshExpiry = reader.recheck(dsh, at: start).sessions[0]
        check(dshExpiry.evidence?.expiresAt == expires && answer(dshExpiry) == nil, "deadline in card details")
        try writeDSH(active: false, open: true, cards: [["title": limited]], queued: true)
        check(
            reader.recheck(dsh, at: start).sessions.first?.evidence?.expiresAt == nil,
            "DSH queued input clears confirmation reminder")
        try writeDSH(
            active: false, open: true,
            cards: [
                [
                    "title": "版式", "message": "WRITE_CONFIRMATION_REQUIRED",
                    "options": ["a", "b"],
                ]
            ])
        check(answer(reader.recheck(dsh, at: start).sessions[0]) == nil, "undated connector confirmation")
        check(
            !scheduledReply.claim(contextual, current: reader.recheck(contextual, at: deadline), now: deadline),
            "replacement confirmation wins at preflight")
        let consent = Snapshot(sessions: [timeBound])
        let status = Monitor()
        status.snapshot = consent
        _ = status.state.process(Snapshot(), now: before)
        let notice = status.state.process(consent, now: start)
        check(status.menuBadge.warning && status.menuBadge.tooltip.contains("确认"), "time-sensitive badge")
        check(status.menuBadge.headline == "有确认提醒", "expiry alone is not a read failure")
        status.snapshot.issues[.codex] = busyIssue
        check(
            status.menuBadge.headline == "有异常" && status.menuBadge.confirmation == nil,
            "do not present cached confirmations as current")
        status.snapshot = consent
        check(
            notice.alerts.count == 1 && status.state.scheduledAutomatically.isEmpty, "only one initial notice")
        check(
            status.state.deadlines[timeBound.event] == deadline, "retain the local wait as a separate reference"
        )
        status.state.minutes = 1
        check(
            status.state.confirmation(for: timeBound, now: start)?.early == true,
            "changing the default does not move an existing wait")
        check(
            status.confirmationNotice([timeBound], now: start)?.contains("默认等待结束前过期") == true,
            "warn when local wait is longer than validity")
        check(
            status.confirmationNotice([timeBound], now: expires.addingTimeInterval(-50))?.contains("即将过期")
                == true,
            "last two minutes")
        check(
            status.confirmationNotice([timeBound], now: expires)?.contains("已过期") == true,
            "expired at the exact deadline")
        check(
            status.state.scanInterval(for: consent, now: expires.addingTimeInterval(-123)) == 3,
            "scan at reminder threshold")
        check(
            status.state.scanInterval(for: consent, now: expires.addingTimeInterval(-2)) == 2,
            "scan at expiry")
        var shortWait = RelayState(minutes: 1)
        _ = shortWait.process(consent, now: start)
        check(
            shortWait.confirmation(for: timeBound, now: start)?.early == false,
            "do not warn about a shorter default wait")
        check(
            shortWait.process(consent, now: start.addingTimeInterval(60)).eligible.isEmpty,
            "local deadline is not approval")
        var late = RelayState()
        check(late.process(consent, now: expires).alerts.count == 1, "no burst when first seen expired")
        check(late.process(consent, now: deadline).alerts.isEmpty, "no repeated expiry after default wait")
        for (offset, expected) in [(1, 0), (479, 0), (480, 1), (481, 0), (600, 1), (610, 0), (3600, 0)] {
            let result = status.state.process(consent, now: start.addingTimeInterval(Double(offset)))
            check(result.eligible.isEmpty && result.alerts.count == expected, "expiry stage at \(offset)s")
            status.state = try JSONDecoder().decode(RelayState.self, from: JSONEncoder().encode(status.state))
        }
        status.state.dismiss(timeBound)
        check(!status.menuBadge.warning && status.decisions.isEmpty, "hidden reminders do not warn or log")
        sql("queue_1.sqlite", "INSERT INTO queued_items VALUES('\(uuid)');")
        check(reader.recheck(timeBound, at: start).sessions.isEmpty, "queued user input clears the alert")
        sql("queue_1.sqlite", "DELETE FROM queued_items;")
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','chat','reply','userMessage','{}',32,1800000001000,1800000001000,32);
            """)
        check(latest().evidence?.expiresAt == nil, "manual answer cancels expiry")
        let replacementQuestion = try chat(["text": "是否继续？"])
        status.snapshot = Snapshot(sessions: [replacementQuestion])
        _ = status.state.process(status.snapshot, now: deadline)
        check(!status.menuBadge.warning && !status.state.seen.contains(timeBound.event), "clear expired event")
        check(
            status.state.nearExpiry?.isEmpty != false && status.state.overdue.isEmpty,
            "clear all reminder stages")
        // Confirmation wording alone does not turn a presentation choice into an authorization.
        let routineQuestions = [
            "是否同意采用方案 A 的展示方式？", "是否允许我继续分析已有日志？",
            "是否同意采用推荐的报告格式？", "是否同意将结果输出成表格？",
        ]
        for title in routineQuestions {
            let plain = try chat(["text": title])
            check(plain.phase == .question && answer(plain) == "继续", "routine confirmation: \(title)")
            let option = try card(["甲", "乙（推荐）"], title: title)
            check(option.phase == .choice && answer(option) == "选择第 2 项", "recommendation: \(title)")
            let choice = try card(["甲", "乙"], title: title)
            var plan = countdown(choice)
            check(plan.scheduledAutomatically.contains(choice.ticket), "schedule confirmed preference")
            check(answer(choice) == "选择第 1 项", "first available preference")
            check(
                !plan.process(Snapshot(sessions: [choice]), now: deadline).eligible.isEmpty
                    && plan.claim(choice, current: reader.recheck(choice, at: deadline), now: deadline),
                "eligible and verified at deadline")
            let dshPrompt = try readDSHCheck(startMS: 1_799_999_995_000, text: title)
            check(answer(dshPrompt) == "继续", "DSH routine confirmation: \(title)")
        }
        let regular = try card(["是", "否"], title: "是否同意使用方案 B 的显示格式？")
        check(answer(regular) == "选择第 1 项", "other format and scheme")
        let listed = try chat(["text": "是否同意采用推荐的报告格式？\n1. 表格\n2. 列表（推荐）"])
        check(answer(listed) == "选择第 2 项", "numbered presentation choices")
        check(answer(try chat(["text": "是否同意将结果输出为 JSON？"])) == "继续", "case-insensitive format")
        check(
            answer(try chat(["text": "是否同意采用推荐的报告格式？\n1. 上传并发布\n2. 本地"])) == nil,
            "check every listed option")
        try writeDSH(
            active: false, open: true,
            cards: [["title": routineQuestions[1], "options": ["继续（推荐）", "取消"]]])
        check(answer(reader.recheck(dsh, at: start).sessions[0]) == "选择第 1 项", "DSH active preference")
        var priorVersion = RelayState()
        priorVersion.automaticFrom = before
        priorVersion.chatFrom = before
        let afterUpgradePrompt = Snapshot(sessions: [regular])
        check(
            priorVersion.process(afterUpgradePrompt, now: deadline).eligible.isEmpty
                && priorVersion.scheduledAutomatically.isEmpty,
            "do not reclassify old reminders into instant replies")
        let gated = try chat(["text": "整理完成，等你的确认。确认后将按方案修改、检查、提交并推送。"])
        check(
            gated.phase == .approval && gated.evidence?.reason.contains("推送") == true
                && answer(gated) == nil, "explain conditional push instead of promising a reply")
        for unsafe in [
            "是否批准需要额外权限的操作？", "是否允许我继续分析已有日志并上传？",
            "是否同意采用方案 A 的展示方式？确认后推送。", "申请读取受限文件。\n是否允许我继续分析已有日志？",
            "是否允许我继续分析其他用户的日志？", "是否同意将结果输出成表格并发送？",
        ] {
            check(answer(try chat(["text": unsafe])) == nil, "not a standalone preference")
            check(answer(try card(["是（推荐）", "否"], title: unsafe)) == nil, "no implicit permission")
        }
        check(
            answer(try card(["上传并推送（推荐）", "否"], title: routineQuestions[0])) == nil,
            "check option content even when the title is routine")
        let flagged = try chat(
            [
                "questions": [
                    [
                        "title": routineQuestions[2], "options": ["是", "否"],
                        "requiresApproval": true,
                    ]
                ]
            ], open: true)
        check(answer(flagged) == nil, "explicit approval metadata takes precedence over a routine title")
        let reclassified = try card(["是", "否"], title: routineQuestions[3])
        var reclassifiedPlan = countdown(reclassified)
        _ = try card(["是", "否"], title: "是否批准需要额外权限的操作？")
        check(
            !reclassifiedPlan.claim(
                reclassified, current: reader.recheck(reclassified, at: deadline), now: deadline),
            "stop when a preference turns into a privilege request")
        let preferred = try card(["第一项", "private-option（推荐）"])
        var preferences = countdown(preferred)
        check(
            preferences.scheduledAutomatically.contains(preferred.ticket), "structured choice must schedule")
        let original = Snapshot(sessions: [preferred])
        check(
            preferences.process(original, now: deadline.addingTimeInterval(-1)).eligible.isEmpty, "not early")
        try storage.save(preferences)
        preferences = try storage.read()
        check(preferences.process(original, now: deadline).eligible.count == 1, "due after restart")
        let selected = Delivery(preferred, policy: preferences)!
        check(selected.reply == "选择第 2 项", "use a recommended option even when it is not first")
        check(selected.arguments.isEmpty, "a Codex card must never enqueue an ordinal for the next turn")
        check(selected.path.isEmpty && !selected.run().succeeded, "structured input cannot launch a CLI")
        check(
            preferred.evidence?.desktop?.choice == 1 && preferred.evidence?.desktop?.item == "ask",
            "bind the selected radio to the original message")
        var legacyCard = preferences
        legacyCard.desktopFrom = nil
        legacyCard.autoTickets = [preferred.id + "/" + preferred.turn]
        legacyCard.seen = []
        check(
            legacyCard.process(original, now: deadline).eligible.isEmpty
                && legacyCard.scheduledAutomatically.isEmpty,
            "do not replay pre-upgrade card countdowns")
        var activeCard = preferences
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','chat','independent','commandExecution',
                '{"status":"completed"}',32,1800000003000,1800000004000,32);
            """)
        check(
            activeCard.claim(preferred, current: reader.recheck(preferred, at: deadline), now: deadline),
            "unrelated background command cannot cancel an identical card")
        sql(historyFile, "DELETE FROM thread_items WHERE turn_id='chat' AND item_id='independent';")
        let audit = Decision(preferred, delivery: selected, deadline: deadline, now: deadline)
        sql(
            "queue_1.sqlite",
            """
            ALTER TABLE queued_items ADD COLUMN created_at_ms INTEGER;
            ALTER TABLE queued_items ADD COLUMN payload_json TEXT;
            """)
        let auditStorage = Storage(
            file: folder.appendingPathComponent("Library/Application Support/Agent Relay/state.json"))
        try auditStorage.save(preferences)
        var attempted = audit
        attempted.finishedAt = deadline.addingTimeInterval(1)
        try auditStorage.journal.append(attempted)
        func receiptFound() throws -> Bool {
            try DesktopChecks.audit(home: folder, suffix: String(uuid.suffix(6)), report: false)
        }
        check(try !receiptFound(), "no delivery until the matching question has an answer")
        let desktopText = exact.replacingOccurrences(of: "ask-2", with: "ask").replacingOccurrences(
            of: "布局", with: "选择一种布局？"
        )
        .replacingOccurrences(of: "列表", with: "private-option（推荐）")
        let content = String(
            decoding: try JSONSerialization.data(withJSONObject: ["content": [["text": desktopText]]]),
            as: UTF8.self)
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','chat','answer','userMessage','\(content)',
              32,1800003601000,1800003601000,32);
            """)
        check(try receiptFound(), "correct question and turn, timely receipt")
        sql(
            "queue_1.sqlite",
            """
            INSERT INTO queued_items VALUES('\(uuid)',1800003600000,'{"UserInput":{"content":[{"text":"选择第 2 项"}]}}');
            """)
        check(try !receiptFound(), "a duplicate still queued fails the audit")
        sql("queue_1.sqlite", "DELETE FROM queued_items;")
        sql(
            historyFile,
            "UPDATE thread_items SET created_at_ms=1800004600000 WHERE turn_id='chat' AND item_id='answer';")
        check(try !receiptFound(), "much later manual answer is not evidence of timely delivery")
        sql(
            historyFile,
            """
            UPDATE thread_items SET created_at_ms=1800003601000 WHERE turn_id='chat' AND item_id='answer';
            INSERT INTO thread_turns VALUES('\(uuid)','extra','inProgress',1800003610,NULL,NULL,40);
            INSERT INTO thread_items VALUES('\(uuid)','extra','extra-text','userMessage',
                '{"content":[{"text":"选择第 2 项"}]}',40,1800003610000,1800003610000,40);
            """)
        check(try !receiptFound(), "same plain text in the next turn fails the audit")
        sql(
            historyFile,
            """
            DELETE FROM thread_turns WHERE turn_id='extra';
            DELETE FROM thread_items WHERE turn_id='extra' OR (turn_id='chat' AND item_id='answer');
            """)
        let stateText = try String(contentsOf: storage.file, encoding: .utf8)
        let decisionText = String(decoding: try JSONEncoder().encode(audit), as: UTF8.self)
        check(
            !stateText.contains("private-option") && !decisionText.contains("private-option")
                && audit.action == selected.reply, "log only the ordinal, not the arbitrary label")
        var sent = preferences
        let checked = reader.recheck(preferred, at: deadline)
        check(sent.claim(preferred, current: checked, now: deadline), "claim after exact structured recheck")
        check(!sent.claim(preferred, current: checked, now: deadline), "no second choice for the same turn")
        check(!Signal.distinctInput(selected.reply), "our own choice cannot start a feedback loop")
        var upgradeChat = RelayState()
        upgradeChat.automaticFrom = before
        _ = upgradeChat.process(original, now: deadline)
        check(upgradeChat.scheduledAutomatically.isEmpty, "do not adopt questions predating this feature")
        sql("queue_1.sqlite", "INSERT INTO queued_items(thread_id) VALUES('\(uuid)');")
        var withInput = preferences
        let queuedChoice = reader.recheck(preferred, at: deadline)
        check(
            !withInput.claim(preferred, current: queuedChoice, now: deadline),
            "queued answer wins over a choice")
        sql("queue_1.sqlite", "DELETE FROM queued_items;")
        let changedOptions = try card(["新选项", "private-option（推荐）"])
        check(
            changedOptions.ticket == preferred.ticket && changedOptions.event != preferred.event,
            "changing an option requires a fresh preflight but cannot send twice for one item")
        var afterRestart = try JSONDecoder().decode(RelayState.self, from: JSONEncoder().encode(sent))
        _ = afterRestart.process(Snapshot(sessions: [changedOptions]), now: deadline)
        check(afterRestart.scheduledAutomatically.isEmpty, "do not replay an answered card after restart")
        let independentQuestion = try chat(
            ["questions": [["title": "同一轮的下一道题？", "options": ["一", "二"]]]],
            open: true, item: "separate")
        check(independentQuestion.ticket != preferred.ticket, "deduplicate by question instead of whole turn")
        let another = Snapshot(sessions: [independentQuestion])
        _ = sent.process(another, now: start)
        check(
            sent.process(another, now: deadline).eligible.map(\.ticket) == [independentQuestion.ticket],
            "another question in the same turn can be answered")
        _ = try card(["新选项", "private-option（推荐）"])
        check(
            changedOptions.event != preferred.event
                && !preferences.claim(
                    preferred, current: reader.recheck(preferred, at: deadline), now: deadline),
            "even when the ordinal matches, a replacement question cannot inherit a delivery")
        check(answer(try card(["甲", "乙"])) == "选择第 1 项", "first if no preference")
        check(answer(try card(["甲（不推荐）", "乙 [Default]"])) == "选择第 2 项", "default tag")
        check(
            answer(try card(["A (not recommended)", "B (recommended)"])) == "选择第 2 项",
            "negated recommendation should not win")
        check(answer(try card(["A", "B【默认推荐】"])) == "选择第 2 项", "combined default tag")
        check(
            answer(try card([["label": "A"], ["label": "B", "isRecommended": true]])) == "选择第 2 项",
            "structured recommendation flag")
        check(
            answer(try card([["label": "A", "disabled": true], ["label": "B"]])) == "选择第 2 项",
            "skip unavailable choices without renumbering")
        let tagged = try chat(["questions": [["title": "选择主题", "defaultIndex": 1, "options": ["X", "Y"]]]])
        check(answer(tagged) == "选择第 2 项", "question default index")
        let group: [[String: Any]] = [
            ["title": "旧问题", "status": "answered", "options": ["A"]],
            ["title": "配色", "options": ["A", "B (Recommended)"]],
            ["title": "还有什么要求？", "options": NSNull()],
        ]
        let batched = try chat(["questions": group], open: true)
        check(
            countdown(batched).scheduledAutomatically.isEmpty
                && Delivery(batched, policy: countdown(batched))?.arguments.isEmpty == true,
            "simultaneous mixed input is never silently downgraded to a CLI message")
        let multipleCard = try chat(
            ["questions": [["title": "选择多个", "options": ["一", "二"], "multiSelect": true]]], open: true)
        check(
            countdown(multipleCard).scheduledAutomatically.isEmpty, "multiple selection requires manual input"
        )
        let duplicate = try card(["相同", "相同"])
        check(countdown(duplicate).scheduledAutomatically.isEmpty, "ambiguous labels require manual input")
        check(answer(batched) == "第 2 题：选择第 2 项；第 3 题：继续", "preserve numbering of unresolved questions")
        check(!Signal.distinctInput(answer(batched)), "multi-question delivery is also an automatic input")
        check(
            answer(try chat(["questions": [["title": "需要补充什么？"]]], open: true)) == "继续",
            "free-form structured question")
        for (text, expected) in [
            ("方案 A 还是方案 B？", "选择第 1 项"), ("方案 A 还是方案 B（推荐）？", "选择第 2 项"),
            ("请选择：\n1. 经典\n2. 紧凑（默认）", "选择第 2 项"),
            ("请选择：\n- 方案甲\n- 方案乙【推荐】", "选择第 2 项"),
            ("选项 1、选项 2（推荐）？", "选择第 2 项"),
            ("用窄版或宽版（默认）？", "选择第 2 项"),
            ("Which layout?\nA. Compact\nB. Wide (Recommended)", "选择第 2 项"),
            ("需要你提供进一步信息。", "继续"), ("第一阶段已经完成。是否继续？", "继续"),
        ] {
            let row = try chat(["text": text])
            check(answer(row) == expected, "text reply: \(text)")
        }
        check(answer(try chat(["text": "还需要哪些信息？"], open: true)) == nil, "unfinished text is not input")
        check(answer(try chat(["text": "已完成，不需要你操作。"])) == nil, "negative statement")
        check(answer(try chat(["text": "为什么会延迟？\n已经定位并完成验证。"])) == nil, "answered heading")
        check(
            answer(try chat(["text": "为什么会延迟？\n1. 网络不稳定\n2. 多次重试"])) == nil,
            "an explanation with a question heading is not an invitation to choose")
        check(
            answer(try chat(["text": "请选择显示方式：\n1. 大图\n2. 列表（推荐）\n\n注：已按你的偏好设置完毕。"])) == nil,
            "do not revive a previous choice from a completed explanation")
        check(
            answer(try chat(["text": "下面是对比：\n1. 速度\n2. 质量\n还要补充什么？"])) == "继续",
            "do not select from a list of facts followed by a different question")
        check(
            answer(try chat(["text": "是否继续？", "questions": [["title": "问题", "status": "expired"]]])) == nil,
            "no fallback for expired cards")
        check(
            answer(try card(["Allow", "Deny"], title: "Run this command?")) == nil,
            "English permission labels")
        check(answer(try card(["允许", "拒绝"], title: "是否运行该命令？")) == nil, "Chinese permission labels")
        check(answer(try chat(["questions": [["title": "输入", "isSecret": true]]])) == nil, "hidden fields")
        check(
            answer(
                try chat(["questions": [["title": "选择方式", "options": ["A", "B"], "requiresApproval": true]]]))
                == nil,
            "explicit approval flag on a neutral question")
        check(
            answer(try chat(["questions": [["title": "版式", "options": ["A", "B"]], ["title": "请输入密码"]]]))
                == nil,
            "a sensitive question cannot receive a batch reply")
        check(
            answer(try card(["可用", "不可用"], title: "是否同意在外部系统提交需确认的写操作？")) == nil,
            "explicit authorization is not a regular multiple choice question")
        check(answer(try card(["同意", "取消"], title: "是否允许我执行命令？")) == nil, "permission is not a preference")
        check(answer(try card(["同意授权", "拒绝"], title: "请选择")) == nil, "permission in labels")
        check(answer(try card(["X", "Y"], title: "请输入一次性验证码")) == nil, "sensitive input")
        check(answer(try card([["label": "A", "disabled": true]])) == nil, "no available option")
        check(
            answer(try chat(["questions": [["title": "?", "options": "bad"]]])) == nil, "unknown option shape"
        )
        let withdrawn = try chat(["questions": [["title": "?", "status": "cancelled"]]])
        check(answer(withdrawn) == nil, "withdrawn question")
        check(
            answer(try chat(["questions": [["title": "?", "status": "skipped"]]])) == nil, "skipped question")
        check(
            answer(try chat(["questions": [["title": "?", "pending": false]]])) == nil, "inactive question")
        check(
            answer(try chat(["questions": [["title": "?", "answered": true]]])) == nil, "resolved question")
        let needsAnswer = try card(["一", "二"])
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','chat','reply','userMessage','{}',32,1800000001000,1800000001000,32);
            """)
        check(answer(latest()) == nil, "human answer supersedes automatic reply")
        var beforeManual = countdown(needsAnswer)
        check(
            !beforeManual.claim(
                needsAnswer, current: reader.recheck(needsAnswer, at: deadline), now: deadline),
            "manual response during preflight")
        _ = try card(["一", "二"])
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','chat','native','mcpToolCall',
              '{"status":"pendingApproval"}',32,1800000001000,NULL,32);
            """)
        check(
            latest().phase == .pendingApproval && answer(latest()) == nil, "native approval wins over choice")
        check(answer(waiting!) == nil, "DSH native approval never queues a response")
        let dshText = try readDSHCheck(startMS: 1_799_999_995_000, text: "方案 A 还是方案 B（推荐）？")
        check(answer(dshText) == "选择第 2 项", "DSH completed choice")
        let dshBusy = try readDSHCheck(startMS: 1_799_999_995_000, text: "你有什么偏好？", busy: true)
        check(answer(dshBusy) == nil, "do not nudge a busy DSH turn")
        let dshQuestions: [[String: Any]] = [["id": "same", "title": "版式？", "options": ["A", "B（推荐）"]]]
        try writeDSH(active: false, open: true, cards: dshQuestions)
        let dshChoice = reader.recheck(dsh, at: start).sessions[0]
        check(answer(dshChoice) == "选择第 2 项", "active DSH choice")
        try writeDSH(active: false, open: true, cards: dshQuestions, queued: true)
        var dshTimer = countdown(dshChoice)
        check(
            !dshTimer.claim(dshChoice, current: reader.recheck(dsh, at: deadline), now: deadline),
            "DSH queued input cancels the automatic answer")
        try writeDSH(
            active: false, open: true, cards: [["id": "same", "title": "版式？", "options": ["A", "B"]]])
        check(
            reader.recheck(dsh, at: start).sessions[0].event != dshChoice.event, "DSH hashes the options too")
        try writeDSH(active: false, open: true)
        check(answer(reader.recheck(dsh, at: deadline).sessions[0]) == "继续", "idle DSH turn")
        _ = try chat(["text": "正在整理结果"], open: true)
        let idle = reader.recheck(codex, at: deadline).sessions[0]
        check(idle.phase == .stalled && answer(idle) == "继续", "stalled Codex without active work")
        sql(
            historyFile,
            """
            INSERT INTO thread_items VALUES('\(uuid)','chat','work','commandExecution',
              '{"status":"inProgress"}',32,1800000001000,NULL,32);
            """)
        check(
            answer(reader.recheck(codex, at: deadline).sessions[0]) == nil, "long command is not a stuck chat"
        )
        sql(historyFile, "UPDATE thread_items SET item_type='sleep' WHERE item_id='work';")
        check(answer(reader.recheck(codex, at: deadline).sessions[0]) == nil, "do not interrupt sleep")
        sql(historyFile, "UPDATE thread_turns SET status='failed' WHERE turn_id='chat';")
        check(answer(reader.recheck(codex, at: deadline).sessions[0]) == nil, "do not resume failed turns")
        try FileManager.default.moveItem(at: project, to: folder.appendingPathComponent("renamed-original"))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        check(
            rules.reply(for: prompt) == nil
                && !rules.claim(prompt, current: projectSnapshot, now: deadline),
            "directory replacement invalidates the countdown")
        print("\(count) checks passed. Synthetic sessions only, no delivery.")
        if CommandLine.arguments.contains("--timer") {
            var timerState = RelayState()
            let now = Date()
            timerState.minutes = 1
            let timerRequest = projectPrompt(.latest, time: now)
            func timed(_ job: Session) -> Session {
                var evidence = job.evidence!
                evidence.askedAt = now
                return Session(
                    client: job.client, key: UUID().uuidString, turn: job.turn,
                    title: "test", phase: job.phase, changed: now, cwd: job.cwd, revision: job.revision,
                    evidence: evidence)
            }
            let timerChoice = timed(preferred)
            let timerText = timed(try chat(["text": "还有哪些要求？"]))
            var expiring = timed(timeBound)
            expiring.evidence?.confirmation = ConfirmationRequest(
                expiresAt: now.addingTimeInterval(60), reason: "fixture")
            let timerSnapshot = Snapshot(sessions: [
                timerRequest, timerChoice, timerText, timed(regular), timed(contextual), expiring,
            ])
            _ = timerState.process(Snapshot(), now: now.addingTimeInterval(-1))
            _ = timerState.process(timerSnapshot, now: now)
            try storage.save(timerState)
            timerState = try storage.read()
            var dispatches = [String]()
            var expiryAlerts = 0
            repeat {
                let time = Date()
                let updates = timerState.process(timerSnapshot, now: time)
                for job in updates.alerts where job.event == expiring.event {
                    check(time.timeIntervalSince(now) >= 60, "no duplicate or early expiry notification")
                    expiryAlerts += 1
                }
                for job in updates.eligible {
                    check(time.timeIntervalSince(now) >= 60, "no early delivery")
                    let payload = Delivery(job, policy: timerState)!.reply
                    if timerState.claim(job, current: timerSnapshot, now: time) { dispatches.append(payload) }
                }
                Thread.sleep(forTimeInterval: 0.25)
            } while Date().timeIntervalSince(now) < 61
            check(
                dispatches == [ProjectCheck.latest.reply, "选择第 2 项", "继续", "选择第 1 项", "同意"],
                "one eligible event per session after one minute")
            check(expiryAlerts == 1, "one expiry alert, no approval attempt")
            print(
                "Wall timer passed: 60 s, five handoffs and one separate expiry alert (no approval)"
            )
        }
    }
}
