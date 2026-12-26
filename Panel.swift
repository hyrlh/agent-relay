import AppKit
import SwiftUI

private let accent = Color(red: 0.03, green: 0.49, blue: 0.43)

extension Phase {
    fileprivate var tint: Color {
        switch self {
        case .running, .ready, .format, .projectCheck: return accent
        case .pendingApproval, .approval, .failed: return Color(red: 0.82, green: 0.31, blue: 0.18)
        case .stalled, .question, .choice, .followUp: return Color(red: 0.75, green: 0.45, blue: 0.05)
        default: return .secondary
        }
    }
}
private func shortTime(_ seconds: TimeInterval) -> String {
    if seconds <= 0 { return "到时复查" }
    if seconds > 3600 { return "\(Int(seconds/3600)) 小时 \(Int(seconds/60)%60) 分" }
    return String(format: "%02d:%02d", Int(seconds) / 60, Int(seconds) % 60)
}

struct Panel: View {
    @ObservedObject var monitor: Monitor
    let size: PanelSize
    @State private var tab = 0
    @State private var filter = "活动与待办"
    @State private var page = 0
    @State private var expanded: String?

    init(monitor: Monitor, size: PanelSize, detail: String? = nil, previewSettings: Bool = false) {
        self.monitor = monitor
        self.size = size
        _tab = State(initialValue: previewSettings ? 2 : 0)
        _expanded = State(initialValue: detail)
    }

