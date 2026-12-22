import CryptoKit
import Darwin
import Foundation

struct PanelSize {
    let dimensions: CGSize
    init(availableHeight: CGFloat) {
        dimensions = CGSize(width: 432, height: min(816, max(360, availableHeight - 56)))
    }
}

enum PopupAnchor {
    // AppKit coordinates are global, with the menu bar along maxY. A secondary
    // display can report no reserved menu area while its menu bar is inactive.
    static func fallback(
        click: CGPoint, button: CGRect, screen: CGRect, visible: CGRect, barHeight: CGFloat
    ) -> CGRect? {
        let height = max(barHeight, button.height, screen.maxY - visible.maxY)
        guard click.x >= screen.minX, click.x < screen.maxX,
            click.y <= screen.maxY, click.y >= screen.maxY - height - 4,
            !button.insetBy(dx: -2, dy: -4).contains(click)
        else { return nil }
        let x = min(max(click.x, screen.minX + 1), screen.maxX - 1)
        return CGRect(x: x - 1, y: screen.maxY - height, width: 2, height: 2)
    }
}

struct PageLayout {
    static let pageSize = 6
    let pages: Int
    let index: Int
    let range: Range<Int>
    init(total: Int, requested: Int) {
        let count = Self.pageSize
        pages = max(1, (total + count - 1) / count)
        index = min(max(requested, 0), pages - 1)
        range = index * count..<min((index + 1) * count, total)
    }
}

enum Client: String, Codable, CaseIterable {
    case codex = "Codex"
    case dsh = "DSH"
}

enum Phase: String, Codable {
    case running = "进行中"
    case ready = "等待继续"
    case format = "格式选择"
    case projectCheck = "只读请求"
    case pendingApproval = "等待审批"
    case approval = "疑似需授权"
    case choice = "等待选择"
    case followUp = "待确认继续"
    case question = "待答复"
    case stalled = "长时间无更新"
    case failed = "运行出错"
    case stopped = "已中断"
    case done = "已完成"
    var needsAttention: Bool { self != .running && self != .done && self != .stopped }
    var usesPreset: Bool { self == .ready || self == .format || self == .projectCheck }
    var reply: String? {
        switch self {
        case .ready: return "继续"
        case .format: return "Markdown"
        default: return nil
        }
    }
}

// Only supply a fixed answer to a complete chat question.
// Never interpret command lines, option text, or a pending native permission request.
enum ProjectCheck: String, Codable, CaseIterable {
    case status = "git status"
    case diff = "git diff"
    case latest = "git log -1"

    var name: String {
        switch self {
        case .status: return "Git 状态"
        case .diff: return "未暂存差异"
        case .latest: return "最近一次提交"
        }
    }
    var reply: String { "同意仅执行 \(rawValue)。" }
    static func match(_ text: String) -> Self? {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard prompt.last == "?" || prompt.last == "？" else { return nil }
        let body = String(prompt.dropLast())
        for check in allCases {
            if ["可以查看\(check.name)吗", "是否允许我查看\(check.name)", "是否允许我查看当前项目的\(check.name)"].contains(body) {
                return check
            }
            for cmd in [check.rawValue, "\u{60}\(check.rawValue)\u{60}"] {
                if [
                    "是否允许我执行 \(cmd)", "可以执行 \(cmd) 吗", "是否允许执行 \(cmd)",
                    "May I run \(cmd)", "Can I run \(cmd)",
                ].contains(body) {
                    return check
                }
            }
        }
        return nil
    }
}

