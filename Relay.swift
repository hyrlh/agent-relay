import Darwin
import Foundation

struct PanelSize {
    let dimensions: CGSize
    init(availableHeight: CGFloat) {
        dimensions = CGSize(width: 432, height: min(660, max(360, availableHeight - 56)))
    }
}

struct PageLayout {
    let count: Int
    let pages: Int
    let index: Int
    let range: Range<Int>
    init(height: CGFloat, total: Int, requested: Int) {
        // Reserve the page controls, two title lines and the card's action row.
        count = max(1, Int((height - 24) / 146))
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
    case approval = "疑似需授权"
    case question = "待答复"
    case stalled = "长时间无更新"
    case failed = "运行出错"
    case stopped = "已中断"
    case done = "已完成"
    var needsAttention: Bool { self != .running && self != .done && self != .stopped }
    var actionable: Bool { self == .ready || self == .format }
    var canArm: Bool { actionable || self == .running }
    var reply: String? {
        switch self {
        case .ready: return "继续"
        case .format: return "Markdown"
        default: return nil
        }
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
    var id: String { client.rawValue + "/" + key }
    var ticket: String { id + "/" + turn }
    var event: String { ticket + "/" + phase.rawValue }
}

// No model response, title or question becomes an instruction to the CLI.
enum Signal {
    static func distinctInput(_ text: String?) -> Bool {
        guard let text else { return false }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !value.isEmpty && value != "继续" && value != "markdown"
    }

    static func classify(_ text: String, hasQuestion: Bool = false) -> Phase {
        let msg = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let end = String(msg.suffix(400)).lowercased()
        let asks =
            hasQuestion || end.hasSuffix("?") || end.hasSuffix("？")
            || [
                "请确认", "请回复", "请授权", "确认后", "同意后", "需要你", "需要您", "等你", "等待你的",
                "回复「继续", "请点击", "please confirm", "waiting for approval", "waiting for your",
            ].contains { end.contains($0) }
        if asks
            && [
                "授权", "审批", "批准", "同意", "权限", "允许", "提交", "注册", "启用", "发布", "删除", "付款",
                "推送", "写入", "permission", "approve", "allow", "deploy", "authorize",
            ].contains(where: end.contains)
        {
            return .approval
        }
        if hasQuestion { return .question }
        // Only optional presentation preferences, never structured input or arbitrary option labels.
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
        return asks ? .question : .done
    }

    static func uuid(_ value: String) -> Bool {
        UUID(uuidString: value) != nil && value.utf8.count == 36
    }
}

struct Snapshot {
    var sessions = [Session]()
    var issues = [Client: String]()
    var counts = [Client: Int]()
}

struct RelayState: Codable {
    var minutes = 60
    var paused = false
    var notify = false
    // Keep only opaque identifiers, timestamps and action outcomes on disk.
    var armed = Set<String>()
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
    var automatic: Bool { automaticEnabled ?? true }
    var scheduledAutomatically: Set<String> { autoTickets ?? [] }
    mutating func setAutomatic(_ enabled: Bool, now: Date) {
        automaticEnabled = enabled
        automaticFrom = now
        if !enabled {
            armed.subtract(scheduledAutomatically)
            autoTickets = []
        }
    }

    mutating func arm(_ s: Session, now: Date) {
        guard !paused, s.phase.canArm, !spent.contains(s.ticket) else { return }
        armed.insert(s.ticket)
        // Arming an old prompt must not fire it immediately.
        if s.phase.actionable {
            deadlines[s.event] = now.addingTimeInterval(TimeInterval(minutes * 60))
            overdue.remove(s.event)
        }
    }
    mutating func cancel(_ s: Session) {
        autoTickets?.remove(s.ticket)
        armed.remove(s.ticket)
    }
    mutating func dismiss(_ s: Session) {
        cancel(s)
        hidden.insert(s.event)
    }
    mutating func pause() {
        paused = true
        armed.removeAll()
        autoTickets = []
    }

    struct Update {
        var eligible = [Session]()
        var alerts = [Session]()
    }
    mutating func process(_ snapshot: Snapshot, now: Date) -> Update {
        var result = Update()
        guard !paused else { return result }
        if automaticFrom == nil { automaticFrom = now }
        let rows = snapshot.sessions.filter { $0.phase != .stopped }
        let events = Set(rows.map(\.event))
        let tickets = Set(rows.map(\.ticket))
        // Fail closed if an armed session vanishes or its current turn cannot be verified.
        armed.formIntersection(tickets)
        autoTickets?.formIntersection(armed)
        if snapshot.issues.isEmpty {
            deadlines = deadlines.filter { events.contains($0.key) }
            seen.formIntersection(events)
            overdue.formIntersection(events)
            hidden.formIntersection(events)
        }
        for s in rows {
            if !s.phase.canArm || snapshot.issues[s.client] != nil { cancel(s) }
            guard s.phase.needsAttention, !hidden.contains(s.event) else { continue }
            if seen.insert(s.event).inserted {
                deadlines[s.event] = min(now, s.changed).addingTimeInterval(TimeInterval(minutes * 60))
                if automatic, let since = automaticFrom, s.changed > since, s.changed <= now,
                    s.phase.actionable, !armed.contains(s.ticket), !spent.contains(s.ticket),
                    defaultUsed?.contains(s.id) != true || s.hasDistinctInput, snapshot.issues[s.client] == nil
                {
                    armed.insert(s.ticket)
                    autoTickets = scheduledAutomatically.union([s.ticket])
                }
                result.alerts.append(s)
            }
            guard let limit = deadlines[s.event], now >= limit else { continue }
            if s.phase.actionable && armed.contains(s.ticket) && !spent.contains(s.ticket) {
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
        guard !paused, armed.contains(s.ticket), !spent.contains(s.ticket),
            !hidden.contains(s.event), current.issues[s.client] == nil,
            let limit = deadlines[s.event], now >= limit,
            s.phase.actionable, let live = current.sessions.first(where: { $0.id == s.id }),
            live.event == s.event, live.revision == s.revision, live.cwd == s.cwd,
            live.changed == s.changed, live.hasDistinctInput == s.hasDistinctInput
        else {
            cancel(s)
            return false
        }
        armed.remove(s.ticket)
        autoTickets?.remove(s.ticket)
        // Never chain a second generated turn merely because the agent repeated its question.
        defaultUsed = (defaultUsed ?? []).union([s.id])
        spent.insert(s.ticket)
        return true
    }
}

struct Storage {
    let file: URL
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

    init(_ s: Session, delivery: Delivery, automatic: Bool, deadline: Date, now: Date) {
        id = UUID()
        client = s.client
        session = s.key
        turn = s.turn
        action = delivery.reply
        reason = s.phase.rawValue
        trigger = automatic ? "默认到时" : "单次预约"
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
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(decision)
        bytes.append(10)
        let fd = Darwin.open(file.path, O_APPEND | O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? stream.close() }
        guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        try stream.write(contentsOf: bytes)
        try stream.synchronize()
    }
}
