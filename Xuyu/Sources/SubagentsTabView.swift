import SwiftUI
import UIKit

// MARK: - 子代理记录模型与提取工具（供右侧抽屉与顶部角标共用）

struct SubagentRecord: Identifiable, Equatable {
    let id: String
    let stepID: String
    let turnIndex: Int
    let userStableID: String
    let turnDate: Date
    let title: String
    let role: String?
    let model: String?
    let prompt: String?
    let result: String?
    let running: Bool
    let failed: Bool
    let children: [ToolStep]

    static func isSubagentName(_ name: String?) -> Bool {
        guard let n = name else { return false }
        return n == "Agent" || n == "Task" || n.hasPrefix("Agent.") || n == "spawnAgent" || n == "collabAgentToolCall"
    }

    static func hasRunning(in messages: [ChatMessage]) -> Bool {
        messages.contains { m in
            guard m.role == .assistant && m.isActive else { return false }
            return m.trace.contains { t in
                t.kind == "step" && (t.running ?? false) && isSubagentName(t.name)
            }
        }
    }

    static func extract(from mainMessages: [ChatMessage]) -> [SubagentRecord] {
        var records: [SubagentRecord] = []
        var turnNo = 0
        for (idx, msg) in mainMessages.enumerated() where msg.role == .user {
            turnNo += 1
            guard idx + 1 < mainMessages.count, mainMessages[idx + 1].role == .assistant else { continue }
            let reply = mainMessages[idx + 1]
            let steps: [ToolStep] = {
                let fromTrace = reply.trace.filter { $0.kind == "step" }.map(\.asToolStep)
                return fromTrace.isEmpty ? reply.steps : fromTrace
            }()
            guard !steps.isEmpty else { continue }

            var childMap: [String: [ToolStep]] = [:]
            var lastAgentID: String?
            var agentSteps: [ToolStep] = []

            for step in steps {
                if isSubagentName(step.name) {
                    agentSteps.append(step)
                    lastAgentID = step.id
                } else if let pid = step.parentID, !pid.isEmpty {
                    childMap[pid, default: []].append(step)
                } else if step.sub, let lid = lastAgentID {
                    childMap[lid, default: []].append(step)
                }
            }

            for step in agentSteps {
                let parsed = parseInput(step.input)
                let title = parsed.description
                    ?? (step.detail.isEmpty ? (parsed.role ?? "子代理任务") : step.detail)
                records.append(SubagentRecord(
                    id: "\(reply.id)-\(step.id)",
                    stepID: step.id,
                    turnIndex: turnNo,
                    userStableID: msg.stableID,
                    turnDate: msg.date,
                    title: title,
                    role: parsed.role,
                    model: parsed.model,
                    prompt: parsed.prompt,
                    result: step.result,
                    running: reply.isActive && step.running,
                    failed: step.failed,
                    children: childMap[step.id] ?? []
                ))
            }
        }
        // 运行中的优先，其次按轮次倒序（最新在上）
        return records.sorted {
            if $0.running != $1.running { return $0.running && !$1.running }
            return $0.turnIndex > $1.turnIndex
        }
    }

    private static func parseInput(_ raw: String) -> (role: String?, model: String?, prompt: String?, description: String?) {
        guard !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil, nil, nil)
        }
        func clean(_ keys: String...) -> String? {
            for k in keys {
                if let s = (dict[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    return s
                }
            }
            return nil
        }
        return (
            role: clean("subagent_type", "role", "tool"),
            model: clean("model"),
            prompt: clean("prompt"),
            description: clean("description")
        )
    }
}

// MARK: - 右侧抽屉「子代理」实时监控视图

struct SubagentsTabView: View {
    let records: [SubagentRecord]
    let onJumpToMainMessage: (String) -> Void

    @State private var expandedSubagentIDs: Set<String> = []

    var body: some View {
        ScrollView {
            if records.isEmpty {
                VStack(spacing: 10) {
                    Spacer(minLength: 96)
                    Image(systemName: "person.2")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(Theme.tertiaryInk)
                    Text("当前对话暂无子代理")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Text("当主智能体并行派出子代理调研或写代码时，这里会实时显示它们的任务、工具调用与结果。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.tertiaryInk)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity)
            } else {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(records) { rec in
                        subagentCard(rec)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
    }

    private func subagentCard(_ rec: SubagentRecord) -> some View {
        let isExpanded = rec.running || expandedSubagentIDs.contains(rec.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                Haptics.selection()
                withAnimation(.snappy(duration: 0.2)) {
                    if expandedSubagentIDs.contains(rec.id) {
                        expandedSubagentIDs.remove(rec.id)
                    } else {
                        expandedSubagentIDs.insert(rec.id)
                    }
                }
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    Group {
                        if rec.running {
                            Circle()
                                .fill(Theme.accent)
                                .frame(width: 8, height: 8)
                                .shimmer(true)
                                .padding(.top, 5)
                        } else if rec.failed {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.destructive)
                                .padding(.top, 1)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.success)
                                .padding(.top, 1)
                        }
                    }
                    .frame(width: 16)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(rec.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(isExpanded ? 4 : 2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            if let role = rec.role, !role.isEmpty {
                                Text(role)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(Theme.secondaryInk)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Theme.surfaceSubtle, in: Capsule())
                            }
                            if let model = rec.model, !model.isEmpty {
                                Text(model.components(separatedBy: "/").last ?? model)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .lineLimit(1)
                            }
                            Text(XuyuDateFormatters.shortDateTime(for: rec.turnDate))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(Theme.tertiaryInk)
                        }
                    }

                    Spacer(minLength: 4)

                    Button {
                        Haptics.selection()
                        onJumpToMainMessage(rec.userStableID)
                    } label: {
                        Text("#\(rec.turnIndex)")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(Theme.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("跳转到第 \(rec.turnIndex) 轮")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Rectangle()
                    .fill(Theme.hairline)
                    .frame(height: 0.6)
                    .padding(.horizontal, 12)

                VStack(alignment: .leading, spacing: 8) {
                    if let prompt = rec.prompt, !prompt.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("任务指令")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                            Text(prompt)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Theme.secondaryInk)
                                .lineLimit(6)
                        }
                    }

                    if !rec.children.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("子工具步骤（\(rec.children.count)）")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                            ForEach(rec.children) { child in
                                HStack(spacing: 6) {
                                    if child.running {
                                        ProgressView().controlSize(.mini).tint(Theme.accent)
                                    } else {
                                        Image(systemName: child.failed ? "xmark" : "checkmark")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundStyle(child.failed ? Theme.destructive : Theme.tertiaryInk)
                                            .frame(width: 12)
                                    }
                                    Text(child.name)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(Theme.ink)
                                    if !child.detail.isEmpty {
                                        Text(child.detail)
                                            .font(.system(size: 11))
                                            .foregroundStyle(Theme.tertiaryInk)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }

                    if let res = rec.result?.trimmingCharacters(in: .whitespacesAndNewlines), !res.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("执行结果")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.tertiaryInk)
                                Spacer()
                                Button {
                                    UIPasteboard.general.string = res
                                    Haptics.success()
                                } label: {
                                    Label("复制", systemImage: "doc.on.doc")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.plain)
                            }
                            Text(res)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.secondaryInk)
                                .lineLimit(8)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(rec.running ? Theme.accent.opacity(0.32) : Theme.hairline, lineWidth: 0.8)
        }
    }
}
