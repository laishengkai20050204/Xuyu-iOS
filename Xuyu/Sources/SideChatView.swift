import Observation
import SwiftUI

// MARK: - 临时智能体对话状态（与主对话共享智能体引擎 + 非流式 ETag 304 轮询，短生命周期不进历史列表）

struct SideChatSession: Equatable {
    var ephemeralConvID: String = SideChatSession.newEphemeralID()
    var messages: [ChatMessage] = []
    var draft: String = ""
    var quotedText: String? = nil
    var stopping: Set<String> = []

    var activeReply: ChatMessage? {
        messages.last { $0.role == .assistant && $0.isActive }
    }

    var isBusy: Bool {
        activeReply != nil
    }

    static func newEphemeralID() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "side_" + String(hex.prefix(14))
    }
}

@MainActor
@Observable
final class SideChatStore {
    private var sessions: [String: SideChatSession] = [:]
    private(set) var updatePulse: Int = 0
    @ObservationIgnored private var pollers: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    func messages(for key: String) -> [ChatMessage] {
        sessions[key]?.messages ?? []
    }

    func isBusy(for key: String) -> Bool {
        sessions[key]?.isBusy ?? false
    }

    func isStopping(_ messageID: String, for key: String) -> Bool {
        sessions[key]?.stopping.contains(messageID) ?? false
    }

    func hasActivity(for key: String) -> Bool {
        guard let s = sessions[key] else { return false }
        let q = (s.quotedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !s.messages.isEmpty || s.isBusy || !q.isEmpty
    }

    func draftBinding(for key: String) -> Binding<String> {
        Binding(
            get: { self.sessions[key]?.draft ?? "" },
            set: { newValue in
                var s = self.sessions[key] ?? SideChatSession()
                s.draft = newValue
                self.sessions[key] = s
            }
        )
    }

    func quoteBinding(for key: String) -> Binding<String?> {
        Binding(
            get: { self.sessions[key]?.quotedText },
            set: { newValue in
                var s = self.sessions[key] ?? SideChatSession()
                let cleaned = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                s.quotedText = (cleaned?.isEmpty == false) ? cleaned : nil
                self.sessions[key] = s
            }
        )
    }

    func setQuote(_ text: String, for key: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var s = sessions[key] ?? SideChatSession()
        s.quotedText = cleaned
        sessions[key] = s
    }

    func send(for key: String, parentConversationID: String?, config: APIConfig) {
        var s = sessions[key] ?? SideChatSession()
        guard !s.isBusy else { return }

        let rawDraft = s.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawQuote = (s.quotedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawDraft.isEmpty || !rawQuote.isEmpty else { return }

        let userText: String
        if !rawQuote.isEmpty {
            let quotedBlock = rawQuote
                .components(separatedBy: .newlines)
                .map { "> \($0)" }
                .joined(separator: "\n")
            userText = rawDraft.isEmpty ? quotedBlock : "\(quotedBlock)\n\n\(rawDraft)"
        } else {
            userText = rawDraft
        }

        let userTempID = "side-u-" + UUID().uuidString
        let asstTempID = "side-a-" + UUID().uuidString
        let ephConvID = s.ephemeralConvID

        let localUser = ChatMessage(
            id: userTempID,
            clientID: userTempID,
            role: .user,
            content: userText,
            status: "done",
            model: config.model
        )
        let localAsst = ChatMessage(
            id: asstTempID,
            clientID: asstTempID,
            role: .assistant,
            content: "",
            status: "running",
            model: config.model,
            progress: RunProgress(label: "正在启动…", stepCount: 0, elapsedMs: 0)
        )

        s.draft = ""
        s.quotedText = nil
        s.messages.append(localUser)
        s.messages.append(localAsst)
        sessions[key] = s
        updatePulse &+= 1

        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await BackendAPI.send(
                    userText,
                    attachments: [],
                    referencedArtifactIDs: [],
                    conversationID: ephConvID,
                    ephemeral: true,
                    parentConversationID: parentConversationID,
                    config: config
                )
                guard var cur = self.sessions[key], cur.ephemeralConvID == ephConvID else { return }
                var srvUser = res.user
                srvUser.clientID = userTempID
                var srvAsst = res.assistant
                srvAsst.clientID = asstTempID
                if let ui = cur.messages.firstIndex(where: { $0.clientID == userTempID }) {
                    cur.messages[ui] = srvUser
                }
                if let ai = cur.messages.firstIndex(where: { $0.clientID == asstTempID }) {
                    cur.messages[ai] = srvAsst
                }
                self.sessions[key] = cur
                if let runID = srvAsst.runID, srvAsst.isActive {
                    self.startPolling(
                        key: key,
                        ephemeralConvID: ephConvID,
                        runID: runID,
                        asstClientID: asstTempID,
                        config: config
                    )
                }
            } catch {
                guard var cur = self.sessions[key], cur.ephemeralConvID == ephConvID else { return }
                if let ai = cur.messages.firstIndex(where: { $0.clientID == asstTempID }) {
                    cur.messages[ai].status = "error"
                    cur.messages[ai].errorText = error.localizedDescription
                }
                self.sessions[key] = cur
                self.updatePulse &+= 1
            }
        }
    }

