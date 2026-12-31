import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct EditingMessageTarget: Equatable {
    let id: String
    let preview: String
}

private struct PastedTextSnippet: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let preview: String
    let charCount: Int

    var countLabel: String {
        if charCount >= 10_000 {
            return String(format: "%.1fk", Double(charCount) / 1000.0)
        }
        return "\(charCount)"
    }
}

/// Claude iOS 风格一体化液态玻璃输入卡片（方案 A）：
/// 整张宽幅单层 Liquid Glass 卡片（纯视觉液态玻璃不拦截内部点击），
/// 上排附件与关联工件 + 多行输入，下排通透工具条（左 + / 模型 / 思考 ｜ 右 语音/曜石黑白发送/停止）。
/// 拍照、相册与文件选择器采用原生顶层 UIViewController 直弹，彻底杜绝 SwiftUI Menu/safeAreaInset 吞弹窗。
struct InputBar: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @StateObject private var speech = SpeechRecognizer()

    @Binding var text: String
    @Binding var quotedText: String?
    @Binding var editingMessage: EditingMessageTarget?
    var focused: Binding<Bool>
    let openSettings: () -> Void
    var onOpenVoiceCall: (() -> Void)? = nil

    @State private var textBeforeSpeech = ""
    @State private var isHoldRecording = false
    @State private var slideToCancel = false
    @State private var uploads: [PendingUpload] = []
    @State private var pastedTexts: [PastedTextSnippet] = []
    @State private var previewingSnippet: PastedTextSnippet? = nil
    @State private var uploadAlert: String?
    @State private var clipboardJob: UUID?
    @State private var showModelSheet = false

    private var hasUploading: Bool {
        clipboardJob != nil || uploads.contains { if case .uploading = $0.state { return true }; return false }
    }

    private var readyAttachments: [FileAttachment] {
        uploads.compactMap(\.uploaded)
    }

    private var trimmedQuote: String {
        (quotedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasTypedText: Bool {
        text.contains { !$0.isWhitespace && !$0.isNewline }
    }

    private var canSend: Bool {
        !hasUploading && (!pastedTexts.isEmpty || hasTypedText || !readyAttachments.isEmpty || !trimmedQuote.isEmpty)
    }

    private var showStop: Bool { store.isBusy && !canSend }

    private var modelShortName: String {
        settings.model.isEmpty
            ? "选择模型"
            : ModelNameFormatter.compactPillName(for: settings.model, fallbackLabel: settings.label(settings.model))
    }

    private var hasTopBarChips: Bool {
        !uploads.isEmpty || !pastedTexts.isEmpty || !store.referencedArtifacts.isEmpty || !trimmedQuote.isEmpty || editingMessage != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // -1. 历史消息原地编辑重跑提示条
            if let editing = editingMessage {
                editingBanner(editing)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 0. 划词引用预览条（点 × 可清除）
            if !trimmedQuote.isEmpty {
                quoteBanner(trimmedQuote)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, uploads.isEmpty && store.referencedArtifacts.isEmpty ? 2 : 0)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 1. 待上传附件、已折叠长文本与关联账号工件横滑条（仅在有内容时显示）
            if !uploads.isEmpty || !pastedTexts.isEmpty || !store.referencedArtifacts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pastedTexts) { snippet in
                            pastedTextChip(snippet)
                        }
                        ForEach(store.referencedArtifacts) { art in
                            referencedArtifactChip(art)
                        }
                        ForEach(uploads) { item in
                            pendingChip(item)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, trimmedQuote.isEmpty ? 12 : 8)
                    .padding(.bottom, 4)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 2. 上排：干净的多行输入区（未聚焦且空闲时，整块输入区支持长按说话 + 端侧逐字上屏）
            ClipboardComposer(text: $text, focused: focused, placeholder: inputPlaceholder,
                              fontSize: 16.5, maxLines: 6, onAttachmentPaste: pasteAttachments)
            .padding(.horizontal, 16)
            .padding(.top, hasTopBarChips ? 6 : 13)
            .padding(.bottom, 6)
            .overlay {
                if (!focused.wrappedValue && !speech.isActive) || isHoldRecording {
                    HoldToTalkOverlay(
                        onTap: {
                            guard !speech.isActive else { return }
                            focused.wrappedValue = true
                        },
                        onHoldBegan: {
                            beginHoldRecording()
                        },
                        onSlideCancelChanged: { shouldCancel in
                            updateHoldSlideCancel(shouldCancel)
                        },
                        onHoldEnded: { cancelled in
                            endHoldRecording(cancelled: cancelled)
                        }
                    )
                    .accessibilityLabel("输入框（轻点打字，长按说话）")
                }
            }

            // 3. 下排：通透工具条（轻点录音或按住说话时平滑切换为极简内嵌单色波形条）
            Group {
                if speech.isRecording && !isHoldRecording {
                    recordingToolbar
                } else if speech.isTranscribing {
                    transcribingToolbar
                } else {
                    ZStack {
                        HStack(spacing: 8) {
                            plusMenuButton
                            modelEffortCapsule
                            Spacer(minLength: 4)
                            rightActionButton
                        }
                        .opacity(isHoldRecording ? 0 : 1)
                        .allowsHitTesting(!isHoldRecording)

                        if isHoldRecording {
                            holdRecordingToolbar
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 9)
        }
        .frame(maxWidth: .infinity)
        .liquidGlassCard(cornerRadius: 26, focused: focused.wrappedValue, interactive: false)
        .animation(.snappy(duration: 0.24), value: canSend)
        .animation(.snappy(duration: 0.24), value: showStop)
        .animation(.snappy(duration: 0.24), value: uploads.count)
        .animation(.snappy(duration: 0.24), value: pastedTexts.count)
        .animation(.snappy(duration: 0.24), value: store.referencedArtifacts.count)
        .animation(.snappy(duration: 0.24), value: trimmedQuote.isEmpty)
        .animation(.snappy(duration: 0.24), value: editingMessage?.id)
        .animation(.snappy(duration: 0.22), value: speech.state)
        .animation(.snappy(duration: 0.16), value: isHoldRecording)
        .animation(.snappy(duration: 0.16), value: slideToCancel)
        .animation(.easeOut(duration: 0.2), value: focused.wrappedValue)
        .onChange(of: store.currentID) { _, _ in
            clipboardJob = nil
            uploads.removeAll()
        }
        .onChange(of: text) { _, newValue in
            // 超长粘贴文本自动折叠为顶部片段胶囊，彻底消除 TextField 多行排版卡顿
            guard editingMessage == nil, !speech.isActive, newValue.count >= 3_000 else { return }
            let snippet = makePastedSnippet(from: newValue)
            pastedTexts.append(snippet)
            text = ""
            Haptics.selection()
        }
        .sheet(item: $previewingSnippet) { snippet in
            TextSelectionSheet(payload: SelectTextPayload(text: snippet.text))
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(isPresented: $showModelSheet) {
            ModelAndEffortSheet(openSettings: openSettings)
                .environment(settings)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: speech.liveTranscript) { _, live in
            guard speech.isRecording else { return }
            text = Self.composeSpeechText(base: textBeforeSpeech, incoming: live)
        }
        .onChange(of: speech.resultPulse) { _, _ in
            let t = speech.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            text = Self.composeSpeechText(base: textBeforeSpeech, incoming: t)
            textBeforeSpeech = text
            focused.wrappedValue = true
        }
        .alert("语音识别提示", isPresented: Binding(get: { speech.errorMessage != nil },
                                                set: { if !$0 { speech.errorMessage = nil } })) {
            if speech.canRetryLastAudio {
                Button("重试转写") {
                    speech.retryLastTranscription(config: settings.config, hint: text)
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
        .alert("文件上传提示", isPresented: Binding(get: { uploadAlert != nil },
                                            set: { if !$0 { uploadAlert = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(uploadAlert ?? "")
        }
    }

    // MARK: 工具条左侧：通透「＋」菜单

    private var plusMenuButton: some View {
        Menu {
            Button {
                dismissKeyboard()
                NativeMediaPresenter.shared.presentCamera { image in
                    guard let data = image.jpegData(compressionQuality: 0.88) ?? image.pngData() else { return }
                    let isPNG = image.jpegData(compressionQuality: 0.88) == nil
                    let name = "Camera_\(Int(Date().timeIntervalSince1970) % 100000).\(isPNG ? "png" : "jpg")"
                    let mime = isPNG ? "image/png" : "image/jpeg"
                    Task {
                        await enqueueUpload(data: data, filename: name, mime: mime, isImage: true)
                    }
                } onError: { msg in
                    uploadAlert = msg
                }
            } label: { Label("拍照", systemImage: "camera") }

            Button {
                dismissKeyboard()
                NativeMediaPresenter.shared.presentPhotoPicker(maxSelectionCount: 5) { picked in
                    Task {
                        for item in picked {
                            await enqueueUpload(data: item.data, filename: item.filename, mime: item.mime, isImage: item.isImage)
                        }
                    }
                } onError: { msg in
                    uploadAlert = msg
                }
            } label: { Label("选择照片或视频", systemImage: "photo.on.rectangle.angled") }

            Button {
                dismissKeyboard()
                NativeMediaPresenter.shared.presentFilePicker { urls in
                    Task { await handleFileURLs(urls) }
                } onError: { msg in
                    uploadAlert = msg
                }
            } label: { Label("选择任意文件", systemImage: "doc") }

            Divider()

            Button {
                let providers = ClipboardAttachments.fromPasteboard()
                if !providers.isEmpty {
                    pasteAttachments(providers)
                } else if let s = UIPasteboard.general.string {
                    if editingMessage == nil && s.count >= 3_000 {
                        pastedTexts.append(makePastedSnippet(from: s))
                        Haptics.selection()
                    } else {
                        text += s
                    }
                }
            } label: { Label("粘贴剪贴板", systemImage: "doc.on.clipboard") }

            Button {
                Haptics.selection()
                clipboardJob = nil
                store.startNewConversation()
                text = ""
                pastedTexts.removeAll()
                uploads.removeAll()
            } label: { Label("新建对话", systemImage: "square.and.pencil") }

            if clipboardJob != nil || !text.isEmpty || !pastedTexts.isEmpty || !uploads.isEmpty {
                Divider()
                Button(role: .destructive) {
                    clipboardJob = nil
                    text = ""
                    pastedTexts.removeAll()
                    uploads.removeAll()
                } label: {
                    Label("清空输入", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16.5, weight: .medium))
                .foregroundStyle(Theme.ink)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("添加文件或快捷操作")
    }

    // MARK: 工具条左侧：模型与思考合一胶囊（点击弹出原生半屏选型面板）

    private var modelEffortCapsule: some View {
        let cur = settings.thinkingEffort
        let isDeep = (cur == .high)
        return Button {
            Haptics.selection()
            dismissKeyboard()
            showModelSheet = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: cur.icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isDeep ? Theme.accent : Theme.secondaryInk)
                Text(modelShortName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Text("·")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.tertiaryInk)
                Text(cur.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isDeep ? Theme.accent : Theme.secondaryInk)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(
                (isDeep ? Theme.accentSoft.opacity(0.62) : Theme.surfaceSubtle.opacity(0.75)),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(isDeep ? Theme.accent.opacity(0.32) : Theme.hairline, lineWidth: 0.7)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle(scale: 0.96))
        .accessibilityLabel("切换模型与思考强度：\(modelShortName)，\(cur.label)")
    }

    // MARK: 工具条右侧：语音 ↔ 曜石黑白实心发送圆钮 ↔ 停止（无嵌套玻璃）

    @ViewBuilder
    private var rightActionButton: some View {
        if hasUploading {
            ProgressView()
                .controlSize(.small)
                .tint(Theme.accent)
                .frame(width: 34, height: 34)
        } else if canSend {
            Button {
                triggerSend()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(width: 34, height: 34)
                    .background(Theme.accent, in: Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            .accessibilityLabel("发送")
        } else if showStop {
            Button {
                store.stop()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.surface)
                    .frame(width: 34, height: 34)
                    .background(Theme.ink, in: Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            .accessibilityLabel("停止")
        } else {
            HStack(spacing: 2) {
                Image(systemName: "mic")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
                    .overlay {
                        HoldToTalkOverlay(
                            onTap: {
                                guard !speech.isActive else { return }
                                Haptics.tap()
                                dismissKeyboard()
                                textBeforeSpeech = text
                                speech.start(config: settings.config, hint: text)
                            },
                            onHoldBegan: {
                                dismissKeyboard()
                                beginHoldRecording()
                            },
                            onSlideCancelChanged: { shouldCancel in
                                updateHoldSlideCancel(shouldCancel)
                            },
                            onHoldEnded: { cancelled in
                                endHoldRecording(cancelled: cancelled)
                            }
                        )
                    }
                    .accessibilityLabel("轻点免提语音，按住说话")

                if let onOpenVoiceCall {
                    Button {
                        guard !speech.isActive else { return }
                        Haptics.tap()
                        dismissKeyboard()
                        onOpenVoiceCall()
                    } label: {
                        Image(systemName: "waveform")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.onAccent)
                            .frame(width: 34, height: 34)
                            .background(Theme.accent, in: Circle())
                    }
                    .buttonStyle(PressableStyle(scale: 0.92))
                    .accessibilityLabel("开始实时语音对话")
                }
            }
        }
    }

    private var inputPlaceholder: String {
        if isHoldRecording {
            return slideToCancel ? "松手取消录音" : "正在聆听，松手精修 · 上滑取消"
        }
        if speech.isRecording {
            return "正在聆听，说完点右侧 ✓ 精修…"
        }
        if speech.isTranscribing {
            return "正在精修标点与术语…"
        }
        return "给絮语发消息，长按说话…"
    }

    private func beginHoldRecording() {
        guard !speech.isActive && !isHoldRecording else { return }
        slideToCancel = false
        isHoldRecording = true
        Haptics.tap()
        textBeforeSpeech = text
        speech.start(config: settings.config, hint: textBeforeSpeech)
    }

    private func updateHoldSlideCancel(_ shouldCancel: Bool) {
        guard isHoldRecording else { return }
        if shouldCancel != slideToCancel {
            slideToCancel = shouldCancel
            Haptics.selection()
        }
    }

    private func endHoldRecording(cancelled: Bool) {
        guard isHoldRecording else { return }
        let shouldCancel = cancelled || slideToCancel
        isHoldRecording = false
        slideToCancel = false
        if shouldCancel {
            Haptics.soft()
            speech.cancel()
            text = textBeforeSpeech
        } else {
            Haptics.tap()
            speech.finishAndTranscribe(config: settings.config, hint: textBeforeSpeech)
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

    private var recordingDurationText: String {
        String(format: "%d:%02d", speech.elapsedSeconds / 60, speech.elapsedSeconds % 60)
    }

    // MARK: 内嵌单色录音与转写状态条

    private var holdRecordingToolbar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Theme.destructive)
                .frame(width: 7, height: 7)
                .shimmer(true)
                .padding(.leading, 6)

            HStack(alignment: .center, spacing: 2.5) {
                ForEach(Array(speech.levels.suffix(20).enumerated()), id: \.offset) { _, lvl in
                    Capsule()
                        .fill(slideToCancel ? Theme.destructive.opacity(0.65) : Theme.ink.opacity(0.35 + Double(lvl) * 0.65))
                        .frame(width: 2.5, height: max(4, lvl * 22))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .center)
            .animation(.easeOut(duration: 0.08), value: speech.levels)

            Text(recordingDurationText)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(slideToCancel ? Theme.destructive : Theme.secondaryInk)
                .frame(minWidth: 32, alignment: .trailing)

            Text(slideToCancel ? "松手取消" : "松手精修 · 上滑取消")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(slideToCancel ? Color.white : Theme.secondaryInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    slideToCancel ? Theme.destructive : Theme.surfaceSubtle,
                    in: Capsule()
                )
        }
        .frame(height: 34)
    }

    private var recordingToolbar: some View {
        let dur = recordingDurationText
        return HStack(spacing: 10) {
            Button {
                Haptics.tap()
                speech.cancel()
                text = textBeforeSpeech
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(width: 34, height: 34)
                    .background(Theme.surfaceSubtle, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            .accessibilityLabel("取消录音")

            Circle()
                .fill(Theme.destructive)
                .frame(width: 7, height: 7)
                .shimmer(true)

            HStack(alignment: .center, spacing: 2.5) {
                ForEach(Array(speech.levels.suffix(24).enumerated()), id: \.offset) { _, lvl in
                    Capsule()
                        .fill(Theme.ink.opacity(0.35 + Double(lvl) * 0.65))
                        .frame(width: 2.5, height: max(4, lvl * 22))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .center)
            .animation(.easeOut(duration: 0.08), value: speech.levels)

            Text(dur)
                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.secondaryInk)
                .frame(minWidth: 34, alignment: .trailing)

            Button {
                Haptics.tap()
                speech.finishAndTranscribe(config: settings.config, hint: textBeforeSpeech)
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(width: 34, height: 34)
                    .background(Theme.accent, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            .accessibilityLabel("完成录音并精修")
        }
        .frame(height: 34)
    }

    private var transcribingToolbar: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .tint(Theme.accent)
                .padding(.leading, 6)

            Text("正在精修标点与术语…")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Theme.secondaryInk)

            Spacer(minLength: 4)

            Button {
                Haptics.tap()
                speech.cancel()
                focused.wrappedValue = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(width: 30, height: 30)
                    .background(Theme.surfaceSubtle, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            .accessibilityLabel("跳过精修")
        }
        .frame(height: 34)
    }

    // MARK: 发送与上传处理

    private func dismissKeyboard() {
        focused.wrappedValue = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func triggerSend() {
        guard canSend else { return }
        if speech.isRecording { speech.stop() }
        Haptics.send()
        dismissKeyboard()

        let rawBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var bodyParts = pastedTexts.map(\.text)
        if !rawBody.isEmpty {
            bodyParts.append(rawBody)
        }
        let combinedBody = bodyParts.joined(separator: "\n\n")
        let quote = trimmedQuote
        let payloadText: String
        if !quote.isEmpty {
            let quotedBlock = quote
                .components(separatedBy: .newlines)
                .map { "> \($0)" }
                .joined(separator: "\n")
            payloadText = combinedBody.isEmpty ? quotedBlock : "\(quotedBlock)\n\n\(combinedBody)"
        } else {
            payloadText = combinedBody
        }
        let payloadAtts = readyAttachments
        if let editing = editingMessage {
            text = ""
            pastedTexts.removeAll()
            quotedText = nil
            editingMessage = nil
            uploads.removeAll()
            store.editAndResend(messageID: editing.id, newText: payloadText, config: settings.config)
        } else {
            text = ""
            pastedTexts.removeAll()
            quotedText = nil
            uploads.removeAll()
            store.send(payloadText, attachments: payloadAtts, config: settings.config)
        }
    }

    private func editingBanner(_ target: EditingMessageTarget) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("编辑并从此重跑")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text(target.preview)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                Haptics.tap()
                withAnimation(.snappy(duration: 0.2)) {
                    editingMessage = nil
                    text = ""
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消编辑")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.accentSoft.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func quoteBanner(_ quote: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Capsule()
                .fill(Theme.accent)
                .frame(width: 2.5, height: 24)
            Text(quote)
                .font(.system(size: 13))
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Haptics.tap()
                withAnimation(.snappy(duration: 0.2)) {
                    quotedText = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除引用")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.surfaceSubtle.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func makePastedSnippet(from raw: String) -> PastedTextSnippet {
        let preview = String(raw.prefix(64))
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return PastedTextSnippet(
            text: raw,
            preview: preview.isEmpty ? "已粘贴长文本" : preview,
            charCount: raw.count
        )
    }

    private func pastedTextChip(_ snippet: PastedTextSnippet) -> some View {
        HStack(spacing: 6) {
            Button {
                Haptics.tap()
                dismissKeyboard()
                previewingSnippet = snippet
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("长文本 · \(snippet.countLabel) 字")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Text(snippet.preview)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.tertiaryInk)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: 150, alignment: .leading)
                }
            }
            .buttonStyle(.plain)

            Button {
                Haptics.tap()
                pastedTexts.removeAll { $0.id == snippet.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除粘贴的长文本")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.surfaceSubtle.opacity(0.9), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.7)
        }
    }

    private func referencedArtifactChip(_ art: AccountArtifact) -> some View {
        HStack(spacing: 6) {
            Image(systemName: art.iconName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text(art.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .frame(maxWidth: 130, alignment: .leading)
            Button {
                Haptics.tap()
                store.removeReferencedArtifact(art.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.accentSoft.opacity(0.85), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(Theme.accent.opacity(0.32), lineWidth: 0.7)
        }
    }

    private func pasteAttachments(_ providers: [NSItemProvider]) {
        guard editingMessage == nil else {
            uploadAlert = "编辑历史消息暂不支持添加附件，请发送新消息。"
            return
        }
        guard clipboardJob == nil else { return }
        let job = UUID()
        let target = store.currentID
        clipboardJob = job
        Haptics.tap()
        Task { @MainActor in
            defer { if clipboardJob == job { clipboardJob = nil } }
            var failures: [String] = []
            for provider in providers {
                guard clipboardJob == job, store.currentID == target else { return }
                do {
                    let item = try await ClipboardAttachments.load(provider)
                    guard clipboardJob == job, store.currentID == target, editingMessage == nil else { return }
                    await enqueueUpload(data: item.data, filename: item.filename, mime: item.mime, isImage: item.isImage)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            if clipboardJob == job, !failures.isEmpty {
                uploadAlert = failures.joined(separator: "\n")
            }
        }
    }

    private func pendingChip(_ item: PendingUpload) -> some View {
        HStack(spacing: 8) {
            if item.isImage, let d = item.thumbnailData, let img = UIImage(data: d) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: "doc.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 28, height: 28)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .frame(maxWidth: 112, alignment: .leading)
                switch item.state {
                case .uploading:
                    let pct = Int((min(max(item.progress, 0), 1) * 100).rounded())
                    Text(item.progress > 0 ? "上传中 \(pct)%" : "上传中…")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.accent)
                    if item.size >= 1024 * 1024 {
                        let sentMB = Double(item.sentBytes) / 1_048_576.0
                        let totalMB = Double(item.totalBytes > 0 ? item.totalBytes : Int64(item.size)) / 1_048_576.0
                        Text(String(format: "%.1f / %.1f MB", sentMB, totalMB))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    ProgressView(value: min(max(item.progress, 0), 1))
                        .progressViewStyle(.linear)
                        .tint(Theme.accent)
                        .frame(maxWidth: 112)
                case .ready(let att):
                    Text(att.formattedSize)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.secondaryInk)
                case .failed:
                    Text("上传失败")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.destructive)
                }
            }

            if case .uploading = item.state, item.progress <= 0 {
                ProgressView().controlSize(.mini).tint(Theme.accent)
            }

            Button {
                Haptics.tap()
                uploads.removeAll { $0.id == item.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Theme.surfaceSubtle.opacity(0.75), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.7)
        }
    }

    private func handleFileURLs(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let filename = url.lastPathComponent
                let ut = UTType(filenameExtension: url.pathExtension)
                let mime = ut?.preferredMIMEType ?? "application/octet-stream"
                let isImage = (ut?.conforms(to: .image) ?? false) && url.pathExtension.lowercased() != "svg"
                await enqueueUpload(data: data, filename: filename, mime: mime, isImage: isImage)
            } catch {
                uploadAlert = "读取文件失败：\(error.localizedDescription)"
            }
        }
    }

    private func enqueueUpload(data: Data, filename: String, mime: String, isImage: Bool) async {
        if data.count > 500 * 1024 * 1024 {
            uploadAlert = "「\(filename)」超过 500 MB 上传上限。"
            return
        }
        let thumb: Data? = isImage ? data : nil
        let pending = PendingUpload(
            filename: filename,
            size: data.count,
            isImage: isImage,
            thumbnailData: thumb,
            totalBytes: Int64(data.count)
        )
        let pendingID = pending.id
        uploads.append(pending)
        let lastUpdate = UploadThrottle()
        do {
            let att = try await BackendAPI.uploadFile(
                data: data,
                filename: filename,
                mime: mime,
                conversationID: store.currentID,
                config: settings.config,
                onProgress: { sent, expected in
                    let total = expected > 0 ? expected : Int64(data.count)
                    let frac = total > 0 ? min(max(Double(sent) / Double(total), 0), 1) : 0
                    if !lastUpdate.shouldEmit(progress: frac) { return }
                    Task { @MainActor in
                        if let idx = uploads.firstIndex(where: { $0.id == pendingID }) {
                            uploads[idx].progress = frac
                            uploads[idx].sentBytes = sent
                            uploads[idx].totalBytes = total
                        }
                    }
                }
            )
            if let idx = uploads.firstIndex(where: { $0.id == pendingID }) {
                uploads[idx].progress = 1
                uploads[idx].sentBytes = Int64(data.count)
                uploads[idx].state = .ready(att)
            }
        } catch {
            if let idx = uploads.firstIndex(where: { $0.id == pendingID }) {
                uploads[idx].state = .failed(error.localizedDescription)
            }
            uploadAlert = "上传「\(filename)」失败：\(error.localizedDescription)"
        }
    }
}

private final class UploadThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTime: CFAbsoluteTime = 0
    private var lastProgress: Double = -1

    func shouldEmit(progress: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        if progress >= 1.0 || now - lastTime >= 0.08 || progress - lastProgress >= 0.02 {
            lastTime = now
            lastProgress = progress
            return true
        }
        return false
    }
}

/// 原生 UIKit 长按说话/轻点识别层：避开 SwiftUI DragGesture 与 UITextView 手势竞争，
/// 140ms 即可稳定触发按住说话，并支持上滑 44pt 取消。
private struct HoldToTalkOverlay: UIViewRepresentable {
    var onTap: () -> Void
    var onHoldBegan: () -> Void
    var onSlideCancelChanged: (Bool) -> Void
    var onHoldEnded: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.14
        longPress.allowableMovement = 32
        longPress.cancelsTouchesInView = false
        longPress.delegate = context.coordinator

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator

        context.coordinator.longPress = longPress
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: HoldToTalkOverlay
        weak var longPress: UILongPressGestureRecognizer?
        private var startY: CGFloat = 0
        private var lastCancel = false

        init(parent: HoldToTalkOverlay) {
            self.parent = parent
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended else { return }
            if let lp = longPress, lp.state == .began || lp.state == .changed {
                return
            }
            parent.onTap()
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            guard let view = gr.view else { return }
            let y = gr.location(in: view).y
            switch gr.state {
            case .began:
                startY = y
                lastCancel = false
                parent.onHoldBegan()
            case .changed:
                let shouldCancel = (y - startY) < -44
                if shouldCancel != lastCancel {
                    lastCancel = shouldCancel
                    parent.onSlideCancelChanged(shouldCancel)
                }
            case .ended:
                let shouldCancel = (y - startY) < -44 || lastCancel
                lastCancel = false
                parent.onHoldEnded(shouldCancel)
            case .cancelled, .failed:
                lastCancel = false
                parent.onHoldEnded(true)
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}
