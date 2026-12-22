import PhotosUI
import SwiftUI
import UIKit

// MARK: - 右侧抽屉（顶部切换：临时 ｜ 目录 ｜ 子代理）

private struct SidePendingImage: Identifiable {
    let id = UUID()
    let thumbnail: Data
    var uploaded: FileAttachment?
    var failed: Bool = false
}

struct SideChatDrawer: View {
    @Environment(ChatStore.self) private var store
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

            if selectedTab == .chat {
                chatTabContent
            } else if selectedTab == .outline {
                outlineTabContent
            } else if selectedTab == .files {
                WorkspaceFilesTabView(
                    conversationID: conversationID,
                    artifacts: mainArtifacts
                )
            } else {
                SubagentsTabView(
                    records: subagentRecords,
                    onJumpToMainMessage: onJumpToMainMessage
                )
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
                            Image(systemName: tab.icon)
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(tab.title)
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize()
                            if tab == .subagents && runningSubagentCount > 0 {
                                Circle()
                                    .fill(Theme.accent)
                                    .frame(width: 5.5, height: 5.5)
                                    .shimmer(true)
                            } else if tab == .files && !mainArtifacts.isEmpty {
                                Text("\(mainArtifacts.count)")
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .foregroundStyle(active ? Theme.accent : Theme.tertiaryInk)
                            }
                        }
                        .foregroundStyle(active ? Theme.ink : Theme.secondaryInk)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 6)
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

            if selectedTab == .chat && (!messages.isEmpty || !trimmedQuote.isEmpty || !pendingImages.isEmpty) {
                Button {
                    Haptics.tap()
                    withAnimation(.snappy(duration: 0.2)) {
                        pendingImages.removeAll()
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
                    Text("正在精修标点与术语…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Spacer()
                    Button {
                        Haptics.tap()
                        speech.cancel()
                        inputFocused.wrappedValue = true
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
                VStack(alignment: .leading, spacing: 0) {
                    TextField(
                        isHoldRecording
                            ? (slideToCancel ? "松手取消录音" : "正在聆听，松手精修 · 上滑取消")
                            : "临时问一句，长按说话…",
                        text: draftBinding,
                        axis: .vertical
                    )
                    .font(.system(size: 15.5))
                    .foregroundStyle(Theme.ink)
                    .tint(Theme.accent)
                    .lineLimit(1...5)
                    .focused(inputFocused)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                    .overlay {
                        if (!inputFocused.wrappedValue && !speech.isActive) || isHoldRecording {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(sideInputHoldGesture)
                                .accessibilityLabel("临时对话框（轻点打字，长按说话）")
                        }
                    }

                    if isHoldRecording {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(Theme.destructive)
                                .frame(width: 6.5, height: 6.5)
                                .shimmer(true)
                                .padding(.leading, 12)
                            HStack(alignment: .center, spacing: 2) {
                                ForEach(Array(speech.levels.suffix(18).enumerated()), id: \.offset) { _, lvl in
                                    Capsule()
                                        .fill(slideToCancel ? Theme.destructive.opacity(0.65) : Theme.ink.opacity(0.35 + Double(lvl) * 0.65))
                                        .frame(width: 2.5, height: max(4, lvl * 20))
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 24, alignment: .center)
                            .animation(.easeOut(duration: 0.08), value: speech.levels)
                            Text(String(format: "%d:%02d", speech.elapsedSeconds / 60, speech.elapsedSeconds % 60))
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(slideToCancel ? Theme.destructive : Theme.secondaryInk)
                            Text(slideToCancel ? "松手取消" : "松手精修 · 上滑取消")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(slideToCancel ? Color.white : Theme.secondaryInk)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4.5)
                                .background(slideToCancel ? Theme.destructive : Theme.surfaceSubtle, in: Capsule())
                                .padding(.trailing, 9)
                        }
                        .frame(height: 36)
                        .padding(.bottom, 6)
                    } else {
                        HStack(alignment: .center, spacing: 6) {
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
                            .accessibilityLabel("添加图片")

                            Spacer(minLength: 4)

                            if hasUploadingImage {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(Theme.accent)
                                    .frame(width: 32, height: 32)
                                    .padding(.trailing, 7)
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
                                .accessibilityLabel("发送")
                            } else {
                                sideMicButton
                                    .padding(.trailing, 7)
                            }
                        }
                        .frame(height: 36)
                        .padding(.bottom, 6)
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
        .animation(.snappy(duration: 0.16), value: isHoldRecording)
        .animation(.snappy(duration: 0.16), value: slideToCancel)
    }

    private var sideMicButton: some View {
        Button {
            guard !speech.isActive else { return }
            Haptics.tap()
            inputFocused.wrappedValue = false
            textBeforeSpeech = draftBinding.wrappedValue
            speech.start(config: settings.config, hint: textBeforeSpeech)
        } label: {
            Image(systemName: "mic")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.ink)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(PressableStyle(scale: 0.92))
        .accessibilityLabel("轻点开始免提语音输入")
    }

    private var sideInputHoldGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if dragStartedAt == nil {
                    dragStartedAt = Date()
                    slideToCancel = false
                    holdArmTask?.cancel()
                    holdArmTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 220_000_000)
                        guard !Task.isCancelled, dragStartedAt != nil, !speech.isActive else { return }
                        isHoldRecording = true
                        Haptics.tap()
                        textBeforeSpeech = draftBinding.wrappedValue
                        speech.start(config: settings.config, hint: textBeforeSpeech)
                    }
                }
                if !isHoldRecording {
                    if abs(value.translation.width) > 18 || abs(value.translation.height) > 18 {
                        holdArmTask?.cancel()
                        holdArmTask = nil
                    }
                } else {
                    let shouldCancel = value.translation.height < -48
                    if shouldCancel != slideToCancel {
                        slideToCancel = shouldCancel
                        Haptics.selection()
                    }
                }
            }
            .onEnded { value in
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
                        draftBinding.wrappedValue = textBeforeSpeech
                    } else {
                        Haptics.tap()
                        speech.finishAndTranscribe(config: settings.config, hint: textBeforeSpeech)
                    }
                } else if !speech.isActive && abs(value.translation.width) < 16 && abs(value.translation.height) < 16 {
                    inputFocused.wrappedValue = true
                }
            }
    }

    private static func composeSpeechText(base: String, incoming: String) -> String {
        let trimmed = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        guard let last = base.last else { return trimmed }
        if last.isWhitespace || last.isNewline || "，。！？；：、".contains(last) {
            return base + trimmed
        }
        return base + " " + trimmed
    }

    private var sideRecordingBar: some View {
        let dur = String(format: "%d:%02d", speech.elapsedSeconds / 60, speech.elapsedSeconds % 60)
        return HStack(spacing: 8) {
            Button {
                Haptics.tap()
                speech.cancel()
                draftBinding.wrappedValue = textBeforeSpeech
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
