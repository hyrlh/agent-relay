import Foundation
import SQLite3

private typealias Object = [String: Any]
private let fm = FileManager.default

// Query only the latest turn and only the fields needed by the local monitor.
private final class DB {
    enum Issue: Error { case read }
    private var db: OpaquePointer?
    init(_ file: URL) throws {
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw Issue.read
        }
        sqlite3_busy_timeout(db, 400)
    }
    deinit { sqlite3_close(db) }

    func rows(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw Issue.read }
        for (n, a) in args.enumerated() {
            guard
                sqlite3_bind_text(st, Int32(n + 1), a, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    == SQLITE_OK
            else { throw Issue.read }
        }
        var result = [[String]]()
        while true {
            switch sqlite3_step(st) {
            case SQLITE_ROW:
                result.append(
                    (0..<sqlite3_column_count(st)).map { index in
                        sqlite3_column_text(st, index).map { String(cString: $0) } ?? ""
                    })
            case SQLITE_DONE: return result
            default: throw Issue.read
            }
        }
    }
}

struct Reader {
    var home = fm.homeDirectoryForCurrentUser
    var codex: URL { home.appendingPathComponent(".codex") }
    var dsh: URL { home.appendingPathComponent(".dsh/storages/session_projcache/sessions") }
    let days: Double = 3

    func scan(at now: Date? = nil, knownIssues: Set<Client> = []) -> Snapshot {
        read(target: nil, at: now, knownIssues: knownIssues)
    }

    func recheck(_ session: Session, at now: Date? = nil) -> Snapshot {
        read(target: session, at: now, knownIssues: [])
    }

    // Called on the scanner's utility worker or from the stand-alone --scan command.
    // Retry only failed reads, never deliveries. Persistent failures get one probe per normal scan.
    private func read(target: Session?, at date: Date?, knownIssues: Set<Client>) -> Snapshot {
        var result = Snapshot()
        var pending = target.map { [$0.client] } ?? Client.allCases
        for attempt in 1...3 {
            if attempt > 1 { Thread.sleep(forTimeInterval: 2) }
            let now = date ?? Date()
            let since = now.addingTimeInterval(-days * 86400)
            for client in pending {
                do {
                    let list: [Session]
                    switch client {
                    case .codex: list = try readCodex(since: since, now: now, key: target?.key)
                    case .dsh: list = try readDSH(since: since, now: now, key: target?.key)
                    }
                    result.issues[client] = nil
                    result.counts[client] = list.count
                    result.sessions += list
                } catch {
                    result.issues[client] =
                        target == nil
                        ? "连续读取失败，已暂缓该来源的代发，将自动重试"
                        : "会话复查连续失败，已暂缓本次代发"
                }
            }
            pending = pending.filter { result.issues[$0] != nil && !knownIssues.contains($0) }
            if pending.isEmpty { break }
        }
        return result
    }

