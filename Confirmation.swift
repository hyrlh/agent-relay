import Foundation

// A confirmation described in chat is not a native approval event. Retain only its
// deadline and a fixed explanation, not the proposal, connector payload or reply text.
struct ConfirmationRequest {
    let expiresAt: Date?
    let reason: String

    private static let validity = #"(?:有效期(?:限)?(?:至|到)?|有效至|有效到|截止(?:时间)?|过期时间)"#
    private static let label =
        #"(?i)(?:确认|审批)(?:请求)?的?(?:"# + validity + #"|将于)"#
        + #"|(?:confirmation|approval)\s+(?:expires? (?:at|on)|valid until|deadline)"#
    private static let marker = try! NSRegularExpression(pattern: label)
    private static let writeMarker = try! NSRegularExpression(pattern: label + #"|(?m)^[ \t]*"# + validity)

    static func detect(_ texts: [String], askedAt: Date) -> Self? {
        var dates = Set<Date>()
        var mentionsExpiry = false
        let write = texts.contains { $0.localizedCaseInsensitiveContains("WRITE_CONFIRMATION_REQUIRED") }
        let pattern = write ? writeMarker : marker
        for text in texts where !text.isEmpty {
            guard
                write || text.contains("确认") || text.contains("审批")
                    || text.localizedCaseInsensitiveContains("confirmation")
                    || text.localizedCaseInsensitiveContains("approval")
            else { continue }
            let plain = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(
                of: "\u{60}", with: "")
            for match in pattern.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
                guard let range = Range(match.range, in: plain) else { continue }
                let tail = String(plain[range.upperBound...].prefix(100))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if plain[range].hasSuffix("将于") && !tail.contains("过期") && !tail.contains("失效") { continue }
                // "已更新确认有效期提醒" describes the feature, not a request with a deadline.
                if let date = parse(tail, askedAt: askedAt) {
                    dates.insert(date)
                    mentionsExpiry = true
                } else if tail.first?.isNumber == true
                    || ["：", ":", "北京时间", "今天", "明天"].contains(where: tail.hasPrefix)
                {
                    mentionsExpiry = true
                }
            }
        }
        guard write || mentionsExpiry else { return nil }
        let expiry = dates.count == 1 ? dates.first : nil
        var reason = write ? "连接器要求确认写入操作。" : "原会话标明了确认有效期。"
        if mentionsExpiry && expiry == nil { reason += "无法确定唯一截止时间，请核对原文。" }
        return Self(expiresAt: expiry, reason: reason)
    }

    // Require a calendar date adjacent to the confirmation label. Never use a task date,
    // a time alone, or the scan time to invent a deadline.
    private static let timestamp: NSRegularExpression = {
        let zone = #"(北京时间|Z|(?:UTC|GMT)?[+-](?:[0-9]{1,2}:?[0-9]{2}|[0-9]{1,2})|UTC|GMT)"#
        let day = #"(?:([0-9]{4})\s*(?:年|[-/]))?\s*([0-9]{1,2})\s*(?:月|[-/])\s*([0-9]{1,2})(?:\s*日\s*|\s+|T)"#
        let time = #"([0-9]{1,2}):([0-9]{2})(?::([0-9]{2}))?"#
        return try! NSRegularExpression(
            pattern: #"(?i)^(?:[:：]\s*)?(?:"# + zone + #"\s*[:：]?\s*)?"# + day + time
                + #"(?:\s*[（(]?"# + zone + #"[）)]?)?(?![0-9:]|[ \t]*[A-Za-z+（(\-])"#)
    }()

    private static func parse(_ text: String, askedAt: Date) -> Date? {
        guard let m = timestamp.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        func field(_ index: Int) -> String? { Range(m.range(at: index), in: text).map { String(text[$0]) } }
        guard let month = field(3).flatMap(Int.init), let day = field(4).flatMap(Int.init),
            let hour = field(5).flatMap(Int.init), let minute = field(6).flatMap(Int.init),
            field(1) == nil || field(8) == nil,
            let zone = timeZone(field(1) ?? field(8))
        else { return nil }
        let second = field(7).flatMap(Int.init) ?? 0
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var year = calendar.component(.year, from: askedAt)
        if let supplied = field(2).flatMap(Int.init) {
            year = supplied
        } else {
            // A Dec 31 request for Jan 1 crosses into the next year, even after a restart.
            let delta = month - calendar.component(.month, from: askedAt)
            if delta < -6 { year += 1 }
            if delta > 6 { year -= 1 }
        }
        let parts = DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard parts.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: parts)
    }

    private static func timeZone(_ value: String?) -> TimeZone? {
        guard let value else { return .current }
        if value == "北京时间" { return TimeZone(identifier: "Asia/Shanghai") }
        let zone = value.uppercased()
        if ["Z", "UTC", "GMT"].contains(zone) { return TimeZone(secondsFromGMT: 0) }
        let offset = zone.drop(while: { $0 != "+" && $0 != "-" })
        let digits = offset.dropFirst().filter(\.isNumber)
        let minutes = digits.count > 2 ? Int(digits.suffix(2)) : 0
        guard let hours = Int(digits.count > 2 ? digits.dropLast(2) : digits[...]),
            let minutes, minutes < 60, hours * 60 + minutes <= 14 * 60
        else { return nil }
        return TimeZone(secondsFromGMT: (hours * 60 + minutes) * (offset.first == "-" ? -60 : 60))
    }
}

struct ConfirmationWindow {
    static let lead: TimeInterval = 120
    let expiresAt: Date
    let remaining: TimeInterval
    let early: Bool
    var expired: Bool { remaining <= 0 }
    var soon: Bool { !expired && remaining <= Self.lead }
    var status: String {
        if expired { return "确认已过期" }
        if soon { return "确认即将过期" }
        return early ? "确认将在默认等待结束前过期" : "等待本人确认"
    }
}

extension RelayState {
    func confirmation(for session: Session, now: Date) -> ConfirmationWindow? {
        guard let expiresAt = session.evidence?.expiresAt, session.evidence?.superseded != true else {
            return nil
        }
        let local = deadlines[session.event] ?? session.timerOrigin.addingTimeInterval(Double(minutes * 60))
        return ConfirmationWindow(
            expiresAt: expiresAt, remaining: expiresAt.timeIntervalSince(now), early: expiresAt < local)
    }
}
