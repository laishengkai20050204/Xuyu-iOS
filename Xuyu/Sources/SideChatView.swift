import Observation
import SwiftUI

// MARK: - 临时对话内存状态（跟随主对话隔离，不落盘、不污染主对话）

struct SideChatMessage: Identifiable, Equatable {
    enum Role: String, Equatable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    var content: String
    var isStreaming: Bool = false
    var errorText: String? = nil

    init(id: UUID = UUID(), role: Role, content: String, isStreaming: Bool = false, errorText: String? = nil) {
        self.id = id
        self.role = role
        self.content = content
        self.isStreaming = isStreaming
        self.errorText = errorText
    }
}

struct SideChatSession: Equatable {
    var messages: [SideChatMessage] = []
    var draft: String = ""
    var quotedText: String? = nil
    var isStreaming: Bool = false
}

@MainActor
@Observable
final class SideChatStore {
    private var sessions: [String: SideChatSession] = [:]
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

    func session(for key: String) -> SideChatSession {
        sessions[key] ?? SideChatSession()
    }

    func messages(for key: String) -> [SideChatMessage] {
        sessions[key]?.messages ?? []
    }

    func isStreaming(for key: String) -> Bool {
        sessions[key]?.isStreaming ?? false
    }

    func hasActivity(for key: String) -> Bool {
        guard let s = sessions[key] else { return false }
        let q = (s.quotedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !s.messages.isEmpty || s.isStreaming || !q.isEmpty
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

    func send(for key: String, conversationID: String?, config: APIConfig) {
        var s = sessions[key] ?? SideChatSession()
        guard !s.isStreaming else { return }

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

        let userMsg = SideChatMessage(role: .user, content: userText)
        let asstID = UUID()
        let asstMsg = SideChatMessage(id: asstID, role: .assistant, content: "", isStreaming: true)

        s.draft = ""
        s.quotedText = nil
        s.messages.append(userMsg)
        s.messages.append(asstMsg)
        s.isStreaming = true
        sessions[key] = s

        let payloadHistory: [SideChatTurnPayload] = s.messages
            .filter { !$0.isStreaming && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { SideChatTurnPayload(role: $0.role.rawValue, content: $0.content) }

        tasks[key]?.cancel()
        tasks[key] = Task { [weak self] in
            guard let self else { return }
            do {
                try await BackendAPI.streamSideChat(
                    conversationID: conversationID,
                    messages: payloadHistory,
                    config: config
                ) { [weak self] delta in
                    self?.appendDelta(delta, messageID: asstID, key: key)
                }
                self.finish(messageID: asstID, key: key, error: nil)
            } catch is CancellationError {
                self.finish(messageID: asstID, key: key, error: nil)
            } catch {
                self.finish(messageID: asstID, key: key, error: error.localizedDescription)
            }
        }
    }

    func stop(for key: String) {
        tasks[key]?.cancel()
        tasks.removeValue(forKey: key)
        guard var s = sessions[key] else { return }
        s.isStreaming = false
        for i in s.messages.indices where s.messages[i].isStreaming {
            s.messages[i].isStreaming = false
        }
        sessions[key] = s
    }

    func clear(for key: String) {
        tasks[key]?.cancel()
        tasks.removeValue(forKey: key)
        sessions.removeValue(forKey: key)
    }

    func clearAll() {
        for t in tasks.values { t.cancel() }
        tasks.removeAll()
        sessions.removeAll()
    }

    private func appendDelta(_ delta: String, messageID: UUID, key: String) {
        guard var s = sessions[key],
              let idx = s.messages.firstIndex(where: { $0.id == messageID }) else { return }
        s.messages[idx].content.append(delta)
        sessions[key] = s
    }

    private func finish(messageID: UUID, key: String, error: String?) {
        tasks.removeValue(forKey: key)
        guard var s = sessions[key] else { return }
        s.isStreaming = false
        if let idx = s.messages.firstIndex(where: { $0.id == messageID }) {
            s.messages[idx].isStreaming = false
            if let error, !error.isEmpty {
                s.messages[idx].errorText = error
            } else if s.messages[idx].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                s.messages.remove(at: idx)
            }
        }
        sessions[key] = s
    }
}

// MARK: - 右侧滑出临时对话抽屉（未来可扩展为多功能右侧面板）

struct SideChatDrawer: View {
    @Environment(SettingsStore.self) private var settings

    let sideStore: SideChatStore
    let sessionKey: String
    let conversationID: String?
    var inputFocused: FocusState<Bool>.Binding
    let onClose: () -> Void
    let onSendToMainQuote: (String) -> Void

    private var messages: [SideChatMessage] { sideStore.messages(for: sessionKey) }
    private var isStreaming: Bool { sideStore.isStreaming(for: sessionKey) }
    private var draftBinding: Binding<String> { sideStore.draftBinding(for: sessionKey) }
    private var quoteBinding: Binding<String?> { sideStore.quoteBinding(for: sessionKey) }

    private var trimmedQuote: String {
        (quoteBinding.wrappedValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        !isStreaming && (!draftBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !trimmedQuote.isEmpty)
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
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(messages) { msg in
                                SideChatRow(
                                    message: msg,
                                    onSendToMainQuote: onSendToMainQuote
                                )
                                .id(msg.id)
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
                .onChange(of: messages.count) { _, _ in
                    withAnimation(.snappy(duration: 0.25)) {
                        proxy.scrollTo("side-bottom", anchor: .bottom)
                    }
                }
                .onChange(of: messages.last?.content.count ?? 0) { _, _ in
                    if isStreaming {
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
                        sideStore.clear(for: sessionKey)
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

                if isStreaming {
                    Button {
                        Haptics.tap()
                        sideStore.stop(for: sessionKey)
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
        .animation(.snappy(duration: 0.2), value: isStreaming)
    }

    private func triggerSend() {
        guard canSend else { return }
        Haptics.send()
        inputFocused.wrappedValue = false
        sideStore.send(for: sessionKey, conversationID: conversationID, config: settings.config)
    }
}

private struct SideChatRow: View {
    let message: SideChatMessage
    let onSendToMainQuote: (String) -> Void
    @State private var copied = false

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
                if message.isStreaming {
                    if message.content.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Theme.accent)
                            Text("正在思考…")
                                .font(.footnote)
                                .foregroundStyle(Theme.tertiaryInk)
                        }
                    } else {
                        Text(message.content)
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.ink)
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    if !message.content.isEmpty {
                        MarkdownText(text: message.content)
                            .equatable()
                    }

                    if let err = message.errorText, !err.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(.top, 2)
                            Text(err)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    if !message.content.isEmpty {
                        HStack(spacing: 12) {
                            Button {
                                UIPasteboard.general.string = message.content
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
                                onSendToMainQuote(message.content)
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

                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