    var body: some View {
        let badge = monitor.menuBadge
        let warning = badge.warning
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 11) {
                Image(systemName: warning ? "exclamationmark.triangle.fill" : "timer")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(.white).frame(width: 39, height: 39)
                    .background(
                        LinearGradient(
                            colors: warning ? [.orange, .red] : [accent, .teal],
                            startPoint: .bottomTrailing, endPoint: .topLeading),
                        in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Agent Relay").font(.system(size: 18, weight: .bold))
                    HStack(spacing: 5) {
                        Circle().fill(warning || monitor.state.paused ? .orange : accent).frame(
                            width: 6, height: 6)
                        Text(badge.headline)
                        if let date = monitor.lastScan { Text(date, style: .time) }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Picker("切换页面", selection: $tab) {
                    Text("会话").tag(0)
                    Text("记录").tag(1)
                    Text("设置").tag(2)
                }
                .labelsHidden().pickerStyle(.segmented).font(.body)
                .frame(maxWidth: .infinity)
                Button {
                    monitor.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(monitor.busy || monitor.state.paused).help("立即刷新")
                Button {
                    monitor.pauseOrResume()
                } label: {
                    Image(systemName: monitor.state.paused ? "play.fill" : "pause.fill")
                }
                .help("暂停会取消待发送的自动回复")
                Button {
                    tab = tab == 2 ? 0 : 2
                } label: {
                    Image(systemName: "gearshape")
                }
                .help("设置")
            }.buttonStyle(.borderless).font(.system(size: 15))
            if !monitor.problem.isEmpty {
                Text(monitor.problem).foregroundStyle(.red)
            }
            if monitor.diagnosticProblem { Text("诊断日志写入失败").font(.caption).foregroundStyle(.orange) }
            if monitor.deliveryProblem {
                Button("代发异常 · 查看记录") {
                    tab = 1
                    monitor.acknowledgeDeliveryProblem()
                }.buttonStyle(.link).foregroundStyle(.orange)
            }
            Group {
                if tab == 0 {
                    sessions
                } else if tab == 1 {
                    VStack(spacing: 10) { history }
                        .onAppear {
                            if monitor.deliveryProblem { monitor.acknowledgeDeliveryProblem() }
                        }
                } else {
                    ScrollView { settings.padding(3) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                Image(systemName: "clock")
                Text("默认 \(monitor.state.minutes) 分钟")
                Spacer()
                Text(monitor.state.automatic ? "自动处理已开" : "仅提醒")
                Button("退出") { NSApp.terminate(nil) }.buttonStyle(.link).padding(.leading, 8)
            }
            .overlay {
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                {
                    Text("v\(version)").monospacedDigit()
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(width: size.dimensions.width, height: size.dimensions.height)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sessions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ForEach(Client.allCases, id: \.self) { c in
                    HStack(spacing: 4) {
                        Circle().fill(monitor.snapshot.issues[c] == nil ? accent : Color.orange).frame(
                            width: 6, height: 6)
                        Text(c.rawValue)
                    }.font(.caption)
                }
                Spacer()
                Picker("", selection: $filter) {
                    ForEach(["活动与待办", "待处理", "进行中", "全部会话"], id: \.self) { Text($0) }
                }.labelsHidden().fixedSize().controlSize(.small).onChange(of: filter) { _, _ in
                    page = 0
                    expanded = nil
                }
            }
            ForEach(Client.allCases, id: \.self) { c in
                if let issue = monitor.snapshot.issues[c] {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("\(c.rawValue) · \(issue.message)", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        if let date = monitor.snapshot.verifiedAt[c] {
                            Text("暂缓代发，显示 \(date.formatted(date: .omitted, time: .standard)) 的缓存 · 将自动重试")
                        } else {
                            Text("该来源暂不可用，已暂缓代发 · 将自动重试")
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            let list =
                filter == "全部会话"
                ? monitor.snapshot.sessions.sorted { $0.changed > $1.changed }
                : monitor.visible.filter { s in
                    switch filter {
                    case "待处理": return s.phase.needsAttention
                    case "进行中": return s.phase == .running
                    default: return true
                    }
                }
            if let selected = list.first(where: { $0.event == expanded }) {
                VStack(alignment: .leading, spacing: 10) {
                    Button("‹ 返回会话") { expanded = nil }.buttonStyle(.link)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(selected.title).font(.headline).textSelection(.enabled)
                            Text(selected.client.rawValue + " · " + selected.key).textSelection(.enabled).font(
                                .caption.monospaced())
                            if selected.evidence?.expiresAt != nil
                                && monitor.snapshot.issues[selected.client] == nil
                            {
                                confirmationDetails(selected)
                            } else {
                                Text(selected.phase.rawValue + " · " + explanation(selected))
                            }
                            if selected.phase == .projectCheck {
                                LabeledContent("工作目录", value: selected.cwd).textSelection(.enabled)
                            }
                            if monitor.snapshot.issues[selected.client] == nil,
                                monitor.state.scheduledAutomatically.contains(selected.ticket),
                                let reply = monitor.state.reply(for: selected)
                            {
                                LabeledContent(selected.hasCodexCard ? "桌面操作" : "代发内容", value: reply)
                                if let chat = selected.evidence?.chat {
                                    Text(chat.reason).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if let info = selected.evidence {
                                Divider()
                                Text("判断依据").font(.headline)
                                Text(info.reason).fixedSize(horizontal: false, vertical: true)
                                if let when = info.askedAt {
                                    LabeledContent(
                                        selected.phase == .stalled ? "计时起点" : "提问时间",
                                        value: when.formatted(date: .abbreviated, time: .standard))
                                } else if !info.superseded {
                                    Text("缺少提问时间，使用会话时间估算。").foregroundStyle(.secondary)
                                }
                                if info.questionCount > 0 {
                                    LabeledContent("结构化问题", value: "\(info.questionCount) 条")
                                }
                                if let when = info.inputAt {
                                    LabeledContent(
                                        "后续用户输入", value: when.formatted(date: .abbreviated, time: .standard))
                                } else if selected.client == .codex && info.askedAt != nil && !info.superseded
                                    && selected.phase != .pendingApproval
                                {
                                    LabeledContent("后续用户输入", value: "未检测到")
                                }
                                if selected.client == .codex && info.laterTools > 0 {
                                    LabeledContent("提问后的工具调用", value: "\(info.laterTools) 次")
                                }
                            }
                            LabeledContent(
                                "最近活动", value: selected.changed.formatted(date: .abbreviated, time: .standard))
                            if selected.evidence?.expiresAt == nil,
                                let d = monitor.state.deadlines[selected.event],
                                !monitor.state.spent.contains(selected.ticket)
                            {
                                let label =
                                    monitor.state.scheduledAutomatically.contains(selected.ticket)
                                    ? "代发前复查" : "仅提醒"
                                LabeledContent(label, value: d.formatted(date: .abbreviated, time: .standard))
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack {
                        Button("复制会话 ID") { monitor.copyID(selected) }
                        Button("打开原客户端") { monitor.open(selected) }
                    }
                }
            } else if list.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    let failed = !monitor.snapshot.issues.isEmpty
                    Image(systemName: failed ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.largeTitle).foregroundStyle(failed ? .orange : accent)
                    Text(monitor.lastScan == nil ? "正在检查会话" : (failed ? "等待来源恢复" : "没有符合条件的会话")).font(.headline)
                    Text("监控近 3 天的本机会话，按任务状态自动刷新。").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
                Spacer()
            } else {
                Group {
                    let layout = PageLayout(total: list.count, requested: page)
                    VStack(spacing: 8) {
                        HStack {
                            Text("第 \(layout.range.lowerBound+1)–\(layout.range.upperBound) 条，共 \(list.count) 条")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                page = layout.index - 1
                            } label: {
                                Image(systemName: "chevron.left")
                            }.disabled(layout.index == 0)
                            Text("\(layout.index+1) / \(layout.pages)").monospacedDigit().font(.caption)
                            Button {
                                page = layout.index + 1
                            } label: {
                                Image(systemName: "chevron.right")
                            }.disabled(layout.index + 1 >= layout.pages)
                        }.controlSize(.small).frame(height: 22)
                        ScrollView {
                            VStack(spacing: 8) {
                                ForEach(Array(list[layout.range])) { session in card(session) }
                            }.padding(1)
                        }.id("\(filter)-\(layout.index)")
                    }
                }
            }
        }
    }

    private func confirmationDetails(_ session: Session) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let window = monitor.state.confirmation(for: session, now: context.date) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(window.expired ? "确认已过期" : "等待本人确认", systemImage: "clock.badge.exclamationmark")
                        .font(.headline).foregroundStyle(.orange)
                    LabeledContent(
                        "确认有效至（本机时间）",
                        value: window.expiresAt.formatted(date: .abbreviated, time: .standard))
                    if !window.expired {
                        LabeledContent("剩余时间", value: shortTime(ceil(window.remaining)))
                            .monospacedDigit().foregroundStyle(.orange)
                    }
                    if let local = monitor.state.deadlines[session.event] {
                        let minutes = Int(local.timeIntervalSince(session.timerOrigin).rounded()) / 60
                        LabeledContent(
                            "本次默认等待 \(minutes) 分钟",
                            value: local.formatted(date: .abbreviated, time: .standard))
                    }
                    Text(
                        window.expired
                            ? "有效期已过，请在原会话核对最新状态。"
                            : (window.early ? "确认将在默认等待结束前过期，请及时处理。" : "请在有效期内前往原客户端确认。")
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    Text("仅提醒，不代发授权。").font(.caption).foregroundStyle(.secondary)
                }.padding(12).background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func explanation(_ s: Session) -> String {
        if monitor.snapshot.issues[s.client] != nil { return "缓存 · 等待重新核对" }
        if let window = monitor.state.confirmation(for: s, now: Date()) {
            if window.expired { return "有效期已过，请核对原会话" }
            return window.early ? "等满默认时长会过期，请及时确认" : "请在截止前确认"
        }
        if monitor.state.spent.contains(s.ticket) {
            return s.hasCodexCard ? "本题已尝试处理，请查看记录" : "本轮已尝试发送，请查看记录"
        }
        if monitor.state.scheduledAutomatically.contains(s.ticket), let reply = monitor.state.reply(for: s) {
            if let wait = monitor.desktopWait[s.ticket] { return wait }
            if s.hasCodexCard {
                if !DesktopAccess.trusted { return "需要辅助功能权限" }
                return "桌面 · " + reply
            }
            if let check = s.evidence?.check { return "到时同意 " + check.rawValue }
            if s.evidence?.questionCount ?? 0 > 1 { return "到时逐题回复" }
            return "到时发送「\(reply)」"
        }
        if s.evidence?.chat != nil {
            return monitor.state.deadlines[s.event] == nil ? "本次已跳过" : "未安排代发"
        }
        switch s.phase {
        case .done: return "已结束"
        case .stopped: return "已停止"
        case .pendingApproval: return "需在客户端确认"
        case .approval: return "提问疑似涉及授权，请核对"
        case .choice: return "有选项待选择"
        case .followUp: return "请核对上下文后决定是否继续"
        case .question: return "需在原会话回答"
        case .failed, .stalled: return "请检查原会话状态"
        case .running: return "正在监控本轮进展"
        case .ready, .format, .projectCheck:
            return monitor.state.deadlines[s.event] == nil ? "本次已跳过" : "仅提醒"
        }
    }

    private func card(_ s: Session) -> some View {
        let stale = monitor.snapshot.issues[s.client] != nil
        let ticket = monitor.state.scheduledAutomatically.contains(s.ticket)
        let scheduled = ticket && !stale
        let limited = !stale && s.evidence?.expiresAt != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(s.client.rawValue).font(.system(size: 11, weight: .semibold))
                Text(String(s.key.suffix(6))).font(.system(size: 11, design: .monospaced)).foregroundStyle(
                    .secondary)
                Spacer()
                if limited, let expiry = s.evidence?.expiresAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let seconds = expiry.timeIntervalSince(context.date)
                        Text(seconds > 0 ? "确认剩余 " + shortTime(ceil(seconds)) : "确认已过期")
                            .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(.orange)
                    }
                } else if scheduled, monitor.desktopWait[s.ticket] != nil {
                    Text("等待复查").font(.caption).foregroundStyle(.orange)
                } else if scheduled, let d = monitor.state.deadlines[s.event] {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(shortTime(d.timeIntervalSince(context.date)))
                            .font(.caption).monospacedDigit().foregroundStyle(accent)
                    }
                } else if !stale, s.phase.needsAttention, !monitor.state.spent.contains(s.ticket),
                    monitor.state.deadlines[s.event] != nil
                {
                    Text("仅提醒").font(.caption).foregroundStyle(.secondary)
                }
                Text(limited ? "仅提醒" : s.phase.rawValue).foregroundStyle(s.phase.tint).font(
                    .caption.weight(.semibold)
                )
                    .padding(.vertical, 3).padding(.horizontal, 8).background(
                        s.phase.tint.opacity(0.1), in: Capsule())
            }
            Button {
                expanded = s.event
            } label: {
                HStack {
                    Text(s.title).lineLimit(2).font(.system(size: 14, weight: .semibold))
                        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.caption)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(s.title)
            HStack(spacing: 8) {
                Text(explanation(s)).lineLimit(1).foregroundStyle(scheduled ? accent : .secondary)
                Spacer()
                Button("详情") { expanded = s.event }.buttonStyle(.link)
                if ticket {
                    Button("跳过本次") {
                        monitor.state.skip(s)
                        monitor.save()
                    }
                }
                Button(
                    s.client == .codex ? (s.phase == .pendingApproval && !limited ? "前往确认" : "打开会话") : "打开 DSH"
                ) {
                    monitor.open(s)
                }
                Menu {
                    Button("复制会话 ID") { monitor.copyID(s) }
                    if monitor.state.hidden.contains(s.event) {
                        Button("取消忽略") {
                            monitor.state.hidden.remove(s.event)
                            monitor.save()
                        }
                    } else if s.phase != .done {
                        Button("忽略此状态") {
                            monitor.state.dismiss(s)
                            monitor.save()
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }.controlSize(.small).font(.caption)
        }.padding(.horizontal, 12).padding(.vertical, 9)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12).stroke(
                    limited ? .orange : (scheduled ? accent : Color.secondary.opacity(0.15)), lineWidth: 1))
    }
    @ViewBuilder private var history: some View {
        HStack {
            Text("代发记录 · \(monitor.decisions.count)").foregroundStyle(.secondary)
            Spacer()
            Button("查看完整代发记录") { NSWorkspace.shared.activateFileViewerSelecting([monitor.journalURL]) }
                .disabled(!FileManager.default.fileExists(atPath: monitor.journalURL.path))
                .help("首次代发后可在 Finder 打开 decisions.jsonl")
        }.controlSize(.small)
        ScrollView {
            if monitor.journalProblem {
                Text("无法读取代发记录，请检查日志文件").foregroundStyle(.orange)
            } else if monitor.decisions.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "paperplane").font(.largeTitle).foregroundStyle(accent)
                    Text("暂无代发操作").font(.headline)
                    Text("这里只展示 Agent Relay 代你发送的动作。").font(.caption).foregroundStyle(.secondary)
                }.padding(.top, 58).frame(maxWidth: .infinity)
            }
            ForEach(monitor.decisions) { row in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(row.client.rawValue + " · " + String(row.session.suffix(6)))
                        Spacer()
                        Text(row.at.formatted(date: .abbreviated, time: .standard))
                    }.font(.caption).foregroundStyle(.secondary)
                    Text(
                        row.trigger == "桌面单选" ? "桌面单选 · \(row.action)" : "发送「\(row.action)」 · \(row.trigger)"
                    ).font(.headline)
                    Text(row.result ?? (row.trigger == "桌面单选" ? "等待核对同轮回执，请勿重复提交" : "等待客户端结果或结果未记录，请在原会话核实"))
                        .foregroundStyle(.secondary)
                    Divider()
                }
            }
        }.frame(maxWidth: .infinity)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(
                "超时自动处理",
                isOn: Binding(
                    get: { monitor.state.automatic },
                    set: {
                        monitor.state.setAutomatic($0, now: Date())
                        monitor.save()
                    })
            ).toggleStyle(.switch)
            Picker(
                "默认等待",
                selection: Binding(
                    get: { monitor.state.minutes },
                    set: {
                        monitor.state.minutes = $0
                        monitor.save()
                    })
            ) {
                ForEach([1, 5, 15, 30, 60, 90, 120, 240], id: \.self) { Text("\($0) 分钟").tag($0) }
            }
            Text("新计时生效，已有倒计时不会被重置。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(DesktopAccess.trusted ? "Codex 桌面单选 · 辅助功能已开启" : "桌面单选需要辅助功能权限")
                Spacer()
                Button("打开系统设置") {
                    if let url = URL(
                        string:
                            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    {
                        NSWorkspace.shared.open(url)
                    }
                }
            }.font(.caption)
            Toggle(
                "系统通知",
                isOn: Binding(get: { monitor.state.notify }, set: { enabled in monitor.toggleNotifications(enabled) }))
                .toggleStyle(.switch)
            if !monitor.notificationHint.isEmpty { Text(monitor.notificationHint).foregroundStyle(.orange) }
            Button("查看诊断日志") {
                NSWorkspace.shared.activateFileViewerSelecting([monitor.diagnosticsURL])
            }.disabled(!FileManager.default.fileExists(atPath: monitor.diagnosticsURL.path))
                .help("首次发生读取异常后可用，不包含会话内容。")
            Divider()
            Text("如何使用").font(.headline)
            Text("Codex 前台单选题按推荐、默认或首项选择，再核对同轮答案。看不到卡片时等待复查，不排队发送序号。每道题只尝试一次。")
            Text("普通提问可回复「继续」或指定的固定短答。审批与敏感输入仅提醒。限时确认显示有效期，剩余 2 分钟时再次提醒。代发可能消耗模型额度。暂停会取消计划。")
                .foregroundStyle(.secondary)
            Button("显示已忽略的状态") {
                monitor.state.hidden.removeAll()
                monitor.save()
                monitor.refresh()
            }
        }.frame(maxWidth: .infinity, alignment: .leading).lineSpacing(3)
    }
}