    private func readCodex(since: Date, now: Date, key: String?) throws -> [Session] {
        if let key, !Signal.uuid(key) { return [] }
        let state = try DB(codex.appendingPathComponent("state_5.sqlite"))
        let hist = try DB(codex.appendingPathComponent("thread_history_1.sqlite"))
        let queue = try DB(codex.appendingPathComponent("queue_1.sqlite"))
        let hasParent = try state.rows("PRAGMA table_info(threads)").contains {
            $0[1] == "attached_thread_parent_id"
        }
        let parentColumn = hasParent ? "attached_thread_parent_id" : "NULL"
        let filter = key == nil ? "ORDER BY updated_at DESC LIMIT 100" : "AND id=? LIMIT 1"
        var arguments = [String(Int(since.timeIntervalSince1970))]
        if let key { arguments.append(key) }
        let list = try state.rows(
            """
            SELECT id,cwd,name,\(parentColumn) FROM threads
            WHERE archived=0 AND thread_source='user' AND updated_at>=? \(filter)
            """, arguments)
        var result = [Session]()
        for s in list where Signal.uuid(s[0]) {
            guard
                let t = try hist.rows(
                    """
                    SELECT turn_id,status,started_at,completed_at,final_agent_item_id
                    FROM thread_turns WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1
                    """, [s[0]]
                ).first
            else { continue }
            // An attached view can mirror an earlier parent turn even after the parent moved on.
            // Names and working directories alone do not identify a duplicate.
            if t[1] == "interrupted" { continue }
            if Signal.uuid(s[3]), s[3] != s[0], !t[0].isEmpty,
                try !hist.rows(
                    "SELECT 1 FROM thread_turns WHERE thread_id=? AND turn_id=? LIMIT 1",
                    [s[3], t[0]]
                ).isEmpty
            {
                continue
            }
            let args = [s[0], t[0]]
            guard let started = Double(t[2]) else { continue }
            let last = try hist.rows(
                """
                SELECT item_id,item_type,created_at_ms,completed_at_ms,updated_at_ordinal
                FROM thread_items WHERE thread_id=? AND turn_id=? ORDER BY rollout_ordinal DESC LIMIT 1
                """, args
            ).first
            let activity = max(started, (Double(last?[3] ?? "") ?? Double(last?[2] ?? "") ?? 0) / 1000)
            let stamp = Date(timeIntervalSince1970: Double(t[3]) ?? activity)
            guard stamp >= since else { continue }
            var phase: Phase
            var evidence: Evidence?
            switch t[1] {
            case "completed", "inProgress":
                phase = t[1] == "completed" ? .done : .running
                if phase == .running && now.timeIntervalSince(stamp) >= 600 && last?[1] != "sleep" {
                    phase = .stalled
                }
                if let status = try codexPrompt(
                    hist, args: args, finalID: t[4],
                    completed: t[1] == "completed" && !t[3].isEmpty, fallback: phase, now: now)
                {
                    phase = status.0
                    evidence = status.1
                }
            case "failed": phase = .failed
            default: phase = .question
            }
            if phase.actionable || phase == .running,
                !(try queue.rows("SELECT 1 FROM queued_items WHERE thread_id=? LIMIT 1", [s[0]])).isEmpty
            {
                // Never send a second message when the user or a client has queued work.
                continue
            }
            var distinctInput = false
            if phase.actionable {
                let input = try hist.rows(
                    """
                    SELECT json_extract(item_json,'$.content[0].text') FROM thread_items
                    WHERE thread_id=? AND turn_id=? AND item_type='userMessage'
                    ORDER BY rollout_ordinal DESC LIMIT 1
                    """, args
                ).first?.first
                distinctInput = Signal.distinctInput(input)
            }
            result.append(
                Session(
                    client: .codex, key: s[0], turn: t[0],
                    title: displayName(s[2], cwd: s[1]), phase: phase, changed: stamp, cwd: s[1],
                    revision: t[4] + "/" + (last?[4] ?? "") + "/" + t[3], hasDistinctInput: distinctInput,
                    evidence: evidence))
        }
        return result
    }

