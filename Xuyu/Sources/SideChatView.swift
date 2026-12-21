import Observation
import PhotosUI
import SwiftUI
import UIKit

// MARK: - 右侧抽屉模式（临时对话 | 本对话目录）

enum RightPanelTab: String, CaseIterable, Equatable {
    case chat
    case outline

    var title: String {
        switch self {
        case .chat: return "临时对话"
        case .outline: return "目录"
        }
    }

    var icon: String {
        switch self {
        case .chat: return "bubble.left.and.text.bubble.right"
        case .outline: return "list.bullet"
        }
    }
}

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

    func ephemeralConvID(for key: String) -> String {
        if let existing = sessions[key]?.ephemeralConvID {
            return existing
        }
        let s = SideChatSession()
        sessions[key] = s
        return s.ephemeralConvID
    }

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

    func setDraft(_ text: String, for key: String) {
        var s = sessions[key] ?? SideChatSession()
        s.draft = text
        sessions[key] = s
    }

    func send(
        for key: String,
        attachments: [FileAttachment] = [],
        parentConversationID: String?,
        config: APIConfig
    ) {
        var s = sessions[key] ?? SideChatSession()
        guard !s.isBusy else { return }

        let rawDraft = s.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawQuote = (s.quotedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawDraft.isEmpty || !rawQuote.isEmpty || !attachments.isEmpty else { return }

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
        let attIDs = attachments.map(\.id)

        let localUser = ChatMessage(
            id: userTempID,
            clientID: userTempID,
            role: .user,
            content: userText,
            status: "done",
            model: config.model,
            attachments: attachments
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
                    attachments: attIDs,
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

// MARK: - 右侧抽屉（顶部切换：临时对话 ｜ 本对话目录）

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

    @State private var pendingImages: [SidePendingImage] = []
    @State private var photoPickerItem: PhotosPickerItem? = nil
    @State private var showPhotoPicker = false
    @State private var uploadError: String? = nil
    @State private var selectingText: SelectTextPayload? = nil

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

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)

            if selectedTab == .chat {
                chatTabContent
            } else {
                outlineTabContent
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
                                .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                            if tab == .outline && !outlineTurns.isEmpty {
                                Text("\(outlineTurns.count)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(active ? Theme.accent : Theme.tertiaryInk)
                            }
                        }
                        .foregroundStyle(active ? Theme.ink : Theme.secondaryInk)
                        .padding(.horizontal, 10)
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
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "MM/dd HH:mm"
        return f.string(from: date)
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

            HStack(alignment: .bottom, spacing: 6) {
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
                } else {
                    Button {
                        triggerSend()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(canSend ? Theme.onAccent : Theme.tertiaryInk)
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
        .animation(.snappy(duration: 0.2), value: pendingImages.count)
        .animation(.snappy(duration: 0.2), value: canSend)
        .animation(.snappy(duration: 0.2), value: isBusy)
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