    func stop(for key: String, config: APIConfig) {
        guard var s = sessions[key], let active = s.activeReply, let runID = active.runID else { return }
        s.stopping.insert(active.id)
        sessions[key] = s
        Task {
            try? await BackendAPI.stop(runID: runID, config: config)
        }
    }

    func clear(for key: String, config: APIConfig?) {
        pollers[key]?.task.cancel()
        pollers.removeValue(forKey: key)
        let old = sessions.removeValue(forKey: key)
        if let ephID = old?.ephemeralConvID, let config, config.hasAccessCode, !(old?.messages.isEmpty ?? true) {
            Task {
                try? await BackendAPI.delete(ephID, config: config)
            }
        }
    }

    func clearAll(config: APIConfig?) {
        for p in pollers.values { p.task.cancel() }
        pollers.removeAll()
        let olds = Array(sessions.values)
        sessions.removeAll()
        if let config, config.hasAccessCode {
            for s in olds where !s.messages.isEmpty {
                let ephID = s.ephemeralConvID
                Task {
                    try? await BackendAPI.delete(ephID, config: config)
                }
            }
        }
    }

    // MARK: - 与主对话一致的轻量 ETag 304 快照轮询

    private func startPolling(
        key: String,
        ephemeralConvID: String,
        runID: String,
        asstClientID: String,
        config: APIConfig
    ) {
        pollers[key]?.task.cancel()
        let token = UUID()
        let task = Task { [weak self] in
            var etag: String? = nil
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let result = try await BackendAPI.pollRun(runID: runID, etag: etag, config: config)
                    failures = 0
                    guard var cur = self.sessions[key], cur.ephemeralConvID == ephemeralConvID else { return }
                    switch result {
                    case .notModified:
                        break
                    case .active(let status, let progress, let trace, let artifacts, let cards, let nextEtag):
                        etag = nextEtag ?? etag
                        if let idx = cur.messages.firstIndex(where: { $0.clientID == asstClientID }) {
                            var m = cur.messages[idx]
                            let traceChanged = m.trace.count != trace.count || m.artifacts.count != artifacts.count || m.cards.count != cards.count
                            m.status = status
                            m.progress = progress
                            m.trace = trace
                            m.artifacts = artifacts
                            m.cards = cards
                            cur.messages[idx] = m
                            self.sessions[key] = cur
                            if traceChanged {
                                self.updatePulse &+= 1
                            }
                        }
                    case .finished(let status, let finalMsg, let error, _):
                        if let idx = cur.messages.firstIndex(where: { $0.clientID == asstClientID }) {
                            let oldID = cur.messages[idx].id
                            if var m = finalMsg {
                                m.clientID = asstClientID
                                cur.messages[idx] = m
                            } else {
                                cur.messages[idx].status = status
                                cur.messages[idx].errorText = error
                            }
                            cur.stopping.remove(oldID)
                            if let newID = finalMsg?.id { cur.stopping.remove(newID) }
                        }
                        self.sessions[key] = cur
                        self.updatePulse &+= 1
                        if self.pollers[key]?.token == token {
                            self.pollers.removeValue(forKey: key)
                        }
                        return
                    }
                } catch is CancellationError {
                    return
                } catch {
                    failures += 1
                    if failures >= 16 {
                        if var cur = self.sessions[key], cur.ephemeralConvID == ephemeralConvID,
                           let idx = cur.messages.firstIndex(where: { $0.clientID == asstClientID }) {
                            cur.messages[idx].status = "error"
                            cur.messages[idx].errorText = error.localizedDescription
                            self.sessions[key] = cur
                            self.updatePulse &+= 1
                        }
                        if self.pollers[key]?.token == token {
                            self.pollers.removeValue(forKey: key)
                        }
                        return
                    }
                }
                let delayMs: UInt64 = failures == 0 ? 500 : min(UInt64(failures) * 1000, 4000)
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }
        }
        pollers[key] = (token, task)
    }
}

