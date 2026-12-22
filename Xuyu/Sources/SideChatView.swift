import PhotosUI
import SwiftUI
import UIKit

// MARK: - 右侧抽屉（顶部切换：临时对话 ｜ 本对话目录）

private struct SubagentRecord: Identifiable, Equatable {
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
}

private struct SidePendingImage: Identifiable {
    let id = UUID()
    let thumbnail: Data
    var uploaded: FileAttachment?
    var failed: Bool = false
}

struct SideChatDrawer: View {
    @Environment(SettingsStore.self) private var settings

    let sideStore: SideChatStore
    let sessionKey: String
    let conversationID: String?
    let mainMessages: [ChatMessage]
    @Binding var selectedTab: RightPanelTab
    var inputFocused: FocusState<Bool>.Binding
    let onClose: () -> Void
    let onSendToMainQuote: (String) -> Void
    let onJumpToMainMessage: (String) -> Void

    @StateObject private var speech = SpeechRecognizer()
    @State private var textBeforeSpeech = ""
    @State private var isHoldRecording = false
    @State private var slideToCancel = false
    @State private var holdArmTask: Task<Void, Never>?
    @State private var dragStartedAt: Date?
    @State private var pendingImages: [SidePendingImage] = []
    @State private var photoPickerItem: PhotosPickerItem? = nil
    @State private var showPhotoPicker = false
    @State private var uploadError: String? = nil
    @State private var selectingText: SelectTextPayload? = nil
    @State private var expandedSubagentIDs: Set<String> = []

    private var messages: [ChatMessage] { sideStore.messages(for: sessionKey) }
    private var isBusy: Bool { sideStore.isBusy(for: sessionKey) }
    private var draftBinding: Binding<String> { sideStore.draftBinding(for: sessionKey) }
    private var quoteBinding: Binding<String?> { sideStore.quoteBinding(for: sessionKey) }