struct ProjectScope: Codable, Hashable {
    let client: Client
    let digest: String
    private static func canonical(_ input: String) -> String? {
        guard input.hasPrefix("/"), !input.utf8.contains(0),
            let resolved = realpath(input, nil)
        else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }
    init?(client: Client, directory: String) {
        let fm = FileManager.default
        guard let path = Self.canonical(directory), let home = Self.canonical(fm.homeDirectoryForCurrentUser.path),
            path != "/", path != home,
            let attributes = try? fm.attributesOfItem(atPath: path),
            attributes[.type] as? FileAttributeType == .typeDirectory,
            let device = attributes[.systemNumber] as? NSNumber,
            let inode = attributes[.systemFileNumber] as? NSNumber
        else { return nil }
        self.client = client
        let identifier = "\(device):\(inode):\(path)"
        digest = SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// Keep diagnostic metadata in memory only. Persistent keys never include the message or answer.
struct Evidence {
    var reason: String
    var askedAt: Date?
    var inputAt: Date?
    var questionCount = 0
    var laterTools = 0
    var superseded = false
    var requestKey: String?
    var check: ProjectCheck?
    var turnStart: Date?
    var chat: ChatReply?
    var desktop: DesktopQuestion?
    var confirmation: ConfirmationRequest?
    var expiresAt: Date? { confirmation?.expiresAt }

    mutating func identify(_ identity: String) {
        requestKey = SHA256.hash(data: Data(identity.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

struct Session: Identifiable {
    let client: Client
    let key: String
    let turn: String
    let title: String
    let phase: Phase
    let changed: Date
    let cwd: String
    let revision: String
    var hasDistinctInput = false
    var evidence: Evidence?
    var projectScope: ProjectScope? { ProjectScope(client: client, directory: cwd) }
    var id: String { client.rawValue + "/" + key }
    var hasCodexCard: Bool { client == .codex && (evidence?.questionCount ?? 0) > 0 && evidence?.chat != nil }
    var ticket: String {
        let base = id + "/" + turn
        guard client == .codex, let card = evidence?.desktop else { return base }
        let identity = "\(card.item)/\(card.index)"
        return base + "/card/"
            + SHA256.hash(data: Data(identity.utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
    }
    var legacyEvent: String { ticket + "/" + phase.rawValue }
    var event: String {
        guard let key = evidence?.requestKey, evidence?.superseded != true else { return legacyEvent }
        if phase == .projectCheck, let check = evidence?.check {
            return legacyEvent + "/" + key + "/" + check.rawValue
        }
        return legacyEvent + "/" + key
    }
    var timerOrigin: Date {
        guard let evidence, !evidence.superseded else { return changed }
        return evidence.askedAt ?? changed
    }
}

// Never treat an automatic reply as a new independent user request.
enum Signal {
    static func distinctInput(_ text: String?) -> Bool {
        guard let text else { return false }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !value.isEmpty && value != "markdown" && !ChatReply.isGenerated(value)
            && !value.hasPrefix("<send_user_message_question_reply>")
            && !ProjectCheck.allCases.contains { $0.reply.lowercased() == value }
    }

    // Recognize the entire request, never a safe-looking prefix or a quoted example inside a proposal.
    static func isRoutineConfirmation(_ raw: String) -> Bool {
        guard raw.utf8.count <= 4096 else { return false }
        let lines = raw.split(whereSeparator: \.isNewline)
        guard let first = lines.first, isRoutineHeading(String(first)) else { return false }
        return lines.count == 1 || ChatReply.listedChoices(raw)?.count == lines.count - 1
    }

    static func isRoutineHeading(_ raw: String) -> Bool {
        guard raw.utf8.count <= 300 else { return false }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
        let prefixes = ["是否同意我", "是否同意", "是否允许我", "能否允许我", "请允许我", "请确认是否允许我"]
        guard let prefix = prefixes.first(where: text.hasPrefix) else { return false }
        let subject = String(text.dropFirst(prefix.count))
        let forms = [
            #"^(?:采用|使用|选用)(?:(?:方案[A-Za-z0-9一二三四五六七八九十]{1,3}|默认|推荐)的?)?(?:展示方式|显示方式|报告格式|显示格式|输出格式|配色|布局|排版)吗?[？?。]?$"#,
            #"^(?:将|把)?(?:结果|分析结果|报告|摘要)(?:输出|整理|展示|显示)(?:成|为)(?:表格|列表|图表|Markdown|JSON)吗?[？?。]?$"#,
            #"^(?:继续)?(?:分析|检查|对比|整理|汇总)(?:已有|现有|已提供|上述)的?(?:日志|日志片段|分析结果)吗?[？?。]?$"#,
        ]
        return forms.contains {
            subject.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    // Never treat a conditional external action as an invitation to just say "continue".
    static func confirmationAction(_ text: String) -> String? {
        guard let marker = text.range(of: "确认后", options: .backwards) else { return nil }
        let clause = text[marker.upperBound...].prefix { !"。！？!?\n".contains($0) }
        return ["推送", "发布", "部署", "删除", "提交"].first { clause.contains($0) }
    }

    // Match an actual request for consent, not descriptions of a permission, release or past commit.
    static func consentPhrase(_ text: String) -> String? {
        let value = text.lowercased()
        let phrases = [
            "是否同意", "是否批准", "是否允许我", "是否允许执行", "是否授权", "请你授权", "请授权",
            "请批准", "请审批", "需要你授权", "需要您授权", "请允许我", "能否允许我", "能否授权",
            "请确认是否允许", "请确认是否执行", "请确认是否删除", "请确认是否推送", "请确认是否发布",
            "确认后会发布", "确认后将发布", "需要你的授权", "需要你的批准", "等待你的批准", "等待你授权",
            "please approve", "please authorize", "do you approve", "do you authorize",
            "waiting for approval", "requesting permission to", "may i proceed with",
        ]
        guard let phrase = phrases.first(where: value.contains), !isRoutineConfirmation(text) else {
            return nil
        }
        return phrase
    }

    static func classify(_ text: String, hasQuestion: Bool = false) -> Phase {
        let msg = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hasQuestion && ProjectCheck.match(msg) != nil { return .projectCheck }
        let end = String(msg.suffix(400)).lowercased()
        let asks =
            hasQuestion || end.hasSuffix("?") || end.hasSuffix("？")
            || end.range(of: #"(?<!申)请确认"#, options: .regularExpression) != nil
            || [
                "请回复", "请授权", "确认后", "同意后", "需要你", "需要您", "等你", "等待你的",
                "回复「继续", "请点击", "请选择", "请补充", "请提供", "请告诉我", "请填写",
                "please choose", "please select", "please provide", "need your input",
                "please confirm", "waiting for approval", "waiting for your",
            ].contains { end.contains($0) }
            || ChatReply.listedChoices(end) != nil || ChatReply.contextualPhrase(msg) != nil
        if consentPhrase(end) != nil || confirmationAction(end) != nil { return .approval }
        if hasQuestion || isRoutineConfirmation(msg) { return .question }
        // Preserve the original standalone replies before considering general questions.
        let formats = [
            "输出格式用 markdown 还是 json？", "markdown 还是 json？", "markdown or json?",
            "输出格式选 markdown 还是 json？", "你希望用 markdown 还是 json？",
        ]
        if formats.contains(msg.lowercased()) { return .format }
        // Only a complete, standalone continuation question qualifies. Never match a suffix of a proposal.
        let prompt = msg.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " ？?。.!！"))
        let plain = [
            "继续", "继续吗", "是否继续", "需要继续吗", "需要我继续吗", "要继续吗", "要我继续吗",
            "是否要继续", "是否需要我继续", "是否继续执行", "是否继续当前任务", "是否继续上次的任务",
            "要不要继续", "还要继续吗", "回复「继续」即可", "请回复「继续」", "请回复“继续”",
            "continue", "shall i continue", "should i continue", "would you like me to continue",
        ]
        if plain.contains(prompt) && (asks || prompt == "回复「继续」即可") { return .ready }
        if asks && ["是否继续", "要我继续吗", "要不要继续", "should i continue"].contains(where: end.contains) {
            return .followUp
        }
        return asks ? .question : .done
    }

    static func uuid(_ value: String) -> Bool {
        UUID(uuidString: value) != nil && value.utf8.count == 36
    }
}

struct ReadSample {
    let client: Client
    let failure: ReadFailure?
    let at: Date
}

struct Snapshot {
    var sessions = [Session]()
    var issues = [Client: ReadFailure]()
    var counts = [Client: Int]()
    var reads = [ReadSample]()
    var verifiedAt = [Client: Date]()

    // Cache is memory-only and never participates in scheduling or preflight.
    func forDisplay(previous: Snapshot, now: Date) -> Snapshot {
        var view = self
        for client in Client.allCases {
            if issues[client] != nil {
                view.sessions.removeAll { $0.client == client }
                view.sessions += previous.sessions.filter { $0.client == client }
                view.verifiedAt[client] = previous.verifiedAt[client]
            } else {
                view.verifiedAt[client] = reads.last { $0.client == client }?.at ?? now
            }
        }
        return view
    }
}

struct MenuBadge {
    let count: Int
    let paused: Bool
    let warnings: [String]
    let confirmation: String?
    var warning: Bool { !warnings.isEmpty || confirmation != nil }
    var headline: String {
        if paused { return "已暂停" }
        if !warnings.isEmpty { return "有异常" }
        return confirmation == nil ? "本机监控中" : "有确认提醒"
    }
    var symbol: String {
        if warning { return "exclamationmark.triangle.fill" }
        if paused { return "pause.circle" }
        return count > 0 ? "timer.circle.fill" : "timer"
    }
    var title: String { paused || count == 0 ? "" : " \(count)" }
    var tooltip: String {
        let normal = paused ? "已暂停" : "\(count) 个待处理会话"
        return (["Agent Relay · " + normal] + warnings + [confirmation].compactMap { $0 }).joined(
            separator: "\n")
    }
}

struct RelayState: Codable {
    var minutes = 60
    var paused = false
    var notify = false
    // Keep only opaque identifiers, timestamps and action outcomes on disk.
    var spent = Set<String>()
    var deadlines = [String: Date]()
    var seen = Set<String>()
    var overdue = Set<String>()
    var hidden = Set<String>()
    // Optional for v1.0 state migration. Baseline excludes questions already open on first launch.
    var automaticFrom: Date?
    var automaticEnabled: Bool?
    var autoTickets: Set<String>?
    var defaultUsed: Set<String>?
    // The first scan with global Git replies must not pick up pre-upgrade requests.
    var checksFrom: Date?
    // Newly supported chat replies must never adopt pre-upgrade questions or idle turns.
    var chatFrom: Date?
    // Keep existing chat plans but don't turn old authorization reminders into new replies.
    var routineFrom: Date?
    var desktopFrom: Date?
    var contextualFrom: Date?
    var nearExpiry: Set<String>?
    // Bind each countdown to the directory seen at scheduling, not to a permission list.
    var scheduledScopes: [String: ProjectScope]?
    var automatic: Bool { automaticEnabled ?? true }
    var scheduledAutomatically: Set<String> { autoTickets ?? [] }

    private func action(for s: Session) -> (reply: String, scope: ProjectScope?)? {
        guard automatic && !paused, s.evidence?.confirmation == nil else { return nil }
        if let reply = s.phase.reply { return (reply, nil) }
        if let info = s.evidence, let chat = info.chat,
            [.choice, .question, .followUp, .stalled].contains(s.phase),
            info.requestKey != nil, !info.superseded, info.inputAt == nil,
            let automaticFrom, let chatFrom, s.timerOrigin > max(automaticFrom, chatFrom)
        {
            if chat.routine, s.timerOrigin <= (routineFrom ?? .distantFuture) { return nil }
            if chat.contextual, s.timerOrigin <= (contextualFrom ?? .distantFuture) { return nil }
            return (chat.message, nil)
        }
        guard s.phase == .projectCheck, let info = s.evidence, let check = info.check,
            info.questionCount == 0, info.requestKey != nil, !info.superseded, info.inputAt == nil,
            let askedAt = info.askedAt, let automaticFrom, let checksFrom
        else { return nil }
        let since = max(automaticFrom, checksFrom)
        guard askedAt > since, s.client != .dsh || (info.turnStart ?? .distantPast) > since,
            let scope = s.projectScope
        else { return nil }
        if scheduledAutomatically.contains(s.ticket), scheduledScopes?[s.ticket] != scope { return nil }
        return (check.reply, scope)
    }
    func reply(for s: Session) -> String? {
        action(for: s)?.reply
    }
    mutating func setAutomatic(_ enabled: Bool, now: Date) {
        automaticEnabled = enabled
        automaticFrom = now
        if !enabled {
            autoTickets = []
            scheduledScopes = nil
        }
    }

    mutating func skip(_ s: Session) {
        guard autoTickets?.remove(s.ticket) != nil else { return }
        scheduledScopes?.removeValue(forKey: s.ticket)
        // Keep the event in seen so the next scan cannot restart this countdown.
        deadlines.removeValue(forKey: s.event)
        overdue.remove(s.event)
    }
    mutating func dismiss(_ s: Session) {
        skip(s)
        hidden.insert(s.event)
    }
    mutating func pause() {
        paused = true
        autoTickets = []
        scheduledScopes = nil
    }

    func scanInterval(for snapshot: Snapshot, now: Date) -> TimeInterval {
        // An unavailable source can still have a pending ticket. Do not treat it as idle.
        var interval: TimeInterval = scheduledAutomatically.isEmpty ? 60 : 15
        for s in snapshot.sessions where snapshot.issues[s.client] == nil && !hidden.contains(s.event) {
            if s.phase == .running {
                interval = min(interval, 20)
            } else if let window = confirmation(for: s, now: now) {
                interval = min(interval, 15)
                let next = window.soon ? window.remaining : window.remaining - ConfirmationWindow.lead
                if next > 0 { interval = min(interval, max(0.25, next)) }
            } else if s.phase.needsAttention && !spent.contains(s.ticket) {
                interval = min(interval, 15)
                if scheduledAutomatically.contains(s.ticket), let limit = deadlines[s.event] {
                    let remaining = limit.timeIntervalSince(now)
                    if remaining > 0 && remaining <= 60 {
                        interval = min(interval, 5, max(0.25, remaining))
                    }
                }
            }
        }
        return interval
    }

    struct Update {
        var eligible = [Session]()
        var alerts = [Session]()
    }
    mutating func process(_ snapshot: Snapshot, now: Date) -> Update {
        var result = Update()
        guard !paused else { return result }
        if automaticFrom == nil { automaticFrom = now }
        if checksFrom == nil { checksFrom = now }
        if chatFrom == nil { chatFrom = now }
        if routineFrom == nil { routineFrom = now }
        if desktopFrom == nil { desktopFrom = now }
        if contextualFrom == nil { contextualFrom = now }
        let rows = snapshot.sessions.filter { $0.phase != .stopped && snapshot.issues[$0.client] == nil }
        let events = Set(rows.map(\.event))
        // Carry over legacy automatic countdowns and opt-outs without scheduling old prompts on upgrade.
        for s in rows where s.event != s.legacyEvent {
            if hidden.remove(s.legacyEvent) != nil { hidden.insert(s.event) }
            if s.phase.usesPreset, seen.remove(s.legacyEvent) != nil {
                seen.insert(s.event)
                deadlines[s.event] = deadlines[s.legacyEvent]
                if overdue.remove(s.legacyEvent) != nil { overdue.insert(s.event) }
            }
        }
        // No rows from an unreadable source means "unknown", not "user took over".
        let unavailable = snapshot.issues.keys.map { $0.rawValue + "/" }
        func unavailableSource(_ key: String) -> Bool { unavailable.contains(where: key.hasPrefix) }
        let valid = rows.filter { s in
            scheduledAutomatically.contains(s.ticket) && seen.contains(s.event) && !hidden.contains(s.event)
                && deadlines[s.event] != nil && !spent.contains(s.ticket) && reply(for: s) != nil
        }
        let suspended = scheduledAutomatically.filter(unavailableSource)
        autoTickets?.formIntersection(suspended.union(valid.map(\.ticket)))
        let retained = scheduledAutomatically
        scheduledScopes = scheduledScopes?.filter { retained.contains($0.key) }
        func keep(_ key: String) -> Bool {
            events.contains(key) || unavailableSource(key)
        }
        deadlines = deadlines.filter { keep($0.key) }
        seen = seen.filter(keep)
        overdue = overdue.filter(keep)
        nearExpiry = nearExpiry?.filter(keep)
        hidden = hidden.filter(keep)
        for s in rows {
            guard s.phase.needsAttention, !hidden.contains(s.event) else { continue }
            let isNew = seen.insert(s.event).inserted
            if isNew {
                deadlines[s.event] = min(now, s.timerOrigin).addingTimeInterval(TimeInterval(minutes * 60))
                if let since = automaticFrom, s.timerOrigin > since, s.timerOrigin <= now,
                    !s.hasCodexCard || (s.evidence?.desktop != nil && s.timerOrigin > (desktopFrom ?? now)),
                    !spent.contains(s.ticket),
                    defaultUsed?.contains(s.id) != true || s.hasDistinctInput
                        || (s.hasCodexCard
                            && spent.contains(where: { $0.hasPrefix(s.id + "/" + s.turn + "/card/") })),
                    let action = action(for: s)
                {
                    if let scope = action.scope {
                        if scheduledScopes == nil { scheduledScopes = [:] }
                        scheduledScopes?[s.ticket] = scope
                    }
                    autoTickets = scheduledAutomatically.union([s.ticket])
                }
                result.alerts.append(s)
            }
            // External validity is independent of the local waiting period. Notify once per
            // transition, including across restarts, without scheduling a delivery.
            if let window = confirmation(for: s, now: now) {
                if window.expired {
                    if overdue.insert(s.event).inserted && !isNew { result.alerts.append(s) }
                } else if window.soon {
                    if nearExpiry == nil { nearExpiry = [] }
                    if nearExpiry?.insert(s.event).inserted == true && !isNew { result.alerts.append(s) }
                }
                continue
            }
            guard let limit = deadlines[s.event], now >= limit else { continue }
            if scheduledAutomatically.contains(s.ticket) && reply(for: s) != nil && !spent.contains(s.ticket) {
                result.eligible.append(s)
            } else if !spent.contains(s.ticket) && overdue.insert(s.event).inserted
                && !result.alerts.contains(where: { $0.id == s.id })
            {
                result.alerts.append(s)
            }
        }
        return result
    }
    // This mutation must be durably saved BEFORE invoking the client. No automatic retries.
    mutating func claim(_ s: Session, current: Snapshot, now: Date) -> Bool {
        // No attempt has been made: keep the original ticket and scope for a fresh read.
        guard current.issues[s.client] == nil else { return false }
        defer { scheduledScopes?.removeValue(forKey: s.ticket) }
        guard automatic, !paused, scheduledAutomatically.contains(s.ticket), !spent.contains(s.ticket),
            !hidden.contains(s.event),
            let limit = deadlines[s.event], now >= limit,
            let answer = reply(for: s), let live = current.sessions.first(where: { $0.id == s.id }),
            reply(for: live) == answer,
            live.event == s.event, live.cwd == s.cwd, live.hasDistinctInput == s.hasDistinctInput,
            s.hasCodexCard
                ? (s.evidence?.desktop != nil && s.evidence?.desktop == live.evidence?.desktop
                    && live.title == s.title)
                : (live.revision == s.revision && live.changed == s.changed)
        else {
            autoTickets?.remove(s.ticket)
            return false
        }
        autoTickets?.remove(s.ticket)
        // Never chain a second generated turn merely because the agent repeated its question.
        defaultUsed = (defaultUsed ?? []).union([s.id])
        spent.insert(s.ticket)
        return true
    }
}

struct Storage {
    let file: URL
    var diagnostics: DiagnosticLog {
        DiagnosticLog(file: file.deletingLastPathComponent().appendingPathComponent("diagnostics.jsonl"))
    }
    var journal: DecisionLog {
        DecisionLog(file: file.deletingLastPathComponent().appendingPathComponent("decisions.jsonl"))
    }
    func read() throws -> RelayState {
        if !FileManager.default.fileExists(atPath: file.path) { return RelayState() }
        let data = try JSONDecoder().decode(RelayState.self, from: Data(contentsOf: file))
        guard (1...1440).contains(data.minutes) else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }
    func save(_ state: RelayState) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

// Log transitions, not every poll. No paths, SQL, titles, session IDs or exception messages.
struct DiagnosticLog {
    struct Entry: Codable {
        let at: Date
        let client: Client
        let event: String
        let issue: ReadFailure
    }
    let file: URL
    private var active = [Client: ReadFailure]()
    private var pending = [Entry]()

    init(file: URL) { self.file = file }

    mutating func record(_ samples: [ReadSample]) throws {
        for sample in samples {
            let old = active[sample.client]
            guard sample.failure != old, let issue = sample.failure ?? old else { continue }
            pending.append(
                Entry(
                    at: sample.at, client: sample.client,
                    event: sample.failure == nil ? "recovered" : "failed", issue: issue))
            active[sample.client] = sample.failure
        }
        // Retry the diagnostics write even when a later scan is healthy. Stay bounded on a full disk.
        if pending.count > 32 { pending.removeFirst(pending.count - 32) }
        while let entry = pending.first {
            try appendPrivateRecord(entry, to: file)
            pending.removeFirst()
        }
    }
}

// Only an actual delivery attempt belongs in history. User input and passive observations stay out.
struct Decision: Codable, Identifiable {
    let id: UUID
    let client: Client
    let session: String
    let turn: String
    let action: String
    let reason: String
    let trigger: String
    let deadline: Date
    let at: Date
    var result: String?
    var finishedAt: Date?

    init(_ s: Session, delivery: Delivery, deadline: Date, now: Date) {
        id = UUID()
        client = s.client
        session = s.key
        turn = s.turn
        action = delivery.reply
        reason = s.phase.rawValue
        trigger = s.hasCodexCard ? "桌面单选" : "默认到时"
        self.deadline = deadline
        at = now
    }
}

struct DecisionLog {
    let file: URL
    func recent(limit: Int = 60) throws -> [Decision] {
        guard limit > 0, FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var recent = [Decision]()
        var ids = Set<UUID>()
        // Read newest entries first. A completion supersedes its intent; retain incomplete
        // attempts with an explicit unknown result if the app exited during delivery.
        var end = data.endIndex
        while end > data.startIndex, recent.count < limit {
            let from = data[..<end].lastIndex(of: 10).map { $0 + 1 } ?? data.startIndex
            if from < end, let item = try? decoder.decode(Decision.self, from: data[from..<end]),
                ids.insert(item.id).inserted
            {
                recent.append(item)
            }
            if from == data.startIndex { break }
            end = from - 1
        }
        return recent
    }
    func append(_ decision: Decision) throws {
        try appendPrivateRecord(decision, to: file)
    }
}

private func appendPrivateRecord(_ record: some Encodable, to file: URL) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    var bytes = try encoder.encode(record)
    bytes.append(10)
    let fd = Darwin.open(file.path, O_APPEND | O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? stream.close() }
    guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    try stream.write(contentsOf: bytes)
    try stream.synchronize()
}
