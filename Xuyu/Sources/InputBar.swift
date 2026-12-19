import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Claude 风格 + iOS 26 原生液态玻璃输入卡片：
/// 支持任意文件选择（fileImporter）与相册照片/视频（PhotosPicker），上传完成后展示附件胶囊条。
struct InputBar: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @StateObject private var speech = SpeechRecognizer()

    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let openSettings: () -> Void

    @State private var textBeforeSpeech = ""
    @State private var uploads: [PendingUpload] = []
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var uploadAlert: String?
    @Namespace private var actionNS

    private var hasUploading: Bool {
        uploads.contains { if case .uploading = $0.state { return true }; return false }
    }

    private var readyAttachments: [FileAttachment] {
        uploads.compactMap(\.uploaded)
    }

    private var canSend: Bool {
        !hasUploading && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !readyAttachments.isEmpty)
    }

    private var showStop: Bool { store.isBusy && !canSend }

    private var modelShortName: String {
        settings.model.isEmpty ? "选择模型" : settings.label(settings.model)
    }

    var body: some View {
        AdaptiveGlassContainer(spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                // 待发送附件预览条
                if !uploads.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(uploads) { item in
                                pendingChip(item)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 11)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                TextField(speech.isRecording ? "正在聆听…" : "给絮语发消息或文件…", text: $text, axis: .vertical)
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.ink)
                    .tint(Theme.accent)
                    .lineLimit(1...6)
                    .focused(focused)
                    .padding(.horizontal, 16)
                    .padding(.top, uploads.isEmpty ? 13 : 6)
                    .padding(.bottom, 2)
                    .submitLabel(.return)

                HStack(spacing: 6) {
                    // 左侧：「+」多模态输入菜单 + 模型切换胶囊
                    Menu {
                        Button {
                            focused.wrappedValue = false
                            showPhotoPicker = true
                        } label: { Label("选择照片或视频", systemImage: "photo.on.rectangle.angled") }

                        Button {
                            focused.wrappedValue = false
                            showFilePicker = true
                        } label: { Label("选择任意文件", systemImage: "doc") }

                        Divider()

                        Button {
                            if let s = UIPasteboard.general.string { text += s }
                        } label: { Label("粘贴文字", systemImage: "doc.on.clipboard") }

                        Button {
                            Haptics.selection()
                            store.startNewConversation()
                            text = ""
                            uploads.removeAll()
                        } label: { Label("新建对话", systemImage: "square.and.pencil") }

                        if !text.isEmpty || !uploads.isEmpty {
                            Divider()
                            Button(role: .destructive) {
                                text = ""
                                uploads.removeAll()
                            } label: {
                                Label("清空输入", systemImage: "xmark.circle")
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Theme.secondaryInk)
                            .frame(width: 34, height: 34)
                            .background(Theme.surfaceSubtle.opacity(0.65), in: Circle())
                    }
                    .buttonStyle(.plain)

                    modelPickerMenu

                    Spacer(minLength: 4)

                    // 右侧：语音输入 ↔ 陶土橘发送/停止（同一 GlassEffectContainer 内液态形变）
                    if !canSend || speech.isRecording {
                        Button {
                            Haptics.tap()
                            if speech.isRecording {
                                speech.stop()
                            } else {
                                textBeforeSpeech = text
                                speech.start()
                            }
                        } label: {
                            Image(systemName: speech.isRecording ? "waveform" : "mic")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(speech.isRecording ? Color.white : Theme.secondaryInk)
                                .symbolEffect(.variableColor.iterative, isActive: speech.isRecording)
                                .frame(width: 36, height: 36)
                        }
                        .liquidGlassCircle(tint: speech.isRecording ? Theme.accent : nil, interactive: true)
                        .liquidGlassID("micAction", in: actionNS)
                        .buttonStyle(PressableStyle(scale: 0.92))
                        .transition(.scale(scale: 0.72).combined(with: .opacity))
                        .accessibilityLabel(speech.isRecording ? "停止语音" : "语音输入")
                    }

                    Button {
                        if showStop {
                            store.stop()
                        } else if canSend {
                            if speech.isRecording { speech.stop() }
                            Haptics.send()
                            let payloadText = text
                            let payloadAtts = readyAttachments
                            withAnimation(.snappy(duration: 0.24)) {
                                text = ""
                                uploads.removeAll()
                            }
                            store.send(payloadText, attachments: payloadAtts, config: settings.config)
                        }
                    } label: {
                        Group {
                            if hasUploading {
                                ProgressView().controlSize(.mini).tint(Theme.secondaryInk)
                            } else {
                                Image(systemName: showStop ? "stop.fill" : "arrow.up")
                                    .font(.system(size: showStop ? 12 : 15, weight: .bold))
                                    .foregroundStyle(sendForeground)
                                    .contentTransition(.symbolEffect(.replace))
                            }
                        }
                        .frame(width: 36, height: 36)
                    }
                    .liquidGlassCircle(tint: sendTint, interactive: canSend || showStop)
                    .liquidGlassID("primaryAction", in: actionNS)
                    .buttonStyle(PressableStyle(scale: 0.9))
                    .disabled(!showStop && !canSend)
                    .accessibilityLabel(showStop ? "停止" : "发送")
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .liquidGlassCard(cornerRadius: 26, interactive: false, focused: focused.wrappedValue)
        }
        .animation(.snappy(duration: 0.28), value: canSend)
        .animation(.snappy(duration: 0.26), value: showStop)
        .animation(.snappy(duration: 0.24), value: uploads.count)
        .animation(.easeOut(duration: 0.2), value: speech.isRecording)
        .animation(.easeOut(duration: 0.2), value: focused.wrappedValue)
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 5, matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { _, picked in
            guard !picked.isEmpty else { return }
            let batch = picked
            photoItems = []
            Task { await handlePhotoItems(batch) }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { await handleFileURLs(urls) }
            case .failure(let err):
                uploadAlert = err.localizedDescription
            }
        }
        .onChange(of: speech.transcript) { _, t in
            guard speech.isRecording || !t.isEmpty else { return }
            let sep = textBeforeSpeech.isEmpty || textBeforeSpeech.hasSuffix(" ") ? "" : " "
            text = textBeforeSpeech + sep + t
        }
        .alert("没法使用语音输入", isPresented: Binding(get: { speech.errorMessage != nil },
                                                set: { if !$0 { speech.errorMessage = nil } })) {
            Button("好", role: .cancel) {}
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

    private func pendingChip(_ item: PendingUpload) -> some View {
        HStack(spacing: 8) {
            if item.isImage, let d = item.thumbnailData, let img = UIImage(data: d) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: "doc.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 30, height: 30)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(item.filename)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .frame(maxWidth: 110, alignment: .leading)
                switch item.state {
                case .uploading:
                    Text("上传中…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.accent)
                case .ready(let att):
                    Text(att.formattedSize)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.secondaryInk)
                case .failed:
                    Text("上传失败")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                }
            }

            if case .uploading = item.state {
                ProgressView().controlSize(.mini).tint(Theme.accent)
            }

            Button {
                Haptics.tap()
                uploads.removeAll { $0.id == item.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.7)
        }
    }

    private func handlePhotoItems(_ items: [PhotosPickerItem]) async {
        for item in items {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let ut = item.supportedContentTypes.first
                let ext = ut?.preferredFilenameExtension ?? "jpg"
                let mime = ut?.preferredMIMEType ?? "image/jpeg"
                let isImage = ut?.conforms(to: .image) ?? true
                let name = "IMG_\(Int(Date().timeIntervalSince1970) % 100000).\(ext)"
                await enqueueUpload(data: data, filename: name, mime: mime, isImage: isImage)
            } catch {
                uploadAlert = "读取相册文件失败：\(error.localizedDescription)"
            }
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
                let isImage = ut?.conforms(to: .image) ?? false
                await enqueueUpload(data: data, filename: filename, mime: mime, isImage: isImage)
            } catch {
                uploadAlert = "读取文件失败：\(error.localizedDescription)"
            }
        }
    }

    private func enqueueUpload(data: Data, filename: String, mime: String, isImage: Bool) async {
        if data.count > 95 * 1024 * 1024 {
            uploadAlert = "「\(filename)」超过 95 MB 上传上限。"
            return
        }
        let thumb: Data? = isImage ? data : nil
        let pending = PendingUpload(filename: filename, size: data.count, isImage: isImage, thumbnailData: thumb)
        uploads.append(pending)
        do {
            let att = try await BackendAPI.uploadFile(
                data: data,
                filename: filename,
                mime: mime,
                conversationID: store.currentID,
                config: settings.config
            )
            if let idx = uploads.firstIndex(where: { $0.id == pending.id }) {
                uploads[idx].state = .ready(att)
            }
        } catch {
            if let idx = uploads.firstIndex(where: { $0.id == pending.id }) {
                uploads[idx].state = .failed(error.localizedDescription)
            }
            uploadAlert = "上传「\(filename)」失败：\(error.localizedDescription)"
        }
    }

    private var sendForeground: Color {
        if canSend { return .white }
        if showStop { return Theme.background }
        return Theme.tertiaryInk
    }

    private var sendTint: Color? {
        if canSend { return Theme.accent }
        if showStop { return Theme.ink }
        return nil
    }

    private var modelPickerMenu: some View {
        Menu {
            if settings.knownModels.isEmpty {
                Text("到设置里填访问密码后自动读取")
            }
            ForEach(settings.modelGroups, id: \.0) { group, items in
                Section(group) {
                    ForEach(Array(items.prefix(8))) { m in
                        Button {
                            Haptics.selection()
                            settings.model = m.id
                        } label: {
                            if m.id == settings.model {
                                Label(m.label, systemImage: "checkmark")
                            } else {
                                Text(m.label)
                            }
                        }
                    }
                }
            }
            Divider()
            Button { openSettings() } label: { Label("全部模型和设置", systemImage: "gearshape") }
        } label: {
            HStack(spacing: 4) {
                Text(modelShortName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Theme.surfaceSubtle.opacity(0.65), in: Capsule())
            .frame(maxWidth: 175, alignment: .leading)
        }
        .buttonStyle(.plain)
    }
}
