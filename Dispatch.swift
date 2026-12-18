import Foundation

struct Delivery {
    let path: String
    let arguments: [String]
    let directory: String
    let client: Client

    let reply: String
    let grantID: UUID?

    init?(_ s: Session, policy: RelayState = RelayState()) {
        guard let action = policy.reply(for: s), s.cwd.hasPrefix("/") else { return nil }
        reply = action
        grantID = policy.matchingGrant(for: s)?.id
        client = s.client
        switch s.client {
        case .codex:
            guard Signal.uuid(s.key) else { return nil }
            path = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
            arguments = ["queue", "--thread", s.key, "--resume", "--message", action]
            directory = FileManager.default.homeDirectoryForCurrentUser.path
        case .dsh:
            guard s.key.hasPrefix("session-"), Signal.uuid(String(s.key.dropFirst(8))) else { return nil }
            path = "/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"
            arguments = [
                "headless", "--session-id", s.key, "--permission-mode", "read-only",
                "--approval-policy", "ask", action,
            ]
            directory = s.cwd
        }
    }

    func run() -> String {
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
        do { try task.run() } catch { return "客户端无法启动，未重试" }
        let cutoff = ProcessInfo.processInfo.systemUptime + (client == .codex ? 45 : 600)
        while task.isRunning {
            if ProcessInfo.processInfo.systemUptime > cutoff {
                task.terminate()
                return "调用超时，请在客户端核实，未重试"
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0 else {
            return "调用未成功，请核对会话或会话锁，未重试"
        }
        return client == .codex ? "已入队，是否恢复请在 Codex 核对" : "DSH 只读调用已结束，请核对结果"
    }
}