    // A turn may contain several questions and follow-up user messages. The turn's
    // final_agent_item_id can still point at an older question while work continues.
    private func codexPrompt(
        _ hist: DB, args: [String], finalID: String, completed: Bool,
        fallback: Phase, now: Date
    ) throws -> (Phase, Evidence)? {
        if !completed,
            let pending = try hist.rows(
                """
                SELECT item_id,created_at_ms FROM thread_items
                WHERE thread_id=? AND turn_id=? AND completed_at_ms IS NULL
                AND item_type IN ('commandExecution','fileChange','mcpToolCall')
                AND json_extract(item_json,'$.status') IN ('waitingOnApproval','waitingForApproval','pendingApproval')
                ORDER BY rollout_ordinal DESC LIMIT 1
                """, args
            ).first
        {
            var info = Evidence(reason: "工具明确报告正在等待审批。", askedAt: timestamp(pending[1], now: now))
            info.identify(pending[0])
            return (.pendingApproval, info)
        }
        guard
            let row = try hist.rows(
                """
                SELECT item_id,rollout_ordinal,created_at_ms,completed_at_ms,
                       json_extract(item_json,'$.text'),json_extract(item_json,'$.questions')
                FROM thread_items WHERE thread_id=? AND turn_id=? AND item_type='agentMessage'
                AND (item_id=? OR json_extract(item_json,'$.phase')='final_answer'
                     OR json_array_length(item_json,'$.questions')>0)
                ORDER BY rollout_ordinal DESC LIMIT 1
                """, args + [finalID]
            ).first
        else { return nil }
        let all = (try? JSONSerialization.jsonObject(with: Data(row[5].utf8))) as? [Any] ?? []
        let questions = all.filter { !settled($0) }
        guard all.isEmpty || !questions.isEmpty else {
            return (fallback, Evidence(reason: "结构化问题已结束或撤销。", superseded: true))
        }
        let titles = questions.compactMap { ($0 as? Object)?["title"] as? String }
        let hasOptions = questions.contains { (($0 as? Object)?["options"] as? [Any])?.isEmpty == false }
        let phrase =
            questions.isEmpty
            ? Signal.consentPhrase(String(row[4].suffix(400)))
            : titles.compactMap(Signal.consentPhrase).first
        var phase: Phase
        var reason: String
        let check =
            questions.isEmpty && completed && row[0] == finalID && (row[5].isEmpty || row[5] == "[]")
            ? ProjectCheck.match(row[4]) : nil
        if let check {
            phase = .projectCheck
            reason = "完整匹配单项 Git 只读请求「\(check.rawValue)」。"
        } else if let phrase {
            phase = .approval
            reason = (questions.isEmpty ? "正文" : "问题标题") + "含请求用语「\(phrase)」，尚未核实系统审批。"
        } else if !questions.isEmpty {
            phase = hasOptions ? .choice : .question
            reason = hasOptions ? "结构化问题带有可选项。" : "结构化问题需要填写答案。"
        } else {
            phase = Signal.classify(row[4])
            guard phase != .done else { return nil }
            if phase.actionable && (!completed || row[0] != finalID) { phase = .question }
            switch phase {
            case .ready, .format: reason = "末轮已结束，整条消息匹配预设短问句。"
            case .followUp: reason = "提问附带上下文，需核对后再继续。"
            default: reason = "检测到提问，未匹配可自动回复的独立短句。"
            }
        }
        guard
            let later = try hist.rows(
                """
                SELECT MAX(CASE WHEN item_type='userMessage' THEN rollout_ordinal END),
                       MAX(CASE WHEN item_type='userMessage' THEN created_at_ms END),
                       SUM(CASE WHEN item_type IN ('commandExecution','fileChange','mcpToolCall','dynamicToolCall','webSearch') THEN 1 ELSE 0 END)
                FROM thread_items WHERE thread_id=? AND turn_id=? AND rollout_ordinal>?
                """, args + [row[1]]
            ).first
        else { return nil }
        let superseded = !later[0].isEmpty
        if superseded {
            phase = fallback
            reason = "提问后已有用户输入，旧问题不再计时。"
        }
        var info = Evidence(
            reason: reason, askedAt: timestamp(row[3], now: now) ?? timestamp(row[2], now: now),
            inputAt: timestamp(later[1], now: now), questionCount: questions.count,
            laterTools: Int(later[2]) ?? 0, superseded: superseded, check: superseded ? nil : check)
        info.identify(row[0] + "/" + row[1] + "/" + row[5])
        return (phase, info)
    }

    private func timestamp(_ value: String, now: Date) -> Date? {
        guard let ms = Double(value), ms > 0, ms.isFinite else { return nil }
        let d = Date(timeIntervalSince1970: ms / 1000)
        return d <= now ? d : nil
    }

