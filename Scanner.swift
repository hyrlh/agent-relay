import Foundation
import SQLite3

private typealias Object = [String: Any]
private let fm = FileManager.default

// Query only the latest turn and only the fields needed by the local monitor.
private final class DB {
    enum Issue: Error { case read }
    private var db: OpaquePointer?
    init(_ file: URL) throws {
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw Issue.read }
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

    func scan(at now: Date = Date()) -> Snapshot {
        var result = Snapshot()
        let since = now.addingTimeInterval(-days * 86400)
        for client in Client.allCases {
            do {
                let list =
                    try client == .codex ? readCodex(since: since, now: now) : readDSH(since: since, now: now)
                result.counts[client] = list.count
                result.sessions += list
            } catch {
                result.issues[client] = "无法验证本地会话，已停用该来源的续跑"
            }
        }
        return result
    }

    private func readCodex(since: Date, now: Date) throws -> [Session] {
        let state = try DB(codex.appendingPathComponent("state_5.sqlite"))
        let hist = try DB(codex.appendingPathComponent("thread_history_1.sqlite"))
        let queue = try DB(codex.appendingPathComponent("queue_1.sqlite"))
        let hasParent = try state.rows("PRAGMA table_info(threads)").contains {
            $0[1] == "attached_thread_parent_id"
        }
        let parentColumn = hasParent ? "attached_thread_parent_id" : "NULL"
        let list = try state.rows(
            """
            SELECT id,cwd,name,\(parentColumn) FROM threads
            WHERE archived=0 AND thread_source='user' AND updated_at>=? ORDER BY updated_at DESC LIMIT 100
            """, [String(Int(since.timeIntervalSince1970))])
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
            switch t[1] {
            case "completed", "inProgress":
                phase = t[1] == "completed" ? .done : .running
                if phase == .running && now.timeIntervalSince(stamp) >= 600 && last?[1] != "sleep" {
                    phase = .stalled
                }
                if !t[4].isEmpty,
                    let row = try hist.rows(
                        """
                        SELECT json_extract(item_json,'$.text'), json_array_length(item_json,'$.questions')
                        FROM thread_items WHERE thread_id=? AND turn_id=? AND item_id=? AND item_type='agentMessage'
                        """, args + [t[4]]
                    ).first
                {
                    let signal = Signal.classify(row[0], hasQuestion: (Int(row[1]) ?? 0) > 0)
                    if signal != .done {
                        phase = signal.actionable && (t[1] != "completed" || t[3].isEmpty) ? .question : signal
                    }
                }
            case "failed": phase = .failed
            default: phase = .question
            }
            if phase.canArm,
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
                    revision: t[4] + "/" + (last?[4] ?? "") + "/" + t[3], hasDistinctInput: distinctInput))
        }
        return result
    }

    private func readDSH(since: Date, now: Date) throws -> [Session] {
        let keys: Set<URLResourceKey> = [
            .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ]
        let files = try fm.contentsOfDirectory(at: dsh, includingPropertiesForKeys: Array(keys))
        var result = [Session]()
        for file in files where file.pathExtension == "json" {
            let id = file.deletingPathExtension().lastPathComponent
            guard id.hasPrefix("session-"), Signal.uuid(String(id.dropFirst(8))) else { continue }
            let values = try file.resourceValues(forKeys: keys)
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
        let questions = (val("userQuestions")["questions"] as? Object)?["active"] as? [Any]
        let response = last["response"] as? String ?? ""
        let phase: Phase
        if !Set(approval.keys).isDisjoint(with: ["pending", "pendingRequest", "pendingApproval", "request"]) {
            phase = .approval
        } else if let questions, !questions.isEmpty {
            phase = .question
        } else if (approval["turnOpen"] as? Bool) == true || bound["openTurnStartSeq"] is Int {
            phase = now.timeIntervalSince(date) >= 600 ? .stalled : .running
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
        }
        let name = (rows["title"] as? Object)?["val"] as? String ?? ""
        return Session(
            client: .dsh, key: id, turn: String(seq), title: displayName(name, cwd: cwd),
            phase: phase, changed: date, cwd: cwd, revision: String(date.timeIntervalSince1970),
            hasDistinctInput: Signal.distinctInput(last["prompt"] as? String))
    }

    private func displayName(_ title: String, cwd: String) -> String {
        let fallback = URL(fileURLWithPath: cwd).lastPathComponent
        let value = title.isEmpty ? fallback : title
        return value.replacingOccurrences(
            of: "(?i)(?:https?://|sk-|token|bearer|password|secret|api[_-]?key)\\S*.*",
            with: "…", options: .regularExpression)
    }
}
