import PhotosUI
import SwiftUI
import UIKit

// MARK: - 右侧抽屉（顶部切换：临时 ｜ 目录 ｜ 文件 ｜ 子代理）

struct SidePendingAttachment: Identifiable {
    let id = UUID()
    let filename: String
    let thumbnail: Data?
    var uploaded: FileAttachment?
    var failed: Bool = false
}

struct SideChatDrawer: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) var settings

    let sideStore: SideChatStore
    let sessionKey: String
    let conversationID: String?
    let mainMessages: [ChatMessage]
    @Binding var selectedTab: RightPanelTab
    var inputFocused: Binding<Bool>
    let onClose: () -> Void
    let onSendToMainQuote: (String) -> Void
    let onJumpToMainMessage: (String) -> Void

    @StateObject var speech = SpeechRecognizer()
    @State var textBeforeSpeech = ""
    @State var isHoldRecording = false
    @State var slideToCancel = false
    @State var holdArmTask: Task<Void, Never>?
    @State var dragStartedAt: Date?
    @State var pendingAttachments: [SidePendingAttachment] = []
    @State var photoPickerItem: PhotosPickerItem? = nil
    @State var showPhotoPicker = false
    @State var uploadError: String? = nil
    @State var clipboardJob: UUID? = nil
    @State private var selectingText: SelectTextPayload? = nil

    private var messages: [ChatMessage] { sideStore.messages(for: sessionKey) }
    var isBusy: Bool { sideStore.isBusy(for: sessionKey) }
    var draftBinding: Binding<String> { sideStore.draftBinding(for: sessionKey) }
    var quoteBinding: Binding<String?> { sideStore.quoteBinding(for: sessionKey) }

    var trimmedQuote: String {
        (quoteBinding.wrappedValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasUploadingAttachment: Bool {
        clipboardJob != nil || pendingAttachments.contains { $0.uploaded == nil && !$0.failed }
    }

    var readyAttachments: [FileAttachment] {
        pendingAttachments.compactMap(\.uploaded)
    }

    var canSend: Bool {
        !isBusy && !hasUploadingAttachment && (
            !draftBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !trimmedQuote.isEmpty ||
            !readyAttachments.isEmpty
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
        SubagentRecord.extract(from: mainMessages)
    }

    private var mainArtifacts: [FileAttachment] {
        mainMessages.flatMap(\.artifacts)
    }

    private var currentConversation: Conversation? {
        guard let cid = conversationID else { return nil }
        return store.conversations.first { $0.id == cid }
    }

    private var runningSubagentCount: Int {
        subagentRecords.filter(\.running).count
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)

            tabContent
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
            clipboardJob = nil
            pendingAttachments.removeAll()
            speech.cancel()
            holdArmTask?.cancel()
            holdArmTask = nil
            dragStartedAt = nil
            isHoldRecording = false
            slideToCancel = false
        }
        .onChange(of: speech.liveTranscript) { _, live in
            guard speech.isRecording else { return }
            draftBinding.wrappedValue = Self.composeSpeechText(base: textBeforeSpeech, incoming: live)
        }
        .onChange(of: speech.resultPulse) { _, _ in
            let t = speech.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            draftBinding.wrappedValue = Self.composeSpeechText(base: textBeforeSpeech, incoming: t)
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
        .alert("附件上传提示", isPresented: Binding(get: { uploadError != nil }, set: { if !$0 { uploadError = nil } })) {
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

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .chat:
            chatTabContent
        case .outline:
            outlineTabContent
        case .files:
            WorkspaceFilesTabView(
                conversationID: conversationID,
                artifacts: mainArtifacts
            )
        case .subagents:
            SubagentsTabView(
                records: subagentRecords,
                onJumpToMainMessage: onJumpToMainMessage
            )
        }
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            // 极简四标签切换胶囊（临时 ｜ 目录 ｜ 文件 ｜ 子代理）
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
                        HStack(spacing: 3) {
                            Text(tab.title)
                                .font(.system(size: 12, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            if tab == .subagents && runningSubagentCount > 0 {
                                Circle()
                                    .fill(Theme.accent)
                                    .frame(width: 5, height: 5)
                                    .shimmer(true)
                            } else if tab == .files && !mainArtifacts.isEmpty {
                                Text("\(mainArtifacts.count)")
                                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(active ? Theme.accent : Theme.tertiaryInk)
                            }
                        }
                        .foregroundStyle(active ? Theme.ink : Theme.secondaryInk)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6.5)
                        .frame(maxWidth: .infinity)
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

            if selectedTab == .chat && (!messages.isEmpty || !trimmedQuote.isEmpty || !pendingAttachments.isEmpty || clipboardJob != nil) {
                Button {
                    Haptics.tap()
                    withAnimation(.snappy(duration: 0.2)) {
                        clipboardJob = nil
                        pendingAttachments.removeAll()
                        sideStore.clear(for: sessionKey, config: settings.config)
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .frame(width: 28, height: 28)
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
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭侧栏")
        }
        .padding(.horizontal, 12)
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
            .id(sessionKey)

            inputArea
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 10)
        }
    }

    // MARK: - 标签 2：本对话目录（一键定位到任意一轮）

    private var outlineTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let cur = currentConversation {
                    conversationToolsBar(cur)
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                }

                if outlineTurns.isEmpty {
                    VStack(spacing: 10) {
                        Spacer(minLength: 72)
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
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private func conversationToolsBar(_ cur: Conversation) -> some View {
        let proj = store.project(for: cur.projectID)
        return HStack(spacing: 6) {
            Menu {
                if cur.projectID != nil {
                    Button {
                        Haptics.selection()
                        store.moveConversation(cur.id, toProject: nil, config: settings.config)
                    } label: {
                        Label("移出当前项目", systemImage: "folder.badge.minus")
                    }
                    Divider()
                }
                if store.projects.isEmpty {
                    Text("暂无项目，可在左栏创建")
                } else {
                    ForEach(store.projects) { p in
                        Button {
                            Haptics.selection()
                            store.moveConversation(cur.id, toProject: p.id, config: settings.config)
                        } label: {
                            if cur.projectID == p.id {
                                Label(p.name, systemImage: "checkmark")
                            } else {
                                Label(p.name, systemImage: p.safeIcon)
                            }
                        }
                    }
                }
            } label: {
                toolTile(
                    icon: proj?.safeIcon ?? "folder",
                    label: proj?.name ?? "项目"
                )
            }
            .buttonStyle(.plain)

            Button {
                Haptics.selection()
                store.togglePin(cur.id)
            } label: {
                toolTile(
                    icon: cur.pinned ? "pin.fill" : "pin",
                    label: cur.pinned ? "已置顶" : "置顶"
                )
            }
            .buttonStyle(.plain)

            Button {
                let text = mainTranscript()
                guard !text.isEmpty else { return }
                UIPasteboard.general.string = text
                Haptics.success()
            } label: {
                toolTile(icon: "doc.on.doc", label: "复制")
            }
            .buttonStyle(.plain)

            if !mainMessages.isEmpty {
                ShareLink(
                    item: mainMarkdownDocument(title: cur.title),
                    preview: SharePreview("\(cur.title.isEmpty ? "絮语对话" : cur.title).md")
                ) {
                    toolTile(icon: "square.and.arrow.up", label: "导出")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func toolTile(icon: String, label: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Theme.ink)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.7)
        }
    }

    private func mainTranscript() -> String {
        mainMessages.compactMap { m -> String? in
            let body = m.content.hiddenStripped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return nil }
            return "\(m.role == .user ? "我" : "絮语")：\n\(body)"
        }.joined(separator: "\n\n")
    }

    private func mainMarkdownDocument(title: String) -> MarkdownExportDocument {
        let safeName = title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MarkdownExportDocument(
            filename: "\(safeName.isEmpty ? "絮语对话" : safeName).md",
            content: "# \(title.isEmpty ? "絮语对话" : title)\n\n" + mainTranscript() + "\n"
        )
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

}