    private func settled(_ raw: Any) -> Bool {
        guard let obj = raw as? Object else { return false }
        let state = (obj["status"] as? String ?? "").lowercased()
        return [
            "resolved", "answered", "cancelled", "canceled", "dismissed", "completed", "approved", "denied",
            "expired",
        ].contains(state)
            || (obj["resolved"] as? Bool) == true || (obj["answered"] as? Bool) == true
    }

    private func pendingValue(_ raw: Any) -> Bool {
        if settled(raw) || raw is NSNull { return false }
        if let flag = raw as? Bool { return flag }
        if let items = raw as? [Any] { return items.contains(where: pendingValue) }
        if let obj = raw as? Object { return !obj.isEmpty && (obj["pending"] as? Bool) != false }
        if let text = raw as? String {
            return !["", "none", "false", "null", "resolved", "cancelled"].contains(text.lowercased())
        }
        return false
    }

    private func dshEvidence(_ requests: [Any], reason: String, now: Date) -> Evidence {
        let objects = requests.compactMap { $0 as? Object }
        let times = objects.compactMap { item -> Date? in
            guard let ms = (item["createdAtMs"] ?? item["startedAtMs"] ?? item["createdAt"]) as? NSNumber,
                ms.doubleValue >= 1_000_000_000_000
            else { return nil }
            return timestamp(ms.stringValue, now: now)
        }
        var info = Evidence(reason: reason, askedAt: times.min(), questionCount: requests.count)
        let identifiers = requests.map { item -> Any in
            guard let o = item as? Object else { return item }
            return o["id"] ?? o["requestId"] ?? o["questionId"] ?? o["title"] ?? item
        }
        if let data = try? JSONSerialization.data(withJSONObject: identifiers, options: .sortedKeys) {
            info.identify(String(decoding: data, as: UTF8.self))
        }
        return info
    }

