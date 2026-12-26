import Foundation

private typealias Object = [String: Any]
private typealias DSHQuestion = (offset: Int, element: Any)

private struct DSHContext {
    let rows: Object
    let last: Object
    let approval: Object
    let bound: Object
    let questions: [Any]?
    let response: String
    let unanswered: [DSHQuestion]
    let active: [Any]
    let queues: [String: [Any]]?
    let claim: [String: [Any]]?
    let clearInbox: Bool
    let idle: Bool
    let date: Date
    let now: Date
}

struct Reader {
    var home = FileManager.default.homeDirectoryForCurrentUser
    // Only the explicitly scoped, isolated acceptance run can read an agent-created test thread.
    var acceptanceThread: String? = nil
    var acceptanceFilter: (@Sendable (Session) -> Bool)? = nil
    var codex: URL { home.appendingPathComponent(".codex") }
    var dsh: URL { home.appendingPathComponent(".dsh/storages/session_projcache/sessions") }
    let days: Double = 3

    func scan(at now: Date? = nil, knownIssues: Set<Client> = []) -> Snapshot {
        if let key = acceptanceThread {
            let only = Session(
                client: .codex, key: key, turn: "", title: "", phase: .running, changed: Date(), cwd: "",
                revision: "")
            let snapshot = recheck(only, at: now)
            // A test monitor must never fall back to a live account scan or the ordinary CLI.
            var scoped = snapshot
            scoped.sessions = scoped.sessions.filter {
                $0.key == key && $0.evidence?.desktop != nil && acceptanceFilter?($0) == true
            }
            return scoped
        }
        return read(target: nil, at: now, knownIssues: knownIssues)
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
                    let store: Store = client == .dsh ? .dsh : .state
                    result.issues[client] = (error as? ReadFailure) ?? ReadFailure.from(store, error)
                }
                result.reads.append(ReadSample(client: client, failure: result.issues[client], at: Date()))
            }
            pending = pending.filter { result.issues[$0] != nil && !knownIssues.contains($0) }
            if pending.isEmpty { break }
        }
        return result
    }

    private func readCodex(since: Date, now: Date, key: String?) throws -> [Session] {
        if let key, !Signal.uuid(key) { return [] }
        let state = try DB(.state, in: codex)
        let hist = try DB(.history, in: codex)
        let queue = try DB(.queue, in: codex)
        // Read the queue once from one database snapshot instead of issuing one query per thread.
        let queuedThreads = Set(
            try queue.rows("SELECT DISTINCT thread_id FROM queued_items").compactMap { $0.first })
        let hasParent = try state.rows("PRAGMA table_info(threads)").contains {
            $0[1] == "attached_thread_parent_id"
        }
        let parentColumn = hasParent ? "attached_thread_parent_id" : "NULL"
        let filter = key == nil ? "ORDER BY updated_at DESC LIMIT 100" : "AND id=? LIMIT 1"
        let source = key != nil && key == acceptanceThread ? "agent_created_thread" : "user"
        var arguments = [String(Int(since.timeIntervalSince1970))]
        if let key { arguments.append(key) }
        let list = try state.rows(
            """
            SELECT id,cwd,name,\(parentColumn) FROM threads
            WHERE archived=0 AND thread_source='\(source)' AND updated_at>=? \(filter)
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
                if phase == .stalled, evidence == nil,
                    try hist.rows(
                        """
                        SELECT 1 FROM thread_items WHERE thread_id=? AND turn_id=? AND completed_at_ms IS NULL
                        AND item_type IN ('commandExecution','fileChange','mcpToolCall','dynamicToolCall','webSearch','sleep')
                        LIMIT 1
                        """, args
                    ).isEmpty
                {
                    evidence = Evidence(reason: "超过 10 分钟未更新，未检测到执行中的工具。", askedAt: stamp, chat: .resume)
                    evidence?.identify(t[0] + "/" + (last?[0] ?? "") + "/" + String(activity))
                }
            case "failed": phase = .failed
            default: phase = .question
            }
            let canReply = phase.usesPreset || evidence?.chat != nil
            if canReply || phase == .running || evidence?.confirmation != nil,
                queuedThreads.contains(s[0])
            {
                // Never send a second message when the user or a client has queued work.
                continue
            }
            var distinctInput = false
            if canReply {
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
        // An offline snapshot must still describe the same checkpoint at the end of all queries.
        try state.validate()
        try hist.validate()
        try queue.validate()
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
                SELECT item_id,created_at_ms,json_extract(item_json,'$.message') FROM thread_items
                WHERE thread_id=? AND turn_id=? AND completed_at_ms IS NULL
                AND item_type IN ('commandExecution','fileChange','mcpToolCall')
                AND json_extract(item_json,'$.status') IN ('waitingOnApproval','waitingForApproval','pendingApproval')
                ORDER BY rollout_ordinal DESC LIMIT 1
                """, args
            ).first
        {
            var info = Evidence(reason: "工具明确报告正在等待审批。", askedAt: timestamp(pending[1], now: now))
            info.confirmation = ConfirmationRequest.detect([pending[2]], askedAt: info.askedAt ?? now)
            info.identify(pending[0] + (info.expiresAt == nil ? "" : "/" + pending[2]))
            return (.pendingApproval, info)
        }
        guard
            let row = try hist.rows(
                """
                SELECT item_id,rollout_ordinal,created_at_ms,completed_at_ms,
                       json_extract(item_json,'$.text'),json_extract(item_json,'$.questions'),
                       json_extract(item_json,'$.requiresApproval') OR json_extract(item_json,'$.requiresConfirmation'),
                       json_extract(item_json,'$.isSecret') OR json_extract(item_json,'$.sensitive')
                FROM thread_items WHERE thread_id=? AND turn_id=? AND item_type='agentMessage'
                AND (item_id=? OR json_extract(item_json,'$.phase')='final_answer'
                     OR json_array_length(item_json,'$.questions')>0)
                ORDER BY rollout_ordinal DESC LIMIT 1
                """, args + [finalID]
            ).first
        else { return nil }
        let all = (try? JSONSerialization.jsonObject(with: Data(row[5].utf8))) as? [Any] ?? []
        let pending = all.enumerated().filter { !settled($0.element) }
        let questions = pending.map(\.element)
        guard all.isEmpty || !questions.isEmpty else {
            return (fallback, Evidence(reason: "结构化问题已结束或撤销。", superseded: true))
        }
        let titles = questions.compactMap { ($0 as? Object)?["title"] as? String }
        let hasOptions = questions.contains { (($0 as? Object)?["options"] as? [Any])?.isEmpty == false }
        let prompts = questions.isEmpty ? [String(row[4].suffix(400))] : titles
        let askedAt = timestamp(row[3], now: now) ?? timestamp(row[2], now: now)
        let confirmation = ConfirmationRequest.detect(
            [row[4]] + questionTexts(questions), askedAt: askedAt ?? now)
        var phase: Phase
        var reason: String
        var chat: ChatReply?
        let check =
            questions.isEmpty && completed && row[0] == finalID && (row[5].isEmpty || row[5] == "[]")
            ? ProjectCheck.match(row[4]) : nil
        if let confirmation {
            phase = .approval
            reason = confirmation.reason
        } else if row[6] == "1" {
            phase = .approval
            reason = "消息明确标记了审批或确认要求。"
        } else if row[7] == "1" {
            phase = .question
            reason = "消息标记为敏感输入，仅提醒。"
        } else if let check {
            phase = .projectCheck
            reason = "完整匹配单项 Git 只读请求「\(check.rawValue)」。"
        } else if let action = prompts.compactMap(Signal.confirmationAction).first {
            phase = .approval
            reason = "提问中「确认后」涉及「\(action)」，需在原会话确认。"
        } else if let phrase = prompts.compactMap(Signal.consentPhrase).first {
            phase = .approval
            reason = (questions.isEmpty ? "正文" : "问题标题") + "含请求用语「\(phrase)」，尚未核实系统审批。"
        } else if !questions.isEmpty {
            chat = ChatReply.structured(pending, context: row[4])
            phase = hasOptions || chat?.hasChoice == true ? .choice : .question
            reason = phase == .choice ? "结构化问题带有可选项。" : "结构化问题需要填写答案。"
            if chat == nil { reason += "包含需人工核对的内容或未识别的选项，仅提醒。" }
        } else {
            phase = Signal.classify(row[4])
            guard phase != .done else { return nil }
            if completed, row[0] == finalID, row[5].isEmpty || row[5] == "[]" {
                if phase == .question || phase == .followUp {
                    chat = ChatReply.text(row[4])
                    if chat?.hasChoice == true { phase = .choice }
                }
            } else if phase.usesPreset {
                phase = .question
            }
            switch phase {
            case .ready, .format: reason = "末轮已结束，整条消息匹配预设短问句。"
            case .choice: reason = "末轮文字中有可选项。"
            default: reason = chat == nil ? "无法确认是可代答的普通提问，仅提醒。" : "末轮文字正在等待答复。"
            }
        }
        if chat?.routine == true { reason = "完整匹配展示偏好或已有资料分析，不是权限审批。" }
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
            chat = nil
        }
        var info = Evidence(
            reason: reason, askedAt: askedAt,
            inputAt: timestamp(later[1], now: now), questionCount: questions.count,
            laterTools: Int(later[2]) ?? 0, superseded: superseded, check: superseded ? nil : check,
            chat: chat, confirmation: superseded ? nil : confirmation)
        if !questions.isEmpty, let chat {
            info.desktop = DesktopQuestion(item: row[0], ordinal: row[1], pending: pending, reply: chat)
            if info.desktop == nil {
                info.reason = "这张卡片不是可唯一定位的普通单选题；不发送排队文字。"
            }
        }
        info.identify(
            row[0] + "/" + row[1] + "/" + row[5] + (chat == nil && confirmation == nil ? "" : "/" + row[4]))
        return (phase, info)
    }

    private func questionTexts(_ questions: [Any]) -> [String] {
        questions.flatMap { raw -> [String] in
            guard let item = raw as? Object else { return [] }
            return ["title", "question", "prompt", "description", "message"].compactMap { item[$0] as? String }
        }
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
            "expired", "skipped", "rejected", "superseded", "closed",
        ].contains(state)
            || (obj["resolved"] as? Bool) == true || (obj["answered"] as? Bool) == true
            || (obj["pending"] as? Bool) == false
    }

    private func pendingValue(_ raw: Any) -> Bool {
        if settled(raw) || raw is NSNull { return false }
        if let flag = raw as? Bool { return flag }
        if let items = raw as? [Any] { return items.contains(where: pendingValue) }
        if let obj = raw as? Object { return !obj.isEmpty }
        if let text = raw as? String {
            return !["", "none", "false", "null", "resolved", "cancelled"].contains(text.lowercased())
        }
        return false
    }

    private func dshEvidence(_ requests: [Any], reason: String, now: Date, context: String = "") -> Evidence {
        let objects = requests.compactMap { $0 as? Object }
        let times = objects.compactMap { item -> Date? in
            guard let ms = (item["createdAtMs"] ?? item["startedAtMs"] ?? item["createdAt"]) as? NSNumber,
                ms.doubleValue >= 1_000_000_000_000
            else { return nil }
            return timestamp(ms.stringValue, now: now)
        }
        var info = Evidence(reason: reason, askedAt: times.min(), questionCount: requests.count)
        if let confirmation = ConfirmationRequest.detect(
            [context] + questionTexts(requests), askedAt: info.askedAt ?? now)
        {
            info.reason = confirmation.reason
            info.confirmation = confirmation
        }
        if let data = try? JSONSerialization.data(withJSONObject: requests, options: .sortedKeys) {
            info.identify(String(decoding: data, as: UTF8.self) + (info.expiresAt == nil ? "" : context))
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
            files = try FileManager.default.contentsOfDirectory(at: dsh, includingPropertiesForKeys: Array(keys))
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
        guard dshValue(rows, "subagent")["identity"] == nil,
            let last = (dshValue(rows, "turnOutline")["turns"] as? [Object])?.last,
            let seq = last["seq"] as? Int
        else { return nil }
        guard let classified = classifyDSH(rows: rows, last: last, date: date, now: now) else { return nil }
        let name = (rows["title"] as? Object)?["val"] as? String ?? ""
        return Session(
            client: .dsh, key: id, turn: String(seq), title: displayName(name, cwd: cwd), phase: classified.phase,
            changed: date, cwd: cwd, revision: String(date.timeIntervalSince1970),
            hasDistinctInput: Signal.distinctInput(last["prompt"] as? String), evidence: classified.evidence)
    }

    private func classifyDSH(
        rows: Object, last: Object, date: Date, now: Date
    ) -> (phase: Phase, evidence: Evidence?)? {
        let context = makeDSHContext(rows: rows, last: last, date: date, now: now)
        if let boundary = context.bound["lastStepBoundary"] as? Object,
            let kind = boundary["kind"] as? String,
            ["interrupted", "cancelled", "canceled", "aborted"].contains(kind),
            (context.approval["turnOpen"] as? Bool) != true,
            !(context.bound["openTurnStartSeq"] is Int)
        {
            return nil
        }
        let result: (phase: Phase, evidence: Evidence?)
        if let pending = dshPendingApproval(context) {
            result = pending
        } else if !context.active.isEmpty {
            result = dshActiveQuestion(context)
        } else if context.questions?.isEmpty != false,
            let confirmation = dshConfirmation(context)
        {
            result = confirmation
        } else {
            result = dshTurnState(context)
        }
        if result.evidence?.confirmation != nil,
            context.queues?.values.contains(where: { !$0.isEmpty }) == true
                || context.claim?.values.contains(where: { !$0.isEmpty }) == true
        {
            return nil
        }
        return result
    }

    private func makeDSHContext(rows: Object, last: Object, date: Date, now: Date) -> DSHContext {
        let approval = dshValue(rows, "approvalState")
        let bound = dshValue(rows, "turnBoundary")
        let questionState = dshValue(rows, "userQuestions")["questions"] as? Object
        let questions = questionState?["active"] as? [Any]
        let response = last["response"] as? String ?? ""
        let unanswered = (questions ?? []).enumerated().filter { pendingValue($0.element) }
        let active = unanswered.map(\.element)
        let inbox = dshValue(rows, "inbox")
        let queues = inbox["queues"] as? [String: [Any]]
        let claim = inbox["claim"] as? [String: [Any]]
        let clearInbox =
            queues?.values.allSatisfy({ $0.isEmpty }) == true
            && claim?.values.allSatisfy({ $0.isEmpty }) == true
        let idle =
            clearInbox && (dshValue(rows, "sessionStats")["pendingCalls"] as? Object)?.isEmpty == true
            && (dshValue(rows, "actionCards")["pendingStatus"] as? Object)?.isEmpty == true
            && dshValue(rows, "goal")["current"] is NSNull
        return DSHContext(
            rows: rows, last: last, approval: approval, bound: bound, questions: questions, response: response,
            unanswered: unanswered, active: active, queues: queues, claim: claim, clearInbox: clearInbox,
            idle: idle, date: date, now: now)
    }

    private func dshPendingApproval(_ context: DSHContext) -> (phase: Phase, evidence: Evidence?)? {
        guard let key = ["pendingRequest", "pendingApproval", "request", "pending"].first(where: {
            context.approval[$0].map(pendingValue) == true
        }), let pending = context.approval[key] else { return nil }
        let evidence = dshEvidence(
            pending as? [Any] ?? [pending], reason: "DSH 审批状态中存在未处理请求。", now: context.now)
        return (.pendingApproval, evidence)
    }

    private func dshActiveQuestion(_ context: DSHContext) -> (phase: Phase, evidence: Evidence?) {
        let hasOptions = context.active.contains { (($0 as? Object)?["options"] as? [Any])?.isEmpty == false }
        var phase: Phase = hasOptions ? .choice : .question
        var evidence = dshEvidence(
            context.active,
            reason: hasOptions ? "DSH 有待选择的选项。" : "DSH 有待答复的问题。",
            now: context.now,
            context: context.response)
        if evidence.confirmation != nil {
            phase = .approval
        } else if context.clearInbox {
            evidence.chat = ChatReply.structured(context.unanswered, context: context.response)
        }
        if evidence.chat?.hasChoice == true { phase = .choice }
        if evidence.chat == nil {
            evidence.reason += context.clearInbox ? "需人工核对，仅提醒。" : "未确认输入队列为空，仅提醒。"
        }
        return (phase, evidence)
    }

    private func dshConfirmation(_ context: DSHContext) -> (phase: Phase, evidence: Evidence?)? {
        guard let confirmation = ConfirmationRequest.detect([context.response], askedAt: context.date) else {
            return nil
        }
        var evidence = Evidence(reason: confirmation.reason, askedAt: context.date, confirmation: confirmation)
        evidence.identify(context.response)
        return (.approval, evidence)
    }

    private func dshTurnState(_ context: DSHContext) -> (phase: Phase, evidence: Evidence?) {
        if (context.approval["turnOpen"] as? Bool) == true || context.bound["openTurnStartSeq"] is Int {
            let phase: Phase = context.now.timeIntervalSince(context.date) >= 600 ? .stalled : .running
            guard phase == .stalled, context.idle, context.questions?.isEmpty == true else {
                return (phase, nil)
            }
            var evidence = Evidence(
                reason: "超过 10 分钟未更新，未检测到待执行操作。", askedAt: context.date, chat: .resume)
            evidence.identify(String(context.date.timeIntervalSince1970))
            return (phase, evidence)
        }
        if context.questions?.isEmpty == false {
            return (.done, Evidence(reason: "问题已结束或撤销。", superseded: true))
        }
        return dshCompletedTurn(context)
    }

    private func dshCompletedTurn(_ context: DSHContext) -> (phase: Phase, evidence: Evidence?) {
        let signal = Signal.classify(context.response)
        let certain = dshTurnIsCertain(context)
        let phase = signal.usesPreset && !certain ? .question : signal
        guard phase.needsAttention else { return (phase, nil) }
        let check = phase == .projectCheck ? ProjectCheck.match(context.response) : nil
        return dshCompletedEvidence(context, phase: phase, certain: certain, check: check)
    }

    private func dshTurnIsCertain(_ context: DSHContext) -> Bool {
        (context.approval["turnOpen"] as? Bool) == false && context.questions?.isEmpty == true
            && (context.bound["lastStepBoundary"] as? Object)?["kind"] as? String == "end"
            && context.bound["lastTurn"] as? Int == context.last["turn"] as? Int
            && context.idle
    }

    private func dshCompletedEvidence(
        _ context: DSHContext, phase: Phase, certain: Bool, check: ProjectCheck?
    ) -> (phase: Phase, evidence: Evidence?) {
        let reason = dshPromptReason(context, check: check)
        var evidence: Evidence
        var adjustedPhase = phase
        if let check {
            // The cache timestamp alone cannot distinguish an old turn being re-indexed.
            let ms = dshValue(context.rows, "sessionListMetadata")["lastPromptAt"] as? NSNumber
            if let ms, ms.doubleValue >= 1_000_000_000_000,
                let started = timestamp(ms.stringValue, now: context.now), started <= context.date
            {
                evidence = Evidence(reason: reason, askedAt: context.date, check: check, turnStart: started)
            } else {
                evidence = Evidence(reason: "缺少可靠的轮次时间，仅提醒。")
            }
        } else {
            evidence = Evidence(reason: reason)
            if certain, phase == .question || phase == .followUp {
                evidence.chat = ChatReply.text(context.response)
                if evidence.chat?.hasChoice == true { adjustedPhase = .choice }
            }
        }
        evidence.identify(context.response)
        return (adjustedPhase, evidence)
    }

    private func dshPromptReason(_ context: DSHContext, check: ProjectCheck?) -> String {
        check.map { "DSH 单项 Git 只读请求「\($0.rawValue)」。" }
            ?? Signal.confirmationAction(String(context.response.suffix(400))).map {
                "DSH 提问中「确认后」涉及「\($0)」，需在原会话确认。"
            }
            ?? Signal.consentPhrase(String(context.response.suffix(400))).map {
                "DSH 摘要含请求用语「\($0)」，尚未核实系统审批。"
            } ?? "根据 DSH 最近一轮的回复摘要判断。"
    }

    private func dshValue(_ rows: Object, _ key: String) -> Object {
        (rows[key] as? Object)?["val"] as? Object ?? [:]
    }

    private func displayName(_ title: String, cwd: String) -> String {
        let fallback = URL(fileURLWithPath: cwd).lastPathComponent
        let value = title.isEmpty ? fallback : title
        return value.replacingOccurrences(
            of: "(?i)(?:https?://|sk-|token|bearer|password|secret|api[_-]?key)\\S*.*",
            with: "…", options: .regularExpression)
    }
}
