import Foundation

struct Delivery {
    let path: String
    let arguments: [String]
    let directory: String
    let client: Client

    let reply: String

    init?(_ s: Session, policy: RelayState = RelayState()) {
        guard let action = policy.reply(for: s), s.cwd.hasPrefix("/") else { return nil }
        reply = action
        client = s.client
        if s.hasCodexCard {
            guard Signal.uuid(s.key) else { return nil }
            // Never let a structured question fall through to the next-turn message queue.
            path = ""
            directory = ""
            arguments = []
            return
        }
        switch s.client {
        case .codex:
            guard Signal.uuid(s.key) else { return nil }
            path = ClientPath.executable(
                "ChatGPT", relativePath: "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
            arguments = ["queue", "--thread", s.key, "--resume", "--message", action]
            directory = FileManager.default.homeDirectoryForCurrentUser.path
        case .dsh:
            guard s.key.hasPrefix("session-"), Signal.uuid(String(s.key.dropFirst(8))) else { return nil }
            path = ClientPath.executable(
                "DeepSeek Harness", relativePath: "Contents/Resources/runtime/cli/bin/dsh")
            arguments = [
                "headless", "--session-id", s.key, "--permission-mode", "read-only",
                "--approval-policy", "ask", action,
            ]
            directory = s.cwd
        }
    }

    func run() -> (message: String, succeeded: Bool) {
        guard !path.isEmpty else { return ("桌面问题不能通过普通消息队列发送", false) }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.currentDirectoryURL = URL(fileURLWithPath: directory)
        task.standardInput = FileHandle.nullDevice
        // Never propagate history, environment secrets or a CLI transcript to the action log.
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        task.environment = env
        do { try task.run() } catch { return ("客户端无法启动，未重试", false) }
        let cutoff = ProcessInfo.processInfo.systemUptime + (client == .codex ? 45 : 600)
        while task.isRunning {
            if ProcessInfo.processInfo.systemUptime > cutoff {
                task.terminate()
                return ("调用超时，请在客户端核实，未重试", false)
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0 else {
            return ("调用未成功，请核对会话或会话锁，未重试", false)
        }
        return (client == .codex ? "已入队，是否恢复请在 Codex 核对" : "DSH 只读调用已结束，请核对结果", true)
    }
}

// The Desktop route never calls Process.run(). It only handles a single ordinary
// choice with a unique thread name, question and ordered, enabled radio controls.
struct DesktopDelivery {
    let session: Session
    let reader: Reader
    let question: DesktopQuestion
    let choice: DesktopAccess.Choice

    init?(_ session: Session, reader: Reader = Reader()) {
        guard session.client == .codex, session.phase == .choice, session.hasCodexCard,
            let card = session.evidence?.desktop
        else { return nil }
        self.session = session
        self.reader = reader
        question = card
        choice = DesktopAccess.Choice(title: card.title, labels: card.labels, windowTitle: session.title)
    }

    private func uniqueThread() throws -> Bool {
        guard !session.title.isEmpty else { return false }
        let index = try DB(.state, in: reader.codex)
        let rows = try index.rows(
            "SELECT id FROM threads WHERE archived=0 AND name=? LIMIT 2", [session.title])
        try index.validate()
        return rows.count == 1 && rows[0][0] == session.key
    }

    func readiness() -> DesktopAccess.Issue? {
        do {
            guard try uniqueThread() else { return .identity }
            _ = try DesktopAccess.ready(choice)
            return nil
        } catch let issue as DesktopAccess.Issue { return issue } catch { return .unreadable }
    }

    private func stillCurrent() -> Bool {
        let fresh = reader.recheck(session)
        guard fresh.issues.isEmpty, let current = fresh.sessions.first,
            current.event == session.event, current.cwd == session.cwd, current.title == session.title,
            current.evidence?.desktop == question, (try? uniqueThread()) == true
        else { return false }
        return true
    }

    func run(allowed: () -> Bool) -> (message: String, succeeded: Bool) {
        do {
            let controls = try DesktopAccess.ready(choice)
            guard allowed(), stillCurrent() else { return ("题目已变化，未操作", false) }
            try DesktopAccess.choose(choice, index: question.choice, controls: controls) {
                stillCurrent() && allowed()
            }
        } catch let issue as DesktopAccess.Issue { return (issue.rawValue, false) } catch {
            return ("桌面控件不可用，未发送", false)
        }

        // Re-read the real turn, even if a newer question or a new turn is already visible.
        // Poll receipts only. Re-sending on a slow or missing acknowledgement would duplicate the answer.
        let start = ProcessInfo.processInfo.systemUptime
        var acknowledged = false
        for delay in [0.3, 1, 2, 5, 10, 15, 30] {
            Thread.sleep(forTimeInterval: max(0, start + delay - ProcessInfo.processInfo.systemUptime))
            do {
                let history = try DB(.history, in: reader.codex)
                let (match, _) = try question.receipt.lookup(
                    in: history, session: session.key,
                    turn: session.turn, after: question.ordinal)
                try history.validate()
                if match == .different { return ("原题已有其他回答，未重试", false) }
                guard match == .exact else { continue }
                acknowledged = true
                let queue = try DB(.queue, in: reader.codex)
                let pending = try !queue.rows(
                    "SELECT 1 FROM queued_items WHERE thread_id=? LIMIT 1",
                    [session.key]
                ).isEmpty
                try queue.validate()
                guard !pending else { return ("已收到原题答案，另有排队输入，请核对", false) }
                _ = try DesktopAccess.inspect(choice)
            } catch DesktopAccess.Issue.absent where acknowledged {
                return ("已验证：原题已关闭，同轮答案匹配", true)
            } catch { continue }
        }
        return (acknowledged ? "同轮答案已收到，未确认卡片关闭" : "未收到原题回执，未重发", false)
    }
}