    private func readDSH(since: Date, now: Date, key: String?) throws -> [Session] {
        let keys: Set<URLResourceKey> = [
            .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ]
        let files: [URL]
        if let key {
            guard key.hasPrefix("session-"), Signal.uuid(String(key.dropFirst(8))) else { return [] }
            files = [dsh.appendingPathComponent(key + ".json")]
        } else {
            files = try fm.contentsOfDirectory(at: dsh, includingPropertiesForKeys: Array(keys))
        }
        var result = [Session]()
        for file in files where file.pathExtension == "json" {
            let id = file.deletingPathExtension().lastPathComponent
            guard id.hasPrefix("session-"), Signal.uuid(String(id.dropFirst(8))) else { continue }
            let values: URLResourceValues
            do {
                values = try file.resourceValues(forKeys: keys)
            } catch let error as CocoaError
                where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
            {
                // A single removed session is not a failed source. Recheck the parent before treating it as gone.
                guard try dsh.checkResourceIsReachable() else { throw error }
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                let date = values.contentModificationDate, date >= since,
                (values.fileSize ?? 0) < 16_000_000
            else { continue }
            let data = try Data(contentsOf: file)
            guard let session = try parseDSH(id: id, data: data, date: date, now: now) else { continue }
            result.append(session)
        }
        return result
    }

    func parseDSH(id: String, data: Data, date: Date, now: Date) throws -> Session? {
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object,
            let record = root["record"] as? Object, let rows = record["rows"] as? Object,
            let meta = record["identity"] as? Object, let cwd = meta["cwd"] as? String
        else { return nil }
        func val(_ key: String) -> Object {
            (rows[key] as? Object)?["val"] as? Object ?? [:]
        }
        guard val("subagent")["identity"] == nil,
            let last = (val("turnOutline")["turns"] as? [Object])?.last,
            let seq = last["seq"] as? Int
        else { return nil }
        let approval = val("approvalState")
        let bound = val("turnBoundary")
        if let boundary = bound["lastStepBoundary"] as? Object,
            let kind = boundary["kind"] as? String,
            ["interrupted", "cancelled", "canceled", "aborted"].contains(kind),
            (approval["turnOpen"] as? Bool) != true, !(bound["openTurnStartSeq"] is Int)
        {
            return nil
        }
        let questionState = val("userQuestions")["questions"] as? Object
        let questions = questionState?["active"] as? [Any]
        let response = last["response"] as? String ?? ""
        let phase: Phase
        var evidence: Evidence?
        let active = (questions ?? []).filter(pendingValue)
        if let key = ["pendingRequest", "pendingApproval", "request", "pending"].first(where: {
            approval[$0].map(pendingValue) == true
        }), let pending = approval[key] {
            phase = .pendingApproval
            evidence = dshEvidence(pending as? [Any] ?? [pending], reason: "DSH 审批状态中存在未处理请求。", now: now)
        } else if !active.isEmpty {
            let hasOptions = active.contains { (($0 as? Object)?["options"] as? [Any])?.isEmpty == false }
            phase = hasOptions ? .choice : .question
            evidence = dshEvidence(active, reason: hasOptions ? "DSH 有待选择的选项。" : "DSH 有待答复的问题。", now: now)
        } else if (approval["turnOpen"] as? Bool) == true || bound["openTurnStartSeq"] is Int {
            phase = now.timeIntervalSince(date) >= 600 ? .stalled : .running
        } else if questions?.isEmpty == false {
            phase = .done
            evidence = Evidence(reason: "问题已结束或撤销。", superseded: true)
        } else {
            let signal = Signal.classify(response)
            let inbox = val("inbox")
            let queues = inbox["queues"] as? [String: [Any]]
            let claim = inbox["claim"] as? [String: [Any]]
            let certain =
                (approval["turnOpen"] as? Bool) == false && questions?.isEmpty == true
                && (bound["lastStepBoundary"] as? Object)?["kind"] as? String == "end"
                && bound["lastTurn"] as? Int == last["turn"] as? Int
                && queues?.values.allSatisfy({ $0.isEmpty }) == true
                && claim?.values.allSatisfy({ $0.isEmpty }) == true
                && (val("sessionStats")["pendingCalls"] as? Object)?.isEmpty == true
                && (val("actionCards")["pendingStatus"] as? Object)?.isEmpty == true
                && (val("goal")["current"] is NSNull)
            phase = signal.actionable && !certain ? .question : signal
            if phase.needsAttention {
                let check = phase == .projectCheck ? ProjectCheck.match(response) : nil
                let reason =
                    check.map { "DSH 单项 Git 只读请求「\($0.rawValue)」。" }
                    ?? Signal.consentPhrase(String(response.suffix(400))).map {
                        "DSH 摘要含请求用语「\($0)」，尚未核实系统审批。"
                    } ?? "根据 DSH 最近一轮的回复摘要判断。"
                if let check {
                    // The cache timestamp alone cannot distinguish an old turn being re-indexed.
                    let ms = val("sessionListMetadata")["lastPromptAt"] as? NSNumber
                    if let ms, ms.doubleValue >= 1_000_000_000_000,
                        let started = timestamp(ms.stringValue, now: now), started <= date
                    {
                        evidence = Evidence(reason: reason, askedAt: date, check: check, turnStart: started)
                    } else {
                        evidence = Evidence(reason: "缺少可靠的轮次时间，仅提醒。")
                    }
                } else {
                    evidence = Evidence(reason: reason)
                }
                evidence?.identify(response)
            }
        }
        let name = (rows["title"] as? Object)?["val"] as? String ?? ""
        return Session(
            client: .dsh, key: id, turn: String(seq), title: displayName(name, cwd: cwd),
            phase: phase, changed: date, cwd: cwd, revision: String(date.timeIntervalSince1970),
            hasDistinctInput: Signal.distinctInput(last["prompt"] as? String), evidence: evidence)
    }

    private func displayName(_ title: String, cwd: String) -> String {
        let fallback = URL(fileURLWithPath: cwd).lastPathComponent
        let value = title.isEmpty ? fallback : title
        return value.replacingOccurrences(
            of: "(?i)(?:https?://|sk-|token|bearer|password|secret|api[_-]?key)\\S*.*",
            with: "…", options: .regularExpression)
    }
}