// MARK: - 右侧滑出临时对话抽屉（与主对话共用智能体引擎与 AssistantBody 渲染）

struct SideChatDrawer: View {
    @Environment(SettingsStore.self) private var settings

    let sideStore: SideChatStore
    let sessionKey: String
    let conversationID: String?
    var inputFocused: FocusState<Bool>.Binding
    let onClose: () -> Void
    let onSendToMainQuote: (String) -> Void

    private var messages: [ChatMessage] { sideStore.messages(for: sessionKey) }
    private var isBusy: Bool { sideStore.isBusy(for: sessionKey) }
    private var draftBinding: Binding<String> { sideStore.draftBinding(for: sessionKey) }
    private var quoteBinding: Binding<String?> { sideStore.quoteBinding(for: sessionKey) }

    private var trimmedQuote: String {
        (quoteBinding.wrappedValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        !isBusy && (!draftBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !trimmedQuote.isEmpty)
    }

    private var modelBadge: String {
        guard !settings.model.isEmpty else { return "" }
        return ModelNameFormatter.compactPillName(for: settings.model, fallbackLabel: settings.label(settings.model))
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)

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
                    onSideChat: nil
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
        .background(Theme.sidebar.ignoresSafeArea())
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text("临时对话")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                if !modelBadge.isEmpty {
                    Text(modelBadge)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.tertiaryInk)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if !messages.isEmpty || !trimmedQuote.isEmpty {
                Button {
                    Haptics.tap()
                    withAnimation(.snappy(duration: 0.2)) {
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
            .accessibilityLabel("关闭临时对话")
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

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

            HStack(alignment: .bottom, spacing: 8) {
                TextField("临时问一句…", text: draftBinding, axis: .vertical)
                    .font(.system(size: 15.5))
                    .foregroundStyle(Theme.ink)
                    .tint(Theme.accent)
                    .lineLimit(1...5)
                    .focused(inputFocused)
                    .padding(.leading, 14)
                    .padding(.vertical, 10)

                if isBusy {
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
                } else {
                    Button {
                        triggerSend()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(canSend ? .white : Theme.tertiaryInk)
                            .frame(width: 32, height: 32)
                            .background(canSend ? Theme.accent : Theme.surfaceSubtle, in: Circle())
                    }
                    .disabled(!canSend)
                    .buttonStyle(PressableStyle(scale: 0.92))
                    .padding(.trailing, 7)
                    .padding(.bottom, 6)
                    .accessibilityLabel("发送")
                }
            }
        }
        .liquidGlassCard(cornerRadius: 22, focused: inputFocused.wrappedValue, interactive: false)
        .animation(.snappy(duration: 0.2), value: trimmedQuote.isEmpty)
        .animation(.snappy(duration: 0.2), value: canSend)
        .animation(.snappy(duration: 0.2), value: isBusy)
    }

    private func triggerSend() {
        guard canSend else { return }
        Haptics.send()
        inputFocused.wrappedValue = false
        sideStore.send(for: sessionKey, parentConversationID: conversationID, config: settings.config)
    }
}

private struct SideChatRow: View {
    let message: ChatMessage
    let isLast: Bool
    let isStopping: Bool
    let onSendToMainQuote: (String) -> Void
    @State private var copied = false

    private var copyText: String {
        message.content.hiddenStripped
    }

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 32)
                SelectableTextView(
                    plainText: message.content,
                    font: .systemFont(ofSize: 15),
                    color: Theme.ink,
                    lineSpacing: 3,
                    fillsWidth: false
                )
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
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
