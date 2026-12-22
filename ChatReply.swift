import Foundation

// Interpret option metadata locally. Only ordinals and fixed phrases may reach the CLI or journal.
struct ChatReply {
    let message: String
    let reason: String
    let hasChoice: Bool
    let routine: Bool
    let contextual: Bool
    let singleChoice: Int?

    enum Phrase: String, CaseIterable {
        case resume = "继续", confirm = "确定", agree = "同意", start = "开始"
    }

    private typealias Fields = [String: Any]
    private struct Answer {
        var index: Int?
        var preferred = false
        var phrase: Phrase = .resume
        var text: String { index.map { "选择第 \($0 + 1) 项" } ?? phrase.rawValue }
    }

    private init(_ answers: [(number: Int, answer: Answer)], routine: Bool = false, contextual: Bool = false) {
        self.routine = routine
        self.contextual = contextual
        singleChoice = answers.count == 1 ? answers[0].answer.index : nil
        let numbered = answers.count > 1 || answers[0].number != 1
        message = answers.map { numbered ? "第 \($0.number) 题：\($0.answer.text)" : $0.answer.text }
            .joined(separator: "；")
        hasChoice = answers.contains { $0.answer.index != nil }
        if numbered {
            reason = "逐题按推荐或默认标记选择，否则选首个可用项；文字题仅用固定短答。"
        } else if hasChoice {
            reason = answers[0].answer.preferred ? "使用推荐或默认选项。" : "未标记推荐项，选首个可用项。"
        } else {
            reason = contextual ? "普通偏好或分析提问，回复「\(message)」。" : "无选项，回复「继续」。"
        }
    }

    static let resume = ChatReply([(1, Answer())])

