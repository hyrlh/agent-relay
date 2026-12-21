import Foundation

// Read only: match answers recorded by Desktop, never construct messages in this format.
struct DesktopReceipt {
    let item: String
    let index: Int
    let question: String
    let answer: String

    enum Match: Equatable { case absent, different, exact }

    private struct Entry: Decodable {
        let questionItemId: String
        let question: String
        let answer: String
    }

    func match(_ text: String) -> Match {
        let open = "<send_user_message_question_reply>"
        let close = "</send_user_message_question_reply>"
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix(open), value.hasSuffix(close), value.utf8.count <= 256_000 else {
            return .absent
        }
        let body = value.dropFirst(open.count).dropLast(close.count)
        guard let entries = try? JSONDecoder().decode([Entry].self, from: Data(body.utf8)) else {
            return .absent
        }
        let matches = entries.filter { entry in
            guard
                let tuple = try? JSONSerialization.jsonObject(with: Data(entry.questionItemId.utf8))
                    as? [Any],
                tuple.count == 3, tuple[1] as? String == item, let position = tuple[2] as? NSNumber,
                CFGetTypeID(position) != CFBooleanGetTypeID(), position as? Int == index
            else { return false }
            return true
        }
        guard !matches.isEmpty else { return .absent }
        return matches.count == 1 && matches[0].question == question && matches[0].answer == answer
            ? .exact : .different
    }

    func lookup(in db: DB, session: String, turn: String, after ordinal: String) throws -> (Match, Date?) {
        let rows = try db.rows(
            """
            SELECT i.created_at_ms,json_extract(c.value, '$.text')
            FROM thread_items AS i, json_each(i.item_json, '$.content') AS c
            WHERE i.thread_id=? AND i.turn_id=? AND i.rollout_ordinal>? AND i.item_type='userMessage'
              AND c.type='object'
            ORDER BY i.rollout_ordinal LIMIT 32
            """, [session, turn, ordinal])
        for row in rows {
            let result = match(row[1])
            if result != .absent {
                return (result, Double(row[0]).map { Date(timeIntervalSince1970: $0 / 1000) })
            }
        }
        return (.absent, nil)
    }
}
