import AppKit
import SwiftUI

private let accent = Color(red: 0.03, green: 0.49, blue: 0.43)

extension Phase {
    fileprivate var tint: Color {
        switch self {
        case .running, .ready, .format: return accent
        case .pendingApproval, .approval, .failed: return Color(red: 0.82, green: 0.31, blue: 0.18)
        case .stalled, .question, .choice, .followUp: return Color(red: 0.75, green: 0.45, blue: 0.05)
        default: return .secondary
        }
    }
}
private func shortTime(_ seconds: TimeInterval) -> String {
    if seconds <= 0 { return "已到时" }
    if seconds > 3600 { return "\(Int(seconds/3600)) 小时 \(Int(seconds/60)%60) 分" }
    return String(format: "%02d:%02d", Int(seconds) / 60, Int(seconds) % 60)
}

struct Panel: View {
    @ObservedObject var monitor: Monitor
    let size: PanelSize
    @State private var tab = 0
    @State private var pending: Session?
    @State private var filter = "活动与待办"
    @State private var page = 0
    @State private var expanded: String?

    init(monitor: Monitor, size: PanelSize, detail: String? = nil) {
        self.monitor = monitor
        self.size = size
        _expanded = State(initialValue: detail)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 11) {
                Image(systemName: "timer").font(.system(size: 21, weight: .medium))
                    .foregroundStyle(.white).frame(width: 39, height: 39)
                    .background(
                        LinearGradient(
                            colors: [accent, .teal], startPoint: .bottomTrailing, endPoint: .topLeading),
                        in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Agent Relay").font(.system(size: 18, weight: .bold))
                    HStack(spacing: 5) {
                        Circle().fill(monitor.state.paused ? .orange : accent).frame(width: 6, height: 6)
                        Text(monitor.state.paused ? "已暂停" : "本机监控中")
                        if let date = monitor.lastScan { Text(date, style: .time) }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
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
                .help("暂停会取消所有尚未发送的预约")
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
            Picker("", selection: $tab) {
                Text("会话  \(monitor.snapshot.sessions.count)").tag(0)
                Text("记录").tag(1)
                Text("设置").tag(2)
            }.labelsHidden().pickerStyle(.segmented)

            Group {
                if tab == 0 {
                    sessions
                } else if tab == 1 {
                    VStack(spacing: 10) { history }
                } else {
                    ScrollView { settings.padding(3) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                Image(systemName: "clock")
                Text("默认 \(monitor.state.minutes) 分钟")
                Spacer()
                Text(monitor.state.automatic ? "自动处理已开" : "仅手动预约")
                Text("预约 \(monitor.state.armed.count)")
                Button("退出") { NSApp.terminate(nil) }.buttonStyle(.link).padding(.leading, 8)
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(width: size.dimensions.width, height: size.dimensions.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert(
            "预约本轮一次处理？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { s in
            Button("取消", role: .cancel) {}
            Button("预约一次") {
                if let live = monitor.visible.first(where: { $0.event == s.event && $0.phase.canArm }) {
                    monitor.state.arm(live, now: Date())
                    monitor.save()
                }
            }
        } message: { s in
            let method = s.client == .codex ? "Codex 原会话入队" : "DSH 只读调用"
            Text(
                "\(method) · \(s.key.suffix(6))\n完整匹配简单续跑或格式偏好后，等待 \(monitor.state.minutes) 分钟再发送「继续」或「Markdown」。新回复或审批会取消预约，可能消耗模型额度。"
            )
        }
    }

    private var sessions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ForEach(Client.allCases, id: \.self) { c in
                    HStack(spacing: 4) {
                        Circle().fill(monitor.snapshot.issues[c] == nil ? accent : Color.orange).frame(
                            width: 6, height: 6)
                        Text(c.rawValue)
                        Text("\(monitor.snapshot.counts[c,default:0])").foregroundStyle(.secondary)
                    }.font(.caption)
                }
                Spacer()
                Picker("", selection: $filter) {
                    ForEach(["活动与待办", "待处理", "进行中", "已预约", "全部会话"], id: \.self) { Text($0) }
                }.labelsHidden().fixedSize().controlSize(.small).onChange(of: filter) { _, _ in
                    page = 0
                    expanded = nil
                }
            }
            ForEach(Client.allCases, id: \.self) { c in
                if let s = monitor.snapshot.issues[c] {
                    Text("\(c.rawValue) · \(s)").font(.caption).foregroundStyle(.orange)
                }
            }
            let list =
                filter == "全部会话"
                ? monitor.snapshot.sessions.sorted { $0.changed > $1.changed }
                : monitor.visible.filter { s in
                    switch filter {
                    case "待处理": return s.phase.needsAttention
                    case "进行中": return s.phase == .running
                    case "已预约": return monitor.state.armed.contains(s.ticket)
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
                            Text(selected.phase.rawValue + " · " + explanation(selected))
                            if let info = selected.evidence {
                                Divider()
                                Text("判断依据").font(.headline)
                                Text(info.reason).fixedSize(horizontal: false, vertical: true)
                                if let when = info.askedAt {
                                    LabeledContent(
                                        "提问时间", value: when.formatted(date: .abbreviated, time: .standard))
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
                            if let d = monitor.state.deadlines[selected.event] {
                                Text("截止 " + d.formatted(date: .abbreviated, time: .standard)).foregroundStyle(
                                    .secondary)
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
                    Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(accent)
                    Text(monitor.lastScan == nil ? "正在检查会话" : "没有符合条件的会话").font(.headline)
                    Text("监控近 3 天的本机会话，每 20 秒刷新。").foregroundStyle(.secondary)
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

    private func explanation(_ s: Session) -> String {
        if monitor.state.spent.contains(s.ticket) { return "本轮已尝试发送，请查看记录" }
        if monitor.state.armed.contains(s.ticket) {
            if let reply = s.phase.reply { return "到时发送「\(reply)」" }
            return "已预约，等待本轮结束"
        }
        switch s.phase {
        case .done: return "已结束"
        case .stopped: return "已停止"
        case .pendingApproval: return "客户端报告审批待处理"
        case .approval: return "提问疑似涉及授权，请核对"
        case .choice: return "有选项待选择"
        case .followUp: return "请核对上下文后决定是否继续"
        case .question: return "需在原会话回答"
        case .failed, .stalled: return "请检查原会话状态"
        case .running: return "正在监控本轮进展"
        default: return "仅提醒，可预约一次"
        }
    }

    private func card(_ s: Session) -> some View {
        let armed = monitor.state.armed.contains(s.ticket)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(s.client.rawValue).font(.system(size: 11, weight: .semibold))
                Text(String(s.key.suffix(6))).font(.system(size: 11, design: .monospaced)).foregroundStyle(
                    .secondary)
                Spacer()
                if !monitor.state.spent.contains(s.ticket), let d = monitor.state.deadlines[s.event] {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(shortTime(d.timeIntervalSince(context.date)))
                            .font(.caption).monospacedDigit().foregroundStyle(armed ? accent : .secondary)
                    }
                }
                Text(s.phase.rawValue).foregroundStyle(s.phase.tint).font(.caption.weight(.semibold))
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
                Text(explanation(s)).foregroundStyle(armed ? accent : .secondary)
                Spacer()
                Button("详情") { expanded = s.event }.buttonStyle(.link)
                if armed {
                    Button("取消预约") {
                        monitor.state.cancel(s)
                        monitor.save()
                    }
                } else if s.phase.canArm && !monitor.state.hidden.contains(s.event)
                    && !monitor.state.spent.contains(s.ticket)
                {
                    Button("预约一次") { pending = s }.disabled(monitor.state.paused)
                }
                Button(s.client == .codex ? (s.phase == .pendingApproval ? "前往确认" : "打开会话") : "打开 DSH") {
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
                    armed ? accent : Color.secondary.opacity(0.15), lineWidth: 1))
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
                    Text("发送「\(row.action)」 · \(row.trigger)").font(.headline)
                    Text(row.result ?? "等待客户端结果或结果未记录，请在原会话核实").foregroundStyle(.secondary)
                    Divider()
                }
            }
        }.frame(maxWidth: .infinity)
    }
    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(
                "新出现的提问到时自动处理",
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
            Toggle("系统通知", isOn: Binding(get: { monitor.state.notify }, set: monitor.toggleNotifications))
                .toggleStyle(.switch)
            if !monitor.notificationHint.isEmpty { Text(monitor.notificationHint).foregroundStyle(.orange) }
            Divider()
            Text("如何使用").font(.headline)
            Text("仅处理启用后新出现的独立续跑提问和 Markdown / JSON 格式偏好，到时直接发送「继续」或「Markdown」。每轮至多一次，不连续自问自答。可能消耗模型额度。")
            Text("中断的会话会自动忽略。审批、业务选项和错误只提醒。暂停会取消预约。退出或睡眠期间不执行，恢复后重新核对。记录只显示代发操作及结果。")
                .foregroundStyle(.secondary)
            Button("显示已忽略的状态") {
                monitor.state.hidden.removeAll()
                monitor.save()
                monitor.refresh()
            }
        }.frame(maxWidth: .infinity, alignment: .leading).lineSpacing(3)
    }
}