    static func isGenerated(_ text: String) -> Bool {
        if Phrase(rawValue: text) != nil { return true }
        guard text.hasPrefix("选择第 ") || text.hasPrefix("第 ") else { return false }
        return text.split(separator: "；").allSatisfy {
            $0.range(of: #"^(?:第 \d+ 题：)?(?:选择第 \d+ 项|继续|确定|同意|开始)$"#, options: .regularExpression) != nil
        }
    }

    // Only relax the keyword filter for a complete benign sentence. Never discard an arbitrary
    // prefix or infer consent from a short instruction at the end of a larger proposal.
    static func contextualPhrase(_ message: String) -> Phrase? {
        let raw = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 4096 else { return nil }
        let lines = raw.split(whereSeparator: \.isNewline)
        let heading: String
        if let list = listedChoices(raw) {
            guard lines.count == list.count + 1 else { return nil }
            heading = String(lines[0])
        } else {
            heading = raw
        }
        let text = heading.filter { !$0.isWhitespace && $0 != "*" && $0 != "\u{60}" }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！？?!：:"))
        let facts = [
            "已完成代码推送", "代码已推送", "代码推送已完成", "推送已完成", "不需要额外权限", "无需额外权限",
            "当前没有权限问题", "已经获得授权", "已获得授权", "已获授权", "报告中包含审批流程",
        ]
        var question = text
        if let fact = facts.first(where: text.hasPrefix) {
            let suffix = text.dropFirst(fact.count)
            guard let separator = suffix.first, "，,。；;".contains(separator) else { return nil }
            question = String(suffix.dropFirst())
            if question.range(
                of: #"^(?:是否继续(?:分析|测试|读取日志)|请选择(?:展示格式|报告格式|展示方式|输出格式))$"#,
                options: .regularExpression) != nil
            {
                return .resume
            }
        }
        guard question.hasPrefix("回复") || question.hasPrefix("请回复") else { return nil }
        let parts = question.components(separatedBy: "即可")
        guard parts.count == 2,
            parts[1].range(
                of:
                    #"^(?:(?:采用|使用)(?:这个|该|推荐的?|默认的?)?(?:展示方式|报告格式|展示格式|显示格式|输出格式|布局|配色)|继续分析|(?:进行|开始|继续)?(?:已有|现有)数据分析|(?:继续)?分析(?:已有|现有)(?:数据|日志))$"#,
                options: .regularExpression) != nil
        else { return nil }
        let token = String(parts[0].dropFirst(question.hasPrefix("请") ? 3 : 2))
            .trimmingCharacters(in: CharacterSet(charactersIn: ":："))
        return Phrase.allCases.first { phrase in
            let word = phrase.rawValue
            return [word, "「\(word)」", "“\(word)”", "\"\(word)\"", "『\(word)』"].contains(token)
        }
    }

    // A chat preference is not a permission grant. Check the context and all labels, not just the title.
    private static func needsHuman(_ text: String, prompt: Bool = false) -> Bool {
        if Signal.isRoutineConfirmation(text) || (prompt && contextualPhrase(text) != nil) {
            return listedChoices(text)?.contains { needsHuman($0) } ?? false
        }
        let value = text.lowercased()
        return Signal.consentPhrase(value) != nil || Signal.confirmationAction(value) != nil
            || value.contains("write_confirmation_required")
            || (value.contains("回复") && Signal.classify(text) != .ready
                && (value.contains("即可")
                    || value.range(
                        of: #"回复\s*[:：]?\s*(?:[「『“"*\x60]|同意|确定|开始|允许|批准|确认)"#,
                        options: .regularExpression) != nil))
            || [
                "授权", "审批", "批准", "允许", "同意提交", "权限", "写操作", "本人确认", "支付", "付费", "扣费",
                "是否执行", "是否运行", "执行命令", "确认执行", "run this command",
                "删除", "推送", "发布", "部署", "验证码", "密码", "密钥", "令牌", "私钥", "口令",
                "申请确认", "确认有效", "提交申请", "申请测试机", "写入", "代为确认", "请确认是否申请",
                "permission", "approve", "approval", "authorize", "allow", "full access",
                "password", "verification code", "api key", "secret", "payment", "delete", "deploy",
            ].contains(where: value.contains)
    }

    static func structured(_ pending: [(offset: Int, element: Any)], context: String = "") -> ChatReply? {
        guard !pending.isEmpty, pending.count <= 32, !needsHuman(context, prompt: true) else { return nil }
        var answers = [(Int, Answer)]()
        var routine = Signal.isRoutineConfirmation(context)
        var contextual = contextualPhrase(context) != nil
        for (offset, raw) in pending {
            guard let question = raw as? Fields,
                !["isSecret", "sensitive", "requiresApproval", "requiresConfirmation"].contains(where: {
                    question[$0] as? Bool == true
                }),
                !["password", "secret", "approval", "permission"].contains(
                    (question["type"] as? String ?? "").lowercased())
            else { return nil }
            let title = (question["title"] ?? question["question"] ?? question["prompt"]) as? String ?? ""
            let extra = ["question", "prompt", "description", "message"]
                .compactMap { question[$0] as? String }.filter { !$0.isEmpty && $0 != title }
            guard !needsHuman(title, prompt: true), !extra.contains(where: { needsHuman($0) }) else {
                return nil
            }
            routine = routine || Signal.isRoutineConfirmation(title)
            contextual = contextual || contextualPhrase(title) != nil
            let rawOptions = question["options"] ?? NSNull()
            guard rawOptions is NSNull || rawOptions is [Any] else { return nil }
            if let options = rawOptions as? [Any], !options.isEmpty {
                guard let answer = pick(options, question: question) else { return nil }
                answers.append((offset + 1, answer))
            } else {
                guard let answer = textAnswer(title) else { return nil }
                if answer.phrase != .resume
                    && (pending.count != 1 || !extra.isEmpty || (!context.isEmpty && context != title))
                {
                    return nil
                }
                answers.append((offset + 1, answer))
            }
        }
        return ChatReply(answers, routine: routine, contextual: contextual)
    }

    private static func pick(_ options: [Any], question: Fields = [:]) -> Answer? {
        guard options.count <= 100 else { return nil }
        let index = (question["defaultIndex"] ?? question["recommendedIndex"]) as? Int
        let label =
            (question["default"] ?? question["defaultOption"] ?? question["recommendedOption"]) as? String
        var first: Int?
        var marked: Int?
        var specified: Int?
        for (i, raw) in options.enumerated() {
            let fields = raw as? Fields ?? [:]
            guard
                let name = (raw as? String)
                    ?? ((fields["label"] ?? fields["title"] ?? fields["text"]
                        ?? fields["value"]) as? String),
                !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !needsHuman(name), !needsHuman(fields["description"] as? String ?? "")
            else { return nil }
            if fields["disabled"] as? Bool == true || fields["isDisabled"] as? Bool == true
                || fields["enabled"] as? Bool == false
            {
                continue
            }
            if first == nil { first = i }
            if index == i || (label != nil && (label == name || label == fields["value"] as? String)) {
                specified = specified ?? i
            }
            let flagged = ["recommended", "isRecommended", "default", "isDefault"].contains {
                fields[$0] as? Bool == true
            }
            if marked == nil, flagged || tagged(name) { marked = i }
        }
        guard let chosen = specified ?? marked ?? first else { return nil }
        return Answer(index: chosen, preferred: specified != nil || marked != nil)
    }

    private static func tagged(_ name: String) -> Bool {
        guard name.range(of: #"(?i)\bnot\s+(?:recommended|default)\b"#, options: .regularExpression) == nil
        else { return false }
        return name.range(
            of: #"(?i)(?:^|[\s(（【\[：:,，])(?:推荐|默认推荐|默认|recommended|default)(?:$|[\s)）】\]：:,，。?？])"#,
            options: .regularExpression) != nil
    }

    // Only the final contiguous list directly following a question is a list of choices.
    static func listedChoices(_ text: String) -> [String]? {
        guard text.contains("\n") else { return nil }
        var list = [String]()
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.isEmpty { continue }
            if value.range(
                of: #"^(?:(?:\d{1,2}|[A-Za-z])[.、:：)）]\s*|[-*•]\s+)\S"#,
                options: .regularExpression) != nil
            {
                list.append(value)
            } else {
                guard list.count >= 2,
                    Signal.isRoutineHeading(value)
                        || value.range(
                            of:
                                #"(?i)选[择项哪]|你想|您想|更喜欢|偏好|用哪|要哪|哪种|哪个|哪一|\b(which|choose|select|pick|prefer)\b"#,
                            options: .regularExpression) != nil
                else { return nil }
                return list.reversed()
            }
        }
        return nil
    }

    private static func textAnswer(_ raw: String) -> Answer? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 16_384, !needsHuman(text, prompt: true),
            !["不需要你", "无需你", "不需要您", "无需您"].contains(where: text.contains)
        else { return nil }
        if let list = listedChoices(text) { return pick(list) }
        if let phrase = contextualPhrase(text) { return Answer(phrase: phrase) }
        let line = text.components(separatedBy: .newlines).last ?? text
        let separated = line.replacingOccurrences(
            of: #"(?i)\s+or\s+|还是|或者?"#, with: "、", options: .regularExpression)
        if separated != line || line.contains("选") || line.contains("方案") {
            let parts = separated.components(separatedBy: "、")
            if parts.count > 1 { return pick(parts) }
        }
        return Answer()
    }

    static func text(_ raw: String) -> ChatReply? {
        guard let answer = textAnswer(raw) else { return nil }
        let contextual = contextualPhrase(raw) != nil
        if !contextual, answer.index == nil, let last = raw.split(whereSeparator: \.isNewline).last,
            Signal.classify(String(last)) == .done
        {
            return nil
        }
        return ChatReply([(1, answer)], routine: Signal.isRoutineConfirmation(raw), contextual: contextual)
    }
}
