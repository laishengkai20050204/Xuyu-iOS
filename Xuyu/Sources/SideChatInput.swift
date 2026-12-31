import PhotosUI
import SwiftUI
import UIKit

extension SideChatDrawer {
    // MARK: - 临时对话输入区（支持引用预览 + 选图/粘贴截图）

    var inputArea: some View {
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

            if !pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pendingAttachments) { item in
                            ZStack(alignment: .topTrailing) {
                                Group {
                                    if let thumbnail = item.thumbnail, let uiImg = UIImage(data: thumbnail) {
                                        Image(uiImage: uiImg)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 48, height: 48)
                                    } else {
                                        VStack(spacing: 3) {
                                            Image(systemName: "doc.fill")
                                                .font(.system(size: 16))
                                            Text(item.filename)
                                                .font(.system(size: 9))
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(Theme.ink)
                                        .padding(4)
                                        .frame(width: 84, height: 48)
                                        .background(Theme.accentSoft)
                                    }
                                }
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
                                Button {
                                    Haptics.tap()
                                    pendingAttachments.removeAll { $0.id == item.id }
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
                    ClipboardComposer(
                        text: draftBinding,
                        focused: inputFocused,
                        placeholder: isHoldRecording
                            ? (slideToCancel ? "松手取消录音" : "正在聆听，松手精修 · 上滑取消")
                            : "临时问一句，长按说话…",
                        fontSize: 15.5,
                        maxLines: 5,
                        onAttachmentPaste: pasteAttachments
                    )
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                    .overlay {
                        if (!inputFocused.wrappedValue && !speech.isActive) || isHoldRecording {
                            HoldToTalkOverlay(
                                onTap: {
                                    guard !speech.isActive else { return }
                                    inputFocused.wrappedValue = true
                                },
                                onHoldBegan: {
                                    beginSideHoldRecording()
                                },
                                onSlideCancelChanged: { shouldCancel in
                                    updateSideHoldSlideCancel(shouldCancel)
                                },
                                onHoldEnded: { cancelled in
                                    endSideHoldRecording(cancelled: cancelled)
                                }
                            )
                            .accessibilityLabel("临时对话框（轻点打字，长按说话）")
                        }
                    }

                    ZStack {
                        HStack(alignment: .center, spacing: 6) {
                            Menu {
                                Button {
                                    Haptics.tap()
                                    showPhotoPicker = true
                                } label: {
                                    Label("从相册选图", systemImage: "photo")
                                }
                                Button {
                                    inputFocused.wrappedValue = false
                                    NativeMediaPresenter.shared.presentFilePicker { urls in
                                        Task {
                                            for url in urls {
                                                do {
                                                    let item = try ClipboardAttachments.readFile(url)
                                                    await uploadAttachment(item)
                                                } catch {
                                                    uploadError = error.localizedDescription
                                                }
                                            }
                                        }
                                    } onError: { uploadError = $0 }
                                } label: {
                                    Label("选择任意文件", systemImage: "doc")
                                }
                                Button {
                                    let providers = ClipboardAttachments.fromPasteboard()
                                    if !providers.isEmpty { pasteAttachments(providers) }
                                    else if let value = UIPasteboard.general.string { draftBinding.wrappedValue += value }
                                } label: {
                                    Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                                }
                            } label: {
                                Image(systemName: "photo.badge.plus")
                                    .font(.system(size: 15.5, weight: .medium))
                                    .foregroundStyle(Theme.secondaryInk)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Circle())
                            }
                            .padding(.leading, 6)
                            .accessibilityLabel("添加附件")

                            Spacer(minLength: 4)

                            if hasUploadingAttachment {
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
                        .opacity(isHoldRecording ? 0 : 1)
                        .allowsHitTesting(!isHoldRecording)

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
                        }
                    }
                }
            }
        }
        .liquidGlassCard(cornerRadius: 22, focused: inputFocused.wrappedValue, interactive: false)
        .animation(.snappy(duration: 0.2), value: trimmedQuote.isEmpty)
        .animation(.snappy(duration: 0.2), value: pendingAttachments.count)
        .animation(.snappy(duration: 0.2), value: canSend)
        .animation(.snappy(duration: 0.2), value: isBusy)
        .animation(.snappy(duration: 0.2), value: speech.state)
        .animation(.snappy(duration: 0.16), value: isHoldRecording)
        .animation(.snappy(duration: 0.16), value: slideToCancel)
    }

    private var sideMicButton: some View {
        Image(systemName: "mic")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(Theme.ink)
            .frame(width: 32, height: 32)
            .contentShape(Circle())
            .overlay {
                HoldToTalkOverlay(
                    onTap: {
                        guard !speech.isActive else { return }
                        Haptics.tap()
                        inputFocused.wrappedValue = false
                        textBeforeSpeech = draftBinding.wrappedValue
                        speech.start(config: settings.config, hint: textBeforeSpeech)
                    },
                    onHoldBegan: {
                        inputFocused.wrappedValue = false
                        beginSideHoldRecording()
                    },
                    onSlideCancelChanged: { shouldCancel in
                        updateSideHoldSlideCancel(shouldCancel)
                    },
                    onHoldEnded: { cancelled in
                        endSideHoldRecording(cancelled: cancelled)
                    }
                )
            }
            .accessibilityLabel("轻点免提语音，按住说话")
    }

    private func beginSideHoldRecording() {
        guard !speech.isActive && !isHoldRecording else { return }
        slideToCancel = false
        isHoldRecording = true
        Haptics.tap()
        textBeforeSpeech = draftBinding.wrappedValue
        speech.start(config: settings.config, hint: textBeforeSpeech)
    }

    private func updateSideHoldSlideCancel(_ shouldCancel: Bool) {
        guard isHoldRecording else { return }
        if shouldCancel != slideToCancel {
            slideToCancel = shouldCancel
            Haptics.selection()
        }
    }

    private func endSideHoldRecording(cancelled: Bool) {
        guard isHoldRecording else { return }
        let shouldCancel = cancelled || slideToCancel
        isHoldRecording = false
        slideToCancel = false
        if shouldCancel {
            Haptics.soft()
            speech.cancel()
            draftBinding.wrappedValue = textBeforeSpeech
        } else {
            Haptics.tap()
            speech.finishAndTranscribe(config: settings.config, hint: textBeforeSpeech)
        }
    }

    static func composeSpeechText(base: String, incoming: String) -> String {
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

    private func pasteAttachments(_ providers: [NSItemProvider]) {
        guard clipboardJob == nil else { return }
        let job = UUID()
        clipboardJob = job
        Haptics.tap()
        Task { @MainActor in
            defer { if clipboardJob == job { clipboardJob = nil } }
            var failures: [String] = []
            for provider in providers {
                guard clipboardJob == job else { return }
                do {
                    let item = try await ClipboardAttachments.load(provider)
                    guard clipboardJob == job else { return }
                    await uploadAttachment(item)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            if clipboardJob == job, !failures.isEmpty {
                uploadError = failures.joined(separator: "\n")
            }
        }
    }

    func uploadImageData(_ raw: Data, filename: String) async {
        let compressed: Data
        let mime: String
        if let uiImg = UIImage(data: raw), let jpg = uiImg.jpegData(compressionQuality: 0.84) {
            compressed = jpg
            mime = "image/jpeg"
        } else {
            compressed = raw
            mime = filename.hasSuffix(".png") ? "image/png" : "image/jpeg"
        }
        let safeFilename = mime == "image/jpeg"
            ? (filename as NSString).deletingPathExtension + ".jpg" : filename
        await uploadAttachment(PickedMediaItem(data: compressed, filename: safeFilename, mime: mime, isImage: true))
    }

    private func uploadAttachment(_ media: PickedMediaItem) async {
        guard media.data.count <= ClipboardAttachments.maxBytes else {
            uploadError = "「\(media.filename)」超过 500 MB 上传上限。"
            return
        }
        let item = SidePendingAttachment(filename: media.filename, thumbnail: media.isImage ? media.data : nil)
        let itemID = item.id
        pendingAttachments.append(item)
        let ephID = sideStore.ephemeralConvID(for: sessionKey)
        do {
            let uploaded = try await BackendAPI.uploadFile(
                data: media.data,
                filename: media.filename,
                mime: media.mime,
                conversationID: ephID,
                config: settings.config
            )
            if let idx = pendingAttachments.firstIndex(where: { $0.id == itemID }) {
                pendingAttachments[idx].uploaded = uploaded
            }
        } catch {
            if let idx = pendingAttachments.firstIndex(where: { $0.id == itemID }) {
                pendingAttachments[idx].failed = true
                uploadError = error.localizedDescription
            }
        }
    }

    private func triggerSend() {
        guard canSend else { return }
        Haptics.send()
        inputFocused.wrappedValue = false
        let atts = readyAttachments
        pendingAttachments.removeAll()
        sideStore.send(
            for: sessionKey,
            attachments: atts,
            parentConversationID: conversationID,
            config: settings.config
        )
    }
}

struct SideChatRow: View {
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
