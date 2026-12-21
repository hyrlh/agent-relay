import Foundation

// Interpret option metadata locally. Only ordinals and fixed phrases may reach the CLI or journal.
struct ChatReply {
    let message: String
    let reason: String
    let hasChoice: Bool
    let routine: Bool
    let singleChoice: Int?

    private typealias Fields = [String: Any]
    private struct Answer {
        var index: Int?
        var preferred = false
        var text: String { index.map { "选择第 \($0 + 1) 项" } ?? "继续" }
    }

    private init(_ answers: [(number: Int, answer: Answer)], routine: Bool = false) {
        self.routine = routine
        singleChoice = answers.count == 1 ? answers[0].answer.index : nil
        let numbered = answers.count > 1 || answers[0].number != 1
        message = answers.map { numbered ? "第 \($0.number) 题：\($0.answer.text)" : $0.answer.text }
            .joined(separator: "；")
        hasChoice = answers.contains { $0.answer.index != nil }
        if numbered {
            reason = "逐题按推荐或默认标记选择，否则选首个可用项；文字题回复「继续」。"
        } else if hasChoice {
            reason = answers[0].answer.preferred ? "使用推荐或默认选项。" : "未标记推荐项，选首个可用项。"
        } else {
            reason = "无选项，回复「继续」。"
        }
    }

    static let resume = ChatReply([(1, Answer())])

    static func isGenerated(_ text: String) -> Bool {
        guard text.hasPrefix("选择第 ") || text.hasPrefix("第 ") else { return false }
        return text.split(separator: "；").allSatisfy {
            $0.range(of: #"^(?:第 \d+ 题：)?(?:选择第 \d+ 项|继续)$"#, options: .regularExpression) != nil
        }
    }

    // A chat preference is not a permission grant. Check the context and all labels, not just the title.
    private static func needsHuman(_ text: String) -> Bool {
        if Signal.isRoutineConfirmation(text) {
            return listedChoices(text)?.contains(where: needsHuman) ?? false
        }
        let value = text.lowercased()
        return Signal.consentPhrase(value) != nil || Signal.confirmationAction(value) != nil
            || [
                "授权", "审批", "批准", "允许", "同意提交", "权限", "写操作", "本人确认", "支付", "付费", "扣费",
                "是否执行", "是否运行", "执行命令", "确认执行", "run this command",
                "删除", "推送", "发布", "部署", "验证码", "密码", "密钥", "令牌", "私钥", "口令",
                "permission", "approve", "approval", "authorize", "allow", "full access",
                "password", "verification code", "api key", "secret", "payment", "delete", "deploy",
            ].contains(where: value.contains)
    }

    static func structured(_ pending: [(offset: Int, element: Any)], context: String = "") -> ChatReply? {
        guard !pending.isEmpty, pending.count <= 32, !needsHuman(context) else { return nil }
        var answers = [(Int, Answer)]()
        var routine = Signal.isRoutineConfirmation(context)
        for (offset, raw) in pending {
            guard let question = raw as? Fields,
                !["isSecret", "sensitive", "requiresApproval", "requiresConfirmation"].contains(where: {
                    question[$0] as? Bool == true
                }),
                !["password", "secret", "approval", "permission"].contains(
                    (question["type"] as? String ?? "").lowercased())
            else { return nil }
            let title = (question["title"] ?? question["question"] ?? question["prompt"]) as? String ?? ""
            guard !needsHuman(title) else { return nil }
            routine = routine || Signal.isRoutineConfirmation(title)
            let rawOptions = question["options"] ?? NSNull()
            guard rawOptions is NSNull || rawOptions is [Any] else { return nil }
            if let options = rawOptions as? [Any], !options.isEmpty {
                guard let answer = pick(options, question: question) else { return nil }
                answers.append((offset + 1, answer))
            } else {
                guard let answer = textAnswer(title) else { return nil }
                answers.append((offset + 1, answer))
            }
        }
        return ChatReply(answers, routine: routine)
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
        guard !text.isEmpty, text.utf8.count <= 16_384, !needsHuman(text),
            !["不需要你", "无需你", "不需要您", "无需您"].contains(where: text.contains)
        else { return nil }
        if let list = listedChoices(text) { return pick(list) }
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
        if answer.index == nil, let last = raw.split(whereSeparator: \.isNewline).last,
            Signal.classify(String(last)) == .done
        {
            return nil
        }
        return ChatReply([(1, answer)], routine: Signal.isRoutineConfirmation(raw))
    }
}