    private var trimmedQuote: String {
        (quoteBinding.wrappedValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasUploadingImage: Bool {
        pendingImages.contains { $0.uploaded == nil && !$0.failed }
    }

    private var readyImages: [FileAttachment] {
        pendingImages.compactMap(\.uploaded)
    }

    private var canSend: Bool {
        !isBusy && !hasUploadingImage && (
            !draftBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !trimmedQuote.isEmpty ||
            !readyImages.isEmpty
        )
    }

    private var outlineTurns: [(index: Int, user: ChatMessage, reply: ChatMessage?)] {
        var result: [(Int, ChatMessage, ChatMessage?)] = []
        var turnNo = 0
        for (idx, msg) in mainMessages.enumerated() where msg.role == .user {
            turnNo += 1
            let reply: ChatMessage? = (idx + 1 < mainMessages.count && mainMessages[idx + 1].role == .assistant)
                ? mainMessages[idx + 1]
                : nil
            result.append((turnNo, msg, reply))
        }
        return result
    }

    private var subagentRecords: [SubagentRecord] {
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
                if Self.isSubagentStep(step) {
                    agentSteps.append(step)
                    lastAgentID = step.id
                } else if let pid = step.parentID, !pid.isEmpty {
                    childMap[pid, default: []].append(step)
                } else if step.sub, let lid = lastAgentID {
                    childMap[lid, default: []].append(step)
                }
            }

            for step in agentSteps {
                let parsed = Self.parseSubagentInput(step.input)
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
                    running: step.running,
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

    private var runningSubagentCount: Int {
        subagentRecords.filter(\.running).count
    }

    private static func isSubagentStep(_ step: ToolStep) -> Bool {
        let n = step.name
        return n == "Agent" || n == "Task" || n.hasPrefix("Agent.") || n == "spawnAgent" || n == "collabAgentToolCall"
    }

    private static func parseSubagentInput(_ raw: String) -> (role: String?, model: String?, prompt: String?, description: String?) {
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

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)

            if selectedTab == .chat {
                chatTabContent
            } else if selectedTab == .outline {
                outlineTabContent
            } else {
                subagentsTabContent
            }
        }
        .background(Theme.sidebar.ignoresSafeArea())
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoPickerItem, matching: .images)
        .onChange(of: photoPickerItem) { _, item in
            guard let item else { return }
            photoPickerItem = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    await uploadImageData(data, filename: "SidePhoto_\(Int(Date().timeIntervalSince1970) % 100000).jpg")
                }
            }
        }
        .onChange(of: sessionKey) { _, _ in
            pendingImages.removeAll()
            speech.cancel()
            holdArmTask?.cancel()
            holdArmTask = nil
            dragStartedAt = nil
            isHoldRecording = false
            slideToCancel = false
        }
        .onChange(of: speech.resultPulse) { _, _ in
            let t = speech.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            let base = textBeforeSpeech
            let sep: String = {
                guard let last = base.last else { return "" }
                if last.isWhitespace || last.isNewline { return "" }
                return base.hasSuffix("，") || base.hasSuffix("。") ? "" : " "
            }()
            draftBinding.wrappedValue = base + sep + t
            textBeforeSpeech = draftBinding.wrappedValue
            inputFocused.wrappedValue = true
        }
        .alert("语音识别提示", isPresented: Binding(get: { speech.errorMessage != nil },
                                                set: { if !$0 { speech.errorMessage = nil } })) {
            if speech.canRetryLastAudio {
                Button("重试转写") {
                    speech.retryLastTranscription(config: settings.config, hint: draftBinding.wrappedValue)
                }
                Button("取消", role: .cancel) {
                    speech.cancel()
                }
            } else {
                Button("好", role: .cancel) {}
            }
        } message: {
            Text(speech.errorMessage ?? "")
        }
        .alert("图片上传失败", isPresented: Binding(get: { uploadError != nil }, set: { if !$0 { uploadError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(uploadError ?? "")
        }
        .sheet(item: $selectingText) { payload in
            TextSelectionSheet(payload: payload)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            // 极简双标签切换胶囊（临时对话 ｜ 目录）
            HStack(spacing: 2) {
                ForEach(RightPanelTab.allCases, id: \.self) { tab in
                    let active = (selectedTab == tab)
                    Button {
                        Haptics.selection()
                        if tab != .chat { inputFocused.wrappedValue = false }
                        withAnimation(.snappy(duration: 0.22)) {
                            selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(tab.title)
                                .font(.system(size: 12, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                            if tab == .outline && !outlineTurns.isEmpty {
                                Text("\(outlineTurns.count)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(active ? Theme.accent : Theme.tertiaryInk)
                            } else if tab == .subagents {
                                if runningSubagentCount > 0 {
                                    Circle()
                                        .fill(Theme.accent)
                                        .frame(width: 6, height: 6)
                                        .shimmer(true)
                                    Text("\(runningSubagentCount)")
                                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(Theme.accent)
                                } else if !subagentRecords.isEmpty {
                                    Text("\(subagentRecords.count)")
                                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(active ? Theme.accent : Theme.tertiaryInk)
                                }
                            }
                        }
                        .foregroundStyle(active ? Theme.ink : Theme.secondaryInk)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            active ? Theme.surface : Color.clear,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Theme.surfaceSubtle, in: Capsule())

            Spacer(minLength: 4)

            if selectedTab == .chat && (!messages.isEmpty || !trimmedQuote.isEmpty || !pendingImages.isEmpty) {
                Button {
                    Haptics.tap()
                    withAnimation(.snappy(duration: 0.2)) {
                        pendingImages.removeAll()
                        sideStore.clear(for: sessionKey, config: settings.config)
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .frame(width: 30, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空临时对话")
            }

            Button {
                Haptics.tap()
                inputFocused.wrappedValue = false
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭侧栏")
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    // MARK: - 标签 1：临时智能体对话

    private var chatTabContent: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    if messages.isEmpty {
                        VStack(spacing: 10) {
                            Spacer(minLength: 96)
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.system(size: 26, weight: .light))
                                .foregroundStyle(Theme.tertiaryInk)
                            Text("临时对话")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Theme.secondaryInk)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if inputFocused.wrappedValue { inputFocused.wrappedValue = false }
                        }
                    } else {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(messages, id: \.stableID) { msg in
                                SideChatRow(
                                    message: msg,
                                    isLast: msg.stableID == messages.last?.stableID,
                                    isStopping: sideStore.isStopping(msg.id, for: sessionKey),
                                    onSendToMainQuote: onSendToMainQuote
                                )
                                .id(msg.stableID)
                            }
                            Color.clear.frame(height: 12).id("side-bottom")
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .environment(\.textSelectionActions, TextSelectionActions(
                    onQuote: { snippet in
                        withAnimation(.snappy(duration: 0.2)) {
                            sideStore.setQuote(snippet, for: sessionKey)
                        }
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 80_000_000)
                            inputFocused.wrappedValue = true
                        }
                    },
                    onSideChat: nil,
                    onSelectText: { fullText in
                        selectingText = SelectTextPayload(
                            text: fullText,
                            onQuote: { snippet in
                                withAnimation(.snappy(duration: 0.2)) {
                                    sideStore.setQuote(snippet, for: sessionKey)
                                }
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 240_000_000)
                                    inputFocused.wrappedValue = true
                                }
                            },
                            onSideChat: nil
                        )
                    }
                ))
                .onChange(of: sideStore.updatePulse) { _, _ in
                    withAnimation(.snappy(duration: 0.25)) {
                        proxy.scrollTo("side-bottom", anchor: .bottom)
                    }
                }
            }

            inputArea
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 10)
        }
    }

    // MARK: - 标签 2：本对话目录（一键定位到任意一轮）

    private var outlineTabContent: some View {
        ScrollView {
            if outlineTurns.isEmpty {
                VStack(spacing: 10) {
                    Spacer(minLength: 96)
                    Image(systemName: "list.bullet")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(Theme.tertiaryInk)
                    Text("还没有对话轮次")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                }
                .frame(maxWidth: .infinity)
            } else {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(outlineTurns, id: \.user.stableID) { item in
                        Button {
                            Haptics.selection()
                            onJumpToMainMessage(item.user.stableID)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(item.index)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Theme.accent)
                                    .frame(width: 22, height: 22)
                                    .background(Theme.accentSoft, in: Circle())
                                    .padding(.top, 1)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(outlinePreview(item.user))
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)

                                    HStack(spacing: 8) {
                                        Text(shortTime(item.user.date))
                                            .font(.system(size: 11))
                                            .foregroundStyle(Theme.tertiaryInk)

                                        if let rep = item.reply {
                                            if rep.isActive {
                                                Text("进行中")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundStyle(Theme.accent)
                                            } else if !rep.artifacts.isEmpty {
                                                Label("\(rep.artifacts.count) 产物", systemImage: "doc.richtext")
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(Theme.secondaryInk)
                                            }
                                        }
                                    }
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .padding(.top, 5)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.7)
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }
                        .buttonStyle(PressableStyle(scale: 0.98))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
    }

    // MARK: - 标签 3：子代理实时监控

    private var subagentsTabContent: some View {
        ScrollView {
            if subagentRecords.isEmpty {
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
                    ForEach(subagentRecords) { rec in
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
                            Text(shortTime(rec.turnDate))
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

    private func outlinePreview(_ msg: ChatMessage) -> String {
        let cleaned = msg.content
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !cleaned.isEmpty { return cleaned }
        if !msg.attachments.isEmpty {
            return "[\(msg.attachments.count) 个附件]"
        }
        return "（空消息）"
    }

    private func shortTime(_ date: Date) -> String {
        XuyuDateFormatters.shortDateTime(for: date)
    }

    // MARK: - 临时对话输入区（支持引用预览 + 选图/粘贴截图）

    private var inputArea: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !trimmedQuote.isEmpty {
                HStack(alignment: .center, spacing: 8) {
                    Capsule()
                        .fill(Theme.accent)
                        .frame(width: 2.5, height: 22)
                    Text(trimmedQuote)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        Haptics.tap()
                        withAnimation(.snappy(duration: 0.2)) {
                            quoteBinding.wrappedValue = nil
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14.5))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("移除引用")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Theme.surfaceSubtle.opacity(0.8), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.top, 9)
                .padding(.bottom, 2)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if !pendingImages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pendingImages) { item in
                            ZStack(alignment: .topTrailing) {
                                if let uiImg = UIImage(data: item.thumbnail) {
                                    Image(uiImage: uiImg)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 48, height: 48)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay {
                                            if item.uploaded == nil && !item.failed {
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .fill(Color.black.opacity(0.35))
                                                ProgressView()
                                                    .controlSize(.mini)
                                                    .tint(.white)
                                            } else if item.failed {
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .fill(Theme.destructive.opacity(0.55))
                                                Image(systemName: "exclamationmark.triangle.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                }
                                Button {
                                    Haptics.tap()
                                    pendingImages.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 15))
                                        .foregroundStyle(.white, Color.black.opacity(0.65))
                                }
                                .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if speech.isRecording && !isHoldRecording {
                sideRecordingBar
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            } else if speech.isTranscribing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.accent)
                    Text("AI 正在精准转写…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Spacer()
                    Button {
                        Haptics.tap()
                        speech.cancel()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.secondaryInk)
                            .frame(width: 28, height: 28)
                            .background(Theme.surfaceSubtle, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            } else {
                if isHoldRecording {
                    Text(slideToCancel ? "松手取消录音" : "松手转写 · 上滑取消")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(slideToCancel ? Color.white : Theme.secondaryInk)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(slideToCancel ? Theme.destructive : Theme.surfaceSubtle, in: Capsule())
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 8)
                }
                HStack(alignment: .bottom, spacing: 6) {
                    if isHoldRecording {
                        Circle()
                            .fill(Theme.destructive)
                            .frame(width: 6.5, height: 6.5)
                            .shimmer(true)
                            .padding(.leading, 12)
                            .padding(.bottom, 18)
                        HStack(alignment: .center, spacing: 2) {
                            ForEach(Array(speech.levels.suffix(18).enumerated()), id: \.offset) { _, lvl in
                                Capsule()
                                    .fill(slideToCancel ? Theme.destructive.opacity(0.65) : Theme.ink.opacity(0.35 + Double(lvl) * 0.65))
                                    .frame(width: 2.5, height: max(4, lvl * 20))
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .center)
                        .padding(.bottom, 6)
                        .animation(.easeOut(duration: 0.08), value: speech.levels)
                        Text(String(format: "%d:%02d", speech.elapsedSeconds / 60, speech.elapsedSeconds % 60))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(slideToCancel ? Theme.destructive : Theme.secondaryInk)
                            .padding(.bottom, 13)
                        sideMicButton
                    } else {
                        Menu {
                            Button {
                                Haptics.tap()
                                showPhotoPicker = true
                            } label: {
                                Label("从相册选图", systemImage: "photo")
                            }
                            if UIPasteboard.general.hasImages {
                                Button {
                                    pasteClipboardImage()
                                } label: {
                                    Label("粘贴剪贴板图片", systemImage: "doc.on.clipboard")
                                }
                            }
                        } label: {
                            Image(systemName: "photo.badge.plus")
                                .font(.system(size: 15.5, weight: .medium))
                                .foregroundStyle(Theme.secondaryInk)
                                .frame(width: 32, height: 32)
                                .contentShape(Circle())
                        }
                        .padding(.leading, 6)
                        .padding(.bottom, 6)
                        .accessibilityLabel("添加图片")

                        TextField("临时问一句…", text: draftBinding, axis: .vertical)
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.ink)
                            .tint(Theme.accent)
                            .lineLimit(1...5)
                            .focused(inputFocused)
                            .padding(.vertical, 10)

                        if hasUploadingImage {
                            ProgressView()
                                .controlSize(.small)
                                .tint(Theme.accent)
                                .frame(width: 32, height: 32)
                                .padding(.trailing, 7)
                                .padding(.bottom, 6)
                        } else if isBusy {
                            Button {
                                Haptics.tap()
                                sideStore.stop(for: sessionKey, config: settings.config)
                            } label: {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Theme.surface)
                                    .frame(width: 32, height: 32)
                                    .background(Theme.ink, in: Circle())
                            }
                            .buttonStyle(PressableStyle(scale: 0.92))
                            .padding(.trailing, 7)
                            .padding(.bottom, 6)
                            .accessibilityLabel("停止")
                        } else if canSend {
                            Button {
                                triggerSend()
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(Theme.onAccent)
                                    .frame(width: 32, height: 32)
                                    .background(Theme.accent, in: Circle())
                            }
                            .buttonStyle(PressableStyle(scale: 0.92))
                            .padding(.trailing, 7)
                            .padding(.bottom, 6)
                            .accessibilityLabel("发送")
                        } else {
                            sideMicButton
                        }
                    }
                }
            }
        }
        .liquidGlassCard(cornerRadius: 22, focused: inputFocused.wrappedValue, interactive: false)
        .animation(.snappy(duration: 0.2), value: trimmedQuote.isEmpty)
        .animation(.snappy(duration: 0.2), value: pendingImages.count)
        .animation(.snappy(duration: 0.2), value: canSend)
        .animation(.snappy(duration: 0.2), value: isBusy)
        .animation(.snappy(duration: 0.2), value: speech.state)
    }

    private var sideMicButton: some View {
        Image(systemName: isHoldRecording ? (slideToCancel ? "xmark" : "mic.fill") : "mic")
            .font(.system(size: isHoldRecording ? 14 : 15, weight: isHoldRecording ? .bold : .medium))
            .foregroundStyle(isHoldRecording ? Color.white : Theme.ink)
            .frame(width: 32, height: 32)
            .background(
                isHoldRecording
                    ? (slideToCancel ? Theme.destructive : Theme.accent)
                    : Color.clear,
                in: Circle()
            )
            .scaleEffect(isHoldRecording ? 1.1 : 1.0)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragStartedAt == nil {
                            dragStartedAt = Date()
                            slideToCancel = false
                            holdArmTask?.cancel()
                            holdArmTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 200_000_000)
                                guard !Task.isCancelled, dragStartedAt != nil, !speech.isActive else { return }
                                isHoldRecording = true
                                Haptics.tap()
                                inputFocused.wrappedValue = false
                                textBeforeSpeech = draftBinding.wrappedValue
                                speech.start(config: settings.config, hint: textBeforeSpeech)
                            }
                        }
                        if isHoldRecording {
                            let shouldCancel = value.translation.height < -48
                            if shouldCancel != slideToCancel {
                                slideToCancel = shouldCancel
                                Haptics.selection()
                            }
                        }
                    }
                    .onEnded { _ in
                        let wasHold = isHoldRecording
                        let shouldCancel = slideToCancel
                        holdArmTask?.cancel()
                        holdArmTask = nil
                        dragStartedAt = nil
                        isHoldRecording = false
                        slideToCancel = false
                        if wasHold {
                            if shouldCancel {
                                Haptics.soft()
                                speech.cancel()
                            } else {
                                Haptics.tap()
                                speech.finishAndTranscribe(config: settings.config, hint: textBeforeSpeech)
                            }
                        } else if !speech.isActive {
                            Haptics.tap()
                            inputFocused.wrappedValue = false
                            textBeforeSpeech = draftBinding.wrappedValue
                            speech.start(config: settings.config, hint: textBeforeSpeech)
                        }
                    }
            )
            .padding(.trailing, 7)
            .padding(.bottom, 6)
            .animation(.snappy(duration: 0.16), value: isHoldRecording)
            .animation(.snappy(duration: 0.16), value: slideToCancel)
            .accessibilityLabel("AI 语音输入")
    }

    private var sideRecordingBar: some View {
        let dur = String(format: "%d:%02d", speech.elapsedSeconds / 60, speech.elapsedSeconds % 60)
        return HStack(spacing: 8) {
            Button {
                Haptics.tap()
                speech.cancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(width: 32, height: 32)
                    .background(Theme.surfaceSubtle, in: Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            Circle()
                .fill(Theme.destructive)
                .frame(width: 6.5, height: 6.5)
                .shimmer(true)
            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(speech.levels.suffix(18).enumerated()), id: \.offset) { _, lvl in
                    Capsule()
                        .fill(Theme.ink.opacity(0.35 + Double(lvl) * 0.65))
                        .frame(width: 2.5, height: max(4, lvl * 20))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .center)
            .animation(.easeOut(duration: 0.08), value: speech.levels)
            Text(dur)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.secondaryInk)
                .frame(minWidth: 32, alignment: .trailing)
            Button {
                Haptics.tap()
                speech.finishAndTranscribe(config: settings.config, hint: textBeforeSpeech)
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(width: 32, height: 32)
                    .background(Theme.accent, in: Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
        }
    }

    private func pasteClipboardImage() {
        guard let img = UIPasteboard.general.image else { return }
        let jpg = img.jpegData(compressionQuality: 0.86)
        guard let data = jpg ?? img.pngData() else { return }
        let ext = jpg != nil ? "jpg" : "png"
        Haptics.tap()
        Task {
            await uploadImageData(data, filename: "SidePaste_\(Int(Date().timeIntervalSince1970) % 100000).\(ext)")
        }
    }

    private func uploadImageData(_ raw: Data, filename: String) async {
        let compressed: Data
        let mime: String
        if let uiImg = UIImage(data: raw), let jpg = uiImg.jpegData(compressionQuality: 0.84) {
            compressed = jpg
            mime = "image/jpeg"
        } else {
            compressed = raw
            mime = filename.hasSuffix(".png") ? "image/png" : "image/jpeg"
        }
        let item = SidePendingImage(thumbnail: compressed)
        let itemID = item.id
        pendingImages.append(item)
        let ephID = sideStore.ephemeralConvID(for: sessionKey)
        do {
            let uploaded = try await BackendAPI.uploadFile(
                data: compressed,
                filename: filename,
                mime: mime,
                conversationID: ephID,
                config: settings.config
            )
            if let idx = pendingImages.firstIndex(where: { $0.id == itemID }) {
                pendingImages[idx].uploaded = uploaded
            }
        } catch {
            if let idx = pendingImages.firstIndex(where: { $0.id == itemID }) {
                pendingImages[idx].failed = true
            }
            uploadError = error.localizedDescription
        }
    }

    private func triggerSend() {
        guard canSend else { return }
        Haptics.send()
        inputFocused.wrappedValue = false
        let atts = readyImages
        pendingImages.removeAll()
        sideStore.send(
            for: sessionKey,
            attachments: atts,
            parentConversationID: conversationID,
            config: settings.config
        )
    }
}

private struct SideChatRow: View {
    let message: ChatMessage
    let isLast: Bool
    let isStopping: Bool
    let onSendToMainQuote: (String) -> Void
    @Environment(\.textSelectionActions) private var selectionActions
    @State private var copied = false

    private var copyText: String {
        message.content.hiddenStripped
    }

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 32)
                VStack(alignment: .trailing, spacing: 6) {
                    if !message.attachments.isEmpty {
                        UserAttachmentsView(attachments: message.attachments)
                    }
                    if !message.content.isEmpty {
                        Text(message.content)
                            .font(.system(size: 15))
                            .foregroundStyle(Theme.ink)
                            .lineSpacing(3)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .contextMenu {
                                Button {
                                    UIPasteboard.general.string = message.content
                                    Haptics.success()
                                } label: { Label("复制", systemImage: "doc.on.doc") }

                                if let onSelectText = selectionActions.onSelectText {
                                    Button {
                                        Haptics.tap()
                                        onSelectText(message.content)
                                    } label: { Label("选择文字", systemImage: "text.cursor") }
                                }

                                Button {
                                    Haptics.tap()
                                    onSendToMainQuote(message.content)
                                } label: { Label("带回主对话", systemImage: "arrow.uturn.left") }
                            }
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                AssistantBody(message: message, stopping: isStopping)

                if !message.isActive && !copyText.isEmpty {
                    HStack(spacing: 12) {
                        Button {
                            UIPasteboard.general.string = copyText
                            Haptics.success()
                            copied = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_200_000_000)
                                copied = false
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 12, weight: .medium))
                                if copied {
                                    Text("已复制")
                                        .font(.caption2.weight(.medium))
                                }
                            }
                            .foregroundStyle(copied ? Theme.accent : Theme.tertiaryInk)
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)

                        Button {
                            Haptics.tap()
                            selectionActions.onSelectText?(copyText)
                        } label: {
                            Image(systemName: "text.cursor")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Theme.tertiaryInk)
                                .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("选择文字")

                        Button {
                            Haptics.tap()
                            onSendToMainQuote(copyText)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.uturn.left")
                                    .font(.system(size: 11.5, weight: .medium))
                                Text("带回主对话")
                                    .font(.caption2.weight(.medium))
                            }
                            .foregroundStyle(Theme.tertiaryInk)
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)

                        if isLast, let summary = message.stats?.summary, !summary.isEmpty {
                            Text(summary)
                                .font(.caption2)
                                .foregroundStyle(Theme.tertiaryInk)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 0)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeOut(duration: 0.24), value: message.status)
        }
    }
}
